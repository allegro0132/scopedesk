#if os(macOS)
import AppKit
#endif
import SwiftUI
import UniformTypeIdentifiers

// Each scale is absolute relative to the first pinch event. Rounding a
// sample index at every trackpad event would gradually move the anchor.
struct TimeZoomMotion {
    let origin:ScopeViewport
    let anchor:Double
    let triggerAnchor:Double?
    let centered:Bool
    let pan:Double?
    private var from=0.0,to=0.0,start=0.0
    static let duration=0.09

    init(origin:ScopeViewport,anchor:Double,triggerAnchor:Double?,centered:Bool,pan:Double?) {
        self.origin=origin
        self.anchor=anchor
        self.triggerAnchor=triggerAnchor
        self.centered=centered
        self.pan=pan
    }
    func view(_ scale:Double)->ScopeViewport {
        var view=origin
        let align=triggerAnchor != nil && (centered || scale<1)
        view.magnify(scale,anchor:align ? (triggerAnchor ?? anchor):anchor)
        if align,let pan {view.pan(to:pan)}
        return view
    }
    private func logarithm(at time:Double)->Double {
        let remaining=min(1,max(0,1-(time-start)/Self.duration))
        return to+(from-to)*remaining*remaining*remaining
    }
    mutating func target(_ scale:Double,at time:Double) {
        guard scale.isFinite,scale>0 else {return}
        from=logarithm(at:time)
        to=log(max(1/origin.zoom,min(Double(origin.range.count),scale)))
        start=time
    }
    func settled(at time:Double)->Bool {time>=start+Self.duration}
    func presentation(at time:Double)->ScopeViewport {view(exp(logarithm(at:time)))}
}

@MainActor
final class DeskModel: ObservableObject {
    struct Saved: Identifiable {
        let id = UUID()
        let frame: ScopeFrame
        let serial: Int
    }
    struct Vertical: Equatable {
        var gain = 1.0
        var shift = 0.0
        var baseDivision: Double?
        var center: Double?

        mutating func zoom(delta: Double, division: Double) {
            guard delta.isFinite, delta != 0, division.isFinite, division > 0 else { return }
            // Freeze the scale at the start of manual zoom, even as Live peaks change.
            if baseDivision == nil { baseDivision = division * gain }
            gain = min(8, max(0.25, gain * exp2(delta / 120)))
        }
    }

    @Published var devices = DeskDevices()
    #if os(macOS)
    private(set) var fleet=DeskFleetConsole()
    convenience init(discovery:DeskDiscovery,fleet:DeskFleetConsole) {
        self.init(discovery:discovery)
        self.fleet=fleet
    }
    @Published var showingFleet=false
    var fleetPreferred:Bool {
        guard let status=devices.observation.status,!status.cards.isEmpty else {return false}
        return status.cards.contains {$0.probe["FleetProtocol"]==1}
    }
    private(set) var fleetPage:DeskFleetPage = .devices
    func presentFleet(_ page:DeskFleetPage = .devices) {
        guard !locked,!readingTables else {return}
        #if PXIE_NATIVE_DESK
        guard squareSource==nil,squareLease==nil else {return}
        #endif
        devices.followStartup=false
        playback=nil
        showingLive=false
        fleetPage=page
        showingFleet=true
    }
    func groupFolder(_ url:URL) -> URL? {
        if url.pathExtension.lowercased()=="pxgroup" {return url}
        let folder=url.deletingLastPathComponent()
        return url.lastPathComponent=="index.json" && folder.pathExtension.lowercased()=="pxgroup" ? folder:nil
    }
    func openGroup(_ folder:URL) {
        guard canOpenAcquisitionRecording else {return}
        #if PXIE_NATIVE_DESK
        guard squareSource==nil,squareLease==nil else {error=L("Stop the square wave before opening a group recording.");return}
        #endif
        fleet.open(folder) { [weak self] failure in
            guard let self else {return}
            if let failure {self.error=failure;return}
            self.presentFleet(.recordings)
        }
    }
    func inspectGroup(_ recording:FleetRecording,member:FleetBinding,start:Int,estimate:Bool) {
        inspectModule(recording.plan,member:member) {
            try recording.frame(member,start:start,estimate:estimate)
        }
    }
    func inspectModule(_ plan:FleetPlan,member:FleetBinding,frame:@escaping @Sendable ()throws->ScopeFrame) {
        guard !locked else {return}
        busy=true
        Task {
            defer {busy=false}
            do {
                let value=try await Task.detached(priority:.userInitiated) {
                    try DeskPage(frame())
                }.value
                appliedMath=nil
                lastRequest=nil
                armed=false
                corrected=nil
                install(value)
                plot = .time
                hidden=[]
                primary=value.frame.channels[0]
                secondary=value.frame.channels.dropFirst().first ?? primary
                placeCursors()
                showingLive=false
                showingFleet=false
                #if PXIE_NATIVE_DESK
                hardwareCanvas=false
                scopeGroup.panel=nil
                #endif
                let view=value.frame.metadata.details["moduleGroupView"].flatMap(ScopeFrame.GroupView.init(rawValue:))
                let label=view.map {$0 == .original ? L("Before correction"):
                    ($0 == .tone ? L("Phase within one cycle"):($0 == .interleave ? L("ADC interleaving"):L("After correction")))} ?? member.label
                status=plan.name+" · "+label+" · "+L("Nominal timing")
            } catch {fleet.message=error.scopeDescription}
        }
    }
    #endif
    let discovery: DeskDiscovery
    let streamLibrary:URL?
    @Published var showingStreamMemory=false
    @Published private(set) var memoryRecords=[DeskRAMRecord]()
    @Published var driverCheck=DeskDriverCheck.idle
    var driverLookup:Task<Void,Never>?
    var driverLookupToken:UUID?
    var watchToken: UUID?
    var devicesSleeping = false
    var retiredDeviceEntries = Set<UInt64>()
    var verifyAfterWake:Bool {
        get {devices.rechecking}
        set {if devices.rechecking != newValue { devices.rechecking = newValue }}
    }
    var waitingForDevice:Bool { devicesSleeping || verifyAfterWake || readingTables }
    var requestedScan: Task<Void, Never>?
    var deviceReadToken: DeskDeviceRead?
    var checkAfterDeviceRead = false
    var deviceRead: Task<DeskObservation, Never>?
    var deviceDebounce: Task<Void, Never>?
    @Published var request = DeskRequest() {
        didSet {
            if request.source != oldValue.source {
                devices.followStartup = false
                if request.source != .device { devices.displaying = false }
            }
        }
    }
    @Published var capture = ScopeCaptureSettings()
    @Published private(set) var page: DeskPage {
        didSet {if page.id != oldValue.id {sdStartReport=nil;corrected=nil;phaseReplay=nil}}
    }
    @Published private(set) var sdStartReport:DeskStartReport?

    private func presentStartReport(_ report:DeskStartReport) {
        devices.followStartup=false
        sdDisconnected=false
        confirmSingle=false
        sdStartReport=report
        status=report.status
    }

    func revealPreviousRecording() {
        guard !locked,sdStartReport != nil else {return}
        sdStartReport=nil
        if devices.displaying {returnFromDevices()}
    }

    func configureAfterReport() {
        guard !locked,sdStartReport != nil else {return}
        sdStartReport=nil
        if !devices.displaying {showDevices()}
    }
    // Live owns a rolling buffer or hardware records. Never pin analysis pages
    // in a second recent-frame list, even during DDC or a display hold.
    let keepsRecentFrames:Bool
    @Published private(set) var history: [Saved] = []
    @Published private(set) var serial = 1
    @Published private(set) var running = false {
        didSet { if running { cancelDeviceRead() } else if oldValue { scheduleInventory() } }
    }
    @Published private(set) var busy = false {
        didSet { if busy { cancelDeviceRead() } else if oldValue { scheduleInventory() } }
    }
    @Published var fps = 10
    @Published var recordLimit = 10
    @Published private(set) var recordingFolder: URL?
    @Published private(set) var recorded = 0
    @Published var status = L("Simulator ready")
    @Published var error: String?
    @Published var hardware: InstrumentStatus? {
        didSet {
            if hardware != oldValue {
                devices.resetPositions()
                clearSD200Reports()
            }
        }
    }
    @Published private(set) var sdTicks:[TickReport] = []
    @Published private(set) var sdGateCheck:JointGate?
    @Published private(set) var sdStartCheck:LaunchPair?
    @Published private(set) var sdComparatorChecks:[ComparatorStart]=[]
    @Published private(set) var sdSenses:[SenseReport] = []
    @Published private(set) var sdManuals:[ManualReport] = []
    @Published private(set) var sdInputs:[InputReport] = []
    @Published private(set) var sdReports: [AnalogReport] = []
    @Published private(set) var sdTrims: [TomicTrimReport] = []
    @Published private(set) var sdCalibrationHistory: [CalibrationHistory] = []
    enum TablePreview { case idle, reading, loaded, unavailable }
    @Published private(set) var tablePreview = TablePreview.idle
    private var tableWorker: Task<(tables:[TomicProfile],launch:LaunchPair?),Error>?
    var readingTables:Bool { tableWorker != nil }
    @Published private(set) var sdProfiles: [TomicProfile] = []
    @Published var sdRate:BulkRate? {
        didSet { if sdRate != oldValue { devices.resetPositions() } }
    }
    @Published var sdSeconds = 4 {
        didSet { if sdSeconds != oldValue { sdRate=nil;devices.resetPositions() } }
    }
    @Published private(set) var sdRecording: SD200Recording?
    @Published private(set) var sdOpening:DeskRecordingOpen?
    @Published private(set) var sdFolder: URL?
    @Published private(set) var sdHistory = SD200FastHistory()
    @Published private(set) var sdJointHistory:DeskJointHistory?
    @Published private(set) var sdDuoHistory:DeskDuoHistory?
    @Published private var sdContinuation: SD200Continuation?
    @Published private(set) var sdPage = 1
    var sdPreviewPairs: Bool { sdRecording != nil && frame.metadata.details["layout"] == "candidate01_23" }
    var sdStreamPairs:Bool {
        guard let item=sdRecording,item.supportsStreamPairs,let divisor=item.streamFile?.report.divisor,
              frame.metadata.details["layout"]=="candidate02_13" else {return false}
        return ScopeFrame.streamPairDivisor(for:frame.channels)==divisor
    }
    var sdStreamMean: Int {
        guard sdRecording?.supportsStreamMean == true, frame.metadata.details["layout"]=="streamMean02_13",
              let width=ScopeFrame.streamMeanWidth(for:frame.channels),
              frame.metadata.details["streamMeanGroups"]==String(width) else {return 0}
        return width
    }
    var sdEstimatedMV: Bool { sdRecording != nil && frame.unit == ScopeFrame.estimatedMV }
    var sdTDCOrigin: Bool { sdNominalClock && frame.metadata.details["timeOrigin"]=="analogTDC" }
    var sdNominalClock: Bool { sdRecording != nil && frame.nominalClock }
    @Published private(set) var sdTransfer:DeskTransfer?
    @Published private(set) var sdStreamMonitor:SD200StreamMonitor?
    @Published private(set) var sdFullMonitor:FullReadMonitor?
    @Published private(set) var sdStop: SD200Stop?
    @Published private(set) var sdStopping = false
    var sdStepView:Bool { sdRecording != nil && frame.metadata.details["window"]=="internalStep" }
    @Published var sdShowHardwareTrigger = true
    private var referenceOverlay:(id:UUID,guide:SD200Recording.HardwareGuide)?
    var liveReferenceGuide:SD200Recording.HardwareGuide? {
        referenceOverlay?.id==page.id ? referenceOverlay?.guide:nil
    }
    var sdHardwareGuide:SD200Recording.HardwareGuide? {
        liveReferenceGuide ?? sdRecording?.hardwareGuide(in:frame)
    }
    @Published var sdDisconnected = false {
        didSet { if oldValue && !sdDisconnected { devices.resetInputPaths() } }
    }
    @Published var confirmSingle = false
    @Published var inspector = 0
    @Published var editChannel = "A0"

    @Published var busAcquisition=false
    @Published var decodeGate=DeskGate.record

    func canSelectPlot(_ candidate: DeskPlot) -> Bool {
        if candidate == .logic { return pcmBus == nil || !locked }
        return (!candidate.needsClock || frame.intervalS != nil) &&
               (!candidate.needsPair || channels.count >= 2)
    }

    func stepPlot(forward: Bool) {
        let order = DeskPlot.allCases
        guard let index = order.firstIndex(of: plot) else { return }
        for distance in 1..<order.count {
            let next = order[(index + (forward ? distance : -distance) + order.count) % order.count]
            if canSelectPlot(next) {
                selectPlot(next)
                return
            }
        }
    }

    func selectPlot(_ next:DeskPlot) {
        if next == .logic {
            if pcmBus != nil {returnToLogic()}
            else {plot = .logic}
            busAcquisition=false
            return
        }
        if next.signal || next.meter || next.radio,plot == .time,let previous=signalReturn,
           previous.plot==next,previous.id==page.id,previous.channel==primary,previous.viewport.bounds==timeBounds {
            restoreSignalView()
            return
        }
        plot=next
        inspector=next == .time ? 0:2
    }

    func showAcquisition() {
        if plot == .logic {busAcquisition=true} else {inspector=0}
        devices.jump=DeskDeviceJump(place:.overview)
    }

    @Published var plot = DeskPlot.time {
        didSet {
            if plot != oldValue {
                heldMeter=nil
                if plot == .logic {busAcquisition=false}
            }
        }
    }
    @Published var radio = DeskRadio() {
        didSet { if radio.holdID != oldValue.holdID { lastRFHold = nil } }
    }
    private var lastRFHold: DeskRFHold?
    @Published var xyDensity = false
    @Published var audio = AudioSettings() {
        didSet { if audio != oldValue { audioZoom = nil; audioHarmonic = nil } }
    }
    @Published var audioLogarithmic = true
    @Published var audioHarmonic: Int?
    @Published var audioZoom: ClosedRange<Double>?
    @Published private var inputs = [InputBookmark]()
    private var pcmSource: InputBookmark? { inputs.last?.pcm == true ? inputs.last : nil }
    var pcmBus: LogicBus? { pcmSource?.logic.bus }
    var hasDDC: Bool { inputs.last?.pcm == false }
    var parentVSA: VSASettings? { hasDDC ? inputs.last?.radio.vsa : nil }
    var ddcDepth: Int { inputs.filter { !$0.pcm }.count }
    @Published var logic = LogicOptions() {
        didSet {
            if logic != oldValue { logicPageAnchor = nil; selectedLogicIndex = nil }
        }
    }
    @Published var logicView: ScopeViewport?
    @Published var selectedLogicIndex: Int?
    @Published var logicPageAnchor: (range: Range<Int>, offset: Int)?
    @Published var detection: DeskDetection?
    @Published var detecting = false
    @Published var pwm = PWMSettings() {
        didSet { if pwm != oldValue && plot == .pwm { signalPage = nil } }
    }
    @Published var integrity = IntegritySettings() {
        didSet { if integrity != oldValue && plot == .integrity { signalPage = nil } }
    }
    @Published var dmm = DMMSettings() {
        didSet { if dmm != oldValue && plot == .dmm { signalPage = nil; heldMeter = nil } }
    }
    @Published var counter = CounterSettings() {
        didSet { if counter != oldValue && plot == .counter { signalPage = nil; heldMeter = nil } }
    }
    @Published var heldMeter: MeterHold?
    @Published var meterLog = MeterLog()
    @Published var showMeterHistory = false
    @Published var signalPage: SignalPage?
    @Published var signalReturn: SignalReturn?
    @Published var integrityView = IntegrityView.eye
    @Published var showMaskEvents = false
    @Published var gate = DeskGate.record
    @Published var primary = "A0"
    @Published var secondary = "A1"
    @Published var hidden = Set<String>()
    @Published var vertical = [String: Vertical]()
    @Published var stacked = true
    @Published private(set) var laneOrder=[String]()
    @Published var viewport: ScopeViewport
    @Published private(set) var retainedSamples=0
    @Published var historyView:ScopeViewport?
    @Published private(set) var historyTrace:DeskFeed.Window?
    @Published private(set) var memoryOverview:DeskFeed.History?
    private(set) var liveLevels=[String:ClosedRange<Double>]()
    private var initialTrigger:(channel:String,level:Double,band:Double)?

    // A preview may contain only one plateau. Use both rails from common
    // history and ignore small changes in the noise extrema between frames.
    private func updateLiveLevel(_ name:String,_ levels:ClosedRange<Double>) {
        if let prior=liveLevels[name] {
            let margin=(prior.upperBound-prior.lowerBound)*0.15
            if levels.lowerBound>=prior.lowerBound-margin && levels.upperBound<=prior.upperBound+margin {return}
            if let style=vertical[name],style.baseDivision != nil || style.gain != 1 {return}
        }
        liveLevels[name]=levels
    }

    #if PXIE_NATIVE_DESK && os(macOS)
    private func updateSharedLevels(_ next:ScopePeers?,after previous:ScopePeers?) {
        // Retain only the display scale, never an old envelope or reading.
        // A hot switch can replace a listener without changing its port.
        if let previous {
            let sameRings=previous.stamps.map(\.memory)==next?.stamps.map(\.memory)
            for (key,line) in previous.lines where !sameRings || next?.lines[key]?.millivolts != line.millivolts {
                liveLevels[key.short]=nil
            }
        }
        guard let next else {return}
        for (key,line) in next.lines {
            if let range=line.limits {updateLiveLevel(key.short,range)}
        }
    }
    #endif

    private func updateLiveLevels(_ overview:DeskFeed.History) {
        for name in frame.channels {
            guard let levels=overview.levels(name) else {continue}
            updateLiveLevel(name,levels)
        }
        guard let seed=initialTrigger else {return}
        initialTrigger=nil
        guard !armed,triggerChannel==seed.channel,trigger.level==seed.level,trigger.hysteresis==seed.band,
              let levels=overview.levels(triggerChannel),levels.upperBound>levels.lowerBound else {return}
        trigger.level=(levels.lowerBound+levels.upperBound)/2
        trigger.hysteresis=(levels.upperBound-levels.lowerBound)*0.05
    }

    func resetVertical(_ name:String) {
        vertical[name]=nil
        liveLevels[name]=memoryOverview?.levels(name)
    }

    func centerTriggerLevel() {
        if let levels=memoryOverview?.levels(triggerChannel),levels.upperBound>levels.lowerBound {
            trigger.level=(levels.lowerBound+levels.upperBound)/2
        } else if let stats=page.metrics[triggerChannel] {trigger.level=stats.midLevel}
        if armed {search(keepingView:frame.metadata.format=="live")}
    }
    private var historyEnd:UInt64=0
    private var loadedWindow:ScopeViewport?
    private var loadedFull=false
    private var timeSelection:(view:ScopeViewport,a:Int,b:Int)?
    private var scannedTrigger:TriggerSearch?
    private var scannedChannel:String?
    private var seekTrigger=false
    private var triggerPanned=false
    var panTrigger:TriggerSearch.Match? {
        guard armed,triggerPanned,let hit=historyTrace?.selectedEvent else {return nil}
        return .init(index:memoryStart+hit.index,width:hit.width,first:memoryStart+hit.first,count:hit.count)
    }
    var pannedTriggerLocal:Int? {
        guard armed,let window=historyTrace else {return nil}
        let first=retainedSamples-window.behind-window.span
        if let hit=panTrigger {return hit.index-memoryStart-first}
        // On a miss there is no measured edge. Keep the time origin at the
        // requested analysis sample, even when it lies outside the plot.
        guard window.selectedEvent==nil,historyView != nil else {return nil}
        return Int((committedTarget*Double(retainedSamples-1)).rounded())-first
    }
    var overviewTriggerIndex:Int? {
        guard armed,retainedSamples>0 else {return nil}
        if let panTrigger {return panTrigger.index-memoryStart}
        if historyTrace != nil {return rawHistoryHit?.index}
        guard let match else {return nil}
        let index=frame.first+match.index-memoryStart
        return (0..<retainedSamples).contains(index) ? index:nil
    }
    // Use the target of the displayed scan, not a pending slider edit.
    // This is an analysis-window displacement, independent of plot zoom.
    var overviewShiftSamples:Int {
        guard armed,let target=historyTrace?.triggerTarget,let event=overviewTriggerIndex else {return 0}
        return target-event
    }
    // The setpoint belongs to the buffer. Measured edges change their
    // relative index at every DMA boundary and must never drive the control.
    // A zoomed handle can address a much finer interval than the integer
    // pretrigger field of the capture record. Keep its full precision.
    private var preciseTarget:(channel:String,setting:Double,fraction:Double)?
    @Published private(set) var triggerPreview:(buffer:Double,plot:Double)?
    private var committedTarget:Double {
        guard let preciseTarget,preciseTarget.channel==triggerChannel,preciseTarget.setting==trigger.position,
              historyView != nil else {return trigger.position}
        return preciseTarget.fraction
    }
    var bufferTriggerPosition:Double {triggerPreview?.buffer ?? committedTarget}
    private func plotFraction(_ buffer:Double,in view:ScopeViewport)->Double {
        (buffer*Double(view.bounds.count-1)-Double(view.range.lowerBound-view.bounds.lowerBound))
            / Double(max(1,view.range.count-1))
    }
    var plotTriggerPosition:Double {
        if let triggerPreview {return triggerPreview.plot}
        if triggerPanned,let view=historyView,pendingTimeScale != 1 {
            return plotFraction(committedTarget,in:view)
        }
        if let view=historyView,armed,let window=historyTrace,window.selectedEvent==nil {
            let projected=plotFraction(committedTarget,in:view)
            if triggerPanned || !(0...1).contains(projected) || preciseTarget != nil {return projected}
            return trigger.position
        }
        if let local=pannedTriggerLocal,let window=historyTrace {
            return Double(local)/Double(max(1,window.span-1))+pendingPanOffset
        }
        if let view=historyView,preciseTarget != nil {
            let local=plotFraction(committedTarget,in:view)
            if (-1e-8...1.00000001).contains(local) {return min(1,max(0,local))}
        }
        return trigger.position
    }
    func previewTriggerPosition(_ fraction:Double,handle:ScopeViewport?=nil) {
        guard fraction.isFinite,!locked else {return}
        let u=min(1,max(0,fraction))
        if triggerPreview==nil {historyRevision+=1}
        if let handle {
            let sample=Double(handle.range.lowerBound-handle.bounds.lowerBound)+u*Double(handle.range.count-1)
            triggerPreview=(sample/Double(max(1,handle.bounds.count-1)),u)
        } else {
            triggerPreview=(u,retainedSamples>0 ? plotFraction(u,in:horizontalView):u)
        }
    }
    func finishTriggerPosition(cancel:Bool=false) {
        guard let preview=triggerPreview else {return}
        triggerPreview=nil
        guard !cancel,!locked else {return}
        setTriggerPosition(preview.buffer,keepWindow:(0...1).contains(preview.plot))
        if retainedSamples==0 {search(keepingView:frame.metadata.format=="live")}
    }
    var bufferTriggerMarker:Int? {
        guard armed || triggerPreview != nil,retainedSamples>0 else {return nil}
        return Int((bufferTriggerPosition*Double(retainedSamples-1)).rounded())
    }

    func setTriggerPosition(_ fraction:Double,keepWindow:Bool=false) {
        guard fraction.isFinite,!locked else {return}
        triggerPanned=false
        if retainedSamples>0 {
            var view=horizontalView
            if !keepWindow {view.pan(to:fraction)}
            historyView=view
            historyRevision+=1
            seekTrigger=true
        }
        trigger.position=fraction
        preciseTarget=retainedSamples>0 ? (triggerChannel,trigger.position,min(1,max(0,fraction))):nil
        armed=true
    }
    private var historyRevision=0
    var historyEvents:[TriggerSearch.Match] { armed ? historyTrace?.events?.matches ?? []:[] }
    var rawHistoryHit:TriggerSearch.Match? {
        guard let window=historyTrace,let match,armed else {return nil}
        let visible=window.visibleEvents
        guard visible.indices.contains(matchIndex) else {return nil}
        let hit=visible[matchIndex]
        let first=retainedSamples-window.span-window.behind
        return (hit.index-first)/(window.span/frame.count)==match.index ? hit:nil
    }
    // A full window has no pan travel. Translate the time plot in raw
    // sample coordinates. Recording stays chronological.
    var alignedTriggerSample:Int? {
        guard let window=historyTrace,window.aligned,
              let hit=rawHistoryHit else {return nil}
        return hit.index-(retainedSamples-window.behind-window.span)
    }
    var fullTriggerOffset:Double {
        guard let window=historyTrace,
              let local=alignedTriggerSample,frame.count>1 else {return 0}
        let stride=Double(window.span/frame.count)
        return window.plotPosition-Double(local)/(stride*Double(frame.count-1))
    }
    // Translate the last verified trace immediately while a new window is
    // being decoded. The navigation delta vanishes as the read catches up.
    var pendingPanOffset:Double {
        guard plot == .time,!seekTrigger,let view=historyView,let loaded=loadedWindow,
              view.bounds==loaded.bounds,view.range.count==loaded.range.count,
              view.range.count>1,historyTrace != nil else {return 0}
        return Double(loaded.range.lowerBound-view.range.lowerBound)/Double(view.range.count-1)
    }
    // Project the last decoded samples into the requested time window
    // until the matching Live read arrives. Never scale the plot furniture.
    var pendingTimeScale:Double {
        guard plot == .time,!seekTrigger,let view=historyView,let loaded=loadedWindow,
              view.bounds==loaded.bounds,historyTrace != nil else {return 1}
        return Double(max(1,loaded.range.count-1))/Double(max(1,view.range.count-1))
    }
    var displayOffset:Double {
        let scale=pendingTimeScale
        guard scale != 1,let view=historyView,let loaded=loadedWindow else {return fullTriggerOffset+pendingPanOffset}
        if let window=historyTrace,window.aligned,armed,!triggerPanned {
            return plotTriggerPosition+(fullTriggerOffset-window.plotPosition)*scale
        }
        return fullTriggerOffset*scale+Double(loaded.range.lowerBound-view.range.lowerBound)/Double(max(1,view.range.count-1))
    }
    var memoryStart:Int {Int(historyEnd)-retainedSamples-(historyTrace?.lookback ?? 0)}
    private var historySource:ObjectIdentifier?
    private var followSpan:Int?

    // An onboard record uses the time navigation of Live history. Keep its
    // place on the time axis, never the samples, which can take 2 GiB.
    @Published private(set) var deepOrigin:DeepBufferView.Origin?
    @Published private(set) var deepDetail:DeepBufferView.Detail?
    private struct DeepPage {
        let id:UUID
        let math:DeskMath?
        let corrected:Bool
        let first,width:Int
    }
    private var deepPage:DeepPage?
    /// Moves the analysis window back to the trigger.
    var showTriggerWindow:(()->Void)?
    /// The measurement range in samples of the complete onboard record.
    var deepSelection:Range<Int>? {
        guard let origin=deepOrigin,let shown=deepPage,shown.id==page.id else {return nil}
        let first=origin.first+shown.first
        return (first+gateRange.lowerBound*shown.width)..<(first+gateRange.upperBound*shown.width)
    }
    // Cursors stay on their samples, even while those are out of view.
    private var deepCursors:(a:Int,b:Int,shown:(Int,Int))?
    private var deepResume:DeepBufferView.Shown?
    private var deepReplaced:UUID?
    private var deepFailure:(origin:DeepBufferView.Origin,view:ScopeViewport,page:UUID)?
    private var deepScalePending=false
    /// The interleaving fit behind the samples on screen, if they have one.
    var deepFit:LiveRefDisplay? {
        guard deepOrigin != nil,let window=historyTrace,window.span<=DeepBufferView.detailLimit else {return nil}
        return deepDetail?.display
    }
    /// Of the acquisition. A wide view of an onboard record skips samples.
    var acquiredIntervalS:Double? {
        guard deepOrigin != nil,let width=Double(frame.metadata.details["liveStride"] ?? "") else {return frame.intervalS}
        return frame.intervalS.map {$0/width}
    }
    /// False while a DDC result covers the record.
    var canShowDeepTrigger:Bool {deepOrigin != nil || (deepReplaced != nil && inputs.isEmpty)}

