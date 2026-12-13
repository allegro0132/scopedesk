import Darwin
import Foundation

private struct RFNoise {
    private var state: UInt64 = 0x241180cb1c7255a1
    mutating func draw() -> Double {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        return Double(state >> 11) / 4_503_599_627_370_496 - 1
    }
}

@main
enum RFSpectrumTests {
    static func main() throws {
        try referenceDFT()
        try tones()
        try bands()
        try waterfall()
        try trend()
        try noiseAndResolution()
        try stability()
        try invalidInputs()
        if CommandLine.arguments.contains("--large") { try large() }
        print("RFSpectrumTests passed")
    }

    static func close(_ actual: Double, _ expected: Double, _ tolerance: Double = 2e-12,
                      line: UInt = #line) {
        precondition(actual.isFinite && abs(actual - expected) <= tolerance,
                     "line \(line): \(actual) vs \(expected) ± \(tolerance)")
    }

    static func reject<T>(_ action: () throws -> T) throws {
        do { _ = try action(); preconditionFailure("invalid setting accepted") }
        catch is ScopeError { }
    }

    // A small O(N²) oracle uses independent window definitions, signed DFT
    // indices and a time-domain energy calculation for every segment.
    static func referenceDFT() throws {
        var noise = RFNoise()
        let input = (0..<200).map { _ in noise.draw() + 0.375 }
        let i = input[7..<154], q = input[19..<166], n = 32
        for window in FFTWindow.allCases {
            let weights = (0..<n).map { j -> Double in
                let a = sin(.pi * Double(j) / Double(n)), t = a * a
                switch window {
                case .rectangular: return 1
                case .hann: return t
                case .hamming: return 0.08 + 0.92 * t
                case .blackman: return 0.36 * t + 0.64 * t * t
                }
            }
            let energy = weights.map { $0 * $0 }.reduce(0, +)
            for complex in [false, true] {
                for ac in [false, true] {
                    let config = RFSettings(fftSize: n, window: window, overlap: 0.375, removeDC: ac)
                    let report = try RFReport(i, quadrature: complex ? q : nil, unit: "A",
                                              intervalS: 1 / 8192, settings: config)
                    let bins = complex ? n : n / 2 + 1
                    precondition(report.sampleCount == 147 && report.binCount == bins)
                    precondition(report.samplesUsed == 132 && report.segmentCount == 6 && report.hopSamples == 20)
                    var parseval = 0.0, powers = [[Double]]()
                    for start in stride(from: 0, through: 100, by: 20) {
                        let x = Array(i.dropFirst(start).prefix(n))
                        let y = Array(q.dropFirst(start).prefix(n))
                        let mx = ac ? x.reduce(0, +) / Double(n) : 0
                        let my = ac ? y.reduce(0, +) / Double(n) : 0
                        let u = (0..<n).map { (x[$0] - mx) * weights[$0] }
                        let v = (0..<n).map { complex ? (y[$0] - my) * weights[$0] : 0 }
                        for j in 0..<n { parseval += (u[j] * u[j] + v[j] * v[j]) * (complex ? 0.5 : 1) }
                        var frame = [Double]()
                        for b in 0..<bins {
                            let k = complex ? b - n / 2 : b
                            var re = 0.0, im = 0.0
                            for j in 0..<n {
                                let phi = 2 * Double.pi * Double(k * j) / Double(n)
                                re += u[j] * cos(phi) + v[j] * sin(phi)
                                im += v[j] * cos(phi) - u[j] * sin(phi)
                            }
                            let factor = complex ? 0.5 : (k == 0 || k == n / 2 ? 1.0 : 2.0)
                            frame.append(factor * (re * re + im * im) / (Double(n) * energy))
                        }
                        powers.append(frame)
                    }
                    close(report.totalPower, parseval / (6 * energy))
                    close(report.band.power, report.totalPower)
                    close(report.trend.mean, report.band.power)
                    var gated = config
                    gated.lowHz = complex ? -3 * 256 : 2 * 256
                    gated.highHz = 5.25 * 256
                    gated.waterfallRows = 0
                    let restricted = try RFReport(i, quadrature: complex ? q : nil, unit: "A",
                                                  intervalS: 1 / 8192, settings: gated)
                    let gate = complex ? 13...21 : 2...5
                    for row in powers.indices {
                        close(report.trend.power[row], powers[row].reduce(0, +))
                        close(restricted.trend.power[row], powers[row][gate].reduce(0, +))
                        precondition(restricted.trend.sampleRange(row) == (row * 20)..<(row * 20 + n))
                        close(restricted.trend.timeS(row), (Double(row * 20) + 15.5) / 8192)
                    }
                    close(restricted.trend.mean, restricted.band.power)
                    for k in 0..<bins {
                        let series = powers.map { $0[k] }
                        close(report.meanPower[k], series.reduce(0, +) / 6)
                        close(report.minPower[k], series.min()!)
                        close(report.maxPower[k], series.max()!)
                        precondition(report.nearestBin(report.frequencyHz(k)) == k)
                        for row in 0..<6 { close(report.waterfall.power[row * bins + k], series[row]) }
                    }
                    precondition(report.band.dBm == nil && report.peak?.dBm == nil)
                }
            }
        }
    }

