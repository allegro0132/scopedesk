import Foundation

extension LogicDecode {
    static func synchronous(_ data: LogicSignal, clock: LogicSignal, secondary: LogicSignal?,
                            select: LogicSignal?, options: LogicOptions,
                            offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard (1...Waveform.maxSamples).contains(data.count), data.rateHz.isFinite, data.rateHz > 0,
              (Double(data.count) / data.rateHz).isFinite,
              offset >= 0, (0...4096).contains(limit),
              [clock, secondary, select].compactMap({ $0 }).allSatisfy({
                  $0.count == data.count && $0.rateHz == data.rateHz
              }) else { throw ScopeError(L("Synchronous buses require channels with the same timebase and length, a nonnegative offset, and 0 to 4,096 events.")) }
        var result = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        switch options.bus {
        case .i2c:
            decodeI2C(data, clock, into: &result)
        case .spi:
            guard (0...3).contains(options.spiMode), (1...32).contains(options.wordBits) else {
                throw ScopeError(L("Set SPI mode to 0–3 and the word length to 1–32 bits."))
            }
            decodeSPI(data, clock, secondary, select, options, into: &result)
        default:
            throw ScopeError(L("Select I²C or SPI for synchronous decoding."))
        }
        if let rate = result.baud {
            result.details["rateSource"] = "clock"
            result.details["samplesPerBit"] = String(data.rateHz / rate)
        }
        return result
    }
}

private func syncHex(_ value: Int, bits: Int) -> String {
    let digits = String(value, radix: 16, uppercase: true)
    return "0x" + String(repeating: "0", count: max(0, (bits + 3) / 4 - digits.count)) + digits
}

private extension LogicOutput {
    // Even on long captures, only format strings and byte arrays for the page.
    mutating func emitSync(_ kind: String, _ first: Int, _ last: Int, errors: [String] = [],
                           _ format: () -> (String, [String: String], [Int])) {
        var event = LogicEvent(first: first, count: last - first + 1, kind: kind, value: "", errors: errors)
        if wantsEvent {
            (event.value, event.fields, event.bytes) = format()
        }
        append(event)
    }
}

/// Estimate cadence from measured cycles, excluding idle gaps and treating
/// long SCL-low periods as observations, never as a source of synthetic bits.
private struct ClockProfile {
    let rate: Double?
    let quality: Double
    let stretchThreshold: Int

    init(_ clock: LogicSignal, sampleHigh: Bool = true, select: LogicSignal? = nil,
         activeHigh: Bool = false) {
        var periods = [Int: Int](), lows = [Int: Int]()
        var lastEdge: Int?, lastSample: Int?, cs = 0
        for i in clock.edges {
            if let select {
                while cs < select.edges.count && select.edges[cs] <= i {
                    cs += 1
                    lastSample = nil
                    lastEdge = nil
                }
                guard select[i] == activeHigh else { continue }
            }
            if let lastEdge, clock[i] { lows[i - lastEdge, default: 0] += 1 }
            if clock[i] == sampleHigh {
                if let lastSample { periods[i - lastSample, default: 0] += 1 }
                lastSample = i
            }
            lastEdge = i
        }
        // Only distinct durations are sorted. There can be at most O(√n)
        // distinct positive durations among intervals covering n samples.
        func median(_ histogram: [Int: Int]) -> Int {
            var remaining = (histogram.values.reduce(0, +) + 1) / 2
            for key in histogram.keys.sorted() {
                remaining -= histogram[key] ?? 0
                if remaining <= 0 { return key }
            }
            return 0
        }
        let low = median(lows), typical = median(periods)
        stretchThreshold = lows.values.reduce(0, +) >= 4 ? max(2 * low, low + 2) : Int.max
        var accepted = 0, duration = 0
        for (width, count) in periods where abs(width - typical) <= max(1, typical / 4) {
            accepted += count
            duration += width * count
        }
        rate = duration == 0 ? nil : clock.rateHz / (Double(duration) / Double(accepted))
        let regular = Double(accepted) / Double(max(1, periods.values.reduce(0, +)))
        quality = (0.3 + 0.7 * regular) * (typical >= 4 ? 1 : 0.45)
    }
}

