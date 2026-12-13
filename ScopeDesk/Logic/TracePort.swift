import Foundation

extension LogicDecode {
    static func tracePort(_ data: LogicSignal, options: LogicOptions, offset: Int, limit: Int,
                          consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .swo, (1...Waveform.maxSamples).contains(data.count),
              data.bits.allSatisfy({ $0 <= 1 }), data.rateHz.isFinite, data.rateHz > 0,
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid SWO signal, sample rate, or page settings."))
        }
        let manchester = options.swoEncoding == .manchester
        let minimum = manchester ? 8.0 : 4.0
        let line = SerialLine(data, LogicOptions(bus: .uart))
        var out = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        out.details = ["encoding": options.swoEncoding.rawValue, "format": manchester ? "Manchester" : "8N1",
                       "idle": manchester ? "low" : "high", "protocol": "SWO ITM"]
        if let baud = options.baud {
            guard baud.isFinite, baud > 0, (data.rateHz / baud).isFinite, data.rateHz / baud >= minimum else {
                throw ScopeError(L("The SWO rate must be positive and allow at least {0} samples per data bit.", Int(minimum)))
            }
            out.baud = baud
            out.details["baudSource"] = "specified"
        } else if !manchester, let period = itmSyncPeriod(line) {
            out.baud = line.baud(period)
            out.details["baudSource"] = "sync"
        } else if let period = manchester ? ManchesterSWO.period(data) : line.edgePeriod() {
            let snapped = line.baud(period)
            out.baud = data.rateHz / snapped >= minimum ? snapped : data.rateHz / period
            out.details["baudSource"] = "edges"
        }
        guard !data.edges.isEmpty, let baud = out.baud, baud > 0 else {
            out.details["reason"] = data.edges.isEmpty ? "noTransitions" : "baudUnknown"
            return out
        }
        let period = max(minimum, min(data.rateHz / baud, Double(data.count) + 1))
        out.details["samplesPerBit"] = String(data.rateHz / baud)
        var packets = ITMStream(output: out)
        if manchester {
            var reader = ManchesterSWO(data: data, half: period / 2)
            reader.decode(into: &packets)
            packets.output.details["groups"] = String(reader.groups)
            return packets.finish(quality: reader.quality)
        }
        var reader = SerialReader(line, period: period)
        while let word = reader.next() {
            if word.kind == .byte && !word.framing { packets.byte(word) }
            else {
                let reason = word.kind == .lineBreak ? "break" : word.kind == .partial ? "truncated" : "framing"
                packets.fault(word.first, word.end, reason)
            }
        }
        packets.output.details["ignoredGlitches"] = String(reader.glitches)
        packets.output.details["offGridEdges"] = String(reader.offGrid)
        return packets.finish(quality: reader.quality)
    }

    /// Five adjacent zero characters have a 9:1 low/high ratio. Their
    /// aggregate duration resolves fractional clocks more accurately than
    /// individual short run lengths, especially near four samples per bit.
    private static func itmSyncPeriod(_ line: SerialLine) -> Double? {
        let e = line.signal.edges
        for i in stride(from: line.firstFall, to: e.count - 11, by: 2) {
            let start = i < 0 ? 0 : e[i]
            let width = Double(e[i + 10] - start) / 50
            guard width >= 4, abs(Double(e[i + 11] - e[i + 10]) - 8 * width) <= 1.25 else { continue }
            if (0..<5).allSatisfy({ j in
                let edge = i + j * 2, first = edge < 0 ? 0 : e[edge]
                return abs(Double(e[edge + 1] - first) - 9 * width) <= 1.25 &&
                    abs(Double(e[edge + 2] - e[edge + 1]) - width) <= 1.1
            }) { return width }
        }
        return nil
    }
}

