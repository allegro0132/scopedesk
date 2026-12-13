import Foundation

/// Test transmitter. Entries are bits in chronological order, table 5-1
/// read right-to-left. The CRC uses MSB-first polynomial division.
private struct PDVector {
    static let digits = ["01111", "10010", "00101", "10101", "01010", "11010", "01110", "11110",
                         "01001", "11001", "01101", "11101", "01011", "11011", "00111", "10111"]
    static let sync = ["00011", "10001", "01100", "11100", "10011"]
    static let sop = [0,0,0,1], prime = [0,0,2,2], doublePrime = [0,2,0,2]
    static let hard = [3,3,3,4], cable = [3,0,3,2]
    var symbols: [String]
    var bits: [UInt8] {
        let preamble = (0..<64).map { UInt8($0 % 2) }
        return preamble + symbols.joined().utf8.map { $0 - 48 }
    }

    static func crc(_ bytes: [Int]) -> Int {
        var state = UInt32.max
        for byte in bytes {
            for bit in 0...7 {
                let invert = Int(state >> 31) != ((byte >> bit) & 1)
                state <<= 1
                if invert { state ^= 0x04c11db7 }
            }
        }
        var result = 0
        for bit in 0..<32 { result = (result << 1) | Int((~state >> bit) & 1) }
        return result
    }

    static func bytes(_ x: Int, _ n: Int = 4) -> [Int] { (0..<n).map { x >> ($0 * 8) & 255 } }

    init(_ header: Int? = nil, sop: [Int] = sop, objects: [Int] = [], extended: [Int] = [],
         crc: Int? = nil) {
        symbols = sop.map { Self.sync[$0] }
        guard let header else { return }
        var content = Self.bytes(header, 2) + extended
        for object in objects { content += Self.bytes(object) }
        let check = crc ?? Self.crc(content)
        for b in content + Self.bytes(check) {
            symbols += [Self.digits[b % 16], Self.digits[b / 16]]
        }
        symbols.append("10110")
    }

    func samples(_ period: Double = 40, idle: UInt8 = 1, margin: Int = 1200, skew: Double = 0) -> [UInt8] {
        let gap = [UInt8](repeating: idle, count: margin)
        var line: UInt8 = 0
        var waveform = [UInt8]()
        for (i, bit) in bits.enumerated() {
            let midpoint = Int(((Double(i) + 0.5 + skew) * period).rounded())
            let next = Int((Double(i + 1) * period).rounded())
            waveform += repeatElement(line, count: midpoint - waveform.count)
            if bit == 1 { line ^= 1 }
            waveform += repeatElement(line, count: next - waveform.count)
            line ^= 1
        }
        waveform += repeatElement(line, count: Int(period.rounded()))
        waveform += repeatElement(0, count: Int(period.rounded()))
        return gap + waveform + gap
    }
}

@main
private enum PowerDeliveryTests {
    private final class Sink: LogicEventConsumer, @unchecked Sendable {
        var events = [LogicEvent]()
        func consume(_ event: LogicEvent) { events.append(event) }
    }
    static func check(_ condition: @autoclosure () throws -> Bool, _ info: String = "", line: Int = #line) throws {
        if try !condition() { throw ScopeError("PowerDeliveryTests.swift:\(line) failed \(info)") }
    }

    static func rejects<T>(_ body: @autoclosure () throws -> T, line: Int = #line) throws {
        do { _ = try body() } catch { return }
        throw ScopeError("PowerDeliveryTests.swift:\(line) accepted bad input")
    }

    static func read(_ bits: [UInt8], rate: Double = 12e6, baud: Double? = nil,
                     offset: Int = 0, limit: Int = 256) throws -> LogicOutput {
        let signal = LogicSignal(bits: bits, rateHz: rate)
        let result = try LogicDecode.powerDelivery(signal, options: LogicOptions(bus: .usbpd, baud: baud),
                                                  offset: offset, limit: limit)
        try check((0...1).contains(result.confidence))
        try check(result.errorCount <= result.total && result.events.count <= limit)
        for item in result.events {
            try check(item.first >= 0 && item.count > 0 && item.first + item.count <= bits.count)
        }
        return result
    }

    static func event(_ v: PDVector) throws -> LogicEvent {
        let result = try read(v.samples())
        try check(result.total == 1, "\(result)")
        return result.events[0]
    }

