import Foundation

private final class ITMEvents: LogicEventConsumer, @unchecked Sendable {
    var events = [LogicEvent]()
    func consume(_ event: LogicEvent) { events.append(event) }
}

/// Half-bit cells use an independent fractional clock. Manchester groups
/// deliberately need not coincide with ITM packet boundaries.
private struct TestSWO {
    var cells = [UInt8]()
    mutating func run(_ high: Bool, _ count: Int) {
        cells.append(contentsOf: repeatElement(high ? 1 : 0, count: count))
    }
    mutating func nrz(_ byte: Int, bad: Bool = false) {
        run(false,2)
        for i in 0..<8 { run(byte & (1 << i) != 0,2) }
        run(!bad,2)
    }
    mutating func manchester(_ data: [Int]) {
        run(true,1)
        run(false,1)
        for byte in data {
            for i in 0..<8 {
                let value = byte & (1 << i) != 0
                run(value,1)
                run(!value,1)
            }
        }
        run(false,2)
    }
    func signal(_ period: Double, baud: Double = 1e6) -> LogicSignal {
        let length = Int(ceil(Double(cells.count) * period / 2))
        return LogicSignal(bits: (0..<length).map { cells[min(cells.count-1,Int(2 * Double($0) / period))] },
                           rateHz: period * baud)
    }
    static func send(_ bytes:[Int], _ encoding: SWOEncoding, group:Int=8, period:Double=10) -> LogicSignal {
        var f = TestSWO()
        f.run(encoding == .nrz,6)
        if encoding == .nrz {
            for b in bytes { f.nrz(b) }
        } else {
            for i in stride(from:0,to:bytes.count,by:group) {
                f.manchester(Array(bytes[i..<min(bytes.count,i+group)]))
            }
        }
        f.run(encoding == .nrz,6)
        return f.signal(period)
    }
}

@main enum TracePortTests {
    private static let sync = [0,0,0,0,0,0x80]

    static func check(_ test: @autoclosure () throws -> Bool, _ text: @autoclosure () -> String = "",
                      line: UInt = #line) throws {
        if try !test() { throw ScopeError("TracePortTests.swift:\(line) \(text())") }
    }

    private static func decode(_ signal: LogicSignal, _ encoding: SWOEncoding = .nrz, baud: Double? = nil,
                               offset: Int = 0, limit: Int = 256, sink: ITMEvents? = nil) throws -> LogicOutput {
        let options = LogicOptions(bus:.swo,baud:baud,swoEncoding:encoding)
        let out = try LogicDecode.tracePort(signal, options: options, offset: offset, limit: limit, consumer:sink)
        try check((0...1).contains(out.confidence) && out.total >= out.errorCount)
        try check(out.events.count == (sink == nil ? min(limit,max(0,out.total-offset)) : 0))
        var end = 0
        for item in sink?.events ?? out.events {
            try check(item.first >= end && item.count > 0 && item.first+item.count <= signal.count, "\(item)")
            try check(item.bytes.count <= 6)
            end = item.first + item.count
        }
        return out
    }

    static func example() throws {
        let input = LogicSignal(bits: LogicDecode.tracePortExample()["A0"]!,rateHz:10e6)
        let out = try decode(input)
        try check(out.baud == 1e6 && out.errorCount == 0 && out.confidence > 0.99,"\(out)")
        try check(out.total == 20 && out.details["text0"] == "ScopeDesk SWO\r\n" && out.details["ports"] == "0,2")
        let e = out.events
        try check(e[0].kind == "sync" && e[0].first == 30 && e[0].count == 600)
        try check(e[1].kind == "stimulus" && e[1].fields["text"] == "S" && e[1].first == 630)
        try check(e[16].fields["deltaTicks"] == "3" && e[17].fields["port"] == "2")
        try check(e[17].fields["value"] == "0x1234" && e[18].fields["action"] == "enter")
        try check(e[19].fields["format"] == "LTS1" && e[19].fields["deltaTicks"] == "201")
        let uart = try LogicDecode.serial(input, options: LogicOptions(),offset:0,limit:0)
        try check(out.confidence > uart.confidence)
        let ascii = LogicSignal(bits: LogicDecode.serialExample(.uart)["A0"]!,rateHz:10e6)
        try check(try decode(ascii).confidence < 0.4)
    }

