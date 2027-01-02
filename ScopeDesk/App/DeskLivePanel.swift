import SwiftUI

struct DeskConnectionPicker:View {
    @Binding var wiring:DeskConnections
    let card:String
    var edge:Binding<DeskEdgePick>?=nil
    var preset:TomicFrontPreset?=nil

    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            Text(L("Input connections")).font(.headline)
            ForEach(card=="AB" ? ["A","B"]:[card],id:\.self) { name in
                ForEach(0..<2,id:\.self) { i in channel(name,i) }
            }
            Text(L("Levels refer to the card input. A 10× probe requires 1 MΩ."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
    }

    private func channel(_ name:String,_ i:Int) -> some View {
        let load=i==0 ? edge?.load0:edge?.load1
        let offset=i==0 ? edge?.wrappedValue.offset0:edge?.wrappedValue.offset1
        let span=preset?.range(i) ?? 0
        let canLoad=load != nil && span>0 && span<=5000 && (span<5000 || offset==0)
        let selection=Binding<Int>(get:{
            load?.wrappedValue==true ? 2:wiring[name,i] ? 1:0
        },set:{ value in
            guard value != 2 || canLoad else {return}
            load?.wrappedValue=value==2
            wiring[name,i]=value==1
        })
        return HStack {
            Text(verbatim:name+String(i)).font(mono(12,.semibold)).foregroundStyle(DeskColor.trace(name+String(i)))
            Picker(name+String(i),selection:selection) {
                Text(verbatim:"BNC · 1 MΩ").tag(0)
                Text(L("10× probe · 1 MΩ")).tag(1)
                if canLoad || load?.wrappedValue==true {Text(L("50 Ω · disconnected test")).tag(2)}
            }.labelsHidden().frame(maxWidth:.infinity)
        }
    }
}

struct DeskNavigation: View {
    @ObservedObject var desk: DeskModel
    var hardware: (() -> Void)? = nil
    var live: (() -> Void)? = nil
    var navigationLocked=false
    var hardwareOptions:AnyView?=nil

