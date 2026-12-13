import Foundation

@main
enum ManagementTests {
    static let reg = LogicOptions(bus: .i2creg)
    static let sm = LogicOptions(bus: .smbus)
    static let pm = LogicOptions(bus: .pmbus)

    final class Stream: LogicEventConsumer, @unchecked Sendable {
        var events = [LogicEvent]()
        func consume(_ event: LogicEvent) { events.append(event) }
    }

    /// Independent bus master at 400 kHz. The ninth bit is driven explicitly.
    struct Trace {
        var d = [UInt8](repeating: 1, count: 10), c = [UInt8](repeating: 1, count: 10)
        var rate = 2e6

        mutating func hold(_ data: UInt8, _ clock: UInt8, _ n: Int = 3) {
            d += Array(repeating: data, count: n)
            c += Array(repeating: clock, count: n)
        }

        mutating func bit(_ value: UInt8) {
            hold(d.last!, 0, 1)
            hold(value, 0, 2)
            hold(value, 1, 2)
        }

        mutating func segment(_ bytes: [Int], repeated: Bool = false, nack: Bool? = nil) {
            if repeated { hold(1, 0); hold(1, 1) }
            hold(0, 1)
            for (i, byte) in bytes.enumerated() {
                for b in (0..<8).reversed() { bit(UInt8((byte >> b) & 1)) }
                let last = i == bytes.count - 1
                let reject = nack ?? (bytes[0] & 1 != 0 && i != 0)
                bit(last && reject ? 1 : 0)
            }
        }

        mutating func stop() { hold(0, 0); hold(0, 1); hold(1, 1, 8) }

        mutating func send(_ first: [Int], _ second: [Int] = [], pec: Bool = false) {
            let check = pec ? [ManagementTests.pec(first + second)] : []
            segment(second.isEmpty ? first + check : first)
            if !second.isEmpty { segment(second + check, repeated: true) }
            stop()
        }

        func run(_ options: LogicOptions, offset: Int = 0, limit: Int = 256, stream: Stream? = nil) throws -> LogicOutput {
            let out = try LogicDecode.management(LogicSignal(bits: d, rateHz: rate), clock: LogicSignal(bits: c, rateHz: rate),
                                                 options: options, offset: offset, limit: limit, consumer: stream)
            precondition(out.events.count <= limit && (0...1).contains(out.confidence))
            var end = 0
            for event in out.events {
                precondition(event.first >= end && event.count > 0 && event.first + event.count <= d.count)
                end = event.first + event.count
            }
            return out
        }
    }

    // Polynomial division of the augmented stream, independent of the
    // decoder's byte-at-a-time CRC. TI SLUA475, page 12, gives the same 0xD8.
    static func pec(_ bytes: [Int]) -> Int {
        var remainder = 0
        for byte in bytes + [0] {
            for i in (0..<8).reversed() {
                remainder = (remainder << 1) | ((byte >> i) & 1)
                if remainder >= 256 { remainder ^= 0x107 }
            }
        }
        return remainder
    }

    static func examples() throws {
        for options in [reg, sm, pm] {
            let wave = LogicDecode.managementExample(options.bus)
            let t = Trace(d: wave["A0"]!, c: wave["A1"]!, rate: 10e6)
            let out = try t.run(options)
            precondition(out.errorCount == 0 && out.baud == 400_000 && out.confidence > 0.80, "\(out)")
            switch options.bus {
            case .i2creg:
                precondition(out.events.map(\.kind) == ["write", "read", "read", "read"])
                precondition(out.events[1].fields["register"] == "0x10" && out.events[1].fields["number"] == "4660")
                precondition(out.events[2].fields["link"] == "separateStop" && out.details["pairedReads"] == "3")
            case .smbus:
                precondition(out.events.map(\.kind) == ["quick", "sendByte", "receiveByte", "readWord", "writeByte",
                                                       "processCall", "blockWrite", "blockRead", "blockProcessCall"])
                precondition(out.events[3].fields["pec"] == "0xD8" && out.details["crcMatched"] == "8")
                precondition(out.events[5].fields["writeRaw"] == "0xABCD" && out.events[5].fields["raw"] == "0x1234")
            case .pmbus:
                precondition(out.total == 11 && out.details["crcMatched"] == "11")
                precondition(out.events.compactMap { $0.fields["engineeringValue"] } == ["1.25", "3.25", "25.5", "12.0"])
                precondition(out.events.compactMap { $0.fields["unit"] } == ["V", "A", "°C", "V"])
                precondition(out.events[9].fields["flags"] == "TEMPERATURE,VOUT" && out.events[10].fields["text"] == "LAB")
            default: preconditionFailure()
            }
            let sink = Stream()
            let streamed = try t.run(options, limit: 0, stream: sink)
            precondition(streamed.events.isEmpty && sink.events == out.events && streamed.details == out.details)
            for offset in 0...out.total + 1 {
                for limit in [0, 2] {
                    let part = try t.run(options, offset: offset, limit: limit)
                    precondition(part.events == Array(out.events.dropFirst(offset).prefix(limit)))
                    precondition(part.total == out.total && part.details == out.details && part.confidence == out.confidence)
                }
            }
            print(options.bus.rawValue, t.d.count, out.total, out.confidence, out.details)
        }
    }