    static func both() throws {
        var source = sync
        source += [1,65,2,66,67,3,0,0,0,0,0x48,9,0x41,0x20,0xd0,0xc9,1]
        source += [0x94,0x80,0x80,0x80,0x60,0xb4,0x81,0x80,0x80,1]
        source += [0xb4,0x82,0x80,0x80,0x80,0x80,7]
        source += [5,0x21,0x0e,15,16,0x17,0x34,0x12,0,0,0x15,0,0x4e,0x23,0x01,0x8d,0x55]
        source += [0x88,0xff,0xff,0xff,0xff]
        source += sync + [1,0x5a]
        for encoding in SWOEncoding.allCases {
            let signal = TestSWO.send(source,encoding,group:5)
            let out = try decode(signal,encoding)
            try check(out.baud == 1e6 && out.errorCount == 0 && out.total == 20 && out.confidence > 0.99,
                      "\(encoding) \(out.details) \(out.events.map { $0.kind + $0.errors.joined() })")
            let e = out.events
            try check(out.details["text0"] == "ABCZ" && out.details["text0Bytes"] == "4")
            try check(out.details["text0Truncated"] == "false" && out.details["binary0Bytes"] == "4")
            try check(e[2].fields["text"] == "BC" && e[3].bytes == [0,0,0,0] && e[3].fields["value"] == "0x00000000")
            try check(e[4].fields["page"] == "4" && e[5].fields["port"] == "129")
            try check(e[6].fields["deltaTicks"] == "2" && e[7].fields["deltaTicks"] == "201" && e[7].fields["tc"] == "1")
            try check(e[8].fields["lowBits"] == "0" && e[8].fields["clockChanged"] == "true" && e[8].fields["wrap"] == "true")
            try check(e[9].fields["timestampWidth"] == "48" && e[9].fields["highBits"] == "2097153")
            try check(e[10].fields["timestampWidth"] == "64" && e[11].fields["counters"] == "CPI,CYC")
            try check(e[12].fields["exception"] == "15" && e[13].fields["value"] == "0x00001234")
            try check(e[14].fields["type"] == "sleep" && e[15].fields["type"] == "addressLow")
            try check(e[16].fields["type"] == "write" && e[17].fields["extension"] == "4294967288")
            try check(e[18].kind == "sync" && e[19].fields["port"] == "0")
            let page = try decode(signal,encoding,baud:1e6,offset:4,limit:4)
            try check(page.events == Array(e[4...7]) && page.confidence == out.confidence)
            let score = try decode(signal,encoding,limit:0)
            try check(score.confidence == out.confidence && score.details == out.details && score.total == out.total)
            let sink = ITMEvents()
            let stream = try decode(signal,encoding,offset:11,limit:0,sink:sink)
            try check(stream.total == out.total && sink.events == e)
        }
    }
    static func clocks() throws {
        var bytes = sync
        for i in 0..<32 { bytes += [1, (i * 73) & 255] }
        for encoding in SWOEncoding.allCases {
            let periods = encoding == .nrz ? [4.0,4.15,4.7,5.25,6.33,10,25.3] : [8.0,8.2,9.375,10,11.17,16.25,41.2]
            for group in 1...(encoding == .nrz ? 1 : 8) {
                for period in periods {
                    let signal = TestSWO.send(bytes,encoding,group:group,period:period)
                    for baud in [1e6,nil] {
                        let out = try decode(signal,encoding,baud:baud)
                        try check(out.errorCount == 0 && out.total == 33 && abs((out.baud ?? 0) / 1e6 - 1) < 0.01,
                                  "\(encoding) \(group) \(period) baud \(String(describing: baud)) \(out.details) \(out.events.prefix(4))")
                    }
                }
            }
        }
    }

