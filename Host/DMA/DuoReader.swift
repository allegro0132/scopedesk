import Foundation
import IOKit

/// The signed coordinator is the only writer of these two control pages.
/// All tickets are one-shot. The caller joins both RPCs before unmapping.
final class DuoReader {
    private let payload,commands:RingMapping?
    fileprivate let header:UnsafePointer<PXIeRingHeader>
    fileprivate let control:UnsafeMutablePointer<PXIeRingControl>
    let id:UInt64
    let name:String
    let writer:RingWriter
    private var consumed=false
    fileprivate private(set) var arm:RingArmTime?

    init(connection:io_connect_t,id:UInt64,name:String,writer:RingWriter) throws {
        let a=try RingMapping(connection,payload:true),b=try RingMapping(connection,payload:false)
        guard let h=UnsafePointer<PXIeRingHeader>(bitPattern:UInt(a.address)),
              let c=UnsafeMutablePointer<PXIeRingControl>(bitPattern:UInt(b.address))
        else {throw DuoRecording.invalid}
        payload=a;commands=b;header=h;control=c
        self.id=id;self.name=name;self.writer=writer
    }

    #if PXIE_TEST_PREVIEW
    init(testing h:UnsafePointer<PXIeRingHeader>,_ c:UnsafeMutablePointer<PXIeRingControl>,
         id:UInt64,name:String,writer:RingWriter) {
        payload=nil;commands=nil;header=h;control=c
        self.id=id;self.name=name;self.writer=writer
    }
    #endif

    private var limit:Int {RingReport.limit(writer.seconds)}
    private var divider:Int {RingReport.divider(writer.seconds)}
    private var deadline:Int {RingReport.deadline(writer.seconds)}
    private var expectedMode:Bool {
        header.pointee.limit==limit && header.pointee.divisor==divider && header.pointee.duo==1
    }
    fileprivate var fresh:Bool {
        !consumed && id != 0 && writer.frames==0 && !writer.failed &&
        MemoryLayout<PXIeRingFrame>.size==RingWriter.frameBytes && MemoryLayout<PXIeRingHeader>.size==424 &&
        PXIeRingState(header)==0 && PXIeRingCount(header)==0 && PXIeDuoOffer(header)==0 &&
        header.pointee.duo==0 && PXIeRingStopping(control)==0 && PXIeRingCopied(control)==0 &&
        PXIeDuoCancelled(control)==0 && PXIeDuoReleased(control)==0
    }

    fileprivate var regions:[Range<UInt>] {
        let p=UInt(bitPattern:header),q=UInt(bitPattern:control)
        return [p..<(p+UInt(PXIeRingBytes)),q..<(q+UInt(PXIeRingPage))]
    }

    fileprivate func release(_ turn:UInt32) throws {
        guard expectedMode,PXIeDuoRelease(header,control,id,turn,UInt32(divider),UInt32(limit))==1 else {throw DuoRecording.invalid}
    }

    fileprivate func copy(_ index:Int,_ start:UInt64,prior:UInt64,
                          joiner:inout RingPreviewJoiner) throws -> (ScopeUpdate?,UInt64) {
        guard expectedMode,writer.frames==index,let frame=PXIeRingRead(header,control,id,UInt32(limit),UInt32(index)),
              PXIeDuoOffer(header)==index+2 || PXIeDuoOffer(header)==index+3,
              PXIeRingCount(header)==index+1,PXIeDuoReleased(control)==index+2
        else {throw DuoRecording.invalid}
        var raw=writer.copySlot(UnsafeRawPointer(frame))
        let time=JointExchange.now()
        guard time>=start else {throw DuoRecording.invalid}
        let (begin,end,progress,epoch,armed)=raw.withUnsafeBytes { p in
            (p.loadUnaligned(fromByteOffset:8,as:UInt32.self),
             p.loadUnaligned(fromByteOffset:12,as:UInt32.self),
             p.loadUnaligned(fromByteOffset:24,as:UInt32.self),
             p.loadUnaligned(fromByteOffset:48,as:UInt64.self),
             p.loadUnaligned(fromByteOffset:56,as:UInt64.self))
        }
        guard RingArmTime(beginUS:epoch,endUS:armed).valid,begin<end,end<deadline,
              epoch+UInt64(begin)>=prior, payload==nil || (epoch>=start && epoch+UInt64(end)<=time)
        else {throw DuoRecording.invalid}
        let interval=RingArmTime(beginUS:epoch,endUS:armed)
        guard index==0 || arm==interval else {throw DuoRecording.invalid}
        arm=interval
        try writer.appendOwned(&raw,receivedUS:time-start,published:UInt32(index+1))
        guard PXIeRingAcknowledge(control,UInt32(index))==1 else {throw DuoRecording.invalid}
        writer.acknowledged(raw,index:index)
        let data=raw.subdata(in:PXIeRingWords*8..<RingWriter.frameBytes)
        let completed=epoch+UInt64(end)
        // Preserve all physical reads, but publish only a verified logical
        // block, including its trailing overlap, to the live monitor.
        guard let block=try joiner.accept(index,data) else {return (nil,completed)}
        let point=ScopeUpdate(card:name,index:block.0,atUS:Int(end),progress:Int(progress),data:block.1,
                              target:RingReport.logicalLimit(writer.seconds),divisor:divider,
                              hostBytesPerSecond:writer.hostBytesPerSecond)
        return (point,completed)
    }

