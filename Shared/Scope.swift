import Foundation

struct ScopeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// A recorded pattern can remain valid evidence of ADC alignment for the
/// entire binding. Later experiments restrict the selectors that can still
/// access early diagnostics. DriverKit remains authoritative on every call.
enum SD200Diagnostics {
    static func closed(_ snapshot:[String:Int]) -> Bool {
        ["Trim", "Tick", "Launch", "Sense"].contains { label in
            snapshot[label+"Stage"] != nil || snapshot[label+"Ready"] != nil ||
            snapshot[label+"Failure"] != nil
        }
    }

    static func requireEarly(_ snapshot:[String:Int]) throws {
        if closed(snapshot) {
            throw ScopeError("当前采集阶段已关闭早期诊断缓存。请查看准备报告中的图样或打开本轮记录。")
        }
    }
}

/// Invoked only by a file reader running in an explicit desktop replay
/// scope. Real acquisitions and independent readers never inherit its
/// cancellation request. Counts refer to a verification pass, not DMA.
enum SD200ReadStage:Equatable,Sendable {
    case header
    case pages(String,Int,Int)
    case frames(String,Int,Int)
    case conversion(String,Int,Int)
    case decode
    case measurements

    typealias Observer = @Sendable (Self) throws -> Void
    @TaskLocal static var observer:Observer?
}

enum Coupling: String, Codable, CaseIterable { case DC, AC }
enum TriggerMode: String, Codable, CaseIterable { case immediate, edge, hysteresis, digital, software }
enum Slope: String, Codable, CaseIterable { case rising, falling }

struct Channel: Codable, Equatable {
    var enabled = true
    var rangeVpp = 2.0
    var offsetV = 0.0
    var impedanceOhm = 1_000_000
    var coupling: Coupling = .DC
    var bandwidthMHz = 0

    // NI PXIe-5160 specifications (374020H), tables 3 and 4. Inputs are referenced
    // to the BNC connector. These are full-scale spans, not volts/div.
    static let offsets: [Int: [Double: Double]] = [
        50: [0.05: 0.5, 0.1: 0.5, 0.2: 0.5, 0.5: 0.5, 1: 0.5, 2: 1.5, 5: 0],
        1_000_000: [0.05: 0.5, 0.1: 0.5, 0.2: 0.5, 0.5: 0.5, 1: 0.5,
                    2: 5, 5: 5, 10: 5, 20: 30, 50: 15]
    ]

    var span: ClosedRange<Double> { (offsetV - rangeVpp / 2)...(offsetV + rangeVpp / 2) }

    func validate(_ name: String) throws {
        guard let maxOffset = Self.offsets[impedanceOhm]?[rangeVpp] else {
            throw ScopeError("\(name) 的输入阻抗和峰峰值量程组合无效")
        }
        guard offsetV.isFinite, abs(offsetV) <= maxOffset else {
            throw ScopeError("\(name) 偏置超出 ±\(maxOffset) V")
        }
        guard [0, 20, 175].contains(bandwidthMHz) else {
            throw ScopeError("\(name) 带宽仅支持全带宽、20 或 175 MHz")
        }
    }
}

struct Trigger: Codable, Equatable {
    var mode: TriggerMode = .edge
    var source = "A0"
    var slope: Slope = .rising
    var levelV = 0.0
    var hysteresisV = 0.0
    var holdoffS = 0.0
    var delayS = 0.0
    var externalImpedanceOhm = 1_000_000
    var externalCoupling: Coupling = .DC

    static let external = ["A.TRIG", "B.TRIG"]
    static let digital = ["A.PFI0", "A.PFI1", "B.PFI0", "B.PFI1"] + (0...6).map { "PXI_TRIG\($0)" }
    var armLevelV: Double {
        levelV + (mode == .hysteresis ? (slope == .rising ? -hysteresisV : hysteresisV) : 0)
    }

    func validate(_ inputs: [String: Channel]) throws {
        guard (0...73_786_976).contains(delayS) else {
            throw ScopeError("触发延迟须为 0 至 73,786,976 s")
        }
        guard holdoffS == 0 || (6.4e-9...27.4).contains(holdoffS) else {
            throw ScopeError("触发释抑为 0 或 6.4 ns 至 27.4 s")
        }
        guard levelV.isFinite, hysteresisV.isFinite,
              mode == .hysteresis ? hysteresisV > 0 : hysteresisV == 0 else {
            throw ScopeError("仅迟滞触发需要正的迟滞电压")
        }
        guard [50, 1_000_000].contains(externalImpedanceOhm) else {
            throw ScopeError("外触发阻抗仅支持 50 Ω 或 1 MΩ")
        }
        switch mode {
        case .immediate, .software:
            return
        case .digital:
            guard Self.digital.contains(source) else { throw ScopeError("请选择 PFI 或 PXI_TRIG0…6") }
        case .edge, .hysteresis:
            let limits: ClosedRange<Double>
            if Self.external.contains(source) {
                let peak = externalImpedanceOhm == 50 ? 2.5 : 5.0
                limits = -peak...peak
            } else if let channel = inputs[source], channel.enabled {
                limits = channel.span
            } else {
                throw ScopeError("模拟触发源必须是启用的通道或 TRIG 输入")
            }
            guard limits.contains(levelV), limits.contains(armLevelV) else {
                throw ScopeError("\(source) 的触发或迟滞电平超出输入范围")
            }
        }
        if source.contains("."), !inputs.contains(where: { $0.key.first == source.first && $0.value.enabled }) {
            throw ScopeError("触发源所在板卡没有启用的模拟通道")
        }
    }
}

