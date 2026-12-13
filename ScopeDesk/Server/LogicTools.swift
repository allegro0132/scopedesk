import Foundation

extension ScopeTool {
    static var protocols: ToolField { .string(LogicBus.allCases.map(\.rawValue)) }

    static func logicTools(_ bounds: [String: ToolField]) -> [ScopeTool] {
        let common: [String: ToolField] = bounds.merging([
            "threshold": .number, "hysteresis": .number, "rateHz": .number, "inverted": .flag
        ]) { _, b in b }
        let detect = common.merging(["channels": ToolField.channelList(4)]) { _, b in b }
        let decode: [String: ToolField] = common.merging([
            "protocol": protocols, "data": .string(), "clock": .string(), "secondary": .string(), "select": .string(),
            "baud": .number, "dataBaud": .number, "dataBits": .integer(5, 8), "stopBits": .integer(1, 2),
            "parity": .string(LogicParity.allCases.map(\.rawValue)), "spiMode": .integer(0, 3),
            "lsbFirst": .flag, "activeHigh": .flag, "wordBits": .integer(1, 32),
            "slotBits": .integer(8, 64), "slots": .integer(2, 32), "bitDelay": .integer(0, 31),
            "fallingClock": .flag, "frameActiveLow": .flag,
            "turnaround": .integer(1, 4), "swoEncoding": .string(SWOEncoding.allCases.map(\.rawValue)),
            "addressBytes": .integer(3, 4), "registerBytes": .integer(1, 4),
            "registerLittleEndian": .flag, "dataLittleEndian": .flag,
            "pec": .string(LogicPEC.allCases.map(\.rawValue)),
            "pmbusLinear": .flag, "pmbusVoutExponent": .integer(-16, 15),
            "offset": .integer(0, Waveform.maxSamples), "limit": .integer(0, 128)
        ]) { _, b in b }
        return [
            ScopeTool("scope_detect", """
                Rank protocols and pin assignments on 1-4 channels (default first four). Each candidate has reusable \
                scope_decode arguments. SPI timing alone cannot establish MOSI vs MISO. Check evidence.ambiguity \
                and use alternativeDecode to swap the two or reverse ARINC 429 polarity. \
                No top-level protocol means uncertain. The scan may be shorter than the \
                requested window. Optional threshold and ±hysteresis use signal units. Only supply rateHz for untimed data.
                """, detect, ["frameId"]),
            ScopeTool("scope_decode", """
                Decode events on the selected frame window. data defaults to first input, clock to second. \
                SPI uses optional secondary=MISO, select=CS. SPI Flash requires CS and mode 0 or 3. \
                Pass secondary with explicit select to include MISO. USB LS/FS uses data=D+, secondary=D−. \
                i2s/lj/rj/tdm use data=SD, clock=BCLK, select=WS or FS, optional wordBits (8/16/20/24/32), \
                slotBits, fallingClock, frameActiveLow. TDM accepts slots and bitDelay (default 1). \
                JTAG uses data=TDI, clock=TCK, secondary=TDO, select=TMS. SWD uses data=SWDIO, clock=SWCLK, turnaround=1. \
                SWO accepts swoEncoding and baud. Serial defaults to 8N1 and auto baud. \
                I2C register addresses default to one byte with big-endian data. SMBus and PMBus default to pec=auto. \
                Only set pmbusLinear for known LINEAR11 readings or pmbusVoutExponent for known LINEAR16 scaling. \
                CAN FD uses nominal baud and switched dataBaud. Only supply rateHz for untimed data. \
                FlexRay uses one RXD. For mil1553 and arinc429 use data=positive pulses, secondary=negative pulses, \
                or explicit data alone for a three-level trace. inverted swaps polarity. ARINC parity cannot confirm polarity. \
                limit=0 returns summary and firstErrorOffset. Default 16 events, pass next as offset. \
                Event first/count are frame-local and directly usable with scope_samples.
                """, decode, ["frameId", "protocol"])
        ]
    }
}

