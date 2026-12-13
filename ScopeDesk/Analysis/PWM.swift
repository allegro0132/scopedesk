import Foundation

struct PWMSettings: Equatable, Codable, Sendable {
    var activeLow = false
    var threshold: Double?
    var hysteresis: Double?
    var minDutyPercent = 0.0
    var maxDutyPercent = 100.0
    var minHighSamples = 0.0
    var minLowSamples = 0.0
    var nominalHz: Double?
    var tolerancePercent = 5.0
    var issuesOnly = false
}

struct PWMCycle: Codable, Sendable {
    let index: Int
    let first, count: Int
    let crossingSample, periodSamples, highSamples, lowSamples, dutyPercent: Double
    let frequencyHz, periodS, highS, lowS: Double?
    let issues: [String]
}

struct PWMTrend: Codable, Sendable {
    let first, count, cycles: Int
    let minDuty, meanDuty, maxDuty: Double
    let issues: Int
    let dutyPercent, periodSamples, highSamples, lowSamples: SignalStatistic
    let frequencyHz: SignalStatistic?
}

private struct PWMBucket {
    var duty = SignalMoments(), period = SignalMoments(), high = SignalMoments()
    var low = SignalMoments(), rate = SignalMoments()
    var issues = 0
}

struct PWMReport: Encodable, Sendable {
    let levels: SignalLevels
    let settings: PWMSettings
    let threshold, hysteresis: Double
    let total, issueCount: Int
    let firstIssue: Int?
    let periodSamples, highSamples, lowSamples, dutyPercent: SignalStatistic?
    let periodS, highS, lowS, frequencyHz: SignalStatistic?
    let maxCycleToCycleSamples: Double?
    let maxCycleToCycleS: Double?
    let cycles: [PWMCycle]
    let trend: [PWMTrend]
    let offset, matches: Int
    let next: Int?
    let warnings: [String]

