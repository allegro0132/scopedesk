import Foundation

/// Values retain the input's vertical unit. Timing fields use seconds.
/// An incomplete transition/cycle does not contribute a zero measurement.
struct TraceMetrics: Encodable, Sendable {
    let count: Int
    let minimum, maximum, peakToPeak, mean, rms, acRMS, midLevel: Double
    let risingEdges, fallingEdges: Int
    let periodS, frequencyHz, positiveWidthS, negativeWidthS, dutyCycle: Double?
    let riseTimeS, fallTimeS, jitterRmsS, crestFactor, area: Double?
}

struct TraceHistogram: Encodable, Sendable {
    let minimum, maximum: Double
    let counts: [Int]
}

/// All methods operate on a single selected interval. Slices need not start
/// at zero. The caller establishes alignment and physical units.
enum ScopeDSP {
    // Neumaier summation also handles |new term| > |running sum|.
    struct Sum {
        private var running = 0.0
        private var correction = 0.0
        var value: Double { running + correction }

        mutating func add(_ x: Double) {
            let next = running + x
            correction += abs(running) >= abs(x) ? (running - next) + x : (x - next) + running
            running = next
        }
    }

    struct Bounds {
        let low, high: Double
        var span: Double { high - low }
        var peak: Double { max(abs(low), abs(high)) }

        init(_ samples: ArraySlice<Double>, intervalS: Double = 1) throws {
            guard (1...Waveform.maxSamples).contains(samples.count),
                  intervalS > 0, (1 / intervalS).isFinite,
                  (Double(samples.count) * intervalS).isFinite else {
                throw ScopeError(L("Analysis requires 1–2,000,000 samples and a valid sample interval."))
            }
            let limit = ScopeDSP.magnitudeLimit(samples.count)
            var lo = Double.infinity, hi = -Double.infinity
            for sample in samples {
                guard abs(sample) <= limit else { throw ScopeError(L("A sample is nonfinite or exceeds the analysis range.")) }
                lo = min(lo, sample)
                hi = max(hi, sample)
            }
            low = lo
            high = hi
        }
    }

    static func magnitudeLimit(_ n: Int) -> Double {
        // Match the waveform reader, including for derived channels.
        sqrt(Double.greatestFiniteMagnitude / Double(n) / 2)
    }

    struct Center {
        private let origin, offset: Double
        var mean: Double { origin + offset }
        func residual(_ value: Double) -> Double { (value - origin) - offset }

        init(_ samples: ArraySlice<Double>, _ bounds: Bounds) {
            // A small ripple on a large DC offset can have a mean between
            // representable values. Retain the residual in local coordinates.
            let base = bounds.span <= bounds.peak * 0.5 ? bounds.low : 0
            var sum = Sum()
            for v in samples { sum.add(v - base) }
            origin = base
            offset = sum.value / Double(samples.count)
        }
    }

    static func measure(_ x: ArraySlice<Double>, intervalS: Double) throws -> TraceMetrics {
        let bounds = try Bounds(x, intervalS: intervalS)
        let center = Center(x, bounds)
        let span = bounds.span
        var squares = Sum(), integral = Sum()
        var timing = Transitions()
        for (i, sample) in x.enumerated() {
            integral.add(i == 0 || i == x.count - 1 ? sample * 0.5 : sample)
            if span > 0 {
                let normalized = center.residual(sample) / span
                squares.add(normalized * normalized)
                timing.push((sample - bounds.low) / span, index: i)
            }
        }
        let ac = sqrt(squares.value / Double(x.count)) * span
        let rms = hypot(center.mean, ac)
        let cycles = timing.up.periods.count > 0 ? timing.up : timing.down
        let period = cycles.periods.seconds(intervalS)
        let area = integral.value * intervalS
        return TraceMetrics(
            count: x.count, minimum: bounds.low, maximum: bounds.high, peakToPeak: span,
            mean: center.mean, rms: rms, acRMS: ac, midLevel: bounds.low + span * 0.5,
            risingEdges: timing.up.count, fallingEdges: timing.down.count,
            periodS: period, frequencyHz: period.flatMap { (1 / $0).isFinite ? 1 / $0 : nil },
            positiveWidthS: timing.highWidths.seconds(intervalS), negativeWidthS: timing.lowWidths.seconds(intervalS),
            dutyCycle: cycles.dutyCycle,
            riseTimeS: timing.rises.seconds(intervalS), fallTimeS: timing.falls.seconds(intervalS),
            jitterRmsS: cycles.periods.deviation.map { $0 * intervalS },
            crestFactor: rms > 0 ? bounds.peak / rms : nil,
            area: x.count > 1 && area.isFinite ? area : nil)
    }

