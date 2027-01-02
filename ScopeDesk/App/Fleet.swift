import Foundation

/// PCI entry IDs alone do not identify a running DriverKit instance. A group
/// stores a binding, never an array index. A replacement needs a fresh selection.
struct FleetBinding: Hashable, Codable, Sendable, Identifiable {
    let switchID: UInt64
    let controller: UInt64
    let port: Int
    let registryID: UInt64
    let serviceID: UInt64
    let bdf: String
    var id: Self { self }
    var label: String { "P\(port)" }
    var entries:[UInt64] {[switchID,controller,registryID,serviceID]}
    func affected(by removed:Set<UInt64>) -> Bool {
        entries.contains {$0 != 0 && removed.contains($0)}
    }
    var valid: Bool {
        guard let bus=UInt8(bdf.prefix(while:{$0 != ":"})),bus != 0,bdf=="\(bus):0:0" else {return false}
        return switchID != 0 && controller != 0 && registryID != 0 && serviceID != 0 &&
        Set([switchID,controller,registryID,serviceID]).count == 4 && (0...255).contains(port) && port != 4 &&
        bdf.utf8.count <= 7
    }
}

/// A table check only. An external option is not inferred from the
/// product number, nor is a populated calibration a license indicator.
struct CableSenseEvidence:Equatable,Sendable,Encodable {
    enum Status:String,Encodable,Sendable {
        case uniformSection,legacyMap,incompleteCalibration,calibrationPresent
    }
    let mapRevision,voltageFieldMask:Int
    let status:Status
    init?(_ p:[String:Int]) {
        guard p["CalReady"]==1,p["CalFailure"]==0,p["CalMatched"]==63,
              p["CalCount"]==0x7000,p["CalRestored"]==1,
              let uniform=p["CalUniform"],(0...63).contains(uniform),uniform & 0x28==0,
              let revision=p["CableMapRevision"],(0...255).contains(revision),
              let mask=p["CableVoltageMask"],(0...3).contains(mask),
              let blank=p["CableSectionUniform"],blank==(uniform>>1)&1,
              uniform & 1==0 || revision==0,
              mask==0 || (blank==0 && (3...254).contains(revision)) else {return nil}
        mapRevision=revision
        voltageFieldMask=mask
        if blank==1 {status = .uniformSection}
        else if !(3...254).contains(revision) {status = .legacyMap}
        else {status = mask==3 ? .calibrationPresent:.incompleteCalibration}
    }
}

/// The configured preset is not the instantaneous impedance while the
/// internal source is routed. Do not present a previous ready state after
/// a partial publication, a stopped client or an unconfirmed restoration.
enum ADCCheckNotice:String,Equatable,Sendable,Encodable {
    case tone, mapping, unconfirmed
    var text:String {
        switch self {
        case .tone:return L("Internal sine test · 50 Ω may be selected. Keep all cables disconnected.")
        case .mapping:return L("Identifying ADC cores. Keep all cables disconnected.")
        case .unconfirmed:return L("ADC settings not confirmed restored. Keep cables disconnected and check this module.")
        }
    }
    init?(_ p:[String:Int]) {
        let tone=p["ToneInFlight"] ?? 0,map=p["ADCMapInFlight"] ?? 0
        if tone != 0 || map != 0 {
            if (1...Int(UInt32.max)).contains(tone),map==0,p["ToneRestored"]==0 {self = .tone}
            else if (1...PXIeADCMapSteps).contains(map),tone==0,
                    (p["LiveRefInFlight"] ?? 0)>0,p["ADCMapRestored"]==0 {self = .mapping}
            else {self = .unconfirmed}
            return
        }
        if ["ToneInFlight","ToneRound","ToneStage","ToneFrames","ToneRestored","ToneOK"].contains(where:{p[$0] != nil}) {
            guard p["ToneInFlight"]==0,p["ToneRestored"]==1,p["ToneOK"]==1,
                  p["ToneStage"]==6,(p["ToneRound"] ?? 0)>0,p["ToneFailure"]==0,
                  p["ToneFIFOFailure"]==0,let n=p["ToneFrames"],
                  (n==PXIeToneFrames || n==PXIeToneFrames*(PXIeACBurstPages+1))
            else {self = .unconfirmed;return}
        }
        if ["ADCMapInFlight","ADCMapOrdinal","ADCMapStage","ADCMapStep","ADCMapRestored","ADCMapOK"].contains(where:{p[$0] != nil}) {
            guard p["ADCMapInFlight"]==0,p["ADCMapRestored"]==1,p["ADCMapOK"]==1,
                  p["ADCMapStage"]==5,(1...PXIeADCMapSteps).contains(p["ADCMapStep"] ?? 0),
                  (p["ADCMapOrdinal"] ?? 0)>0,p["ADCMapFrames"]==PXIeADCMapFrames,
                  p["ADCMapFIFOFailure"]==0,p["ADCMapTrimFailure"]==0,p["ADCMapFailedAt"]==0
            else {self = .unconfirmed;return}
        }
        return nil
    }
}

