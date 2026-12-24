import Foundation

/// A single measurement, expressed in the input's native units and sample clock.
/// No feedback loop: later adjustments belong to the operator.
struct ScopeAutoSetup: Sendable {
    let period: Double
    let narrowWidth: Double
    let center: Double
    let span: Double
    let band: Double
    let mode: TriggerSearch.Mode

    static func measure(_ x: [Double], resolution: Double = 0) -> Self? {
        guard x.count >= 32, x.count <= Waveform.maxSamples else { return nil }
        // Reject isolated extrema without losing the plateaus of narrow pulses.
        let ordered = x.sorted()
        let trim = max(1, x.count / 500)
        let low = ordered[trim], high = ordered[x.count - 1 - trim]
        let swing = high - low
        guard swing.isFinite, swing > 0, swing >= 6 * resolution else { return nil }
        let center = low + swing / 2
        let lower = center - swing * 0.2, upper = center + swing * 0.2
        var rises = [Int](), falls = [Int]()
        var risingSteps = [Double](), fallingSteps = [Double]()
        var state = 0, crossing = 0
        // Require excursions through both rails. Timestamp at the midpoint,
        // not at the later confirmation sample.
        for i in x.indices {
            let v = x[i]
            if i > 0, (v >= center) != (x[i-1] >= center) { crossing = i }
            if v >= upper && state != 1 {
                if state == -1 && crossing > 0 {
                    rises.append(crossing)
                    risingSteps.append(abs(x[crossing] - x[crossing-1]))
                }
                state = 1
            } else if v <= lower && state != -1 {
                if state == 1 && crossing > 0 {
                    falls.append(crossing)
                    fallingSteps.append(abs(x[crossing] - x[crossing-1]))
                }
                state = -1
            }
        }
        guard rises.count >= 3, falls.count >= 3 else { return nil }
        func median(_ a: [Double]) -> Double {
            let s = a.sorted()
            return (s[(s.count-1)/2] + s[s.count/2]) / 2
        }
        func intervals(_ edges: [Int]) -> [Double] {
            zip(edges.dropFirst(), edges).map { Double($0 - $1) }
        }
        let up = intervals(rises), down = intervals(falls)
        let period = median(up + down)
        guard period >= 8 else { return nil }
        let tolerance = max(1.5, period * 0.08)
        func stable(_ gaps: [Double]) -> Bool {
            gaps.filter { abs($0 - period) <= tolerance }.count * 5 >= gaps.count * 4
        }
        guard stable(up), stable(down) else { return nil }
        let afterRise = falls[0] < rises[0] ? falls.dropFirst() : falls[...]
        let widths = zip(afterRise, rises).map { Double($0 - $1) }
        let positive = median(widths)
        let narrow = min(positive, period - positive)
        guard narrow >= 2 else { return nil }
        let rise = median(risingSteps), fall = median(fallingSteps)
        let consistent = widths.filter { abs($0 - positive) <= max(2, narrow * 0.2) }.count
        let pulse = narrow < period * 0.2 && consistent * 5 >= widths.count * 4
        let type: TriggerSearch.Mode
        if pulse { type = positive < period / 2 ? .positivePulse : .negativePulse }
        else { type = fall > rise * 1.25 ? .falling : .rising }
        // Estimate rail noise from samples near the two plateaus. Limit its
        // influence on smooth waves, where the slope contributes to the spread.
        let rail = x.filter { $0 < lower || $0 > upper }
        let noise = median(rail.map { min(abs($0-low), abs($0-high)) })
        let band = min(swing * 0.18, max(swing * 0.04, 2 * resolution, noise * 2))
        return Self(period:period, narrowWidth:narrow, center:center, span:swing, band:band, mode:type)
    }

    func settings(limit: Int) -> TriggerSearch {
        let cycle = period
        let width = narrowWidth
        let length = min(max(1, limit), max(2, Int(min(Double(Waveform.maxSamples), cycle * 2.5).rounded())))
        var trigger = TriggerSearch(mode:mode, level:center, hysteresis:band,
                                    holdoff:min(Waveform.maxSamples, Int(cycle * 0.75)),
                                    pretrigger:length / 2, length:length)
        if trigger.pulse {
            trigger.minimumWidth = max(1, Int(width * 0.65))
            trigger.maximumWidth = min(Waveform.maxSamples, Int(ceil(width * 1.35)))
        }
        return trigger
    }

    func division(rows: Int) -> Double {
        let divisions = rows == 1 ? 8 : rows == 2 ? 4 : 2
        let target = span * 1.25 / Double(divisions)
        let base = pow(10, floor(log10(max(1e-280, target))))
        return ([1.0, 1.25, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10].first { $0 * base >= target } ?? 10) * base
    }
}
