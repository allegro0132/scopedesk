#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Foundation
#if !PXIE_PAD_MINI
import IOKit
#endif

extension DeskDuoSession {
    @discardableResult
    func verify(_ observed:DeskObservation,using discovery:DeskDiscovery,in root:URL) throws -> DeskDuoHistory {
        guard observed.trusted==liveMatch.status else {throw SD200Plan.changed}
        try observed.verifySnapshot(using:discovery)
        let history=try DeskDuoHistory.live(liveMatch,in:root)
        guard history.entries.contains(self) else {
            throw ScopeError(L("The matching record changed. Choose the recording to open."))
        }
        return history
    }
}

extension DeskObservation {
    /// Validate the entire published status as well as the team, host
    /// and services. An updated calibration or front-end report matters
    /// even if neither PCI entry nor driver process has changed.
    func verifySnapshot(using discovery:DeskDiscovery) throws {
        try Task.checkCancellation()
        guard let trusted, let binding, try discovery.inventory() == trusted,
              DeskBinding(trusted,host:discovery.stamp()) == binding else { throw SD200Plan.changed }
    }

    func calibrationPreview(using discovery:DeskDiscovery) throws -> [TomicProfile] {
        guard let status=trusted, let fetch=discovery.cachedCalibration,
              let target=try? SD200Target(status), (1...2).contains(target.tables) else { throw SD200Plan.changed }
        try discovery.check()
        try verifySnapshot(using:discovery)
        var result=[TomicProfile]()
        for (i,name) in ["A","B"].prefix(target.tables).enumerated() {
            try Task.checkCancellation()
            let card=target.cards[i]
            let table=try fetch(name,target)
            guard table.version == target.version, table.verified,
                  table.published.allSatisfy({ card.probe[$0.key] == $0.value }),
                  let profile=TomicProfile(table,card:name,registryID:card.identity) else { throw SD200Plan.changed }
            try verifySnapshot(using:discovery)
            result.append(profile)
        }
        return result
    }

    func bufferProfiles(_ target:SD200Target,using source:DeskDiscovery) throws -> [TomicProfile] {
        guard trusted?.cards==target.cards,let fetch=source.cachedFronts else {throw SD200Plan.changed}
        try source.check()
        try verifySnapshot(using:source)
        let fronts=try fetch(target)
        guard fronts.count==2 else {throw SD200Plan.changed}
        let profiles=try fronts.enumerated().map { i,front in
            let card=target.cards[i]
            return try front.captureProfile(i==0 ? "A":"B",card.identity,binding:card.serviceID,row:card.probe)
        }
        try verifySnapshot(using:source)
        return profiles
    }

    /// Only a completed, isolated self-test has this cache. A missing
    /// optional receipt must not hide valid calibration tables. Any change
    /// to the binding while fetching it invalidates the entire preview.
    func preview(using discovery:DeskDiscovery) throws -> (tables:[TomicProfile],launch:LaunchPair?) {
        let tables=try calibrationPreview(using:discovery)
        guard let status=trusted,let fetch=discovery.cachedLaunch,let target=try? SD200Target(status),
              LaunchPair.hasData(target.cards.map(\.probe)) else {return (tables,nil)}
        try Task.checkCancellation()
        let result=try? fetch(target)
        try verifySnapshot(using:discovery)
        return (tables,result?.matchesLaunch(target)==true ? result:nil)
    }

    /// Pin passive cache reads to both the PCI entry and the active DEXT.
    /// The parent ID can survive driver replacement. Check both sides of the
    /// read so a stale response never substitutes for a new session.
    func readCache(_ request: DeskRequest, using discovery: DeskDiscovery = .live,
                   fetch: (DeskRequest) throws -> ScopeFrame = { try $0.acquire() }) throws -> ScopeFrame {
        guard request.source == .device, let trusted, let binding,
              let card = trusted.card(request.card),
              card.reportedCaches.contains(request.cache.rawValue) else {
            throw ScopeError(L("Select a reported cache on the connected card."))
        }
        func verify() throws {
            let live = try discovery.inventory()
            guard DeskBinding(live, host:discovery.stamp()) == binding,
                  proof?.matches(live) == true,
                  live.card(request.card)?.reportedCaches.contains(request.cache.rawValue)==true else { throw SD200Plan.changed }
        }
        try discovery.check()
        try verify()
        let frame = try fetch(request)
        guard frame.metadata.details["registryID"] == card.identity else { throw SD200Plan.changed }
        try verify()
        return frame
    }
}

#if !PXIE_PAD_MINI
/// Only ScopeDeskApp starts observation. No initializer, CLI, MCP request,
/// document load or test constructs an IOKit notification port implicitly.
final class DeskHotplug {
    // PLX switch services are IOPCI2PCIBridge instances, distinct from
    // the IOPCIDevice entries for the 8379 and both digitizers.
    static let classes = ["IOPCIDevice", "IOPCIBridge", "IOUserService"]
    private var port: IONotificationPortRef?
    private var iterators: [io_iterator_t] = []
    private var terminationIterators = Set<io_iterator_t>()
    private let notify: (Set<UInt64>) -> Void

    init(_ notify: @escaping (Set<UInt64>) -> Void) {
        self.notify = notify
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        self.port = port
        // Delivery and teardown both run on the main run loop. Register
        // before the initial inventory so attaches during a scan are seen.
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
        for events in [kIOFirstMatchNotification, kIOTerminatedNotification] {
            for name in Self.classes {
                var iterator: io_iterator_t = 0
                guard let match = IOServiceMatching(name) else { continue }
                let code = IOServiceAddMatchingNotification(port, events, match, { context, iterator in
                    guard let context else { return }
                    let monitor = Unmanaged<DeskHotplug>.fromOpaque(context).takeUnretainedValue()
                    let change = DeskHotplug.drain(iterator, removing:monitor.terminationIterators.contains(iterator))
                    if change.dirty { monitor.notify(change.removed) }
                }, Unmanaged.passUnretained(self).toOpaque(), &iterator)
                if code == KERN_SUCCESS {
                    iterators.append(iterator)
                    if events == kIOTerminatedNotification { terminationIterators.insert(iterator) }
                    _ = Self.drain(iterator,removing:false)
                }
            }
        }
    }

    private static func drain(_ iterator: io_iterator_t, removing:Bool) -> (dirty:Bool,removed:Set<UInt64>) {
        var dirty = false
        var removed = Set<UInt64>()
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            dirty = true
            var id:UInt64 = 0
            if removing, IORegistryEntryGetRegistryEntryID(entry,&id) == KERN_SUCCESS, id != 0 {
                removed.insert(id)
            }
            IOObjectRelease(entry)
        }
        return (dirty,removed)
    }

    deinit {
        guard let port else { return }
        CFRunLoopRemoveSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(port).takeUnretainedValue(), .commonModes)
        for item in iterators { IOObjectRelease(item) }
        IONotificationPortDestroy(port)
    }
}
#endif