    private func startProof(closed:Bool) throws -> RingStart {
        guard let ptr=PXIeDuoStartWords(header,closed ? 1:0) else {throw StartProof.invalid}
        return RingStart(words:Array(UnsafeBufferPointer(start:ptr,count:PXIeRingStartWords)))
    }

    fileprivate func finish(_ result:[UInt64],front:RingFront?,launch:RingStart?) throws -> RingFile {
        guard PXIeRingState(header)==PXIeRingDone,writer.frames>0,expectedMode,
              PXIeRingCount(header)==writer.frames,PXIeRingCopied(control)==writer.frames,
              PXIeDuoCancelled(control)==0,PXIeDuoReleased(control)==writer.frames+1,
              PXIeRingStopping(control)==(writer.frames==limit ? 0:1)
        else {throw DuoRecording.invalid}
        func vector(_ i:Int) -> [UInt64] {
            (0..<16).map { UnsafeRawPointer(header).load(fromByteOffset:32+128*i+8*$0,as:UInt64.self) }
        }
        let summary=vector(0),control=vector(1),trace=vector(2)
        guard summary==result else {throw DuoRecording.invalid}
        let closed=commands?.close() ?? true,other=payload?.close() ?? true
        guard closed && other else {throw ScopeError("Dual-board data regions were not fully unmapped")}
        return try writer.finish(summary:summary,control:control,trace:trace,origin:payload==nil ? "fixture":"directDMA",front:front,sharedStart:launch)
    }

    private func noStart(_ result:[UInt64],front:RingFront,launch:RingStart) throws -> RingReport {
        guard expectedMode,PXIeRingState(header)==PXIeRingNoStart,writer.frames==0,
              PXIeRingCount(header)==0,PXIeRingCopied(control)==0,PXIeDuoOffer(header)==1,
              PXIeDuoReleased(control)==1,PXIeDuoCancelled(control)==0,PXIeRingStopping(control)==0
        else {throw DuoRecording.invalid}
        func vector(_ i:Int) -> [UInt64] {
            (0..<16).map { UnsafeRawPointer(header).load(fromByteOffset:32+128*i+8*$0,as:UInt64.self) }
        }
        let summary=vector(0),control=vector(1),trace=vector(2)
        guard summary==result else {throw DuoRecording.invalid}
        let closed=commands?.close() ?? true,other=payload?.close() ?? true
        guard closed && other else {throw DuoRecording.invalid}
        return try writer.finishNoStart(summary:summary,control:control,trace:trace,
            origin:payload==nil ? "fixture":"directDMA",front:front,sharedStart:launch)
    }

