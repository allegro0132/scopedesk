import Foundation

/// Short-lived handshake. DriverKit owns the actual user client. The native
/// app opens, queries, and closes each client; the desktop retains no handle.
struct DeskLink: Codable, Equatable, Sendable {
    let version: Int
    let entries: [String]
    let services: [UInt64]
    let consumed: [Bool]

    func matches(_ status: InstrumentStatus) -> Bool {
        guard version == SD200Target.versionNumber, DeskDiscovery.eligible(status) == nil,
              entries == status.cards.map(\.identity), services == status.cards.compactMap(\.serviceID),
              let target = try? SD200Target(status) else { return false }
        return consumed == [!target.cold, !target.cold]
    }
}

enum DeskDeviceState: Equatable, Sendable {
    #if PXIE_NATIVE_DESK && os(macOS)
    case modules
    #endif
    case idle, searching, verifying, paused, empty, controller, missingController, single, unsupported
    case ambiguous, resources, hostMissing, hostInvalid, noService, incompatible, changed
    case interrupted, accessDenied, fault, cold, ready, hostContinuation, finished

    var linked: Bool { self == .cold || self == .ready || self == .hostContinuation || self == .finished }
}

/// All changes that invalidate a connection, including DEXT replacement
/// under a still-attached PCI service. Never persist registry identifiers.
struct DeskBinding: Equatable, Sendable {
    let nodes: [InstrumentStatus.Card.Attachment]
    let host: [UInt64]
    let otherTunnelFunctions:Int

    init(_ status: InstrumentStatus, host: [UInt64]) {
        nodes = ((status.controllers ?? []) + status.cards).map(\.attachment)
        self.host = host
        otherTunnelFunctions=status.otherTunnelFunctions ?? 0
    }

    // A DEXT can go away while both PCI functions stay present. Ignore
    // terminations from other drivers even when they share the IOKit class.
    func removedMembers(_ ids:Set<UInt64>) -> Set<UInt64> {
        guard !ids.isEmpty else { return [] }
        var removed = Set<UInt64>()
        for node in nodes {
            for case let id? in [node.registryID,node.serviceID,node.switchID] where id != 0 && ids.contains(id) {
                removed.insert(id)
            }
        }
        return removed
    }
}

struct DeskObservation: Equatable, Sendable {
    let status: InstrumentStatus?
    let binding: DeskBinding?
    let state: DeskDeviceState
    let proof: DeskLink?
    let installed: DeskHostBuild?

    init(_ state: DeskDeviceState, _ status: InstrumentStatus? = nil,
         _ binding: DeskBinding? = nil, _ proof: DeskLink? = nil, installed: DeskHostBuild? = nil) {
        self.installed = installed
        self.status = status; self.binding = binding; self.state = state; self.proof = proof
    }

    // A fault is never an acquisition credential. The signed host checks
    // this exact snapshot again before reserving both idle services.
    var resetPair: InstrumentStatus? {
        guard state == .fault, let status, let binding, !binding.host.isEmpty,
              binding == DeskBinding(status,host:binding.host),binding.otherTunnelFunctions==0,
              DeskDiscovery.eligible(status) == .fault, status.cards.allSatisfy({ card in
                  card.serviceID != 0 && card.probe["PCICommand"]==0 &&
                  !card.probe.contains { $0.key.hasSuffix("Retained") && $0.value != 0 }
              }) else { return nil }
        return status
    }

    var bufferStop: SD200StopReport? {
        guard state == .fault else { return nil }
        return status?.cards.compactMap { SD200StopReport($0) }.first { $0.kind == .buffer }
    }

    var hasNativeWorkspace: Bool {
        guard installed?.linkVersion==SD200Target.versionNumber,
              let status=trusted, let binding, !binding.host.isEmpty else {return false}
        return DeskBinding(status,host:binding.host)==binding
    }

    var endpoints: [InstrumentStatus.Card] { (status?.controllers ?? []) + (status?.cards ?? []) }
    var trusted: InstrumentStatus? {
        guard state.linked, let status, let proof, proof.matches(status) else { return nil }
        return status
    }
}

/// A removal may arrive before the first scan has published a binding.
/// The IOKit observer runs on the main actor while discovery is in a worker.
/// Remember only this scan's removals and never hold the lock during I/O.
final class DeskDeviceRead:@unchecked Sendable {
    private let lock=NSLock()
    private var removed=Set<UInt64>()
    private var candidate:DeskBinding?

    func observe(_ binding:DeskBinding) {
        lock.lock()
        defer {lock.unlock()}
        candidate=binding
    }

    func retire(_ ids:Set<UInt64>) {
        guard !ids.isEmpty else {return}
        lock.lock()
        defer {lock.unlock()}
        removed.formUnion(ids)
    }

    var rejected:Set<UInt64> {
        lock.lock()
        defer {lock.unlock()}
        return candidate?.removedMembers(removed) ?? []
    }
}

