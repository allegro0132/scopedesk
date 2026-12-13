import Foundation

extension LogicDecode {
    static func industrial(_ data: LogicSignal, options: LogicOptions, offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard [.modbus, .dmx512].contains(options.bus), data.rateHz.isFinite, data.rateHz > 0,
              (1...Waveform.maxSamples).contains(data.count), data.bits.allSatisfy({ $0 <= 1 }),
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid industrial serial input or page settings."))
        }
        let dmx = options.bus == .dmx512
        var config = options
        if dmx {
            guard options.baud == nil || options.baud == 250_000 else {
                throw ScopeError(L("DMX512 uses a fixed rate of 250,000 baud."))
            }
            config.dataBits = 8
            config.parity = .none
            config.stopBits = 2
            config.baud = 250_000
        } else if options.dataBits != 8 || !(1...2).contains(options.stopBits) {
            throw ScopeError(L("Modbus RTU requires 8 data bits and 1 or 2 stop bits."))
        }

        let line = SerialLine(data, config)
        var out = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        out.details = ["format": line.format, "idle": "high"]
        if let baud = config.baud {
            guard baud.isFinite, baud > 0, (data.rateHz / baud).isFinite, data.rateHz / baud >= 4 else {
                throw ScopeError(L("The baud rate must be positive and allow at least 4 samples per bit."))
            }
            out.baud = baud
            out.details["baudSource"] = dmx ? "fixed" : "specified"
        } else if let period = line.edgePeriod() {
            out.baud = line.baud(period)
            out.details["baudSource"] = "edges"
        }
        guard !data.edges.isEmpty, let baud = out.baud, baud > 0 else {
            out.details["reason"] = data.edges.isEmpty ? "noTransitions" : "baudUnknown"
            return out
        }
        let period = data.rateHz / baud
        out.details["samplesPerBit"] = String(period)
        var reader = SerialReader(line, period: min(period, Double(data.count) + 1))
        if dmx { reader.dmxPackets(&out) }
        else { reader.rtuFrames(&out, baud: baud) }
        out.details["ignoredGlitches"] = String(reader.glitches)
        out.details["offGridEdges"] = String(reader.offGrid)
        return out
    }
}

// MARK: - Modbus RTU

private struct RTUFrame {
    let first: Int
    var end = 0
    var bytes = [Int]()
    var received = 0
    var errors = [String]()

    private mutating func flag(_ issue: String) {
        if !errors.contains(issue) { errors.append(issue) }
    }

    mutating func add(_ word: SerialWord, t15: Double) {
        if end > 0 && Double(word.first - end) > t15 + 1 { flag("interCharacterGap") }
        end = word.end
        switch word.kind {
        case .partial: flag("truncated")
        case .lineBreak: flag("break")
        case .byte:
            if word.parityError { flag("parity") }
            if word.framing { flag("framing") }
            received += 1
            if received <= 256 { bytes.append(word.value) }
        }
    }

    // Reflected CRC-16/MODBUS. The wire order of a CRC is low byte first,
    // while addresses, quantities and registers in the PDU are big-endian.
    private func crc() -> Int {
        var value = 0xffff
        for b in bytes.dropLast(2) {
            value ^= b
            for _ in 0..<8 { value = (value >> 1) ^ (value & 1 == 1 ? 0xa001 : 0) }
        }
        return value
    }

    func emit(_ out: inout LogicOutput, silenceBefore: Bool, silenceAfter: Bool) {
        let visible = out.wantsEvent
        var item = LogicEvent(first: first, count: end - first, kind: "frame", value: "RTU", errors: errors)
        if visible {
            item.bytes = bytes
            item.fields["length"] = String(received)
            item.fields["silenceBefore"] = String(silenceBefore)
            item.fields["silenceAfter"] = String(silenceAfter)
            if let address = bytes.first { item.fields["address"] = String(address) }
            if bytes.count >= 2 {
                item.fields["function"] = serialHex(bytes[1])
                item.value = "RTU \(bytes[0]) · FC " + serialHex(bytes[1])
            }
        }
        if !(4...256).contains(received) { item.errors.append("length") }
        // Never promote a prefix that happens to end with a valid CRC.
        if (4...256).contains(received), !errors.contains("truncated"), !errors.contains("break") {
            let actual = bytes[received - 2] | bytes[received - 1] << 8
            let expected = crc()
            if visible {
                item.fields["crc"] = String(format: "0x%04X", actual)
                item.fields["crcOK"] = String(actual == expected)
                if actual != expected { item.fields["expectedCRC"] = String(format: "0x%04X", expected) }
            }
            if actual != expected { item.errors.append("crc") }
            parsePDU(&item, visible: visible)
        }
        out.append(item)
    }

