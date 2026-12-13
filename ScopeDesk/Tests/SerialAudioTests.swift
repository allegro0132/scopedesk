import Foundation

// Build FS/WS and the payload separately. The first FS edge is visible,
// followed by an explicit dummy bit (or bits), unlike the built-in examples.
private struct AudioTrace {
    var sd = [UInt8]()
    var bclk = [UInt8]()
    var ws = [UInt8]()
    var hz: Double

    init(_ channels: [String: [UInt8]], hz: Double) {
        self.hz = hz
        sd = channels["A0"]!
        bclk = channels["A1"]!
        ws = channels["B0"]!
    }

    init(_ words: [Int], bits: Int, widths: [Int], delay: Int, tdm: Bool = false, right: Bool = false,
         low: Bool = false, falling: Bool = false, fill: UInt8 = 0, jitter: Bool = false, pulse: Int = 1) {
        var payload = [UInt8](repeating: 0, count: delay)
        var sync = [UInt8]()
        for (index, word) in words.enumerated() {
            let slot = index % widths.count, width = widths[slot]
            let mask = (1 << bits) - 1
            let binary = String(word & mask, radix: 2)
            let padding = [UInt8](repeating: fill, count: width - bits)
            if right { payload += padding }
            payload += [UInt8](repeating: 0, count: bits - binary.count)
            payload += binary.map { $0 == "0" ? 0 : 1 }
            if !right { payload += padding }
            for bit in 0..<width {
                let active = slot == 0 && (!tdm || bit < pulse)
                sync.append(active != low ? 1 : 0)
            }
        }
        sync += sync.prefix(delay)
        let quiet: UInt8 = falling ? 1 : 0
        sd = [0]
        bclk = [quiet]
        ws = [low ? 1 : 0]
        for cycle in payload.indices {
            let length = jitter && cycle % 2 == 1 ? 5 : 4
            sd += repeatElement(payload[cycle], count: length)
            ws += repeatElement(sync[cycle], count: length)
            bclk += [quiet, quiet, 1 - quiet, 1 - quiet]
            if length == 5 { bclk.append(1 - quiet) }
        }
        hz = 48_000 * (jitter ? 4.5 : 4) * Double(widths.reduce(0, +))
    }

    mutating func remove(_ range: Range<Int>) {
        sd.removeSubrange(range)
        bclk.removeSubrange(range)
        ws.removeSubrange(range)
    }

    func decode(_ config: LogicOptions, _ offset: Int = 0, _ limit: Int = 4096,
                consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        try LogicDecode.serialAudio(LogicSignal(bits: sd, rateHz: hz), clock: LogicSignal(bits: bclk, rateHz: hz),
                                    select: LogicSignal(bits: ws, rateHz: hz), options: config,
                                    offset: offset, limit: limit, consumer: consumer)
    }
}

private final class AudioCollector: LogicEventConsumer, @unchecked Sendable {
    var events = [LogicEvent]()
    func consume(_ event: LogicEvent) { events.append(event) }
}

@main
enum SerialAudioTests {
    static func main() throws {
        try examples()
        try formats()
        try tdm()
        try faults()
        try bounds()
        print("SerialAudioTests passed")
    }

    static func samples(_ result: LogicOutput) -> [Int] {
        result.events.compactMap { $0.fields["sample"].flatMap(Int.init) }
    }

    static func examples() throws {
        for bus in [LogicBus.i2s, .lj, .rj, .tdm] {
            let multi = bus == .tdm
            let n = multi ? 4 : 2, width = multi ? 16 : 24
            let config = LogicOptions(bus: bus, wordBits: 16, slots: n)
            let channels = LogicDecode.serialAudioExample(bus)
            let trace = AudioTrace(channels, hz: multi ? 12_288_000 : 9_216_000)
            let result = try trace.decode(config)
            precondition(trace.sd.count == (multi ? 262_144 : 196_608))
            precondition(result.total == 1024 * n && result.errorCount == 0)
            precondition(result.details["frames"] == "1024" && result.confidence > 0.9)
            precondition(result.details["sampleRateHz"].flatMap(Double.init) == 48_000)
            precondition(result.baud == (multi ? 3_072_000 : 2_304_000))
            precondition(result.details["wordBits"] == "16" && result.details["slotBits"] == String(width))
            precondition(result.details["slots"] == String(n))
            precondition(result.events.first?.fields["startObserved"] == "false")
            for (index, event) in result.events.enumerated() {
                let slot = index % n, frame = index / n
                let hz = Double(750 * (slot + 1))
                let angle = 2 * Double.pi * hz * Double(frame) / 48_000
                let value = Int((sin(angle) * Double(24_000 - slot * 4_000)).rounded())
                precondition(event.kind == "sample" && event.fields["sample"] == String(value))
                precondition(event.fields["slot"] == String(slot) && event.fields["frame"] == String(frame))
                precondition(event.fields["channel"] == (multi ? "slot\(slot)" : (slot == 0 ? "left" : "right")))
                precondition(event.bytes == [(value >> 8) & 255, value & 255])
                precondition(event.first == (width * index + (bus == .rj ? 8 : 0)) * 4 + 2)
                precondition(event.count == 61)
            }
            let page = try trace.decode(config, 1999, 9)
            precondition(page.events == Array(result.events[1999..<2008]))
            let score = try trace.decode(config, 0, 0)
            precondition(score.confidence == result.confidence && score.details == result.details)
            precondition(score.events.isEmpty && score.total == result.total && score.errorCount == 0)
            let sink = AudioCollector()
            let stream = try trace.decode(config, 100, 0, consumer: sink)
            precondition(stream.events.isEmpty && sink.events == result.events)
            if bus == .lj || bus == .rj {
                let wrong = try trace.decode(LogicOptions(bus: bus == .lj ? .rj : .lj, wordBits: 16))
                precondition(wrong.confidence < 0.7 && wrong.errorCount == 0)
                let full = try trace.decode(LogicOptions(bus: bus, wordBits: 0))
                precondition(full.details["wordBits"] == "24" && full.details["ambiguity"] == "lj,rj")
                precondition(full.confidence < 0.7)
            }
        }
    }

