import Foundation

/// A page in one record. Index 0 means source sample 'first', at 'startS'.
/// Never attach a fictitious sampling rate to a register or a DMA dump.
struct ScopeFrame: Sendable {
    static let laneNames = ["L0", "L1", "L2", "L3"]
    struct Metadata: Codable, Equatable, Sendable {
        /// Bind the low part of a sample timestamp to its rounded high part.
        /// Reusing metadata with a different axis must not shift that axis.
        struct StartCorrection: Codable, Equatable, Sendable {
            let anchorS, residualS: Double
        }

        var format: String
        var origin: String
        var record: Int = 1
        var records: Int = 1
        var totalSamples: Int
        var details: [String: String] = [:]
        var startCorrection: StartCorrection?
    }

    let channels: [String]
    let values: [String: [Double]]
    let unit: String
    let startS: Double?
    let intervalS: Double?
    let count: Int
    let source: String
    let first: Int
    let metadata: Metadata
    /// Bound to the exact selection. Slicing or deriving a new frame drops it.
    var analysisHint: Data?

    init(channels: [String], values: [String: [Double]], unit: String,
         startS: Double?, intervalS: Double?, source: String, first: Int = 0,
         metadata: Metadata) throws {
        guard let n = values.values.first?.count, (1...Waveform.maxSamples).contains(n),
              first >= 0, metadata.totalSamples >= n, first <= metadata.totalSamples - n,
              metadata.record >= 1, metadata.record <= metadata.records else {
            throw ScopeError(L("Invalid waveform record number, starting sample, or sample count."))
        }
        let isMath = metadata.format == "math" && Self.mathUnit(unit)
        guard Set(channels) == Set(values.keys), channels.count == values.count,
              channels.allSatisfy(Self.identifier), isMath || ["V", "code", "word", "FS"].contains(unit) else {
            throw ScopeError(L("Invalid waveform channels, channel order, or unit."))
        }
        let limit = sqrt(Double.greatestFiniteMagnitude / Double(n) / 2)
        guard values.values.allSatisfy({ $0.count == n && $0.allSatisfy { $0.isFinite && abs($0) <= limit } }) else {
            throw ScopeError(L("The channels have different sample counts, missing data, or out-of-range values."))
        }
        if let startS, let intervalS {
            let last = startS + Double(n - 1) * intervalS
            guard startS.isFinite, intervalS > 0, intervalS.isFinite, (1 / intervalS).isFinite,
                  (startS + Double(n) * intervalS).isFinite, startS + intervalS > startS,
                  n < 2 || last > startS + Double(n - 2) * intervalS else {
                throw ScopeError(L("The waveform time axis is invalid or lacks sufficient precision."))
            }
        } else if startS != nil || intervalS != nil {
            throw ScopeError(L("Specify both the start time and the sample interval."))
        }
        self.channels = channels
        self.values = values
        self.unit = unit
        self.startS = startS
        self.intervalS = intervalS
        count = n
        self.source = source
        self.first = first
        var info = metadata
        if let correction = info.startCorrection {
            guard correction.anchorS.isFinite, correction.residualS.isFinite else {
                throw ScopeError(L("The start time correction exceeds the precision of the waveform clock."))
            }
            if let startS, let intervalS, correction.anchorS == startS {
                guard abs(correction.residualS) <= Self.correctionLimit(startS, intervalS) else {
                    throw ScopeError(L("The start time correction exceeds the precision of the waveform clock."))
                }
            } else {
                info.startCorrection = nil
            }
        }
        self.metadata = info
    }

    /// Keep CSV headers unambiguous even when constructed from an external session.
    private static func identifier(_ text: String) -> Bool {
        func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
        guard let head = text.utf8.first, letter(head), text.utf8.count <= 32 else { return false }
        return text.utf8.allSatisfy { letter($0) || (48...57).contains($0) || $0 == 95 }
    }

