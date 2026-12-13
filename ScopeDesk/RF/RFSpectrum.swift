import Accelerate
import Foundation

struct RFSettings: Equatable, Codable, Sendable {
    var fftSize = 4096
    var window: FFTWindow = .hann
    var rbwHz: Double?
    var overlap = 0.5
    var removeDC = false
    var impedanceOhms: Double?
    var peakCount = 8
    var lowHz: Double?
    var highHz: Double?
    var occupiedPercent = 99.0
    var channelCenterHz: Double?
    var channelWidthHz: Double?
    var channelSpacingHz: Double?
    var waterfallRows = 128
    var waterfallColumns = 512
    var fullScale: Double?

    func validate(_ unit: String) throws {
        guard (16...262_144).contains(fftSize), fftSize.nonzeroBitCount == 1 else {
            throw ScopeError(L("Choose a power-of-two FFT size from 16 to 262,144."))
        }
        guard (0...0.875).contains(overlap), (0...64).contains(peakCount),
              occupiedPercent > 0, occupiedPercent < 100 else {
            throw ScopeError(L("Set overlap to 0–0.875, peak count to 0–64 and occupied bandwidth percentage strictly between 0 and 100."))
        }
        guard (0...512).contains(waterfallRows), (1...2048).contains(waterfallColumns) else {
            throw ScopeError(L("Use 0–512 waterfall rows and 1–2,048 columns."))
        }
        if let rbwHz, !rbwHz.isFinite || rbwHz <= 0 { throw ScopeError(L("Target RBW must be positive and finite.")) }
        if let fullScale, !fullScale.isFinite || fullScale <= 0 {
            throw ScopeError(L("The full-scale peak must be positive and finite."))
        }
        if let impedanceOhms, unit != "V" || !impedanceOhms.isFinite || impedanceOhms <= 0 {
            throw ScopeError(L("Load impedance requires input in volts and a positive, finite resistance."))
        }
        if let center = channelCenterHz, let width = channelWidthHz {
            let spacing = channelSpacingHz ?? width
            guard center.isFinite, width.isFinite, width > 0, spacing.isFinite, spacing >= width else {
                throw ScopeError(L("Use a positive, finite channel width and spacing at least as large as the width."))
            }
        } else if channelCenterHz != nil || channelWidthHz != nil || channelSpacingHz != nil {
            throw ScopeError(L("Specify both the main channel center frequency and bandwidth."))
        }
    }
}

struct RFPeak: Encodable, Sendable {
    let bin: Int
    let frequencyHz, power, psd, rms: Double
    let dBm: Double?
    // Coherent gain correction only applies to isolated bin-centred tones.
    let tonePower, toneRMS: Double
    let toneDBm: Double?
}

struct RFBand: Encodable, Sendable {
    let lowHz, highHz: Double
    let firstBin, lastBin: Int
    let power, rms: Double
    let dBm: Double?
}

struct RFOccupied: Encodable, Sendable {
    let lowHz, highHz, widthHz, percent: Double
}

struct RFChannel: Encodable, Sendable {
    let main: RFBand
    let lower, upper: RFBand?
    let lowerDBc, upperDBc: Double?
}

/// One integrated linear band power per complete Welch segment. Indices
/// and times are relative to the input slice, even for nonzero startIndex.
struct RFTrend: Encodable, Sendable {
    let power: [Double]
    let count, lowIndex, highIndex: Int
    let first, last, minimum, maximum, mean: Double
    let paprDB: Double?
    private let fftSize, hopSamples: Int
    private let intervalS: Double

    private enum CodingKeys: CodingKey {
        case count, first, last, minimum, maximum, mean, lowIndex, highIndex, paprDB
    }

