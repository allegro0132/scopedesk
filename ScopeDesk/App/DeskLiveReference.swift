#if PXIE_NATIVE_DESK && os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DeskTriggerModePicker:View {
    let hardware:Bool
    let switchMode:()->Void
    var body:some View {
        Picker(L("Trigger"),selection:Binding(get:{hardware},set:{next in
            if next != hardware {switchMode()}
        })) {
            Text(L("Software trigger")).tag(false)
            Text(L("Hardware trigger")).tag(true)
        }
        .pickerStyle(.segmented).labelsHidden()
        .accessibilityIdentifier("desk.trigger.mode")
    }
}

struct DeskLiveReferenceButton:View {
    @ObservedObject var desk:DeskModel
    var body:some View {
        Button {desk.enterHardwareCanvas()} label:{
            Label(L("Hardware trigger"),systemImage:"waveform.path.ecg")
        }
        .help(L("Live hardware trigger"))
        .accessibilityIdentifier("desk.liveRef")
    }
}

/// One worker for each selected physical service. Switching the visible
/// traces does not transfer setup, evidence or ownership to another slot.
@MainActor final class DeskLiveReceiver:ObservableObject,Identifiable {
    enum Pane:String,CaseIterable {
        case trigger, outputs, clock, calibration, display
        var title:String {
            switch self {
            case .trigger:return L("Trigger")
            case .outputs:return L("Outputs")
            case .clock:return L("Clock")
            case .calibration:return L("Cal")
            case .display:return L("Display")
            }
        }
    }
    @Published var pane:Pane = .trigger
    let id:FleetBinding
    @Published var input=0 {didSet {changeSource()}}
    @Published var io=LiveRefIO()
    @Published var listenerID:FleetBinding? {
        didSet {if oldValue != listenerID {pilotMessage=nil;timeAxis = .local}}
    }
    @Published private(set) var busHistory:LiveBusHistory?
    private var listenerCalibration:LiveRefDC.Checked?
    var busPlan:LiveBusPlan? {
        guard let listenerID else {return nil}
        return try? LiveBusPlan(settings,listener:listenerID)
    }
    func canShare(_ console:DeskFleetConsole)->Bool {
        guard let busPlan else {return listenerID==nil}
        return !outputUncertain && !balanceUnconfirmed && console.availableForBus(busPlan)
    }
    var connector:Int {io.source == .local ? input:Int(io.source.rawValue)+1}
    func selectConnector(_ index:Int) {
        guard !running,(0...5).contains(index),index != connector else {return}
        let previous=io
        io.source = index<2 ? .local:index==2 ? .trig:index==3 ? .pfi0:index==4 ? .pfi1:.pfi0Fine
        if io.digital {
            io.reject = .off
            if io.pin==io.inputPin || (io.coarse && io.event == .reference) {io.event = .off;io.pin=0}
            hysteresis = .automatic
            steps=0
        } else if previous.source != io.source {
            steps=0
        }
        input=index==1 ? 1:0
    }
    func setEvent(_ event:LiveRefIO.Event) {
        guard !running,!(io.coarse && event == .reference) else {return}
        io.event=event
        if event == .off {io.pin=0}
        else if let pin=io.inputPin {io.pin=1-pin}
    }
    @Published var rising=true {didSet {changeSource()}}
    @Published var steps=16 {didSet {checkLevel()}}
    @Published var points=16384
    @Published var quarter=2
    @Published private(set) var deepPoints=DeepBuffer.points
    private var selectedPoints:Int?
    var recordPoints:Int {deepMode ? deepPoints:points}
    func selectPoints(_ count:Int) {
        guard !running else {return}
        if DeepBuffer.sizes.contains(count) {
            guard listenerID==nil else {return}
            deepPoints=count
            deepMode=true
        } else if LiveRefSettings.sizes.contains(count) {
            points=count
            deepMode=false
        } else {return}
        selectedPoints=count
    }
    func configureDepth(buffer:Bool) {
        guard !running else {return}
        if let selectedPoints {selectPoints(selectedPoints)}
        else {deepMode=buffer && listenerID==nil}
    }
    // Keep the user's rolling rate, short depth, edge-pair options and
    // previous Live history independent of the fixed single-shot profile.
    private var externalTrigger:(input:Int,rising:Bool,steps:Int,width:InputHysteresis)?
    @Published var deepMode=false {
        didSet {
            guard oldValue != deepMode else {return}
            // An external Live source has different level units or is
            // digital. Do not transfer its settings to or from a local input.
            if deepMode && io.source != .local {
                externalTrigger=(input,rising,steps,hysteresis)
                hysteresis = .automatic
                steps=16
                input=0
            } else if !deepMode,let saved=externalTrigger {
                externalTrigger=nil
                steps=saved.steps
                input=saved.input
                rising=saved.rising
                hysteresis=saved.width
            }
            presentationEpoch &+= 1
            presentation=nil
            if !running {message=nil}
            scheduleDisplay()
        }
    }
    @Published private(set) var replayingDeep=false
    @Published private(set) var deepCapture:DeepBuffer.Capture?
    @Published private(set) var deepProgress:DeepBuffer.Progress?
    @Published private(set) var deepFirst=0
    private var deepFrame:LiveRefFrame?
    private var deepSelection:Task<Void,Never>?
    // The canonical arm token and the detail viewport are independent.
    // Neither changes the number of points stored on the card.
    var deepRequest:LiveRefSettings {
        var arm=localProfile(points:16384)
        arm.residentPoints=deepPoints
        return arm
    }
    @Published private(set) var deepHits=0
    @Published private(set) var deepHz=0.0
    var browsingDeep:Bool { !running || (!single && deepProgress != nil && !stopping) }
    var deepViewport:LiveRefSettings {localProfile(points:DeepBuffer.detail)}
    private func localProfile(points:Int)->LiveRefSettings {
        LiveRefSettings(id:id,input:input,rising:rising,steps:steps,points:points,
            hold:true,batch:true,correction:corrected && io.bandMHz==nil ? correction:nil,
            quarter:2,hysteresis:hysteresis)
    }
    func selectDeep(_ first:Int) {
        guard let record=deepCapture,browsingDeep else {return}
        let start=max(0,min(record.points-DeepBuffer.detail,first))/2*2
        deepSelection?.cancel()
        deepSelection=Task {
            do {
                let frame=try await Task.detached(priority:.userInitiated) {try record.frame(first:start)}.value
                try Task.checkCancellation()
                guard deepCapture?.identity==record.identity else {return}
                deepFrame=frame
                deepFirst=start
                scheduleDisplay()
            } catch is CancellationError {} catch {message=error.scopeDescription}
        }
    }
    func startDeep(_ console:DeskFleetConsole,once:Bool=true) {
        let request=deepRequest
        guard !running,request.isDeepArm,!console.reserved.contains(id),listenerID==nil,
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.deepBuffer && ($0.selectableDepth || deepPoints==DeepBuffer.points)}) else {return}
        launchDeep(request,console:console,directory:nil,once:once)
    }
    func openDeep(_ directory:URL) {
        guard deepMode,!running else {return}
        launchDeep(deepRequest,console:nil,directory:directory)
    }
    private func launchDeep(_ request:LiveRefSettings,console:DeskFleetConsole?,directory:URL?,once:Bool=true) {
        let cancel=StreamStop(),generation=FleetNative.coordinator.generation
        deepSelection?.cancel()
        stop=cancel
        single=once
        deepHits=0
        deepHz=0
        stopping=false
        message=nil
        deepProgress = directory==nil ? .armed:.checking(0)
        Task {
            do {
                try await console?.ownReference(id,stop:cancel,label:L("Onboard memory"))
                let began=ProcessInfo.processInfo.systemUptime
                repeat {
                    let (stream,relay)=AsyncStream<DeepBuffer.Progress>.makeStream(bufferingPolicy:.bufferingNewest(1))
                    let worker=Task.detached(priority:.userInitiated) { () throws -> (DeepBuffer.Capture,LiveRefFrame)? in
                        defer {relay.finish()}
                        let record:DeepBuffer.Capture?
                        if let directory {
                            record=try DeepBuffer.reopen(directory,port:request.id.port,
                                cancelled:{cancel.requested}) {relay.yield($0)}
                        } else {
                            record=try LiveRefRun.deep(request,stop:cancel,generation:generation) {relay.yield($0)}
                        }
                        guard let record else {return nil}
                        return (record,try record.frame(first:record.triggerStart))
                    }
                    for await step in stream {deepProgress=step}
                    if let (capture,frame)=try await worker.value {
                        deepSelection?.cancel()
                        replayingDeep=directory != nil
                        deepCapture=capture
                        deepFirst=capture.triggerStart
                        deepFrame=frame
                        presentationEpoch &+= 1
                        presentation=nil
                        scheduleDisplay()
                        deepHits+=1
                        deepHz=Double(deepHits)/max(0.000001,ProcessInfo.processInfo.systemUptime-began)
                    } else if once && !cancel.requested {
                        message=L("No trigger in 4 s. Check the source, edge and level.")
                    }
                } while !once && !cancel.requested && !stopping
            } catch is CancellationError {
                message=directory==nil ? L("Capture stopped."):nil
            } catch {message=error.scopeDescription}
            await console?.endReference(id,stop:cancel)
            deepProgress=nil
            stopping=false
            stop=nil
        }
    }
    @Published var dual=false
    @Published var pairHoldoff:InputHoldoff = .off
    @Published private(set) var hysteresis:InputHysteresis = .automatic
    @Published private(set) var widthNotice:String?
    @Published var zoom=1
    @Published var timeAxis:LiveBusTiming.Axis = .local
    var timingShift:Double? {presentation?.timing?.offset(timeAxis)}
    @Published var span=1000
    @Published var history=LiveRefHistory() {didSet {scheduleDisplay()}}
    @Published var position:Int? {didSet {scheduleDisplay()}}
    @Published var compensateADC=true {didSet {scheduleDisplay()}}
    @Published var usePrevious=false {
        didSet {
            guard oldValue != usePrevious else {return}
            presentationEpoch &+= 1
            presentation=nil
            scheduleDisplay()
        }
    }
    @Published private(set) var presentation:LiveRefPresentation?
    var preview:LiveRefDisplay? {presentation?.source}
    private var preparing=false
    private var presentationEpoch:UInt64=0
    @Published private(set) var stop:StreamStop?
    @Published private(set) var stopping=false
    @Published private(set) var single=false
    @Published private(set) var correction:LiveRefCorrection?
    @Published private(set) var calibrationStep:Int?
    private var calibrationCount=0
    @Published private(set) var boardStep:Int?
    @Published var clockSource:ClockCheck.Source = .pxi10
    @Published var clockHz="2500000000"
    @Published private(set) var checkingClock=false
    @Published private(set) var clockReport:ClockCheck?
    @Published private(set) var runningClock:ClockCheck.Request?
    var clockedSettings:LiveRefSettings? {
        guard listenerID==nil,let c=clockReport,c.request==clockRequest,c.canArm else {return nil}
        var s=settings
        s.batch=false
        s.io.clockInput=c.request
        s.correction=nil
        return s.choice != nil ? s:nil
    }
    var clockRequest:ClockCheck.Request? {
        if clockSource != .sample {return ClockCheck.Request(clockSource,10_000_000)}
        guard let hz=Int(clockHz),String(hz)==clockHz else {return nil}
        return ClockCheck.Request(.sample,hz)
    }
    @Published private(set) var calibrationReport:NativeBoardCalibration.Report?
    @Published private(set) var temperatureReport:BoardTemperature?
    @Published private(set) var checkingTemperature=false
    @Published private(set) var balanceReport:ADCBalance?
    @Published private(set) var balanceStep:Int?
    @Published private(set) var balanceUnconfirmed=false
    @Published var outputSource:PanelOutput.Source = .square
    @Published private(set) var testingOutput:PanelOutput.Source?
    @Published private(set) var outputReport:PanelOutput?
    @Published private(set) var outputUncertain=false
    var outputConflict:Bool {outputSource == .square && io.inputPin==1}
    var adc:LiveRefDC.Checked? {calibrationReport?.adc}
    @Published var useCorrection=true {didSet {preferences[source]=useCorrection}}
    private var preferences=[LiveRefComparator:Bool]()
    @Published var message:String?
    var running:Bool {stop != nil}
    // Independent of Stop. Finish the current record before changing the comparator.
    private var rearm:StreamStop?
    var canAdjustAxes:Bool { !running || (rearm != nil && !stopping && stop?.requested == false) }
    func adjustAxes(steps nextSteps:Int?=nil,quarter nextQuarter:Int?=nil) {
        guard canAdjustAxes else {return}
        if let nextSteps,levelRange.contains(nextSteps),nextSteps != steps {
            steps=nextSteps
        } else if let nextQuarter,!deepMode,(1...3).contains(nextQuarter),nextQuarter != quarter {
            quarter=nextQuarter
        } else {return}
        rearm?.request()
    }
    var source:LiveRefComparator {LiveRefComparator(input:input,rising:rising)}
    private func changeSource() {
        let selected=source
        correction=LiveRefAlignmentCache.load(id,source:selected,bandMHz:io.bandMHz,steps:steps)
        useCorrection=abs(steps)<=16 && (preferences[selected] ?? true)
        widthNotice=nil
        // Preserve the chosen voltage across changes of polarity.
        if !levelRange.contains(steps) {
            hysteresis = .automatic
            widthNotice=L("Reset would exceed the input range. Restored Auto and kept the level.")
        }
    }
    func selectWidth(_ value:InputHysteresis) {
        guard !running else {return}
        let range=LiveRefSettings.stepRange(rising:rising,hysteresis:value)
        guard range.contains(steps) else {
            widthNotice=L("For {0}% choose a level between {1} and {2} mV.",
                          value.percent,range.lowerBound*5/2,range.upperBound*5/2)
            return
        }
        widthNotice=nil
        hysteresis=value
    }
    private func checkLevel() {
        widthNotice=nil
        if correction?.exactStep != nil || LiveRefAlignment.canCheck(steps,source,io.bandMHz) {
            correction=LiveRefAlignmentCache.load(id,source:source,bandMHz:io.bandMHz,steps:steps)
        }
        // A wide-range level carried over from another comparator must
        // not silently switch to a different scale while moving the knob.
        if abs(steps)>16 && useCorrection {useCorrection=false}
    }
    var corrected:Bool {io.analogCorrection && useCorrection && correction?.source==source && correction?.bandMHz==io.bandMHz && correction?.covers(steps)==true}
    var levelRange:ClosedRange<Int> {
        corrected ? -16...16 : LiveRefSettings.stepRange(rising:rising,hysteresis:hysteresis)
    }
    var settings:LiveRefSettings {
        LiveRefSettings(id:id,input:input,rising:rising,steps:steps,points:points,hold:true,batch:true,
                        correction:corrected ? correction:nil,quarter:quarter,hysteresis:hysteresis,dual:dual,
                        holdoff:dual ? pairHoldoff:.off,io:io)
    }
    var showing:LiveRefFrame? {
        if deepMode {return deepFrame}
        if let position,let f=history.frames.first(where:{$0.id==position}) {return f}
        return history.frames.last
    }
    private func matches(_ frame:LiveRefFrame)->Bool {
        guard let current=preview else {return false}
        if !deepMode,let busHistory {
            guard let target=busHistory.other(frame),let peer=presentation?.listener,
                  peer.frame.id==target.id,peer.frame.reference==target.reference,
                  peer.frame.settings==target.settings,peer.enabled==compensateADC else {return false}
        } else if presentation?.listener != nil {return false}
        return current.enabled==compensateADC && current.frame.id==frame.id &&
               current.frame.reference==frame.reference && current.frame.settings==frame.settings &&
               current.frame.deepZero==frame.deepZero
    }
    var canExport:Bool {!running && showing.map(matches)==true}
    // Never delay ACK/rearm on a fit or a redraw. At most one fit is in
    // progress, and the next item always comes from the current selection.
    private func scheduleDisplay() {
        guard let frame=showing else {
            presentationEpoch &+= 1
            if presentation != nil {presentation=nil}
            return
        }
        guard !matches(frame),!preparing else {return}
        preparing=true
        let enabled=compensateADC,epoch=presentationEpoch,checked=deepMode ? nil:adc
        let train=enabled && usePrevious && !deepMode
        let prior=train ? history.training(for:frame):[]
        let pair=deepMode ? nil:busHistory,peerCal=listenerCalibration
        Task {
            let work=Task.detached(priority:.userInitiated) {
                try LiveRefPresentation(frame,enabled:enabled,calibration:checked,prior:prior,
                                        pair:pair,peerCal:peerCal,train:train)
            }
            do {
                let ready=try await work.value
                if epoch==presentationEpoch,enabled==compensateADC,
                   let target=showing,target.settings.id==frame.settings.id,
                   (target.id==frame.id && target.reference==frame.reference && target.deepZero==frame.deepZero) ||
                   (running && !deepMode && position==nil && target.ordinal>=frame.ordinal) {
                    presentation=ready
                }
            } catch {
                if epoch==presentationEpoch {message=error.scopeDescription}
                preparing=false
                if epoch != presentationEpoch || enabled != compensateADC || frame.id != showing?.id {scheduleDisplay()}
                return
            }
            preparing=false
            scheduleDisplay()
        }
    }
    @Published private(set) var pilotReport:LivePilot.Report?
    @Published private(set) var pilotMode:LivePilot.Mode?
    @Published private(set) var pilotStage=0
    @Published private(set) var pendingNormal=false
    @Published private(set) var restoringPhase=false
    @Published private(set) var pilotMessage:String?
    func measuredPhase(_ console:DeskFleetConsole)->Double? {
        guard let report=pilotReport,report.measuredAperture,report.source==id,
              report.listener==listenerID,let session=report.sessionUS,
              let a=console.rows.first(where:{$0.id==id}),
              let b=console.rows.first(where:{$0.id==report.listener}),
              a.livePhaseStep==4,b.livePhaseStep==4,a.livePhaseRole==1,b.livePhaseRole==2,
              a.livePhaseSessionUS==session,b.livePhaseSessionUS==session else {return nil}
        return report.finalPS
    }
    func pilotPlan(_ console:DeskFleetConsole,_ mode:LivePilot.Mode)->LiveBusPlan? {
        guard !running,let peer=listenerID,
              let a=console.rows.first(where:{$0.id==id}),
              let b=console.rows.first(where:{$0.id==peer}),
              !outputUncertain,!balanceUnconfirmed,!io.drives,let band=a.front?.bandMHz,
              let plan=try? LivePilot.plan(id,peer,mode:mode,band:band),console.availableForBus(plan) else {return nil}
        do {try LivePilot.validate(a,b,mode);return plan} catch {return nil}
    }
    /// Snapshot the user's ordinary trigger separately from the internal
    /// diagnostic plan. Both paths are checked against the same devices.
    func normalAfterAlignment(_ console:DeskFleetConsole)->LiveBusPlan? {
        guard let plan=busPlan,let check=pilotPlan(console,.detector),
              !plan.source.diagnostic,plan.source.hold,!plan.source.io.drives,
              plan.devices==check.devices,plan.source.io.frontPreset==check.source.io.frontPreset,
              console.availableForBus(plan) else {return nil}
        return plan
    }
    func pilot(_ console:DeskFleetConsole,_ mode:LivePilot.Mode,expected:FleetBinding,
               thenNormal requested:LiveBusPlan?=nil,pause:ClockDetector.Pause?=nil) {
        guard mode == .detector || pause==nil else {message=SD200Plan.changed.scopeDescription;return}
        if let requested {
            guard mode == .detector,requested==normalAfterAlignment(console),expected==requested.listener.id
            else {message=SD200Plan.changed.scopeDescription;return}
        }
        guard let plan=pilotPlan(console,mode),plan.listener.id==expected else {return}
        let module=id,cancel=StreamStop(),generation=FleetNative.coordinator.generation
        stop=cancel;pilotMode=mode;pilotStage=0;pendingNormal=requested != nil
        message=nil;pilotMessage=nil;clockReport=nil
        Task {
            var accepted:UInt64?
            do {
                try await console.ownReference(module,stop:cancel,label:L("Shared clock calibration"),bus:plan)
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) { [self] in
                        try LivePilot.run(module,expected,mode,stop:cancel,generation:generation,pause:pause) {stage in
                            Task { @MainActor in
                                if self.stop === cancel {self.pilotStage=stage}
                            }
                        }
                    }
                    let result=try await worker.value
                    pilotReport=result
                    switch mode {
                    case .prepare:pilotMessage=L("Both modules are at factory zero. No output is active.")
                    case .home:pilotMessage=L("Both phase settings returned to factory zero.")
                    case .detector:
                        if result.detector?.held==true {
                            if result.detector?.reference != nil {accepted=result.sessionUS}
                            pilotMessage=L("Internal clocks aligned · 128 consecutive shared triggers verified.")
                        } else if result.stability.last?.constant==false {
                            pilotMessage=L("The shared trigger moved between ticks. Both clocks returned to factory zero.")
                        } else {
                            pilotMessage=L("Internal timing check rejected. Both clocks returned to factory zero.")
                        }
                    case .stability:
                        guard let first=result.stability.first,let last=result.stability.last else {
                            throw LivePhaseIntent.invalid
                        }
                        if first.constant {pilotMessage=L("No tick changes in 128 events. Factory zero retained.")}
                        else if last.constant {
                            pilotMessage=L("Tick changes in 128 events · {0} → 0. Receiver held at +100 ps.",first.changes)
                        } else {
                            pilotMessage=L("Tick changes in 128 events · {0} → {1}. Both clocks returned to zero.",first.changes,last.changes)
                        }
                    case .stepOpen:pilotMessage=L("No common reference met the detection threshold.")
                    case .board,.external,.weak:pilotMessage=L("Verified with fresh pairs. Keep the same probes and input paths.")
                    case .blank:pilotMessage=L("Open-input check complete. CLK OUT is off.")
                    }
                }
            } catch is CancellationError {
                pilotMessage=L("Calibration stopped. Check the phase state before continuing.")
            } catch is SharedClockPilot.Failure {
                pilotMessage=L("No stable common signal. Check the two 10× probes and the reference.")
            } catch is ClockDeskew.Reject {
                pilotMessage=L("Phase response or residual outside tolerance. No phase result accepted.")
            } catch is InterleaveDSP.Failure {
                pilotMessage=L("The four groups did not agree. No phase result accepted.")
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            if mode.output && !console.rows.contains(where:{$0.id==module && $0.outputNotice==nil &&
                                                            $0.state == .ready && $0.liveRefAvailable}) {
                outputUncertain=true
            }
            pendingNormal=false;pilotMode=nil;stopping=false;stop=nil
            guard let requested,let session=accepted,!cancel.requested,!Task.isCancelled else {return}
            // Only this explicit startup or panel request may continue into Normal.
            // Closing the window, a missed validation or another binding
            // invalidates that one request even during the final rescan.
            guard session>0,pilotReport?.sessionUS==session,busPlan==requested,canShare(console),
                  requested.devices.enumerated().allSatisfy({ i,member in
                      console.rows.contains(where:{$0.id==member && $0.livePhaseStep==4 &&
                          $0.livePhaseRole==i+1 && UInt64(exactly:$0.livePhaseSessionUS)==session})
                  }) else {message=SD200Plan.changed.scopeDescription;return}
            timeAxis = .backplane
            start(console,once:false,requiredPhase:session)
            if !running {message=SD200Plan.changed.scopeDescription}
        }
    }
    func restoreLocalPhase(_ console:DeskFleetConsole) {
        guard !running,!console.reserved.contains(id),console.rows.contains(where:{
            $0.id==id && $0.supportsLivePilot && $0.liveRefAvailable && $0.livePhaseStep>0
        }) else {return}
        let module=id,cancel=StreamStop(),generation=FleetNative.coordinator.generation
        stop=cancel;restoringPhase=true;pilotMessage=nil;message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel,label:L("Return to factory phase"))
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) {
                        try LivePhaseRun.restoreOne(module,generation:generation)
                    }
                    _=try await worker.value
                    pilotReport=nil
                    pilotMessage=L("This module returned to factory zero.")
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            restoringPhase=false;stopping=false;stop=nil
        }
    }
    var status:String {
        if restoringPhase {return L("Return to factory phase")}
        if stopping {return L("Stopping…")}
        if let mode=pilotMode {
            if mode == .detector {
                if (-900 ..< 0).contains(pilotStage) {return L("Phase hold · 64 of 128 triggers · {0} s left",-pilotStage)}
                if pilotStage==6 {return L("Rechecking both clocks after 128 triggers…")}
                if pilotStage==5 {return L("Verifying 128 shared triggers…")}
                if pilotStage==4 {return L("Checking the fine adjustment…")}
                return L("Internal timing · {0} / 3",max(1,pilotStage))
            }
            if mode == .stability {
                return pilotStage<2 ? L("Verifying the backplane · factory zero"):L("Verifying the backplane · +100 ps")
            }
            return mode.measures ? L("Measuring phase · {0} / 3",max(1,pilotStage)):L("Shared clock calibration")
        }
        if checkingClock {return L("Checking clock and restoring PXI_Clk10…")}
        if checkingTemperature {return L("Reading local sensor…")}
        if let step=balanceStep {
            return step<0 ? L("Checking internal sine · 50 Ω") :
                L("Identifying ADC cores · {0} / {1}",step,Int(PXIeADCMapSteps))
        }
        if let test=testingOutput {return L("Testing {0} · up to 4 s",test.label)}
        if runningClock != nil {return L("CLK IN · single acquisition")}
        if let n=boardStep {return L("Self-calibration · {0} / {1}",n,NativeBoardCalibration.count(io.bandMHz))}
        if let n=calibrationStep {return L("Checking {0} · {1} / {2}",source.label,n,calibrationCount)}
        if running {
            if history.latest?.hit==true {return L("Triggered")}
            if dual {return single ? L("Single · waiting for two edges"):L("Normal · waiting for two edges")}
            return single ? L("Single · waiting for edge"):L("Normal · waiting for edge")
        }
        if message != nil {return L("Stopped")}
        if history.attempts>0 {return history.hits>0 ? L("Hold"):L("Stopped")}
        return L("Ready")
    }
    init(_ id:FleetBinding) {
        self.id=id
        calibrationReport=NativeBoardCalibration.latest(id)
        correction=LiveRefAlignmentCache.load(id,source:source)
    }
    func reflectFront(_ row:FleetDevice) {
        guard row.id==id,!running,let preset=row.front,!preset.split,
              preset.rangeMV==1000,io.bandwidth != preset.bandMHz else {return}
        io.bandMHz=preset.bandMHz==20 ? nil:UInt32(preset.bandMHz)
        // Read back the prepared path. No relay change or persistent output request.
        io.event = .off
        io.pin=0
        io.clockOut=false
        clockReport=nil
        calibrationReport=NativeBoardCalibration.latest(id,bandMHz:io.bandMHz)
        changeSource()
        temperatureReport=nil
        balanceReport=nil
    }
    func checkClock(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!console.reserved.contains(id),let q=clockRequest,
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsClockCheck})
        else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        clockReport=nil
        checkingClock=true
        stop=cancel
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) {
                        try LiveRefRun.checkClock(module,q,generation:generation)
                    }
                    clockReport=try await worker.value
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            checkingClock=false
            stopping=false
            stop=nil
        }
    }
    func testOutput(_ console:DeskFleetConsole,_ selected:PanelOutput.Source) {
        guard !running,!io.drives,!outputConflict,selected==outputSource,!console.reserved.contains(id),
              let row=console.rows.first(where:{$0.id==id && $0.liveRefAvailable}),
              row.supportsPanelOutput || (row.passiveSquare && selected == .square)
        else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        outputReport=nil
        clockReport=nil
        testingOutput=selected
        stop=cancel
        message=nil
        Task {
            var submitted=false
            do {
                try await console.ownReference(module,stop:cancel,label:L("Testing {0} · up to 4 s",selected.label))
                if !cancel.requested {
                    submitted=true
                    if row.passiveSquare {
                        try await Task.detached(priority:.userInitiated) {
                            try LiveRefRun.testSquare(module,stop:cancel,generation:generation)
                        }.value
                        message=L("Test finished · output off")
                    } else {
                        outputReport=try await Task.detached(priority:.userInitiated) {
                            try LiveRefRun.output(module,selected,stop:cancel,generation:generation,panel:true)
                        }.value
                    }
                    outputUncertain=false
                }
            } catch {
                if submitted {outputUncertain=true}
                message=error.scopeDescription
            }
            await console.endReference(module,stop:cancel)
            testingOutput=nil
            stopping=false
            stop=nil
        }
    }
    func readTemperature(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsTemperature})
        else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        temperatureReport=nil
        checkingTemperature=true
        stop=cancel
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) {
                        try LiveRefRun.temperature(module,generation:generation)
                    }
                    temperatureReport=try await worker.value
                    calibrationReport=NativeBoardCalibration.latest(module)
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            checkingTemperature=false
            stopping=false
            stop=nil
        }
    }
    func checkBalance(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!outputUncertain,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsADCBalance}) else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        stop=cancel
        balanceStep = -1
        balanceReport=nil
        clockReport=nil
        message=nil
        Task {
            var submitted=false
            do {
                try await console.ownReference(module,stop:cancel,label:L("Internal ADC check · do not connect inputs"))
                if !cancel.requested {
                    submitted=true
                    let worker=Task.detached(priority:.userInitiated) { [self] in
                        try LiveRefRun.adcBalance(module,stop:cancel,generation:generation) { count in
                            Task { @MainActor in
                                if self.stop === cancel,let n=self.balanceStep {self.balanceStep=max(n,count)}
                            }
                        }
                    }
                    let report=try await worker.value
                    balanceUnconfirmed=false
                    if !cancel.requested,report?.id==module {balanceReport=report}
                }
            } catch {
                if submitted {balanceUnconfirmed=true}
                message=error.scopeDescription
            }
            await console.endReference(module,stop:cancel)
            balanceStep=nil
            stopping=false
            stop=nil
        }
    }
    func selfCalibrate(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsInternalCal})
        else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        let band=io.bandMHz
        stop=cancel
        boardStep=0
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                let worker=Task.detached(priority:.userInitiated) { [self] in
                    try LiveRefRun.selfCalibrate(module,full:true,stop:cancel,generation:generation,bandMHz:band) { count in
                        Task { @MainActor in
                            if self.stop === cancel,let n=self.boardStep {self.boardStep=max(n,count)}
                        }
                    }
                }
                let report=try await worker.value
                calibrationReport=report
                temperatureReport=nil
                changeSource()
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            boardStep=nil
            stopping=false
            stop=nil
        }
    }
    func calibrate(_ console:DeskFleetConsole,exactStep:Int?=nil) {
        if let exactStep {
            guard steps==exactStep,LiveRefAlignment.canCheck(exactStep,source,io.bandMHz) else {return}
        }
        guard !running,source.valid,io.analogCorrection,!io.drives,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable}) else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation,selected=source
        let band=io.bandMHz
        stop=cancel
        calibrationCount=exactStep==nil ? LiveRefAlignment.count(selected,band):LiveRefAlignment.exactCount
        calibrationStep=0
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                let worker=Task.detached(priority:.userInitiated) { [self] in
                    let entry=try LiveRefRun.calibrate(module,source:selected,stop:cancel,generation:generation,
                                                       bandMHz:band,exactStep:exactStep) { _ in
                        Task { @MainActor in
                            if self.stop === cancel,let n=self.calibrationStep {self.calibrationStep=n+1}
                        }
                    }
                    return try entry.checked(for:module,boot:LiveRefAlignmentCache.boot,hash:entry.tableSHA256,bandMHz:band)
                }
                let accepted=try await worker.value
                if selected==source && io.bandMHz==band && (exactStep==nil || steps==exactStep) {
                    correction=accepted
                    useCorrection=abs(steps)<=16
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            calibrationStep=nil
            stopping=false
            stop=nil
        }
    }
    func publish(_ update:LiveBusHistory) {
        guard update.plan.source.id==id,update.plan.listener.id==listenerID else {return}
        busHistory=update
        history=update.source
    }
    func halt() {
        guard let stop else {return}
        stopping=true
        stop.request()
    }
    func start(_ console:DeskFleetConsole,once:Bool,oneEdge:Bool=false,clock:ClockCheck.Request?=nil,requiredPhase:UInt64?=nil) {
        if let requiredPhase {
            guard !once,clock==nil,listenerID != nil,requiredPhase==pilotReport?.sessionUS,
                  pilotReport?.detector?.held==true else {return}
        }
        guard listenerID==nil || (clock==nil && canShare(console)) else {return}
        let bus=busPlan
        let request:LiveRefSettings
        if let clock {
            guard once,let s=clockedSettings,s.io.clockInput==clock,
                  console.rows.contains(where:{$0.id==id && $0.supportsLiveClock}) else {return}
            request=s
        } else if oneEdge {
            guard once,listenerID==nil else {return}
            var profile=settings
            profile.dual=false
            profile.holdoff = .off
            request=profile
        } else {request=settings}
        guard !running,request.choice != nil,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.front==request.io.frontPreset}) else {return}
        let cancel=StreamStop()
        let generation=FleetNative.coordinator.generation
        calibrationReport=NativeBoardCalibration.latest(id,bandMHz:request.io.bandMHz)
        stop=cancel
        single=once
        if request.io.drives {outputReport=nil}
        runningClock=clock
        if clock != nil {clockReport=nil}
        stopping=false
        position=nil
        message=nil
        Task {
            var submitted=false
            do {
                try await console.ownReference(id,stop:cancel,bus:bus)
                submitted=true
                busHistory=bus.map(LiveBusHistory.init)
                history=LiveRefHistory()
                if let bus {
                    listenerCalibration=NativeBoardCalibration.latest(bus.listener.id,bandMHz:bus.listener.io.bandMHz)?.adc
                    let phase=pilotReport
                    let (stream,relay)=AsyncStream<LiveBusHistory>.makeStream(bufferingPolicy:.bufferingNewest(1))
                    let worker=Task.detached(priority:.userInitiated) {
                        defer {relay.finish()}
                        let lock=try LiveBusReservation(bus.devices)
                        let calibration=try phase?.calibration(bus,lock)
                        let clock=try phase?.clockReference(bus,lock)
                        if requiredPhase != nil && clock==nil {throw SD200Plan.changed}
                        let collector=LiveBusCollector(bus,relay:relay,once:once,calibration:calibration,clock:clock)
                        try LiveBusRun.run(bus,stop:cancel,generation:generation,reservation:lock) {try collector.receive($0)}
                    }
                    for await update in stream {publish(update)}
                    try await worker.value
                } else {
                    listenerCalibration=nil
                    var current=request
                    while !cancel.requested {
                        let arm=current
                        let change=StreamStop()
                        if !once && clock==nil && !arm.io.drives {rearm=change}
                        let (stream,relay)=AsyncStream<LiveRefHistory>.makeStream(bufferingPolicy:.bufferingNewest(1))
                        let worker=Task.detached(priority:.userInitiated) {
                            defer {relay.finish()}
                            var fresh=LiveRefHistory()
                            let began=ProcessInfo.processInfo.systemUptime
                            try LiveRefRun.run(arm,stop:cancel,generation:generation) {frame in
                                try fresh.append(frame,seconds:ProcessInfo.processInfo.systemUptime-began)
                                relay.yield(fresh)
                                return !change.requested && clock==nil && (!once || !frame.hit)
                            }
                        }
                        for await update in stream {history=update}
                        try await worker.value
                        guard change.requested,!cancel.requested,!stopping else {break}
                        current=settings
                        guard current.io==request.io,current.input==request.input,
                              current.choice != nil else {throw LiveRefFrame.invalid}
                        // A history only accepts records with identical settings and ordinals.
                        position=nil
                        history=LiveRefHistory()
                    }
                }
                if request.io.drives && history.attempts>0 {outputUncertain=false}
            } catch {
                if submitted && request.io.drives {outputUncertain=true}
                message=error.scopeDescription
            }
            rearm=nil
            await console.endReference(id,stop:cancel)
            runningClock=nil
            stopping=false
            stop=nil
        }
    }
    func save() {
        guard canExport,let presentation else {return}
        let frame=presentation.source.frame
        let names=[id.label,presentation.listener?.frame.settings.id.label].compactMap{$0}.joined(separator:"-")
        let panel=NSSavePanel()
        panel.nameFieldStringValue="Live-\(names)-\(frame.label).csv"
        panel.allowedContentTypes=[.commaSeparatedText]
        guard panel.runModal() == .OK,let url=panel.url else {return}
        do {
            try presentation.csv().write(to:url,atomically:true,encoding:.utf8)
        } catch {message=error.scopeDescription}
    }
}

