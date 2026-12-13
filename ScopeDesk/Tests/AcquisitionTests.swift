import Foundation

/// Standalone, offline. The only child process is this test executable.
@main
enum AcquisitionTests {
    static func check(_ result: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        if try !result() { throw ScopeError("AcquisitionTests.swift:\(line) check failed") }
    }

    static func rejects<T>(_ operation: @autoclosure () throws -> T, line: UInt = #line) throws {
        do { _ = try operation() }
        catch { return }
        throw ScopeError("AcquisitionTests.swift:\(line) invalid input accepted")
    }

    static func frames() throws {
        let metadata = ScopeFrame.Metadata(format: "math", origin: "simulation", totalSamples: 7)
        let frame = try ScopeFrame(channels: ["M", "N"], values: ["M": [1, 2, 3], "N": [4, 5, 6]],
                                   unit: "V·s", startS: -0.75, intervalS: 0.25, source: "test",
                                   first: 4, metadata: metadata)
        try check(try JSONDecoder().decode(ScopeFrame.Metadata.self, from: json(metadata)) == metadata)
        let page = try frame.slice(1..<3, channels: ["N", "M"])
        try check(page.first == 5 && page.startS == -0.5 && page.count == 2 && page.metadata == metadata)
        try check(String(decoding: page.csv(), as: UTF8.self) == "time_s,N_V·s,M_V·s\n-0.5,5,2\n-0.25,6,3\n")
        try check(try page.slice(1..<2, channels: ["N"]).values == ["N": [6]])
        try rejects(frame.slice(1..<1))
        try rejects(frame.slice(-1..<1))
        try rejects(frame.slice(1..<4))
        try rejects(frame.slice(0..<2, channels: ["M", "M"]))
        try rejects(frame.slice(0..<2, channels: []))
        try rejects(frame.slice(0..<2, channels: ["A0"]))
        func make(_ values: [Double] = [1, 2], name: String = "M", unit: String = "V/s",
                  offset: Int = 0, time: Double? = 0, step: Double? = 1) throws -> ScopeFrame {
            try ScopeFrame(channels: [name], values: [name: values], unit: unit, startS: time, intervalS: step,
                           source: "test", first: offset, metadata: metadata)
        }
        for unit in ["1", "V²", "V/s", "V·s", "code²", "word × s"] { _ = try make(unit: unit) }
        for unit in ["V,extra", "V\ncode", "V\t", "", " ", "\"V\"", "=2+2"] { try rejects(make(unit: unit)) }
        for name in ["A1,B0", "=SUM", "X\nY", ""] { try rejects(make(name: name)) }
        try rejects(make([]))
        try rejects(make([.nan]))
        try rejects(make([.infinity]))
        try rejects(make(offset: -1))
        try rejects(make(offset: 6))
        try rejects(make(offset: .max))
        try rejects(make(time: nil))
        try rejects(make(step: nil))
        try rejects(make(step: 0))
        try rejects(make(time: 1e30))
        try rejects(make(step: .leastNonzeroMagnitude))
    }

    static func simulation() throws {
        let demo = try ScopeFrame.simulate()
        try check(demo.channels == ScopeSettings.names && demo.metadata.origin == "simulation")
        try check(demo.count == 8192 && demo.intervalS == 1e-6 && demo.startS == 0 && demo.unit == "V")
        var settings = ScopeSimulation(rateHz: 8, samples: 8, channels: ["A0": .init(frequencyHz: 1, endHz: 2, sweepS: 0.5)])
        func samples(_ shape: ScopeSimulation.Shape) throws -> [Double] {
            settings.channels["A0"]?.shape = shape
            return try ScopeFrame.simulate(settings).values["A0"]!
        }
        try check(try samples(.triangle) == [-1, -0.5, 0, 0.5, 1, 0.5, 0, -0.5])
        try check(try samples(.square) == [1, 1, 1, 1, -1, -1, -1, -1])
        try check(try samples(.pulse) == [1, 1, 0, 0, 0, 0, 0, 0])
        try check(try samples(.sawtooth) == [-1, -0.75, -0.5, -0.25, 0, 0.25, 0.5, 0.75])
        let sine = try samples(.sine)
        try check(abs(sine[2] - 1) < 1e-12 && abs(sine[6] + 1) < 1e-12)
        let sweep = try samples(.sweep)
        for n in 0..<8 {
            let t = Double(n % 4) / 8
            let cycles = Double(n / 4) * 0.75 + t + t * t
            try check(abs(sweep[n] - sin(2 * .pi * cycles)) < 1e-12)
        }
        settings.channels["A0"]?.phaseDeg = -90
        settings.channels["A0"]?.amplitudeV = 2
        settings.channels["A0"]?.offsetV = 0.4
        try check(abs(try samples(.sine)[0] + 1.6) < 1e-12)
        try check(try samples(.dc) == Array(repeating: 0.4, count: 8))

        for shape in ScopeSimulation.Shape.allCases {
            let input = ScopeSimulation.Signal(shape: shape, frequencyHz: 131, amplitudeV: 0.8, phaseDeg: 37,
                                               duty: 0.6, noiseV: 0.01, endHz: 311, sweepS: 0.023)
            var config = ScopeSimulation(rateHz: 2_048, samples: 511, channels: ["A0": input, "B1": input])
            let full = try ScopeFrame.simulate(config, first: 1_233)
            try check(full.values["A0"] != full.values["B1"])
            config.channels.removeValue(forKey: "A0")
            config.samples = 147
            let tail = try ScopeFrame.simulate(config, first: 1_597)
            try check(tail.values["B1"] == Array(full.values["B1"]!.suffix(147)))
            try check(tail.startS == 1_597 / 2_048.0 && tail.first == 1_597 && tail.metadata.totalSamples == 1_744)
            let peak = shape == .nrz ? 0.8 * 1.06 + 0.01 : shape == .audio ? 0.8 * 1.015 + 0.01 : 0.81
            try check(tail.values["B1"]!.allSatisfy { abs($0) <= peak })
            config.seed = .max
            try check(try ScopeFrame.simulate(config, first: 1_597).values != tail.values)
        }
        try rejects(ScopeFrame.simulate(first: -1))
        try rejects(ScopeFrame.simulate(first: .max))
        try rejects(ScopeSimulation(samples: 0).validate())
        try rejects(ScopeSimulation(samples: 2_000_001).validate())
        try rejects(ScopeSimulation(rateHz: .nan).validate())
        try rejects(ScopeSimulation(channels: [:]).validate())
        try rejects(ScopeSimulation(channels: ["C1": .init()]).validate())
        let invalid: [ScopeSimulation.Signal] = [
            .init(shape: .audio, frequencyHz: 200_000),
            .init(frequencyHz: 0), .init(frequencyHz: 500_000), .init(amplitudeV: -1), .init(noiseV: -1),
            .init(phaseDeg: .infinity), .init(shape: .pulse, duty: 1), .init(shape: .pulse, duty: 0),
            .init(shape: .pwm, duty: 0), .init(shape: .pwm, duty: 1), .init(shape: .pwm, duty: .nan),
            .init(shape: .nrz, frequencyHz: 250_000.01), .init(shape: .nrz, frequencyHz: 0),
            .init(shape: .sweep, endHz: 500_000), .init(shape: .sweep, sweepS: 1e-7)
        ]
        for signal in invalid { try rejects(ScopeSimulation(channels: ["B0": signal]).validate()) }
    }