    fileprivate init(power: [Double], fftSize: Int, hopSamples: Int, intervalS: Double) throws {
        guard let start = power.first, let end = power.last else {
            throw ScopeError(L("Zero span requires at least one complete spectrum."))
        }
        self.power = power
        self.fftSize = fftSize
        self.hopSamples = hopSamples
        self.intervalS = intervalS
        count = power.count
        first = start
        last = end
        var lo = 0, hi = 0
        for i in power.indices {
            guard power[i].isFinite else { throw ScopeError(L("Band power exceeds the numeric range.")) }
            if power[i] < power[lo] { lo = i }
            if power[i] > power[hi] { hi = i }
        }
        lowIndex = lo
        highIndex = hi
        minimum = power[lo]
        maximum = power[hi]
        if maximum > 0 {
            // Keep the sum bounded and the peak-to-mean ratio well-scaled
            // even when individual segment powers are subnormal.
            var sum = ScopeDSP.Sum()
            for p in power { sum.add(p / maximum) }
            let fraction = sum.value / Double(count)
            mean = maximum * fraction
            paprDB = max(0, -10 * log10(fraction))
        } else {
            mean = 0
            paprDB = nil
        }
    }

    func sampleRange(_ index: Int) -> Range<Int> {
        guard power.indices.contains(index) else { return 0..<0 }
        let start = index * hopSamples
        return start..<(start + fftSize)
    }

    func timeS(_ index: Int) -> Double {
        let r = sampleRange(index)
        return r.isEmpty ? 0 : (Double(r.lowerBound + r.upperBound - 1) * 0.5) * intervalS
    }
}

/// Each pixel keeps the largest uncorrected bin power in a disjoint block
/// of segments and frequency bins. Overlapping segments share input samples.
struct RFWaterfall: Encodable, Sendable {
    let rows, columns: Int
    let power: [Double]
    let aggregation = "maximum"
    fileprivate let binCount, segmentCount, hopSamples, fftSize: Int
    fileprivate let intervalS: Double

    private enum CodingKeys: CodingKey { case rows, columns, aggregation }

    func binRange(_ column: Int) -> Range<Int> {
        guard (0..<columns).contains(column) else { return 0..<0 }
        return (column * binCount / columns)..<((column + 1) * binCount / columns)
    }

    func segmentRange(_ row: Int) -> Range<Int> {
        guard (0..<rows).contains(row) else { return 0..<0 }
        return (row * segmentCount / rows)..<((row + 1) * segmentCount / rows)
    }

    func sampleRange(_ row: Int) -> Range<Int> {
        let group = segmentRange(row)
        guard !group.isEmpty else { return 0..<0 }
        return (group.lowerBound * hopSamples)..<((group.upperBound - 1) * hopSamples + fftSize)
    }

    func timeS(_ row: Int) -> Double {
        let r = sampleRange(row)
        return r.isEmpty ? 0 : (Double(r.lowerBound + r.upperBound - 1) * 0.5) * intervalS
    }
}

private struct RFAxis: Sendable {
    let rate, step: Double
    let bins, zero: Int
    let ohms: Double?
    var complex: Bool { zero > 0 }
    var firstHz: Double { complex ? -rate / 2 : 0 }

    init(rate: Double, size: Int, complex: Bool, ohms: Double?) throws {
        self.rate = rate
        self.ohms = ohms
        step = rate / Double(size)
        guard step > 0 && step.isNormal && rate.isFinite else {
            throw ScopeError(L("Sample rate or bin spacing exceeds the supported range."))
        }
        bins = complex ? size : size / 2 + 1
        zero = complex ? size / 2 : 0
    }

    func frequency(_ index: Int) -> Double { (Double(index) - Double(zero)) * step }

    func nearest(_ hz: Double) -> Int {
        if hz.isNaN { return zero }
        let bin = hz / step + Double(zero)
        return Int(min(Double(bins - 1), max(0, bin.rounded())))
    }

    func dBm(_ power: Double) -> Double? {
        guard let ohms, power > 0, power.isFinite else { return nil }
        // Form the logarithmic ratio without overflowing or underflowing P/R.
        return 30 + 10 * (log10(power) - log10(ohms))
    }

