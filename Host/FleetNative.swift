#if PXIE_NATIVE_DESK && os(macOS)
import Foundation
import IOKit

extension Chassis {
    func fleetID(_ card:Endpoint) -> FleetBinding {
        let controller=controllers.count==1 ? controllers.first:nil
        return FleetBinding(switchID:card.switchID ?? 0,controller:controller?.registryID ?? 0,
                            port:card.port ?? -1,registryID:card.registryID,serviceID:card.serviceID ?? 0,bdf:card.bdf)
    }

    /// Inspect just one slot. An unrelated module may be missing, cold, busy,
    /// or reporting a fault. Duplicate identities are never disambiguated by order.
    func fleetEndpoint(_ id:FleetBinding) throws -> Endpoint {
        guard id.valid,id.port != 4,controllers.count==1,let ctrl=controllers.first,
              ctrl.registryID==id.controller,ctrl.switchID==id.switchID,ctrl.port==4,
              ctrl.resourced,ctrl.address != nil,ctrl.bdf != id.bdf,
              let c=cards.first(where:{fleetID($0)==id}),
              cards.filter({$0.port==id.port || $0.registryID==id.registryID ||
                  $0.serviceID==id.serviceID || $0.bdf==id.bdf}).count==1,
              c.chipOK,Transport(c) != nil,let address=c.address,address>0,address&255==0,
              c.probe["ProbeVersion"]==TopazClient.version,c.probe["ChassisPort"]==id.port,
              c.probe["PCICommand"]==0,c.probe["CoreDescriptor"]==0x50489030,
              c.probe["IOPortDescriptor"]==0x02090004,c.probe["DMABase"]==0x2000 else {
            throw ScopeError("\(id.label) driver binding, board identity or PCI resources changed")
        }
        if let protocolID=c.probe["FleetProtocol"] {
            guard protocolID==1,(1...255).contains(c.probe["FleetSlots"] ?? 0) else {throw SD200Plan.changed}
        } else {
            // A v309 paired driver only pinned these two physical ports.
            guard [2,3].contains(id.port) else {throw SD200Plan.changed}
        }
        return c
    }

