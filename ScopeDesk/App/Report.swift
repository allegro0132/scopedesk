import Foundation

enum DeskOutput {
    case npy, csv, relativeCSV, snapshot, report, spectrum, peaks, decoded, cycles, mask, timing, meter, wav, harmonics
    case rfTrace, rfTrend, waterfall, iq, symbols, sigmf
    var ext: String {
        switch self {
        case .csv, .relativeCSV, .spectrum, .peaks, .decoded, .cycles, .mask, .timing, .meter, .harmonics: return "csv"
        case .npy: return "npy"
        case .snapshot: return "scope"
        case .report: return "json"
        case .wav: return "wav"
        case .rfTrace, .rfTrend, .waterfall, .iq, .symbols: return "csv"
        case .sigmf: return "sigmf-meta"
        }
    }
}

/// All annotations use the same source sample coordinates as the published
/// frame. A delayed trigger or a cursor can lie outside the exported slice.
struct DeskSelection {
    struct Event {
        let match: TriggerSearch.Match
        let channel: String
        let settings: TriggerSearch
    }

    let page: DeskPage
    let key: DeskPage.Key
    let gate: DeskGate
    let event: Event?
    let cursors: (Int, Int)?
    let mathOnly: Bool
    var timingView = false
    var radioView: AnalysisHint.RadioView?
    var mixer: DDCSettings?

    /// Manual publication contains only the gate. Continuous publication
    /// contains the full input page, so its gate can start at a nonzero offset.
    func annotated(_ frame: ScopeFrame, analysis: DeskPage.Analysis?) -> ScopeFrame {
        var snapshot = frame
        snapshot.analysisHint = nil
        let first = page.frame.first + key.range.lowerBound - frame.first
        guard let analysis, analysis.key == key, first >= 0, first <= frame.count - key.range.count else {
            return snapshot
        }
        let action: AnalysisHint.Action
        if let logic = analysis.logic {
            guard Set(logic.report.options.names).isSubset(of: frame.channels) else { return snapshot }
            action = .decode(logic.report.options)
        } else {
            let channel = key.channel
            guard frame.channels.contains(channel) else { return snapshot }
            switch key.plot {
            case .time: action = .measure(channel: channel)
            case .histogram: action = .histogram(channel: channel, bins: key.bins)
            case .audio:
                guard let report = analysis.audio else { return snapshot }
                action = .audio(channel: channel, settings: report.settings)
            case .rf:
                guard let report = analysis.rf, !report.isComplex || frame.channels.contains(key.other) else {
                    return snapshot
                }
                action = .rf(channel: channel, quadrature: report.isComplex ? key.other : nil, settings: report.settings)
            case .iq:
                guard let report = analysis.iq, frame.channels.contains(key.other) else { return snapshot }
                action = .iq(channel: channel, quadrature: key.other, settings: report.settings)
            case .vsa:
                guard let report = analysis.vsa, frame.channels.contains(key.other) else { return snapshot }
                action = .vsa(channel: channel, quadrature: key.other, settings: report.settings)
            case .xy:
                guard analysis.phase != nil, frame.channels.contains(key.other) else { return snapshot }
                action = .xy(channel: channel, other: key.other)
            case .spectrum:
                guard analysis.spectrum != nil else { return snapshot }
                let band = analysis.band == nil ? nil : key.frequencyRange
                action = .spectrum(channel: channel, window: key.window, removeDC: key.removeDC, maximum: key.fftLimit,
                                   lowHz: band?.lowerBound, highHz: band?.upperBound)
            case .pwm:
                guard let report = analysis.pwm else { return snapshot }
                action = .pwm(channel: channel, settings: report.settings)
            case .integrity:
                guard let report = analysis.integrity else { return snapshot }
                action = .integrity(channel: channel, settings: report.settings, timing: timingView && report.timing != nil)
            case .dmm:
                guard let report = analysis.dmm else { return snapshot }
                action = .dmm(channel: channel, settings: report.settings)
            case .counter:
                guard let report = analysis.counter else { return snapshot }
                if let other = report.settings.other, !frame.channels.contains(other) { return snapshot }
                action = .counter(channel: channel, settings: report.settings)
            case .logic: return snapshot
            }
        }
        var hint = AnalysisHint(first: first, count: key.range.count, action: action, radioView: radioView)
        if let mixer, key.plot.radio,
           (try? DDCPlan(frame: frame, range: first..<(first + key.range.count), channel: key.channel,
                         quadrature: key.complexRF || key.plot.needsPair ? key.other : nil, settings: mixer)) != nil {
            hint.mixer = mixer
        }
        snapshot.analysisHint = try? JSONEncoder().encode(hint)
        return snapshot
    }