/// Immutable presentation state for the one operation that actually started.
/// No command, calibration page, waveform or driver handle is stored here.
struct DeskTransfer {
    let action: SD200Action
    let label: String
    let began: Date
    let preparationStep: Int?
    let startsCold:Bool
    let passive:Bool
    var preparationActions:[SD200Action] {
        (startsCold ? [.prepare]:[]) + Array(SD200AnalogSetup.actions.prefix(passive ? 4:6))
    }
    var canStopAfterStep:Bool {
        guard let index=preparationStep else {return false}
        return index>=0 && index<preparationActions.count-1
    }
    enum Timing { case independent, sharedStart, sharedReference }
    let timing: Timing?

    init(_ plan:SD200Plan, began:Date=Date(), step:Int?=nil,startsCold:Bool=false,passive:Bool=false) {
        action=plan.action
        label=plan.title
        self.began=began
        preparationStep=step
        self.startsCold=startsCold
        self.passive=passive
        switch plan.action {
        case .duo: timing = plan.duoStart ? .sharedStart:.independent
        case .independent: timing = .independent
        case .jointInput, .joint, .shared: timing = .sharedReference
        default: timing = nil
        }
    }
}

struct DeskDeviceReturn {
    let page: UUID
    let request: DeskRequest
    let capture: ScopeCaptureSettings
    let armed: Bool
    let inspector: Int
    let connection: DeskObservation
}

/// A host preference for this type of front end. The format cannot
/// carry a driver handle, calibration, trigger request, approval or
/// acquisition parameters. Even a matching preset needs an explicit recall.
struct DeskInputPreset: Codable, Equatable {
    let model: String
    let port: Int
    let rangeMV, bandMHz, secondMV, secondMHz: Int
    let separate: Bool

    static var preferences: UserDefaults {
        UserDefaults(suiteName:"com.allegro.ScopeDesk.SD200") ?? .standard
    }

    static func key(_ port:Int) -> String { "PXIe5160.2CH.v1.front." + String(port) }

    init?(_ front:SD200FrontSelection, port:Int) {
        guard [2,3].contains(port), TomicProfile.testRanges.contains(front.rangeMV),
              TomicFrontPreset.bands.contains(front.bandMHz) else { return nil }
        let mv = front.independent ? front.secondMV : front.rangeMV
        let mhz = front.independent ? front.secondMHz : front.bandMHz
        guard TomicProfile.testRanges.contains(mv), TomicFrontPreset.bands.contains(mhz),
              let other = TomicFrontPreset(rangeMV:mv,bandMHz:mhz),
              TomicFrontPreset(rangeMV:front.rangeMV,bandMHz:front.bandMHz,
                               second:front.rangeMV == mv && front.bandMHz == mhz ? nil : other) != nil
        else { return nil }
        self.port = port
        self.model = "PXIe-5160/2"
        rangeMV = front.rangeMV
        bandMHz = front.bandMHz
        secondMV = mv
        secondMHz = mhz
        separate = front.independent
    }

    private var draft: SD200FrontSelection {
        SD200FrontSelection(rangeMV:rangeMV,bandMHz:bandMHz,independent:separate,
                            secondMV:secondMV,secondMHz:secondMHz)
    }

    func checked(_ expectedPort:Int) -> SD200FrontSelection? {
        guard port == expectedPort, Self(draft,port:port) == self else { return nil }
        return draft
    }

    static func read(_ port:Int, preferences:UserDefaults) -> Self? {
        guard let data = preferences.data(forKey:key(port)), data.count <= 512,
              let item = try? JSONDecoder().decode(Self.self,from:data), item.checked(port) != nil
        else { return nil }
        return item
    }

    var description: String {
        func format(_ v:Int, _ b:Int) -> String { TomicProfile.spanV(v)+" Vpp · "+String(b)+" MHz" }
        let channel = port == 2 ? "A" : "B"
        return separate
            ? channel+"0  "+format(rangeMV,bandMHz)+"    "+channel+"1  "+format(secondMV,secondMHz)
            : channel+"0 + "+channel+"1  "+format(rangeMV,bandMHz)
    }
}

/// Jump requests target the two scroll views on the device page. Keep
/// them independent of both the acquisition state and the current source.
struct DeskDeviceJump:Equatable {
    enum Place:Hashable {case overview,module,held,controls,threshold,recordings,safety}
    let place:Place
    let token=UUID()
}

/// Selection is a set of chassis ports, independent of the sidebar focus
/// and of any transient PCI registry IDs. Only the v309 adapter translates
/// an exact supported set to a capture command.
struct DeskLiveGroup:Equatable,Sendable {
    static let roles=[2:"A",3:"B"]
    var ports:Set<Int>
    init(ports:Set<Int>) {self.ports=ports}
    init(command:String) {
        switch command {
        case "A":ports=[2]
        case "B":ports=[3]
        case "AB":ports=[2,3]
        default:ports=[]
        }
    }
    var command:String? {
        switch ports.sorted() {
        case [2]:return "A"
        case [3]:return "B"
        case [2,3]:return "AB"
        default:return nil
        }
    }
}

struct DeskLiveModule:Identifiable,Equatable {
    enum State {case ready,detected,missing,unsupported,fault,unavailable}
    let port:Int
    let state:State
    var id:Int {port}
    var role:String? {DeskLiveGroup.roles[port]}
    var selectable:Bool {role != nil && state != .unsupported && state != .missing && state != .fault}

    static func inventory(_ cards:[InstrumentStatus.Card],target:SD200Target?)->[Self] {
        let ports=Set(cards.compactMap(\.port)).union(DeskLiveGroup.roles.keys)
        return ports.sorted().map {port in
            let devices=cards.filter {$0.port==port}
            let state:State
            if devices.isEmpty {state = .missing}
            else if devices.count != 1 || DeskLiveGroup.roles[port]==nil ||
                        devices[0].channels != 2 || devices[0].revision != 0 {state = .unsupported}
            else if devices[0].probe.contains(where:{ ($0.key.hasSuffix("Failure") || $0.key.hasSuffix("Retained")) && $0.value != 0 }) {
                state = .fault
            } else if let target,let role=DeskLiveGroup.roles[port] {
                state=target.liveAvailable(card:role,rate:.mb200) ? .ready:.unavailable
            } else {state = .detected}
            return Self(port:port,state:state)
        }
    }
}

/// Physical connection declarations. The driver always receives thresholds
/// and reports voltages at the card input, independent of probe attenuation.
struct DeskConnections: Equatable, Sendable {
    private var probes=Set<String>()
    subscript(_ card:String,_ input:Int) -> Bool {
        get {probes.contains(card+String(input))}
        set {
            let key=card+String(input)
            if newValue {probes.insert(key)} else {probes.remove(key)}
        }
    }
    func accepts(_ card:String,loadMask:Int) -> Bool {
        (0...3).contains(loadMask) && (0...1).allSatisfy { loadMask & (1 << $0)==0 || !self[card,$0] }
    }
}

