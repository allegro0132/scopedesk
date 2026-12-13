import Foundation

@main
private enum AnalysisTests {
    static func check(_ value: @autoclosure () throws -> Bool, line: Int = #line) throws {
        guard try value() else { throw ScopeError("AnalysisTests.swift:\(line) check failed") }
    }

    static func near(_ actual: Double?, _ expected: Double, _ tolerance: Double = 1e-10,
                     line: Int = #line) throws {
        guard let actual, actual.isFinite, abs(actual - expected) <= tolerance else {
            throw ScopeError("AnalysisTests.swift:\(line) expected \(expected), got \(String(describing: actual))")
        }
    }

    static func rejects<T>(_ value: @autoclosure () throws -> T, line: Int = #line) throws {
        do { _ = try value() } catch { return }
        throw ScopeError("AnalysisTests.swift:\(line) invalid arguments accepted")
    }

    static func timing() throws {
        // Ten-sample period, four samples high. Sentinels must not be used.
        let square = (0..<50).map { (2..<6).contains($0 % 10) ? 3.0 : -1.0 }
        let selected = ([1e20, 0, 1] + square + [-1e20])[3..<53]
        let m = try ScopeDSP.measure(selected, intervalS: 0.001)
        try check(m.count == 50 && m.risingEdges == 5 && m.fallingEdges == 5)
        try check(m.minimum == -1 && m.maximum == 3 && m.peakToPeak == 4 && m.midLevel == 1)
        try near(m.mean, 0.6)
        try near(m.rms, sqrt(4.2))
        try near(m.acRMS, sqrt(3.84))
        try near(m.crestFactor, 3 / sqrt(4.2))
        try near(m.area, 0.031)
        try near(m.frequencyHz, 100)
        try near(m.periodS, 0.01)
        try near(m.dutyCycle, 0.4)
        try near(m.positiveWidthS, 0.004)
        try near(m.negativeWidthS, 0.006)
        try near(m.riseTimeS, 0.0008)
        try near(m.fallTimeS, 0.0008)
        try near(m.jitterRmsS, 0)
        _ = try json(m)

        let variable = try ScopeDSP.measure([0,1,1,0,0,1,0,0,0,0,0,1,1,0], intervalS: 1)
        try near(variable.periodS, 5)
        try near(variable.jitterRmsS, 1)
        try near(variable.dutyCycle, 0.3)
        let falling = try ScopeDSP.measure([1,1,0,0,1,1,0], intervalS: 1)
        try near(falling.periodS, 4)
        try near(falling.dutyCycle, 0.5)
        try check(falling.jitterRmsS == nil)
        let ramp = (0...10).map(Double.init)
        let triangle = try ScopeDSP.measure((ramp + ramp.reversed())[...], intervalS: 0.25)
        try near(triangle.riseTimeS, 2)
        try near(triangle.fallTimeS, 2)
        try check(triangle.frequencyHz == nil && triangle.dutyCycle == nil)
        let noisy = try ScopeDSP.measure([0,0.49,0.51,0.495,0.515,0.5,0.48,0.52,1,0.53,0.47,0.51,0.49,0],
                                         intervalS: 1)
        try check(noisy.risingEdges == 1 && noisy.fallingEdges == 1)
        let flat = try ScopeDSP.measure([3,3,3,3], intervalS: 1)
        try check(flat.acRMS == 0 && flat.crestFactor == 1 && flat.periodS == nil && flat.riseTimeS == nil)
        let one = try ScopeDSP.measure([0], intervalS: 1)
        try check(one.area == nil && one.crestFactor == nil && one.rms == 0 && one.frequencyHz == nil)
        let hist = try ScopeDSP.histogram([0,1,2,3,4], bins: 4)
        try check(hist.counts == [1,1,1,2] && hist.minimum == 0 && hist.maximum == 4)
        try check(try ScopeDSP.histogram([5,5,5], bins: 3).counts == [3,0,0])
    }

    static func precision() throws {
        let dc = 1e14
        let x: ArraySlice<Double> = [dc, dc.nextUp, dc, dc.nextUp, dc, dc.nextUp]
        let m = try ScopeDSP.measure(x, intervalS: 0.5)
        try near(m.acRMS, dc.ulp / 2)
        try near(m.periodS, 1)
        try near(try ScopeDSP.math(.removeDC, x, intervalS: 1).first, -dc.ulp / 2)
        try near(try ScopeDSP.measure([1e20,1,-1e20], intervalS: 1).mean, 1.0 / 3)
        try near(try ScopeDSP.math(.integral, [1e20,1,-1e20], intervalS: 1).last, 1)
        let tiny: ArraySlice<Double> = [1e-280,-1e-280,1e-280,-1e-280]
        try near(try ScopeDSP.measure(tiny, intervalS: 1).rms / 1e-280, 1)
        try near(try ScopeDSP.compare(tiny, tiny, intervalS: 1).correlation, 1)
        let huge = try ScopeDSP.measure([1e140,1e140,1e140], intervalS: 1e200)
        try check(huge.area == nil)
        _ = try json(huge)
    }

