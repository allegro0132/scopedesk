import Foundation

extension LogicDecode {
    static func serial(_ data: LogicSignal, options: LogicOptions, offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard [.uart, .rs232, .lin].contains(options.bus), data.rateHz.isFinite, data.rateHz > 0,
              (1...Waveform.maxSamples).contains(data.count), data.bits.allSatisfy({ $0 <= 1 }),
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid serial input or page settings."))
        }
        let lin = options.bus == .lin
        guard lin || ((5...8).contains(options.dataBits) && (1...2).contains(options.stopBits)) else {
            throw ScopeError(L("Serial decoding supports 5 to 8 data bits and 1 or 2 stop bits."))
        }
        let line = SerialLine(data, options)
        var out = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        out.details = ["format": line.format, "idle": line.inverted ? "low" : "high"]
        if let baud = options.baud {
            guard baud.isFinite, baud > 0, (data.rateHz / baud).isFinite, data.rateHz / baud >= 4 else {
                throw ScopeError(L("The baud rate must be positive and allow at least 4 samples per bit."))
            }
            out.baud = baud
            out.details["baudSource"] = "specified"
        } else if let period = lin ? line.syncPeriod() : nil {
            out.baud = line.baud(period)
            out.details["baudSource"] = "sync"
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
        // A nominal bit longer than the entire capture can only give a
        // partial event. Bound the conversion of bit offsets to Int.
        var reader = SerialReader(line, period: min(period, Double(data.count) + 1))
        if lin { reader.linFrames(&out) }
        else { reader.uartBytes(&out) }
        out.details["ignoredGlitches"] = String(reader.glitches)
        out.details["offGridEdges"] = String(reader.offGrid)
        return out
    }
}

// Shared sampling primitives for UART, LIN and asynchronous industrial buses.
struct SerialLine {
    let signal: LogicSignal
    let inverted: Bool
    let bits: Int
    let parity: LogicParity
    let stops: Int
    let lin: Bool
    var length: Int { 1 + bits + (parity == .none ? 0 : 1) + stops }
    var format: String { "\(bits)" + (parity == .none ? "N" : parity == .even ? "E" : "O") + "\(stops)" }
    var firstFall: Int { high(0) ? 0 : -1 }

    init(_ data: LogicSignal, _ options: LogicOptions) {
        signal = data
        lin = options.bus == .lin
        inverted = options.bus == .rs232
        bits = lin ? 8 : options.dataBits
        parity = lin ? .none : options.parity
        stops = lin ? 1 : options.stopBits
    }

    func high(_ index: Int) -> Bool { signal[index] != inverted }

    /// Recognize a break followed by the ten alternating edges of 0x55.
    /// The ninth interval ends at the stop bit. The next byte may be delayed.
    func syncPeriod() -> Double? {
        let e = signal.edges
        var found = [Double]()
        for i in stride(from: firstFall + 2, to: e.count - 9, by: 2) {
            let low = e[i - 1] - (i == 1 ? 0 : e[i - 2])
            if low < 42 { continue }
            let p = Double(e[i + 9] - e[i]) / 9
            guard p >= 4, Double(low) >= p * 10.5, Double(e[i] - e[i - 1]) >= 0.45 * p else { continue }
            if (1...8).allSatisfy({ abs(Double(e[i + $0] - e[i]) - Double($0) * p) <= max(1.2, 0.15 * p) }) {
                found.append(p)
                if found.count == 32 { break }
            }
        }
        return found.isEmpty ? nil : found.sorted()[found.count / 2]
    }

