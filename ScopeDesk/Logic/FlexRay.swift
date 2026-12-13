import Foundation

extension LogicDecode {
    /// Passive single-channel FlexRay RXD. The input layer has already
    /// applied any requested inversion. One event covers TSS through FES.
    static func flexray(_ data: LogicSignal, options: LogicOptions, offset: Int, limit: Int,
                        consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .flexray, (1...Waveform.maxSamples).contains(data.count),
              data.rateHz.isFinite, data.rateHz > 0, data.bits.allSatisfy({ $0 <= 1 }),
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid FlexRay input, sample rate, or page settings."))
        }
        let rates = [10e6, 5e6, 2.5e6].filter { (4...Double(Waveform.maxSamples)).contains(data.rateHz / $0) }
        var result = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        result.details["protocol"] = "FlexRay"
        let rate: Double
        if let requested = options.baud {
            guard rates.contains(requested) else {
                throw ScopeError(L("Select a FlexRay rate of 2.5, 5, or 10 Mbit/s with at least 4 samples per bit."))
            }
            rate = requested
            result.details["baudSource"] = "specified"
        } else {
            var best = FlexStatistics(), candidate: Double?
            for baud in rates where !data.edges.isEmpty {
                var probe = LogicOutput(limit: 0)
                let stats = FlexReader(data: data, period: data.rateHz / baud).scan(into: &probe)
                if stats.stronger(than: best) { best = stats; candidate = baud }
            }
            guard let candidate else {
                result.details["reason"] = data.edges.isEmpty ? "noTransitions" :
                    rates.isEmpty ? "sampleRate" : "baudUnknown"
                return result
            }
            rate = candidate
            result.details["baudSource"] = best.crcMatched > 0 ? "crc" : best.headers > 0 ? "headerCRC" : "framing"
        }
        result.baud = rate
        let period = data.rateHz / rate
        let stats = FlexReader(data: data, period: period).scan(into: &result)
        stats.describe(&result)
        result.details["samplesPerBit"] = String(period)
        if result.total == 0 { result.details["reason"] = data.edges.isEmpty ? "noTransitions" : "noFrames" }
        return result
    }

    /// Fixed independently calculated wire bytes. This synthetic sequence
    /// puts both channel seeds on one input to exercise channel identification.
    static func flexrayExample() -> [String: [UInt8]] {
        let frames: [[UInt8]] = [
            [0x38,0x02,0x05,0x2a,0x48,0x10,0x20,0x30,0x40,0xb0,0xef,0x3e],
            [0x20,0x56,0x06,0x3f,0x48,0x53,0x63,0x6f,0x70,0x65,0x21,0x61,0xe1,0xb2],
            [0x60,0x0a,0x02,0xca,0x08,0x01,0x02,0xd8,0x35,0xfe]
        ]
        var bits = [UInt8](repeating: 1, count: 16)
        for bytes in frames {
            bits += [0,0,0,0,0,0,1]
            for b in bytes {
                bits += [1,0]
                for i in (0..<8).reversed() { bits.append((b >> i) & 1) }
            }
            bits += [0,1]
            bits += repeatElement(1, count: 16)
        }
        return ["A0": bits.flatMap { repeatElement($0, count: 8) }]
    }
}

private struct FlexStatistics {
    var clean = 0, complete = 0, headers = 0, both = 0
    var a = 0, b = 0, longPrefix = 0, votes = 0, votedChanges = 0
    var crcMatched: Int { a + b }

    func stronger(than other: Self) -> Bool {
        // A truncated prefix is useful for manual inspection. Require at
        // least three extended bytes before using framing alone to infer rate.
        (clean, both, crcMatched, headers, complete, longPrefix) >
            (other.clean, other.both, other.crcMatched, other.headers, other.complete, other.longPrefix)
    }

    mutating func add(_ packet: FlexPacket) {
        if packet.errors.isEmpty { clean += 1 }
        if packet.complete { complete += 1 }
        if packet.header?.valid == true {
            headers += 1
            if packet.channel != nil { both += 1 }
        }
        if packet.channel == "A" { a += 1 }
        if packet.channel == "B" { b += 1 }
        if packet.markers >= 3 { longPrefix += 1 }
        votes += packet.splitVotes
        votedChanges += packet.votedChanges
    }