/// A warning about requested outputs. Never infer an electrical level or
/// report a pin off from the absence of a property or a previous round.
struct PanelOutputNotice:Equatable,Sendable,Encodable {
    enum State:String,Sendable,Encodable {case inUse,unconfirmed}
    let state:State
    let connectors:[String]
    var names:String {connectors.joined(separator:" · ")}
    init?(_ p:[String:Int]) {
        let test=(p["PanelOutputInFlight"] ?? 0) != 0
        let source=p["PanelOutputSource"] ?? 0
        let live=(p["LiveRefInFlight"] ?? 0) != 0
        let route=p["LiveRefIO"] ?? 0
        let requested=route==Int(PXIeLivePilotRoute) || (route & 0xffff0000 == 0x51600000 && route & 0x21e0 != 0)
        let staleTest = !test && ((p["PanelOutputRound"] ?? 0)>0 || source != 0) &&
            (p["PanelOutputInFlight"] != 0 || p["PanelOutputReleased"] != 1 ||
             p["PanelOutputRestored"] != 1 || p["PanelOutputFailure"] != 0)
        let staleLive = requested && !live && (p["LiveRefInFlight"] != 0 ||
            p["LiveRefPinsReleased"] != 1 || p["LiveRefClockAfter"] != 0x10df ||
            p["LiveRefRestored"] != 1 || p["LiveRefFrontReleased"] != 1 ||
            p["LiveRefFailure"] != 0 || p["LiveRefReady"] != 1)
        guard test || staleTest || (live && requested) || staleLive else {return nil}
        var pins=[String]()
        if live && requested || staleLive {
            if route & 0x20e0 != 0 {pins.append(route & 0x10 == 0 ? "PFI 0":"PFI 1")}
            if route & 0x100 != 0 {pins.append("CLK OUT")}
        }
        if test || staleTest {
            if source != 2 && !pins.contains("PFI 1") {pins.append("PFI 1")}
            if source != 1 && !pins.contains("CLK OUT") {pins.append("CLK OUT")}
        }
        connectors=pins
        state=staleLive || staleTest ? .unconfirmed:.inUse
    }
}

/// A failed arm and its cleanup are different facts. Report only a
/// terminal snapshot. The current request may still be replacing it.
struct LiveRefIncident:Equatable,Encodable,Sendable {
    let ordinal,verifiedThrough,stage,control,state:Int
    let completedBeforeStep,frontReleased,pinsReleased,prebiased:Bool
    let dcReturned:Bool?
    let timestampBytes,transfers:Int
    init?(_ p:[String:Int]) {
        func flag(_ name:String)->Bool? {
            guard let n=p["LiveRef"+name],n==0 || n==1 else {return nil}
            return n==1
        }
        guard [16,Int(PXIeLiveRefVersion)].contains(p["LiveRefProtocol"] ?? 0),p["LiveRefFailure"]==1,p["LiveRefReady"]==0,
              p["LiveRefInFlight"]==0,let n=p["LiveRefOrdinal"],(1..<Int(UInt32.max)).contains(n),
              let through=p["LiveRefVerifiedThrough"],(0...n).contains(through),
              let stage=p["LiveRefStage"],let control=p["LiveRefControl"],let state=p["LiveRefState"],
              let front=flag("FrontReleased"),let pins=flag("PinsReleased"),let bias=flag("Prebiased"),
              let dc=flag("DCSet"),let centered=flag("DCReturned"),
              let bytes=p["LiveRefTimestampBytes"],let count=p["LiveRefTransfers"],
              [stage,control,state,bytes,count].allSatisfy({$0>=0}) else {return nil}
        self.ordinal=n;verifiedThrough=through;self.stage=stage;self.control=control;self.state=state
        frontReleased=front;pinsReleased=pins;prebiased=bias
        dcReturned=dc ? centered:nil
        timestampBytes=bytes;transfers=count
        completedBeforeStep=p["LiveRefTest"]==1 && p["LiveRefTestUS"]==0 &&
            stage==2 && control==10 && state==10 && p["LiveRefAt"]==0x201a0 &&
            ((p["LiveRefSeen"] ?? 0)&(1<<10)) != 0 && n==through+1 && bytes==0 && count==0
    }
}