/// Each handle retains at most one small block of decoded events. Paging
/// through it never retains the full-size digitized traces or re-reads files.
struct LogicTools {
    private var cached: (range: Range<Int>, report: LogicReport)?
    private struct ScanKey: Equatable {
        let range: Range<Int>
        let pins: [String]
        let settings: LogicOptions
    }
    private var lastScan: (key: ScanKey, scan: LogicDetection)?

    mutating func detect(_ args: JSONObject, frame: ScopeFrame, range: Range<Int>, channels: [String]) throws -> JSONObject {
        var settings = LogicOptions()
        configureInput(args, &settings)
        let key = ScanKey(range: range, pins: frame.channels.filter(channels.contains), settings: settings)
        if lastScan?.key != key {
            lastScan = (key, try LogicDetection(frame: frame, range: range, channels: key.pins, settings: settings))
        }
        guard let scan = lastScan?.scan else { throw ScopeError(L("No protocol candidates generated.")) }
        let candidates = scan.candidates.map { choice -> JSONObject in
            var item: JSONObject = ["protocol": choice.options.bus.rawValue, "confidence": choice.confidence,
                                    "total": choice.total, "errorCount": choice.errorCount, "evidence": choice.evidence,
                                    "decode": Self.decodeArguments(choice.options, for: args)]
            item["baud"] = choice.baud
            item["dataBaud"] = choice.dataBaud
            if choice.options.bus == .spi, let swapped = choice.options.swappedSPI {
                item["alternativeDecode"] = Self.decodeArguments(swapped, for: args)
            } else if choice.options.bus == .arinc429 {
                var swapped = choice.options
                swapped.inverted.toggle()
                var alternative = Self.decodeArguments(swapped, for: args)
                alternative["inverted"] = swapped.inverted
                item["alternativeDecode"] = alternative
            }
            return item
        }
        var result: JSONObject = ["candidates": candidates, "scanFirst": scan.range.lowerBound,
                                  "scanCount": scan.range.count, "levels": scan.levels]
        result["protocol"] = scan.identified?.options.bus.rawValue
        return result
    }

    static func decodeArguments(_ options: LogicOptions, for args: JSONObject) -> JSONObject {
        var config = args.filter { ["frameId", "first", "count", "threshold", "hysteresis", "rateHz", "inverted"].contains($0.key) }
        config["protocol"] = options.bus.rawValue
        config["data"] = options.data
        if let threshold = options.threshold { config["threshold"] = threshold }
        if options.hysteresis != 0 { config["hysteresis"] = options.hysteresis }
        if options.inverted { config["inverted"] = true }
        if let rateHz = options.rateHz { config["rateHz"] = rateHz }
        if options.bus.serialFormat {
            if options.dataBits != 8 { config["dataBits"] = options.dataBits }
            if options.stopBits != 1 { config["stopBits"] = options.stopBits }
            if options.parity != .none { config["parity"] = options.parity.rawValue }
        }
        if options.bus.clocked { config["clock"] = options.clock }
        if options.bus.configurableBaud { config["baud"] = options.baud }
        if options.bus == .canfd { config["dataBaud"] = options.dataBaud }
        switch options.bus {
        case .usbls, .usbfs, .arinc429, .mil1553:
            config["secondary"] = options.secondary
        case .spi, .spiflash:
            config["secondary"] = options.secondary
            config["select"] = options.select
            config["spiMode"] = options.spiMode
            if options.select != nil { config["activeHigh"] = options.activeHigh }
            if options.bus == .spiflash { config["addressBytes"] = options.addressBytes }
            else {
                if options.wordBits != 8 { config["wordBits"] = options.wordBits }
                if options.lsbFirst { config["lsbFirst"] = true }
            }
        case .i2s, .lj, .rj, .tdm:
            config["select"] = options.select
            if options.wordBits > 0 { config["wordBits"] = options.wordBits }
            config["slotBits"] = options.slotBits
            config["slots"] = options.slots
            config["bitDelay"] = options.bitDelay
            config["fallingClock"] = options.fallingClock
            config["frameActiveLow"] = options.frameActiveLow
        case .swd:
            config["turnaround"] = options.turnaround
        case .swo:
            config["swoEncoding"] = options.swoEncoding.rawValue
        case .jtag:
            config["secondary"] = options.secondary
            config["select"] = options.select
        case .i2creg:
            config["registerBytes"] = options.registerBytes
            if options.registerLittleEndian { config["registerLittleEndian"] = true }
            if options.dataLittleEndian { config["dataLittleEndian"] = true }
        case .smbus, .pmbus:
            config["pec"] = options.pec.rawValue
            if options.bus == .pmbus {
                if options.pmbusLinear { config["pmbusLinear"] = true }
                config["pmbusVoutExponent"] = options.pmbusVoutExponent
            }
        default: break
        }
        return config
    }

