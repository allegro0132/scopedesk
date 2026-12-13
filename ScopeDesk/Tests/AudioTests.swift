import Foundation

@main private enum AudioTests {
    static let rate = 48_000.0
    static let dt = 1 / rate

    static func check(_ condition: @autoclosure () throws -> Bool, _ line: Int = #line) throws {
        if try !condition() { throw ScopeError("AudioTests.swift:\(line) check failed") }
    }

    static func near(_ actual: Double?, _ expected: Double, _ tolerance: Double = 1e-9, _ line: Int = #line) throws {
        guard let actual, actual.isFinite, abs(actual - expected) <= tolerance else {
            throw ScopeError("AudioTests.swift:\(line) expected \(expected) ± \(tolerance), got \(String(describing: actual))")
        }
    }

    static func reject(_ value: @autoclosure () throws -> AudioReport, _ line: Int = #line) throws {
        do { _ = try value() } catch { return }
        throw ScopeError("AudioTests.swift:\(line) invalid arguments accepted")
    }

    // Synthesize in absolute time, independently of the centered fit.
    static func signal(_ n: Int, _ lines: [(hz: Double, peak: Double, phase: Double)], dc: Double = 0) -> [Double] {
        var samples = [Double](repeating: dc, count: n)
        for line in lines {
            let omega = 2 * Double.pi * line.hz / rate
            for i in samples.indices { samples[i] += line.peak * sin(omega * Double(i) + line.phase) }
        }
        return samples
    }

    static func noise(_ n: Int, seed: UInt64 = 42) -> [Double] {
        var state = seed
        return (0..<n).map { _ in
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            let uniform = Double(state >> 11) * 0x1p-53
            return sqrt(12) * (uniform - 0.5)
        }
    }

    static func definitions() throws {
        // Distinct coherent lines. The 21 kHz line is outside the default
        // band. The 591.8 Hz spur is inside and must contribute only to N.
        let f = 750.0
        let x = signal(8192, [(f, 0.6, 0.7), (2 * f, 0.06, 2), (3 * f, 0.08, -1),
                              (101 * rate / 8192, 0.1, 0.3), (21_000, 0.7, -2.1)], dc: 0.2)
        let settings = AudioSettings(harmonics: 3, fullScale: 1)
        let r = try AudioReport(x[...], unit: "V", intervalS: dt, settings: settings)
        try near(r.dc, 0.2)
        try near(r.rms, sqrt(0.04 + (0.36 + 0.01 + 0.01 + 0.49) / 2))
        try near(r.peak, x.map(abs).max()!)
        try near(r.crestFactor, r.peak / r.rms)
        try near(r.fundamentalHz, f)
        try near(r.fundamentalRMS, 0.6 / sqrt(2))
        try near(r.harmonicRMS, 0.1 / sqrt(2))
        try near(r.noiseRMS, 0.1 / sqrt(2))
        try near(r.residualRMS, 0.1)
        try near(r.bandRMS, sqrt(0.19))
        try near(r.thdPercent, 100 / 6)
        try near(r.thdDB, 20 * log10(1 / 6.0))
        try near(r.thdnPercent, 10 / sqrt(0.19))
        try near(r.thdnDB, 20 * log10(0.1 / sqrt(0.19)))
        try near(r.snrDB, 20 * log10(6.0))
        try near(r.sinadDB, 20 * log10(6 / sqrt(2.0)))
        try near(r.dBV, 20 * log10(0.6 / sqrt(2)))
        try near(r.dBFS, 20 * log10(0.6))
        try check(r.clippedSamples == x.filter({ abs($0) >= 1 }).count)
        try check(r.harmonics.map(\.order) == [2, 3])
        try near(r.harmonics[0].dBc, -20)
        try near(r.harmonics[1].frequencyHz, 2250)
        try near(r.harmonics[1].rms, 0.08 / sqrt(2))
        try near(r.resolutionHz, rate / 8192)
        try check(r.lowHz == 20 && r.highHz == 20_000 && r.fullScale == 1)
        let encoded = try JSONEncoder().encode(r)
        let keys = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        try check(encoded.count < 2500 && keys["spectrum"] == nil && keys["harmonics"] != nil)
        let roundTrip = try JSONDecoder().decode(AudioSettings.self, from: JSONEncoder().encode(settings))
        try check(roundTrip == settings)
    }

