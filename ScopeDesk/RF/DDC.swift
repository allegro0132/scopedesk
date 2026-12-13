import Accelerate
import Foundation

struct DDCSettings: Codable, Equatable, Sendable {
    /// Signed LO relative to the input center. Phase is positive on the LO,
    /// so both the frequency and the phase are subtracted by the mixer.
    var centerHz: Double = 0
    /// Full two-sided passband width. A nil width uses 80% of the available band.
    var bandwidthHz: Double?
    var decimation: Int = 1
    var phaseDegrees: Double = 0
}

/// Constant-work preflight for interactive edits and snapshot hints. No
/// samples, FIR coefficients or transform buffers are retained by a plan.
struct DDCPlan: Sendable {
    let settings: DDCSettings
    let inputRateHz, outputRateHz: Double
    let centerHz, bandwidthHz, stopbandHz: Double
    let filterTaps, delaySamples: Int
    /// The first retained FIR center in the parent page. Following centers
    /// are exactly settings.decimation points apart on that page.
    let inputFirst: Int
    /// Original record index of output point zero and original points per output.
    let sourceFirst, sourceStride, sourceDelaySamples: Int
    let sourceIntervalS: Double
    let trimLeft, trimRight: Int
    let outputFirst, outputCount: Int
    let outputStartS, outputIntervalS, totalPhaseDegrees: Double
    fileprivate let outputCorrection: ScopeFrame.Metadata.StartCorrection?
    fileprivate let inputStartS, inputIntervalS: Double
    fileprivate let realProjection: Bool

    init(frame input: ScopeFrame, range: Range<Int>, channel: String, quadrature: String? = nil,
         settings: DDCSettings) throws {
        guard let dt = input.intervalS, let start = input.startS else {
            throw ScopeError(L("Digital downconversion requires a known sample rate and start time."))
        }
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= input.count,
              input.values[channel] != nil, quadrature != channel,
              quadrature.map({ input.values[$0] != nil }) ?? true else {
            throw ScopeError(L("Select a valid downconversion range and distinct input channels."))
        }
        guard ["V", "FS", "code", "word"].contains(input.unit) else {
            throw ScopeError(L("Downconversion supports V, FS, code or word inputs."))
        }
        let d = settings.decimation, lo = settings.centerHz, hz = 1 / dt
        guard (1...65_536).contains(d), lo.isFinite, settings.phaseDegrees.isFinite,
              abs(lo) < hz * 0.5, (dt * Double(d)).isFinite else {
            throw ScopeError(L("Use decimation of 1–65,536, an LO within the input Nyquist band, a finite phase and a valid timebase."))
        }
        let clock = dt * Double(d)
        let rate = 1 / clock
        guard (start * lo).isFinite else { throw ScopeError(L("Downconversion LO timing exceeds the numeric range.")) }
        let prior = input.metadata.details
        guard let parentCenter = Double(prior["centerHz"] ?? "0"), parentCenter.isFinite,
              (parentCenter + lo).isFinite, lo == 0 || parentCenter + lo != parentCenter else {
            throw ScopeError(L("The input center frequency is invalid or out of range."))
        }
        var edge = min(rate * 0.5, hz * 0.5 - abs(lo))
        if quadrature == nil { edge = min(edge, abs(lo)) }
        let mapping = try input.ddcMapping()
        let stride = mapping?.sourceStride ?? 1
        let previousRadius = mapping?.sourceDelaySamples ?? 0
        var phase = settings.phaseDegrees.remainder(dividingBy: 360)
        if input.metadata.format == "ddc" {
            guard channel == "I", quadrature == "Q", let b = prior["bandwidthHz"].flatMap(Double.init),
                  b > 0, b <= hz,
                  let angle = Double(prior["totalPhaseDegrees"] ?? prior["phaseDegrees"] ?? "0"), angle.isFinite else {
                throw ScopeError(L("Cascaded DDC requires I, Q, passband and source stride from the previous stage."))
            }
            edge = min(edge, b * 0.5 - abs(lo))
            phase = (phase + angle.remainder(dividingBy: 360)).remainder(dividingBy: 360)
        } else if mapping != nil {
            guard channel == "M", quadrature == nil else { throw ScopeError(L("Downconvert math projection M as a real input.")) }
        }
        guard edge > 0 else {
            throw ScopeError(L("Real input requires a nonzero IF. For complex input, place the LO within the previous passband."))
        }
        let width = settings.bandwidthHz ?? 1.6 * edge
        guard width.isFinite, width * 0.5 > 0, width * 0.5 < edge else {
            throw ScopeError(L("Use a full passband width between 0 and {0} Hz to allow for image and alias rejection.", 2 * edge))
        }
        let half = try DDCFilter.requiredRadius(rate: hz, pass: width * 0.5, stop: edge, count: range.count)
        // A center is usable only if the entire odd symmetric kernel lies
        // inside the selection. Anchor the decimator to record sample zero.
        let begin = range.lowerBound + half
        let first = begin + (d - (input.first + begin) % d) % d
        let lastAllowed = range.upperBound - 1 - half
        guard first <= lastAllowed else {
            throw ScopeError(L("No complete filter window aligns with the source decimation grid. Expand the selection."))
        }
        let count = 1 + (lastAllowed - first) / d
        let last = first + (count - 1) * d
        guard stride <= Int.max / d, input.first + last + half <= (Int.max - previousRadius) / stride,
              (input.first + first - half) * stride >= previousRadius,
              (dt / Double(stride)) > 0 else {
            throw ScopeError(L("Downconversion source position or decimation stride is out of range."))
        }
        var axis = input.metadata
        let time = ScopeFrame.shiftedStart(first, startS: start, intervalS: dt,
                                           residualS: axis.startCorrection?.residualS ?? 0, into: &axis)
        guard time.isFinite, time + clock > time, (time + Double(count) * clock).isFinite,
              count < 2 || time + Double(count - 1) * clock > time + Double(count - 2) * clock else {
            throw ScopeError(L("The downconverted time axis is invalid or lacks precision."))
        }
        self.settings = settings
        inputStartS = start
        inputIntervalS = dt
        inputRateHz = hz
        outputRateHz = rate
        centerHz = parentCenter + lo
        bandwidthHz = width
        stopbandHz = edge
        filterTaps = 2 * half + 1
        delaySamples = half
        inputFirst = first
        sourceStride = stride * d
        sourceFirst = (input.first + first) * stride
        sourceDelaySamples = previousRadius + half * stride
        sourceIntervalS = dt / Double(stride)
        trimLeft = first - range.lowerBound
        trimRight = range.upperBound - 1 - last
        outputFirst = (input.first + first) / d
        outputCount = count
        outputStartS = time
        outputIntervalS = clock
        outputCorrection = axis.startCorrection
        totalPhaseDegrees = phase
        realProjection = (mapping != nil && input.metadata.format == "math") || prior["phaseReference"] == "realProjection"
    }
}

