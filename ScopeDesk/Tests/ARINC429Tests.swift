import Foundation

@main
enum ARINC429Tests {
    static let vectors = [0x00000001, 0x800000FF, 0x7FFFFECB, 0x80000000]

    final class Stream: LogicEventConsumer, @unchecked Sendable {
        var values = [LogicEvent]()
        func consume(_ event: LogicEvent) { values.append(event) }
    }

    struct Trace {
        var positive = [UInt8](), negative = [UInt8]()
        var rate = 2e6
        var count: Int { positive.count }

        mutating func fill(until end: Int, plus: UInt8 = 0, minus: UInt8 = 0) {
            let n = end - count
            positive.append(contentsOf: repeatElement(plus, count: n))
            negative.append(contentsOf: repeatElement(minus, count: n))
        }

        mutating func set(_ range: Range<Int>, _ p: UInt8, _ n: UInt8) {
            for i in range { positive[i] = p; negative[i] = n }
        }

        func window(_ range: Range<Int>) -> Trace {
            Trace(positive: Array(positive[range]), negative: Array(negative[range]), rate: rate)
        }

        func decode(baud: Double? = nil, offset: Int = 0, limit: Int = 256,
                    consumer: Stream? = nil) throws -> LogicOutput {
            let options = LogicOptions(bus: .arinc429, secondary: "A1", baud: baud)
            let out = try LogicDecode.arinc429(LogicSignal(bits: positive, rateHz: rate),
                                               secondary: LogicSignal(bits: negative, rateHz: rate),
                                               options: options, offset: offset, limit: limit, consumer: consumer)
            var end = 0
            precondition((0...1).contains(out.confidence) && out.events.count <= limit)
            for event in out.events {
                precondition(event.first >= end && event.count > 0 && event.first + event.count <= count)
                end = event.first + event.count
            }
            return out
        }
    }

    /// Independent canonical word vectors. Round each absolute edge, never
    /// the period, to exercise captures where samples per bit is fractional.
    static func sampled(_ words: [Int], rate: Double = 2e6, baud: Double = 100_000,
                        gap: Int = 4, active: Double = 0.5) -> Trace {
        var t = Trace(rate: rate)
        let period = rate / baud
        var tick = 4
        func sample(_ position: Double) -> Int { Int((position * period).rounded()) }
        for word in words {
            for bit in Array((0...7).reversed()) + Array(8...31) {
                t.fill(until: sample(Double(tick)))
                let value = UInt8((word >> bit) & 1)
                t.fill(until: sample(Double(tick) + active), plus: value, minus: 1 - value)
                tick += 1
            }
            tick += gap
        }
        t.fill(until: sample(Double(tick)))
        return t
    }

    static func example() throws {
        let fixture = LogicDecode.arinc429Example()
        let t = Trace(positive: fixture["A0"]!, negative: fixture["A1"]!)
        let out = try t.decode()
        precondition(t.count == 2960 && out.total == 4 && out.errorCount == 0 && out.confidence > 0.95)
        precondition(out.baud == 100_000 && out.details["speed"] == "high" && out.details["ambiguity"] == "polarity")
        precondition(out.events.map(\.first) == [80, 800, 1520, 2240])
        precondition(out.events.allSatisfy { $0.kind == "word" && $0.count == 640 && $0.fields["parityOK"] == "true" })
        precondition(out.events.compactMap { $0.fields["label"] } == ["012", "203", "275", "005"])
        let a = out.events[0]
        precondition(a.fields["word"] == "0xE48D150A" && a.bytes == [0x0A, 0x15, 0x8D, 0xE4])
        precondition(a.fields["sdi"] == "1" && a.fields["data"] == "0x12345" && a.fields["ssm"] == "3")
        precondition(a.fields["bcdDigits"] == "12345" && a.fields["ssmBNR"] == "normalOperation")
        precondition(a.fields["ssmBCD"] == "minus" && a.fields["unit"] == nil)
        precondition(out.events[1].fields["gapBeforeBits"] == "4.0")
        precondition(out.events[2].fields["signed19"] == "-262144" && out.events[3].fields["bcdDigits"] == nil)
        for offset in 0...5 {
            let page = try t.decode(offset: offset, limit: 2)
            precondition(page.events == Array(out.events.dropFirst(offset).prefix(2)))
            precondition(page.details == out.details && page.total == out.total && page.confidence == out.confidence)
        }
        let summary = try t.decode(limit: 0)
        precondition(summary.events.isEmpty && summary.total == out.total && summary.details == out.details)
        let stream = Stream()
        let exported = try t.decode(offset: 2, limit: 0, consumer: stream)
        precondition(exported.events.isEmpty && stream.values == out.events && exported.details == out.details)
        let reversed = try Trace(positive: t.negative, negative: t.positive).decode()
        precondition(reversed.errorCount == 0 && reversed.confidence == out.confidence)
        precondition(reversed.events[0].fields["label"] == "365")
        precondition(reversed.events[0].bytes == a.bytes.map { $0 ^ 255 })
    }