private extension LogicDecode {
    static func decodeI2C(_ data: LogicSignal, _ clock: LogicSignal, into output: inout LogicOutput) {
        let profile = ClockProfile(clock)
        var decoder = I2CDecoder()
        var d = 0, c = 0, fall = 0, rise: Int?
        // A rise in preparation for STOP or Sr is not another data bit.
        // Commit the sampled level after observing the remainder of SCL high.
        func commitHigh(through last: Int) {
            guard let rise else { return }
            decoder.sample(data[rise], first: rise, last: last, unstable: data[rise] != data[rise - 1],
                           low: rise - fall, threshold: profile.stretchThreshold, into: &output)
        }
        while d < data.edges.count || c < clock.edges.count {
            let sda = d < data.edges.count ? data.edges[d] : data.count
            let scl = c < clock.edges.count ? clock.edges[c] : clock.count
            if sda < scl {
                if clock[sda] {
                    decoder.boundary(start: !data[sda], at: sda, into: &output)
                    rise = nil
                }
            } else if clock[scl] {
                if decoder.active { rise = scl }
            } else {
                commitHigh(through: scl - 1)
                fall = scl
                rise = nil
            }
            if sda <= scl { d += 1 }
            if scl <= sda { c += 1 }
        }
        commitHigh(through: data.count - 1)
        decoder.finish(at: data.count, profile: profile, into: &output)
    }
}

private struct I2CDecoder {
    private(set) var active = false
    private var transaction = 0, segment = 0, segments = 0, completed = 0
    private var bytes = 0, acknowledgments = 0, stretches = 0, longestLow = 0
    private var address: Int?, upper: Int?, latchedTen: Int?
    private var reading = false, ten = false, nacked = false, bad = false
    private var byteIndex = 0, payloadCount = 0
    private var firstBit = 0, bits = 0, value = 0, stretch = 0
    private var changedAtRise = false

    private var labels: [String: String] {
        ["transaction": String(transaction), "segment": String(segment)]
    }

    mutating func boundary(start: Bool, at i: Int, into output: inout LogicOutput) {
        var errors = [String]()
        if active { errors = close(at: i, eof: false, into: &output) }
        if start {
            if !active { transaction += 1; segment = 0; latchedTen = nil }
            segment += 1
            segments += 1
            output.emitSync(active ? "restart" : "start", i, i, errors: errors) {
                (active ? "RESTART" : "START", labels, [])
            }
            active = true
            address = nil
            upper = nil
            reading = false
            ten = false
            bad = false
            nacked = false
            byteIndex = 0
            payloadCount = 0
        } else {
            if !active { errors.append("missingSTART") }
            output.emitSync("stop", i, i, errors: errors) { ("STOP", active ? labels : [:], []) }
            active = false
            latchedTen = nil
        }
    }

    private mutating func resetByte() {
        bits = 0
        value = 0
        changedAtRise = false
        stretch = 0
    }

    private mutating func close(at end: Int, eof: Bool, into output: inout LogicOutput) -> [String] {
        var errors = [String]()
        if eof { errors.append("missingSTOP") }
        if bits > 0 {
            errors.append(bits == 8 ? "missingACK" : "partialByte")
            if changedAtRise { errors.append("dataChangedOnSample") }
            output.emitSync("partial", firstBit, end - 1, errors: errors) {
                var info = labels
                info["bits"] = String(bits)
                return ("\(bits)/9 · \(syncHex(value, bits: bits))", info, bits == 8 ? [value] : [])
            }
            resetByte()
            latchedTen = nil
            return []
        }
        if byteIndex == 0 { errors.append("missingAddress") }
        if upper != nil && !nacked { errors.append("missing10BitLow") }
        if reading && payloadCount > 0 && !nacked { errors.append("missingFinalNACK") }
        if errors.isEmpty && !bad { completed += 1 }
        if !errors.isEmpty || bad { latchedTen = nil }
        if eof {
            output.emitSync("partial", end - 1, end - 1, errors: errors) { ("…", labels, []) }
        }
        return errors
    }

