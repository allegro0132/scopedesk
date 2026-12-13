import Foundation

extension LogicDecode {
    /// ISO CAN FD on one recessive-high RXD trace. Each speed can be set
    /// independently. A frame with BRS clear always uses the nominal speed.
    static func canFD(_ data: LogicSignal, options: LogicOptions, offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .canfd, (1...Waveform.maxSamples).contains(data.count),
              data.rateHz.isFinite, data.rateHz > 0, data.bits.allSatisfy({ $0 <= 1 }),
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid CAN FD input, sample rate, or page range."))
        }
        if let baud = options.baud, !ClassicCAN.usable(baud, data) {
            throw ScopeError(L("CAN FD arbitration requires 1 to 1,000,000 bit/s and 4 to 2,000,000 samples per bit."))
        }
        if let fast = options.dataBaud {
            guard fast.isFinite, fast >= (options.baud ?? 1),
                  (4...Double(Waveform.maxSamples)).contains(data.rateHz / fast) else {
                throw ScopeError(L("The CAN FD data rate must be at least the arbitration rate and allow 4 to 2,000,000 samples per bit."))
            }
        }
        let starts = ClassicCAN.starts(in: data)
        var output = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        output.details["protocol"] = "ISO CAN FD"
        guard let clock = ISOFD.choose(data, starts, options) else {
            output.details["reason"] = data.edges.isEmpty ? "noTransitions" : "baudUnknown"
            return output
        }
        let nominal = data.rateHz / clock.baud
        let fast = clock.dataBaud.map { data.rateHz / $0 }
        var stats = ISOFD.Stats()
        var previousEnd: Int?
        var classic = 0
        for edge in starts {
            let first = edge < 0 ? 0 : data.edges[edge]
            if let previousEnd, first < previousEnd { continue }
            if edge > 0 {
                let rise = data.edges[edge - 1]
                let followsEOF = previousEnd.map { rise <= $0 + 1 } ?? false
                if Double(first - rise) < nominal * (followsEOF ? 2.5 : 6.25) - 1 { continue }
            }
            let header = ISOFD.Frame(data, nominal, edge)
            if header.classic { classic += 1; previousEnd = nil; continue }
            var frame = header.decoded(dataPeriod: fast)
            if let previousEnd, Double(first - previousEnd) < 3 * nominal - max(1, 0.30 * nominal) {
                frame.errors.append("intermission")
            }
            previousEnd = frame.complete ? frame.end : nil
            stats.add(frame)
            let keep = output.wantsEvent
            output.append(frame.event(detailed: keep))
        }
        output.baud = clock.baud
        output.confidence = stats.confidence
        output.details["baudSource"] = options.baud != nil ? "specified" : (stats.verified > 0 ? "crc" : "edges")
        output.details["samplesPerBit"] = String(nominal)
        output.details["valid"] = String(stats.valid)
        output.details["complete"] = String(stats.complete)
        output.details["crcMatched"] = String(stats.verified)
        output.details["switched"] = String(stats.switched)
        output.details["classicHeaders"] = String(classic)
        if stats.switched > 0, let rate = clock.dataBaud {
            output.details["dataBaud"] = ISOFD.rateString(rate)
            output.details["dataBaudSource"] = options.dataBaud != nil ? "specified" :
                (stats.switchedCRC > 0 ? "crc" : "edges")
        } else if stats.switched == 0 && stats.complete > 0 {
            output.details["dataBaud"] = ISOFD.rateString(clock.baud)
            output.details["dataBaudSource"] = "nominal"
        }
        if data.edges.isEmpty { output.details["reason"] = "noTransitions" }
        return output
    }

    static func canFDExample() -> [String: [UInt8]] {
        // 10 MS/s. Standard 0x123, DLC 9, 00...0B, BRS=0, CRC-17 0x17058.
        let standard = "0001001000110010001001000001000001000001100000101000001001100000110000010010100000"
                     + "111000001011100001000001001001000010100000110110010101011010001001011100101011111111"
        // Extended 0x18DAF110, DLC 11, 00...13, BRS=1, ESI=1, CRC-21 0x024649.
        let extended = "01100011011011101111000100010000011011101100000100000100000110000010100000100110000011"
                     + "00000100101000001110000010111000010000010010010000101000001101100001100000101101000011"
                     + "10000011111000010000010010001000100100001001100000100010001010011000101010011101111111"
                     + "1"
        var samples = [UInt8](repeating: 1, count: 320)
        for bit in standard.utf8 { samples += repeatElement(bit - 48, count: 20) }
        samples += repeatElement(1, count: 320)
        // Nominal/data sample points 80%/60% -> mixed widths 18 and 7.
        for (i, bit) in extended.utf8.enumerated() {
            let width: Int
            switch i {
            case 36: width = 18
            case 37..<249: width = 5
            case 249: width = 7
            default: width = 20
            }
            samples += repeatElement(bit - 48, count: width)
        }
        samples += repeatElement(1, count: 320)
        return ["A0": samples]
    }
}

