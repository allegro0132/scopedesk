import Foundation
import CryptoKit

private final class CopyPasses: @unchecked Sendable {
    private let lock=NSLock()
    private var counts=[String:Int]()
    func step(_ stage:SD200ReadStage) {
        if case .frames(let card,let i,_)=stage {
            lock.withLock {
                precondition(counts[card,default:0]==i)
                counts[card]=i+1
            }
        }
    }
    var verified:[String:Int] {lock.withLock {counts}}
}

/// Read real A/B publications from the queued pipe until the mandatory
/// zero tag, then accept the two closed headers without replaying frames.
private final class LivePairCopy: @unchecked Sendable {
    private let pipe=Pipe()
    private let sink:RingForwarder
    private let done=DispatchSemaphore(value:0)
    private let copy:StreamMemory
    private let marker=Data("done".utf8)

    init(_ memory:StreamMemory,seconds:Int) throws {
        let writer=pipe.fileHandleForWriting
        precondition(fcntl(writer.fileDescriptor,F_SETNOSIGPIPE,1) != -1)
        sink=RingForwarder(writer){preconditionFailure("Unexpected broken pair pipe")}
        try memory.forward(to:sink)
        copy=StreamMemory(id:memory.id)
        let version=Int(PXIeStampAPI)-0x51600000+5
        let inbox=try RingInbox(id:memory.id,part:.pair,identities:["A":"0x721","B":"0x722"],
                                seconds:seconds,version:version,layout:.ordinary)
        DispatchQueue.global(qos:.userInitiated).async { [self] in
            defer {done.signal()}
            let input=pipe.fileHandleForReading
            func read(_ n:Int) throws -> Data {try StreamMemory.exactRead(input,count:n)}
            while true {
                let tag=try! read(8).withUnsafeBytes {UInt64(littleEndian:$0.loadUnaligned(as:UInt64.self))}
                if tag==0 {break}
                try! inbox.accept(tag,read:read)
                let size=RingLayout.ordinary.frame
                let common=inbox.received/size/2
                precondition(inbox.windows==common)
            }
            try! inbox.closeFrames()
            precondition(!copy.ready && copy.empty)
            let response=try! copy.receive(.pair,reply:true,staged:inbox,read:read)
            precondition(marker==response)
            try! StreamMemory.checkEOF(input)
            try! input.close()
            try! copy.seal()
        }
    }

    func verify(_ memory:StreamMemory,_ pair:DuoRecording) throws {
        let output=pipe.fileHandleForWriting,counts=try sink.finish()
        precondition(counts==["A":pair.a.report.frames,"B":pair.b.report.frames])
        try output.write(contentsOf:Data(count:8))
        try memory.send(.pair,result:marker,forwarded:counts) {try output.write(contentsOf:$0)}
        try output.close()
        precondition(done.wait(timeout:.now() + .seconds(8)) == .success)
        let received=try DuoRecording.fromMemory(copy)
        precondition(received.index==pair.index && copy.byteCount==memory.byteCount)
        for (a,b) in [(pair.a,received.a),(pair.b,received.b)] {
            precondition(a.report==b.report && a.image?.frames==b.image?.frames && a.overview==b.overview)
        }
    }
}