private struct ITMPacket {
    enum Form: String {
        case stimulus, hardware, overflow, localTimestamp, globalTimestamp, `extension`, reserved
    }
    let first: Int
    let header: Int
    let form: Form
    var end: Int
    var payload = [Int]()
    var size: Int { [0, 1, 2, 4][header & 3] }
    var maximum: Int { header == 0xb4 ? 6 : 4 }
    var complete: Bool {
        if size > 0 { return payload.count == size }
        if form == .reserved || header < 0x80 { return true }
        return payload.count == maximum || payload.last.map { $0 < 0x80 } == true
    }
    var sourceID: Int { header >> 3 }
    var littleEndian: Int { payload.reversed().reduce(0) { ($0 << 8) | $1 } }
    var compressed: Int { payload.reversed().reduce(0) { ($0 << 7) | ($1 & 0x7f) } }

    init(_ word: SerialWord) {
        first = word.first
        end = word.end
        header = word.value
        if header & 3 != 0 { form = header & 4 == 0 ? .stimulus : .hardware }
        else if header == 0x70 { form = .overflow }
        else if header == 0x94 || header == 0xb4 { form = .globalTimestamp }
        else if header & 8 != 0 { form = .extension }
        else if header & 15 == 0 && ((0x10...0x60).contains(header) || header >= 0xc0) { form = .localTimestamp }
        else { form = .reserved }
    }

    func diagnostic() -> String? {
        if form == .reserved { return "reservedHeader" }
        if size == 0 && form != .extension && (payload.last ?? 0) >= 0x80 { return "continuation" }
        if header == 0xb4 {
            if payload.count == 4 { return payload[3] <= 1 ? nil : "globalBits" }
            if payload.count == 6 { return payload[5] <= 7 ? nil : "globalBits" }
            return "globalLength"
        }
        if form == .hardware {
            switch sourceID {
            case 0: if size != 1 || payload[0] & 0xc0 != 0 { return "eventCounter" }
            case 1: if size != 2 || payload[1] & 0xce != 0 || payload[1] & 0x30 == 0 { return "exception" }
            case 2: if !(size == 4 || size == 1 && payload[0] == 0) { return "pcSample" }
            case 8...15: if size != (sourceID & 1 == 0 ? 4 : 2) { return "dataAddress" }
            case 16...23: break
            default: return "reservedSource"
            }
        }
        return nil
    }
}

private extension ITMPacket {
    var hex: String { "0x" + String(format: "%0*llX", 2 * size, UInt64(littleEndian)) }

    func stimulus(_ port: Int, text: Bool, into event: inout LogicEvent) {
        event.fields["port"] = String(port)
        event.fields["value"] = hex
        event.value = "P\(port) · " + hex
        if text {
            let value = String(decoding: payload.map(UInt8.init), as: UTF8.self)
            event.fields["text"] = value
            event.value = "P\(port) · " + value.replacingOccurrences(of: "\r", with: "\\r")
                .replacingOccurrences(of: "\n", with: "\\n").replacingOccurrences(of: "\t", with: "\\t")
        }
    }

    func hardware(into event: inout LogicEvent) {
        event.fields["sourceID"] = String(sourceID)
        event.fields["value"] = hex
        let label: String
        switch sourceID {
        case 0:
            label = "counter"
            let flags = ["CPI", "EXC", "SLEEP", "LSU", "FOLD", "CYC"]
            event.fields["counters"] = flags.indices.filter { payload[0] & (1 << $0) != 0 }
                .map { flags[$0] }.joined(separator: ",")
        case 1:
            label = "exception"
            event.fields["exception"] = String(littleEndian & 0x1ff)
            event.fields["action"] = ["reserved", "enter", "exit", "return"][(payload[1] >> 4) & 3]
        case 2:
            label = size == 4 ? "pcSample" : "sleep"
        case 8...15:
            label = sourceID & 1 == 0 ? "pc" : "addressLow"
        default:
            label = sourceID & 1 == 0 ? "read" : "write"
        }
        if sourceID >= 8 { event.fields["comparator"] = String((sourceID >> 1) & 3) }
        event.fields["type"] = label
        event.value = "DWT " + label + " " + hex
    }

