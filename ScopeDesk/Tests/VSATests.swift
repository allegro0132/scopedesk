import Foundation

@main private enum VSATests {
    static let rate = 1_000_000.0
    static let dt = 1 / rate
    static let twoPi = 2 * Double.pi

    private static func check(_ condition: @autoclosure () throws -> Bool, _ line: Int = #line) throws {
        if try !condition() { throw ScopeError("VSATests.swift:\(line) check failed") }
    }

    private static func near(_ actual: Double?, _ expected: Double, _ tolerance: Double = 1e-9,
                             _ line: Int = #line) throws {
        guard let actual, actual.isFinite, abs(actual - expected) <= tolerance else {
            throw ScopeError("VSATests.swift:\(line) expected \(expected) ± \(tolerance), got \(String(describing: actual))")
        }
    }

    private static func reject(_ operation: @autoclosure () throws -> VSAReport, _ line: Int = #line) throws {
        do { _ = try operation() } catch { return }
        throw ScopeError("VSATests.swift:\(line) invalid input accepted")
    }

    private struct Random {
        var state: UInt64 = 88
        mutating func unit() -> Double {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Double(state >> 11) * 0x1p-53
        }
        mutating func gaussian() -> (Double, Double) {
            let amplitude = sqrt(-2 * log(1 - unit()))
            let phase = twoPi * unit()
            return (amplitude * cos(phase), amplitude * sin(phase))
        }
    }

    private struct Signal {
        var i, q: [Double]
        let indices: [Int]

        mutating func distort(gain: Double, frequency: Double, phase: Double, noise: Double = 0) {
            var generator = Random(state: 9001)
            for k in i.indices {
                let angle = twoPi * (frequency * Double(k) / rate + phase / 360)
                let x = gain * i[k], y = gain * q[k]
                let n = noise > 0 ? generator.gaussian() : (0.0, 0.0)
                i[k] = x * cos(angle) - y * sin(angle) + noise * n.0
                q[k] = x * sin(angle) + y * cos(angle) + noise * n.1
            }
        }

        func report(_ settings: VSASettings) throws -> VSAReport {
            let r = try VSAReport(i[...], q[...], intervalS: dt, settings: settings)
            if CommandLine.arguments.contains("--details") {
                func f(_ v: Double?) -> String { v.map { String(format: "%.7g", $0) } ?? "-" }
                let summary = [r.timingOffsetSamples, r.frequencyOffsetHz, r.phaseOffsetDeg, r.gain, r.evmRMSPercent]
                print(settings.modulation, r.symbolCount, summary.map(f).joined(separator: " "), r.warnings)
            }
            return r
        }
    }

    // Literal PSK coordinates and Cartesian alphabets independent of the
    // receiver's quantizer, normalization and constellation generation.
    private static func alphabet(_ mode: VSAModulation) -> [(Double, Double)] {
        let s = sqrt(0.5)
        let side: Int, norm: Double
        switch mode {
        case .bpsk: return [(1, 0), (-1, 0)]
        case .qpsk: return [(s, s), (-s, s), (-s, -s), (s, -s)]
        case .psk8: return [(1, 0), (s, s), (0, 1), (-s, s), (-1, 0), (-s, -s), (0, -1), (s, -s)]
        case .qam16: side = 4; norm = sqrt(10)
        case .qam64: side = 8; norm = sqrt(42)
        case .qam256: side = 16; norm = sqrt(170)
        }
        var points = [(Double, Double)]()
        for y in stride(from: 1 - side, to: side, by: 2) {
            for x in stride(from: 1 - side, to: side, by: 2) {
                points.append((Double(x) / norm, Double(y) / norm))
            }
        }
        return points
    }

