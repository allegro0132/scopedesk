import Foundation
import CryptoKit
import Darwin

/// Read recordings without modifying the library. Only NPY and index.json
/// copies are created inside a private temporary test directory.
@main struct RAMArrayTests {
    static let fm=FileManager.default
    static let invalid=SD200Recording.invalid

    static func equal(_ a:URL,_ b:URL) throws {
        let x=try FileHandle(forReadingFrom:a)
        defer {try? x.close()}
        let y=try FileHandle(forReadingFrom:b)
        defer {try? y.close()}
        while true {
            let more=try autoreleasepool {
                let first=try x.read(upToCount:1024*1024),second=try y.read(upToCount:1024*1024)
                guard first==second else {throw invalid}
                return first?.isEmpty==false
            }
            if !more {return}
        }
    }

    static func verify(_ sample:SD200Recording,_ card:SD200StreamArrays.Card,_ root:URL) throws {
        let selection=try sample.selecting(card.card)
        guard let file=selection.streamFile,file.image != nil,file.report.sha256==card.frameSHA256,
              card.shape==[file.report.groups*2,2],card.fileBytes==128+file.report.stats.retainedBytes
        else {throw invalid}
        let input=try FileHandle(forReadingFrom:root.appendingPathComponent(card.file))
        defer {try? input.close()}
        let header=try SD200StreamArrays.header(groups:file.report.groups)
        guard try input.read(upToCount:128)==header else {throw invalid}
        var hash=SHA256()
        hash.update(data:header)
        for i in 1...file.pages {
            try autoreleasepool {
                let page=try file.page(i)
                let count=page.columns[0].count
                guard let bytes=try input.read(upToCount:8*count),bytes.count==8*count else {throw invalid}
                hash.update(data:bytes)
                try bytes.withUnsafeBytes { raw in
                    for lane in 0..<4 {
                        let column=page.columns[lane]
                        for group in 0..<count {
                            let code=raw.loadUnaligned(fromByteOffset:8*group+2*lane,as:Int16.self)
                            guard Int16(littleEndian:code)==column[group] else {throw invalid}
                        }
                    }
                }
            }
        }
        let digest=hash.finalize().map {String(format:"%02x",$0)}.joined()
        guard digest==card.arraySHA256,try input.offset()==input.seekToEnd() else {throw invalid}
    }

