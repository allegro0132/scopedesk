import Foundation

private let traceNames = ["meanPower", "maxPower", "minPower", "psd", "maxPSD", "minPSD"]
private let iqColumns = ["sample", "i", "q", "magnitude", "phaseDeg", "cyclesPerSample", "frequencyHz"]
private let symbolColumns = ["index", "sample", "i", "q", "idealI", "idealQ", "decision", "evmPercent",
                             "magnitudeErrorPercent", "phaseErrorDeg"]
private let locationColumns = ["timeS", "sourceSample", "parentSample"]

extension ScopeTool {
    static func rfTools(_ bounds: [String: ToolField]) -> [ScopeTool] {
        let input = bounds.merging(["channel": ToolField.string(), "quadrature": .string()]) { _, b in b }
        let required = ["frameId", "channel"]
        let pair = required + ["quadrature"]
        // The shortest FFT uses 16 samples, with a two-sample hop at 87.5% overlap.
        let lastSegment = (Waveform.maxSamples - 16) / 2
        let rf = input.merging([
            "fftSize": .integer(16, 262_144), "window": .string(FFTWindow.allCases.map(\.rawValue)),
            "rbwHz": .number, "overlap": .number, "removeDC": .flag, "impedanceOhms": .number,
            "peakCount": .integer(0, 64), "lowHz": .number, "highHz": .number, "occupiedPercent": .number,
            "channelCenterHz": .number, "channelWidthHz": .number, "channelSpacingHz": .number, "fullScale": .number,
            "waterfallRows": .integer(0, 512), "waterfallColumns": .integer(1, 2048),
            "holdFrameIds": .channelList(7),
            "firstBin": .integer(0, 262_143), "binCount": .integer(1, 4096), "traces": .selection(traceNames),
            "firstRow": .integer(0, 511), "rowCount": .integer(1, 512),
            "firstColumn": .integer(0, 2047), "columnCount": .integer(1, 2048),
            "firstSegment": .integer(0, lastSegment), "segmentCount": .integer(1, 4096),
            "fields": .selection(["settings", "unit", "isComplex", "sampleCount", "samplesUsed", "fftSize",
                                  "segmentCount", "hopSamples", "binCount", "intervalS", "sampleRateHz",
                                  "binHz", "rbwHz", "enbwBins", "overlap", "minHz", "maxHz", "totalPower",
                                  "band", "peak", "peaks", "occupied", "channel", "waterfall", "trend",
                                  "clippedSamples", "warnings"])
        ]) { _, b in b }
        let iq = input.merging([
            "removeDC": .flag, "conjugate": .flag, "phaseFloorDB": .number,
            "offset": .integer(0, Waveform.maxSamples), "limit": .integer(0, 512),
            "columns": .selection(iqColumns + locationColumns),
            "fields": .selection(["settings", "unit", "firstSample", "samplesUsed", "sampleRateHz", "iDC", "qDC",
                                  "iACRMS", "qACRMS", "correlation", "qOverIDB", "quadratureErrorDeg",
                                  "imageRejectionDB", "envelopeRMS", "envelopePeak", "peakSample", "paprDB",
                                  "phaseFloor", "validPhaseCount", "validFrequencyCount", "meanCyclesPerSample",
                                  "meanFrequencyHz", "minimumFrequencyHz", "maximumFrequencyHz",
                                  "frequencyStdHz", "ccdf", "warnings"])
        ]) { _, b in b }
        let vsa = input.merging([
            "modulation": .string(VSAModulation.allCases.map(\.rawValue)), "symbolRateHz": .number,
            "timingOffsetSamples": .number, "frequencyOffsetHz": .number, "phaseOffsetDeg": .number, "gain": .number,
            "rrcRollOff": .number, "rrcSpan": .integer(4, 32), "maxSymbols": .integer(16, 262_144),
            "offset": .integer(0, 262_144), "limit": .integer(0, 256),
            "columns": .selection(symbolColumns + locationColumns),
            "fields": .selection(["settings", "sampleRateHz", "samplesPerSymbol", "firstSample", "samplesUsed",
                                  "matchedFilterTaps", "warnings", "reliable", "symbolCount", "uniqueDecisions",
                                  "timingOffsetSamples", "frequencyOffsetHz", "phaseOffsetDeg", "gain", "referenceRMS",
                                  "evmRMSPercent", "evmPeakPercent", "merDB", "magnitudeErrorRMSPercent",
                                  "magnitudeErrorPeakPercent", "phaseErrorRMSDeg", "phaseErrorPeakDeg",
                                  "peakEVM", "peakMagnitudeError", "peakPhaseError"])
        ]) { _, b in b }
        let ddc = input.merging([
            "centerHz": .number, "bandwidthHz": .number, "decimation": .integer(1, 65_536), "phaseDegrees": .number,
            "fields": .selection(["settings", "inputRateHz", "outputRateHz", "centerHz", "bandwidthHz", "stopbandHz",
                                  "filterTaps", "delaySamples", "inputFirst", "inputStride", "sourceFirst",
                                  "sourceStride", "sourceDelaySamples", "trimLeft", "trimRight"])
        ]) { _, b in b }
        return [
            ScopeTool("scope_rf", """
                Timed Welch spectrum. Real single-sided or signed two-sided channel+j*quadrature. \
                fftSize is a power of 2 (default 4096), rbwHz overrides it using ENBW. Default Hann, overlap 0.5 \
                (0...0.875), DC retained. rf contains mean-square powers, peak, band, 99% occupied width and \
                optional adjacent/main dBc via channelCenterHz+channelWidthHz. impedanceOhms enables dBm for V. \
                Complex power is mean(|I+jQ|²)/2. Select fields to reduce summaries. Request binCount and traces \
                (default meanPower) for arrays, nextBin continues. Request rowCount for a row-major maximum-power \
                waterfall with frame-local sampleRanges. firstColumn/columnCount tile it. lowHz/highHz select \
                a baseband measurement band. Traces and waterfall span the full axis. rf.trend summarizes \
                zero-span band power per complete FFT segment. Request segmentCount for trend.power, \
                firstSegment defaults to 0 and trend.nextSegment continues. trend.firstSample is frame-local, \
                firstTimeS is the segment midpoint relative to the selection. Each page allows 4096 values. \
                Optional holdFrameIds adds 1-7 other distinct open frames on the same RF grid. Each uses the \
                same channels and first/count (omitted count uses its remaining samples). hold summarizes all \
                frames including the primary. hold.traces follows the same bin page, weighting mean and PSD \
                by complete Welch segments. Other results describe the primary only.
                """, rf, required),
            ScopeTool("scope_iq", """
                I=channel and Q=quadrature. iq reports DC, AC imbalance estimates, envelope, PAPR, CCDF and \
                phase increments. Optional removeDC and conjugate affect the displayed complex trace. \
                phaseFloorDB is relative to peak (-300...0, default -60). Unknown clock omits Hz. \
                Select fields for a summary. Request limit for points in order columns, offset=next continues. \
                sample is frame-local. Undefined cells are null. Use columns for selected values only.
                """, iq, pair),
            ScopeTool("scope_vsa", """
                Decision-directed digital modulation analysis on timed channel+j*quadrature. Specify modulation \
                (default qpsk), symbolRateHz (default 100000, 2...4096 samples/symbol). \
                Optional rrcRollOff enables matched filtering, rrcSpan is an even symbol count. Omit offset/gain \
                settings for automatic fits. Check vsa.reliable and warnings before using EVM or MER. \
                Use fields for a smaller report. peakEVM.index locates the worst EVM. Request limit for symbols \
                in order columns, offset=next continues. sample is a fractional frame-local index.
                """, vsa, pair),
            ScopeTool("scope_ddc", """
                Digital downconversion from one timed real IF channel or channel+j*quadrature. centerHz is a \
                signed LO relative to the input center (nonzero for real IF). bandwidthHz is the full passband. \
                Leave transition space below the output Nyquist limit. phaseDegrees is the LO phase at time zero. \
                Retains only valid FIR centers. Returns a new reusable I,Q frameId, parent window, cumulative \
                centerHz, sourceMap and a suggested analysis. fields selects measurements under ddc.
                """, ddc, required)
        ]
    }
}