    private var gateName: String {
        switch gate {
        case .record: return "record"
        case .visible: return "viewport"
        case .cursors: return "cursors"
        }
    }

    func selected(relative: Bool = false) throws -> ScopeFrame {
        let input = mathOnly ? page.math?.frame ?? page.frame : page.frame
        let part = try input.slice(key.range)
        var info = part.metadata
        let triggerIndex = event?.match.index
        let first = input.first
        info.details["gate"] = gateName
        info.details["cursorASample"] = cursors.map { String(first + $0.0) }
        info.details["cursorBSample"] = cursors.map { String(first + $0.1) }
        info.details["triggerSample"] = triggerIndex.map { String(first + $0) }
        info.details["triggerTimeS"] = triggerIndex.flatMap(input.time).map { String($0) }
        info.details["triggerMode"] = event?.settings.mode.rawValue
        info.details["triggerChannel"] = event?.channel
        info.details["triggerLevel"] = event.map { String($0.settings.level) }
        info.details["triggerUnit"] = event.map { _ in page.frame.unit }
        var start = part.startS
        if relative {
            guard let triggerIndex else { throw ScopeError(L("Search for trigger records first.")) }
            start = Double(key.range.lowerBound - triggerIndex) * (try input.clock())
        }
        return try ScopeFrame(channels: part.channels, values: part.values, unit: part.unit,
                              startS: start, intervalS: part.intervalS, source: part.source,
                              first: part.first, metadata: info)
    }