    static func example() throws {
        guard let trace = LogicDecode.powerDeliveryExample()["A0"] else { throw ScopeError("USB PD A0 missing") }
        let source = PDVector(0x31a1, objects: [0x0401912c, 0x0002d12c, 0xc0dc213c])
        let request = PDVector(0x1082, objects: [0x230320c8])
        let reference = [source, PDVector(0x81), request, PDVector(0x1a1), PDVector(0x3a3),
                         PDVector(0x281), PDVector(0x5a6), PDVector(0x481)]
        var expected = [UInt8](repeating: 1, count: 1200)
        for v in reference { expected += v.samples().dropFirst(1200) }
        try check(expected == trace && trace.count == 65520)
        let out = try read(trace)
        try check(out.total == 8 && out.errorCount == 0 && out.confidence > 0.95, "\(out)")
        try check(out.baud == 300_000 && out.details["baudSource"] == "preamble")
        try check(out.details["validPackets"] == "8" && out.details["crcMatched"] == "8")
        try check(out.details["completedNegotiations"] == "1")
        let e = out.events
        try check(e.map(\.first) == [1200,13240,20480,29320,36560,43800,51040,58280])
        try check(e.map(\.count) == [10760,5960,7560,5960,5960,5960,5960,5960])
        try check(e.map { $0.fields["message"] } == ["Source_Capabilities","GoodCRC","Request","GoodCRC",
                                                         "Accept","GoodCRC","PS_RDY","GoodCRC"])
        let a = e[0].fields
        try check(a["sop"] == "SOP" && a["header"] == "0x31A1" && a["revision"] == "3.0")
        try check(a["objectCount"] == "3" && a["object2"] == "0x0002D12C")
        try check(a["pdo1"] == "fixed 5000 mV 3000 mA" && a["pdo3"] == "PPS 3300…11000 mV 3000 mA")
        try check(a["crc"] == "0xB4FE4470" && a["crcOK"] == "true" && a["eop"] == "true")
        try check(e[2].fields["powerRole"] == "sink" && e[2].fields["dataRole"] == "UFP")
        try check(e[2].bytes == [0xc8,0x20,3,0x23] && e[4].bytes.isEmpty)
        for (i, stage) in [(2,"requested"), (4,"accepted"), (6,"ready")] {
            let fields = e[i].fields
            try check(fields["negotiation"] == stage && fields["objectPosition"] == "2")
            try check(fields["pdoType"] == "fixed" && fields["voltageMV"] == "9000")
            try check(fields["operatingCurrentMA"] == "2000" && fields["operatingPowerMW"] == "18000")
        }
        let page = try read(trace, offset: 6, limit: 1)
        try check(page.total == 8 && page.events == [e[6]] && page.details == out.details)
        let none = try read(trace, limit: 0)
        try check(none.events.isEmpty && none.details == out.details && none.confidence == out.confidence)
        let consumer = Sink()
        let streamed = try LogicDecode.powerDelivery(LogicSignal(bits: trace, rateHz: 12e6),
            options: LogicOptions(bus: .usbpd), offset: 1, limit: 0, consumer: consumer)
        try check(consumer.events == e && streamed.total == 8 && streamed.events.isEmpty)
        try check(try read(trace, baud: 300_000).events == e)
        try check(try read(trace.map { 1 - $0 }).events == e)
        try check(try event(request).fields["pdoKnown"] == "false")
        try check(try event(request).fields["voltageMV"] == nil)
    }

    static func published() throws {
        // ST AN5164 page 18. These checksums came from a separate trace.
        let frames = [(0x0041,0xa8bb6cbb), (0x0161,0x4a38788f), (0x0241,0x46b50d97),
                      (0x0566,0x02142a51), (0x0441,0xafd6a8a2)]
        for (h, crc) in frames {
            let item = try event(PDVector(h, crc: crc))
            try check(item.kind == "control" && item.errors.isEmpty)
            try check(item.fields["revision"] == "2.0" && item.fields["crcOK"] == "true")
            try check(item.fields["messageID"] == String((h >> 9) & 7))
        }
        let st = PDVector(0x31a1, objects: [0x1912c, 0x2d12c, 0x4b12c], crc: 0x969d77b4)
        let e = try event(st)
        try check(e.errors.isEmpty && e.fields["expectedCRC"] == "0x969D77B4")
        try check(e.fields["pdo3"] == "fixed 15000 mV 3000 mA")
    }