extension RFOrigin {
    var object: JSONObject {
        var result: JSONObject = ["sourceFirst": sourceFirst, "sourceStride": sourceStride,
                                  "sourceDelaySamples": sourceDelaySamples]
        result["parentFrameId"] = parentFrameId
        result["inputFirst"] = inputFirst
        result["inputStride"] = inputStride
        return result
    }

    func location(_ key: String, sample: Double, frame: ScopeFrame) -> Any {
        switch key {
        case "sourceSample": return sourceSample(sample)
        case "parentSample":
            if let first = inputFirst, let stride = inputStride { return Double(first) + sample * Double(stride) }
        case "timeS":
            if let t = frame.startS, let dt = frame.intervalS { return t + sample * dt }
        default: break
        }
        return NSNull()
    }
}

/// One paged analysis per immutable frame. Presentation options (field
/// selection, row, bin and segment offsets) never affect the numeric cache key.
struct RFTools {
    private enum Analysis: Equatable {
        case spectrum(RFSettings), iq(IQSettings), vsa(VSASettings)
    }

    private struct Key: Equatable {
        let channel: String
        let quadrature: String?
        let range: Range<Int>
        let analysis: Analysis
    }

    private enum Payload {
        case spectrum(RFReport), iq(IQReport), vsa(VSAReport)
    }