/// The virtual endpoints publish the exact C++ driver frames. Each waits
/// for the production reader to grant its ticket and copy the prior frame.
private final class Endpoint: @unchecked Sendable {
    let id:UInt64,name:String,data:Data
    let mem:UnsafeMutableRawPointer
    let h:UnsafeMutablePointer<PXIeRingHeader>,c:UnsafeMutablePointer<PXIeRingControl>
    let count,seconds:Int
    let front:RingFront?
    let start:[UInt64]
    var sent=0,previews=0
    var lastPreview=Data()
    var hostRate:Int?
    var seamStop:StreamStop?
    init(_ i:Int,_ file:URL,seconds:Int=8) throws {
        self.seconds=seconds
        id=UInt64(0x721+i)
        name=i==0 ? "A":"B"
        var raw=try Data(contentsOf:file,options:.mappedIfSafe)
        let tail=raw.count%RingWriter.frameBytes
        if tail==424+512 || tail==424+512+14*8 {
            let offset=raw.count-tail+424
            start=raw.withUnsafeBytes { b in
                (0..<64).map{b.loadUnaligned(fromByteOffset:offset+8*$0,as:UInt64.self)}
            }
            // The fixture may be a read-only mmap. Never compact it in place.
            var joined=Data(capacity:raw.count-512)
            joined.append(raw.prefix(offset))
            joined.append(raw.dropFirst(offset+512))
            raw=joined
        } else {start=[]}
        if raw.count%RingWriter.frameBytes==424+14*8 {
            let names=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                       "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
            let words=raw.suffix(14*8).withUnsafeBytes { buf in
                (0..<13).map { Int(buf.loadUnaligned(fromByteOffset:$0*8,as:UInt64.self)) }
            }+[1,5,0,1]
            var fields=Dictionary(uniqueKeysWithValues:zip(names.map{"RingFront"+$0},words))
            let proof=raw.suffix(8).withUnsafeBytes{$0.loadUnaligned(as:UInt64.self)}
            if proof != 0 {fields["RingFrontTermination"]=Int(proof)}
            var digest=String(repeating:i==0 ? "c":"f",count:64)
            if start.count==64 && PXIeDuoGateChoice(start[0]>>32) != 0 {
                fields["RingFrontGate"]=Int(start[0]>>32)
                fields["RingFrontLevel"]=Int(start[26]>>48)|Int(start[27]&0xffff0000)
                let setup=try Data(contentsOf:file.deletingLastPathComponent().appendingPathComponent(name+"-setup.bin"))
                digest=SHA256.hash(data:setup[128..<28800]).map{String(format:"%02x",$0)}.joined()
            }
            front=RingFront(binding:0x711+UInt64(i),tableSHA256:digest,fields:fields)
            data=raw.prefix(raw.count-14*8)
        } else { data=raw; front=nil }
        count=(data.count-424)/RingWriter.frameBytes
        mem=UnsafeMutableRawPointer.allocate(byteCount:PXIeRingBytes,alignment:16)
        mem.initializeMemory(as:UInt8.self,repeating:0,count:PXIeRingBytes)
        h=mem.assumingMemoryBound(to:PXIeRingHeader.self)
        c=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:PXIeRingPage/MemoryLayout<PXIeRingControl>.stride)
        c.initialize(repeating:PXIeRingControl(),count:PXIeRingPage/MemoryLayout<PXIeRingControl>.stride)
        precondition((count==0 && !start.isEmpty && PXIeDuoGateChoice(start[0]>>32) != 0) || (!start.isEmpty && [3,65,PXIeFlowTail+4].contains(count)) || count==4 || count==RingReport.limit(seconds) || (seconds==45 && count==PXIeFlowTail+4))
    }
    deinit {c.deinitialize(count:PXIeRingPage/MemoryLayout<PXIeRingControl>.stride);c.deallocate();mem.deallocate()}
    func reader(_ folder:URL,memory:StreamMemory?=nil) throws -> DuoReader {
        let w=try RingWriter(folder:folder,card:name,id:"0x"+String(id,radix:16),seconds:seconds,version:Int(PXIeStampAPI)-0x51600000+5,memory:memory)
        return DuoReader(testing:UnsafePointer(h),c,id:id,name:name,writer:w)
    }
    func produce(_ issue:String) throws -> [UInt64] {
        let began=DispatchTime.now()
        let end=began + .seconds(count>PXIeRingMaxCount ? 240:30)
        func wait(_ ok:()->Bool) throws {
            while !ok() {
                if PXIeDuoCancelled(c)>0 || DispatchTime.now()>=end {
                    FixtureRingState(h,UInt32(PXIeRingRejected))
                    throw DuoRecording.invalid
                }
                usleep(50)
            }
        }
        let wrong=name=="B" ? issue:""
        if wrong=="exit" {throw DuoRecording.invalid}
        h.pointee.api=UInt64(PXIeStampAPI)
        h.pointee.registry=wrong=="swapped" ? id-1:id
        h.pointee.limit=UInt32(wrong=="length" ? PXIeRingMaxCount:RingReport.limit(seconds))
        h.pointee.divisor=UInt32(wrong=="rate" ? 5000:RingReport.divider(seconds))
        h.pointee.duo=1
        FixtureRingState(h,UInt32(PXIeRingRunning))
        FixtureDuoOffer(h,wrong=="stale" ? 2:1)
        try wait {PXIeDuoReleased(c)==1}
        let gates=PXIeDuoStartGates(c)!
        func evidence(_ page:Int) {
            for j in 0..<32 {
                var v=start[page*32+j]
                if wrong=="held" && j==29 {v^=1<<56}
                if wrong=="finalHeld" && j==29 && page==1 {v^=1<<56}
                if wrong=="duration" && j==29 {v^=1<<24}
                if wrong=="closedDuration" && j==29 && page==1 {v^=1<<24}
                if wrong=="wrongGate" && j==0 {v^=1<<32}
                if wrong=="pulse" && j==0 {v=(v&0xffffffff)|(UInt64(PXIeLaunchListener)<<32)}
                if wrong=="codes" && j==26 {v^=1<<48}
                if wrong=="echo" && j==25 {v^=1<<32}
                if wrong=="stalled" && j==22 {v=start[21]}
                if wrong=="startedEarly" && j==18 {v|=1<<32}
                if wrong=="txOnB" && j==15 {v=start[12]}
                if wrong=="sameID" && j==1 {v-=1}
                if wrong=="noStop" && j==31 {v=0}
                if wrong=="missedPin" && j==29 && page==1 {v^=64}
                if wrong=="changedEnd" && j==18 && page==1 {v+=1}
                if wrong=="changedTicket" && j==2 {v+=1}
                if wrong=="missingStart" {v=0}
                mem.storeBytes(of:v,toByteOffset:PXIeRingStartOffset+(page*32+j)*8,as:UInt64.self)
            }
        }
        if !start.isEmpty {
            for i in 0..<(name=="A" ? PXIeLaunchSteps:PXIeDuoGateChoice(start[0]>>32) != 0 ? PXIeGateListenSteps:PXIeLaunchListenSteps) {
                if i==1 && wrong=="earlyExit" {throw DuoRecording.invalid}
                if i==1 && wrong=="skip" {PXIeAnnounceTest(gates+i+1,start[6])}
                let t=start[2+i*2]
                PXIeAnnounceTest(gates+i,t)
                try wait {PXIeReleased(gates+i)==t}
            }
            evidence(0)
        }
        for i in 0..<count {
            let request=UInt32(i+2)
            FixtureDuoOffer(h,request)
            try wait {PXIeDuoReleased(c)==request}
            if wrong=="reject" && i==1 {
                FixtureRingState(h,UInt32(PXIeRingRejected))
                throw DuoRecording.invalid
            }
            precondition(PXIeRingCopied(c)==i && PXIeRingStopping(c)==0)
            let item=mem.advanced(by:PXIeRingPage+(i%PXIeRingSlots)*PXIeRingSlotBytes)
            data.withUnsafeBytes { b in
                item.copyMemory(from:b.baseAddress!.advanced(by:i*RingWriter.frameBytes),byteCount:RingWriter.frameBytes)
            }
            if wrong=="gap" {
                for pos in [48,56] {
                    let t=item.load(fromByteOffset:pos,as:UInt64.self)
                    item.storeBytes(of:t+8000,toByteOffset:pos,as:UInt64.self)
                }
            }
            if wrong=="overlap" {
                for pos in [48,56] {
                    let t=item.load(fromByteOffset:pos,as:UInt64.self)
                    item.storeBytes(of:t-2300,toByteOffset:pos,as:UInt64.self)
                }
            }
            if i==2 {
                if wrong=="dropTag" {item.storeBytes(of:UInt32(0),toByteOffset:44,as:UInt32.self)}
                if wrong=="wrongTag" {item.storeBytes(of:UInt32(PXIeLaunchSource),toByteOffset:44,as:UInt32.self)}
                if wrong=="changeGate" {PXIeAnnounceTest(gates,1)}
                if wrong=="seam" {item.storeBytes(of:UInt16(0x8000),toByteOffset:320,as:UInt16.self)}
                if wrong=="newArm" {item.storeBytes(of:UInt64(1),toByteOffset:48,as:UInt64.self)}
                if wrong=="advance" {item.storeBytes(of:UInt64(1),toByteOffset:40,as:UInt64.self)}
            }
            // Simulate a UI request during A's first duplicate tail.
            if i==PXIeFlowTail {seamStop?.request()}
            sent+=1
            FixtureRingPublish(h,UInt32(i+1))
            try wait {PXIeRingCopied(c)==i+1}
        }
        if count>0 && count<RingReport.limit(seconds) {
            FixtureDuoOffer(h,UInt32(count+2))
            try wait {PXIeRingStopping(c)==1}
        }
        data.suffix(424).withUnsafeBytes { b in
            mem.advanced(by:32).copyMemory(from:b.baseAddress!.advanced(by:32),byteCount:384)
        }
        if !start.isEmpty {evidence(1)}
        FixtureRingState(h,UInt32(count==0 ? PXIeRingNoStart:PXIeRingDone))
        var summary=(0..<16).map {mem.load(fromByteOffset:32+8*$0,as:UInt64.self)}
        if wrong=="summary" {summary[10]^=1}
        return summary
    }
}