struct DeskDevices {
    var liveConnections=DeskConnections()
    var bufferConnections=DeskConnections()
    var jump:DeskDeviceJump?
    var saved: [Int: DeskInputPreset] = [:]
    var back: DeskDeviceReturn?
    // Probe ratings are display annotations for this exact connection.
    // They never enter a saved front-end preset, a driver call or a file.
    var probeRatings=[String:String]()
    var observation = DeskObservation(.idle) {
        didSet {if oldValue.binding != observation.binding {probeRatings.removeAll();auxiliary=nil}}
    }
    var automatic = true
    var displaying = false {didSet {if !displaying {auxiliary=nil}}}
    fileprivate var auxiliary:DeskSMBSelection?
    var selectedJack:DeskSMBSelection? {
        guard let auxiliary,auxiliary.index==selected,auxiliary.current(in:self) else {return nil}
        return auxiliary
    }
    var bufferMode = false
    var scanning = false
    var rechecking = false
    var selected = 0
    fileprivate var viewedInputs = [Int:Int]()
    var input = 0
    var trigger = false
    var preferred: SD200Operation? {
        didSet {
            // Never carry a pending relay or bias request across modes.
            if oldValue != preferred { resetInputPaths();groupDraft=nil }
        }
    }
    var segmentsA=DeskSegmentDraft()
    var segmentsB=DeskSegmentDraft()
    var segmentsAB=DeskSegmentDraft()
    var groupDraft:DeskGroupDraft?
    var pathA=SD200PathDraft()
    var pathB=SD200PathDraft()
    var pair = DeskDuoChoice() {
        didSet { if oldValue != pair { resetPositions() } }
    }
    var edgeA = DeskEdgePick(input:0,rising:true)
    var edgeB = DeskEdgePick(input:1,rising:false)
    var sharedEdge = DeskEdgePick(input:0,rising:true)
    var buffered:DeskDraftBuffer?
    var heldPlan:DeskHeldPlan?
    var a = SD200FrontSelection() { didSet { buffered=nil } }
    var b = SD200FrontSelection() { didSet { buffered=nil } }
    var followStartup = true
    var checkedAt: Date?

    var state: DeskDeviceState {
        if rechecking { return .verifying }
        return scanning && observation.state == .idle ? .searching : observation.state
    }
    var list: [InstrumentStatus.Card] { observation.endpoints }
    var current: InstrumentStatus.Card? { list.indices.contains(selected) ? list[selected] : nil }
    var selectedCard: String? {
        guard let item = current, item.channels == 2, item.port == 2 || item.port == 3,
              list.filter({ $0.port == item.port }).count == 1 else { return nil }
        return item.port == 2 ? "A" : "B"
    }

    var offlinePair:Bool {
        guard let status=observation.status else {return false}
        switch DeskDiscovery.eligible(status) {
        case .none,.noService,.incompatible,.changed:return true
        default:return false
        }
    }

    mutating func resetPositions() {
        pathA=SD200PathDraft()
        pathB=SD200PathDraft()
    }

    mutating func resetInputPaths() {
        resetPositions()
        pair.resetStart()
        segmentsA.discardWait()
        segmentsB.discardWait()
        segmentsAB.discardWait()
        edgeA.resetPath()
        edgeB.resetPath()
        sharedEdge.resetPath()
    }

    mutating func clearSetup() {
        liveConnections=DeskConnections()
        bufferConnections=DeskConnections()
        viewedInputs.removeAll()
        resetPositions()
        preferred = nil
        pair=DeskDuoChoice()
        segmentsA=DeskSegmentDraft()
        segmentsB=DeskSegmentDraft()
        segmentsAB=DeskSegmentDraft()
        groupDraft=nil
        edgeA = DeskEdgePick(input:0,rising:true)
        edgeB = DeskEdgePick(input:1,rising:false)
        sharedEdge = DeskEdgePick(input:0,rising:true)
        a = SD200FrontSelection()
        b = SD200FrontSelection()
        input = 0
        trigger = false
    }
}

@MainActor
extension DeskModel {
    static let autoConnectKey = "ScopeDesk.AutoConnectSD200"

    /// The device source is also used for verified SD200 archives. Only
    /// the device page is allowed to replace a replay with a cache read.
    var replayedSD200: SD200Recording? {
        guard request.source == .device, !devices.displaying,
              sdStreamMonitor == nil, sdFullMonitor == nil else { return nil }
        return sdRecording
    }

    var canReadCache: Bool {
        guard !waitingForDevice, request.source == .device, replayedSD200 == nil, let status = hardware,
              devices.observation.trusted == status, let card = status.card(request.card) else { return false }
        return card.reportedCaches.contains(request.cache.rawValue)
    }

    struct ReplayNavigation: Equatable {
        let sections: [String]
        let index, count: Int
        var pages: Bool { sections.isEmpty }
        func allows(_ delta:Int) -> Bool {
            (delta == -1 && index > 1) || (delta == 1 && index < count)
        }
    }

    var replayNavigation: ReplayNavigation? {
        guard sdStartReport==nil,let item = replayedSD200 else {return nil}
        let sections = item.sections
        if sections.count > 1, item.streamFile == nil {
            guard let i = sections.firstIndex(of:item.section) else { return nil }
            return ReplayNavigation(sections:sections,index:i+1,count:sections.count)
        }
        guard item.pages > 1, (1...item.pages).contains(sdPage) else { return nil }
        return ReplayNavigation(sections:[],index:sdPage,count:item.pages)
    }

    func stepReplay(_ delta:Int) {
        guard !locked, let nav = replayNavigation, nav.allows(delta) else { return }
        if nav.pages { openSD200(page:nav.index+delta) }
        else { openSD200(section:nav.sections[nav.index-1+delta]) }
    }

    func readInputPresets(preferences:UserDefaults = DeskInputPreset.preferences) {
        var valid: [Int: DeskInputPreset] = [:]
        for port in [2,3] { valid[port] = DeskInputPreset.read(port,preferences:preferences) }
        if valid != devices.saved { devices.saved = valid }
    }

    /// Offline drafts are restricted to known two-channel positions.
    /// A completed front-end check cannot be edited in this binding.
    func canDraftInput(_ name:String) -> Bool {
        guard devices.selectedCard == name, !devices.trigger else { return false }
        if let hardware {
            guard let target = try? SD200Target(hardware), hardware.card(name) == devices.current else { return false }
            return target.cold || (target.frontTests <= (name == "A" ? 0 : 1) &&
                target.actions(seconds:sdSeconds).contains(where: {
                    switch $0 { case .calibration, .trim, .analog(.front, _): return true; default:return false }
                }))
        }
        switch devices.state {
        case .missingController, .single, .resources, .hostMissing, .hostInvalid,
             .noService, .incompatible, .changed, .accessDenied: return true
        default: return false
        }
    }

