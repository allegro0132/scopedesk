import Foundation

/// Immutable data shared by the trace renderer and the agent's range queries.
struct IndexedFrame: Sendable {
    let frame: ScopeFrame
    let indices: [String: PeakIndex]

    init(_ frame: ScopeFrame) {
        self.frame = frame
        indices = frame.values.mapValues(PeakIndex.init)
    }

    var sampleCost: Int { frame.count * frame.channels.count }
}

extension TraceMath {
    var needsClock: Bool {
        switch self {
        case .lowPass, .highPass, .derivative, .integral: return true
        default: return false
        }
    }
}

extension ScopeFrame {
    /// Cross-record operations align selected samples by index, never by
    /// presumed hardware synchronization. Allow CSV roundoff in the clock.
    func matchesGrid(of other: ScopeFrame) -> Bool {
        guard unit == other.unit else { return false }
        if let a = intervalS, let b = other.intervalS {
            let base = 1e-12 * max(a, b)
            if abs(a - b) <= base { return true }
            // Decimal CSV timestamps are converted to Double before deriving
            // the interval from the two endpoints. Large time origins can
            // round adjacent pages in opposite directions.
            func uncertainty(_ frame: ScopeFrame) -> Double {
                guard frame.metadata.format == "csv", let start = frame.startS, let dt = frame.intervalS else { return 0 }
                let steps = Double(max(1, frame.count - 1))
                return 2 * max(start.ulp, (start + steps * dt).ulp) / steps
            }
            let driftLimit = min(a, b) * min(1e-5, 0.125 / Double(max(count, other.count)))
            return abs(a - b) <= min(driftLimit, uncertainty(self) + uncertainty(other))
        }
        return intervalS == nil && other.intervalS == nil
    }

    func pairedSamples(_ channel: String, first: Int, length: Int, with primary: ScopeFrame) throws -> ArraySlice<Double> {
        guard matchesGrid(of: primary) else { throw ScopeError(L("Both frames must have the same unit and sample interval. A frame with an unknown timebase can only be compared with another such frame.")) }
        guard first >= 0, length > 0, first <= count - length else { throw ScopeError(L("The second selection extends beyond the reference frame.")) }
        return try samples(channel, first..<(first + length))
    }

    func samples(_ channel: String, _ range: Range<Int>) throws -> ArraySlice<Double> {
        guard let column = values[channel], !range.isEmpty,
              range.lowerBound >= 0, range.upperBound <= count else {
            throw ScopeError(L("Invalid channel or sample range. Available channels are {0}.", channels.joined(separator: ", ")))
        }
        return column[range]
    }

    func clock() throws -> Double {
        guard let intervalS else {
            throw ScopeError(L("This record has no timebase. Only sample-based analysis is available."))
        }
        return intervalS
    }

    func math(_ operation: TraceMath, on channel: String, with other: String? = nil,
              range: Range<Int>, width: Int = 5, cutoffHz: Double? = nil,
              reference: ScopeFrame? = nil, otherFirst: Int? = nil) throws -> ScopeFrame {
        if operation.needsClock { _ = try clock() }
        guard operation.needsSecond == (other != nil), other != nil || reference == nil && otherFirst == nil else {
            throw ScopeError(L("The number of input channels does not match the operation."))
        }
        let x = try samples(channel, range)
        let start = otherFirst ?? range.lowerBound
        let partner = reference ?? self
        let y = try other.map { try partner.pairedSamples($0, first: start, length: x.count, with: self) }
        let result = try ScopeDSP.math(operation, x, y, intervalS: intervalS ?? 1,
                                       width: width, cutoffHz: cutoffHz)
        var info = metadata
        if let source = try ddcMapping(in: range) {
            // M is a new real-valued signal on the primary input's grid.
            // The old complex phase, mixer gain and passband no longer apply.
            info.details = ["ddcProjection": "real", "trimLeft": "0", "trimRight": "0"]
            info.details["centerHz"] = metadata.details["centerHz"]
            info.details["sourceIntervalS"] = metadata.details["sourceIntervalS"]
            DDCMapping(sourceFirst: source.sourceFirst, sourceStride: source.sourceStride,
                       sourceDelaySamples: source.sourceDelaySamples, inputFirst: range.lowerBound,
                       inputSourceFirst: first + range.lowerBound, inputStride: 1,
                       rangeFirst: range.lowerBound, rangeCount: range.count).store(in: &info)
        }
        info.details["inputFormat"] = info.format
        info.format = "math"
        info.details["operation"] = operation.rawValue
        info.details["channel"] = channel
        info.details["other"] = other
        info.details["otherSource"] = other.map { _ in partner.source }
        info.details["otherRecord"] = other.map { _ in String(partner.metadata.record) }
        info.details["otherSourceFirst"] = other.map { _ in String(partner.first + start) }
        info.details["otherStartS"] = other.flatMap { _ in partner.time(start) }.map { String($0) }
        info.details["width"] = operation == .movingAverage ? String(width) : nil
        info.details["cutoffHz"] = cutoffHz.map { String($0) }
        let unit = operation.unit(unit)
        guard unit.utf8.count <= 32 else { throw ScopeError(L("The derived channel unit is too long.")) }
        let time = shiftedStart(range.lowerBound, into: &info)
        return try ScopeFrame(channels: ["M"], values: ["M": result], unit: unit,
                              startS: time, intervalS: intervalS, source: source,
                              first: first + range.lowerBound, metadata: info)
    }
}
