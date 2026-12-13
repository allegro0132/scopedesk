import Foundation

@main
enum USBTests {
    typealias Lines = (LogicSignal, LogicSignal)

    static func sampled(_ symbols: String, low: Bool = false, rate: Double = 96e6,
                        drift: Double = 0, delay: Int = 0) -> Lines {
        var p = [UInt8](), m = [UInt8]()
        let period = rate / (low ? 1.5e6 : 12e6) * (1 + drift)
        for (i, s) in symbols.enumerated() {
            let width = Int((Double(i + 1) * period).rounded()) - p.count
            let plus = s == "1" || s == (low ? "K" : "J")
            let minus = s == "1" || s == (low ? "J" : "K")
            p.append(contentsOf: repeatElement(plus ? 1 : 0, count: width))
            m.append(contentsOf: repeatElement(minus ? 1 : 0, count: width))
        }
        if delay > 0 { m = Array(repeating: m[0], count: delay) + m.dropLast(delay) }
        return (LogicSignal(bits: p, rateHz: rate), LogicSignal(bits: m, rateHz: rate))
    }

    static func decode(_ lines: Lines, _ bus: LogicBus = .usbfs, _ offset: Int = 0,
                       _ limit: Int = 256) throws -> LogicOutput {
        try LogicDecode.usb(lines.0, secondary: lines.1, options: LogicOptions(bus: bus, secondary: "A1"),
                            offset: offset, limit: limit)
    }

    // Independent NRZ test vectors, in time order. No decoder CRC routine or
    // example generator is involved in any of the protocol checks below.
    static func wire(_ nrz: String, stuff: Bool = true) -> String {
        var state: Character = "J"
        let bits = stuff ? nrz.replacingOccurrences(of: "111111", with: "1111110") : nrz
        return String(bits.map { bit in
            if bit == "0" { state = state == "J" ? "K" : "J" }
            return state
        })
    }

    static func symbols(_ bytes: [Int], stuff: Bool = true) -> String {
        let bits = ([0x80] + bytes).map { byte in
            (0..<8).map { byte & (1 << $0) == 0 ? "0" : "1" }.joined()
        }.joined()
        return "JJJJ" + wire(bits, stuff: stuff) + "00JJJJ"
    }

    static let ack = "KJKJKJKKJJKJJKKK"
    static let setup = [0x2D, 0x15, 0xEF]
    static let request = [0xC3, 0x80, 6, 0, 1, 0, 0, 8, 0, 0xEB, 0x94]

    static func golden() throws {
        // USB-IF Cyclic Redundancy Checks in USB, pp. 5–6.
        let vectors: [(String, [Int], String, String)] = [
            ("00000001101001010000100011110100", [0xA5, 0x10, 0x2F], "SOF", "0x05"),
            ("00000001101101001010100011110111", setup, "SETUP", "0x1D"),
            ("00000001100001110101110010111100", [0xE1, 0x3A, 0x3D], "OUT", "0x07"),
            ("00000001100101100000111001001110", [0x69, 0x70, 0x72], "IN", "0x0E"),
            ("00000001101001011000000000010111", [0xA5, 1, 0xE8], "SOF", "0x1D"),
            ("0000000111000011000000001000000001000000110000001111011101011110",
             [0xC3, 0, 1, 2, 3, 0xEF, 0x7A], "DATA0", "0x7AEF"),
            ("0000000111010010110001001010001011100110100100010111000000111000",
             [0x4B, 0x23, 0x45, 0x67, 0x89, 0x0E, 0x1C], "DATA1", "0x1C0E")
        ]
        for (bits, bytes, pid, crc) in vectors {
            for low in [true, false] {
                let trace = sampled("JJJJ" + wire(bits) + "00JJJJ", low: low)
                let out = try decode(trace, low ? .usbls : .usbfs)
                precondition(out.total == 1 && out.events[0].bytes == bytes)
                let event = out.events[0], fields = event.fields
                precondition(fields["pid"] == pid && fields["crc"] == crc && fields["crcOK"] == "true")
                if pid == "SOF" && low {
                    precondition(event.errors == ["speed"] && out.confidence == 0)
                    continue
                }
                precondition(out.errorCount == 0 && out.confidence > 0.9)
                precondition(event.first == (low ? 64 : 8) * 4)
                precondition(event.count == (low ? 64 : 8) * (wire(bits).count + 3))
                if pid == "SOF" { precondition(fields["frame"] == (bytes[1] == 1 ? "1" : "1808")) }
                if pid == "SETUP" { precondition(fields["address"] == "21" && fields["endpoint"] == "14") }
                if pid == "OUT" { precondition(fields["address"] == "58" && fields["endpoint"] == "10") }
                if pid == "IN" { precondition(fields["address"] == "112" && fields["endpoint"] == "4") }
            }
        }
        let handshake = try decode(sampled(ack + "00JJJJ" + symbols([0x5A]) + symbols([0x1E])))
        precondition(handshake.events.map(\.value) == ["ACK", "NAK", "STALL"] && handshake.errorCount == 0)
        let pre = try decode(sampled("JJJJKJKJKJKKJKKKKKJKJJJJ"))
        precondition(pre.events.first?.kind == "preamble" && pre.errorCount == 0)
        let zero = try decode(sampled(symbols([0x4B, 0, 0])))
        precondition(zero.events[0].fields["payloadLength"] == "0" && zero.errorCount == 0)
    }

