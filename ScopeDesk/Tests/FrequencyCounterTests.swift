import Foundation

@main enum FrequencyCounterTests {
    static func near(_ actual: Double?, _ expected: Double, _ eps: Double = 1e-10, line: UInt = #line) {
        precondition(abs((actual ?? .infinity) - expected) <= eps * max(1, abs(expected)),
                     "line \(line): \(String(describing: actual)) != \(expected)")
    }

    static func reject<T>(_ operation: @autoclosure () throws -> T, line: UInt = #line) {
        do { _ = try operation(); fatalError("accepted invalid counter setting at \(line)") } catch {}
    }

    static func main() throws {
        let dt = 1e-6
        let a = (0...200).map { (3..<10).contains($0 % 20) ? 2.0 : -2.0 }
        let b = (0...200).map { (8..<28).contains($0 % 40) ? 8.0 : 2.0 }
        func counter(_ options: CounterSettings = .init(), dt: Double? = 1e-6) throws -> CounterReport {
            try CounterReport(a[...], other: options.mode.paired ? b[...] : nil, intervalS: dt, settings: options)
        }
        let full = try counter()
        let top = full.series.latest!
        precondition(full.totalEdges == 10 && top.edges == 10 && top.cycles == 9 && full.level.inRange)
        precondition(full.series.plan.width == 200 && full.series.plan.sharedBoundary && top.count == 201)
        precondition(top.status == .ok && full.unit == "Hz" && full.series.readings.isEmpty)
        near(full.level.threshold, 0); near(full.level.hysteresis, 0.2)
        near(full.directStepHz, 5000); near(top.firstEdge, 2.5); near(top.lastEdge, 182.5)
        near(top.value, 50000); near(top.directHz, 50000); near(top.reciprocalHz, 50000)
        near(top.periodSamples, 20); near(top.jitterSamples, 0); near(top.jitterS, 0)
        near(top.highSamples, 7); near(top.lowSamples, 13); near(top.dutyPercent, 35)
        let falling = try counter(.init(mode: .period, falling: true)).series.latest!
        near(falling.value, 20 * dt); near(falling.firstEdge, 9.5); near(falling.highSamples, 7)
        near(falling.lowSamples, 13); near(falling.dutyPercent, 35)
        near(try counter(.init(mode: .duty)).series.latest?.value, 35)
        near(try counter(.init(mode: .positiveWidth)).series.latest?.value, 7e-6)
        near(try counter(.init(mode: .negativeWidth)).series.latest?.value, 13e-6)
        near(try counter(.init(mode: .totalize)).series.latest?.value, 10)
        near(try counter(.init(mode: .rpm, pulsesPerRevolution: 10)).series.latest?.value, 300000)
        let high = try counter(.init(mode: .deviation, nominalHz: 40000, tolerancePPM: 1)).series.latest!
        near(high.value, 250000)
        let low = try counter(.init(nominalHz: 100000, tolerancePPM: 125)).series.latest!
        let aligned = try counter(.init(nominalHz: 50000, tolerancePPM: 0)).series.latest!
        precondition(high.status == .above && low.status == .below && aligned.status == .ok)
        let pair = try counter(.init(mode: .ratio, other: "A1"))
        near(pair.series.latest?.ratio, 2); near(pair.series.latest?.value, 2); near(pair.otherLevel?.threshold, 5)
        precondition(pair.totalOtherEdges == 5)
        near(try counter(.init(mode: .ratio, method: .direct, other: "A1"), dt: nil).series.latest?.value, 2)
        let delay = try counter(.init(mode: .interval, other: "A1")).series.latest!
        near(delay.intervalSamples, 5); near(delay.value, 5e-6); near(delay.stopEdge, 7.5)
        near(try counter(.init(mode: .interval, other: "A1", otherFalling: true), dt: nil).series.latest?.value, 25)
        let swapped = try CounterReport(b[...], other: a[...], intervalS: dt, settings: .init(mode: .interval, other: "A0"))
        near(swapped.series.latest?.intervalSamples, 15)
        let untimed = try counter(dt: nil)
        precondition(untimed.series.latest?.frequencyHz == nil && untimed.series.latest?.periodS == nil)
        precondition(untimed.unit == "cycles/sample" && untimed.directStepHz == nil && !untimed.warnings.isEmpty)
        near(untimed.series.latest?.value, 0.05)
        near(try counter(.init(mode: .period), dt: nil).series.latest?.value, 20)

        let span = a[15...175]
        var all = [CounterReading]()
        let sliced = try CounterReport(span, intervalS: dt, settings: .init(gate: .init(seconds: 32.3e-6)),
                                       offset: 1, limit: 2, bins: 3, consumer: { all.append($0) })
        precondition(sliced.series.plan.total == 5 && sliced.series.plan.remainder == 0)
        precondition(sliced.series.readings.map(\.first) == [47, 79] && sliced.series.next == 3)
        precondition(all.map(\.count) == [33, 33, 33, 33, 33] && sliced.totalEdges == 8)
        precondition(all.map(\.edges).reduce(0, +) == 8 && sliced.series.trend.map(\.count) == [2, 2, 1])
        precondition(sliced.series.unavailable == 2 && sliced.series.statistics?.count == 3)
        let short = try CounterReport(a[0...19], intervalS: dt, settings: .init(method: .direct)).series.latest!
        near(short.value, 1 / (19 * dt))
        precondition(short.cycles == 0 && short.reciprocalHz == nil && short.periodSamples == nil)
        let partial = try counter(.init(gate: .init(samples: 51)))
        precondition(partial.series.plan.remainder == 47 && partial.totalEdges == 8)
        let none = try counter(.init(gate: .init(samples: 201)))
        precondition(none.series.latest == nil && !none.warnings.isEmpty)
        // The edge at 5 crosses the midpoint exactly on the shared sample
        // and reaches the upper hysteresis bound in the next gate.
        let x = [-1.0, -1, 1, 1, -1, 0, 1, 1, -1, 0, 1]
        let boundary = try CounterReport(x[...], intervalS: nil, settings: .init(gate: .init(samples: 5)), limit: 2)
        precondition(boundary.series.readings.map(\.edges) == [2, 1] && boundary.totalEdges == 3)
        near(boundary.series.readings[0].lastEdge, 5)
        precondition(boundary.series.latest?.status == .insufficient)
        var burst = [Double](repeating: 0, count: 31)
        for i in [4, 10, 11, 12, 13, 14, 20, 21, 22, 23, 24, 30] { burst[i] = 1 }
        let clean = try CounterReport(burst[...], intervalS: dt, settings: .init(minimumPulseSamples: 2))
        near(clean.series.latest?.value, 100000)
        precondition(clean.rejectedPulses == 1 && clean.totalEdges == 2 && !clean.warnings.isEmpty)
        let split = try CounterReport(burst[...], intervalS: dt, settings: .init(mode: .totalize,
                                      gate: .init(samples: 5), minimumPulseSamples: 2), limit: 6)
        precondition(split.series.readings.map(\.edges) == [0, 1, 0, 1, 0, 0])
        let chattering = [-2.0, -0.1, 0.05, -0.08, 0.08, 2, 1.5, -2]
        let held = try CounterReport(chattering[...], intervalS: dt, settings: .init(threshold: 0, hysteresis: 0.2))
        near(held.series.latest?.firstEdge, 3.5)
        precondition(held.totalEdges == 1)
        let flat = try CounterReport([1.0, 1.0, 1.0][...], intervalS: dt)
        precondition(flat.totalEdges == 0 && flat.series.latest?.status == .noSignal && flat.series.latest?.value == nil)
        let offScale = try counter(.init(mode: .totalize, threshold: 3))
        near(offScale.series.latest?.value, 0)
        precondition(!offScale.level.inRange && offScale.totalEdges == 0)
        let missingRef = try counter(.init(mode: .interval, other: "B0", otherThreshold: 12))
        precondition(missingRef.series.latest?.status == .noReference)
        let one = try CounterReport([0.0][...], intervalS: nil)
        precondition(one.series.plan.total == 0 && one.series.latest == nil)
        reject(try CounterReport([][...], intervalS: dt))
        reject(try CounterReport(a[...], other: b[1...], intervalS: dt, settings: .init(mode: .ratio, other: "A1")))
        reject(try counter(.init(mode: .rpm), dt: nil))
        reject(try counter(.init(nominalHz: 3), dt: nil))
        for settings: CounterSettings in [.init(mode: .interval), .init(mode: .ratio), .init(other: "A1"),
                .init(mode: .totalize, method: .direct), .init(mode: .rpm, pulsesPerRevolution: 0),
                .init(pulsesPerRevolution: 1), .init(tolerancePPM: 10), .init(mode: .deviation),
                .init(minimumPulseSamples: -1), .init(nominalHz: 1e6), .init(nominalHz: 1, tolerancePPM: -1),
                .init(hysteresis: -.infinity), .init(threshold: .nan), .init(gate: .init(samples: 2_000_000))] {
            reject(try counter(settings))
        }
        if CommandLine.arguments.contains("--large") {
            let seq = (0..<2_000_000).map { $0.isMultiple(of: 2) ? 0.0 : 1.0 }
            let crowded = try CounterReport(seq[...], intervalS: dt, settings: .init(gate: .init(samples: 100)),
                                            offset: 19996, limit: 3, bins: 128)
            precondition(crowded.totalEdges == 999950 && crowded.series.plan.total == 19999)
            precondition(crowded.series.next == nil && crowded.series.readings.count == 3 && !crowded.warnings.isEmpty)
            near(crowded.series.latest?.value, 500000)
        }
        print("Counter: reciprocal and direct rates, totalize, width, jitter, RPM, ppm, ratio, delay and gate boundaries passed")
    }
}