private enum ISOFD {
    static let lengths = [0,1,2,3,4,5,6,7,8,12,16,20,24,32,48,64]
    static func rateString(_ rate: Double) -> String { String(format: "%.12g", rate) }

    struct Reader {
        var clock: ClassicCAN.Reader
        var period: Double
        var previous = -1, run = 0, dynamicCount = 0, fixedCount = 0
        var crc17 = 1 << 16, crc21 = 1 << 20
        var distanceToEdge: Double? {
            let i = clock.nextEdge, edges = clock.data.edges
            return i < edges.count ? Double(edges[i]) - clock.cursor : nil
        }

        func level() throws -> Int {
            let i = Int(clock.cursor.rounded())
            guard i < clock.data.count else { throw ClassicCAN.Fault.truncated }
            return Int(clock.data.bits[i])
        }

        mutating func update(_ bit: Int) {
            let high17 = (crc17 >> 16) ^ bit
            let high21 = (crc21 >> 20) ^ bit
            crc17 = ((crc17 << 1) & 0x1ffff) ^ (high17 == 1 ? 0x1685b : 0)
            crc21 = ((crc21 << 1) & 0x1fffff) ^ (high21 == 1 ? 0x102899 : 0)
        }

        /// Dynamic stuffing is checked *before* the next bit. If the final
        /// data or DLC bit completes a run of five, only the first fixed
        /// stuff bit follows it. Dynamic stuff bits participate in both CRCs.
        mutating func word(_ count: Int, brsWidth: Double? = nil) throws -> Int {
            var value = 0
            for _ in 0..<count {
                if run == 5 {
                    let stuff = try clock.raw(width: period)
                    guard stuff != previous else { throw ClassicCAN.Fault.stuff }
                    update(stuff)
                    previous = stuff
                    run = 1
                    dynamicCount += 1
                }
                let bit = try clock.raw(width: brsWidth ?? period, tolerance: 0.30 * period)
                update(bit)
                run = previous == bit ? run + 1 : 1
                previous = bit
                value = value << 1 | bit
            }
            return value
        }

        /// The CRC field has a fixed complement before each group of four
        /// bits, including the first group (SBC + even parity).
        mutating func group(_ length: Int, check: inout Bool, sbc: Bool = false) throws -> Int {
            let stuff = try clock.raw(width: period)
            if stuff == previous { check = false }
            fixedCount += 1
            var value = 0
            for _ in 0..<length {
                previous = try clock.raw(width: period)
                if sbc { update(previous) }
                value = (value << 1) | previous
            }
            return value
        }
    }

