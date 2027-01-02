#if PXIE_NATIVE_DESK || PXIE_TEST_ROLLING
import Foundation
import IOKit

// Single-card Live: only the receiver touches the driver mapping. The
// serial writer returns private slots in the same order as they arrived.
private final class RollingHistoryWriter: @unchecked Sendable {
    private final class Slot: @unchecked Sendable {
        let bytes:UnsafeMutableRawPointer
        init(_ size:Int) throws {
            guard let p=malloc(size) else {throw RollingMemory.invalid}
            bytes=p
            // Fault in the private pages before the driver is armed.
            p.initializeMemory(as:UInt8.self,repeating:0,count:size)
        }
        deinit {free(bytes)}
    }
    private let queue=DispatchQueue(label:"ScopeDesk.Live.history",qos:.userInitiated)
    private let slots:[Slot]
    private let space:DispatchSemaphore
    private let memory:RollingMemory
    private var next=0
    private var failure:Error? // serial queue only

    init(_ memory:RollingMemory) throws {
        let count=8,size=memory.rate.block
        try StreamMemory.require(count*size)
        self.memory=memory
        slots=try (0..<count).map {_ in try Slot(size)}
        space=DispatchSemaphore(value:count)
    }

    func stage(_ data:Data,tail:Data,at start:UInt64,frames:Int,highWater:Int,us:UInt64,
               backlog:RollingBacklog,acknowledge:()->Bool) throws {
        let count=data.count
        guard count==memory.rate.block else {throw RollingMemory.invalid}
        space.wait()
        let slot=slots[next]
        data.withUnsafeBytes {src in slot.bytes.copyMemory(from:src.baseAddress!,byteCount:count)}
        // The wrap tail and overlap already have private storage.
        guard acknowledge() else {space.signal();throw RollingMemory.invalid}
        next=(next+1)%slots.count
        memory.beginHistoryWrite()
        queue.async { [self] in
            defer {memory.endHistoryWrite();space.signal()}
            guard failure==nil else {return}
            do {
                let copy=Data(bytesNoCopy:slot.bytes,count:count,deallocator:.none)
                try memory.append(copy,tail:tail,at:start,frames:frames,highWater:highWater,
                                  us:us,backlog:backlog) {true} // already acknowledged
            } catch {
                failure=error
                memory.requestStop()
            }
        }
    }

    func finish() throws {
        try queue.sync {if let failure {throw failure}}
    }
}

/// Runs on the consuming thread. A bounded suffix is the only state retained
/// from an old CPU slot. No Data object referencing that slot can escape ACK.
final class RollingReader: @unchecked Sendable {
    private let dataPage,controlPage:RingMapping?
    private let header:UnsafePointer<PXIeRingHeader>
    private let control:UnsafeMutablePointer<PXIeRingControl>
    private let id:UInt64
    private let card:String
    private let memory:RollingMemory
    private let rate:RollingRate
    private let round:Int,previous:UInt64,centers:UInt32,load:Int
    private let returned=DispatchSemaphore(value:0)
    private var used=false,failure:Error?
    private var ack=0,index=0,maximumMasterUS=0,high=0
    private var oldPath=PXIeRollingPath()
    private var oldCursor:UInt64=0,last:UInt64=0,consumed:UInt64=0
    private var prior=Data(),tail=Data()
    private var started:UInt64=0,selector:UInt64=0
    private var paired:Bool {PXIeRollingPaired(selector) != 0}
    private var backlog:RollingBacklog?
    private var writer:RollingHistoryWriter?

    init(_ conn:io_connect_t,id:UInt64,card:String,round:Int,previous:UInt64,centers:UInt32,memory:RollingMemory,load:Int=0) throws {
        self.load=load
        let rate=memory.rate
        let a=try RingMapping(conn,payload:true,large:rate.large,eight:rate.large)
        let b=try RingMapping(conn,payload:false)
        guard a.address+UInt64(rate.mappedBytes)<=b.address || b.address+UInt64(PXIeRingPage)<=a.address,
              let h=UnsafePointer<PXIeRingHeader>(bitPattern:UInt(a.address)),
              let c=UnsafeMutablePointer<PXIeRingControl>(bitPattern:UInt(b.address)) else {throw RollingMemory.invalid}
        dataPage=a;controlPage=b;header=h;control=c
        self.id=id;self.card=card;self.rate=rate;self.memory=memory
        self.round=round;self.previous=previous;self.centers=centers
    }

