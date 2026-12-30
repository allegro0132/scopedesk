#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// The phase DAC changes a real clock, but the witness is a TDC inside
/// each device. No detector result enrolls a BNC input in display deskew.
enum ClockDetector {
    typealias Phase=LivePhaseIntent.Action
    typealias D=DetectorPhase
    /// Both drivers return all DMA pages before the gap. Only the ordered
    /// pair reservation and the volatile clock settings span this interval.
    enum Pause:Int,Sendable,CaseIterable {
        case minute=60, fiveMinutes=300, quarterHour=900
        init?(argument:String) {
            guard let p=Self.allCases.first(where:{"hold-\($0.rawValue)s"==argument}) else {return nil}
            self=p
        }
        func wait(stop:StreamStop,progress:@Sendable (Int)->Void)throws {
            let end=DispatchTime.now()+(.seconds(rawValue))
            var last=0
            while true {
                if stop.requested {throw CancellationError()}
                let now=DispatchTime.now()
                if now>=end {return}
                let elapsed=end.uptimeNanoseconds-now.uptimeNanoseconds
                let seconds=Int((elapsed+999_999_999)/1_000_000_000)
                if seconds != last {progress(-seconds);last=seconds}
                Thread.sleep(forTimeInterval:min(0.10,Double(elapsed)/1e9))
            }
        }
    }
    struct Hold:Sendable,Encodable,Equatable {
        let seconds:Int
        let idleUS,referenceTicks:UInt64

        /// Require a real gap on both clocks. Subtract the 61-bit counters
        /// before scaling. Use the observation brackets, not a conversion
        /// between the PCIe epoch and the Mac's monotonic epoch.
        init(_ duration:Pause,released:UInt64,resumed:UInt64,tx:UInt64,rx:UInt64,
             shortest:UInt64,longest:UInt64)throws {
            let required=UInt64(duration.rawValue)*1_000_000
            guard released>0,resumed>released,resumed-released>=required,
                  resumed-released<=required+5_000_000,tx==rx,
                  tx>=required*625/4,tx<=(required+6_000_000)*625/4,
                  shortest>=resumed-released,longest>=shortest,longest<=required+6_000_000
            else {throw D.Reject.drift}
            let margin=4000+required/1000
            guard tx*4+margin*625>=shortest*625,tx*4<=(longest+margin)*625 else {throw D.Reject.drift}
            seconds=duration.rawValue;idleUS=resumed-released;referenceTicks=tx
        }

