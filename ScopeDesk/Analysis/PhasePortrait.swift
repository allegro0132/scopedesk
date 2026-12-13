import Foundation

/// Sample occupancy, with X increasing across a row and Y increasing from
/// row zero. A presentation with a top-left origin flips the rows once.
struct PhasePortrait: Sendable {
    let side: Int
    let count: Int
    let density: [UInt32]
    let maxDensity: UInt32
    let occupiedBins: Int
    let correlation: Double?
    /// Signed Y phase minus X phase. Positive means Y leads X.
    let phaseDegrees: Double?
    let periodSamples: Double?
    let phaseFitR2: Double?

    init(x: ArraySlice<Double>, y: ArraySlice<Double>, side: Int = 384) throws {
        guard x.count == y.count, (2...1024).contains(side) else {
            throw ScopeError(L("XY requires two equal-length selections and 2–1,024 density bins per axis."))
        }
        let a = try Axis(x), b = try Axis(y)
        let n = Double(x.count)
        var bins = [UInt32](repeating: 0, count: side * side)
        var highest: UInt32 = 0, occupied = 0
        var horizontal = TraceFit(), vertical = TraceFit(), dot = ScopeDSP.Sum()
        for i in 0..<x.count {
            let u = a[i], v = b[i]
            let col = Int((0.5 + u / 1.18) * Double(side))
            let row = Int((0.5 + v / 1.18) * Double(side))
            let index = row * side + col
            if bins[index] == 0 { occupied += 1 }
            bins[index] += 1
            highest = max(highest, bins[index])
            horizontal.add(u, i)
            vertical.add(v, i)
            dot.add(u * v)
        }
        self.side = side
        count = x.count
        density = bins
        maxDensity = highest
        occupiedBins = occupied
        let xx = horizontal.energy(n), yy = vertical.energy(n)
        if xx > 0, yy > 0 {
            let xy = dot.value - horizontal.sum.value * vertical.sum.value / n
            correlation = min(1, max(-1, xy / sqrt(xx * yy)))
        } else { correlation = nil }

        let phase = Self.fit(a, b, horizontal, vertical)
        phaseDegrees = phase?.degrees
        periodSamples = phase?.period
        phaseFitR2 = phase?.quality
    }

    /// Work in coordinates centered on the midrange and normalized by the
    /// span. Subtract first to preserve a tiny ripple on a large DC offset.
    private struct Axis {
        let samples: ArraySlice<Double>
        let low, span: Double

        init(_ samples: ArraySlice<Double>) throws {
            let bounds = try ScopeDSP.Bounds(samples)
            self.samples = samples
            low = bounds.low
            span = bounds.span
        }

        subscript(_ index: Int) -> Double {
            span > 0 ? (samples[samples.startIndex + index] - low) / span - 0.5 : 0
        }
    }

    private struct TraceFit {
        var sum = ScopeDSP.Sum(), squares = ScopeDSP.Sum()
        private var previous = 0.0
        private var armed = false
        private var crossing: Double?
        private var hits = 0.0, mean = 0.0, covariance = 0.0

        func energy(_ n: Double) -> Double { squares.value - sum.value * sum.value / n }

        mutating func add(_ v: Double, _ i: Int) {
            sum.add(v)
            squares.add(v * v)
            defer { previous = v }
            if v <= -0.05 { armed = true; crossing = nil }
            if armed, previous < 0, v >= 0 {
                crossing = Double(i - 1) - previous / (v - previous)
            }
            if armed, v >= 0.05, let edge = crossing {
                // Regression of interpolated rising-crossing time against
                // cycle number, without retaining a list of all crossings.
                let delta = edge - mean
                covariance += (hits * 0.5) * delta
                hits += 1
                mean += delta / hits
                armed = false
                crossing = nil
            }
        }

