import Darwin
import Foundation

/// Decode and measure synchronously into a bounded buffer. Only publish the
/// complete file after the producer, row count check and final write succeed.
final class DeskCSV {
    private let file: FileHandle
    private var buffer = Data()
    private var error: Error?
    private var ordinal = 0

    private init(file: FileHandle, header: String) {
        self.file = file
        buffer.append(contentsOf: (header + "\n").utf8)
    }

    static func write(header: String, expected: Int, to url: URL,
                      generate: (DeskCSV) throws -> Int) throws {
        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        let fd = Darwin.open(temp.path, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw ScopeError(L("Cannot create the event file.")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); Darwin.unlink(temp.path) }
        let csv = DeskCSV(file: file, header: header)
        let total = try generate(csv)
        if let error = csv.error { throw error }
        guard csv.ordinal == total, total == expected else { throw ScopeError(L("The exported event count differs from the analysis.")) }
        try csv.flush()
        try file.synchronize()
        try file.close()
        guard Darwin.rename(temp.path, url.path) == 0 else { throw ScopeError(L("Cannot save the event file.")) }
    }

    /// Producers have nonthrowing callbacks. Latch the first error and stop
    /// formatting subsequent events, then rethrow before publishing.
    func append(_ makeRow: (Int) throws -> String) {
        guard error == nil else { return }
        do {
            let row = try autoreleasepool { try makeRow(ordinal) }
            buffer.append(contentsOf: row.utf8)
            buffer.append(10)
            ordinal += 1
            if buffer.count >= 65_536 { try flush() }
        } catch { self.error = error }
    }

    private func flush() throws {
        try autoreleasepool { try file.write(contentsOf: buffer) }
        buffer.removeAll(keepingCapacity: true)
    }

    private static let padding = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)

    static func quoted(_ value: String) -> String {
        // Quoting by itself does not stop spreadsheet formula evaluation.
        let first = value.trimmingCharacters(in: padding).first
        let prefix = first.map { "=+-@".contains($0) } == true ? "'" : ""
        return "\"" + prefix + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    static func number(_ value: Double?) -> String { value.map { String($0) } ?? "" }
}

/// The export reuses the already thresholded signals. Stream every event in
/// one decode pass, even when the visible table is on a later page.
final class DeskEventCSV: LogicEventConsumer, @unchecked Sendable {
    private let csv: DeskCSV
    private let frame: ScopeFrame
    private let analysis: LogicAnalysis
    private let encoder = JSONEncoder()

    private init(csv: DeskCSV, frame: ScopeFrame, analysis: LogicAnalysis) {
        self.csv = csv
        self.frame = frame
        self.analysis = analysis
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    static func write(_ analysis: LogicAnalysis, frame: ScopeFrame, to url: URL) throws {
        let header = "index,protocol,first,sourceFirst,count,time_s,duration_s,kind,value,bytes_hex,fields_json,errors"
        try DeskCSV.write(header: header, expected: analysis.report.total, to: url) { csv in
            let sink = DeskEventCSV(csv: csv, frame: frame, analysis: analysis)
            return try analysis.input.decode(analysis.report.options, offset: 0, limit: 0, consumer: sink).total
        }
    }

    func consume(_ event: LogicEvent) {
        csv.append { ordinal in
            let item = try analysis.input.rebase(event)
            let fields = String(decoding: try encoder.encode(item.fields), as: UTF8.self)
            let hex = item.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
            let time = DeskCSV.number(frame.time(item.first))
            let duration = Double(item.count) / analysis.input.rateHz
            let sourceFirst = frame.first + item.first
            let values = [String(ordinal), analysis.report.options.bus.rawValue, String(item.first),
                          String(sourceFirst), String(item.count), time, String(duration)]
            let text = [item.kind, item.value, hex, fields, item.errors.joined(separator: "|")].map(DeskCSV.quoted)
            return (values + text).joined(separator: ",")
        }
    }
}

enum DeskSignalCSV {
    private static let prefix = "index,channel,first,sourceFirst,count,time_s,duration_s,unit"

