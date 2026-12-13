import Foundation

extension LogicDecode {
    static func peripheral(_ data: LogicSignal, clock: LogicSignal?, select: LogicSignal?,
                           options: LogicOptions, offset: Int, limit: Int) throws -> LogicOutput {
        guard (1...Waveform.maxSamples).contains(data.count), (0...4096).contains(limit), offset >= 0,
              data.rateHz.isFinite, data.rateHz > 0, data.rateHz <= 1e15,
              (Double(data.count) / data.rateHz).isFinite else {
            throw ScopeError("请检查总线选区、采样率和分页范围")
        }
        var result = LogicOutput(offset: offset, limit: limit)
        switch options.bus {
        case .onewire:
            let wire = WirePulses(data)
            let initial: WireSpeed
            if let baud = options.baud {
                guard (8000...17000).contains(baud) || (60000...143000).contains(baud) else {
                    throw ScopeError("1-Wire 标称速率须为 8000…17000 或 60000…143000 bit/s")
                }
                initial = baud < 60000 ? .standard : .overdrive
                guard data.rateHz >= initial.minRate else { throw ScopeError("1-Wire 采样率不足以分辨时隙") }
            } else if let detected = wire.speed() {
                initial = detected
            } else {
                result.details = ["protocol": "1-Wire", "reason": "noTiming"]
                return result
            }
            var decoder = OneWireDecoder(speed: initial)
            decoder.run(wire, requested: options.baud, into: &result)
        case .i2s:
            guard let clock, let select, clock.rateHz == data.rateHz, select.rateHz == data.rateHz,
                  clock.count == data.count, select.count == data.count else {
                throw ScopeError("I²S 需要等长、同时基的 SD、SCK 和 WS")
            }
            guard [0, 8, 16, 24, 32].contains(options.wordBits) else {
                throw ScopeError("I²S 有效字长须为 16、24 或 32 位")
            }
            let layout = AudioLayout(clock, select)
            layout.decode(data, clock, select, requested: options.wordBits, into: &result)
        default:
            throw ScopeError("请选择 1-Wire 或 I²S")
        }
        return result
    }
}

private func byteHex(_ value: Int) -> String {
    String(format: "0x%02X", value)
}

/// Intervals in each histogram are disjoint except for the two interleaved
/// audio channels. Only distinct lengths are retained, at most O(√n) keys.
private struct PulseLengths {
    private var counts = [Int: Int]()
    private(set) var total = 0

    mutating func add(_ length: Int) {
        counts[length, default: 0] += 1
        total += 1
    }

    var mode: Int? {
        counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
    }

    func repeated(_ width: Int) -> Bool { counts[width, default: 0] >= 2 }

    func estimate(_ rateHz: Double) -> (hz: Double?, quality: Double) {
        guard let mode else { return (nil, 0) }
        var n = 0, duration = 0
        for (length, count) in counts where abs(length - mode) <= max(1, mode / 4) {
            n += count
            duration += length * count
        }
        return (rateHz / (Double(duration) / Double(n)), Double(n) / Double(total))
    }
}

// MARK: - 1-Wire

private enum WireSpeed: String {
    case standard, overdrive
    var minRate: Double { self == .standard ? 200_000 : 1_000_000 }
    var sampleUS: Double { self == .standard ? 15 : 2 }
    var maxLowUS: Double { self == .standard ? 120 : 16 }
    var minSlotUS: Double { self == .standard ? 60 : 7 }
    var maxPeriodUS: Double { self == .standard ? 125 : 17 }
    var waitUS: ClosedRange<Double> { self == .standard ? 15...60 : 2...6 }
    var presenceUS: ClosedRange<Double> { self == .standard ? 60...240 : 8...24 }
}

/// Falling edges identify slots. An edge index of -1 represents a low
/// already in progress at the beginning of a clipped selection.
private struct WirePulses {
    struct Pulse {
        let first: Int, end: Int
        let us: Double
    }
    let line: LogicSignal
    let tickUS: Double
    let start: Int

    init(_ data: LogicSignal) {
        line = data
        tickUS = 1e6 / data.rateHz
        start = data[0] ? 0 : -1
    }

    subscript(_ edge: Int) -> Pulse? {
        guard edge < line.edges.count else { return nil }
        let a = edge < 0 ? 0 : line.edges[edge]
        let b = edge + 1 < line.edges.count ? line.edges[edge + 1] : line.count
        return Pulse(first: a, end: b, us: Double(b - a) * tickUS)
    }

