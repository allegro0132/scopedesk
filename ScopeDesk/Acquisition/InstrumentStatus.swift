import Foundation

/// ScopeDesk leaves ownership of the user client to the installed host.
/// MCP never links the single-shot path, which needs local UI confirmation.
struct InstrumentStatus: Decodable, Sendable {
    struct Card: Decodable, Sendable, Equatable {
        let registryID: UInt64
        let port: Int?
        let bdf: String
        let probe: [String: Int]

        var identity: String { "0x" + String(registryID, radix: 16) }
        var sequence: Int { probe["PreviewSequence"] ?? 0 }
        var patternReported: Bool {
            let p = probe
            return p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                p["PatternCount"] == 96 && p["PatternFailure"] == 0
        }
        var responseReported: Bool {
            let p = probe
            return p["ResponseReady"] == 1 && p["ResponseRestored"] == 1 &&
                p["ResponseFailure"] == 0 && p["ResponseCenter"] == 1 &&
                p["ResponseWrites"] == 56 && p["ResponseFrame"] == 7 && p["ResponseCount"] == 7
        }
        var normalReported: Bool {
            let p = probe
            return (1...64).contains(sequence) && p["PreviewReady"] == 1 &&
                p["PreviewRestored"] == 1 && p["PreviewCount"] == 96 && p["PreviewFailure"] == 0
        }
        var dmaBytes: Int? {
            guard probe["WaveReady"] == 1, probe["WaveRestored"] == 1, probe["WaveFailure"] == 0,
                  let bytes = probe["WaveBytes"], ScopeFrame.dmaByteCounts.contains(bytes) else { return nil }
            return bytes
        }
        var reportedCaches: [String] {
            var names = [String]()
            if normalReported { names.append("normal") }
            if patternReported { names.append("pattern") }
            if dmaBytes != nil { names.append("dma") }
            return names
        }
        var previewReady: Bool {
            let p = probe
            return registryID != 0 && p["PCICommand"] == 0 &&
                p["ADCIdentifier"] == 0x41c && p["AlignCycles"] == 100 &&
                p["Recheck", default: 0] >= 2 && p["RecheckRestored"] == 1 &&
                patternReported && responseReported && normalReported
        }
    }

    let cards: [Card]
    let errors: [String]
    let probeOK: Bool
    let capabilitiesOK: Bool
    let adcAlignmentOK: Bool

    func card(_ name: String) -> Card? {
        guard name == "A" || name == "B" else { return nil }
        return cards.first { $0.port == (name == "A" ? 2 : 3) }
    }

    func target(_ name: String) throws -> Card {
        guard probeOK, capabilitiesOK, adcAlignmentOK, errors.isEmpty, cards.map(\.port) == [2, 3],
              Set(cards.map(\.registryID)).count == 2, cards.allSatisfy(\.previewReady),
              let current = card(name), current.sequence < 64 else {
            throw ScopeError(L("Both cards must pass alignment, pattern, offset, and short-record checks. The selected card must also have frames available."))
        }
        return current
    }

    static func scan(run: ([String]) throws -> Data = ScopeHost.run) throws -> InstrumentStatus {
        try JSONDecoder().decode(InstrumentStatus.self, from: run(["status"]))
    }
}
