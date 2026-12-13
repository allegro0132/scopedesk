import Foundation

extension LogicDecode {
    /// Passive capture only. SWD uses SWDIO/SWCLK. JTAG adds TDO and TMS.
    static func debugPort(_ data: LogicSignal, clock: LogicSignal, secondary: LogicSignal?, select: LogicSignal?,
                          options: LogicOptions, offset: Int, limit: Int,
                          consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard (1...Waveform.maxSamples).contains(data.count), data.rateHz.isFinite, data.rateHz > 0,
              (Double(data.count) / data.rateHz).isFinite,
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit),
              [data, clock, secondary, select].compactMap({ $0 }).allSatisfy({
                  $0.count == data.count && $0.rateHz == data.rateHz && $0.bits.allSatisfy { $0 < 2 }
              }) else { throw ScopeError(L("Debug ports require logic inputs of equal length on the same timebase and a valid page range.")) }
        let timing = PortClock(clock)
        var result = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        switch options.bus {
        case .swd:
            guard (1...4).contains(options.turnaround) else { throw ScopeError(L("SWD turnaround must take 1 to 4 clock cycles.")) }
            var swd = SWD(line: data, clock: timing, trn: options.turnaround)
            swd.decode(&result)
        case .jtag:
            guard let secondary, let select else { throw ScopeError(L("JTAG requires all four signals (TDI, TCK, TDO, and TMS).")) }
            var tap = TAP(tdi: data, tdo: secondary, tms: select, clock: timing)
            tap.decode(&result)
        default: throw ScopeError(L("Select SWD or JTAG."))
        }
        result.baud = timing.rate
        result.details["sampleEdge"] = "rising"
        result.details["clockCycles"] = String(timing.count)
        if let rate = timing.rate {
            result.details["baudSource"] = "clock"
            result.details["samplesPerBit"] = String(clock.rateHz / rate)
        }
        if timing.count == 0 { result.details["reason"] = "noClock" }
        return result
    }

    static func debugPortExample(_ bus: LogicBus) -> [String: [UInt8]] {
        // All four traces use a 10 MS/s timebase and 1 MHz clock.
        var input = [UInt8](), output = [UInt8](), mode = [UInt8]()
        func bits(_ n: Int, _ width: Int) -> [UInt8] { (0..<width).map { UInt8((n >> $0) & 1) } }
        switch bus {
        case .swd:
            input = [UInt8](repeating: 1, count: 56)
            input += bits(0xe79e, 16)
            input += [UInt8](repeating: 1, count: 56) + [0,0]
            for (request, value) in [(0xa5,0x2ba01477), (0xb1,0xf0), (0x9f,0), (0xbd,0x24770011)] {
                input += bits(request, 8) + [1,1,0,0] // turnaround and OK
                if request & 4 == 0 { input.append(1) }
                input += bits(value, 32) + [UInt8(value.nonzeroBitCount & 1)]
                if request & 4 != 0 { input.append(1) }
            }
            input += [UInt8](repeating: 0, count: 8)
        case .jtag:
            func clocks(_ tms: [UInt8]) {
                mode += tms
                input += repeatElement(0, count: tms.count)
                output += repeatElement(0, count: tms.count)
            }
            func shift(_ width: Int, _ tdi: Int, _ tdo: Int) {
                mode += Array(repeating: 0, count: width - 1) + [1]
                input += bits(tdi, width)
                output += bits(tdo, width)
                clocks([1,0]) // update, then idle
            }
            clocks([1,1,1,1,1,1,0])
            clocks([1,0,0])
            shift(32, 0, 0x03822093)
            clocks([1,1,0,0])
            shift(6, 0x3f, 1)
            clocks([1,0,0])
            shift(1, 1, 0)
        default: return [:]
        }
        var channels = ["A0": input.flatMap { [UInt8](repeating: $0, count: 10) },
                        "A1": (0..<(input.count * 10)).map { UInt8(($0 / 5) % 2) }]
        if bus == .jtag {
            channels["B0"] = output.flatMap { [UInt8](repeating: $0, count: 10) }
            channels["B1"] = mode.flatMap { [UInt8](repeating: $0, count: 10) }
        }
        return channels
    }
}