    func fits(_ duration: Double, _ range: ClosedRange<Double>) -> Bool {
        duration >= range.lowerBound - tickUS && duration <= range.upperBound + tickUS
    }

    func presence(_ pulse: Pulse, after reset: Pulse, speed: WireSpeed) -> Bool {
        fits(Double(pulse.first - reset.end) * tickUS, speed.waitUS) && fits(pulse.us, speed.presenceUS)
    }

    func speed() -> WireSpeed? {
        guard line.rateHz >= WireSpeed.standard.minRate, !line.edges.isEmpty else { return nil }
        var fast = 0, slow = 0, fastReset = false
        for i in stride(from: start, to: line.edges.count, by: 2) {
            guard let p = self[i] else { break }
            if p.us >= 480 - tickUS { return fastReset && fast >= 4 ? .overdrive : .standard }
            guard let next = self[i + 2] else { break }
            let gap = Double(next.first - p.first) * tickUS
            if line.rateHz >= WireSpeed.overdrive.minRate {
                if fits(p.us, 48...80) && presence(next, after: p, speed: .overdrive) { fastReset = true }
                if p.us <= 16 + tickUS && fits(gap, 7...17) { fast += 1 }
            }
            if p.us <= 120 + tickUS && fits(gap, 60...125) { slow += 1 }
        }
        if fast > slow && fast >= 3 || fastReset && slow < 3 { return .overdrive }
        return slow >= 3 ? .standard : nil
    }
}

private struct OneWireDecoder {
    private enum Phase { case raw, command, rom, search, function, scratchpad }
    private static let commands = [0x33: "Read ROM", 0x55: "Match ROM", 0xcc: "Skip ROM",
                                   0xf0: "Search ROM", 0xec: "Conditional Search", 0xa5: "Resume",
                                   0x3c: "Overdrive Skip ROM", 0x69: "Overdrive Match ROM"]
    private var speed: WireSpeed
    private var slowPeriods = PulseLengths(), fastPeriods = PulseLengths()
    private var slowSlots = 0, fastSlots = 0, timingFaults = 0
    private var resets = 0, present = 0, commands = 0, received = 0, verified = 0, failed = 0
    private var phase: Phase = .raw
    private var command = 0, index = 0, selected28 = false, damaged = false
    private var packet = [Int]()
    private var first = 0, bits = 0, raw = 0, invalid = false, split = false
    private var offsets = [Int](), lows = [Int]()

    init(speed: WireSpeed) { self.speed = speed }