        func frequency(_ axis: Axis) -> Double? {
            guard hits >= 2 else { return nil }
            let period = 12 * covariance / (hits * (hits * hits - 1))
            let n = axis.samples.count
            guard period >= 7.8, Double(n) >= 2.9 * period else { return nil }
            // On short records linear crossing interpolation can bias the
            // period of even a perfect sine. For lag h near a quarter cycle,
            // three successive first differences obey a+c = 2 cos(ωh)b.
            // This refinement is well conditioned and cancels the DC offset.
            let h = Int((period / 4).rounded())
            var product = ScopeDSP.Sum(), energy = ScopeDSP.Sum()
            for i in 0..<(n - 3 * h) {
                let m = axis[i + h], p = axis[i + 2 * h]
                let b = p - m
                product.add(b * ((m - axis[i]) + (axis[i + 3 * h] - p)))
                energy.add(b * b)
            }
            guard energy.value > 0 else { return nil }
            let c = product.value / (2 * energy.value)
            let coarse = 1 / period
            if abs(c) <= 1 {
                let refined = acos(c) / (2 * .pi * Double(h))
                // Noise biases the recurrence estimate. Over many cycles
                // the crossing regression has better long-term stability.
                if abs(refined - coarse) * Double(n) <= 0.005 { return refined }
            }
            return coarse
        }
    }

    /// Joint three-parameter least-squares fit for each channel at a common
    /// frequency. Include the constant term: the selected window need not
    /// include an integral number of periods.
    private static func fit(_ x: Axis, _ y: Axis, _ a: TraceFit, _ b: TraceFit)
        -> (degrees: Double, period: Double, quality: Double)? {
        let count = x.samples.count, n = Double(count)
        guard count >= 24, let fx = a.frequency(x), let fy = b.frequency(y),
              abs(fx - fy) * n <= 0.002 else { return nil }
        let f = (fx + fy) / 2
        guard f * n >= 3 - 1e-9, f <= 0.125 + 1e-12 else { return nil }
        let w = 2 * .pi * f, stepSin = sin(w), stepCos = cos(w)
        var s = 0.0, c = 1.0
        var sumSin = 0.0, sumCos = 0.0, ss = 0.0, cc = 0.0, sc = 0.0
        var xs = 0.0, xc = 0.0, ys = 0.0, yc = 0.0
        for i in 0..<count {
            if i & 1023 == 0 {
                s = sin(w * Double(i))
                c = cos(w * Double(i))
            }
            let u = x[i], v = y[i]
            sumSin += s
            sumCos += c
            ss += s * s
            cc += c * c
            sc += s * c
            xs += u * s
            xc += u * c
            ys += v * s
            yc += v * c
            (s, c) = (s * stepCos + c * stepSin, c * stepCos - s * stepSin)
        }
        ss -= sumSin * sumSin / n
        cc -= sumCos * sumCos / n
        sc -= sumSin * sumCos / n
        let determinant = ss * cc - sc * sc
        guard determinant > 0 else { return nil }
        func coefficients(_ trace: TraceFit, _ sinDot: Double, _ cosDot: Double)
            -> (sine: Double, cosine: Double, r2: Double) {
            let p = sinDot - trace.sum.value * sumSin / n
            let q = cosDot - trace.sum.value * sumCos / n
            let sine = (p * cc - q * sc) / determinant
            let cosine = (q * ss - p * sc) / determinant
            return (sine, cosine, (sine * p + cosine * q) / trace.energy(n))
        }
        let u = coefficients(a, xs, xc), v = coefficients(b, ys, yc)
        let quality = min(u.r2, v.r2)
        // Two close, clean tones can look like a fixed ellipse over a short
        // interval. Reject drift that stands out above the fit residual even
        // if the drift is below the absolute 0.002-cycle ceiling.
        let tolerance = max(1e-6, 0.25 * sqrt(max(0, 1 - quality)))
        guard quality >= 0.998, abs(fx - fy) * n <= tolerance else { return nil }
        let angle = atan2(u.sine * v.cosine - u.cosine * v.sine,
                          u.sine * v.sine + u.cosine * v.cosine) * 180 / .pi
        return (abs(angle + 180) < 1e-9 ? 180 : angle, 1 / f, min(1, quality))
    }
}
