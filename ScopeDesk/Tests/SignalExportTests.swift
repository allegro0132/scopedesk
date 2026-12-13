import Foundation

@main enum SignalExportTests {
    private static func check(_ condition: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        if try !condition() { throw ScopeError("SignalExportTests.swift:\(line)") }
    }

    private static func frame(_ x: [Double], dt: Double? = 0.0001, unit: String = "V") throws -> ScopeFrame {
        try ScopeFrame(channels: ["A0"], values: ["A0": x], unit: unit, startS: dt == nil ? nil : -0.4,
                       intervalS: dt, source: "offline", first: 7003,
                       metadata: .init(format: "math", origin: "test", totalSamples: 7003 + x.count))
    }

    // Signal measurement fields contain no embedded separators. Preserve empty time columns.
    private static func read(_ url: URL) throws -> [[String: String]] {
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        let names = rows[0].split(separator: ",").map(String.init)
        try check(Array(names.prefix(8)) == ["index","channel","first","sourceFirst","count","time_s","duration_s","unit"])
        return try rows.dropFirst().map { row in
            let items = row.split(separator: ",", omittingEmptySubsequences: false).map {
                String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
            try check(items.count == names.count)
            return Dictionary(uniqueKeysWithValues: zip(names, items))
        }
    }

    private static func pwm(_ url: URL) throws {
        var x = [Double](repeating: 0, count: 5)
        for (hi, lo) in [(2,8), (3,7), (6,6), (1,9), (5,2)] {
            x += Array(repeating: 1.0, count: hi) + Array(repeating: 0.0, count: lo)
        }
        let f = try frame(x), slice = x[1...]
        let settings = PWMSettings(minDutyPercent: 19, maxDutyPercent: 40, minHighSamples: 2,
                                   nominalHz: 1000, tolerancePercent: 10, issuesOnly: true)
        var streamed = [Int]()
        let page = try PWMReport(slice, intervalS: f.intervalS, settings: settings, offset: 1, limit: 1, bins: 3) {
            streamed.append($0.index)
        }
        try check(streamed == [2,3] && page.cycles.map(\.index) == [3] && page.matches == 2 && page.total == 4)
        try DeskSignalCSV.pwm(slice, frame: f, channel: "A0", report: page, to: url)
        let rows = try read(url)
        try check(rows.count == 2 && rows[0]["index"] == "2" && rows[1]["index"] == "3")
        let a = rows[0]
        try check(a["first"] == "24" && a["sourceFirst"] == "7027" && a["count"] == "14")
        try check(a["crossingSample"] == "24.5" && Double(a["crossing_s"]!) == -0.4 + 24.5 * 0.0001)
        try check(Double(a["time_s"]!) == f.time(24) && Double(a["duration_s"]!) == 14 * 0.0001)
        try check(a["periodSamples"] == "12.0" && Double(a["period_s"]!) == 12 * 0.0001)
        try check(a["dutyPercent"] == "50.0" && a["issues"] == "highDuty|frequency" && a["channel"] == "A0")
        try check(rows[1]["issues"] == "lowDuty|shortHigh" && rows[1]["frequency_Hz"] == "1000.0")

        let inverse = x.map { 1 - $0 }, raw = try frame(inverse, dt: nil, unit: " -V")
        let all = try PWMReport(inverse[1...], intervalS: nil, settings: .init(activeLow: true), limit: 0)
        try DeskSignalCSV.pwm(inverse[1...], frame: raw, channel: "A0", report: all, to: url)
        let untimed = try read(url)
        try check(untimed.count == 4 && untimed[0]["activeLow"] == "true" && untimed[0]["unit"] == "' -V")
        try check(untimed[0]["highSamples"] == "8.0" && untimed[0]["lowSamples"] == "2.0")
        for key in ["time_s", "duration_s", "crossing_s", "period_s", "high_s", "low_s", "frequency_Hz", "issues"] {
            try check(untimed[0][key] == "")
        }
        let empty = try PWMReport(slice, intervalS: f.intervalS, settings: .init(issuesOnly: true))
        try DeskSignalCSV.pwm(slice, frame: f, channel: "A0", report: empty, to: url)
        try check(try read(url).isEmpty)
        let previous = try Data(contentsOf: url)
        do {
            try DeskSignalCSV.pwm(x[1..<33], frame: f, channel: "A0", report: page, to: url)
            throw Failure.unexpectedSuccess
        } catch is ScopeError {}
        try check(try Data(contentsOf: url) == previous)
    }

    private static func mask(_ url: URL) throws {
        var x = (0..<4_000).map { Double(($0 / 10) & 1) }
        let settings = IntegritySettings(low: 0, high: 1, bitRateHz: 1_000)
        let clean = try frame(x)
        let noHits = try SignalIntegrity(x[...], intervalS: clean.intervalS, settings: settings).report
        try DeskSignalCSV.mask(x[...], frame: clean, channel: "A0", report: noHits, to: url)
        try check(try read(url).isEmpty)

        for i in 0..<400 { x[i * 10 + 5] = i % 2 == 0 ? 0.37 : 0.61 }
        x[3] = 0.32; x[4] = 0.34; x[3996] = 0.63
        let f = try frame(x), slice = x[3..<3997]
        var starts = [Int]()
        let report = try SignalIntegrity(slice, intervalS: f.intervalS, settings: settings,
                                         offset: 201, limit: 1, side: 32, interpolate: true) {
            starts.append($0.first)
        }.report
        let eye = report.eye!
        try check(starts.count == 400 && starts.first == 3 && starts.last == 3995)
        try check(eye.violations.count == 1 && eye.violations[0].first == starts[201])
        try check(eye.maskEvents == 400 && eye.maskHits == 403 && eye.next == 202)
        try DeskSignalCSV.mask(slice, frame: f, channel: "A0", report: report, to: url)
        let rows = try read(url)
        try check(rows.count == 400 && rows[399]["index"] == "399" && rows[399]["count"] == "2")
        try check(rows[0]["first"] == "3" && rows[0]["sourceFirst"] == "7006" && rows[0]["count"] == "3")
        try check(rows[0]["minimum"] == "0.32" && rows[0]["maximum"] == "0.37")
        try check(rows[0]["maskMinimum"] == "0.3" && rows[0]["maskMaximum"] == "0.7")
        try check(Double(rows[0]["time_s"]!) == f.time(3) && Double(rows[0]["duration_s"]!) == 3 * 0.0001)
        try check(rows[0]["uiSamples"] == "10.0" && rows[0]["bitRate_Hz"] == "1000.0")
        try check(rows.enumerated().allSatisfy { $1["first"] == String(starts[$0]) })

        let raw = try frame(x, dt: nil, unit: "code")
        let samplesOnly = try SignalIntegrity(slice, intervalS: nil, settings: .init(uiSamples: 10)).report
        try DeskSignalCSV.mask(slice, frame: raw, channel: "A0", report: samplesOnly, to: url)
        let unknown = try read(url)
        try check(unknown.count == 400 && unknown[0]["unit"] == "code")
        for key in ["time_s", "duration_s", "ui_s", "bitRate_Hz"] { try check(unknown[0][key] == "") }
        let previous = try Data(contentsOf: url)
        let noClock = try SignalIntegrity(x[0..<72], intervalS: nil).report
        for invalid in [noClock, samplesOnly] {
            do {
                try DeskSignalCSV.mask(x[3..<3000], frame: raw, channel: "A0", report: invalid, to: url)
                throw Failure.unexpectedSuccess
            } catch is ScopeError {}
        }
        try check(try Data(contentsOf: url) == previous)
    }

    private enum Failure: Error { case unexpectedSuccess }

    private static func timing(_ url: URL) throws {
        let x = (0..<4020).map { Double(($0 / 10) % 2) }
        let slice = x[8..<4016]
        for dt: Double? in [0.0001, nil] {
            let f = try frame(x, dt: dt)
            let report = try SignalIntegrity(slice, intervalS: dt, settings: .init(uiSamples: 10),
                                             timing: .init(bins: 32, offset: 199, limit: 1)).report
            let timing = report.timing!
            try check(timing.total == 401 && timing.events.count == 1 && timing.next == 200)
            try DeskSignalCSV.timing(slice, frame: f, channel: "A0", report: report, to: url)
            let rows = try read(url)
            try check(rows.count == timing.total && rows[199]["rising"] == "false")
            try check(rows[0]["first"] == "9" && rows[0]["sourceFirst"] == "7012")
            try check(rows[0]["crossingSample"] == "9.5" && rows[0]["referenceSample"] == "9.5")
            try check(rows[400]["crossingSample"] == "4009.5" && rows[400]["rising"] == "true")
            try check(rows.allSatisfy { $0["tieUI"] == "0.0" && $0["tieSamples"] == "0.0" && $0["count"] == "2" })
            if let dt {
                try check(Double(rows[0]["crossing_s"]!) == -0.4 + dt * 9.5 && rows[0]["tie_s"] == "0.0")
            } else {
                for key in ["time_s", "duration_s", "crossing_s", "reference_s", "tie_s"] {
                    try check(rows[0][key] == "")
                }
            }
            let saved = try Data(contentsOf: url)
            do {
                try DeskSignalCSV.timing(x[10..<2000], frame: f, channel: "A0", report: report, to: url)
                throw Failure.unexpectedSuccess
            } catch is ScopeError {}
            try check(try Data(contentsOf: url) == saved)
        }
    }

    private static func logic(_ url: URL) throws {
        let f = try ScopeFrame.logicExample(.dmx512)
        let config = LogicBus.dmx512.options(channels: f.channels)
        let page = try LogicAnalysis(frame: f, range: 0..<f.count, options: config, offset: 510, limit: 1)
        try DeskEventCSV.write(page, frame: f, to: url)
        let rows = try String(contentsOf: url, encoding: .utf8).split(separator: "\n")
        try check(rows.count == 514 && rows[1].hasPrefix("0,dmx512,") && rows[513].hasPrefix("512,dmx512,"))
        try check(rows[513].contains("\"\"slot\"\":\"\"512\"\""))
    }

    private static func large(_ url: URL) throws {
        let x = (0..<2_000_000).map { Double(($0 / 2) & 1) }
        let f = try frame(x)
        let report = try PWMReport(x[...], intervalS: f.intervalS, settings: .init(minHighSamples: 3),
                                   offset: 499_998, limit: 1)
        try DeskSignalCSV.pwm(x[...], frame: f, channel: "A0", report: report, to: url)
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var lines = 0
        while let block = try autoreleasepool(invoking: { try file.read(upToCount: 65_536) }), !block.isEmpty {
            for byte in block where byte == 10 { lines += 1 }
        }
        try check(lines == 500_000 && report.issueCount == 499_999)
    }

    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("events.csv")
        try pwm(url)
        try mask(url)
        try timing(url)
        try logic(url)
        if CommandLine.arguments.contains("--large") { try large(url) }
        try check(try fm.contentsOfDirectory(atPath: dir.path) == ["events.csv"])
        print("Signal CSV: full PWM matches, mask intervals, timing, paging, atomic failure and protocol export passed")
    }
}