    mutating func run(_ wire: WirePulses, requested: Double?, into out: inout LogicOutput) {
        let initial = speed
        let tick = wire.tickUS
        var i = wire.start, resetOverride = false
        while let p = wire[i] {
            i += 2
            var next = wire[i]
            if wire.line.rateHz < speed.minRate && p.us < 480 - tick { continue }
            // An overdrive reset overlaps a normal zero. Only interpret that
            // short reset in an overdrive session or after a mode switch.
            if p.us >= 480 - tick || speed == .overdrive && wire.fits(p.us, 48...80) {
                flush(at: p.first, into: &out)
                if p.us >= 480 - tick {
                    if requested != nil && speed == .overdrive && slowSlots + fastSlots == 0 { resetOverride = true }
                    speed = .standard
                }
                let seen = next.map { wire.presence($0, after: p, speed: speed) } ?? false
                resets += 1
                var faults = [String]()
                if p.end == wire.line.count { faults.append("truncatedReset") }
                else if !seen { faults.append("missingPresence") }
                var event = LogicEvent(first: p.first, count: p.end - p.first, kind: "reset", value: "RESET",
                                       errors: faults)
                if out.wantsPeripheral {
                    event.fields = tags
                    event.fields["lowUS"] = String(p.us)
                    event.fields["present"] = String(seen)
                    if p.first == 0 { event.fields["startObserved"] = "false" }
                }
                out.append(event)
                if seen, let next {
                    present += 1
                    var response = LogicEvent(first: next.first, count: next.end - next.first,
                                              kind: "presence", value: "PRESENCE")
                    if next.end == wire.line.count { response.errors = ["truncatedPresence"] }
                    if out.wantsPeripheral {
                        response.fields = tags
                        response.fields["delayUS"] = String(Double(next.first - p.end) * tick)
                        response.fields["lowUS"] = String(next.us)
                    }
                    out.append(response)
                    i += 2
                }
                phase = .command
                selected28 = false
                damaged = false
                packet.removeAll(keepingCapacity: true)
                index = 0
                continue
            }

            if bits == 0 { first = p.first }
            let sample = p.first + max(1, Int((speed.sampleUS / tick).rounded()))
            var end = p.end
            // Some read-zero slots expose a short high interval between the
            // controller releasing the line and the target pulling it low.
            if let second = next, second.first <= sample, second.end > sample,
               Double(second.end - p.first) * tick <= speed.maxLowUS + tick {
                end = second.end
                i += 2
                next = wire[i]
                split = true
            }
            if end == wire.line.count || sample >= wire.line.count {
                flush(at: wire.line.count, clipped: true, into: &out)
                break
            }
            var timing = p.us < 1 - tick || p.us > speed.maxLowUS + tick
            if let next {
                let interval = next.first - p.first
                let period = Double(interval) * tick
                if period < speed.minSlotUS - tick { timing = true }
                if !timing && period <= speed.maxPeriodUS + tick {
                    if speed == .standard { slowPeriods.add(interval) }
                    else { fastPeriods.add(interval) }
                }
            }
            if speed == .standard { slowSlots += 1 } else { fastSlots += 1 }
            if timing { invalid = true; timingFaults += 1 }
            if out.wantsPeripheral {
                offsets.append(p.first - first)
                lows.append(end - p.first)
            }
            if end <= sample { raw |= 1 << bits }
            bits += 1
            if bits == (phase == .search ? 24 : 8) {
                let stop = min(next?.first ?? wire.line.count, max(end, sample + 1))
                accept(end: stop, into: &out)
                if wire.line.rateHz < speed.minRate {
                    out.append(LogicEvent(first: stop - 1, count: 1, kind: "partial",
                                          value: "OD", errors: ["undersampledOverdrive"]))
                    phase = .raw
                }
                clear()
            }
        }
        flush(at: wire.line.count, into: &out)
        let slow = slowPeriods.estimate(wire.line.rateHz), fast = fastPeriods.estimate(wire.line.rateHz)
        let slots = slowSlots + fastSlots
        let mixed = slowSlots > 0 && fastSlots > 0
        let measured = initial == .standard ? slow.hz ?? fast.hz : fast.hz ?? slow.hz
        out.baud = resetOverride ? measured : requested ?? measured
        out.details = ["protocol": "1-Wire", "speed": mixed ? "mixed" : speed.rawValue,
                       "rateSource": requested == nil || resetOverride ? "slots" : "manual", "resets": String(resets),
                       "presence": String(present), "slots": String(slots), "bytes": String(received),
                       "crcMatched": String(verified), "crcFailed": String(failed)]
        if let hz = slow.hz { out.details["standardBaud"] = String(hz) }
        if let hz = fast.hz { out.details["overdriveBaud"] = String(hz) }
        if resetOverride { out.details["modeOverride"] = "standardReset" }
        if resets == 0 { out.details["alignment"] = "firstSlot" }
        guard slots > 0 else {
            out.confidence = present > 0 ? 0.45 : 0
            return
        }
        let clean = 1 - Double(timingFaults) / Double(slots)
        let cadence = (slow.quality * Double(slowSlots) + fast.quality * Double(fastSlots)) / Double(slots)
        let framing = Double(present) / Double(max(1, resets))
        let evidence = 0.2 + 0.4 * framing + (commands == 0 ? 0 : 0.25) + (verified > 0 ? 0.14 : 0)
        let integrity = Double(max(1, received)) / Double(max(1, received) + out.errorCount)
        let score = evidence * clean * (0.5 + 0.5 * cadence) * integrity
        out.confidence = failed > 0 && verified == 0 ? score * 0.5 : score
    }

    private var tags: [String: String] {
        ["transaction": String(resets), "speed": speed.rawValue]
    }

    private mutating func clear() {
        bits = 0
        raw = 0
        invalid = false
        split = false
        offsets.removeAll(keepingCapacity: true)
        lows.removeAll(keepingCapacity: true)
    }