    /// Fit run lengths to integer bit counts. Use bounded groups of adjacent
    /// edges across the recording so pulse noise and long idle gaps don't set
    /// the clock. Valid stops/parity distinguish many harmonic candidates.
    func edgePeriod() -> Double? {
        let edges = signal.edges
        let n = edges.count - 1
        guard n >= 2 else { return nil }
        var spans = [Double]()
        for i in 0..<min(2048, n) {
            let k = n <= 2048 ? i : (i / 64) * (n - 64) / 31 + i % 64
            spans.append(Double(edges[k + 1] - edges[k]))
        }
        spans.sort()
        var guesses = [Double]()
        for percentile in [0, 8, 20, 45, 70] {
            let interval = spans[(spans.count - 1) * percentile / 100]
            for divisor in 1...length {
                let estimate = interval / Double(divisor)
                if estimate < 4 { break }
                if !guesses.contains(where: { abs($0 - estimate) < 0.01 * estimate }) { guesses.append(estimate) }
            }
        }
        var best: (score: Double, period: Double)?
        for initial in guesses {
            var p = initial
            var matched = 0, singles = 0
            for _ in 0..<3 {
                var sum = 0.0, weight = 0.0
                matched = 0
                singles = 0
                let tolerance = max(1.05, 0.16 * p)
                for width in spans {
                    let multiple = (width / p).rounded()
                    guard multiple >= 1, multiple <= 13, abs(width - multiple * p) <= tolerance else { continue }
                    sum += width * multiple
                    weight += multiple * multiple
                    matched += 1
                    if multiple == 1 { singles += 1 }
                }
                if weight > 0 { p = max(4, sum / weight) }
            }
            guard matched * 2 >= spans.count else { continue }
            var probe = SerialReader(self, period: p, edgeLimit: 2048)
            var good = 0, seen = 0
            while seen < 64, let word = probe.next() {
                if word.kind == .partial { break }
                if word.kind == .byte && !word.framing && !word.parityError { good += 1 }
                seen += 1
            }
            let timing = Double(matched) / Double(spans.count)
            let valid = Double(good) / Double(max(1, seen))
            let score = 0.55 * timing + 0.25 * valid + 0.20 * Double(singles) / Double(matched)
            if score > (best?.score ?? 0) { best = (score, p) }
        }
        return best?.period
    }

    func baud(_ period: Double) -> Double {
        let inferred = signal.rateHz / period
        // Snap within the edge quantization uncertainty only. A nonstandard
        // rate remains measurable without requiring a table entry.
        let rates: [Double] = [300, 600, 1200, 2400, 4800, 9600, 10400, 14400, 19200, 20000, 28800,
                               31250, 38400, 57600, 76800, 115200, 230400, 250000, 460800, 500000,
                               921600, 1_000_000, 1_500_000, 2_000_000, 3_000_000]
        return rates.first { signal.rateHz / $0 >= 4 &&
            abs($0 / inferred - 1) <= min(0.008, 0.6 / period) } ?? inferred
    }
}

struct SerialWord {
    enum Kind { case byte, lineBreak, partial }
    let first: Int
    let end: Int
    let kind: Kind
    var value = 0
    var parityBit: Int?
    var parityError = false
    var framing = false
    var count: Int { end - first }
}

struct SerialReader {
    let line: SerialLine
    let period: Double
    let edgeLimit: Int
    private var cursor: Int
    private(set) var glitches = 0
    private(set) var offGrid = 0
    private var transitions = 0

    init(_ line: SerialLine, period: Double, edgeLimit: Int = .max) {
        self.line = line
        self.period = period
        self.edgeLimit = min(line.signal.edges.count, edgeLimit)
        cursor = line.firstFall
    }

    private func bit(_ first: Int, _ index: Int) -> Int {
        let center = first + Int((Double(index) + 0.5) * period)
        let spread = max(1, Int(0.125 * period))
        let a = line.high(center - spread), b = line.high(center)
        if a == b { return a ? 1 : 0 }
        return line.high(min(center + spread, line.signal.count - 1)) ? 1 : 0
    }

    /// Cursor always points at a falling edge in logical polarity. Re-sync at
    /// each start and sample with a three-point majority at the bit center.
    mutating func next() -> SerialWord? {
        let e = line.signal.edges, n = line.signal.count
        let length = Double(line.length)
        let breakWidth = (line.lin ? 11 : length) * period - max(1, 0.08 * period)
        while cursor < edgeLimit {
            let edge = cursor
            cursor += 2
            let start = edge < 0 ? 0 : e[edge]
            let rise = edge + 1 < e.count ? e[edge + 1] : n
            if Double(rise - start) >= breakWidth {
                return SerialWord(first: start, end: rise, kind: .lineBreak)
            }
            if rise < n && Double(rise - start) < period * 0.5 {
                glitches += 1
                continue
            }
            let lastCenter = start + Int((length - 0.5) * period)
            let nominal = start + Int((length * period).rounded())
            while cursor < edgeLimit, e[cursor] <= lastCenter {
                let stop = cursor + 1 < e.count ? e[cursor + 1] : n
                if Double(stop - e[cursor]) >= breakWidth { break }
                cursor += 2
            }
            let boundary = cursor < edgeLimit ? e[cursor] : n
            if lastCenter >= boundary || (boundary == n && nominal > n + 1) {
                return SerialWord(first: start, end: boundary, kind: .partial)
            }
            let end = abs(boundary - nominal) <= 1 ? boundary : min(boundary, nominal)
            var word = SerialWord(first: start, end: end, kind: .byte)
            for i in 0..<line.bits { word.value |= bit(start, i + 1) << i }
            if line.parity != .none {
                let observed = bit(start, line.bits + 1)
                word.parityBit = observed
                word.parityError = (word.value.nonzeroBitCount + observed) % 2 != (line.parity == .odd ? 1 : 0)
            }
            for i in (line.length - line.stops)..<line.length where bit(start, i) == 0 { word.framing = true }
            for i in (edge + 1)..<min(cursor, edgeLimit) where e[i] < end {
                transitions += 1
                let x = Double(e[i] - start) / period
                if abs(x - x.rounded()) > max(1.05 / period, 0.15) { offGrid += 1 }
            }
            return word
        }
        return nil
    }