    #if !PXIE_PAD_MINI
    func watchDevices() async {
        readInputPresets()
        let token = UUID()
        watchToken = token
        // Returning to a closed window also needs a fresh handshake. A
        // manual connection may only be renewed on the identical binding.
        devicesSleeping = false
        if devices.observation.state.linked { invalidateDeviceProof() }
        let monitor = DeskHotplug { [weak self] removed in
            Task { @MainActor in self?.inventoryChanged(removed:removed,watch:token) }
        }
        let app = NotificationCenter.default
        #if os(macOS)
        let workspace = NSWorkspace.shared.notificationCenter
        let activated = NSApplication.didBecomeActiveNotification
        let sleeping = NSWorkspace.willSleepNotification
        let waking = NSWorkspace.didWakeNotification
        #else
        let workspace = app
        let activated = UIApplication.didBecomeActiveNotification
        let sleeping = UIApplication.didEnterBackgroundNotification
        let waking = UIApplication.willEnterForegroundNotification
        #endif
        let active = app.addObserver(forName: activated, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.readInputPresets()
                self?.scheduleInventory()
            }
        }
        let sleep = workspace.addObserver(forName: sleeping, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.suspendDevices() }
        }
        let wake = workspace.addObserver(forName: waking, object: nil, queue: .main) { [weak self] _ in
            #if os(iOS)
            PadDriverAccess.shared.setForeground(true)
            #endif
            Task { @MainActor in self?.scheduleInventory(woke: true) }
        }
        defer {
            app.removeObserver(active)
            workspace.removeObserver(sleep)
            workspace.removeObserver(wake)
            withExtendedLifetime(monitor) {}
            if watchToken == token {
                watchToken = nil
                clearDriverInfo()
                deviceDebounce?.cancel()
                deviceDebounce = nil
                cancelDeviceRead()
            }
        }
        if devices.automatic || devices.observation.state.linked { await refreshDevices() }
        while !Task.isCancelled && token == watchToken {
            // Also observe registry-property changes with no attach event.
            // Each idle poll is local and never opens a user client.
            do { try await Task.sleep(nanoseconds: 4_000_000_000) } catch { return }
            #if os(macOS)
            let isActive = NSApp.isActive
            #else
            let isActive = UIApplication.shared.applicationState == .active
            #endif
            #if PXIE_NATIVE_DESK && os(macOS)
            if !showingFleet && fleet.usingHardware && !devicesSleeping {await fleet.refresh()}
            #endif
            if isActive && (devices.automatic || devices.observation.state.linked) {
                await refreshDevices()
            }
        }
    }

    #endif

    /// Retain only the previous binding for comparison during renewal.
    /// Do not leave an actionable status in the debounce interval.
    private func invalidateDeviceProof() {
        clearDriverInfo()
        cancelDeviceRead()
        verifyAfterWake = devices.observation.state.linked
        if hardware != nil { hardware = nil }
        sdDisconnected = false
        confirmSingle = false
        devices.resetInputPaths()
        if request.monitorCache { request.monitorCache = false }
    }

    /// A matching termination invalidates controls immediately. Coalesce
    /// scans, not permission to operate a disappearing PCI function.
    func inventoryChanged(removed:Set<UInt64>,watch:UUID) {
        guard watchToken == watch else { return }
        #if PXIE_NATIVE_DESK && os(macOS)
        fleet.disconnected(removed)
        #endif
        deviceReadToken?.retire(removed)
        if let binding=devices.observation.binding {
            let affected=binding.removedMembers(removed)
            if !affected.isEmpty {
                liveActive?.requestStop()
                bufferCapture?.requestStop()
                #if PXIE_NATIVE_DESK
                stopSquare()
                #endif
                retiredDeviceEntries.formUnion(affected)
                invalidateDeviceProof()
            }
        }
        scheduleInventory()
    }

    func suspendDevices() {
        #if os(iOS) && !PXIE_PAD_MINI
        PadDriverAccess.shared.setForeground(false)
        #endif
        #if PXIE_NATIVE_DESK && os(macOS)
        FleetNative.coordinator.suspend()
        fleet.forgetIdle()
        fleet.stopAll()
        #endif
        liveActive?.requestStop()
        bufferCapture?.requestStop()
        #if PXIE_NATIVE_DESK
        stopSquare()
        #endif
        guard watchToken != nil else { return }
        devicesSleeping = true
        deviceDebounce?.cancel()
        deviceDebounce = nil
        invalidateDeviceProof()
    }

    func scheduleInventory(woke: Bool = false) {
        guard let watch=watchToken else {return}
        if woke {
            // Wake and foreground notifications can arrive in either order.
            devicesSleeping = false
            invalidateDeviceProof()
        }
        guard !devicesSleeping, devices.automatic || devices.observation.state.linked else { return }
        deviceDebounce?.cancel()
        deviceDebounce = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: 240_000_000) } catch { return }
            guard let self, !Task.isCancelled, self.watchToken == watch else { return }
            self.deviceDebounce = nil
            // An arrival during a slow handshake must still be processed
            // if the app has no foreground polling timer.
            if self.deviceRead != nil {
                self.checkAfterDeviceRead=true
                return
            }
            await self.refreshDevices()
        }
    }

    func setAutomatic(_ enabled: Bool, preferences: UserDefaults = .standard) {
        guard !locked else { return }
        preferences.set(enabled, forKey: Self.autoConnectKey)
        devices.automatic = enabled
        if enabled { rescanDevices() }
        else { disconnectDevices() }
    }

    func cancelDeviceRead() {
        if readingTables { stopTablePreview() }
        requestedScan?.cancel()
        requestedScan = nil
        deviceRead?.cancel()
        if let token=deviceReadToken {retiredDeviceEntries.formUnion(token.rejected)}
        deviceRead = nil
        deviceReadToken = nil
        checkAfterDeviceRead=false
        if devices.scanning { devices.scanning = false }
    }

    func disconnectDevices() {
        guard !locked else { return }
        clearDriverInfo()
        cancelDeviceRead()
        deviceDebounce?.cancel()
        deviceDebounce = nil
        verifyAfterWake = false
        hardware = nil
        devices.observation = DeskObservation(.paused)
        devices.heldPlan=nil
        devices.checkedAt = nil
        devices.clearSetup()
        sdDisconnected = false
        confirmSingle = false
        request.monitorCache = false
    }

    func rescanDevices() {
        guard !locked, !devices.scanning, requestedScan == nil else { return }
        requestedScan = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            self.requestedScan = nil
            // An explicit scan supersedes an in-flight passive poll.
            self.cancelDeviceRead()
            await self.refreshDevices(force: true)
        }
    }

    func refreshDevices(force: Bool = false, using override: DeskDiscovery? = nil) async {
        guard !Task.isCancelled, !locked, !devicesSleeping, deviceRead == nil, !readingTables else { return }
        #if PXIE_NATIVE_DESK && os(macOS)
        guard !fleet.usingHardware,!scopeGroup.anyRunning else {return}
        // The legacy link and group inventory both check the same service.
        // The reverse ordering is handled by DeskScopeGroup.discover.
        if fleet.scanning || scopeGroup.resolvingLaunch {
            scheduleInventory()
            return
        }
        #endif
        #if PXIE_NATIVE_DESK
        guard squareLease==nil else {return}
        #endif
        let previous = devices.observation
        guard force || devices.automatic || previous.state.linked else { return }
        let token = DeskDeviceRead()
        let automatic = devices.automatic
        let source = override ?? discovery
        let revalidate = verifyAfterWake
        let retired = retiredDeviceEntries
        let task = Task.detached(priority: force ? .userInitiated : .utility) {
            source.read(previous: previous, force: force, automatic: automatic, revalidate: revalidate,
                        retired:retired,scan:token)
        }
        deviceReadToken = token
        deviceRead = task
        if force || previous.state == .idle { devices.scanning = true }
        let result = await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
        guard token === deviceReadToken else { return }
        let followUp=checkAfterDeviceRead
        checkAfterDeviceRead=false
        deviceReadToken = nil
        deviceRead = nil
        if devices.scanning { devices.scanning = false }
        guard !Task.isCancelled, !task.isCancelled, !locked else { return }
        verifyAfterWake = false
        // A notification can arrive after the worker's last registry
        // snapshot, including on a first connection with no old binding.
        let revoked=token.rejected
        if !revoked.isEmpty {
            retiredDeviceEntries.formUnion(revoked)
            clearDriverInfo()
            applyDeviceRead(.init(automatic ? .interrupted:.paused),explicit:true)
            scheduleInventory()
            return
        }
        defer {if followUp {scheduleInventory()}}
        if result.binding != nil { retiredDeviceEntries.removeAll() }
        if previous.binding != result.binding || previous.state != result.state { clearDriverInfo() }
        let launch = devices.followStartup && canShowStartupLive && result.status?.cards.isEmpty == false
        if devices.displaying && result.status?.cards.isEmpty == false { devices.followStartup = false }
        applyDeviceRead(result, explicit: force || revalidate)
        #if PXIE_NATIVE_DESK && os(macOS)
        clearResolvedDriverRequest()
        #endif
        updateDriverInfo(result,using:source,refresh:force || revalidate)
        await previewSD200Tables(using:source)
        #if PXIE_NATIVE_DESK && os(macOS)
        if !Task.isCancelled { finishDriverUpgrade(result) }
        #endif
        guard launch, !Task.isCancelled, !locked, !waitingForDevice, canShowStartupLive,
              devices.observation == result else { return }
        #if PXIE_NATIVE_DESK && os(macOS)
        let autoStart=override==nil && !force && !revalidate && previous.state == .idle
        if fleetPreferred,let cards=result.status?.cards {
            // Use the same one-shot handoff as the trigger switch. The
            // workspace can cancel it while discovery or setup is pending.
            let fresh=autoStart && !fleet.busy && fleet.groups.count==1 &&
                fleet.selected.members.isEmpty && fleet.selected.buffer==nil
            if cards.map(\.port)==[2,3] {liveCard="AB"}
            openGroupStream(automatic:fresh)
            return
        }
        #endif
        presentLive()
        guard showingLive,result.status?.cards.map(\.port)==[2,3] else {return}
        liveCard="AB"
        #if PXIE_NATIVE_DESK && os(macOS)
        // Consume followStartup once. A rescan, wake or stop must never rearm.
        if autoStart,recoveryAllowed,!showingFleet,!fleet.usingHardware,
           result.trusted==hardware {
            if liveTarget?.liveAvailable(card:"AB",rate:liveRate)==true {startLive()}
            else if let plan=liveSetup,plan.supportsPassive {prepareLive(plan)}
        }
        #endif
    }

    #if PXIE_NATIVE_DESK && os(macOS)
    // Decide once before discovery and before SwiftUI mounts any view.
    // Reopening a window never replays a launch or creates an extra arm.
    func beginNativeWorkspace(arguments:[String]) {
        let trigger=arguments.first=="desk-trigger" || arguments.first=="desk-live-bus"
        beginDeviceWorkspace(live:!trigger)
        if trigger {enterHardwareCanvas()}
    }
    #endif

    private var canShowStartupLive:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        guard !hardwareCanvas,!showingFleet else {return false}
        #endif
        return devices.displaying && !devices.bufferMode && devices.automatic && request.source == .device && serial == 1 &&
        playback==nil && !showingLive && liveRecording == nil && !showingStreamMemory && !showingClock
    }

    // Start on a real device source, even while the first inventory is pending.
    func beginDeviceWorkspace(live:Bool) {
        request.source = .device
        devices.displaying = true
        devices.followStartup = live && devices.automatic
        status = L("Device discovery")
    }

    func applyDeviceRead(_ next: DeskObservation, explicit: Bool) {
        let old = devices.observation
        let changed = next.binding != old.binding
        let same = next == old
        if changed || !next.state.linked || old.status?.cards != next.status?.cards {
            if devices.groupDraft != nil {devices.groupDraft=nil}
            if sdDisconnected { sdDisconnected = false }
            if confirmSingle { confirmSingle = false }
        }
        if changed || !next.state.linked { if sdRate != nil {sdRate=nil} }
        if !same { devices.updateDraftBuffer(for:next,changed:changed) }
        if changed && request.monitorCache { request.monitorCache = false }
        if hardware != next.trusted { hardware = next.trusted }
        else if changed && hardware != nil { clearSD200Reports() }
        if !same {
            devices.observation = next
            if changed || devices.current == nil {
                let port = request.card == "B" ? 3 : 2
                devices.selected = next.endpoints.firstIndex { $0.port == port && $0.channels == 2 }
                    ?? next.endpoints.firstIndex { ($0.channels ?? 0) > 0 } ?? 0
            }
        }
        if devices.bufferMode && devices.displaying && !showingLive && !same && devices.preferred == nil {
            selectBufferMethod()
        }
        #if PXIE_NATIVE_DESK
        if changed || next.trusted==nil {stopSquare()} else {resumeSquare()}
        #endif
        if request.monitorCache && !canReadCache { request.monitorCache = false }
        if !same || explicit { devices.checkedAt = Date() }
        // Discovery cannot take over an explicit simulator, file or replay.
        if devices.followStartup, devices.automatic, !next.endpoints.isEmpty,
           serial == 1, request == DeskRequest(), inspector == 0, plot == .time {
            selectSource(.device)
            #if PXIE_NATIVE_DESK && os(macOS)
            if fleetPreferred,next.status?.cards.map(\.port) != [2,3] {openGroupStream();return}
            #endif
            // Only on initial discovery. A later passive poll must respect
            // the input the user selected, even if the other card is next.
            if let status=next.trusted, let target=try? SD200Target(status) {
                let stream=SD200SingleStreams(target,preferred:sdSeconds)
                let choices=stream.actions
                let suggested=stream.hostStep?.card ?? choices.first?.singleCard
                if let name=suggested, choices.allSatisfy({$0.singleCard==name}),
                   let item=status.card(name), let index=devices.list.firstIndex(of:item) {
                    focusDevice(index)
                }
            }
        }
    }

    private func rememberTrace() {
        devices.back = DeskDeviceReturn(page:page.id,request:request,capture:capture,armed:armed,
                                        inspector:inspector,connection:devices.observation)
    }

    func selectSource(_ value: DeskSource) {
        guard !locked else { return }
        if value == .device && !devices.displaying {
            rememberTrace()
        } else if value != .device {
            devices.back = nil
        }
        devices.followStartup = false
        sdDisconnected = false
        confirmSingle = false
        request.source = value
        request.offset = 0
        request.record = 1
        request.raw = false
        request.splitLanes = false
        request.monitorCache = false
        request.demoBus = nil
        request.demoRadio = nil
        request.radioNoise = nil
        capture.mode = .sample
        armed = false
        devices.displaying = value == .device
        if value == .device {
            inspector = 0
            if devices.automatic, devices.observation.state == .idle { rescanDevices() }
            else if devices.observation.state.linked { scheduleInventory() }
        }
    }

    func returnFromDevices() {
        guard !locked else { return }
        devices.followStartup = false
        let previous = devices.back
        devices.back = nil
        devices.bufferMode=false
        devices.displaying = false
        sdDisconnected = false
        confirmSingle = false
        if let previous, previous.page == page.id {
            var restored = previous.request
            if restored.source == .device && (devices.observation != previous.connection || hardware == nil) {
                restored.monitorCache = false
            }
            request = restored
            capture = previous.capture
            armed = previous.armed && restored.source != .device
            inspector = previous.inspector
        } else if serial == 1 {
            selectSource(.simulation)
        }
    }

    func openBuffer() {
        guard !locked else {return}
        #if PXIE_NATIVE_DESK && os(macOS)
        if fleetPreferred && devices.observation.status?.cards.map(\.port) != [2,3] {
            // Buffer is the manual hardware mode of this same instrument.
            enterHardwareCanvas()
            return
        }
        #endif
        let fromLive=showingLive && liveRecording?.replay != true
        if fromLive {
            devices.bufferConnections=devices.liveConnections
            // Live always uses DC, 1 MΩ and zero offset. Never resurrect a
            // prior Buffer relay request when returning from Live.
            devices.edgeA.resetPath()
            devices.edgeB.resetPath()
        }
        let selected = !devices.trigger && devices.displaying && !showingLive ?
            devices.selectedCard.map { DeskBufferReference(card:$0,input:devices.input,rising:nil) }:nil
        let reference = bufferReference ?? selected ?? (showingLive && liveRecording?.replay != true ?
            DeskBufferReference(card: liveCard == "B" ? "B":"A", input:0, rising:nil) : nil)
        bufferReference=nil
        openHardwareSettings()
        devices.bufferMode=true
        selectBufferMethod()
        if let reference { applyBufferReference(reference) }
        #if PXIE_NATIVE_DESK && os(macOS)
        if let hardware,let target=try? SD200Target(hardware),target.passiveLive,
           target.cards.allSatisfy({$0.probe["PassiveTriggerProtocol"]==1}) {
            enterHardwareCanvas()
        }
        #endif
        devices.jump=DeskDeviceJump(place:.overview)
    }

    private func selectBufferMethod() {
        if let target=hardware.flatMap({try? SD200Target($0)}) {
            let menu=SD200Operations.buffer(SD200SingleStreams(target,preferred:sdSeconds).actions,preferred:devices.preferred)
            if let method=menu.options(.finite).first,menu.selected?.group != .finite || devices.preferred != menu.selected {
                selectMethod(method,for:target)
            }
        }
    }

    #if PXIE_NATIVE_DESK && os(macOS)
    /// Keep the main scope and its current trigger mode under the sheet.
    /// The paired front-panel editor still uses the original hardware page.
    func openLiveSettings() {
        guard !locked,!fleet.usingHardware,!scopeGroup.anyRunning else {return}
        if fleetPreferred && devices.observation.status?.cards.map(\.port) != [2,3] {
            scopeGroup.panel = .devices
        } else {
            hardwareCanvas=false
            openHardwareSettings()
        }
    }
    #endif

    func openHardwareSettings() {
        guard !locked else {return}
        #if PXIE_NATIVE_DESK && os(macOS)
        if fleetPreferred && devices.observation.status?.cards.map(\.port) != [2,3] {
            presentFleet()
            return
        }
        #endif
        devices.followStartup=false
        devices.bufferMode=false
        showingLive=false
        showDevices()
        inspector=0
        if devices.selectedCard==nil || devices.trigger,
           let index=devices.list.firstIndex(where:{$0.channels==2 && ($0.port==2 || $0.port==3)}) {
            focusDevice(index)
        }
        devices.jump=DeskDeviceJump(place:.overview)
    }

    func showDevices() {
        guard !locked, !devices.displaying else { return }
        if request.source != .device {
            selectSource(.device)
        } else {
            // An SD200 archive and a driver trace also use the device source.
            // Changing the highlighted module must not change the recording.
            rememberTrace()
            if sdRecording != nil, devices.selectedCard != request.card,
               let i = devices.list.firstIndex(where: {
                   $0.port == (request.card == "A" ? 2:3) && $0.channels == 2
               }) {
                focusDevice(i)
            }
        }
        devices.displaying = true
        inspector = 0
        devices.followStartup = false
        if devices.observation.state.linked { scheduleInventory() }
    }

    func streamPlan(_ target:SD200Target) -> DeskStreamPlan? {
        guard hardware?.cards==target.cards, devices.displaying, request.source == .device,
              devices.observation.trusted == hardware else {return nil}
        return DeskStreamPlan(target,preferred:devices.preferred,single:sdSeconds,duo:devices.pair,bulk:sdRate,
                              importBytes:streamImportBytes(target))
    }

    /// Offer the supported rates directly on the device page, including
    /// when the user is looking at a different duration. B can only follow A.
    func streamRates(_ target:SD200Target,plan:DeskStreamPlan)->SD200SingleStreams.RateChoices? {
        guard !plan.both,target.version>=281,target.frontTests==2,
              devices.selectedCard != nil,!devices.trigger,devices.displaying,
              request.source == .device,hardware?.cards==target.cards,
              devices.observation.trusted==hardware else {return nil}
        let active=SD200Operations(target.actions(seconds:plan.seconds),preferred:devices.preferred)
        guard active.selected == .single else {return nil}
        let choices=[1,4].flatMap { n in
            target.actions(seconds:n).filter {SD200Operation($0) == .single}
        }
        let rates=SD200SingleStreams.RateChoices(choices,preferred:plan.bulk)
        return rates.available.isEmpty ? nil:rates
    }

    func selectStreamRate(_ rate:BulkRate?,for target:SD200Target,plan:DeskStreamPlan,seconds:Int=1) {
        let duration=rate?.seconds ?? seconds
        guard !locked,!waitingForDevice,!devices.scanning,streamPlan(target)==plan,
              let rates=streamRates(target,plan:plan),
              rate.map(rates.available.contains) ?? rates.standard.contains(duration),
              rate != plan.bulk || plan.seconds != duration else {return}
        sdSeconds=duration
        sdRate=rate
    }

    func selectStreamDuration(_ seconds:Int, for target:SD200Target, plan:DeskStreamPlan) {
        guard !locked,!waitingForDevice,!devices.scanning,!devices.trigger,devices.selectedCard != nil,
              seconds != plan.seconds,plan.offers(seconds),streamPlan(target)==plan else {return}
        if plan.both { devices.pair.seconds=seconds }
        else { sdSeconds=seconds }
    }

    // The central input selector and the detailed edge controls edit the same
    // choice. Renewals are immutable and never accept a new trigger source.
    func canConfigureEdge(_ name: String, target: SD200Target) -> Bool {
        guard !locked, name == "A" || name == "B", hardware?.cards == target.cards else {return false}
        if devices.preferred == .sharedInput {
            return name=="A" && target.actions(seconds:sdSeconds).contains(.jointInput)
        }
        guard target.actions(seconds:sdSeconds).contains(.input(name)),
              InputReport.repeatable(target.cards.map(\.probe)) != name else { return false }
        return true
    }

    func chooseEdge(_ name: String, target: SD200Target) {
        guard devices.selectedCard == name, !devices.trigger, (0...1).contains(devices.input),
              canConfigureEdge(name, target:target) else { return }
        if devices.preferred == .sharedInput {
            devices.sharedEdge.input=devices.input
        } else {
            if name == "A" { devices.edgeA.input = devices.input }
            else { devices.edgeB.input = devices.input }
            devices.preferred = .hardware
        }
        inspector = 0
    }

    func focusSharedSource(target:SD200Target) {
        guard devices.preferred == .sharedInput,canConfigureEdge("A",target:target),
              let index=devices.list.firstIndex(of:target.cards[0]) else {return}
        focusDevice(index,input:devices.sharedEdge.input)
    }

    /// Jump to the operation's module without changing the trigger draft,
    /// cable acknowledgement or the driver's sequence.
    func focusOperation(_ menu: SD200Operations) {
        guard !locked, let name=menu.onlyCard, let status=hardware,
              let card=status.card(name), let i=devices.list.firstIndex(of:card) else { return }
        let input = menu.selected == .hardware ? (name == "A" ? devices.edgeA.input:devices.edgeB.input):0
        focusDevice(i,input:input)
    }

    /// Connector inspection leaves the last analog input and trigger draft intact.
    @discardableResult
    func inspectJack(_ selection:DeskSMBSelection)->Bool {
        guard !locked,!waitingForDevice,!devices.scanning,!devices.rechecking,
              selection.current(in:devices) else {return false}
        if devices.selectedJack?.jack==selection.jack && devices.selected==selection.index {return true}
        let i=selection.index
        devices.selected=i
        devices.trigger=false
        devices.input=devices.viewedInputs[i] ?? 0
        devices.auxiliary=selection
        return true
    }

    /// Remember the inspected channel independently on each digitizer.
    /// The slot indices refer to this binding only. A connector preview must
    /// not replace the last analog input with the TRIG row's placeholder 0.
    @discardableResult
    func showModule(_ index: Int, binding: DeskBinding?, endpoint: InstrumentStatus.Card) -> Bool {
        guard !locked, !waitingForDevice, !devices.scanning, !devices.rechecking,
              let binding, binding == devices.observation.binding,
              devices.list.indices.contains(index), devices.list[index] == endpoint else { return false }
        let count = endpoint.channels ?? 0
        guard count == 0 || count == 2 || count == 4 else { return false }
        var selection = devices.viewedInputs[index] ?? 0
        if let status = hardware, devices.observation.trusted == status, let target = try? SD200Target(status),
           let draft = groupEditor(target) {
            // The inferred first choice follows the selected input until
            // pinned. Merely inspecting the controller must not edit it.
            if devices.groupDraft == nil { devices.groupDraft = draft }
            if endpoint.port == 2 && count == 2 { selection = draft.input }
        }
        guard (0..<max(1,count)).contains(selection) else { return false }
        focusDevice(index,input:selection)
        return true
    }

    func focusDevice(_ index: Int, input: Int = 0, trigger: Bool = false) {
        guard !locked, devices.list.indices.contains(index) else { return }
        let item = devices.list[index]
        guard input >= 0, input < max(1, item.channels ?? 0),
              !trigger || item.channels == 2 else { return }
        if !trigger, item.channels == 2 || item.channels == 4 { devices.viewedInputs[index] = input }
        devices.auxiliary=nil
        devices.selected = index
        devices.input = input
        devices.trigger = trigger
        inspector = 0
        if let name = devices.selectedCard { request.card = name }
    }
}

