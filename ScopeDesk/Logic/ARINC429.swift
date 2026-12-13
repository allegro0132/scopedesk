import Foundation

extension LogicDecode {
    /// Two active-high flags represent positive and negative excursions from
    /// NULL. The caller may derive them from one analog trace or two inputs.
    static func arinc429(_ data: LogicSignal, secondary: LogicSignal, options: LogicOptions,
                         offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .arinc429, (1...Waveform.maxSamples).contains(data.count),
              data.count == secondary.count, data.rateHz == secondary.rateHz,
              data.rateHz.isFinite, data.rateHz > 0, data.rateHz <= 1e15,
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("ARINC 429 requires positive and negative pulse flags of equal length on the same timebase, plus a valid event page."))
        }
        guard data.rateHz >= 72_000 else { throw ScopeError(L("ARINC 429 requires at least 6 samples per bit.")) }
        var out = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        out.details = ["protocol": "ARINC 429", "encoding": "BPRZ", "ambiguity": "polarity",
                       "validWords": "0", "words": "0", "parityErrors": "0"]
        let source = ARINCPulses(positive: data, negative: secondary)
        let baud: Double
        if let requested = options.baud {
            guard (12_000...14_500).contains(requested) || (99_000...101_000).contains(requested) else {
                throw ScopeError(L("Set the ARINC 429 bit rate to 12,000–14,500 or 99,000–101,000 bit/s."))
            }
            guard data.rateHz / requested >= 6 else { throw ScopeError(L("ARINC 429 requires at least 6 samples per bit.")) }
            baud = requested
            out.details["baudSource"] = "specified"
        } else {
            guard let measured = try source.estimate() else {
                out.details["reason"] = "noTiming"
                return out
            }
            baud = measured
            out.details["baudSource"] = "edges"
        }
        let period = data.rateHz / baud
        out.baud = baud
        out.details["samplesPerBit"] = String(period)
        out.details["speed"] = baud > 50_000 ? "high" : "low"
        var decoder = ARINCDecoder(period: period, output: out)
        try decoder.decode(source)
        return decoder.output
    }

    /// Four independent 32-bit words at 2 MS/s and 100 kbit/s. These are
    /// illustrative bit patterns, with no device-specific physical units.
    static func arinc429Example() -> [String: [UInt8]] {
        var positive = [UInt8](), negative = [UInt8]()
        func hold(_ plus: UInt8, _ minus: UInt8, _ n: Int) {
            positive.append(contentsOf: repeatElement(plus, count: n))
            negative.append(contentsOf: repeatElement(minus, count: n))
        }
        hold(0, 0, 80)
        for bits in ["00001010101010001011000100100111", "10000011010110101000000000000001",
                     "10111101110000000000000000001011", "00000101001111111111111111100101"] {
            for bit in bits {
                hold(bit == "1" ? 1 : 0, bit == "0" ? 1 : 0, 10)
                hold(0, 0, 10)
            }
            hold(0, 0, 80)
        }
        return ["A0": positive, "A1": negative]
    }
}

private struct ARINCPulse {
    let first: Int, end: Int
    let positive: Bool, negative: Bool, conflict: Bool
    var width: Int { end - first }
    var valid: Bool { positive != negative && !conflict }
}

/// Merge existing edge tables. An excursion with no NULL between its two
/// polarities is one invalid pulse, never two independently valid bits.
private struct ARINCPulses {
    let positive: LogicSignal, negative: LogicSignal
    var p = 0, n = 0, index = 0

    mutating func advance() {
        let a = p < positive.edges.count ? positive.edges[p] : positive.count
        let b = n < negative.edges.count ? negative.edges[n] : negative.count
        index = min(a, b)
        if a == index { p += 1 }
        if b == index { n += 1 }
    }

    mutating func next() -> ARINCPulse? {
        while index < positive.count && !positive[index] && !negative[index] { advance() }
        guard index < positive.count else { return nil }
        let start = index
        var plus = false, minus = false, conflict = false
        while index < positive.count && (positive[index] || negative[index]) {
            let a = positive[index], b = negative[index]
            plus = plus || (a && !b)
            minus = minus || (b && !a)
            conflict = conflict || (a && b)
            advance()
        }
        return ARINCPulse(first: start, end: index, positive: plus, negative: minus, conflict: conflict)
    }

