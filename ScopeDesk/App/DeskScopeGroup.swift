#if PXIE_NATIVE_DESK && os(macOS)
import Combine
import Foundation

/// One draft in the device inventory, the trigger inspector and the scope.
/// Ports are labels only. A replacement service must be checked explicitly.
@MainActor
final class DeskScopeGroup: ObservableObject {
    enum Mode:Int, CaseIterable, Sendable {
        case independent,shared,phase
        var title:String {
            switch self {
            case .independent:return L("Independent")
            case .shared:return L("Shared trigger")
            case .phase:return L("Phase sync")
            }
        }
    }

    // Settings belong to a driver binding. A group only chooses which of
    // those receivers to arm, and what role each receiver plays.
    private(set) var receivers=[FleetBinding:DeskLiveReceiver]()
    private var subscriptions=[FleetBinding:AnyCancellable]()
    private var active=[UUID:FleetBinding]()
    private var phasePair=[UUID:[FleetBinding]]()
    private var independent=[UUID:[FleetBinding:FleetPlan.Member]]()
    // Record geometry belongs to the trigger group while the pair is
    // linked. A source swap must never copy input levels, output routes,
    // calibration or sampling phase to a different physical module.
    private struct Shape {
        let points,divider,position:Int
        let dual:Bool
        let holdoff:InputHoldoff
        let policy:RecordRing.Policy
        @MainActor init(_ rx:DeskLiveReceiver) {
            points=rx.points;divider=rx.io.divider;position=rx.pretrigger
            dual=rx.dual;holdoff=rx.pairHoldoff;policy=rx.bufferPolicy
        }
        @MainActor func apply(_ rx:DeskLiveReceiver) {
            guard !rx.running,!rx.io.drives,rx.io.clockInput==nil else {return}
            rx.selectPoints(points);rx.io.divider=divider;rx.pretrigger=position
            rx.dual=dual;rx.pairHoldoff=holdoff;rx.bufferPolicy=policy
        }
    }
    private struct Pair:Equatable {
        let group:UUID
        let pins:Set<FleetBinding>
    }
    private var previous:(pair:Pair,source:FleetBinding,solo:Shape)?
    private var shared=[UUID:(pair:Pair,shape:Shape)]()

    private func linkShape(_ plan:FleetPlan) {
        let pair=Pair(group:plan.id,pins:Set(plan.members.map(\.id)))
        let source=pair.pins.count==2 ? plan.source:nil
        if let old=previous {
            if old.pair==pair && old.source==source {return}
            if let rx=receivers[old.source] {
                guard !rx.running else {return}
                shared[old.pair.group]=(old.pair,Shape(rx))
                old.solo.apply(rx)
            }
            previous=nil
        }
        guard let source,let rx=receivers[source],!rx.running else {return}
        previous=(pair,source,Shape(rx))
        if let saved=shared[plan.id],saved.pair==pair {saved.shape.apply(rx)}
    }

    @Published var inspecting=false
    @Published var configuring=false
    @Published var layout=ScopeLayout()
    @Published var issue:String?
    @Published private(set) var resolvingLaunch=false

    /// The legacy handshake opens both devices under the chassis lock.
    /// A fleet probe of the first slot can otherwise race our own startup.
    /// Only wait for a read in this process. Never retry an arm, a failed
    /// handshake or an unavailable device on behalf of a launch request.
    func discover(_ console:DeskFleetConsole,desk:DeskModel,force:Bool=false,launch:Bool=false)async->Bool {
        guard !resolvingLaunch else {return false}
        if launch {resolvingLaunch=true}
        defer {if launch {resolvingLaunch=false}}
        for _ in 0..<100 {
            guard !Task.isCancelled,!desk.devicesSleeping,!desk.replacingDriver else {return false}
            if desk.deviceRead==nil && !desk.readingTables && !console.scanning {
                await console.refresh(force:force)
                guard !Task.isCancelled,!desk.devicesSleeping,!desk.replacingDriver else {return false}
                reconcile(console)
                return true
            }
            if !force {return false}
            do {try await Task.sleep(nanoseconds:50_000_000)} catch {return false}
        }
        return false
    }