struct DeskBufferReference {
    let card: String
    let input: Int
    let rising: Bool?
    var levelMV: Double? = nil

    func steps(spanMV:Int) -> Int? {
        guard let levelMV,levelMV.isFinite,spanMV>0 else {return nil}
        let steps=(levelMV*2000/Double(spanMV)).rounded()
        return (-500...500).contains(steps) ? Int(steps):nil
    }
}

extension SD200Plan {
    var highImpedanceBuffer:Bool {
        guard case .input=action,let sense else {return false}
        return sense.held.loadMask==0 && !pfi1
    }
}

extension DeskModel {
    func applyBufferReference(_ reference: DeskBufferReference) {
        guard !locked, devices.bufferMode, (0...1).contains(reference.input),
              let index=devices.list.firstIndex(where: { $0.port == (reference.card=="B" ? 3:2) && $0.channels==2 })
        else { return }
        if let hardware, let target=try? SD200Target(hardware) {
            if target.actions(seconds:sdSeconds).contains(.input(reference.card)) {devices.preferred = .hardware}
        }
        focusDevice(index,input:reference.input)
        var pick=reference.card=="B" ? devices.edgeB:devices.edgeA
        pick.input=reference.input
        if let rising=reference.rising {
            pick.rising=rising
            if let row=hardware?.card(reference.card)?.probe,let preset=TomicFrontPreset(snapshot:row),
               let steps=reference.steps(spanMV:preset.range(reference.input)) {pick.setSteps(steps)}
            else if let row=hardware?.card(reference.card)?.probe,row["PassiveTriggerProtocol"]==1,
                    SD200Target.passiveReady(row),let steps=reference.steps(spanMV:1000) {pick.setSteps(steps)}
        }
        if reference.card=="B" {devices.edgeB=pick} else {devices.edgeA=pick}
    }