    func followLatest() {
        guard let view=historyView else {return}
        preciseTarget=nil
        triggerPanned=false
        historyRevision+=1
        loadedWindow=nil
        followSpan=view.range.count
        if analysisSamples != nil {
            historyView?.pan(to:armed ? trigger.position:1)
            seekTrigger=true
        } else if view.range.count<=262144 {
            historyView=nil
            historyTrace=nil
            loadedWindow=nil
            historyEnd=0
        } else {
            historyView?.pan(to:1)
        }
    }

    func followingSamples(_ initial:Int) -> Int {
        guard let followSpan,followSpan<=262144 else {return initial}
        return max(2,(followSpan+1) & ~1)
    }

    @Published private(set) var analysisSamples:Int?
    // A rolling rate change replaces the ring, but the user's sample count
    // survives. Keep it separate from the active window until the new frame
    // supplies the correct channel names and sample interval.
    private var requestedLiveSamples:Int
    func liveWindowSamples(capacityBytes:Int,bytesPerSample:Int=4)->Int {
        min(requestedLiveSamples,capacityBytes/bytesPerSample)
    }
    static func analysisChoices(capacityBytes:Int,bytesPerSample:Int=4)->[Int] {
        (12...28).map {1 << $0}.filter {$0<=capacityBytes/bytesPerSample}
    }
    func setAnalysisWindow(_ samples:Int,memory:RollingMemory,remember:Bool=true) {
        guard historySource==ObjectIdentifier(memory),
              Self.analysisChoices(capacityBytes:memory.capacity,bytesPerSample:memory.bytesPerSample).contains(samples) else {return}
        if remember {requestedLiveSamples=samples}
        guard samples != analysisSamples else {return}
        analysisSamples=samples
        historyRevision+=1
        triggerPreview=nil
        triggerPanned=false
        historyView=ScopeViewport(0..<samples)
        loadedWindow=nil
        seekTrigger=true
        timeSelection=nil
        liveLevels.removeAll()
        if trigger.length>samples {
            let position=trigger.position
            trigger.length=samples
            trigger.position=position
        }
    }

    func prepareHistory(_ source:DeskFeed,wiring:DeskConnections?=nil) {
        deepReplaced=nil
        if case .rolling(let memory,let card) = source {
            let id=ObjectIdentifier(memory)
            if historySource != id {
                let requested=requestedLiveSamples
                resetHistory()
                requestedLiveSamples=requested
                historySource=id
                if let wiring {configureLiveProbes(card:card,paired:memory.companion != nil,wiring:wiring,inputs:memory.activeInputs)}
            }
        } else {
            resetHistory()
            if case .saved(let recording,_)=source,!recording.replay,let wiring {
                configureLiveProbes(card:recording.receipt.card,paired:recording.companion != nil,wiring:wiring,inputs:recording.memory.activeInputs)
            } else if case .clip(let clip)=source,clip.frame.metadata.format=="buffer",
                      let card=clip.frame.metadata.details["card"],["A","B","AB"].contains(card) {
                let details=clip.frame.metadata.details
                let inputs=card=="AB" ? ["A0","A1","B0","B1"]:[card+"0",card+"1"]
                let factors=inputs.compactMap {details["probeFactor."+$0].flatMap(Int.init)}
                if factors.count==inputs.count,factors.allSatisfy({$0==1 || $0==10}) {
                    liveProbeFactors=factors
                }
            }
        }
    }

    var horizontalView:ScopeViewport {
        if let historyView {return historyView}
        guard retainedSamples>=frame.count,retainedSamples>0 else {return viewport}
        var view=ScopeViewport(0..<retainedSamples)
        view.set(first:frame.first-memoryStart+viewport.range.lowerBound,count:viewport.range.count)
        if armed {view.pan(to:committedTarget)}
        return view
    }

    private var fastPanUntil:UInt64=0
    func moveHorizontal(_ view:ScopeViewport,panning:Bool=true) {
        if retainedSamples>0 {
            let sameScale=historyView?.bounds==view.bounds && historyView?.range.count==view.range.count
            if panning {
                if triggerPanned != (armed && view.travel>0) {historyRevision+=1}
                triggerPanned=armed && view.travel>0
                fastPanUntil=DispatchTime.now().uptimeNanoseconds+180_000_000
            }
            if view.travel==0 {triggerPanned=false}
            if !panning || !sameScale {historyRevision+=1}
            seekTrigger=false
            historyView=view
        }
        else {viewport=view}
    }

    func resetHistory() {
        liveProbeFactors=[]
        triggerPreview=nil
        preciseTarget=nil
        analysisSamples=nil
        requestedLiveSamples=65536
        loadedFull=false
        timeSelection=nil
        retainedSamples=0
        if let deepOrigin {deepResume=deepOrigin.shown(historyView)}
        historyView=nil
        historyTrace=nil
        memoryOverview=nil
        liveLevels.removeAll()
        initialTrigger=nil
        loadedWindow=nil
        historyEnd=0
        scannedTrigger=nil
        scannedChannel=nil
        triggerPanned=false
        seekTrigger=false
        historyRevision+=1
        historySource=nil
        followSpan=nil
        deepOrigin=nil
        deepDetail=nil
        deepPage=nil
        deepCursors=nil
        deepFailure=nil
        deepScalePending=false
    }

    func timeZoomMotion(anchor:Double)->TimeZoomMotion {
        let view=horizontalView
        let centered=bufferTriggerMarker.map {abs(view.index(at:plotTriggerPosition)-$0)<=1} ?? false
        let triggerAnchor=retainedSamples>0 && armed && !triggerPanned ? plotTriggerPosition:nil
        return TimeZoomMotion(origin:view,anchor:anchor,triggerAnchor:triggerAnchor,centered:centered,
                              pan:preciseTarget==nil ? trigger.position:nil)
    }
    func zoomTime(_ factor:Double,anchor:Double=0.5) {
        guard factor.isFinite,factor>0 else {return}
        moveHorizontal(timeZoomMotion(anchor:anchor).view(factor),panning:false)
    }

    // The record gate follows the ring independently of the time zoom.
    var fullHistoryAnalysis:Bool {
        plot != .time && activeGate == .record && inputs.isEmpty && frame.metadata.format=="live"
    }
    var previewDelay:UInt64 {
        if plot != .time {return 250_000_000}
        return DispatchTime.now().uptimeNanoseconds<fastPanUntil ? 8_000_000:80_000_000
    }

    func refreshHistory(_ memory:RollingMemory,group:DeskFeed.Group?=nil) async {
        guard !locked,triggerPreview==nil else {return}
        guard inputs.isEmpty,frame.metadata.format=="live" else {
            if retainedSamples>0 {resetHistory()}
            return
        }
        if let analysisSamples,analysisSamples>memory.capacity/memory.bytesPerSample {
            setAnalysisWindow(memory.capacity/memory.bytesPerSample,memory:memory,remember:false)
        }
        let analysisLimit=analysisSamples
        let request=historyView,template=frame,prior=page.id,math=appliedMath
        let full=fullHistoryAnalysis,displayed=key
        let scales=frame.unit==ScopeFrame.estimatedMV ? feedScales:nil
        let last=historyEnd,loaded=loadedWindow,previousCount=retainedSamples
        let settings=armed ? trigger:nil,channel=triggerChannel,revision=historyRevision
        let triggerChanged=settings != scannedTrigger || channel != scannedChannel
        let changed=triggerChanged || full != loadedFull
        let seekTriggerRequested=seekTrigger
        let panned=triggerPanned && request?.travel != 0
        let targetFraction=committedTarget,plotPosition=plotTriggerPosition
        let seek=settings != nil && !full
        let previousOverview=historyTrace?.overviewFrame ?? template
        let priorEvent=changed || seekTriggerRequested || historyTrace?.lookback != 0 ? nil:historyTrace?.selectedEvent
        do {
            typealias HistoryUpdate=(UInt64,DeskFeed.History,ScopeViewport?,DeskFeed.Window?,DeskPage?,RollingMemory.Progress)
            let result=try await Task.detached(priority:.userInitiated) { () throws -> HistoryUpdate? in
                guard var p=memory.retained(with:group?.memories ?? []) else {return nil}
                let retained=p
                if let analysisLimit {p=p.latest(samples:analysisLimit)}
                let available=p.samples,end=p.endSample
                guard available>0,available != previousCount || end != last || (!full && request != loaded) || changed || seekTriggerRequested else {return nil}
                // Keep navigation independent of the per-frame phase correction.
                // Feeding the aligned read start into the next scan accumulates
                // small offsets on every DMA completion.
                var navigation=ScopeViewport(0..<available)
                if !full,let request,request.travel>0 {
                    navigation.set(first:request.range.lowerBound,count:request.range.count)
                    if available != request.bounds.count {navigation.pan(to:request.position)}
                }
                var selection=navigation
                guard full || request != nil else {
                    guard let overview=DeskFeed.overview(memory,progress:p,names:template.channels,scales:scales) else {return nil}
                    return (end,overview,nil,nil,nil,retained)
                }
                // A zoomed plot still shows the entire analysis window in
                // the overview. Align that window before selecting the plot.
                let spare=retained.samples-available
                var lookback=0,subtile=0
                if spare>0,let analysisLimit,let settings,settings.length<=available,
                   let i=template.channels.firstIndex(of:channel) {
                    let target=Int((Double(available-1)*targetFraction).rounded())
                    guard let board=i<2 ? memory:memory.companion,
                          let scan=try DeskFeed.scan(board,available:p.groups,input:i,scale:scales?[i],
                                                     settings:settings,target:target,fitting:max(0,target-spare)...target)
                    else {return nil}
                    if let hit=scan.nearestFitting {
                        let delay=target-hit.index,tile=p.tileSamples
                        let whole=delay/tile*tile
                        subtile=available<=Waveform.maxSamples ? delay-whole:0
                        lookback=whole+subtile
                        p=retained.latest(samples:analysisLimit,skipping:whole)
                    }
                }
                let fullRing=spare==0 && analysisLimit==available && available<=Waveform.maxSamples &&
                    (settings?.length ?? Int.max)<=available
                let captureOverview=fullRing && selection.travel>0
                let usePage=(subtile != 0 && selection.travel==0) || captureOverview
                var summary=usePage ? nil:DeskFeed.overview(memory,progress:p,names:template.channels,scales:scales,
                                                            subtileDelay:subtile)
                guard usePage || summary != nil else {return nil}
                // Pin the visible range before the scan. On a filled ring
                // the next DMA write may already replace its oldest bytes.
                var captured:DeskFeed.Window?
                if !seek || selection.travel==0 || captureOverview {
                    let read=captureOverview ? ScopeViewport(0..<available):selection
                    guard let copy=try DeskFeed.window(memory,progress:p,view:read,template:template,scales:scales,
                                                       subtileDelay:subtile) else {return nil}
                    captured=copy
                }
                var events:TriggerSearch.Result?
                var selectedEvent:TriggerSearch.Match?
                if !full || analysisLimit != nil,let settings,let i=template.channels.firstIndex(of:channel),settings.length<=available {
                    let target=Int((Double(available-1)*targetFraction).rounded())
                    // Preserve the requested delay even at either end. A read
                    // starting at hit-offset fits iff 0 <= hit-offset <= travel.
                    let offset=(panned ? target:selection.index(at:plotPosition))-selection.range.lowerBound
                    let recover=fullRing && previousCount==available && previousOverview.count==available &&
                        previousOverview.first+available>=Int(end)-available
                    let fitting=recover ? 0...target:(seek && selection.travel>0 ? offset...(offset+selection.travel):nil)
                    // Moving within one acquisition must not choose a different
                    // cycle. On new data prefer the closest complete window.
                    let sameFrame=end==last && available==previousCount && panned
                    guard let board=i<2 ? memory:memory.companion,
                          var scan=try DeskFeed.scan(board,available:p.groups,input:i,scale:scales?[i],
                                                     settings:settings,target:target,snapshot:captured,
                                                     fitting:fitting,subtileDelay:subtile) else {return nil}
                    if recover,let edge=scan.nearestFitting,
                       let copy=try captured?.extendingBack(target-edge.index,from:previousOverview) {
                        guard let aligned=try DeskFeed.scan(board,available:p.groups,input:i,scale:scales?[i],
                            settings:settings,target:target,snapshot:copy) else {return nil}
                        scan=aligned
                        captured=copy
                        lookback=target-edge.index
                        summary=nil
                    }
                    var matches=scan.matches
                    if let hit=(sameFrame && !recover ? priorEvent:nil) ?? (recover ? nil:scan.nearestFitting) ?? scan.nearest {
                        selectedEvent=hit
                        if seek {
                            selection.set(first:hit.index-offset,count:selection.range.count)
                        }
                        if matches.last.map({$0.index<hit.index})==true {matches[matches.count-1]=hit}
                    }
                    events = .init(total:scan.total,matches:matches)
                }
                if captureOverview,let copy=captured {
                    summary=DeskFeed.History(span:available,traces:copy.frame.values.mapValues(PeakIndex.init))
                    captured=try copy.selecting(selection.range)
                }
                guard var window=try captured ?? DeskFeed.window(memory,progress:p,view:selection,template:template,
                                                                scales:scales,event:panned ? nil:selectedEvent?.index,
                                                                subtileDelay:subtile) else {return nil}
                window.events=events
                window.lookback=lookback
                window.selectedEvent=selectedEvent
                if selectedEvent != nil {window.triggerTarget=Int((Double(available-1)*targetFraction).rounded())}
                window.plotPosition=plotPosition
                window.aligned=selectedEvent != nil && !panned && !full
                let first=available-window.behind-window.span
                window.visibleEvents=(events?.matches ?? []).filter {(first..<(first+window.span)).contains($0.index)}
                let next=try DeskPage(window.frame,math:math,bins:window.bins,scales:scales)
                // A sub-tile start cannot use the hardware tile summary.
                let overview=summary ?? DeskFeed.History(span:available,traces:next.input.indices)
                return (end,overview,navigation,window,next,retained)
            }.value
            func valid() -> Bool {
                let compatible=request==historyView || (plot == .time && request?.bounds==historyView?.bounds &&
                    request?.range.count==historyView?.range.count && request != nil)
                return !Task.isCancelled && !locked && prior==page.id && compatible && revision==historyRevision &&
                    settings==(armed ? trigger:nil) && channel==triggerChannel && full==fullHistoryAnalysis && displayed==key
            }
            guard valid(),let (end,overview,selection,window,decoded,common)=result else {return}
            var next=decoded
            var pending=displayed
            var prepared:Result<DeskPage.Analysis,Error>?
            let oldA=a,oldB=b
            let restore=full ? nil : timeSelection
            let oldCount=max(1,(restore?.view.bounds.count ?? frame.count)-1)
            let newLast=(next?.frame.count ?? frame.count)-1
            let nextA=(restore?.a ?? oldA)*newLast/oldCount,nextB=(restore?.b ?? oldB)*newLast/oldCount
            if let next {
                pending.id=next.id
                pending.range=activeGate == .cursors ? min(nextA,nextB)..<(max(nextA,nextB)+1) : 0..<next.frame.count
                pending.logicOffset=0
                pending.signalOffset=0
                prepared=await computeAnalysis(next,pending)
                guard valid(),oldA==a,oldB==b else {return}
            }
            #if PXIE_NATIVE_DESK && os(macOS)
            if let group,let page=next {
                var offset=0.0
                if let window,window.aligned,let hit=window.selectedEvent,page.frame.count>1 {
                    let local=hit.index-(overview.span-window.behind-window.span)
                    offset=window.plotPosition-Double(local)/(Double(window.span/page.frame.count)*Double(page.frame.count-1))
                }
                guard group.matches(memory),let peers=await group.preview(page,common:common,
                      range:0..<page.frame.count,offset:offset,gate:plot == .time ? pending.range:nil),
                      valid(),oldA==a,oldB==b else {return}
                next?.sharedPeers=peers
            }
            #endif
            historyEnd=end
            retainedSamples=overview.span
            if !full,selection?.travel==0 {triggerPanned=false}
            memoryOverview=overview
            updateLiveLevels(overview)
            loadedWindow=selection
            if full && !loadedFull {timeSelection=(viewport,a,b)}
            if !full && next != nil {timeSelection=nil}
            loadedFull=full
            if !full,historyView==request {historyView=selection}
            historyTrace=window
            scannedTrigger=settings
            scannedChannel=channel
            seekTrigger=false
            if let next {
                install(next,hits:window?.projected(total:overview.span),remember:false,preserve:true,resetRadio:false,scales:feedScales)
                if let window,let selected=window.selectedEvent,
                   let index=window.visibleEvents.firstIndex(where:{$0.index==selected.index}) {
                    show(index)
                }
                viewport=ScopeViewport(0..<frame.count)
                a=nextA
                b=nextB
                if let prepared,pending==key {
                    publishAnalysis(prepared,pending)
                } else {
                    liveQuery=key
                    await refreshAnalysis()
                    liveQuery=nil
                }
            }
        } catch {if !Task.isCancelled {analysisError=error.scopeDescription}}
    }

    /// Load what the current zoom needs from an onboard record. A capture
    /// that rearms keeps the zoom and the distance to the trigger. Returns
    /// false if the canvas already shows this view, or shows another page.
    func refreshDeep(_ record:any RecordSamples,window:RecordWindow = .whole,corrected:Bool,livePosition:Int?=nil) async throws -> Bool {
        guard !locked,triggerPreview==nil,record.identity != deepReplaced else {return false}
        let origin=DeepBufferView.Origin(record,window),previous=deepOrigin
        let fresh=origin != previous
        // Another window of the same record shows all of it, or keeps the
        // zoom if it only moved.
        func resumed()->ScopeViewport {
            // Keep the viewport stationary when a newly armed card moves T.
            // The normal carry follows the edge and would undo the drag.
            if let previous,previous.identity != origin.identity,previous.points==origin.points,
               livePosition==record.arm.settings.position,previous.place != origin.place,
               let view=historyView {return view}
            guard let previous,previous.identity==origin.identity,let view=historyView else {
                return origin.carry(previous.map {$0.shown(historyView)} ?? deepResume)
            }
            return previous.points==origin.points ? view:ScopeViewport(0..<origin.points)
        }
        let request=fresh ? resumed():horizontalView
        guard inputs.isEmpty else {
            // DDC needs consecutive samples. Feed it the part in view.
            let view=origin.detail(request)
            let clip=try await Task.detached(priority:.userInitiated) {
                try DeskFeed.Clip(deep:DeepBufferView(record,window:window,view:view,corrected:corrected),scales:record.arm.scales)
            }.value
            guard try await updateFeed(.clip(clip),samples:clip.frame.count,estimate:true,after:nil) != nil else {return false}
            deepReplaced=record.identity
            return true
        }
        // Only the time plot can combine samples. A spectrum, a decoder or
        // a histogram always gets consecutive ones.
        let view=plot == .time ? request:origin.detail(request)
        let math=appliedMath
        if !fresh,let shown=deepPage,shown.id==page.id,shown.math==math,view==loadedWindow,
           shown.corrected==corrected || view.range.count>DeepBufferView.detailLimit {return false}
        if let failed=deepFailure,failed.origin==origin,failed.view==view,failed.page==page.id {return false}

        let prior=page.id,shownPlot=plot,settings=corrected,reusable=deepDetail
        let savePreview=keepsRecentFrames && previous?.identity != origin.identity
        typealias Fresh=(overview:DeskFeed.History,saved:ScopeFrame?,detail:DeepBufferView.Detail?)
        let result:(DeepBufferView,DeskPage,Fresh?)
        do {
            result=try await Task.detached(priority:.userInitiated) {
                let shown=try DeepBufferView(record,window:window,view:view,corrected:settings,reusing:reusable)
                let next=try DeskPage(shown.window.frame,math:math,bins:shown.window.bins,scales:record.arm.scales)
                guard fresh else {return (shown,next,nil)}
                let overview=try DeepBufferView.overview(record,window)
                guard savePreview else {return (shown,next,(overview,nil,nil))}
                let close=try DeepBufferView(record,window:window,view:origin.detail(ScopeViewport(0..<origin.points)),
                                             corrected:settings,reusing:shown.detail)
                return (shown,next,(overview,close.window.frame,close.detail))
            }.value
        } catch {
            if !(error is CancellationError) {deepFailure=(origin,view,prior)}
            throw error
        }
        let (part,next,first)=result
        let step=part.window.bins.isEmpty ? 1:part.window.span/part.window.frame.count
        let base=origin.points-part.window.behind-part.window.span
        // Zoom and pan may continue during the read. The plot projects the
        // part it has onto the requested time axis until the next one.
        func valid()->Bool {
            !Task.isCancelled && !locked && !draggingHardwareAxis && prior==page.id && previous==deepOrigin && inputs.isEmpty &&
                math==appliedMath && shownPlot==plot && triggerPreview==nil && record.identity != deepReplaced
        }
        guard valid() else {return false}
        let displayed=key,count=next.frame.count,oldA=a,oldB=b
        let anchors=cursorAnchors(origin,previous)
        func place(_ offset:Int?,_ fraction:Double)->Int {
            guard let offset else {return Int((Double(count-1)*fraction).rounded())}
            return min(count-1,max(0,(offset+origin.anchor-base)/step))
        }
        let nextA=place(anchors?.a,1.0/3),nextB=place(anchors?.b,2.0/3)
        var pending=displayed
        pending.id=next.id
        pending.range=activeGate == .cursors ? min(nextA,nextB)..<(max(nextA,nextB)+1):0..<count
        pending.logicOffset=0
        pending.signalOffset=0
        let prepared=await computeAnalysis(next,pending)
        guard valid(),key==displayed,oldA==a,oldB==b else {return false}

        let initial=serial==1
        if initial {
            history.removeAll()
            self.request.source = .device
        }
        if let first {
            let resume=previous==nil ? request:resumed()
            // Follow the signal, but not the noise of its extrema.
            let levels=liveLevels.filter { name,old in
                guard let span=first.overview.levels(name) else {return false}
                return 2*(span.upperBound-span.lowerBound)>=old.upperBound-old.lowerBound
            }
            resetHistory()
            liveLevels=levels
            deepOrigin=origin
            deepResume=nil
            deepReplaced=nil
            historyEnd=UInt64(origin.first+origin.points)
            retainedSamples=origin.points
            historyView=resume
            armed=false
        }
        deepFailure=nil
        loadedWindow=view
        historyTrace=part.window
        if fresh || part.detail != nil {deepDetail=part.detail ?? first?.detail}
        deepPage=DeepPage(id:next.id,math:math,corrected:corrected,first:base,width:step)
        referenceOverlay=(next.id,part.guide)
        install(next,remember:false,preserve:!initial,resetRadio:initial,scales:record.arm.scales,deep:true)
        if let first {
            memoryOverview=first.overview
            updateLiveLevels(first.overview)
        }
        viewport=ScopeViewport(0..<count)
        a=nextA
        b=nextB
        deepCursors=anchors.map {($0.a,$0.b,(nextA,nextB))}
        lastRequest=self.request
        // Moving the window does not make another record.
        if first != nil,previous?.identity != origin.identity {
            if let saved=first?.saved {rememberInput(saved)}
            else {serial+=1}
        }
        if pending==key {publishAnalysis(prepared,pending)}
        else {
            liveQuery=key
            await refreshAnalysis()
            liveQuery=nil
        }
        if deepScalePending,step==1 {
            deepScalePending=false
            autoScale()
        }
        return true
    }
    /// Distance of both cursors from the trigger, in samples.
    private func cursorAnchors(_ origin:DeepBufferView.Origin,_ previous:DeepBufferView.Origin?)->(a:Int,b:Int)? {
        guard cursors,let previous,let shown=deepPage,shown.id==page.id else {return nil}
        var next=(a:shown.first+a*shown.width-previous.anchor,b:shown.first+b*shown.width-previous.anchor)
        // A cursor drawn at the edge of the plot has not moved.
        if let saved=deepCursors {
            if saved.shown.0==a {next.a=saved.a}
            if saved.shown.1==b {next.b=saved.b}
        }
        return next
    }
    /// Another page is about to replace the record. Leave that page alone
    /// until the next capture or an explicit return to the trigger.
    private func coverDeep() {
        guard let deepOrigin else {return}
        deepReplaced=deepOrigin.identity
        resetHistory()
    }
    /// Another analysis window is an explicit return to the record. With a
    /// DDC, that part goes through it.
    func returnToDeep() {deepReplaced=nil}
    func showDeepTrigger() {
        guard let origin=deepOrigin else {
            if inputs.isEmpty {deepReplaced=nil}
            return
        }
        // The selected window may not include the trigger.
        guard (0..<origin.points).contains(origin.place) else {showTriggerWindow?();return}
        var view=horizontalView
        let count=view.travel==0 ? DeepBufferView.detailLimit:view.range.count
        view.set(first:origin.place-count/2,count:count)
        moveHorizontal(view,panning:false)
    }
    func resetTime() {
        if retainedSamples>0 {historyView=ScopeViewport(0..<retainedSamples)}
        viewport=ScopeViewport(timeBounds)
        placeCursors()
        // Spread them over the whole record, not over the part on screen.
        if let origin=deepOrigin {
            let n=retainedSamples
            deepCursors=(n/3-origin.place,2*n/3-origin.place,(a,b))
        }
    }
    @Published var cursors = false
    @Published var a = 0
    @Published var b = 0

    @Published var trigger = TriggerSearch(hysteresis: 0.02, pretrigger: 500, length: 2_000)
    @Published var triggerChannel = "A0"
    private var channelTriggers=[String:TriggerSearch]()

    // Lane pairs and rate divisors are archive identifiers. Use the same
    // card/input numbering as the front panel for selection and triggering.
    func inputLabel(_ name:String, detailed:Bool=false, source:ScopeFrame?=nil) -> String {
        #if PXIE_NATIVE_DESK && os(macOS)
        if source==nil,let port=livePort,let i=frame.channels.firstIndex(of:name),
           !hasDDC,pcmBus==nil,frame.channels.count==2 {
            return detailed ? "P\(port) · CH \(i)":"P\(port)·CH\(i)"
        }
        #endif
        let input:String
        if source==nil,liveReferenceGuide != nil,let index=ScopeFrame.pairNames.firstIndex(of:name) {
            input="CH"+String(index)
        } else {
            guard ScopeFrame.streamPairDivisor(for:[name]) != nil else {return name}
            input=name.contains("Pair02") ? "CH0":"CH1"
        }
        let card=ScopeFrame.jointStreamDivisor(for:[name]) != nil
            ? String(name.prefix(1)) : (source ?? frame).metadata.details["card"]
        guard let card,card=="A" || card=="B" else {return input}
        return detailed ? L("Card {0} · {1}",card,input) : card+"·"+input
    }

    func selectInput(_ name:String) {
        if plot == .time {selectTriggerInput(name)} else {select(name)}
    }

