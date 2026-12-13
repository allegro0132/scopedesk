import Foundation

/// A page in one record. Index 0 means source sample 'first', at 'startS'.
/// Never attach a fictitious sampling rate to a register or a DMA dump.
struct ScopeFrame: Sendable {
    static let laneNames = ["L0", "L1", "L2", "L3"]
    struct Metadata: Codable, Equatable, Sendable {
        var format: String
        var origin: String
        var record: Int = 1
        var records: Int = 1
        var totalSamples: Int
        var details: [String: String] = [:]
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
            throw ScopeError("波形的段号、起点或点数无效")
        }
        let isMath = metadata.format == "math" && Self.mathUnit(unit)
        guard Set(channels) == Set(values.keys), channels.count == values.count,
              channels.allSatisfy(Self.identifier), isMath || ["V", "code", "word", "FS"].contains(unit) else {
            throw ScopeError("波形的通道、顺序或单位无效")
        }
        let limit = sqrt(Double.greatestFiniteMagnitude / Double(n) / 2)
        guard values.values.allSatisfy({ $0.count == n && $0.allSatisfy { $0.isFinite && abs($0) <= limit } }) else {
            throw ScopeError("通道点数不一致、数据缺失或超出数值范围")
        }
        if let startS, let intervalS {
            let last = startS + Double(n - 1) * intervalS
            guard startS.isFinite, intervalS > 0, intervalS.isFinite, (1 / intervalS).isFinite,
                  (startS + Double(n) * intervalS).isFinite, startS + intervalS > startS,
                  n < 2 || last > startS + Double(n - 2) * intervalS else {
                throw ScopeError("波形时间轴无效或精度不足")
            }
        } else if startS != nil || intervalS != nil {
            throw ScopeError("首点时间与采样间隔必须同时提供")
        }
        self.channels = channels
        self.values = values
        self.unit = unit
        self.startS = startS
        self.intervalS = intervalS
        count = n
        self.source = source
        self.first = first
        self.metadata = metadata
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

    func slice(_ range: Range<Int>, channels selection: [String]? = nil) throws -> ScopeFrame {
        let names = selection ?? channels
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= count,
              !names.isEmpty, Set(names).count == names.count, Set(names).isSubset(of: channels) else {
            throw ScopeError("通道选择或波形窗口超出当前页")
        }
        let full = range == 0..<count
        if full && names == channels { return self }
        var columns = [String: [Double]]()
        for name in names {
            if let column = values[name] { columns[name] = full ? column : Array(column[range]) }
        }
        let time = startS.map { $0 + Double(range.lowerBound) * (intervalS ?? 0) }
        return try ScopeFrame(channels: names, values: columns, unit: unit, startS: time,
                              intervalS: intervalS, source: source, first: first + range.lowerBound,
                              metadata: metadata)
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
