import Foundation

@main
enum PeripheralTests {
    typealias Lines = [String: [UInt8]]
    static let one = LogicOptions(bus: .onewire)
    static let audio = LogicOptions(bus: .i2s, select: "B1", wordBits: 16)

    static func run(_ lines: Lines, _ options: LogicOptions, _ rate: Double,
                    offset: Int = 0, limit: Int = 128) throws -> LogicOutput {
        func signal(_ name: String) -> LogicSignal? {
            lines[name].map { LogicSignal(bits: $0, rateHz: rate) }
        }
        let result = try LogicDecode.peripheral(signal("A0")!, clock: signal("A1"), select: signal("B1"),
                                                options: options, offset: offset, limit: limit)
        precondition((0...1).contains(result.confidence) && result.events.count <= limit)
        var start = 0
        for event in result.events {
            precondition(event.first >= start && event.count > 0)
            precondition(event.first + event.count <= lines["A0"]!.count)
            start = event.first
        }
        return result
    }

    static func examples() throws {
        for option in [one, audio] {
            let lines = LogicDecode.peripheralExample(option.bus)
            let report = try run(lines, option, 10e6)
            precondition(report.confidence > 0.95 && report.errorCount == 0)
            if option.bus == .onewire {
                precondition(report.total == 32 && report.details["crcMatched"] == "3")
                precondition(report.details["resets"] == "2" && report.details["slots"] == "224")
                precondition(report.events.compactMap { $0.fields["crcExpected"] } == ["0x56", "0x56", "0x70"])
                precondition(report.events.last?.kind == "scratchpad" && report.events.last?.fields["crcOK"] == "true")
                precondition(abs(report.baud! - 1e6 / 70) < 1e-6)
            } else {
                precondition(report.total == 16 && report.details["frames"] == "8")
                precondition(report.baud == 1e6 && Double(report.details["frameRateHz"]!) == 31_250)
                precondition(report.events[9].fields["sample"] == "-32768")
                precondition(report.events[9].fields["channel"] == "right")
                precondition(report.events[0].first == 5 && report.events[0].fields["startObserved"] == "false")
                let repeated = try run(lines.mapValues { $0 + $0 + $0 }, option, 10e6)
                precondition(repeated.total == 48 && repeated.details["frames"] == "24" && repeated.errorCount == 0)
                precondition(repeated.events[16].fields["sample"] == "0" && repeated.events[16].fields["startObserved"] == nil)
                let clipped = try run(lines.mapValues { Array($0.dropFirst(30)) }, option, 10e6)
                precondition(clipped.total == 15 && clipped.events[0].fields["channel"] == "right")
            }
            for (offset, limit) in [(0, 0), (0, 3), (7, 4), (report.total - 1, 2), (report.total, 8)] {
                let page = try run(lines, option, 10e6, offset: offset, limit: limit)
                precondition(page.events == Array(report.events.dropFirst(offset).prefix(limit)))
                precondition(page.total == report.total && page.errorCount == report.errorCount)
                precondition(page.confidence == report.confidence && page.details == report.details)
            }
        }
    }

    // Independent 4 MS/s vectors. Standard slots are 64 µs, overdrive 8 µs.
    struct Wire {
        var d = [UInt8](repeating: 1, count: 80)
        var fast = false
        mutating func pulse(_ low: Int, _ high: Int) {
            d += Array(repeating: 0, count: low * 4)
            d += Array(repeating: 1, count: high * 4)
        }
        mutating func reset(presence: Bool = true) {
            if fast {
                pulse(60, presence ? 4 : 56)
                if presence { pulse(12, 40) }
            } else {
                pulse(500, presence ? 30 : 480)
                if presence { pulse(90, 360) }
            }
        }
        mutating func bit(_ b: Int) {
            if fast { b == 0 ? pulse(6, 2) : pulse(1, 7) }
            else { b == 0 ? pulse(54, 10) : pulse(6, 58) }
        }
        mutating func bytes(_ bytes: [Int]) {
            for byte in bytes { for i in 0..<8 { bit((byte >> i) & 1) } }
        }
        func result(baud: Double? = nil, offset: Int = 0, limit: Int = 128) throws -> LogicOutput {
            try run(["A0": d], LogicOptions(bus: .onewire, baud: baud), 4e6, offset: offset, limit: limit)
        }
    }

    static let id = [0x28, 0xab, 0xcd, 0xef, 0x12, 0x34, 0x56, 0xb2]
    static let serial = [0x2d, 1, 2, 3, 4, 5, 6, 0x57]