    static func control() throws {
        let get = symbols(setup) + symbols(request)
        let detail = try decode(sampled(get), .usbfs, 1, 1)
        let fields = detail.events[0].fields
        precondition(detail.total == 2 && fields["token"] == "SETUP" && fields["endpoint"] == "14")
        precondition(fields["request"] == "GET_DESCRIPTOR" && fields["wValue"] == "0x0100")
        precondition(fields["wLength"] == "8" && fields["direction"] == "IN" && fields["bRequest"] == "0x06")
        let vendor = [0xC3, 0xC1, 6, 0x34, 0x12, 0x78, 0x56, 0, 0, 0x50, 0xAF]
        let custom = try decode(sampled(symbols(setup) + symbols(vendor)))
        let f = custom.events[1].fields
        precondition(custom.errorCount == 0 && f["request"] == nil && f["type"] == "vendor")
        precondition(f["recipient"] == "interface" && f["bmRequestType"] == "0xC1" && f["direction"] == "none")
        precondition(f["wValue"] == "0x1234" && f["wIndex"] == "0x5678")
        for prefix in ["", symbols([0x2D, 0x15, 0xFF]), symbols(setup) + symbols([0xD2]),
                       symbols(setup) + String(repeating: "J", count: 64), symbols(setup) + "111"] {
            let result = try decode(sampled(prefix + symbols(request)))
            precondition(result.events.last?.fields["request"] == nil)
        }
        for (data, reason) in [([0x4B] + request.dropFirst(), "setupPID"), ([0xC3, 0, 0], "setupLength"),
                               (request.dropLast() + [0x95], "crc16")] {
            let result = try decode(sampled(symbols(setup) + symbols(Array(data))))
            precondition(result.events[1].errors.contains(reason) && result.events[1].fields["request"] == nil)
        }
    }

