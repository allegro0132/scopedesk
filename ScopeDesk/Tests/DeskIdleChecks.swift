import AppKit

/// Exercise the standalone desktop's actual refresh routine against a stable
/// cold pair. Count calls at the discovery boundary, not PCI transactions.
private final class ObservedLink: @unchecked Sendable {
    enum Call: String { case inventory, stamp, build, signature, link }
    private let lock = NSLock()
    private var calls: [String: Int] = [:]

    private func count(_ call: Call) {
        lock.withLock { calls[call.rawValue, default: 0] += 1 }
    }

    var totals: [String: Int] { lock.withLock { calls } }

    func measured(_ live: DeskDiscovery) -> DeskDiscovery {
        DeskDiscovery(
            inventory: { self.count(.inventory); return try live.inventory() },
            stamp: { self.count(.stamp); return live.stamp() },
            check: { self.count(.signature); try live.check() },
            connect: { self.count(.link); return try live.connect() },
            hostBuild: { self.count(.build); return live.hostBuild() },
            cachedCalibration: live.cachedCalibration, cachedLaunch: live.cachedLaunch,
            driverListing: live.driverListing)
    }
}

@main @MainActor
enum DeskIdleChecks {
    static func main() async {
        do { try await verify() }
        catch {
            FileHandle.standardError.write(Data("ScopeDesk idle-link failed. \(error)\n".utf8))
            exit(1)
        }
    }

    private static func verify() async throws {
        _ = NSApplication.shared
        let meter = ObservedLink()
        let feed = meter.measured(.live)
        let desk = DeskModel(discovery: feed, streamLibrary: nil)

        func refresh(force: Bool = false) async -> UInt64 {
            let start = DispatchTime.now().uptimeNanoseconds
            await desk.refreshDevices(force: force)
            return DispatchTime.now().uptimeNanoseconds - start
        }

        let initialNS = await refresh()
        let first = desk.devices.observation
        let before = meter.totals
        guard first.state == .cold, let status = first.trusted, desk.hardware == status,
              let checked = desk.devices.checkedAt, desk.devices.displaying,
              status.cards.map(\.port) == [2, 3], let b = status.cards.last,
              let service = b.serviceID, let index = desk.devices.list.firstIndex(of: b),
              before == ["inventory": 3, "stamp": 3, "signature": 1, "link": 1, "build": 1]
        else { throw ScopeError("Expected a cold SD200 pair and one signed handshake.") }

        desk.focusDevice(index, input: 1)
        func stillLinked() -> Bool {
            desk.devices.observation == first && desk.hardware == status && desk.devices.displaying &&
            desk.devices.selectedCard == "B" && desk.devices.input == 1 && !desk.devices.trigger &&
            !desk.armed && !desk.sdDisconnected && desk.sdTransfer == nil
        }

        // Use explicit refreshes so no foreground window or synthetic focus
        // events are required. Do not include the four-second waits in timings.
        var samples: [UInt64] = []
        for poll in 1...5 {
            try await Task.sleep(nanoseconds: 4_000_000_000)
            samples.append(await refresh())
            var expected = before
            for key in ["inventory", "stamp"] { expected[key, default: 0] += poll }
            guard stillLinked(), meter.totals == expected, desk.devices.checkedAt == checked
            else { throw ScopeError("The idle scan changed the binding or repeated the handshake.") }
        }
        let idle = meter.totals
        let forcedNS = await refresh(force: true)
        let after = meter.totals
        guard stillLinked(), desk.devices.checkedAt != checked,
              after == idle.merging(before, uniquingKeysWith: +)
        else { throw ScopeError("A manual scan did not renew the same signed connection.") }

        // Feed a termination for the observed B service into a private read.
        // The stale inventory must fail before calling the host again.
        let retired = feed.read(previous: first, force: false, retired: [service])
        var expected = after
        expected["inventory", default: 0] += 1
        guard retired.state == .interrupted, retired.trusted == nil, retired.proof == nil,
              meter.totals == expected, stillLinked()
        else { throw ScopeError("The retired service reached driver verification.") }

        let report: [String: Any] = [
            "driver": SD200Target.versionNumber, "state": "cold", "selectedInput": "B1",
            "transport": "standalone", "initialNS": initialNS, "rescanNS": forcedNS,
            "idleNS": samples, "intervalSeconds": 4, "idleMedianNS": samples.sorted()[samples.count / 2],
            "afterInitial": before, "afterIdle": idle, "afterRescan": after,
            "simulatedServiceRemovalRejected": true
        ]
        let bytes = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
        FileHandle.standardOutput.write(bytes + Data([10]))
    }
}
