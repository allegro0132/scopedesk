import Foundation

private final class FlexSink: LogicEventConsumer, @unchecked Sendable {
    var events = [LogicEvent]()
    func consume(_ event: LogicEvent) { events.append(event) }
}

/// Exact wire bytes are fixed fixtures, independent of the production CRC.
/// Synthesize the wire and digitize with a separate fractional sample clock.
private struct FlexWire {
    var bits = [UInt8]()

    @discardableResult
    mutating func frame(_ bytes: [UInt8], tss: Int = 5, idle: Int = 16) -> Range<Int> {
        bits += repeatElement(1, count: idle)
        let start = bits.count
        bits += repeatElement(0, count: tss)
        bits += [1]
        for byte in bytes {
            bits += [1, 0]
            var mask: UInt8 = 128
            while mask > 0 {
                bits.append(byte & mask == 0 ? 0 : 1)
                mask >>= 1
            }
        }
        bits += [0, 1]
        return start..<bits.count
    }

    func signal(_ width: Double = 8, at baud: Double = 10e6, drift: Double = 0) -> LogicSignal {
        let p = width * (1 + drift)
        let samples = (0..<Int(ceil(p * Double(bits.count)))).map { bits[min(bits.count - 1, Int(Double($0) / p))] }
        return LogicSignal(bits: samples, rateHz: width * baud)
    }
}

@main enum FlexRayTests {
    // FlexRay Conformance Test §2.7.5 codewords published in CRC RevEng.
    private static let nullA: [UInt8] = [0x18,0x02,0x02,0x09,0x88,0,0,0xf3,0x39,0xc1]
    private static let nullB: [UInt8] = [0x18,0x02,0x02,0x09,0x88,0,0,0xd5,0xb9,0x10]
    private static let badHeader: [UInt8] = [0x60,0x0a,0x02,0x48,0xc8,1,2,0x64,0x6d,0x70]
    private static let dataA: [UInt8] = [0x21,0x23,0x04,0x4b,0xcc,0x11,0x22,0x33,0x44,0xdb,0xe1,0x23]
    private static let empty: [UInt8] = [0x27,0xff,0x01,0x99,0xbf,0x6b,0x90,0x00]
    private static let maximum: [UInt8] = [0x27,0xff,0xfe,0x4d,0x7f] + (0...253).map(UInt8.init) + [0x95,0x65,0x9c]

    static func check(_ test: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                      line: UInt = #line) throws {
        if try !test() { throw ScopeError("FlexRayTests.swift:\(line) \(message())") }
    }

    private static func decode(_ signal: LogicSignal, baud: Double? = nil, offset: Int = 0,
                               limit: Int = 16, sink: FlexSink? = nil) throws -> LogicOutput {
        let options = LogicOptions(bus: .flexray, baud: baud)
        let out = try LogicDecode.flexray(signal, options: options, offset: offset, limit: limit, consumer: sink)
        try check((0...1).contains(out.confidence) && out.total >= out.errorCount)
        try check(out.events.count == (sink == nil ? min(limit, max(0, out.total - offset)) : 0))
        var end = 0
        for e in sink?.events ?? out.events {
            try check(e.first >= end && e.count > 0 && e.first + e.count <= signal.count, "\(e)")
            try check(e.bytes.count <= 254)
            end = e.first + e.count
        }
        return out
    }

    static func example() throws {
        let wave = LogicSignal(bits: LogicDecode.flexrayExample()["A0"]!, rateHz: 80e6)
        let out = try decode(wave), e = out.events
        try check(out.baud == 10e6 && out.total == 3 && out.errorCount == 0 && out.confidence > 0.99, "\(out)")
        try check(out.details["channelA"] == "2" && out.details["channelB"] == "1")
        try check(out.details["crcMatched"] == "3" && out.details["headerCRCMatched"] == "3")
        try check(e[0].kind == "frame" && e[0].first == 128 && e[0].count == 1032)
        try check(e[0].fields["frameID"] == "2" && e[0].fields["cycleCount"] == "8")
        try check(e[0].fields["headerCRC"] == "0x4A9" && e[0].fields["frameCRC"] == "0xB0EF3E")
        try check(e[0].fields["sync"] == "true" && e[0].fields["startup"] == "true")
        try check(e[0].bytes == [16,32,48,64] && String(decoding: e[1].bytes.map(UInt8.init), as: UTF8.self) == "Scope!")
        try check(e[2].fields["channel"] == "B" && e[2].fields["payloadPreamble"] == "true")
        let page = try decode(wave, baud: 10e6, offset: 1, limit: 1)
        try check(page.events == [e[1]] && page.total == 3 && page.details["baudSource"] == "specified")
        let score = try decode(wave, limit: 0)
        try check(score.confidence == out.confidence && score.details == out.details)
        let sink = FlexSink()
        let result = try decode(wave, offset: 2, limit: 0, sink: sink)
        try check(sink.events == e && result.details == out.details)
    }

