import Foundation

/// Generate independent test traces from half-cell polarities, including
/// fractional sample clocks and adjacent words with merged sync lobes.
private struct Baseband {
    var states = [UInt8]()
    mutating func gap(_ microseconds: Int) { states += repeatElement(0, count: 2 * microseconds) }
    mutating func add(_ word: Int, data: Bool = false, parityError: Bool = false) {
        states += data ? [2,2,2,1,1,1] : [1,1,1,2,2,2]
        var odd = !parityError
        for bit in (0..<16).reversed() {
            let one = word & (1 << bit) != 0
            states += one ? [1,2] : [2,1]
            if one { odd.toggle() }
        }
        states += odd ? [1,2] : [2,1]
    }
    func samples(_ period: Double = 20) -> [UInt8] {
        var levels = [UInt8]()
        for (i, v) in states.enumerated() {
            let end = Int((Double(i + 1) * period / 2).rounded())
            levels += repeatElement(v, count: end - levels.count)
        }
        return levels
    }
}

@main
private enum MIL1553Tests {
    private final class Sink: LogicEventConsumer, @unchecked Sendable {
        var events = [LogicEvent]()
        func consume(_ event: LogicEvent) { events.append(event) }
    }

    static func check(_ test: @autoclosure () throws -> Bool, _ reason: String = "", line: Int = #line) throws {
        if try !test() { throw ScopeError("MIL1553Tests.swift:\(line) failed \(reason)") }
    }

    static func rejects<T>(_ test: @autoclosure () throws -> T, line: Int = #line) throws {
        do { _ = try test() } catch { return }
        throw ScopeError("MIL1553Tests.swift:\(line) invalid input accepted")
    }

    static func read(_ levels: [UInt8], rate: Double = 20e6, baud: Double? = nil, offset: Int = 0,
                     limit: Int = 256, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        let positive = LogicSignal(bits: levels.map { $0 & 1 }, rateHz: rate)
        let negative = LogicSignal(bits: levels.map { $0 >> 1 }, rateHz: rate)
        let opts = LogicOptions(bus: .mil1553, secondary: "A1", baud: baud)
        let out = try LogicDecode.mil1553(positive, secondary: negative, options: opts,
                                         offset: offset, limit: limit, consumer: consumer)
        try check(out.events.count <= limit && out.errorCount <= out.total && (0...1).contains(out.confidence))
        for event in out.events {
            try check(event.first >= 0 && event.count > 0 && event.first + event.count <= levels.count)
        }
        return out
    }

    static var trace: Baseband {
        var v = Baseband()
        v.gap(8)
        v.add(0x1842)
        v.add(0x1234, data: true)
        v.add(0xabcd, data: true)
        v.gap(6)
        v.add(0x1800)
        v.gap(8)
        v.add(0x2c82)
        v.gap(6)
        v.add(0x2900)
        v.add(0x00ff, data: true)
        v.add(0x8001, data: true)
        v.gap(8)
        return v
    }

    static func example() throws {
        let channels = LogicDecode.mil1553Example()
        guard let p = channels["A0"], let n = channels["A1"] else { throw ScopeError("Missing demo") }
        let samples = zip(p, n).map { $0 | ($1 << 1) }
        try check(samples == trace.samples() && samples.count == 3920)
        // Explicit MSB-first wire patterns for a command and data word.
        let first = "+++----+-+-++-+--+-+-+-++--+-+-+-++--++-"
        let second = "---+++-+-+-++--+-++--+-+-++-+--++--+-+-+"
        let literal = (first + second).utf8.map { UInt8($0 == 43 ? 1 : 2) }
        try check(trace.states[16..<96].elementsEqual(literal))
        let out = try read(samples)
        try check(out.total == 8 && out.errorCount == 0 && out.confidence > 0.95, "\(out)")
        try check(out.baud == 1e6 && out.details["validWords"] == "8" && out.details["validFrames"] == "2")
        try check(out.details["messages"] == "2" && out.details["invalidSamples"] == "0")
        let e = out.events
        try check(e.map(\.kind) == ["command","data","data","status","command","status","data","data"])
        try check(e.map(\.first) == [160,560,960,1480,2040,2560,2960,3360])
        try check(e.allSatisfy { $0.count == 400 && $0.fields["parityOK"] == "true" })
        try check(e.map { $0.fields["word"] } == ["0x1842","0x1234","0xABCD","0x1800",
                                                    "0x2C82","0x2900","0x00FF","0x8001"])
        try check(e[0].fields["subaddress"] == "2" && e[0].fields["wordCount"] == "2")
        try check(e[0].fields["direction"] == "BC-to-RT" && e[2].fields["rt"] == "3")
        try check(e[1].bytes == [0x12,0x34] && e[2].fields["dataIndex"] == "1")
        try check(e[3].fields["responseUS"] == "8.0" && e[3].fields["idleUS"] == "6.0")
        try check(e[4].fields["intermessageUS"] == "10.0" && e[4].fields["tr"] == "1")
        try check(e[5].fields["serviceRequest"] == "true" && e[7].fields["direction"] == "RT-to-BC")
        try check(e[7].fields["messageIndex"] == "1" && e[7].fields["subaddress"] == "4")
        let page = try read(samples, offset: 6, limit: 1)
        try check(page.events == [e[6]] && page.total == out.total && page.details == out.details)
        let stats = try read(samples, limit: 0)
        try check(stats.events.isEmpty && stats.confidence == out.confidence && stats.details == out.details)
        let sink = Sink()
        let stream = try read(samples, offset: 3, limit: 0, consumer: sink)
        try check(sink.events == e && stream.events.isEmpty && stream.total == 8)
        try check(try read(samples, baud: 1e6).events == e)
    }