    private mutating func flush(at end: Int, clipped: Bool = false, into out: inout LogicOutput) {
        var errors = [String]()
        if clipped { errors.append("truncatedSlot") }
        if invalid { errors.append("slotTiming") }
        if phase == .rom || phase == .search { errors.append("truncatedROM") }
        if phase == .scratchpad { errors.append("truncatedScratchpad") }
        if bits > 0 && phase != .raw { errors.append("partialByte") }
        if end > 0 && (bits > 0 || !errors.isEmpty) {
            let a = bits > 0 || clipped ? first : end - 1
            var event = LogicEvent(first: a, count: end - a, kind: errors.isEmpty ? "bits" : "partial",
                                   value: "…", errors: errors)
            if out.wantsPeripheral {
                event.fields = tags
                event.fields["slots"] = String(bits)
                event.fields["wireBits"] = wireBits
                event.value = bits == 0 ? "…" : wireBits
            }
            out.append(event)
        }
        phase = .raw
        clear()
    }

    private var wireBits: String { (0..<bits).map { raw & (1 << $0) == 0 ? "0" : "1" }.joined() }

    /// Reflected x^8 + x^5 + x^4 + 1, seed 0, low bit first.
    private func crc8(_ input: [Int]) -> Int {
        var crc = 0
        for byte in input {
            crc ^= byte
            for _ in 0..<8 { crc = (crc >> 1) ^ (crc & 1 == 0 ? 0 : 0x8c) }
        }
        return crc
    }

    private mutating func accept(end: Int, into out: inout LogicOutput) {
        let visible = out.wantsPeripheral
        var event = LogicEvent(first: first, count: end - first, kind: "data", value: "")
        var byte = raw
        if invalid { event.errors.append("slotTiming") }
        if visible {
            event.fields = tags
            event.fields["index"] = String(index)
            event.fields["wireBits"] = wireBits
            event.fields["slotOffsets"] = offsets.map(String.init).joined(separator: ",")
            event.fields["lowSamples"] = lows.map(String.init).joined(separator: ",")
            if split { event.fields["splitRead"] = "true" }
        }

        if phase == .search {
            // Each ROM bit is represented by read, complement, chosen branch.
            byte = 0
            var conflicts = 0, missing = false, wrong = false
            for j in 0..<8 {
                let triple = raw >> (3 * j)
                let pair = triple & 3, choice = (triple >> 2) & 1
                if pair == 3 { missing = true }
                else if pair == 0 { conflicts |= 1 << j }
                else if choice != pair & 1 { wrong = true }
                byte |= choice << j
            }
            if missing { event.errors.append("noSearchTarget") }
            if wrong { event.errors.append("invalidSearchBranch") }
            if visible { event.fields["conflictMask"] = byteHex(conflicts) }
        }
        if visible { event.bytes = [byte]; event.value = byteHex(byte) }
        switch phase {
        case .command:
            event.kind = "command"
            command = byte
            if let label = Self.commands[byte], !invalid {
                commands += 1
                if visible { event.fields["command"] = label; event.value += " " + label }
                switch byte {
                case 0x33, 0x55, 0x69: phase = .rom
                case 0xf0, 0xec: phase = .search
                default: phase = .function
                }
                if byte == 0x69 || byte == 0x3c { speed = .overdrive }
            } else { phase = .raw }
        case .function:
            event.kind = "function"
            if selected28 && byte == 0xbe && !invalid {
                phase = .scratchpad
                if visible { event.value += " Read Scratchpad" }
            } else { phase = .raw }
        case .rom, .search, .scratchpad:
            let rom = phase != .scratchpad
            event.kind = rom ? "rom" : "scratchpad"
            if visible {
                event.fields["part"] = String(packet.count)
                if phase == .search { event.fields["source"] = "searchPath" }
            }
            damaged = damaged || !event.errors.isEmpty
            if packet.count == (rom ? 7 : 8) {
                let expected = crc8(packet)
                let matches = expected == byte
                if matches && !damaged { verified += 1 }
                if !matches { failed += 1; event.errors.append("crc8") }
                if visible {
                    event.fields["crcExpected"] = byteHex(expected)
                    event.fields["crcReceived"] = byteHex(byte)
                    event.fields["crcOK"] = String(matches)
                    event.value += matches ? " CRC ✓" : " CRC ×"
                    if rom { event.fields["rom"] = (packet + [byte]).map { String(format: "%02X", $0) }.joined() }
                }
                selected28 = rom && (command == 0x55 || command == 0x69) && packet.first == 0x28 && matches && !damaged
                phase = rom && phase != .search ? .function : .raw
                packet.removeAll(keepingCapacity: true)
                damaged = false
            } else {
                packet.append(byte)
            }
        case .raw: break
        }
        received += 1
        index += 1
        out.append(event)
    }
}