    // Independent pulse train sampled on the receiver's time grid. The
    // transmitter sums shifted analytical pulses in time, with more support
    // than the receiver FIR and no shared filtering or interpolation code.
    private static func make(_ mode: VSAModulation, count: Int, sps: Double, center: Double,
                             rolloff: Double? = nil, seed: UInt64 = 88) -> Signal {
        let symbols = alphabet(mode)
        var random = Random(state: seed)
        let labels = (0..<count).map { _ in Int(random.unit() * Double(symbols.count)) }
        let n = Int((sps * Double(count)).rounded())
        var i = [Double](repeating: 0, count: n), q = i
        if let beta = rolloff {
            func pulse(_ t: Double) -> Double {
                if abs(t) < 1e-10 { return 1 + beta * (4 / .pi - 1) }
                let arg = Double.pi * t
                if beta == 0 { return sin(arg) / arg }
                let u = 4 * beta * t
                if abs(abs(u) - 1) < 1e-8 {
                    let a = Double.pi / (4 * beta)
                    return beta * (sin(a + .pi / 4) - 2 / .pi * cos(a + .pi / 4))
                }
                let value = cos((1 + beta) * arg) + sin((1 - beta) * arg) / u
                return value * (4 * beta / .pi) / (1 - u * u)
            }
            for k in labels.indices {
                let mid = center + Double(k) * sps
                let lo = max(0, Int(mid - 16 * sps)), hi = min(n - 1, Int(mid + 16 * sps))
                let d = symbols[labels[k]]
                for j in lo...hi {
                    let h = pulse((Double(j) - mid) / sps) / sqrt(sps)
                    i[j] += h * d.0
                    q[j] += h * d.1
                }
            }
        } else {
            for j in 0..<n {
                let k = min(count - 1, max(0, Int(floor((Double(j) - center) / sps + 0.5))))
                let d = symbols[labels[k]]
                i[j] = d.0
                q[j] = d.1
            }
        }
        return Signal(i: i, q: q, indices: labels)
    }

    static func acquisition() throws {
        for mode in VSAModulation.allCases {
            let reference = alphabet(mode)
            let expected = mode.constellation
            try check(reference.count == expected.count)
            for j in reference.indices {
                try near(expected[j].i, reference[j].0)
                try near(expected[j].q, reference[j].1)
            }
            let sps = 8.0, timing = 3.5
            let frequency = mode == .psk8 ? -4201.25 : 8923.1234
            var source = make(mode, count: 2048, sps: sps, center: timing)
            source.distort(gain: 0.72, frequency: frequency, phase: -13.2)
            let r = try source.report(.init(modulation: mode, symbolRateHz: rate / sps))
            try check(r.reliable && r.symbolCount == source.indices.count)
            try check(r.symbols.map(\.decision) == source.indices)
            try near(r.timingOffsetSamples, timing, 1e-7)
            try near(r.frequencyOffsetHz, frequency, 1e-6)
            try near(r.phaseOffsetDeg, -13.2, 1e-5)
            try near(r.gain, 0.72, 1e-7)
            try near(r.evmRMSPercent, 0, 1e-5)
            try check(r.firstSample == 0 && r.matchedFilterTaps == 0 && r.samplesUsed == source.i.count)
            let encoded = try JSONEncoder().encode(r)
            let object = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
            try check(encoded.count < 2048 && object["symbols"] == nil && object["symbolCount"] != nil)
            let roundtrip = try JSONDecoder().decode(VSASettings.self, from: JSONEncoder().encode(r.settings))
            try check(roundtrip == r.settings)
        }
    }

    static func fractionalAndNoise() throws {
        for mode in VSAModulation.allCases {
            let sps = 7.25, center = 3.2
            let freq = -3017.53
            var source = make(mode, count: 4096, sps: sps, center: center)
            source.distort(gain: 0.83, frequency: freq, phase: 11.7, noise: 0.007)
            let result = try source.report(.init(modulation: mode, symbolRateHz: rate / sps))
            try check(result.reliable && result.symbolCount == source.indices.count)
            try check(result.symbols.map(\.decision) == source.indices)
            try near(result.timingOffsetSamples, center, 0.18)
            try near(result.frequencyOffsetHz, freq, 0.05)
            try near(result.phaseOffsetDeg, 11.7, 0.07)
            try near(result.gain, 0.83, 0.001)
            try near(result.evmRMSPercent, 100 * 0.007 * sqrt(4.0 / 3) / 0.83, 0.07)
            try near(result.merDB, -20 * log10(result.evmRMSPercent! / 100))
            try check(result.evmPeakPercent! > result.evmRMSPercent!)
        }
    }