    /// Consecutive leading edges give independent period measurements.
    /// Reject inter-word gaps and excursions far from half a bit before
    /// averaging. No array grows with the number of candidate pulses.
    func estimate() throws -> Double? {
        let rate = positive.rateHz
        let fast = rate / 100_000, slowMin = rate / 14_500, slowMax = rate / 12_000
        var source = self, previous: ARINCPulse?
        var rapid = 0, slow = 0, rapidSum = 0, slowSum = 0, count = 0
        while let pulse = source.next() {
            count += 1
            if count & 0x3FFF == 0 { try Task.checkCancellation() }
            defer { previous = pulse }
            guard let previous, previous.valid && pulse.valid else { continue }
            let spacing = pulse.first - previous.first, dt = Double(spacing)
            guard spacing >= 5 && abs(Double(previous.width) - dt / 2) <= max(1.1, dt * 0.20) else { continue }
            if fast >= 5.9 && abs(dt - fast) <= max(1.1, fast * 0.12) {
                rapid += 1
                rapidSum += spacing
            } else if dt >= slowMin - max(1.1, slowMin * 0.12) && dt <= slowMax + max(1.1, slowMax * 0.12) {
                slow += 1
                slowSum += spacing
            }
        }
        let high = rapid > slow
        let samples = high ? rapidSum : slowSum, matches = high ? rapid : slow
        guard matches >= 3 else { return nil }
        let measured = rate * Double(matches) / Double(samples)
        let nominal = high ? 100_000.0 : 12_500.0
        let range = high ? 99_000.0...101_000.0 : 12_000.0...14_500.0
        // A fractional final sample can put a short exact-limit capture just
        // outside the range. Account for quantization without changing speed.
        let tolerance = max(0.002, 1.0 / Double(samples))
        guard measured >= range.lowerBound * (1 - tolerance),
              measured <= range.upperBound * (1 + tolerance) else { return nil }
        let estimate = abs(measured / nominal - 1) < 0.001 ? nominal : measured.rounded()
        let baud = max(range.lowerBound, min(range.upperBound, estimate))
        return rate / baud >= 6 ? baud : nil
    }
}

private struct ARINCWord {
    var first = 0, bits = 0, wire = 0, uncertain = 0, active = 0
    var gap: Double?
    var errors = [String]()

    mutating func flag(_ reason: String) {
        if !errors.contains(reason) { errors.append(reason) }
    }

    mutating func add(_ pulse: ARINCPulse, period: Double) {
        if pulse.conflict { flag("bothActive") }
        if pulse.positive && pulse.negative { flag("missingReturn") }
        if !pulse.valid { uncertain |= 1 << bits }
        if pulse.positive { wire |= 1 << bits }
        if abs(Double(pulse.width) - period / 2) > max(1.1, 0.15 * period) { flag("pulseWidth") }
        if Double(pulse.width) >= 0.9 * period { flag("missingReturn") }
        active += pulse.width
        bits += 1
    }

    /// Physical bit zero is sent first. Only the first eight physical bits
    /// must be reversed to put the numeric label in the canonical low byte.
    var label: Int {
        var value = 0
        for i in 0..<8 { value = (value << 1) | ((wire >> i) & 1) }
        return value
    }

    var bitString: String {
        String((0..<bits).map { i -> Character in
            let mask = 1 << i
            if uncertain & mask != 0 { return "?" }
            return wire & mask == 0 ? "0" : "1"
        })
    }