/// Keep matched records in RAM, independently of the redraw rate. The
/// exchange can release the final ACK from either of its two threads.
private final class LiveBusCollector:@unchecked Sendable {
    private let lock=NSLock()
    private let began=ProcessInfo.processInfo.systemUptime
    private let relay:AsyncStream<LiveBusHistory>.Continuation
    private let once:Bool
    private var history:LiveBusHistory
    init(_ plan:LiveBusPlan,relay:AsyncStream<LiveBusHistory>.Continuation,once:Bool,calibration:LiveBusTiming.Calibration?=nil,
         clock:LiveBusTiming.ClockReference?=nil) {
        history=LiveBusHistory(plan,calibration:calibration,clock:clock);self.relay=relay;self.once=once
    }
    func receive(_ frame:LiveBusFrame)throws->Bool {
        try lock.withLock {
            try history.append(frame,seconds:ProcessInfo.processInfo.systemUptime-began)
            if case .terminated=relay.yield(history) {return false}
            return !once || !frame.hit
        }
    }
}

/// A new process can explicitly request Normal for a pinned, ready pair.
/// Consume the request before awaiting discovery. Restoring/reopening a
/// window or reconnecting a device must never start a new acquisition.
@MainActor enum DeskBusStartup {
    struct Request {
        let plan:LiveBusPlan
        let align:Bool
    }
    private static var pending:Request?
    static func prepare(_ args:[String])throws {
        guard pending==nil,(12...13).contains(args.count),args.first=="desk-live-bus" else {throw LiveRefFrame.invalid}
        try SD200Plan.checkedHost()
        let lead=try LiveRefCLI.pin(args)
        let peer=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        pending=try request(args,lead,peer)
    }
    static func request(_ args:[String],_ a:FleetBinding,_ b:FleetBinding)throws->Request {
        let plan=try plan(args,a,b)
        return Request(plan:plan,align:args[11]=="align-disconnected-normal")
    }
    static func take()->Request? {
        defer {pending=nil}
        return pending
    }
    static func plan(_ args:[String],_ a:FleetBinding,_ b:FleetBinding)throws->LiveBusPlan {
        func pinned(_ id:FleetBinding,_ i:Int)->Bool {
            Int(args[i])==id.port && args[i+1].hasPrefix("0x") &&
            UInt64(args[i+1].dropFirst(2),radix:16)==id.registryID && UInt64(args[i+2])==id.serviceID
        }
        guard (12...13).contains(args.count),args.first=="desk-live-bus",
              args.count==12 || ["band175","band300"].contains(args[12]),
              ["normal","align-disconnected-normal"].contains(args[11]),
              pinned(a,1),pinned(b,4),["0","1"].contains(args[7]) else {throw LiveRefFrame.invalid}
        var cmd=["live-bus"]+Array(args[1...10])+["1","pre50"]
        if args.count==13 {cmd.append(args[12])}
        let (bus,_)=try LiveBusCLI.parse(cmd,lead:a,peer:b)
        return bus
    }
    static func apply(_ plan:LiveBusPlan,to receiver:DeskLiveReceiver,console:DeskFleetConsole)throws {
        let s=plan.source
        guard console.availableForBus(plan),receiver.id==s.id,!receiver.running,
              receiver.history.attempts==0,!receiver.outputUncertain,!receiver.balanceUnconfirmed,
              !s.diagnostic,!s.io.drives,s.io.source == .local,s.hold,s.batch,
              s.io.clockInput==nil,s.io.bandMHz==receiver.io.bandMHz,s.quarter==2,!s.dual else {throw SD200Plan.changed}
        receiver.selectConnector(s.input)
        receiver.rising=s.rising
        receiver.steps=s.steps
        receiver.points=s.points
        receiver.listenerID=plan.listener.id
        guard receiver.busPlan==plan,receiver.canShare(console) else {throw SD200Plan.changed}
    }
}