    static func packets() throws {
        for (codes, name) in [(PDVector.prime,"SOP'"), (PDVector.doublePrime,"SOP''"),
                              ([0,4,4,2],"SOP'_Debug"), ([0,4,2,1],"SOP''_Debug")] {
            let e = try event(PDVector(0x118f, sop: codes, objects: [0xff008001]))
            try check(e.errors.isEmpty && e.fields["sop"] == name && e.fields["cablePlug"] == "true")
            try check(e.fields["powerRole"] == nil && e.fields["message"] == "Vendor_Defined")
        }
        for (codes, name) in [(PDVector.hard,"Hard_Reset"), (PDVector.cable,"Cable_Reset")] {
            let result = try read(PDVector(sop: codes).samples())
            let e = result.events.first
            try check(result.details["resets"] == "1" && result.confidence > 0.7)
            try check(e?.kind == "reset" && e?.fields["message"] == name && e?.count == 3360)
            try check(e?.fields["header"] == nil && e?.fields["crc"] == nil && e?.errors == [])
        }
        let data = (0..<260).map { $0 & 255 }
        let whole = try event(PDVector(0x8082, extended: [4,1] + data))
        try check(whole.kind == "extended" && whole.fields["dataSize"] == "260" && whole.errors.isEmpty)
        try check(whole.fields["message"] == "Status" && whole.fields["chunked"] == "false")
        try check(whole.bytes == [4,1] + data)
        let first = try event(PDVector(0xf081, extended: [29,128] + Array(data.prefix(26))))
        try check(first.errors.isEmpty && first.fields["chunked"] == "true" && first.fields["chunkNumber"] == "0")
        let last = try event(PDVector(0xa081, extended: [29,136,26,27,28,0,0,0]))
        try check(last.errors.isEmpty && last.fields["chunkNumber"] == "1" && last.fields["dataSize"] == "29")
        let ask = try event(PDVector(0x9081, extended: [0,140,0,0]))
        try check(ask.errors.isEmpty && ask.fields["requestChunk"] == "true")
    }

    static func contracts() throws {
        let fixed = 0x1912c
        let battery = (1 << 30) | (240 << 20) | (100 << 10) | 80
        let variable = (2 << 30) | (240 << 20) | (100 << 10) | 300
        let source = PDVector(0x41a1, objects: [fixed,battery,variable,0xc0dc213c])
        let batteryRequest = PDVector(0x1082, objects: [(2 << 28) | (40 << 10) | 60])
        let giveBack = PDVector(0x1082, objects: [(3 << 28) | (1 << 27) | (250 << 10) | 100])
        let pps = PDVector(0x1082, objects: [(4 << 28) | (420 << 9) | 40])
        let trace = source.samples() + batteryRequest.samples() + giveBack.samples() + pps.samples()
        let out = try read(trace)
        try check(out.total == 4 && out.errorCount == 0)
        let e = out.events
        try check(e[0].fields["pdo2"] == "battery 5000…12000 mV 20000 mW")
        try check(e[1].fields["operatingPowerMW"] == "10000" && e[1].fields["maxPowerMW"] == "15000")
        try check(e[2].fields["minCurrentMA"] == "1000" && e[2].fields["voltageMV"] == nil)
        try check(e[3].fields["voltageMV"] == "8400" && e[3].fields["operatingCurrentMA"] == "2000")
        let avs = 0xd0000000 | (360 << 17) | (150 << 8) | 140
        let epr = try event(PDVector(0x2089, objects: [(8 << 28) | (1120 << 9) | 60, avs]))
        try check(epr.fields["voltageMV"] == "28000" && epr.fields["pdoType"] == "EPR_AVS")
        for v in [PDVector(sop: PDVector.hard), PDVector(0xad), PDVector(0x11a1, objects: [fixed], crc: 1)] {
            let lost = try read(source.samples() + v.samples() + pps.samples())
            try check(lost.events.last?.fields["pdoKnown"] == "false")
        }
        for blocker in [PDVector(0x1a4), PDVector(0x1ac), PDVector(0x1a3, crc: 0), PDVector(sop: PDVector.hard)] {
            let result = try read(trace + blocker.samples() + PDVector(0x3a3).samples() + PDVector(0x5a6).samples())
            try check(result.details["completedNegotiations"] == "0")
        }
    }

