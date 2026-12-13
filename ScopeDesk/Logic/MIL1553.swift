import Foundation

extension LogicDecode {
    /// Passive 1553B baseband observation. The two inputs indicate positive
    /// and negative excursions of a single differential signal.
    static func mil1553(_ data: LogicSignal, secondary: LogicSignal, options: LogicOptions,
                        offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        let baud = options.baud ?? 1_000_000
        guard options.bus == .mil1553, data.count == secondary.count,
              (1...Waveform.maxSamples).contains(data.count), data.rateHz == secondary.rateHz,
              data.rateHz.isFinite, (999_000...1_001_000).contains(baud),
              (4...Double(Waveform.maxSamples)).contains(data.rateHz / baud),
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("MIL-STD-1553 requires two signals with the same length and sample rate, 1 Mbit/s (±0.1%), at least 4 samples per bit, and a valid page range."))
        }
        var levels = [UInt8]()
        levels.reserveCapacity(data.count)
        var conflicts = 0
        for i in data.bits.indices {
            let p = data.bits[i], n = secondary.bits[i]
            guard p <= 1 && n <= 1 else { throw ScopeError(L("MIL-STD-1553 positive and negative pulse flags must be 0 or 1.")) }
            levels.append(p | n << 1)
            if p == 1 && n == 1 { conflicts += 1 }
        }
        var output = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        let wire = Mux1553.Wire(levels: levels, period: data.rateHz / baud, rate: data.rateHz)
        var decoder = Mux1553.Messages(wire: wire)
        decoder.decode(&output)
        output.baud = baud
        output.details["protocol"] = "MIL-STD-1553B"
        output.details["baudSource"] = options.baud == nil ? "nominal" : "specified"
        output.details["samplesPerBit"] = String(wire.period)
        output.details["invalidSamples"] = String(conflicts)
        if output.total == 0 { output.details["reason"] = "noSync" }
        return output
    }

    static func mil1553Example() -> [String: [UInt8]] {
        // 20 MS/s. Two ordinary telemetry messages. A six-microsecond
        // quiet interval gives eight microseconds between reference edges.
        var positive = [UInt8](), negative = [UInt8]()
        func idle(_ n: Int) {
            positive += repeatElement(0, count: n)
            negative += repeatElement(0, count: n)
        }
        func pulse(_ plus: Bool, _ n: Int) {
            positive += repeatElement(plus ? 1 : 0, count: n)
            negative += repeatElement(plus ? 0 : 1, count: n)
        }
        func word(_ value: Int, data: Bool = false) {
            pulse(!data, 30)
            pulse(data, 30)
            let payload = (value << 1) | (value.nonzeroBitCount.isMultiple(of: 2) ? 1 : 0)
            for i in (0...16).reversed() {
                let one = payload & (1 << i) != 0
                pulse(one, 10)
                pulse(!one, 10)
            }
        }
        idle(160)
        word(0x1842)
        word(0x1234, data: true)
        word(0xabcd, data: true)
        idle(120)
        word(0x1800)
        idle(160)
        word(0x2c82)
        idle(120)
        word(0x2900)
        word(0x00ff, data: true)
        word(0x8001, data: true)
        idle(160)
        return ["A0": positive, "A1": negative]
    }
}

private enum Mux1553 {
    struct Word {
        let first: Int, end: Int, dataSync: Bool
        var syncCenter: Double, parityCenter: Double
        var raw: Int?, parity: Int?, decoded = 0
        var errors = [String]()
        var parityOK: Bool? {
            guard let raw, let parity else { return nil }
            return !(raw.nonzeroBitCount + parity).isMultiple(of: 2)
        }
        var statusShape: Bool {
            // Instrumentation and the three reserved status bits are zero.
            guard let raw else { return false }
            return raw & 0x02e0 == 0 && raw >> 11 != 31
        }
    }

    struct Wire {
        let levels: [UInt8]
        let period: Double, rate: Double
        var cursor = 0, prediction: Double?
        var half: Double { period / 2 }
        // Endpoints are quantized independently. Include roundoff from
        // subtracting two absolute timestamps at the one-sample boundary.
        var tolerance: Double { max(1, 0.12 * period) + 1e-8 }

