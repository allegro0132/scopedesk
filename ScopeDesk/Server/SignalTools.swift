import Foundation

extension ScopeTool {
    static func signalTools(_ bounds: [String: ToolField]) -> [ScopeTool] {
        let common: [String: ToolField] = bounds.merging([
            "channel": .string(), "offset": .integer(0, Waveform.maxSamples), "limit": .integer(0, 128)
        ]) { _, b in b }
        let pwm = common.merging([
            "threshold": .number, "hysteresis": .number, "activeLow": .flag, "nominalHz": .number,
            "tolerancePercent": .number, "minDutyPercent": .number, "maxDutyPercent": .number,
            "minHighSamples": .number, "minLowSamples": .number, "issuesOnly": .flag, "bins": .integer(1, 256),
            "fields": .selection(["settings", "levels", "threshold", "hysteresis", "periodSamples", "highSamples",
                                  "lowSamples", "dutyPercent", "periodS", "highS", "lowS", "frequencyHz",
                                  "maxCycleToCycleSamples", "maxCycleToCycleS"])
        ]) { _, b in b }
        let integrity = common.merging([
            "low": .number, "high": .number, "bitRateHz": .number, "uiSamples": .number,
            "maskWidthUI": .number, "maskHeight": .number, "side": .integer(8, 64),
            "fields": .selection(["settings", "levels", "swing", "overshootPercent", "undershootPercent",
                                  "nearLow", "nearHigh", "rising", "falling", "eye"])
        ]) { _, b in b }
        let required = ["frameId", "channel"]
        return [
            ScopeTool("scope_pwm", """
                Measure complete cycles in one channel. Returns pwm summary by default. Optional fields reduce statistics. \
                Duty limits and tolerancePercent (default 5 with nominalHz) are percent. Min high/low widths use sample units. \
                Threshold and ±hysteresis use signal units. Set bins for a duty trend. Set limit for cycle details, \
                optionally issuesOnly. Pass pwm.next as offset. Cycle first/count work directly with scope_samples.
                """, pwm, required),
            ScopeTool("scope_integrity", """
                Measure rails, overshoot, noise and 10–90 percent transitions. integrity.eye uses a fitted NRZ clock \
                or one of bitRateHz and uiSamples. Supply low and high together to override reference levels. \
                Rectangular mask width in UI and height in swing fractions default to 0.4 each. \
                Use fields to select metrics. Request side for a 2*side by side eye density, bottom row first. \
                Set limit for mask violations, pass eye.next as offset. first/count work with scope_samples. \
                Inspect warnings for unknown clocks or unavailable eye metrics. No compliance verdict.
                """, integrity, required)
        ]
    }
}

/// One compact block per analysis per immutable frame. A repeated summary,
/// field projection or small adjacent page need not scan the samples again.
/// Never retain the crossing list or the full GUI density image.
struct SignalTools {
    private struct Key<Settings: Equatable>: Equatable {
        let channel: String
        let range: Range<Int>
        let settings: Settings
        let resolution: Int
    }

    private struct Block<Settings: Equatable> {
        let key: Key<Settings>
        let report: JSONObject
        let offset: Int
        let loaded: Int
        let total: Int

        func contains(_ query: Key<Settings>, _ first: Int, _ limit: Int) -> Bool {
            guard key == query else { return false }
            return limit == 0 || first >= total || (first >= offset && min(total, first + limit) <= offset + loaded)
        }

        func page(_ source: JSONObject, rows: String, first: Int, limit: Int) -> JSONObject {
            var result = source
            let array = source[rows] as? [Any] ?? []
            let selected = limit == 0 || first >= total ? [] : Array(array.dropFirst(first - offset).prefix(limit))
            result[rows] = selected
            result["offset"] = first
            result["next"] = limit > 0 && first + selected.count < total ? first + selected.count : nil
            return result
        }
    }

    private var pulse: Block<PWMSettings>?
    private var signal: Block<IntegritySettings>?