    static func errors() throws {
        let lastStuff = symbols([0xC3, 0xF9, 0x80, 0xFD])
        let good = try decode(sampled(lastStuff))
        precondition(good.errorCount == 0 && Int(good.events[0].fields["stuffBits"]!)! >= 1)
        let cases: [(String, String)] = [
            (symbols([0xF2]), "pidComplement"), (symbols([0x96]), "unsupportedPID"),
            (symbols([0xE1, 0, 0]), "crc5"), (symbols([0xC3, 0, 1]), "crc16"),
            (symbols([0xE1]), "tokenLength"), (symbols([0xC3]), "dataLength"),
            (symbols([0xD2, 0]), "handshakeLength"), (ack + "0JJ", "eop"),
            (ack + "00KKKK", "eop"), (ack + "J00JJ", "bitAlignment"), (ack + "111", "se1"),
            (ack, "truncated"), (ack + "00", "truncated"), ("KJKJK", "truncated"),
            (wire("0000000001001011") + "00JJ", "sync"), ("KJKJKJKK00JJ", "missingPID"),
            (symbols([0xC3, 0xFF, 0xFF, 0, 0], stuff: false), "bitStuff"),
            (String(lastStuff.dropLast(7)) + "00JJJJ", "bitStuff")
        ]
        for (signal, reason) in cases {
            let out = try decode(sampled("JJJJ" + signal))
            precondition(out.events.first?.errors.contains(reason) == true, "\(reason): \(out.events)")
            precondition(out.firstErrorOffset == 0 && out.confidence < 0.7)
        }
        let dribble = try decode(sampled(ack + "KK00JJ"))
        precondition(dribble.errorCount == 0 && dribble.events[0].fields["dribbleBits"] == "2")
        let recover = try decode(sampled(ack + "JJJJJJJJJJJJ" + symbols([0x1E])))
        precondition(recover.events[0].errors.contains("missingEOP") && recover.events.last?.value == "STALL")
        let clipped = try decode(sampled(String(symbols([0xC3, 0, 0]).dropLast(6))))
        precondition(clipped.events[0].errors.contains("truncated") && clipped.events[0].bytes == [0xC3, 0, 0])
        precondition(clipped.events[0].fields["crcOK"] == nil && clipped.events[0].fields["payloadLength"] == nil)
        let mixed = try decode(sampled(symbols([0xD2]) + symbols([0xC3, 0, 1]) + symbols([0x5A])), .usbfs, 2, 1)
        precondition(mixed.firstErrorOffset == 1 && mixed.errorCount == 1 && mixed.events[0].value == "NAK")
        let bus = try decode(sampled("JJ00JJ111JJ" + String(repeating: "0", count: 48) + "JJ"))
        precondition(bus.events.map(\.kind) == ["error", "error", "resetCandidate"])
        let idle = try decode(sampled("JJ00JJ", low: true), .usbls)
        precondition(idle.events.first?.kind == "keepAlive" && idle.confidence == 0)
        let reset = try decode(sampled("JJ" + String(repeating: "0", count: 15000) + "JJ", low: true), .usbls)
        precondition(reset.events.first?.kind == "reset" && reset.details["resets"] == "1")
    }

    static func timing() throws {
        let bytes = [0xC3] + Array(repeating: 255, count: 1023) + [0xBF, 0x40]
        let all = symbols(bytes)
        for (rate, drift, skew) in [(48e6, 0.0, 0), (100e6, -0.002, 1), (125e6, 0.002, 2)] {
            let out = try decode(sampled(all, rate: rate, drift: drift, delay: skew))
            precondition(out.total == 1 && out.errorCount == 0 && out.events[0].bytes == bytes)
            precondition(Int(out.details["stuffBits"]!)! > 1300)
            if skew > 0 { precondition(Int(out.details["crossovers"]!)! > 1000) }
        }
        let tooLong = try decode(sampled(symbols([0xC3] + Array(repeating: 255, count: 1024) + [1, 0x4F])))
        precondition(tooLong.events[0].errors.contains("packetTooLong") && tooLong.events[0].bytes.count == 1026)
        precondition(tooLong.events[0].fields["crcOK"] == nil)
        let lowLong = symbols([0xC3] + Array(repeating: 255, count: 9) + [0xF1, 0x7F])
        let short = try decode(sampled(lowLong, low: true), .usbls)
        precondition(short.events[0].errors == ["dataLength"])
        for drift in [-0.012, 0.012] {
            let signal = sampled(symbols(setup) + symbols(request), low: true, rate: 25e6, drift: drift, delay: 2)
            let out = try decode(signal, .usbls)
            precondition(out.errorCount == 0 && out.events[1].fields["request"] == "GET_DESCRIPTOR")
        }
    }

