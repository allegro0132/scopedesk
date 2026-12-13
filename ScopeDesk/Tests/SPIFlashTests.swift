import Foundation

private struct FlashWire {
    var mode = 0
    var tx = [UInt8](), clk = [UInt8](), rx = [UInt8](), cs = [UInt8]()
    mutating func state(_ high: Bool, d: Int = 0, q: Int = 0, active: Bool = true, n: Int = 2) {
        tx.append(contentsOf: repeatElement(UInt8(d), count: n))
        rx.append(contentsOf: repeatElement(UInt8(q), count: n))
        clk.append(contentsOf: repeatElement(high ? 1 : 0, count: n))
        cs.append(contentsOf: repeatElement(active ? 0 : 1, count: n))
    }
    mutating func send(_ values: [Int], read: [Int] = [], trailingBits: Int = 0, open: Bool = true, close: Bool = true) {
        if open { state(mode == 3, active: false) }
        state(mode == 3)
        for i in 0..<((values.count + read.count) * 8 + trailingBits) {
            let j = i / 8, bit = 7 - i % 8
            let mosi = j < values.count ? (values[j] >> bit) & 1 : 0
            let miso = read.indices.contains(j - values.count) ? (read[j - values.count] >> bit) & 1 : 0
            state(false, d: mosi, q: miso)
            state(true, d: mosi, q: miso)
        }
        state(mode == 3)
        if close { state(mode == 3, active: false) }
    }
    var traces: [String:[UInt8]] { ["A0":tx, "A1":clk, "B0":rx, "B1":cs] }
}

private final class FlashEvents: LogicEventConsumer, @unchecked Sendable {
    var events = [LogicEvent]()
    func consume(_ event: LogicEvent) { events.append(event) }
}

@main enum SPIFlashTests {
    private static func check(_ test: @autoclosure () throws -> Bool, _ text: @autoclosure () -> String = "",
                              line: UInt = #line) throws {
        if try !test() { throw ScopeError("SPIFlashTests.swift:\(line) \(text())") }
    }

    private static func decode(_ traces: [String:[UInt8]], _ options: LogicOptions = .init(bus: .spiflash),
                               offset: Int = 0, limit: Int = 256, consumer: FlashEvents? = nil) throws -> LogicOutput {
        let x = traces.mapValues { LogicSignal(bits: $0, rateHz: 10e6) }
        let output = try LogicDecode.spiFlash(x["A0"]!, clock: x["A1"]!, secondary: x["B0"], select: x["B1"],
                                               options: options, offset: offset, limit: limit, consumer: consumer)
        try check((0...1).contains(output.confidence))
        try check(output.events.count == (consumer == nil ? min(limit,max(0,output.total-offset)) : 0))
        var last = 0
        for item in consumer?.events ?? output.events {
            try check(item.first >= last && item.count > 0 && item.first + item.count <= x["A0"]!.count)
            try check(item.bytes.count <= 64)
            last = item.first + item.count
        }
        return output
    }

    static func example() throws {
        var data = LogicDecode.spiFlashExample()
        let out = try decode(data)
        try check(out.total == 4 && out.errorCount == 0 && out.baud == 1e6 && out.confidence > 0.99, "\(out)")
        let e = out.events
        try check(e[0].first == 5 && e[0].bytes == [0xef,0x40,0x18] && e[0].fields["manufacturer"] == "0xEF")
        try check(e[1].fields["wip"] == "0" && e[1].fields["wel"] == "1")
        try check(e[2].fields["address"] == "0x001230" && e[2].fields["dummyBytes"] == "1")
        try check(e[2].bytes == "ScopeDesk".utf8.map(Int.init))
        try check(e[3].fields["signature"] == "SFDP" && e[3].fields["version"] == "1.6")
        try check(e[3].fields["parameterHeaders"] == "1" && e[3].fields["firstParameterID"] == "0xFF00")
        try check(e[3].fields["firstParameterPointer"] == "0x000030")
        let score = try decode(data,limit:0)
        try check(score.confidence == out.confidence && score.total == out.total && score.details == out.details)
        let sink = FlashEvents()
        let stream = try decode(data,offset:2,limit:0,consumer:sink)
        try check(stream.total == out.total && sink.events == out.events)
        data["B0"] = nil
        let oneWay = try decode(data)
        try check(oneWay.events.allSatisfy { $0.bytes.isEmpty && $0.fields["miso"] == "unavailable" })
        try check(oneWay.events[2].fields["dataBytes"] == "9" && oneWay.events[3].fields["signature"] == nil)
        data["B1"] = nil
        do { _ = try decode(data); fatalError("missing CS") } catch is ScopeError {}
    }