    func format(_ event: inout LogicEvent, period: Double) {
        event.fields["bits"] = String(bits)
        event.fields["wireBits"] = bitString
        event.fields["meanPulseSamples"] = String(Double(active) / Double(bits))
        event.fields["meanDuty"] = String(Double(active) / Double(bits) / period)
        if let gap { event.fields["gapBeforeBits"] = String(gap) }
        if first == 0 { event.fields["startObserved"] = "false" }
        guard bits == 32 && uncertain == 0 else {
            event.value = "\(bits)/32"
            return
        }
        let code = label, octal = String(format: "%03o", code)
        let word = wire & ~255 | code, sdi = (word >> 8) & 3
        let data = (word >> 10) & 0x7FFFF, ssm = (word >> 29) & 3
        let dataHex = String(format: "0x%05X", data)
        event.value = "\(octal) · SDI \(sdi) · \(dataHex) · SSM \(ssm)"
        event.bytes = (0..<4).map { (word >> (8 * $0)) & 255 }
        event.fields["word"] = String(format: "0x%08X", word)
        event.fields["label"] = octal
        event.fields["labelDecimal"] = String(code)
        event.fields["sdi"] = String(sdi)
        event.fields["data"] = dataHex
        event.fields["dataUnsigned"] = String(data)
        event.fields["ssm"] = String(ssm)
        event.fields["parity"] = String(word >> 31)
        event.fields["parityOK"] = String(word.nonzeroBitCount % 2 == 1)
        // These are alternate field interpretations. Neither the application
        // encoding nor a physical unit can be inferred from the label alone.
        guard errors.isEmpty else { return }
        event.fields["ssmBNR"] = ["failureWarning", "noComputedData", "functionalTest", "normalOperation"][ssm]
        event.fields["ssmBCD"] = ["plus", "noComputedData", "functionalTest", "minus"][ssm]
        event.fields["signed19"] = String(data >= 0x40000 ? data - 0x80000 : data)
        if (0..<4).allSatisfy({ (data >> ($0 * 4)) & 15 < 10 }) {
            event.fields["bcdDigits"] = String(format: "%05X", data)
        }
    }
}

private struct ARINCDecoder {
    let period: Double
    var output: LogicOutput
    var word = ARINCWord()
    var valid = 0, complete = 0, parityErrors = 0, shortGaps = 0, edgeFragments = 0

    mutating func decode(_ input: ARINCPulses) throws {
        var reader = input, last: ARINCPulse?
        var pulses = 0
        while let pulse = reader.next() {
            pulses += 1
            if pulses & 0x3FFF == 0 { try Task.checkCancellation() }
            if let last {
                let dt = Double(pulse.first - last.first)
                if word.bits == 32 || dt >= period * 2.75 {
                    finish(last, until: pulse.first, eof: false)
                    word.gap = max(0, dt / period - 1)
                    if dt + max(1.1, period * 0.10) < 5 * period {
                        word.flag("shortGap")
                        shortGaps += 1
                    }
                } else if abs(dt - period) > max(1.1, period * 0.10) {
                    word.flag("bitTiming")
                    if dt > 1.5 * period { word.flag("missingPulse") }
                }
            }
            if word.bits == 0 { word.first = pulse.first }
            word.add(pulse, period: period)
            last = pulse
        }
        if let last { finish(last, until: input.positive.count, eof: true) }
        output.details["words"] = String(complete)
        output.details["validWords"] = String(valid)
        output.details["pulses"] = String(pulses)
        output.details["parityErrors"] = String(parityErrors)
        output.details["shortGaps"] = String(shortGaps)
        guard valid > 0 else { return }
        // A single odd-parity block is weak evidence. Repeated gap-delimited
        // words are much stronger. Clipped boundary fragments weigh less.
        let evidence = valid >= 3 ? 0.99 : valid == 2 ? 0.95 : 0.68
        let weight = Double(output.total) - 0.65 * Double(edgeFragments)
        output.confidence = evidence * Double(valid) / weight
    }

    mutating func finish(_ last: ARINCPulse, until bound: Int, eof: Bool) {
        let expected = last.first + Int(period.rounded())
        let end = min(bound, max(last.end, expected))
        if word.bits != 32 {
            word.flag("wordLength")
            if eof || output.total == 0 {
                edgeFragments += 1
                if eof && Double(bound - last.first) < 5 * period { word.flag("truncated") }
                if output.total == 0 && Double(word.first) < 4 * period { word.flag("partialStart") }
            }
        } else if word.uncertain == 0 {
            complete += 1
            if word.wire.nonzeroBitCount % 2 != 1 {
                word.flag("parity")
                parityErrors += 1
            }
        }
        if eof && (last.end == bound || expected > bound + 1) {
            word.flag("truncated")
            if last.end == bound { word.flag("missingReturn") }
        }
        if word.errors.isEmpty { valid += 1 }
        var event = LogicEvent(first: word.first, count: end - word.first,
                               kind: word.bits == 32 && word.uncertain == 0 ? "word" : "partial",
                               value: "", errors: word.errors)
        if output.wantsEvent { word.format(&event, period: period) }
        output.append(event)
        word = ARINCWord()
    }
}
