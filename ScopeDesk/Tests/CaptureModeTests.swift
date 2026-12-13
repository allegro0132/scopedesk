import Foundation

@main enum CaptureModeTests {
    static func reject(_ block: () throws -> Void) {
        do { try block(); fatalError("invalid input accepted") } catch {}
    }

    static func radioHold() throws {
        let options = RFSettings(fftSize: 256, overlap: 0, lowHz: 30_000, highHz: 190_000)
        func tone(_ n: Int, _ bin: Double, _ gain: Double, center: Double? = 91e6,
                  clock: Double = 1e-6) throws -> ScopeFrame {
            let x = (0..<n).map { gain * cos(2 * .pi * bin * Double($0) / 256) }
            var info = ScopeFrame.Metadata(format: "csv", origin: "file", totalSamples: n)
            info.details["centerHz"] = center.map { String($0) }
            return try ScopeFrame(channels: ["A0"], values: ["A0": x], unit: "V",
                                  startS: 0, intervalS: clock, source: "test", metadata: info)
        }
        func measure(_ frame: ScopeFrame, _ settings: RFSettings) throws -> RFReport {
            try RFReport(frame.values["A0"]![...], unit: frame.unit, intervalS: frame.clock(), settings: settings)
        }
        let first = try tone(256, 16, 1)
        let second = try tone(3 * 256 + 17, 32, 2)
        let a = try measure(first, options)
        var noImage = options
        noImage.waterfallRows = 0
        let b = try measure(second, noImage)
        var hold = try RFHold(a, frame: first)
        try hold.include(b, frame: second)
        precondition(hold.frames == 2 && hold.segments == 4 && hold.peakBin == 32)
        let joined = first.values["A0"]! + second.values["A0"]!
        let all = try RFReport(joined[...], unit: "V", intervalS: 1e-6, settings: options)
        for i in 0..<all.binCount {
            precondition(abs(hold.meanPower[i] - all.meanPower[i]) < 1e-13)
            precondition(hold.maxPower[i] == all.maxPower[i] && hold.minPower[i] == all.minPower[i])
        }
        let largest = try tone(512, 80, 10)
        try hold.include(measure(largest, options), frame: largest)
        precondition(hold.peakBin == 32 && hold.maxPower[80] > hold.maxPower[32])
        let quiet = try tone(500, 32, 0)
        let empty = try RFHold(measure(quiet, options), frame: quiet)
        precondition(empty.peakBin == nil)
        var different = options
        different.window = .blackman
        let original = hold.meanPower
        reject { try hold.include(measure(second, different), frame: second) }
        for bad in try [tone(256, 16, 1, center: 90e6), tone(256, 16, 1, center: nil),
                        tone(256, 16, 1, clock: 4e-7), tone(128, 16, 1)] {
            reject { try hold.include(measure(bad, options), frame: bad) }
        }
        precondition(hold.frames == 3 && hold.segments == 6 && hold.meanPower == original)
        print("RF hold: segment-weighted power, extrema, selected peak and incompatible grids passed")
    }

    static func radioRoll() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let snapshot = folder.appendingPathComponent("radio.scope")
        let sigmf = folder.appendingPathComponent("radio.sigmf-meta")
        let raw = try RFDemo.iq.frame(first: 213, count: 2048)
        let epoch = 4_294_967_296.0
        var info = raw.metadata
        info.startCorrection = .init(anchorS: epoch, residualS: 0.12e-6)
        info.details["centerHz"] = "91000000.0"
        let signal = try ScopeFrame(channels: raw.channels, values: raw.values, unit: raw.unit, startS: epoch,
                                    intervalS: raw.intervalS, source: raw.source, first: raw.first, metadata: info)
        let converted = try DDCResult(frame: signal, range: 9..<signal.count, channel: "I", quadrature: "Q",
                                      settings: .init(bandwidthHz: 300_000, decimation: 2)).frame
        let projected = try converted.math(.invert, on: "I", range: 5..<(converted.count - 3))