/// Rising edges alternate with falling edges. Index the existing edge
/// buffer directly, without allocating a second full-sized clock trace.
private struct PortClock {
    let signal: LogicSignal
    let start: Int, count: Int
    let rate: Double?

    init(_ clock: LogicSignal) {
        signal = clock
        start = clock[0] ? 1 : 0
        count = (clock.edges.count + 1 - start) / 2
        var histogram = [Int: Int]()
        for i in stride(from: start + 2, to: clock.edges.count, by: 2) {
            histogram[clock.edges[i] - clock.edges[i - 2], default: 0] += 1
        }
        var left = count / 2
        var period: Int?
        for (cycles, n) in histogram.sorted(by: { $0.key < $1.key }) {
            left -= n
            if left <= 0 { period = cycles; break }
        }
        rate = period.map { clock.rateHz / Double($0) }
    }

    subscript(_ i: Int) -> Int { signal.edges[start + i * 2] }

    func emit(_ out: inout LogicOutput, _ range: Range<Int>, kind: String, errors: [String] = [],
              format: (inout LogicEvent) -> Void) {
        let first = self[range.lowerBound]
        var event = LogicEvent(first: first, count: self[range.upperBound - 1] - first + 1,
                               kind: kind, value: "", errors: errors)
        if out.wantsEvent {
            event.fields["cycles"] = String(range.count)
            format(&event)
        }
        out.append(event)
    }
}

private func portHex(_ n: Int, _ width: Int = 8) -> String { String(format: "0x%0*X", width, n) }

private struct SWD {
    let line: LogicSignal, clock: PortClock, trn: Int
    var selection: Int?, pending: AP?, returned: AP?
    var overrun = false, active = true, afterReset = false
    var verified = 0, waits = 0, faults = 0, invalid = 0
    var resets = 0, switches = 0, parityErrors = 0, unframed = 0

    struct AP {
        let selection: Int?, offset: Int
        var address: Int? { selection.map { ($0 & 0xf0) | offset } }
        var hint: String? {
            guard let address else { return nil }
            switch address {
            case 0x00: return "CSW"
            case 0x04: return "TAR"
            case 0x08: return "TARHI"
            case 0x0c: return "DRW"
            case 0x10...0x1c: return "BD\((address - 16) / 4)"
            case 0xf0: return "BASE2"
            case 0xf4: return "CFG"
            case 0xf8: return "BASE"
            case 0xfc: return "IDR"
            default: return nil
            }
        }
        var description: String {
            guard let selection, let address else { return "AP[?]+\(portHex(offset, 1))" }
            return "AP[\(selection >> 24)]+\(portHex(address, 2))"
        }
    }

    func bit(_ index: Int) -> Bool { line[clock[index]] }

    func word(_ index: Int, _ length: Int, before: Bool = false) -> Int {
        var value = 0
        for j in 0..<length { value |= Int(line.bits[clock[index + j] - (before ? 1 : 0)]) << j }
        return value
    }

    mutating func clear() {
        selection = nil
        pending = nil
        returned = nil
        overrun = false
    }

    /// The 128-bit Selection Alert data is listed LSB-first by 32-bit word,
    /// while activation codes in the Arm specification are printed MSB-first.
    func mode(_ start: Int, high: Int) -> (String, Int, Bool)? {
        let available = clock.count - start
        if high >= 50 && available >= 16 {
            switch word(start, 16) {
            case 0xe79e: return ("JTAG-to-SWD", 16, true)
            case 0xe73c: return ("SWD-to-JTAG", 16, false)
            case 0xe3bc: return ("SWD-to-Dormant", 16, false)
            default: break
            }
        }
        if high >= 8 && available >= 140 && word(start, 32) == 0x6209f392 &&
            word(start + 32, 32) == 0x86852d95 && word(start + 64, 32) == 0xe3ddafe9 &&
            word(start + 96, 32) == 0x19bc0ea2 {
            switch word(start + 132, 8) {
            case 0x1a: return ("Dormant-to-SWD", 140, true)
            case 0x0a: return ("Dormant-to-JTAG", 140, false)
            default: break
            }
        }
        return nil
    }

