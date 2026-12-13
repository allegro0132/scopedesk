import Foundation

extension LogicDecode {
    /// USB PD over one active CC line. Both edge directions carry timing,
    /// so the decoder is independent of the observed polarity.
    static func powerDelivery(_ data: LogicSignal, options: LogicOptions,
                              offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .usbpd, (1...Waveform.maxSamples).contains(data.count),
              data.rateHz.isFinite, data.rateHz > 0, data.bits.allSatisfy({ $0 <= 1 }),
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid USB PD input, sample rate, or page range."))
        }
        if let baud = options.baud, !PD.speeds.contains(baud) {
            throw ScopeError(L("The USB PD bit rate must be 270,000–330,000 bit/s."))
        }
        guard data.rateHz / (options.baud ?? PD.speeds.lowerBound) >= 4 else {
            throw ScopeError(L("USB PD requires at least 4 samples per bit."))
        }
        var output = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        var context = PD.Negotiation()
        var valid = 0, resets = 0, verified = 0, known = 0, measured = 0.0
        let edges = data.edges
        let gap = data.rateHz / PD.speeds.lowerBound * 1.32
        var i = 0
        while i + 95 < edges.count {
            // A new packet follows an idle interval. Skip other edges in
            // one pass even on a pathological 2M-sample square wave.
            if i > 0 && Double(edges[i] - edges[i - 1]) <= gap { i += 1; continue }
            guard let clock = PD.Clock(data, i, options.baud) else { i += 1; continue }
            var packet = PD.Packet(clock, data)
            packet.receive()
            i = packet.reader.index + 1
            if packet.sop != nil { known += 1 }
            if packet.checked { verified += 1 }
            if packet.errors.isEmpty {
                if packet.reset { resets += 1 } else { valid += 1 }
            }
            measured += clock.measured
            let keep = output.wantsEvent
            var event = packet.event(detailed: keep)
            context.process(packet, event: &event, detailed: keep)
            output.append(event)
        }
        output.details = ["protocol": "USB Power Delivery", "validPackets": String(valid),
                          "resets": String(resets), "crcMatched": String(verified),
                          "sourceCapabilities": String(context.sources), "requests": String(context.requests),
                          "completedNegotiations": String(context.completed)]
        output.baud = options.baud
        if options.baud != nil { output.details["baudSource"] = "specified" }
        if output.total == 0 {
            output.details["reason"] = edges.isEmpty ? "noTransitions" : "noPreamble"
        } else {
            if options.baud == nil {
                output.baud = measured / Double(output.total)
                output.details["baudSource"] = "preamble"
            }
            let fraction = Double(valid + resets) / Double(output.total)
            if valid > 0 {
                output.confidence = 0.78 + 0.17 * fraction + (valid > 1 ? 0.04 : 0)
            } else if resets > 0 { output.confidence = 0.66 + 0.18 * fraction }
            else if verified > 0 { output.confidence = 0.58 }
            else if known > 0 { output.confidence = 0.20 }
        }
        return output
    }

    static func powerDeliveryExample() -> [String: [UInt8]] {
        // 12 MS/s, 300 kbit/s. Headers, data and precomputed IEEE CRC-32
        // bytes are in wire order. GoodCRC follows every message.
        let frames = [
            [0xa1, 0x31, 0x2c, 0x91, 0x01, 0x04, 0x2c, 0xd1, 0x02, 0x00, 0x3c, 0x21, 0xdc, 0xc0,
             0x70, 0x44, 0xfe, 0xb4],
            [0x81, 0x00, 0xf5, 0xbb, 0x41, 0x63],
            [0x82, 0x10, 0xc8, 0x20, 0x03, 0x23, 0x4a, 0x21, 0xa4, 0x80],
            [0xa1, 0x01, 0xc1, 0xaf, 0xc2, 0x81],
            [0xa3, 0x03, 0x6f, 0xac, 0xfa, 0x5d],
            [0x81, 0x02, 0xd9, 0xda, 0x4f, 0x8d],
            [0xa6, 0x05, 0x1f, 0xfd, 0xee, 0xc9],
            [0x81, 0x04, 0xec, 0x7f, 0x2c, 0x64]
        ]
        let idle = [UInt8](repeating: 1, count: 1200)
        var trace = idle
        trace.reserveCapacity(65520)
        for bytes in frames {
            var level: UInt8 = 1
            func bit(_ value: Int) {
                level ^= 1
                trace += repeatElement(level, count: 20)
                if value == 1 { level ^= 1 }
                trace += repeatElement(level, count: 20)
            }
            for i in 0..<64 { bit(i & 1) }
            var symbols = [24, 24, 24, 17]
            for byte in bytes { symbols += [PD.code[byte & 15], PD.code[byte >> 4]] }
            symbols.append(13)
            for symbol in symbols { for i in 0..<5 { bit((symbol >> i) & 1) } }
            trace += repeatElement(level ^ 1, count: 40)
            trace += repeatElement(0, count: 40)
            trace += idle
        }
        return ["A0": trace]
    }
}

