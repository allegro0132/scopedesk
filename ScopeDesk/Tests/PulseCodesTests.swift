import Foundation

@main enum PulseCodesTests {
    static func main() throws {
        func decode(_ bus: LogicBus, _ bits: [UInt8], rate: Double, offset: Int = 0, limit: Int = 64) throws -> LogicOutput {
            try LogicDecode.pulse(LogicSignal(bits: bits, rateHz: rate), options: .init(bus: bus),
                                  offset: offset, limit: limit)
        }
        let nec = LogicDecode.pulseExample(.nec)["A0"]!
        let frame = try decode(.nec, nec, rate: 1e6)
        precondition(frame.total == 2 && frame.errorCount == 0 && frame.confidence > 0.96)
        precondition(frame.events[0].first == 2000 && frame.events[0].bytes == [0x10,0xef,0x42,0xbd])
        precondition(frame.events[1].kind == "repeat" && frame.events[1].fields["command"] == "0x42")
        let standard = try decode(.nec, Array(nec.dropFirst(2000)), rate: 1e6)
        precondition(standard.events[0].first == 0 && standard.errorCount == 0)
        let orphan = try decode(.nec, Array(nec.suffix(20_000)), rate: 1e6)
        precondition(orphan.total == 1 && orphan.events[0].errors.contains("noPreviousFrame"))
        let truncated = try decode(.nec, Array(nec.prefix(45_000)), rate: 1e6)
        precondition(truncated.events.first?.errors == ["truncated"])
        func extended(_ inverse: Int) throws -> LogicOutput {
            var samples = [UInt8]()
            func pulse(_ n: Int, _ space: Int) {
                samples += [UInt8](repeating: 0, count: n) + [UInt8](repeating: 1, count: space)
            }
            pulse(160, 80)
            for value in [0x34,0x12,0xa5,inverse] {
                for i in 0..<8 { pulse(10, value & (1 << i) == 0 ? 10 : 30) }
            }
            pulse(10, 150)
            // Two samples per tick, with a non-integer number of ticks per second.
            return try decode(.nec, samples.flatMap { [$0,$0] }, rate: 35_556)
        }
        let ext = try extended(0x5a), invalid = try extended(0x5b)
        precondition(ext.events[0].fields["address"] == "0x1234" && ext.errorCount == 0)
        precondition(invalid.events[0].errors == ["commandComplement"] && invalid.confidence == 0)
        let ws = LogicDecode.pulseExample(.ws2812)["A0"]!
        let result = try decode(.ws2812, ws, rate: 20e6)
        precondition(result.total == 4 && result.errorCount == 0 && result.confidence > 0.96)
        precondition(result.events.map(\.value) == ["#4CD431", "#2AC8B5", "#EF5288", "#1263EF"])
        precondition(result.events[0].bytes == [0xd4,0x4c,0x31] && result.baud == 800_000)
        precondition(result.events[0].first == 6000 && result.events[3].first + result.events[3].count <= 8400)
        let pair = try decode(.ws2812, ws + ws, rate: 20e6, offset: 4, limit: 1)
        precondition(pair.total == 8 && pair.events[0].fields["frame"] == "2" && pair.events[0].fields["pixel"] == "1")
        let short = try decode(.ws2812, Array(ws.prefix(6200)), rate: 20e6)
        precondition(short.total == 1 && short.events[0].kind == "partial")
        var bad = ws
        bad.replaceSubrange(6_000..<6_023, with: [UInt8](repeating: 1, count: 23))
        let damaged = try decode(.ws2812, bad, rate: 20e6)
        precondition(damaged.events[0].errors.contains("highWidth") && damaged.errorCount == 1)
        let scoring = try decode(.ws2812, ws, rate: 20e6, limit: 0)
        precondition(scoring.events.isEmpty && scoring.total == result.total && scoring.confidence == result.confidence)
        let low = try decode(.ws2812, [0,0,0], rate: 20e6)
        precondition(low.total == 0 && low.confidence == 0)
        do { _ = try decode(.ws2812, ws, rate: 5e6); fatalError("undersampled") } catch is ScopeError {}
        if CommandLine.arguments.contains("--large") {
            let n = 2_000_000
            let bits = (0..<n).map { UInt8($0 % 25 < ($0 / 25 % 2 == 0 ? 6 : 13) ? 1 : 0) }
            let end = try decode(.ws2812, bits, rate: 20e6, offset: 3_331, limit: 2)
            precondition(end.total == 3334 && end.events.count == 2 && end.errorCount == 1)
        }
        print("Pulse codes: NEC address, repeat, inverse command, WS2812 GRB, cadence, gaps and clipping passed")
    }
}