    mutating func decode(_ out: inout LogicOutput) {
        var i = 0, aligned = true
        while i < clock.count {
            guard bit(i) else { i += 1; continue }
            var next = i + 1
            while next < clock.count && bit(next) { next += 1 }
            let high = next - i
            if high >= 8 {
                let transition = mode(next, high: high)
                if high >= 50 {
                    let idle = next + 1 < clock.count && !bit(next) && !bit(next + 1)
                    clock.emit(&out, i..<next, kind: "reset") { event in
                        event.fields["idleConfirmed"] = String(idle && transition == nil)
                        event.value = "SWD line high × \(high)"
                    }
                    resets += 1
                    clear()
                    afterReset = true
                    aligned = true
                }
                if let (name, length, swd) = transition {
                    clock.emit(&out, next..<(next + length), kind: "mode") { event in
                        event.fields["mode"] = name
                        event.fields["code"] = length == 16 ? portHex(word(next, 16), 4) :
                            portHex(word(next + 132, 8), 2)
                        event.value = name
                    }
                    clear()
                    switches += 1
                    active = swd
                    afterReset = false
                    aligned = true
                    i = next + length
                    continue
                }
                if high >= 50 { i = next; continue }
                // The end of a run might also be the start of a request.
                unframed += high - 6
                i = next - 6
                aligned = false
                continue
            }
            guard active else { i = next; continue }
            if clock.count - i < 8 {
                if aligned {
                    clock.emit(&out, i..<clock.count, kind: "partial", errors: ["truncated"]) { $0.value = "SWD" }
                    invalid += 1
                }
                break
            }
            let request = word(i, 8)
            let framing = request & 0xc0 == 0x80
            let parity = (request & 0x3e).nonzeroBitCount.isMultiple(of: 2)
            guard (framing && parity) || (aligned && (framing || parity)) else {
                aligned = false
                unframed += 1
                i += 1
                continue
            }
            i = transfer(i, request, &out)
            aligned = true
        }
        out.details = ["protocol": "SWD", "turnaround": String(trn), "validFrames": String(verified),
                       "resets": String(resets), "modeSwitches": String(switches), "wait": String(waits),
                       "fault": String(faults), "parityErrors": String(parityErrors), "unframedOnes": String(unframed)]
        let good = verified + waits + faults
        let quality = Double(good) / Double(max(1, good + invalid + unframed / 4))
        if verified > 0 {
            out.confidence = min(0.99, quality * 0.9 + (resets > 0 ? 0.05 : 0) + (verified > 1 ? 0.04 : 0))
        } else if switches > 0 { out.confidence = 0.81 }
        else if good > 0 { out.confidence = (resets > 0 ? 0.72 : 0.45) * quality }
        else if resets > 0 || invalid > 0 { out.confidence = 0.12 }
    }

    func dpName(_ offset: Int, _ read: Bool) -> String {
        switch offset {
        case 0: return read ? "DPIDR" : "ABORT"
        case 4:
            let names = ["CTRL/STAT", "DLCR", "TARGETID", "DLPIDR", "EVENTSTAT"]
            let bank = (selection ?? 0) & 15
            return bank < names.count ? names[bank] : "DPBANK"
        case 8: return read ? "RESEND" : "SELECT"
        default: return read ? "RDBUFF" : "TARGETSEL"
        }
    }