    #if PXIE_TEST_ROLLING
    init(test h:UnsafePointer<PXIeRingHeader>,control:UnsafeMutablePointer<PXIeRingControl>,memory:RollingMemory,
         centers:UInt32,card:String="A",id:UInt64=0xcafe,round:Int=1,previous:UInt64=0) {
        load=0
        dataPage=nil;controlPage=nil;header=h;self.control=control
        self.id=id;self.card=card;rate=memory.rate;self.memory=memory
        self.round=round;self.previous=previous;self.centers=centers
    }
    #endif

    private func consume(validated:(UInt64,UInt64,Int)throws->Void={_,_,_ in}) throws {
        let ordinal=UInt32(index)
        var path=PXIeRollingPath()
        guard PXIeRollingAt(rate.selector,ordinal,&path) != 0,
              let p=PXIeRollingRead(header,control,selector,id,ordinal),
              let info=PXIeRollingClock(header)?.pointee,
              info.front==UInt32(PXIeRollingFront|(load<<26)),info.round==round,info.previous==previous,info.centers==centers,info.method==selector else {throw RollingMemory.invalid}
        let meta=UnsafeRawPointer(p).assumingMemoryBound(to:UInt64.self)
        let v=UnsafeBufferPointer(start:meta,count:PXIeRingWords)
        let receipt=Int(v[6]&0xffffffff)
        guard v[0]==UInt64(index)|(UInt64(path.seek)<<32),
              v[1]>=last,v[1]<=v[2],v[2]<=v[4],v[4]<v[5],v[5]-last<UInt64(PXIeRollingWindowUS(selector)),
              v[3]>oldCursor,PXIeRollingWithin(&path,v[3]) != 0,
              index==0 || PXIeRollingWithin(&oldPath,v[3]) != 0,
              v[6]>>32==UInt64(0xc03 ^ load),receipt>=ack,receipt<=index,index-receipt<PXIeBulkSlots,
              !paired || receipt==index,
              v[7]==path.start,path.width==rate.block+PXIeStreamOverlap
        else {throw RollingMemory.invalid}
        let address=UnsafeMutableRawPointer(mutating:p.advanced(by:PXIeRingWords*8))
        let samples=Data(bytesNoCopy:address,count:Int(path.width),deallocator:.none)
        guard prior.count==path.overlap,
              prior.isEmpty || prior==samples.prefix(prior.count),
              index==0 || !prior.isEmpty || path.part==2 else {
            throw ScopeError("Live DMA overlap samples did not match. Capture stopped")
        }
        let transfer=try DMAWave.checkRing(samples,card:card,id:"0x"+String(id,radix:16),
                                link:Array(v[8..<24]),details:Array(v[24..<40]),offset:Int(path.seek),
                                doubleWindow:false,bulkWindow:true,largeWindow:rate.large,
                                eightWindow:rate.large,turn:path.ordinal)
        maximumMasterUS=max(maximumMasterUS,transfer.masterUS)
        var next=PXIeRollingPath()
        let overlap=PXIeRollingAt(rate.selector,ordinal+1,&next) != 0 ? Int(next.overlap):0
        guard overlap<=samples.count else {throw RollingMemory.invalid}
        // A publication follows DMA completion, PCI master disable, guard
        // and seam checks in the driver. Check the publication, payload,
        // overlap, offsets and absolute transfer interval before ACK.
        let count=Int(path.keep)
        guard path.skip+path.keep<=path.width else {throw RollingMemory.invalid}
        if path.part==PXIeTurnOrdinary {
            guard count==rate.block,path.skip==0,path.start==consumed+UInt64(tail.count),
                  path.end==path.start+UInt64(count) else {throw RollingMemory.invalid}
        } else if path.part==1 {
            guard tail.isEmpty,count>0,path.start+UInt64(path.skip)==consumed else {throw RollingMemory.invalid}
        } else {
            guard count==0,(path.part==0 && tail.isEmpty) || (path.part==2 && !tail.isEmpty)
            else {throw RollingMemory.invalid}
        }
        try validated(v[4],v[5],transfer.masterUS)
        // Force a separate allocation before the driver can reuse this slot.
        prior=Data(bytes:address+samples.count-overlap,count:overlap)
        ack=receipt
        high=max(high,index+1-ack)
        last=v[5]
        oldCursor=v[3]
        oldPath=path
        let distance=RollingBacklog(v[3]-path.ready,after:backlog)
        backlog=distance
        // Leave half a device slot for outstanding DMA and the boundary
        // copies. STOP is only accepted at a verified ordinary window.
        if distance.tripped {
            if !paired {PXIeRingStop(control)}
            memory.requestStop()
        }
        if path.part==PXIeTurnOrdinary {
            if let writer {
                try writer.stage(samples.prefix(count),tail:tail,at:consumed,frames:index+1,
                                 highWater:high,us:last,backlog:distance) {
                    PXIeRollingAck(control,ordinal)==1
                }
            } else {
                // Paired operation retains its synchronous interlocked permits.
                try memory.append(samples.prefix(count),tail:tail,at:consumed,frames:index+1,
                                  highWater:high,us:last,backlog:distance) {
                    PXIeRollingAck(control,ordinal)==1
                }
            }
            tail=Data()
            consumed=path.end
        } else {
            if path.part==1 {tail=Data(bytes:address+Int(path.skip),count:count)}
            guard PXIeRollingAck(control,ordinal)==1 else {throw RollingMemory.invalid}
        }
        index+=1
    }