    func describe(_ out: inout LogicOutput) {
        out.details["validFrames"] = String(clean)
        out.details["complete"] = String(complete)
        out.details["headerCRCMatched"] = String(headers)
        out.details["crcMatched"] = String(crcMatched)
        out.details["channelA"] = String(a)
        out.details["channelB"] = String(b)
        out.details["splitVotes"] = String(votes)
        out.details["votedChanges"] = String(votedChanges)
        // Framing alone is not a reliable protocol identifier. Even a valid
        // CRC-11 alone may occur by chance in a long digital capture.
        let evidence = Double(clean) + 0.36 * Double(both - clean) +
            0.20 * Double(crcMatched - both) + 0.14 * Double(headers - both)
        out.confidence = evidence / Double(max(1, out.total))
    }
}

private struct FlexReader {
    let data: LogicSignal
    let period: Double

    func scan(into out: inout LogicOutput) -> FlexStatistics {
        var stats = FlexStatistics()
        let edges = data.edges
        let initial = data[0] ? 0 : -1
        var until = 0
        for i in stride(from: initial, to: edges.count - 2, by: 2) {
            let first = i < 0 ? 0 : edges[i]
            guard first >= until else { continue }
            // An extended byte cannot contain ten consecutive HIGH bits.
            // Allow a clipped initial idle or a known previous frame end.
            if i > 0 && edges[i - 1] > until && Double(first - edges[i - 1]) < period * 9.5 { continue }
            let rise = edges[i + 1], fall = edges[i + 2]
            let low = Double(rise - first), high = Double(fall - rise)
            guard low >= period - 1, low <= 16 * period + 1,
                  high >= period - 1, high <= 3 * period + 1 else { continue }
            let packet = read(first: first, rise: rise, fall: fall)
            guard packet.plausible else { continue }
            until = packet.end
            stats.add(packet)
            out.append(packet.event(expanded: out.wantsEvent))
        }
        return stats
    }

    /// Centered odd vote on an offline trace. At the nominal 8 samples/bit
    /// this spans five samples. Preserve both the vote and disagreement count.
    private func bit(_ center: Double, packet: inout FlexPacket) -> Int? {
        guard center + period / 2 <= Double(data.count) + 1 else { return nil }
        let i = Int(center), radius = period >= 8 ? 2 : 1
        guard i >= radius, i + radius < data.count else { return nil }
        let bits = data.bits
        var high = Int(bits[i - 1]) + Int(bits[i]) + Int(bits[i + 1])
        if radius == 2 { high += Int(bits[i - 2]) + Int(bits[i + 2]) }
        let result = high > radius ? 1 : 0
        if high != 0 && high != 2 * radius + 1 { packet.splitVotes += 1 }
        if result != Int(bits[i]) { packet.votedChanges += 1 }
        return result
    }

    /// Follow the actual falling BSS edge once per byte. A fractional number
    /// of samples per bit therefore never accumulates into a whole-bit slip.
    private func marker(near expected: Double, falling: Bool) -> Double? {
        let tolerance = max(1.1, period * 0.31)
        let left = max(1, Int(ceil(expected - tolerance)))
        let right = min(data.count - 1, Int(floor(expected + tolerance)))
        guard left <= right else { return nil }
        var best: Double?
        for i in left...right where data[i - 1] == falling && data[i] != falling {
            if best == nil || abs(Double(i) - expected) < abs(best! - expected) { best = Double(i) }
        }
        return best
    }