struct FleetDevice: Equatable, Sendable, Identifiable {
    enum State: String, Sendable { case unavailable, cold, partial, ready, fault }
    let id: FleetBinding
    let state: State
    let referenceLocked: Bool
    let canReset: Bool
    let detail: String
    let version: Int
    // The original pair extension can only export on P2 to P3. Do not
    // expose any other backplane route until every participant supports it.
    var routeCapacity: Int = 0
    var front:TomicFrontPreset?
    var liveAvailable=true
    var manualRound:Int?
    var edgeAvailable=false
    var liveRefAvailable=false
    var passiveTrigger=false
    var passiveRate=false
    var extendedTriggerRates=false
    var recordDepths=false
    var recordGroups=false
    // The trigger can be anywhere in a record, in steps of 0.1%.
    var freePosition=false
    /// An older driver has three positions for short records and one for deep ones.
    func accepts(position:Int,deep:Bool)->Bool {
        freePosition || (deep ? position==500:[250,500,750].contains(position))
    }
    // The FPGA rearms its own trigger and streams records meanwhile.
    var recordRing=false
    // It can also stop by itself when every onboard slot holds a record.
    var recordPolicy=false
    // Onboard memory for those records.
    var recordMemory=RecordRing.Memory.mib512
    var passiveSquare=false
    var liveRefPending=false
    var cableSense:CableSenseEvidence?
    var supportsInternalCal=false
    // Only the original 20 MHz setup has a verified transition to the AC
    // source and temporary core DAC mapping. Wide DC checks keep high Z.
    var supportsInternalACFront:Bool {supportsInternalCal && front?.field==PXIeRollingFront}
    var supportsTemperature=false
    var supportsADCBalance=false
    var supportsPanelOutput=false
    var outputNotice:PanelOutputNotice?
    var adcCheckNotice:ADCCheckNotice?
    var liveRefIncident:LiveRefIncident?
    var supportsLiveIO2=false
    var supportsClockCheck=false
    var supportsLiveClock=false
    var supportsOneChannel=false
    // Cold driver capability only. Actual ADC availability also requires
    // the initialized front end, record memory and ring protocols.
    var canChooseHardwareBand=false
    var supportsOneRecord=false
    var supportsSingleLive=false
    var supportsRollingD27=false
    var supportsLiveLoad=false
    var supportsRecordLoad=false
    var supportsQuadReference=false
    var supportsQuadComparator=false
    var supportsLiveBus=false
    var supportsLivePhase=false
    var livePhaseStep=0
    var livePhaseRole=0
    var livePhaseSessionUS=0
    var supportsLivePilot=false
    var supportsStepPilot=false
    var supportsClockDetector=false
    func supports(_ plan:FleetPlan,_ member:FleetPlan.Member) -> Bool {
        if let settings=member.setup,settings.preset != front {return false}
        if let spec=plan.buffer {
            guard routeCapacity>0,let front else {return false}
            if spec.analog {
                if plan.timing == .sharedStart {
                    guard manualRound==1,edgeAvailable,routeCapacity>=plan.members.count,
                          spec.depth?.permitsSharedInput(version:version)==true else {return false}
                    if member.id != plan.source {return true}
                }
                return edgeAvailable && (member.edge ?? .zero).choice(front) != nil
            }
            return manualRound.map {$0==1 || spec.segments==2} ?? false
        }
        return liveAvailable && (member.loadMask==nil || supportsLiveLoad) && (member.rate != .mb370 || supportsRollingD27) && member.rate.firstVersion<=version && member.rate.selector(for:member.liveInput) != nil &&
            (member.liveInput==nil || supportsSingleLive)
    }
    func blocked(_ message: String, reset: Bool = false) -> Self {
        Self(id:id, state:reset ? .fault : .unavailable, referenceLocked:false,
             canReset:reset && canReset, detail:message, version:version,routeCapacity:routeCapacity,
             liveAvailable:false,cableSense:cableSense,outputNotice:outputNotice,adcCheckNotice:adcCheckNotice,
             liveRefIncident:liveRefIncident)
    }

