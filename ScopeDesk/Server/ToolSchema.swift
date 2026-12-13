import Foundation

typealias JSONObject = [String: Any]

/// One definition for discovery and validation. Foundation bridges 0/1 to
/// Bool and vice versa, so a plain conditional cast is insufficient here.
enum ToolField {
    case string([String] = [])
    case integer(Int, Int)
    case number
    case flag
    case channelList(Int)
    static var names: ToolField { .channelList(8) }
    case frameIDs
    case slotIndices
    case selection([String])
    static var metrics: ToolField { .selection(measures) }
    private static let measures = ["count", "minimum", "maximum", "peakToPeak", "mean", "rms", "acRMS",
                                   "midLevel", "risingEdges", "fallingEdges", "periodS", "frequencyHz",
                                   "positiveWidthS", "negativeWidthS", "dutyCycle", "riseTimeS", "fallTimeS",
                                   "jitterRmsS", "crestFactor", "area"]

    var schema: JSONObject {
        switch self {
        case .string(let options):
            if !options.isEmpty { return ["type": "string", "enum": options] }
            return ["type": "string", "minLength": 1, "maxLength": 255]
        case .integer(let lo, let hi):
            return ["type": "integer", "minimum": lo, "maximum": hi]
        case .number: return ["type": "number"]
        case .flag: return ["type": "boolean"]
        case .selection(let choices):
            return ["type": "array", "items": ["type": "string", "enum": choices],
                    "minItems": 1, "maxItems": choices.count, "uniqueItems": true]
        case .frameIDs:
            return ["type": "array", "items": ["type": "string", "minLength": 1, "maxLength": 32],
                    "minItems": 2, "maxItems": 8, "uniqueItems": true]
        case .slotIndices:
            return ["type": "array", "items": ToolField.integer(0, 31).schema,
                    "minItems": 1, "maxItems": 8, "uniqueItems": true]
        case .channelList(let cap):
            return ["type": "array", "items": ["type": "string", "minLength": 1, "maxLength": 32],
                    "minItems": 1, "maxItems": cap, "uniqueItems": true]
        }
    }

    func accepts(_ value: Any) -> Bool {
        let n = value as? NSNumber
        let boolean = n.map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        switch self {
        case .string(let options):
            guard let s = value as? String, !s.isEmpty, s.count <= 255 else { return false }
            return options.isEmpty || options.contains(s)
        case .integer(let lo, let hi):
            guard !boolean, let i = value as? Int else { return false }
            return (lo...hi).contains(i)
        case .number: return !boolean && n?.doubleValue.isFinite == true
        case .flag: return boolean
        case .selection(let choices):
            guard let names = value as? [String], !names.isEmpty else { return false }
            return names.count == Set(names).count && Set(names).isSubset(of: choices)
        case .frameIDs:
            guard let ids = value as? [String], (2...8).contains(ids.count) else { return false }
            return ids.count == Set(ids).count && ids.allSatisfy { (1...32).contains($0.count) }
        case .slotIndices:
            guard let indices = value as? [Any], (1...8).contains(indices.count),
                  indices.allSatisfy(ToolField.integer(0, 31).accepts), let ids = value as? [Int] else { return false }
            return ids.count == Set(ids).count
        case .channelList(let cap):
            guard let names = value as? [String] else { return false }
            return (1...cap).contains(names.count) && Set(names).count == names.count &&
                names.allSatisfy { (1...32).contains($0.count) }
        }
    }
}

struct ScopeTool {
    let name: String
    let description: String
    let fields: [String: ToolField]
    let required: [String]

    init(_ name: String, _ description: String, _ fields: [String: ToolField], _ required: [String] = []) {
        self.name = name
        self.description = name == "scope_list" ? description : ScopeStrings.text("tool." + name, fallback: description)
        self.fields = fields
        self.required = required
    }

    var descriptor: JSONObject {
        let schema: JSONObject = ["type": "object", "properties": fields.mapValues(\.schema),
                                  "additionalProperties": false, "required": required]
        return ["name": name, "description": description, "inputSchema": schema,
                "annotations": ["readOnlyHint": true, "openWorldHint": false]]
    }