    static func formats() throws {
        var v = Baseband()
        v.add(0x2042)
        v.add(0x3c62)
        v.gap(2)
        v.add(0x3800)
        v.add(0x3333, data: true)
        v.add(0, data: true)
        v.gap(10)
        v.add(0x2010)
        let pair = try read(v.samples())
        try check(pair.total == 6 && pair.errorCount == 0 && pair.details["validFrames"] == "1", "\(pair)")
        try check(pair.events[0].first == 0 && pair.events[1].fields["direction"] == "RT-to-RT")
        try check(pair.events[2].fields["responseUS"] == "4.0" && pair.events[5].fields["responseUS"] == "12.0")
        try check(pair.events[4].fields["receiverRT"] == "4" && pair.events[4].fields["transmitterRT"] == "7")
        var broadcast = Baseband()
        broadcast.add(0xf840)
        for i in 0..<32 { broadcast.add(i.isMultiple(of: 2) ? 0xffff : 0, data: true) }
        let b = try read(broadcast.samples())
        try check(b.total == 33 && b.errorCount == 0 && b.events[0].fields["wordCount"] == "32")
        try check(b.events[0].fields["broadcast"] == "true" && b.events[32].fields["dataIndex"] == "31")
        for rate in [4.1e6, 10e6, 20e6, 75e6] {
            for speed in [999_000.0, 1_001_000.0] {
                let drift = try read(broadcast.samples(rate / speed), rate: rate)
                try check(drift.total == 33 && drift.errorCount == 0, "\(rate) / \(speed) \(drift.events.filter { !$0.errors.isEmpty }.prefix(2))")
            }
        }
        var modes = Baseband()
        modes.add(0xfc01)
        modes.gap(8)
        modes.add(0x1c10)
        modes.gap(6)
        modes.add(0x1800)
        modes.add(1, data: true)
        modes.gap(8)
        modes.add(0x1811)
        modes.add(7, data: true)
        modes.gap(6)
        modes.add(0x1800)
        let m = try read(modes.samples())
        try check(m.total == 7 && m.errorCount == 0 && m.details["validFrames"] == "3", "\(m)")
        try check(m.events[0].fields["modeCode"] == "1" && m.events[0].fields["wordCount"] == "0")
        try check(m.events[1].fields["modeCode"] == "16" && m.events[4].fields["modeCode"] == "17")
        var busy = Baseband()
        busy.add(0x2c82)
        busy.gap(6)
        busy.add(0x2808)
        let status = try read(busy.samples())
        try check(status.total == 2 && status.errorCount == 0 && status.events[1].fields["busy"] == "true")
        let fragment = try read(Array(trace.samples()[2560...]))
        try check(fragment.total == 3 && fragment.events[0].kind == "commandOrStatus")
        try check(fragment.events[1].fields["direction"] == nil && fragment.confidence < 0.7)
    }

    static func damaged() throws {
        let valid = trace.samples()
        for (range, kind, error) in [(205..<206,1,"sync"), (624..<625,3,"invalidLevel"),
                                     (622..<627,0,"zeroLevel"), (630..<640,2,"manchester"),
                                     (630..<634,2,"timing"), (940..<960,4,"parity")] {
            var damaged = valid
            for i in range { damaged[i] = kind == 4 ? 3 - damaged[i] : UInt8(kind) }
            let result = try read(damaged)
            let index = range.lowerBound < 560 ? 0 : 1
            try check(result.total == 8 && result.events[index].errors.contains(error), "\(error) \(result)")
            try check(result.events[7].fields["word"] == "0x8001" && result.events[7].errors.isEmpty)
        }
        for end in [206, 216, 280, 496, 559, 875, 3712] {
            let partial = try read(Array(valid.prefix(end)))
            try check(partial.events.last?.kind == "partial" && partial.events.last?.errors.contains("truncated") == true,
                      "\(end) \(partial)")
            let e = partial.events.last!
            try check(e.first + e.count == end)
        }
        var delayed = Baseband()
        delayed.add(0x1842)
        delayed.gap(1)
        delayed.add(0x5678, data: true)
        delayed.add(1, data: true)
        delayed.gap(11)
        delayed.add(0x1800)
        let r = try read(delayed.samples())
        try check(r.total == 4 && r.events[1].errors.contains("wordGap"), "\(r)")
        try check(r.events[3].errors == ["responseTime"] && r.events[3].fields["responseUS"] == "13.0")
        var wrong = Baseband()
        wrong.add(0x1842)
        wrong.add(0xabcd, data: true)
        wrong.gap(2)
        wrong.add(0x2000)
        let mismatch = try read(wrong.samples())
        try check(mismatch.events[0].errors == ["missingData"] && mismatch.events[2].errors == ["rtMismatch"])
        var single = Baseband()
        single.add(0x1841)
        single.add(0x1234, data: true)
        let missing = try read(single.samples())
        try check(missing.events[0].errors.contains("missingStatus"))
        var collision = Baseband()
        collision.add(0xf841)
        collision.add(0xbeef, data: true)
        collision.gap(1)
        collision.add(0xf841)
        collision.add(7, data: true)
        try check(try read(collision.samples()).events[2].errors == ["intermessageGap"])
    }