    static func registers() throws {
        for width in 1...4 {
            for little in [false, true] {
                var config = reg
                config.registerBytes = width
                config.registerLittleEndian = little
                config.dataLittleEndian = !little
                let pointer = Array([0x12, 0x34, 0x56, 0x78].prefix(width))
                let sent = little ? Array(pointer.reversed()) : pointer
                var t = Trace()
                t.send([0xA0] + sent, [0xA1, 0x80, 0xFE])
                t.send([0xA0] + sent + [0x80, 0xFE])
                t.send([0xA0] + sent)
                t.send([0xA1, 0xC0])
                t.send([0xA1, 0xA0])
                t.send([0xA0] + sent)
                t.send([0xA3, 0x11])
                let out = try t.run(config)
                precondition(out.events.map(\.kind) == ["read", "write", "read", "read", "pointer", "read"])
                let first = out.events[0].fields
                precondition(first["address"] == "0x50" && first["link"] == "repeatedStart")
                precondition(first["register"] == "0x" + "12345678".prefix(2 * width))
                precondition(first["raw"] == (little ? "0x80FE" : "0xFE80") && out.events[1].fields["raw"] == first["raw"])
                precondition(first["acks"] == String(repeating: "A", count: width + 1) + "|AAN")
                precondition(out.events[2].fields["ambiguity"] == "separatePointer")
                precondition(out.events[3].fields["register"] == nil && out.events[5].fields["register"] == nil)
            }
        }
        var t = Trace()
        t.send([0xF6, 0x7B, 0xAB], [0xF7, 0xCD])
        t.send([0xA0, 0x01] + Array(repeating: 255, count: 8))
        t.segment([0xA0, 0x06], nack: true)
        t.stop()
        t.send([0xA1, 1])
        t.segment([0xA1, 2], nack: false)
        t.stop()
        t.send([0xA0] + Array(repeating: 42, count: 1150))
        let out = try t.run(reg)
        precondition(out.events[0].fields["address"] == "0x37B" && out.events[0].fields["addressBits"] == "10")
        precondition(out.events[1].fields["number"] == String(UInt64.max))
        precondition(out.events[2].errors.contains("targetNACK") && out.events[3].fields["register"] == nil)
        precondition(out.events[4].errors.contains("missingFinalNACK"))
        precondition(out.events[5].errors.contains("dataClipped") && out.events[5].bytes.count == 1023)
        precondition(out.events[5].fields["wireDataCount"] == "1150")
        var bare = Trace()
        bare.send([0xF6, 0x7B], [0xF7, 0x12])
        let ten = try bare.run(reg)
        precondition(ten.total == 1 && ten.events[0].fields["ambiguity"] == "registerUnknown")
        precondition(ten.events[0].fields["register"] == nil && ten.events[0].bytes == [0x12])
        var tail = Trace()
        tail.send([0xA0, 0x33])
        let lone = try tail.run(reg)
        precondition(lone.events[0].kind == "pointer" && lone.events[0].fields["register"] == "0x33")
        tail.segment([0xA1, 0x42])
        tail.bit(1)
        let partial = try tail.run(reg)
        precondition(partial.events[0].errors.contains("partialByte") && partial.events[0].fields["number"] == nil)
    }