    static func examples() throws {
        for bus in [LogicBus.usbls, .usbfs] {
            let levels = LogicDecode.usbExample(bus)
            let inputs = (LogicSignal(bits: levels["A0"]!, rateHz: 96e6), LogicSignal(bits: levels["A1"]!, rateHz: 96e6))
            let all = try decode(inputs, bus)
            precondition(all.total == 15 && all.errorCount == 0 && all.confidence > 0.95)
            precondition(all.baud == (bus == .usbls ? 1.5e6 : 12e6))
            precondition(all.events[0].kind == (bus == .usbls ? "keepAlive" : "token"))
            precondition(all.events[2].fields["request"] == "GET_DESCRIPTOR")
            precondition(all.events[8].fields["payloadLength"] == "0" && all.events.last?.value == "NAK")
            precondition(all.details["payloadBytes"] == "20")
            let page = try decode(inputs, bus, 2, 2)
            let score = try decode(inputs, bus, 0, 0)
            precondition(page.events == Array(all.events[2...3]) && page.total == all.total)
            precondition(score.events.isEmpty && score.details == all.details && score.confidence == all.confidence)
            let other = try decode(inputs, bus == .usbls ? .usbfs : .usbls)
            let swapped = try decode((inputs.1, inputs.0), bus)
            precondition(other.confidence < 0.3 && swapped.confidence < 0.3)
            let doubled = (LogicSignal(bits: inputs.0.bits + inputs.0.bits, rateHz: 96e6),
                           LogicSignal(bits: inputs.1.bits + inputs.1.bits, rateHz: 96e6))
            let repeated = try decode(doubled, bus)
            precondition(repeated.total == all.total * 2 && repeated.errorCount == 0)
            print(bus.rawValue, inputs.0.count, all.total, all.details)
        }
    }

    static func selections() throws {
        let full = sampled(symbols(setup) + symbols(request) + symbols([0xD2]), rate: 100e6, delay: 1)
        for start in stride(from: 0, to: full.0.count, by: 11) {
            let end = min(full.0.count, start + 877)
            let cut = (LogicSignal(bits: Array(full.0.bits[start..<end]), rateHz: 100e6),
                       LogicSignal(bits: Array(full.1.bits[start..<end]), rateHz: 100e6))
            let out = try decode(cut), stats = try decode(cut, .usbfs, 0, 0)
            var previous = 0
            for event in out.events {
                precondition(event.first >= previous && event.count > 0 && event.first + event.count <= end - start)
                previous = event.first + event.count
            }
            precondition(stats.details == out.details && out.total == stats.total && out.errorCount == stats.errorCount)
        }
    }

    static func limits() throws {
        let short = sampled("JJJJK")
        for (wave, bus, offset, limit) in [(short, LogicBus.uart, 0, 1), (short, .usbfs, -1, 1),
                                           (short, .usbfs, 0, 4097), (short, .usbfs, 0, -1),
                                           (sampled("JJ", rate: 47e6), .usbfs, 0, 1),
                                           (sampled("JJ", rate: 5e6), .usbls, 0, 1),
                                           ((short.0, sampled("K").1), .usbfs, 0, 1)] {
            do {
                _ = try decode(wave, bus, offset, limit)
                preconditionFailure("invalid input accepted")
            } catch is ScopeError {}
        }
        let one = sampled("JJJJ" + ack + "00JJJJ", rate: 48e6)
        let n = 2_000_000, repeats = n / one.0.count
        func repeated(_ line: LogicSignal) -> LogicSignal {
            var bits = [UInt8]()
            bits.reserveCapacity(n)
            for _ in 0..<repeats { bits += line.bits }
            bits += Array(repeating: line.bits.last!, count: n - bits.count)
            return LogicSignal(bits: bits, rateHz: line.rateHz)
        }
        let long = (repeated(one.0), repeated(one.1))
        let page = try decode(long, .usbfs, 1000, 4096)
        let score = try decode(long, .usbfs, 0, 0)
        precondition(page.total == repeats && score.total == repeats && page.errorCount == 0)
        precondition(page.events.count == 4096 && score.events.isEmpty && score.details == page.details)
        precondition(page.events[0].first == 1000 * one.0.count + 16)
        let square = LogicSignal(bits: (0..<n).map { UInt8($0 & 1) }, rateHz: 96e6)
        let noise = try decode((square, square), .usbfs, 0, 0)
        precondition(noise.confidence == 0 && noise.events.isEmpty)
    }

    static func main() throws {
        try golden()
        try control()
        try errors()
        try timing()
        try examples()
        try selections()
        try limits()
        print("USB LS/FS tests passed")
    }
}