    static func modulatedSignals() throws {
        let pwm = ScopeSimulation.Signal(shape: .pwm, frequencyHz: 10_000, amplitudeV: 3.3, duty: 0.5)
        let nrz = ScopeSimulation.Signal(shape: .nrz, frequencyHz: 25_000, amplitudeV: 1.65, offsetV: 1.65)
        let config = ScopeSimulation(channels: ["A0": pwm, "A1": nrz])
        let frame = try ScopeFrame.simulate(config)
        let pulses = frame.values["A0"]!, data = frame.values["A1"]!
        try check(frame.metadata.details["A0"] == "pwm" && frame.metadata.details["A1"] == "nrz")
        try check(try JSONDecoder().decode(ScopeSimulation.self, from: json(config)) == config)
        try check(pulses.allSatisfy { $0 == 0 || $0 == 3.3 })
        try check(pulses.prefix(3200).elementsEqual(pulses[3200..<6400]))
        func widths(_ values: [Double]) -> [Int] {
            (0..<32).map { i in values[(100 * i)..<(100 * i + 100)].prefix { $0 > 0 }.count }
        }
        let duty = widths(pulses)
        try check(duty[0] == 50 && duty[8] == 80 && duty[16] == 50 && duty[24] == 20)
        for i in 0..<32 {
            let expected = 50 + 30 * sin(2 * .pi * Double(i) / 32)
            try check(abs(Double(duty[i]) - expected) <= 1)
        }
        var settings = config
        settings.channels["A0"]?.duty = 0.15
        let narrow = widths(try ScopeFrame.simulate(settings).values["A0"]!)
        try check(narrow[0] == 15 && narrow.min() == 6 && narrow.max() == 24)

        // Independent serial recurrence and complete PRBS7 state coverage.
        try check(data.dropFirst(5080).elementsEqual(data.prefix(data.count - 5080)))
        let bits = (0..<127).map { data[40 * $0 + 20] == 3.3 ? 1 : 0 }
        try check(bits.reduce(0, +) == 64)
        try check(bits.prefix(32).map(String.init).joined() == "11111110000001000001100001010001")
        var patterns = Set<Int>()
        for i in 0..<127 {
            try check(bits[(i + 7) % 127] == bits[i] ^ bits[(i + 1) % 127])
            let state = (0..<7).reduce(0) { $0 * 2 + bits[(i + $1) % 127] }
            patterns.insert(state)
            try check(data[40 * i + 20] == Double(bits[i]) * 3.3)
        }
        try check(patterns.count == 127 && !patterns.contains(0))
        try check(data.allSatisfy { abs($0 - 1.65) <= 1.65 * 1.06 })
        try check(data.min()! < -0.04 && data.max()! > 3.34)
        var jitter = [Double]()
        for i in 1..<127 where bits[i - 1] != bits[i] {
            let boundary = i * 40
            func crossing(_ fraction: Double) throws -> Double {
                let threshold = (bits[i] == 1 ? fraction : 1 - fraction) * 3.3
                for j in (boundary - 10)..<(boundary + 10) {
                    let a = data[j], b = data[j + 1]
                    if a != b && (a - threshold) * (b - threshold) <= 0 {
                        return (Double(j - boundary) + (threshold - a) / (b - a)) / 40
                    }
                }
                throw ScopeError("No NRZ transition near sample \(boundary)")
            }
            let edge = try crossing(0.9) - crossing(0.1)
            try check((0.196...0.206).contains(edge))
            jitter.append(try crossing(0.5))
        }
        try check(jitter.min()! < -0.019 && jitter.max()! > 0.019 && jitter.allSatisfy { abs($0) < 0.021 })

        settings = config
        settings.channels["A0"]?.phaseDeg = -90
        settings.channels["A1"]?.phaseDeg = -90
        let delayed = try ScopeFrame.simulate(settings)
        try check(delayed.values["A0"]!.dropFirst(25).elementsEqual(pulses.dropLast(25)))
        let shifted = zip(delayed.values["A1"]!.dropFirst(10), data.dropLast(10))
        try check(shifted.allSatisfy { abs($0 - $1) < 1e-12 })
        settings.seed = .max
        try check(try ScopeFrame.simulate(settings).values == delayed.values)

        // A switch of page size, seed or requested channels cannot reset the
        // pattern. Noise varies by seed, and averaging preserves the clean eye.
        settings.channels["A1"]?.noiseV = 0.04
        let noisy = try ScopeFrame.simulate(settings)
        let clean = delayed.values["A1"]!
        let raw = noisy.values["A1"]!
        try check(raw != clean && zip(raw, clean).allSatisfy { abs($0 - $1) <= 0.04 })
        var mean = [Double](repeating: 0, count: clean.count)
        for shot in 0..<8 {
            settings.seed = UInt64(shot)
            let samples = try ScopeFrame.simulate(settings).values["A1"]!
            for j in samples.indices { mean[j] += samples[j] / 8 }
        }
        func error(_ values: [Double]) -> Double {
            zip(values, clean).reduce(0) { $0 + ($1.0 - $1.1) * ($1.0 - $1.1) }
        }
        try check(error(mean) < error(raw) / 4)
        settings.seed = .max
        for range in [0..<573, 573..<5080, 5080..<8192] {
            settings.samples = range.count
            let page = try ScopeFrame.simulate(settings, first: range.lowerBound)
            try check(try page.values == noisy.slice(range).values)
        }
        settings = config
        settings.samples = 81
        let far = (1 << 50) + 73
        let record = try ScopeFrame.simulate(settings, first: far)
        try check(try record.values["A0"] == ScopeFrame.simulate(settings, first: far % 3200).values["A0"])
        try check(try record.values["A1"] == ScopeFrame.simulate(settings, first: far % 5080).values["A1"])
        settings.channels["A1"]?.frequencyHz = 250_000
        settings.channels["A1"]?.phaseDeg = -.greatestFiniteMagnitude
        settings.channels["A0"]?.duty = Double(1).nextDown
        _ = try ScopeFrame.simulate(settings)
        settings.channels["A0"]?.frequencyHz = .leastNonzeroMagnitude
        settings.channels["A1"]?.frequencyHz = .leastNonzeroMagnitude
        _ = try ScopeFrame.simulate(settings)
    }

