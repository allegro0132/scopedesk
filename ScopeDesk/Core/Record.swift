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
    func samples(_ channel: String, _ range: Range<Int>) throws -> ArraySlice<Double> {
        guard let column = values[channel], !range.isEmpty,
              range.lowerBound >= 0, range.upperBound <= count else {
            throw ScopeError("通道或样点范围无效，可选通道为 " + channels.joined(separator: ", "))
        }
        return column[range]
    }

    func clock() throws -> Double {
        guard let intervalS else {
            throw ScopeError("该记录的时基未知，仅支持按样点分析")
        }
        return intervalS
    }

    func math(_ operation: TraceMath, on channel: String, with other: String? = nil,
              range: Range<Int>, width: Int = 5, cutoffHz: Double? = nil) throws -> ScopeFrame {
        if operation.needsClock { _ = try clock() }
        let x = try samples(channel, range)
        let y = try other.map { try samples($0, range) }
        let result = try ScopeDSP.math(operation, x, y, intervalS: intervalS ?? 1,
                                       width: width, cutoffHz: cutoffHz)
        var info = metadata
        info.details["inputFormat"] = info.format
        info.format = "math"
        info.details["operation"] = operation.rawValue
        info.details["channel"] = channel
        info.details["other"] = other
        info.details["width"] = operation == .movingAverage ? String(width) : nil
        info.details["cutoffHz"] = cutoffHz.map { String($0) }
        let unit = operation.unit(unit)
        guard unit.utf8.count <= 32 else { throw ScopeError("派生通道单位过长") }
        return try ScopeFrame(channels: ["M"], values: ["M": result], unit: unit,
                              startS: time(range.lowerBound), intervalS: intervalS, source: source,
                              first: first + range.lowerBound, metadata: info)
    }
}