    /// Reject collisions locally. In particular two entries for one slot do
    /// not make a healthy module in another slot unusable.
    static func inventory(_ raw: [Self]) -> [Self] {
        raw.map { item in
            let a = item.id
            guard a.valid else {return item.blocked(item.detail.isEmpty ? "Incomplete driver identity" : item.detail)}
            let matches = raw.filter { other in
                let b = other.id
                return (a.switchID == b.switchID && a.port == b.port) ||
                    a.registryID == b.registryID || a.serviceID == b.serviceID ||
                    (a.registryID != 0 && (a.registryID == b.serviceID || a.serviceID == b.registryID)) ||
                    a.bdf == b.bdf
            }
            return matches.count == 1 ? item : item.blocked("Duplicate slot or PCI identity")
        }.sorted { ($0.id.switchID,$0.id.port,$0.id.registryID) < ($1.id.switchID,$1.id.port,$1.id.registryID) }
    }
}

/// Independent groups run one receiver per member. A common start has exactly
/// one exporter. Its position in a scan or its physical port has no significance.
struct FleetPlan: Identifiable, Equatable, Codable, Sendable {
    enum Timing: String, Codable, Sendable { case independent, sharedStart }
    struct Edge: Equatable, Codable, Sendable {
        var input=0
        var rising=true
        var steps=0
        static let zero=Self()
        var valid:Bool {(0...1).contains(input) && (-100...100).contains(steps)}
        func choice(_ preset:TomicFrontPreset) -> SenseChoice? {
            guard valid else {return nil}
            return SenseChoice.request(rangeMV:preset.range(input),input:input,rising:rising,
                                       steps:steps,preset:preset)
        }
    }
    struct Buffer: Equatable, Codable, Sendable {
        var segments=2
        var analog=false
        var depth:InputDepth? {InputDepth(rawValue:segments)}
        var bytes:Int {
            guard let depth else {return 0}
            // Keep the original DMA pages as well as the audited samples.
            // Reserve headroom for the largest temporary mapping and a read.
            let body=[FullReadLayout.regular,.pair,.segmented].filter {$0.allows(depth)}
                .map {$0.bodyBytes(depth)}.max() ?? 0
            return (40<<20)+body+FullAnalogRecord.bytes*segments
        }
    }
    struct Setup: Equatable, Codable, Sendable {
        let rangeMV:Int
        let bandMHz:Int
        init(_ p:TomicFrontPreset) {rangeMV=p.rangeMV;bandMHz=p.bandMHz}
        var preset:TomicFrontPreset? {
            guard TomicProfile.testRanges.contains(rangeMV),TomicFrontPreset.bands.contains(bandMHz)
            else {return nil}
            return TomicFrontPreset(rangeMV:rangeMV,bandMHz:bandMHz)
        }
    }
    struct Member: Identifiable, Equatable, Codable, Sendable {
        let id: FleetBinding
        var rate: RollingRate = .mb80
        var windowMiB = 32
        var edge:Edge?
        var setup:Setup?
        // nil keeps the original CH 0 + CH 1 payload. One input stays
        // physically identified throughout Live, including a rate change.
        var liveInput:Int?
        var loadMask:Int?
        var impedanceLabel:String {
            switch loadMask {
            case 1:return "CH0 50 Ω · CH1 1 MΩ"
            case 2:return "CH0 1 MΩ · CH1 50 Ω"
            case 3:return "50 Ω"
            default:return "1 MΩ"
            }
        }
        var bytesPerSecond:Double {rate.bytesPerSecond/(liveInput==nil ? 1:2)}
        var historySeconds:Double {Double(windowMiB<<20)/bytesPerSecond}
        // CH 0, CH 1 and a dual stream can have the same rate key and
        // capacity. Only a matching physical input can use this lease.
        func matchesLive(_ memory:RollingMemory)->Bool {
            memory.sampledInput==liveInput && memory.rate==rate && memory.capacity==windowMiB<<20 &&
            memory.companion==nil && memory.stopAfterBytes==nil
        }
        var reservedBytes: Int {
            let n = windowMiB << 20
            return n + (1 << 20) + n / RollingMemory.tile * MemoryLayout<PXIeRollingTile>.stride +
                rate.mappedBytes + 12 * rate.block
        }
    }

