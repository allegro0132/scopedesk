import Foundation

/// The transport serializes calls. Each connection owns a small LRU. IDs
/// never alias another page, even when the user publishes a newer snapshot.
final class ScopeTools {
    private let library: FileLibrary?
    private let sources: [String]
    private let catalog: [ScopeTool]
    private let sharedURL: URL?
    private var handles = [Handle]()
    private var serial = 0
    private var lastCacheRead: TimeInterval = -.infinity
    private var lastStatusRead: TimeInterval = -.infinity
    private let readHost: ([String]) throws -> Data
    var descriptors: [JSONObject] { catalog.map(\.descriptor) }

    /// One measured range and one transform per frame. A change of selection
    /// replaces them, so paging a spectrum has constant memory cost.
    private final class Handle {
        struct FFTKey: Equatable {
            let channel: String
            let range: Range<Int>
            let window: FFTWindow
            let removeDC: Bool
            let maxFFT: Int
            let peakCount: Int
        }
        let id: String
        let data: IndexedFrame
        private var transform: (FFTKey, TraceSpectrum)?
        private var measuredRange: Range<Int>?
        private var metrics = [String: TraceMetrics]()
        var logic = LogicTools()
        var signals = SignalTools()
        var meters = MeterTools()
        var audio = AudioTools()
        var rf = RFTools()
        let mappedParent: String?

        init(_ id: String, _ data: IndexedFrame, mappedParent: String?) {
            self.id = id
            self.data = data
            self.mappedParent = mappedParent
        }

        func measurement(_ channel: String, range: Range<Int>) throws -> TraceMetrics {
            if measuredRange != range {
                metrics.removeAll(keepingCapacity: true)
                measuredRange = range
            }
            if let hit = metrics[channel] { return hit }
            let m = try ScopeDSP.measure(data.frame.samples(channel, range), intervalS: data.frame.intervalS ?? 1)
            metrics[channel] = m
            return m
        }

        func spectrum(_ key: FFTKey) throws -> TraceSpectrum {
            if let (current, hit) = transform, current == key { return hit }
            let spec = try ScopeDSP.spectrum(data.frame.samples(key.channel, key.range),
                                             intervalS: data.frame.clock(), window: key.window,
                                             removeDC: key.removeDC, maxFFT: key.maxFFT, peakCount: key.peakCount)
            transform = (key, spec)
            return spec
        }
    }

    init(root: URL? = nil, sharedURL: URL? = nil, cache: Bool = false,
         readHost: @escaping ([String]) throws -> Data = ScopeHost.run) throws {
        self.readHost = readHost
        library = try root.map(FileLibrary.init)
        self.sharedURL = sharedURL
        var enabled = ["demo"]
        if root != nil { enabled.append("file") }
        if sharedURL != nil { enabled.append("shared") }
        if cache { enabled.append("cache") }
        sources = enabled
        catalog = ScopeTool.catalog(sources: enabled)
    }

    private func info(_ id: String, _ frame: ScopeFrame) -> JSONObject {
        var result: JSONObject = ["frameId": id, "channels": frame.channels, "unit": frame.unit,
                                  "count": frame.count, "sourceFirst": frame.first,
                                  "source": frame.source, "clockKnown": frame.intervalS != nil]
        result["startS"] = frame.startS
        result["intervalS"] = frame.intervalS
        if let center = frame.metadata.details["centerHz"].flatMap(Double.init), center.isFinite {
            result["centerHz"] = center
        }
        return result
    }

    private func retain(_ frame: ScopeFrame, mappedParent: String? = nil) throws -> JSONObject {
        guard frame.channels.count * frame.count <= 16_000_000 else {
            throw ScopeError(L("Waveform exceeds cache capacity. Shorten the range or select fewer channels."))
        }
        let value = IndexedFrame(frame)
        serial += 1
        let id = "f" + String(serial)
        var result = info(id, frame)
        result["metadata"] = try encodedObject(frame.metadata)
        result["analysis"] = suggestion(id, frame)
        if frame.hasDDCSource {
            result["sourceMap"] = try RFOrigin(frame, parentFrameId: mappedParent).object
        }
        var evicted = [String]()
        while handles.count >= 8 || handles.reduce(value.sampleCost, { $0 + $1.data.sampleCost }) > 16_000_000 {
            evicted.append(handles.removeFirst().id)
        }
        handles.append(Handle(id, value, mappedParent: mappedParent))
        if !evicted.isEmpty { result["evicted"] = evicted }
        return result
    }

