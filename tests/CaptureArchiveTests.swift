import CryptoKit
import Foundation

@main
struct CaptureArchiveTests {
    static func rejected<T>(_ f: () throws -> T) {
        do { _=try f(); fatalError("invalid input accepted") } catch {}
    }

    static func header(_ mode: AcquisitionMode, onlyB: Bool=false, scales: Bool=true) throws -> CaptureHeader {
        var s=ScopeSettings.preset(mode)
        s.samples=1024
        s.pretrigger=mode == .finite ? 64 : 0
        s.records=mode == .finite ? 3 : 1
        if onlyB {
            s.channels["A0"]!.enabled=false
            s.channels["A1"]!.enabled=false
            s.channels["B0"]!.enabled=false
            s.trigger.source="B1"
        }
        let boards=Set(s.enabled.map { String($0.prefix(1)) })
        let epoch=CaptureEpoch(id:123,lockedBoards:boards,triggerLine:onlyB ? "" : "PXI_TRIG0",
            ticksPerSecond:10_000_000_000,phaseCorrection:onlyB ? ["B":0] : ["A":0,"B":-3],
            maxSkewTicks:1)
        var calibration=[String:CaptureHeader.Scale]()
        for (index,name) in ScopeSettings.names.enumerated() where s.enabled.contains(name) {
            calibration[name] = .init(gain:0.0005,offset:Double(index)*0.01)
        }
        return CaptureHeader(origin:.fixture,settings:s,epoch:epoch,rateHz:try s.plan().candidateRateHz,
                             scales:scales ? calibration : nil)
    }

    // Deliberately different columns, phases and arrival orders. Each has
    // at least one negative sample and neither card is the other's clock.
    static func part(_ h: CaptureHeader, _ seq:Int, _ board:String) -> CapturePart {
        let finite=h.settings.mode == .finite
        let n=finite || seq<2 ? h.settings.samples : 7
        let record=finite ? seq : 0
        var data=Data()
        for (idx,ch) in ScopeSettings.names.enumerated() where h.settings.enabled.contains(ch) && ch.hasPrefix(board) {
            for j in 0..<n {
                var code=Int16(idx*4096 - 2048 + seq*1024 + j).littleEndian
                withUnsafeBytes(of:&code) { data.append(contentsOf:$0) }
            }
        }
        let tick=UInt64(20000+record*10000)+(board=="A" ? 0 : 4)
        return CapturePart(board:board,epochID:h.epoch.id,sequence:UInt64(seq),record:record,
                           offset:finite ? 0 : UInt64(seq*1024),points:n,triggerTick:tick,
                           referenceLocked:true,end:seq==2,bytes:data)
    }

    static func feed(_ writer:CaptureWriter, _ h:CaptureHeader) throws {
        for k in 0...2 {
            for board in (k%2==0 ? ["B","A"] : ["A","B"]) where h.epoch.lockedBoards.contains(board) {
                try writer.receive(part(h,k,board))
            }
        }
    }

    static func main() throws {
        let manager=FileManager.default
        let parent=manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at:parent,withIntermediateDirectories:false)
        defer { try? manager.removeItem(at:parent) }
        func file(_ s:String)->URL { parent.appendingPathComponent(s+".pxcap") }
        let h=try header(.finite)
        let full=file("finite")
        let w=try CaptureWriter(full,header:h)
        try feed(w,h)
        precondition(!manager.fileExists(atPath:full.path))
        rejected {try CaptureArchive.inspect(w.partial)}
        let report=try w.finish()
        precondition(report.records==3 && report.blocks==3 && report.payloadBytes==24576)
        precondition(report.samplesPerChannel==3072 && !manager.fileExists(atPath:w.partial.path))
        let permissions=try manager.attributesOfItem(atPath:full.path)[.posixPermissions] as? Int
        precondition(permissions==0o600)
        let info=try CaptureArchive.inspect(full,record:3)
        precondition(info.header==h && info.sha256==report.sha256 && info.sha256.count==64)
        precondition(info.selectedTrigger?.ticks==["A":40000,"B":40004] && info.selectedTrigger?.correctedSkewTicks==1)
        let (summary,wave)=try CaptureArchive.window(full,record:2,first:63,limit:5)
        precondition(summary.selectedTrigger?.record==2 && wave.count==5)
        precondition(abs(wave.startS+1.0/h.rateHz)<1e-20 && wave.intervalS==1/h.rateHz)
        precondition(wave.time(at:1)==0)
        let (_,origin)=try CaptureArchive.window(full,record:2,first:0,limit:68)
        let (_,next)=try CaptureArchive.window(full,record:2,first:64,limit:4)
        precondition(origin.time(at:64)==0 && next.startS==0)
        for i in 0..<4 {
            precondition(next.time(at:i)==wave.time(at:i+1) && next.time(at:i)==origin.time(at:i+64))
        }
        let lines=String(decoding:wave.export(wave.whole,relative:false),as:UTF8.self).split(separator:"\n")
        precondition(Double(lines[2].split(separator:",")[0])==0)
        precondition(wave.volts["A0"]?[0] == -961.0*0.0005)
        precondition(wave.volts["B1"]?[4] == 11331.0*0.0005+0.03)
        rejected {try CaptureWriter(full,header:h)}
        rejected {try w.finish()}
        rejected {try w.receive(part(h,0,"A"))}
        rejected {try CaptureArchive.inspect(full,record:0)}
        rejected {try CaptureArchive.inspect(full,record:4)}
        rejected {try CaptureArchive.raw(full,first:1024)}
        rejected {try CaptureArchive.raw(full,first:UInt64.max)}
        rejected {try CaptureArchive.raw(full,limit:0)}
        rejected {try CaptureArchive.raw(full,limit:2_000_001)}

