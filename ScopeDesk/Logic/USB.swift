import Foundation

extension LogicDecode {
    static func usb(_ data: LogicSignal, secondary: LogicSignal, options: LogicOptions,
                    offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .usbls || options.bus == .usbfs,
              (1...Waveform.maxSamples).contains(data.count), data.count == secondary.count,
              data.rateHz == secondary.rateHz, data.rateHz.isFinite, data.rateHz <= 1e15,
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("USB LS/FS requires D+ and D− signals with equal lengths and a shared timebase. Check the channels and page range."))
        }
        let low = options.bus == .usbls
        let baud = low ? 1_500_000.0 : 12_000_000.0
        guard data.rateHz >= 4 * baud else {
            throw ScopeError(low ? L("USB LS requires a sample rate of at least 6 MS/s.") : L("USB FS requires a sample rate of at least 48 MS/s."))
        }
        var decoder = USBDecoder(low: low, period: data.rateHz / baud,
                                 output: LogicOutput(offset: offset, limit: limit, consumer: consumer))
        decoder.output.baud = baud
        try decoder.run(data, secondary)
        return decoder.output
    }

    /// A short control read followed by two interrupt polls. The packet bytes
    /// include precomputed CRCs, independent of the decoder's CRC routines.
    static func usbExample(_ bus: LogicBus) -> [String: [UInt8]] {
        guard bus == .usbls || bus == .usbfs else { return [:] }
        let low = bus == .usbls
        var plus = [UInt8](), minus = [UInt8]()
        func emit(_ state: USBLine, _ cells: Int = 1) {
            let count = cells * (low ? 64 : 8)
            plus.append(contentsOf: repeatElement(state == (low ? .k : .j) ? 1 : 0, count: count))
            minus.append(contentsOf: repeatElement(state == (low ? .j : .k) ? 1 : 0, count: count))
        }
        func packet(_ bytes: [Int]) {
            var state = USBLine.j, ones = 0
            for byte in [0x80] + bytes {
                for i in 0..<8 {
                    if byte & (1 << i) == 0 {
                        state = state == .j ? .k : .j
                        ones = 0
                    } else {
                        ones += 1
                    }
                    emit(state)
                    if ones == 6 {
                        state = state == .j ? .k : .j
                        emit(state)
                        ones = 0
                    }
                }
            }
            emit(.se0, 2)
            emit(.j, 4)
        }
        emit(.j, 12)
        if low {
            emit(.se0, 2)
            emit(.j, 4)
        } else {
            packet([0xA5, 0x01, 0xE8])
        }
        packet([0x2D, 5, 0xD0])
        packet([0xC3, 0x80, 6, 0, 1, 0, 0, 8, 0, 0xEB, 0x94])
        packet([0xD2])
        packet([0x69, 5, 0xD0])
        packet([0x4B, 0x12, 1, 0, 2, 0, 0, 0, 8, 0x57, 0xE7])
        packet([0xD2])
        packet([0xE1, 5, 0xD0])
        packet([0x4B, 0, 0])
        packet([0xD2])
        packet([0x69, 0x85, 0x60])
        packet([0xC3, 1, 0xFF, 0xFF, 0, 0x8F, 0xE7])
        packet([0xD2])
        packet([0x69, 0x85, 0x60])
        packet([0x5A])
        emit(.j, 12)
        return ["A0": plus, "A1": minus]
    }
}

private enum USBLine {
    case j, k, se0, se1
    var differential: Bool { self == .j || self == .k }
}

private struct USBRun {
    let state: USBLine
    let first: Int
    let end: Int
    var count: Int { end - first }
}

/// Merge the two already digitized edge lists. A short single-ended interval
/// between opposite differential states is a crossover, timed at its midpoint.
private struct USBRuns {
    let plus: LogicSignal, minus: LogicSignal
    let low: Bool, skew: Int
    var p = 0, m = 0, edge = 0, first = 0
    var crossovers = 0

    func state(_ index: Int) -> USBLine {
        if plus[index] == minus[index] { return plus[index] ? .se1 : .se0 }
        return plus[index] == low ? .k : .j
    }

    var nextEdge: Int {
        min(p < plus.edges.count ? plus.edges[p] : plus.count,
            m < minus.edges.count ? minus.edges[m] : minus.count)
    }

    mutating func advance() {
        edge = nextEdge
        if p < plus.edges.count && plus.edges[p] == edge { p += 1 }
        if m < minus.edges.count && minus.edges[m] == edge { m += 1 }
    }