@main
struct DuoTests {
    static func reject(_ body:() throws ->Void) {
        do {try body();fatalError("invalid pair accepted")} catch {}
    }
    static func main() throws {
        let confirmed=Int(PXIeRingPulseConfirmAPI)
        for id in 0...255 {
            let w=(id<<24)|0x2003
            let cold=[0x61:0,0x62:2,0x63:0,0x64:2,0x65:0x4000,0x66:2]
            precondition(StartProof.selector(w,api:confirmed,stream:true,selected:0x2003)==cold[id])
            precondition(StartProof.selector(w,api:confirmed,stream:true,selected:3)==nil)
            precondition(StartProof.selector(w,api:confirmed,stream:false,selected:0x2003)==nil)
            precondition(StartProof.selector(w,api:confirmed-1,stream:true,selected:0x2003)==nil)
        }
        let tag=Int(PXIeRingPulseSetupAPI)
        let codes=[0x51a10000,0x51a20002,0x51a30000,0x51a30002,0x51a34000,0x51a40002]
        for code in 0...15 {
            for low in [0,1,2,3,0x4000,0xc076,0xc077,65535] {
                let w=0x51a00000+(code<<16)+low
                precondition(StartProof.selector(w,api:tag,stream:true)==(codes.contains(w) ? low:nil))
                precondition(StartProof.selector(w,api:confirmed-1,stream:true)==(codes.contains(w) ? low:nil))
                precondition(StartProof.selector(w,api:confirmed,stream:true,selected:w&0xff_ffff)==nil)
                precondition(StartProof.selector(w,api:tag,stream:false)==nil)
                precondition(StartProof.selector(w,api:tag-1,stream:true)==nil)
            }
        }
        for cold in [0,2,0x4000] {
            precondition(StartProof.selector(cold,api:tag,stream:true)==nil)
            precondition(StartProof.selector(cold,api:tag-1,stream:true)==cold)
            precondition(StartProof.selector(cold,api:tag,stream:false)==cold)
        }
        let input=URL(fileURLWithPath:CommandLine.arguments[1])
        let output=URL(fileURLWithPath:CommandLine.arguments[2])
        let fm=FileManager.default
        try fm.createDirectory(at:output,withIntermediateDirectories:false)
        if CommandLine.arguments.dropFirst(3).first=="--gated" {
            try gated(input:input,output:output)
            return
        }
        if CommandLine.arguments.dropFirst(3).first=="--paired-start" {
            try paired(input:input,output:output)
            return
        }
        let ramMode=CommandLine.arguments.dropFirst(3).first=="--ram"
        func run(_ issue:String,seconds:Int=8,full:Bool=false) throws -> DuoRecording {
            let timed=seconds != 8
            let early=(!timed || !full) && issue != "complete" && issue != "front" && issue != "loads"
            let shifted=(timed && ![10,40,60].contains(seconds)) || ["loads","brief","swappedPositions","missingTag","badProof"].contains(issue)
            let preset=shifted || ["front","short","lost","single","duplicate","wrong","mixed"].contains(issue)
            let memory=ramMode ? StreamMemory():nil
            let forwarding=try memory.flatMap { ram in
                ["complete","front","stop","short"].contains(issue) ? try LivePairCopy(ram,seconds:seconds):nil
            }
            let folder=memory?.folder ?? output.appendingPathComponent(issue)
            if !ramMode {try fm.createDirectory(at:folder,withIntermediateDirectories:false)}
            let tag=early ? "brief":"loads"
            let first=preset ? (early ? "shortA.bin":"frontA.bin"):(early ? "earlyA.bin":"a.bin")
            let second=preset && issue != "mixed" ? (early ? "shortB.bin":"frontB.bin"):(early ? "earlyB.bin":"b.bin")
            let repeated=issue=="pass1" || issue=="pass2"
            let x=repeated ? issue+"A.bin":timed ? "time\(seconds)A.bin":(shifted ? tag+"A.bin":first)
            let y=repeated ? issue+"B.bin":timed ? "time\(seconds)B.bin":(shifted ? tag+"B.bin":second)
            let a=try Endpoint(0,input.appendingPathComponent(x),seconds:seconds)
            let b=try Endpoint(1,input.appendingPathComponent(y),seconds:issue=="mismatch" ? 60:seconds)
            defer {
                if ["swapped","rate","length","mismatch"].contains(issue) {
                    precondition(PXIeDuoReleased(a.c)==0 && PXIeDuoReleased(b.c)==0)
                }
            }
            let ra=try a.reader(folder,memory:memory),rb=try b.reader(folder,memory:memory)
            let stop=StreamStop()
            if issue=="joinedStop" {a.seamStop=stop}
            if issue=="cancel" {stop.request()}
            let files=try DuoReader.run(ra,issue=="alias" ? ra:rb,stop:stop,preview:{ sample in
                precondition(sample.target==RingReport.logicalLimit(seconds) && sample.divisor==RingReport.divider(seconds))
                let endpoint=sample.card=="A" ? a:b
                precondition(sample.index==endpoint.previews && sample.data.count==PXIeStreamWindowBytes)
                if RingReport.wraps(seconds) {
                    let base=sample.index*PXIeStreamBlockBytes/2
                    sample.data.withUnsafeBytes { buf in
                        // Include the overlap and both sides of a slot boundary.
                        for j in [0,1,2047,2048,8191,15359,15487] {
                            let q=buf.loadUnaligned(fromByteOffset:j*2,as:Int16.self)
                            precondition(Int(q)>>6==(base+j)%73-(endpoint===a ? 0:64))
                        }
                    }
                }
                endpoint.lastPreview=sample.data
                endpoint.hostRate=sample.hostBytesPerSecond
                endpoint.previews+=1
                if early && issue != "joinedStop" && sample.card=="A" && sample.index==3 {stop.request()}
            },fronts:{
                precondition(a.sent==a.count && b.sent==b.count)
                if issue=="lost" {return []}
                if issue=="single" {return [a.front!]}
                if issue=="duplicate" {return [b.front!,b.front!]}
                if issue=="swappedPositions" {return [b.front!,a.front!]}
                if issue=="missingTag" || issue=="badProof" {
                    var bad=b.front!.fields
                    if issue=="missingTag" { bad["RingFrontKey"]! &= 0xffff }
                    else { bad["RingFrontAtArm"]! ^= 1<<16 }
                    return [a.front!,RingFront(binding:b.front!.binding,tableSHA256:b.front!.tableSHA256,fields:bad)]
                }
                if issue=="wrong" {
                    var bad=a.front!.fields
                    bad["RingFrontIdleChecks"]=2
                    return [RingFront(binding:123,tableSHA256:a.front!.tableSHA256,fields:bad),b.front!]
                }
                return [a.front,b.front].compactMap{$0}
            },perform:[{try a.produce(issue)},{try b.produce(issue)}])
            precondition(a.sent==b.sent && a.sent==a.count && files.count==2)
            let index=try DuoRecording.build(files[0],files[1])
            precondition(index.duration==seconds && index.divisor==RingReport.divider(seconds))
            precondition(index.requestedSeconds==(seconds==8 ? nil:seconds))
            precondition(index.fronts==(preset ? [a.front!,b.front!]:nil))
            precondition(index.timing.windowsPerCard==a.count && index.stoppedEarly==early)
            precondition(a.previews==b.previews && a.previews*3840==index.groupsPerCard)
            precondition(files.allSatisfy { $0.pages==(a.previews+31)/32 })
            precondition(index.timing.minIdleUS>0 && index.timing.maxTurnUS==850)
            reject {_=try DuoRecording.build(files[1],files[0])}
            reject {_=try DuoRecording.build(files[0],files[0])}
            reject {_=try RingFile.open(files[1].url)}
            let pair:DuoRecording
            if let memory {
                // Pairing is all-or-nothing, even when both individual files are valid.
                reject {_=try DuoRecording.fromMemory(memory)}
                for (ep,file) in zip([a,b],files) {
                    ep.mem.initializeMemory(as:UInt8.self,repeating:0xee,count:PXIeRingBytes)
                    precondition(file.matchesLastPreview(ep.lastPreview))
                    precondition(ep.hostRate==file.report.hostBytesPerSecond)
                }
                let sealed=try DuoRecording.fromMemory(memory,publishing:index)
                try memory.seal()
                reject {_=try DuoRecording.fromMemory(memory,publishing:index)}
                precondition(sealed.index==index && memory.ready && !sealed.url.isFileURL)
                try forwarding?.verify(memory,sealed)
                let result=Data("pair".utf8)
                var image=Data()
                try memory.send(.pair,result:result){image.append($0)}
                var offset=0
                let peer=StreamMemory(id:memory.id)
                let reply=try peer.receive(.pair,reply:true){n in
                    guard offset+n<=image.count else {throw DuoRecording.invalid}
                    defer {offset+=n}
                    return image.subdata(in:offset..<(offset+n))
                }
                precondition(offset==image.count && result==reply)
                try peer.seal()
                pair=try DuoRecording.fromMemory(peer)
                precondition(pair.a.matchesLastPreview(a.lastPreview) && pair.b.matchesLastPreview(b.lastPreview))
                let contents=try fm.contentsOfDirectory(atPath:output.path)
                precondition(contents.isEmpty)
                if issue=="short" {
                    let destination=output.appendingPathComponent("export")
                    let passes=CopyPasses(),progress=StreamSaveProgress()
                    try SD200ReadStage.$observer.withValue({passes.step($0)}) {
                        try peer.saveVerified(to:destination,progress:progress)
                    }
                    precondition(passes.verified==["A":pair.a.report.frames+1,"B":pair.b.report.frames+1])
                    precondition(progress.snapshot.stage == .publishing && !progress.requestStop())
                    guard let timing=progress.timing else {throw StreamMemory.invalid}
                    precondition(timing.waveforms==2 && timing.waveformBytes==pair.a.image!.count+pair.b.image!.count)
                    precondition(timing.metadataBytes>0 && timing.metadataBytes+timing.waveformBytes==peer.byteCount)
                    precondition(timing.writeUS>0 && timing.verifyUS>0 && timing.elapsedUS>=timing.writeUS+timing.verifyUS)
                    precondition(timing.waveformBytesPerSecond==timing.waveformBytes*1_000_000/timing.writeUS)
                    let collision=StreamSaveProgress()
                    reject {try memory.saveVerified(to:destination,progress:collision)}
                    precondition(collision.timing==nil)
                    print("Pair in RAM",peer.byteCount,"bytes, explicit write/sync",timing.writeUS,"µs, verify",timing.verifyUS,"µs")
                    let reopened=try DuoRecording.open(destination.appendingPathComponent(DuoRecording.filename))
                    precondition(reopened.index==pair.index && reopened.a.report==pair.a.report && reopened.b.report==pair.b.report)
                }
            } else {
                let saved=try DuoRecording.publish(folder,expected:index)
                pair=try DuoRecording.open(saved.url)
            }
            precondition(pair.index==index && pair.a.report==files[0].report && pair.b.report==files[1].report)
            if early && !ramMode {reject {_=try DuoRecording.publish(folder,expected:index)}}
            for (i,member) in [pair.a,pair.b].enumerated() {
                for page in 1...member.pages {
                    let p=try autoreleasepool {try member.page(page)}
                    for (c,values) in p.columns.enumerated() {
                        for j in values.indices {precondition(Int(values[j])==((p.firstGroup+j)*4+c)%73-i*64)}
                    }
                }
            }
            return pair
        }
        if ramMode {
            for issue in ["reject","rate","seam","lost"] {reject {_=try run(issue)}}
            let full=try run("complete")
            let early=try run("stop")
            reject {_=try DuoRecording.build(full.a,early.b)}
            reject {_=try DuoRecording.build(early.a,full.b)}
            let front=try run("front")
            let short=try run("short")
            reject {_=try DuoRecording.build(front.a,short.b)}
            reject {_=try DuoRecording.build(short.a,front.b)}
            print("Concurrent relay passed for both cards, including two early stops")
            print("RAM A+B full and early stop, front ends, seam faults, partial pairs, memory exchange, replay and explicit save verified")
            return
        }
        if CommandLine.arguments.dropFirst(3).first=="--series" {
            let first=try run("pass1",seconds:20,full:true)
            let second=try run("pass2",seconds:20)
            let stops=[first.a.report,first.b.report].map{Int($0.summary[2]&0xffffffff)}
            precondition(first.index.round==1 && first.index.continuation==nil)
            precondition(second.index.continuation == .init(round:2,previousStops:stops))
            precondition(second.a.report.trace[14]==UInt64(stops[0]) && second.b.report.trace[14]==0)
            precondition(second.a.report.validPrior && second.b.report.validPrior)
            precondition(!first.index.stoppedEarly && second.index.stoppedEarly)
            reject {_=try DuoRecording.build(first.a,second.b)}
            for member in [second.a,second.b] {
                let raw=try DuoRecording.bytes(member.report)
                var d=try JSONSerialization.jsonObject(with:raw) as! [String:Any]
                let v=member.report.summary[10]
                for bad in [v-1,v+3,UInt64(0x401),v^(1<<32)] {
                    var summary=member.report.summary
                    summary[10]=bad
                    d["summary"]=summary
                    let edited=try JSONDecoder().decode(RingReport.self,from:JSONSerialization.data(withJSONObject:d))
                    precondition(!edited.identityOK)
                }
            }
            print("Duo series: new control pages, full and stopped records, both prior cursor variants and wrong rounds checked")
            return
        }
        if CommandLine.arguments.count==4 && ["--stop-turn","--full-turn","--turn-180","--turn-900"].contains(CommandLine.arguments[3]) {
            let mode=CommandLine.arguments[3]
            let seconds=mode=="--turn-900" ? 900:mode=="--turn-180" ? 180:45
            let partial=mode=="--stop-turn"
            let result=try run(partial ? "joinedStop":"time"+String(seconds),seconds:seconds,full:!partial)
            let turns=seconds==45 ? 1:5
            let logical=partial ? 8739:seconds==45 ? 11719:46875
            precondition(result.index.stoppedEarly==partial && result.index.groupsPerCard==logical*3840)
            for file in [result.a,result.b] {
                precondition(file.report.frames==logical+3*turns && file.report.stats.matches==file.report.frames-turns-1)
                precondition(file.report.stats.retainedBytes==logical*30720 && file.report.logicalWindows==logical)
            }
            print("Both cards",mode,logical,"logical windows per card,",result.index.timing.windowsPerCard,
                  "physical,",result.index.groupsPerCard*8,"signed codes, preview, index and every page verified")
            return
        }
        if CommandLine.arguments.count==4 && ["--full-1250","--full-6250"].contains(CommandLine.arguments[3]) {
            let slow=CommandLine.arguments[3]=="--full-6250"
            for t in (slow ? [20,150]:[4,10,30]) {
                let pair=try run("time\(t)",seconds:t,full:true)
                let index=pair.index
                precondition(!index.stoppedEarly && index.divisor==(slow ? 6250:1250) && index.requestedSeconds==t)
                precondition(index.timing.windowsPerCard==RingReport.limit(t))
                precondition(index.groupsPerCard==3840*RingReport.limit(t))
                print(slow ? "5 µs nominal group period":"1 µs nominal group period",t,"s",index.timing.windowsPerCard,"windows per card",8*index.groupsPerCard,"codes")
            }
            return
        }
        if CommandLine.arguments.count==4 && CommandLine.arguments[3]=="--full-duo" {
            let long=try run("time300",seconds:300,full:true)
            precondition(long.index.timing.windowsPerCard==7813 && long.a.pages==245)
            print("300 s pair: 15,626 windows, 490 pages and 240,015,360 signed codes passed")
            return
        }
        let version=Int(PXIeStampAPI)-0x51600000+5
        precondition(RingReport.duoDurations(version:147)==[8])
        precondition(RingReport.duoDurations(version:165)==[8,16,40,60,120,300])
        precondition(RingReport.duoDurations(version:169)==[4,8,10,16,30,40,60,120,300])
        precondition(RingReport.duoDurations(version:198)==[4,8,10,16,20,30,40,60,120,150,300])
        precondition(RingReport.duoDurations(version:version)==[4,8,10,16,20,30,40,45,60,120,150,180,300,900])
        for t in RingReport.durations+[0,3,7,17,299,301] {
            precondition((RingReport.duoSelector(t,version:147) != nil)==(t==8))
            let method=RingReport.duoSelector(t,version:version)
            precondition((method != nil)==RingReport.duoDurations.contains(t))
            if let key=method {
                precondition(PXIeDuoSelector(UInt32(key))==1 && PXIeRingLimit(UInt32(key))==RingReport.limit(t))
                precondition(PXIeRingDivisor(UInt32(key))==RingReport.divider(t))
            }
        }
        var timed:[DuoRecording]=[]
        for seconds in RingReport.duoDurations where seconds != 8 {
            let pair=try run("time\(seconds)",seconds:seconds)
            let check=try pair.codeReport()
            precondition(check.codeCount==122880 && check.index.stoppedEarly)
            if pair.index.divisor==1250 || pair.index.divisor==6250 {
                for member in [pair.a,pair.b] {
                    var legacy=try JSONSerialization.jsonObject(with:JSONEncoder().encode(member.report)) as! [String:Any]
                    legacy["probeVersion"]=RingReport.wraps(seconds) ? 198:pair.index.divisor==6250 ? 169:165
                    let old=try JSONDecoder().decode(RingReport.self,from:JSONSerialization.data(withJSONObject:legacy))
                    precondition(!old.validPrior)
                }
            }
            for old in timed {reject {_=try DuoRecording.build(old.a,pair.b)}}
            timed.append(pair)
        }
        let full=try run("complete")
        precondition(full.index.groupsPerCard==4001280 && full.b.pages==33)
        let short=try run("stop")
        precondition(short.index.groupsPerCard==15360)
        let parallel=try run("front")
        let brief=try run("short")
        precondition(parallel.index.groupsPerCard==4001280 && brief.index.groupsPerCard==15360)
        precondition(parallel.index.fronts?.map(\.rangeMV)==[10000,10000] && brief.index.fronts?.map(\.bandMHz)==[175,300])
        for mode in ["loads","brief"] {
            let pair=try run(mode)
            guard let fronts=pair.index.fronts else {throw DuoRecording.invalid}
            precondition(fronts.map(\.rangeMV)==[1000,2000])
            precondition(fronts.map(\.bandwidthMHz)==[[175,175],[300,500]])
            precondition(fronts.map(\.impedanceOhms)==[[50,1000000],[1000000,50]])
            precondition(fronts.map(\.coupling)==[["AC","DC"],["DC","AC"]])
            precondition(fronts[0].steps(version:Int(PXIeStampAPI)-0x51600000+5)==[-2,1])
            precondition(fronts[1].steps(version:Int(PXIeStampAPI)-0x51600000+5)==[3,-4])
            for member in [pair.a,pair.b] {
                var legacy=try JSONSerialization.jsonObject(with:JSONEncoder().encode(member.report)) as! [String:Any]
                legacy["probeVersion"]=145
                let old=try JSONDecoder().decode(RingReport.self,from:JSONSerialization.data(withJSONObject:legacy))
                precondition(!old.validPrior)
            }
        }
        reject { _=try DuoRecording.build(brief.a,short.b) }
        reject { _=try DuoRecording.build(short.a,brief.b) }
        for mode in ["swappedPositions","missingTag","badProof","lost","single","duplicate","wrong","mixed","alias","cancel","exit","stale","swapped","rate","length","mismatch","reject","overlap","gap","seam","newArm","advance","summary"] {
            reject {_=try run(mode)}
            precondition(!fm.fileExists(atPath:output.appendingPathComponent(mode+"/AB.pxduo").path))
        }
        let t=short.index.timing
        var turns=[short.a.turns,short.b.turns]
        let a=t.arms[0]
        func check(_ arms:[RingArmTime]) {
            reject {_=try DuoTiming(arms:arms,turns:turns,first:[2000,2000],last:[44000,44000])}
        }
        check([])
        check([.init(beginUS:0,endUS:1),t.arms[1]])
        check([.init(beginUS:1,endUS:UInt64.max),t.arms[1]])
        check([a,.init(beginUS:a.beginUS+8000,endUS:a.endUS+8000)])
        turns[1][1]=turns[0][1]
        check(t.arms)
        print("Duo streaming: \(RingReport.duoDurations.count) durations, 1,042 legacy pairs, two-card stop and 23 timing, order and data faults passed")
    }
}