    var quality: Double {
        let issues = Double(offGrid + glitches)
        let total = Double(max(1, transitions + glitches))
        return pow(max(0, 1 - issues / total), 2)
    }

    mutating func uartBytes(_ out: inout LogicOutput) {
        var valid = 0, breaks = 0, parity = 0, framing = 0, clipped = 0
        var distinct = Set<Int>()
        var syncAfterBreak = false, afterBreak = false
        while let word = next() {
            let visible = out.wantsEvent
            var event = LogicEvent(first: word.first, count: word.count, kind: "byte", value: "")
            switch word.kind {
            case .byte:
                if word.framing { event.errors.append("framing"); framing += 1 }
                if word.parityError { event.errors.append("parity"); parity += 1 }
                if event.errors.isEmpty {
                    valid += 1
                    distinct.insert(word.value)
                    if afterBreak && word.value == 0x55 { syncAfterBreak = true }
                }
                if visible {
                    event.bytes = [word.value]
                    event.value = serialHex(word.value)
                    if let observed = word.parityBit { event.fields["parityBit"] = String(observed) }
                    if (32...126).contains(word.value) {
                        let ascii = String(UnicodeScalar(UInt8(word.value)))
                        event.fields["ascii"] = ascii
                        event.value += "  " + ascii
                    }
                }
            case .lineBreak:
                event.kind = "break"
                event.value = "BREAK"
                if visible { event.fields["bits"] = String(Double(word.count) / period) }
                breaks += 1
            case .partial:
                event.kind = "truncated"
                event.value = "Incomplete"
                event.errors = ["truncated"]
                clipped += 1
            }
            if word.first == 0 { event.fields["startObserved"] = "false" }
            afterBreak = word.kind == .lineBreak
            out.append(event)
        }
        out.details["validBytes"] = String(valid)
        out.details["breaks"] = String(breaks)
        out.details["truncated"] = String(clipped)
        out.details["parityErrors"] = String(parity)
        out.details["framingErrors"] = String(framing)
        let evidence = min(1, Double(valid) / 4)
        let fraction = Double(valid) / Double(max(1, out.total))
        out.confidence = 0.98 * evidence * fraction * fraction * quality
        if !line.high(0) && !line.high(line.signal.count - 1) { out.confidence *= 0.7 }
        if distinct.count == 1 && out.details["baudSource"] != "specified" {
            // A pure clock is indistinguishable from a train of 0x55 bytes.
            out.details["ambiguity"] = "repeatedSymbol"
            out.confidence = min(0.45, out.confidence)
        }
        if syncAfterBreak { out.confidence *= 0.4 }
        if out.total == 0 { out.details["reason"] = "noStart" }
    }
}

func serialHex(_ byte: Int) -> String { String(format: "0x%02X", byte) }

private struct LINPacket {
    let start: SerialWord
    var words = [SerialWord]()
    var excess = false

    mutating func add(_ word: SerialWord) {
        // Sync, PID, at most eight data bytes, and checksum. Avoid retaining
        // the rest of a malformed recording that contains only one break.
        if words.count < 11 { words.append(word) }
        else { excess = true }
    }

    private func checksum(_ payload: [Int], initial: Int = 0) -> Int {
        var sum = initial
        for byte in payload {
            sum += byte
            if sum > 255 { sum -= 255 }
        }
        return 255 - sum
    }

