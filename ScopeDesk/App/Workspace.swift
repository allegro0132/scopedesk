import SwiftUI

struct DeskWorkspace: View {
    @ObservedObject var desk: DeskModel
    @ObservedObject var language: DeskLanguage

    var body: some View {
        VStack(spacing: 0) {
            if desk.sdOpening != nil || desk.sdStartReport != nil {
                HStack(spacing:14) {
                    PulseMark().frame(width:32,height:24)
                    Text("ScopeDesk").font(.system(size:19,weight:.semibold))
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
                        signalWorkspace
                    }
                    DeskDivider(vertical: true)
                    DeskInspector(desk: desk, language: language).frame(width: 322).background(DeskColor.panel)
                }
            }
            if desk.sdStop != nil || desk.sdTransfer?.canStopAfterStep==true {
                HStack(spacing: 12) {
                    ProgressView().controlSize(.small)
                    Text(desk.status)
                    Spacer()
                    Button(desk.sdTransfer?.canStopAfterStep==true ? L("Stop after this step"):L("Stop after this window")) {
                        desk.stop()
                    }.disabled(desk.sdStopping)
                }.padding(.horizontal, 16).padding(.vertical, 8)
            }
            if desk.sdStartReport==nil && desk.sdOpening==nil {
                DeskDivider()
                footer
            }
        }
        // Redraw even cached Canvas labels, without recreating DeskModel or
        // detaching the acquisition lifetime handlers below.
        .id(language.active)
        .environment(\.locale, language.locale)
        .foregroundStyle(DeskColor.ink).background(DeskColor.background)
        .tint(DeskColor.accent)
        .frame(minWidth: 1130, minHeight: 735)
        .preferredColorScheme(.dark)
        .task(id: desk.key) { await desk.refreshForView() }
        .onChange(of: language.active) { value in
            desk.status = L("Language changed to {0}.", value.nativeName)
            if !desk.running { Task { await desk.refreshAnalysis() } }
        }
        .onChange(of: desk.running) { running in
            if !running, desk.current == nil { Task { await desk.refreshAnalysis() } }
        }
        .sheet(isPresented:$desk.showingPairLibrary,onDismiss:{
            if desk.chooseAfterLibrary {
                desk.chooseAfterLibrary=false
                desk.chooseSD200()
            }
        }) {DeskRecordLibrary(desk:desk)}
        .onOpenURL { url in if url.isFileURL { desk.open(url) } }
        .onDisappear { desk.stop() }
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

