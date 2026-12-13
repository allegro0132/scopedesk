import Foundation

@main enum DDCTests {
    private static func check(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                              line: UInt = #line) throws {
        if try !condition() { throw ScopeError("DDCTests.swift:\(line) \(message())") }
    }

    private static func record(_ i: [Double], _ q: [Double]? = nil, hz: Double? = 1e6, first: Int = 0,
                               start: Double = 0, unit: String = "V", center: String? = nil) throws -> ScopeFrame {
        var columns = ["A0": i]
        columns["A1"] = q
        var details = [String: String]()
        details["centerHz"] = center
        return try ScopeFrame(channels: q == nil ? ["A0"] : ["A0", "A1"], values: columns, unit: unit,
                              startS: hz == nil ? nil : start, intervalS: hz.map { 1 / $0 },
                              source: "fixture", first: first,
                              metadata: .init(format: "sigmf", origin: "file", record: 2, records: 4,
                                              totalSamples: first + i.count + 511, details: details))
    }

    private static func convert(_ input: ScopeFrame, _ settings: DDCSettings,
                                range: Range<Int>? = nil) throws -> DDCResult {
        let gate = range ?? 0..<input.count
        let i = input.channels[0], q = input.channels.dropFirst().first
        let result = try DDCResult(frame: input, range: gate, channel: i, quadrature: q, settings: settings)
        let preview = try DDCPlan(frame: input, range: gate, channel: i, quadrature: q, settings: settings)
        let output = result.frame
        try check(preview.outputCount == output.count && preview.outputFirst == output.first)
        try check(preview.outputStartS == output.startS && preview.outputIntervalS == output.intervalS)
        try check(preview.trimLeft + (output.count - 1) * settings.decimation + 1 + preview.trimRight == gate.count)
        try check(preview.sourceFirst == output.first * preview.sourceStride)
        let map = try output.ddcMapping()
        try check(map?.inputFirst == preview.inputFirst && map?.sourceDelaySamples == preview.sourceDelaySamples)
        return result
    }

    /// Compare against the analytic complex tone at each reported, compensated time.
    private static func tone(_ result: DDCResult, hz: Double, phase: Double, amplitude: Double = 1,
                             tolerance: Double = 3e-5, line: UInt = #line) throws {
        let f = result.frame, real = f.values["I"]!, imag = f.values["Q"]!
        var error = 0.0
        for k in real.indices {
            let angle = 2 * Double.pi * hz * (f.startS! + Double(k) * f.intervalS!) + phase
            let delta = hypot(real[k] - amplitude * cos(angle), imag[k] - amplitude * sin(angle))
            error = max(error, delta)
        }
        try check(error <= tolerance, "tone error \(error)", line: line)
    }

