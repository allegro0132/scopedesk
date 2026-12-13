import Foundation

enum LogicPEC: String, CaseIterable, Codable, Sendable {
    case auto, required, off
}

enum SWOEncoding: String, CaseIterable, Codable, Sendable {
    case nrz, manchester
}

enum LogicBus: String, CaseIterable, Codable, Sendable {
    case uart, rs232, i2c, spi, can, lin, canfd, modbus, onewire, i2s, dmx512, nec, ws2812
    case usbls, usbfs, usbpd, swd, swo, jtag, spiflash, i2creg, smbus, pmbus, flexray, mil1553, arinc429

    case lj, rj, tdm

    var audio: Bool { self == .i2s || self == .lj || self == .rj || self == .tdm }
    var bipolar: Bool { self == .mil1553 || self == .arinc429 }
}

enum LogicParity: String, CaseIterable, Codable, Sendable {
    case none, even, odd
}

struct LogicOptions: Equatable, Codable, Sendable {
    var bus: LogicBus = .uart
    var data = "A0"
    var clock = "A1"
    var secondary: String?
    var select: String?
    var threshold: Double?
    var hysteresis = 0.0
    var rateHz: Double?
    var inverted = false
    var baud: Double?
    var dataBaud: Double?
    var dataBits = 8
    var parity: LogicParity = .none
    var stopBits = 1
    var spiMode = 0
    var lsbFirst = false
    var activeHigh = false
    var wordBits = 8
    var slotBits: Int?
    var slots: Int?
    var bitDelay: Int?
    var fallingClock: Bool?
    var frameActiveLow: Bool?
    var registerBytes = 1
    var registerLittleEndian = false
    var dataLittleEndian = false
    var pec = LogicPEC.auto
    var pmbusLinear = false
    var pmbusVoutExponent: Int?
    var swoEncoding = SWOEncoding.nrz
    var addressBytes = 3
    var turnaround = 1

    var swappedSPI: Self? {
        guard bus == .spi || bus == .spiflash, let secondary, secondary != data else { return nil }
        var updated = self
        updated.data = secondary
        updated.secondary = data
        return updated
    }

    var names: [String] {
        switch bus {
        case .swd, .i2c, .i2creg, .smbus, .pmbus: return [data, clock]
        case .jtag, .spiflash, .spi: return [data, clock] + [secondary, select].compactMap { $0 }
        case .flexray, .uart, .rs232, .lin, .can, .canfd, .modbus, .onewire, .dmx512, .nec, .ws2812, .usbpd, .swo: return [data]
        case .i2s, .lj, .rj, .tdm: return [data, clock] + [select].compactMap { $0 }
        case .usbls, .usbfs, .mil1553, .arinc429: return [data] + [secondary].compactMap { $0 }
        }
    }
}

/// A zero-based logic trace over the selected source range. Edges are
/// indices of the first sample at the new level. No edge at index zero.
struct LogicSignal: Sendable {
    let bits: [UInt8]
    let rateHz: Double
    let edges: [Int]
    var count: Int { bits.count }
    subscript(_ i: Int) -> Bool { bits[i] != 0 }

    init(bits: [UInt8], rateHz: Double) {
        self.bits = bits
        self.rateHz = rateHz
        var edges = [Int]()
        for i in bits.indices.dropFirst() where bits[i] != bits[i - 1] { edges.append(i) }
        self.edges = edges
    }
}

/// Decoders use indices relative to their input. The caller translates
/// positions to frame and source coordinates once, after paging.
struct LogicEvent: Codable, Sendable, Equatable {
    var first: Int
    var count: Int
    var kind: String
    var value: String
    var fields: [String: String] = [:]
    var bytes: [Int] = []
    var errors: [String] = []

    /// Decode identifiers remain available in tooltips and structured data.
    static func fieldTitle(_ key: String) -> String {
        ScopeStrings.text("bus." + key, fallback: key)
    }

    var displayKind: String { Self.fieldTitle(kind) }

    var displayErrors: [String] {
        errors.map { ScopeStrings.text("busError." + $0, fallback: $0) }
    }

    /// Render cached events in the current language without changing the
    /// canonical values, decoded bytes, or error identifiers used by MCP.
    var displayValue: String {
        switch kind {
        case "truncated" where value == "Incomplete": return L("Incomplete")
        case "truncated" where value == "Leader": return L("Leader pulse")
        case "overflow" where value == "ITM · Overflow": return L("ITM · Overflow")
        case "keepAlive" where value == "Keep-alive": return L("Keep-alive")
        case "reset":
            if fields["idleConfirmed"] != nil, let cycles = fields["cycles"] {
                return L("SWD line high × {0}", cycles)
            }
        case "slot", "startCode":
            if let slot = fields["slot"], errors.contains("truncated") { return L("#{0} · Incomplete", slot) }
        case "repeat":
            if let command = fields["command"] { return L("Repeat {0}", command) }
            if value == "Repeat" { return L("Repeat") }
        case "localTimestamp":
            if let ticks = fields["deltaTicks"] { return L("Δ {0} ticks", ticks) }
        case "frame":
            if let bits = fields["bits"], value.hasPrefix("NEC · ") { return L("NEC · {0} bits", bits) }
        case "partial":
            if value == "ITM · Incomplete" { return L("ITM · Incomplete") }
            if value == "CS · Incomplete" { return L("CS · Incomplete") }
            if value == "FlexRay · Incomplete" { return L("FlexRay · Incomplete") }
            if let bits = fields["bits"], fields["pixel"] != nil { return L("{0} / 24 bits", bits) }
        case "ir", "dr":
            if let name = fields["register"], let bits = fields["bits"],
               let tdi = fields["tdi"], let tdo = fields["tdo"] {
                return L("{0} {1} bit  {2} → {3}", name, bits, tdi, tdo)
            }
        default: break
        }
        return value
    }
}

/// Synchronous event stream used by transaction decoders and file export.
/// A consumer sees every event in order. The decoder does not buffer them.
protocol LogicEventConsumer: AnyObject, Sendable {
    func consume(_ event: LogicEvent)
}

struct LogicOutput: Sendable {
    let offset: Int
    let limit: Int
    let consumer: LogicEventConsumer?
    var wantsEvent: Bool { consumer != nil || (total >= offset && events.count < limit) }
    private(set) var events = [LogicEvent]()
    private(set) var total = 0
    private(set) var errorCount = 0
    private(set) var firstErrorOffset: Int?
    var baud: Double?
    var confidence = 0.0
    var details = [String: String]()

    init(offset: Int = 0, limit: Int = 256, consumer: LogicEventConsumer? = nil) {
        self.offset = offset
        self.limit = limit
        self.consumer = consumer
    }

    mutating func append(_ event: LogicEvent) {
        if let consumer { consumer.consume(event) }
        else if wantsEvent { events.append(event) }
        if !event.errors.isEmpty {
            if firstErrorOffset == nil { firstErrorOffset = total }
            errorCount += 1
        }
        total += 1
    }
}

enum LogicDecode {}
