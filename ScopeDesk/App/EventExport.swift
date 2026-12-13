import Darwin
import Foundation

/// The export reuses the already thresholded signals. Stream every event in
/// one decode pass, even when the visible table is on a later page.
final class DeskEventCSV: LogicEventConsumer, @unchecked Sendable {
    private let file: FileHandle
    private let frame: ScopeFrame
    private let analysis: LogicAnalysis
    private var buffer = Data()
    private var error: Error?
    private var ordinal = 0
    private let encoder = JSONEncoder()

    private init(file: FileHandle, frame: ScopeFrame, analysis: LogicAnalysis) {
        self.file = file
        self.frame = frame
        self.analysis = analysis
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        buffer.append(contentsOf: "index,protocol,first,sourceFirst,count,time_s,duration_s,kind,value,bytes_hex,fields_json,errors\n".utf8)
    }

    static func write(_ analysis: LogicAnalysis, frame: ScopeFrame, to url: URL) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        let fd = Darwin.open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ScopeError("无法创建事件文件") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); try? FileManager.default.removeItem(at: temp) }
        let csv = DeskEventCSV(file: file, frame: frame, analysis: analysis)
        let result = try analysis.input.decode(analysis.report.options, offset: 0, limit: 0, consumer: csv)
        if let error = csv.error { throw error }
        guard csv.ordinal == result.total, result.total == analysis.report.total else {
            throw ScopeError("导出事件数与解码不一致")
        }
        try csv.flush()
        try file.synchronize()
        try file.close()
        guard Darwin.rename(temp.path, url.path) == 0 else { throw ScopeError("无法保存协议事件") }
    }

    private func flush() throws {
        try file.write(contentsOf: buffer)
        buffer.removeAll(keepingCapacity: true)
    }

    func consume(_ event: LogicEvent) {
        guard error == nil else { return }
        do {
            let item = try analysis.input.rebase(event)
            let fields = String(decoding: try encoder.encode(item.fields), as: UTF8.self)
            let hex = item.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
            let time = frame.time(item.first).map { String($0) } ?? ""
            let duration = Double(item.count) / analysis.input.rateHz
            let sourceFirst = frame.first + item.first
            let values = [String(ordinal), analysis.report.options.bus.rawValue, String(item.first),
                          String(sourceFirst), String(item.count), time, String(duration)]
            let text = [item.kind, item.value, hex, fields, item.errors.joined(separator: "|")].map(Self.quoted)
            buffer.append(contentsOf: ((values + text).joined(separator: ",") + "\n").utf8)
            ordinal += 1
            if buffer.count >= 65_536 { try flush() }
        } catch { self.error = error }
    }

    private static func quoted(_ value: String) -> String {
        // Text from a peripheral must never be interpreted as a spreadsheet formula.
        let first = value.trimmingCharacters(in: .whitespacesAndNewlines).first
        let prefix = first.map { "=+-@".contains($0) } == true ? "'" : ""
        return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}