    mutating func transfer(_ start: Int, _ request: Int, _ out: inout LogicOutput) -> Int {
        let read = request & 4 != 0, ap = request & 2 != 0, offset = (request >> 1) & 12
        let target = !ap && !read && offset == 12
        let selected = AP(selection: selection, offset: offset)
        let name = ap ? selected.hint ?? "AP" : dpName(offset, read)
        let ackStart = start + 8 + trn
        // The target changes SWDIO on rising edges. Prefer the level just
        // before the edge for target bits. Some digital exports instead
        // change every bit at its sampling timestamp, including host bits.
        let before = (1..<8).allSatisfy { i in
            let sample = clock[start + i]
            return line[sample] == line[sample - 1]
        }
        let ack = ackStart + 3 <= clock.count ? word(ackStart, 3, before: before) : nil
        let ok = ack == 1 || target
        let dummy = overrun && (ack == 2 || ack == 4) && !target
        let response = target ? "ignored" : ack == 1 ? "OK" : ack == 2 ? "WAIT" : ack == 4 ? "FAULT" : "invalid"
        let phase = ackStart + 3 + (read ? 0 : trn)
        let end = ackStart + 3 + trn + (ok || dummy ? 33 : 0)
        var value: Int?, dataParity: Bool?
        var errors = [String]()
        let requestParity = (request & 0x3e).nonzeroBitCount.isMultiple(of: 2)
        if !requestParity { errors.append("requestParity") }
        if request & 64 != 0 { errors.append("stop") }
        if request & 128 == 0 { errors.append("park") }
        if ack != nil && response == "invalid" { errors.append("ack") }
        if ok && phase + 33 <= clock.count {
            let raw = word(phase, 32, before: read && before)
            let parity = word(phase + 32, 1, before: read && before)
            value = raw
            dataParity = parity == raw.nonzeroBitCount & 1
            if dataParity == false { errors.append("dataParity") }
        }
        if end > clock.count { errors.append("truncated") }
        let valid = errors.isEmpty
        if !requestParity || dataParity == false { parityErrors += 1 }
        if !valid { invalid += 1 }
        else if response == "OK" { verified += 1 }
        else if response == "WAIT" { waits += 1 }
        else if response == "FAULT" { faults += 1; errors.append("fault") }
        let finish = min(clock.count, end)
        let kind = end > clock.count ? "partial" : read ? "read" : "write"
        let resultFor = ap || name == "RDBUFF" ? pending : returned
        clock.emit(&out, start..<finish, kind: kind, errors: errors) { event in
            event.value = "\(ap ? "AP" : "DP") \(read ? "R" : "W") \(name)"
            var fields = ["port": ap ? "AP" : "DP", "register": name, "address": portHex(offset, 1),
                          "request": portHex(request, 2), "requestParityOK": String(requestParity),
                          "turnaround": String(trn), "direction": read ? "read" : "write"]
            if let ack {
                fields["ack"] = response
                fields["ackRaw"] = String(ack)
                if !ok { event.value += " \(response)" }
            }
            if target { fields["afterReset"] = String(afterReset) }
            if dummy { fields["dummyData"] = "true" }
            if ap {
                fields["posted"] = String(read)
                if name != "AP" && name != "IDR" { fields["registerBasis"] = "MEM-AP" }
                if let address = selected.address { fields["apAddress"] = portHex(address, 2) }
            } else if offset == 4 { fields["bankAssumed"] = String(selection == nil) }
            if let bank = name == "SELECT" && valid ? value : selection {
                fields["apSel"] = String(bank >> 24)
                fields["apBank"] = String((bank >> 4) & 15)
                fields["dpBank"] = String(bank & 15)
            }
            if let value, let dataParity {
                fields["data"] = portHex(value)
                fields["dataParityOK"] = String(dataParity)
                event.bytes = (0..<4).map { (value >> ($0 * 8)) & 255 }
                if read && (ap || name == "RDBUFF" || name == "RESEND") {
                    fields["dataFor"] = resultFor?.description ?? "unknown"
                    fields["resultRegister"] = resultFor?.hint
                    event.value += " ← \(fields["dataFor"] ?? "unknown")"
                }
                event.value += " \(portHex(value))"
            }
            event.fields.merge(fields) { _, new in new }
        }
        afterReset = false
        if !valid {
            pending = nil
            returned = nil
            if name == "SELECT" { selection = nil }
        } else if response == "FAULT" { pending = nil }
        else if ok, let value {
            if !read {
                pending = nil
                if name == "SELECT" { selection = value }
                if target { clear() }
            } else if ap || name == "RDBUFF" {
                returned = pending
                pending = ap ? selected : nil
            }
            if !ap && name == "CTRL/STAT" && selection != nil { overrun = value & 1 != 0 }
        }
        return finish
    }
}

