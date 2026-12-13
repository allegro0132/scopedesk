import Foundation

@main
struct SnapshotTests {
    static func hostDiscovery() throws {
        var commands = [[String]]()
        func host(_ args: [String]) throws -> Data {
            commands.append(args)
            if args == ["status"] {
                let p = ["WaveReady": 1, "WaveRestored": 1, "WaveFailure": 0, "WaveBytes": 4096,
                         "PreviewReady": 1, "PreviewRestored": 1, "PreviewFailure": 0, "PreviewCount": 96,
                         "PreviewSequence": 4, "ProbeVersion": 31]
                let card: JSONObject = ["registryID": 10, "port": 2, "bdf": "7:0:0", "probe": p]
                return try JSONSerialization.data(withJSONObject: ["cards": [card], "errors": ["missing card B"],
                    "probeOK": false, "capabilitiesOK": false, "adcAlignmentOK": false])
            }
            precondition(args == ["fifo", "A", "normal"])
            return try JSONSerialization.data(withJSONObject: ["registryID": "0xa", "card": "A", "sequence": 4,
                "source": "normal", "rawWords": Array(0..<96), "codes": Array(512..<608), "verified": true,
                "released": true, "pciRestored": true, "comparatorRestored": true, "wordsRead": 96])
        }
        let off = try ScopeTools(readHost: host)
        do { _ = try off.call("scope_list", ["includeStatus": true]); fatalError("unexpected host access") }
        catch is ScopeError {}
        let on = try ScopeTools(cache: true, readHost: host)
        _ = try on.call("scope_list", [:])
        precondition(commands.isEmpty)
        let list = try on.call("scope_list", ["includeStatus": true])
        let status = list["status"] as! JSONObject
        let board = (status["cards"] as! [JSONObject])[0]
        precondition(board["reportedCaches"] as? [String] == ["normal", "dma"] && board["dmaBytes"] as? Int == 4096)
        precondition(status["errorCount"] as? Int == 1 && board["registryID"] == nil && board["probe"] == nil)
        let args: JSONObject = ["source": "cache", "card": "A", "kind": "normal", "lanes": true]
        let item = try on.call("scope_open", args)
        precondition(item["count"] as? Int == 24 && item["channels"] as? [String] == ScopeFrame.laneNames)
        do { _ = try on.call("scope_open", args); fatalError("cache not throttled") } catch is ScopeError {}
        precondition(commands == [["status"], ["fifo", "A", "normal"]])
    }

