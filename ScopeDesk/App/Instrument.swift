import Foundation

// Only the local UI includes the confirmed capture path.
extension InstrumentStatus {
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