    static func matchedFilter() throws {
        for (mode, sps, rolloff, center) in [(VSAModulation.qpsk, 4.0, 0.25, 1.0),
                                          (.qam64, 4.25, 0.35, 1.74), (.qam256, 6.5, 0.3, 2.2),
                                          (.psk8, 2.5, 0.25, 0.7)] {
            var source = make(mode, count: 2048, sps: sps, center: center, rolloff: rolloff)
            source.distort(gain: 0.85, frequency: 4150.6, phase: 13)
            let settings = VSASettings(modulation: mode, symbolRateHz: rate / sps,
                                       rrcRollOff: rolloff, rrcSpan: 16)
            let r = try source.report(settings)
            try check(r.reliable && r.matchedFilterTaps == Int(sps * 16) + 1)
            try near(r.timingOffsetSamples, center, 0.02)
            try near(r.frequencyOffsetHz, 4150.6, 0.14)
            try near(r.phaseOffsetDeg, 13, 0.2)
            try near(r.gain, 0.85, 0.005)
            try check(r.evmRMSPercent! < 1.4)
            for z in r.symbols {
                let k = Int(((z.sample - center) / sps).rounded())
                try check(source.indices[k] == z.decision)
                let margin = Double((r.matchedFilterTaps - 1) / 2 + 12)
                try check(z.sample >= margin && z.sample <= Double(source.i.count - 1) - margin)
            }
        }
    }


    static func fixedAndPartial() throws {
        let sps = 10.0, t = 4.5, phase = 5.0
        var source = make(.bpsk, count: 256, sps: sps, center: t)
        source.distort(gain: 1.1, frequency: 0, phase: phase)
        let settings = VSASettings(modulation: .bpsk, timingOffsetSamples: t,
                                   frequencyOffsetHz: 0, phaseOffsetDeg: 0, gain: 1)
        let sentinels = [Double](repeating: .nan, count: 13)
        let i = (sentinels + source.i + sentinels)[13..<(13 + source.i.count)]
        let q = (sentinels + source.q + sentinels)[13..<(13 + source.q.count)]
        let report = try VSAReport(i, q, intervalS: dt, settings: settings)
        let expected = 100 * sqrt(2.21 - 2.2 * cos(phase * twoPi / 360))
        try near(report.evmRMSPercent, expected)
        try near(report.evmPeakPercent, expected)
        try near(report.magnitudeErrorRMSPercent, 10)
        try near(report.magnitudeErrorPeakPercent, 10)
        try near(report.phaseErrorRMSDeg, phase)
        try near(report.phaseErrorPeakDeg, phase)
        try near(report.merDB, 20 * log10(100 / expected))
        try near(report.gain, 1)
        try near(report.phaseOffsetDeg, 0)
        try check(report.firstSample == 13 && report.samplesUsed == 2560)
        for (k, z) in report.symbols.enumerated() {
            try check(z.index == k && z.decision == source.indices[k])
            try near(z.phaseErrorDeg, phase)
            try near(z.sample, 13 + t + Double(k) * sps)
            try near(z.magnitudeErrorPercent, 10)
            try near(z.evmPercent, expected)
        }

        // An unbalanced QAM record exercises reference RMS normalization.
        let corner = 3 / sqrt(10.0)
        let x = (0..<1280).map { ($0 / 10).isMultiple(of: 2) ? corner * 0.95 : -corner * 0.95 }
        var fixed = settings
        fixed.modulation = .qam16
        let qam = try VSAReport(x[...], x[...], intervalS: dt, settings: fixed)
        try near(qam.referenceRMS, sqrt(1.8))
        try near(qam.evmRMSPercent, 5)
        try near(qam.symbols.first?.magnitudeErrorPercent, -5)
        try check(!qam.reliable && !qam.warnings.isEmpty)
        // Automatic carrier acquisition has a rotational ambiguity. A known
        // manual phase and a user-specified wide frequency resolve it.
        var high = make(.qpsk, count: 1024, sps: sps, center: t)
        high.distort(gain: 1.4, frequency: 32_000, phase: 116)
        let explicit = try high.report(.init(frequencyOffsetHz: 32_000, phaseOffsetDeg: 116))
        try check(explicit.reliable && explicit.symbols.map(\.decision) == high.indices)
        try near(explicit.evmRMSPercent, 0, 1e-8)
        try near(explicit.phaseOffsetDeg, 116)
        let auto = try high.report(.init())
        try check(!auto.reliable && !auto.warnings.isEmpty)

        var partial = make(.qam16, count: 1024, sps: sps, center: t)
        partial.distort(gain: 0.77, frequency: 2050.75, phase: -25)
        let constrained = try partial.report(.init(modulation: .qam16, timingOffsetSamples: t,
                                                  phaseOffsetDeg: -25, gain: 0.77))
        try near(constrained.frequencyOffsetHz, 2050.75, 1e-6)
        try near(constrained.phaseOffsetDeg, -25)
        try near(constrained.evmRMSPercent, 0, 1e-6)
    }

