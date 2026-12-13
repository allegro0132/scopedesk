import Foundation

@main enum LogicPCMTests {
    static func extract(_ frame: ScopeFrame, _ options: LogicOptions, range: Range<Int>? = nil,
                        selected: [Int]? = nil, rate: Double? = nil) throws -> ScopeFrame {
        let input = try LogicInput(frame: frame, range: range ?? 0..<frame.count,
                                   channels: options.names, options: options)
        return try input.pcm(frame: frame, options: options, slotIndices: selected, nominalRateHz: rate)
    }

    static func reject(_ action: () throws -> ScopeFrame) {
        do { _ = try action(); fatalError("Unexpected PCM conversion") } catch {}
    }

    static func main() throws {
        for bus in [LogicBus.i2s, .lj, .rj, .tdm] {
            let source = try ScopeFrame.logicExample(bus, tone: true)
            let options = bus.options(channels: source.channels, example: true, tone: true)
            let all = try extract(source, options)
            let rate = 1 / all.intervalS!
            let channels = bus == .tdm ? 4 : 2
            precondition(abs(rate - 48000) < 1e-7 && all.metadata.format == "pcm" && all.unit == "FS")
            precondition(all.count == 1024 && all.channels.count == channels && all.first == 0)
            precondition(all.metadata.details["skippedBoundaryFrames"] == "0")
            precondition(PCMEventMap(all)?.stride == channels && PCMEventMap(all)?.offsets["PCM0"] == 0)
            let first = bus == .rj ? 34 : 2
            precondition(all.metadata.details["inputFirst"] == "\(first)")
            precondition(all.startS == Double(first) / busRate(bus))
            for j in 0..<channels {
                let x = all.values["PCM\(j)"]!
                for i in x.indices {
                    let phase = 2 * Double.pi * Double(i * (j + 1)) / 64
                    let expected = (Double(24_000 - j * 4000) * sin(phase)).rounded() / 32768
                    precondition(x[i] == expected)
                }
                let measure = try AudioReport(x[...], unit: all.unit, intervalS: all.intervalS!)
                precondition(abs(measure.fundamentalHz! - Double(750 * (j + 1))) < 0.01)
                precondition(abs(measure.dBFS! - 20 * log10(Double(24000 - j * 4000) / 32768)) < 0.01)
                precondition(measure.dBV == nil && measure.clippedSamples == 0)
            }
            let reversed = try extract(source, options, selected: [1, 0], rate: 48001)
            precondition(reversed.channels == ["PCM1", "PCM0"] && reversed.values["PCM1"] == all.values["PCM1"])
            precondition(reversed.intervalS == 1 / 48001.0 && reversed.startS == all.startS)
            let sub = try extract(source, options, range: 53..<(source.count - 47), selected: [1])
            precondition(sub.count == 1022 && sub.channels == ["PCM1"], "\(bus) \(sub.count)")
            precondition(sub.values["PCM1"] == Array(all.values["PCM1"]![1..<1023]))
            let trimmed = try sub.slice(17..<117)
            guard let link = PCMEventMap(trimmed) else { throw ScopeError("Missing source event offsets") }
            let offset = link.offsets["PCM1"]!
            let gate = 53..<(source.count - 47)
            let event = try LogicAnalysis(frame: source, range: gate, options: options, offset: offset, limit: 1).report
            precondition(event.events[0].fields["slot"] == "1" && link.stride == channels)
            precondition(event.events[0].fields["sample"] == String(Int(trimmed.values["PCM1"]![0] * 32768)))
            precondition(event.events[0].first == first + (18 * channels + 1) * (bus == .tdm ? 64 : 96))
            precondition(abs(sub.startS! - all.startS! - 1 / 48000.0) < 1e-12)
            reject { try extract(source, options, selected: []) }
            reject { try extract(source, options, selected: [0, 0]) }
            reject { try extract(source, options, selected: [channels]) }
            reject { try extract(source, options, rate: 32000) }
            let clip = try source.slice(0..<source.count)
            var damaged = clip.values
            damaged["A0"]![source.count / 2 + first] = 3.3
            let bad = try ScopeFrame(channels: source.channels, values: damaged, unit: "V", startS: 0,
                                     intervalS: source.intervalS, source: source.source, metadata: source.metadata)
            reject { try extract(bad, options) }
            let untimed = try ScopeFrame(channels: source.channels, values: source.values, unit: "code",
                                        startS: nil, intervalS: nil, source: "data", first: 17,
                                        metadata: .init(format: "csv", origin: "file", totalSamples: source.count + 17))
            reject { try extract(untimed, options) }
            var override = options
            override.rateHz = busRate(bus)
            let inferred = try extract(untimed, override)
            precondition(inferred.metadata.details["sourceFirst"] == String(17 + first))
            precondition(inferred.metadata.details["suppliedRate"] == "true" && inferred.values == all.values)
        }
        let short = try ScopeFrame.logicExample(.i2s)
        let original = try extract(short, LogicBus.i2s.options(channels: short.channels))
        precondition(original.count == 8 && original.values["PCM0"]!.min() == -1)
        let nonaudio = try ScopeFrame.logicExample(.spi)
        reject { try extract(nonaudio, LogicBus.spi.options(channels: nonaudio.channels)) }
        print("Logic PCM: 10,240 signed samples, slot order, timing, partial frames, gaps and four audio spectra passed")
    }

    static func busRate(_ bus: LogicBus) -> Double { bus == .tdm ? 12_288_000 : 9_216_000 }
}