    func selectTriggerInput(_ name:String) {
        select(name)
        guard frame.channels.contains(name),triggerChannel != name else {return}
        channelTriggers[triggerChannel]=trigger
        var settings=trigger
        if let saved=channelTriggers[name] {settings=saved}
        else if let levels=memoryOverview?.levels(name) {
            settings.level=(levels.lowerBound+levels.upperBound)/2
            settings.hysteresis=(levels.upperBound-levels.lowerBound)*0.05
            settings.position=0.5
        }
        else if let m=page.metrics[name] {
            settings.level=m.midLevel
            settings.hysteresis=m.peakToPeak*0.02
            settings.position=0.5
        }
        triggerChannel=name
        trigger=settings
        if armed {search(keepingView:true)}
    }
    private var feedScales: [CenteredLevels.Scale]?
    // Live readout only. Keep ADC samples, detector settings and recording
    // metadata in their original card-input reference.
    @Published private(set) var liveProbeFactors=[Int]()
    private func configureLiveProbes(card:String,paired:Bool,wiring:DeskConnections,inputs:[Int]) {
        liveProbeFactors=(paired ? ["A","B"]:[card]).flatMap { board in
            inputs.map { wiring[board,$0] ? 10:1 }
        }
    }
    func liveProbeIndex(_ name:String)->Int? {
        guard ["live","buffer"].contains(frame.metadata.format),frame.metadata.details["encoding"]=="signed10",
              frame.channels.count==liveProbeFactors.count else {return nil}
        return frame.channels.firstIndex(of:name)
    }
    func setLiveProbe(_ factor:Int,channel:String) {
        guard let i=liveProbeIndex(channel),factor==1 || factor==10 else {return}
        liveProbeFactors[i]=factor
    }
    var triggerScale: TriggerScale? { adcScale(triggerChannel) }
    func adcScale(_ channel: String) -> TriggerScale? {
        guard frame.metadata.details["encoding"] == "signed10",
              let index = frame.channels.firstIndex(of: channel),
              frame.unit == "code" || frame.unit == ScopeFrame.estimatedMV else { return nil }
        let scale = feedScales?.count == frame.channels.count ? feedScales?[index] : nil
        let factor=liveProbeIndex(channel).map { liveProbeFactors[$0] } ?? 1
        return TriggerScale(calibration: scale, estimated: frame.unit == ScopeFrame.estimatedMV,probeFactor:Double(factor))
    }
    var triggerLevelRange: ClosedRange<Double>? {
        if let range = triggerScale?.range { return range }
        guard let stats = page.metrics[triggerChannel], stats.minimum < stats.maximum else { return nil }
        return stats.minimum...stats.maximum
    }
    @Published private(set) var matches = [TriggerSearch.Match]()
    @Published private(set) var totalMatches = 0
    @Published private(set) var matchIndex = 0
    private var matchedSettings: (TriggerSearch, String)?
    @Published var armed = false {
        didSet { if !armed { lastSetup = nil;triggerPanned=false } }
    }
    @Published var formula = DeskMath()
    @Published private(set) var appliedMath: DeskMath?
    @Published var window = FFTWindow.hann
    @Published var removeDC = true
    @Published var logarithmic = false
    @Published var frequencyRange: ClosedRange<Double>?
    @Published var fftLimit = 65_536
    @Published var bins = 64
    @Published var compare = false
    @Published var maxLag = 512
    @Published private(set) var reference: DeskReference?
    @Published var showReference = true
    @Published var referenceLag = 0
    @Published var analysis: DeskPage.Analysis?
    @Published var analysisError: String?
    @Published var shareRun = false
    @Published var shared: Bool
    private let sharedURL: URL
    @Published var exportMath = false

    private var work: Task<Void, Never>?
    private var lastRequest: DeskRequest?
    private var liveQuery: DeskPage.Key?
    private let processor = DispatchQueue(label: "ScopeDesk.analysis", qos: .userInitiated)

    init(sharedURL: URL = ScopeSnapshot.sharedURL, discovery: DeskDiscovery = .live,
         streamLibrary:URL?=DeskStreamSession.library,liveSamples:Int=65536,keepsRecentFrames:Bool=true) {
        self.keepsRecentFrames=keepsRecentFrames
        requestedLiveSamples=liveSamples
        self.discovery = discovery
        self.streamLibrary = streamLibrary
        self.sharedURL = sharedURL
        shared = FileManager.default.fileExists(atPath: sharedURL.path)
        // The built-in demo has no external inputs and never accesses the host.
        let frame = try! ScopeFrame.simulate()
        page = try! DeskPage(frame)
        viewport = ScopeViewport(0..<frame.count)
        a = frame.count / 3
        b = 2 * frame.count / 3
        if keepsRecentFrames {history = [Saved(frame: frame, serial: serial)]}
        lastRequest = request
    }

    var frame: ScopeFrame { page.frame }
    var channels: [String] { page.channels }
    var visible: [String] {
        let ordered=laneOrder.filter {channels.contains($0)} + channels.filter {!laneOrder.contains($0)}
        return ordered.filter {!hidden.contains($0)}
    }

    func moveLane(_ name:String,to index:Int) {
        var order=visible
        guard stacked,let old=order.firstIndex(of:name),order.indices.contains(index),old != index else {return}
        order.remove(at:old)
        order.insert(name,at:index)
        var remaining=order.makeIterator()
        let all=laneOrder.filter {channels.contains($0)} + channels.filter {!laneOrder.contains($0)}
        laneOrder=all.map {hidden.contains($0) ? $0 : remaining.next() ?? $0}
    }
    var locked: Bool { busy || running || detecting }
    var match: TriggerSearch.Match? { matches.indices.contains(matchIndex) ? matches[matchIndex] : nil }
    var recordRange: Range<Int> { historyTrace == nil ? match?.range ?? (0..<frame.count) : 0..<frame.count }
    // Live trigger length controls the record gate, not the display timebase.
    var timeBounds:Range<Int> { frame.metadata.format=="live" ? 0..<frame.count : recordRange }
    private func preferredHit(_ hits:TriggerSearch.Result,settings:TriggerSearch?,in input:ScopeFrame) -> Int {
        guard input.metadata.format=="live",let settings else {return 0}
        let target=Int((settings.position * Double(input.count-1)).rounded())
        return hits.matches.indices.min {
            abs(hits.matches[$0].index-target) < abs(hits.matches[$1].index-target)
        } ?? 0
    }
    var activeGate:DeskGate {plot == .logic ? decodeGate:gate}
    var gateRange: Range<Int> {
        switch activeGate {
        case .record: return recordRange
        case .visible: return viewport.range
        case .cursors: return min(a, b)..<(max(a, b) + 1)
        }
    }
    var activeReference: DeskReference? {
        guard showReference, let reference, reference.frame.count == frame.count,
              reference.frame.matchesGrid(of: page.sourceFrame(primary)) else { return nil }
        return reference
    }

    var key: DeskPage.Key {
        DeskPage.Key(id: page.id, range: gateRange, plot: plot, channel: primary, other: secondary,
                     window: window, removeDC: removeDC, fftLimit: analysisSamples==nil ? fftLimit:1_048_576, bins: bins,
                     compare: compare && plot != .logic, lag: maxLag,
                     reference: plot == .logic ? nil : activeReference, referenceLag: referenceLag,
                     frequencyRange: plot == .spectrum ? frequencyRange : nil,
                     logic: plot == .logic ? logic : nil, logicOffset: plot == .logic ? logicOffset : 0,
                     pwm: plot == .pwm ? pwm : nil, integrity: plot == .integrity ? integrity : nil,
                     dmm: plot == .dmm ? dmm : nil, counter: plot == .counter ? counter : nil,
                     audio: plot == .audio ? audio : nil,
                     rf: plot == .rf ? radio.rf : nil, complexRF: plot == .rf && radio.complex,
                     rfHoldID: plot == .rf ? radio.holdID : nil,
                     rfHoldGate: plot == .rf && radio.holdID != nil ? gate : nil,
                     iq: plot == .iq ? radio.iq : nil, vsa: plot == .vsa ? radio.vsa : nil,
                     signalOffset: plot.signal || plot.meter ? signalOffset : 0)
    }
    var current: DeskPage.Analysis? { analysis?.key == key ? analysis : nil }
    var stats: [String: TraceMetrics] {
        gateRange == 0..<frame.count ? page.metrics : current?.metrics ?? [:]
    }

    /// A followed file can remain unchanged indefinitely. View edits must
    /// still take effect while the acquisition loop is waiting for new data.
    func refreshForView() async {
        if key == liveQuery {return}
        if running {
            let query = key
            do { try await Task.sleep(nanoseconds: 35_000_000) } catch { return }
            guard query == key, query != liveQuery, current == nil else { return }
        }
        await refreshAnalysis()
    }

    /// Debounce repeated pan changes and discard late results from previous
    /// acquisitions. Large FFTs and correlations do not run on the UI thread.
    func refreshAnalysis() async {
        let original = page, query = key
        analysisError = nil
        if !running {
            do { try await Task.sleep(nanoseconds: 35_000_000) } catch { return }
        }
        guard !Task.isCancelled, key == query else { return }
        let result = await computeAnalysis(original, query)
        guard !Task.isCancelled, key == query else { return }
        publishAnalysis(result, query)
    }

    private func computeAnalysis(_ original:DeskPage,_ query:DeskPage.Key) async -> Result<DeskPage.Analysis,Error> {
        let prior = query.rfHoldID == nil ? nil : lastRFHold
        return await withCheckedContinuation { resume in
            processor.async { resume.resume(returning: Result { try original.analyze(query, priorHold: prior) }) }
        }
    }

    private func publishAnalysis(_ result:Result<DeskPage.Analysis,Error>,_ query:DeskPage.Key) {
        analysisError=nil
        switch result {
        case .success(let data):
            analysis = data
            if query.plot == .rf { lastRFHold = data.rfPreview?.hold }
            if query.plot.meter { meterLog.append(data, frame: page.sourceFrame(query.channel), serial: serial) }
            if let report = data.logic?.report, report.options.bus.audio,
               logicView == nil || logicView?.bounds != gateRange {
                focusAudioWords(report)
            }
        case .failure(let e): analysisError = e.scopeDescription
        }
    }

    func placeCursors() {
        a = viewport.index(at: 1.0 / 3)
        b = viewport.index(at: 2.0 / 3)
    }

    func zoomCursors() {
        if let origin=deepOrigin,let anchors=cursorAnchors(origin,origin) {
            // One column may combine many samples. Include all of the last.
            let first=min(anchors.a,anchors.b),count=abs(anchors.a-anchors.b)+(deepPage?.width ?? 1)
            var view=horizontalView
            view.set(first:origin.place+first,count:count)
            moveHorizontal(view,panning:false)
            return
        }
        viewport.set(first: min(a, b), count: abs(a - b) + 1)
    }

    func setGate(_ next: DeskGate) {
        if gate != next { signalPage = nil; heldMeter = nil }
        gate = next
        if next == .cursors && !cursors { cursors = true; placeCursors() }
    }

    func toggleCursor() {
        cursors.toggle()
        if cursors { placeCursors() }
        else if gate == .cursors { gate = .record }
    }

    func select(_ name: String) {
        guard channels.contains(name) else { return }
        if primary != name {
            signalPage = nil; signalReturn = nil; heldMeter = nil
            audioHarmonic = nil
            if dmm.relative != nil { dmm.relative = nil }
            if page.unit(primary) != page.unit(name) {
                radio.rf.impedanceOhms = nil
                radio.rf.fullScale = page.unit(name) == "FS" ? 1 : nil
                audio.fullScale = nil
                dmm = .init(gate: dmm.gate)
                counter.threshold = nil; counter.hysteresis = nil
            }
            if counter.other == name {
                counter.other = primary == name ? nil : channels.first { $0 != name }
                counter.otherThreshold = nil; counter.otherHysteresis = nil
            }
        }
        if name == secondary && primary != name { secondary = primary }
        primary = name
        hidden.remove(name)
    }

    func toggle(_ name: String) {
        if hidden.contains(name) { select(name); return }
        guard visible.count > 1 else { return }
        hidden.insert(name)
        if primary == name, let next = visible.first {
            if armed || inspector == 1 {selectInput(next)} else {select(next)}
        }
    }

    struct SetupResult {
        let channel: String
        let frequency: Double?
        let nextRate: RollingRate?
        let limited: Bool
    }
    @Published private(set) var lastSetup: SetupResult?
    @Published private(set) var settingUp = false

    /// Run once on a frozen copy. Never stop or re-arm a hardware session.
    @discardableResult
    func setupOnce(memory: RollingMemory? = nil, rates: [RollingRate] = [],
                   shared:[RollingMemory]=[]) async -> SetupResult? {
        guard !locked, capture.mode != .roll else { return nil }
        let input = frame, id = page.id, preferred = triggerChannel
        let live = inputs.isEmpty ? memory : nil
        let limit=analysisSamples
        let scales = feedScales
        let names = [preferred] + input.channels.filter { $0 != preferred }
        busy = true
        settingUp = true
        defer { settingUp = false; busy = false }
        do {
            let candidate = try await Task.detached(priority: .userInitiated) { () throws -> (String,ScopeAutoSetup)? in
                for name in names {
                    guard let i = input.channels.firstIndex(of:name), let signal = input.values[name] else { continue }
                    let scale = input.unit == ScopeFrame.estimatedMV && scales?.count == input.channels.count ? scales?[i] : nil
                    let resolution = input.unit == "code" ? 1 : scale?.mvPerCode ?? 0
                    let reduced=input.metadata.details["liveStride"] != nil
                    if !reduced,let plan = ScopeAutoSetup.measure(signal,resolution:resolution) { return (name,plan) }
                    if let live {
                        guard let copy = try DeskFeed.setupSignal(live,index:i,scale:scale,limit:limit,shared:shared) else {
                            throw ScopeError(L("Live history changed during setup. Try again."))
                        }
                        if (reduced || copy.count > signal.count), let plan=ScopeAutoSetup.measure(copy,resolution:resolution) {
                            return (name,plan)
                        }
                    }
                }
                return nil
            }.value
            guard !Task.isCancelled, page.id == id, preferred == triggerChannel else { return nil }
            guard let (name,plan) = candidate else {
                throw ScopeError(L("No stable repeating signal found. Check the connection or capture more cycles. Settings were kept."))
            }
            let hz = live.map {$0.rate.samplesPerSecond/plan.period} ?? input.intervalS.map { 1 / ($0 * plan.period) }
            var rate: RollingRate?
            var limited = false
            if let live {
                // Aim for 512 points per period and at least 32 across a short pulse.
                let target = live.rate.samplesPerSecond * max(512 / plan.period, 32 / plan.narrowWidth)
                rate = rates.first { $0.samplesPerSecond >= target } ?? rates.last
                limited = (rate?.samplesPerSecond ?? live.rate.samplesPerSecond) < target
            }
            // History is measurement input only. Keep the operator's time
            // window and trigger location independent of the detected period.
            let settings:TriggerSearch = {
                var measured=plan.settings(limit:input.count)
                measured.length=min(input.count,max(1,trigger.length))
                measured.position=trigger.position
                return measured
            }()
            let matches = try await Task.detached {
                guard settings.length <= input.count else { return TriggerSearch.Result(total:0,matches:[]) }
                return try settings.find(input.samples(name, 0..<input.count), limit:4096)
            }.value
            guard !Task.isCancelled, page.id == id else { return nil }
            let result = SetupResult(channel:name,frequency:hz,nextRate:rate,limited:limited)
            if name != triggerChannel {channelTriggers[triggerChannel]=trigger}
            select(name)
            plot = .time
            triggerChannel = name
            trigger = settings
            armed = true
            vertical[name] = Vertical(baseDivision:plan.division(rows:stacked ? visible.count:1),center:plan.center)
            self.matches=matches.matches
            totalMatches=matches.total
            matchIndex=preferredHit(matches,settings:settings,in:input)
            matchedSettings=matches.matches.isEmpty ? nil:(settings,name)
            lastSetup = result
            return result
        } catch {
            self.error = error.scopeDescription
            return nil
        }
    }

    func clearTrigger() {
        if !matches.isEmpty { status = L("Showing the full waveform") }
        matches = []
        matchedSettings = nil
        matchIndex = 0
        totalMatches = 0
        viewport = ScopeViewport(0..<frame.count)
        placeCursors()
    }

    func show(_ index: Int) {
        guard matches.indices.contains(index) else { return }
        matchIndex = index
        if frame.metadata.format=="live" { return }
        viewport = ScopeViewport(matches[index].range)
        placeCursors()
    }

    private func updateMatches(_ hits: TriggerSearch.Result?, applied: (TriggerSearch, String)?) {
        if frame.metadata.format=="live",let hits {
            applyFeedMatches(hits,applied:applied)
            return
        }
        matches = hits?.matches ?? []
        totalMatches = hits?.total ?? 0
        if matches.isEmpty { clearTrigger() }
        else {
            matchedSettings = applied
            show(0)
        }
    }

    func search(keepingView:Bool=false) {
        guard !locked else { return }
        if !keepingView {triggerPanned=false}
        if historySource != nil,retainedSamples>0,armed,historyView != nil || !keepingView {
            if historyView==nil {historyView=horizontalView}
            historyRevision+=1
            seekTrigger=true
            return
        }
        let settings = trigger, name = triggerChannel, source = frame, sourceID=page.id
        busy = true
        Task {
            defer { busy = false }
            do {
                let hits = try await Task.detached {
                    try settings.find(source.samples(name, 0..<source.count), limit: 4096)
                }.value
                guard settings==trigger,name==triggerChannel,sourceID==page.id else {return}
                if keepingView {
                    applyFeedMatches(hits,applied:(settings,name))
                } else {updateMatches(hits, applied: (settings, name))}
                status = hits.total == 0 ? L("No complete trigger records found") : L("Records found · {0}", hits.total)
            } catch { self.error = error.scopeDescription }
        }
    }

    // A new trigger can move the record within the page. Keep the selected
    // sample span and pan position, including across free-run frames.
    private func feedView(in bounds:Range<Int>) -> (view:ScopeViewport,a:Int,b:Int) {
        var view=ScopeViewport(bounds)
        if viewport.travel > 0 {
            view.set(first:bounds.lowerBound,count:viewport.range.count)
            view.pan(to:viewport.position)
        }
        func cursor(_ index:Int) -> Int {
            let shifted=index-viewport.range.lowerBound+view.range.lowerBound
            return min(bounds.upperBound-1,max(bounds.lowerBound,shifted))
        }
        if viewport.travel == 0 && bounds.count != viewport.bounds.count && !cursors {
            return (view,view.index(at:1.0/3),view.index(at:2.0/3))
        }
        return (view,cursor(a),cursor(b))
    }

    private func applyFeedMatches(_ hits:TriggerSearch.Result,applied:(TriggerSearch,String)?) {
        let index=preferredHit(hits,settings:applied?.0,in:frame)
        let bounds=frame.metadata.format=="live" ? 0..<frame.count : hits.matches.first?.range ?? 0..<frame.count
        let selection=feedView(in:bounds)
        matches=hits.matches
        totalMatches=hits.total
        matchIndex=index
        matchedSettings=matches.isEmpty ? nil:applied
        viewport=selection.view
        a=selection.a
        b=selection.b
    }

    private func install(_ next: DeskPage, hits: TriggerSearch.Result? = nil, applied: (TriggerSearch, String)? = nil,
                         remember: Bool = true,
                         preserve: Bool = false, resetRadio: Bool = true,
                         preserveFeedView: Bool = false,
                         scales: [CenteredLevels.Scale]? = nil, deep: Bool = false) {
        if !deep {coverDeep()}
        devices.displaying = false
        devices.back = nil
        devices.followStartup = false
        if sdRecording != nil && next.frame.metadata != page.frame.metadata {
            sdRecording=nil
            sdJointHistory=nil
            sdDuoHistory=nil
        }
        let previous = page
        let keep = preserve && previous.frame.count == next.frame.count && previous.frame.channels == next.frame.channels
        if !keep || previous.frame.unit != next.frame.unit || previous.frame.intervalS != next.frame.intervalS ||
            previous.frame.metadata.details["card"] != next.frame.metadata.details["card"] {
            channelTriggers.removeAll()
        }
        inputs = []
        feedScales = scales
        let channelsChanged=previous.frame.channels != next.frame.channels || previous.frame.unit != next.frame.unit
        if channelsChanged {liveLevels.removeAll()}
        #if PXIE_NATIVE_DESK && os(macOS)
        updateSharedLevels(next.sharedPeers,after:previous.sharedPeers)
        if let grid=next.sharedPeers?.grid {liveGrid=(next.id,grid)}
        #endif
        page = next
        if signalPage != nil { signalPage = nil }
        if signalReturn != nil { signalReturn = nil }
        if frame.intervalS == nil {
            if integrity.bitRateHz != nil { integrity.bitRateHz = nil }
            if pwm.nominalHz != nil { pwm.nominalHz = nil }
        }
        if previous.frame.unit != frame.unit {
            integrity.low = nil; integrity.high = nil
            pwm.threshold = nil; pwm.hysteresis = nil
        }
        prepareLogic(previous: previous.frame, preserve: keep)
        if previous.frame.intervalS != frame.intervalS { frequencyRange = nil }
        let names = channels
        hidden.formIntersection(names)
        if !names.contains(primary) || hidden.contains(primary) { primary = visible.first ?? names[0] }
        hidden.remove(primary)
        if !names.contains(secondary) || primary == secondary {
            secondary = names.first { $0 != primary } ?? primary
        }
        prepareRadio(previous: previous.frame, reset: resetRadio)
        prepareMeters(previous: previous)
        if previous.frame.intervalS != frame.intervalS {
            audio = .init()
            audioZoom = nil
            audioHarmonic = nil
        } else if previous.unit(primary) != page.unit(primary) || previous.frame.unit != frame.unit {
            audio.fullScale = nil
        }
        if !frame.channels.contains(triggerChannel) { triggerChannel = frame.channels[0] }
        if !frame.channels.contains(formula.primary) { formula.primary = frame.channels[0] }
        if !frame.channels.contains(formula.secondary) { formula.secondary = frame.channels.last ?? formula.primary }
        if next.math == nil { exportMath = false }
        if channelsChanged {
            lastSetup = nil
            vertical = [:]
            hidden = []
            memoryOverview=nil
            initialTrigger=nil
            if hits == nil, let m = page.metrics[triggerChannel] {
                trigger.level = m.midLevel
                trigger.hysteresis = m.peakToPeak * 0.01
                if frame.metadata.format=="live" {initialTrigger=(triggerChannel,trigger.level,trigger.hysteresis)}
            }
        }
        if frame.intervalS == nil && plot.needsClock || names.count < 2 && plot.needsPair { plot = .time }
        if !keep && frame.metadata.format=="live" {
            viewport=ScopeViewport(0..<frame.count)
            placeCursors()
        }
        if keep && preserveFeedView, let hits {
            applyFeedMatches(hits,applied:applied)
        } else if !keep || hits != nil || !matches.isEmpty { updateMatches(hits, applied: applied) }
        if trigger.length > frame.count && hits == nil && !preserve && frame.metadata.details["acquisition"] != "roll" {
            trigger.length = max(1, frame.count / 4)
            trigger.pretrigger = trigger.length / 4
        }
        if remember { rememberInput(frame) }
    }

    private func rememberInput(_ source: ScopeFrame) {
        serial += 1
        guard keepsRecentFrames else {return}
        history.insert(Saved(frame: source, serial: serial), at: 0)
        while history.count > 1 && (history.count > 20 ||
            history.reduce(0, { $0 + $1.frame.count * $1.frame.channels.count }) > 8_000_000) {
            history.removeLast()
        }
    }

