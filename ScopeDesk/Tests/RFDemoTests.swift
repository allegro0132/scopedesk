import Foundation

@main enum RFDemoTests {
    static func main() throws {
        for demo in RFDemo.allCases {
            let raw = try demo.frame()
            let page = try demo.frame(first: 11_187, count: 2_179)
            let part = try raw.slice(11_187..<(11_187 + 2_179))
            precondition(page.values == part.values && page.first == part.first)
            let other = try demo.frame(first: 11_187, count: page.count, noiseV: 0.02, seed: 189)
            precondition(other.values != page.values)
            var input = raw
            switch demo {
            case .multitone:
                let report = try RFReport(raw.values["A0"]![...], unit: raw.unit, intervalS: raw.intervalS!,
                                          settings: demo.rfSettings)
                guard let p = report.peak, let c = report.channel, let db = p.toneDBm,
                      let lower = c.lowerDBc, let upper = c.upperDBc else { throw ScopeError("Missing spectrum fields") }
                print("3 carriers", p.frequencyHz, db, lower, upper)
                precondition(abs(p.frequencyHz - 1e6) < 0.01 && abs(db - 10 * log10(2.5)) < 0.001)
                precondition(abs(lower + 20) < 0.01 && abs(upper + 30) < 0.01)
                precondition(report.waterfall.rows > 40)
                continue
            case .iq:
                let result = try IQReport(raw.values["I"]![...], raw.values["Q"]![...],
                                          unit: "V", intervalS: raw.intervalS, settings: .init(removeDC: true))
                print("I/Q", result.meanFrequencyHz ?? 0, result.qOverIDB ?? 0, result.quadratureErrorDeg ?? 0)
                precondition(abs(result.meanFrequencyHz! - 125e3) < 100)
                precondition(abs(result.qOverIDB! - 20 * log10(0.86)) < 0.01)
                precondition(abs(result.quadratureErrorDeg! - 6) < 0.01)
                continue
            case .qamIF:
                let ddc = try DDCResult(frame: raw, range: 0..<raw.count, channel: "A0", settings: demo.ddcSettings)
                input = ddc.frame
                precondition(input.channels == ["I", "Q"] && ddc.outputRateHz == 1e6 && ddc.centerHz == 1e6)
            default: break
            }
            let v = try VSAReport(input.values["I"]![...], input.values["Q"]![...],
                                  intervalS: input.intervalS!, settings: demo.vsaSettings)
            print(demo.rawValue, v.reliable, v.symbolCount, "symbols, EVM", v.evmRMSPercent ?? -1,
                  "frequency offset", v.frequencyOffsetHz ?? -1, v.warnings)
            precondition(v.reliable && v.symbolCount > 4000 && (v.evmRMSPercent ?? 100) < 3, "\(demo), \(v.warnings)")
            precondition(abs((v.frequencyOffsetHz ?? 0) - 420) < 1)
            precondition(v.uniqueDecisions == demo.modulation!.constellation.count)
        }
        print("RF examples: page stability, channel levels, I/Q imbalance, 6 constellation formats and IF → DDC → VSA passed")
    }
}