        // Independent reads can round the same absolute time in different
        // directions. Check the low part as well as the public timestamp.
        func check(_ url: URL) throws {
            var roll = try ScopeRoll(capacity: 128)
            var cursor = 3
            for n in [13, 11, 31, 61, 39, 22, 153, 7, 62, 11] {
                let page = try ScopeFrame.open(url, first: cursor, limit: n)
                let window = try roll.append(page)
                cursor += n
                let expected = try ScopeFrame.open(url, first: max(3, cursor - 128), limit: min(cursor - 3, 128))
                precondition(roll.resets == 0 && window.first == expected.first && window.values == expected.values)
                let delta = (window.startS! - expected.startS!) + ((window.metadata.startCorrection?.residualS ?? 0)
                             - (expected.metadata.startCorrection?.residualS ?? 0))
                precondition(abs(delta) < 1e-16 && window.intervalS == expected.intervalS)
                for key in ["centerHz", "inputFirst", "inputSourceFirst", "inputStride", "rangeFirst", "rangeCount",
                            "sourceFirst", "sourceStride", "sourceDelaySamples", "sourceIntervalS", "trimLeft", "trimRight"] {
                    precondition(window.metadata.details[key] == expected.metadata.details[key], key)
                }
                let origin = try RFOrigin(window)
                precondition(origin.sourceFirst == window.first * origin.sourceStride)
                if window.count == 128 {
                    func mix(_ frame: ScopeFrame) throws -> ScopeFrame {
                        try DDCResult(frame: frame, range: 0..<frame.count, channel: frame.channels[0],
                                      quadrature: frame.channels.last == "Q" ? "Q" : nil,
                                      settings: .init(centerHz: 60_000, bandwidthHz: 20_000)).frame
                    }
                    let joined = try mix(window), direct = try mix(expected)
                    for name in joined.channels {
                        precondition(zip(joined.values[name]!, direct.values[name]!).allSatisfy { abs($0 - $1) < 1e-9 })
                    }
                }
            }
        }
        for page in [converted, projected] {
            try ScopeSnapshot.write(page, to: snapshot)
            try check(snapshot)
        }
        try SigMF.write(signal, i: "I", q: "Q", to: sigmf)
        try check(sigmf)

