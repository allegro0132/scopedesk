import Foundation

@main
struct InstrumentTests {
    static func main() throws {
        let probe = ["PCICommand": 0, "ADCIdentifier": 0x41c, "AlignCycles": 100, "PatternMatched": 1,
                     "PatternRestored": 1, "PatternCount": 96, "PatternFailure": 0, "Recheck": 2,
                     "RecheckRestored": 1, "ResponseReady": 1, "ResponseRestored": 1, "ResponseFailure": 0,
                     "ResponseCenter": 1, "ResponseWrites": 56, "ResponseFrame": 7, "ResponseCount": 7,
                     "PreviewSequence": 5, "PreviewReady": 1, "PreviewRestored": 1, "PreviewCount": 96, "PreviewFailure": 0]
        func status(_ id: Int, p: [String: Int]) throws -> Data {
            let cards: [[String: Any]] = [["registryID": id, "port": 2, "bdf": "7:0:0", "probe": p],
                                         ["registryID": 12, "port": 3, "bdf": "6:0:0", "probe": probe]]
            return try JSONSerialization.data(withJSONObject: ["cards": cards, "errors": [], "probeOK": true,
                                                                "capabilitiesOK": true, "adcAlignmentOK": true])
        }
        let current = try InstrumentStatus.scan { _ in try status(10, p: probe) }
        precondition(current.card("A")?.reportedCaches == ["normal", "pattern"])
        for label in ["Trim","Tick","Sense","Launch"] {
            for key in ["Ready","Failure","Stage"] {
                var p=probe
                p[label+key]=key=="Ready" ? 1:0
                let limited=try InstrumentStatus.scan { _ in try status(10,p:p) }
                guard let a=limited.card("A"),let b=limited.card("B") else {fatalError()}
                precondition(a.patternReported && a.reportedCaches.isEmpty && !a.previewReady)
                precondition(!b.earlyCachesClosed && b.previewReady)
                do {try SD200Diagnostics.requireEarly(a.probe);fatalError("closed cache")}
                catch is ScopeError {}
                try SD200Diagnostics.requireEarly(b.probe)
            }
        }
        for version in [14, 31, 44] {
            let path = version == 14 ? "build/v14-host-both.json" : "build/v\(version)-host-wave-b.json"
            if FileManager.default.fileExists(atPath: path) {
                let historical = try InstrumentStatus.scan { _ in try Data(contentsOf: URL(fileURLWithPath: path)) }
                for name in ["A", "B"] {
                    let card = historical.card(name)!
                    precondition(card.patternReported)
                    if version == 14 {
                        precondition(card.normalReported && card.responseReported && card.previewReady)
                    } else {
                        precondition(!card.previewReady && card.dmaBytes == (version == 44 ? 16640 : 4096) && !card.normalReported)
                    }
                }
            }
        }
        for key in probe.keys {
            var p = probe
            p[key] = nil
            do { _ = try InstrumentStatus.scan { _ in try status(10, p: p) }.target("B"); fatalError(key) }
            catch is ScopeError {}
        }
        for id in [11, 12] {
            do {
                _ = try current.single("A", raw: false) {
                    precondition($0 == ["status"])
                    return try status(id, p: probe)
                }
                fatalError("accepted a changed board")
            } catch is ScopeError {}
        }
        var p = probe
        p["PreviewSequence"] = 64
        do { _ = try InstrumentStatus.scan { _ in try status(10, p: p) }.target("A"); fatalError("limit") }
        catch is ScopeError {}
        let source: [String: Any] = ["registryID": "0xa", "card": "A", "sequence": 6, "source": "normal",
                                     "rawWords": Array(0..<96), "codes": Array(512..<608), "verified": true,
                                     "released": true, "pciRestored": true, "comparatorRestored": true, "wordsRead": 96]
        var commands = [[String]]()
        let frame = try current.single("A", raw: false) { args in
            commands.append(args)
            if args == ["status"] { return try status(10, p: probe) }
            return try JSONSerialization.data(withJSONObject: source)
        }
        precondition(commands == [["status"], ["single-a", "0xa"]] && frame.metadata.origin == "single")
        precondition(frame.intervalS == nil && frame.unit == "code" && frame.values["FIFO"]?.last == 607)
        for (key, value) in [("registryID", "0xb" as Any), ("sequence", 5 as Any)] {
            var bad = source
            bad[key] = value
            do {
                _ = try current.single("A", raw: true) { args in
                    if args == ["status"] { return try status(10, p: probe) }
                    return try JSONSerialization.data(withJSONObject: bad)
                }
                fatalError("accepted stale report")
            } catch is ScopeError {}
        }
        print("Manual single-shot prerequisites, identity and sequence tests passed with a mock host")
    }
}