    static func weakDistortion() throws {
        let f = 997.314159265
        let clean = signal(13_777, [(f, 1, 0.23), (2 * f, 6e-7, -2.7),
                                    (3 * f, 8e-7, 1.2), (5 * f, 1e-9, 0.56)], dc: 5)
        let input = ([Double.nan] + clean + [Double.infinity])[1...clean.count]
        let r = try AudioReport(input, unit: "V", intervalS: dt)
        try check(r.samplesUsed == clean.count && r.spectrum.fftSize == 16_384)
        try near(r.fundamentalHz, f, 1e-10)
        try near(r.fundamentalRMS, 1 / sqrt(2), 1e-12)
        try near(r.thdDB, -120 + 10 * log10(1.000001), 1e-6)
        try near(r.thdnPercent, 1e-4 * sqrt(1.000001), 1e-11)
        try near(r.harmonics[3].dBc, -180, 1e-4)
        try check(r.noiseRMS! < 1e-11 && r.dBFS == nil && r.clippedSamples == nil)

        // Same distortion at drastically different vertical scales.
        for k in [1e-280, 1e-140, 1e140] {
            let scaled = clean.map { $0 * k }
            let result = try AudioReport(scaled[...], unit: "V", intervalS: dt, settings: .init(fullScale: k))
            try near(result.thdDB, r.thdDB!, 1e-6)
            try near(result.dBFS, 0)
            try near(result.dBV, 20 * log10(k / sqrt(2)))
            _ = try JSONEncoder().encode(result)
        }
        let ripple = signal(8192, [(1250.001, 0.5, 0.7)], dc: 1e10)
        let largeDC = try AudioReport(ripple[...], unit: "V", intervalS: dt)
        try near(largeDC.fundamentalHz, 1250.001, 1e-5)
        try near(largeDC.fundamentalRMS, 0.5 / sqrt(2), 1e-6)
    }

    static func selection() throws {
        let f = 1202.3
        let x = signal(16_384, [(f, 0.2, -0.2), (2 * f, 0.7, 1.8)])
        let auto = try AudioReport(x[...], unit: "FS", intervalS: dt)
        try near(auto.fundamentalHz, 2 * f)
        try near(auto.dBFS, 20 * log10(0.7))
        try check(auto.dBV == nil && auto.fullScale == 1 && auto.clippedSamples == 0)
        let manual = try AudioReport(x[...], unit: "V", intervalS: dt, settings: .init(fundamentalHz: 1200))
        try near(manual.fundamentalHz, f)
        try near(manual.thdPercent, 350)
        try near(manual.thdnPercent, 70 / hypot(0.7, 0.2))
        try check(!manual.warnings.isEmpty)
        let missing = try AudioReport(x[...], unit: "V", intervalS: dt, settings: .init(fundamentalHz: 1000))
        try check(missing.fundamentalHz == nil && !missing.warnings.isEmpty)

        let limited = try AudioReport(x[...], unit: "V", intervalS: dt,
                                      settings: .init(highHz: 2000, maxFFT: 5000))
        try near(limited.fundamentalHz, f)
        try check(limited.samplesUsed == 4096 && limited.harmonics.isEmpty && limited.thdDB == nil)
        try check(limited.thdPercent == nil && limited.harmonicRMS == nil && !limited.warnings.isEmpty)
        try near(limited.bandRMS, 0.2 / sqrt(2), 1e-7)

        let atEdge = signal(10_237, [(1000, 1, 0.23), (3000, 0.01, 0.42)])
        let edge = try AudioReport(atEdge[...], unit: "V", intervalS: dt,
                                   settings: .init(lowHz: 1000, highHz: 3000))
        try near(edge.fundamentalHz, 1000)
        try near(edge.thdDB, -40)
        try check(edge.harmonics.count == 2 && !edge.warnings.isEmpty)
        let slow = signal(16_384, [(20, 1, 0.0)])
        let low = try AudioReport(slow[...], unit: "V", intervalS: dt)
        try near(low.fundamentalHz, 20)
        try check(!low.warnings.isEmpty)
        let fast = signal(4096, [(12_000, 1, 0.4)])
        let high = try AudioReport(fast[...], unit: "V", intervalS: dt, settings: .init(highHz: rate / 2))
        try near(high.fundamentalHz, 12_000)
        try check(high.harmonics.isEmpty && high.thdPercent == nil && !high.warnings.isEmpty)
    }

    static func knownNoise() throws {
        let sigma = 0.0002, f = 999.7
        var x = signal(32_768, [(f, 0.5, 0.72), (2 * f, 0.001, -2.1)])
        let random = noise(x.count)
        for i in x.indices { x[i] += sigma * random[i] }
        let r = try AudioReport(x[...], unit: "FS", intervalS: dt, settings: .init(harmonics: 5))
        let expected = sigma * sqrt(2 * (20_000 - 20) / rate)
        try near(r.fundamentalHz, f, 0.0001)
        try near(r.thdPercent, 0.2, 0.003)
        try near(r.noiseRMS, expected, 0.02 * expected)
        try near(r.snrDB, 20 * log10(0.5 / sqrt(2) / expected), 0.2)
        try near(r.sinadDB, 20 * log10(0.5 / hypot(0.001, sqrt(2) * expected)), 0.15)
        for seed in 1...10 {
            let n = noise(8192, seed: UInt64(seed))
            let background = try AudioReport(n[...], unit: "V", intervalS: dt)
            try check(background.fundamentalHz == nil && background.snrDB == nil)
            try check(background.bandRMS > 0.8 && !background.warnings.isEmpty)
        }
    }

