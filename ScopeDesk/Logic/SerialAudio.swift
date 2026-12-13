import Foundation

// A clock index refers to one bit, not one oscilloscope sample. Keeping
// this mapping lazy avoids allocating a second edge list on long captures.
private struct SerialClock {
    let signal: LogicSignal
    let first: Int
    var count: Int { (signal.edges.count + 1 - first) / 2 }

    init(_ signal: LogicSignal, falling: Bool) {
        self.signal = signal
        first = signal[0] == falling ? 0 : 1
    }

    subscript(_ cycle: Int) -> Int { signal.edges[first + cycle * 2] }
}

private struct AudioMark {
    let cycle: Int
    let active: Bool
    let glitches: Int
}

// Observe WS/FS at the selected BCLK edge. Even a pulse that starts and
// ends between two BCLK edges is accounted for as a synchronization fault.
private struct AudioMarks {
    let clock: SerialClock
    let ws: LogicSignal
    let activeLow: Bool
    var cursor = 0
    var cycle = 0
    var glitches = 0

    mutating func next(frameOnly: Bool = false) -> AudioMark? {
        while cycle < clock.count && cursor < ws.edges.count {
            let i = clock[cycle], old = cursor
            while cursor < ws.edges.count && ws.edges[cursor] <= i { cursor += 1 }
            cycle += 1
            if cursor - old > 1 { glitches += 1 }
            guard (cursor - old) % 2 == 1 else { continue }
            let active = ws[i] != activeLow
            if active || !frameOnly {
                return AudioMark(cycle: cycle - 1, active: active, glitches: glitches)
            }
        }
        return nil
    }
}

private struct AudioPeriods {
    private var bins = [Int: Int]()
    private(set) var mode = 0
    private var peak = 0
    var repeatedUniformly: Bool { peak >= 2 && bins.count == 1 }

    mutating func add(_ width: Int) {
        bins[width, default: 0] += 1
        let n = bins[width]!
        if n > peak || (n == peak && width < mode) { mode = width; peak = n }
    }

    // Average neighbouring quantization bins, excluding gaps and runt pulses.
    func rate(_ hz: Double) -> Double? {
        var sum = 0, count = 0
        for (length, n) in bins where abs(length - mode) <= max(1, mode / 4) {
            sum += n * length
            count += n
        }
        return sum == 0 ? nil : hz * Double(count) / Double(sum)
    }
}

private struct AudioProfile {
    var period = AudioPeriods()
    var framePeriod = AudioPeriods()
    var frameBits = AudioPeriods()
    var active = AudioPeriods()
    var inactive = AudioPeriods()
    var first: AudioMark?
    var glitches = 0

    init(_ marks: AudioMarks) {
        var reader = marks, previous: AudioMark?, lastFrame: Int?
        let clock = marks.clock
        for k in 1..<clock.count { period.add(clock[k] - clock[k - 1]) }
        while let mark = reader.next() {
            if first == nil { first = mark }
            if let previous {
                if previous.active { active.add(mark.cycle - previous.cycle) }
                else { inactive.add(mark.cycle - previous.cycle) }
            }
            if mark.active {
                if let lastFrame {
                    framePeriod.add(clock[mark.cycle] - clock[lastFrame])
                    frameBits.add(mark.cycle - lastFrame)
                }
                lastFrame = mark.cycle
            }
            previous = mark
        }
        glitches = reader.glitches
    }
}

private struct SerialLayout {
    let bus: LogicBus
    let word: Int
    let left: Int
    let right: Int
    let slots: Int
    let delay: Int
    var tdm: Bool { bus == .tdm }
    var frameBits: Int { tdm ? slots * left : left + right }
    var label: String {
        switch bus {
        case .i2s: return "I²S"
        case .lj: return "LJ"
        case .rj: return "RJ"
        default: return "TDM"
        }
    }

    static let widths = [8, 16, 20, 24, 32]

