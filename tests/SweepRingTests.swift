import Foundation

extension FrontRingTests {
    /// Replay the C++ record on the real polling worker. A missing or
    /// damaged active-clock record must not block raw recording or ACKs.
    private static func liveWorker(_ root:URL,_ raw:Data,base:Int,end:Int,receipt:RingFront,
                                   stored:RingReport,proof:Data,damaged:Bool) throws {
        let folder=root.appendingPathComponent("clock-worker-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        let arena=UnsafeMutableRawPointer.allocate(byteCount:PXIeRingBytes,alignment:16)
        defer {arena.deallocate()}
        arena.initializeMemory(as:UInt8.self,repeating:0,count:PXIeRingBytes)
        let header=arena.assumingMemoryBound(to:PXIeRingHeader.self)
        let ptr=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
        ptr.initialize(to:PXIeRingControl())
        defer {ptr.deinitialize(count:1);ptr.deallocate()}
        let stop=StreamStop(),mailbox=PreviewMailbox(),width=RingWriter.frameBytes
        let writer=try RingWriter(folder:folder,card:"A",id:"0x1c8",seconds:stored.seconds,version:stored.probeVersion)
        let worker=RingReader(testing:header,control:ptr,writer:writer,stop:stop,registry:456)
        let f=try worker.run({ update in
            mailbox.accept(update)
            if update.index==1 {stop.request()}
        },front:{receipt}) {
            header.pointee.api=UInt64(PXIeStampAPI)
            header.pointee.registry=456
            header.pointee.limit=UInt32(RingReport.limit(stored.seconds))
            header.pointee.divisor=UInt32(stored.divisor)
            FixtureRingState(header,UInt32(PXIeRingRunning))
            proof.withUnsafeBytes {
                arena.advanced(by:PXIeRingLiveClockOffset).copyMemory(from:$0.baseAddress!,byteCount:$0.count)
            }
            if damaged {arena.storeBytes(of:UInt64(0),toByteOffset:PXIeRingLiveClockOffset,as:UInt64.self)}
            let deadline=DispatchTime.now() + .seconds(5)
            for i in 0..<2 {
                raw.withUnsafeBytes { p in
                    arena.advanced(by:PXIeRingPage+i*PXIeRingSlotBytes)
                        .copyMemory(from:p.baseAddress!.advanced(by:base+i*width),byteCount:width)
                }
                FixtureRingPublish(header,UInt32(i+1))
                while PXIeRingCopied(ptr)<=i && DispatchTime.now()<deadline {usleep(100)}
                precondition(PXIeRingCopied(ptr)==i+1)
            }
            while PXIeRingStopping(ptr)==0 && DispatchTime.now()<deadline {usleep(100)}
            precondition(PXIeRingStopping(ptr)==1)
            raw.withUnsafeBytes {p in
                arena.advanced(by:32).copyMemory(from:p.baseAddress!.advanced(by:end+32),byteCount:384)
            }
            FixtureRingState(header,UInt32(PXIeRingDone))
            return stored.summary
        }
        let frame=mailbox.latest()!
        precondition(frame.index==1 && frame.card=="A" && frame.divisor==stored.divisor)
        precondition(f.report.frames==2 && f.report.trace==stored.trace && f.report.front==stored.front)
        if stored.normalInputClock && !damaged {
            guard let p=frame.previewClock else {preconditionFailure("missing active clock")}
            let fields=receipt.fields
            precondition(p.registry==456 && p.round==stored.round && p.frontKey==fields["RingFrontKey"])
            precondition(p.centers==fields["RingFrontOffset0"]! | (fields["RingFrontOffset1"]!<<16))
            precondition(p.steps==15 && p.ratio==stored.control[12]>>32 && p.normalADC==1)
        } else {precondition(frame.previewClock==nil)}
    }
    /// Use one recorded transport fixture and simulated IORegistry
    /// transition per point. Check both early stop and normal completion.
    static func sweep(_ root:URL, _ fixture:URL,complete:Bool,ordinary:Bool=false) throws {
        let raw=try Data(contentsOf:fixture,options:.mappedIfSafe)
        let size=MemoryLayout<PXIeRingLiveClock>.size
        let proofs=ordinary ? try Data(contentsOf:fixture.appendingPathExtension("preview")):Data()
        precondition(size==56 && proofs.count==(ordinary ? 12*size:0))
        let width=RingWriter.frameBytes
        let frames=complete ? 4*(782+586+391):24
        precondition(raw.count==frames*width+12*(424+14*8))
        var cursor=0
        let version=Int(PXIeStampAPI)-0x51600000+5
        let board=["ProbeVersion":version,"PCICommand":0,"CalReady":1,"CalMatched":63,"CalRestored":1,
                       "TrimStage":6,"TrimReady":1,"TrimFailure":0,"TrimRestored":1,"TrimApplied":15,
                       "TrimBefore":15,"TrimAfter":15,"TrimFlags":0x6003,"TrimStatus":8,"TrimWrites":236,
                       "AnalogReady":1,"AnalogFlags":0x4003,"AnalogStage":6,"AnalogFrames":7,
                       "AnalogFailure":0,"AnalogReturned":1,"AnalogMask0":3,"AnalogMask1":12,
                       "AnalogRangeMV":ordinary ? 1000:10000,"AnalogBandwidthMHz":ordinary ? 300:20,"Recheck":2]
        var pair=[board,board]
        var denials=0
        for slot in 0..<12 {
            let round=slot+1
            let seconds=ordinary ? [1,4,2,12,8,60,4,16,120,40,300,4][slot]:[6,9,15][slot/4]
            let divisor=ordinary ? [500,1250,500,500,2500,2500,1250,5000,5000,12500,12500,1250][slot]:[2500,5000,12500][slot/4]
            let limit=ordinary ? [652,1042,1303,7813,1042,7813,1042,1042,7813,1042,7813,1042][slot]:[782,586,391][slot/4]
            let switched=divisor != 1250
            precondition(RingReport.durations.contains(seconds)==ordinary)
            if ordinary {
                precondition(!complete && !RingReport.clockCheck(seconds))
                precondition(!RingReport.frontClock(seconds,version:227) &&
                             RingReport.frontClock(seconds,version:228)==switched)
            } else {
                precondition(!RingReport.accepts(seconds,version:197) && RingReport.accepts(seconds,version:198))
            }
            precondition(RingReport.divider(seconds)==divisor && RingReport.limit(seconds)==limit)
            precondition(RingReport.duration(limit:limit,divider:divisor)==seconds)
            if !ordinary {precondition(RingReport.duoSelector(seconds,version:version)==nil)}
            let count=complete ? limit:2
            let base=cursor
            let h=base+count*width
            cursor=h+424+14*8
            func words(_ at:Int,_ n:Int=16)->[UInt64] {
                raw.withUnsafeBytes {p in
                    (0..<n).map {p.loadUnaligned(fromByteOffset:at+8*$0,as:UInt64.self)}
                }
            }
            let names=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                       "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
            let data=words(h+424,13).map{Int($0)}+[1,5,0,1]
            var fields=Dictionary(uniqueKeysWithValues:zip(names.map{"RingFront"+$0},data))
            let proof=words(h+424+13*8,1)[0]
            if proof != 0 {fields["RingFrontTermination"]=Int(proof)}
            func front(_ p:[String:Int])->RingFront {
                RingFront(binding:456,tableSHA256:String(repeating:"c",count:64),fields:p)
            }
            let receipt=front(fields)
            precondition(receipt.valid(version:version))
            for n in 0...17 {
                let ok=(!ordinary) && (1...12).contains(n) && (n-1)/4==slot/4 && [0,1,2,0][(n-1)%4]==[0,1,2,0][slot%4]
                precondition(RingReport.clockPoint(n,key:fields["RingFrontKey"],seconds:seconds)==ok)
            }
            let dir=root.appendingPathComponent((ordinary ? "changes-":"sweep-")+String(round))
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
            let writer=try RingWriter(folder:dir,card:"A",id:"0x1c8",seconds:seconds,version:version)
            for i in 0..<count {
                let start=base+i*width
                let item=raw.subdata(in:start..<start+width)
                try writer.append(item,receivedUS:UInt64(120000+i*20000),published:UInt32(i+1))
            }
            let file=try writer.finish(summary:words(h+32),control:words(h+160),trace:words(h+288),
                                       origin:"fixture",front:receipt)
            let reopened=try RingFile.open(file.url)
            let report=reopened.report
            precondition(report==file.report && report.validPrior && report.identityOK)
            precondition(report.probeVersion==version && report.round==round && report.divisor==divisor)
            precondition(report.stoppedEarly != complete && report.hasPairedColumns && report.frames==count)
            precondition(report.checkedInputClock==switched && RingReport.hasTwoInputs(divisor) != switched)
            precondition(report.normalInputClock==(ordinary && switched))
            if ordinary {
                let live=proofs.subdata(in:slot*size..<(slot+1)*size)
                for damaged in switched ? [true,false]:[false] {
                    try liveWorker(root,raw,base:base,end:h,receipt:receipt,stored:report,proof:live,damaged:damaged)
                }
            }
            precondition(report.previousStop==(pair[0]["StreamStable"] ?? 0))
            precondition(StreamBlocks.pairedClockTrace(report.trace,divisor:divisor)==switched)
            precondition(StreamBlocks.pairedClockTrace(report.trace)==(divisor==500))
            precondition(!StreamBlocks.pairedClockTrace(report.trace,divisor:1250))
            for i in 11...13 {
                for bit in 0..<64 {
                    var t=report.trace
                    t[i] ^= 1<<bit
                    precondition(!StreamBlocks.pairedClockTrace(t,divisor:divisor))
                    denials+=1
                }
            }
            // Model only the two registry reads around the publication commit.
            // The recording itself must retain its fixture origin on disk.
            let device=RingReport(origin:"directDMA",card:report.card,registryID:report.registryID,
                                  probeVersion:version,seconds:seconds,summary:report.summary,control:report.control,
                                  trace:report.trace,stats:report.stats,sha256:report.sha256,
                                  referenceSource:report.referenceSource,calibrated:false,
                                  timebaseVerified:false,synchronized:false,front:receipt)
            var observed=board.merging(fields){_,x in x}
            let stream:[String:Int]=["RingLimit":RingReport.limit(seconds),"RingEarly":complete ? 0:1,
                "RingHighWater":device.stats.peakOutstanding,"RingAck":device.stats.lastAcknowledgement,
                "StreamReady":1,"StreamPrior":0,"StreamFailure":0,"StreamFlags":0x7c7f,"StreamEntered":count,
                "StreamCompleted":count,"StreamMatches":count-1,"StreamBias":0,"StreamDivisor":device.divisor,
                "StreamIdle":1,"StreamStopped":65535,"StreamStable":Int(device.summary[2]&0xffffffff),
                "StreamRetained":0,"StreamRestored":1,"StreamReads":Int(device.control[2]&0xffffffff),
                "StreamWrites":Int(device.control[2]>>32),"RingSource":4,"RingRound":round,
                "RingClosed":slot,"RingPrevious":report.previousStop]
            observed.merge(stream){_,x in x}
            observed["StreamClockSteps"]=switched ? 31:0
            observed["StreamClockRatio"]=switched ? 0x02000000 | divisor:divisor
            precondition(RingReport.sweepReceipt(observed) != ordinary)
            precondition(device.checkRegistry(observed,closed:false))
            precondition(!device.checkRegistry(observed))
            observed["RingClosed"]=round
            precondition(device.checkRegistry(observed))
            for i in 0...1 {
                let card=i==0 ? "A":"B"
                precondition(RingReport.nextRound(pair,card:card,seconds:seconds)==round)
                precondition(RingReport.nextRound(pair,card:i==0 ? "B":"A",seconds:seconds)==nil)
                for other in RingReport.clockDurations+RingReport.durations where other != seconds {
                    if ordinary && !RingReport.clockCheck(other) && !RingReport.wraps(other) {
                        precondition(RingReport.nextRound(pair,card:card,seconds:other)==round)
                        continue
                    }
                    // Before the very first arm the 10 V front can
                    // legitimately choose a different mode.
                    if round==1 && i==0 && (!ordinary || RingReport.wraps(other)) && (other==5 || !RingReport.clockCheck(other)) {continue}
                    precondition(RingReport.nextRound(pair,card:card,seconds:other)==nil)
                    denials+=1
                }
                for key in ["StreamClockSteps","StreamClockRatio","RingLimit","StreamDivisor","RingClosed"] {
                    var bad=observed
                    bad[key]! ^= 1
                    precondition(RingReport.closedRound(bad,source:4)==nil && !device.checkRegistry(bad))
                    denials+=1
                }
                var stale=observed
                stale["ProbeVersion"]=ordinary ? 227:197
                precondition(RingReport.closedRound(stale,source:4)==nil)
                pair[i]=observed
            }
        }
        precondition(RingReport.canStart(pair,card:"A")==ordinary && !RingReport.canStart(pair,card:"B"))
        precondition(cursor==raw.count)
        print(ordinary ? "Ordinary clocks":"Clock sweep", "12 files, 24 publication checks,",frames,"frames,",denials,"invalid observations rejected")
    }
}