struct DDCResult: Sendable {
    let frame: ScopeFrame
    let plan: DDCPlan
    var settings: DDCSettings { plan.settings }
    var inputRateHz: Double { plan.inputRateHz }
    var outputRateHz: Double { plan.outputRateHz }
    var centerHz: Double { plan.centerHz }
    var bandwidthHz: Double { plan.bandwidthHz }
    var stopbandHz: Double { plan.stopbandHz }
    var filterTaps: Int { plan.filterTaps }
    var delaySamples: Int { plan.delaySamples }
    var inputFirst: Int { plan.inputFirst }
    var sourceFirst: Int { plan.sourceFirst }
    var sourceStride: Int { plan.sourceStride }
    var trimLeft: Int { plan.trimLeft }
    var trimRight: Int { plan.trimRight }

    init(frame input: ScopeFrame, range: Range<Int>, channel: String, quadrature: String? = nil,
         settings: DDCSettings) throws {
        let p = try DDCPlan(frame: input, range: range, channel: channel, quadrature: quadrature, settings: settings)
        plan = p
        try Task.checkCancellation()
        let d = settings.decimation
        // The plan checked both channel names against this immutable page.
        let mixer = DDCMixer(x: input.values[channel]!, y: quadrature.flatMap { input.values[$0] },
                             tail: input.metadata.startCorrection?.residualS ?? 0, plan: p)
        let filter = try DDCFilter(plan: p)
        let result = try filter.apply(mixer, at: p.inputFirst - p.delaySamples, stride: d, count: p.outputCount)
        var fields = [
            "inputFormat": input.metadata.format, "inputChannel": channel, "inputType": quadrature == nil ? "real" : "iq",
            "inputRateHz": String(p.inputRateHz), "outputRateHz": String(p.outputRateHz), "centerHz": String(p.centerHz),
            "loHz": String(settings.centerHz), "phaseDegrees": String(settings.phaseDegrees),
            "totalPhaseDegrees": String(p.totalPhaseDegrees),
            "bandwidthHz": String(p.bandwidthHz), "stopbandHz": String(p.stopbandHz), "decimation": String(d),
            "filter": "Kaiser", "filterTaps": String(p.filterTaps), "delaySamples": String(p.delaySamples),
            "delayS": String(Double(p.delaySamples) * p.inputIntervalS), "designAttenuationDB": String(DDCFilter.attenuation),
            "trimLeft": String(p.trimLeft), "trimRight": String(p.trimRight),
            "rangeFirst": String(range.lowerBound), "rangeCount": String(range.count),
            "inputFirst": String(p.inputFirst), "inputStride": String(d), "inputSourceFirst": String(input.first + p.inputFirst),
            "sourceFirst": String(p.sourceFirst), "sourceStride": String(p.sourceStride),
            "sourceDelaySamples": String(p.sourceDelaySamples),
            "sourceIntervalS": String(p.sourceIntervalS), "mixerGain": quadrature == nil ? "2" : "1"
        ]
        fields["quadrature"] = quadrature
        if p.realProjection { fields["phaseReference"] = "realProjection" }
        let metadata = ScopeFrame.Metadata(format: "ddc", origin: input.metadata.origin,
                                           record: input.metadata.record, records: input.metadata.records,
                                           totalSamples: 1 + (input.metadata.totalSamples - 1) / d, details: fields,
                                           startCorrection: p.outputCorrection)
        frame = try ScopeFrame(channels: ["I","Q"], values: ["I": result.i, "Q": result.q], unit: input.unit,
                               startS: p.outputStartS, intervalS: p.outputIntervalS, source: input.source,
                               first: p.outputFirst, metadata: metadata)
    }
}