private enum PD {
    static let speeds = 270_000.0...330_000.0
    static let code = [30, 9, 20, 21, 10, 11, 14, 15, 18, 19, 22, 23, 26, 27, 28, 29]
    static let nibble: [Int] = (0..<32).map { code.firstIndex(of: $0) ?? -1 }

    static func hex(_ value: Int, _ digits: Int = 8) -> String { String(format: "0x%0*X", digits, value) }

    static func crc32(_ header: Int, _ body: [Int]) -> Int {
        var reg = UInt32.max
        for byte in [header & 255, header >> 8] + body {
            reg ^= UInt32(byte)
            for _ in 0..<8 {
                reg = (reg >> 1) ^ (reg & 1 == 0 ? 0 : 0xedb88320)
            }
        }
        return Int(~reg)
    }

    struct Clock {
        let first: Int, sopEdge: Int
        let period: Double, measured: Double
        let inferredStart: Bool

        /// The unencoded preamble is (01) x 32, giving runs of one,
        /// one half and one half bit. CC can already be low at the start.
        /// Use the last 32 bits as the frequency reference for each burst.
        init?(_ signal: LogicSignal, _ start: Int, _ baud: Double?) {
            let edges = signal.edges, rate = signal.rateHz
            for missing in [0, 1] {
                let end = start + 96 - missing
                guard end < edges.count else { continue }
                let observed = Double(edges[end] - edges[end - 48]) / 32
                let lo = max(4.0, rate / speeds.upperBound), hi = rate / speeds.lowerBound
                guard observed >= lo - 1.0 / 32, observed <= hi + 1.0 / 32 else { continue }
                let estimate = max(lo, min(observed, hi))
                let t = baud.map { rate / $0 } ?? estimate
                var ok = true
                for j in start..<end {
                    let target = (j - start + missing) % 3 == 0 ? t : t / 2
                    let run = Double(edges[j + 1] - edges[j])
                    if abs(run - target) > max(1, 0.24 * t) { ok = false; break }
                }
                guard ok else { continue }
                first = max(0, edges[start] - (missing == 1 ? Int(t.rounded()) : 0))
                sopEdge = end
                period = t
                measured = rate / estimate
                inferredStart = missing == 1
                return
            }
            return nil
        }
    }

    enum Fault: String, Error { case timing, truncated, symbol, earlyEOP, orderedSet, length }

    struct Reader {
        let signal: LogicSignal, period: Double
        var index: Int
        var position: Int { signal.edges[index] }

        mutating func edge() throws -> Double {
            guard index + 1 < signal.edges.count else { throw Fault.truncated }
            let delta = Double(signal.edges[index + 1] - position)
            guard delta <= 1.25 * period else { throw Fault.timing }
            index += 1
            return delta
        }

        /// A zero has one full interval, a one has two half intervals.
        /// Re-lock on the observed boundary after each bit.
        mutating func bit() throws -> Int {
            let first = try edge()
            // At four samples per bit a rounded half interval can be three
            // samples. A full cell still has at least four.
            if first > period * 0.75 { return 0 }
            guard first >= period * 0.25 else { throw Fault.timing }
            let second = try edge()
            guard second >= period * 0.25, second <= period * 0.75,
                  abs(first + second - period) <= 0.25 * period else { throw Fault.timing }
            return 1
        }

        mutating func symbol() throws -> Int {
            var result = 0
            for shift in 0..<5 { result |= try bit() << shift }
            return result
        }

        mutating func digit() throws -> Int {
            let raw = try symbol()
            if raw == 13 { throw Fault.earlyEOP }
            guard nibble[raw] >= 0 else { throw Fault.symbol }
            return nibble[raw]
        }

