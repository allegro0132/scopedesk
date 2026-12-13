import Foundation

/// Align a bounded sample of transitions at their interpolated 50% crossings.
/// This plot is illustrative. Edge measurements are made on the complete
/// record before interpolation or selection for display.
struct EdgeProfile: Sendable {
    let radius: Double
    let rising, falling: [SignalStatistic]
    var count: Int { (rising.first?.count ?? 0) + (falling.first?.count ?? 0) }

    init(_ x: ArraySlice<Double>, report: IntegrityReport) {
        let duration = max(report.rising.durationSamples?.mean ?? 0, report.falling.durationSamples?.mean ?? 0)
        let spacing = Double(x.count) / Double(max(1, report.crossings))
        let span = min(max(1, Double(x.count - 1) * 0.48),
                       report.eye.map { 0.48 * $0.uiSamples } ?? max(2, min(0.7 * spacing, max(8, 2 * duration))))
        let bins = 241
        var up = [SignalMoments](repeating: .init(), count: bins)
        var down = up
        var upCount = 0, downCount = 0
        let step = max(1, (report.crossings + 511) / 512)
        SignalCrossings.scan(x, threshold: report.levels.middle, hysteresis: report.swing * 0.05) { edge, rise in
            guard edge - span >= Double(x.startIndex), edge + span <= Double(x.endIndex - 1) else { return }
            let n = rise ? upCount : downCount
            if rise { upCount += 1 } else { downCount += 1 }
            guard n % step == 0 else { return }
            for k in 0..<bins {
                let t = edge + span * (2 * Double(k) / Double(bins - 1) - 1)
                let i = min(x.endIndex - 2, max(x.startIndex, Int(floor(t))))
                let v = x[i] + (x[i + 1] - x[i]) * (t - Double(i))
                if rise { up[k].add(v) } else { down[k].add(v) }
            }
        }
        radius = span
        rising = up.compactMap { $0.summary() }
        falling = down.compactMap { $0.summary() }
    }
}
