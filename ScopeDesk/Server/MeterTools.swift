import Foundation

extension ScopeTool {
    static func meterTools(_ bounds: [String: ToolField]) -> [ScopeTool] {
        let common: [String: ToolField] = bounds.merging([
            "channel": .string(), "gateSamples": .integer(1, Waveform.maxSamples), "gateS": .number,
            "offset": .integer(0, Waveform.maxSamples), "limit": .integer(0, 128), "bins": .integer(1, 256)
        ]) { _, new in new }
        let dmm = common.merging([
            "mode": .string(DMMMode.allCases.map(\.rawValue)), "shuntOhms": .number, "testCurrentA": .number,
            "leadOhms": .number, "continuityOhms": .number, "loadOhms": .number, "relative": .number,
            "fullScale": .number, "lowerLimit": .number, "upperLimit": .number,
            "fields": .selection(["value", "absolute", "dc", "acRMS", "rms", "peakToPeak",
                                  "minimum", "maximum", "crestFactor", "continuous"])
        ]) { _, new in new }
        let counter = common.merging([
            "mode": .string(CounterMode.allCases.map(\.rawValue)),
            "method": .string(CounterMethod.allCases.map(\.rawValue)),
            "gateSamples": .integer(1, Waveform.maxSamples - 1),
            "falling": .flag, "threshold": .number, "hysteresis": .number, "minimumPulseSamples": .number,
            "nominalHz": .number, "tolerancePPM": .number, "pulsesPerRevolution": .integer(1, 1_000_000),
            "other": .string(), "otherThreshold": .number, "otherHysteresis": .number, "otherFalling": .flag,
            "fields": .selection(["value", "edges", "cycles", "firstEdge", "lastEdge", "frequencyHz", "reciprocalHz",
                                  "directHz", "periodSamples", "periodS", "jitterSamples", "jitterS", "highSamples",
                                  "lowSamples", "highS", "lowS", "dutyPercent", "otherEdges", "otherFrequencyHz",
                                  "ratio", "stopEdge", "intervalSamples", "intervalS", "rpm", "deviationPPM"])
        ]) { _, new in new }
        let required = ["frameId", "channel"]
        return [
            ScopeTool("scope_dmm", """
                Digital multimeter for captured samples. dc (default), ac (DC removed), rms (AC+DC), peakToPeak. \
                V input required for current modes with shuntOhms, resistance/continuity/diode with testCurrentA, \
                dBV or dBm (requires loadOhms). No excitation is applied. relative subtracts a reference; \
                fullScale is display-only. gateSamples or gateS splits the selection into complete windows. \
                Returns dmm.latest and statistics. Use fields for reading properties, bins for trend, \
                limit (default 0) and offset for readings. Pass next as offset.
                """, dmm, required),
            ScopeTool("scope_counter", """
                Frequency counter. Reciprocal (default) uses complete cycles; direct counts edges per gate. \
                Set falling, threshold, ±hysteresis, minimumPulseSamples, nominalHz for ppm, pulsesPerRevolution for rpm. \
                ratio or interval needs other on the same frame. gateSamples counts intervals; adjacent gates share \
                a boundary sample. gateS requires known time. No clock yields cycles/sample or sample intervals. \
                Returns counter.latest, totalEdges and statistics. Use fields for reading properties, bins for trend, \
                limit (default 0) and offset for readings. Pass next as offset. Each first/count works with scope_samples.
                """, counter, required)
        ]
    }
}

struct MeterTools {
    private var voltmeter: SignalTools.Block<DMMSettings>?
    private var timer: SignalTools.Block<CounterSettings>?

    static func hint<T: Encodable>(_ settings: T, gate: MeterGate, count: Int, intervalS: Double?,
                                   counter: Bool) throws -> JSONObject {
        _ = try gate.plan(0..<count, intervalS: intervalS, counter: counter)
        var args = try encodedObject(settings)
        args["gate"] = nil
        args["gateSamples"] = gate.samples
        args["gateS"] = gate.seconds
        return args
    }

    private static func gate(_ args: JSONObject) -> MeterGate {
        MeterGate(samples: args["gateSamples"] as? Int, seconds: args["gateS"] as? Double)
    }

