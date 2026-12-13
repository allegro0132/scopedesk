import Foundation

extension LogicDecode {
    /// Classical CAN on an already thresholded RXD trace. Recessive = 1.
    static func can(_ data: LogicSignal, options: LogicOptions, offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .can, (1...Waveform.maxSamples).contains(data.count),
              data.rateHz.isFinite, data.rateHz > 0,
              data.bits.allSatisfy({ $0 <= 1 }), (0...Waveform.maxSamples).contains(offset),
              (0...4096).contains(limit) else { throw ScopeError(L("Invalid CAN input, sample rate, or page range.")) }
        let starts = ClassicCAN.starts(in: data)
        var output = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        output.details["protocol"] = "Classic CAN"
        let baud: Double
        if let manual = options.baud {
            guard ClassicCAN.usable(manual, data) else {
                throw ScopeError(L("Classical CAN requires 1 to 1,000,000 bit/s and 4 to 2,000,000 samples per bit."))
            }
            baud = manual
            output.details["baudSource"] = "specified"
        } else {
            guard let candidate = ClassicCAN.detect(data, starts) else {
                output.details["reason"] = data.edges.isEmpty ? "noTransitions" : "baudUnknown"
                return output
            }
            baud = candidate
        }
        let period = data.rateHz / baud
        output.baud = baud
        let stats = ClassicCAN.scan(data, starts, period, probe: false, output: &output)
        if options.baud == nil { output.details["baudSource"] = stats.verified > 0 ? "crc" : "edges" }
        if data.edges.isEmpty { output.details["reason"] = "noTransitions" }
        output.confidence = stats.confidence
        output.details["samplesPerBit"] = String(period)
        output.details["complete"] = String(stats.complete)
        output.details["crcMatched"] = String(stats.verified)
        output.details["valid"] = String(stats.valid)
        return output
    }

    /// Fixed wire vectors, independent of the decoder. 10 MS/s at 500 kbit/s.
    static func canExample() -> [String: [UInt8]] {
        let idle = String(repeating: "1", count: 16)
        // 0x123, 11 22 00 FF, CRC 0x691F. Includes a stuff bit after the CRC.
        let standard = "000100100011000010000011000100100010000010000111110111110010010001111101011111111"
        // 0x18DAF110, DE AD BE EF, CRC 0x0E92.
        let extended = "01100011011011101111000100010000010001001101111010101101101111100111011110001110100100101011111111"
        let wire = idle + standard + idle + extended + idle
        return ["A0": wire.utf8.flatMap { repeatElement($0 - 48, count: 20) }]
    }
}

enum ClassicCAN {
    static func usable(_ baud: Double, _ data: LogicSignal) -> Bool {
        (1...1_000_000).contains(baud) && (4...Double(Waveform.maxSamples)).contains(data.rateHz / baud)
    }

    /// Return falling edge ordinals, with -1 for a possible SOF at sample
    /// zero. Keep enough candidates to recover even from a damaged EOF
    /// followed by only the three intermission bits at four samples/bit.
    static func starts(in data: LogicSignal) -> [Int] {
        guard !data.edges.isEmpty else { return [] }
        var starts = data[0] ? [] : [-1]
        for i in data.edges.indices {
            let edge = data.edges[i]
            if !data[edge] && (i == 0 || edge - data.edges[i - 1] >= 10) { starts.append(i) }
        }
        return starts
    }

    enum Fault: String, Error {
        case timing, truncated, stuff, unsupportedFD
    }

    struct Reader {
        let data: LogicSignal
        let period: Double
        var cursor: Double
        var nextEdge: Int
        var wireBits = 0, stuffed = 0, crc = 0
        private var previous = -1, run = 0

        init(_ data: LogicSignal, _ period: Double, _ first: Int, _ edge: Int) {
            self.data = data
            self.period = period
            cursor = Double(first)
            nextEdge = edge + 1
        }

        /// Follow the observed edge at each transition to avoid accumulating
        /// rounding errors on non-integer samples/bit. Reject edges deep inside
        /// a bit cell rather than silently sampling past glitches.
        // FD uses the same edge tracking with a different cell duration at
        // BRS, during the data phase and at the CRC delimiter.
        mutating func raw(width: Double? = nil, tolerance: Double? = nil) throws -> Int {
            let width = width ?? period
            let tolerance = tolerance ?? width * 0.30
            var end = cursor + width
            if nextEdge < data.edges.count {
                let edge = Double(data.edges[nextEdge])
                if edge < end - tolerance {
                    cursor = edge
                    throw Fault.timing
                }
                if edge <= end + tolerance {
                    end = edge
                    nextEdge += 1
                }
            } else if end >= Double(data.count) + 1 {
                cursor = Double(data.count)
                throw Fault.truncated
            }
            let bit = Int(data.bits[Int((cursor + end) * 0.5)])
            cursor = end
            wireBits += 1
            return bit
        }