    static func tones() throws {
        let n = 1024, dt = 1.0 / 48_000
        let x = (0..<n).map { 1.25 * cos(2 * Double.pi * Double($0) / 16) }
        for (window, bandwidth) in [(FFTWindow.rectangular, 1.0), (.hann, 1.5),
                                    (.hamming, 1.3628257887517148), (.blackman, 1.726757369614512)] {
            let config = RFSettings(fftSize: n, window: window, impedanceOhms: 50)
            let r = try RFReport(x[...], unit: "V", intervalS: dt, settings: config)
            close(r.binHz, 46.875)
            close(r.enbwBins, bandwidth)
            close(r.rbwHz, bandwidth * r.binHz)
            close(r.totalPower, 1.25 * 1.25 / 2)
            precondition(r.peak?.bin == 64 && r.peaks.count == 1)
            let p = r.peak!
            close(p.frequencyHz, 3000)
            close(p.power * bandwidth, r.totalPower)
            close(p.psd * r.binHz, p.power)
            close(p.tonePower, r.totalPower)
            close(p.toneRMS, 1.25 / sqrt(2))
            close(p.toneDBm!, 10 * log10(r.totalPower / 0.05))
            close(r.dBm(1)!, 13.010299956639813)
            precondition(r.dBm(0) == nil && r.dBm(-1) == nil)
            for nyquist in [false, true] {
                let edge = (0..<n).map { nyquist && $0 % 2 == 1 ? -1.0 : 1.0 }
                let e = try RFReport(edge[...], unit: "V", intervalS: dt, settings: config)
                precondition(e.peak?.bin == (nyquist ? n / 2 : 0))
                close(e.totalPower, 1)
                close(e.peak!.tonePower, 1)
                let bin = nyquist ? n / 2 - 1 : 1
                let cycle = 2 * Double.pi * Double(bin) / Double(n)
                let near = (0..<n).map { cos(cycle * Double($0)) }
                let p = try RFReport(near[...], unit: "V", intervalS: dt, settings: config)
                precondition(p.peak?.bin == bin)
                if window != .blackman { close(p.peak!.toneDBm!, 10) }
            }
        }
        let phi = (0..<n).map { 2 * Double.pi * Double($0) / Double(n) }
        let i = phi.map { cos(73 * $0) + 0.25 * cos(110 * $0) }
        let q = phi.map { sin(73 * $0) - 0.25 * sin(110 * $0) }
        let r = try RFReport(i[...], quadrature: q[...], unit: "V", intervalS: dt,
                             settings: RFSettings(fftSize: n, window: .rectangular))
        close(r.minHz, -24_000)
        close(r.maxHz, 24_000 - r.binHz)
        close(r.totalPower, 0.53125)
        precondition(r.peaks.map(\.bin) == [n / 2 + 73, n / 2 - 110])
        close(r.peaks[0].power, 0.5)
        close(r.peaks[1].power, 0.03125)
        close(r.peaks[1].frequencyHz, -110 * r.binHz)
        precondition(r.dBm(r.totalPower) == nil && r.nearestBin(24_000) == n - 1 && r.nearestBin(-25_000) == 0)
        let negative = try r.integrate(lowHz: -24_000, highHz: 0)
        close(negative.power, 0.03125)
    }