    /// Keep slice coordinates in the original frame. A copied, rebased
    /// selection would silently shift every source index and physical time.
    private static func validate(_ samples: ArraySlice<Double>, frame: ScopeFrame, channel: String) throws {
        guard let column = frame.values[channel], !samples.isEmpty, samples.startIndex >= 0,
              samples.endIndex <= frame.count, samples.elementsEqual(column[samples.indices]) else {
            throw ScopeError(L("The measurement range does not match the source channel."))
        }
    }

    private static func location(_ index: Int, _ channel: String, _ first: Int, _ count: Int,
                                 _ frame: ScopeFrame, _ unit: String) -> String {
        let time = DeskCSV.number(frame.time(first))
        let duration = DeskCSV.number(frame.intervalS.map { Double(count) * $0 })
        // ScopeFrame only admits ASCII identifiers beginning with a letter.
        return "\(index),\(channel),\(first),\(frame.first + first),\(count),\(time),\(duration),\(unit)"
    }

    static func pwm(_ samples: ArraySlice<Double>, frame: ScopeFrame, channel: String,
                    report: PWMReport, to url: URL) throws {
        try validate(samples, frame: frame, channel: channel)
        let header = prefix + ",activeLow,threshold,hysteresis,crossingSample,crossing_s,periodSamples," +
                     "highSamples,lowSamples,dutyPercent,frequency_Hz,period_s,high_s,low_s,issues"
        let unit = DeskCSV.quoted(frame.unit)
        let config = "\(report.settings.activeLow),\(report.threshold),\(report.hysteresis)"
        try DeskCSV.write(header: header, expected: report.matches, to: url) { csv in
            let result = try PWMReport(samples, intervalS: frame.intervalS, settings: report.settings, limit: 0) { cycle in
                csv.append { _ in
                    let start = location(cycle.index, channel, cycle.first, cycle.count, frame, unit)
                    let crossing = frame.intervalS.flatMap { dt in frame.startS.map { $0 + cycle.crossingSample * dt } }
                    let stamp = "\(cycle.crossingSample),\(DeskCSV.number(crossing))"
                    let points = "\(cycle.periodSamples),\(cycle.highSamples),\(cycle.lowSamples),\(cycle.dutyPercent)"
                    let time = "\(DeskCSV.number(cycle.frequencyHz)),\(DeskCSV.number(cycle.periodS))," +
                               "\(DeskCSV.number(cycle.highS)),\(DeskCSV.number(cycle.lowS))"
                    let issues = cycle.issues.isEmpty ? "" : DeskCSV.quoted(cycle.issues.joined(separator: "|"))
                    return "\(start),\(config),\(stamp),\(points),\(time),\(issues)"
                }
            }
            guard result.total == report.total, result.issueCount == report.issueCount,
                  result.threshold == report.threshold, result.hysteresis == report.hysteresis,
                  result.periodS?.mean == report.periodS?.mean else {
                throw ScopeError(L("PWM results changed. Analyze again."))
            }
            return result.matches
        }
    }

    static func timing(_ samples: ArraySlice<Double>, frame: ScopeFrame, channel: String,
                       report: IntegrityReport, to url: URL) throws {
        guard let eye = report.eye, let trace = report.timing else {
            throw ScopeError(L("Set up a reference clock before exporting TIE."))
        }
        try validate(samples, frame: frame, channel: channel)
        let header = prefix + ",rising,crossingSample,crossing_s,referenceSample,reference_s,tieUI,tieSamples,tie_s,uiSamples"
        let unit = DeskCSV.quoted(frame.unit)
        func stamp(_ sample: Double) -> String {
            DeskCSV.number(frame.intervalS.flatMap { dt in frame.startS.map { $0 + sample * dt } })
        }
        try DeskCSV.write(header: header, expected: trace.total, to: url) { csv in
            let request = TimingRequest { item in
                csv.append { _ in
                    let start = location(item.index, channel, item.first, item.count, frame, unit)
                    let actual = "\(item.crossingSample),\(stamp(item.crossingSample))"
                    let ideal = "\(item.referenceSample),\(stamp(item.referenceSample))"
                    let error = "\(item.tieUI),\(item.tieSamples),\(DeskCSV.number(item.tieS))"
                    return "\(start),\(item.rising),\(actual),\(ideal),\(error),\(eye.uiSamples)"
                }
            }
            let result = try SignalIntegrity(samples, intervalS: frame.intervalS, settings: report.settings, timing: request)
            guard let measured = result.report.timing, measured.worst == trace.worst,
                  result.report.eye?.uiSamples == eye.uiSamples, result.report.eye?.crossingSample == eye.crossingSample else {
                throw ScopeError(L("The reference clock or crossings changed. Analyze TIE again."))
            }
            return measured.total
        }
    }