    static func commands() throws {
        for mode in [0,3] {
            var f = FlashWire(mode: mode)
            f.send([0x06])
            f.send([0x02, 0x10, 0, 0, 3, 4, 5])
            f.send([0x20, 0, 0x30, 0])
            f.send([0xb7])
            f.send([0x03, 0xf1, 0x23, 0x45, 0x67], read: [1,2,3])
            f.send([0x0c, 0x12, 0x34, 0x56, 0x78, 0], read: [7,8,9])
            f.send([0xe9])
            f.send([0x12, 1, 2, 3, 4, 0xff])
            f.send([0xd8, 0x10, 0, 0])
            f.send([0xc7])
            f.send([0xab])
            let options = LogicOptions(bus: .spiflash, spiMode: mode)
            let out = try decode(f.traces,options)
            try check(out.total == 11 && out.errorCount == 0 && out.confidence > 0.95,"\(out)")
            let e = out.events
            try check(e[1].fields["direction"] == "write" && e[1].bytes == [3,4,5])
            try check(e[2].fields["address"] == "0x003000")
            try check(e[4].fields["address"] == "0xF1234567" && e[4].bytes == [1,2,3])
            try check(e[5].fields["dummyBytes"] == "1" && e[5].bytes == [7,8,9])
            try check(e[7].fields["address"] == "0x01020304" && e[7].bytes == [255])
            try check(e[8].fields["addressBytes"] == "3" && e[9].fields["command"] == "CE")
            let part = try decode(f.traces,options,offset:4,limit:2)
            try check(part.events == Array(e[4...5]) && part.confidence == out.confidence)
        }
        var custom = FlashWire()
        custom.send([0x03, 0xff,0,1,2],read:[9])
        let result = try decode(custom.traces,LogicOptions(bus:.spiflash,addressBytes:4))
        try check(result.events[0].fields["address"] == "0xFF000102")
    }

    static func malformed() throws {
        var f = FlashWire()
        f.send([0x06],open:false)
        f.send([0x6b,0,0,0,0],read:[255])
        f.send([0x3b,0])
        f.send([0x02,0,0])
        f.send([0x0b,0,0,0])
        f.send([0x03,0,0,0])
        f.send([0x9f],read:[0,0])
        f.send([0x5a,0,0,0,0],read:[0,1,2,3])
        f.send([0x57,0])
        f.send([0x06,1])
        f.send([0xb7],trailingBits:3)
        f.send([0x20,0,0,0],close:false)
        let expected = ["missingSelect","unsupportedQuad","unsupportedDual","truncatedAddress","truncatedDummy",
                        "missingData","shortID","sfdpSignature","unknownOpcode","extraData","truncated","missingDeselect"]
        let out = try decode(f.traces)
        try check(out.total == expected.count && out.errorCount == expected.count && out.confidence == 0, "\(out)")
        for (event, error) in zip(out.events, expected) { try check(event.errors.contains(error), "\(event)") }
        try check(out.events[0].fields["opcode"] == nil && out.events[1].bytes.isEmpty)
        try check(out.events.last?.fields["addressBytes"] == "3" && out.firstErrorOffset == 0)
        for options in [LogicOptions(bus:.spi), LogicOptions(bus:.spiflash, spiMode:1),
                        LogicOptions(bus:.spiflash,lsbFirst:true), LogicOptions(bus:.spiflash,addressBytes:2)] {
            do { _ = try decode(f.traces,options); fatalError("invalid options") } catch is ScopeError {}
        }
    }

    static func large() throws {
        var f = FlashWire()
        let values = (0..<62_495).map { $0 & 255 }
        f.send([0x03,0,0,0],read:values)
        f.state(false,active:false,n:2_000_000-f.clk.count)
        let out = try decode(f.traces,offset:975,limit:4)
        try check(out.total == 977 && out.errorCount == 0 && out.events.first?.kind == "data")
        try check(out.events.flatMap(\.bytes) == Array(values.dropFirst(975*64)))
        try check(out.events.last?.fields["totalDataBytes"] == "62495" && out.events.last?.fields["more"] == "false")
        let score = try decode(f.traces, limit:0)
        try check(score.confidence == out.confidence && score.details == out.details && score.errorCount == 0)
    }

    static func main() throws {
        try example()
        try commands()
        try malformed()
        try large()
        print("SPI Flash mode 0/3, ID, status, SFDP, address modes, malformed transactions, streaming and 2M paging passed")
    }
}