    private static func real() throws {
        let fs = 4e6, start = -0.01235, lo = 1e6, delta = -17_525.125
        let settings = DDCSettings(centerHz: lo, bandwidthHz: 300e3, decimation: 4, phaseDegrees: 37)
        let samples = (0..<25_631).map { i -> Double in
            let t = start + Double(i) / fs
            let carrier = 1.3 * cos(2 * .pi * (lo + delta) * t + 0.8)
            // Both a DC offset and a blocker that would alias to the tone.
            let blocker = 0.8 * cos(2 * .pi * (-delta) * t)
            return 0.3 + carrier + blocker
        }
        let input = try record(samples, hz: fs, first: 923, start: start)
        let gate = 71..<24_187
        let result = try convert(input, settings, range: gate)
        let out = result.frame
        try check(out.channels == ["I","Q"] && out.unit == "V" && out.metadata.format == "ddc")
        try check(out.metadata.record == 2 && out.metadata.records == 4 && out.metadata.origin == "file")
        try check(result.outputRateHz == 1e6 && result.bandwidthHz == 300e3 && result.stopbandHz == 500e3)
        try check(result.filterTaps == 79 && result.delaySamples == 39 && result.sourceStride == 4)
        try check(result.inputFirst == 113 && result.sourceFirst == 1036 && out.first == 259)
        try check(result.plan.outputCount == 6009 && result.plan.trimLeft == 42 && result.plan.trimRight == 41)
        try check(out.startS == start + Double(result.inputFirst) * input.intervalS!)
        try check(result.trimLeft >= 39 && result.trimRight >= 39 && result.trimLeft < 43 && result.trimRight < 43)
        try check(result.trimLeft + 1 + (out.count - 1) * 4 + result.trimRight == gate.count)
        try check(out.metadata.details["inputSourceFirst"] == "1036" && out.metadata.details["inputStride"] == "4")
        try tone(result, hz: delta, phase: 0.8 - 37 * .pi / 180, amplitude: 1.3)
        let conjugate = try convert(input, .init(centerHz: -lo, bandwidthHz: 300e3, decimation: 4))
        try tone(conjugate, hz: -delta, phase: -0.8, amplitude: 1.3)
        let encoded = try JSONEncoder().encode(settings)
        try check(try JSONDecoder().decode(DDCSettings.self, from: encoded) == settings)
        // No samples outside the gate are used, even for the edge outputs.
        var changed = samples
        changed[gate.lowerBound - 1] = 1e30
        changed[gate.upperBound] = -1e30
        let other = try convert(record(changed, hz: fs, first: 923, start: start), settings, range: gate)
        try check(other.frame.values == out.values)
    }

    private static func complexAndGrid() throws {
        let fs = 2.4e6, start = 0.0324, lo = -200_087.125, delta = -25_123.25
        let phases = (0..<36_718).map { 2 * Double.pi * (lo + delta) * (start + Double($0) / fs) - 1.1 }
        let input = try record(phases.map(cos), phases.map(sin), hz: fs, first: 107, start: start,
                               unit: "FS", center: "12500000")
        let setup = DDCSettings(centerHz: lo, bandwidthHz: 320_000, decimation: 5, phaseDegrees: 413)
        let all = try convert(input, setup)
        try check(all.centerHz == 12_500_000 + lo && all.frame.unit == "FS")
        try check(all.frame.metadata.details["centerHz"].flatMap(Double.init) == all.centerHz)
        try tone(all, hz: delta, phase: -1.1 - 53 * .pi / 180)
        let selected = try convert(input, setup, range: 437..<26_124)
        let sliced = try convert(input.slice(437..<26_124), setup)
        try check(selected.frame.first == sliced.frame.first && selected.frame.count == sliced.frame.count)
        let difference = selected.frame.first - all.frame.first
        for name in ["I", "Q"] {
            let full = all.frame.values[name]!, gate = selected.frame.values[name]!, page = sliced.frame.values[name]!
            var error = 0.0
            for i in gate.indices {
                error = max(error, abs(gate[i] - page[i]), abs(gate[i] - full[i + difference]))
            }
            try check(error < 2e-10, "overlap phase drift \(error)")
        }
        let second = DDCSettings(centerHz: -20_000, bandwidthHz: 100_000, decimation: 3, phaseDegrees: -33)
        let parent = try all.frame.slice(19..<(all.frame.count - 29))
        let fields = parent.metadata.details
        try check(fields["sourceFirst"] == String(all.sourceFirst + 19 * 5))
        try check(fields["inputFirst"] == String(all.inputFirst + 19 * 5))
        try check(fields["inputSourceFirst"] == String(parent.first * 5))
        try check(fields["rangeFirst"] == String(19 * 5) && fields["rangeCount"] == String(input.count - 48 * 5))
        let chain = try convert(parent, second, range: 41..<(parent.count - 17))
        let preview = chain.plan
        try check(preview.outputCount == 2363 && preview.filterTaps == 109 && preview.inputFirst == 95)
        try check(preview.trimLeft == 54 && preview.trimRight == 56 && preview.outputFirst == 52)
        try check(preview.sourceFirst == 780 && preview.sourceStride == 15 && preview.sourceDelaySamples == 371)
        try check(preview.inputRateHz == 480_000 && preview.outputRateHz == 160_000 && preview.stopbandHz == 80_000)
        try check(preview.totalPhaseDegrees == 20 && preview.centerHz == 12_279_912.875)
        try check(chain.sourceStride == 15 && chain.sourceFirst == chain.frame.first * 15)
        try check(chain.sourceFirst == (parent.first + chain.inputFirst) * 5)
        try check(chain.frame.metadata.details["inputStride"] == "3" && chain.centerHz == all.centerHz - 20_000)
        let radius = all.delaySamples + 5 * chain.delaySamples
        try check(chain.frame.metadata.details["sourceDelaySamples"] == String(radius))
        try check(chain.frame.metadata.details["totalPhaseDegrees"] == "20.0")
        let expectedTime = start + Double(chain.sourceFirst - input.first) / fs
        try check(abs(chain.frame.startS! - expectedTime) < 1e-14)
        try tone(chain, hz: delta + 20_000, phase: -1.1 - 20 * .pi / 180, tolerance: 4e-5)
        let nested = try chain.frame.slice(7..<920).slice(4..<513)
        let map = nested.metadata.details
        try check(map["sourceFirst"] == String(chain.sourceFirst + 11 * 15))
        try check(map["inputFirst"] == String(chain.inputFirst + 11 * 3))
        try check(map["inputSourceFirst"] == String((chain.frame.first + 11) * 3))
        try check(map["rangeFirst"] == String(41 + 11 * 3))
        try check(map["rangeCount"] == String(chain.trimLeft + (nested.count - 1) * 3 + 1 + chain.trimRight))
    }

