import Foundation

private final class EventCollector: LogicEventConsumer, @unchecked Sendable {
    var events = [LogicEvent]()
    func consume(_ event: LogicEvent) { events.append(event) }
}

@main enum LogicAnalysisTests {
    static func main() throws {
        var failures = [String]()
        var terms = Set<String>()
        let language = ScopeStrings.shared.language
        let event = LogicEvent(first: 0, count: 8, kind: "data", value: "0xFF", errors: ["crc", "unrecognized"])
        ScopeStrings.shared.language = .simplifiedChinese
        precondition(event.displayKind != event.kind && event.displayErrors.first != event.errors.first)
        precondition(event.displayErrors.last == "unrecognized" && event.displayValue == event.value)
        ScopeStrings.shared.language = .english
        precondition(event.displayKind == "data" && event.displayErrors == ["crc", "unrecognized"])
        ScopeStrings.shared.language = language
        let quiet = !CommandLine.arguments.contains("--verbose")
        func evaluate(_ frame: ScopeFrame, expected: LogicBus?) throws -> LogicDetection {
            let probe = try LogicDetection(frame: frame, range: 0..<frame.count,
                                           channels: frame.channels, settings: LogicOptions())
            if probe.identified?.options.bus != expected || !quiet {
                print(frame.source, probe.candidates.map {
                    "\($0.options.bus.rawValue) \($0.options.names) \($0.confidence) × \($0.total)"
                })
            }
            if probe.identified?.options.bus != expected { failures.append(frame.source) }
            return probe
        }
        for bus in LogicBus.allCases {
            let frame = try ScopeFrame.logicExample(bus)
            let range = 0..<frame.count
            let options = bus.options(channels: frame.channels, example: true)
            let analysis = try LogicAnalysis(frame: frame, range: range, options: options, limit: 1)
            let info = analysis.report
            let collector = EventCollector()
            let streamed = try analysis.input.decode(options, offset: 0, limit: 0, consumer: collector)
            let reference = try analysis.input.decode(options, offset: 0, limit: 4096)
            terms.formUnion(reference.details.keys)
            for item in reference.events {
                terms.insert(item.kind)
                terms.formUnion(item.fields.keys)
            }
            precondition(streamed.events.isEmpty && streamed.total == collector.events.count)
            precondition(collector.events == reference.events && reference.total == info.total, bus.rawValue)
            if !quiet { print(bus.title, frame.count, info.total, info.errorCount, info.baud ?? -1, info.details) }
            guard info.errorCount == 0, info.total > 0, info.events.count == 1,
                  info.confidence > 0.69 else { failures.append(bus.rawValue + " decode"); continue }
            precondition(info.page(offset: 0, limit: 0)?.events.isEmpty == true)
            if info.total > 1 { precondition(info.page(offset: 1, limit: 1) == nil) }
            precondition(info.page(offset: info.total, limit: 1)?.next == nil)
            let json = try JSONEncoder().encode(info)
            precondition(json.count < 8192)
            // Detection cannot use the name of the file, channel labels or any source metadata.
            let names = Array(["D3", "D0", "D2", "D1"].prefix(frame.channels.count))
            let pins = Dictionary(uniqueKeysWithValues: zip(names, frame.channels.map { frame.values[$0]! }))
            let anon = try ScopeFrame(channels: names, values: pins, unit: "V", startS: -1e-6, intervalS: frame.intervalS,
                                      source: "input", first: 64,
                                      metadata: .init(format: "csv", origin: "file", totalSamples: frame.count + 64))
            let result = try evaluate(anon, expected: bus)
            if bus.bipolar || [.swd, .swo, .jtag, .spiflash, .i2creg, .smbus, .pmbus].contains(bus) {
                let scan = try LogicDetection(frame: anon, range: range, channels: Array(names.reversed()), settings: .init())
                guard let picked = scan.identified, picked.options.bus == bus,
                      picked.options.names == names else { failures.append(bus.rawValue + " swapped"); continue }
                if bus == .spiflash { precondition(scan.candidates.contains { $0.options.bus == .spi }) }
                if bus.twoWire { precondition(scan.candidates.contains { $0.options.bus == .i2c }) }
            }
            if bus.bipolar {
                // One differential trace with a DC offset and small noise.
                let samples = zip(pins[names[0]]!, pins[names[1]]!).enumerated().map { i, pair in
                    0.7 + (pair.0 - pair.1) * 2.5 + sin(Double(i)) * 0.05
                }
                let differential = try ScopeFrame(channels: ["D"], values: ["D": samples], unit: "V",
                    startS: 0, intervalS: frame.intervalS, source: "trace",
                    metadata: .init(format: "csv", origin: "file", totalSamples: samples.count))
                let scan = try evaluate(differential, expected: bus)
                guard var choice = scan.identified?.options else { continue }
                precondition(choice.secondary == nil && choice.data == "D")
                choice.threshold = 0.7
                choice.hysteresis = 0.2
                let report = try LogicAnalysis(frame: differential, range: range, options: choice).report
                precondition(report.events == reference.events && report.details["input"] == "bipolar")
                if bus == .arinc429 {
                    choice.inverted = true
                    let opposite = try LogicAnalysis(frame: differential, range: range, options: choice).report
                    precondition(opposite.events[0].fields["label"] == "365" && opposite.errorCount == 0)
                }
            }
            if let picked = result.identified {
                let check = try LogicAnalysis(frame: anon, range: range, options: picked.options).report
                if check.errorCount != 0 || check.total != info.total || check.events.first?.bytes != info.events[0].bytes {
                    failures.append(bus.rawValue + " pins")
                }
            }
            if info.total > 1 {
                precondition(info.next == 1)
                let next = try LogicAnalysis(frame: frame, range: range, options: options, offset: 1, limit: 1)
                precondition(next.report.events[0].first > info.events[0].first && next.report.total == info.total)
            }
            let first = info.events[0].first
            if first > 8 {
                let sub = try LogicAnalysis(frame: frame, range: 3..<frame.count, options: options, limit: 1)
                if sub.report.events.first?.first != first { failures.append(bus.rawValue + " origin") }
            }
        }
        // The launch edge and the short FS pulse can both be inverted.
        // Verify sampled words, not just the protocol label, with a
        // nonstandard wiring order and no demo metadata.
        for mode in [LogicBus.i2s, .lj, .rj, .tdm] {
            let original = try ScopeFrame.logicExample(mode, count: 64 * (mode == .tdm ? 256 : 192), tone: true)
            let setup = mode.options(channels: original.channels, example: true, tone: true)
            let ref = try LogicAnalysis(frame: original, range: 0..<original.count, options: setup, limit: 256).report
            let ws = original.values["B0"]!
            let lines = ["P": original.values["A1"]!.map { 3.3 - $0 },
                         "Q": mode == .tdm ? ws.map { 3.3 - $0 } : ws, "R": original.values["A0"]!]
            let changed = try ScopeFrame(channels: ["P", "Q", "R"], values: lines, unit: "V", startS: 0,
                                         intervalS: original.intervalS, source: "anonymous audio",
                                         metadata: .init(format: "csv", origin: "file", totalSamples: original.count))
            let scan = try evaluate(changed, expected: mode)
            guard let best = scan.identified else { continue }
            precondition(best.options.fallingClock == true && best.evidence["edgeSource"] == "dataTransitions")
            if mode == .tdm {
                precondition(best.options.frameActiveLow == true && best.evidence["polaritySource"] == "shortPulse")
                precondition(best.evidence["delaySource"] == "default" && best.evidence["ambiguity"] == "slotLayout")
            }
            let result = try LogicAnalysis(frame: changed, range: 0..<changed.count, options: best.options, limit: 256).report
            precondition(result.errorCount == 0 && result.events == ref.events, mode.rawValue)
        }
        let analog = try ScopeFrame.simulate()
        _ = try evaluate(analog, expected: nil)
        // Clock-like waveforms and independent digital lines can form
        // plausible words. Neither is sufficient for a protocol verdict.
        var seed: UInt32 = 611
        let count = 16_384
        func randomBits(_ width: Int) -> [Double] {
            var value = 0.0
            return (0..<count).map { i in
                if i % width == 0 {
                    seed = seed &* 1_664_525 &+ 1_013_904_223
                    value = Double(seed >> 31)
                }
                return value
            }
        }
        for width in [4, 10, 20, 40, 100] {
            let clock = (0..<count).map { Double(($0 / width) % 2) }
            let inputs = [["A0": clock], ["A0": clock, "A1": clock],
                          ["A0": randomBits(width), "A1": randomBits(width), "B0": randomBits(width)]]
            for columns in inputs {
                let frame = try ScopeFrame(channels: columns.keys.sorted(), values: columns, unit: "V", startS: 0,
                                           intervalS: 1e-7, source: "unframed \(width)", first: 0,
                                           metadata: .init(format: "csv", origin: "file", totalSamples: count))
                _ = try evaluate(frame, expected: nil)
            }
        }
        let uart = try ScopeFrame.logicExample(.uart)
        var samples = uart.values["A0"]!
        samples[samples.firstIndex(of: 3.3)!] = 90
        samples[samples.firstIndex(of: 0)!] = -10
        let spiky = try ScopeFrame(channels: uart.channels, values: ["A0": samples], unit: "V", startS: 0,
                                   intervalS: uart.intervalS, source: "isolated spikes",
                                   metadata: .init(format: "csv", origin: "file", totalSamples: samples.count))
        let probe = try evaluate(spiky, expected: .uart)
        precondition(probe.levels["A0"] == 1.65 && probe.identified?.total == 16)
        let tap = try ScopeFrame.logicExample(.jtag)
        var lines = tap.values
        lines["A0"] = Array(repeating: 0.0, count: tap.count)
        let idOnly = try ScopeFrame(channels: tap.channels, values: lines, unit: "V", startS: 0,
                                    intervalS: tap.intervalS, source: "constant TDI", first: 0,
                                    metadata: .init(format: "csv", origin: "file", totalSamples: tap.count))
        _ = try evaluate(idOnly, expected: .jtag)
        let clock = try ScopeFrame.logicExample(.i2c)
        let swapped = try LogicDetection(frame: clock, range: 0..<clock.count, channels: ["A1", "A0"],
                                         settings: .init())
        precondition(swapped.identified?.options.data == "A0" && swapped.identified?.options.clock == "A1")
        let clipped = try ScopeFrame.logicExample(.uart, count: 650)
        let damaged = try LogicAnalysis(frame: clipped, range: 0..<clipped.count,
                                        options: .init(bus: .uart, baud: 115200), limit: 0)
        precondition(damaged.report.errorCount == 1 && damaged.report.firstErrorOffset == 0)
        if CommandLine.arguments.contains("--large") {
            let n = 2_000_000
            let source = try ScopeFrame.logicExample(.spi, count: n)
            let scan = try evaluate(source, expected: .spi)
            precondition(scan.range.count == 262144)
            let options = LogicBus.spi.options(channels: source.channels, example: true)
            let block = try LogicAnalysis(frame: source, range: 0..<n, options: options, offset: 32000, limit: 32)
            precondition(block.report.events.count == 32)
        }
        if !failures.isEmpty { throw ScopeError("Unexpected protocol results: \(failures)") }
        let missing = terms.filter { ScopeStrings.chinese["bus." + $0] == nil }.sorted()
        precondition(missing.isEmpty, "Missing protocol translations: \(missing)")
        print("Logic pipeline: all \(LogicBus.allCases.count) examples, \(terms.count) localized fields, unlabeled channel detection, pagination, thresholds and origin passed")
    }
}