    func fleetDevices() -> [FleetDevice] {
        cards.map { card in
            let id=fleetID(card),p=card.probe
            let locked=BoardStartup(card).map {$0.adcAligned && $0.referenceSource=="PXI_Clk10"} ?? false
            let reset=FleetNative.resetPermitted(p),notice=PanelOutputNotice(p),check=ADCCheckNotice(p)
            func row(_ state:FleetDevice.State,_ detail:String) -> FleetDevice {
                FleetDevice(id:id,state:state,referenceLocked:locked,
                            canReset:state != .unavailable && reset,
                            detail:detail,version:p["ProbeVersion"] ?? 0,
                            routeCapacity:p["FleetProtocol"]==1 ? p["FleetSlots"] ?? 0:0,
                            liveAvailable:check==nil && notice==nil,outputNotice:notice,adcCheckNotice:check,
                            liveRefIncident:LiveRefIncident(p),
                            supportsSingleLive:p["SingleLiveProtocol"]==Int(PXIeSingleLiveProtocol),
                            supportsRollingD27:p["RateD27"]==1,supportsLiveLoad:p["LiveLoadProtocol"]==1,
                            supportsRecordLoad:p["RoutedLoadProtocol"]==1 && p["LiveLoadProtocol"]==1 &&
                                p["MultiRecordProtocol"]==Int(PXIeRecordRingProtocol) &&
                                p["MultiRecordGroupProtocol"]==Int(PXIeRecordGroupProtocol) && RecordRing.Memory(p) == .mib2048)
            }
            do {_=try fleetEndpoint(id)}
            catch {return row(.unavailable,card.diagnostic ?? error.scopeDescription)}
            if notice?.state == .inUse {return row(.unavailable,"Panel output in use")}
            if notice?.state == .unconfirmed {return row(.fault,FleetNative.failure(p) ?? "Output release unconfirmed")}
            if let check {
                if check == .unconfirmed {return row(.fault,FleetNative.failure(p) ?? "ADC restore unconfirmed")}
                return row(.unavailable,"ADC check in progress")
            }
            if let fault=FleetNative.failure(p) {
                if fault=="RollingFailure = 16",p["RollingStage"]==3,p["RollingErrorAt"]==0x201a0,
                   p["RollingFrames"]==0,let state=p["RollingErrorValue"] {
                    return row(.fault,L("Live stopped before the first frame. Acquisition state {0} (RollingFailure 16).",state))
                }
                return row(.fault,fault)
            }
            if p["ConfigStatus"]==1,p["FPGAProbe"]==1,p["FPGASignature"]==0,p["TopazStage"]==nil,
               !["Recheck","StartStage","AlignStage","SurveyFailure","CalReady","AnalogReady","RollingRound"]
                .contains(where:{p[$0] != nil}) {
                var result=row(.cold,"")
                result.canChooseHardwareBand=result.routeCapacity>0 && OneChannel.supported(p) &&
                    p["OneRecordProtocol"]==Int(PXIeOneRecordProtocol)
                return result
            }
            if locked,FleetNative.prepared(card),SD200Target.passiveReady(p),
               let n=SD200Target.nextRollingRound(p,version:TopazClient.version),n<=65535 {
                var result=row(.ready,"PXI_Clk10 · 1 Vpp · 20 MHz · DC · 1 MΩ")
                result.front=TomicFrontPreset(rangeMV:1000,bandMHz:20)
                result.passiveTrigger=p["PassiveTriggerProtocol"]==1
                result.extendedTriggerRates=p["ExtendedTriggerRateProtocol"]==1
                result.passiveRate=result.passiveTrigger && p["PassiveRateProtocol"]==1
                result.freePosition=p["FreePositionProtocol"]==PXIeFreePositionProtocol
                let memory=RecordRing.Memory(p)
                result.recordRing=result.passiveTrigger && memory != nil &&
                    p["MultiRecordProtocol"]==Int(PXIeRecordRingProtocol)
                if result.recordRing,let memory {result.recordMemory=memory}
                result.recordPolicy=result.recordRing &&
                    p["MultiRecordPolicyProtocol"]==Int(PXIeRecordRingPolicyProtocol)
                result.recordDepths=result.recordPolicy && memory == .mib2048 &&
                    p["MultiRecordDepthProtocol"]==Int(PXIeRecordRingDepthProtocol)
                result.recordGroups=result.recordDepths && p["MultiRecordGroupProtocol"]==Int(PXIeRecordGroupProtocol)
                result.liveRefAvailable=result.passiveTrigger && p["LiveRefProtocol"]==PXIeLiveRefVersion &&
                    (p["LiveRefOrdinal"] ?? 0)<Int(UInt32.max)-1
                result.supportsOneRecord=result.liveRefAvailable && OneChannel.supportsRing(p)
                result.supportsQuadReference=result.supportsOneRecord && p["QuadReferenceProtocol"]==Int(PXIeQuadReferenceProtocol)
                result.passiveSquare=result.liveRefAvailable && SD200Target.passivePFI(p)
                result.liveRefPending=p["LiveRefReady"]==1 && p["LiveRefEpoch"]==(p["RollingRound"] ?? 0)
                result.supportsLiveIO2=result.liveRefAvailable && p["LiveIOProtocol"]==2
                result.supportsLiveBus=result.liveRefAvailable && LiveRefSettings.automaticBus(p)
                return result
            }
            if locked,FleetNative.prepared(card),p["CalReady"]==1,p["CalMatched"]==63,p["CalRestored"]==1,
               TomicTrimReport.published(p),AnalogTest.front.qualified(p,index:0),
               let preset=TomicFrontPreset(snapshot:p),!preset.split,
               !p.keys.contains(where:{key in
                   ["Record","Ring","Stream","PFI1","Cross","Depth","Joint","Fast",
                    "Edge","Sense","Tick","Launch","Comparator","Gate","Listen","Burst"].contains(where:key.hasPrefix)
               }) {
                let readyForInput = !p.keys.contains(where:{$0.hasPrefix("Input") || $0.hasPrefix("Manual")})
                let previousLive = p.keys.contains {$0.hasPrefix("Rolling")}
                let rolling=SD200Target.nextRollingRound(p,version:TopazClient.version)
                let live=readyForInput && (rolling ?? 65536)<=65535
                var local:Int?
                let refPending=p["LiveRefReady"]==1 && p["LiveRefEpoch"]==(p["RollingRound"] ?? 0)
                if !previousLive && !refPending {
                    if readyForInput {local=1}
                    else if p["ManualSource"]==1,p["ManualReceiver"]==0x3c076,
                            p["InputTarget"]==nil,p["InputReady"]==1,p["InputPhase"]==4,
                            p["InputRestored"]==1,p["InputRetained"]==0,p["InputRecords"]==2,
                            let last=p["ManualRound"],(1..<PXIeFullPasses).contains(last) {local=last+1}
                }
                let edge=readyForInput && !refPending && (!previousLive || live)
                let details="PXI_Clk10 · \(preset.rangeMV) mVpp · \(preset.bandMHz) MHz"
                var result=row(.ready,details+" · DC · 1 MΩ")
                result.front=preset
                result.cableSense=CableSenseEvidence(p)
                // A wider filter must match the prepared front, before any rolling capture.
                let wide=p["LiveBandProtocol"]==1 && preset.rangeMV==1000 &&
                    [175,300].contains(preset.bandMHz) && !previousLive && readyForInput
                let refFront=(live && preset.field==PXIeRollingFront) || wide
                result.supportsLiveIO2=p["LiveIOProtocol"]==2 && refFront
                result.freePosition=p["FreePositionProtocol"]==PXIeFreePositionProtocol
                result.supportsLiveBus=result.supportsLiveIO2 && p["LiveBusProtocol"]==Int(PXIeLiveBusProtocol)
                let standard=p["VolatileCalProtocol"]==1 && preset.field==PXIeRollingFront
                result.supportsInternalCal=standard || (wide && p["VolatileCalProtocol"]==1 &&
                    p["VolatileBandCalProtocol"]==1)
                result.supportsADCBalance=standard && !refPending && ADCBalance.supported(p)
                result.supportsTemperature=standard && p["TemperatureProtocol"]==1 &&
                    (0..<Int(UInt32.max)).contains(p["TemperatureRound"] ?? 0)
                result.supportsPanelOutput=live && preset.field==PXIeRollingFront && p["PanelOutputProtocol"]==Int(PXIePanelVersion) &&
                    (0..<Int(UInt32.max)).contains(p["PanelOutputRound"] ?? 0) &&
                    (p["LiveRefInFlight"] ?? 0)==0 && (p["LiveRefVerifiedThrough"] ?? 0)==(p["LiveRefOrdinal"] ?? 0)
                result.supportsLivePhase=result.supportsLiveBus && p["LivePhaseProtocol"]==Int(PXIeLivePhaseVersion) &&
                    (p["LivePhaseFailure"] ?? 0)==0
                result.livePhaseStep=p["LivePhaseActive"]==1 ? (p["LivePhaseStep"] ?? -1):0
                result.livePhaseRole=p["LivePhaseRole"] ?? 0
                result.livePhaseSessionUS=p["LivePhaseSessionUS"] ?? 0
                result.supportsLivePilot=result.supportsLivePhase && p["LivePilotProtocol"]==PXIeLivePilotProtocol
                result.supportsClockDetector=result.supportsLivePilot && p["SyncPulseProtocol"]==Int(PXIeSyncPulseVersion)
                result.supportsStepPilot=result.supportsLivePilot && p["LiveStepPilotProtocol"]==PXIeLiveStepPilotProtocol
                result.supportsClockCheck=result.livePhaseStep==0 && p["ClockInputProtocol"]==2 && preset.field==PXIeRollingFront
                result.supportsLiveClock=result.supportsClockCheck && p["LiveClockProtocol"]==2
                result.supportsOneChannel=refFront && result.livePhaseStep==0 && OneChannel.supported(p)
                result.supportsOneRecord=refFront && result.livePhaseStep==0 && OneChannel.supportsRing(p)
                result.supportsQuadComparator=result.supportsOneChannel && preset.field==PXIeRollingFront &&
                    p["OneStepProtocol"]==Int(PXIeOneStepProtocol)
                result.supportsQuadReference=result.supportsOneRecord && p["QuadReferenceProtocol"]==Int(PXIeQuadReferenceProtocol)
                if result.supportsOneRecord || result.supportsRecordLoad {result.recordMemory = .mib2048}
                result.liveAvailable=live && result.livePhaseStep==0
                result.manualRound=local
                result.edgeAvailable=edge
                result.extendedTriggerRates=p["ExtendedTriggerRateProtocol"]==1
                result.passiveRate=refFront && p["PreparedRateProtocol"]==1
                result.liveRefPending=refPending
                result.liveRefAvailable=refFront && p["LiveRefProtocol"]==PXIeLiveRefVersion && p["FleetProtocol"]==1 &&
                    (p["LiveRefOrdinal"] ?? 0)<Int(UInt32.max)-1
                // A self-tested front can drive the same rolling counter. Only
                // passive initialization permits an idle lease with REF pending.
                result.passiveSquare=result.liveAvailable && result.liveRefAvailable &&
                    preset.field==PXIeRollingFront && !refPending && SD200Target.passivePFI(p)
                if live || result.liveRefAvailable || (result.routeCapacity>0 && (local != nil || edge)) {return result}
            }
            return row(.partial,"Check the current acquisition or reset this module")
        }
    }

