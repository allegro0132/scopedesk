import Foundation

@main @MainActor
struct DeskTests {
    static func languagePreferences() {
        let suite = "ScopeDesk.LanguageTests." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        let original = ScopeStrings.shared.language
        defer {
            defaults.removePersistentDomain(forName: suite)
            ScopeStrings.shared.language = original
        }
        var system = ["ja-JP", "en-GB"]
        let preferences = DeskLanguage(defaults: defaults, preferredLanguages: { system })
        precondition(preferences.choice == .system && preferences.active == .english)
        let model = DeskModel()
        let frame = model.page.id
        let source = model.frame.source
        let english = model.frame.displaySource
        let label = model.plot.label
        let englishError = L("Records found · {0}", 17)
        system = ["zh-Hans-CN", "en-GB"]
        preferences.refreshSystem()
        precondition(preferences.choice == .system && preferences.active == .simplifiedChinese)
        precondition(label != model.plot.label && source == model.frame.source)
        precondition(model.page.id == frame && model.frame.displaySource != english)
        precondition(L("Records found · {0}", 17) != englishError && L("Records found · {0}", 17).contains("17"))
        preferences.choose(.english)
        precondition(model.frame.displaySource == english && preferences.active == .english)
        let next = DeskLanguage(defaults: defaults, preferredLanguages: { system })
        precondition(next.choice == .english && next.system == .simplifiedChinese)
        next.choose(.simplifiedChinese)
        system = ["en-US"]
        next.refreshSystem()
        precondition(next.active == .simplifiedChinese && next.system == .english)
        let restored = DeskLanguage(defaults: defaults, preferredLanguages: { system })
        precondition(restored.active == .simplifiedChinese && restored.choice == .simplifiedChinese)
        restored.choose(.system)
        precondition(restored.active == .english && defaults.object(forKey: DeskLanguage.preferenceKey) == nil)
        defaults.set("obsolete", forKey: DeskLanguage.preferenceKey)
        let fallback = DeskLanguage(defaults: defaults, preferredLanguages: { ["es"] })
        precondition(fallback.choice == .system && fallback.active == .english)
        print("English, Chinese, preference persistence, live system changes and existing frames passed")
    }

