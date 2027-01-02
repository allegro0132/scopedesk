#if PXIE_NATIVE_DESK && os(macOS)
import SwiftUI

// A snapshot is taken when arming, never in the DMA loop. Reserve half
// the reclaimable pages for other clients, and account for DMA/index cost
// and running groups within the coordinator's existing physical RAM cap.
enum LiveWindowBudget {
    static let key="scope.live.windowLimitMiB"
    static var available:Int {
        var stats=vm_statistics64()
        var count=mach_msg_type_number_t(MemoryLayout.size(ofValue:stats)/MemoryLayout<integer_t>.stride)
        let host=mach_host_self()
        defer {mach_port_deallocate(mach_task_self_,host)}
        let result=withUnsafeMutablePointer(to:&stats) { ptr in
            ptr.withMemoryRebound(to:integer_t.self,capacity:Int(count)) {
                host_statistics64(host,HOST_VM_INFO64,$0,&count)
            }
        }
        guard result==KERN_SUCCESS else {return min(FleetCoordinator.capacity,256<<20)}
        return (Int(stats.free_count)+Int(stats.inactive_count))*Int(vm_kernel_page_size)
    }
    static let choices=RollingMemory.sizes.filter {$0>=16}
    // Keep the old global preference as the default for unconfigured ports.
    static func key(for id:FleetBinding)->String {"\(key).P\(id.port)"}
    static func limit(for id:FleetBinding,defaults:UserDefaults = .standard)->Int {
        for name in [key(for:id),key] {
            let saved=defaults.integer(forKey:name)
            if choices.contains(saved) {return saved}
        }
        return 2048
    }
    static func fit(_ plan:FleetPlan,available:Int,remaining:Int,
                    limit:(FleetBinding)->Int = {LiveWindowBudget.limit(for:$0)})->FleetPlan? {
        guard plan.buffer==nil,!plan.members.isEmpty else {return plan}
        let budget=min(remaining,available/2)
        let caps=plan.members.map {limit($0.id)}
        let shared=plan.timing == .sharedStart ? caps.min():nil
        var result=plan
        // Lower the common ceiling under pressure without enlarging small rings.
        for size in RollingMemory.sizes.reversed() {
            for i in result.members.indices {
                let window=min(size,shared ?? caps[i])
                guard window>=result.members[i].rate.minimumWindowMiB else {return nil}
                result.members[i].windowMiB=window
            }
            if result.reservedBytes<=budget {return result}
        }
        return nil
    }
}

struct DeskStreamRate:View {
    let state:DeskScopeCapture
    // Report the common baseline of the live inputs, independent of focus
    // and of Auto Setup suggestions for a later acquisition.
    static func displayedRate(_ members:[FleetPlan.Member])->RollingRate? {
        members.map(\.rate).min {$0.samplesPerSecond<$1.samplesPerSecond}
    }
    private func retainedTime(_ seconds:Double)->some View {
        Label(compact(seconds,"s"),systemImage:"clock.arrow.circlepath")
            .font(mono(11)).foregroundStyle(DeskColor.muted).help(L("Retained time"))
            .accessibilityIdentifier("scope.stream.history")
    }
    var body:some View {
        let plan=state.plan
        if let id=plan.source ?? state.current,let member=plan.members.first(where:{$0.id==id}) {
            let finished=state.console.running[plan.id]?.finished ?? []
            let members=plan.members.filter {!finished.contains($0.id)}
            let rate=Self.displayedRate(members) ?? member.rate
            let mixed=members.contains {$0.rate != rate}
            let details=mixed ? members.map {$0.id.label+" · "+compact($0.rate.samplesPerSecond,"S/s",digits:5)}.joined(separator:"\n")+"\n":""
            let switching=state.console.changingRate[plan.id] != nil
            let rates=state.console.streamRates(plan)
            HStack(spacing:8) {
                if let held=state.stoppedHistory {
                    // The proposed clock can already differ from the clock
                    // used by the retained samples.
                    retainedTime(Double(held.count)/held.rate)
                } else if let memory=state.active ?? state.recording?.memory {
                    TimelineView(.periodic(from:.now,by:0.5)) {_ in
                        let peers=state.shared ? plan.members.compactMap {state.console.running[plan.id]?.memories[$0.id]}:[]
                        let seconds=Double(memory.retained(with:peers)?.retained ?? 0)/memory.nominalBytesPerSecond
                        retainedTime(seconds)
                    }
                }
                Menu {
                    ForEach(rates,id:\.self) {choice in
                        Button {
                            state.scope.setStreamRate(choice,plan:plan,console:state.console,desk:state.desk)
                        } label:{
                            let title=compact(choice.samplesPerSecond,"S/s",digits:5)
                            if !mixed && choice==rate {Label(title,systemImage:"checkmark")}
                            else {Text(verbatim:title)}
                        }
                    }
                } label:{
                    Text(verbatim:compact(rate.samplesPerSecond,"S/s",digits:5)).font(mono())
                }.menuStyle(.borderlessButton).fixedSize()
                    .disabled(rates.isEmpty || switching || (state.running && (!(state.console.running[plan.id] is DeskRateRun) ||
                        state.console.keeping.contains(plan.id) || state.desk.continuous != nil ||
                        state.desk.liveSaving || members.isEmpty)))
                    .help(details+L("Changing rate starts a new RAM history for affected modules."))
                    .accessibilityIdentifier("scope.stream.rate")
            }
        }
    }
}