    private static func absolutePhase() throws {
        // These two products are exact separately. Multiplying the sum by
        // the LO in a single Double loses the fractional phase completely.
        let epoch = Double(1 << 32), fraction = 1.0 / 1024, fs = 262_144.0, lo = 65_536.375
        let phase = (0..<5000).map { 2 * Double.pi * lo * Double($0) / fs }
        let input = try record(phase.map(cos), phase.map(sin), hz: fs, start: epoch + fraction)
        let ddc = try convert(input, .init(centerHz: lo, bandwidthHz: 40_000, decimation: 2))
        try tone(ddc, hz: 0, phase: -2 * .pi * (fraction * lo).remainder(dividingBy: 1), tolerance: 5e-11)
    }

    private static func epochAndSnapshot() throws {
        // 16 us added to this epoch rounds to 16.21246337890625 us. At
        // 125 kHz using just the rounded timestamp shifts phase by 9.56°.
        let epoch = Double(1 << 32), fs = 1e6, lo = 125_000.0
        let p = (0..<8192).map { 2 * Double.pi * lo * Double($0) / fs }
        let input = try record(p.map(cos), p.map(sin), hz: fs, start: epoch)
        let first = try convert(input, .init(bandwidthHz: 500_000))
        let setup = DDCSettings(centerHz: lo, bandwidthHz: 150_000)
        let gate = first.inputFirst..<input.count
        let direct = try convert(input, setup, range: gate)
        let sliced = try convert(input.slice(gate), setup)
        let chain = try convert(first.frame, setup)
        try check(sliced.sourceFirst == direct.sourceFirst)
        let correction = first.frame.metadata.startCorrection
        try check(correction != nil && correction == input.slice(gate).metadata.startCorrection)
        var repeated = try input.slice(0..<2048)
        for _ in 0..<67 { repeated = try repeated.slice(1..<repeated.count) }
        let steps = try convert(repeated, setup)
        try check(steps.sourceFirst == 67 + steps.inputFirst)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".scope")
        defer { try? FileManager.default.removeItem(at: url) }
        let part = try first.frame.slice(29..<7000)
        try ScopeSnapshot.write(part, to: url, replace: false)
        let restored = try ScopeSnapshot.read(url)
        try check(restored.startS == part.startS && restored.metadata.startCorrection == part.metadata.startCorrection)
        let page = try ScopeFrame.open(url, first: 17, limit: 4096)
        try check(page.metadata.details["sourceFirst"] == String(first.sourceFirst + 46))
        let replay = try convert(page, setup)
        let selected = try convert(first.frame, setup, range: 46..<(46 + 4096))
        try check(replay.sourceFirst == selected.sourceFirst && replay.frame.count == selected.frame.count)
        for result in [direct, sliced, chain, replay, selected, steps] {
            try check(result.frame.values["I"]!.allSatisfy { abs($0 - 1) < 2e-5 })
            try check(result.frame.values["Q"]!.allSatisfy { abs($0) < 2e-10 }, "epoch phase drift")
        }
        // New trigger-relative clocks must not inherit an absolute correction.
        let rebased = try ScopeFrame(channels: part.channels, values: part.values, unit: part.unit,
                                     startS: 0, intervalS: part.intervalS, source: part.source,
                                     first: part.first, metadata: part.metadata)
        try check(rebased.metadata.startCorrection == nil)
        // Keep the original two-operation public time, even where a single
        // FMA would round differently or cancellation leaves t=0.
        for (start, index) in [(0.0012, 40), (-3e-6, 3)] {
            let raw = try record(p, hz: fs, start: start)
            let page = try raw.slice(index..<512)
            let high = start + Double(index) * raw.intervalS!
            try check(page.startS == high && page.metadata.startCorrection?.anchorS == high)
            let exact = start.addingProduct(Double(index), raw.intervalS!)
            try check(high + page.metadata.startCorrection!.residualS == exact)
        }
        let exact = try record(p, hz: 262_144).slice(17..<257)
        try check(exact.metadata.startCorrection == nil)
        let encoded = try JSONEncoder().encode(exact.metadata)
        try check(!String(decoding: encoded, as: UTF8.self).contains("startCorrection"))
        try check(try JSONDecoder().decode(ScopeFrame.Metadata.self, from: encoded) == exact.metadata)
    }

    private static func defaultsAndAlias() throws {
        let real = [Double](repeating: 0.6, count: 8192)
        let imag = [Double](repeating: -0.8, count: real.count)
        let result = try convert(record(real, imag, unit: "code"), .init(phaseDegrees: 90))
        try check(result.bandwidthHz == 800_000 && result.stopbandHz == 500_000 && result.frame.unit == "code")
        try tone(result, hz: 0, phase: atan2(-0.8, 0.6) - .pi / 2, tolerance: 2e-14)
        let minimal = try convert(record(real, imag), .init(), range: 38..<(38 + result.filterTaps))
        try check(minimal.frame.count == 1 && minimal.trimLeft == minimal.trimRight)
        let band = try convert(record(real), .init(centerHz: 100_000))
        try check(band.bandwidthHz == 160_000 && band.stopbandHz == 100_000)
        try tone(band, hz: 0, phase: 0, amplitude: 0)
        let fs = 2e6
        let setup = DDCSettings(bandwidthHz: 260_000, decimation: 5)
        for freq in [0.0, 130_000, -130_000, 200_000, -200_000, 465_000, -335_000, 999_000] {
            let phase = (0..<4096).map { 2 * Double.pi * freq * Double($0) / fs }
            let r = try convert(record(phase.map(cos), phase.map(sin), hz: fs), setup)
            try tone(r, hz: freq, phase: 0, amplitude: abs(freq) <= 130_000 ? 1 : 0, tolerance: 2e-5)
        }
    }

    private static func longFilter() throws {
        // The impulse spans a block boundary in the FFT path. It lies on an
        // integer LO cycle, so its response is a real centered FIR kernel.
        let n = 151_131, source = 58_880
        var samples = [Double](repeating: 0, count: n)
        samples[source] = 1
        let input = try record(samples, [Double](repeating: 0, count: n))
        let setup = DDCSettings(centerHz: 250_000, bandwidthHz: 498_000)
        let result = try convert(input, setup)
        let frame = result.frame, i = frame.values["I"]!, q = frame.values["Q"]!
        let middle = source - result.inputFirst, r = result.delaySamples
        try check(result.filterTaps > 6000 && q.allSatisfy { abs($0) < 2e-11 })
        try check(i[..<(middle-r)].allSatisfy { abs($0) < 1e-13 })
        try check(i[(middle+r+1)...].allSatisfy { abs($0) < 1e-13 })
        try check((1...r).allSatisfy { abs(i[middle-$0] - i[middle+$0]) < 1e-13 })
        try check(abs(i.reduce(0,+) - 1) < 2e-12)
        // Independently evaluate the response around both edges, rather
        // than reading any nominal attenuation from the decoder.
        var worst = 0.0
        for hz in stride(from: 240_000, through: 260_000, by: 50) where hz <= 249_000 || hz >= 250_000 {
            let omega = 2 * Double.pi * Double(hz) / 1e6
            var amp = i[middle]
            for j in 1...r { amp += 2 * i[middle+j] * cos(omega * Double(j)) }
            worst = max(worst, abs(amp - (hz <= 249_000 ? 1 : 0)))
        }
        try check(worst < 2e-5, "transition response \(worst)")
        // A small sub-selection runs the direct filter on the very same impulse.
        let local = try convert(input, setup, range: (source-r-32)..<(source+r+33))
        try check(local.frame.count == 65)
        for k in 0..<65 {
            try check(abs(local.frame.values["I"]![k] - i[middle - 32 + k]) < 1e-12)
        }
    }

    private static func rejection() throws {
        func reject<T>(_ body: () throws -> T, line: UInt = #line) {
            do {
                _ = try body()
                fatalError("invalid DDC accepted \(line)")
            } catch is ScopeError {} catch { fatalError("unexpected error \(error)") }
        }
        let data = [Double](repeating: 1, count: 8192)
        let input = try record(data, data)
        for s in [DDCSettings(centerHz: .nan), .init(centerHz: 500e3), .init(centerHz: -500e3),
                  .init(centerHz: 499_999, bandwidthHz: 3), .init(bandwidthHz: 0), .init(bandwidthHz: .nan),
                  .init(bandwidthHz: -2), .init(bandwidthHz: 999_999.999), .init(bandwidthHz: 1e6),
                  .init(bandwidthHz: 250_000, decimation: 4), .init(phaseDegrees: .infinity),
                  .init(decimation: 0), .init(decimation: 65_537), .init(decimation: Int.max)] {
            reject { try DDCPlan(frame: input, range: 0..<input.count, channel: "A0", quadrature: "A1", settings: s) }
            reject { try convert(input, s) }
        }
        reject { try convert(input, .init(), range: 0..<4) }
        reject { try convert(input, .init(), range: -1..<480) }
        reject { try convert(input, .init(), range: 0..<Int.max) }
        reject { try convert(record(data), .init()) }
        reject { try convert(record(data), .init(centerHz: 99_999, bandwidthHz: 200_000)) }
        reject { try convert(record(data, data, hz: nil), .init()) }
        reject { try convert(record(data, data, center: "NaN"), .init()) }
        reject { try DDCResult(frame: input, range: 0..<4096, channel: "A0", quadrature: "A0", settings: .init()) }
        reject { try DDCResult(frame: input, range: 0..<4096, channel: "A0", quadrature: "X", settings: .init()) }
        let previous = try convert(input, .init(bandwidthHz: 100_000)).frame
        reject { try DDCPlan(frame: previous, range: 0..<previous.count, channel: "I", quadrature: "Q",
                             settings: .init(centerHz: 40_000, bandwidthHz: 25_000)) }
        reject { try DDCPlan(frame: previous, range: 0..<previous.count, channel: "I", settings: .init(centerHz: 10_000)) }
        reject { try convert(previous, .init(centerHz: 60_000)) }
        reject { try convert(previous, .init(centerHz: 40_000, bandwidthHz: 25_000)) }
        reject { try DDCResult(frame: previous, range: 0..<4096, channel: "Q", quadrature: "I", settings: .init()) }
        func damaged(_ info: ScopeFrame.Metadata) throws -> ScopeFrame {
            try ScopeFrame(channels: previous.channels, values: previous.values, unit: previous.unit,
                           startS: previous.startS, intervalS: previous.intervalS,
                           source: previous.source, first: previous.first, metadata: info)
        }
        var invalid = previous.metadata
        invalid.details["sourceStride"] = String(Int.max)
        reject { try DDCPlan(frame: damaged(invalid), range: 0..<4096, channel: "I", quadrature: "Q", settings: .init()) }
        reject { try convert(damaged(invalid), .init(decimation: 2)) }
        for key in ["sourceStride", "sourceFirst", "inputStride", "inputFirst", "inputSourceFirst",
                    "sourceDelaySamples", "trimLeft", "trimRight"] {
            var broken = previous.metadata
            broken.details[key] = String(Int.max)
            reject { try convert(damaged(broken).slice(3..<4099), .init()) }
        }
        for bad in [Double.nan, .infinity, previous.intervalS!] {
            var broken = previous.metadata
            broken.startCorrection = .init(anchorS: previous.startS!, residualS: bad)
            reject { try convert(damaged(broken), .init()) }
        }
        let aligned = DDCSettings(centerHz: 1e6, bandwidthHz: 300e3, decimation: 4)
        let real = try record(data, hz: 4e6)
        reject { try DDCPlan(frame: real, range: 0..<79, channel: "A0", settings: aligned) }
        let single = try DDCPlan(frame: real, range: 1..<80, channel: "A0", settings: aligned)
        try check(single.inputFirst == 40 && single.outputCount == 1)
        reject { try convert(real, aligned, range: 0..<79) }
        try check(try convert(real, aligned, range: 1..<80).frame.count == 1)
        // This real square wave has a fundamental larger than its peak
        // sample. Reject the transformed axis if it exceeds the frame bound.
        let peak = 0.98 * ScopeDSP.magnitudeLimit(8192)
        let high = try record((0..<8192).map { $0 % 4 < 2 ? peak : -peak })
        let hot = DDCSettings(centerHz: 250_000, bandwidthHz: 260_000, phaseDegrees: -45)
        // The preview has no access to the filtered sample extrema.
        try check(try DDCPlan(frame: high, range: 0..<high.count, channel: "A0", settings: hot).outputCount > 0)
        reject { try convert(high, hot) }
    }

    private static func large() throws {
        let n = 2_000_000
        let signal = (0..<n).map { cos(2 * Double.pi * 1_025_000 * Double($0) / 4e6) }
        let real = try record(signal, hz: 4e6)
        let result = try convert(real, .init(centerHz: 1e6, bandwidthHz: 300e3, decimation: 4))
        try check(result.frame.count == 499_981 && result.sourceFirst == 40)
        try tone(result, hz: 25_000, phase: 0)
        let dc = try record([Double](repeating: 1, count: n), [Double](repeating: -0.5, count: n), hz: 10e6)
        for (d, taps, count) in [(1, 5355, 1_994_646), (4096, 274_027, 421), (65_536, 1_753_767, 4)] {
            let fs = 10e6 / Double(d)
            let width: Double? = d == 1 ? fs * 0.9975 : d == 4096 ? nil : fs * 0.50
            let r = try convert(dc, .init(bandwidthHz: width, decimation: d))
            try check(r.plan.filterTaps == taps && r.frame.count == count && r.sourceStride == d)
            try check(r.frame.values["I"]!.allSatisfy { abs($0 - 1) < 1e-10 })
            try check(r.frame.values["Q"]!.allSatisfy { abs($0 + 0.5) < 1e-10 })
            print("DDC \(d)× \(r.filterTaps) taps, \(r.frame.count) valid outputs")
        }
    }

    static func main() throws {
        try real()
        try complexAndGrid()
        try absolutePhase()
        try epochAndSnapshot()
        try defaultsAndAlias()
        try longFilter()
        try rejection()
        if CommandLine.arguments.contains("--large") { try large() }
        print("DDC: signed mixing, image rejection, FIR response, absolute phase, decimation grid and cascade passed")
    }
}