    var bufferTimingReady: Bool {
        sdProfiles.count==2 && sdProfiles.allSatisfy {
            guard let t=$0.tdc else { return false }
            return t.lowerBound>=60 && t.upperBound<=200 && t.lowerBound<t.upperBound
        }
    }

    // Always resolve the draft against the verified front end and hardware DAC grid.
    func bufferPlan(_ target: SD200Target, menu: SD200Operations) -> SD200Plan? {
        guard devices.bufferMode, devices.displaying, !devices.trigger, !locked, !waitingForDevice,
              !devices.scanning, !devices.rechecking, devices.observation.trusted == hardware,
              hardware?.cards == target.cards, bufferTimingReady, target.version>=224,
              !target.hasLiveHistory || target.canResumeBuffer,
              !target.cards.contains(where:{$0.probe["OscStep"] != nil}),
              let name=devices.selectedCard else { return nil }
        let shared = menu.selected == .sharedInput
        let action: SD200Action = shared ? .jointInput : .input(name)
        guard menu.actions.contains(action), !shared || name=="A",
              let profile=sdProfiles.first(where:{$0.card==name})?.qualified(
                 TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) else { return nil }
        if !shared, InputReport.repeatable(target.cards.map(\.probe))==name {
            guard let old=sdInputs.last, old.card==name, old.canWait || old.canPair, let c=old.choice,
                  devices.bufferConnections.accepts(name,loadMask:c.held.loadMask),
                  old.verified(profile:profile,choice:c,row:target.cards[name=="A" ? 0:1].probe) else {return nil}
            return SD200Plan(target:target,action:action,sense:c,inputDepth:old.depth,inputOrigin:old.origin,
                             inputArm:old.arm+1,inputHoldoff:old.holdoff,inputSeries:old.series)
        }
        let edge = shared ? devices.sharedEdge : (name=="A" ? devices.edgeA : devices.edgeB)
        let draft = shared ? devices.segmentsAB : (name=="A" ? devices.segmentsA : devices.segmentsB)
        let limit = draft.waitLimit(target.version,joint:shared)
        guard let choice=DeskEdgeEstimate(edge,profile:profile)?.choice,
              shared || devices.bufferConnections.accepts(name,loadMask:choice.held.loadMask),
              DeskSegmentBudget(draft,version:target.version,joint:shared) != nil,
              draft.holdoff.fits(draft.depth,deadline:limit,version:target.version) else { return nil }
        if shared {
            let held=devices.pathB.position
            guard let listener=sdProfiles.first(where:{$0.card=="B"})?.qualified(TomicFrontPreset(snapshot:target.cards[1].probe)),
                  held.listenerKey(preset:listener.testPresetField,version:listener.version) != nil,
                  (try? SenseReport.budget(listener,position:held)) != nil else { return nil }
            return SD200Plan(target:target,action:action,sense:choice,position:held,inputDepth:draft.depth,
                             inputOrigin:draft.origin,inputHoldoff:draft.holdoff,inputDeadline:limit)
        }
        let series=draft.renewal == .completed && draft.depth.canRepeatCompleted(target.version)
        let arm=draft.depth.canRenew(target.version) && (series || draft.renewal == .quiet) ? 1:0
        return SD200Plan(target:target,action:action,sense:choice,inputDepth:draft.depth,inputOrigin:draft.origin,
                         inputArm:arm,inputHoldoff:draft.holdoff,inputSeries:series,inputDeadline:limit)
    }
}