    static func limits() throws {
        for c in [0.0, -1, 1e100] {
            let x = Array(repeating: c, count: 1024)
            let r = try AudioReport(x[...], unit: "FS", intervalS: dt)
            try check(r.fundamentalHz == nil && r.bandRMS == 0 && r.rms == abs(c))
            try check(r.crestFactor == (c == 0 ? nil : 1))
            try check(r.clippedSamples == (c == 0 ? 0 : x.count))
            try check(r.thdPercent == nil && r.thdnPercent == nil && !r.warnings.isEmpty)
            _ = try JSONEncoder().encode(r)
        }
        let pure = signal(8192, [(1000.123, 1, 0.1)])
        let clean = try AudioReport(pure[...], unit: "FS", intervalS: dt)
        try near(clean.fundamentalHz, 1000.123)
        try near(clean.thdnPercent, 0)
        try check(clean.thdDB == nil && clean.sinadDB == nil && clean.snrDB == nil)
        _ = try JSONEncoder().encode(clean)
        // A fractional out-of-band tone has nonzero sample mean. Removing
        // that mean after fitting would inject energy close to DC.
        let outside = signal(4096, [(1000.4, 0.5, -0.3), (20021.3, 0.9, 0.7)])
        let notched = try AudioReport(outside[...], unit: "V", intervalS: dt,
                                      settings: .init(lowHz: 0, highHz: 5000))
        try near(notched.fundamentalHz, 1000.4)
        try check(notched.noiseRMS! < 1e-8)
        let short = try AudioReport(pure.prefix(32), unit: "V", intervalS: dt)
        try check(short.fundamentalHz == nil && !short.warnings.isEmpty)
        let low = try AudioReport(signal(4096, [(25, 1, 0)])[...], unit: "V", intervalS: dt)
        try check(low.fundamentalHz == nil && !low.warnings.isEmpty)
        let nyquist = try AudioReport(signal(4096, [(rate / 2, 1, 0.8)])[...], unit: "V", intervalS: dt,
                                      settings: .init(highHz: rate / 2))
        try check(nyquist.fundamentalHz == nil && !nyquist.warnings.isEmpty)
        for settings: AudioSettings in [.init(lowHz: -1), .init(lowHz: .nan), .init(highHz: .infinity),
                .init(highHz: 24_001), .init(highHz: 19), .init(lowHz: 1000, highHz: 1000.001),
                .init(fundamentalHz: 0), .init(fundamentalHz: .nan), .init(fundamentalHz: 21_000),
                .init(harmonics: 1), .init(harmonics: 33), .init(maxFFT: 7), .init(maxFFT: 1_048_577),
                .init(fullScale: 0), .init(fullScale: .infinity)] {
            try reject(AudioReport(pure[...], unit: "V", intervalS: dt, settings: settings))
        }
        for invalid in [0, -1, Double.nan, Double.infinity, Double.leastNonzeroMagnitude] {
            try reject(AudioReport(pure[...], unit: "V", intervalS: invalid))
        }
        try reject(AudioReport([1, 2][...], unit: "V", intervalS: dt))
        for value in [Double.nan, .infinity, .greatestFiniteMagnitude] {
            try reject(AudioReport(([value] + pure)[...], unit: "V", intervalS: dt))
        }
    }

    static func main() throws {
        try definitions()
        try weakDistortion()
        try selection()
        try knownNoise()
        try limits()
        if CommandLine.arguments.contains("--large") {
            let f = 409.123456
            let x = signal(2_000_000, [(f, 1, 0.23), (2 * f, 1e-4, 0.98), (32 * f, 1e-5, -0.56)])
            let start = Date()
            let r = try AudioReport(x[...], unit: "V", intervalS: dt,
                                    settings: .init(harmonics: 32, maxFFT: 1_048_576))
            try check(r.samplesUsed == 1_048_576 && r.harmonics.count == 31)
            try near(r.fundamentalHz, f, 1e-8)
            try near(r.harmonics.last?.dBc, -100, 1e-6)
            try near(r.thdPercent, hypot(0.01, 0.001), 1e-9)
            try check(try JSONEncoder().encode(r).count < 8192)
            print("Audio 1 M samples, 32 orders: \(Date().timeIntervalSince(start)) s")
        }
        print("Audio: coherent and fractional tones, THD, THD+N, noise, band edges, references and limits passed")
    }
}
