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
        case home
        var internalStep:Bool {self == .weak || self == .stepOpen}
        var measures:Bool {self == .board || self == .external || self == .weak}
        var externalTone:Bool {self == .external || internalStep}
        var output:Bool {self == .blank || self == .board}
    }
    struct Report:Sendable,Encodable {
        let source,listener:FleetBinding
        let mode:String
        let acquisitions:[Int]
        let controls:[[LivePhaseReceipt]]
        let groups:[Pilot.Evidence]
        let fit:ClockDeskew.Correction?
        let measuredAperture:Bool
        let referencePeriodAmbiguous=true
        let includesProbesAndAnalogPaths=true
        let absoluteDelayVerified=false
        let storedOnDevice=false
        var finalPS:Double? {measuredAperture ? groups.last?.measurement.residualPS:nil}
        var sessionUS:UInt64? {controls.last?.first?.sessionUS}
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
            func evidence()throws->Pilot.Evidence {
                if let failure {throw failure}
                guard rows.count==count else {throw Pilot.Failure.shape}
                return try Pilot.Evidence(rows)
            }
        }
        private let lock=NSLock()
        private let setup:LiveBusPlan
        private let mode:Mode
        private var state=Result()
        // One diagnostic driver call admits at most 64 steps. The second
        // call requires a verified final STOP, contiguous raw REF stamps
        // on both cards, and a fresh RX-first grant under the same locks.
        var limit:Int {mode.internalStep ? 64:mode == .external ? 128:mode == .blank ? 1:4}
        var batches:Int {mode.internalStep ? 2:1}
        init(_ plan:LiveBusPlan,mode:Mode) {setup=plan;self.mode=mode}
        func receive(_ frame:LiveBusFrame)->Bool {
            lock.withLock {
                let previous=state.last
                state.count+=1
                state.last=frame
                guard frame.hit,!frame.cancelled,!frame.partial else {return false}
                if mode.measures || mode.internalStep {
                    do {
                        guard state.count<=limit*batches,1+(state.count-1)%limit==frame.sequence,
                              previous.map({prior in
                                prior.source.ordinal+1==frame.source.ordinal && prior.listener.ordinal+1==frame.listener.ordinal
                              }) != false else {throw Pilot.Failure.shape}
                        if let prior=previous,frame.sequence==1 {
                            try frame.verifyBoundary(after:prior.anchor)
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
        let prepare=mode == .prepare
        let s=LiveRefSettings(id:a,input:prepare ? 1:0,rising:!prepare,steps:prepare ? 16:0,
                points:65536,diagnostic:prepare,hold:!prepare,batch:true,quarter:2,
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
        if mode == .prepare {
            guard tx.livePhaseStep==0,rx.livePhaseStep==0 else {throw LivePhaseIntent.invalid}
        } else {
            guard tx.livePhaseRole==1,rx.livePhaseRole==2,
                  tx.livePhaseSessionUS>0,tx.livePhaseSessionUS==rx.livePhaseSessionUS,
                  mode == .home ? (tx.livePhaseStep>0 && rx.livePhaseStep>0) :
                      (tx.livePhaseStep==1 && rx.livePhaseStep==1) else {throw LivePhaseIntent.invalid}
        }
    }

    static func run(_ a:FleetBinding,_ b:FleetBinding,_ mode:Mode,stop:StreamStop,generation:UUID,
                    progress:@escaping @Sendable(Int)->Void={_ in})throws->Report {
        let ids=[a,b]
        try SD200Plan.checkedHost()
        let gate=try LiveBusReservation(ids)
        defer {withExtendedLifetime(gate) {}}
        let cards=try Chassis.scan().fleetDevices()
        guard let tx=cards.first(where:{$0.id==a}),let rx=cards.first(where:{$0.id==b}),
              let band=tx.front?.bandMHz else {throw LivePhaseIntent.invalid}
        try validate(tx,rx,mode)
        let setup=try plan(a,b,mode:mode,band:band)
        var controls=[[LivePhaseReceipt]](),rows=[Pilot.Evidence](),counts=[Int]()
        var fit:ClockDeskew.Correction?
        func apply(_ action:Phase,_ fs:Int?=nil,_ frame:LiveBusFrame?=nil)throws {
            let response=try LivePhaseRun.apply(a,b,action:action,diagnostic:mode == .prepare || mode.internalStep,
                correctionFS:fs,expected:frame,generation:generation,reservation:gate)
            guard response.count==2,response[0].sessionUS==response[1].sessionUS,
                  action == .center || response[0].sessionUS==tx.livePhaseSessionUS else {
                throw LivePhaseIntent.invalid
            }
            controls.append(response)
        }
        func collect()throws->Batch.Result {
            let batch=Batch(setup,mode:mode)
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
                      groups:rows,fit:fit,measuredAperture:verified)
    }
    static func cli(_ args:[String],stop:StreamStop)throws->Report {
        guard args.count==8,let mode=Mode(rawValue:args[7]) else {throw LivePhaseIntent.invalid}
        let a=try LiveRefCLI.pin(args),b=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        return try run(a,b,mode,stop:stop,generation:FleetNative.coordinator.generation)
    }
}
#endif
