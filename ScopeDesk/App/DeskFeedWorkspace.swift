import SwiftUI

/// The acquisition model owns the driver and stop controls. A separate
/// analysis model keeps the inspector usable while that hardware is busy.
struct DeskFeedWorkspace:View {
    @ObservedObject var analysis:DeskModel
    @ObservedObject var language:DeskLanguage
    let source:DeskFeed?
    let name:String
    var hardwareButton:AnyView?=nil
    let actions:AnyView
    let controls:AnyView
    @Binding var held:Bool
    @Binding var estimate:Bool
    var liveOwner: DeskModel? = nil
    var selectedSamples:Int?=nil
    var analysisMenu:AnyView?=nil
    var sampleRateMenu:AnyView?=nil
    var link:ScopeLiveLink?=nil
    var hardwareControls:AnyView?=nil
    var waitingControls:AnyView?=nil
    @State private var setupTask: Task<Void,Never>?
    @State private var samples=8192
    @State private var failure:String?
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts

    private var query:DeskFeedReader.Query? {reader?.query}
    private var reader:DeskFeedReader? {
        guard let source else {return nil}
        var reader=DeskFeedReader(source:source,samples:samples,estimate:estimate,held:held)
        #if PXIE_NATIVE_DESK && os(macOS)
        if case .rolling(let memory,_)=source,let link,link.plan.timing == .sharedStart {
            // Never let a partially replaced group fall through to a solo read.
            guard let group=link.sharedReader,group.matches(memory) else {return nil}
            reader.group=group
        }
        reader.selectedSamples=selectedSamples
        #endif
        return reader
    }
    private var fixed:Bool {reader?.fixed ?? true}
    private var receiving:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        if link?.running==false {return false}
        #endif
        if fixed {return false}
        return !held && analysis.pcmBus==nil
    }

    private var isStream:Bool {
        if case .clip=source {return true}
        if case .stream=source {return true}
        return false
    }

    private var acquisition:some View {
        VStack(alignment:.leading,spacing:14) {
            controls
            if let source,!isStream && source.liveInitialSpan == nil {
                Picker(L("Samples per input"),selection:$samples) {
                    ForEach(DeskFeed.pageSizes,id:\.self) {Text(String($0)).tag($0)}
                }.disabled(held)
            }
            WaveformUnitPicker()
            if let scale=analysis.adcScale(analysis.primary), !scale.units.contains(preference) {
                Text(L("Displayed on this input: {0}",scale.resolved(preference).rawValue))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
        }
    }

    var body:some View {
        VStack(spacing:0) {
            DeskLiveStage(analysis:analysis,language:language,name:name,navigation:hardwareButton,
                actions:actions,link:link,receiving:receiving,hold:receiving ? $held:nil,
                analysisMenu:analysisMenu,sampleRateMenu:sampleRateMenu,controls:AnyView(acquisition),setupAction:setupOnce,
                hardwareControls:hardwareControls,waitingControls:waitingControls)
            .onAppear {
                #if PXIE_NATIVE_DESK && os(macOS)
                if let owner=liveOwner {
                    if let plot=owner.triggerPlot,analysis.canSelectPlot(plot) {analysis.plot=plot}
                    analysis.inspector=owner.triggerTab ?? (link?.rolling==false || owner.showSoftwareTriggerOnReturn ? 1:0)
                    owner.showSoftwareTriggerOnReturn=false
                }
                #endif
            }
            if let warning=failure ?? analysis.analysisError {
                Text(warning).font(.callout).foregroundStyle(DeskColor.amber).lineLimit(2).padding(6)
            }
        }
        .task(id:query) {
            guard let reader else {return}
            #if PXIE_NATIVE_DESK && os(macOS)
            // The reader task can precede the nested plot's onAppear.
            // Bind the first snapshot, including its title and export metadata.
            analysis.livePort=link?.focus?.port
            #endif
            await reader.follow(analysis,wiring:fixed || link != nil ? nil:liveOwner?.devices.liveConnections) {failure=$0}
        }
        #if PXIE_NATIVE_DESK && os(macOS)
        .onChange(of:analysis.page.id) { _ in
            if case .rolling(let memory,_)=source,let link,let card=link.focus,analysis.serial>1 {
                link.console.displayed(analysis.frame,card:card,memory:memory)
            }
        }
        #endif
        .onChange(of:query) { _ in setupTask?.cancel() }
        .onDisappear { setupTask?.cancel() }
        .task(id:analysis.key) {
            if analysis.serial>1 && analysis.current==nil {await analysis.refreshForView()}
        }
        .alert("ScopeDesk",isPresented:Binding(get:{analysis.error != nil},set:{if !$0 {analysis.error=nil}})) {
            Button(L("OK")) {analysis.error=nil}
        } message:{Text(analysis.error ?? "")}
    }

    private func setupOnce() {
        setupTask?.cancel()
        setupTask = Task { @MainActor in
            #if PXIE_NATIVE_DESK && os(macOS)
            if let link,link.rolling,!held,case .rolling(let memory,_)=source,let id=link.focus {
                let plan=link.plan
                guard let run=link.console.running[plan.id],run.memories[id]===memory else {return}
                let ids=plan.source==nil ? [id]:plan.members.map(\.id)
                let versions=link.console.rows.filter {ids.contains($0.id)}.map(\.version)
                guard versions.count==ids.count else {return}
                let choices=link.console.streamRates(plan,on:id)
                guard !choices.isEmpty else {return}
                guard let result=await analysis.setupOnce(memory:memory,rates:choices,shared:link.rollingGroup),!Task.isCancelled,
                      let rate=result.nextRate,link.console.running[plan.id]===run,
                      link.plan==plan,link.focus==id else {return}
                link.scope.suggest(rate,for:id,in:plan)
                return
            }
            #endif
            guard case .rolling(let memory,_) = source, !held, let owner = liveOwner,
                  owner.liveActive === memory else {
                await analysis.setupOnce()
                return
            }
            let target = owner.liveTarget
            let choices = RollingRate.choices(paired:memory.companion != nil,version:target?.version)
                .filter { target?.liveAvailable(card:owner.liveCard,rate:$0) == true }
            guard let result = await analysis.setupOnce(memory:memory,rates:choices),
                  !Task.isCancelled, owner.liveActive === memory else {return}
            if let rate = result.nextRate { owner.liveRate = rate }
        }
    }
}

