import Foundation

/// Exact, sample-aligned viewport. Positions are always local to the current frame.
struct ScopeViewport: Equatable {
    private(set) var bounds: Range<Int>
    private(set) var range: Range<Int>

    init(_ bounds: Range<Int>) {
        precondition(!bounds.isEmpty && bounds.lowerBound >= 0)
        self.bounds = bounds
        range = bounds
    }

    var zoom: Double { Double(bounds.count) / Double(range.count) }
    var travel: Int { bounds.count - range.count }
    var position: Double {
        travel == 0 ? 0 : Double(range.lowerBound - bounds.lowerBound) / Double(travel)
    }

    func index(at fraction: Double) -> Int {
        let u = fraction.isFinite ? min(1, max(0, fraction)) : 0
        return range.lowerBound + Int((Double(range.count - 1) * u).rounded())
    }

    mutating func set(first: Int, count: Int) {
        let n = min(bounds.count, max(1, count))
        let i = min(bounds.upperBound - n, max(first, bounds.lowerBound))
        range = i..<(i + n)
    }

    mutating func pan(to fraction: Double) {
        guard fraction.isFinite else { return }
        set(first: bounds.lowerBound + Int((Double(travel) * min(1, max(0, fraction))).rounded()),
            count: range.count)
    }

    mutating func magnify(_ factor: Double, anchor: Double = 0.5) {
        guard factor.isFinite, factor > 0, anchor.isFinite else { return }
        let u = min(1, max(0, anchor))
        let n = Int(max(1, min(Double(bounds.count), (Double(range.count) / factor).rounded())))
        set(first: index(at: u) - Int((Double(n - 1) * u).rounded()), count: n)
    }
}

/// Keep the *positions* of the extrema. A min/max pair alone would reverse
/// a falling edge. A compact tree over 32-sample tiles allows arbitrary pans
/// and repeated MCP envelope requests without rescanning a long acquisition.
struct PeakIndex: Sendable {
    struct Pair: Equatable, Sendable {
        var low: Int
        var high: Int
        var first: Int { min(low, high) }
        var last: Int { max(low, high) }

        mutating func include(_ next: Pair, in samples: [Double]) {
            if samples[next.low] < samples[low] || (samples[next.low] == samples[low] && next.low < low) {
                low = next.low
            }
            if samples[next.high] > samples[high] || (samples[next.high] == samples[high] && next.high < high) {
                high = next.high
            }
        }
    }

    private static let tile = 32
    let samples: [Double]
    private let tree: [Pair]
    private let base: Int

    init(_ samples: [Double]) {
        precondition(!samples.isEmpty)
        self.samples = samples
        let tile = Self.tile
        let base = (samples.count + tile - 1) / tile
        self.base = base
        var tree = [Pair](repeating: Pair(low: 0, high: 0), count: 2 * base)
        for k in 0..<base {
            let lo = k * tile
            tree[base + k] = Self.scan(samples, lo..<min(lo + tile, samples.count))
        }
        for k in (1..<base).reversed() {
            var pair = tree[2 * k]
            pair.include(tree[2 * k + 1], in: samples)
            tree[k] = pair
        }
        self.tree = tree
    }

    private static func scan(_ samples: [Double], _ range: Range<Int>) -> Pair {
        var low = range.lowerBound, high = low
        for i in range {
            if samples[i] < samples[low] { low = i }
            if samples[i] > samples[high] { high = i }
        }
        return Pair(low: low, high: high)
    }

    func extrema(_ range: Range<Int>) -> Pair {
        precondition(!range.isEmpty && range.lowerBound >= 0 && range.upperBound <= samples.count)
        if range.count == samples.count { return tree[1] }
        let tile = Self.tile
        let start = (range.lowerBound + tile - 1) / tile, end = range.upperBound / tile
        if start >= end { return Self.scan(samples, range) }
        var result = Pair(low: range.lowerBound, high: range.lowerBound)
        if start * tile > range.lowerBound {
            result.include(Self.scan(samples, range.lowerBound..<(start * tile)), in: samples)
        }
        if end * tile < range.upperBound {
            result.include(Self.scan(samples, (end * tile)..<range.upperBound), in: samples)
        }
        var l = base + start, r = base + end
        while l < r {
            if l & 1 == 1 { result.include(tree[l], in: samples); l += 1 }
            if r & 1 == 1 { r -= 1; result.include(tree[r], in: samples) }
            l >>= 1
            r >>= 1
        }
        return result
    }

    func envelope(_ range: Range<Int>, bins: Int) -> [Pair] {
        let n = min(range.count, max(1, bins))
        return (0..<n).map { k in
            let start = range.lowerBound + k * range.count / n
            let end = range.lowerBound + (k + 1) * range.count / n
            return extrema(start..<end)
        }
    }
}

/// Retain sub-sample motion across high-resolution scroll events.
struct ScopePan {
    private var previous: ScopeViewport?
    private var remainder = 0.0

    mutating func move(_ view: inout ScopeViewport, deltaX: Double, width: Double) {
        guard width > 0, width.isFinite, deltaX.isFinite, view.travel > 0 else { return }
        if previous != view { remainder = 0 }
        let samples = remainder - min(1, max(-1, deltaX / width)) * Double(view.range.count)
        let step = Int(samples)
        view.set(first: view.range.lowerBound + step, count: view.range.count)
        remainder = samples - Double(step)
        if (samples < 0 && view.range.lowerBound == view.bounds.lowerBound) ||
           (samples > 0 && view.range.upperBound == view.bounds.upperBound) {
            remainder = 0
        }
        previous = view
    }
}