    mutating func sample(_ high: Bool, first: Int, last: Int, unstable: Bool, low: Int,
                         threshold: Int, into output: inout LogicOutput) {
        if bits == 0 { firstBit = first }
        changedAtRise = changedAtRise || unstable
        if low >= threshold {
            stretch = max(stretch, low)
            longestLow = max(longestLow, low)
            stretches += 1
        }
        if bits < 8 {
            value = (value << 1) | (high ? 1 : 0)
            bits += 1
            return
        }

        var errors = [String]()
        if changedAtRise { errors.append("dataChangedOnSample") }
        if nacked { errors.append("dataAfterNACK") }
        nacked = high
        if !high { acknowledgments += 1 }
        let isAddress = byteIndex == 0 || upper != nil
        if byteIndex == 0 {
            reading = value & 1 != 0
            ten = value & 0xf8 == 0xf0
            let prefix = (value & 6) << 7
            if !ten {
                address = value >> 1
                latchedTen = nil
            } else if !reading {
                upper = prefix
                latchedTen = nil
            } else if let latchedTen, segment > 1, latchedTen & 0x300 == prefix {
                address = latchedTen
            } else {
                errors.append("unmatched10BitRead")
            }
        } else if let upper {
            address = upper | value
            self.upper = nil
            if !nacked && errors.isEmpty && !bad { latchedTen = address }
        } else {
            payloadCount += 1
        }
        bad = bad || !errors.isEmpty
        output.emitSync(isAddress ? "address" : "data", firstBit, last, errors: errors) {
            var info = labels
            let ack = nacked ? "NACK" : "ACK"
            info["ack"] = ack
            info["ackBy"] = reading && !isAddress ? "controller" : "target"
            info["direction"] = reading ? "read" : "write"
            info["addressBits"] = ten ? "10" : "7"
            if let address { info["address"] = syncHex(address, bits: ten ? 10 : 7) }
            if stretch > 0 { info["stretchLowSamples"] = String(stretch) }
            if isAddress {
                if ten {
                    info["part"] = byteIndex == 0 ? "header" : "low"
                    if byteIndex == 0 { info["addressHigh"] = String((value >> 1) & 3) }
                }
                let shown = info["address"] ?? "0x\((value >> 1) & 3)??"
                return ("\(shown) \(reading ? "R" : "W") \(ack)", info, [value])
            }
            info["index"] = String(payloadCount - 1)
            return ("\(syncHex(value, bits: 8)) \(ack)", info, [value])
        }
        byteIndex += 1
        bytes += 1
        resetByte()
    }

    mutating func finish(at end: Int, profile: ClockProfile, into output: inout LogicOutput) {
        if active { _ = close(at: end, eof: true, into: &output) }
        output.details = ["protocol": "I²C", "transactions": String(transaction), "segments": String(segments),
                          "completeSegments": String(completed), "bytes": String(bytes),
                          "nacks": String(bytes - acknowledgments), "stretchCount": String(stretches)]
        if stretches > 0 { output.details["longestStretchLowSamples"] = String(longestLow) }
        guard bytes > 0 else { return }
        output.baud = profile.rate
        let clean = Double(bytes) / Double(bytes + output.errorCount)
        let framed = Double(completed) / Double(max(1, segments))
        let strength = 0.44 + (acknowledgments > 0 ? 0.22 : 0) + 0.33 * min(1, Double(bytes) / 3)
        output.confidence = strength * clean * (0.2 + 0.8 * framed) * profile.quality
    }
}

