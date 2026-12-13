import Foundation

extension ScopeTool {
    static var protocols: ToolField { .string(LogicBus.allCases.map(\.rawValue)) }

    static func logicTools(_ bounds: [String: ToolField]) -> [ScopeTool] {
        let common: [String: ToolField] = bounds.merging([
            "threshold": .number, "hysteresis": .number, "rateHz": .number, "inverted": .flag
        ]) { _, b in b }
        let detect = common.merging(["channels": ToolField.names]) { _, b in b }
        let decode: [String: ToolField] = common.merging([
            "protocol": protocols, "data": .string(), "clock": .string(), "secondary": .string(), "select": .string(),
            "baud": .number, "dataBaud": .number, "dataBits": .integer(5, 8), "stopBits": .integer(1, 2),
            "parity": .string(LogicParity.allCases.map(\.rawValue)), "spiMode": .integer(0, 3),
            "lsbFirst": .flag, "activeHigh": .flag, "wordBits": .integer(1, 32),
            "offset": .integer(0, Waveform.maxSamples), "limit": .integer(0, 128)
        ]) { _, b in b }
        return [
            ScopeTool("scope_detect", """
                Rank protocols and pin assignments on 1-4 channels (default all). Each candidate has reusable \
                scope_decode arguments. No top-level protocol means uncertain. The scan may be shorter than the \
                requested window. Optional threshold and ±hysteresis use signal units. Only supply rateHz for untimed data.
                """, detect, ["frameId"]),
            ScopeTool("scope_decode", """
                Decode events on the selected frame window. data defaults to first input, clock to second. \
                SPI: optional secondary=MISO, select=CS. I2S: select=WS. USB LS/FS: data=D+, secondary=D−. \
                Serial defaults to 8N1 and auto baud. \
                CAN FD: baud is nominal, dataBaud is the switched rate. Only supply rateHz for untimed data. \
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

    func detect(_ args: JSONObject, frame: ScopeFrame, range: Range<Int>, channels: [String]) throws -> JSONObject {
        var settings = LogicOptions()
        configureInput(args, &settings)
        let scan = try LogicDetection(frame: frame, range: range, channels: channels, settings: settings)
        let candidates = scan.candidates.map { choice -> JSONObject in
            var item: JSONObject = ["protocol": choice.options.bus.rawValue, "confidence": choice.confidence,
                                    "total": choice.total, "errorCount": choice.errorCount, "evidence": choice.evidence,
                                    "decode": Self.decodeArguments(choice.options, for: args)]
            item["baud"] = choice.baud
            item["dataBaud"] = choice.dataBaud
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
        if options.bus.clocked { config["clock"] = options.clock }
        if options.bus.usbPair { config["secondary"] = options.secondary }
        if options.bus == .spi {
            config["secondary"] = options.secondary
            config["spiMode"] = options.spiMode
            if options.select != nil { config["activeHigh"] = options.activeHigh }
        }
        if options.bus == .spi || options.bus == .i2s { config["select"] = options.select }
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
            throw ScopeError("Unknown protocol")
        }
        var allowed: Set<String> = ["frameId", "first", "count", "data", "threshold", "hysteresis", "rateHz",
                                    "inverted", "protocol", "offset", "limit"]
        if bus.clocked { allowed.insert("clock") }
        if bus.usbPair { allowed.insert("secondary") }
        if bus.configurableBaud { allowed.insert("baud") }
        if bus == .canfd { allowed.insert("dataBaud") }
        if bus.serialFormat { allowed.formUnion(["dataBits", "stopBits", "parity"]) }
        if bus == .spi {
            allowed.formUnion(["wordBits", "spiMode", "lsbFirst", "secondary", "select"])
            if args["select"] != nil { allowed.insert("activeHigh") }
        }
        if bus == .i2s { allowed.formUnion(["wordBits", "select"]) }
        if let invalid = args.keys.first(where: { !allowed.contains($0) }) {
            throw ScopeError("\(invalid) does not apply to \(name) with these inputs")
        }
        var options = bus.options(channels: frame.channels)
        configureInput(args, &options)
        options.data = args["data"] as? String ?? options.data
        options.clock = args["clock"] as? String ?? options.clock
        options.secondary = args["secondary"] as? String ?? options.secondary
        options.select = args["select"] as? String ?? options.select
        options.baud = args["baud"] as? Double
        options.dataBaud = args["dataBaud"] as? Double
        options.dataBits = args["dataBits"] as? Int ?? 8
        options.stopBits = args["stopBits"] as? Int ?? 1
        options.parity = LogicParity(rawValue: args["parity"] as? String ?? "") ?? .none
        options.spiMode = args["spiMode"] as? Int ?? 0
        options.lsbFirst = args["lsbFirst"] as? Bool ?? false
        options.activeHigh = args["activeHigh"] as? Bool ?? false
        if let width = args["wordBits"] as? Int {
            guard bus != .i2s || [16, 24, 32].contains(width) else { throw ScopeError("I2S wordBits must be 16, 24 or 32") }
            options.wordBits = width
        }
        return options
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
        guard let page else { throw ScopeError("Cannot page logic events") }
        var result = try encodedObject(page)
        result["protocol"] = setup.bus.rawValue
        result["channels"] = setup.names
        result["options"] = nil
        return result
    }
}