    static func math() throws {
        let a = [-99.0, 1, 2, 3][1...]
        let b = [2.0, 4, 6, 99][..<3]
        try check(try ScopeDSP.math(.add, a, b, intervalS: 1) == [3,6,9])
        try check(try ScopeDSP.math(.subtract, a, b, intervalS: 1) == [-1,-2,-3])
        try check(try ScopeDSP.math(.multiply, a, b, intervalS: 1) == [2,8,18])
        try check(try ScopeDSP.math(.divide, a, b, intervalS: 1) == [0.5,0.5,0.5])
        try check(try ScopeDSP.math(.absolute, [-2,0,3], intervalS: 1) == [2,0,3])
        try check(try ScopeDSP.math(.invert, a, intervalS: 1) == [-1,-2,-3])
        try check(try ScopeDSP.math(.removeDC, a, intervalS: 1) == [-1,0,1])
        try check(try ScopeDSP.math(.movingAverage, a, intervalS: 1, width: 3) == [1.5,2,2.5])
        try check(try ScopeDSP.math(.movingAverage, a, intervalS: 1, width: 2) == [1.5,2.5,3])
        try check(try ScopeDSP.math(.movingAverage, a, intervalS: 1, width: 1) == [1,2,3])
        let parabola = [99.0, 0, 1, 4, 9, 16][1...]
        try check(try ScopeDSP.math(.derivative, parabola, intervalS: 0.5) == [2,4,8,12,14])
        try check(try ScopeDSP.math(.integral, parabola, intervalS: 0.5) == [0,0.25,1.5,4.75,11])
        try check(TraceMath.allCases.filter(\.needsSecond) == [.add,.subtract,.multiply,.divide])
        try check(TraceMath.multiply.unit("V") == "V²" && TraceMath.derivative.unit("V") == "V/s")
        try check(TraceMath.multiply.unit("V/s") == "(V/s)²" && TraceMath.integral.unit("1") == "s")
        try check(try ScopeDSP.math(.lowPass, [3,3,3], intervalS: 1, cutoffHz: 0.25) == [3,3,3])
        try check(try ScopeDSP.math(.highPass, [3,3,3], intervalS: 1, cutoffHz: 0.25) == [0,0,0])
        let sinusoid = (0..<2048).map { sin(Double($0) * .pi / 4) }
        let low = try ScopeDSP.math(.lowPass, sinusoid[...], intervalS: 1 / 256, cutoffHz: 32)
        let high = try ScopeDSP.math(.highPass, sinusoid[...], intervalS: 1 / 256, cutoffHz: 32)
        for i in sinusoid.indices { try near(low[i] + high[i], sinusoid[i]) }
        // Unit peak sine at cutoff -> RMS 1/sqrt(2) * 1/sqrt(2).
        try near(try ScopeDSP.measure(low[512...], intervalS: 1 / 256).rms, 0.5)
        try near(try ScopeDSP.measure(high[512...], intervalS: 1 / 256).rms, 0.5)
    }

