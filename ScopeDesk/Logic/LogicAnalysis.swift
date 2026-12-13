import Foundation

extension LogicBus {
    var title: String {
        switch self {
        case .lj: return L("LJ (left-justified)")
        case .rj: return L("RJ (right-justified)")
        case .nec: return L("NEC infrared")
        case .i2creg: return L("I²C registers")
        default: return sourceLabel
        }
    }

    var exampleTitle: String { L("{0} example", title) }
    fileprivate var exampleSource: String { sourceLabel + " example" }

    /// Stable text for source identities in snapshots and stream comparisons.
    var sourceLabel: String {
        switch self {
        case .uart: return "UART"
        case .rs232: return "RS-232"
        case .i2c: return "I²C"
        case .spi: return "SPI"
        case .can: return "CAN"
        case .lin: return "LIN"
        case .canfd: return "CAN FD"
        case .modbus: return "Modbus RTU"
        case .onewire: return "1-Wire"
        case .i2s: return "I²S"
        case .lj: return "LJ"
        case .rj: return "RJ"
        case .tdm: return "TDM"
        case .dmx512: return "DMX512"
        case .nec: return "NEC"
        case .ws2812: return "WS2812"
        case .usbls: return "USB LS"
        case .usbfs: return "USB FS"
        case .usbpd: return "USB-C PD"
        case .swd: return "SWD"
        case .swo: return "SWO"
        case .jtag: return "JTAG"
        case .spiflash: return "SPI Flash"
        case .i2creg: return "I²C registers"
        case .smbus: return "SMBus"
        case .pmbus: return "PMBus"
        case .flexray: return "FlexRay"
        case .mil1553: return "MIL-STD-1553"
        case .arinc429: return "ARINC 429"
        }
    }

    var twoWire: Bool { self == .i2c || self == .i2creg || self == .smbus || self == .pmbus }
    var clocked: Bool { twoWire || self == .spi || self == .spiflash || audio || self == .swd || self == .jtag }
    var usbPair: Bool { self == .usbls || self == .usbfs }
    var serialFormat: Bool { self == .uart || self == .rs232 || self == .modbus }
    var configurableBaud: Bool {
        serialFormat || self == .can || self == .canfd || self == .lin || self == .onewire ||
            self == .usbpd || self == .swo || self == .flexray || bipolar
    }

    var exampleRate: Double {
        switch self {
        case .nec: return 1_000_000
        case .ws2812: return 20_000_000
        case .usbls, .usbfs: return 96_000_000
        case .usbpd: return 12_000_000
        case .flexray: return 80_000_000
        case .mil1553: return 20_000_000
        case .arinc429: return 2_000_000
        case .lj, .rj: return 9_216_000
        case .tdm: return 12_288_000
        default: return 10_000_000
        }
    }

    /// Select distinct starting pins by order. Additional SPI lines are
    /// optional and must be chosen deliberately outside the built-in example.
    func options(channels: [String], example: Bool = false, tone: Bool = false) -> LogicOptions {
        var setup = LogicOptions(bus: self)
        if let first = channels.first { setup.data = first }
        setup.clock = clocked ? channels.dropFirst().first ?? "" : ""
        if usbPair || bipolar { setup.secondary = channels.dropFirst().first }
        if (self == .spi && example) || self == .jtag || self == .spiflash {
            setup.secondary = channels.dropFirst(2).first
            setup.select = channels.dropFirst(3).first
            if self == .spiflash && setup.select == nil {
                setup.select = setup.secondary
                setup.secondary = nil
            }
        }
        if audio {
            setup.select = channels.dropFirst(2).first
            setup.wordBits = example && (self != .i2s || tone) ? 16 : 0
            if example && self == .tdm { setup.slots = 4 }
        }
        return setup
    }
}

extension ScopeFrame {
    /// Source strings also identify streams and are serialized in snapshots.
    /// Translate only generated labels, leaving filenames and capture IDs intact.
    var acquisitionSourceTitle: String {
        let info = metadata.details
        if metadata.origin == "cache", info["source"] == "internalFlash11",
           metadata.format == "dma" || info["inputFormat"] == "dma", let card = info["card"] {
            return L("{0} · DMA pattern", card)
        }
        if metadata.format == "pcm" || info["inputFormat"] == "pcm",
           let format = info["sourceFormat"], let bus = info["protocol"].flatMap(LogicBus.init(rawValue:)),
           let separator = source.range(of: " PCM · ") {
            let name = String(source[separator.upperBound...])
            let original: String
            switch format {
            case "logicDemo": original = (LogicBus.allCases.first { $0.exampleSource == name } ?? bus).exampleTitle
            case "simulation": original = L("Simulated signal")
            default: original = name
            }
            return L("{0} PCM · {1}", bus.title, original)
        }
        guard metadata.origin == "simulation" else { return source }
        if let bus = info["bus"].flatMap(LogicBus.init(rawValue:)) { return bus.exampleTitle }
        if metadata.format == "simulation" || info["inputFormat"] == "simulation" || source == "Simulated signal" {
            return L("Simulated signal")
        }
        // Some transformations retain only the generated source name.
        if source.hasSuffix(" example"), let bus = LogicBus.allCases.first(where: { $0.exampleSource == source }) {
            return bus.exampleTitle
        }
        return source
    }