    private func configureInput(_ args: JSONObject, _ options: inout LogicOptions) {
        options.threshold = args["threshold"] as? Double
        options.hysteresis = args["hysteresis"] as? Double ?? 0
        options.rateHz = args["rateHz"] as? Double
        options.inverted = args["inverted"] as? Bool ?? false
    }

    private func options(_ args: JSONObject, frame: ScopeFrame) throws -> LogicOptions {
        guard let name = args["protocol"] as? String, let bus = LogicBus(rawValue: name) else {
            throw ScopeError(L("Unknown protocol"))
        }
        var allowed: Set<String> = ["frameId", "first", "count", "data", "threshold", "hysteresis", "rateHz",
                                    "inverted", "protocol", "offset", "limit"]
        if bus.clocked { allowed.insert("clock") }
        if bus.usbPair || bus.bipolar { allowed.insert("secondary") }
        if bus.configurableBaud { allowed.insert("baud") }
        if bus == .canfd { allowed.insert("dataBaud") }
        if bus.serialFormat { allowed.formUnion(["dataBits", "stopBits", "parity"]) }
        switch bus {
        case .spi:
            allowed.formUnion(["wordBits", "spiMode", "lsbFirst", "secondary", "select"])
            if args["select"] != nil { allowed.insert("activeHigh") }
        case .spiflash:
            allowed.formUnion(["spiMode", "secondary", "select", "activeHigh", "addressBytes"])
        case .i2s, .lj, .rj, .tdm:
            allowed.formUnion(["wordBits", "select", "slotBits", "slots", "fallingClock", "frameActiveLow"])
            if bus == .tdm { allowed.insert("bitDelay") }
        case .swd:
            allowed.insert("turnaround")
        case .swo:
            allowed.insert("swoEncoding")
        case .jtag:
            allowed.formUnion(["secondary", "select"])
        case .i2creg:
            allowed.formUnion(["registerBytes", "registerLittleEndian", "dataLittleEndian"])
        case .smbus, .pmbus:
            allowed.insert("pec")
            if bus == .pmbus { allowed.formUnion(["pmbusLinear", "pmbusVoutExponent"]) }
        default: break
        }
        if let invalid = args.keys.first(where: { !allowed.contains($0) }) {
            throw ScopeError(L("{0} does not apply to {1} with these inputs", invalid, name))
        }
        var options = bus.options(channels: frame.channels)
        configureInput(args, &options)
        options.data = args["data"] as? String ?? options.data
        options.clock = args["clock"] as? String ?? options.clock
        // An explicit CS without MISO is a one-way capture, even if another
        // frame channel exists outside the subset scanned by scope_detect.
        let oneWay = bus == .spiflash && args["select"] != nil && args["secondary"] == nil
        options.secondary = oneWay ? nil : args["secondary"] as? String ?? options.secondary
        if bus.bipolar, args["data"] != nil, args["secondary"] == nil { options.secondary = nil }
        options.select = args["select"] as? String ?? options.select
        options.baud = args["baud"] as? Double
        options.dataBaud = args["dataBaud"] as? Double
        options.dataBits = args["dataBits"] as? Int ?? 8
        options.stopBits = args["stopBits"] as? Int ?? 1
        options.parity = LogicParity(rawValue: args["parity"] as? String ?? "") ?? .none
        options.spiMode = args["spiMode"] as? Int ?? 0
        options.lsbFirst = args["lsbFirst"] as? Bool ?? false
        options.activeHigh = args["activeHigh"] as? Bool ?? false
        if let value = args["turnaround"] as? Int { options.turnaround = value }
        if let value = args["swoEncoding"] as? String, let encoding = SWOEncoding(rawValue: value) {
            options.swoEncoding = encoding
        }
        if let value = args["addressBytes"] as? Int { options.addressBytes = value }
        if let value = args["registerBytes"] as? Int { options.registerBytes = value }
        options.registerLittleEndian = args["registerLittleEndian"] as? Bool ?? false
        options.dataLittleEndian = args["dataLittleEndian"] as? Bool ?? false
        if let value = args["pec"] as? String, let policy = LogicPEC(rawValue: value) { options.pec = policy }
        options.pmbusLinear = args["pmbusLinear"] as? Bool ?? false
        options.pmbusVoutExponent = args["pmbusVoutExponent"] as? Int
        if let width = args["wordBits"] as? Int { options.wordBits = width }
        options.slotBits = args["slotBits"] as? Int
        options.slots = args["slots"] as? Int
        options.bitDelay = args["bitDelay"] as? Int
        options.fallingClock = args["fallingClock"] as? Bool
        options.frameActiveLow = args["frameActiveLow"] as? Bool
        if bus == .spiflash {
            guard options.select != nil, [0, 3].contains(options.spiMode) else {
                throw ScopeError(L("SPI Flash requires select=CS and spiMode 0 or 3"))
            }
        }
        if bus == .jtag && (options.secondary == nil || options.select == nil) {
            throw ScopeError(L("JTAG requires TDI, TCK, TDO and TMS"))
        }
        let pins = Set(options.names)
        guard pins.count == options.names.count && pins.isSubset(of: frame.channels) else {
            throw ScopeError(L("Select distinct pins from this frame's channels"))
        }
        return options
    }

