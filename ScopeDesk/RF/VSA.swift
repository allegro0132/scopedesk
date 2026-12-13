import Foundation

enum VSAModulation: String, Codable, CaseIterable, Sendable {
    case bpsk, qpsk, psk8, qam16, qam64, qam256

    fileprivate var symmetry: Int { self == .bpsk ? 2 : (self == .psk8 ? 8 : 4) }
    fileprivate var side: Int {
        switch self {
        case .qam16: return 4
        case .qam64: return 8
        case .qam256: return 16
        default: return 0
        }
    }
    fileprivate var scale: Double { side == 0 ? 1 : sqrt(1.5 / Double(side * side - 1)) }
    fileprivate var origin: Double { self == .qpsk ? .pi / 4 : 0 }

    var constellation: [VSAPoint] {
        if side == 0 {
            let s = sqrt(0.5)
            let circle: [(Double, Double)] = [(1, 0), (s, s), (0, 1), (-s, s), (-1, 0), (-s, -s), (0, -1), (s, -s)]
            let start = self == .qpsk ? 1 : 0
            return stride(from: start, to: 8, by: 8 / symmetry).map { VSAPoint(i: circle[$0].0, q: circle[$0].1) }
        }
        return (0..<(side * side)).map { index in
            let x = 2 * (index % side) - side + 1
            let y = 2 * (index / side) - side + 1
            return VSAPoint(i: Double(x) * scale, q: Double(y) * scale)
        }
    }
}

struct VSASettings: Codable, Equatable, Sendable {
    var modulation: VSAModulation = .qpsk
    var symbolRateHz: Double = 100_000
    var timingOffsetSamples: Double?
    var frequencyOffsetHz: Double?
    var phaseOffsetDeg: Double?
    var gain: Double?
    var rrcRollOff: Double?
    var rrcSpan = 10
    var maxSymbols = 65_536

    func validate(intervalS: Double) throws {
        let rate = 1 / intervalS, sps = rate / symbolRateHz
        guard rate.isFinite, rate > 0, symbolRateHz.isFinite, symbolRateHz > 0,
              sps >= 2 - 1e-12, sps <= 4096 + 1e-10 else {
            throw ScopeError(L("Use valid sample and symbol rates with 2–4,096 samples per symbol."))
        }
        guard timingOffsetSamples.map({ (0..<min(4096, max(2, sps))).contains($0) }) ?? true,
              frequencyOffsetHz.map({ abs($0) < rate / 2 }) ?? true,
              phaseOffsetDeg?.isFinite ?? true, gain.map({ $0 > 0 && $0.isFinite }) ?? true else {
            throw ScopeError(L("Use timing within one symbol, |offset| below Nyquist, finite phase and positive gain."))
        }
        guard rrcRollOff.map({ (0...1).contains($0) }) ?? true,
              (4...32).contains(rrcSpan), rrcSpan.isMultiple(of: 2), (16...262_144).contains(maxSymbols) else {
            throw ScopeError(L("Use RRC roll-off of 0–1, an even span of 4–32 symbols and a symbol limit of 16–262,144."))
        }
    }
}

struct VSAPoint: Encodable, Sendable {
    let i, q: Double
}

struct VSASymbol: Encodable, Sendable {
    let index, decision: Int
    let sample, i, q, idealI, idealQ, evmPercent, magnitudeErrorPercent: Double
    let phaseErrorDeg: Double?
}

struct VSAReport: Encodable, Sendable {
    let settings: VSASettings
    let sampleRateHz, samplesPerSymbol: Double
    let firstSample, samplesUsed, matchedFilterTaps: Int
    private(set) var warnings = [String]()
    private(set) var symbols = [VSASymbol]()
    private(set) var reliable = false
    private(set) var symbolCount = 0, uniqueDecisions = 0
    private(set) var timingOffsetSamples, frequencyOffsetHz, phaseOffsetDeg, gain, referenceRMS: Double?
    private(set) var evmRMSPercent, evmPeakPercent, merDB: Double?
    private(set) var magnitudeErrorRMSPercent, magnitudeErrorPeakPercent, phaseErrorRMSDeg, phaseErrorPeakDeg: Double?

