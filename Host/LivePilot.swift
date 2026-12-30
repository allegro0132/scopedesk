#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

enum LivePilot {
    typealias Pilot=SharedClockPilot
    typealias Phase=LivePhaseIntent.Action
    enum Mode:String,Sendable {
        case prepare="prepare-disconnected"
        case blank="clk-out-open-disconnected"
        case board="clk-out-common-10x"
        case external="external-common-100mhz"
        case weak="external-common-100mhz-ch1-open"
        case stepOpen="external-open-disconnected"
        case stability="bus-stability-disconnected"
        case detector="clock-align-disconnected"
        case home
        var internalStep:Bool {self == .weak || self == .stepOpen}
        var measures:Bool {self == .board || self == .external || self == .weak}
        var externalTone:Bool {self == .external || internalStep}
        var output:Bool {self == .blank || self == .board}
    }
    /// Stability of the digital reference endpoint, independent of sample
    /// phase. A constant count difference says nothing about ADC deskew.
    /// Keep both 64-event batches, including the boundary observation.
    struct Stability:Sendable,Encodable {
        let receiverRequestPS:Int
        let ticksFromFirst:[Int]
        let changes,minority:Int
        var constant:Bool {changes==0}
        init(_ epochs:[Int64],trial:Bool,initial:Int64,settingPS:Int?=nil)throws {
            guard epochs.count==128,let first=epochs.first,let lo=epochs.min(),let hi=epochs.max(),
                  lo > -(1<<61), hi < 1<<61,initial > -(1<<61),initial < 1<<61,hi-lo<=1,
                  abs(lo-initial)<=1,abs(hi-initial)<=1 else {throw Pilot.Failure.unstable}
            receiverRequestPS=settingPS ?? (trial ? 100:0)
            ticksFromFirst=epochs.map{Int($0-initial)}
            changes=zip(epochs,epochs.dropFirst()).filter{$0 != $1}.count
            let matches=epochs.filter{$0==first}.count
            minority=min(matches,epochs.count-matches)
        }
    }
    struct Report:Sendable,Encodable {
        let source,listener:FleetBinding
        let mode:String
        let acquisitions:[Int]
        let controls:[[LivePhaseReceipt]]
        let groups:[Pilot.Evidence]
        let fit:ClockDeskew.Correction?
        let measuredAperture:Bool
        let stability:[Stability]
        var detector:ClockDetector.Summary?=nil
        let referencePeriodAmbiguous=true
        var includesProbesAndAnalogPaths:Bool=false
        let absoluteDelayVerified=false
        let storedOnDevice=false
        var finalPS:Double? {measuredAperture ? groups.last?.measurement.residualPS:nil}
        var sessionUS:UInt64? {controls.last?.first?.sessionUS}