extension DeskScopeGroup {
    // Use the requested window, not a decimated or asynchronously published
    // analysis page. Independent readers share the newest sample as time zero.
    static func liveViewport(_ source:ScopeViewport,from:RollingRate,to:RollingRate,
                             capacity:Int)->ScopeViewport {
        var result=ScopeViewport(0..<capacity)
        let ratio=to.samplesPerSecond/from.samplesPerSecond
        let behind=source.bounds.upperBound-source.range.upperBound
        let tail=Int((Double(behind)*ratio).rounded())
        let count=max(2,Int((Double(source.range.count)*ratio).rounded()))
        result.set(first:capacity-tail-count,count:count)
        return result
    }

    // Keep the old panel live until the new pin owns a decoded first page.
    // Never retag the old model: equal clocks can have identical channel names.
    func selectLive(_ input:ScopeInput,console:DeskFleetConsole,view:ScopeTransfer?=nil) {
        let plan=console.selected
        let prior=analysisInput(plan,rolling:true)
        guard let run=console.running[plan.id] as? DeskRateRun else {
            transfer=view
            inspect(input,console:console)
            return
        }
        run.focusTask?.cancel()
        run.opening=nil
        guard prior?.card != input.card else {inspect(input,console:console);return}
        let rings=run.memories
        guard let memory=rings[input.card],memory.activeInputs.contains(input.channel),
              console.changingRate[plan.id]==nil else {return}
        var handoff=view
        var navigation:ScopeViewport?
        if let prior,displayedCard==prior.card,displayedRolling,let desk=displayedDesk,
           let source=rings[prior.card],desk.livePort==prior.card.port {
            rememberVertical(desk)
            let capacity=desk.liveWindowSamples(capacityBytes:memory.capacity,bytesPerSample:memory.bytesPerSample)
            navigation=Self.liveViewport(desk.horizontalView,from:source.rate,to:memory.rate,capacity:capacity)
            if handoff==nil,let grid=desk.liveGrid?.axis {
                handoff=ScopeTransfer(from:desk,grid:grid,plan:plan,to:input,rolling:true)
            }
            handoff?.transferredLiveWindow=true
        }
        let ordered=plan.ordered
        let shared=plan.timing == .sharedStart
        let group=shared ? DeskFeed.Group(memories:ordered.compactMap {rings[$0.id]},members:ordered,focus:input.card):nil
        guard group?.matches(memory) != false else {return}
        let requested=console.liveWindows[plan.id]
        run.focusTask=Task { [weak self,weak run,weak console] in
            guard let self,let run,let console else {return}
            let model=DeskModel(liveSamples:requested ?? 65536,keepsRecentFrames:false)
            model.livePort=input.card.port
            let feed=DeskFeed.rolling(memory,shared && input.card != plan.source ? "B":"A")
            model.prepareHistory(feed)
            let count=model.liveWindowSamples(capacityBytes:memory.capacity,bytesPerSample:memory.bytesPerSample)
            for _ in 0..<12 {
                guard !Task.isCancelled,console.selected==plan,console.running[plan.id]===run else {return}
                let n=min(count,262144,memory.progress.samples)
                if n>0,!memory.previewBacklogged,
                   (try? await model.updateFeed(feed,samples:n,estimate:true,after:nil,group:group)) != nil {
                    model.setAnalysisWindow(count,memory:memory,remember:false)
                    if let navigation {model.historyView=navigation}
                    if (count>n && memory.progress.samples>=count) || (navigation?.travel ?? 0)>0 {
                        await model.refreshHistory(memory,group:group)
                    }
                    if !shared {
                        let traces=plan.members.compactMap {member -> ScopeTrace? in
                            guard let ring=rings[member.id] else {return nil}
                            let p=ring.progress
                            return p.samples>0 ? .stream(member,ring,p):nil
                        }
                        if let trace=traces.first(where:{$0.card==input.card}),
                           let grid=ScopeGrid(model,trace:trace,shared:false) {
                            let others=ScopeScene(traces:traces.filter {$0.card != input.card},
                                timing:L("Independent · newest sample per module"))
                            let sampler=ScopeSampler()
                            let gate=model.gateRange
                            let span=ScopeSpan(lower:grid.time(gate.lowerBound),upper:grid.time(gate.upperBound))
                            if let lines=try? await sampler.read(others,window:grid.display) {
                                let stats=(try? await sampler.metrics(others,gate:span)) ?? [:]
                                model.openingPeers=ScopePeers(grid:grid,lines:lines,timing:others.timing,
                                    stats:stats,frame:model.page.id,window:grid.display)
                            }
                        }
                    }
                    break
                }
                try? await Task.sleep(nanoseconds:16_000_000)
            }
            guard !Task.isCancelled,console.selected==plan,console.running[plan.id]===run,
                  console.changingRate[plan.id]==nil,console.liveWindows[plan.id]==requested,
                  analysisInput(plan,rolling:true)==prior else {return}
            let current=run.memories
            guard rings.allSatisfy({current[$0.key]===$0.value}) else {return}
            guard model.serial>1 else {issue=L("Waiting for samples…");return}
            run.opening=(memory,model)
            transfer=handoff
            issue=nil
            inspect(input,console:console)
        }
    }
}