    // Keep the complete symbol trace local. Agent requests page it separately.
    private enum CodingKeys: CodingKey {
        case settings, sampleRateHz, samplesPerSymbol, firstSample, samplesUsed, matchedFilterTaps
        case warnings, reliable, symbolCount, uniqueDecisions, timingOffsetSamples
        case frequencyOffsetHz, phaseOffsetDeg, gain, referenceRMS, evmRMSPercent, evmPeakPercent, merDB
        case magnitudeErrorRMSPercent, magnitudeErrorPeakPercent, phaseErrorRMSDeg, phaseErrorPeakDeg
    }

    init(_ i: ArraySlice<Double>, _ q: ArraySlice<Double>, intervalS: Double, settings: VSASettings) throws {
        try settings.validate(intervalS: intervalS)
        guard i.indices == q.indices, (1...Waveform.maxSamples).contains(i.count) else {
            throw ScopeError(L("Select the same nonempty range for I and Q, up to 2,000,000 samples."))
        }
        self.settings = settings
        sampleRateHz = 1 / intervalS
        let sps = min(4096, max(2, sampleRateHz / settings.symbolRateHz))
        samplesPerSymbol = sps
        firstSample = i.startIndex
        let radius = settings.rrcRollOff == nil ? 0 : Int((Double(settings.rrcSpan) * sps / 2).rounded())
        matchedFilterTaps = radius == 0 ? 0 : 2 * radius + 1
        let margin = radius == 0 ? 0 : radius + VSAWave.interpolationRadius
        samplesUsed = min(i.count, Int(ceil(Double(settings.maxSymbols + 1) * sps)) + 2 * margin)
        let x = i.prefix(samplesUsed), y = q.prefix(samplesUsed)
        let scale = try max(ScopeDSP.Bounds(x, intervalS: intervalS).peak,
                            ScopeDSP.Bounds(y, intervalS: intervalS).peak)
        guard scale > 0, Double(samplesUsed - 2 * margin) >= 16 * sps else {
            warnings.append(scale == 0
                ? L("No I/Q signal.")
                : L("Fewer than 16 usable symbols. Expand the selection or shorten the matched filter."))
            return
        }
        let manualGain = settings.gain.map { $0 / scale }
        if let manualGain, !(1e-100...1e100).contains(manualGain) {
            throw ScopeError(L("The specified gain differs too much from the input amplitude for stable normalization."))
        }
        try Task.checkCancellation()
        var wave = VSAWave(x, y, scale: scale)
        let m = settings.modulation.symmetry
        // Remove frequency offset before the filter. At least two samples
        // per symbol preserve the carrier observation even at a closed eye.
        let coarse: Double
        if let hz = settings.frequencyOffsetHz {
            coarse = hz / sampleRateHz
        } else {
            let hop = max(1, Int(sps / 2))
            let probe = stride(from: 0, to: min(samplesUsed, 16_384 * hop), by: hop).map { wave.data[$0] }
            coarse = try VSACarrier.estimate(probe, order: m, band: Double(hop) / (2 * sps)) / Double(hop)
        }
        wave.mix(coarse)
        let lag = wave.adjacent()
        if let beta = settings.rrcRollOff {
            wave = try wave.matched(sps: sps, radius: radius, beta: beta)
        }
        try Task.checkCancellation()
        // Fixed timing still needs an independent clock check. Sampling
        // every second symbol of a clean signal can also give zero EVM.
        let eye = wave.eye(sps: sps)
        var offset = settings.timingOffsetSamples ?? wave.timing(sps: sps, eye: eye)
        var grid = VSAGrid(wave, offset: offset, sps: sps, limit: settings.maxSymbols)
        guard grid.count >= 16 else {
            warnings.append(L("Too few complete symbols at this timing offset. Expand the selection."))
            return
        }
        let observations = grid.values(wave)
        let fine = settings.frequencyOffsetHz == nil
            ? try VSACarrier.estimate(observations, order: m, band: 0.5) / sps : 0
        var fit = VSACarrier(settings, normalizedGain: manualGain, frequency: fine)
        guard fit.initialize(observations, grid: grid) else {
            warnings.append(L("No signal energy at the symbol sampling points. Check timing and input channels."))
            return
        }
        fit.refine(observations, grid: grid, iterations: 8)
        let originalStart = grid.start
        if settings.timingOffsetSamples == nil && (radius > 0 || eye.strength < 0.72) {
            offset = grid.improveTiming(wave, fit: fit, offset: offset)
            grid = VSAGrid(wave, offset: offset, sps: sps, limit: settings.maxSymbols)
        }
        try Task.checkCancellation()
        guard grid.count >= 16 else {
            warnings.append(L("Fewer than 16 complete symbols after timing refinement. Expand the selection."))
            return
        }
        let final = grid.start == originalStart ? observations : grid.values(wave)
        fit.refine(final, grid: grid, iterations: 5)
        let physicalGain = fit.gain * scale
        guard physicalGain.isFinite, physicalGain > 0, fit.gain > 1e-110 else {
            warnings.append(L("Recovered gain is too small to calculate errors."))
            return
        }
        if samplesUsed < i.count || grid.capped {
            warnings.append(L("Symbol limit reached. Only the start of the selection was analyzed."))
        }
        timingOffsetSamples = offset
        frequencyOffsetHz = settings.frequencyOffsetHz ?? ((coarse + fit.frequency) * sampleRateHz)
        phaseOffsetDeg = fit.phase * 360 / tau
        gain = settings.gain ?? physicalGain
        summarize(final, grid: grid, fit: fit)
        // Quantized edges at fractional SPS can give a spurious weak
        // clock moment at a subharmonic of the actual symbol rate.
        if radius == 0 && eye.strength < 0.40 &&
            ((settings.timingOffsetSamples == nil && eye.strength < 0.10) || !wave.fitsNyquistBand(sps: sps)) {
            caution(L("Weak edge alignment with the symbol clock. Check symbol rate, timing offset and pulse shaping."))
        }
        // A residual of Rs/M rotates every decision to another ideal point.
        // Check the raw sample phase even if the requested LO is fixed.
        let span = 0.5 / Double(m)
        let lagOffset = atan2(lag.q, lag.i) * sps / tau - fit.frequency * sps
        let inconsistent = abs(lagOffset) > max(1.1 * span, 2.0 / sqrt(Double(symbolCount)))
        if settings.frequencyOffsetHz == nil {
            if abs((coarse + fit.frequency) * sps) >= 0.97 * span || inconsistent {
                caution(L("Offset near the search limit or inconsistent with phase changes. Try a manual offset."))
            }
        } else if inconsistent {
            caution(L("Manual frequency offset disagrees with sample phase changes. Check its magnitude and sign."))
        }
    }