    static func vectors() throws {
        var wire = FlexWire()
        wire.frame(nullA, tss: 1, idle: 0)
        wire.frame(nullB, tss: 15)
        wire.frame(badHeader)
        wire.frame(empty)
        let out = try decode(wire.signal())
        try check(out.total == 4 && out.firstErrorOffset == 2 && out.errorCount == 1, "\(out)")
        let x = out.events
        try check(x[0].first == 0 && x[0].fields["nullFrame"] == "true" && x[0].bytes == [0,0])
        try check(x[0].fields["channel"] == "A" && x[0].fields["headerCRC"] == "0x026")
        try check(x[0].fields["expectedFrameCRCB"] == "0xD5B910" && x[1].fields["channel"] == "B")
        try check(x[2].errors == ["headerCRC"] && x[2].fields["frameCRCValid"] == "true")
        try check(x[2].fields["expectedHeaderCRC"] == "0x328" && x[2].fields["singleBitIndex"] == nil)
        try check(x[3].fields["frameID"] == "2047" && x[3].fields["cycleCount"] == "63" && x[3].bytes.isEmpty)

        var flags = FlexWire()
        flags.frame([0x20,0,3,0x3b,0xc3,1,2,0x95,0xdd,0x49])
        flags.frame([0x28,3,3,4,0x46,0,0,0x05,0xb5,0xde])
        flags.frame([0,3,3,0xbc,7,0,1,0x26,0xe8,0x80])
        flags.frame([0xa0,7,2,0x49,7,4,5,0x05,0x4e,0x55])
        let report = try decode(flags.signal())
        try check(report.events.flatMap(\.errors) == ["frameID","startupWithoutSync","nullPayload"])
        try check(report.events.last?.fields["reserved"] == "1" && report.details["crcMatched"] == "4")
    }

    static func timing() throws {
        var wire = FlexWire()
        wire.frame(maximum, tss: 3)
        wire.frame(dataA, tss: 12)
        for baud in [10e6, 5e6, 2.5e6] {
            for width in [4.0, 4.15, 5.3, 7.9, 8, 8.2, 9.875, 16, 32] {
                for drift in [0.0, 0.0012, -0.0012] {
                    let signal = wire.signal(width, at: baud, drift: drift)
                    let out = try decode(signal)
                    try check(out.baud == baud && out.errorCount == 0 && out.total == 2,
                              "\(baud) \(width) \(drift) \(out.details) \(out.events.map(\.errors))")
                    try check(out.events[0].bytes == Array(0...253) && out.events[0].fields["channel"] == "B")
                    try check(out.events[1].bytes == [0x11,0x22,0x33,0x44])
                }
            }
        }
    }

    static func errors() throws {
        for bit in 0..<(dataA.count * 8) {
            var bytes = dataA
            bytes[bit / 8] ^= 0x80 >> (bit % 8)
            var wire = FlexWire()
            wire.frame(bytes)
            let out = try decode(wire.signal())
            try check(out.total == 1 && out.errorCount == 1 && out.confidence < 0.3, "bit \(bit) \(out)")
            let e = out.events[0]
            try check(e.fields["singleBitIndex"] == String(bit) && e.fields["singleBitChannel"] == "A",
                      "bit \(bit) \(e)")
            try check(e.fields["channel"] == "unknown" && e.bytes == bytes[5...8].map(Int.init))
            try check(e.errors.contains("headerCRC") == (3...33).contains(bit))
        }
        var double = dataA
        double[5] ^= 3
        var wire = FlexWire()
        wire.frame(double)
        let invalid = try decode(wire.signal())
        try check(invalid.events[0].fields["singleBitIndex"] == nil && invalid.confidence < 0.2)

        var bad = FlexWire()
        let fss = bad.frame(dataA)
        bad.bits[fss.lowerBound + 5] = 0
        let bss = bad.frame(dataA)
        bad.bits[bss.lowerBound + 6 + 10 * 6] = 0
        let fes = bad.frame(nullB)
        bad.bits[fes.upperBound - 1] = 0
        bad.frame(dataA)
        let report = try decode(bad.signal())
        try check(report.events.map(\.errors) == [["fss"],["bss"],["fes"],[]], "\(report)")
        try check(report.events[1].bytes == [0x11,0x22,0x33,0x44] && report.details["crcMatched"] == "4")
        var noisy = FlexWire()
        let first = noisy.frame(dataA).lowerBound
        var raw = noisy.signal().bits
        let i = (first + 6 + 10 * 5 + 2) * 8 + 4
        raw[i] ^= 1
        raw[i + 1] ^= 1
        let recovered = try decode(LogicSignal(bits: raw, rateHz: 80e6))
        try check(recovered.details["votedChanges"] == "1" && recovered.details["splitVotes"] == "1")
        try check(recovered.errorCount == 0 && recovered.events[0].bytes == [0x11,0x22,0x33,0x44])
    }