    let id: UUID
    var name: String
    var members: [Member]
    var timing: Timing = .independent
    var source: FleetBinding?
    var buffer:Buffer?
    func sameAcquisition(as other:FleetPlan)->Bool {
        if self==other {return true}
        guard buffer==nil,other.buffer==nil,members.count==other.members.count else {return false}
        var copy=self
        for i in members.indices {copy.members[i].windowMiB=other.members[i].windowMiB}
        return copy==other
    }
    var reservedBytes:Int {
        if let buffer {return buffer.bytes*members.count}
        return members.reduce(0) {$0+$1.reservedBytes}
    }
    /// Sustained payload before transport overhead. A finite acquisition
    /// drains on-board memory later and does not have a sustained wire rate.
    var liveBytesPerSecond:Double? {
        buffer==nil ? members.reduce(0) {$0+$1.bytesPerSecond}:nil
    }
    var ordered: [Member] {
        guard let source else {return members}
        return members.filter {$0.id == source} + members.filter {$0.id != source}
    }

    func validate() throws {
        guard !name.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty, name.utf8.count <= 128,
              let first = members.first, members.count <= 255,
              members.allSatisfy({$0.rate.selector(for:$0.liveInput) != nil}),
              members.allSatisfy({$0.loadMask==nil || (buffer==nil && timing == .independent &&
                  (1...3).contains($0.loadMask ?? 0))}),
              members.allSatisfy({$0.liveInput==nil || (buffer==nil && timing == .independent && (0...1).contains($0.liveInput ?? -1))}),
              members.allSatisfy({ $0.id.valid && $0.id.switchID == first.id.switchID &&
                  $0.id.controller == first.id.controller && $0.rate.windowSizes.contains($0.windowMiB) }),
              members.allSatisfy({member in
                  guard let setup=member.setup else {return true}
                  guard let preset=setup.preset else {return false}
                  return buffer != nil || preset.field==PXIeRollingFront
              }),
              Set(members.map(\.id.port)).count == members.count,
              Set(members.flatMap {[$0.id.registryID,$0.id.serviceID]}).count == members.count*2,
              Set(members.map(\.id.bdf)).count == members.count else {
            throw ScopeError("Select distinct modules on one chassis and valid RAM windows")
        }
        if let buffer {
            guard let depth=buffer.depth,buffer.analog || depth.localAllowed(TomicFrontPreset.current),
                  members.allSatisfy({$0.edge?.valid ?? true}),
                  timing == .independent || (buffer.analog && depth.jointLayout != nil &&
                      depth.permitsSharedInput(version:TomicFrontPreset.current) &&
                      members.allSatisfy({$0.id==source || $0.edge==nil}))
            else {throw ScopeError("Unsupported full-speed trigger or segment count")}
        }
        switch timing {
        case .independent:
            guard source == nil else {throw ScopeError("Independent sampling cannot export a trigger")}
        case .sharedStart:
            guard members.count >= 2, members.contains(where:{$0.id == source}),
                  buffer != nil || (first.rate.pairSelector != nil && members.allSatisfy({
                      $0.rate == first.rate && $0.windowMiB == first.windowMiB
                  })) else {throw ScopeError("Choose a trigger source, matching synchronized rates and equal RAM windows")}
        }
    }

    func routeAvailable(in rows:[FleetDevice]) -> Bool {
        guard timing == .sharedStart else {return true}
        let devices=ordered.compactMap {member in rows.first(where:{$0.id==member.id})}
        guard devices.count==members.count else {return false}
        if devices.allSatisfy({$0.routeCapacity>=members.count}) {return true}
        return buffer==nil && rows.count==2 && devices.map(\.id.port)==[2,3] && devices.allSatisfy {$0.routeCapacity==0}
    }
}