        // Matching sample numbers alone cannot establish a common RF grid.
        func reset(_ input: ScopeFrame, canAverage: Bool = false, change: (inout ScopeFrame.Metadata) -> Void) throws {
            var roll = try ScopeRoll(capacity: 128)
            let first = try input.slice(2..<17)
            _ = try roll.append(first)
            let page = try input.slice(17..<32)
            var metadata = page.metadata
            change(&metadata)
            let altered = try ScopeFrame(channels: page.channels, values: page.values, unit: page.unit,
                                         startS: page.startS, intervalS: page.intervalS, source: page.source,
                                         first: page.first, metadata: metadata)
            let restarted = try roll.append(altered)
            precondition(roll.resets == 1 && restarted.first == page.first && restarted.values == page.values)
            _ = try RFOrigin(restarted)
            // Follow and explicit frame averaging must agree on the RF
            // settings, but neither requires adjacent capture positions.
            for follow in [false, true] {
                var mean = ScopeAverage()
                try mean.include(first, requireSameStream: follow)
                if canAverage {
                    try mean.include(altered, requireSameStream: follow)
                } else {
                    reject { try mean.include(altered, requireSameStream: follow) }
                    precondition(mean.count == 1)
                    try mean.include(page, requireSameStream: follow)
                }
                let result = try mean.result()
                precondition(result.first == first.first && result.startS == first.startS)
                precondition(result.metadata.startCorrection == first.metadata.startCorrection)
                for name in first.channels {
                    let a = first.values[name]![0], b = page.values[name]![0]
                    precondition(abs(result.values[name]![0] - (a + b) / 2) < 1e-12)
                }
                _ = try RFOrigin(result)
            }
        }
        let imported = try ScopeFrame.open(sigmf)
        try reset(imported) { $0.details["centerHz"] = "92000000.0" }
        try reset(imported) { $0.details["centerHz"] = nil }
        try reset(imported) { $0.details["datatype"] = "cf32_le" }
        try reset(imported, canAverage: true) { $0.details["captureFirst"] = String(imported.first + 17) }
        try reset(imported, canAverage: true) { $0.details["datasetOffset"] = "0" }
        try reset(imported, canAverage: true) {
            let correction = $0.startCorrection!
            let shift = correction.residualS < 0 ? 0.4e-6 : -0.4e-6
            $0.startCorrection = .init(anchorS: correction.anchorS, residualS: correction.residualS + shift)
        }
        try reset(converted) { $0.details["centerHz"] = "92000000.0" }
        try reset(converted) { $0.details["inputChannel"] = "Q"; $0.details["quadrature"] = "I" }
        try reset(converted) { $0.details["loHz"] = "125000.0" }
        try reset(converted) { $0.details["phaseDegrees"] = "90.0" }
        try reset(converted) { $0.details["bandwidthHz"] = "200000.0" }
        try reset(converted) { $0.details["sourceDelaySamples"] = "30" }
        try reset(converted, canAverage: true) {
            $0.details["inputFirst"] = String(Int($0.details["inputFirst"]!)! - 1)
            $0.details["rangeFirst"] = String(Int($0.details["rangeFirst"]!)! - 1)
        }
        try reset(projected) { $0.details["channel"] = "Q" }
        try reset(projected) {
            $0.details["sourceStride"] = "4"
            $0.details["sourceIntervalS"] = String(projected.intervalS! / 4)
            $0.details["sourceFirst"] = String((projected.first + 17) * 4)
        }

        // Without a custom epoch, SigMF computes each page's absolute
        // timestamp by division. Adjacent capture records still stay apart.
        let base = 4_294_967_296_000_003
        let header: [String: Any] = [
            "global": ["core:datatype": "cf64_le", "core:version": "1.2.6",
                       "core:sample_rate": 1_000_000, "core:offset": base] as [String: Any],
            "captures": [["core:sample_start": base], ["core:sample_start": base + 1024]],
            "annotations": []
        ]
        try JSONSerialization.data(withJSONObject: header).write(to: sigmf)
        try check(sigmf)
        var roll = try ScopeRoll(capacity: 128)
        _ = try roll.append(ScopeFrame.open(sigmf, first: 1000))
        let second = try roll.append(ScopeFrame.open(sigmf, record: 2, limit: 15))
        precondition(roll.resets == 1 && second.first == base + 1024 && second.count == 15)

        let first = try ScopeFrame.open(sigmf, limit: 15)
        var mean = ScopeAverage()
        try mean.include(first)
        try mean.include(ScopeFrame.open(sigmf, record: 2, limit: 15))
        let result = try mean.result()
        precondition(result.metadata.record == 1 && result.metadata.details["lastRecord"] == "2")
        var retuned = header
        retuned["captures"] = [["core:sample_start": base, "core:frequency": 91_000_000],
                               ["core:sample_start": base + 1024, "core:frequency": 92_000_000]]
        try JSONSerialization.data(withJSONObject: retuned).write(to: sigmf)
        mean = ScopeAverage()
        try mean.include(ScopeFrame.open(sigmf, limit: 15))
        let otherBand = try ScopeFrame.open(sigmf, record: 2, limit: 15)
        reject { try mean.include(otherBand) }
        precondition(mean.count == 1)