/// An absolute-time LO. Fused residuals preserve fractional cycles even
/// when an initial time multiplied by the tuning frequency is very large.
private struct DDCMixer {
    let x: [Double]
    let y: [Double]?
    let origin, step, residual, cosine, sine: Double

    init(x: [Double], y: [Double]?, tail: Double, plan: DDCPlan) {
        self.x = x
        self.y = y
        let hz = plan.settings.centerHz
        let start = plan.inputStartS, interval = plan.inputIntervalS
        let base = start * hz
        let phase = plan.settings.phaseDegrees.remainder(dividingBy: 360) / 360
        // Add the timestamp tail only after reducing the rounded epoch
        // product to fractional turns. Adding it to start would lose it.
        origin = base.remainder(dividingBy: 1) + (-base).addingProduct(start, hz).remainder(dividingBy: 1)
            + tail * hz + phase
        step = hz * interval
        residual = (-step).addingProduct(hz, interval)
        cosine = cos(-2 * Double.pi * step)
        sine = sin(-2 * Double.pi * step)
    }

    /// Re-anchor every 256 parent samples, on the same grid across selections
    /// and convolution blocks. This bounds magnitude and phase drift.
    func mix(from start: Int, count: Int, into buffer: inout ScopeDSP.FFT) {
        let gain = y == nil ? 2.0 : 1.0
        var c = 0.0, s = 0.0
        for i in (start & ~255)..<(start + count) {
            if i & 255 == 0 {
                let t = Double(i)
                let high = step * t
                let low = (-high).addingProduct(step, t) + residual * t
                let turns = origin + high.remainder(dividingBy: 1) + low
                let angle = -2 * Double.pi * turns.remainder(dividingBy: 1)
                c = cos(angle); s = sin(angle)
            }
            if i >= start {
                let re = x[i], im = y?[i] ?? 0
                buffer.real[i - start] = gain * (re * c - im * s)
                buffer.imag[i - start] = gain * (im * c + re * s)
            }
            let next = c * cosine - s * sine
            s = c * sine + s * cosine
            c = next
        }
    }
}

/// Unity-DC odd linear-phase low-pass. The Kaiser estimate is a design
/// target, not a calibration certificate for the source or the receiver.
private struct DDCFilter {
    static let attenuation = 104.0
    let radius: Int
    private let coefficients: [Double]

    static func requiredRadius(rate: Double, pass: Double, stop: Double, count: Int) throws -> Int {
        let transition = (stop - pass) / rate
        let estimate = ceil((Self.attenuation - 7.95) / (2.285 * 4 * Double.pi * transition))
        guard estimate.isFinite, estimate <= Double((Waveform.maxSamples - 1) / 2) else {
            throw ScopeError(L("The transition band is too narrow for the filter length limit. Reduce bandwidth or decimation."))
        }
        let n = max(16, Int(estimate))
        guard 2 * n + 1 <= count else {
            throw ScopeError(L("DDC needs {0} input samples or more. Expand the range or reduce bandwidth or decimation.", 2 * n + 1))
        }
        return n
    }