private struct TAP {
    let tdi: LogicSignal, tdo: LogicSignal, tms: LogicSignal, clock: PortClock
    var resets = 0, ir = 0, dr = 0, captureMatches = 0, ids = 0
    var truncated = 0, longScans = 0, usefulDR = 0
    var instruction: Scan?
    var defaultInstruction = false, synchronized = false
    var scan = Scan()

    enum State: String {
        case reset, idle, selectDR, captureDR, shiftDR, exit1DR, pauseDR, exit2DR, updateDR
        case selectIR, captureIR, shiftIR, exit1IR, pauseIR, exit2IR, updateIR

        func step(_ high: Bool) -> State {
            switch self {
            case .reset: return high ? .reset : .idle
            case .idle, .updateDR, .updateIR: return high ? .selectDR : .idle
            case .selectDR: return high ? .selectIR : .captureDR
            case .selectIR: return high ? .reset : .captureIR
            case .captureDR, .shiftDR: return high ? .exit1DR : .shiftDR
            case .captureIR, .shiftIR: return high ? .exit1IR : .shiftIR
            case .exit1DR: return high ? .updateDR : .pauseDR
            case .exit1IR: return high ? .updateIR : .pauseIR
            case .pauseDR: return high ? .exit2DR : .pauseDR
            case .pauseIR: return high ? .exit2IR : .pauseIR
            case .exit2DR: return high ? .updateDR : .shiftDR
            case .exit2IR: return high ? .updateIR : .shiftIR
            }
        }
    }

    /// Count the entire scan, while retaining only its first 256 shifted
    /// bits in each direction. The prefix packs the earliest bit into bit 0.
    struct Scan {
        static let limit = 256
        var ir = false, first = 0, last = 0, bits = 0, pauses = 0
        var input = [Int](), output = [Int]()

        mutating func add(_ i: Int, _ tdi: UInt8, _ tdo: UInt8) {
            if bits == 0 { first = i }
            last = i
            if bits < Self.limit {
                let bit = bits & 7
                if bit == 0 { input.append(0); output.append(0) }
                input[bits / 8] |= Int(tdi) << bit
                output[bits / 8] |= Int(tdo) << bit
            }
            bits += 1
        }

        func hex(_ data: [Int]) -> String {
            let digits = data.reversed().map { String(format: "%02X", $0) }.joined()
            return "0x" + digits.suffix((min(Self.limit, bits) + 3) / 4)
        }

        func idCandidates() -> [Int] {
            guard !ir, bits > 0, bits <= Self.limit, bits % 32 == 0 else { return [] }
            var values = [Int]()
            for i in stride(from: 0, to: output.count, by: 4) {
                let word = output[i] | (output[i+1] << 8) | (output[i+2] << 16) | (output[i+3] << 24)
                let manufacturer = (word >> 1) & 127
                guard word & 1 == 1, manufacturer > 0, manufacturer < 127 else { return [] }
                values.append(word)
            }
            return values
        }
    }

    func firstReset() -> Int? {
        var high = 0
        for i in 0..<clock.count {
            high = tms[clock[i]] ? high + 1 : 0
            if high == 5 { return i - 4 }
        }
        return nil
    }

    mutating func reset(_ range: Range<Int>, _ out: inout LogicOutput) {
        resets += 1
        instruction = nil
        defaultInstruction = synchronized
        clock.emit(&out, range, kind: "reset") { event in
            event.value = "Test-Logic-Reset"
            event.fields["synchronized"] = String(synchronized)
        }
    }

