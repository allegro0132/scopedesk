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
        guard bounds.span > 0 else { throw ScopeError("信号为常量，没有可测量的电平变化") }
        let lower, upper: Double
        if let low, let high {
            let mid = low + (high - low) * 0.5
            guard low.isFinite, high.isFinite, low < high, (high - low).isFinite,
                  mid > minimum, mid < maximum, bounds.span / (high - low) < 1e6,
                  (high - low) / bounds.span < 1e6 else { throw ScopeError("参考电平应按升序设置，且信号须穿过电平中点") }
            lower = low; upper = high
            manual = true
        } else {
            guard low == nil && high == nil else { throw ScopeError("参考电平需要同时指定高电平和低电平") }
            let histogram = PlateauHistogram(samples, low: bounds.low, high: bounds.high)
            (lower, upper) = histogram.fitted(to: samples).plateaus
            manual = false
        }
        guard upper > lower, lower + 0.1 * (upper - lower) > lower,
              upper - 0.1 * (upper - lower) < upper else {
            throw ScopeError("无法分离两个电平，请指定参考电平或缩小测量范围")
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
    static func scan(_ samples: ArraySlice<Double>, threshold: Double, hysteresis: Double,
                     accept: (_ index: Double, _ rising: Bool) -> Void) {
        guard let first = samples.first else { return }
        let upper = threshold + hysteresis, lower = threshold - hysteresis
        var state: Bool? = first <= lower ? false : first >= upper ? true : nil
        var pending: Double?
        var previous = first
        for i in samples.indices.dropFirst() {
            let value = samples[i]
            defer { previous = value }
            guard let high = state else {
                if value <= lower { state = false } else if value >= upper { state = true }
                continue
            }
            if high ? value > threshold : value < threshold { pending = nil; continue }
            if pending == nil, value != previous {
                pending = Double(i - 1) + (threshold - previous) / (value - previous)
            }
            if let time = pending, high ? value <= lower : value >= upper {
                accept(time, !high)
                state = !high
                pending = nil
            }
        }
    }
}