extension DuoTests {
    static var sharedDuration:Int {
        CommandLine.arguments.dropFirst(4).first.map{Int($0)!} ?? 20
    }
    static func gated(input:URL,output:URL) throws {
        let stepped=CommandLine.arguments.dropFirst(5).first=="--step"
        let loaded=CommandLine.arguments.dropFirst(5).first=="--loaded"
        for i in 0...255 {
            let key=0x2000|i
            let valid=[1,2,67,68].contains(i)
            let found=RingReport.duoSelector(20,version:225,sharedStart:true,gateKey:key)
            precondition(found==(valid ? PXIeRingDuoStepTwenty:nil))
            precondition(RingReport.duoSelector(20,version:224,sharedStart:true,gateKey:key)==nil)
            precondition(RingReport.duoSelector(20,version:225,gateKey:key)==nil)
            for t in [40,150,900] {
                precondition(RingReport.duoSelector(t,version:225,sharedStart:true,gateKey:key)==nil)
            }
        }
        let held=loaded || CommandLine.arguments.dropFirst(5).first=="--held"
        let relative=held || CommandLine.arguments.dropFirst(5).first=="--level"
        var valid=0
        for key in 4096..<8192 {
            let n=((key>>2)&255)-100
            let width=[10,4,20,40][(key>>10)&3]
            let allowed=n<=100 && abs(n+(key&2==0 ? -width:width))<=110
            if allowed {valid+=1}
            precondition(RingReport.duoSelector(20,version:215,sharedStart:true,gateKey:key)==nil)
            precondition(RingReport.duoSelector(20,version:216,gateKey:key)==nil)
            for t in [20,150,900] {
                precondition((RingReport.duoSelector(t,version:216,sharedStart:true,gateKey:key) != nil)==allowed)
            }
        }
        precondition(valid==3056)
        for d in RingReport.duoDurations {
            let supported=[20,150,900].contains(d)
            for k in [nil,1,68] as [Int?] {
                precondition((RingReport.duoSelector(d,version:213,sharedStart:true,gateKey:k) != nil)==(d==20))
                precondition((RingReport.duoSelector(d,version:214,sharedStart:true,gateKey:k) != nil)==supported)
            }
        }
        precondition(RingReport.duoSelector(20,version:213,sharedStart:true,gateKey:1)==PXIeRingDuoGateTwenty)
        for n in [0,69,Int.min,Int.max] {
            precondition(RingReport.duoSelector(20,version:213,sharedStart:true,gateKey:n)==nil)
        }
        for n in 1...68 {
            precondition(RingReport.duoSelector(20,version:212,sharedStart:true,gateKey:n)==nil)
            precondition(RingReport.duoSelector(20,version:213,gateKey:n)==nil)
        }
        var denied=0
        func run(_ group:String,_ issue:String="") throws {
            let folder=output.appendingPathComponent(group+issue)
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
            func endpoint(_ i:Int) throws -> Endpoint {
                let kind=issue=="mix" && i==1 ? (group=="quiet" ? "short":"quiet"):group
                let name=i==0 ? "A":"B"
                return try Endpoint(i,input.appendingPathComponent(name+"-"+kind+".bin"),seconds:sharedDuration)
            }
            let a=try endpoint(0),b=try endpoint(1)
            let requested=stepped ? (group=="full" ? 0x2044:0x2001):relative ? (group=="quiet" ? 6907:group=="short" ? 5524:7289):
                                     (group=="quiet" ? 68:group=="short" ? 33:2)
            let actual=issue=="otherKey" ? 3:requested
            var tags=[a,b].enumerated().map{ i,r in
                PXIeDuoGateTag(i==0 ? 1:0,UInt64(r.front!.fields["RingFrontKey"]!&65535),UInt64(actual),UInt64(PXIeStampAPI))
            }
            if issue=="frontA" || issue=="frontB" {
                let i=issue=="frontA" ? 0:1
                tags[i]=PXIeDuoGateTag(i==0 ? 1:0,5000,UInt64(actual),UInt64(PXIeStampAPI))
            }
            if issue=="omitPreset" {tags.removeLast()}
            var positions=loaded ? [1430,2761]:held ? [150+256,201+512]:[0,0]
            if issue=="wrongLoad" {positions[1]^=2048}
            precondition(!issue.isEmpty || positions==[a.front!.tag,b.front!.tag])
            if issue=="omitHeld" {positions.removeLast()}
            if issue=="wrongHeld" {positions[1]^=256}
            if issue=="badHeld" {positions[0]=168}
            let now=[a,b].map{$0.start[11]>0 ? $0.start[11]:$0.start[9]}.max()!+200
            if issue=="stale" {PXIeAnnounceTest(PXIeDuoStartGates(a.c),1)}
            defer {
                if !issue.isEmpty && !["noStop","missedPin","summary","codes","closedDuration","finalHeld"].contains(issue) {
                    precondition(a.sent==0 && b.sent==0,"premature copy "+issue)
                    precondition(PXIeDuoReleased(a.c)<2 && PXIeDuoReleased(b.c)<2)
                }
            }
            var noStart:DuoNoStart?
            let stop=StreamStop()
            if sharedDuration==900 && a.count==PXIeFlowTail+4 {a.seamStop=stop}
            let logical=sharedDuration==900 && a.count>0 ? Int(PXIeFlowLogical(UInt32(a.count))):a.count
            let threads=try [a.reader(folder),b.reader(folder)]
            let files=try DuoReader.run(threads[0],threads[1],stop:stop,preview:{ update in
                let side=update.card=="A" ? a:b
                precondition(update.index==side.previews)
                side.previews+=1
                if side===b && a.seamStop==nil && b.count<RingReport.limit(sharedDuration) && b.previews==logical {stop.request()}
            },fronts:{[a.front!,b.front!]},sharedStart:true,gateKey:actual,gateTags:tags,gatePositions:positions,quiet:{ noStart=$0 },startTime:{now},
            perform:[{try a.produce(issue)},{try b.produce(issue)}])
            if group=="quiet" {
                guard let report=noStart else {throw DuoRecording.invalid}
                let reopened=try DuoNoStart.open(folder,key:actual)
                precondition(files.isEmpty && a.previews==0 && b.previews==0 && reopened==report)
                precondition(reopened.waveformBytes==0 && !reopened.phaseVerified && reopened.cards.allSatisfy{$0.validNoStart && !$0.identityOK})
                precondition(reopened.cards.allSatisfy{!$0.hasPairedColumns})
                let url=folder.appendingPathComponent(DuoNoStart.filename)
                let encoded=try DuoRecording.bytes(report)
                reject {_=try DuoNoStart.published(folder,key:actual)}
                try (encoded+Data([32])).write(to:url,options:.withoutOverwriting)
                reject {_=try DuoNoStart.published(folder,key:actual)}
                try encoded.write(to:url,options:.atomic)
                let saved=try DuoNoStart.published(folder,key:actual)
                precondition(saved==report)
                reject {_=try DuoNoStart.open(folder,key:4)}
                reject {_=try DuoNoStart.checked(report.cards.reversed(),key:actual)}
            } else {
                guard files.count==2 && noStart==nil else {throw DuoRecording.invalid}
                let index=try DuoRecording.build(files[0],files[1])
                precondition(index.format=="SD200U03" && index.timing.start?.comparatorKey==requested &&
                             index.timing.start?.pulses==0 && index.timing.triggerShared && !index.timing.phaseVerified)
                let saved=try DuoRecording.publish(folder,expected:index)
                let reopened=try DuoRecording.open(saved.url)
                precondition(reopened.index==index && a.sent==a.count && b.sent==b.count && a.count==b.count)
                precondition(a.previews==logical && b.previews==logical && index.groupsPerCard==logical*3840)
                precondition(index.duration==sharedDuration && index.stoppedEarly==(a.count<RingReport.limit(sharedDuration)))
                precondition(files.allSatisfy{$0.report.identityOK && $0.report.hasPairedColumns == !stepped && !$0.report.validNoStart})
                reject {_=try DuoNoStart.open(folder,key:actual)}
                let conflict=folder.appendingPathComponent("A-no-start.json")
                try Data().write(to:conflict,options:.withoutOverwriting)
                reject {_=try DuoRecording.open(saved.url)}
                try FileManager.default.removeItem(at:conflict)
            }
            if !issue.isEmpty {fatalError("accepted gate fault "+issue)}
            for running in [true,false] {
                let n=running ? 0:32
                let pair=[a,b].map{RingStart(words:Array($0.start[n..<(n+32)]))}
                let ids=[a.id,b.id],expired=group=="quiet"
                precondition(RingStart.gatePair(pair,ids:ids,running:running,expired:expired,seconds:sharedDuration))
                precondition(!RingStart.gatePair(pair,ids:ids,running:running,expired:!expired,seconds:sharedDuration))
                precondition(!RingStart.gatePair(pair,ids:ids,running:running,expired:expired,seconds:sharedDuration==20 ? 150:20))
                if stepped {
                    precondition(pair[0].primeUS>=60000 && pair[0].otherUS>30000 && pair[0].gateChecks>=2)
                    precondition(pair[1].primeUS==0 && pair[1].otherUS==0)
                    for (i,j,keep,extra) in [(0,27,40,59999),(0,28,41,2000),(1,27,40,61000),(1,28,41,32000)] {
                        var words=pair[i].words,bad=pair
                        words[j]=(words[j]&((UInt64(1)<<keep)-1)) | (UInt64(extra)<<keep)
                        bad[i]=RingStart(words:words)
                        precondition(!RingStart.gatePair(bad,ids:ids,running:running,expired:expired,seconds:sharedDuration))
                        denied+=1
                    }
                }
                for i in 0...1 {
                    for j in 0..<32 {
                        var values=pair[i].words,bad=pair
                        values[j]=UInt64.max
                        bad[i]=RingStart(words:values)
                        precondition(!RingStart.gatePair(bad,ids:ids,running:running,expired:expired,seconds:sharedDuration))
                        denied+=1
                    }
                }
            }
        }
        for group in ["short","quiet","full"] {try run(group)}
        for group in ["short","quiet"] {
            for issue in ["mix","stale","earlyExit","txOnB","sameID","startedEarly","echo","skip","missingStart",
                          "noStop","missedPin","summary","otherKey","wrongGate","pulse","codes","duration","closedDuration","frontA","frontB","omitPreset",
                          "omitHeld","wrongLoad","wrongHeld","badHeld","held","finalHeld"] {
                reject {try run(group,issue)}
                denied+=1
            }
        }
        print("Analog paired reader: \(sharedDuration) s profile, verified twin no-start, \(denied) rejected inputs")
    }