    /// Independent of the hardware and the analog demo. Decode always goes
    /// through threshold extraction, including for these generated voltages.
    static func logicExample(_ bus: LogicBus, first: Int = 0, count: Int? = nil, tone: Bool = false) throws -> ScopeFrame {
        let lines: [String: [UInt8]]
        let longStereo = bus == .i2s && tone
        let rate = longStereo ? LogicBus.lj.exampleRate : bus.exampleRate
        switch bus {
        case .uart, .rs232, .lin: lines = LogicDecode.serialExample(bus)
        case .spi, .i2c: lines = LogicDecode.synchronousExample(bus)
        case .can: lines = LogicDecode.canExample()
        case .canfd: lines = LogicDecode.canFDExample()
        case .onewire, .i2s: lines = longStereo ? LogicDecode.serialAudioExample(bus) : LogicDecode.peripheralExample(bus)
        case .lj, .rj, .tdm: lines = LogicDecode.serialAudioExample(bus)
        case .modbus, .dmx512: lines = LogicDecode.industrialExample(bus)
        case .nec, .ws2812: lines = LogicDecode.pulseExample(bus)
        case .usbls, .usbfs: lines = LogicDecode.usbExample(bus)
        case .usbpd: lines = LogicDecode.powerDeliveryExample()
        case .swd, .jtag: lines = LogicDecode.debugPortExample(bus)
        case .swo: lines = LogicDecode.tracePortExample()
        case .spiflash: lines = LogicDecode.spiFlashExample()
        case .i2creg, .smbus, .pmbus: lines = LogicDecode.managementExample(bus)
        case .flexray: lines = LogicDecode.flexrayExample()
        case .mil1553: lines = LogicDecode.mil1553Example()
        case .arinc429: lines = LogicDecode.arinc429Example()
        }
        guard let n = lines.values.first?.count, n > 0, lines.values.allSatisfy({ $0.count == n }),
              (1...Waveform.maxSamples).contains(count ?? n),
              first >= 0, first <= (1 << 52) - (count ?? n) else { throw ScopeError(L("Invalid starting sample or length for the example waveform.")) }
        let amount = count ?? n
        let low = bus == .rs232 ? -6.0 : 0.0, high = bus == .rs232 ? 6.0 : 3.3
        let values = lines.mapValues { bits in
            (first..<(first + amount)).map { bits[$0 % n] == 0 ? low : high }
        }
        var details = ["bus": bus.rawValue, "periodSamples": String(n)]
        if longStereo { details["tone"] = "true" }
        return try ScopeFrame(channels: lines.keys.sorted(), values: values, unit: "V",
                              startS: Double(first) / rate, intervalS: 1 / rate,
                              source: bus.exampleSource, first: first,
                              metadata: .init(format: "logicDemo", origin: "simulation", totalSamples: first + amount,
                                              details: details))
    }
}

