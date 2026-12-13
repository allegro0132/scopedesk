import CryptoKit
import Darwin
import Foundation

@main enum ArchiveReplayTests {
    private static func check(_ value: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        if try !value() { throw ScopeError("ArchiveReplayTests.swift:\(line)") }
    }

    private static func reject(_ read: @autoclosure () throws -> ScopeFrame, line: UInt = #line) throws {
        do { _ = try read() } catch { return }
        throw ScopeError("ArchiveReplayTests.swift:\(line) accepted an invalid read")
    }

    private static func fixture(_ url: URL, channels: [String], samples: Int, records: Int,
                                scaled: Bool = true, continuous: Bool = false) throws {
        var settings = ScopeSettings.preset(continuous ? .continuous : .finite)
        for name in ScopeSettings.names { settings.channels[name]?.enabled = channels.contains(name) }
        settings.samples = samples
        settings.records = records
        settings.pretrigger = continuous ? 0 : min(16, samples - 1)
        settings.trigger = Trigger(mode: .immediate)
        let plan = try settings.plan()
        let boards = plan.synchronization.armOrder
        let corrections = Dictionary(uniqueKeysWithValues: boards.map { ($0, Int64($0 == "A" ? 4 : 1)) })
        let epoch = CaptureEpoch(id: 27, lockedBoards: Set(boards),
                                 triggerLine: plan.synchronization.proposedTriggerLine ?? "",
                                 ticksPerSecond: 10_000_000_000, phaseCorrection: corrections, maxSkewTicks: 1)
        let scales = Dictionary(uniqueKeysWithValues: channels.enumerated().map {
            ($0.element, CaptureHeader.Scale(gain: Double(1 + $0.offset) / 16, offset: -1))
        })
        let header = CaptureHeader(origin: .fixture, settings: settings, epoch: epoch,
                                   rateHz: plan.candidateRateHz, scales: scaled ? scales : nil)
        let writer = try CaptureWriter(url, header: header)
        let blocks = plan.dma.chunksPerRecord ?? 2
        for record in 0..<records {
            for block in 0..<blocks {
                let first = block * plan.dma.samplesPerChunk
                let count = continuous && block == 1 ? 7 : min(plan.dma.samplesPerChunk, samples - first)
                for board in boards {
                    var values = [Int16]()
                    for (channel, name) in ScopeSettings.names.enumerated() where channels.contains(name) && name.hasPrefix(board) {
                        let base = 32_700 + channel * 1301 + record * 257 + first
                        values.append(contentsOf: (0..<count).map { Int16(truncatingIfNeeded: base + $0).littleEndian })
                    }
                    let tick = 1000 + record * 10 + (board == "A" ? 0 : 4)
                    try writer.receive(CapturePart(board: board, epochID: epoch.id,
                        sequence: UInt64(record * blocks + block), record: record, offset: UInt64(first),
                        points: count, triggerTick: UInt64(tick), referenceLocked: true,
                        end: record == records - 1 && block == blocks - 1,
                        bytes: values.withUnsafeBytes { Data($0) }))
                }
            }
        }
        _ = try writer.finish()
    }

    private static func compare(_ reader: ArchiveReplay, _ url: URL, record: Int,
                                first: Int, limit: Int, raw: Bool) throws {
        let expected = try ScopeFrame.load(url, record: record, first: first, limit: limit, raw: raw)
        let page = try reader.page(record: record, first: first, limit: limit, raw: raw)
        try check(expected.metadata == page.metadata && page.first == first && page.count == expected.count)
        try check(expected.unit == page.unit && expected.channels == page.channels && expected.values == page.values)
        try check(expected.startS == page.startS && expected.intervalS == page.intervalS)
        let both = page.channels.contains { $0.hasPrefix("A") } && page.channels.contains { $0.hasPrefix("B") }
        try check(page.metadata.details["correctedSkewTicks"] == (both ? "1" : nil))
        for board in ["A", "B"] {
            let enabled = page.channels.contains { $0.hasPrefix(board) }
            let tick = 1000 + (record - 1) * 10 + (board == "A" ? 0 : 4)
            try check(page.metadata.details["triggerTick" + board] == (enabled ? String(tick) : nil))
        }
    }

    private static func layouts(_ root: URL) throws {
        let subsets = [["A1"], ["B1"], ["B0", "B1"], ["A1", "B0"], ["A0", "A1", "B1"], ScopeSettings.names]
        for (i, channels) in subsets.enumerated() {
            let url = root.appendingPathComponent("subset-\(i).pxcap")
            try fixture(url, channels: channels, samples: 193, records: 7, scaled: i % 2 == 1)
            let reader = ArchiveReplay(url)
            for n in [5, 3, 1, 7, 1] {
                try compare(reader, url, record: n, first: n, limit: 137, raw: true)
                try compare(reader, url, record: n, first: 16, limit: 300, raw: false)
            }
            for (r, start, length) in [(0, 0, 1), (8, 0, 1), (1, -1, 1), (1, 193, 1),
                                       (1, Int.max, 1), (1, 0, 0), (1, 0, 2_000_001)] {
                try reject(reader.page(record: r, first: start, limit: length, raw: false))
            }
        }
        // Cross DMA and 1 MiB integrity boundaries, including the short final block.
        let large = root.appendingPathComponent("blocks.pxcap")
        try fixture(large, channels: ScopeSettings.names, samples: 262_277, records: 3)
        let reader = ArchiveReplay(large)
        try compare(reader, large, record: 2, first: 7, limit: 4, raw: false)
        try compare(reader, large, record: 3, first: 262_151, limit: 200, raw: false)
        try compare(reader, large, record: 1, first: 0, limit: 262_277, raw: true)
        try compare(reader, large, record: 3, first: 19, limit: 262_277, raw: false)
        try compare(reader, large, record: 2, first: 262_130, limit: 25, raw: false)
        for continuous in [true, false] {
            let url = root.appendingPathComponent("single-\(continuous).pxcap")
            try fixture(url, channels: ["A0"], samples: 1024, records: 1, continuous: continuous)
            let single = ArchiveReplay(url)
            try compare(single, url, record: 1, first: 0, limit: 512, raw: true)
            try compare(single, url, record: 1, first: 1023, limit: 257, raw: false)
        }
    }