    /// The least recently used derived arrays can be recomputed without
    /// evicting immutable source frames or invalidating the client's IDs.
    private func trimRF(reserving temporary: Int = 0) {
        var bytes = handles.reduce(temporary) { $0 + $1.rf.byteCost }
        for h in handles where bytes > 32 * 1024 * 1024 && h.rf.byteCost > 0 {
            bytes -= h.rf.byteCost
            h.rf.release()
        }
    }

    /// Validate every additional ID and local range before running an FFT.
    /// The frames are immutable. They need no shared clock origin or trigger.
    private func holdInputs(_ ids: [String], primary: Handle, first: Int, count: Int?,
                            channel: String, quadrature: String?) throws -> [(Handle, Range<Int>)] {
        guard !ids.contains(primary.id) else { throw ScopeError(L("holdFrameIds must exclude the primary frame.")) }
        return try ids.map { id in
            guard let handle = handles.first(where: { $0.id == id }) else {
                throw ScopeError(L("Unknown or evicted holdFrameId: {0}", id))
            }
            let frame = handle.data.frame
            let n = count ?? (frame.count - first)
            guard n >= 16, first + n <= frame.count else {
                throw ScopeError(L("The range for held frame {0} is out of bounds or shorter than 16 samples.", id))
            }
            guard frame.channels.contains(channel), quadrature.map(frame.channels.contains) ?? true else {
                throw ScopeError(L("Held frame {0} lacks a selected channel.", id))
            }
            return (handle, first..<(first + n))
        }
    }

    /// Keep the primary spectrum most recent. Merge and release references
    /// one at a time so a multi-page query never pins eight large reports.
    private func heldSpectrum(primary: Handle, others: [(Handle, Range<Int>)], channel: String,
                              quadrature: String?, args: JSONObject) throws -> JSONObject {
        guard let reference = primary.rf.currentSpectrum else { throw ScopeError(L("The primary spectrum is unavailable.")) }
        var hold = try RFHold(reference, frame: primary.data.frame)
        var segments = [reference.segmentCount]
        let traces = reference.meanPower.capacity + reference.minPower.capacity + reference.maxPower.capacity
        let reserved = traces * MemoryLayout<Double>.stride
        // Check metadata against the reference grid before transforming any
        // companions. RFHold.include also checks each actual report below.
        for (handle, range) in others {
            let frame = handle.data.frame
            guard hold.matches(reference, frame: frame) else {
                throw ScopeError(L("Held frame {0} differs from the primary in timebase, units or RF settings.", handle.id))
            }
            let grid = try RFMeasurementGrid(count: range.count, intervalS: frame.clock(),
                                             complex: quadrature != nil, unit: frame.unit, settings: reference.settings)
            guard grid.size == reference.fftSize else {
                throw ScopeError(L("The actual FFT size for held frame {0} differs from the primary.", handle.id))
            }
        }
        for (handle, range) in others {
            guard let index = handles.firstIndex(where: { $0 === handle }) else { throw ScopeError(L("Held frame expired.")) }
            handles.remove(at: index)
            handles.insert(handle, at: handles.count - 1)
            // On a miss the auxiliary spectrum contains only three traces
            // and one scalar per segment. It replaces this handle's cache.
            let count = 1 + (range.count - reference.fftSize) / reference.hopSamples
            let bytes = (traces + count) * MemoryLayout<Double>.stride
            trimRF(reserving: reserved + max(0, bytes - handle.rf.byteCost))
            let frame = handle.data.frame
            let report = try handle.rf.holdSpectrum(reference.settings, frame: frame, range: range,
                                                     channel: channel, quadrature: quadrature)
            try hold.include(report, frame: frame)
            segments.append(report.segmentCount)
            trimRF(reserving: reserved)
        }
        return try RFTools.holdPage(hold, reference: reference, frameIds: [primary.id] + others.map { $0.0.id },
                                    segments: segments, args: args)
    }