struct DeskStreamWorkspace:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var language:DeskLanguage
    let monitor:SD200StreamMonitor
    let run:DeskTransfer
    @StateObject private var analysis=DeskModel()
    @State private var held=false
    @State private var estimate=true
    @State private var card="A"
    @State private var overview=false

    private var actions:some View {
        HStack {
            Button {overview.toggle()} label:{
                Label(overview ? L("Analyze"):L("Overview"),systemImage:overview ? "chart.xyaxis.line":"waveform")
            }
            if !overview {
                Button {held.toggle()} label:{
                    Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                }.disabled(analysis.serial==1)
            }
            Button(role:.destructive) {desk.stop()} label:{
                Label(L("Stop"),systemImage:"stop.fill")
            }.disabled(desk.sdStopping || monitor.handoff?.receiving==true).keyboardShortcut("r")
        }
    }

    private var controls:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(run.label).font(.headline)
            if run.action == .duo {
                Picker(L("Input module"),selection:$card) {
                    Text("A").tag("A")
                    Text("B").tag("B")
                }.pickerStyle(.segmented).disabled(held)
                Text(run.timing == .sharedStart ? L("Shared start requested on PXI_Trig0. Sample phase is unverified."):
                    L("Independent starts. Matching window or record numbers do not align the sample clocks."))
                    .font(.caption).foregroundStyle(DeskColor.amber)
            }
            TimelineView(.periodic(from:.now,by:0.25)) { _ in
                if let volume=monitor.volume {
                    ProgressView(value:volume.fraction)
                    Text(DeskStreamPlan.storage(volume.bytes)+" / "+DeskStreamPlan.storage(volume.target))
                        .monospacedDigit()
                }
            }
        }
    }

    var body:some View {
        VStack(spacing:0) {
            if overview {
                HStack {DeskNavigation(desk:desk);Text(run.label);Spacer();actions}.padding(16)
                DeskTransferWorkspace(run:run,stream:monitor,full:nil,stopping:desk.sdStopping)
            } else {
                DeskFeedWorkspace(analysis:analysis,language:language,
                    source:.stream(monitor,run.action.singleCard ?? card),name:L("Recording"),hardwareButton:AnyView(DeskNavigation(desk:desk)),
                    actions:AnyView(actions),controls:AnyView(controls),held:$held,estimate:$estimate)
            }
            DeskDivider()
            TimelineView(.periodic(from:.now,by:0.25)) { _ in
                if let handoff=monitor.handoff {SD200MemoryProgress(handoff:handoff)}
                else {
                    HStack {
                        Text(held ? L("Display held · still recording"):desk.status)
                        Spacer()
                        Text(L("Keep external cables disconnected."))
                        Text(run.began,style:.timer).monospacedDigit().frame(width:70)
                    }.font(.caption).padding(.horizontal,16).frame(height:32)
                }
            }
        }
    }
}


