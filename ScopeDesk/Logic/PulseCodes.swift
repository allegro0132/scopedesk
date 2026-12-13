import Foundation

extension LogicDecode {
    static func pulse(_ data: LogicSignal, options: LogicOptions, offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard (1...Waveform.maxSamples).contains(data.count), data.rateHz.isFinite, data.rateHz > 0,
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid pulse protocol input or event range."))
        }
        var out = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        switch options.bus {
        case .nec:
            guard data.rateHz >= 20_000 else { throw ScopeError(L("Use at least 20 kS/s for demodulated NEC signals.")) }
            NECReceiver(data: data).decode(&out)
        case .ws2812:
            guard data.rateHz >= 8_000_000 else { throw ScopeError(L("WS2812 requires at least 8 MS/s. For best results, use 20 MS/s or more.")) }
            var reader = WS2812Reader(data: data)
            reader.decode(&out)
        default: throw ScopeError(L("Select NEC or WS2812."))
        }
        return out
    }

    static func pulseExample(_ bus: LogicBus) -> [String: [UInt8]] {
        var bits = [UInt8]()
        func append(_ value: UInt8, _ n: Int) { bits.append(contentsOf: repeatElement(value, count: n)) }
        switch bus {
        case .nec: // 1 MS/s. Demodulated receiver output, idle high.
            append(1, 2_000)
            append(0, 9_000)
            append(1, 4_500)
            for byte in [0x10, 0xef, 0x42, 0xbd] {
                for bit in 0..<8 {
                    append(0, 562)
                    append(1, (byte >> bit) & 1 == 1 ? 1_688 : 563)
                }
            }
            append(0, 562)
            append(1, 112_000 - bits.count)
            append(0, 9_000)
            append(1, 2_250)
            append(0, 563)
            append(1, 2_000)
        case .ws2812: // 20 MS/s. 25 samples per bit.
            append(0, 6_000)
            for pixel in [0xd44c31, 0xc82ab5, 0x52ef88, 0x6312ef] {
                for i in (0..<24).reversed() {
                    let high = (pixel >> i) & 1 == 1 ? 13 : 6
                    append(1, high)
                    append(0, 25 - high)
                }
            }
            append(0, 6_000)
        default: return [:]
        }
        return ["A0": bits]
    }
}

/// Input is the demodulated envelope. The falling edge starts a low mark.
/// Boundaries 0 and n are capture limits and do not imply a real edge.
private struct NECReceiver {
    let data: LogicSignal

    func decode(_ output: inout LogicOutput) {
        let tick = data.rateHz * 0.0005625
        let edges = data.edges
        func point(_ k: Int) -> Int { k < 0 ? 0 : k < edges.count ? edges[k] : data.count }
        func matches(_ k: Int, _ units: Double) -> Bool {
            guard k + 1 < edges.count else { return false }
            let samples = Double(point(k + 1) - point(k))
            return abs(samples - units * tick) <= units * tick * 0.24 + 1
        }
        var k = data[0] ? 0 : -1
        var valid = 0, repeats = 0, extended = 0
        var previous: (first: Int, address: String, command: String)?
        while k < edges.count {
            guard matches(k, 16) else { k += 2; continue }
            let start = point(k)
            if matches(k + 1, 4) {
                var item = LogicEvent(first: start, count: point(k + 3) - start, kind: "repeat", value: "Repeat")
                if !matches(k + 2, 1) { item.errors.append(k + 3 >= edges.count ? "truncated" : "stopMark") }
                if let last = previous, (0.075...0.15).contains(Double(start - last.first) / data.rateHz),
                   item.errors.isEmpty {
                    item.fields = ["address": last.address, "command": last.command]
                    item.value += " " + last.command
                    previous = (start, last.address, last.command)
                    repeats += 1
                } else { item.errors.append("noPreviousFrame"); previous = nil }
                output.append(item)
                k += 4
                continue
            }
            previous = nil
            guard matches(k + 1, 8) else {
                if k + 2 >= edges.count {
                    output.append(.init(first: start, count: data.count - start, kind: "truncated",
                                        value: "Leader", errors: ["truncated"]))
                }
                k += 2
                continue
            }
            k += 2
            var bytes = [Int](), errors = [String]()
            var byte = 0, bits = 0
            while bits < 32 {
                guard matches(k, 1), matches(k + 1, 1) || matches(k + 1, 3) else {
                    errors.append(k + 2 >= edges.count ? "truncated" : "pulseTiming")
                    break
                }
                if matches(k + 1, 3) { byte |= 1 << (bits % 8) }
                bits += 1
                if bits % 8 == 0 { bytes.append(byte); byte = 0 }
                k += 2
            }
            let stopped = bits == 32 && matches(k, 1)
            if bits == 32 && !stopped { errors.append(k + 1 >= edges.count ? "truncated" : "stopMark") }
            let end = stopped ? point(k + 1) : point(k + 2 >= edges.count ? edges.count : k)
            var item = LogicEvent(first: start, count: end - start, kind: "frame", value: "NEC · \(bits) bits",
                                  fields: ["bits": String(bits)], bytes: bytes, errors: errors)
            if bytes.count == 4 {
                let wide = bytes[0] ^ bytes[1] != 0xff
                let address = wide ? String(format: "0x%04X", bytes[0] | (bytes[1] << 8)) : String(format: "0x%02X", bytes[0])
                let command = String(format: "0x%02X", bytes[2])
                item.fields = ["address": address, "command": command, "format": wide ? "extended" : "standard"]
                item.value = address + " · " + command
                if bytes[2] ^ bytes[3] != 0xff { item.errors.append("commandComplement") }
                if item.errors.isEmpty {
                    valid += 1
                    if wide { extended += 1 }
                    previous = (start, address, command)
                }
            }
            output.append(item)
            if stopped { k += 2 }
        }
        output.details = ["validFrames": String(valid), "repeats": String(repeats), "extended": String(extended),
                          "input": "demodulatedActiveLow"]
        if valid > 0 { output.confidence = 0.99 * Double(valid + repeats) / Double(output.total) }
    }
}