    static func timing() throws {
        for p in [4.0,4.25,5,7.5,12.31,18.75,20,35.9,99.11] {
            let r = try read(trace.samples(p), rate: p * 1e6)
            try check(r.total == 8 && r.errorCount == 0, "\(p) \(r.events.filter { !$0.errors.isEmpty })")
            try check(abs(Double(r.events[7].first) - 168 * p) <= 1.0)
        }
        let full = trace.samples()
        var zero = full
        for i in 1..<full.count where full[i] != full[i-1] && full[i] * full[i-1] == 2 { zero[i] = 0 }
        let filtered = try read(zero)
        try check(filtered.total == 8 && filtered.errorCount == 0, "\(filtered)")
        let calibrated = try read(trace.samples(20e6 / 999_000), baud: 999_000)
        try check(calibrated.errorCount == 0 && calibrated.total == 8 && calibrated.baud == 999_000)
        let inverse = try read(full.map { $0 == 0 ? 0 : 3 - $0 })
        try check(inverse.confidence < 0.4)
    }

    static func invalid() throws {
        try rejects(read([]))
        try rejects(read([4,0,1,2]))
        try rejects(read([1], offset: -1))
        try rejects(read([1], limit: 4097))
        for rate in [-1,0,3_999_999,Double.nan,.infinity] { try rejects(read([1], rate: rate)) }
        for baud in [0,998_999,1_001_001,Double.nan,.infinity] { try rejects(read([1], baud: baud)) }
        let a = LogicSignal(bits: [1,1], rateHz: 20e6)
        for b in [LogicSignal(bits: [0], rateHz: 20e6), LogicSignal(bits: [0,0], rateHz: 10e6)] {
            try rejects(LogicDecode.mil1553(a, secondary: b, options: .init(bus: .mil1553), offset: 0, limit: 1))
        }
        for level: UInt8 in 0...3 {
            let out = try read([UInt8](repeating: level, count: 4096))
            try check(out.confidence == 0 && out.total == 0)
        }
        for width in [1,10,20,30,40,50] {
            let clock = (0..<8000).map { UInt8(1 + ($0 / width) % 2) }
            try check(try read(clock).confidence < 0.4)
        }
    }

    static func large() throws {
        let n = Waveform.maxSamples
        let block = trace.samples(4)
        let copies = n / block.count
        var input = [UInt8]()
        for _ in 0..<copies { input += block }
        let page = try read(input, rate: 4e6, offset: copies * 8 - 2, limit: 1)
        try check(page.total == copies * 8 && page.errorCount == 0)
        try check(page.events.first?.first == (copies - 1) * block.count + 592)
        var seed: UInt64 = 42
        let noise = (0..<n).map { _ -> UInt8 in
            seed = seed &* 6364136223846793005 &+ 1
            return UInt8(seed >> 62)
        }
        for rate in [4e6,20e6] {
            let random = try read(noise, rate: rate, limit: 0)
            try check(random.confidence < 0.5, "\(random)")
        }
        for i in 0..<360 {
            let p = 4 + Double(i) * 0.0437
            let output = try read(trace.samples(p), rate: p * 1e6)
            try check(output.total == 8 && output.errorCount == 0, "\(p) \(output.events.filter { !$0.errors.isEmpty })")
        }
        for i in 0..<120 {
            let p = 4.02 + Double(i) * 0.07713
            let speed = i.isMultiple(of: 2) ? 1.001 : 0.999
            var record = Baseband()
            record.gap(3)
            record.add(0x1840)
            for _ in 0..<32 {
                seed = seed &* 6364136223846793005 &+ 1
                record.add(Int(seed >> 48), data: true)
            }
            record.gap(6)
            record.add(0x1800)
            record.gap(10)
            let d = try read(record.samples(p / speed), rate: p * 1e6)
            try check(d.total == 34 && d.errorCount == 0, "\(p) \(d.events.filter { !$0.errors.isEmpty }.prefix(2))")
        }
    }

    static func main() {
        do {
            try example()
            try formats()
            try damaged()
            try timing()
            try invalid()
            if CommandLine.arguments.contains("--large") { try large() }
            print("MIL1553Tests passed")
        } catch {
            fputs(error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