        /// The sync has three half cells of each polarity. Adjacent parity
        /// and payload bits can each extend a lobe by half a bit. Prefer a
        /// known boundary, then recover from the central polarity reversal.
        mutating func next() -> Word? {
            let size = levels.count
            guard cursor < size else { return nil }
            var i = cursor
            if let expected = prediction, levels[cursor] != 0, matches(expected, relaxed: true) {
                return take(expected)
            }
            while i < size {
                guard levels[i] == 1 || levels[i] == 2 else { i += 1; continue }
                let start = i, polarity = levels[i]
                while i < size && levels[i] == polarity { i += 1 }
                let width = Double(i - start)
                let anchored = start == cursor || levels[start - 1] == 0
                if anchored && width >= period * 0.65 && matches(Double(start), relaxed: true) {
                    return take(Double(start))
                }
                guard width >= 1.5 * period - tolerance else { continue }
                var right = i
                while right < size && levels[right] == 0 && Double(right - i) < tolerance { right += 1 }
                guard right < size, levels[right] == 3 - polarity else { continue }
                let origin = Double(i + right) / 2 - 1.5 * period
                guard origin >= Double(cursor) - 0.5, matches(origin, relaxed: false) else { continue }
                return take(max(origin, Double(cursor)))
            }
            cursor = size
            return nil
        }

        /// Require evidence of both sync lobes. A clipped final sync can
        /// still produce a partial event once both polarities are visible.
        func matches(_ origin: Double, relaxed: Bool) -> Bool {
            var positive = 0, negative = 0, available = 0
            for j in 0..<6 {
                let i = Int(origin + (Double(j) + 0.5) * half)
                if i >= levels.count { break }
                let sample = levels[i]
                if sample == (j < 3 ? 1 : 2) { positive += 1 }
                if sample == (j < 3 ? 2 : 1) { negative += 1 }
                available += 1
            }
            let allowed = relaxed && available == 6 ? 1 : 0
            return available >= 4 && max(positive, negative) >= available - allowed
        }

        mutating func take(_ origin: Double) -> Word {
            // Keep fractional timing for the next contiguous word. Small
            // nominal clock offsets are corrected at each sync crossing.
            let target = origin + 1.5 * period
            let center = edge(near: target)
            let drift = center - target
            var adjusted = abs(drift) > 0.6 ? origin + drift : origin
            // At low oversampling a half-cell can shrink to two samples.
            // A single rounded sync edge is then insufficient. Estimate
            // the common phase from the mandatory bit-center crossings.
            if period < 16 {
                var sum = 0.0
                for j in 0...16 {
                    let middle = adjusted + (3.5 + Double(j)) * period
                    sum += edge(near: middle) - middle
                }
                if abs(sum) > 0.2 * 17 { adjusted = max(0, adjusted + sum / 17) }
            }
            let predicted = adjusted + 20 * period
            let first = max(cursor, Int(origin.rounded()))
            let end = min(levels.count, Int(predicted.rounded()))
            var polarity = 0
            for j in 0..<3 {
                let v = levels[Int(origin + (Double(j) + 0.5) * half)]
                if v == 1 { polarity += 1 }
                if v == 2 { polarity -= 1 }
            }
            var word = Word(first: first, end: end, dataSync: polarity < 0, syncCenter: center,
                            parityCenter: edge(near: adjusted + 19.5 * period))
            let lastBit = read(&word, at: adjusted)
            verify(&word, at: adjusted)
            let lost = word.parityCenter + half - Double(levels.count)
            if !lastBit || (predicted > Double(levels.count) && lost > 0.5 + period * 0.00051) {
                word.errors.append("truncated")
            }
            cursor = end
            prediction = predicted
            return word
        }

        func edge(near target: Double) -> Double {
            let lo = max(0, Int((target - tolerance).rounded()) - 1)
            let hi = min(levels.count - 1, Int((target + tolerance).rounded()))
            guard lo < hi else { return target }
            var previous: Int?, closest: Double?
            for i in lo...hi where levels[i] == 1 || levels[i] == 2 {
                if let previous, levels[previous] != levels[i] {
                    let edge = Double(previous + 1 + i) / 2
                    if abs(edge - target) < abs((closest ?? .infinity) - target) { closest = edge }
                }
                previous = i
            }
            return closest ?? target
        }