    struct Frame {
        let first: Int
        var reader: Reader
        var extended: Bool?, id: Int?, brs: Bool?, esi: Int?, dlc: Int?
        var classic = false, fixedOK = true, complete = false
        var bytes = [Int](), errors = [String]()
        var sbc: Int?, decodedCount: Int?, expected: Int?, received: Int?, crcBits: Int?
        var ack: Bool?, ackBits = 0, delimiterBits = 0
        var brsWidth: Double?, dataPeriod: Double?
        var phaseDrift = 0.0
        var end: Int { min(reader.clock.data.count, max(first + 1, Int(reader.clock.cursor.rounded()))) }
        var verified: Bool { received != nil && received == expected }

        init(_ data: LogicSignal, _ nominal: Double, _ edge: Int) {
            first = edge < 0 ? 0 : data.edges[edge]
            reader = Reader(clock: ClassicCAN.Reader(data, nominal, first, edge), period: nominal)
            do {
                _ = try reader.word(1)
                let base = try reader.word(11)
                let substitute = try reader.word(1)
                extended = try reader.word(1) == 1
                let rrs: Int
                if extended == true {
                    // SRR is ignored on reception of an FD extended frame.
                    id = base << 18 | (try reader.word(18))
                    rrs = try reader.word(1)
                } else {
                    id = base
                    rrs = substitute
                }
                if try reader.word(1) == 0 { classic = true; return }
                if rrs != 0 { errors.append("rrs") }
                if try reader.word(1) != 0 { errors.append("reserved") }
                brs = try reader.level() == 1
            } catch { fail(error) }
        }

        private mutating func fail(_ error: Error) {
            let code = (error as? ClassicCAN.Fault)?.rawValue ?? "invalid"
            if code == "truncated" { reader.clock.cursor = Double(reader.clock.data.count) }
            errors.append(code)
        }

        /// BRS and CRC delimiter switch clocks at their respective sample
        /// points. The two widths sum to one nominal and one data bit.
        /// A recessive BRS starts a new run. At most four further recessive
        /// data cells can precede its first falling edge. Resolve ambiguous
        /// widths by checking the SBC, fixed bits, CRC and frame trailer.
        func decoded(dataPeriod: Double?) -> Frame {
            guard let brs else { return self }
            let nominal = reader.clock.period
            if !brs { return finish(nominal, nominal) }
            guard let fast = dataPeriod else {
                var result = self
                result.errors.append("dataBaudUnknown")
                return result
            }
            let preferred = nominal * 0.8 + fast * 0.2
            guard let run = reader.distanceToEdge else { return finish(fast, preferred) }
            var best: Frame?
            var top = -Double.infinity
            for extra in 0...4 {
                let width = run - Double(extra) * fast
                guard width >= 0.70 * fast, width <= nominal + 0.30 * fast else { continue }
                let result = finish(fast, width)
                let score = result.rank - 0.05 * abs(width - preferred) / nominal
                if score > top { best = result; top = score }
            }
            return best ?? finish(fast, preferred)
        }

        private var rank: Double {
            let checks = (verified ? 100.0 : 0) + (complete ? 30.0 : 0) + (fixedOK ? 3.0 : 0)
            return checks + Double(reader.clock.wireBits) / 1000 - Double(errors.count)
        }

        private func finish(_ fast: Double, _ width: Double) -> Frame {
            var result = self
            result.dataPeriod = fast
            result.brsWidth = width
            result.reader.period = fast
            do { try result.body(fast, width) } catch { result.fail(error) }
            if !result.fixedOK { result.errors.append("fixedStuff") }
            return result
        }