    static func validate(_ options: LogicOptions) throws {
        guard [.lj, .rj, .i2s, .tdm].contains(options.bus) else { throw ScopeError(L("Select a serial audio protocol.")) }
        guard options.wordBits == 0 || widths.contains(options.wordBits) else {
            throw ScopeError(L("Set wordBits to 0, 8, 16, 20, 24, or 32 for serial audio."))
        }
        if let w = options.slotBits, !(8...64).contains(w) || w < options.wordBits {
            throw ScopeError(L("Set slotBits to 8–64 and at least as large as wordBits."))
        }
        if let slots = options.slots, !(2...32).contains(slots) || (options.bus != .tdm && slots != 2) {
            throw ScopeError(L("Set slots to 2–32 for TDM or 2 for stereo."))
        }
        if let delay = options.bitDelay, options.bus != .tdm || !(0...31).contains(delay) {
            throw ScopeError(L("Only TDM supports bitDelay. Set it to 0–31."))
        }
    }

    init?(_ options: LogicOptions, profile: AudioProfile, cycles: Int, out: inout LogicOutput) throws {
        bus = options.bus
        delay = bus == .tdm ? (options.bitDelay ?? 1) : (bus == .i2s ? 1 : 0)
        if bus == .tdm {
            let length = profile.frameBits.mode
            if length > 0 { out.details["measuredFrameBits"] = String(length) }
            if profile.active.mode > 0 { out.details["syncPulseBits"] = String(profile.active.mode) }
            if let s = options.slots, let w = options.slotBits {
                slots = s
                left = w
            } else {
                guard length > 0 else { out.details["reason"] = "noWholeFrame"; return nil }
                // A 64-bit frame could be 2×32, 4×16 or 8×8. Silence,
                // leading sign bits and trailing zeros do not resolve this.
                let candidates = (2...32).filter { s in
                    let w = length / s
                    return length % s == 0 && (8...64).contains(w) && w >= options.wordBits &&
                        (options.slots == nil || options.slots == s) &&
                        (options.slotBits == nil || options.slotBits == w)
                }
                guard let s = candidates.first, candidates.count == 1 else {
                    out.details["reason"] = candidates.isEmpty ? "incompatibleFrame" : "ambiguousTDMSlots"
                    out.details["possibleLayouts"] = candidates.map { "\($0)x\(length / $0)" }.joined(separator: ",")
                    return nil
                }
                slots = s
                left = length / s
            }
            right = left
            guard delay < left * slots else { throw ScopeError(L("Set bitDelay below the number of BCLK cycles per frame.")) }
        } else {
            slots = 2
            let a = profile.active.mode, b = profile.inactive.mode
            let prefix = (profile.first?.cycle ?? 0) + delay
            let symmetric = prefix * 2 == cycles ? prefix : 0
            let fallback = options.slotBits ?? max(a, b)
            left = options.slotBits ?? (a > 0 ? a : (fallback > 0 ? fallback : symmetric))
            right = options.slotBits ?? (b > 0 ? b : (fallback > 0 ? fallback : symmetric))
            if left > 0 { out.details["leftSlotBits"] = String(left) }
            if right > 0 { out.details["rightSlotBits"] = String(right) }
        }
        out.details["slots"] = String(slots)
        if left == right && left > 0 { out.details["slotBits"] = String(left) }
        guard (8...64).contains(left), (8...64).contains(right) else {
            out.details["reason"] = left == 0 ? "noWholeSlot" : "unsupportedSlot"
            return nil
        }
        word = options.wordBits == 0 ? left : options.wordBits
        guard options.wordBits != 0 || left == right, Self.widths.contains(word), word <= min(left, right) else {
            out.details["reason"] = "specifyWordAndSlotBits"
            return nil
        }
    }
}

private struct SerialReadout {
    let data: LogicSignal
    let clock: SerialClock
    let layout: SerialLayout
    let period: Int
    var out: LogicOutput
    var frame = -1
    var completeFrames = 0
    var leftReady = false
    var leftSamples = 0
    var rightSamples = 0
    var padded = 0
    var nonzeroPadding = 0
    var firstOnes = 0
    var lastOnes = 0
    var usedBits = 0

