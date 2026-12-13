import Foundation

@main
enum SynchronousTests {
    static let i2c = LogicOptions(bus: .i2c)
    static let spi = LogicOptions(bus: .spi, secondary: "B0", select: "B1")

    static func decode(_ samples: [String: [UInt8]], _ options: LogicOptions, rate: Double = 8e6,
                       offset: Int = 0, limit: Int = 256) throws -> LogicOutput {
        func signal(_ name: String) -> LogicSignal { LogicSignal(bits: samples[name]!, rateHz: rate) }
        let result = try LogicDecode.synchronous(signal("A0"), clock: signal("A1"),
                                                secondary: options.secondary.map(signal),
                                                select: options.select.map(signal), options: options,
                                                offset: offset, limit: limit)
        precondition((0...1).contains(result.confidence))
        precondition(result.events.count <= limit && result.total >= result.events.count)
        var first = 0
        for event in result.events {
            precondition(event.first >= first && event.count > 0)
            precondition(event.first + event.count <= samples["A0"]!.count)
            first = event.first
        }
        return result
    }

    static func examples() throws {
        for options in [i2c, spi] {
            let sample = LogicDecode.synchronousExample(options.bus)
            let full = try decode(sample, options, rate: 10e6)
            precondition(full.details["transactions"] == "3" && full.errorCount == 0)
            precondition(full.confidence > 0.9)
            if options.bus == .i2c {
                precondition(full.baud == 400_000 && full.total == 19)
                precondition(full.details["stretchCount"] == "1" && full.details["nacks"] == "3")
                precondition(full.events.flatMap(\.bytes) == [0xa0, 0x10, 0xa1, 0x33, 0x7e,
                                                             0xf4, 0xa5, 0x01, 0xf5, 0xc3, 0xd0])
            } else {
                precondition(full.baud == 1_000_000 && full.total == 18)
                precondition(full.events.compactMap { $0.fields["miso"] }.suffix(2) == ["0xA5", "0x5A"])
            }
            for offset in 0...(full.total + 1) {
                let page = try decode(sample, options, rate: 10e6, offset: offset, limit: 3)
                precondition(page.total == full.total && page.errorCount == full.errorCount)
                precondition(page.events == Array(full.events.dropFirst(offset).prefix(3)))
                precondition(page.baud == full.baud && page.details == full.details && page.confidence == full.confidence)
            }
            let onlyCounts = try decode(sample, options, rate: 10e6, limit: 0)
            precondition(onlyCounts.events.isEmpty && onlyCounts.total == full.total)
        }
    }

    // Independent wire vectors. Bit strings include the ninth clock explicitly.
    struct TwoWire {
        var d = [UInt8](repeating: 1, count: 12)
        var c = [UInt8](repeating: 1, count: 12)
        mutating func hold(_ sda: UInt8, _ scl: UInt8, _ count: Int = 4) {
            d += Array(repeating: sda, count: count)
            c += Array(repeating: scl, count: count)
        }
        mutating func bits(_ str: String, stretchFirst: Bool = false) {
            for (i, bit) in str.enumerated() {
                let value: UInt8 = bit == "1" ? 1 : 0
                hold(d.last!, 0, 1)
                hold(value, 0, i == 0 && stretchFirst ? 23 : 3)
                hold(value, 1)
            }
        }
        mutating func start() { hold(0, 1) }
        mutating func stop() { hold(0, 0); hold(0, 1); hold(1, 1, 10) }
        mutating func restart() { hold(1, 0); hold(1, 1); start() }
        func run() throws -> LogicOutput { try decode(["A0": d, "A1": c], i2c) }
    }

    static func i2cPackets() throws {
        var w = TwoWire()
        w.start()
        let addressFirst = w.d.count + 4
        w.bits("101101000")
        w.bits("101001100", stretchFirst: true)
        w.restart()
        w.bits("101101010")
        w.bits("000100100")
        w.bits("001101001")
        w.stop()
        let a = try w.run()
        precondition(a.errorCount == 0 && a.baud == 1_000_000)
        precondition(a.events.map(\.kind) == ["start", "address", "data", "restart", "address", "data", "data", "stop"])
        precondition(a.events[1].first == addressFirst && a.events[1].count == 68)
        precondition(a.events[1].fields["address"] == "0x5A" && a.events[1].fields["direction"] == "write")
        precondition(a.events[2].bytes == [0xa6] && a.events[2].fields["stretchLowSamples"] == "24")
        precondition(a.events[4].fields["direction"] == "read" && a.events[4].fields["ackBy"] == "target")
        precondition(a.events[5].fields["ackBy"] == "controller" && a.events[5].fields["ack"] == "ACK")
        precondition(a.events[6].bytes == [0x34] && a.events[6].fields["ack"] == "NACK")
        w.d[addressFirst - 1] = 0
        let timing = try w.run()
        precondition(timing.events[1].errors == ["dataChangedOnSample"])

        // 11110 11 0, 0x7B, repeated START, 11110 11 1 -> 0x37B.
        var ten = TwoWire()
        ten.start(); ten.bits("111101100011110110"); ten.restart(); ten.bits("111101110010101011"); ten.stop()
        let b = try ten.run()
        precondition(b.errorCount == 0 && b.events[1].fields["part"] == "header")
        precondition(b.events[1].fields["address"] == nil && b.events[2].fields["address"] == "0x37B")
        precondition(b.events[4].fields["address"] == "0x37B" && b.events[4].fields["addressBits"] == "10")
        precondition(b.events[5].fields["address"] == "0x37B" && b.events[5].bytes == [0x55])
        ten.start(); ten.bits("111101110"); ten.stop()
        let unmatched = try ten.run()
        precondition(unmatched.events.flatMap(\.errors) == ["unmatched10BitRead"])

        var mismatch = TwoWire()
        mismatch.start(); mismatch.bits("111101100011110110"); mismatch.restart()
        mismatch.bits("111100110"); mismatch.stop()
        let wrongHeader = try mismatch.run()
        precondition(wrongHeader.events.flatMap(\.errors) == ["unmatched10BitRead"])
    }

