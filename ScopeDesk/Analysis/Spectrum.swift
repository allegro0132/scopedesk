import Accelerate
import Foundation

enum FFTWindow: String, Codable, CaseIterable, Sendable {
    case rectangular, hann, hamming, blackman

    /// Periodic windows. The window ends at the last actual sample, before
    /// any padding. Coherent gain is calculated from the actual weights.
    func weight(_ index: Int, count: Int) -> Double {
        let phase = 2 * Double.pi * Double(index) / Double(count)
        switch self {
        case .rectangular: return 1
        case .hann: return 0.5 - 0.5 * cos(phase)
        case .hamming: return 0.54 - 0.46 * cos(phase)
        case .blackman: return max(0, 0.42 - 0.5 * cos(phase) + 0.08 * cos(2 * phase))
        }
    }
}

struct SpectrumPeak: Encodable, Sendable {
    let bin: Int
    let frequencyHz, amplitude: Double
}

struct SpectralBand: Encodable, Sendable {
    let firstBin, lastBin: Int
    let lowHz, highHz: Double
    let rms: Double
    let peak: SpectrumPeak?
}

struct TraceSpectrum: Encodable, Sendable {
    let sampleCount, fftSize: Int
    let window: FFTWindow
    let removeDC: Bool
    let binHz: Double
    let noiseBandwidthBins: Double
    let amplitudes: [Double]
    let peaks: [SpectrumPeak]

    /// Integrate the one-sided spectrum by bin center. The published
    /// amplitudes are coherent peak amplitudes, so the squared interior
    /// bins have weight 1/2. Normalize by the actual window energy including
    /// padding. The full band equals sqrt(sum((w*x)^2) / sum(w^2)).
    func band(lowHz: Double, highHz: Double) throws -> SpectralBand {
        let nyquist = Double(fftSize / 2) * binHz
        guard lowHz.isFinite, highHz.isFinite, lowHz >= 0, highHz >= lowHz,
              highHz <= nyquist + 4 * nyquist.ulp else { throw ScopeError(L("Set the frequency band between 0 Hz and Nyquist.")) }
        let lo = lowHz / binHz, hi = highHz / binHz
        let first = max(0, Int(ceil(lo - 4 * lo.ulp)))
        let last = min(fftSize / 2, Int(floor(hi + 4 * hi.ulp)))
        guard first <= last else { throw ScopeError(L("No FFT bins in the selected band.")) }
        var peak = first
        for i in first...last where amplitudes[i] > amplitudes[peak] { peak = i }
        let scale = amplitudes[peak]
        var sum = ScopeDSP.Sum()
        if scale > 0 {
            for i in first...last {
                let value = amplitudes[i] / scale
                sum.add(value * value * (i == 0 || i == fftSize / 2 ? 1 : 0.5))
            }
        }
        let level = scale * sqrt(sum.value / noiseBandwidthBins)
        let strongest = SpectrumPeak(bin: peak, frequencyHz: Double(peak) * binHz, amplitude: scale)
        return SpectralBand(firstBin: first, lastBin: last, lowHz: Double(first) * binHz,
                            highHz: Double(last) * binHz, rms: level, peak: scale > 0 ? strongest : nil)
    }
}

extension ScopeDSP {
    /// 2^20 for display; comparison needs at most 2^21 for a zero-padded
    /// record. Use unscaled, double-precision complex transforms for both.
    struct FFT {
        var real, imag: [Double]

        init(atLeast n: Int) {
            var size = 8
            while size < n { size *= 2 }
            real = [Double](repeating: 0, count: size)
            imag = [Double](repeating: 0, count: size)
        }

        mutating func transform(inverse: Bool = false) throws {
            let exponent = vDSP_Length(real.count.trailingZeroBitCount)
            guard let setup = vDSP_create_fftsetupD(exponent, FFTRadix(kFFTRadix2)) else {
                throw ScopeError(L("Cannot allocate the FFT workspace."))
            }
            defer { vDSP_destroy_fftsetupD(setup) }
            real.withUnsafeMutableBufferPointer { r in
                imag.withUnsafeMutableBufferPointer { i in
                    var z = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: i.baseAddress!)
                    let direction = inverse ? kFFTDirection_Inverse : kFFTDirection_Forward
                    vDSP_fft_zipD(setup, &z, 1, exponent, FFTDirection(direction))
                }
            }
        }
    }

    static func spectrum(_ x: ArraySlice<Double>, intervalS: Double, window: FFTWindow = .hann,
                         removeDC: Bool = true, maxFFT: Int = 65_536, peakCount: Int = 8) throws -> TraceSpectrum {
        guard (8...Waveform.maxSamples).contains(x.count),
              (8...1_048_576).contains(maxFFT), (0...64).contains(peakCount) else {
            throw ScopeError(L("FFT requires at least eight samples, a size limit of 8–1,048,576 and 0–64 peaks."))
        }
        let capacity = 1 << (Int.bitWidth - 1 - maxFFT.leadingZeroBitCount)
        let selected = x.prefix(capacity)
        let bounds = try Bounds(selected, intervalS: intervalS)
        let center = removeDC ? Center(selected, bounds) : nil
        let scale = removeDC ? bounds.span : bounds.peak
        var fft = FFT(atLeast: selected.count)
        let size = fft.real.count
        let binHz = (1 / intervalS) / Double(size)
        var amplitudes = [Double](repeating: 0, count: size / 2 + 1)
        var gain = Sum(), energy = Sum()
        for (i, sample) in selected.enumerated() {
            let weight = window.weight(i, count: selected.count)
            if scale > 0 { fft.real[i] = (center?.residual(sample) ?? sample) / scale * weight }
            gain.add(weight)
            energy.add(weight * weight)
        }
        if scale > 0 {
            try fft.transform()
            for k in amplitudes.indices {
                let factor: Double = (k == 0 || k == size / 2) ? 1 : 2
                amplitudes[k] = hypot(fft.real[k], fft.imag[k]) * (factor / gain.value) * scale
            }
        }
        return TraceSpectrum(sampleCount: selected.count, fftSize: size, window: window, removeDC: removeDC,
                             binHz: binHz, noiseBandwidthBins: Double(size) * energy.value / (gain.value * gain.value),
                             amplitudes: amplitudes,
                             peaks: localPeaks(amplitudes, binHz, peakCount, removeDC))
    }

    private static func localPeaks(_ levels: [Double], _ binHz: Double, _ limit: Int,
                                   _ removeDC: Bool) -> [SpectrumPeak] {
        guard limit > 0 else { return [] }
        let floor = (levels.max() ?? 0) * 1e-12
        let last = levels.count - 1
        // Compare adjacent DFT magnitudes before the one-sided doubling.
        // A Hann-windowed Nyquist tone would otherwise tie the bin next to it.
        func magnitude(_ i: Int) -> Double {
            (i == 0 || i == last) ? levels[i] * 2 : levels[i]
        }
        var result = [SpectrumPeak]()
        for k in (removeDC ? 1 : 0)...last {
            let v = levels[k]
            guard v > floor, result.count < limit || v > result[limit - 1].amplitude,
                  (k == 0 || magnitude(k) > magnitude(k - 1)),
                  (k == last || magnitude(k) >= magnitude(k + 1)) else { continue }
            let at = result.firstIndex(where: { $0.amplitude < v }) ?? result.count
            result.insert(SpectrumPeak(bin: k, frequencyHz: Double(k) * binHz, amplitude: v), at: at)
            if result.count > limit { result.removeLast() }
        }
        return result
    }
}