struct DeskLiveReference:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    @State private var receivers=[FleetBinding:DeskLiveReceiver]()
    @State private var selected:FleetBinding?
    @State private var exiting=false
    var language:DeskLanguage?=nil

    private var available:[FleetBinding] {
        let connected=console.rows.map(\.id)
        let held=receivers.values.filter {$0.running || $0.outputUncertain || $0.balanceUnconfirmed || !$0.history.frames.isEmpty}.map(\.id)
        return Set(connected+held).sorted {($0.port,$0.serviceID)<($1.port,$1.serviceID)}
    }
    private func reconcile() {
        let ids=available
        for id in ids where receivers[id]==nil {
            if let saved=desk.triggerReceivers[id] {receivers[id]=saved;continue}
            let rx=DeskLiveReceiver(id)
            if desk.finiteCanvas {
                let edge=id.port==3 ? desk.devices.edgeB:desk.devices.edgeA
                rx.input=edge.input
                rx.rising=edge.rising
                if let n=edge.magnitude {rx.steps=(edge.positive ? 1 : -1)*Int((Double(n)/5).rounded())}
            }
            receivers[id]=rx
        }
        for row in console.rows {receivers[row.id]?.reflectFront(row)}
        receivers=receivers.filter {ids.contains($0.key)}
        desk.triggerReceivers=receivers
        if selected==nil {
            let preferred=(desk.finiteCanvas ? desk.devices.selectedCard:desk.liveCard)=="B" ? 3:2
            let port=desk.squareSource.map {$0=="A" ? 3:2} ?? preferred
            selected=console.rows.first {$0.id.port==port && $0.liveRefAvailable}?.id ??
                console.rows.first(where:\.liveRefAvailable)?.id ?? ids.first
        }
        // Never silently move an arm to the same port after a rebind.
        if let key=selected,!ids.contains(key) {selected=nil}
    }
    private var ready:Bool {
        !desk.locked && !desk.waitingForDevice && !desk.verifyAfterWake && !desk.readingTables &&
        !desk.devices.scanning && !desk.devices.rechecking && desk.devices.observation.trusted==desk.hardware &&
        !console.scanning && !console.usingHardware && outputReady
    }

    private var outputReady:Bool {
        !desk.squareStopping && (desk.squareSource==nil || (console.squareModule != nil && desk.squareActive))
    }

    private var modules:some View {
        HStack(spacing:8) {
                ScrollView(.horizontal,showsIndicators:false) {
                    HStack(spacing:8) {
                        ForEach(available,id:\.self) {key in
                            if let rx=receivers[key] {
                                LiveRefTab(rx:rx,selection:$selected,connected:console.rows.contains {$0.id==key},
                                           owner:console.liveSources[key])
                                    .disabled(console.squareModule==key)
                            }
                        }
                    }
                }.frame(height:30)
                Spacer()
                if console.referenceCount>0 {
                    Button(L("Stop all triggers")) {receivers.values.forEach {$0.halt()}}
                }
                if console.scanning {ProgressView().controlSize(.small)}
                Button {Task {await console.refresh(force:true)}} label:{Image(systemName:"arrow.clockwise")}
                    .help(L("Rescan")).disabled(console.scanning)
        }
    }
    var body:some View {
        VStack(spacing:0) {
            DeskRecoveryBar(desk:desk)
            if let selected,let rx=receivers[console.liveSources[selected] ?? selected] {
                let bound=desk.hardware?.cards.contains {
                    $0.port==rx.id.port && $0.registryID==rx.id.registryID && $0.serviceID==rx.id.serviceID
                }==true
                DeskLiveRefDetails(rx:rx,console:console,bufferMode:desk.finiteCanvas,
                    bufferReady:ready && bound,owner:desk,language:language,modules:AnyView(modules),
                    controlsEnabled:outputReady || console.usingHardware,
                    softwareTrigger:{
                        desk.showSoftwareTriggerOnReturn=true
                        exiting=true
                    }).id(rx.id)
            } else {
                HStack {
                    DeskNavigation(desk:desk,hardware:{desk.hardwareCanvas=false;desk.openHardwareSettings()},
                        live:{exiting=true},buffer:{desk.finiteCanvas=true},navigationLocked:console.usingHardware)
                    modules
                }.padding()
                DeskTriggerModePicker(hardware:true) {
                    desk.showSoftwareTriggerOnReturn=true
                    exiting=true
                }.frame(maxWidth:288)
                Text(console.notice ?? L("Select a connected PXIe-5160."))
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .foregroundStyle(DeskColor.ink).background(DeskColor.background)
        .tint(DeskColor.accent).preferredColorScheme(.dark)
        .disabled(exiting)
        .task(id:exiting) {
            guard exiting else {return}
            // Release trigger leases before rolling Live reopens the same cards.
            // Keep the per-card trigger history across the switch.
            let binding=desk.devices.observation.binding
            receivers.values.forEach {$0.halt()}
            while receivers.values.contains(where:{$0.running}) || console.referenceCount>0 {
                do {try await Task.sleep(nanoseconds:30_000_000)} catch {return}
            }
            // A final trigger can start an inventory refresh. Allow transient
            // work to finish, without trapping the user on a disconnected card.
            for _ in 0..<100 {
                if !console.scanning && desk.deviceRead==nil && !desk.locked && !desk.readingTables &&
                    !desk.squareStopping && !desk.liveSaving {break}
                do {try await Task.sleep(nanoseconds:30_000_000)} catch {return}
            }
            // Trigger arms publish new probe counters even without an edge.
            // Refresh before Live snapshots its target, not on the next idle
            // poll. An active PFI lease performs its own scan during handoff.
            if desk.squareLease==nil {await desk.refreshDevices(force:true)}
            guard !Task.isCancelled,desk.hardwareCanvas else {return}
            desk.resumeLiveAfterTrigger(binding:binding)
        }
        .onAppear {reconcile()}
        .task {
            let request=DeskBusStartup.take(),plan=request?.plan
            if plan != nil {
                for _ in 0..<60 where console.scanning && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds:50_000_000)
                }
            }
            guard !Task.isCancelled else {return}
            await console.refresh(force:true)
            reconcile()
            guard !Task.isCancelled,!exiting,let plan else {return}
            do {
                guard !console.scanning,let receiver=receivers[plan.source.id] else {throw SD200Plan.changed}
                selected=receiver.id
                try DeskBusStartup.apply(plan,to:receiver,console:console)
                if request?.align==true {
                    receiver.pilot(console,.detector,expected:plan.listener.id,thenNormal:plan)
                } else {
                    receiver.start(console,once:false)
                }
                guard receiver.running else {throw SD200Plan.changed}
            } catch {
                receivers[plan.source.id]?.message=error.scopeDescription
                console.message=error.scopeDescription
                FileHandle.standardError.write(Data(("ScopeDesk: "+error.scopeDescription+"\n").utf8))
            }
        }
        .onChange(of:desk.liveActive != nil) {active in
            guard !active else {return}
            Task {
                while console.scanning && !Task.isCancelled {try? await Task.sleep(nanoseconds:50_000_000)}
                guard !Task.isCancelled,desk.liveActive==nil else {return}
                await console.refresh(force:true)
                reconcile()
            }
        }
        .onChange(of:console.squareModule) {module in
            if module==nil {Task {await console.refresh(force:true)}}
            else if selected==module {selected=nil;reconcile()}
        }
        .onChange(of:console.rows) {_ in reconcile()}
        .onChange(of:console.usingHardware) {busy in if !busy {desk.scheduleInventory()} }
        .onDisappear {receivers.values.forEach {$0.halt()}}
    }
}