    func validate(_ args: JSONObject) throws {
        for name in required where args[name] == nil { throw ScopeError(L("Missing argument: {0}", name)) }
        for (key, value) in args {
            guard let field = fields[key], field.accepts(value) else {
                throw ScopeError(L("Invalid argument: {0}. Check tools/list.", String(key.prefix(64))))
            }
        }
    }

    static func catalog(sources: [String]) -> [ScopeTool] {
        let frame: ToolField = .string()
        var list: [String: ToolField] = ["offset": .integer(0, 10_000)]
        var listDescription = ScopeStrings.text("tool.scope_list", fallback:
            "List enabled sources, files (100 per page) and immutable frames in this session.")
        let points: ToolField = .integer(1, Waveform.maxSamples)
        let offset: ToolField = .integer(0, Waveform.maxSamples)
        let bounds: [String: ToolField] = ["frameId": frame, "first": offset, "count": points]
        func window(_ more: [String: ToolField]) -> [String: ToolField] { bounds.merging(more) { _, b in b } }
        var open: [String: ToolField] = ["source": .string(sources), "first": .integer(0, 1 << 52),
            "count": points, "rateHz": .number, "frequencyHz": .number, "amplitudeV": .number,
            "shape": .string(ScopeSimulation.Shape.allCases.map(\.rawValue)), "noiseV": .number, "seed": .integer(0, 1 << 52),
            "offsetV": .number, "phaseDeg": .number, "duty": .number, "endHz": .number, "sweepS": .number]
        open["protocol"] = protocols
        open["rf"] = .string(RFDemo.allCases.map(\.rawValue))
        open["tone"] = .flag
        if sources.contains("file") {
            open["file"] = .string()
            open["record"] = .integer(1, 100_000)
        }
        if sources.contains("cache") {
            list["includeStatus"] = .flag
            listDescription += " " + L("Set includeStatus=true for read-only card cache availability hints. Opening verifies the data.")
            open["card"] = .string(["A", "B"])
            open["kind"] = .string(ScopeCacheKind.allCases.map(\.rawValue))
        }
        if sources.contains("file") || sources.contains("cache") { open["raw"] = .flag }
        if sources.contains(where: { $0 != "demo" }) { open["lanes"] = .flag }
        if sources.contains("shared") { open["ifChanged"] = .string() }
        return [
            ScopeTool("scope_list", listDescription, list),
            ScopeTool("scope_open", """
                Load once and reuse frameId. demo: four synthetic channels, optional A0 parameters. \
                For shape=pwm, frequencyHz is the carrier and duty is its center fraction. \
                For shape=nrz, frequencyHz is the PRBS7 bit rate (default rateHz/40). \
                shape=audio defaults to 48 kHz, 32768 points, 1 kHz, 1% H2, 0.5% H3 and 100 µV peak noise. \
                Alternatively set protocol on demo for a logic example and suggested decode arguments. \
                Use protocol=i2s with tone=true for a 1024-frame 48 kHz example instead of the short framing test. \
                Or set rf on demo for RF/IQ signals with optional first, count, noiseV and seed. \
                Follow analysis for the suggested tool call. rf=qamIF uses scope_ddc then scope_vsa. \
                file: basename, record (1-based), optional raw. WAV uses PCM0...PCM7 in FS, no raw. \
                Open SigMF pairs by .sigmf-meta name, first/count are sampling instants. \
                shared: pass last revision as ifChanged to skip unchanged data. \
                cache: card and kind, read only. For file/demo/shared first is a zero-based offset. \
                Optional lanes=true splits complete untimed FIFO/DMA word groups into L0..L3 by stride 4. \
                An intact workbench snapshot may include analysis with a suggested tool name and arguments for this frame. \
                All downstream ranges are local to the returned frame. No clock means sample indices only.
                """, open, ["source"]),
            ScopeTool("scope_measure", "Time-domain statistics, pulse widths, jitter and edges. Select fields for small replies. Omit first/count for full frame.",
                      window(["channels": .names, "fields": .metrics]), ["frameId"]),
            ScopeTool("scope_samples", """
                Default envelope preserves extrema with their indices in up to 128 bins. \
                mode=peaks uses fixed width sample groups (default 16 or capture setting, up to 256 groups per page). \
                mode=raw for exact samples (4096 scalar values per page, use next). first is frame-local.
                """, window(["mode": .string(["raw", "envelope", "peaks"]), "channels": .names,
                             "width": .integer(2, Waveform.maxSamples), "bins": .integer(1, 1024)]),
                      ["frameId"]),
            ScopeTool("scope_average", """
                Pointwise mean of 2-8 distinct frames with matching lengths, channels, units and sample rates. \
                Aligns by local index and uses the first input axis. Returns a reusable frameId.
                """, ["frameIds": .frameIDs], ["frameIds"]),
            ScopeTool("scope_spectrum", """
                One-sided FFT. Returns peaks by default. Request binCount for amplitudes starting at firstBin. \
                Specify lowHz and highHz for RMS and strongest bin within a closed frequency band. \
                Default Hann, DC removed, first 65536 points at most. Requires a known clock.
                """, window(["channel": .string(), "window": .string(FFTWindow.allCases.map(\.rawValue)),
                             "removeDC": .flag, "maxFFT": .integer(8, 1_048_576), "peakCount": .integer(0, 64),
                             "lowHz": .number, "highHz": .number,
                             "firstBin": .integer(0, 524_288), "binCount": .integer(1, 4096)]), ["frameId", "channel"]),
            ScopeTool("scope_histogram", "Amplitude distribution, inclusive upper limit. Default 64 uniform bins.",
                      window(["channel": .string(), "bins": .integer(2, 1024)]), ["frameId", "channel"]),
            ScopeTool("scope_xy", """
                Lissajous statistics for simultaneous samples. Positive phaseDegrees means other leads channel, \
                only for a reliable same-frequency sine fit. Set side (2–64) to return a row-major density grid \
                with increasing X across each row and lowest Y first. Omit side for a compact 32×32 summary.
                """, window(["channel": .string(), "other": .string(), "side": .integer(2, 64)]),
                      ["frameId", "channel", "other"]),
            ScopeTool("scope_compare", """
                RMS difference and Pearson correlation. Set maxLag for delay. Positive lag means other trails channel. \
                otherFrameId defaults to frameId, otherFirst to first. Align by index with equal units and sample intervals.
                """, window(["channel": .string(), "other": .string(), "maxLag": .integer(0, 32_768),
                             "otherFrameId": frame, "otherFirst": offset]),
                      ["frameId", "channel", "other"]),
            ScopeTool("scope_math", """
                Create a reusable frame (channel M) from selected samples. Arithmetic uses other. \
                Optional otherFrameId and otherFirst select equal-unit, equal-rate samples by index as in scope_compare. \
                Filters require cutoffHz, movingAverage uses width. No implicit clock or alignment.
                """, window(["channel": .string(), "other": .string(), "op": .string(TraceMath.allCases.map(\.rawValue)),
                             "otherFrameId": frame, "otherFirst": offset,
                             "width": points, "cutoffHz": .number]), ["frameId", "channel", "op"]),
            ScopeTool("scope_events", """
                Find non-overlapping trigger records. level and hysteresis use input units. \
                length (default 1), widths, pretrigger, delay and holdoff are sample counts. \
                Returned first/count can be passed to scope_samples. offset pages matches.
                """, window(["channel": .string(), "mode": .string(TriggerSearch.Mode.allCases.map(\.rawValue)),
                             "level": .number, "hysteresis": .number, "holdoff": offset, "minimumWidth": points,
                             "maximumWidth": points, "length": points, "pretrigger": offset, "delay": offset,
                             "offset": offset, "limit": .integer(1, 256)]), ["frameId", "channel", "level"]),
            ScopeTool("scope_close", "Release a frame handle from this session's cache.", ["frameId": frame], ["frameId"])
        ] + logicTools(bounds) + signalTools(bounds) + meterTools(bounds) + audioTools(bounds) + rfTools(bounds)
    }
}
