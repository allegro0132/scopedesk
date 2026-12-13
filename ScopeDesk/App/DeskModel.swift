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
    @Published private(set) var page: DeskPage
    @Published private(set) var history: [Saved] = []
    @Published private(set) var serial = 1
    @Published private(set) var running = false
    @Published private(set) var busy = false
    @Published var fps = 10
    @Published var recordLimit = 10
    @Published private(set) var recordingFolder: URL?
    @Published private(set) var recorded = 0
    @Published var status = "模拟信号就绪"
    @Published var error: String?
    @Published var hardware: InstrumentStatus?
    @Published var confirmSingle = false
    @Published var inspector = 0
    @Published var editChannel = "A0"

    @Published var plot = DeskPlot.time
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
    @Published var shared = FileManager.default.fileExists(atPath: ScopeSnapshot.sharedURL.path)
    @Published var exportMath = false

    private var work: Task<Void, Never>?
    private var lastRequest: DeskRequest?
    private var liveQuery: DeskPage.Key?
    private let processor = DispatchQueue(label: "ScopeDesk.analysis", qos: .userInitiated)

    init() {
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
    var locked: Bool { busy || running }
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
                     compare: compare, lag: maxLag, reference: activeReference, referenceLag: referenceLag,
                     frequencyRange: plot == .spectrum ? frequencyRange : nil)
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
        let result: Result<DeskPage.Analysis, Error> = await withCheckedContinuation { resume in
            processor.async { resume.resume(returning: Result { try original.analyze(query) }) }
        }
        guard !Task.isCancelled, key == query else { return }
        switch result {
        case .success(let data): analysis = data
        case .failure(let e): analysisError = e.localizedDescription
        }
    }

    func placeCursors() {
        a = viewport.index(at: 1.0 / 3)
        b = viewport.index(at: 2.0 / 3)
    }

    func zoomCursors() { viewport.set(first: min(a, b), count: abs(a - b) + 1) }

    func setGate(_ next: DeskGate) {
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
        if !matches.isEmpty { status = "显示完整波形" }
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

    private func updateMatches(_ hits: TriggerSearch.Result?) {
        matches = hits?.matches ?? []
        totalMatches = hits?.total ?? 0
        if matches.isEmpty { clearTrigger() }
        else {
            matchedSettings = (trigger, triggerChannel)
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
                updateMatches(hits)
                status = hits.total == 0 ? "未找到完整触发记录" : "找到 \(hits.total) 条记录"
            } catch { self.error = error.localizedDescription }
        }
    }

    private func install(_ next: DeskPage, hits: TriggerSearch.Result? = nil, remember: Bool = true,
                         preserve: Bool = false) {
        let previous = page
        let keep = preserve && previous.frame.count == next.frame.count && previous.frame.channels == next.frame.channels
        page = next
        if previous.frame.intervalS != frame.intervalS { frequencyRange = nil }
        let names = channels
        hidden.formIntersection(names)
        if !names.contains(primary) || hidden.contains(primary) { primary = visible.first ?? names[0] }
        hidden.remove(primary)
        if !names.contains(secondary) || primary == secondary {
            secondary = names.first { $0 != primary } ?? primary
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
        if frame.intervalS == nil && plot == .spectrum || names.count < 2 && plot == .xy { plot = .time }
        if !keep || hits != nil || !matches.isEmpty { updateMatches(hits) }
        if trigger.length > frame.count && hits == nil {
            trigger.length = max(1, frame.count / 4)
            trigger.pretrigger = trigger.length / 4
        }
        if remember {
            serial += 1
            history.insert(Saved(frame: frame, serial: serial), at: 0)
            while history.count > 20 || history.reduce(0, { $0 + $1.frame.count * $1.frame.channels.count }) > 8_000_000 {
                history.removeLast()
            }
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
                status = "已恢复历史帧 #\(saved.serial)"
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
                status = "已固定 \(name) 整页为参考，按页内点号对齐"
            } catch { self.error = error.localizedDescription }
        }
    }

    func clearReference() {
        reference = nil
        status = "已清除参考波形"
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
                page = result
                if math?.reference != nil { showReference = false }
                if math != nil { select("M") }
                else {
                    exportMath = false
                    hidden.remove("M")
                    if primary == "M" { select(frame.channels[0]) }
                    if secondary == "M" { secondary = channels.first { $0 != primary } ?? primary }
                    if channels.count == 1 && plot == .xy { plot = .time }
                }
                status = math == nil ? "数学通道已关闭" : "数学通道已更新"
            } catch { self.error = error.localizedDescription }
        }
    }

    func stop() {
        guard running else { return }
        work?.cancel()
        status = "正在停止…"
    }

    func record() {
        guard !locked, request.source != .device else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "开始录制"
        panel.message = "新建一个目录保存每页原始数据，最多录制 \(recordLimit) 帧。"
        guard panel.runModal() == .OK, let parent = panel.url else { return }
        do { acquire(loop: true, recording: try DeskRecording(parent: parent, limit: recordLimit)) }
        catch { self.error = error.localizedDescription }
    }

    func acquire(loop: Bool = false, recording: DeskRecording? = nil) {
        guard !locked, !(loop && request.source == .device) else { return }
        var initial = request
        if initial.source == .file, initial.file == nil { choose(); return }
        if initial.source == .simulation && initial == lastRequest {
            initial.offset = frame.first + frame.count
        } else if initial.source == .simulation { initial.offset = 0 }
        let sameInputs = lastRequest.map { initial.hasSameInputs(as: $0) } ?? false
        if lastRequest != nil && !sameInputs { armed = false }
        let useMath = appliedMath?.reference == nil && sameInputs ? appliedMath : nil
        let search = armed ? trigger : nil, triggerName = triggerChannel
        let sharing = loop && shareRun
        let follow = loop && initial.source == .file && initial.followLatest
        let replay = loop ? DeskReplay(initial) : nil
        if follow, sharing, initial.file?.resolvingSymlinksInPath() == ScopeSnapshot.sharedURL.resolvingSymlinksInPath() {
            error = "不能同时跟随并覆盖 MCP 共享快照"
            return
        }
        if let recording {
            recordingFolder = recording.folder
            recorded = 0
        }
        running = loop
        busy = !loop
        status = loop ? "连续运行" : "正在读取…"
        work = Task {
            defer { running = false; busy = false; work = nil; if loop { shareRun = false } }
            var cursor = initial
            var pages = 0
            var revision: String?
            var lastShare: TimeInterval = -.infinity
            do {
                repeat {
                    let input = cursor
                    let pause = 1_000_000_000 / UInt64(max(1, fps))
                    var observed: String?
                    if follow, let file = input.file {
                        observed = ScopeSnapshot.revision(of: file)
                        guard observed != nil else { throw ScopeError("跟随的文件已移除或不是普通文件") }
                        if observed == revision {
                            try await Task.sleep(nanoseconds: pause)
                            continue
                        }
                    }
                    let now = ProcessInfo.processInfo.systemUptime
                    let publish = sharing && now - lastShare >= 0.5
                    let (result, hits) = try await Task.detached(priority: .userInitiated) {
                        let data: ScopeFrame
                        if let replay { data = try await replay.page(record: input.record, offset: input.offset) }
                        else { data = try input.acquire() }
                        let next = try DeskPage(data, math: useMath)
                        let hits = try search.map { try $0.find(data.samples(triggerName, 0..<data.count), limit: 4096) }
                        return (next, hits)
                    }.value
                    try Task.checkCancellation()
                    if follow, let file = input.file {
                        // Skip a superseded page. Following is a latest-value
                        // display, not a guarantee that every producer write was seen.
                        if file.pathExtension.lowercased() == "scope" {
                            // The snapshot reader pins its file descriptor and
                            // reports the inode it actually verified.
                            revision = result.frame.metadata.details["revision"]
                        } else if observed == ScopeSnapshot.revision(of: file) {
                            revision = observed
                        } else {
                            try await Task.sleep(nanoseconds: pause)
                            continue
                        }
                    }
                    if let recording {
                        let ordinal = pages + 1
                        try await Task.detached { try recording.append(result.frame, ordinal: ordinal) }.value
                        recorded = ordinal
                    }
                    request = input
                    lastRequest = input
                    appliedMath = useMath
                    install(result, hits: hits, preserve: loop && pages > 0)
                    pages += 1
                    // Backpressure on the producer keeps slow FFTs or disk writes
                    // from leaving many large frames queued behind the display.
                    if loop {
                        liveQuery = key
                        await refreshAnalysis()
                        liveQuery = nil
                        try Task.checkCancellation()
                    }
                    if publish {
                        try await Task.detached { try ScopeSnapshot.write(result.frame) }.value
                        shared = true
                        lastShare = now
                    }
                    let missing = hits?.total == 0
                    status = missing ? "未找到完整触发，显示整页" : loop ? "已读取 \(pages) 帧" : "已读取 \(frame.count) 点"
                    if let recording {
                        status = "已录制 \(pages) / \(recording.limit) 帧"
                        if pages == recording.limit { break }
                    } else if follow && !missing { status = "跟随文件 · 已更新 \(pages) 次" }
                    guard loop, let next = input.next(after: result.frame) else {
                        if loop { status = "回放结束 · \(pages) 帧" }
                        break
                    }
                    cursor = next
                    try await Task.sleep(nanoseconds: pause)
                } while !Task.isCancelled
                if Task.isCancelled { status = "已停止" }
            } catch is CancellationError { status = "已停止" }
            catch { status = "采集停止，保留上一帧"; self.error = error.localizedDescription }
        }
    }

    func open(_ url: URL) {
        guard !locked else { return }
        request.source = .file
        request.file = url
        request.followLatest = false
        request.offset = 0
        request.record = 1
        request.raw = false
        request.splitLanes = false
        armed = false
        acquire()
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
        busy = true
        Task {
            defer { busy = false }
            do {
                if single {
                    hardware = nil
                    guard let before else { throw ScopeError("请先检查双卡状态") }
                    let next = try await Task.detached {
                        try DeskPage(before.single(name, raw: raw).splittingLanes(split))
                    }.value
                    lastRequest = nil
                    appliedMath = nil
                    install(next)
                    status = "已取得 \(name) 卡单次 FIFO · 96 字"
                }
                hardware = try await Task.detached { try InstrumentStatus.scan() }.value
                if !single { status = "已更新实卡状态" }
            } catch { hardware = nil; self.error = error.localizedDescription }
        }
    }

    var selection: DeskSelection {
        let event = match.flatMap { hit in
            matchedSettings.map { DeskSelection.Event(match: hit, channel: $0.1, settings: $0.0) }
        }
        return DeskSelection(page: page, key: key, gate: gate, event: event, cursors: cursors ? (a, b) : nil,
                             mathOnly: exportMath)
    }

    func export(_ type: DeskOutput, publish: Bool = false) {
        guard !locked else { return }
        let target = selection, analysis = current
        let url: URL
        if publish { url = ScopeSnapshot.sharedURL }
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
                status = publish ? "已发布 \(target.key.range.count) 点到 MCP" : "已保存 " + url.lastPathComponent
            } catch { self.error = error.localizedDescription }
        }
    }

    func revoke() {
        guard !locked else { return }
        do {
            let url = ScopeSnapshot.sharedURL
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            shared = false
            status = "已撤回快照，已读入的帧仍由客户端保留"
        } catch { self.error = error.localizedDescription }
    }
}