private extension LogicOutput {
    var wantsPeripheral: Bool { total >= offset && events.count < limit }
}

// MARK: - I²S

/// Count rising SCK edges per WS level. Left and right slots may have
/// different lengths. Never infer the effective audio precision from zeros.
private struct AudioLayout {
    private var periods = PulseLengths(), frames = PulseLengths()
    private var left = PulseLengths(), right = PulseLengths()
    private var prefixBits = 0

    init(_ clock: LogicSignal, _ ws: LogicSignal) {
        var previous = ws[0], rising = 0
        var lastClock: Int?, boundary: Int?, lastLeft: Int?, lastRight: Int?
        for i in clock.edges where clock[i] {
            if let lastClock { periods.add(i - lastClock) }
            lastClock = i
            rising += 1
            guard ws[i] != previous else { continue }
            if let boundary {
                if previous { right.add(rising - boundary) }
                else { left.add(rising - boundary) }
            } else { prefixBits = rising }
            previous = ws[i]
            boundary = rising
            if previous {
                if let lastRight { frames.add(i - lastRight) }
                lastRight = i
            } else {
                if let lastLeft { frames.add(i - lastLeft) }
                lastLeft = i
            }
        }
    }

    func decode(_ data: LogicSignal, _ clock: LogicSignal, _ ws: LogicSignal, requested: Int,
                into out: inout LogicOutput) {
        let bclk = periods.estimate(clock.rateHz), frame = frames.estimate(clock.rateHz)
        out.baud = bclk.hz
        out.details = ["protocol": "I²S", "delayBits": "1", "sampleEdge": "rising"]
        if let hz = frame.hz { out.details["frameRateHz"] = String(hz) }
        if let hz = bclk.hz { out.details["bitClockHz"] = String(hz) }
        let l = left.mode, r = right.mode
        if let l { out.details["leftSlotBits"] = String(l) }
        if let r { out.details["rightSlotBits"] = String(r) }
        let automatic = requested == 0 || requested == 8
        let narrowest = [l, r].compactMap { $0 }.min() ?? 0
        let width = automatic ? [32, 24, 16].first { $0 <= narrowest } : requested
        guard let width else {
            out.details["reason"] = narrowest == 0 ? "noWholeSlot" : "unsupportedSlot"
            return
        }
        out.details["wordBits"] = String(width)
        out.details["widthSource"] = automatic ? "slot" : "manual"
        // A capture can begin exactly at an MSB, with its WS transition
        // just outside the window. Recover it only if the entire prefix
        // matches at least two later slots of the same side. Mark the inference.
        let prefix = ws[0] ? right : left
        var inferred = prefix.repeated(prefixBits) && prefix.mode == prefixBits && prefixBits >= width
        var side: Bool? = inferred ? ws[0] : nil
        var cursor = 0, frameIndex = inferred ? 0 : -1
        var leftSamples = 0, rightSamples = 0, paired = 0, leftReady = false
        var first = 0, last = 0, bits = 0, word = 0
        var unstable = false, nonzeroTail = false
        func finish(closed: Bool, glitch: Bool) {
            guard let side, bits > 0 else { return }
            let complete = bits >= width
            var event = LogicEvent(first: first, count: last - first + 1,
                                   kind: complete ? "sample" : "partial", value: "")
            if glitch { event.errors.append("wsGlitch") }
            if !complete { event.errors.append(closed ? "shortWord" : "truncated") }
            if let expected = side ? r : l, bits > expected || closed && bits != expected {
                event.errors.append("slotWidth")
            }
            if unstable { event.errors.append("dataChangedOnSample") }
            if out.wantsPeripheral {
                event.fields = ["channel": side ? "right" : "left", "frame": String(frameIndex),
                                "bits": String(min(bits, width)), "slotBits": String(bits)]
                if inferred { event.fields["startObserved"] = "false" }
                if !closed { event.fields["slotClosed"] = "false" }
                if nonzeroTail { event.fields["discardedNonzero"] = "true" }
                let label = side ? "R" : "L"
                if complete {
                    let signed = word < (1 << (width - 1)) ? word : word - (1 << width)
                    event.value = "\(label) \(signed)"
                    event.fields["sample"] = String(signed)
                    event.bytes = (0..<(width / 8)).reversed().map { (word >> (8 * $0)) & 255 }
                } else { event.value = "\(label) \(bits)/\(width)" }
            }
            if side {
                if complete { rightSamples += 1 }
                if leftReady && complete && event.errors.isEmpty { paired += 1 }
                leftReady = false
            } else {
                if complete { leftSamples += 1 }
                leftReady = complete && event.errors.isEmpty
            }
            out.append(event)
        }
        for i in clock.edges where clock[i] {
            // Latch before changing sides. The first edge seeing the new WS
            // can still carry the preceding word's least significant bit.
            if side != nil {
                if bits == 0 { first = i }
                if bits < width {
                    word = (word << 1) | (data[i] ? 1 : 0)
                    last = i
                    unstable = unstable || data[i] != data[i - 1]
                } else if data[i] { nonzeroTail = true }
                bits += 1
            }
            let prior = cursor
            while cursor < ws.edges.count && ws.edges[cursor] <= i { cursor += 1 }
            guard prior != cursor else { continue }
            let glitch = cursor - prior > 1
            if side == nil && glitch {
                out.append(LogicEvent(first: i, count: 1, kind: "partial", value: "WS", errors: ["wsGlitch"]))
            }
            finish(closed: true, glitch: glitch)
            inferred = false
            side = glitch ? nil : ws[i]
            if !glitch && (frameIndex < 0 || !ws[i]) { frameIndex += 1 }
            word = 0
            bits = 0
            unstable = false
            nonzeroTail = false
        }
        finish(closed: false, glitch: false)
        out.details["leftSamples"] = String(leftSamples)
        out.details["rightSamples"] = String(rightSamples)
        out.details["frames"] = String(paired)
        guard paired > 0, let bitClock = bclk.hz else { return }
        let integrity = Double(out.total - out.errorCount) / Double(out.total)
        let evidence = min(1, Double(paired) / 3)
        let clockQuality = bclk.quality * frame.quality * (clock.rateHz / bitClock >= 4 ? 1 : 0.5)
        let typical = [l, r].allSatisfy { [16, 24, 32].contains($0 ?? 0) }
        out.confidence = 0.99 * integrity * evidence * clockQuality * (typical ? 1 : 0.55)
    }
}