    func verifyGroup(_ ids:[FleetBinding]) throws {
        guard ids.count>=2,Set(ids).count==ids.count,controllers.count==1,
              cards.allSatisfy({$0.channels==2 && $0.revision==0}) else {throw SD200Plan.changed}
        let selected=try ids.map {try fleetEndpoint($0)}
        let legacy=cards.map(\.port)==[2,3] && ids.map(\.port)==[2,3] &&
            selected.allSatisfy {$0.probe["FleetProtocol"]==nil}
        guard legacy || selected.allSatisfy({$0.probe["FleetProtocol"]==1 &&
                ($0.probe["FleetSlots"] ?? 0)>=ids.count}),
              selected.allSatisfy({BoardStartup($0)?.referenceSource=="PXI_Clk10" &&
                                   BoardStartup($0)?.adcAligned==true}) else {
            throw ScopeError("This trigger route requires the module-group driver and locked PXI_Clk10")
        }
        try verifyBackplaneInventory()
    }
}

enum FleetNative {
    static let coordinator=FleetCoordinator()
    static let legacy=FleetLegacyAccess()

    /// Only a stopped group can be discarded. The driver independently
    /// checks exclusive ownership, no retained mapping and PCI command 0.
    static func resetPermitted(_ p:[String:Int]) -> Bool {
        guard p["UpgradeProtocol"]==1,p["PCICommand"]==0,(p["PanelOutputInFlight"] ?? 0)==0,(p["LiveRefInFlight"] ?? 0)==0,
              (p["ToneInFlight"] ?? 0)==0,(p["ADCMapInFlight"] ?? 0)==0,
              !p.contains(where:{$0.key.hasSuffix("Retained") && $0.value != 0}) else {return false}
        guard p["FleetJoint"] != nil || p.keys.contains(where:{$0.hasPrefix("Joint")}) else {return true}
        guard p["FleetProtocol"]==1,p["FleetJoint"]==1,p["JointRetained"]==0 else {return false}
        if p["JointPhase"]==4 {return p["JointRestored"]==1 && (p["FleetReadbackExit"] ?? 0)==0}
        guard p["JointControl"]==0,p["JointEventFailure"]==0 else {return false}
        switch (p["JointPhase"],p["FleetReadbackExit"]) {
        case (2,1),(3,1):return p["JointRestored"]==1 && p["JointFailure"]==0 && p["JointReadFailure"]==0
        case (5,2):
            return p["JointFailure"]==4 && p["JointReadFailure"]==2 && p["JointRestored"]==0 &&
                p["JointLinkAt"]==0x21030 && p["JointLinkStage"]==13 && p["JointLinkFailure"]==28 &&
                p["JointLinkMasterUS"]==0 && p["JointLinkFlags"]==0xc0 && p["JointWaveFlags"]==0x481
        default:return false
        }
    }

