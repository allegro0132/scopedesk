import Foundation

/// A single, uniformly sampled timebase. Values are volts at the input.
/// No implicit alignment or interpolation between independently clocked cards.
struct Waveform {
    static let maxSamples = 2_000_000
    let startS: Double
    let intervalS: Double
    private let anchorS: Double
    private let firstTick: Double
    let volts: [String: [Double]]
    let count: Int

    init(startS: Double, intervalS: Double, volts: [String: [Double]]) throws {
        try self.init(anchorS:startS,firstTick:0,intervalS:intervalS,volts:volts)
    }

    /// Retain the event origin when paging. Combining integer sample indices
    /// first makes the trigger instant independent of the page boundary.
    func time(at index: Int) -> Double {
        anchorS + (firstTick + Double(index)) * intervalS
    }

    init(anchorS: Double, firstTick: Double, intervalS: Double, volts: [String: [Double]]) throws {
        let startS=anchorS+firstTick*intervalS
        guard let count = volts.values.first?.count, (1...Self.maxSamples).contains(count) else {
            throw ScopeError("Each channel needs 1 to 2,000,000 samples.")
        }
        // Keep squared samples and their complete sum representable.
        let limit = sqrt(Double.greatestFiniteMagnitude / Double(count) / 2)
        guard
              firstTick.isFinite, firstTick.rounded()==firstTick, abs(firstTick) <= 0x1p52,
              startS.isFinite, intervalS.isFinite, intervalS > 0, (1 / intervalS).isFinite,
              (startS + Double(count) * intervalS).isFinite, startS + intervalS > startS,
              Set(volts.keys).isSubset(of: ScopeSettings.names),
              volts.values.allSatisfy({ $0.count == count && $0.allSatisfy { $0.isFinite && abs($0) <= limit } })
        else { throw ScopeError("Invalid waveform time axis, channel or voltage data.") }
        self.anchorS=anchorS
        self.firstTick=firstTick
        self.startS = startS
        self.intervalS = intervalS
        self.volts = volts
        self.count = count
    }

    // CSV is intentionally a strict numeric exchange format. A gap in the
    // timestamps must not silently change frequency or trigger measurements.
    static func csv(_ url: URL) throws -> Waveform {
        guard let raw = String(data: try boundedFile(url, maxMiB: 128), encoding: .utf8) else {
            throw ScopeError("Use a UTF-8 encoded CSV file.")
        }
        var times = [Double]()
        var names = [String]()
        var columns = [[Double]]()
        var failure: ScopeError?
        var line = 0
        raw.enumerateLines { text, stop in
            line += 1
            if text.isEmpty { return }
            guard text.utf8.count <= 512 else {
                failure = ScopeError("CSV line \(line) is too long.")
                stop = true
                return
            }
            let fields = text.split(separator: ",", maxSplits: 5, omittingEmptySubsequences: false)
                .map { field -> Substring in
                    if field.first?.isWhitespace == true || field.last?.isWhitespace == true {
                        return Substring(field.trimmingCharacters(in: .whitespaces))
                    }
                    return field
                }
            if names.isEmpty {
                names = fields.dropFirst().map(String.init)
                guard fields.first == "time_s" || fields.first == "\u{feff}time_s",
                      !names.isEmpty, Set(names).count == names.count,
                      Set(names).isSubset(of: ScopeSettings.names) else {
                    failure = ScopeError("Start with time_s and follow it with unique voltage columns named A0, A1, B0 or B1.")
                    stop = true
                    return
                }
                columns = Array(repeating: [], count: names.count)
                return
            }
            let values = fields.compactMap { Double($0) }
            guard fields.count == names.count + 1, values.count == fields.count, values.allSatisfy(\.isFinite),
                  times.last.map({ values[0] > $0 }) ?? true else {
                failure = ScopeError("Invalid columns, values or timestamp order on CSV line \(line).")
                stop = true
                return
            }
            if times.count >= Self.maxSamples {
                failure = ScopeError("Select a waveform segment of at most 2,000,000 rows.")
                stop = true
                return
            }
            times.append(values[0])
            for i in names.indices { columns[i].append(values[i + 1]) }
        }
        if let failure { throw failure }
        guard times.count >= 2, let first = times.first, let last = times.last else {
            throw ScopeError("The CSV file needs at least two samples.")
        }
        let interval = (last - first) / Double(times.count - 1)
        for (i, time) in times.enumerated() {
            let error = abs(time - (first + Double(i) * interval))
            if error > max(interval * 1e-5, 4 * max(first.ulp, last.ulp)) {
                throw ScopeError("Sample \(i) exceeds the timing tolerance. Check for uneven intervals or missing samples.")
            }
        }
        return try Waveform(startS: first, intervalS: interval,
                            volts: Dictionary(uniqueKeysWithValues: zip(names, columns)))
    }