    static func formats() throws {
        for bits in [8, 16, 20, 24, 32] {
            let top = 1 << (bits - 1)
            let words = [-top, top - 1, 1, -1, -2, 0, 4, -4]
            for bus in [LogicBus.i2s, .lj, .rj] {
                let width = 32
                let trace = AudioTrace(words, bits: bits, widths: [width, width], delay: bus == .i2s ? 1 : 0,
                                       right: bus == .rj, low: bus != .i2s, falling: true, fill: 1, jitter: true)
                let config = LogicOptions(bus: bus, wordBits: bits, fallingClock: true, frameActiveLow: bus != .i2s)
                let result = try trace.decode(config)
                precondition(result.errorCount == 0 && samples(result) == words)
                precondition(result.details["sampleEdge"] == "falling" && result.details["frames"] == "4")
                precondition(result.baud == 3_072_000 && result.details["sampleRateHz"].flatMap(Double.init) == 48_000)
                precondition(result.events[0].fields["discardedNonzero"] == (width > bits ? "true" : nil))
                precondition(result.events[0].bytes.count == (bits + 7) / 8)
                if bits == 20 { precondition(result.events[0].bytes == [8, 0, 0]) }
                if bits == 32 { precondition(result.events[0].bytes == [128, 0, 0, 0]) }
            }
        }
        // The original short I²S example begins exactly on the first MSB.
        let legacy = [0, 32767, 23170, 23170, 32767, 0, 23170, -23170,
                      0, -32768, -23170, -23170, -32768, 0, -23170, 23170]
        var old = AudioTrace(legacy, bits: 16, widths: [16, 16], delay: 1, low: true)
        old.remove(0..<5)
        let compatible = try old.decode(LogicOptions(bus: .i2s, wordBits: 0))
        precondition(compatible.total == 16 && compatible.errorCount == 0 && samples(compatible) == legacy)
        let asym = AudioTrace(legacy, bits: 16, widths: [24, 32], delay: 1, low: true)
        let split = try asym.decode(LogicOptions(bus: .i2s, wordBits: 16))
        precondition(split.details["leftSlotBits"] == "24" && split.details["rightSlotBits"] == "32")
        precondition(samples(split) == legacy && split.errorCount == 0)
        let unknown = try asym.decode(LogicOptions(bus: .i2s, wordBits: 0))
        precondition(unknown.total == 0 && unknown.details["reason"] == "specifyWordAndSlotBits")
    }

    static func tdm() throws {
        for channels in [2, 4, 8, 32] {
            for delay in [0, 1, 7, 31] {
                let words = (0..<(channels * 5)).map { $0 - 80 }
                let trace = AudioTrace(words, bits: 16, widths: Array(repeating: 16, count: channels),
                                       delay: delay, tdm: true, low: true, falling: true, jitter: true, pulse: 3)
                var config = LogicOptions(bus: .tdm, wordBits: 0, slotBits: 16, bitDelay: delay,
                                          fallingClock: true, frameActiveLow: true)
                let result = try trace.decode(config)
                precondition(result.errorCount == 0 && samples(result) == words && result.details["frames"] == "5")
                precondition(result.details["syncPulseBits"] == "3" && result.details["slots"] == String(channels))
                precondition(result.events[channels].fields["frame"] == "1" && result.baud == Double(48_000 * channels * 16))
                config.slots = channels
                config.slotBits = nil
                let inferred = try trace.decode(config)
                precondition(inferred.events == result.events && inferred.confidence > 0.9)
            }
        }
        let trace = AudioTrace(Array(0..<16), bits: 16, widths: [16, 16, 16, 16], delay: 1, tdm: true)
        let ambiguous = try trace.decode(LogicOptions(bus: .tdm, wordBits: 0))
        precondition(ambiguous.details["reason"] == "ambiguousTDMSlots")
        precondition(ambiguous.details["possibleLayouts"] == "2x32,4x16,8x8" && ambiguous.events.isEmpty)
        let bad = try trace.decode(LogicOptions(bus: .tdm, wordBits: 16, slots: 3))
        precondition(bad.details["reason"] == "incompatibleFrame" && bad.total == 0)
    }