        func read(_ word: inout Word, at origin: Double) -> Bool {
            var raw = 0, malformed = false
            for j in 0...16 {
                let base = origin + Double(3 + j) * period
                let i = Int(base + 0.25 * period), k = Int(base + 0.75 * period)
                guard k < levels.count else { return false }
                let left = levels[i], right = levels[k]
                guard (left == 1 && right == 2) || (left == 2 && right == 1) else {
                    if !malformed { word.errors.append("manchester") }
                    malformed = true
                    continue
                }
                let bit = left == 1 ? 1 : 0
                if j < 16 {
                    raw = (raw << 1) | bit
                    word.decoded += 1
                    if word.decoded == 16 { word.raw = raw }
                } else { word.parity = bit }
            }
            if word.parityOK == false { word.errors.append("parity") }
            return true
        }

        /// Check the whole waveform, not just the two sample centers. Brief
        /// zero levels at crossings are allowed. Simultaneous indications
        /// are always invalid, even if no center sample is affected.
        func verify(_ word: inout Word, at origin: Double) {
            var conflict = false, missing = false, timing = false, sync = false
            var idle = 0
            var last: Int?, lastBoundary = -1
            for i in word.first..<word.end {
                let v = levels[i]
                if v == 3 { conflict = true; continue }
                if v == 0 { idle += 1; continue }
                if let last {
                    if Double(idle) > tolerance || (idle > 0 && levels[last] == v) { missing = true }
                    if levels[last] != v {
                        let crossing = Double(last + 1 + i) / 2
                        let j = Int(((crossing - origin) / half).rounded())
                        if abs(crossing - origin - Double(j) * half) > tolerance ||
                            j == lastBoundary { timing = true }
                        if (1..<6).contains(j) && j != 3 { sync = true }
                        lastBoundary = j
                    }
                } else if Double(i - word.first) > tolerance { missing = true }
                last = i
                idle = 0
            }
            if Double(idle) > tolerance { missing = true }
            for j in 0..<6 {
                let i = Int(origin + (Double(j) + 0.5) * half)
                if i >= word.end { break }
                let expected: UInt8 = (j < 3) == word.dataSync ? 2 : 1
                if levels[i] != expected { sync = true }
            }
            if sync { word.errors.append("sync") }
            if conflict { word.errors.append("invalidLevel") }
            if missing { word.errors.append("zeroLevel") }
            if timing { word.errors.append("timing") }
        }
    }

    struct Command {
        let rt: Int, transmit: Bool, address: Int, code: Int
        var mode: Bool { address == 0 || address == 31 }
        var broadcast: Bool { rt == 31 }
        var count: Int { mode ? (code < 16 ? 0 : 1) : code == 0 ? 32 : code }
        var error: String? {
            if mode {
                if (9...15).contains(code) || code > 21 { return "reservedMode" }
                let expectsTransmit = ![17,20,21].contains(code)
                if transmit != expectsTransmit { return "modeDirection" }
                if broadcast && !(code == 1 || (3...8).contains(code) || [17,20,21].contains(code)) {
                    return "broadcast"
                }
            } else if broadcast && transmit { return "broadcast" }
            return nil
        }

        init(_ raw: Int) {
            rt = raw >> 11
            transmit = raw & 1024 != 0
            address = (raw >> 5) & 31
            code = raw & 31
        }
    }

    struct Part {
        let word: Word
        var kind: String
        var index: Int?
        var errors = [String]()
        var responseUS: Double?, gapUS: Double?, intervalUS: Double?
        var valid: Bool { word.errors.isEmpty && errors.isEmpty }