struct DeskBufferRequest {
    let rate: RollingRate
    let card: String
    let samples: Int
    static let lengths = [8192, 32768, 65536, 131072, 262144, 524288]

    init?(rate: RollingRate, card: String, samples: Int) {
        guard Self.lengths.contains(samples), ["A","B","AB"].contains(card),
              card != "AB" || rate.pairSelector != nil else {return nil}
        self.rate=rate
        self.card=card
        self.samples=samples
    }

    // Stop on a DMA boundary after the requested span. Keep only complete
    // input pairs in the requested interval. No software decimation.
    var seconds: Double { Double(samples)/rate.samplesPerSecond }

    static func nearest(_ hz: Double, among choices: [RollingRate]) -> RollingRate? {
        // Accept the rounded upper endpoint as printed in MS/s.
        guard hz.isFinite, let low=choices.first, let high=choices.last,
              hz>=low.samplesPerSecond, hz<=ceil(high.samplesPerSecond/10000)*10000 else {return nil}
        return choices.min { abs($0.samplesPerSecond-hz) < abs($1.samplesPerSecond-hz) }
    }
}

/// An expired edge request returns a verified receipt, but no samples.
/// Read the actual trigger from the receipt, not the connector being inspected.
struct DeskBufferTimeout {
    let card:String
    let received,requested,elapsedUS:Int
    let trigger:SenseChoice
    let retry:Bool