    static func check(_ url:URL) throws -> (Int,Int) {
        let disk=try SD200Recording.open(url)
        guard disk.supportsStreamArrays else {throw invalid}
        let memory=try RAMStreamInput.snapshot(disk)
        guard memory.supportsStreamArrays,!memory.file.isFileURL,memory.streamFile?.image != nil else {throw invalid}
        let root=fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? fm.removeItem(at:root)}
        let a=root.appendingPathComponent("fromRAM.pxadc")
        let b=root.appendingPathComponent("fromFile.pxadc")
        let refused=root.appendingPathComponent("refused.pxadc")
        let fixture=disk.streamFile!.report.origin=="fixture"
        func reject(_ item:SD200Recording,as fixture:Bool) throws {
            do { _=try SD200StreamArrays.export(item,to:refused,fixture:fixture) }
            catch {
                guard try fm.contentsOfDirectory(atPath:root.path).isEmpty else {throw invalid}
                return
            }
            throw invalid
        }
        try reject(memory,as:!fixture)
        if case .duo(let pair,_,let levels,let start,let saved)=memory {
            let flipped=DuoRecording(url:pair.url,index:pair.index,a:pair.b,b:pair.a)
            try reject(.duo(flipped,1,levels,start,saved),as:fixture)
            let mixed=DuoRecording(url:StreamMemory().folder.appendingPathComponent("AB.pxduo"),
                                   index:pair.index,a:pair.a,b:pair.b)
            try reject(.duo(mixed,0,levels,start,saved),as:fixture)
            try reject(.stream(pair.b),as:fixture)
        } else if case .stream(let file,let levels,let start,let evidence)=memory,evidence != nil {
            try reject(.stream(file,levels,start,nil),as:fixture)
        }
        let cancelled=StreamSaveProgress()
        do {
            try SD200ReadStage.$observer.withValue({ stage in
                if case .frames(_,1,_)=stage {precondition(cancelled.requestStop())}
            }) {
                _=try SD200StreamArrays.export(memory,to:refused,fixture:fixture,progress:cancelled)
            }
            throw invalid
        } catch is CancellationError {}
        guard cancelled.snapshot.stopping,try fm.contentsOfDirectory(atPath:root.path).isEmpty else {throw invalid}
        let late=StreamSaveProgress()
        try late.begin()
        do {
            _=try SD200ArrayIO.publish(refused,suffix:"pxadc",error:invalid,progress:late) { staging in
                try SD200ArrayIO.write(staging.appendingPathComponent("test.npy")) {
                    try $0.write(contentsOf:Data(count:128))
                }
                precondition(late.requestStop())
                return ["test":"cancelled"]
            }
            throw invalid
        } catch is CancellationError {}
        guard try fm.contentsOfDirectory(atPath:root.path).isEmpty else {throw invalid}
        let progress=StreamSaveProgress()
        let begin=DispatchTime.now().uptimeNanoseconds
        let exported=try SD200StreamArrays.export(memory,to:a,fixture:fixture,progress:progress)
        let end=DispatchTime.now().uptimeNanoseconds
        guard progress.snapshot.stage == .publishing,!progress.requestStop() else {throw invalid}
        let expected=try SD200StreamArrays.export(disk,to:b,fixture:fixture)
        guard expected==exported,expected.cards.map(\.card)==disk.sections else {throw invalid}
        do {_=try SD200StreamArrays.export(memory,to:a,fixture:fixture);throw Failure.duplicate}
        catch Failure.duplicate {throw invalid}
        catch {}
        let names=["index.json"]+expected.cards.map(\.file)
        guard Set(try fm.contentsOfDirectory(atPath:root.path))==Set([a.lastPathComponent,b.lastPathComponent]),
              Set(try fm.contentsOfDirectory(atPath:a.path))==Set(names) else {throw invalid}
        for name in names {try equal(a.appendingPathComponent(name),b.appendingPathComponent(name))}
        for card in exported.cards {try verify(memory,card,a)}
        let codes=expected.cards.reduce(0){$0+$1.retainedGroups*4}
        print("RAM to NPY",expected.origin,expected.probeVersion,memory.section,expected.start.source,
              codes,"codes",(end-begin)/1000,"us")
        return (expected.cards.count,codes)
    }

    enum Failure:Error {case duplicate}

    static func testUnpack() throws {
        // Exhaust the signed word space, including nonzero alignment bits.
        // Also exercise an unaligned start and an odd final group.
        var raw=Data([17]),expected=Data(),out=Data()
        for i in 0..<65540 {
            let word=Int16(truncatingIfNeeded:i)
            withUnsafeBytes(of:word.littleEndian) {raw.append(contentsOf:$0)}
            withUnsafeBytes(of:(word>>6).littleEndian) {expected.append(contentsOf:$0)}
        }
        for n in [8,16,24,131072,131080,131080,16,8] {
            try SD200StreamArrays.unpack(raw[1...n],into:&out)
            guard out==expected.prefix(n) else {throw invalid}
        }
        for n in [0,1,2,4,7,9,14] {
            do {try SD200StreamArrays.unpack(raw.prefix(n),into:&out)}
            catch {continue}
            throw invalid
        }
        print("Checked all 65536 signed words, slices, vector tails, bad lengths and scratch reuse")
    }

    static func main() throws {
        try testUnpack()
        let sources=CommandLine.arguments.dropFirst()
        guard !sources.isEmpty else {throw invalid}
        var cards=0,codes=0
        for source in sources {
            let checked=try autoreleasepool {try check(URL(fileURLWithPath:source))}
            cards+=checked.0
            codes+=checked.1
        }
        print("Cancellation at readback and before publication cleared staging, published arrays protected")
        print("RAM NPY verification passed",sources.count,"recordings",cards,"arrays",codes,"signed codes")
    }
}