extension LogicInput {
    func decode(_ options: LogicOptions, offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        let data = try signal(options.data, inverted: options.inverted && !options.bus.bipolar)
        switch options.bus {
        case .uart, .rs232, .lin:
            return try LogicDecode.serial(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .can:
            return try LogicDecode.can(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .canfd:
            return try LogicDecode.canFD(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .flexray:
            return try LogicDecode.flexray(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .mil1553, .arinc429:
            var plus: LogicSignal, minus: LogicSignal
            if let secondary = options.secondary {
                plus = data
                minus = try signal(secondary)
            } else if let pair = poles[options.data] {
                plus = pair.positive
                minus = pair.negative
            } else { throw ScopeError(L("Select one waveform with positive, zero, and negative levels or two channels indicating positive and negative pulses.")) }
            if options.inverted { swap(&plus, &minus) }
            var result: LogicOutput
            if options.bus == .mil1553 {
                result = try LogicDecode.mil1553(plus, secondary: minus, options: options,
                                                 offset: offset, limit: limit, consumer: consumer)
            } else {
                result = try LogicDecode.arinc429(plus, secondary: minus, options: options,
                                                  offset: offset, limit: limit, consumer: consumer)
            }
            result.details["input"] = options.secondary == nil ? "bipolar" : "pulsePair"
            result.details["polarity"] = options.inverted ? "swapped" : "normal"
            if options.secondary == nil, let pair = poles[options.data] {
                result.details["positiveThreshold"] = String(pair.high)
                result.details["negativeThreshold"] = String(pair.low)
            }
            return result
        case .spi, .i2c:
            let spi = options.bus == .spi
            return try LogicDecode.synchronous(data, clock: signal(options.clock),
                                               secondary: spi ? options.secondary.map { try signal($0) } : nil,
                                               select: spi ? options.select.map { try signal($0) } : nil,
                                               options: options, offset: offset, limit: limit, consumer: consumer)
        case .onewire, .i2s, .lj, .rj, .tdm:
            let audio = options.bus.audio
            return try LogicDecode.peripheral(data, clock: audio ? signal(options.clock) : nil,
                                              select: audio ? options.select.map { try signal($0) } : nil,
                                              options: options, offset: offset, limit: limit, consumer: consumer)
        case .modbus, .dmx512:
            return try LogicDecode.industrial(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .nec, .ws2812:
            return try LogicDecode.pulse(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .usbls, .usbfs:
            guard let minus = options.secondary else { throw ScopeError(L("Select both D+ and D− for USB.")) }
            return try LogicDecode.usb(data, secondary: signal(minus), options: options, offset: offset, limit: limit, consumer: consumer)
        case .usbpd:
            return try LogicDecode.powerDelivery(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .swd, .jtag:
            return try LogicDecode.debugPort(data, clock: signal(options.clock),
                                             secondary: options.bus == .jtag ? options.secondary.map { try signal($0) } : nil,
                                             select: options.bus == .jtag ? options.select.map { try signal($0) } : nil,
                                             options: options, offset: offset, limit: limit, consumer: consumer)
        case .swo:
            return try LogicDecode.tracePort(data, options: options, offset: offset, limit: limit, consumer: consumer)
        case .spiflash:
            return try LogicDecode.spiFlash(data, clock: signal(options.clock),
                                            secondary: options.secondary.map { try signal($0) },
                                            select: options.select.map { try signal($0) },
                                            options: options, offset: offset, limit: limit, consumer: consumer)
        case .i2creg, .smbus, .pmbus:
            return try LogicDecode.management(data, clock: signal(options.clock), options: options, offset: offset,
                                              limit: limit, consumer: consumer)
        }
    }
}

struct LogicReport: Encodable, Sendable {
    let options: LogicOptions
    let rateHz: Double
    let suppliedRate: Bool
    let levels: [String: Double]
    let baud: Double?
    let dataBaud: Double?
    let details: [String: String]
    let confidence: Double
    let total: Int
    let errorCount: Int
    let firstErrorOffset: Int?
    private(set) var offset: Int
    private(set) var events: [LogicEvent]
    private(set) var next: Int?

    func page(offset: Int, limit: Int) -> LogicReport? {
        guard (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else { return nil }
        let start = offset - self.offset, end = min(total, offset + limit)
        var page = self
        page.offset = offset
        if offset >= total || limit == 0 {
            page.events = []
        } else {
            guard start >= 0, end - self.offset <= events.count else { return nil }
            page.events = Array(events[start..<(end - self.offset)])
        }
        page.next = limit > 0 && end < total ? end : nil
        return page
    }
}

/// Keep the digitized traces available for the view, but never include the
/// millions of individual bits and transition indices in an MCP response.
struct LogicAnalysis: Sendable {
    let input: LogicInput
    let report: LogicReport

    init(frame: ScopeFrame, range: Range<Int>, options: LogicOptions, offset: Int = 0, limit: Int = 96) throws {
        guard (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("The protocol event page is out of range."))
        }
        let input = try LogicInput(frame: frame, range: range, channels: options.names, options: options)
        let output = try input.decode(options, offset: offset, limit: limit)
        let stop = offset + output.events.count
        self.input = input
        report = LogicReport(options: options, rateHz: input.rateHz, suppliedRate: input.suppliedRate,
                             levels: input.levels, baud: output.baud, dataBaud: output.details["dataBaud"].flatMap(Double.init),
                             details: output.details, confidence: output.confidence, total: output.total,
                             errorCount: output.errorCount, firstErrorOffset: output.firstErrorOffset,
                             offset: offset, events: try output.events.map(input.rebase),
                             next: limit > 0 && stop < output.total ? stop : nil)
    }
}