    func mode(_ plan:FleetPlan)->Mode {
        guard plan.members.count>1,plan.timing == .sharedStart else {return .independent}
        return plan.members.count==2 && phasePair[plan.id]==plan.ordered.map(\.id) ? .phase:.shared
    }
    func focus(_ plan:FleetPlan)->FleetBinding? {
        if let source=plan.source {return source}
        if let saved=active[plan.id],plan.members.contains(where:{$0.id==saved}) {return saved}
        return plan.members.first?.id
    }
    func cards(_ plan:FleetPlan)->[DeskLiveReceiver] {plan.ordered.compactMap {receivers[$0.id]}}
    func selected(_ plan:FleetPlan)->DeskLiveReceiver? {focus(plan).flatMap {receivers[$0]}}
    func armers(_ plan:FleetPlan)->[DeskLiveReceiver] {
        if mode(plan) == .independent {return cards(plan)}
        if plan.members.count==2,let source=selected(plan) {return [source]}
        return []
    }
    func locked(_ console:DeskFleetConsole)->Bool {
        let plan=console.selected
        return console.inUse(plan.id) || cards(plan).contains {$0.running || $0.openingRecords} ||
            plan.members.contains {console.operations[$0.id] != nil}
    }
    func busy(_ plan:FleetPlan)->Bool {cards(plan).contains(where:\.running)}
    var anyRunning:Bool {receivers.values.contains(where:\.running)}

    private func observe(_ rx:DeskLiveReceiver) {
        // Background receivers must update Run/Stop and fault indicators.
        // Do not invalidate the toolbar on every DMA completion.
        subscriptions[rx.id]=Publishers.MergeMany([
            rx.$stop.dropFirst().map {_ in ()}.eraseToAnyPublisher(),
            rx.$openingRecords.dropFirst().map {_ in ()}.eraseToAnyPublisher(),
            rx.$message.dropFirst().map {_ in ()}.eraseToAnyPublisher(),
            rx.$stopping.dropFirst().map {_ in ()}.eraseToAnyPublisher()
        ]).sink {[weak self] _ in self?.objectWillChange.send()}
    }

    func reconcile(_ console:DeskFleetConsole) {
        let ids=Set(console.rows.map(\.id)+console.groups.flatMap {$0.members.map(\.id)})
        for id in ids where receivers[id]==nil {
            let rx=DeskLiveReceiver(id)
            receivers[id]=rx
            observe(rx)
            objectWillChange.send()
        }
        for row in console.rows {receivers[row.id]?.reflectFront(row)}
        for (id,rx) in receivers where !ids.contains(id) && !rx.running && !rx.outputUncertain &&
            !rx.balanceUnconfirmed && !rx.savingRecords && !rx.openingRecords &&
            rx.archive==nil && rx.history.frames.isEmpty {
            receivers[id]=nil;subscriptions[id]=nil
        }
        let groupIDs=Set(console.groups.map(\.id))
        active=active.filter {groupIDs.contains($0.key)}
        independent=independent.filter {groupIDs.contains($0.key)}
        phasePair=phasePair.filter {groupIDs.contains($0.key)}
        let plan=console.selected
        linkShape(plan)
        shared=shared.filter {groupIDs.contains($0.key)}
        let pair=plan.ordered.map(\.id)
        if phasePair[plan.id] != pair || plan.timing != .sharedStart {phasePair[plan.id]=nil}
        for rx in cards(plan) where !rx.running && console.operations[rx.id]==nil {
            let next=pair.count==2 && plan.source==rx.id ? pair.last:nil
            if rx.listenerID != next {rx.listenerID=next}
        }
    }