        private mutating func body(_ fast: Double, _ width: Double) throws {
            _ = try reader.word(1, brsWidth: width)
            let start = reader.clock.cursor, before = reader.clock.wireBits
            esi = try reader.word(1)
            let code = try reader.word(4)
            dlc = code
            let n = lengths[code]
            for _ in 0..<n { bytes.append(try reader.word(8)) }
            let count = try reader.group(4, check: &fixedOK, sbc: true)
            sbc = count
            let gray = count >> 1
            let actual = gray ^ (gray >> 1) ^ (gray >> 2)
            decodedCount = actual
            if actual != reader.dynamicCount % 8 { errors.append("stuffCount") }
            if !count.nonzeroBitCount.isMultiple(of: 2) { errors.append("parity") }
            let bits = n <= 16 ? 17 : 21
            crcBits = bits
            expected = n <= 16 ? reader.crc17 : reader.crc21
            var checksum = 0
            for pos in stride(from: 0, to: bits, by: 4) {
                let amount = min(4, bits - pos)
                if amount == 1 {
                    // A transition is guaranteed at this final fixed bit.
                    // Compare the elapsed data time to the candidate clock
                    // across the full payload, allowing one sample of jitter.
                    let duration = Double(reader.clock.wireBits - before) * fast
                    phaseDrift = max(0, abs(reader.clock.cursor - start - duration) - 1) / fast
                }
                checksum = checksum << amount | (try reader.group(amount, check: &fixedOK))
            }
            received = checksum
            if !verified { errors.append("crc") }
            try trailer(delimiter: reader.clock.period + fast - width)
        }

        private mutating func trailer(delimiter: Double) throws {
            let nominal = reader.clock.period
            // A delayed ACK can stretch the recessive delimiter and several
            // receivers can overlap in a dominant ACK of up to two bit times.
            delimiterBits = 1
            if try reader.level() == 1, let d = reader.distanceToEdge,
               d > delimiter, d <= delimiter + nominal * 1.30 {
                if d > delimiter + nominal * 0.5 {
                    _ = try reader.clock.raw(width: delimiter)
                    delimiterBits = 2
                    _ = try reader.clock.raw(width: d - delimiter)
                } else { _ = try reader.clock.raw(width: d) }
            } else if try reader.clock.raw(width: delimiter) != 1 { errors.append("crcDelimiter") }
            ack = try reader.level() == 0
            ackBits = 1
            if ack == true, let d = reader.distanceToEdge, d > nominal, d <= nominal * 2.30 {
                if d > nominal * 1.5 {
                    _ = try reader.clock.raw()
                    ackBits = 2
                    _ = try reader.clock.raw(width: d - nominal)
                } else { _ = try reader.clock.raw(width: d) }
            } else { _ = try reader.clock.raw() }
            if ack == false { errors.append("noAck") }
            if try reader.clock.raw() != 1 { errors.append("ackDelimiter") }
            var eof = 0
            for _ in 0..<7 { eof = eof << 1 | (try reader.clock.raw()) }
            if eof != 0x7f { errors.append("eof") }
            complete = true
        }

        func event(detailed: Bool) -> LogicEvent {
            var event = LogicEvent(first: first, count: end - first, kind: complete ? "data" : "partial",
                                   value: "", bytes: bytes, errors: errors)
            guard detailed else { return event }
            var fields = ["wireBits": String(reader.clock.wireBits), "stuffBits": String(reader.dynamicCount),
                          "fixedStuffBits": String(reader.fixedCount)]
            if let id { fields["id"] = String(format: extended == true ? "0x%08X" : "0x%03X", id) }
            if let extended { fields["format"] = extended ? "extended" : "standard" }
            if let brs { fields["brs"] = brs ? "1" : "0" }
            if let esi { fields["esi"] = String(esi) }
            if let dlc { fields["dlc"] = String(dlc); fields["length"] = String(lengths[dlc]) }
            if let dataPeriod { fields["dataBaud"] = rateString(reader.clock.data.rateHz / dataPeriod) }
            if let brsWidth { fields["brsSamples"] = String(brsWidth) }
            if let sbc { fields["sbc"] = String(format: "0x%X", sbc) }
            if let decodedCount { fields["stuffCount"] = String(decodedCount) }
            if let crcBits {
                fields["crcBits"] = String(crcBits)
                let format = crcBits == 17 ? "0x%05X" : "0x%06X"
                if let expected { fields["expectedCRC"] = String(format: format, expected) }
                if let received {
                    fields["crc"] = String(format: format, received)
                    fields["crcOK"] = String(verified)
                }
            }
            if let ack {
                fields["ack"] = String(ack)
                fields["ackBits"] = String(ackBits)
                fields["crcDelimiterBits"] = String(delimiterBits)
            }
            event.fields = fields
            event.value = fields["id"] ?? "CAN FD"
            if !bytes.isEmpty {
                let preview = bytes.prefix(8).map { String(format: "%02X", $0) }.joined(separator: " ")
                event.value += " " + preview + (bytes.count > 8 ? " … (\(bytes.count) B)" : "")
            }
            return event
        }
    }
}

