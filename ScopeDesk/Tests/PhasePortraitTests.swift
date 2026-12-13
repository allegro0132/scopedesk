import Foundation

@main
struct PhasePortraitTests {
    static func check(_ condition: @autoclosure () throws -> Bool, _ note: String = "", line: UInt = #line) throws {
        if try !condition() { throw ScopeError("PhasePortraitTests.swift:\(line) \(note)") }
    }

    static func rejects(_ x: [Double], _ y: [Double], side: Int = 384) throws {
        do { _ = try PhasePortrait(x: x[...], y: y[...], side: side) }
        catch is ScopeError { return }
        throw ScopeError("Invalid XY input accepted")
    }

    static func wave(_ n: Int, period: Double, phase: Double = 0,
                     amplitude: Double = 1, offset: Double = 0) -> [Double] {
        let start = phase * .pi / 180
        return (0..<n).map { offset + amplitude * sin(start + Double($0) * 2 * .pi / period) }
    }

    static func density() throws {
        let x: [Double] = [.nan, 0, 50, 100, 50, .infinity]
        let y: [Double] = [0, 0, -99, 100, 50, 0, 50]
        let picture = try PhasePortrait(x: x[1..<5], y: y[3...], side: 10)
        try check(picture.count == 4 && picture.side == 10 && picture.density.count == 100)
        try check(picture.occupiedBins == 3 && picture.maxDensity == 2)
        try check(picture.density[90] == 1 && picture.density[55] == 2 && picture.density[9] == 1)
        try check(picture.correlation == -1 && picture.phaseDegrees == nil)
        let fixed = try PhasePortrait(x: [7, 7, 7], y: [-1, 0, 1], side: 10)
        try check(fixed.density[5] == 1 && fixed.density[55] == 1 && fixed.density[95] == 1)
        try check(fixed.correlation == nil && fixed.phaseDegrees == nil && fixed.periodSamples == nil)
        let point = try PhasePortrait(x: [1], y: [2], side: 2)
        try check(point.density == [0, 0, 0, 1] && point.phaseFitR2 == nil)
        let tiny = Double.leastNonzeroMagnitude
        let zero = try PhasePortrait(x: [0, tiny, 2 * tiny], y: [0, 1, 2], side: 5)
        try check(zero.density[0] == 1 && zero.density[12] == 1 && zero.density[24] == 1)
        try check(zero.correlation == 1)
        let huge = try PhasePortrait(x: [1e15, 1e15 + 1, 1e15 + 2], y: [0, 3, 0])
        try check(huge.correlation == 0 && huge.side == 384)
        for side in [Int.min, 0, 1, 1025, Int.max] { try rejects([0], [0], side: side) }
        try rejects([], [])
        try rejects([1], [1, 2])
        try rejects([1, .nan], [1, 2])
        try rejects([1, 2], [1, .infinity])
        try rejects([1e300], [0])
    }

    static func checkTone(_ period: Double, _ n: Int, _ start: Double, _ delta: Double,
                          scale: Double = 1, offset: Double = 0, tolerance: Double = 1e-6) throws {
        let x = wave(n, period: period, phase: start, amplitude: scale, offset: offset)
        let y = wave(n, period: period, phase: start + delta, amplitude: 0.7 * scale, offset: -offset)
        let result = try PhasePortrait(x: x[...], y: y[...], side: 48)
        let angle = result.phaseDegrees ?? .infinity
        let distance = abs(angle - delta)
        try check(min(distance, abs(distance - 360)) < tolerance,
                  "T=\(period) n=\(n) start=\(start) delta=\(delta) phase=\(angle)")
        try check(abs((result.periodSamples ?? 0) / period - 1) < tolerance)
        try check((result.phaseFitR2 ?? 0) > 0.99999 && result.density.reduce(0, +) == UInt32(n))
    }

    static func phase() throws {
        try checkTone(1_000, 8_192, 0, 60)
        try checkTone(8, 24, 10, 92)
        try checkTone(27.5, 83, 30, -120)
        try checkTone(103.37, 1_156, -150, 177, scale: 1e-220)
        try checkTone(103.37, 1_156, 178, -177, scale: 1e100, offset: 1e104)
        try checkTone(100, 1_000, 89, 10, scale: 1, offset: 1e12, tolerance: 0.005)
        for delta in [-180.0, -135.0, -90.0, -1.0, 0.0, 60.0, 90.0, 180.0] {
            try checkTone(16, 1_024, 21, delta, offset: 9)
        }
        let x = wave(1024, period: 64)
        let y = wave(1024, period: 64, phase: 60)
        let p = try PhasePortrait(x: x[...], y: y[...])
        let reverse = try PhasePortrait(x: y[...], y: x[...])
        try check(abs((p.correlation ?? 0) - 0.5) < 1e-12)
        try check(abs((p.phaseDegrees ?? 0) - 60) < 1e-9 && abs((reverse.phaseDegrees ?? 0) + 60) < 1e-9)
        let jitter = y.enumerated().map { $0.element + 0.005 * sin(Double($0.offset) * 0.71) }
        let noisy = try PhasePortrait(x: x[...], y: jitter[...])
        try check(abs((noisy.phaseDegrees ?? 0) - 60) < 0.1)
    }

    static func unavailable() throws {
        let x = wave(8_192, period: 1000)
        func noPhase(_ a: [Double], _ b: [Double], line: UInt = #line) throws {
            let p = try PhasePortrait(x: a[...], y: b[...])
            try check(p.phaseDegrees == nil && p.phaseFitR2 == nil && p.periodSamples == nil, line: line)
            try check(p.density.reduce(0, +) == UInt32(a.count), line: line)
        }
        try noPhase(x, Array(repeating: 0, count: x.count))
        try noPhase(x, wave(x.count, period: 500))
        try noPhase(x, wave(x.count, period: 999))
        try noPhase(x, wave(x.count, period: 999.95))
        try noPhase(x, x.map { $0 > 0 ? 1 : -1 })
        try noPhase(x, x.map { asin($0) })
        try noPhase(x, x.enumerated().map { $0.element + 0.13 * sin(Double($0.offset) * .pi / 250) })
        try noPhase(x, x.enumerated().map { $0.offset < 6100 ? $0.element : -$0.element })
        try noPhase(Array(x.prefix(2_999)), Array(x.prefix(2_999)))
        try noPhase(wave(128, period: 4), wave(128, period: 4, phase: 90))
        try noPhase([1, 2, 3, 4], [2, 4, 6, 8])
    }

    static func stress(_ extended: Bool) throws {
        let n = 2_000_000
        var flat = [Double](repeating: 0, count: n)
        flat[n - 1] = 1
        let last = try PhasePortrait(x: flat[...], y: flat[...], side: 10)
        try check(last.count == n && last.maxDensity == UInt32(n - 1))
        try check(last.density[99] == 1 && last.occupiedBins == 2 && last.phaseDegrees == nil)
        guard extended else { return }
        try checkTone(10.3, n, 23, 58)
        try checkTone(500_000.5, n, -120, -137)
        for i in 0..<512 {
            let period = 8 + Double((i * 379) % 11_111) / 83
            let count = Int((period * (3.0 + Double(i % 23) * 0.7)).rounded(.up))
            try checkTone(period, count, Double(i % 359) - 180, Double((i * 11) % 359) - 180)
        }
    }

    static func main() throws {
        try density()
        try phase()
        try unavailable()
        try stress(CommandLine.arguments.contains("--extended"))
        print("XY full-range density, correlation, signed phase and fit rejection passed")
    }
}