    private var cache: (key: Key, payload: Payload, summary: JSONObject)?

    var byteCost: Int {
        switch cache?.payload {
        case .spectrum(let r):
            let bins = r.meanPower.capacity + r.minPower.capacity + r.maxPower.capacity
            return (bins + r.waterfall.power.capacity + r.trend.power.capacity) * MemoryLayout<Double>.stride
        case .vsa(let r): return r.symbols.capacity * MemoryLayout<VSASymbol>.stride
        case .iq, nil: return 0 // IQReport holds slices of the already-retained frame.
        }
    }

    mutating func release() { cache = nil }

    var currentSpectrum: RFReport? {
        if case let .spectrum(report) = cache?.payload { return report }
        return nil
    }

    private mutating func loadSpectrum(_ settings: RFSettings, key: Key, frame: ScopeFrame,
                                       x: ArraySlice<Double>, y: ArraySlice<Double>?) throws -> RFReport {
        cache = nil
        let report = try RFReport(x, quadrature: y, unit: frame.unit, intervalS: frame.clock(), settings: settings)
        cache = (key, .spectrum(report), try encodedObject(report))
        return report
    }

    /// Power holds use no auxiliary waterfall. Reuse any already-computed
    /// grid for these samples, but never advertise a missing grid as cached.
    mutating func holdSpectrum(_ settings: RFSettings, frame: ScopeFrame, range: Range<Int>,
                               channel: String, quadrature: String?) throws -> RFReport {
        var options = settings
        func key(_ config: RFSettings) -> Key {
            Key(channel: channel, quadrature: quadrature, range: range, analysis: .spectrum(config))
        }
        if let report = currentSpectrum {
            options.waterfallRows = report.settings.waterfallRows
            options.waterfallColumns = report.settings.waterfallColumns
            if cache?.key == key(options) { return report }
        }
        options.waterfallRows = 0
        options.waterfallColumns = settings.waterfallColumns
        let x = try frame.samples(channel, range)
        let y = try quadrature.map { try frame.samples($0, range) }
        return try loadSpectrum(options, key: key(options), frame: frame, x: x, y: y)
    }