        func event(_ detailed: Bool) -> LogicEvent {
            var event = LogicEvent(first: word.first, count: word.end - word.first,
                                   kind: word.errors.contains("truncated") ? "partial" : kind,
                                   value: "", errors: word.errors + errors)
            guard detailed else { return event }
            var fields = ["sync": word.dataSync ? "data" : "commandStatus",
                          "decodedBits": String(word.decoded)]
            if let parity = word.parity { fields["parity"] = String(parity) }
            if let ok = word.parityOK { fields["parityOK"] = String(ok) }
            if let index { fields["dataIndex"] = String(index) }
            if let responseUS { fields["responseUS"] = String(responseUS) }
            if let gapUS { fields["idleUS"] = String(gapUS) }
            if let intervalUS { fields["intermessageUS"] = String(intervalUS) }
            event.value = kind
            if let raw = word.raw {
                let hex = String(format: "0x%04X", raw)
                event.bytes = [raw >> 8, raw & 255]
                event.value += " \(hex)"
                fields["word"] = hex
                if kind != "data" { fields["rt"] = String(raw >> 11) }
                if kind == "command" {
                    let c = Command(raw)
                    fields["tr"] = c.transmit ? "1" : "0"
                    fields["subaddress"] = String(c.address)
                    fields["wordCount"] = String(c.count)
                    fields["broadcast"] = String(c.broadcast)
                    if c.mode { fields["modeCode"] = String(c.code) }
                    event.value += " RT\(c.rt) \(c.transmit ? "TX" : "RX")"
                    event.value += c.mode ? " mode \(c.code)" : " SA\(c.address) ×\(c.count)"
                } else if kind == "status" {
                    for (name, shift) in [("messageError",10), ("instrumentation",9), ("serviceRequest",8),
                                          ("broadcastReceived",4), ("busy",3), ("subsystemFlag",2),
                                          ("dynamicBusControlAcceptance",1), ("terminalFlag",0)] {
                        fields[name] = String(raw & (1 << shift) != 0)
                    }
                    event.value += " RT\(raw >> 11)"
                }
            }
            event.fields = fields
            return event
        }
    }

    /// Command and status share a sync. Keep one bounded transaction plus
    /// a lookahead word to identify the two-command RT-to-RT format, and
    /// leave isolated, status-shaped words explicitly ambiguous.
    struct Messages {
        var wire: Wire
        var head: Word?, previous: Word?
        var validWords = 0, validFrames = 0, messages = 0, ambiguous = 0, parityErrors = 0
        var commands = 0, statuses = 0, payloads = 0
        var epsilonUS: Double { 1_000_000 / wire.rate }
        var contiguous: Double { wire.tolerance }

        mutating func pop() -> Word {
            let current = head!
            head = wire.next()
            return current
        }

        func elapsed(_ previous: Word, _ current: Word) -> Double {
            (current.syncCenter - previous.parityCenter) * 1_000_000 / wire.rate
        }

        func following(_ word: Word, _ kind: String, _ prior: Word, contiguous: Bool) -> Part {
            let gap = Double(word.first - prior.end)
            var part = Part(word: word, kind: kind, gapUS: gap * 1_000_000 / wire.rate)
            if contiguous && gap > self.contiguous { part.errors.append("wordGap") }
            return part
        }

        mutating func status(_ rt: Int, _ parts: inout [Part]) -> Bool {
            let last = parts.last!.word
            guard let candidate = head, !candidate.dataSync else {
                parts[0].errors.append("missingStatus")
                return false
            }
            let response = elapsed(last, candidate)
            // A clear new command after a gap is not a damaged status.
            if let raw = candidate.raw {
                let plausibleCommand = Command(raw).error == nil
                if plausibleCommand && (response > 14 + epsilonUS || !candidate.statusShape && raw >> 11 != rt) {
                    parts[0].errors.append("missingStatus")
                    return false
                }
            }
            let word = pop()
            var part = following(word, "status", last, contiguous: false)
            part.responseUS = response
            if response < 4 - epsilonUS || response > 12 + epsilonUS { part.errors.append("responseTime") }
            if let raw = word.raw {
                if raw >> 11 != rt { part.errors.append("rtMismatch") }
                if raw & 0x02e0 != 0 { part.errors.append("statusReserved") }
            }
            parts.append(part)
            // A busy or message-error response need not be followed by data.
            return word.raw.map { $0 & 0x0408 == 0 } ?? false
        }

        mutating func data(_ count: Int, _ parts: inout [Part]) {
            for i in 0..<count {
                guard head?.dataSync == true else {
                    parts[0].errors.append("missingData")
                    break
                }
                var part = following(pop(), "data", parts.last!.word, contiguous: true)
                part.index = i
                parts.append(part)
            }
            if head?.dataSync == true && count > 0 { parts[0].errors.append("wordCount") }
        }