    static func files(_ dir: URL) throws {
        let csv = dir.appendingPathComponent("voltage.CSV")
        try Data("time_s,B0,A1\n-1,0,-2\n0,10,3\n1,-10,2\n2,11,9\n".utf8).write(to: csv)
        let partial = try ScopeFrame.load(csv, first: 1, limit: 10)
        try check(partial.channels == ["A1", "B0"] && partial.values["B0"] == [10, -10, 11])
        try check(partial.metadata.totalSamples == 4 && partial.startS == 0 && partial.intervalS == 1)
        try check(partial.first == 1 && partial.unit == "V" && partial.source == "voltage.CSV")
        try rejects(ScopeFrame.load(csv, raw: true))
        try rejects(ScopeFrame.load(csv, record: 2))
        try rejects(ScopeFrame.load(csv, first: .max))
        try rejects(ScopeFrame.load(csv, first: -1))
        try rejects(ScopeFrame.load(csv, limit: 0))
        try rejects(ScopeFrame.load(csv, limit: .max))
        try partial.csv().write(to: csv)
        try check(try ScopeFrame.load(csv).values == partial.values)
        try Data("time_s,A0\n-2,0\n0,1\n1,2\n".utf8).write(to: csv)
        try rejects(ScopeFrame.load(csv))
        let file = dir.appendingPathComponent("digitizer.json")
        let text = #"{"startS":-1,"intervalS":0.5,"channels":{"A1":{"gain":-0.25,"offset":2,"codes":[1,4,-8]}}}"#
        try Data(text.utf8).write(to: file)
        let volts = try ScopeFrame.load(file)
        try check(volts.unit == "V" && volts.values == ["A1": [1.75, 1, 4]])
        let raw = try ScopeFrame.load(file, first: 1, limit: 1, raw: true)
        try check(raw.unit == "code" && raw.values == ["A1": [4]] && raw.startS == -0.5)
        try check(raw.metadata.totalSamples == 3 && raw.intervalS == 0.5)
        try check(String(decoding: raw.csv(), as: UTF8.self) == "time_s,A1_code\n-0.5,4\n")
        try rejects(ScopeFrame.load(file, first: .max, raw: true))
        try rejects(ScopeFrame.load(file, record: 2))
        try Data(text.replacingOccurrences(of: "-0.25", with: "0").utf8).write(to: file)
        try rejects(ScopeFrame.load(file, raw: true))
        try rejects(ScopeFrame.load(file))
        try rejects(ScopeFrame.load(dir))
    }