    /// The public input schema has already rejected unknown fields and
    /// type mismatches. Decode onto the same defaults used by the workbench.
    private static func settings<T: Codable>(_ defaults: T, _ args: JSONObject) throws -> T {
        let values = try encodedObject(defaults).merging(args) { _, override in override }
        do { return try JSONDecoder().decode(T.self, from: JSONSerialization.data(withJSONObject: values)) }
        catch { throw ScopeError(L("Cannot convert analysis settings. Check ranges and data types.")) }
    }

    private static func selected(_ summary: JSONObject, _ args: JSONObject) -> JSONObject {
        guard let names = args["fields"] as? [String] else { return summary }
        let keep = Set(names + ["reliable", "warnings"])
        return summary.filter { keep.contains($0.key) }
    }

    mutating func analyze(_ name: String, args: JSONObject, x: ArraySlice<Double>, channel: String,
                          frame: ScopeFrame, parentFrameId: String?) throws -> JSONObject {
        let quadrature = args["quadrature"] as? String
        guard channel != quadrature else { throw ScopeError(L("Select distinct channels for I and Q.")) }
        let y = try quadrature.map { try frame.samples($0, x.indices) }
        let origin = try RFOrigin(frame, parentFrameId: parentFrameId)
        let action: Analysis, label: String
        switch name {
        case "scope_rf":
            guard args["binCount"] != nil || (args["firstBin"] == nil && args["traces"] == nil),
                  args["rowCount"] != nil || (args["firstRow"] == nil && args["firstColumn"] == nil &&
                                               args["columnCount"] == nil) else {
                throw ScopeError(L("Spectrum pages require binCount. Waterfall pages require rowCount."))
            }
            guard args["firstSegment"] == nil || args["segmentCount"] != nil else {
                throw ScopeError(L("When using firstSegment, specify the zero-span page length with segmentCount."))
            }
            action = .spectrum(try Self.settings(RFSettings(), args))
            label = "rf"
        case "scope_iq", "scope_vsa":
            guard (args["limit"] as? Int ?? 0) > 0 || (args["columns"] == nil && args["offset"] == nil) else {
                throw ScopeError(L("Specify a positive limit to page traces or symbols."))
            }
            if name == "scope_iq" {
                action = .iq(try Self.settings(IQSettings(), args))
                label = "iq"
            } else {
                action = .vsa(try Self.settings(VSASettings(), args))
                label = "vsa"
            }
        default: throw ScopeError(L("Unknown RF analysis."))
        }
        let key = Key(channel: channel, quadrature: quadrature, range: x.indices, analysis: action)
        if cache?.key != key {
            cache = nil
            switch action {
            case .spectrum(let settings):
                _ = try loadSpectrum(settings, key: key, frame: frame, x: x, y: y)
            case .iq(let settings):
                guard let y else { throw ScopeError(L("Choose a Q channel.")) }
                let report = try IQReport(x, y, unit: frame.unit, intervalS: frame.intervalS, settings: settings)
                cache = (key, .iq(report), try encodedObject(report))
            case .vsa(let settings):
                guard let y else { throw ScopeError(L("Choose a Q channel.")) }
                let report = try VSAReport(x, y, intervalS: frame.clock(), settings: settings)
                var summary = try encodedObject(report)
                try Self.addPeaks(report, to: &summary, origin: origin, frame: frame)
                cache = (key, .vsa(report), summary)
            }
        }
        guard let cache else { throw ScopeError(L("RF analysis unavailable.")) }
        var result: JSONObject = [label: Self.selected(cache.summary, args)]
        result["quadrature"] = quadrature
        if frame.hasDDCSource { result["sourceMap"] = origin.object }
        if let center = frame.metadata.details["centerHz"].flatMap(Double.init), center.isFinite {
            result["centerHz"] = center
        }
        switch cache.payload {
        case .spectrum(let report):
            try Self.spectrumPage(report, first: x.startIndex, args: args, into: &result)
        case .iq(let report):
            try Self.page("points", total: x.count, defaults: iqColumns, args: args, into: &result) { k, keys in
                let p = report.point(x.startIndex + k)
                return keys.map { key -> Any in
                    switch key {
                    case "sample": return p.sample
                    case "sourceSample": return origin.sourceFirst + p.sample * origin.sourceStride
                    case "i": return p.i
                    case "q": return p.q
                    case "magnitude": return p.magnitude
                    case "phaseDeg": return p.phaseDeg as Any? ?? NSNull()
                    case "cyclesPerSample": return p.cyclesPerSample as Any? ?? NSNull()
                    case "frequencyHz": return p.frequencyHz as Any? ?? NSNull()
                    default: return origin.location(key, sample: Double(p.sample), frame: frame)
                    }
                }
            }
        case .vsa(let report):
            try Self.page("symbols", total: report.symbolCount, defaults: symbolColumns, args: args, into: &result) { k, keys in
                let p = report.symbols[k]
                return keys.map { key -> Any in
                    switch key {
                    case "index": return p.index
                    case "sample": return p.sample
                    case "i": return p.i
                    case "q": return p.q
                    case "idealI": return p.idealI
                    case "idealQ": return p.idealQ
                    case "decision": return p.decision
                    case "evmPercent": return p.evmPercent
                    case "magnitudeErrorPercent": return p.magnitudeErrorPercent
                    case "phaseErrorDeg": return p.phaseErrorDeg as Any? ?? NSNull()
                    default: return origin.location(key, sample: p.sample, frame: frame)
                    }
                }
            }
        }
        return result
    }