        /// Recover the counter origin only for the original, still-held
        /// oscillator pair. A later board reset, a phase write, a new
        /// service, or a stale trace makes this reference inapplicable.
        func clockReference(_ plan:LiveBusPlan,_ lock:LiveBusReservation)throws->LiveBusTiming.ClockReference? {
            try lock.require(plan.devices)
            guard mode==Mode.detector.rawValue,!measuredAperture,fit==nil,
                  source==plan.source.id,listener==plan.listener.id,!plan.source.diagnostic,
                  let front=plan.source.io.frontPreset,front==plan.listener.io.frontPreset,
                  let d=detector,d.held,d.rejection==nil,let ref=d.reference,
                  controls.count==(d.refinement==nil ? 4:5),let pair=controls.last,pair.count==2,
                  let previous=controls.dropLast().last,previous.count==2,
                  pair[0].sessionUS>0,pair[0].sessionUS==pair[1].sessionUS,
                  d.rounds.count==controls.count-1,d.packets.count==d.rounds.count,let sealed=d.recheck,
                  d.continuity.count==d.rounds.count,d.triggers.count==controls.count+1,stability.count==1,stability[0].constant,
                  stability[0].ticksFromFirst==[Int](repeating:0,count:128) else {return nil}
            if let hold=d.hold {
                guard let pause=ClockDetector.Pause(rawValue:hold.seconds),
                      let x=d.triggers[d.triggers.count-2].arms.last,let y=d.triggers.last?.arms.first,
                      try ClockDetector.Hold(pause,x,y)==hold else {return nil}
            }
            let timing=try ClockDetector.Continuity(d.packets[d.packets.count-1])
            guard timing.firstTick==ref.firstTick,timing.fractionalPS==ref.fractionalPS,
                  let last=d.triggers.last?.arms.last,let tx=last.sourceREF,let rx=last.listenerREF,
                  Int64(rx)-Int64(tx)==ref.triggerTick else {return nil}
            let verified=try ClockDetector.Recheck(sealed.packet,d)
            let final=verified.continuity
            guard let live=LiveBusTiming.Backplane(firstTick:final.firstTick,fractionalPS:final.fractionalPS,
                                                   triggerTick:ref.triggerTick) else {return nil}
            let scan=try Chassis.scan()
            for (i,c) in pair.enumerated() {
                let prev=previous[i]
                guard c.id==plan.devices[i],c.step==4,c.role==i+1,c.writes==0,
                      c.words.count==16,c.words[15]==UInt64(front.field),
                      c.id==prev.id,c.code==prev.code,c.ordinal==prev.ordinal+128,
                      c.sequence==prev.sequence+1,c.sessionUS==prev.sessionUS,
                      c.reference==(i==0 ? tx:rx) else {return nil}
                let p=try scan.fleetEndpoint(c.id).probe
                guard c.matches(p),p["PCICommand"]==0,p["LiveRefInFlight"]==0,
                      p["LiveRefVerifiedThrough"]==p["LiveRefOrdinal"],(p["LiveRefOrdinal"] ?? -1)>=c.ordinal,
                      p["SyncPulseSequence"]==c.sequence,p["SyncPulseRoute"]==c.role,
                      p["SyncPulseCheckpoint"]==4,p["SyncPulseOrdinal"]==c.ordinal,
                      p["SyncPulseIndex"]==33,p["SyncPulseGates"]==5,p["SyncPulseRestored"]==1,
                      p["SyncPulseFailure"]==0,p["SyncPulseRetained"]==0 else {return nil}
            }
            return .init(source:source,listener:listener,sourceOrdinal:pair[0].ordinal,listenerOrdinal:pair[1].ordinal,
                         sourceTable:pair[0].tableSHA256,listenerTable:pair[1].tableSHA256,
                         preset:front,alignment:live,residualPS:verified.round.difference.phasePS)
        }

        /// Called only after reserving the ordered pair. A phase badge on
        /// the console, an earlier calibration or matching port numbers do
        /// not authorize a time offset on new records.
        func calibration(_ plan:LiveBusPlan,_ lock:LiveBusReservation)throws->LiveBusTiming.Calibration? {
            try lock.require(plan.devices)
            guard measuredAperture,groups.count==3,controls.count==3,let fit,
                  source==plan.source.id,listener==plan.listener.id,
                  !plan.source.diagnostic,let front=plan.source.io.frontPreset,
                  front==plan.listener.io.frontPreset,
                  let last=groups.last?.measurement,let pair=controls.last,pair.count==2,
                  pair[0].sessionUS==pair[1].sessionUS,pair[0].sessionUS>0,
                  try ClockDeskew.plan(groups.map(\.measurement)).fit==fit else {return nil}
            let scan=try Chassis.scan()
            for (index,part) in pair.enumerated() {
                guard part.id==plan.devices[index],part.step==4,part.role==index+1,part.writes==0,
                      part.words.count==16,part.words[15]==UInt64(front.field) else {return nil}
                let properties=try scan.fleetEndpoint(part.id).probe
                guard part.matches(properties),properties["PCICommand"]==0,
                      properties["LiveRefInFlight"]==0,
                      properties["LiveRefVerifiedThrough"]==properties["LiveRefOrdinal"],
                      (properties["LiveRefOrdinal"] ?? -1)>=part.ordinal else {return nil}
            }
            return .init(source:source,listener:listener,sourceOrdinal:pair[0].ordinal,listenerOrdinal:pair[1].ordinal,
                         sourceTable:pair[0].tableSHA256,listenerTable:pair[1].tableSHA256,preset:front,
                         epoch:last.epoch,delayPS:last.delayPS,hz:last.hz,residualPS:last.residualPS)
        }
    }
    /// Bound memory and any clock-output interval. Each callback sees an
    /// owned CPU copy, computes one short fit, and keeps only the latest
    /// frame plus compact statistics. Never drop, reorder or skip an arm.
    final class Batch:@unchecked Sendable {
        struct Result {
            var count=0,weakInputs=0
            var last:LiveBusFrame?
            var failure:Error?
            var rows=[Pilot.Reading]()
            var epochs=[Int64]()
            var arms=[LiveBusCLI.Arm]()
            func evidence()throws->Pilot.Evidence {
                if let failure {throw failure}
                guard rows.count==count else {throw Pilot.Failure.shape}
                return try Pilot.Evidence(rows)
            }
        }
        private let lock=NSLock()
        private let setup:LiveBusPlan
        private let mode:Mode
        private let predecessor:LiveBusFrame.Anchor?
        private let recordTiming:Bool
        private var state=Result()
        // One diagnostic driver call admits at most 64 steps. The second
        // call requires a verified final STOP, contiguous raw REF stamps
        // on both cards, and a fresh RX-first grant under the same locks.
        var limit:Int {mode.internalStep || mode == .stability ? 64:mode == .external ? 128:mode == .blank ? 1:4}
        var batches:Int {mode.internalStep || mode == .stability ? 2:1}
        init(_ plan:LiveBusPlan,mode:Mode,after predecessor:LiveBusFrame.Anchor?=nil,recordTiming:Bool=false) {
            self.recordTiming=recordTiming
            setup=plan;self.mode=mode;self.predecessor=predecessor
        }
        func receive(_ frame:LiveBusFrame)->Bool {
            lock.withLock {
                let previous=state.last
                state.count+=1
                state.last=frame
                guard frame.hit,!frame.cancelled,!frame.partial else {return false}
                if mode.measures || mode.internalStep || mode == .stability {
                    do {
                        guard state.count<=limit*batches,1+(state.count-1)%limit==frame.sequence,
                              previous.map({prior in
                                prior.source.ordinal+1==frame.source.ordinal && prior.listener.ordinal+1==frame.listener.ordinal
                              }) != false else {throw Pilot.Failure.shape}
                        if let anchor=previous?.anchor ?? predecessor,frame.sequence==1 {
                            try frame.verifyBoundary(after:anchor)
                        }
                        if mode == .stability {
                            guard frame.source.settings==setup.source,frame.listener.settings==setup.listener,
                                  let origin=LiveBusTiming.Origin(frame.source,frame.listener) else {
                                throw Pilot.Failure.shape
                            }
                            state.epochs.append(origin.epoch)
                            if recordTiming {state.arms.append(LiveBusCLI.Arm(frame))}
                            return !state.count.isMultiple(of:limit)
                        }
                        let row=try read(frame,plan:setup,mode:mode)
                        guard mode != .stepOpen else {throw Pilot.Failure.reference}
                        state.rows.append(row)
                    } catch Pilot.Failure.weak where mode == .stepOpen {
                        state.weakInputs+=1
                    } catch {state.failure=error;return false}
                }
                return !state.count.isMultiple(of:limit)
            }
        }
        var result:Result {lock.withLock {state}}
    }

