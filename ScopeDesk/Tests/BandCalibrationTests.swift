import Foundation

/// Build complete runs from independent measurements and exercise the real
/// cache decoder. No preference writes or hardware connections are made.
extension FleetDesktopTests {
    private static func timedSweep(_ id:FleetBinding,_ source:LiveRefComparator,_ width:UInt32,
                                   _ hash:String,_ boot:String,_ ordinal:inout Int)throws->LiveRefAlignment {
        typealias Run=LiveRefAlignment
        typealias Timing=Run.Timing
        // Slopes vary, and the trailing edge shifts independently of REF.
        // Only one point on the leading edge agrees with all quiet holds.
        func make(_ step:Int,_ n:Int,_ quiet:Bool)throws->Run.Window {
            let level=Double(step)*2.5
            let offset=Double((n%4)*100)
            let slope=Double(2+n%2)
            let walk=width==300 ? Run.InternalSample.walkMV(-slope/0.4):0
            let baseline=level-10+(quiet ? 0:slope*(6+offset/400)-walk)
            var y=Array(repeating:baseline,count:1024)
            if !quiet {
                let end=11+n%5
                for k in 0...(2*end) {y[351+k]-=Double(min(k,2*end-k))*slope}
            }
            let a=stride(from:0,to:1024,by:2).reduce(0.0){$0+y[$1]}/512
            let b=stride(from:1,to:1024,by:2).reduce(0.0){$0+y[$1]}/512
            let p=Run.Point(ordinal:n,steps:step,reference:UInt64(n)*2000,tableMV:level,
                beforeMV:baseline+16,afterMV:baseline-20,evenMV:a,oddMV:b,peerMV:0,source:source,bandMHz:width)
            return try Run.Window(p,y,offset)
        }
        var input=[Run.Window]()
        for step in Timing.controlSteps+Run.fit {
            input.append(try make(step,ordinal,step>=16))
            ordinal+=1
        }
        let (timing,training)=try Timing.estimate(input)
        precondition(timing.leadPS==62000 && timing.anchorMV == -10 && timing.fine.min()==0)
        // A rejected timing fit never reaches the ordinary nine-point
        // offset check. The session must preserve its own cause even if
        // the temporary training windows have already been released.
        func rejects(_ expected:Run.TimingIssue,_ work:()throws->Void)throws {
            do {
                try work()
                fatalError("accepted invalid internal timing")
            } catch let failure as Run.Rejected {
                precondition(failure.timingIssue==expected)
                for exact in [nil,16] as [Int?] {
                    let attempt=LiveRefCalibrationRun(id,source:source,bandMHz:width,exactStep:exact)
                    let reported=attempt.rejection(15,cause:failure)
                    precondition(reported.timingIssue==expected && reported.sample==15 && reported.fit==nil)
                    precondition(reported.source==source && reported.total==(exact==nil ? 60:42))
                    precondition(reported.description.contains(source.label) && reported.description.contains(expected.message))
                    precondition(attempt.result==nil)
                }
            }
        }
        func control(_ bias:Double,_ peak:Double=0)->Run.Control {
            let p=input[0].point
            let v=p.tableMV+bias
            let point=Run.Point(ordinal:p.ordinal,steps:p.steps,reference:p.reference,tableMV:p.tableMV,
                beforeMV:v+12,afterMV:v-12,evenMV:v,oddMV:v,peerMV:0,source:source,bandMHz:width)
            return Run.Control(point:point,peakMV:peak)
        }
        let test=LiveRefCalibrationRun(id,source:source,bandMHz:width)
        let absent=LiveRefFrame(settings:test.first,ordinal:1,scales:[],activeMV:0,rearmMV:0,
                                timing:nil,header:Array(repeating:0,count:32),bytes:Data())
        try rejects(.window) {_=try test.next(absent,hash:hash)}
        precondition(test.result==nil)
        let ref=control(0).point
        var spike=Array(repeating:ref.tableMV,count:1024)
        // Opposite impulses preserve both the mean and the ramp slope.
        spike[320]-=110;spike[703]-=110;spike[100]+=110;spike[923]+=110
        try rejects(.peak(110)) {_=try Run.Window(ref,spike,0)}
        try rejects(.controls(1)) {_=try Timing.anchor([control(0),control(0,8)])}
        try rejects(.bias(-23)) {_=try Timing.anchor([control(-23),control(-23)])}
        try rejects(.spread(4)) {_=try Timing.anchor([control(-6),control(-10),control(-10)])}
        let edge=try Timing.anchor([control(22.5),control(22.5,7.99)])
        precondition(edge==22.5)
        let quiet=try input.map {try make($0.point.steps,$0.point.ordinal,true)}
        try rejects(.transients(0)) {_=try Timing.estimate(quiet)}
        let busy=try input.map {try make($0.point.steps,$0.point.ordinal,false)}
        try rejects(.controls(0)) {_=try Timing.estimate(busy)}
        let limit=Timing(controls:timing.controls,anchorMV:timing.anchorMV,leadPS:48000,coarse:timing.coarse,fine:timing.fine)
        let early=try input.suffix(Run.fit.count).map {try $0.pick(limit.leadPS)}
        try rejects(.search(48000)) {try limit.check(early)}
        var controls=timing.controls
        controls[0]=control(31)
        let invalidLevel=Timing(controls:controls,anchorMV:timing.anchorMV,leadPS:timing.leadPS,
                                coarse:timing.coarse,fine:timing.fine)
        try rejects(.controlLevel(1)) {try invalidLevel.check(training)}
        var measured=training
        measured[0].internalSample=Run.InternalSample(leadPS:timing.leadPS,peakMV:20,evenMV:12,oddMV:1,
            slewMVPerNS:width==300 ? 0:nil,peakLeadPS:width==300 ? timing.leadPS:nil)
        try rejects(.measurement(7)) {try timing.check(measured)}
        try Timing.verifyErrors(16_000_000,baseline:25_000_000,deviation:4)
        requireFailure {try Timing.verifyErrors(-1,baseline:25_000_000,deviation:4)}
        requireFailure {try Timing.verifyErrors(1,baseline:25_000_000,deviation:Double.nan)}
        try rejects(.rms(4.1)) {try Timing.verifyErrors(16_810_000,baseline:25_000_000,deviation:4)}
        try rejects(.improvement(4,3.4)) {try Timing.verifyErrors(11_560_000,baseline:16_000_000,deviation:4)}
        try Timing.verifyErrors(11_559_999,baseline:16_000_000,deviation:4)
        try rejects(.median(4.25)) {try Timing.verifyErrors(1,baseline:16_000_000,deviation:4.25)}
        let opaque=LiveRefCalibrationRun(id,source:source,bandMHz:width).rejection(15,cause:Run.invalid)
        precondition(opaque.timingIssue==nil && opaque.fit==nil)
        var measurements=training
        while let step=try Run.nextStep(measurements,anchor:timing.anchorMV) {
            let w=try make(step,ordinal,step>=16)
            measurements.append(try w.pick(timing.leadPS))
            ordinal+=1
        }
        func entry(_ t:Timing?,_ points:[Run.Point])->Run {
            Run(id:id,tableSHA256:hash,boot:boot,points:points,timing:t,source:source)
        }
        func checked(_ x:Run)throws->LiveRefCorrection {
            try x.checked(for:id,boot:boot,hash:hash,bandMHz:width)
        }
        let x=entry(timing,measurements)
        let correction=try checked(x)
        let data=try JSONEncoder().encode(x)
        precondition(correction.measurementLeadPS==62000 && correction.deltaSteps==4 &&
                     correction.nodeSteps==[4,4,4,4,4] && correction.maximumMedianErrorMV<1e-8 && data.count<=32768)
        var exactKeys=Set<String>()
        for target in Run.targets {
            var values=training
            var n=training.last!.ordinal+1
            while let step=try Run.nextStep(values,anchor:timing.anchorMV,exactStep:target) {
                values.append(try make(step,n,step>=16).pick(timing.leadPS))
                n+=1
            }
            var one=entry(timing,values)
            one.exactStep=target
            let profile=try checked(one)
            let command=try LiveRefCLI.exactTarget("at\(target*5/2)")
            precondition(command==target && values.count+Timing.controlSteps.count==42 && Run.exactCount==42)
            precondition(profile.valid && profile.nodeSteps==[4] && profile.exactStep==target)
            let unique=LiveRefAlignmentCache.key(id,source,width,exactStep:target)
            precondition(exactKeys.insert(unique).inserted && unique != LiveRefAlignmentCache.key(id,source,width))
            let data=try JSONEncoder().encode(one)
            let roundTrip=try checked(JSONDecoder().decode(Run.self,from:data))
            precondition(data.count<=32768 && roundTrip==profile)
            let full=LiveRefAlignmentCache.key(id,source,width)
            func pick(_ level:Int?,_ records:[String:Data],_ digest:String?=nil)->LiveRefCorrection? {
                LiveRefAlignmentCache.resolve(id,source:source,hash:digest ?? hash,bandMHz:width,
                                              steps:level,board:nil) {records[$0]}
            }
            let entire=try JSONEncoder().encode(x)
            precondition(pick(target,[unique:data])==profile)
            precondition(pick(target,[full:data])==nil && pick(target,[unique:entire])==nil)
            precondition(pick(target+1,[unique:data])==nil && pick(nil,[unique:data])==nil)
            precondition(pick(target,[unique:data],String(repeating:"b",count:64))==nil)
            precondition(pick(target,[full:entire,unique:data])==correction)
            precondition(pick(target,[full:entire,unique:Data()])==correction)
            precondition(pick(target,[full:Data(),unique:data])==profile)
            for j in -16...16 {
                let own=j==target
                precondition(profile.covers(j)==own && profile.shift(j)==(own ? 4:0))
                precondition(abs(profile.bias(j)-(own ? -10:0))<1e-8)
                let s=LiveRefSettings(id:id,input:source.input,rising:false,steps:j,points:16384,
                                      diagnostic:false,hold:true,batch:true,correction:profile,quarter:2,io:LiveRefIO(bandMHz:width))
                precondition((s.choice != nil)==own)
            }
            for wrong in [nil,target==16 ? 8:16,1,Int.max] {
                var bad=one
                bad.exactStep=wrong
                requireFailure {try checked(bad)}
            }
            var swapped=x
            swapped.exactStep=target
            requireFailure {try checked(swapped)}
            var bad=one
            bad.timing=nil
            requireFailure {try checked(bad)}
            for i in [0,8,9,17,18,26,27,35] {
                var short=values
                short.remove(at:i)
                var broken=entry(timing,short)
                broken.exactStep=target
                requireFailure {try checked(broken)}
            }
        }
        for token in ["at","at-0","at+40","at19","at10","at040","at40 "] {
            requireFailure {try LiveRefCLI.exactTarget(token)}
        }
        requireFailure {try Run.Schedule(17)}
        requireFailure {try Timing.estimate(Array(input.dropLast()))}
        requireFailure {try checked(entry(nil,measurements))}
        let wrong=Timing(controls:timing.controls,anchorMV:timing.anchorMV,leadPS:timing.leadPS+20,
                         coarse:timing.coarse,fine:timing.fine)
        requireFailure {try checked(entry(wrong,measurements))}
        var altered=measurements
        altered[4].internalSample=nil
        requireFailure {try checked(entry(timing,altered))}
        if width==300 {
            precondition(measurements[0].internalSample?.slewMVPerNS != nil)
            for bad in [nil,Int.min,32000,63500,Int.max] {
                altered=measurements
                altered[0].internalSample?.peakLeadPS=bad
                requireFailure {try checked(entry(timing,altered))}
            }
            for bad in [nil,Double(41),-200,Double.nan] {
                altered=measurements
                altered[0].internalSample?.slewMVPerNS=bad
                requireFailure {try checked(entry(timing,altered))}
            }
        }
        var invalid=timing.controls
        invalid.swapAt(0,3)
        let stale=Timing(controls:invalid,anchorMV:timing.anchorMV,leadPS:timing.leadPS,
                         coarse:timing.coarse,fine:timing.fine)
        requireFailure {try checked(entry(stale,measurements))}
        return x
    }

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
                if let band,!source.rising {
                    let x=try timedSweep(id,source,band,hash,boot,&ordinal)
                    edges.append(x)
                    continue
                }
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
                if band==nil {
                    let input=source.input
                    let dualKey=LiveRefAlignmentCache.key(id,source,nil)
                    let quadKey=LiveRefAlignmentCache.key(id,source,nil,quadInput:input)
                    precondition(quadKey != dualKey)
                    let four=points.map {p in LiveRefAlignment.Point(ordinal:p.ordinal,steps:p.steps,
                        reference:p.reference,tableMV:p.tableMV,beforeMV:p.beforeMV,afterMV:p.afterMV,
                        evenMV:p.evenMV,oddMV:p.oddMV,peerMV:nil,
                        quarterMeansMV:[p.evenMV,p.oddMV,p.evenMV,p.oddMV],source:source)}
                    let run=LiveRefCalibrationRun(id,source:source,oneChannel:OneChannel(input))
                    precondition(run.first.input==input && run.first.io.oneChannel?.input==input &&
                        run.first.traverse && run.first.diagnostic && run.first.choice != nil && !run.first.io.drives)
                    func data(_ p:[LiveRefAlignment.Point])throws->Data {
                        try JSONEncoder().encode(LiveRefAlignment(id:id,tableSHA256:hash,boot:boot,points:p,source:source))
                    }
                    func pick(_ i:Int?,_ key:String,_ bytes:Data)->LiveRefCorrection? {
                        LiveRefAlignmentCache.resolve(id,source:source,hash:hash,bandMHz:nil,
                            steps:16,board:nil,quadInput:i) {$0==key ? bytes:nil}
                    }
                    let quad=try data(four),dual=try data(points)
                    precondition(quad.count<=32768 && pick(input,quadKey,quad)?.quadInput==input)
                    precondition(pick(input,quadKey,dual)==nil && pick(nil,dualKey,quad)==nil)
                    precondition(pick(nil,quadKey,quad)==nil && pick(1-input,quadKey,quad)==nil)
                }
                var corrupt=points
                let last=corrupt.removeLast()
                let y=last.meanMV+9
                corrupt.append(.init(ordinal:last.ordinal,steps:last.steps,reference:last.reference,
                    tableMV:last.tableMV,beforeMV:y-14*sign,afterMV:y+14*sign,
                    evenMV:y-0.1,oddMV:y+0.1,peerMV:0,source:source,bandMHz:band))
                do {
                    let failed=LiveRefAlignment(id:id,tableSHA256:hash,boot:boot,points:corrupt,source:source)
                    _=try failed.checked(for:id,boot:boot,hash:hash,bandMHz:band)
                    fatalError("corrupt final holdout admitted")
                } catch let reason as LiveRefAlignment.Rejected {
                    guard let q=reason.validation else {fatalError("missing holdout details")}
                    precondition(q.worstRecord==points.count && q.maximumPointMV>8 &&
                                 q.medianWithinBound && q.improved && reason.description.contains(String(points.count)))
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
                precondition(proof.through==(full ? (band==nil ? 264:276):48) && proof.temperature==nil)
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
        print("Band calibration: 3 front presets, 18 cache keys, 6 complete reports, 4 independent timing fits, 20 exact levels, precedence, stale binding, wrong band and old 20 MHz format passed")
    }
}