/// Acquisition state for the ordinary Live page. A group changes the set
/// of RAM readers and the inspector, never the choice of scope workspace.
@MainActor struct DeskScopeCapture {
    let desk:DeskModel
    let console:DeskFleetConsole
    let scope:DeskScopeGroup
    let hardware:Bool
    let switchTrigger:()->Void
    var plan:FleetPlan {console.selected}
    // The focused analysis page must not cross a pin, data source, or
    // trigger role. The selected channel can change in place.
    struct Identity:Hashable {
        let group:UUID
        let hardware:Bool
        let pins:[FleetBinding]
        let source,reader:FleetBinding?
        let run:ObjectIdentifier?
        let recording:UUID?
    }
    var identity:Identity {
        .init(group:plan.id,hardware:hardware,pins:plan.members.map(\.id),source:plan.source,
              reader:current,run:console.running[plan.id].map(ObjectIdentifier.init),recording:hardware && plan.members.count<=2 ? nil:(capture?.id ?? frozen?.id))
    }
    var running:Bool {console.inUse(plan.id) || (!hardware && scope.softwareEntry?.plan.id==plan.id)}
    var shared:Bool {plan.timing == .sharedStart}
    var current:FleetBinding? {scope.analysisInput(plan,rolling:!hardware)?.card}
    var capture:DeskFleetConsole.Item? {console.displayedRecording}
    var frozen:DeskFleetConsole.Freeze? {hardware || capture != nil ? nil:console.frozen}
    var frozenClip:DeskFeed.Clip? {current.flatMap {frozen?.clips[$0]}}
    var stoppedHistory:LiveHistoryRange? {
        guard !hardware,!running,let current else {return nil}
        if let capture,case .live(let live)=capture.capture {return LiveHistoryRange(live,card:current)}
        return frozen.flatMap {LiveHistoryRange($0.live,card:current)}
    }
    // A zoomed or strided preview can be much shorter than the analysis
    // window. Reuse the sealed ring in that case, without decoding it all.
    var frozenWindow:RollingMemory? {
        guard frozen != nil,reviewed==nil,let history=stoppedHistory,
              let requested=console.liveWindows[plan.id],
              frozenClip?.frame.count != min(requested,history.count) else {return nil}
        return history.recording.memory
    }
    var reviewed:Range<Int>? {
        guard let saved=scope.reviewedWindow,saved.id==(capture?.id ?? frozen?.id),let history=stoppedHistory else {return nil}
        return history.window(samples:saved.samples,secondsBehind:saved.secondsBehind)
    }
    func review(_ range:Range<Int>) {
        guard let key=capture?.id ?? frozen?.id,let history=stoppedHistory else {return}
        scope.reviewedWindow=(key,history.secondsBehind(range),range.count)
    }
    private var rollingRun:DeskRateRun? {hardware ? nil:console.running[plan.id] as? DeskRateRun}
    func makeAnalysis()->DeskModel {
        if let run=rollingRun,let opening=run.opening,active===opening.memory {
            run.opening=nil
            return opening.model
        }
        return DeskModel(liveSamples:console.liveWindows[plan.id] ?? 65536,keepsRecentFrames:false)
    }
    func selectWindow(_ n:Int,memory:RollingMemory,analysis:DeskModel) {
        guard active===memory else {return}
        analysis.setAnalysisWindow(n,memory:memory)
        if analysis.analysisSamples==n {console.rememberLiveWindow(n,group:plan.id)}
    }
    var active:RollingMemory? {current.flatMap {console.running[plan.id]?.memories[$0]}}
    var recording:SD200LiveRecording? {
        guard let item=capture,case .live(let data)=item.capture else {return nil}
        return data.tracks.first {$0.id==current}?.recording
    }
    var historySelection:Double {
        guard let saved=scope.rollingPosition,capture?.id==saved.id,let recording,recording.groups>1 else {return 1}
        let duration=Double((recording.groups-1)*recording.memory.samplesPerGroup)/recording.memory.rate.samplesPerSecond
        return max(0,min(1,1-saved.secondsBehind/duration))
    }
    func rememberHistory(_ value:Double) {
        guard (0...1).contains(value),let key=capture?.id,let recording,recording.groups>1 else {return}
        scope.rollingPosition=(key,(1-value)*Double((recording.groups-1)*recording.memory.samplesPerGroup)/recording.memory.rate.samplesPerSecond)
    }
    var rate:RollingRate {plan.members.first {$0.id==current}?.rate ?? .mb80}
    var role:String {shared && current != plan.source ? "B":"A"}
    // Leave a separately leased PFI output running when only other slots
    // are selected. A different service on the same slot is not a peer.
    enum Route {case group,direct,unavailable}
    static func route(_ plan:FleetPlan,output:FleetBinding?,directReady:Bool)->Route {
        if let output,!plan.members.isEmpty,plan.buffer==nil,plan.members.allSatisfy({
            let pin=$0.id
            return pin.valid && output.valid && pin.bdf != output.bdf &&
                pin.switchID==output.switchID && pin.controller==output.controller &&
                pin.port != output.port && pin.registryID != output.registryID && pin.serviceID != output.serviceID
        }) {return .group}
        return directReady ? .direct:.unavailable
    }
    private var route:Route {
        guard desk.squareSource != nil else {return console.squareModules.isEmpty ? .group:.unavailable}
        if desk.hasModuleOutputs && !console.squareModules.isEmpty {
            let overlap=console.squareModules.intersection(plan.members.map(\.id))
            if overlap.isEmpty {return .group}
            guard !hardware,plan.buffer==nil,overlap.allSatisfy({
                desk.squareIsActive(DeskLiveGroup.roles[$0.port] ?? $0.label)
            }) else {return .unavailable}
            return .group
        }
        guard !hardware else {return .unavailable}
        return Self.route(plan,output:desk.independentSquareModule,directReady:desk.readyDirectCommand(plan) != nil)
    }
    var blocked:String? {
        if plan.members.isEmpty {return L("Select one or more modules.")}
        if hardware && (plan.buffer?.analog != true || !shared || plan.members.count<3) {
            return L("Select an analog source and two or more listeners.")
        }
        if !hardware && plan.buffer != nil {return L("Choose a rolling group or switch to hardware trigger.")}
        var minimum=plan
        if !hardware && !running {
            for i in minimum.members.indices {minimum.members[i].windowMiB=minimum.members[i].rate.minimumWindowMiB}
        }
        if let reason=console.reason(minimum) {return reason}
        // A running software group drives PFI through its own ring. It
        // cannot acquire a second launch lease while that ring is active.
        // Only test the launch route before starting, never as a fault probe.
        if !console.inUse(plan.id) && route == .unavailable {return L("Stop PFI 1 or select a compatible Live group.")}
        return nil
    }
    var canStart:Bool {
        !running && blocked==nil && !desk.locked && !desk.readingTables && !desk.devicesSleeping &&
            !desk.replacingDriver && !scope.anyRunning && !desk.squareStopping && desk.continuous==nil
    }
    func start(onReady:(()->Void)?=nil) {
        guard canStart else {return}
        if !hardware {
            scope.applyRates(console)
            guard let next=LiveWindowBudget.fit(plan,available:LiveWindowBudget.available,
                remaining:FleetCoordinator.capacity-console.usage(replacing:plan.id).ramBytes) else {
                console.message=L("Reduce the total RAM window for the active groups")
                return
            }
            if next != plan {console.edit {$0=next}}
        }
        guard canStart else {return}
        switch route {
        case .group:console.start(outputs:desk,onReady:onReady)
        case .direct:
            guard desk.useDirectPlan(plan) else {return}
            desk.startLive()
            if desk.liveActive != nil {onReady?()}
        case .unavailable:return
        }
    }
    func stop() {
        scope.cancelLive()
        desk.continuous?.finish()
        console.stop(plan.id)
    }
    /// Consume once, after the previous owner has released its cards. A
    /// cancellation or a replaced binding cannot turn into a delayed start.
    func startOnEntry(_ entry:DeskScopeGroup.Entry) async {
        guard scope.softwareEntry==entry else {return}
        defer {if scope.softwareEntry==entry {scope.cancelLive()}}
        guard !hardware,!desk.hardwareCanvas,desk.showingLive,desk.groupStream,desk.playback==nil,
              desk.liveActive==nil,desk.liveRecording==nil,plan==entry.plan,!scope.configuring else {return}
        let inventory=desk.devices.observation
        var expected=entry.plan
        if expected.members.isEmpty {
            guard let cards=inventory.status?.cards,!cards.isEmpty,
                  await scope.discover(console,desk:desk,force:true),
                  !Task.isCancelled,scope.softwareEntry==entry,plan.id==entry.plan.id,
                  plan.members.count==cards.count,cards.allSatisfy({card in
                      plan.members.contains {$0.id.port==card.port && $0.id.registryID==card.registryID &&
                          $0.id.serviceID==card.serviceID}
                  }) else {return}
            expected=plan
        }
        let pins=expected.members.map(\.id)
        if console.rows.contains(where:{pins.contains($0.id) && $0.state == .cold}) {
            guard let cards=inventory.status?.cards,scope.softwareEntry==entry,!Task.isCancelled,
                  pins.allSatisfy({pin in cards.contains {
                      $0.port==pin.port && $0.registryID==pin.registryID && $0.serviceID==pin.serviceID &&
                      SD200Target.supportsPassive($0.probe)
                  }}) else {return}
            await console.initializeLive()
        }
        guard !Task.isCancelled,scope.softwareEntry==entry,plan==expected,desk.devices.observation==inventory,
              !desk.hardwareCanvas,desk.showingLive,desk.groupStream,desk.playback==nil,
              !desk.showingFleet,!scope.configuring,!console.inUse(plan.id),plan.buffer==nil else {return}
        scope.cancelLive()
        if canStart {start()}
    }
    func configure() {
        scope.reconcile(console)
        guard !running else {return}
        if hardware,plan.members.count>2,shared,plan.buffer?.analog != true {
            console.edit {$0.buffer = .init(segments:2,analog:true)}
        }
    }
    func scene(segment:Int)->ScopeScene? {
        if let item=capture,case .buffer(let data)=item.capture {
            let traces=data.tracks.compactMap {ScopeTrace.segment($0,segment,key:item.id)}
            return ScopeScene(traces:traces,timing:L("Shared event · sample phase unverified"))
        }
        if let frozen,reviewed==nil,frozenWindow==nil {
            let traces=plan.members.compactMap {member -> ScopeTrace? in
                guard let frame=frozen.clips[member.id]?.frame else {return nil}
                return ScopeTrace(card:member.id,clock:.init(samples:frame.count,stepNS:1e9/member.rate.samplesPerSecond,
                    zero:Double(frame.count-1),latest:true),lanes:frame.channels,inputs:member.liveInput.map {[$0]} ?? [0,1],revision:frozen.id,frozen:frame)
            }
            return ScopeScene(traces:traces,timing:L("Stopped"),warning:traces.count != plan.members.count)
        }
        let memories:[FleetBinding:RollingMemory]
        if let run=console.running[plan.id] {memories=run.memories}
        else if let frozen {
            memories=Dictionary(uniqueKeysWithValues:frozen.live.tracks.map {($0.id,$0.recording.memory)})
        }
        else if let item=capture,case .live(let data)=item.capture {
            memories=Dictionary(uniqueKeysWithValues:data.tracks.map {($0.id,$0.recording.memory)})
        } else {memories=[:]}
        func blank(_ member:FleetPlan.Member)->ScopeTrace {
            let n=hardware ? FullAnalogRecord.groups*2:member.windowMiB<<(member.liveInput==nil ? 18:19)
            let step=hardware ? 0.4:1e9/member.rate.samplesPerSecond
            return .init(card:member.id,clock:.init(samples:n,stepNS:step,zero:Double(hardware ? n/2:n-1),latest:!hardware),lanes:[],
                         inputs:hardware ? [0,1]:(member.liveInput.map {[$0]} ?? [0,1]))
        }
        if memories.isEmpty {
            return .init(traces:plan.members.map(blank),timing:hardware ? L("Hardware REF"):L("Rolling memory"))
        }
        let progress=memories.mapValues(\.progress)
        var common:RollingMemory.Progress?
        if shared {
            guard plan.members.count==progress.count else {return nil}
            for p in progress.values {
                if let old=common {
                    guard let both=old.intersection(p),both.retained>0 else {return nil}
                    common=both
                } else {common=p}
            }
        }
        let traces=plan.members.compactMap {member -> ScopeTrace? in
            guard let memory=memories[member.id],let p=common ?? progress[member.id],p.retained>0 else {
                return shared ? nil:blank(member)
            }
            return .stream(member,memory,p)
        }
        guard !shared || traces.count==plan.members.count else {return nil}
        let text=shared ? L("Shared start · common retained interval"):
            plan.members.count>1 ? L("Independent · newest sample per module"):L("Rolling memory")
        return ScopeScene(traces:traces,timing:text)
    }
}