        // A damaged snapshot must not invalidate the earlier good page.
        roll = try ScopeRoll(capacity: 128)
        _ = try roll.append(projected.slice(0..<16))
        let good = try projected.slice(16..<32)
        var bad = good.metadata
        bad.details["sourceStride"] = "0"
        let invalid = try ScopeFrame(channels: good.channels, values: good.values, unit: good.unit, startS: good.startS,
                                     intervalS: good.intervalS, source: good.source, first: good.first, metadata: bad)
        reject { _ = try roll.append(invalid) }
        let resumed = try roll.append(good)
        precondition(roll.resets == 0 && resumed.first == projected.first && resumed.count == 32)
    }

    static func main() throws {
        try radioHold()
        let samples: [Double] = [1, 1, 100, -20, -12, -30, 23, 12, 5, 7, 9]
        let index = PeakIndex(samples)
        let peaks = try index.peakWindows(0..<11, width: 4, limit: 3)
        precondition(peaks.map(\.low) == [3, 5, 8] && peaks.map(\.high) == [2, 6, 10])
        let part = try index.peakWindows(1..<10, width: 4, limit: 1)
        precondition(part.count == 1 && part[0].first == 2 && part[0].last == 3)
        reject { _ = try index.peakWindows(0..<11, width: 0, limit: 1) }

        func frame(_ start: Int, _ count: Int, _ delta: Double = 0, dt: Double? = 1e-6,
                   offset: Int? = nil, record: Int = 1) throws -> ScopeFrame {
            let name = dt == nil ? "FIFO" : "A0"
            let first = offset ?? start
            return try ScopeFrame(channels: [name], values: [name: (start..<(start + count)).map { Double($0) + delta }],
                                  unit: dt == nil ? "code" : "V", startS: dt.map { $0 * Double(start) }, intervalS: dt,
                                  source: "signals", first: first, metadata: .init(format: "csv", origin: "file",
                                  record: record, records: 2, totalSamples: first + count))
        }
        let input = try frame(0, 8)
        let tagged = try input.peakDetected(width: 4)
        precondition(tagged.peakWidth == 4 && tagged.values == input.values)
        var mean = ScopeAverage()
        try mean.include(input)
        reject { _ = try mean.result() }
        reject { try mean.include(frame(0, 7)) }
        reject { try mean.include(frame(0, 8, dt: 0.5e-6)) }
        try mean.include(frame(0, 8, 3, record: 2))
        let averaged = try mean.result()
        precondition(averaged.values["A0"] == (0..<8).map { Double($0) + 1.5 })
        precondition(averaged.metadata.details["averages"] == "2" && averaged.metadata.details["lastRecord"] == "2")
        var raw = ScopeAverage()
        try raw.include(frame(0, 8, dt: nil))
        try raw.include(frame(0, 8, 1, dt: nil))
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: file) }
        try raw.result().csv().write(to: file)
        let copy = try ScopeFrame.load(file)
        precondition(copy.values["FIFO"]![1] == 1.5 && copy.unit == "code")
        reject { _ = try ScopeFrame.load(file, raw: true) }

        var roll = try ScopeRoll(capacity: 16)
        _ = try roll.append(input)
        _ = try roll.append(frame(8, 7))
        let combined = try roll.append(frame(15, 6))
        precondition(combined.first == 5 && combined.count == 16 && combined.values["A0"] == (5..<21).map(Double.init))
        precondition(abs(combined.startS! - 5e-6) < 1e-14)
        let rebased = try roll.append(frame(21, 2, offset: 0))
        precondition(rebased.first == 7 && rebased.count == 16 && roll.resets == 0)
        let gap = try roll.append(frame(29, 4))
        precondition(roll.resets == 1 && gap.first == 29 && gap.count == 4)
        _ = try roll.append(frame(33, 5, record: 2))
        precondition(roll.resets == 2)
        let longer = try roll.append(frame(38, 50, dt: nil))
        precondition(longer.count == 16 && longer.first == 72 && longer.startS == nil && roll.resets == 3)
        let last = try roll.append(frame(88, 1, dt: nil))
        precondition(last.first == 73 && last.values["FIFO"]!.last == 88 && roll.resets == 3)
        reject { _ = try ScopeRoll(capacity: 0) }
        try radioRoll()

        // Atomically replacing a wave report can change its hardware slot
        // without changing either the filename or the file record number.
        func window(_ slot: Int, _ offset: Int) throws -> ScopeFrame {
            let details = ["card": "A", "dmaRecord": String(slot), "slotStartBytes": String((slot - 1) * 262144),
                           "slotOffsetBytes": String(offset), "windowStartBytes": String((slot - 1) * 262144 + offset)]
            return try ScopeFrame.dmaFrame(Array(repeating: 3, count: 8320), source: "wave.json",
                                           origin: "file", details: details).splittingLanes()
        }
        let dma = try window(1, 0)
        var following = ScopeAverage()
        try following.include(dma, requireSameStream: true)
        reject { try following.include(window(2, 0), requireSameStream: true) }
        reject { try following.include(window(1, 1920), requireSameStream: true) }
        try following.include(window(1, 0), requireSameStream: true)
        precondition(following.count == 2)
        var dmaRoll = try ScopeRoll(capacity: 64)
        _ = try dmaRoll.append(dma.slice(0..<16))
        let same = try dmaRoll.append(dma.slice(16..<32))
        precondition(same.count == 32 && dmaRoll.resets == 0)
        let newSlot = try dmaRoll.append(window(2, 0).slice(32..<48))
        precondition(newSlot.count == 16 && dmaRoll.resets == 1)
        let newOffset = try dmaRoll.append(window(2, 1920).slice(48..<64))
        precondition(newOffset.count == 16 && dmaRoll.resets == 2)

        let wave = try ScopeFrame.simulate()
        let trace = wave.values["A0"]!
        let metrics = try ScopeDSP.measure(trace[...], intervalS: 1e-6)
        let auto = ScopeAutoScale(index: PeakIndex(trace), metrics: metrics, intervalS: 1e-6, bounds: 0..<wave.count)
        precondition((3000...3001).contains(auto.range.count) && abs(auto.level) < 1e-9)
        var noisy = ScopeSimulation()
        noisy.channels["A0"]?.noiseV = 0.22
        let inputWithNoise = try ScopeFrame.simulate(noisy).values["A0"]!
        let adjusted = try ScopeAutoScale(index: PeakIndex(inputWithNoise),
                                          metrics: ScopeDSP.measure(inputWithNoise[...], intervalS: 1e-6),
                                          intervalS: 1e-6, bounds: 0..<wave.count)
        precondition((2900...3100).contains(adjusted.range.count))
        var burst = [Double](repeating: 0, count: 10_000)
        for i in 1...6 { for j in 0..<20 { burst[100 * i + j] = 1 } }
        let burstView = try ScopeAutoScale(index: PeakIndex(burst),
                                           metrics: ScopeDSP.measure(burst[...], intervalS: 1),
                                           intervalS: nil, bounds: burst.indices)
        precondition(burst[burstView.range].max() == 1 && burst[burstView.range].min() == 0)
        var precise = try ScopeRoll(capacity: 512)
        var repeats = ScopeAverage()
        for page in 0..<10 {
            var text = "time_s,A0\n"
            for i in (page * 100)..<(page * 100 + 100) { text += "\(100 + Double(i) * 1e-6),\(i)\n" }
            try Data(text.utf8).write(to: file)
            let block = try ScopeFrame.load(file)
            let joined = try precise.append(block)
            try repeats.include(block)
            precondition(precise.resets == 0 && joined.count == min((page + 1) * 100, 512))
        }
        let repeatingMean = try repeats.result()
        precondition(repeatingMean.values["A0"]?.first == 450)
        let flat: [Double] = [4,4,4,4]
        let steady = try ScopeAutoScale(index: PeakIndex(flat), metrics: ScopeDSP.measure(flat[...], intervalS: 1),
                                        intervalS: nil, bounds: 1..<3)
        precondition(steady.range == 1..<3 && steady.level == 4 && steady.hysteresis == 0)
        print("Acquisition modes: extrema, averages, indexed and timed roll, DDC and SigMF continuity, gaps and autoscale passed")
    }
}