    init(plan: DDCPlan) throws {
        let n = plan.delaySamples
        radius = n
        // The ideal sinc cutoff is halfway through the transition band.
        let width = (plan.bandwidthHz * 0.5) / plan.inputRateHz + plan.stopbandHz / plan.inputRateHz
        let beta = 0.1102 * (Self.attenuation - 8.7)
        let normal = Self.bessel(beta * beta / 4)
        var kernel = [Double](repeating: 0, count: 2 * n + 1)
        kernel[n] = width
        var sum = ScopeDSP.Sum()
        sum.add(width)
        for k in 1...n {
            if k.isMultiple(of: 16_384) { try Task.checkCancellation() }
            let t = Double(k) / Double(n)
            let win = Self.bessel(beta * beta * (1 - t * t) / 4) / normal
            let phase = Double.pi * Double(k)
            let h = win * sin(width * phase) / phase
            kernel[n - k] = h; kernel[n + k] = h
            sum.add(2 * h)
        }
        let gain = sum.value
        guard gain.isFinite && gain > 0 else { throw ScopeError(L("Cannot normalize the downconversion filter.")) }
        for i in kernel.indices { kernel[i] /= gain }
        coefficients = kernel
    }

    /// Power series I0(x) = Σ (x² / 4)^k / (k!)², with 0 ≤ x ≤ beta.
    private static func bessel(_ xSquaredOverFour: Double) -> Double {
        var term = 1.0, result = 1.0
        for k in 1...40 {
            term *= xSquaredOverFour / Double(k * k)
            result += term
            if term <= result * Double.ulpOfOne { break }
        }
        return result
    }

    func apply(_ mixer: DDCMixer, at first: Int, stride d: Int, count: Int) throws -> (i: [Double], q: [Double]) {
        let taps = coefficients.count, inputCount = (count - 1) * d + taps
        // Direct FIR only computes retained points. Dense, unusually long
        // filters use overlap-save to bound work as the transition narrows.
        let frequencyDomain = taps * count > max(4_000_000, 192 * inputCount)
        var buffer = ScopeDSP.FFT(atLeast: min(inputCount, max(65_536, 2 * taps)))
        let size = buffer.real.count
        let capacity = (size - taps) / d + 1
        var transfer = [Double]()
        if frequencyDomain {
            // Center tap at zero, negative lags at the end. The DFT is real
            // by even symmetry. vDSP inverse transforms are unnormalized.
            buffer.real[0] = coefficients[radius]
            for k in 1...radius {
                buffer.real[k] = coefficients[radius + k]
                buffer.real[size - k] = coefficients[radius - k]
            }
            try buffer.transform()
            transfer = buffer.real.map { $0 / Double(size) }
        }
        var real = [Double](repeating: 0, count: count)
        var imag = [Double](repeating: 0, count: count)
        var base = 0
        while base < count {
            try Task.checkCancellation()
            let n = min(count - base, capacity), used = (n - 1) * d + taps
            mixer.mix(from: first + base * d, count: used, into: &buffer)
            if frequencyDomain {
                for k in used..<size { buffer.real[k] = 0; buffer.imag[k] = 0 }
                try buffer.transform()
                for k in transfer.indices {
                    buffer.real[k] *= transfer[k]
                    buffer.imag[k] *= transfer[k]
                }
                try buffer.transform(inverse: true)
                // Omit both circularly contaminated margins. Every reported
                // sample has full support in the actual selected source.
                for k in 0..<n {
                    real[base + k] = buffer.real[radius + k * d]
                    imag[base + k] = buffer.imag[radius + k * d]
                }
            } else {
                real.withUnsafeMutableBufferPointer { dst in
                    vDSP_desampD(buffer.real, d, coefficients, dst.baseAddress! + base, vDSP_Length(n), vDSP_Length(taps))
                }
                imag.withUnsafeMutableBufferPointer { dst in
                    vDSP_desampD(buffer.imag, d, coefficients, dst.baseAddress! + base, vDSP_Length(n), vDSP_Length(taps))
                }
            }
            base += n
        }
        return (real, imag)
    }
}
