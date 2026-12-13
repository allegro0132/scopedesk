import AppKit
import SwiftUI
import UniformTypeIdentifiers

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
    }

    @Published var request = DeskRequest()
    @Published var capture = ScopeCaptureSettings()
    @Published private(set) var page: DeskPage
    @Published private(set) var history: [Saved] = []
    @Published private(set) var serial = 1
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published var fps = 10
    @Published var recordLimit = 10
    @Published private(set) var recordingFolder: URL?
    @Published private(set) var recorded = 0
    @Published var status = L("Simulator ready")
    @Published var error: String?
    @Published var hardware: InstrumentStatus?
    @Published var confirmSingle = false
    @Published var inspector = 0
    @Published var editChannel = "A0"

    @Published var plot = DeskPlot.time {
        didSet {
            if plot != oldValue { heldMeter = nil }
            if plot == .iq || plot == .vsa {
                radio.setComplex(true, rate: frame.intervalS.map { 1 / $0 })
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
    @Published var viewport: ScopeViewport
    @Published var cursors = false
    @Published var a = 0
    @Published var b = 0

    @Published var trigger = TriggerSearch(hysteresis: 0.02, pretrigger: 500, length: 2_000)
    @Published var triggerChannel = "A0"
    @Published private(set) var matches = [TriggerSearch.Match]()
    @Published private(set) var totalMatches = 0
    @Published private(set) var matchIndex = 0
    private var matchedSettings: (TriggerSearch, String)?
    @Published var armed = false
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

    init(sharedURL: URL = ScopeSnapshot.sharedURL) {
        self.sharedURL = sharedURL
        shared = FileManager.default.fileExists(atPath: sharedURL.path)
        // The built-in demo has no external inputs and never accesses the host.
        let frame = try! ScopeFrame.simulate()
        page = try! DeskPage(frame)
        viewport = ScopeViewport(0..<frame.count)
        a = frame.count / 3
        b = 2 * frame.count / 3
        history = [Saved(frame: frame, serial: serial)]
        lastRequest = request
    }

    var frame: ScopeFrame { page.frame }
    var channels: [String] { page.channels }
    var visible: [String] { channels.filter { !hidden.contains($0) } }
    var locked: Bool { busy || running || detecting }
    var match: TriggerSearch.Match? { matches.indices.contains(matchIndex) ? matches[matchIndex] : nil }
    var recordRange: Range<Int> { match?.range ?? (0..<frame.count) }
    var gateRange: Range<Int> {
        switch gate {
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
                     window: window, removeDC: removeDC, fftLimit: fftLimit, bins: bins,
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
        let prior = query.rfHoldID == nil ? nil : lastRFHold
        let result: Result<DeskPage.Analysis, Error> = await withCheckedContinuation { resume in
            processor.async { resume.resume(returning: Result { try original.analyze(query, priorHold: prior) }) }
        }
        guard !Task.isCancelled, key == query else { return }
        switch result {
        case .success(let data):
            analysis = data
            if query.plot == .rf { lastRFHold = data.rfPreview?.hold }
            if query.plot.meter { meterLog.append(data, frame: original.sourceFrame(query.channel), serial: serial) }
            if let report = data.logic?.report, report.options.bus.audio,
               logicView == nil || logicView?.bounds != gateRange {
                focusAudioWords(report)
            }
        case .failure(let e): analysisError = e.localizedDescription
        }
    }

    func placeCursors() {
        a = viewport.index(at: 1.0 / 3)
        b = viewport.index(at: 2.0 / 3)
    }

    func zoomCursors() { viewport.set(first: min(a, b), count: abs(a - b) + 1) }

    func setGate(_ next: DeskGate) {
        if gate != next { resetLogicView(); signalPage = nil; heldMeter = nil }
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
        if primary == name, let next = visible.first { select(next) }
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
        viewport = ScopeViewport(matches[index].range)
        placeCursors()
    }

    private func updateMatches(_ hits: TriggerSearch.Result?, applied: (TriggerSearch, String)?) {
        matches = hits?.matches ?? []
        totalMatches = hits?.total ?? 0
        if matches.isEmpty { clearTrigger() }
        else {
            matchedSettings = applied
            show(0)
        }
    }

    func search() {
        guard !locked else { return }
        let settings = trigger, name = triggerChannel, source = frame
        busy = true
        Task {
            defer { busy = false }
            do {
                let hits = try await Task.detached {
                    try settings.find(source.samples(name, 0..<source.count), limit: 4096)
                }.value
                updateMatches(hits, applied: (settings, name))
                status = hits.total == 0 ? L("No complete trigger records found") : L("Records found · {0}", hits.total)
            } catch { self.error = error.localizedDescription }
        }
    }

    private func install(_ next: DeskPage, hits: TriggerSearch.Result? = nil, applied: (TriggerSearch, String)? = nil,
                         remember: Bool = true,
                         preserve: Bool = false, resetRadio: Bool = true) {
        let previous = page
        let keep = preserve && previous.frame.count == next.frame.count && previous.frame.channels == next.frame.channels
        inputs = []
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
        if previous.frame.channels != frame.channels || previous.frame.unit != frame.unit {
            vertical = [:]
            hidden = []
            if hits == nil, let m = page.metrics[triggerChannel] {
                trigger.level = m.midLevel
                trigger.hysteresis = m.peakToPeak * 0.01
            }
        }
        if frame.intervalS == nil && plot.needsClock || names.count < 2 && plot.needsPair { plot = .time }
        if !keep || hits != nil || !matches.isEmpty { updateMatches(hits, applied: applied) }
        if trigger.length > frame.count && hits == nil && !preserve && frame.metadata.details["acquisition"] != "roll" {
            trigger.length = max(1, frame.count / 4)
            trigger.pretrigger = trigger.length / 4
        }
        if remember { rememberInput(frame) }
    }

    private func rememberInput(_ source: ScopeFrame) {
        serial += 1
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
            } catch { self.error = error.localizedDescription }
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
            } catch { self.error = error.localizedDescription }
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
            } catch { self.error = error.localizedDescription }
        }
    }

    func stop() {
        guard running else { return }
        work?.cancel()
        status = L("Stopping…")
    }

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
        catch { self.error = error.localizedDescription }
    }

    func autoScale() {
        guard let index = page.index(primary), let metrics = page.metrics[primary] else { return }
        let scale = ScopeAutoScale(index: index, metrics: metrics, intervalS: frame.intervalS, bounds: recordRange)
        vertical = [:]
        stacked = true
        plot = .time
        viewport = ScopeViewport(recordRange)
        viewport.set(first: scale.range.lowerBound, count: scale.range.count)
        placeCursors()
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
        let applied = armed ? (trigger, triggerChannel) : nil
        do {
            stream = try DeskCapture(initial, settings: settings, loop: loop, recording: recording, math: useMath,
                                     search: applied?.0, triggerChannel: triggerChannel,
                                     converters: converted ? inputs.map(\.converter) : [])
        } catch { self.error = error.localizedDescription; return }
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
                    let pause: UInt64 = monitor ? 500_000_000 : 1_000_000_000 / UInt64(max(1, fps))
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
                        liveQuery = key
                        await refreshAnalysis()
                        liveQuery = nil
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
            catch { status = L("Acquisition stopped. Last frame retained."); self.error = error.localizedDescription }
            if recording != nil { recorded = await stream.ordinal }
            // A short replay can finish or an input can go idle before the
            // next half-second tick. Always flush the last displayed frame.
            do { try await publish(force: true) }
            catch { status = L("Failed to share the last frame."); self.error = error.localizedDescription }
        }
    }

    func open(_ url: URL) {
        guard !locked else { return }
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

    func choose() {
        guard !locked else { return }
        let dialog = NSOpenPanel()
        dialog.allowedContentTypes = ScopeFrame.supported.compactMap { UTType(filenameExtension: $0) }
        if dialog.runModal() == .OK, let url = dialog.url { open(url) }
    }

    func scan(single: Bool = false) {
        guard !locked else { return }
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
                if !single { status = L("Device status refreshed") }
            } catch { hardware = nil; self.error = error.localizedDescription }
        }
    }

    var selection: DeskSelection {
        let event = match.flatMap { hit in
            matchedSettings.map { DeskSelection.Event(match: hit, channel: $0.1, settings: $0.0) }
        }
        return DeskSelection(page: page, key: key, gate: gate, event: event, cursors: cursors ? (a, b) : nil,
                             mathOnly: exportMath, timingView: integrityView == .timing,
                             radioView: radio.view(for: plot), mixer: plot.radio ? radio.ddc : nil)
    }

    func export(_ type: DeskOutput, publish: Bool = false) {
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
                try await Task.detached { try target.write(type, to: url, analysis: analysis) }.value
                if publish { shared = true }
                status = publish ? L("Published {0} samples to MCP", target.key.range.count) : L("Saved ") + url.lastPathComponent
            } catch { self.error = error.localizedDescription }
        }
    }

    func revoke() {
        guard !locked else { return }
        do {
            let url = sharedURL
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            shared = false
            status = L("Snapshot withdrawn. Clients retain any frames already read.")
        } catch { self.error = error.localizedDescription }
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
        let stacked, compare, showReference: Bool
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
            let selected: Range<Int>?
            switch gate {
            case .record: selected = matches.isEmpty ? nil : viewport.bounds
            case .visible: selected = viewport.range == 0..<page.frame.count ? nil : viewport.range
            case .cursors: selected = min(a, b)..<(max(a, b) + 1)
            }
            let trigger = matchedSettings.map { ($0.0, $0.1, matchIndex, viewport.bounds.lowerBound) }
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
            hidden: hidden, vertical: vertical, stacked: stacked, compare: compare, showReference: showReference,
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
        stacked = true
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
            error = problem.localizedDescription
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
                self.error = error.localizedDescription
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
                self.error = error.localizedDescription
            }
        }
    }

    func returnToLogic() {
        guard !locked, let state = pcmSource else { return }
        restoreInput(state)
        plot = .logic
        inspector = 4
        status = L("Back at the original {0} waveform", logic.bus.title)
    }

    private func restoreInput(_ state: InputBookmark) {
        let parents = Array(inputs.dropLast())
        install(state.page, remember: false)
        inputs = parents
        lastRequest = state.lastRequest
        primary = state.primary
        secondary = state.secondary
        hidden = state.hidden
        vertical = state.vertical
        stacked = state.stacked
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
