import Foundation

@main enum WaitRingTests {
    static func main() throws {
        let root=URL(fileURLWithPath:CommandLine.arguments[1])
        let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]),options:.mappedIfSafe)
        var options=Array(CommandLine.arguments.dropFirst(3))
        if options.count==2,["--thresholds","--threshold-steps","--threshold-adc"].contains(options[0]),["A","B"].contains(options[1]) {
            return try thresholds(data,card:options[1],steps:options[0]=="--threshold-steps",adc:options[0]=="--threshold-adc")
        }
        let seconds=options.last=="--20" ? 20:40
        if seconds==20 {options.removeLast()}
        if !options.isEmpty {
            precondition(options==["--levels"] || options==["--ranges"])
            return try ranges(root,data:data,grid:options==["--levels"],seconds:seconds)
        }
        let version=Int(PXIeStampAPI)-0x51600000+5
        var offset=0
        func words(_ at:Int,_ n:Int=16) -> [UInt64] {
            data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                (0..<n).map {p.loadUnaligned(fromByteOffset:at+8*$0,as:UInt64.self)}
            }
        }
        func take(_ n:Int)->[UInt64] {
            defer {offset+=8*n}
            return words(offset,n)
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:take(16)) {_,n in take(n/8)}
        let profile=TomicProfile(table,card:"A",registryID:table.registryID)!.forTest(1000,bandMHz:20)!
        let manager=FileManager.default
        var quiet=0,moved=0,rejected=0
        for index in 0..<269 {
            let timeout=index<248,i=timeout ? index:index-248
            let key=Int(pxieSenseGridKey(UInt32(timeout ? i:i*12)))
            let frames=timeout ? 0:(i==0 || i==20) ? 1042:3
            let base=offset,width=RingWriter.frameBytes
            let h=base+width*frames
            let summary=words(h+32),control=words(h+160),trace=words(h+288)
            offset=h+424
            let head=take(18),count=Int(head[17])
            let keys=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                      "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
            let proof=(0..<count).map{String($0)}+["Tag","DAC","Center","Before","Active","After","Checks","Modes","Fill","Inputs","Elapsed"]
            let names=keys.map{"RingFront"+$0}+proof.map{"RingFrontEdge"+$0}
            let fields=Dictionary(uniqueKeysWithValues:zip(names,(head.prefix(17)+take(proof.count)).map{Int($0)}))
            func front(_ f:[String:Int])->RingFront {RingFront(binding:456,tableSHA256:profile.sha256,fields:f)}
            let receipt=front(fields)
            let localReadback=i<4
            let origin="RingFrontEdge"
            precondition(fields[origin+"Active"]!&0xffffffff==(localReadback ? 0x47:0x46))
            precondition(fields[origin+"Before"]!&0xffffffff==(localReadback ? 0x51b40002:0x51b20002))
            precondition(RingStep.decode(fields,version:237)==nil)
            var legacy=fields
            legacy[origin+"Before"]=(legacy[origin+"Before"]! & ~0xffffffff) | 2
            precondition(RingStep.decode(legacy,version:version)==nil)
            precondition(RingStep.decode(legacy,version:237) != nil)
            precondition((RingStep.decode(legacy,version:229)==nil)==localReadback)
            for value in [0,2,0x4000,0x51a40002,0x51b10002,0x51b20000,0x51b40000,0x51b44000,0x51b50002] {
                var damaged=fields
                damaged[origin+"Before"]=(damaged[origin+"Before"]! & ~0xffffffff) | value
                precondition(RingStep.decode(damaged,version:version)==nil)
                rejected+=1
            }
            if localReadback {
                for (name,value) in [("Before",0),("Before",0x4000),("Active",0x45),("Active",0x48),
                                     ("After",0),("After",2),("After",0x4000),("After",0x47)] {
                    var damaged=fields
                    damaged[origin+name]=(damaged[origin+name]! & ~0xffffffff) | value
                    precondition(RingStep.decode(damaged,version:version)==nil)
                    rejected+=1
                }
            }
            guard receipt.valid(version:version),!receipt.valid(version:206),
                  let step=receipt.stimulus(version),step.passive,step.quiet==timeout,
                  step.waitKey==key,step.internalKey==nil,step.matches(profile),step.seconds==seconds,
                  step.trace==Array(trace[11...13]),step.times.count==count else {
                fatalError("Bad edge receipt \(key) \(fields)")
            }
            let dir=root.appendingPathComponent("wait-\(key)-\(frames)")
            try manager.createDirectory(at:dir,withIntermediateDirectories:true)
            func writer(_ dir:URL) throws -> RingWriter {
                try RingWriter(folder:dir,card:"A",id:"0x1c8",seconds:seconds,version:version)
            }
            let sink=try writer(dir)
            var observed:RingReport?
            sink.beforePublish={report in
                precondition(observed==nil && report.validNoStart==timeout && report.front==receipt)
                observed=report
            }
            let result:RingOutcome
            if timeout {
                result=try simulate(data,h,sink,receipt,summary,0)
                quiet+=1
            } else {
                for j in 0..<frames {
                    let at=base+j*width
                    try sink.append(data.subdata(in:at..<at+width),receivedUS:UInt64(400000+j*(seconds*960)),published:UInt32(j+1))
                }
                result = .file(try sink.finish(summary:summary,control:control,trace:trace,origin:"fixture",front:receipt))
                moved+=1
            }
            let r=try RingReport.reopen(dir,card:"A",noStart:timeout)
            precondition(r==observed && r==result.report && r.frames==frames && r.hasPairedColumns==(seconds==20 && !timeout))
            precondition(r.validNoStart==timeout && r.identityOK != timeout && r.validPrior != timeout)
            precondition(r.settlingGroups==0 && r.stoppedEarly==(frames==3) && !r.calibrated && !r.timebaseVerified)
            precondition((try? result.waveform()) != nil || timeout)
            precondition((try? RingReport.reopen(dir,card:"A",noStart:!timeout))==nil)
            if timeout {
                rejected+=try registry(r,fields)
                if i==0 {
                    for bad in 1...9 {
                        let folder=dir.appendingPathComponent("bad\(bad)")
                        try manager.createDirectory(at:folder,withIntermediateDirectories:true)
                        let failed=try writer(folder)
                        let attempt=try? simulate(data,h,failed,receipt,summary,bad)
                        precondition(attempt==nil,"unexpectedly accepted \(bad)")
                        let files=try manager.contentsOfDirectory(atPath:folder.path)
                        precondition(files==["A.incomplete"])
                        rejected+=1
                    }
                    let path=dir.appendingPathComponent("A-no-start.json")
                    let link=dir.appendingPathComponent("alias")
                    try manager.createSymbolicLink(at:link,withDestinationURL:path)
                    precondition((try? RingReport.openNoStart(link))==nil)
                    try manager.removeItem(at:link)
                    let wave=dir.appendingPathComponent("A.pxstream")
                    try Data().write(to:wave,options:.withoutOverwriting)
                    precondition((try? RingReport.reopen(dir,card:"A",noStart:true))==nil)
                    try manager.removeItem(at:wave)
                    let original=try Data(contentsOf:path)
                    try (original+Data([10])).write(to:path)
                    precondition((try? RingReport.openNoStart(path))==nil)
                    try original.write(to:path)
                    rejected+=3
                }
            }
            for name in proof {
                let k="RingFrontEdge"+name
                var f=fields
                f.removeValue(forKey:k)
                precondition(!front(f).valid(version:version))
                for v in [Int.min,Int.max] {
                    f[k]=v
                    precondition(!front(f).valid(version:version),name)
                }
                rejected+=3
            }
            for k in ["DAC","Center"] {
                var f=fields
                f["RingFrontEdge"+k]! ^= 1
                precondition(front(f).stimulus(version)?.matches(profile) != true)
                rejected+=1
            }
            for j in 0..<count {
                var f=fields
                f["RingFrontEdge"+String(j)]! ^= 1<<32
                precondition(!front(f).valid(version:version))
                rejected+=1
            }
        }
        precondition(data.count==offset && quiet==248 && moved==21)
        print("Waiting for edge: \(quiet) reports without DMA, \(moved) recordings, \(rejected) rejections")
    }

    static func simulate(_ data:Data,_ h:Int,_ writer:RingWriter,_ front:RingFront,
                         _ words:[UInt64],_ issue:Int) throws -> RingOutcome {
        let header=UnsafeMutablePointer<PXIeRingHeader>.allocate(capacity:1)
        let pointer=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
        header.initialize(to:PXIeRingHeader())
        pointer.initialize(to:PXIeRingControl())
        defer {header.deinitialize(count:1);header.deallocate();pointer.deinitialize(count:1);pointer.deallocate()}
        let stop=StreamStop()
        let worker=RingReader(testing:header,control:pointer,writer:writer,stop:stop,registry:456)
        let body=UnsafeMutableRawPointer(header)
        return try worker.runOutcome({_ in fatalError("unarmed preview")},front:{issue==9 ? nil:front}) {
            data.withUnsafeBytes { p in
                body.copyMemory(from:p.baseAddress!+h,byteCount:16)
                (body+24).copyMemory(from:p.baseAddress!+h+24,byteCount:400)
            }
            var returned=words
            switch issue {
            case 1: header.pointee.registry=457
            case 2: FixtureRingPublish(header,1)
            case 3: stop.request()
            case 4: PXIeRingStop(pointer)
            case 5: returned[2]=64
            case 6: body.storeBytes(of:UInt64(1),toByteOffset:160+64,as:UInt64.self)
            case 7: body.storeBytes(of:UInt64(123),toByteOffset:288+104,as:UInt64.self)
            default: break
            }
            FixtureRingState(header,UInt32(issue==8 ? PXIeRingDone:PXIeRingNoStart))
            return returned
        }
    }
    static func registry(_ r:RingReport,_ fields:[String:Int]) throws -> Int {
        let base=["ProbeVersion":r.probeVersion,"PCICommand":0,"Recheck":2,"CalReady":1,"CalMatched":63,
                  "CalRestored":1,"TrimStage":6,"TrimReady":1,"TrimFailure":0,"TrimRestored":1,"TrimApplied":15,
                  "TrimBefore":15,"TrimAfter":15,"TrimFlags":0x6003,"TrimStatus":14,"TrimWrites":254,
                  "AnalogReady":1,"AnalogFlags":0x4003,"AnalogStage":6,"AnalogFrames":7,"AnalogReturned":1,
                  "AnalogFailure":0,"AnalogMask0":5,"AnalogMask1":10,"AnalogRangeMV":1000,"AnalogBandwidthMHz":20]
        let required=["RingNoStart":1,"RingLimit":1042,"RingSource":4,"RingClosed":1,"RingRound":1,
                      "RingAck":0,"RingHighWater":0,"RingPrevious":0,"RingEarly":0,
                      "StreamEntered":0,"StreamCompleted":0,"StreamMatches":0,"StreamReady":0,
                      "StreamFailure":0,"StreamBias":0,"StreamRetained":0,"StreamRestored":1,
                      "StreamStable":0,"StreamStopped":65535,"StreamFlags":0x7c7f,"StreamIdle":1,
                      "StreamPrior":0,"StreamDivisor":r.divisor,"StreamWrites":Int(r.control[2]>>32),
                      "StreamReads":Int(r.control[2]&0xffffffff)]
        var current=base
        current.merge(fields){_,b in b}
        current.merge(required){_,b in b}
        let live=RingReport(origin:"directDMA",card:r.card,registryID:r.registryID,probeVersion:r.probeVersion,
                            seconds:r.seconds,summary:r.summary,control:r.control,trace:r.trace,stats:r.stats,
                            sha256:r.sha256,referenceSource:r.referenceSource,calibrated:false,
                            timebaseVerified:false,synchronized:false,front:r.front)
        precondition(live.checkRegistry(current) && !r.checkRegistry(current))
        let other=r.seconds==40 ? 20:40
        precondition(RingReport.nextRound([current,base],card:"B",seconds:r.seconds,waitKey:2)==1)
        precondition(RingReport.nextRound([current,base],card:"B",seconds:other,waitKey:2)==nil)
        var wrong=current
        wrong["StreamDivisor"]=RingReport.divider(other)
        precondition(!live.checkRegistry(wrong) && RingReport.closedRound(wrong,source:4)==nil)
        wrong=current
        wrong["RingFrontEdgeTag"]! ^= 1<<28
        precondition(!live.checkRegistry(wrong) && RingReport.closedRound(wrong,source:4)==nil)
        precondition(RingReport.nextRound([current,base],card:"B",seconds:40,stepKey:2)==nil)
        precondition(RingReport.nextRound([current,base],card:"B",seconds:40)==nil)
        for k in required.keys {
            var bad=current
            bad.removeValue(forKey:k)
            precondition(!live.checkRegistry(bad) && RingReport.closedRound(bad,source:4)==nil)
        }
        return required.count+6
    }
}
