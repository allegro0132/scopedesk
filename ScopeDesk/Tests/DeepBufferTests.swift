import Foundation

/// Independently generate both ADC channels from physical addresses. Drive
/// the real arm, DMA, disk and preview decoders with the C++ bus receipts.
@main enum DeepBufferTests {
    static func sample(_ n:UInt64)->UInt64 {
        let a=(n&1023)<<6
        let b=((n>>10)&1023)<<22
        let c=((n>>20)&1023)<<38
        let d=((n+17)&1023)<<54
        return a | b | c | d
    }
    static func reject(_ body:()throws->Void) {
        do {try body();preconditionFailure("Accepted damaged capture")} catch {}
    }
    static func main()throws {
        let file=try FullRecordInput(URL(fileURLWithPath:CommandLine.arguments[1]))
        let head=try file.read(16*8+28672+16*8+16*8+PXIeAnalogBytes)
        var cursor=0
        func words(_ n:Int)->[UInt64] {
            defer {cursor+=n*8}
            return FullAnalogAudit.words(head,cursor,n)
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
        let p=TomicProfile(table,card:"A",registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:p,meta:words(16))
        let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20)!
        let front=try AnalogReport(test:.front,profile:p.qualified(preset)!,meta:words(16),words:words(PXIeAnalogBytes/8))
        let config=StreamFrontPlan(binding:273,table:table,trim:trim,front:front)
        let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        let s=LiveRefSettings(id:id,input:0,rising:true,steps:16,points:16384,hold:true,batch:true,quarter:2)
        let decoder=try LiveRefDecoder(s,front:config)
        // Only the divided rates, without the 2 GiB record.
        if CommandLine.arguments.dropFirst(3).first=="--rates" {
            for points in [DeepBuffer.points,1<<18,1<<22] {
                _=try file.read(34*8)
                for _ in 0...(try DeepBuffer.Geometry(points).pages) {_=try file.read(PXIeDeepHeaderWords*8)}
                _=try file.read(128)
            }
            try DeepRateTests.run(file,base:s,front:config,table:table,
                                  root:URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        let sealed=try file.read(34*8),reply=FullAnalogAudit.words(sealed,0,16)
        let short=try decoder.deepArm(reply,sealed,ordinal:1,prior:0,stopRequested:false)
        precondition(short.rolling==nil)
        reject {_=try decoder.decode(reply,sealed,ordinal:1,prior:0)}
        for i in [0,1,2,3,5,6,7,16,20,32,33] {
            var bad=sealed
            bad[i*8] ^= 64
            reject {_=try decoder.deepArm(FullAnalogAudit.words(bad,0,16),bad,ordinal:1,prior:0,stopRequested:false)}
        }
        // Actual 50 MS/s rolling handoff after ~607 seconds on two boards.
        // Only the exact next ordinal can inherit this oversized cursor.
        let stop=LiveRefRollingStop(epoch:41,ordinal:1,method:RollingRate.mb200.pairSelector!,
                                    stop:121400799552,frames:16732)
        let stopped=["PCICommand":0,"Recheck":2,"RecheckRestored":1,"PatternMatched":1,"PatternRestored":1,
                     "AnalogRangeMV":1000,"AnalogBandwidthMHz":20,"RollingMethod":Int(stop.method),
                     "RollingFrames":16732,"RollingHighWater":1,"RollingRound":41,"RollingFront":1000,
                     "RollingStop":Int(stop.stop),"RollingPrevious":2175756864,"RollingRaw":121400783872,
                     "RollingBytes":121395740672,"RollingRatio":0x02000032,"RollingClock":31,
                     "RollingRestored":1,"RollingReturned":1,"RollingReady":1,"RollingFailure":0,
                     "RollingRetained":0,"RollingIssue":0]
        precondition(LiveRefRollingStop.preceding(stopped,version:309)==stop)
        for (key,bad) in [("RollingStop",0),("RollingFrames",16733),("RollingFailure",1),("RollingReady",0),
                          ("LiveRefEpoch",41),("PCICommand",1),("RollingStop",Int(stop.stop)+1)] {
            var stale=stopped
            stale[key]=bad
            precondition(LiveRefRollingStop.preceding(stale,version:309)==nil)
        }
        let afterLive=try LiveRefDecoder(s,profile:config.qualified(),binding:id.serviceID,rolling:stop)
        func incoming(_ receiver:LiveRefDecoder,_ raw:UInt64,_ count:UInt64=0)throws->LiveRefFrame {
            var words=FullAnalogAudit.words(sealed,0,34)
            words[24]=raw
            words[25]=count
            return try receiver.deepArm(reply,words.withUnsafeBytes {Data($0)},ordinal:1,prior:0,stopRequested:false)
        }
        reject {_=try incoming(decoder,stop.stop)}
        reject {_=try incoming(afterLive,stop.stop+64)}
        reject {_=try incoming(afterLive,stop.stop,2<<32)}
        precondition(!stop.matches(stop.stop,ordinal:2))
        for frames:UInt32 in [0,1,16733,UInt32.max] {
            let stale=LiveRefRollingStop(epoch:41,ordinal:1,method:stop.method,stop:stop.stop,frames:frames)
            precondition(!stale.matches(stop.stop,ordinal:1))
        }
        let arm=try incoming(afterLive,stop.stop)
        precondition(arm.rolling==stop)
        reject {_=try DeepBuffer.Audit(arm,epoch:42)}
        let legacy=try DeepBuffer.Audit(short,epoch:41,legacy:true)
        let aligned=try DeepBuffer.Audit(arm,epoch:41)
        precondition(legacy.rotation%128==64 && aligned.rotation==legacy.rotation+64 &&
                     aligned.trigger==legacy.trigger-16 && aligned.witness==legacy.witness)
        for offset in [0,64,128,DeepBuffer.bytes-64] {
            let next=(offset+DeepBuffer.lineRemainder(offset))%DeepBuffer.bytes
            precondition(next==((offset+127)/128*128)%DeepBuffer.bytes)
        }
        let root=URL(fileURLWithPath:CommandLine.arguments[2]).appendingPathComponent("simulated-\(UUID())")
        try DeepBuffer.prepare(at:root)
        defer {try? FileManager.default.removeItem(at:root)}
        reject {
            _=try DeepBuffer.collect(arm,table:table,epoch:41,cancelled:{true},progress:{_ in},
                read:{_ in fatalError()},commit:{_ in fatalError()})
        }
        func middle(_ record:DeepBuffer.Capture)->Int {Int(record.triggerSample)/2*2-DeepBuffer.detail/2}
        let empty=try FileManager.default.contentsOfDirectory(atPath:root.path)
        precondition(empty.isEmpty)
        /// Each stage of the bar counts up once, in this order, for any size.
        func rising(_ steps:[DeepBuffer.Progress],_ stages:[Int]) {
            var seen=[Int](),last=0.0
            for step in steps {
                let now:(stage:Int,done:Double)
                switch step {
                case .reading(let n):now=(0,n)
                case .checking(let n):now=(1,n)
                case .armed,.timing:fatalError("A stored record cannot wait for its trigger")
                }
                if seen.last != now.stage {
                    seen.append(now.stage)
                    last=0
                }
                precondition(now.done>=last && now.done<=1)
                last=now.done
            }
            precondition(seen==stages && last==1)
        }
        func save(_ arm:LiveRefFrame)throws->DeepBuffer.Capture {
            var steps=[DeepBuffer.Progress]()
            let memory=try DeepBuffer.collect(arm,table:table,epoch:41,cancelled:{false},progress:{steps.append($0)}) {token in
                var page=try file.read(PXIeDeepHeaderWords*8)
                let h=FullAnalogAudit.words(page,0,16)
                precondition(h[2]==token)
                let origin=UInt64(UInt32(truncatingIfNeeded:h[3]))/8
                var samples=Data(count:DeepBuffer.window)
                samples.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                    let a=raw.bindMemory(to:UInt64.self)
                    for k in a.indices {a[k]=sample(origin+UInt64(k))}
                }
                page.append(samples)
                if token==1<<32 {
                    for i in [0,1,2,3,4,5,6,7,8,9,10,11,15,16,23,32,43,48] {
                        var bad=page
                        bad[i*8] ^= 1
                        var audit=try DeepBuffer.Audit(arm,epoch:41)
                        reject {_=try audit.append(FullAnalogAudit.words(bad,0,16),page:bad)}
                    }
                }
                return (h,page)
            } commit:{_ in FullAnalogAudit.words(try file.read(128),0,16)}
            rising(steps,[0,1])
            precondition(steps.contains(.reading(1)))
            let before=try FileManager.default.contentsOfDirectory(atPath:root.path)
            precondition(memory.directory==nil && !before.contains(where:{$0.hasPrefix(".partial-")}))
            let inRAM=try memory.frame(first:middle(memory))
            let folder=try memory.save(in:root)
            steps=[]
            let archive=try DeepBuffer.reopen(folder,port:9,cancelled:{false},progress:{steps.append($0)})
            rising(steps,[1])
            let onDisk=try archive.frame(first:middle(archive))
            precondition(inRAM.bytes==onDisk.bytes && inRAM.zero==onDisk.zero)
            return archive
        }
        let saved=try save(arm)
        precondition(saved.receipt.rawBytes==2147483648 && saved.receipt.pointsPerChannel==536870912)
        precondition(saved.receipt.overlapChecks==4369 && saved.envelope.count==8192)
        for ch in 0...1 {precondition(saved.inputSpanMV(ch)==1023*saved.arm.scales[ch].mvPerCode)}
        let r=saved.receipt.physicalStartByte
        precondition(r==aligned.rotation && r>0 && r%128==0 && saved.receipt.rolling==stop)
        for start in [0,middle(saved),(DeepBuffer.bytes-r)/4-32768,DeepBuffer.points-DeepBuffer.detail] {
            let f=try saved.frame(first:start)
            let display=try LiveRefDisplay(f,enabled:false)
            let frame=try display.canvasFrame()
            precondition(frame.count==65536 && abs(f.zero+Double(start)-saved.triggerSample)<0.001)
            precondition(frame.metadata.details["onboardFirstSample"]==String(start) &&
                         frame.metadata.details["onboardSamplesPerInput"]==String(DeepBuffer.points))
            for i in 0..<32768 {
                let physical=(r/8+start/2+i)%PXIeDeepGroups
                let word=f.bytes.withUnsafeBytes {$0.loadUnaligned(fromByteOffset:i*8,as:UInt64.self)}
                precondition(word==sample(UInt64(physical)))
            }
        }
        func open(_ port:Int=9,_ cancel:()->Bool={false})throws->DeepBuffer.Capture {
            try DeepBuffer.reopen(saved.directory!,port:port,cancelled:cancel,progress:{_ in})
        }
        reject {_=try open(8)}
        var polls=0
        reject {_=try open(9,{polls+=1;return polls>=4})}
        precondition(polls==4)
        let replay=try open()
        let expected=try saved.frame(first:middle(saved))
        let shown=try replay.frame(first:middle(replay))
        precondition(replay.arm.rolling==stop && replay.receipt.format=="ScopeDesk.DeepBuffer.2" &&
                     shown.bytes==expected.bytes && shown.settings==expected.settings &&
                     shown.zero==expected.zero && replay.receipt.sha256==saved.receipt.sha256)
        func verify(_ saved:DeepBuffer.Capture)throws {
            let external=Process()
            external.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
            external.arguments=["-B","tools/verify_deep_buffer.py",saved.directory!.path]
            try external.run()
            external.waitUntilExit()
            precondition(external.terminationStatus==0)
        }
        try verify(saved)
        for points in [1<<18,1<<22] {
            let header=try file.read(34*8),reply=FullAnalogAudit.words(header,0,16)
            var resized=s
            resized.residentPoints=points
            let decoder=try LiveRefDecoder(resized,front:config)
            let capture=try save(decoder.deepArm(reply,header,ordinal:1,prior:0,stopRequested:false))
            let reopened=try DeepBuffer.reopen(capture.directory!,port:9,cancelled:{false},progress:{_ in})
            precondition(reopened.points==points && reopened.bytes==points*4 && reopened.envelope.count==points/DeepBuffer.detail)
            for start in [0,2,middle(reopened),points-DeepBuffer.detail] {
                let f=try reopened.frame(first:start)
                let plot=try LiveRefDisplay(f,enabled:false).canvasFrame()
                precondition(plot.metadata.details["onboardSamplesPerInput"]==String(points))
                for i in 0..<32768 {
                    let physical=(reopened.receipt.physicalStartByte/8+start/2+i)%(points/2)
                    let word=f.bytes.withUnsafeBytes {$0.loadUnaligned(fromByteOffset:i*8,as:UInt64.self)}
                    precondition(word==sample(UInt64(physical)))
                }
            }
            try verify(reopened)
        }
        try DeepRateTests.run(file,base:s,front:config,table:table,root:URL(fileURLWithPath:CommandLine.arguments[2]))
        if CommandLine.arguments.dropFirst(3).first=="--render" {
            let ui=Process()
            ui.executableURL=URL(fileURLWithPath:"/bin/bash")
            ui.arguments=["ScopeDesk/Tests/fleet_desktop.sh","--render"]
            var env=ProcessInfo.processInfo.environment
            env["SCOPEDESK_TEST_BUFFER_RECORD"]=saved.directory!.path
            ui.environment=env
            try ui.run()
            ui.waitUntilExit()
            precondition(ui.terminationStatus==0)
        }
        // A validly aligned code changed after open must also be rejected.
        let writer=try FileHandle(forWritingTo:saved.directory!.appendingPathComponent("samples.i16le"))
        try writer.seek(toOffset:UInt64(DeepBuffer.bytes-2))
        let last=try saved.frame(first:DeepBuffer.points-DeepBuffer.detail).bytes.suffix(2)
        try writer.write(contentsOf:Data([last.first! ^ 64,last.last!]))
        try writer.close()
        reject {_=try saved.frame(first:DeepBuffer.points-DeepBuffer.detail)}
        reject {_=try open()}
        let log=try FileHandle(forWritingTo:saved.directory!.appendingPathComponent("dma.u64le"))
        try log.truncate(atOffset:384)
        try log.close()
        reject {_=try open()}
        print("Simulated 2 GiB readback, 4371 DMA receipts, 4369 seams, circular rotation, reopen, cancellation, corrupt last code, receipt truncation and 4 preview windows passed",saved.receipt.sha256)
    }
}
