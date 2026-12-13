import Foundation

/// Independent bit-cell transmitter. All Modbus vectors include their
/// expected CRC on the wire. No checksum or clock code is shared with the DUT.
private struct IndustrialTrace {
    var cells = [UInt8]()

    mutating func run(_ bit: UInt8, _ count: Int) {
        cells.append(contentsOf: repeatElement(bit, count: count))
    }

    mutating func byte(_ value: Int, parity: LogicParity = .none, stops: Int = 1,
                       badParity: Bool = false, badStop: Int? = nil) {
        cells.append(0)
        var check: UInt8 = parity == .odd ? 1 : 0
        for k in 0..<8 {
            let bit = UInt8((value >> k) & 1)
            cells.append(bit)
            check ^= bit
        }
        if parity != .none { cells.append(badParity ? check ^ 1 : check) }
        for i in 0..<stops { cells.append(badStop == i ? 0 : 1) }
    }

    mutating func frame(_ data: [Int], silence: Int = 40, parity: LogicParity = .none, stops: Int = 1) {
        for b in data { byte(b, parity: parity, stops: stops) }
        run(1, silence)
    }

    mutating func packet(_ data: [Int], start: Int = 0, gap: Int = 3, low: Int = 25) {
        run(0, low)
        run(1, gap)
        byte(start, stops: 2)
        for b in data { byte(b, stops: 2) }
    }

    func signal(_ baud: Double, period: Double = 8) -> LogicSignal {
        let count = Int(ceil(Double(cells.count) * period))
        let bits = (0..<count).map { cells[min(cells.count - 1, Int(Double($0) / period))] }
        return LogicSignal(bits: bits, rateHz: period * baud)
    }
}

@main
struct IndustrialTests {
    private static let query = [1,3,0,0,0,2,0xc4,0x0b]
    private static let reply = [1,3,4,0,10,0,20,0xda,0x3e]
    private static let rtu = LogicOptions(bus: .modbus)
    private static let dmx = LogicOptions(bus: .dmx512)

    static func check(_ value: @autoclosure () throws -> Bool, _ description: @autoclosure () -> String = "",
                      line: UInt = #line) throws {
        if try !value() { throw ScopeError("IndustrialTests.swift:\(line) \(description())") }
    }

    private static func decode(_ signal: LogicSignal, _ options: LogicOptions, offset: Int = 0,
                               limit: Int = 1024) throws -> LogicOutput {
        let out = try LogicDecode.industrial(signal, options: options, offset: offset, limit: limit)
        try check((0...1).contains(out.confidence) && out.total >= out.errorCount)
        try check(out.events.count == min(limit, max(0, out.total - offset)))
        var end = 0
        for item in out.events {
            try check(item.first >= end && item.count > 0 && item.first + item.count <= signal.count)
            try check(item.bytes.count <= (options.bus == .modbus ? 256 : 1))
            end = item.first + item.count
        }
        return out
    }

