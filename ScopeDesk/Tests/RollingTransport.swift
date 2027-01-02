import Foundation

/// Exercise the production Swift reader at every selector. The PCI model
/// provides every header and receipt. Rebuild its periodic sample sequence
/// in RAM to avoid writing several GiB of test waveforms to the file system.
extension RollingTests {
    enum Defect {
        case none, tailCopy, headCopy, staleCursor, missingTail, wrongLength
    }

    @discardableResult
    static func transportSchedule(_ directory:URL,rate:RollingRate,defect:Defect = .none,paced:Bool=false,
                                  lastLag:UInt64?=nil,member:FleetPlan.Member?=nil) throws -> RollingMemory? {
        let pressure=(lastLag ?? 0)>=RollingBacklog.limit
        let source=directory.appendingPathComponent("\(rate.rawValue).transport")
        let records=try Data(contentsOf:source)
        let offset=MemoryLayout<PXIeRollingInfo>.stride
        let headerBytes=PXIeRingWords*8
        let stride=headerBytes+16
        let frames=(records.count-offset-128)/stride
        let lap=Int(PXIeRollingLapSize(rate.selector))
        let laps=rate == .mb667 ? 17:1
        precondition(records.count==offset+frames*stride+128 && frames==lap*laps+3)
        let info=records.withUnsafeBytes {$0.loadUnaligned(as:PXIeRollingInfo.self)}
        let memory=try RollingMemory(rate:rate,capacityMiB:member?.windowMiB ?? (rate.large ? 128:16))
        let raw=UnsafeMutableRawPointer.allocate(byteCount:rate.mappedBytes,alignment:16)
        raw.initializeMemory(as:UInt8.self,repeating:0,count:rate.mappedBytes)
        defer {raw.deallocate()}
        let h=raw.assumingMemoryBound(to:PXIeRingHeader.self)
        let c=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
        c.initialize(to:PXIeRingControl())
        defer {c.deinitialize(count:1);c.deallocate()}
        let reader=RollingReader(test:h,control:c,memory:memory,centers:info.centers,id:member?.id.registryID ?? 0xcafe)
        let payload=(0..<(rate.block/2+PXIeStreamOverlap/2+73)).map {Int16($0%73)<<6}
        let bytes=UInt64(PXIeRingStride)*UInt64(laps)+UInt64(rate.block*3)
        let slot=Int(PXIeRollingSlotSize(rate.selector))
        precondition(slot>=headerBytes+rate.block+PXIeStreamOverlap)
        let schedule=records.suffix(128).withUnsafeBytes {Array($0.bindMemory(to:UInt64.self))}
        func now()->UInt64 {DispatchTime.now().uptimeNanoseconds}
        var display=RollingDisplay()
        var refreshed=0
        func check(_ trace:RollingMemory.View) {
            if trace.detail != nil {
                for (j,col) in trace.columns.enumerated() {
                    let sample=Int(trace.firstSample)+j
                    let word=(sample*2)&0x7fff_ffff
                    precondition(col.lo0==word%73 && col.hi0==col.lo0 &&
                                 col.lo1==(word+1)%73 && col.hi1==col.lo1)
                }
            } else {
                precondition(trace.columns.allSatisfy{$0.lo0==0 && $0.lo1==0 && $0.hi0==72 && $0.hi1==72})
            }
            refreshed+=1
        }
        // Verify live display reads while the consumer runs, including both
        // the detailed samples and the stored history envelope.
        var poll:UInt64=0,polls=0
        let detail=RollingDetail(samples:4096,edge:.up1,threshold:40)
        func preview() {
            if now()>=poll {
                poll=now()+(paced ? 50_000_000:5_000_000)
                polls+=1
                if display.poll(memory,hold:false,division:1,detail:refreshed%2==0 ? detail:nil),
                   let t=display.trace {check(t)}
            }
        }
        var receipt:RollingReceipt?
        do {
            receipt=try reader.run(durationUS:nil) {
                let startTime=now(), deadline=now()+60_000_000_000
                var valid=false
                defer {if !valid {mockRollingState(h,UInt32(PXIeRingRejected))}}
                guard info.method==rate.method else {throw RollingMemory.invalid}
                records.withUnsafeBytes { (input:UnsafeRawBufferPointer) in
                    (raw+PXIeRollingInfoOffset).copyMemory(from:input.baseAddress!,byteCount:offset)
                }
                h.pointee.api=info.api;h.pointee.registry=info.registry
                h.pointee.limit=UInt32(PXIeRollingMaxFrames);h.pointee.divisor=UInt32(rate.divisor)
                mockRollingState(h,UInt32(PXIeRingRunning))
                try records.withUnsafeBytes { (input:UnsafeRawBufferPointer) in
                    try payload.withUnsafeBytes { (wave:UnsafeRawBufferPointer) in
                        func publish(_ i:Int,previewEnabled:Bool=true) throws {
                            let src=input.baseAddress!+offset+stride*i
                            let meta=src.assumingMemoryBound(to:UInt64.self)
                            let n=Int(UInt32(truncatingIfNeeded:meta[6]))
                            precondition(n<=i && i-n<PXIeBulkSlots)
                            while PXIeRingCopied(c)<n {
                                if PXIeRingStopping(c) != 0 || now()>deadline {throw RollingMemory.invalid}
                                if previewEnabled {preview()}
                                usleep(20)
                            }
                            if paced {
                                // Pace by unique bytes written, including
                                // wrap verification reads at the same time.
                                var path=PXIeRollingPath()
                                precondition(PXIeRollingAt(rate.selector,UInt32(i),&path)==1)
                                let due=startTime+path.ready*UInt64(rate.divisor)/10
                                while true {
                                    let instant=now()
                                    if instant>=due {break}
                                    if previewEnabled {preview()}
                                    usleep(UInt32(min(2000,max(1,(due-instant)/1000))))
                                }
                            }
                            let target=raw+PXIeRingPage+(i%PXIeBulkSlots)*slot
                            target.copyMemory(from:src,byteCount:headerBytes)
                            let out=target+headerBytes
                            let start=Int(UInt32(truncatingIfNeeded:meta[7]))/2
                            let shift=start%73*2, length=rate.block+PXIeStreamOverlap
                            out.copyMemory(from:wave.baseAddress!+shift,byteCount:length)
                            precondition(out.load(as:UInt64.self)==meta[PXIeRingWords] &&
                                         out.load(fromByteOffset:length-8,as:UInt64.self)==meta[PXIeRingWords+1])
                            switch defect {
                            case .tailCopy where i==lap-2, .headCopy where i==lap:
                                let p=out.advanced(by:length-2)
                                p.storeBytes(of:p.load(as:UInt16.self)^64,as:UInt16.self)
                            case .staleCursor where i==lap+1:
                                target.storeBytes(of:meta[3]&0x0fff_ffff,toByteOffset:24,as:UInt64.self)
                            case .missingTail where i==lap-1:
                                target.storeBytes(of:meta[7]-64,toByteOffset:56,as:UInt64.self)
                            default:break
                            }
                            if let lastLag,i==frames-1 {
                                var path=PXIeRollingPath()
                                precondition(PXIeRollingAt(rate.selector,UInt32(i),&path)==1)
                                target.storeBytes(of:path.ready+lastLag,toByteOffset:24,as:UInt64.self)
                            }
                            mockRollingFrame(h,UInt32(i+1))
                            if previewEnabled {preview()}
                        }
                        var first=0
                        if paced && rate == .mb200 {
                            // Hold history across more than one 250 ms driver
                            // lease. All eight slots must still be copied and
                            // acknowledged, even as DMA reuses its four pages.
                            try memory.withHistoryLocked {
                                for i in 0..<8 {
                                    try publish(i,previewEnabled:false)
                                    let limit=now()+UInt64(PXIeRollingLeaseUS)*1000
                                    while PXIeRingCopied(c)<i+1 {
                                        guard now()<limit,PXIeRingStopping(c)==0 else {throw RollingMemory.invalid}
                                        usleep(50)
                                    }
                                }
                                precondition(memory.previewBacklogged && !memory.stopRequested)
                            }
                            first=8
                            print("200 MB/s: eight ACKs during history lock, \(Int((now()-startTime)/1000000)) ms")
                            while memory.progress.frames<first {
                                guard now()<deadline,PXIeRingStopping(c)==0 else {throw RollingMemory.invalid}
                                usleep(100)
                            }
                            for i in 0..<first {
                                let group=UInt64(i*rate.block/8)
                                let sample=try memory.read(group..<(group+1))
                                let word=sample.withUnsafeBytes {$0.loadUnaligned(as:Int16.self)}
                                precondition(word==Int16((group*4)%73)<<6)
                            }
                        }
                        for i in first..<frames {try publish(i)}
                    }
                }
                while PXIeRingCopied(c)<frames {
                    guard (pressure || PXIeRingStopping(c)==0) && now()<deadline else {throw RollingMemory.invalid}
                    preview()
                    usleep(20)
                }
                if !pressure {
                    precondition(PXIeRingStopping(c)==0 && !memory.stopRequested)
                    memory.requestStop()
                } else {
                    precondition(PXIeRingStopping(c)==1 && memory.stopRequested)
                }
                while PXIeRingStopping(c)==0 {
                    guard now()<deadline else {throw RollingMemory.invalid}
                    preview()
                    usleep(20)
                }
                var report=schedule
                if defect == .wrongLength {report[7]-=8}
                if let lastLag {
                    report[4]=bytes+4416+lastLag+64
                    report[5]=report[4]+64
                }
                withUnsafeMutableBytes(of:&h.pointee.summary) { dest in
                    report.withUnsafeBytes {dest.copyBytes(from:$0)}
                }
                valid=true
                mockRollingState(h,UInt32(PXIeRingDone))
                return report
            }
        } catch {
            guard defect != .none else {throw error}
            let copied:Int
            switch defect {
            case .tailCopy:copied=lap-2
            case .missingTail:copied=lap-1
            case .headCopy:copied=lap
            case .staleCursor:copied=lap+1
            case .wrongLength:copied=frames
            case .none:fatalError()
            }
            precondition(PXIeRingCopied(c)==copied)
            precondition(memory.receipt==nil && memory.view(columns:20)==nil && PXIeRingStopping(c)==1)
            return nil
        }
        guard defect == .none,let r=receipt else {fatalError("Accepted damaged transport")}
        try memory.seal(r)
        try r.validateForReplay()
        precondition(!memory.previewBacklogged && r.backlog==memory.progress.backlog && r.backlog?.tripped==pressure)
        if let lastLag {
            precondition(r.backlog?.latestBytes==lastLag && r.backlog?.peakBytes==lastLag)
        } else if !paced {
            try JSONEncoder().encode(r).write(to:source.appendingPathExtension("json"),options:.withoutOverwriting)
            let item=try SD200LiveRecording(memory:memory,scale:nil)
            let original=try item.frame(start:301,count:377)
            let file=source.appendingPathExtension("csv")
            try original.csv().write(to:file,options:.withoutOverwriting)
            let copy=try ScopeFrame.exportedCSV(file,header:ScopeFrame.csvHeader(file),first:0,limit:4096,raw:false)
            precondition(original.values==copy.values && copy.nominalClock && copy.intervalS != nil)
            precondition(abs(copy.intervalS!-1/rate.samplesPerSecond)<1e-16 && copy.metadata.details["divisor"]==String(rate.divisor))
        }
        precondition(r.frames==frames && r.acquiredBytes==bytes && r.laps==laps && r.peakOutstanding==PXIeBulkSlots)
        let latest=memory.progress
        precondition(latest.highWater==PXIeBulkSlots && latest.bytes==bytes && latest.retained==memory.capacity)
        check(memory.view(columns:1440)!)
        check(memory.detailView(detail)!)
        let end=latest.groups.upperBound
        var group=latest.groups.lowerBound
        while group<end {
            let next=min(end,group+32768)
            let data=try memory.read(group..<next)
            data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                for (i,word) in raw.bindMemory(to:Int16.self).enumerated() {
                    let at=(Int(group)*4+i)&0x7fff_ffff
                    precondition(word==Int16(at%73)<<6)
                }
            }
            group=next
        }
        if paced {
            let ratio=Double(bytes)*1e6/(Double(r.elapsedHostUS)*rate.bytesPerSecond)
            print("Paced model · \(refreshed-2) updates / \(polls) polls · \(ratio) of nominal")
        }
        print("Transport model · \(rate.rawValue) MB/s · \(frames) frames · \(laps) lap(s) · \(r.acquiredBytes) bytes · \(r.elapsedHostUS) us · \(Int(r.acquiredBytes/r.elapsedHostUS)) MB/s host · \(refreshed) view checks")
        return memory
    }

    // Independent hardware uses the same local ABI role on each port. Keep
    // the real reader, lifecycle and replay checks, replacing only PCI I/O.
    private final class Results:@unchecked Sendable {
        private let lock=NSLock()
        private var tracks=[FleetBinding:FleetRecording.Track]()
        func add(_ track:FleetRecording.Track) {
            lock.withLock {precondition(tracks.updateValue(track,forKey:track.id)==nil)}
        }
        func ordered(_ plan:FleetPlan) -> [FleetRecording.Track] {
            lock.withLock {plan.members.compactMap {tracks[$0.id]}}
        }
    }
    static func independentReceivers(_ dir:URL) throws {
        let rates:[RollingRate]=[.mb200,.mb4,.mb20,.mb80]
        let members=rates.indices.map {i in
            FleetPlan.Member(id:.init(switchID:8,controller:11,port:[0,7,9,15][i],
                registryID:0xc100+UInt64(i),serviceID:0x1000+UInt64(i),bdf:"\(10+i):0:0"),
                rate:rates[i],windowMiB:[16,4,8,16][i])
        }
        let inventory=members.reversed().map {
            FleetDevice(id:$0.id,state:.ready,referenceLocked:true,canReset:true,detail:"",
                        version:309,routeCapacity:4)
        }
        let group=FleetPlan(id:UUID(),name:"Simulation - Independent rates",members:members)
        let manager=FleetCoordinator(limit:2<<30)
        let lease=try manager.begin(.capture(group),inventory:inventory)
        let results=Results()
        let jobs=DispatchGroup()
        let broken=members[2].id
        for m in members {
            jobs.enter()
            Thread.detachNewThread {
                defer {jobs.leave()}
                do {
                    try lease.beginTransfer(m.id)
                    let defect:Defect=m.id==broken ? .staleCursor:.none
                    if let memory=try transportSchedule(dir,rate:m.rate,defect:defect,member:m) {
                        guard let receipt=memory.receipt else {throw RollingMemory.invalid}
                        let board=try SD200LiveRecording(fleet:memory,scale:nil,peers:[receipt],plan:group)
                        results.add(.init(id:m.id,recording:board))
                        manager.releaseMember(m.id,of:lease)
                    } else {
                        precondition(m.id==broken)
                        manager.releaseMember(m.id,of:lease,failure:"Injected stale cursor")
                    }
                } catch {fatalError("\(m.id.label) failed: \(error)")}
            }
        }
        precondition(jobs.wait(timeout:.now()+90) == .success)
        manager.finish(lease)
        let states=manager.reconcile(inventory)
        precondition(states.filter {$0.state == .fault}.map(\.id)==[broken])
        let recording=try FleetRecording(plan:group,tracks:results.ordered(group))
        precondition(recording.missing==[broken] && recording.clock==nil && recording.starts.isEmpty)
        let folder=dir.appendingPathComponent("partial.pxgroup")
        let index=try recording.export(folder)
        precondition(index.boards.map(\.file)==["P0.npy","P7.npy","P15.npy"])
        let restored=try SD200LiveRecording.openGroup(folder)
        precondition(restored.plan==group && restored.missing==[broken] && restored.clock==nil)
        expectFailure {try restored.frame(broken,start:0,count:64)}
        for member in members where member.id != broken {
            let frame=try restored.frame(member.id,start:127,count:100)
            let before=try recording.frame(member.id,start:127,count:100)
            guard let dt=frame.intervalS else {throw RollingMemory.invalid}
            precondition(frame.values==before.values && abs(dt*member.rate.samplesPerSecond-1)<1e-12 &&
                         frame.metadata.details["physicalPort"]==String(member.id.port) &&
                         frame.metadata.details["commonStart"]=="none")
        }
        var altered=group
        altered.members[1].rate = .mb20
        expectFailure {try FleetRecording(plan:altered,tracks:restored.tracks)}
        expectFailure {try FleetRecording(plan:group,tracks:restored.tracks.reversed())}
        print("Independent Live: four rates, one stale cursor, three saved histories and three separate time axes passed")
    }

    static func transportMatrix(_ path:String) throws {
        let dir=URL(fileURLWithPath:path)
        for rate in RollingRate.allCases where !rate.singleOnly {try transportSchedule(dir,rate:rate)}
        for rate:RollingRate in [.mb200,.mb250,.mb263,.mb270,.mb278,.mb370,.mb526,.mb556,.mb588,.mb625,.mb667] {
            try transportSchedule(dir,rate:rate,paced:true)
        }
        for lag in [RollingBacklog.limit-64,RollingBacklog.limit] {
            try transportSchedule(dir,rate:.mb625,lastLag:lag)
        }
        print("128 MiB protection requests STOP exactly at the limit and retains verified history")
        for defect:Defect in [.tailCopy,.headCopy,.staleCursor,.missingTail,.wrongLength] {
            try transportSchedule(dir,rate:.mb200,defect:defect)
        }
        print("All rates, 17 wraps, delayed ACK, sample history, seam and final receipt damage checked")
    }
}