    mutating func next() -> USBRun? {
        guard edge < plus.count else { return nil }
        let level = state(edge), start = first
        advance()
        first = edge
        if level.differential && edge < plus.count && !state(edge).differential {
            let after = nextEdge
            if after - edge <= skew && after < plus.count &&
                state(after).differential && state(after) != level {
                first = (edge + after) / 2
                advance()
                crossovers += 1
            }
        }
        return USBRun(state: level, first: start, end: first)
    }
}

/// One run starts with a zero (transition), then holds for the one bits.
/// Re-timing at every edge bounds phase error even at fractional sample rates.
private struct USBPacket {
    var first = -1
    var active: Bool { first >= 0 }
    var sync: Int?
    var bytes = [Int]()
    var bits = 0, byte = 0, ones = 0, stuffed = 0
    var errors = [String]()

    mutating func error(_ name: String) {
        if !errors.contains(name) { errors.append(name) }
    }

    mutating func read(_ cells: Int) {
        for i in 0..<cells {
            if i == 0 {
                let discard = ones == 6
                ones = 0
                if discard {
                    stuffed += 1
                    continue
                }
            } else {
                ones += 1
                if ones > 6 { error("bitStuff") }
                byte |= 1 << bits
            }
            bits += 1
            if bits == 8 {
                if sync == nil {
                    sync = byte
                    if byte != 0x80 { error("sync") }
                } else if bytes.count < 1026 {
                    bytes.append(byte)
                } else {
                    error("packetTooLong")
                }
                byte = 0
                bits = 0
            }
        }
    }
}

private enum USBCRC {
    static func token(_ bits: Int) -> Int {
        var crc = 0x1F
        for i in 0..<11 {
            crc = (crc >> 1) ^ ((crc ^ (bits >> i)) & 1 == 0 ? 0 : 0x14)
        }
        return crc ^ 0x1F
    }

    static func data(_ bytes: ArraySlice<Int>) -> Int {
        var crc = 0xFFFF
        for byte in bytes {
            crc ^= byte
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0xA001) }
        }
        return crc ^ 0xFFFF
    }
}

private struct USBDecoder {
    struct Token {
        let pid: String, address: Int, endpoint: Int, end: Int
    }
    let low: Bool
    let period: Double
    var output: LogicOutput
    var packet = USBPacket()
    var token: Token?
    var valid = 0, checked = 0, payload = 0, resets = 0, keepAlive = 0, stuffed = 0
    var visible: Bool { output.wantsEvent }

    mutating func run(_ plus: LogicSignal, _ minus: LogicSignal) throws {
        var reader = USBRuns(plus: plus, minus: minus, low: low, skew: Int(period * 0.30))
        var current = reader.next(), previous: USBLine?
        var runs = 0
        while let run = current {
            current = reader.next()
            runs += 1
            if runs & 0x3FFF == 0 { try Task.checkCancellation() }
            switch run.state {
            case .j, .k:
                differential(run, next: current)
            case .se0:
                let us = Double(run.count) * 1e6 / plus.rateHz
                if us > 2.5 {
                    if packet.active { finish(run.first, error: "missingEOP") }
                    let reset = us >= 10_000
                    if reset { resets += 1 }
                    bus(run, kind: reset ? "reset" : "resetCandidate", value: "SE0",
                        fields: visible ? ["durationUS": String(us), "ambiguity": "disconnect"] : [:])
                } else {
                    eop(run, next: current, idle: previous == .j, count: plus.count)
                }
            case .se1:
                if packet.active { finish(run.end, error: "se1") }
                else { bus(run, kind: "error", value: "SE1", error: "se1") }
            }
            previous = run.state
        }
        if packet.active { finish(plus.count, error: "truncated") }
        output.details = [
            "protocol": low ? "USB LS" : "USB FS", "samplesPerBit": String(period),
            "validPackets": String(valid), "crcMatched": String(checked), "payloadBytes": String(payload),
            "stuffBits": String(stuffed), "crossovers": String(reader.crossovers),
            "resets": String(resets), "keepAlive": String(keepAlive)
        ]
        // Standalone bus states cannot establish a speed or packet protocol.
        if valid > 0 {
            let quality = Double(valid) / Double(valid + output.errorCount)
            let evidence = checked >= 2 ? 0.99 : checked == 1 ? 0.94 : valid >= 2 ? 0.85 : 0.65
            output.confidence = quality * evidence
        }
    }