/// The duration of the final low includes the latch gap. A pixel ends at its
/// last falling edge in that case, so its label never covers the idle period.
private struct WS2812Reader {
    let data: LogicSignal
    private var transaction = 0
    private var ordinal = 0
    private var good = 0, complete = 0, resets = 0, shortResets = 0
    private var seenZero = false, seenOne = false
    private var durations = 0, samples = 0
    private var word = 0, bit = 0, start = 0, errors = [String]()
    private var aligned = false

    init(data: LogicSignal) { self.data = data }

    private mutating func flush(_ end: Int, into output: inout LogicOutput) {
        guard bit > 0 else { return }
        ordinal += 1
        var entry = LogicEvent(first: start, count: end - start, kind: bit == 24 ? "pixel" : "partial",
                               value: "", errors: errors)
        if bit == 24 {
            complete += 1
            if errors.isEmpty { good += 1 }
        } else { entry.errors.append("truncated") }
        if output.wantsEvent {
            entry.fields = ["frame": String(transaction), "pixel": String(ordinal), "bits": String(bit),
                            "aligned": String(aligned)]
            if bit == 24 {
                let g = word >> 16, r = (word >> 8) & 255, b = word & 255
                entry.bytes = [g, r, b]
                entry.value = String(format: "#%02X%02X%02X", r, g, b)
                entry.fields["rgb"] = entry.value
            } else { entry.value = "\(bit) / 24 bits" }
        }
        output.append(entry)
        word = 0; bit = 0; errors = []
    }

    mutating func decode(_ output: inout LogicOutput) {
        let ns = 1e9 / data.rateHz
        let edges = data.edges
        var k = data[0] ? -1 : 0
        var newFrame = true
        while k < edges.count {
            let rise = k < 0 ? 0 : edges[k]
            let fall = k + 1 < edges.count ? edges[k + 1] : data.count
            let next = k + 2 < edges.count ? edges[k + 2] : data.count
            if newFrame {
                ordinal = 0
                transaction += 1
                aligned = Double(rise - (k <= 0 ? 0 : edges[k - 1])) * ns >= 50_000
                newFrame = false
            }
            if bit == 0 { start = rise }
            let high = Double(fall - rise) * ns, low = Double(next - fall) * ns
            let reset = low >= 50_000
            let observed = next < data.count && !reset
            let one = high >= 560
            let markOK = one ? (580 - ns * 0.5...1_000 + ns).contains(high) : (220 - ns...550).contains(high)
            let cadenceOK = !observed || (950 - ns...1_600 + ns).contains(high + low)
            if !markOK && !errors.contains("highWidth") { errors.append("highWidth") }
            if !cadenceOK && !errors.contains("bitPeriod") { errors.append("bitPeriod") }
            if fall == data.count { errors.append("truncatedHigh") }
            if observed, cadenceOK { durations += 1; samples += next - rise }
            if one { seenOne = true } else { seenZero = true }
            word = (word << 1) | (one ? 1 : 0)
            bit += 1
            if bit == 24 || reset || next == data.count { flush(observed ? next : fall, into: &output) }
            if reset {
                resets += 1
                if low <= 280_000 { shortResets += 1 }
                newFrame = true
            }
            k += 2
        }
        output.details = ["pixels": String(complete), "frames": String(transaction), "wireOrder": "GRB",
                          "resets": String(resets), "shortResets": String(shortResets)]
        if samples > 0 { output.baud = Double(durations) * data.rateHz / Double(samples) }
        if good > 0 {
            let evidence = (seenZero && seenOne ? 0.66 : 0.24) + (resets > 0 ? 0.19 : 0) + (good >= 2 ? 0.14 : 0)
            output.confidence = evidence * Double(good) / Double(output.total)
        }
    }
}
