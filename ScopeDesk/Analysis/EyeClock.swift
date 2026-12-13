import Foundation

/// Recover a constant NRZ unit interval from integer runs. This models a
/// fitted time grid over the selected record, not an instrument's CDR loop.
struct EyeClock: Sendable {
    let width: Double
    let origin: Double
    let lock: Double
    let automatic: Bool
    let singleRun: Bool

    static func recover(_ edges: [Double], samples: Int, requested: Double?, levels: SignalLevels,
                        notes: inout [String]) -> EyeClock? {
        guard edges.count >= 8, let first = edges.first else {
            notes.append("中点交越不足 8 个，无法建立眼图")
            return nil
        }
        let width: Double
        if let requested {
            width = requested
        } else {
            guard levels.fractionNearRails >= 0.60 || levels.manual else {
                notes.append("无法确认 NRZ 双电平，请检查输入并手动设置码率或每位点数")
                return nil
            }
            guard let estimate = estimatePeriod(edges) else {
                notes.append("无法从跳变间隔估计稳定的码元周期，请指定码率或每位点数")
                return nil
            }
            width = estimate
        }
        guard width.isFinite, width >= 4 else {
            notes.append("每位不足 4 点，眼图和抖动不可用")
            return nil
        }
        guard Double(samples) / width >= 16 else {
            notes.append("选区不足 16 UI，扩大选区后再查看眼图")
            return nil
        }
        // Fit phase on the circle. An edge just before the nominal first
        // crossing and one just after it must fall in the same cluster.
        var cosine = 0.0, sine = 0.0, previous = first, multiples = 0
        for edge in edges {
            let phase = (edge - first) / width
            let radians = 2 * Double.pi * (phase - phase.rounded())
            cosine += cos(radians); sine += sin(radians)
            if edge - previous > 1.5 * width { multiples += 1 }
            previous = edge
        }
        let lock = hypot(cosine, sine) / Double(edges.count)
        guard lock.isFinite, lock >= 0.45 else {
            notes.append("跳变相位分散，无法锁定眼图，请核对码率或缩短选区")
            return nil
        }
        if requested == nil && multiples == 0 {
            notes.append("跳变间隔单一，估计码率可能为实际码率的分频")
        }
        if width < 10 { notes.append("每位少于 10 点，掩模命中和抖动受采样分辨率限制") }
        if lock < 0.8 { notes.append("相位集中度较低，眼宽和抖动仅供参考") }
        let phase = first + atan2(sine, cosine) / (2 * .pi) * width
        return EyeClock(width: width, origin: phase, lock: min(1, lock),
                        automatic: requested == nil, singleRun: multiples == 0)
    }

    private static func estimatePeriod(_ edges: [Double]) -> Double? {
        // Find the largest interval compatible with most of the observed
        // runs. Multiple quantiles tolerate a few short spurious pulses.
        let size = min(4096, edges.count - 1)
        var gaps = [Double]()
        gaps.reserveCapacity(size)
        for k in 0..<size {
            let i = 1 + k * (edges.count - 1) / size
            gaps.append(edges[i] - edges[i - 1])
        }
        gaps.sort()
        var best = 0.0
        for k in [size / 10, size / 3, size / 2] {
            for divisor in 1...16 {
                var width = gaps[k] / Double(divisor)
                if width < 3.4 || width < best * 0.80 { break }
                for _ in 0..<3 {
                    var xy = 0.0, xx = 0.0
                    for gap in gaps {
                        let q = gap / width, n = q.rounded()
                        if n >= 1 && n <= 256 && abs(q - n) <= 0.23 {
                            xy += gap * n
                            xx += n * n
                        }
                    }
                    if xx == 0 { break }
                    width = xy / xx
                }
                if width <= best || width < 3.8 { continue }
                var good = 0
                for gap in gaps {
                    let q = gap / width
                    if q > 0.5 && abs(q - q.rounded()) <= 0.20 { good += 1 }
                }
                if good * 10 >= 9 * size { best = width }
            }
        }
        guard best > 0 else { return nil }
        // Refine the period against cumulative integer run lengths. Use a
        // centered regression so nonzero gate origins cannot bias the fit.
        var count = 0.0, meanX = 0.0, meanY = 0.0, xx = 0.0, xy = 0.0
        var previous = edges[0], bit = 0.0
        for edge in edges {
            let distance = (edge - previous) / best
            // Leave off-grid glitches out of the reference grid only.
            // They remain in the TIE and mask statistics.
            if abs(distance - distance.rounded()) > 0.30 { continue }
            bit += distance.rounded()
            previous = edge
            count += 1
            let dx = bit - meanX
            meanX += dx / count
            meanY += (edge - meanY) / count
            xx += dx * (bit - meanX)
            xy += dx * (edge - meanY)
        }
        guard xx > 0 && count >= 0.7 * Double(edges.count) else { return nil }
        let refined = xy / xx
        return refined.isFinite && abs(refined - best) < best * 0.1 ? refined : nil
    }
}
