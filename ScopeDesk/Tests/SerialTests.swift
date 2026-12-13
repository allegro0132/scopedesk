import Foundation

/// Independent transmitter, using a fractional clock and explicit bit cells.
/// None of the parity or checksum tests derive expected bytes from the decoder.
private struct SerialFixture {
    var cells: [UInt8] = []
    mutating func run(_ level: UInt8, _ length: Int) {
        cells.append(contentsOf: repeatElement(level, count: length))
    }
    mutating func word(_ value: Int, bits: Int = 8, parity: LogicParity = .none,
                       stops: Int = 1, badParity: Bool = false, badStop: Int? = nil) {
        cells.append(0)
        var check: UInt8 = parity == .odd ? 1 : 0
        for i in 0..<bits {
            let b = UInt8((value >> i) & 1)
            cells.append(b)
            check ^= b
        }
        if parity != .none { cells.append(badParity ? check ^ 1 : check) }
        for i in 0..<stops { cells.append(i == badStop ? 0 : 1) }
    }
    mutating func lin(_ pid: Int, _ payload: [Int], _ checksum: Int, sync: Int = 0x55,
                      breakLength: Int = 13, gap: Int = 0, badPIDStop: Bool = false) {
        run(0, breakLength)
        run(1, 1)
        word(sync)
        word(pid, badStop: badPIDStop ? 0 : nil)
        run(1, gap)
        for b in payload { word(b) }
        word(checksum)
        run(1, 4)
    }
    func signal(_ period: Double, baud: Double = 115_200, inverted: Bool = false) -> LogicSignal {
        let count = Int(ceil(Double(cells.count) * period))
        var bits = [UInt8]()
        bits.reserveCapacity(count)
        for sample in 0..<count {
            let bit = cells[min(cells.count - 1, Int(Double(sample) / period))]
            bits.append(inverted ? 1 - bit : bit)
        }
        return LogicSignal(bits: bits, rateHz: period * baud)
    }
}

@main
struct SerialTests {
    static func check(_ result: @autoclosure () throws -> Bool, _ label: String = "", line: UInt = #line) throws {
        if try !result() { throw ScopeError("SerialTests.swift:\(line) \(label)") }
    }

    static func decode(_ signal: LogicSignal, _ options: LogicOptions = LogicOptions(),
                       offset: Int = 0, limit: Int = 256) throws -> LogicOutput {
        let out = try LogicDecode.serial(signal, options: options, offset: offset, limit: limit)
        try check(out.events.count == min(limit, max(0, out.total - offset)))
        try check((0...1).contains(out.confidence) && out.errorCount <= out.total)
        var end = 0
        for event in out.events {
            try check(event.first >= end && event.count > 0 && event.first + event.count <= signal.count)
            end = event.first + event.count
        }
        return out
    }

    static func examples() throws {
        for bus in [LogicBus.uart, .rs232, .lin] {
            let bits = LogicDecode.serialExample(bus)["A0"]!
            try check(bits.first == (bus == .rs232 ? 0 : 1))
            let trace = LogicSignal(bits: bits, rateHz: 10_000_000)
            let options = LogicOptions(bus: bus)
            let output = try decode(trace, options)
            let rate: Double = bus == .lin ? 19_200 : 115_200
            try check(output.baud == rate && output.errorCount == 0 && output.confidence > 0.9,
                      "\(bus): \(output)")
            try check(output.events.first?.first == Int((3e7 / rate).rounded()))
            if bus == .lin {
                try check(output.total == 2 && output.details["baudSource"] == "sync")
                let first = output.events[0], second = output.events[1]
                try check(first.kind == "frame" && first.fields["id"] == "0x12" && first.fields["pid"] == "0x92")
                try check(first.fields["checksumModel"] == "enhanced" && first.fields["checksum"] == "0xCF")
                try check(first.bytes == [0x34, 0x56, 0x78, 0x9a])
                try check(second.fields["id"] == "0x31" && second.fields["checksumModel"] == "classic")
                try check(second.bytes == [0x4a, 0x55, 0x93, 0xe5])
                try check(try decode(trace).confidence < output.confidence)
            } else {
                let expected = bus == .uart ? "ScopeDesk UART\r\n" : "ScopeDesk RS232\r\n"
                try check(output.events.flatMap(\.bytes) == expected.utf8.map(Int.init))
                try check(output.events[0].kind == "byte" && output.events[0].fields["ascii"] == "S")
                let reverse = try decode(trace, LogicOptions(bus: bus == .uart ? .rs232 : .uart))
                try check(reverse.confidence < output.confidence)
                try check(try decode(trace, LogicOptions(bus: .lin)).confidence < 0.3)
            }
            let page = try decode(trace, options, offset: 1, limit: 1)
            try check(page.events == [output.events[1]] && page.total == output.total)
            try check(page.confidence == output.confidence && page.baud == rate)
            let empty = try decode(trace, options, offset: output.total)
            try check(empty.events.isEmpty && empty.total == output.total)
            let score = try decode(trace, options, limit: 0)
            try check(score.events.isEmpty && score.confidence == output.confidence && score.total == output.total)
        }
    }