        mutating func bytes(_ n: Int) throws -> Int {
            var result = 0
            for i in 0..<(2 * n) { result |= try digit() << (i * 4) }
            return result
        }
    }

    static let control = ["", "GoodCRC", "GotoMin", "Accept", "Reject", "Ping", "PS_RDY",
                          "Get_Source_Cap", "Get_Sink_Cap", "DR_Swap", "PR_Swap", "VCONN_Swap",
                          "Wait", "Soft_Reset", "Data_Reset", "Data_Reset_Complete", "Not_Supported",
                          "Get_Source_Cap_Extended", "Get_Status", "FR_Swap", "Get_PPS_Status",
                          "Get_Country_Codes", "Get_Sink_Cap_Extended", "Get_Source_Info", "Get_Revision"]
    static let messages = ["", "Source_Capabilities", "Request", "BIST", "Sink_Capabilities", "Battery_Status",
                           "Alert", "Get_Country_Info", "Enter_USB", "EPR_Request", "EPR_Mode", "Source_Info",
                           "Revision", "", "", "Vendor_Defined"]
    static let extended = ["", "Source_Capabilities_Extended", "Status", "Get_Battery_Cap", "Get_Battery_Status",
                           "Battery_Capabilities", "Get_Manufacturer_Info", "Manufacturer_Info", "Security_Request",
                           "Security_Response", "Firmware_Update_Request", "Firmware_Update_Response", "PPS_Status",
                           "Country_Info", "Country_Codes", "Sink_Capabilities_Extended", "Extended_Control",
                           "EPR_Source_Capabilities", "EPR_Sink_Capabilities"]

    struct Packet {
        let clock: Clock
        var reader: Reader
        var ordered = [Int](), sop: String?, header: Int?, extra: Int?
        var body = [Int](), errors = [String]()
        var received: Int?, expected: Int?, eop: Bool?
        var complete = false
        var reset: Bool { sop == "Hard_Reset" || sop == "Cable_Reset" }
        var checked: Bool { received != nil && received == expected }
        var count: Int { ((header ?? 0) >> 12) & 7 }
        var isExtended: Bool { (header ?? 0) & 0x8000 != 0 }
        var source: Bool { (header ?? 0) & 0x100 != 0 }
        var kind: String {
            if !complete { return "partial" }
            if reset { return "reset" }
            return isExtended ? "extended" : count == 0 ? "control" : "data"
        }
        var message: String {
            guard let header else { return sop ?? "Unknown" }
            let type = header & 31
            let names = isExtended ? extended : count > 0 ? messages : control
            if isExtended && type == 30 { return "Vendor_Defined_Extended" }
            return type < names.count && !names[type].isEmpty ? names[type] : "Unknown_\(type)"
        }
        var objects: [Int] {
            guard !isExtended else { return [] }
            return stride(from: 0, to: body.count / 4 * 4, by: 4).map { i in
                body[i] | (body[i + 1] << 8) | (body[i + 2] << 16) | (body[i + 3] << 24)
            }
        }

        init(_ clock: Clock, _ signal: LogicSignal) {
            self.clock = clock
            reader = Reader(signal: signal, period: clock.period, index: clock.sopEdge)
        }

        mutating func receive() {
            do {
                try read()
                complete = true
            } catch let fault as Fault { errors.append(fault.rawValue) }
            catch { errors.append("invalid") }
        }