    // The first FS transition may precede the first sample in the window.
    // Recover an aligned prefix only when its full expected length is present.
    mutating func read(_ source: AudioMarks) {
        var reader = source
        var mark = reader.next(frameOnly: layout.tdm)
        let prefix = mark.map { $0.cycle + layout.delay } ?? clock.count
        let active = layout.tdm || mark?.active == false
        let width = layout.tdm ? layout.frameBits : (active ? layout.left : layout.right)
        let lead = layout.tdm && source.ws[0] != source.activeLow && prefix == width + layout.delay
            ? layout.delay : 0
        // For RJ the first observed WS edge fixes the preceding LSB even
        // when acquisition started part-way through the leading padding.
        let clippedPadding = layout.bus == .rj && mark != nil && prefix >= layout.word && prefix < width
        if (prefix - lead == width || clippedPadding) && prefix <= clock.count &&
            (mark != nil || source.ws[0] != source.activeLow) {
            span(lead, prefix, active: active, inferred: true, closed: mark != nil,
                 glitch: (mark?.glitches ?? reader.glitches) > 0)
        } else if prefix > layout.delay {
            out.details["skippedPrefixBits"] = String(min(clock.count, prefix))
        }
        while let start = mark {
            let next = reader.next(frameOnly: layout.tdm)
            let stop = next.map { $0.cycle + layout.delay }
            let end = min(stop ?? clock.count, clock.count)
            span(start.cycle + layout.delay, end, active: start.active, inferred: false,
                 closed: stop.map { $0 <= clock.count } ?? false,
                 glitch: (next?.glitches ?? reader.glitches) != start.glitches)
            mark = next
        }
    }

    // Each boundary resets synchronization. A short or long TDM frame cannot
    // shift the channel numbering in the following frame.
    mutating func span(_ start: Int, _ end: Int, active: Bool, inferred: Bool, closed: Bool, glitch: Bool) {
        guard start < end else { return }
        if active || frame < 0 { frame += 1 }
        let spanWidth = end - start
        let expected = active ? layout.left : layout.right
        let frameWidth = layout.tdm && spanWidth != layout.frameBits
        let n = layout.tdm ? min(layout.slots, (spanWidth + expected - 1) / expected) : 1
        let previousErrors = out.errorCount
        for index in 0..<n {
            let slot = active ? index : 1
            let first = start + index * expected
            let stop = layout.tdm ? min(end, first + expected) : end
            let observed = stop - first
            let bits = layout.word
            // RJ aligns the LSB with a known slot boundary. If the capture
            // ends early, never shift the word towards the truncated edge.
            let lead = layout.bus == .rj ? max(0, (closed ? observed : expected) - bits) : 0
            let payload = first + lead
            let length = min(bits, max(0, stop - payload))
            var word = 0, unstable = false, timing = false, discarded = false
            for cycle in first..<stop {
                let point = clock[cycle]
                if cycle > 0, abs(point - clock[cycle - 1] - period) > max(1, period / 3) { timing = true }
                if cycle >= payload && cycle < payload + length {
                    if data[point] != data[point - 1] { unstable = true }
                    word = (word << 1) | (data[point] ? 1 : 0)
                } else if data[point] { discarded = true }
            }
            if observed == expected {
                if data[clock[first]] { firstOnes += 1 }
                if data[clock[stop - 1]] { lastOnes += 1 }
                if expected > bits {
                    padded += 1
                    if discarded { nonzeroPadding += 1 }
                }
            }
            let complete = length == bits
            let point = clock[length > 0 ? payload : first]
            let last = clock[length > 0 ? payload + length - 1 : stop - 1]
            var event = LogicEvent(first: point, count: last - point + 1,
                                   kind: complete ? "sample" : "partial", value: "")
            if glitch { event.errors.append("wsGlitch") }
            if timing { event.errors.append("clockTiming") }
            if unstable { event.errors.append("dataChangedOnSample") }
            if frameWidth {
                if closed || spanWidth > layout.frameBits { event.errors.append("frameWidth") }
                else if index == n - 1 { event.errors.append("truncatedFrame") }
            }
            if !complete && closed { event.errors.append("shortWord") }
            if observed < expected && !closed { event.errors.append("truncated") }
            else if observed != expected && !(inferred && layout.bus == .rj && complete && observed < expected) {
                event.errors.append("slotWidth")
            }
            if event.errors.isEmpty && complete { usedBits |= word }
            if out.wantsEvent {
                let channel = layout.tdm ? "slot\(slot)" : (active ? "left" : "right")
                let tag = layout.tdm ? "S\(slot)" : (active ? "L" : "R")
                event.fields = ["channel": channel, "slot": String(slot), "frame": String(frame),
                                "bits": String(length), "slotBits": String(observed)]
                if inferred { event.fields["startObserved"] = "false" }
                if !closed && index == n - 1 { event.fields["slotClosed"] = "false" }
                if frameWidth { event.fields["frameBits"] = String(spanWidth) }
                if discarded { event.fields["discardedNonzero"] = "true" }
                if complete {
                    let signed = word < (1 << (bits - 1)) ? word : word - (1 << bits)
                    event.value = "\(tag) \(signed)"
                    event.fields["sample"] = String(signed)
                    event.bytes = (0..<((bits + 7) / 8)).reversed().map { (word >> ($0 * 8)) & 255 }
                } else {
                    event.value = "\(tag) \(length)/\(bits)"
                }
            }
            if !layout.tdm {
                if active {
                    if complete { leftSamples += 1 }
                    leftReady = complete && event.errors.isEmpty
                } else {
                    if complete { rightSamples += 1 }
                    if leftReady && complete && event.errors.isEmpty { completeFrames += 1 }
                    leftReady = false
                }
            }
            out.append(event)
        }
        if layout.tdm && !frameWidth && out.errorCount == previousErrors { completeFrames += 1 }
    }