    private mutating func caution(_ text: String) {
        reliable = false
        warnings.append(text)
    }

    private mutating func summarize(_ values: [VSAPoint], grid: VSAGrid, fit: VSACarrier) {
        let n = Double(values.count)
        var measured = [VSAPoint](), decisions = [Int]()
        measured.reserveCapacity(values.count)
        decisions.reserveCapacity(values.count)
        var ref = 0.0
        for k in values.indices {
            let z = fit.correct(values[k], at: grid.time(k))
            let index = fit.map.index(z)
            measured.append(z)
            decisions.append(index)
            ref += fit.map.points[index].power
        }
        let reference = sqrt(ref / n)
        referenceRMS = reference
        symbolCount = values.count
        uniqueDecisions = Set(decisions).count
        symbols.reserveCapacity(values.count)
        var ee = 0.0, mm = 0.0, pp = 0.0, phases = 0
        var eMax = 0.0, mMax = 0.0, pMax = 0.0
        var lag = VSAPoint.zero, energy = 0.0
        // The product lets one small histogram retain each prime residue.
        // Testing prime divisors also catches periods 4, 6, 8, 9 and 10.
        let periods = [2, 3, 5, 7]
        var transitions = [Int](repeating: 0, count: periods.reduce(1, *))
        for k in values.indices {
            let z = measured[k], d = fit.map.points[decisions[k]]
            let evm = 100 * (z - d).length / reference
            let mag = 100 * (z.length - d.length) / reference
            let phase = z.power > 0 ? atan2(d.cross(z), d.dot(z)) * 360 / tau : nil
            symbols.append(VSASymbol(index: k, decision: decisions[k], sample: Double(firstSample) + grid.time(k),
                                     i: z.i, q: z.q, idealI: d.i, idealQ: d.q, evmPercent: evm,
                                     magnitudeErrorPercent: mag, phaseErrorDeg: phase))
            ee += evm * evm
            mm += mag * mag
            eMax = max(eMax, evm)
            mMax = max(mMax, abs(mag))
            if let phase {
                pp += phase * phase
                pMax = max(pMax, abs(phase))
                phases += 1
            }
            energy += z.power
            if k > 0 {
                lag = lag + measured[k - 1].conjugate * z
                if decisions[k - 1] != decisions[k] { transitions[k % transitions.count] += 1 }
            }
        }
        let rms = sqrt(ee / n)
        evmRMSPercent = rms
        evmPeakPercent = eMax
        if rms > 0 { merDB = 40 - 20 * log10(rms) }
        magnitudeErrorRMSPercent = sqrt(mm / n)
        magnitudeErrorPeakPercent = mMax
        if phases > 0 {
            phaseErrorRMSDeg = sqrt(pp / Double(phases))
            phaseErrorPeakDeg = pMax
        }

        // Diagnostic checks for blind decisions. No known symbol sequence
        // is available, so a residual alone cannot establish synchronization.
        reliable = true
        if symbolCount < 64 { caution(L("Fewer than 64 usable symbols. Blind estimates have low confidence.")) }
        let coverage = fit.map.side == 0 ? (3 * fit.map.points.count + 3) / 4 : fit.map.points.count / 2
        if uniqueDecisions < min(coverage, symbolCount / 2) ||
            !(0.7...1.3).contains(reference) {
            caution(L("Limited constellation coverage or unexpected reference power. Check modulation and gain."))
        }
        if lag.length >= 0.88 * energy {
            caution(L("Adjacent symbols are highly correlated. A tone or repeating sequence may prevent reliable synchronization."))
        }
        // A long constant run alone is insufficient evidence. Require
        // many transitions aligned to the same phase of a slower clock.
        let changes = transitions.reduce(0, +)
        for period in periods where changes >= 16 {
            var buckets = [Int](repeating: 0, count: period)
            for k in transitions.indices { buckets[k % period] += transitions[k] }
            if (buckets.max() ?? 0) * 10 > 9 * changes {
                caution(L("Decisions change at fixed intervals. The selected symbol rate may be a multiple of the actual rate."))
                break
            }
        }
        let limit: Double
        switch settings.modulation {
        case .bpsk: limit = 25
        case .qpsk: limit = 20
        case .psk8: limit = 15
        case .qam16: limit = 12
        case .qam64: limit = 7
        case .qam256: limit = 4
        }
        if rms > limit || eMax > 100 || phases < symbolCount {
            caution(L("Possible loss of lock from large errors or missing phase. Check baud rate, timing, filter and offset."))
        }
    }
}