    private static func integrity(_ root: URL) throws {
        let url = root.appendingPathComponent("integrity.pxcap")
        try fixture(url, channels: ["A0"], samples: 128, records: 4)
        let valid = try Data(contentsOf: url)
        func read(_ source: ArchiveReplay, _ record: Int = 1) throws -> ScopeFrame {
            try source.page(record: record, first: 0, limit: 7, raw: false)
        }
        // Corruption beyond the selected segment must fail the initial read.
        var damaged = valid
        damaged[damaged.count - 33] ^= 1
        try damaged.write(to: url, options: .atomic)
        try reject(read(ArchiveReplay(url)))
        // A correct trailing hash must not bypass the queue's sequence checks.
        var wrongOrder = Data(valid.dropLast(32))
        let prefix = wrongOrder.withUnsafeBytes { Int($0.loadUnaligned(fromByteOffset: 8, as: UInt64.self)) } + 16
        wrongOrder[prefix] = 1
        wrongOrder.append(Data(SHA256.hash(data: wrongOrder)))
        try wrongOrder.write(to: url, options: .atomic)
        try reject(read(ArchiveReplay(url)))
        try valid.write(to: url, options: .atomic)
        let replaced = ArchiveReplay(url)
        _ = try read(replaced)
        try valid.write(to: url, options: .atomic)
        try reject(read(replaced, 2))
        for truncate in [false, true] {
            let cached = ArchiveReplay(url)
            _ = try read(cached)
            _ = try read(cached, 2)
            let handle = try FileHandle(forWritingTo: url)
            if truncate { try handle.truncate(atOffset: UInt64(valid.count - 42)) }
            else {
                try handle.seek(toOffset: UInt64(valid.count - 33))
                try handle.write(contentsOf: Data([damaged[damaged.count - 33]]))
            }
            try handle.close()
            try reject(read(cached, 3))
            try valid.write(to: url, options: .atomic)
        }
        let missing = ArchiveReplay(url)
        _ = try read(missing)
        _ = try read(missing, 2)
        try FileManager.default.removeItem(at: url)
        try reject(read(missing, 3))
    }

    private static func benchmark(_ root: URL) throws {
        for segments in [128, 256, 512] {
            let url = root.appendingPathComponent("perf-\(segments).pxcap")
            try fixture(url, channels: ["A0"], samples: 128, records: segments, scaled: false)
            let start = ProcessInfo.processInfo.systemUptime
            var reference = 0.0, replayed = 0.0
            for i in 1...segments {
                let f = try ScopeFrame.load(url, record: i)
                reference += f.values["A0"]!.reduce(0, +)
            }
            let middle = ProcessInfo.processInfo.systemUptime
            let reader = ArchiveReplay(url)
            for i in 1...segments {
                let f = try reader.page(record: i, first: 0, limit: Waveform.maxSamples, raw: false)
                replayed += f.values["A0"]!.reduce(0, +)
            }
            let end = ProcessInfo.processInfo.systemUptime
            try check(reference == replayed)
            print(String(format: "%d records, repeated reads %.3f ms, indexed %.3f ms (%.1fx)",
                         segments, (middle-start)*1000, (end-middle)*1000, (middle-start)/(end-middle)))
        }
    }

    /// Run separately to measure resident memory. Touch a one-point window in
    /// every segment of a 64 MiB payload without retaining the input records.
    private static func large(_ root: URL) throws {
        let url = root.appendingPathComponent("large.pxcap")
        let records = 512, samples = 65_536
        try autoreleasepool { try fixture(url, channels: ["A0"], samples: samples, records: records, scaled: false) }
        func peak(_ stage: String) {
            var usage = rusage()
            if getrusage(RUSAGE_SELF, &usage) == 0 {
                print(stage, String(format: "peak RSS %.2f MiB", Double(usage.ru_maxrss) / 1_048_576))
            }
        }
        peak("fixture")
        let reader = ArchiveReplay(url)
        let start = ProcessInfo.processInfo.systemUptime
        for record in 1...records {
            let page = try reader.page(record: record, first: samples - 1, limit: 1, raw: true)
            let expected = Int16(truncatingIfNeeded: 32_700 + (record - 1) * 257 + samples - 1)
            try check(page.count == 1 && page.values["A0"] == [Double(expected)])
            if record == 1 { peak("after validation") }
            if record == 2 { peak("after index") }
        }
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print(String(format: "64 MiB, 512 one-point windows including validation and index %.3f ms", elapsed * 1000))
        peak("complete")
    }

    static func main() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        if CommandLine.arguments.contains("--large") { try large(root); return }
        try layouts(root)
        try integrity(root)
        if CommandLine.arguments.contains("--benchmark") { try benchmark(root) }
        print("PXCAP replay: scaled/raw, dual board, random access, block boundaries and replacement passed")
    }
}