    static func mask(_ samples: ArraySlice<Double>, frame: ScopeFrame, channel: String,
                     report: IntegrityReport, to url: URL) throws {
        guard let eye = report.eye else { throw ScopeError(L("Generate an eye diagram before exporting mask events.")) }
        try validate(samples, frame: frame, channel: channel)
        let header = prefix + ",minimum,maximum,maskMinimum,maskMaximum,maskWidthUI,maskHeight," +
                     "uiSamples,ui_s,bitRate_Hz,crossingSample"
        let unit = DeskCSV.quoted(frame.unit)
        let bounds = "\(eye.maskMinimum),\(eye.maskMaximum),\(report.settings.maskWidthUI),\(report.settings.maskHeight)"
        let clock = "\(eye.uiSamples),\(DeskCSV.number(eye.uiS)),\(DeskCSV.number(eye.bitRateHz)),\(eye.crossingSample)"
        try DeskCSV.write(header: header, expected: eye.maskEvents, to: url) { csv in
            var hits = 0
            let result = try SignalIntegrity(samples, intervalS: frame.intervalS, settings: report.settings) { event in
                hits += event.count
                csv.append { index in
                    let start = location(index, channel, event.first, event.count, frame, unit)
                    return "\(start),\(event.minimum),\(event.maximum),\(bounds),\(clock)"
                }
            }
            guard let measured = result.report.eye, measured.maskHits == eye.maskHits, hits == eye.maskHits,
                  measured.maskMinimum == eye.maskMinimum, measured.maskMaximum == eye.maskMaximum,
                  measured.uiSamples == eye.uiSamples, measured.uiS == eye.uiS,
                  measured.crossingSample == eye.crossingSample else {
                throw ScopeError(L("Eye mask results changed. Analyze again."))
            }
            return measured.maskEvents
        }
    }
}

extension DeskSignalCSV {
    static func dmm(_ samples: ArraySlice<Double>, frame: ScopeFrame, channel: String, report: DMMReport, to url: URL) throws {
        try validate(samples, frame: frame, channel: channel)
        let header = prefix + ",mode,value,status,absolute,continuous,inputUnit,dc,acRMS,rms,minimum,maximum,peakToPeak," +
            "crestFactor,relative,fullScale,lowerLimit,upperLimit,shuntOhms,testCurrentA,leadOhms,continuityOhms,loadOhms"
        let s = report.settings
        let unit = DeskCSV.quoted(report.unit), source = DeskCSV.quoted(frame.unit)
        let continuity = s.mode == .continuity ? (s.continuityOhms ?? 50) : nil
        let config = [s.relative, s.fullScale, s.lowerLimit, s.upperLimit, s.shuntOhms,
                      s.testCurrentA, s.leadOhms, continuity, s.loadOhms].map(DeskCSV.number).joined(separator: ",")
        try DeskCSV.write(header: header, expected: report.series.plan.total, to: url) { csv in
            let result = try DMMReport(samples, unit: frame.unit, intervalS: frame.intervalS, settings: s) { item in
                csv.append { _ in
                    let place = location(item.index, channel, item.first, item.count, frame, unit)
                    let value = "\(s.mode.rawValue),\(DeskCSV.number(item.value)),\(item.status.rawValue)"
                    let extra = "\(DeskCSV.number(item.absolute)),\(item.continuous.map(String.init) ?? ""),\(source)"
                    let raw = [item.dc, item.acRMS, item.rms, item.minimum, item.maximum, item.peakToPeak,
                               item.crestFactor].map(DeskCSV.number).joined(separator: ",")
                    return "\(place),\(value),\(extra),\(raw),\(config)"
                }
            }
            guard result.series.alerts == report.series.alerts,
                  result.series.statistics?.mean == report.series.statistics?.mean,
                  result.series.plan.first == report.series.plan.first, frame.unit == report.inputUnit else {
                throw ScopeError(L("Multimeter results changed. Measure again."))
            }
            return result.series.plan.total
        }
    }