// Capture the ring, its clock and the counters together on every tick.
// Reading a mutable producer inside ForEach leaves SwiftUI free to reuse
// the row for an unchanged binding, even after a clock change swaps rings.
struct DeskStreamReading:Identifiable {
    let id:FleetBinding
    let progress:RollingMemory.Progress
    let seconds:Double
    let finished:Bool
    let failure:String?

    static func snapshot(_ run:any FleetPreview,order:[FleetBinding])->[Self] {
        let memories=run.memories,done=run.finished,failures=run.failures
        return order.compactMap {id in
            guard let memory=memories[id] else {return nil}
            let progress=memory.progress
            return Self(id:id,progress:progress,seconds:Double(progress.retained)/memory.nominalBytesPerSecond,
                        finished:done.contains(id),failure:failures[id])
        }
    }

    static func frozen(_ live:FleetRecording)->[Self] {
        // The sealed counters keep the final measured rate, independent of wall time since STOP.
        let memories=Dictionary(uniqueKeysWithValues:live.tracks.map {($0.id,$0.recording.memory)})
        return live.plan.ordered.compactMap {member in
            guard let memory=memories[member.id] else {return nil}
            let progress=memory.progress
            return Self(id:member.id,progress:progress,seconds:Double(progress.retained)/memory.nominalBytesPerSecond,
                        finished:true,failure:nil)
        }
    }