extension LogicDecode {
    /// Synthetic captures at 10 MS/s. CRC bytes are fixed reference vectors.
    static func peripheralExample(_ bus: LogicBus) -> [String: [UInt8]] {
        switch bus {
        case .onewire:
            var line = [UInt8](repeating: 1, count: 200)
            func pulse(_ low: Int, _ high: Int) {
                line.append(contentsOf: repeatElement(0, count: low))
                line.append(contentsOf: repeatElement(1, count: high))
            }
            func message(_ bytes: [UInt8]) {
                pulse(4800, 300)
                pulse(1200, 3300)
                for byte in bytes {
                    for i in 0..<8 {
                        let low = byte & (1 << i) == 0 ? 600 : 60
                        pulse(low, 700 - low)
                    }
                }
                line.append(contentsOf: repeatElement(1, count: 1000))
            }
            let rom: [UInt8] = [0x28, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x56]
            message([0x33] + rom)
            message([0x55] + rom + [0xbe, 0x91, 0x01, 0x4b, 0x46, 0x7f, 0xff, 0x0c, 0x10, 0x70])
            return ["A0": line]
        case .i2s:
            var sd = [UInt8](), sck = [UInt8](), ws = [UInt8]()
            func bit(_ b: UInt8, _ side: UInt8) {
                sd.append(contentsOf: repeatElement(b, count: 10))
                ws.append(contentsOf: repeatElement(side, count: 10))
                sck.append(contentsOf: repeatElement(0, count: 5))
                sck.append(contentsOf: repeatElement(1, count: 5))
            }
            // Start on an MSB. The final LSB already carries WS=left, so
            // tiling these samples creates a continuous stereo stream.
            let values: [Int16] = [0, 32767, 23170, 23170, 32767, 0, 23170, -23170,
                                   0, -32768, -23170, -23170, -32768, 0, -23170, 23170]
            for (index, value) in values.enumerated() {
                let side = UInt8(index & 1)
                for position in (0..<16).reversed() {
                    bit(UInt8((value >> position) & 1), position == 0 ? 1 - side : side)
                }
            }
            return ["A0": sd, "A1": sck, "B1": ws]
        default: return [:]
        }
    }
}