    static func exportedCSV(_ dir: URL) throws {
        let url = dir.appendingPathComponent("export.csv")
        func write(_ text: String) throws { try Data(text.utf8).write(to: url) }
        try write("sample,A0_code,B1_code\n1050,-32768,0\n1051,-1,1\n1052,0,32767\n")
        let page = try ScopeFrame.load(url, first: 1, limit: 2)
        try check(page.first == 1051 && page.values == ["A0": [-1, 0], "B1": [1, 32767]])
        try check(page.metadata.totalSamples == 1053 && page.metadata.details["availableSamples"] == "3")
        try check(page.metadata.details["firstSample"] == "1050" && page.startS == nil && page.intervalS == nil)
        try page.csv().write(to: url)
        let back = try ScopeFrame.load(url, raw: true)
        try check(back.first == page.first && back.values == page.values && back.intervalS == nil)
        try write("\u{feff}time_s,A0_code\r\n0.1,-2\r\n0.2,0\r\n0.3,5\r\n")
        let timed = try ScopeFrame.load(url, first: 1, limit: 1)
        try check(abs(timed.startS! - 0.2) < 1e-15 && abs(timed.intervalS! - 0.1) < 1e-15)
        try check(timed.unit == "code" && timed.values["A0"] == [0])
        try write("time_s,M_V/s\n-1,-1.75\n-0.5,2.125\n")
        let math = try ScopeFrame.load(url)
        try check(math.metadata.format == "math" && math.unit == "V/s" && math.values["M"] == [-1.75, 2.125])
        try rejects(ScopeFrame.load(url, raw: true))
        try write("sample,FIFO_word\n18,4123456789\n")
        let fifo = try ScopeFrame.load(url)
        try check(fifo.first == 18 && fifo.unit == "word" && fifo.values["FIFO"] == [4123456789])
        for bad in ["sample,A1_code\n10,1\n12,2", "sample,A1_code\n-1,0", "sample,A1_code\n\(Int.max),0",
                    "sample,A1_code,A1_code\n0,0,1", "sample,\n0,1", "sample,FIFO_code\n0,1024",
                    "sample,A0_code\n0,1.5", "sample,B1_code\n0,-32769", "sample,DMA_word\n0,65536",
                    "time_s,FIFO_code\n0,10\n1,11", "time_s,A0_code\n0,0\n1,1\n3,2",
                    "sample,M_V/s\n0,nan", "time_s,M\n0,1", "sample,X_word\n0,12"] {
            try write(bad)
            try rejects(ScopeFrame.load(url, limit: 1))
        }
    }

    static func writeArchive(_ url: URL, continuous: Bool, scaled: Bool) throws {
        var s = ScopeSettings.preset(continuous ? .continuous : .finite)
        // Exercise a known 100 ns time step independently of the live stream preset.
        if continuous { s.minimumRateHz = 10_000_000 }
        for ch in ["A1", "B0", "B1"] { s.channels[ch]?.enabled = false }
        s.samples = continuous ? 1024 : 128
        s.pretrigger = continuous ? 0 : 16
        s.records = continuous ? 1 : 2
        s.trigger = Trigger(mode: .immediate)
        let epoch = CaptureEpoch(id: 9, lockedBoards: ["A"], triggerLine: "", ticksPerSecond: 10_000_000_000,
                                 phaseCorrection: ["A": 0], maxSkewTicks: 0)
        let header = CaptureHeader(origin: .fixture, settings: s, epoch: epoch, rateHz: try s.plan().candidateRateHz,
                                   scales: scaled ? ["A0": .init(gain: 0.25, offset: -2)] : nil)
        let writer = try CaptureWriter(url, header: header)
        for i in 0...1 {
            let n = continuous && i == 1 ? 7 : s.samples
            let values = (0..<n).map { Int16(i * s.samples + $0 - 10).littleEndian }
            let part = CapturePart(board: "A", epochID: epoch.id, sequence: UInt64(i), record: continuous ? 0 : i,
                                   offset: continuous ? UInt64(i * s.samples) : 0, points: n,
                                   triggerTick: continuous ? 100 : UInt64(100 + i),
                                   referenceLocked: true, end: i == 1, bytes: values.withUnsafeBytes { Data($0) })
            try writer.receive(part)
        }
        _ = try writer.finish()
    }

