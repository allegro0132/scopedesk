import Accelerate
import Foundation

struct AudioSettings: Equatable, Codable, Sendable {
    var fundamentalHz: Double?
    var lowHz: Double?
    var highHz: Double?
    var harmonics = 10
    var fullScale: Double?
    var maxFFT = 65_536

    func validate(unit: String, intervalS: Double) throws {
        let rate = 1 / intervalS, nyquist = rate / 2
        let low = self.lowHz ?? 20
        let high = self.highHz ?? min(20_000, nyquist)
        let reference = self.fullScale ?? (unit == "FS" ? 1 : nil)
        guard rate > 0, rate.isFinite, low >= 0, high > low, high.isFinite,
              high <= nyquist + 4 * nyquist.ulp else {
            throw ScopeError(L("Set the audio band between 0 Hz and Nyquist, with the upper limit above the lower limit."))
        }
        guard (2...32).contains(self.harmonics), (8...1_048_576).contains(self.maxFFT),
              reference.map({ $0 > 0 && $0.isFinite }) ?? true else {
            throw ScopeError(L("Use harmonic orders 2–32, an FFT limit of 8–1,048,576 and a positive full-scale peak."))
        }
        if let nominal = self.fundamentalHz {
            guard nominal > 0, (low...high).contains(nominal) else {
                throw ScopeError(L("Choose a positive fundamental frequency within the analysis band."))
            }
        }
    }
}

struct AudioHarmonic: Encodable, Sendable {
    let order: Int
    let frequencyHz, rms: Double
    let dBc: Double?
}

struct AudioReport: Encodable, Sendable {
    let settings: AudioSettings
    let unit: String
    let spectrum: TraceSpectrum
    let samplesUsed: Int
    let resolutionHz, lowHz, highHz: Double
    let fullScale: Double?
    let clippedSamples: Int?
    let dc, rms, peak: Double
    let crestFactor: Double?

    private(set) var warnings = [String]()
    private(set) var harmonics = [AudioHarmonic]()
    private(set) var bandRMS: Double
    private(set) var fundamentalHz, fundamentalRMS, harmonicRMS, residualRMS, noiseRMS: Double?
    private(set) var thdPercent, thdDB, thdnPercent, thdnDB, snrDB, sinadDB, dBFS, dBV: Double?

    // Keep the trace available locally without sending an unbounded array to agents.
    private enum CodingKeys: CodingKey {
        case settings, unit, samplesUsed, resolutionHz, lowHz, highHz, fullScale, clippedSamples
        case dc, rms, peak, crestFactor, warnings, harmonics, bandRMS
        case fundamentalHz, fundamentalRMS, harmonicRMS, residualRMS, noiseRMS
        case thdPercent, thdDB, thdnPercent, thdnDB, snrDB, sinadDB, dBFS, dBV
    }

