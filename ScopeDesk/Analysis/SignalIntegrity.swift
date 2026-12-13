import Foundation

struct IntegritySettings: Codable, Equatable, Sendable {
    var low: Double?
    var high: Double?
    var bitRateHz: Double?
    var uiSamples: Double?
    var maskWidthUI: Double = 0.4
    var maskHeight: Double = 0.4
}

struct TransitionStatistics: Encodable, Sendable {
    let durationSamples, durationS: SignalStatistic?
    let slewPerSecond: SignalStatistic?
    let unresolved: Int
    let fastestSample: Int?
}

struct IntegrityReport: Encodable, Sendable {
    let settings: IntegritySettings
    let levels: SignalLevels
    let swing: Double
    let overshootPercent, undershootPercent: Double
    let nearLow, nearHigh: SignalStatistic?
    let rising, falling: TransitionStatistics
    let crossings: Int
    let incompleteEdges: Int
    let eye: EyeReport?
    let timing: TimingAnalysis?
    let warnings: [String]
}

/// The raster is optional and intentionally excluded from the normal report.
/// Edges, noise, TIE and mask tests never depend on display interpolation.
struct SignalIntegrity: Sendable {
    let report: IntegrityReport
    let grid: EyeDensity?

    /// Stream all contiguous mask violations synchronously, independently of the requested page.
    init(_ samples: ArraySlice<Double>, intervalS: Double?, settings: IntegritySettings = .init(),
         offset: Int = 0, limit: Int = 0, side: Int = 0, interpolate: Bool = false,
         timing: TimingRequest? = nil,
         consumer: ((MaskViolation) -> Void)? = nil) throws {
        guard (0...Waveform.maxSamples).contains(offset), (0...128).contains(limit),
              side == 0 || (8...512).contains(side),
              settings.maskWidthUI > 0, settings.maskWidthUI <= 1,
              settings.maskHeight > 0, settings.maskHeight <= 1 else {
            throw ScopeError(L("Invalid eye page, grid or mask. Mask width and height must be greater than 0 and at most 1."))
        }
        var requested = settings.uiSamples
        if let rate = settings.bitRateHz {
            guard requested == nil, let dt = intervalS, rate.isFinite, rate > 0 else {
                throw ScopeError(L("Setting the bit rate requires a known timebase. Specify either the bit rate or samples per bit."))
            }
            requested = (1 / dt) / rate
        }
        if let width = requested, !width.isFinite || width <= 0 {
            throw ScopeError(L("Samples per bit must be positive and finite."))
        }
        let levels = try SignalLevels(samples, intervalS: intervalS, low: settings.low, high: settings.high)
        var notes = [String]()
        if intervalS == nil { notes.append(L("Unknown timebase. Time and jitter are in samples or UI.")) }
        if levels.fractionNearRails < 0.60 {
            notes.append(L("The two levels are unclear. Check the reference levels and selection."))
        }

        let metrics = IntegrityEdges(samples, levels: levels)
        var edges = [Double]()
        var firstRising = false
        SignalCrossings.scan(samples, threshold: levels.middle, hysteresis: levels.swing * 0.05) { t, rising in
            if edges.isEmpty { firstRising = rising }
            edges.append(t)
        }
        let unresolved = metrics.rise.unresolved + metrics.fall.unresolved
        let incomplete = max(0, edges.count - metrics.rise.duration.count - metrics.fall.duration.count - unresolved)
        if unresolved > 0 {
            notes.append(L("Excluded 10%–90% edges shorter than two samples ({0}) from edge time and slew rate measurements.", unresolved))
        }
        if incomplete > 0 { notes.append(L("Midpoint crossings without a complete 10%–90% edge ({0}).", incomplete)) }
        let up = max(0, (levels.maximum - levels.high) / levels.swing) * 100
        let down = max(0, (levels.low - levels.minimum) / levels.swing) * 100
        guard up.isFinite && down.isFinite else { throw ScopeError(L("The reference levels are too close together.")) }

        let eye: EyeReport?
        if let clock = EyeClock.recover(edges, samples: samples.count, requested: requested, levels: levels, notes: &notes) {
            let measurement = EyeMeasurement(samples, intervalS: intervalS, levels: levels, settings: settings,
                                             clock: clock, edges: edges, offset: offset, limit: limit, side: side,
                                             interpolate: interpolate, notes: &notes, consumer: consumer)
            eye = measurement.report
            grid = measurement.grid
        } else {
            eye = nil
            grid = nil
        }
        let trace: TimingAnalysis?
        if let timing, let eye {
            trace = try TimingAnalysis(edges: edges, firstRising: firstRising, range: samples.indices,
                                       eye: eye, request: timing)
        } else { trace = nil }
        report = IntegrityReport(settings: settings, levels: levels, swing: levels.swing,
                                 overshootPercent: up, undershootPercent: down,
                                 nearLow: metrics.low.summary(), nearHigh: metrics.high.summary(),
                                 rising: metrics.rise.result(intervalS), falling: metrics.fall.result(intervalS),
                                 crossings: edges.count, incompleteEdges: incomplete, eye: eye, timing: trace, warnings: notes)
    }
}

