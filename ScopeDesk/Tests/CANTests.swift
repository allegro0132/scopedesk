import Foundation

@main
private enum CANTests {
    static func check(_ x: @autoclosure () throws -> Bool, line: Int = #line) throws {
        if try !x() { throw ScopeError("CANTests.swift:\(line) failed") }
    }

    static func rejects<T>(_ value: @autoclosure () throws -> T, line: Int = #line) throws {
        do { _ = try value() } catch { return }
        throw ScopeError("CANTests.swift:\(line) accepted invalid input")
    }

    /// Independent reference. Divide the full polynomial by long division
    /// over GF(2), then insert stuff bits by inspecting suffixes of the wire.
    static func frame(_ id: Int, extended: Bool = false, remote: Bool = false,
                      bytes: [Int] = [], dlc: Int? = nil, crcMask: Int = 0, ack: Bool = true,
                      fdf: UInt8 = 0, srr: UInt8 = 1, reserved: UInt8 = 0) -> [UInt8] {
        func digits(_ n: Int, _ count: Int) -> [UInt8] {
            (0..<count).reversed().map { UInt8((n >> $0) & 1) }
        }
        var body: [UInt8] = [0]
        if extended {
            body += digits(id >> 18, 11) + [srr, 1] + digits(id, 18)
            body += [remote ? 1 : 0, fdf, reserved]
        } else {
            body += digits(id, 11) + [remote ? 1 : 0, 0, fdf]
        }
        body += digits(dlc ?? bytes.count, 4)
        if !remote { for byte in bytes { body += digits(byte, 8) } }
        var work = body + [UInt8](repeating: 0, count: 15)
        for i in body.indices where work[i] == 1 {
            for power in [15, 14, 10, 8, 7, 4, 3, 0] { work[i + 15 - power] ^= 1 }
        }
        let crc = zip(work.suffix(15), digits(crcMask, 15)).map(^)
        var wire = [UInt8]()
        for bit in body + crc {
            wire.append(bit)
            if wire.count >= 5 && wire.suffix(5).allSatisfy({ $0 == bit }) { wire.append(1 - bit) }
        }
        wire += [1, ack ? 0 : 1, 1] + [UInt8](repeating: 1, count: 7)
        return wire
    }

    static let idle = [UInt8](repeating: 1, count: 16)
    static let base = frame(0x123, bytes: [0x11,0x22,0,0xff])
    static let ext = frame(0x18daf110, extended: true, bytes: [0xde,0xad,0xbe,0xef])

    static func sampled(_ wire: [UInt8], period: Double = 20, jitter: Bool = false) -> [UInt8] {
        var result = [UInt8]()
        for (i, bit) in wire.enumerated() {
            let boundary = Int((Double(i + 1) * period).rounded()) + (jitter ? i % 3 - 1 : 0)
            result += repeatElement(bit, count: boundary - result.count)
        }
        return result
    }

    static func read(_ bits: [UInt8], rate: Double = 10_000_000, baud: Double? = 500_000,
                     offset: Int = 0, limit: Int = 256) throws -> LogicOutput {
        let output = try LogicDecode.can(LogicSignal(bits: bits, rateHz: rate),
                                         options: LogicOptions(bus: .can, baud: baud), offset: offset, limit: limit)
        try check((0...1).contains(output.confidence))
        try check(output.events.count <= limit && output.errorCount <= output.total)
        for e in output.events {
            try check(e.first >= 0 && e.count > 0 && e.first + e.count <= bits.count)
        }
        return output
    }

    static func one(_ wire: [UInt8]) throws -> LogicEvent {
        let output = try read(sampled(idle + wire + idle))
        try check(output.total == 1)
        return output.events[0]
    }

    static func example() throws {
        guard let input = LogicDecode.canExample()["A0"] else { throw ScopeError("CAN example missing") }
        try check(input.count == 4540 && input == sampled(idle + base + idle + ext + idle))
        let auto = try read(input, baud: nil)
        try check(auto.baud == 500_000 && auto.confidence >= 0.95 && auto.details["baudSource"] == "crc")
        try check(auto.total == 2 && auto.errorCount == 0)
        let a = auto.events[0], b = auto.events[1]
        try check(a.first == 320 && a.count == 1620 && a.kind == "data")
        try check(a.fields["format"] == "standard" && a.fields["id"] == "0x123")
        try check(a.fields["crc"] == "0x691F" && a.fields["stuffBits"] == "5" && a.fields["wireBits"] == "81")
        try check(a.bytes == [0x11,0x22,0,0xff] && a.fields["ack"] == "true" && a.fields["dlc"] == "4")
        try check(b.first == 2260 && b.count == 1960 && b.kind == "data")
        try check(b.fields["format"] == "extended" && b.fields["id"] == "0x18DAF110")
        try check(b.fields["crc"] == "0x0E92" && b.fields["stuffBits"] == "2" && b.fields["wireBits"] == "98")
        try check(b.bytes == [0xde,0xad,0xbe,0xef] && b.fields["crcOK"] == "true")
        try check(try read(input).events == auto.events)
        let page = try read(input, baud: nil, offset: 1, limit: 1)
        try check(page.events == [b] && page.total == 2 && page.confidence == auto.confidence)
        let outside = try read(input, offset: 3)
        try check(outside.total == 2 && outside.events.isEmpty)
        let summary = try read(input, baud: nil, limit: 0)
        try check(summary.total == auto.total && summary.confidence == auto.confidence && summary.events.isEmpty)
        let atZero = try read(sampled(base), baud: nil)
        try check(atZero.total == 1 && atZero.events[0].first == 0 && atZero.events[0].count == 1620)
    }

