import Foundation

@main enum MultimeterTests {
    static func near(_ value: Double?, _ expected: Double, _ eps: Double = 1e-11, line: UInt = #line) {
        precondition(abs((value ?? .infinity) - expected) <= eps, "line \(line): \(String(describing: value)) != \(expected)")
    }
    static func reject<T>(_ operation: @autoclosure () throws -> T, line: UInt = #line) {
        do { _ = try operation(); fatalError("accepted invalid setting at \(line)") } catch {}
    }

    static func main() throws {
        let signal = [Double]([999, 1, 5, 1, 5, 999])[1...4]
        func meter(_ settings: DMMSettings, _ unit: String = "V", _ clock: Double? = 1e-6) throws -> DMMReport {
            try DMMReport(signal, unit: unit, intervalS: clock, settings: settings)
        }
        let dc = try meter(.init())
        let d = dc.series.latest!
        precondition(d.index == 0 && d.first == 1 && d.count == 4 && dc.series.readings.isEmpty)
        near(d.value, 3); near(d.acRMS, 2); near(d.rms, sqrt(13)); near(d.crestFactor, 5 / sqrt(13))
        near(d.minimum, 1); near(d.maximum, 5); near(d.peakToPeak, 4)
        near(try meter(.init(mode: .ac)).series.latest?.value, 2)
        near(try meter(.init(mode: .rms)).series.latest?.value, sqrt(13))
        near(try meter(.init(mode: .peakToPeak), "code", nil).series.latest?.value, 4)
        let raw = try meter(.init(mode: .ac), "word", nil)
        precondition(raw.unit == "word" && raw.series.plan.durationS == nil && !raw.warnings.isEmpty)
        for mode in DMMMode.allCases where mode.needsVolts {
            reject(try meter(.init(mode: mode), "code"))
        }
        let current = try meter(.init(mode: .currentDC, shuntOhms: 0.1))
        precondition(current.unit == "A")
        near(current.series.latest?.value, 30)
        near(try meter(.init(mode: .currentAC, shuntOhms: 2)).series.latest?.value, 1)
        near(try meter(.init(mode: .currentRMS, shuntOhms: 0.5)).series.latest?.value, sqrt(13) * 2)
        let resistance = try meter(.init(mode: .resistance, testCurrentA: 0.001, leadOhms: 0.25))
        precondition(resistance.unit == "Ω")
        near(resistance.series.latest?.value, 2999.75)
        let on = try meter(.init(mode: .continuity, testCurrentA: 0.1, continuityOhms: 30, relative: 31))
        let off = try meter(.init(mode: .continuity, testCurrentA: 0.01))
        precondition(on.series.latest?.continuous == true && off.series.latest?.continuous == false)
        near(on.series.latest?.value, -1)
        near(try meter(.init(mode: .diode, testCurrentA: 0.001)).series.latest?.value, 3)
        let invalid = try meter(.init(mode: .resistance, testCurrentA: 1, leadOhms: 5))
        precondition(invalid.series.latest?.status == .negativeDrop && invalid.series.statistics == nil)
        near(try meter(.init(mode: .dBV)).series.latest?.value, 20 * log10(2.0))
        near(try meter(.init(mode: .dBm, loadOhms: 50)).series.latest?.value, 10 * log10(80.0))
        let relative = try meter(.init(mode: .dBm, loadOhms: 50, relative: 10))
        near(relative.series.latest?.value, 10 * log10(80.0) - 10)
        precondition(relative.unit == "dB")
        let zero = try DMMReport([0.0][...], unit: "V", intervalS: nil, settings: .init(mode: .dBV))
        precondition(zero.series.latest?.status == .zeroAC && zero.series.latest?.crestFactor == nil)
        let negative = try DMMReport([-0.5][...], unit: "V", intervalS: nil,
                                     settings: .init(mode: .diode, testCurrentA: 1e-3))
        precondition(negative.series.latest?.value == nil && negative.series.latest?.status == .negativeDrop)
        for settings: DMMSettings in [.init(mode: .currentRMS), .init(mode: .resistance), .init(mode: .dBm),
            .init(shuntOhms: 1), .init(mode: .diode), .init(testCurrentA: 2), .init(continuityOhms: 1),
            .init(leadOhms: 2), .init(mode: .currentAC, shuntOhms: 0), .init(mode: .dBm, loadOhms: -.infinity),
            .init(mode: .continuity, testCurrentA: -2), .init(relative: .nan), .init(fullScale: 0),
            .init(lowerLimit: 3, upperLimit: 2), .init(gate: .init(samples: 0)), .init(gate: .init(samples: 1, seconds: 1)),
            .init(gate: .init(seconds: .infinity)), .init(gate: .init(seconds: 1e-10)), .init(gate: .init(samples: Int.max))] {
            reject(try meter(settings))
        }
        reject(try meter(.init(gate: .init(seconds: 1e-6)), "V", nil))
        reject(try meter(.init(), "V", 0))
        reject(try DMMReport([][...], unit: "V", intervalS: nil))
        reject(try DMMReport([Double.nan][...], unit: "V", intervalS: nil))
        reject(try DMMReport(signal, unit: "V", intervalS: nil, bins: -1))
        let overflow = try meter(.init(mode: .currentDC, shuntOhms: .leastNonzeroMagnitude))
        precondition(overflow.series.latest?.status == .outOfRange)
        _ = try JSONEncoder().encode(overflow)
        let noWindow = try meter(.init(gate: .init(samples: 10)))
        precondition(noWindow.series.latest == nil && !noWindow.warnings.isEmpty && noWindow.series.plan.remainder == 4)
        let steps: [Double] = [100, -1, -1, 2, 2, 5, 5, 8, 8, 10, 10, 99]
        var rows = [DMMReading]()
        let measured = try DMMReport(steps[1...], unit: "V", intervalS: 1e-6,
                settings: .init(gate: .init(seconds: 2.1e-6), relative: 1, fullScale: 8, lowerLimit: 1, upperLimit: 5),
                offset: 1, limit: 3, bins: 3, consumer: { rows.append($0) }).series
        precondition(rows.map(\.status) == [.below, .ok, .ok, .above, .overload])
        precondition(measured.plan.width == 2 && measured.plan.remainder == 1 && measured.plan.total == 5)
        precondition(measured.trend.map(\.count) == [2, 2, 1] && measured.trend.map(\.alerts) == [1, 1, 1])
        precondition(measured.readings.map(\.first) == [3, 5, 7] && measured.next == 4)
        precondition(measured.alerts == 3 && measured.firstAlert == 0 && measured.unavailable == 0)
        near(measured.statistics?.mean, 3.8); near(measured.latest?.absolute, 10); near(measured.latest?.value, 9)
        let base = 1e12
        let ripple = try DMMReport([base, base.nextUp][...], unit: "V", intervalS: 1)
        near(ripple.series.latest?.acRMS, base.ulp / 2, 1e-16)
        let huge = try DMMReport([1e140, -1e140][...], unit: "V", intervalS: 1,
                                 settings: .init(mode: .currentDC, gate: .init(samples: 1), shuntOhms: 1e-150))
        near(huge.series.statistics!.sigma / 1e290, 1)
        _ = try JSONEncoder().encode(huge)
        if CommandLine.arguments.contains("--large") {
            let x = (0..<2_000_000).map { Double($0 % 8) }
            let full = try DMMReport(x[...], unit: "V", intervalS: 1e-6, settings: .init(gate: .init(samples: 1)),
                                     offset: 1_999_998, limit: 16, bins: 256)
            precondition(full.series.plan.total == 2_000_000 && full.series.readings.count == 2)
            precondition(full.series.next == nil && full.series.trend.count == 256)
            near(full.series.statistics?.mean, 3.5, 1e-9)
        }
        print("DMM: DC, true RMS, shunt, external excitation, dB, REL, limits, gate timing and paging passed")
    }
}
