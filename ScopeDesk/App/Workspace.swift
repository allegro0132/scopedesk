import SwiftUI

private struct ZoomReadout: View {
    let value: String

    var body: some View {
        Text(verbatim: value + "×")
            .font(mono(11))
            .lineLimit(1)
            .minimumScaleFactor(0.65)
            .frame(width: 56)
    }
}

private struct LiveProbeButton:View {
    @ObservedObject var desk:DeskModel
    let name:String

    var body:some View {
        if let i=desk.liveProbeIndex(name) {
            let current=desk.liveProbeFactors[i]
            let next=current==1 ? 10:1
            Button {
                desk.setLiveProbe(next,channel:name)
            } label: {
                Text(verbatim:"\(current)×")
                    .font(mono(11,.bold))
                    .frame(width:30,height:24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(desk.channelTitle(name)+" · \(current)× → \(next)×")
            .accessibilityLabel(desk.channelTitle(name)+" · "+L("Input connections"))
            .accessibilityValue(Text(verbatim:"\(current)×"))
            .accessibilityIdentifier("desk.live.probe.\(i)")
        }
    }
}

/// Observe the displayed analysis directly. A GeometryReader can retain its
/// toolbar closure across plot changes even as the Live page advances.
private struct ToolbarWidthKey:EnvironmentKey {
    static let defaultValue=CGFloat.infinity
}

extension EnvironmentValues {
    /// Controls in a narrow toolbar use short labels or only their icons.
    var toolbarWidth:CGFloat {
        get {self[ToolbarWidthKey.self]}
        set {self[ToolbarWidthKey.self]=newValue}
    }
}

struct WaveformUnitMenu: View {
    @AppStorage(TriggerScale.Unit.key) private var unit = TriggerScale.Unit.millivolts
    var scale:TriggerScale? = nil

    var body:some View {
        Menu {
            Text(L("Waveform units"))
            WaveformUnitPicker().labelsHidden().pickerStyle(.inline)
            if let scale,!scale.units.contains(unit) {
                Divider()
                Text(L("Displayed on this input: {0}",scale.resolved(unit).rawValue))
            }
        } label: {
            HStack(spacing:5) {
                Text(verbatim:unit.rawValue).font(mono(12,.semibold)).frame(width:28)
                Image(systemName:"chevron.down").font(.system(size:9,weight:.semibold))
            }
            .foregroundStyle(DeskColor.accent)
            .frame(width:60,height:29)
            .background(DeskColor.background,in:RoundedRectangle(cornerRadius:8))
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .accessibilityIdentifier("desk.waveformUnit")
        .accessibilityLabel(L("Waveform units"))
        .accessibilityValue(Text(verbatim:unit.rawValue))
        .help(L("Waveform units")+" · "+unit.rawValue)
    }
}

/// Leaves the room to the plot tabs and the trigger switch.
struct ToolbarLabelStyle:LabelStyle {
    @Environment(\.toolbarWidth) private var width
    func makeBody(configuration:Configuration)->some View {
        if width<1700 {Label(configuration).labelStyle(.iconOnly)}
        else {Label(configuration).labelStyle(.titleAndIcon)}
    }
}

/// Keep corresponding Live controls aligned across trigger modes.
struct LiveActionLabel:ViewModifier {
    @Environment(\.toolbarWidth) private var width
    var secondary=false

    func body(content:Content)->some View {
        content.lineLimit(1).minimumScaleFactor(0.75)
            .frame(width:width<1700 ? (secondary ? 36:84):100,height:18)
    }
}

private struct DeskPlotTabs:View {
    @ObservedObject var desk:DeskModel

    var body:some View {
        let selected=desk.plot
        ViewThatFits(in:.horizontal) {
            HStack(spacing:3) {choices(selected,10)}.fixedSize()
            HStack(spacing:3) {choices(selected,8)}.labelStyle(.titleOnly).fixedSize()
            HStack(spacing:1) {choices(selected,5)}.labelStyle(.titleOnly).fixedSize()
            HStack(spacing:1) {choices(selected,2)}.labelStyle(.titleOnly).fixedSize()
            favorites(selected,[.time,.spectrum,.xy,.histogram,.logic])
            favorites(selected,[.time,.spectrum])
            Menu {
                choices(selected,4)
            } label:{
                Label(selected.label,systemImage:selected.icon)
            }.fixedSize()
        }
        .padding(3).background(DeskColor.background,in:RoundedRectangle(cornerRadius:8))
        .id(selected)
    }

    private func favorites(_ selected:DeskPlot,_ shortcuts:[DeskPlot])->some View {
        let shown=shortcuts.contains(selected) ? shortcuts:shortcuts+[selected]
        return HStack(spacing:2) {
            choices(selected,6,plots:shown).labelStyle(.titleOnly)
            Menu {choices(selected,4)} label:{
                Image(systemName:"ellipsis.circle").frame(width:22,height:23)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .accessibilityLabel(L("Analyze")).help(L("Analyze"))
        }.fixedSize()
    }
    private func choices(_ selected:DeskPlot,_ inset:CGFloat,plots:[DeskPlot]=DeskPlot.allCases)->some View {
        ForEach(plots,id:\.self) {plot in
            Button {desk.selectPlot(plot)} label:{
                Label(plot.label,systemImage:plot.icon)
            }
            .buttonStyle(Chip(color:DeskColor.accent,active:selected==plot,inset:inset))
            .accessibilityIdentifier("desk.plot."+(plot == .logic ? "bus":plot.rawValue))
            .accessibilityAddTraits(selected==plot ? .isSelected:[])
            .help(plot == .integrity ? L("Signal integrity · eye, jitter and edge measurements"):plot.label)
            .disabled(!desk.canSelectPlot(plot))
        }
    }
}

struct DeskWorkspace: View {
    @ObservedObject var desk: DeskModel
    @ObservedObject var language: DeskLanguage
    var live:ScopePresentation?=nil
    var waiting=false

    @State private var directOverview=false

    private var instrument:some View {
        Group {
            if let file=desk.playback {
                DeskContinuousWorkspace(desk:desk,language:language,file:file).id(ObjectIdentifier(file))
            } else if desk.showingLive {
                DeskLivePanel(desk:desk,language:language,groupOverview:$directOverview)
                    .id((desk.liveActive ?? desk.liveRecording?.memory).map(ObjectIdentifier.init))
            } else if let monitor=desk.sdStreamMonitor,let run=desk.sdTransfer {
                DeskStreamWorkspace(desk:desk,language:language,monitor:monitor,run:run)
                    .id(run.began)
            } else {
                standardWorkspace
            }
        }
        .onChange(of:desk.showingLive) { live in if !live {directOverview=false} }
    }

    var body:some View {
        Group {
            #if os(macOS)
            if desk.showingFleet {
                DeskFleetPanel(desk:desk,console:desk.fleet,pageMode:desk.fleetPage)
            } else {
                #if PXIE_NATIVE_DESK
                if desk.inGroupWorkspace {
                    DeskLiveReference(desk:desk,console:desk.fleet,language:language)
                } else {instrument}
                #else
                instrument
                #endif
            }
            #else
            instrument
            #endif
        }
        // Redraw even cached Canvas labels, without recreating DeskModel or
        // detaching the acquisition lifetime handlers below.
        .id(language.active)
        .environment(\.locale, language.locale)
        .foregroundStyle(DeskColor.ink).background(DeskColor.background)
        .tint(DeskColor.accent)
        .frame(minWidth: 1130, minHeight: 735)
        .preferredColorScheme(.dark)
        #if PXIE_NATIVE_DESK && os(macOS)
        .background(DeskScopeOptions(desk:desk,scope:desk.scopeGroup))
        .onChange(of:desk.inGroupWorkspace) {active in
            if !active {desk.scopeGroup.cancelLive();desk.scopeGroup.stopAll()}
        }
        #endif
        .task(id: desk.key) { await desk.refreshForView() }
        .onChange(of: language.active) { value in
            desk.status = L("Language changed to {0}.", value.nativeName)
            if !desk.running { Task { await desk.refreshAnalysis() } }
        }
        .onChange(of: desk.running) { running in
            if !running, desk.current == nil { Task { await desk.refreshAnalysis() } }
        }
        #if PXIE_NATIVE_DESK
        .sheet(isPresented:$desk.showingClock) {DeskClockPanel(desk:desk)}
        #endif
        .sheet(isPresented:$desk.showingStreamMemory) {DeskRAMLibrary(desk:desk)}
        .onOpenURL { url in if url.isFileURL { desk.open(url) } }
        .dropDestination(for:URL.self) { urls,_ in
            guard !desk.locked,!desk.readingTables,urls.count==1,let url=urls.first,url.isFileURL else {return false}
            desk.open(url)
            return true
        }
        .onDisappear {
            #if PXIE_NATIVE_DESK && os(macOS)
            desk.scopeGroup.cancelLive()
            desk.scopeGroup.stopAll()
            desk.fleet.stopAll()
            #endif
            #if PXIE_NATIVE_DESK
            desk.stopSquare()
            #endif
            desk.stop()
        }
        .alert("ScopeDesk", isPresented: Binding(get: { desk.error != nil }, set: { if !$0 { desk.error = nil } })) {
            Button(L("OK")) { desk.error = nil }
        } message: { Text(desk.error ?? "") }
        .alert(L("Capture the next frame from card {0}?", desk.request.card), isPresented: $desk.confirmSingle) {
            Button(L("Cancel"), role: .cancel) {}
            Button(L("Disconnected, Capture Once")) { desk.scan(single: true) }
        } message: {
            Text(L("Confirm that both cards are disconnected from all BNC cables, probes, external clocks and trigger lines. The host will arm the FIFO once, send a completion pulse if needed and replace the normal capture cache for the selected card."))
        }
    }

    private var standardWorkspace:some View {
        VStack(spacing:0) {
            if desk.sdOpening != nil || desk.sdStartReport != nil {
                HStack(spacing:14) {
                    PulseMark().frame(width:32,height:24)
                    #if PXIE_NATIVE_DESK
                    DeskNavigation(desk:desk)
                    #else
                    Text("ScopeDesk").font(.system(size:19,weight:.semibold))
                    #endif
                    WaveformUnitMenu()
                    Image(systemName:"chevron.right").font(.caption.bold()).foregroundStyle(DeskColor.muted)
                    Text(desk.sdOpening != nil || desk.sdStartReport?.fromFile==true
                         ? L("Recording replay"):L("Acquisition result")).font(.system(size:15,weight:.medium))
                    Spacer()
                    LanguageMenu(language:language)
                    Button {desk.choose()} label:{Label(L("Open"),systemImage:"folder")}
                        .buttonStyle(.plain).keyboardShortcut("o").disabled(desk.locked)
                }.padding(.horizontal,18).frame(height:60)
            } else if desk.devices.displaying {
                DeskDeviceToolbar(desk:desk, language:language)
            } else {
                GeometryReader { size in toolbar(dense: size.size.width < 1270) }.frame(height: 60)
            }
            DeskDivider()
            #if PXIE_NATIVE_DESK
            if desk.devices.displaying && desk.devices.bufferMode && desk.sdTransfer == nil &&
                desk.sdOpening == nil && desk.sdStartReport == nil {
                DeskBufferBar(desk:desk)
                DeskDivider()
            }
            #endif
            if let opening=desk.sdOpening {
                DeskOpeningView(opening:opening)
            } else if let run = desk.sdTransfer {
                DeskTransferWorkspace(run:run,stream:desk.sdStreamMonitor,full:desk.sdFullMonitor,
                                      stopping:desk.sdStopping)
                    .id(run.began)
            } else if let report=desk.sdStartReport {
                DeskStartReportView(desk:desk,report:report)
            } else {
                HStack(spacing: 0) {
                    if desk.devices.displaying {
                        DeskDeviceWorkspace(desk:desk)
                    } else {
                        signalWorkspace()
                    }
                    if desk.devices.displaying {
                        if !desk.devices.list.isEmpty {
                            DeskDivider(vertical:true)
                            DeskHardwareInfo(desk:desk).frame(width:322).background(DeskColor.panel)
                        }
                    } else {
                        DeskDivider(vertical: true)
                        DeskInspector(desk: desk, language: language).frame(width: 322).background(DeskColor.panel)
                    }
                }
            }
            if desk.sdStop != nil || desk.sdTransfer?.canStopAfterStep==true {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    TimelineView(.periodic(from:.now,by:0.25)) { _ in
                        let handoff=desk.sdStreamMonitor?.handoff
                        HStack(spacing:12) {
                            Text(desk.status)
                            Spacer()
                            if handoff?.receiving==true {
                                Label(L("Capture finished · transferring to memory"),systemImage:"memorychip")
                                    .foregroundStyle(DeskColor.muted)
                            } else {
                                Button(handoff != nil ? L("Cancel before capture") :
                                        desk.sdTransfer?.canStopAfterStep==true ? L("Stop after this step"):L("Stop after this window")) {
                                    desk.stop()
                                }.disabled(desk.sdStopping)
                            }
                        }
                    }
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            if desk.sdStartReport==nil && desk.sdOpening==nil {
                DeskDivider()
                footer
            }
        }
    }

    func toolbar(dense: Bool, feedActions:AnyView?=nil,feedName:String="",hardwareButton:AnyView?=nil) -> some View {
        HStack(spacing: dense ? 8 : 13) {
            PulseMark().frame(width: 32, height: 24)
            if let hardwareButton {hardwareButton}
            else if feedActions != nil {Label(feedName,systemImage:"waveform.path").foregroundStyle(DeskColor.accent)}
            else {
                #if PXIE_NATIVE_DESK
                DeskNavigation(desk:desk)
                #else
                DeskDeviceButton(desk:desk)
                if desk.liveRecording != nil {DeskLiveButton(desk:desk,compact:true)}
                #endif
            }
            WaveformUnitMenu(scale:desk.adcScale(desk.primary))
            Spacer()
            DeskPlotTabs(desk:desk)
            Spacer()
            LanguageMenu(language: language)
            if feedActions == nil {
                Button { desk.choose() } label: { Label(L("Open"), systemImage: "folder") }
                    .buttonStyle(.plain).keyboardShortcut("o").disabled(desk.locked)
            }
            Menu {
                Button(L("Export Selection as NPY…")) {desk.export(.npy)}
                Button(L("Export Selection as CSV…")) { desk.export(.csv) }.keyboardShortcut("e")
                if desk.frame.unit == "FS", !desk.exportMath, desk.frame.intervalS != nil {
                    Button(L("Export Selection as WAV…")) { desk.export(.wav) }
                }
                if desk.frame.peakWidth != nil {
                    Button(L("Export Primary Channel Peaks as CSV…")) { desk.export(.peaks) }
                }
                if desk.match != nil && desk.frame.intervalS != nil {
                    Button(L("Export Trigger-Relative CSV…")) { desk.export(.relativeCSV) }
                }
                Button(L("Save Selection as Snapshot…")) { desk.export(.snapshot) }
                if desk.plot.radio, desk.usesQuadrature, desk.radioPair, !desk.exportMath, desk.frame.intervalS != nil {
                    Button(L("Export Raw I/Q as a SigMF Pair…")) { desk.export(.sigmf) }
                }
                if desk.page.math != nil {
                    Divider()
                    Toggle(L("Export Only the Math Channel"), isOn: $desk.exportMath)
                }
                Divider()
                Button(L("Export Measurement Report as JSON…")) { desk.export(.report) }.disabled(desk.current == nil)
                if desk.plot.meter, desk.displayedMeter != nil {
                    Button(L("Export All Meter Readings as CSV…")) { desk.export(.meter) }
                }
                if desk.logicReport != nil {
                    Button(L("Export All Protocol Events in Selection as CSV…")) { desk.export(.decoded) }
                }
                if let report = desk.current?.pwm {
                    Button(report.settings.issuesOnly ? L("Export All Flagged Cycles as CSV…") : L("Export All PWM Cycles as CSV…")) { desk.export(.cycles) }
                }
                if desk.current?.integrity?.eye != nil {
                    Button(L("Export Eye Mask Violations as CSV…")) { desk.export(.mask) }
                    Button(L("Export TIE by Edge as CSV…")) { desk.export(.timing) }
                }
                if desk.current?.audio?.fundamentalHz != nil {
                    Button(L("Export Fundamental and Harmonics as CSV…")) { desk.export(.harmonics) }
                }
                if desk.current?.spectrum != nil || desk.current?.audio != nil {
                    Button(L("Export Spectrum as CSV…")) { desk.export(.spectrum) }
                }
                if let rf = desk.current?.rf {
                    Button(L("Export Full-Band Traces as CSV…")) { desk.export(.rfTrace) }
                    Button(L("Export Zero-Span Power by Frame as CSV…")) { desk.export(.rfTrend) }
                    if rf.waterfall.rows > 0 {
                        Button(L("Export Waterfall Matrix as CSV…")) { desk.export(.waterfall) }
                    }
                }
                if desk.current?.iq != nil { Button(L("Export I/Q Samples and Envelope as CSV…")) { desk.export(.iq) } }
                if let vsa = desk.current?.vsa, vsa.symbolCount > 0 {
                    Button(L("Export All Symbols and Errors as CSV…")) { desk.export(.symbols) }
                }
            } label: { Label(L("Export"), systemImage: "square.and.arrow.up") }
                .menuStyle(.borderlessButton).fixedSize().disabled(desk.locked || waiting)
                .accessibilityIdentifier("desk.export")
            DeskDivider(vertical: true).frame(height: 21)
            if let feedActions {feedActions.fixedSize(horizontal:true,vertical:false)}
            else if desk.corrected != nil {
                Button {desk.reopenOriginal()} label:{
                    Label(L("Original recording"),systemImage:"arrow.uturn.backward")
                }.disabled(desk.locked)
            } else if let view=desk.phaseReplay {
                Button {NSWorkspace.shared.activateFileViewerSelecting([view.archive.folder])} label:{
                    Label(L("Show in Finder"),systemImage:"folder")
                }.disabled(desk.locked)
            } else if let recording = desk.replayedSD200 {
                if let nav = desk.replayNavigation {
                    replayStepper(nav)
                } else {
                    Button { desk.openSD200(page:recording.focus) } label: {
                        Label(L("Reopen reference"),systemImage:"arrow.counterclockwise")
                    }.disabled(desk.locked)
                }
            } else {
                acquisitionButtons
            }
        }
        .padding(.horizontal, dense ? 12 : 18).frame(height: 60).background(DeskColor.panel)
    }

    @ViewBuilder private var acquisitionButtons: some View {
        Button {
            desk.acquire()
        } label: {
            Label(desk.request.source == .device ? L("Read Cache") : L("Single"), systemImage: "forward.end.fill")
                .font(.system(size: 12, weight: .medium)).padding(.horizontal, 10).frame(height: 30)
                .background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 6))
        }.buttonStyle(.plain).disabled(desk.locked || desk.request.source == .device && !desk.canReadCache)
            .opacity(desk.request.source == .device && !desk.canReadCache ? 0.42 : 1)
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .help(L("Acquire once or read the current device cache"))
        Button { if desk.running { desk.stop() } else { desk.acquire(loop: true) } } label: {
            Label(runLabel,
                  systemImage: desk.running ? "stop.fill" : "play.fill")
                .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DeskColor.well)
                .frame(width: 84, height: 31)
                .background(desk.running ? DeskColor.amber : DeskColor.accent, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain).keyboardShortcut("r")
        .disabled(desk.busy || desk.detecting || !canRun)
        .opacity(canRun ? 1 : 0.36)
        .help(desk.running ? L("Stop and freeze the current frame") : canRun ? L("Run continuously") : L("Enable read-only monitoring in the acquisition panel first."))
    }

    private func replayStepper(_ nav:DeskModel.ReplayNavigation) -> some View {
        let back = nav.pages ? L("Previous page") : L("Previous record")
        let next = nav.pages ? L("Next page") : L("Next record")
        return HStack(spacing:3) {
            Button { desk.stepReplay(-1) } label: {
                Image(systemName:"chevron.left").frame(width:26,height:30).contentShape(Rectangle())
            }
            .keyboardShortcut("[",modifiers:.command)
            .accessibilityLabel(back).help(back)
            .disabled(!nav.allows(-1)).opacity(nav.allows(-1) ? 1:0.35)
            Text(verbatim:String(nav.index)+" / "+String(nav.count)).font(mono(12,.semibold))
                .foregroundStyle(DeskColor.accent).frame(minWidth:58)
                .help(nav.pages ? L("Page in this recording") : L("Record in this file"))
            Button { desk.stepReplay(1) } label: {
                Image(systemName:"chevron.right").frame(width:26,height:30).contentShape(Rectangle())
            }
            .keyboardShortcut("]",modifiers:.command)
            .accessibilityLabel(next).help(next)
            .disabled(!nav.allows(1)).opacity(nav.allows(1) ? 1:0.35)
        }.buttonStyle(.plain).fixedSize()
        .background(DeskColor.raised,in:RoundedRectangle(cornerRadius:7))
        .disabled(desk.locked)
    }

    private var canRun: Bool { desk.running || desk.request.source != .device || (desk.request.monitorCache && desk.canReadCache) }

    private var runLabel: String {
        if desk.running { return L("Stop") }
        switch desk.request.source {
        case .file: return desk.request.followLatest ? L("Follow") : L("Replay")
        case .device: return L("Monitor")
        case .simulation: return L("Run")
        }
    }

    @ViewBuilder private var sampleRateInfo:some View {
        let frame=desk.frame
        // Onboard records keep one rate. Only the display skips samples.
        let interval=desk.acquiredIntervalS
        if frame.nominalClock, let dt=interval {
            Text(L("Nominal · {0}",compact(1/dt,"S/s"))).font(mono()).foregroundStyle(DeskColor.amber)
        } else {
            Text(interval.map { compact(1 / $0, "S/s") } ?? L("Unknown clock")).font(mono())
        }
    }

    @ViewBuilder private func sourceInfo(receiving:Bool,analysisMenu:AnyView?,hardwareTrigger:Bool) -> some View {
        let frame = desk.frame
        let origin = frame.metadata.origin
        HStack(spacing: 9) {
            Circle().fill(desk.running || receiving ? DeskColor.accent : DeskColor.muted).frame(width: 7, height: 7)
            if let item = desk.sdRecording, !desk.running {
                Label(L("Recording replay"),systemImage:"folder").font(.system(size:12,weight:.semibold))
                    .foregroundStyle(DeskColor.blue).help(item.file.lastPathComponent)
            } else {
                Text(desk.running || receiving ? L("Running") : L("Frozen")).font(.system(size: 12, weight: .semibold))
            }
            let source=desk.recordingDisplay?.sourceLabel(frame.displaySource) ?? frame.displaySource
            Text(source).lineLimit(1).truncationMode(.middle).foregroundStyle(DeskColor.muted)
                .minimumScaleFactor(0.85).layoutPriority(-1).help(frame.displaySource)
            if frame.metadata.details["analogPath"]=="internalQuadReference" {
                Text(L("Internal reference")).font(mono(10,.semibold)).foregroundStyle(DeskColor.amber)
            }
            if origin == "fixture" || origin == "simulation" || frame.metadata.details["simulated"]=="true" {
                Text(origin == "fixture" ? L("Synthetic archive") : "SIM").font(mono(10, .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2).foregroundStyle(DeskColor.blue)
                    .background(DeskColor.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
            }
            if frame.metadata.format == "ddc", let stride = frame.metadata.details["sourceStride"] {
                Text("DDC ÷" + stride).font(mono(10.5, .semibold)).foregroundStyle(DeskColor.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(DeskColor.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
                    .help(desk.followsDDC ? L("Single and Run apply the same DDC settings to subsequent input pages.") : L("Downconverted I/Q"))
            }
            if frame.metadata.format == "pxcap" || frame.metadata.format == "sigmf" && frame.metadata.records > 1 {
                Text(L("Record {0}/{1}", frame.metadata.record, frame.metadata.records)).font(mono(11))
            }
            if frame.metadata.format == "dma", let card = frame.metadata.details["card"],
               let slot = frame.metadata.details["dmaRecord"] {
                let info = frame.metadata.details
                let kind = ["normalADC": L("Normal ADC"), "internalFlash11": L("Internal pattern")][info["source"] ?? ""] ?? "DMA"
                Text(L("Card {0} · slot {1} · {2}", card, slot, kind)).font(mono(11, .medium)).foregroundStyle(DeskColor.blue)
                if let start = info["windowStartBytes"], let offset = info["slotOffsetBytes"] {
                    Text(L("Window start {0} B", start)).font(mono(11))
                        .help(L("Offset {1} bytes in hardware slot {0}. This is record 1 in the file. Sample indices start at the first sample of this transfer.", slot, offset))
                }
            }
            if !hardwareTrigger {DeskDivider(vertical: true).frame(height: 13)}
            let count=sampleCountText(desk.historyTrace?.span ?? frame.count)
            if let analysisMenu {analysisMenu} else {Text(count).font(mono())}
            if analysisMenu == nil {sampleRateInfo}
            if let width=frame.metadata.details["liveStride"] {
                Text(L("1 in {0} samples",width)).foregroundStyle(DeskColor.accent)
                    .help(L("Levels use all samples. Timing, spectrum and waveform export use regularly spaced raw samples. Zoom in to avoid aliasing."))
            } else if let width = frame.peakWidth {
                Text(L("Peaks · {0} samples", width)).foregroundStyle(DeskColor.accent)
            } else if frame.metadata.details["acquisition"] == "average", let n = frame.metadata.details["averages"] {
                Text(L("Average ×{0}", n)).foregroundStyle(DeskColor.accent)
            } else if frame.metadata.details["acquisition"] == "roll" {
                Text(L("Roll")).font(mono(12, .medium)).foregroundStyle(DeskColor.accent)
            }
            if desk.panTrigger != nil {
                Text(L("Triggered")).foregroundStyle(DeskColor.amber)
            } else if desk.match != nil {
                Text(L("Trigger {0}/{1}", desk.matchIndex + 1, desk.matches.count)).foregroundStyle(DeskColor.amber)
            }
        }.lineLimit(1).fixedSize(horizontal: false, vertical: true)
    }

    private var inputMenu: some View {
        HStack(spacing: 7) {
            Button { desk.returnToInput() } label: {
                Label(L("DDC input"), systemImage: "arrow.uturn.backward").help(L("Back to DDC input"))
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            Menu {
                if let sample = desk.selectedVectorSample {
                    Button(desk.plot == .vsa ? L("Locate current symbol") : L("Locate current sample")) { desk.returnToInput(at: sample) }
                }
                if desk.cursors {
                    Button(L("Cursor A · sample {0}", desk.a)) { desk.returnToInput(at: Double(desk.a)) }
                    Button(L("Cursor B · sample {0}", desk.b)) { desk.returnToInput(at: Double(desk.b)) }
                }
                Button(L("Selection start")) { desk.returnToInput(at: Double(desk.gateRange.lowerBound)) }
                Button(L("Selection end")) { desk.returnToInput(at: Double(desk.gateRange.upperBound - 1)) }
            } label: { Text(L("Locate")).help(L("Source sample")) }.menuStyle(.borderlessButton)
        }.fixedSize().disabled(desk.locked).help(L("Restore waveform and selection before DDC stage {0}", desk.ddcDepth))
    }

    private var wordMenu: some View {
        Menu {
            if desk.cursors {
                Button(L("Cursor A · sample {0}", desk.a)) { desk.revealPCMWord(at: desk.a) }
                Button(L("Cursor B · sample {0}", desk.b)) { desk.revealPCMWord(at: desk.b) }
                Divider()
            }
            Button(L("Selection start · sample {0}", desk.gateRange.lowerBound)) {
                desk.revealPCMWord(at: desk.gateRange.lowerBound)
            }
            Button(L("Selection end · sample {0}", desk.gateRange.upperBound - 1)) {
                desk.revealPCMWord(at: desk.gateRange.upperBound - 1)
            }
        } label: { Label(L("Bus word"), systemImage: "arrow.turn.up.left") }
            .fixedSize().menuStyle(.borderlessButton).disabled(desk.locked || desk.heldMeter != nil)
            .help(L("Return to the bus word for sample {0}", desk.primary))
    }

    private func historyMenu(hold:Binding<Bool>?) -> some View {
        Menu {
            ForEach(desk.history) { saved in
                let frame = saved.frame
                Button(L("#{0}   {1}   ·   {2} samples   ·   start {3}", saved.serial, frame.displaySource, frame.count, frame.first)) {
                    hold?.wrappedValue=true
                    desk.restore(saved)
                }
            }
        } label: { Label(L("History {0}", desk.history.count), systemImage: "clock.arrow.circlepath") }
            .fixedSize().menuStyle(.borderlessButton).disabled(desk.locked)
    }

    @ViewBuilder private var channelBar: some View {
        if waiting {analogBar}
        else if desk.plot == .logic {
            HStack(spacing: 14) {
                Button { desk.busAcquisition=false } label: {
                    Label(desk.logic.bus.title, systemImage: "waveform.path")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(DeskColor.accent)
                }
                ForEach(Array(desk.logic.names.enumerated()), id: \.offset) { _, name in
                    if !name.isEmpty {
                        Text(desk.inputLabel(name) + " · " + desk.logic.bus.pin(name, desk.logic)).font(mono(11))
                            .foregroundStyle(DeskColor.trace(name))
                    }
                }
                Spacer(minLength: 0)
                Button { desk.busView.magnify(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(desk.busView.travel == 0)
                ZoomReadout(value: compact(desk.busView.zoom, digits: 3))
                Button { desk.busView.magnify(2) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(desk.busView.range.count == 1)
                Button { desk.busView = ScopeViewport(desk.gateRange); desk.selectedLogicIndex = nil } label: {
                    Image(systemName: "arrow.counterclockwise")
                }.help(L("Show full decode range")).keyboardShortcut("0")
            }.buttonStyle(.plain).padding(.horizontal, 14).frame(height: 46).background(DeskColor.panel)
        } else if desk.plot.radio { RadioBar(desk: desk) }
        else { analogBar }
    }

    private var channelButtons: some View {
        HStack(spacing: 10) {
            ForEach(desk.channels, id: \.self) { name in
                let color = DeskColor.trace(name)
                let visible = !desk.hidden.contains(name)
                HStack(spacing: 5) {
                    Button { desk.toggle(name) } label: {
                        Image(systemName: visible ? "eye" : "eye.slash").font(.system(size: 11))
                    }
                    .help(L("Show or hide {0}", desk.channelTitle(name)))
                    Button { desk.selectInput(name) } label: { Text(desk.channelTitle(name)).font(mono(12, .bold)) }
                        .help(desk.inputLabel(name,detailed:true))
                        .accessibilityAddTraits(desk.primary == name ? .isSelected : [])
                    LiveProbeButton(desk:desk,name:name)
                }
                .buttonStyle(.plain).foregroundStyle(desk.primary == name ? DeskColor.background:color).opacity(visible ? 1 : 0.46)
                .padding(.horizontal, 9).frame(height: 26)
                .background(color.opacity(desk.primary == name ? 1 : 0.06), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(color.opacity(desk.primary == name ? 0.41 : 0.10)))
            }
        }.fixedSize()
    }

    private var channelSelection:some View {
            ViewThatFits(in: .horizontal) {
                channelButtons.id(desk.primary)
                HStack {
                    Picker(L("Primary"), selection: Binding(get: { desk.primary }, set: desk.selectInput)) {
                        ForEach(desk.channels, id: \.self) { name in Text(desk.channelTitle(name)).tag(name) }
                    }.fixedSize()
                    LiveProbeButton(desk:desk,name:desk.primary)
                    Menu(L("Showing {0} / {1}", desk.visible.count, desk.channels.count)) {
                        ForEach(desk.channels, id: \.self) { name in
                            Button { desk.toggle(name) } label: {
                                Label(desk.channelTitle(name), systemImage: desk.hidden.contains(name) ? "eye.slash" : "eye")
                            }
                        }
                    }.fixedSize()
                }
            }
    }
    private var analogBar:some View {
        HStack(spacing:9) {
            #if PXIE_NATIVE_DESK && os(macOS)
            if let live {DeskPhysicalChannels(group:live,desk:desk)}
            else {channelSelection}
            #else
            channelSelection
            #endif
            Spacer(minLength:0)
            if desk.plot == .time {
                Button {
                    #if PXIE_NATIVE_DESK && os(macOS)
                    live?.centerSoloTrack(desk)
                    #endif
                    desk.autoScale()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Label(L("AutoScale"), systemImage: "scope").fixedSize()
                        Image(systemName: "scope")
                    }
                }.foregroundStyle(DeskColor.accent).help(L("Set timebase, vertical scale and trigger level from the primary channel"))
                    .keyboardShortcut("u").disabled(waiting)
                Button {
                    desk.stacked.toggle()
                    #if PXIE_NATIVE_DESK && os(macOS)
                    live?.link.scope.layout.overlay = !desk.stacked
                    #endif
                } label: {
                    Label(desk.stacked ? L("Stack") : L("Overlay"), systemImage: desk.stacked ? "square.stack.3d.up" : "square.on.square")
                }.buttonStyle(.plain).help(L("Switch between stacked and overlaid traces"))
                    .accessibilityIdentifier("scope.overlay")
                DeskDivider(vertical: true).frame(height: 16)
                Group {
                if desk.canShowDeepTrigger {
                    Button {desk.showDeepTrigger()} label:{Image(systemName:"smallcircle.fill.circle")}
                        .help(L("Trigger point")).accessibilityLabel(L("Trigger point"))
                        .accessibilityIdentifier("desk.buffer.trigger")
                } else if desk.historyView != nil {
                    Button {desk.followLatest()} label:{Image(systemName:"forward.end.fill")}
                        .help(L("Follow latest samples"))
                }
                Button { desk.toggleCursor() } label: { Label(L("Cursor"), systemImage: "arrow.left.and.right") }
                    .buttonStyle(Chip(color: DeskColor.blue, active: desk.cursors)).keyboardShortcut("k")
                Button { desk.zoomTime(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(desk.horizontalView.travel==0)
                let zoom=desk.horizontalView.zoom
                ZoomReadout(value: zoom >= 1000 ? String(format: "%.0f", zoom) : compact(zoom, digits: 3))
                Button { desk.zoomTime(2) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(desk.horizontalView.range.count==1)
                Button { desk.resetTime() } label: { Image(systemName: "arrow.counterclockwise") }.help(L("Reset horizontal view")).keyboardShortcut("0")
                }.disabled(waiting)
            } else if waiting {
                Text(desk.plot.label)
            } else {
                Text(desk.plot.label + "  /  " + desk.inputLabel(desk.primary)).foregroundStyle(DeskColor.trace(desk.primary))
                Text("·  " + sampleCountText(desk.gateRange.count)).foregroundStyle(DeskColor.muted)
            }
        }.buttonStyle(.plain).font(.system(size: 12)).padding(.horizontal, 14).frame(height: 46)
            .background(DeskColor.panel)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if desk.busy || desk.detecting { ProgressView().controlSize(.mini) }
            else { Image(systemName: "waveform.path").foregroundStyle(DeskColor.accent) }
            let message=desk.recordingDisplay?.sourceLabel(desk.localizedStatus) ?? desk.localizedStatus
            Text(desk.devices.displaying && !desk.busy ? desk.devices.stateTitle : message).lineLimit(1)
            Spacer()
            if !desk.memoryRecords.isEmpty {
                Button {desk.showingStreamMemory=true} label:{
                    Label(DeskStreamPlan.storage(desk.memoryBytes),systemImage:"memorychip")
                }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
                    .help(L("In-memory recordings")).accessibilityIdentifier("desk.stream.memory")
            }
            if let transfer=desk.sdTransfer {
                if !transfer.passive {
                    Text(L("Keep external cables disconnected.")).foregroundStyle(DeskColor.muted)
                }
            } else if desk.devices.displaying {
                Text(L("Manual rescans do not start capture.")).foregroundStyle(DeskColor.muted)
            } else if desk.frame.intervalS == nil {
                Text(L("Clock and BNC mapping unverified · sample indices only")).foregroundStyle(DeskColor.amber)
            } else {
                Text(L("Source start {0}   ·    ", desk.frame.first) + desk.duration(desk.frame.count - 1))
            }
            DeskDivider(vertical: true).frame(height: 13)
            Button { if desk.plot == .logic {desk.selectPlot(.time)};desk.inspector = 3 } label: {
                Label(desk.shared ? L("MCP shared") : L("MCP off"), systemImage: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(desk.shared ? DeskColor.accent : DeskColor.muted)
            }.buttonStyle(.plain)
        }.foregroundStyle(DeskColor.muted).font(.system(size: 11.5)).padding(.horizontal, 18).frame(height: 32)
    }

    private var standby:some View {
        Canvas {ctx,size in
            let g=PlotGeometry(size)
            g.grid(&ctx)
            #if PXIE_NATIVE_DESK && os(macOS)
            if let live {
                let keys=live.link.shown
                let rows=max(1,desk.stacked ? keys.count:1)
                if let span=live.peers.window {
                    for i in 0...5 {
                        let x=Double(i)/5
                        g.label(span.label(span.time(x)),g.x(x),g.y(1)+14,&ctx,
                            anchor:i==0 ? .leading:i==5 ? .trailing:.center)
                    }
                }
                for (i,key) in keys.enumerated() {
                    let pos=(Double(i)+0.5)/Double(keys.count)
                    if g.height/Double(keys.count)>=11 || i%2==0 {
                        g.label(key.short,g.left-5,g.y(pos),&ctx,anchor:.trailing,color:key.color,size:10,weight:.bold)
                    }
                    if let line=live.peers.lines[key],let span=live.peers.window,let limits=line.limits {
                        let scale=max(1,max(abs(limits.lowerBound),abs(limits.upperBound)))*2.4
                        let lane=Lane(name:key.short,index:PeakIndex([limits.lowerBound,limits.upperBound]),color:key.color,
                            center:0,division:scale,position:desk.stacked ? pos:0.5,height:1/Double(rows),divisions:1,shift:0)
                        line.draw(&ctx,g,lane,window:span)
                    }
                }
                if !live.peers.lines.isEmpty {return}
                g.label(live.link.waiting,g.x(0.5),g.y(0.5),&ctx,color:DeskColor.muted,size:13)
            }
            #endif
        }.accessibilityIdentifier("scope.timeline")
    }

    func signalWorkspace(receiving:Bool=false,hardwareAxes:HardwareTriggerAxes?=nil,hold:Binding<Bool>?=nil,analysisMenu:AnyView?=nil,sampleRateMenu:AnyView?=nil,progress:AnyView?=nil) -> some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                if waiting {
                    Circle().fill(receiving ? DeskColor.accent:DeskColor.muted).frame(width:7,height:7)
                    #if PXIE_NATIVE_DESK && os(macOS)
                    Text(live?.link.waiting ?? L("Waiting for samples…")).lineLimit(1)
                        .accessibilityIdentifier("scope.status")
                    #else
                    Text(L("Waiting for samples…"))
                    #endif
                    analysisMenu
                } else {
                    sourceInfo(receiving:receiving,analysisMenu:analysisMenu,hardwareTrigger:hardwareAxes != nil)
                        .layoutPriority(progress == nil ? 0:1)
                }
                #if PXIE_NATIVE_DESK && os(macOS)
                if let live,live.inputs.count>2,!live.peers.timing.isEmpty,progress==nil {
                    let message=live.peers.timing
                    ViewThatFits(in:.horizontal) {
                        Text(verbatim:message).font(.caption).fixedSize()
                        Image(systemName:"clock")
                    }.help(message).foregroundStyle(live.peers.warning ? DeskColor.amber:DeskColor.muted)
                        .accessibilityLabel(message).accessibilityIdentifier("scope.timing.reference")
                }
                #endif
                if let progress {progress.frame(maxWidth:.infinity,alignment:.trailing)}
                else {Spacer(minLength: 8)}
                if desk.pcmBus != nil, desk.frame.channels.contains(desk.primary) {
                    wordMenu
                }
                if desk.hasDDC { inputMenu }
                if let sampleRateMenu {sampleRateMenu}
                else if analysisMenu != nil && !waiting {sampleRateInfo.lineLimit(1)}
                if !waiting && desk.keepsRecentFrames {historyMenu(hold:hold)}
            }.frame(height: 25)
            if desk.plot == .time, let selected=desk.corrected {
                DeskCorrectedBar(desk:desk,selection:selected)
            } else if desk.plot == .time, let replay=desk.phaseReplay {
                DeskPhaseBar(desk:desk,selection:replay)
            } else if desk.plot == .time, let view=desk.recordingDisplay {
                DeskRecordPanel(desk:desk,view:view)
            }
            VStack(spacing: 0) {
                channelBar
                DeskDivider()
                ZStack {
                    if waiting {standby}
                    else {
                        switch desk.plot {
                        case .time:
                            #if PXIE_NATIVE_DESK && os(macOS)
                            TimePlot(desk:desk,hardware:hardwareAxes,group:live)
                                .accessibilityIdentifier("scope.timeline")
                            #else
                            TimePlot(desk:desk,hardware:hardwareAxes)
                            #endif
                        case .logic: LogicPlot(desk:desk)
                        default: AnalysisPlot(desk:desk)
                        }
                    }
                }.background(PlotTrackpad(desk: desk))
            }
            .background(DeskColor.well)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
            if waiting {MeasurementsTable(desk:desk,live:live,waiting:true)}
            else if desk.plot == .logic { LogicEvents(desk: desk) }
            else if desk.plot == .audio { AudioTable(desk: desk) }
            else if desk.plot.radio { RadioTable(desk: desk) }
            else if desk.plot.signal { SignalReadouts(desk: desk) }
            else if desk.plot.meter { MeterTable(desk: desk) }
            else {MeasurementsTable(desk:desk,live:live)}
        }.padding(.horizontal, 17).padding(.vertical, 14)
    }
}

// Keep the three hit targets stationary as measurements refresh during Live.
private struct MeasurementRangeControl: View {
    private struct SegmentStyle: ButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            configuration.label.opacity(configuration.isPressed ? 0.85 : 1)
        }
    }

    @Binding var selection: DeskGate
    let detail: Bool

    var body: some View {
        HStack(spacing:0) {
            ForEach(DeskGate.allCases,id:\.self) { gate in
                let selected = selection == gate
                Button {
                    if !selected { selection = gate }
                } label: {
                    Text(verbatim:detail && gate == .record ? L("Detail") : L(gate.rawValue))
                        .font(.system(size:11,weight:.medium))
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .foregroundStyle(selected ? DeskColor.background : DeskColor.ink)
                        .frame(width:58,height:20)
                        .background(selected ? DeskColor.accent : Color.clear,
                                    in:RoundedRectangle(cornerRadius:5))
                        .contentShape(Rectangle())
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .buttonStyle(SegmentStyle())
        .fixedSize()
        .background(DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
        .transaction { $0.animation = nil }
        .accessibilityElement(children:.contain)
        .accessibilityLabel(L("Measurement and export range"))
    }
}

private struct MeasurementsTable: View {
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts
    @ObservedObject var desk: DeskModel
    var live:ScopePresentation?=nil
    var waiting=false
    private struct Entry:Identifiable {
        let id:String
        let name:String
        let color:Color
        let scale:TriggerScale?
        let stats:TraceMetrics?
        let choose:()->Void
    }
    private var records:[Entry] {
        var names=waiting ? []:desk.channels
        var rows=[Entry]()
        #if PXIE_NATIVE_DESK && os(macOS)
        if let live,desk.plot == .time || waiting {
            for key in live.inputs {
                let name=live.localName(key,desk)
                let m=name.flatMap {desk.stats[$0]} ?? live.peers.stats[key]
                rows.append(.init(id:key.short,name:key.short,color:key.color,scale:live.scale(key,desk),
                                  stats:m,choose:{live.link.select(key,desk)}))
            }
            names.removeAll {desk.frame.channels.contains($0)}
        }
        #endif
        return rows+names.map {n in
            Entry(id:n,name:desk.channelTitle(n),color:DeskColor.trace(n),scale:desk.adcScale(n),
                  stats:desk.stats[n],choose:{desk.selectInput(n)})
        }
    }
    var body: some View {
        let replay=desk.plot == .time && (desk.liveReferenceGuide != nil || desk.replayedSD200 != nil || desk.frame.metadata.format=="live" ||
            desk.frame.metadata.details["firDisplay"] != nil)
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "ruler").foregroundStyle(DeskColor.muted)
                Text(L("Measurements")).font(.headline)
                if !waiting {
                    Text(sampleCountText(desk.gateRange.count*(desk.page.moments.values.first?.stride ?? 1))).font(mono(11)).foregroundStyle(DeskColor.muted)
                }
                if !waiting,desk.plot == .time,DeskCycleMean.accepts(desk.frame) {
                    DeskCycleButton(frame:desk.frame,hz:desk.corrected?.report.nominalHz ?? desk.phaseReplay?.archive.nominalHz ?? 100e6)
                        .disabled(desk.locked)
                }
                Spacer()
                Text(L("Measurement and export range")).foregroundStyle(DeskColor.muted).font(.caption)
                MeasurementRangeControl(
                    selection:Binding(get:{desk.gate},set:desk.setGate),
                    detail:desk.liveReferenceGuide != nil && desk.frame.metadata.details["onboardFirstSample"] != nil)
                    .disabled(waiting)
            }.frame(height: 26)
            let rows=records
            let grid=Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array([L("Channel"), L("Min"), L("Max"), L("Pk-pk"), L("Mean"), L("RMS"), L("Frequency"), L("Duty cycle")].enumerated()), id: \.offset) { column, title in
                        Text(title).foregroundStyle(DeskColor.muted).font(.system(size: 11))
                            .frame(maxWidth: column == 0 ? 52 : .infinity, alignment: .leading)
                    }
                }
                DeskDivider()
                ForEach(rows) {row in
                    let m=row.stats
                    let scale=row.scale
                    let selected = scale?.resolved(preference) ?? preference
                    let unit = scale == nil ? desk.page.unit(row.id) : selected.rawValue
                    let conversion = scale?.conversion(selected) ?? TriggerScale.Conversion(gain:1,offset:0)
                    let timed = desk.frame.intervalS != nil
                    GridRow {
                        Button(action:row.choose) {
                            Text(row.name).foregroundStyle(row.color).font(mono(12, .semibold))
                        }.buttonStyle(.plain).gridColumnAlignment(.leading)
                        cell(m.map { conversion.display($0.minimum) }, unit)
                        cell(m.map { conversion.display($0.maximum) }, unit)
                        cell(m.map { conversion.gain * $0.peakToPeak }, unit)
                        cell(m.map { conversion.display($0.mean) }, unit)
                        cell(m.map { conversion.rms($0.rms,mean:$0.mean) }, unit)
                        if let reason=DeskPeriodNotice.warning(m,timed:timed && replay), let m {
                            let details=reason.reason+"\n"+L("Crossing statistics · {0} · {1}",
                                compact(m.frequencyHz,"Hz",digits:6),compact(m.dutyCycle.map { $0*100 },"%"))
                            Text(reason.title).font(.system(size:11)).frame(height:16).foregroundStyle(DeskColor.amber)
                                .gridColumnAlignment(.leading).help(details).accessibilityHint(details)
                            Text("—").font(mono(11.8)).frame(height:16).foregroundStyle(DeskColor.muted).gridColumnAlignment(.leading)
                                .help(details).accessibilityLabel(details)
                        } else {
                            cell(timed ? m?.frequencyHz : nil, "Hz")
                            cell(timed ? m?.dutyCycle.map { $0 * 100 } : nil, "%")
                        }
                    }
                }
            }
            .lineLimit(1).minimumScaleFactor(0.72)
            if rows.count>4 {ScrollView {grid.padding(.trailing,8)}.frame(height:114)}
            else {grid}
        }.padding(.horizontal, 15).padding(.vertical, 11)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private func cell(_ value: Double?, _ unit: String) -> some View {
        Text(compact(value, unit)).font(mono(11.8)).frame(height:16).gridColumnAlignment(.leading)
            .help(compact(value, unit, digits: 10))
    }
}

/// Archive and NPY jobs are separate from acquisition and from each other.
private struct DeskSaveProgress:View {
    let progress:StreamSaveProgress
    var arrays=false

    private func caption(_ state:StreamSaveProgress.Snapshot)->String {
        if arrays {
            if state.stopping {return L("Cancelling NPY export…")}
            switch state.stage {
            case .preparing:return L("Preparing NPY export…")
            case .checking(let card,let done,let total):return L("Checking {0} · {1}%",card,done*100/max(total,1))
            case .writing(let card,let done,let total):return L("Writing NPY {0} · {1}%",card,done*100/max(total,1))
            case .publishing:return L("Finishing NPY export…")
            }
        }
        if state.stopping {return L("Cancelling save…")}
        switch state.stage {
        case .preparing:return L("Saving and checking…")
        case .writing(let card,let done,let count):return L("Saving {0} · {1}/{2}",card,done,count)
        case .checking(let card,let done,let count):return L("Checking {0} · {1}/{2}",card,done,count)
        case .publishing:return L("Finishing save…")
        }
    }

    var body:some View {
        TimelineView(.periodic(from:.now,by:0.15)) { _ in
            let state=progress.snapshot
            HStack(spacing:7) {
                switch state.stage {
                case .writing(_,let done,let count),.checking(_,let done,let count):
                    ProgressView(value:Double(done),total:Double(count))
                        .progressViewStyle(.circular).controlSize(.small)
                default:ProgressView().controlSize(.small)
                }
                Text(caption(state)).font(.callout.monospacedDigit())
                if state.stage != .publishing {
                    Button {progress.requestStop()} label:{
                        Label(arrays ? L("Cancel NPY export"):L("Cancel save"),systemImage:"xmark.circle").labelStyle(.iconOnly)
                    }
                    .help(L("Cancel saving this copy. Keep the recording in RAM."))
                    .accessibilityIdentifier(arrays ? "desk.stream.cancelNPY":"desk.stream.cancelSave")
                    .disabled(state.stopping)
                }
            }
        }
    }
}

/// NPY files are an analysis export. Show them alongside the archive
/// controls without implying that the original recording has been saved.
struct DeskNPYStatus:View {
    let entry:DeskRAMRecord

    var body:some View {
        if let progress=entry.arrayProgress {
            DeskSaveProgress(progress:progress,arrays:true)
        } else if let url=entry.arrayURL,let cards=entry.arrayCards {
            Button {NSWorkspace.shared.activateFileViewerSelecting([url])} label:{
                Label(L("Show NPY export · {0}",cards),systemImage:"folder")
            }
            .help(url.path).accessibilityIdentifier("desk.stream.showNPY")
        }
        if let error=entry.arrayError {
            Text(L("NPY export failed · {0}",error)).font(.callout)
                .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
        }
    }
}

struct DeskRAMSaveButton:View {
    @ObservedObject var desk:DeskModel
    let entry:DeskRAMRecord

    var body:some View {
        if let url=entry.saved {
            Button {NSWorkspace.shared.activateFileViewerSelecting([url])} label:{
                Label(L("Show session in Finder"),systemImage:"folder")
            }
        } else if let progress=entry.progress {
            DeskSaveProgress(progress:progress)
        } else {
            Button {desk.saveMemory(entry)} label:{
                Label(L("Save to disk"),systemImage:"square.and.arrow.down")
            }.accessibilityIdentifier("desk.stream.save")
            Button {desk.chooseMemoryFolder(entry)} label:{
                Label(L("Save in another folder…"),systemImage:"folder.badge.plus").labelStyle(.iconOnly)
            }
            .accessibilityIdentifier("desk.stream.saveElsewhere")
            .help(L("Save in another folder…"))
        }
    }
}

private func streamDuration(_ us:Double)->String {
    if us<1000 {return String(format:"%.0f µs",us)}
    if us<1_000_000 {return String(format:"%.2f ms",us/1000)}
    return String(format:"%.3f s",us/1_000_000)
}

private struct DeskRAMTimingView:View {
    let timing:DeskStreamTiming.Row
    @State var expanded:Bool
    private var budget:RingBudget {timing.value}
    private var labels:[String] {
        [L("Before cursor"),L("Cursor to read"),L("Other read time"),L("Bus master")]
    }
    private var colors:[Color] {[DeskColor.blue,DeskColor.holdMean,DeskColor.amber,DeskColor.accent]}

    private func duration(_ us:Int?)->String {
        guard let us else {return "—"}
        return streamDuration(Double(us))
    }

    private func metric(_ title:String,_ value:String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(title).font(.caption).foregroundStyle(DeskColor.muted)
            Text(verbatim:value).font(mono(12,.medium))
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private func perRead(_ ns:Int) -> String {
        let sign=ns<0 ? "−":""
        if abs(ns)<1000 {return sign+String(abs(ns))+" ns"}
        if abs(ns)<1_000_000 {return sign+String(format:"%.1f µs",Double(abs(ns))/1000)}
        return sign+String(format:"%.3f ms",Double(abs(ns))/1_000_000)
    }

    private func cadence(_ c:DeskReadCadence) -> some View {
        let margin=c.remainingNS(cursorToEndUS:timing.cursorToEndUS)
        return VStack(alignment:.leading,spacing:7) {
            HStack {
                metric(L("Nominal per read"),perRead(c.budgetNS))
                metric(L("Cursor to DMA end"),perRead(timing.cursorToEndUS*1000/c.reads))
                metric(L("Left per read"),perRead(margin))
                    .foregroundStyle(margin<=0 ? DeskColor.amber:DeskColor.ink)
                metric(L("Extra bytes read"),c.extraBytes.formatted(.number.grouping(.automatic))+" B")
            }
            Text(margin<=0
                ? L("Reads used up the nominal interval. Check the board lead and try a lower rate for sustained capture.")
                : L("The per-read budget includes boundary checks. The remaining time also covers validation and waiting."))
                .fixedSize(horizontal:false,vertical:true).font(.caption)
                .foregroundStyle(margin<=0 ? DeskColor.amber:DeskColor.muted)
        }.accessibilityIdentifier("desk.stream.readTime."+budget.card)
    }

    private var phaseBar:some View {
        let total=Double(max(1,timing.total))
        let parts=timing.stages
        return VStack(alignment:.leading,spacing:7) {
            GeometryReader { frame in
                HStack(spacing:0) {
                    ForEach(0..<4,id:\.self) { i in
                        colors[i].frame(width:max(0,frame.size.width)*Double(parts[i])/total)
                    }
                }.clipShape(Capsule())
            }.frame(height:7).accessibilityHidden(true)
            HStack(spacing:6) {
                ForEach(0..<4,id:\.self) { i in
                    VStack(alignment:.leading,spacing:3) {
                        HStack(spacing:5) {
                            Circle().fill(colors[i]).frame(width:7,height:7)
                            Text(labels[i]).font(.caption)
                        }
                        Text(verbatim:duration(parts[i])+String(format:"  %.0f%%",Double(parts[i])*100/total))
                            .font(mono(11,.medium))
                    }.frame(maxWidth:.infinity,alignment:.leading)
                }
            }
        }
    }

    var body:some View {
        DisclosureGroup(isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:11) {
                HStack {
                    Text(L("Driver through last DMA · {0}",duration(timing.total))).fontWeight(.medium)
                    Spacer()
                    Text(L("{0} reads · {1} wraps",budget.frames,budget.rollovers))
                }.monospacedDigit()
                phaseBar
                Divider()
                HStack {
                    metric(L("Block period"),streamDuration(timing.nominalBlockUS))
                    metric(L("Read P95"),duration(budget.fetch.p95US))
                    metric(L("Block interval P95"),duration(budget.blockInterval?.p95US))
                    metric(L("Pending slots · peak"),"\(budget.peakOutstanding) / \(timing.slots)")
                }
                HStack {
                    metric(L("DMA interval"),duration(timing.intervalUS))
                    metric(L("Mac receive interval"),duration(timing.receiveUS))
                    metric(L("Board lead · peak"),String(format:"%.2f MB",Double(budget.maxLeadBytes)/1e6))
                    metric(L("Deadline margin"),duration(budget.remainingUS))
                }
                if let rate=timing.driverRate {
                    HStack {
                        metric(L("Input setup"),duration(timing.setupUS))
                        metric(L("Input restore"),duration(timing.releaseUS))
                        metric(L("Driver cycle"),duration(timing.controllerUS))
                        metric(L("Cycle average"),String(format:"%.2f MB/s",Double(rate)/1e6))
                    }
                    .help(L("Retained bytes divided by driver time from preparation through restore. Excludes app work and disk I/O."))
                }
                if let c=timing.cadence {
                    Divider()
                    cadence(c)
                }
                Text(L("Intervals run from the first complete block to the last. Board lead is measured beyond the read guard. Saving is timed separately."))
                    .fixedSize(horizontal:false,vertical:true).foregroundStyle(DeskColor.muted)
            }.padding(11).background(DeskColor.well,in:RoundedRectangle(cornerRadius:7))
        } label:{
            HStack {
                Text(L("Card {0} · acquisition timing",budget.card))
                if budget.origin != "directDMA" {Text(L("Simulated data")).foregroundStyle(DeskColor.amber)}
                Spacer()
                Text(L("Nominal {0} MB/s",String(format:"%.2f",Double(budget.nominalBytesPerSecond)/1e6)))
                    .monospacedDigit().foregroundStyle(DeskColor.muted)
            }
        }.font(.callout)
        .accessibilityIdentifier("desk.stream.timing.\(budget.card)")
    }
}

private struct DeskSavedTimingView:View {
    let timing:StreamSaveTiming
    let separateA:Bool

    var body:some View {
        VStack(alignment:.leading,spacing:5) {
            HStack {
                Image(systemName:"externaldrive.badge.checkmark").foregroundStyle(DeskColor.accent)
                Text(separateA ? L("Separate A copy"):L("Verified disk copy")).fontWeight(.medium)
                Spacer()
                Text(L("Total {0}",streamDuration(Double(timing.elapsedUS))))
            }
            HStack {
                if let rate=timing.waveformBytesPerSecond {
                    Text(L("Write and sync {0} · {1} MB/s",streamDuration(Double(timing.writeUS)),
                           String(format:"%.1f",Double(rate)/1e6)))
                }
                Spacer()
                Text(L("Verify {0}",streamDuration(Double(timing.verifyUS))))
            }.foregroundStyle(DeskColor.muted)
        }.font(.callout.monospacedDigit())
        .help(L("Write rate includes waveform headers and overlaps. Verification reopens the copy and checks it against RAM."))
        .accessibilityIdentifier(separateA ? "desk.stream.saveTimingA":"desk.stream.saveTiming")
    }
}

struct DeskRAMLibrary:View {
    @ObservedObject var desk:DeskModel
    var timingExpanded=false
    @State private var release:DeskRAMRecord?
    @Environment(\.dismiss) private var dismiss

    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Label(L("In-memory recordings"),systemImage:"memorychip").font(.title2.bold())
                Spacer()
                Text(DeskStreamPlan.storage(desk.memoryBytes)).font(.title3.monospacedDigit())
                Button(L("Done")) {dismiss()}.keyboardShortcut(.cancelAction)
            }
            Text(L("Stream data stays in RAM until you release it or quit. Save a verified copy in the SD200 library or choose another folder."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)
            Divider()
            if desk.memoryRecords.isEmpty {
                Spacer()
                Label(L("Completed streams will appear here."),systemImage:"waveform")
                    .frame(maxWidth:.infinity).foregroundStyle(.secondary)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(alignment:.leading,spacing:12) {
                        ForEach(desk.memoryRecords) { entry in row(entry) }
                    }
                }
            }
        }.padding(22).frame(minWidth:640,idealWidth:720,minHeight:400,idealHeight:520)
        .alert(L("Release this recording?"),isPresented:Binding(get:{release != nil},set:{if !$0 {release=nil}}),
               presenting:release) { entry in
            Button(L("Cancel"),role:.cancel) {}
            Button(L("Release"),role:.destructive) {desk.releaseMemory(entry)}
        } message:{ _ in Text(L("This recording has no saved copy. Releasing it discards the original stream.")) }
    }

    private func row(_ entry:DeskRAMRecord)->some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Image(systemName:entry.saved==nil ? "memorychip":"checkmark.circle.fill")
                    .foregroundStyle(entry.saved==nil ? DeskColor.blue:DeskColor.accent)
                Text(entry.captured,style:.time).font(.headline)
                Text(String(entry.id.uuidString.prefix(8))).font(.caption.monospaced()).foregroundStyle(.secondary)
                Text(entry.paired ? L("Dual-card stream"):entry.cards.joined(separator:" + "))
                Spacer()
                Text(DeskStreamPlan.storage(entry.bytes)).monospacedDigit()
            }
            ForEach(entry.reports,id:\.card) { r in
                HStack(spacing:12) {
                    if let f=entry.memory.wave(r.card) {
                        Button(L("Open {0}",r.card)) {desk.reviewMemory(entry,card:r.card)}
                            .disabled(desk.locked || desk.waitingForDevice)
                        Text(L("{0} groups",r.groups)).monospacedDigit()
                        if let rate=f.budget.payloadBytesPerSecond {
                            Text(String(format:"DMA · %.2f MB/s",Double(rate)/1e6)).monospacedDigit()
                                .help(L("Measured payload throughput between DMA completions"))
                        }
                        if let rate=r.hostBytesPerSecond {
                            Text(L("Mac · {0} MB/s",(Double(rate)/1e6).formatted(.number.precision(.fractionLength(2)))))
                                .monospacedDigit()
                                .help(L("Average payload rate on this card since the first DMA arrived in Mac memory."))
                        }
                        Spacer()
                        if r.stoppedEarly {Text(L("Stopped early")).foregroundStyle(DeskColor.amber)}
                    } else {
                        Text(L("Card {0} · no start observed",r.card))
                    }
                }.font(.callout)
                if let f=entry.memory.wave(r.card) {
                    DeskRAMTimingView(timing:DeskStreamTiming.Row(f),expanded:timingExpanded)
                }
            }
            if let timing=entry.saveTimingA {DeskSavedTimingView(timing:timing,separateA:true)}
            if let timing=entry.saveTiming {DeskSavedTimingView(timing:timing,separateA:false)}
            HStack {
                DeskRAMSaveButton(desk:desk,entry:entry)
                if let first=entry.savedA {
                    Button(L("Show separate A copy")) { NSWorkspace.shared.activateFileViewerSelecting([first]) }
                }
                Spacer()
                Button(L("Release")) {
                    if entry.saved==nil {release=entry} else {desk.releaseMemory(entry)}
                }.disabled(desk.locked || entry.saving)
            }
            if entry.arrayProgress != nil || !entry.arrayKeys.isEmpty || entry.arrayURL != nil {
                HStack {
                    if entry.arrayProgress==nil {
                        ForEach(entry.arrayKeys,id:\.self) { card in
                            Button(L("Export NPY · {0}…",entry.paired ? "A+B":card)) {
                                desk.chooseMemoryArrays(entry,card:card)
                            }
                            .help(L("Export directly from RAM. The original recording and its receipts stay in memory."))
                            .accessibilityIdentifier("desk.stream.exportNPY."+(entry.paired ? "AB":card))
                        }
                    }
                    DeskNPYStatus(entry:entry)
                }
            }
            if let error=entry.failure {
                Text(error).foregroundStyle(DeskColor.amber).font(.callout).fixedSize(horizontal:false,vertical:true)
            }
        }.padding(14).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
    }
}