    static func archives(_ dir: URL) throws {
        let url = dir.appendingPathComponent("finite.pxcap")
        try writeArchive(url, continuous: false, scaled: true)
        let volts = try ScopeFrame.load(url, record: 2, first: 16, limit: 3)
        try check(volts.startS == 0 && volts.count == 3 && volts.first == 16 && volts.intervalS == 1 / 2.5e9)
        try check(volts.metadata.record == 2 && volts.metadata.records == 2 && volts.metadata.totalSamples == 128)
        try check(volts.metadata.origin == "fixture" && volts.metadata.details["triggerTickA"] == "101")
        try check(volts.metadata.details["sha256"]?.count == 64 && volts.metadata.details["hasScale"] == "true")
        try check(volts.unit == "V" && volts.values == ["A0": [31.5, 31.75, 32]])
        let codes = try ScopeFrame.load(url, record: 2, first: 16, limit: 3, raw: true)
        try check(codes.unit == "code" && codes.values == ["A0": [134, 135, 136]])
        try check(codes.intervalS == volts.intervalS && codes.startS == volts.startS)
        try rejects(ScopeFrame.load(url, record: 3))
        try rejects(ScopeFrame.load(url, first: 128))
        var bad = try Data(contentsOf: url)
        bad[bad.count - 33] ^= 1
        try bad.write(to: url)
        try rejects(ScopeFrame.load(url, record: 1, limit: 1))
        let continuous = dir.appendingPathComponent("continuous.pxcap")
        try writeArchive(continuous, continuous: true, scaled: false)
        let last = try ScopeFrame.load(continuous, first: 1_023)
        try check(last.metadata.totalSamples == 1_031 && last.count == 8 && last.metadata.records == 1)
        try check(last.values["A0"] == (1013...1020).map(Double.init) && last.unit == "code")
        try check(last.intervalS == 1e-7 && last.startS == 1_023 / 1e7)
        let csv = dir.appendingPathComponent("archive-raw.csv")
        try CaptureArchive.raw(continuous, first: 1_023).csv().write(to: csv)
        let exported = try ScopeFrame.load(csv)
        try check(exported.first == last.first && exported.values == last.values && exported.intervalS == nil)
        try last.csv().write(to: csv)
        let timed = try ScopeFrame.load(csv)
        try check(timed.values == last.values && timed.startS == last.startS && abs(timed.intervalS! - 1e-7) < 1e-18)
    }