    private func read(first: Int, rise: Int, fall: Int) -> FlexPacket {
        var p = FlexPacket(first: first, end: data.count, tss: Double(rise - first) / period)
        let tolerance = max(1.1, period * 0.31)
        let gap = Double(fall - rise)
        var mark = Double(fall)
        if abs(gap - 2 * period) <= tolerance {
            p.startVerified = true
            p.markers = 1
            if p.tss > 15 + tolerance / period { p.errors.append("tss") }
        } else if abs(gap - period) <= tolerance {
            // A missing FSS can merge into the initial low interval.
            p.errors.append("fss")
        } else if abs(gap - 3 * period) <= tolerance {
            p.errors.append("bss")
            mark = Double(rise) + 2 * period
        } else { return p }
        var lost = false
        // Decode to the on-wire FES, not just a potentially corrupt length.
        // Header + 127 words + trailer limits work even on malformed data.
        while p.raw.count < 262 {
            var value = 0
            for index in 0..<8 {
                guard let b = bit(mark + (1.5 + Double(index)) * period, packet: &p) else {
                    p.finish(truncated: true)
                    return p
                }
                value = (value << 1) | b
            }
            p.raw.append(value)
            if p.raw.count == 5 { p.header = FlexHeader(p.raw) }
            let next = mark + 10 * period
            guard let a = bit(next - period / 2, packet: &p), let b = bit(next + period / 2, packet: &p) else {
                p.finish(truncated: true)
                return p
            }
            let declaredEnd = p.header.map { $0.valid && $0.length + 8 == p.raw.count } == true
            if (a == 0 && b == 1) || declaredEnd || p.raw.count == 262 {
                p.fes = a == 0 && b == 1
                if !p.fes { p.errors.append("fes") }
                let boundary = p.fes ? marker(near: next, falling: false) ?? next : next
                p.end = min(data.count, Int((boundary + period).rounded()))
                p.finish(truncated: false)
                return p
            }
            if a == 1 && b == 0, let observed = marker(near: next, falling: true) {
                mark = observed
                p.markers += 1
                lost = false
            } else {
                if !p.errors.contains("bss") { p.errors.append("bss") }
                // An interrupted transmission can be followed by exactly
                // eleven idle bits. Its successor's TSS then falls precisely
                // on the extrapolated BSS, so reject the idle run first.
                if a == 1 && b == 1 {
                    let idle = Int(next - period / 2)..<Int(next + 9.25 * period)
                    if idle.upperBound <= data.count && data.bits[idle].allSatisfy({ $0 == 1 }) {
                        p.end = Int((next - period).rounded())
                        p.finish(truncated: true)
                        return p
                    }
                }
                // Coast over a single damaged BSS, then require a fresh
                // transition. Do not consume idle as an unlimited byte run.
                if lost {
                    p.end = min(data.count, Int((next - 11 * period).rounded()))
                    p.raw.removeLast()
                    if p.raw.count < 5 { p.header = nil }
                    p.finish(truncated: true)
                    return p
                }
                lost = true
                mark = next
            }
        }
        return p
    }
}

private struct FlexHeader {
    let value: Int
    let calculated: Int
    var flagBits: Int { value >> 35 }
    var id: Int { (value >> 24) & 0x7ff }
    var length: Int { ((value >> 17) & 0x7f) * 2 }
    var received: Int { (value >> 6) & 0x7ff }
    var cycle: Int { value & 63 }
    var valid: Bool { received == calculated }
    var null: Bool { flagBits & 4 == 0 }
    var sync: Bool { flagBits & 2 != 0 }
    var startup: Bool { flagBits & 1 != 0 }

    init(_ bytes: [Int]) { self.init(value: bytes.prefix(5).reduce(0) { ($0 << 8) | $1 }) }

    init(value: Int) {
        self.value = value
        // The protected 20-bit word starts at the sync flag, not at bit 0.
        var register = 0x01a
        for i in (17...36).reversed() {
            let feedback = ((register >> 10) ^ (value >> i)) & 1
            register = ((register << 1) & 0x7ff) ^ (feedback == 1 ? 0x385 : 0)
        }
        calculated = register
    }
}

private struct FlexPacket {
    let first: Int
    var end: Int
    let tss: Double
    var markers = 0, splitVotes = 0, votedChanges = 0
    var raw = [Int]()
    var errors = [String]()
    var header: FlexHeader?
    var startVerified = false, fes = false, complete = false
    var channel: String?
    var received: Int?
    var a = 0xfedcba, b = 0xabcdef
    var payloadCount: Int {
        guard let header else { return 0 }
        return received == nil ? min(header.length, raw.count - 5) : raw.count - 8
    }
    var plausible: Bool {
        if channel != nil || header?.valid == true { return true }
        // A clock alternating one HIGH and one LOW can mimic every BSS.
        // Without a valid start it needs independent CRC evidence.
        guard startVerified else { return false }
        if fes { return markers >= 5 && raw.count >= 5 }
        return markers >= 3 || (markers > 0 && !raw.isEmpty && errors == ["truncated"] && tss >= 2.5)
    }

    private static func shift(_ crc: Int) -> Int {
        ((crc << 1) & 0xffffff) ^ (crc & 0x800000 == 0 ? 0 : 0x5d6dcb)
    }