/// Only an explicit action in this panel can turn on CLK OUT for a
/// common-point measurement. Changing tabs or discovering a device never does.
private struct LivePilotPanel:View {
    @ObservedObject var rx:DeskLiveReceiver
    @ObservedObject var console:DeskFleetConsole
    let row:FleetDevice
    private struct Request:Identifiable {
        let id=UUID()
        let mode:LivePilot.Mode
        let peer:FleetBinding?
        let title,details:String
        var normal:LiveBusPlan?=nil
        var pause:ClockDetector.Pause?=nil
    }
    @State private var pause:ClockDetector.Pause?
    @State private var request:Request?
    private var holdNotice:String {
        guard let pause else {return ""}
        return "\n\n"+L("After 64 triggers, both modules stop acquiring for {0} s. Keep all cables disconnected until the remaining 64 triggers and the final clock check finish.",pause.rawValue)
    }
    private var holdChoice:some View {
        Picker(L("Pause before trigger 65"),selection:$pause) {
            Text(L("No extra wait")).tag(ClockDetector.Pause?.none)
            ForEach(ClockDetector.Pause.allCases,id:\.rawValue) {duration in
                Text(L("{0} min",duration.rawValue/60)).tag(Optional(duration))
            }
        }
        .disabled(rx.pilotPlan(console,.detector)==nil)
        .accessibilityIdentifier("desk.liveRef.phase.interval")
    }
    private var peer:FleetDevice? {console.rows.first {$0.id==rx.listenerID}}
    private var canHome:Bool {rx.pilotPlan(console,.home) != nil}
    private var source:String {rx.id.label}
    private var target:String {rx.listenerID?.label ?? "—"}
    private func action(_ mode:LivePilot.Mode,_ label:String,_ name:String,_ detail:String)->some View {
        Button(label) {
            request=Request(mode:mode,peer:rx.listenerID,title:label,details:detail+(mode == .detector ? holdNotice:""),
                            pause:mode == .detector ? pause:nil)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .disabled(rx.pilotPlan(console,mode)==nil)
        .accessibilityIdentifier("desk.liveRef.phase."+name)
    }
    private var alignAndRun:some View {
        let plan=rx.normalAfterAlignment(console)
        let title=L("Align and start Normal…")
        return Button(title) {
            guard let plan else {return}
            let s=plan.source
            let edge=s.io.label(s.input)+(s.rising ? " ↑ ":" ↓ ")+SenseChoice.text(mv:s.levelMV)+" mV"
            var settings=L("{0} · {1} points × {2} · {3}% pretrigger",edge,s.points,s.segments,s.quarter*25)
            if s.programmedMV != s.levelMV {
                settings+="\n"+L("Calibrated command {0} mV",SenseChoice.text(mv:s.programmedMV))
            }
            let warning=L("Disconnect every cable from {0} and {1} and reserve PXI_Trig0. Only the receiving clock will be adjusted. After 128 shared triggers and a fresh clock check, Normal starts with these settings. PFI and CLK OUT stay off.",source,target)
            request=Request(mode:.detector,peer:plan.listener.id,title:title,
                            details:warning+"\n\n"+settings+holdNotice,normal:plan,pause:pause)
        }
        .disabled(plan==nil)
        .accessibilityIdentifier("desk.liveRef.phase.alignNormal")
    }
    private var detector:ClockDetector.Summary? {
        guard let report=rx.pilotReport,let result=report.detector,result.held,
              let peer,report.source==row.id,report.listener==peer.id,row.livePhaseStep==4,peer.livePhaseStep==4,
              row.livePhaseRole==1,peer.livePhaseRole==2,let session=report.sessionUS,
              session==UInt64(exactly:row.livePhaseSessionUS),peer.livePhaseSessionUS==row.livePhaseSessionUS
        else {return nil}
        return result
    }
    private var status:String {
        if let final=detector?.recheck?.round {
            return L("Internal timing · {0} ps",String(format:"%+.2f",final.difference.phasePS))
        }
        if let ps=rx.measuredPhase(console) {return L("Residual · {0} ps",String(format:"%+.2f",ps))}
        switch row.livePhaseStep {
        case 0:return L("No active phase adjustment")
        case 1:return L("Factory zero set")
        case 2:
            if let report=rx.pilotReport,let peer,report.listener==peer.id,report.source==row.id,
               report.sessionUS==UInt64(exactly:row.livePhaseSessionUS),peer.livePhaseSessionUS==row.livePhaseSessionUS,
               peer.livePhaseStep==2,report.stability.count==2,report.stability.last?.constant==true {
                return L("Backplane check · +100 ps held")
            }
            return L("Pilot applied · return to zero")
        case 3,6:return L("Correction pending verification")
        default:return L("Phase setting held · no current evidence")
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Text(L("Shared clock calibration")).font(.headline)
            Text(verbatim:source+"  →  "+target).font(mono(12,.semibold))
            Text(verbatim:"PXI_Clk10 · 2.5 GS/s · "+String(rx.io.bandwidth)+" MHz")
                .font(.caption).foregroundStyle(DeskColor.muted)
            Text(verbatim:status).font(.body.bold()).foregroundStyle(
                rx.measuredPhase(console) == nil && detector==nil ? DeskColor.amber:DeskColor.accent)
            if rx.pendingNormal {
                Text(L("Normal starts after verification. Stop cancels both steps."))
                    .font(.caption).foregroundStyle(DeskColor.accent).fixedSize(horizontal:false,vertical:true)
            }
            if let note=rx.pilotMessage,rx.pilotReport?.detector?.held != true || detector != nil {
                Text(verbatim:note).font(.caption).fixedSize(horizontal:false,vertical:true)
            }
            if let d=detector,let first=d.rounds.first,let post=d.recheck,let fit=d.fit {
                Text(L("Initial {0} ps · final {1} ps",String(format:"%+.2f",first.difference.phasePS),
                       String(format:"%+.2f",post.round.difference.phasePS))).font(.caption.monospacedDigit())
                Text(L("Drift across 128 triggers · {0} ps",String(format:"%+.2f",post.driftPS)))
                    .font(.caption.monospacedDigit())
                if let hold=d.hold {
                    Text(L("Both stopped · {0} s · {1} REF ticks apart",
                           String(format:"%.3f",Double(hold.idleUS)/1e6),String(hold.referenceTicks)))
                        .font(.caption.monospacedDigit())
                }
                Text(L("Pilot response {0} ps · adjustment {1} ps",String(format:"%+.1f",fit.relativeChange.phasePS),
                       String(format:"%+.2f",Double(fit.commandFS)*0.001))).font(.caption.monospacedDigit())
                if let fine=d.refinement {
                    Text(L("Fine adjustment {0} ps",String(format:"%+.2f",Double(fine.commandFS)*0.001)))
                        .font(.caption.monospacedDigit())
                }
                Text(L("Backplane only. Analog input and probe delays are not measured."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else if rx.pilotReport?.detector==nil && rx.pilotReport?.stability.isEmpty==false {
                Text(L("Digital reference check only. ADC phase remains unverified."))
                    .font(.caption).foregroundStyle(DeskColor.amber)
            }
            if let report=rx.pilotReport,rx.measuredPhase(console) != nil,let fit=report.fit {
                Text(L("Pilot response {0} ps · adjustment {1} ps",String(format:"%+.1f",fit.responsePS),
                       String(format:"%+.2f",Double(fit.commandFS)*0.001))).font(.caption.monospacedDigit())
            }
            Divider()
            if let peer,peer.supportsLivePilot {
                if row.livePhaseStep==0 && peer.livePhaseStep==0 {
                    Text(L("First disconnect both modules. Reserve PXI_Trig0 for this pair."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                    if row.supportsClockDetector && peer.supportsClockDetector && row.front==peer.front {
                        holdChoice
                        alignAndRun
                        action(.detector,L("Align internal clocks…"),"align",
                            L("Disconnect all external cables from {0} and {1}. Reserve PXI_Trig0. The driver measures a common clock pulse, adjusts only the receiving phase, then checks 128 shared triggers. The setting is volatile. BNC inputs are not calibrated.",source,target))
                        Text(L("Backplane only. Analog input and probe delays are not measured."))
                            .font(.caption).foregroundStyle(DeskColor.muted)
                        Divider()
                        Text(L("Same-point probe test")).font(.subheadline.bold())
                    }
                    action(.prepare,L("1. Set factory zero…"),"prepare",
                           L("Disconnect every external cable from {0} and {1}. Four internal steps will test the shared line before both volatile phase controls are centered.",source,target))
                } else if row.livePhaseStep==1 && peer.livePhaseStep==1 && row.livePhaseRole==1 && canHome {
                    Text(L("Internal trigger test only. No cables or probes."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                    action(.stability,L("Stabilize PXI_Trig0…"),"stability",
                           L("Disconnect all external cables from {0} and {1}. Verify 128 events. If the digital reference moves between adjacent ticks, try +100 ps on {1} and verify 128 more. Restore zero if the split persists. ADC phase is not measured.",source,target))
                    Divider()
                    Text(verbatim:source+" CH 0  →  "+target+" CH 1").font(mono(12,.semibold))
                    Text(L("Use two 10× probes on one low-voltage test point with a common ground. Keep all other inputs open."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                    if row.front?.bandMHz==20 {
                        action(.board,L("2. Measure with CLK OUT…"),"clockOut",
                            L("Connect both 10× probes to the same {0} CLK OUT point and ground. Connect the probes to {0} CH 0 and {1} CH 1. Never connect CLK OUT directly to CLK IN or a 50 Ω load. The output turns on during capture. Keep the probes still.",source,target))
                    }
                    if row.supportsStepPilot && peer.supportsStepPilot {
                        action(.weak,L("2. Use a common 100 MHz signal…"),"external",
                            L("Leave {0} CH 1 and {1} CH 0 disconnected. Probe the same grounded 100 MHz signal on {0} CH 0 and {1} CH 1 with 10× probes. Internal steps on {0} CH 1 trigger both modules. CLK OUT and PFI outputs stay off.",source,target))
                    } else {
                        action(.external,L("2. Use a common 100 MHz signal…"),"external",
                            L("Place {0} CH 0 and {1} CH 1 on the same grounded 100 MHz reference using 10× probes. The signal must cross 0 mV. No clock output will be enabled.",source,target))
                    }
                    Text(L("Each step uses 4 pairs from CLK OUT or 128 from the external reference. Only the receiving clock is adjusted."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                } else if !canHome && row.livePhaseStep != 0 {
                    Text(L("Select the original source and receiving module or restore this module separately."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                } else if !canHome {
                    Text(L("Restore the other module before starting a new pair.")).font(.caption)
                }
                if canHome {
                    action(.home,L("Return both clocks to zero…"),"home",
                        L("Clear the volatile phase adjustment on {0} and {1}. Factory calibration data is unchanged.",source,target))
                }
            }
            if row.livePhaseStep>0 && !canHome {
                Button(L("Restore this module only…")) {
                    request=Request(mode:.home,peer:nil,title:L("Return to factory phase"),
                                   details:L("Only {0} will return to its factory phase. Any earlier pair measurement is invalid.",source))
                }
                .disabled(rx.running || console.reserved.contains(rx.id))
                .accessibilityIdentifier("desk.liveRef.phase.local")
            }
            if rx.measuredPhase(console) != nil {
                Text(L("The residual includes both probes and front ends. It is modulo 400 ps. Recheck after any wiring or configuration change."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
        }.fixedSize(horizontal:false,vertical:true)
        .disabled(rx.running)
        .alert(item:$request) {q in
            Alert(title:Text(verbatim:q.title),message:Text(verbatim:q.details),
                  primaryButton:.default(Text(L("Continue"))) {
                    if let peer=q.peer {rx.pilot(console,q.mode,expected:peer,thenNormal:q.normal,pause:q.pause)}
                    else {rx.restoreLocalPhase(console)}
                  },secondaryButton:.cancel())
        }
    }
}

private struct LiveRefTab:View {
    @ObservedObject var rx:DeskLiveReceiver
    @Binding var selection:FleetBinding?
    let connected:Bool
    let owner:FleetBinding?
    var body:some View {
        Button {selection=owner ?? rx.id} label:{
            HStack(spacing:7) {
                Circle().fill(!connected ? DeskColor.amber:rx.running || owner != nil ? DeskColor.accent:DeskColor.muted).frame(width:7,height:7)
                Text(verbatim:rx.id.port==2 ? "A · P2":rx.id.port==3 ? "B · P3":rx.id.label)
                if !connected {Text(L("Offline"))}
                else if let owner {Text(verbatim:"← "+owner.label)}
                else if rx.testingOutput != nil || rx.pilotMode?.output==true || (rx.running && rx.io.drives) {
                    Image(systemName:"bolt.fill").foregroundStyle(DeskColor.amber)
                } else if rx.outputUncertain || rx.balanceUnconfirmed {
                    Image(systemName:"exclamationmark.triangle.fill").foregroundStyle(DeskColor.amber)
                } else if rx.running {Text(verbatim:"\(rx.history.hits)").monospacedDigit()}
            }.padding(.horizontal,11).frame(height:30)
                .background(selection==rx.id ? DeskColor.accent.opacity(0.15):DeskColor.raised,in:RoundedRectangle(cornerRadius:7))
        }.buttonStyle(.plain).accessibilityIdentifier("desk.liveRef.\(rx.id.label)")
    }
}

struct DeskLiveRefDetails:View {
    @ObservedObject var rx:DeskLiveReceiver
    @ObservedObject var console:DeskFleetConsole
    var bufferMode=false
    var bufferReady=false
    let owner:DeskModel?
    @ObservedObject var language:DeskLanguage
    let modules:AnyView?
    let controlsEnabled:Bool
    let softwareTrigger:(()->Void)?
    @StateObject private var analysis=DeskModel()
    @State private var frozen=false
    @State private var displayed:UUID?
    @State private var displayedDeep=false
    private var canvasReady:Bool {analysis.serial>1 && displayedDeep==rx.deepMode}

    init(rx:DeskLiveReceiver,console:DeskFleetConsole,bufferMode:Bool=false,bufferReady:Bool=false,
         owner:DeskModel?=nil,language:DeskLanguage?=nil,modules:AnyView?=nil,
         controlsEnabled:Bool=true,
         softwareTrigger:(()->Void)?=nil) {
        self.rx=rx
        self.console=console
        self.bufferMode=bufferMode
        self.bufferReady=bufferReady
        self.owner=owner
        self.language=language ?? DeskLanguage()
        self.modules=modules
        self.controlsEnabled=controlsEnabled
        self.softwareTrigger=softwareTrigger
    }
    @State private var confirmingAlignment=false
    @State private var exactRequest:LiveRefSettings?
    @State private var pairCursor=LiveRefCursor()
    @State private var confirmingSelfCal=false
    @State private var confirmingBalance=false
    @State private var confirmingOutput=false
    private var row:FleetDevice? {console.rows.first {$0.id==rx.id}}
    private var canStart:Bool {
        row?.liveRefAvailable==true && row?.front==rx.io.frontPreset && !console.reserved.contains(rx.id) &&
            !rx.running && rx.settings.choice != nil && rx.canShare(console)
    }
    private var blocked:String? {
        if rx.running {return nil}
        guard let row else {return L("Driver service disconnected.")}
        if rx.deepMode && row.passiveTrigger && !row.deepBuffer {return L("This module needs the 2 GiB Buffer driver.")}
        if console.reserved.contains(rx.id) {return L("{0} is busy.",rx.id.label)}
        if row.liveRefAvailable {
            if rx.listenerID != nil {
                guard rx.busPlan != nil else {
                    return L("Choose CH 0, CH 1 or TRIG. Turn off PFI and CLK OUT to share a trigger.")
                }
                if !rx.canShare(console) {return L("Both modules must be idle and locked to PXI_Clk10 with matching inputs. Check the selected services.")}
            }
            return nil
        }
        if row.state == .fault || row.state == .unavailable {return row.detail}
        if row.routeCapacity==0 {return L("This module needs the Live hardware trigger driver.")}
        if row.state == .ready && row.front?.field==PXIeRollingFront {
            return L("This binding cannot rearm. Check the driver and module state in Acquisition groups.")
        }
        return L("In Acquisition groups, prepare both inputs at 1 Vpp, DC, 1 MΩ with the same 20, 175 or 300 MHz filter.")
    }
    private var toolbarActions:some View {
        HStack(spacing:10) {actions.disabled(!controlsEnabled)}
            .fixedSize(horizontal:true,vertical:false)
            .frame(minWidth:owner?.liveActionsWidth ?? 0,alignment:.trailing)
    }

    @ViewBuilder private var navigation:some View {
        if let owner {
            DeskNavigation(desk:owner,hardware:{owner.hardwareCanvas=false;owner.openHardwareSettings()},
                live:{owner.finiteCanvas=false},buffer:{
                    if row?.passiveTrigger==true {owner.finiteCanvas=true}
                    else {owner.hardwareCanvas=false;owner.openBuffer()}
                },navigationLocked:console.usingHardware || !controlsEnabled)
        }
    }

    private var hardwareAxes:HardwareTriggerAxes {
        let frame=analysis.frame
        let card=rx.id.port==2 ? "A":rx.id.port==3 ? "B":rx.id.label
        let joint=ScopeFrame.jointStreamDivisor(for:frame.channels) != nil
        let inputs=joint ? frame.channels.filter {$0.hasPrefix(card)} : frame.channels
        let local=rx.deepMode || rx.io.source == .local
        let matches=joint || frame.metadata.details["card"]==card
        let channel=local && matches && frame.unit==ScopeFrame.estimatedMV && inputs.indices.contains(rx.input)
            ? inputs[rx.input]:nil
        let editable=controlsEnabled && row?.adcCheckNotice==nil && rx.canAdjustAxes
        return HardwareTriggerAxes(channel:channel,steps:rx.steps,limits:rx.levelRange,
            quarter:rx.deepMode ? 2:rx.quarter,
            setSteps:editable && channel != nil ? {rx.adjustAxes(steps:$0)}:nil,
            setQuarter:editable && !rx.deepMode ? {rx.adjustAxes(quarter:$0)}:nil)
    }

    var body:some View {
        let workspace=DeskWorkspace(desk:analysis,language:language)
        VStack(spacing:0) {
            if canvasReady || (!rx.deepMode && !displayedDeep && owner?.liveRecording != nil) {
                GeometryReader {size in
                    workspace.toolbar(dense:size.size.width<1350,feedActions:AnyView(toolbarActions),
                        feedName:bufferMode ? "Buffer":"Live",hardwareButton:AnyView(navigation))
                }.frame(height:60)
            } else {
                HStack {navigation;Spacer();toolbarActions.fixedSize()}.padding(.horizontal).frame(height:60)
            }
            DeskDivider()
            HStack(spacing:0) {
                if canvasReady && (rx.deepMode || rx.busHistory==nil) {
                    workspace.signalWorkspace(receiving:rx.running && !frozen,hardwareAxes:hardwareAxes,
                                              analysisMenu:AnyView(triggerPointMenu),
                                              sampleRateMenu:rateAvailable ? AnyView(triggerRateMenu):nil)
                } else {
                    scopes.padding(.vertical,8)
                }
                DeskDivider(vertical:true)
                DeskInspector(desk:analysis,language:language,feedControls:AnyView(acquisition.disabled(!controlsEnabled)),
                              hardwareControls:AnyView(triggerSettings.disabled(!controlsEnabled)),
                              triggerMode:softwareTrigger.map {leave in
                                  AnyView(DeskTriggerModePicker(hardware:true) {
                                      owner?.triggerPlot=analysis.plot
                                      leave()
                                  })
                              })
                    .frame(width:322).background(DeskColor.panel)
            }
        }
        .onAppear {
            if let plot=owner?.triggerPlot,analysis.canSelectPlot(plot) {analysis.plot=plot}
            analysis.inspector=1
            rx.configureDepth(buffer:bufferMode)
            syncRate()
        }
        .onChange(of:rateAvailable) {_ in syncRate()}
        .onChange(of:owner?.liveRate) {_ in syncRate()}
        .onChange(of:bufferMode) {_ in rx.configureDepth(buffer:bufferMode);syncRate();analysis.inspector=1}
        .onChange(of:rx.deepMode) {_ in syncRate();displayed=nil}
        .task(id:rx.deepMode) {await followFrames()}
        .task(id:analysis.key) {
            if analysis.serial>1 && analysis.current==nil {await analysis.refreshForView()}
        }
    }

    // Serialize conversions. A fast rearm may supersede a preview, but never
    // cancels the frame already being analyzed or queues an unbounded backlog.
    @MainActor private func followFrames() async {
        do {
            if !rx.deepMode,rx.preview==nil,let recording=owner?.liveRecording,!recording.replay,recording.groups>0 {
                let source=DeskFeed.saved(recording,recording.groups-1)
                analysis.prepareHistory(source,wiring:owner?.devices.liveConnections)
                frozen=try await analysis.updateFeed(source,samples:min(65536,recording.groups*2),estimate:true,after:nil) != nil
                if frozen {displayedDeep=false;displayed=nil}
            }
        } catch {rx.message=error.scopeDescription}
        var prepared=false
        while !Task.isCancelled {
            if let item=rx.presentation,item.revision != displayed,rx.deepMode || rx.busHistory==nil,
               (item.source.frame.deepZero != nil)==rx.deepMode {
                do {
                    let clip=try await Task.detached(priority:.userInitiated) {try DeskFeed.Clip(reference:item.source)}.value
                    try Task.checkCancellation()
                    let source=DeskFeed.clip(clip)
                    if !prepared {analysis.prepareHistory(source);prepared=true}
                    if try await analysis.updateFeed(source,samples:clip.frame.count,estimate:true,after:nil) != nil {
                        displayed=item.revision
                        displayedDeep=rx.deepMode
                        frozen=false
                    }
                } catch is CancellationError {return}
                catch {rx.message=error.scopeDescription}
            }
            try? await Task.sleep(nanoseconds:40_000_000)
        }
    }

    private var acquisition:some View {
        VStack(alignment:.leading,spacing:12) {
            modules
            WaveformUnitPicker()
        }
    }

    private var triggerSettings:some View {
        VStack(alignment:.leading,spacing:10) {
                modules
                if rx.deepMode {DeskDeepBufferStatus(rx:rx)} else {triggerStatus}
                if !simpleTrigger {
                    hardwareHeader
                    Picker(L("Hardware controls"),selection:Binding(get:{pane},set:{rx.pane=$0})) {
                        ForEach(panes,id:\.rawValue) {item in Text(verbatim:item.title).tag(item)}
                    }
                    .pickerStyle(.segmented).controlSize(.small).labelsHidden()
                    .accessibilityIdentifier("desk.liveRef.pane")
                    .padding(.horizontal,12).padding(.bottom,12)
                } else if row?.adcCheckNotice != nil || row?.state != .ready || rx.balanceUnconfirmed {
                    hardwareHeader
                }
                Divider()
                Group {
                        if let issue=rx.message ?? blocked {
                            Text(verbatim:issue).foregroundStyle(DeskColor.amber).textSelection(.enabled)
                                .fixedSize(horizontal:false,vertical:true)
                        }
                        paneControls
                        if simpleTrigger {
                            DisclosureGroup(L("Display")) {display}
                            if !rx.deepMode && row?.passiveSquare==true {
                                DisclosureGroup(L("Test an output")) {outputPanel}
                            }
                        }
                }.id(pane)
                if !rx.deepMode && (rx.preview != nil || !rx.history.frames.isEmpty) {
                    Divider()
                    playback
                    readings
                }
                Divider()
                if let notice=row?.outputNotice {
                    outputWarning(notice.state == .inUse ?
                        L("{0} in use. Keep wiring in place.",notice.names):
                        L("Release of {0} unconfirmed. Check hardware before rewiring.",notice.names))
                } else if rx.outputUncertain {
                    outputWarning(L("Panel output release could not be verified. Check the module before rewiring."))
                } else if rx.pilotMode?.output==true {
                    Label(L("CLK OUT in use. Keep wiring in place."),systemImage:"bolt.fill")
                        .font(.caption.bold()).foregroundStyle(DeskColor.amber).padding(.top,8)
                } else if let test=rx.testingOutput {
                    Label(test.label,systemImage:"bolt.fill")
                        .font(.caption.bold()).foregroundStyle(DeskColor.amber).padding(.top,8)
                } else if !rx.deepMode && rx.io.drives {
                    Text(verbatim:[rx.io.event == .off ? nil:"PFI \(rx.io.pin) · "+eventName(rx.io.event),
                                   rx.io.clockOut ? "CLK OUT":nil].compactMap{$0}.joined(separator:"  •  "))
                        .font(.caption.bold()).foregroundStyle(DeskColor.amber).padding(.top,8)
                }
                if pane != .trigger && !rx.running {
                    let source=rx.io.source == .pfi0Fine ? "PFI 0 · TDC":rx.io.label(rx.input)
                    let level=rx.io.digital ? "TTL":SenseChoice.text(mv:rx.settings.levelMV)+" mV"
                    HStack {
                        Text(verbatim:source+(rx.rising ? " ↑ ":" ↓ ")+level)
                        Spacer()
                        Text(verbatim:(rx.dual ? "2 × ":"")+String(rx.points))
                    }.font(mono(11)).foregroundStyle(DeskColor.muted)
                        .padding(.horizontal,15).padding(.top,10)
                }

        }
    }

    private var simpleTrigger:Bool {rx.deepMode || row?.passiveTrigger==true}
    private var panes:[DeskLiveReceiver.Pane] {
        if simpleTrigger {return [.trigger]}
        var items:[DeskLiveReceiver.Pane]=[.trigger,.outputs]
        if row?.supportsClockCheck==true || rx.checkingClock || rx.runningClock != nil ||
            (row?.supportsLivePilot==true && (rx.listenerID != nil || row?.livePhaseStep != 0)) || rx.pilotMode != nil {
            items.append(.clock)
        }
        if row?.supportsInternalCal==true || (rx.io.bandMHz==nil && rx.io.analogCorrection) || rx.balanceStep != nil ||
            rx.boardStep != nil || rx.calibrationStep != nil || rx.checkingTemperature {
            items.append(.calibration)
        }
        items.append(.display)
        return items
    }
    private var pane:DeskLiveReceiver.Pane {panes.contains(rx.pane) ? rx.pane:.trigger}
    private var hardwareHeader:some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(verbatim:"\(rx.id.label) · PXIe-5160").font(mono(13,.semibold))
                Spacer()
                if let q=rx.runningClock {
                    Text(verbatim:String(format:"%.6g GS/s",Double(q.rate)/1e9)).font(mono(11))
                } else if rateAvailable && analysis.serial<=1 {
                    triggerRateMenu
                } else {
                    Text(verbatim:rx.deepMode ? "2.5 GS/s":compact(1e9/rx.io.sampleNS,"S/s")).font(mono(11)).foregroundStyle(DeskColor.muted)
                }
            }
            if let check=row?.adcCheckNotice {
                outputWarning(check.text)
            } else if rx.balanceStep != nil {
                outputWarning(L("Internal ADC check · do not connect inputs"))
            } else if rx.balanceUnconfirmed {
                outputWarning(ADCCheckNotice.unconfirmed.text)
            } else if row?.state != .ready && !rx.running {
                outputWarning(L("Input settings unconfirmed"))
            } else {
                let source=rx.runningClock == nil ? "PXI_Clk10":"CLK IN"
                Text(verbatim:source+" · 1 Vpp · \(rx.io.bandwidth) MHz · DC · 1 MΩ")
                    .font(mono(11)).foregroundStyle(DeskColor.muted)
                    .lineLimit(1).minimumScaleFactor(0.85)
            }
        }.padding(.horizontal,15).padding(.vertical,12)
    }

    @ViewBuilder private var paneControls:some View {
        switch pane {
        case .trigger:
            setup.disabled(rx.running || row?.adcCheckNotice != nil)
            if !bufferMode && !rx.deepMode {
                Text(rx.dual ? L("The FPGA captures two edges before readout. A gap remains between pairs.") :
                               L("The FPGA waits for each edge. There is a gap while the card reads out and rearms."))
                    .foregroundStyle(DeskColor.muted).font(.caption)
            }
        case .outputs:
            frontConnectors.disabled(rx.running || row?.adcCheckNotice != nil)
            if row?.supportsPanelOutput==true || rx.testingOutput != nil {outputPanel}
        case .clock:
            if let row,row.supportsLivePilot,(rx.listenerID != nil || row.livePhaseStep != 0 || rx.restoringPhase) {
                LivePilotPanel(rx:rx,console:console,row:row)
            } else {clockPanel}
        case .calibration:
            if row?.supportsInternalCal==true || rx.boardStep != nil || rx.checkingTemperature {selfCalibration}
            if row?.supportsADCBalance==true || rx.balanceStep != nil {balancePanel}
            if rx.io.analogCorrection && (rx.io.bandMHz==nil || row?.supportsInternalCal==true) {
                Divider()
                Text(L("Trigger calibration")).font(.headline)
                alignment.disabled(rx.running || row?.adcCheckNotice != nil)
            }
        case .display:
            display
        }
    }
    private func outputWarning(_ text:String)->some View {
        Label(text,systemImage:"exclamationmark.triangle.fill")
            .font(.caption.bold()).foregroundStyle(DeskColor.amber)
            .fixedSize(horizontal:false,vertical:true).padding(.horizontal,12).padding(.top,8)
            .accessibilityIdentifier("desk.liveRef.outputWarning")
    }
    private var candidates:[FleetBinding] {
        console.rows.filter {d in
            d.id.switchID==rx.id.switchID && d.id.controller==rx.id.controller &&
            d.id.port != rx.id.port && d.supportsLiveBus && d.front==rx.io.frontPreset
        }.map(\.id)
    }
    @ViewBuilder private var sharing:some View {
        if (row?.supportsLiveBus==true && !candidates.isEmpty) || rx.listenerID != nil {
            Text(L("Shared analog trigger")).font(.headline)
            Picker(L("Receiving module"),selection:$rx.listenerID) {
                Text(L("This module only")).tag(FleetBinding?.none)
                ForEach(candidates,id:\.self) {id in
                    Text(verbatim:rx.id.label+" → "+id.label+" · PXI_Trig0").tag(Optional(id))
                }
                if let id=rx.listenerID,!candidates.contains(id) {
                    Text(L("{0} unavailable",id.label)).tag(Optional(id)).disabled(true)
                }
            }.labelsHidden().pickerStyle(.menu).accessibilityIdentifier("desk.liveRef.listener")
            if rx.listenerID != nil {
                if row?.supportsLivePilot==true {
                    Button(L("Shared clock calibration")) {rx.pane = .clock}
                        .accessibilityIdentifier("desk.liveRef.phase")
                }
                Text(L("Reserve PXI_Trig0 for this pair. Check that no other instrument drives it."))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
            Divider()
        }
    }
    @ViewBuilder private var scopes:some View {
        if !rx.deepMode,let info=rx.busHistory,rx.preview != nil || rx.running || info.source.attempts>0 {
            HStack(spacing:8) {
                Text(verbatim:info.plan.source.id.label+" → PXI_Trig0 → "+info.plan.listener.id.label)
                    .font(mono(12,.semibold)).foregroundStyle(DeskColor.accent)
                if info.comparisons>0 {
                    Text(L("Max interval error {0} ns",String(format:"%.1f",Double(info.maximumError)*6.4)))
                        .help(L("{0} consecutive reference intervals checked",info.comparisons))
                }
                Spacer()
                if let ref=rx.presentation?.timing?.reference {
                    Text(L("Last common point · {0} ps",String(format:"%+.1f",ref.residualPS)))
                        .foregroundStyle(DeskColor.accent)
                } else if let clock=info.clock {
                    Text(L("Internal timing · {0} ps",String(format:"%+.2f",clock.residualPS)))
                        .help(L("Backplane only. Analog input and probe delays are not measured."))
                        .foregroundStyle(DeskColor.accent)
                } else {Text(L("Sample phase unverified")).foregroundStyle(DeskColor.amber)}
            }.font(.caption).lineLimit(1)
            let canLink=rx.timingShift != nil
            LiveRefScope(display:rx.preview,setup:info.plan.source,zoom:rx.zoom,span:rx.span,waiting:rx.running,
                         shared:$pairCursor,peer:canLink ? info.plan.listener.id:nil)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
            LiveRefScope(display:rx.presentation?.listener,setup:info.plan.listener,zoom:rx.zoom,span:rx.span,waiting:rx.running,
                         offsetPS:rx.timingShift,mode:rx.timeAxis,
                         leader:LiveRefAxis(info.plan.source,frame:rx.preview?.frame,zoom:rx.zoom),
                         shared:$pairCursor,peer:canLink ? info.plan.source.id:nil)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
        } else {
            LiveRefScope(display:rx.preview,setup:rx.deepMode ? rx.deepViewport:rx.settings,
                         zoom:rx.deepMode ? 1:rx.zoom,span:rx.span,waiting:rx.running,
                         progress:rx.deepMode ? rx.deepProgress:nil)
                .frame(maxWidth:.infinity,maxHeight:.infinity)
        }
    }
    private var triggerStatus:some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:6) {
                Circle().fill(rx.running ? DeskColor.accent:DeskColor.muted).frame(width:8,height:8)
                Text(rx.outputUncertain ? L("Output release unconfirmed"):
                     !rx.running && blocked != nil ? L("Unavailable"):rx.status).fontWeight(.semibold)
                Spacer(minLength:0)
                if rx.history.seconds>0 {
                    Text(verbatim:String(format:"%.2f evt/s",Double(rx.history.hits)/rx.history.seconds))
                        .help(L("Received events per second, including gaps."))
                }
            }
            HStack {
                Text(L("{0} triggers",rx.history.hits))
                Text(L("{0} waits",rx.history.waits)).foregroundStyle(DeskColor.muted)
                if rx.history.partials>0 {
                    Text(L("{0} incomplete",rx.history.partials)).foregroundStyle(DeskColor.amber)
                        .help(L("One edge arrived before timeout or Stop. No data was read for that pair."))
                }
            }
            if rx.busHistory==nil && analysis.serial>1 {
                if frozen {
                    Text(L("Frozen Live history · waiting for hardware capture")).foregroundStyle(DeskColor.muted)
                } else if !rx.running && displayed != rx.presentation?.revision {
                    Text(L("Last hardware capture")).foregroundStyle(DeskColor.muted)
                }
            }
        }.font(.caption.monospacedDigit())
    }
    private var differentTrigger:Bool {
        guard rx.deepMode,let saved=rx.deepCapture?.arm.settings else {return false}
        return saved.input != rx.input || saved.rising != rx.rising || saved.steps != rx.steps ||
            saved.hysteresis != rx.hysteresis
    }
    private var setup:some View {
        VStack(alignment:.leading,spacing:10) {
            if !rx.deepMode && !bufferMode {sharing}
            Picker(differentTrigger ? L("Next trigger source"):L("Trigger source"),selection:rx.deepMode ? $rx.input:Binding(get:{rx.connector},set:rx.selectConnector)) {
                Text(verbatim:"CH 0").tag(0)
                Text(verbatim:"CH 1").tag(1)
                if !rx.deepMode {
                    Text(verbatim:"TRIG · BNC").tag(2)
                    Text(verbatim:"PFI 0").tag(3)
                    Text(verbatim:"PFI 1").tag(4)
                    if row?.supportsLiveIO2==true {Text(verbatim:"PFI 0 · TDC").tag(5)}
                }
            }.pickerStyle(.menu).accessibilityIdentifier("desk.liveRef.source")
            Picker(L("Edge"),selection:$rx.rising) {
                Text(L("Rising")).tag(true)
                Text(L("Falling")).tag(false)
            }.labelsHidden().pickerStyle(.segmented)
            if rx.deepMode {
                triggerLevel
            } else if rx.io.source == .pfi0Fine {
                Text(L("TTL · Fine timing on PFI 0. Both inputs are recorded. Cable delay is not subtracted."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else if rx.io.digital {
                Text(L("Digital input · TTL · 6.4 ns timestamp steps. CH 0 and CH 1 are both recorded."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else {
                triggerLevel
            }
            Picker(L("Points per input"),selection:Binding(get:{rx.recordPoints},set:rx.selectPoints)) {
                ForEach(pointChoices,id:\.self) {n in Text(verbatim:pointLabel(n)).tag(n)}
            }.pickerStyle(.menu).accessibilityIdentifier("desk.liveRef.points")
            if rx.deepMode {
                LabeledContent(L("Pretrigger")) {Text(verbatim:"50%")}
                Text(verbatim:"CH 0 + CH 1 · 2.5 GS/s · "+compact(Double(rx.deepPoints)/2.5e9,"s"))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                Text(bufferMode ? L("Held in memory until saved."):L("Only the latest complete record stays in memory. Longer records refresh more slowly."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else {
                timingOptions
                if !bufferMode {
                Picker(L("Records per arm"),selection:$rx.dual) {
                    Text(L("One edge")).tag(false)
                    Text(L("Edge pair")).tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("desk.liveRef.pair")
                }
            }
            if !bufferMode && !rx.deepMode && rx.dual {
                Picker(L("Hardware trigger holdoff"),selection:$rx.pairHoldoff) {
                    ForEach(InputHoldoff.allCases,id:\.rawValue) {value in
                        Text(verbatim:value == .off ? L("Off"):String(format:"%g ms",Double(value.us)/1000))
                            .tag(value)
                    }
                }.pickerStyle(.menu)
                    .accessibilityIdentifier("desk.liveRef.holdoff")
                    .help(L("Minimum time between the two hardware references in one pair. Does not delay the first edge."))
                Text(L("Two edges in 4 s. Incomplete pairs are counted and discarded."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
            if rx.deepMode || !rx.io.digital {
                DisclosureGroup(L("Advanced options")) {
                    VStack(alignment:.leading,spacing:10) {
                        if rx.deepMode {width} else {analogOptions}
                    }.padding(.top,6)
                }
            }
        }
    }
    @ViewBuilder private var triggerLevel:some View {
        let scale=rx.deepMode ? 1:rx.io.levelScale
        if !rx.deepMode && rx.io.source == .trig {
            Text(L("TRIG · 10 Vpp · DC · 1 MΩ. The external input has no trace."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
        HStack {
            Text(differentTrigger ? L("Next level"):L("Level"))
            Spacer()
            Text(verbatim:SenseChoice.text(mv:(rx.deepMode ? rx.deepRequest:rx.settings).levelMV)+" mV").font(mono(14,.semibold))
                .foregroundStyle(rx.deepMode || rx.io.source == .local ? DeskColor.trace("A\(rx.input)"):DeskColor.accent)
            Stepper(L("Level"),value:$rx.steps,in:rx.levelRange).labelsHidden()
        }
        Slider(value:Binding(get:{Double(rx.steps)},set:{rx.steps=Int($0.rounded())}),
               in:Double(rx.levelRange.lowerBound)...Double(rx.levelRange.upperBound),step:1)
            .accessibilityLabel(L("Level"))
        HStack {
            Text(verbatim:"−\(abs(rx.levelRange.lowerBound)*5*scale/2)")
            Spacer()
            Button("0 mV") {rx.steps=0}.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            Spacer()
            Text(verbatim:"+\(rx.levelRange.upperBound*5*scale/2)")
        }.font(mono(11)).foregroundStyle(DeskColor.muted)
    }
    private var rateAvailable:Bool {
        !rx.deepMode && owner != nil && row?.passiveRate==true && rx.io.bandwidth==20 && !rx.io.drives &&
            rx.listenerID==nil && rx.io.clockInput==nil
    }
    private func syncRate() {
        guard !rx.deepMode,!rx.running,let owner else {return}
        let d=rateAvailable && !owner.triggerFullRate ? owner.liveRate.divisor:1
        if rx.io.divider != d {rx.io.divider=d}
    }
    @ViewBuilder private var triggerRateMenu:some View {
        if let owner {
            let rates=RollingRate.choices(paired:owner.liveCard=="AB",version:owner.liveTarget?.version)
            let current=analysis.frame.intervalS
            let changed=current.map {abs($0*2.5e9-Double(rx.io.divider))>0.00001} ?? false
            HStack(spacing:6) {
                if changed,let current {Text(verbatim:compact(1/current,"S/s")).font(mono())}
                Menu {
                    Text(L("Sample rate"))
                    ForEach(rates,id:\.self) {rate in
                        Button {
                            owner.triggerFullRate=false
                            owner.liveRate=rate
                            syncRate()
                        } label:{
                            if rx.io.divider==rate.divisor {Label(rate.label,systemImage:"checkmark")}
                            else {Text(verbatim:rate.label)}
                        }
                    }
                    Divider()
                    Button {
                        owner.triggerFullRate=true
                        syncRate()
                    } label:{
                        if rx.io.divider==1 {Label("2.5 GS/s",systemImage:"checkmark")}
                        else {Text(verbatim:"2.5 GS/s")}
                    }
                } label:{
                    Text(verbatim:(changed ? L("Next record")+" · ":"")+compact(1e9/rx.io.sampleNS,"S/s")).font(mono())
                }.menuStyle(.borderlessButton).fixedSize()
                    .help(L("Sample rate")).accessibilityIdentifier("desk.liveRef.rate")
                    .disabled(rx.running || !controlsEnabled || row?.adcCheckNotice != nil)
            }
        }
    }
    private var pointChoices:[Int] {
        guard row?.deepBuffer==true,rx.listenerID==nil else {return LiveRefSettings.sizes}
        return LiveRefSettings.sizes + (row?.selectableDepth==true ? DeepBuffer.sizes:[DeepBuffer.points])
    }
    private func pointLabel(_ n:Int)->String {
        let count=n.formatted(.number.grouping(.automatic))
        return n<=DeepBuffer.detail ? count:count+" · "+DeepBuffer.capacity(n)
    }
    private var triggerPointMenu:some View {
        let displayedCount=analysis.frame.metadata.details["onboardSamplesPerInput"].flatMap(Int.init)
            ?? analysis.historyTrace?.span ?? analysis.frame.count
        return HStack(spacing:6) {
            if displayedCount != rx.recordPoints {Text(sampleCountText(displayedCount)).font(mono())}
            Menu {
                Text(L("Points per input"))
                ForEach(pointChoices,id:\.self) {n in
                    Button {rx.selectPoints(n)} label:{
                        if n==rx.recordPoints {Label(pointLabel(n),systemImage:"checkmark")}
                        else {Text(verbatim:pointLabel(n))}
                    }
                }
            } label:{
                Text(verbatim:(displayedCount==rx.recordPoints ? "":L("Next record")+" · ")+sampleCountText(rx.recordPoints))
                    .font(mono())
            }.menuStyle(.borderlessButton).fixedSize()
                .help(L("Points per input"))
                .accessibilityIdentifier("desk.liveRef.pointMenu")
                .disabled(rx.running || !controlsEnabled || row?.adcCheckNotice != nil)
        }
    }
    @ViewBuilder private var timingOptions:some View {
            Picker(L("Pretrigger"),selection:$rx.quarter) {
                ForEach(1...3,id:\.self) {q in Text(verbatim:"\(q*25)%").tag(q)}
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("desk.liveRef.position")
            Text(L("Before {0} µs · After {1} µs",
                   String(format:"%.4f",Double(rx.settings.visibleBefore)*rx.io.sampleNS/1000),
                   String(format:"%.4f",Double(rx.points-rx.settings.visibleBefore)*rx.io.sampleNS/1000)))
                .font(.caption).foregroundStyle(DeskColor.muted)
    }
    @ViewBuilder private var analogOptions:some View {
        Picker(L("Trigger filter"),selection:$rx.io.reject) {
            Text(L("Off")).tag(LiveRefIO.Reject.off)
            Text(L("HF reject")).tag(LiveRefIO.Reject.high)
            Text(L("LF reject")).tag(LiveRefIO.Reject.low)
        }.pickerStyle(.menu).accessibilityIdentifier("desk.liveRef.filter")
        if rx.io.reject != .off {
            Text(L("150 kHz nominal. Only the trigger path is filtered."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
        if rx.io.analogCorrection,rx.correction != nil {correctionSwitch}
        width
    }
    private func eventName(_ event:LiveRefIO.Event)->String {
        switch event {
        case .off:return L("Off")
        case .advanceReady:return L("Ready for advance")
        case .startReady:return L("Ready for start")
        case .started:return L("Acquisition started")
        case .done:return L("Acquisition complete")
        case .endRecord:return L("End of record")
        case .armReady:return L("Ready for reference arm")
        case .referenceReady:return L("Ready for reference")
        case .running:return L("Acquisition running")
        case .active:return L("Acquisition active")
        case .reference:return L("Reference trigger detected")
        }
    }
    @ViewBuilder private var frontConnectors:some View {
        Text(L("Front panel outputs")).font(.headline)
        Picker(L("PFI event"),selection:Binding(get:{rx.io.event},set:rx.setEvent)) {
            ForEach(LiveRefIO.Event.allCases,id:\.rawValue) {e in
                if (e.rawValue<=7 || row?.supportsLiveIO2==true) && !(e == .reference && rx.io.coarse) {
                    Text(verbatim:eventName(e)).tag(e)
                }
            }
        }.accessibilityIdentifier("desk.liveRef.event")
        if rx.io.event != .off {
            Picker(L("Output pin"),selection:$rx.io.pin) {
                Text(verbatim:"PFI 0").tag(UInt32(0))
                Text(verbatim:"PFI 1").tag(UInt32(1))
            }.pickerStyle(.segmented).disabled(rx.io.digital)
        }
        Toggle(L("CLK OUT · reference"),isOn:$rx.io.clockOut)
            .accessibilityIdentifier("desk.liveRef.clockOut")
        if rx.io.drives {
            Text(L("Enabled for each arm. Connect only to a compatible input. Stop before changing cables."))
                .foregroundStyle(DeskColor.amber).font(.caption)
        }
    }
    private func clockVerdict(_ c:ClockCheck)->String {
        switch c.result {
        case .verified:
            return L("ADC clock · {0} MHz",String(format:"%.3f",Double(c.adcHz ?? 0)/1e6))
        case .noLock:return L("No reference lock")
        case .noSignal:return L("No sample clock detected")
        case .unstable:return L("Unstable sample clock")
        case .wrongRate:return L("Unexpected sample rate")
        case .resetTimeout:return L("No clock reset acknowledgement")
        case .armDrift:return L("CLK IN changed during ADC alignment. Not armed. PXI_Clk10 restored.")
        }
    }
    @ViewBuilder private var outputPanel:some View {
        Divider()
        VStack(alignment:.leading,spacing:8) {
            if row?.passiveSquare==true {
                Text(verbatim:rx.id.label+" · "+PanelOutput.Source.square.label)
            } else {
            Text(L("Test an output")).font(.headline)
            Picker(L("Connector"),selection:$rx.outputSource) {
                ForEach(PanelOutput.Source.allCases,id:\.self) {source in
                    Text(verbatim:source.label).tag(source)
                }
            }.disabled(rx.running).accessibilityIdentifier("desk.liveRef.outputSource")
            }
            if rx.outputConflict || rx.io.drives {
                Text(rx.outputConflict ? L("Deselect PFI 1 as the trigger input first.") :
                    L("Turn off the PFI event and CLK OUT for acquisition first."))
                    .font(.caption).foregroundStyle(DeskColor.amber)
            }
            Button(L("Test for 4 seconds…")) {confirmingOutput=true}
                .accessibilityIdentifier("desk.liveRef.testOutput")
                .disabled(rx.running || rx.io.drives || rx.outputConflict || console.reserved.contains(rx.id) ||
                    row?.liveRefAvailable != true || (row?.supportsPanelOutput != true && row?.passiveSquare != true))
                .alert(L("Drive {0} on {1}?",rx.outputSource.label,rx.id.label),isPresented:$confirmingOutput) {
                    Button(L("Cancel"),role:.cancel) {}
                    Button(L("Start output")) {rx.testOutput(console,rx.outputSource)}
                } message:{
                    Text(L("3.3 V logic. Leave this output open or connect only a compatible high-impedance input. Never connect 50 Ω, CLK IN or another output. Wait for release before rewiring."))
                }
            if let report=rx.outputReport,row?.outputNotice==nil,!rx.outputUncertain,!rx.running {
                let time=String(format:"%.3f s",Double(report.beganUS+report.elapsedUS-report.activeUS)/1e6)
                Text(verbatim:report.source.label+"  ·  "+time).font(.caption.monospacedDigit())
                switch report.end {
                case .finished:Text(L("Test finished · output off"))
                case .stop:Text(L("Stopped · output off"))
                case .heartbeat:Text(L("Heartbeat lost · output off")).foregroundStyle(DeskColor.amber)
                }
            }
        }.font(.caption)
    }
    @ViewBuilder private var clockPanel:some View {
        VStack(alignment:.leading,spacing:4) {
            Text(L("Clock input check")).font(.headline)
            VStack(alignment:.leading,spacing:8) {
                Picker(L("Test source"),selection:$rx.clockSource) {
                    Text(verbatim:"PXI_Clk10").tag(ClockCheck.Source.pxi10)
                    Text(L("CLK IN · 10 MHz reference")).tag(ClockCheck.Source.clk10)
                    Text(L("CLK IN · sample clock")).tag(ClockCheck.Source.sample)
                }.accessibilityIdentifier("desk.liveRef.clockSource")
                if rx.clockSource == .sample {
                    HStack {
                        TextField(L("Input frequency (Hz)"),text:$rx.clockHz)
                            .textFieldStyle(.roundedBorder).font(mono(13))
                            .accessibilityLabel(L("Input frequency (Hz)"))
                            .accessibilityIdentifier("desk.liveRef.clockHz")
                        Text(verbatim:"Hz").foregroundStyle(DeskColor.muted)
                    }
                    if let request=rx.clockRequest {
                        Text(verbatim:String(format:"%.10g MHz",Double(request.hz)/1e6))
                            .font(mono(12,.semibold)).foregroundStyle(DeskColor.muted)
                    } else {
                        Text(L("Enter a whole number of hertz from 1250000000 to 2500000000."))
                            .foregroundStyle(DeskColor.amber).font(.caption)
                    }
                    Text(verbatim:"1.25–2.5 GHz · −10…+16 dBm · AC · 50 Ω")
                        .foregroundStyle(rx.clockRequest==nil ? DeskColor.amber:DeskColor.muted)
                        .font(.caption)
                } else if rx.clockSource == .clk10 {
                    Text(verbatim:"10 MHz ±25 ppm · 0.2–4 Vpp · AC · 50 Ω")
                        .foregroundStyle(DeskColor.muted).font(.caption)
                }
                Text(L("Check and restore returns to PXI_Clk10. Normal and Single use the backplane."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                if rx.clockSource != .pxi10 {
                    Text(L("Use a compatible external source. Do not connect CLK OUT directly to CLK IN."))
                        .foregroundStyle(DeskColor.amber).font(.caption)
                }
                if rx.io.drives {
                    Text(L("Turn off the PFI event and CLK OUT for acquisition first."))
                        .foregroundStyle(DeskColor.amber).font(.caption)
                }
                Button(L("Check and restore")) {rx.checkClock(console)}
                    .accessibilityIdentifier("desk.liveRef.clockCheck")
                    .disabled(rx.clockRequest==nil || rx.io.drives || console.reserved.contains(rx.id) ||
                              row?.liveRefAvailable != true)
                if let c=rx.clockReport,c.request==rx.clockRequest {
                    Text(verbatim:clockVerdict(c))
                        .foregroundStyle(c.result == .verified ? DeskColor.muted:DeskColor.amber)
                        .font(.caption.bold().monospacedDigit())
                    Text(L("Last check · PXI_Clk10 restored"))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                    if row?.supportsLiveClock==true,c.request.source != .pxi10 {
                        if c.canArm {
                            let dt=1e6/Double(c.request.rate)
                            Text(L("Before {0} µs · After {1} µs",
                                   String(format:"%.4f",Double(rx.settings.visibleBefore)*dt),
                                   String(format:"%.4f",Double(rx.points-rx.settings.visibleBefore)*dt)))
                                .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                            Button(L("Single with CLK IN")) {rx.start(console,once:true,clock:c.request)}
                                .accessibilityIdentifier("desk.liveRef.clockSingle")
                                .disabled(rx.clockedSettings==nil || console.reserved.contains(rx.id) ||
                                          row?.liveRefAvailable != true)
                            Text(L("Use CH 0 or CH 1, one edge, no filters or outputs. Arm once for up to 4 s and restore PXI_Clk10."))
                                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                        } else if c.result == .verified {
                            Text(L("CLK IN did not pass the frequency and lock checks"))
                                .font(.caption).foregroundStyle(DeskColor.amber)
                        }
                    }
                }
            }.padding(.top,6)
        }.disabled(rx.running)
    }
    private var width:some View {
        VStack(alignment:.leading,spacing:5) {
            Text(L("Reset hysteresis")).font(.subheadline)
            Picker(L("Reset hysteresis"),selection:Binding(get:{rx.hysteresis},set:{rx.selectWidth($0)})) {
                ForEach(InputHysteresis.allCases,id:\.rawValue) {h in
                    Text(verbatim:h == .automatic ? L("Auto"):"\(h.percent)%").tag(h)
                }
            }
            .labelsHidden().pickerStyle(.segmented)
            .accessibilityIdentifier("desk.liveRef.hysteresis")
            Text(L("{0} mV requested plus calibrated margin. Only the reset threshold moves.",
                   (rx.hysteresis == .automatic ? 25:rx.hysteresis.percent*10)*(rx.deepMode ? 1:rx.io.levelScale)))
                .font(.caption).foregroundStyle(DeskColor.muted)
            if let notice=rx.widthNotice {
                Text(verbatim:notice).font(.caption).foregroundStyle(DeskColor.amber)
            }
        }
    }
    @ViewBuilder private var thermalPanel:some View {
        let window=rx.calibrationReport?.temperature
        VStack(alignment:.leading,spacing:4) {
            Button(L("Read board temperature")) {rx.readTemperature(console)}
                .accessibilityIdentifier("desk.liveRef.temperature")
                .disabled(rx.running || rx.io.drives || console.reserved.contains(rx.id) || row?.liveRefAvailable != true)
                .help(L("One reading on the idle module. No polling during acquisition."))
            if let a=window?.start.celsius,let b=window?.end.celsius {
                Text(L("At calibration · {0} → {1} °C",a,b))
                if abs(b-a)>3 {
                    Text(L("Temperature changed during calibration. Allow more warm-up time."))
                        .foregroundStyle(DeskColor.amber)
                }
            } else if window != nil {
                Text(L("Calibration temperature unavailable")).foregroundStyle(DeskColor.muted)
            }
            if let measured=rx.temperatureReport {
                if let c=measured.celsius {
                    Text(L("Last manual reading · {0} °C",c))
                    if let delta=window?.delta(measured),abs(delta)>3 {
                        Text(L("Changed by {0} °C since calibration. Check the setup and recalibrate.",abs(delta)))
                            .foregroundStyle(DeskColor.amber)
                    }
                } else {
                    Text(L("No confirmed temperature reading")).foregroundStyle(DeskColor.muted)
                }
            }
        }
        .font(.caption.monospacedDigit())
    }
    private func balanceTitle(_ state:ADCBalance.State)->String {
        switch state {
        case .absent:return L("Internal sine not confirmed on all four cores")
        case .clipped:return L("ADC burst clipped · no core map requested")
        case .mapMissing:return L("Core to DMA mapping inconclusive")
        case .inconsistent:return L("Gain or phase not repeatable")
        case .repeatable:return L("Both ADC pairs passed the repeatability check")
        }
    }
    @ViewBuilder private var balancePanel:some View {
        Divider()
        if let n=rx.balanceStep {
            if n<0 {ProgressView().controlSize(.small)}
            else {ProgressView(value:Double(n),total:Double(PXIeADCMapSteps))}
            Text(rx.status).font(.caption).foregroundStyle(DeskColor.amber)
            Text(L("Keep all cables disconnected until restoration finishes."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        } else {
            Button(L("Check ADC gain and phase…")) {confirmingBalance=true}
                .accessibilityIdentifier("desk.liveRef.balance")
                .disabled(rx.running || rx.io.drives || rx.outputUncertain || console.reserved.contains(rx.id) ||
                          row?.liveRefAvailable != true || row?.supportsADCBalance != true)
                .alert(L("Check the four ADC cores on {0}?",rx.id.label),isPresented:$confirmingBalance) {
                    Button(L("Cancel"),role:.cancel) {}
                    Button(L("All cables removed · check ADCs")) {rx.checkBalance(console)}
                } message:{
                    Text(L("Disconnect all cables from this module. Both inputs temporarily switch to 50 Ω. If the internal sine passes, 16 offset checks identify the cores. Settings are restored after each test. No calibration values are saved."))
                }
            if let report=rx.balanceReport {
                Text(balanceTitle(report.state)).font(.caption.bold())
                    .foregroundStyle(report.state == .repeatable ? DeskColor.accent:DeskColor.amber)
                if report.state == .repeatable {
                    ForEach(report.channels,id:\.channel) {p in
                        if let g=p.dmaOddOverEven,let ps=p.dmaOddMinusEvenPS {
                            Text(verbatim:String(format:"CH %d    ×%.5f    %+.2f ps",p.channel,g,ps))
                                .font(mono(12)).textSelection(.enabled)
                        }
                    }
                    Text(L("Odd/even gain and odd minus even delay at the internal sine frequency. Diagnostic only."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                }
            }
        }
    }
    @ViewBuilder private var selfCalibration:some View {
        Text(L("Board calibration")).font(.headline)
        if let step=rx.boardStep {
            ProgressView(value:Double(step),total:Double(NativeBoardCalibration.count(rx.io.bandMHz)))
            Text(step<LiveRefDC.count ? L("Checking ADC pairs") : L("Checking all four trigger directions"))
                .font(.caption).foregroundStyle(DeskColor.muted)
        } else {
            if row?.supportsTemperature==true {thermalPanel}
            Button(L("Self-calibrate this module…")) {confirmingSelfCal=true}
                .accessibilityIdentifier("desk.liveRef.selfCal")
                .disabled(rx.running || rx.io.drives || console.reserved.contains(rx.id) || row?.liveRefAvailable != true)
                .alert(L("Self-calibrate {0} at {1} MHz?",rx.id.label,rx.io.bandwidth),isPresented:$confirmingSelfCal) {
                    Button(L("Cancel"),role:.cancel) {}
                    Button(L("Cables disconnected · calibrate")) {rx.selfCalibrate(console)}
                } message:{
                    Text(L("Warm up the module, then disconnect all cables from it. This measures five internal DC levels and all four trigger directions. Verified adjustments apply to new records on this connection only. The factory table and stored waveforms stay unchanged."))
                }
            if let cal=rx.adc {
                Text(L("DC check · 1 Vpp · {0} MHz · this connection",cal.bandwidthMHz))
                    .font(.caption.bold()).foregroundStyle(DeskColor.muted)
                ForEach(cal.fits,id:\.input) {fit in
                    Text(verbatim:String(format:"CH %d   %.3f → %.3f mV",fit.input,fit.beforeMV,fit.afterMV)
                         + "  ·  " + (fit.apply ? L("Verified"):L("Raw ADC")))
                        .font(.caption.monospacedDigit())
                        .help(L("RMS mismatch of even and odd samples at five independent test levels. This does not certify absolute voltage accuracy."))
                }
            }
        }
    }
    @ViewBuilder private var correctionSwitch:some View {
        if let c=rx.correction {
            if let lead=c.measurementLeadPS {
                Text(L("Internal step measured {0} ns before REF",String(format:"%.2f",Double(lead)/1000)))
                    .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                    .help(L("Applies only to the calibration step. Waveform and trigger times stay unchanged."))
            }
            let label=c.exactStep.map {L("{0} correction · {1} mV only",rx.source.label,$0*5/2)} ??
                L("{0} correction · ±40 mV",rx.source.label)
            Toggle(label,isOn:$rx.useCorrection)
                .disabled(!c.covers(rx.steps))
                .accessibilityIdentifier("desk.liveRef.correct")
            if rx.corrected {
                Text(L("Set {0} mV · worst median error {1} mV",
                       String(format:"%+.1f",rx.settings.programmedMV),
                       String(format:"%.2f",c.maximumMedianErrorMV)))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else {
                Text(L("Using the factory table. Return to ±40 mV to enable correction."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
        }
    }
    @ViewBuilder private var exactAlignment:some View {
        if LiveRefAlignment.canCheck(rx.steps,rx.source,rx.io.bandMHz) {
            Button(L("Calibrate only {0} mV…",rx.steps*5/2)) {exactRequest=rx.settings}
                .font(.caption).disabled(!canStart || rx.io.drives)
                .accessibilityIdentifier("desk.liveRef.calibrateLevel")
                .alert(L("Check the selected trigger level?"),
                       isPresented:Binding(get:{exactRequest != nil},set:{if !$0 {exactRequest=nil}}),
                       presenting:exactRequest) {s in
                    Button(L("Cancel"),role:.cancel) {}
                    Button(L("Cables disconnected · calibrate")) {
                        if s==rx.settings {rx.calibrate(console,exactStep:s.steps)}
                    }
                } message:{s in
                    Text(L("Disconnect all cables from {0}. Test {1} at {2} mV and {3} MHz with 42 new internal steps. Only this level can use the result. PFI stays off.",s.id.label,s.source.label,s.steps*5/2,s.io.bandwidth))
                }
        } else if LiveRefAlignment.Timing.applies(rx.source,rx.io.bandMHz) {
            Text(L("To check a single level, select −40, −20, 0, +20 or +40 mV in Trigger."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
    }
    @ViewBuilder private var alignment:some View {
        correctionSwitch
        exactAlignment
        Button(L("Calibrate {0} with cables disconnected…",rx.source.label)) {confirmingAlignment=true}
            .font(.caption).disabled(!canStart || rx.io.drives)
            .accessibilityIdentifier("desk.liveRef.calibrate")
            .alert(L("Calibrate {0} {1} at {2} MHz?",rx.id.label,rx.source.label,rx.io.bandwidth),isPresented:$confirmingAlignment) {
                Button(L("Cancel"),role:.cancel) {}
                Button(L("Cables disconnected · calibrate")) {rx.calibrate(console)}
            } message:{
                Text(L("Disconnect all cables on this module. This runs {0} internal offset steps. Only verified settings for this connection are saved. PFI stays off. This does not verify external voltage accuracy.",LiveRefAlignment.count(rx.source,rx.io.bandMHz)))
            }
    }
    private var recordReady:Bool {
        guard row?.adcCheckNotice==nil else {return false}
        if !rx.deepMode {return canStart && (!bufferMode || rx.listenerID==nil)}
        return bufferReady && row?.deepBuffer==true && row?.liveRefAvailable==true &&
            pointChoices.contains(rx.deepPoints) && rx.deepRequest.isDeepArm &&
            !console.reserved.contains(rx.id) && rx.listenerID==nil
    }
    private func startRecord(once:Bool) {
        guard recordReady else {return}
        if rx.deepMode {rx.startDeep(console,once:once)}
        else {rx.start(console,once:once,oneEdge:bufferMode)}
    }
    @ViewBuilder private var actions:some View {
        if rx.running {
            Button {rx.halt()} label:{
                Label(console.liveSources.values.contains(rx.id) ? L("Stop both modules"):L("Stop"),systemImage:"stop.fill")
            }
                .buttonStyle(.borderedProminent).tint(.red).disabled(rx.stopping)
                .keyboardShortcut(.space,modifiers:[]).controlSize(.regular)
                .accessibilityIdentifier("desk.liveRef.stop")
        } else if bufferMode {
            Button {startRecord(once:true)} label:{
                Label(L("Start capture"),systemImage:"play.fill")
            }.buttonStyle(Chip(color:DeskColor.accent,active:true)).keyboardShortcut(.space,modifiers:[])
                .disabled(!recordReady)
                .accessibilityIdentifier("desk.startBuffer")
        } else {
            HStack {
                Button {startRecord(once:false)} label:{
                    Label(L("Continuous"),systemImage:"play.fill")
                }.keyboardShortcut(.space,modifiers:[])
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("desk.liveRef.run")
                    .help(rx.dual ? L("Rearm after each complete pair."):L("Rearm after each edge. Hold the last trace while waiting."))
                Button(L("Single")) {startRecord(once:true)}
                    .help(rx.dual ? L("Wait for one complete pair, then stop."):L("Wait for one verified edge, then stop."))
                    .accessibilityIdentifier("desk.liveRef.single")
            }.controlSize(.regular).disabled(!recordReady)
        }
    }
    @ViewBuilder private func duration(_ label:String,_ values:LiveBusHistory.Durations,_ hint:String)->some View {
        if let result=values.stats {
            VStack(alignment:.leading,spacing:2) {
                Text(L("{0} · {1} ms",label,String(format:"%.2f",Double(result.last)/1000)))
                if result.count>1 {
                    Text(L("Last {0} · median {1} · P95 {2} ms",result.count,
                           String(format:"%.2f",result.median/1000),String(format:"%.2f",Double(result.p95)/1000)))
                        .foregroundStyle(DeskColor.muted)
                }
            }
            .font(.caption.monospacedDigit()).fixedSize(horizontal:false,vertical:true).help(hint)
        }
    }
    private var display:some View {
        VStack(alignment:.leading,spacing:8) {
            if !simpleTrigger {Text(L("Display")).font(.headline)}
            if rx.busHistory != nil {
            Picker(L("Time zoom"),selection:$rx.zoom) {
                ForEach([1,4,16,64,256],id:\.self) {n in Text(verbatim:"\(n)×").tag(n)}
            }
            Picker(L("Vertical span"),selection:$rx.span) {
                ForEach([1000,500,250,100,50,20],id:\.self) {n in Text(verbatim:"\(n) mV").tag(n)}
            }
            }
            if let shared=rx.busHistory {
                Picker(L("Receiver time axis"),selection:$rx.timeAxis) {
                    Text(L("Local hardware REF")).tag(LiveBusTiming.Axis.local)
                    Text(L("Relative to first pair")).tag(LiveBusTiming.Axis.relative)
                    if shared.clock != nil || rx.timeAxis == .backplane {
                        Text(L("Backplane reference")).tag(LiveBusTiming.Axis.backplane)
                            .disabled(shared.clock==nil)
                    }
                    if shared.calibration != nil || rx.timeAxis == .common {
                        Text(L("Common point · cycle 0")).tag(LiveBusTiming.Axis.common)
                            .disabled(shared.calibration==nil)
                    }
                }
                .accessibilityIdentifier("desk.liveRef.receiverTime")
                Text(L("{0} tick changes in {1} intervals",shared.tickChanges,shared.comparisons))
                    .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                if shared.clock != nil && shared.source.hits>0 {
                    Text(L("Backplane timing · {0}/{1} segments",shared.alignedSegments,shared.source.hits))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(shared.alignedSegments==shared.source.hits ? DeskColor.muted:DeskColor.amber)
                }
                if rx.timingShift != nil {
                    Text(L("Hover over either trace to compare the nearest samples. Each time is the sample time."))
                        .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                }
                duration(L("Both records ready"),shared.deliveredUS,
                         L("From source completion detection until both drivers publish the verified records."))
                duration(L("Rearm after hit"),shared.rearmUS,
                         L("From source completion detection to the next source arm, including both cards."))
                if !shared.listenerIdleUS.samples.isEmpty {
                    duration(L("Rearm after idle"),shared.listenerIdleUS,
                             L("From listener expiry detection to the next source arm. Excludes incomplete groups and stops."))
                    DisclosureGroup(L("Idle handoff")) {
                        duration(L("Source response"),shared.closeUS,
                                 L("From the verified listener receipt to source stop detection."))
                        duration(L("Source rearm"),shared.idleUS,
                                 L("From source stop detection to the next source arm."))
                    }
                    .font(.caption)
                    .accessibilityIdentifier("desk.liveRef.idleHandoff")
                }
                if shared.passiveGate {
                    Text(shared.releaseSkewUS.map {L("Paired DMA · last release gap {0} µs",$0)} ??
                         L("Paired DMA · waiting for a complete pair"))
                        .help(L("The driver waits until both readers have stopped. Release time is independent of sampling phase."))
                        .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                }
                if shared.readouts>0 {
                    Text(L("DMA progress overlap · {0}/{1}",shared.overlapping,shared.readouts))
                        .help(L("Pairs with overlapping byte-count progress on both cards. A short read can finish between polls."))
                        .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                }
                if let timing=rx.presentation?.timing {
                    if !timing.fineInRange {
                        Text(L("Source TDC outside the calibration table. Only local time and coarse ticks are available."))
                            .foregroundStyle(DeskColor.amber).font(.caption)
                    } else if !timing.firstFineInRange {
                        Text(L("The first TDC code was outside the calibration table. Relative time is unavailable."))
                            .foregroundStyle(DeskColor.amber).font(.caption)
                    }
                    if let ps=timing.relativePS {
                        Text(L("Since first pair · {0} ticks · {1} ns",timing.deltaTicks,String(format:"%+.3f",ps/1000)))
                            .font(.caption.monospacedDigit())
                    }
                    if let ps=timing.backplanePS {
                        Text(L("Backplane REF offset · {0} ns",String(format:"%+.3f",ps/1000)))
                            .font(.caption.monospacedDigit())
                    }
                    if rx.timeAxis != .local && rx.timingShift==nil {
                        Text(L("Timing check unavailable. Showing local REF.")).foregroundStyle(DeskColor.amber).font(.caption)
                    }
                }
                if rx.timeAxis == .relative {
                    Text(L("Only changes since the first paired event are removed. The initial delay is unknown."))
                        .foregroundStyle(DeskColor.amber).font(.caption).fixedSize(horizontal:false,vertical:true)
                } else if rx.timeAxis == .backplane {
                    Text(L("From the common internal pulse and sender TDC. Includes routing delays. Analog inputs and probes are uncalibrated."))
                        .foregroundStyle(DeskColor.amber).font(.caption).fixedSize(horizontal:false,vertical:true)
                } else if rx.timeAxis == .common {
                    Text(L("Uses the shortest pilot cycle on TX CH 0 and RX CH 1, including probe delay. The other channels were not calibrated."))
                        .foregroundStyle(DeskColor.amber).font(.caption).fixedSize(horizontal:false,vertical:true)
                }
            }
            if (rx.showing?.settings.io.divider ?? rx.io.divider)==1 {
            Toggle(L("Interleaved ADC correction"),isOn:$rx.compensateADC)
                .accessibilityIdentifier("desk.liveRef.interleave")
                .help(L("Estimate gain, offset and timing skew on each trace. Apply only if independent samples improve. Raw samples are retained."))
            if rx.compensateADC && rx.showing?.settings.io.clockInput==nil {
                Toggle(L("Use two prior frames for weak clocks"),isOn:$rx.usePrevious)
                    .accessibilityIdentifier("desk.liveRef.prior2")
                    .help(L("Only after a single-frame fit fails. Same input, same segment and three consecutive arms within one second. The current frame must verify the correction."))
            }
            }
            if let view=rx.preview,let q=view.frame.settings.io.clockInput {
                Text(verbatim:String(format:"CLK IN  ·  %.6g GS/s",Double(q.rate)/1e9))
                    .font(.caption.monospacedDigit())
                if rx.compensateADC,q.rate != 2_500_000_000 {
                    Text(L("Interleaving correction uses this recording’s sample clock. The internal DC check is disabled."))
                        .foregroundStyle(DeskColor.muted).font(.caption)
                }
            }
            if rx.compensateADC,let preview=rx.preview,preview.enabled {
                ForEach(0...1,id:\.self) {i in
                    Text(verbatim:"CH \(i)   "+fitSummary(preview.tracks[i]))
                        .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.trace("A\(i)"))
                        .fixedSize(horizontal:false,vertical:true)
                }
                if preview.tracks.contains(where:{$0.fit != nil}) {
                    Text(L("Corrected traces omit 80 samples per end. CSV includes all raw samples."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                }
            }
        }
    }
    private func fitSummary(_ track:LiveRefDisplay.Track)->String {
        if let dc=track.dc {
            return L("DC self-cal · {0}% · {1} mV",String(format:"%+.2f",(dc.ratio-1)*100),
                     String(format:"%+.2f",dc.offsetMV))
        }
        if let fit=track.fit {
            let part=String(format:"%+.2f%%   %+.1f ps   %.1f dB",
                            (fit.pair.oddOverEven-1)*100,fit.pair.skewPS,fit.reductionDB)
            if let f=fit.frequencyHz {
                let tone=L("Tone at {0} MHz",String(format:"%.3f",f*1e-6))
                return part+"\n"+tone+(track.usedPrevious ? " · "+L("Fit from two prior frames"):"")
            }
            return part
        }
        switch track.reason {
        case .clipped:return L("Raw · near clipping")
        case .weak:return L("Raw · insufficient signal")
        case .inconsistent:return L("Raw · inconsistent fit")
        default:return L("Raw · no verified improvement")
        }
    }
    private var playback:some View {
        VStack(alignment:.leading,spacing:6) {
            Text(L("RAM · {0} of 32",rx.history.frames.count)).foregroundStyle(DeskColor.muted)
            if let view=rx.preview {
                let frame=view.frame
                Text(verbatim:"#\(frame.label)").font(mono(12))
                if let pair=frame.pair {
                    Text(verbatim:String(format:"Δ REF %.3f µs",pair.spacingNS/1000)).font(mono(11))
                        .help(L("First REF to second START {0} µs. Pretrigger fill follows.",
                                String(format:"%.3f",Double(pair.restartTicks)*0.0064)))
                }
                if let level=view.measuredAtRef {
                    Text(verbatim:String(format:"REF %+.1f mV",level)).font(mono(11))
                        .help(L("Measured at the hardware timestamp. The calibrated trip setting can differ."))
                }
                if rx.history.frames.count>1 {
                    let list=rx.history.frames
                    Slider(value:Binding(get:{Double(list.firstIndex(where:{$0.id==frame.id}) ?? 0)},
                                         set:{rx.position=list[min(max(0,Int($0)),list.count-1)].id}),
                           in:0...Double(list.count-1),step:1)
                        .disabled(rx.running).accessibilityLabel(L("Trigger history"))
                }
            }
            Button {rx.save()} label:{
                Label(L("Export CSV…"),systemImage:"square.and.arrow.up")
                    .foregroundStyle(rx.canExport ? DeskColor.accent:DeskColor.muted)
                    .padding(.horizontal,10).frame(height:26)
                    .background(DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
            }
                .buttonStyle(.plain).disabled(!rx.canExport)
                .help(rx.presentation?.listener != nil ?
                      L("Export four channels with separate time and correction columns for each module."):
                      L("CSV preserves both raw channels and adds verified corrections in separate columns."))
        }.lineLimit(1)
    }
    private var readings:some View {
        VStack(alignment:.leading,spacing:4) {
            if let f=rx.history.latest {
                Text(verbatim:"\(rx.id.label) · \(f.settings.io.label(f.settings.input)) \(f.settings.rising ? "↑":"↓")")
                    .foregroundStyle(DeskColor.trace("A\(f.settings.input)"))
                if f.settings.io.source == .pfi0Fine {
                    Text(verbatim:"TTL · TDC")
                } else if f.settings.io.digital {
                    Text(verbatim:"TTL · 6.4 ns")
                } else if f.settings.correction != nil {
                    Text(L("Estimated trip {0} mV",String(format:"%.2f",f.estimatedTripMV)))
                        .help(L("Internal step estimate. Table trip {0} mV. Rearm uses the table value.",
                                String(format:"%.2f",f.activeMV)))
                } else {
                    Text(L("Trip {0} mV",String(format:"%.2f",f.activeMV)))
                        .help(L("Comparator setting from the module calibration table."))
                }
                if !f.settings.io.digital && f.settings.io.reject == .off {
                    Text(L("Rearm {0} mV",String(format:"%.2f",f.rearmMV)))
                }
                if let gap=rx.history.lastGapUS {
                    Text(L("Rearm gap {0} ms",String(format:"%.2f",Double(gap)*0.001)))
                        .help(L("From the last completion poll to the next ARM, including readout. Trigger detection and pretrigger fill take additional time."))
                }
                if let fraction=rx.history.waitingRatio {
                    Text(L("Waiting {0}%",String(format:"%.1f",100*fraction)))
                        .help(L("Share of elapsed time in hardware waits, for completed arms only."))
                }
                if let last=rx.history.frames.last?.cycle {
                    Text(L("Readout {0} ms",String(format:"%.2f",Double(last.readoutUS)*0.001)))
                        .help(L("Time to read and verify both inputs for the most recent event."))
                } else {
                    Text(L("Last wait {0} ms",String(format:"%.2f",Double(f.waitUS)*0.001)))
                }
            } else {
                Text(L("Only verified events update the plot. No automatic disk recording."))
            }
        }.font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
    }
}

/// Preserve narrow extrema when a display column covers many samples.
/// Horizontal coordinates use the actual TDC fraction, never a software edge search.
struct LiveRefScope:View {
    let display:LiveRefDisplay?
    private var frame:LiveRefFrame? {display?.frame}
    let setup:LiveRefSettings
    let zoom,span:Int
    let waiting:Bool
    var progress:DeepBuffer.Progress?=nil
    private var emptyText:String {
        switch progress {
        case .reading: return L("Reading onboard memory")
        case .checking: return L("Verifying saved data")
        default: return waiting ? L("Waiting for a hardware edge"):L("No trigger records yet")
        }
    }
    var offsetPS:Double?=nil
    var mode:LiveBusTiming.Axis = .local
    var leader:LiveRefAxis?=nil
    var shared:Binding<LiveRefCursor>?=nil
    var peer:FleetBinding?=nil
    @State private var local=LiveRefCursor()
    private var pointer:Binding<LiveRefCursor> {shared ?? $local}
    private var cursor:Double? {pointer.wrappedValue.position(on:source.id,pairedWith:peer)}
    private func hover(_ x:Double?) {
        var p=pointer.wrappedValue
        p.hover(on:source.id,peer:peer,at:x)
        if p != pointer.wrappedValue {pointer.wrappedValue=p}
    }
    private var source:LiveRefSettings {frame?.settings ?? setup}
    private var axis:LiveRefAxis {LiveRefAxis(setup,frame:frame,zoom:zoom,offsetPS:offsetPS,leader:leader)}
    private var width:Double {axis.width}
    private var center:Double {span==1000 || source.io.source != .local ? 0:source.levelMV}

    var body:some View {
        VStack(spacing:8) {
            HStack(spacing:14) {
                if let bus=source.io.bus {
                    Text(verbatim:source.id.label+" · "+(bus == .listener ? "PXI_Trig0":source.io.label(source.input)))
                        .font(mono(11,.semibold))
                }
                ForEach(0..<2,id:\.self) {input in
                    Text(verbatim:"CH \(input)").font(mono(12,.semibold)).foregroundStyle(DeskColor.trace("A\(input)"))
                }
                if let frame,let display,let cursor,let i=axis.visibleSample(cursor,count:frame.points) {
                    let levels=display.tracks.map {$0.value(i).map {String(format:"%+.2f",$0)} ?? "—"}
                    Text(verbatim:String(format:"%+.3f ns   ",axis.tickNS(i))+levels.joined(separator:"  /  ")+" mV")
                        .font(mono(11))
                } else if frame != nil,cursor != nil {
                    Text(L("Outside this record")).font(mono(11)).foregroundStyle(DeskColor.muted)
                } else if let frame {
                    Text(verbatim:"REF \(frame.reference)").font(mono(11)).foregroundStyle(DeskColor.muted)
                }
                Spacer()
                if let offsetPS {
                    let dt=String(format:"%+.3f",offsetPS/1000)
                    Text(mode == .relative ? L("Relative · {0} ns",dt):
                        mode == .backplane ? L("Backplane · {0} ns",dt):L("Common point · {0} ns",dt))
                        .foregroundStyle(DeskColor.accent).font(mono(10))
                } else if frame != nil && mode != .local {
                    Text(L("Local time only")).foregroundStyle(DeskColor.amber).font(mono(10))
                }
                if let q=source.io.clockInput {
                    Text(verbatim:String(format:"CLK IN  %.6g GS/s",Double(q.rate)/1e9)).font(mono(11))
                }
                Text(verbatim:String(format:"%.2f ns/div   %.1f mV/div",width*axis.sampleNS/10,Double(span)/8))
                    .font(mono(11)).foregroundStyle(DeskColor.muted)
            }.lineLimit(1)
            GeometryReader {bounds in
                Canvas {context,size in draw(&context,size)}
                    .contentShape(Rectangle())
                    .onContinuousHover {phase in
                        if case let .active(p)=phase,bounds.size.width>64 {
                            hover((p.x-52)/(bounds.size.width-64))
                        } else {hover(nil)}
                    }
                    .onDisappear {hover(nil)}
            }
            .background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
            .overlay(RoundedRectangle(cornerRadius:9).stroke(DeskColor.line))
        }
    }

    private func draw(_ context:inout GraphicsContext,_ size:CGSize) {
        let w=size.width-64,h=size.height-50
        guard w>40,h>40 else {return}
        context.translateBy(x:52,y:19)
        func line(_ a:CGPoint,_ b:CGPoint,_ color:Color,_ dash:[CGFloat]=[]) {
            var path=Path()
            path.move(to:a);path.addLine(to:b)
            context.stroke(path,with:.color(color),style:StrokeStyle(lineWidth:1,dash:dash))
        }
        func text(_ label:String,_ point:CGPoint,_ anchor:UnitPoint = .center) {
            context.draw(Text(verbatim:label).font(mono(10)).foregroundColor(DeskColor.muted),at:point,anchor:anchor)
        }
        func y(_ value:Double) -> Double {h*(0.5-(value-center)/Double(span))}
        for i in 0...8 {
            let row=h*Double(i)/8
            line(CGPoint(x:0,y:row),CGPoint(x:w,y:row),DeskColor.line)
            if i%2==0 {
                let value=center+Double(4-i)*Double(span)/8
                text(SenseChoice.text(mv:value),CGPoint(x:-6,y:row),.trailing)
            }
        }
        let reference=axis.marker*w
        for i in 0...10 {
            let column=w*Double(i)/10
            line(CGPoint(x:column,y:0),CGPoint(x:column,y:h),DeskColor.line)
            if i%2==0 && abs(column-reference)>max(48,w*0.075) {
                let ns=axis.timeNS(Double(i)/10)
                let label=String(format:width>=1000 ? "%+.1f":"%+.2f",ns)
                text(label,CGPoint(x:column,y:h+15),i==0 ? .leading:i==10 ? .trailing:.center)
            }
        }
        text("0 ns",CGPoint(x:reference,y:h+15))
        if source.io.localComparator {
            let trip=y(frame?.estimatedTripMV ?? source.levelMV)
            line(CGPoint(x:0,y:trip),CGPoint(x:w,y:trip),DeskColor.trace("A\(source.input)").opacity(0.68),[5,5])
        }
        line(CGPoint(x:reference,y:0),CGPoint(x:reference,y:h),DeskColor.accent.opacity(0.72),[3,4])
        var marker=Path()
        marker.move(to:CGPoint(x:reference-5,y:-8));marker.addLine(to:CGPoint(x:reference+5,y:-8))
        marker.addLine(to:CGPoint(x:reference,y:0));marker.closeSubpath()
        context.fill(marker,with:.color(DeskColor.accent))
        guard let display else {
            context.draw(Text(emptyText).font(.headline).foregroundColor(DeskColor.muted),
                         at:CGPoint(x:w/2,y:h*0.29))
            return
        }
        context.clip(to:Path(CGRect(x:0,y:0,width:w,height:h)))
        let left=axis.left
        let pixels=max(2,Int(w))
        for input in [1-source.input,source.input] {
            let values=display.tracks[input].mv
            var path=Path()
            func point(_ i:Int) {
                let p=CGPoint(x:(Double(i)-left)*w/width,y:y(values[i]))
                if path.isEmpty {path.move(to:p)} else {path.addLine(to:p)}
            }
            if width<=Double(2*pixels) {
                let first=max(values.startIndex,Int(floor(left))),last=min(values.endIndex-1,Int(ceil(left+width)))
                guard first<=last else {continue}
                for i in first...last {point(i)}
            } else {
                for x in 0..<pixels {
                    let i=max(values.startIndex,Int(ceil(left+width*Double(x)/Double(pixels))))
                    let end=min(values.endIndex,Int(ceil(left+width*Double(x+1)/Double(pixels))))
                    guard i<end else {continue}
                    var low=i,high=i
                    for j in (i+1)..<end {
                        if values[j]<values[low] {low=j}
                        if values[j]>values[high] {high=j}
                    }
                    point(min(low,high))
                    if low != high {point(max(low,high))}
                }
            }
            context.stroke(path,with:.color(DeskColor.trace("A\(input)")),lineWidth:1.15)
        }
        if let cursor {line(CGPoint(x:cursor*w,y:0),CGPoint(x:cursor*w,y:h),.white.opacity(0.6))}
    }
}
#endif