    static func diagnostics(_ dir: URL) throws {
        let file = dir.appendingPathComponent("capture.csv")
        let normal = (0..<96).map { 473 + ($0 % 5) }
        let raw = normal.map { UInt32($0 ^ 512) | 0x83000000 }
        let header = "card,source,sequence,index,word,code10"
        let rows = (0..<96).map { "A,normal,3,\($0),\(raw[$0]),\(normal[$0])" }
        let text = "\u{feff}" + ([header] + rows).joined(separator: "\r\n") + "\r\n"
        try Data(text.utf8).write(to: file)
        let fifo = try ScopeFrame.load(file, first: 2, limit: 2)
        try check(fifo.unit == "code" && fifo.values == ["FIFO": [475, 476]])
        try check(fifo.metadata.details["sequence"] == "3" && fifo.metadata.totalSamples == 96)
        try check(fifo.startS == nil && fifo.intervalS == nil && fifo.first == 2)
        try check(String(decoding: fifo.csv(), as: UTF8.self) == "sample,FIFO_code\n2,475\n3,476\n")
        let words = try ScopeFrame.load(file, raw: true)
        try check(words.unit == "word" && words.values["FIFO"] == raw.map(Double.init))
        let exported = dir.appendingPathComponent("fifo-export.csv")
        try fifo.csv().write(to: exported)
        try check(try ScopeFrame.load(exported).first == 2)
        try words.csv().write(to: exported)
        try check(try ScopeFrame.load(exported).values == words.values)
        try rejects(ScopeFrame.load(file, record: 2))
        for mutation in ["A,normal,3,94,9,1", rows[0], "B,normal,3,95,\(raw[95]),\(normal[95])",
                         "A,normal,3,95,4294967295,511", "A,normal,3,95,1,100"] {
            try Data(text.replacingOccurrences(of: rows[95], with: mutation).utf8).write(to: file)
            try rejects(ScopeFrame.load(file, first: 0, limit: 1))
        }
        let flash = (0..<96).map { $0 / 4 % 11 == $0 % 4 ? 341 : 1023 }
        let v12 = (0..<96).map { "B,internalFlash11,\($0),\(flash[$0] ^ 512),\(flash[$0])" }
        let legacy = (["card,source,index,word,code10"] + v12).joined(separator: "\n")
        try Data(legacy.utf8).write(to: file)
        let pattern = try ScopeFrame.load(file)
        try check(pattern.values["FIFO"] == flash.map(Double.init) && pattern.metadata.details["card"] == "B")
        let corrupt = legacy.replacingOccurrences(of: "95,511,1023", with: "95,853,341")
        try Data(corrupt.utf8).write(to: file)
        try rejects(ScopeFrame.load(file))
        let sequences = [",32768", "0,33280", "0,32256", ",32768", "1,33280", "1,32256", ",32768"]
        var response = "card,sequence,offsetChannel,offsetCode,index,lane,word,code10\n"
        for (r, params) in sequences.enumerated() {
            for i in 0..<96 { response += "B,\(r + 1),\(params),\(i),\(i % 4),\(raw[i]),\(normal[i])\n" }
        }
        try Data(response.utf8).write(to: file)
        let selected = try ScopeFrame.load(file, record: 5)
        try check(selected.metadata.records == 7 && selected.metadata.record == 5)
        let separated = try selected.splittingLanes()
        try check(separated.metadata.record == 5 && separated.metadata.records == 7 && separated.count == 24)
        try check(separated.channels == ScopeFrame.laneNames && separated.intervalS == nil && separated.unit == "code")
        for i in 0..<96 {
            try check(separated.values["L\(i % 4)"]?[i / 4] == Double(normal[i]))
        }
        try separated.csv().write(to: exported)
        try check(try ScopeFrame.load(exported).values == separated.values)
        try rejects(separated.splittingLanes())
        try rejects(selected.slice(2..<6).splittingLanes())
        try rejects(selected.slice(0..<9).splittingLanes())
        try check(selected.metadata.details["offsetChannel"] == "1" && selected.metadata.details["offsetCode"] == "33280")
        try Data(response.replacingOccurrences(of: "B,7,,32768,95,3,", with: "B,7,,32768,95,1,").utf8).write(to: file)
        try rejects(ScopeFrame.load(file, record: 1))

        let report: [String: Any] = [
            "card": "A", "registryID": "0x1234", "verified": true, "released": true,
            "comparatorRestored": true, "pciRestored": true, "wordsRead": 96,
            "source": "normal", "sequence": 3, "rawWords": raw, "codes": normal
        ]
        func mock(_ values: [String: Any], _ kind: ScopeCacheKind = .normal, card: String = "A") throws -> ScopeFrame {
            try ScopeFrame.decodeCache(JSONSerialization.data(withJSONObject: values), card: card, kind: kind)
        }
        let cached = try mock(report)
        let saved = dir.appendingPathComponent("report.json")
        try JSONSerialization.data(withJSONObject: report).write(to: saved)
        let reloaded = try ScopeFrame.load(saved)
        try check(reloaded.metadata.origin == "file" && reloaded.source == "report.json" && reloaded.values == cached.values)
        try check(try ScopeFrame.load(saved, raw: true).values["FIFO"] == raw.map(Double.init))
        try check(cached.metadata.origin == "cache" && cached.metadata.details["registryID"] == "0x1234")
        try check(cached.values["FIFO"] == normal.map(Double.init) && cached.intervalS == nil)
        try rejects(mock(report, card: "B"))
        try rejects(mock(report, .pattern))
        let invalid: [String: Any] = [
            "card": "C", "registryID": "0x0", "verified": false, "released": false,
            "comparatorRestored": false, "pciRestored": false, "error": "incomplete",
            "source": "offsetResponse", "wordsRead": 95, "rawWords": [99], "codes": flash, "sequence": 65
        ]
        for (key, value) in invalid {
            var changed = report
            changed[key] = value
            try rejects(mock(changed))
        }
        var patternReport = report
        patternReport["source"] = "internalFlash11"
        patternReport["sequence"] = 0
        patternReport["rawWords"] = flash.map { $0 ^ 512 }
        patternReport["codes"] = flash
        patternReport["patternMatched"] = true
        try check(try mock(patternReport, .pattern).values == pattern.values)

        let dma = dir.appendingPathComponent("dma.raw")
        let symbols: [UInt16] = (0..<512).map { $0 / 4 % 11 == $0 % 4 ? 54592 : 32704 }
        let bytes = symbols.map(\.littleEndian).withUnsafeBytes { Data($0) }
        try bytes.write(to: dma)
        let transfer = try ScopeFrame.load(dma)
        try check(transfer.values["DMA"] == symbols.map(Double.init) && transfer.unit == "word")
        try check(transfer.startS == nil && transfer.intervalS == nil && transfer.metadata.details["card"] == nil)
        try transfer.csv().write(to: exported)
        try check(try ScopeFrame.load(exported).values == transfer.values)
        try bytes.dropLast().write(to: dma)
        try rejects(ScopeFrame.load(dma))
        var reportDMA: [String: Any] = [
            "card": "A", "registryID": "0x1234", "verified": true, "transferVerified": true,
            "observedBytes": 1024, "internalPatternVerified": true, "testEncoding": "signed10Left",
            "rawWords16": symbols
        ]
        let loaded = try mock(reportDMA, .dma)
        try check(loaded.values == transfer.values && loaded.metadata.details["testEncoding"] == "signed10Left")
        reportDMA["transferVerified"] = false
        try rejects(mock(reportDMA, .dma))
        reportDMA["transferVerified"] = true
        reportDMA["rawWords16"] = Array(symbols.dropLast()) + [1]
        try rejects(mock(reportDMA, .dma))
        let long: [UInt16] = (0..<2048).map { $0 / 4 % 11 == $0 % 4 ? 54592 : 32704 }
        try long.map(\.littleEndian).withUnsafeBytes { Data($0) }.write(to: dma)
        let full = try ScopeFrame.load(dma)
        try check(full.count == 2048 && full.values["DMA"] == long.map(Double.init))
        let group = try full.slice(200..<280).splittingLanes()
        try check(group.first == 50 && group.count == 20 && group.metadata.totalSamples == 512)
        try check(group.metadata.details["layout"] == "stride4" && group.values["L3"]?[19] == Double(long[279]))
        try group.csv().write(to: exported)
        let lanePage = try ScopeFrame.load(exported, first: 8)
        try check(lanePage.first == 58 && lanePage.values == group.slice(8..<20).values)
        try check(lanePage.metadata.details["layout"] == "stride4" && lanePage.unit == "word")
        reportDMA["rawWords16"] = long
        try rejects(mock(reportDMA, .dma))
        reportDMA["observedBytes"] = 4096
        reportDMA["transferLimit"] = 4096
        reportDMA["record"] = 2
        reportDMA["slotStartBytes"] = 16384
        try JSONSerialization.data(withJSONObject: reportDMA).write(to: saved)
        let page = try ScopeFrame.load(saved, first: 2032, limit: 512)
        try check(page.first == 2032 && page.count == 16 && page.values["DMA"] == long.suffix(16).map(Double.init))
        try check(page.metadata.origin == "file" && page.metadata.details["dmaRecord"] == "2" && page.intervalS == nil)
        reportDMA["slotStartBytes"] = 262144
        try check(try mock(reportDMA, .dma).metadata.details["slotStartBytes"] == "262144")
        let failures: [String: Any] = ["slotStartBytes": 0, "record": 3, "transferLimit": 1024,
                                       "error": "incomplete", "rawWords16": Array(long.dropLast()) + [1]]
        for (key, value) in failures {
            var changed = reportDMA
            changed[key] = value
            try JSONSerialization.data(withJSONObject: changed).write(to: saved)
            try rejects(ScopeFrame.load(saved, limit: 1))
        }
        try rejects(ScopeFrame.decodeCache(Data(repeating: 0, count: 1_048_577), card: "A", kind: .dma))

        // Normal ADC reports have no pattern encoding. Verify actual wire
        // values even when the JSON booleans claim a successful transfer.
        let adcWords: [UInt16] = (0..<2048).map { UInt16($0 % 1024) << 6 }
        var adc = reportDMA
        adc["internalPatternVerified"] = false
        adc["testEncoding"] = nil
        adc["normalADC"] = true
        adc["signed10Aligned"] = true
        adc["distinctWords"] = 1024
        adc["rawWords16"] = adcWords
        let normalDMA = try mock(adc, .dma)
        try check(normalDMA.unit == "code" && normalDMA.metadata.details["source"] == "normalADC")
        try check(normalDMA.values["DMA"]?[511] == 511 && normalDMA.values["DMA"]?[512] == -512)
        try check(normalDMA.values["DMA"]?.last == -1 && normalDMA.intervalS == nil)
        try JSONSerialization.data(withJSONObject: adc).write(to: saved)
        try check(try ScopeFrame.load(saved, raw: true).values["DMA"] == adcWords.map(Double.init))
        for capture in [normalDMA, try normalDMA.slice(508..<520).splittingLanes()] {
            try capture.csv().write(to: exported)
            let back = try ScopeFrame.load(exported)
            try check(back.values == capture.values && back.first == capture.first && back.unit == "code")
            try check(back.metadata.details["encoding"] == "signed10" && back.csv() == capture.csv())
        }
        for invalid in ["sample,DMA_signed10\n0,512\n", "sample,L1_signed10\n0,-513\n", "sample,L2_code\n0,-1\n",
                        "sample,FIFO_signed10\n0,0\n", "time_s,DMA_signed10\n0,0\n1,5\n"] {
            try Data(invalid.utf8).write(to: exported)
            try rejects(ScopeFrame.load(exported))
        }
        for pair: (String, Any) in [("distinctWords", 2), ("testEncoding", "signed10Left"),
                                    ("normalADC", false), ("internalPatternVerified", true), ("signed10Aligned", false),
                                    ("rawWords16", Array(adcWords.dropLast()) + [1])] {
            var bad = adc
            bad[pair.0] = pair.1
            try rejects(mock(bad, .dma))
        }
        adc["rawWords16"] = long
        adc["distinctWords"] = 2
        try rejects(mock(adc, .dma))
        adc["rawWords16"] = Array(repeating: 0, count: 2048)
        adc["distinctWords"] = 1
        try rejects(mock(adc, .dma))
    }