/// The coordinator never holds its lock during I/O, stop callbacks or joins.
/// Tokens keep a late completion from releasing a new run on the same port.
/// A retiring binding holds its slot until the receiver has really exited.
final class FleetCoordinator: @unchecked Sendable {
    enum Operation: Sendable, Equatable {
        case initialize, reset, liveReference, sharedReference(FleetBinding,FleetBinding), capture(FleetPlan)
    }
    final class Lease: @unchecked Sendable, Identifiable {
        let id = UUID()
        let operation: Operation
        let devices: [FleetBinding]
        let bytes: Int
        let trigger: UInt64?
        private let lock = NSLock()
        private var stopped = Set<FleetBinding>()
        private var attempted = Set<FleetBinding>()
        private var edited:FleetPlan?
        var windowPlan:FleetPlan? {lock.withLock {edited}}
        fileprivate func resized(_ draft:FleetPlan) {lock.withLock {edited=draft}}
        private var callbacks = [FleetBinding: @Sendable () -> Void]()
        init(_ operation: Operation, _ devices: [FleetBinding], bytes: Int, trigger: UInt64?) {
            self.operation = operation
            self.devices = devices
            self.bytes = bytes
            self.trigger = trigger
        }
        func cancelled(_ device: FleetBinding) -> Bool {
            lock.withLock {stopped.contains(device)}
        }
        func beginTransfer(_ device:FleetBinding) throws {
            try lock.withLock {
                guard devices.contains(device),!stopped.contains(device),attempted.insert(device).inserted
                else {throw ScopeError("Transfer cancelled or already started")}
            }
        }
        func failure(_ error:Error,for device:FleetBinding) -> String? {
            let affected=lock.withLock {attempted.contains(device) && !stopped.contains(device)}
            return affected ? error.scopeDescription:nil
        }
        func onStop(_ device: FleetBinding, _ callback: @escaping @Sendable () -> Void) {
            let pending = lock.withLock {
                if stopped.contains(device) {return true}
                callbacks[device] = callback
                return false
            }
            if pending {callback()}
        }
        func stop(_ device: FleetBinding? = nil) {
            let pending: [@Sendable () -> Void] = lock.withLock {
                if let device, !devices.contains(device) {return []}
                let targets = trigger == nil ? device.map {[$0]} ?? devices : devices
                stopped.formUnion(targets)
                return targets.compactMap {callbacks.removeValue(forKey:$0)}
            }
            for callback in pending {callback()}
        }
        fileprivate func detach() {lock.withLock {callbacks.removeAll()}}
    }

    private let lock = NSLock()
    private var leases = [UUID: Lease]()
    private var resizing=Set<UUID>()
    private var allocation=[UUID:Int]()
    private var allocated:Int {leases.values.reduce(0) {$0+(allocation[$1.id] ?? $1.bytes)}}
    private var released = [UUID:Set<FleetBinding>]()
    private var faults = [FleetBinding:String]()
    // Registry IDs are unique for the life of this process. A late scan
    // cannot restore an authorization that was explicitly terminated.
    private var retired=Set<UInt64>()
    // A maintenance request can be waiting for an inventory check when the
    // Mac sleeps. That request must not acquire a new lease after suspension.
    private var wakeID=UUID()
    var generation:UUID {lock.withLock {wakeID}}
    private var legacy = false
    private let limit: Int
    static var capacity:Int {Int(ProcessInfo.processInfo.physicalMemory / 3)}
    init(limit: Int = FleetCoordinator.capacity) {self.limit = max(0,limit)}

    /// Old paired commands, including their reset and clock paths, still own
    /// the entire rig. New operations only exclude the slots they use.
    func withLegacy<T>(_ work: () throws -> T) throws -> T {
        try lock.withLock {
            guard !legacy && leases.isEmpty else {throw ScopeError("A module operation is active")}
            legacy = true
        }
        defer {lock.withLock {legacy = false}}
        return try work()
    }

    /// Do not wait for a debounced refresh when a registered service exits.
    /// Never hold the coordinator lock while calling a worker's stop hook.
    func retire(_ removed:Set<UInt64>,known:[FleetBinding]) {
        guard !removed.isEmpty else {return}
        let lost:[(Lease,FleetBinding)]=lock.withLock {
            var result=[(Lease,FleetBinding)]()
            func remember(_ id:FleetBinding) {
                for key in id.entries where key != 0 && removed.contains(key) {retired.insert(key)}
            }
            for id in known {remember(id)}
            for lease in leases.values {
                for id in lease.devices where released[lease.id]?.contains(id) != true && id.affected(by:removed) {
                    remember(id)
                    result.append((lease,id))
                }
            }
            return result
        }
        for (lease,id) in lost {lease.stop(id)}
    }
    func suspend() {
        let current=lock.withLock {
            wakeID=UUID()
            return Array(leases.values)
        }
        for lease in current {lease.stop()}
    }

