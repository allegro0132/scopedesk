import Foundation

@main enum SigMFTests {
    static func reject<T>(_ action: @autoclosure () throws -> T, line: Int = #line) {
        do { _ = try action(); fatalError("Unexpected SigMF success on line \(line)") } catch {}
    }

    private static func preciseTimes(in root: URL) throws {
        let rate = 1e6, epoch = Double(1 << 32)
        let boundary = 127, skip = 59
        let meta = root.appendingPathComponent("clock.sigmf-meta")
        let ext: [String: Any] = ["name": "scopedesk", "version": "1.0.0", "optional": true]
        let bytes = Data(repeating: 1, count: 2048)
        try bytes.write(to: SigMF.companion(meta))
        func put(_ base: Int, _ start: Double?, _ tail: Double?, timed: Bool = true) throws {
            var global: [String: Any] = ["core:version": "1.2.6", "core:datatype": "ci8",
                                         "core:offset": base, "core:extensions": [ext]]
            if timed { global["core:sample_rate"] = rate }
            global["scopedesk:start_s"] = start
            global["scopedesk:start_residual_s"] = tail
            let captures = [["core:sample_start": base], ["core:sample_start": base + boundary]]
            let header: [String: Any] = ["global": global, "captures": captures, "annotations": []]
            try JSONSerialization.data(withJSONObject: header).write(to: meta)
        }
        func load(_ first: Int) throws -> ScopeFrame {
            try SigMF.read(meta, record: 2, first: first, limit: 600)
        }
        // Measure phase against a nearby integer epoch. Adding the small
        // terms directly to the epoch would hide precisely the loss at issue.
        func checkPhase(_ frame: ScopeFrame, epoch: Double, elapsed: Double, line: Int = #line) {
            let offset = (frame.startS! - epoch) + (frame.metadata.startCorrection?.residualS ?? 0)
            precondition(abs(offset - elapsed) * 125_000 < 5e-12, "page phase mismatch on line \(line)")
        }
        for (id, t0, tail) in [(0, epoch, 0.0), (1, -epoch, epoch.ulp / 4), (2, epoch, -epoch.ulp / 8)] {
            try put(512, t0, tail == 0 ? nil : tail)
            let segment = try load(0), page = try load(skip)
            let slice = try segment.slice(skip..<segment.count)
            let elapsed = tail + Double(boundary + skip) / rate
            checkPhase(page, epoch: t0, elapsed: elapsed)
            checkPhase(slice, epoch: t0, elapsed: elapsed)
            precondition(page.first == 512 + boundary + skip && page.startS == t0 + Double(boundary + skip) / rate)
            precondition(page.metadata.startCorrection != nil)
            let copy = root.appendingPathComponent("clock-copy-\(id).sigmf-meta")
            try SigMF.write(page, i: "I", q: "Q", to: copy)
            let restored = try SigMF.read(copy, record: 1, first: 0, limit: 600)
            precondition(restored.startS == page.startS && restored.metadata.startCorrection == page.metadata.startCorrection)
            let next = try SigMF.read(copy, record: 1, first: 37, limit: 100)
            checkPhase(next, epoch: t0, elapsed: elapsed + 37 / rate)
        }
        // Absolute source numbering without a ScopeDesk timestamp uses the
        // exact quotient convention, including the remainder of a large index.
        let large = Int(epoch * rate) + 13
        try put(large, nil, nil)
        let direct = try load(skip), sliced = try load(0).slice(skip..<600)
        let elapsed = Double(13 + boundary + skip) / rate
        checkPhase(direct, epoch: epoch, elapsed: elapsed)
        checkPhase(sliced, epoch: epoch, elapsed: elapsed)
        precondition(direct.startS == Double(large + boundary + skip) / rate)
        try put(0, nil, epoch.ulp / 4)
        reject(try load(0))
        try put(0, epoch, epoch.ulp / 4, timed: false)
        reject(try load(0))
        for invalid in [epoch.ulp.nextUp, -2 * epoch.ulp, 1e200] {
            try put(0, epoch, invalid)
            reject(try load(0))
        }
    }