    init?(_ target:SD200Target,card:String) {
        let rows=target.cards.map(\.probe)
        guard let n=InputReport.count(rows),n>0,card==(n==1 ? "A":"B") else {return nil}
        let row=rows[n-1],depth=row["InputTarget"] ?? 2
        guard let count=row["InputRecords"],count<depth,let elapsed=row["InputObservedUS"],
              let key=row["InputKey"],let preset=TomicFrontPreset(snapshot:row),
              let choice=SenseChoice(key:key,preset:preset,version:target.version) else {return nil}
        self.card=card
        received=count
        requested=depth
        elapsedUS=elapsed
        trigger=choice
        retry=InputReport.repeatable(rows)==card
    }

    var summary:String {
        L("Trigger timed out on {0} · {1}/{2} segments · no waveform to analyze.",
          card+String(trigger.input),received,requested)
    }
    var detail:String {
        let slope=trigger.rising ? "↑":"↓"
        return L("{0} mV {1} · {2} ms. Check the signal and trigger level.",
                 SenseChoice.millivolts(trigger.levelUV),slope,
                 (Double(elapsedUS)/1000).formatted(.number.precision(.fractionLength(1))))
    }
}

extension DeskModel {
    var bufferTimeout:DeskBufferTimeout? {
        guard devices.displaying,devices.bufferMode,!devices.trigger,
              let name=devices.selectedCard,let hardware,devices.observation.trusted==hardware,
              let target=try? SD200Target(hardware) else {return nil}
        return DeskBufferTimeout(target,card:name)
    }
    var pointCaptureReady: Bool {
        guard showingLive,!locked,!readingTables,!waitingForDevice,continuous==nil,liveRecording?.replay != true,
              !devices.scanning, !devices.rechecking, request.source == .device, devices.observation.trusted == hardware,
              let target=liveTarget else {return false}
        #if PXIE_NATIVE_DESK
        guard squareCompatible(liveCard) else {return false}
        #endif
        return target.liveAvailable(card:liveCard,rate:liveRate)
    }
}
