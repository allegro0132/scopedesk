import Foundation

enum CounterMode: String, CaseIterable, Codable, Sendable {
    case frequency, period, totalize, duty, positiveWidth, negativeWidth, rpm, deviation, ratio, interval
    var paired: Bool { self == .ratio || self == .interval }
    var needsClock: Bool { self == .rpm || self == .deviation }
    var usesRate: Bool { self == .frequency || self == .rpm || self == .deviation || self == .ratio }

    func unit(timed: Bool) -> String {
        switch self {
        case .frequency: return timed ? "Hz" : "cycles/sample"
        case .period, .positiveWidth, .negativeWidth, .interval: return timed ? "s" : "sample"
        case .totalize: return "edges"
        case .duty: return "%"
        case .rpm: return "rpm"
        case .deviation: return "ppm"
        case .ratio: return "×"
        }
    }
}

enum CounterMethod: String, CaseIterable, Codable, Sendable {
    case reciprocal, direct
}

struct CounterSettings: Equatable, Codable, Sendable {
    var mode = CounterMode.frequency
    var method = CounterMethod.reciprocal
    var gate = MeterGate()
    var falling = false
    var threshold: Double?
    var hysteresis: Double?
    var minimumPulseSamples = 0.0
    var nominalHz: Double?
    var tolerancePPM: Double?
    var pulsesPerRevolution: Int?
    var other: String?
    var otherFalling = false
    var otherThreshold: Double?
    var otherHysteresis: Double?

    func validate(intervalS: Double?) throws {
        guard (0...Double(Waveform.maxSamples)).contains(minimumPulseSamples),
              method == .reciprocal || mode.usesRate else {
            throw ScopeError(L("Check minimum pulse width. Direct counting supports frequency, RPM, deviation and ratio."))
        }
        guard !mode.needsClock || intervalS != nil else {
            throw ScopeError(L("RPM and frequency deviation require a known timebase."))
        }
        if let nominalHz {
            guard let dt = intervalS, nominalHz > 0, nominalHz.isFinite, nominalHz <= 0.5 / dt,
                  mode == .frequency || mode == .deviation else {
                throw ScopeError(L("A nominal frequency up to Nyquist requires timed frequency or deviation mode."))
            }
        } else if mode == .deviation || tolerancePPM != nil {
            throw ScopeError(L("Set a nominal frequency to measure deviation or apply a ppm tolerance."))
        }
        if let tolerancePPM, !tolerancePPM.isFinite || tolerancePPM < 0 {
            throw ScopeError(L("The ppm tolerance must be nonnegative."))
        }
        guard mode == .rpm ? (1...1_000_000).contains(pulsesPerRevolution ?? 1) : pulsesPerRevolution == nil else {
            throw ScopeError(L("In RPM mode, use 1–1,000,000 pulses per revolution. Omit this setting in other modes."))
        }
        guard mode.paired ? (other?.isEmpty == false) :
                (other == nil && otherThreshold == nil && otherHysteresis == nil && !otherFalling) else {
            throw ScopeError(L("Specify a second channel only for frequency ratio or time interval measurements."))
        }
        for (threshold, band) in [(threshold, hysteresis), (otherThreshold, otherHysteresis)] {
            guard threshold?.isFinite != false, band?.isFinite != false, (band ?? 0) >= 0 else {
                throw ScopeError(L("Threshold and hysteresis must be finite. Hysteresis must be nonnegative."))
            }
        }
    }
}

struct CounterLevel: Encodable, Sendable {
    let threshold, hysteresis: Double
    let inRange: Bool

    init(_ x: ArraySlice<Double>, threshold: Double?, hysteresis: Double?) throws {
        let bounds = try ScopeDSP.Bounds(x)
        var lower = bounds.low, upper = bounds.high
        if (threshold == nil || hysteresis == nil) && bounds.span > 0 {
            let histogram = PlateauHistogram(x, low: lower, high: upper)
            (lower, upper) = histogram.fitted(to: x).plateaus
        }
        let center = threshold ?? (lower + (upper - lower) * 0.5)
        let band = hysteresis ?? (upper - lower) * 0.05
        guard (center - band).isFinite, (center + band).isFinite else {
            throw ScopeError(L("Threshold or hysteresis exceeds the numeric range."))
        }
        self.threshold = center; self.hysteresis = band
        inRange = bounds.low < center && center < bounds.high && center - band >= bounds.low && center + band <= bounds.high
    }
}

/// A delayed transition is consumed only after its new level has lasted
/// the requested time. A short excursion and its return cancel as a pair.
/// Filter state is shared across adjacent gates, without retaining an edge list.
private struct CounterStream {
    typealias Edge = (time: Double, rising: Bool)
    private var input: SignalCrossings.Stream
    private let hold: Double
    private let enabled: Bool
    private var pending: Edge?
    private var ready: Edge?
    private(set) var rejected = 0
    private(set) var unconfirmed = false