    static func faults() throws {
        let words = Array(1...16)
        let stereo = LogicOptions(bus: .rj, wordBits: 16)
        var trace = AudioTrace(words, bits: 16, widths: [24, 24], delay: 0, right: true)
        trace.remove((trace.sd.count - 17 * 4)..<trace.sd.count)
        let partial = try trace.decode(stereo)
        let last = partial.events.last!
        precondition(last.kind == "partial" && last.errors == ["truncated"] && last.fields["bits"] == "0")
        precondition(last.fields["sample"] == nil && last.count > 0)
        trace = AudioTrace(words, bits: 16, widths: [24, 24], delay: 0, right: true)
        trace.remove(0..<(1 + 4 * 10))
        let clipped = try trace.decode(stereo)
        precondition(clipped.details["skippedPrefixBits"] == "14" && samples(clipped) == Array(words.dropFirst()))
        trace = AudioTrace(words, bits: 16, widths: [16, 16], delay: 0)
        trace.ws[5] ^= 1
        trace.sd[16 * 4 + 3] ^= 1
        trace.bclk[32 * 4 + 3] = 0
        trace.bclk[32 * 4 + 4] = 0
        let result = try trace.decode(stereo)
        precondition(result.firstErrorOffset == 0 && result.errorCount == 3)
        precondition(result.events[0].errors.contains("wsGlitch"))
        precondition(result.events[1].errors.contains("dataChangedOnSample"))
        precondition(result.events[2].errors.contains("slotWidth"))
        precondition(result.events[2].errors.contains("clockTiming"))
        precondition(samples(result).suffix(12) == words.suffix(12))
        trace.ws = [UInt8](repeating: 1, count: trace.sd.count)
        let noSync = try trace.decode(stereo)
        precondition(noSync.total == 0 && noSync.details["reason"] == "noSync" && noSync.confidence == 0)
        trace.bclk = trace.ws
        let noClock = try trace.decode(stereo)
        precondition(noClock.total == 0 && noClock.details["reason"] == "noClock")
        let tdm = LogicOptions(bus: .tdm, wordBits: 16, slotBits: 16, slots: 4)
        var multi = AudioTrace(words, bits: 16, widths: [16, 16, 16, 16], delay: 1, tdm: true)
        multi.remove((1 + 24 * 4)..<(1 + 25 * 4))
        multi.remove((multi.sd.count - 22 * 4)..<multi.sd.count)
        let faulty = try multi.decode(tdm)
        precondition(faulty.events.count == 15 && faulty.events[3].errors.contains("frameWidth"))
        precondition(faulty.events[4].fields["slot"] == "0" && faulty.events[4].fields["sample"] == "5")
        precondition(faulty.events[14].errors.contains("truncatedFrame"))
        precondition(faulty.events[14].errors.contains("truncated") && faulty.events[14].fields["bits"] == "10")
        precondition(faulty.details["frames"] == "2")
    }

    static func bounds() throws {
        let trace = AudioTrace([0, 1, 2, 3], bits: 16, widths: [16, 16], delay: 0)
        for config in [LogicOptions(bus: .uart), LogicOptions(bus: .rj, wordBits: 1),
                       LogicOptions(bus: .i2s, wordBits: 32, slotBits: 16), LogicOptions(bus: .i2s, slots: 3),
                       LogicOptions(bus: .lj, bitDelay: 0), LogicOptions(bus: .tdm, slots: 33),
                       LogicOptions(bus: .tdm, bitDelay: 32), LogicOptions(bus: .tdm, slotBits: 65),
                       LogicOptions(bus: .tdm, slotBits: 8, slots: 2, bitDelay: 16)] {
            do { _ = try trace.decode(config); preconditionFailure("accepted invalid options") }
            catch is ScopeError { }
        }
        let fixture = LogicDecode.serialAudioExample(.tdm)
        var large = [String: [UInt8]]()
        for (name, bits) in fixture {
            large[name] = (0..<Waveform.maxSamples).map { bits[$0 % bits.count] }
        }
        let cap = AudioTrace(large, hz: 12_288_000)
        let config = LogicOptions(bus: .tdm, wordBits: 16, slots: 4)
        let page = try cap.decode(config, 31_245, 6)
        precondition(page.total == 31_250 && page.events.count == 5)
        precondition(page.events[0].fields["frame"] == "7811" && page.events[0].fields["slot"] == "1")
        precondition(page.errorCount == 1 && page.events[4].errors == ["truncatedFrame"])
        let tail = page.events[4]
        precondition(tail.first + tail.count <= Waveform.maxSamples)
    }
}
