import Foundation

struct IQSettings: Codable, Equatable, Sendable {
    var removeDC = false
    var conjugate = false
    /// Ignore phase if the magnitude is at or below this level relative to peak.
    var phaseFloorDB = -60.0

    func validate() throws {
        guard (-300.0...0).contains(phaseFloorDB) else {
            throw ScopeError(L("Set the phase threshold from −300 to 0 dB relative to the peak."))
        }
    }
}

struct IQSample: Encodable, Sendable {
    let sample: Int
    let i, q, magnitude: Double
    let phaseDeg, cyclesPerSample, frequencyHz: Double?
}

struct IQExceedance: Encodable, Sendable {
    let aboveMeanDB: Int
    let count: Int
    let percent: Double
}

/// The envelope is |I+jQ| in peak units. A complex RF power equivalent
/// therefore uses meanSquaredEnvelope / 2. DC and imbalance always describe
/// the two input channels, even when the displayed trace is corrected.
struct IQReport: Encodable, Sendable {
    let settings: IQSettings
    let unit: String
    let firstSample, samplesUsed: Int
    let sampleRateHz: Double?
    let iDC, qDC, iACRMS, qACRMS: Double
    let correlation, qOverIDB, quadratureErrorDeg, imageRejectionDB: Double?
    let envelopeRMS, envelopePeak: Double
    let peakSample: Int
    let paprDB: Double?
    let phaseFloor: Double
    let validPhaseCount, validFrequencyCount: Int
    let meanCyclesPerSample, meanFrequencyHz, minimumFrequencyHz, maximumFrequencyHz, frequencyStdHz: Double?
    let ccdf: [IQExceedance]
    let warnings: [String]
    private let x, y: ArraySlice<Double>
    private let cx, cy: ScopeDSP.Center

    private enum CodingKeys: CodingKey {
        case settings, unit, firstSample, samplesUsed, sampleRateHz, iDC, qDC, iACRMS, qACRMS
        case correlation, qOverIDB, quadratureErrorDeg, imageRejectionDB
        case envelopeRMS, envelopePeak, peakSample, paprDB, phaseFloor, validPhaseCount, validFrequencyCount
        case meanCyclesPerSample, meanFrequencyHz, minimumFrequencyHz, maximumFrequencyHz, frequencyStdHz
        case ccdf, warnings
    }

