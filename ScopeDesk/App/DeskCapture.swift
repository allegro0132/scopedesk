import Foundation

/// A run owns its input cursor and accumulators. Reading, validation, recording
/// and processing are serialized off the UI actor. Only completed display
/// frames enter history, trigger search and the MCP sharing path.
actor DeskCapture {
    /// One immutable transform in a live chain. The source itself travels
    /// through the capture loop only once. An explicit partial gate follows
    /// the same trigger ordinal or stays at the same page-local coordinates.
    struct DDCStep {
        let dt: Double?
        let unit, channel: String
        let quadrature: String?
        let settings: DDCSettings
        let selection: Range<Int>?
        let trigger: (settings: TriggerSearch, channel: String, match: Int, anchor: Int)?
        let math: DeskMath?

        func convert(_ frame: ScopeFrame) throws -> (ScopeFrame, Parent) {
            guard frame.intervalS == dt, frame.unit == unit else {
                throw ScopeError(L("The input clock or units changed. DDC paused. Return to the input to reconfigure."))
            }
            var hits: TriggerSearch.Result?
            var shift = 0
            if let trigger {
                let values = try frame.samples(trigger.channel, 0..<frame.count)
                let found = try trigger.settings.find(values, limit: 4096)
                guard found.matches.indices.contains(trigger.match) else {
                    throw ScopeError(L("Trigger record {0} is missing from the new input. Last DDC result retained.", trigger.match + 1))
                }
                hits = found
                shift = found.matches[trigger.match].range.lowerBound - trigger.anchor
            }
            let range = selection.map { ($0.lowerBound + shift)..<($0.upperBound + shift) } ?? (0..<frame.count)
            guard range.lowerBound >= 0, range.upperBound <= frame.count else {
                throw ScopeError(L("The new input is too short for the DDC gate. Return to the input and shorten the gate."))
            }
            let result = try DDCResult(frame: frame, range: range, channel: channel, quadrature: quadrature,
                                       settings: settings)
            return (result.frame, Parent(page: try DeskPage(frame, math: math), hits: hits))
        }
    }

    struct Parent {
        let page: DeskPage
        let hits: TriggerSearch.Result?
    }

    struct Update {
        let input: DeskRequest
        let page: DeskPage?
        let hits: TriggerSearch.Result?
        let ordinal: Int
        let pending: Int
        let more: Bool
        var parents = [Parent]()
    }

    private var cursor: DeskRequest
    private let settings: ScopeCaptureSettings
    private let replay: DeskReplay?
    private let follow: Bool
    private let monitor: Bool
    private let recording: DeskRecording?
    private let math: DeskMath?
    private let converters: [DDCStep]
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
         triggerChannel: String = "", converters: [DDCStep] = [],
         read: @escaping @Sendable (DeskRequest) throws -> ScopeFrame = { try $0.acquire() }) throws {
        try settings.validate()
        cursor = request
        self.settings = settings
        self.recording = recording
        self.math = math
        self.converters = converters
        self.search = settings.mode == .roll ? nil : search
        self.triggerChannel = triggerChannel
        self.read = read
        follow = loop && request.source == .file && request.followLatest
        monitor = loop && request.source == .device
        if request.source == .device {
            guard !loop || request.monitorCache, recording == nil,
                  settings.mode == .sample || settings.mode == .peak else {
                throw ScopeError(L("Device mode supports cache reads and peak detection. Enable read-only monitoring for continuous updates."))
            }
        }
        if settings.mode == .average && request.source == .file && request.followLatest && !loop {
            throw ScopeError(L("Averaging across file versions requires Follow."))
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
            guard observed != nil else { throw ScopeError(L("The monitored file was removed or is no longer a regular file.")) }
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
                    throw ScopeError(L("Card identity changed. Cache monitoring stopped."))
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
            guard var buffer = roll else { throw ScopeError(L("The roll buffer is unavailable.")) }
            frame = try buffer.append(raw)
            roll = buffer
        case .average:
            if average.count == 0 { averageStart = input }
            try average.include(raw, requireSameStream: follow)
            guard average.count == settings.averages else {
                if input.source != .simulation && !atLimit {
                    guard let next else {
                        throw ScopeError(L("Only {0} of {1} frames are available. Reduce the page length or averaging count.", average.count, settings.averages))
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
        var parents = [Parent](), display = frame
        for step in converters {
            try Task.checkCancellation()
            let (converted, parent) = try step.convert(display)
            parents.append(parent)
            display = converted
        }
        let page = try DeskPage(display, math: math)
        let hits = try search.map { trigger -> TriggerSearch.Result in
            if display.count < trigger.length {
                try trigger.validate(count: Waveform.maxSamples)
                return .init(total: 0, matches: [])
            }
            return try trigger.find(display.samples(triggerChannel, 0..<display.count), limit: 4096)
        }
        if let next { cursor = next }
        return Update(input: displayInput, page: page, hits: hits, ordinal: ordinal,
                      pending: 0, more: !atLimit && next != nil, parents: parents)
    }
}
