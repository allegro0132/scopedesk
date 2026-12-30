import Foundation

/// Build complete runs from independent measurements and exercise the real
/// cache decoder. No preference writes or hardware connections are made.
extension FleetDesktopTests {
    static func bandCalibration(_ id:FleetBinding,_ sample:([String:Int])->FleetDevice)throws {
        let hash=String(repeating:"c",count:64),boot=LiveRefAlignmentCache.boot
        let bands:[UInt32?]=[nil,175,300]
        var keys=Set<String>()
        let other=FleetBinding(switchID:id.switchID,controller:id.controller,port:id.port,
                           registryID:id.registryID,serviceID:id.serviceID+1,bdf:id.bdf)
        let args=["module-self-calibrate-disconnected","9","0x1c8","273"]
        for band in bands {
            let width=Int(band ?? 20)
            let suffix=band.map {["band\($0)"]} ?? []
            let parsed=try LiveRefCLI.calibrationBand(args+suffix)
            let single=try LiveRefCLI.calibrationBand(args+["1","falling"]+suffix,comparator:true)
            precondition(parsed==band && single==band)
            var fields=["AnalogBandwidthMHz":width,"VolatileCalProtocol":1,"LiveBandProtocol":1,
                        "TemperatureProtocol":1,"ClockInputProtocol":2,"LiveClockProtocol":2,
                        "VolatileBandCalProtocol":1]
            let row=sample(fields)
            precondition(row.front?.bandMHz==width && row.supportsInternalCal && row.liveRefAvailable)
            precondition(row.supportsInternalACFront==(band==nil))
            if let band {
                precondition(!row.supportsTemperature && !row.supportsLiveClock && !row.supportsADCBalance)
                let sweep=["live-ref-span-disconnected","9","0x1c8","273","1","falling","40"]
                let (step,n)=try LiveRefCLI.settings(sweep+["65536","1"]+suffix,id:id)
                precondition(n==1 && step.choice != nil && step.diagnostic && step.traverse &&
                             step.io.wideSweep && step.io.bandMHz==band && !step.io.drives)
                for args in [["4096","1"],["65536","2"],["65536","1","pair"],["65536","1","pre50"],
                             ["65536","1","clk-out"],["65536","1","reject-lf"],["65536","1","out0:ref"]] {
                    requireFailure {try LiveRefCLI.settings(sweep+args+suffix,id:id)}
                }
                fields["VolatileBandCalProtocol"]=nil
                let legacy=sample(fields)
                precondition(!legacy.supportsInternalCal && legacy.liveRefAvailable)
                fields["VolatileBandCalProtocol"]=1
                fields["LiveBandProtocol"]=0
                precondition(!sample(fields).supportsInternalCal)
                precondition(LiveRefCalibrationRun(id,source:.ch1Falling,bandMHz:band).first.io.bandMHz==band)
            }
            let board=NativeBoardCalibration(id,full:true,bandMHz:band)
            precondition(board.first.io.bandMHz==band)
            for full in [false,true] {
                precondition(keys.insert(NativeBoardCalibration.key(id,full,band)).inserted)
            }
            var rows=[LiveRefDC.Reading]()
            var ordinal=1
            for i in 0..<LiveRefDC.count {
                let s=LiveRefDC.request(id,i,bandMHz:band)!
                let slot=Int(s.io.dcSlot!),v=Double(slot-3)*62.5
                rows.append(.init(ordinal:ordinal,input:1-s.input,slot:slot,rising:s.rising,
                    reference:UInt64(ordinal)*2000,modelMV:v,evenMV:v-0.6,oddMV:v*1.01+0.6,
                    noiseMV:1.3,driftMV:0.9,bandMHz:band))
                ordinal+=1
            }
            let adc=LiveRefDC(id:id,tableSHA256:hash,boot:boot,readings:rows)
            var edges=[LiveRefAlignment]()
            for source in NativeBoardCalibration.sources {
                precondition(keys.insert(LiveRefAlignmentCache.key(id,source,band)).inserted)
                let sign:Double=source.rising ? 1:-1
                var points=[LiveRefAlignment.Point]()
                while let step=try LiveRefAlignment.nextStep(points) {
                    let t=Double(step)*2.5,y=t+2.1*sign
                    points.append(.init(ordinal:ordinal,steps:step,reference:UInt64(ordinal)*2000,
                        tableMV:t,beforeMV:y-14*sign,afterMV:y+14*sign,evenMV:y-0.1,oddMV:y+0.1,
                        peerMV:0,source:source,bandMHz:band))
                    ordinal+=1
                }
                let fit=Array(points.prefix(LiveRefAlignment.fit.count))
                let report=try LiveRefAlignment.FitCheck(fit)
                precondition(report.passed && abs(report.medianMV-2.1*sign)<1e-10)
                requireFailure {try LiveRefAlignment.FitCheck(Array(fit.dropFirst()))}
                requireFailure {try LiveRefAlignment.FitCheck([fit[0]]+fit.dropFirst().reversed())}
                for change in [0,1,2] {
                    let high=fit.enumerated().map {j,row in
                        let amount=change==0 ? 23.0:change==1 ? (j==0 ? 7.0:0.0):(row.steps==0 ? 5.0:0.0)
                        let new=row.tableMV+amount
                        return LiveRefAlignment.Point(ordinal:row.ordinal,steps:row.steps,reference:row.reference,
                            tableMV:row.tableMV,beforeMV:new-14*sign,afterMV:new+14*sign,evenMV:new,
                            oddMV:new,peerMV:0,source:source,bandMHz:band)
                    }
                    let bad=try LiveRefAlignment.FitCheck(high)
                    precondition(!bad.passed && ![bad.withinBiasLimit,bad.withinSpreadLimit,bad.withinLevelLimit][change])
                    let detail=LiveRefAlignment.Rejected(sample:9,source:source,fit:bad)
                    precondition(detail.description.contains(source.label) &&
                                 detail.description.contains(["23.000","7.000","5.000"][change]))
                }
                edges.append(LiveRefAlignment(id:id,tableSHA256:hash,boot:boot,points:points,source:source))
            }
            for full in [false,true] {
                let entry=NativeBoardCalibration.Entry(adc:adc,edges:full ? edges:[],temperature:nil)
                let saved=try JSONEncoder().encode(entry)
                precondition(saved.count<=131072)
                if band==nil {
                    precondition(!String(decoding:saved,as:UTF8.self).contains("bandMHz"))
                    precondition(NativeBoardCalibration.key(id,full,nil)=="ScopeDesk.SelfCal.v1.9."+(full ? "full":"dc"))
                }
                let read=try JSONDecoder().decode(NativeBoardCalibration.Entry.self,from:saved)
                let proof=try read.verify(id,hash:hash,full:full,bandMHz:band)
                precondition(proof.bandwidthMHz==width && proof.adc.bandwidthMHz==width)
                precondition(proof.comparators.allSatisfy{$0.bandMHz==band})
                precondition(proof.through==(full ? 264:48) && proof.temperature==nil)
                if CommandLine.arguments.dropFirst().first != "--competing-lock",
                   let root=ProcessInfo.processInfo.environment["SCOPEDESK_TEST_CAL_REPLAY"] {
                    let kind=full ? "full":"dc"
                    let file=URL(fileURLWithPath:root,isDirectory:true).appendingPathComponent("\(width)-\(kind)")
                    // Keep the synthetic entry portable. No session UUID leaves the test process.
                    precondition(!boot.isEmpty)
                    let portable=String(decoding:saved,as:UTF8.self)
                        .replacingOccurrences(of:boot,with:"fixture-session")
                    try Data(portable.utf8).write(to:file.appendingPathExtension("json"),options:.withoutOverwriting)
                    try JSONEncoder().encode(proof).write(to:file.appendingPathExtension("report"),options:.withoutOverwriting)
                }
                for different in bands where different != band {
                    requireFailure {try read.verify(id,hash:hash,full:full,bandMHz:different)}
                }
                requireFailure {try read.verify(other,hash:hash,full:full,bandMHz:band)}
                requireFailure {try read.verify(id,hash:String(repeating:"d",count:64),full:full,bandMHz:band)}
                requireFailure {try read.verify(id,hash:hash,full:!full,bandMHz:band)}
            }
        }
        precondition(keys.count==18 && LiveRefDC.request(id,0,bandMHz:500)==nil)
        for invalid in [["band500"],["band175","band300"],["175"],["band20"],["band175","extra"]] {
            requireFailure {try LiveRefCLI.calibrationBand(args+invalid)}
        }
        print("Band calibration: 3 front presets, 18 cache keys, 6 complete reports, stale binding, wrong band and old 20 MHz format passed")
    }
}