    static func wireROM() throws {
        var w = Wire()
        w.reset()
        w.bytes([0x33])
        w.pulse(4, 2); w.pulse(40, 18) // split read zero at the family code LSB
        for bit in [0, 0, 1, 0, 1, 0, 0] { w.bit(bit) }
        w.bytes(Array(id.dropFirst()))
        let full = try w.result()
        precondition(full.total == 11 && full.errorCount == 0 && full.baud == 15_625)
        precondition(full.events[0].count == 2000 && full.events[1].count == 360)
        precondition(full.events[2].fields["command"] == "Read ROM")
        precondition(full.events[3].fields["splitRead"] == "true" && full.events[3].bytes == [0x28])
        precondition(full.events[3].fields["slotOffsets"] == "0,256,512,768,1024,1280,1536,1792")
        precondition(full.events.last?.fields["rom"] == "28ABCDEF123456B2")
        precondition(full.events.last?.fields["crcOK"] == "true")
        let manual = try w.result(baud: 15_400)
        precondition(manual.baud == 15_400 && manual.details["standardBaud"] == "15625.0")
        let override = try w.result(baud: 125_000)
        precondition(override.baud == full.baud && override.details["modeOverride"] == "standardReset")

        var od = Wire(fast: true)
        od.reset()
        od.bytes([0x55] + serial)
        let fast = try od.result()
        precondition(fast.baud == 125_000 && fast.details["speed"] == "overdrive")
        precondition(fast.errorCount == 0 && fast.confidence > 0.95 && fast.details["crcMatched"] == "1")
        let forced = try od.result(baud: 125_000)
        precondition(forced.events == fast.events)

        var mixed = Wire()
        mixed.reset(); mixed.bytes([0x69]); mixed.fast = true
        mixed.bytes(serial + [0xf0])
        mixed.reset(); mixed.bytes([0x33] + serial)
        mixed.fast = false; mixed.reset(); mixed.bytes([0xcc, 0x44])
        let switched = try mixed.result()
        precondition(switched.errorCount == 0 && switched.details["speed"] == "mixed")
        precondition(switched.details["resets"] == "3" && switched.details["crcMatched"] == "2")
        precondition(switched.details["standardBaud"] == "15625.0" && switched.details["overdriveBaud"] == "125000.0")
        precondition(switched.events[2].fields["speed"] == "standard" && switched.events[3].fields["speed"] == "overdrive")
        precondition(switched.events.last?.fields["speed"] == "standard")
        precondition(switched.events[11].kind == "function" && switched.events[11].bytes == [0xf0])
    }

    static func wireSearch() throws {
        var w = Wire()
        w.reset(); w.bytes([0xf0])
        for (index, byte) in id.enumerated() {
            for i in 0..<8 {
                let bit = (byte >> i) & 1
                let conflict = index == 0 && i == 3
                w.bit(conflict ? 0 : bit); w.bit(conflict ? 0 : 1 - bit); w.bit(bit)
            }
        }
        let search = try w.result()
        precondition(search.errorCount == 0 && search.events.flatMap(\.bytes) == [0xf0] + id)
        precondition(search.events[3].fields["conflictMask"] == "0x08")
        precondition(search.events[3].fields["wireBits"]?.count == 24)
        precondition(search.events.last?.fields["crcOK"] == "true")
        w.reset(); w.bytes([0xec]); w.bytes([255, 255, 255])
        let bad = try w.result()
        precondition(bad.events.flatMap(\.errors) == ["noSearchTarget", "truncatedROM"])
    }

    static func wireFaults() throws {
        var w = Wire()
        w.reset(); w.bytes([0x33] + id.dropLast() + [0xb3])
        let bad = try w.result()
        precondition(bad.details["crcFailed"] == "1" && bad.events.last?.errors == ["crc8"])
        precondition(bad.events.last?.fields["crcExpected"] == "0xB2" && bad.events.last?.fields["crcOK"] == "false")
        let omitted = try w.result(offset: 0, limit: 0)
        precondition(omitted.errorCount == 1 && omitted.confidence == bad.confidence)
        var short = Wire()
        short.reset(); short.bytes([0x55, 0x28]); short.bit(1); short.bit(0)
        let cut = try short.result()
        precondition(cut.events.last?.errors == ["truncatedROM", "partialByte"])
        short.reset(presence: false)
        let noDevice = try short.result()
        precondition(noDevice.events.last?.errors == ["missingPresence"])
        var unframed = Wire()
        unframed.bytes([0x33] + id)
        let raw = try unframed.result()
        precondition(raw.confidence < 0.3 && raw.events.allSatisfy { $0.kind == "data" })
        var unknown = Wire()
        unknown.reset(); unknown.bytes([0xcc, 0xbe] + Array(repeating: 0x01, count: 9))
        let generic = try unknown.result()
        precondition(generic.details["crcFailed"] == "0" && generic.events.last?.kind == "data")
        unknown.d.append(contentsOf: [0, 0, 0])
        let tail = try unknown.result()
        precondition(tail.events.last?.errors == ["truncatedSlot"])
    }

    // Build WS independently of SD. Low/high runs denote slot lengths, with
    // one leading dummy SD bit and the final LSB in the opposite WS level.
    static func sound(_ values: [Int], widths: [Int], bits: Int, wsOnRise: Bool = false,
                      tail: UInt8 = 0) -> Lines {
        var data: [UInt8] = [1], select = [UInt8]()
        for (i, value) in values.enumerated() {
            let width = widths[i % widths.count]
            for j in 0..<width {
                data.append(j < bits ? UInt8((value >> (bits - j - 1)) & 1) : tail)
                select.append(UInt8(i & 1))
            }
        }
        select.append(UInt8(values.count & 1))
        var sd: [UInt8] = [0, 0, 0], ws: [UInt8] = [1, 1, 1], clk: [UInt8] = [0, 0, 0]
        for i in data.indices {
            sd += Array(repeating: data[i], count: 6)
            ws += Array(repeating: wsOnRise ? ws.last! : select[i], count: 3)
            ws += Array(repeating: select[i], count: 3)
            clk += [0, 0, 0, 1, 1, 1]
        }
        return ["A0": sd, "A1": clk, "B1": ws]
    }