    static func paired(input:URL,output:URL) throws {
        precondition(RingReport.duoSelector(20,version:204,sharedStart:true)==PXIeRingDuoStartTwenty)
        precondition(RingReport.duoSelector(20,version:204)==PXIeRingDuoTwenty)
        precondition(RingReport.duoSelector(20,version:203,sharedStart:true)==nil)
        for seconds in RingReport.duoDurations where seconds != 20 {
            precondition(RingReport.duoSelector(seconds,version:204,sharedStart:true)==nil)
        }
        let fm=FileManager.default
        var trials=0
        func run(_ issue:String,front:Bool,full:Bool) throws {
            let folder=output.appendingPathComponent(issue)
            try fm.createDirectory(at:folder,withIntermediateDirectories:false)
            func endpoint(_ number:Int) throws -> Endpoint {
                let suffix=(front ? "-front":"")+(full ? "":"-short")+".bin"
                return try Endpoint(number,input.appendingPathComponent((number==0 ? "A":"B")+suffix),seconds:sharedDuration)
            }
            let a=try endpoint(0),b=try endpoint(1)
            if issue=="stale" {PXIeAnnounceTest(PXIeDuoStartGates(a.c),1)}
            if issue=="staleStop" {
                b.mem.storeBytes(of:UInt64(1),toByteOffset:PXIeRingStartOffset+256,as:UInt64.self)
            }
            let stop=StreamStop()
            defer {
                if ["echo","stalled","startedEarly","txOnB","sameID","changedTicket","missingStart",
                    "skip","earlyExit","stale","staleStop","duration"].contains(issue) {
                    precondition(a.sent==0 && b.sent==0)
                    precondition(PXIeDuoReleased(a.c)<2 && PXIeDuoReleased(b.c)<2)
                }
            }
            let readers=try [a.reader(folder),b.reader(folder)]
            let files=try DuoReader.run(readers[0],readers[1],stop:stop,preview:{ sample in
                let card=sample.card=="A" ? a:b
                precondition(sample.index==card.previews && sample.divisor==6250)
                card.previews+=1
                if card===b && b.count<RingReport.limit(sharedDuration) && b.previews==b.count {stop.request()}
            },fronts:{[a.front,b.front].compactMap{$0}},sharedStart:true,startTime:{10_135_500},
            perform:[{try a.produce(issue)},{try b.produce(issue)}])
            precondition(a.sent==a.count && b.sent==b.count && a.previews==a.count && b.previews==b.count)
            let index=try DuoRecording.build(files[0],files[1])
            precondition(index.duration==sharedDuration && index.divisor==6250 && index.stoppedEarly==(a.count<RingReport.limit(sharedDuration)))
            precondition(index.format=="SD200U02" && index.timing.start?.route=="PXI_Trig0" &&
                         index.timing.triggerShared && !index.timing.phaseVerified)
            let saved=try DuoRecording.publish(folder,expected:index)
            let reopened=try DuoRecording.open(saved.url)
            precondition(reopened.index==index && reopened.a.report==files[0].report && reopened.b.report==files[1].report)
            precondition(reopened.index.fronts?.count==(front ? 2:nil))
            let both=[reopened.a,reopened.b]
            for (i,f) in both.enumerated() {
                guard let evidence=f.report.sharedStart else {fatalError()}
                precondition(evidence.source==(i==0) && !f.report.synchronized && !f.report.calibrated)
                precondition(evidence.words==Array((i==0 ? a:b).start.suffix(32)))
                let pair=evidence.words[24]
                let low=UInt64(front ? (i==0 ? 0x66002003:0x6603c077):0x64000003)
                precondition(pair==low | ((low&0xff_ffff)<<32))
                for mask:UInt64 in [1,1<<24,1<<32,1<<56,0x80<<24] {
                    var r=f.report, w=evidence.words
                    w[24] ^= mask
                    r.sharedStart=RingStart(words:w)
                    precondition(!r.identityOK)
                }
                if front && i==0 {
                    // Even identical readings of 0x2003 need the exact
                    // setup pair and a confirmed idle receiver on release.
                    for (k,value) in [(24,UInt64(0x200364002003)),(25,(evidence.words[25]&0xffffffff00000000)|2)] {
                        var r=f.report, w=evidence.words
                        w[k]=value
                        r.sharedStart=RingStart(words:w)
                        precondition(!r.identityOK)
                    }
                }
                for k in evidence.words.indices {
                    var w=evidence.words
                    w[k]=UInt64.max
                    var r=f.report
                    r.sharedStart=RingStart(words:w)
                    precondition(!r.identityOK)
                }
                for page in 1...f.pages {
                    let p=try autoreleasepool {try f.page(page)}
                    for (col,column) in p.columns.enumerated() {
                        for k in column.indices {precondition(Int(column[k])==((p.firstGroup+k)*4+col)%73-i*64)}
                    }
                }
            }
        }
        for problem in ["echo","stalled","startedEarly","txOnB","sameID","noStop","missedPin","changedEnd",
                        "changedTicket","missingStart","earlyExit","skip","dropTag","wrongTag","changeGate",
                        "newArm","advance","seam","stale","staleStop","summary","gap","reject","duration","closedDuration"] {
            reject {try run(problem,front:false,full:false)}
            precondition(!fm.fileExists(atPath:output.appendingPathComponent(problem+"/AB.pxduo").path))
            trials+=1
        }
        for front in [false,true] {
            for full in [false,true] {
                let name=(front ? "front":"raw")+(full ? "-all":"-short")
                try run(name,front:front,full:full)
            }
        }
        print("Dual start: four pairs, 8 streams replayed, \(trials) corrupt coordinators, metadata and windows rejected")
    }
}