    func event(period: Double) -> LogicEvent {
        let end = words.last?.end ?? start.end
        var result = LogicEvent(first: start.first, count: end - start.first, kind: "frame", value: "LIN")
        result.fields["breakBits"] = String(Double(start.count) / period)
        if start.first == 0 { result.fields["startObserved"] = "false" }
        let tolerance = max(1.5, 0.15 * period)
        if Double(start.count) + tolerance < 13 * period { result.errors.append("shortBreak") }
        if let sync = words.first {
            let gap = sync.first - start.end
            result.fields["delimiterBits"] = String(Double(gap) / period)
            if Double(gap) + tolerance < period { result.errors.append("delimiter") }
        }
        if words.contains(where: \.framing) { result.errors.append("framing") }
        if excess { result.errors.append("length") }
        let received = words.prefix { $0.kind == .byte }.map(\.value)
        let partial = received.count != words.count
        if partial || received.count < 4 { result.errors.append("truncated") }
        guard let sync = received.first else { return result }
        result.fields["sync"] = serialHex(sync)
        if sync != 0x55 { result.errors.append("sync") }
        guard received.count >= 2 else { return result }
        let pid = received[1], id = pid & 0x3f
        let p0 = (id & 0x17).nonzeroBitCount & 1
        let p1 = 1 ^ ((id & 0x3a).nonzeroBitCount & 1)
        let expected = id | (p0 << 6) | (p1 << 7)
        result.fields["id"] = serialHex(id)
        result.fields["pid"] = serialHex(pid)
        result.value = "ID " + serialHex(id)
        if pid != expected {
            result.errors.append("pidParity")
            result.fields["expectedPID"] = serialHex(expected)
        }
        if id >= 62 { result.errors.append("reservedId") }
        let diagnostic = id == 60 || id == 61
        if diagnostic { result.fields["diagnostic"] = id == 60 ? "request" : "response" }
        guard !partial, !excess, received.count >= 4, let actual = received.last else {
            result.bytes = Array(received.dropFirst(2).prefix(8))
            return result
        }
        result.bytes = Array(received.dropFirst(2).dropLast())
        if diagnostic && result.bytes.count != 8 { result.errors.append("diagnosticLength") }
        result.fields["checksum"] = serialHex(actual)
        let classic = checksum(result.bytes)
        let enhanced = checksum(result.bytes, initial: pid)
        if actual == classic { result.fields["checksumModel"] = "classic" }
        else if !diagnostic && actual == enhanced { result.fields["checksumModel"] = "enhanced" }
        else {
            result.errors.append("checksum")
            result.fields["checksumModel"] = "invalid"
            result.fields["expectedClassic"] = serialHex(classic)
            if !diagnostic { result.fields["expectedEnhanced"] = serialHex(enhanced) }
        }
        result.value += "  " + result.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
        return result
    }
}

private extension SerialReader {
    mutating func linFrames(_ out: inout LogicOutput) {
        // The PID does not encode the payload length. A new break or the end
        // of the capture bounds each candidate response. Check the last byte
        // once, without searching for a shorter prefix with a valid checksum.
        var packet: LINPacket?
        while let word = next() {
            if word.kind == .lineBreak {
                if let packet { out.append(packet.event(period: period)) }
                packet = LINPacket(start: word)
            } else { packet?.add(word) }
        }
        if let packet { out.append(packet.event(period: period)) }
        guard out.total > 0 else {
            out.details["reason"] = "noBreak"
            return
        }
        let valid = out.total - out.errorCount
        out.details["validFrames"] = String(valid)
        out.details["lengthSource"] = "observed"
        out.confidence = 0.995 * quality * Double(valid) / Double(out.total)
    }
}

extension LogicDecode {
    /// Offline examples use absolute bit boundaries. Rounding a single
    /// samples-per-bit value and repeating it would accumulate clock error.
    static func serialExample(_ bus: LogicBus) -> [String: [UInt8]] {
        let period = 10_000_000.0 / (bus == .lin ? 19_200 : 115_200)
        var signal = [UInt8]()
        var ticks = 0
        func append(_ bit: UInt8, _ length: Int = 1) {
            ticks += length
            let stop = Int((Double(ticks) * period).rounded())
            let value = bus == .rs232 ? 1 - bit : bit
            signal.append(contentsOf: repeatElement(value, count: stop - signal.count))
        }
        func send(_ byte: UInt8) {
            append(0)
            for i in 0..<8 { append((byte >> i) & 1) }
            append(1)
        }
        append(1, 3)
        switch bus {
        case .uart, .rs232:
            let text = bus == .uart ? "ScopeDesk UART\r\n" : "ScopeDesk RS232\r\n"
            for byte in text.utf8 { send(byte) }
        case .lin:
            let packets: [[UInt8]] = [
                [0x55, 0x92, 0x34, 0x56, 0x78, 0x9a, 0xcf],
                [0x55, 0xb1, 0x4a, 0x55, 0x93, 0xe5, 0xe6]
            ]
            for bytes in packets {
                append(0, 14)
                append(1, 2)
                for byte in bytes { send(byte) }
                append(1, 8)
            }
        default:
            return [:]
        }
        append(1, 3)
        return ["A0": signal]
    }
}