        /// Consume a possible stuff bit immediately, including one following
        /// the final CRC bit. A stuff bit starts a new on-wire run, but is
        /// excluded from both the decoded word and the CRC register.
        mutating func word(_ length: Int, updateCRC: Bool = true) throws -> Int {
            var word = 0
            for _ in 0..<length {
                let bit = try raw()
                word = (word << 1) | bit
                if updateCRC {
                    let feedback = (crc >> 14) ^ bit
                    crc = ((crc << 1) & 0x7fff) ^ (feedback == 1 ? 0x4599 : 0)
                }
                run = previous == bit ? run + 1 : 1
                previous = bit
                if run == 5 {
                    previous = try raw()
                    guard previous != bit else { throw Fault.stuff }
                    run = 1
                    stuffed += 1
                }
            }
            return word
        }
    }

    struct Frame {
        let first: Int
        var end: Int
        var identifier: Int?, extended: Bool?, remote: Bool?, dlc: Int?
        var expected: Int?, received: Int?, ack: Bool?
        var wireBits = 0, stuffed = 0
        var complete = false
        var bytes = [Int](), errors = [String]()
        var verified: Bool { received != nil && received == expected }

        init(_ data: LogicSignal, _ period: Double, _ edge: Int) {
            first = edge < 0 ? 0 : data.edges[edge]
            end = first
            var reader = Reader(data, period, first, edge)
            do {
                try read(&reader)
            } catch let fault as Fault {
                errors.append(fault.rawValue)
            } catch {
                errors.append("invalid")
            }
            wireBits = reader.wireBits
            stuffed = reader.stuffed
            end = max(first + 1, min(data.count, Int(reader.cursor.rounded())))
        }

        private mutating func read(_ r: inout Reader) throws {
            _ = try r.word(1) // dominant SOF
            let base = try r.word(11), rtrOrSRR = try r.word(1)
            let isExtended = try r.word(1) == 1
            extended = isExtended
            if isExtended {
                if rtrOrSRR != 1 { errors.append("srr") }
                identifier = (base << 18) | (try r.word(18))
                remote = try r.word(1) == 1
            } else {
                identifier = base
                remote = rtrOrSRR == 1
            }
            // The FDF position is r0 in base frames and r1 in extended
            // frames. Never interpret FD payload lengths or CRCs as CAN 2.0.
            if try r.word(1) != 0 {
                if remote == false { throw Fault.unsupportedFD }
                errors.append("reserved")
            }
            if isExtended, try r.word(1) != 0 { errors.append("reserved") }
            let code = try r.word(4)
            dlc = code
            if remote == false {
                for _ in 0..<min(code, 8) { bytes.append(try r.word(8)) }
            }
            expected = r.crc
            received = try r.word(15, updateCRC: false)
            if !verified { errors.append("crc") }
            if try r.raw() != 1 { errors.append("crcDelimiter") }
            ack = try r.raw() == 0
            if ack == false { errors.append("noAck") }
            if try r.raw() != 1 { errors.append("ackDelimiter") }
            var eof = 0
            for _ in 0..<7 { eof = (eof << 1) | (try r.raw()) }
            if eof != 0x7f { errors.append("eof") }
            complete = true
        }

        func event(detailed: Bool) -> LogicEvent {
            let kind = complete ? (remote == true ? "remote" : "data") :
                (errors.contains("unsupportedFD") ? "unsupported" : "partial")
            var event = LogicEvent(first: first, count: end - first, kind: kind, value: "",
                                   bytes: bytes, errors: errors)
            guard detailed else { return event }
            var fields = ["wireBits": String(wireBits), "stuffBits": String(stuffed)]
            if let extended { fields["format"] = extended ? "extended" : "standard" }
            if let identifier { fields["id"] = String(format: extended == true ? "0x%08X" : "0x%03X", identifier) }
            if let remote { fields["rtr"] = remote ? "1" : "0" }
            if let dlc { fields["dlc"] = String(dlc) }
            if let expected { fields["expectedCRC"] = String(format: "0x%04X", expected) }
            if let received {
                fields["crc"] = String(format: "0x%04X", received)
                fields["crcOK"] = String(verified)
            }
            if let ack { fields["ack"] = String(ack) }
            event.fields = fields
            let body = bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
            event.value = fields["id"] ?? "CAN"
            if !body.isEmpty { event.value += " " + body }
            if remote == true { event.value += " RTR" }
            return event
        }
    }

    struct Evidence {
        var frames = 0, complete = 0, verified = 0, valid = 0, longest = 0

        mutating func add(_ frame: Frame) {
            frames += 1
            if frame.complete { complete += 1 }
            if frame.verified { verified += 1 }
            if frame.complete && frame.errors.isEmpty { valid += 1 }
            longest = max(longest, frame.wireBits)
        }

        var confidence: Double {
            guard frames > 0 else { return 0 }
            if valid > 0 {
                let fraction = Double(valid) / Double(frames)
                return 0.74 + 0.20 * fraction + (valid > 1 ? 0.05 : 0)
            }
            if verified > 0 { return complete > 0 ? 0.68 : 0.36 }
            if complete > 0 { return 0.24 }
            return longest >= 15 ? 0.12 : 0.02
        }
    }