    func extensionFields(into event: inout LogicEvent) {
        let low = (header >> 4) & 7
        if header & 0x84 == 0 {
            event.fields["page"] = String(low)
            event.value = "PAGE \(low)"
        } else {
            // Only the last byte of a five-byte extension uses all eight bits.
            let top = payload.count == 4 ? (payload[3] & 0x80) << 24 : 0
            event.fields["source"] = String((header >> 2) & 1)
            event.fields["extension"] = String(top | (compressed << 3) | low)
            event.value = "EXT"
        }
    }

    func timestamp(into event: inout LogicEvent) {
        if form == .localTimestamp {
            let ticks = payload.isEmpty ? header >> 4 : compressed
            let tc = payload.isEmpty ? 0 : (header >> 4) & 3
            event.fields["format"] = payload.isEmpty ? "LTS2" : "LTS1"
            event.fields["deltaTicks"] = String(ticks)
            event.fields["tc"] = String(tc)
            event.value = "Δ \(ticks) ticks"
        } else if header == 0x94 {
            let value = compressed & 0x03ff_ffff
            event.fields["format"] = "GTS1"
            event.fields["lowBits"] = String(value)
            event.fields["bitCount"] = String(min(26, payload.count * 7))
            event.fields["clockChanged"] = String(compressed & (1 << 26) != 0)
            event.fields["wrap"] = String(compressed & (1 << 27) != 0)
            event.value = "GTS1 \(value)"
        } else {
            event.fields["format"] = "GTS2"
            event.fields["highBits"] = String(compressed)
            event.fields["timestampWidth"] = payload.count == 4 ? "48" : "64"
            event.value = "GTS2 \(compressed)"
        }
    }
}

private struct ITMStream {
    var output: LogicOutput
    private var pending: ITMPacket?
    private var zeroCount = 0, lastZeroEnd = 0
    private var zeros = [SerialWord]()
    private var page = 0
    private var synced = false
    private var syncs = 0, overflows = 0, stimuli = 0, hardware = 0, timestamps = 0
    private var textCount = 0, textBytes = 0, binaryBytes = 0, textPreview = [UInt8]()
    private var ports = Set<Int>()

    init(output: LogicOutput) { self.output = output }

    mutating func byte(_ word: SerialWord) {
        // Look ahead through a zero run before consuming possible payload.
        // A pending source packet needs at most 4 bytes, then the fifth
        // stored start is enough to locate a sync of arbitrary length.
        if word.value == 0 {
            if zeros.count < 5 { zeros.append(word) }
            zeroCount += 1
            lastZeroEnd = word.end
            return
        }
        if zeroCount > 0, flushZeros(terminator: word.value == 0x80 ? word : nil) { return }
        accept(word)
    }

    @discardableResult
    private mutating func flushZeros(terminator: SerialWord? = nil, eof: Bool = false) -> Bool {
        guard zeroCount > 0 else { return false }
        defer { zeroCount = 0; zeros.removeAll(keepingCapacity: true) }
        let sync = terminator != nil && zeroCount >= 5
        var consumed = 0
        while pending != nil && consumed < zeroCount - (sync ? 5 : 0) {
            let word = zeros[consumed]
            accept(word)
            consumed += 1
        }
        if consumed == zeroCount { return false }
        truncate()
        let first = zeros[consumed].first
        let end = terminator?.end ?? lastZeroEnd
        var item = LogicEvent(first: first, count: end - first, kind: "sync", value: sync ? "SYNC" : "SYNC ?")
        if output.wantsEvent { item.fields["zeroBytes"] = String(zeroCount - consumed) }
        if sync { syncs += 1 }
        else { item.errors.append(eof ? "truncated" : "badSync") }
        page = 0
        synced = sync
        output.append(item)
        return terminator != nil
    }

    private mutating func truncate() {
        guard let p = pending else { return }
        pending = nil
        var event = LogicEvent(first: p.first, count: p.end - p.first, kind: "partial", value: "ITM · Incomplete",
                               errors: ["truncated"])
        if output.wantsEvent {
            event.fields = ["header": serialHex(p.header), "packet": p.form.rawValue]
            event.bytes = p.payload
        }
        output.append(event)
    }