private let tau = 2 * Double.pi

private extension VSAPoint {
    static let zero = VSAPoint(i: 0, q: 0)
    static func unit(_ angle: Double) -> Self { Self(i: cos(angle), q: sin(angle)) }
    var power: Double { i * i + q * q }
    var length: Double { hypot(i, q) }
    var conjugate: Self { Self(i: i, q: -q) }
    func dot(_ z: Self) -> Double { i * z.i + q * z.q }
    func cross(_ z: Self) -> Double { i * z.q - q * z.i }

    static func + (a: Self, b: Self) -> Self { Self(i: a.i + b.i, q: a.q + b.q) }
    static func - (a: Self, b: Self) -> Self { Self(i: a.i - b.i, q: a.q - b.q) }
    static func * (a: Self, b: Double) -> Self { Self(i: a.i * b, q: a.q * b) }
    static func * (a: Self, b: Self) -> Self { Self(i: a.i * b.i - a.q * b.q, q: a.i * b.q + a.q * b.i) }

    func raised(_ order: Int) -> Self {
        let square = self * self
        if order == 2 { return square }
        let fourth = square * square
        return order == 4 ? fourth : fourth * fourth
    }
}

private struct VSAMap {
    let points: [VSAPoint]
    let side: Int
    let scale, origin: Double