    static func formats() throws {
        for bits in 5...8 {
            for parity in LogicParity.allCases {
                for stops in 1...2 {
                    let bytes = [0, 1, 2, 7, 13, 31, 0xa9, 0xaa, 0xff, 0x55, 0x80].map { $0 & ((1 << bits) - 1) }
                    var fixture = SerialFixture()
                    fixture.run(1, 3)
                    for b in bytes { fixture.word(b, bits: bits, parity: parity, stops: stops) }
                    fixture.run(1, 2)
                    for bus in [LogicBus.uart, .rs232] {
                        let signal = fixture.signal(1_000_000.0 / 57_600, baud: 57_600, inverted: bus == .rs232)
                        for baud in [nil, 57_600.0] {
                            let opts = LogicOptions(bus: bus, baud: baud, dataBits: bits, parity: parity, stopBits: stops)
                            let out = try decode(signal, opts)
                            try check(out.baud == 57_600 && out.errorCount == 0 && out.events.flatMap(\.bytes) == bytes,
                                      "\(opts) \(out)")
                            try check(out.confidence > 0.9 && out.details["validBytes"] == String(bytes.count))
                        }
                    }
                }
            }
        }
    }

    static func baudDetection() throws {
        var source = SerialFixture()
        source.run(1, 5)
        let bytes = (0..<64).map { ($0 * 137 + 3) % 256 }
        for (i, byte) in bytes.enumerated() {
            source.word(byte)
            if i % 8 == 1 { source.run(1, 34) }
        }
        source.run(1, 3)
        for p in [4.0, 4.08, 4.4, 4.7, 5.25, 6.9, 7.49, 8.5, 10.2, 16.0, 43.4, 86.8, 703.9] {
            let out = try decode(source.signal(p, baud: 12_345))
            try check(abs((out.baud ?? 0) / 12_345 - 1) < 0.01 &&
                      out.confidence > 0.88 && out.events.flatMap(\.bytes) == bytes,
                      "period=\(p), baud=\(String(describing: out.baud)), details=\(out.details)")
        }
        var training = SerialFixture()
        training.run(1, 1)
        for _ in 0..<32 { training.word(0x55) }
        let clock = try decode(training.signal(20))
        try check(clock.total == 32 && clock.confidence < 0.5 && clock.details["ambiguity"] == "repeatedSymbol")
    }