    static func unlock() throws {
        let silence = [Double](repeating: 0, count: 4096)
        let empty = try VSAReport(silence[...], silence[...], intervalS: dt, settings: .init())
        try check(!empty.reliable && empty.symbols.isEmpty && empty.merDB == nil && !empty.warnings.isEmpty)
        let constant = [Double](repeating: 1.3, count: 4096)
        let dc = try VSAReport(constant[...], silence[...], intervalS: dt, settings: .init())
        try check(!dc.reliable && !dc.warnings.isEmpty)
        var carrier = Signal(i: constant, q: silence, indices: [])
        carrier.distort(gain: 1, frequency: 25_000, phase: 33)
        let tone = try carrier.report(.init())
        try check(!tone.reliable && !tone.warnings.isEmpty)
        var random = Signal(i: silence, q: silence, indices: [])
        random.distort(gain: 0, frequency: 0, phase: 0, noise: 1)
        for mode in VSAModulation.allCases {
            let r = try random.report(.init(modulation: mode))
            try check(!r.reliable && !r.warnings.isEmpty)
            _ = try JSONEncoder().encode(r)
        }
        let source = make(.qpsk, count: 1024, sps: 10, center: 4.5)
        let wrong = try source.report(.init(modulation: .qam64))
        try check(!wrong.reliable && !wrong.warnings.isEmpty)
        let clock = try source.report(.init(symbolRateHz: 91_700))
        try check(!clock.reliable && !clock.warnings.isEmpty)
        for baud in [50_000.0, 200_000, 300_000] {
            let multiple = try source.report(.init(symbolRateHz: baud))
            try check(!multiple.reliable && !multiple.warnings.isEmpty)
        }
        let subset = try source.report(.init(modulation: .psk8))
        try check(!subset.reliable && !subset.warnings.isEmpty)
        let few = try source.report(.init(maxSymbols: 16))
        try check(few.symbolCount == 16 && !few.reliable && !few.warnings.isEmpty)
        let partial = try VSAReport(source.i.prefix(100), source.q.prefix(100), intervalS: dt, settings: .init())
        try check(partial.symbolCount == 0 && partial.evmRMSPercent == nil && !partial.warnings.isEmpty)
        let tooShort = try VSAReport(source.i.prefix(249), source.q.prefix(249), intervalS: dt,
                                     settings: .init(rrcRollOff: 0.5))
        try check(tooShort.symbols.isEmpty && !tooShort.warnings.isEmpty)
        let zeroSample = [Double](repeating: 0, count: 10)
        let missing = Signal(i: zeroSample + source.i, q: zeroSample + source.q, indices: [])
        let r = try missing.report(.init(timingOffsetSamples: 4, frequencyOffsetHz: 0, phaseOffsetDeg: 0, gain: 1))
        try check(!r.reliable && r.symbols[0].phaseErrorDeg == nil && r.phaseErrorRMSDeg != nil)
    }