    func restore(_ saved: Saved) {
        guard !locked else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                let next = try await Task.detached { try DeskPage(saved.frame) }.value
                lastRequest = nil
                appliedMath = nil
                install(next, remember: false)
                status = L("Restored frame #{0}", saved.serial)
            } catch { self.error = error.scopeDescription }
        }
    }

    func pinReference() {
        guard !locked else { return }
        let original = page, name = primary
        busy = true
        Task {
            defer { busy = false }
            do {
                reference = try await Task.detached { try DeskReference(original, channel: name) }.value
                showReference = true
                status = L("Pinned the full {0} page as reference, aligned by sample index", name)
            } catch { self.error = error.scopeDescription }
        }
    }

    func clearReference() {
        reference = nil
        status = L("Reference cleared")
    }

    func subtractReference() {
        guard let ref = activeReference, frame.channels.contains(primary), !frame.channels.contains("M") else { return }
        apply(DeskMath(operation: .subtract, primary: primary, secondary: ref.name, reference: ref))
    }

    func apply(_ math: DeskMath?) {
        guard !locked else { return }
        let input = frame
        busy = true
        Task {
            defer { busy = false }
            do {
                let result = try await Task.detached { try DeskPage(input, math: math) }.value
                appliedMath = math
                let previous = page
                page = result
                prepareMeters(previous: previous)
                if math?.reference != nil { showReference = false }
                if math != nil { select("M") }
                else {
                    exportMath = false
                    hidden.remove("M")
                    if primary == "M" { select(frame.channels[0]) }
                    if secondary == "M" { secondary = channels.first { $0 != primary } ?? primary }
                    if channels.count == 1 && plot.needsPair { plot = .time }
                    if channels.count == 1 { radio.setComplex(false, rate: frame.intervalS.map { 1 / $0 }) }
                }
                status = math == nil ? L("Math channel off") : L("Math channel updated")
            } catch { self.error = error.scopeDescription }
        }
    }

    func stop() {
        #if PXIE_NATIVE_DESK
        if squareLease != nil && squareMemory==nil {stopSquare();return}
        #endif
        if let memory=bufferCapture { memory.requestStop(); return }
        if let memory=liveActive {
            sdStopping=true
            memory.requestStop()
            status=L("Stopping…")
            return
        }
        if let opening=sdOpening {
            opening.requestStop()
            return
        }
        if sdTransfer?.canStopAfterStep==true {
            sdStopping=true
            status=L("Finishing the current preparation step…")
            return
        }
        if let stop = sdStop {
            if !sdStopping { sdStopping = true; stop.request(); status = L("Stopping…") }
            return
        }
        guard running else { return }
        work?.cancel()
        status = L("Stopping…")
    }

    #if os(macOS)
    func record() {
        guard !locked, request.source != .device else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = L("Start Recording")
        panel.message = L("Save each raw page in a new folder, up to {0} frames.", recordLimit)
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        do { acquire(loop: true, recording: try DeskRecording(parent: parent, limit: recordLimit)) }
        catch { self.error = error.scopeDescription }
    }
    #endif

    func autoScale() {
        // Skipped samples cannot tell the period of the signal.
        if let origin=deepOrigin,frame.metadata.details["liveStride"] != nil {
            deepScalePending=true
            moveHorizontal(origin.detail(horizontalView),panning:false)
            return
        }
        guard let index = page.index(primary), let metrics = page.metrics[primary] else { return }
        let scale = ScopeAutoScale(index: index, metrics: metrics, intervalS: frame.intervalS, bounds: recordRange)
        vertical = [:]
        plot = .time
        if let origin=deepOrigin,let shown=deepPage {
            var view=horizontalView
            view.set(first:shown.first+scale.range.lowerBound-origin.anchor+origin.place,count:scale.range.count)
            moveHorizontal(view,panning:false)
        } else {
            viewport = ScopeViewport(timeBounds)
            viewport.set(first: scale.range.lowerBound, count: scale.range.count)
            placeCursors()
        }
        if !locked && frame.channels.contains(primary) {
            triggerChannel = primary
            trigger.level = scale.level
            trigger.hysteresis = scale.hysteresis
        }
        status = L("AutoScale · {0} · {1} samples", primary, scale.range.count)
    }

    /// Explicitly loading a preset starts a reproducible record. Subsequent
    /// Single/Run actions should still continue the simulation from that page.
    func loadExample(_ setup: DeskRequest, view: DeskPlot, panel: Int) {
        guard !locked, setup.source == .simulation else { return }
        lastRequest = nil
        request = setup
        editChannel = "A0"
        capture.mode = .sample
        armed = false
        shareRun = false
        compare = false
        hidden = []
        vertical = [:]
        select("A0")
        setGate(.record)
        inspector = panel
        plot = view
        acquire(reuseDDC: false)
    }

    func acquire(loop: Bool = false, recording: DeskRecording? = nil, reuseDDC: Bool = true) {
        guard !locked, !loop || request.source != .device || request.monitorCache else { return }
        var initial = request
        if initial.source == .file, initial.file == nil { choose(); return }
        let converted = reuseDDC && followsDDC
        let previousRequest = converted ? inputs.first?.lastRequest : lastRequest
        let previousFrame = converted ? inputs.first?.page.frame ?? frame : frame
        if initial.source == .simulation && initial == previousRequest {
            initial.offset = previousFrame.first + previousFrame.count
        } else if initial.source == .simulation { initial.offset = 0 }
        let settings = capture
        let sameInputs = previousRequest.map { initial.hasSameInputs(as: $0) } ?? false
        if previousRequest != nil && !sameInputs || settings.mode == .roll { armed = false }
        let useMath = appliedMath?.reference == nil && sameInputs ? appliedMath : nil
        let sharing = loop && shareRun && initial.source != .device
        let follow = loop && initial.source == .file && initial.followLatest
        let monitor = loop && initial.source == .device
        let destination = sharedURL
        if follow, sharing, initial.file?.resolvingSymlinksInPath() == destination.resolvingSymlinksInPath() {
            error = L("Cannot follow and overwrite the same MCP snapshot.")
            return
        }
        let stream: DeskCapture
        let binding = devices.observation
        let applied = armed ? (trigger, triggerChannel) : nil
        do {
            stream = try DeskCapture(initial, settings: settings, loop: loop, recording: recording, math: useMath,
                                     search: applied?.0, triggerChannel: triggerChannel,
                                     converters: converted ? inputs.map(\.converter) : [],
                                     read: { shot in
                                         if shot.source == .device { return try binding.readCache(shot) }
                                         return try shot.acquire()
                                     })
        } catch { self.error = error.scopeDescription; return }
        if let recording {
            recordingFolder = recording.folder
            recorded = 0
        }
        running = loop || settings.mode == .average
        busy = !running
        status = monitor ? L("Monitoring cache (read only)") : loop ? L("Running continuously") : L("Reading…")
        work = Task {
            defer { running = false; busy = false; work = nil; if loop { shareRun = false } }
            var pages = 0
            var lastShare: TimeInterval = -.infinity
            var pending: ScopeFrame?
            @MainActor func publish(force: Bool = false) async throws {
                guard let next = pending, force || ProcessInfo.processInfo.systemUptime - lastShare >= 0.5 else { return }
                pending = nil
                try await Task.detached { try ScopeSnapshot.write(next, to: destination) }.value
                shared = true
                lastShare = ProcessInfo.processInfo.systemUptime
            }
            do {
                while !Task.isCancelled {
                    let interval:UInt64 = 1_000_000_000 / UInt64(max(1, fps))
                    let pause:UInt64 = monitor ? 500_000_000 :
                        (plot == .time || recording != nil ? interval : max(interval,previewDelay))
                    guard let update = try await stream.next() else {
                        try await publish()
                        try await Task.sleep(nanoseconds: pause)
                        continue
                    }
                    if recording != nil { recorded = update.ordinal }
                    try Task.checkCancellation()
                    guard let result = update.page else {
                        status = L("Averaging {0} / {1}", update.pending, settings.averages)
                        if !update.more {
                            status = L("Recording limit reached. The final {0} frames were excluded from averaging.", update.pending)
                            break
                        }
                        if follow { try await Task.sleep(nanoseconds: pause) }
                        continue
                    }
                    // Keep the last complete analysis visible during continuous
                    // simulation and replay, just as for the hardware preview.
                    var pendingKey=key
                    var prepared:Result<DeskPage.Analysis,Error>?
                    if loop,pages>0,plot != .time,result.frame.count==frame.count,
                       result.channels==channels,result.frame.intervalS==frame.intervalS,result.frame.unit==frame.unit {
                        pendingKey.id=result.id
                        pendingKey.logicOffset=0
                        pendingKey.signalOffset=0
                        if update.hits != nil || !matches.isEmpty {
                            let range=update.hits?.matches.first?.range ?? 0..<result.frame.count
                            if activeGate != .cursors {pendingKey.range=range}
                        }
                        prepared=await computeAnalysis(result,pendingKey)
                        try Task.checkCancellation()
                    }
                    // Preserve user-facing page size, seed and source settings.
                    // Roll can consume smaller chunks and averages use trial seeds.
                    var input = initial
                    input.record = update.input.record
                    input.offset = update.input.offset
                    request = input
                    lastRequest = converted ? nil : input
                    appliedMath = useMath
                    var parents = converted ? inputs : []
                    for (k, parent) in update.parents.enumerated() {
                        parents[k].replaceInput(parent, request: k == 0 ? input : nil)
                    }
                    let keepGate = sameInputs && reuseDDC && plot == .rf && radio.holdID != nil
                    if input.source == .file && !loop {revealRecording()}
                    install(result, hits: update.hits, applied: applied, remember: !converted,
                            preserve: keepGate || loop && pages > 0,
                            resetRadio: (!sameInputs || !reuseDDC) && pages == 0)
                    if !reuseDDC, !loop, input.source == .file, input.file?.pathExtension.lowercased() == "scope" {
                        restoreRadioHint()
                    }
                    if let root = parents.first {
                        inputs = parents
                        rememberInput(root.page.frame)
                    }
                    pages += 1
                    if loop {
                        if let prepared,pendingKey==key {
                            publishAnalysis(prepared,pendingKey)
                        } else {
                            liveQuery = key
                            await refreshAnalysis()
                            liveQuery = nil
                        }
                        if sharing { pending = selection.annotated(result.frame, analysis: current) }
                        try Task.checkCancellation()
                    }
                    try await publish()
                    if let recording { status = L("Recorded {0} / {1} frames", recorded, recording.limit) }
                    else if update.hits?.total == 0 { status = L("No complete trigger. Showing the entire page.") }
                    else if monitor { status = L("Read-only monitoring · {0} updates", pages) }
                    else if follow { status = L("Following file · {0} updates", pages) }
                    else if settings.mode == .average { status = L("Average of {0} frames · set {1}", settings.averages, pages) }
                    else { status = loop ? L("Frames read · {0}", pages) : L("Samples read · {0}", frame.count) }
                    if converted { status = L("DDC ×{0} · {1}", parents.count, status) }
                    guard loop, update.more else {
                        if loop && recording == nil { status = L("Playback ended · {0} frames", pages) }
                        break
                    }
                    try await Task.sleep(nanoseconds: pause)
                }
                if Task.isCancelled { status = L("Stopped") }
            } catch is CancellationError { status = L("Stopped") }
            catch { status = L("Acquisition stopped. Last frame retained."); self.error = error.scopeDescription }
            if recording != nil { recorded = await stream.ordinal }
            // A short replay can finish or an input can go idle before the
            // next half-second tick. Always flush the last displayed frame.
            do { try await publish(force: true) }
            catch { status = L("Failed to share the last frame."); self.error = error.scopeDescription }
        }
    }

    #if os(macOS)
    func exportSD200Arrays() {
        guard !locked, let item=sdRecording else {return}
        let segmented:Bool, fixture:Bool, name:String
        if let origin=SD200RecordOrigin(item) {
            let source=origin.provenance
            segmented=true
            fixture=source.encodedOrigin=="fixture"
            name="SD200-"+source.displayOrigin+"-"+source.cards.joined()+"-"+origin.fileSHA256.prefix(12)+".pxsegments"
        } else if item.supportsStreamArrays,let file=item.streamFile {
            if file.image != nil {
                guard let entry=shownMemory,entry.memory.folder==item.file.deletingLastPathComponent(),
                      entry.memory.wave(file.report.card)?.report==file.report else {return}
                chooseMemoryArrays(entry,card:file.report.card)
                return
            }
            segmented=false
            fixture=file.report.origin=="fixture"
            let tag=(fixture ? "SD200-fixture-":"SD200-")+item.sections.joined()+"-"+file.report.sha256.prefix(12)
            name=String(tag)+".pxadc"
        } else {return}
        let panel = NSOpenPanel()
        panel.title = segmented ? L("Choose a folder for all records"):L("Choose a folder for the complete stream")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let folder = panel.url, !locked else { return }
        let url=folder.appendingPathComponent(name)
        busy = true
        status = segmented ? L("Checking all records and exporting both inputs…"):L("Checking and exporting every retained stream sample…")
        Task {
            defer { busy = false }
            do {
                let count = try await Task.detached(priority:.userInitiated) {
                    if segmented {return try SD200RecordArrays.export(item,to:url,fixture:fixture).cards.count}
                    return try SD200StreamArrays.export(item,to:url,fixture:fixture).cards.count
                }.value
                status = L("Saved {0} arrays in {1}.", count,url.lastPathComponent)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch {
                status = segmented ? L("Record export stopped."):L("Stream export stopped.")
                self.error = error.scopeDescription
            }
        }
    }

    var canOpenAcquisitionRecording:Bool {
        guard !locked,!readingTables,!liveSaving,!sdStopping,liveActive==nil,bufferCapture==nil,
              continuous==nil,!fleet.busy,!showingStreamMemory,!showingClock else {return false}
        #if PXIE_NATIVE_DESK
        guard !scopeGroup.configuring,scopeGroup.softwareEntry==nil,!scopeGroup.anyRunning,!changingDriver,
              !scopeGroup.receivers.values.contains(where:{$0.openingRecords}) else {return false}
        #endif
        return true
    }

    func chooseAcquisitionRecording() -> Bool {
        guard canOpenAcquisitionRecording else {return false}
        let panel=NSOpenPanel()
        panel.title=L("Open acquisition recording")
        panel.allowedContentTypes=(Self.recordingExtensions+["scope","pxcap","json"]).compactMap {UTType(filenameExtension:$0)}
        panel.canChooseDirectories=true
        panel.canChooseFiles=true
        panel.treatsFilePackagesAsDirectories=false
        panel.resolvesAliases=false
        panel.allowsMultipleSelection=true
        panel.message=L("Select a recording or a folder of saved records. For a series, select consecutive .pxjoint groups or matching .pxfast pairs.")
        if let folder=sdFolder {panel.directoryURL=folder}
        guard panel.runModal() == .OK,canOpenAcquisitionRecording else {return false}
        openAcquisitionRecordings(panel.urls)
        return true
    }

    /// The two Record menus and File use identical selection and replay rules.
    func openAcquisitionRecordings(_ urls:[URL]) {
        guard canOpenAcquisitionRecording,let url=urls.first,urls.allSatisfy(\.isFileURL) else {return}
        if urls.count>1 {
            let types=Set(urls.map {$0.pathExtension.lowercased()})
            guard types==["pxjoint"] || types==["pxfast"] else {
                error=L("Select one recording, consecutive .pxjoint groups or matching .pxfast pairs.")
                return
            }
            openSD200(series:urls)
            return
        }
        if let folder=groupFolder(url) {openGroup(folder);return}
        if let folder=DeskPhaseArchive.folder(for:url) {openPhase(folder);return}
        if let folder=liveFolder(url) {openLive(folder);return}
        #if PXIE_NATIVE_DESK
        if url.hasDirectoryPath || [RecordFile.manifest,"capture.json"].contains(url.lastPathComponent) {
            let folder=url.hasDirectoryPath ? url:url.deletingLastPathComponent()
            guard [RecordFile.manifest,"capture.json"].contains(where:{
                FileManager.default.fileExists(atPath:folder.appendingPathComponent($0).path)
            }) else {error=SD200Recording.invalid.scopeDescription;return}
            scopeGroup.reconcile(fleet)
            guard let rx=scopeGroup.selected(fleet.selected) else {
                error=L("Select a module to replay a hardware trigger folder.")
                return
            }
            rx.openRecords(folder) { [weak self] failure in
                guard let self else {return}
                if let failure {self.error=failure;return}
                self.revealRecording()
                self.hardwareCanvas=true
            }
            return
        }
        #endif
        let ext=url.pathExtension.lowercased()
        if ["scope","pxcap"].contains(ext) {open(url)}
        else if ext=="json" || Self.recordingExtensions.contains(ext) {openSD200(url)}
        else {error=SD200Recording.invalid.scopeDescription}
    }
    private static let recordingExtensions=["pxlive", "pxgroup", "pxphase", "pxdepth", "pxstream", "pxedge", "pxfast", "pxjoint", "pxduo", "pxpassive", "pxinput", "pxmanual", "pxburst", "pxreturn"]
    #endif

    @Published var showingClock=false
    #if PXIE_NATIVE_DESK
    #if os(macOS)
    @Published private(set) var driverRequest:ExtensionRequest?
    @Published private(set) var driverMessage:String?

    @Published private(set) var driverProgress: DeskDriverStep?
    private var changingDriver: Bool { driverRequest != nil || continuingDriverUpdate }
    #else
    private var changingDriver: Bool { false }
    #endif

    @Published private(set) var resettingPair=false
    var recoveryAllowed:Bool {
        !locked && !waitingForDevice && !devices.scanning && !devices.rechecking &&
        !devicesSleeping && !changingDriver &&
        squareLease==nil && squareSource==nil && !squareStopping &&
        continuous==nil && liveActive==nil && bufferCapture==nil &&
        playback==nil && !liveSaving && request.source == .device
    }

    var selfTestAvailable:Bool {
        guard recoveryAllowed,let hardware,devices.observation.trusted==hardware,
              let target=try? SD200Target(hardware) else {return false}
        return target.canRestartForTest || recoverySetup != nil
    }

    func resetPair(_ snapshot:DeskObservation,selfTest:Bool=false) {
        guard recoveryAllowed,devices.observation==snapshot else {return}
        if selfTest {
            guard selfTestAvailable else {return}
            if let plan=recoverySetup {reinitialize(plan);return}
        }
        guard let pair=selfTest ? snapshot.trusted:snapshot.resetPair else {return}
        let old=Set(pair.cards.compactMap(\.serviceID))
        busy=true
        resettingPair=true
        hardware=nil
        sdDisconnected=false
        confirmSingle=false
        devices.resetInputPaths()
        devices.heldPlan=nil
        request.monitorCache=false
        status=L("Resetting both cards…")
        Task {
            var failure=false
            do {
                try await Task.detached(priority:.userInitiated) {
                    try TopazClient.retirePair(pair,reset:true,selfTest:selfTest)
                }.value
                // Termination is asynchronous. Never reuse a pre-reset proof.
                retiredDeviceEntries.formUnion(old)
                applyDeviceRead(.init(.interrupted),explicit:true)
                for _ in 0..<32 {
                    try await Task.sleep(nanoseconds:250_000_000)
                    if devicesSleeping {break}
                    let renewed=await Task.detached {
                        guard let cards=try? Chassis.scan().cards,cards.count==2 else {return false}
                        let services=Set(cards.compactMap(\.serviceID))
                        return services.count==2 && services.isDisjoint(with:old)
                    }.value
                    if renewed {break}
                }
            } catch {failure=true}
            resettingPair=false
            busy=false
            await refreshDevices(force:true)
            if failure {
                self.error=L("Reset could not finish. Stop other capture apps and check both cards before retrying.")
            } else if devices.observation.trusted == nil {
                self.error=L("Waiting for both cards. Reconnect the chassis and scan again.")
            } else {
                liveError=nil
                status=L("Cards connected. Reinitialize to continue.")
                if selfTest,let plan=recoverySetup,plan.startsCold,plan.supportsPassive,
                   plan.initial.cards.map(\.registryID)==pair.cards.map(\.registryID),
                   Set(plan.initial.cards.compactMap(\.serviceID)).isDisjoint(with:old) {
                    reinitialize(plan)
                }
            }
        }
    }

    var recoverySetup:DeskSetupPlan? {
        guard devices.state == .cold || devices.state == .ready,
              let hardware,let target=try? SD200Target(hardware) else {return nil}
        return setupPlan(target)
    }

    func reinitialize(_ plan:DeskSetupPlan) {
        guard recoveryAllowed,recoverySetup != nil,
              plan.accepts(devices.observation,a:devices.a,b:devices.b) else {return}
        let resume = !devices.bufferMode && liveRecording==nil && liveSetup != nil
        showingLive=false
        devices.displaying=true
        liveError=nil
        sdDisconnected=true
        prepareSD200Analog(plan,thenLive:resume)
    }

    #if os(macOS)
    @Published private(set) var continuingDriverUpdate = false
    private var upgradeCards: [UInt64]?
    private var upgradeDeadline: ContinuousClock.Instant?
    private var attemptedServices: [UInt64] = []
    @Published private(set) var repairingDriver=false
    @Published private(set) var releasingDrivers=false

    // Registration uses the package build. The user-client API stays at
    // v309 for both packages. Continue to check that API on every binding.
    var driverTargetBuild:Int {
        guard let installed=devices.observation.installed,installed.fleetDriver else {
            return SD200Target.versionNumber
        }
        return installed.number
    }
    var pendingFleetUpgrade:Bool {
        guard showingFleet,devices.observation.installed?.fleetDriver==true,
              let cards=devices.observation.status?.cards,!cards.isEmpty else {return false}
        return cards.allSatisfy {$0.probe["ProbeVersion"]==SD200Target.versionNumber && $0.probe["FleetProtocol"]==nil}
    }
    var replacingDriver:Bool {
        driverRequest != nil || releasingDrivers || driverProgress != nil || resettingPair
    }
    var mayRemoveDriver:Bool {
        guard !fleet.usingHardware,driverRequest==nil,!releasingDrivers,!locked,!waitingForDevice,!devices.scanning,
              squareSource==nil,squareLease==nil,!squareStopping,liveActive==nil,bufferCapture==nil,
              continuous==nil,!resettingPair,
              DeskDriverEntry.canRemove(driverCheck,target:driverTargetBuild) else {return false}
        switch driverStep {
        case .previousUpdate,.reconnect,.approval: return true
        case .update,.reactivate: return driverMessage != nil
        default: return false
        }
    }

    func openDriverRepair() {
        continuingDriverUpdate=true
        repairingDriver=true
        driverMessage=nil
        openDriverSettings()
    }

    func retryDriverCheck() {
        guard driverRequest==nil,!releasingDrivers,!locked,!devices.scanning else {return}
        attemptedServices=[]
        driverMessage=nil
        rescanDevices()
    }

    var driverStep: DeskDriverStep? {
        guard devices.state == .noService || devices.state == .incompatible || pendingFleetUpgrade ||
              (continuingDriverUpdate && devices.state.awaitingDriverPair) else { return nil }
        let versions = devices.observation.status?.cards.map { $0.probe["ProbeVersion"] } ?? []
        if versions.compactMap({$0}).contains(where:{$0>SD200Target.versionNumber}) {return .newerApp}
        let step = DeskDriverStep.resolve(driverCheck, target: driverTargetBuild,
                                          versions: versions, incompatible: devices.state == .incompatible || pendingFleetUpgrade)
        if step == .newerApp || step == .restart { return step }
        if case .previousUpdate = step, driverRequest == nil, driverProgress != .restart { return step }
        return driverProgress ?? step.recovering(repairingDriver)
    }

    func openDriverSettings() {
        if let url = URL(string:"x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    func enableDriver() {
        guard driverStep == .install || driverStep == .update || driverStep == .reactivate else {return}
        requestDriver(activate:true)
    }

    func removeDriver(confirmed:DeskDriverCheck) {
        guard mayRemoveDriver,driverCheck==confirmed else {return}
        requestDriver(activate:false)
    }

    private func requestDriver(activate:Bool) {
        guard !fleet.usingHardware,!locked,!waitingForDevice,!devices.scanning,driverRequest==nil,!releasingDrivers else {return}
        do { try SD200Plan.checkedHost() } catch { driverMessage = error.scopeDescription; return }
        driverMessage = nil
        continuingDriverUpdate=true
        if activate {
            if !showingFleet && !devices.bufferMode && liveRecording == nil && playback == nil { presentLive() }
            rememberUpgradeCards()
            attemptedServices=[]
        } else {
            repairingDriver=true
            upgradeCards=nil
            upgradeDeadline=nil
        }
        driverProgress = activate ? .checking : .removingDriver
        driverRequest = ExtensionRequest { [weak self] message, code in
            Task { @MainActor in
                guard let self, let request = self.driverRequest else { return }
                guard let code else {
                    let approval:DeskDriverStep = activate ? .approval : .confirmRemoval
                    if self.driverProgress != approval {
                        self.driverProgress = approval
                        self.openDriverSettings()
                    }
                    return
                }
                self.driverRequest = nil
                if code != 0 {
                    self.upgradeCards = nil
                    if !activate {
                        self.driverMessage = request.extensionNotFound ? nil :
                            L("macOS did not finish removal. Check ScopeDesk in Driver Extensions.")
                    } else {
                        self.driverMessage = request.extensionNotFound
                            ? L("Activation failed (Code 4). Check Driver Extensions and use the copy of ScopeDesk in Applications.")
                            : message
                    }
                    self.driverProgress = nil
                    self.rescanDevices()
                    return
                }
                if request.restartRequired {
                    self.upgradeCards = nil
                    self.driverProgress = .restart
                } else if activate {
                    self.verifyReplacement()
                } else {
                    self.driverProgress=nil
                    self.clearDriverInfo()
                }
                self.rescanDevices()
            }
        }
        driverRequest?.submit(activate:activate)
    }

    private func rememberUpgradeCards() {
        guard showingLive, liveRecording == nil, playback == nil,
              let cards = devices.observation.status?.cards, cards.count == 2 else { return }
        upgradeCards = cards.map(\.registryID)
        upgradeDeadline = .now.advanced(by: .seconds(120))
    }

    private func verifyReplacement() {
        guard driverProgress != .verifying else { return }
        driverProgress = .verifying
        Task { [weak self] in
            for _ in 0..<6 {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                guard let self, self.driverProgress == .verifying else { return }
                if self.devices.state.linked || self.locked || self.devicesSleeping { break }
                self.rescanDevices()
            }
            if self?.driverProgress == .verifying { self?.driverProgress = nil }
        }
    }

    func resumeDriverUpgrade(_ entries: [DeskDriverEntry]) {
        if case .previousUpdate = driverStep {
            continuingDriverUpdate = true
            return
        }
        if driverStep == .attach { driverMessage = nil }
        guard !fleet.usingHardware, !locked, !waitingForDevice, !releasingDrivers, driverRequest == nil, driverProgress != .restart,
              devices.state == .incompatible, let status = devices.observation.status,
              let old=status.cards.first?.probe["ProbeVersion"],old<SD200Target.versionNumber,
              entries.contains(.init(build: driverTargetBuild, state: .enabled)) else { return }
        let services = status.cards.compactMap(\.serviceID)
        guard services.count == 2, services != attemptedServices else { return }
        if upgradeCards == nil { rememberUpgradeCards() }
        guard DeskDriverEntry.canRetire(entries, target: driverTargetBuild, cards: status.cards) else { return }
        attemptedServices = services
        continuingDriverUpdate=true
        releasingDrivers=true
        verifyReplacement()
        Task {
            do {
                try await Task.detached(priority: .userInitiated) { try TopazClient.retirePair(status) }.value
            } catch {
                if !devices.state.linked {
                    driverProgress=nil
                    driverMessage = L("Both cards could not be released. Close other capture apps and retry, or remove the driver.")
                }
            }
            releasingDrivers=false
            rescanDevices()
        }
    }

    func finishDriverUpgrade(_ result: DeskObservation) {
        guard result.state.linked, driverRequest == nil, devices.observation == result else { return }
        defer { upgradeCards = nil; upgradeDeadline = nil; attemptedServices = [] }
        guard let expected = upgradeCards, let deadline = upgradeDeadline, ContinuousClock.now < deadline,
              showingLive, !devices.bufferMode, request.source == .device, !locked, !waitingForDevice,
              playback == nil, liveRecording == nil, liveActive == nil,
              result.trusted?.cards.map(\.registryID) == expected, tablePreview == .loaded,
              liveTarget != nil else { return }
        presentLive()
    }

    func clearResolvedDriverRequest() {
        guard (devices.state.linked && !pendingFleetUpgrade) || devices.state == .modules, driverRequest == nil else { return }
        if continuingDriverUpdate { continuingDriverUpdate = false }
        if repairingDriver { repairingDriver=false }
        if driverProgress != nil { driverProgress = nil }
        if driverMessage != nil { driverMessage = nil }
    }
    #endif

    @Published private var lastClockNote:DeskProbeChain.Note?
    @Published private(set) var clockLoading=false
    private var clockLoadID:UUID?
    var clockNote:DeskProbeChain.Note? {
        guard let note=lastClockNote else {return nil}
        if locked && hardware==nil {return note}
        guard !waitingForDevice,let hardware,
              note.registryIDs==hardware.cards.map(\.identity),
              note.bindings==hardware.cards.compactMap(\.serviceID).map({"0x"+String($0,radix:16)}),
              let order=JointSeriesPass.confirmed(hardware.cards.map(\.probe)),
              note.bandwidthMHz==JointSeriesPass.clockFront(hardware.cards.map(\.probe))?.bandMHz,
              note.referenceTicks.map(\.last)==order.map({Optional($0.last)}),
              note.round==order.first?.number,note.oscillator?.matches(hardware.cards.map(\.probe))==true
        else {return nil}
        return note
    }
    @Published private(set) var clockMessage:String?
    var clockTarget:SD200Target? {
        guard !waitingForDevice,!verifyAfterWake,let hardware,let t=try? SD200Target(hardware),
              SD200ClockSession.next(t) != nil else {return nil}
        return t
    }
    var clockPending:Int? {clockTarget.flatMap(SD200ClockSession.next)}
    var hasClock:Bool {hardware?.cards.contains(where:{$0.probe["OscStep"] != nil})==true}
    func presentClock() {
        presentClock { try SD200ClockSession.restoredNote($0) }
    }

    /// Presentation only. Even after restoring the chart, the capture
    /// command independently opens and checks the complete predecessor.
    func presentClock(recover:@escaping @Sendable (SD200Target)throws->DeskProbeChain.Note) {
        guard !locked else {return}
        clockLoadID=nil
        clockLoading=false
        clockMessage=nil
        showingClock=true
        guard hasClock,clockNote==nil,!waitingForDevice,
              let hardware,let target=try? SD200Target(hardware) else {return}
        let id=UUID()
        clockLoadID=id
        clockLoading=true
        Task {
            let saved=try? await Task.detached(priority:.userInitiated) {
                try recover(target)
            }.value
            guard clockLoadID==id else {return}
            clockLoadID=nil
            clockLoading=false
            guard showingClock,self.hardware?.cards==target.cards else {return}
            lastClockNote=saved
            if clockNote==nil {clockMessage=DeskClockEvidence.invalid.scopeDescription}
        }
    }

    /// Never initiate hardware work for a review. Closing the wizard or
    /// changing the selected recording invalidates an outstanding result.
    func reviewClock() {
        guard showingClock,!locked,!clockLoading,!liveUnsaved,let note=clockNote,
              note.oscillator?.verifiedAgainstPilot==true else {return}
        let id=UUID(),previous=page.id
        clockLoadID=id
        clockLoading=true
        clockMessage=nil
        Task {
            defer {
                if clockLoadID==id {clockLoading=false;clockLoadID=nil}
            }
            do {
                let (selected,output)=try await Task.detached(priority:.userInitiated) {
                    let result=try SD200ClockSession.review(note)
                    let frame=try DeskAperture.frame(result.source,result.report,slot:result.slot,page:result.page)
                    return (result,try DeskPage(frame))
                }.value
                guard clockLoadID==id,showingClock,!locked,!liveUnsaved,clockNote==note,page.id==previous
                else {throw DeskClockEvidence.invalid}
                sdFolder=selected.source.file.deletingLastPathComponent()
                sdPage=selected.page
                showingClock=false
                installCorrected(selected,output)
            } catch {
                if clockLoadID==id,showingClock {clockMessage=error.scopeDescription}
            }
        }
    }

    func runClock(_ n:Int,wiring:String?=nil) {
        guard showingClock,!locked,!clockLoading,let t=clockTarget,n==SD200ClockSession.next(t),
              n==1 || clockNote?.round==n-1 else {return}
        if n==1 {lastClockNote=nil}
        let stop=SD200Stop()
        sdStop=stop;sdStopping=false;sdDisconnected=false
        armed=false;busy=true;clockMessage=nil;hardware=nil
        status=L("Checking the clock and reference · step {0}",n)
        Task {
            defer {
                sdStop=nil;sdStopping=false;busy=false
                scheduleInventory()
            }
            do {
                let (output,page)=try await Task.detached(priority:.userInitiated) {
                    let previous=try SD200ClockSession.predecessor(t,round:n)
                    let session=try SD200ClockSession(t,round:n,previous:previous,wiring:wiring)
                    let value=try session.capture(stop:stop)
                    let item=value.recording
                    return (value,try DeskPage(item.frame(page:item.focus)))
                }.value
                let file=output.recording
                hardware=output.status
                lastClockNote=output.note
                sdFolder=file.file.deletingLastPathComponent()
                showSD200(file,file.focus,page)
                status=n==4 ? L("Same-node phase checked · open Align for the corrected samples"):
                    L("Clock session · group {0} saved",n)
            } catch {
                let message:String
                switch error {
                case ClockDeskew.Reject.carrier:
                    message=wiring.map(DeskClockEvidence.isPulse)==true ?
                        L("No stable PFI 1 transitions. The clock settings were not changed in this step."):
                        L("No stable 100 MHz reference. The clocks were left unchanged for this step.")
                case ClockDeskew.Reject.repeatability:
                    message=L("The four segments disagree. Check the reference and probe contact.")
                case ClockDeskew.Reject.response:
                    message=L("The measured phase step is outside the allowed response. No correction was sent.")
                case ClockDeskew.Reject.verification:
                    message=L("The final phase measurement did not pass. No synchronized result was issued.")
                default:message=error.scopeDescription
                }
                clockMessage=message;status=message
            }
        }
    }
    #endif

    #if PXIE_NATIVE_DESK
    // Hardware and Live share a binding. One owner at a time controls the pin.
    @Published private(set) var squareSources=Set<String>()
    var squareSource:String? { squareSources.isEmpty ? nil : squareSources.sorted().joined() }
    @Published private var acknowledgedSquares=Set<String>()
    @Published private var closingSquares=Set<String>()
    private var squareLeases=[String:TopazClient.SquareLease]()
    private var squareJobs=[String:Task<Bool,Never>]()
    private var ringOutputs=[String:RollingMemory]()
    private var transferringSquares=Set<String>()
    var squareLease:TopazClient.SquareLease? {squareLeases.values.first}
    var squareStopping:Bool {!closingSquares.isEmpty}
    var squareActive:Bool {!squareSources.isEmpty && squareSources.allSatisfy(squareIsActive)}
    func squareIsActive(_ name:String)->Bool {
        acknowledgedSquares.contains(name) || ringOutputs[name]?.calibrationActive==true
    }
    var hasModuleOutputs:Bool {
        #if os(macOS)
        return inGroupWorkspace && squareMemory==nil
        #else
        return false
        #endif
    }
    var squareNames:[String] {
        #if os(macOS)
        if hasModuleOutputs {
            let names=fleet.rows.map {DeskLiveGroup.roles[$0.id.port] ?? $0.id.label}
            return Array(Set(names).union(squareSources)).sorted()
        }
        #endif
        return Array(Set(["A","B"]).union(squareSources)).sorted()
    }
    #if os(macOS)
    func outputRow(_ name:String)->FleetDevice? {
        let matches=fleet.rows.filter {(DeskLiveGroup.roles[$0.id.port] ?? $0.id.label)==name}
        guard matches.count==1,let row=matches.first,row.id.valid,row.state == .ready,
              row.passiveSquare,row.front?.field==PXIeRollingFront,row.referenceLocked,
              row.outputNotice==nil,row.adcCheckNotice==nil else {return nil}
        return row
    }
    #endif
    private var squareBinding:DeskBinding?
    private var squareMemory:RollingMemory? {liveActive ?? bufferCapture}

    var squareCard:String? {
        guard (!locked || liveActive != nil),liveActive?.stopRequested != true,!readingTables,!waitingForDevice,!verifyAfterWake,
              !devices.scanning,!devices.rechecking,!sdStopping,request.source == .device,
              let hardware,devices.observation.trusted==hardware,
              let target=try? SD200Target(hardware) else {return nil}
        let name=showingLive && liveCard != "AB" ? liveCard:devices.selectedCard ?? "A"
        return target.canDrivePFI(name) ? name:nil
    }

    func squareCompatible(_ cards:String)->Bool {
        guard let source=squareSource else {return !squareStopping}
        return !squareStopping && (cards=="AB" || cards==source) && squareBinding==devices.observation.binding
    }

    private func routeSquare(_ memory:RollingMemory,card:String) {
        memory.setCalibration(squareSources.contains(card=="AB" ? "A":card))
        memory.companion?.setCalibration(squareSources.contains("B"))
    }

    func stopSquare(_ card:String? = nil) {
        if let card {
            guard squareSources.remove(card) != nil else {return}
        } else {squareSources.removeAll()}
        if let memory=squareMemory {routeSquare(memory,card:liveCard)}
        let names=card.map {[$0]} ?? Array(Set(squareLeases.keys).union(ringOutputs.keys))
        for name in names {
            ringOutputs.removeValue(forKey:name)?.setCalibration(false)
            acknowledgedSquares.remove(name)
            if let lease=squareLeases[name] {closingSquares.insert(name);lease.stop()}
        }
        if squareSources.isEmpty {squareBinding=nil}
    }

    func canStartSquare(_ name:String)->Bool {
        guard !squareSources.contains(name),!closingSquares.contains(name),!transferringSquares.contains(name),squareLeases[name]==nil,
              bufferCapture==nil,playback==nil,liveRecording?.replay != true else {return false}
        #if os(macOS)
        if hasModuleOutputs {
            guard !locked,!devicesSleeping,!replacingDriver,!waitingForDevice,!verifyAfterWake,!readingTables,deviceRead==nil,
                  !sdStopping,!devices.rechecking,let row=outputRow(name),
                  !fleet.groups.contains(where:{$0.members.contains(where:{$0.id==row.id && $0.loadMask != nil})}),
                  !scopeGroup.receivers.values.contains(where:{$0.id==row.id && ($0.running || $0.outputUncertain)}) else {return false}
            if let ring=fleet.rollingOutput(row.id) {return !ring.stopRequested}
            return !fleet.reserved.contains(row.id)
        }
        #endif
        guard ["A","B"].contains(name),!squareStopping,squareCard != nil,
              let binding=devices.observation.binding,liveTarget?.canDrivePFI(name)==true else {return false}
        if let memory=liveActive {
            // Each board owns a separate control page during paired Live.
            // Never open a second standalone lease alongside a running capture.
            guard squareLease==nil,squareBinding==nil || squareBinding==binding else {return false}
            return liveCard=="AB" ? memory.companion != nil : name==liveCard
        }
        #if os(macOS)
        // A fleet run owns its driver clients. It has no standalone PFI
        // handoff while receiving. A direct Live ring routes it above.
        guard !fleet.usingHardware else {return false}
        #endif
        guard squareSources.isEmpty,squareLease==nil else {return false}
        return true
    }

    func startSquare(_ name:String) {
        guard canStartSquare(name) else {return}
        #if os(macOS)
        if hasModuleOutputs,let row=outputRow(name) {
            let id=row.id
            if let memory=fleet.rollingOutput(id) {
                driveRing(name,id:id,memory:memory)
            } else {
                guard fleet.claimSquare(id) else {return}
                squareBinding=devices.observation.binding
                squareSources.insert(name)
                beginSquare(name,module:id,expected:nil)
            }
            return
        }
        #endif
        guard let binding=devices.observation.binding else {return}
        sdDisconnected=false
        squareBinding=binding
        squareSources.insert(name)
        if let memory=liveActive {routeSquare(memory,card:liveCard)}
        else {resumeSquare()}
    }

    #if os(macOS)
    func moveRollingOutputs(_ pins:Set<FleetBinding>) {
        for id in pins {
            let name=DeskLiveGroup.roles[id.port] ?? id.label
            guard ringOutputs[name] != nil,squareSources.contains(name) else {continue}
            if let ring=fleet.rollingOutput(id) {driveRing(name,id:id,memory:ring)}
            else {stopSquare(name)}
        }
    }
    private func driveRing(_ name:String,id:FleetBinding,memory:RollingMemory) {
        ringOutputs[name]=memory
        squareSources.insert(name)
        memory.setCalibration(true)
        // A channel can finish before its peers. A later run must never
        // inherit an output request from a released DMA mapping.
        Task { [weak self,weak memory] in
            while let self,let memory,self.ringOutputs[name]===memory {
                if self.fleet.rollingOutput(id) !== memory && !self.fleet.changingRate.values.contains(where:{$0.contains(id)}) {
                    self.stopSquare(name)
                    return
                }
                try? await Task.sleep(nanoseconds:100_000_000)
            }
        }
    }

    // Only transfer pins on the cards entering this rolling run. Keep the
    // other heartbeats running and wait for verified release before DMA.
    func releaseToRolling(_ pins:Set<FleetBinding>) async throws {
        let names=pins.map {DeskLiveGroup.roles[$0.port] ?? $0.label}
        guard pins.allSatisfy({outputRow(DeskLiveGroup.roles[$0.port] ?? $0.label)?.id==$0}),
              names.allSatisfy({squareJobs[$0] != nil && acknowledgedSquares.contains($0)}) else {
            throw SD200Plan.changed
        }
        transferringSquares.formUnion(names)
        closingSquares.formUnion(names)
        let jobs=names.compactMap {squareJobs[$0]}
        for name in names {squareLeases[name]?.stop()}
        var ok=true
        for job in jobs {if await !job.value {ok=false}}
        guard ok else {throw SD200Plan.changed}
    }
    func finishRollingTransfer(_ pins:Set<FleetBinding>,commit:Bool) {
        for id in pins {
            let name=DeskLiveGroup.roles[id.port] ?? id.label
            guard transferringSquares.remove(name) != nil,squareSources.contains(name) else {continue}
            if commit,let memory=fleet.rollingOutput(id) {driveRing(name,id:id,memory:memory)}
            else {stopSquare(name)}
        }
    }

    private func squareModule(_ name:String,expected:InstrumentStatus)->FleetBinding? {
        guard liveTarget?.passiveLive==true,let controller=expected.controllers?.first,
              let card=expected.cards.first(where:{$0.port==(name=="A" ? 2:3)}),
              card.probe["PassiveTriggerProtocol"]==1,let port=card.port,
              let service=card.serviceID,let bridge=card.switchID else {return nil}
        let id=FleetBinding(switchID:bridge,controller:controller.registryID,port:port,
                            registryID:card.registryID,serviceID:service,bdf:card.bdf)
        return id.valid ? id:nil
    }
    #endif

    func resumeSquare() {
        guard squareSources.count==1,ringOutputs.isEmpty,transferringSquares.isEmpty,let name=squareSource,squareLease==nil,!locked,!squareStopping,
              let expected=hardware,devices.observation.trusted==expected,
              squareBinding==devices.observation.binding,liveTarget?.canDrivePFI(name)==true else {return}
        #if os(macOS)
        guard !fleet.usingHardware else {return}
        let module=squareModule(name,expected:expected)
        if let module,!fleet.claimSquare(module) {stopSquare(name);return}
        beginSquare(name,module:module,expected:expected)
        #else
        beginSquare(name,expected:expected)
        #endif
    }

    private func beginSquare(_ name:String,module:FleetBinding?=nil,expected:InstrumentStatus?) {
        #if os(macOS)
        let generation=FleetNative.coordinator.generation
        #endif
        let lease=TopazClient.SquareLease(name)
        squareLeases[name]=lease
        let pulse=Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds:100_000_000)
                guard !Task.isCancelled,let self,self.squareLeases[name]===lease,
                      !self.closingSquares.contains(name) else {return}
                if lease.renew(),!self.acknowledgedSquares.contains(name) {self.acknowledgedSquares.insert(name)}
            }
        }
        squareJobs[name]=Task {
            defer {
                pulse.cancel()
                #if os(macOS)
                if let module {fleet.releaseSquare(module)}
                #endif
                squareLeases[name]=nil
                squareJobs[name]=nil
                acknowledgedSquares.remove(name)
                closingSquares.remove(name)
                if squareSources.isEmpty {squareBinding=nil}
            }
            do {
                try await Task.detached(priority:.userInitiated) {
                    #if os(macOS)
                    if let module {
                        let scan=try Chassis.scan()
                        try scan.verifyBackplaneInventory()
                        _=try scan.fleetEndpoint(module)
                        try LiveRefRun.continuousSquare(module,beat:lease,generation:generation)
                        return
                    }
                    #endif
                    guard let expected else {throw SD200Plan.changed}
                    try TopazClient.square(lease,expected:expected)
                }.value
                if !closingSquares.contains(name) || !squareSources.contains(name) {
                    squareSources.remove(name)
                    status=L("PFI 1 · {0} · output released",name)
                    scheduleInventory()
                }
                return true
            } catch {
                squareSources.remove(name)
                status=L("PFI 1 release unconfirmed. Check the card before reconnecting.")
                self.error=status+" "+error.scopeDescription
                scheduleInventory()
                return false
            }
        }
    }

    private func handoffSquare(_ memory:RollingMemory,card:String,target:SD200Target) async throws -> SD200Target {
        guard let source=squareSource else {return target}
        var current=target
        let names=squareSources
        if !squareLeases.isEmpty {
            guard ringOutputs.isEmpty,Set(squareJobs.keys)==names else {throw SD200Plan.changed}
            closingSquares.formUnion(names)
            let jobs=Array(squareJobs.values)
            squareLeases.values.forEach {$0.stop()}
            var released=true
            for job in jobs {if await !job.value {released=false}}
            guard released else {throw SD200Plan.changed}
            #if os(macOS)
            // The receiving card may have published new hardware references
            // while the other module held the pin. Recheck both attachments.
            let refreshed=try await Task.detached(priority:.userInitiated) {
                try SD200Target(InstrumentStatus.scan())
            }.value
            guard refreshed.cards.map(\.attachment)==target.cards.map(\.attachment),
                  names.allSatisfy({refreshed.canDrivePFI($0)}) else {throw SD200Plan.changed}
            current=refreshed
            #endif
        }
        guard squareSource==source,squareCompatible(card),names.allSatisfy({liveTarget?.canDrivePFI($0)==true}),
              !memory.stopRequested else {throw SD200Plan.changed}
        routeSquare(memory,card:card)
        return current
    }
    #endif

    @Published var showingLive=false
    @Published var hardwareCanvas=false
    var draggingHardwareAxis=false
    var livePort:Int?
    #if PXIE_NATIVE_DESK && os(macOS)
    let scopeGroup=DeskScopeGroup()
    @Published var groupStream=false
    var inGroupWorkspace:Bool {
        !showingFleet && (hardwareCanvas || (groupStream && showingLive && playback==nil && liveRecording?.replay != true))
    }
    // Labels on the analysis model refer to the selected physical input.
    // The raw archive names remain untouched.
    var liveGrid:(page:UUID,axis:ScopeGrid)?
    var openingPeers:ScopePeers?
    func liveProbes(_ factors:[Int]) {
        guard factors.count==frame.channels.count,liveProbeFactors != factors,
              factors.count==2 || (factors.count==1 && frame.metadata.details["sampledInput"] != nil) else {return}
        liveProbeFactors=factors
    }
    func openGroupStream(automatic:Bool=false) {
        guard !locked,!readingTables,!scopeGroup.anyRunning,playback==nil,liveActive==nil else {return}
        devices.followStartup=false
        devices.bufferMode=false
        showingFleet=false
        hardwareCanvas=false
        groupStream=true
        showingLive=true
        if !fleet.inUse(fleet.selected.id),fleet.selected.buffer != nil {
            fleet.edit {$0.buffer=nil}
        }
        scopeGroup.leavePhase(fleet)
        if automatic {scopeGroup.requestLive(fleet)}
    }
    // The original point-capture, output handoff and paired archive
    // commands have a fixed transport. Do not infer a slot from scan order,
    // or silently issue a shared pulse for independent inputs.
    func directCommand(_ plan:FleetPlan)->String? {
        let pins=plan.members.map(\.id)
        guard plan.buffer==nil,plan.members.count==1 ||
              (plan.members.count==2 && plan.source?.port==2 && plan.timing == .sharedStart),
              let cards=devices.observation.status?.cards,cards.map(\.port)==[2,3],liveTarget != nil,
              pins.allSatisfy({pin in cards.contains {
                $0.port==pin.port && $0.registryID==pin.registryID && $0.serviceID==pin.serviceID
              }}) else {return nil}
        return DeskLiveGroup(ports:Set(pins.map(\.port))).command
    }
    // A standalone module lease owns only its own card. Legacy chassis-wide
    // leases, stale services and a PFI handoff in progress cannot be shared.
    var independentSquareModule:FleetBinding? {
        guard let name=squareSource,squareActive,squareLease != nil,squareCompatible(name),
              let hardware,let module=squareModule(name,expected:hardware),fleet.squareModules.contains(module)
        else {return nil}
        return module
    }
    func readyDirectCommand(_ plan:FleetPlan)->String? {
        guard !locked,!readingTables,!fleet.usingHardware,liveActive==nil,bufferCapture==nil,plan==fleet.selected,
              let role=directCommand(plan),let first=plan.ordered.first,
              squareCompatible(role),liveTarget?.liveAvailable(card:role,rate:first.rate)==true
        else {return nil}
        return role
    }
    @discardableResult func useDirectPlan(_ plan:FleetPlan)->Bool {
        guard let role=readyDirectCommand(plan),let first=plan.ordered.first else {return false}
        liveCard=role
        liveRate=first.rate
        liveCapacity=first.windowMiB
        return true
    }
    var showSoftwareTriggerOnReturn=false
    // Reserve the same trailing space so changing acquisition modes does
    // not reflow the plot tabs or shift the language and export menus.
    var liveActionsWidth:CGFloat=0
    // The part after the trigger switch, so the switch does not move either.
    var liveRunWidth:CGFloat=0
    var triggerPlot:DeskPlot?
    // Keep the open inspector tab when changing the trigger mode.
    var triggerTab:Int?
    func resumeLiveAfterTrigger(binding:DeskBinding?) {
        if liveRecording==nil && (groupStream || (fleetPreferred && squareSource==nil)) {
            openGroupStream(automatic:true)
            return
        }
        hardwareCanvas=false
        if !groupStream {presentLive()}
        // Only this explicit return replaces the frozen rolling buffer.
        // Manual restarts still use the unsaved-history confirmation.
        guard let binding,devices.observation.binding==binding else {
            liveError=SD200Plan.changed.scopeDescription
            return
        }
        if !fleet.usingHardware && !showingFleet && !liveSaving &&
            liveRecording?.replay != true {
            startLive(replacing:true)
        }
    }

    func enterHardwareCanvas() {
        guard !sdStopping,playback==nil,!readingTables,!fleet.usingHardware,
              !locked || liveActive != nil else {return}
        guard continuous==nil else {error=L("Stop recording");return}
        // Rolling Live releases its pins during shutdown. Reopen only a
        // previously requested single output, on its exact driver binding.
        if let name=squareSource,fleet.squareModules.isEmpty,let hardware,squareModule(name,expected:hardware)==nil {
            stopSquare()
        }
        devices.followStartup=false
        scopeGroup.cancelLive()
        if liveActive != nil {
            settingsAfterLive = .triggerLive
            stop()
            return
        }
        showingFleet=false
        hardwareCanvas=true
    }
    #endif
    // A hardware record can use rates that rolling DMA cannot sustain.
    private var triggerDividerOverride:Int?
    var triggerDivider:Int {triggerDividerOverride ?? liveRate.divisor}
    func selectTriggerRate(_ rate:RollingRate?) {
        guard let rate else {triggerDividerOverride=1;return}
        if RollingRate.choices(paired:liveCard=="AB",version:liveTarget?.version).contains(rate) {
            triggerDividerOverride=nil
            liveRate=rate
        } else {
            triggerDividerOverride=rate.divisor
        }
    }
    @Published var liveRate=RollingRate.mb200 {
        didSet {if oldValue != liveRate {triggerDividerOverride=nil}
            if liveCapacity<liveRate.minimumWindowMiB {liveCapacity=liveRate.minimumWindowMiB}}
    }
    @Published var liveCapacity=128
    var bufferReference: DeskBufferReference?
    @Published private(set) var bufferCapture: RollingMemory?
    @Published private(set) var liveGroup=DeskLiveGroup(command:"A")
    private var preferredLiveGroup:DeskLiveGroup?
    private var singleLiveRate:RollingRate?
    var liveCard:String {
        get {liveGroup.command ?? ""}
        set {selectLiveGroup(DeskLiveGroup(command:newValue))}
    }
    var liveModules:[DeskLiveModule] {
        DeskLiveModule.inventory(hardware?.cards ?? devices.observation.status?.cards ?? [],target:liveTarget)
    }
    func selectLiveGroup(_ group:DeskLiveGroup) {
        guard !locked,!readingTables,liveActive==nil,bufferCapture==nil,
              group.ports.isEmpty || group.command != nil else {return}
        preferredLiveGroup=group
        applyLiveGroup(group)
    }
    private func applyLiveGroup(_ group:DeskLiveGroup) {
        let previous=liveGroup
        liveGroup=group
        if group.ports.count>1 && liveRate.pairSelector==nil {
            singleLiveRate=liveRate
            liveRate = .mb200
        } else if previous.ports.count>1 && group.ports.count<2 {
            if let saved=singleLiveRate,liveRate == .mb200 {liveRate=saved}
            singleLiveRate=nil
        }
    }
    @Published private(set) var liveActive:RollingMemory?
    #if os(iOS)
    // Freeze the physical wiring for the lifetime of this in-memory ring.
    // Later edits on the device page apply only to the next capture.
    private(set) var liveWiring:DeskConnections?
    #endif
    @Published private(set) var liveRecording:SD200LiveRecording?
    @Published private(set) var liveSaved:URL?
    @Published private(set) var liveError:String?
    @Published private(set) var liveSaving=false
    var liveUnsaved:Bool {liveRecording != nil && liveSaved==nil}
    var liveTarget:SD200Target? {
        guard !waitingForDevice,!verifyAfterWake,let hardware,let t=try? SD200Target(hardware),
              ["A","B"].contains(where:{(t.liveRound(card:$0) ?? Int.max)<=65535}) else {return nil}
        return t
    }
    private func liveFolder(_ url:URL)->URL? {
        if url.pathExtension.lowercased()=="pxlive" {return url}
        let parent=url.deletingLastPathComponent()
        return parent.pathExtension.lowercased()=="pxlive" && ["index.json","A.npy","B.npy"].contains(url.lastPathComponent) ? parent:nil
    }
    /// Commit the workspace switch only after the selected file has decoded.
    private func revealRecording(live:Bool=false) {
        devices.followStartup=false
        playback=nil
        showingLive=live
        hardwareCanvas=false
        #if os(macOS)
        showingFleet=false
        #if PXIE_NATIVE_DESK
        scopeGroup.cancelLive()
        scopeGroup.panel=nil
        #endif
        #endif
    }

    func openLive(_ url:URL) {
        guard !locked,!readingTables else {return}
        if liveUnsaved {
            reportLiveOpenError(L("Save or release the current Live window before opening another."))
            return
        }
        busy=true
        liveError=nil
        status=L("Checking the Live recording and rebuilding the waveform…")
        Task {
            defer {busy=false;scheduleInventory()}
            do {
                let recording=try await Task.detached(priority:.userInitiated) {
                    try SD200LiveRecording.open(url)
                }.value
                armed=false
                liveSaved=url
                liveRecording=recording
                applyLiveGroup(DeskLiveGroup(command:recording.cards))
                liveRate=recording.receipt.rate
                liveCapacity=recording.receipt.capacityBytes>>20
                revealRecording(live:true)
                status=L("Live history · saved recording")
            } catch {
                let message=L("Unable to open this Live folder. Check the index, the array and available memory.")
                reportLiveOpenError(message)
                status=message
            }
        }
    }

    private func reportLiveOpenError(_ message:String) {
        if showingLive && !hardwareCanvas && playback==nil {liveError=message}
        else {error=message}
    }
    var liveSetup:DeskSetupPlan? {
        guard liveTarget==nil,let hardware, let target=try? SD200Target(hardware),
              [devices.a,devices.b].allSatisfy({ $0.rangeMV==1000 && $0.bandMHz==20 && !$0.independent })
        else {return nil}
        return setupPlan(target,resumeLive:true)
    }

    func presentLive(automatic:Bool=false) {
        guard !locked else {return}
        #if PXIE_NATIVE_DESK && os(macOS)
        if fleetPreferred && liveRecording==nil && playback==nil {
            openGroupStream(automatic:automatic)
            return
        }
        groupStream=false
        #endif
        devices.bufferMode=false
        if liveRecording==nil {
            if let preferredLiveGroup {
                applyLiveGroup(preferredLiveGroup)
            } else {
                let initial=devices.selectedCard ?? request.card
                let target=liveTarget
                let fallback=["A","B"].first {target?.liveAvailable(card:$0,rate:liveRate)==true}
                let choice=target?.liveAvailable(card:initial,rate:liveRate)==false ? fallback ?? initial:initial
                applyLiveGroup(DeskLiveGroup(command:choice))
            }
        }
        liveError=nil
        showingLive=true
    }
    @Published private(set) var continuous:DeskContinuous?
    enum RecordingMode {case timed,continuous,points}
    @Published var recordingMode=RecordingMode.timed
    @Published var recordingDuration=5.0
    @Published var recordingPoints=65536
    @Published var recordSeconds=0.0
    @Published var playback:DeskContinuousFile?
    @Published private(set) var lastContinuous:URL?
    @Published private(set) var recordWarning:String?

    struct LiveRecordingInput {
        let memory:RollingMemory
        let card:String
        var peer:RollingMemory?
        var ports:[Int]?
        var isReceiving:()->Bool
    }
    /// A .scope file has one clock. Combine only a real shared-start P2/P3
    /// pair in physical order. Independent or larger groups record the
    /// selected module alone, with its port stored in the file header.
    var liveRecordingInput:LiveRecordingInput? {
        if let memory=liveActive {
            return .init(memory:memory,card:liveCard=="AB" ? "A":liveCard,
                         isReceiving:{[weak self] in self?.liveActive===memory})
        }
        #if PXIE_NATIVE_DESK && os(macOS)
        let plan=fleet.selected
        guard groupStream,!hardwareCanvas,plan.buffer==nil,
              let run=fleet.running[plan.id],run.plan==plan,
              let current=scopeGroup.analysisInput(plan,rolling:true)?.card else {return nil}
        let pair=plan.timing == .sharedStart && plan.members.map(\.id.port).sorted()==[2,3]
        let pins=pair ? plan.members.map(\.id).sorted {$0.port<$1.port}:[current]
        guard let primary=pins.first,let memory=run.memories[primary],
              !pins.contains(where:run.finished.contains) else {return nil}
        let other=pair ? run.memories[pins[1]]:nil
        guard !pair || other != nil else {return nil}
        return .init(memory:memory,card:primary.port==3 ? "B":"A",peer:other,ports:pins.map(\.port),
                     isReceiving:{[weak self,weak run] in
            guard let run,self?.fleet.running[plan.id]===run else {return false}
            return !pins.contains(where:run.finished.contains)
        })
        #else
        return nil
        #endif
    }

    func recordLive(samples:Int?=nil,seconds:Double?=nil,start:((@escaping ()->Void)->Void)?=nil) {
        let prior=liveRecordingInput
        guard prior != nil || start != nil,continuous==nil,!sdStopping else {return}
        let duration=samples==nil ? (seconds ?? recordSeconds):0
        #if os(macOS)
        let panel=NSSavePanel()
        panel.allowedContentTypes=[UTType(filenameExtension:"scope") ?? .data]
        panel.nameFieldStringValue="Live-"+ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-")+".scope"
        panel.canCreateDirectories=true
        panel.prompt=L("Start recording")
        guard panel.runModal()==NSApplication.ModalResponse.OK,let url=panel.url,
              continuous==nil,!sdStopping else {return}
        #else
        let url=Self.recordingURL(liveCard)
        #endif
        if let prior {
            guard prior.isReceiving(),prior.memory===liveRecordingInput?.memory else {return}
            beginRecording(prior,url:url,seconds:duration,samples:samples)
        } else if liveRecordingInput==nil {
            start? { [weak self] in
                guard let self,let input=self.liveRecordingInput else {return}
                self.beginRecording(input,url:url,seconds:duration,samples:samples)
            }
        }
    }

    func beginRecording(_ input:LiveRecordingInput,url:URL,seconds:Double,samples:Int?) {
        guard continuous==nil,!sdStopping,input.isReceiving() else {return}
        do {
            let writer=try DeskContinuous(memory:input.memory,card:input.card,url:url,
                                          seconds:seconds,samples:samples,
                                          sharedPeer:input.peer,physicalPorts:input.ports)
            continuous=writer
            recordWarning=nil
            Task {
                // The inspector can disappear while an individual module
                // stops or fails. Finish at the last common acknowledged row.
                let monitor=Task { @MainActor in
                    while !writer.finishing && !Task.isCancelled {
                        if !input.isReceiving() {writer.finish();return}
                        do {try await Task.sleep(nanoseconds:50_000_000)} catch {return}
                    }
                }
                defer {monitor.cancel();continuous=nil}
                do {
                    let result=try await Task.detached(priority:.userInitiated) {try writer.run()}.value
                    lastContinuous=url
                    if !result.complete {recordWarning=L("Recording interrupted. Only the contiguous prefix was saved.")}
                } catch {recordWarning=error.scopeDescription}
            }
        } catch {recordWarning=error.scopeDescription}
    }

    func reviewContinuous(_ url:URL) {
        do {
            let file=try DeskContinuousFile(url)
            revealRecording()
            playback=file
        } catch {self.error=error.scopeDescription}
    }

    @Published var streamClip:DeskFeed.Clip?
    private enum LiveDestination {case hardware,buffer
        #if PXIE_NATIVE_DESK && os(macOS)
        case triggerLive
        #endif
    }
    private var settingsAfterLive:LiveDestination?
    func stopForSettings(buffer:Bool=false) {
        guard liveActive != nil,!sdStopping else {return}
        if !buffer { bufferReference=nil }
        settingsAfterLive=buffer ? .buffer:.hardware
        stop()
    }

    private func finishLive() {
        let destination=settingsAfterLive
        defer { bufferReference=nil }
        settingsAfterLive=nil
        continuous?.finish()
        #if PXIE_NATIVE_DESK
        // Standalone output has a single exclusive lease. Do not choose one
        // of two active outputs to restart implicitly when paired Live ends.
        if squareSources.count > 1 {stopSquare()}
        #endif
        liveActive=nil
        sdStopping=false
        busy=false
        if liveRecording != nil,let destination {
            switch destination {
            case .buffer: openBuffer()
            case .hardware: openHardwareSettings()
            #if PXIE_NATIVE_DESK && os(macOS)
            case .triggerLive: enterHardwareCanvas()
            #endif
            }
        }
        scheduleInventory()
    }

    #if PXIE_NATIVE_DESK
    /// A bounded DMA acquisition at a hardware-selected clock. It owns its
    /// memory independently so a stopped Live history is never replaced.
    func captureLivePoints(_ samples:Int) {
        let name=liveCard
        guard pointCaptureReady,let target=liveTarget,
              let record=DeskBufferRequest(rate:liveRate,card:name,samples:samples) else {return}
        do {
            let memory=try RollingMemory(rate:record.rate,capacityMiB:32,paired:name=="AB",bufferSamples:record.samples)
            // For paired calibration the driver routes the pin after the
            // shared start pulse. Use the last requested span of the DMA
            // block so a short record does not contain only setup time.
            let calibration=squareSource
            let wiring=devices.liveConnections
            liveError=nil
            bufferCapture=memory
            busy=true
            status=L("Capturing samples…")
            Task {
                defer {bufferCapture=nil; busy=false; scheduleInventory()}
                do {
                    let current=try await handoffSquare(memory,card:name,target:target)
                    let (clip,updated)=try await Task.detached(priority:.userInitiated) {
                        let capture=try SD200Live.capture(current,card:name,memory:memory)
                        guard !memory.stopRequested, capture.receipt.droppedFromHistory==0, capture.groups>=record.samples/2 else {throw SD200Plan.changed}
                        let start=calibration==nil ? 0:capture.groups-record.samples/2
                        let raw=try capture.frame(start:start,count:record.samples/2)
                        var metadata=raw.metadata
                        metadata.format="buffer"
                        metadata.details["PFI1Source"]=calibration
                        if calibration==nil {
                            for card in name=="AB" ? ["A","B"]:[name] {
                                for i in 0...1 {
                                    metadata.details["probeFactor."+card+String(i)]=wiring[card,i] ? "10":"1"
                                }
                            }
                        }
                        metadata.totalSamples=raw.count
                        metadata.details["retainedGroups"]=String(raw.count/2)
                        let frame=try ScopeFrame(channels:raw.channels,values:raw.values,unit:raw.unit,
                            startS:0,intervalS:raw.intervalS,source:"PXIe-5160 · "+name+" · Live",
                            first:0,metadata:metadata)
                        #if os(iOS)
                        let scales=(capture.scale?.scales ?? []) + (capture.companion?.scale?.scales ?? [])
                        return (DeskFeed.Clip(frame,scales:capture.allowsEstimate ? scales:nil),try? InstrumentStatus.scan())
                        #else
                        return (DeskFeed.Clip(frame),try? InstrumentStatus.scan())
                        #endif
                    }.value
                    if !waitingForDevice, hardware?.cards==target.cards { hardware=updated }
                    guard !memory.stopRequested else {status=L("Stopped");return}
                    streamClip=clip
                    status=L("Live · {0} samples per input",clip.frame.count)
                } catch {
                    stopSquare()
                    if memory.stopRequested {status=L("Stopped")}
                    else {liveError=error.scopeDescription;status=error.scopeDescription}
                }
            }
        } catch {liveError=error.scopeDescription}
    }
    #endif

    #if PXIE_NATIVE_DESK && os(macOS)
    @Published private(set) var boardReadings=[TopazClient.BoardStatus]()
    var canRefreshTemperature:Bool {
        recoveryAllowed && !fleet.usingHardware && !readingTables &&
        hardware==devices.observation.trusted && liveTarget?.canReadSensors==true
    }

    func refreshTemperature() {
        guard canRefreshTemperature,let expected=hardware else {return}
        busy=true
        Task {
            defer {busy=false;scheduleInventory()}
            do {_=try await readBoardStatus(expected)}
            catch {self.error=error.scopeDescription}
        }
    }

    private func readBoardStatus(_ expected:InstrumentStatus) async throws -> SD200Target {
        let before=devices.observation,feed=discovery
        guard before.trusted==expected,let binding=before.binding else {throw SD200Plan.changed}
        let (fresh,results)=try await Task.detached(priority:.userInitiated) {
            let (updated,reports)=try TopazClient.boardStatus(expected)
            let proof=feed.read(previous:nil,force:true)
            guard proof.binding==binding,proof.trusted==updated else {throw SD200Plan.changed}
            return (proof,reports)
        }.value
        guard !waitingForDevice,!devicesSleeping,devices.observation==before,hardware==expected,
              let status=fresh.trusted else {throw SD200Plan.changed}
        applyDeviceRead(fresh,explicit:false)
        boardReadings=results
        return try SD200Target(status)
    }
    #endif

    func startLive(replacing:Bool=false) {
        #if PXIE_NATIVE_DESK
        startLive(replacing:replacing,readSensors:true) { target,card,memory in
            let rec=try SD200Live.capture(target,card:card,memory:memory)
            return (rec,try? InstrumentStatus.scan())
        }
        #endif
    }
    #if PXIE_NATIVE_DESK
    func startLive(replacing:Bool=false,readSensors:Bool=false,acquire:@escaping @Sendable (SD200Target,String,RollingMemory)throws ->
                   (SD200LiveRecording,InstrumentStatus?)) {
        guard !locked,!readingTables,showingLive,squareCompatible(liveCard),replacing || liveRecording==nil,
              let t=liveTarget,t.liveAvailable(card:liveCard,rate:liveRate) else {return}
        let card=liveCard
        do {
            let memory=try RollingMemory(rate:liveRate,capacityMiB:liveCapacity,paired:card=="AB")
            #if os(iOS)
            liveWiring=devices.liveConnections
            #endif
            liveActive=memory
            armed=false
            liveRecording=nil
            liveError=nil
            liveSaved=nil
            sdStopping=false
            busy=true
            status=L("Live · receiving into RAM")
            Task {
                defer {self.finishLive()}
                do {
                    // Preparation and a just-finished capture publish a new
                    // status before the idle inventory poll can run. Refresh
                    // the handshake now; Live owns the clients afterwards.
                    if let expected=hardware,devices.observation.trusted != expected {
                        let before=devices.observation, feed=discovery
                        let fresh=await Task.detached(priority:.userInitiated) {
                            feed.read(previous:nil,force:true)
                        }.value
                        guard !waitingForDevice,!memory.stopRequested,!Task.isCancelled,
                              devices.observation==before,let binding=before.binding,
                              fresh.binding==binding,fresh.trusted==expected,hardware==expected
                        else {throw SD200Plan.changed}
                        applyDeviceRead(fresh,explicit:false)
                    }
                    var checked=t
                    #if os(macOS)
                    if readSensors,t.canReadSensors,squareSource==nil,squareLease==nil,
                       !memory.stopRequested,let expected=hardware,expected.cards==t.cards {
                        checked=try await readBoardStatus(expected)
                    }
                    #endif
                    guard !memory.stopRequested,!waitingForDevice,!Task.isCancelled else {throw SD200Plan.changed}
                    checked=try await handoffSquare(memory,card:card,target:checked)
                    let (recording,updated)=try await Task.detached(priority:.userInitiated) { [checked] in
                        try acquire(checked,card,memory)
                    }.value
                    if !waitingForDevice,hardware?.cards==checked.cards {hardware=updated}
                    liveRecording=recording
                    status=L("Live stopped · history held in RAM")
                } catch {
                    stopSquare()
                    liveError=error.scopeDescription
                    status=L("Live stopped · check the driver receipt")
                }
            }
        } catch {liveError=error.scopeDescription}
    }
    #endif
    func releaseLive() {
        guard !locked else {return}
        #if os(iOS)
        liveWiring=nil
        #endif
        if liveRecording?.replay==true,let preferredLiveGroup {applyLiveGroup(preferredLiveGroup)}
        liveRecording=nil
        liveSaved=nil
        liveError=nil
    }
    #if os(iOS)
    // Keep the complete recording in Files even if the share sheet is cancelled.
    private static func recordingURL(_ cards:String) -> URL {
        let stamp=ISO8601DateFormatter().string(from:Date()).replacingOccurrences(of:":",with:"-")
        return URL.documentsDirectory.appendingPathComponent("Live-\(cards)-\(stamp)-\(UUID().uuidString.prefix(8)).scope")
    }
    #endif
    func exportLive() {
        guard !locked,let recording=liveRecording else {return}
        #if os(macOS)
        let panel=NSSavePanel()
        panel.allowedContentTypes=[UTType(filenameExtension:"scope") ?? .data]
        panel.nameFieldStringValue="Live-"+recording.cards+"-"+String(recording.receipt.round)+".scope"
        panel.canCreateDirectories=true
        guard panel.runModal() == .OK,let chosen=panel.url else {return}
        let url=chosen.pathExtension.isEmpty ? chosen.appendingPathExtension("scope"):chosen
        #else
        let url=Self.recordingURL(recording.cards)
        #endif
        busy=true
        liveSaving=true
        liveError=nil
        Task {
            defer {liveSaving=false;busy=false}
            do {
                let saved=try await Task.detached(priority:.utility) {try DeskContinuous(recording:recording,url:url).run()}.value
                lastContinuous=url
                guard saved.complete,saved.groups==recording.groups else {throw RollingMemory.invalid}
                liveSaved=url
                status=L("Live history saved and verified")
            } catch {liveError=error.scopeDescription}
        }
    }
    // Only called on the analysis workspace's model. The owning model keeps
    // the hardware lock and never gets an unverified preview in its history.
    func updateFeed(_ source:DeskFeed,samples:Int,estimate:Bool,after position:UInt64?,group:DeskFeed.Group?=nil) async throws -> DeskFeed.Snapshot? {
        guard !locked,pcmBus==nil,triggerPreview==nil else {return nil}
        let revision=historyRevision
        let prior=page.id,port=livePort
        let math=appliedMath,requested=armed ? trigger:nil,originalChannel=triggerChannel
        let oldUnit=frame.unit
        let chain=inputs.map(\.converter)
        // Pair labels include the rate divisor. Carry the physical input and
        // time settings into the next Live run when the selected rate changes.
        var nextChannel=originalChannel, nextSettings=requested
        if case .rolling(let memory,_) = source, chain.isEmpty,
           let divisor=ScopeFrame.streamPairDivisor(for:frame.channels) {
            // A packed CH 1 trace is column zero. Resolve the old physical
            // input from its label, never from the number of visible traces.
            let oldNames = ScopeFrame.jointStreamDivisor(for:frame.channels) == nil
                ? ScopeFrame.streamPairLabels(divisor):ScopeFrame.jointStreamLabels(divisor)
            let names = memory.companion == nil
                ? ScopeFrame.streamInputLabels(memory.rate.divisor,sampledInput:memory.sampledInput)
                : ScopeFrame.jointStreamLabels(memory.rate.divisor)
            if let input=oldNames.firstIndex(of:originalChannel) {
                nextChannel=names[names.indices.contains(input) ? input:0]
            }
            if divisor != memory.rate.divisor,let old=requested {
                nextSettings=old.resampled(ratio:Double(divisor)/Double(memory.rate.divisor),limit:samples)
            }
        }
        let channel=nextChannel, adjusted=nextSettings
        let liveTrigger = chain.isEmpty ? adjusted.map {
            DeskFeed.LiveTrigger(channel: channel, settings: $0, unit: oldUnit)
        } : nil
        let result=try await Task.detached(priority:.userInitiated) { () throws ->
            (DeskFeed.Snapshot,DeskPage,[DeskCapture.Parent],TriggerSearch?,TriggerSearch.Result?)? in
            guard let snapshot=try source.snapshot(samples:samples,estimate:estimate,after:position,trigger:liveTrigger,port:port,shared:group?.memories ?? []) else {return nil}
            var frame=snapshot.frame,parents=[DeskCapture.Parent]()
            for converter in chain {
                let (next,parent)=try converter.convert(frame)
                parents.append(parent)
                frame=next
            }
            let page=try DeskPage(frame,math:math)
            var search=snapshot.alignedTrigger ?? adjusted
            if var settings=search {
                if let m=page.metrics[channel],frame.unit != oldUnit,snapshot.alignedTrigger == nil {
                    settings.level=m.midLevel
                    settings.hysteresis=m.peakToPeak*0.02
                }
                if settings.length>frame.count {
                    let position=settings.position
                    settings.length=max(1,frame.count/2)
                    settings.position=position
                }
                search=settings
            }
            let hits=try snapshot.alignedHits ?? search?.find(frame.samples(channel,0..<frame.count),limit:4096)
            return (snapshot,page,parents,search,hits)
        }.value
        guard !Task.isCancelled,!locked,!draggingHardwareAxis,page.id==prior,let (snapshot,decoded,updates,search,hits)=result else {return nil}
        var next=decoded
        let initial=serial==1
        // Keep the displayed page and its analysis together until the next
        // result is ready. Never expose a new page with the previous FFT.
        let displayed=key
        var pending=displayed
        pending.id=next.id
        var prepared:Result<DeskPage.Analysis,Error>?
        let sameGrid = !initial && next.frame.count==frame.count && next.channels==channels &&
            next.frame.unit==frame.unit && next.frame.intervalS==frame.intervalS
        if sameGrid {
            if hits != nil || !matches.isEmpty {
                let index=hits.map {preferredHit($0,settings:search,in:next.frame)} ?? 0
                let span=hits.flatMap {$0.matches.indices.contains(index) ? $0.matches[index].range:nil} ?? 0..<next.frame.count
                let selection=feedView(in:next.frame.metadata.format=="live" ? 0..<next.frame.count : span)
                switch activeGate {
                case .record: pending.range=span
                case .visible: pending.range=selection.view.range
                case .cursors: pending.range=min(selection.a,selection.b)..<(max(selection.a,selection.b)+1)
                }
            }
            prepared=await computeAnalysis(next,pending)
            guard !Task.isCancelled,!locked,key==displayed else {return nil}
        }
        #if PXIE_NATIVE_DESK && os(macOS)
        if let group {
            let view=sameGrid ? viewport.range:0..<next.frame.count
            let gate=sameGrid ? pending.range:0..<next.frame.count
            guard case .rolling(let memory,_)=source,group.matches(memory),let common=snapshot.common,
                  let peers=await group.preview(next,common:common,range:view,gate:plot == .time ? gate:nil),
                  !Task.isCancelled,!locked,key==displayed else {return nil}
            next.sharedPeers=peers
        }
        #endif
        guard !draggingHardwareAxis,originalChannel==triggerChannel, requested == (armed ? trigger:nil),historyView==nil,
              revision==historyRevision,triggerPreview==nil else {return nil}
        let previousStyle = vertical[originalChannel]
        if channel != originalChannel { triggerChannel=channel }
        if let search, search != trigger {
            trigger=search
        }
        if initial {
            history.removeAll()
            request.source = .device
        }
        var parents=inputs
        for (i,update) in updates.enumerated() {
            parents[i].replaceInput(update,request:i==0 ? request:nil)
        }
        if loadedFull {
            historyTrace=nil
            loadedWindow=nil
            loadedFull=false
        }
        if chain.isEmpty,case .clip(let clip)=source,let guide=clip.reference {
            referenceOverlay=(next.id,guide)
        } else {referenceOverlay=nil}
        install(next,hits:hits,applied:search.map{($0,channel)},remember:false,preserve:!initial,resetRadio:initial,
                preserveFeedView:sameGrid,scales:chain.isEmpty ? snapshot.scales : nil)
        if let saved=timeSelection {
            timeSelection=nil
            if saved.view.bounds==0..<frame.count {
                viewport=saved.view
                a=saved.a
                b=saved.b
            }
        }
        if channel != originalChannel, oldUnit == frame.unit, frame.channels.contains(channel) {
            vertical[channel]=previousStyle
            select(channel)
        }
        inputs=parents
        lastRequest=parents.isEmpty ? request:nil
        rememberInput(snapshot.frame)
        if let prepared,pending==key {
            publishAnalysis(prepared,pending)
        } else {
            // First frame or changed inputs require install's new settings.
            liveQuery=key
            await refreshAnalysis()
            liveQuery=nil
        }
        return snapshot
    }

    func inspectLive(start:Int,count:Int=SD200LiveRecording.pageGroups,estimate:Bool) {
        guard !locked,let recording=liveRecording else {return}
        busy=true
        liveError=nil
        Task {
            defer {busy=false}
            do {
                let value=try await Task.detached(priority:.userInitiated) {
                    try DeskPage(recording.frame(start:start,count:count,estimate:estimate))
                }.value
                appliedMath=nil
                lastRequest=nil
                armed=false
                corrected=nil
                install(value)
                plot = .time
                hidden=[]
                primary=value.frame.channels[0]
                secondary=value.frame.channels[1]
                placeCursors()
                showingLive=false
                status=L("Live history · nominal timing · original codes held in RAM")
            } catch {liveError=error.scopeDescription}
        }
    }

    @Published private(set) var corrected:DeskCorrected?

    func showCorrected(_ next:DeskCorrected,from id:UUID) {
        guard !locked,page.id==id,
              (sdRecording?.file ?? corrected?.source.file)==next.source.file,
              next.report.segments.indices.contains(next.slot) else {return}
        busy=true
        Task {
            defer {busy=false}
            do {
                let output=try await Task.detached(priority:.userInitiated) {
                    try DeskPage(DeskAperture.frame(next.source,next.report,slot:next.slot,page:next.page,display:next.display))
                }.value
                guard page.id==id else {return}
                installCorrected(next,output)
            } catch {self.error=error.scopeDescription}
        }
    }
    private func installCorrected(_ next:DeskCorrected,_ output:DeskPage) {
        let switched=corrected.map { old in
            old.display != next.display && old.slot==next.slot && old.page==next.page &&
            old.report.fileSHA256==next.report.fileSHA256 && old.report.inputs==next.report.inputs &&
            frame.count==output.frame.count && frame.first==output.frame.first && frame.startS==output.frame.startS
        } ?? false
        installFIR(output,switched:switched,display:next.display,hz:next.report.nominalHz)
        corrected=next
        if !switched {status=L("Corrected ADC · nominal 2.5 GS/s · original recording retained")}
    }

    @Published private(set) var phaseReplay:DeskPhaseSelection?

    private func openPhase(_ folder:URL) {
        guard !locked else {return}
        let current=page.id
        devices.followStartup=false
        busy=true
        status=L("Verifying the corrected segments…")
        Task {
            defer {busy=false}
            do {
                let (selection,output)=try await Task.detached(priority:.userInitiated) {
                    let next=try DeskPhaseSelection(DeskPhaseArchive.open(folder))
                    return (next,try DeskPage(next.frame()))
                }.value
                guard page.id==current else {return}
                capture.mode = .sample
                revealRecording()
                installPhase(selection,output,switched:false)
            } catch {
                status=L("Unable to open the corrected waveform.")
                self.error=error.scopeDescription
            }
        }
    }

    func showPhase(_ next:DeskPhaseSelection,from id:UUID) {
        guard !locked,page.id==id,let old=phaseReplay,
              old.archive.folder==next.archive.folder,old.archive.indexHash==next.archive.indexHash else {return}
        let switched=old.display != next.display && old.slot==next.slot && old.page==next.page
        busy=true
        Task {
            defer {busy=false}
            do {
                let output=try await Task.detached(priority:.userInitiated) {
                    try DeskPage(next.frame())
                }.value
                guard page.id==id else {return}
                installPhase(next,output,switched:switched)
            } catch {self.error=error.scopeDescription}
        }
    }

    private func installPhase(_ next:DeskPhaseSelection,_ output:DeskPage,switched:Bool) {
        installFIR(output,switched:switched,display:next.display,hz:next.archive.nominalHz)
        phaseReplay=next
        status=next.archive.simulated ? L("Simulation · corrected export · nominal 2.5 GS/s"):
            L("Corrected export · nominal 2.5 GS/s · original recording and clock unverified")
    }

    private func installFIR(_ output:DeskPage,switched:Bool,display:ScopeFrame.FIRDisplay,hz:Double) {
        appliedMath=nil
        lastRequest=nil
        armed=false
        let visibleChannels=hidden
        let current=primary
        install(output,preserve:switched)
        plot = .time
        if switched {
            vertical=[:];hidden=visibleChannels;primary=current
            if let m=page.metrics[triggerChannel] {trigger.level=m.midLevel;trigger.hysteresis=m.peakToPeak*0.01}
            status=display.title
            return
        }
        primary=output.frame.channels[0]
        hidden=[]
        let center=output.frame.startS.map{Int((-$0/4e-10).rounded())} ?? output.frame.count/2
        let focus=output.frame.values[primary]!.indices.contains(center) ? center:output.frame.count/2
        let n=min(output.frame.count,max(96,Int(10*2.5e9/hz)))
        viewport.set(first:max(0,min(output.frame.count-n,focus-n/2)),count:n)
        placeCursors()
    }

    func reopenOriginal() {
        guard let original=corrected,!locked else {return}
        openSD200(original.source.file,section:original.source.sections[original.slot],page:original.page,
                  previewPairs:true,nominalClock:true,estimateMV:false,tdcOrigin:false)
    }

    private func showSD200(_ item: SD200Recording, _ number: Int, _ next: DeskPage,
                           groups:DeskJointHistory?=nil,runs:DeskDuoHistory?=nil) {
        capture.mode = .sample
        request.source = .device
        request.card = String(item.section.prefix(1))
        request.monitorCache = false
        request.splitLanes = false
        request.raw = false
        request.demoBus = nil
        request.demoRadio = nil
        request.radioNoise = nil
        armed = false
        lastRequest = nil
        appliedMath = nil
        install(next)
        if case .fast(let file,_)=item { sdHistory=sdHistory.including(file) }
        sdJointHistory=groups
        sdDuoHistory=runs
        sdRecording = item
        sdPage = number
        plot = .time
        inspector = 0
        status=pageStatus(item,number)
        lastPageStatus=(next.id,status)
    }

    // Regenerate the page message in the active language, but never
    // replace newer capture, error, save or analysis messages.
    private var lastPageStatus:(id:UUID,text:String)?
    var localizedStatus:String {
        guard let saved=lastPageStatus,saved.id==page.id,status==saved.text,let item=sdRecording else {
            return status
        }
        return pageStatus(item,sdPage)
    }

    private func pageStatus(_ item:SD200Recording,_ number:Int) -> String {
        if sdStepView {
            return L("SD200 · {0} · internal step · {1} ADC groups", item.section,FullEdgeReadout.stepWindow.count)
        } else if sdStreamPairs {
            return L("SD200 · {0} · page {1}/{2} · both inputs, all samples",item.section,number,item.pages)
        } else if sdStreamMean != 0 {
            return L("SD200 · {0} · page {1}/{2} · means over {3} groups",item.section,number,item.pages,sdStreamMean)
        } else if sdEstimatedMV {
            return L("SD200 · {0} · page {1}/{2} · estimated mV", item.section, number, item.pages)
        } else {
            return sdPreviewPairs
                ? L("SD200 · {0} · page {1}/{2} · interleave preview", item.section, number, item.pages)
                : L("SD200 · {0} · page {1}/{2} · raw ADC codes", item.section, number, item.pages)
        }
    }

    var duoMatch:DeskDuoMatch? {
        guard devices.displaying,!waitingForDevice,streamLibrary != nil,let status=hardware,
              devices.observation.trusted==status,status.cards.first?.probe["RingDuo"]==1,
              DuoRecording.committed(status.cards.map(\.probe))
        else {return nil}
        return DeskDuoMatch(status)
    }

    func openDuo(_ record:DeskDuoSession,card:String,page:Int) {
        guard !locked,["A","B"].contains(card),page>0,page<=record.pages,duoMatch==record.liveMatch else {return}
        openSD200(record.url,section:card,page:page,duo:record)
    }

    var jointMatch:DeskJointMatch? {
        guard devices.displaying,!waitingForDevice,streamLibrary != nil else {return nil}
        guard let status=hardware,devices.observation.trusted==status else {
            return DeskJointMatch(afterStop:devices.observation)
        }
        return DeskJointMatch(status,profiles:sdProfiles)
    }

    func openJoint(_ record:DeskJointSession,segment:Int) {
        guard !locked, (1...record.count).contains(segment),
              record.match==jointMatch else {return}
        openSD200(record.url,section:"AB"+String(segment),matched:record)
    }

    func openSD200(_ url: URL? = nil, section: String? = nil, page: Int? = nil,
                   previewPairs: Bool? = nil, nominalClock: Bool? = nil, estimateMV: Bool? = nil,
                   tdcOrigin: Bool? = nil, series: [URL]? = nil, entry: Int? = nil, focusEdge: Bool = false,
                   stepView:Bool=false, streamMean:Int?=nil,streamPairs:Bool?=nil,matched:DeskJointSession?=nil,
                   duo:DeskDuoSession?=nil,jointGroup:Int?=nil,duoRound:Int?=nil,
                   bufferZoom:FullRateSpan?=nil) {
        guard !locked else { return }
        let priorGroups=sdJointHistory,priorRuns=sdDuoHistory
        let runFile=priorRuns?.entries.first(where:{$0.match.round==duoRound})?.url
        if let duoRound {
            guard let current=priorRuns?.current(sdRecording),duoRound != current,runFile != nil,
                  url==nil,section==nil,page==nil,series==nil,entry==nil,matched==nil,duo==nil,jointGroup==nil,
                  !focusEdge,!stepView,!sdStepView else {return}
        }
        let exported=url?.lastPathComponent==DeskDuoHistory.filename
        if exported && (section != nil || page != nil || series != nil || entry != nil || matched != nil || duo != nil) {return}
        let groupFile=priorGroups?.entries.first(where:{$0.id==jointGroup})?.url
        if let jointGroup {
            guard let current=priorGroups?.current(sdRecording),jointGroup != current,groupFile != nil,
                  url==nil,section==nil,page==nil,series==nil,entry==nil,matched==nil,duo==nil,
                  !focusEdge,!stepView,!sdStepView else {return}
        }
        let observed=devices.observation,feed=discovery,root=streamLibrary
        if let matched {
            guard matched.match==jointMatch,matched.url==url,series==nil,entry==nil else {return}
        }
        if let duo {
            guard matched==nil,duo.liveMatch==duoMatch,duo.url==url,series==nil,entry==nil,
                  let section,["A","B"].contains(section),let page,page>0,page<=duo.pages else {return}
        }
        if let url,DeskStartReport.accepts(url.lastPathComponent) {
            guard section==nil,page==nil,series==nil,entry==nil else {return}
            busy=true
            Task {
                defer {busy=false}
                do {
                    let report=try await Task.detached(priority:.userInitiated) {
                        try DeskStartReport.read(url)
                    }.value
                    revealRecording()
                    presentStartReport(report)
                } catch {
                    self.error=error.scopeDescription
                }
            }
            return
        }
        let previous = sdRecording, history=sdHistory
        let entryURL=entry.flatMap { id in history.entries.first(where:{$0.id==id})?.file }
        let incoming=runFile ?? groupFile ?? url ?? series?.first ?? entryURL
        let opening=incoming.map {DeskRecordingOpen($0,files:series?.count ?? 1)}
        let reuse = url == nil && series == nil
        let pairs = reuse && (previewPairs ?? sdPreviewPairs)
        let nominal = reuse && (nominalClock ?? sdNominalClock)
        let refined = nominal && (tdcOrigin ?? sdTDCOrigin)
        let estimates = reuse && (estimateMV ?? sdEstimatedMV)
        let meanWidth = reuse ? (streamMean ?? (streamPairs==true ? 0:sdStreamMean)) : 0
        let pairedStream = reuse && (streamPairs ?? (streamMean==nil && sdStreamPairs))
        let keepStep=sdStepView && reuse && !focusEdge && page==sdPage &&
            (previewPairs != nil || nominalClock != nil || tdcOrigin != nil)
        let adjacentStep=sdStepView && reuse && !focusEdge && page==nil && section != nil && entry==nil
        let whole=stepView || keepStep || adjacentStep
        // Toolbar and inspector selections should retain the same
        // reference duration as the section picker above the plot.
        let segmentSpan:FullRateSpan?
        if reuse,section != nil,page==nil,entry==nil,previewPairs==nil,nominalClock==nil,
           estimateMV==nil,tdcOrigin==nil,!whole,!focusEdge {
            segmentSpan=bufferSpan
        } else {segmentSpan=nil}
        let referenceSpan=bufferZoom ?? segmentSpan
        if referenceSpan != nil {
            guard reuse,entry==nil,jointGroup==nil,duoRound==nil,!focusEdge,!whole,match==nil,
                  pairs,nominal,!pairedStream,meanWidth==0,let item=previous,item.supportsPairs,
                  page==nil || page==item.focus else {return}
        }
        // The two sides of a .pxduo share an index layout. Switching
        // compares the same sample offsets, without assuming phase lock.
        let peerPage: Int?
        if jointGroup != nil || duoRound != nil {
            peerPage=sdPage
        } else if case .duo? = previous, reuse, section != nil, entry == nil, page == nil, !focusEdge {
            peerPage = sdPage
        } else { peerPage = nil }
        sdOpening=opening
        busy = true
        Task {
            defer { sdOpening=nil; busy=false }
            do {
                let (item, number, next, loaded, groups, runs) = try await Task.detached(priority: .userInitiated) {
                    try SD200ReadStage.$observer.withValue(opening?.observer) {
                        try SD200ReadStage.observer?(.header)
                        var recordings=reuse && entry==nil ? priorRuns:nil
                        if let duo {
                            guard let root else {throw SD200Plan.changed}
                            recordings=try duo.verify(observed,using:feed,in:root)
                        }
                        if let matched {
                            try matched.match.verifyPlayback(observed,using:feed)
                            guard let root,matched.current(in:root)
                            else {throw ScopeError(L("The matching record changed. Choose the recording to open."))}
                        }
                        let jointFiles=series?.contains(where:{$0.pathExtension.lowercased()=="pxjoint"})==true
                        let library=jointFiles ? nil:try series.map(SD200FastHistory.open)
                        var groups=reuse && entry==nil ? priorGroups:nil
                        let selected:SD200Recording
                        if let duoRound {
                            guard let recordings,let previous else {throw DeskDuoHistory.mismatch}
                            selected=try recordings.select(duoRound,section:previous.section)
                        } else if let url,exported {
                            let saved=try DeskDuoHistory.archive(url)
                            selected=try saved.select(1,section:"A")
                            recordings=saved
                        } else if let series,jointFiles {
                            let result=try DeskJointHistory.open(series,progress:opening)
                            groups=result.0
                            selected=result.1
                        } else if let jointGroup {
                            guard var selection=groups else {throw DeskJointHistory.mismatch}
                            selected=try selection.select(jointGroup,from:previous)
                            groups=selection
                        } else if let first=library?.entries.first {
                            selected=try first.open(slot:0)
                        } else if let entry {
                            guard case .fast(let current,let slot)=previous,
                                  history.entries.contains(where:{ $0.digest==current.sourceDigest })
                            else { throw SD200Recording.invalid }
                            selected=try history.selecting(entry,slot:slot)
                        } else {
                            guard let item=try url.map(SD200Recording.open) ?? previous else { throw SD200Recording.invalid }
                            selected=try section.map(item.selecting) ?? item
                        }
                        guard !whole || (!focusEdge && reuse && entry==nil && (section==nil || adjacentStep) && selected.internalStep != nil &&
                                         (page==nil || page==selected.focus)) else {throw SD200Recording.invalid}
                        if let matched {
                            guard let root,matched.accepts(selected),
                                  let rows=DeskJointSession.ordered(DeskJointSession.candidates(in:root,for:matched.match),
                                                                  for:matched.match),rows.contains(matched)
                            else {throw SD200Recording.invalid}
                            groups=try DeskJointHistory.shelf(rows,selected:matched,opened:selected)
                            try matched.match.verifyPlayback(observed,using:feed)
                        }
                        if let duo,!duo.accepts(selected) {throw SD200Recording.invalid}
                        let n = page ?? peerPage.map{min($0,selected.pages)} ?? selected.focus
                        try SD200ReadStage.observer?(.decode)
                        let frame=try selected.frame(page:n,previewPairs:pairs,nominalClock:nominal,estimateMV:estimates,
                                                     tdcOrigin:refined,stepView:whole,streamMean:meanWidth,streamPairs:pairedStream)
                        try SD200ReadStage.observer?(.measurements)
                        let decodedPage=try DeskPage(frame)
                        if let duo {
                            guard let root else {throw SD200Plan.changed}
                            guard try duo.verify(observed,using:feed,in:root)==recordings else {throw DeskDuoHistory.mismatch}
                        }
                        if exported || duoRound != nil {try recordings?.checkIdentities()}
                        if series != nil || jointGroup != nil || matched != nil {try groups?.checkIdentities()}
                        return (selected,n,decodedPage,library,groups,recordings)
                    }
                }.value
                // Cancellation can race the last decode. Nothing in the
                // selected page, source or history changes before this check.
                guard opening?.snapshot.cancelled != true else {return}
                if let matched {
                    guard observed==devices.observation,matched.match==jointMatch else {throw SD200Plan.changed}
                }
                if let duo {
                    guard observed==devices.observation,duo.liveMatch==duoMatch else {throw SD200Plan.changed}
                }
                let bufferRange:Range<Int>?
                if let referenceSpan {
                    guard let i=item.bufferReference(in:next.frame,page:number),
                          let span=referenceSpan.window(reference:i,count:next.frame.count) else {
                        throw SD200Recording.invalid
                    }
                    bufferRange=span
                } else {bufferRange=nil}
                let edge:SD200Recording.EdgeFocus?
                if focusEdge {
                    guard reuse,entry==nil,section==nil,page==nil,
                          let target=item.edgeFocus(in:next.frame,page:number) else {throw SD200Recording.invalid}
                    edge=target
                } else {edge=nil}
                if let loaded { sdHistory=loaded }
                if url != nil || series != nil || entry != nil || jointGroup != nil || duoRound != nil {
                    let parent = item.file.deletingLastPathComponent()
                    if case .long = item, parent.lastPathComponent == "depth" { sdFolder = parent.deletingLastPathComponent() }
                    else { sdFolder = parent }
                }
                let preserveView = peerPage == number && frame.count == next.frame.count &&
                    frame.unit == next.frame.unit && frame.intervalS == next.frame.intervalS &&
                    frame.channels.count == next.frame.channels.count && viewport.bounds == 0..<frame.count
                let view = (viewport, a, b, cursors)
                if url != nil || series != nil {revealRecording()}
                showSD200(item, number, next,groups:groups,runs:runs)
                if preserveView {
                    viewport = view.0
                    a = view.1
                    b = view.2
                    cursors = view.3
                }
                if let bufferRange {showBufferWindow(bufferRange)}
                if whole,let lane=item.internalStep?.lanes.first {
                    // Keep the source of the hardware trigger in view even
                    // if it was hidden on the page that led here.
                    let name=next.frame.channels[pairs ? lane.column/2:lane.column]
                    hidden.remove(name)
                    select(name)
                    viewport.set(first:0,count:next.frame.count)
                }
                if let edge {
                    viewport.set(first:edge.visible.lowerBound,count:edge.visible.count)
                    a=edge.a
                    b=edge.b
                }
            } catch {
                if opening?.snapshot.cancelled != true {self.error=error.scopeDescription}
            }
        }
    }

    func stopTablePreview() {
        tableWorker?.cancel()
        // Keep other selectors gated until the current cache query exits.
        if !readingTables && tablePreview != .idle { tablePreview = .idle }
    }

    func clearSD200Reports() {
        stopTablePreview()
        sdCalibrationHistory = []
        sdProfiles = []
        sdReports = []
        sdTrims = []
        sdSenses = []
        sdInputs = []
        sdManuals = []
        sdTicks = []
        sdStartCheck = nil
        sdGateCheck = nil
        sdComparatorChecks = []
    }

    /// A failed preload is not retried by polling, activating the app or
    /// switching inputs. The operator can still explicitly inspect the
    /// full driver reports. Never replace a recording, draft or alert here.
    func previewSD200Tables(using source:DeskDiscovery) async {
        let origin = devices.observation
        guard !Task.isCancelled, !locked, devices.displaying, request.source == .device,
              !verifyAfterWake, tablePreview == .idle, !readingTables, sdProfiles.isEmpty,
              source.cachedCalibration != nil, let status = origin.trusted, status == hardware,
              let target = try? SD200Target(status), target.tables > 0 else { return }
        #if PXIE_NATIVE_DESK
        let buffer=devices.bufferMode && target.hasLiveHistory && target.canResumeBuffer && source.cachedFronts != nil
        #endif
        let task = Task.detached(priority:.utility) { () throws -> (tables:[TomicProfile],launch:LaunchPair?) in
            #if PXIE_NATIVE_DESK
            if buffer {
                return (try origin.bufferProfiles(target,using:source),nil)
            }
            #endif
            return try origin.preview(using:source)
        }
        tableWorker = task
        tablePreview = .reading
        let result = await withTaskCancellationHandler(operation: { await task.result },
                                                       onCancel: { task.cancel() })
        tableWorker = nil
        guard !task.isCancelled, !Task.isCancelled, !verifyAfterWake, !locked,
              hardware == status, origin == devices.observation, sdProfiles.isEmpty,
              devices.displaying, request.source == .device else {
            tablePreview = .idle
            scheduleInventory()
            return
        }
        switch result {
        case .success(let preview):
            sdProfiles = preview.tables
            sdStartCheck = preview.launch
            tablePreview = .loaded
        case .failure:
            tablePreview = .unavailable
            scheduleInventory()
        }
    }

    #if PXIE_NATIVE_DESK
    /// A click may need a fresh read of the signed front-end reports. Never
    /// carry that click across a device, trigger or segment selection change.
    func prepareBufferEdge(_ target:SD200Target,start:Bool,confirmedDisconnected:Bool=false) {
        let origin=devices.observation,source=discovery
        guard devices.bufferMode,!locked,!waitingForDevice,!devices.scanning,
              !devices.rechecking,origin.trusted==hardware,hardware?.cards==target.cards,
              let name=devices.selectedCard,!devices.trigger,squareSource==nil else {return}
        let menu=SD200Operations.buffer(SD200SingleStreams(target,preferred:sdSeconds).actions,preferred:devices.preferred)
        let shared=menu.selected == .sharedInput
        guard shared ? (name=="A" && menu.actions.contains(.jointInput)):menu.actions.contains(.input(name)) else {return}
        let before=devices
        func submit() {
            guard devices.observation==origin,devices.selectedCard==name,devices.input==before.input,
                  devices.bufferConnections==before.bufferConnections,
                  devices.preferred==before.preferred,devices.edgeA==before.edgeA,devices.edgeB==before.edgeB,
                  devices.sharedEdge==before.sharedEdge,devices.pathB.position==before.pathB.position,
                  devices.segmentsA==before.segmentsA,devices.segmentsB==before.segmentsB,
                  devices.segmentsAB==before.segmentsAB,squareSource==nil,
                  let plan=bufferPlan(target,menu:menu) else {
                error=L("Buffer settings changed or are unsupported. Check the trigger level and segment count.")
                return
            }
            if plan.highImpedanceBuffer {
                submitSD200(plan,probe:false)
            } else if confirmedDisconnected {
                sdDisconnected=true
                captureSD200(plan)
            } else {
                error=L("This test requires both cards to be disconnected. Review the verified settings before starting.")
            }
        }
        if start,bufferPlan(target,menu:menu) != nil {submit();return}
        busy=true
        error=nil
        status=L("Checking cached calibration…")
        Task {
            do {
                let (profiles,inputs)=try await Task.detached(priority:.userInitiated) {
                    let profiles=try origin.bufferProfiles(target,using:source)
                    let inputs=try SD200Plan.inputs(in:target,profiles:profiles)
                    try origin.verifySnapshot(using:source)
                    return (profiles,inputs)
                }.value
                guard devices.observation==origin,origin.trusted==hardware,!waitingForDevice,
                      profiles.count==2 else {throw SD200Plan.changed}
                sdProfiles=profiles
                sdInputs=inputs
                tablePreview = .loaded
                busy=false
                status=L("Cached calibration verified")
                if start {submit()}
            } catch {
                busy=false
                status=L("Buffer calibration failed. Reconnect the cards and try again.")
                self.error=status+"\n"+error.scopeDescription
            }
        }
    }
    #endif

    func readSD200History(_ target: SD200Target) {
        guard !locked, !waitingForDevice, request.source == .device, hardware?.cards == target.cards else { return }
        busy=true
        sdCalibrationHistory=[]
        error=nil
        Task {
            defer { busy=false }
            do {
                let records=try await Task.detached(priority:.userInitiated) {
                    try SD200Plan.histories(in:target)
                }.value
                guard request.source == .device, hardware?.cards == target.cards else { throw SD200Plan.changed }
                sdCalibrationHistory=records
            } catch { self.error=error.scopeDescription }
        }
    }

    func loadSD200Profiles(_ target: SD200Target) {
        let origin = devices.observation, source = discovery
        guard !locked, !waitingForDevice, request.source == .device, hardware?.cards == target.cards,
              origin.trusted == hardware else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let (profiles,reports,trims,center,inputs,manuals,ticks,startCheck,starts,gate) = try await Task.detached {
                    try source.check()
                    try origin.verifySnapshot(using:source)
                    let profiles = try SD200Plan.profiles(in:target)
                    let reports = (profiles,try SD200Plan.reports(in:target,profiles:profiles),try SD200Plan.trims(in:target,profiles:profiles),
                            try SD200Plan.senses(in:target,profiles:profiles),try SD200Plan.inputs(in:target,profiles:profiles),
                            try SD200Plan.manuals(in:target,profiles:profiles),try SD200Plan.ticks(in:target),try SD200Plan.launch(in:target),
                            try SD200Plan.starts(in:target,profiles:profiles),try SD200Plan.gate(in:target,profiles:profiles))
                    try origin.verifySnapshot(using:source)
                    return reports
                }.value
                guard hardware?.cards == target.cards, origin == devices.observation else { throw SD200Plan.changed }
                tablePreview = .idle
                sdProfiles = profiles
                sdReports = reports
                sdTrims = trims
                sdSenses = center
                sdTicks = ticks
                sdStartCheck = startCheck
                sdGateCheck = gate
                sdComparatorChecks = starts
                sdInputs = inputs
                sdManuals = manuals
            } catch {
                sdTicks = []
                sdStartCheck = nil
                sdGateCheck = nil
                sdComparatorChecks = []
                sdSenses = []
                sdInputs = []
                sdManuals = []
                sdProfiles = []
                sdTrims = []
                sdReports = []
                tablePreview = .unavailable
                self.error = error.scopeDescription
            }
        }
    }

    func copySD200Edge(_ name: String, target: SD200Target) {
        guard !locked, !waitingForDevice, request.source == .device, hardware?.cards==target.cards else { return }
        busy=true
        error=nil
        Task {
            defer { busy=false }
            do {
                let (result,item,next) = try await Task.detached(priority:.userInitiated) {
                    let result=try SD200EdgeCache.save(name,in:target)
                    guard let item=result.recording else { throw SD200Plan.changed }
                    return (result,item,try DeskPage(item.frame(page:item.focus)))
                }.value
                guard hardware?.cards==target.cards else { throw SD200Plan.changed }
                sdFolder=result.folder
                if let report=result.report { sdReports=[report] }
                showSD200(item,item.focus,next)
            } catch { self.error=error.scopeDescription }
        }
    }

    #if PXIE_NATIVE_DESK
    func prepareLive(_ plan:DeskSetupPlan) {
        guard showingLive, liveRecording == nil, liveGroup.command != nil, liveSetup != nil,
              plan.accepts(devices.observation,a:devices.a,b:devices.b) else {return}
        sdDisconnected = !plan.supportsPassive
        showingLive=false
        prepareSD200Analog(plan,thenLive:true,startCapture:true,passive:plan.supportsPassive)
    }

    func prepareSD200Analog(_ start:DeskSetupPlan,thenLive:Bool=false,startCapture:Bool=false,passive:Bool=false) {
        guard passive ? (startCapture && start.supportsPassive && liveSetup != nil) : sdDisconnected,setupPlan(start.initial,resumeLive:startCapture) != nil,
              start.accepts(devices.observation,a:devices.a,b:devices.b) else {return}
        request.monitorCache=false
        hardware=nil
        armed=false
        busy=true
        sdStopping=false
        Task {
            var passed=false
            defer {
                let shouldStart=startCapture && !sdStopping
                sdDisconnected=false
                sdStopping=false
                sdTransfer=nil
                busy=false
                if thenLive && passed && !Task.isCancelled && !waitingForDevice &&
                    devices.displaying && devices.observation.binding == start.origin.binding {
                    showingLive=true
                    if shouldStart {startLive()}
                }
                scheduleInventory()
            }
            let began=Date()
            let limit=passive ? 4:SD200AnalogSetup.actions.count
            let total=limit + (start.startsCold ? 1:0)
            var completed=0
            @MainActor func progress(_ plan:SD200Plan) {
                sdTransfer=DeskTransfer(plan,began:began,step:completed,startsCold:start.startsCold,passive:passive)
                status=L("Step {0} of {1} · {2}",completed+1,total,plan.title)
            }
            @MainActor func mayContinue() -> Bool {
                guard !Task.isCancelled,!sdStopping,passive || sdDisconnected,!waitingForDevice,
                      request.source == .device,
                      start.accepts(devices.observation,a:devices.a,b:devices.b) else {
                    status=L("Preparation stopped after {0} of {1} steps. Review the card status.",completed,total)
                    return false
                }
                return true
            }
            do {
                guard mayContinue() else {return}
                var observation=start.origin
                if start.startsCold {
                    let plan=SD200Plan(target:start.initial,action:.prepare)
                    progress(plan)
                    let (result,current)=try await Task.detached(priority:.userInitiated) {
                        try start.origin.verifySnapshot(using:.live)
                        let result=try plan.run(previous:nil,stop:SD200Stop())
                        let checked=DeskDiscovery.live.read(previous:nil,force:true)
                        guard checked.trusted==result.status,checked.binding==start.origin.binding
                        else {throw SD200Plan.changed}
                        return (result,checked)
                    }.value
                    completed=1
                    sdFolder=result.folder
                    observation=current
                }
                let setup=try start.analog(after:observation)
                var state=try await Task.detached(priority:.userInitiated) {
                    try SD200Preparation(setup)
                }.value
                completed+=setup.completed
                guard setup.completed<limit else {throw SD200Plan.changed}
                for _ in setup.completed..<limit {
                    guard mayContinue() else {return}
                    let snapshot=state
                    let plan=try snapshot.setup.plan()
                    progress(plan)
                    let (verified,result)=try await Task.detached(priority:.userInitiated) {
                        var copy=snapshot
                        let reply=try copy.step()
                        return (copy,reply)
                    }.value
                    state=verified
                    completed+=1
                    sdFolder=result.folder
                    if completed==total {
                        guard mayContinue() else {return}
                        if passive && !state.setup.current.passiveLive {throw SD200Plan.changed}
                        hardware=result.status
                        sdProfiles=state.profiles
                        sdTrims=state.trims
                        sdReports=state.reports
                        passed=true
                        status=passive ? L("Starting Live…"):L("All four inputs passed. Choose a capture mode to continue.")
                    }
                }
            } catch {
                status=L("Preparation stopped after {0} of {1} steps. Review the card status.",completed,total)
                self.error=error.scopeDescription
            }
        }
    }
    #endif

    /// Prefer the pinned output of A even after browsing unrelated files.
    /// Retain support for reopening an A recording from the File menu.
    var memoryBytes:Int {memoryRecords.reduce(0){$0+$1.bytes}}

    var shownMemory:DeskRAMRecord? {
        guard let f=sdRecording?.streamFile,f.image != nil else {return nil}
        return memoryRecords.first(where:{$0.memory.folder==f.url.deletingLastPathComponent()})
    }

    func reviewMemory(_ entry:DeskRAMRecord,card:String) {
        guard !locked,!waitingForDevice,
              memoryRecords.contains(where:{$0.memory===entry.memory}) else {return}
        showingStreamMemory=false
        busy=true
        Task {
            defer {busy=false}
            do {
                let (item,next)=try await Task.detached(priority:.userInitiated) {
                    let item=try entry.recording(card)
                    return (item,try DeskPage(item.frame(page:item.focus)))
                }.value
                sdFolder=entry.saved
                showSD200(item,item.focus,next)
            } catch {self.error=error.scopeDescription}
        }
    }

    #if os(macOS)
    func chooseMemoryFolder(_ entry:DeskRAMRecord) {
        let picker=NSOpenPanel()
        picker.canChooseFiles=false
        picker.canChooseDirectories=true
        picker.canCreateDirectories=true
        picker.allowsMultipleSelection=false
        picker.prompt=L("Save here")
        picker.message=L("Choose a folder for a new, verified copy. The recording stays in RAM.")
        guard picker.runModal() == .OK,let url=picker.url,url.isFileURL else {return}
        saveMemory(entry,in:url.resolvingSymlinksInPath().standardizedFileURL)
    }

    func chooseMemoryArrays(_ entry:DeskRAMRecord,card:String) {
        guard let name=entry.arrayName(card),
              memoryRecords.contains(where:{$0.memory===entry.memory && $0.arrayProgress==nil}) else {return}
        let panel=NSOpenPanel()
        panel.title=L("Choose a folder for the complete stream")
        panel.message=L("Export directly from RAM. The original recording and its receipts stay in memory.")
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.allowsMultipleSelection=false
        panel.canCreateDirectories=true
        guard panel.runModal() == .OK,let folder=panel.url,folder.isFileURL else {return}
        exportMemoryArrays(entry,card:card,to:folder.appendingPathComponent(name))
    }
    #endif

    /// The capture queue has no file dependency. Pin the chosen session
    /// during export, even if the user starts B or opens another recording.
    func exportMemoryArrays(_ entry:DeskRAMRecord,card:String,to url:URL) {
        guard let i=memoryRecords.firstIndex(where:{$0.memory===entry.memory}),
              memoryRecords[i].arrayProgress==nil,entry.arrayName(card) != nil,
              let file=entry.memory.wave(card) else {return}
        let progress=StreamSaveProgress(),id=entry.id
        memoryRecords[i].arrayProgress=progress
        memoryRecords[i].arrayError=nil
        let fixture=file.report.origin=="fixture"
        Task {
            do {
                try await Task.detached(priority:.utility) {
                    let item=try entry.recording(card)
                    _=try SD200StreamArrays.export(item,to:url,fixture:fixture,progress:progress)
                }.value
                guard let n=memoryRecords.firstIndex(where:{$0.id==id && $0.arrayProgress===progress}) else {return}
                memoryRecords[n].arrayURL=url
                memoryRecords[n].arrayCards=entry.paired ? "A+B":card
                memoryRecords[n].arrayProgress=nil
            } catch {
                guard let n=memoryRecords.firstIndex(where:{$0.id==id && $0.arrayProgress===progress}) else {return}
                memoryRecords[n].arrayProgress=nil
                if !(error is CancellationError) {memoryRecords[n].arrayError=error.scopeDescription}
            }
        }
    }

    /// Saving reads a sealed image with no driver or registry access.
    /// Retain the image even on failure.
    func saveMemory(_ entry:DeskRAMRecord,in parent:URL?=nil) {
        guard let i=memoryRecords.firstIndex(where:{$0.memory===entry.memory}),
              memoryRecords[i].progress==nil,memoryRecords[i].saved==nil else {return}
        let memory=entry.memory
        let progress=StreamSaveProgress()
        memoryRecords[i].progress=progress
        memoryRecords[i].failure=nil
        Task {
            do {
                let saved=try await Task.detached(priority:.utility) {
                    let root=try parent ?? SD200Plan.root()
                    // A may have been saved separately before B. Never replace
                    // that verified snapshot or another session on the volume.
                    let url=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
                    try memory.saveVerified(to:url,progress:progress)
                    return url
                }.value
                guard let n=memoryRecords.firstIndex(where:{$0.id==memory.id && $0.progress===progress}) else {return}
                memoryRecords[n].didSave(saved,source:memory)
                if shownMemory?.memory===memory {sdFolder=saved}
            } catch {
                guard let n=memoryRecords.firstIndex(where:{$0.id==memory.id && $0.progress===progress}) else {return}
                memoryRecords[n].progress=nil
                if error is CancellationError {return}
                memoryRecords[n].failure=error.scopeDescription
                if !showingStreamMemory {self.error=error.scopeDescription}
            }
        }
    }

    func releaseMemory(_ entry:DeskRAMRecord) {
        guard !locked,let i=memoryRecords.firstIndex(where:{$0.memory===entry.memory}),!memoryRecords[i].saving
        else {return}
        if shownMemory?.memory===entry.memory {
            sdRecording=nil
            sdDuoHistory=nil
            status=L("Recording released. The displayed page remains available.")
        }
        if sdContinuation?.folder==entry.memory.folder {
            sdContinuation=memoryRecords[i].saved.map {
                SD200Continuation(cards:entry.closed.cards,folder:$0,exportRoot:$0.deletingLastPathComponent())
            }
        }
        memoryRecords.remove(at:i)
    }

    func rememberMemory(_ memory:StreamMemory,status:InstrumentStatus) throws {
        var entry=try DeskRAMRecord(memory,status:status)
        // A and its B continuation share immutable pages. The combined
        // session replaces A in the list without doubling the RAM budget.
        if let i=memoryRecords.firstIndex(where:{$0.id==entry.id}) {
            try entry.inheritSave(from:memoryRecords[i])
            memoryRecords.remove(at:i)
        }
        memoryRecords.insert(entry,at:0)
    }

    func streamImportBytes(_ target:SD200Target) -> Int {
        guard let status=hardware,status.cards==target.cards else {return 0}
        return DeskRAMRecord.importEstimate(status:status,previous:streamDestination(target),entries:memoryRecords)
    }

    func streamDestination(_ target:SD200Target) -> URL? {
        guard hardware?.cards==target.cards else {return nil}
        if let active=sdContinuation?.destination(for:target,fallback:nil) { return active }
        guard let file=sdRecording?.streamFile, let folder=sdFolder,
              file.url.lastPathComponent=="A.pxstream",
              file.url.deletingLastPathComponent().path==folder.path,
              file.report.card=="A",file.report.origin=="directDMA",
              file.report.probeVersion==target.version,file.report.registryID==target.cards[0].identity,
              file.report.checkRegistry(target.cards[0].probe)
        else { return nil }
        return folder
    }

    func useStreamSession(_ item:DeskStreamSession) {
        guard !locked,!waitingForDevice,request.source == .device,
              hardware==item.closed,devices.observation.trusted==item.closed,
              let root=streamLibrary,
              let target=try? SD200Target(item.closed),
              SD200SingleStreams(target,preferred:sdSeconds).actions
                  .contains(where:DeskStreamSession.needsA) else {return}
        // No host call or write here. The user will still need to review
        // cabling and request B, which performs the full file verification.
        guard DeskStreamSession.find(item.folder,in:root,for:item.closed)==item else {
            error=L("The A session changed. Choose the folder again.")
            return
        }
        sdContinuation=SD200Continuation(cards:item.closed.cards,folder:item.folder)
        sdDisconnected=false
        confirmSingle=false
        error=nil
    }

    #if !PXIE_NATIVE_DESK && os(macOS)
    /// Activate the trusted local app. Only an application URL crosses this
    /// boundary. The native workspace owns its connection and its own draft.
    func openNativeWorkspace(using feed:DeskDiscovery = .live,
                             open:@MainActor (URL) async throws -> Void = { url in
        let config=NSWorkspace.OpenConfiguration()
        config.activates=true
        config.createsNewApplicationInstance=false
        let app=try await NSWorkspace.shared.openApplication(at:url,configuration:config)
        guard app.bundleIdentifier=="com.allegro.pxiehost",
              app.executableURL?.standardizedFileURL.path==ScopeHost.executable.path else {
            throw SD200Plan.changed
        }
    }) async {
        let current=devices.observation
        guard !locked, !waitingForDevice, devices.displaying, !devices.scanning,
              request.source == .device, current.hasNativeWorkspace,
              let status=current.trusted, hardware==status else {return}
        busy=true
        defer {busy=false}
        do {
            let url=try await Task.detached(priority:.userInitiated) {
                try feed.nativeWorkspace(matching:current)
            }.value
            guard !Task.isCancelled, !waitingForDevice, devices.displaying, request.source == .device,
                  devices.observation==current, hardware==status else {throw SD200Plan.changed}
            sdDisconnected=false
            confirmSingle=false
            try await open(url)
        } catch {
            self.error=error.scopeDescription
        }
    }
    #endif

    #if PXIE_NATIVE_DESK
    func probePlan(_ selection:DeskSMBSelection,factor:Int=1) -> SD200Plan? {
        guard !locked,!waitingForDevice,!devices.scanning,request.source == .device,
              selection.current(in:devices),let card=selection.slot,let initial=hardware,
              let target=try? SD200Target(initial),target.version>=291,target.cards.count==2,
              PFI1Burst.ready(target.cards.map(\.probe))==factor,
              let n=RingReport.nextRound(target.cards.map(\.probe),card:card,seconds:1),
              target.actions(seconds:1).contains(.stream(card,1,n,"front")),
              card=="A" || streamDestination(target) != nil else {return nil}
        var plan=SD200Plan(target:target,action:.stream(card,1,n,"front"))
        plan.pfi1=true
        return plan
    }

    func captureProbe(_ selection:DeskSMBSelection,factor:Int) {
        guard let plan=probePlan(selection,factor:factor) else {return}
        // A physical loopback invalidates the disconnected-input confirmation.
        sdDisconnected=false
        submitSD200(plan,probe:true)
    }
    #endif

    func captureSD200(_ plan: SD200Plan) {
        guard !plan.pfi1,sdDisconnected else { return }
        submitSD200(plan,probe:false)
    }
    private func submitSD200(_ plan:SD200Plan,probe:Bool) {
        #if PXIE_NATIVE_DESK
        guard squareSource==nil,squareLease==nil else {error=L("Switch off PFI 1 or use Live.");return}
        #endif
        guard !locked,!waitingForDevice,plan.pfi1==probe, request.source == .device,
              let initial=hardware,initial.cards == plan.target.cards else { return }
        let entries=memoryRecords
        let stop = SD200Stop()
        let previous:URL?
        if DeskStreamSession.needsA(plan.action) {
            guard let location=streamDestination(plan.target) else {
                error=L("Choose the session that holds the A recording for this round.")
                return
            }
            previous=location
        } else {
            previous=sdContinuation?.destination(for:plan.target,fallback:sdFolder) ?? sdFolder
        }
        #if PXIE_NATIVE_DESK
        let finite=plan.finitePreview()
        let monitor=plan.streamPreview()
        #else
        let finite:FullReadMonitor?=nil
        // Older hosts speak the original RAM protocol. Keep that path
        // unchanged, including the no-retry rule for any command failure.
        let observed=devices.observation
        let live=observed.hasNativeWorkspace && observed.installed?.streamPreview==true && observed.trusted==initial
        let monitor=live ? plan.streamPreview(forward:observed.installed?.streamForward==true):nil
        #endif
        sdStreamMonitor=monitor
        sdFullMonitor=finite
        if plan.action == .duo {
            sdDisconnected=false
            devices.pair.resetStart()
        }
        sdTransfer=DeskTransfer(plan)
        let edgeAnalysis=devices.bufferMode && plan.action.readsInput
        if plan.action.seconds>0 { sdStop = stop }
        request.monitorCache = false
        hardware = nil
        armed = false
        busy = true
        status = plan.title
        let library:URL?
        if DeskStreamSession.needsA(plan.action),let hint=sdContinuation,
           hint.folder==previous,hint.cards==initial.cards,let root=hint.exportRoot {
            library=root
        } else {library=streamLibrary}
        Task {
            defer {
                finite?.invalidate()
                sdTransfer=nil
                sdFullMonitor=nil
                sdStreamMonitor=nil
                sdStop=nil
                sdStopping=false
                busy=false
                // Refresh the signed session immediately after cleanup.
                // Do not wait for a periodic tick or leave stale controls.
                scheduleInventory()
            }
            do {
                let (result, memory, preview, profiles, runs) = try await Task.detached(priority: .userInitiated) {
                    let (memory,priorPair)=try DeskRAMRecord.prepare(for:plan,status:initial,previous:previous,
                                                                      entries:entries,library:library)
                    let source=DeskStreamSession.needsA(plan.action) ? memory?.folder:previous
                    let result = try plan.run(previous: source, stop: stop, monitor:monitor,finite:finite,
                                              memory:memory,previousPair:priorPair)
                    let page = Result {try result.recording.map { item in
                        if edgeAnalysis,item.supportsPairs,
                           let view=try? DeskPage(item.frame(page:item.focus,previewPairs:true,
                               nominalClock:item.supportsNominalClock,estimateMV:item.hasScale)) {
                            return view
                        }
                        return try DeskPage(item.frame(page:item.focus))
                    }}
                    // A missing preview must never discard a committed record.
                    // Only refresh from the signed cache, never from a draft.
                    var loaded: [TomicProfile]?
                    switch plan.action {
                    case .analog(.front,"B"), .fullEdge, .joint, .jointInput, .sense, .input, .manual, .burst, .returnStep, .tick, .launch, .gate, .startEdge, .stream:
                        if let target=try? SD200Target(result.status) {
                            loaded=try? SD200Plan.profiles(in:target)
                        }
                    default: break
                    }
                    var history:DeskDuoHistory?
                    if memory==nil,plan.action == .duo,let library,let match=DeskDuoMatch(result.status),
                       let item=result.recording,let saved=try? DeskDuoHistory.live(match,in:library),
                       saved.current(item)==plan.duoRound {history=saved}
                    return (result, memory, page, loaded, history)
                }.value
                hardware = result.status
                if let memory {try rememberMemory(memory,status:result.status)}
                if let profiles { sdProfiles=profiles }
                sdContinuation=SD200Continuation(cards:result.status.cards,folder:result.folder)
                sdFolder = result.folder.isFileURL ? result.folder:nil
                let next=try preview.get()
                if !result.manuals.isEmpty {
                    sdTrims=result.readbacks
                    sdManuals=result.manuals
                }
                if plan.action.readsInput {
                    sdInputs=result.inputs
                    sdTrims=result.readbacks
                }
                if let item = result.recording, let next {
                    if let report=result.report { sdReports=[report] }
                    let groups=DeskJointHistory.captured(item,after:sdJointHistory)
                    showSD200(item, item.focus, next,groups:groups,runs:runs)
                    if edgeAnalysis {
                        devices.bufferMode=false
                        showingLive=false
                        hidden=[]
                        stacked=true
                        if let input=plan.sense?.input {
                            let lane=sdPreviewPairs ? input:2*input
                            if next.frame.channels.indices.contains(lane) {
                                select(next.frame.channels[lane])
                            }
                        }
                        placeCursors()
                    }
                } else if let summary=result.duoNoStart,let levels=result.quietLevels,
                          levels.matches(summary.cards[0]) {
                    sdTrims=result.readbacks
                    presentStartReport(DeskStartReport(levels:levels,paired:true,fromFile:false))
                } else if let timeout=result.noStart {
                    sdTrims=result.readbacks
                    status=L("Card {0} · no start observed. Stop report held in memory. The previous trace is unchanged.",timeout.card)
                    if let levels=result.quietLevels,levels.matches(timeout) {
                        presentStartReport(DeskStartReport(levels:levels,paired:false,fromFile:false))
                    }
                } else if let report = result.report {
                    sdReports = [report]
                    status = L("Card {0} passed the test. The front-end reset commands completed.", report.card)
                } else if plan.action == .jointInput,let last=result.inputs.last,last.expired {
                    status=L("A + B · {0} of {1} edges. No waveform DMA. Any visible trace is from the previous recording.",last.records,last.depth.rawValue)
                } else if case .input(let card) = plan.action,let last=result.inputs.last {
                    status=last.canWait ? L("Stopped with no edges. Wait {0} of {1} is available.",last.arm+1,PXIeInputArmLimit)
                        : L("Card {0} · {1} of {2} records. Wait ended without waveform DMA.",card,last.records,last.depth.rawValue)
                } else if plan.action == .gate,let pair=result.gateCheck {
                    sdGateCheck=pair
                    sdTrims=result.readbacks
                    status=pair.started ? L("A and B started after the selected step. No waveform DMA.")
                                        : L("Both cards stayed armed after both steps. No waveform DMA.")
                } else if case .startEdge(let card) = plan.action,let last=result.comparatorChecks.last {
                    sdComparatorChecks=result.comparatorChecks
                    sdTrims=result.readbacks
                    status=last.started ? L("Card {0} started after the selected step. No waveform DMA.",card)
                                        : L("Card {0} stayed armed after both steps. No waveform DMA.",card)
                } else if plan.action == .launch,let pair=result.startCheck {
                    sdStartCheck=pair
                    status=L("A + B · both write cursors advanced after one start. No waveform DMA.")
                } else if case .tick(let card,_) = plan.action,let last=result.tickChecks.last {
                    sdTicks=result.tickChecks
                    status=L("{0} · {1} · {2} of 2 events",last.selected.rawValue,card,last.records)
                } else if case .sense(let card) = plan.action {
                    sdSenses=result.centerChecks
                    sdTrims=result.readbacks
                    status=L("Card {0} · no reference during the quiet check. Controller stopped.",card)
                } else if case .trim(let card) = plan.action {
                    sdTrims = result.readbacks
                    status = L("Card {0} · all four ADC settings match the table.",card)
                } else if case .calibration(let card) = plan.action {
                    status = L("Card {0} calibration data verified. Waveforms still use ADC codes.", card)
                } else { status = L("Both digitizers are ready for acquisition.") }
            } catch {
                sdDisconnected = false
                status = L("SD200 stopped. Check both cards before continuing.")
                self.error = error.scopeDescription
            }
        }
    }

    func open(_ url: URL) {
        #if os(macOS)
        if let folder=groupFolder(url) {openGroup(folder);return}
        #endif
        devices.followStartup = false
        if DeskContinuousFile.accepts(url) {
            reviewContinuous(url)
            return
        }
        guard !locked else {return}
        if let folder=DeskPhaseArchive.folder(for:url) {openPhase(folder);return}
        if let folder=liveFolder(url) {openLive(folder);return}
        if url.lastPathComponent==DeskDuoHistory.filename || DeskStartReport.accepts(url.lastPathComponent) ||
            ["pxdepth", "pxstream", "pxedge", "pxfast", "pxjoint", "pxduo", "pxpassive", "pxinput", "pxmanual", "pxburst", "pxreturn"].contains(url.pathExtension.lowercased()) ||
            (url.pathExtension.lowercased() == "json" && url.lastPathComponent.hasSuffix("-session.json")) {
            openSD200(url)
            return
        }
        capture.mode = .sample
        request.source = .file
        request.demoBus = nil
        request.demoRadio = nil
        request.radioNoise = nil
        request.file = url
        request.followLatest = false
        request.offset = 0
        request.record = 1
        request.raw = false
        request.splitLanes = false
        armed = false
        acquire(reuseDDC: false)
    }

    #if os(macOS)
    func choose() {
        guard !locked else { return }
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = (ScopeFrame.supported + Self.recordingExtensions).compactMap { UTType(filenameExtension: $0) }
        if dialog.runModal() == .OK, let url = dialog.url { open(url) }
    }
    #else
    @Published var choosingFile = false
    func choose() { if !locked { choosingFile = true } }
    #endif

    func scan(single: Bool = false) {
        guard !locked else { return }
        guard single else { rescanDevices(); return }
        guard !waitingForDevice else { return }
        let before = hardware, name = request.card, raw = request.raw, split = request.splitLanes
        let settings = capture
        busy = true
        Task {
            defer { busy = false }
            do {
                if single {
                    try settings.validate()
                    guard settings.mode == .sample || settings.mode == .peak else {
                        throw ScopeError(L("Single hardware captures support Sample and Peak Detect only."))
                    }
                    hardware = nil
                    guard let before else { throw ScopeError(L("Check both cards first.")) }
                    let next = try await Task.detached {
                        let rawFrame = try before.single(name, raw: raw).splittingLanes(split)
                        return try DeskPage(settings.mode == .peak ? rawFrame.peakDetected(width: settings.peakWidth) : rawFrame)
                    }.value
                    lastRequest = nil
                    appliedMath = nil
                    install(next)
                    status = L("Single FIFO capture · card {0} · 96 words", name)
                }
                hardware = try await Task.detached { try InstrumentStatus.scan() }.value
            } catch { hardware = nil; self.error = error.scopeDescription }
        }
    }

    var selection: DeskSelection {
        let event = match.flatMap { hit in
            matchedSettings.map { DeskSelection.Event(match: hit, channel: $0.1, settings: $0.0) }
        }
        return DeskSelection(page: page, key: key, gate: activeGate, event: event, cursors: cursors ? (a, b) : nil,
                             mathOnly: exportMath, timingView: integrityView == .timing,
                             radioView: radio.view(for: plot), mixer: plot.radio ? radio.ddc : nil)
    }

    #if os(macOS)
    func export(_ type: DeskOutput, publish: Bool = false, clip:DeskFeed.Clip?=nil) {
        guard !locked else { return }
        let target = heldMeter?.selection ?? selection, analysis = heldMeter?.analysis ?? current
        let url: URL
        if publish { url = sharedURL }
        else {
            let panel = NSSavePanel()
            let ext = type.ext
            panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
            panel.nameFieldStringValue = "ScopeDesk-\(serial)-\(target.key.range.lowerBound).\(ext)"
            guard panel.runModal() == .OK, let chosen = panel.url else { return }
            url = chosen
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                try await Task.detached {
                    if let clip {try ScopeSnapshot.write(clip.frame,to:url)}
                    else {try target.write(type, to:url,analysis:analysis)}
                }.value
                if publish { shared = true }
                status = publish ? L("Published {0} samples to MCP", target.key.range.count) : L("Saved ") + url.lastPathComponent
            } catch { self.error = error.scopeDescription }
        }
    }
    #else
    @Published var exportURL: URL?

    func export(_ type: DeskOutput) {
        guard !locked, exportURL == nil else {return}
        let target=heldMeter?.selection ?? selection, data=heldMeter?.analysis ?? current
        let name="ScopeDesk-\(serial)-\(target.key.range.lowerBound)-\(UUID().uuidString.prefix(8)).\(type.ext)"
        let url=URL.documentsDirectory.appendingPathComponent(name)
        busy=true
        Task {
            defer {busy=false}
            do {
                try await Task.detached(priority:.userInitiated) {
                    try target.write(type,to:url,analysis:data)
                }.value
                status=L("Saved ") + name
                exportURL=url
            } catch {self.error=error.scopeDescription}
        }
    }
    #endif

    func revoke() {
        guard !locked else { return }
        do {
            let url = sharedURL
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            shared = false
            status = L("Snapshot withdrawn. Clients retain any frames already read.")
        } catch { self.error = error.scopeDescription }
    }
}