    static func examples() throws {
        for options in [rtu, dmx] {
            let signals = LogicDecode.industrialExample(options.bus)
            let signal = LogicSignal(bits: signals["A0"]!, rateHz: 10_000_000)
            let out = try decode(signal, options)
            try check(out.errorCount == 0 && out.confidence > 0.98, "\(out.details) \(out.events.prefix(2))")
            let uart = try LogicDecode.serial(signal, options: LogicOptions(), offset: 0, limit: 0)
            try check(out.confidence > uart.confidence)
            let wrong = try decode(signal, options.bus == .modbus ? dmx : rtu, limit: 0)
            try check(wrong.confidence < 0.25, "\(wrong)")
            if options.bus == .modbus {
                try check(out.total == 2 && out.baud == 19_200 && out.details["format"] == "8N1")
                try check(out.details["baudSource"] == "edges" && out.events.map(\.bytes) == [query, reply])
                let a = out.events[0], b = out.events[1]
                try check(a.kind == "frame" && a.first == 20_833 && a.count == 41_667)
                try check(a.fields["function"] == "0x03" && a.fields["address"] == "1")
                try check(a.fields["crc"] == "0x0BC4" && a.fields["crcOK"] == "true")
                try check(a.fields["startAddress"] == "0" && a.fields["quantity"] == "2")
                try check(a.fields["direction"] == "request" && b.fields["direction"] == "response")
                try check(b.fields["registers"] == "10,20" && b.fields["crc"] == "0x3EDA")
                try check(a.fields["silenceBefore"] == "true" && b.fields["silenceAfter"] == "true")
            } else {
                try check(out.total == 513 && out.baud == 250_000 && out.details["format"] == "8N2")
                let header = out.events[0]
                try check(header.kind == "startCode" && header.bytes == [0] && header.first == 1_280)
                try check(header.fields["breakUS"] == "100.0" && header.fields["mabUS"] == "12.0")
                try check(header.fields["slot"] == "0" && header.fields["packet"] == "1")
                for i in 1...512 {
                    let item = out.events[i]
                    try check(item.kind == "slot" && item.first == 1_280 + 440 * i && item.count == 440)
                    try check(item.fields["slot"] == String(i) && item.bytes == [min(i - 1, 512 - i)])
                }
            }
            for (offset, limit) in [(0, 0), (0, 1), (1, 1), (511, 20), (out.total, 1)] {
                let page = try decode(signal, options, offset: offset, limit: limit)
                try check(page.events == Array(out.events.dropFirst(offset).prefix(limit)))
                try check(page.confidence == out.confidence && page.details == out.details && page.total == out.total)
            }
        }
    }

    static func formats() throws {
        for parity in LogicParity.allCases {
            for stops in 1...2 {
                var source = IndustrialTrace()
                source.run(1, 210)
                source.frame(query, silence: 210, parity: parity, stops: stops)
                source.frame(reply, silence: 210, parity: parity, stops: stops)
                let auto = LogicOptions(bus: .modbus, parity: parity, stopBits: stops)
                for period in [4.0, 4.025, 4.2, 4.5, 4.9, 5.25, 6.1, 7.5, 9.3, 10.08, 19.5, 123.45] {
                    let out = try decode(source.signal(19_200, period: period), auto)
                    try check(out.events.map(\.bytes) == [query, reply] && out.errorCount == 0,
                              "\(auto) period=\(period) \(out)")
                }
                for baud in [9_600.0, 19_200, 38_400, 57_600, 115_200] {
                    let signal = source.signal(baud, period: 1e6 / baud)
                    for specified in [nil, baud] {
                        let options = LogicOptions(bus: .modbus, baud: specified, parity: parity, stopBits: stops)
                        let out = try decode(signal, options)
                        try check(out.baud == baud && out.events.map(\.bytes) == [query, reply] && out.errorCount == 0,
                                  "\(options) \(out)")
                        try check(out.details["timing"] == (baud > 19_200 ? "fixed" : "character"))
                        try check(out.confidence > 0.95, "\(out)")
                    }
                }
            }
        }
    }

    static func rtuTiming() throws {
        for (baud, t15, t35) in [(19_200.0, 15, 35), (40_000.0, 30, 70)] {
            var source = IndustrialTrace()
            for gap in [t15, t15 + 1, t35 - 1] {
                source.frame(Array(query.prefix(4)), silence: gap)
                source.frame(Array(query.suffix(4)), silence: t35)
            }
            source.frame(reply, silence: 0)
            let options = LogicOptions(bus: .modbus, baud: baud)
            let signal = source.signal(baud)
            let out = try decode(signal, options)
            try check(out.total == 4 && out.errorCount == 2, "\(out)")
            try check(out.events[0].fields["silenceBefore"] == "false")
            try check(out.events[3].fields["silenceAfter"] == "false")
            try check(out.events[1].errors == ["interCharacterGap"] && out.events[2].errors == ["interCharacterGap"])
            try check(out.events.allSatisfy { $0.fields["crcOK"] == "true" })
            let score = try decode(signal, options, limit: 0)
            try check(score.confidence == out.confidence && score.errorCount == 2)
        }
    }