    static func clockEvidence() throws {
        let periodic = L("Decisions change at fixed intervals. The selected symbol rate may be a multiple of the actual rate.")
        let weakClock = L("Weak edge alignment with the symbol clock. Check symbol rate, timing offset and pulse shaping.")
        let wrongLO = L("Manual frequency offset disagrees with sample phase changes. Check its magnitude and sign.")
        // A wrong clock or LO can discard, repeat or rotate clean symbols
        // while the nearest-neighbour EVM stays excellent.
        for mode in VSAModulation.allCases {
            let order = mode == .bpsk ? 2.0 : (mode == .psk8 ? 8.0 : 4.0)
            var x = make(mode, count: 2048, sps: 10, center: 4.5)
            x.distort(gain: 0.7, frequency: 420, phase: 12, noise: 0.005)
            let reference = try x.report(.init(modulation: mode, timingOffsetSamples: 4.5, frequencyOffsetHz: 420))
            try check(reference.reliable && reference.symbols.map(\.decision) == x.indices)
            for beta: Double? in [nil, 0.35] {
                let repeat5 = try x.report(.init(modulation: mode, symbolRateHz: 500_000, rrcRollOff: beta))
                try check(!repeat5.reliable && repeat5.evmRMSPercent! < 3)
                try check(repeat5.warnings.contains(periodic))
            }
            for baud in [50_000.0, 150_000] {
                let wrong = try x.report(.init(modulation: mode, symbolRateHz: baud, timingOffsetSamples: 4.5))
                try check(!wrong.reliable && wrong.evmRMSPercent! < 1)
                try near(wrong.timingOffsetSamples, 4.5)
                try check(wrong.warnings.contains(weakClock))
            }
            let shifted = 420 + 100_000 / order
            let alias = try x.report(.init(modulation: mode, frequencyOffsetHz: shifted))
            try check(!alias.reliable && alias.evmRMSPercent! < 1)
            try near(alias.frequencyOffsetHz, shifted)
            try check(alias.warnings.contains(wrongLO))
        }
        // The residue test must work for shifted sequences and higher
        // multiples, without treating a long constant preamble as periodic.
        let signal = make(.qpsk, count: 1024, sps: 14, center: 6.5)
        let cropped = try VSAReport(signal.i.dropFirst(4), signal.q.dropFirst(4), intervalS: dt,
                                    settings: .init(symbolRateHz: rate / 2))
        try check(!cropped.reliable && cropped.warnings.contains(periodic))
        var preamble = make(.qpsk, count: 2048, sps: 10, center: 4.5)
        for k in 0..<16_000 { preamble.i[k] = preamble.i[0]; preamble.q[k] = preamble.q[0] }
        preamble.distort(gain: 0.7, frequency: 420, phase: 12, noise: 0.005)
        for timing: Double? in [nil, 4.5] {
            let r = try preamble.report(.init(timingOffsetSamples: timing))
            try check(r.reliable && r.evmRMSPercent! < 1)
            try near(r.frequencyOffsetHz, 420, 0.1)
        }
        // Manually timed Nyquist sinc pulses have a weak edge moment,
        // but the input bandwidth is consistent with the known clock.
        let shaped = make(.qpsk, count: 2048, sps: 10, center: 4, rolloff: 0)
        let ok = try shaped.report(.init(timingOffsetSamples: 4, frequencyOffsetHz: 0))
        try check(ok.reliable && ok.evmRMSPercent! < 1e-8)
        let skipped = try shaped.report(.init(symbolRateHz: 50_000, timingOffsetSamples: 4, frequencyOffsetHz: 0))
        try check(!skipped.reliable && skipped.evmRMSPercent! < 1e-8)
        // At a fractional SPS, the quantized edge pattern can itself
        // contain a component at half the true baud.
        let fractional = make(.qpsk, count: 2048, sps: 2.5, center: 0.88)
        for timing: Double? in [nil, 0.88] {
            let right = try fractional.report(.init(symbolRateHz: 400_000, timingOffsetSamples: timing))
            let half = try fractional.report(.init(symbolRateHz: 200_000, timingOffsetSamples: timing))
            try check(right.reliable && !half.reliable)
        }
    }

    static func limits() throws {
        let original = make(.qpsk, count: 256, sps: 2, center: 0.5)
        let i = original.i, q = original.q
        for option: VSASettings in [.init(symbolRateHz: 0), .init(symbolRateHz: .nan), .init(symbolRateHz: 500_001),
            .init(symbolRateHz: 100), .init(timingOffsetSamples: -1), .init(timingOffsetSamples: 10),
            .init(timingOffsetSamples: .nan), .init(frequencyOffsetHz: 500_000), .init(frequencyOffsetHz: .infinity),
            .init(phaseOffsetDeg: .infinity), .init(gain: 0), .init(gain: .nan), .init(gain: .leastNonzeroMagnitude),
            .init(rrcRollOff: -0.01), .init(rrcRollOff: 1.01), .init(rrcRollOff: .nan), .init(rrcSpan: 3),
            .init(rrcSpan: 9), .init(rrcSpan: 34), .init(maxSymbols: 15), .init(maxSymbols: 262_145)] {
            try reject(VSAReport(i[...], q[...], intervalS: dt, settings: option))
        }
        for value in [Double.nan, .infinity, .greatestFiniteMagnitude] {
            try reject(VSAReport(([value] + i)[...], ([0] + q)[...], intervalS: dt, settings: .init()))
        }
        for bad in [Double.nan, .infinity, .leastNonzeroMagnitude, 0, -1] {
            try reject(VSAReport(i[...], q[...], intervalS: bad, settings: .init()))
        }
        try reject(VSAReport([][...], [][...], intervalS: dt, settings: .init()))
        try reject(VSAReport(i[...], q.dropFirst(), intervalS: dt, settings: .init()))
        try reject(VSAReport(i.dropLast(), q.dropFirst(), intervalS: dt, settings: .init()))
        for vertical in [1e-280, 1e140] {
            var source = original
            source.distort(gain: vertical, frequency: 0, phase: 20)
            let r = try source.report(.init(symbolRateHz: rate / 2))
            try check(r.reliable)
            try near(r.gain! / vertical, 1, 1e-8)
            try near(r.evmRMSPercent, 0, 1e-7)
            _ = try JSONEncoder().encode(r)
        }
        for beta in [0.0, 0.25, 1] {
            let r = try original.report(.init(symbolRateHz: rate / 2, rrcRollOff: beta, rrcSpan: 4))
            try check(r.matchedFilterTaps == 9 && !r.symbols.isEmpty)
            _ = try JSONEncoder().encode(r)
        }
    }