private extension LogicDecode {
    static func decodeSPI(_ data: LogicSignal, _ clock: LogicSignal, _ secondary: LogicSignal?,
                          _ select: LogicSignal?, _ options: LogicOptions, into output: inout LogicOutput) {
        let idle = options.spiMode >= 2
        let sampleHigh = options.spiMode == 0 || options.spiMode == 3
        let profile = ClockProfile(clock, sampleHigh: sampleHigh, select: select, activeHigh: options.activeHigh)
        let width = options.wordBits
        var transaction = 0, words = 0, samples = 0, closed = 0, clean = 0
        var suspect = 0, varying = false
        var edge = 0, aligned = true
        var active = select.map { $0[0] == options.activeHigh } ?? true
        let boundaries = select?.edges ?? []
        var start = 0
        // Split first by CS, then by sample edge. Never join a partial word
        // across an inactive interval, even if both fragments sum to width.
        for s in 0...boundaries.count {
            let end = s < boundaries.count ? boundaries[s] : data.count
            defer { start = end; active.toggle() }
            guard active else { continue }
            transaction += 1
            let opening = select != nil && start > 0
            let closing = select != nil && end < data.count
            if !opening || !closing { aligned = false }
            let before = output.errorCount
            if opening {
                var errors = [String]()
                if clock[start - 1] != idle { errors.append("clockNotIdle") }
                if clock[start] != clock[start - 1] { errors.append("selectAtClock") }
                output.emitSync("select", start, start, errors: errors) {
                    ("CS \(options.activeHigh ? "↑" : "↓")", ["transaction": String(transaction)], [])
                }
            }
            var tx = 0, rx = 0, bits = 0, first = 0, last = 0, sequence = 0
            var txSetup = false, rxSetup = false
            func reportWord(partial: Bool) {
                var errors = [String]()
                if txSetup { errors.append("mosiChangedOnSample") }
                if rxSetup { errors.append("misoChangedOnSample") }
                if partial { errors.append("partialWord") }
                output.emitSync(partial ? "partial" : "word", first, last, errors: errors) {
                    let mosi = syncHex(tx, bits: bits)
                    var fields = ["transaction": String(transaction), "index": String(sequence),
                                  "bits": String(bits), "mosi": mosi]
                    var value = mosi
                    if secondary != nil {
                        let miso = syncHex(rx, bits: bits)
                        fields["miso"] = miso
                        value += " ⇄ " + miso
                    }
                    if partial { value += " · \(bits)/\(width)" }
                    let bytes = partial ? [] : (0..<((width + 7) / 8)).reversed().map { (tx >> ($0 * 8)) & 255 }
                    return (value, fields, bytes)
                }
            }
            while edge < clock.edges.count && clock.edges[edge] < end {
                let i = clock.edges[edge]
                edge += 1
                guard i >= start, clock[i] == sampleHigh else { continue }
                if !varying && last != 0 {
                    varying = data[last] != data[i] || secondary?[last] != secondary?[i]
                }
                if bits == 0 { first = i }
                last = i
                let position = options.lsbFirst ? bits : width - 1 - bits
                if data[i] { tx |= 1 << position }
                txSetup = txSetup || data[i] != data[i - 1]
                if let secondary {
                    if secondary[i] { rx |= 1 << position }
                    rxSetup = rxSetup || secondary[i] != secondary[i - 1]
                }
                bits += 1
                samples += 1
                if bits == width {
                    if txSetup || rxSetup { suspect += 1 }
                    reportWord(partial: false)
                    sequence += 1
                    words += 1
                    bits = 0
                    tx = 0
                    rx = 0
                    txSetup = false
                    rxSetup = false
                }
            }
            if bits > 0 {
                if !options.lsbFirst { tx >>= width - bits; rx >>= width - bits }
                reportWord(partial: true)
            }
            if closing {
                var errors = [String]()
                if sequence == 0 && bits == 0 { errors.append("noSampleClock") }
                if clock[end - 1] != idle { errors.append("clockNotIdle") }
                if clock[end] != clock[end - 1] { errors.append("selectAtClock") }
                output.emitSync("deselect", end, end, errors: errors) {
                    ("CS \(options.activeHigh ? "↓" : "↑")",
                     ["transaction": String(transaction), "words": String(sequence)], [])
                }
                if opening {
                    closed += 1
                    if output.errorCount == before { clean += 1 }
                }
            }
        }
        output.details = ["protocol": "SPI", "mode": String(options.spiMode), "wordBits": String(width),
                          "order": options.lsbFirst ? "LSB" : "MSB", "sampleEdge": sampleHigh ? "rising" : "falling",
                          "cs": select == nil ? "none" : options.activeHigh ? "activeHigh" : "activeLow",
                          "transactions": String(select == nil && samples == 0 ? 0 : transaction), "words": String(words),
                          "alignment": select == nil ? "firstSampleEdge" : aligned ? "select" : "clipped"]
        if closed == 0 { output.details["ambiguousModes"] = sampleHigh ? "0,3" : "1,2" }
        guard words > 0 else { return }
        output.baud = profile.rate
        // A free-running clock and two arbitrarily sliced digital traces can
        // also form complete words. Give much more weight to observed CS gates.
        let integrity = Double(words - suspect) / Double(words + output.errorCount)
        let gated = Double(clean) / Double(max(1, transaction))
        let coverage = min(1, Double(samples) / 16)
        let strength = 0.35 + 0.2 * coverage + 0.44 * gated
        func changes(_ line: LogicSignal) -> Int {
            guard let select else { return line.edges.count }
            return line.edges.reduce(0) { $0 + (select[$1] == options.activeHigh ? 1 : 0) }
        }
        let transitions = max(changes(data), secondary.map(changes) ?? 0)
        let activity = varying ? min(1, Double(samples + transaction) / Double(max(1, transitions))) : 0.4
        let framing = closed == 0 ? 1 : 0.35 + 0.65 * Double(clean) / Double(closed)
        let ceiling = closed == 0 ? 0.55 : 0.99
        output.confidence = min(ceiling, strength * profile.quality * integrity * activity * framing)
    }
}