// Keep the immutable input at each conversion. A DDC cascade may start
// with a decoded PCM record. Only the acquired frame goes into history.
extension DeskModel {
    private struct InputBookmark {
        let pcm: Bool
        let plot: DeskPlot
        let inspector: Int
        let radio: DeskRadio
        let audio: AudioSettings
        let audioZoom: ClosedRange<Double>?
        let audioHarmonic: Int?
        let audioLogarithmic: Bool
        var page: DeskPage
        var lastRequest: DeskRequest?
        let primary, secondary: String
        let hidden: Set<String>
        let vertical: [String: Vertical]
        let compare, showReference: Bool
        let formula: DeskMath
        var appliedMath: DeskMath?
        let exportMath: Bool
        let frequencyRange: ClosedRange<Double>?
        let trigger: TriggerSearch
        let triggerChannel: String
        let armed: Bool
        var matches: [TriggerSearch.Match]
        let matchedSettings: (TriggerSearch, String)?
        var totalMatches: Int
        let matchIndex: Int
        var viewport: ScopeViewport
        let gate: DeskGate
        let cursors: Bool
        var a, b: Int
        let logic: LogicOptions
        var logicView: ScopeViewport?
        var logicPageAnchor: (range: Range<Int>, offset: Int)?
        var selectedLogicIndex: Int?
        var detection: DeskDetection?