private struct EdgeStats {
    var duration = SignalMoments(), slew = SignalMoments()
    var unresolved = 0
    var fastest: (Double, Int)?

    mutating func add(_ first: Double, _ last: Double, _ change: Double) {
        let elapsed = last - first
        guard elapsed >= 2 - 1e-9 else { unresolved += 1; return }
        if elapsed < fastest?.0 ?? .infinity { fastest = (elapsed, Int(first.rounded(.down))) }
        duration.add(elapsed)
        slew.add(change / elapsed)
    }

    func result(_ dt: Double?) -> TransitionStatistics {
        TransitionStatistics(durationSamples: duration.summary(), durationS: dt.flatMap { duration.summary(scale: $0) },
                             slewPerSecond: dt.flatMap { slew.summary(scale: 1 / $0) },
                             unresolved: unresolved, fastestSample: fastest?.1)
    }
}

private struct IntegrityEdges {
    var rise = EdgeStats(), fall = EdgeStats()
    var low = SignalMoments(), high = SignalMoments()

    init(_ x: ArraySlice<Double>, levels: SignalLevels) {
        let span = levels.swing
        let lower = levels.low + 0.10 * span, upper = levels.high - 0.10 * span
        var rising: Double?, falling: Double?
        guard var old = x.first else { return }
        var lastLow = false, lastHigh = false
        for i in x.indices {
            let v = x[i]
            let onLow = abs(v - levels.low) <= span * 0.10
            let onHigh = abs(v - levels.high) <= span * 0.10
            // Use the interior of plateaus, leaving transitions out of
            // this local noise estimate. The eye has its own center gates.
            if i + 1 < x.endIndex {
                if lastLow && onLow && abs(x[i+1] - levels.low) <= span * 0.10 { low.add(v) }
                if lastHigh && onHigh && abs(x[i+1] - levels.high) <= span * 0.10 { high.add(v) }
            }
            lastLow = onLow; lastHigh = onHigh
            if old <= lower && v > lower { rising = Double(i - 1) + (lower - old) / (v - old) }
            if old >= upper && v < upper { falling = Double(i - 1) + (upper - old) / (v - old) }
            if v >= upper {
                if let first = rising, old < upper {
                    rise.add(first, Double(i - 1) + (upper - old) / (v - old), 0.80 * span)
                }
                rising = nil; falling = nil
            } else if v <= lower {
                if let first = falling, old > lower {
                    fall.add(first, Double(i - 1) + (lower - old) / (v - old), 0.80 * span)
                }
                rising = nil; falling = nil
            }
            old = v
        }
    }
}