    /// Snap only arithmetic roundoff at an exact bin centre. Channels use
    /// half-open ranges, so two adjacent channels never share a bin.
    func range(_ low: Double, _ high: Double, channel: Bool = false) throws -> ClosedRange<Int> {
        let nyquist = rate / 2, tolerance = 8 * nyquist.ulp
        guard low.isFinite, high.isFinite, low <= high, low >= firstHz - tolerance,
              high <= nyquist + tolerance else {
            throw ScopeError(L("The requested band is outside the sampled frequency range."))
        }
        func exact(_ hz: Double) -> Double {
            let f = hz / step + Double(zero)
            let nearest = f.rounded()
            return abs(f - nearest) <= 8 * Double(bins).ulp ? nearest : f
        }
        let begin = max(0, Int(ceil(exact(low))))
        let upper = exact(high)
        let openEnd = channel && (complex || upper < Double(bins - 1))
        let end = min(bins - 1, openEnd ? Int(ceil(upper)) - 1 : Int(floor(upper)))
        guard begin <= end else {
            throw ScopeError(L("No FFT bins in the requested band. Widen the band or increase frequency resolution."))
        }
        return begin...end
    }

    func integrate(_ powers: [Double], low: Double, high: Double, channel: Bool = false) throws -> RFBand {
        let indices = try range(low, high, channel: channel)
        var total = ScopeDSP.Sum()
        for k in indices { total.add(powers[k]) }
        let power = total.value
        return RFBand(lowHz: low, highHz: high, firstBin: indices.lowerBound, lastBin: indices.upperBound,
                      power: power, rms: sqrt(power), dBm: dBm(power))
    }

    func channels(_ powers: [Double], settings: RFSettings) throws -> RFChannel? {
        guard let center = settings.channelCenterHz, let width = settings.channelWidthHz else { return nil }
        let spacing = settings.channelSpacingHz ?? width
        func measure(_ hz: Double) throws -> RFBand {
            let a = hz - width / 2, b = hz + width / 2
            guard a < b else { throw ScopeError(L("Channel width is below the numerical precision at this frequency.")) }
            return try integrate(powers, low: a, high: b, channel: true)
        }
        let main = try measure(center)
        let lower = try? measure(center - spacing), upper = try? measure(center + spacing)
        func ratio(_ other: RFBand?) -> Double? {
            guard let adjacent = other?.power, adjacent > 0, main.power > 0 else { return nil }
            return 10 * (log10(adjacent) - log10(main.power))
        }
        return RFChannel(main: main, lower: lower, upper: upper, lowerDBc: ratio(lower), upperDBc: ratio(upper))
    }

    func occupation(_ powers: [Double], band: RFBand, percent: Double) -> RFOccupied? {
        guard band.power > 0 else { return nil }
        let tail = (100 - percent) / 200
        func marker(_ start: Int, _ end: Int, _ direction: Int) -> Int {
            var running = ScopeDSP.Sum()
            for i in stride(from: start, through: end, by: direction) {
                running.add(powers[i] / band.power)
                if running.value >= tail { return i }
            }
            return end
        }
        let a = marker(band.firstBin, band.lastBin, 1)
        // A vanishingly small requested percentage can round both tails
        // to 0.5. Avoid a negative width at a numerically tied median.
        let b = max(a, marker(band.lastBin, band.firstBin, -1))
        return RFOccupied(lowHz: frequency(a), highHz: frequency(b), widthHz: Double(b - a) * step,
                          percent: percent)
    }

    func peaks(_ powers: [Double], band: RFBand, limit: Int, enbw: Double) -> [RFPeak] {
        let first = band.firstBin, last = band.lastBin
        guard let maximum = powers[first...last].max(), maximum > 0 else { return [] }
        let cutoff = maximum * 1e-24
        let periodic = complex && first == 0 && last == bins - 1
        // The markers, ranking and trace all use the same bin powers.
        // Unfolding only the interior bins creates false DC/Nyquist peaks
        // for a windowed real sinusoid one bin away from either endpoint.
        var top = [Int]()
        for i in first...last {
            let p = powers[i]
            guard p > cutoff, top.count < limit || p > powers[top[limit - 1]] else { continue }
            let before = i > first ? powers[i - 1] : (periodic ? powers[last] : -1)
            let after = i < last ? powers[i + 1] : (periodic ? powers[first] : -1)
            guard p > before && p >= after else { continue }
            let position = top.firstIndex { powers[$0] < p } ?? top.count
            top.insert(i, at: position)
            if top.count > limit { top.removeLast() }
        }
        if top.isEmpty, let k = powers[first...last].firstIndex(of: maximum) { top.append(k) }
        return top.map { i in
            let p = powers[i], tone = p * enbw
            return RFPeak(bin: i, frequencyHz: frequency(i), power: p, psd: p / step, rms: sqrt(p),
                          dBm: dBm(p), tonePower: tone, toneRMS: sqrt(tone), toneDBm: dBm(tone))
        }
    }
}