    mutating func fault(_ first: Int, _ end: Int, _ reason: String) {
        flushZeros()
        truncate()
        output.append(LogicEvent(first: first, count: end - first, kind: "transport", value: "SWO · " + reason,
                                 errors: [reason]))
        synced = false
        page = 0
    }

    private mutating func accept(_ word: SerialWord) {
        if pending == nil { pending = ITMPacket(word) }
        else {
            pending?.end = word.end
            pending?.payload.append(word.value)
        }
        guard let p = pending, p.complete else { return }
        pending = nil
        let visible = output.wantsEvent
        var event = LogicEvent(first: p.first, count: p.end - p.first, kind: p.form.rawValue, value: "")
        if visible {
            event.fields = ["header": serialHex(p.header), "synchronized": String(synced)]
            event.bytes = p.payload
            event.value = serialHex(p.header)
        }
        if let reason = p.diagnostic() {
            event.errors.append(reason)
            synced = false
        } else {
            switch p.form {
            case .stimulus:
                stimuli += 1
                let port = page * 32 + p.sourceID
                ports.insert(port)
                let text = p.payload.allSatisfy { (32...126).contains($0) || $0 == 9 || $0 == 10 || $0 == 13 }
                if port == 0 {
                    if text {
                        textCount += 1
                        textBytes += p.payload.count
                        for b in p.payload where textPreview.count < 256 { textPreview.append(UInt8(b)) }
                    } else {
                        binaryBytes += p.payload.count
                    }
                }
                if visible { p.stimulus(port, text: text, into: &event) }
            case .hardware:
                hardware += 1
                if visible { p.hardware(into: &event) }
            case .extension:
                if p.header & 0x84 == 0 { page = (p.header >> 4) & 7 }
                if visible { p.extensionFields(into: &event) }
            case .localTimestamp, .globalTimestamp:
                timestamps += 1
                if visible { p.timestamp(into: &event) }
            case .overflow:
                overflows += 1
                event.errors.append("overflow")
                event.value = "ITM · Overflow"
            case .reserved: break
            }
        }
        output.append(event)
    }

    mutating func finish(quality: Double) -> LogicOutput {
        flushZeros(eof: true)
        truncate()
        output.details["syncs"] = String(syncs)
        output.details["overflows"] = String(overflows)
        output.details["stimulusPackets"] = String(stimuli)
        output.details["hardwarePackets"] = String(hardware)
        output.details["timestamps"] = String(timestamps)
        output.details["ports"] = ports.sorted().map(String.init).joined(separator: ",")
        if !textPreview.isEmpty {
            output.details["text0"] = String(decoding: textPreview, as: UTF8.self)
            output.details["text0Bytes"] = String(textBytes)
            output.details["text0Truncated"] = String(textBytes > textPreview.count)
        }
        if binaryBytes > 0 { output.details["binary0Bytes"] = String(binaryBytes) }
        if output.total == 0 { output.details["reason"] = "noPackets" }
        let fraction = Double(output.total - output.errorCount) / Double(max(1, output.total))
        let score = syncs > 0 ? 1.0 : textCount >= 4 && textCount == stimuli ? 0.985 : 0.32
        let evidence = min(1, Double(stimuli + hardware) / 2)
        output.confidence = score * quality * evidence * fraction * fraction
        return output
    }
}

extension LogicDecode {
    /// Unformatted single-source ITM on NRZ SWO, 1 Mbit/s at 10 MS/s.
    static func tracePortExample() -> [String: [UInt8]] {
        var wire: [UInt8] = [0, 0, 0, 0, 0, 0x80]
        for byte in "ScopeDesk SWO\r\n".utf8 { wire.append(1); wire.append(byte) }
        wire += [0x30, 0x12, 0x34, 0x12, 0x0e, 0x0f, 0x10, 0xc0, 0xc9, 0x01]
        var data = [UInt8](repeating: 1, count: 30)
        for byte in wire {
            data.append(contentsOf: repeatElement(0, count: 10))
            for k in 0..<8 { data.append(contentsOf: repeatElement((byte >> k) & 1, count: 10)) }
            data.append(contentsOf: repeatElement(1, count: 10))
        }
        data.append(contentsOf: repeatElement(1, count: 30))
        return ["A0": data]
    }
}