    /// Copy A then B per pair. The producer publishes only after engine
    /// shutdown and BME clear. A failed copy never releases the next turn.
    static func run(_ a:DuoReader,_ b:DuoReader,stop:StreamStop,
                    preview:@Sendable (ScopeUpdate)->Void,fronts:() throws -> [RingFront]={[]},
                    sharedStart:Bool=false,gateKey:Int?=nil,gateTags:[UInt32]=[],gatePositions:[Int]=[0,0],
                    quiet:((DuoNoStart)throws->Void)?=nil,
                    startTime:()->UInt64=JointExchange.now,
                    perform:[JointExchange.Call]) throws -> [RingFile] {
        let boards=[a,b]
        let regions=boards.flatMap(\.regions)
        let limit=a.limit
        guard a.writer.seconds==b.writer.seconds,a.writer.version==b.writer.version,
              RingReport.duoSelector(a.writer.seconds,version:a.writer.version,sharedStart:sharedStart,gateKey:gateKey) != nil,
              (gateKey==nil)==(quiet==nil),
              gatePositions.count==2,
              gateKey==nil ? gateTags.isEmpty && gatePositions==[0,0] : gateTags.count==2 && gateTags.indices.allSatisfy({
                  let tag=gateTags[$0]
                  guard let offset=UInt64(exactly:gatePositions[$0]),
                        PXIeDuoGatePositions(UInt64(tag),offset,UInt64(PXIeStampAPI)) != 0 else {return false}
                  return Int(PXIeDuoGateChoice(UInt64(tag)))==gateKey && (PXIeDuoSource(tag) != 0)==($0==0)
              }),
              perform.count==2,a.id != b.id,a.name=="A",b.name=="B",a.writer !== b.writer,
              a.fresh,b.fresh,!stop.requested,(a.payload==nil)==(b.payload==nil),
              regions.indices.allSatisfy({ i in regions.dropFirst(i+1).allSatisfy { !$0.overlaps(regions[i]) } })
        else {throw DuoRecording.invalid}
        let gates=sharedStart ? boards.compactMap {PXIeDuoStartGates($0.control)}:[]
        guard !sharedStart || (gates.count==2 && gates.allSatisfy({JointExchange.fresh($0,fixed:true)}))
        else {throw DuoRecording.invalid}
        if sharedStart {
            for d in boards {
                for done in [true,false] {
                    guard try d.startProof(closed:done).words.allSatisfy({$0==0}) else {throw StartProof.invalid}
                }
            }
        }
        a.consumed=true;b.consumed=true
        let jobs=perform.map { JointExchange.Worker($0) }
        var joined=false
        defer {
            if !joined {
                for d in boards {PXIeDuoCancel(d.control)}
                for page in gates {for i in 0..<PXIeLaunchSteps {PXIeCancel(page+i)}}
                for worker in jobs {worker.finish()}
            }
        }
        guard jobs.allSatisfy({$0.prepare()}),!stop.requested else {throw DuoRecording.invalid}
        func wait(_ us:Int,_ ready:()->Bool) throws {
            let deadline=DispatchTime.now()+DispatchTimeInterval.microseconds(us)
            while DispatchTime.now()<deadline {
                for i in boards.indices {
                    let state=PXIeRingState(boards[i].header)
                    if state==PXIeRingRejected {throw DuoRecording.invalid}
                    if jobs[i].ended {
                        _=try jobs[i].value()
                        let final=PXIeRingState(boards[i].header)
                        guard final==PXIeRingDone || (gateKey != nil && final==PXIeRingNoStart) else {throw DuoRecording.invalid}
                    }
                }
                if ready() {return}
                Thread.sleep(forTimeInterval:0.0001)
            }
            throw ScopeError("Dual-board stream handoff timed out")
        }
        let start=JointExchange.now()
        guard start>0 else {throw DuoRecording.invalid}
        for job in jobs {job.begin()}
        try wait(500_000) { boards.allSatisfy {PXIeDuoOffer($0.header)==1} }
        guard !stop.requested,boards.allSatisfy({
            $0.expectedMode && $0.header.pointee.registry==$0.id && $0.header.pointee.api==PXIeStampAPI
        }) else {throw DuoRecording.invalid}
        for d in boards {try d.release(1)}
        let ids=boards.map(\.id)
        var tickets=[[UInt64]](),live=[RingStart]()
        if sharedStart {
            tickets=try LaunchExchange.drive(gates,jobs:jobs,analog:gateKey != nil,now:startTime)
            // No transfer grant until both endpoints have left the common
            // start handshake, released the line and sampled a fresh cursor.
            try wait(gateKey==nil ? PXIeDuoLimitUS:500_000) {
                boards.allSatisfy {PXIeDuoOffer($0.header)==2 || (gateKey != nil && PXIeRingState($0.header)==PXIeRingNoStart)}
            }
            if let key=gateKey,let quiet,boards.contains(where:{PXIeRingState($0.header)==PXIeRingNoStart}) {
                guard boards.allSatisfy({PXIeRingState($0.header)==PXIeRingNoStart}),
                      LaunchExchange.stable(gates,offered:tickets,analog:true) else {throw StartProof.invalid}
                try wait(500_000) {jobs.allSatisfy{$0.ended}}
                for job in jobs {job.finish()}
                joined=true
                let results=try jobs.map{try $0.value()}
                let before=try boards.map{try $0.startProof(closed:false)}
                let after=try boards.map{try $0.startProof(closed:true)}
                guard RingStart.gatePair(before,ids:ids,running:true,expired:true,seconds:a.writer.seconds),
                      RingStart.gatePair(after,ids:ids,expired:true,seconds:a.writer.seconds) else {throw StartProof.invalid}
                for i in boards.indices {
                    guard before[i].tag==gateTags[i],before[i].heldTag==gatePositions[i],
                          before[i].edgeKey==key,after[i].finishes(before[i]),
                          tickets[i]==(0..<PXIeLaunchSteps).map({before[i].words[2+$0*2]}),
                          a.payload==nil || (before[i].words[30]>=start && after[i].words[31]<=JointExchange.now())
                    else {throw StartProof.invalid}
                }
                let pair=try fronts()
                guard pair.count==2,pair[0].binding != pair[1].binding else {throw DuoRecording.invalid}
                let reports=try boards.indices.map{try boards[$0].noStart(results[$0],front:pair[$0],launch:after[$0])}
                try quiet(DuoNoStart.checked(reports,key:key))
                return []
            }
            guard !stop.requested,boards.allSatisfy({ PXIeRingCount($0.header)==0 &&
                PXIeRingState($0.header)==PXIeRingRunning && PXIeDuoReleased($0.control)==1 }),
                LaunchExchange.stable(gates,offered:tickets,analog:gateKey != nil) else {throw StartProof.invalid}
            live=try boards.map {try $0.startProof(closed:false)}
            guard try DuoStart.check(live,ids:ids,running:true,seconds:a.writer.seconds).comparatorKey==gateKey else {throw StartProof.invalid}
            for i in boards.indices {
                guard gateKey==nil || (live[i].tag==gateTags[i] && live[i].heldTag==gatePositions[i]),
                      tickets[i]==(0..<PXIeLaunchSteps).map({live[i].words[2+$0*2]}),
                      a.payload==nil || (live[i].words[30]>=start &&
                        live[i].lastAck<=JointExchange.now()) else {throw StartProof.invalid}
            }
        }
        var prior:UInt64=0
        var joiners=boards.map {RingPreviewJoiner(limit:$0.limit)}
        for i in 0..<limit {
            // The UI's Stop is honored at a pair boundary, even when it
            // arrived between the two transfers. A turn at the slot
            // boundary requires both tail copies and both head copies.
            if stop.requested && PXIeDuoBoundary(UInt32(limit),UInt32(i))==1 {
                for d in boards {PXIeRingStop(d.control)}
                break
            }
            for (card,d) in boards.enumerated() {
                try wait(PXIeDuoLimitUS) {PXIeDuoOffer(d.header)==i+2}
                if sharedStart && !LaunchExchange.stable(gates,offered:tickets,analog:gateKey != nil) {throw StartProof.invalid}
                try d.release(UInt32(i+2))
                try wait(PXIeDuoLimitUS) {PXIeRingCount(d.header)==i+1}
                let (update,end)=try d.copy(i,start,prior:prior,joiner:&joiners[card])
                if sharedStart && d.arm != live[card].arm {throw StartProof.invalid}
                if i==0,d===b {
                    // Require a tight arm interval before allowing a second
                    // turn. The first two transfers are already serialized.
                    guard let x=a.arm,let y=b.arm,
                          max(x.endUS,y.endUS)-min(x.beginUS,y.beginUS)<UInt64(PXIeDuoMaxArmGapUS)
                    else {throw DuoRecording.invalid}
                }
                prior=end
                if let update {preview(update)}
            }
        }
        try wait(500_000) {jobs.allSatisfy {$0.ended}}
        for worker in jobs {worker.finish()}
        joined=true
        let results=try jobs.map {try $0.value()}
        guard joiners.allSatisfy({$0.finished}),a.writer.frames==b.writer.frames,
              PXIeDuoBoundary(UInt32(limit),UInt32(a.writer.frames))==1,
              a.writer.frames==limit || stop.requested
        else {throw DuoRecording.invalid}
        // Both jobs must have stopped and released their input paths before
        // either front-end receipt is checked against the binding.
        var launches=[RingStart]()
        if sharedStart {
            guard LaunchExchange.stable(gates,offered:tickets,analog:gateKey != nil) else {throw StartProof.invalid}
            launches=try boards.map {try $0.startProof(closed:true)}
            _=try DuoStart.check(launches,ids:ids,seconds:a.writer.seconds)
            for i in boards.indices {
                guard try live[i]==boards[i].startProof(closed:false),launches[i].finishes(live[i]),
                      a.payload==nil || launches[i].words[31]<=JointExchange.now() else {throw StartProof.invalid}
            }
        }
        let pair=try fronts()
        guard pair.isEmpty || (pair.count==2 && pair[0].binding != pair[1].binding)
        else {throw DuoRecording.invalid}
        return try boards.indices.map {i in
            try boards[i].finish(results[i],front:pair.isEmpty ? nil:pair[i],launch:sharedStart ? launches[i]:nil)
        }
    }
}