    mutating func bus(_ run: USBRun, kind: String, value: String, error: String? = nil,
                      fields: [String: String] = [:]) {
        token = nil
        output.append(LogicEvent(first: run.first, count: run.count, kind: kind, value: value,
                                 fields: fields, errors: error.map { [$0] } ?? []))
    }

    mutating func differential(_ run: USBRun, next: USBRun?) {
        if !packet.active {
            guard run.state == .k && Double(run.count) >= 0.5 * period else { return }
            packet.first = run.first
        }
        let cells = max(1, Int((Double(run.count) / period).rounded()))
        // PRE has no EOP. Hub setup is at least four full-speed bit times.
        if !low && run.state == .j && cells >= 4 && packet.bytes == [0x3C] && packet.bits == 0 {
            finish(run.first, preamble: true)
            return
        }
        if abs(Double(run.count) - Double(cells) * period) > max(1.01, 0.35 * period) {
            packet.error("timing")
        }
        if cells > 7 {
            packet.error("bitStuff")
            if next?.state != .se0 {
                // Bound a lost packet at the long idle so a later SYNC can recover.
                finish(run.end, error: next == nil ? "truncated" : "missingEOP")
                return
            }
        }
        packet.read(min(8, cells))
    }

    mutating func eop(_ run: USBRun, next: USBRun?, idle: Bool, count: Int) {
        let recovery = next?.state == .j ? next?.count ?? 0 : 0
        let tail = min(recovery, Int(period.rounded()))
        let enough = Double(recovery) >= 0.65 * period
        let ok = abs(Double(run.count) - 2 * period) <= 0.6 * period && enough
        let clipped = run.end == count || (recovery > 0 && !enough && next?.end == count)
        let end = run.end + tail
        if packet.active {
            finish(end, error: ok ? nil : clipped ? "truncated" : "eop", se0: run.count)
        } else {
            let strobe = USBRun(state: run.state, first: run.first, end: end)
            if low && idle && ok {
                keepAlive += 1
                bus(strobe, kind: "keepAlive", value: "Keep-alive")
            } else {
                bus(strobe, kind: "error", value: "SE0", error: clipped ? "truncated" : "unexpectedSE0")
            }
        }
    }

    mutating func finish(_ end: Int, error: String? = nil, se0: Int = 0, preamble: Bool = false) {
        let show = visible
        if let error { packet.error(error) }
        if packet.sync != 0x80 { packet.error("sync") }
        if packet.bytes.isEmpty { packet.error("missingPID") }
        // A hub may stretch the last bit. Only discard trailing hold bits,
        // never a transition, a complete byte or a required final stuff bit.
        let dribble = se0 > 0 && packet.bits > 0 && packet.ones <= 6 && packet.bits <= packet.ones
        if packet.bits != 0 && !dribble { packet.error("bitAlignment") }
        if packet.ones == 6 && !dribble { packet.error("bitStuff") }
        let prior = token.flatMap { Double(packet.first - $0.end) <= 32 * period ? $0 : nil }
        token = nil
        var event = LogicEvent(first: packet.first, count: end - packet.first, kind: "error", value: "USB",
                               errors: packet.errors)
        if show {
            event.bytes = packet.bytes
            event.fields = ["stuffBits": String(packet.stuffed), "se0Samples": String(se0)]
            if dribble { event.fields["dribbleBits"] = String(packet.bits) }
            if let sync = packet.sync { event.fields["sync"] = hex(sync) }
        }
        if let pid = packet.bytes.first {
            if show { event.fields["pidHex"] = hex(pid) }
            if (pid >> 4) ^ (pid & 15) != 15 {
                event.errors.append("pidComplement")
            } else {
                let trailer = se0 > 0 && error != "truncated" &&
                    !packet.errors.contains("packetTooLong") && !packet.errors.contains("bitAlignment")
                interpret(pid, prior: prior, preamble: preamble, trailer: trailer, event: &event)
            }
        }
        if event.errors.isEmpty { valid += 1 }
        stuffed += packet.stuffed
        output.append(event)
        packet = USBPacket()
    }

    private static let names = ["EXT", "OUT", "ACK", "DATA0", "PING", "SOF", "NYET", "DATA2",
                                "SPLIT", "IN", "NAK", "DATA1", "PRE", "SETUP", "STALL", "MDATA"]