    mutating func pwm(_ args: JSONObject, _ samples: ArraySlice<Double>, channel: String,
                      intervalS: Double?) throws -> JSONObject {
        let settings = PWMSettings(activeLow: args["activeLow"] as? Bool ?? false,
                                   threshold: args["threshold"] as? Double, hysteresis: args["hysteresis"] as? Double,
                                   minDutyPercent: args["minDutyPercent"] as? Double ?? 0,
                                   maxDutyPercent: args["maxDutyPercent"] as? Double ?? 100,
                                   minHighSamples: args["minHighSamples"] as? Double ?? 0,
                                   minLowSamples: args["minLowSamples"] as? Double ?? 0,
                                   nominalHz: args["nominalHz"] as? Double,
                                   tolerancePercent: args["tolerancePercent"] as? Double ?? 5,
                                   issuesOnly: args["issuesOnly"] as? Bool ?? false)
        if settings.nominalHz == nil && args["tolerancePercent"] != nil {
            throw ScopeError("Specify nominalHz with tolerancePercent")
        }
        let bins = args["bins"] as? Int ?? 0
        let offset = args["offset"] as? Int ?? 0, limit = args["limit"] as? Int ?? 0
        let key = Key(channel: channel, range: samples.indices, settings: settings, resolution: bins)
        if pulse?.contains(key, offset, limit) != true {
            let block = try PWMReport(samples, intervalS: intervalS, settings: settings,
                                      offset: offset, limit: 256, bins: bins)
            pulse = Block(key: key, report: try encodedObject(block), offset: offset,
                          loaded: block.cycles.count, total: block.matches)
        }
        guard let pulse else { throw ScopeError("PWM summary unavailable") }
        let result = pulse.page(pulse.report, rows: "cycles", first: offset, limit: limit)
        guard let fields = args["fields"] as? [String] else { return result }
        let keep = Set(fields + ["total", "matches", "issueCount", "firstIssue", "warnings",
                                 "offset", "next", "cycles", "trend"])
        return result.filter { keep.contains($0.key) }
    }

    mutating func integrity(_ args: JSONObject, _ samples: ArraySlice<Double>, channel: String,
                            intervalS: Double?) throws -> JSONObject {
        let settings = IntegritySettings(low: args["low"] as? Double, high: args["high"] as? Double,
                                         bitRateHz: args["bitRateHz"] as? Double, uiSamples: args["uiSamples"] as? Double,
                                         maskWidthUI: args["maskWidthUI"] as? Double ?? 0.40,
                                         maskHeight: args["maskHeight"] as? Double ?? 0.40)
        let side = args["side"] as? Int ?? 0
        let offset = args["offset"] as? Int ?? 0, limit = args["limit"] as? Int ?? 0
        let fields = args["fields"] as? [String]
        if let fields, !fields.contains("eye"), limit > 0 || offset > 0 || side != 0 {
            throw ScopeError("Include eye in fields when requesting a density or mask events")
        }
        let key = Key(channel: channel, range: samples.indices, settings: settings, resolution: side)
        if signal?.contains(key, offset, limit) != true {
            let block = try SignalIntegrity(samples, intervalS: intervalS, settings: settings,
                                            offset: offset, limit: 128, side: side)
            var value = try encodedObject(block.report)
            if let grid = block.grid { value["eyeDensity"] = try encodedObject(grid) }
            signal = Block(key: key, report: value, offset: offset, loaded: block.report.eye?.violations.count ?? 0,
                           total: block.report.eye?.maskEvents ?? 0)
        }
        guard let signal else { throw ScopeError("Integrity summary unavailable") }
        var result = signal.report
        if let eye = result["eye"] as? JSONObject {
            result["eye"] = signal.page(eye, rows: "violations", first: offset, limit: limit)
        }
        guard let fields else { return result }
        let keep = Set(fields + ["warnings", "crossings", "incompleteEdges", "eyeDensity"])
        return result.filter { keep.contains($0.key) }
    }
}