    private static func addPeaks(_ report: VSAReport, to summary: inout JSONObject, origin: RFOrigin,
                                 frame: ScopeFrame) throws {
        var evm: VSASymbol?, magnitude: VSASymbol?, phase: VSASymbol?
        for item in report.symbols {
            if item.evmPercent > (evm?.evmPercent ?? -1) { evm = item }
            if magnitude == nil || abs(item.magnitudeErrorPercent) > abs(magnitude?.magnitudeErrorPercent ?? 0) {
                magnitude = item
            }
            if let degrees = item.phaseErrorDeg, phase == nil || abs(degrees) > abs(phase?.phaseErrorDeg ?? 0) {
                phase = item
            }
        }
        for (key, item) in [("peakEVM", evm), ("peakMagnitudeError", magnitude), ("peakPhaseError", phase)] {
            guard let item else { continue }
            var label = try encodedObject(item)
            for field in locationColumns {
                let value = origin.location(field, sample: item.sample, frame: frame)
                if !(value is NSNull) { label[field] = value }
            }
            summary[key] = label
        }
    }

    private static func page(_ key: String, total: Int, defaults: [String], args: JSONObject, into result: inout JSONObject,
                             row: (Int, [String]) -> [Any]) throws {
        result["total"] = total
        guard let limit = args["limit"] as? Int, limit > 0 else { return }
        let offset = args["offset"] as? Int ?? 0
        guard offset <= total else { throw ScopeError(L("offset is outside the trace or symbol range.")) }
        let order = args["columns"] as? [String] ?? defaults
        let end = min(total, offset + limit)
        result["offset"] = offset
        result["order"] = order
        result[key] = (offset..<end).map { row($0, order) }
        if end < total { result["next"] = end }
    }

    static func holdPage(_ hold: RFHold, reference: RFReport, frameIds: [String], segments: [Int],
                         args: JSONObject) throws -> JSONObject {
        var result: JSONObject = ["frameIds": frameIds, "frames": hold.frames, "segments": hold.segments,
                                  "segmentsPerFrame": segments]
        if let k = hold.peakBin {
            let power = hold.maxPower[k]
            result["peakBin"] = k
            result["peakHz"] = reference.frequencyHz(k)
            result["peakPower"] = power
            result["peakDBm"] = reference.dBm(power)
        }
        try tracePage(reference, hold: hold, args: args, into: &result)
        return result
    }