    private func parsePDU(_ item: inout LogicEvent, visible: Bool) {
        let address = bytes[0], fc = bytes[1]
        if address > 247 { item.errors.append("address") }
        if address == 0 && visible { item.fields["broadcast"] = "true" }
        if fc & 0x7f == 0 { item.errors.append("function") }
        func u16(_ i: Int) -> Int { (bytes[i] << 8) | bytes[i + 1] }
        func preview(_ i: Int, _ quantity: Int) -> String {
            (0..<min(8, quantity)).map { String(u16(i + 2 * $0)) }.joined(separator: ",")
        }
        var direction = "unknown"
        switch fc {
        case 0x80...0xff:
            direction = "exception"
            if received != 5 { item.errors.append("length") }
            else if visible {
                item.fields["exception"] = serialHex(bytes[2])
                item.fields["requestFunction"] = serialHex(fc & 0x7f)
                item.value += " · " + serialHex(bytes[2])
            }
        case 1...4:
            guard (6...255).contains(received) else { item.errors.append("length"); break }
            let registers = fc >= 3
            let count = bytes[2]
            let response = received == 5 + count && (1...250).contains(count) && (!registers || count % 2 == 0)
            if received == 8 {
                let quantity = u16(4)
                let valid = (1...(registers ? 125 : 2000)).contains(quantity)
                let fits = u16(2) + quantity <= 65_536
                // A three-byte bit response can also look exactly like a
                // request. A passive single trace doesn't identify the sender.
                if response && valid && fits { direction = "ambiguous" }
                else if !response {
                    direction = "request"
                    if !valid { item.errors.append("quantity") }
                    if !fits { item.errors.append("addressRange") }
                    if visible {
                        item.fields["startAddress"] = String(u16(2))
                        item.fields["quantity"] = String(quantity)
                        item.value += " · \(u16(2)) × \(quantity)"
                    }
                }
            }
            if direction == "unknown" {
                direction = "response"
                if !response { item.errors.append("byteCount") }
                if visible {
                    item.fields["byteCount"] = String(count)
                    if registers && response {
                        item.fields["quantity"] = String(count / 2)
                        item.fields["registers"] = preview(3, count / 2)
                        item.value += " · \(count / 2) regs"
                    }
                }
            }
        case 5, 6:
            guard received == 8 else { item.errors.append("length"); break }
            direction = address == 0 ? "request" : "requestOrEcho"
            if fc == 5 && ![0, 0xff00].contains(u16(4)) { item.errors.append("coilValue") }
            if visible {
                item.fields["startAddress"] = String(u16(2))
                item.fields["value"] = String(u16(4))
                item.value += " · \(u16(2)) = \(u16(4))"
            }
        case 15, 16:
            guard received >= 8 else { item.errors.append("length"); break }
            let quantity = u16(4)
            if !(1...(fc == 15 ? 1968 : 123)).contains(quantity) { item.errors.append("quantity") }
            if u16(2) + quantity > 65_536 { item.errors.append("addressRange") }
            if visible {
                item.fields["startAddress"] = String(u16(2))
                item.fields["quantity"] = String(quantity)
            }
            direction = received == 8 ? "response" : "request"
            if received > 8 {
                let expected = fc == 15 ? (quantity + 7) / 8 : quantity * 2
                if visible { item.fields["byteCount"] = String(bytes[6]) }
                if bytes[6] != expected || received != 9 + expected { item.errors.append("byteCount") }
                else if fc == 16 && visible { item.fields["registers"] = preview(7, quantity) }
            }
        default: break
        }
        if address == 0 && ((1...4).contains(fc) || direction == "response" || direction == "exception") {
            item.errors.append("broadcast")
        }
        if visible { item.fields["direction"] = direction }
    }
}