private extension ISOFD {
    struct Clock {
        let baud: Double
        let dataBaud: Double?
    }

    struct Stats {
        var frames = 0, complete = 0, verified = 0, valid = 0
        var switched = 0, switchedCRC = 0, checkedSBC = 0, longest = 0
        var phaseDrift = 0.0

        mutating func add(_ frame: Frame) {
            frames += 1
            if frame.brs == true {
                switched += 1
                if frame.verified {
                    switchedCRC += 1
                    phaseDrift += min(1, frame.phaseDrift)
                }
            }
            if frame.sbc != nil { checkedSBC += 1 }
            if frame.complete { complete += 1 }
            if frame.verified { verified += 1 }
            if frame.complete && frame.errors.isEmpty { valid += 1 }
            longest = max(longest, frame.reader.clock.wireBits)
        }

        var confidence: Double {
            if valid > 0 {
                return 0.75 + 0.20 * Double(valid) / Double(frames) + (valid > 1 ? 0.04 : 0)
            }
            if verified > 0 { return complete > 0 ? 0.68 : 0.36 }
            if complete > 0 { return 0.24 }
            return longest >= 17 ? 0.12 : 0
        }

        var rank: Double {
            Double(verified * 16 + valid * 8 + complete) +
                Double(checkedSBC) * 0.4 + min(0.25, Double(longest) / 1000) - phaseDrift
        }
    }

    struct Rate {
        let baud: Double
        let fit: Double
    }

    /// Seed estimates with common rates and refine candidates from the most
    /// frequent edge intervals. Arbitration and data have separate grids so
    /// a long payload cannot hide the much shorter arbitration prefix.
    static func rates(_ data: LogicSignal, edges: [Int], specified: Double?,
                      minimum: Double, maximum: Double, common: [Double]) -> [Rate] {
        if let specified { return [Rate(baud: specified, fit: 1)] }
        let grid = ClassicCAN.Grid(edges)
        var choices = [Rate]()
        func consider(_ baud: Double, bonus: Double) {
            let t = data.rateHz / baud
            guard baud >= minimum, baud <= maximum, t >= 4, t <= Double(Waveform.maxSamples),
                  !choices.contains(where: { abs($0.baud - baud) < 0.0001 * baud }) else { return }
            choices.append(Rate(baud: baud, fit: grid.fit(t).quality + bonus))
        }
        for rate in common { consider(rate, bonus: 0.002) }
        let known = choices.count
        for run in grid.runs.prefix(10) {
            for n in 1...5 {
                var period = run.width / Double(n)
                if period < 3.5 { continue }
                for _ in 0..<3 { period = grid.fit(period).refined }
                consider(data.rateHz / period, bonus: 0)
            }
        }
        let fitted = choices.dropFirst(known).sorted {
            $0.fit == $1.fit ? $0.baud > $1.baud : $0.fit > $1.fit
        }
        return Array(choices.prefix(known)) + fitted.prefix(8)
    }