    mutating func finish(_ profile: AudioProfile) -> LogicOutput {
        out.details["frames"] = String(completeFrames)
        out.details["paddingNonzero"] = String(nonzeroPadding)
        out.details["wsGlitches"] = String(profile.glitches)
        if usedBits != 0 {
            out.details["leadingZeros"] = String(usedBits.leadingZeroBitCount - (Int.bitWidth - layout.word))
            out.details["trailingZeros"] = String(usedBits.trailingZeroBitCount)
        }
        var weight = 1.0
        if !layout.tdm {
            out.details["leftSamples"] = String(leftSamples)
            out.details["rightSamples"] = String(rightSamples)
            out.details["slotFirstOnes"] = String(firstOnes)
            out.details["slotLastOnes"] = String(lastOnes)
            if layout.left != layout.right { weight *= 0.8 }
            if padded == 0 && layout.bus != .i2s {
                out.details["ambiguity"] = "lj,rj"
                weight *= 0.69
            }
        } else if profile.active.mode > 0 && profile.active.mode == profile.inactive.mode {
            out.details["ambiguity"] = "stereoSync"
            weight *= 0.6
        }
        // Zero-fill is common, but non-zero padding can be valid. It detracts
        // from alignment evidence only, never from sample integrity.
        if padded > 0 { weight *= 1 - 0.45 * Double(nonzeroPadding) / Double(padded) }
        guard completeFrames > 0, let baud = out.baud, baud > 0 else { return out }
        let coverage = min(1, Double(completeFrames) / 3)
        let integrity = Double(out.total - out.errorCount) / Double(out.total)
        let resolution = clock.signal.rateHz / baud >= 3.5 ? 1.0 : 0.55
        out.confidence = 0.99 * weight * coverage * integrity * resolution
        return out
    }
}