struct ScopeSettings: Codable, Equatable {
    static let names = ["A0", "A1", "B0", "B1"]
    var mode: AcquisitionMode = .finite
    var stream = StreamSettings()
    var channels = Dictionary(uniqueKeysWithValues: names.map { ($0, Channel()) })
    var minimumRateHz = 125_000_000.0
    var samples = 10_000
    var pretrigger = 2_500
    var records = 1
    var trigger = Trigger()

    var enabled: [String] { Self.names.filter { channels[$0]?.enabled == true } }

    func plan() throws -> AcquisitionPlan {
        guard Set(channels.keys) == Set(Self.names), !enabled.isEmpty else {
            throw ScopeError("需要 A0、A1、B0、B1 四个配置，至少启用一个通道")
        }
        for (name, input) in channels { try input.validate(name) }
        try trigger.validate(channels)
        try stream.validate()
        guard (76_299...2_500_000_000).contains(minimumRateHz) else {
            throw ScopeError("双通道版实时采样率须在 76.299 kS/s 至 2.5 GS/s 之间")
        }
        guard (1...1_073_741_824).contains(samples), (0...samples).contains(pretrigger),
              (1...100_000).contains(records) else {
            throw ScopeError("请检查每条记录的点数、预触发点数和记录数 (1…100000)")
        }
        // Model an onboard clock, not RIS. This is a candidate rate and
        // not a readback of the actual sample clock.
        let base = Self.baseClockHz
        var divisor = max(1, Int(floor(base / minimumRateHz)))
        // A decimal rate close to a clock boundary must not select a slower clock.
        if divisor > 1, base / Double(divisor) < minimumRateHz { divisor -= 1 }
        if base / Double(divisor + 1) >= minimumRateHz { divisor += 1 }
        let rate = minimumRateHz > base ? 2 * base : base / Double(divisor)
        let streaming = mode == .continuous ? try StreamPlan(self, rate: rate) : nil
        // For a stream, budget a one-block working set only. The board's
        // circular storage and its watermark must still be verified separately.
        let perRecord = max(512, ((samples + 448) * 2 + 127) / 128 * 128)
        var required = [String: Int]()
        for board in ["A", "B"] {
            let count = channelCount(board)
            if count == 0 { continue }
            let bytes = streaming == nil ? count * records * perRecord : StreamPlan.rawGroupBytesPerBoard / 2 * perRecord
            guard bytes <= 2 * 1024 * 1024 * 1024 else {
                throw ScopeError("板卡 \(board) 的有限记录预算超过 2 GiB，请减少点数或记录数")
            }
            required[board] = bytes
        }
        let boards = required.keys.sorted()
        return AcquisitionPlan(settings: self, candidateRateHz: rate,
                               decimationFrom1250MHz: rate > base ? nil : divisor,
                               dma: DMATransferPlan(self, boards: boards, rate: rate),
                               synchronization: SynchronizationPlan(self, boards: boards),
                               streaming: streaming,
                               payloadScope: streaming == nil ? "allRecords" : "oneBlock",
                               recordDurationS: Double(samples) / rate,
                               startS: trigger.delayS - Double(pretrigger) / rate,
                               lastSampleS: trigger.delayS + Double(samples - pretrigger - 1) / rate,
                               onboardBytesByCard: required, payloadBytes: samples * records * enabled.count * 2,
                               requiresBoardSync: required.count > 1)
    }
}

struct AcquisitionPlan: Encodable {
    let settings: ScopeSettings
    let candidateRateHz: Double
    let decimationFrom1250MHz: Int?
    let dma: DMATransferPlan
    let synchronization: SynchronizationPlan
    let streaming: StreamPlan?
    let payloadScope: String
    let recordDurationS: Double
    let startS: Double
    let lastSampleS: Double
    let onboardBytesByCard: [String: Int]
    let payloadBytes: Int
    let requiresBoardSync: Bool
    let memoryCapacityVerified = false
    let appliedToHardware = false
}

func json<T: Encodable>(_ object: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
    return try encoder.encode(object)
}

extension ScopeSettings {
    static func load(_ url: URL) throws -> ScopeSettings {
        let data = try boundedFile(url, maxMiB: 1)
        guard var input = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ScopeError("配置须为 JSON 对象")
        }
        // v14 and earlier had neither key. Upgrade only this exact legacy shape.
        if input["mode"] == nil && input["stream"] == nil {
            input["mode"] = AcquisitionMode.finite.rawValue
            input["stream"] = try JSONSerialization.jsonObject(with: json(StreamSettings()))
        }
        let normalized = try JSONSerialization.data(withJSONObject: input)
        let settings = try JSONDecoder().decode(Self.self, from: normalized)
        // Reject misspelled fields instead of silently ignoring a user setting.
        let decoded = try JSONSerialization.jsonObject(with: json(settings)) as? NSDictionary
        guard input as NSDictionary == decoded else {
            throw ScopeError("配置包含未知字段或数据类型错误，请从 example 生成模板")
        }
        _ = try settings.plan()
        return settings
    }
}

func boundedFile(_ url: URL, maxMiB: Int) throws -> Data {
    // URLs returned by NSOpenPanel can retain cached metadata across a save.
    var fresh = url
    fresh.removeAllCachedResourceValues()
    let file = try fresh.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
    let limit = maxMiB * 1024 * 1024
    guard file.isRegularFile == true, let size = file.fileSize, size <= limit else {
        throw ScopeError("请选择不超过 \(maxMiB) MiB 的普通文件")
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    guard let data = try handle.read(upToCount: size + 1), !data.isEmpty, data.count == size else {
        throw ScopeError("文件为空或在读取时发生变化")
    }
    return data
}