    static func audioSamples() throws {
        for width in [16, 24, 32] {
            let limit = 1 << (width - 1)
            let values = [-limit + 1, limit - 1, -1, 0, 1, -limit]
            for atRise in [false, true] {
                let lines = sound(values, widths: [width], bits: width, wsOnRise: atRise)
                let automatic = try run(lines, LogicOptions(bus: .i2s, wordBits: 0), 12e6)
                let manual = try run(lines, LogicOptions(bus: .i2s, wordBits: width), 12e6)
                precondition(automatic.details["widthSource"] == "slot" && automatic.details["wordBits"] == "\(width)")
                precondition(automatic.events == manual.events && automatic.baud == 2e6 && automatic.confidence > 0.95)
                precondition(automatic.events.map { Int($0.fields["sample"]!)! } == values)
                precondition(automatic.events.map { $0.fields["channel"]! } == ["left", "right", "left", "right", "left", "right"])
                precondition(automatic.events.map { $0.fields["frame"]! } == ["0", "0", "1", "1", "2", "2"])
                precondition(automatic.events[0].first == 12 && automatic.events[0].bytes.first == 0x80)
                precondition(automatic.events[0].bytes.last == 1 && automatic.events[2].bytes == Array(repeating: 255, count: width / 8))
                precondition(automatic.details["frames"] == "3")
                precondition(abs(Double(automatic.details["frameRateHz"]!)! - 1e6 / Double(width)) < 1e-6)
            }
        }
        let padded = sound([1, -2, -3, 4, -5, 6], widths: [32, 24], bits: 16, tail: 1)
        let asym = try run(padded, audio, 12e6)
        precondition(asym.errorCount == 0 && asym.events[1].fields["sample"] == "-2")
        precondition(asym.events[1].fields["discardedNonzero"] == "true")
        precondition(asym.details["leftSlotBits"] == "32" && asym.details["rightSlotBits"] == "24")
        precondition(abs(Double(asym.details["frameRateHz"]!)! - 2e6 / 56) < 1e-6)
    }

    static func audioFaults() throws {
        let wrong = sound([1, 2, 3, 4, 5, 6], widths: [16, 16, 12, 16, 16, 17], bits: 16)
        let changed = try run(wrong, audio, 12e6)
        precondition(changed.events[2].errors == ["shortWord", "slotWidth"] && changed.events[2].bytes.isEmpty)
        precondition(changed.events[5].errors == ["slotWidth"])
        var data = sound([1234, -2048, 13, 0, -1, 42], widths: [16], bits: 16)
        let clipped = try run(data.mapValues { Array($0.dropLast(30)) }, audio, 12e6)
        precondition(clipped.events.last?.errors == ["truncated"] && clipped.events.last?.fields["sample"] == nil)
        data["A0"]![12] ^= 1
        let timing = try run(data, audio, 12e6)
        precondition(timing.events[0].errors == ["dataChangedOnSample"])
        data["B1"]![25] ^= 1
        let glitch = try run(data, audio, 12e6)
        precondition(glitch.events.flatMap(\.errors).contains("wsGlitch"))
        data["B1"] = Array(repeating: 0, count: data["A0"]!.count)
        let staticWS = try run(data, audio, 12e6)
        precondition(staticWS.events.isEmpty && staticWS.confidence == 0)
    }

    static func bounds() throws {
        let short: Lines = ["A0": [1, 0, 1], "A1": [0, 1, 0], "B1": [1, 1, 0]]
        for option in [LogicOptions(bus: .onewire, baud: 20_000), LogicOptions(bus: .i2s, wordBits: 17),
                       LogicOptions(bus: .onewire, baud: .infinity), LogicOptions(bus: .uart)] {
            do { _ = try run(short, option, 1e6); fatalError("Accepted invalid options") }
            catch is ScopeError {}
        }
        do { _ = try run(["A0": [1]], audio, 1e6); fatalError("Missing I²S lines") }
        catch is ScopeError {}
        let pulses = (0..<2_000_000).map { UInt8($0 % 8 == 0 ? 0 : 1) }
        let deep = try run(["A0": pulses], one, 1e6, offset: 31_249, limit: 2)
        precondition(deep.total == 31_250 && deep.events.count == 1 && deep.events[0].bytes == [255])
        precondition(deep.errorCount == 0 && deep.confidence < 0.3)
    }

    static func main() throws {
        try examples()
        try wireROM()
        try wireSearch()
        try wireFaults()
        try audioSamples()
        try audioFaults()
        try bounds()
        print("1-Wire timing, ROM search and CRC8, I²S signed PCM and WS boundaries, 2M-sample paging passed")
    }
}
