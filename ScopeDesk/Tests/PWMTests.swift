import Foundation

@main enum PWMTests {
    static func main() throws {
        var signal = [Double](repeating: 0, count: 5)
        for (high, low) in [(2,8), (3,7), (6,6), (1,9), (5,2)] {
            signal += [Double](repeating: 1, count: high) + [Double](repeating: 0, count: low)
        }
        let gate = signal[1...]
        let test = PWMSettings(minDutyPercent: 19, maxDutyPercent: 40, minHighSamples: 2,
                               nominalHz: 1000, tolerancePercent: 10)
        let page = try PWMReport(gate, intervalS: 0.0001, settings: test, offset: 1, limit: 2, bins: 13)
        precondition(page.total == 4 && page.issueCount == 2 && page.matches == 4 && page.next == 3)
        precondition(page.cycles[0].crossingSample == 14.5 && page.cycles[0].first == 14 && page.cycles[0].count == 12)
        precondition(page.cycles[0].highSamples == 3 && page.cycles[0].lowSamples == 7)
        precondition(page.cycles[1].dutyPercent == 50 && page.cycles[1].issues == ["highDuty", "frequency"])
        precondition(page.dutyPercent?.mean == 27.5 && page.maxCycleToCycleSamples == 2 && page.firstIssue == 2)
        precondition(page.trend.reduce(0, { $0 + $1.cycles }) == 4 && page.trend.reduce(0, { $0 + $1.issues }) == 2)
        let all = try PWMReport(gate, intervalS: 0.0001, settings: test, bins: 1).trend[0]
        precondition(all.frequencyHz?.mean == page.frequencyHz?.mean && all.periodSamples.mean == 10.5)
        precondition(all.dutyPercent.maximum == 50 && all.highSamples.minimum == 1 && all.lowSamples.maximum == 9)
        var filtered = test
        filtered.issuesOnly = true
        let issues = try PWMReport(gate, intervalS: 0.0001, settings: filtered, offset: 1, limit: 1)
        precondition(issues.matches == 2 && issues.next == nil && issues.cycles[0].index == 3)
        precondition(issues.cycles[0].issues == ["lowDuty", "shortHigh"])
        precondition(issues.frequencyHz?.count == 4 && issues.highSamples?.minimum == 1)
        precondition(issues.warnings.count == 1 && issues.periodSamples?.mean == 10.5)
        let lowActive = try PWMReport(signal.map { 1 - $0 }[...], intervalS: nil, settings: .init(activeLow: true))
        precondition(lowActive.cycles[0].dutyPercent == 20 && lowActive.cycles[0].highSamples == 8)
        precondition(lowActive.highS == nil && lowActive.frequencyHz == nil && lowActive.cycles[0].periodS == nil)
        precondition(lowActive.periodSamples?.mean == 10.5 && lowActive.dutyPercent?.mean == 27.5)
        let partial = try PWMReport(signal[5..<14], intervalS: 1)
        precondition(partial.total == 0 && partial.periodSamples == nil)
        let ripple: [Double] = [0,0.4,0.55,0.45,0.6,1,1,0,0,1,1]
        let clean = try PWMReport(ripple[...], intervalS: 1, settings: .init(threshold: 0.5, hysteresis: 0.2))
        precondition(clean.total == 1 && abs(clean.cycles[0].crossingSample - (3 + 1.0/3)) < 1e-8)
        // A spike on a high plateau can be larger than the entire useful
        // swing. It must not move the automatic threshold above that rail.
        var spiky = (0..<2048).map { ($0 % 64) < 16 ? 3.3 : 0.0 }
        for peak in [18.0, 1_000_000] {
            spiky[7] = peak
            let measured = try PWMReport(spiky[...], intervalS: 1e-6)
            precondition(measured.total == 30 && measured.threshold == 1.65)
            precondition(measured.levels.maximum == peak && measured.dutyPercent?.mean == 25)
        }
        // Sparse, real pulses are not two dense interior plateaus.
        var rare = [Double](repeating: 0, count: 8192)
        for i in [100, 2100, 4100, 6100] { rare[i] = 3.3 }
        let narrow = try PWMReport(rare[...], intervalS: nil)
        precondition(narrow.total == 3 && narrow.highSamples?.mean == 1 && narrow.threshold == 1.65)
        for bad in [PWMSettings(threshold: .nan), .init(hysteresis: 1), .init(minDutyPercent: .nan),
                    .init(minDutyPercent: 60, maxDutyPercent: 19), .init(nominalHz: 1e99)] {
            do { _ = try PWMReport(gate, intervalS: 1, settings: bad); fatalError("bad PWM") } catch is ScopeError {}
        }
        let encoded = try JSONEncoder().encode(page)
        precondition(!encoded.isEmpty)
        if CommandLine.arguments.contains("--large") {
            let long = (0..<2_000_000).map { Double(($0 / 2) % 2) }
            let summary = try PWMReport(long[...], intervalS: 1e-6, offset: 499_998, limit: 10, bins: 256)
            precondition(summary.total == 499_999 && summary.cycles.count == 1 && summary.dutyPercent?.mean == 50)
        }
        print("PWM: full cycles, active-low, pulse limits, drift, filtering, paging, partial gates and hysteresis passed")
    }
}
