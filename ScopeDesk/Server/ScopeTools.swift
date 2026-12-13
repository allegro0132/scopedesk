import Foundation

/// The transport serializes calls. Each connection owns a small LRU. IDs
/// never alias another page, even when the user publishes a newer snapshot.
final class ScopeTools {
    private let library: FileLibrary?
    private let sources: [String]
    private let catalog: [ScopeTool]
    private var handles = [(id: String, data: IndexedFrame)]()
    private var serial = 0
    private var lastCacheRead: TimeInterval = -.infinity
    var descriptors: [JSONObject] { catalog.map(\.descriptor) }

    init(root: URL? = nil, shared: Bool = false, cache: Bool = false) throws {
        library = try root.map(FileLibrary.init)
        var enabled = ["demo"]
        if root != nil { enabled.append("file") }
        if shared { enabled.append("shared") }
        if cache { enabled.append("cache") }
        sources = enabled
        catalog = ScopeTool.catalog(sources: enabled)
    }

    private func object<T: Encodable>(_ value: T) throws -> JSONObject {
        guard let obj = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? JSONObject else {
            throw ScopeError("结果无法序列化")
        }
        return obj
    }

    private func info(_ id: String, _ frame: ScopeFrame) -> JSONObject {
        var result: JSONObject = ["frameId": id, "channels": frame.channels, "unit": frame.unit,
                                  "count": frame.count, "sourceFirst": frame.first,
                                  "source": frame.source, "clockKnown": frame.intervalS != nil]
        result["startS"] = frame.startS
        result["intervalS"] = frame.intervalS
        return result
    }

    private func retain(_ frame: ScopeFrame) throws -> JSONObject {
        let value = IndexedFrame(frame)
        serial += 1
        let id = "f" + String(serial)
        var result = info(id, frame)
        result["metadata"] = try object(frame.metadata)
        var evicted = [String]()
        while handles.count >= 8 || handles.reduce(value.sampleCost, { $0 + $1.data.sampleCost }) > 16_000_000 {
            evicted.append(handles.removeFirst().id)
        }
        handles.append((id, value))
        if !evicted.isEmpty { result["evicted"] = evicted }
        return result
    }

    private func list(_ offset: Int) throws -> JSONObject {
        let names = try library?.files() ?? []
        let page = names.dropFirst(offset).prefix(100)
        var result: JSONObject = ["sources": sources, "files": Array(page), "total": names.count,
                                  "frames": handles.map { info($0.id, $0.data.frame) }]
        if offset + page.count < names.count { result["next"] = offset + page.count }
        if sources.contains("shared") {
            result["snapshotAvailable"] = FileManager.default.fileExists(atPath: ScopeSnapshot.sharedURL.path)
        }
        return result
    }