    static func rtuPDU() throws {
        let frames: [[Int]] = [
            [1,0x83,2,0xc0,0xf1],
            [1,6,1,0,0,10,8,0x31],
            [1,0x10,0,0,0,2,4,0,10,0,20,0xd3,0xa2],
            [1,0x10,0,0,0,2,0x41,0xc8],
            [1,1,3,0,0,4,0x3d,0x8d],
            [1,2,1,15,0xe1,0x8c],
            [0,5,0,1,255,0,0xdc,0x2b],
            [1,0x0f,0,0,0,8,1,97,0x3f,0x7d],
            [1,4,2,255,255,0xb8,0x80],
            [1,0x11,0xc0,0x2c],
            [1,3,18] + Array(0..<18) + [0x79,0xe0]
        ]
        var source = IndustrialTrace()
        for f in frames { source.frame(f) }
        let out = try decode(source.signal(19_200), rtu)
        try check(out.errorCount == 0 && out.events.map(\.bytes) == frames, "\(out)")
        let fields = out.events.map(\.fields)
        try check(fields[0]["exception"] == "0x02" && fields[0]["requestFunction"] == "0x03")
        try check(fields[1]["startAddress"] == "256" && fields[1]["value"] == "10")
        try check(fields[1]["direction"] == "requestOrEcho" && fields[2]["registers"] == "10,20")
        try check(fields[3]["direction"] == "response" && fields[4]["direction"] == "ambiguous")
        try check(fields[5]["byteCount"] == "1" && fields[6]["broadcast"] == "true")
        try check(fields[7]["quantity"] == "8" && fields[8]["registers"] == "65535")
        try check(fields[9]["direction"] == "unknown")
        try check(fields[10]["quantity"] == "9" && fields[10]["registers"]?.split(separator: ",").count == 8)
    }

    static func rtuErrors() throws {
        let full = [1,0x41] + Array(repeating: 0x55, count: 252) + [14,0xc5]
        let bad: [([Int], String)] = [
            (full + [0], "length"),
            ([1,3,0], "length"),
            (Array(query.dropLast()) + [0], "crc"),
            ([1,3,0,0,0,0,0x45,0xca], "quantity"),
            ([1,3,255,255,0,2,0xc4,0x2f], "addressRange"),
            ([1,4,1,2,0xc0,0x48], "byteCount"),
            ([255,3,0,0,0,2,0xd1,0xd5], "address"),
            ([0,3,0,0,0,2,0xc5,0xda], "broadcast"),
            ([1,5,0,2,1,0,0x6d,0x9a], "coilValue"),
            ([1,0x10,0,0,0,2,3,0,10,0,20,0x66,0x62], "byteCount"),
            ([1,0,0,0x20,0], "function")
        ]
        var source = IndustrialTrace()
        source.frame(full)
        for (bytes, _) in bad { source.frame(bytes) }
        let out = try decode(source.signal(19_200), rtu)
        try check(out.total == bad.count + 1 && out.errorCount == bad.count)
        try check(out.events[0].bytes == full && out.events[0].fields["crcOK"] == "true")
        try check(out.events[1].bytes.count == 256 && out.events[1].fields["length"] == "257")
        try check(out.events[1].fields["crc"] == nil && out.events[3].fields["expectedCRC"] == "0x0BC4")
        for (item, expected) in zip(out.events.dropFirst(), bad) { try check(item.errors == [expected.1], "\(item)") }

        var faulty = IndustrialTrace()
        for (i, b) in query.enumerated() {
            faulty.byte(b, parity: .even, stops: 2, badParity: i == 1, badStop: i == 7 ? 0 : nil)
        }
        faulty.run(1, 50)
        faulty.run(0, 20)
        faulty.run(1, 50)
        faulty.frame(query, silence: 0, parity: .even, stops: 2)
        faulty.run(0, 5)
        let options = LogicOptions(bus: .modbus, baud: 19_200, parity: .even, stopBits: 2)
        let errors = try decode(faulty.signal(19_200), options)
        try check(errors.total == 3 && errors.errorCount == 3 && errors.confidence == 0)
        try check(errors.events[0].errors == ["parity","framing"] && errors.events[0].fields["crcOK"] == "true")
        try check(errors.events[1].errors.contains("break") && errors.events[2].errors == ["truncated"])
        try check(errors.events[2].fields["crc"] == nil)
    }