        var converter: DeskCapture.DDCStep {
            let record=matches.indices.contains(matchIndex) ? matches[matchIndex].range:nil
            let selected: Range<Int>?
            switch gate {
            case .record: selected = record
            case .visible: selected = viewport.range == 0..<page.frame.count ? nil : viewport.range
            case .cursors: selected = min(a, b)..<(max(a, b) + 1)
            }
            let trigger = matchedSettings.map { ($0.0, $0.1, matchIndex, record?.lowerBound ?? 0) }
            return .init(dt: page.frame.intervalS, unit: page.frame.unit, channel: primary,
                         quadrature: radio.complex || plot.needsPair ? secondary : nil,
                         settings: radio.ddc, selection: selected, trigger: trigger,
                         math: appliedMath?.reference == nil ? appliedMath : nil)
        }

        mutating func replaceInput(_ input: DeskCapture.Parent, request: DeskRequest?) {
            page = input.page
            lastRequest = request
            if appliedMath?.reference != nil { appliedMath = nil }
            matches = input.hits?.matches ?? []
            totalMatches = input.hits?.total ?? 0
            let bounds = matches.indices.contains(matchIndex) ? matches[matchIndex].range : 0..<page.frame.count
            let old = viewport, delta = bounds.lowerBound - old.bounds.lowerBound
            viewport = ScopeViewport(bounds)
            if old.range != old.bounds { viewport.set(first: old.range.lowerBound + delta, count: old.range.count) }
            a = min(bounds.upperBound - 1, max(bounds.lowerBound, a + delta))
            b = min(bounds.upperBound - 1, max(bounds.lowerBound, b + delta))
            logicView = nil
            logicPageAnchor = nil
            selectedLogicIndex = nil
            detection = nil
        }
    }