        init(_ duration:Pause,_ previous:LiveBusCLI.Arm,_ next:LiveBusCLI.Arm)throws {
            guard previous.sequence==64,next.sequence==1,previous.hit,next.hit,
                  let a=previous.sourceCycle,let b=previous.listenerCycle,
                  let c=next.sourceCycle,let d=next.listenerCycle,
                  a.ordinal+1==c.ordinal,b.ordinal+1==d.ordinal,
                  let x=previous.sourceREF,let y=previous.listenerREF,
                  let u=next.sourceREF,let v=next.listenerREF,
                  x<u,y<v,max(a.publishedUS,b.publishedUS)<min(c.beganUS,d.beganUS)
            else {throw D.Reject.drift}
            try self.init(duration,released:max(a.publishedUS,b.publishedUS),resumed:min(c.beganUS,d.beganUS),
                          tx:u-x,rx:v-y,shortest:min(c.armedUS,d.armedUS)-max(a.observedUS,b.observedUS),
                          longest:max(c.observedUS,d.observedUS)-min(a.armedUS,b.armedUS))
        }
    }
    /// A TDC phase index is an integral ADC sample within a coarse tick.
    /// Compare only changes in the per-card counter difference, before
    /// multiplication, so neither the device epoch nor its sign can
    /// overflow. Do not fold a missing full sample into a small residual.
    struct Continuity:Encodable,Sendable {
        let coarseChanges,sampleChanges:Int
        let spanPS,rmsPS:Double
        let firstTick:Int64
        let fractionalPS:Double
        init(_ points:[(tick:Int64,phase:Int,fine:Double)])throws {
            guard points.count==33,let first=points.first else {throw D.Reject.count}
            var coarse=0,sample=0
            var deltas=[Double]()
            for x in points {
                guard (-(1<<61)..<(1<<61)).contains(x.tick),(-(1<<61)..<(1<<61)).contains(first.tick),
                      (-15...15).contains(x.phase),x.fine.isFinite,abs(x.fine)<=400 else {throw D.Reject.range}
                let tick=x.tick-first.tick
                guard abs(tick)<=1 else {throw D.Reject.unstable}
                let move=Int(tick)*16+x.phase-first.phase
                if tick != 0 {coarse+=1}
                if move != 0 {sample+=1}
                deltas.append(Double(move)*400-(x.fine-first.fine))
            }
            coarseChanges=coarse;sampleChanges=sample
            // Keep the two independent free-running counters in integer
            // units. Use the same 32 samples as the phase estimator.
            firstTick=first.tick
            fractionalPS=Double(first.phase)*400-first.fine+deltas.dropFirst().reduce(0,+)/32
            let mu=deltas.reduce(0,+)/Double(points.count)
            spanPS=(deltas.max() ?? .infinity)-(deltas.min() ?? 0)
            rmsPS=sqrt(deltas.reduce(0.0){$0+($1-mu)*($1-mu)}/Double(points.count))
            guard spanPS<=80 else {throw D.Reject.unstable}
        }
        /// Compare full sample motion between phases. A one-sample
        /// discontinuity cannot be disguised by the modulo phase fit.
        func verifyMotion(from prior:Self,predictedPS:Double)throws {
            let tick=firstTick-prior.firstTick
            guard (-2...2).contains(tick),predictedPS.isFinite else {throw D.Reject.drift}
            let movement=6400*Double(tick)+fractionalPS-prior.fractionalPS
            guard abs(movement+predictedPS)<=20 else {throw D.Reject.drift}
        }
        init(_ packet:ClockBridgeReport)throws {
            guard packet.reports.count==2,packet.reports.allSatisfy({$0.samples.count==33}) else {throw D.Reject.count}
            let a=packet.reports[0],b=packet.reports[1]
            func fine(_ r:SyncPulseReading,_ lower:Int)->Double {
                400*Double(r.rawCode-lower)/Double(r.width)
            }
            let points=zip(a.samples,b.samples).map { x,y in
                (tick:Int64(y.reference)-Int64(x.reference),phase:y.phase-x.phase,
                 fine:fine(y,b.lower)-fine(x,a.lower))
            }
            try self.init(points)
        }
    }
    struct Recheck:Sendable,Encodable {
        let packet:ClockBridgeReport
        let round:D.Round
        let continuity:Continuity
        let driftPS:Double
        init(_ next:ClockBridgeReport,_ state:Summary)throws {
            guard let prior=state.packets.last,let before=state.rounds.last,
                  let origin=state.continuity.last,prior.reports.count==2,
                  next.reports.count==2,zip(prior.reports,next.reports).allSatisfy({
                      $0.dacCode==$1.dacCode && $1.phaseStep==4
                  }) else {throw D.Reject.count}
            packet=next
            round=try ClockDetector.summarize(next,prior)
            continuity=try Continuity(next)
            driftPS=try round.recheck(after:before)
            // Compare on the unwrapped axis too. A whole-sample change
            // is invisible to the modulo 400 ps phase estimator.
            try continuity.verifyMotion(from:origin,predictedPS:driftPS)
            let ticks=continuity.firstTick-origin.firstTick
            let shift=Double(ticks)*6400+continuity.fractionalPS-origin.fractionalPS
            guard abs(shift)<=6,abs(shift+driftPS)<=0.1 else {throw D.Reject.drift}
        }
    }
    struct Summary:Sendable,Encodable {
        var recheck:Recheck?
        var hold:Hold?
        var packets=[ClockBridgeReport]()
        var rounds=[D.Round]()
        var continuity=[Continuity]()
        // Trigger timestamps and driver receipts only. Capture arrays stay in RAM.
        var triggers=[LiveBusCLI.Result]()
        var reference:LiveBusTiming.Backplane?
        var fit:D.Fit?
        var refinement:D.Refinement?
        var rejection:String?
        var held=false
        let periodPS=400
        let measuredAperture=false
        let measuredExternalSignal=false
        let storedOnDevice=false
    }
    struct Next {
        fileprivate let previous:[LivePhaseReceipt]
        fileprivate let packet:ClockBridgeReport
        fileprivate let action:Phase
        fileprivate let fs:Int?
        func check(_ tx:LivePhaseIntent,_ rx:LivePhaseIntent,scan:Chassis,correctionFS:Int?)throws {
            guard action==tx.action,action==rx.action,fs==correctionFS,tx.diagnostic,!rx.diagnostic,
                  previous.count==2,packet.reports.count==2,packet.handoffs.count==33 else {
                throw LivePhaseIntent.invalid
            }
            for (i,t) in [tx,rx].enumerated() {
                let c=previous[i],r=packet.reports[i],p=try scan.fleetEndpoint(t.id).probe
                guard c.id==t.id,t.id==r.id,c.role==t.role,t.role==r.role,t.sessionUS==c.sessionUS,
                      action.follows(c.step),c.code==t.previous,c.matches(p),c.sequence+1==t.sequence,
                      t.ordinal==c.ordinal+(action == .check ? 128:4),
                      t.reference>(r.samples.last?.reference ?? .max),
                      p["SyncPulseSequence"]==c.sequence,p["SyncPulseRoute"]==t.role,
                      p["SyncPulseCheckpoint"]==c.step,p["SyncPulseOrdinal"]==c.ordinal,
                      p["SyncPulseIndex"]==33,p["SyncPulseGates"]==5,p["SyncPulseRestored"]==1,
                      p["SyncPulseFailure"]==0,p["SyncPulseRetained"]==0 else {throw LivePhaseIntent.invalid}
            }
        }
    }
    static func setting(_ c:LivePhaseReceipt)->Double {
        Double(c.code-c.zero)*Double(c.stepAS)/1e6
    }
    static func summarize(_ packet:ClockBridgeReport,_ prior:ClockBridgeReport?)throws->D.Round {
        guard packet.reports.count==2,packet.handoffs.count==33 else {throw D.Reject.count}
        let channels=try packet.reports.enumerated().map { i,r in
            guard r.role==i+1,r.samples.count==33,
                  r.tdcArm==(i==0 ? "Clock10Pulse":"PXI_Trig0"),
                  r.samples.enumerated().allSatisfy({ $0.offset+1==$0.element.index }) else {throw D.Reject.count}
            if let prior {
                let last=prior.reports[i]
                guard last.id==r.id,last.phaseSequence+1==r.phaseSequence,
                      Phase(rawValue:r.phaseStep)?.follows(last.phaseStep)==true,
                      last.tableSHA256==r.tableSHA256,last.lower==r.lower,last.upper==r.upper,
                      last.samples.last?.armEcho==r.samples.first?.armEcho,
                      last.samples.last?.txEcho==r.samples.first?.txEcho,
                      let a=last.samples.last,let b=r.samples.first,a.reference<b.start,
                      packet.handoffs[0].opened[i][0]>prior.handoffs[32].closed[i][4] else {throw D.Reject.drift}
            }
            return try D.Channel(r.samples.map(\.internalDelayPS),clipped:r.samples.filter(\.clipped).count)
        }
        return try D.Round(channels[0],channels[1])
    }
    static func run(_ plan:LiveBusPlan,stop:StreamStop,generation:UUID,reservation lock:LiveBusReservation,
                    pause:Pause?=nil,progress:@escaping @Sendable(Int)->Void)throws->LivePilot.Report {
        let a=plan.source.id,b=plan.listener.id
        let bad=LivePhaseIntent.invalid
        try lock.require([a,b])
        var state=Summary(),controls=[[LivePhaseReceipt]](),counts=[Int](),stability=[LivePilot.Stability]()
        func command(_ action:Phase,proof:Next?=nil)throws {
            let c=try LivePhaseRun.apply(a,b,action:action,diagnostic:true,correctionFS:proof?.fs,
                                         detector:proof,generation:generation,reservation:lock)
            guard c.count==2,c[0].sessionUS==c[1].sessionUS,c[0].sessionUS>0,
                  controls.isEmpty || controls[0][0].sessionUS==c[0].sessionUS else {throw bad}
            controls.append(c)
        }
        func released(_ last:LiveBusFrame)throws {
            try lock.require([a,b])
            guard generation==FleetNative.coordinator.generation,let current=controls.last,
                  current.count==2,current[0].id==a,current[1].id==b else {throw SD200Plan.changed}
            let scan=try Chassis.scan()
            for (c,f) in zip(current,[last.source,last.listener]) {
                let p=try scan.fleetEndpoint(c.id).probe
                guard c.matches(p),c.ordinal+64==f.ordinal,p["LiveRefOrdinal"]==f.ordinal,
                      p["LiveRefVerifiedThrough"]==f.ordinal,p["LiveRefInFlight"]==0,
                      p["LiveRefReference"]==Int(exactly:f.reference),
                      p["PCICommand"]==0,p["LiveRefRetained"]==0,p["LiveRefRestored"]==1,
                      p["LiveRefFrontReleased"]==1,p["LiveRefPinsReleased"]==1
                else {throw SD200Plan.changed}
            }
        }
        func step(_ count:Int)throws {
            let batch=LivePilot.Batch(plan,mode:.stability,recordTiming:true)
            for k in 0..<(count==128 ? 2:1) {
                if k==1,let pause {
                    guard batch.result.count==64,let last=batch.result.last,last.hit else {throw bad}
                    try released(last)
                    try pause.wait(stop:stop,progress:progress)
                    try released(last)
                    progress(5)
                }
                if stop.requested {throw CancellationError()}
                try LiveBusRun.run(plan,stop:stop,generation:generation,reservation:lock) { frame in
                    batch.receive(frame) && batch.result.count<count
                }
                if let failure=batch.result.failure {throw failure}
            }
            if stop.requested {throw CancellationError()}
            let frames=batch.result
            guard count==frames.count,count==frames.epochs.count,let first=frames.epochs.first,
                  let last=frames.last,last.hit,!last.partial,!last.cancelled else {throw bad}
            guard frames.arms.count==count else {throw bad}
            let f=plan.source
            for start in stride(from:0,to:count,by:64) {
                state.triggers.append(.init(source:a,listener:b,input:f.io.label(f.input),rising:f.rising,
                    programmedMV:f.programmedMV,requestedMV:f.levelMV,correction:f.correction,
                    points:f.points,segments:f.segments,diagnostic:f.diagnostic,
                    bandMHz:f.io.bandwidth,arms:Array(frames.arms[start..<min(start+64,count)])))
            }
            counts.append(count)
            if count==128 {
                if let pause {state.hold=try Hold(pause,frames.arms[63],frames.arms[64])}
                guard let checked=try? LivePilot.Stability(frames.epochs,trial:false,initial:first,
                    settingPS:Int(setting(controls[controls.count-1][1]).rounded())) else {throw D.Reject.drift}
                stability.append(checked)
                guard checked.constant else {throw D.Reject.drift}
                if (3...4).contains(state.continuity.count),let q=state.continuity.last {
                    state.reference=LiveBusTiming.Backplane(firstTick:q.firstTick,fractionalPS:q.fractionalPS,
                                                          triggerTick:first)
                }
            }
        }
        try step(4)
        try command(.center)
        do {
            for stage in 0...3 {
                progress(stage+1)
                if stop.requested {throw CancellationError()}
                guard controls.count==stage+1 else {throw bad}
                let c=controls[stage]
                let raw=try ClockBridgeReport.run(a,b,count:33,generation:generation,reservation:lock,
                                                   controls:c,stop:stop)
                let prior=state.packets.last
                state.packets.append(raw)
                let summary=try summarize(raw,prior)
                let epoch=try Continuity(raw)
                state.continuity.append(epoch)
                state.rounds.append(summary)
                let action:Phase
                var adjustment:Int?
                let actual=setting(c[1])
                switch stage {
                case 0:action = .pilot
                case 1:
                    let fit=try D.Fit(center:state.rounds[0],pilot:summary,actualPS:actual)
                    try epoch.verifyMotion(from:state.continuity[0],predictedPS:fit.relativeChange.phasePS)
                    state.fit=fit
                    adjustment=fit.commandFS
                    action = .correct
                case 2:
                    guard let fit=state.fit else {throw bad}
                    try epoch.verifyMotion(from:state.continuity[1],predictedPS:(actual-fit.pilotPS)*fit.gain)
                    let refinement=try D.Refinement(fit:fit,center:state.rounds[0],pilot:state.rounds[1],
                                                    corrected:summary,actualPS:actual)
                    state.refinement=refinement
                    adjustment=refinement?.commandFS
                    action=refinement==nil ? .check:.refine
                default:
                    guard let trim=state.refinement else {throw bad}
                    try epoch.verifyMotion(from:state.continuity[2],predictedPS:(actual-trim.previousPS)*trim.localGain)
                    try trim.verify(center:state.rounds[0],pilot:state.rounds[1],corrected:state.rounds[2],
                                    final:summary,actualPS:actual)
                    action = .check
                }
                if action == .check {progress(5)}
                let next=Next(previous:c,packet:raw,action:action,fs:adjustment)
                try step(action == .check ? 128:4)
                if stop.requested {throw CancellationError()}
                try command(action,proof:next)
                if action == .check {break}
            }
            guard let end=controls.last,end.allSatisfy({$0.step==4 && $0.writes==0 && $0.code==$0.previous}),
                  let reference=state.reference else {throw D.Reject.drift}
            progress(6)
            let after=try ClockBridgeReport.run(a,b,count:33,generation:generation,reservation:lock,
                                                 controls:end,stop:stop)
            if stop.requested {throw CancellationError()}
            let checked=try Recheck(after,state)
            let post=checked.continuity
            guard LiveBusTiming.Backplane(firstTick:post.firstTick,fractionalPS:post.fractionalPS,
                                          triggerTick:reference.triggerTick) != nil else {throw D.Reject.drift}
            state.recheck=checked
            state.held=true
        } catch let e as D.Reject {
            state.rejection=String(describing:e)
            try command(.home)
        } catch is CancellationError {
            try command(.home)
            throw CancellationError()
        }
        return LivePilot.Report(source:a,listener:b,mode:LivePilot.Mode.detector.rawValue,acquisitions:counts,
                                controls:controls,groups:[],fit:nil,measuredAperture:false,
                                stability:stability,detector:state,includesProbesAndAnalogPaths:false)
    }
}
#endif