    static func dmxTiming() throws {
        var data = IndustrialTrace()
        data.run(1, 3)
        data.packet([255, 128, 64], gap: 2, low: 22)
        data.run(1, 299 - 68)
        data.packet([0, 1, 2], start: 0xcc)
        data.run(1, 298 - 72)
        data.packet([250])
        data.run(1, 290)
        data.packet([])
        let signal = data.signal(250_000)
        let out = try decode(signal, dmx)
        try check(out.total == 11 && out.errorCount == 2 && out.details["validPackets"] == "3", "\(out)")
        let e = out.events
        try check(e[0].fields["breakUS"] == "88.0" && e[0].fields["mabUS"] == "8.0")
        try check(e[0].fields["timing"] == "receiverOnly" && e[4].fields["timing"] == "receiverOnly")
        try check(e[4].fields["breakToBreakUS"] == "1196.0" && e[4].fields["startCode"] == "0xCC")
        try check(e[5].fields["slot"] == "1" && e[5].fields["packet"] == "2" && e[5].fields["startCode"] == "0xCC")
        try check(e[8].errors == ["breakToBreak"] && e[9].errors == ["discarded"])
        try check(e[10].kind == "startCode" && e[10].errors.isEmpty)
        let score = try decode(signal, dmx, limit: 0)
        try check(score.confidence == out.confidence && score.errorCount == out.errorCount)
        let page = try decode(signal, dmx, offset: 6, limit: 4)
        try check(page.events == Array(e[6..<10]) && page.details == out.details)

        for period in [4.0, 4.3, 5.7, 11.111, 40.0] {
            var packet = IndustrialTrace()
            packet.packet([4, 5, 6, 7, 8, 9], gap: 2, low: 22)
            packet.run(1, 2)
            let p = try decode(packet.signal(250_000, period: period), dmx)
            try check(p.total == 7 && p.errorCount == 0 && p.events.flatMap(\.bytes) == [0,4,5,6,7,8,9], "\(p)")
            try check(p.events[0].fields["startObserved"] == "false")
        }
    }

    static func dmxMalformed() throws {
        var broken = IndustrialTrace()
        broken.run(1, 2)
        broken.packet([1], low: 21)
        broken.run(1, 320)
        broken.packet([2], gap: 1)
        broken.run(1, 320)
        broken.run(0, 24)
        broken.run(1, 320)
        broken.packet([3])
        broken.byte(255, stops: 2, badStop: 0)
        broken.byte(4, stops: 2)
        broken.run(1, 320)
        broken.packet([5])
        broken.byte(255, stops: 2, badStop: 1)
        broken.run(1, 3)
        broken.byte(6, stops: 2)
        broken.run(1, 320)
        broken.packet([7])
        broken.run(0, 6)
        let out = try decode(broken.signal(250_000), dmx)
        try check(out.total == 16 && out.errorCount == 10 && out.confidence == 0, "\(out)")
        let e = out.events
        try check(e[0].errors == ["shortBreak"] && e[2].errors == ["shortMAB"])
        try check(e[4].kind == "break" && e[4].errors == ["missingStartCode"])
        for i in [7, 11] {
            try check(e[i].errors == ["framing"] && e[i].bytes == [255])
            try check(e[i+1].errors == ["discarded"] && !e[i+1].bytes.isEmpty)
        }
        try check(e[15].errors == ["truncated"] && e[15].bytes.isEmpty)
        var overflow = IndustrialTrace()
        overflow.packet(Array(repeating: 255, count: 513))
        let tail = try decode(overflow.signal(250_000), dmx, offset: 512, limit: 2)
        try check(tail.total == 514 && tail.errorCount == 1 && tail.events[1].fields["slot"] == "513")
        try check(tail.events[1].errors == ["slotOverflow"])
        var stray = IndustrialTrace()
        for n in 0..<30 { stray.byte(n, stops: 2) }
        let noBreak = try decode(stray.signal(250_000), dmx)
        try check(noBreak.total == 0 && noBreak.details["reason"] == "noBreak")
        var paused = IndustrialTrace()
        paused.run(1, 4)
        paused.packet([1, 2, 3])
        paused.run(1, 250_000)
        paused.packet([4])
        let delay = try decode(paused.signal(250_000, period: 4), dmx)
        try check(delay.events[4].fields["mbbUS"] == "1000000.0" && delay.events[4].errors == ["timeout"])
    }