/// Resolve the measurement grid without constructing a window or reading
/// samples. Snapshot hints and the analyzer use identical bin boundaries.
struct RFMeasurementGrid: Sendable {
    let size: Int
    let low, high: Double
    let selected: ClosedRange<Int>
    fileprivate let axis: RFAxis

    init(count: Int, intervalS: Double, complex: Bool, unit: String, settings: RFSettings) throws {
        try settings.validate(unit)
        guard (16...Waveform.maxSamples).contains(count) else {
            throw ScopeError(L("Spectrum analysis requires 16–2,000,000 samples."))
        }
        let rate = 1 / intervalS
        var capacity = 16
        while capacity < 262_144 && capacity * 2 <= count { capacity *= 2 }
        var n = min(capacity, settings.fftSize)
        if let target = settings.rbwHz {
            // Periodic cosine windows have size-independent ENBW in bins.
            n = 16
            let factor = Self.enbw((0..<16).map { settings.window.weight($0, count: 16) }).bins
            while n < capacity && (rate / Double(n)) * factor > target + 8 * target.ulp { n *= 2 }
        }
        size = n
        axis = try RFAxis(rate: rate, size: n, complex: complex, ohms: settings.impedanceOhms)
        low = settings.lowHz ?? axis.firstHz
        high = settings.highHz ?? rate / 2
        selected = try axis.range(low, high)
        if let center = settings.channelCenterHz, let width = settings.channelWidthHz {
            let a = center - width / 2, b = center + width / 2
            guard a < b else { throw ScopeError(L("Channel width is below the numerical precision at this frequency.")) }
            _ = try axis.range(a, b, channel: true)
        }
    }

    fileprivate static func enbw(_ window: [Double]) -> (energy: Double, bins: Double) {
        var sum = ScopeDSP.Sum(), energy = ScopeDSP.Sum()
        for w in window { sum.add(w); energy.add(w * w) }
        return (energy.value, Double(window.count) * energy.value / (sum.value * sum.value))
    }
}

private struct RFPlan {
    let size, hop, segments, used: Int
    let weights: [Double]
    let energy, enbwBins: Double
    let rows, columns: Int

    init(count: Int, layout: RFMeasurementGrid, settings: RFSettings) {
        let n = layout.size
        let window = (0..<n).map { settings.window.weight($0, count: n) }
        weights = window
        (energy, enbwBins) = RFMeasurementGrid.enbw(window)
        size = n
        hop = Int((Double(n) * (1 - settings.overlap)).rounded())
        segments = 1 + (count - n) / hop
        used = (segments - 1) * hop + n
        rows = min(settings.waterfallRows, segments)
        columns = rows == 0 ? 0 : min(settings.waterfallColumns, layout.axis.bins)
    }