    static func bands() throws {
        let time = (0..<1024).map { 2 * Double.pi * Double($0) / 1024 }
        let x = time.map { cos(200 * $0) + 0.1 * cos(160 * $0) + 0.01 * cos(240 * $0) }
        var s = RFSettings(fftSize: 1024, window: .rectangular, impedanceOhms: 50, peakCount: 0,
                           channelCenterHz: 200, channelWidthHz: 40)
        let r = try RFReport(x[...], unit: "V", intervalS: 1 / 1024, settings: s)
        precondition(r.peaks.isEmpty && r.peak?.frequencyHz == 200)
        let ch = r.channel!
        precondition(ch.main.firstBin == 180 && ch.main.lastBin == 219)
        precondition(ch.lower?.lastBin == 179 && ch.upper?.firstBin == 220)
        close(ch.main.power, 0.5)
        close(ch.lowerDBc!, -20, 1e-10)
        close(ch.upperDBc!, -40, 1e-10)
        close(r.occupied!.widthHz, 40)
        close(r.occupied!.lowHz, 160)
        close(r.occupied!.highHz, 200)
        let restricted = try r.integrate(lowHz: 160, highHz: 200)
        close(restricted.power, 0.505)
        let single = try r.integrate(lowHz: 160, highHz: 160)
        close(single.power, 0.005)
        s.lowHz = 220
        s.highHz = 250
        s.channelCenterHz = 20
        let selected = try RFReport(x[...], unit: "V", intervalS: 1 / 1024, settings: s)
        precondition(selected.channel?.lower == nil && selected.channel?.upper != nil)
        precondition(selected.peak?.bin == 240 && selected.occupied?.widthHz == 0)
        close(selected.band.power, 0.00005)
        close(selected.totalPower, r.totalPower)
        try reject { try r.integrate(lowHz: 0.25, highHz: 0.75) }
        try reject { try r.integrate(lowHz: -1, highHz: 0) }
        try reject { try r.integrate(lowHz: 513, highHz: 513) }
    }

    static func waterfall() throws {
        let bins = [1, 4, 9, 14, 19, 25, 31]
        var x = [Double]()
        for (frame, bin) in bins.enumerated() {
            for j in 0..<64 { x.append(Double(frame + 1) * sin(Double(j * bin) * .pi / 32)) }
        }
        var config = RFSettings(fftSize: 64, window: .rectangular, overlap: 0, waterfallRows: 3, waterfallColumns: 5)
        let r = try RFReport(x[...], unit: "V", intervalS: 1 / 6400, settings: config)
        let grid = r.waterfall
        precondition(grid.rows == 3 && grid.columns == 5 && grid.power.count == 15)
        precondition((0..<3).flatMap { Array(grid.segmentRange($0)) } == Array(0..<7))
        precondition((0..<5).flatMap { Array(grid.binRange($0)) } == Array(0..<33))
        precondition(grid.sampleRange(2) == 256..<448)
        close(grid.timeS(2), 351.5 / 6400)
        for row in 0..<3 {
            for col in 0..<5 {
                var reference = 0.0
                for frame in grid.segmentRange(row) where grid.binRange(col).contains(bins[frame]) {
                    reference = max(reference, Double((frame + 1) * (frame + 1)) / 2)
                }
                close(grid.power[row * 5 + col], reference)
            }
        }
        let json = try JSONEncoder().encode(r)
        let o = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        let metadata = o["waterfall"] as! [String: Any]
        precondition(o["maxPower"] == nil && o["minPower"] == nil && o["meanPower"] == nil)
        precondition(metadata["power"] == nil && metadata["rows"] as? Int == 3)
        config.overlap = 0.5
        config.waterfallRows = 128
        let shared = try RFReport(x[...], unit: "V", intervalS: 1 / 6400, settings: config)
        precondition(shared.waterfall.sampleRange(0) == 0..<64 && shared.waterfall.sampleRange(1) == 32..<96)
        config.waterfallRows = 0
        let empty = try RFReport(x[...], unit: "V", intervalS: 1 / 6400, settings: config)
        precondition(empty.waterfall.power.isEmpty && empty.waterfall.rows == 0 && empty.waterfall.columns == 0)
        precondition(empty.waterfall.binRange(0).isEmpty && empty.waterfall.sampleRange(0).isEmpty)
        precondition(empty.meanPower == shared.meanPower)
        precondition(empty.trend.power == shared.trend.power)
    }

