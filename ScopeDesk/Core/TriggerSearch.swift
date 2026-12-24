import Foundation

/// Settings are in samples and the input's own vertical unit. This permits
/// an index-domain search even when a device has not established its clock.
struct TriggerSearch: Codable, Equatable {
    enum Mode: String, Codable, CaseIterable { case rising, falling, positivePulse, negativePulse }
    var mode: Mode = .rising
    var level: Double = 0
    var hysteresis: Double = 0
    var holdoff: Int = 0
    var minimumWidth: Int = 1
    var maximumWidth: Int = Waveform.maxSamples
    var pretrigger: Int = 0
    var length: Int = 1
    var delay: Int = 0

    struct Match: Encodable, Equatable {
        let index: Int
        let width: Int?
        let first: Int
        let count: Int
        var range: Range<Int> { first..<(first + count) }
    }
    struct Result: Encodable {
        let total: Int
        let matches: [Match]
    }

    var pulse: Bool { mode == .positivePulse || mode == .negativePulse }
    var falling: Bool { mode == .falling || mode == .negativePulse }

    func resampled(ratio: Double, limit: Int) -> Self {
        func scaled(_ value: Int) -> Int {
            Int(min(Double(Waveform.maxSamples), max(0, Double(value) * ratio)).rounded())
        }
        var result = self
        result.length = min(max(1, limit - 2), max(2, scaled(length)))
        result.pretrigger = min(result.length - 1, scaled(pretrigger))
        result.delay = scaled(delay)
        result.holdoff = scaled(holdoff)
        result.minimumWidth = max(1, scaled(minimumWidth))
        result.maximumWidth = maximumWidth == Waveform.maxSamples ? maximumWidth : max(result.minimumWidth, scaled(maximumWidth))
        return result
    }

    /// The event lies at pretrigger - delay in a complete record.
    var position: Double {
        get {
            guard length > 1 else { return 0 }
            return min(1, max(0, (Double(pretrigger) - Double(delay)) / Double(length - 1)))
        }
        set {
            guard (1...Waveform.maxSamples).contains(length), newValue.isFinite else { return }
            delay = 0
            pretrigger = Int((min(1, max(0, newValue)) * Double(length - 1)).rounded())
        }
    }

    func validate(count: Int) throws {
        let limit = Waveform.maxSamples
        guard level.isFinite, hysteresis.isFinite, hysteresis >= 0,
              (level - hysteresis).isFinite, (level + hysteresis).isFinite,
              (0...limit).contains(holdoff), (1...limit).contains(minimumWidth),
              maximumWidth >= minimumWidth, maximumWidth <= limit,
              length > 0, length <= count, length <= limit, pretrigger >= 0, pretrigger < length,
              (0...limit).contains(delay) else {
            throw ScopeError(L("Trigger settings are out of range. Check the level, hysteresis, pulse width, record length, and pretrigger sample count."))
        }
    }

    /// Index of the first sample at or beyond the threshold. Pulses must
    /// also cross back, so incomplete pulses at either boundary are omitted.
    /// Records do not overlap. Holdoff is measured from the accepted edge.
    func find(_ samples: ArraySlice<Double>, offset: Int = 0, limit: Int = 512) throws -> Result {
        try validate(count: samples.count)
        guard (0...Waveform.maxSamples).contains(offset), (1...4096).contains(limit) else {
            throw ScopeError(L("Invalid event page range."))
        }
        let slope: Slope = falling ? .falling : .rising
        let kind: TriggerMode = hysteresis == 0 ? .edge : .hysteresis
        var leading = EdgeDetector(Trigger(mode: kind, slope: slope, levelV: level, hysteresisV: hysteresis))
        var trailing = EdgeDetector(Trigger(mode: kind, slope: falling ? .rising : .falling,
                                            levelV: level, hysteresisV: hysteresis))
        var matches = [Match]()
        var total = 0
        var next = samples.startIndex
        var open: Int?
        func accept(_ index: Int, width: Int?) {
            let first = index + delay - pretrigger
            guard index >= next, first >= samples.startIndex, first + length <= samples.endIndex else { return }
            if total >= offset && matches.count < limit {
                matches.append(Match(index: index, width: width, first: first, count: length))
            }
            total += 1
            next = index + max(length, holdoff)
        }
        let searchPulse = pulse
        for i in samples.indices {
            let above = leading.push(samples[i])
            if !searchPulse {
                if above { accept(i, width: nil) }
            } else {
                let below = trailing.push(samples[i])
                if above { open = i }
                if below, let start = open {
                    let width = i - start
                    if (minimumWidth...maximumWidth).contains(width) { accept(start, width: width) }
                    open = nil
                }
            }
        }
        return Result(total: total, matches: matches)
    }
}
