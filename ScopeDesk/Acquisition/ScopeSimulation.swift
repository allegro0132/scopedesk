import Foundation

/// Deterministic, sample-addressable test source. Parameters are independent
/// of the digitizer's range and decimation table.
struct ScopeSimulation: Codable, Equatable, Sendable {
    enum Shape: String, Codable, CaseIterable, Sendable {
        case sine, square, triangle, sawtooth, pulse, pwm, nrz, audio, sweep, noise, dc
    }

    struct Signal: Codable, Equatable, Sendable {
        var shape: Shape = .sine
        var frequencyHz: Double = 1_000
        var amplitudeV: Double = 1
        var offsetV: Double = 0
        var phaseDeg: Double = 0
        var duty: Double = 0.25
        var noiseV: Double = 0
        var endHz: Double = 10_000
        var sweepS: Double = 0.01
    }

    var rateHz: Double = 1_000_000
    var samples: Int = 8_192
    var seed: UInt64 = 5_160
    var channels: [String: Signal] = [
        "A0": Signal(),
        "A1": Signal(amplitudeV: 0.7, phaseDeg: 60),
        "B0": Signal(shape: .pulse, frequencyHz: 500, amplitudeV: 0.6, offsetV: -0.3),
        "B1": Signal(shape: .triangle, frequencyHz: 250, amplitudeV: 0.5)
    ]

    func validate() throws {
        guard (1...Waveform.maxSamples).contains(samples), rateHz.isFinite, rateHz > 0,
              (Double(samples) / rateHz).isFinite, !channels.isEmpty,
              Set(channels.keys).isSubset(of: ScopeSettings.names) else {
            throw ScopeError(L("The simulator requires a valid sample rate, 1 to 2,000,000 samples, and at least one valid channel."))
        }
        let limit = sqrt(Double.greatestFiniteMagnitude / Double(samples) / 2)
        for (name, s) in channels {
            let peak = s.amplitudeV * (s.shape == .nrz ? 1 + Self.ringing : s.shape == .audio ? 1.015 : 1)
            guard [s.amplitudeV, s.offsetV, s.phaseDeg, s.duty, s.noiseV, s.frequencyHz,
                   s.endHz, s.sweepS].allSatisfy(\.isFinite),
                  s.amplitudeV >= 0, s.noiseV >= 0, peak + abs(s.offsetV) + s.noiseV <= limit else {
                throw ScopeError(L("All simulation settings for {0} must be finite. Amplitude and peak noise must be nonnegative and within range.", name))
            }
            if ![.noise, .dc].contains(s.shape), !(s.frequencyHz > 0 && s.frequencyHz < rateHz / 2) {
                throw ScopeError(L("The frequency for {0} must be positive and below half the sample rate.", name))
            }
            if s.shape == .nrz, s.frequencyHz > rateHz / 4 {
                throw ScopeError(L("The NRZ bit rate for {0} must allow at least four samples per bit.", name))
            }
            if s.shape == .audio, s.frequencyHz >= rateHz / 6 {
                throw ScopeError(L("The third harmonic of the audio test signal on {0} must be below half the sample rate.", name))
            }
            if s.shape == .pulse || s.shape == .pwm, !(s.duty > 0 && s.duty < 1) {
                throw ScopeError(L("The pulse duty cycle for {0} must be between 0 and 1.", name))
            }
            if s.shape == .sweep {
                let period = s.sweepS * rateHz
                guard s.endHz > 0, s.endHz < rateHz / 2, period >= 2, period.isFinite else {
                    throw ScopeError(L("The sweep end frequency for {0} must be positive and below half the sample rate. Each sweep must span at least two samples.", name))
                }
            }
        }
    }

    /// SplitMix64 finalizer on a counter. Different channels and the auxiliary
    /// noise generator use distinct streams. Seeking never depends on prior calls.
    private static func noise(_ counter: UInt64) -> Double {
        var x = counter
        x = (x ^ (x >> 30)) &* 0xbf58476d1ce4e5b9
        x = (x ^ (x >> 27)) &* 0x94d049bb133111eb
        x ^= x >> 31
        return Double(x >> 11) * 0x1p-52 - 1
    }

    private static let modulation = (0..<32).map { sin(2 * Double.pi * Double($0) / 32) }
    private static let ringing = 0.06

    /// PRBS7, x^7 + x^6 + 1. Emit the oldest bit first. Indexing a complete
    /// period avoids advancing an LFSR from sample zero on every seek.
    private static let symbols: [(level: Double, jitter: Double)] = {
        var state = 0x7f
        return (0..<127).map { i in
            let level = state & 64 == 0 ? -1.0 : 1.0
            let feedback = ((state >> 6) ^ (state >> 5)) & 1
            state = ((state << 1) & 127) | feedback
            return (level, 0.02 * sin(2 * Double.pi * 11 * Double(i) / 127))
        }
    }()