    static func histogram(_ x: ArraySlice<Double>, bins: Int = 64) throws -> TraceHistogram {
        guard (2...1024).contains(bins) else { throw ScopeError(L("Choose 2–1,024 histogram bins.")) }
        let bounds = try Bounds(x)
        var counts = [Int](repeating: 0, count: bins)
        if bounds.span == 0 {
            counts[0] = x.count
        } else {
            for sample in x {
                let index = Int((sample - bounds.low) / bounds.span * Double(bins))
                counts[min(index, bins - 1)] += 1
            }
        }
        return TraceHistogram(minimum: bounds.low, maximum: bounds.high, counts: counts)
    }
}

private struct Durations {
    private(set) var count = 0
    private var mean = 0.0, m2 = 0.0

    mutating func add(_ length: Double) {
        count += 1
        let delta = length - mean
        mean += delta / Double(count)
        m2 += delta * (length - mean)
    }

    func seconds(_ dt: Double) -> Double? { count > 0 ? mean * dt : nil }
    var deviation: Double? { count > 1 ? sqrt(max(0, m2) / Double(count)) : nil }
}

private struct Cycles {
    var count = 0
    var last: Double?
    var periods = Durations()
    private var highTime = ScopeDSP.Sum(), total = ScopeDSP.Sum()

    var dutyCycle: Double? { total.value > 0 ? highTime.value / total.value : nil }

    mutating func accept(_ edge: Double, high: Double?) {
        if let last, let high {
            periods.add(edge - last)
            total.add(edge - last)
            highTime.add(high)
        }
        count += 1
        last = edge
    }
}

/// Amplitudes are normalized to the selected interval's min/max. Save only
/// the last crossings, even for a two-million-sample alternating sequence.
private struct Transitions {
    private enum Side { case low, high, unknown }
    private var side = Side.unknown
    private var previous = 0.0
    private var pending: Double?
    private var startRise: Double?, startFall: Double?
    private var lastHighWidth: Double?
    var up = Cycles(), down = Cycles()
    var highWidths = Durations(), lowWidths = Durations()
    var rises = Durations(), falls = Durations()

    mutating func push(_ v: Double, index: Int) {
        defer { previous = v }
        if index == 0 || side == .unknown {
            if v <= 0.45 { side = .low }
            if v >= 0.55 { side = .high }
            return
        }
        let before = previous
        func crossing(_ level: Double) -> Double {
            Double(index - 1) + (level - before) / (v - before)
        }

        if before <= 0.1 && v > 0.1 { startRise = crossing(0.1) }
        if before >= 0.9 && v < 0.9 { startFall = crossing(0.9) }
        if v >= 0.9 {
            if let startRise { rises.add(crossing(0.9) - startRise) }
            startRise = nil
            startFall = nil
        } else if v <= 0.1 {
            if let startFall { falls.add(crossing(0.1) - startFall) }
            startRise = nil
            startFall = nil
        }

        // Interpolate at 50%, but accept a direction change only after the
        // far edge of the hysteresis band. Noise within the band cannot
        // repeatedly count one transition.
        if side == .low {
            if before < 0.5 && v >= 0.5 { pending = crossing(0.5) }
            if v < 0.5 { pending = nil }
            if v >= 0.55, let edge = pending {
                if let fall = down.last { lowWidths.add(edge - fall) }
                up.accept(edge, high: lastHighWidth)
                side = .high
                pending = nil
            }
        } else {
            if before > 0.5 && v <= 0.5 { pending = crossing(0.5) }
            if v > 0.5 { pending = nil }
            if v <= 0.45, let edge = pending {
                let high = up.last.map { edge - $0 }
                if let high { highWidths.add(high) }
                down.accept(edge, high: high)
                lastHighWidth = high
                side = .low
                pending = nil
            }
        }
    }
}
