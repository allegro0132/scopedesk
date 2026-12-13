import Foundation

/// A candidate is a decoder configuration, not an assertion about an
/// electrical interface. A serial RXD trace can carry several protocols.
struct LogicCandidate: Sendable {
    let options: LogicOptions
    let baud: Double?
    let dataBaud: Double?
    let total: Int
    let errorCount: Int
    var confidence: Double
    let evidence: [String: String]
}

struct LogicDetection: Sendable {
    let range: Range<Int>
    let levels: [String: Double]
    let candidates: [LogicCandidate]
    var identified: LogicCandidate? {
        guard let first = candidates.first, first.confidence >= 0.70 else { return nil }
        if candidates.count > 1, first.confidence - candidates[1].confidence < 0.06 { return nil }
        return first
    }

    init(frame: ScopeFrame, range: Range<Int>, channels: [String], settings: LogicOptions) throws {
        let input = try Self.window(frame, range, channels, settings)
        self.range = input.range
        self.levels = input.levels
        let available = channels.filter { name in
            guard let line = input.signals[name], line.edges.count >= 2 else { return false }
            return settings.threshold != nil || input.digital.contains(name)
        }
        var best = [LogicBus: LogicCandidate]()
        func probe(_ options: LogicOptions, measured: LogicOutput? = nil) {
            // A sample rate that is insufficient for one of the decoders
            // must not prevent another decoder from using the same trace.
            guard let out = measured ?? (try? input.decode(options, offset: 0, limit: 0)),
                  out.total > 0, out.confidence.isFinite, out.confidence >= 0.12 else { return }
            if let prior = best[options.bus], out.confidence <= prior.confidence {
                // Both SPI data lines can satisfy exactly the same timing.
                // Use the stable source order only as a tie breaker. The
                // channel subset order is not evidence of wire direction.
                guard options.bus == .spi, out.confidence == prior.confidence, options.swappedSPI == prior.options,
                      let a = frame.channels.firstIndex(of: options.data),
                      let b = frame.channels.firstIndex(of: prior.options.data), a < b else { return }
            }
            var evidence = out.details.filter { key, _ in
                ["crcMatched", "validFrames", "validPackets", "validBytes", "framingErrors", "valid",
                 "bytes", "frames", "transactions", "completeSegments", "baudSource", "sampleEdge",
                 "alignment", "ambiguousModes", "words", "pixels", "resets", "presence", "switched",
                 "frameRateHz", "wordBits", "repeats", "ambiguity", "payloadBytes", "completedNegotiations",
                 "idcodes", "captureIRMatches", "syncs", "modeSwitches", "stimulusPackets", "validTransactions",
                 "pairedReads", "repeatedReads", "knownCommands", "engineeringValues",
                 "slotBits", "slots", "bitDelay", "possibleLayouts", "widthSource", "syncPulseBits",
                 "leadingZeros", "trailingZeros", "frameActiveLow",
                 "validWords", "messages", "input", "polarity", "channelA", "channelB"].contains(key)
            }
            if options.bus == .spi, options.secondary != nil {
                evidence["ambiguity"] = "spiDataDirection"
            }
            best[options.bus] = LogicCandidate(options: options, baud: out.baud,
                                               dataBaud: out.details["dataBaud"].flatMap(Double.init),
                                               total: out.total, errorCount: out.errorCount,
                                               confidence: out.confidence, evidence: evidence)
        }
        func configuration(_ bus: LogicBus, _ data: String) -> LogicOptions {
            var result = LogicOptions(bus: bus, data: data)
            result.threshold = settings.threshold
            result.hysteresis = settings.hysteresis
            result.inverted = settings.inverted
            result.rateHz = settings.rateHz
            return result
        }

        // Common padding is evidence of alignment, never proof of precision.
        // A 24-bit slot with eight silent bits also admits 20- and 24-bit
        // interpretations. Preserve the ambiguity in each replayable result.
        func probeAudio(_ setup: LogicOptions) {
            var candidate = setup
            guard var out = try? input.decode(candidate, offset: 0, limit: 0) else { return }
            if candidate.bus == .tdm {
                if out.details["reason"] == "ambiguousTDMSlots",
                   let choices = out.details["possibleLayouts"],
                   let frameBits = out.details["measuredFrameBits"].flatMap(Int.init) {
                    // Choose a usable layout to preview. Keep every possible
                    // factorisation, including those requiring a manual width.
                    let layouts = choices.split(separator: ",").compactMap { Int($0.prefix { $0 != "x" }) }
                    guard let n = [4, 8, 16, 32, 2].first(where: {
                        layouts.contains($0) && [16, 24, 32].contains(frameBits / $0)
                    }) ?? layouts.first(where: { [8, 16, 20, 24, 32].contains(frameBits / $0) }) else { return }
                    candidate.slots = n
                    guard let preview = try? input.decode(candidate, offset: 0, limit: 0) else { return }
                    out = preview
                    out.details["possibleLayouts"] = choices
                    if out.details["ambiguity"] == nil { out.details["ambiguity"] = "slotLayout" }
                }
            } else if let width = out.details["slotBits"].flatMap(Int.init), out.total >= 8 {
                let key = candidate.bus == .rj ? "leadingZeros" : "trailingZeros"
                let quiet = out.details[key].flatMap(Int.init) ?? 0
                if quiet >= 2, [8, 16, 20, 24, 32].contains(width - quiet) {
                    candidate.wordBits = width - quiet
                    guard let preview = try? input.decode(candidate, offset: 0, limit: 0) else { return }
                    out = preview
                    out.details[key] = String(quiet)
                    out.details["widthSource"] = "paddingCandidate"
                    out.details["ambiguity"] = "wordPrecision"
                } else if candidate.bus == .i2s {
                    // Without padding a one-clock delay is only a convention.
                    out.confidence *= 0.88
                    out.details["ambiguity"] = "alignment"
                }
            }
            probe(candidate, measured: out)
        }
        // Both polarities can have valid odd parity. Try the original source
        // order first regardless of the order of a requested channel subset.
        let pins = frame.channels.filter { available.contains($0) }
        for primary in frame.channels where channels.contains(primary) {
            try Task.checkCancellation()
            for bus in [LogicBus.arinc429, .mil1553] {
                if input.poles[primary] != nil { probe(configuration(bus, primary)) }
                if pins.contains(primary) {
                    for secondary in pins where secondary != primary {
                        var pair = configuration(bus, primary)
                        pair.secondary = secondary
                        probe(pair)
                    }
                }
            }
        }
        for data in available {
            try Task.checkCancellation()
            for bus in LogicBus.allCases where !bus.clocked && !bus.usbPair && !bus.bipolar {
                probe(configuration(bus, data))
                if bus == .swo {
                    var encoded = configuration(bus, data)
                    encoded.swoEncoding = .manchester
                    probe(encoded)
                }
            }
            for clock in available where clock != data {
                guard let line = input.signals[clock], line.edges.count >= 6 else { continue }
                if input.rateHz >= 6_000_000 {
                    for speed in [LogicBus.usbls, .usbfs] {
                        var usb = configuration(speed, data)
                        usb.secondary = clock
                        probe(usb)
                    }
                }
                let others = available.filter { $0 != data && $0 != clock }
                var twoWire = configuration(.i2c, data)
                twoWire.clock = clock
                probe(twoWire)
                if let wire = best[.i2c], wire.options == twoWire, wire.confidence >= 0.40 {
                    for kind in [LogicBus.i2creg, .smbus, .pmbus] {
                        twoWire.bus = kind
                        probe(twoWire)
                    }
                }
                var debug = configuration(.swd, data)
                debug.clock = clock
                probe(debug)
                for pin in others {
                    guard let selector = input.signals[pin], selector.edges.count * 8 <= line.edges.count else { continue }
                    var audio = configuration(.i2s, data)
                    audio.clock = clock
                    audio.select = pin
                    audio.wordBits = 0
                    for format in [LogicBus.i2s, .lj, .rj, .tdm] {
                        audio.bus = format
                        probeAudio(audio)
                    }
                }
                // Without CS the polarity and word alignment are provisional.
                // With CS, infer the idle level from the inactive interval.
                for pin in [nil] + others.map(Optional.some) {
                    var spi = configuration(.spi, data)
                    spi.clock = clock
                    spi.select = pin
                    var idle = line[0]
                    if let pin {
                        guard let cs = input.signals[pin], cs.edges.count * 4 <= line.edges.count else { continue }
                        spi.activeHigh = !cs[0]
                        if let first = cs.edges.first { idle = line[first - 1] }
                        spi.secondary = others.first { $0 != pin }
                    }
                    for mode in idle ? [2, 3] : [0, 1] {
                        spi.spiMode = mode
                        probe(spi)
                        if pin != nil && (mode == 0 || mode == 3) {
                            var flash = spi
                            flash.bus = .spiflash
                            probe(flash)
                        }
                    }
                }
            }
        }
        // An IDCODE scan can keep TDI permanently at zero. TCK, TMS and
        // TDO still need activity to support a useful identification.
        if channels.count == 4 && available.count >= 3 {
            for clock in available {
                guard let line = input.signals[clock], line.edges.count >= 32 else { continue }
                for mode in available where mode != clock {
                    guard let control = input.signals[mode], control.edges.count < line.edges.count else { continue }
                    for output in available where output != clock && output != mode {
                        guard let data = channels.first(where: { $0 != clock && $0 != mode && $0 != output }),
                              available.contains(data) || input.signals[data]?.edges.isEmpty == true else { continue }
                        var tap = configuration(.jtag, data)
                        tap.clock = clock
                        tap.select = mode
                        tap.secondary = output
                        probe(tap)
                    }
                }
            }
        }
        // A register read is also an I²C transaction. Use additional
        // semantic evidence only on the same wires. Keep both options.
        func prefer(_ upper: LogicBus, over lower: LogicBus) {
            guard let interpretation = best[upper], let physical = best[lower],
                  interpretation.confidence >= 0.82,
                  interpretation.options.clock == physical.options.clock,
                  interpretation.options.data == physical.options.data ||
                    (upper == .spiflash && interpretation.options.secondary == physical.options.data) else { return }
            best[lower]?.confidence = min(physical.confidence, interpretation.confidence - 0.09)
        }
        prefer(.spiflash, over: .spi)
        prefer(.i2creg, over: .i2c)
        for lower in [LogicBus.i2creg, .i2c] { prefer(.smbus, over: lower) }
        if let power = best[.pmbus], (Int(power.evidence["engineeringValues"] ?? "") ?? 0) > 0 {
            for lower in [LogicBus.smbus, .i2creg, .i2c] { prefer(.pmbus, over: lower) }
        } else if let power = best[.pmbus] {
            best[.pmbus]?.confidence = min(0.67, power.confidence)
        }
        // A regular serial clock and a short return trace can also look
        // like UART. Prefer verified framing using that line in any role.
        for bus in [LogicBus.uart, .rs232] {
            guard let raw = best[bus] else { continue }
            if best.values.contains(where: {
                $0.options.names.contains(raw.options.data) && $0.options.bus != .uart &&
                $0.options.bus != .rs232 && $0.confidence >= 0.80
            }) {
                best[bus]?.confidence *= 0.45
            }
        }
        candidates = best.values.sorted {
            $0.confidence == $1.confidence ? $0.options.bus.rawValue < $1.options.bus.rawValue :
                $0.confidence > $1.confidence
        }
    }

    /// Keep the full span for sparse captures, including slow IR links. On
    /// dense multi-million-point inputs, start near the first activity and
    /// bound the number of bits considered by the pin permutations.
    private static func window(_ frame: ScopeFrame, _ range: Range<Int>, _ channels: [String],
                               _ options: LogicOptions) throws -> LogicInput {
        let input = try LogicInput(frame: frame, range: range, channels: channels, options: options, detectPolar: true)
        let capacity = 262_144
        let activity = input.signals.values.reduce(0) { $0 + $1.edges.count }
        guard range.count > capacity, activity > 16_384 else { return input }
        let edge = input.signals.values.compactMap { $0.edges.first }.min() ?? 0
        let first = min(range.upperBound - capacity, range.lowerBound + max(0, edge - 4_096))
        return try LogicInput(frame: frame, range: first..<(first + capacity),
                              channels: channels, options: options, detectPolar: true)
    }
}