    init(_ samples: ArraySlice<Double>, level: CounterLevel, hold: Double) {
        input = .init(samples, threshold: level.threshold, hysteresis: level.hysteresis)
        self.hold = hold; enabled = level.inRange
    }

    private mutating func next() -> Edge? {
        guard enabled else { return nil }
        guard hold > 0 else { return input.next() }
        while let edge = pending ?? input.next() {
            pending = input.next()
            if let paired = pending {
                if paired.time - edge.time >= hold { return edge }
                pending = nil
                rejected += 1
            } else if Double(input.samples.endIndex - 1) - edge.time >= hold {
                return edge
            } else {
                unconfirmed = true
            }
        }
        return nil
    }

    /// Count the half-open time interval (start, end]. The boundary sample
    /// appears in both neighbouring raw slices, the edge appears only once.
    mutating func measure(_ range: Range<Int>, falling: Bool, after: Double? = nil) -> CounterStats {
        var result = CounterStats()
        let end = Double(range.upperBound - 1)
        while let edge = ready ?? next() {
            if edge.time > end { ready = edge; break }
            ready = nil
            guard edge.time > Double(range.lowerBound) else { continue }
            if edge.rising == falling { result.opposite = edge.time }
            else { result.record(edge.time, falling: falling, after: after) }
        }
        return result
    }
}

private struct CounterStats {
    var first, last, opposite, stop: Double?
    var periods = SignalMoments(), highs = SignalMoments(), lows = SignalMoments()
    var edges = 0

    mutating func record(_ time: Double, falling: Bool, after: Double?) {
        if let after, time >= after, stop == nil { stop = time }
        if let last, time > last {
            periods.add(time - last)
            if let opposite, (last...time).contains(opposite) {
                highs.add(falling ? time - opposite : opposite - last)
                lows.add(falling ? opposite - last : time - opposite)
            }
        }
        if first == nil { first = time }
        last = time
        opposite = nil
        edges += 1
    }

    var period: Double? {
        guard let first, let last, last > first, periods.count > 0 else { return nil }
        return (last - first) / Double(periods.count)
    }
    func rate(_ method: CounterMethod, width: Int) -> Double? {
        guard edges > 0 else { return nil }
        if method == .direct { return Double(edges) / Double(width) }
        return period.map { 1 / $0 }
    }
}

struct CounterReading: MeterReading {
    let index, first, count: Int
    let value: Double?
    let status: MeterStatus
    let edges, cycles: Int
    let firstEdge, lastEdge: Double?
    let frequencyHz, reciprocalHz, directHz: Double?
    let periodSamples, periodS, jitterSamples, jitterS: Double?
    let highSamples, lowSamples, highS, lowS, dutyPercent: Double?
    let otherEdges: Int?
    let otherFrequencyHz, ratio, stopEdge, intervalSamples, intervalS: Double?
    let rpm, deviationPPM: Double?

    fileprivate init(_ primary: CounterStats, other: CounterStats?, index: Int, range: Range<Int>,
                     dt: Double?, settings: CounterSettings) {
        func finite(_ x: Double) -> Double? { x.isFinite ? x : nil }
        func seconds(_ points: Double?) -> Double? { points.flatMap { n in dt.flatMap { finite(n * $0) } } }
        func hz(_ rate: Double?) -> Double? { rate.flatMap { v in dt.flatMap { finite(v / $0) } } }
        self.index = index; first = range.lowerBound; count = range.count
        let width = range.count - 1
        edges = primary.edges; cycles = primary.periods.count
        firstEdge = primary.first; lastEdge = primary.last
        let rate = primary.rate(settings.method, width: width)
        reciprocalHz = hz(primary.rate(.reciprocal, width: width))
        directHz = hz(primary.rate(.direct, width: width))
        frequencyHz = hz(rate)
        periodSamples = primary.period; periodS = seconds(periodSamples)
        jitterSamples = cycles > 1 ? primary.periods.summary()?.sigma : nil
        jitterS = seconds(jitterSamples)
        highSamples = primary.highs.count > 0 ? primary.highs.mean : nil
        lowSamples = primary.lows.count > 0 ? primary.lows.mean : nil
        highS = seconds(highSamples); lowS = seconds(lowSamples)
        if let highSamples, let lowSamples, highSamples + lowSamples > 0 {
            dutyPercent = 100 * (highSamples / (highSamples + lowSamples))
        } else { dutyPercent = nil }
        otherEdges = other?.edges
        let ref = other?.rate(settings.method, width: width)
        otherFrequencyHz = hz(ref)
        ratio = rate.flatMap { f in ref.flatMap { finite(f / $0) } }
        stopEdge = other?.stop
        if let firstEdge, let stopEdge { intervalSamples = stopEdge - firstEdge } else { intervalSamples = nil }
        intervalS = seconds(intervalSamples)
        if let frequencyHz, settings.mode == .rpm {
            rpm = finite(frequencyHz * (60 / Double(settings.pulsesPerRevolution ?? 1)))
        } else { rpm = nil }
        if let nominal = settings.nominalHz, let frequencyHz {
            deviationPPM = finite(((frequencyHz - nominal) / nominal) * 1e6)
        } else { deviationPPM = nil }
        switch settings.mode {
        case .frequency: value = dt == nil ? rate : frequencyHz
        case .period: value = dt == nil ? periodSamples : periodS
        case .positiveWidth: value = dt == nil ? highSamples : highS
        case .negativeWidth: value = dt == nil ? lowSamples : lowS
        case .totalize: value = Double(edges)
        case .duty: value = dutyPercent
        case .deviation: value = deviationPPM
        case .rpm: value = rpm
        case .ratio: value = ratio
        case .interval: value = dt == nil ? intervalSamples : intervalS
        }
        if value == nil {
            if edges == 0 { status = .noSignal }
            else if settings.mode.paired && (otherEdges == 0 || (settings.mode == .interval && stopEdge == nil)) {
                status = .noReference
            } else if cycles == 0 || (settings.mode == .ratio && other?.period == nil) { status = .insufficient }
            else { status = .outOfRange }
        } else if settings.tolerancePPM != nil && deviationPPM == nil { status = .outOfRange }
        else if let tolerance = settings.tolerancePPM, let deviationPPM, abs(deviationPPM) > tolerance + 1e-8 {
            status = deviationPPM < 0 ? .below : .above
        } else { status = .ok }
    }
}