    var warning:String? {
        if let failure {return failure}
        guard let lag=progress.backlog else {return nil}
        if lag.tripped {
            return finished ? L("Stopped at the backlog limit. The verified history is available. Try a lower rate."):
                L("Onboard backlog reached 128 MiB. Finishing this window…")
        }
        return lag.latestBytes>=RollingBacklog.warning
            ? L("Readout is falling behind. Live requests a stop at 128 MiB to protect history."):nil
    }
}

private struct DeskStreamMeters:View {
    let readings:[DeskStreamReading]
    let stop:((FleetBinding)->Void)?
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            ForEach(readings) {row in
                let progress=row.progress,id=row.id
                HStack(spacing:5) {
                    Text(verbatim:id.label).fixedSize()
                    Text(verbatim:compact(row.seconds,"s")).font(mono(11))
                        .frame(width:56,alignment:.trailing)
                        .accessibilityIdentifier("scope.stream.retained.\(id.port)")
                    ProgressView(value:Double(progress.retained),total:Double(progress.capacity))
                        .frame(minWidth:16,maxWidth:.infinity).layoutPriority(-1)
                    Text(verbatim:String(format:"%.1f MB/s",progress.throughput)).font(mono(11))
                        .frame(width:70,alignment:.trailing)
                        .accessibilityIdentifier("scope.stream.throughput.\(id.port)")
                    ZStack {
                        if row.finished {
                            Text(stop == nil ? L("Frozen"):L("Stopped")).font(.caption)
                                .foregroundStyle(DeskColor.muted)
                                .accessibilityIdentifier("scope.stream.stopped.\(id.port)")
                        } else if let stop {
                            Button(L("Stop module")) {stop(id)}
                                .accessibilityIdentifier("scope.stream.stopModule.\(id.port)")
                        } else {
                            Text(L("Running")).font(.caption).foregroundStyle(DeskColor.muted)
                        }
                    }.frame(width:78)
                }.frame(height:24).lineLimit(1).minimumScaleFactor(0.85)
                if let message=row.warning {
                    Text(verbatim:message).font(.callout).foregroundStyle(DeskColor.amber)
                        .accessibilityIdentifier("scope.stream.warning.\(id.port)")
                }
            }
        }
    }
}