    // NI-SCOPE FetchBinary16 exports already have per-waveform coefficients.
    // They are not raw PCI payloads. Never infer a 10-bit alignment or gain.
    struct Binary16: Decodable {
        struct Trace: Decodable {
            let gain: Double
            let offset: Double
            let codes: [Int16]
        }
        let startS: Double
        let intervalS: Double
        let channels: [String: Trace]

        func scaled() throws -> Waveform {
            guard !channels.isEmpty, Set(channels.keys).isSubset(of: ScopeSettings.names) else {
                throw ScopeError("Binary16 accepts only A0, A1, B0 and B1 as channel names.")
            }
            let volts = try channels.mapValues { trace -> [Double] in
                guard trace.codes.count <= Waveform.maxSamples else {
                    throw ScopeError("Each Binary16 channel can contain up to 2,000,000 samples.")
                }
                guard trace.gain.isFinite, trace.gain != 0, trace.offset.isFinite else {
                    throw ScopeError("Binary16 requires the actual gain and offset coefficients.")
                }
                return trace.codes.map { Double($0) * trace.gain + trace.offset }
            }
            return try Waveform(startS: startS, intervalS: intervalS, volts: volts)
        }
    }

    static func load(_ url: URL) throws -> Waveform {
        if url.pathExtension.lowercased() == "json" {
            return try JSONDecoder().decode(Binary16.self, from: boundedFile(url, maxMiB: 32)).scaled()
        }
        return try csv(url)
    }

    struct Window {
        let range: Range<Int>
        let reference: Int
        let channels: [String]
    }

    var whole: Window { Window(range: 0..<count, reference: 0, channels: volts.keys.sorted()) }

    func windows(_ settings: ScopeSettings) throws -> [Window] {
        _ = try settings.plan()
        let names = settings.enabled
        let missing = names.filter { volts[$0] == nil }
        guard missing.isEmpty else {
            throw ScopeError("Missing channels in the file: \(missing.joined(separator: ", ")). Disable them in the input settings first.")
        }
        let samples = settings.samples, pre = settings.pretrigger, trigger = settings.trigger
        if settings.mode == .continuous {
            // A file ends with a valid, possibly partial block. All blocks
            // retain the original timebase. No artificial retrigger or gaps.
            return stride(from: 0, to: count, by: samples).map { start in
                Window(range: start..<min(start + samples, count), reference: 0, channels: names)
            }
        }
        guard samples <= count else { throw ScopeError("The waveform is shorter than one requested record.") }
        guard [.immediate, .edge, .hysteresis].contains(trigger.mode) else {
            throw ScopeError("File playback supports immediate, analog edge and hysteresis triggers.")
        }
        func sampleCeiling(_ seconds: Double) -> Int {
            let ticks = min(Double(count + 1), seconds / intervalS)
            let nearest = ticks.rounded()
            return Int(nearest > 0 && abs(ticks - nearest) <= 4 * ticks.ulp ? nearest : ceil(ticks))
        }
        // Place the first stored sample at or after (event + delay - pre * dt).
        // The reference continues to identify the original event, including
        // when a delay moves it outside the selected record.
        let shift = sampleCeiling(trigger.delayS) - pre
        let hold = sampleCeiling(trigger.holdoffS)
        var results = [Window]()
        var earliest = max(0, -shift)
        func accept(_ index: Int) {
            let start = index + shift
            results.append(Window(range: start..<(start + samples), reference: index, channels: names))
            // Enforce non-overlap and holdoff in the file's actual timebase.
            earliest = index + max(samples, hold)
        }
        let lastAllowed = count - samples - shift
        if trigger.mode == .immediate {
            while earliest <= lastAllowed && results.count < settings.records { accept(earliest) }
        } else {
            guard let trace = volts[trigger.source] else { throw ScopeError("The selected analog trigger source is missing from the file.") }
            var detector = EdgeDetector(trigger)
            for i in trace.indices {
                if i > lastAllowed || results.count == settings.records { break }
                if detector.push(trace[i]), i >= earliest { accept(i) }
            }
        }
        guard results.count == settings.records else {
            throw ScopeError("Found only \(results.count) of \(settings.records) complete records. Adjust the trigger or record length.")
        }
        return results
    }