    mutating func interpret(_ pid: Int, prior: Token?, preamble: Bool, trailer: Bool, event: inout LogicEvent) {
        let name = Self.names[pid & 15], bytes = packet.bytes
        if visible {
            event.fields["pid"] = name
            event.value = name
        }
        switch pid {
        case 0xE1, 0x69, 0x2D, 0xA5:
            event.kind = "token"
            if pid == 0xA5 && low { event.errors.append("speed") }
            guard bytes.count == 3 else { event.errors.append("tokenLength"); return }
            let word = bytes[1] | (bytes[2] << 8), value = word & 0x7FF
            crc(word >> 11, USBCRC.token(value), bits: 5, event: &event)
            if pid == 0xA5 {
                if visible {
                    event.fields["frame"] = String(value)
                    event.value += " \(value)"
                }
            } else {
                let address = value & 127, endpoint = value >> 7
                if visible {
                    event.fields["address"] = String(address)
                    event.fields["endpoint"] = String(endpoint)
                    event.value += " \(address).\(endpoint)"
                }
                if event.errors.isEmpty {
                    token = Token(pid: name, address: address, endpoint: endpoint, end: event.first + event.count)
                }
            }
        case 0xC3, 0x4B:
            event.kind = "data"
            // DATA has variable length. On a clipped record, the last captured
            // bytes can be payload even when they happen to form a valid CRC.
            guard trailer else { return }
            guard bytes.count >= 3 else { event.errors.append("dataLength"); return }
            let length = bytes.count - 3
            if low && length > 8 { event.errors.append("dataLength") }
            if visible {
                event.fields["payloadLength"] = String(length)
                event.value += " \(length) B"
            }
            if prior?.pid == "SETUP" {
                if pid != 0xC3 { event.errors.append("setupPID") }
                if length != 8 { event.errors.append("setupLength") }
            }
            let received = bytes[length + 1] | (bytes[length + 2] << 8)
            crc(received, USBCRC.data(bytes[1...].dropLast(2)), bits: 16, event: &event)
            if event.errors.isEmpty {
                payload += length
                if visible && prior?.pid == "SETUP" { setup(bytes, event: &event) }
            }
        case 0xD2, 0x5A, 0x1E:
            event.kind = "handshake"
            if bytes.count != 1 { event.errors.append("handshakeLength") }
        case 0x3C where preamble:
            event.kind = "preamble"
        default:
            event.errors.append("unsupportedPID")
        }
        if visible, let prior, event.kind == "data" || event.kind == "handshake" {
            event.fields["token"] = prior.pid
            event.fields["address"] = String(prior.address)
            event.fields["endpoint"] = String(prior.endpoint)
        }
    }

    mutating func crc(_ received: Int, _ expected: Int, bits: Int, event: inout LogicEvent) {
        if received != expected { event.errors.append(bits == 5 ? "crc5" : "crc16") }
        if event.errors.isEmpty { checked += 1 }
        if visible {
            event.fields["crc"] = hex(received, word: bits == 16)
            event.fields["expectedCRC"] = hex(expected, word: bits == 16)
            event.fields["crcOK"] = String(received == expected)
        }
    }

    func hex(_ value: Int, word: Bool = false) -> String {
        String(format: word ? "0x%04X" : "0x%02X", value)
    }

    func setup(_ bytes: [Int], event: inout LogicEvent) {
        let flags = bytes[1], request = bytes[2], type = (flags >> 5) & 3, recipient = flags & 31
        let length = bytes[7] | (bytes[8] << 8)
        event.fields["bmRequestType"] = hex(flags)
        event.fields["bRequest"] = hex(request)
        event.fields["wValue"] = hex(bytes[3] | (bytes[4] << 8), word: true)
        event.fields["wIndex"] = hex(bytes[5] | (bytes[6] << 8), word: true)
        event.fields["wLength"] = String(length)
        event.fields["direction"] = length == 0 ? "none" : flags & 128 == 0 ? "OUT" : "IN"
        event.fields["type"] = ["standard", "class", "vendor", "reserved"][type]
        event.fields["recipient"] = ["device", "interface", "endpoint", "other", "reserved"][min(4, recipient)]
        let names = [0: "GET_STATUS", 1: "CLEAR_FEATURE", 3: "SET_FEATURE", 5: "SET_ADDRESS",
                     6: "GET_DESCRIPTOR", 7: "SET_DESCRIPTOR", 8: "GET_CONFIGURATION", 9: "SET_CONFIGURATION",
                     10: "GET_INTERFACE", 11: "SET_INTERFACE", 12: "SYNCH_FRAME"]
        if type == 0, let label = names[request] {
            event.fields["request"] = label
            event.value += " \(label)"
        }
    }
}