extension LogicDecode {
    /// Digital fixtures at 10 MS/s. All channels below share the same origin.
    static func synchronousExample(_ bus: LogicBus) -> [String: [UInt8]] {
        var data = [UInt8](), clock = [UInt8](), secondary = [UInt8](), select = [UInt8]()
        func hold(_ d: UInt8, _ c: UInt8, _ n: Int, miso: UInt8 = 0, cs: UInt8 = 0) {
            data.append(contentsOf: repeatElement(d, count: n))
            clock.append(contentsOf: repeatElement(c, count: n))
            if bus == .spi {
                secondary.append(contentsOf: repeatElement(miso, count: n))
                select.append(contentsOf: repeatElement(cs, count: n))
            }
        }
        switch bus {
        case .i2c:
            func start() { hold(0, 1, 10) }
            func restart() { hold(1, 0, 13); hold(1, 1, 10); start() }
            func stop() { hold(0, 0, 13); hold(0, 1, 10); hold(1, 1, 40) }
            func byte(_ value: UInt8, nack: Bool = false, stretch: Bool = false) {
                for bit in (0..<8).reversed() {
                    let d = (value >> bit) & 1
                    hold(d, 0, stretch && bit == 7 ? 78 : 13)
                    hold(d, 1, 12)
                }
                hold(nack ? 1 : 0, 0, 13)
                hold(nack ? 1 : 0, 1, 12)
            }
            hold(1, 1, 40)
            start(); byte(0xa0); byte(0x10)
            restart(); byte(0xa1); byte(0x33, stretch: true); byte(0x7e, nack: true); stop()
            start(); byte(0xf4); byte(0xa5); byte(0x01)
            restart(); byte(0xf5); byte(0xc3, nack: true); stop()
            start(); byte(0xd0, nack: true); stop()
            return ["A0": data, "A1": clock]
        case .spi:
            func transfer(_ tx: [UInt8], _ rx: [UInt8]) {
                hold(0, 0, 5)
                for (mosi, miso) in zip(tx, rx) {
                    for bit in (0..<8).reversed() {
                        let d = (mosi >> bit) & 1, r = (miso >> bit) & 1
                        hold(d, 0, 5, miso: r)
                        hold(d, 1, 5, miso: r)
                    }
                }
                hold(0, 0, 5)
                hold(0, 0, 30, cs: 1)
            }
            hold(0, 0, 30, cs: 1)
            // Generic duplex register traffic. Flash opcodes have their own demo.
            transfer([0x8a, 0, 0, 0], [0, 0x41, 0x40, 0x17])
            transfer([0x19, 0x42], [0, 0x02])
            transfer([0xb2, 0, 0, 0, 0, 0], [0, 0x49, 0x60, 0x12, 0xa5, 0x5a])
            return ["A0": data, "A1": clock, "B0": secondary, "B1": select]
        default: return [:]
        }
    }
}