    private var bufferFilled: Bool { memory.stopAfterBytes.map { consumed >= $0 } ?? false }

    private func drain(durationUS:UInt64?,stop:StreamStop?) throws {
        while true {
            let state=PXIeRingState(header)
            if state==PXIeRingRejected || state==PXIeRingDone {return}
            guard state==0 || state==PXIeRingRunning else {throw RollingMemory.invalid}
            if state==PXIeRingRunning {
                memory.updateCalibration(control)
                if bufferFilled || memory.stopRequested || stop?.requested==true || (durationUS.map {last >= $0} ?? false) {
                    PXIeRingStop(control)
                }
                if PXIeRingCount(header)>index {
                    try autoreleasepool {try consume()}
                    continue
                }
            }
            // No polling of the device. Sleep only the CPU reader and exit
            // promptly if the call returned without a terminal publication.
            if returned.wait(timeout:.now() + .microseconds(state==0 ? 1000:350)) == .success {return}
        }
    }

    private func prepare(_ durationUS:UInt64?,paired:Bool) throws {
        guard !used,(1...65535).contains(round),id>0,["A","B"].contains(card),
              !memory.stopRequested,memory.progress.bytes==0,
              (durationUS ?? 1)>0,PXIeRingState(header)==0,PXIeRingCount(header)==0,
              PXIeRingCopied(control)==0,PXIeRingStopping(control)==0,
              PXIeDuoOffer(header)==0,PXIeDuoCancelled(control)==0,PXIeDuoReleased(control)==0,
              !paired || memory.sampledInput==nil,
              let method=paired ? rate.pairSelector:memory.selector else {throw RollingMemory.invalid}
        memory.updateCalibration(control)
        selector=method
        used=true
    }

