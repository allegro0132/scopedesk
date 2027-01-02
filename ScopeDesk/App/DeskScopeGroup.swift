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
            guard !rx.running,!rx.io.drives,rx.io.clockInput==nil,rx.io.oneChannel==nil else {return}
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

    // Picking a waveform is a display operation. In shared modes, the
    // member driving PXI_Trig0 changes only in the source control.
    @Published private var analysisInputs=[UUID:ScopeInput]()
    func activeInputs(_ plan:FleetPlan,rolling:Bool=false)->[ScopeInput] {
        let all=ScopeInput.list(plan.members.map(\.id))
        if rolling {
            return all.filter {input in
                guard let ch=plan.members.first(where:{$0.id==input.card})?.liveInput else {return true}
                return input.channel==ch
            }
        }
        guard mode(plan) == .independent else {return all}
        return all.filter {input in
            guard let rx=receivers[input.card] else {return true}
            // Frozen records keep the configuration that acquired them.
            let setup=rx.windowedRecord?.arm.settings ?? rx.showing?.settings ?? rx.settings
            return setup.inputs.contains(input.channel)
        }
    }
    func analysisInput(_ plan:FleetPlan,rolling:Bool=false)->ScopeInput? {
        let available=activeInputs(plan,rolling:rolling)
        if let saved=analysisInputs[plan.id],plan.members.contains(where:{$0.id==saved.card}) {
            if available.contains(saved) {return saved}
            return available.first {$0.card==saved.card}
        }
        return available.first {$0.card==focus(plan)}
    }
    func inspect(_ input:ScopeInput,console:DeskFleetConsole) {
        let plan=console.selected
        guard plan.members.contains(where:{$0.id==input.card}),(0...1).contains(input.channel) else {return}
        if mode(plan) == .independent {select(input.card,console:console)}
        if analysisInputs[plan.id] != input {analysisInputs[plan.id]=input}
        if layout.hidden.contains(input) {layout.hidden.remove(input)}
    }
    func selectFocus(_ id:FleetBinding,console:DeskFleetConsole) {
        let plan=console.selected
        let channel=analysisInput(plan,rolling:displayedRolling)?.channel ?? 0
        let available=activeInputs(plan,rolling:displayedRolling).filter {$0.card==id}
        let target=available.first(where:{$0.channel==channel}) ?? available.first
        if let target,let desk=displayedDesk,displayedCard==focus(plan),id != displayedCard {
            rememberVertical(desk)
            if let grid=desk.liveGrid?.axis {
                transfer=ScopeTransfer(from:desk,grid:grid,plan:plan,to:target,rolling:displayedRolling)
            }
        }
        select(id,console:console)
        if focus(console.selected)==id,let target {
            inspect(target,console:console)
        }
    }
    // Only an explicit transition to software Live issues this request.
    // Inventory scans, view reconstruction and library navigation do not.
    struct Entry:Identifiable,Equatable {
        let id=UUID()
        let plan:FleetPlan
    }
    @Published private(set) var softwareEntry:Entry?
    func requestLive(_ console:DeskFleetConsole) {
        guard softwareEntry==nil,!console.inUse(console.selected.id),
              console.selected.buffer==nil,!anyRunning else {return}
        softwareEntry=Entry(plan:console.selected)
    }
    func cancelLive() {if softwareEntry != nil {softwareEntry=nil}}
    // Auto Setup can look beyond the preview, but never changes a
    // running acquisition or the plan attached to a retained recording.
    private struct RateDraft {
        let plan:FleetPlan
        var rates=[FleetBinding:RollingRate]()
    }
    private var nextRates=[UUID:RateDraft]()
    func clearSuggestion(_ plan:FleetPlan) {nextRates[plan.id]=nil}
    func suggest(_ rate:RollingRate,for id:FleetBinding,in plan:FleetPlan) {
        guard plan.buffer==nil,plan.members.contains(where:{$0.id==id && rate.selector(for:$0.liveInput) != nil}),
              plan.source==nil || rate.pairSelector != nil else {return}
        var draft=nextRates[plan.id] ?? RateDraft(plan:plan)
        if draft.plan != plan {draft=RateDraft(plan:plan)}
        draft.rates[plan.source ?? id]=rate
        nextRates[plan.id]=draft
        objectWillChange.send()
    }
    func suggestedRate(_ plan:FleetPlan,member:FleetBinding)->RollingRate? {
        guard let draft=nextRates[plan.id],draft.plan==plan else {return nil}
        return draft.rates[plan.source ?? member]
    }
    func applyRates(_ console:DeskFleetConsole) {
        let plan=console.selected
        guard !locked(console),let draft=nextRates.removeValue(forKey:plan.id),draft.plan==plan else {return}
        console.edit {next in
            for i in next.members.indices {
                guard let r=draft.rates[next.source ?? next.members[i].id] else {continue}
                next.members[i].rate=r
                next.members[i].windowMiB=max(r.minimumWindowMiB,next.members[i].windowMiB)
            }
        }
    }
    @Published var panel:DeskFleetPage?
    var configuring:Bool {panel != nil}
    func showRecordings(_ console:DeskFleetConsole) {
        if console.recording==nil {console.shown=console.records.last?.id}
        panel = .recordings
    }
    @Published var layout=ScopeLayout()
    var transfer:ScopeTransfer?
    // The strip lives outside DeskLiveStage. Never retain a reader or its ring.
    weak var displayedDesk:DeskModel?
    var displayedCard:FleetBinding?
    var displayedRolling=false
    struct ChannelStyle {
        let style:DeskModel.Vertical
        let divisions:Int
        let unit:String
    }
    var channelStyles=[ScopeInput:ChannelStyle]()

    func rememberVertical(_ desk:DeskModel) {
        guard displayedDesk===desk,let card=displayedCard,desk.serial>1,
              !desk.hasDDC,desk.pcmBus==nil else {return}
        let single=desk.frame.metadata.details["sampledInput"].flatMap(Int.init)
        let divisions=desk.stacked && desk.visible.count>1 ? (desk.visible.count==2 ? 4:2):8
        for (i,name) in desk.frame.channels.prefix(2).enumerated() {
            let key=ScopeInput(card:card,channel:single ?? i)
            channelStyles[key]=desk.vertical[name].map {ChannelStyle(style:$0,divisions:divisions,unit:desk.frame.unit)}
        }
    }

    func present(_ desk:DeskModel,card:FleetBinding,rolling:Bool) {
        guard desk.serial>1,!desk.hasDDC,desk.pcmBus==nil else {return}
        guard displayedDesk !== desk || displayedCard != card || displayedRolling != rolling else {return}
        displayedDesk=desk
        displayedCard=card
        displayedRolling=rolling
        let single=desk.frame.metadata.details["sampledInput"].flatMap(Int.init)
        var styles=desk.vertical
        for (i,name) in desk.frame.channels.prefix(2).enumerated() {
            let key=ScopeInput(card:card,channel:single ?? i)
            if let saved=channelStyles[key],saved.unit==desk.frame.unit {styles[name]=saved.style}
        }
        if desk.vertical != styles {desk.vertical=styles}
    }
    // A draft belongs to a physical input on the current driver binding.
    // It carries no sample buffers and cannot arm a hardware source.
    struct SoftwareSetup:Equatable {
        var settings=TriggerSearch(hysteresis:2,pretrigger:500,length:2000)
        var armed=false
        var millivolts=false
        func adjusted(_ scale:TriggerScale?)->TriggerSearch? {
            let estimated=scale?.estimated==true
            guard millivolts != estimated else {return settings}
            guard let c=scale?.calibration,c.mvPerCode>0 else {return nil}
            var draft=settings
            if estimated {
                draft.level=settings.level*c.mvPerCode+c.zeroMV
                draft.hysteresis=settings.hysteresis*c.mvPerCode
            } else {
                draft.level=(settings.level-c.zeroMV)/c.mvPerCode
                draft.hysteresis=settings.hysteresis/c.mvPerCode
            }
            return draft
        }
    }
    var software=[ScopeInput:SoftwareSetup]()
    // Only coordinates survive changing the reader. Never retain a closed
    // recording or restore a position into a different capture.
    var bufferPosition:(id:UUID,segment:Int,page:Int)?
    var reviewedWindow:(id:UUID,secondsBehind:Double,samples:Int)?
    var rollingPosition:(id:UUID,secondsBehind:Double)?
    private var initializedProbes=Set<ScopeInput>()
    func prepareProbes(_ plan:FleetPlan,from wiring:DeskConnections) {
        for key in ScopeInput.list(plan.members.map(\.id)) where initializedProbes.insert(key).inserted {
            guard let role=DeskLiveGroup.roles[key.card.port] else {continue}
            if wiring[role,key.channel] {layout.probe10.insert(key)}
        }
    }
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
    // A shared listener uses the source geometry. Its independent depth
    // remains intact, including when the source is changed.
    func pointReceiver(_ id:FleetBinding,in plan:FleetPlan)->DeskLiveReceiver? {
        guard plan.buffer==nil else {return nil}
        if mode(plan) == .independent || !plan.members.contains(where:{$0.id==id}) {return receivers[id]}
        return armers(plan).first
    }
    func canSetPoints(_ id:FleetBinding,console:DeskFleetConsole)->Bool {
        let plan=console.selected
        guard !locked(console),pointReceiver(id,in:plan)?.id==id else {return false}
        let owners=console.usage().owners
        let pins=plan.source==id ? plan.members.map(\.id):[id]
        return pins.allSatisfy {pin in
            owners[pin]==nil && console.operations[pin]==nil && console.rows.contains {$0.id==pin && $0.adcCheckNotice==nil}
        }
    }
    func setPoints(_ n:Int,on id:FleetBinding,plan:FleetPlan,console:DeskFleetConsole) {
        guard plan==console.selected,canSetPoints(id,console:console),let rx=receivers[id],
              rx.pointChoices(console,phase:plan.source==id && mode(plan) == .phase).contains(n) else {return}
        rx.selectPoints(n)
    }
    func triggerRates(_ plan:FleetPlan,on id:FleetBinding?=nil,console:DeskFleetConsole)->[Int] {
        let targets=id.map {[$0]} ?? armers(plan).map(\.id)
        guard plan==console.selected,!targets.isEmpty,plan.buffer==nil,
              targets.allSatisfy({pin in
                guard let rx=receivers[pin],!rx.io.drives,rx.io.clockInput==nil,rx.io.oneChannel==nil,
                      canSetPoints(pin,console:console) else {return false}
                return true
              }) else {return []}
        let pins=id==nil || id==plan.source ? plan.members.map(\.id):targets
        let rows=pins.compactMap {pin in console.rows.first {$0.id==pin}}
        guard rows.count==pins.count else {return []}
        if plan.source != nil && pins.count>1 && (mode(plan) == .phase || !rows.allSatisfy(\.recordGroups)) {return [1]}
        guard rows.allSatisfy(\.passiveRate) else {return [1]}
        return LiveRefSettings.dividers(extended:rows.allSatisfy(\.extendedTriggerRates))+[1]
    }
    func setTriggerRate(_ divider:Int,on id:FleetBinding?=nil,plan:FleetPlan,console:DeskFleetConsole) {
        guard triggerRates(plan,on:id,console:console).contains(divider) else {return}
        let targets=id.map {[$0]} ?? armers(plan).map(\.id)
        for pin in targets where receivers[pin]?.io.divider != divider {receivers[pin]?.io.divider=divider}
    }
    // Both the hardware menu and the device sheet edit the same receiver.
    // Recheck the live binding when a menu item is invoked after a rescan.
    func canSetSampling(_ one:OneChannel?,on id:FleetBinding,console:DeskFleetConsole)->Bool {
        let plan=console.selected
        guard let rx=receivers[id],!rx.running,!rx.openingRecords,!rx.savingQuad,
              let row=console.rows.first(where:{$0.id==id}),row.state == .ready,
              row.adcCheckNotice==nil,row.outputNotice==nil,!console.reserved.contains(id),
              console.operations[id]==nil,!locked(console) else {return false}
        if one==nil {return rx.io.oneChannel != nil}
        let linked=plan.members.contains(where:{$0.id==id}) && (plan.buffer != nil || mode(plan) != .independent)
        return !linked && !console.squareModules.contains(id) && rx.canSelectQuad &&
            row.supportsOneRecord && row.livePhaseStep==0 && row.front==rx.io.frontPreset
    }
    @discardableResult func setSampling(_ one:OneChannel?,on id:FleetBinding,console:DeskFleetConsole)->Bool {
        guard canSetSampling(one,on:id,console:console),let rx=receivers[id],
              let row=console.rows.first(where:{$0.id==id}),rx.selectSampling(one,on:row) else {return false}
        // A hardware input selection is also the default for this card's
        // independent software stream. A Live-only change never arms 5 GS/s.
        if row.supportsSingleLive {
            if console.selected.members.contains(where:{$0.id==id}) {
                setStreamInput(one?.input,on:id,console:console)
            } else {
                console.rememberStreamInput(one?.input,on:id)
            }
        }
        issue=nil
        return true
    }
    func canSetStreamInput(on id:FleetBinding,console:DeskFleetConsole)->Bool {
        let plan=console.selected
        guard plan.buffer==nil,plan.timing == .independent,!locked(console),
              plan.members.contains(where:{$0.id==id}),canAdd(id,console:console,rolling:true),
              let row=console.rows.first(where:{$0.id==id}),row.supportsSingleLive,
              row.adcCheckNotice==nil,row.outputNotice==nil,row.livePhaseStep==0 else {return false}
        return true
    }
    @discardableResult func setStreamInput(_ ch:Int?,on id:FleetBinding,console:DeskFleetConsole)->Bool {
        guard ch.map({(0...1).contains($0)}) ?? true,canSetStreamInput(on:id,console:console) else {return false}
        let plan=console.selected
        console.edit {draft in
            guard let i=draft.members.firstIndex(where:{$0.id==id}) else {return}
            draft.members[i].liveInput=ch
        }
        if let ch,focus(plan)==id {analysisInputs[plan.id]=ScopeInput(card:id,channel:ch)}
        issue=nil
        return true
    }
    func setStreamRate(_ rate:RollingRate,on id:FleetBinding?=nil,plan:FleetPlan,console:DeskFleetConsole,desk:DeskModel) {
        guard plan==console.selected,console.streamRates(plan,on:id).contains(rate),
              id==nil || plan.members.contains(where:{$0.id==id && (plan.source==nil || plan.source==id)}) else {return}
        let finished=console.running[plan.id]?.finished ?? []
        guard plan.members.allSatisfy({member in
            finished.contains(member.id) || (id != nil && id != member.id && plan.source==nil) ||
                rate.selector(for:member.liveInput) != nil
        }) else {return}
        clearSuggestion(plan)
        if console.inUse(plan.id) {
            console.switchRate(rate,on:id,in:plan,desk:desk)
        } else if !locked(console) {
            console.edit {draft in
                for i in draft.members.indices where id==nil || draft.source != nil || draft.members[i].id==id {
                    draft.members[i].rate=rate
                    draft.members[i].windowMiB=max(rate.minimumWindowMiB,draft.members[i].windowMiB)
                }
            }
        }
    }
    // Returning to high impedance only clears a draft bit. No front-end I/O
    // or fresh capability reading is needed, even during inventory refresh.
    func restoreHighImpedance(_ key:ScopeInput,console:DeskFleetConsole) {
        guard !locked(console),(0...1).contains(key.channel),
              let i=console.selected.members.firstIndex(where:{$0.id==key.card}),
              let old=console.selected.members[i].loadMask else {return}
        let mask=old & ~(1<<key.channel)
        guard mask != old else {return}
        console.edit {$0.members[i].loadMask=mask==0 ? nil:mask}
        issue=nil
        reconcile(console)
    }

    func locked(_ console:DeskFleetConsole)->Bool {
        let plan=console.selected
        return softwareEntry != nil || console.inUse(plan.id) || cards(plan).contains {$0.running || $0.openingRecords} ||
            plan.members.contains {console.operations[$0.id] != nil}
    }
    func busy(_ plan:FleetPlan)->Bool {cards(plan).contains(where:\.running)}
    var anyRunning:Bool {receivers.values.contains(where:\.running)}

    private func observe(_ rx:DeskLiveReceiver) {
        // Background receivers must update Run/Stop and fault indicators.
        // Do not invalidate the toolbar on every DMA completion.
        subscriptions[rx.id]=Publishers.MergeMany([
            rx.$io.map { $0.divider }.removeDuplicates().dropFirst().map {_ in ()}.eraseToAnyPublisher(),
            rx.$points.dropFirst().map {_ in ()}.eraseToAnyPublisher(),
            rx.$stop.dropFirst().map {_ in ()}.eraseToAnyPublisher(),
            rx.$io.map(\.oneChannel).removeDuplicates().dropFirst().map {_ in ()}.eraseToAnyPublisher(),
            rx.$history.map {$0.latest?.settings.io.oneChannel}.removeDuplicates().dropFirst().map {_ in ()}.eraseToAnyPublisher(),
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
            !rx.balanceUnconfirmed && !rx.savingRecords && !rx.savingQuad && !rx.openingRecords &&
            rx.archive==nil && rx.history.frames.isEmpty {
            receivers[id]=nil;subscriptions[id]=nil
        }
        software=software.filter {ids.contains($0.key.card)}
        let groupIDs=Set(console.groups.map(\.id))
        nextRates=nextRates.filter {console.groups.contains($0.value.plan)}
        active=active.filter {groupIDs.contains($0.key)}
        let keptInputs=analysisInputs.filter {groupID,input in
            console.groups.contains { $0.id==groupID && $0.members.contains {$0.id==input.card} }
        }
        if keptInputs.count != analysisInputs.count {analysisInputs=keptInputs}
        independent=independent.filter {groupIDs.contains($0.key)}
        phasePair=phasePair.filter {groupIDs.contains($0.key)}
        let plan=console.selected
        linkShape(plan)
        shared=shared.filter {groupIDs.contains($0.key)}
        let pair=plan.ordered.map(\.id)
        if phasePair[plan.id] != pair || plan.timing != .sharedStart {phasePair[plan.id]=nil}
        for rx in cards(plan) where !rx.running && console.operations[rx.id]==nil {
            let load=plan.members.first(where:{$0.id==rx.id})?.loadMask ?? 0
            if rx.liveLoad != load {rx.liveLoad=load}
            let next=pair.count==2 && plan.source==rx.id ? pair.last:nil
            let peerLoad=plan.members.first(where:{$0.id==next})?.loadMask ?? 0
            if rx.listenerLoad != peerLoad {rx.listenerLoad=peerLoad}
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
        analysisInputs[plan.id]=nil
        issue=nil
        reconcile(console)
    }
    /// The member edited in Devices is also the proposed
    /// pulse source. Never redirect a rate change from a disabled listener.
    func changeStream(_ id:FleetBinding,console:DeskFleetConsole,rate:RollingRate?=nil,window:Int?=nil) {
        let plan=console.selected
        guard !locked(console),plan.buffer==nil,plan.members.contains(where:{$0.id==id}),
              plan.source==nil || plan.source==id else {return}
        select(id,console:console)
        nextRates[plan.id]=nil
        console.change(id,rate:rate,window:window)
    }
    func choose(_ next:Mode,console:DeskFleetConsole,rolling:Bool=false) {
        let plan=console.selected
        guard !locked(console),next != mode(plan),plan.members.count>=2,
              next != .phase || plan.members.count==2 else {return}
        if next != .independent,plan.members.contains(where:{$0.loadMask != nil}),rolling || plan.members.count != 2 {
            issue=L("Switch all inputs to 1 MΩ before linking modules.")
            return
        }
        if rolling,next != .independent,plan.members.contains(where:{$0.liveInput != nil}) {
            issue=L("Choose dual input on each module before linking Live streams.")
            return
        }
        if !rolling,next != .independent,cards(plan).contains(where:{$0.io.oneChannel != nil}) {
            issue=L("Choose dual input on each module before linking hardware triggers.")
            return
        }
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
        reconcile(console)
    }
    private func restoreRates(_ plan:inout FleetPlan) {
        guard let old=independent.removeValue(forKey:plan.id) else {return}
        for i in plan.members.indices {
            if let saved=old[plan.members[i].id] {
                plan.members[i].rate=saved.rate
                plan.members[i].windowMiB=saved.windowMiB
                if plan.buffer==nil {plan.members[i].liveInput=saved.liveInput}
            }
        }
    }
    // The PFI owner may be selected in the Live draft for a direct handoff.
    // This never releases its reservation or enables hardware triggering on it.
    func canAdd(_ id:FleetBinding,console:DeskFleetConsole,rolling:Bool)->Bool {
        if console.selectable.contains(where:{$0.id==id}) {return true}
        return rolling && console.squareModules.contains(id) && console.operations[id]==nil &&
            console.usage().owners[id]==nil && console.rows.contains {$0.id==id && $0.state == .ready}
    }
    func toggle(_ id:FleetBinding,console:DeskFleetConsole,rolling:Bool=false) {
        guard !locked(console) else {return}
        let plan=console.selected
        if !plan.members.contains(where:{$0.id==id}) {
            guard canAdd(id,console:console,rolling:rolling) else {return}
        }
        console.toggle(id)
        if console.selected.members.count<2 && plan.timing == .sharedStart {
            console.edit {restoreRates(&$0)}
        } else if !rolling && console.selected.members.count>2 && plan.timing == .sharedStart {
            console.edit {$0.buffer = .init(segments:max(2,$0.buffer?.segments ?? 2),analog:true)}
        }
        phasePair[plan.id]=nil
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
        for m in plan.members where m.loadMask != nil {
            guard let row=console.rows.first(where:{$0.id==m.id}) else {return L("Driver service disconnected.")}
            if row.state == .fault || row.state == .unavailable {return row.detail}
            if let check=row.adcCheckNotice {return check.text}
            guard row.state == .ready,let rx=receivers[m.id],rx.liveLoad==m.loadMask else {
                return L("Prepare {0} for 50 Ω in Devices.",m.id.label)
            }
            if row.supportsRecordLoad && row.supportsLiveLoad {
                guard !rx.io.drives else {return L("Turn off panel outputs on {0} before a group run.",m.id.label)}
                continue
            }
            guard row.supportsLiveLoad && row.recordRing else {
                return L("{0} cannot use 50 Ω for this hardware trigger. Select 1 MΩ.",m.id.label)
            }
            guard mode(plan) == .independent,rx.listenerID==nil else {
                return L("Select independent acquisition to enable 50 Ω.")
            }
            if rx.io.oneChannel != nil {return L("For 50 Ω on {0}, choose dual input.",m.id.label)}
            if rx.io.bandwidth != 20 {return L("For 50 Ω on {0}, set bandwidth to 20 MHz.",m.id.label)}
            if rx.io.source != .local {return L("For 50 Ω on {0}, trigger on CH0 or CH1.",m.id.label)}
            guard rx.io.key==0 else {return L("For 50 Ω on {0}, restore the default trigger routing.",m.id.label)}
        }
        if let member=plan.members.first(where:{console.squareModules.contains($0.id)}) {
            return L("Turn off PFI 1 on {0} before hardware triggering.",member.id.label)
        }
        if mode(plan) != .independent,cards(plan).contains(where:{$0.io.oneChannel != nil}) {
            return L("Choose dual input on each module before linking hardware triggers.")
        }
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
                    return L("Phase sync needs two clock-capable modules initialized with cables disconnected. Use Devices to prepare them.")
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
    }
    func stop(_ plan:FleetPlan) {cards(plan).forEach {$0.halt()}}
    func stopAll() {receivers.values.forEach {$0.halt()}}
}
#endif