private extension SerialReader {
    mutating func rtuFrames(_ out: inout LogicOutput, baud: Double) {
        let char = Double(line.length) * period
        let fixed = baud > 19_200
        let t15 = fixed ? line.signal.rateHz * 0.000750 : char * 1.5
        let t35 = fixed ? line.signal.rateHz * 0.001750 : char * 3.5
        out.details["timing"] = fixed ? "fixed" : "character"
        out.details["t15Samples"] = String(t15)
        out.details["t35Samples"] = String(t35)
        var frame: RTUFrame?
        while let word = next() {
            if let complete = frame, Double(word.first - complete.end) + 1 >= t35 {
                complete.emit(&out, silenceBefore: Double(complete.first) + 1 >= t35, silenceAfter: true)
                frame = nil
            }
            if frame == nil { frame = RTUFrame(first: word.first) }
            frame?.add(word, t15: t15)
        }
        if let frame {
            frame.emit(&out, silenceBefore: Double(frame.first) + 1 >= t35,
                       silenceAfter: Double(line.signal.count - frame.end) + 1 >= t35)
        }
        let valid = out.total - out.errorCount
        out.details["validFrames"] = String(valid)
        if out.total == 0 { out.details["reason"] = "noStart" }
        out.confidence = quality * Double(valid) / Double(max(1, out.total))
    }
}

// MARK: - DMX512-A

private struct DMXPacket {
    let marker: SerialWord
    let number: Int
    let previousDistance: Int?
    let previousMark: Int?
    let rate: Double
    var slot = 0
    var startCode = 0
    var discard = false
    var end = 0

    private func micros(_ samples: Int) -> Double { Double(samples) * 1e6 / rate }

    // Durations are integer sample counts. Round minimum intervals down by
    // the fractional sample rather than relaxing the threshold by a full bit.
    private func short(_ count: Int, _ us: Double) -> Bool { Double(count) < floor(rate * (us / 1e6)) }

    private func header(_ item: inout LogicEvent, visible: Bool) {
        let mab = item.first - marker.end
        if short(marker.count, 88) { item.errors.append("shortBreak") }
        if short(mab, 8) { item.errors.append("shortMAB") }
        if Double(marker.count) >= rate || Double(mab) >= rate || Double(previousMark ?? 0) >= rate ||
            Double(item.first + item.count - marker.first) / rate > 1.25 { item.errors.append("timeout") }
        var relaxed = short(marker.count, 92) || short(mab, 12)
        if let d = previousDistance {
            if short(d, 1196) || Double(d) / rate > 1.25 { item.errors.append("breakToBreak") }
            if short(d, 1204) || Double(d) > rate { relaxed = true }
            if visible { item.fields["breakToBreakUS"] = String(micros(d)) }
        }
        if visible {
            if marker.first == 0 { item.fields["startObserved"] = "false" }
            if let previousMark { item.fields["mbbUS"] = String(micros(previousMark)) }
            item.fields["breakSamples"] = String(marker.count)
            item.fields["mabSamples"] = String(mab)
            item.fields["breakUS"] = String(micros(marker.count))
            item.fields["mabUS"] = String(micros(mab))
            if item.errors.isEmpty && relaxed { item.fields["timing"] = "receiverOnly" }
        }
    }