        mutating func read() throws {
            for _ in 0..<4 { ordered.append(try reader.symbol()) }
            switch ordered {
            case [24, 24, 24, 17]: sop = "SOP"
            case [24, 24, 6, 6]: sop = "SOP'"
            case [24, 6, 24, 6]: sop = "SOP''"
            case [24, 25, 25, 6]: sop = "SOP'_Debug"
            case [24, 25, 6, 17]: sop = "SOP''_Debug"
            case [7, 7, 7, 25]: sop = "Hard_Reset"; return
            case [7, 24, 7, 6]: sop = "Cable_Reset"; return
            default: throw Fault.orderedSet
            }
            let h = try reader.bytes(2)
            header = h
            if (h >> 6) & 3 == 3 { errors.append("revision") }
            if sop != "SOP" && (h & 32) != 0 { errors.append("reserved") }
            var length = count * 4
            if isExtended {
                let ext = try reader.bytes(2)
                extra = ext
                body = [ext & 255, ext >> 8]
                let size = ext & 511, chunk = (ext >> 11) & 15
                let request = ext & 1024 != 0
                guard size <= 260 else { throw Fault.length }
                if ext & 512 != 0 { errors.append("reserved") }
                if ext & 0x8000 == 0 {
                    // The object count is reserved on unchunked messages.
                    length = 2 + size
                    if request || chunk != 0 { errors.append("chunk") }
                } else {
                    guard count > 0 else { throw Fault.length }
                    let available = size - 26 * chunk
                    let payload = request ? 0 : min(26, max(0, available))
                    if (request && size != 0) || (!request && chunk > 0 && available <= 0) ||
                        (payload + 2 + 3) / 4 != count { errors.append("chunk") }
                }
            }
            while body.count < length { body.append(try reader.bytes(1)) }
            if (message == "Request" && count != 1) || (message == "EPR_Request" && count != 2) {
                errors.append("objectCount")
            }
            expected = crc32(h, body)
            received = try reader.bytes(4)
            if !checked { errors.append("crc") }
            eop = try reader.symbol() == 13
            if eop == false { errors.append("eop") }
        }

        func event(detailed: Bool) -> LogicEvent {
            let end = errors.contains("truncated") ? reader.signal.count : reader.position
            var event = LogicEvent(first: clock.first, count: end - clock.first, kind: kind,
                                   value: "", bytes: body, errors: errors)
            guard detailed else { return event }
            event.value = reset ? message : "\(sop ?? "USB PD") \(message)"
            var fields = ["message": message, "estimatedBaud": String(format: "%.12g", clock.measured),
                          "inferredStart": String(clock.inferredStart),
                          "orderedSet": ordered.map { String(format: "%02X", $0) }.joined(separator: " ")]
            if let sop { fields["sop"] = sop }
            if let header {
                fields["header"] = hex(header, 4)
                fields["messageType"] = String(header & 31)
                fields["messageID"] = String((header >> 9) & 7)
                fields["revision"] = ["1.0", "2.0", "3.0", "reserved"][(header >> 6) & 3]
                fields["objectCount"] = String(count)
                if sop == "SOP" {
                    fields["powerRole"] = source ? "source" : "sink"
                    fields["dataRole"] = header & 32 != 0 ? "DFP" : "UFP"
                } else { fields["cablePlug"] = String(source) }
            }
            if let extra {
                fields["extendedHeader"] = hex(extra, 4)
                fields["chunked"] = String(extra & 0x8000 != 0)
                fields["chunkNumber"] = String((extra >> 11) & 15)
                fields["requestChunk"] = String(extra & 1024 != 0)
                fields["dataSize"] = String(extra & 511)
            }
            if let expected { fields["expectedCRC"] = hex(expected) }
            if let received { fields["crc"] = hex(received); fields["crcOK"] = String(checked) }
            if let eop { fields["eop"] = String(eop) }
            for (i, object) in objects.enumerated() { fields["object\(i + 1)"] = hex(object) }
            event.fields = fields
            return event
        }
    }

    /// A PDO's type determines the units and field layout of the following
    /// RDO. Do not treat an unassociated request as a fixed-voltage request.
    struct Supply {
        let raw: Int
        var type: String {
            switch raw >> 30 {
            case 0: return "fixed"
            case 1: return "battery"
            case 2: return "variable"
            default: return ["PPS", "EPR_AVS", "APDO", "APDO"][(raw >> 28) & 3]
            }
        }
        var voltage: Int { ((raw >> 10) & 1023) * 50 }
        var summary: String {
            let limit = raw & 1023
            let upper = ((raw >> 20) & 1023) * 50
            let low = ((raw >> 8) & 255) * 100
            let high = ((raw >> 17) & (type == "PPS" ? 255 : 511)) * 100
            switch type {
            case "fixed": return "fixed \(voltage) mV \(limit * 10) mA"
            case "variable": return "variable \(voltage)…\(upper) mV \(limit * 10) mA"
            case "battery": return "battery \(voltage)…\(upper) mV \(limit * 250) mW"
            case "PPS": return "PPS \(low)…\(high) mV \((raw & 127) * 50) mA"
            case "EPR_AVS": return "EPR_AVS \(low)…\(high) mV \(raw & 255) W"
            default: return "APDO \(hex(raw))"
            }
        }
    }