    static func errors() throws {
        var fixture = SerialFixture()
        fixture.run(1, 3)
        fixture.word(0x55, parity: .odd, stops: 2)
        fixture.word(0x32, parity: .odd, stops: 2, badParity: true)
        fixture.word(0xa7, parity: .odd, stops: 2, badStop: 0)
        fixture.word(0xff, parity: .odd, stops: 2, badStop: 1)
        fixture.run(1, 1)
        fixture.run(0, 16)
        fixture.run(1, 2)
        fixture.word(0x9d, parity: .odd, stops: 2)
        fixture.run(0, 4)
        let options = LogicOptions(baud: 115_200, parity: .odd, stopBits: 2)
        let trace = fixture.signal(16)
        let out = try decode(trace, options)
        try check(out.total == 7 && out.errorCount == 4 && out.confidence < 0.3, "\(out)")
        let e = out.events
        try check(e[0].first == 48 && e[0].count == 192 && e[0].fields["parityBit"] == "1")
        try check(e[1].errors == ["parity"] && e[1].bytes == [0x32])
        try check(e[2].errors == ["framing"] && e[3].errors == ["framing"])
        try check(e[4].kind == "break" && e[4].count == 16 * 16 && e[4].bytes.isEmpty)
        try check(e[5].bytes == [0x9d] && e[5].errors.isEmpty)
        try check(e[6].kind == "truncated" && e[6].count == 64 && e[6].errors == ["truncated"])
        let page = try decode(trace, options, offset: 3, limit: 2)
        try check(page.events == Array(e[3...4]) && page.details == out.details && page.errorCount == out.errorCount)
        var bits = trace.bits
        bits[8] = 0
        bits[48 + 16 + 8] ^= 1
        let noisy = try decode(LogicSignal(bits: bits, rateHz: trace.rateHz), options)
        try check(noisy.events == out.events && noisy.details["ignoredGlitches"] == "1")
        let clipped = try decode(LogicSignal(bits: Array(trace.bits.prefix(48 + 191 - 2)), rateHz: trace.rateHz), options)
        try check(clipped.events.first?.kind == "truncated" && clipped.confidence == 0)
        let tiny = try decode(LogicSignal(bits: [1, 1, 0], rateHz: 10), LogicOptions(baud: 0.5))
        try check(tiny.events.first?.first == 2 && tiny.events.first?.kind == "truncated")
    }

    static func lin() throws {
        let eight = [0xff, 0, 1, 2, 3, 4, 5, 6]
        var valid = SerialFixture()
        for n in 1...8 {
            valid.lin(0x92, Array(repeating: 0, count: n), 0xff, gap: n % 3)
        }
        valid.lin(0x3c, eight, 0xea)
        valid.lin(0x7d, eight, 0xea)
        valid.lin(0x92, [0xff], 0)
        let options = LogicOptions(bus: .lin)
        let result = try decode(valid.signal(1000.0 / 9.6, baud: 9600), options)
        try check(result.baud == 9600 && result.total == 11 && result.errorCount == 0, "\(result)")
        try check(result.confidence > 0.95 && result.events[0].first == 0)
        for n in 1...8 { try check(result.events[n - 1].bytes == Array(repeating: 0, count: n)) }
        try check(result.events[8].fields["diagnostic"] == "request" && result.events[9].fields["diagnostic"] == "response")

        var bad = SerialFixture()
        bad.run(1, 1)
        bad.lin(0x92, [1], 0xfe, sync: 0x51)
        bad.lin(0x12, [1], 0xfe)
        bad.lin(0x92, [1], 0x42)
        bad.lin(0x92, [1], 0xfe, breakLength: 11)
        bad.lin(0x3c, eight, 0xae)
        bad.lin(0x7d, [1], 0xfe)
        bad.lin(0xfe, [1], 0xfe)
        bad.lin(0x92, [1], 0xfe, badPIDStop: true)
        bad.lin(0x92, Array(repeating: 0, count: 9), 0xff)
        bad.run(0, 13)
        bad.run(1, 1)
        bad.word(0x55)
        bad.word(0x92)
        bad.word(0x78)
        bad.run(0, 4)
        let trace = bad.signal(10, baud: 19_200)
        let out = try decode(trace, options)
        let expected = ["sync", "pidParity", "checksum", "shortBreak", "checksum", "diagnosticLength",
                        "reservedId", "framing", "length", "truncated"]
        try check(out.total == expected.count && out.errorCount == out.total && out.confidence == 0, "\(out)")
        for i in expected.indices { try check(out.events[i].errors.contains(expected[i]), "\(out.events[i])") }
        try check(out.events[1].fields["expectedPID"] == "0x92")
        try check(out.events[2].fields["expectedClassic"] == "0xFE" && out.events[2].fields["expectedEnhanced"] == "0x6C")
        try check(out.events.last?.bytes == [0x78] && out.events.last?.fields["checksum"] == nil)
        let page = try decode(trace, LogicOptions(bus: .lin, baud: 19_200), offset: 9, limit: 1)
        try check(page.events == Array(out.events.suffix(1)) && page.errorCount == out.errorCount)
    }