    static func formats() throws {
        let allZero = try one(frame(0))
        try check(allZero.fields["crc"] == "0x0000" && allZero.fields["stuffBits"] == "6")
        try check(allZero.bytes.isEmpty && allZero.errors.isEmpty && allZero.fields["rtr"] == "0")
        let request = try one(frame(0x321, remote: true, dlc: 8))
        try check(request.kind == "remote" && request.bytes.isEmpty && request.errors.isEmpty)
        try check(request.fields["crc"] == "0x5BA8" && request.fields["dlc"] == "8")
        let extRequest = try one(frame(0x123, extended: true, remote: true, dlc: 4))
        try check(extRequest.kind == "remote" && extRequest.fields["id"] == "0x00000123")
        try check(extRequest.fields["crc"] == "0x0542" && extRequest.fields["rtr"] == "1")
        let finalStuff = try one(frame(9))
        try check(finalStuff.fields["crc"] == "0x7C20" && finalStuff.fields["wireBits"] == "49")
        // Codes 9...15 encode eight data bytes in a classical frame.
        for extended in [false, true] {
            for code in 0...15 {
                let bytes = (0..<min(8, code)).map { ($0 * 67 + code) & 255 }
                let e = try one(frame(extended ? 0x1fffffff : 0x7ff, extended: extended, bytes: bytes, dlc: code))
                try check(e.errors.isEmpty && e.fields["dlc"] == String(code) && e.bytes == bytes)
            }
        }
    }

    static func rates() throws {
        let wire = idle + base + [1,1,1] + ext + idle
        for baud: Double in [5_000, 10_000, 50_000, 125_000, 250_000, 500_000, 800_000, 1_000_000,
                             400_000, 315_000, 615_384.6153846154] {
            let bits = sampled(wire, period: 10_000_000 / baud)
            let result = try read(bits, baud: nil)
            try check(result.total == 2 && result.errorCount == 0 && result.confidence >= 0.9)
            try check(abs((result.baud ?? 0) / baud - 1) < 0.01)
            try check(try read(bits, baud: baud).events.map(\.bytes) == result.events.map(\.bytes))
        }
        let minimum = try read(sampled(wire, period: 4), rate: 2_000_000, baud: nil)
        try check(minimum.baud == 500_000 && minimum.total == 2 && minimum.errorCount == 0)
        let jitter = try read(sampled(wire, jitter: true), baud: nil)
        try check(jitter.baud == 500_000 && jitter.total == 2 && jitter.errorCount == 0)
        let wrong = try read(sampled(wire), baud: 250_000)
        try check(wrong.confidence < 0.25 && wrong.errorCount == wrong.total)
        let glitches = Array(repeating: [UInt8](repeating: 1, count: 240) + [0], count: 80).flatMap { $0 }
        let late = try read(glitches + sampled(idle + ext), baud: nil)
        try check(late.baud == 500_000 && late.events.last?.fields["id"] == "0x18DAF110")
    }