    /// Count only complete active–inactive–active triples. Averages and
    /// min/max are over all complete cycles, independent of filtering and page.
    /// The optional synchronous consumer sees every match before pagination.
    init(_ samples: ArraySlice<Double>, intervalS: Double?, settings: PWMSettings = .init(),
         offset: Int = 0, limit: Int = 96, bins: Int = 0, consumer: ((PWMCycle) -> Void)? = nil) throws {
        guard (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit),
              (0...2048).contains(bins), (0...100).contains(settings.minDutyPercent),
              (settings.minDutyPercent...100).contains(settings.maxDutyPercent),
              (0...Double(Waveform.maxSamples)).contains(settings.minHighSamples),
              (0...Double(Waveform.maxSamples)).contains(settings.minLowSamples),
              (0...100).contains(settings.tolerancePercent) else { throw ScopeError(L("Invalid PWM limits, page or bin count.")) }
        if let nominal = settings.nominalHz {
            guard let dt = intervalS, nominal.isFinite, nominal > 0, nominal <= (1 / dt) / 2 else {
                throw ScopeError(L("A nominal frequency requires a known timebase and cannot exceed half the sample rate."))
            }
        }
        let rails = try SignalLevels(samples, intervalS: intervalS)
        let center = settings.threshold ?? rails.middle
        let band = settings.hysteresis ?? (rails.swing * 0.05)
        guard center.isFinite, band.isFinite, band >= 0, center > rails.minimum, center < rails.maximum,
              center + band <= rails.maximum, center - band >= rails.minimum else {
            throw ScopeError(L("Keep the threshold and hysteresis within the signal range."))
        }
        self.levels = rails; self.threshold = center; self.hysteresis = band
        self.settings = settings; self.offset = offset
        let slots = min(samples.count, bins)
        var buckets = [PWMBucket](repeating: .init(), count: slots)
        var period = SignalMoments(), high = SignalMoments(), low = SignalMoments()
        var rate = SignalMoments(), duty = SignalMoments()
        var lastStart: Double?, opposite: Double?, lastPeriod: Double?, largestChange: Double?
        var failed = 0, initialFailure: Int?, matching = 0, page = [PWMCycle]()
        let dt = intervalS
        SignalCrossings.scan(samples, threshold: center, hysteresis: band) { time, rising in
            if rising == settings.activeLow { opposite = time; return }
            defer { lastStart = time; opposite = nil }
            guard let begin = lastStart, let edge = opposite, edge > begin, time > edge else { return }
            let length = time - begin, active = edge - begin
            let tHigh = settings.activeLow ? time - edge : active
            let tLow = settings.activeLow ? active : time - edge
            let dc = 100 * (active / length)
            let hz = dt.flatMap { v -> Double? in
                let f = (1 / length) / v
                return f.isFinite ? f : nil
            }
            let index = period.count
            if let previous = lastPeriod {
                largestChange = max(largestChange ?? 0, abs(previous - length))
            }
            lastPeriod = length
            period.add(length); high.add(tHigh); low.add(tLow); duty.add(dc)
            if dt != nil { rate.add(1 / length) }
            var issues = [String]()
            if dc < settings.minDutyPercent { issues.append("lowDuty") }
            if dc > settings.maxDutyPercent { issues.append("highDuty") }
            if tHigh < settings.minHighSamples { issues.append("shortHigh") }
            if tLow < settings.minLowSamples { issues.append("shortLow") }
            if let nominal = settings.nominalHz, let hz,
               abs(hz - nominal) > nominal * (settings.tolerancePercent / 100 + 1e-12) {
                issues.append("frequency")
            }
            if !issues.isEmpty {
                if initialFailure == nil { initialFailure = index }
                failed += 1
            }
            let first = Int(floor(begin))
            if slots > 0 {
                let k = min(slots - 1, (first - samples.startIndex) * slots / samples.count)
                buckets[k].duty.add(dc)
                buckets[k].period.add(length)
                buckets[k].high.add(tHigh)
                buckets[k].low.add(tLow)
                if dt != nil { buckets[k].rate.add(1 / length) }
                if !issues.isEmpty { buckets[k].issues += 1 }
            }
            if settings.issuesOnly && issues.isEmpty { return }
            defer { matching += 1 }
            let visible = matching >= offset && page.count < limit
            guard visible || consumer != nil else { return }
            let end = min(samples.endIndex, Int(ceil(time)) + 1)
            let cycle = PWMCycle(index: index, first: first, count: end - first, crossingSample: begin,
                                 periodSamples: length, highSamples: tHigh, lowSamples: tLow, dutyPercent: dc,
                                 frequencyHz: hz, periodS: dt.map { length * $0 }, highS: dt.map { tHigh * $0 },
                                 lowS: dt.map { tLow * $0 }, issues: issues)
            if visible { page.append(cycle) }
            consumer?(cycle)
        }
        var history = [PWMTrend]()
        for k in buckets.indices {
            let bucket = buckets[k]
            guard let item = bucket.duty.summary(), let period = bucket.period.summary(),
                  let high = bucket.high.summary(), let low = bucket.low.summary() else { continue }
            let start = (k * samples.count + slots - 1) / slots
            let end = ((k + 1) * samples.count + slots - 1) / slots
            history.append(.init(first: start + samples.startIndex, count: end - start, cycles: item.count,
                                 minDuty: item.minimum, meanDuty: item.mean, maxDuty: item.maximum, issues: bucket.issues,
                                 dutyPercent: item, periodSamples: period, highSamples: high, lowSamples: low,
                                 frequencyHz: dt.flatMap { bucket.rate.summary(scale: 1 / $0) }))
        }
        total = period.count; issueCount = failed; firstIssue = initialFailure
        matches = matching; cycles = page; trend = history
        next = limit > 0 && offset + page.count < matching ? offset + page.count : nil
        periodSamples = period.summary(); highSamples = high.summary(); lowSamples = low.summary()
        dutyPercent = duty.summary()
        frequencyHz = dt.flatMap { rate.summary(scale: 1 / $0) }
        periodS = dt.flatMap { period.summary(scale: $0) }
        highS = dt.flatMap { high.summary(scale: $0) }
        lowS = dt.flatMap { low.summary(scale: $0) }
        maxCycleToCycleSamples = largestChange
        maxCycleToCycleS = dt.flatMap { scale in largestChange.map { $0 * scale } }
        var notes = [String]()
        if total == 0 { notes.append(L("No complete cycle. Expand the selection or check the threshold.")) }
        if intervalS == nil { notes.append(L("Unknown timebase. Period and pulse width are in samples.")) }
        if rails.fractionNearRails < 0.65 { notes.append(L("The two levels are unclear. Check the PWM waveform and threshold.")) }
        if let hi = highSamples, let lo = lowSamples, min(hi.minimum, lo.minimum) < 2 {
            notes.append(L("The shortest pulse spans fewer than two samples and may be missed or affected by sampling resolution."))
        }
        warnings = notes
    }
}