struct DeskDiscovery: Sendable {
    // Using the same decoder in the native app and standalone app also
    // keeps the summary consistent with "PXIeHost status".
    static func decode(_ chassis: Chassis) throws -> InstrumentStatus {
        try JSONDecoder().decode(InstrumentStatus.self, from: JSONEncoder().encode(chassis))
    }

    static func eligible(_ status: InstrumentStatus,fleetDriver:Bool=false) -> DeskDeviceState? {
        let bridges = status.controllers ?? [], cards = status.cards
        if cards.isEmpty && bridges.isEmpty { return .empty }
        if bridges.isEmpty { return .missingController }
        #if PXIE_NATIVE_DESK && os(macOS)
        if bridges.count==1,bridges[0].port==4,!cards.isEmpty,cards.map(\.port) != [2,3] {
            // Individual service proofs are owned by DeskFleetConsole.
            // Never treat a mixed inventory as an authorized legacy pair.
            if cards.contains(where:{$0.probe["FleetProtocol"]==1}) {return .modules}
            if fleetDriver {
                let nodes=bridges+cards
                guard cards.allSatisfy({$0.channels==2 && $0.revision==0}) else {return .unsupported}
                guard let root=bridges[0].switchID,root != 0,
                      nodes.allSatisfy({$0.registryID != 0 && !$0.bdf.isEmpty && $0.switchID==root}),
                      Set(nodes.map(\.registryID)).count==nodes.count,Set(nodes.map(\.bdf)).count==nodes.count,
                      Set(nodes.compactMap(\.port)).count==nodes.count else {return .ambiguous}
                guard nodes.allSatisfy({$0.resourced==true}),
                      cards.allSatisfy({$0.generation==1 && $0.lanes==4 && $0.barBytes==262144})
                else {return .resources}
                return cards.contains(where:{$0.probe["ProbeVersion"] != nil}) ? .incompatible:.noService
            }
        }
        #endif
        if bridges.count != 1 || cards.count > 2 { return .ambiguous }
        if cards.isEmpty { return .controller }
        if cards.contains(where: { $0.channels != 2 || $0.revision != 0 }) { return .unsupported }
        if cards.count == 1 { return .single }
        let nodes = bridges + cards
        guard bridges[0].port == 4, bridges[0].channels == 0,
              cards.map(\.port) == [2,3], Set(nodes.map(\.registryID)).count == 3,
              Set(nodes.map(\.bdf)).count == 3, nodes.allSatisfy({ $0.registryID > 0 && !$0.bdf.isEmpty }),
              let root = bridges[0].switchID, root != 0, nodes.allSatisfy({ $0.switchID == root })
        else { return .ambiguous }
        guard status.errors.isEmpty, nodes.allSatisfy({ $0.resourced == true }),
              cards.allSatisfy({ $0.generation == 1 && $0.lanes == 4 && $0.barBytes == 262144 })
        else { return .resources }
        let services = cards.compactMap(\.serviceID)
        guard services.count == 2, Set(services).count == 2, !services.contains(0),
              cards.allSatisfy({ $0.probe["ProbeVersion"] != nil }) else { return .noService }
        guard cards.allSatisfy({ $0.probe["ProbeVersion"] == SD200Target.versionNumber })
        else { return .incompatible }
        guard cards.allSatisfy({ card in
            card.probe["IDStatus"] == 1 && (card.probe["ChassisPort"] == nil ||
                card.probe["ChassisPort"] == card.port)
        }) else { return .changed }
        guard status.probeOK, status.capabilitiesOK, (try? SD200Target(status)) != nil
        else { return .fault }
        return nil
    }

    let inventory: @Sendable () throws -> InstrumentStatus
    let stamp: @Sendable () -> [UInt64]
    let check: @Sendable () throws -> Void
    let connect: @Sendable () throws -> DeskLink
    var hostBuild: @Sendable () -> DeskHostBuild? = { nil }
    // This capability can only fetch an existing DEXT cache. There is
    // deliberately no confirmation, address or start selector in its API.
    var cachedCalibration: (@Sendable (String,SD200Target) throws -> CalibrationReport)? = nil
    var cachedFronts: (@Sendable (SD200Target) throws -> [StreamFrontPlan])? = nil
    var cachedLaunch: (@Sendable (SD200Target) throws -> LaunchPair?)? = nil
    var driverListing: (@Sendable () throws -> Data)? = nil

