import Foundation

/// Amplitude and time statistics use population standard deviation. Scale
/// sample-domain results only once, so unknown timebases stay in samples.
struct SignalStatistic: Codable, Sendable {
    let count: Int
    let minimum, maximum, mean, sigma: Double
}

struct SignalMoments {
    private(set) var count = 0
    private(set) var mean = 0.0
    private var low = Double.infinity, high = -Double.infinity
    private var sumSquares = 0.0

    mutating func add(_ value: Double) {
        count += 1
        low = min(low, value); high = max(high, value)
        let difference = value - mean
        mean += difference / Double(count)
        sumSquares += difference * (value - mean)
    }

    func summary(scale: Double = 1) -> SignalStatistic? {
        guard count > 0, scale.isFinite, scale > 0 else { return nil }
        let deviation = sqrt(max(0, sumSquares) / Double(count))
        guard [low, high, mean, deviation].allSatisfy({ ($0 * scale).isFinite }) else { return nil }
        return SignalStatistic(count: count, minimum: low * scale, maximum: high * scale,
                               mean: mean * scale, sigma: deviation * scale)
    }
}

/// Estimate the two dominant plateaus on opposite sides of midrange.
/// A narrow overshoot must not set the nominal high level for a whole page.
struct SignalLevels: Codable, Sendable {
    let low, high, minimum, maximum, fractionNearRails: Double
    let manual: Bool
    var swing: Double { high - low }
    var middle: Double { low + swing * 0.5 }

    init(_ samples: ArraySlice<Double>, intervalS: Double?, low: Double? = nil, high: Double? = nil) throws {
        let bounds = try ScopeDSP.Bounds(samples, intervalS: intervalS ?? 1)
        minimum = bounds.low; maximum = bounds.high
        guard bounds.span > 0 else { throw ScopeError(L("A constant signal has no measurable level change.")) }
        let lower, upper: Double
        if let low, let high {
            let mid = low + (high - low) * 0.5
            guard low.isFinite, high.isFinite, low < high, (high - low).isFinite,
                  mid > minimum, mid < maximum, bounds.span / (high - low) < 1e6,
                  (high - low) / bounds.span < 1e6 else {
                throw ScopeError(L("Set reference levels in ascending order. The signal must cross their midpoint."))
            }
            lower = low; upper = high
            manual = true
        } else {
            guard low == nil && high == nil else { throw ScopeError(L("Specify both the high and low reference levels.")) }
            let histogram = PlateauHistogram(samples, low: bounds.low, high: bounds.high)
            (lower, upper) = histogram.fitted(to: samples).plateaus
            manual = false
        }
        guard upper > lower, lower + 0.1 * (upper - lower) > lower,
              upper - 0.1 * (upper - lower) < upper else {
            throw ScopeError(L("Cannot separate the two levels. Set the reference levels or narrow the measurement range."))
        }
        self.low = lower; self.high = upper
        let tolerance = 0.10 * (upper - lower)
        var near = 0
        for sample in samples where min(abs(sample - lower), abs(sample - upper)) <= tolerance { near += 1 }
        fractionNearRails = Double(near) / Double(samples.count)
    }
}

/// Timestamp the last central crossing before a Schmitt-trigger transition.
/// Reject excursions that return to the previous side within the dead band.
enum SignalCrossings {
    struct Stream {
        let samples: ArraySlice<Double>
        private let threshold, lower, upper: Double
        private var state: Bool?
        private var i: Int
        private var pending: Double?

        init(_ samples: ArraySlice<Double>, threshold: Double, hysteresis: Double) {
            self.samples = samples
            self.threshold = threshold
            upper = threshold + hysteresis
            lower = threshold - hysteresis
            i = samples.startIndex + 1
            if let first = samples.first {
                state = first <= lower ? false : first >= upper ? true : nil
            }
        }

        mutating func next() -> (time: Double, rising: Bool)? {
            while i < samples.endIndex {
                let value = samples[i], previous = samples[i - 1]
                defer { i += 1 }
                guard let high = state else {
                    if value <= lower { state = false } else if value >= upper { state = true }
                    continue
                }
                if high ? value > threshold : value < threshold { pending = nil; continue }
                if pending == nil, value != previous {
                    pending = Double(i - 1) + (threshold - previous) / (value - previous)
                }
                if let time = pending, high ? value <= lower : value >= upper {
                    state = !high
                    pending = nil
                    return (time, !high)
                }
            }
            return nil
        }
    }

    static func scan(_ samples: ArraySlice<Double>, threshold: Double, hysteresis: Double,
                     accept: (_ index: Double, _ rising: Bool) -> Void) {
        var stream = Stream(samples, threshold: threshold, hysteresis: hysteresis)
        while let edge = stream.next() { accept(edge.time, edge.rising) }
    }
}
