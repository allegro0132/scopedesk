import Foundation

/// A run owns its input cursor and accumulators. Reading, validation, recording
/// and processing are serialized off the UI actor. Only completed display
/// frames enter history, trigger search and the MCP sharing path.
actor DeskCapture {
    struct Update {
        let input: DeskRequest
        let page: DeskPage?
        let hits: TriggerSearch.Result?
        let ordinal: Int
        let pending: Int
        let more: Bool
    }

    private var cursor: DeskRequest
    private let settings: ScopeCaptureSettings
    private let replay: DeskReplay?
    private let follow: Bool
    private let monitor: Bool
    private let recording: DeskRecording?
    private let math: DeskMath?
    private let search: TriggerSearch?
    private let triggerChannel: String
    private let read: @Sendable (DeskRequest) throws -> ScopeFrame
    private var average = ScopeAverage()
    private var averageStart: DeskRequest?
    private var roll: ScopeRoll?
    private var revision: String?
    private var previousCache: ScopeFrame?
    private(set) var ordinal = 0

    init(_ request: DeskRequest, settings: ScopeCaptureSettings, loop: Bool,
         recording: DeskRecording? = nil, math: DeskMath? = nil, search: TriggerSearch? = nil,
         triggerChannel: String = "", read: @escaping @Sendable (DeskRequest) throws -> ScopeFrame = { try $0.acquire() }) throws {
        try settings.validate()
        cursor = request
        self.settings = settings
        self.recording = recording
        self.math = math
        self.search = settings.mode == .roll ? nil : search
        self.triggerChannel = triggerChannel
        self.read = read
        follow = loop && request.source == .file && request.followLatest
        monitor = loop && request.source == .device
        if request.source == .device {
            guard !loop || request.monitorCache, recording == nil,
                  settings.mode == .sample || settings.mode == .peak else {
                throw ScopeError("实卡仅支持读取已有缓存与峰值检测。连续查看请先启用只读监看")
            }
        }
        if settings.mode == .average && request.source == .file && request.followLatest && !loop {
            throw ScopeError("跟随平均需要多个不同的文件版本，请点击跟随")
        }
        if settings.mode == .roll {
            roll = try ScopeRoll(capacity: settings.rollDepth)
            if !follow {
                let step = settings.rollDepth / 8
                if request.source == .simulation {
                    cursor.simulation.samples = min(request.simulation.samples, step)
                    if request.demoBus != nil || request.demoRadio != nil { cursor.demoChunk = step }
                } else {
                    cursor.limit = min(request.limit, step * (request.splitLanes ? 4 : 1))
                }
            }
        }
        replay = loop || settings.mode == .average ? DeskReplay(cursor) : nil
    }

    /// nil means the same source revision is still current. Do not add a
    /// second copy of the same observation to an average or Roll window.
    func next() async throws -> Update? {
        try Task.checkCancellation()
        let input = cursor
        var observed: String?
        if follow, let file = input.file {
            observed = ScopeSnapshot.revision(of: file)
            guard observed != nil else { throw ScopeError("跟随的文件已移除或不是普通文件") }
            if observed == revision { return nil }
        }
        let raw: ScopeFrame
        if let replay {
            raw = try await replay.page(record: input.record, offset: input.offset)
        } else {
            var shot = input
            // Repeated trials share the same phase and use independent noise.
            if settings.mode == .average { shot.simulation.seed &+= UInt64(average.count) }
            raw = try read(shot)
        }
        try Task.checkCancellation()
        if follow, let file = input.file {
            if file.pathExtension.lowercased() == "scope" {
                // Snapshot reader reports the inode it actually verified.
                observed = raw.metadata.details["revision"]
            } else if observed != ScopeSnapshot.revision(of: file) { return nil }
            guard let observed, observed != revision else { return nil }
            revision = observed
        }
        if monitor {
            if let previousCache {
                guard previousCache.metadata.details["registryID"] == raw.metadata.details["registryID"] else {
                    throw ScopeError("板卡身份已改变，缓存监看已停止")
                }
                if previousCache.metadata == raw.metadata && previousCache.values == raw.values { return nil }
            }
            previousCache = raw
        }
        if let recording { try recording.append(raw, ordinal: ordinal + 1) }
        ordinal += 1
        let atLimit = recording?.limit == ordinal
        let next: DeskRequest?
        if monitor || follow { next = input }
        else if settings.mode == .average && input.source == .file && raw.metadata.records > 1 &&
                input.file?.pathExtension.lowercased() != "scope" {
            // Align equal offsets in independently triggered segments.
            var segment = input
            if segment.record < raw.metadata.records { segment.record += 1; next = segment }
            else { next = nil }
        } else { next = input.next(after: raw) }
        let frame: ScopeFrame
        var displayInput = input
        switch settings.mode {
        case .sample: frame = raw
        case .peak: frame = try raw.peakDetected(width: settings.peakWidth)
        case .roll:
            guard var buffer = roll else { throw ScopeError("滚动窗口未初始化") }
            frame = try buffer.append(raw)
            roll = buffer
        case .average:
            if average.count == 0 { averageStart = input }
            try average.include(raw, requireSameStream: follow)
            guard average.count == settings.averages else {
                if input.source != .simulation && !atLimit {
                    guard let next else {
                        throw ScopeError("只有 \(average.count) 帧可平均，需要 \(settings.averages) 帧。请减小页长或平均次数")
                    }
                    cursor = next
                }
                return Update(input: input, page: nil, hits: nil, ordinal: ordinal,
                              pending: average.count, more: !atLimit)
            }
            frame = try average.result()
            displayInput = averageStart ?? input
            average = ScopeAverage()
            averageStart = nil
        }
        try Task.checkCancellation()
        let page = try DeskPage(frame, math: math)
        let hits = try search.map { trigger -> TriggerSearch.Result in
            if frame.count < trigger.length {
                try trigger.validate(count: Waveform.maxSamples)
                return .init(total: 0, matches: [])
            }
            return try trigger.find(frame.samples(triggerChannel, 0..<frame.count), limit: 4096)
        }
        if let next { cursor = next }
        return Update(input: displayInput, page: page, hits: hits, ordinal: ordinal,
                      pending: 0, more: !atLimit && next != nil)
    }
}