    private static func tracePage(_ r: RFReport, hold: RFHold? = nil, args: JSONObject,
                                  into result: inout JSONObject) throws {
        if let size = args["binCount"] as? Int {
            let begin = args["firstBin"] as? Int ?? 0
            let traces = args["traces"] as? [String] ?? ["meanPower"]
            let end = min(r.binCount, begin + min(size, 4096 / traces.count))
            guard begin < end else { throw ScopeError(L("firstBin is outside the spectrum.")) }
            var data = JSONObject()
            for key in traces {
                let source: [Double]
                switch key {
                case "maxPower", "maxPSD": source = hold?.maxPower ?? r.maxPower
                case "minPower", "minPSD": source = hold?.minPower ?? r.minPower
                default: source = hold?.meanPower ?? r.meanPower
                }
                let view = source[begin..<end]
                data[key] = key == "psd" || key.hasSuffix("PSD") ? view.map { $0 / r.binHz } : Array(view)
            }
            result["traces"] = data
            guard hold == nil else { return } // Both tables use the same top-level bin coordinates.
            result["firstBin"] = begin
            result["firstHz"] = r.frequencyHz(begin)
            result["binHz"] = r.binHz
            result["binCount"] = end - begin
            result["totalBins"] = r.binCount
            if end < r.binCount { result["nextBin"] = end }
        }
    }

    private static func spectrumPage(_ r: RFReport, first: Int, args: JSONObject, into result: inout JSONObject) throws {
        try tracePage(r, args: args, into: &result)
        if let size = args["rowCount"] as? Int {
            let grid = r.waterfall
            let row = args["firstRow"] as? Int ?? 0, col = args["firstColumn"] as? Int ?? 0
            guard row < grid.rows, col < grid.columns else { throw ScopeError(L("Waterfall is off or the start position is out of range.")) }
            let width = min(grid.columns, args["columnCount"] as? Int ?? grid.columns)
            let colEnd = min(grid.columns, col + width), rowEnd = min(grid.rows, row + min(size, 4096 / width))
            var power = [Double](), ranges = [[Int]]()
            power.reserveCapacity((rowEnd - row) * (colEnd - col))
            for j in row..<rowEnd {
                let a = j * grid.columns
                power.append(contentsOf: grid.power[(a + col)..<(a + colEnd)])
                let samples = grid.sampleRange(j)
                ranges.append([first + samples.lowerBound, samples.count])
            }
            var page: JSONObject = ["rows": grid.rows, "columns": grid.columns, "aggregation": grid.aggregation,
                                    "firstRow": row, "rowCount": rowEnd - row, "firstColumn": col,
                                    "columnCount": colEnd - col, "power": power, "sampleRanges": ranges,
                                    "minHz": r.minHz, "binHz": r.binHz, "binCount": r.binCount]
            if rowEnd < grid.rows { page["nextRow"] = rowEnd }
            if colEnd < grid.columns { page["nextColumn"] = colEnd }
            result["waterfall"] = page
        }
        if let size = args["segmentCount"] as? Int {
            let trend = r.trend
            let begin = args["firstSegment"] as? Int ?? 0
            guard trend.power.indices.contains(begin) else { throw ScopeError(L("firstSegment is outside the zero-span range.")) }
            let end = min(trend.count, begin + size)
            var page: JSONObject = ["firstSegment": begin, "segmentCount": end - begin, "totalSegments": trend.count,
                                    "firstSample": first + trend.sampleRange(begin).lowerBound,
                                    "fftSize": r.fftSize, "hopSamples": r.hopSamples,
                                    "firstTimeS": trend.timeS(begin), "stepS": Double(r.hopSamples) * r.intervalS,
                                    "power": Array(trend.power[begin..<end])]
            if end < trend.count { page["nextSegment"] = end }
            result["trend"] = page
        }
    }
}

