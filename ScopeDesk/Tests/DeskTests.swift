import Foundation

@main @MainActor
struct DeskTests {
    static func wait(_ condition: () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        throw ScopeError("ScopeDesk operation timed out")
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
    }

    static func main() async throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--export-session" {
            try await exportSession(URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--codex-config" {
            print(try DeskLaunchConfig.codex.text(server: URL(fileURLWithPath: CommandLine.arguments[2])), terminator: "")
            return
        }
        let server = URL(fileURLWithPath: "/tmp/示波器 1/\"test\"\\app/scopedesk-mcp")
        let config = try DeskLaunchConfig.json.text(server: server)
        let decoded = try JSONSerialization.jsonObject(with: Data(config.utf8)) as! [String: [String: [String: Any]]]
        let entry = decoded["mcpServers"]!["scopedesk"]!
        precondition(entry["command"] as? String == server.path && entry["args"] as? [String] == ["--shared"])
        let toml = try DeskLaunchConfig.codex.text(server: server)
        precondition(toml == "[mcp_servers.scopedesk]\ncommand = \"/tmp/示波器 1/\\\"test\\\"\\\\app/scopedesk-mcp\"\nargs = [\"--shared\"]\n")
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
        precondition(model.error == nil && model.status == "已停止")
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
        precondition(model.error == nil && model.status.contains("回放结束"))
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
        print("Desk model: acquisitions, replay, trigger gates, math, reference, history, error recovery and stop passed")
    }
}