    mutating func endScan(_ out: inout LogicOutput, complete: Bool) {
        defer { scan = Scan() }
        guard scan.bits > 0 else { return }
        let marker = scan.ir && scan.bits >= 2 && scan.output[0] & 3 == 1
        let candidates = complete ? scan.idCandidates() : []
        if complete {
            if scan.ir {
                ir += 1
                if marker { captureMatches += 1 }
            } else {
                dr += 1
                if scan.bits == 1 || scan.bits >= 8 { usefulDR += 1 }
                if defaultInstruction { ids += candidates.count }
            }
        } else { truncated += 1 }
        if scan.bits > Scan.limit { longScans += 1 }
        let label = scan.ir ? "IR" : "DR"
        clock.emit(&out, scan.first..<(scan.last + 1), kind: scan.ir ? "ir" : "dr",
                   errors: complete ? [] : ["truncated"]) { event in
            let input = scan.hex(scan.input), output = scan.hex(scan.output)
            event.fields["register"] = label
            event.fields["bits"] = String(scan.bits)
            event.fields["pauses"] = String(scan.pauses)
            event.fields["tdi"] = input
            event.fields["tdo"] = output
            event.fields["shownBits"] = String(min(Scan.limit, scan.bits))
            event.fields["previewLimited"] = String(scan.bits > Scan.limit)
            event.fields["updated"] = String(complete)
            event.fields["synchronized"] = String(synchronized)
            event.bytes = scan.output
            event.value = "\(label) \(scan.bits) bit  \(input) → \(output)"
            if scan.ir {
                event.fields["capture01"] = String(marker)
            } else if let instruction {
                event.fields["instruction"] = instruction.hex(instruction.input)
            }
            if let id = candidates.first {
                let key = defaultInstruction ? "idcode" : "idcodeCandidate"
                event.fields[key] = candidates.map { portHex($0) }.joined(separator: ",")
                event.fields["idEvidence"] = defaultInstruction ? "afterReset" : "shapeOnly"
                if candidates.count == 1 {
                    event.fields["version"] = String(id >> 28)
                    event.fields["part"] = portHex((id >> 12) & 0xffff, 4)
                    event.fields["manufacturerCode"] = portHex((id >> 1) & 0x7ff, 3)
                }
            }
        }
        if complete && scan.ir {
            defaultInstruction = false
            instruction = scan.bits <= Scan.limit ? scan : nil
        }
    }

    mutating func decode(_ out: inout LogicOutput) {
        let lock = firstReset()
        var state = State.idle
        var i = 0
        if let lock {
            i = lock + 5
            while i < clock.count && tms[clock[i]] { i += 1 }
            synchronized = true
            reset(lock..<i, &out)
            state = .reset
        }
        while i < clock.count {
            let sample = clock[i]
            let next = state.step(tms[sample])
            // TMS selects the state *after* this rising edge. The bit
            // shifted out while exiting Shift-IR/DR is part of the scan.
            if state == .shiftIR || state == .shiftDR {
                scan.add(i, tdi.bits[sample], tdo.bits[sample])
            }
            if next == .captureIR || next == .captureDR {
                scan = Scan(ir: next == .captureIR)
            }
            if state == .exit1IR && next == .pauseIR || state == .exit1DR && next == .pauseDR {
                scan.pauses += 1
            }
            if next == .updateIR || next == .updateDR { endScan(&out, complete: true) }
            if next == .reset && state != .reset {
                let first = i - 2
                while i + 1 < clock.count && tms[clock[i + 1]] { i += 1 }
                reset(first..<(i + 1), &out)
            }
            state = next
            i += 1
        }
        if scan.bits > 0 { endScan(&out, complete: false) }
        out.details = ["protocol": "JTAG", "resets": String(resets), "irScans": String(ir),
                       "drScans": String(dr), "validFrames": String(ir + dr), "idcodes": String(ids),
                       "captureIRMatches": String(captureMatches), "previewLimited": String(longScans),
                       "initialState": synchronized ? "observedReset" : "assumedIdle",
                       "skippedCycles": String(lock ?? 0), "finalState": state.rawValue]
        // Arbitrary TMS activity traverses valid TAP states. Require
        // independent evidence before scoring it as an identification.
        let quality = Double(captureMatches + usefulDR) / Double(max(1, ir + dr + truncated))
        if ids > 0 && quality >= 0.5 { out.confidence = min(0.99, 0.82 + 0.17 * quality) }
        else if synchronized && ir > 0 && captureMatches * 2 >= ir && usefulDR > 0 {
            out.confidence = 0.34 + 0.56 * quality
        }
        else if ir + dr > 0 { out.confidence = 0.18 + 0.40 * quality }
        else if resets > 0 || truncated > 0 { out.confidence = 0.12 }
    }
}