        let stream=try header(.continuous,scales:false)
        let s=try CaptureWriter(file("stream"),header:stream)
        try feed(s,stream)
        let done=try s.finish()
        precondition(done.samplesPerChannel==2055 && done.records==1)
        let codes=try CaptureArchive.raw(file("stream"),first:2046,limit:20)
        precondition(codes.samples["A0"]==Array(-2...6).map(Int16.init) && codes.samples["B1"]?.last==12294)
        let text=String(decoding:codes.csv(),as:UTF8.self)
        precondition(text.hasPrefix("sample,A0_code,A1_code,B0_code,B1_code\n2046,-2,4094,8190,12286\n"))
        precondition(text.hasSuffix("\n2054,6,4102,8198,12294\n"))
        rejected {try codes.calibrated()}
        rejected {try CaptureArchive.window(file("stream"))}

        let single=try header(.finite,onlyB:true)
        let one=try CaptureWriter(file("single"),header:single)
        try feed(one,single)
        let oneResult=try one.finish()
        let oneCodes=try CaptureArchive.raw(file("single"),record:3,first:1023,limit:1)
        precondition(oneResult.payloadBytes==6144 && oneCodes.samples==["B1":[13311]])
        precondition(oneCodes.summary.selectedTrigger?.ticks==["B":40004])
        precondition(oneCodes.summary.selectedTrigger?.correctedSkewTicks==nil)
        let lost=try CaptureWriter(file("gap"),header:h)
        try lost.receive(part(h,0,"A"))
        rejected {try lost.receive(part(h,2,"A"))}
        rejected {try lost.finish()}
        let partial=try CaptureWriter(file("unfinished"),header:h)
        try partial.receive(part(h,0,"A"))
        rejected {try partial.finish()}
        precondition(!manager.fileExists(atPath:file("unfinished").path))

        let rival=file("race")
        let t=try CaptureWriter(rival,header:h)
        try feed(t,h)
        try Data([157]).write(to:rival,options:.withoutOverwriting)
        rejected {try t.finish()}
        let original=try Data(contentsOf:rival)
        precondition(original==Data([157]))
        let bytes=try Data(contentsOf:full)
        func invalid(_ data:Data) throws {
            try data.write(to:file("bad"))
            rejected {try CaptureArchive.raw(file("bad"),record:1,limit:1)}
        }
        for i in [0,1,8,16,bytes.count-32,bytes.count-1] {try invalid(Data(bytes.prefix(i)))}
        for i in [0,8,17,bytes.count-33,bytes.count-1] {
            var bad=bytes
            bad[i] ^= 1
            try invalid(bad)
        }
        try invalid(bytes+Data([0]))
        // Even a valid digest cannot make inconsistent metadata acceptable.
        let length=bytes.withUnsafeBytes { Int(UInt64(littleEndian:$0.loadUnaligned(fromByteOffset:8,as:UInt64.self))) }
        for slot in [0,1,2,3,4,5,6] {
            var bad=Data(bytes.dropLast(32))
            bad[16+length+slot*8] ^= 4
            bad.append(contentsOf:SHA256.hash(data:bad))
            try invalid(bad)
        }
        if CommandLine.arguments.count==2 {
            let fixtures=URL(fileURLWithPath:CommandLine.arguments[1])
            for name in ["finite","stream","single"] {
                try manager.copyItem(at:file(name),to:fixtures.appendingPathComponent(name+".pxcap"))
            }
        }
        print("Capture archives: finite, partial stream, single card, calibration, paging, digest and write races passed")
    }
}