    init(_ i: ArraySlice<Double>, _ q: ArraySlice<Double>, unit: String, intervalS: Double?,
         settings: IQSettings = .init()) throws {
        try settings.validate()
        guard i.indices == q.indices else { throw ScopeError(L("I and Q must share the same time axis and sample range.")) }
        let ix = try ScopeDSP.Bounds(i, intervalS: intervalS ?? 1)
        let qx = try ScopeDSP.Bounds(q, intervalS: intervalS ?? 1)
        let ic = ScopeDSP.Center(i, ix), qc = ScopeDSP.Center(q, qx)
        self.settings = settings
        self.unit = unit
        x = i; y = q; cx = ic; cy = qc
        iDC = ic.mean; qDC = qc.mean
        firstSample = i.startIndex
        samplesUsed = i.count
        let n = Double(i.count)
        let rate = intervalS.map { 1 / $0 }
        sampleRateHz = rate

        var xx = ScopeDSP.Sum(), yy = ScopeDSP.Sum(), xy = ScopeDSP.Sum()
        var peak = -1.0, at = i.startIndex
        for k in i.indices {
            let a = ic.residual(i[k]), b = qc.residual(q[k])
            let u = ix.span == 0 ? 0 : a / ix.span
            let v = qx.span == 0 ? 0 : b / qx.span
            xx.add(u * u); yy.add(v * v); xy.add(u * v)
            let amp = settings.removeDC ? hypot(a, b) : hypot(i[k], q[k])
            if amp > peak { peak = amp; at = k }
        }
        let ir = sqrt(xx.value / n) * ix.span
        let qr = sqrt(yy.value / n) * qx.span
        iACRMS = ir; qACRMS = qr
        if ir > 0, qr > 0 {
            let rho = min(1, max(-1, xy.value / sqrt(xx.value * yy.value)))
            correlation = rho
            qOverIDB = 20 * (log10(qr) - log10(ir))
            quadratureErrorDeg = asin(rho) * 180 / .pi
            let r = min(ir, qr) / max(ir, qr)
            let c = sqrt(max(0, 1 - rho * rho))
            // Use 1-c = sin²/(1+c) to avoid catastrophic cancellation near balance.
            let image = (1 - r) * (1 - r) + 2 * r * rho * rho / (1 + c)
            let wanted = 1 + r * r + 2 * r * c
            imageRejectionDB = image > 1e-24 ? 10 * (log10(wanted) - log10(image)) : nil
        } else {
            correlation = nil; qOverIDB = nil; quadratureErrorDeg = nil; imageRejectionDB = nil
        }
        let rms = settings.removeDC ? hypot(ir, qr) : hypot(hypot(ir, qr), hypot(ic.mean, qc.mean))
        envelopeRMS = rms; envelopePeak = peak; peakSample = at
        paprDB = rms > 0 && peak > 0 ? max(0, 20 * (log10(peak) - log10(rms))) : nil
        let floor = peak * pow(10, settings.phaseFloorDB / 20)
        phaseFloor = floor

        // An exactly constant envelope can straddle the rounded RMS by
        // a few ulps. Do not classify roundoff as a 0 dB exceedance.
        let thresholds = (0...12).map { index -> Double in
            let t = rms * pow(10, Double(index) / 20)
            return t + 8 * t.ulp
        }
        var counts = [Int](repeating: 0, count: thresholds.count)
        var last: Double?, phases = 0, valid = 0, mean = 0.0, variance = 0.0
        var lo = 1.0, hi = -1.0
        for k in i.indices {
            let u = settings.removeDC ? ic.residual(i[k]) : i[k]
            let v = settings.removeDC ? qc.residual(q[k]) : q[k]
            let magnitude = hypot(u, v)
            if rms > 0 {
                for j in thresholds.indices {
                    if magnitude <= thresholds[j] { break }
                    counts[j] += 1
                }
            }
            guard magnitude > floor else { last = nil; continue }
            phases += 1
            let phase = atan2(settings.conjugate ? -v : v, u)
            if let last {
                let delta = Self.step(phase, last)
                valid += 1
                let old = mean
                mean += (delta - mean) / Double(valid)
                variance += (delta - old) * (delta - mean)
                lo = min(lo, delta); hi = max(hi, delta)
            }
            last = phase
        }
        ccdf = rms > 0 ? counts.enumerated().map { .init(aboveMeanDB: $0, count: $1, percent: 100 * Double($1) / n) } : []
        validPhaseCount = phases; validFrequencyCount = valid
        meanCyclesPerSample = valid == 0 ? nil : mean
        meanFrequencyHz = valid == 0 ? nil : rate.map { mean * $0 }
        minimumFrequencyHz = valid == 0 ? nil : rate.map { lo * $0 }
        maximumFrequencyHz = valid == 0 ? nil : rate.map { hi * $0 }
        frequencyStdHz = valid == 0 ? nil : rate.map { sqrt(max(0, variance / Double(valid))) * $0 }
        var notes = [String]()
        if intervalS == nil { notes.append(L("Unknown timebase. Instantaneous frequency is in cycles per sample.")) }
        if phases < i.count {
            notes.append(L("Phase is blank at or below the threshold. Instantaneous frequency skips these gaps."))
        }
        if valid > 0, max(abs(lo), abs(hi)) > 0.48 {
            notes.append(L("Phase increments approach half a cycle. Instantaneous frequency may be aliased."))
        }
        if correlation == nil { notes.append(L("At least one channel has no AC component. Quadrature error is unavailable.")) }
        else if i.count < 64 || abs(correlation ?? 0) > 0.9 {
            notes.append(L("Short selection or high correlation. The estimated imbalance may reflect the signal itself."))
        }
        warnings = notes
    }

    /// Crossings of ±π are normal, discontinuities at zero envelope are not.
    private static func step(_ next: Double, _ previous: Double) -> Double {
        let diff = (next - previous) / (2 * .pi)
        return diff >= 0.5 ? diff - 1 : diff < -0.5 ? diff + 1 : diff
    }

    func components(_ sample: Int) -> (i: Double, q: Double) {
        let a = settings.removeDC ? cx.residual(x[sample]) : x[sample]
        let b = settings.removeDC ? cy.residual(y[sample]) : y[sample]
        return (a, settings.conjugate ? -b : b)
    }

    /// Indices are local to the immutable parent page, including the start
    /// offset of the selection. Frequency uses the preceding selected point.
    func point(_ sample: Int) -> IQSample {
        let z = components(sample)
        let amp = hypot(z.i, z.q)
        let phase = amp > phaseFloor ? atan2(z.q, z.i) : nil
        var step: Double?
        if let phase, sample > firstSample {
            let prev = components(sample - 1)
            if hypot(prev.i, prev.q) > phaseFloor { step = Self.step(phase, atan2(prev.q, prev.i)) }
        }
        return IQSample(sample: sample, i: z.i, q: z.q, magnitude: amp,
                        phaseDeg: phase.map { $0 * 180 / .pi }, cyclesPerSample: step,
                        frequencyHz: step.flatMap { f in sampleRateHz.map { $0 * f } })
    }
}
