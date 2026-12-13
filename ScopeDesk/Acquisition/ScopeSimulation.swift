import Foundation

/// Deterministic, sample-addressable test source. Parameters are independent
/// of the digitizer's range and decimation table.
struct ScopeSimulation: Codable, Equatable, Sendable {
    enum Shape: String, Codable, CaseIterable, Sendable {
        case sine, square, triangle, sawtooth, pulse, sweep, noise, dc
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
            throw ScopeError("模拟源需要有效采样率、1 至 200 万点及至少一个有效通道")
        }
        let limit = sqrt(Double.greatestFiniteMagnitude / Double(samples) / 2)
        for (name, s) in channels {
            guard [s.amplitudeV, s.offsetV, s.phaseDeg, s.duty, s.noiseV, s.frequencyHz,
                   s.endHz, s.sweepS].allSatisfy(\.isFinite),
                  s.amplitudeV >= 0, s.noiseV >= 0, s.amplitudeV + abs(s.offsetV) + s.noiseV <= limit else {
                throw ScopeError("\(name) 模拟参数须为有限值，幅值与噪声峰值须非负且在数值范围内")
            }
            if ![.noise, .dc].contains(s.shape), !(s.frequencyHz > 0 && s.frequencyHz < rateHz / 2) {
                throw ScopeError("\(name) 频率须大于零且小于采样率的一半")
            }
            if s.shape == .pulse, !(s.duty > 0 && s.duty < 1) {
                throw ScopeError("\(name) 脉冲占空比须在 0 和 1 之间")
            }
            if s.shape == .sweep {
                let period = s.sweepS * rateHz
                guard s.endHz > 0, s.endHz < rateHz / 2, period >= 2, period.isFinite else {
                    throw ScopeError("\(name) 扫频终点须大于零且小于采样率的一半，扫频周期至少两个样点")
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

    fileprivate func column(_ s: Signal, channel: Int, first: Int) -> [Double] {
        let phase = s.phaseDeg.truncatingRemainder(dividingBy: 360) / 360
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
            throw ScopeError("模拟源的起始样点越界")
        }
        var columns = [String: [Double]]()
        var details = ["seed": String(settings.seed)]
        for (channel, name) in ScopeSettings.names.enumerated() {
            guard let signal = settings.channels[name] else { continue }
            columns[name] = settings.column(signal, channel: channel, first: first)
            details[name] = signal.shape.rawValue
        }
        return try ScopeFrame(channels: columns.keys.sorted(), values: columns, unit: "V",
                              startS: Double(first) / settings.rateHz, intervalS: 1 / settings.rateHz,
                              source: "模拟信号", first: first,
                              metadata: Metadata(format: "simulation", origin: "simulation",
                                                 totalSamples: first + settings.samples, details: details))
    }
}