/// A clip has its own plot state. Returning to Live leaves the acquisition,
/// trigger, cursor positions and zoom untouched.
struct DeskClipWorkspace:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var language:DeskLanguage
    let clip:DeskFeed.Clip
    let plot:DeskPlot
    @Binding var showClip:Bool
    var navigation:AnyView?=nil
    /// A hardware trigger run that continues behind this page.
    var stop:(()->Void)?=nil
    @StateObject private var analysis=DeskModel()

    private var actions:some View {
        HStack {
            Button(L("Save clip…")) {analysis.export(.snapshot,clip:clip)}
                .disabled(analysis.serial==1 || analysis.locked)
            Button {showClip=false} label:{
                Label(L("Back to Live"),systemImage:"arrow.uturn.backward")
            }.buttonStyle(.borderedProminent).tint(DeskColor.accent)
            if desk.liveActive != nil {
                Button(L("Stop Live")) {desk.stop()}.disabled(desk.sdStopping)
            } else if let stop {
                Button(L("Stop"),action:stop)
            }
        }
    }
    private var controls:some View {
        VStack(alignment:.leading,spacing:10) {
            Text(L("History clip")).font(.headline)
            Text(sampleCountText(clip.frame.count))
            if let dt=clip.frame.intervalS {Text(compact(Double(clip.frame.count)*dt,"s"))}
            Text(desk.liveActive != nil || stop != nil ? L("Live continues in the background."):L("Live stopped · history held in RAM"))
            Text(L("The next clip replaces this one. Save it to keep a copy."))
                .foregroundStyle(DeskColor.muted)
        }
    }
    var body:some View {
        DeskFeedWorkspace(analysis:analysis,language:language,source:.clip(clip),name:L("History clip"),hardwareButton:navigation,
            actions:AnyView(actions),controls:AnyView(controls),held:.constant(false),estimate:.constant(false))
            .onAppear {analysis.plot=plot}
    }
}