    static func dmaWindows(_ dir: URL) throws {
        let file = dir.appendingPathComponent("window.raw")
        let pattern: [UInt16] = (0..<8320).map { $0 / 4 % 11 == $0 % 4 ? 54592 : 32704 }
        let wire = pattern.map(\.littleEndian).withUnsafeBytes { Data($0) }
        try wire.write(to: file)
        let tail = try ScopeFrame.load(file, first: 8192).splittingLanes()
        try check(tail.count == 32 && tail.first == 2048 && tail.metadata.totalSamples == 2080)
        try check(tail.values["L3"]?.last == Double(pattern.last!) && tail.metadata.details["windowStartBytes"] == nil)
        try wire.dropLast(8).write(to: file)
        try rejects(ScopeFrame.load(file))
        let report: [String: Any] = [
            "card": "B", "registryID": "0x1234", "verified": true, "transferVerified": true,
            "observedBytes": 16640, "transferLimit": 16640, "descriptorBytes": 65536, "inputBufferBytes": 65536,
            "record": 2, "slotStartBytes": 262144, "slotOffsetBytes": 1920, "changedWords64": 2080,
            "internalPatternVerified": true, "testEncoding": "signed10Left", "rawWords16": pattern
        ]
        func decode(_ changes: [String: Any?] = [:]) throws -> ScopeFrame {
            var values = report
            for (key, value) in changes { values[key] = value }
            return try ScopeFrame.decodeCache(JSONSerialization.data(withJSONObject: values), card: "B", kind: .dma)
        }
        let frame = try decode()
        try check(frame.count == pattern.count && frame.unit == "word" && frame.intervalS == nil)
        try check(frame.metadata.details["windowStartBytes"] == "264064" && frame.metadata.details["dmaRecord"] == "2")
        let first = try decode(["record": 1, "slotStartBytes": 0, "slotOffsetBytes": 0])
        try check(first.metadata.details["windowStartBytes"] == "0" && first.values == frame.values)
        let boundary = try decode(["slotOffsetBytes": 262144 - 16640])
        try check(boundary.metadata.details["windowStartBytes"] == "507648")
        for offset in [-128, 1, 1921, 262144 - 16640 + 128, Int.max - 127] {
            try rejects(decode(["slotOffsetBytes": offset]))
        }
        for key in ["record", "slotStartBytes", "slotOffsetBytes", "changedWords64", "transferLimit",
                    "descriptorBytes", "inputBufferBytes"] {
            try rejects(decode([key: nil]))
        }
        for change: [String: Any?] in [["slotStartBytes": 16384], ["changedWords64": 2079], ["inputBufferBytes": 16384],
                                       ["descriptorBytes": 16384], ["transferLimit": 4096],
                                       ["rawWords16": Array(pattern.dropLast())],
                                       ["rawWords16": Array(pattern.dropLast()) + [54592]]] {
            try rejects(decode(change))
        }
        let adcWords: [UInt16] = (0..<8320).map { UInt16($0 % 1024) << 6 }
        let adc = try decode(["internalPatternVerified": false, "testEncoding": nil, "normalADC": true,
                              "signed10Aligned": true, "distinctWords": 1024, "rawWords16": adcWords]).splittingLanes()
        try check(adc.count == 2080 && adc.values["L3"]?.last == 127 && adc.values["L0"]?[128] == -512)
        try check(adc.metadata.details["slotOffsetBytes"] == "1920" && adc.intervalS == nil)
    }