    // Diagnostics only, after discarding the failed ring. The caller pins
    // both scans to the same service by holding the slot reservation.
    static func rollingTimeout(_ old:[String:Int],_ p:[String:Int],selector:UInt64) -> String? {
        guard let method=Int(exactly:selector),PXIeRollingDivisor(selector)>0,
              let prior=old["RollingRound"] ?? (old["RollingMethod"]==nil ? 0:nil),
              (0..<65535).contains(prior),p["RollingRound"]==prior+1,
              p["RollingPrevious"]==(old["RollingStop"] ?? 0),
              p["RollingMethod"]==method,p["RollingReady"]==0,
              p["RollingStage"]==5,p["RollingFailure"]==7,p["RollingIssue"]==0,
              p["PCICommand"]==0,p["RollingRetained"]==0,p["RollingRestored"]==1,p["RollingReturned"]==1,
              let frames=p["RollingFrames"],(0...Int(PXIeRollingMaxFrames)).contains(frames),
              let peak=p["RollingHighWater"],(0...min(frames,PXIeBulkSlots)).contains(peak),
              let pending=p["RollingPacePending"],(0...peak).contains(pending),
              let us=p["RollingPaceGapUS"],us>=Int(PXIeRollingWindowUS(selector)) else {return nil}
        return L("Live went {0} ms without a transfer. {1} of {2} buffers were unacknowledged. Reset and initialize this module.",us/1000,pending,PXIeBulkSlots)
    }

    static func failure(_ p:[String:Int]) -> String? {
        let fields=p.keys.filter {($0.hasSuffix("Failure") || $0.hasSuffix("Retained")) && p[$0] != 0}
        return fields.sorted().first.map {"\($0) = \(p[$0] ?? -1)"}
    }

    static func prepared(_ c:Endpoint) -> Bool {
        let p=c.probe
        return BoardStartup(c)?.adcAligned==true && p["Recheck"]==2 && p["RecheckRestored"]==1 &&
            p["PatternMatched"]==1 && p["PatternCount"]==96 && p["PatternFailure"]==0 &&
            p["PatternRestored"]==1 && DMAMapping.published(p) && DMALink.published(p,wide:true) &&
            DMAStamp.published(p) && failure(p)==nil
    }

    static func inventory() throws -> [FleetDevice] {
        coordinator.reconcile(try Chassis.scan().fleetDevices())
    }

