import Foundation

struct TraceComparison: Encodable, Sendable {
    let count: Int
    let rmsDifference: Double
    let correlation, bestCorrelation: Double?
    /// Positive lag compares x[i] with y[i + lag] (y arrived later).
    let lagSamples: Int?
    let lagS: Double?
}

extension ScopeDSP {
    static func compare(_ x: ArraySlice<Double>, _ y: ArraySlice<Double>,
                        intervalS: Double, maxLag: Int = 0) throws -> TraceComparison {
        guard x.count == y.count, (0...32_768).contains(maxLag) else {
            throw ScopeError(L("Select two equal-length ranges and a maximum lag of 0–32,768 samples."))
        }
        let bx = try Bounds(x, intervalS: intervalS)
        let by = try Bounds(y, intervalS: intervalS)
        let n = x.count
        let lagLimit = min(maxLag, n / 2, max(0, n - 2))
        let cx = Center(x, bx), cy = Center(y, by)
        let sx = bx.span, sy = by.span
        // Normalize before computing products. Even tiny signals can have
        // well-defined correlation when both unscaled energies underflow.
        func a(_ i: Int) -> Double { cx.residual(x[x.startIndex + i]) / sx }
        func b(_ i: Int) -> Double { cy.residual(y[y.startIndex + i]) / sy }
        var totals = Moments()
        var dot = Sum()
        var scale = 0.0, sumSquares = 0.0
        for i in 0..<n {
            let d = abs(x[x.startIndex + i] - y[y.startIndex + i])
            if d > scale {
                let ratio = scale / d
                sumSquares = 1 + sumSquares * ratio * ratio
                scale = d
            } else if d > 0 {
                let ratio = d / scale
                sumSquares += ratio * ratio
            }
            if sx > 0 && sy > 0 {
                let u = a(i), v = b(i)
                totals.include(u, v)
                dot.add(u * v)
            }
        }
        let difference = scale * sqrt(sumSquares / Double(n))
        guard let zero = totals.pearson(dot.value, n) else {
            return TraceComparison(count: n, rmsDifference: difference, correlation: nil,
                                   bestCorrelation: nil, lagSamples: nil, lagS: nil)
        }
        // Direct products for a few lags; a packed real-pair FFT bounds
        // the cost of wide searches, including on the longest recordings.
        let products = lagLimit > 4 ? try crossProducts(a, b, count: n, radius: lagLimit) : nil
        func product(_ lag: Int) -> Double {
            if let products {
                let k = lag >= 0 ? lag : products.count + lag
                return products[k] / Double(products.count)
            }
            var sum = Sum()
            for i in max(0, -lag)..<min(n, n - lag) { sum.add(a(i) * b(i + lag)) }
            return sum.value
        }
        var best = zero, bestLag = 0
        var positive = totals, negative = totals
        let floorX = totals.xx.value * 1e-12, floorY = totals.yy.value * 1e-12
        func consider(_ sums: Moments, _ lag: Int) {
            if let r = sums.pearson(product(lag), n - abs(lag), floorX, floorY),
               r > best + 1e-12 {
                best = r
                bestLag = lag
            }
        }
        for i in 0..<lagLimit {
            // At increasing lags, exactly one value leaves each end.
            positive.include(a(n - 1 - i), b(i), sign: -1)
            negative.include(a(i), b(n - 1 - i), sign: -1)
            consider(positive, i + 1)
            consider(negative, -(i + 1))
        }
        return TraceComparison(count: n, rmsDifference: difference, correlation: zero,
                               bestCorrelation: best, lagSamples: bestLag, lagS: Double(bestLag) * intervalS)
    }

    private struct Moments {
        var x = Sum(), y = Sum(), xx = Sum(), yy = Sum()

        mutating func include(_ a: Double, _ b: Double, sign: Double = 1) {
            x.add(sign * a)
            y.add(sign * b)
            xx.add(sign * a * a)
            yy.add(sign * b * b)
        }

        /// Re-center over the actual overlap. An effectively flat overlap
        /// has no usable Pearson coefficient, even if the full record varies.
        func pearson(_ dot: Double, _ count: Int, _ floorX: Double = 0, _ floorY: Double = 0) -> Double? {
            let n = Double(count)
            let ex = xx.value - x.value * x.value / n
            let ey = yy.value - y.value * y.value / n
            guard ex > floorX, ey > floorY else { return nil }
            let value = (dot - x.value * y.value / n) / sqrt(ex * ey)
            return max(-1, min(1, value))
        }
    }

    private static func crossProducts(_ a: (Int) -> Double, _ b: (Int) -> Double,
                                      count: Int, radius: Int) throws -> [Double] {
        // Padding by the maximum requested lag prevents circular wraparound
        // anywhere in the searched interval.
        var fft = FFT(atLeast: count + radius)
        for i in 0..<count {
            fft.real[i] = a(i)
            fft.imag[i] = b(i)
        }
        try fft.transform()
        let size = fft.real.count
        for k in 0...(size / 2) {
            // Z = FFT(a + ib). Recover A and B from Z[k] and conj(Z[-k]),
            // then write conj(A) * B and its Hermitian counterpart.
            let j = k == 0 ? 0 : size - k
            let xr = (fft.real[k] + fft.real[j]) * 0.5
            let xi = (fft.imag[k] - fft.imag[j]) * 0.5
            let yr = (fft.imag[k] + fft.imag[j]) * 0.5
            let yi = (fft.real[j] - fft.real[k]) * 0.5
            let re = xr * yr + xi * yi
            let im = xr * yi - xi * yr
            fft.real[k] = re
            fft.real[j] = re
            fft.imag[k] = im
            fft.imag[j] = -im
        }
        try fft.transform(inverse: true)
        return fft.real
    }
}