    /// Only a chain rooted in a repeatable input can be reapplied. Explicit
    /// file/demo loads always open the chosen source without stale transforms.
    var followsDDC: Bool {
        guard hasDDC, !inputs.contains(where: \.pcm), let source = inputs.first?.lastRequest else { return false }
        return request.hasSameInputs(as: source)
    }

    private func enterDerived(_ next: DeskPage, target: DeskPlot, pcm: Bool) {
        let bookmark = InputBookmark(
            pcm: pcm, plot: plot, inspector: inspector, radio: radio, audio: audio, audioZoom: audioZoom,
            audioHarmonic: audioHarmonic, audioLogarithmic: audioLogarithmic,
            page: page, lastRequest: lastRequest, primary: primary, secondary: secondary,
            hidden: hidden, vertical: vertical, compare: compare, showReference: showReference,
            formula: formula, appliedMath: appliedMath, exportMath: exportMath, frequencyRange: frequencyRange,
            trigger: trigger, triggerChannel: triggerChannel, armed: armed, matches: matches,
            matchedSettings: matchedSettings, totalMatches: totalMatches, matchIndex: matchIndex,
            viewport: viewport, gate: gate, cursors: cursors, a: a, b: b, logic: logic,
            logicView: logicView, logicPageAnchor: logicPageAnchor,
            selectedLogicIndex: selectedLogicIndex, detection: detection)
        let parents = inputs
        lastRequest = nil
        appliedMath = nil
        armed = false
        compare = false
        showReference = false
        cursors = false
        vertical = [:]
        hidden = []
        setGate(.record)
        install(next, remember: false)
        inputs = parents + [bookmark]
        if !pcm {
            radio.vsa = bookmark.radio.vsa
            radio.rf.impedanceOhms = bookmark.radio.rf.impedanceOhms
            radio.rf.window = bookmark.radio.rf.window
            radio.rf.fftSize = bookmark.radio.rf.fftSize
        }
        plot = target
        inspector = 2
    }