    static func malformed() throws {
        for encoding in SWOEncoding.allCases {
            var bytes = sync
            bytes += [0x70,4,0,0,0x80,0xf0,0x81,0x81,0x81,0x81,0xb4,1]
            bytes += [0x0e,1,0,0x1d,2,3,0x44]
            bytes += sync + [0x01,0x41,0x03,1,2]
            let trace = TestSWO.send(bytes,encoding)
            let out = try decode(trace,encoding,baud:1e6)
            let errors = ["overflow","reservedHeader","badSync","continuation","globalLength",
                          "exception","reservedSource","truncated","truncated"]
            try check(out.events.flatMap(\.errors) == errors, "\(out.events)")
            try check(out.firstErrorOffset == 1 && out.errorCount == errors.count && out.confidence < 0.25)
            try check(out.events.last?.bytes == [1,2] && out.events.last?.fields["header"] == "0x03")
            try check(out.details["syncs"] == "2" && out.details["overflows"] == "1")
            let score = try decode(trace,encoding,baud:1e6,limit:0)
            try check(score.errorCount == errors.count && score.confidence == out.confidence)
        }
        var nrz = TestSWO()
        nrz.run(true,8)
        nrz.nrz(1)
        nrz.nrz(255,bad:true)
        nrz.run(true,4)
        nrz.run(false,28)
        nrz.run(true,6)
        nrz.run(false,6)
        let errors = try decode(nrz.signal(10),baud:1e6)
        try check(errors.events.flatMap(\.errors) == ["truncated","framing","break","truncated"], "\(errors)")
        var man = TestSWO()
        man.run(false,4)
        man.manchester([])
        man.manchester([1,65,1,66,1,67,1,68,1])
        man.run(false,12)
        man.manchester([1,65])
        man.cells.removeLast(3)
        let invalid = try decode(man.signal(10),.manchester,baud:1e6)
        try check(invalid.events.first?.errors == ["emptyGroup"] && invalid.events.last?.errors == ["truncated"],"\(invalid)")
        try check(invalid.events.flatMap(\.errors).contains("missingStop") && invalid.confidence == 0)
        let short = LogicSignal(bits:[1,0],rateHz:10e6)
        for encoding in SWOEncoding.allCases {
            let tiny = try decode(short,encoding,baud:1e6)
            try check(tiny.confidence == 0)
            for bad in [Double.nan, .infinity, 0, -1, 3e6] {
                do { _ = try decode(short,encoding,baud:bad); fatalError("bad baud") } catch is ScopeError {}
            }
        }
    }

    static func stress() throws {
        var stream = TestSWO()
        for b in sync { stream.nrz(b) }
        for _ in 0..<24_997 { stream.nrz(1); stream.nrz(65) }
        let signal = stream.signal(4)
        let out = try decode(signal,offset:24_996,limit:8)
        try check(signal.count == 2_000_000 && out.total == 24_998 && out.errorCount == 0 && out.confidence > 0.98)
        try check(out.events.flatMap(\.bytes) == [65,65] && out.events.last?.first == 1_999_920)
        try check(out.details["text0"]?.utf8.count == 256)
        try check(out.details["text0Bytes"] == "24997" && out.details["text0Truncated"] == "true")
        var group = TestSWO()
        group.run(false,6)
        group.manchester(sync + [1,65])
        for _ in 1..<3787 { group.manchester([1,65,1,66,1,67,1,68]) }
        group.run(false,500_000-group.cells.count)
        let second = group.signal(8)
        let decoded = try decode(second,.manchester,offset:15_142,limit:4)
        try check(second.count == 2_000_000 && decoded.total == 15_146 && decoded.errorCount == 0, "\(decoded)")
        try check(decoded.events.flatMap(\.bytes) == [65,66,67,68] && decoded.details["groups"] == "3787")
    }

    static func noise(_ trials: Int) throws {
        var state: UInt64 = 562
        func random(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 32) % n
        }
        for _ in 0..<trials {
            let bits = (0..<(1 + random(2048))).map { _ in UInt8(random(2)) }
            let signal = LogicSignal(bits:bits,rateHz:10e6)
            for encoding in SWOEncoding.allCases {
                for baud in [1e6,nil] {
                    let result = try decode(signal,encoding,baud:baud,limit:8)
                    try check(result.confidence < 0.3,"\(result)")
                }
            }
        }
    }

    static func main() throws {
        try example()
        try both()
        try clocks()
        try malformed()
        try stress()
        try noise(CommandLine.arguments.contains("--extended") ? 2000 : 16)
        print("SWO NRZ/Manchester, ITM packets, timing, errors, streaming and 2M paging passed")
    }
}