extension LogicDecode {
    static func serialAudio(_ data: LogicSignal, clock: LogicSignal, select: LogicSignal,
                            options: LogicOptions, offset: Int, limit: Int,
                            consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        try SerialLayout.validate(options)
        guard (1...Waveform.maxSamples).contains(data.count), data.count == clock.count,
              select.count == clock.count, data.rateHz.isFinite, data.rateHz > 0, data.rateHz <= 1e15,
              data.rateHz == clock.rateHz, data.rateHz == select.rateHz else {
            throw ScopeError(L("SD, BCLK, and WS/FS must be nonempty and have the same length and sample rate."))
        }
        guard (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Invalid audio page range."))
        }
        var out = LogicOutput(offset: offset, limit: limit, consumer: consumer)
        let falling = options.fallingClock ?? false
        let activeLow = options.frameActiveLow ?? (options.bus == .i2s)
        let ticks = SerialClock(clock, falling: falling)
        out.details["sampleEdge"] = falling ? "falling" : "rising"
        out.details["frameActiveLow"] = String(activeLow)
        guard ticks.count >= 2 else { out.details["reason"] = "noClock"; return out }
        let marks = AudioMarks(clock: ticks, ws: select, activeLow: activeLow)
        let profile = AudioProfile(marks)
        out.baud = profile.period.rate(clock.rateHz)
        if let hz = profile.framePeriod.rate(clock.rateHz) {
            out.details["frameRateHz"] = String(hz)
            out.details["sampleRateHz"] = String(hz)
            out.details["sampleRateSource"] = "sync"
            // Endpoints of a short trace can land on different quantization
            // phases. Use complete frames when they agree with the raw clock.
            let aligned = hz * Double(profile.frameBits.mode)
            if profile.frameBits.repeatedUniformly, let raw = out.baud, abs(raw - aligned) <= raw * 0.01 {
                out.baud = aligned
            }
        }
        if let hz = out.baud { out.details["bitClockHz"] = String(hz) }
        guard profile.first != nil else { out.details["reason"] = "noSync"; return out }
        guard let layout = try SerialLayout(options, profile: profile, cycles: ticks.count, out: &out) else {
            return out
        }
        out.details["protocol"] = layout.label
        out.details["delayBits"] = String(layout.delay)
        out.details["bitDelay"] = String(layout.delay)
        out.details["alignment"] = options.bus == .rj ? "right" : "left"
        out.details["wordBits"] = String(layout.word)
        out.details["widthSource"] = options.wordBits == 0 ? "slot" : "manual"
        if out.details["sampleRateHz"] == nil, let hz = out.baud {
            let frameRate = String(hz / Double(layout.frameBits))
            out.details["frameRateHz"] = frameRate
            out.details["sampleRateHz"] = frameRate
            out.details["sampleRateSource"] = "bitClock"
        }
        var samples = SerialReadout(data: data, clock: ticks, layout: layout,
                                    period: profile.period.mode, out: out)
        samples.read(marks)
        return samples.finish(profile)
    }

    /// 1024 frames at 48 kHz. At four samples per BCLK the scope runs at
    /// 9.216 MS/s (stereo) or 12.288 MS/s (TDM). All lengths are exact.
    static func serialAudioExample(_ bus: LogicBus) -> [String: [UInt8]] {
        guard [.i2s, .lj, .rj, .tdm].contains(bus) else { return [:] }
        let tdm = bus == .tdm
        let slots = tdm ? 4 : 2, width = tdm ? 16 : 24
        let count = 1024 * slots * width * 4
        var sd = [UInt8](repeating: 0, count: count)
        var bclk = sd, ws = sd, i = 0
        for frame in 0..<1024 {
            for slot in 0..<slots {
                let amplitude = Double(24_000 - slot * 4_000)
                let phase = 2 * Double.pi * Double(frame * (slot + 1)) / 64
                let sample = Int((amplitude * sin(phase)).rounded()) & 0xffff
                let raw = bus == .rj ? sample : sample << (width - 16)
                for bit in 0..<width {
                    let data = UInt8((raw >> (width - bit - 1)) & 1)
                    let sync: UInt8
                    if tdm { sync = slot == slots - 1 && bit == width - 1 ? 1 : 0 }
                    else if bus == .i2s { sync = UInt8((slot + (bit == width - 1 ? 1 : 0)) % 2) }
                    else { sync = slot == 0 ? 1 : 0 }
                    for tick in 0..<4 {
                        sd[i] = data
                        bclk[i] = tick < 2 ? 0 : 1
                        ws[i] = sync
                        i += 1
                    }
                }
            }
        }
        return ["A0": sd, "A1": bclk, "B0": ws]
    }
}