/// Controls embedded in the Acquire or Trigger tab of DeskInspector.
struct DeskScopeAcquisition:View {
    let captureState:DeskScopeCapture
    @Binding var segment:Int
    @Binding var page:Int
    private var console:DeskFleetConsole {captureState.console}
    private var scope:DeskScopeGroup {captureState.scope}
    private var plan:FleetPlan {captureState.plan}
    private var running:Bool {captureState.running}
    private var shared:Bool {captureState.shared}
    private var hardware:Bool {captureState.hardware}
    private var capture:DeskFleetConsole.Item? {captureState.capture}
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            if !running,let last=console.records.last {
                recordings(last)
                Divider()
            }
            if let notice=console.notice ?? console.groupIssues[plan.id] ?? captureState.blocked {
                Text(verbatim:notice).font(.callout).foregroundStyle(DeskColor.amber)
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            }
            if hardware {joint}
            else if plan.buffer != nil {
                Button(L("Use rolling memory")) {console.edit {$0.buffer=nil}}.disabled(running)
            } else if let run=console.running[plan.id] {
                TimelineView(.periodic(from:.now,by:0.5)) {_ in
                    DeskStreamMeters(readings:DeskStreamReading.snapshot(run,order:plan.ordered.map(\.id)),
                                     stop:shared ? nil:{run.stop($0)})
                }
            } else if let frozen=captureState.frozen {
                DeskStreamMeters(readings:DeskStreamReading.frozen(frozen.live),stop:nil)
            }
            ForEach(console.plans.filter {$0.id != plan.id}) {other in
                Button(L("Stop {0}",other.name)) {console.stop(other.id)}
            }
        }
    }

    private func recordings(_ last:DeskFleetConsole.Item)->some View {
        let current=capture
        return VStack(alignment:.leading,spacing:6) {
            if let item=current {
                let matching=console.records.reversed().filter {$0.capture.plan==plan}
                if matching.count>1 {
                    Picker(L("Current recording"),selection:Binding(get:{item.id},set:{console.shown=$0})) {
                        ForEach(matching) {entry in
                            Text(verbatim:"#\(entry.number) · \(entry.sizeMiB) MiB").tag(entry.id)
                        }
                    }.pickerStyle(.menu).accessibilityIdentifier("scope.recording")
                } else {
                    Label(L("Current #{0} · {1} MiB",item.number,item.sizeMiB),
                          systemImage:"memorychip").monospacedDigit()
                }
            }
            Text(verbatim:console.recordingSummary).font(.caption).monospacedDigit()
                .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            Button(L("View recordings…")) {
                console.shown=(current ?? last).id
                scope.panel = .recordings
            }.accessibilityIdentifier("scope.recordings")
        }
    }
    private func edge<T>(_ member:FleetPlan.Member,_ key:WritableKeyPath<FleetPlan.Edge,T>)->Binding<T> {
        Binding(get:{(member.edge ?? .zero)[keyPath:key]},set:{value in
            console.editEdge(member.id) {$0[keyPath:key]=value}
        })
    }
    @ViewBuilder private var joint:some View {
        if let spec=plan.buffer,let source=plan.ordered.first {
            Text(verbatim:source.id.label+" → PXI_Trig0 → "+plan.ordered.dropFirst().map(\.id.label).joined(separator:", "))
                .font(mono(12,.semibold)).foregroundStyle(DeskColor.accent)
            Text(L("One analog source, all listeners armed first. Fixed full-rate segments."))
                .font(.caption).foregroundStyle(DeskColor.muted)
            if let run=console.running[plan.id] {DeskFleetBufferProgress(run:run)}
            VStack(alignment:.leading,spacing:10) {
                Picker(L("Trigger source"),selection:edge(source,\.input)) {
                    Text(verbatim:"CH 0").tag(0)
                    Text(verbatim:"CH 1").tag(1)
                }
                Picker(L("Edge"),selection:edge(source,\.rising)) {
                    Text(L("Rising")).tag(true)
                    Text(L("Falling")).tag(false)
                }.pickerStyle(.segmented).labelsHidden()
                let setting=source.edge ?? .zero
                let preset=console.rows.first {$0.id==source.id}?.front ?? console.preset(source.id)
                Stepper(L("Trigger level")+"  "+(setting.choice(preset)?.levelText ?? "—")+" mV",
                        value:edge(source,\.steps),in:-100...100)
                Picker(L("Record count"),selection:Binding(get:{spec.segments},set:{n in
                    console.edit {$0.buffer?.segments=n}
                })) {
                    ForEach([2,4,8,16],id:\.self) {n in Text(verbatim:String(n)).tag(n)}
                }
                Text(verbatim:"2.5 GS/s/ch  ·  "+sampleCountText(FullAnalogRecord.groups*2)).font(mono(11))
            }.disabled(running)
            if capture != nil {
                Stepper(L("Page")+"  \(page) / \(FullAnalogFile.pages)",value:$page,in:1...FullAnalogFile.pages)
                Picker(L("Segment"),selection:$segment) {
                    ForEach(0..<spec.segments,id:\.self) {index in Text(verbatim:String(index+1)).tag(index)}
                }
            }
        }
    }
}
#endif