    static func main() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let meta = root.appendingPathComponent(ScopeLanguage.simplifiedChinese.nativeName + " 001.sigmf-meta")
        let data = SigMF.companion(meta)
        let library = try FileLibrary(root)
        let csv = root.appendingPathComponent("in.csv")
        func make(_ name: String, _ bytes: [UInt8], rate: Double? = 2e6,
                  global: [String: Any] = [:], captures: [[String: Any]] = [],
                  annotations: [[String: Any]] = []) throws {
            var g: [String: Any] = ["core:datatype": name, "core:version": "1.2.5"]
            g["core:sample_rate"] = rate
            for (key, value) in global { g[key] = value }
            let obj: [String: Any] = ["global": g, "captures": captures, "annotations": annotations]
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
        // Every capture must be valid, even if a different one was selected.
        try make("ci8", samples, rate: 1e12,
                 captures: [["core:sample_start": 0, "core:frequency": 1e12],
                            ["core:sample_start": 2, "core:frequency": -1e12]],
                 annotations: [["core:sample_start": 0], ["core:sample_start": 0, "core:sample_count": 2]])
        let upper = try load(), lower = try load(0, 2)
        precondition(upper.metadata.details["centerHz"].flatMap(Double.init) == 1e12)
        precondition(lower.metadata.details["centerHz"].flatMap(Double.init) == -1e12)
        for invalid in [1e12 + 1, -1e12 - 1] {
            try make("ci8", samples, captures: [["core:sample_start": 0],
                                              ["core:sample_start": 2, "core:frequency": invalid]])
            reject(try load())
        }
        for invalid in [1e12 + 1, 1e-320] {
            try make("ci8", samples, rate: invalid)
            reject(try load())
        }
        try make("ci8", samples, rate: nil, global: ["core:offset": Int.max - 4])
        let last = try load(3)
        precondition(last.first == Int.max - 1 && last.count == 1 && last.metadata.totalSamples == Int.max)
        try make("ci8", samples, rate: nil, global: ["core:offset": Int.max - 3])
        reject(try load())
        for extra: [String: Any] in [["core:version": "x.y.z"], ["core:version": "1.2"],
                                     ["core:version": "1..2"], ["core:version": "1.2.3.4"],
                                     ["core:sha512": String(repeating: "g", count: 128)]] {
            try make("ci8", samples, global: extra)
            reject(try load())
        }
        for rows: [[String: Any]] in [[[:]], [["core:sample_start": -1]],
                                      [["core:sample_start": 0, "core:sample_count": -1]],
                                      [["core:sample_start": 1], ["core:sample_start": 0]]] {
            try make("ci8", samples, annotations: rows)
            reject(try load())
        }
        let header = #"{"global":{"core:datatype":"ci8","core:version":"1.2.6"},"captures":[],"annotations":[]}"#
        try header.data(using: .utf16LittleEndian)!.write(to: meta)
        reject(try load())
        for missing in [#","core:version":"1.2.6""#, #","annotations":[]"#] {
            try Data(header.replacingOccurrences(of: missing, with: "").utf8).write(to: meta)
            reject(try load())
        }
        let future: [String: Any] = ["name": "scopedesk", "version": "2.0.0", "optional": true]
        let required: [String: Any] = ["name": "scopedesk", "version": "1.0.0", "optional": false]
        let unknown: [String: Any] = ["name": "future_receiver", "version": "1.0.0", "optional": true]
        let floats: [UInt8] = [0, 0, 128, 63, 0, 0, 0, 191]
        try make("cf32_le", floats, global: ["core:extensions": [unknown, required],
                                           "scopedesk:unit": "V", "scopedesk:start_s": -3])
        let known = try load()
        precondition(known.unit == "V" && known.startS == -3)
        try make("cf32_le", floats, global: ["core:extensions": [future], "scopedesk:unit": "V",
                                           "scopedesk:start_s": ["format": "changed"]])
        let ignored = try load()
        precondition(ignored.unit == "FS" && ignored.startS == 0)
        try make("ci8", samples, global: ["core:extensions": [required], "scopedesk:unit": "V"])
        reject(try load())
        for invalid: [String: Any] in [
            ["name": "future_receiver", "version": "1.0.0", "optional": false],
            ["name": "scopedesk", "version": "2.0.0", "optional": false],
            ["name": "test", "version": "1.0.0"], ["name": "test", "optional": true],
            ["version": "1.0.0", "optional": true], ["name": "test", "version": "1", "optional": "true"],
            ["name": "test", "version": "1.0.0", "optional": true, "extra": 1]
        ] {
            try make("ci8", samples, global: ["core:extensions": [required, invalid]])
            reject(try load())
        }
        try make("ci8", samples)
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
        for center in ["NaN", "unknown", "1e13", "-1000000000001"] {
            let frame = try ScopeFrame(channels: ["I", "Q"], values: ["I": [1], "Q": [0]],
                unit: "V", startS: 0, intervalS: 1e-6, source: "test",
                metadata: .init(format: "ddc", origin: "test", totalSamples: 1, details: ["centerHz": center]))
            reject(try SigMF.write(frame, i: "I", q: "Q", to: meta))
            precondition(!fm.fileExists(atPath: data.path) && !fm.fileExists(atPath: meta.path))
        }
        for unit in ["V", "FS", "code", "word"] {
            let frame = try ScopeFrame(channels: ["I", "Q"], values: ["I": [0.5, -2.3, 0], "Q": [1.0, .pi, -1]],
                unit: unit, startS: -0.001, intervalS: 1e-6, source: "test", first: 97,
                metadata: .init(format: "ddc", origin: "test", totalSamples: 100, details: ["centerHz": "9500000"]))
            try SigMF.write(frame, i: "I", q: "Q", to: meta)
            let json = try JSONSerialization.jsonObject(with: Data(contentsOf: meta)) as! [String: Any]
            precondition((json["global"] as! [String: Any])["scopedesk:start_residual_s"] == nil)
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
        try preciseTimes(in: root)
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
        print("SigMF formats, metadata, precise page timing, boundaries, checksum, root isolation and round trips passed")
    }
}