    struct Request {
        let raw: Int, position: Int
        let supply: Supply?
        var accepted = false

        init(_ objects: [Int], offers: [Supply]) {
            raw = objects[0]
            position = raw >> 28
            if objects.count == 2 { supply = Supply(raw: objects[1]) }
            else if position > 0 && position <= offers.count { supply = offers[position - 1] }
            else { supply = nil }
        }

        func describe(_ event: inout LogicEvent, stage: String) {
            event.fields["negotiation"] = stage
            event.fields["rdo"] = hex(raw)
            event.fields["objectPosition"] = String(position)
            event.fields["capabilityMismatch"] = String(raw & (1 << 26) != 0)
            event.fields["usbCommunications"] = String(raw & (1 << 25) != 0)
            event.fields["noUSBSuspend"] = String(raw & (1 << 24) != 0)
            event.fields["pdoKnown"] = String(supply != nil)
            event.value += " PDO \(position)"
            guard let supply else { return }
            event.fields["pdo"] = hex(supply.raw)
            event.fields["pdoType"] = supply.type
            let operating = (raw >> 10) & 1023, limit = raw & 1023
            let giveBack = raw & (1 << 27) != 0
            var voltage: Int?, current: Int?
            switch supply.type {
            case "fixed", "variable":
                if supply.type == "fixed" { voltage = supply.voltage }
                current = operating * 10
                event.fields["giveBack"] = String(giveBack)
                event.fields[giveBack ? "minCurrentMA" : "maxCurrentMA"] = String(limit * 10)
            case "battery":
                event.fields["giveBack"] = String(giveBack)
                event.fields["operatingPowerMW"] = String(operating * 250)
                event.fields[giveBack ? "minPowerMW" : "maxPowerMW"] = String(limit * 250)
            case "PPS", "EPR_AVS":
                voltage = ((raw >> 9) & 4095) * (supply.type == "PPS" ? 20 : 25)
                current = (raw & 127) * 50
            default: break
            }
            if let voltage { event.fields["voltageMV"] = String(voltage); event.value += " \(voltage) mV" }
            if let current { event.fields["operatingCurrentMA"] = String(current); event.value += " \(current) mA" }
            if let voltage, let current { event.fields["operatingPowerMW"] = String(voltage * current / 1000) }
        }
    }

    struct Negotiation {
        var offers = [Supply](), pending: Request?
        var sources = 0, requests = 0, completed = 0

        // This state is maintained even for messages outside the output
        // page. Only ordinary SOP exchanges can establish a power contract.
        mutating func process(_ packet: Packet, event: inout LogicEvent, detailed: Bool) {
            if packet.sop == "Hard_Reset" { offers.removeAll(); pending = nil; return }
            guard packet.sop == "SOP" else { return }
            guard packet.errors.isEmpty else {
                pending = nil
                if packet.message == "Source_Capabilities" { offers.removeAll() }
                return
            }
            switch packet.message {
            case "Source_Capabilities":
                let list = packet.objects.map { Supply(raw: $0) }
                if detailed {
                    for (i, pdo) in list.enumerated() { event.fields["pdo\(i + 1)"] = pdo.summary }
                    event.value += " (\(list.count) PDO)"
                }
                if packet.source {
                    sources += 1
                    offers = list
                    pending = nil
                }
            case "Request", "EPR_Request":
                let request = Request(packet.objects, offers: offers)
                if detailed { request.describe(&event, stage: "requested") }
                if !packet.source {
                    requests += 1
                    pending = request
                }
            case "Accept" where packet.source:
                pending?.accepted = true
                if detailed { pending?.describe(&event, stage: "accepted") }
            case "PS_RDY" where packet.source:
                if let request = pending, request.accepted {
                    completed += 1
                    if detailed { request.describe(&event, stage: "ready") }
                }
                pending = nil
            case "Reject", "Wait", "Not_Supported":
                if detailed { pending?.describe(&event, stage: packet.message) }
                pending = nil
            case "Soft_Reset", "PR_Swap", "FR_Swap":
                offers.removeAll()
                pending = nil
            case "GoodCRC": break
            default: pending = nil
            }
        }
    }
}