    static func i2cFaults() throws {
        for (bits, fault) in [("", "missingAddress"), ("1101", "partialByte"), ("10100101", "missingACK"),
                              ("111101000", "missing10BitLow"), ("010001001100101010", "dataAfterNACK"),
                              ("110001010000011110", "missingFinalNACK")] {
            var w = TwoWire()
            w.start(); w.bits(bits); w.stop()
            let result = try w.run()
            precondition(result.events.flatMap(\.errors) == [fault], "Unexpected \(result.events)")
            let paged = try decode(["A0": w.d, "A1": w.c], i2c, offset: 99)
            precondition(paged.errorCount == 1 && paged.events.isEmpty && paged.total == result.total)
        }
        var w = TwoWire()
        w.start(); w.bits("000100100101")
        let truncated = try w.run()
        precondition(truncated.events.last?.errors == ["missingSTOP", "partialByte"])
        precondition(truncated.confidence < 0.4)
        w.bits("000110")
        let noStop = try w.run()
        precondition(noStop.events.last?.errors == ["missingSTOP"])
        var nack = TwoWire()
        nack.start(); nack.bits("111100101"); nack.stop()
        let probe = try nack.run()
        precondition(probe.errorCount == 0 && probe.details["nacks"] == "1")
    }

    // 4 samples per half cycle. Use an explicit phase table independent of
    // the decoder. MISO carries the complement of the literal MOSI bits.
    struct FourWire {
        let idle: UInt8
        let phase: Int
        let selected: UInt8
        var d = [UInt8](), c = [UInt8](), r = [UInt8](), s = [UInt8]()
        var samples: [String: [UInt8]] { ["A0": d, "A1": c, "B0": r, "B1": s] }
        init(_ mode: Int, high: Bool = false) {
            (idle, phase) = [(0, 0), (0, 1), (1, 0), (1, 1)][mode]
            selected = high ? 1 : 0
            hold(0, idle, false)
        }
        mutating func hold(_ value: UInt8, _ clk: UInt8, _ enabled: Bool) {
            d += Array(repeating: value, count: 4)
            c += Array(repeating: clk, count: 4)
            r += Array(repeating: 1 - value, count: 4)
            s += Array(repeating: enabled ? selected : 1 - selected, count: 4)
        }
        mutating func packet(_ wire: String, enabled: Bool = true) {
            hold(0, idle, enabled)
            for bit in wire {
                let value: UInt8 = bit == "1" ? 1 : 0
                if phase == 0 { hold(value, idle, enabled) }
                hold(value, 1 - idle, enabled)
                if phase == 1 { hold(value, idle, enabled) }
            }
            hold(d.last!, idle, enabled)
            hold(0, idle, false)
        }
    }

    static func spiPackets() throws {
        for mode in 0...3 {
            for high in [false, true] {
                var w = FourWire(mode, high: high)
                w.packet("000101", enabled: false)
                w.packet("1010011001011100")
                w.packet("01010101")
                var o = spi
                o.spiMode = mode
                o.activeHigh = high
                let full = try decode(w.samples, o)
                precondition(full.total == 7 && full.errorCount == 0 && full.confidence > 0.9)
                precondition(full.baud == 1_000_000 && full.details["transactions"] == "2")
                precondition(full.events.flatMap(\.bytes) == [0xa6, 0x5c, 0x55])
                precondition(full.events.compactMap { $0.fields["miso"] } == ["0x59", "0xA3", "0xAA"])
                precondition(full.events[5].fields["transaction"] == "2" && full.events[5].fields["index"] == "0")
                o.lsbFirst = true
                let lsb = try decode(w.samples, o)
                precondition(lsb.events.flatMap(\.bytes) == [0x65, 0x3a, 0xaa])
                precondition(lsb.events.compactMap { $0.fields["miso"] } == ["0x9A", "0xC5", "0x55"])
            }
        }
        for (width, bits, expected) in [(1, "1", [1]), (7, "1010101", [0x55]),
                                        (12, "101010111100", [0x0a, 0xbc]),
                                        (16, "1111111100010000", [0xff, 0x10]),
                                        (32, String(repeating: "1", count: 32), [255, 255, 255, 255])] {
            var w = FourWire(0)
            w.packet(bits)
            let result = try decode(w.samples, LogicOptions(bus: .spi, select: "B1", wordBits: width))
            precondition(result.events[1].bytes == expected && result.events[1].fields["miso"] == nil)
            precondition(result.events[1].fields["bits"] == String(width) && result.errorCount == 0)
        }
    }