    init(_ format: VSAModulation) {
        points = format.constellation
        side = format.side
        scale = format.scale
        origin = format.origin
    }

    func index(_ z: VSAPoint) -> Int {
        if side == 0 {
            let turn = (atan2(z.q, z.i) - origin) * Double(points.count) / tau
            return Int(turn.rounded()) & (points.count - 1)
        }
        func row(_ v: Double) -> Int {
            Int(min(Double(side - 1), max(0, v / (2 * scale) + Double(side) * 0.5)))
        }
        return row(z.q) * side + row(z.i)
    }
}

private struct VSAWave {
    static let interpolationRadius = 12
    var data: [VSAPoint]
    var first = 0
    var last: Int { first + data.count - 1 }

    init(_ i: ArraySlice<Double>, _ q: ArraySlice<Double>, scale: Double) {
        data = i.indices.map { VSAPoint(i: i[$0] / scale, q: q[$0] / scale) }
    }

    private init(data: [VSAPoint], first: Int) {
        self.data = data
        self.first = first
    }

    mutating func mix(_ frequency: Double) {
        guard frequency != 0 else { return }
        let step = VSAPoint.unit(-tau * frequency)
        var lo = VSAPoint.unit(0)
        for k in data.indices {
            if k % 1024 == 0 { lo = VSAPoint.unit(-tau * frequency * Double(k)) }
            data[k] = data[k] * lo
            lo = lo * step
        }
    }

    func adjacent() -> VSAPoint {
        var lag = VSAPoint.zero
        for k in 1..<data.count { lag = lag + data[k - 1].conjugate * data[k] }
        return lag
    }

    /// Real, unit-energy root raised cosine. Evaluate both removable
    /// singularities explicitly, including the zero-rolloff sinc case.
    private static func rrc(_ t: Double, _ beta: Double) -> Double {
        if t == 0 { return 1 + beta * (4 / .pi - 1) }
        let x = 4 * beta * t
        if abs(abs(x) - 1) < 1e-8 {
            let a = Double.pi / (4 * beta)
            return beta / sqrt(2) * ((1 + 2 / .pi) * sin(a) + (1 - 2 / .pi) * cos(a))
        }
        let arg = Double.pi * t
        return (sin(arg * (1 - beta)) + x * cos(arg * (1 + beta))) / (arg * (1 - x * x))
    }

    /// Overlap-save on the complex pair. Discard all samples that would
    /// require padding, and keep the original sample number of each center.
    func matched(sps: Double, radius: Int, beta: Double) throws -> VSAWave {
        let taps = 2 * radius + 1
        var kernel = ScopeDSP.FFT(atLeast: max(4096, taps * 2))
        let size = kernel.real.count
        var norm = 0.0
        for k in 0..<taps {
            let h = Self.rrc(Double(k - radius) / sps, beta)
            kernel.real[k] = h
            norm += h * h
        }
        try kernel.transform()
        let factor = 1 / (sqrt(norm) * Double(size))
        for k in 0..<size {
            kernel.real[k] *= factor
            kernel.imag[k] *= factor
        }
        let valid = data.count - 2 * radius
        var result = [VSAPoint]()
        result.reserveCapacity(valid)
        var block = ScopeDSP.FFT(atLeast: size)
        while result.count < valid {
            try Task.checkCancellation()
            let start = result.count
            let take = min(valid - start, size - 2 * radius)
            let used = take + 2 * radius
            for k in 0..<size {
                let z = k < used ? data[start + k] : .zero
                block.real[k] = z.i
                block.imag[k] = z.q
            }
            try block.transform()
            for k in 0..<size {
                let re = block.real[k], im = block.imag[k]
                block.real[k] = re * kernel.real[k] - im * kernel.imag[k]
                block.imag[k] = im * kernel.real[k] + re * kernel.imag[k]
            }
            try block.transform(inverse: true)
            for k in (2 * radius)..<used {
                result.append(VSAPoint(i: block.real[k], q: block.imag[k]))
            }
        }
        return VSAWave(data: result, first: first + radius)
    }