    /// Evaluate the nearest bit boundary. Both the rising and falling
    /// response settle before the midpoint of a UI, even at peak jitter.
    private static func nrz(_ symbol: Int, _ fraction: Double) -> Double {
        let edge = fraction < 0.5 ? symbol : (symbol + 1) % symbols.count
        let current = symbols[edge]
        let old = symbols[edge == 0 ? symbols.count - 1 : edge - 1].level
        if old == current.level { return old }
        let t = (fraction < 0.5 ? fraction : fraction - 1) - current.jitter
        if t <= -0.165 { return old }
        if t < 0.165 {
            // A 0.33 UI cubic transition has a 10–90% time of 0.201 UI.
            let x = (t + 0.165) / 0.33
            return old + (current.level - old) * x * x * (3 - 2 * x)
        }
        if t >= 0.465 { return current.level }
        let x = (t - 0.165) / 0.3
        return current.level * (1 + ringing * (1 - x) * (1 - x) * sin(4 * .pi * x))
    }

    fileprivate func column(_ s: Signal, channel: Int, first: Int) throws -> [Double] {
        let units = s.shape == .pwm ? Self.modulation.count : s.shape == .nrz ? Self.symbols.count : 1
        let phase = s.phaseDeg.truncatingRemainder(dividingBy: 360 * Double(units)) / 360
        let unitSamples = units > 1 ? rateHz / s.frequencyHz : 1
        let repeatSamples = unitSamples * Double(units)
        let depth = 0.6 * min(s.duty, 1 - s.duty)
        let start = s.frequencyHz / rateHz
        let stop = s.endHz / rateHz
        let period = s.sweepS * rateHz
        let stream = seed &+ UInt64(channel * 2 + 1) &* 0xd2b74407b1ce6e93
        var result = [Double]()
        result.reserveCapacity(samples)
        for i in first..<(first + samples) {
            let random = stream &+ UInt64(i) &* 0x9e3779b97f4a7c15
            let t = Double(i)
            let v: Double
            switch s.shape {
            case .noise:
                v = Self.noise(random)
            case .dc:
                v = 0
            case .sweep:
                // Integral of a repeating linear frequency ramp. Completed
                // sweeps contribute their full phase, even at a noninteger bin.
                let x = t.truncatingRemainder(dividingBy: period)
                let cycles = (t - x) * (start + stop) / 2 + x * (start + (stop - start) * (x / period) / 2)
                v = sin(2 * .pi * (cycles - floor(cycles) + phase))
            case .sine:
                let cycles = t * start
                v = sin(2 * .pi * (cycles - floor(cycles) + phase))
            case .audio:
                let cycles = t * start
                let theta = 2 * Double.pi * (cycles - floor(cycles) + phase)
                v = sin(theta) + 0.01 * sin(2 * theta) + 0.005 * sin(3 * theta)
            case .pwm, .nrz:
                // Reduce the absolute sample before adding phase so a large
                // seek cannot erase the fractional phase of the waveform.
                let local = t.truncatingRemainder(dividingBy: repeatSamples)
                let cycles = local / unitSamples + phase
                let whole = floor(cycles)
                guard let index = Int(exactly: whole), (-units...2 * units).contains(index) else {
                    throw ScopeError(L("The simulated signal phase is out of range."))
                }
                let cell = (index + units) % units
                if s.shape == .nrz {
                    v = Self.nrz(cell, cycles - whole)
                } else {
                    let modulated = s.duty + depth * Self.modulation[cell]
                    let width = min(Double(1).nextDown, max(Double.leastNonzeroMagnitude, modulated))
                    // Compare in sample units to avoid cancellation at the
                    // falling edge of integer-width pulses.
                    let high = unitSamples.isFinite
                        ? local.addingProduct(phase - whole, unitSamples) < width * unitSamples
                        : cycles - whole < width
                    v = high ? 1 : 0
                }
            case .square, .triangle, .sawtooth, .pulse:
                let cycles = t * start + phase
                let position = cycles - floor(cycles)
                if s.shape == .square { v = position < 0.5 ? 1 : -1 }
                else if s.shape == .triangle { v = 1 - 4 * abs(position - 0.5) }
                else if s.shape == .sawtooth { v = 2 * position - 1 }
                else { v = position < s.duty ? 1 : 0 }
            }
            let noise = s.noiseV == 0 ? 0 : s.noiseV * Self.noise(random &+ 0xd2b74407b1ce6e93)
            result.append(s.offsetV + s.amplitudeV * v + noise)
        }
        return result
    }
}

extension ScopeFrame {
    static func simulate(_ settings: ScopeSimulation = ScopeSimulation(), first: Int = 0) throws -> ScopeFrame {
        try settings.validate()
        guard first >= 0, first <= (1 << 52) - settings.samples else {
            throw ScopeError(L("The simulation starts outside the available sample range."))
        }
        var columns = [String: [Double]]()
        var details = ["seed": String(settings.seed)]
        for (channel, name) in ScopeSettings.names.enumerated() {
            guard let signal = settings.channels[name] else { continue }
            columns[name] = try settings.column(signal, channel: channel, first: first)
            details[name] = signal.shape.rawValue
        }
        return try ScopeFrame(channels: columns.keys.sorted(), values: columns, unit: "V",
                              startS: Double(first) / settings.rateHz, intervalS: 1 / settings.rateHz,
                              source: "Simulated signal", first: first,
                              metadata: Metadata(format: "simulation", origin: "simulation",
                                                 totalSamples: first + settings.samples, details: details))
    }
}