    static func rejection() throws {
        let short = LogicSignal(bits: [1, 0, 1, 1, 0], rateHz: 1_000_000)
        for options in [LogicOptions(), LogicOptions(bus: .modbus, baud: 0),
                        LogicOptions(bus: .modbus, baud: .infinity), LogicOptions(bus: .modbus, baud: 250_001),
                        LogicOptions(bus: .modbus, dataBits: 7), LogicOptions(bus: .modbus, stopBits: 3),
                        LogicOptions(bus: .dmx512, baud: 115_200)] {
            do { _ = try decode(short, options); fatalError("invalid options accepted") } catch is ScopeError {}
        }
        for options in [dmx, rtu] {
            for signal in [LogicSignal(bits: [], rateHz: 1e6), LogicSignal(bits: [0, 2], rateHz: 1e6),
                           LogicSignal(bits: [0, 1], rateHz: .nan), LogicSignal(bits: [0, 1], rateHz: 0)] {
                do { _ = try decode(signal, options); fatalError("invalid trace accepted") } catch is ScopeError {}
            }
            for (offset, limit) in [(-1, 0), (2_000_001, 1), (0, -1), (0, 4097)] {
                do {
                    _ = try LogicDecode.industrial(short, options: options, offset: offset, limit: limit)
                    fatalError("invalid page accepted")
                } catch is ScopeError {}
            }
            let idle = try decode(LogicSignal(bits: [1, 1, 1, 1, 1], rateHz: 1e6), options)
            try check(idle.total == 0 && idle.confidence == 0)
        }
    }

    static func stress() throws {
        var packets = IndustrialTrace()
        let payload = (0..<512).map { $0 & 255 }
        packets.run(1, 10)
        var count = 0
        while packets.cells.count + 28 + 513 * 11 <= 500_000 {
            packets.packet(payload)
            count += 1
        }
        packets.run(1, 500_000 - packets.cells.count)
        let trace = packets.signal(250_000, period: 4)
        let out = try decode(trace, dmx, offset: count * 513 - 2, limit: 4)
        try check(trace.count == 2_000_000 && out.total == count * 513 && out.errorCount == 0)
        try check(out.events.flatMap(\.bytes) == [254, 255] && out.events.last?.fields["packet"] == String(count))
        try check(out.confidence > 0.98 && out.details["validPackets"] == String(count))
        var giant = IndustrialTrace()
        for _ in 0..<50_000 { giant.byte(0x55) }
        let overrun = try decode(giant.signal(19_200, period: 4), rtu)
        try check(overrun.total == 1 && overrun.events[0].errors == ["length"])
        try check(overrun.events[0].bytes.count == 256 && overrun.events[0].fields["length"] == "50000")
    }

    static func noise(_ runs: Int) throws {
        var state: UInt64 = 17
        func random(_ n: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int(state >> 32) % n
        }
        for _ in 0..<runs {
            let bits = (0..<(32 + random(2048))).map { _ in UInt8(random(2)) }
            let signal = LogicSignal(bits: bits, rateHz: 1e6)
            for options in [dmx, rtu, LogicOptions(bus: .modbus, baud: 250_000)] {
                let out = try decode(signal, options, limit: 3)
                try check(out.confidence < 0.25, "\(out)")
            }
        }
    }

    static func main() throws {
        try examples()
        try formats()
        try rtuTiming()
        try rtuPDU()
        try rtuErrors()
        try dmxTiming()
        try dmxMalformed()
        try rejection()
        try stress()
        try noise(CommandLine.arguments.contains("--extended") ? 2000 : 20)
        print("Modbus RTU and DMX512 timing, framing, CRC, slots, errors and 2M paging passed")
    }
}
