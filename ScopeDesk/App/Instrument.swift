import Foundation

// Only the local UI includes the confirmed capture path.
extension InstrumentStatus {
    /// Recheck identity and sequence after the confirmation dialog. Never
    /// automatically retry. PXIeHost independently applies all driver gates.
    func single(_ name: String, raw: Bool, run: ([String]) throws -> Data = ScopeHost.run) throws -> ScopeFrame {
        let before = try target(name)
        let current = try Self.scan(run: run)
        guard try current.target(name) == before, current.cards.map(\.registryID) == cards.map(\.registryID) else {
            throw ScopeError(L("Card identity or status changed. Check again."))
        }
        let data = try run([name == "A" ? "single-a" : "single-b", before.identity])
        let result = try ScopeFrame.decodeCache(data, card: name, kind: .normal, raw: raw)
        guard result.metadata.details["registryID"] == before.identity,
              result.metadata.details["sequence"] == String(before.sequence + 1) else {
            throw ScopeError(L("Acquisition stopped. The host returned a different card or frame sequence."))
        }
        var info = result.metadata
        info.origin = "single"
        return try ScopeFrame(channels: result.channels, values: result.values, unit: result.unit,
                              startS: nil, intervalS: nil, source: result.source, metadata: info)
    }
}