    static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ScopeError("ScopeDesk operation timed out")
    }

    static func captureModes(_ root: URL) async throws {
        let desk = DeskModel()
        desk.stacked = false
        desk.vertical["A0"] = .init(gain: 3, shift: -0.25)
        desk.trigger.level = 8
        desk.plot = .xy
        desk.autoScale()
        precondition(desk.stacked && desk.vertical.isEmpty && desk.plot == .time)
        precondition((2999...3001).contains(desk.viewport.range.count) && abs(desk.trigger.level) < 1e-6)
        precondition(desk.viewport.bounds == desk.recordRange && desk.viewport.range.contains(desk.a))
        desk.request.simulation.samples = 1024
        desk.request.simulation.channels["A0"]?.noiseV = 0.5
        desk.capture = ScopeCaptureSettings(mode: .average, averages: 4)
        desk.acquire()
        try await wait { !desk.locked }
        precondition(desk.error == nil && desk.frame.metadata.details["averages"] == "4")
        precondition(desk.history.count == 2 && desk.frame.first == 0 && desk.frame.count == 1024)
        var expected = ScopeAverage()
        for i in 0..<4 {
            var sim = desk.request.simulation
            sim.seed += UInt64(i)
            try expected.include(.simulate(sim))
        }
        let mean = try expected.result()
        precondition(desk.frame.values == mean.values)
        desk.capture.mode = .peak
        desk.acquire()
        try await wait { !desk.locked }
        precondition(desk.frame.peakWidth == 16 && desk.frame.first == 1024)
        let peaks = root.appendingPathComponent("peaks.csv")
        try desk.selection.write(.peaks, to: peaks, analysis: nil)
        let lines = try String(contentsOf: peaks, encoding: .utf8).split(separator: "\n")
        precondition(lines.count == 65 && lines[1].hasPrefix("A0,V,1024,16,"))
        desk.capture.mode = .average
        desk.capture.averages = 256
        let before = desk.serial
        desk.acquire()
        precondition(desk.running)
        desk.stop()
        try await wait { !desk.locked }
        precondition(desk.status == L("Stopped") && desk.serial == before)

        desk.capture = ScopeCaptureSettings(mode: .roll, rollDepth: 128)
        let configured = desk.trigger
        desk.armed = true
        let run = try DeskRecording(parent: root, limit: 10)
        desk.fps = 20
        desk.acquire(loop: true, recording: run)
        try await wait { !desk.locked }
        precondition(!desk.armed && desk.error == nil && desk.request.simulation.samples == 1024)
        precondition(desk.trigger == configured)
        precondition(desk.frame.count == 128 && desk.frame.first == 2080 && desk.frame.metadata.details["rollResets"] == "0")
        let first = try ScopeSnapshot.read(run.folder.appendingPathComponent("000001.scope"))
        precondition(first.count == 16 && first.first == 2048 && first.metadata.details["acquisition"] == nil)
        var sim = desk.request.simulation
        sim.samples = 128
        let whole = try ScopeFrame.simulate(sim, first: 2080)
        precondition(whole.values == desk.frame.values)

        var input = DeskRequest()
        let file = root.appendingPathComponent("average.scope")
        try ScopeSnapshot.write(whole, to: file)
        input.source = .file
        input.file = file
        input.limit = 64
        let pair = ScopeCaptureSettings(mode: .average, averages: 2)
        let average = try DeskCapture(input, settings: pair, loop: false)
        let part = try await average.next(), result = try await average.next()
        precondition(part?.pending == 1 && result?.more == false)
        precondition(result?.input.offset == 0)
        precondition(result?.page?.frame.count == 64 && result?.page?.frame.first == whole.first)
        let x = whole.values["A0"]!
        precondition(abs(result!.page!.frame.values["A0"]![42] - (x[42] + x[106]) / 2) < 1e-12)
        input.followLatest = true
        do { _ = try DeskCapture(input, settings: pair, loop: false); fatalError("would hang on single") } catch is ScopeError {}
        let stream = try DeskCapture(input, settings: pair, loop: true)
        let one = try await stream.next(), unchanged = try await stream.next()
        precondition(one?.pending == 1 && unchanged == nil)
        try ScopeSnapshot.write(whole, to: file)
        let two = try await stream.next()
        precondition(two?.page?.frame.metadata.details["averages"] == "2")
        try ScopeSnapshot.write(whole, to: file)
        _ = try await stream.next()
        let alien = try ScopeFrame(channels: whole.channels, values: whole.values, unit: whole.unit,
                                   startS: whole.startS, intervalS: whole.intervalS, source: "unrelated",
                                   first: whole.first, metadata: whole.metadata)
        try ScopeSnapshot.write(alien, to: file)
        do { _ = try await stream.next(); fatalError("mixed streams") } catch is ScopeError {}
        input.source = .device
        input.monitorCache = true
        let monitor = try DeskCapture(input, settings: .init(), loop: true, read: { _ in whole })
        let seen = try await monitor.next(), same = try await monitor.next()
        precondition(seen?.page != nil && same == nil)
        do { _ = try DeskCapture(input, settings: pair, loop: true); fatalError("cached average") } catch is ScopeError {}
    }

    static func sharedStream(_ root: URL) async throws {
        let file = root.appendingPathComponent("live.scope")
        let shared = root.appendingPathComponent("temporary-publication.scope")
        let desk = DeskModel(sharedURL: shared)
        var sim = ScopeSimulation()
        sim.samples = 1100
        try ScopeSnapshot.write(.simulate(sim), to: file)
        desk.request.limit = 512
        desk.fps = 20
        desk.open(file)
        try await wait { !desk.locked }
        desk.trigger = TriggerSearch(pretrigger: 50, length: 256)
        desk.armed = true
        desk.shareRun = true
        desk.acquire(loop: true)
        try await wait { !desk.locked }
        let last = try ScopeSnapshot.read(shared)
        precondition(desk.error == nil && desk.trigger.length == 256 && desk.frame.count == 76)
        precondition(last.first == 1024 && last.count == 76 && !desk.shareRun)
        let suggestion = try JSONDecoder().decode(AnalysisHint.self, from: last.analysisHint!)
        precondition(suggestion.first == 0 && suggestion.count == last.count)

        desk.request.offset = 0
        desk.request.followLatest = true
        desk.shareRun = true
        let before = desk.serial
        desk.acquire(loop: true)
        try await wait { desk.serial > before }
        desk.select("A1")
        desk.autoScale()
        precondition(desk.triggerChannel == "A0")
        try ScopeSnapshot.write(.simulate(sim, first: 750), to: file)
        try await wait { desk.serial >= before + 2 }
        precondition(desk.selection.event?.channel == "A0")
        try await wait { (try? ScopeSnapshot.read(shared).first) == 750 }
        desk.stop()
        try await wait { !desk.locked }
        precondition(desk.error == nil && !desk.shareRun)
        let live = try ScopeSnapshot.read(shared)
        let gate = try JSONDecoder().decode(AnalysisHint.self, from: live.analysisHint!)
        precondition(gate.first == desk.gateRange.lowerBound && gate.count == desk.gateRange.count && gate.first > 0)

        let recording = try DeskRecording(parent: root, limit: 10)
        sim.samples = 768
        try ScopeSnapshot.write(.simulate(sim), to: file)
        desk.armed = false
        desk.request.followLatest = false
        desk.request.limit = 256
        desk.capture = ScopeCaptureSettings(mode: .average, averages: 2)
        desk.acquire(loop: true, recording: recording)
        try await wait { !desk.locked }
        let names = try FileManager.default.contentsOfDirectory(atPath: recording.folder.path)
        precondition(desk.recorded == names.count && desk.recorded == 3 && desk.error != nil)
        precondition(desk.frame.metadata.details["averages"] == "2" && desk.request.offset == 0)
    }

    static func signalWorkspace(_ root: URL) async throws {
        let desk = DeskModel()
        desk.showSignalDemo(.pwm)
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        precondition(desk.primary == "A0" && desk.inspector == 2 && desk.current?.pwm?.total == 80)
        let initial = desk.frame
        desk.apply(.init(operation: .invert))
        try await wait { !desk.locked }
        desk.acquire()
        try await wait { !desk.locked }
        precondition(desk.primary == "M" && desk.frame.first == initial.count && desk.appliedMath != nil)
        desk.showSignalDemo(.pwm)
        try await wait { !desk.locked }
        precondition(desk.primary == "A0" && desk.frame.first == 0 && desk.appliedMath == nil)
        precondition(desk.frame.values == initial.values)
        desk.request.simulation.samples = 48_000
        desk.acquire()
        try await wait { !desk.locked }
        desk.setGate(.cursors)
        desk.a = 301; desk.b = 47_812
        desk.pwm.minDutyPercent = 25; desk.pwm.maxDutyPercent = 75
        desk.pwm.issuesOnly = true
        await desk.refreshAnalysis()
        precondition(desk.current?.pwm?.next == 96)
        desk.turnSignalPage(96)
        await desk.refreshAnalysis()
        let p = desk.current!.pwm!
        precondition(p.offset == 96 && p.issueCount == p.matches && p.total > p.matches)
        let report = try JSONSerialization.jsonObject(with: desk.selection.report(desk.current!)) as! [String: Any]
        precondition((report["pwm"] as? [String: Any])?["total"] as? Int == p.total && report["first"] as? Int == 301)
        let item = p.cycles[0]
        let file = root.appendingPathComponent("cycles.csv")
        try desk.selection.write(.cycles, to: file, analysis: desk.current)
        let cycles = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        precondition(cycles.count == p.matches + 1 && cycles[97].hasPrefix("\(item.index),A0,\(item.first),"))
        desk.showCycleInTime(item)
        precondition(desk.plot == .time && desk.cursors && desk.a == Int(item.crossingSample.rounded()) && desk.b - desk.a == 100)
        precondition(desk.viewport.range.contains(desk.a) && desk.viewport.range.contains(desk.b))
        desk.setGate(.visible)
        desk.restoreSignalView()
        precondition(desk.plot == .pwm && desk.signalOffset == 96 && desk.gateRange == 301..<47_813)
        desk.pwm.issuesOnly = false
        precondition(desk.signalOffset == 0)
        desk.showSignalDemo(.integrity)
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        let e = desk.current!.integrity!.eye!
        precondition(e.maskHits == 0 && desk.current?.eyeImage?.width == 640 && desk.current?.eyeImage?.height == 320)
        let timing = desk.current!.integrity!.timing!
        precondition(timing.total == desk.current!.integrity!.crossings && !timing.trend.isEmpty)
        desk.integrityView = .timing
        desk.showTimingInTime(timing.worst)
        precondition(desk.plot == .time && desk.a == timing.worst.first && desk.b == desk.a + 1)
        desk.restoreSignalView()
        precondition(desk.plot == .integrity && desk.integrityView == .timing && desk.gate == .record)
        desk.integrityView = .eye
        desk.integrity.bitRateHz = 25_000
        desk.integrity.maskWidthUI = 1
        desk.integrity.maskHeight = 0.85
        await desk.refreshAnalysis()
        let mask = desk.current!.integrity!.eye!
        precondition(mask.maskEvents > 96 && mask.violations.count == 96 && mask.next == 96)
        let violations = root.appendingPathComponent("violations.csv")
        try desk.selection.write(.mask, to: violations, analysis: desk.current)
        let events = try String(contentsOf: violations, encoding: .utf8).split(separator: "\n")
        precondition(events.count == mask.maskEvents + 1 && events[1].hasPrefix("0,A0,\(mask.firstMaskSample!),"))
        let summary = try JSONSerialization.jsonObject(with: desk.selection.report(desk.current!)) as! [String: Any]
        let signal = summary["integrity"] as! [String: Any]
        precondition((signal["eye"] as? [String: Any])?["maskHits"] as? Int == mask.maskHits && signal["eyeImage"] == nil)
        desk.turnSignalPage(96)
        await desk.refreshAnalysis()
        let hit = desk.current!.integrity!.eye!.violations[0]
        desk.showSignalInTime(hit.first, hit.count)
        precondition(desk.plot == .time && desk.a == hit.first && desk.viewport.range.contains(desk.b))
        desk.restoreSignalView()
        desk.integrity = .init(uiSamples: 3)
        await desk.refreshAnalysis()
        precondition(desk.current?.integrity?.eye == nil && desk.current?.eyeImage == nil && desk.analysisError == nil)
        desk.integrity.maskHeight = 2
        await desk.refreshAnalysis()
        precondition(desk.analysisError != nil && desk.current == nil)
        desk.integrity = .init()
        desk.acquire(loop: true)
        try await wait { desk.running && desk.current?.integrity?.eye != nil }
        desk.stop()
        try await wait { !desk.locked }
        precondition(desk.error == nil && desk.analysisError == nil)
    }

    static func logicWorkspace() async throws {
        let desk = DeskModel()
        for bus in LogicBus.allCases {
            desk.showLogicDemo(bus)
            try await wait { !desk.locked }
            await desk.refreshAnalysis()
            guard let report = desk.logicReport else {
                throw ScopeError("\(bus.title) demo unavailable \(desk.analysisError ?? desk.error ?? "")")
            }
            precondition(desk.plot == .logic && desk.inspector == 4 && desk.logic.bus == bus)
            precondition(report.total > 0 && report.errorCount == 0 && report.events.count <= 96)
            let json = try JSONSerialization.jsonObject(with: desk.selection.report(desk.current!)) as! [String: Any]
            precondition((json["logic"] as? [String: Any])?["total"] as? Int == report.total)
            if bus == .spi {
                let before = desk.logic
                desk.swapSPIData()
                await desk.refreshAnalysis()
                precondition(desk.logic.data == before.secondary && desk.logic.secondary == before.data)
                precondition(desk.logic.clock == before.clock && desk.logic.select == before.select)
                let word = desk.logicReport!.events.first { $0.kind == "word" }!
                let original = report.events.first { $0.kind == "word" }!
                precondition(word.fields["mosi"] == original.fields["miso"] && word.fields["miso"] == original.fields["mosi"])
                desk.swapSPIData()
                precondition(desk.logic == before)
            }
            if bus == .spiflash || bus == .pmbus {
                let pins = desk.logic.names
                desk.changeBus(bus == .spiflash ? .spi : .i2c)
                await desk.refreshAnalysis()
                precondition(desk.logic.names == pins && desk.logicReport?.errorCount == 0)
                precondition((desk.logicReport?.total ?? 0) > report.total)
            }
        }
        desk.showLogicDemo(.canfd)
        try await wait { !desk.locked }
        desk.showLogicDemo(.canfd)
        try await wait { !desk.locked }
        precondition(desk.frame.first == 0 && desk.frame.startS == 0)
        desk.changeBus(.uart)
        desk.identifyBus()
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        precondition(desk.recentDetection?.identified?.options.bus == .canfd && desk.logic.bus == .canfd)
        precondition(desk.logicReport?.dataBaud == 2_000_000 && desk.logicReport?.errorCount == 0)
        desk.focusLogicEvent(1)
        precondition(desk.selectedLogicEvent?.first == 3960 && desk.busView.range.contains(3960))
        desk.showLogicInTime()
        precondition(desk.plot == .time && desk.cursors && desk.a == 3960 && desk.b == 5944)
        desk.showLogicDemo(.dmx512)
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        precondition(desk.logicReport?.next == 96)
        desk.turnLogicPage(480)
        await desk.refreshAnalysis()
        precondition(desk.logicReport?.events.last?.fields["slot"] == "512" && desk.logicReport?.next == nil)
        desk.focusLogicEvent(512)
        precondition(desk.selectedLogicEvent?.fields["slot"] == "512")
        let csv = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
        defer { try? FileManager.default.removeItem(at: csv) }
        try desk.selection.write(.decoded, to: csv, analysis: desk.current)
        let rows = try String(contentsOf: csv, encoding: .utf8).split(separator: "\n")
        precondition(rows.count == 514 && rows[1].hasPrefix("0,dmx512,") && rows[513].hasPrefix("512,dmx512,"))
        desk.logic.threshold = 10
        precondition(desk.logicOffset == 0 && desk.selectedLogicEvent == nil)
        desk.showAnalogDemo()
        try await wait { !desk.locked }
        precondition(desk.plot == .time && desk.frame.metadata.format == "simulation" && desk.frame.count == 8192)
        try desk.request.simulation.validate()
    }

    static func reference() async throws {
        let model = DeskModel()
        model.pinReference()
        try await wait { !model.locked }
        precondition(model.activeReference?.frame.channels == ["A0"])
        model.request.simulation.channels["A0"]?.offsetV = 0.25
        model.acquire()
        try await wait { !model.locked }
        model.viewport.set(first: 80, count: 1024)
        model.setGate(.visible)
        model.referenceLag = 32
        await model.refreshAnalysis()
        let comparison = model.current!.referenceComparison!
        precondition(abs(comparison.rmsDifference - 0.25) < 1e-12 && comparison.lagSamples == 0)
        let report = try JSONSerialization.jsonObject(with: model.selection.report(model.current!)) as! [String: Any]
        let ref = report["referenceComparison"] as! [String: Any]
        precondition(ref["sourceFirst"] as? Int == 80 && ref["count"] as? Int == 1024 && ref["channel"] as? String == "A0")
        model.subtractReference()
        try await wait { !model.locked }
        precondition(model.primary == "M" && model.page.math!.frame.count == 8192 && !model.showReference)
        precondition(model.page.math!.frame.values["M"]!.allSatisfy { abs($0 - 0.25) < 1e-12 })
        model.showReference = true
        model.request.simulation.rateHz = 2_000_000
        model.acquire()
        try await wait { !model.locked }
        precondition(model.page.math == nil && model.reference != nil && model.activeReference == nil)
        model.request.simulation.rateHz = 1_000_000
        model.request.simulation.samples = 2048
        model.acquire()
        try await wait { !model.locked }
        precondition(model.activeReference == nil && model.error == nil)
        model.clearReference()
        precondition(model.reference == nil)
        model.apply(.init(operation: .subtract))
        try await wait { !model.locked }
        model.armed = true
        model.triggerChannel = "A0"
        model.request.simulation.channels = ["B0": ScopeSimulation().channels["B0"]!]
        model.acquire()
        try await wait { !model.locked }
        precondition(model.channels == ["B0"] && model.error == nil && !model.armed && model.appliedMath == nil)
        var device = DeskRequest()
        device.source = .device
        var changed = device
        changed.card = "B"
        precondition(changed.hasSameInputs(as: device))
        changed.cache = .dma
        precondition(!changed.hasSameInputs(as: device))
    }

    /// Use the same selection, annotation and export methods as the buttons.
    static func instruments(_ root: URL) async throws {
        let desk = DeskModel()
        desk.showMeterDemo(.dmm)
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        let first = desk.current!.dmm!
        precondition(first.series.plan.total == 120 && first.series.trend.count == 120)
        let d = first.series.latest!
        precondition(abs(d.value! - 3.3) < 0.002 && abs(d.acRMS - 0.2 / sqrt(2)) < 0.002)
        desk.turnSignalPage(96)
        await desk.refreshAnalysis()
        precondition(desk.meterLog.frames == 1 && desk.current?.dmm?.series.readings.count == 24)
        desk.zeroMeter()
        await desk.refreshAnalysis()
        precondition(desk.dmm.relative == d.absolute && desk.current?.dmm?.series.latest?.value == 0)
        desk.holdReading()
        let pinned = desk.heldMeter!
        desk.fps = 20
        desk.acquire(loop: true)
        try await wait { desk.meterLog.frames >= 3 }
        desk.stop()
        try await wait { !desk.locked }
        precondition(desk.serial > pinned.serial && desk.displayedLog.frames == 1 &&
                     desk.displayedMeter?.key.id == pinned.selection.page.id && desk.page.id != pinned.selection.page.id)
        let file = root.appendingPathComponent("held.csv")
        try pinned.selection.write(.meter, to: file, analysis: pinned.analysis)
        let csv = try String(contentsOf: file, encoding: .utf8).split(separator: "\n")
        precondition(csv.count == 121 && csv[1].hasPrefix("0,A0,0,0,200,"))
        desk.holdReading()
        precondition(desk.heldMeter == nil && desk.displayedLog.frames > 1)
        desk.resetMeterLog()
        precondition(desk.meterLog.frames == 1)
        desk.setDMMMode(.currentDC)
        await desk.refreshAnalysis()
        precondition(desk.analysisError != nil && desk.current == nil)
        desk.select("A1")
        desk.dmm.shuntOhms = 0.1
        await desk.refreshAnalysis()
        precondition(abs(desk.current!.dmm!.series.latest!.value! - 0.12) < 1e-9 && desk.dmm.relative == nil)

        desk.showMeterDemo(.counter)
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        let report = desk.current!.counter!
        precondition(report.series.plan.total == 100 && report.series.alerts > 10 && report.series.alerts < 50)
        precondition(report.series.statistics!.minimum > 9750 && report.series.statistics!.maximum < 10250)
        desk.turnSignalPage(96)
        await desk.refreshAnalysis()
        let gate = desk.current!.counter!.series.readings[0]
        desk.showSignalInTime(gate.first, gate.count)
        precondition(desk.plot == .time && desk.a == 96000 && desk.b == 97000)
        desk.restoreSignalView()
        precondition(desk.plot == .counter && desk.signalOffset == 96)
        desk.setCounterMode(.ratio)
        await desk.refreshAnalysis()
        precondition(desk.counter.other == "A1" && desk.current?.counter?.totalOtherEdges == 399)
        desk.select("A1")
        precondition(desk.counter.other == "A0")
        desk.setCounterMode(.rpm)
        desk.counter.gate = .init(seconds: 0.0001)
        let raw = root.appendingPathComponent("meter.raw")
        try Data(repeating: 1, count: 1024).write(to: raw)
        desk.open(raw)
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        precondition(desk.counter.mode == .frequency && desk.counter.gate.seconds == nil &&
                     desk.dmm.mode == .dc && desk.current?.counter?.series.latest?.status == .noSignal)
    }

    static func audioWorkspace(_ root: URL) async throws {
        let desk = DeskModel()
        desk.showAudioDemo()
        try await wait { !desk.locked }
        await desk.refreshAnalysis()
        guard let audio = desk.current?.audio else { throw ScopeError(desk.analysisError ?? "Missing audio result") }
        precondition(desk.plot == .audio && audio.samplesUsed == 32_768 && desk.inspector == 2)
        precondition(abs(audio.thdPercent! - 1.118034) < 0.003 && audio.dBV != nil && audio.dBFS == nil)
        let peaks = desk.current!.audioPeaks!
        for logarithmic in [true, false] {
            for zoom: ClosedRange<Double>? in [nil, 1950...2510, 750...751, 501...19999] {
                let axis = AudioAxis(audio, peaks: peaks, zoom: zoom, logarithmic: logarithmic)
                precondition(axis.unit == "dBV" && abs(axis.db(sqrt(2))!) < 1e-12 && axis.db(0) == nil)
                let all = axis.bins
                let expected = peaks.extrema(all.lowerBound..<(all.upperBound + 1)).high
                for columns in [1, 11, 793] {
                    let shown = (0..<columns).compactMap { axis.peak(at: $0, columns: columns) }
                    precondition(shown.contains(expected) && shown.sorted() == shown && Set(shown).count == shown.count)
                    precondition(all.contains(axis.nearest(0, columns: columns)) &&
                                 all.contains(axis.nearest(1, columns: columns)))
                }
                for tick in axis.ticks {
                    precondition(abs(axis.frequency(axis.fraction(tick)) / tick - 1) < 1e-12)
                }
            }
        }
        let query = desk.key
        desk.audioLogarithmic = false
        desk.audioHarmonic = 2
        desk.audioZoom = 1_900...2_100
        precondition(query == desk.key && desk.current != nil)
        desk.audio.highHz = 30_000
        precondition(desk.current == nil && desk.audioZoom == nil && desk.audioHarmonic == nil)
        await desk.refreshAnalysis()
        precondition(desk.analysisError != nil && desk.current == nil)
        desk.audio = .init(fullScale: 1.2)
        desk.select("A1")
        await desk.refreshAnalysis()
        precondition(desk.analysisError == nil && desk.current?.audio?.dBFS != nil)

        for bus in [LogicBus.i2s, .lj, .rj, .tdm] {
            desk.showLogicDemo(bus)
            try await wait { !desk.locked }
            desk.toggle("A1")
            desk.select("B0")
            desk.setGate(.cursors)
            desk.a = 53
            desk.b = desk.frame.count - 48
            await desk.refreshAnalysis()
            precondition(desk.busView.range.count < desk.gateRange.count)
            desk.turnLogicPage(96)
            await desk.refreshAnalysis()
            desk.focusLogicEvent(102)
            let key = desk.key, view = desk.busView, event = desk.selectedLogicEvent!.first
            let history = desk.history.count
            if bus == .tdm {
                desk.extractPCM(slotIndices: [1, 1])
                try await wait { !desk.locked }
                precondition(desk.error != nil && desk.key == key && desk.pcmBus == nil)
                desk.error = nil
            }
            desk.extractPCM(slotIndices: [1, 0], nominalRateHz: 48_000)
            try await wait { !desk.locked }
            precondition(desk.error == nil && desk.pcmBus == bus && desk.plot == .audio)
            precondition(desk.frame.count == 1022 && desk.frame.channels == ["PCM1", "PCM0"] && desk.primary == "PCM1")
            precondition(desk.gate == .record && !desk.cursors && desk.history.count == history && desk.hidden.isEmpty)
            await desk.refreshAnalysis()
            precondition(abs(desk.current!.audio!.fundamentalHz! - 1500) < 0.01)
            precondition(desk.current?.audio?.fullScale == 1 && desk.current?.audio?.dBV == nil)
            desk.select("PCM0")
            await desk.refreshAnalysis()
            precondition(abs(desk.current!.audio!.fundamentalHz! - 750) < 0.01)
            let wav = root.appendingPathComponent("desk-\(bus.rawValue).wav")
            try desk.selection.write(.wav, to: wav, analysis: desk.current)
            let saved = try ScopeFrame.load(wav)
            precondition(saved.values["PCM0"] == desk.frame.values["PCM1"] && saved.values["PCM1"] == desk.frame.values["PCM0"])
            desk.returnToLogic()
            await desk.refreshAnalysis()
            precondition(desk.pcmBus == nil && desk.key == key && desk.busView == view && desk.logicOffset == 96)
            precondition(desk.selectedLogicEvent?.first == event && desk.hidden.contains("A1") && desk.primary == "B0")
            precondition(desk.cursors && desk.gate == .cursors && desk.a == 53 && desk.b == desk.frame.count - 48)
            // A partial first frame and sparse slot selection both change
            // how an audio point maps to an event in the source gate.
            let slot = bus == .tdm ? 3 : 1
            desk.extractPCM(slotIndices: [slot])
            try await wait { !desk.locked }
            desk.plot = .time
            desk.toggleCursor()
            desk.a = 763
            let value = desk.frame.values["PCM\(slot)"]![desk.a]
            desk.revealPCMWord(at: -1)
            precondition(desk.pcmBus == bus)
            desk.revealPCMWord(at: desk.a)
            await desk.refreshAnalysis()
            guard let word = desk.selectedLogicEvent else { throw ScopeError("No bus event for the PCM sample") }
            precondition(desk.logicOffset > 96 && desk.plot == .logic && desk.busView.range.contains(word.first))
            precondition(desk.gateRange == key.range && word.fields["slot"] == String(slot))
            precondition(word.fields["sample"] == String(Int(value * 32768)) && word.fields["frame"] != nil)
        }
        desk.setGate(.record)
        await desk.refreshAnalysis()
        desk.extractPCM()
        try await wait { !desk.locked }
        precondition(desk.pcmBus == .tdm && desk.channels.count == 4)
        desk.showAnalogDemo()
        try await wait { !desk.locked }
        precondition(desk.pcmBus == nil && desk.frame.metadata.format == "simulation")
    }

    static func radioWorkspace(_ root: URL) async throws {
        let desk = DeskModel()
        func ready() async throws -> DeskPage.Analysis {
            try await wait { !desk.locked }
            await desk.refreshAnalysis()
            guard desk.error == nil, let result = desk.current else {
                throw ScopeError(desk.error ?? desk.analysisError ?? "Missing RF report")
            }
            return result
        }
        desk.showRadioDemo(.multitone)
        let rf = try await ready()
        let report = rf.rf!
        precondition(desk.plot == .rf && !desk.radio.complex && report.levelUnit == "dBm")
        precondition(abs(report.level(report.peak!.power, scale: .tone)! - 3.9794) < 0.001)
        precondition(rf.rfPreview?.image?.height == 79 && rf.rfPreview?.image?.width == 512)
        precondition(desk.radio.selection(report) == 875_000...1_000_000)
        var axis = RFViewport(report, zoom: nil)
        precondition(axis.center == 1e6 && axis.span == 2e6)
        precondition(axis.changed(span: 440_000) == 780_000...1_220_000)
        precondition(axis.changed(center: 300_000) == 0...600_000)
        let clipped = axis.changed(center: -1_000_000)!
        precondition(clipped == 0...(2 * report.binHz))
        let ticks = RadioTick.ticks(start: 780_000, span: 440_000, width: 690)
        precondition(ticks.map(\.value) == [8e5, 9e5, 1e6, 1.1e6, 1.2e6])
        precondition(ticks[2].fraction == 0.5)
        var visual = desk.radio
        visual.rf.waterfallRows = 0
        precondition(visual.display == .trace)
        visual.switchDisplay(.waterfall)
        precondition(visual.display == .waterfall && visual.rf.waterfallRows > 0)
        desk.radio.zoom = 810_000...1_240_000
        desk.radio.marker = .b
        desk.radio.mark(report.nearestBin(1_125_000), report)
        desk.radio.display = .waterfall
        desk.radio.scale = .psd
        precondition(desk.radio.range(report).count < 500 && desk.current != nil)
        precondition(desk.radio.levelUnit(report) == "dBm/Hz")
        desk.radio.waterfallRow = 23
        let segment = report.waterfall.sampleRange(23)
        desk.locateWaterfall()
        precondition(desk.plot == .time && desk.a == segment.lowerBound && desk.b + 1 == segment.upperBound)
        desk.restoreSignalView()
        precondition(desk.current != nil && desk.radio.markerB == 1_125_000)
        desk.radio.display = .zero
        desk.radio.selectSegment(4, in: report.trend)
        desk.locateSegment()
        precondition(desk.plot == .time && desk.a == 4 * 2048 && desk.b == desk.a + 4095)
        desk.restoreSignalView()
        precondition(desk.radio.display == .zero && desk.radio.trendIndex == 4)
        desk.radio.setHold(true)
        let held = try await ready()
        precondition(held.rfPreview?.hold?.traces.frames == 1)
        desk.radio.showHeldMean = true
        desk.radio.zoom = nil
        let redisplayed = try await ready()
        precondition(redisplayed.rfPreview?.hold?.traces.frames == 1)
        desk.radio.rf.fftSize = 2048
        precondition(desk.radio.trendIndex == nil && desk.radio.waterfallRow == nil)
        precondition(desk.current == nil)
        desk.acquire()
        let next = try await ready()
        precondition(next.rf?.fftSize == 2048 && desk.frame.first == RFDemo.multitone.length)
        precondition(next.rfPreview?.hold?.traces.frames == 1)
        desk.acquire()
        let accumulated = try await ready()
        let history = accumulated.rfPreview!.hold!.traces
        precondition(history.frames == 2 && history.segments == 2 * next.rf!.segmentCount)
        for i in history.maxPower.indices {
            precondition(history.maxPower[i] == max(next.rf!.maxPower[i], accumulated.rf!.maxPower[i]))
            precondition(history.minPower[i] == min(next.rf!.minPower[i], accumulated.rf!.minPower[i]))
        }
        desk.radio.setHold(true)
        let restarted = try await ready()
        precondition(restarted.rfPreview?.hold?.traces.frames == 1)
        desk.acquire(loop: true)
        try await wait { (desk.current?.rfPreview?.hold?.traces.frames ?? 0) >= 3 || desk.error != nil }
        desk.stop()
        let live = try await ready()
        let count = live.rfPreview!.hold!.traces.frames
        precondition(count >= 3 && live.rfPreview!.hold!.traces.segments == count * live.rf!.segmentCount)
        desk.plot = .time
        _ = try await ready()
        desk.plot = .rf
        let returned = try await ready()
        precondition(returned.rfPreview?.hold?.traces.frames == count)
        desk.radio.setHold(false)
        let off = try await ready()
        precondition(off.rfPreview?.hold == nil && off.rf?.meanPower == live.rf?.meanPower)
        desk.radio.ddc.centerHz = 0
        let id = desk.page.id
        guard case .failure = desk.ddcPreview else { fatalError("real DC preview must fail") }
        desk.downconvert()
        try await wait { !desk.locked }
        precondition(desk.page.id == id && !desk.hasDDC && desk.error != nil)
        desk.error = nil

        desk.showRadioDemo(.iq)
        let iq = try await ready()
        precondition(desk.plot == .iq && desk.radioPair && desk.radio.complex)
        precondition(iq.iq!.meanFrequencyHz! > 124_900 && iq.vectors?.density != nil)
        desk.selectVector(111)
        precondition(desk.selectedVectorSample == 111)
        let p = iq.iq!.point(111)
        let index = iq.vectors!.nearest(i: p.i, q: p.q)!
        let hit = iq.iq!.point(index)
        precondition(abs(hit.i - p.i) < 0.01 && abs(hit.q - p.q) < 0.01)
        desk.radio.iq.conjugate = true
        let conjugated = try await ready()
        precondition(conjugated.iq!.meanFrequencyHz! < -124_900)
        desk.plot = .rf
        let complex = try await ready()
        precondition(complex.rf!.isComplex && complex.rf!.minHz == -500_000 && complex.rf!.peak!.dBm == nil)
        axis = RFViewport(complex.rf!, zoom: nil)
        precondition(axis.center == 0 && axis.span == 1e6)
        let edge = axis.changed(center: 900_000)!
        visual.zoom = edge
        precondition(edge.upperBound == 500_000 && visual.range(complex.rf!).count == 2)
        axis = RFViewport(complex.rf!, zoom: -200_000...100_000)
        precondition(axis.changed(center: -100_000) == -250_000...50_000 && axis.changed(span: 1e6) == nil)
        for span in [1e-12, 0.31, 100, 1e12] {
            let marks = RadioTick.ticks(start: -0.45 * span, span: span, width: 700)
            precondition(marks.count >= 3 && marks.contains { $0.value == 0 })
            precondition(zip(marks, marks.dropFirst()).allSatisfy { $0.fraction < $1.fraction })
        }
        desk.showRadioDemo(.qamIF)
        _ = try await ready()
        desk.setGate(.cursors)
        desk.a = 269
        desk.b = 149_623
        desk.radio.markerA = 1_010_000
        let parent = desk.page.id, gate = desk.gateRange, serial = desk.serial
        let design = try desk.ddcPreview.get()
        precondition(design.filterTaps == 79 && design.bandwidthHz == 300_000 && design.outputRateHz == 1e6)
        desk.downconvert(to: .vsa)
        let v = try await ready()
        precondition(design.outputCount == desk.frame.count && design.outputFirst == desk.frame.first)
        precondition(desk.hasDDC && desk.ddcDepth == 1 && desk.centerHz == 1e6)
        precondition(desk.frame.channels == ["I", "Q"] && desk.radio.complex && desk.gate == .record)
        precondition(desk.primary == "I" && desk.secondary == "Q" && desk.serial == serial)
        let vsa = v.vsa!
        precondition(vsa.reliable && vsa.settings.modulation == .qam16 && vsa.evmRMSPercent! < 0.5)
        desk.radio.vsa = .init()
        desk.prepareRadio(previous: desk.frame, reset: true)
        precondition(desk.radio.vsa == vsa.settings)
        desk.radio.errorPlane = true
        let savedVSA = root.appendingPathComponent("saved-vsa.scope")
        try desk.selection.write(.snapshot, to: savedVSA, analysis: v)
        let worst = v.vectors!.first.peakIndex!
        precondition(vsa.symbols[worst].evmPercent == vsa.evmPeakPercent && desk.radio.index(v) == worst)
        desk.selectVector(13)
        let sample = desk.selectedVectorSample!
        desk.locateVector()
        precondition(desk.plot == .time && desk.a == Int(sample.rounded()) && desk.b == desk.a)
        desk.restoreSignalView()
        precondition(desk.plot == .vsa && desk.selectedVectorSample == sample)
        let child = desk.page.id
        desk.radio.ddc = .init(centerHz: 0, bandwidthHz: 180_000, decimation: 2)
        desk.downconvert(to: .iq)
        _ = try await ready()
        precondition(desk.ddcDepth == 2 && desk.frame.metadata.details["sourceStride"] == "8")
        desk.returnToInput()
        precondition(desk.page.id == child && desk.ddcDepth == 1 && desk.radio.symbolIndex == 13)
        let first = Int(desk.frame.metadata.details["inputFirst"]!)!
        desk.returnToInput(at: sample)
        precondition(!desk.hasDDC && desk.page.id == parent && desk.plot == .time)
        precondition(desk.a == Int((Double(first) + sample * 4).rounded()))
        desk.restoreSignalView()
        precondition(desk.plot == .rf && desk.gateRange == gate && desk.radio.markerA == 1_010_000)
        precondition(desk.radio.ddc == RFDemo.qamIF.ddcSettings && !desk.radio.complex)
        desk.acquire()
        _ = try await ready()
        precondition(desk.frame.first == RFDemo.qamIF.length)
        desk.showRadioDemo(.qam64)
        let baseband = try await ready()
        precondition(baseband.vsa?.uniqueDecisions == 64)
        let file = root.appendingPathComponent("radio.sigmf-meta")
        try desk.selection.write(.sigmf, to: file, analysis: baseband)
        let expected = desk.frame.values
        desk.open(file)
        _ = try await ready()
        precondition(desk.frame.values == expected && desk.request.demoRadio == nil)
        precondition(desk.radio.complex && desk.radio.rf.impedanceOhms == nil)
        desk.open(savedVSA)
        let restored = try await ready()
        precondition(desk.plot == .vsa && desk.inspector == 2 && desk.radio.errorPlane && !desk.hasDDC)
        precondition(restored.vsa?.settings == vsa.settings && restored.vsa?.evmRMSPercent == vsa.evmRMSPercent)
        precondition(desk.gate == .record && !desk.cursors && desk.centerHz == 1e6)
        print("Desktop RF: spectrum, waterfall, IQ, VSA, reversible DDC cascade, symbol links and SigMF passed")
    }

    static func radioSnapshots(_ folder: URL) async throws {
        let desk = DeskModel(), url = folder.appendingPathComponent("radio-selection.scope")
        func reopen() async throws {
            desk.plot = .time
            desk.radio = .init()
            desk.setGate(.record)
            desk.open(url)
            try await wait { !desk.locked }
            precondition(desk.error == nil)
        }
        desk.showRadioDemo(.iq)
        try await wait { !desk.locked }
        desk.select("Q")
        desk.radio.iq = .init(removeDC: true, conjugate: true)
        desk.radio.iqTrace = .phase
        desk.radio.ddc = .init(centerHz: 20_000, bandwidthHz: 180_000, decimation: 3, phaseDegrees: 7)
        let mixer = desk.radio.ddc
        desk.setGate(.cursors)
        desk.a = 257; desk.b = 8448
        await desk.refreshAnalysis()
        let iq = desk.current!.iq!
        let annotated = desk.selection.annotated(desk.frame, analysis: desk.current)
        try ScopeSnapshot.write(annotated, to: url)
        try await reopen()
        precondition(desk.plot == .iq && desk.primary == "Q" && desk.secondary == "I")
        precondition(desk.radio.iq == iq.settings && desk.radio.iqTrace == .phase && desk.radio.ddc == mixer)
        precondition(desk.gate == .cursors && desk.cursors && desk.gateRange == 257..<8449)
        await desk.refreshAnalysis()
        precondition(desk.current?.iq?.meanFrequencyHz == iq.meanFrequencyHz)
        desk.plot = .rf
        desk.radio.display = .zero
        desk.radio.trendLinear = true
        desk.radio.rf = .init(fftSize: 512, overlap: 0.75, lowHz: -135_000, highHz: -75_000)
        await desk.refreshAnalysis()
        let rf = desk.current!.rf!
        try desk.selection.write(.snapshot, to: url, analysis: desk.current)
        try await reopen()
        precondition(desk.plot == .rf && desk.radio.complex && desk.radio.rf == rf.settings)
        precondition(desk.gate == .record && desk.frame.first == 257 && desk.frame.count == 8192)
        precondition(desk.radio.display == .zero && desk.radio.trendLinear)
        await desk.refreshAnalysis()
        precondition(desk.current?.rf?.trend.power == rf.trend.power)

        // A valid DDC hint must never transform the saved data automatically.
        var sample = try RFDemo.qamIF.frame(first: 0, count: 8192)
        let action = AnalysisHint.Action.ddc(channel: "A0", quadrature: nil, settings: mixer)
        let valid = DDCSettings(centerHz: 999_000, bandwidthHz: 300_000, decimation: 4, phaseDegrees: -6)
        let ddc = AnalysisHint.Action.ddc(channel: "A0", quadrature: nil, settings: valid)
        sample.analysisHint = try JSONEncoder().encode(AnalysisHint(first: 0, count: sample.count, action: ddc))
        try ScopeSnapshot.write(sample, to: url)
        try await reopen()
        precondition(desk.plot == .rf && desk.radio.ddc == valid && !desk.hasDDC && desk.frame.values == sample.values)
        desk.request.limit = 512
        try await reopen()
        precondition(desk.frame.analysisHint == nil && desk.plot == .time && desk.frame.count == 512)
        desk.request.limit = Waveform.maxSamples
        for bad in [AnalysisHint(first: 0, count: sample.count, action: action),
                    AnalysisHint(first: Int.max, count: sample.count, action: ddc),
                    AnalysisHint(first: 0, count: 8192, action: .iq(channel: "A0", quadrature: "Q", settings: .init()))] {
            sample.analysisHint = try JSONEncoder().encode(bad)
            try ScopeSnapshot.write(sample, to: url)
            try await reopen()
            precondition(desk.plot == .time && !desk.hasDDC && desk.frame.count == 8192)
        }
        print("Desktop RF snapshots: restored channels, gates, zero-span, IQ and DDC settings, rejected unsafe hints")
    }

    static func radioRun(_ folder: URL) async throws {
        let shared = folder.appendingPathComponent("radio-live.scope")
        let desk = DeskModel(sharedURL: shared)
        func settled() async throws {
            try await wait { !desk.locked }
            if let error = desk.error { throw ScopeError(error) }
        }
        desk.showRadioDemo(.qamIF)
        try await settled()
        desk.setGate(.cursors)
        desk.a = 317; desk.b = 80_001
        let gate = desk.gateRange
        desk.downconvert(to: .vsa)
        try await settled()
        precondition(desk.followsDDC)
        let first = desk.frame.first
        desk.acquire()
        try await settled()
        precondition(desk.ddcDepth == 1 && desk.plot == .vsa && desk.history[0].frame.first == RFDemo.qamIF.length)
        precondition(desk.frame.first == first + RFDemo.qamIF.length / 4)
        let expected = try DDCResult(frame: desk.history[0].frame, range: gate, channel: "A0", settings: RFDemo.qamIF.ddcSettings)
        precondition(expected.frame.values == desk.frame.values)
        desk.radio.ddc = .init(centerHz: 0, bandwidthHz: 180_000, decimation: 2)
        desk.downconvert(to: .vsa)
        try await settled()
        let before = desk.serial
        desk.shareRun = true
        desk.acquire(loop: true)
        try await wait { desk.serial >= before + 2 && desk.current?.vsa?.reliable == true || desk.error != nil }
        desk.stop()
        try await settled()
        precondition(desk.ddcDepth == 2 && desk.followsDDC && desk.shared)
        let published = try ScopeSnapshot.read(shared)
        let hint = try JSONDecoder().decode(AnalysisHint.self, from: published.analysisHint!)
        guard case .vsa("I", "Q", let settings) = hint.action else { throw ScopeError("Run did not publish VSA settings") }
        precondition(settings.modulation == .qam16 && published.metadata.details["sourceStride"] == "8")
        precondition(published.values == desk.frame.values && published.first == desk.frame.first)
        let root = desk.history[0].frame
        let latest = try DDCResult(frame: root, range: gate, channel: "A0", settings: RFDemo.qamIF.ddcSettings)
        desk.returnToInput()
        precondition(desk.frame.values == latest.frame.values && desk.frame.first == latest.frame.first)
        desk.returnToInput()
        precondition(desk.frame.values == root.values && desk.gateRange == gate && !desk.followsDDC)
        desk.revoke()
        desk.showRadioDemo(.multitone)
        try await settled()
        desk.trigger = TriggerSearch(hysteresis: 0.01, pretrigger: 128, length: 8192)
        desk.search()
        try await settled()
        desk.show(3)
        let anchor = desk.match!.range.lowerBound
        desk.setGate(.cursors)
        desk.a = anchor + 127; desk.b = anchor + 3199
        desk.downconvert()
        try await settled()
        desk.acquire()
        try await settled()
        desk.returnToInput()
        precondition(desk.matchIndex == 3 && desk.a == desk.match!.range.lowerBound + 127)
        desk.clearTrigger()
        desk.setGate(.record)
        desk.downconvert()
        try await settled()
        desk.capture.mode = .roll
        desk.capture.rollDepth = 8192
        let base = desk.serial
        desk.acquire(loop: true)
        try await wait { desk.serial > base + 1 || desk.error != nil }
        desk.stop()
        try await settled()
        precondition(desk.followsDDC && desk.frame.metadata.format == "ddc")
        let roll = desk.history[0].frame
        let converted = try DDCResult(frame: roll, range: 0..<roll.count, channel: "A0", settings: RFDemo.multitone.ddcSettings)
        precondition(converted.frame.values == desk.frame.values)
        desk.showRadioDemo(.multitone)
        try await settled()
        precondition(desk.plot == .rf && !desk.hasDDC && desk.frame.first == 0)
        let file = folder.appendingPathComponent("complex-live.sigmf-meta")
        let samples = try RFDemo.qpsk.frame(first: 40, count: 6144)
        try SigMF.write(samples, i: "I", q: "Q", to: file)
        desk.request.limit = 2048
        desk.open(file)
        try await settled()
        desk.radio.ddc = .init(centerHz: 0, bandwidthHz: 200_000, decimation: 2)
        desk.downconvert()
        try await settled()
        desk.acquire(loop: true)
        try await settled()
        precondition(desk.hasDDC && desk.history[0].frame.first == 40 + 4096)
        desk.returnToInput()
        precondition(desk.frame.first == 4136 && desk.request.offset == 4096)
        print("Live DDC: gated Single, Run, Stop, trigger following, Roll, cascades, SigMF replay and VSA sharing passed")
    }

    static func exportSession(_ folder: URL) async throws {
        guard try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty else {
            throw ScopeError("Test session requires an empty directory")
        }
        let model = DeskModel()
        model.trigger = TriggerSearch(hysteresis: 0.01, pretrigger: 512, length: 4096)
        model.search()
        try await wait { !model.locked }
        model.apply(.init(operation: .subtract))
        try await wait { !model.locked }
        model.select("A0")
        model.setGate(.cursors)
        model.a = 900
        model.b = 2947
        model.plot = .spectrum
        model.frequencyRange = 0...2500
        model.compare = true
        model.maxLag = 250
        await model.refreshAnalysis()
        precondition(model.current != nil && model.match?.index == 1000 && model.gateRange.count == 2048)
        func save(_ name: String, _ type: DeskOutput) throws {
            try model.selection.write(type, to: folder.appendingPathComponent(name), analysis: model.current)
        }
        try save("capture.scope", .snapshot)
        try save("capture.csv", .csv)
        try save("trigger.csv", .relativeCSV)
        try save("report.json", .report)
        try save("spectrum.csv", .spectrum)
        model.exportMath = true
        try save("math.scope", .snapshot)

        // Exercise the same user-facing selection and export paths. Include
        // records with a nonzero source origin AND a nonzero gate origin.
        let desk = DeskModel()
        func export(_ name: String, rows: DeskOutput) throws {
            for output: DeskOutput in [.snapshot, .report, rows] {
                let url = folder.appendingPathComponent(name + "." + output.ext)
                try desk.selection.write(output, to: url, analysis: desk.current)
            }
        }
        for view: DeskPlot in [.pwm, .integrity] {
            desk.showSignalDemo(view)
            try await wait { !desk.locked }
            desk.acquire()
            try await wait { !desk.locked }
            precondition(desk.frame.first > 0 && desk.error == nil)
            desk.setGate(.cursors)
            desk.a = 301
            desk.b = 7_812
            if view == .pwm {
                desk.pwm.minDutyPercent = 25
                desk.pwm.maxDutyPercent = 75
                desk.pwm.issuesOnly = true
                desk.pwm.nominalHz = 10_000
            } else {
                desk.integrity.bitRateHz = 25_000
                desk.integrity.maskWidthUI = 0.96
                desk.integrity.maskHeight = 0.90
            }
            await desk.refreshAnalysis()
            if view == .pwm { try export("pwm", rows: .cycles) }
            else {
                try export("integrity", rows: .mask)
                desk.integrityView = .timing
                try desk.selection.write(.snapshot, to: folder.appendingPathComponent("timing.scope"), analysis: desk.current)
                try desk.selection.write(.timing, to: folder.appendingPathComponent("timing.csv"), analysis: desk.current)
            }
        }
        for view: DeskPlot in [.dmm, .counter] {
            desk.showMeterDemo(view)
            try await wait { !desk.locked }
            desk.acquire()
            try await wait { !desk.locked }
            desk.setGate(.cursors)
            desk.a = 13; desk.b = desk.frame.count - 9
            if view == .dmm {
                desk.dmm.relative = 3.3
                desk.dmm.lowerLimit = -0.0001
            }
            await desk.refreshAnalysis()
            desk.turnSignalPage(96)
            await desk.refreshAnalysis()
            try export(view == .dmm ? "dmm" : "counter", rows: .meter)
        }
        desk.showAudioDemo()
        try await wait { !desk.locked }
        desk.acquire()
        try await wait { !desk.locked }
        desk.setGate(.cursors)
        desk.a = 117
        desk.b = 3_011
        desk.audio = .init(fundamentalHz: 1_000, lowHz: 35, highHz: 15_000, harmonics: 6, fullScale: 1.2, maxFFT: 4096)
        await desk.refreshAnalysis()
        try export("audio", rows: .harmonics)
        try desk.selection.write(.spectrum, to: folder.appendingPathComponent("audio-fft.csv"), analysis: desk.current)
        for demo: RFDemo in [.multitone, .iq, .qamIF] {
            desk.showRadioDemo(demo)
            try await wait { !desk.locked }
            desk.acquire()
            try await wait { !desk.locked }
            if demo == .qamIF {
                desk.downconvert(to: .vsa)
                try await wait { !desk.locked }
            }
            desk.setGate(.cursors)
            desk.a = 83
            desk.b = 16_466
            if demo == .multitone {
                desk.radio.rf.waterfallRows = 5
                desk.radio.rf.waterfallColumns = 49
                desk.radio.rf.fftSize = 1024
                desk.radio.setHold(true)
            }
            if demo == .iq { desk.radio.iq = .init(removeDC: true, conjugate: true) }
            await desk.refreshAnalysis()
            switch demo {
            case .multitone:
                try export("rf", rows: .rfTrace)
                try desk.selection.write(.waterfall, to: folder.appendingPathComponent("waterfall.csv"), analysis: desk.current)
                try desk.selection.write(.rfTrend, to: folder.appendingPathComponent("zero.csv"), analysis: desk.current)
                desk.acquire()
                try await wait { !desk.locked }
                precondition(desk.gateRange == 83..<16_467)
                await desk.refreshAnalysis()
                precondition(desk.current?.rfPreview?.hold?.traces.frames == 2)
                try export("rfhold", rows: .rfTrace)
            case .iq: try export("iq", rows: .iq)
            case .qamIF:
                try export("vsa", rows: .symbols)
                try desk.selection.write(.sigmf, to: folder.appendingPathComponent("vsa.sigmf-meta"), analysis: desk.current)
            default: break
            }
        }
        for bus in LogicBus.allCases {
            desk.showLogicDemo(bus)
            try await wait { !desk.locked }
            if bus == .dmx512 || bus == .pmbus {
                desk.acquire()
                try await wait { !desk.locked }
                precondition(desk.frame.first > 0)
            }
            await desk.refreshAnalysis()
            try export("logic-" + bus.rawValue, rows: .decoded)
            if bus.audio {
                desk.extractPCM()
                try await wait { !desk.locked }
                await desk.refreshAnalysis()
                let name = "pcm-" + bus.rawValue
                try export(name, rows: .harmonics)
                try desk.selection.write(.wav, to: folder.appendingPathComponent(name + ".wav"), analysis: desk.current)
                desk.returnToLogic()
            }
        }
    }

    /// Build the portable lab through the same model and exporters as the app.
    static func exportRFExamples(_ folder: URL) async throws {
        let file = { (name: String) in folder.appendingPathComponent(name) }
        let desk = DeskModel(sharedURL: file("unused.scope"))
        func ready() async throws {
            try await wait { !desk.locked }
            if let error = desk.error { throw ScopeError(error) }
            await desk.refreshAnalysis()
            if let error = desk.analysisError { throw ScopeError(error) }
            precondition(desk.current != nil)
        }
        func save(_ type: DeskOutput, _ name: String) throws {
            try desk.selection.write(type, to: file(name), analysis: desk.current)
        }
        // Always start in a new directory. Open the IF snapshot in a fresh
        // workbench so no settings can leak over from a previous demo.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var page = try RFDemo.qamIF.frame(first: 0, count: RFDemo.qamIF.length)
        let ddc = AnalysisHint.Action.ddc(channel: "A0", quadrature: nil, settings: RFDemo.qamIF.ddcSettings)
        page.analysisHint = try JSONEncoder().encode(AnalysisHint(first: 0, count: page.count, action: ddc))
        try ScopeSnapshot.write(page, to: file("IF.scope"))
        desk.open(file("IF.scope"))
        try await ready()
        precondition(desk.plot == .rf && desk.radio.ddc == RFDemo.qamIF.ddcSettings)
        desk.downconvert(to: .vsa)
        try await ready()
        let before = desk.current!.vsa!
        precondition(before.reliable && before.symbolCount == 4079)
        try save(.snapshot, "VSA.scope")
        try save(.sigmf, "Baseband.sigmf-meta")
        try save(.report, "VSA.json")
        try save(.symbols, "Symbols.csv")
        let iq = desk.frame.values

        desk.showRadioDemo(.multitone)
        try await ready()
        desk.radio.rf.lowHz = 350_000
        desk.radio.rf.highHz = 410_000
        desk.radio.display = .zero
        try await ready()
        let trace = desk.current!.rf!.trend
        precondition(trace.power.count == 79)
        try save(.snapshot, "ZeroSpan.scope")
        try save(.rfTrend, "ZeroSpan.csv")

        desk.open(file("VSA.scope"))
        try await ready()
        precondition(desk.plot == .vsa && desk.frame.values == iq && desk.current?.vsa?.evmRMSPercent == before.evmRMSPercent)
        desk.open(file("ZeroSpan.scope"))
        try await ready()
        precondition(desk.plot == .rf && desk.radio.display == .zero && desk.current?.rf?.trend.power == trace.power)
        desk.plot = .iq
        desk.open(file("Baseband.sigmf-meta"))
        try await ready()
        precondition(desk.frame.values == iq && desk.centerHz == 1e6 && desk.frame.count == 40941)
    }

    static func pairedPlayback(_ url:URL) async throws {
        let desk=DeskModel()
        func complete() async throws {
            for _ in 0..<9000 {
                if !desk.busy {
                    if let message=desk.error { throw ScopeError(message) }
                    return
                }
                try await Task.sleep(nanoseconds:10_000_000)
            }
            throw ScopeError("SD200 playback timed out")
        }
        desk.openSD200(url)
        try await complete()
        precondition(!desk.sdPreviewPairs && desk.sdPage==11 && desk.channels==ScopeFrame.laneNames)
        precondition(desk.replayedSD200 != nil && !desk.canReadCache)
        let first=desk.frame
        guard let start=desk.replayNavigation else { throw ScopeError("Missing record navigation") }
        precondition(!start.pages && start.index==1 && start.count==2 && !start.allows(-1))
        desk.stepReplay(1)
        try await complete()
        precondition(desk.replayNavigation?.index==2)
        let id=desk.page.id
        desk.stepReplay(1)
        desk.stepReplay(-2)
        precondition(desk.page.id==id && !desk.busy)
        desk.stepReplay(-1)
        try await complete()
        precondition(desk.frame.values==first.values && desk.frame.metadata==first.metadata)
        desk.inspector=2
        desk.showDevices()
        precondition(desk.replayedSD200 == nil && desk.devices.displaying && !desk.canReadCache)
        desk.returnFromDevices()
        precondition(desk.replayedSD200 != nil && desk.inspector==2 && !desk.armed)
        desk.inspector=0
        let old=desk.frame
        precondition(!desk.sdEstimatedMV)
        let fixed=desk.sdRecording?.fixedLevels
        if let levels=fixed {
            desk.openSD200(page:desk.sdPage,estimateMV:true)
            try await complete()
            let mv=desk.frame
            precondition(desk.sdEstimatedMV && mv.unit=="mV-est" && mv.channels==old.channels)
            precondition(mv.metadata.details["tableSHA256"]==levels.tableSHA256)
            precondition(mv.metadata.details["voltageVerified"]=="false" && mv.intervalS==nil)
            for (i,name) in mv.channels.enumerated() {
                let scale=levels.scales[i/2]
                precondition(mv.values[name]![0]==old.values[name]![0]*scale.mvPerCode+scale.zeroMV)
            }
            let selected=try desk.selection.selected()
            precondition(selected.unit=="mV-est" && selected.metadata.details["calibrated"]=="false")
            let line=String(decoding:selected.csv().prefix(98),as:UTF8.self)
            precondition(line.hasPrefix("sample,L0_mV-est"))
            desk.openSD200(page:desk.sdPage,estimateMV:false)
            try await complete()
            precondition(!desk.sdEstimatedMV && desk.frame.values==old.values && desk.frame.metadata==old.metadata)
        }
        desk.openSD200(page:desk.sdPage,previewPairs:true)
        try await complete()
        precondition(desk.sdPreviewPairs && desk.sdPage==11 && desk.channels==["Pair01","Pair23"])
        precondition(desk.frame.metadata.details["referenceIndex"]=="160000")
        precondition(desk.frame.values["Pair01"]!.first==old.values["L0"]!.first)
        precondition(desk.frame.values["Pair23"]![1]==old.values["L3"]!.first)
        desk.openSD200(page:desk.sdPage,nominalClock:true,estimateMV:fixed != nil)
        try await complete()
        precondition(desk.sdNominalClock && desk.sdPreviewPairs && desk.frame.intervalS==4e-10)
        precondition(desk.frame.metadata.details["timebaseVerified"]=="false")
        let fine=desk.sdRecording?.supportsTDCOrigin==true
        if fine {
            let values=desk.frame.values
            desk.openSD200(page:desk.sdPage,tdcOrigin:true)
            try await complete()
            precondition(desk.sdTDCOrigin && desk.sdNominalClock && desk.frame.values==values)
        }
        desk.openSD200(page:22)
        try await complete()
        precondition(desk.sdTDCOrigin==fine)
        precondition(desk.sdPreviewPairs && desk.sdPage==22 && desk.frame.count==239872)
        precondition(desk.sdEstimatedMV==(fixed != nil))
        if fine {
            let expected=desk.sdRecording!.analogReading!.pairEstimate!
            desk.openSD200(focusEdge:true)
            try await complete()
            precondition(desk.sdPage==11 && desk.sdTDCOrigin && desk.sdPreviewPairs)
            precondition(desk.sdEstimatedMV==(fixed != nil) && desk.viewport.range.count==256)
            precondition(desk.a==160000+expected.withinGroup && desk.b==desk.a+1)
            guard let marker=desk.sdHardwareGuide else {throw SD200Recording.invalid}
            let before=desk.frame
            precondition(desk.sdShowHardwareTrigger && marker.fraction(in:desk.viewport.range) != nil)
            desk.sdShowHardwareTrigger=false
            precondition(desk.frame.values==before.values && desk.frame.metadata==before.metadata)
            desk.sdShowHardwareTrigger=true
            precondition(desk.sdHardwareGuide==marker)
            precondition(desk.viewport.range.contains(desk.a) && desk.viewport.range.contains(desk.b))
            precondition(abs((desk.frame.startS!+Double(desk.a)*desk.frame.intervalS!)*1e12 +
                             expected.nominalResidualPS)<1e-5)
            desk.openSD200(previewPairs:false,focusEdge:true)
            try await complete()
            precondition(desk.sdPage==11 && !desk.sdPreviewPairs && desk.sdTDCOrigin)
            precondition(desk.viewport.range.count==128 && desk.a==80000 && desk.b==80001)
            desk.openSD200(previewPairs:true,focusEdge:true)
            try await complete()
        }
        if let list=desk.sdRecording?.sections,list.count==2 {
            desk.openSD200(section:list[1])
            try await complete()
            precondition(desk.sdTDCOrigin==fine && desk.sdPreviewPairs && desk.sdPage==11 && desk.frame.metadata.record==2)
            if let levels=fixed {
                precondition(desk.sdEstimatedMV && desk.frame.metadata.details["sha256"]==levels.slots[1].dataSHA256)
            }
        }
        desk.openSD200(page:22,previewPairs:false)
        try await complete()
        precondition(!desk.sdPreviewPairs && desk.frame.count==119936 && desk.sdPage==22)
        precondition(desk.sdNominalClock && desk.frame.intervalS==8e-10)
        desk.openSD200(page:1,previewPairs:true)
        try await complete()
        precondition(desk.sdPreviewPairs && desk.frame.first==0)
        desk.openSD200(url)
        try await complete()
        precondition(!desk.sdPreviewPairs && !desk.sdNominalClock && !desk.sdTDCOrigin && !desk.sdEstimatedMV && desk.frame.channels==ScopeFrame.laneNames)
        precondition(desk.frame.values==old.values && desk.sdPage==11)
        print("SD200 device pane: raw, pair preview, paging, record selection and reopen passed")
    }


    // The file URL path used by the document viewer must never start a live run.
    static func openRecordings(_ files: [String]) async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let desk = DeskModel(sharedURL: scratch)
        // First open validates every saved byte, even when only one page will be displayed.
        func completed(_ phase: String, _ url: URL) async throws {
            let limit = ContinuousClock.now.advanced(by: .seconds(120))
            while desk.locked {
                if ContinuousClock.now >= limit {
                    throw ScopeError("Timed out during \(phase) for \(url.lastPathComponent)")
                }
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        for path in files {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            print("Open", url.lastPathComponent)
            desk.open(url)
            try await completed("open", url)
            guard desk.error == nil, let item = desk.sdRecording,
                  item.file.standardizedFileURL == url, !desk.armed, !desk.running,
                  desk.sdPage == item.focus, let last = item.sections.last,
                  desk.frame.count > 0, !desk.sdEstimatedMV else { throw SD200Recording.invalid }
            if case .edge(let file,_) = item, file.capture.table.valid(for:.live) {
                let table = file.capture.table
                guard let profile = TomicProfile(table,card:table.card,registryID:table.registryID)?
                    .qualified(file.capture.front.preset) else { throw SD200Recording.invalid }
                DeskDeviceTests.checkTriggerLevels(profile)
            }
            desk.openSD200(section: last, page: item.pages)
            try await completed("last page", url)
            guard desk.error == nil, !desk.armed, !desk.running,
                  desk.sdRecording?.section == last, desk.sdPage == item.pages,
                  desk.frame.count > 0 else { throw SD200Recording.invalid }
            if case .duo = item, item.pages > 1 {
                let n = desk.frame.count
                desk.viewport.set(first:n/4,count:max(1,n/2))
                desk.cursors = true
                desk.a = n/3
                desk.b = n/2
                let view = desk.viewport
                let boundary = desk.page.id
                desk.stepReplay(1)
                guard !desk.locked, desk.page.id == boundary else { throw SD200Recording.invalid }
                for side in ["A","B"] {
                    desk.openSD200(section:side)
                    try await completed("peer on same page",url)
                    guard desk.error == nil, desk.request.card == side, desk.sdRecording?.section == side,
                          desk.sdPage == item.pages, desk.replayNavigation?.pages == true,
                          desk.replayNavigation?.index == item.pages, desk.viewport == view,
                          desk.cursors, desk.a == n/3, desk.b == n/2, !desk.armed, !desk.running
                    else { throw SD200Recording.invalid }
                }
                for step in [-1,1] {
                    desk.stepReplay(step)
                    try await completed("stream page",url)
                    guard desk.error == nil, desk.sdRecording?.section == last,
                          desk.sdPage == (step < 0 ? item.pages-1:item.pages)
                    else { throw SD200Recording.invalid }
                }
            }
            let prior = desk.page.id
            desk.open(scratch.appendingPathExtension(url.pathExtension.uppercased()))
            try await completed("rejection", url)
            guard desk.error != nil, !desk.armed, !desk.running, desk.page.id == prior,
                  desk.sdRecording?.file.standardizedFileURL == url,
                  desk.sdPage == item.pages else { throw SD200Recording.invalid }
            desk.error = nil
        }
        precondition(!FileManager.default.fileExists(atPath: scratch.path))
        print("Recording viewer: \(files.count) files, last pages and rejected opens passed")
    }

    static func main() async throws {
        if CommandLine.arguments.count > 2, CommandLine.arguments[1] == "--check-open" {
            try await openRecordings(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        if CommandLine.arguments.count==3, CommandLine.arguments[1]=="--check-pairs" {
            try await pairedPlayback(URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--export-rf" {
            try await exportRFExamples(URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            return
        }
        if [3, 4].contains(CommandLine.arguments.count), CommandLine.arguments[1] == "--export-session" {
            if CommandLine.arguments.count == 4 {
                guard let language = ScopeLanguage(rawValue: CommandLine.arguments[3]) else {
                    throw ScopeError("Expected system, en or zh-Hans for the session export")
                }
                ScopeStrings.shared.language = language
            }
            try await exportSession(URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            return
        }
        if [3, 4].contains(CommandLine.arguments.count), CommandLine.arguments[1] == "--codex-config" {
            let language = CommandLine.arguments.count == 3 ? ScopeLanguage.system : ScopeLanguage(rawValue: CommandLine.arguments[3])!
            let server = URL(fileURLWithPath: CommandLine.arguments[2])
            print(try DeskLaunchConfig.codex.text(server: server, language: language), terminator: "")
            return
        }
        languagePreferences()
        try await checkSignalPaths()
        try await checkHeldPlan()
        try await checkTriggerJack()
        try await checkRangeGuide()
        try await checkBusMap()
        try await DeskDeviceTests.run()
        let server = URL(fileURLWithPath: "/tmp/Scope Ω 1/\"test\"\\app/scopedesk-mcp")
        let config = try DeskLaunchConfig.json.text(server: server)
        let decoded = try JSONSerialization.jsonObject(with: Data(config.utf8)) as! [String: [String: [String: Any]]]
        let entry = decoded["mcpServers"]!["scopedesk"]!
        precondition(entry["command"] as? String == server.path && entry["args"] as? [String] == ["--shared"])
        let toml = try DeskLaunchConfig.codex.text(server: server)
        precondition(toml == "[mcp_servers.scopedesk]\ncommand = \"/tmp/Scope Ω 1/\\\"test\\\"\\\\app/scopedesk-mcp\"\nargs = [\"--shared\"]\n")
        for language in [ScopeLanguage.english, .simplifiedChinese] {
            let localized = try DeskLaunchConfig.json.text(server: server, language: language)
            let entries = try JSONSerialization.jsonObject(with: Data(localized.utf8)) as! [String: [String: [String: Any]]]
            let args = entries["mcpServers"]!["scopedesk"]!["args"] as! [String]
            precondition(args == ["--shared", "--language", language.rawValue])
            let localizedTOML = try DeskLaunchConfig.codex.text(server: server, language: language)
            precondition(localizedTOML.hasSuffix("args = [\"--shared\", \"--language\", \"\(language.rawValue)\"]\n"))
        }
        for format in DeskLaunchConfig.allCases {
            do { _ = try format.text(server: URL(fileURLWithPath: "/tmp/\n")); fatalError() } catch is ScopeError {}
        }
        let model = DeskModel()
        precondition(model.frame.channels == ScopeSettings.names && model.frame.first == 0)
        model.toggle("A0")
        precondition(model.primary == "A1" && model.visible.count == 3)
        model.select("A0")
        model.request.simulation.samples = 4096
        model.acquire()
        try await wait { !model.locked }
        precondition(model.frame.count == 4096 && model.frame.first == 0)
        let original = model.history[0]
        model.acquire()
        try await wait { !model.locked }
        precondition(model.frame.first == 4096)
        model.restore(original)
        try await wait { !model.locked }
        precondition(model.frame.first == 0 && model.frame.values == original.frame.values)

        model.trigger = TriggerSearch(hysteresis: 0.01, pretrigger: 20, length: 400)
        model.search()
        try await wait { !model.locked }
        precondition(model.matches.count == 3 && model.viewport.range == 980..<1380)
        model.show(1)
        precondition(model.viewport.range == 1980..<2380)
        model.setGate(.cursors)
        model.a = 2000
        model.b = 2020
        await model.refreshAnalysis()
        precondition(model.stats["A0"]?.count == 21)
        let triggerPage = model.selection
        let annotated = try triggerPage.selected()
        precondition(annotated.metadata.details["triggerSample"] == "2000" && annotated.first == 2000)
        precondition(annotated.metadata.details["cursorBSample"] == "2020" && annotated.count == 21)
        let relative = try triggerPage.selected(relative: true)
        precondition(relative.startS == 0 && relative.intervalS == model.frame.intervalS)
        let summary = try JSONSerialization.jsonObject(with: triggerPage.report(model.current!)) as! [String: Any]
        precondition(summary["count"] as? Int == 21 && summary["trigger"] != nil && summary["cursors"] != nil)
        model.zoomCursors()
        model.setGate(.visible)
        await model.refreshAnalysis()
        precondition(model.stats["A1"]?.count == 21)
        model.toggleCursor()
        model.clearTrigger()
        precondition(model.viewport.range == 0..<4096)

        model.plot = .spectrum
        await model.refreshAnalysis()
        precondition(model.current?.spectrum?.fftSize == 4096)
        model.frequencyRange = 480...1500
        await model.refreshAnalysis()
        let band = model.current!.band!
        precondition(band.firstBin == 2 && band.lastBin == 6 && band.peak!.bin == 4)
        let measured = try JSONSerialization.jsonObject(with: model.selection.report(model.current!)) as! [String: Any]
        let transform = measured["spectrum"] as! [String: Any]
        precondition((transform["band"] as! [String: Any])["rms"] as? Double == band.rms)
        model.frequencyRange = nil
        await model.refreshAnalysis()
        precondition(model.current?.band == nil)
        let spectrum = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: spectrum) }
        try model.selection.write(.spectrum, to: spectrum, analysis: model.current)
        let rows = try String(contentsOf: spectrum, encoding: .utf8).split(separator: "\n")
        precondition(rows.count == 2050 && rows[0] == "frequency_Hz,A0_peak_V")
        model.plot = .histogram
        await model.refreshAnalysis()
        precondition(model.current?.histogram?.counts.reduce(0, +) == 4096)
        model.compare = true
        model.maxLag = 250
        model.plot = .xy
        await model.refreshAnalysis()
        precondition(model.current?.comparison?.lagSamples == -167)
        precondition(abs((model.current?.phase?.phaseDegrees ?? 0) - 60) < 0.01)
        precondition(model.current?.phaseImage?.width == 384)
        model.apply(.init(operation: .subtract))
        try await wait { !model.locked }
        precondition(model.channels.last == "M" && model.primary == "M")
        model.apply(nil)
        try await wait { !model.locked }
        precondition(model.channels == model.frame.channels && model.visible.contains(model.primary))

        model.fps = 20
        model.acquire(loop: true)
        try await wait { model.running && model.frame.first >= 8192 }
        model.stop()
        try await wait { !model.locked }
        let saved = model.frame
        precondition(model.error == nil && model.status == L("Stopped"))
        model.request.simulation.rateHz = 10
        model.acquire()
        try await wait { !model.locked }
        precondition(model.error != nil && model.frame.values == saved.values)
        model.error = nil

        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("trace.scope")
        try ScopeSnapshot.write(saved, to: file)
        var playback = DeskRequest()
        playback.source = .file
        playback.file = file
        playback.limit = 1024
        let reader = DeskReplay(playback)!
        let first = try await reader.page(record: 1, offset: 100)
        try ScopeSnapshot.write(original.frame, to: file)
        let second = try await reader.page(record: 1, offset: 1124)
        let expected = try saved.slice(1124..<2148)
        precondition(first.first == saved.first + 100 && second.first == expected.first && second.values == expected.values)
        do { _ = try await reader.page(record: 1, offset: 0); fatalError("mixed versions") } catch is ScopeError {}
        playback.limit = 0
        do { _ = try await DeskReplay(playback)!.page(record: 1, offset: 0); fatalError("zero limit") } catch is ScopeError {}
        playback.followLatest = true
        precondition(DeskReplay(playback) == nil)
        try ScopeSnapshot.write(saved, to: file)
        model.request.limit = 1500
        model.open(file)
        try await wait { !model.locked }
        precondition(model.frame.first == saved.first && model.frame.count == 1500)
        model.acquire(loop: true)
        try await wait { !model.locked }
        precondition(model.frame.first == saved.first + 3000 && model.frame.count == 1096)
        precondition(model.error == nil && model.status == L("Playback ended · {0} frames", 3))
        let raw = root.appendingPathComponent("sample.csv")
        try Data("sample,A0_code\n310,88\n311,77\n312,33\n".utf8).write(to: raw)
        model.request.limit = 2
        model.open(raw)
        try await wait { !model.locked }
        model.acquire(loop: true)
        try await wait { !model.locked }
        precondition(model.frame.first == 312 && model.frame.count == 1 && model.plot == .time)
        precondition(model.gateRange == 0..<1 && model.frame.intervalS == nil)
        await model.refreshAnalysis()
        let rawReport = try String(decoding: model.selection.report(model.current!), as: UTF8.self)
        precondition(!rawReport.contains("frequencyHz") && !rawReport.contains("intervalS"))
        if model.current?.comparison != nil || rawReport.contains("\"comparison\"") {
            print("Unexpected self-comparison after switching from a channel pair to one raw trace")
            exit(1)
        }

        let dma = root.appendingPathComponent("dma.raw")
        try (0..<512).map { UInt16($0).littleEndian }.withUnsafeBytes { Data($0) }.write(to: dma)
        let snap = root.appendingPathComponent("dma.scope")
        try ScopeSnapshot.write(ScopeFrame.load(dma), to: snap)
        for source in [dma, snap] {
            model.request.limit = 192
            model.open(source)
            try await wait { !model.locked }
            precondition(model.frame.canSplitLanes && !model.request.splitLanes)
            model.request.splitLanes = true
            model.acquire(loop: true)
            try await wait { !model.locked }
            precondition(model.frame.first == 96 && model.frame.count == 32 && model.request.offset == 384)
            precondition(model.frame.values["L3"]?.last == 511 && model.frame.intervalS == nil && model.error == nil)
        }
        model.request.splitLanes = false

        model.request.source = .simulation
        model.request.simulation = ScopeSimulation()
        model.request.simulation.samples = 512
        let run = try DeskRecording(parent: root, limit: 3)
        model.acquire(loop: true, recording: run)
        try await wait { !model.locked }
        precondition(model.error == nil && model.recorded == 3)
        let files = try FileManager.default.contentsOfDirectory(atPath: run.folder.path).sorted()
        precondition(files == ["000001.scope", "000002.scope", "000003.scope"])
        for (i, file) in files.enumerated() {
            let copy = try ScopeSnapshot.read(run.folder.appendingPathComponent(file))
            let expected = try ScopeFrame.simulate(model.request.simulation, first: i * 512)
            precondition(copy.first == i * 512 && copy.values == expected.values)
        }
        do { try run.append(saved, ordinal: 1); fatalError("overwritten") } catch is ScopeError {}
        do { try run.append(saved, ordinal: 4); fatalError("frame limit") } catch is ScopeError {}
        model.request.limit = 512
        model.open(file)
        try await wait { !model.locked }
        model.request.followLatest = true
        let previous = model.serial
        model.acquire(loop: true)
        try await wait { model.serial > previous }
        try await Task.sleep(nanoseconds: 160_000_000)
        precondition(model.serial == previous + 1)
        model.plot = .histogram
        await model.refreshForView()
        precondition(model.current?.histogram?.counts.reduce(0, +) == 512 && model.serial == previous + 1)
        model.plot = .spectrum
        await model.refreshForView()
        precondition(model.current?.spectrum?.fftSize == 512 && model.serial == previous + 1)
        try ScopeSnapshot.write(original.frame, to: file)
        try await wait { model.serial == previous + 2 }
        model.stop()
        try await wait { !model.locked }
        precondition(model.error == nil && model.frame.first == 0)
        model.request.source = .device
        model.acquire(loop: true)
        precondition(!model.running && !model.busy)
        try await reference()
        try await captureModes(root)
        try await sharedStream(root)
        try await logicWorkspace()
        try await signalWorkspace(root)
        try await instruments(root)
        try await audioWorkspace(root)
        try await radioWorkspace(root)
        try await radioSnapshots(root)
        try await radioRun(root)
        print("Desk model: acquisitions, replay, trigger gates, math, reference, history, error recovery and stop passed")
    }
}