    static func scan(_ data: LogicSignal, _ starts: [Int], _ period: Double,
                     probe: Bool, output: inout LogicOutput) -> Evidence {
        var evidence = Evidence()
        var lastEnd: Int?
        // Distribute rate probes across the recording. A noisy prefix should
        // not consume the whole probe budget before a later valid frame.
        var lastProbe = -1
        for (index, edge) in starts.enumerated() {
            let group = probe ? index * 24 / starts.count : 0
            if probe && group == lastProbe { continue }
            if edge > 0 {
                let fall = data.edges[edge], rise = data.edges[edge - 1]
                if let lastEnd, fall < lastEnd { continue }
                // Away from a known frame boundary, require a recessive
                // run longer than any legal run in the stuffed region.
                let followsEOF = lastEnd.map { rise <= $0 + 1 } ?? false
                let minimum = followsEOF ? 2.5 : 6.25
                if Double(fall - rise) < period * minimum - 1 { continue }
            }
            if probe {
                // A first dominant pulse that cannot fit 1…5 bit cells
                // should not mask a real SOF later in this probe interval.
                guard edge + 1 < data.edges.count else { continue }
                let first = edge < 0 ? 0 : data.edges[edge]
                let width = Double(data.edges[edge + 1] - first) / period
                let cells = width.rounded()
                guard cells >= 1, cells <= 5, abs(width - cells) <= 0.30 else { continue }
                lastProbe = group
            }
            var frame = Frame(data, period, edge)
            if let lastEnd {
                if Double(frame.first - lastEnd) < 3 * period - max(1, period * 0.30) {
                    frame.errors.append("intermission")
                }
            }
            lastEnd = frame.complete ? frame.end : nil
            evidence.add(frame)
            if !probe {
                let keep = output.wantsEvent
                output.append(frame.event(detailed: keep))
            }
        }
        return evidence
    }
}

extension ClassicCAN {
    /// Fit a bit grid to at most 2048 distributed run lengths. Only runs of
    /// one through five bits are expected in the stuffed region. Ignore idle
    /// gaps and weight single-bit runs to disfavor integer rate aliases.
    struct Grid {
        let runs: [(width: Double, count: Double)]
        let total: Double

        init(_ edges: [Int]) {
            let count = min(2048, max(0, edges.count - 1))
            total = Double(count)
            var histogram = [Int: Int]()
            for j in 0..<count {
                let i = j * (edges.count - 1) / count
                histogram[edges[i + 1] - edges[i], default: 0] += 1
            }
            runs = histogram.map { (Double($0.key), Double($0.value)) }
                .sorted { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
        }

        func fit(_ period: Double) -> (refined: Double, quality: Double) {
            var numerator = 0.0, denominator = 0.0, support = 0.0
            for (width, count) in runs {
                let n = (width / period).rounded()
                let error = abs(width - n * period) / (period * 0.30)
                guard n >= 1, n <= 5, error <= 1 else { continue }
                numerator += count * n * width
                denominator += count * n * n
                support += count * (n == 1 ? 1 : 0.94) * (1 - 0.4 * error * error)
            }
            return (denominator > 0 ? numerator / denominator : period, support / max(1, total))
        }
    }

    static func detect(_ data: LogicSignal, _ starts: [Int]) -> Double? {
        guard !starts.isEmpty, data.edges.count >= 4 else { return nil }
        let grid = Grid(data.edges)
        var best: Double?
        var bestScore = -Double.infinity
        var tried = [Double]()
        func candidate(_ baud: Double, nominal: Bool) {
            guard usable(baud, data) else { return }
            let period = data.rateHz / baud
            guard !tried.contains(where: { abs($0 - period) < period * 0.0001 }) else { return }
            tried.append(period)
            let fit = grid.fit(period).quality
            var output = LogicOutput()
            let stats = scan(data, starts, period, probe: true, output: &output)
            guard stats.verified > 0 || (fit >= 0.5 && stats.longest >= 13) else { return }
            // A matching checksum outweighs any fit to pulse durations alone.
            let checked = Double(stats.verified * 5 + stats.valid * 2)
            let form = Double(stats.complete) / Double(max(1, stats.frames))
            let depth = min(1, Double(stats.longest) / 50)
            let score = checked + form * 0.5 + depth * 0.25 + fit + (nominal ? 0.002 : 0)
            if score > bestScore {
                bestScore = score
                best = baud
            }
        }
        for rate: Double in [1_000_000, 800_000, 500_000, 1_000_000 / 3, 250_000, 125_000,
                             100_000, 1_000_000 / 12, 62_500, 50_000, 100_000 / 3, 25_000,
                             20_000, 12_500, 10_000, 5_000] {
            candidate(rate, nominal: true)
        }
        for run in grid.runs.prefix(10) {
            for n in 1...5 {
                var period = run.width / Double(n)
                if period < 3.5 { continue }
                for _ in 0..<3 { period = grid.fit(period).refined }
                candidate(data.rateHz / period, nominal: false)
            }
        }
        return best
    }
}
