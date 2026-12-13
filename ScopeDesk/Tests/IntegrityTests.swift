import Foundation

@main enum IntegrityTests {
    private static func close(_ actual: Double?, _ wanted: Double, _ tolerance: Double = 1e-9,
                              line: UInt = #line) {
        precondition(abs((actual ?? .infinity) - wanted) <= tolerance,
                     "line \(line) wanted \(wanted), received \(String(describing: actual))")
    }

    // Exact 10-sample linear ramps, one edge per bit, with a known ±1
    // sample timing displacement. No production waveform generator involved.
    private static func vector(jitter: Double) -> [Double] {
        (0..<4000).map { i in
            let n = i / 40, rising = n % 2 == 0
            let center = 20 + Double(n * 40) + (rising ? jitter : -jitter)
            let u = min(1, max(0, 0.5 + (Double(i) - center) / 10))
            return rising ? u : 1 - u
        }
    }

    static func main() throws {
        let dt = 1e-6
        var x = vector(jitter: 1)
        x[32] = 1.08; x[77] = -0.04
        let config = IntegritySettings(low: 0, high: 1, bitRateHz: 25_000)
        let first = try SignalIntegrity(x[7...], intervalS: dt, settings: config, side: 32)
        let r = first.report, e = r.eye!
        precondition(r.crossings == 100 && r.incompleteEdges == 0 && e.singleRun && !e.automatic)
        precondition(r.rising.durationSamples?.count == 50 && r.falling.durationSamples?.count == 50)
        close(r.rising.durationSamples?.mean, 8); close(r.falling.durationS?.mean, 8e-6, 1e-15)
        close(r.rising.slewPerSecond?.mean, 100_000, 1e-6)
        close(r.overshootPercent, 8); close(r.undershootPercent, 4)
        close(e.uiSamples, 40); close(e.eyeWidthUI, 0.85)
        close(e.tieSamples.sigma, 1); close(e.jitterRmsS, dt, 1e-13); close(e.jitterPeakToPeakUI, 0.05)
        precondition(e.maskHits == 0 && e.firstMaskSample == nil && e.tieHistogram.reduce(0,+) == 100)
        precondition(first.grid!.density.reduce(0,+) == 2 * (x.count - 7))
        precondition(first.grid!.width == 64 && first.grid!.height == 32 && first.grid!.subdivisions == 1)
        precondition(r.timing == nil)
        var all = [TimingEvent]()
        let request = TimingRequest(bins: 13, offset: 29, limit: 9, consumer: { all.append($0) })
        let trace = try SignalIntegrity(x[7...], intervalS: dt, settings: config, timing: request).report.timing!
        precondition(trace.total == 100 && trace.offset == 29 && trace.next == 38 && all.count == trace.total)
        precondition(trace.events == Array(all[29..<38]) && trace.events.first?.rising == false)
        precondition(trace.worst == all.max(by: { abs($0.tieUI) < abs($1.tieUI) }))
        close(trace.risingUI.mean, 0.025)
        close(trace.fallingUI.mean, -0.025)
        close(trace.worst.tieSamples.magnitude, 1)
        precondition(trace.trend.count == 13 && trace.trend.reduce(0, { $0 + $1.tieUI.count }) == trace.total)
        for bin in trace.trend {
            let items = all.filter { (bin.first..<(bin.first + bin.count)).contains($0.first) }
            precondition(bin.tieUI.count == items.count && items.contains(bin.worst))
            close(bin.worst.tieUI.magnitude, max(bin.tieUI.maximum.magnitude, bin.tieUI.minimum.magnitude))
        }
        for (i, event) in all.enumerated() {
            precondition(event.index == i && event.count == 2 && event.first >= 7 && event.first + 1 < x.count)
            precondition(event.rising == (x[event.first + 1] > x[event.first]))
            close(event.referenceSample, Double(i * 40 + 20))
            close(event.crossingSample, event.referenceSample + (event.rising ? 1 : -1))
            close(event.tieS, event.rising ? dt : -dt, 1e-15)
        }
        let last = try SignalIntegrity(x[40...], intervalS: nil, settings: .init(uiSamples: 40),
                                       timing: .init(bins: 0, offset: 98, limit: 64)).report.timing!
        precondition(last.total == 99 && last.next == nil && last.trend.isEmpty && last.events.count == 1)
        precondition(!last.events[0].rising && last.events[0].tieS == nil)
        for query: TimingRequest in [.init(limit: 129), .init(offset: -1), .init(bins: 2049)] {
            do { _ = try SignalIntegrity(x[...], intervalS: dt, settings: config, timing: query); fatalError() }
            catch is ScopeError {}
        }
        let profile = EdgeProfile(x[7...], report: r)
        precondition(profile.count >= 98 && profile.rising.count == 241 && profile.falling.count == 241)
        close(profile.rising[120].mean, 0.5); close(profile.falling[120].mean, 0.5)
        close(profile.rising.first?.mean, 0); close(profile.falling.first?.mean, 1)
        let clean = try SignalIntegrity(vector(jitter: 0)[...], intervalS: nil).report
        close(clean.eye?.eyeHeight, 1)
        close(clean.eye?.eyeWidthUI, 1)
        var spikes = vector(jitter: 0)
        spikes[32] = 8
        spikes[77] = -3
        let extreme = try SignalIntegrity(spikes[...], intervalS: dt).report
        close(extreme.levels.low, 0); close(extreme.levels.high, 1)
        close(extreme.overshootPercent, 700); close(extreme.undershootPercent, 300)
        precondition(extreme.crossings == clean.crossings)
        close(extreme.eye?.uiSamples, 40)
        precondition(clean.eye?.uiS == nil && clean.eye?.tieS == nil && clean.rising.durationS == nil)
        precondition(clean.eye!.automatic && clean.eye!.singleRun && clean.warnings.count >= 2)
        let pixel = try SignalIntegrity(x[...], intervalS: nil, settings: .init(uiSamples: 40), side: 256, interpolate: true)
        precondition(pixel.report.eye?.bitRateHz == nil && pixel.grid!.subdivisions == 7)
        close(pixel.report.eye?.tieSamples.sigma, 1)

        x[40] = 0.60; x[41] = 0.64; x[42] = 0.65; x[80] = 0.35; x[158] = 0.35
        let mask = try SignalIntegrity(x[7...], intervalS: dt, settings: config, offset: 1, limit: 1).report.eye!
        precondition(mask.maskHits == 5 && mask.firstMaskSample == 40 && mask.maskEvents == 3)
        precondition(mask.violations.count == 1 && mask.violations[0].first == 80 && mask.next == 2)
        let other = try SignalIntegrity(x[7...], intervalS: dt, settings: config, limit: 3, side: 128, interpolate: true)
        precondition(other.report.eye?.violations[0].count == 3 && other.report.eye?.violations.last?.first == 158)
        precondition(other.report.eye?.maskHits == mask.maskHits && other.report.eye?.next == nil)
        let wrong = try SignalIntegrity(x[...], intervalS: dt, settings: .init(uiSamples: 39)).report
        precondition(wrong.eye == nil && !wrong.warnings.isEmpty)
        let sharp = (0..<400).map { Double(($0 / 10) & 1) }
        let limited = try SignalIntegrity(sharp[...], intervalS: dt, settings: .init(uiSamples: 3)).report
        precondition(limited.eye == nil && limited.rising.durationS == nil && limited.rising.unresolved == 20)
        let noClock = try SignalIntegrity(x[0..<70], intervalS: dt).report
        precondition(noClock.eye == nil && noClock.crossings == 2 && !noClock.warnings.isEmpty)
        let noisy = (0..<2048).map { sin(Double($0) * Double.pi / 20) }
        let sine = try SignalIntegrity(noisy[...], intervalS: dt).report
        precondition(sine.eye == nil && sine.levels.fractionNearRails < 0.6)
        for bad in [IntegritySettings(low: 1), .init(high: 1), .init(low: 0, high: 0), .init(low: 3, high: 4),
                    .init(low: .nan, high: 1), .init(uiSamples: -1), .init(maskWidthUI: 0), .init(maskHeight: .nan),
                    .init(bitRateHz: 100), .init(bitRateHz: 100, uiSamples: 40)] {
            do { _ = try SignalIntegrity(x[...], intervalS: nil, settings: bad); fatalError("invalid inputs") }
            catch is ScopeError {}
        }
        let data = try JSONEncoder().encode(other.report)
        precondition(!data.isEmpty && data.count < 6000)
        try prbs(8192, rate: 25_000)
        try prbs(67_000, rate: 43_111)
        if CommandLine.arguments.contains("--large") { try prbs(2_000_000, rate: 31_337) }
        print("SI: calibrated 10–90% edges, unresolved transitions, overshoot, TIE, masks, PRBS recovery and sampling limits passed")
    }