    static func speeds() throws {
        let rates = [(2e6, 100_000.0), (1e6, 99_000.0), (2.5e6, 101_000.0), (623_500.0, 100_000.0),
                     (2e6, 12_500.0), (567_890.0, 13_777.0), (1e6, 12_000.0), (2e6, 14_500.0)]
        for (rate, baud) in rates {
            let t = sampled(vectors, rate: rate, baud: baud)
            let auto = try t.decode(), manual = try t.decode(baud: baud)
            for result in [auto, manual] {
                precondition(result.total == vectors.count && result.errorCount == 0 && result.confidence > 0.95,
                             "\(rate) / \(baud) \(result)")
                precondition(abs(result.baud! / baud - 1) < 0.003)
                precondition(result.events.compactMap { $0.fields["label"] } == ["001", "377", "313", "000"])
                precondition(result.events[2].fields["signed19"] == "-1" && result.events[2].fields["sdi"] == "2")
                precondition(result.events[0].fields["wireBits"] == "00000001000000000000000000000000")
                precondition(result.events[3].fields["wireBits"] == "00000000000000000000000000000001")
            }
            precondition(auto.details["baudSource"] == "edges" && manual.details["baudSource"] == "specified")
        }
        let wrong = try sampled(vectors).decode(baud: 12_500)
        precondition(wrong.confidence < 0.2 && wrong.errorCount > 0)
        var shifted = sampled(vectors)
        for word in 0..<4 {
            for bit in 1..<31 {
                let first = word * 720 + 80 + 20 * bit
                if bit % 2 == 0 {
                    shifted.set(first..<(first + 1), 0, 0)
                } else {
                    shifted.set((first - 1)..<first, shifted.positive[first], shifted.negative[first])
                }
            }
        }
        let jitter = try shifted.decode()
        precondition(jitter.errorCount == 0 && jitter.total == 4 && jitter.baud == 100_000)
        precondition(jitter.events[0].fields["meanDuty"] == "0.5")
    }

    static func faults() throws {
        var invalid = sampled(vectors)
        invalid.set(180..<190, 1, 1)
        let both = try invalid.decode()
        precondition(both.firstErrorOffset == 0 && both.events[0].errors.contains("bothActive"))
        precondition(both.events[0].fields["wireBits"]?.contains("?") == true && both.events[0].bytes.isEmpty)
        precondition(both.events[1].fields["label"] == "377" && both.events[1].errors.isEmpty)
        var missing = sampled(vectors)
        missing.set(180..<190, 0, 0)
        let lost = try missing.decode()
        precondition(lost.events[0].errors.contains("missingPulse") && lost.events[0].errors.contains("wordLength"))
        precondition(lost.events[0].fields["bits"] == "31" && lost.events[0].fields["label"] == nil)
        var noReturn = sampled(vectors)
        noReturn.set(210..<220, 0, 1)
        let joined = try noReturn.decode()
        precondition(joined.events[0].errors.contains("missingReturn") && joined.errorCount == 1)
        var narrow = sampled(vectors)
        narrow.set(182..<190, 0, 0)
        let badWidth = try narrow.decode()
        precondition(badWidth.events[0].errors.contains("pulseWidth"))
        let bad = try sampled([0x00000001, 0x80000001, 0x80000000]).decode()
        precondition(bad.errorCount == 1 && bad.firstErrorOffset == 1 && bad.details["parityErrors"] == "1")
        precondition(bad.events[1].fields["parityOK"] == "false" && bad.events[1].errors == ["parity"])
        precondition(bad.events[1].fields["signed19"] == nil)
        for gap in 0...3 {
            let t = sampled(vectors, gap: gap)
            let out = try t.decode()
            precondition(out.events[1].errors.contains("shortGap") && out.details["shortGaps"] == "3")
            precondition(out.confidence < 0.35 && out.firstErrorOffset == 1)
            let page = try t.decode(offset: 2, limit: 1)
            precondition(page.firstErrorOffset == 1 && page.events[0] == out.events[2])
        }
    }

