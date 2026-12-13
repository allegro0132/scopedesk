import Foundation

/// Thresholds are in source units. A logic decode never changes the timebase
/// or voltage calibration of the analog frame that supplied the samples.
struct LogicInput: Sendable {
    let range: Range<Int>
    let rateHz: Double
    let suppliedRate: Bool
    let levels: [String: Double]
    let digital: Set<String>
    let signals: [String: LogicSignal]
    let hysteresis: Double
    /// Derived only for a single three-level input. Keep the original signal
    /// for two-level decoders during a shared automatic scan.
    struct Poles: Sendable {
        let positive, negative: LogicSignal
        let high, low: Double
    }
    let poles: [String: Poles]

    init(frame: ScopeFrame, range: Range<Int>, channels: [String], options: LogicOptions,
         detectPolar: Bool = false) throws {
        guard range.lowerBound >= 0, !range.isEmpty, range.upperBound <= frame.count,
              !channels.isEmpty, channels.count <= 4, Set(channels).count == channels.count,
              Set(channels).isSubset(of: frame.channels) else {
            throw ScopeError(L("Select distinct logic signals and a valid sample range."))
        }
        let rate: Double
        if let dt = frame.intervalS {
            guard options.rateHz == nil else { throw ScopeError(L("This frame already has a sample rate. Leave the override blank.")) }
            rate = 1 / dt
        } else if let requested = options.rateHz {
            rate = requested
        } else { throw ScopeError(L("This frame has no timebase. Enter the verified logic sample rate.")) }
        guard rate.isFinite, rate > 0, rate <= 1e15, (Double(frame.count) / rate).isFinite,
              options.threshold?.isFinite != false, options.hysteresis.isFinite, options.hysteresis >= 0 else {
            throw ScopeError(L("Invalid sample rate, threshold, or hysteresis."))
        }

        var spans = [String: (Double, Double)]()
        var low = Double.infinity, high = -Double.infinity
        for name in channels {
            guard let column = frame.values[name] else { throw ScopeError(L("Logic channel not found.")) }
            var lo = Double.infinity, hi = -Double.infinity
            for x in column[range] { lo = min(lo, x); hi = max(hi, x) }
            if options.threshold == nil && hi > lo && range.count >= 128 {
                let values = column[range]
                let fitted = PlateauHistogram(values, low: lo, high: hi).fitted(to: values)
                lo = fitted.low; hi = fitted.high
            }
            spans[name] = (lo, hi)
            low = min(low, lo)
            high = max(high, hi)
        }
        var levels = [String: Double]()
        var inputs = [String: LogicSignal]()
        var poles = [String: Poles]()
        var digital = Set<String>()
        for name in channels {
            guard let column = frame.values[name], let (lo, hi) = spans[name] else {
                throw ScopeError(L("Logic channel not found."))
            }
            // Static chip-select or return lines share the other traces'
            // midpoint. A constant single trace has no decodable transitions.
            let center = lo == hi ? (low + high) * 0.5 : (lo + hi) * 0.5
            let level = options.threshold ?? center
            let up = level + options.hysteresis, down = level - options.hysteresis
            guard up.isFinite, down.isFinite else { throw ScopeError(L("The logic threshold is out of range.")) }
            var binary = [UInt8]()
            binary.reserveCapacity(range.count)
            var bit: UInt8 = column[range.lowerBound] > level ? 1 : 0
            let delta = (hi - lo) * 0.15
            var near = 0, centerHits = 0
            let testPolar = options.bus.bipolar && options.secondary == nil && options.data == name
            let neutral = min(hi - level, level - lo) * 0.3
            for x in column[range] {
                if x > up { bit = 1 }
                else if x <= down { bit = 0 }
                if x <= lo + delta || x >= hi - delta { near += 1 }
                if detectPolar && abs(x - level) < neutral { centerHits += 1 }
                binary.append(bit)
            }
            // Reject smooth analog inputs during automatic protocol detection.
            // A manual threshold opts in to digitizing those signals.
            if hi > lo && near * 4 >= range.count * 3 { digital.insert(name) }
            levels[name] = level
            inputs[name] = LogicSignal(bits: binary, rateHz: rate)
            if testPolar || (detectPolar && centerHits >= 2 && near >= 8 &&
                             (centerHits + near) * 4 >= range.count * 3) {
                let p = (hi + level) * 0.5, n = (lo + level) * 0.5
                let h = options.hysteresis
                guard p - h > level, n + h < level, p + h < hi, n - h > lo else {
                    if testPolar && !detectPolar && hi != lo {
                        throw ScopeError(L("The three-level zero threshold or hysteresis falls outside the range between the low and high levels."))
                    }
                    continue
                }
                var positive = [UInt8](), negative = [UInt8]()
                positive.reserveCapacity(range.count)
                negative.reserveCapacity(range.count)
                var plus: UInt8 = column[range.lowerBound] > p ? 1 : 0
                var minus: UInt8 = column[range.lowerBound] < n ? 1 : 0
                for x in column[range] {
                    if x > p + h { plus = 1 } else if x <= p - h { plus = 0 }
                    if x < n - h { minus = 1 } else if x >= n + h { minus = 0 }
                    positive.append(plus)
                    negative.append(minus)
                }
                poles[name] = Poles(positive: LogicSignal(bits: positive, rateHz: rate),
                                    negative: LogicSignal(bits: negative, rateHz: rate), high: p, low: n)
            }
        }
        self.range = range
        self.rateHz = rate
        self.suppliedRate = frame.intervalS == nil
        self.levels = levels
        self.digital = digital
        self.signals = inputs
        self.poles = poles
        self.hysteresis = options.hysteresis
    }

    func signal(_ name: String, inverted: Bool = false) throws -> LogicSignal {
        guard let input = signals[name] else { throw ScopeError(L("Logic channel {0} is unavailable.", name)) }
        if !inverted { return input }
        return LogicSignal(bits: input.bits.map { 1 - $0 }, rateHz: rateHz)
    }

    /// Only start positions are rebased. Pixel positions or wall-clock time
    /// are never used to map decoded bytes back onto the original capture.
    func rebase(_ event: LogicEvent) throws -> LogicEvent {
        guard event.first >= 0, event.count > 0, event.count <= range.count,
              event.first <= range.count - event.count else { throw ScopeError(L("A protocol event extends beyond the decode selection.")) }
        var item = event
        item.first += range.lowerBound
        return item
    }
}