    static var live: Self {
        #if PXIE_PAD_MINI
        // File playback never discovers a chassis or establishes a driver session.
        return Self(inventory:{throw SD200Plan.changed},stamp:{[]},
                    check:{throw SD200Plan.changed},connect:{throw SD200Plan.changed})
        #else
        var result = Self(inventory: {
            let scan=try Chassis.scanForDesk()
            var status=try decode(scan.chassis)
            // Preserve equality with the signed host's ordinary status when
            // there is nothing additional to report.
            if scan.other>0 {status.otherTunnelFunctions=scan.other}
            return status
        }, stamp: {
            // Change detector only. Security.framework authenticates the host
            // again on every new link and on every state-changing operation.
            let paths = [ScopeHost.executable, DeskHostBuild.plist]
            var key = [UInt64]()
            for url in paths {
                guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
                      let ino = a[.systemFileNumber] as? NSNumber, let size = a[.size] as? NSNumber,
                      let time = a[.modificationDate] as? Date else { return [] }
                key += [ino.uint64Value, size.uint64Value, time.timeIntervalSinceReferenceDate.bitPattern]
            }
            return key
        }, check: { try SD200Plan.checkedHost() }, connect: {
            #if PXIE_NATIVE_DESK
            return try SD200Native.link()
            #else
            let task = Process()
            task.executableURL = ScopeHost.executable
            task.arguments = ["desk-link"]
            let bytes = try ScopeHost.collect(task, timeout: 5)
            return try JSONDecoder().decode(DeskLink.self, from: bytes)
            #endif
        },hostBuild:{ DeskHostBuild.read() },cachedCalibration:{ card,target in
            try SD200Plan.cachedTable(card,in:target)
        },cachedFronts:{ target in
            #if PXIE_NATIVE_DESK
            return try SD200Native.captureFronts(target,stream:false)
            #else
            throw SD200Plan.changed
            #endif
        },cachedLaunch:{ target in
            try SD200Plan.launch(in:target)
        })
        #if os(macOS)
        result.driverListing = {
            let task=Process()
            task.executableURL=URL(fileURLWithPath:"/usr/bin/systemextensionsctl")
            task.arguments=["list","com.apple.system_extension.driver_extension"]
            task.environment=["LC_ALL":"C","LANG":"C","PATH":"/usr/bin:/bin"]
            return try ScopeHost.collect(task,timeout:12)
        }
        #endif
        return result
        #endif
    }

    /// Use the same duration as the controls. After A, a wrapped recording,
    /// a wide window or a clock check can have exactly one legal next step.
    static func verifiedState(_ target:SD200Target) -> DeskDeviceState {
        if target.cold { return .cold }
        if target.passiveLive && target.livePairAvailable {return .ready}
        let menu=SD200SingleStreams(target,preferred:4)
        if menu.hostStep != nil { return .hostContinuation }
        return menu.actions.isEmpty ? .finished:.ready
    }

    /// No CLI process on an idle tick. Never repeat a refused handshake
    /// automatically against the same driver instance.
    /// A changed app, service or operation must be reflected on screen before
    /// activation. Never use a path or launch arguments supplied by a device.
    func nativeWorkspace(matching expected:DeskObservation) throws -> URL {
        guard expected.hasNativeWorkspace,
              read(previous:nil,force:true)==expected else {throw SD200Plan.changed}
        return DeskHostBuild.plist.deletingLastPathComponent().deletingLastPathComponent()
    }

    func read(previous: DeskObservation?, force: Bool, automatic: Bool = true,
              revalidate: Bool = false, retired:Set<UInt64> = [], scan:DeskDeviceRead? = nil) -> DeskObservation {
        guard let status = try? inventory() else { return .init(.interrupted) }
        // A stale inventory during teardown cannot authorize a fresh query.
        let candidate=DeskBinding(status,host:[])
        scan?.observe(candidate)
        if !candidate.removedMembers(retired).isEmpty || scan?.rejected.isEmpty == false {
            return .init(automatic ? .interrupted : .paused)
        }
        let fingerprint = stamp()
        let binding = DeskBinding(status, host: fingerprint)
        let build: DeskHostBuild?
        if fingerprint.isEmpty || status.cards.isEmpty { build = nil }
        else if !force, let previous, previous.binding == binding { build = previous.installed }
        else { build = hostBuild() }
        func result(_ state: DeskDeviceState, _ proof: DeskLink? = nil) -> DeskObservation {
            .init(state, status, binding, proof, installed:build)
        }
        if !automatic && !force && previous?.binding != binding {
            return .init(.paused)
        }
        if let reason = Self.eligible(status,fleetDriver:build?.fleetDriver==true) {
            if fingerprint.isEmpty && (reason == .noService || reason == .incompatible) { return result(.hostMissing) }
            return result(reason)
        }
        guard !fingerprint.isEmpty else { return result(.hostMissing) }
        if !force, let previous, previous.binding == binding {
            if previous.state == .accessDenied || previous.state == .hostInvalid { return result(previous.state) }
            if !revalidate, previous.status == status, previous.proof?.matches(status) == true { return previous }
        }
        do { try check() } catch { return result(.hostInvalid) }
        func current()->Bool { !Task.isCancelled && (scan?.rejected.isEmpty ?? true) }
        func unchanged()->Bool {
            current() && (try? inventory()) == status && stamp() == fingerprint && current()
        }
        guard unchanged() else {return .init(.interrupted)}
        guard let proof = try? connect() else { return result(.accessDenied) }
        guard unchanged() else {return .init(.interrupted)}
        guard proof.matches(status), let target = try? SD200Target(status) else { return result(.accessDenied) }
        return result(Self.verifiedState(target), proof)
    }
}