    private func open(_ args: JSONObject) throws -> JSONObject {
        let first = args["first"] as? Int ?? 0
        let count = args["count"] as? Int
        let raw = args["raw"] as? Bool ?? false
        func allow(_ fields: Set<String>) throws {
            guard Set(args.keys).subtracting(["source"]).isSubset(of: fields) else {
                throw ScopeError("Arguments do not apply to this source. Check scope_open.")
            }
        }
        switch args["source"] as? String {
        case "demo":
            try allow(["first", "count", "rateHz", "frequencyHz", "shape", "amplitudeV", "noiseV",
                       "offsetV", "phaseDeg", "duty", "endHz", "sweepS"])
            var settings = ScopeSimulation()
            settings.samples = count ?? settings.samples
            if let rate = args["rateHz"] as? Double {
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
            if let frequency = args["frequencyHz"] as? Double { settings.channels["A0"]?.frequencyHz = frequency }
            if let v = args["amplitudeV"] as? Double { settings.channels["A0"]?.amplitudeV = v }
            if let v = args["noiseV"] as? Double { settings.channels["A0"]?.noiseV = v }
            if let v = args["offsetV"] as? Double { settings.channels["A0"]?.offsetV = v }
            if let v = args["phaseDeg"] as? Double { settings.channels["A0"]?.phaseDeg = v }
            if let v = args["duty"] as? Double { settings.channels["A0"]?.duty = v }
            if let v = args["endHz"] as? Double { settings.channels["A0"]?.endHz = v }
            if let v = args["sweepS"] as? Double { settings.channels["A0"]?.sweepS = v }
            if let name = args["shape"] as? String, let shape = ScopeSimulation.Shape(rawValue: name) {
                settings.channels["A0"]?.shape = shape
            }
            return try retain(.simulate(settings, first: first))
        case "file":
            try allow(["file", "record", "first", "count", "raw"])
            guard let library, let file = args["file"] as? String else { throw ScopeError("Specify a file from scope_list") }
            return try retain(library.load(file, record: args["record"] as? Int ?? 1,
                                           first: first, limit: count ?? Waveform.maxSamples, raw: raw))
        case "shared":
            try allow(["first", "count"])
            return try retain(.open(ScopeSnapshot.sharedURL, first: first, limit: count ?? Waveform.maxSamples))
        case "cache":
            try allow(["card", "kind", "raw"])
            guard let card = args["card"] as? String,
                  let kind = ScopeCacheKind(rawValue: args["kind"] as? String ?? "") else {
                throw ScopeError("Specify card and kind for the read-only cache")
            }
            let now = ProcessInfo.processInfo.systemUptime
            guard now - lastCacheRead >= 0.5 else { throw ScopeError("Reuse the handle or wait 500 ms before refreshing") }
            lastCacheRead = now
            return try retain(.cached(card: card, kind: kind, raw: raw))
        default: throw ScopeError("Source unavailable")
        }
    }

    func call(_ name: String, _ args: JSONObject) throws -> JSONObject {
        guard let tool = catalog.first(where: { $0.name == name }) else { throw ScopeError("Unknown tool") }
        try tool.validate(args)
        if name == "scope_list" { return try list(args["offset"] as? Int ?? 0) }
        if name == "scope_open" {
            do { return try open(args) }
            catch let err as ScopeError { throw err }
            catch { throw ScopeError("无法读取数据，请检查来源、格式和文件完整性") }
        }
        guard let id = args["frameId"] as? String,
              let pos = handles.firstIndex(where: { $0.id == id }) else {
            throw ScopeError("Unknown or evicted frameId. Call scope_list or scope_open.")
        }
        let handle = handles.remove(at: pos)
        if name == "scope_close" { return ["frameId": id, "released": true] }
        handles.append(handle)
        let frame = handle.data.frame
        let first = args["first"] as? Int ?? 0
        let count = args["count"] as? Int ?? (frame.count - first)
        guard count > 0, first + count <= frame.count else { throw ScopeError("Frame range exceeds \(frame.count) samples") }
        let range = first..<(first + count)
        let names = args["channels"] as? [String] ?? frame.channels
        guard Set(names).isSubset(of: frame.channels) else { throw ScopeError("Unknown channel") }
        var result: JSONObject = ["frameId": id, "first": first, "count": count, "unit": frame.unit,
                                  "sourceFirst": frame.first + first, "clockKnown": frame.intervalS != nil]
        result["startS"] = frame.time(first)
        result["intervalS"] = frame.intervalS
        if name == "scope_samples" {
            return try samples(handle.data, args, names, range, base: result)
        }
        if name == "scope_measure" {
            var metrics = JSONObject()
            for channel in names {
                let m = try ScopeDSP.measure(frame.samples(channel, range), intervalS: frame.intervalS ?? 1)
                var values = try object(m)
                if frame.intervalS == nil {
                    for key in ["frequencyHz", "periodS", "positiveWidthS", "negativeWidthS", "area",
                                "riseTimeS", "fallTimeS", "jitterRmsS"] { values[key] = nil }
                }
                metrics[channel] = values
            }
            result["measurements"] = metrics
            result["channels"] = names
            return result
        }
        guard let channel = args["channel"] as? String else { throw ScopeError("Specify channel") }
        let x = try frame.samples(channel, range)
        result["channel"] = channel
        switch name {
        case "scope_histogram":
            result["histogram"] = try object(ScopeDSP.histogram(x, bins: args["bins"] as? Int ?? 64))
        case "scope_compare":
            let other = args["other"] as? String ?? ""
            let comp = try ScopeDSP.compare(x, frame.samples(other, range), intervalS: frame.intervalS ?? 1,
                                            maxLag: args["maxLag"] as? Int ?? 0)
            var data = try object(comp)
            if frame.intervalS == nil { data["lagS"] = nil }
            result["other"] = other
            result["comparison"] = data
        case "scope_math":
            guard let op = TraceMath(rawValue: args["op"] as? String ?? ""),
                  op.needsSecond == (args["other"] != nil),
                  (op == .lowPass || op == .highPass) == (args["cutoffHz"] != nil),
                  op == .movingAverage || args["width"] == nil else {
                throw ScopeError("Check other, cutoffHz and width for the selected operation")
            }
            let next = try frame.math(op, on: channel, with: args["other"] as? String, range: range,
                                      width: args["width"] as? Int ?? 5, cutoffHz: args["cutoffHz"] as? Double)
            result = try retain(next)
            result["parentFrameId"] = id
        case "scope_spectrum":
            let window = FFTWindow(rawValue: args["window"] as? String ?? "") ?? .hann
            let spectrum = try ScopeDSP.spectrum(x, intervalS: frame.clock(), window: window,
                                                 removeDC: args["removeDC"] as? Bool ?? true,
                                                 maxFFT: args["maxFFT"] as? Int ?? 65_536,
                                                 peakCount: args["peakCount"] as? Int ?? 8)
            result["window"] = window.rawValue
            result["removeDC"] = spectrum.removeDC
            result["sampleCount"] = spectrum.sampleCount
            result["fftSize"] = spectrum.fftSize
            result["binHz"] = spectrum.binHz
            result["totalBins"] = spectrum.amplitudes.count
            result["peaks"] = try spectrum.peaks.map(object)
            if let n = args["binCount"] as? Int {
                let start = args["firstBin"] as? Int ?? 0
                let end = min(start + n, spectrum.amplitudes.count)
                guard start < end else { throw ScopeError("firstBin is outside the spectrum") }
                result["firstBin"] = start
                result["amplitudes"] = Array(spectrum.amplitudes[start..<end])
                if end < spectrum.amplitudes.count { result["nextBin"] = end }
            } else if args["firstBin"] != nil { throw ScopeError("Specify binCount with firstBin") }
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
            result["matches"] = try hits.matches.map(object)
            if offset + hits.matches.count < hits.total { result["next"] = offset + hits.matches.count }
        default: throw ScopeError("Unknown tool")
        }
        return result
    }

    private func samples(_ record: IndexedFrame, _ args: JSONObject, _ names: [String],
                         _ range: Range<Int>, base: JSONObject) throws -> JSONObject {
        var result = base
        var data = JSONObject()
        result["channels"] = names
        if args["mode"] as? String == "raw" {
            guard args["bins"] == nil else { throw ScopeError("bins applies to envelope only") }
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
                guard let index = record.indices[channel] else { throw ScopeError("Unknown channel") }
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