    func sample(_ t: Double) -> VSAPoint {
        let x = min(max(0, t - Double(first)), Double(data.count - 1))
        let k = Int(x), f = x - Double(k)
        if f < 1e-12 || k + 1 >= data.count { return data[k] }
        // Linear interpolation respects piecewise-constant raw captures.
        // Matched samples are band limited. Use a Lanczos fractional delay.
        let a = Self.interpolationRadius
        if first == 0 || k < a - 1 || k + a >= data.count {
            return data[k] * (1 - f) + data[k + 1] * f
        }
        let w = Double.pi / Double(a)
        let sinus = sin(f * .pi)
        var z = VSAPoint.zero, sum = 0.0
        for j in (1 - a)...a {
            let d = f - Double(j)
            let v = (j.isMultiple(of: 2) ? sinus : -sinus) * sin(w * d) / (d * d)
            sum += v
            z = z + data[k + j] * v
        }
        return z * (1 / sum)
    }

    func eye(sps: Double) -> (center: Double, strength: Double) {
        // The first cyclic moment of edge energy locates the middle of
        // the flat eye even if every phase on its plateau has identical EVM.
        let increment = VSAPoint.unit(tau / sps)
        var phase = VSAPoint.unit(tau * (Double(first) + 0.5) / sps)
        var moment = VSAPoint.zero, total = 0.0
        for k in 1..<data.count {
            let power = (data[k] - data[k - 1]).power
            moment = moment + phase * power
            total += power
            phase = phase * increment
        }
        let center = (0.5 + atan2(moment.q, moment.i) / tau) * sps
        return (center, total > 0 ? moment.length / total : 0)
    }

    /// A manually timed, already pulse-shaped input with near-zero rolloff
    /// may lack a cyclic edge moment. For |f| <= Rs/2, differencing at lag d
    /// multiplies every spectral amplitude by at most 2 sin(pi d / (2 SPS)).
    /// Compare second and first differences to avoid bias from input DC.
    func fitsNyquistBand(sps: Double) -> Bool {
        let d = max(1, Int((sps / 4).rounded()))
        let bound = 2 * sin(.pi * Double(d) / (2 * sps))
        var one = 0.0, two = 0.0
        for k in (2 * d)..<data.count {
            let now = data[k] - data[k - d]
            let previous = data[k - d] - data[k - 2 * d]
            one += now.power
            two += (now - previous).power
        }
        return one > 0 && two <= one * bound * bound
    }

    func timing(sps: Double, eye: (center: Double, strength: Double)) -> Double {
        let center = eye.center
        if first == 0 && eye.strength >= 0.72 { return wrap(center, period: sps) }

        // At a Nyquist sampling instant a random PSK or square QAM sequence
        // has lower normalized fourth moment than a mixture of neighbors.
        func cost(_ offset: Double) -> Double {
            let grid = VSAGrid(self, offset: wrap(offset, period: sps), sps: sps, limit: 4096)
            var a = 0.0, b = 0.0
            for k in 1..<(grid.count - 1) {
                let p = sample(grid.time(k)).power
                a += p
                b += p * p
            }
            return a > 0 ? Double(grid.count - 2) * b / (a * a) : .infinity
        }
        var best = center, step = sps / 16, score = cost(center)
        for k in 1..<16 {
            let t = center + Double(k) * step
            let candidate = cost(t)
            if candidate < score { best = t; score = candidate }
        }
        for _ in 0..<5 {
            step /= 2
            let previous = best
            for t in [previous - step, previous + step] {
                let candidate = cost(t)
                if candidate < score { best = t; score = candidate }
            }
        }
        return wrap(best, period: sps)
    }
}

private func wrap(_ x: Double, period: Double) -> Double {
    let v = x.truncatingRemainder(dividingBy: period)
    let result = v < 0 ? v + period : v
    return result >= period - 1e-12 ? 0 : result
}

private struct VSAGrid {
    let start, end, sps: Double
    let count: Int
    let capped: Bool

    init(_ wave: VSAWave, offset: Double, sps: Double, limit: Int) {
        self.sps = sps
        // Use the same interpolation support for every matched symbol.
        // Partial kernels near the edges would bias peak EVM.
        let margin = wave.first == 0 ? 0 : VSAWave.interpolationRadius
        let begin = Double(wave.first + margin)
        end = Double(wave.last - margin)
        let periods = max(0, ceil((begin - offset) / sps - 1e-12))
        start = max(begin, offset + periods * sps)
        let available = max(0, 1 + Int(floor((end - start) / sps + 1e-12)))
        capped = available > limit
        count = min(limit, available)
    }