    static func spectra() throws {
        let tone = (0..<1024).map { i -> Double in
            let phase = 2 * Double.pi * Double(i) / 1024
            return 1.25 + 2.5 * sin(64 * phase) + 0.7 * cos(25 * phase)
        }
        let x = ([4,4] + tone)[2...]
        let alternating = (0..<256).map { $0 % 2 == 0 ? 3.0 : -3.0 }
        let constant = [Double](repeating: 4, count: 256)
        for window in FFTWindow.allCases {
            let s = try ScopeDSP.spectrum(x, intervalS: 1 / 8192, window: window)
            try check(s.sampleCount == 1024 && s.fftSize == 1024 && s.amplitudes.count == 513)
            try check(s.peaks.map(\.bin) == [64,25])
            try near(s.peaks[0].amplitude, 2.5)
            try near(s.peaks[1].amplitude, 0.7)
            try near(s.peaks[0].frequencyHz, 512)
            try near(s.peaks[1].frequencyHz, 200)
            try near(s.amplitudes[0], 0)
            let band = try s.band(lowHz: 492, highHz: 535)
            try near(band.rms, 2.5 / sqrt(2))
            try check(band.firstBin == 62 && band.lastBin == 66 && band.peak?.bin == 64)
            try near(try s.band(lowHz: 0, highHz: 4096).rms, sqrt((2.5 * 2.5 + 0.7 * 0.7) / 2))
            try near(try s.band(lowHz: 512, highHz: 512).rms, 2.5 / sqrt(2 * s.noiseBandwidthBins))
            try rejects(s.band(lowHz: -1, highHz: 2))
            try rejects(s.band(lowHz: 1, highHz: 7))
            try rejects(s.band(lowHz: 0, highHz: 4097))
            try rejects(s.band(lowHz: 8, highHz: 4))
            try rejects(s.band(lowHz: .infinity, highHz: .infinity))
            let ny = try ScopeDSP.spectrum(alternating[...], intervalS: 1, window: window)
            try near(ny.amplitudes.last, 3)
            try near(try ny.band(lowHz: 0, highHz: 0.5).rms, 3)
            try check(ny.peaks.first?.bin == 128)
            let dc = try ScopeDSP.spectrum(constant[...], intervalS: 1, window: window, removeDC: false)
            try near(dc.amplitudes[0], 4)
            try near(try dc.band(lowHz: 0, highHz: 0.5).rms, 4)
            try check(dc.peaks.first?.bin == 0)
            let silent = try ScopeDSP.spectrum(constant[...], intervalS: 1, window: window)
            try check(silent.peaks.isEmpty && silent.amplitudes.allSatisfy { $0 == 0 })
            let empty = try silent.band(lowHz: 0, highHz: 0.5)
            try check(empty.peak == nil && empty.rms == 0)
            _ = try json(s)
        }
        // Validate the actual transform against a direct DFT including
        // non-power-of-two input, both endpoints and the zero-padded tail.
        for n in [8,13,15,16,17,63,100,127] {
            let y = x.prefix(n)
            let s = try ScopeDSP.spectrum(y, intervalS: 1, window: .rectangular, removeDC: false, peakCount: 0)
            try near(try s.band(lowHz: 0, highHz: 0.5).rms, sqrt(y.reduce(0) { $0 + $1 * $1 } / Double(n)))
            // The Hann energy is 3n/8 for each periodic window, even when padded.
            let padded = try ScopeDSP.spectrum(y, intervalS: 1, window: .hann, removeDC: false)
            var energy = 0.0
            for (i, value) in y.enumerated() {
                let sample = value * pow(sin(.pi * Double(i) / Double(n)), 2)
                energy += sample * sample
            }
            try near(try padded.band(lowHz: 0, highHz: 0.5).rms, sqrt(energy / (Double(n) * 0.375)))
            try check(s.sampleCount == n && s.fftSize >= n && s.fftSize < 2 * n && s.peaks.isEmpty)
            for k in s.amplitudes.indices {
                var re = 0.0, im = 0.0
                for (i, sample) in y.enumerated() {
                    let phase = 2 * .pi * Double(i * k) / Double(s.fftSize)
                    re += sample * cos(phase)
                    im -= sample * sin(phase)
                }
                let factor = k == 0 || k == s.fftSize / 2 ? 1.0 : 2.0
                try near(s.amplitudes[k], factor * hypot(re, im) / Double(n))
            }
        }
        let capped = try ScopeDSP.spectrum(x, intervalS: 1, maxFFT: 31, peakCount: 1)
        try check(capped.sampleCount == 16 && capped.fftSize == 16 && capped.peaks.count <= 1)
    }

    /// Intentionally straightforward reference for tiny arrays.
    static func reference(_ x: [Double], _ y: [Double], _ lag: Int) -> Double {
        let n = x.count - abs(lag)
        let a = x.dropFirst(max(0, -lag)).prefix(n), b = y.dropFirst(max(0, lag)).prefix(n)
        let mx = a.reduce(0, +) / Double(n), my = b.reduce(0, +) / Double(n)
        var xy = 0.0, xx = 0.0, yy = 0.0
        for (u, v) in zip(a, b) {
            xy += (u - mx) * (v - my)
            xx += (u - mx) * (u - mx)
            yy += (v - my) * (v - my)
        }
        return xy / sqrt(xx * yy)
    }