    static func spiFaults() throws {
        var w = FourWire(0)
        w.packet("1101"); w.packet("1010"); w.packet("11110000")
        let fragmented = try decode(w.samples, spi)
        precondition(fragmented.events.flatMap(\.errors) == ["partialWord", "partialWord"])
        precondition(fragmented.events[1].fields["mosi"] == "0xD" && fragmented.events[1].bytes.isEmpty)
        precondition(fragmented.events.flatMap(\.bytes) == [0xf0])
        let noSelect = try decode(w.samples, LogicOptions(bus: .spi))
        precondition(noSelect.events.flatMap(\.bytes) == [0xda, 0xf0])
        precondition(noSelect.confidence <= 0.55 && noSelect.details["alignment"] == "firstSampleEdge")
        precondition(noSelect.details["ambiguousModes"] == "0,3")
        w.d[fragmented.events[7].first] ^= 1
        let unstable = try decode(w.samples, spi)
        precondition(unstable.events[7].errors == ["mosiChangedOnSample"])
        let page = try decode(w.samples, spi, offset: 7, limit: 1)
        precondition(page.events == [unstable.events[7]] && page.errorCount == 3)
        let wrong = try decode(w.samples, LogicOptions(bus: .spi, select: "B1", spiMode: 3))
        precondition(wrong.events.flatMap(\.errors).contains("clockNotIdle") && wrong.confidence < 0.4)
        var empty = FourWire(0)
        empty.packet("")
        let noClock = try decode(empty.samples, spi)
        precondition(noClock.events.flatMap(\.errors) == ["noSampleClock"] && noClock.confidence == 0)
        var stuck = FourWire(0)
        stuck.packet("0000000000000000")
        let constant = try decode(stuck.samples, spi)
        precondition(constant.errorCount == 0 && constant.confidence <= 0.4)
        var gate = FourWire(0)
        gate.packet("0101010111110000")
        let good = try decode(gate.samples, spi)
        let sample = good.events[1].first
        gate.r[sample] ^= 1
        let ambiguous = try decode(gate.samples, spi)
        precondition(ambiguous.events[1].errors == ["misoChangedOnSample"])
        for i in 0..<sample { gate.s[i] = 1 }
        let coincident = try decode(gate.samples, spi)
        precondition(coincident.events[0].errors == ["selectAtClock"])
        gate.s = Array(repeating: 0, count: gate.d.count)
        let clipped = try decode(gate.samples, spi)
        precondition(clipped.details["alignment"] == "clipped" && clipped.confidence <= 0.55)
        for invalid in [LogicOptions(bus: .spi, wordBits: 0), LogicOptions(bus: .spi, wordBits: 33),
                        LogicOptions(bus: .spi, spiMode: -1), LogicOptions(bus: .spi, spiMode: 4),
                        LogicOptions(bus: .uart)] {
            do { _ = try decode(w.samples, invalid); fatalError("Invalid SPI options accepted") }
            catch is ScopeError {}
        }
        let malformed: [[String: [UInt8]]] = [["A0": [], "A1": []], ["A0": [0], "A1": [1, 0]]]
        for input in malformed {
            do { _ = try decode(input, i2c); fatalError("Invalid input accepted") }
            catch is ScopeError {}
        }
    }

    static func confidence() throws {
        var seed: UInt64 = 3
        func noise() -> [UInt8] {
            (0..<4096).map { _ in
                seed = seed &* 6364136223846793005 &+ 1
                return UInt8(seed >> 63)
            }
        }
        let random = ["A0": noise(), "A1": noise(), "B0": noise(), "B1": noise()]
        for options in [i2c, spi, LogicOptions(bus: .spi)] {
            let result = try decode(random, options)
            precondition(result.confidence < 0.2)
            let idle = try decode(random.mapValues { _ in [1, 1] }, options)
            precondition(idle.total == 0 && idle.confidence == 0 && idle.baud == nil)
        }
        let n = 2_000_000
        let data = (0..<n).map { UInt8(($0 >> 2) & 1) }
        let clock = (0..<n).map { UInt8(($0 >> 1) & 1) }
        let page = try decode(["A0": data, "A1": clock], LogicOptions(bus: .spi, wordBits: 1),
                              offset: 499_997, limit: 2)
        precondition(page.total == 500_000 && page.events.flatMap(\.bytes) == [1, 0])
    }

    static func main() throws {
        try examples()
        try i2cPackets()
        try i2cFaults()
        try spiPackets()
        try spiFaults()
        try confidence()
        print("I²C addressing, ACK, stretch, SPI modes, duplex, word boundaries and 2M-sample paging passed")
    }
}