    static func counter(_ samples: ArraySlice<Double>, other: ArraySlice<Double>?, frame: ScopeFrame, channel: String,
                        report: CounterReport, to url: URL) throws {
        try validate(samples, frame: frame, channel: channel)
        let header = prefix + ",mode,value,status,method,falling,threshold,hysteresis,minimumPulseSamples,edges,cycles," +
            "firstEdge,lastEdge,frequency_Hz,reciprocal_Hz,direct_Hz,periodSamples,period_s,jitterSamples,jitter_s," +
            "highSamples,lowSamples,high_s,low_s,dutyPercent,other,otherEdges,otherFrequency_Hz,ratio,stopEdge," +
            "intervalSamples,interval_s,rpm,deviationPPM,nominal_Hz,tolerancePPM,pulsesPerRevolution,otherFalling," +
            "otherThreshold,otherHysteresis"
        let s = report.settings
        let unit = DeskCSV.quoted(report.unit), ref = DeskCSV.quoted(s.other ?? "")
        let params = "\(s.method.rawValue),\(s.falling),\(report.level.threshold),\(report.level.hysteresis),\(s.minimumPulseSamples)"
        let tail = [s.nominalHz, s.tolerancePPM].map(DeskCSV.number).joined(separator: ",") +
            ",\(s.mode == .rpm ? String(s.pulsesPerRevolution ?? 1) : ""),\(s.otherFalling)," +
            [report.otherLevel?.threshold, report.otherLevel?.hysteresis].map(DeskCSV.number).joined(separator: ",")
        try DeskCSV.write(header: header, expected: report.series.plan.total, to: url) { csv in
            let result = try CounterReport(samples, other: other, intervalS: frame.intervalS, settings: s) { item in
                csv.append { _ in
                    let position = "\(item.index),\(channel),\(item.first),\(frame.first + item.first),\(item.count)"
                    let times = "\(DeskCSV.number(frame.time(item.first))),\(DeskCSV.number(report.series.plan.durationS))"
                    let reading = "\(s.mode.rawValue),\(DeskCSV.number(item.value)),\(item.status.rawValue)"
                    let fields = [item.firstEdge, item.lastEdge, item.frequencyHz, item.reciprocalHz, item.directHz,
                                  item.periodSamples, item.periodS, item.jitterSamples, item.jitterS, item.highSamples,
                                  item.lowSamples, item.highS, item.lowS, item.dutyPercent].map(DeskCSV.number).joined(separator: ",")
                    let paired = [item.otherFrequencyHz, item.ratio, item.stopEdge, item.intervalSamples,
                                  item.intervalS, item.rpm, item.deviationPPM].map(DeskCSV.number).joined(separator: ",")
                    return "\(position),\(times),\(unit),\(reading),\(params),\(item.edges),\(item.cycles),\(fields)," +
                           "\(ref),\(item.otherEdges.map(String.init) ?? ""),\(paired),\(tail)"
                }
            }
            guard result.totalEdges == report.totalEdges, result.series.plan.first == report.series.plan.first,
                  result.series.statistics?.mean == report.series.statistics?.mean,
                  result.series.plan.durationS == report.series.plan.durationS else {
                throw ScopeError(L("Counter results changed. Measure again."))
            }
            return result.series.plan.total
        }
    }
}