    static func plan(_ a:FleetBinding,_ b:FleetBinding,mode:Mode,band:Int)throws->LiveBusPlan {
        guard [20,175,300].contains(band),band==20 || !mode.output else {throw LivePhaseIntent.invalid}
        if mode.output {return try LiveBusPlan.clockPilot(a,listener:b)}
        if mode.internalStep {return try LiveBusPlan.stepPilot(a,listener:b,band:band==20 ? nil:UInt32(band))}
        let prepare=mode == .prepare || mode == .stability || mode == .detector
        let s=LiveRefSettings(id:a,input:prepare ? 1:0,rising:!prepare,steps:prepare ? 16:0,
                points:(mode == .stability || mode == .detector) ? 4096:65536,diagnostic:prepare,hold:!prepare,batch:true,quarter:2,
                io:LiveRefIO(bandMHz:band==20 ? nil:UInt32(band)))
        return try LiveBusPlan(s,listener:b)
    }

    /// The displayed time origin includes a TDC interpolation. Raw DMA
    /// index zero does not. Only its signed integral group enters this fit.
    static func read(_ p:LiveBusFrame,plan setup:LiveBusPlan,mode:Mode)throws->Pilot.Reading {
        guard mode.measures || mode == .stepOpen,mode.internalStep==setup.source.io.stepPilot,
              mode.output==setup.source.io.clockPilot else {throw Pilot.Failure.shape}
        let a=p.source,b=p.listener
        guard p.hit,!p.partial,!p.cancelled,p.sequence>0,a.settings==setup.source,b.settings==setup.listener,
              a.points==65536,b.points==65536,a.segment==0,b.segment==0,
              a.header.count==32,b.header.count==32,a.header[16]>>61==2,b.header[16]>>61==2,
              let tx=a.timing,let rx=b.timing,tx.hasFineTime,!rx.hasFineTime,
              tx.referenceTicks<(1<<61),rx.referenceTicks<(1<<61),tx.divisor==1,rx.divisor==1
        else {throw Pilot.Failure.shape}
        let mask=UInt64.max>>3
        let start=a.header[16]&mask,other=b.header[16]&mask
        guard start>0,start<tx.referenceTicks,other>0,other<rx.referenceTicks,
              tx.referenceTicks-start<=630000000,rx.referenceTicks-other<=630000000 else {
            throw Pilot.Failure.shape
        }
        let group=tx.referenceGroup-8*Int(tx.referenceTicks-start)
        let width=tx.maxCode-tx.minCode
        let floorGroup=Int(floor((Double(tx.phase)-Double(tx.clampedCode-tx.minCode)/Double(width))/2))
        guard group==floorGroup,rx.referenceGroup==8*Int(rx.referenceTicks-other)
        else {throw Pilot.Failure.shape}
        let o=Pilot.Origin(senderGroup:group,receiverGroup:0,
            tickDelta:Int64(rx.referenceTicks)-Int64(tx.referenceTicks))
        var lanes=[[Double]]()
        for (frame,input) in [(a,0),(b,1)] {
            for lane in 0...1 {
                let samples=frame.bytes.withUnsafeBytes { bytes -> [Double] in
                    let first=4*input+lane*2
                    return (0..<Pilot.groups).map {j in
                        let w=bytes.loadUnaligned(fromByteOffset:8*j+first,as:Int16.self)
                        return Double(Int16(littleEndian:w)>>6)
                    }
                }
                lanes.append(samples)
            }
        }
        return try Pilot.read(lanes,origin:o,source:mode.externalTone ? .external:.clkOut,pooled:mode.externalTone)
    }

