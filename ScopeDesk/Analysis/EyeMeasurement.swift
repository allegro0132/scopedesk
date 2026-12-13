import Foundation

struct EyeDensity: Encodable, Sendable {
    let width, height: Int
    let minimum, maximum: Double
    let density: [UInt32]
    let maxDensity: UInt32
    let subdivisions: Int
}

struct MaskViolation: Codable, Sendable {
    let first, count: Int
    let minimum, maximum: Double
}

struct EyeReport: Encodable, Sendable {
    let uiSamples: Double
    let uiS, bitRateHz: Double?
    let automatic, singleRun: Bool
    let crossingSample, phaseConcentration: Double
    let tieUI, tieSamples: SignalStatistic
    let tieS: SignalStatistic?
    let jitterRmsUI, jitterPeakToPeakUI: Double
    let jitterRmsS, jitterPeakToPeakS: Double?
    let tieHistogram: [Int]
    let centerLow, centerHigh: SignalStatistic?
    let eyeHeight: Double?
    let eyeWidthUI: Double
    let eyeWidthS: Double?
    let maskMinimum, maskMaximum: Double
    let maskWindowSamples, maskHits: Int
    let firstMaskSample: Int?
    let maskEvents, offset: Int
    let violations: [MaskViolation]
    let next: Int?
}

struct EyeMeasurement {
    let report: EyeReport
    let grid: EyeDensity?

    init(_ x: ArraySlice<Double>, intervalS: Double?, levels: SignalLevels, settings: IntegritySettings,
         clock: EyeClock, edges: [Double], offset: Int, limit: Int, side: Int, interpolate: Bool, notes: inout [String],
         consumer: ((MaskViolation) -> Void)? = nil) {
        let ui = clock.width
        var timing = SignalMoments()
        var histogram = [Int](repeating: 0, count: 64)
        for edge in edges {
            let tie = TimingEvent.errorUI(edge, origin: clock.origin, width: ui)
            timing.add(tie)
            histogram[min(histogram.count - 1, max(0, Int((tie + 0.5) * Double(histogram.count))))] += 1
        }
        // EyeClock guarantees at least eight edges on a bounded finite grid.
        let tie = timing.summary()!, points = timing.summary(scale: ui)!
        let rms = hypot(tie.mean, tie.sigma), peak = tie.maximum - tie.minimum
        let width = max(0, 1 - 6 * tie.sigma)
        let seconds = intervalS.map { $0 * ui }
        var lows = SignalMoments(), highs = SignalMoments()
        let mLo = levels.middle - 0.5 * levels.swing * settings.maskHeight
        let mHi = levels.middle + 0.5 * levels.swing * settings.maskHeight
        var hits = MaskHits(offset: offset, limit: limit)
        var window = 0
        var raster = EyeRaster(side: side, ui: ui, levels: levels, count: x.count, interpolate: interpolate)
        for i in x.indices {
            let value = x[i]
            let bit = (Double(i) - clock.origin) / ui
            // Distance to the nearest eye center, in unit intervals.
            let center = bit - floor(bit) - 0.5
            if abs(center) <= 0.10 + 1e-12 {
                if value < levels.middle { lows.add(value) } else { highs.add(value) }
            }
            let inWindow = abs(center) <= 0.5 * settings.maskWidthUI + 1e-12
            if inWindow { window += 1 }
            if inWindow && value >= mLo && value <= mHi {
                hits.add(i, value: value)
            } else if hits.open { hits.close(i, consumer: consumer) }
            if side > 0 {
                raster.draw(center, value, next: i + 1 < x.endIndex ? x[i + 1] : nil)
            }
        }
        if hits.open { hits.close(x.endIndex, consumer: consumer) }
        let low = lows.summary(), high = highs.summary()
        let height: Double?
        if let low, let high, low.count >= 8, high.count >= 8 {
            height = max(0, (high.mean - low.mean) - 3 * (high.sigma + low.sigma))
        } else {
            height = nil
            notes.append(L("Eye height requires at least eight samples per level at the eye center."))
        }
        if window == 0 { notes.append(L("No measured samples in the mask time window. Mask hits cannot be determined.")) }
        if hits.count > 0 { notes.append(L("Measured eye mask hits ({0}).", hits.events)) }
        if width == 0 || height == 0 { notes.append(L("The estimated eye opening is closed at 3σ.")) }
        report = EyeReport(uiSamples: ui, uiS: seconds, bitRateHz: intervalS.map { (1 / $0) / ui },
                           automatic: clock.automatic, singleRun: clock.singleRun,
                           crossingSample: clock.origin, phaseConcentration: clock.lock,
                           tieUI: tie, tieSamples: points, tieS: seconds.flatMap { timing.summary(scale: $0) },
                           jitterRmsUI: rms, jitterPeakToPeakUI: peak,
                           jitterRmsS: seconds.map { rms * $0 }, jitterPeakToPeakS: seconds.map { peak * $0 },
                           tieHistogram: histogram, centerLow: low, centerHigh: high,
                           eyeHeight: height, eyeWidthUI: width, eyeWidthS: seconds.map { width * $0 },
                           maskMinimum: mLo, maskMaximum: mHi, maskWindowSamples: window, maskHits: hits.count,
                           firstMaskSample: hits.first, maskEvents: hits.events, offset: offset, violations: hits.page,
                           next: limit > 0 && offset + hits.page.count < hits.events ? offset + hits.page.count : nil)
        grid = raster.image()
    }
}