extension RFTools {
    /// Rebuild only named, typed analysis actions. Opening a snapshot never
    /// invokes a transform, reads another source, or allocates a child frame.
    static func hint(_ hint: AnalysisHint, frame: ScopeFrame) throws -> (String, [String], JSONObject)? {
        guard let pair = try hint.radioInputs(in: frame) else { return nil }
        let name: String
        var values: JSONObject
        switch hint.action {
        case .rf(_, _, let settings): name = "scope_rf"; values = try encodedObject(settings)
        case .ddc(_, _, let settings): name = "scope_ddc"; values = try encodedObject(settings)
        case .iq(_, _, let settings): name = "scope_iq"; values = try encodedObject(settings)
        case .vsa(_, _, let settings): name = "scope_vsa"; values = try encodedObject(settings)
        default: return nil
        }
        values["quadrature"] = pair.quadrature
        return (name, [pair.channel] + [pair.quadrature].compactMap { $0 }, values)
    }

    static func demo(_ example: RFDemo, first: Int, count: Int?, args: JSONObject) throws -> ScopeFrame {
        let seed = UInt64(args["seed"] as? Int ?? 5160)
        var frame = try example.frame(first: first, count: count, noiseV: (args["noiseV"] as? NSNumber)?.doubleValue, seed: seed)
        let action: AnalysisHint.Action
        // The qamIF preset needs 79 taps and at most 3 more samples
        // for alignment to its absolute 4:1 decimation grid.
        if example == .qamIF && frame.count >= 82 {
            action = .ddc(channel: "A0", quadrature: nil, settings: example.ddcSettings)
        } else if example.real {
            action = .rf(channel: "A0", quadrature: nil, settings: example.rfSettings)
        } else if example == .iq {
            action = .iq(channel: "I", quadrature: "Q", settings: IQSettings(removeDC: true))
        } else {
            action = .vsa(channel: "I", quadrature: "Q", settings: example.vsaSettings)
        }
        frame.analysisHint = try JSONEncoder().encode(AnalysisHint(first: 0, count: frame.count, action: action))
        return frame
    }

    static func downconvert(_ args: JSONObject, channel: String, frame: ScopeFrame, range: Range<Int>)
        throws -> (frame: ScopeFrame, summary: JSONObject, centerHz: Double) {
        let config = try settings(DDCSettings(), args)
        let q = args["quadrature"] as? String
        let d = try DDCResult(frame: frame, range: range, channel: channel, quadrature: q, settings: config)
        var derived = d.frame
        let action: AnalysisHint.Action
        if frame.metadata.format == "rfDemo", frame.metadata.details["rfDemo"] == RFDemo.qamIF.rawValue,
           channel == "A0", q == nil, config == RFDemo.qamIF.ddcSettings {
            action = .vsa(channel: "I", quadrature: "Q", settings: RFDemo.qamIF.vsaSettings)
        } else if derived.count >= 16 {
            action = .rf(channel: "I", quadrature: "Q", settings: RFSettings())
        } else {
            action = .iq(channel: "I", quadrature: "Q", settings: IQSettings())
        }
        derived.analysisHint = try JSONEncoder().encode(AnalysisHint(first: 0, count: derived.count, action: action))
        var summary: JSONObject = ["settings": try encodedObject(config), "inputRateHz": d.inputRateHz,
                                   "outputRateHz": d.outputRateHz, "centerHz": d.centerHz, "bandwidthHz": d.bandwidthHz,
                                   "stopbandHz": d.stopbandHz, "filterTaps": d.filterTaps, "delaySamples": d.delaySamples,
                                   "inputFirst": d.inputFirst, "inputStride": config.decimation,
                                   "sourceFirst": d.sourceFirst, "sourceStride": d.sourceStride,
                                   "trimLeft": d.trimLeft, "trimRight": d.trimRight]
        summary["sourceDelaySamples"] = derived.metadata.details["sourceDelaySamples"].flatMap(Int.init)
        return (derived, selected(summary, args), d.centerHz)
    }
}