    static func smbShapes() throws {
        var t = Trace()
        t.send([0x16])
        t.send([0x17])
        t.send([0x10, 0x44, 0x34, 0x12])
        t.send([0x16, 0xCD])
        t.send([0x17, 0x56])
        for n in [1, 2, 4, 8] {
            t.send([0x16, 0x44] + Array(repeating: 0x55, count: n))
            t.send([0x16, 0x44], [0x17] + Array(repeating: 0x66, count: n))
        }
        t.send([0x16, 0x44, 0xCD, 0xAB], [0x17, 0x34, 0x12])
        t.send([0x16, 0x50, 255] + Array(repeating: 1, count: 255))
        t.send([0x16, 0x51], [0x17, 255] + Array(repeating: 2, count: 255))
        t.send([0x16, 0x52, 0], [0x17, 255] + Array(repeating: 3, count: 255))
        t.send([0x16, 0x52, 1, 4], [0x17, 255] + Array(repeating: 3, count: 255))
        t.send([0x16, 0x53, 10, 1, 2, 3, 4, 5])
        var off = sm
        off.pec = .off
        let out = try t.run(off)
        precondition(out.events.map(\.kind) == ["quick", "quick", "hostNotify", "sendByte", "receiveByte",
                                               "writeByte", "readByte", "writeWord", "readWord", "write32", "read32",
                                               "write64", "read64", "processCall", "blockWrite", "blockRead",
                                               "blockProcessCall", "unknown", "unknown"])
        precondition(out.events[2].fields["sourceAddress"] == "0x22" && out.events[2].fields["raw"] == "0x1234")
        precondition(out.events[13].bytes == [0xCD, 0xAB, 0x34, 0x12])
        precondition(out.events[16].bytes.count == 255 && out.events[16].fields["writeCount"] == "0")
        precondition(out.firstErrorOffset == 17 && out.errorCount == 2)
    }

    static func packetChecks() throws {
        precondition(pec([0x16, 0x0E, 0x17, 0x8C, 0x86]) == 0xD8)
        precondition(pec(Array("123456789".utf8).map(Int.init)) == 0xF4)
        var t = Trace()
        t.send([0x16, 0x0E], [0x17, 0x8C, 0x86, 0xD8])
        t.send([0x16, 0x0E], [0x17, 0x8C, 0x86, 0xD9])
        t.send([0x16, 0x0E], [0x17, 0x8C], pec: true)
        t.send([0x16, 0x0E], [0x17, 0x8C])
        t.send([0x16])
        t.send([0x10, 0xAA, 0x34, 0x12])
        let auto = try t.run(sm)
        precondition(auto.errorCount == 1 && auto.details["crcMatched"] == "2")
        precondition(auto.events[0].fields["raw"] == "0x868C" && auto.events[0].fields["pecOK"] == "true")
        precondition(auto.events[1].errors == ["pec"] && auto.events[1].fields["expectedPEC"] == "0xD8")
        precondition(auto.events[2].kind == "readByte" && auto.events[2].fields["ambiguity"] == "readWordWithoutPEC")
        var config = sm
        config.pec = .required
        let mandatory = try t.run(config)
        precondition(mandatory.events[3].errors == ["missingPEC"] && mandatory.errorCount == 2)
        config.pec = .off
        let off = try t.run(config)
        precondition(off.events[2].kind == "readWord" && off.events[2].fields["pecOK"] == nil)
        var clipped = Trace()
        clipped.segment([0x16, 0x0E])
        clipped.segment([0x17, 0x8C, 0x86, 0xD8], repeated: true)
        let missing = try clipped.run(sm)
        precondition(missing.events[0].errors.contains("missingSTOP") && missing.events[0].fields["pecOK"] == nil)
    }

    static func power() throws {
        var t = Trace()
        t.send([0x80, 0, 0], pec: true)
        t.send([0x80, 0x20, 0x17], pec: true)
        t.send([0x80, 0x8B], [0x81, 0x80, 2], pec: true)
        t.send([0x82, 0x8B], [0x83, 0x80, 2], pec: true)
        t.send([0x80, 0, 1], pec: true)
        t.send([0x80, 0x8B], [0x81, 0x80, 2], pec: true)
        t.send([0x80, 0x20, 0x1E], pec: true)
        t.send([0x80, 0x22, 0xFA, 0xFF], pec: true)
        t.send([0x80, 0, 0], pec: true)
        t.send([0x80, 0x8B], [0x81, 0x80, 2], pec: true)
        t.send([0x80, 0x20, 0x40], pec: true)
        t.send([0x80, 0x8B], [0x81, 0x80, 2], pec: true)
        t.send([0x80, 0x8C], [0x81, 0xFD, 0xF7], pec: true)
        t.send([0x80, 0x1A, 1, 0x8C], [0x81, 1, 0xA0], pec: true)
        t.send([0x80, 0x8C], [0x81, 0xFD, 0xF7], pec: true)
        t.send([0x80, 0x1A, 1, 0x8C], [0x81, 1, 0xAC], pec: true)
        t.send([0x80, 0x8C], [0x81, 0xFD, 0xF7], pec: true)
        t.send([0x80, 0x03], pec: true)
        t.send([0x80, 0x7D], [0x81, 0xC0], pec: true)
        t.send([0x80, 0x8C], [0x81, 0xFD, 0xF7, 0])
        t.send([0x80, 0x8B, 1, 2], pec: true)
        let out = try t.run(pm)
        func fields(_ i: Int) -> [String: String] { out.events[i].fields }
        precondition(out.total == 21 && out.firstErrorOffset == 19 && out.errorCount == 2, "\(out)")
        precondition(fields(2)["engineeringValue"] == "1.25" && fields(2)["formatSource"] == "VOUT_MODE")
        precondition(fields(3)["ambiguity"] == "needVoutMode" && fields(5)["ambiguity"] == "needVoutMode")
        precondition(fields(7)["engineeringValue"] == "-1.5" && fields(7)["format"] == "SLINEAR16")
        precondition(fields(9)["engineeringValue"] == "1.25" && fields(9)["page"] == "0")
        precondition(fields(11)["format"] == "DIRECT" && fields(11)["engineeringValue"] == nil)
        precondition(fields(12)["ambiguity"] == "needNumericFormat")
        precondition(fields(14)["engineeringValue"] == "-0.75" && fields(14)["mantissa"] == "-3")
        precondition(fields(16)["format"] == "DIRECT" && fields(16)["engineeringValue"] == nil)
        precondition(fields(17)["commandName"] == "CLEAR_FAULTS" && fields(18)["flags"] == "OT_WARNING,OT_FAULT")
        precondition(out.events[19].errors == ["pec"] && fields(19)["engineeringValue"] == nil)
        precondition(out.events[20].errors.contains("commandShape"))
        var config = pm
        config.pmbusLinear = true
        config.pmbusVoutExponent = -8
        let forced = try t.run(config)
        precondition(forced.events[3].fields["engineeringValue"] == "2.5")
        precondition(forced.events[12].fields["engineeringValue"] == "-0.75")
        precondition(forced.events[16].fields["engineeringValue"] == nil)
        let page = try t.run(pm, offset: 14, limit: 1)
        precondition(page.events == [out.events[14]] && page.firstErrorOffset == 19)
    }