struct DeskContinuousWorkspace:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var language:DeskLanguage
    let file:DeskContinuousFile
    @StateObject private var analysis=DeskModel()
    @State private var offset=0
    @State private var playing=false
    @State private var exporting=false
    @State private var exportJob:Task<Void,Never>?

    private func exportRecording(_ numpy:Bool) {
        let panel=NSSavePanel()
        panel.nameFieldStringValue=file.url.deletingPathExtension().lastPathComponent+(numpy ? ".npy":".csv")
        guard panel.runModal()==NSApplication.ModalResponse.OK,let url=panel.url else {return}
        exporting=true
        let source=file
        let job=Task.detached(priority:.utility) {try source.export(to:url,numpy:numpy)}
        exportJob=Task {
            defer {exporting=false;exportJob=nil}
            do {
                try await withTaskCancellationHandler(operation:{try await job.value},onCancel:{job.cancel()})
            } catch is CancellationError {} catch {desk.error=error.scopeDescription}
        }
    }

    private var actions:some View {
        HStack {
            if exporting {
                ProgressView().controlSize(.small)
                Button(L("Cancel export")) {exportJob?.cancel()}
            } else {
                Menu(L("Export recording")) {
                    Button("NumPy (.npy)…") {exportRecording(true)}
                    Button("CSV…") {exportRecording(false)}
                }.fixedSize()
            }
            Button(L("Back")) {desk.playback=nil}.keyboardShortcut(.cancelAction).disabled(exporting)
            if let writer=desk.continuous {
                Button(L("Stop recording")) {writer.finish()}.disabled(writer.finishing)
            }
            if desk.liveActive != nil {Button(L("Stop Live")) {desk.stop()}}
        }
    }
    private var controls:some View {
        let total=Int(file.index.groups)
        let rate=file.index.nominalSamplesPerSecond
        let width=max(1,analysis.frame.count/file.index.samplesPerGroup)
        return VStack(alignment:.leading,spacing:12) {
            Text(file.url.lastPathComponent).lineLimit(2)
            Text(file.index.displayCards.joined(separator:" + ")+" · "+compact(rate,"S/s"))
            Text(compact(Double(min(offset,max(0,total-width))*file.index.samplesPerGroup)/rate,"s",digits:8)+" / "+compact(Double(total*file.index.samplesPerGroup)/rate,"s"))
                .monospacedDigit()
            Slider(value:Binding(get:{Double(offset)},set:{offset=Int($0)}),in:0...Double(max(1,total-1)))
            HStack {
                Button(L("Previous")) {playing=false;offset=max(0,min(offset,total-width)-width)}.disabled(offset==0)
                Button(playing ? L("Pause"):L("Play")) {
                    if !playing && offset+width>=total {offset=0}
                    playing.toggle()
                }.disabled(width>=total)
                Button(L("Next")) {offset=min(max(0,total-width),offset+width)}.disabled(offset+width>=total)
            }
            if !file.index.complete {
                Text(L("Recording interrupted. Only the contiguous prefix was saved.")).foregroundStyle(DeskColor.amber)
            }
            if desk.liveActive != nil {Text(L("Live continues in the background."))}
        }
    }
    var body:some View {
        DeskFeedWorkspace(analysis:analysis,language:language,source:.playback(file,offset),name:L("Playback"),
            hardwareButton:AnyView(DeskNavigation(desk:desk).disabled(exporting)),
            actions:AnyView(actions),controls:AnyView(controls),held:.constant(false),estimate:.constant(false))
            .task(id:playing) {
                while playing && !Task.isCancelled {
                    do {try await Task.sleep(nanoseconds:200_000_000)} catch {return}
                    let width=max(1,analysis.frame.count/file.index.samplesPerGroup)
                    let last=max(0,Int(file.index.groups)-width)
                    if offset>=last {playing=false;return}
                    if analysis.serial>1,analysis.frame.first/file.index.samplesPerGroup==Int(file.index.firstGroup)+offset {
                        offset=min(last,offset+width)
                    }
                }
            }
    }
}