    func time(_ k: Int) -> Double { min(end, start + Double(k) * sps) }
    func values(_ wave: VSAWave) -> [VSAPoint] { (0..<count).map { wave.sample(time($0)) } }

    /// Keep tentative decisions fixed while moving the fractional sampling
    /// phase. Exclude both endpoints so the grid can wrap without padding.
    func improveTiming(_ wave: VSAWave, fit: VSACarrier, offset: Double) -> Double {
        let skip = max(1, count / 4096)
        let points = stride(from: 1, to: count - 1, by: skip).map { k -> (Double, VSAPoint) in
            let t = time(k)
            let z = fit.correct(wave.sample(t), at: t)
            return (t, fit.map.points[fit.map.index(z)])
        }
        func cost(_ delta: Double) -> Double {
            var sum = 0.0
            for (t, target) in points {
                let z = fit.correct(wave.sample(t + delta), at: t + delta)
                sum += (z - target).power
            }
            return sum
        }
        var shift = 0.0, step = 0.04 * sps
        for _ in 0..<4 {
            let a = cost(shift - step), b = cost(shift), c = cost(shift + step)
            let curvature = a + c - 2 * b
            if curvature > 0 {
                shift += step * max(-1, min(1, (a - c) / (2 * curvature)))
            } else if min(a, c) < b {
                shift += a < c ? -step : step
            }
            step *= 0.3
        }
        return wrap(offset + shift, period: sps)
    }
}

private struct VSACarrier {
    let settings: VSASettings
    let map: VSAMap
    var gain, phase, frequency: Double

    init(_ settings: VSASettings, normalizedGain: Double?, frequency: Double) {
        self.settings = settings
        map = VSAMap(settings.modulation)
        gain = normalizedGain ?? 1
        phase = (settings.phaseOffsetDeg ?? 0).remainder(dividingBy: 360) * tau / 360
        self.frequency = frequency
    }

    /// Complex M-th power removes the rotational constellation symmetries.
    /// The signed search band is in cycles per sample of the powered signal.
    /// A zero-padded periodogram seeds a local continuous-frequency maximum.
    static func estimate(_ values: [VSAPoint], order: Int, band: Double) throws -> Double {
        let powers = values.map { $0.raised(order) }
        var fft = ScopeDSP.FFT(atLeast: 2 * values.count)
        let size = fft.real.count
        for k in powers.indices {
            fft.real[k] = powers[k].i
            fft.imag[k] = powers[k].q
        }
        try fft.transform()
        let width = min(size / 2, Int(ceil(band * Double(size))))
        var best = 0, peak = 0.0
        for k in -width...width {
            let index = k < 0 ? k + size : k
            let level = fft.real[index] * fft.real[index] + fft.imag[index] * fft.imag[index]
            if level > peak { peak = level; best = k }
        }
        guard peak > 0 else { return 0 }
        let n = Double(values.count), mid = (n - 1) * 0.5
        var f = Double(best) / Double(size)
        for _ in 0..<5 {
            let increment = VSAPoint.unit(-tau * f)
            var lo = VSAPoint.unit(0)
            var a = VSAPoint.zero, b = VSAPoint.zero, c = VSAPoint.zero
            for k in powers.indices {
                let t = (Double(k) - mid) * (tau / n)
                let z = powers[k] * lo
                a = a + z
                b = b + z * t
                c = c + z * (t * t)
                lo = lo * increment
            }
            let denominator = a.dot(c) - b.power
            guard denominator > 0 else { break }
            let delta = a.cross(b) / denominator
            guard abs(delta) < 0.5 else { break }
            f += delta / n
            if abs(delta) < 1e-10 { break }
        }
        if band == 0.5 { f = f.remainder(dividingBy: 1) }
        return max(-band, min(band, f)) / Double(order)
    }

    private mutating func canonicalPhase() {
        let period = tau / Double(settings.modulation.symmetry)
        phase = wrap(phase + period / 2, period: period) - period / 2
    }