    init(_ x: ArraySlice<Double>, unit: String, intervalS: Double, settings: AudioSettings = .init()) throws {
        try settings.validate(unit: unit, intervalS: intervalS)
        let rate = 1 / intervalS, nyquist = rate / 2
        let low = settings.lowHz ?? 20
        let high = settings.highHz ?? min(20_000, nyquist)
        let reference = settings.fullScale ?? (unit == "FS" ? 1 : nil)

        self.settings = settings
        self.unit = unit
        lowHz = low
        highHz = min(high, nyquist)
        fullScale = reference
        spectrum = try ScopeDSP.spectrum(x, intervalS: intervalS, window: .blackman, maxFFT: settings.maxFFT)
        samplesUsed = spectrum.sampleCount
        resolutionHz = rate / Double(samplesUsed)
        let selected = x.prefix(samplesUsed)
        let bounds = try ScopeDSP.Bounds(selected)
        let center = ScopeDSP.Center(selected, bounds)
        let scale = bounds.span
        dc = center.mean
        peak = bounds.peak
        var squares = ScopeDSP.Sum(), clipped = 0
        for value in selected {
            if let reference, abs(value) >= reference { clipped += 1 }
            if scale > 0 {
                let v = center.residual(value) / scale
                squares.add(v * v)
            }
        }
        clippedSamples = reference == nil ? nil : clipped
        rms = hypot(dc, scale * sqrt(squares.value / Double(samplesUsed)))
        crestFactor = rms > 0 ? peak / rms : nil
        let firstHz = max(lowHz, spectrum.binHz)
        guard firstHz <= highHz else { throw ScopeError(L("The audio band has no AC bins. Capture a longer record.")) }
        let band = try spectrum.band(lowHz: firstHz, highHz: highHz)
        bandRMS = band.rms

        if selected.count < x.count {
            warnings.append(L("The FFT limit restricts analysis to the first {0} samples.", samplesUsed))
        }
        if clipped > 0 { warnings.append(L("Samples at or above full scale ({0}) may indicate clipping.", clipped)) }
        if highHz - lowHz < 6 * resolutionHz {
            warnings.append(L("The band spans fewer than six resolution bins. Band edges may affect the noise estimate."))
        }
        guard scale > 0, bandRMS > 0 else {
            warnings.append(L("No measurable AC signal in the selected band."))
            return
        }
        guard samplesUsed >= 64 else {
            warnings.append(L("Select at least 64 samples to fit a single tone."))
            return
        }
        guard let bin = candidate(in: band) else {
            warnings.append(L("No distinct spectral peak. Check the fundamental, analysis band and capture duration."))
            return
        }
        let start = Double(bin) * spectrum.binHz / resolutionHz
        let half = Double(samplesUsed) / 2
        guard start >= 5.5, half - start >= 1.5 else {
            warnings.append(L("Too few cycles or a fundamental too close to Nyquist. Capture more data or increase the sample rate."))
            return
        }

        var fit = AudioFit(selected.map { center.residual($0) / scale })
        guard let tone = fit.refine(start), tone.cycles >= 6 - 1e-9, half - tone.cycles >= 2 - 1e-9,
              tone.rms * scale > 0.3 * spectrum.amplitudes[bin] else {
            warnings.append(L("Unreliable tone fit. Select at least six cycles of a steady tone."))
            return
        }
        let f = tone.cycles * resolutionHz
        let tolerance = max(resolutionHz * 1e-9, 16 * f.ulp)
        guard f >= lowHz - tolerance, f <= highHz + tolerance,
              settings.fundamentalHz.map({ abs($0 - f) <= max(2 * resolutionHz, $0 * 0.01) + tolerance }) ?? true else {
            warnings.append(L("The refined peak falls outside the analysis band or the search range for the fundamental."))
            return
        }
        if tone.cycles < 12 { warnings.append(L("Fewer than 12 cycles. Nearby tones may affect low-distortion measurements.")) }
        if min(f - lowHz, highHz - f) < 3 * resolutionHz {
            warnings.append(L("The fundamental is near a band edge. The fit includes the full tone and only in-band residual noise."))
        }
        let signal = tone.rms
        fundamentalHz = f
        fundamentalRMS = signal * scale
        if let reference { dBFS = Self.db(signal * scale * sqrt(2), reference) }
        if unit == "V" { dBV = Self.db(signal * scale, 1) }
        fit.subtract(tone)

        // Account for rounding of phase at long record lengths. Do not turn
        // numerical roundoff on a pure synthetic tone into an infinite SNR.
        let floor = signal * max(1e-12, 16 * tone.cycles.ulp)
        var distortion = 0.0
        for order in 2...settings.harmonics {
            let hz = Double(order) * f, cycles = Double(order) * tone.cycles
            guard hz <= highHz + Double(order) * tolerance else {
                warnings.append(L("Harmonics from order {0} onward lie outside the band and are excluded.", order))
                break
            }
            guard half - cycles >= 1 else {
                warnings.append(L("Harmonic {0} is too close to Nyquist to measure separately.", order))
                break
            }
            let harmonic = fit.project(cycles)
            let level = harmonic.rms > floor ? harmonic.rms : 0
            harmonics.append(AudioHarmonic(order: order, frequencyHz: hz, rms: level * scale,
                                          dBc: Self.db(level, signal)))
            distortion = hypot(distortion, level)
            fit.subtract(harmonic)
        }

        // Integrate only the unexplained residual with the standard ENBW
        // correction. Fitted lines retain their full power at the band edges.
        let remaining = try fit.noise(intervalS: intervalS, maxFFT: spectrum.fftSize,
                                      lowHz: firstHz, highHz: highHz)
        let noise = remaining > floor ? remaining : 0
        let residual = hypot(distortion, noise)
        let total = hypot(signal, residual)
        noiseRMS = noise * scale
        residualRMS = residual * scale
        bandRMS = total * scale
        if !harmonics.isEmpty {
            harmonicRMS = distortion * scale
            thdPercent = 100 * distortion / signal
            thdDB = Self.db(distortion, signal)
        }
        thdnPercent = 100 * residual / total
        thdnDB = Self.db(residual, total)
        snrDB = Self.db(signal, noise)
        sinadDB = Self.db(signal, residual)
        if noise == 0 || (distortion == 0 && !harmonics.isEmpty) {
            warnings.append(L("Residuals below numerical precision are treated as zero. Their dB readings are omitted."))
        }
        if residual >= signal * 0.5 {
            warnings.append(L("High residual level. Check that the tone is stable and the fundamental is correct."))
        }
    }

    private static func db(_ value: Double, _ reference: Double) -> Double? {
        guard value > 0, value.isFinite, reference > 0, reference.isFinite else { return nil }
        return 20 * (log10(value) - log10(reference))
    }