    func measurements(_ window: Window) -> [String: Measurement] {
        var result = [String: Measurement]()
        for name in window.channels {
            if let values = volts[name] { result[name] = Measurement(values[window.range], intervalS: intervalS) }
        }
        return result
    }

    func export(_ window: Window, relative: Bool) -> Data {
        let traces = window.channels.compactMap { volts[$0] }
        var output = "time_s," + window.channels.joined(separator: ",") + "\n"
        for i in window.range {
            let time = relative ? Double(i - window.reference) * intervalS : self.time(at:i)
            output += String(time)
            for trace in traces { output += "," + String(trace[i]) }
            output += "\n"
        }
        return Data(output.utf8)
    }
}

/// Normalize falling edges to rising edges. After a crossing, rearm only
/// once the signal has returned past the hysteresis boundary.
struct EdgeDetector {
    private let sign: Double
    private let level: Double
    private let arm: Double
    private var armed = false
    private var previous: Double?

    init(_ trigger: Trigger) {
        sign = trigger.slope == .rising ? 1 : -1
        level = trigger.levelV * sign
        arm = trigger.armLevelV * sign
    }

    mutating func push(_ value: Double) -> Bool {
        let v = sign * value
        defer { previous = v }
        if v <= arm && v < level { armed = true }
        if armed, let previous, previous < level, v >= level {
            armed = false
            return true
        }
        return false
    }
}

struct Measurement: Encodable, Equatable {
    let minimumV: Double
    let maximumV: Double
    let peakToPeakV: Double
    let meanV: Double
    let rmsV: Double
    let frequencyHz: Double?

    init(_ samples: ArraySlice<Double>, intervalS: Double) {
        var low = Double.infinity, high = -Double.infinity, sum = 0.0, squares = 0.0
        for v in samples {
            low = min(low, v)
            high = max(high, v)
            sum += v
            squares += v * v
        }
        minimumV = low
        maximumV = high
        peakToPeakV = high - low
        meanV = sum / Double(samples.count)
        rmsV = sqrt(squares / Double(samples.count))

        // Mid-level rising edges with 5% rearm and linear interpolation.
        let mid = (high + low) / 2
        var detector = EdgeDetector(Trigger(mode: .hysteresis, levelV: mid, hysteresisV: (high - low) * 0.05))
        var first = 0.0, last = 0.0, crossings = 0
        for i in samples.indices where detector.push(samples[i]) {
            let before = samples[i - 1]
            last = Double(i - 1) + (mid - before) / (samples[i] - before)
            if crossings == 0 { first = last }
            crossings += 1
        }
        if crossings >= 2, last > first {
            frequencyHz = Double(crossings - 1) / (last - first) / intervalS
        } else {
            frequencyHz = nil
        }
    }
}