    static func trend() throws {
        // Amplitude-gated 16 Hz carrier with strong out-of-band DC and
        // Nyquist components, a nonzero slice start and an incomplete tail.
        let amplitudes = [0.0, 2, 1, 2, 0, 0.5]
        var signal = [91.0, -91.0]
        for a in amplitudes {
            for _ in 0..<16 { signal.append(contentsOf: [13 + a, 7, 13 - a, 7]) }
        }
        signal.append(contentsOf: Array(repeating: 1e4, count: 63))
        let settings = RFSettings(fftSize: 64, window: .rectangular, overlap: 0, impedanceOhms: 50,
                                  lowHz: 16, highHz: 16, waterfallRows: 1, waterfallColumns: 1)
        let r = try RFReport(signal.dropFirst(2), unit: "V", intervalS: 1 / 64, settings: settings)
        let t = r.trend
        precondition(r.samplesUsed == 384 && r.waterfall.power == [100])
        precondition(t.count == 6 && t.power == [0, 2, 0.5, 2, 0, 0.125])
        precondition(t.lowIndex == 0 && t.highIndex == 1)
        precondition(t.first == 0 && t.last == 0.125 && t.minimum == 0 && t.maximum == 2)
        close(t.mean, 4.625 / 6)
        close(t.paprDB!, 10 * log10(12 / 4.625))
        close(r.dBm(t.maximum)! - r.dBm(t.mean)!, t.paprDB!)
        precondition(t.sampleRange(5) == 320..<384)
        close(t.timeS(5), 351.5 / 64)
        for bad in [Int.min, -1, t.count, Int.max] {
            precondition(t.sampleRange(bad).isEmpty && t.timeS(bad) == 0)
        }
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(r)) as! [String: Any]
        let info = object["trend"] as! [String: Any]
        precondition(info["power"] == nil && info["count"] as? Int == 6 && info["highIndex"] as? Int == 1)
        close(info["paprDB"] as! Double, t.paprDB!)
        let short = try RFReport(signal[2..<19], unit: "V", intervalS: 1 / 64, settings: settings)
        precondition(short.fftSize == 16 && short.trend.sampleRange(0) == 0..<16)
        precondition(short.trend.power == [0] && short.trend.paprDB == nil)
        close(short.trend.timeS(0), 7.5 / 64)
    }

    static func noiseAndResolution() throws {
        var random = RFNoise()
        let x = (0..<131_072).map { _ in random.draw() }
        var s = RFSettings(fftSize: 16, rbwHz: 12)
        let r = try RFReport(x[...], unit: "FS", intervalS: 1 / 16_384, settings: s)
        precondition(r.fftSize == 2048 && r.binHz == 8 && r.rbwHz == 12 && r.segmentCount == 127)
        close(r.totalPower, 1.0 / 3, 0.005)
        let density = r.meanPower[1...1023].reduce(0, +) / (1023 * r.binHz)
        close(density, 2 / 3.0 / r.sampleRateHz, 0.000001)
        s.rbwHz = 11.99
        let finer = try RFReport(x[...], unit: "FS", intervalS: 1 / 16_384, settings: s)
        precondition(finer.fftSize == 4096 && finer.rbwHz == 6)
        s.rbwHz = 0.1
        let limited = try RFReport(x.prefix(137), unit: "FS", intervalS: 1 / 16_384, settings: s)
        precondition(limited.fftSize == 128 && limited.samplesUsed == 128 && limited.rbwHz == 192)
        precondition(limited.warnings.contains { $0.contains("RBW") })
        let short = try RFReport(x.prefix(31), unit: "FS", intervalS: 1 / 16_384)
        precondition(short.fftSize == 16 && short.segmentCount == 2 && short.samplesUsed == 24)
    }

    static func stability() throws {
        let silence = Array(repeating: 0.0, count: 64)
        var s = RFSettings(fftSize: 16, window: .rectangular, impedanceOhms: 50,
                           channelCenterHz: 64, channelWidthHz: 64)
        let z = try RFReport(silence[...], unit: "V", intervalS: 1 / 1024, settings: s)
        precondition(z.totalPower == 0 && z.occupied == nil && z.peak == nil && z.band.dBm == nil)
        precondition(z.channel?.upperDBc == nil && z.clippedSamples == nil)
        precondition(z.trend.mean == 0 && z.trend.paprDB == nil && z.trend.lowIndex == 0 && z.trend.highIndex == 0)
        let high = ScopeDSP.magnitudeLimit(16) * 0.98
        for value in [high, 1e-145] {
            let x = Array(repeating: value, count: 16)
            let r = try RFReport(x[...], unit: "V", intervalS: 1 / 1024, settings: s)
            close(r.totalPower / (value * value), 1)
            precondition(r.trend.count == 1 && r.trend.paprDB == 0)
            close(r.trend.mean / (value * value), 1)
            _ = try JSONEncoder().encode(r)
        }
        let base = 1e14
        let ripple = (0..<64).map { $0 % 2 == 0 ? base : base.nextUp }
        s.removeDC = true
        s.fullScale = base.nextUp
        let a = try RFReport(ripple[...], unit: "V", intervalS: 1 / 1024, settings: s)
        close(a.totalPower, base.ulp * base.ulp / 4)
        precondition(a.clippedSamples == 32 && a.peak?.bin == 8)
        var other = ripple
        other[0] = base.nextUp
        let two = try RFReport(ripple[...], quadrature: other[...], unit: "V", intervalS: 1 / 1024, settings: s)
        precondition(two.clippedSamples == 33)
    }

    static func invalidInputs() throws {
        let x = Array(repeating: 1.0, count: 64)
        for s in [RFSettings(fftSize: 17), RFSettings(fftSize: 524_288), RFSettings(rbwHz: 0),
                  RFSettings(overlap: .nan), RFSettings(overlap: 0.9), RFSettings(impedanceOhms: -50),
                  RFSettings(peakCount: 65), RFSettings(lowHz: .nan), RFSettings(highHz: 513),
                  RFSettings(occupiedPercent: 100), RFSettings(channelCenterHz: 10),
                  RFSettings(channelCenterHz: 50, channelWidthHz: 20, channelSpacingHz: 10),
                  RFSettings(channelCenterHz: 0, channelWidthHz: 100), RFSettings(waterfallRows: -1),
                  RFSettings(waterfallColumns: 2049), RFSettings(fullScale: 0)] {
            try reject { try RFReport(x[...], unit: "V", intervalS: 1 / 1024, settings: s) }
        }
        try reject { try RFReport(x[...], unit: "A", intervalS: 1, settings: RFSettings(impedanceOhms: 50)) }
        try reject { try RFReport(x.prefix(15), unit: "V", intervalS: 1) }
        try reject { try RFReport(x[...], quadrature: x.dropFirst(), unit: "V", intervalS: 1) }
        try reject { try RFReport(x[...], unit: "V", intervalS: 0) }
        try reject { try RFReport(x[...], unit: "V", intervalS: .infinity) }
        var invalid = x
        invalid[63] = .nan
        try reject { try RFReport(invalid[...], unit: "V", intervalS: 1) }
        try reject { try RFReport(x[...], quadrature: invalid[...], unit: "V", intervalS: 1) }
    }

    static func large() throws {
        let count = Waveform.maxSamples
        let carrier = (0..<32).map { 2 * Double.pi * Double($0) / 32 }
        let re = carrier.map { cos($0) }, im = carrier.map { sin($0) }
        let x = (0..<count).map { re[$0 % 32] }, y = (0..<count).map { im[$0 % 32] }
        let start = Date()
        let s = RFSettings(fftSize: 1024, overlap: 0.875, removeDC: true, waterfallRows: 512, waterfallColumns: 2048)
        let r = try RFReport(x[...], quadrature: y[...], unit: "V", intervalS: 1 / 32_000_000, settings: s)
        close(r.totalPower, 0.5)
        precondition(r.peak!.frequencyHz == 1_000_000 && r.segmentCount == 15_618)
        precondition(r.waterfall.power.count == 512 * 1024 && r.waterfall.sampleRange(511).upperBound == r.samplesUsed)
        precondition(r.trend.count == r.segmentCount && r.trend.sampleRange(r.segmentCount - 1).upperBound == r.samplesUsed)
        close(r.trend.mean, 0.5)
        let full = RFSettings(fftSize: 262_144, waterfallRows: 512, waterfallColumns: 2048)
        let largest = try RFReport(x[...], unit: "V", intervalS: 1 / 32_000_000, settings: full)
        close(largest.totalPower, 0.5)
        precondition(largest.binCount == 131_073 && largest.waterfall.columns == 2048)
        let serialized = try JSONEncoder().encode(largest)
        precondition(serialized.count < 16_384)
        let short = RFSettings(fftSize: 16, window: .rectangular, overlap: 0.875, waterfallRows: 0)
        let many = try RFReport(x[...], unit: "V", intervalS: 1 / 32_000_000, settings: short)
        precondition(many.segmentCount == 999_993 && many.waterfall.power.isEmpty)
        precondition(many.trend.count == 999_993 && many.trend.power.count == many.segmentCount)
        precondition(many.trend.sampleRange(999_992) == (count - 16)..<count)
        close(many.trend.timeS(999_992), (Double(count) - 8.5) / 32_000_000)
        close(many.trend.minimum, 0.5)
        close(many.trend.maximum, 0.5)
        close(many.trend.mean, many.band.power)
        close(many.trend.paprDB!, 0)
        let compact = try JSONEncoder().encode(many)
        precondition(compact.count < 16_384)
        close(many.totalPower, 0.5)
        var usage = rusage()
        if getrusage(RUSAGE_SELF, &usage) == 0 { print("Peak RSS \(usage.ru_maxrss) B") }
        print("2M real + IQ, \(r.segmentCount) IQ segments, \(many.segmentCount) short segments, " +
              "\(serialized.count) B JSON, \(Date().timeIntervalSince(start)) s")
    }
}