    func report(_ analysis: DeskPage.Analysis) throws -> Data {
        guard key == analysis.key else { throw ScopeError(L("Analysis of the selected range is still in progress.")) }
        let frame = page.frame, timed = frame.intervalS != nil
        var result: [String: Any] = [
            "version": 1, "source": frame.source, "metadata": try encodedObject(frame.metadata),
            "sourceFirst": frame.first + key.range.lowerBound, "count": key.range.count, "clockKnown": timed,
            "channels": page.channels, "gate": gateName, "primary": key.channel,
            "units": Dictionary(uniqueKeysWithValues: page.channels.map { ($0, page.unit($0)) }),
            "measurements": try analysis.metrics.mapValues { try $0.summary(timed: timed) }
        ]
        result["startS"] = frame.time(key.range.lowerBound)
        result["intervalS"] = frame.intervalS
        result["math"] = page.math?.frame.metadata.details
        if let event {
            var trigger: [String: Any] = ["channel": event.channel, "settings": try encodedObject(event.settings),
                                          "sample": frame.first + event.match.index]
            trigger["timeS"] = frame.time(event.match.index)
            trigger["width"] = event.match.width
            result["trigger"] = trigger
        }
        if let (a, b) = cursors {
            func cursor(_ index: Int) -> [String: Any] {
                var values = [String: Double]()
                for name in page.channels { values[name] = page.index(name)?.samples[index] }
                var item: [String: Any] = ["sample": frame.first + index, "values": values]
                item["timeS"] = frame.time(index)
                return item
            }
            result["cursors"] = ["A": cursor(a), "B": cursor(b)]
        }
        if let comp = analysis.comparison {
            var item = try comp.summary(timed: timed)
            item["other"] = key.other
            item["maxLag"] = key.lag
            result["comparison"] = item
        }
        if let ref = key.reference, let comparison = analysis.referenceComparison {
            var item = try comparison.summary(timed: timed)
            item["channel"] = ref.name
            item["source"] = ref.frame.source
            item["record"] = ref.frame.metadata.record
            item["sourceFirst"] = ref.frame.first + key.range.lowerBound
            item["startS"] = ref.frame.time(key.range.lowerBound)
            item["alignment"] = "pageIndex"
            item["maxLag"] = key.referenceLag
            result["referenceComparison"] = item
        }
        if let spectrum = analysis.spectrum {
            var data = try spectrum.summary()
            data["band"] = try analysis.band.map(encodedObject)
            result["spectrum"] = data
        }
        if let histogram = analysis.histogram { result["histogram"] = try encodedObject(histogram) }
        if let phase = analysis.phase { result["xy"] = phase.summary(x: key.channel, y: key.other) }
        if key.plot.signal || key.plot.meter || key.plot == .logic || key.plot == .audio {
            result["first"] = key.range.lowerBound
        }
        if let audio = analysis.audio { result["audio"] = try encodedObject(audio) }
        if key.plot.radio {
            let origin = try RFOrigin(frame)
            result["first"] = key.range.lowerBound
            result["sourceMap"] = ["sourceFirst": origin.sourceFirst, "sourceStride": origin.sourceStride,
                                   "sourceDelaySamples": origin.sourceDelaySamples]
            if key.complexRF || key.plot.needsPair { result["quadrature"] = key.other }
            if let rf = analysis.rf {
                result["rf"] = try encodedObject(rf)
                if let hold = analysis.rfPreview?.hold {
                    var info: [String: Any] = ["frames": hold.traces.frames, "segments": hold.traces.segments]
                    if let bin = hold.peakBin {
                        let power = hold.traces.maxPower[bin]
                        info["peakBin"] = bin
                        info["peakPower"] = power
                        info["peakHz"] = rf.frequencyHz(bin)
                        info["peakDBm"] = rf.dBm(power)
                    }
                    result["hold"] = info
                }
            }
            if let iq = analysis.iq { result["iq"] = try encodedObject(iq) }
            if let vsa = analysis.vsa { result["vsa"] = try encodedObject(vsa) }
        }
        if let dmm = analysis.dmm { result["dmm"] = try meterSummary(dmm) }
        if let counter = analysis.counter { result["counter"] = try meterSummary(counter) }
        if let pwm = analysis.pwm { result["pwm"] = try encodedObject(pwm) }
        if let integrity = analysis.integrity { result["integrity"] = try encodedObject(integrity) }
        if let logic = analysis.logic { result["logic"] = try encodedObject(logic.report) }
        return try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    }