    private static func mathUnit(_ text: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ²³·×*/^()-⁻"))
        return !text.isEmpty && text.utf8.count <= 64 &&
            text.unicodeScalars.allSatisfy(allowed.contains) &&
            text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains)
    }

    func shiftedStart(_ index: Int, into info: inout Metadata) -> Double? {
        guard let startS, let intervalS else { return nil }
        return Self.shiftedStart(index, startS: startS, intervalS: intervalS,
                                 residualS: metadata.startCorrection?.residualS ?? 0, into: &info)
    }

    // Near t=0 the rounded offset can be much larger than the resulting
    // time. Bound its product error by the largest possible page shift.
    static func correctionLimit(_ start: Double, _ interval: Double) -> Double {
        max(start.ulp, interval.ulp * Double(Waveform.maxSamples))
    }

    /// Keep the low bits from both n*dt and t0+n*dt for subsequent mixers.
    /// TwoSum works for either sign and size, including a crossing of t=0.
    static func shiftedStart(_ index: Int, startS: Double, intervalS: Double, residualS: Double,
                             into info: inout Metadata) -> Double {
        func sum(_ a: Double, _ b: Double) -> (Double, Double) {
            let s = a + b, v = s - a
            return (s, (a - (s - v)) + (b - v))
        }
        let n = Double(index), offset = n * intervalS
        let productError = (-offset).addingProduct(n, intervalS)
        let (high, low) = sum(startS, offset)
        // Preserve the conventional start + index*dt timestamp. Renormalize
        // only when successive slices have accumulated a larger correction.
        let error = low + productError + residualS
        let (time, tail) = abs(error) <= correctionLimit(high, intervalS) ? (high, error) : sum(high, error)
        info.startCorrection = tail == 0 ? nil : .init(anchorS: time, residualS: tail)
        return time
    }

    /// A real projection keeps the DDC sample grid even after another math
    /// operation. Older math snapshots copied the source fields verbatim.
    var hasDDCSource: Bool {
        let fields = metadata.details
        return metadata.format == "ddc" || (metadata.format == "math" &&
            (fields["ddcProjection"] != nil || fields["inputFormat"] == "ddc" ||
             fields["sourceStride"] != nil || fields["sourceDelaySamples"] != nil))
    }

    struct DDCMapping {
        let sourceFirst, sourceStride, sourceDelaySamples: Int
        let inputFirst, inputSourceFirst, inputStride: Int
        let rangeFirst, rangeCount: Int

        func store(in info: inout Metadata) {
            info.details["sourceFirst"] = String(sourceFirst)
            info.details["sourceStride"] = String(sourceStride)
            info.details["sourceDelaySamples"] = String(sourceDelaySamples)
            info.details["inputFirst"] = String(inputFirst)
            info.details["inputSourceFirst"] = String(inputSourceFirst)
            info.details["inputStride"] = String(inputStride)
            info.details["rangeFirst"] = String(rangeFirst)
            info.details["rangeCount"] = String(rangeCount)
        }
    }

    /// Rebase direct-parent and original-record coordinates together. Check
    /// persisted values before multiplication, including on unsliced frames.
    func ddcMapping(in selection: Range<Int>? = nil) throws -> DDCMapping? {
        guard hasDDCSource else { return nil }
        let range = selection ?? 0..<count
        let fields = metadata.details
        let invalid = ScopeError(L("Invalid DDC source sample mapping or parent selection."))
        func index(_ key: String) throws -> Int {
            guard let n = fields[key].flatMap(Int.init), n >= 0 else { throw invalid }
            return n
        }
        let stride = try index("sourceStride"), step = try index("inputStride")
        let radius = try index("sourceDelaySamples")
        let local = try index("inputFirst"), absolute = try index("inputSourceFirst")
        let left = try index("trimLeft"), right = try index("trimRight")
        guard range.lowerBound >= 0, !range.isEmpty, range.upperBound <= count,
              (1...65_536).contains(step), stride > 0, stride.isMultiple(of: step),
              first + count - 1 <= (Int.max - radius) / stride, first * stride >= radius,
              absolute <= first * step, absolute.isMultiple(of: step), local <= absolute,
              try index("sourceFirst") == (absolute / step) * stride,
              left <= Waveform.maxSamples, right <= Waveform.maxSamples,
              let intervalS, let sourceInterval = fields["sourceIntervalS"].flatMap(Double.init),
              sourceInterval.isFinite, sourceInterval > 0, intervalS / Double(stride) > 0,
              abs(intervalS / Double(stride) - sourceInterval) <= 8 * sourceInterval.ulp else { throw invalid }
        if let projection = fields["ddcProjection"] {
            guard metadata.format == "math", projection == "real", step == 1, left == 0, right == 0,
                  absolute == first, try index("rangeFirst") == local, try index("rangeCount") == count else {
                throw invalid
            }
        }
        // Older slices may still refer to their unsliced parent's first point.
        let grid = first + range.lowerBound
        let parent = grid * step - (absolute - local)
        let size = left + 1 + (range.count - 1) * step + right
        guard parent >= left, parent - left <= Waveform.maxSamples - size else { throw invalid }
        return DDCMapping(sourceFirst: grid * stride, sourceStride: stride, sourceDelaySamples: radius,
                          inputFirst: parent, inputSourceFirst: grid * step, inputStride: step,
                          rangeFirst: parent - left, rangeCount: size)
    }

    func slice(_ range: Range<Int>, channels selection: [String]? = nil) throws -> ScopeFrame {
        let names = selection ?? channels
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= count,
              !names.isEmpty, Set(names).count == names.count, Set(names).isSubset(of: channels) else {
            throw ScopeError(L("The selected channels or waveform window are outside the current page."))
        }
        let full = range == 0..<count
        if full && names == channels { return self }
        var columns = [String: [Double]]()
        for name in names {
            if let column = values[name] { columns[name] = full ? column : Array(column[range]) }
        }
        var info = metadata
        if !full { try ddcMapping(in: range)?.store(in: &info) }
        let time = shiftedStart(range.lowerBound, into: &info)
        return try ScopeFrame(channels: names, values: columns, unit: unit, startS: time,
                              intervalS: intervalS, source: source, first: first + range.lowerBound,
                              metadata: info)
    }

    /// A time column is present only for frames with a known clock. Untimed
    /// samples keep their original indices, including after a page or slice.
    func csv() -> Data {
        let columns = channels.compactMap { values[$0] }
        let averaged = metadata.details["averages"] != nil && ["code", "word"].contains(unit)
        let signedDMA = unit == "code" && metadata.details["encoding"] == "signed10" &&
            (channels == ["DMA"] || Set(channels).isSubset(of: Self.laneNames))
        let suffix = (averaged ? "mean-" : "") + (signedDMA ? "signed10" : unit)
        let names = channels.map { unit == "V" ? $0 : "\($0)_\(suffix)" }
        let header = [intervalS == nil ? "sample" : "time_s"] + names
        var out = Data((header.joined(separator: ",") + "\n").utf8)
        for i in 0..<count {
            var line: String
            if let startS, let intervalS { line = String(startS + Double(i) * intervalS) }
            else { line = String(first + i) }
            for column in columns {
                if unit != "V", let integer = Int(exactly: column[i]) { line += ",\(integer)" }
                else { line += "," + String(column[i]) }
            }
            line += "\n"
            out.append(contentsOf: line.utf8)
        }
        return out
    }
}