/// One Live workspace for software edges, hardware REF, and recorded
/// samples. Only the reader, acquisition controls and run actions vary.
struct DeskLiveStage:View {
    @ObservedObject var analysis:DeskModel
    @ObservedObject var language:DeskLanguage
    var name="Live"
    var navigation:AnyView?
    let actions:AnyView
    var link:ScopeLiveLink?
    var receiving=false
    var hardwareAxes:HardwareTriggerAxes?
    var hold:Binding<Bool>?
    var analysisMenu:AnyView?
    var sampleRateMenu:AnyView?
    var progress:AnyView?
    let controls:AnyView
    var setupAction:(()->Void)?
    var hardwareControls:AnyView?
    var waitingControls:AnyView?
    #if PXIE_NATIVE_DESK && os(macOS)
    @State private var sampler=ScopeSampler()
    @State private var peers=ScopePeers()
    #endif
    private var ready:Bool {analysis.serial>1}
    private var projection:ScopePresentation? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let link,!analysis.hasDDC,analysis.pcmBus==nil {
            let first=peers.frame==nil ? analysis.openingPeers:nil
            let displayed=analysis.page.displayPeers(first ?? peers,shared:link.plan.timing == .sharedStart)
            return ScopePresentation(link:link,peers:displayed,ready:ready)
        }
        #endif
        return nil
    }
    private var waitingHint:AnyView? {
        if ready {return nil}
        return waitingControls ?? AnyView(DeskHint(L("Waiting for samples…")))
    }
    var body:some View {
        let workspace=DeskWorkspace(desk:analysis,language:language,live:projection,waiting:!ready)
        VStack(spacing:0) {
            GeometryReader {size in
                workspace.toolbar(dense:size.size.width<1350,feedActions:actions,feedName:name,hardwareButton:navigation)
                    .environment(\.toolbarWidth,size.size.width)
            }.frame(height:60)
            DeskDivider()
            HStack(spacing:0) {
                workspace.signalWorkspace(receiving:receiving,hardwareAxes:hardwareAxes,hold:hold,
                    analysisMenu:analysisMenu,sampleRateMenu:sampleRateMenu,progress:progress)
                DeskDivider(vertical:true)
                DeskInspector(desk:analysis,language:language,feedControls:controls,setupAction:setupAction,
                    hardwareControls:hardwareControls,previewSummary:waitingHint,live:projection)
                    .frame(width:322).background(DeskColor.panel)
            }
        }
        #if PXIE_NATIVE_DESK && os(macOS)
        .onAppear {updateInput()}
        .onChange(of:ready) {_ in updateInput()}
        .onChange(of:link?.input) {_ in updateInput()}
        .onChange(of:analysis.liveProbeFactors.isEmpty) {empty in
            if empty && ready {link?.applySelection(analysis)}
        }
        .onChange(of:analysis.vertical) {_ in link?.scope.rememberVertical(analysis)}
        .onChange(of:analysis.trigger) {_ in link?.rememberSoftware(analysis)}
        .onChange(of:analysis.armed) {_ in link?.rememberSoftware(analysis)}
        .onChange(of:link?.layout.probe10) {_ in link?.applySelection(analysis)}
        .onChange(of:link?.layout.overlay) {_ in link?.applySelection(analysis)}
        .onChange(of:analysis.primary) {value in
            guard let link,ready,let id=link.focus,!analysis.hasDDC,analysis.pcmBus==nil,
                  let i=analysis.frame.channels.firstIndex(of:value),i<2 else {return}
            let physical=analysis.frame.metadata.details["sampledInput"].flatMap(Int.init) ?? i
            link.scope.inspect(.init(card:id,channel:physical),console:link.console)
        }
        .task(id:Work(held:link?.held ?? false,ready:ready,member:link?.focus,plot:analysis.plot)) {
            if let link {await project(link)}
        }
        #endif
    }

    #if PXIE_NATIVE_DESK && os(macOS)
    private func updateInput() {
        link?.applySelection(analysis,force:true)
        if let link,let card=link.focus {link.scope.present(analysis,card:card,rolling:link.rolling)}
        link?.restoreSoftware(analysis)
    }
    private struct Work:Equatable {
        let held,ready:Bool
        let member:FleetBinding?
        let plot:DeskPlot
    }
    /// One bounded peer job per redraw. A pending writer or overwritten
    /// ring slice can skip a redraw, never hold a hardware or input lease.
    private func project(_ link:ScopeLiveLink) async {
        var gate:ScopeSpan?
        var heldScene:ScopeScene?
        while !Task.isCancelled {
            if analysis.draggingHardwareAxis {
                try? await Task.sleep(nanoseconds:16_000_000)
                continue
            }
            do {
                let pinned=analysis.page.sharedPeers
                // A running shared stream has already published this page's
                // peer data. Only a change of view or gate needs a second read.
                // Keep its original time origin across a pan or display hold.
                let scene:ScopeScene?
                if let common=pinned?.common {
                    let paired=link.sharedReader?.scene(at:common)
                    scene=paired?.traces.map(\.stamp)==pinned?.stamps ? paired:nil
                } else {
                    scene=heldScene ?? link.scene()
                }
                if let scene,let source=scene.traces.first(where:{$0.card==link.focus}) {
                    if link.held {heldScene=scene}
                    let primary=analysis.page.id
                    let grid=ready ? ScopeGrid(analysis,trace:source,shared:link.plan.timing == .sharedStart):nil
                    if let grid,let transfer=link.scope.transfer {
                        link.scope.transfer=nil
                        if transfer.target==link.input,transfer.plan==link.plan,transfer.rolling==link.rolling {
                            transfer.apply(analysis,grid:grid)
                            continue
                        }
                    }
                    let available=scene.traces.filter {$0.streaming != nil || $0.frozen != nil || $0.frame != nil || $0.finite != nil || $0.deep != nil}
                    let window=grid?.display ?? (available.isEmpty ? scene.full:
                        ScopeScene(traces:available,timing:scene.timing).full)
                    let range=analysis.gateRange
                    let search=grid.map {ScopeSpan(lower:$0.time(range.lowerBound),upper:$0.time(range.upperBound))}
                    let stamps=scene.traces.map(\.stamp)
                    if let common=pinned?.common,let grid,let focus=link.focus {
                        let current=analysis.page.displayPeers(peers,shared:true)
                        let measurement=analysis.plot == .time ? search:nil
                        if current.grid != grid || current.search != measurement || current.timing != scene.timing,
                           let update=try await sampler.shared(scene,focus:focus,grid:grid,search:measurement,
                                                              frame:primary,common:common),
                           primary==analysis.page.id,!Task.isCancelled {
                            analysis.liveGrid=(primary,grid)
                            peers=update
                        }
                    } else if peers.stamps != stamps || peers.grid != grid || peers.timing != scene.timing ||
                        peers.frame != primary || gate != search {
                        var others=scene
                        others.traces.removeAll {$0.card==link.focus}
                        let samples=try await sampler.read(others,window:window)
                        var stats=[ScopeInput:TraceMetrics]()
                        if let search,analysis.plot == .time {
                            stats=try await sampler.metrics(others,gate:search)
                        }
                        try Task.checkCancellation()
                        if !analysis.draggingHardwareAxis,primary==analysis.page.id {
                            analysis.liveGrid=grid.map {(primary,$0)}
                            peers=ScopePeers(grid:grid,lines:samples,timing:scene.timing,warning:scene.warning,
                                stats:stats,frame:primary,stamps:stamps,window:window)
                            analysis.openingPeers=nil
                            gate=search
                        }
                    }
                } else if pinned==nil && (peers.frame != nil || analysis.liveGrid != nil) {
                    // The selected member has no current, common record.
                    // Never combine a stale peer with a new local frame.
                    peers=ScopePeers()
                    analysis.liveGrid=nil
                    heldScene=nil
                    gate=nil
                }
            } catch is CancellationError {return}
            catch {
                if !link.running,peers.timing != error.scopeDescription {
                    peers=ScopePeers(timing:error.scopeDescription,warning:true)
                }
            }
            do {try await Task.sleep(nanoseconds:link.running ? 24_000_000:55_000_000)} catch {return}
        }
    }
    #endif
}