    func write(_ type: DeskOutput, to url: URL, analysis: DeskPage.Analysis?) throws {
        switch type {
        case .meter:
            guard let analysis, analysis.key == key else { throw ScopeError(L("Wait for the meter reading.")) }
            let values = try page.values(key.channel, key.range)
            let frame = page.sourceFrame(key.channel)
            if let dmm = analysis.dmm {
                try DeskSignalCSV.dmm(values, frame: frame, channel: key.channel, report: dmm, to: url)
            } else if let counter = analysis.counter {
                let second = try counter.settings.other.map { try page.values($0, key.range) }
                try DeskSignalCSV.counter(values, other: second, frame: frame, channel: key.channel, report: counter, to: url)
            } else { throw ScopeError(L("Select the multimeter or counter.")) }
        case .cycles:
            guard let analysis, analysis.key == key, let report = analysis.pwm else {
                throw ScopeError(L("Complete PWM analysis first."))
            }
            try DeskSignalCSV.pwm(page.values(key.channel, key.range), frame: page.sourceFrame(key.channel),
                                  channel: key.channel, report: report, to: url)
        case .timing:
            guard let analysis, analysis.key == key, let report = analysis.integrity, report.timing != nil else {
                throw ScopeError(L("Complete TIE analysis first."))
            }
            try DeskSignalCSV.timing(page.values(key.channel, key.range), frame: page.sourceFrame(key.channel),
                                     channel: key.channel, report: report, to: url)
        case .mask:
            guard let analysis, analysis.key == key, let report = analysis.integrity, report.eye != nil else {
                throw ScopeError(L("Complete eye analysis first."))
            }
            try DeskSignalCSV.mask(page.values(key.channel, key.range), frame: page.sourceFrame(key.channel),
                                   channel: key.channel, report: report, to: url)
        case .decoded:
            guard let analysis, analysis.key == key, let logic = analysis.logic else {
                throw ScopeError(L("Finish protocol decoding first."))
            }
            try DeskEventCSV.write(logic, frame: page.frame, to: url)
        case .peaks:
            guard let index = page.index(key.channel), let width = page.frame.peakWidth else {
                throw ScopeError(L("Enable peak detection first."))
            }
            let first = page.frame.first
            var data = Data("channel,unit,sourceFirst,count,minSample,min,maxSample,max\n".utf8)
            for i in stride(from: key.range.lowerBound, to: key.range.upperBound, by: width) {
                let range = i..<min(i + width, key.range.upperBound)
                let pair = index.extrema(range)
                let prefix = "\(key.channel),\(page.unit(key.channel)),\(first + i),\(range.count)"
                let low = "\(first + pair.low),\(index.samples[pair.low])"
                let high = "\(first + pair.high),\(index.samples[pair.high])"
                data.append(contentsOf: "\(prefix),\(low),\(high)\n".utf8)
            }
            try data.write(to: url, options: .atomic)
        case .npy: try ScopeNumPy.write(try selected(),to:url)
        case .snapshot: try ScopeSnapshot.write(annotated(try selected(), analysis: analysis), to: url)
        case .csv, .relativeCSV: try selected(relative: type == .relativeCSV).csv().write(to: url, options: .atomic)
        case .wav: try WaveAudio.write(selected(), to: url)
        case .sigmf:
            guard key.complexRF || key.plot == .iq || key.plot == .vsa else {
                throw ScopeError(L("Select complex I/Q input first."))
            }
            try SigMF.write(selected(), i: key.channel, q: key.other, to: url)
        case .rfTrace, .rfTrend, .waterfall, .iq, .symbols:
            guard let analysis, analysis.key == key else { throw ScopeError(L("Complete RF analysis of the selected range first.")) }
            try DeskRadioCSV.write(type, analysis: analysis, frame: page.frame, to: url)
        case .report:
            guard let analysis else { throw ScopeError(L("Wait for the measurement to finish.")) }
            try report(analysis).write(to: url, options: .atomic)
        case .harmonics:
            guard let analysis, analysis.key == key, let audio = analysis.audio,
                  let fundamental = audio.fundamentalHz, let rms = audio.fundamentalRMS else {
                throw ScopeError(L("Measure the fundamental of a single tone first."))
            }
            var data = Data("order,frequency_Hz,rms,unit,dBc\n1,\(fundamental),\(rms),\(audio.unit),0\n".utf8)
            for h in audio.harmonics {
                let db = h.dBc.map { String($0) } ?? ""
                data.append(contentsOf: "\(h.order),\(h.frequencyHz),\(h.rms),\(audio.unit),\(db)\n".utf8)
            }
            try data.write(to: url, options: .atomic)
        case .spectrum:
            guard let analysis, analysis.key == key, let spec = analysis.spectrum ?? analysis.audio?.spectrum else {
                throw ScopeError(L("Complete the FFT first."))
            }
            var data = Data("frequency_Hz,\(key.channel)_peak_\(page.unit(key.channel))\n".utf8)
            for (bin, amplitude) in spec.amplitudes.enumerated() {
                data.append(contentsOf: "\(Double(bin) * spec.binHz),\(amplitude)\n".utf8)
            }
            try data.write(to: url, options: .atomic)
        }
    }
}