    private static func prbs(_ count: Int, rate: Double) throws {
        var sim = ScopeSimulation()
        sim.samples = count
        var pulse = ScopeSimulation.signalPreset(.nrz, rateHz: sim.rateHz)
        pulse.frequencyHz = rate
        sim.channels = ["A0": pulse]
        let frame = try ScopeFrame.simulate(sim)
        let input = frame.values["A0"]!
        let a = try SignalIntegrity(input[123...], intervalS: frame.intervalS, side: 32,
                                    timing: .init(bins: 256, limit: 3))
        let timing = a.report.timing!
        precondition(timing.events.count == 3 && timing.next == 3)
        precondition(timing.trend.reduce(0, { $0 + $1.tieUI.count }) == a.report.crossings)
        precondition(timing.risingUI.count + timing.fallingUI.count == a.report.crossings)
        let chart = EdgeProfile(input[123...], report: a.report)
        precondition((40...513).contains(chart.count) && !chart.rising.isEmpty && !chart.falling.isEmpty)
        guard let eye = a.report.eye else { throw ScopeError(a.report.warnings.joined(separator: " / ")) }
        close(eye.bitRateHz, rate, rate * 0.0006)
        close(a.report.levels.low, 0, 0.02); close(a.report.levels.high, 3.3, 0.02)
        precondition(eye.automatic && !eye.singleRun && eye.maskHits == 0 && eye.eyeHeight! > 3)
        precondition(a.report.overshootPercent > 1.5 && a.report.undershootPercent > 1.5)
        precondition(eye.jitterRmsUI > 0.009 && eye.jitterRmsUI < 0.021 && eye.eyeWidthUI > 0.8)
        close(a.report.rising.durationSamples!.mean / eye.uiSamples, 0.20, 0.015)
        precondition(a.grid!.density.reduce(0,+) == 2 * (count - 123))
        if CommandLine.arguments.contains("--verbose") {
            print("PRBS", count, eye.bitRateHz!, eye.eyeHeight!, eye.jitterRmsUI, eye.eyeWidthUI)
        }
    }
}
