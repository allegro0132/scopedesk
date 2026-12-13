/// Shared automatic level estimator for logic, PWM and eye measurements.
/// Inputs are finite and amplitude-bounded by ScopeFrame or ScopeDSP.Bounds.
/// Keep the full trace untouched, including any spikes outside the fit.
struct PlateauHistogram {
    private struct Bin {
        var count = 0
        var mean = 0.0
        var low = Double.infinity
        var high = -Double.infinity

        mutating func add(_ value: Double) {
            count += 1
            mean += (value - mean) / Double(count)
            low = min(low, value)
            high = max(high, value)
        }
    }

    private let bins: [Bin]
    let low, high: Double

    init(_ values: ArraySlice<Double>, low: Double, high: Double) {
        self.low = low
        self.high = high
        let size = 256
        let span = high - low
        var histogram = [Bin](repeating: .init(), count: size)
        for value in values where value >= low && value <= high {
            let index = min(size - 1, Int((value - low) / span * Double(size)))
            histogram[index].add(value)
        }
        bins = histogram
    }

    /// A single spike can put both rails in the same half (or even bin)
    /// of the raw range. Re-bin only if the sparse tails stretch the span
    /// substantially AND the interior has two well-supported plateaus.
    func fitted(to values: ArraySlice<Double>) -> Self {
        let trim = min(128, values.count / 128)
        guard trim > 0, bins[0].count <= trim || bins[bins.count - 1].count <= trim else { return self }
        var left = 0, right = bins.count - 1, below = 0, above = 0
        while below + bins[left].count <= trim { below += bins[left].count; left += 1 }
        while above + bins[right].count <= trim { above += bins[right].count; right -= 1 }
        let lo = bins[left].low, hi = bins[right].high
        guard hi > lo, (hi - lo) * 1.5 < high - low else { return self }
        let candidate = Self(values, low: lo, high: hi)
        let width = candidate.bins.count / 8
        let lower = candidate.bins.prefix(width).reduce(0) { $0 + $1.count }
        let upper = candidate.bins.suffix(width).reduce(0) { $0 + $1.count }
        guard min(lower, upper) > trim, (lower + upper) * 5 >= values.count * 3 else { return self }
        return candidate
    }

    var plateaus: (Double, Double) {
        let half = bins.count / 2
        return (mode(0..<half), mode(half..<bins.count))
    }

    private func mode(_ range: Range<Int>) -> Double {
        func window(_ k: Int) -> Range<Int> {
            max(range.lowerBound, k - 3)..<min(range.upperBound, k + 4)
        }
        var peak = range.lowerBound, hits = 0
        for k in range {
            let count = window(k).reduce(0) { $0 + bins[$1].count }
            if count > hits { hits = count; peak = k }
        }
        var mean = 0.0, total = 0
        for k in window(peak) where bins[k].count > 0 {
            total += bins[k].count
            mean += (bins[k].mean - mean) * (Double(bins[k].count) / Double(total))
        }
        return mean
    }
}