/// SWO Manchester idles low. A group is a HIGH-LOW start, 1...8 LSB-first
/// bytes and a LOW-LOW stop. Resynchronize on each mandatory midpoint edge.
private struct ManchesterSWO {
    let data: LogicSignal
    let half: Double
    var groups = 0
    var invalid = 0
    var quality: Double { Double(groups) / Double(max(1, groups + invalid)) }

    static func period(_ signal: LogicSignal) -> Double? {
        let e = signal.edges
        guard e.count > 5 else { return nil }
        let n = min(2048, e.count - 1)
        let lengths = (0..<n).map { k -> Double in
            let i = k * (e.count - 1) / n
            return Double(e[i + 1] - e[i])
        }.sorted()
        var best: (score: Double, width: Double)?
        // Interior edge distances are one or two half-bit intervals. Idle
        // runs between groups are unbounded and excluded from the fit.
        for quantile in [0, 10, 30, 50, 70] {
            for divisor in [1.0, 2.0] {
                var width = lengths[n * quantile / 100] / divisor
                guard width >= 4 else { continue }
                var score = 0.0
                for _ in 0..<3 {
                    var sum = 0.0, norm = 0.0
                    score = 0
                    for length in lengths {
                        let k = (length / width).rounded()
                        if (k == 1 || k == 2) && abs(length - k * width) <= max(1.05, 0.2 * width) {
                            sum += k * length
                            norm += k * k
                            score += k == 1 ? 1 : 0.85
                        }
                    }
                    if norm > 0 { width = max(4, sum / norm) }
                }
                if score > (best?.score ?? Double(n) * 0.60) { best = (score, width) }
            }
        }
        return best.map { 2 * $0.width }
    }

    mutating func decode(into stream: inout ITMStream) {
        let edges = data.edges, n = data.count
        var i = data[0] ? -1 : 0
        var earliest = 0
        let tolerance = max(1.05, half * 0.34)
        while i < edges.count {
            let start = i < 0 ? 0 : edges[i]
            let edge = i
            i += 2
            guard start >= earliest else { continue }
            if edge > 0 && Double(start - edges[edge - 1]) + 1 < 2 * half { continue }
            var middle = edge + 1
            var begin = Double(start)
            var group = [SerialWord]()
            var failure: String?
            var first = start, value = 0
            // Start, eight bytes, and stop. No unbounded search for an end
            // inside a malformed group.
            for slot in 0...65 {
                let end = begin + 2 * half
                if end > Double(n) + 1 { failure = "truncated"; begin = Double(n); break }
                let center = begin + half
                while middle < edges.count && Double(edges[middle]) < center - tolerance { middle += 1 }
                let a = data[Int(begin + half * 0.5)], b = data[Int(begin + half * 1.5)]
                if !a && !b && slot > 0 && (slot - 1).isMultiple(of: 8) {
                    if group.isEmpty { failure = "emptyGroup" }
                    begin = end
                    break
                }
                guard a != b, middle < edges.count, abs(Double(edges[middle]) - center) <= tolerance,
                      data[edges[middle]] == b, slot > 0 || a else {
                    failure = "manchester"
                    begin = end
                    break
                }
                if slot == 65 { failure = "missingStop"; begin = end; break }
                let next = Double(edges[middle]) + half
                middle += 1
                if slot > 0 {
                    let bit = (slot - 1) % 8
                    if bit == 0 { first = max(start, Int(begin.rounded())); value = 0 }
                    if a { value |= 1 << bit }
                    if bit == 7 {
                        group.append(SerialWord(first: first, end: min(n, Int(next.rounded())),
                                                kind: .byte, value: value))
                    }
                }
                begin = next
            }
            let end = min(n, Int(begin.rounded()))
            earliest = max(start + 1, end - (failure == nil ? 1 : 0))
            if let failure {
                invalid += 1
                stream.fault(start, end, failure)
            } else {
                groups += 1
                for word in group { stream.byte(word) }
            }
        }
    }
}