    static func damage() throws {
        let good = PDVector(0x41)
        var bad = good
        bad.symbols[0] = "00000"
        try check(try event(bad).errors == ["orderedSet"])
        bad = good
        bad.symbols[4] = "00000"
        try check(try event(bad).errors == ["symbol"])
        bad.symbols[4] = "10110"
        try check(try event(bad).errors == ["earlyEOP"])
        bad = good
        bad.symbols[bad.symbols.count - 1] = "01111"
        let e = try event(bad)
        try check(e.errors == ["eop"] && e.fields["crcOK"] == "true" && e.fields["eop"] == "false")
        for (v, cause) in [(PDVector(0x41, crc: 0), "crc"), (PDVector(0xc1), "revision"),
                           (PDVector(0xa1, sop: PDVector.prime), "reserved"),
                           (PDVector(0x8082, extended: [5,1]), "length"),
                           (PDVector(0x9082, extended: [26,128,0,0]), "chunk"),
                           (PDVector(0x2082, objects: [1,2]), "objectCount")] {
            let result = try read(v.samples() + good.samples(), offset: 1, limit: 1)
            try check(result.total == 2 && result.errorCount == 1 && result.firstErrorOffset == 0, "\(result)")
            try check(result.events.first?.fields["crcOK"] == "true")
            try check(try event(v).errors == [cause])
        }
        var glitch = good.samples()
        glitch[1200 + 64 * 40 + 5] ^= 1
        let recovered = try read(glitch + good.samples())
        try check(recovered.total == 2 && recovered.errorCount == 1)
        try check(recovered.events[0].errors == ["timing"] && recovered.events[1].errors == [])
        for n in [3761,3960,4900,7100,7159] {
            let short = try read(Array(good.samples().prefix(n)))
            try check(short.total == 1 && short.events[0].errors == ["truncated"], "\(n) \(short)")
            try check(short.events[0].count == n - 1200 && short.confidence < 0.7)
        }
    }

    static func timing() throws {
        let v = PDVector(0x7181, objects: Array(0...6))
        for (sampleRate, baud) in [(12e6,300e3),(12e6,270e3),(12e6,330e3),(5e6,296e3),
                                   (2e6,315e3),(1.2e6,300e3),(1.32e6,330e3)] {
            let period = sampleRate / baud
            for idle: UInt8 in [0,1] {
                let bits = v.samples(period, idle: idle, skew: period > 10 ? 0.07 : 0)
                let result = try read(bits, rate: sampleRate)
                try check(result.total == 1 && result.errorCount == 0, "\(period) \(result)")
                let e = result.events[0]
                try check(abs(e.first - 1200) <= 1 && e.fields["inferredStart"] == String(idle == 0))
                try check(abs((result.baud ?? 0) / baud - 1) < 0.01)
                try check(e.bytes.count == 28 && e.fields["object7"] == "0x00000006")
                let manual = try read(bits, rate: sampleRate, baud: baud)
                try check(manual.errorCount == 0 && manual.total == 1 && manual.baud == baud)
            }
        }
        let start = try read(v.samples(margin: 0))
        try check(start.total == 1 && start.events[0].first == 0)
        try check(try read(v.samples(48)).total == 0)
        try check(try read(v.samples(32)).total == 0)
    }

    static func invalid() throws {
        try rejects(read([]))
        try rejects(read([1,2]))
        try rejects(read([1], limit: -1))
        try rejects(read([1], limit: 4097))
        try rejects(read([1], offset: -1))
        for rate in [0,1e6,.nan,.infinity] { try rejects(read([0], rate: rate)) }
        for baud in [0,269999,330001,Double.nan,.infinity] { try rejects(read([0], baud: baud)) }
        try check(try read([UInt8](repeating: 0, count: 8000)).confidence == 0)
    }

    static func large() throws {
        let max = Waveform.maxSamples
        for width in [1,20,40] {
            let clock = (0..<max).map { UInt8(($0 / width) & 1) }
            try check(try read(clock).confidence == 0)
        }
        let v = PDVector(0x41)
        let frame = v.samples(4, margin: 24)
        var input = [UInt8]()
        while input.count + frame.count <= max { input += frame }
        let total = max / frame.count
        let page = try read(input, rate: 1.2e6, offset: total - 1, limit: 1)
        try check(page.total == total && page.errorCount == 0)
        try check(page.events.first?.first == (total - 1) * frame.count + 24)
        for i in 0...600 {
            let period = 4 + (i < 300 ? Double(i) * 0.003 : Double(i - 300) * 0.137)
            let bits = v.samples(period, idle: UInt8(i % 2))
            let output = try read(bits, rate: period * 300_000)
            try check(output.total == 1 && output.errorCount == 0, "\(period) \(output)")
        }
    }

    static func main() {
        do {
            try example()
            try published()
            try packets()
            try contracts()
            try damage()
            try timing()
            try invalid()
            if CommandLine.arguments.contains("--large") { try large() }
            print("PowerDeliveryTests passed")
        } catch {
            fputs(error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