    private func tab(_ name: String, _ icon: String, _ id: String, _ selected: Bool,
                     _ action: @escaping () -> Void) -> some View {
        Button(action: action) { Label(name, systemImage: icon) }
            .buttonStyle(Chip(color: DeskColor.accent, active: selected, inset: 8))
            .fixedSize().disabled(navigationLocked).accessibilityIdentifier("desk." + id)
            .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func leaveResult() {
        if desk.playback != nil { desk.playback = nil }
        desk.configureAfterReport()
    }

    var body: some View {
        let inLive = desk.hardwareCanvas || (desk.showingLive && desk.playback == nil)
        let device = !desk.hardwareCanvas && desk.devices.displaying && !inLive && desk.playback == nil
        HStack(spacing: 2) {
            tab(L("Hardware"), "cpu", "hardwareSettings", device && !desk.devices.bufferMode) {
                if let hardware { hardware() } else { leaveResult(); desk.openHardwareSettings() }
            }.disabled(hardware == nil && desk.locked)
            tab("Live", "waveform.path", "openLive", inLive) {
                if let live { live() } else {
                    leaveResult()
                    if !desk.showingLive { desk.presentLive(automatic:true) }
                }
            }.disabled(live == nil && (desk.readingTables || (desk.locked && desk.liveActive == nil)))
            #if PXIE_NATIVE_DESK
            if desk.hardwareCanvas || desk.squareSource != nil || ((inLive || device) && desk.liveRecording?.replay != true &&
                (inLive || !desk.devices.bufferMode)) {
                DeskSquareOutput(desk:desk,hardwareOptions:hardwareOptions,outputsOnly:navigationLocked)
            }
            #endif
        }.padding(3).background(DeskColor.background, in: RoundedRectangle(cornerRadius: 8))
    }
}

struct DeskLiveButton:View {
    @ObservedObject var desk:DeskModel
    var compact=false
    var body:some View {
        Button(action:{desk.presentLive(automatic:true)}) {
            Label(compact ? L("Live"):L("Live · rolling memory"),systemImage:"waveform.path")
                .font(.system(size:12,weight:.semibold))
                .padding(.horizontal,10).frame(maxWidth:compact ? nil:.infinity,minHeight:29)
                .foregroundStyle(compact ? DeskColor.ink:DeskColor.background)
                .background(compact ? DeskColor.raised:DeskColor.accent,in:RoundedRectangle(cornerRadius:6))
        }
        .buttonStyle(.plain)
        .disabled(desk.locked || desk.readingTables)
        .accessibilityIdentifier("desk.openLive")
        .help(L("View or capture a rolling window in RAM. No automatic disk recording."))
    }
}

/// Both traces and their time labels are read from the same immutable
/// view. The main actor never processes or retains a queue of DMA frames.
struct DeskLivePanel:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var language:DeskLanguage
    @StateObject private var analysis:DeskModel
    let capture:DeskScopeCapture?
    // Capture value snapshots so SwiftUI invalidates the reader even when
    // the owner and its long-lived group session have unchanged identity.
    private let readerID:ObjectIdentifier?
    private let changingRate:Bool
    @State private var segment=0
    @State private var page=1
    @State private var segmentClip:DeskFeed.Clip?
    @State private var overview=false
    @State private var held=false
    @State private var fraction=1
    @State private var autoScale=true
    @State private var edgeOnB=false
    @State private var estimate=true
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts
    @State private var release=false
    @State private var restart=false
    @State private var confirmSettings=false
    @State private var showClip=false
    @State private var copying=false
    @State private var resizing=false
    @State private var pendingCapacity:Int?
    @State private var historyPosition=1.0
    @State private var recordMode=0
    @State private var timedSeconds=5.0
    @State private var clipError:String?
    @State private var selected=1.0
    @State private var display=RollingDisplay()
    @State private var sineChannel = -1
    @State private var sineAnswer:RollingSine.Answer?
    @State private var showPoints:Bool
    @State private var points=256
    @State private var edge=RollingDetail.Edge.free
    @State private var level=0.0
    @MainActor init(desk:DeskModel,language:DeskLanguage?=nil,samples:Bool=false,alignment:RollingDetail.Edge = .free,
                    capture:DeskScopeCapture?=nil) {
        self.capture=capture
        #if PXIE_NATIVE_DESK && os(macOS)
        _analysis=StateObject(wrappedValue:capture?.makeAnalysis() ?? DeskModel())
        readerID=capture?.active.map(ObjectIdentifier.init)
        changingRate=capture.map {$0.console.changingRate[$0.plan.id] != nil} ?? false
        #else
        _analysis=StateObject(wrappedValue:DeskModel())
        readerID=nil
        changingRate=false
        #endif
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {
            if let saved=capture.scope.bufferPosition,capture.capture?.id==saved.id {
                _segment=State(initialValue:saved.segment)
                _page=State(initialValue:saved.page)
            }
            _selected=State(initialValue:capture.historySelection)
        }
        #endif
        self.desk=desk
        self.language=language ?? DeskLanguage()
        _overview=State(initialValue:samples)
        _showPoints=State(initialValue:samples)
        _edge=State(initialValue:alignment)
    }
    private var view:RollingMemory.View? {display.trace}
    private var activeMemory:RollingMemory? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {return capture.active}
        #endif
        return desk.liveActive
    }
    private var buffer:RollingMemory? {activeMemory ?? recording?.memory}
    private var recording:SD200LiveRecording? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {return capture.active==nil ? capture.recording:nil}
        #endif
        return desk.liveRecording
    }
    private var rate:RollingRate {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {return buffer?.rate ?? capture.rate}
        #endif
        return buffer?.rate ?? desk.liveRate
    }
    private var peer:RollingMemory? {activeMemory?.companion ?? recording?.companion?.memory}
    private var paired:Bool {buffer==nil ? capture==nil && desk.liveCard=="AB":peer != nil}
    private var board:String {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {return capture.role}
        #endif
        return paired ? "A":recording?.receipt.card ?? desk.liveCard
    }
    private var finite:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        return capture?.hardware==true
        #else
        return false
        #endif
    }
    private var scopes:ScopeLiveLink? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {
            return ScopeLiveLink(scope:capture.scope,console:capture.console,rolling:!capture.hardware,
                running:capture.running,held:held,scene:{
                    // The page requested by the stepper may still be loading.
                    // Tie peers to the segment actually installed on the grid.
                    if capture.hardware,analysis.serial>1 {
                        guard analysis.frame.metadata.details["acquisitionGroup"]==capture.plan.id.uuidString else {return nil}
                        return capture.scene(segment:analysis.frame.metadata.record-1)
                    }
                    return capture.scene(segment:segment)
                })
        }
        #endif
        return nil
    }
    private var groupControls:AnyView? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {
            return AnyView(DeskScopeAcquisition(captureState:capture,segment:$segment,page:$page))
        }
        #endif
        return nil
    }
    private func loadSegment() async {
        #if PXIE_NATIVE_DESK && os(macOS)
        guard let capture,capture.hardware,let id=capture.current,
              let item=capture.capture,case .buffer(let data)=item.capture else {return}
        let i=segment,j=page
        do {
            let sample=try await Task.detached(priority:.userInitiated) {
                try data.frame(id,segment:i,page:j)
            }.value
            try Task.checkCancellation()
            guard capture.current==id,capture.capture?.id==item.id,segment==i,page==j else {return}
            capture.scope.bufferPosition=(item.id,i,j)
            segmentClip=DeskFeed.Clip(sample)
            clipError=nil
        } catch is CancellationError {return}
        catch {if !Task.isCancelled {clipError=error.scopeDescription}}
        #endif
    }
    private var scales:[CenteredLevels.Scale]? {
        if recording?.allowsEstimate==false {return nil}
        return view?.displayScales(card:board)
    }
    private var shownScales:[CenteredLevels.Scale]? {estimate ? scales:nil}
    private var levelText:String {
        let index=(paired && edgeOnB ? 2:0)+edge.input
        let scale=shownScales.flatMap { $0.indices.contains(index) ? $0[index]:nil }
        return TriggerScale(calibration:scale,estimated:false).text(Double(level),preference,digits:5)
    }
    private var lag:RollingBacklog? {
        if let a=recording?.receipt.backlog,let b=recording?.companion?.receipt.backlog {
            return RollingBacklog(a,b)
        }
        return recording?.receipt.backlog ?? display.progress?.backlog
    }
    private var active:Bool {activeMemory != nil}
    private var running:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {return capture.running}
        #endif
        return active
    }
    private func stopCapture() {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {capture.stop();return}
        #endif
        desk.stop()
    }
    private var pointReady:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {
            return !capture.hardware && capture.canStart && desk.readyDirectCommand(capture.plan) != nil
        }
        #endif
        return ready && desk.pointCaptureReady
    }
    private var density:Int {buffer?.samplesPerGroup ?? 2}
    private var bytesPerSample:Int {8/density}
    private var payloadRate:Double {rate.samplesPerSecond*Double(bytesPerSample)}
    private var span:Int {showPoints ? points/density:SD200LiveRecording.pageGroups}
    private var detail:RollingDetail? {
        guard showPoints else {return nil}
        if let rec=recording {
            return .init(samples:points,startGroup:rec.receipt.firstGroup+UInt64(destination))
        }
        return .init(samples:points,edge:edge,threshold:Int(level))
    }
    private var destination:Int {
        guard let rec=recording else {return 0}
        let center=Int((Double(rec.groups)*selected).rounded())
        return min(max(0,rec.groups-span),max(0,center-span/2))
    }
    private func duration(_ bytes:UInt64,_ rate:RollingRate)->String {
        if bytes==0 {return "0 s"}
        let seconds=Double(bytes)/(rate.samplesPerSecond*Double(bytesPerSample))
        if seconds>=1 {return String(format:"%.3f s",seconds)}
        if seconds>=0.001 {return String(format:"%.2f ms",seconds*1000)}
        return seconds>=1e-6 ? String(format:"%.2f µs",seconds*1e6):String(format:"%.0f ns",seconds*1e9)
    }
    private func storage(_ bytes:UInt64)->String {
        if bytes>=1<<30 {return String(format:"%.2f GiB",Double(bytes)/1073741824)}
        if bytes>0 && bytes<1<<20 {return String(format:"%.0f KiB",Double(bytes)/1024)}
        return String(format:"%.1f MiB",Double(bytes)/1048576)
    }
    private var ready:Bool {
        #if PXIE_NATIVE_DESK
        return !desk.locked && !desk.readingTables && desk.squareCompatible(desk.liveCard) &&
        desk.liveTarget?.liveAvailable(card:desk.liveCard,rate:desk.liveRate)==true
        #else
        false
        #endif
    }
    private var savedHistory:URL? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {return capture.capture?.saved}
        #endif
        return desk.liveSaved
    }
    private var title:String {
        if active {return desk.sdStopping ? L("Stopping…"):held ? L("Display held · still recording"):L("Receiving")}
        if recording?.replay==true {return L("Live history · saved recording")}
        if recording != nil {return savedHistory==nil ? L("Stopped · in RAM"):L("Saved")}
        return ready ? L("Ready") : desk.devices.stateTitle
    }
    private func refresh(_ memory:RollingMemory?) {
        var next=display
        if next.poll(memory,hold:held && active,division:active && !showPoints ? fraction:1,detail:detail,
                     companion:peer,triggerOnB:edgeOnB) {
            display=next
        }
    }

    private var sineRequest:RollingSine? {
        guard overview,showPoints,points==RollingInterleave.count,!showClip,
              buffer != nil,sineChannel>=0 else {return nil}
        return RollingSine(display,channel:sineChannel)
    }
    private var visibleSine:RollingSine.Answer? {
        guard let sineAnswer,sineAnswer.key==sineRequest?.key else {return nil}
        return sineAnswer
    }
    private func rawReason(_ reason:RollingInterleave.Failure) -> String {
        switch reason {
        case .window:return L("Raw · requires 4096 individual samples")
        case .clipped:return L("Raw · near clipping")
        case .carrier:return L("Raw · no strong in-band sine")
        case .unstable:return L("Raw · mixed or changing signal")
        case .noBenefit:return L("Raw · no verified improvement")
        }
    }
    private var sineControls:some View {
        VStack(alignment:.leading,spacing:7) {
            Label(L("Single-tone overlay"),systemImage:"waveform.path").font(.headline)
            if points==RollingInterleave.count {
                Picker(L("Single-tone overlay"),selection:$sineChannel) {
                    Text(L("Off · original samples")).tag(-1)
                    ForEach(0..<(paired ? 4:2),id:\.self) {i in
                        Text(verbatim:(i>=2 ? "B":board)+" · CH "+String(i%2)).tag(i)
                    }
                }.labelsHidden().accessibilityIdentifier("desk.rolling.sine")
                Text(L("Known sine only. A real tone at Fs/2 − f can look like an interleave image."))
                    .foregroundStyle(DeskColor.muted)
                if sineChannel>=0 {
                    Group {
                        if let answer=visibleSine {
                            switch answer.result {
                            case .success(let fit):
                                VStack(alignment:.leading,spacing:3) {
                                    Text(verbatim:compact(fit.frequencyHz,"Hz")+"    " +
                                         String(format:"×%.5f    %+.3f°",fit.oddOverEven,fit.phaseDegrees))
                                    Text(L("Validated image reduction · {0}",String(format:"%.1f dB",fit.reductionDB)))
                                        .foregroundStyle(DeskColor.accent)
                                }
                            case .failure(let error):Text(rawReason(error)).foregroundStyle(DeskColor.muted)
                            }
                        } else {Text(L("Checking the visible samples…")).foregroundStyle(DeskColor.muted)}
                    }.frame(minHeight:38,alignment:.topLeading).monospacedDigit()
                    Text(L("Amber shows the preview. Cursor, limits and saved data use the original samples."))
                        .foregroundStyle(DeskColor.amber)
                }
            } else {
                Button(L("Show 4096 samples per input")) {points=RollingInterleave.count}
                    .disabled(held)
            }
        }.font(.caption).fixedSize(horizontal:false,vertical:true)
    }

    private var recordingCount:Int {paired || desk.liveRecordingInput?.peer != nil ? 2:1}
    private var pointMenu:some View {
        Menu(L("Record by sample count")) {
            Text(active ? L("Save new samples to a .scope file. Live continues."):
                 L("Start immediately and open a new clip."))
            Divider()
            ForEach(DeskBufferRequest.lengths,id:\.self) { n in
                let clock=rate
                Button(L("{0} samples per input · {1}",String(n),compact(Double(n)/clock.samplesPerSecond,"s"))) {
                    if active {desk.recordLive(samples:n);return}
                    #if PXIE_NATIVE_DESK
                    #if os(macOS)
                    if let capture,!desk.useDirectPlan(capture.plan) {return}
                    #endif
                    desk.captureLivePoints(n)
                    #endif
                }
            }
        }.disabled(copying || (active ? desk.sdStopping || desk.continuous != nil : !pointReady))
    }

    private var recordMenu:some View {
        Menu {
            if let ports=desk.liveRecordingInput?.ports {
                Text(L("Record Live")+" · "+ports.map {"P"+String($0)}.joined(separator:" + "))
            }
            Button(L("Capture history"),action:captureClip)
                .disabled(copying || analysis.serial==1)
            if !finite && buffer != nil && desk.continuous==nil {pointMenu}
            if active && desk.continuous==nil {
                Menu(L("Timed recording")) {
                    ForEach([0.1,0.5,1.0,2.0,5.0,10.0,30.0,60.0,300.0],id:\.self) {seconds in
                        Button(compact(seconds,"s")+" · "+storage(UInt64(payloadRate*seconds*Double(recordingCount)))) {
                            desk.recordSeconds=seconds
                            desk.recordLive()
                        }
                    }
                    Button(L("Custom duration…")) {
                        recordMode=1
                        analysis.showAcquisition()
                    }
                }
                Button(L("Continuous recording…")) {desk.recordSeconds=0;desk.recordLive()}
            }
            if let writer=desk.continuous {
                Button(L("Stop recording")) {writer.finish()}.disabled(writer.finishing)
            }
            #if PXIE_NATIVE_DESK && os(macOS)
            if let capture,active {
                let group=capture.plan.id
                Toggle(L("Keep group recording on stop"),isOn:Binding(
                    get:{capture.console.keeping.contains(group)},
                    set:{capture.console.keepOnStop($0,group:group)}))
            }
            #endif
            Divider()
            DeskOpenAcquisitionButton(desk:desk).disabled(active || copying)
            #if PXIE_NATIVE_DESK && os(macOS)
            Button(L("View recordings…")) {desk.scopeGroup.showRecordings(desk.fleet)}
                .disabled(active || copying || desk.continuous != nil)
            #endif
            if let url=desk.lastContinuous {Button(L("Open last recording")) {desk.reviewContinuous(url)}}
            if desk.streamClip != nil {Button(L("Last clip")) {showClip=true}}
        } label:{
            Label(L("Record Live"),systemImage:"record.circle").labelStyle(ToolbarLabelStyle())
        }.help(L("Record Live")).fixedSize().disabled(desk.sdStopping).accessibilityIdentifier("desk.recordLive")
    }

    private var clipSettings:some View {
        VStack(alignment:.leading,spacing:8) {
            Text(L("Record Live")).font(.headline)
            if !finite && buffer != nil && desk.continuous==nil {pointMenu}
            if active && desk.continuous==nil {
                Picker(L("Record Live"),selection:$recordMode) {
                    Text(L("Capture history")).tag(0)
                    Text(L("Timed")).tag(1)
                    Text(L("Continuous")).tag(2)
                }.pickerStyle(.segmented).labelsHidden()
            }
            if finite || buffer==nil {
                Button(L("Capture history"),action:captureClip).disabled(copying || analysis.serial==1)
                Text(L("Capture the displayed measurement range, including a zoom or cursor selection."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else if !active || recordMode==0 || desk.continuous != nil {
                Picker(L("Capture range"),selection:$desk.clipSamples) {
                    Text(L("Measurement range")).tag(0)
                    ForEach([8192,32768,131072,524288,1000000,2000000],id:\.self) {n in
                        Text(String(n)+" · "+duration(UInt64(n*bytesPerSample),rate)).tag(n)
                    }
                }.disabled(copying)
                if active && desk.clipSamples>0 {
                    HStack {
                        Text(L("Oldest"))
                        Slider(value:$historyPosition,in:0...1)
                        Text(L("Latest"))
                    }
                }
                Text(desk.clipSamples==0 ? L("Capture the displayed measurement range, including a zoom or cursor selection."):
                    recording==nil ? L("Choose a position in the rolling window. The clip keeps raw samples."):
                    L("Capture samples around the history slider."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                Button(copying ? L("Copying…"):L("Capture history"),action:captureClip)
                    .disabled(copying || analysis.serial==1)
            } else {
                let valid=timedSeconds.isFinite && (0.001...86400).contains(timedSeconds)
                if recordMode==1 {
                    HStack {
                        Text(L("Recording length"))
                        TextField("",value:$timedSeconds,format:.number).multilineTextAlignment(.trailing)
                        Text("s")
                    }
                    if valid {Text(storage(UInt64(payloadRate*timedSeconds*Double(recordingCount))))}
                    else {Text("0.001 – 86400 s").foregroundStyle(DeskColor.amber)}
                } else {
                    Text(L("Until stopped"))
                }
                Button(L("Start recording")) {
                    desk.recordSeconds=recordMode==1 ? timedSeconds:0
                    desk.recordLive()
                }.disabled(desk.sdStopping || (recordMode==1 && !valid))
            }
            if let url=desk.lastContinuous {
                Button(L("Open last recording")) {desk.reviewContinuous(url)}
            }
            if desk.streamClip != nil {
                Button(L("Last clip")) {showClip=true}.disabled(copying)
            }
        }
    }

    private func captureClip() {
        guard let feed,!copying,analysis.serial>1 else {return}
        let count:Int
        if case .clip=feed {count=0} else {count=buffer==nil ? 0:desk.clipSamples}
        let position=historyPosition,port=analysis.livePort
        #if PXIE_NATIVE_DESK && os(macOS)
        let shared=scopes?.rollingGroup ?? []
        #else
        let shared=[RollingMemory]()
        #endif
        let frame=analysis.frame,range=analysis.gateRange
        copying=true
        clipError=nil
        Task {
            defer {copying=false}
            do {
                let clip=try await Task.detached(priority:.userInitiated) {
                    if count==0 {return try DeskFeed.Clip(frame.slice(range))}
                    return try feed.capture(samples:count,historyPosition:position,port:port,shared:shared)
                }.value
                desk.streamClip=clip
                showClip=true
            } catch {
                clipError=L("That interval is unavailable. Choose fewer samples or wait for more data.")
            }
        }
    }

    @ViewBuilder private var restartButton:some View {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture {
            Button {capture.start()} label:{
                Label(capture.hardware ? L("Single"):L("Restart Live"),systemImage:"play.fill").modifier(LiveActionLabel())
            }.buttonStyle(.borderedProminent).tint(DeskColor.accent).disabled(!capture.canStart)
                .keyboardShortcut(.space,modifiers:[]).accessibilityIdentifier("scope.stream.start")
        } else {restartDirect}
        #else
        restartDirect
        #endif
    }
    private var restartDirect:some View {
        Button {
            if desk.liveUnsaved {restart=true} else {desk.startLive(replacing:true)}
        } label:{
            Label(L("Restart Live"),systemImage:"play.fill").modifier(LiveActionLabel())
        }.buttonStyle(.borderedProminent).tint(DeskColor.accent).disabled(!ready)
            .accessibilityIdentifier("desk.restartLive")
    }

    private var navigation:some View {
        DeskNavigation(desk:desk, hardware:{
            #if PXIE_NATIVE_DESK && os(macOS)
            if capture != nil {
                if running {confirmSettings=true}
                else {desk.openLiveSettings()}
                return
            }
            #endif
            if active {confirmSettings=true} else {desk.openHardwareSettings()}
        },live:{
            showClip=false
            overview=false
            analysis.showAcquisition()
        }).disabled(desk.sdStopping || desk.liveSaving || copying)
    }

    private var actions:some View {
        HStack(spacing:10) {
            recordMenu.disabled(changingRate)
            Button {overview=true} label:{
                Label(L("History"),systemImage:"waveform").labelStyle(ToolbarLabelStyle())
            }.help(L("History")).disabled(!canReview || changingRate).accessibilityIdentifier("desk.live.history")
            #if PXIE_NATIVE_DESK && os(macOS)
            if recording?.replay != true {
                DeskTriggerModePicker(hardware:finite) {
                    desk.triggerPlot=analysis.plot
                    desk.triggerTab=analysis.inspector
                    if let capture {capture.switchTrigger()} else {desk.enterHardwareCanvas()}
                }.disabled(desk.sdStopping || desk.liveSaving || desk.continuous != nil)
            }
            #endif
            runActions
        }
        #if PXIE_NATIVE_DESK && os(macOS)
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear {desk.liveActionsWidth=geometry.size.width}
                .onChange(of:geometry.size.width) {desk.liveActionsWidth=$0}
        })
        #endif
    }

    private var runActions:some View {
        HStack(spacing:10) {
            if running {
                if active {Button {held.toggle()} label:{
                    Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                        .labelStyle(ToolbarLabelStyle()).modifier(LiveActionLabel(secondary:true))
                }.help(held ? L("Resume display"):L("Hold display")).disabled(desk.sdStopping || analysis.serial==1)}
                Button {stopCapture()} label:{
                    Label(L("Stop Live"),systemImage:"stop.fill").modifier(LiveActionLabel())
                }.buttonStyle(.borderedProminent).tint(DeskColor.amber)
                    .keyboardShortcut(.space,modifiers:[]).disabled(desk.sdStopping)
                    .accessibilityIdentifier("scope.stream.stop")
            } else {
                restartButton
            }
        }
        #if PXIE_NATIVE_DESK && os(macOS)
        .background(GeometryReader { geometry in
            Color.clear
                .onAppear {desk.liveRunWidth=geometry.size.width}
                .onChange(of:geometry.size.width) {desk.liveRunWidth=$0}
        })
        #endif
    }

    private var selectedSamples:Int? {
        #if PXIE_NATIVE_DESK && os(macOS)
        // A short stopped run cannot grow to satisfy the usual startup read.
        if capture?.frozenWindow != nil,let history=capture?.stoppedHistory {
            return min(262144,history.count,analysis.liveWindowSamples(capacityBytes:history.recording.memory.capacity,bytesPerSample:history.recording.memory.bytesPerSample))
        }
        return capture?.reviewed?.count
        #else
        return nil
        #endif
    }
    private var canReview:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        if capture?.stoppedHistory != nil {return true}
        #endif
        return buffer != nil
    }
    private var feed:DeskFeed? {
        if finite {return segmentClip.map { .clip($0) }}
        #if PXIE_NATIVE_DESK && os(macOS)
        if let range=capture?.reviewed,let history=capture?.stoppedHistory {return history.feed(range)}
        if let memory=capture?.frozenWindow {return .rolling(memory,board)}
        if let clip=capture?.frozenClip {return .clip(clip)}
        #endif
        if let recording {
            return .saved(recording,Int((Double(max(0,recording.groups-1))*selected).rounded()))
        }
        return activeMemory.map { .rolling($0,board) }
    }

    private var streamRateMenu:AnyView? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let capture,!capture.hardware,capture.plan.buffer==nil {
            return AnyView(DeskStreamRate(state:capture).disabled(held || resizing || copying || showClip))
        }
        #endif
        return nil
    }

    @ViewBuilder private var feedControls:some View {
        if capture != nil {
            groupControls
            if canReview || segmentClip != nil {DeskDivider();clipSettings}
        } else if let buffer {
            clipSettings
            DeskDivider()
            if active {
                Text(L("Stop Live to change the module or sample rate."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                fixedSettings(buffer)
            } else {
                Text(L("Next Live capture")).font(.headline)
                liveParameters
            }
            if active,let p=display.progress {
                ProgressView(value:Double(p.retained),total:Double(p.capacity))
                LabeledContent(paired ? L("Combined rate"):L("Payload rate"),
                    value:String(format:"%.1f MB/s",(paired ? 2:1)*p.throughput))
            }
            if recording != nil {
                Text(L("History")).font(.headline)
                Slider(value:$selected,in:0...1)
                if capture==nil {HStack {
                    Button(desk.liveSaving ? L("Saving…"):L("Save .scope…")) {desk.exportLive()}
                    Spacer()
                    Button(L("Release from RAM")) {
                        if desk.liveUnsaved {release=true} else {desk.releaseLive()}
                    }
                }.disabled(desk.locked)}
            }
        }
    }

    var body:some View {
        VStack(spacing:0) {
            if let clip=desk.streamClip,showClip {
                DeskClipWorkspace(desk:desk,language:language,clip:clip,plot:analysis.plot,showClip:$showClip,navigation:AnyView(navigation),
                    stop:running ? stopCapture:nil)
                    .id(ObjectIdentifier(clip))
            } else if !overview && (feed != nil || capture != nil) {
                DeskFeedWorkspace(analysis:analysis,language:language,source:feed,name:"Live",hardwareButton:AnyView(navigation),
                    actions:AnyView(actions),controls:AnyView(feedControls),held:$held,estimate:$estimate,liveOwner:desk,
                    selectedSamples:selectedSamples,analysisMenu:activeMemory.map { memory in AnyView(analysisWindow(memory)) },
                    sampleRateMenu:streamRateMenu,link:scopes,hardwareControls:finite ? groupControls:nil)
            } else {
                #if PXIE_NATIVE_DESK && os(macOS)
                if let capture,let history=capture.stoppedHistory {
                    DeskStoppedHistory(history:history,initial:capture.reviewed ?? history.initial(capture.frozenClip?.frame,samples:capture.console.liveWindows[capture.plan.id]),
                        navigation:AnyView(navigation),analyze:{range in
                            capture.review(range)
                            overview=false
                        })
                } else {historyWorkspace}
                #else
                historyWorkspace
                #endif
            }
            if let writer=desk.continuous {
                TimelineView(.periodic(from:.now,by:0.2)) { _ in
                    HStack {
                        Label(L("Recording"),systemImage:"record.circle").foregroundStyle(.red)
                        Text(compact(Double(writer.groups)*Double(writer.memory.samplesPerGroup)/writer.memory.rate.samplesPerSecond,"s"))
                        Text(storage(writer.groups*8*UInt64(writer.cards.count)))
                        Text(writer.url.lastPathComponent).lineLimit(1).foregroundStyle(DeskColor.muted)
                        Spacer()
                        Button(writer.finishing ? L("Saving…"):L("Stop recording")) {writer.finish()}
                            .disabled(writer.finishing)
                    }.monospacedDigit().padding(.horizontal,16).frame(height:36)
                }
            }
            if let warning=desk.recordWarning {Text(warning).foregroundStyle(DeskColor.amber).padding(6)}
            if let clipError {Text(clipError).foregroundStyle(DeskColor.amber).padding(6)}
            // Finite REF pages and empty groups have no rolling memory.
            // Keep the original Live warnings tied to their own reader.
            if !inlineNotice,let notice=liveNotice {
                DeskDivider()
                HStack {notice.label(compact:false);Spacer()}
                    .font(.callout).padding(.horizontal,20).frame(minHeight:36)
            }
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity).foregroundStyle(DeskColor.ink)
        .background(DeskColor.background).preferredColorScheme(.dark)
        .task(id:[segment,page]) {await loadSegment()}
        #if PXIE_NATIVE_DESK && os(macOS)
        .preference(key:DeskLiveNoticeKey.self,value:inlineNotice ? liveNotice:nil)
        .preference(key:DeskScopeEditing.self,value:copying || resizing || showClip || overview)
        .onChange(of:analysis.plot) {desk.triggerPlot=$0}
        .onChange(of:analysis.inspector) {desk.triggerTab=$0}
        .onChange(of:selected) {value in capture?.rememberHistory(value)}
        #endif
        .task(id:readerID ?? buffer.map(ObjectIdentifier.init)) {
            held=false
            #if PXIE_NATIVE_DESK && os(macOS)
            selected=capture?.historySelection ?? 1
            #else
            selected=1
            #endif
            refresh(buffer)
            while active && !Task.isCancelled {
                do {try await Task.sleep(nanoseconds:overview ? 50_000_000:200_000_000)} catch {return}
                refresh(buffer)
            }
        }
        .task(id:sineRequest?.key) {
            guard let request=sineRequest else {sineAnswer=nil;return}
            guard let answer=try? await request.run(),!Task.isCancelled,
                  answer.key==sineRequest?.key else {return}
            sineAnswer=answer
        }
        .onChange(of:buffer.map(ObjectIdentifier.init)) { _ in sineChannel = -1;sineAnswer=nil }
        .onChange(of:points) { _ in sineChannel = -1 }
        .onChange(of:showPoints) { _ in sineChannel = -1 }
        .onChange(of:activeMemory?.capacity) { _ in
            if capture != nil,let memory=activeMemory {held=false;refresh(memory)}
        }
        .onChange(of:active) { _ in held=false;fraction=1;selected=1;refresh(buffer) }
        .onChange(of:desk.streamClip.map(ObjectIdentifier.init)) { clip in
            if clip != nil {showClip=true}
        }
        .onChange(of:detail) { _ in if !held {refresh(buffer)} }
        .onChange(of:fraction) { _ in if !held {refresh(buffer)} }
        .onChange(of:edgeOnB) { _ in if !held {refresh(buffer)} }
        .onChange(of:held) { stopped in if !stopped {refresh(buffer)} }
        .confirmationDialog(L("Change the Live history cache size?"),isPresented:Binding(
            get:{pendingCapacity != nil},set:{if !$0 {pendingCapacity=nil}}),presenting:pendingCapacity) { size in
            Button(L("Switch to {0} MiB per card",size),role:.destructive) {resize(size)}
            Button(L("Cancel"),role:.cancel) {}
        } message:{ size in
            Text((size<(activeMemory.map {$0.capacity>>20} ?? desk.liveCapacity) ? L("Live will continue. Older samples outside the smaller window will be discarded.")+" ":"") +
                 (held ? L("The held view will be released. Live triggering will resume with the same settings."):""))
        }
        .confirmationDialog(L("Stop Live and keep this recording in RAM?"),isPresented:$confirmSettings) {
            Button(L("Stop and open settings")) {
                #if PXIE_NATIVE_DESK && os(macOS)
                if let capture {
                    capture.stop()
                    let id=capture.plan.id
                    Task { @MainActor in
                        while capture.console.inUse(id) {
                            do {try await Task.sleep(nanoseconds:35_000_000)} catch {return}
                        }
                        guard capture.plan.id==id,!capture.console.usingHardware else {return}
                        desk.openLiveSettings()
                    }
                    return
                }
                #endif
                desk.stopForSettings()
            }
            Button(L("Cancel"),role:.cancel) {}
        }
        .confirmationDialog(L("Replace the unsaved recording with a new Live capture?"),isPresented:$restart) {
            Button(L("Restart Live"),role:.destructive) {desk.startLive(replacing:true)}
            Button(L("Cancel"),role:.cancel) {}
        }
        .confirmationDialog(L("Release the unsaved Live history?"),isPresented:$release) {
            Button(L("Release from RAM"),role:.destructive) {desk.releaseLive()}
            Button(L("Cancel"),role:.cancel) {}
        }
    }

    private var historyWorkspace:some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"waveform.path").font(.title2).foregroundStyle(DeskColor.accent)
                navigation
                Spacer()
                Circle().fill(active && !held ? DeskColor.accent:DeskColor.amber).frame(width:7,height:7)
                Text(title).font(.system(size:12,weight:.medium))
                if buffer != nil {
                    Button {overview=false} label:{
                        Label(L("Analyze"),systemImage:"chart.xyaxis.line")
                    }.buttonStyle(.borderedProminent).tint(DeskColor.accent)
                }
                if buffer != nil {Button(L("Record Live")) {overview=false;analysis.showAcquisition()}}
                if recording != nil {restartButton}
            }.padding(18)
            DeskDivider()
            #if PXIE_NATIVE_DESK
            DeskDriverGuide(desk:desk)
            #endif
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:12) {
                    graphHeader
                    if showPoints {alignControls}
                    DeskLivePlot(view:view,automatic:autoScale,card:board,scales:shownScales,sine:visibleSine,
                        marker:showPoints ? nil:recording.map{r in
                            let n=Double(r.groups)
                            return Double(destination)/n...Double(min(r.groups,destination+SD200LiveRecording.pageGroups))/n
                        },choose:{selected=$0},sampledInput:buffer?.sampledInput)
                        .frame(minHeight:224)
                    times
                    if buffer == nil {plannedWindow} else {counters}
                }.padding(20)
                DeskDivider(vertical:true)
                ScrollView {controls.padding(20)}.frame(width:322).background(DeskColor.panel)
            }
        }
    }

    private var liveNotice:DeskLiveNotice? {
        guard !finite else {return nil}
        if capture==nil,let warning=desk.liveError {
            return .warning("exclamationmark.triangle",warning)
        }
        #if PXIE_NATIVE_DESK && os(macOS)
        // A stopped group normally shows a clip and has no active buffer.
        // A peer may have reached the guard while this card was healthy.
        if let capture,!capture.running,let live=capture.frozen?.live {
            let ports=live.backlogStops.map(\.label)
            if !ports.isEmpty {
                return .warning("stop.circle",L("{0} reached the onboard backlog limit. History is available. Lower the sample rate.",ports.joined(separator:", ")))
            }
        }
        #endif
        guard buffer != nil else {return nil}
        if lag?.tripped==true && savedHistory==nil {
            return .warning("stop.circle",active ? L("Onboard backlog reached 128 MiB. Finishing this window…"):
                L("Stopped at the backlog limit. The verified history is available. Try a lower rate."))
        }
        if active && (lag?.latestBytes ?? 0)>=RollingBacklog.warning {
            return .warning("gauge.with.dots.needle.67percent",L("Readout is falling behind. Live requests a stop at 128 MiB to protect history."))
        }
        if active && held && display.overwritten>0 {
            return .warning("clock.arrow.circlepath",L("{0} of the held trace has left RAM. Acquisition continues.",storage(display.overwritten)))
        }
        if let saved=savedHistory {return .saved(saved)}
        let hint=desk.continuous != nil ? L("Stop recording closes the file and keeps Live running."):
            L("Live overwrites the oldest samples in RAM. Use Record to keep a segment.")
        return .status(title,active && !held,active ? hint:nil)
    }
    private var inlineNotice:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        return capture != nil || desk.inGroupWorkspace
        #else
        return false
        #endif
    }

    private var graphHeader:some View {
        HStack(spacing:12) {
            Picker(L("Display"),selection:$showPoints) {
                Text(L("History")).tag(false)
                Text(L("Sample view")).tag(true)
            }.pickerStyle(.segmented).labelsHidden().frame(width:180).disabled(held)
            if showPoints {
                Picker(L("Samples per input"),selection:$points) {
                    ForEach(RollingDetail.sizes,id:\.self) {n in
                        Text(verbatim:"\(n) · "+duration(UInt64(bytesPerSample*n),rate)).tag(n)
                    }
                }.labelsHidden().frame(width:156).disabled(held)
            } else if active {
                Picker(L("History"),selection:$fraction) {
                    Text(L("All RAM")).tag(1)
                    Text(verbatim:"¼").tag(4)
                    Text(verbatim:"1/16").tag(16)
                    Text(verbatim:"1/64").tag(64)
                }.labelsHidden().frame(width:106).disabled(held)
            }
            Spacer()
            WaveformUnitPicker().labelsHidden().frame(width:95)
            Toggle(L("Auto scale"),isOn:$autoScale)
        }.controlSize(.small)
    }

    private var alignControls:some View {
        HStack(spacing:10) {
            if active {
                if paired {
                    Picker(L("Display reference"),selection:$edgeOnB) {
                        Text(verbatim:"A").tag(false)
                        Text(verbatim:"B").tag(true)
                    }.labelsHidden().pickerStyle(.segmented).frame(width:78)
                } else {Text(L("Display edge")).foregroundStyle(DeskColor.muted)}
                Picker(L("Display edge"),selection:$edge) {
                    Text(L("Free run")).tag(RollingDetail.Edge.free)
                    ForEach(Array(RollingDetail.Edge.allCases.dropFirst()),id:\.self) {item in
                        Text(verbatim:"CH \(item.input)   "+(item.rising ? "↑":"↓")).tag(item)
                    }
                }.frame(width:102).labelsHidden()
                if edge != .free {
                    Slider(value:$level,in:-510...509,step:1).frame(maxWidth:130)
                    Stepper(value:$level,in:-510...509,step:1) {
                        Text(verbatim:levelText).monospacedDigit()
                            .frame(width:shownScales==nil ? 36:86,alignment:.trailing)
                            .help(L("Only the display threshold changes."))
                    }.fixedSize()
                    Spacer(minLength:2)
                    let found=view?.crossing != nil
                    Text(found ? L("Edge aligned"):L("No edge · latest"))
                        .foregroundStyle(found ? DeskColor.accent:DeskColor.amber)
                } else {
                    Spacer()
                    Text(L("Showing the latest samples")).foregroundStyle(DeskColor.muted)
                }
            } else if let rec=recording {
                let end=destination+span
                Button {shift(-1)} label:{Image(systemName:"chevron.left")}
                    .disabled(destination==0).help(L("Back half a window"))
                Button {shift(1)} label:{Image(systemName:"chevron.right")}
                    .disabled(end>=rec.groups).help(L("Forward half a window"))
                Text(L("{0} of {1} samples in RAM",String(density*min(span,rec.groups)),String(rec.receipt.retainedSamples)))
                    .monospacedDigit().foregroundStyle(DeskColor.muted)
                Spacer()
                Button(L("Latest")) {selected=1}.disabled(end>=rec.groups)
            } else {
                Text(paired ? L("Raw samples · four inputs"):L("Raw samples · both inputs")).foregroundStyle(DeskColor.muted)
                Spacer()
            }
        }.controlSize(.small).font(.callout).disabled(held)
         .help(L("Align the display in software. This does not change the hardware trigger."))
    }

    private func shift(_ direction:Int) {
        guard let rec=recording else {return}
        let first=max(0,min(rec.groups-span,destination+direction*span/2))
        selected=Double(first+span/2)/Double(rec.groups)
    }

    private var times:some View {
        HStack {
            if let view {
                let first=view.firstSample*UInt64(bytesPerSample),end=view.endSample*UInt64(bytesPerSample)
                if view.detail != nil {
                    Text(verbatim:"#\(view.firstSample)")
                    Spacer()
                    Text(verbatim:String(format:"Δt %.4g ns  ·  ",Double(rate.period)*0.5)+duration(end-first,rate))
                    Spacer()
                    Text(verbatim:"#\(view.endSample-1)")
                } else {
                    Text(duration(first,rate))
                    Spacer()
                    Text(L("{0} visible · min/max",duration(end-first,rate)))
                    Spacer()
                    Text(duration(end,rate))
                }
            } else {
                Text(verbatim:"0 s")
                Spacer()
                Text(L("Nominal time since ARM"))
            }
        }.monospacedDigit().font(.caption).foregroundStyle(DeskColor.muted)
         .help(L("Nominal time and sample numbers start at ARM."))
    }
    private func metric(_ key:String,_ value:String)->some View {
        VStack(alignment:.leading,spacing:5) {
            Text(key).foregroundStyle(DeskColor.muted).font(.caption)
            Text(value).font(.system(size:16,weight:.semibold,design:.rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.7)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }
    /// The window is per card. Adding a second card doubles the input
    /// traffic and history storage, leaving duration and samples unchanged.
    private var plannedWindow:some View {
        let perCard=UInt64(desk.liveCapacity)<<20
        let boards=UInt64(desk.liveGroup.ports.count)
        let perInput=NumberFormatter.localizedString(from:NSNumber(value:perCard/4),number:.decimal)
        return VStack(spacing:14) {
            DeskDivider()
            HStack {
                metric(L("Waveform memory"),storage(boards*perCard))
                metric(L("Samples per input"),perInput)
                metric(L("Total nominal rate"),String(format:"%.2f MB/s",Double(boards)*payloadRate/1e6))
                metric(L("Window duration"),duration(perCard,rate))
            }
        }
        .help(L("Estimated for a full window. The received rate appears after capture starts."))
    }

    private var counters:some View {
        let p=display.progress
        let boards:UInt64=paired ? 2:1
        return VStack(spacing:14) {
            ProgressView(value:Double(p?.retained ?? 0),total:Double(p?.capacity ?? desk.liveCapacity<<20))
                .tint(DeskColor.accent)
            HStack {
                metric(L("History in RAM"),storage(boards*UInt64(p?.retained ?? 0)))
                metric(paired ? L("Combined rate"):L("Payload rate"),String(format:"%.1f MB/s",Double(boards)*(p?.throughput ?? 0)))
                metric(L("Device laps"),String(p?.laps ?? 0))
            }
        }
    }

    private func fact(_ key:String,_ value:String)->some View {
        VStack(alignment:.leading,spacing:3) {
            Text(key).font(.caption).foregroundStyle(DeskColor.muted)
            Text(verbatim:value).font(.system(size:14,weight:.medium,design:.rounded)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.84)
        }
    }
    private func resize(_ size:Int) {
        guard let memory=activeMemory,!resizing,!copying,!desk.sdStopping,desk.continuous==nil else {return}
        resizing=true
        Task { @MainActor in
            defer {resizing=false}
            do {
                try await resizeDirect(memory,size:size)
                guard activeMemory===memory else {return}
                held=false
                clipError=nil
                refresh(memory)
            } catch {
                if activeMemory===memory {clipError=error.scopeDescription}
            }
        }
    }

    private func resizeDirect(_ memory:RollingMemory,size:Int)async throws {
        guard desk.liveActive===memory else {throw RollingMemory.invalid}
        try await Task.detached(priority:.userInitiated) {try memory.resize(capacityMiB:size)}.value
        if desk.liveActive===memory {desk.liveCapacity=size}
    }

    private func analysisWindow(_ memory:RollingMemory)->some View {
        let capacity=memory.capacity
        let selected=analysis.liveWindowSamples(capacityBytes:capacity,bytesPerSample:memory.bytesPerSample)
        return Menu {
            Text(L("Analysis window"))
            ForEach(DeskModel.analysisChoices(capacityBytes:capacity,bytesPerSample:memory.bytesPerSample),id:\.self) { n in
                Button {
                    guard activeMemory===memory else {return}
                    #if PXIE_NATIVE_DESK && os(macOS)
                    if let capture {capture.selectWindow(n,memory:memory,analysis:analysis);return}
                    #endif
                    analysis.setAnalysisWindow(n,memory:memory)
                } label:{
                    let label=sampleCountText(n)+" · "+duration(UInt64(n*memory.bytesPerSample),memory.rate)
                    if n==selected {Label(label,systemImage:"checkmark")} else {Text(verbatim:label)}
                }
            }
        } label:{
            Text(verbatim:L("Analysis window")+" · "+sampleCountText(selected)).font(mono(11))
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(L("Latest samples per input used for triggering and spectrum analysis."))
            .accessibilityIdentifier("desk.analysisWindow")
            .disabled(held || resizing || desk.sdStopping || analysis.locked)
    }

    private func memoryWindow(_ memory:RollingMemory,_ count:String)->some View {
        let current=memory.capacity>>20
        let title=L("Live history cache")
        return Menu {
            Text(title)
            ForEach(memory.rate.windowSizes,id:\.self) { size in
                Button {
                    guard activeMemory===memory,size != current else {return}
                    if size<current || held {pendingCapacity=size}
                    else if size>current {resize(size)}
                } label:{
                    let name="\(size) MiB  ·  "+duration(UInt64(size)<<20,memory.rate)
                    if size==current {Label(name,systemImage:"checkmark")} else {Text(verbatim:name)}
                }
            }
        } label:{
            HStack(spacing:4) {
                Text(verbatim:count+" · \(current) MiB").font(mono(11))
                Image(systemName:"chevron.down").font(.caption2)
            }
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(title+" · \(current) MiB").accessibilityIdentifier("desk.liveMemory")
            .disabled(resizing || desk.sdStopping || copying || desk.continuous != nil)
    }

    private func fixedSettings(_ memory:RollingMemory)->some View {
        let retained=UInt64(display.progress?.retained ?? 0)
        let card=paired ? "A + B":recording?.receipt.card ?? desk.liveCard
        let size=UInt64(memory.capacity)
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(verbatim:"\(card) · PXIe-5160").font(.headline)
                Spacer()
                Image(systemName:"lock.fill").font(.caption).foregroundStyle(DeskColor.muted)
            }
            Text(verbatim:buffer?.sampledInput.map {"CH \($0) · 1 Vpp · DC · 1 MΩ · 20 MHz"} ??
                 L("CH 0 + CH 1 · 1 Vpp · DC · 1 MΩ · 20 MHz"))
                .font(.caption).foregroundStyle(DeskColor.muted)
            if paired {
                Text(L("PXI_Trig0 · shared start only")).font(.caption).foregroundStyle(DeskColor.amber)
                    .help(L("Both cards start on one pulse. Phase and probe delay have not been verified in Live."))
            }
            fact(paired ? L("Rate per card"):L("Nominal rate"),memory.rate.label)
            if active {
                VStack(alignment:.leading,spacing:3) {
                    Text(L("Live history cache")).font(.caption).foregroundStyle(DeskColor.muted)
                    memoryWindow(memory,duration(size,memory.rate))
                }
            } else {
                fact(L("Live history cache"),"\(size>>20) MiB  ·  "+duration(size,memory.rate))
            }
            fact(L("Retained time"),duration(retained,memory.rate))
            if let lag {
                HStack {
                    fact(paired ? L("Larger backlog"):L("Onboard backlog"),storage(lag.latestBytes))
                    Spacer()
                    fact(L("Peak backlog"),storage(lag.peakBytes))
                }
                .foregroundStyle(lag.peakBytes>=RollingBacklog.warning ? DeskColor.amber:DeskColor.ink)
                .help(L("Extra data waiting on the card at each DMA read, excluding the normal read-ahead. The stop threshold is 128 MiB."))
            }
        }
    }

    private func moduleStatus(_ state:DeskLiveModule.State)->String {
        switch state {
        case .ready:return L("Ready")
        case .detected:return L("Detected")
        case .missing:return L("Not detected")
        case .unsupported:return L("Inventory only")
        case .fault:return L("Device check failed")
        case .unavailable:return L("Unavailable")
        }
    }

    private var modulePicker:some View {
        let modules=desk.liveModules
        let all=Set(modules.filter(\.selectable).map(\.port))
        return VStack(alignment:.leading,spacing:7) {
            HStack {
                Text(L("Input module")).font(.headline)
                Spacer()
                Button(L("Select all")) {desk.selectLiveGroup(.init(ports:all))}
                    .buttonStyle(.link).disabled(all.isEmpty || all==desk.liveGroup.ports)
            }
            ForEach(modules) { module in
                HStack {
                    Toggle(isOn:Binding(get:{desk.liveGroup.ports.contains(module.port)},set:{ enabled in
                        var ports=desk.liveGroup.ports
                        if enabled {ports.insert(module.port)} else {ports.remove(module.port)}
                        desk.selectLiveGroup(.init(ports:ports))
                    })) {
                        Text((module.role.map {$0+" · "} ?? "")+L("Port {0}",module.port))
                    }.toggleStyle(.checkbox)
                    .disabled(!module.selectable && !desk.liveGroup.ports.contains(module.port))
                    .accessibilityIdentifier("desk.live.port.\(module.port)")
                    Spacer()
                    Text(moduleStatus(module.state)).font(.caption)
                        .foregroundStyle(module.state == .ready ? DeskColor.accent:DeskColor.muted)
                }
            }
            if let reason=liveBlockReason {
                Text(reason).font(.caption).foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    private var liveBlockReason:String? {
        guard desk.liveGroup.command != nil else {return L("Select at least one input module.")}
        #if PXIE_NATIVE_DESK
        guard desk.squareCompatible(desk.liveCard) else {return L("Turn off PFI 1 or include its output card.")}
        #endif
        if !desk.devices.state.linked && desk.liveTarget==nil {
            return buffer==nil ? nil:desk.devices.state.explanation
        }
        guard let target=desk.liveTarget else {
            if desk.liveSetup != nil || desk.waitingForDevice || desk.locked {return nil}
            return L("Open Hardware to check the current session and input settings.")
        }
        if desk.liveCard=="AB" && target.version<RollingRate.pairVersion {
            return L("A + B requires driver v298 or later.")
        }
        if !target.liveAvailable(card:desk.liveCard,rate:desk.liveRate) {
            return L("Live is unavailable for this selection. Check the cards and sample rate under Hardware.")
        }
        return nil
    }

    private var liveParameters:some View {
        let choices=RollingRate.choices(paired:desk.liveCard=="AB",version:desk.liveTarget?.version)
        return Group {
            modulePicker
            Text(verbatim:buffer?.sampledInput.map {"CH \($0) · 1 Vpp · DC · 1 MΩ · 20 MHz"} ??
                 L("CH 0 + CH 1 · 1 Vpp · DC · 1 MΩ · 20 MHz"))
                .font(.caption).foregroundStyle(DeskColor.muted)
            #if PXIE_NATIVE_DESK
            if desk.squareSource==nil,desk.liveGroup.command != nil {
                DeskConnectionPicker(wiring:$desk.devices.liveConnections,card:desk.liveCard)
            }
            #endif
            Text(desk.liveCard=="AB" ? L("Rate per card"):L("Sample rate")).font(.headline)
            Picker(L("Sample rate"),selection:$desk.liveRate) {
                ForEach(choices,id:\.self) {item in
                    Text(verbatim:item.label).tag(item)
                }
            }.labelsHidden().frame(maxWidth:.infinity)
            .onAppear {if !choices.contains(desk.liveRate) {desk.liveRate = .mb200}}
            .onChange(of:choices) {rates in
                if !rates.contains(desk.liveRate) {desk.liveRate = .mb200}
            }
            Text(L("Live history cache")).font(.headline)
            Picker(L("Live history cache"),selection:$desk.liveCapacity) {
                ForEach(desk.liveRate.windowSizes,id:\.self) {size in
                    Text(verbatim:"\(size) MiB  ·  "+duration(UInt64(size)<<20,desk.liveRate)).tag(size)
                }
            }.labelsHidden().frame(maxWidth:.infinity)
        }.disabled(desk.locked)
    }

    private var controls:some View {
        VStack(alignment:.leading,spacing:14) {
            if capture != nil {groupControls} else if let buffer {fixedSettings(buffer)} else {
                liveParameters
                if desk.streamClip != nil {Button(L("Last clip")) {showClip=true}}
            }
            DeskDivider()
            if active {
                Button {held.toggle()} label: {
                    Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                        .frame(maxWidth:.infinity)
                }.disabled(desk.sdStopping)
                Button {stopCapture()} label: {
                    Label(L("Stop and keep history"),systemImage:"stop.fill").frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent).tint(DeskColor.amber)
                    .keyboardShortcut(.space,modifiers:[]).disabled(desk.sdStopping)
            } else if let r=recording {
                Text(showPoints ? L("Move through the saved samples."):L("Click the trace to choose an interval.")).font(.caption).foregroundStyle(DeskColor.muted)
                Slider(value:$selected,in:0...1).disabled(r.groups<=span)
                if shownScales != nil {
                    Text(L("NPY preserves raw samples")).font(.caption).foregroundStyle(DeskColor.muted)
                }
                Button {
                    if capture != nil {overview=false}
                    else {desk.inspectLive(start:destination,count:span,estimate:shownScales != nil)}
                } label: {
                    Label(L("Open selected samples"),systemImage:"scope").frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent).tint(DeskColor.accent).disabled(desk.locked)
                if capture==nil {HStack {
                    Button(desk.liveSaving ? L("Saving…"):L("Save .scope…")) {desk.exportLive()}
                    Spacer()
                    Button(L("Release from RAM")) {
                        if desk.liveUnsaved {release=true} else {desk.releaseLive()}
                    }
                }.disabled(desk.locked)}
            } else {
                #if PXIE_NATIVE_DESK
                if let plan=desk.liveSetup {
                    if !plan.supportsPassive {
                        Text(L("Disconnect all probes, signal, trigger and clock cables from both cards. Keep the chassis connected. Live starts after the self-test."))
                            .font(.callout).fixedSize(horizontal:false,vertical:true)
                    }
                    Button {desk.prepareLive(plan)} label: {
                        Label(plan.supportsPassive ? L("Start Live"):L("Cables disconnected · Start Live"),systemImage:"play.fill").frame(maxWidth:.infinity)
                    }.buttonStyle(.borderedProminent).tint(DeskColor.accent)
                        .disabled(!desk.recoveryAllowed || desk.liveGroup.command==nil)
                        .accessibilityIdentifier("desk.prepareLive")
                } else if desk.liveTarget==nil && desk.devices.state.linked {
                    Button(L("Hardware")) {desk.openHardwareSettings()}
                } else if desk.liveTarget == nil && !desk.devices.state.linked {
                    if desk.driverStep == nil {
                        Text(desk.devices.state.explanation).font(.caption).foregroundStyle(DeskColor.amber)
                    }
                    Button(L("Devices")) {desk.showingLive=false}
                } else {
                    startControls
                }
                #else
                startControls
                #endif
            }
            if showPoints,buffer != nil {DeskDivider();sineControls}
            Spacer(minLength:0)
        }
    }

    @ViewBuilder private var startControls:some View {
        if desk.bufferCapture != nil {
            Button(L("Stop"),action:desk.stop)
        } else {
            pointMenu
        }
        Button {desk.startLive()} label: {
            Label(L("Start Live"),systemImage:"play.fill").frame(maxWidth:.infinity)
        }.buttonStyle(.borderedProminent).tint(DeskColor.accent)
            .disabled(!ready).keyboardShortcut(.space,modifiers:[])
            .accessibilityIdentifier("desk.startLive")
        #if PXIE_NATIVE_DESK && os(macOS)
        DeskLiveReferenceButton(desk:desk)
        #endif
        if ready {
            Text(paired ? L("Both cards start on one pulse. Phase and probe delay have not been verified in Live."):
                 L("Only the selected card captures data. Both cards must be prepared."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
    }
}

/// A complete memory or record as extrema, with the part to analyze marked.
struct DeskLivePlot:View {
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts
    let view:RollingMemory.View?
    let automatic:Bool
    let card:String
    let scales:[CenteredLevels.Scale]?
    let sine:RollingSine.Answer?
    let marker:ClosedRange<Double>?
    let choose:(Double)->Void
    /// Label and colors of the second card.
    var peer="B"
    var vertical:[Int:DeskModel.Vertical]=[:]
    var selectable:Bool=false
    var sampledInput:Int?=nil
    @State private var hover:CGFloat?

    private func grid(_ context:inout GraphicsContext,_ w:CGFloat,_ h:CGFloat) {
        var lines=Path()
        for i in 0...10 {
            let x=CGFloat(i)*w/10
            lines.move(to:CGPoint(x:x,y:0));lines.addLine(to:CGPoint(x:x,y:h))
        }
        for i in 0...8 {
            let y=CGFloat(i)*h/8
            lines.move(to:CGPoint(x:0,y:y));lines.addLine(to:CGPoint(x:w,y:y))
        }
        context.stroke(lines,with:.color(DeskColor.line),lineWidth:0.6)
    }

    private func channel(_ i:Int,_ view:RollingMemory.View,_ canvas:inout GraphicsContext,
                         _ w:CGFloat,_ h:CGFloat,hit:Int?,peer:Bool=false) {
        let columns=peer ? (view.other ?? []):view.columns,exact=view.detail != nil
        let board=peer ? self.peer:card
        let scale=scales?[(peer ? 2:0)+i]
        var low:Int16=511,high:Int16 = -512
        for c in columns {
            low=min(low,i==0 ? c.lo0:c.lo1)
            high=max(high,i==0 ? c.hi0:c.hi1)
        }
        let center=vertical[i+(peer ? 2:0)]?.center ?? (automatic ? CGFloat(Int(high)+Int(low))/2:0)
        let range=automatic ? CGFloat(max(16,Int(high)-Int(low))):1024
        let color=DeskColor.trace((["A","B"].contains(board) ? board:peer ? "B":"A")+String(i))
        let height=sampledInput != nil ? h:h/(view.other==nil ? 2:4)
        let origin=sampledInput != nil ? 0:CGFloat(i+(peer ? 2:0))*height,row=origin+height/2+8
        let style=vertical[i+(peer ? 2:0)]
        let gain=max(1,height-(view.other==nil ? 38:29))/CGFloat(style?.baseDivision ?? Double(range))*CGFloat(style?.gain ?? 1)
        let original=canvas
        if style != nil {canvas.clip(to:Path(CGRect(x:0,y:origin+20,width:w,height:height-20)))}
        func y(_ v:Int16) -> CGFloat {row-(CGFloat(v)-center)*gain}
        let dx=w/CGFloat(max(1,columns.count-(exact ? 1:0)))
        func x(_ j:Int) -> CGFloat {(CGFloat(j)+(exact ? 0:0.5))*dx}

        if let scale {
            let zero=row-(CGFloat(-scale.zeroMV/scale.mvPerCode)-center)*gain
            if zero.isFinite,zero>origin+21,zero<origin+height-4 {
                var ground=Path()
                ground.move(to:CGPoint(x:0,y:zero));ground.addLine(to:CGPoint(x:w,y:zero))
                canvas.stroke(ground,with:.color(color.opacity(0.45)),style:StrokeStyle(lineWidth:0.8,dash:[2,4]))
            }
        }
        if let q=view.detail,q.edge != .free,q.edge.input==i,view.triggerOnB==peer {
            let line=y(Int16(q.threshold))
            if line>origin+20 && line<origin+height {
                var rule=Path()
                rule.move(to:CGPoint(x:0,y:line));rule.addLine(to:CGPoint(x:w,y:line))
                canvas.stroke(rule,with:.color(DeskColor.amber.opacity(0.72)),
                              style:StrokeStyle(lineWidth:1,dash:[4,4]))
            }
        }
        var top=Path(),bottom=Path(),dots=Path()
        var band=Path()
        for (j,c) in columns.enumerated() {
            let up=CGPoint(x:x(j),y:y(i==0 ? c.hi0:c.hi1))
            let down=CGPoint(x:x(j),y:y(i==0 ? c.lo0:c.lo1))
            if j==0 {top.move(to:up);bottom.move(to:down)}
            else {top.addLine(to:up);bottom.addLine(to:down)}
            if exact {
                if dx>=2.2 {
                    let r:CGFloat=dx>=5 ? 1.8:1.1
                    dots.addEllipse(in:CGRect(x:up.x-r,y:up.y-r,width:2*r,height:2*r))
                }
            } else {
                band.move(to:up);band.addLine(to:down)
            }
        }
        if exact {
            canvas.stroke(top,with:.color(color),style:StrokeStyle(lineWidth:1.18,lineJoin:.round))
            canvas.fill(dots,with:.color(color))
            if let sine,sine.key.channel==i+(peer ? 2:0),let corrected=sine.overlay?.codes,
               corrected.count==columns.count {
                var overlay=Path()
                for (j,v) in corrected.enumerated() {
                    let pt=CGPoint(x:x(j),y:row-(CGFloat(v)-center)*gain)
                    if j==0 {overlay.move(to:pt)} else {overlay.addLine(to:pt)}
                }
                canvas.stroke(overlay,with:.color(DeskColor.amber.opacity(0.78)),
                              style:StrokeStyle(lineWidth:0.95,lineJoin:.round))
            }
        } else {
            canvas.stroke(band,with:.color(color.opacity(0.22)),lineWidth:max(1,dx+0.1))
            canvas.stroke(top,with:.color(color),lineWidth:0.9)
            canvas.stroke(bottom,with:.color(color),lineWidth:0.9)
        }
        canvas=original
        let units=TriggerScale(calibration:scale,estimated:false)
        let bounds=units.text(Double(low),preference)+" … "+units.text(Double(high),preference)
        let label=Text(verbatim:"\(board) · CH \(i)    "+bounds).font(.system(size:11,weight:.medium,design:.monospaced))
        canvas.draw(label.foregroundColor(color),at:CGPoint(x:10,y:origin+7),anchor:.topLeading)
        if let j=hit {
            let value=i==0 ? columns[j].lo0:columns[j].lo1
            let point=CGPoint(x:x(j),y:y(value))
            canvas.fill(Path(ellipseIn:CGRect(x:point.x-3,y:point.y-3,width:6,height:6)),with:.color(color))
            let info=Text(verbatim:"#\(view.firstSample+UInt64(j))    "+units.text(Double(value),preference,digits:6)).font(.system(size:11,design:.monospaced))
            canvas.draw(info.foregroundColor(color),at:CGPoint(x:w-10,y:origin+7),anchor:.topTrailing)
        }
    }

    private func draw(_ canvas:inout GraphicsContext,_ size:CGSize) {
        let w=size.width,h=size.height
        guard w>1,h>=100 else {return}
        grid(&canvas,w,h)
        guard let view,!view.columns.isEmpty else {return}
        let n=view.columns.count
        let hit=view.detail==nil ? nil:hover.map{min(n-1,max(0,Int(($0/w*CGFloat(n-1)).rounded())))}
        func bar(_ position:Double,_ ink:Color) {
            let x=w*CGFloat(position)/CGFloat(max(1,n-1))
            var line=Path()
            line.move(to:CGPoint(x:x,y:0));line.addLine(to:CGPoint(x:x,y:h))
            canvas.stroke(line,with:.color(ink),lineWidth:1)
        }
        if let crossing=view.crossing {bar(crossing,DeskColor.amber.opacity(0.66))}
        if let hit {bar(Double(hit),DeskColor.ink.opacity(0.48))}
        for i in 0...1 where sampledInput==nil || sampledInput==i {
            channel(i,view,&canvas,w,h,hit:hit)
            if view.other != nil {channel(i,view,&canvas,w,h,hit:hit,peer:true)}
        }
        if let marker {
            let width=max(2,w*CGFloat(marker.upperBound-marker.lowerBound))
            let x=min(w-width,w*CGFloat(marker.lowerBound))
            let rect=Path(CGRect(x:x,y:0,width:width,height:h))
            canvas.fill(rect,with:.color(DeskColor.accent.opacity(0.13)))
            canvas.stroke(rect,with:.color(DeskColor.accent),lineWidth:1.2)
        }
    }

    var body:some View {
        GeometryReader {box in
            ZStack {
                Canvas {canvas,size in draw(&canvas,size)}
                if view==nil {
                    Label(L("Live waveform"),systemImage:"waveform.path").foregroundStyle(DeskColor.muted)
                }
            }.contentShape(Rectangle())
             .onContinuousHover { phase in
                 switch phase {
                 case .active(let point): if view?.detail != nil {hover=point.x}
                 case .ended:hover=nil
                 }
             }
             .gesture(DragGesture(minimumDistance:0).onChanged {
                 if selectable || marker != nil {choose(Double(max(0,min(1,$0.location.x/max(1,box.size.width)))))}
             })
        }.background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
         .clipShape(RoundedRectangle(cornerRadius:9))
    }
}

enum DeskLiveNotice:Equatable {
    case status(String,Bool,String?)
    case warning(String,String)
    case saved(URL)

    @MainActor @ViewBuilder func label(compact:Bool)->some View {
        switch self {
        case let .status(title,on,hint):
            HStack(spacing:7) {
                Circle().fill(on ? DeskColor.accent:DeskColor.amber).frame(width:7,height:7)
                Text(title).foregroundStyle(DeskColor.ink)
                if let hint,!compact {
                    Image(systemName:"memorychip")
                    Text(hint)
                }
            }.foregroundStyle(DeskColor.muted).help(hint ?? title)
        case let .warning(symbol,text):
            HStack(spacing:6) {
                Image(systemName:symbol).accessibilityLabel(text)
                if !compact {Text(text).textSelection(.enabled)}
            }.foregroundStyle(DeskColor.amber).help(text)
        case let .saved(url):
            HStack(spacing:6) {
                Button(L("Show in Finder")) {NSWorkspace.shared.activateFileViewerSelecting([url])}
                if !compact {Text(url.lastPathComponent).foregroundStyle(DeskColor.muted)}
            }.help(url.lastPathComponent)
        }
    }
}

struct DeskLiveNoticeKey:PreferenceKey {
    static let defaultValue:DeskLiveNotice?=nil
    static func reduce(value:inout DeskLiveNotice?,nextValue:()->DeskLiveNotice?) {
        if let next=nextValue() {value=next}
    }
}