    static func invalidation() throws {
        var t = Trace()
        t.send([0x80, 0x20, 0x17], pec: true)
        t.send([0x80, 0x8B], [0x81, 0, 0x80], pec: true)
        t.send([0x80, 0x20, 0x18, 0])
        t.send([0x80, 0x8B], [0x81, 0x80, 2], pec: true)
        t.send([0x80, 0x20, 0x97], pec: true)
        t.send([0x80, 0x8B], [0x81, 0x80, 2], pec: true)
        t.send([0x80, 0x1A, 2, 0x8C, 0x8D], [0x81, 1, 0xA0], pec: true)
        t.send([0x80, 0x8C], [0x81, 1, 0], pec: true)
        t.send([0x80, 0x00, 255], pec: true)
        t.send([0x80, 0x8B], [0x81, 0x80, 2], pec: true)
        let out = try t.run(pm)
        precondition(out.events[1].fields["engineeringValue"] == "64.0")
        precondition(out.events[2].errors == ["pec"] && out.events[3].fields["engineeringValue"] == nil)
        precondition(out.events[5].fields["ambiguity"] == "relativeMode")
        precondition(out.events[6].errors == ["queryLength"] && out.events[7].fields["engineeringValue"] == nil)
        precondition(out.events[9].fields["ambiguity"] == "allPages" && out.details["engineeringValues"] == "1")
        precondition(out.details["knownCommands"] == "8" && out.details["crcMatched"] == "8")
    }

    static func limits() throws {
        var t = Trace()
        t.send([0xA0, 5, 1])
        for invalid in [LogicOptions(bus: .spi), LogicOptions(bus: .i2creg, registerBytes: 0),
                        LogicOptions(bus: .i2creg, registerBytes: 5), LogicOptions(bus: .pmbus, pmbusVoutExponent: 16),
                        LogicOptions(bus: .pmbus, pmbusVoutExponent: -17)] {
            do { _ = try t.run(invalid); preconditionFailure("invalid configuration accepted") }
            catch is ScopeError {}
        }
        let n = 2_000_000, repeats = n / t.d.count
        func expand(_ source: [UInt8]) -> [UInt8] {
            var result = [UInt8]()
            result.reserveCapacity(n)
            for _ in 0..<repeats { result += source }
            result += Array(repeating: 1, count: n - result.count)
            return result
        }
        let long = Trace(d: expand(t.d), c: expand(t.c))
        let page = try long.run(reg, offset: 5000, limit: 4096)
        let score = try long.run(reg, limit: 0)
        precondition(page.events.count == 4096 && page.total == repeats && page.errorCount == 0)
        precondition(page.events[0].first == 5000 * t.d.count + 10)
        precondition(score.events.isEmpty && score.total == repeats && score.details == page.details)
    }

    static func main() throws {
        try examples()
        try registers()
        try smbShapes()
        try packetChecks()
        try power()
        try invalidation()
        try limits()
        print("I²C register, SMBus and PMBus tests passed")
    }
}