    static func initialize(_ id:FleetBinding,preset:TomicFrontPreset,generation:UUID,passive:Bool=false,progress:(String)->Void) throws {
        try SD200Plan.checkedHost()
        guard !preset.split,TomicFrontPreset(rangeMV:preset.rangeMV,bandMHz:preset.bandMHz)==preset else {
            throw StreamFrontPlan.invalid
        }
        let lease=try coordinator.begin(.initialize,on:id,inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failure=[FleetBinding:String]()
        defer {coordinator.finish(lease,failures:failure)}
        let reservation=try FleetReservation([id],shared:false)
        defer {withExtendedLifetime(reservation) {}}
        let program=try NativePrepare.checkProgram()
        let role=TopazClient(module:id)
        let initial=try role.target(Chassis.scan())
        guard !passive || (SD200Target.supportsPassive(initial.probe) && preset.field==PXIeRollingFront),
              initial.probe["FleetProtocol"]==1 || preset.field==PXIeRollingFront else {throw SD200Plan.changed}
        let identity=TopazClient.id(initial)
        var started=false
        do {
            for step in NativePrepare.Step.allCases {
                progress(step.title)
                let before=try Chassis.scan()
                let prior=try role.target(before,cold:step == .load || step == .access)
                guard !lease.cancelled(id),try Chassis.driverBinding(id.registryID)==id.serviceID,
                      self.failure(prior.probe)==nil else {throw SD200Plan.changed}
                if step == .load {
                    QuadCalibrationCache.shared.invalidate(id)
                    started=true
                }
                let accepted=try NativePrepare.perform(.init(role:role,step:step),id:identity,
                    before:before,program:program) {_,_ in}
                let after=try role.target(Chassis.scan(),cold:false)
                guard accepted, self.failure(after.probe)==nil,
                      (step == .access) == (prior.probe == after.probe) else {
                    throw ScopeError("\(id.label) failed \(step.title)")
                }
            }
            progress("Calibration EEPROM")
            guard !lease.cancelled(id),try role.calibration(confirmation:identity).verified else {
                throw StreamFrontPlan.invalid
            }
            progress("ADC gain, offset and phase")
            try role.initializeModuleFront(lease,preset:preset,passive:passive,progress:progress)
            guard try Chassis.scan().fleetDevices().contains(where:{$0.id==id && $0.state == .ready && $0.front==preset})
                else {throw StreamFrontPlan.invalid}
        } catch {
            if started {failure[id]=error.scopeDescription}
            throw error
        }
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
/// A finite group keeps successful members if an independent receiver
/// reaches its deadline. The driver's page handshake is never interrupted.
final class FleetBufferRun:@unchecked Sendable {
    let plan:FleetPlan
    private let lock=NSLock()
    private var entered=false
    private var cancelled=Set<FleetBinding>()
    private var active:FleetCoordinator.Lease?
    private var tracks=[FleetBinding:FleetBuffer.Track]()
    private var issues=[FleetBinding:String]()
    private var progress=[FleetBinding:Double]()
    var failures:[FleetBinding:String] {lock.withLock {issues}}
    var finished:Set<FleetBinding> {lock.withLock {Set(tracks.keys).union(issues.keys)}}
    var fractions:[FleetBinding:Double] {lock.withLock {progress}}
    var memories:[FleetBinding:RollingMemory] {[:]}
    init(_ plan:FleetPlan) throws {
        try plan.validate()
        guard plan.buffer != nil else {throw FleetBuffer.Witness.invalid}
        try StreamMemory.require(plan.reservedBytes)
        self.plan=plan
    }
    func stop(_ id:FleetBinding?=nil) {
        let lease=lock.withLock { () -> FleetCoordinator.Lease? in
            if let id {cancelled.insert(id)} else {cancelled.formUnion(plan.members.map(\.id))}
            return active
        }
        lease?.stop(id)
    }
    func run() throws -> FleetBuffer {
        try SD200Plan.checkedHost()
        try lock.withLock {
            guard !entered else {throw SD200Plan.changed}
            entered=true
        }
        let coordinator=FleetNative.coordinator
        let lease=try coordinator.begin(.capture(plan),inventory:Chassis.scan().fleetDevices())
        var faults=[FleetBinding:String]()
        defer {
            lock.withLock {active=nil}
            coordinator.finish(lease,failures:faults)
        }
        let pending=lock.withLock {active=lease;return cancelled}
        for id in pending {lease.stop(id)}
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                           reason:"ScopeDesk full-rate group")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        if plan.timing == .sharedStart {
            let ownership=try FleetReservation(lease.devices,shared:true)
            var began=false
            let buffer:FleetBuffer?
            do {
                buffer=try withExtendedLifetime(ownership) {
                    try TopazClient.moduleJointBuffer(lease,progress:{id,step,count in
                        lock.withLock {progress[id]=Double(step)/Double(count)}
                    },began:{began=true})
                }
            } catch {
                if began {
                    for id in lease.devices {faults[id]=error.scopeDescription}
                    lock.withLock {issues=faults}
                }
                throw error
            }
            try SD200Plan.checkedHost()
            guard let buffer else {throw ScopeError(L("No trigger before the deadline."))}
            return buffer
        }
        let workers=DispatchGroup()
        for id in lease.devices {
            workers.enter()
            Thread.detachNewThread { [self] in
                defer {workers.leave()}
                Thread.current.qualityOfService = .userInitiated
                autoreleasepool {self.receive(id,lease:lease)}
            }
        }
        workers.wait()
        try SD200Plan.checkedHost()
        let result=lock.withLock {lease.devices.compactMap {tracks[$0]}}
        guard !result.isEmpty else {
            throw ScopeError(lease.devices.compactMap {id in failures[id].map {id.label+" · "+$0}}.joined(separator:"\n"))
        }
        return try FleetBuffer(plan:plan,tracks:result)
    }

    private func receive(_ id:FleetBinding,lease:FleetCoordinator.Lease) {
        var began=false
        var fault:String?
        defer {FleetNative.coordinator.releaseMember(id,of:lease,failure:fault)}
        do {
            let ownership=try FleetReservation([id],shared:false)
            let value=try withExtendedLifetime(ownership) {
                try TopazClient(module:id).moduleBuffer(lease,progress:{step,count in
                    lock.withLock {progress[id]=Double(step)/Double(count)}
                },began:{began=true})
            }
            lock.withLock {
                if let value {tracks[id]=value}
                else {issues[id]=L("No trigger before the deadline.")}
            }
        } catch {
            if began {fault=error.scopeDescription}
            lock.withLock {issues[id]=error.scopeDescription}
        }
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
extension FleetNative {
    static func reset(_ id:FleetBinding,generation:UUID) throws -> FleetBinding {
        try SD200Plan.checkedHost()
        let lease=try coordinator.begin(.reset,on:id,inventory:Chassis.scan().fleetDevices(),generation:generation)
        defer {coordinator.finish(lease)}
        let reservation=try FleetReservation([id],shared:false)
        defer {withExtendedLifetime(reservation) {}}
        try TopazClient(module:id).retireModule(lease)
        QuadCalibrationCache.shared.invalidate(id)
        let deadline=DispatchTime.now()+DispatchTimeInterval.seconds(8)
        while DispatchTime.now()<deadline {
            Thread.sleep(forTimeInterval:0.2)
            let scan=try Chassis.scan()
            guard let card=scan.cards.first(where:{$0.registryID==id.registryID}),
                  card.port==id.port,card.bdf==id.bdf,card.switchID==id.switchID,
                  scan.controllers.map(\.registryID)==[id.controller] else {
                throw ScopeError("\(id.label) was removed during reset")
            }
            let replacement=scan.fleetID(card)
            guard replacement.valid,replacement.serviceID != id.serviceID else {continue}
            let fresh=TopazClient(module:replacement)
            let access=try fresh.linkState(scan)
            guard access.authorized,access.registryID==TopazClient.id(card),!access.consumed,
                  try fresh.target(scan)==card else {throw ScopeError("The new module binding is not cold")}
            return replacement
        }
        throw ScopeError("The previous driver was retired. Waiting for a new binding on \(id.label).")
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
/// The driver only arbitrates an individual service. A backplane exporter
/// also needs ownership across separate signed host processes.
final class FleetReservation {
    private let handles:[Int32]
    private static func directory() throws -> URL {
        let fm=FileManager.default
        return try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
            .appendingPathComponent("PXIeHost/GroupLocks",isDirectory:true)
    }
    convenience init(_ ids:[FleetBinding],shared:Bool) throws {
        try self.init(ids,shared:shared,directory:Self.directory())
    }
    static func legacy() throws -> FleetReservation {
        try FleetReservation([],shared:false,directory:directory(),legacy:true)
    }

    init(_ ids:[FleetBinding],shared:Bool,directory dir:URL,legacy:Bool=false) throws {
        let fm=FileManager.default
        if legacy {
            guard ids.isEmpty,!shared else {throw SD200Plan.changed}
        } else {
            guard let first=ids.first,ids.allSatisfy({$0.valid && $0.switchID==first.switchID &&
                $0.controller==first.controller}),Set(ids.map(\.port)).count==ids.count,
                !shared || ids.count>1 else {throw SD200Plan.changed}
        }
        try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        guard dir.resolvingSymlinksInPath().standardizedFileURL.path==dir.standardizedFileURL.path else {
            throw SD200Plan.changed
        }
        var keys=ids.map {"slot-\($0.switchID)-\($0.port)"}
        if shared,let first=ids.first {keys.append("trigger-\(first.switchID)-0")}
        // A paired user client cannot express ownership of an individual
        // port. Give it the whole system, excluding all module operations.
        // Acquire the common gate first and never wait holding a subset.
        var pending=[Int32]()
        defer {for fd in pending.reversed() {Darwin.close(fd)}}
        for key in ["paired-access"]+keys.sorted() {
            let mode = key=="paired-access" && !legacy ? O_SHLOCK:O_EXLOCK
            let fd=Darwin.open(dir.appendingPathComponent(key).path,
                               O_RDWR|O_CREAT|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC|mode,0o600)
            guard fd>=0 else {
                if errno==EWOULDBLOCK {
                    throw ScopeError(L("Another process is using this chassis, slot or trigger line."))
                }
                throw ScopeError(L("Cannot reserve the selected device. Check the group lock directory."))
            }
            pending.append(fd)
            var st=stat()
            guard fstat(fd,&st)==0,st.st_mode&S_IFMT==S_IFREG,st.st_uid==getuid(),st.st_nlink==1 else {
                throw SD200Plan.changed
            }
        }
        handles=pending
        pending=[]
    }
    deinit {for fd in handles.reversed() {Darwin.close(fd)}}
}

/// The legacy CLI can enter the native adapter recursively. Acquire the
/// interprocess gate at the first service open, keep it across handoffs,
/// and release it when the outer operation returns. Replay needs no lock.
final class FleetLegacyAccess:@unchecked Sendable {
    private let lock=NSLock()
    private var depth=0
    private var claim:FleetReservation?
    private let acquire:()throws->FleetReservation
    init(acquire:@escaping ()throws->FleetReservation=FleetReservation.legacy) {self.acquire=acquire}
    func scope<T>(_ work:()throws->T) rethrows -> T {
        lock.withLock {depth+=1}
        defer {
            lock.withLock {
                depth-=1
                if depth==0 {claim=nil}
            }
        }
        return try work()
    }
    func reserve() throws {
        try lock.withLock {
            guard depth>0 else {throw SD200Plan.changed}
            if claim==nil {claim=try acquire()}
        }
    }
}

/// A session has exactly one blocking worker per independent device, or a
/// single fan-out scheduler for a shared trigger. The UI only reads private
/// RAM through RollingMemory. No asynchronous callback owns DMA mappings.
final class FleetRun: @unchecked Sendable {
    private let initial:FleetPlan
    var plan:FleetPlan {claim.windowPlan ?? initial}
    func resize(_ member:FleetBinding,size:Int) throws {
        try FleetNative.coordinator.resize(claim,member:member,rings:memories,size:size)
    }
    let memories:[FleetBinding:RollingMemory]
    private let claim:FleetCoordinator.Lease
    private let lock=NSLock()
    private var entered=false
    private var stopped=Set<FleetBinding>()
    private var active:FleetCoordinator.Lease?
    private var completed=[FleetBinding:FleetRecording.Track]()
    private var issues=[FleetBinding:String]()

    init(_ plan:FleetPlan) throws {
        try plan.validate()
        guard plan.buffer==nil else {throw SD200Plan.changed}
        try SD200Plan.checkedHost()
        let coordinator=FleetNative.coordinator
        // Claim the slots, backplane line and aggregate RAM budget before
        // allocating even the first ring. Failure unwinds the complete claim.
        let lease=try coordinator.begin(.capture(plan),inventory:Chassis.scan().fleetDevices())
        var rings=[FleetBinding:RollingMemory]()
        do {
            try StreamMemory.require(plan.reservedBytes)
            for member in plan.members {
                rings[member.id]=try RollingMemory(rate:member.rate,capacityMiB:member.windowMiB,sampledInput:member.liveInput)
            }
        } catch {
            coordinator.finish(lease)
            throw error
        }
        claim=lease
        memories=rings
        initial=plan
    }
    deinit {
        // Stop can arrive while the UI is still allocating the rings.
        if !entered {FleetNative.coordinator.finish(claim)}
    }

    func stop(_ member:FleetBinding?=nil) {
        let lease=lock.withLock { () -> FleetCoordinator.Lease? in
            if let member,plan.timing == .independent {stopped.insert(member)}
            else {stopped.formUnion(memories.keys)}
            return active
        }
        lease?.stop(member)
    }
    var failures:[FleetBinding:String] {lock.withLock {issues}}
    var finished:Set<FleetBinding> {lock.withLock {Set(completed.keys).union(issues.keys)}}

    func run(durationUS:UInt64?=nil,stop:StreamStop?=nil) throws -> FleetRecording {
        try SD200Plan.checkedHost()
        try lock.withLock {
            guard !entered,!Set(memories.keys).isSubset(of:stopped),(durationUS ?? 1)>0 else {throw SD200Plan.changed}
            entered=true
        }
        let coordinator=FleetNative.coordinator
        let lease=claim
        var faults=[FleetBinding:String]()
        defer {
            lock.withLock {active=nil}
            coordinator.finish(lease,failures:faults)
        }
        let pending=lock.withLock {active=lease;return stopped}
        for id in pending {lease.stop(id)}
        for (id,memory) in memories {
            lease.onStop(id) {memory.requestStop()}
        }
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled,.latencyCritical],
                                                           reason:"ScopeDesk module group")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        if plan.timing == .sharedStart {
            do {try receive(lease.devices,lease:lease,durationUS:durationUS,stop:stop)}
            catch {
                for id in lease.devices {faults[id]=lease.failure(error,for:id)}
                throw error
            }
        } else {
            let joined=DispatchGroup()
            for id in lease.devices {
                joined.enter()
                Thread.detachNewThread { [self] in
                    defer {joined.leave()}
                    Thread.current.qualityOfService = .userInitiated
                    autoreleasepool {
                        var failure:String?
                        do {
                            try self.receive([id],lease:lease,durationUS:durationUS,stop:stop)
                        } catch {
                            failure=lease.failure(error,for:id)
                            self.lock.withLock {self.issues[id]=error.scopeDescription}
                        }
                        coordinator.releaseMember(id,of:lease,failure:failure)
                    }
                }
            }
            joined.wait()
        }
        let items=lock.withLock {lease.devices.compactMap {completed[$0]}}
        guard !items.isEmpty else {
            throw ScopeError(lease.devices.compactMap {id in failures[id].map {id.label+" · "+$0}}.joined(separator:"\n"))
        }
        return try FleetRecording(plan:plan,tracks:items)
    }

    private func receive(_ ids:[FleetBinding],lease:FleetCoordinator.Lease,
                         durationUS:UInt64?,stop:StreamStop?) throws {
        let shared=plan.timing == .sharedStart
        let reservation=try FleetReservation(ids,shared:shared)
        defer {withExtendedLifetime(reservation) {}}
        let snapshot=try Chassis.scan()
        let bindings=snapshot.fleetDevices()
        let rings=try ids.map {id -> RollingMemory in
            guard !lease.cancelled(id),let memory=memories[id],
                  bindings.contains(where:{$0.id==id && $0.state == .ready}) else {throw SD200Plan.changed}
            return memory
        }
        let roles=ids.enumerated().map {i,id in TopazClient(module:id,listener:shared && i>0)}
        do {
            let scales=try roles.enumerated().map {i,role in
                try role.rollingScale(role.target(snapshot,cold:false),binding:ids[i].serviceID,load:plan.members.first(where:{$0.id==ids[i]})?.loadMask ?? 0)
            }
            let reports=try TopazClient.rolling(snapshot,roles:roles,plans:scales,memories:rings,
                                               durationUS:durationUS,stop:stop,lease:lease)
            try SD200Plan.checkedHost()
            _=try FleetRecording.validate(plan,reports)
            let tracks=try rings.enumerated().map {i,ring -> FleetRecording.Track in
                try ring.seal(reports[i])
                let recording=try SD200LiveRecording(fleet:ring,scale:scales[i],peers:reports,plan:plan)
                return FleetRecording.Track(id:ids[i],recording:recording)
            }
            lock.withLock {for item in tracks {completed[item.id]=item}}
        } catch {
            for ring in rings {ring.discard()}
            if !shared,ids.count==1,let original=try? snapshot.fleetEndpoint(ids[0]),
               let latest=try? Chassis.scan().fleetEndpoint(ids[0]),
               let detail=FleetNative.rollingTimeout(original.probe,latest.probe,selector:rings[0].selector) {
                throw ScopeError(detail)
            }
            throw error
        }
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
extension FleetNative {
    /// Suppress idle handshakes only. A cached display row is never used by
    /// initialization, reset, acquisition or any driver authorization check.
    static func needsConnection(_ row:FleetDevice,skipping occupied:Set<FleetBinding>,
                                previous:[FleetDevice]) -> Bool {
        row.state != .unavailable && !occupied.contains(row.id) && !previous.contains(row)
    }

    /// Inventory is passive. Connect only to matching, idle services. A
    /// failed handshake leaves its row visible and unrelated devices usable.
    static func connected(skipping occupied:Set<FleetBinding>,previous:[FleetDevice]) throws -> [FleetDevice] {
        let scan=try Chassis.scan()
        let devices=coordinator.reconcile(scan.fleetDevices())
        func needsCheck(_ row:FleetDevice)->Bool {needsConnection(row,skipping:occupied,previous:previous)}
        guard devices.contains(where:needsCheck) else {return devices}
        try SD200Plan.checkedHost()
        return devices.map {row in
            guard needsCheck(row) else {return row}
            do {
                let owner=try FleetReservation([row.id],shared:false)
                let access=try withExtendedLifetime(owner) {try TopazClient(module:row.id).linkState(scan)}
                guard access.authorized,access.registryID=="0x"+String(row.id.registryID,radix:16),
                      row.state != .cold || !access.consumed,row.state != .ready || access.consumed else {
                    throw SD200Plan.changed
                }
                return row
            } catch {return row.blocked(error.scopeDescription)}
        }
    }
}
#endif