struct CounterReport: Encodable, Sendable {
    let settings: CounterSettings
    let unit: String
    let level: CounterLevel
    let otherLevel: CounterLevel?
    let directStepHz: Double?
    let totalEdges, rejectedPulses: Int
    let totalOtherEdges, rejectedOtherPulses: Int?
    let series: MeterSeries<CounterReading>
    let warnings: [String]

    init(_ samples: ArraySlice<Double>, other: ArraySlice<Double>? = nil, intervalS: Double?,
         settings: CounterSettings = .init(), offset: Int = 0, limit: Int = 0, bins: Int = 0,
         consumer: ((CounterReading) -> Void)? = nil) throws {
        let plan = try settings.gate.plan(samples.indices, intervalS: intervalS, counter: true)
        try settings.validate(intervalS: intervalS)
        guard settings.mode.paired == (other != nil), other == nil || other?.indices == samples.indices else {
            throw ScopeError(L("Use the same selection for both counter channels."))
        }
        self.settings = settings
        unit = settings.mode.unit(timed: intervalS != nil)
        directStepHz = plan.durationS.map { 1 / $0 }
        let end = plan.total > 0 ? plan.range(plan.total - 1).upperBound : samples.endIndex
        let selected = samples.startIndex..<end
        level = try CounterLevel(samples[selected], threshold: settings.threshold, hysteresis: settings.hysteresis)
        var primary = CounterStream(samples[selected], level: level, hold: settings.minimumPulseSamples)
        var secondary: CounterStream?
        if let other {
            let ref = try CounterLevel(other[selected], threshold: settings.otherThreshold, hysteresis: settings.otherHysteresis)
            otherLevel = ref
            secondary = CounterStream(other[selected], level: ref, hold: settings.minimumPulseSamples)
        } else { otherLevel = nil }
        var n = 0, m = 0, sparse = false
        series = try MeterSeries(plan, offset: offset, limit: limit, bins: bins, consumer: consumer) { i, range in
            let a = primary.measure(range, falling: settings.falling)
            let b = secondary?.measure(range, falling: settings.otherFalling, after: a.first)
            n += a.edges
            m += b?.edges ?? 0
            sparse = sparse || (a.period ?? .infinity) < 4 || (b?.period ?? .infinity) < 4
            return CounterReading(a, other: b, index: i, range: range, dt: intervalS, settings: settings)
        }
        totalEdges = n; totalOtherEdges = secondary == nil ? nil : m
        rejectedPulses = primary.rejected; rejectedOtherPulses = secondary?.rejected
        var notes = plan.warnings
        if intervalS == nil {
            notes.append(L("Unknown timebase. Intervals are in samples and frequencies in cycles per sample."))
        }
        if plan.total > 0 {
            if !level.inRange || n == 0 {
                notes.append(L("No valid crossing on the primary channel. Check the signal and threshold."))
            }
            if let otherLevel, !otherLevel.inRange || m == 0 { notes.append(L("No valid crossing on the second channel.")) }
            if series.unavailable > 0 {
                notes.append(L("Gates without a reading ({0}). Check the edge direction or use a longer gate.", series.unavailable))
            }
            if primary.unconfirmed || secondary?.unconfirmed == true {
                notes.append(L("Excluded trailing transitions that failed the minimum pulse width requirement."))
            }
            if sparse { notes.append(L("Fewer than four samples per cycle. Increase the sample rate to reduce aliasing.")) }
        }
        warnings = notes
    }
}