    /// Never execute a snapshot hint. Construct a new call for this handle
    /// from typed settings and check it against the advertised tool schema.
    private func suggestion(_ id: String, _ frame: ScopeFrame) -> JSONObject? {
        guard let hint = AnalysisHint.read(frame) else { return nil }
        var args: JSONObject = ["frameId": id]
        if hint.first != 0 || hint.count != frame.count {
            args["first"] = hint.first
            args["count"] = hint.count
        }
        let name: String
        let names: [String]
        switch hint.action {
        case .rf, .iq, .vsa, .ddc:
            guard let (tool, channels, values) = try? RFTools.hint(hint, frame: frame) else { return nil }
            name = tool
            names = channels
            args.merge(values) { prior, _ in prior }
        case .audio(let channel, let settings):
            guard let dt = frame.intervalS, hint.count >= 8,
                  (try? settings.validate(unit: frame.unit, intervalS: dt)) != nil,
                  let values = try? encodedObject(settings) else { return nil }
            name = "scope_audio"; names = [channel]
            args.merge(values) { prior, _ in prior }
        case .measure(let channel):
            name = "scope_measure"; names = [channel]; args["channels"] = names
        case .histogram(let channel, let bins):
            name = "scope_histogram"; names = [channel]; args["bins"] = bins
        case .xy(let channel, let other):
            name = "scope_xy"; names = [channel, other]; args["other"] = other
        case .spectrum(let channel, let window, let removeDC, let maximum, let low, let high):
            guard frame.intervalS != nil, (low == nil) == (high == nil) else { return nil }
            name = "scope_spectrum"; names = [channel]
            args["window"] = window.rawValue
            args["removeDC"] = removeDC
            args["maxFFT"] = maximum
            args["lowHz"] = low
            args["highHz"] = high
        case .decode(let options):
            guard (frame.intervalS != nil) != (options.rateHz != nil) else { return nil }
            name = "scope_decode"; names = options.names
            args = LogicTools.decodeArguments(options, for: args)
        case .pwm(let channel, let settings):
            guard let values = try? encodedObject(settings) else { return nil }
            name = "scope_pwm"; names = [channel]
            args.merge(values) { prior, _ in prior }
            if settings.nominalHz == nil { args["tolerancePercent"] = nil }
        case .integrity(let channel, let settings, let timing):
            guard let values = try? encodedObject(settings) else { return nil }
            name = "scope_integrity"; names = [channel]
            args.merge(values) { prior, _ in prior }
            if timing { args["eventType"] = "tie" }
        case .dmm(let channel, let settings):
            guard (try? settings.validate(unit: frame.unit)) != nil,
                  let values = try? MeterTools.hint(settings, gate: settings.gate, count: hint.count,
                                                    intervalS: frame.intervalS, counter: false) else { return nil }
            name = "scope_dmm"; names = [channel]
            args.merge(values) { prior, _ in prior }
        case .counter(let channel, let settings):
            guard (try? settings.validate(intervalS: frame.intervalS)) != nil,
                  let values = try? MeterTools.hint(settings, gate: settings.gate, count: hint.count,
                                                    intervalS: frame.intervalS, counter: true) else { return nil }
            name = "scope_counter"; names = [channel] + [settings.other].compactMap { $0 }
            args.merge(values) { prior, _ in prior }
        }
        guard Set(names).count == names.count, Set(names).isSubset(of: frame.channels),
              let tool = catalog.first(where: { $0.name == name }) else { return nil }
        if tool.required.contains("channel") { args["channel"] = names.first }
        do { try tool.validate(args) } catch { return nil }
        return ["name": name, "arguments": args]
    }