    func select(_ id:FleetBinding,console:DeskFleetConsole) {
        let plan=console.selected
        guard plan.members.contains(where:{$0.id==id}),id != focus(plan) else {return}
        if mode(plan) != .independent {
            guard !locked(console) else {return}
            let wasPhase=mode(plan) == .phase
            console.edit {$0.source=id}
            if wasPhase {phasePair[plan.id]=console.selected.ordered.map(\.id)}
        }
        active[plan.id]=id
        issue=nil
        reconcile(console)
    }
    /// The member edited in the rolling inspector is also the proposed
    /// pulse source. Never redirect a rate change from a disabled listener.
    func changeStream(_ id:FleetBinding,console:DeskFleetConsole,rate:RollingRate?=nil,window:Int?=nil) {
        let plan=console.selected
        guard !locked(console),plan.buffer==nil,plan.members.contains(where:{$0.id==id}),
              plan.source==nil || plan.source==id else {return}
        select(id,console:console)
        console.change(id,rate:rate,window:window)
    }
    func choose(_ next:Mode,console:DeskFleetConsole,rolling:Bool=false) {
        let plan=console.selected
        guard !locked(console),next != mode(plan),plan.members.count>=2,
              next != .phase || plan.members.count==2 else {return}
        if next != .independent,plan.timing == .independent {
            independent[plan.id]=Dictionary(uniqueKeysWithValues:plan.members.map {($0.id,$0)})
        }
        let lead=focus(plan)
        console.edit {draft in
            if next == .independent {
                draft.timing = .independent
                restoreRates(&draft)
            } else {
                if !rolling && (draft.members.count>2 || draft.buffer != nil) {
                    draft.buffer = .init(segments:max(2,draft.buffer?.segments ?? 2),analog:true)
                }
                draft.timing = .sharedStart
                draft.source=lead
            }
        }
        phasePair[plan.id]=next == .phase ? console.selected.ordered.map(\.id):nil
        issue=nil
        inspecting=false
        reconcile(console)
    }
    private func restoreRates(_ plan:inout FleetPlan) {
        guard let old=independent.removeValue(forKey:plan.id) else {return}
        for i in plan.members.indices {
            if let saved=old[plan.members[i].id] {
                plan.members[i].rate=saved.rate
                plan.members[i].windowMiB=saved.windowMiB
            }
        }
    }
    func toggle(_ id:FleetBinding,console:DeskFleetConsole,rolling:Bool=false) {
        guard !locked(console) else {return}
        let plan=console.selected
        if !plan.members.contains(where:{$0.id==id}) {
            guard console.selectable.contains(where:{$0.id==id}) else {return}
        }
        console.toggle(id)
        if console.selected.members.count<2 && plan.timing == .sharedStart {
            console.edit {restoreRates(&$0)}
        } else if !rolling && console.selected.members.count>2 && plan.timing == .sharedStart {
            console.edit {$0.buffer = .init(segments:max(2,$0.buffer?.segments ?? 2),analog:true)}
        }
        phasePair[plan.id]=nil
        inspecting=false
        issue=nil
        reconcile(console)
    }
    /// Resolve a signed launch request by its exact two pins, even in
    /// a chassis containing additional modules. Never arm those by default.
    func adopt(_ plan:LiveBusPlan,aligned:Bool,console:DeskFleetConsole)throws {
        guard !locked(console),console.availableForBus(plan) else {throw SD200Plan.changed}
        console.edit {draft in
            draft.members=plan.devices.map {id in draft.members.first(where:{$0.id==id}) ?? .init(id:id)}
            draft.buffer=nil
            draft.source=plan.source.id;draft.timing = .sharedStart
        }
        phasePair[console.selected.id]=aligned ? plan.devices:nil
        reconcile(console)
        guard mode(console.selected)==(aligned ? .phase:.shared),
              let rx=selected(console.selected) else {throw SD200Plan.changed}
        try DeskBusStartup.apply(plan,to:rx,console:console)
    }

    /// This is a UI eligibility check. The acquisition path revalidates
    /// the report, calibration, counters and service IDs under the pair lock.
    func heldSession(_ console:DeskFleetConsole)->UInt64? {
        let plan=console.selected
        guard mode(plan) == .phase,supportsAlignment(console),let tx=selected(plan),tx.phaseRecordSupported,let bus=tx.busPlan,
              bus.devices==plan.ordered.map(\.id),
              let report=tx.pilotReport,report.source==tx.id,report.listener==tx.listenerID,
              report.detector?.held==true,report.detector?.reference != nil,
              let session=report.sessionUS,session>0 else {return nil}
        for (index,id) in bus.devices.enumerated() {
            guard console.rows.contains(where:{$0.id==id && $0.livePhaseStep==4 &&
                $0.livePhaseRole==index+1 && UInt64(exactly:$0.livePhaseSessionUS)==session &&
                $0.referenceLocked && $0.front==bus.source.io.frontPreset}) else {return nil}
        }
        return session
    }