    mutating func dmm(_ args: JSONObject, _ x: ArraySlice<Double>, channel: String, frame: ScopeFrame) throws -> JSONObject {
        let settings = DMMSettings(mode: DMMMode(rawValue: args["mode"] as? String ?? "") ?? .dc,
                                   gate: Self.gate(args), shuntOhms: args["shuntOhms"] as? Double,
                                   testCurrentA: args["testCurrentA"] as? Double, leadOhms: args["leadOhms"] as? Double,
                                   continuityOhms: args["continuityOhms"] as? Double, loadOhms: args["loadOhms"] as? Double,
                                   relative: args["relative"] as? Double, fullScale: args["fullScale"] as? Double,
                                   lowerLimit: args["lowerLimit"] as? Double, upperLimit: args["upperLimit"] as? Double)
        return try Self.read(args, x, channel, settings, &voltmeter) { offset, bins in
            let result = try DMMReport(x, unit: frame.unit, intervalS: frame.intervalS, settings: settings,
                                       offset: offset, limit: 256, bins: bins)
            return (try meterSummary(result), result.series.readings.count, result.series.plan.total)
        }
    }

    mutating func counter(_ args: JSONObject, _ x: ArraySlice<Double>, channel: String, frame: ScopeFrame) throws -> JSONObject {
        let settings = CounterSettings(mode: CounterMode(rawValue: args["mode"] as? String ?? "") ?? .frequency,
                        method: CounterMethod(rawValue: args["method"] as? String ?? "") ?? .reciprocal,
                        gate: Self.gate(args), falling: args["falling"] as? Bool ?? false,
                        threshold: args["threshold"] as? Double, hysteresis: args["hysteresis"] as? Double,
                        minimumPulseSamples: args["minimumPulseSamples"] as? Double ?? 0,
                        nominalHz: args["nominalHz"] as? Double, tolerancePPM: args["tolerancePPM"] as? Double,
                        pulsesPerRevolution: args["pulsesPerRevolution"] as? Int, other: args["other"] as? String,
                        otherFalling: args["otherFalling"] as? Bool ?? false, otherThreshold: args["otherThreshold"] as? Double,
                        otherHysteresis: args["otherHysteresis"] as? Double)
        guard settings.other != channel else { throw ScopeError(L("Choose a different second channel for the counter.")) }
        return try Self.read(args, x, channel, settings, &timer) { offset, bins in
            let other = try settings.other.map { try frame.samples($0, x.indices) }
            let result = try CounterReport(x, other: other, intervalS: frame.intervalS, settings: settings,
                                           offset: offset, limit: 256, bins: bins)
            return (try meterSummary(result), result.series.readings.count, result.series.plan.total)
        }
    }

    private static func read<T: Equatable>(_ args: JSONObject, _ x: ArraySlice<Double>, _ channel: String,
                                            _ settings: T, _ cache: inout SignalTools.Block<T>?,
                                            compute: (Int, Int) throws -> (JSONObject, Int, Int)) throws -> JSONObject {
        let bins = args["bins"] as? Int ?? 0, offset = args["offset"] as? Int ?? 0, limit = args["limit"] as? Int ?? 0
        let key = SignalTools.Key(channel: channel, range: x.indices, settings: settings, resolution: bins)
        if cache?.contains(key, offset, limit) != true {
            let (report, loaded, total) = try compute(offset, bins)
            cache = .init(key: key, report: report, offset: offset, loaded: loaded, total: total)
        }
        guard let block = cache else { throw ScopeError(L("Meter reading unavailable.")) }
        var result = block.page(block.report, rows: "readings", first: offset, limit: limit)
        if let fields = args["fields"] as? [String] {
            let keep = Set(fields + ["index", "first", "count", "value", "status"])
            func projection(_ row: JSONObject) -> JSONObject { row.filter { keep.contains($0.key) } }
            result["latest"] = (result["latest"] as? JSONObject).map(projection)
            result["readings"] = (result["readings"] as? [JSONObject] ?? []).map(projection)
        }
        return result
    }
}