    private func toolbar(dense: Bool) -> some View {
        HStack(spacing: dense ? 8 : 13) {
            PulseMark().frame(width: 32, height: 24)
            Text("ScopeDesk").font(.system(size: 19, weight: .semibold))
            DeskDeviceButton(desk:desk)
            Spacer()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) { plotChoices() }.fixedSize()
                HStack(spacing: 3) { plotChoices() }.labelStyle(.titleOnly).fixedSize()
                HStack(spacing: 2) { plotChoices(inset: 6) }.labelStyle(.titleOnly).fixedSize()
                HStack(spacing: 1) { plotChoices(inset: 4) }.labelStyle(.titleOnly).fixedSize()
                HStack(spacing: 1) { plotChoices(inset: 2) }.labelStyle(.titleOnly).fixedSize()
                Menu {
                    plotChoices()
                } label: {
                    Label(desk.plot.label, systemImage: desk.plot.icon)
                }.fixedSize()
            }
            .padding(3).background(DeskColor.background, in: RoundedRectangle(cornerRadius: 8))
            Spacer()
            LanguageMenu(language: language)
            Button { desk.choose() } label: { Label(L("Open"), systemImage: "folder") }
                .buttonStyle(.plain).keyboardShortcut("o").disabled(desk.locked)
            Menu {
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
                .menuStyle(.borderlessButton).fixedSize().disabled(desk.locked)
            DeskDivider(vertical: true).frame(height: 21)
            if let recording = desk.replayedSD200 {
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

    private func plotChoices(inset: CGFloat = 10) -> some View {
        ForEach(DeskPlot.allCases, id: \.self) { plot in
            Button {
                if plot == .logic, desk.pcmBus != nil {
                    desk.returnToLogic()
                } else if plot.signal || plot.meter || plot.radio, desk.plot == .time, let previous = desk.signalReturn, previous.plot == plot,
                   previous.id == desk.page.id, previous.channel == desk.primary, previous.viewport.bounds == desk.recordRange {
                    desk.restoreSignalView()
                } else {
                    desk.plot = plot
                    if plot == .logic { desk.inspector = 4 }
                    else if plot != .time { desk.inspector = 2 }
                }
            } label: { Label(plot.label, systemImage: plot.icon) }
            .buttonStyle(Chip(color: DeskColor.accent, active: desk.plot == plot, inset: inset))
            .help(plot == .integrity ? L("Signal integrity · eye, jitter and edge measurements") : L(plot.rawValue))
            .disabled((plot.needsClock && desk.frame.intervalS == nil) ||
                      (plot.needsPair && desk.channels.count < 2) ||
                      (plot == .logic && desk.pcmBus != nil && desk.locked))
        }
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

    @ViewBuilder private var sourceInfo: some View {
        let frame = desk.frame
        let origin = frame.metadata.origin
        HStack(spacing: 9) {
            Circle().fill(desk.running ? DeskColor.accent : DeskColor.muted).frame(width: 7, height: 7)
            if let item = desk.sdRecording, !desk.running {
                Label(L("Recording replay"),systemImage:"folder").font(.system(size:12,weight:.semibold))
                    .foregroundStyle(DeskColor.blue).help(item.file.lastPathComponent)
            } else {
                Text(desk.running ? L("Running") : L("Frozen")).font(.system(size: 12, weight: .semibold))
            }
            let source=desk.recordingDisplay?.sourceLabel(frame.displaySource) ?? frame.displaySource
            Text(source).lineLimit(1).truncationMode(.middle).foregroundStyle(DeskColor.muted)
                .minimumScaleFactor(0.85).layoutPriority(-1).help(frame.displaySource)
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
            DeskDivider(vertical: true).frame(height: 13)
            Text(sampleCountText(frame.count)).font(mono())
            if frame.nominalClock, let dt=frame.intervalS {
                Text(L("Nominal · {0}",compact(1/dt,"S/s"))).font(mono()).foregroundStyle(DeskColor.amber)
            } else {
                Text(frame.intervalS.map { compact(1 / $0, "S/s") } ?? L("Unknown clock")).font(mono())
            }
            if let width = frame.peakWidth {
                Text(L("Peaks · {0} samples", width)).foregroundStyle(DeskColor.accent)
            } else if frame.metadata.details["acquisition"] == "average", let n = frame.metadata.details["averages"] {
                Text(L("Average ×{0}", n)).foregroundStyle(DeskColor.accent)
            } else if frame.metadata.details["acquisition"] == "roll" {
                Text(L("Roll")).font(mono(12, .medium)).foregroundStyle(DeskColor.accent)
            }
            if desk.match != nil {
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

    private var historyMenu: some View {
        Menu {
            ForEach(desk.history) { saved in
                let frame = saved.frame
                Button(L("#{0}   {1}   ·   {2} samples   ·   start {3}", saved.serial, frame.displaySource, frame.count, frame.first)) {
                    desk.restore(saved)
                }
            }
        } label: { Label(L("History {0}", desk.history.count), systemImage: "clock.arrow.circlepath") }
            .fixedSize().menuStyle(.borderlessButton).disabled(desk.locked)
    }

    @ViewBuilder private var channelBar: some View {
        if desk.plot == .logic {
            HStack(spacing: 14) {
                Button { desk.inspector = 4 } label: {
                    Label(desk.logic.bus.title, systemImage: "waveform.path")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(DeskColor.accent)
                }
                ForEach(Array(desk.logic.names.enumerated()), id: \.offset) { _, name in
                    if !name.isEmpty {
                        Text(name + " · " + desk.logic.bus.pin(name, desk.logic)).font(mono(11))
                            .foregroundStyle(DeskColor.trace(name))
                    }
                }
                Spacer(minLength: 0)
                Button { desk.busView.magnify(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(desk.busView.travel == 0)
                Text(compact(desk.busView.zoom, digits: 3) + "×").font(mono(11))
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
                    .help(L("Show or hide {0}", name))
                    Button { desk.select(name) } label: { Text(name).font(mono(12, .semibold)) }
                        .help(L("Use {0} as the primary measurement channel", name))
                }
                .buttonStyle(.plain).foregroundStyle(color).opacity(visible ? 1 : 0.46)
                .padding(.horizontal, 9).frame(height: 26)
                .background(color.opacity(desk.primary == name ? 0.13 : 0.04), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(color.opacity(desk.primary == name ? 0.41 : 0.10)))
            }
        }.fixedSize()
    }

    private var analogBar: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                channelButtons
                HStack {
                    Picker(L("Primary"), selection: Binding(get: { desk.primary }, set: desk.select)) {
                        ForEach(desk.channels, id: \.self) { name in Text(name).tag(name) }
                    }.fixedSize()
                    Menu(L("Showing {0} / {1}", desk.visible.count, desk.channels.count)) {
                        ForEach(desk.channels, id: \.self) { name in
                            Button { desk.toggle(name) } label: {
                                Label(name, systemImage: desk.hidden.contains(name) ? "eye.slash" : "eye")
                            }
                        }
                    }.fixedSize()
                }
            }
            Spacer(minLength: 0)
            if desk.plot == .time {
                Button { desk.autoScale() } label: {
                    ViewThatFits(in: .horizontal) {
                        Label(L("AutoScale"), systemImage: "scope").fixedSize()
                        Image(systemName: "scope")
                    }
                }.foregroundStyle(DeskColor.accent).help(L("Set timebase, vertical scale and trigger level from the primary channel"))
                    .keyboardShortcut("u")
                Button { desk.stacked.toggle() } label: {
                    Label(desk.stacked ? L("Stack") : L("Overlay"), systemImage: desk.stacked ? "square.stack.3d.up" : "square.on.square")
                }.buttonStyle(.plain).help(L("Switch between stacked and overlaid traces"))
                DeskDivider(vertical: true).frame(height: 16)
                Button { desk.toggleCursor() } label: { Label(L("Cursor"), systemImage: "arrow.left.and.right") }
                    .buttonStyle(Chip(color: DeskColor.blue, active: desk.cursors)).keyboardShortcut("k")
                Button { desk.viewport.magnify(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(desk.viewport.travel == 0)
                Text(compact(desk.viewport.zoom, digits: 3) + "×").font(mono(11)).frame(minWidth: 31)
                Button { desk.viewport.magnify(2) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(desk.viewport.range.count == 1)
                Button {
                    desk.viewport = ScopeViewport(desk.recordRange)
                    desk.placeCursors()
                } label: { Image(systemName: "arrow.counterclockwise") }.help(L("Reset horizontal view")).keyboardShortcut("0")
            } else {
                Text(desk.plot.label + "  /  " + desk.primary).foregroundStyle(DeskColor.trace(desk.primary))
                Text("·  " + sampleCountText(desk.gateRange.count)).foregroundStyle(DeskColor.muted)
            }
        }.buttonStyle(.plain).font(.system(size: 12)).padding(.horizontal, 14).frame(height: 46)
            .background(DeskColor.panel)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if desk.busy || desk.detecting { ProgressView().controlSize(.mini) }
            else { Image(systemName: "waveform.path").foregroundStyle(DeskColor.accent) }
            let message=desk.recordingDisplay?.sourceLabel(desk.status) ?? desk.status
            Text(desk.devices.displaying && !desk.busy ? desk.devices.state.title : message).lineLimit(1)
            Spacer()
            if desk.sdTransfer != nil {
                Text(L("Keep external cables disconnected.")).foregroundStyle(DeskColor.muted)
            } else if desk.devices.displaying {
                Text(L("Discovery never starts a capture.")).foregroundStyle(DeskColor.muted)
            } else if desk.frame.intervalS == nil {
                Text(L("Clock and BNC mapping unverified · sample indices only")).foregroundStyle(DeskColor.amber)
            } else {
                Text(L("Source start {0}   ·    ", desk.frame.first) + desk.duration(desk.frame.count - 1))
            }
            DeskDivider(vertical: true).frame(height: 13)
            Button { desk.inspector = 3 } label: {
                Label(desk.shared ? L("MCP shared") : L("MCP off"), systemImage: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(desk.shared ? DeskColor.accent : DeskColor.muted)
            }.buttonStyle(.plain)
        }.foregroundStyle(DeskColor.muted).font(.system(size: 11.5)).padding(.horizontal, 18).frame(height: 32)
    }

    private var signalWorkspace:some View {
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                sourceInfo
                Spacer(minLength: 8)
                if desk.pcmBus != nil, desk.frame.channels.contains(desk.primary) {
                    wordMenu
                }
                if desk.hasDDC { inputMenu }
                historyMenu
            }.frame(height: 25)
            if desk.plot == .time, let view=desk.recordingDisplay {
                DeskRecordPanel(desk:desk,view:view)
            }
            VStack(spacing: 0) {
                channelBar
                DeskDivider()
                switch desk.plot {
                case .time: TimePlot(desk: desk)
                case .logic: LogicPlot(desk: desk)
                default: AnalysisPlot(desk: desk)
                }
            }
            .background(DeskColor.well)
            .clipShape(RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
            if desk.plot == .logic { LogicEvents(desk: desk) }
            else if desk.plot == .audio { AudioTable(desk: desk) }
            else if desk.plot.radio { RadioTable(desk: desk) }
            else if desk.plot.signal { SignalReadouts(desk: desk) }
            else if desk.plot.meter { MeterTable(desk: desk) }
            else { MeasurementsTable(desk: desk) }
        }.padding(.horizontal, 17).padding(.vertical, 14)
    }
}

private struct MeasurementsTable: View {
    @ObservedObject var desk: DeskModel
    var body: some View {
        let replay=desk.plot == .time && desk.replayedSD200 != nil
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "ruler").foregroundStyle(DeskColor.muted)
                Text(L("Measurements")).font(.headline)
                Text(sampleCountText(desk.gateRange.count)).font(mono(11)).foregroundStyle(DeskColor.muted)
                Spacer()
                Text(L("Measurement and export range")).foregroundStyle(DeskColor.muted).font(.caption)
                Picker(L("Measurement and export range"), selection: Binding(get: { desk.gate }, set: desk.setGate)) {
                    ForEach(DeskGate.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 174)
            }.frame(height: 26)
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array([L("Channel"), L("Min"), L("Max"), L("Pk-pk"), L("Mean"), L("RMS"), L("Frequency"), L("Duty cycle")].enumerated()), id: \.offset) { column, title in
                        Text(title).foregroundStyle(DeskColor.muted).font(.system(size: 11))
                            .frame(maxWidth: column == 0 ? 52 : .infinity, alignment: .leading)
                    }
                }
                DeskDivider()
                ForEach(desk.channels, id: \.self) { name in
                    let m = desk.stats[name]
                    let unit = desk.page.unit(name)
                    let timed = desk.frame.intervalS != nil
                    GridRow {
                        Button { desk.select(name) } label: {
                            Text(name).foregroundStyle(DeskColor.trace(name)).font(mono(12, .semibold))
                        }.buttonStyle(.plain).gridColumnAlignment(.leading)
                        cell(m?.minimum, unit)
                        cell(m?.maximum, unit)
                        cell(m?.peakToPeak, unit)
                        cell(m?.mean, unit)
                        cell(m?.rms, unit)
                        if let reason=DeskPeriodNotice.warning(m,timed:timed && replay), let m {
                            let details=reason.reason+"\n"+L("Crossing statistics · {0} · {1}",
                                compact(m.frequencyHz,"Hz",digits:6),compact(m.dutyCycle.map { $0*100 },"%"))
                            Text(reason.title).font(.caption).foregroundStyle(DeskColor.amber)
                                .gridColumnAlignment(.leading).help(details).accessibilityHint(details)
                            Text("—").foregroundStyle(DeskColor.muted).gridColumnAlignment(.leading)
                                .help(details).accessibilityLabel(details)
                        } else {
                            cell(timed ? m?.frequencyHz : nil, "Hz")
                            cell(timed ? m?.dutyCycle.map { $0 * 100 } : nil, "%")
                        }
                    }
                }
            }
            .lineLimit(1).minimumScaleFactor(0.72)
        }.padding(.horizontal, 15).padding(.vertical, 11)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private func cell(_ value: Double?, _ unit: String) -> some View {
        Text(compact(value, unit)).font(mono(11.8)).gridColumnAlignment(.leading)
            .help(compact(value, unit, digits: 10))
    }
}