    private func list(_ offset: Int, includeStatus: Bool) throws -> JSONObject {
        let names = try library?.files() ?? []
        let page = names.dropFirst(offset).prefix(100)
        var result: JSONObject = ["sources": sources, "files": Array(page), "total": names.count,
                                  "frames": handles.map { info($0.id, $0.data.frame) }]
        if offset + page.count < names.count { result["next"] = offset + page.count }
        if let sharedURL {
            let revision = ScopeSnapshot.revision(of: sharedURL)
            result["snapshotAvailable"] = revision != nil
            result["revision"] = revision
        }
        if includeStatus {
            let now = ProcessInfo.processInfo.systemUptime
            guard sources.contains("cache"), now - lastStatusRead >= 0.5 else {
                throw ScopeError(L("Status disabled or refreshed within the last 500 ms"))
            }
            lastStatusRead = now
            let status = try InstrumentStatus.scan(run: readHost)
            // These are discovery hints only. Opening a cache still verifies
            // the full response. Do not expose the complete PCI registry.
            var cards = [JSONObject]()
            for name in ["A", "B"] {
                guard let board = status.card(name) else { continue }
                var entry: JSONObject = ["card": name, "reportedCaches": board.reportedCaches]
                entry["probeVersion"] = board.probe["ProbeVersion"]
                entry["fifoSequence"] = !board.earlyCachesClosed && board.normalReported ? board.sequence : nil
                entry["dmaBytes"] = board.earlyCachesClosed ? nil : board.dmaBytes
                cards.append(entry)
            }
            result["status"] = ["probeOK": status.probeOK, "capabilitiesOK": status.capabilitiesOK,
                                "adcAlignmentOK": status.adcAlignmentOK, "errorCount": status.errors.count, "cards": cards]
        }
        return result
    }