    func supportsAlignment(_ console:DeskFleetConsole)->Bool {
        let ids=console.selected.ordered.map(\.id)
        return ids.count==2 && ids.allSatisfy {id in
            console.rows.contains {$0.id==id && $0.supportsClockDetector && $0.supportsLivePilot && !$0.passiveTrigger}
        }
    }
    func reason(_ console:DeskFleetConsole)->String? {
        let plan=console.selected
        guard !plan.members.isEmpty else {return L("Select one or more modules.")}
        guard !locked(console) else {return L("Stop the group before changing its setup.")}
        if plan.members.count>2 && mode(plan) != .independent {return console.reason(plan)}
        let all=cards(plan)
        guard all.count==plan.members.count else {return L("Driver service disconnected.")}
        for rx in all {
            guard let row=console.rows.first(where:{$0.id==rx.id}) else {return L("Reselect {0} after reconnection.",rx.id.label)}
            if console.reserved.contains(rx.id) {return L("{0} is busy.",rx.id.label)}
            guard row.state == .ready,row.adcCheckNotice==nil,row.outputNotice==nil,
                  !rx.outputUncertain,!rx.balanceUnconfirmed,row.liveRefAvailable else {
                return row.adcCheckNotice?.text ?? L("Prepare {0} before starting.",rx.id.label)
            }
            if all.count>1 && rx.io.drives {return L("Turn off panel outputs on {0} before a group run.",rx.id.label)}
        }
        if mode(plan) != .independent {
            if mode(plan) == .phase {
                guard supportsAlignment(console) else {
                    return L("Phase sync needs two clock-capable modules initialized with cables disconnected. Use Devices and recordings to prepare them.")
                }
                guard selected(plan)?.phaseRecordSupported==true else {
                    return L("Phase sync uses 2.5 GS/s and 4,096, 16,384 or 65,536 points per input.")
                }
            }
            guard let tx=selected(plan),let bus=tx.busPlan,bus.devices==plan.ordered.map(\.id) else {
                return L("Choose CH 0, CH 1 or TRIG. Turn off PFI and CLK OUT to share a trigger.")
            }
            guard console.availableForBus(bus) else {
                return L("Both modules must be idle and locked to PXI_Clk10 with matching inputs. Check the selected services.")
            }
            if mode(plan) == .phase && heldSession(console)==nil {
                return L("Align the internal clocks before starting phase sync.")
            }
        }
        for rx in armers(plan) {
            guard mode(plan) != .independent || rx.listenerID==nil,rx.canArm(console) else {
                return L("Check the trigger, rate and record length on {0}.",rx.id.label)
            }
        }
        return nil
    }

    @discardableResult
    func start(_ console:DeskFleetConsole,once:Bool,limit:Int?=nil)->Bool {
        let plan=console.selected
        if let error=reason(console) {issue=error;return false}
        let sources=armers(plan)
        guard !sources.isEmpty,limit==nil || sources.count==1 else {return false}
        let required=heldSession(console)
        guard mode(plan) != .phase || required != nil else {return false}
        issue=nil
        for rx in sources {
            if required != nil {rx.timeAxis = .backplane}
            rx.start(console,once:once,limit:limit,requiredPhase:required)
            if !rx.running {
                for sibling in sources where sibling.running {sibling.halt()}
                issue=rx.message ?? SD200Plan.changed.scopeDescription
                return false
            }
        }
        return true
    }
    func leavePhase(_ console:DeskFleetConsole) {
        phasePair[console.selected.id]=nil
        issue=nil
        inspecting=false
    }
    func stop(_ plan:FleetPlan) {cards(plan).forEach {$0.halt()}}
    func stopAll() {receivers.values.forEach {$0.halt()}}
}
#endif