    private func candidate(in band: SpectralBand) -> Int? {
        let bins = spectrum.amplitudes
        let last = bins.count - 1
        let step = spectrum.binHz
        let nominal = settings.fundamentalHz
        // Include the nearest bin just outside a band edge. The fitted
        // frequency itself must remain inside the band.
        var peak: Int?
        for k in max(1, band.firstBin - 1)...min(last, band.lastBin + 1) {
            let hz = Double(k) * step
            if hz < lowHz - step / 2 || hz > highHz + step / 2 { continue }
            if let nominal, abs(hz - nominal) > max(2 * resolutionHz, 0.01 * nominal) + step / 2 { continue }
            if peak.map({ bins[k] > bins[$0] }) ?? true { peak = k }
        }
        guard let k = peak, k < last, bins[k] > bins[k - 1], bins[k] >= bins[k + 1] else { return nil }
        // Robust local background estimate. A few nearby strong harmonics
        // should not hide a weaker, manually selected fundamental.
        let guardBins = Int(ceil(4 * resolutionHz / step))
        var background = [Double]()
        for j in max(1, k - 96)...min(last - 1, k + 96) where abs(k - j) > guardBins {
            background.append(bins[j])
        }
        background.sort()
        guard !background.isEmpty, bins[k] > 6 * background[background.count / 2] else { return nil }
        return k
    }
}

private struct AudioFit {
    struct Tone {
        let cycles, offset, a, b: Double
        var rms: Double { hypot(a, b) / sqrt(2) }
    }

    private var y, sine, cosine, phase: [Double]
    private let weight: [Double]
    private let dt, mid: Double

    init(_ samples: [Double]) {
        y = samples
        let n = samples.count
        dt = 2 * Double.pi / Double(n)
        mid = Double(n - 1) / 2
        sine = [Double](repeating: 0, count: n)
        cosine = sine
        phase = sine
        // A fourth-power Hann taper, centered between samples for even n.
        // Its weights sum to one. Sine is odd and cosine is even here.
        let gain = 128 / (35 * Double(n))
        weight = (0..<n).map { i in
            let u = sin(Double.pi * (Double(i) + 0.5) / Double(n))
            let u4 = u * u * u * u
            return gain * u4 * u4
        }
    }

    /// Weighted least squares of offset + a cos(phase) + b sin(phase).
    /// Eliminate the offset explicitly, including for non-integer cycles.
    mutating func project(_ cycles: Double) -> Tone {
        let step = dt * cycles
        var n = Int32(y.count)
        // Multiplication preserves odd symmetry. Incrementing a ramp instead
        // accumulates phase error that can dominate very weak residuals.
        for i in phase.indices { phase[i] = (Double(i) - mid) * step }
        vvsincos(&sine, &cosine, phase, &n)
        var c = 0.0, cc = 0.0, mean = 0.0, cy = 0.0, sy = 0.0
        for i in y.indices {
            let wc = weight[i] * cosine[i]
            let wy = weight[i] * y[i]
            c += wc
            cc += wc * cosine[i]
            mean += wy
            cy += wy * cosine[i]
            sy += wy * sine[i]
        }
        let a = (cy - c * mean) / (cc - c * c)
        return Tone(cycles: cycles, offset: mean - c * a, a: a, b: sy / (1 - cc))
    }

    /// Gauss-Newton frequency update in cycles per record. Refit the three
    /// linear parameters after each step. The derivative is orthogonalized
    /// against offset, cosine and sine before computing its squared norm.
    mutating func refine(_ seed: Double) -> Tone? {
        var f = seed
        for _ in 0..<10 {
            let fit = project(f)
            var c = 0.0, cc = 0.0, d = 0.0, dc = 0.0, ds = 0.0, dd = 0.0, dr = 0.0
            for i in y.indices {
                let co = cosine[i], si = sine[i], w = weight[i]
                let slope = (Double(i) - mid) * dt * (fit.b * co - fit.a * si)
                let residual = y[i] - fit.offset - fit.a * co - fit.b * si
                c += w * co
                cc += w * co * co
                d += w * slope
                dc += w * slope * co
                ds += w * slope * si
                dd += w * slope * slope
                dr += w * slope * residual
            }
            let covariance = dc - d * c
            let energy = dd - d * d - covariance * covariance / (cc - c * c) - ds * ds / (1 - cc)
            guard energy > 0 else { return nil }
            let step = dr / energy
            guard step.isFinite, abs(f + step - seed) <= 1 else { return nil }
            if abs(step) <= max(2e-13, 2 * f.ulp) { return fit }
            f += step
        }
        return nil
    }

    mutating func subtract(_ fit: Tone) {
        for i in y.indices { y[i] -= fit.offset + fit.a * cosine[i] + fit.b * sine[i] }
    }

    func noise(intervalS: Double, maxFFT: Int, lowHz: Double, highHz: Double) throws -> Double {
        // Each fit removed a constant. Subtracting the record mean again
        // would spread a fractional out-of-band tone's nonzero mean into
        // the first few Blackman bins, contaminating the noise estimate.
        let spectrum = try ScopeDSP.spectrum(y[...], intervalS: intervalS, window: .blackman,
                                             removeDC: false, maxFFT: maxFFT, peakCount: 0)
        return try spectrum.band(lowHz: lowHz, highHz: highHz).rms
    }
}