    func pcm(_ args: JSONObject, frame: ScopeFrame, range: Range<Int>) throws -> ScopeFrame {
        let decodeArgs = args.filter { $0.key != "slotIndices" && $0.key != "nominalRateHz" }
        let setup = try options(decodeArgs, frame: frame)
        let input = try LogicInput(frame: frame, range: range, channels: setup.names, options: setup)
        return try input.pcm(frame: frame, options: setup, slotIndices: args["slotIndices"] as? [Int],
                             nominalRateHz: args["nominalRateHz"] as? Double)
    }

    mutating func decode(_ args: JSONObject, frame: ScopeFrame, range: Range<Int>) throws -> JSONObject {
        let setup = try options(args, frame: frame)
        let offset = args["offset"] as? Int ?? 0
        let limit = args["limit"] as? Int ?? 16
        var page: LogicReport?
        if let cached, cached.range == range, cached.report.options == setup {
            page = cached.report.page(offset: offset, limit: limit)
        }
        if page == nil {
            let block = try LogicAnalysis(frame: frame, range: range, options: setup, offset: offset,
                                          limit: limit == 0 ? 0 : max(limit, 256)).report
            cached = (range, block)
            page = block.page(offset: offset, limit: limit)
        }
        guard let page else { throw ScopeError(L("Cannot page logic events")) }
        var result = try encodedObject(page)
        result["protocol"] = setup.bus.rawValue
        result["channels"] = setup.names
        result["options"] = nil
        return result
    }
}