    static func nominalGrid(_ data: LogicSignal, _ starts: [Int]) -> [Int] {
        func idle(_ edge: Int) -> Int {
            if edge < 0 { return 0 }
            return data.edges[edge] - (edge == 0 ? 0 : data.edges[edge - 1])
        }
        guard let first = starts.first, let longest = starts.max(by: { idle($0) < idle($1) }) else { return [] }
        var edges = [0]
        for e in first == longest ? [first] : [first, longest] {
            let origin = e < 0 ? 0 : data.edges[e]
            let base = edges.last ?? 0
            for i in data.edges.dropFirst(e + 1).prefix(8) { edges.append(i - origin + base) }
        }
        return edges
    }

    static func dataGrid(_ data: LogicSignal, _ headers: [Frame]) -> [Int] {
        var edges = [0]
        for f in headers {
            // Exclude the first run because it includes the mixed-width BRS.
            let slice = data.edges.dropFirst(f.reader.clock.nextEdge).prefix(97)
            guard let first = slice.first else { continue }
            let base = edges.last ?? 0
            var previous = first
            for i in slice.dropFirst() {
                if Double(i - previous) > f.reader.period * 5.5 { break }
                edges.append(i - first + base)
                previous = i
            }
        }
        return edges
    }

    static func probes(_ data: LogicSignal, _ starts: [Int], _ period: Double) -> [Frame] {
        let candidates = starts.filter { edge in
            if edge > 0 && Double(data.edges[edge] - data.edges[edge - 1]) < 6.25 * period - 1 { return false }
            guard edge + 1 < data.edges.count else { return false }
            let first = edge < 0 ? 0 : data.edges[edge]
            let run = Double(data.edges[edge + 1] - first) / period
            return run.rounded() >= 1 && run.rounded() <= 5 && abs(run - run.rounded()) <= 0.30
        }
        let count = min(candidates.count, 16)
        var headers = [Frame]()
        for j in 0..<count {
            let edge = candidates[j * (candidates.count - 1) / max(1, count - 1)]
            let frame = Frame(data, period, edge)
            if frame.brs != nil { headers.append(frame) }
        }
        return headers
    }

    static func choose(_ data: LogicSignal, _ starts: [Int], _ options: LogicOptions) -> Clock? {
        let supplied = options.baud.map { Clock(baud: $0, dataBaud: options.dataBaud) }
        if starts.isEmpty || (supplied != nil && options.dataBaud != nil) { return supplied }
        let nominal = rates(data, edges: nominalGrid(data, starts), specified: options.baud,
                            minimum: 1, maximum: min(1_000_000, options.dataBaud ?? 1_000_000),
                            common: [1_000_000, 800_000, 500_000, 1_000_000 / 3, 250_000,
                                     125_000, 100_000, 62_500, 50_000, 20_000, 10_000, 5_000])
        var best = supplied, bestScore = -Double.infinity
        for slow in nominal {
            let period = data.rateHz / slow.baud
            let headers = probes(data, starts, period)
            if headers.isEmpty { continue }
            var single = Stats()
            for f in headers where f.brs == false { single.add(f.decoded(dataPeriod: nil)) }
            let switched = headers.filter { $0.brs == true }
            let fast = switched.isEmpty ? [Rate(baud: slow.baud, fit: 1)] :
                rates(data, edges: dataGrid(data, switched), specified: options.dataBaud,
                      minimum: slow.baud, maximum: data.rateHz / 4,
                      common: [slow.baud, 500_000, 1e6, 1.5e6, 2e6, 2.5e6, 3e6, 4e6, 5e6, 6e6, 8e6, 10e6])
            for choice in fast {
                var stats = single
                for f in switched { stats.add(f.decoded(dataPeriod: data.rateHz / choice.baud)) }
                guard stats.verified > 0 || stats.checkedSBC > 0 ||
                      (stats.longest >= 36 && slow.fit > 0.5 && choice.fit > 0.5) else { continue }
                let score = stats.rank + slow.fit + choice.fit
                if score > bestScore {
                    best = Clock(baud: slow.baud, dataBaud: switched.isEmpty ? nil : choice.baud)
                    bestScore = score
                }
            }
        }
        return best
    }
}
