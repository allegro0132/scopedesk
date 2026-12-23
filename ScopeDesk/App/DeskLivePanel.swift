import SwiftUI

struct DeskLiveButton:View {
    @ObservedObject var desk:DeskModel
    var compact=false
    var body:some View {
        Button(action:desk.presentLive) {
            Label(compact ? L("Live"):L("Live · rolling memory"),systemImage:"waveform.path")
                .font(.system(size:12,weight:.semibold))
                .padding(.horizontal,10).frame(maxWidth:compact ? nil:.infinity,minHeight:29)
                .foregroundStyle(DeskColor.background)
                .background(DeskColor.accent,in:RoundedRectangle(cornerRadius:6))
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
    @StateObject private var analysis=DeskModel()
    @State private var overview=false
    @State private var held=false
    @State private var fraction=1
    @State private var autoScale=true
    @State private var edgeOnB=false
    @State private var estimate=false
    @State private var release=false
    @State private var selected=1.0
    @State private var display=RollingDisplay()
    @State private var showPoints:Bool
    @State private var points=256
    @State private var edge=RollingDetail.Edge.free
    @State private var level=0.0
    private let initialEstimate:Bool
    @MainActor init(desk:DeskModel,language:DeskLanguage?=nil,samples:Bool=false,alignment:RollingDetail.Edge = .free,estimated:Bool=false) {
        self.desk=desk
        self.language=language ?? DeskLanguage()
        _overview=State(initialValue:samples)
        initialEstimate=estimated
        _estimate=State(initialValue:estimated)
        _showPoints=State(initialValue:samples)
        _edge=State(initialValue:alignment)
    }
    private var view:RollingMemory.View? {display.trace}
    private var buffer:RollingMemory? {desk.liveActive ?? desk.liveRecording?.memory}
    private var recording:SD200LiveRecording? {desk.liveRecording}
    private var rate:RollingRate {buffer?.rate ?? desk.liveRate}
    private var peer:RollingMemory? {desk.liveActive?.companion ?? recording?.companion?.memory}
    private var paired:Bool {buffer==nil ? desk.liveCard=="AB":peer != nil}
    private var board:String {paired ? "A":recording?.receipt.card ?? desk.liveCard}
    private var scales:[CenteredLevels.Scale]? {
        if recording?.allowsEstimate==false {return nil}
        return view?.displayScales(card:board)
    }
    private var shownScales:[CenteredLevels.Scale]? {estimate ? scales:nil}
    private var levelText:String {
        let index=(paired && edgeOnB ? 2:0)+edge.input
        if let s=shownScales,s.indices.contains(index),let mv=s[index].mv(Int(level)) {
            return String(format:"%+.2f mV",mv)
        }
        return String(format:"%+d",Int(level))
    }
    private var lag:RollingBacklog? {
        if let a=recording?.receipt.backlog,let b=recording?.companion?.receipt.backlog {
            return RollingBacklog(a,b)
        }
        return recording?.receipt.backlog ?? display.progress?.backlog
    }
    private var active:Bool {desk.liveActive != nil}
    private var span:Int {showPoints ? points/2:SD200LiveRecording.pageGroups}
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
        let seconds=Double(bytes)/rate.bytesPerSecond
        if seconds>=1 {return String(format:"%.3f s",seconds)}
        if seconds>=0.001 {return String(format:"%.2f ms",seconds*1000)}
        return seconds>=1e-6 ? String(format:"%.2f µs",seconds*1e6):String(format:"%.0f ns",seconds*1e9)
    }
    private func storage(_ bytes:UInt64)->String {
        if bytes>=1<<30 {return String(format:"%.2f GiB",Double(bytes)/1073741824)}
        if bytes>0 && bytes<1<<20 {return String(format:"%.2g KiB",Double(bytes)/1024)}
        return String(format:"%.1f MiB",Double(bytes)/1048576)
    }
    private var ready:Bool {
        #if PXIE_NATIVE_DESK
        !desk.locked && !desk.liveUnsaved && !desk.readingTables &&
        desk.liveTarget?.liveAvailable(card:desk.liveCard,rate:desk.liveRate)==true
        #else
        false
        #endif
    }
    private var title:String {
        if active {return desk.sdStopping ? L("Stopping…"):held ? L("Display held · still recording"):L("Receiving")}
        if recording?.replay==true {return L("Live history · saved recording")}
        if recording != nil {return desk.liveSaved==nil ? L("Stopped · in RAM"):L("Saved")}
        return ready ? L("Ready") : desk.devices.state.title
    }
    private func refresh(_ memory:RollingMemory?) {
        var next=display
        if next.poll(memory,hold:held && active,division:active && !showPoints ? fraction:1,detail:detail,
                     companion:peer,triggerOnB:edgeOnB) {
            display=next
        }
    }

    private var actions:some View {
        HStack(spacing:10) {
            Button {overview=true} label:{
                Label(L("History"),systemImage:"waveform")
            }
            if active {
                Button {held.toggle()} label:{
                    Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                }.disabled(desk.sdStopping || analysis.serial==1)
                Button {desk.stop()} label:{
                    Label(L("Stop"),systemImage:"stop.fill")
                }.buttonStyle(.borderedProminent).tint(DeskColor.amber)
                    .keyboardShortcut(.space,modifiers:[]).disabled(desk.sdStopping)
            } else {
                Button(L("Done")) {desk.showingLive=false}
                    .keyboardShortcut(.cancelAction).disabled(desk.liveSaving)
            }
        }
    }

    private var feed:DeskFeed? {
        if let recording {
            return .saved(recording,Int((Double(max(0,recording.groups-1))*selected).rounded()))
        }
        return desk.liveActive.map { .rolling($0,board) }
    }

    @ViewBuilder private var feedControls:some View {
        if let buffer {
            fixedSettings(buffer)
            if let p=display.progress {
                ProgressView(value:Double(p.retained),total:Double(p.capacity))
                LabeledContent(paired ? L("Combined rate"):L("Payload rate"),
                    value:String(format:"%.1f MB/s",(paired ? 2:1)*p.throughput))
                LabeledContent(L("Received"),value:storage((paired ? 2:1)*p.bytes))
            }
            if recording != nil {
                Text(L("History")).font(.headline)
                Slider(value:$selected,in:0...1)
                HStack {
                    Button(desk.liveSaving ? L("Saving…"):L("Save NPY…")) {desk.exportLive()}
                    Spacer()
                    Button(L("Release from RAM")) {
                        if desk.liveUnsaved {release=true} else {desk.releaseLive()}
                    }
                }.disabled(desk.locked)
            }
        }
    }

    var body:some View {
        VStack(spacing:0) {
            if let feed,!overview {
                DeskFeedWorkspace(analysis:analysis,language:language,source:feed,name:"Live",
                    actions:AnyView(actions),controls:AnyView(feedControls),held:$held,estimate:$estimate)
            } else {
                historyWorkspace
            }
            DeskDivider()
            notices
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity).foregroundStyle(DeskColor.ink)
        .background(DeskColor.background).preferredColorScheme(.dark)
        .task(id:buffer.map(ObjectIdentifier.init)) {
            held=false
            selected=1
            estimate=initialEstimate
            refresh(buffer)
            while active && !Task.isCancelled {
                do {try await Task.sleep(nanoseconds:overview ? 50_000_000:200_000_000)} catch {return}
                refresh(buffer)
            }
        }
        .onChange(of:active) { _ in held=false;fraction=1;selected=1;refresh(buffer) }
        .onChange(of:detail) { _ in if !held {refresh(buffer)} }
        .onChange(of:fraction) { _ in if !held {refresh(buffer)} }
        .onChange(of:edgeOnB) { _ in if !held {refresh(buffer)} }
        .onChange(of:held) { stopped in if !stopped {refresh(buffer)} }
        .confirmationDialog(L("Release the unsaved Live history?"),isPresented:$release) {
            Button(L("Release from RAM"),role:.destructive) {desk.releaseLive()}
            Button(L("Cancel"),role:.cancel) {}
        }
    }

    private var historyWorkspace:some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"waveform.path").font(.title2).foregroundStyle(DeskColor.accent)
                Text(L("Live stream")).font(.title3.bold())
                Text(verbatim:"NI PXIe-5160").foregroundStyle(DeskColor.muted)
                Spacer()
                Circle().fill(active && !held ? DeskColor.accent:DeskColor.amber).frame(width:7,height:7)
                Text(title).font(.system(size:12,weight:.medium))
                if buffer != nil {
                    Button {overview=false} label:{
                        Label(L("Analyze"),systemImage:"chart.xyaxis.line")
                    }.buttonStyle(.borderedProminent).tint(DeskColor.accent)
                }
                Button(L("Done")) {desk.showingLive=false}.keyboardShortcut(.cancelAction)
                    .disabled(active || desk.liveSaving)
            }.padding(18)
            DeskDivider()
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:12) {
                    graphHeader
                    if showPoints {alignControls}
                    DeskLivePlot(view:view,automatic:autoScale,card:board,scales:shownScales,
                        marker:showPoints ? nil:recording.map{r in
                            let n=Double(r.groups)
                            return Double(destination)/n...Double(min(r.groups,destination+SD200LiveRecording.pageGroups))/n
                        },choose:{selected=$0})
                        .frame(minHeight:224)
                    times
                    if buffer == nil {plannedWindow} else {counters}
                }.padding(20)
                DeskDivider(vertical:true)
                ScrollView {controls.padding(20)}.frame(width:322).background(DeskColor.panel)
            }
        }
    }

    private var notices:some View {
            HStack(spacing:12) {
                if let warning=desk.liveError {
                    Image(systemName:"exclamationmark.triangle").foregroundStyle(DeskColor.amber)
                    Text(warning).foregroundStyle(DeskColor.amber).textSelection(.enabled).lineLimit(3)
                } else if lag?.tripped==true && desk.liveSaved==nil {
                    Image(systemName:"stop.circle").foregroundStyle(DeskColor.amber)
                    Text(active ? L("Onboard backlog reached 128 MiB. Finishing this window…"):
                         L("Stopped at the backlog limit. The verified history is available. Try a lower rate."))
                        .foregroundStyle(DeskColor.amber)
                } else if active && (lag?.latestBytes ?? 0)>=RollingBacklog.warning {
                    Image(systemName:"gauge.with.dots.needle.67percent").foregroundStyle(DeskColor.amber)
                    Text(L("Readout is falling behind. Live requests a stop at 128 MiB to protect history."))
                        .foregroundStyle(DeskColor.amber)
                } else if active && held && display.overwritten>0 {
                    Image(systemName:"clock.arrow.circlepath").foregroundStyle(DeskColor.amber)
                    Text(L("{0} of the held trace has left RAM. Acquisition continues.",storage(display.overwritten)))
                        .foregroundStyle(DeskColor.amber)
                } else if let saved=desk.liveSaved {
                    Button(L("Show in Finder")) {NSWorkspace.shared.activateFileViewerSelecting([saved])}
                    Text(saved.lastPathComponent).lineLimit(1)
                } else {
                    if buffer != nil {
                        Circle().fill(active && !held ? DeskColor.accent:DeskColor.amber).frame(width:7,height:7)
                        Text(title).foregroundStyle(DeskColor.ink)
                    }
                    Image(systemName:"memorychip")
                    Text(L("Old samples are overwritten when RAM fills. Only Save writes a waveform file."))
                }
                Spacer()
            }.font(.callout).foregroundStyle(DeskColor.muted).padding(.horizontal,20).frame(minHeight:36)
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
                        Text(verbatim:"\(n) · "+duration(UInt64(4*n),rate)).tag(n)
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
            if scales != nil {
                Picker(L("Display unit"),selection:$estimate) {
                    Text(verbatim:"ADC").tag(false)
                    Text(verbatim:"≈ mV").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:117)
                    .accessibilityIdentifier("desk.live.units")
                    .help(L("Estimate BNC millivolts from each input’s calibration table. The ADC threshold and saved codes stay unchanged."))
            } else {
                Text(L("ADC codes")).font(.caption).foregroundStyle(DeskColor.muted)
            }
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
                            .help(L("One step is one ADC code. Only the display threshold changes."))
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
                Text(L("{0} of {1} samples in RAM",String(2*span),String(2*rec.groups)))
                    .monospacedDigit().foregroundStyle(DeskColor.muted)
                Spacer()
                Button(L("Latest")) {selected=1}.disabled(end>=rec.groups)
            } else {
                Text(paired ? L("Original ADC codes · four inputs"):L("Original ADC codes · both inputs")).foregroundStyle(DeskColor.muted)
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
                let first=view.firstSample*4,end=view.endSample*4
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
        let boards:UInt64=paired ? 2:1
        let perInput=NumberFormatter.localizedString(from:NSNumber(value:perCard/4),number:.decimal)
        return VStack(spacing:14) {
            DeskDivider()
            HStack {
                metric(L("Waveform memory"),storage(boards*perCard))
                metric(L("Samples per input"),perInput)
                metric(L("Total nominal rate"),String(format:"%.2f MB/s",Double(boards)*rate.bytesPerSecond/1e6))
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
                metric(L("Received"),storage(boards*(p?.bytes ?? 0)))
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
    private func fixedSettings(_ memory:RollingMemory)->some View {
        let p=display.progress
        let total=p?.bytes ?? 0,retained=UInt64(p?.retained ?? 0)
        let card=paired ? "A + B":recording?.receipt.card ?? desk.liveCard
        let size=UInt64(memory.capacity)
        return VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(verbatim:"\(card) · PXIe-5160").font(.headline)
                Spacer()
                Image(systemName:"lock.fill").font(.caption).foregroundStyle(DeskColor.muted)
            }
            Text(L("CH 0 + CH 1 · 1 Vpp · DC · 1 MΩ · 20 MHz"))
                .font(.caption).foregroundStyle(DeskColor.muted)
            if paired {
                Text(L("PXI_Trig0 · shared start only")).font(.caption).foregroundStyle(DeskColor.amber)
                    .help(L("Both cards start on one pulse. Phase and probe delay have not been verified in Live."))
            }
            fact(paired ? L("Rate per card"):L("Nominal rate"),memory.rate.label)
            fact(paired ? L("RAM per card"):L("Memory window"),"\(size>>20) MiB  ·  "+duration(size,memory.rate))
            HStack {
                fact(L("Retained time"),duration(retained,memory.rate))
                Spacer()
                fact(L("Overwritten"),storage((paired ? 2:1)*(total-retained)))
            }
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

    private var controls:some View {
        VStack(alignment:.leading,spacing:14) {
            if let buffer {fixedSettings(buffer)} else {
                let choices=RollingRate.choices(paired:paired,version:desk.liveTarget?.version)
                Group {
                    Text(L("Input module")).font(.headline)
                    Picker(L("Module"),selection:$desk.liveCard) {
                        Text(verbatim:"A").tag("A")
                        Text(verbatim:"B").tag("B")
                        Text(verbatim:"A + B").tag("AB")
                    }.pickerStyle(.segmented).labelsHidden()
                    Text(L("CH 0 + CH 1 · 1 Vpp · DC · 1 MΩ · 20 MHz"))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                    Text(paired ? L("Rate per card"):L("Sample rate")).font(.headline)
                    Picker(L("Sample rate"),selection:$desk.liveRate) {
                        ForEach(choices,id:\.self) {item in
                            Text(verbatim:item.label).tag(item)
                        }
                    }.labelsHidden().frame(maxWidth:.infinity)
                    .onAppear {if !choices.contains(desk.liveRate) {desk.liveRate = .mb200}}
                    .onChange(of:choices) {rates in
                        if !rates.contains(desk.liveRate) {desk.liveRate = .mb200}
                    }
                    Text(paired ? L("RAM per card"):L("Memory window")).font(.headline)
                    Picker(L("Memory window"),selection:$desk.liveCapacity) {
                        ForEach(RollingMemory.sizes,id:\.self) {size in
                            Text(verbatim:"\(size) MiB  ·  "+duration(UInt64(size)<<20,desk.liveRate)).tag(size)
                        }
                    }.labelsHidden().frame(maxWidth:.infinity)
                }.disabled(desk.locked)
            }
            DeskDivider()
            if active {
                Button {held.toggle()} label: {
                    Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                        .frame(maxWidth:.infinity)
                }.disabled(desk.sdStopping)
                Button {desk.stop()} label: {
                    Label(L("Stop and keep history"),systemImage:"stop.fill").frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent).tint(DeskColor.amber)
                    .keyboardShortcut(.space,modifiers:[]).disabled(desk.sdStopping)
            } else if let r=recording {
                Text(showPoints ? L("Move through the saved samples."):L("Click the trace to choose an interval.")).font(.caption).foregroundStyle(DeskColor.muted)
                Slider(value:$selected,in:0...1).disabled(r.groups<=span)
                if shownScales != nil {
                    Text(L("Estimated BNC mV · NPY saves ADC codes")).font(.caption).foregroundStyle(DeskColor.muted)
                }
                Button {desk.inspectLive(start:destination,count:span,estimate:shownScales != nil)} label: {
                    Label(L("Open selected samples"),systemImage:"scope").frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent).tint(DeskColor.accent).disabled(desk.locked)
                HStack {
                    Button(desk.liveSaving ? L("Saving…"):L("Save NPY…")) {desk.exportLive()}
                    Spacer()
                    Button(L("Release from RAM")) {
                        if desk.liveUnsaved {release=true} else {desk.releaseLive()}
                    }
                }.disabled(desk.locked)
            } else {
                #if PXIE_NATIVE_DESK
                if let plan=desk.liveSetup {
                    Text(L("Disconnect all probes, signal, trigger and clock cables. Keep them disconnected during setup and capture."))
                        .foregroundStyle(DeskColor.amber).font(.caption).fixedSize(horizontal:false,vertical:true)
                    Button {desk.prepareLive(plan)} label: {
                        Label(L("Cables disconnected · Start Live"),systemImage:"play.fill").frame(maxWidth:.infinity)
                    }.buttonStyle(.borderedProminent).tint(DeskColor.accent)
                        .accessibilityIdentifier("desk.prepareLive")
                } else if desk.liveTarget == nil && !desk.devices.state.linked {
                    Text(desk.devices.state.explanation).font(.caption).foregroundStyle(DeskColor.amber)
                    if desk.devices.state == .noService {
                        Button(L("Enable driver"),action:desk.enableDriver)
                            .buttonStyle(.borderedProminent).disabled(desk.driverRequest != nil)
                        if let message=desk.driverMessage {Text(message).font(.caption)}
                    }
                    Button(L("Devices")) {desk.showingLive=false}
                } else {
                    startControls
                }
                #else
                startControls
                #endif
            }
            Spacer(minLength:0)
        }
    }

    @ViewBuilder private var startControls:some View {
        Button {desk.startLive()} label: {
            Label(L("Start Live"),systemImage:"play.fill").frame(maxWidth:.infinity)
        }.buttonStyle(.borderedProminent).tint(DeskColor.accent)
            .disabled(!ready).keyboardShortcut(.space,modifiers:[])
            .accessibilityIdentifier("desk.startLive")
        Button(L("Open Live recording…")) {desk.chooseLive()}
            .disabled(desk.locked || desk.readingTables)
        if paired,let target=desk.liveTarget,target.version<RollingRate.pairVersion {
            Text(L("A + B requires driver v298 or later.")).foregroundStyle(DeskColor.amber).font(.caption)
        } else if !ready {
            Text(L("Prepare both cards at 1 Vpp, 20 MHz, DC, 1 MΩ on a fresh binding."))
                .foregroundStyle(DeskColor.amber).font(.caption)
        } else {
            Text(paired ? L("Both cards start on one pulse. Phase and probe delay have not been verified in Live."):
                 L("One card per run. Live keeps this binding until the next driver restart."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
    }
}

private struct DeskLivePlot:View {
    let view:RollingMemory.View?
    let automatic:Bool
    let card:String
    let scales:[CenteredLevels.Scale]?
    let marker:ClosedRange<Double>?
    let choose:(Double)->Void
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
        let board=peer ? "B":card
        let scale=scales?[(peer ? 2:0)+i]
        var low:Int16=511,high:Int16 = -512
        for c in columns {
            low=min(low,i==0 ? c.lo0:c.lo1)
            high=max(high,i==0 ? c.hi0:c.hi1)
        }
        let center=automatic ? CGFloat(Int(high)+Int(low))/2:0
        let range=automatic ? CGFloat(max(16,Int(high)-Int(low))):1024
        let color=DeskColor.trace(board+String(i))
        let height=h/(view.other==nil ? 2:4)
        let origin=CGFloat(i+(peer ? 2:0))*height,row=origin+height/2+8
        let gain=max(1,height-(view.other==nil ? 38:29))/range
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
        } else {
            canvas.stroke(band,with:.color(color.opacity(0.22)),lineWidth:max(1,dx+0.1))
            canvas.stroke(top,with:.color(color),lineWidth:0.9)
            canvas.stroke(bottom,with:.color(color),lineWidth:0.9)
        }
        let bounds:String
        if let a=scale?.mv(Int(low)),let b=scale?.mv(Int(high)) {
            bounds=String(format:"≈ %.2f … %.2f mV",a,b)
        } else {bounds="\(low) … \(high)"}
        let label=Text(verbatim:"\(board) · CH \(i)    "+bounds).font(.system(size:11,weight:.medium,design:.monospaced))
        canvas.draw(label.foregroundColor(color),at:CGPoint(x:10,y:origin+7),anchor:.topLeading)
        if let j=hit {
            let value=i==0 ? columns[j].lo0:columns[j].lo1
            let point=CGPoint(x:x(j),y:y(value))
            canvas.fill(Path(ellipseIn:CGRect(x:point.x-3,y:point.y-3,width:6,height:6)),with:.color(color))
            let estimate=scale?.mv(Int(value)).map {String(format:"  ≈ %.2f mV",$0)} ?? ""
            let info=Text(verbatim:"#\(view.firstSample+UInt64(j))    \(value)"+estimate).font(.system(size:11,design:.monospaced))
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
        for i in 0...1 {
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
                 if marker != nil {choose(Double(max(0,min(1,$0.location.x/max(1,box.size.width)))))}
             })
        }.background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
         .clipShape(RoundedRectangle(cornerRadius:9))
    }
}