    func reconcile(_ inventory: [FleetDevice]) -> [FleetDevice] {
        let scanned = FleetDevice.inventory(inventory)
        let result: ([FleetDevice], [(Lease,FleetBinding)]) = lock.withLock {
            let current = Set(scanned.map(\.id))
            faults = faults.filter {current.contains($0.key)}
            let rows = scanned.map { item -> FleetDevice in
                if item.id.affected(by:retired) {return item.blocked(L("Driver service disconnected."))}
                guard item.state != .unavailable, let message = faults[item.id] else {return item}
                return item.blocked(message,reset:true)
            }
            var lost = [(Lease,FleetBinding)]()
            for lease in leases.values {
                for id in lease.devices where released[lease.id]?.contains(id) != true {
                    // A running DMA engine can legitimately be busy. Only an
                    // identity change or an explicit hardware failure cancels it.
                    if !current.contains(id) || rows.contains(where:{$0.id == id &&
                        ($0.state == .unavailable || ($0.state == .fault && lease.operation != .reset))}) {
                        lost.append((lease,id))
                    }
                }
            }
            return (rows,lost)
        }
        for (lease,id) in result.1 {lease.stop(id)}
        return result.0
    }

    func begin(_ operation: Operation, on device: FleetBinding? = nil,
               inventory: [FleetDevice],generation:UUID?=nil) throws -> Lease {
        let scanned = FleetDevice.inventory(inventory)
        return try lock.withLock {
            if let generation,generation != wakeID {throw CancellationError()}
            var trigger: UInt64?
            let requested: [FleetBinding]
            var bytes = 0
            guard !legacy else {throw ScopeError("The paired driver is busy")}
            switch operation {
            case .initialize, .reset, .liveReference:
                guard let device else {throw ScopeError("Select one module")}
                requested = [device]
                if operation == .liveReference {bytes=16*1024*1024}
            case .sharedReference(let lead,let follow):
                guard device==nil,lead.valid,follow.valid,lead.switchID==follow.switchID,
                      lead.controller==follow.controller,lead.port != follow.port,
                      lead.registryID != follow.registryID,lead.serviceID != follow.serviceID,lead.bdf != follow.bdf
                else {throw ScopeError("Choose two different modules on the same chassis")}
                requested=[lead,follow]
                trigger=lead.switchID
                bytes=32*1024*1024
            case .capture(let plan):
                try plan.validate()
                guard plan.routeAvailable(in:scanned) else {
                    throw ScopeError("The selected trigger route requires the module-group driver")
                }
                guard device == nil else {throw ScopeError("A group already specifies its members")}
                requested = plan.ordered.map(\.id)
                if plan.timing == .sharedStart {trigger = requested[0].switchID}
                bytes = plan.reservedBytes
                guard !leases.values.contains(where:{
                    if case .capture(let p) = $0.operation {return p.id == plan.id}
                    return false
                }) else {throw ScopeError("This group is already running")}
            }
            for live in leases.values {
                if trigger != nil && trigger == live.trigger {throw ScopeError("PXI_Trig0 is in use on this chassis")}
                guard !live.devices.contains(where:{ old in
                    released[live.id]?.contains(old) != true && requested.contains { new in (old.switchID == new.switchID && old.port == new.port) ||
                        old.registryID == new.registryID || old.serviceID == new.serviceID || old.bdf == new.bdf }
                }) else {throw ScopeError("A selected module is busy")}
            }
            guard bytes <= limit-allocated else {
                throw ScopeError("Reduce the total RAM window for the active groups")
            }
            for id in requested {
                guard id.valid,!id.affected(by:retired),let row = scanned.first(where:{$0.id == id}),row.state != .unavailable else {
                    throw ScopeError("\(id.label) disconnected or replaced. Re-select the module.")
                }
                if operation != .reset, let reason = faults[id] {throw ScopeError(reason)}
                switch operation {
                case .initialize:
                    guard row.state == .cold else {throw ScopeError("\(id.label) is not cold")}
                case .reset:
                    guard row.canReset else {throw ScopeError("\(id.label) cannot be safely reset")}
                case .sharedReference:
                    guard row.state == .ready,row.referenceLocked,row.liveRefAvailable,row.supportsLiveBus,
                          let preset=row.front,requested.allSatisfy({ member in
                              scanned.first(where:{$0.id==member})?.front==preset
                          }) else {throw ScopeError("Both modules need matching inputs and shared trigger support")}
                case .liveReference:
                    guard row.state == .ready, row.referenceLocked, row.liveRefAvailable else {
                        throw ScopeError("\(id.label) needs a live reference receiver and a verified 1 Vpp high-impedance setup")
                    }
                case .capture(let plan):
                    guard row.state == .ready, row.referenceLocked,
                          let member = plan.members.first(where:{$0.id == id}),
                          row.supports(plan,member) else {
                        throw ScopeError("\(id.label) needs preparation and a verified backplane clock")
                    }
                }
            }
            let lease = Lease(operation,requested,bytes:bytes,trigger:trigger)
            leases[lease.id] = lease
            return lease
        }
    }
    /// Change host RAM only, after acquisition has started. Keep the
    /// larger reservation until every allocation and every ring has
    /// committed. Never hold the coordinator during allocation or a copy.
    func resize(_ lease:Lease,member:FleetBinding,rings:[FleetBinding:RollingMemory],size:Int) throws {
        guard case .capture(let initial)=lease.operation,initial.buffer==nil else {throw RollingMemory.invalid}
        let prior=lease.windowPlan ?? initial
        let shared=prior.timing == .sharedStart
        guard !shared || member==prior.source,let target=prior.members.first(where:{$0.id==member}),
              target.rate.windowSizes.contains(size),target.windowMiB != size else {throw RollingMemory.invalid}
        var draft=prior
        for i in draft.members.indices where shared || draft.members[i].id==member {draft.members[i].windowMiB=size}
        try draft.validate()
        let ids=shared ? lease.devices:[member]
        let boards=try ids.map {id -> RollingMemory in
            guard let ring=rings[id],target.matchesLive(ring),ring.progress.retained>0,!ring.stopRequested
            else {throw RollingMemory.invalid}
            return ring
        }
        try lock.withLock {
            guard leases[lease.id]===lease,!resizing.contains(lease.id),(lease.windowPlan ?? initial)==prior,
                  ids.allSatisfy({!lease.cancelled($0) && released[lease.id]?.contains($0) != true}) else {
                throw RollingMemory.invalid
            }
            guard draft.reservedBytes-prior.reservedBytes<=limit-allocated else {
                throw ScopeError("Reduce the total RAM window for the active groups")
            }
            resizing.insert(lease.id)
            allocation[lease.id]=max(prior.reservedBytes,draft.reservedBytes)
        }
        defer {
            lock.withLock {
                resizing.remove(lease.id)
                if leases[lease.id]===lease {allocation[lease.id]=(lease.windowPlan ?? initial).reservedBytes}
            }
        }
        try RollingMemory.resize(boards,capacityMiB:size) {lease.resized(draft)}
    }

    // An independent member can be stopped, inspected and reset while
    // its peers continue acquiring. A synchronized run releases as a unit.
    func releaseMember(_ id:FleetBinding, of lease:Lease, failure:String?=nil) {
        lock.withLock {
            guard leases[lease.id] === lease, case .capture(let plan)=lease.operation,
                  plan.timing == .independent,lease.devices.contains(id),
                  released[lease.id,default:[]].insert(id).inserted else {return}
            if let failure {faults[id]=failure}
        }
    }
    func finish(_ lease: Lease, failures: [FleetBinding:String] = [:]) {
        lock.withLock {
            guard leases[lease.id] === lease else {return}
            for (id,message) in failures where lease.devices.contains(id) &&
                released[lease.id]?.contains(id) != true {faults[id] = message}
            released.removeValue(forKey:lease.id)
            leases.removeValue(forKey:lease.id)
            allocation.removeValue(forKey:lease.id)
            resizing.remove(lease.id)
        }
        lease.detach()
    }
}