    static func transport() throws {
        for card in ["A", "B"] {
            for kind in ScopeCacheKind.allCases {
                let arguments = try kind.arguments(card: card)
                try check(arguments == (kind == .dma ? ["dma-wave", card] : ["fifo", card, kind.rawValue]))
                try check(ScopeHost.accepts(arguments))
            }
        }
        try rejects(ScopeCacheKind.dma.arguments(card: "A extra"))
        for args in [[], ["activate"], ["single-c", "0x12"], ["single-a", "0"], ["fifo", "B", "pattern", "out.csv"],
                     ["dma-wave-a-once", "0x10"], ["status", "dump"], ["fifo", "C", "normal"]] {
            try check(!ScopeHost.accepts(args))
        }
        // The mock produces more than one pipe buffer on both streams. A
        // wait-before-read implementation would deadlock.
        func child(_ argument: String) -> Process {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
            task.arguments = [argument]
            return task
        }
        try check(try ScopeHost.collect(child("pipes")) == Data(repeating: 72, count: 262_144))
        try check(try ScopeHost.collect(child("status")) == Data("{}".utf8))
        try rejects(ScopeHost.collect(child("error")))
        try rejects(ScopeHost.collect(child("large")))
        try rejects(ScopeHost.collect(child("timeout"), timeout: 0.05))
    }

    static func history() throws {
        let base = URL(fileURLWithPath: "docs")
        let fm = FileManager.default
        for card in ["A", "B"] {
            var paths = ["v12-\(card)-pattern.csv", "v13/v13-\(card)-normal-1.csv", "v13/v13-\(card)-pattern.csv",
                         "v14/v14-\(card)-normal-1.csv", "v14/v14-\(card)-pattern.csv", "v14/v14-\(card)-response.csv",
                         "v28-\(card)-wave.raw", "v31-\(card)-wave.raw"]
            for version in 35...45 {
                paths += ["v\(version)-\(card)-wave.raw", "v\(version)-\(card)-wave2.raw"]
            }
            for path in paths where fm.fileExists(atPath: base.appendingPathComponent(path).path) {
                let input = try ScopeFrame.load(base.appendingPathComponent(path))
                try check(input.intervalS == nil && input.startS == nil)
                if path.hasSuffix(".raw") {
                    let version = Int(path.dropFirst().prefix(2))!
                    let expectedWords = version >= 43 ? 8320 : version == 28 ? 512 : 2048
                    try check(input.unit == "word" && input.count == expectedWords)
                    let report = URL(fileURLWithPath: "build/" + path.replacingOccurrences(of: ".raw", with: ".json"))
                    if fm.fileExists(atPath: report.path) {
                        let checked = try ScopeFrame.load(report, raw: true)
                        try check(checked.values == input.values && checked.metadata.details["card"] == card)
                        if version >= 43 {
                            try check(checked.metadata.details["windowStartBytes"] != nil)
                            try check(try checked.splittingLanes().count == 2080)
                        }
                        if (37...39).contains(version) || checked.metadata.details["source"] == "normalADC" {
                            let codes = try ScopeFrame.load(report)
                            try check(codes.unit == "code" && codes.intervalS == nil && codes.count == expectedWords)
                            let expected = input.values["DMA"]!.map { Double(Int16(bitPattern: UInt16($0)) >> 6) }
                            try check(codes.values["DMA"] == expected)
                            try check(codes.metadata.details["dmaRecord"] == (path.hasSuffix("2.raw") ? "2" : "1"))
                        }
                    }
                }
                else { try check(input.unit == "code" && input.count == 96 && input.metadata.details["card"] == card) }
            }
        }
    }

    static func main() throws {
        switch CommandLine.arguments.dropFirst().first {
        case "pipes":
            FileHandle.standardError.write(Data(repeating: 69, count: 262_144))
            FileHandle.standardOutput.write(Data(repeating: 72, count: 262_144))
            return
        case "status":
            FileHandle.standardOutput.write(Data("{}".utf8))
            exit(2)
        case "error":
            FileHandle.standardError.write(Data("mock failure".utf8))
            exit(1)
        case "large":
            FileHandle.standardOutput.write(Data(repeating: 32, count: 1_048_577))
            return
        case "timeout":
            Thread.sleep(forTimeInterval: 1)
            return
        default:
            break
        }
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try frames()
        try simulation()
        try modulatedSignals()
        try files(root)
        try exportedCSV(root)
        try archives(root)
        try diagnostics(root)
        try dmaWindows(root)
        try transport()
        try history()
        print("ScopeDesk acquisition tests passed")
    }
}