    static func correlation() throws {
        var state: UInt64 = 321
        func random() -> Double {
            state = state &* 6364136223846793005 &+ 1
            return Double(state >> 32) / 4_294_967_296.0 - 0.5
        }
        let x = (0..<512).map { _ in random() }
        let inverse = x.map { 5 - 2 * $0 }
        try near(try ScopeDSP.compare(x[...], inverse[...], intervalS: 1).correlation, -1)
        let flat = try ScopeDSP.compare([3,3,3], [0,1,2], intervalS: 1)
        try check(flat.correlation == nil && flat.lagSamples == nil && flat.bestCorrelation == nil)
        try near(flat.rmsDifference, sqrt(14.0 / 3))
        for lag in [3,23] {
            let y = [Double](repeating: 0, count: lag) + x.dropLast(lag).map { $0 * 7 + 0.25 }
            for sign in [-1,1] {
                let a = ([-99] + (sign == 1 ? x : y))[1...]
                let b = (sign == 1 ? y : x)[...]
                let c = try ScopeDSP.compare(a, b, intervalS: 0.25, maxLag: lag + 1)
                try near(c.bestCorrelation, 1)
                try check(c.lagSamples == sign * lag)
                try near(c.lagS, Double(sign * lag) / 4)
                _ = try json(c)
            }
        }
        let impulse = [1.0] + [Double](repeating: 0, count: 63)
        let reverse = Array(impulse.reversed())
        let c = try ScopeDSP.compare(impulse[...], reverse[...], intervalS: 1, maxLag: 32_768)
        try check(c.lagSamples == 0)
        try near(c.correlation, -1.0 / 63)
        for n in [5,11,16,33,64,97,256] {
            let a = (0..<n).map { _ in random() }, b = (0..<n).map { _ in random() }
            for radius in [0,1,4,8,50] {
                let r = min(radius, n / 2)
                let result = try ScopeDSP.compare(a[...], b[...], intervalS: 1, maxLag: radius)
                var best = -Double.infinity, lag = 0
                for i in -r...r {
                    let score = reference(a, b, i)
                    if score > best { best = score; lag = i }
                }
                try near(result.correlation, reference(a, b, 0))
                try check(result.lagSamples == lag)
                try near(result.bestCorrelation, best)
            }
        }
    }

    static func invalid() throws {
        try rejects(ScopeDSP.measure([], intervalS: 1))
        for t in [0, -1, Double.nan, .infinity, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            try rejects(ScopeDSP.measure([0,1], intervalS: t))
        }
        for v in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            try rejects(ScopeDSP.measure([v], intervalS: 1))
            try rejects(ScopeDSP.math(.add, [0], [v], intervalS: 1))
        }
        try rejects(ScopeDSP.histogram([0], bins: 1))
        try rejects(ScopeDSP.histogram([0], bins: 1025))
        try rejects(ScopeDSP.compare([1], [1,2], intervalS: 1))
        try rejects(ScopeDSP.compare([1], [1], intervalS: 1, maxLag: -1))
        try rejects(ScopeDSP.compare([1], [1], intervalS: 1, maxLag: 32_769))
        try rejects(ScopeDSP.math(.add, [1], intervalS: 1))
        try rejects(ScopeDSP.math(.subtract, [1], [0,1], intervalS: 1))
        try rejects(ScopeDSP.math(.divide, [1], [0], intervalS: 1))
        try rejects(ScopeDSP.math(.divide, [1], [Double.leastNonzeroMagnitude], intervalS: 1))
        try rejects(ScopeDSP.math(.movingAverage, [1], intervalS: 1, width: 0))
        try rejects(ScopeDSP.math(.movingAverage, [1], intervalS: 1, width: 2))
        try rejects(ScopeDSP.math(.lowPass, [1], intervalS: 1))
        try rejects(ScopeDSP.math(.highPass, [1], intervalS: 1, cutoffHz: 0.5))
        try rejects(ScopeDSP.math(.highPass, [1], intervalS: 1, cutoffHz: .nan))
        try rejects(ScopeDSP.math(.derivative, [1], intervalS: 1))
        try rejects(ScopeDSP.math(.integral, [1e140,1e140], intervalS: 1e200))
        try rejects(ScopeDSP.spectrum([0,1], intervalS: 1))
        let x: ArraySlice<Double> = [1,2,3,4,5,6,7,8]
        try rejects(ScopeDSP.spectrum(x, intervalS: 1, maxFFT: 7))
        try rejects(ScopeDSP.spectrum(x, intervalS: 1, maxFFT: 1_048_577))
        try rejects(ScopeDSP.spectrum(x, intervalS: 1, peakCount: -1))
        try rejects(ScopeDSP.spectrum(x, intervalS: 1, peakCount: 65))
    }

    static func large() throws {
        let n = Waveform.maxSamples
        var x = [Double](repeating: 0, count: n)
        x[n / 3] = 1
        var y = [Double](repeating: 0, count: n)
        y[n / 3 + 32_768] = 1
        let m = try ScopeDSP.measure(x[...], intervalS: 1e-9)
        try near(m.rms, 1 / sqrt(Double(n)))
        let s = try ScopeDSP.spectrum(x[...], intervalS: 1e-9, maxFFT: 1_048_576)
        try check(s.amplitudes.count == 524_289)
        let c = try ScopeDSP.compare(x[...], y[...], intervalS: 1e-9, maxLag: 32_768)
        try check(c.lagSamples == 32_768)
        try near(c.bestCorrelation, 1)
        x.append(1)
        try rejects(ScopeDSP.measure(x[...], intervalS: 1))
    }

    static func main() {
        do {
            try timing()
            try precision()
            try math()
            try spectra()
            try correlation()
            try invalid()
            if CommandLine.arguments.contains("--large") { try large() }
            print("AnalysisTests passed")
        } catch {
            fputs(error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