    func run(durationUS:UInt64?,stop:StreamStop?=nil,perform:() throws -> [UInt64]) throws -> RollingReceipt {
        try prepare(durationUS,paired:false)
        var valid=false
        defer {
            if !valid {memory.discard()}
            _=dataPage?.close()
            _=controlPage?.close()
        }
        writer=try RollingHistoryWriter(memory)
        #if os(macOS)
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled,.latencyCritical],
                                                          reason:"ScopeDesk Live DMA receive")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        #endif
        defer {writer=nil}
        let entered=DispatchSemaphore(value:0),group=DispatchGroup()
        group.enter()
        let receiver=Thread {
            defer {group.leave()}
            entered.signal()
            do {try self.drain(durationUS:durationUS,stop:stop)}
            catch {
                self.failure=error
                PXIeRingStop(self.control)
            }
        }
        receiver.name="ScopeDesk.Live.receive"
        receiver.qualityOfService = .userInteractive
        receiver.start()
        entered.wait()
        started=DispatchTime.now().uptimeNanoseconds
        let result=Result {try perform()}
        returned.signal()
        group.wait()
        let elapsed=(DispatchTime.now().uptimeNanoseconds-started)/1000
        try writer?.finish()
        if let failure {throw failure}
        let receipt=try finish(result.get(),elapsed:elapsed,launch:nil)
        try unmap()
        valid=true
        return receipt
    }

    private func unmap() throws {
        let a=dataPage?.close() ?? true,b=controlPage?.close() ?? true
        guard a,b else {throw ScopeError("Could not unmap live data or control pages")}
    }
    private func finish(_ x:[UInt64],elapsed:UInt64,launch:RingStart?) throws -> RollingReceipt {
        guard x.count==16,paired==(launch != nil) else {throw RollingMemory.invalid}
        let metrics=memory.finalProgress()
        var final=oldPath
        let summary=withUnsafeBytes(of:header.pointee.summary) {Array($0.bindMemory(to:UInt64.self))}
        guard PXIeRingState(header)==PXIeRingDone,PXIeRingStopping(control)==1,
              PXIeRingCount(header)==index,PXIeRingCopied(control)==index,index>0,
              PXIeRollingBoundary(rate.selector,UInt32(index)) != 0,
              metrics.frames==index,metrics.bytes==consumed,tail.isEmpty,last>0,
              summary==x,x[0]==UInt64(index)|(1<<32),x[1]==UInt64(round)|(selector<<32),
              x[2]==previous,x[3]>=64,x[3]<UInt64(rate.block+PXIeStreamOverlap+PXIeStreamGuard+64),
              x[4]>oldCursor,x[5]>=x[4],PXIeRollingWithin(&final,x[4])==1,
              PXIeRollingWithin(&final,x[5])==1,x[6]==last,x[7]==consumed,
              x[8]==UInt64(high)|(UInt64(index)<<32),x[9]==0x1f00007c7f,
              x[10]==UInt64(PXIeRollingRatio(selector))|(1<<32),
              x[11]>UInt64(10*index),x[12]>UInt64(4*index),x[13]==UInt64(PXIeRollingComplete)<<32,x[14]==0,x[15]==0 else {
            let stage=x[13]>>32,code=x[13]&0xffffffff,issue=x[15]&0xffffffff
            throw ScopeError("Live DMA stop verification failed (\(index) frames, phase \(stage), error \(code), transfer \(issue))")
        }
        let receipt=RollingReceipt(card:card,registryID:"0x"+String(id,radix:16),
                              version:Int(PXIeStampAPI)-0x51600000+5,round:round,rate:rate,
                              capacityBytes:metrics.capacity,retainedBytes:metrics.retained,
                              acquiredBytes:consumed,firstGroup:metrics.groups.lowerBound,
                              droppedFromHistory:consumed-UInt64(metrics.retained),
                              frames:index,laps:Int(metrics.laps),peakOutstanding:high,maximumMasterUS:maximumMasterUS,
                              startCursor:x[3],previousStop:previous,finalCursor:x[4],stopCursor:x[5],
                              elapsedUS:last,elapsedHostUS:elapsed,nominalBytesPerSecond:memory.nominalBytesPerSecond,
                              measuredBytesPerSecond:Double(consumed)*1e6/Double(last),
                              sampleIntervalNS:Double(rate.period)/2,
                              centers:[Int(centers&65535),Int(centers>>16)],restored:true,backlog:backlog,launch:launch,
                              resizeFloor:metrics.retained<metrics.capacity && UInt64(metrics.retained)<consumed
                                  ? consumed-UInt64(metrics.retained):nil,sampledInput:memory.sampledInput)
        try receipt.validateForReplay()
        return receipt
    }
}

// The caller owns all reader mappings until all synchronous driver calls
// have returned. The shared event defines sample index zero. A compatible
// pair may read the same window concurrently, never different windows.
extension RollingReader {
    private var regions:[Range<UInt>] {
        let a=UInt(bitPattern:header),b=UInt(bitPattern:control)
        return [a..<a+UInt(rate.mappedBytes),b..<b+UInt(PXIeRingPage)]
    }
    private func proof(_ closed:Bool) throws -> RingStart {
        guard let p=PXIeDuoStartWords(header,closed ? 1:0) else {throw StartProof.invalid}
        return RingStart(words:Array(UnsafeBufferPointer(start:p,count:PXIeRingStartWords)))
    }

