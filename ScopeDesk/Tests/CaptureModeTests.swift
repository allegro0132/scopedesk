import Foundation

@main enum CaptureModeTests {
    static func reject(_ block: () throws -> Void) {
        do { try block(); fatalError("invalid input accepted") } catch {}
    }

    static func main() throws {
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
        print("Acquisition modes: fixed extrema, aligned averaging, indexed and timed roll, gaps and autoscale passed")
    }
}