        mutating func emit(_ part: Part, _ out: inout LogicOutput,
                           message: Int? = nil, direction: String? = nil, source: Command? = nil,
                           receiver: Command? = nil, complete: Bool = false) {
            if part.word.errors.isEmpty { validWords += 1 }
            if part.word.parityOK == false { parityErrors += 1 }
            switch part.kind {
            case "command": commands += 1
            case "status": statuses += 1
            case "data": payloads += 1
            default: ambiguous += 1
            }
            var event = part.event(out.wantsEvent)
            if out.wantsEvent, let message, let direction {
                event.fields["messageIndex"] = String(message)
                event.fields["messageOK"] = String(complete)
                event.fields["direction"] = direction
                if let receiver { event.fields["receiverRT"] = String(receiver.rt) }
                if let source {
                    if source.transmit && source.count > 0 { event.fields["transmitterRT"] = String(source.rt) }
                    if part.kind == "data" {
                        event.fields["rt"] = String(source.rt)
                        event.fields["subaddress"] = String(source.address)
                        event.fields["wordCount"] = String(source.count)
                    }
                }
            }
            out.append(event)
        }

        mutating func decode(_ out: inout LogicOutput) {
            head = wire.next()
            while head != nil {
                let first = pop()
                guard !first.dataSync, let raw = first.raw else {
                    emit(Part(word: first, kind: first.dataSync ? "data" : "commandOrStatus"), &out)
                    previous = nil
                    continue
                }
                let command = Command(raw)
                guard first.errors.isEmpty, command.error == nil else {
                    var item = Part(word: first, kind: first.statusShape ? "commandOrStatus" : "command")
                    if let error = command.error, !first.statusShape { item.errors.append(error) }
                    emit(item, &out)
                    previous = nil
                    continue
                }
                var parts = [Part(word: first, kind: "command")]
                var tx: Command?
                if !command.mode, !command.transmit, let next = head, !next.dataSync,
                   let nextRaw = next.raw, Double(next.first - first.end) <= contiguous {
                    let second = Command(nextRaw)
                    if second.transmit && !second.mode && !second.broadcast && next.errors.isEmpty {
                        tx = second
                        let word = pop()
                        parts.append(following(word, "command", first, contiguous: true))
                        if second.count != command.count { parts[1].errors.append("wordCount") }
                    }
                }
                let source = tx ?? command
                if source.transmit {
                    if !source.broadcast && status(source.rt, &parts) {
                        data(source.count, &parts)
                        if tx != nil && !command.broadcast { _ = status(command.rt, &parts) }
                    }
                } else {
                    data(source.count, &parts)
                    if !source.broadcast { _ = status(source.rt, &parts) }
                }
                if first.statusShape && !parts.dropFirst().contains(where: { $0.kind == "status" }) {
                    // A clipped transfer may start with a status followed
                    // by data. Its low bits are not necessarily a command.
                    for part in parts {
                        emit(Part(word: part.word, kind: part.kind == "data" ? "data" : "commandOrStatus"), &out)
                    }
                    previous = nil
                    continue
                }
                if let previous {
                    let interval = elapsed(previous, first)
                    parts[0].intervalUS = interval
                    parts[0].gapUS = Double(first.first - previous.end) * 1_000_000 / wire.rate
                    if interval < 4 - epsilonUS { parts[0].errors.append("intermessageGap") }
                }
                let complete = parts.allSatisfy(\.valid)
                let fromRT = command.transmit && command.count > 0
                let direction = tx != nil ? "RT-to-RT" : fromRT ? "RT-to-BC" : "BC-to-RT"
                for part in parts {
                    emit(part, &out, message: messages, direction: direction, source: source,
                         receiver: fromRT ? nil : command, complete: complete)
                }
                previous = parts.last?.word
                messages += 1
                if complete { validFrames += 1 }
            }
            out.details = ["validWords": String(validWords), "validFrames": String(validFrames),
                           "messages": String(messages), "commands": String(commands),
                           "statuses": String(statuses), "dataWords": String(payloads),
                           "ambiguous": String(ambiguous), "parityErrors": String(parityErrors)]
            let good = Double(out.total - out.errorCount) / Double(max(1, out.total))
            if validFrames > 0 {
                let valid = Double(validFrames) / Double(max(1, messages))
                out.confidence = min(0.99, 0.45 * good + 0.5 * valid + (validFrames > 1 ? 0.04 : 0))
            } else if validWords > 0 { out.confidence = (validWords > 1 ? 0.6 : 0.35) * good }
            else if out.total > 0 { out.confidence = 0.06 }
        }
    }
}