private struct MaskHits {
    let offset, limit: Int
    var first: Int?
    var count = 0, events = 0
    var page = [MaskViolation]()
    var begin: Int?
    var low = Double.infinity, high = -Double.infinity
    var open: Bool { begin != nil }

    mutating func add(_ i: Int, value: Double) {
        if first == nil { first = i }
        if begin == nil { begin = i }
        count += 1
        low = min(value, low)
        high = max(value, high)
    }

    mutating func close(_ end: Int, consumer: ((MaskViolation) -> Void)?) {
        guard let start = begin else { return }
        let visible = events >= offset && page.count < limit
        if visible || consumer != nil {
            let event = MaskViolation(first: start, count: end - start, minimum: low, maximum: high)
            if visible { page.append(event) }
            consumer?(event)
        }
        events += 1
        begin = nil
        low = .infinity; high = -.infinity
    }
}

/// A two-UI density plot centered on the decision instant. Accumulate a
/// single period, then duplicate columns once. Row zero is the lowest level.
private struct EyeRaster {
    let side, subdivisions: Int
    let lower, upper, step: Double
    var bins: [UInt32]

    init(side: Int, ui: Double, levels: SignalLevels, count: Int, interpolate: Bool) {
        self.side = side
        lower = min(levels.minimum - levels.swing * 0.02, levels.low - levels.swing * 0.18)
        upper = max(levels.maximum + levels.swing * 0.02, levels.high + levels.swing * 0.18)
        subdivisions = interpolate ? max(1, min(64, 4_000_000 / count, Int(ceil(Double(side) / ui)))) : 1
        step = 1 / (Double(subdivisions) * ui)
        bins = Array(repeating: 0, count: side * side)
    }

    mutating func draw(_ phase: Double, _ value: Double, next: Double?) {
        for j in 0..<(next == nil ? 1 : subdivisions) {
            let u = phase + Double(j) * step
            let v = value + ((next ?? value) - value) * (Double(j) / Double(subdivisions))
            let col = min(side - 1, Int((u - floor(u)) * Double(side)))
            let row = min(side - 1, max(0, Int((v - lower) / (upper - lower) * Double(side))))
            bins[row * side + col] += 1
        }
    }

    func image() -> EyeDensity? {
        guard side > 0 else { return nil }
        var density = [UInt32]()
        density.reserveCapacity(side * side * 2)
        for row in 0..<side {
            let line = bins[(row * side)..<((row + 1) * side)]
            density.append(contentsOf: line)
            density.append(contentsOf: line)
        }
        return EyeDensity(width: 2 * side, height: side, minimum: lower, maximum: upper,
                          density: density, maxDensity: bins.max() ?? 0, subdivisions: subdivisions)
    }
}