    func correct(_ z: VSAPoint, at t: Double) -> VSAPoint {
        z * VSAPoint.unit(-phase - tau * frequency * t) * (1 / gain)
    }

    mutating func initialize(_ values: [VSAPoint], grid: VSAGrid) -> Bool {
        var power = 0.0, moment = VSAPoint.zero
        let order = settings.modulation.symmetry
        for k in values.indices {
            let z = values[k] * VSAPoint.unit(-tau * frequency * grid.time(k))
            power += z.power
            moment = moment + z.raised(order)
        }
        let rms = sqrt(power / Double(values.count))
        guard rms > 1e-90 else { return false }
        if settings.gain == nil { gain = rms }
        if settings.phaseOffsetDeg == nil {
            // Diagonal QPSK and square QAM have a negative fourth moment.
            if order == 4 { moment = moment * -1 }
            phase = atan2(moment.q, moment.i) / Double(order)
            canonicalPhase()
        }
        if map.side > 0 && (settings.phaseOffsetDeg == nil || settings.gain == nil) {
            seedQAM(values, grid: grid)
        }
        return true
    }

    /// A finite QAM record can have considerable angular scatter in its
    /// fourth moment. Compare a bounded grid of hypotheses on a small subset
    /// before iterating local decisions, particularly for the 256 point case.
    private mutating func seedQAM(_ values: [VSAPoint], grid: VSAGrid) {
        let step = max(1, (values.count + 1023) / 1024)
        let points = stride(from: 0, to: values.count, by: step).map {
            values[$0] * VSAPoint.unit(-tau * frequency * grid.time($0))
        }
        let gains: [Double] = settings.gain == nil ? [1, 0.96, 1.04, 0.92, 1.08] : [1]
        let angles = settings.phaseOffsetDeg == nil ? 4 * map.side : 1
        let initialGain = gain, initialPhase = phase
        var best = Double.infinity
        for k in 0..<angles {
            let phi = initialPhase + (.pi / 2) * Double(k) / Double(angles)
            for factor in gains {
                let w = VSAPoint.unit(-phi) * (1 / (initialGain * factor))
                var error = 0.0
                for value in points {
                    let z = value * w
                    error += (z - map.points[map.index(z)]).power
                }
                let cost = error / Double(points.count) + 0.05 * (factor - 1) * (factor - 1)
                if cost < best { best = cost; gain = initialGain * factor; phase = phi }
            }
        }
        if settings.phaseOffsetDeg == nil { canonicalPhase() }
    }

    /// Decision-directed complex least squares. Fit phase intercept and slope
    /// independently so that every manual correction stays exactly fixed.
    mutating func refine(_ values: [VSAPoint], grid: VSAGrid, iterations: Int) {
        guard settings.gain == nil || settings.phaseOffsetDeg == nil || settings.frequencyOffsetHz == nil else { return }
        let duration = max(1, grid.time(values.count - 1))
        for iteration in 0..<iterations {
            let skip = iteration + 1 == iterations ? 1 : max(1, values.count / 16_384)
            var ref = 0.0, weight = 0.0, x = 0.0, xx = 0.0, y = 0.0, xy = 0.0
            for k in stride(from: 0, to: values.count, by: skip) {
                let t = grid.time(k)
                let z = correct(values[k], at: t)
                let d = map.points[map.index(z)]
                let u = t / duration, w = d.dot(z), err = d.cross(z)
                ref += d.power
                weight += w
                x += u * w
                xx += u * u * w
                y += err
                xy += u * err
            }
            guard weight > 0 else { break }
            var slope = 0.0
            if settings.frequencyOffsetHz == nil {
                let centered = settings.phaseOffsetDeg == nil
                let denominator = centered ? xx - x * x / weight : xx
                let numerator = centered ? xy - x * y / weight : xy
                if denominator > 0 {
                    slope = max(-.pi, min(.pi, numerator / denominator))
                    frequency += slope / (tau * duration)
                }
            }
            if settings.phaseOffsetDeg == nil {
                phase += max(-.pi, min(.pi, (y - x * slope) / weight))
                canonicalPhase()
            }
            if settings.gain == nil { gain *= max(0.7, min(1.3, weight / ref)) }
        }
    }
}
