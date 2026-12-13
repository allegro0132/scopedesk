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
        var previewReady: Bool {
            let p = probe
            return registryID != 0 && p["PCICommand"] == 0 &&
                p["ADCIdentifier"] == 0x41c && p["AlignCycles"] == 100 &&
                p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                p["PatternCount"] == 96 && p["PatternFailure"] == 0 &&
                p["Recheck", default: 0] >= 2 && p["RecheckRestored"] == 1 &&
                p["ResponseReady"] == 1 && p["ResponseRestored"] == 1 &&
                p["ResponseFailure"] == 0 && p["ResponseCenter"] == 1 &&
                p["ResponseWrites"] == 56 && p["ResponseFrame"] == 7 && p["ResponseCount"] == 7 &&
                (1...64).contains(sequence) && p["PreviewReady"] == 1 &&
                p["PreviewRestored"] == 1 && p["PreviewCount"] == 96 && p["PreviewFailure"] == 0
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
            throw ScopeError("需要双卡通过对齐、图样、偏置和短记录检查，目标卡还须有可用帧数")
        }
        return current
    }

    static func scan(run: ([String]) throws -> Data = ScopeHost.run) throws -> InstrumentStatus {
        try JSONDecoder().decode(InstrumentStatus.self, from: run(["status"]))
    }

    /// Recheck identity and sequence after the confirmation dialog. Never
    /// automatically retry. PXIeHost independently applies all driver gates.
    func single(_ name: String, raw: Bool, run: ([String]) throws -> Data = ScopeHost.run) throws -> ScopeFrame {
        let before = try target(name)
        let current = try Self.scan(run: run)
        guard try current.target(name) == before, current.cards.map(\.registryID) == cards.map(\.registryID) else {
            throw ScopeError("板卡身份或状态已改变，请重新检查")
        }
        let data = try run([name == "A" ? "single-a" : "single-b", before.identity])
        let result = try ScopeFrame.decodeCache(data, card: name, kind: .normal, raw: raw)
        guard result.metadata.details["registryID"] == before.identity,
              result.metadata.details["sequence"] == String(before.sequence + 1) else {
            throw ScopeError("宿主返回的板卡或帧序号与本次采集不符，已停止")
        }
        var info = result.metadata
        info.origin = "single"
        return try ScopeFrame(channels: result.channels, values: result.values, unit: result.unit,
                              startS: nil, intervalS: nil, source: result.source, metadata: info)
    }
}