    private func open(_ args: JSONObject) throws -> JSONObject {
        let first = args["first"] as? Int ?? 0
        let count = args["count"] as? Int
        let raw = args["raw"] as? Bool ?? false
        let lanes = args["lanes"] as? Bool ?? false
        func allow(_ fields: Set<String>) throws {
            guard Set(args.keys).subtracting(["source"]).isSubset(of: fields) else {
                throw ScopeError(L("Arguments do not apply to this source. Check scope_open."))
            }
        }
        switch args["source"] as? String {
        case "demo":
            if let raw = args["rf"] as? String, let example = RFDemo(rawValue: raw) {
                try allow(["rf", "first", "count", "noiseV", "seed"])
                let frame = try RFTools.demo(example, first: first, count: count, args: args)
                var value = try retain(frame)
                if frame.count >= 16 {
                    var rf = try encodedObject(example.rfSettings)
                    rf["frameId"] = value["frameId"]
                    rf["channel"] = frame.channels[0]
                    if !example.real { rf["quadrature"] = "Q" }
                    value["rf"] = rf
                }
                return value
            }
            if let name = args["protocol"] as? String, let bus = LogicBus(rawValue: name) {
                try allow(bus == .i2s ? ["protocol", "first", "count", "tone"] : ["protocol", "first", "count"])
                let tone = args["tone"] as? Bool ?? false
                let frame = try ScopeFrame.logicExample(bus, first: first, count: count, tone: tone)
                var value = try retain(frame)
                let setup = bus.options(channels: frame.channels, example: true, tone: tone)
                value["decode"] = LogicTools.decodeArguments(setup, for: ["frameId": value["frameId"]!])
                return value
            }
            try allow(["first", "count", "rateHz", "frequencyHz", "shape", "amplitudeV", "noiseV",
                       "offsetV", "phaseDeg", "duty", "endHz", "sweepS", "seed"])
            var settings = ScopeSimulation()
            if let seed = args["seed"] as? Int { settings.seed = UInt64(seed) }
            let audio = args["shape"] as? String == "audio"
            settings.samples = count ?? (audio ? 32_768 : settings.samples)
            if let rate = args["rateHz"] as? Double ?? (audio ? 48_000 : nil) {
                // Keep the default waveforms below Nyquist at audio rates too.
                let scale = min(1, rate / settings.rateHz)
                settings.channels = settings.channels.mapValues {
                    var signal = $0
                    signal.frequencyHz *= scale
                    signal.endHz *= scale
                    signal.sweepS /= scale
                    return signal
                }
                settings.rateHz = rate
            }
            if let name = args["shape"] as? String, let shape = ScopeSimulation.Shape(rawValue: name) {
                if shape == .pwm || shape == .nrz || shape == .audio {
                    settings.channels["A0"] = ScopeSimulation.signalPreset(shape, rateHz: settings.rateHz)
                } else { settings.channels["A0"]?.shape = shape }
            }
            if let frequency = args["frequencyHz"] as? Double { settings.channels["A0"]?.frequencyHz = frequency }
            if let v = args["amplitudeV"] as? Double { settings.channels["A0"]?.amplitudeV = v }
            if let v = args["noiseV"] as? Double { settings.channels["A0"]?.noiseV = v }
            if let v = args["offsetV"] as? Double { settings.channels["A0"]?.offsetV = v }
            if let v = args["phaseDeg"] as? Double { settings.channels["A0"]?.phaseDeg = v }
            if let v = args["duty"] as? Double { settings.channels["A0"]?.duty = v }
            if let v = args["endHz"] as? Double { settings.channels["A0"]?.endHz = v }
            if let v = args["sweepS"] as? Double { settings.channels["A0"]?.sweepS = v }
            return try retain(.simulate(settings, first: first))
        case "file":
            try allow(["file", "record", "first", "count", "raw", "lanes"])
            guard let library, let file = args["file"] as? String else { throw ScopeError(L("Specify a file from scope_list")) }
            return try retain(library.load(file, record: args["record"] as? Int ?? 1,
                                           first: first, limit: count ?? Waveform.maxSamples, raw: raw).splittingLanes(lanes))
        case "shared":
            try allow(["first", "count", "ifChanged", "lanes"])
            guard let sharedURL else { throw ScopeError(L("Sharing disabled")) }
            if let previous = args["ifChanged"] as? String, previous == ScopeSnapshot.revision(of: sharedURL) {
                return ["unchanged": true, "revision": previous]
            }
            let frame = try ScopeFrame.open(sharedURL, first: first, limit: count ?? Waveform.maxSamples)
            var result = try retain(frame.splittingLanes(lanes))
            result["revision"] = frame.metadata.details["revision"]
            return result
        case "cache":
            try allow(["card", "kind", "raw", "lanes"])
            guard let card = args["card"] as? String,
                  let kind = ScopeCacheKind(rawValue: args["kind"] as? String ?? "") else {
                throw ScopeError(L("Specify card and kind for the read-only cache"))
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastCacheRead >= 0.5 else { throw ScopeError(L("Reuse the handle or wait 500 ms before refreshing")) }
            lastCacheRead = now
            let data = try readHost(kind.arguments(card: card))
            let frame = try ScopeFrame.decodeCache(data, card: card, kind: kind, raw: raw)
            return try retain(frame.splittingLanes(lanes))
        default: throw ScopeError(L("Source unavailable"))
        }
    }

    func call(_ name: String, _ args: JSONObject) throws -> JSONObject {
        guard let tool = catalog.first(where: { $0.name == name }) else { throw ScopeError(L("Unknown tool")) }
        try tool.validate(args)
        if name == "scope_list" {
            return try list(args["offset"] as? Int ?? 0, includeStatus: args["includeStatus"] as? Bool ?? false)
        }
        if name == "scope_open" {
            do { return try open(args) }
            catch let err as ScopeError { throw err }
            catch { throw ScopeError(L("Cannot read data. Check the source, format and file integrity.")) }
        }
        if name == "scope_average", let ids = args["frameIds"] as? [String] {
            var average = ScopeAverage()
            for id in ids {
                guard let handle = handles.first(where: { $0.id == id }) else { throw ScopeError(L("Unknown or evicted frameId")) }
                try average.include(handle.data.frame)
            }
            let used = handles.filter { ids.contains($0.id) }
            handles.removeAll { ids.contains($0.id) }
            handles.append(contentsOf: used)
            var result = try retain(average.result())
            result["parentFrameIds"] = ids
            return result
        }
        guard let id = args["frameId"] as? String,
              let pos = handles.firstIndex(where: { $0.id == id }) else {
            throw ScopeError(L("Unknown or evicted frameId. Call scope_list or scope_open."))
        }
        let handle = handles.remove(at: pos)
        if name == "scope_close" { return ["frameId": id, "released": true] }
        handles.append(handle)
        let frame = handle.data.frame
        let first = args["first"] as? Int ?? 0
        let count = args["count"] as? Int ?? (frame.count - first)
        guard count > 0, first + count <= frame.count else { throw ScopeError(L("Frame range exceeds {0} samples", frame.count)) }
        let range = first..<(first + count)
        let names = args["channels"] as? [String] ?? (name == "scope_detect" ? Array(frame.channels.prefix(4)) : frame.channels)
        guard Set(names).isSubset(of: frame.channels) else { throw ScopeError(L("Unknown channel")) }
        var result: JSONObject = ["frameId": id, "first": first, "count": count, "unit": frame.unit,
                                  "sourceFirst": frame.first + first, "clockKnown": frame.intervalS != nil]
        result["startS"] = frame.time(first)
        result["intervalS"] = frame.intervalS
        if name == "scope_detect" {
            let scan = try handle.logic.detect(args, frame: frame, range: range, channels: names)
            return result.merging(scan) { _, b in b }
        }
        if name == "scope_decode" {
            let page = try handle.logic.decode(args, frame: frame, range: range)
            return result.merging(page) { _, b in b }
        }
        if name == "scope_pcm" {
            var pcm = try handle.logic.pcm(args, frame: frame, range: range)
            if pcm.count >= 64, let channel = pcm.channels.first {
                let action = AnalysisHint.Action.audio(channel: channel, settings: AudioSettings())
                pcm.analysisHint = try JSONEncoder().encode(AnalysisHint(first: 0, count: pcm.count, action: action))
            }
            var page = try retain(pcm)
            page["eventMap"] = try PCMEventMap(pcm).map(encodedObject)
            page["parentFrameId"] = id
            page["parentFirst"] = first
            page["parentCount"] = count
            return page
        }
        if name == "scope_samples" {
            return try samples(handle.data, args, names, range, base: result)
        }
        if name == "scope_measure" {
            var metrics = JSONObject()
            let selected = args["fields"] as? [String]
            for channel in names {
                let values = try handle.measurement(channel, range: range).summary(timed: frame.intervalS != nil)
                if let selected { metrics[channel] = values.filter { selected.contains($0.key) } }
                else { metrics[channel] = values }
            }
            result["measurements"] = metrics
            result["channels"] = names
            return result
        }
        guard let channel = args["channel"] as? String else { throw ScopeError(L("Specify channel")) }
        let x = try frame.samples(channel, range)
        result["channel"] = channel
        let otherFirst = args["otherFirst"] as? Int ?? first
        let otherID = args["otherFrameId"] as? String ?? id
        func partner() throws -> ScopeFrame {
            if otherID == id { return frame }
            guard let index = handles.firstIndex(where: { $0.id == otherID }) else {
                throw ScopeError(L("Unknown or evicted otherFrameId"))
            }
            let other = handles.remove(at: index)
            handles.append(other)
            return other.data.frame
        }
        switch name {
        case "scope_rf", "scope_iq", "scope_vsa":
            defer { trimRF() }
            let quadrature = args["quadrature"] as? String
            let extras = try (args["holdFrameIds"] as? [String]).map {
                try holdInputs($0, primary: handle, first: first, count: args["count"] as? Int,
                               channel: channel, quadrature: quadrature)
            }
            let page = try handle.rf.analyze(name, args: args, x: x, channel: channel, frame: frame,
                                             parentFrameId: handle.mappedParent)
            result.merge(page) { _, new in new }
            if let extras {
                trimRF()
                result["hold"] = try heldSpectrum(primary: handle, others: extras, channel: channel,
                                                  quadrature: quadrature, args: args)
            }
        case "scope_ddc":
            let output = try RFTools.downconvert(args, channel: channel, frame: frame, range: range)
            result = try retain(output.frame, mappedParent: id)
            result["ddc"] = output.summary
            result["centerHz"] = output.centerHz
            result["parentFrameId"] = id
            result["parentFirst"] = first
            result["parentCount"] = count
        case "scope_audio":
            result["audio"] = try handle.audio.analyze(args, x: x, channel: channel, frame: frame)
        case "scope_dmm":
            result["dmm"] = try handle.meters.dmm(args, x, channel: channel, frame: frame)
        case "scope_counter":
            result["counter"] = try handle.meters.counter(args, x, channel: channel, frame: frame)
        case "scope_pwm":
            result["pwm"] = try handle.signals.pwm(args, x, channel: channel, intervalS: frame.intervalS)
        case "scope_integrity":
            result["integrity"] = try handle.signals.integrity(args, x, channel: channel, intervalS: frame.intervalS)
        case "scope_histogram":
            result["histogram"] = try encodedObject(ScopeDSP.histogram(x, bins: args["bins"] as? Int ?? 64))
        case "scope_xy":
            let other = args["other"] as? String ?? ""
            guard other != channel else { throw ScopeError(L("XY requires two distinct channels")) }
            let y = try frame.samples(other, range)
            let side = args["side"] as? Int
            let xy = try PhasePortrait(x: x, y: y, side: side ?? 32)
            var summary = xy.summary(x: channel, y: other)
            if side != nil {
                for (key, name) in [("xRange", channel), ("yRange", other)] {
                    let m = try handle.measurement(name, range: range)
                    let radius = m.peakToPeak * 0.59
                    summary[key] = [m.midLevel - radius, m.midLevel + radius]
                }
                summary["density"] = xy.density
            }
            result["xy"] = summary
        case "scope_compare":
            let other = args["other"] as? String ?? ""
            let reference = try partner()
            let y = try reference.pairedSamples(other, first: otherFirst, length: count, with: frame)
            let comp = try ScopeDSP.compare(x, y, intervalS: frame.intervalS ?? 1, maxLag: args["maxLag"] as? Int ?? 0)
            result["other"] = other
            result["otherFrameId"] = otherID
            result["otherFirst"] = otherFirst
            result["otherSourceFirst"] = reference.first + otherFirst
            result["otherStartS"] = reference.time(otherFirst)
            result["comparison"] = try comp.summary(timed: frame.intervalS != nil)
        case "scope_math":
            guard let op = TraceMath(rawValue: args["op"] as? String ?? ""),
                  op.needsSecond == (args["other"] != nil),
                  op.needsSecond || args["otherFrameId"] == nil && args["otherFirst"] == nil,
                  (op == .lowPass || op == .highPass) == (args["cutoffHz"] != nil),
                  op == .movingAverage || args["width"] == nil else {
                throw ScopeError(L("Check other, cutoffHz and width for the selected operation"))
            }
            let next = try frame.math(op, on: channel, with: args["other"] as? String, range: range,
                                      width: args["width"] as? Int ?? 5, cutoffHz: args["cutoffHz"] as? Double,
                                      reference: op.needsSecond ? partner() : nil, otherFirst: args["otherFirst"] as? Int)
            result = try retain(next, mappedParent: next.hasDDCSource ? id : nil)
            result["parentFrameId"] = id
            if next.hasDDCSource {
                result["parentFirst"] = first
                result["parentCount"] = count
            }
            if op.needsSecond {
                result["otherFrameId"] = otherID
                result["otherFirst"] = otherFirst
            }
        case "scope_spectrum":
            let window = FFTWindow(rawValue: args["window"] as? String ?? "") ?? .hann
            let spectrum = try handle.spectrum(.init(channel: channel, range: range, window: window,
                                                     removeDC: args["removeDC"] as? Bool ?? true,
                                                     maxFFT: args["maxFFT"] as? Int ?? 65_536,
                                                     peakCount: args["peakCount"] as? Int ?? 8))
            result.merge(try spectrum.summary()) { _, new in new }
            if args["lowHz"] != nil || args["highHz"] != nil {
                guard let lo = args["lowHz"] as? Double, let hi = args["highHz"] as? Double else {
                    throw ScopeError(L("Specify both lowHz and highHz for band measurements"))
                }
                result["band"] = try encodedObject(spectrum.band(lowHz: lo, highHz: hi))
            }
            if let n = args["binCount"] as? Int {
                let start = args["firstBin"] as? Int ?? 0
                let end = min(start + n, spectrum.amplitudes.count)
                guard start < end else { throw ScopeError(L("firstBin is outside the spectrum")) }
                result["firstBin"] = start
                result["amplitudes"] = Array(spectrum.amplitudes[start..<end])
                if end < spectrum.amplitudes.count { result["nextBin"] = end }
            } else if args["firstBin"] != nil { throw ScopeError(L("Specify binCount with firstBin")) }
        case "scope_events":
            let search = TriggerSearch(mode: TriggerSearch.Mode(rawValue: args["mode"] as? String ?? "") ?? .rising,
                                       level: args["level"] as? Double ?? 0, hysteresis: args["hysteresis"] as? Double ?? 0,
                                       holdoff: args["holdoff"] as? Int ?? 0, minimumWidth: args["minimumWidth"] as? Int ?? 1,
                                       maximumWidth: args["maximumWidth"] as? Int ?? Waveform.maxSamples,
                                       pretrigger: args["pretrigger"] as? Int ?? 0, length: args["length"] as? Int ?? 1,
                                       delay: args["delay"] as? Int ?? 0)
            let offset = args["offset"] as? Int ?? 0
            let hits = try search.find(x, offset: offset, limit: args["limit"] as? Int ?? 32)
            result["total"] = hits.total
            result["matches"] = try hits.matches.map(encodedObject)
            if offset + hits.matches.count < hits.total { result["next"] = offset + hits.matches.count }
        default: throw ScopeError(L("Unknown tool"))
        }
        return result
    }

    private func samples(_ record: IndexedFrame, _ args: JSONObject, _ names: [String],
                         _ range: Range<Int>, base: JSONObject) throws -> JSONObject {
        var result = base
        var data = JSONObject()
        result["channels"] = names
        let mode = args["mode"] as? String ?? "envelope"
        guard mode == "peaks" || args["width"] == nil else { throw ScopeError(L("width applies to peaks only")) }
        if mode == "peaks" {
            guard args["bins"] == nil else { throw ScopeError(L("bins applies to envelope only")) }
            let width = args["width"] as? Int ?? record.frame.peakWidth ?? 16
            let end = min(range.upperBound, range.lowerBound + width * 256)
            for channel in names {
                guard let index = record.indices[channel] else { throw ScopeError(L("Unknown channel")) }
                data[channel] = try index.peakWindows(range, width: width, limit: 256).map { pair -> [Any] in
                    [pair.low, index.samples[pair.low], pair.high, index.samples[pair.high]]
                }
            }
            result["count"] = end - range.lowerBound
            result["width"] = width
            result["order"] = ["minIndex", "min", "maxIndex", "max"]
            result["peaks"] = data
            if end < range.upperBound { result["next"] = end; result["remaining"] = range.upperBound - end }
        } else if mode == "raw" {
            guard args["bins"] == nil else { throw ScopeError(L("bins applies to envelope only")) }
            let end = min(range.upperBound, range.lowerBound + 4096 / names.count)
            for channel in names { data[channel] = Array(try record.frame.samples(channel, range.lowerBound..<end)) }
            result["count"] = end - range.lowerBound
            if end < range.upperBound {
                result["next"] = end
                result["remaining"] = range.upperBound - end
            }
            result["samples"] = data
        } else {
            let bins = min(args["bins"] as? Int ?? 128, range.count)
            for channel in names {
                guard let index = record.indices[channel] else { throw ScopeError(L("Unknown channel")) }
                data[channel] = index.envelope(range, bins: bins).map { pair -> [Any] in
                    [pair.low, index.samples[pair.low], pair.high, index.samples[pair.high]]
                }
            }
            result["bins"] = bins
            result["order"] = ["minIndex", "min", "maxIndex", "max"]
            result["envelope"] = data
        }
        return result
    }
}