    static func main() throws {
        try hostDiscovery()
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let pcmNames = (0..<8).map { "PCM\($0)" }
        let pcmValues = Dictionary(uniqueKeysWithValues: pcmNames.enumerated().map { i, name in
            (name, [Double(i) / 8, -0.25, 1.25, 0.0625])
        })
        let pcm = try ScopeFrame(channels: pcmNames, values: pcmValues, unit: "FS", startS: 0,
            intervalS: 1 / 48000, source: "PCM", metadata: .init(format: "wav", origin: "file", totalSamples: 4))
        for ext in ["scope", "wav", "csv"] {
            let file = dir.appendingPathComponent("pcm." + ext)
            if ext == "scope" { try ScopeSnapshot.write(pcm, to: file) }
            else if ext == "wav" { try WaveAudio.write(pcm, to: file) }
            else { try pcm.csv().write(to: file) }
            let data = try ScopeFrame.open(file, first: 1, limit: 2)
            precondition(data.channels == pcmNames && data.unit == "FS" && data.first == 1)
            precondition(data.values["PCM7"] == [-0.25, 1.25] && data.count == 2)
        }
        let url = dir.appendingPathComponent("frame.scope")
        let tools = try ScopeTools(sharedURL: url)
        func open(_ previous: String? = nil) throws -> JSONObject {
            var args: JSONObject = ["source": "shared"]
            args["ifChanged"] = previous
            return try tools.call("scope_open", args)
        }
        do { _ = try open(); fatalError("unpublished snapshot") } catch is ScopeError {}
        let frame = try ScopeFrame.simulate(first: 73)
        try ScopeSnapshot.write(frame, to: url)
        let permissions = try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        precondition(permissions == 0o600)
        let copy = try ScopeSnapshot.read(url)
        let handle = try open()
        let revision = handle["revision"] as! String
        let same = try open(revision)
        precondition(same["unchanged"] as? Bool == true && same["frameId"] == nil)
        let inventory = try tools.call("scope_list", [:])
        precondition(inventory["revision"] as? String == revision && (inventory["frames"] as? [JSONObject])?.count == 1)
        precondition(copy.values == frame.values && copy.channels == frame.channels && copy.first == 73)
        precondition(copy.intervalS == frame.intervalS && copy.startS == frame.startS)
        precondition(copy.metadata.details["snapshotSHA256"]?.count == 64)
        let section = try ScopeFrame.open(url, first: 25, limit: 13)
        precondition(section.first == 98 && section.count == 13 && section.time(0) == frame.time(25))
        let derivative = try section.math(.derivative, on: "A0", range: 1..<13)
        try ScopeSnapshot.write(derivative, to: url)
        let again = try ScopeSnapshot.read(url)
        let updated = try open(revision)
        precondition(updated["revision"] as? String != revision && updated["unit"] as? String == "V/s")
        let old = try tools.call("scope_measure", ["frameId": handle["frameId"]!, "fields": ["rms"]])
        precondition(old["unit"] as? String == "V" && old["count"] as? Int == frame.count)
        precondition(again.unit == "V/s" && again.values == derivative.values && again.first == 99)
        let raw = try ScopeFrame(channels: ["DMA"], values: ["DMA": [0, 1, 65535]], unit: "word",
                                 startS: nil, intervalS: nil, source: "test", metadata:
                                    .init(format: "dma", origin: "test", totalSamples: 3))
        try ScopeSnapshot.write(raw, to: url)
        let imported = try ScopeSnapshot.read(url)
        precondition(imported.values == raw.values && imported.intervalS == nil)
        do { _ = try raw.math(.integral, on: "DMA", range: 0..<3); fatalError() } catch is ScopeError {}
        let original = try Data(contentsOf: url)
        var changed = original
        changed[original.count - 33] ^= 1
        for data in [changed, Data(original.dropLast()), original + Data([0]), Data(repeating: 255, count: 16)] {
            try data.write(to: url)
            do { _ = try ScopeSnapshot.read(url); fatalError("corrupted snapshot") } catch {}
        }
        precondition(handle["analysis"] == nil)
        var tagged = frame
        func store(_ action: AnalysisHint.Action, first: Int = 14, count: Int = 5000) throws -> JSONObject {
            tagged.analysisHint = try JSONEncoder().encode(AnalysisHint(first: first, count: count, action: action))
            try ScopeSnapshot.write(tagged, to: url)
            return try open()
        }
        for action: AnalysisHint.Action in [.measure(channel: "A1"), .xy(channel: "A0", other: "A1"),
                                             .histogram(channel: "B1", bins: 32),
                                             .rf(channel: "A0", quadrature: "A1", settings: .init(fftSize: 1024,
                                                    overlap: 0.75, impedanceOhms: 50, lowHz: -250_000, highHz: 50_000)),
                                             .ddc(channel: "A0", quadrature: nil, settings: .init(centerHz: 125_000,
                                                    bandwidthHz: 150_000, decimation: 4, phaseDegrees: -25)),
                                             .iq(channel: "A0", quadrature: "A1", settings: .init(conjugate: true)),
                                             .vsa(channel: "A0", quadrature: "A1", settings: .init(modulation: .qam16,
                                                    symbolRateHz: 125_000, rrcRollOff: 0.35)),
                                             .dmm(channel: "A0", settings: .init(mode: .currentAC,
                                                    gate: .init(samples: 400), shuntOhms: 0.1, relative: 2)),
                                             .counter(channel: "B1", settings: .init(mode: .ratio, gate: .init(seconds: 1e-3),
                                                    falling: true, other: "A0", otherThreshold: 0.5)),
                                             .pwm(channel: "B0", settings: .init(activeLow: true))] {
            let page = try store(action)
            let next = page["analysis"] as! JSONObject
            let args = next["arguments"] as! JSONObject
            precondition(args["frameId"] as? String == page["frameId"] as? String)
            precondition(args["first"] as? Int == 14 && args["count"] as? Int == 5000)
            _ = try tools.call(next["name"] as! String, args)
        }
        let sliced = try tools.call("scope_open", ["source": "shared", "first": 2])
        precondition(sliced["analysis"] == nil)
        let serial = LogicOptions(data: "B0", threshold: 0.1, hysteresis: 0.03, inverted: true,
                                  baud: 9600, dataBits: 7, parity: .even, stopBits: 2)
        let next = try store(.decode(serial))["analysis"] as! JSONObject
        let serialArgs = next["arguments"] as! JSONObject
        precondition(serialArgs["threshold"] as? Double == 0.1 && serialArgs["hysteresis"] as? Double == 0.03)
        precondition(serialArgs["parity"] as? String == "even" && serialArgs["inverted"] as? Bool == true)
        precondition(serialArgs["dataBits"] as? Int == 7 && serialArgs["stopBits"] as? Int == 2)
        for page in try [store(.measure(channel: "missing")), store(.histogram(channel: "A0", bins: 1)),
                         store(.rf(channel: "A0", quadrature: nil, settings: .init(lowHz: -1))),
                         store(.rf(channel: "A0", quadrature: nil, settings: .init(fftSize: 512, lowHz: 7, highHz: 8))),
                         store(.ddc(channel: "A0", quadrature: nil, settings: .init())),
                         store(.ddc(channel: "A0", quadrature: nil, settings: .init(centerHz: 125_000,
                                                               bandwidthHz: 249_999, decimation: 4))),
                         store(.iq(channel: "A0", quadrature: "A0", settings: .init())),
                         store(.vsa(channel: "A0", quadrature: "A1", settings: .init(symbolRateHz: 900_000))),
                         store(.dmm(channel: "A0", settings: .init(mode: .currentDC))),
                         store(.dmm(channel: "A0", settings: .init(gate: .init(samples: 20, seconds: 0.01)))),
                         store(.counter(channel: "A0", settings: .init(mode: .interval, other: "A0"))),
                         store(.counter(channel: "B0", settings: .init(mode: .ratio, other: "B2"))),
                         store(.measure(channel: "A0"), first: Int.max), store(.xy(channel: "A0", other: "A0"))] {
            precondition(page["analysis"] == nil)
        }
        tagged.analysisHint = Data(#"{"name":"scope_open","arguments":{"source":"cache"}}"#.utf8)
        try ScopeSnapshot.write(tagged, to: url)
        let ignored = try open()
        precondition(ignored["analysis"] == nil && ignored["frameId"] != nil)
        if CommandLine.arguments.count == 2 {
            try ScopeSnapshot.write(frame, to: URL(fileURLWithPath: CommandLine.arguments[1]))
        }
        print("Atomic snapshots, SHA-256, math units, paging and index-only records passed")
    }
}