    static func runPair(_ boards:[RollingReader],durationUS:UInt64?,stop:StreamStop?=nil,
                        now:()->UInt64=JointExchange.now,
                        perform:[JointExchange.Call]) throws -> [RollingReceipt] {
        guard boards.count==2 else {throw RollingMemory.invalid}
        return try runGroup(boards,durationUS:durationUS,stop:stop,now:now,perform:perform)
    }

    /// A and B are wire roles (source / listener). Each reader has its own
    /// registry ID, mappings, ring cursor, rearm history and final receipt.
    static func runGroup(_ boards:[RollingReader],durationUS:UInt64?,stop:StreamStop?=nil,
                         now:()->UInt64=JointExchange.now,
                         perform:[JointExchange.Call]) throws -> [RollingReceipt] {
        let regions=boards.flatMap(\.regions)
        let pages=boards.compactMap {PXIeDuoStartGates($0.control)}
        let ids=boards.map(\.id)
        guard (2...256).contains(boards.count),perform.count==boards.count,pages.count==boards.count,
              Set(ids).count==boards.count,boards[0].card=="A",boards[0].rate.pairSelector != nil,
              Set(boards.map {ObjectIdentifier($0.memory)}).count==boards.count,
              boards.dropFirst().allSatisfy({$0.card=="B" && $0.rate==boards[0].rate &&
                  $0.memory.capacity==boards[0].memory.capacity &&
                  $0.memory.stopAfterBytes==boards[0].memory.stopAfterBytes}),
              regions.indices.allSatisfy({ i in regions.dropFirst(i+1).allSatisfy { !$0.overlaps(regions[i]) } }),
              pages.allSatisfy({JointExchange.fresh($0,fixed:true)}),stop?.requested != true
        else {throw RollingMemory.invalid}
        for d in boards {
            try d.prepare(durationUS,paired:true)
            for closed in [false,true] {
                guard try d.proof(closed).words.allSatisfy({$0==0}) else {throw StartProof.invalid}
            }
        }
        let jobs=perform.map(JointExchange.Worker.init)
        var joined=false,valid=false
        defer {
            if !joined {
                for d in boards {PXIeDuoCancel(d.control)}
                for p in pages {for i in 0..<PXIeLaunchSteps {PXIeCancel(p+i)}}
                for job in jobs {job.finish()}
            }
            for d in boards {
                if !valid {d.memory.discard()}
                _=d.dataPage?.close()
                _=d.controlPage?.close()
            }
        }
        guard jobs.allSatisfy({$0.prepare()}),stop?.requested != true,
              !boards.contains(where:{$0.memory.stopRequested}) else {throw RollingMemory.invalid}
        let began=DispatchTime.now().uptimeNanoseconds
        jobs.forEach {$0.begin()}
        let gates=try LaunchExchange.drive(pages,jobs:jobs,now:now)
        // No PCI reads here. Shorten only the shared-page handoff in
        // the paired rates with less than 30 ms between full windows.
        let poll:TimeInterval=boards[0].rate.divisor<40 ? 0.00002:0.0001
        func until(_ ready:()->Bool) throws {
            let limit=DispatchTime.now()+DispatchTimeInterval.microseconds(PXIeRollingLeaseUS)
            while !ready() {
                guard DispatchTime.now()<limit,!jobs.contains(where:{$0.ended}),
                      boards.allSatisfy({PXIeRingState($0.header)==PXIeRingRunning &&
                              PXIeDuoCancelled($0.control)==0 && PXIeRingStopping($0.control)==0})
                else {throw RollingMemory.invalid}
                Thread.sleep(forTimeInterval:poll)
            }
        }
        func offered(_ n:UInt32) throws {
            try until {boards.allSatisfy({PXIeDuoOffer($0.header)==n+1})}
            for board in boards {board.memory.updateCalibration(board.control)}
            guard LaunchExchange.stable(pages,offered:gates),boards.allSatisfy({d in
                d.index==n && PXIeRingState(d.header)==PXIeRingRunning &&
                PXIeRingCount(d.header)==n && PXIeRingCopied(d.control)==n &&
                PXIeDuoReleased(d.control)==n && PXIeDuoCancelled(d.control)==0 &&
                PXIeRingStopping(d.control)==0
            }) else {throw RollingMemory.invalid}
        }
        try offered(0)
        let running=try boards.map {try $0.proof(false)}
        let listeners=boards.indices.dropFirst()
        let starts=try listeners.map {i -> DuoStart in
            let start=try DuoStart.check([running[0],running[i]],ids:[ids[0],ids[i]],running:true,
                                         liveRearm:[boards[0].previous != 0,boards[i].previous != 0])
            guard start.pulses==1,start.source=="A",start.route=="PXI_Trig0" else {throw StartProof.invalid}
            return start
        }
        for i in boards.indices {
            for j in 0..<PXIeLaunchSteps {
                guard running[i].words[2+2*j]==gates[i][j] else {throw StartProof.invalid}
            }
        }
        var index:UInt32=0
        let formats=try boards.map {d -> UInt64 in
            guard let t=PXIeRollingTransfersAt(d.header) else {throw RollingMemory.invalid}
            let format=t.pointee.format
            guard format==0 || format==PXIeRollingFormat(UInt32(d.selector)) else {throw RollingMemory.invalid}
            return format
        }
        let parallel=boards.count==2 && formats.allSatisfy {$0 != 0}
        var progress=RollingParallelDMA()
        var transferred=listeners.reduce(running[0].words[11]) {max($0,running[$1].words[7])}
        func permit(_ d:RollingReader) throws {
            guard !jobs.contains(where:{$0.ended}),LaunchExchange.stable(pages,offered:gates),
                  PXIeRollingPermit(d.header,d.control,d.selector,d.id,index)==1 else {throw RollingMemory.invalid}
        }
        while true {
            let floor=transferred
            try permit(boards[0])
            if parallel {try permit(boards[1])}
            var source=PXIeRollingDMA()
            for (i,d) in boards.enumerated() {
                try until {PXIeRingCount(d.header)==index+1}
                try autoreleasepool {
                    try d.consume {first,last,master in
                        let arm=running[i].words[12]
                        guard last<=UInt64.max-arm,arm+first >= (parallel ? floor:transferred),
                              PXIeRollingTransfersAt(d.header)?.pointee.format==formats[i] else {throw StartProof.invalid}
                        transferred=max(transferred,arm+last)
                        if formats[i] != 0 {
                            var slot=PXIeRollingDMA()
                            guard PXIeRollingProgress(d.header,index,&slot)==1,
                                  PXIeRollingDMAValid(&slot,index,UInt32(d.rate.block+PXIeStreamOverlap),
                                      arm+first,arm+last,UInt64(master))==1 else {throw StartProof.invalid}
                            if parallel {
                                if i==0 {source=slot} else {progress.include(source,slot)}
                            }
                        }
                        // Older drivers and larger fan-outs retain serial permits.
                        if !parallel && i+1<boards.count {
                            guard PXIeRingState(d.header)==PXIeRingRunning,PXIeDuoCancelled(d.control)==0,
                                  PXIeRingCopied(d.control)==index,PXIeRingStopping(d.control)==0 else {throw RollingMemory.invalid}
                            try permit(boards[i+1])
                        }
                    }
                }
            }
            index+=1
            try offered(index)
            let finished=durationUS.map {limit in boards.contains {$0.last>=limit}} ?? false
            if PXIeRollingBoundary(boards[0].selector,index)==1 &&
                (finished || boards.allSatisfy({$0.bufferFilled}) || stop?.requested==true || boards.contains(where:{$0.memory.stopRequested})) {
                for d in boards {PXIeRingStop(d.control)}
                break
            }
        }
        for job in jobs {job.finish()}
        joined=true
        let elapsed=(DispatchTime.now().uptimeNanoseconds-began)/1000
        guard LaunchExchange.stable(pages,offered:gates) else {throw StartProof.invalid}
        let reports=try boards.enumerated().map {i,d in
            let final=try d.proof(true)
            guard final.finishes(running[i]),try d.proof(false)==running[i],
                  PXIeDuoCancelled(d.control)==0,PXIeDuoReleased(d.control)==index,
                  PXIeDuoOffer(d.header)==index+1,final.words[31]>=transferred else {throw StartProof.invalid}
            var report=try d.finish(jobs[i].value(),elapsed:elapsed,launch:final)
            if parallel {report.parallelDMA=progress}
            return report
        }
        for i in listeners {
            guard try reports[0].validatePair(reports[i])==starts[i-1] else {throw StartProof.invalid}
        }
        for d in boards {try d.unmap()}
        valid=true
        return reports
    }
}
#endif