    static func rejection() throws {
        let short = LogicSignal(bits: [1, 1, 0, 1, 1], rateHz: 10)
        for options in [LogicOptions(bus: .spi), LogicOptions(baud: 0), LogicOptions(baud: .infinity),
                        LogicOptions(baud: .nan), LogicOptions(baud: 3), LogicOptions(dataBits: 4),
                        LogicOptions(dataBits: 9), LogicOptions(stopBits: 0), LogicOptions(stopBits: 3)] {
            do { _ = try decode(short, options); fatalError("bad options accepted") } catch is ScopeError {}
        }
        for (offset, limit) in [(-1, 1), (Int.max, 1), (0, -1), (0, 4097)] {
            do {
                _ = try LogicDecode.serial(short, options: LogicOptions(), offset: offset, limit: limit)
                fatalError("invalid paging")
            } catch is ScopeError {}
        }
        for bad in [LogicSignal(bits: [], rateHz: 1), LogicSignal(bits: [0, 2], rateHz: 1),
                    LogicSignal(bits: [0, 1], rateHz: .nan), LogicSignal(bits: [0, 1], rateHz: 0)] {
            do {
                _ = try LogicDecode.serial(bad, options: LogicOptions(), offset: 0, limit: 1)
                fatalError("invalid input")
            } catch is ScopeError {}
        }
        let noClock = try decode(short)
        try check(noClock.total == 0 && noClock.confidence == 0)
        let idle = try decode(LogicSignal(bits: Array(repeating: 1, count: 200), rateHz: 1_000_000))
        try check(idle.baud == nil && idle.total == 0 && idle.confidence == 0)
        var state: UInt64 = 17
        var noise = [UInt8]()
        for _ in 0..<32_768 {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            noise.append(UInt8(state >> 63))
        }
        let signal = LogicSignal(bits: noise, rateHz: 1_000_000)
        for bus in [LogicBus.uart, .rs232, .lin] {
            for baud in [nil, 115_200.0] {
                let result = try decode(signal, LogicOptions(bus: bus, baud: baud), limit: 4)
                try check(result.confidence < 0.25, "\(result)")
            }
        }
    }

    static func stress() throws {
        var source = SerialFixture()
        for n in 0..<50_000 { source.word(n & 255) }
        let trace = source.signal(4, baud: 250_000)
        let out = try decode(trace, offset: 49_997, limit: 3)
        try check(trace.count == 2_000_000 && out.total == 50_000 && out.errorCount == 0)
        try check(out.events.flatMap(\.bytes) == [77, 78, 79] && out.events.last?.first == 1_999_960)
        try check(out.baud == 250_000 && out.confidence > 0.9)
    }

    static func variations(_ count: Int) throws {
        var state: UInt64 = 903
        func random(_ max: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 32) % max
        }
        for _ in 0..<count {
            let period = 4.0 + Double(random(2400)) / 100
            let width = 5 + random(4), stops = 1 + random(2)
            let parity = LogicParity.allCases[random(3)]
            let bytes = (0..<24).map { _ in random(1 << width) }
            let option = LogicOptions(dataBits: width, parity: parity, stopBits: stops)
            var capture = SerialFixture()
            capture.run(1, 2 + random(20))
            for b in bytes {
                capture.word(b, bits: width, parity: parity, stops: stops)
                capture.run(1, random(4))
            }
            capture.run(1, 1)
            let out = try decode(capture.signal(period, baud: 23_670), option)
            try check(out.total == bytes.count && out.errorCount == 0 && out.events.flatMap(\.bytes) == bytes,
                      "at \(period) samples/bit \(option) \(out.details) \(bytes) decoded \(out.events.flatMap(\.bytes))")
        }
    }

    static func main() throws {
        try examples()
        try formats()
        try baudDetection()
        try errors()
        try lin()
        try rejection()
        try stress()
        try variations(CommandLine.arguments.contains("--extended") ? 5000 : 16)
        print("UART/RS232/LIN timing, parity, checksum, malformed frames and 2M paging passed")
    }
}
