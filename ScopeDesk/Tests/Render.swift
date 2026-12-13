import AppKit
import SwiftUI

/// Render only our own off-screen window, never the desktop or other apps.
@main @MainActor
enum Render {
    static func main() throws {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        app.finishLaunching()
        let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let suite = "ScopeDesk.Render." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let language = DeskLanguage(defaults: defaults)
        if let i = CommandLine.arguments.firstIndex(of: "--language") {
            guard i + 1 < CommandLine.arguments.count,
                  let option = ScopeLanguage(rawValue: CommandLine.arguments[i + 1]) else {
                throw ScopeError("Use --language en, zh-Hans or system")
            }
            language.choose(option)
        }
        let library: GuideLibrary
        if let i = CommandLine.arguments.firstIndex(of: "--bundle") {
            guard i + 1 < CommandLine.arguments.count,
                  let bundle = Bundle(url: URL(fileURLWithPath: CommandLine.arguments[i + 1])) else {
                throw ScopeError("Use --bundle with a built ScopeDesk.app")
            }
            precondition(Set(bundle.localizations).isSuperset(of: ["en", "zh-Hans"]))
            library = GuideLibrary(language: language, bundle: bundle)
        } else {
            library = GuideLibrary(language: language, sourceRoot: URL(fileURLWithPath: "ScopeDesk"))
        }
        func verifyGuide() {
            precondition(library.articles.count == GuideTopic.allCases.count)
            for article in library.articles {
                precondition(!article.blocks.isEmpty && article.text.hasPrefix("# "), article.topic.filename)
                for block in article.blocks {
                    switch block {
                    case .table(let rows):
                        precondition(rows.count > 1 && rows.allSatisfy { $0.count == rows[0].count }, article.topic.filename)
                    case .code(let source): precondition(!source.isEmpty, article.topic.filename)
                    default: break
                    }
                }
            }
        }
        let model = DeskModel()
        precondition(compact(0.3, "V²") == "0.3 V²")
        precondition(compact(65535, "word") == "65535 word")
        let host = NSHostingView(rootView: AnyView(DeskWorkspace(desk: model, language: language)))
        let window = NSWindow(contentRect: NSRect(x: -7000, y: -7000, width: 1350, height: 842),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderFrontRegardless()
        func pump(_ seconds: TimeInterval) {
            RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        }
        func render(_ name: String, _ w: Int = 1350, _ h: Int = 842) throws {
            window.setContentSize(NSSize(width: w, height: h))
            pump(0.4)
            // Queued redraws and capture can race a fixed delay, especially
            // in an unoptimized test build. Roll is intentionally live.
            if name != "roll" {
                for _ in 0..<200 {
                    if !model.locked, model.current != nil || model.analysisError != nil || model.error != nil { break }
                    pump(0.05)
                }
                guard !model.locked else { throw ScopeError("Render timed out for \(name), \(model.status)") }
            }
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else {
                throw ScopeError("Cannot create bitmap")
            }
            host.cacheDisplay(in: host.bounds, to: rep)
            guard let data = rep.representation(using: .png, properties: [:]) else { throw ScopeError("Cannot encode PNG") }
            try data.write(to: directory.appendingPathComponent(name + ".png"))
            print(name, rep.pixelsWide, rep.pixelsHigh)
        }
        func radio() throws {
            func settled() throws {
                for _ in 0..<200 {
                    if !model.locked, model.current != nil || model.analysisError != nil { break }
                    pump(0.05)
                }
                if let error = model.error ?? model.analysisError { throw ScopeError(error) }
                guard !model.locked, model.current != nil else { throw ScopeError("RF view timed out") }
            }
            model.showRadioDemo(.multitone)
            try settled()
            try render("rf")
            precondition(GuideTopic.current(model) == .rf && model.current?.rf?.segmentCount == 79)
            model.radio.zoom = 780_000...1_220_000
            model.radio.display = .trace
            model.radio.showMin = true
            model.radio.markerB = 1_125_000
            model.radio.editAxis = true
            try render("rf-zoom", 1130, 735)
            model.radio.editAxis = false
            model.radio.display = .waterfall
            model.radio.zoom = nil
            model.radio.waterfallRow = 37
            try render("rf-waterfall", 1130, 735)
            model.locateWaterfall()
            precondition(model.plot == .time && model.a == 37 * 2048 && model.b == model.a + 4095)
            model.restoreSignalView()
            model.radio.display = .zero
            model.radio.rf.lowHz = 350_000
            model.radio.rf.highHz = 410_000
            try settled()
            precondition(model.current?.rf?.trend.count == 79)
            try render("rf-zero", 1130, 735)
            model.radio.trendLinear = true
            model.radio.trendZoom = 0..<36
            model.radio.trendIndex = 12
            try render("rf-zero-rms")
            model.locateSegment()
            precondition(model.a == 12 * 2048 && model.b == model.a + 4095)
            model.restoreSignalView()
            model.radio.display = .both
            model.radio.setHold(true)
            model.radio.showHeldMean = true
            try settled()
            model.acquire()
            try settled()
            precondition(model.current?.rfPreview?.hold?.traces.frames == 2)
            try render("rf-hold", 1130, 735)
            model.showRadioDemo(.iq)
            try settled()
            try render("iq", 1130, 735)
            precondition(GuideTopic.current(model) == .iq && model.current?.iq?.envelopePeak != nil)
            model.radio.showTrajectory = true
            model.radio.showCCDF = true
            model.radio.iqTrace = .frequency
            model.selectVector(3917)
            try render("iq-frequency")
            model.inspector = 0
            try render("rf-source", 1130, 735)
            model.showRadioDemo(.qamIF)
            try settled()
            try render("rf-if", 1130, 735)
            model.downconvert(to: .vsa)
            try settled()
            precondition(model.hasDDC && model.current?.vsa?.reliable == true)
            precondition(GuideTopic.current(model) == .vsa && model.current!.vsa!.evmRMSPercent! < 0.5)
            try render("vsa")
            model.radio.errorPlane = true
            model.radio.vsaTrace = .phase
            try render("vsa-errors", 1130, 735)
            model.plot = .rf
            try settled()
            try render("rf-baseband", 1130, 735)
            precondition(model.current?.rf?.isComplex == true && model.radioCenter == 1e6)
            model.plot = .vsa
            try settled()
            model.returnToInput(at: model.selectedVectorSample)
            precondition(model.plot == .time && model.cursors && !model.hasDDC)
            try render("vsa-input", 1130, 735)
            model.restoreSignalView()
            model.showRadioDemo(.qam256)
            try settled()
            try render("vsa-256", 1130, 735)
            precondition(model.current?.vsa?.uniqueDecisions == 256)
            model.setGate(.cursors)
            model.a = 100; model.b = 150
            try settled()
            try render("vsa-short", 1130, 735)
            precondition(model.current?.vsa?.reliable == false && model.current?.vsa?.symbolCount == 0)
            model.setGate(.record)
        }
        if CommandLine.arguments.contains("--radio") { try radio(); return }
        if CommandLine.arguments.contains("--language-check") {
            language.choose(.english)
            verifyGuide()
            library.open(.mcp)
            library.query = "scope_samples"
            let english = library.articles.map(\.text)
            try render("desktop-en")
            let frame = model.page.id
            let samples = model.frame.values
            model.toggleCursor()
            model.a = 300
            model.b = 1500
            model.setGate(.cursors)
            let selection = model.gateRange
            let name = model.frame.displaySource
            language.choose(.simplifiedChinese)
            verifyGuide()
            precondition(library.selection == .mcp && library.query.isEmpty)
            precondition(zip(english, library.articles).allSatisfy { $0 != $1.text })
            try render("desktop-zh", 1130, 735)
            precondition(model.frame.displaySource != name && model.frame.values == samples)
            precondition(model.page.id == frame && model.gateRange == selection && model.current != nil)
            model.acquire(loop: true)
            // Starting Run installs a new page and resets the viewport. Set a
            // non-default gate on the live stream before switching languages.
            for _ in 0..<100 where model.serial == 1 { pump(0.03) }
            precondition(model.running && model.serial > 1)
            model.a = selection.lowerBound
            model.b = selection.upperBound - 1
            precondition(model.gateRange == selection)
            let before = model.serial
            language.choose(.english)
            precondition(library.selection == .mcp && library.articles.map(\.text) == english)
            for _ in 0..<100 where model.serial < before + 3 { pump(0.03) }
            precondition(model.running && model.serial >= before + 3)
            precondition(model.gateRange == selection)
            model.stop()
            pump(0.3)
            precondition(!model.running && model.error == nil)
            host.rootView = AnyView(DeskSettings(language: language)
                .background(Color(nsColor: .windowBackgroundColor)).preferredColorScheme(.dark))
            try render("settings-en", 400, 230)
            language.choose(.simplifiedChinese)
            try render("settings-zh", 400, 230)
            window.orderOut(nil)
            print("English and Chinese switched with the same page, cursor gate, live stream and guide topic (\(english.count) articles)")
            return
        }
        try render("time")
        model.inspector = 1
        model.search()
        pump(0.2)
        model.toggleCursor()
        try render("trigger", 1130, 735)
        model.clearTrigger()
        model.inspector = 2
        model.plot = .spectrum
        model.logarithmic = true
        try render("spectrum")
        model.frequencyRange = 450...1600
        try render("band", 1130, 735)
        precondition(model.current?.band?.peak?.bin == 8)
        model.frequencyRange = nil
        model.plot = .histogram
        model.compare = true
        try render("histogram", 1130, 735)
        model.plot = .xy
        try render("xy")
        precondition(abs((model.current?.phase?.phaseDegrees ?? 0) - 60) < 0.01)
        model.xyDensity = true
        try render("density", 1130, 735)
        model.xyDensity = false
        model.plot = .time
        model.stacked = false
        model.cursors = false
        model.apply(.init(operation: .multiply))
        pump(0.2)
        model.inspector = 3
        try render("mcp", 1130, 735)
        model.inspector = 0
        model.request.source = .device
        try render("device")
        model.request.source = .file
        let file = directory.appendingPathComponent("raw.csv")
        try Data("sample,FIFO_code\n91,420\n92,515\n93,512\n94,490\n95,475\n".utf8).write(to: file)
        model.open(file)
        try render("raw", 1130, 735)
        let single = directory.appendingPathComponent("point.scope")
        try ScopeSnapshot.write(model.frame.slice(3..<4), to: single)
        model.open(single)
        model.inspector = 1
        model.stacked = true
        try render("single", 1130, 735)
        precondition(model.frame.count == 1 && model.error == nil)
        precondition(model.viewport.range == 0..<1 && model.frame.first == 94)
        let history = URL(fileURLWithPath: "docs/v31-A-wave.raw")
        let example = directory.appendingPathComponent("example.raw")
        let words: [UInt16] = (0..<2048).map { $0 / 4 % 11 == $0 % 4 ? 54592 : 32704 }
        try words.map(\.littleEndian).withUnsafeBytes { Data($0) }.write(to: example)
        model.open(FileManager.default.fileExists(atPath: history.path) ? history : example)
        pump(0.3)
        model.inspector = 0
        model.request.splitLanes = true
        model.acquire()
        pump(0.3)
        precondition(model.frame.channels == ScopeFrame.laneNames && model.frame.count == 512 && model.error == nil)
        model.viewport.set(first: 0, count: 88)
        try render("lanes")
        let normal = URL(fileURLWithPath: "build/v37-A-wave.json")
        if FileManager.default.fileExists(atPath: normal.path) {
            model.open(normal)
            pump(0.3)
            model.request.splitLanes = true
            model.acquire()
            pump(0.3)
            precondition(model.frame.channels == ScopeFrame.laneNames && model.frame.count == 512 && model.error == nil)
            precondition(model.frame.unit == "code" && model.frame.metadata.details["encoding"] == "signed10")
            try render("recorded-adc")
        }
        for (version, start) in [(44, "262144"), (45, "264064")] {
            let dmaWindow = URL(fileURLWithPath: "build/v\(version)-A-wave2.json")
            guard FileManager.default.fileExists(atPath: dmaWindow.path) else { continue }
            model.open(dmaWindow)
            pump(0.3)
            model.request.splitLanes = true
            model.acquire()
            pump(0.3)
            precondition(model.frame.channels == ScopeFrame.laneNames && model.frame.count == 2080 && model.error == nil)
            precondition(model.frame.unit == "word" && model.frame.metadata.details["windowStartBytes"] == start)
            model.viewport.set(first: 1984, count: 96)
            if version == 44 { try render("recorded-window") }
            else { try render("recorded-offset", 1130, 735) }
        }
        model.request = DeskRequest()
        model.inspector = 2
        model.compare = false
        model.acquire()
        pump(0.3)
        model.pinReference()
        pump(0.3)
        model.select("A1")
        model.toggle("A0")
        model.toggle("B0")
        model.toggle("B1")
        model.viewport.set(first: 0, count: 3000)
        model.setGate(.visible)
        model.referenceLag = 250
        try render("reference")
        precondition(model.current?.referenceComparison?.lagSamples == 167)
        model.clearReference()
        model.setGate(.record)
        model.hidden = []
        model.select("A0")
        model.inspector = 0
        model.request.simulation.channels["A0"]?.noiseV = 0.22
        model.capture = ScopeCaptureSettings(mode: .peak, peakWidth: 64)
        model.acquire()
        pump(0.3)
        model.autoScale()
        try render("peak", 1130, 735)
        precondition(model.frame.peakWidth == 64 && model.error == nil)
        model.capture.mode = .average
        model.acquire()
        try render("average")
        guard model.frame.metadata.details["averages"] == "8", model.error == nil else {
            throw ScopeError("Averaging test did not finish, \(model.error ?? model.status)")
        }
        model.capture = ScopeCaptureSettings(mode: .roll, rollDepth: 4096)
        model.fps = 20
        model.acquire(loop: true)
        pump(0.8)
        try render("roll")
        model.stop()
        pump(0.25)
        precondition(model.frame.count == 4096 && model.error == nil && !model.running)
        model.showAudioDemo()
        pump(0.5)
        try render("audio", 1130, 735)
        precondition(GuideTopic.current(model) == .audio && abs(model.current!.audio!.thdPercent! - 1.118) < 0.003)
        model.audioLogarithmic = false
        model.audio.fundamentalHz = 1_000
        model.audioZoom = 1775...3225
        model.audioHarmonic = 2
        try render("audio-zoom")
        model.audioZoom = nil
        model.audioLogarithmic = true
        for bus in LogicBus.allCases {
            model.showLogicDemo(bus)
            pump(0.4)
            if bus == .usbpd || bus == .usbfs || bus == .i2c { model.focusLogicEvent(2) }
            if [.swd, .smbus].contains(bus) { model.focusLogicEvent(3) }
            if [.swo, .jtag, .i2creg].contains(bus) { model.focusLogicEvent(1) }
            if [.spiflash, .pmbus].contains(bus) { model.focusLogicEvent(2) }
            if [.arinc429, .mil1553, .flexray].contains(bus) { model.focusLogicEvent(0) }
            if bus.audio {
                pump(0.5)
                model.focusLogicEvent(9)
            }
            if bus == .dmx512 { model.turnLogicPage(480) }
            if bus == .uart || bus == .spi {
                model.identifyBus()
                pump(0.5)
                precondition(model.recentDetection?.identified?.options.bus == bus)
            }
            try render(bus.rawValue, bus == .spi || bus == .canfd ? 1130 : 1350, bus == .spi || bus == .canfd ? 735 : 842)
            precondition(model.logicReport?.total ?? 0 > 0 && model.error == nil && model.analysisError == nil)
            if bus == .tdm {
                let view = model.busView
                model.extractPCM(slotIndices: [3, 2, 0])
                pump(0.9)
                try render("tdm-pcm", 1130, 735)
                precondition(model.pcmBus == .tdm && model.plot == .audio && model.primary == "PCM3")
                precondition(abs(model.current!.audio!.fundamentalHz! - 3_000) < 0.01)
                model.returnToLogic()
                pump(0.5)
                precondition(model.plot == .logic && model.selectedLogicIndex == 9 && model.busView == view)
                model.extractPCM(slotIndices: [3, 0])
                pump(0.9)
                model.plot = .time
                model.toggleCursor()
                model.a = 743
                model.b = 791
                model.viewport.set(first: 696, count: 144)
                try render("tdm-samples", 1130, 735)
                model.revealPCMWord(at: model.a)
                pump(0.5)
                try render("tdm-word", 1130, 735)
                precondition(model.selectedLogicEvent?.fields["frame"] == "743")
                precondition(model.selectedLogicEvent?.fields["slot"] == "3")
                model.identifyBus()
                for _ in 0..<240 where model.detecting { pump(0.05) }
                try render("tdm-detect", 1130, 735)
                precondition(model.recentDetection?.identified?.options.bus == .tdm && model.logic.slots == 4)
            }
        }
        let wav = directory.appendingPathComponent("eight.wav")
        let names = (0..<8).map { "PCM\($0)" }
        var pcm = [String: [Double]]()
        for (i, name) in names.enumerated() {
            let step = Double(5 + i) * Double.pi / 512
            pcm[name] = (0..<1024).map { sin(Double($0) * step) * 0.9 }
        }
        let wave = try ScopeFrame(channels: names, values: pcm, unit: "FS", startS: 0, intervalS: 1/48000,
                                  source: "audio", metadata: .init(format: "wav", origin: "file", totalSamples: 1024))
        try WaveAudio.write(wave, to: wav)
        model.plot = .time
        model.inspector = 0
        model.stacked = true
        model.open(wav)
        pump(0.45)
        model.select("PCM7")
        try render("wav", 1130, 735)
        precondition(model.frame.channels == names && model.primary == "PCM7")
        try model.selection.write(.wav, to: wav, analysis: model.current)
        let restored = try WaveAudio.read(wav)
        precondition(restored.values == wave.values)
        model.plot = .audio
        model.inspector = 2
        try render("wav-audio", 1130, 735)
        precondition(abs(model.current!.audio!.fundamentalHz! - 562.5) < 0.01)
        model.setGate(.cursors)
        model.a = 10
        model.b = 40
        try render("audio-short", 1130, 735)
        precondition(model.current?.audio?.fundamentalHz == nil && model.current?.audio?.warnings.isEmpty == false)
        model.setGate(.record)
        try radio()
        model.showMeterDemo(.dmm)
        pump(0.45)
        try render("dmm")
        precondition(model.current?.dmm?.series.plan.total == 120)
        model.zeroMeter()
        pump(0.25)
        model.holdReading()
        try render("dmm-hold", 1130, 735)
        precondition(model.heldMeter?.analysis.dmm?.series.latest?.value == 0)
        model.holdReading()
        model.setDMMMode(.currentDC)
        model.dmm.shuntOhms = 100
        try render("dmm-shunt", 1130, 735)
        model.showMeterDemo(.counter)
        pump(0.45)
        try render("counter", 1130, 735)
        precondition(model.current?.counter?.series.plan.total == 100)
        model.turnSignalPage(96)
        pump(0.25)
        guard let reading = model.current?.counter?.series.readings.first, reading.index == 96 else {
            throw ScopeError("Counter readings missing")
        }
        model.showSignalInTime(reading.first, reading.count)
        try render("counter-time", 1130, 735)
        precondition(model.a == 96000 && model.b == 97000)
        model.restoreSignalView()
        model.setCounterMode(.ratio)
        try render("counter-ratio")
        precondition(model.current?.counter?.series.latest?.ratio != nil)
        model.showSignalDemo(.pwm)
        pump(0.45)
        model.pwm.minDutyPercent = 25
        model.pwm.maxDutyPercent = 75
        try render("pwm")
        precondition(model.current?.pwm?.total == 80 && (model.current?.pwm?.issueCount ?? 0) > 0)
        model.pwm.issuesOnly = true
        try render("pwm-issues", 1130, 735)
        guard let cycle = model.current?.pwm?.cycles.first else { throw ScopeError("PWM results missing") }
        model.showCycleInTime(cycle)
        precondition(model.b - model.a == 100)
        try render("pwm-time", 1130, 735)
        model.restoreSignalView()
        model.showSignalDemo(.integrity)
        pump(0.45)
        try render("integrity")
        precondition(model.current?.integrity?.eye?.maskHits == 0)
        model.integrityView = .edges
        try render("edges", 1130, 735)
        model.integrityView = .timing
        try render("tie", 1130, 735)
        guard let peak = model.current?.integrity?.timing?.worst else { throw ScopeError("TIE results missing") }
        model.showTimingInTime(peak)
        precondition(model.b - model.a == 1)
        try render("tie-time", 1130, 735)
        model.restoreSignalView()
        model.integrityView = .eye
        model.integrity.maskWidthUI = 0.96
        model.integrity.maskHeight = 0.9
        model.showMaskEvents = true
        try render("mask", 1130, 735)
        precondition((model.current?.integrity?.eye?.maskEvents ?? 0) > 0)
        model.showAnalogDemo()
        pump(0.4)
        model.plot = .integrity
        model.inspector = 2
        try render("integrity-no-clock", 1130, 735)
        precondition(model.current?.integrity?.eye == nil && model.analysisError == nil)
        verifyGuide()
        precondition(GuideTopic.current(model) == .signal)
        for bus in LogicBus.allCases {
            precondition(library.articles.contains { $0.topic == GuideTopic(bus) })
        }
        host.rootView = AnyView(GuideView(library: library).environment(\.locale, language.locale))
        library.open(.start)
        try render("guide", 1080, 760)
        library.open(.mcp)
        library.query = "scope_integrity"
        precondition(library.articles.first { $0.topic == .mcp }!.matches(library.query))
        try render("guide-mcp", 910, 580)
        library.open(.canfd)
        try render("guide-protocol", 1080, 760)
        library.open(.signal)
        try render("guide-signal", 910, 580)
        window.orderOut(nil)
    }
}