    mutating func finish(truncated: Bool) {
        guard let h = header else { errors.append("truncated"); return }
        if !h.valid { errors.append("headerCRC") }
        if h.id == 0 { errors.append("frameID") }
        if h.startup && !h.sync { errors.append("startupWithoutSync") }
        if raw.count >= 8 && (fes || raw.count == h.length + 8) {
            received = raw.suffix(3).reduce(0) { ($0 << 8) | $1 }
            for byte in raw.dropLast(3) {
                a ^= byte << 16
                b ^= byte << 16
                for _ in 0..<8 { a = Self.shift(a); b = Self.shift(b) }
            }
            if a == received { channel = "A" }
            else if b == received { channel = "B" }
            else { errors.append("frameCRC") }
            if payloadCount != h.length { errors.append("length") }
            complete = !truncated
        } else if fes { errors.append("length") }
        if h.null && raw.dropFirst(5).prefix(payloadCount).contains(where: { $0 != 0 }) {
            errors.append("nullPayload")
        }
        if !complete { errors.append("truncated") }
    }

    /// A one-bit syndrome can suggest a damaged bit, never establish that
    /// there was only one error. Preserve all original bytes, CRCs and errors.
    private func hint(_ header: FlexHeader, crc: Int) -> (bit: Int, channel: String)? {
        let sa = crc ^ a, sb = crc ^ b
        var influence = 1
        var candidate: (Int, String)?
        for i in (0..<(raw.count * 8)).reversed() {
            if influence == sa || influence == sb {
                let changed = i < 40 ? FlexHeader(value: header.value ^ (1 << (39 - i))) : header
                if changed.valid && changed.length == payloadCount {
                    if candidate != nil { return nil }
                    candidate = (i, influence == sa ? "A" : "B")
                }
            }
            influence = Self.shift(influence)
        }
        return candidate
    }

    private func field(at i: Int) -> String {
        switch i {
        case 0: return "reserved"
        case 1: return "payloadPreamble"
        case 2: return "nullIndicator"
        case 3: return "sync"
        case 4: return "startup"
        case 5...15: return "frameID"
        case 16...22: return "payloadWords"
        case 23...33: return "headerCRC"
        case 34...39: return "cycleCount"
        default: return i < (raw.count - 3) * 8 ? "payload" : "frameCRC"
        }
    }

    func event(expanded: Bool) -> LogicEvent {
        var event = LogicEvent(first: first, count: end - first, kind: complete ? "frame" : "partial",
                               value: "", errors: errors)
        guard expanded else { return event }
        var f = ["tssBits": String(tss), "validBSS": String(markers), "fes": String(fes),
                 "splitVotes": String(splitVotes), "votedChanges": String(votedChanges),
                 "channel": channel ?? "unknown",
                 "headerHex": raw.prefix(5).map { String(format: "%02X", $0) }.joined(separator: " ")]
        event.value = "FlexRay · Incomplete"
        if let h = header {
            f["reserved"] = String(h.flagBits >> 4)
            f["payloadPreamble"] = String(h.flagBits & 8 != 0)
            f["nullFrame"] = String(h.null)
            f["sync"] = String(h.sync)
            f["startup"] = String(h.startup)
            f["frameID"] = String(h.id)
            f["cycleCount"] = String(h.cycle)
            f["payloadWords"] = String(h.length / 2)
            f["payloadBytes"] = String(h.length)
            f["actualPayloadBytes"] = String(payloadCount)
            f["headerCRC"] = String(format: "0x%03X", h.received)
            f["expectedHeaderCRC"] = String(format: "0x%03X", h.calculated)
            f["headerCRCValid"] = String(h.valid)
            event.value = "\(channel ?? "?") · ID \(h.id) · C\(h.cycle) · \(h.null ? "NULL" : "\(payloadCount) B")"
            event.bytes = Array(raw.dropFirst(5).prefix(payloadCount))
            if let received {
                f["frameCRC"] = String(format: "0x%06X", received)
                f["expectedFrameCRCA"] = String(format: "0x%06X", a)
                f["expectedFrameCRCB"] = String(format: "0x%06X", b)
                f["frameCRCValid"] = String(channel != nil)
                if channel == nil, let candidate = hint(h, crc: received) {
                    f["singleBitIndex"] = String(candidate.bit)
                    f["singleBitChannel"] = candidate.channel
                    f["singleBitField"] = field(at: candidate.bit)
                }
            }
        }
        event.fields = f
        return event
    }
}