    func run(_ i: ArraySlice<Double>, _ q: ArraySlice<Double>?, axis: RFAxis, intervalS: Double,
             removeDC: Bool, selected: ClosedRange<Int>)
        throws -> (mean: [Double], minimum: [Double], maximum: [Double], grid: RFWaterfall, trend: RFTrend) {
        let exponent = vDSP_Length(size.trailingZeroBitCount)
        guard let setup = vDSP_create_fftsetupD(exponent, FFTRadix(kFFTRadix2)) else {
            throw ScopeError(L("Cannot allocate the spectrum FFT workspace."))
        }
        defer { vDSP_destroy_fftsetupD(setup) }
        var fft = ScopeDSP.FFT(atLeast: size)
        var mean = [Double](repeating: 0, count: axis.bins)
        var minimum = [Double](repeating: .infinity, count: axis.bins)
        var maximum = [Double](repeating: 0, count: axis.bins)
        var grid = [Double](repeating: 0, count: rows * columns)
        var trace = [Double](repeating: 0, count: segments)
        // Inverse of the floor-partition ranges used by RFWaterfall.
        let column = columns == 0 ? [] : (0..<axis.bins).map { (($0 + 1) * columns - 1) / axis.bins }
        let factor = sqrt((axis.complex ? 0.5 : 1) / (Double(size) * energy))
        let checkEvery = max(1, 65_536 / size)
        for segment in 0..<segments {
            if segment % checkEvery == 0 { try Task.checkCancellation() }
            let start = segment * hop
            let a = i.startIndex + start
            let x = i[a..<(a + size)]
            let center = removeDC ? try ScopeDSP.Center(x, ScopeDSP.Bounds(x)) : nil
            if let q {
                let b = q.startIndex + start
                let y = q[b..<(b + size)]
                let qc = removeDC ? try ScopeDSP.Center(y, ScopeDSP.Bounds(y)) : nil
                for k in 0..<size {
                    let u = x[a + k], v = y[b + k]
                    fft.real[k] = (center?.residual(u) ?? u) * weights[k]
                    fft.imag[k] = (qc?.residual(v) ?? v) * weights[k]
                }
            } else {
                for k in 0..<size {
                    let u = x[a + k]
                    fft.real[k] = (center?.residual(u) ?? u) * weights[k]
                    fft.imag[k] = 0
                }
            }
            fft.real.withUnsafeMutableBufferPointer { r in
                fft.imag.withUnsafeMutableBufferPointer { y in
                    var z = DSPDoubleSplitComplex(realp: r.baseAddress!, imagp: y.baseAddress!)
                    vDSP_fft_zipD(setup, &z, 1, exponent, FFTDirection(kFFTDirection_Forward))
                }
            }
            let weight = 1 / Double(segment + 1)
            let rowBase = rows == 0 ? 0 : ((segment + 1) * rows - 1) / segments * columns
            var band = ScopeDSP.Sum()
            for bin in 0..<axis.bins {
                let index = (bin + axis.zero) & (size - 1)
                // Scale before squaring so large finite FFT sums never
                // overflow. DC and real Nyquist each have a single image.
                let re = fft.real[index] * factor, im = fft.imag[index] * factor
                let fold = !axis.complex && bin != 0 && bin != size / 2
                let p = (re * re + im * im) * (fold ? 2 : 1)
                if selected.contains(bin) { band.add(p) }
                mean[bin] += (p - mean[bin]) * weight
                minimum[bin] = min(minimum[bin], p)
                maximum[bin] = max(maximum[bin], p)
                if columns > 0 {
                    let cell = rowBase + column[bin]
                    grid[cell] = max(grid[cell], p)
                }
            }
            trace[segment] = band.value
        }
        guard let largest = maximum.max(), (largest / axis.step).isFinite else {
            throw ScopeError(L("Power spectral density exceeds the numeric range. Adjust the input range or time unit."))
        }
        let waterfall = RFWaterfall(rows: rows, columns: columns, power: grid, binCount: axis.bins,
                                    segmentCount: segments, hopSamples: hop, fftSize: size, intervalS: intervalS)
        let trend = try RFTrend(power: trace, fftSize: size, hopSamples: hop, intervalS: intervalS)
        return (mean, minimum, maximum, waterfall, trend)
    }
}

struct RFReport: Encodable, Sendable {
    let settings: RFSettings
    let unit: String
    let isComplex: Bool
    let sampleCount, samplesUsed, fftSize, segmentCount, hopSamples, binCount: Int
    let intervalS, sampleRateHz, binHz, rbwHz, enbwBins, overlap, minHz, maxHz: Double
    let meanPower, maxPower, minPower: [Double]
    let totalPower: Double
    let band: RFBand
    let peaks: [RFPeak]
    let peak: RFPeak?
    let occupied: RFOccupied?
    let channel: RFChannel?
    let waterfall: RFWaterfall
    let trend: RFTrend
    let warnings: [String]
    let clippedSamples: Int?
    private let axis: RFAxis

    // Large traces are paged/exported separately; only the grid dimensions
    // and the compact measurements are encoded into a report.
    private enum CodingKeys: CodingKey {
        case settings, unit, isComplex, sampleCount, samplesUsed, fftSize, segmentCount, hopSamples, binCount
        case intervalS, sampleRateHz, binHz, rbwHz, enbwBins, overlap, minHz, maxHz
        case totalPower, band, peaks, peak, occupied, channel, waterfall, trend, warnings, clippedSamples
    }