    static func validate(_ tx:FleetDevice,_ rx:FleetDevice,_ mode:Mode)throws {
        guard tx.supportsLivePilot,rx.supportsLivePilot,tx.front==rx.front,
              tx.referenceLocked,rx.referenceLocked,tx.liveRefAvailable,rx.liveRefAvailable,
              tx.state == .ready,rx.state == .ready,let preset=tx.front,
              !mode.output || preset.bandMHz==20,
              !mode.internalStep || (tx.supportsStepPilot && rx.supportsStepPilot),
              tx.outputNotice==nil,rx.outputNotice==nil,tx.adcCheckNotice==nil,rx.adcCheckNotice==nil
        else {throw LivePhaseIntent.invalid}
        if mode == .detector {
            guard tx.supportsClockDetector,rx.supportsClockDetector,[20,175,300].contains(preset.bandMHz) else {throw LivePhaseIntent.invalid}
        }
        if mode == .prepare || mode == .detector {
            guard tx.livePhaseStep==0,rx.livePhaseStep==0 else {throw LivePhaseIntent.invalid}
        } else {
            guard tx.livePhaseRole==1,rx.livePhaseRole==2,
                  tx.livePhaseSessionUS>0,tx.livePhaseSessionUS==rx.livePhaseSessionUS,
                  mode == .home ? (tx.livePhaseStep>0 && rx.livePhaseStep>0) :
                      (tx.livePhaseStep==1 && rx.livePhaseStep==1) else {throw LivePhaseIntent.invalid}
        }
    }