    static func clipped() throws {
        var wire = FlexWire()
        let span = wire.frame(dataA)
        for cutoff in (span.lowerBound + 16)..<span.upperBound {
            let signal = FlexWire(bits: Array(wire.bits.prefix(cutoff))).signal()
            let out = try decode(signal, baud: 10e6)
            try check(out.total == 1 && out.errorCount == 1 && out.confidence < 0.4, "cut \(cutoff) \(out)")
            let e = out.events[0]
            try check(e.kind == "partial" && e.count + e.first == signal.count && e.errors.contains("truncated"))
            try check(e.bytes == [0x11,0x22,0x33,0x44].prefix(e.bytes.count).map { $0 })
        }
        wire.frame(nullB)
        let noStart = FlexWire(bits: Array(wire.bits.dropFirst(39)))
        let recovery = try decode(noStart.signal())
        try check(recovery.total == 1 && recovery.events.first?.fields["channel"] == "B")
    }

    static func resync() throws {
        var corrupt = dataA
        corrupt[2] ^= 0xfe
        var stream = FlexWire()
        stream.frame(corrupt)
        stream.frame(nullB, idle: 11)
        let length = try decode(stream.signal())
        try check(length.total == 2 && length.errorCount == 1 && length.events[0].errors.contains("length"))
        try check(length.events[0].bytes == [0x11,0x22,0x33,0x44] && length.events[1].bytes == [0,0])
        for idle in 11...24 {
            var cut = FlexWire()
            let first = cut.frame(maximum)
            cut.bits.removeSubrange((first.lowerBound + 6 + 80)..<cut.bits.endIndex)
            let second = cut.frame(nullA, idle: idle)
            let result = try decode(cut.signal())
            try check(result.total == 2 && result.errorCount == 1 && result.events.last?.first == second.lowerBound * 8,
                      "idle \(idle) \(result.events.map(\.errors))")
            try check(result.events[0].bytes == [0,1,2] && result.events[0].kind == "partial")
        }
    }

    static func noise(_ trials: Int) throws {
        for width in [1,2,3,4,5,8,16,20,24,32,48,64,96,128,256] {
            let line = LogicSignal(bits: (0..<10_000).map { UInt8(($0 / width) & 1) }, rateHz: 80e6)
            let result = try decode(line)
            try check(result.confidence == 0 && result.total == 0, "clock \(width) \(result)")
        }
        var state: UInt64 = 37
        func random(_ upper: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int(state >> 32) % upper
        }
        for _ in 0..<trials {
            let count = 1 + random(1024)
            let bits = (0..<count).map { _ in UInt8(random(2)) }
            let signal = FlexWire(bits: bits).signal(Double(1 + random(13)), at: [2.5e6,5e6,10e6][random(3)])
            for baud in [nil, 2.5e6] where baud == nil || signal.rateHz >= 10e6 {
                let result = try decode(signal, baud: baud, limit: 3)
                try check(result.confidence < 0.3, "random \(result)")
            }
        }
        let line = LogicSignal(bits: [0,0,0], rateHz: 32e6)
        for bad in [10e6, 1e6, 0, -1, Double.nan, .infinity] {
            do { _ = try decode(line, baud: bad); fatalError("bad baud accepted") } catch is ScopeError {}
        }
        for invalid in [LogicSignal(bits: [], rateHz: 1), LogicSignal(bits: [1], rateHz: .nan),
                        LogicSignal(bits: [1,2,1], rateHz: 80e6)] {
            do { _ = try decode(invalid); fatalError("invalid signal accepted") } catch is ScopeError {}
        }
    }

    static func stress() throws {
        var block = FlexWire()
        block.frame(empty, tss: 4)
        let samples = block.signal(4).bits
        let total = 2_000_000 / samples.count
        var bits = [UInt8]()
        bits.reserveCapacity(2_000_000)
        for _ in 0..<total { bits += samples }
        bits += repeatElement(1, count: 2_000_000 - bits.count)
        let signal = LogicSignal(bits: bits, rateHz: 40e6)
        let report = try decode(signal, offset: total - 2, limit: 4)
        try check(total > 4096 && report.total == total && report.errorCount == 0 && report.confidence > 0.99)
        try check(report.events.count == 2 && report.events.last?.first == (total - 1) * samples.count + 64)
        let score = try decode(signal, limit: 0)
        try check(score.total == total && score.details == report.details)
    }

    static func main() throws {
        try example()
        try vectors()
        try timing()
        try errors()
        try clipped()
        try resync()
        try noise(CommandLine.arguments.contains("--extended") ? 1000 : 24)
        try stress()
        print("FlexRay: three rates, CRC-11/24 A/B, bit diagnostics, jitter, clipped frames, streaming and 2M paging passed")
    }
}