    static func selections() throws {
        let t = sampled(vectors)
        let cutStart = try t.window(120..<t.count).decode()
        precondition(cutStart.events[0].errors.contains("partialStart") && cutStart.events[1].fields["label"] == "377")
        let short = try t.window(0..<500).decode()
        precondition(short.events[0].kind == "partial" && short.events[0].errors.contains("truncated"))
        let midPulse = try t.window(0..<705).decode()
        precondition(midPulse.events[0].errors.contains("missingReturn") && midPulse.events[0].errors.contains("truncated"))
        let midNull = try t.window(0..<713).decode()
        precondition(midNull.events[0].errors.contains("truncated"))
        let exact = try t.window(80..<720).decode()
        precondition(exact.errorCount == 0 && exact.total == 1 && exact.events[0].count == 640)
        precondition(exact.events[0].fields["startObserved"] == "false" && exact.confidence < 0.7)
        for i in stride(from: 1, through: t.count, by: 13) {
            _ = try t.window(max(0, i - 990)..<i).decode(baud: 100_000)
        }
    }

    static func rejection() throws {
        let t = sampled(vectors)
        let flat = Array(repeating: UInt8(0), count: t.count)
        let square = (0..<t.count).map { UInt8(($0 / 10) & 1) }
        let n = 2_000_000
        let dense = (0..<n).map { UInt8($0 & 1) }
        for trace in [Trace(positive: flat, negative: flat), Trace(positive: square, negative: flat),
                      Trace(positive: square, negative: square), Trace(positive: square, negative: square.map { 1 - $0 }),
                      Trace(positive: dense, negative: dense.map { 1 - $0 }), sampled(vectors, baud: 50_000),
                      sampled(vectors, baud: 10_000), sampled(vectors, active: 0.85), sampled(Array(repeating: 0, count: 8))] {
            let out = try trace.decode(limit: 0)
            precondition(out.confidence == 0 && out.details["validWords"] == "0")
        }
        for value in [0.0, .nan, .infinity, 1e6, 98_999, 101_001, 11_999, 14_501] {
            do { _ = try t.decode(baud: value); preconditionFailure("invalid baud") }
            catch is ScopeError {}
        }
        for (trace, offset, limit) in [(t, -1, 0), (t, 0, 4097), (t, 0, -1), (Trace(), 0, 1),
                                       (Trace(positive: [1], negative: [0, 1]), 0, 1),
                                       (Trace(positive: [1], negative: [0], rate: 500_000), 0, 1)] {
            do { _ = try trace.decode(baud: 100_000, offset: offset, limit: limit); preconditionFailure("invalid trace") }
            catch is ScopeError {}
        }
    }

    static func longRecord() throws {
        let group = sampled(vectors, rate: 600_000), n = 2_000_000
        let repeats = n / group.count
        var long = Trace(rate: group.rate)
        long.positive.reserveCapacity(n)
        long.negative.reserveCapacity(n)
        for _ in 0..<repeats {
            long.positive += group.positive
            long.negative += group.negative
        }
        long.fill(until: n)
        let page = try long.decode(offset: 4096, limit: 4096), score = try long.decode(limit: 0)
        precondition(page.total == 4 * repeats && page.errorCount == 0 && page.events.count == 4096)
        precondition(page.events[0].first == 1024 * group.count + 24)
        precondition(score.details == page.details && score.total == page.total && score.events.isEmpty)
    }

    static func main() throws {
        try example()
        try speeds()
        try faults()
        try selections()
        try rejection()
        try longRecord()
        print("ARINC 429 BPRZ, bit order, pulse timing, polarity, parity and 2M-sample paging passed")
    }
}