    static func large() throws {
        var source = make(.qam256, count: 500_000, sps: 4, center: 1.5)
        source.distort(gain: 0.51, frequency: -6250.48, phase: 14.2)
        let start = Date()
        let result = try source.report(.init(modulation: .qam256, symbolRateHz: rate / 4, maxSymbols: 262_144))
        try check(result.reliable && result.symbolCount == 262_144 && !result.warnings.isEmpty)
        try check(result.symbols.map(\.decision) == Array(source.indices.prefix(result.symbolCount)))
        try near(result.frequencyOffsetHz, -6250.48, 1e-6)
        try near(result.evmRMSPercent, 0, 1e-5)
        try check(try JSONEncoder().encode(result).count < 2048)
        print("VSA 262144 × 256QAM: \(Date().timeIntervalSince(start)) s")
        let next = Date()
        let filtered = try source.report(.init(symbolRateHz: rate / 4096, rrcRollOff: 0.25, rrcSpan: 32))
        try check(filtered.samplesUsed == 2_000_000 && filtered.matchedFilterTaps == 131_073)
        try check(!filtered.symbols.isEmpty && !filtered.reliable)
        _ = try JSONEncoder().encode(filtered)
        print("VSA 2 M samples, 131073 taps: \(Date().timeIntervalSince(next)) s")
    }

    static func sweep() throws {
        for mode in VSAModulation.allCases {
            var random = Random(state: 31)
            let m = mode == .bpsk ? 2.0 : mode == .psk8 ? 8.0 : 4.0
            for sps in [2.0, 2.25, 3.7, 4.0, 10.0] {
                for shaped in [false, true] {
                    for j in 0..<12 {
                        let baud = rate / sps
                        let f = (random.unit() - 0.5) * baud / m * 0.92
                        let phase = (random.unit() - 0.5) * 330 / m
                        let center = shaped ? (random.unit() * 0.9 + 0.05) * sps : sps / 2 - 0.41
                        let beta: Double? = shaped ? (0.2 + random.unit() * 0.3) : nil
                        let count = [512, 1024, 2048][j % 3]
                        var x = make(mode, count: count, sps: sps, center: center, rolloff: beta, seed: UInt64(j + 338))
                        x.distort(gain: 0.7, frequency: f, phase: phase, noise: 0.001)
                        let r = try x.report(.init(modulation: mode, symbolRateHz: baud, rrcRollOff: beta, rrcSpan: 16))
                        try check(r.reliable && r.evmRMSPercent! < 3.5)
                        try near(r.frequencyOffsetHz, f, 4)
                    }
                }
            }
        }
        print("VSA: 720 deterministic randomized acquisition cases passed")
    }

    static func main() throws {
        try acquisition()
        try fractionalAndNoise()
        try matchedFilter()
        try fixedAndPartial()
        try unlock()
        try clockEvidence()
        try limits()
        if CommandLine.arguments.contains("--large") { try large() }
        if CommandLine.arguments.contains("--sweep") { try sweep() }
        print("VSA: all constellations, offset and timing, RRC, EVM/MER, quality and limits passed")
    }
}
