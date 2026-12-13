import Foundation

@main enum SigMFTests {
    static func reject<T>(_ action: @autoclosure () throws -> T, line: Int = #line) {
        do { _ = try action(); fatalError("Unexpected SigMF success on line \(line)") } catch {}
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let meta = root.appendingPathComponent("台架 001.sigmf-meta")
        let data = SigMF.companion(meta)
        let library = try FileLibrary(root)
        let csv = root.appendingPathComponent("in.csv")
        func make(_ name: String, _ bytes: [UInt8], rate: Double? = 2e6,
                  global: [String: Any] = [:], captures: [[String: Any]] = []) throws {
            var g: [String: Any] = ["core:datatype": name, "core:version": "1.2.5"]
            g["core:sample_rate"] = rate
            for (key, value) in global { g[key] = value }
            let obj: [String: Any] = ["global": g, "captures": captures, "annotations": []]
            try JSONSerialization.data(withJSONObject: obj).write(to: meta)
            try Data(bytes).write(to: data, options: .atomic)
        }
        func load(_ first: Int = 0, _ record: Int = 1) throws -> ScopeFrame {
            try library.load(meta.lastPathComponent, record: record, first: first, limit: Waveform.maxSamples, raw: false)
        }
        for (dtype, bytes, expected) in [
            ("ci8", [128, 127], [-1.0, 127.0 / 128]),
            ("cu8", [0, 128], [-1, 0]),
            ("cu16_be", [128, 0, 255, 255], [0, 32767.0 / 32768]),
            ("ci16_le", [0, 128, 0, 64], [-1, 0.5]),
            ("ci32_be", [128, 0, 0, 0, 32, 0, 0, 0], [-1, 0.25]),
            ("cu32_le", [0, 0, 0, 0, 0, 0, 0, 192], [-1, 0.5]),
            ("cf32_le", [0, 0, 128, 63, 0, 0, 0, 191], [1, -0.5]),
            ("cf64_be", [63, 240, 0, 0, 0, 0, 0, 0, 192, 0, 0, 0, 0, 0, 0, 0], [1, -2])
        ] as [(String, [UInt8], [Double])] {
            try make(dtype, bytes + bytes)
            let f = try load(1)
            precondition(f.count == 1 && f.channels == ["I", "Q"] && f.unit == "FS")
            precondition(f.values["I"] == [expected[0]] && f.values["Q"] == [expected[1]])
            precondition(f.intervalS == 0.5e-6 && f.startS == f.intervalS)
            let files = try library.files()
            precondition(files == [meta.lastPathComponent])
        }
        try make("ri8", [128, 0, 127, 64], rate: nil)
        let real = try load()
        precondition(real.channels == ["A0"] && real.intervalS == nil && real.values["A0"] == [-1, 0, 127.0 / 128, 0.5])
        let samples: [UInt8] = [0, 1, 127, 128, 32, 64, 192, 224]
        try make("ci8", samples, global: ["core:offset": 512],
                 captures: [["core:sample_start": 512, "core:frequency": 91.2e6],
                            ["core:sample_start": 514, "core:frequency": 96.3e6]])
        let a = try load(), b = try load(1, 2)
        precondition(a.count == 2 && a.first == 512 && a.metadata.records == 2 && a.metadata.totalSamples == 514)
        precondition(b.first == 515 && b.startS == 515 / 2e6 && b.count == 1 && b.values["Q"] == [-0.25])
        precondition(b.metadata.details["centerHz"].flatMap(Double.init) == 96.3e6)
        reject(try load(2))
        reject(try load(0, 3))
        reject(try ScopeFrame.open(meta, raw: true))
        let revision = ScopeSnapshot.revision(of: meta)
        try Data(samples.reversed()).write(to: data, options: .atomic)
        precondition(revision != nil && revision != ScopeSnapshot.revision(of: meta))
        for extra: [String: Any] in [["core:dataset": "../x"], ["core:trailing_bytes": 2],
                                     ["core:num_channels": 2], ["core:metadata_only": true],
                                     ["core:sha512": String(repeating: "0", count: 128)], ["core:offset": -1]] {
            try make("ci8", samples, global: extra)
            reject(try load())
        }
        for dtype in ["", "c", "ci8_be", "ci24_le", "cf32", "ci16", "cf64_x", "bad"] {
            try make(dtype, samples)
            reject(try load())
        }
        try make("ci16_le", [0, 1, 2])
        reject(try load())
        try make("cf32_le", [0, 0, 192, 127, 0, 0, 0, 0])
        reject(try load())
        try make("ci8", samples, captures: [["core:sample_start": 0], ["core:sample_start": 0]])
        reject(try load())
        try make("ci8", samples, rate: 0)
        reject(try load())
        try make("ci8", samples)
        let other = root.appendingPathComponent("other")
        try fm.moveItem(at: data, to: other)
        try fm.createSymbolicLink(at: data, withDestinationURL: other)
        reject(try load())
        reject(try ScopeFrame.open(meta))
        try fm.removeItem(at: data)
        try fm.removeItem(at: meta)
        for unit in ["V", "FS", "code", "word"] {
            let frame = try ScopeFrame(channels: ["I", "Q"], values: ["I": [0.5, -2.3, 0], "Q": [1.0, .pi, -1]],
                unit: unit, startS: -0.001, intervalS: 1e-6, source: "test", first: 97,
                metadata: .init(format: "ddc", origin: "test", totalSamples: 100, details: ["centerHz": "9500000"]))
            try SigMF.write(frame, i: "I", q: "Q", to: meta)
            let copy = try load()
            precondition(copy.first == 97 && copy.values == frame.values && copy.startS == frame.startS)
            precondition(copy.intervalS == frame.intervalS && copy.unit == unit && copy.metadata.details["sha512"] != nil)
            precondition(copy.metadata.details["centerHz"].flatMap(Double.init) == 9.5e6)
            try frame.csv().write(to: csv)
            let check = try ScopeFrame.open(csv)
            precondition(check.values == frame.values && check.unit == unit)
            reject(try SigMF.write(frame, i: "I", q: "Q", to: meta))
            try Data(repeating: 0, count: 3 * 16).write(to: data)
            reject(try load())
            try fm.removeItem(at: meta)
            reject(try SigMF.write(frame, i: "I", q: "Q", to: meta))
            let unchanged = try Data(contentsOf: data)
            precondition(unchanged == Data(repeating: 0, count: 48))
            try fm.removeItem(at: data)
        }
        if CommandLine.arguments.contains("--large") {
            let n = Waveform.maxSamples
            let x = (0..<n).map { Double($0) / Double(n) }
            let input = try ScopeFrame(channels: ["I", "Q"], values: ["I": x, "Q": Array(x.reversed())],
                unit: "FS", startS: 0, intervalS: 1 / 48e6, source: "long",
                metadata: .init(format: "sigmf", origin: "test", totalSamples: n))
            try SigMF.write(input, i: "I", q: "Q", to: meta)
            let tail = try load(n - 33)
            precondition(tail.values["Q"] == Array(x.prefix(33).reversed()))
            let full = try load()
            precondition(full.values == input.values)
        }
        print("SigMF integer and float formats, capture boundaries, checksum, root isolation, CSV and IQ round trips passed")
    }
}