    static func run(_ a:FleetBinding,_ b:FleetBinding,_ mode:Mode,stop:StreamStop,generation:UUID,
                    pause:ClockDetector.Pause?=nil,progress:@escaping @Sendable(Int)->Void={_ in})throws->Report {
        guard pause==nil || mode == .detector else {throw LivePhaseIntent.invalid}
        let ids=[a,b]
        try SD200Plan.checkedHost()
        let gate=try LiveBusReservation(ids)
        defer {withExtendedLifetime(gate) {}}
        let cards=try Chassis.scan().fleetDevices()
        guard let tx=cards.first(where:{$0.id==a}),let rx=cards.first(where:{$0.id==b}),
              let band=tx.front?.bandMHz else {throw LivePhaseIntent.invalid}
        try validate(tx,rx,mode)
        let setup=try plan(a,b,mode:mode,band:band)
        if mode == .detector {
            return try ClockDetector.run(setup,stop:stop,generation:generation,reservation:gate,pause:pause,progress:progress)
        }
        var controls=[[LivePhaseReceipt]](),rows=[Pilot.Evidence](),counts=[Int]()
        var fit:ClockDeskew.Correction?
        var stability=[Stability]()
        func apply(_ action:Phase,_ fs:Int?=nil,_ frame:LiveBusFrame?=nil)throws {
            let response=try LivePhaseRun.apply(a,b,action:action,diagnostic:setup.source.diagnostic,
                correctionFS:fs,expected:frame,generation:generation,reservation:gate)
            guard response.count==2,response[0].sessionUS==response[1].sessionUS,
                  action == .center || response[0].sessionUS==tx.livePhaseSessionUS else {
                throw LivePhaseIntent.invalid
            }
            controls.append(response)
        }
        func collect(after prior:LiveBusFrame.Anchor?=nil)throws->Batch.Result {
            let batch=Batch(setup,mode:mode,after:prior)
            for index in 1...batch.batches {
                if stop.requested {break}
                try LiveBusRun.run(setup,stop:stop,generation:generation,reservation:gate) {batch.receive($0)}
                let frames=batch.result
                if frames.failure != nil || frames.count != index*batch.limit {break}
            }
            let result=batch.result
            counts.append(result.count)
            return result
        }
        if mode == .home {try apply(.home)}
        else if mode == .prepare {
            let frames=try collect()
            guard !stop.requested,frames.count==4,let last=frames.last,last.hit,!last.partial,!last.cancelled else {
                throw LivePhaseIntent.invalid
            }
            try apply(.center)
        } else if mode == .stability {
            // This command starts at an explicitly prepared factory zero.
            // Never dither a stable bus. On an observed one-tick split,
            // try only +100 ps, then independently test 128 new events.
            var initial:Int64?
            var boundary:LiveBusFrame.Anchor?
            for trial in [false,true] {
                progress(trial ? 2:1)
                let frames=try collect(after:boundary)
                do {
                    if stop.requested {throw CancellationError()}
                    if let failure=frames.failure {throw failure}
                    guard frames.count==128,let origin=frames.epochs.first,
                          let last=frames.last,last.hit,!last.partial,!last.cancelled else {throw Pilot.Failure.shape}
                    if let before=boundary {
                        guard before.ordinal+128==last.tx.ordinal,before.peerOrdinal+128==last.rx.ordinal,
                              last.source.reference>before.txTick,last.listener.reference>before.rxTick else {
                            throw Pilot.Failure.shape
                        }
                    }
                    let baseline=initial ?? origin
                    stability.append(try Stability(frames.epochs,trial:trial,initial:baseline))
                    initial=baseline
                    boundary=last.anchor
                } catch {
                    if trial {try apply(.home)}
                    throw error
                }
                if stability.last?.constant==true {break}
                if trial {try apply(.home)}
                else {try apply(.pilot)}
            }
        } else if mode == .stepOpen {
            let frames=try collect()
            if let failure=frames.failure {throw failure}
            guard !stop.requested,frames.count==128,frames.weakInputs==128,frames.rows.isEmpty,
                  frames.last?.hit==true else {throw LivePhaseIntent.invalid}
        } else if mode == .blank {
            let frames=try collect()
            guard !stop.requested,frames.count==1,let f=frames.last,!f.hit,!f.cancelled,!f.partial,
                  f.tx.code==PXIeLivePilotRoute,let observed=f.source.cycle,let listened=f.listener.cycle,
                  listened.publishedUS<=observed.observedUS
            else {throw LivePhaseIntent.invalid}
        } else {
            for (stage,action) in [Phase.pilot,.correct,.check].enumerated() {
                progress(stage+1)
                let frames=try collect()
                // A bad physical operation never causes a retry. Quality
                // rejection after a clean stop returns a displaced pair
                // home, through the same checked absolute command.
                let command:Int
                do {
                    if stop.requested {throw CancellationError()}
                    let group=try frames.evidence()
                    rows.append(group)
                    let next=try ClockDeskew.plan(rows.map(\.measurement))
                    command=next.fs;fit=next.fit
                    if stop.requested {throw CancellationError()}
                } catch {
                    if stage>0 {try apply(.home)}
                    throw error
                }
                try apply(action,action == .correct ? command:nil,frames.last)
            }
        }
        let verified=mode.measures && rows.count==3 && fit != nil &&
            controls.last?.allSatisfy({$0.step==4 && $0.writes==0})==true
        guard mode.measures==verified else {throw LivePhaseIntent.invalid}
        return Report(source:a,listener:b,mode:mode.rawValue,acquisitions:counts,controls:controls,
                      groups:rows,fit:fit,measuredAperture:verified,stability:stability,
                      includesProbesAndAnalogPaths:mode.measures)
    }
    static func cli(_ args:[String],stop:StreamStop)throws->Report {
        guard (8...9).contains(args.count),let mode=Mode(rawValue:args[7]) else {throw LivePhaseIntent.invalid}
        let pause=args.count==9 ? ClockDetector.Pause(argument:args[8]):nil
        guard args.count==8 || (mode == .detector && pause != nil) else {throw LivePhaseIntent.invalid}
        let a=try LiveRefCLI.pin(args),b=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        return try run(a,b,mode,stop:stop,generation:FleetNative.coordinator.generation,pause:pause)
    }
}
#endif