    static func corruption() throws {
        let badCRC = frame(0x321, bytes: [0,1], crcMask: 1)
        let corrupt = try one(badCRC)
        try check(corrupt.errors == ["crc"] && corrupt.fields["crcOK"] == "false")
        try check(corrupt.fields["crc"] != corrupt.fields["expectedCRC"])
        let detected = try read(sampled(idle + badCRC + idle), baud: nil)
        try check(detected.baud == 500_000 && detected.confidence < 0.5 && detected.errorCount == 1)
        let noAck = try one(frame(0x456, bytes: [0x7e], ack: false))
        try check(noAck.errors == ["noAck"] && noAck.fields["ack"] == "false")
        for (fromEnd, error) in [(10,"crcDelimiter"), (8,"ackDelimiter"), (3,"eof")] {
            var broken = base
            broken[base.count - fromEnd] = 0
            try check(try one(broken).errors == [error])
        }
        var stuffing = frame(0)
        stuffing[5] = 0
        let fail = try one(stuffing)
        try check(fail.errors == ["stuff"] && fail.kind == "partial" && fail.count == 120)
        try check(try one(frame(2, extended: true, srr: 0)).errors == ["srr"])
        try check(try one(frame(2, extended: true, reserved: 1)).errors == ["reserved"])
        for extended in [false, true] {
            let fd = try one(frame(0x321, extended: extended, fdf: 1))
            try check(fd.kind == "unsupported" && fd.errors == ["unsupportedFD"] && fd.bytes.isEmpty)
        }
        let shortGap = try read(sampled(idle + base + [1,1] + ext))
        try check(shortGap.total == 2 && shortGap.events[1].errors == ["intermission"])
        var endFault = base
        endFault[base.count - 1] = 0
        let afterEOF = try read(sampled(idle + endFault + [1,1,1] + ext, period: 4), rate: 2_000_000)
        try check(afterEOF.total == 2 && afterEOF.events[0].errors == ["eof"] && afterEOF.events[1].errors == [])
        let recovered = try read(sampled(idle + stuffing + idle + ext), baud: nil, offset: 1, limit: 1)
        try check(recovered.total == 2 && recovered.errorCount == 1 && recovered.events[0].errors.isEmpty)
        try check(recovered.events[0].fields["id"] == "0x18DAF110")
        var glitch = sampled(idle + base + idle + ext)
        glitch[idle.count * 20 + 5] = 1
        let disturbed = try read(glitch)
        try check(disturbed.events.first?.errors == ["timing"] && disturbed.events.last?.errors == [])
        let full = sampled(idle + base)
        for n in stride(from: idle.count * 20 + 1, to: full.count, by: 19) {
            let cut = try read(Array(full.prefix(n)))
            try check(cut.total == 1 && cut.events[0].errors == ["truncated"])
            try check(cut.events[0].first + cut.events[0].count == n)
        }
        try check(try read(Array(full.dropLast())).events[0].errors == ["truncated"])
    }

    static func invalid() throws {
        try rejects(read([]))
        try rejects(read([0,1,2]))
        for baud in [-1,0,1_000_001,Double.infinity,.nan] { try rejects(read([0,1], baud: baud)) }
        for rate in [-1,0,1_999_999,Double.infinity,.nan] { try rejects(read([0,1], rate: rate)) }
        try rejects(read([1], offset: -1))
        try rejects(read([1], limit: -1))
        try rejects(read([1], limit: 4097))
        for bit: UInt8 in [0,1] {
            let silent = try read([UInt8](repeating: bit, count: 1024), baud: nil)
            try check(silent.total == 0 && silent.confidence == 0 && silent.baud == nil)
        }
        let clock = sampled((0..<256).map { UInt8($0 % 2) })
        try check(try read(clock, baud: nil).confidence < 0.25)
        var seed: UInt64 = 7
        let noise: [UInt8] = (0..<12000).map { _ in
            seed = 6364136223846793005 &* seed &+ 1
            return UInt8(seed >> 63)
        }
        try check(try read(noise, baud: nil).confidence < 0.25)
    }

    static func large() throws {
        let n = Waveform.maxSamples
        let alternating = (0..<n).map { UInt8($0 & 1) }
        try check(try read(alternating, baud: nil).confidence == 0)
        let repeated = (0..<n).map { UInt8(($0 / 24 + 1) & 1) }
        let bad = try read(repeated, rate: 4_000_000, baud: 1_000_000, limit: 1)
        try check(bad.total > 40_000 && bad.total == bad.errorCount && bad.events.count == 1)
        let single = sampled(idle + base, period: 4)
        var dense = [UInt8]()
        while dense.count + single.count <= n { dense += single }
        let page = try read(dense, rate: 2_000_000, baud: nil, offset: 4000, limit: 2)
        try check(page.total == n / single.count && page.events.count == 2 && page.errorCount == 0)
        try check(page.events[0].first == 4000 * single.count + 64)

        // Exercise the least-oversampled end of the range. Most of these
        // nominal bit rates are absent from the common-rate table.
        for i in 0..<240 {
            let period = 4 + Double(i) / 20
            let id = (i * 73) % 2048
            let bytes = (0..<(i % 9)).map { ($0 * 75 + i) & 255 }
            let remote = i % 7 == 0
            let f = frame(id, extended: i % 2 == 0, remote: remote, bytes: bytes)
            let bits = sampled(idle + f + idle, period: period)
            let result = try read(bits, rate: 2_000_000, baud: nil)
            guard result.total == 1 && result.errorCount == 0 && result.confidence >= 0.9,
                  abs((result.baud ?? 0) * period / 2_000_000 - 1) < 0.03 else {
                throw ScopeError("CAN timing case \(i) (\(period) samples per bit) failed: \(result)")
            }
            try check(result.events[0].bytes == (remote ? [] : bytes))
        }
    }

    static func main() {
        do {
            try example()
            try formats()
            try rates()
            try corruption()
            try invalid()
            if CommandLine.arguments.contains("--large") { try large() }
            print("CANTests passed")
        } catch {
            fputs(error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
