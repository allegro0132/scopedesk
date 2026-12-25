import SwiftUI

/// The acquisition model owns the driver and stop controls. A separate
/// analysis model keeps the inspector usable while that hardware is busy.
struct DeskFeedWorkspace:View {
    @ObservedObject var analysis:DeskModel
    @ObservedObject var language:DeskLanguage
    let source:DeskFeed
    let name:String
    var hardwareButton:AnyView?=nil
    let actions:AnyView
    let controls:AnyView
    @Binding var held:Bool
    @Binding var estimate:Bool
    var liveOwner: DeskModel? = nil
    var analysisMenu:AnyView?=nil
    @State private var setupTask: Task<Void,Never>?
    @State private var samples=8192
    @State private var failure:String?
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts

    private struct Query:Equatable {
        let identity:ObjectIdentifier
        let card:String
        let offset:Int
        let samples:Int
        let estimate,held:Bool
    }
    private var query:Query {
        switch source {
        case let .playback(file,offset):
            return Query(identity:ObjectIdentifier(file),card:"",offset:offset,samples:samples,estimate:false,held:false)
        case let .clip(clip):
            return Query(identity:ObjectIdentifier(clip),card:"",offset:0,samples:samples,estimate:false,held:false)
        case let .rolling(memory,card):
            return Query(identity:ObjectIdentifier(memory),card:card,offset:0,samples:samples,estimate:estimate,held:held)
        case let .saved(recording,offset):
            return Query(identity:ObjectIdentifier(recording),card:recording.cards,offset:offset,samples:source.liveInitialSpan ?? samples,estimate:estimate,held:false)
        case let .stream(monitor,card):
            return Query(identity:ObjectIdentifier(monitor),card:card,offset:0,samples:samples,estimate:estimate,held:held)
        }
    }
    private var fixed:Bool {
        switch source {
        case .clip,.saved,.playback:return true
        default:return false
        }
    }
    private var receiving:Bool {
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
            if !isStream && source.liveInitialSpan == nil {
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
        let workspace=DeskWorkspace(desk:analysis,language:language)
        VStack(spacing:0) {
            if analysis.serial>1 {
                GeometryReader { size in
                    workspace.toolbar(dense:size.size.width<1350,feedActions:actions,feedName:name,hardwareButton:hardwareButton)
                }.frame(height:60)
                DeskDivider()
                HStack(spacing:0) {
                    workspace.signalWorkspace(receiving:receiving,hold:receiving ? $held:nil,analysisMenu:analysisMenu)
                    DeskDivider(vertical:true)
                    DeskInspector(desk:analysis,language:language,feedControls:AnyView(acquisition),setupAction:setupOnce)
                        .frame(width:322).background(DeskColor.panel)
                }
            } else {
                HStack {
                    PulseMark().frame(width:32,height:24)
                    hardwareButton
                    if hardwareButton == nil {Text(name).font(.headline)}
                    Spacer()
                    actions
                }.padding(.horizontal,18).frame(height:60).background(DeskColor.panel)
                DeskDivider()
                HStack(spacing:0) {
                    ProgressView(L("Waiting for samples…")).frame(maxWidth:.infinity,maxHeight:.infinity)
                    DeskDivider(vertical:true)
                    ScrollView {acquisition.padding(17)}.frame(width:322).background(DeskColor.panel)
                }
            }
            if let warning=failure ?? analysis.analysisError {
                Text(warning).font(.callout).foregroundStyle(DeskColor.amber).lineLimit(2).padding(6)
            }
        }
        .task(id:query) {await follow(query)}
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

    /// Backpressure is limited to the preview. Never queue a second analysis
    /// while the previous one is running or read hardware from this view.
    @MainActor private func follow(_ request:Query) async {
        if request.held && analysis.serial>1 {return}
        analysis.prepareHistory(source,wiring:liveOwner?.devices.liveConnections)
        let initialSpan=source.liveInitialSpan ?? request.samples
        var position:UInt64?
        var liveReady=false
        var previousTrigger:TriggerSearch?
        var previousChannel:String?
        while !Task.isCancelled {
            if request.held && analysis.serial>1 {return}
            if case .rolling(let memory,_)=source,memory.previewBacklogged {
                // Yield preview work to acquisition. Resume on the newest
                // complete history window, without queueing missed refreshes.
                do {try await Task.sleep(nanoseconds:20_000_000)} catch {return}
                continue
            }
            do {
                let trigger=analysis.armed ? analysis.trigger:nil
                let channel=analysis.triggerChannel
                let changed=trigger != previousTrigger || channel != previousChannel
                if analysis.historyView != nil || (liveReady && analysis.fullHistoryAnalysis) {position=nil}
                else if let next=try await analysis.updateFeed(source,samples:analysis.followingSamples(initialSpan),
                                                         estimate:request.estimate,after:changed ? nil:position) {
                    guard !Task.isCancelled else {return}
                    failure=nil
                    position=next.position
                    if case .rolling = source {liveReady=true}
                    previousTrigger=trigger
                    previousChannel=channel
                    if fixed {return}
                }
                if case .rolling(let memory,_) = source,!request.held,!Task.isCancelled {
                    if analysis.analysisSamples==nil,analysis.serial>1 {
                        analysis.setAnalysisWindow(min(65536,memory.capacity/4),memory:memory)
                    }
                    await analysis.refreshHistory(memory)
                }
            } catch {
                guard !Task.isCancelled else {return}
                failure=error.scopeDescription
                if fixed {return}
            }
            do {try await Task.sleep(nanoseconds:analysis.previewDelay)} catch {return}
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
            }
        }
    }
    private var controls:some View {
        VStack(alignment:.leading,spacing:10) {
            Text(L("History clip")).font(.headline)
            Text(sampleCountText(clip.frame.count))
            if let dt=clip.frame.intervalS {Text(compact(Double(clip.frame.count)*dt,"s"))}
            Text(desk.liveActive != nil ? L("Live continues in the background."):L("Live stopped · history held in RAM"))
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
        let width=max(1,analysis.frame.count/2)
        return VStack(alignment:.leading,spacing:12) {
            Text(file.url.lastPathComponent).lineLimit(2)
            Text(file.index.cards.joined(separator:" + ")+" · "+compact(rate,"S/s"))
            Text(compact(Double(min(offset,max(0,total-width)))*2/rate,"s",digits:8)+" / "+compact(Double(total)*2/rate,"s"))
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
                    let width=max(1,analysis.frame.count/2)
                    let last=max(0,Int(file.index.groups)-width)
                    if offset>=last {playing=false;return}
                    if analysis.serial>1,analysis.frame.first/2==Int(file.index.firstGroup)+offset {
                        offset=min(last,offset+width)
                    }
                }
            }
    }
}