    mutating func add(_ word: SerialWord, to out: inout LogicOutput) {
        let visible = out.wantsEvent
        var item = LogicEvent(first: word.first, count: word.count, kind: slot == 0 ? "startCode" : "slot", value: "")
        if slot == 0 {
            header(&item, visible: visible)
            startCode = word.value
        } else {
            if Double(word.first - end) >= rate || Double(word.end - marker.first) / rate > 1.25 {
                item.errors.append("timeout")
            }
            if slot > 512 { item.errors.append("slotOverflow") }
            if discard { item.errors.append("discarded") }
        }
        if word.kind == .partial { item.errors.append("truncated") }
        if word.framing { item.errors.append("framing") }
        // A receiver discards the current slot and the rest of the packet
        // after a bad stop. Keep the observed bits for analyzer diagnostics.
        if !item.errors.isEmpty { discard = true }
        if visible {
            item.fields["packet"] = String(number)
            item.fields["slot"] = String(slot)
            if word.kind == .byte {
                item.fields["startCode"] = serialHex(startCode)
                item.bytes = [word.value]
                item.value = slot == 0 ? "SC " + serialHex(startCode) : "#\(slot) · \(word.value)"
            } else { item.value = "#\(slot) · Incomplete" }
        }
        out.append(item)
        slot += 1
        end = word.end
    }

    func finish(_ out: inout LogicOutput) -> Bool {
        if slot > 0 { return !discard }
        var item = LogicEvent(first: marker.first, count: marker.count, kind: "break", value: "BREAK",
                              errors: ["missingStartCode"])
        if short(marker.count, 88) { item.errors.append("shortBreak") }
        if Double(marker.count) >= rate { item.errors.append("timeout") }
        if out.wantsEvent {
            item.fields["packet"] = String(number)
            item.fields["breakUS"] = String(micros(marker.count))
        }
        out.append(item)
        return false
    }
}

private extension SerialReader {
    mutating func dmxPackets(_ out: inout LogicOutput) {
        var packet: DMXPacket?
        var packets = 0, valid = 0
        while let word = next() {
            if word.kind == .lineBreak {
                if packet?.finish(&out) == true { valid += 1 }
                packets += 1
                let distance = packet.flatMap { $0.marker.first > 0 ? word.first - $0.marker.first : nil }
                let mark = packet.flatMap { $0.end > 0 ? word.first - $0.end : nil }
                packet = DMXPacket(marker: word, number: packets, previousDistance: distance,
                                   previousMark: mark, rate: line.signal.rateHz)
            } else { packet?.add(word, to: &out) }
        }
        if packet?.finish(&out) == true { valid += 1 }
        out.details["packets"] = String(packets)
        out.details["validPackets"] = String(valid)
        guard packets > 0 else { out.details["reason"] = "noBreak"; return }
        let good = out.total - out.errorCount
        let evidence = min(1, Double(good) / 4)
        let validSlots = Double(good) / Double(out.total)
        out.confidence = 0.995 * quality * evidence * validSlots * Double(valid) / Double(packets)
    }
}

extension LogicDecode {
    /// Passive fixtures on the receiver's high-idle logic side at 10 MS/s.
    static func industrialExample(_ bus: LogicBus) -> [String: [UInt8]] {
        let period = 10_000_000.0 / (bus == .dmx512 ? 250_000 : 19_200)
        var signal = [UInt8]()
        var ticks = 0
        func append(_ level: UInt8, _ count: Int = 1) {
            ticks += count
            let stop = Int((Double(ticks) * period).rounded())
            signal.append(contentsOf: repeatElement(level, count: stop - signal.count))
        }
        func send(_ value: UInt8) {
            append(0)
            for bit in 0..<8 { append((value >> bit) & 1) }
            append(1, bus == .dmx512 ? 2 : 1)
        }
        switch bus {
        case .modbus:
            let frames: [[UInt8]] = [
                [1, 3, 0, 0, 0, 2, 0xc4, 0x0b],
                [1, 3, 4, 0, 10, 0, 20, 0xda, 0x3e]
            ]
            append(1, 40)
            for frame in frames {
                for b in frame { send(b) }
                append(1, 40)
            }
        case .dmx512:
            append(1, 4)
            append(0, 25)
            append(1, 3)
            send(0)
            for i in 0..<512 { send(UInt8(i < 256 ? i : 511 - i)) }
            append(1, 4)
        default: return [:]
        }
        return ["A0": signal]
    }
}