    func downconvert(to target: DeskPlot = .iq) {
        guard !locked, plot.radio, target.radio else { return }
        if case .failure(let problem) = ddcPreview {
            error = problem.scopeDescription
            return
        }
        let source = frame, query = key, options = radio.ddc
        let q = usesQuadrature ? secondary : nil
        busy = true
        status = L("Mixing, filtering and decimating…")
        Task {
            defer { busy = false }
            do {
                let next = try await Task.detached(priority: .userInitiated) {
                    let ddc = try DDCResult(frame: source, range: query.range, channel: query.channel,
                                            quadrature: q, settings: options)
                    return try DeskPage(ddc.frame)
                }.value
                guard key == query, radio.ddc == options else {
                    status = L("Input or DDC settings changed. Original waveform retained.")
                    return
                }
                enterDerived(next, target: target, pcm: false)
                status = L("DDC ÷{0} · {1} I/Q pairs · filter delay compensated", options.decimation, frame.count)
            } catch {
                status = L("DDC incomplete. Original input retained.")
                self.error = error.scopeDescription
            }
        }
    }

    /// Map a fractional symbol center into the parent. Time cursors are
    /// discrete, so the closest sample and exact center are shown separately.
    func returnToInput(at position: Double? = nil) {
        guard !locked, hasDDC, let state = inputs.last else { return }
        var center: Double?
        if let position {
            guard position.isFinite, position >= 0, position <= Double(frame.count - 1),
                  let first = frame.metadata.details["inputFirst"].flatMap(Int.init),
                  let stride = frame.metadata.details["inputStride"].flatMap(Int.init) else { return }
            center = Double(first) + position * Double(stride)
        }
        restoreInput(state)
        status = L("Back at DDC input · {0}", frame.displaySource)
        if let center, center >= 0, center < Double(frame.count) {
            let at = min(gateRange.upperBound - 1, max(gateRange.lowerBound, Int(center.rounded())))
            showSignalInTime(at, 1)
            status = String(format: L("DDC input sample %.4f · cursor at nearest sample %d"), center, at)
        }
    }

    func extractPCM(slotIndices: [Int]? = nil, nominalRateHz: Double? = nil) {
        guard !locked, let data = current?.logic, data.report.options.bus.audio, pcmSource == nil else { return }
        let original = page, query = key
        busy = true
        status = L("Extracting PCM…")
        Task {
            defer { busy = false }
            do {
                let next = try await Task.detached(priority: .userInitiated) {
                    let samples = try data.input.pcm(frame: original.frame, options: data.report.options,
                                                     slotIndices: slotIndices, nominalRateHz: nominalRateHz)
                    return try DeskPage(samples)
                }.value
                guard query == key else {
                    status = L("Selection or protocol changed. Extract again.")
                    return
                }
                enterDerived(next, target: .audio, pcm: true)
                status = L("Extracted {0} PCM channels · {1} samples each · return to Logic for the bus data", frame.channels.count, frame.count)
            } catch {
                status = L("PCM extraction failed. Original bus retained.")
                self.error = error.scopeDescription
            }
        }
    }

    func returnToLogic() {
        guard !locked, let state = pcmSource else { return }
        restoreInput(state)
        plot = .logic
        busAcquisition=false
        status = L("Back at the original {0} waveform", logic.bus.title)
    }

    private func restoreInput(_ state: InputBookmark) {
        let parents = Array(inputs.dropLast())
        install(state.page, remember: false)
        inputs = parents
        if parents.isEmpty {deepReplaced=nil}
        lastRequest = state.lastRequest
        primary = state.primary
        secondary = state.secondary
        hidden = state.hidden
        vertical = state.vertical
        compare = state.compare
        showReference = state.showReference
        formula = state.formula
        appliedMath = state.appliedMath
        exportMath = state.exportMath
        frequencyRange = state.frequencyRange
        trigger = state.trigger
        triggerChannel = state.triggerChannel
        armed = state.armed && state.lastRequest == request
        matches = state.matches
        matchedSettings = state.matchedSettings
        totalMatches = state.totalMatches
        matchIndex = state.matchIndex
        viewport = state.viewport
        gate = state.gate
        cursors = state.cursors
        a = state.a
        b = state.b
        logic = state.logic
        logicView = state.logicView
        logicPageAnchor = state.logicPageAnchor
        selectedLogicIndex = state.selectedLogicIndex
        detection = state.detection
        plot = state.plot
        inspector = state.inspector
        radio = state.radio
        audio = state.audio
        audioZoom = state.audioZoom
        audioHarmonic = state.audioHarmonic
        audioLogarithmic = state.audioLogarithmic
    }

    /// A PCM point represents a whole synchronous frame. Its transmitted
    /// word may arrive much later than the slot-zero time stamp.
    func revealPCMWord(at sample: Int) {
        guard !locked, pcmSource != nil, (0..<frame.count).contains(sample),
              let map = PCMEventMap(frame), let offset = map.offsets[primary] else { return }
        let channel = primary
        let index = offset + sample * map.stride
        returnToLogic()
        logicPageAnchor = (gateRange, index / 96 * 96)
        selectedLogicIndex = index
        logicView = nil
        status = L("{0} sample {1} · {2} event #{3}", channel, sample, logic.bus.title, index + 1)
    }

    func showAudioDemo() {
        guard !locked else { return }
        var setup = DeskRequest()
        setup.simulation.rateHz = 48_000
        setup.simulation.samples = 32_768
        setup.simulation.channels = [
            "A0": ScopeSimulation.signalPreset(.audio, rateHz: setup.simulation.rateHz),
            "A1": .init(frequencyHz: 1000, amplitudeV: 0.7, phaseDeg: 60)
        ]
        audio = .init()
        audioZoom = nil
        audioHarmonic = nil
        audioLogarithmic = true
        loadExample(setup, view: .audio, panel: 2)
    }
}