    init(_ i: ArraySlice<Double>, quadrature: ArraySlice<Double>? = nil, unit: String,
         intervalS: Double, settings: RFSettings = .init()) throws {
        guard quadrature == nil || quadrature?.count == i.count else {
            throw ScopeError(L("I and Q must have the same sample count."))
        }
        try Task.checkCancellation()
        let layout = try RFMeasurementGrid(count: i.count, intervalS: intervalS, complex: quadrature != nil,
                                           unit: unit, settings: settings)
        _ = try ScopeDSP.Bounds(i, intervalS: intervalS)
        if let quadrature { _ = try ScopeDSP.Bounds(quadrature, intervalS: intervalS) }
        let rate = 1 / intervalS
        let plan = RFPlan(count: i.count, layout: layout, settings: settings)
        let axis = layout.axis, low = layout.low, high = layout.high, selected = layout.selected
        self.axis = axis
        self.settings = settings
        self.unit = unit
        self.intervalS = intervalS
        isComplex = axis.complex
        sampleCount = i.count
        samplesUsed = plan.used
        fftSize = plan.size
        segmentCount = plan.segments
        hopSamples = plan.hop
        binCount = axis.bins
        sampleRateHz = rate
        binHz = axis.step
        rbwHz = plan.enbwBins * axis.step
        enbwBins = plan.enbwBins
        overlap = 1 - Double(plan.hop) / Double(plan.size)
        minHz = axis.firstHz
        maxHz = axis.frequency(axis.bins - 1)

        var notes = [String]()
        if let requested = settings.rbwHz {
            if rbwHz > requested + 8 * requested.ulp {
                notes.append(L("The record length or FFT limit makes the actual RBW wider than requested."))
            }
        } else if plan.size < settings.fftSize {
            notes.append(L("The selection is shorter than the requested FFT. Using {0} points.", plan.size))
        }
        if plan.used < i.count {
            notes.append(L("Trailing samples ({0}) do not complete a full hop and are excluded from the FFT.", i.count - plan.used))
        }
        if plan.segments == 1 { notes.append(L("Only one segment. Average, max hold and min hold traces are identical.")) }
        if let scale = settings.fullScale {
            var hits = 0
            for k in 0..<i.count {
                if abs(i[i.startIndex + k]) >= scale ||
                    (quadrature.map { abs($0[$0.startIndex + k]) >= scale } ?? false) { hits += 1 }
            }
            clippedSamples = hits
            if hits > 0 {
                notes.append(L("Samples at or above full scale on either component ({0}) may indicate overload.", hits))
            }
        } else { clippedSamples = nil }

        let data = try plan.run(i, quadrature, axis: axis, intervalS: intervalS, removeDC: settings.removeDC,
                                selected: selected)
        meanPower = data.mean
        minPower = data.minimum
        maxPower = data.maximum
        waterfall = data.grid
        trend = data.trend
        var sum = ScopeDSP.Sum()
        for p in data.mean { sum.add(p) }
        guard sum.value.isFinite else { throw ScopeError(L("Total mean-square power exceeds the numeric range.")) }
        totalPower = sum.value
        band = try axis.integrate(data.mean, low: low, high: high)
        let found = axis.peaks(data.mean, band: band, limit: max(1, settings.peakCount), enbw: plan.enbwBins)
        peak = found.first
        peaks = settings.peakCount == 0 ? [] : found
        occupied = axis.occupation(data.mean, band: band, percent: settings.occupiedPercent)
        channel = try axis.channels(data.mean, settings: settings)
        if let channel, channel.lower == nil || channel.upper == nil {
            notes.append(L("Some adjacent channels fall outside the measured band or contain no bins. Their power ratios are omitted."))
        }
        if band.power == 0 { notes.append(L("No measurable power in the analysis band.")) }
        warnings = notes
    }

    func frequencyHz(_ bin: Int) -> Double { axis.frequency(bin) }
    func nearestBin(_ hz: Double) -> Int { axis.nearest(hz) }
    func dBm(_ power: Double) -> Double? { axis.dBm(power) }

    func integrate(lowHz: Double, highHz: Double) throws -> RFBand {
        try axis.integrate(meanPower, low: lowHz, high: highHz)
    }
}
