import AppKit
import SwiftUI
import UniformTypeIdentifiers

private enum SD200StreamLayout:Hashable {
    case columns, paired, mean(Int)
}

/// A selection only filters the already validated operations. Switching
/// groups, opening a receipt or changing a duration never starts a capture.
struct SD200OperationPicker: View {
    let menu: SD200Operations
    @Binding var selection: SD200Operation?

    var body: some View {
        if let current=menu.selected {
            let methods=menu.options(current.group)
            VStack(alignment:.leading,spacing:7) {
                if menu.groups.count>1 {
                    Picker(L("Acquisition mode"),selection:Binding(get:{current.group},set:{ group in
                        if let first=menu.options(group).first {selection=first}
                    })) {
                        ForEach(menu.groups,id:\.self) { group in
                            Text(group.label).tag(group)
                        }
                    }
                    .labelsHidden().pickerStyle(.segmented)
                }
                if methods.count>1 {
                    Picker(L("Capture method"),selection:Binding(get:{current},set:{ method in
                        if methods.contains(method) {selection=method}
                    })) {
                        ForEach(methods,id:\.self) { method in
                            Text(method.label).tag(method)
                        }
                    }
                    .labelsHidden().pickerStyle(.menu).frame(maxWidth:.infinity,alignment:.leading)
                } else {
                    Text(current.label).font(.callout.weight(.medium))
                }
                if let hint=current.hint { DeskHint(hint) }
                if current != .dual,let reference=menu.referenceAlternative {
                    Button(L("Switch to {0}",reference.label)) {selection=reference}
                }
            }
        }
    }
}

private struct SD200StreamSize: View {
    let seconds:Int
    let both:Bool
    var layout:RingLayout = .ordinary
    var importBytes:Int=0
    var body:some View {
        if let cost=SD200StreamCost(seconds:seconds,both:both,layout:layout,importBytes:importBytes) {
            VStack(alignment:.leading,spacing:3) {
                Text(both ? L("Two cards · {0} MB/s of ADC codes in total",cost.throughput)
                          : L("One card · {0} MB/s of ADC codes",cost.throughput))
                if let rate=layout.bulk,let cadence=DeskReadCadence(rate) {
                    Text(L("ADC payload · {0}",cadence.retainedSize))
                    Text(L("With checks · {0} MB",cost.mb))
                } else {
                    Text(L("Waveform · {0} MB",cost.mb))
                }
                Text(L("RAM estimate · {0}",DeskStreamPlan.storage(cost.requiredSpace)))
                if cost.importBytes>0 {
                    Text(L("Includes {0} to load the previous recording.",DeskStreamPlan.storage(cost.importBytes)))
                        .fixedSize(horizontal:false,vertical:true)
                }
            }.font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
        }
    }
}


#if PXIE_NATIVE_DESK
private struct SD200ClockControl:View {
    let step:SD200ClockStep
    let ready:Bool
    let record:()->Void

    private var centers:String {
        if step.position.first<0 {return L("Input 0 at −937.5 mV · input 1 centered")}
        if step.position.second>0 {return L("Input 0 centered · input 1 at +937.5 mV")}
        return L("Both inputs centered")
    }

    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            Text(L("Input clock check · {0} · round {1} of {2}",step.card,step.round,step.total))
                .font(.callout.weight(.medium))
            Text(L("10 Vpp · 20 MHz · 1 MΩ DC · {0} s · ÷{1}",step.action.seconds,RingReport.divider(step.action.seconds)))
            Text(centers).monospacedDigit()
            DeskHint(L("Run A and then B separately for each position. The next recording starts only when you press Record."))
            DeskHint(L("Each divider uses four positions. Inspect raw codes during capture. Reopen a complete file for voltage estimates."))
            Button(L("Record {0} · one clock check",step.card),action:record).disabled(!ready)
        }
    }
}
#endif

struct SD200StopDetails: View {
    let report: SD200StopReport
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(report.headline).font(.caption.bold()).foregroundStyle(.orange)
            let lines=report.details
            ForEach(lines.indices,id:\.self) { i in
                Text(lines[i]).font(mono(11))
            }
            DeskHint(L("Diagnostic only. No recording was accepted."))
        }
        .textSelection(.enabled)
        .fixedSize(horizontal:false,vertical:true)
    }
}

private struct DeskStreamResume: View {
    @ObservedObject var desk:DeskModel
    let status:InstrumentStatus
    let target:SD200Target
    @State private var candidates:[DeskStreamSession]?
    @State private var rejected=false

    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            Label(L("Continue on card B"),systemImage:"folder.badge.gearshape").font(.callout.bold())
            if let selected=desk.streamDestination(target) {
                HStack(spacing:7) {
                    Image(systemName:"checkmark.circle.fill").foregroundStyle(DeskColor.accent)
                    Text(L("A session · {0}",String(selected.lastPathComponent.prefix(8)))).font(mono(11))
                    Spacer()
                    if selected.isFileURL {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([selected])
                        } label: {Image(systemName:"folder")}.help(L("Show session in Finder"))
                    } else {Image(systemName:"memorychip").foregroundStyle(DeskColor.accent)}
                }
                DeskHint(selected.isFileURL ? L("The driver will verify A’s files before starting B."):
                         L("A is in memory. B will be added after checking A."))
            } else if let candidates {
                if candidates.count==1,let item=candidates.first {
                    Text(L("A · round {0} · {1} s · {2}",item.round,item.seconds,item.shortName))
                        .font(mono(11))
                    DeskHint(item.quiet ? L("A stopped without a trigger. The session contains a stop report.") :
                        L("The A receipt matches both cards. Its waveform will be verified before B starts."))
                    Button(L("Use this session")) { desk.useStreamSession(item) }
                        .help(item.folder.path)
                } else {
                    DeskHint(candidates.isEmpty ?
                        L("No matching A session was found in the latest 256 SD200 folders.") :
                        L("Several sessions match. Choose the original A folder."))
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("Looking for this round’s A session…")).font(.caption)
                }
            }
            if rejected {
                Text(L("The selected folder does not match this round on both cards."))
                    .font(.caption).foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
            }
            Button(L("Choose A folder…")) { choose() }
        }
        .padding(10).background(DeskColor.raised,in:RoundedRectangle(cornerRadius:8))
        .disabled(desk.locked || desk.waitingForDevice || desk.devices.observation.trusted != status)
        .task(id:status) {
            rejected=false
            candidates=nil
            guard desk.streamDestination(target)==nil,let root=desk.streamLibrary else {return}
            let worker=Task.detached(priority:.utility) { DeskStreamSession.candidates(in:root,for:status) }
            let options=await withTaskCancellationHandler(operation:{await worker.value},onCancel:{worker.cancel()})
            if !Task.isCancelled {candidates=options}
        }
    }

    private func choose() {
        guard let root=desk.streamLibrary else {return}
        let panel=NSOpenPanel()
        panel.directoryURL=root
        panel.prompt=L("Use this session")
        panel.canChooseFiles=false
        panel.canChooseDirectories=true
        panel.allowsMultipleSelection=false
        panel.resolvesAliases=false
        guard panel.runModal() == .OK,let url=panel.url else {return}
        guard let session=DeskStreamSession.find(url,in:root,for:status) else {
            rejected=true
            return
        }
        rejected=false
        desk.useStreamSession(session)
    }
}

struct SD200Controls: View {
    @State private var bufferExpanded=false
    @State private var burstDepth=InputDepth.four
    @State private var showChecks=false
    @ObservedObject var desk: DeskModel

    var body: some View {
        if let item = desk.replayedSD200 {
            DeskSection(item.file.isFileURL ? L("SD200 · file playback"):L("SD200 · memory playback"),
                        item.file.isFileURL ? "doc.waveform":"memorychip") {
                HStack {
                    Button { desk.showDevices() } label: {
                        Label(L("Device settings"),systemImage:"slider.horizontal.3")
                    }
                    Button(L("Open SD200…")) { desk.chooseSD200() }
                }
                playback(item)
                if item.file.isFileURL {
                    Button(L("Show recording in Finder")) {
                        NSWorkspace.shared.activateFileViewerSelecting([item.file])
                    }
                } else if let entry=desk.shownMemory {
                    DeskRAMSaveButton(desk:desk,entry:entry)
                    Button(L("In-memory recordings")) {desk.showingStreamMemory=true}
                }
            }
        } else { hardwareControls }
    }

    private var hardwareControls: some View {
        DeskSection(desk.devices.bufferMode ? L("Acquisition options"):L("SD200 · native DMA"), "memorychip") {
            #if PXIE_NATIVE_DESK
            if !desk.devices.displaying {
                Label(L("Direct DriverKit connection · PXIeHost"),systemImage:"cable.connector")
                    .font(.caption)
            }
            #endif
            if !desk.devices.displaying {
                Button { desk.showDevices() } label: {
                    Label(L("Device settings"),systemImage:"slider.horizontal.3")
                }
            }
            HStack {
                if !desk.devices.displaying {
                    Button(L("Check both cards")) { desk.scan() }.disabled(desk.devices.scanning)
                }
                if !desk.devices.displaying || desk.hardware == nil {
                    Button(L("Open SD200…")) { desk.chooseSD200() }
                        .help(L("Open a recording or select A and B full-rate files for independent playback."))
                }
            }
            if let status = desk.hardware {
                if let target = try? SD200Target(status) {
                    if desk.readingTables {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(L("Checking cached calibration…"))
                        }.font(.callout)
                    } else {
                        #if PXIE_NATIVE_DESK
                        if !desk.devices.bufferMode && (desk.clockTarget != nil || desk.hasClock) {
                            DeskClockButton(desk:desk)
                        }
                        if !desk.devices.bufferMode && (desk.liveTarget != nil || desk.liveRecording != nil) {
                            DeskLiveButton(desk:desk)
                        }
                        #endif
                        if target.cards.contains(where:{$0.probe["OscStep"] != nil}) {
                            DeskHint(L("Use Clock sync to continue this reference session or capture the two test points."))
                        } else if !target.hasLiveHistory || target.canResumeBuffer {
                            #if PXIE_NATIVE_DESK
                            if desk.devices.bufferMode,let name=desk.devices.selectedCard,
                               desk.devices.preferred == .hardware,desk.canConfigureEdge(name,target:target) {
                                bufferOptions(target,name)
                            } else {actions(target)}
                            #else
                            actions(target)
                            #endif
                        }
                        else {DeskHint(L("Use Record in Live for history clips, timed or continuous recording."))}
                    }
                } else {
                    forFailure(status)
                    DeskHint(SD200Target.unavailable.scopeDescription)
                }
            }
            if desk.hardware == nil, !desk.locked {
                if let raw = desk.devices.observation.status { forFailure(raw) }
                if !desk.devices.displaying { DeskHint(desk.devices.state.explanation) }
                if desk.devices.state == .incompatible {
                    DeskHint(L("Required driver · v{0}", SD200Target.versionNumber))
                }
            }
            if let folder = desk.sdFolder {
                Button(L("Show session in Finder")) { NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: folder.path) }
            }
            if !desk.devices.displaying && !desk.sdEstimatedMV && !desk.sdNominalClock && !desk.sdPreviewPairs && !desk.sdStreamPairs && desk.sdStreamMean==0 {
                DeskHint(L("Four signed ADC word positions. The horizontal axis is a group index. Physical inputs, volts and timing are uncalibrated."))
            }
        }
    }

    @ViewBuilder private func forFailure(_ status: InstrumentStatus) -> some View {
        ForEach(status.cards.indices,id:\.self) { index in
            let card = status.cards[index]
            let name = card.port == 2 ? "A" : "B"
            if let report=SD200StopReport(card) {
                SD200StopDetails(report:report)
            }
            if let reason = card.probe["CalFailure"], reason != 0 {
                DeskHint(L("Calibration read failed on {0} · code {1} · {2} bytes",name,reason,card.probe["CalCount"] ?? 0))
            }
            if let reason = card.probe["EdgeDMAFailure"], reason != 0 {
                DeskHint(L("Edge DMA stopped on {0} · code {1} · {2}/2 records verified",name,reason,card.probe["EdgeClosed"] ?? 0))
            }
            if let reason = card.probe["TrimFailure"], reason != 0 {
                DeskHint(L("ADC adjustment {0} stopped at step {1}, code {2}.",name,card.probe["TrimStage"] ?? 0,reason))
            }
            if let reason = card.probe["AnalogFailure"], reason != 0 {
                DeskHint(L("Front end {0} stopped at step {1}, code {2}.",name,card.probe["AnalogStage"] ?? 0,reason))
            }
            if let reason=card.probe["FastFailure"], reason != 0 {
                if let timeline=SD200EdgeTimeline(failure:card.probe) {
                    Text(timeline.trigger.description(name))
                    if let step=timeline.earlyReturn {
                        DeskHint(L("The second record completed during return step {0} of 4. Acquisition stopped.",step))
                    }
                    DeskHint(L("The front end was restored. No event or waveform bytes were transferred."))
                    SD200TimelineView(timeline:timeline)
                } else {
                    DeskHint(L("Full-rate DMA {0} stopped at step {1}, code {2}.",name,card.probe["FastStage"] ?? 0,reason))
                }
                if let rx=card.probe["FastBeforeRX"], let mux=card.probe["FastBeforeMux"] {
                    Text(L("Receiver {0} · mux {1}","0x"+String(rx,radix:16),"0x"+String(mux,radix:16)))
                        .font(mono(11)).textSelection(.enabled)
                }
            }
            if let stop=DeskJointHalt(desk.devices.observation) {
                if name=="A",!desk.devices.displaying {
                    DeskHint(L("Group {0} stopped",stop.group))
                    if let failing=stop.snapshotCard {DeskHint(L("Card {0} · DMA idle check",failing))}
                }
            } else if let reason=card.probe["JointFailure"], reason != 0 {
                DeskHint(L("Paired capture stopped on {0} at step {1}, code {2}.",name,card.probe["JointStage"] ?? 0,reason))
            }
            if let reason = card.probe["EdgeFailure"], reason != 0 {
                DeskHint(L("Edge test {0} stopped at step {1}, code {2}.",name,card.probe["EdgeStage"] ?? 0,reason))
            }
        }
    }

    @ViewBuilder private func readiness(_ target:SD200Target) -> some View {
        let states=target.cards.map(\.probe)
        if target.frontTests>0 {
            Text(L("Last front-end check")).font(.caption.weight(.medium))
            ForEach(states.indices,id:\.self) { i in
                if states[i]["AnalogReady"]==1,let preset=TomicFrontPreset(snapshot:states[i]) {
                    ForEach(0..<2,id:\.self) { input in
                        Text(L("{0} · input {1} · {2} Vpp · {3} MHz",i==0 ? "A":"B",input,
                               TomicProfile.spanV(preset.range(input)),preset.band(input)))
                            .font(.caption.monospacedDigit()).textSelection(.enabled)
                    }
                }
            }
        }
        if target.tables > 0 {
            Text(L("Calibration tables · {0}/2 · six checks passed per card", target.tables))
                .font(.caption).foregroundStyle(DeskColor.accent)
            if desk.sdCalibrationHistory.count == target.tables {
                ForEach(desk.sdCalibrationHistory,id:\.card) { record in
                    SD200CalibrationCard(record:record)
                }
                DeskHint(L("Times are shown as stored. The time zone is unknown. Missing fields are omitted."))
            } else {
                Button(L("Read calibration records from cache")) { desk.readSD200History(target) }
                    .disabled(desk.locked)
            }
            if desk.sdProfiles.count == target.tables {
                SD200AnalogControls(profiles: desk.sdProfiles)
                SD200BNCPanel(profiles:desk.sdProfiles,saved:false)
            }
        }
        if target.adjusted>0 {
            Text(L("ADC readback · {0}/2",target.adjusted)).font(.caption).foregroundStyle(DeskColor.accent)
            if !desk.sdTrims.isEmpty {
                DisclosureGroup(L("ADC readback details")) {
                    ForEach(desk.sdTrims.indices,id:\.self) { i in
                        SD200TrimReadback(report:desk.sdTrims[i])
                    }
                }
            }
        }
    }

    #if PXIE_NATIVE_DESK
    @ViewBuilder private func bufferOptions(_ target:SD200Target,_ name:String) -> some View {
        let edge=name=="A" ? $desk.devices.edgeA:$desk.devices.edgeB
        let segments=name=="A" ? $desk.devices.segmentsA:$desk.devices.segmentsB
        DeskConnectionPicker(wiring:$desk.devices.bufferConnections,card:name,edge:edge,
                             preset:TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe))
        if desk.devices.bufferConnections[name,edge.wrappedValue.input],
           let plan=desk.bufferPlan(target,menu:SD200Operations.buffer(target.actions(seconds:desk.sdSeconds),preferred:.hardware)),
           let choice=plan.sense {
            Text(L("10× probe tip threshold ≈ {0} mV",SenseChoice.millivolts(choice.levelUV*10)))
                .font(.caption).foregroundStyle(DeskColor.accent)
        }
        DeskHint(L("Use Start capture above. Changes here apply to the next capture."))
        if let profile=desk.sdProfiles.first(where:{$0.card==name})?
            .qualified(TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) {
            SD200SenseControl(profile:profile,receiver:true,pick:edge,segments:segments,enabled:true,expanded:$bufferExpanded)
                .onChange(of:desk.devices.jump) { jump in
                    if jump?.place == .controls {bufferExpanded=true}
                }
                .onChange(of:edge.wrappedValue.input) { input in
                    desk.focusDevice(desk.devices.selected,input:input)
                }
            if bufferExpanded {
                Button(L("Reset trigger and segments")) {
                    edge.wrappedValue=DeskEdgePick(input:desk.devices.input,rising:true)
                    segments.wrappedValue=DeskSegmentDraft()
                }
            }
        } else {
            Button(L("Load calibration for advanced options")) {desk.prepareBufferEdge(target,start:false)}
        }
    }
    #endif

    @ViewBuilder private func actions(_ target: SD200Target) -> some View {
        let states=target.cards.map(\.probe)
        let single=SD200SingleStreams(target,preferred:desk.sdSeconds)
        let seconds=single.seconds
        let menu=SD200Operations.buffer(single.actions,preferred:desk.devices.preferred,edgesOnly:desk.devices.bufferMode)
        let rates=SD200SingleStreams.RateChoices(menu.actions,preferred:desk.sdRate)
        let choices=menu.actions.filter {$0.bulkRate==rates.selected}
        let continuing = !choices.isEmpty && choices.allSatisfy(DeskStreamSession.needsA)
        let needFolder = continuing && desk.streamDestination(target)==nil
        let availableDurations=RingReport.duoDurations(version:target.version)
        let pairedDuration=desk.devices.pair.selected(target)
        Text(L("A + B · extension v{0}", target.version)).font(mono(11)).foregroundStyle(DeskColor.accent)
        if desk.devices.bufferMode,let current=menu.selected {
            if let hint=current.hint {DeskHint(hint)}
        } else if menu.selected != nil {
            SD200OperationPicker(menu:menu,selection:Binding(get:{desk.devices.preferred},set:{ next in
                if let next {desk.selectMethod(next,for:target)}
            }))
        }
        if desk.devices.displaying,!desk.devices.bufferMode,let name=menu.onlyCard {
            if desk.devices.selectedCard != name || desk.devices.trigger {
                Label(L("Next operation · card {0}",name),systemImage:"scope")
                    .font(.callout.weight(.medium)).foregroundStyle(DeskColor.amber)
                Button(L("View card {0}",name)) { desk.focusOperation(menu) }
            } else {
                Text(L("Next operation · card {0}",name)).font(mono(11)).foregroundStyle(DeskColor.accent)
            }
        }
        ForEach(states.indices,id:\.self) { index in
            if states[index]["RingNoStart"]==1,
               let gate=RingStep.decode(states[index],version:target.version),gate.quiet {
                Text(L("{0}{1} · {2} · {3} mV · no start observed in {4} µs. No waveform DMA.",
                       index==0 ? "A":"B",gate.channel,gate.rising ? "↑":"↓",gate.levelText,gate.elapsedUS))
                    .font(mono(11)).textSelection(.enabled)
            }
        }
        if choices.isEmpty,target.cards.allSatisfy({ $0.probe["JointExpired"]==1 }),
           let n=target.cards.first?.probe["JointInputCount"] {
            DeskHint(L("A + B · {0} of {1} edges. No waveform DMA. Any visible trace is from the previous recording.",n,target.sharedRecordCount))
        }
        if choices.isEmpty,DuoRecording.completedWait(states) {
            DeskHint(L("A + B · no start observed. Both cards stopped. No waveform DMA."))
        } else if choices.isEmpty,DuoRecording.committed(states) {
            DeskHint(L("Paired recording complete. Open AB.pxduo to switch between cards."))
        }
        if choices.isEmpty, target.cards.allSatisfy({ $0.probe["JointReady"]==1 }) {
            if JointSeriesPass.confirmed(states)?.first?.number==JointSeriesPass.limit {
                DeskHint(L("Four groups saved · 16 records per card. Choose a group in Devices."))
            } else if target.sharedRecordCount>=4 {
                DeskHint(L("Shared capture complete. Open AB.pxjoint to review all {0} records.",target.sharedRecordCount))
            } else {
                DeskHint(L("Shared analog capture is complete. Open AB.pxjoint to review the two records."))
            }
        }
        if choices.isEmpty, target.frontTests==2,
           target.cards.allSatisfy({ $0.probe["FastReady"]==1 && $0.probe["FastRound"]==PXIeFullPasses }) {
            DeskHint(L("All four rounds are complete. Open the saved recordings to review them. A new acquisition needs a fresh driver session."))
        }
        if target.tables > 0 {
            if desk.sdProfiles.count != target.tables {
                if desk.tablePreview == .unavailable {
                    DeskHint(L("The cached calibration could not be verified. Check the connection and reload the reports."))
                }
                Button(L("Preview analog settings from cache")) { desk.loadSD200Profiles(target) }
            } else if desk.tablePreview == .loaded {
                Label(L("Cached calibration verified"),systemImage:"checkmark.circle.fill")
                    .font(.caption).foregroundStyle(DeskColor.accent)
                Button(L("Load detailed check reports")) { desk.loadSD200Profiles(target) }
            }
            if desk.devices.displaying {
                DisclosureGroup(L("Calibration and front-end checks")) {
                    readiness(target)
                }
            } else {
                readiness(target)
            }
        }
        if let gate=desk.sdGateCheck {
            SD200JointGateResult(gate:gate)
        }
        ForEach(desk.sdComparatorChecks,id:\.card) { r in
            VStack(alignment:.leading,spacing:4) {
                Text(L("Analog start · {0}{1} · {2} · {3} mV",r.card,r.input,
                       r.rising ? L("Rising"):L("Falling"),r.levelMV)).font(.headline)
                Text(r.started ? L("Write cursor advanced after the selected step")
                               : L("Still waiting after both steps"))
                    .foregroundStyle(r.started ? DeskColor.accent:Color.secondary)
                ForEach(0..<3,id:\.self) { i in
                    let part=3*i..<(3*i+3)
                    let label=i==0 ? L("Armed"):i==1 ? L("Other input"):L("Selected input")
                    if let values=r.selectorStatus,values.count==9 {
                        Text(L("{0} · START {1}",label,values[part].map{String(format:"0x%X",$0)}.joined(separator:" → ")))
                            .font(mono(10)).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                    Text(L("{0} · {1} B",label,r.cursorBytes[part].map(String.init).joined(separator:" → ")))
                        .font(.caption.monospacedDigit()).textSelection(.enabled)
                }
                Text(L("Low DAC {0} · high DAC {1}",r.lowDAC,r.highDAC))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Text(L("Stopped and restored. The test does not capture a waveform.")).font(.caption)
            }
        }
        if choices.contains(.launch) {
            DeskHint(L("Use the isolated chassis only. A sends one start on PXI_Trig0 after both cards wait. No timestamps or waveform DMA."))
        }
        if let check=desk.sdStartCheck {
            VStack(alignment:.leading,spacing:3) {
                Text(L("A + B · one start on PXI_Trig0")).foregroundStyle(DeskColor.accent)
                ForEach(check.cards,id:\.card) { item in
                    Text(L("{0} · write cursor {1} → {2} B",item.card,item.progressBytes[0],item.progressBytes[2]))
                        .font(.caption.monospacedDigit())
                }
                Text(L("Both cards stopped. No waveform or sample phase measurement.")).font(.caption)
            }
        }
        if choices.contains(where:{if case .tick=$0 {return true};return false}) {
            DeskHint(L("Choose one receiver for both cards. The names identify internal routes only. This test uses the session and leaves PFI and backplane outputs off."))
        }
        ForEach(desk.sdTicks.indices,id:\.self) { i in
            let r=desk.sdTicks[i]
            VStack(alignment:.leading,spacing:3) {
                Text(L("{0} · {1} · {2} of 2 events",r.selected.rawValue,r.card,r.records))
                    .foregroundStyle(DeskColor.accent)
                if let ticks=r.spacingTicks {
                    Text(L("{0} ticks apart · {1} µs enabled",ticks,r.activeUS))
                        .font(.caption.monospacedDigit())
                    Text(L("64 B of timestamps · source stopped before DMA")).font(.caption)
                } else {
                    Text(L("Timed out after {0} µs · no DMA",r.activeUS)).font(.caption.monospacedDigit())
                }
            }
        }
        if choices.contains(where: { if case .trim = $0 { return true }; return false }) {
            DeskHint(L("ADC trim is optional. It selects the analog tests for this binding. The four cores use offset, gain and phase from their own board."))
        }
        ForEach(desk.sdManuals.indices,id:\.self) { i in
            let report=desk.sdManuals[i]
            VStack(alignment:.leading,spacing:3) {
                Text(report.change==nil ? L("Local references · {0} · {1} records",report.card,report.fields["InputRecords",default:2]) :
                        L("Measure return step · {0} · two records",report.card))
                    .foregroundStyle(DeskColor.accent)
                Text(L("{0} complete records · {1} µs",report.fields["InputRecords",default:2],report.elapsedUS))
                    .font(.caption.monospacedDigit())
                if report.fields["ManualRound"] != nil,report.depth == .two {
                    Text(L("Local references · round {0} of 4",report.round)).font(.caption.monospacedDigit())
                }
                if let step=report.change {
                    DeskHint(L("Input {0} · bias DAC {1} → {2} · latch within {3} µs",
                               step.input,step.initialDAC,step.finalDAC,step.latchUS))
                } else {
                    SD200LocalWaits(slots:report.state14After)
                    DeskHint(L("Local reference · fixed offset · no comparator"))
                    if let p=report.position,let preset=report.preset {
                        ForEach(0..<2,id:\.self) { j in
                            Text(p.summary(j,qualifiedMHz:preset.band(j))+" · "+TomicProfile.spanV(preset.range(j))+" Vpp").font(mono(11))
                        }
                    }
                }
            }
        }
        ForEach(desk.sdInputs.indices,id:\.self) { i in
            let report=desk.sdInputs[i]
            VStack(alignment:.leading,spacing:3) {
                if report.deadline != .standard {
                    Text(L("Edge wait · {0} ms",report.deadline.us/1000)).font(mono(11))
                }
                if report.holdoff != .off {
                    Text(L("Trigger holdoff · {0} µs",report.holdoff.us)).font(mono(11))
                }
                if report.series {
                    Text(L("Capture {0} of {1} · {2}",report.arm,PXIeInputArmLimit,report.card))
                        .font(.caption.monospacedDigit())
                } else if report.arm>0 {
                    Text(L("Card {0} · wait {1} of {2}",report.card,report.arm,PXIeInputArmLimit))
                        .font(.caption.monospacedDigit())
                }
                Text(L("Comparator · {0}{1} · {2} mV",report.card,report.input,SenseChoice.text(mv:report.levelMV)))
                    .foregroundStyle(DeskColor.accent)
                Text(report.rising ? L("Rising"):L("Falling"))
                if let path=report.choice {
                    if let mv=path.hysteresis.requestedMV(rangeMV:path.rangeMV) {
                        Text(L("Hysteresis request · {0} mV",mv.formatted())).font(mono(11))
                    }
                    ForEach(0..<2,id:\.self) { i in
                        Text(verbatim:path.held.inputName(i)).font(mono(11))
                        path.offsetReadout(i)
                    }
                }
                Text(L("{0} of {1} records · {2} µs",report.records,report.depth.rawValue,report.waitUS))
                    .font(.caption.monospacedDigit())
                if report.expired {
                    DeskHint(L("The capture stopped at the time limit. No waveform was saved."))
                }
            }
        }
        ForEach(desk.sdSenses.indices,id:\.self) { i in
            SD200SenseReadout(report:desk.sdSenses[i])
        }
        if !desk.sdReports.isEmpty {
            DisclosureGroup(L("Front-end measurements"),isExpanded:$showChecks) {
                ForEach(desk.sdReports.indices,id:\.self) { i in
                    let report=desk.sdReports[i]
                    SD200TrialSummary(report:report,profile:desk.sdProfiles.first(where:{$0.card==report.card}))
                }
            }
        }
        if choices.contains(where: { if case .analog(.edge,_) = $0 { return true }; if case .edgeRecord = $0 { return true }; if case .fullEdge = $0 { return true }; return false }) {
            DeskHint(L("At full rate, capture A then B once per round. Short windows and verification alone end acquisition for this binding."))
        }
        if choices.contains(where: { if case .edgeRecord = $0 { return true }; if case .fullEdge = $0 { return true }; return false }),
           desk.sdProfiles.count != target.tables {
            DeskHint(L("Check the TDC limits in the saved settings before arming the edge trigger."))
        }
        if choices.contains(where:{ if case .fullEdge = $0 { return true }; return false }) {
            DeskHint(L("Full rate saves two internal analog steps in one 51 MiB file per card. Keep this session open for B."))
        }
        if choices.contains(.duo),target.nextDuoRound==nil {
            if desk.devices.pair.shared && RingReport.duoSelector(pairedDuration,version:target.version,sharedStart:true) != nil {
                DeskHint(L("Shared start requested on PXI_Trig0. Sample phase is unverified."))
            } else {
                DeskHint(L("Both cards record concurrently. Each has its own time origin. Stop saves the last complete pair of windows."))
            }
        }
        if choices.contains(.joint) {
            if let d=desk.sharedDraft(target),d.series,d.number==1 {
                DeskHint(L("Save up to four groups. Recheck both cards and choose the trigger before each group."))
            } else if let n=JointSeriesPass.next(states),n>1 {
                DeskHint(L("Group {0} saved. The next group uses the same pair and front end.",n-1))
            } else {
                DeskHint(L("A sends the internal analog references over PXI_Trig0. B listens. This uses both cards for the rest of the driver session."))
            }
        }
        ForEach(SD200EdgeCache.cards(target),id:\.self) { name in
            Button(L("Save cached edges · {0}",name)) { desk.copySD200Edge(name,target:target) }
                .help(L("Save and open both records from this card's cache without another acquisition."))
        }
        if choices.isEmpty {
            if target.otherTunnelFunctions>0 && target.cold {
                DeskHint(L("Check the extra PCI functions on the controller before preparing the pair."))
            } else if let step=single.hostStep {
                DeskHint(L("PXIeHost · card {0} · clock check {1} of {2} · {3} s",step.card,step.round,step.total,step.action.seconds))
            } else if single.inProgress {
                DeskHint(L("No more clock checks are available in this session. Open the saved records to compare both inputs."))
            } else {
                DeskHint(L("No further DMA operations are available in this state."))
            }
        } else {
            if continuing,let status=desk.hardware {
                DeskStreamResume(desk:desk,status:status,target:target)
            }
            Toggle(L("Both cards have no signal cables attached"), isOn: $desk.sdDisconnected).disabled(needFolder)
                .id(DeskDeviceJump.Place.safety)
            DeskHint(L("Keep the chassis connected to the Mac. Leave both cards’ BNC, probe, PFI, trigger and external clock cables unplugged."))
            #if PXIE_NATIVE_DESK
            if choices.contains(.calibration("A")) || choices.contains(.prepare) {
                SD200AnalogShortcut(desk:desk,target:target)
                    .id(target.cards.map(\.identity))
            }
            #endif
            if choices.contains(where: { $0.seconds > 0 && $0 != .duo }) {
                if !single.inProgress && single.durations.count>1 {
                    Picker(L("Single-card stream"), selection: Binding(get:{seconds},set:{desk.sdSeconds=$0})) {
                        ForEach(single.durations, id: \.self) { n in
                            if n==5 {
                                Text(L("Input clock check · 5 s · ÷500")).tag(n)
                            } else if n==6 {
                                Text(L("Input clock check · 6, 9 and 15 s")).tag(n)
                            } else {
                                Text(L("{0} s · ÷{1}", n, rates.layout(for:n).divisor(n))).tag(n)
                            }
                        }
                    }
                }
                if !rates.available.isEmpty {
                    Picker(L("Stream rate"),selection:Binding(get:{rates.selected},set:{desk.sdRate=$0})) {
                        if rates.optional {Text(verbatim:"\(8000/RingReport.periodNS(seconds)) MB/s").tag(BulkRate?.none)}
                        ForEach(rates.available,id:\.self) { rate in
                            let label=rate == .large500 ? L("{0} · tight deadline",rate.menuLabel):rate.menuLabel
                            Text(verbatim:label).tag(Optional(rate))
                        }
                    }
                    .disabled(rates.available.count==1 && !rates.optional)
                }
                SD200StreamSize(seconds:seconds,both:false,layout:rates.layout(for:seconds),
                                importBytes:desk.streamImportBytes(target))
                if RingReport.wraps(seconds) {
                    DeskHint(L("Record A, then B at the same duration. A stop finishes the current boundary check. One round only."))
                }
                if single.clock==nil && !StreamLevels.hasTwoInputs(rates.layout(for:seconds).divisor(seconds)) {
                    if rates.layout(for:seconds).hasFrontClock(seconds,version:target.version),
                       choices.contains(where:{ if case .stream(_,seconds,_,let mode) = $0 {return mode=="front" || mode=="wide" || rates.selected != nil}; return false }) {
                        DeskHint(L("Both inputs show live ADC codes. After capture, ScopeDesk checks the clock and front end in memory before estimating mV."))
                    } else {
                        DeskHint(L("Input mapping is unverified at this rate. Only raw codes are available."))
                    }
                }
            }
            ForEach(choices.indices, id: \.self) { i in
                let action = choices[i]
                if case .manual(let name)=action,
                   let next=ManualReport.continuation(target.cards.map(\.probe)),next.card==name {
                    DeskHint(L("Next pair · {0} · round {1} of 4 · starts only on request",name,next.round))
                }
                if case .burst(let name) = action,target.version<239 {
                    DeskHint(L("One arm, four internal steps · 1 Vpp · 20 MHz · high impedance DC. Disconnect all leads."))
                    if target.version<232 { Text(FullTriggerChoice.standard(name).description(name)).font(mono(11)) }
                }
                if case .returnStep = action {
                    DeskHint(L("Measure the 2 Vpp return on both cards with cables disconnected. Two local references, one offset change per card."))
                }
                if case .analog(.front,let name)=action {
                    SD200RangeControl(target:target,action:action,enabled:desk.sdDisconnected,
                                      value:name == "A" ? $desk.devices.a : $desk.devices.b) {
                        desk.captureSD200($0)
                    }.id(name+target.cards[name=="A" ? 0:1].identity)
                } else if RingReport.clockCheck(action.seconds) {
                    #if PXIE_NATIVE_DESK
                    if let step=single.clock,action==step.action {
                        SD200ClockControl(step:step,ready:desk.sdDisconnected) {
                            desk.captureSD200(SD200Plan(target:target,action:step.action,position:step.position))
                        }
                    }
                    #endif
                } else if let rate=action.bulkRate {
                    DeskHint(rate.memoryHint)
                    DeskHint(L("A then B at the same rate. High impedance DC · 1 Vpp · 20 MHz · zero offset. Keep both cards disconnected."))
                    let plan=SD200Plan(target:target,action:action)
                    Button(plan.title) {desk.captureSD200(plan)}.disabled(!desk.sdDisconnected || desk.sdProfiles.count != 2 || needFolder)
                } else if case .stream(_,1,1,"wide")=action {
                    DeskHint(L("One round, A then B. Leave cables disconnected. Both inputs use 1 Vpp, 20 MHz, 1 MΩ DC and zero offset. Each DMA read supplies two preview blocks."))
                    let widePlan=SD200Plan(target:target,action:action)
                    Button(widePlan.title) {desk.captureSD200(widePlan)}.disabled(!desk.sdDisconnected || desk.sdProfiles.count != 2)
                } else if case .stream(let name,_,1,"wait")=action {
                    if let preset=TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe),
                       let profile=desk.sdProfiles.first(where:{$0.card==name})?.qualified(preset) {
                        SD200WaitPicker(target:target,action:action,profile:profile,enabled:desk.sdDisconnected) {
                            desk.captureSD200($0)
                        }.id("wait-stream"+name+profile.registryID+profile.sha256+String(preset.field))
                    } else {
                        DeskHint(L("Load both calibration tables to check the comparator thresholds."))
                    }
                } else if case .stream(let name,40,1,"step")=action {
                    if let profile=desk.sdProfiles.first(where:{$0.card==name})?.forTest(1000,bandMHz:20) {
                        SD200StreamStartPicker(target:target,action:action,profile:profile,enabled:desk.sdDisconnected) {
                            desk.captureSD200($0)
                        }.id("step-stream"+name+profile.registryID+profile.sha256)
                    } else {
                        DeskHint(L("Load both calibration tables to check the comparator thresholds."))
                    }
                } else if let name=action.positionCard {
                    if let profile=desk.sdProfiles.first(where:{$0.card==name})?
                        .qualified(TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) {
                        let multi=action.seconds==0 && profile.version>=182 &&
                            ManualReport.next(target.cards.map(\.probe))==name
                        SD200PositionControl(profile:profile,action:action,enabled:desk.sdDisconnected,multi:multi,
                                             draft:name=="A" ? $desk.devices.pathA:$desk.devices.pathB) { choice,depth in
                            desk.captureSD200(SD200Plan(target:target,action:action,position:choice,localDepth:depth))
                        }.id((action.seconds>0 ? "stream-position":"dc")+profile.card+profile.registryID+profile.sha256+String(profile.testPresetField))
                    } else {
                        DeskHint(L("Load the verified calibration tables to set coupling and offsets."))
                    }
                } else if let name=action.centeredCard {
                    if let profile=desk.sdProfiles.first(where:{$0.card==name})?
                        .qualified(TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) {
                        if action.readsInput,InputReport.repeatable(target.cards.map(\.probe))==name {
                            waitAgain(target,action,name,profile)
                        } else {
                            SD200SenseControl(profile:profile,receiver:action.readsInput,
                                              pick:action.readsInput ? (name == "A" ? $desk.devices.edgeA : $desk.devices.edgeB) : nil,
                                              segments:action.readsInput ? (name == "A" ? $desk.devices.segmentsA : $desk.devices.segmentsB) : .constant(.init()),
                                              enabled:desk.sdDisconnected && timingAvailable(action)) { c,depth,origin,arm,hold,series,deadline in
                                desk.captureSD200(SD200Plan(target:target,action:action,sense:c,
                                                          inputDepth:depth,inputOrigin:origin,inputArm:arm,inputHoldoff:hold,inputSeries:series,inputDeadline:deadline))
                            }.id((action.readsInput ? "input":"sense")+profile.card+profile.registryID+profile.sha256+String(profile.testPresetField))
                        }
                    } else {
                        DeskHint(L("Load the verified calibration tables to select an input threshold."))
                    }
                } else if action == .duo,let pass=target.nextDuoRound {
                    SD200StreamSize(seconds:20,both:true,importBytes:desk.streamImportBytes(target))
                    DeskDuoRepeatControls(desk:desk,target:target,pass:pass)
                } else if action == .duo {
                    if target.version>=148 {
                        Picker(L("Dual-card stream"),selection:Binding(get:{pairedDuration},set:{desk.devices.pair.seconds=$0;desk.devices.pair.resetStart()})) {
                            ForEach(availableDurations,id:\.self) { n in
                                Text(L("{0} s · ÷{1}",n,RingReport.divider(n))).tag(n)
                            }
                        }
                    }
                    SD200StreamSize(seconds:pairedDuration,both:true)
                    if !StreamLevels.hasTwoInputs(RingReport.divider(pairedDuration)) {
                        DeskHint(L("Input mapping is unverified at this rate. Only raw codes are available."))
                    }
                    let eligible=RingReport.duoSelector(pairedDuration,version:target.version,sharedStart:true) != nil
                    if eligible {
                        Toggle(L("Use one start from A on PXI_Trig0"),isOn:Binding(get:{desk.devices.pair.shared},set:{desk.devices.pair.shared=$0;desk.devices.pair.edge=false}))
                        if desk.devices.pair.shared && (JointGate.streamTags(states,key:33) != nil || desk.devices.pair.edge) {
                            Toggle(L("Wait for analog start on A · experimental"),isOn:Binding(get:{desk.devices.pair.edge},set:{desk.devices.pair.edge=$0;desk.devices.pair.step=false}))
                        }
                        if desk.devices.pair.shared && !desk.devices.pair.edge {
                            DeskHint(L("Isolate the chassis and keep other drivers off PXI_Trig0. Both boards must wait before A sends the pulse. Sample phase is unverified."))
                        }
                    }
                    let plan=SD200Plan(target:target,action:action,duoSeconds:pairedDuration,duoStart:eligible && desk.devices.pair.shared)
                    if eligible && desk.devices.pair.shared && desk.devices.pair.edge {
                        if let hint=SD200Operation.startStream.hint { DeskHint(hint) }
                        if let reference=menu.referenceAlternative {
                            Button(L("Switch to {0}",reference.label)) {
                                desk.devices.pair.resetStart()
                                desk.devices.preferred=reference
                            }
                        }
                        if plan.conditionedDuo,JointGate.streamTags(states,key:33) != nil,
                           let a=desk.sdProfiles.first(where:{$0.card=="A"})?
                                 .qualified(TomicFrontPreset(snapshot:states[0])),
                           let b=desk.sdProfiles.first(where:{$0.card=="B"})?
                                 .qualified(TomicFrontPreset(snapshot:states[1])) {
                            ForEach([a,b],id:\.card) { profile in
                                ForEach(0..<2,id:\.self) { i in
                                    Text(L("{0}{1} · {2} Vpp · {3} MHz",profile.card,i,
                                           TomicProfile.spanV(profile.range(i)),profile.band(i)))
                                        .font(.caption.monospacedDigit())
                                }
                            }
                            Color.clear.frame(height:1).accessibilityHidden(true).id(DeskDeviceJump.Place.threshold)
                            let canStep=pairedDuration==20 && JointGate.streamTags(states,key:0x2001) != nil
                            if canStep || desk.devices.pair.step {
                                Toggle(L("Generate an internal step on A"),isOn:$desk.devices.pair.step)
                            }
                            if !desk.devices.pair.step && target.version>=216 {
                                Toggle(L("Set the level in 0.25% steps and choose hysteresis"),isOn:$desk.devices.pair.precise)
                            }
                            if desk.devices.pair.step {
                                if canStep {
                                    SD200DuoStep(target:target,profile:a,enabled:desk.sdDisconnected) { request in
                                        desk.devices.pair.resetStart()
                                        desk.captureSD200(request)
                                    }.id("duo-step-"+a.sha256+b.sha256)
                                } else {
                                    DeskHint(L("The internal test needs both boards at 1 Vpp, 20 MHz, high impedance, DC and zero offset."))
                                }
                            } else if target.version>=216 && desk.devices.pair.precise {
                                SD200SharedWait(target:target,a:a,b:b,enabled:desk.sdDisconnected,
                                                seconds:pairedDuration,left:$desk.devices.pathA,right:$desk.devices.pathB) { request in
                                    desk.devices.pair.resetStart()
                                    desk.captureSD200(request)
                                }.id("paired-level\(a.testPresetField)-\(b.testPresetField)-"+a.sha256+b.sha256)
                            } else {
                                SD200FullTriggerControl(profile:a,round:1,joint:true,start:true,stream:true,seconds:pairedDuration,
                                    enabled:desk.sdDisconnected) { edge in
                                    let request=SD200Plan(target:target,action:.duo,trigger:edge,duoSeconds:pairedDuration,duoStart:true)
                                    desk.devices.pair.resetStart()
                                    desk.captureSD200(request)
                                }.id("paired-edge\(a.testPresetField)-\(b.testPresetField)-"+a.sha256+b.sha256)
                            }
                        } else {
                            DeskHint(L("Load both calibration tables to check the comparator thresholds."))
                        }
                    } else if plan.conditionedDuo && target.version>=146 {
                        if let a=desk.sdProfiles.first(where:{$0.card=="A"})?
                                .qualified(TomicFrontPreset(snapshot:target.cards[0].probe)),
                           let b=desk.sdProfiles.first(where:{$0.card=="B"})?
                                .qualified(TomicFrontPreset(snapshot:target.cards[1].probe)) {
                            let stamp=a.registryID+a.sha256+String(a.testPresetField)
                            let peer=b.registryID+b.sha256+String(b.testPresetField)
                            SD200DuoControls(a:a,b:b,title:plan.title,enabled:desk.sdDisconnected,
                                             left:$desk.devices.pathA,right:$desk.devices.pathB) { paths in
                                desk.devices.pair.shared=false
                                desk.captureSD200(SD200Plan(target:target,action:action,duoPaths:paths,
                                                           duoSeconds:pairedDuration,duoStart:plan.duoStart))
                            }.id("duo"+stamp+peer)
                        } else {
                            DeskHint(L("Load the verified calibration tables to set coupling and offsets."))
                        }
                    } else {
                        if plan.conditionedDuo {
                            ForEach(0...1,id:\.self) { index in
                                if let p=TomicFrontPreset(snapshot:target.cards[index].probe) {
                                    Text(L("{0} · 1 MΩ DC · {1} Vpp · {2} MHz",
                                           index==0 ? "A":"B",TomicProfile.spanV(p.rangeMV),p.bandMHz))
                                        .font(.caption.monospacedDigit())
                                }
                            }
                        }
                        Button(plan.title) {desk.devices.pair.shared=false;desk.captureSD200(plan)}.disabled(!desk.sdDisconnected)
                    }
                } else if action == .joint || action == .jointInput {
                    if let profile=desk.sdProfiles.first(where: { $0.card=="A" })?
                        .qualified(TomicFrontPreset(snapshot:target.cards[0].probe)),
                       let receiver=desk.sdProfiles.first(where: { $0.card=="B" })?
                        .qualified(TomicFrontPreset(snapshot:target.cards[1].probe)) {
                        let stamp=profile.registryID+profile.sha256+String(profile.testPresetField)+receiver.sha256+String(receiver.testPresetField)
                        if action == .jointInput {
                            SD200JointInputControls(sender:profile,listener:receiver,segments:$desk.devices.segmentsAB,
                                                     source:$desk.devices.sharedEdge,
                                                     enabled:desk.sdDisconnected && timingAvailable(action),
                                                     draft:$desk.devices.pathB) { choice,held,depth,origin,holdoff,deadline in
                                desk.captureSD200(SD200Plan(target:target,action:action,sense:choice,position:held,inputDepth:depth,inputOrigin:origin,inputHoldoff:holdoff,inputDeadline:deadline))
                            }.id("jointInput"+stamp)
                        } else if let draft=desk.sharedDraft(target) {
                            DeskGroupControls(desk:desk,target:target,draft:draft,profile:profile,
                                              enabled:desk.sdDisconnected && timingAvailable(action))
                        } else {
                            Text(L("{0} · 1 MΩ DC · {1} Vpp · {2} MHz","B",
                                   TomicProfile.spanV(receiver.testRangeMV),receiver.testBandMHz)).font(mono(11))
                            let steps:((FullTriggerChoice,InputDepth)->Void)? = PairedAnalogTrial.mayArm(target.cards.map(\.probe),burst:true) ? { choice,depth in
                                desk.captureSD200(SD200Plan(target:target,action:action,trigger:choice,burstDepth:depth,jointBurst:true))
                            } : nil
                            SD200FullTriggerControl(profile:profile,round:1,joint:true,
                                                    enabled:desk.sdDisconnected && timingAvailable(action),sharedSteps:steps) {
                                desk.captureSD200(SD200Plan(target:target,action:action,trigger:$0))
                            }.id("joint"+stamp)
                        }
                    } else {
                        DeskHint(L("Load both calibration tables before choosing a shared edge."))
                    }
                } else if action == .gate {
                    if desk.sdProfiles.count==2,let p=desk.sdProfiles[0].qualified(TomicFrontPreset(snapshot:target.cards[0].probe)) {
                        SD200FullTriggerControl(profile:p,round:1,joint:true,start:true,enabled:desk.sdDisconnected) {
                            desk.captureSD200(SD200Plan(target:target,action:.gate,trigger:$0))
                        }.id("gate"+p.registryID+p.sha256)
                    } else {
                        DeskHint(L("Load the verified calibration tables to select an input threshold."))
                    }
                } else if case .burst(let name)=action,target.version>=232 {
                    if let profile=desk.sdProfiles.first(where:{$0.card==name})?
                        .qualified(TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) {
                        let depth:InputDepth=target.version>=239 ? burstDepth:.four
                        if target.version>=239 {
                            Picker(L("Internal edges"),selection:$burstDepth) {
                                ForEach([InputDepth.four,.eight,.sixteen],id: \.self) { d in
                                    Text(String(d.rawValue)).tag(d)
                                }
                            }.pickerStyle(.segmented)
                            DeskHint(L("Disconnect all leads. One arm · {0} DMA pages · about {1} MiB on disk.",depth.pages,(65536+depth.pages*PXIeFullBytes+1048575)/1048576))
                        }
                        SD200FullTriggerControl(profile:profile,round:1,burst:true,burstDepth:depth,enabled:desk.sdDisconnected && timingAvailable(action)) {
                            desk.captureSD200(SD200Plan(target:target,action:action,trigger:$0,burstDepth:depth))
                        }.id("burst"+profile.card+profile.registryID+profile.sha256+String(profile.testPresetField))
                    } else {
                        DeskHint(L("Load the verified calibration tables to select an input threshold."))
                    }
                } else if case .startEdge(let name)=action {
                    if let profile=desk.sdProfiles.first(where:{$0.card==name})?
                        .qualified(TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) {
                        SD200FullTriggerControl(profile:profile,round:1,start:true,enabled:desk.sdDisconnected) {
                            desk.captureSD200(SD200Plan(target:target,action:action,trigger:$0))
                        }.id("start"+profile.card+profile.registryID+profile.sha256)
                    } else {
                        DeskHint(L("Load the verified calibration tables to select an input threshold."))
                    }
                } else if case .edgeRecord(let name)=action,target.version>=249 {
                    if let profile=desk.sdProfiles.first(where: { $0.card==name })?
                        .qualified(TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) {
                        SD200FullTriggerControl(profile:profile,round:1,short:true,enabled:desk.sdDisconnected && timingAvailable(action)) {
                            desk.captureSD200(SD200Plan(target:target,action:action,trigger:$0))
                        }.id("short"+profile.card+profile.registryID+profile.sha256+String(profile.testPresetField))
                    } else {
                        DeskHint(L("Load the verified calibration tables to select an input threshold."))
                    }
                } else if case .fullEdge(let name)=action,
                          let round=FullAnalogTrial.nextRound(target.cards.map(\.probe),card:name),
                          let profile=desk.sdProfiles.first(where: { $0.card==name })?
                              .qualified(TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe)) {
                    SD200FullTriggerControl(profile:profile,round:round,enabled:desk.sdDisconnected && timingAvailable(action)) {
                        desk.captureSD200(SD200Plan(target:target,action:action,trigger:$0))
                    }.id(profile.card+profile.registryID+profile.sha256+String(profile.testPresetField))
                } else {
                    Button(action.title) {
                        desk.captureSD200(SD200Plan(target: target, action: action))
                    }.disabled(!desk.sdDisconnected || !timingAvailable(action))
                }
            }.disabled(needFolder)
        }
    }

    @ViewBuilder private func waitAgain(_ target:SD200Target,_ action:SD200Action,
                                        _ name:String,_ profile:TomicProfile) -> some View {
        if let old=desk.sdInputs.last,old.card==name,old.canWait || old.canPair,let c=old.choice,
           old.verified(profile:profile,choice:c,row:target.cards[name=="A" ? 0:1].probe) {
            let title=old.canPair ? L("Capture next set · {0}{1} · {2} mV",name,c.input,c.levelText) :
                L("Repeat wait · {0}{1} · {2} mV",name,c.input,c.levelText)
            if old.canPair {
                DeskHint(L("The next capture overwrites board memory. Saved files stay on the Mac. Switching cards ends the series."))
            } else {
                DeskHint(name=="A" ? L("Use the same inputs and trigger. Starting B ends the option to wait again on A.")
                                   : L("Use the same inputs and trigger for the next wait."))
            }
            let button=old.canPair ? L("Capture {0} of {1} · {2}",old.arm+1,PXIeInputArmLimit,title) :
                L("Wait {0} of {1} · {2}",old.arm+1,PXIeInputArmLimit,title)
            Button(button) {
                desk.captureSD200(SD200Plan(target:target,action:action,sense:c,inputDepth:old.depth,
                                           inputOrigin:old.origin,inputArm:old.arm+1,inputHoldoff:old.holdoff,inputSeries:old.series))
            }.disabled(!desk.sdDisconnected || !timingAvailable(action))
        } else {
            DeskHint(L("Load the verified calibration tables to select an input threshold."))
        }
    }

    private func timingAvailable(_ action:SD200Action) -> Bool {
        switch action {
        case .joint, .jointInput, .fullEdge, .input, .burst:
            return desk.sdProfiles.count==2 && desk.sdProfiles.allSatisfy {
                guard let t=$0.tdc else { return false }
                return t.lowerBound>=60 && t.upperBound<=200 && t.lowerBound<t.upperBound
            }
        case .edgeRecord(let name):
            return desk.sdProfiles.contains { $0.card==name && $0.tdc != nil }
        default:
            return true
        }
    }

    @ViewBuilder private func jointReadout(_ file:PairedAnalogFile,_ i:Int) -> some View {
        let pair=file.checks
        let a=pair.recordsA[1].reference-pair.recordsA[0].reference
        let b=pair.recordsB[1].reference-pair.recordsB[0].reference
        if let step=pair.source {
            Text(L("{0} · PXI_Trig0 → B",step.trigger.description("A"))).foregroundStyle(DeskColor.accent)
        } else if let choice=pair.choice {
            Text(L("A{0} · {1} · {2} mV → PXI_Trig0 → B",choice.input,
                   choice.rising ? L("Rising"):L("Falling"),choice.levelText)).foregroundStyle(DeskColor.accent)
        }
        if file.header.source.slots>=4 {
            if let choice=pair.burstTrigger {
                Text(choice.jointBurstTitle(file.header.source.slots)).foregroundStyle(DeskColor.accent)
                if let ranges=BurstRanges(file) {
                    SD200BurstRangesView(ranges:ranges)
                }
            }
            DisclosureGroup(L("{0} trigger intervals · coarse ticks",pair.spacings.count)) {
                ForEach(Array(pair.spacings.enumerated()),id:\.offset) { _,row in
                    Text(L("{0} → {1}   A {2}   B {3}   B − A {4}",row.first,row.last,String(row.ticksA),
                           String(row.ticksB),String(row.deltaTicks))).font(mono(11))
                }
            }
        } else {
            Text(L("Trigger interval · A {0} · B {1} ticks",String(a),String(b))).font(mono(11))
            Text(L("B − A interval difference · {0} ticks",String(pair.deltaTicks))).font(mono(11))
        }
        Text(L("DMA windows · A {0} · B {1}",file.header.summaries[0].physicalReads,
               file.header.summaries[1].physicalReads)).font(mono(11))
        DeskHint(L("Each trace is aligned to its own reference group. The interval difference does not measure delay between cards."))
        SD200DelayHint(value:SD200Recording.joint(file,i).edgeTiming,divisor:1)
        if let timeline=SD200EdgeTimeline(shared:file) { SD200TimelineView(timeline:timeline) }
        if let source=pair.source,let timeline=SD200EdgeTimeline(source:source) { SD200TimelineView(timeline:timeline) }
        if let readout=file.edges[i],file.header.summaries[0].deltas.indices.contains(i) {
            let delta=file.header.summaries[0].deltas[i]
            SD200FullReadout(value:readout)
            SD200OffsetEstimate(scale:readout.scale,delta:Double(delta[0]+delta[1])/8192)
        }
        if let levels=file.senderLevels { SD200CenteredReadout(value:levels,index:i) }
        if let levels=file.listenerLevels {
            SD200CenteredReadout(value:levels,index:i,listener:true)
        }
        DisclosureGroup(L("Two cards · calibration and ADC readback")) {
            let sources=[file.header.source.a,file.header.source.b]
            ForEach(sources.indices,id:\.self) { n in
                let endpoint=sources[n]
                if n==0,let fixed=pair.choice,let preset=endpoint.front.preset {
                    ForEach(0..<2,id:\.self) { input in
                        Text("A · "+fixed.held.summary(input,qualifiedMHz:preset.band(input))+" · "+TomicProfile.spanV(preset.range(input))+" Vpp").font(mono(11))
                        fixed.offsetReadout(input)
                    }
                } else if n==1,let held=file.header.source.listenerPosition,let preset=endpoint.front.preset,held != .zero || preset.split {
                    ForEach(0..<2,id:\.self) { input in
                        Text("B · "+held.summary(input,qualifiedMHz:preset.band(input))+" · "+TomicProfile.spanV(preset.range(input))+" Vpp").font(mono(11))
                        Text(L("Input {0} · {1} mV",input,held.offsetMV(input,rangeMV:preset.range(input))
                                .formatted(.number.precision(.fractionLength(0...5))))).font(mono(11))
                    }
                } else if n==0 || endpoint.table.version>=127, let preset=endpoint.front.preset {
                    Text(L("{0} · 1 MΩ DC · {1} Vpp · {2} MHz",endpoint.table.card,
                           TomicProfile.spanV(preset.rangeMV),preset.bandMHz)).font(mono(11))
                }
                Text(endpoint.table.card+" · "+String(endpoint.front.tableSHA256.prefix(12))).font(mono(10)).textSelection(.enabled)
                if let proof=endpoint.trim { SD200TrimReadback(report:proof) }
                SD200Compensation(report:endpoint.front)
            }
        }
    }

    @ViewBuilder private func fineTiming(_ item:SD200Recording) -> some View {
        if let reading=item.analogReading {
            let t=reading.point
            let card=desk.frame.metadata.details["tdcCard"] ?? ""
            if let guide=desk.sdHardwareGuide {
                Toggle(L("Overlay hardware trigger"),isOn:$desk.sdShowHardwareTrigger)
                if desk.sdShowHardwareTrigger {
                    Text(guide.input+" · "+(guide.rising ? L("Rising"):L("Falling"))+" · TDC")
                        .font(mono(11,.medium)).foregroundStyle(DeskColor.accent)
                    if let band=guide.band {
                        let format=displayUnit(band.unit)
                        let a=compact(band.active * format.gain,digits:5)
                        let b=compact(band.rearm * format.gain,digits:5)
                        Text(L("Trigger {0} · rearm {1} · {2}",a,b,format.label)).font(mono(11))
                        DeskHint(L("Solid and dotted lines show the table estimates on the trigger input. The vertical line marks the estimated hardware edge."))
                    } else {
                        DeskHint(L("The vertical line marks the estimated hardware edge."))
                    }
                }
            }
            Text(L("{0} TDC · {1}/{2} group · {3} ps",card,t.groupNumerator,t.groupDenominator,
                   reading.nominalOffsetPS.formatted(.number.precision(.fractionLength(2))))).font(mono(11))
            if let estimate=reading.pairEstimate,let index=estimate.sampleInRecord(pretriggerGroups:item.pretriggerGroups) {
                if desk.sdPreviewPairs {
                    Text(L("{0} · estimated sample {1} + {2} ps",card,index,
                           estimate.nominalResidualPS.formatted(.number.precision(.fractionLength(2)))))
                        .font(mono(11))
                }
                if let step=item.internalStep {
                    Button(L("Show full internal step")) {desk.openSD200(stepView:true)}
                        .disabled(desk.locked || desk.sdStepView)
                    if desk.sdStepView {
                        let marks=item.stepMarks(in:desk.frame)
                        if desk.sdShowHardwareTrigger {
                            DeskHint(L("Orange ticks mark 10–90%, circles mark half height and white diamonds mark estimated threshold crossings. Missing or ambiguous points are omitted."))
                        }
                        ForEach(step.lanes,id:\.column) { lane in
                            let threshold=marks.first { $0.column==lane.column && $0.kind == .threshold }
                            let half=marks.first { $0.column==lane.column && $0.kind == .half }
                            let halfText=half?.relativeGroups.formatted(.number.precision(.fractionLength(1))) ?? "—"
                            let thresholdText=threshold?.relativeGroups.formatted(.number.precision(.fractionLength(1))) ?? "—"
                            Text(L("L{0} − TDC · half {1} · threshold {2} groups",lane.column,halfText,thresholdText))
                                .font(mono(11))
                        }
                        DeskHint(L("Offsets are per ADC column, in groups. This internal stimulus does not measure input bandwidth or propagation delay."))
                    }
                }
                Button(L("Zoom to {0} trigger",card)) {desk.openSD200(focusEdge:true)}
                    .disabled(desk.locked)
                DeskHint(L("Cursors mark adjacent points around the estimated edge. Sample order is unverified."))
            }
            if let interval=reading.nominalIntervalNS {
                Text(L("From previous edge · {0} ns",interval.formatted(.number.precision(.fractionLength(3))))).font(mono(11))
            }
            if t.rawCode != t.clampedCode {
                DeskHint(L("TDC code {0} clipped to table limit {1}.",t.rawCode,t.clampedCode))
            }
            if item.supportsTDCOrigin {
                if desk.sdNominalClock {
                    Toggle(L("Time zero at estimated edge"),isOn:Binding(get:{desk.sdTDCOrigin},set:{
                        desk.openSD200(page:desk.sdPage,tdcOrigin:$0)
                    }))
                }
                DeskHint(L("Nominal TDC estimate. The clock and input delay are uncorrected."))
            } else {
                DeskHint(L("Only A has a TDC reading. Both cards retain their own reference groups."))
            }
        }
    }

    @ViewBuilder private func playback(_ item: SD200Recording) -> some View {
        DeskDivider()
        if case .joint(let file,let index)=item { jointReadout(file,index) }
        let profiles=item.clockProfiles
        SD200ClockTable(profiles:profiles,saved:true)
        SD200BNCPanel(profiles:profiles,saved:true)
        let savedFronts=item.recordedFronts
        DeskRecordedTables(profiles:profiles,simulation:["fixture","simulation"].contains(savedFronts?.origin ?? ""))
        if let saved=savedFronts {
            if item.streamFile != nil {
                DeskHint(L("The seven FIFO frames were taken before streaming. FIFO order and input settings may differ from the stream."))
            }
            if ["fixture","simulation"].contains(saved.origin) { Text(L("SD200 simulation")).font(mono(11)) }
            ForEach(saved.cards,id:\.card) { detail in
                SD200FIFOColumns(detail:detail,saved:true)
            }
        }
        if case .returnStep(let file,let index)=item,let analysis=file.returnResponse {
            SD200ReturnView(analysis:analysis,index:index)
            SD200TrimReadback(report:file.source.local.trim)
            SD200Compensation(report:file.source.local.front)
            Text(L("Full rate · reference group {0} · ÷1",PXIeDepthPre)).font(mono(11))
            Text(L("Reference counter · {0}",String(file.records[index].reference))).font(mono(11)).textSelection(.enabled)
        }
        if case .manual(let file,let index)=item {
            if file.records.count>2 {
                Text(L("Local references · {0} · {1} records",file.source.card,file.records.count)).font(mono(11))
            } else if file.source.table.version>=133 {
                Text(L("Local references · round {0} of 4",1+Int(file.source.receipt[10]>>40))).font(mono(11))
            }
            SD200LocalWaits(slots:ManualReport.waitedSlots(file.source.receipt))
            DeskHint(L("Local reference · fixed offset · no comparator"))
            if let levels=file.levels,let preset=file.source.front.preset,
               let position=TomicPosition(local:Int(file.source.receipt[2]&0xffff_ffff),
                   preset:preset.field,version:levels.version) {
                ForEach(0..<2,id:\.self) { i in
                    Text(position.summary(i,qualifiedMHz:preset.band(i))+" · "+TomicProfile.spanV(preset.range(i))+" Vpp").font(mono(11))
                    Text(L("Input {0} · {1} mV",i,
                       position.offsetMV(i,rangeMV:preset.range(i)).formatted(.number.precision(.fractionLength(0...5)))))
                }
            }
            SD200TrimReadback(report:file.source.trim)
            if file.levels?.impedanceOhms != nil {
                let caps=file.source.receipt[3]
                Text(L("Compensation DAC · CH0 {0} · CH1 {1}",Int(caps&65535),Int((caps>>16)&65535)))
                    .font(mono(11)).textSelection(.enabled)
                DeskHint(L("Requested codes from this card’s table. The DAC has no verified readback."))
            } else {SD200Compensation(report:file.source.front)}
            if let value=file.levels {SD200CenteredReadout(value:value,index:index)}
            Text(L("Full rate · reference group {0} · ÷1",PXIeDepthPre)).font(mono(11))
            Text(L("Reference counter · {0}",String(file.records[index].reference))).font(mono(11)).textSelection(.enabled)
        }
        if case .input(let file,let index)=item,let c=file.source.choice {
            if let preset=file.source.front.preset {
                ForEach(0..<2,id:\.self) { i in
                    Text(c.held.summary(i,qualifiedMHz:preset.band(i))).font(mono(11))
                    c.offsetReadout(i)
                }
            }
            Text(L("Comparator · {0}{1} · {2} mV",file.source.card,c.input,c.levelText))
                .foregroundStyle(DeskColor.accent)
            Text(c.rising ? L("Rising"):L("Falling"))
            Text(L("Record {0} of {1} · one arm",index+1,file.records.count)).font(mono(11))
            if let w=file.source.receipt.first.flatMap(InputWait.init(marker:)) {
                if w.deadline != .standard {
                    Text(L("Edge wait · {0} ms",w.deadline.us/1000)).font(mono(11))
                }
                if w.holdoff != .off {
                    Text(L("Trigger holdoff · {0} µs",w.holdoff.us)).font(mono(11))
                }
                if w.series {
                    Text(L("Capture {0} of {1} · {2}",w.number,PXIeInputArmLimit,file.source.card)).font(mono(11))
                }
            }
            Text(L("Full rate · reference group {0} · ÷1",item.pretriggerGroups)).font(mono(11))
            Text(L("Reference counter · {0}",String(file.records[index].reference))).font(mono(11))
            if index>0 {
                let gap=file.records[index].reference-file.records[index-1].reference
                Text(L("Previous edge interval · {0} ticks",String(gap))).font(mono(11))
            }
            if let value=file.levels {SD200CenteredReadout(value:value,index:index)}
            SD200TrimReadback(report:file.source.trim)
            if c.loadMask==0 { SD200Compensation(report:file.source.front) }
            SD200DelayHint(value:item.edgeTiming,divisor:1)
        }
        if case .passive(let file,let index)=item,let c=file.source.choice {
            Text(L("SD200 simulation")).foregroundStyle(DeskColor.accent)
            DeskHint(L("Synthetic 1 kHz pulse. This file contains no acquired input."))
            Text(L("Comparator · {0}{1} · {2} mV",file.source.card,c.input,c.levelText)).font(mono(11))
            Text(c.rising ? L("Simulated rising edge"):L("Simulated falling edge"))
            if let value=file.levels {SD200CenteredReadout(value:value,index:index)}
            Text(L("Full rate · reference group {0} · ÷1",PXIeDepthPre)).font(mono(11))
            Text(L("Reference counter · {0}",String(file.records[index].reference))).font(mono(11)).textSelection(.enabled)
        }
        if case .burst(let file,_)=item {
            SD200TrimReadback(report:file.source.trim)
            SD200Compensation(report:file.source.front)
        }
        if case .fast(let file,_)=item, let proof=file.source.trim { SD200TrimReadback(report:proof) }
        if case .edge(let file,_)=item, let proof=file.capture.trim { SD200TrimReadback(report:proof) }
        if case .fast(let file,_)=item { SD200Compensation(report:file.source.front) }
        if case .edge(let file,_)=item { SD200Compensation(report:file.capture.front) }
        Text(item.file.lastPathComponent).font(mono(11)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
        if case .fast(let file,_)=item,desk.sdHistory.entries.count>1,
           let current=desk.sdHistory.entries.first(where:{ $0.digest==file.sourceDigest }) {
            Picker(L("Full-rate captures"),selection:Binding(get:{ current.id },set:{
                desk.openSD200(page:desk.sdPage,entry:$0)
            })) {
                ForEach(desk.sdHistory.entries) { entry in
                    Text(L("Round {0} · {1}",entry.round,entry.source.trigger.description(entry.source.card)))
                        .tag(entry.id)
                }
            }.labelsHidden()
            DeskHint(L("Independent hardware triggers. Switching keeps the record and page."))
        }
        if item.sections.count > 1 {
            let picker=Picker(L("Record"), selection: Binding(get: { item.section }, set: { desk.openSD200(section: $0) })) {
                ForEach(item.sections, id: \.self) { Text($0).tag($0) }
            }
            if item.sections.count>4 {
                picker.pickerStyle(.menu)
            } else {
                picker.pickerStyle(.segmented).labelsHidden()
            }
        }
        if item.sections.count>1,let windows=SD200SavedWindows(item) {
            SD200SavedWindowsView(windows,selected:item.section) { section in
                if !desk.locked {desk.openSD200(section:section)}
            }
        }
        if let triggers=SD200TriggerList(item) {
            SD200TriggerListView(list:triggers,desk:desk)
            if let size=SD200RecordArrays.arrayBytes(triggers.sections.count) {
                let mb=(size*(triggers.paired ? 2:1)+999999)/1000000
                Button(L("Export all records as NPY…")) { desk.exportSD200Arrays() }.disabled(desk.locked)
                DeskHint(L("{0} MB of ADC codes · separate records and trigger list · candidate input order",mb))
            }
        }
        if item.hasScale {
            Toggle(L("Estimate mV from this record’s table"), isOn: Binding(get: { desk.sdEstimatedMV }, set: {
                desk.openSD200(page:desk.sdPage,estimateMV:$0)
            }))
            if desk.sdEstimatedMV {
                DeskHint(L("mV-est uses each input’s gain and offset. External voltage and BNC mapping are unverified. The page CSV uses estimates. The full export keeps raw codes."))
            }
        }
        if item.supportsStreamMean,let divider=item.streamFile?.report.divisor {
            let layout=Binding<SD200StreamLayout>(get:{
                if desk.sdStreamPairs {return .paired}
                return desk.sdStreamMean==0 ? .columns:.mean(desk.sdStreamMean)
            },set:{ choice in
                switch choice {
                case .columns: desk.openSD200(page:desk.sdPage,streamMean:0)
                case .paired: desk.openSD200(page:desk.sdPage,streamPairs:true)
                case .mean(let width): desk.openSD200(page:desk.sdPage,streamMean:width)
                }
            })
            Picker(L("Stream view"),selection:layout) {
                Text(desk.sdEstimatedMV ? L("Four columns"):L("Raw columns")).tag(SD200StreamLayout.columns)
                if item.supportsStreamPairs {
                    Text(L("Two inputs · all samples")).tag(SD200StreamLayout.paired)
                }
                ForEach(ScopeFrame.streamMeanWidths,id:\.self) { width in
                    Text(L("Two means · {0} µs bins",ScopeFrame.meanBinUS(width,divisor:divider))).tag(SD200StreamLayout.mean(width))
                }
            }.disabled(desk.locked)
            if item.supportsStreamArrays,let report=item.streamFile?.report {
                let memory=desk.shownMemory
                if memory?.arrayProgress==nil {
                    Button(L("Export complete stream as NPY…")) {desk.exportSD200Arrays()}
                        .disabled(desk.locked).accessibilityIdentifier("desk.stream.exportNPY")
                }
                if let memory {
                    DeskNPYStatus(entry:memory)
                    DeskHint(L("Export directly from RAM. The original recording and its receipts stay in memory."))
                }
                DeskHint(L("Each card saves {0} rows of two raw ADC codes. The JSON index keeps separate clocks and any available scale estimates.",2*report.groups))
            }
            if desk.sdStreamPairs {
                DeskHint(L("Pair02 alternates L0 and L2. Pair13 alternates L1 and L3. All samples are kept. Order within a group and BNC mapping are unverified."))
                if desk.sdNominalClock {
                    DeskHint(L("Nominal spacing · {0} ns. Each card keeps its own time origin.",divider*2/5))
                }
            }
            if desk.sdStreamMean != 0 {
                DeskHint(L("Mean02 pools L0 and L2. Mean13 pools L1 and L3. Each point averages {0} codes in software. The hardware divisor stays at {1}.",2*desk.sdStreamMean,divider))
                if !desk.sdNominalClock {
                    DeskHint(L("Each index marks a non-overlapping bin starting at zero. The BNC mapping is unverified."))
                }
                DeskHint(L("Times mark bin centers on the nominal axis. Bins smooth short pulses and do not prevent aliasing. The page CSV saves means. The full export keeps raw codes."))
            }
        }
        if item.supportsPairs {
            Picker(L("Sample order"), selection: Binding(get: { desk.sdPreviewPairs }, set: {
                desk.openSD200(page:desk.sdPage,previewPairs:$0)
            })) {
                Text(desk.sdEstimatedMV ? L("Four columns"):L("Raw columns")).tag(false)
                Text(L("Interleave preview")).tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            if desk.sdPreviewPairs {
                Text(L("First sample of reference group · {0}",item.pretriggerGroups*2)).font(mono(11))
                if desk.sdEstimatedMV {
                    DeskHint(L("Pair01 alternates L0 and L1. Pair23 alternates L2 and L3. Sample order and timing are unverified."))
                } else {
                    DeskHint(L("Pair01 alternates L0 and L1. Pair23 alternates L2 and L3. Both show ADC codes. Timing and BNC mapping are unverified."))
                }
            }
        }
        if item.supportsNominalClock {
            Toggle(L("Nominal time axis"), isOn: Binding(get: { desk.sdNominalClock }, set: {
                desk.openSD200(page:desk.sdPage,nominalClock:$0)
            }))
            fineTiming(item)
            if desk.sdNominalClock && !desk.sdTDCOrigin {
                let first=desk.frame.metadata.details["timeOrigin"]=="firstRetainedGroup"
                DeskHint(first ? L("Time zero is the first retained group. Timing uses the programmed divider and is uncalibrated.")
                               : L("Time zero is the start of the reference group. No delay correction or clock calibration is applied."))
            }
        }
        if desk.sdStepView {
            Button(L("Back to reference page")) {desk.openSD200(page:item.focus)}.disabled(desk.locked)
        } else if item.pages > 1 {
            if let file=item.streamFile {
                SD200StreamMap(file.overview,page:desk.sdPage,
                               scales:desk.sdEstimatedMV ? item.streamLevels?.scales:nil) { page in
                    desk.openSD200(page:page)
                }.id(file.report.card+file.report.sha256).disabled(desk.locked)
            }
            HStack {
                Button { desk.openSD200(page: desk.sdPage - 1) } label: { Image(systemName: "chevron.left") }
                    .disabled(desk.sdPage == 1).help(L("Previous page"))
                Text(L("Page {0} / {1}", desk.sdPage, item.pages)).font(mono(11))
                Button { desk.openSD200(page: desk.sdPage + 1) } label: { Image(systemName: "chevron.right") }
                    .disabled(desk.sdPage == item.pages).help(L("Next page"))
                Spacer()
                if item.focus>1 {
                    Button(L("Reference")) { desk.openSD200(page: item.focus) }
                }
            }
            Slider(value: Binding(get: { Double(desk.sdPage) }, set: { value in
                let number = Int(value.rounded())
                if number != desk.sdPage { desk.openSD200(page: number) }
            }), in: 1...Double(item.pages), step: 1)
        }
        if ["fixture","simulation"].contains(desk.frame.metadata.origin) {
            Text(L("Test fixture · offline only")).foregroundStyle(DeskColor.amber)
        }
        if case .burst(let file,let i) = item, file.records.indices.contains(i) {
            let input=file.source.trigger.input, delta=file.report.deltas[i]
            let codes=Double(delta[2*input]+delta[2*input+1])/8192
            let title=file.source.trigger.description(file.source.card)
            Text(title).foregroundStyle(DeskColor.accent)
            Text(L("Record {0} of {1} · one arm",i+1,file.records.count)).font(mono(11))
            let codesPair=file.source.receipt[3]
            Text(L("Comparator DACs · low {0} · high {1}",Int(codesPair&65535),Int((codesPair>>16)&65535))).font(mono(11))
            Text(L("Full rate · reference group {0} · ÷1",PXIeDepthPre)).font(mono(11))
            Text(L("Step · {0} codes",codes.formatted(.number.precision(.fractionLength(2)))))
                .font(mono(11))
            if let timeline=SD200EdgeTimeline(file:file) {
                SD200TimelineView(timeline:timeline)
            }
            if let readout=file.edges[i] {
                SD200FullReadout(value:readout)
                SD200OffsetEstimate(scale:readout.scale,delta:codes)
            }
            if let ranges=BurstRanges(file) {
                SD200BurstRangesView(ranges:ranges)
            }
            SD200DelayHint(value:item.edgeTiming,divisor:1)
            Text(L("Record table · {0}",String(file.source.front.tableSHA256.prefix(12))))
                .font(mono(10)).foregroundStyle(.secondary).textSelection(.enabled)
            DeskHint(L("Internal offset step with the inputs disconnected."))
        }
        if case .fast(let file,let i) = item, file.records.indices.contains(i) {
            let input=file.source.input, delta=file.report.deltas[i]
            let codes=Double(delta[2*input]+delta[2*input+1])/8192
            let title=file.source.trigger.description(file.source.card)
            Text(file.source.round.map { L("Round {0} of {1} · {2}",$0.number,PXIeFullPasses,title) } ?? title)
                .foregroundStyle(DeskColor.accent)
            Text(L("Full rate · reference group {0} · ÷1",PXIeDepthPre)).font(mono(11))
            Text(L("Step · {0} codes",codes.formatted(.number.precision(.fractionLength(2)))))
                .font(mono(11))
            if let timeline=SD200EdgeTimeline(file:file) {
                SD200TimelineView(timeline:timeline)
            }
            if let readout=file.edges[i] {
                SD200FullReadout(value:readout)
                SD200OffsetEstimate(scale:readout.scale,delta:codes)
            }
            SD200DelayHint(value:item.edgeTiming,divisor:1)
            Text(L("Record table · {0}",String(file.source.edge.tableSHA256.prefix(12))))
                .font(mono(10)).foregroundStyle(.secondary).textSelection(.enabled)
            DeskHint(L("Internal offset step with the inputs disconnected."))
        }
        if case .edge(let file,let i) = item, file.windows.indices.contains(i) {
            let window = file.windows[i]
            let input = file.capture.input
            let delta = (window.steps[input]+window.steps[input+2])/2
            Text(file.capture.trigger.description(file.capture.card))
                .foregroundStyle(DeskColor.accent)
            Text(L("Reference group 1024 · ÷1250")).font(mono(11))
            Text(L("Step · {0} codes",delta.formatted(.number.precision(.fractionLength(2)))))
                .font(mono(11))
            Text(L("Table prediction · {0} codes",window.expectedStep.formatted(.number.precision(.fractionLength(2)))))
                .font(mono(11))
            let half=window.halfStepGroups.map { $0.map(String.init) ?? "—" }.joined(separator:" / ")
            Text(L("Half-step − reference · {0} groups",half)).font(mono(11))
            let lanes=file.steps[i].lanes
            let widths = lanes.map { $0.transitionGroups?.formatted(.number.precision(.fractionLength(1))) ?? "—" }
                .joined(separator:" / ")
            let crossings = lanes.map { lane in
                let position=lane.levelGroups?.formatted(.number.precision(.fractionLength(2))) ?? "—"
                return ScopeFrame.laneNames[lane.column]+" "+position
            }.joined(separator:" / ")
            Text(L("Threshold − reference · {0} groups",crossings)).font(mono(11))
            Text(L("Internal step · 10–90% · {0} groups",widths)).font(mono(11))
            Text(L("TDC · phase {0} · code {1} → {2}",window.phase,window.tdcCode,window.tdcClamped))
                .font(mono(11))
            SD200OffsetEstimate(scale:window.scale,delta:delta)
            SD200DelayHint(value:item.edgeTiming,divisor:1250)
            Text(L("Record table · {0}",String(file.capture.edge.tableSHA256.prefix(12))))
                .font(mono(10)).foregroundStyle(.secondary).textSelection(.enabled)
            DeskHint(L("Internal offset step. No external signal. The four traces show raw DMA columns."))
            DeskHint(L("The threshold marker uses four-group means and the card table. A dash indicates no stable crossing. The hardware reference stays fixed."))
        }
        if case .duo(let pair,_,_,_,_)=item {
            let t=pair.index.timing
            Text(L("Requested duration · {0} s · ÷{1}",pair.index.duration,pair.index.divisor)).font(mono(11))
            Text(L("Writer overlap {0} µs · minimum DMA gap {1} µs",t.overlapUS,t.minIdleUS)).font(mono(11))
            if let choice=pair.a.report.sharedSetpoint {
                Text(L("Analog start · {0}{1} · {2} · {3} mV","A",choice.input,
                       choice.rising ? "↑":"↓",SenseChoice.millivolts(choice.levelUV))).font(mono(11))
                if let proof=pair.a.report.sharedStart,proof.stepped {
                    Text(L("Internal step on A · preload {0} µs · selected input moved {1} µs after arm",proof.primeUS,proof.otherUS))
                        .font(mono(11)).textSelection(.enabled)
                    DeskHint(L("The first {0} groups on A may include settling. Both cards show raw codes. The threshold estimates apply to the comparator only.",pair.a.report.settlingGroups))
                }
                DeskHint(L("A routed its comparator to B on PXI_Trig0. Each card keeps its own sample origin. Sample phase is unverified."))
                if let levels=item.streamStart {
                    Text(L("From table · trigger {0} mV · rearm {1} mV",
                           String(format:"%.3f",levels.activeMV),String(format:"%.3f",levels.rearmMV)))
                        .font(mono(11)).textSelection(.enabled)
                }
            } else if t.triggerShared {
                Text(L("A + B · one start on PXI_Trig0")).foregroundStyle(DeskColor.accent)
                DeskHint(L("Both write cursors advanced after the pulse. Each card keeps its own sample origin. Sample phase is unverified."))
            } else {
                DeskHint(L("Separate time origins. The two boards share PXI_Clk10. Trigger and phase alignment are unverified."))
            }
            SD200DuoClock(pair:pair).id(pair.index.reportSHA256)
        }
        if let file=item.streamFile {
            if let waits=file.report.stats.seekWaits {
                Text(L("{0} · DMA seek waits · {1}",file.report.card,waits.count)).font(mono(11))
                Text(L("First window {0} · last {1} · peak polls {2}",waits.firstWindow,waits.lastWindow,waits.maxPolls))
                    .font(mono(11)).textSelection(.enabled)
                DeskHint(L("After 0x53 the driver required two new ready readings before transfer."))
            }
            if let step=file.report.stimulus {
                Text(L("Analog start · {0}{1} · {2} · {3} mV",file.report.card,step.channel,
                       step.rising ? "↑":"↓",step.levelText)).font(mono(11))
                if step.hysteresisPercent>0,let key=step.waitPreset,
                   let spans=TomicFrontPreset(encoded:UInt64(key),api:UInt64(PXIeStampAPI)) {
                    let mv=Double(spans.range(step.channel)*step.hysteresisPercent)/100
                    Text(L("Hysteresis request · {0} mV",mv.formatted())).font(mono(11))
                }
                let cursors=step.raw.suffix(3).map(String.init).joined(separator:" → ")
                if step.passive {
                    Text(L("Input edge · write cursor {0} B",cursors)).font(mono(10)).textSelection(.enabled)
                    if let levels=item.streamStart {
                        SD200SenseLevels(low:levels.comparator.lowMV,high:levels.comparator.highMV,rising:step.rising)
                        Text(L("Table spacing · {0} mV",String(format:"%.3f",levels.spacingMV))).font(mono(11))
                        DeskHint(L("The table estimates the two comparator levels. The first recorded group does not locate the crossing."))
                    }
                    if item.streamLevels == nil {
                        DeskHint(L("No bias step. Four raw ADC columns. Channel layout, voltage and timebase are unverified."))
                    }
                } else {
                    Text(L("Write cursor after selected step · {0} B",cursors)).font(mono(10)).textSelection(.enabled)
                    DeskHint(L("First {0} groups include bias settling. All four columns show raw ADC codes. No time or voltage calibration.",file.report.settlingGroups))
                }
            } else if file.report.checkedInputClock {
                Text(L("Verified dual-input clock · {0} s · ÷{1} · L0/L2 and L1/L3",file.report.seconds,file.report.divisor))
                    .font(mono(11)).textSelection(.enabled)
            } else if !file.report.hasPairedColumns && file.report.sharedStart?.stepped != true {
                DeskHint(L("Input mapping is unverified at this rate. Only raw codes are available."))
            }
            if case .duo(let pair,_,let estimates,_,_)=item {
                SD200StreamReadout(value:pair.a.levels,scaled:estimates?.first)
                SD200ProbeReadout(file:pair.a).id(pair.a.url.path+pair.a.report.sha256)
                SD200StreamReadout(value:pair.b.levels,scaled:estimates?.last)
                SD200ProbeReadout(file:pair.b).id(pair.b.url.path+pair.b.report.sha256)
            } else {
                SD200StreamReadout(value:file.levels,scaled:item.streamLevels)
                SD200ProbeReadout(file:file).id(file.url.path+file.report.sha256)
                if StreamResponse.eligible(file.report,ord:file.report.round) {
                    SD200StreamResponseView(file:file).id("response:"+file.url.path+file.report.sha256).disabled(desk.locked)
                }
            }
            if let front=file.report.front {
                if front.split {
                    Text(L("Fixed front end · {0} Vpp",
                           TomicProfile.spanV(front.rangesMV[0])+" / "+TomicProfile.spanV(front.rangesMV[1])))
                        .foregroundStyle(DeskColor.accent)
                } else if front.loadMask==0 {
                    Text(L("Fixed front end · 1 MΩ · {0} Vpp · {1} MHz",TomicProfile.spanV(front.rangeMV),front.bandMHz))
                        .foregroundStyle(DeskColor.accent)
                } else {
                    Text(L("Fixed front end · {0} Vpp",TomicProfile.spanV(front.rangeMV)))
                        .foregroundStyle(DeskColor.accent)
                }
                if let steps=front.steps(version:file.report.probeVersion) {
                    ForEach(0..<2,id:\.self) { i in
                        if front.loadMask != 0 || front.split {
                            let ohms=front.impedanceOhms[i]==50 ? "50 Ω":"1 MΩ"
                            let label=L("Input {0} · {1} · {2} · {3} MHz",i,ohms,front.coupling[i],front.bandwidthMHz[i])
                            Text(label+" · "+TomicProfile.spanV(front.rangesMV[i])+" Vpp")
                                .font(mono(11))
                        }
                        let mv=Double(steps[i]*front.rangesMV[i])/32
                        let label=L("Input {0} · {1} · {2} mV",i,front.coupling[i],mv.formatted(.number.precision(.fractionLength(0...5))))
                        Text(label+" · DAC "+String(front.fields["RingFrontOffset"+String(i),default:0]))
                            .font(mono(11))
                    }
                }
                if item.streamLevels != nil {
                    DeskHint(L("Stream scale checked against the saved front end, trim and calibration table."))
                    DeskHint(L("Internal input 0 · L0/L2 · input 1 · L1/L3"))
                } else if file.report.hasPairedColumns {
                    DeskHint(L("Raw codes only. Keep the matching front-end JSON next to each stream to enable mV estimates."))
                }
                Text(front.tableSHA256).font(mono(10)).textSelection(.enabled)
            }
            Text(L("{0} DMA windows · ÷{1}", file.report.frames, file.report.divisor)).font(mono(11))
            SD200TransferTiming(value:file.budget,hostBytesPerSecond:file.report.hostBytesPerSecond)
            if file.report.origin != "fixture", let fit=file.clock.fit {
                Text(L("Write cursor · {0} groups/s",fit.groupsPerSecond.formatted(.number.precision(.fractionLength(1)))))
                    .font(mono(11)).textSelection(.enabled)
                Text(L("Relative to Mac · {0} ppm",fit.relativePPM.formatted(.number.precision(.fractionLength(2)).sign(strategy:.always()))))
                    .font(mono(11)).textSelection(.enabled)
                DeskHint(L("A fit to driver counter reads. This comparison does not adjust the time axis."))
            }
            if file.report.stoppedEarly { DeskHint(L("Stopped at a complete window boundary.")) }
        }
    }
}

private struct SD200TransferTiming:View {
    let value:RingBudget
    let hostBytesPerSecond:Int?
    func rate(_ bytes:Int)->String { (Double(bytes)/1e6).formatted(.number.precision(.fractionLength(3))) }
    var body:some View {
        DisclosureGroup(L("Transfer timing · {0}",value.card)) {
            VStack(alignment:.leading,spacing:5) {
                if ["fixture","simulation"].contains(value.origin) {DeskHint(L("Simulated timing only."))}
                if let actual=value.payloadBytesPerSecond,let d=value.blockInterval {
                    Text(L("Retained {0} · nominal {1} MB/s",rate(actual),rate(value.nominalBytesPerSecond)))
                    if let hostBytesPerSecond {
                        Text(L("Mac · {0} MB/s",rate(hostBytesPerSecond)))
                            .help(L("Average payload rate on this card since the first DMA arrived in Mac memory."))
                    }
                    Text(L("Block interval · median {0} · p95 {1} µs",d.medianUS,d.p95US))
                    DeskHint(L("Excludes the first block and duplicate bytes. Includes pacing and other card activity."))
                }
                Text(L("Read window · median {0} · p95 {1} µs",value.fetch.medianUS,value.fetch.p95US))
                Text(L("Bus master · median {0} · p95 {1} µs",value.master.medianUS,value.master.p95US))
                Text(L("Cursor lead · {0} → {1} B",value.firstLeadBytes,value.lastLeadBytes))
                Text(L("Time left at last read · {0} ms",Double(value.remainingUS)/1000))
                if let missed=value.projections.first(where:{$0.remainingUS<=0}) {
                    Text(L("At this pace the {0} s profile would exceed its deadline by about {1} ms.",
                           missed.seconds,(-missed.remainingUS+999)/1000))
                        .foregroundStyle(.orange)
                    DeskHint(L("Estimate only. Longer runs have not been tested here."))
                }
            }.font(mono(11)).textSelection(.enabled)
        }
    }
}

#if PXIE_NATIVE_DESK
private struct SD200AnalogShortcut: View {
    @ObservedObject var desk: DeskModel
    let target: SD200Target
    private var a:SD200FrontSelection { desk.devices.a }
    private var b:SD200FrontSelection { desk.devices.b }

    var body: some View {
        DisclosureGroup(target.cold ? L("Prepare both cards and all four inputs"):L("Prepare both analog front ends")) {
            VStack(alignment:.leading,spacing:6) {
                if target.cold {
                    DeskHint(L("First initialize both cards and check DMA. Continue only after a fresh connection check."))
                }
                DeskHint(L("Use only for disconnected analog tests. Reads both tables, applies ADC trims and runs seven front-end checks per card. Then choose a capture mode that uses these settings."))
                SD200FrontPickers(name:"A",value:$desk.devices.a,allowSplit:target.version>=154)
                Divider()
                SD200FrontPickers(name:"B",value:$desk.devices.b,allowSplit:target.version>=154)
                if a.independent || b.independent {
                    DeskHint(L("Check both cards at 1 MΩ DC. Each input keeps its own range and filter. A can also trigger both cards on two hardware edges."))
                } else {
                    DeskHint(L("Full bypasses the low-pass filter. After preparation, select 50 Ω for up to 500 MHz or 1 MΩ for up to 300 MHz. Probe bandwidth may be lower."))
                }
                if let start=desk.setupPlan(target) {
                    Button(start.startsCold ? L("Run seven preparation steps"):L("Run six preparation steps")) {
                        desk.prepareSD200Analog(start)
                    }
                        .disabled(desk.locked || !desk.sdDisconnected)
                }
                DeskHint(L("Preparation stops before arming the trigger."))
            }
        }
    }

}
#endif

private struct SD200LocalWaits:View {
    let slots:[Int]
    var body:some View {
        if !slots.isEmpty {
            Text(L("Extra state check after records · {0}",slots.map(String.init).joined(separator:", ")))
                .font(.caption.monospacedDigit()).textSelection(.enabled)
            DeskHint(L("State 14 added a wait. Only confirmed reference events count as records."))
        }
    }
}

private struct SD200BurstRangesView:View {
    let ranges:BurstRanges

    func number(_ x:Double) -> String {
        x.formatted(.number.precision(.fractionLength(3)))
    }

    @ViewBuilder func row(_ title:String, _ span:BurstRanges.Span) -> some View {
        VStack(alignment:.leading,spacing:2) {
            Text(L("{0} · {1}/{2} records",title,span.valid,ranges.records)).foregroundStyle(.secondary)
            if let lo=span.minimum,let hi=span.maximum,let spread=span.spread {
                Text(L("{0} at #{1} to {2} at #{3}",number(lo.value),lo.record,number(hi.value),hi.record))
                Text(L("Spread · {0}",number(spread)))
            } else {
                Text(L("Fewer than two valid readings")).foregroundStyle(DeskColor.amber)
            }
            if !span.missing.isEmpty {
                Text(L("Unavailable in {0}",span.missing.map{"#"+String($0)}.joined(separator:", ")))
                    .foregroundStyle(DeskColor.amber)
            }
        }
    }

    var body:some View {
        DisclosureGroup(L("Compare all {0} internal steps",ranges.records)) {
            VStack(alignment:.leading,spacing:7) {
                if let front=ranges.frontSetting {
                    Text(L("Front end · {0} Vpp · {1} MHz · 1 MΩ DC",TomicProfile.spanV(front.rangeMV),front.bandwidthMHz))
                    Text(L("From table · trigger {0} mV · rearm {1} mV",number(front.triggerMV),number(front.rearmMV)))
                    if front.equivalentRequestsMV.count>1 {
                        DeskHint(L("Same comparator DACs for these requests in mV · {0}",
                                   front.equivalentRequestsMV.map(String.init).joined(separator:", ")))
                    }
                }
                if let paired=ranges.paired {
                    Text(L("A{0} supplies the steps. B receives digital references.",ranges.input))
                    Text(L("Largest interval difference · {0} ticks",String(paired.maximumIntervalDifferenceTicks)))
                    Text(L("B table · {0}",String(paired.listenerTableSHA256.prefix(12))))
                    DeskHint(L("The six intervals use one counter per card. Matching intervals do not establish sample alignment."))
                }
                ForEach(ranges.columns,id:\.column) { value in
                    Divider()
                    Text(L("ADC column {0}",value.column)).foregroundStyle(DeskColor.accent)
                    row(L("Step equivalent · mV"),value.equivalentMV)
                    row(L("Measured − predicted · codes"),value.residualCodes)
                    row(L("Threshold − reference · groups"),value.thresholdMinusReference)
                    row(L("Half step − reference · groups"),value.halfStepMinusReference)
                    row(L("Transition length · groups"),value.transitionGroups)
                }
                Divider()
                row(L("Threshold · column {0} − {1} · groups",ranges.columns[1].column,ranges.columns[0].column),
                    ranges.secondMinusFirstThresholdGroups)
                DeskHint(L("Each record keeps its hardware reference. Crossings use {0}-group averages. The difference uses both columns from the same record.",ranges.blockGroups))
                DeskHint(L("Only changes in the internal step use the table scale. The group counts do not calibrate timing or jitter."))
            }.font(mono(11)).textSelection(.enabled)
        }
    }
}

private struct SD200OffsetEstimate: View {
    let scale:TomicStepScale
    let delta:Double
    private func number(_ value:Double,_ digits:Int=3) -> String {
        value.formatted(.number.precision(.fractionLength(digits)))
    }
    var body: some View {
        if let measured=scale.equivalentMV(deltaCodes:delta) {
            DisclosureGroup(L("Internal step · {0} mV equivalent",number(measured))) {
                VStack(alignment:.leading,spacing:4) {
                    Text(L("Table scale · {0} mV/code",number(scale.mvPerCode,6)))
                    Text(L("Expected offset step · {0} mV",number(scale.predictedMV)))
                    Text(L("Difference · {0} codes",number(delta-scale.predictedCodes)))
                    Text(L("Low threshold · {0} mV · DAC {1}",number(scale.lowMV),String(scale.lowDAC)))
                    Text(L("High threshold · {0} mV · DAC {1}",number(scale.highMV),String(scale.highDAC)))
                    DeskHint(L("The two responding columns are averaged. The table estimates only the change from the internal offset step. The traces stay in ADC codes."))
                }.font(mono(11)).textSelection(.enabled)
            }
        }
    }
}

private struct SD200StreamResponseView:View {
    let file:RingFile
    @State private var selected=[Int:URL]()
    @State private var request:UUID?
    @State private var value:StreamResponse?
    @State private var failed=false
    @State private var copied:Bool?

    private var current:Int {file.report.round}
    private var rounds:ClosedRange<Int> {StreamResponse.rounds(file.report)}
    private func path(_ n:Int)->URL? {n==current ? file.url:selected[n]}
    private var urls:[URL] {rounds.compactMap(path)}
    private var inBundle:Bool {
        StreamResponse.folderNames(current).contains(file.url.deletingLastPathComponent().lastPathComponent)
    }

    private func clear() {
        failed=false
        value=nil
        copied=nil
    }

    private func bundled() {
        clear()
        for n in rounds where n != current {
            selected[n]=StreamResponse.sibling(file.url,ordinal:current,other:n)
        }
    }

    @MainActor private func choose(_ n:Int) {
        guard n != current,request==nil else {return}
        let panel=NSOpenPanel()
        panel.title=L("Choose recording for round {0}",n)
        panel.directoryURL=(path(n) ?? file.url).deletingLastPathComponent().deletingLastPathComponent()
        panel.allowedContentTypes=[UTType(filenameExtension:"pxstream") ?? .data]
        panel.allowsMultipleSelection=false
        if panel.runModal() == .OK,let url=panel.url {
            clear()
            selected[n]=url
        }
    }

    @MainActor private func compare() async {
        guard let active=request,urls.count==4 else {return}
        let job=Task.detached(priority:.utility) { [urls,anchor=file.report] in
            try StreamResponse(urls,anchor:anchor)
        }
        let result=await withTaskCancellationHandler {
            await job.result
        } onCancel: { job.cancel() }
        guard !Task.isCancelled,request==active else {return}
        switch result {
        case .success(let v): value=v
        case .failure: failed=true
        }
        request=nil
    }

    private func num(_ v:Double)->String {
        v.formatted(.number.precision(.fractionLength(3)).sign(strategy:.always()))
    }

    private func readout(_ v:StreamResponse)->some View {
        VStack(alignment:.leading,spacing:7) {
            Text(v.consistent ? L("Two columns per input"):L("Two inputs not established"))
                .foregroundStyle(v.consistent ? DeskColor.accent:DeskColor.amber)
            Text(L("Expected change · {0} / {1} codes",num(v.predictedDeltaCodes[0]),num(v.predictedDeltaCodes[1])))
            ForEach(v.lanes,id:\.column) { lane in
                VStack(alignment:.leading,spacing:2) {
                    if let n=lane.internalInput {
                        Text(L("L{0} follows input {1}",lane.column,n))
                            .foregroundStyle(DeskColor.trace("L"+String(lane.column)))
                    } else { Text(L("L{0} · inconclusive",lane.column)).foregroundStyle(DeskColor.amber) }
                    Text(L("Input steps · {0} / {1} codes",num(lane.deltaCodes[0]),num(lane.deltaCodes[1])))
                    Text(L("Zero drift {0} codes · {1} rail hits",num(lane.baselineDriftCodes),lane.railHits))
                }.textSelection(.enabled)
            }
            DeskHint(L("Only the internal paths are compared. Jack assignment, sample order and voltage accuracy are unverified. Scaling is unchanged."))
            Button(L("Copy input response CSV")) {
                let board=NSPasteboard.general
                board.clearContents()
                copied=board.setString(v.csv(),forType:.string)
            }
            if let copied { DeskHint(copied ? L("Input response CSV copied."):L("Couldn’t copy input response CSV.")) }
        }.font(mono(11))
    }

    var body:some View {
        DisclosureGroup(L("Which input moved each column?")) {
            VStack(alignment:.leading,spacing:6) {
                DeskHint(L("Use four recordings from this card and driver session. Start at zero, move input 0 alone, move input 1 alone, then return both to zero. Keep the front-end JSON beside each file."))
                if inBundle { Button(L("Use neighboring round folders")) {bundled()}.disabled(request != nil) }
                ForEach(rounds,id:\.self) { n in
                    VStack(alignment:.leading,spacing:1) {
                        if n==current {Text(L("Round {0} · open",n))}
                        else {
                            Button(path(n)==nil ? L("Round {0} · choose…",n):L("Round {0} · change…",n)) {choose(n)}
                                .disabled(request != nil)
                        }
                        if let url=path(n) {
                            Text(url.deletingLastPathComponent().lastPathComponent+"/"+url.lastPathComponent)
                                .font(.caption2).lineLimit(1).truncationMode(.middle)
                                .foregroundStyle(.secondary).help(url.path)
                        }
                    }
                }
                if request != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(L("Reading four recordings…")).font(.caption)
                    }
                    Button(L("Stop analysis")) {request=nil}
                } else {
                    Button(L("Compare four recordings")) {clear();request=UUID()}
                        .disabled(urls.count != 4)
                }
                if failed {DeskHint(L("Check the card, round order, settings, and front-end files. The four recordings could not be verified."))}
                if let value {readout(value)}
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.task(id:request) {await compare()}.onDisappear {request=nil}
    }
}

private struct SD200DuoClock:View {
    let pair:DuoRecording
    @State private var comparison:DuoClock?
    @State private var failed=false

    private func num(_ x:Double,_ signed:Bool=false)->String {
        if signed {return x.formatted(.number.precision(.fractionLength(3)).sign(strategy:.always()))}
        return x.formatted(.number.precision(.fractionLength(3)))
    }

    private func rate(_ label:String,_ f:DuoClock.Fit)->some View {
        VStack(alignment:.leading,spacing:2) {
            Text(L("{0} · {1} reads · {2} groups/s",label,f.observations,num(f.groupsPerSecond)))
            Text(L("Max residual {0} groups · longest read {1} µs",num(f.maxResidualGroups),f.maxReadUS))
                .foregroundStyle(.secondary)
        }
    }

    var body:some View {
        DisclosureGroup(L("Two-card cursor rates")) {
            VStack(alignment:.leading,spacing:6) {
                if let v=comparison?.comparison {
                    Group {
                        Text(L("Overlapping reads · {0} µs",v.commonEndUS-v.commonBeginUS))
                        Text(L("B relative to A · {0} ppm",num(v.bOverAPPM,true))).foregroundStyle(DeskColor.accent)
                        Text(L("Endpoints only · {0} ppm",num(v.endpointBOverAPPM,true)))
                        Text(L("Fitted B − A · {0} groups",num(v.fittedDifferenceGroups,true)))
                        Text(L("From cursor order · {0} to {1} groups",num(v.lowerDifferenceGroups),num(v.upperDifferenceGroups)))
                        rate("A",v.a)
                        rate("B",v.b)
                    }.font(mono(11)).textSelection(.enabled)
                    DeskHint(L("Positive values mean B advances faster. The interval uses cursor order alone. These estimates cannot align samples or measure a trigger delay."))
                } else if failed {
                    DeskHint(L("Couldn’t compare the two cursor histories."))
                } else if comparison != nil {
                    DeskHint(L("Fewer than eight complete reads per card in the common interval."))
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }.task {
            do { comparison=try DuoClock(pair) } catch { failed=true }
        }
    }
}

/// The stream was already validated when the desk opened it. Scan on
/// demand, outside the UI actor. A different recording gets a new task.
private struct SD200ProbeReadout:View {
    let file:RingFile
    @State private var scan:UUID?
    @State private var measurement:DeskProbeMeasurement?
    @State private var expanded=false
    @State private var failed=false
    @State private var copied:Bool?


    private func number(_ v:Double)->String {
        v.formatted(.number.precision(.fractionLength(3)))
    }

    @MainActor private func analyze() async {
        guard let current=scan else {return}
        let worker=Task.detached(priority:.utility) { [file] in try DeskProbeMeasurement(file) }
        let result=await withTaskCancellationHandler {
            await worker.result
        } onCancel: {
            worker.cancel()
        }
        guard !Task.isCancelled,scan==current else {return}
        switch result {
        case .success(let value): measurement=value
        case .failure: failed=true
        }
        scan=nil
    }

    private func column(_ lane:StreamProbe.Lane)->some View {
        VStack(alignment:.leading,spacing:3) {
            Text(L("L{0} · {1} complete cycles",lane.lane,lane.completeCycles))
                .foregroundStyle(DeskColor.trace("L"+String(lane.lane)))
            if let hz=lane.nominalHz,let duty=lane.dutyFraction,let mean=lane.meanPeriodGroups {
                Text(L("Nominal {0} Hz · duty {1}%",number(hz),number(100*duty)))
                Text(L("Mean period {0} groups",number(mean)))
            }
            Text(L("Quartiles {0} / {1} codes · {2} at rails",
                   lane.lowQuartileCode,lane.highQuartileCode,lane.railSamples))
            if lane.candidate {
                Text(L("Matches 1 kHz")).foregroundStyle(DeskColor.accent)
            } else {
                ForEach(lane.reasons,id:\.rawValue) { reason in
                    Text(reason.deskExplanation).foregroundStyle(reason == .clipping ? DeskColor.amber:Color.secondary)
                }
            }
        }.font(mono(11)).textSelection(.enabled)
    }

    var body:some View {
        DisclosureGroup(L("1 kHz square wave · {0}",file.report.card),isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:7) {
                DeskHint(L("Scan the recorded ADC columns using nominal time. This does not enable PFI or verify the source, timebase, or input mapping."))
                if let measurement {
                    let report=measurement.report
                    if let trace=measurement.trace {
                        DeskProbePlot(trace:trace)
                        let hits=trace.matched.map{"L"+String($0)}.joined(separator:" · ")
                        DeskHint(hits.isEmpty ? L("No ADC column followed the output gate"):
                            L("Quiet before and after · matched {0}",hits))
                        DeskHint(L("The table and CSV cover 50 ms inside the burst. Both quiet windows are 50 ms."))
                    }
                    ForEach(report.lanes,id:\.lane) { lane in column(lane) }
                    Button(L("Copy square wave CSV")) {
                        let board=NSPasteboard.general
                        board.clearContents()
                        copied=board.setString(report.csv(card:file.report.card),forType:.string)
                    }
                    if let copied {
                        DeskHint(copied ? L("Square wave CSV copied."):L("Couldn’t copy square wave CSV."))
                    }
                } else if failed {
                    DeskHint(L("Couldn’t verify the recording. Reopen it before measuring again."))
                } else if scan != nil {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(L("Checking the recording…")).font(.caption)
                    }
                    Button(L("Stop analysis")) {scan=nil}
                } else {
                    Button(L("Check recorded waveform")) {scan=UUID()}
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
        .onAppear {
            guard file.report.front?.pfi1 != nil,measurement==nil,scan==nil,!failed else {return}
            expanded=true
            scan=UUID()
        }
        .task(id:scan) {await analyze()}
        .onDisappear {scan=nil}
    }
}

private struct SD200StreamReadout:View {
    let value:RingCodeLevels
    let scaled:StreamLevels?

    private func number(_ x:Double)->String {
        x.formatted(.number.precision(.fractionLength(3)))
    }

    var body:some View {
        DisclosureGroup(L("Stream statistics · {0} · all {1} groups",value.card,value.groups)) {
            VStack(alignment:.leading,spacing:8) {
                if let scaled {
                    let bands=scaled.bandwidthMHz?.map(String.init).joined(separator:" / ") ?? String(scaled.bandMHz)
                    let spans=scaled.rangesMV?.map(String.init).joined(separator:" / ") ?? String(scaled.rangeMV)
                    Text(L("Table estimates · {0} mVpp · {1} MHz",spans,bands))
                        .font(mono(11)).foregroundStyle(DeskColor.accent)
                    ForEach(scaled.lanes,id:\.column) { lane in
                        VStack(alignment:.leading,spacing:2) {
                            Text(L("L{0} · mean {1} · AC RMS {2} mV",lane.column,number(lane.meanMV),number(lane.acRMSMV)))
                            Text(L("RMS {0} · peak-to-peak {1} mV",number(lane.rmsMV),number(lane.peakToPeakMV)))
                                .foregroundStyle(.secondary)
                        }.font(mono(11)).textSelection(.enabled)
                    }
                }
                DeskHint(L("Raw ADC codes per column. Repeated DMA samples are counted once."))
                ForEach(value.lanes,id:\.column) { lane in
                    VStack(alignment:.leading,spacing:2) {
                        Text(L("L{0} · mean {1} · AC RMS {2}",lane.column,number(lane.mean),number(lane.acRMS)))
                            .foregroundStyle(DeskColor.trace("L"+String(lane.column)))
                        Text(L("RMS {0} · min {1} · max {2}",number(lane.rms),lane.minCode,lane.maxCode))
                        Text(L("At −512 / +511 · {0} / {1}",lane.atMinRail,lane.atMaxRail))
                            .foregroundStyle(lane.atMinRail+lane.atMaxRail>0 ? DeskColor.amber:Color.secondary)
                    }.font(mono(11)).textSelection(.enabled)
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

private struct SD200CenteredReadout:View {
    let value:CenteredLevels
    let index:Int
    var listener=false

    private func number(_ x:Double,_ digits:Int=3)->String {
        x.formatted(.number.precision(.fractionLength(digits)))
    }

    var body:some View {
        let c=value.comparator,slot=value.slots[index]
        DisclosureGroup(listener ? L("Receiver B · table estimates · record {0}",slot.record)
                                 : L("Table estimates · whole record {0}",slot.record)) {
            VStack(alignment:.leading,spacing:5) {
                DeskHint(L("Raw codes remain in the file. Internal input pairing and table voltages have not been checked at the BNC connectors."))
                if let c {
                    Text(L("Edge {0} mV · rearm {1} mV",number(c.activeMV),number(c.rearmMV)))
                        .foregroundStyle(DeskColor.accent)
                    if let request=c.requestedHysteresisMV {
                        Text(L("Hysteresis request {0} mV · calibrated spacing {1} mV",
                               number(request),number(c.highMV-c.lowMV)))
                    }
                }
                Text(L("{0} groups per column",value.groupsPerSlot))
                ForEach(value.scales.indices,id:\.self) { i in
                    let scale=value.scales[i]
                    Divider()
                    Text(L("Input {0} · {1} mV/code",i,number(scale.mvPerCode,6))).bold()
                    Text(L("Zero code {0} mV · offset DAC {1}",number(scale.zeroMV),scale.offsetDAC))
                    ForEach(scale.columns,id:\.self) { column in
                        let r=slot.lanes[column]
                        Text(L("L{0} · {1} to {2} codes",column,r.minCode,r.maxCode)).bold()
                        Text(L("Mean {0} · p-p {1} mV",number(r.meanMV),number(r.peakToPeakMV)))
                        Text(L("RMS {0} · AC RMS {1} mV",number(r.rmsMV),number(r.acRMSMV)))
                        if r.atMinRail+r.atMaxRail>0 {
                            Text(L("Rail samples · low {0} · high {1}",r.atMinRail,r.atMaxRail))
                                .foregroundStyle(.orange)
                        }
                        if let count=r.crossings {
                            if let distance=r.closestCrossingGroups {
                                Text(L("Crossings {0} · nearest {1} groups from reference",count,distance))
                            } else {
                                Text(L("No sampled crossing within ±{0} groups",value.searchRadius))
                            }
                        }
                    }
                }
                if listener {
                    DeskHint(L("B uses its own fixed offset and calibration table. A changes offset during capture. Both waveforms retain raw ADC units."))
                } else if c != nil {
                    DeskHint(L("Crossings use the sampled codes and both table thresholds. The FPGA reference is unchanged."))
                }
            }
            .font(mono(11)).textSelection(.enabled)
        }
    }
}

private struct SD200FullReadout: View {
    let value: FullEdgeReadout

    private func groups(_ values: [Double?]) -> String {
        values.map { v in
            v?.formatted(.number.precision(.fractionLength(1))) ?? "—"
        }.joined(separator:" / ")
    }

    var body: some View {
        Text(L("Table prediction · {0} codes", value.expectedCodes.formatted(.number.precision(.fractionLength(2)))))
            .font(mono(11))
        DisclosureGroup(L("Crossings relative to reference")) {
            VStack(alignment:.leading, spacing:4) {
                Text(L("ADC columns {0} and {1}",value.lanes[0].column,value.lanes[1].column))
                Text(L("Half-step − reference · {0} groups", groups(value.lanes.map { $0.halfGroups })))
                Text(L("Threshold − reference · {0} groups", groups(value.lanes.map { $0.levelGroups })))
                Text(L("Internal step · 10–90% · {0} groups",groups(value.lanes.map { $0.transitionGroups })))
                Text(L("Predicted threshold · {0} codes",value.activeCode.formatted(.number.precision(.fractionLength(2)))))
                DeskHint(L("Estimated from 16-group averages. Ambiguous crossings are blank. No time correction is applied."))
            }.font(mono(11)).textSelection(.enabled)
        }
    }
}

private struct SD200TrimReadback: View {
    let report:TomicTrimReport
    var body: some View {
        DisclosureGroup(L("ADC {0} · before → active",report.card)) {
            DeskHint(L("Offset · gain · phase in ADC codes. All readbacks match the table."))
            ForEach(0..<4,id:\.self) { j in
                if let old=report.value(.before,j), let new=report.value(.active,j) {
                    LabeledContent(L("ADC {0}",j)) {
                        VStack(alignment:.trailing) {
                            Text(L("{0} · {1} · {2}",old.offset,old.gain,old.phase)).foregroundStyle(.secondary)
                            Text(L("→ {0} · {1} · {2}",new.offset,new.gain,new.phase))
                        }.font(mono(11)).textSelection(.enabled)
                    }
                }
            }
            DeskHint(L("This checks chip settings. The input voltage and bandwidth still need reference measurements."))
        }
    }
}

extension TomicPosition {
    fileprivate func inputName(_ input:Int)->String {
        let z=impedanceOhms[input]==50 ? "50 Ω":"1 MΩ"
        return "\(input) · \(z) · \(coupling[input])"
    }
    func summary(_ input:Int,qualifiedMHz:Int)->String {
        let z=impedanceOhms[input]==50 ? "50 Ω":"1 MΩ"
        return L("Input {0} · {1} · {2} · {3} MHz",input,z,coupling[input],bandwidthMHz(qualifiedMHz)[input])
    }
}

private extension TomicProfile {
    var spanLabels:String {
        let a=TomicProfile.spanV(range(0)),b=TomicProfile.spanV(range(1))
        return a==b ? a:"0 · "+a+" Vpp / 1 · "+b
    }
}

private struct SD200DuoStep:View {
    let target:SD200Target
    let profile:TomicProfile
    let enabled:Bool
    let capture:(SD200Plan)->Void
    @State private var input=0
    @State private var rising=true
    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            DeskHint(L("Disconnect all leads and reserve PXI_Trig0. A shifts both offsets, restores the other input first, then the selected input. B only listens."))
            Picker(L("Hardware trigger input"),selection:$input) {
                Text(verbatim:"A0").tag(0)
                Text(verbatim:"A1").tag(1)
            }.pickerStyle(.segmented)
            Picker(L("Analog edge"),selection:$rising) {
                Text(L("Rising")+" · −40 mV").tag(true)
                Text(L("Falling")+" · +40 mV").tag(false)
            }.pickerStyle(.segmented)
            if let step=DuoStep(input:input,rising:rising),let (_,bounds)=profile.sharedPlan(step.key) {
                SD200SenseLevels(low:1000*bounds.lowV,high:1000*bounds.highV,rising:rising)
                DeskHint(L("Raw codes only. A quiet test saves a stop report without waveform DMA."))
                let plan=SD200Plan(target:target,action:.duo,duoSeconds:20,duoStart:true,duoStep:step)
                Button(plan.title) {capture(plan)}.disabled(!enabled)
            } else {
                DeskHint(L("The calibration table does not support this threshold."))
            }
        }
    }
}

private struct SD200SharedWait:View {
    let target:SD200Target
    let a,b:TomicProfile
    let enabled:Bool
    let seconds:Int
    @Binding var left:SD200PathDraft
    @Binding var right:SD200PathDraft
    let capture:(SD200Plan)->Void

    var body:some View {
        let paths=DuoPositions(left.position,right.position)
        let valid=left.qualifies(a) && right.qualifies(b)
        VStack(alignment:.leading,spacing:6) {
            if target.version>=217 {
                SD200HeldInputs(listener:a,enabled:enabled,editable:true,streaming:true,allowLoad:target.version>=218,draft:$left)
                SD200HeldInputs(listener:b,enabled:enabled,editable:true,streaming:true,allowLoad:target.version>=218,draft:$right)
                if !valid {DeskHint(L("Check the stream settings against both calibration tables."))}
            }
            SD200WaitPicker(target:target,action:.duo,profile:a,enabled:enabled && valid,
                            sharedSeconds:seconds,sharedPaths:paths,capture:capture)
        }
    }
}

struct SD200ThresholdADC:View {
    let placement:ThresholdADC
    @State private var expanded:Bool

    init(placement:ThresholdADC,expanded:Bool=false) {
        self.placement=placement
        _expanded=State(initialValue:expanded)
    }

    // Positions are continuous, even when two levels round to one
    // integer. Mark the edge from above and rearm from below.
    private var axis:some View {
        VStack(spacing:2) {
            Canvas { context,size in
                let edge=placement.edge,rearm=placement.rearm
                let center=size.height/2
                func x(_ value:Double)->CGFloat {
                    6+CGFloat((value+512)/1023)*max(0,size.width-12)
                }
                let start=x(-512),stop=x(511)
                let rail=CGRect(x:start,y:center-3,width:stop-start,height:6)
                context.fill(Path(roundedRect:rail,cornerRadius:3),with:.color(DeskColor.muted.opacity(0.3)))
                if edge.inside && rearm.inside {
                    let a=x(edge.code),b=x(rearm.code)
                    context.fill(Path(CGRect(x:min(a,b),y:center-3,width:abs(a-b),height:6)),
                                 with:.color(DeskColor.accent.opacity(0.6)))
                }
                for step in [-512.0,-256,0,256,511] {
                    let h:CGFloat=step==0 ? 6:4
                    context.stroke(Path { p in
                        p.move(to:CGPoint(x:x(step),y:center-h))
                        p.addLine(to:CGPoint(x:x(step),y:center+h))
                    },with:.color(DeskColor.muted),lineWidth:0.7)
                }
                for (point,sign,color) in [(edge,CGFloat(-1),DeskColor.amber),(rearm,CGFloat(1),DeskColor.blue)] where point.inside {
                    let pos=x(point.code)
                    let arrow=Path { p in
                        p.move(to:CGPoint(x:pos,y:center))
                        p.addLine(to:CGPoint(x:pos-4.5,y:center+sign*10))
                        p.addLine(to:CGPoint(x:pos+4.5,y:center+sign*10))
                        p.closeSubpath()
                    }
                    context.fill(arrow,with:.color(color))
                }
            }.frame(height:26)
            ZStack {
                HStack {Text("−512");Spacer();Text("+511")}
                Text("0")
            }.font(mono(10)).foregroundStyle(.secondary)
        }.accessibilityHidden(true)
    }

    private func mv(_ x:Double) -> String { String(format:"%.4f",x) }

    @ViewBuilder private func point(_ label:String,_ p:ThresholdADC.Point,_ color:Color,edge:Bool) -> some View {
        let selected=placement.selected
        let dac=edge==selected.rising ? selected.highDAC:selected.lowDAC
        let voltage=edge ? selected.activeMV:selected.rearmMV
        VStack(alignment:.leading,spacing:1) {
            Text(L("{0} · {1} mV · DAC {2}",label,mv(voltage),dac))
                .foregroundStyle(color)
            Text(L("ADC {0} · display margin {1} mV",String(format:"%+.3f",p.code),mv(p.marginMV)))
            if let next=p.nearestCode,let delta=p.residualMV {
                Text(L("Nearest code {0} · difference {1} mV",next,String(format:"%+.4f",delta)))
                    .foregroundStyle(.secondary)
                    .help(L("Voltage at the nearest integer ADC code minus the estimated threshold."))
            } else {
                Text(L("Outside the estimated ADC display span")).foregroundStyle(DeskColor.amber)
            }
        }
    }

    var body:some View {
        DisclosureGroup(L("Show thresholds on the ADC scale"),isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:5) {
                Text(L("Input {0} · offset DAC {1}",placement.selected.input,placement.offsetDAC))
                Text(L("ADC −512 to 511 · {0} to {1} mV",mv(placement.lowMV),mv(placement.highMV)))
                Text(L("ADC step {0} mV · zero code {1} mV",mv(placement.mvPerCode),mv(placement.zeroMV)))
                axis
                point(L("Trip threshold"),placement.edge,DeskColor.amber,edge:true)
                point(L("Rearm threshold"),placement.rearm,DeskColor.blue,edge:false)
                Text(L("Separation · {0} ADC codes",String(format:"%.3f",placement.separationCodes)))
                DeskHint(L("Margin measures distance to the closer end of the estimated display span. Hardware uses the analog comparator. This estimate gives no electrical limits."))
            }.font(.caption.monospacedDigit()).fixedSize(horizontal:false,vertical:true)
                .frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

private struct SD200ThresholdCodes:View {
    let steps:ThresholdSteps

    private func labels(_ values:[Int])->String {
        values.map {SenseChoice.millivolts($0)}.joined(separator:", ")
    }

    private func neighbor(_ title:String,_ point:ThresholdSteps.Level) -> some View {
        VStack(alignment:.leading,spacing:2) {
            Text(title).bold()
            Text(L("Setpoint {0} mV · edge {1} mV · rearm {2} mV",
                   SenseChoice.millivolts(point.nominalUV),String(format:"%.4f",point.activeMV),
                   String(format:"%.4f",point.rearmMV)))
            Text(L("Low DAC {0} · high DAC {1}",point.lowDAC,point.highDAC))
        }
    }

    var body:some View {
        if steps.sameEdgeUV.count>1 {
            DeskHint(L("{0} setpoints give the same edge code. Check the rearm level.",steps.sameEdgeUV.count))
        }
        DisclosureGroup(L("Compare hardware thresholds")) {
            VStack(alignment:.leading,spacing:5) {
                Text(L("Valid setpoints {0} · edge codes {1} · DAC pairs {2}",
                       steps.validSettings,steps.distinctEdgeCodes,steps.distinctPairs))
                if steps.samePairUV.count>1 {
                    Text(L("Same edge and rearm codes · {0} mV",labels(steps.samePairUV)))
                }
                let others=steps.sameEdgeUV.filter { !steps.samePairUV.contains($0) }
                if !others.isEmpty {
                    Text(L("Same edge code, different rearm code · {0} mV",labels(others)))
                }
                if let lower=steps.lower {neighbor(L("Next lower edge"),lower)}
                else {Text(L("No lower edge for these settings."))}
                if let upper=steps.upper {neighbor(L("Next higher edge"),upper)}
                else {Text(L("No higher edge for these settings."))}
                DeskHint(L("These values come from the calibration table. Comparing them does not change the hardware."))
            }
            .font(.caption.monospacedDigit()).fixedSize(horizontal:false,vertical:true)
            .frame(maxWidth:.infinity,alignment:.leading)
        }
    }
}

private struct SD200ThresholdEntry<Content:View>:View {
    let profile:TomicProfile
    let preset:TomicFrontPreset
    let input:Int
    let rising:Bool
    let width:InputHysteresis
    let path:TomicPosition
    let shared:Bool
    let acquisition:ThresholdAcquisition
    let display:(ThresholdMatch,SenseChoice)->Content
    @State private var voltage=""
    @State private var steps:ThresholdSteps?
    @State private var failed:ThresholdRequest?
    @State private var failedPath:TomicPosition?

    var body:some View {
        let request=ThresholdRequest(card:profile.card,input:input,rising:rising,millivolts:voltage,width:width)
        HStack {
            TextField(L("Target in mV"),text:Binding(get:{voltage},set:{voltage=$0;steps=nil;failed=nil}))
                .textFieldStyle(.roundedBorder).monospacedDigit()
            Button(L("Find nearest")) {
                steps=request.flatMap {ThresholdSteps.resolve($0,profile:profile,preset:preset,
                                                               position:path,shared:shared,acquisition:acquisition)}
                failed=steps==nil ? request:nil
                failedPath=path
            }.disabled(request==nil)
        }
        if let request,let steps,
           let choice=steps.selected.choice(for:request,profile:profile,preset:preset,position:path,shared:shared,acquisition:acquisition) {
            let match=steps.selected
            Text(L("Setpoint {0} mV · estimated error {1} mV",choice.levelText,
                   String(format:"%+.3f",match.errorMV))).font(.caption.monospacedDigit())
            if let unit=match.stepUV {
                Text(L("Full-rate setpoint step · {0} mV",SenseChoice.millivolts(unit)))
                    .font(.caption.monospacedDigit())
            }
            DeskHint(L("Check the table estimate before arming. No external voltage has been measured."))
            SD200ThresholdCodes(steps:steps)
            if let adc=ThresholdADC.resolve(match,request:request,profile:profile,preset:preset,
                                             position:path,shared:shared,acquisition:acquisition) {
                SD200ThresholdADC(placement:adc)
            }
            display(match,choice)
        } else if let failed,request==failed,failedPath==path {
            DeskHint(L("No safe match. Check the span, offset and rearm level."))
        } else {
            DeskHint(L("Enter a signed value with up to three decimal places. Find the nearest level after changing settings."))
        }
    }
}

private struct SD200WaitPicker:View {
    let target:SD200Target
    let action:SD200Action
    let profile:TomicProfile
    let enabled:Bool
    var sharedSeconds:Int?=nil
    var sharedPaths:DuoPositions = .zero
    let capture:(SD200Plan)->Void
    @State private var sharedStep=0
    @State private var input=0
    @State private var rising=true
    @State private var positive=true
    @State private var index0=0
    @State private var index1=0

    @State private var step0=40
    @State private var step1=40
    @State private var width:InputHysteresis = .automatic

    @State private var inMillivolts=false

    @ViewBuilder private func result(_ choice:SenseChoice,step:Int) -> some View {
        let path=sharedPaths.a.ringKey(preset:profile.testPresetField,version:profile.version)
        if let path,let levels=profile.sensePlan(key:choice.key|(path & 0xffff0000),receiver:true) {
            Text(L("Low DAC {0} · high DAC {1}",Int(levels.lowDAC),Int(levels.highDAC)))
                .font(.caption.monospacedDigit())
            SD200SenseLevels(low:levels.lowV*1000,high:levels.highV*1000,rising:rising)
            if let request=choice.hysteresis.requestedMV(rangeMV:choice.rangeMV) {
                Text(L("Hysteresis request {0} mV · calibrated spacing {1} mV",
                       request.formatted(),String(format:"%.3f",1000*(levels.highV-levels.lowV))))
                    .font(.caption.monospacedDigit())
            }
            if let seconds=sharedSeconds {
                if let level=DuoLevel(input:input,rising:rising,steps:step,width:width.rawValue),
                   let (point,bound)=profile.sharedPlan(level.key,held:path>>16),
                   point.relativeInput==choice.key|(path & 0xffff0000),
                   bound.lowDAC==levels.lowDAC,bound.highDAC==levels.highDAC {
                    let plan=SD200Plan(target:target,action:.duo,duoPaths:sharedPaths,duoSeconds:seconds,duoStart:true,duoLevel:level)
                    Button(plan.title) {capture(plan)}.disabled(!enabled)
                } else {
                    DeskHint(L("The calibration table does not support this threshold."))
                }
            } else {
                let plan=SD200Plan(target:target,action:action,sense:choice)
                Button(plan.title) {capture(plan)}.disabled(!enabled)
            }
        } else {
            DeskHint(L("The calibration table does not support this threshold."))
        }
    }

    @ViewBuilder private func fine(_ preset:TomicFrontPreset) -> some View {
        let position=sharedSeconds != nil ? $sharedStep:input==0 ? $step0:$step1
        let unit=preset.range(input)*5/2
        let level=SenseChoice.millivolts(position.wrappedValue*unit)
        let control=Binding<Double>(get:{Double(position.wrappedValue)},set:{position.wrappedValue=Int($0.rounded())})
        Toggle(L("Enter trigger level in mV"),isOn:$inMillivolts)
        if !inMillivolts {
            Slider(value:control,in:-100...100,step:1) {
                Text(L("Trigger level · {0} mV",level))
            }
            Stepper(L("Setpoint {0} mV · step {1} mV",level,SenseChoice.millivolts(unit)),
                    value:position,in:-100...100).monospacedDigit()
        }
        Picker(L("Hardware hysteresis · fraction of span"),selection:$width) {
            Text(L("Default")).tag(InputHysteresis.automatic)
            Text(verbatim:"1%").tag(InputHysteresis.narrow)
            Text(verbatim:"5%").tag(InputHysteresis.medium)
            Text(verbatim:"10%").tag(InputHysteresis.wide)
        }.pickerStyle(.segmented).disabled(!enabled)
        DeskHint(L("The rearm threshold includes an extra margin from this card’s table. The requested edge level stays fixed."))
        if inMillivolts {
            if profile.version==target.version,
               profile.registryID==target.cards[profile.card=="A" ? 0:1].identity {
                SD200ThresholdEntry(profile:profile,preset:preset,input:input,rising:rising,width:width,
                                    path:sharedPaths.a,shared:sharedSeconds != nil,acquisition:.stream) { match,choice in
                    result(choice,step:match.step)
                }
            }
        } else if let choice=RingStep.waitSetpoint(preset,input:input,rising:rising,steps:position.wrappedValue,
                                                   hysteresis:width,version:target.version) {
            result(choice,step:position.wrappedValue)
        } else {
            DeskHint(L("Reduce hysteresis or move the threshold closer to the center to allow rearming."))
        }
    }

    @ViewBuilder private func original(_ preset:TomicFrontPreset) -> some View {
        Picker(L("Threshold polarity"),selection:$positive) {
            Text("−").tag(false)
            Text("+").tag(true)
        }.pickerStyle(.segmented)
        let choices=RingStep.waitOptions(preset,input:input,rising:rising,positive:positive,version:target.version)
        let selected=input==0 ? $index0:$index1
        if choices.indices.contains(selected.wrappedValue) {
            let choice=choices[selected.wrappedValue]
            Stepper(L("Trigger level · {0} mV",choice.levelText),value:selected,in:0...(choices.count-1))
                .monospacedDigit()
            result(choice,step:0)
        }
    }

    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            if sharedSeconds != nil {
                DeskHint(L("Keep all inputs disconnected and PXI_Trig0 free. Only A sets the trigger. Moving the center changes the allowed levels."))
            } else {
                Text(action.title).font(.caption.bold())
            }
            DeskHint(L("Keep all leads disconnected. No test step. The FPGA waits about 40 ms for an edge. A quiet input saves a stop report without waveform DMA."))
            Picker(L("Hardware trigger input"),selection:Binding(get:{input},set:{input=$0;sharedStep=0})) {
                Text(profile.card+"0").tag(0)
                Text(profile.card+"1").tag(1)
            }.pickerStyle(.segmented)
            Picker(L("Analog edge"),selection:$rising) {
                Text(L("Rising")).tag(true)
                Text(L("Falling")).tag(false)
            }.pickerStyle(.segmented)
            if sharedSeconds != nil {
                Text(profile.card+" · "+sharedPaths.a.summary(input,qualifiedMHz:profile.band(input))+" · " +
                     TomicProfile.spanV(profile.range(input))+" Vpp").font(.caption.monospacedDigit())
            } else {
                Text(L("Input {0}{1} · {2} Vpp · {3} MHz · 1 MΩ DC",profile.card,input,
                       TomicProfile.spanV(profile.range(input)),profile.band(input)))
                    .font(.caption.monospacedDigit())
            }
            if let preset=TomicFrontPreset(snapshot:target.cards[profile.card=="A" ? 0:1].probe) {
                if target.version>=209 {
                    fine(preset)
                } else {
                    original(preset)
                }
            }
        }
    }
}

private struct SD200StreamStartPicker:View {
    let target:SD200Target
    let action:SD200Action
    let profile:TomicProfile
    let enabled:Bool
    let capture:(SD200Plan)->Void
    @State private var key=1

    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            Text(action.title).font(.caption.bold())
            DeskHint(L("Disconnect all leads. Select the input that starts the 40 s recording when its bias returns to center. No PXI or PFI output."))
            Picker(L("Internal step"),selection:$key) {
                ForEach([1,2,67,68],id:\.self) { code in
                    if let t=FullTriggerChoice(key:code) {
                        Text(profile.card+String(t.input)+(t.rising ? " ↑ −40 mV":" ↓ +40 mV")).tag(code)
                    }
                }
            }.pickerStyle(.menu)
            if let t=FullTriggerChoice(key:key),let levels=profile.fullTrigger(t) {
                Text(L("1 Vpp · 20 MHz · 1 MΩ DC · DAC {0} / {1}",levels.lowDAC,levels.highDAC))
                    .font(.caption.monospacedDigit())
                let plan=SD200Plan(target:target,action:action,trigger:t)
                Button(plan.title) {capture(plan)}.disabled(!enabled)
            }
        }
    }
}

private struct SD200PositionControl: View {
    let profile:TomicProfile
    let action:SD200Action
    let enabled:Bool
    let multi:Bool
    @Binding var draft:SD200PathDraft
    let acquire:(TomicPosition,InputDepth)->Void
    @State private var selectedDepth:InputDepth = .two
    private func acceptsLoad(_ i:Int)->Bool {
        profile.version>=(action.seconds==0 ? 140:141) && profile.range(i)<=5000
    }

    var body:some View {
        let choice=draft.position
        let term=choice.loadMask
        let depth:InputDepth=multi && selectedDepth.localAllowed(profile.version) ? selectedDepth:.two
        let controls=[choice.plan(profile,input:0),choice.plan(profile,input:1)]
        let ready=(!draft.term0 || acceptsLoad(0)) && (!draft.term1 || acceptsLoad(1)) &&
                  controls.allSatisfy { $0.status==PXIeTomicOK }
        VStack(alignment:.leading,spacing:6) {
            Text(L("Coupling and offsets · {0} · {1} Vpp",profile.card,profile.spanLabels)).bold()
            ForEach(0..<2,id:\.self) { i in
                let mv=choice.offsetMV(i,rangeMV:profile.range(i))
                let locked=profile.range(i)==5000 && choice.impedanceOhms[i]==50
                let canLoad=acceptsLoad(i)
                Text(choice.summary(i,qualifiedMHz:profile.band(i))+" · "+TomicProfile.spanV(profile.range(i))+" Vpp").font(mono(11))
                if canLoad {
                    Picker(L("Termination"),selection:i==0 ? $draft.term0:$draft.term1) {
                        Text(verbatim:"1 MΩ").tag(false)
                        Text(verbatim:"50 Ω").tag(true)
                    }.pickerStyle(.segmented).disabled(!enabled || (profile.range(i)==5000 && mv != 0))
                }
                if profile.version>=138 {
                    Picker(canLoad ? L("Coupling"):L("Input {0} · 1 MΩ",i),selection:i==0 ? $draft.ac0:$draft.ac1) {
                        Text(verbatim:"DC").tag(false)
                        Text(verbatim:"AC").tag(true)
                    }.pickerStyle(.segmented).disabled(!enabled)
                }
                Stepper(L("Input {0} · {1} mV",i,mv.formatted(.number.precision(.fractionLength(0...2)))),
                        value:i==0 ? $draft.first:$draft.second,in:-4...4).disabled(!enabled || locked)
                if ready {
                    let c=controls[i]
                    Text(L("Zero code {0} mV · offset DAC {1}",
                          (1000*c.actualOffset).formatted(.number.precision(.fractionLength(3))),Int(c.offsetDAC)))
                        .font(mono(11))
                }
            }
            if (0...1).contains(where:{ acceptsLoad($0) && profile.range($0)==5000 }) {
                DeskHint(L("At 5 Vpp, center an input before selecting 50 Ω. Its offset stays at zero."))
            }
            if multi {
                Picker(L("Local references per arm"),selection:$selectedDepth) {
                    ForEach(InputDepth.allCases.filter { $0.localAllowed(profile.version) },id:\.self) { n in
                        Text(String(n.rawValue)).tag(n)
                    }
                }.pickerStyle(.segmented).disabled(!enabled)
                if depth == .sixteen && profile.version<219 {
                    DeskHint(L("This record count has only been tested with simulated hardware."))
                }
            }
            if case .manual=action,let key=choice.localKey(preset:profile.testPresetField,version:profile.version),
               ManualReport.largeBuffer(version:profile.version,key:key,depth:depth) {
                let layout=FullReadLayout(api:UInt64(0x51600000+profile.version-5),depth:depth,key:UInt64(key))
                let reads=layout.transfers(depth)
                let mib=(ManualFile.headerSize+layout.bodyBytes(depth)+1048575)/1048576
                if depth == .two {
                    DeskHint(L("Buffer · 2 records · {0} DMA reads · {1} MiB on disk. Each record keeps 2,639,936 ADC groups.",
                               reads.lowerBound,mib))
                } else {
                    DeskHint(L("Buffer · {0} records · {1}–{2} DMA reads · {3} MiB on disk. One arm with local references. No repeat.",depth.rawValue,
                               reads.lowerBound,reads.upperBound,mib))
                }
            } else if multi && depth != .two {
                DeskHint(L("One arm · {0} DMA pages · about {1} MiB on disk. No repeat. The driver generates the references locally.",depth.pages,(65536+depth.pages*PXIeFullBytes+1048575)/1048576))
            }
            if term != 0 {
                DeskHint(action.seconds==0 ?
                    L("50 Ω switches the input relay for all records. Keep all cables disconnected. Impedance and bandwidth are requested values.") :
                    L("50 Ω stays selected throughout the stream. Keep all cables disconnected. Impedance and bandwidth are requested values."))
            }
            if choice.acMask>0 {
                DeskHint(L("AC coupling uses a hardware relay. Table estimates apply after coupling. The DC component and the settling time are unverified."))
            }
            HStack {
                Button(L("Center both")) {draft.first=0;draft.second=0}.disabled(choice.centered)
                Button(depth == .two ? action.title:L("Local references · {0} · {1} records",profile.card,depth.rawValue)) {
                    acquire(choice,depth)
                }
                    .disabled(!enabled || !ready)
            }
            if action.seconds>0 || depth != .two {
                DeskHint(L("Each step is 1/32 of the span. Keep all cables disconnected. Both offsets stay fixed during the recording."))
            } else {
                DeskHint(L("Each step is 1/32 of the span. Hold both offsets through two local references. Keep all cables disconnected."))
            }
        }
    }
}

private struct SD200RangeControl: View {
    let target:SD200Target
    let action:SD200Action
    let enabled:Bool
    @Binding var value:SD200FrontSelection
    let verify:(SD200Plan)->Void

    var body:some View {
        if case .analog(.front,let name)=action {
            SD200FrontPickers(name:name,value:$value,allowSplit:target.version>=149)
            if target.version>=149 && value.independent {
                DeskHint(target.version>=153
                    ? L("Check both cards at 1 MΩ DC. Each input keeps its own range and filter. A can also trigger both cards on two hardware edges.")
                    : target.version>=152
                    ? L("Check both cards at 1 MΩ DC. Use each input’s range and filter for two hardware edges, two local records or a stream.")
                    : target.version>=151
                    ? L("Check both cards at 1 MΩ DC. Keep each range and filter for full-rate records or a stream.")
                    : target.version>=150
                    ? L("Check both inputs at 1 MΩ DC. After both cards pass, you can stream with these ranges and filters.")
                    : L("1 MΩ DC. Different settings enable the seven-frame test only. A new driver session is needed to choose another mode."))
            } else {
                DeskHint(L("Full bypasses the low-pass filter. After preparation, select 50 Ω for up to 500 MHz or 1 MΩ for up to 300 MHz. Probe bandwidth may be lower."))
            }
        }
        if let plan=selectedPlan {
            Button(plan.title) { verify(plan) }.disabled(!enabled)
        }
    }

    private var selectedPlan:SD200Plan? {
        do {
            let other=try value.second(version:target.version)
            return SD200Plan(target:target,action:action,rangeMV:value.rangeMV,
                             bandMHz:value.bandMHz,secondPreset:other)
        } catch { return nil }
    }
}

private struct SD200FrontPickers:View {
    let name:String
    @Binding var value:SD200FrontSelection
    let allowSplit:Bool

    private func rangePicker(_ label:String,_ selected:Binding<Int>)->some View {
        Picker(label,selection:selected) {
            ForEach(TomicProfile.testRanges,id:\.self) { span in
                Text(TomicProfile.spanV(span)+" Vpp").tag(span)
            }
        }.pickerStyle(.menu)
    }

    var body:some View {
        if allowSplit {
            Toggle(name+" · "+L("Set each input separately"),isOn:$value.independent)
                .onChange(of:value.independent) { on in
                    if on {value.copyFirst()}
                }
        }
        if allowSplit && value.independent {
            rangePicker(L("{0} · input range",name+"0"),$value.rangeMV)
            SD200BandPicker(name:name+"0",band:$value.bandMHz)
            rangePicker(L("{0} · input range",name+"1"),$value.secondMV)
            SD200BandPicker(name:name+"1",band:$value.secondMHz)
        } else {
            rangePicker(name+" · "+L("Front-end range for both inputs"),$value.rangeMV)
            SD200BandPicker(name:name,band:$value.bandMHz)
        }
    }
}

private struct SD200BandPicker:View {
    let name:String
    @Binding var band:Int
    var body:some View {
        Picker(L("{0} · Analog bandwidth",name),selection:$band) {
            ForEach(TomicFrontPreset.bands,id:\.self) { mhz in
                Text(verbatim:mhz==300 ? L("Full"):String(mhz)+" MHz").tag(mhz)
            }
        }.pickerStyle(.segmented)
    }
}

/// Keep the disconnected experiment separate from the unrestricted,
/// hypothetical range and coupling values in SD200AnalogControls.
private struct SD200JointGateResult: View {
    let gate:JointGate
    var body: some View {
        VStack(alignment:.leading,spacing:5) {
            Text(L("Shared analog start · A → PXI_Trig0 → B")).font(.headline)
            Text(L("Analog start · {0}{1} · {2} · {3} mV","A",gate.input,
                   gate.rising ? L("Rising"):L("Falling"),gate.levelMV))
            Text(L("Low DAC {0} · high DAC {1}",gate.lowDAC,gate.highDAC)).font(.caption.monospacedDigit())
            Text(gate.started ? L("A and B started after the selected step. No waveform DMA.")
                              : L("Both cards stayed armed after both steps. No waveform DMA."))
                .foregroundStyle(gate.started ? DeskColor.accent:Color.secondary)
            ForEach(0..<3,id:\.self) { i in
                Text(i==0 ? L("Armed"):i==1 ? L("Other input"):L("Selected input")).font(.caption.bold())
                ForEach(gate.cards,id:\.card) { card in
                    let range=3*i..<(3*i+3)
                    Text(L("{0} · {1} B",card.card,card.cursorBytes[range].map(String.init).joined(separator:" → ")))
                        .font(.caption.monospacedDigit()).textSelection(.enabled)
                }
            }
            DeskHint(L("Write cursors show activity only. Sample phase and external input timing remain unverified."))
        }
    }
}

private struct SD200FullTriggerControl: View {
    let profile:TomicProfile
    let round:Int
    let enabled:Bool
    let joint:Bool
    let start:Bool
    let stream:Bool
    let seconds:Int
    let burst:Bool
    let short:Bool
    let burstDepth:InputDepth
    @State private var sharedDepth=InputDepth.four
    let sharedSteps:((FullTriggerChoice,InputDepth)->Void)?
    let capture:(FullTriggerChoice)->Void
    @State private var input:Int
    @State private var rising:Bool
    @State private var levelMV=0

    init(profile:TomicProfile,round:Int,joint:Bool=false,start:Bool=false,stream:Bool=false,seconds:Int=20,short:Bool=false,burst:Bool=false,burstDepth:InputDepth = .four,enabled:Bool,sharedSteps:((FullTriggerChoice,InputDepth)->Void)?=nil,capture:@escaping (FullTriggerChoice)->Void) {
        self.round=round
        self.start=start
        self.burst=burst
        self.short=short
        self.burstDepth=burstDepth
        self.sharedSteps=sharedSteps
        self.stream=stream
        self.seconds=seconds
        self.joint=joint
        self.profile=profile
        self.enabled=enabled
        self.capture=capture
        let value=FullTriggerChoice.standard(profile.card)
        _input=State(initialValue:value.input)
        _rising=State(initialValue:value.rising)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            if stream {
                Text(L("Shared analog start · A → PXI_Trig0 → B")).font(.headline)
                DeskHint(L("Keep all inputs disconnected and PXI_Trig0 free. Each input uses its own range and filter at 1 MΩ DC, centered. Only A sets a trigger level."))
                DeskHint(L("If both cursors stay at zero for 40 ms, save a stop report. No waveform DMA."))
            } else if start && joint {
                Text(L("Shared analog start · A → PXI_Trig0 → B")).font(.headline)
                DeskHint(L("Isolated chassis only. B listens while A steps the other input first, then the selected input. This ends the session without waveform DMA."))
            } else if start {
                Text(L("Check analog start · {0}",profile.card)).font(.headline)
                DeskHint(L("The other input steps first. Only the selected input should start the FPGA. This ends the session without waveform DMA."))
            } else if short {
                Text(L("Short edge records")).font(.headline)
                DeskHint(L("Two 2,048-group windows at ÷1250. Group 1024 marks the reference in each window."))
            } else if burst {
                Text(L("Test {0} analog edges · {1}",burstDepth.rawValue,profile.card)).font(.headline)
            } else {
                Text(joint ? L("Shared hardware edge · A → PXI_Trig0 → B") :
                    L("Round {0} of {1} · {2}",round,PXIeFullPasses,
                      L("Full rate · hardware edge · {0}",profile.card))).font(.headline)
            }
            if round>1 {
                DeskHint(L("Rearming replaces both on-board records. Completed files stay in their original sessions."))
            }
            if !stream {
                DeskHint(L("Disconnected test · 1 MΩ DC · {0} Vpp · {1} MHz · internal ±{2} mV steps.",
                           TomicProfile.spanV(profile.testRangeMV),profile.testBandMHz,(Double(profile.testRangeMV)/8).formatted()))
            }
            Picker(L("Hardware trigger input"),selection:Binding(get:{input},set:{ selected in
                if stream && selected != input {levelMV=0}
                input=selected
            })) {
                Text(profile.card+"0").tag(0)
                Text(profile.card+"1").tag(1)
            }.pickerStyle(.segmented)
            Picker(L("Analog edge"),selection:$rising) {
                Text(L("Rising")).tag(true)
                Text(L("Falling")).tag(false)
            }.pickerStyle(.segmented)
            let span=stream ? profile.range(input):profile.testRangeMV
            let width=stream ? profile.sharedWidth(input):profile.fullHysteresisMV
            let limit=max(0,FullTriggerChoice.limit(rangeMV:span))
            if limit==0 {
                Text(L("Trigger level · {0} mV",0)).monospacedDigit()
            } else {
                Stepper(L("Trigger level · {0} mV",levelMV),value:$levelMV,in:-limit...limit,step:5)
                    .monospacedDigit()
            }
            if let choice=FullTriggerChoice(input:input,rising:rising,levelMV:levelMV),
               let plan=stream ? profile.sharedEdge(choice):profile.fullTrigger(choice) {
                Text(L("Low DAC {0} · high DAC {1}",Int(plan.lowDAC),Int(plan.highDAC)))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                if width>0 {
                    Text(L("Hysteresis request {0} mV · calibrated spacing {1} mV",
                           width,String(format:"%.2f",1000*(plan.highV-plan.lowV))))
                        .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                if (burst || short),let front=BurstSetting(profile,choice),front.equivalentRequestsMV.count>1 {
                    DeskHint(L("Same comparator DACs for these requests in mV · {0}",
                               front.equivalentRequestsMV.map(String.init).joined(separator:", ")))
                }
                if stream || burst || short {
                    Text(L("From table · trigger {0} mV · rearm {1} mV",
                           String(format:"%.3f",1000*(rising ? plan.highV:plan.lowV)),
                           String(format:"%.3f",1000*(rising ? plan.lowV:plan.highV))))
                        .font(.caption.monospacedDigit())
                    if short {
                        SD200DelayHint(value:profile.timing(input:input,rising:rising,divisor:1250),divisor:1250)
                        Button(L("Two short records · {0} · ÷1250",choice.description(profile.card))) {capture(choice)}.disabled(!enabled)
                    } else if burst {
                        SD200DelayHint(value:profile.timing(input:input,rising:rising,divisor:1),divisor:1)
                        Button(L("Test {0} analog edges · {1}",burstDepth.rawValue,choice.description(profile.card))) {capture(choice)}.disabled(!enabled)
                    } else {
                        Button(L("Wait for A{0} · both cards · {1} s · ÷6250",input,seconds)) {capture(choice)}.disabled(!enabled)
                    }
                } else if start {
                    Button(joint ? L("Test shared start on A{0}",input):L("Test start on {0}{1}",profile.card,input)) { capture(choice) }.disabled(!enabled)
                } else {
                    SD200DelayHint(value:profile.timing(input:input,rising:rising,divisor:1),divisor:1)
                    Button(joint ? choice.jointTitle : choice.captureTitle(profile.card)) { capture(choice) }.disabled(!enabled)
                    if let sharedSteps,choice.sharedSteps(version:profile.version) {
                        Divider()
                        let depth:InputDepth=profile.version>=264 ? sharedDepth:.four
                        let pages=depth.pages*2
                        DeskHint(L("Disconnect all leads. Both cards use 1 Vpp, 20 MHz and 1 MΩ DC. A triggers on internal steps and B receives PXI_Trig0."))
                        if profile.version>=264 {
                            Picker(L("Shared records per card"),selection:$sharedDepth) {
                                ForEach([InputDepth.four,.eight,.sixteen],id: \.self) { d in
                                    Text(String(d.rawValue)).tag(d)
                                }
                            }.pickerStyle(.segmented)
                        }
                        DeskHint(L("One arm per card · {0} DMA pages total · about {1} MiB on disk.",pages,
                                   (PairedAnalogFile.headerSize+pages*PXIeFullBytes+1048575)/1048576))
                        Button(choice.jointBurstTitle(depth.rawValue)) { sharedSteps(choice,depth) }.disabled(!enabled)
                    }
                }
            } else {
                DeskHint(stream ? L("The calibration table cannot resolve both thresholds."):
                                  L("This table cannot set both thresholds within the internal step."))
            }
        }.padding(.vertical,4)
    }
}


private struct SD200TriggerListView: View {
    let list:SD200TriggerList
    @ObservedObject var desk:DeskModel
    @State private var copied:Bool?
    @State private var expanded=false

    private func time(_ ns:Double)->String {
        let ms=ns/1e6
        return ms.formatted(.number.precision(.fractionLength(0...7)))+" ms"
    }

    @ViewBuilder private func counters(_ event:SD200TriggerList.Entry)->some View {
        VStack(alignment:.leading,spacing:2) {
            Text(L("{0} · reference {1}",event.card,String(event.reference)))
                .textSelection(.enabled)
            if let ns=event.nominalIntervalNS {
                Text(event.corrected != nil ? L("Δ {0} · with TDC",time(ns))
                                             : L("Δ {0} · coarse",time(ns)))
                Text(L("Since first · {0} ticks",String(event.elapsed)))
            } else {
                Text(L("First reference · local zero"))
            }
            if let excess=event.excessTicks {
                Text(L("Beyond holdoff · {0} ticks",String(excess)))
            }
        }
        .font(mono(11))
        .foregroundStyle(.secondary)
    }

    var body: some View {
        DisclosureGroup(isExpanded:$expanded) {
            DeskHint(L("Select a record to open its reference page. Intervals use the nominal clock. Counts and holdoff margins use whole ticks."))
            if list.paired {
                DeskHint(L("Each card starts at its own first reference. Compare intervals only."))
            }
            ForEach(list.sections,id:\.self) { label in
                VStack(alignment:.leading,spacing:4) {
                    Button {
                        desk.openSD200(section:label)
                    } label: {
                        Label(L("Record {0}",label),systemImage:list.selected==label ? "scope":"arrow.right.circle")
                    }
                    .buttonStyle(.borderless)
                    .disabled(desk.locked)
                    ForEach(list.events.filter {$0.section==label},id:\.card) { event in
                        counters(event)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
                Divider()
            }
            Button(L("Copy trigger CSV")) {
                let board=NSPasteboard.general
                board.clearContents()
                copied=board.setString(list.csv(),forType:.string)
            }
            if let copied { DeskHint(copied ? L("Trigger CSV copied."):L("Couldn’t copy trigger CSV.")) }
        } label: {
            Label(L("Trigger list · {0}",list.sections.count),systemImage:"list.number")
        }
        .onChange(of:list.fileSHA256) { _ in copied=nil }
    }
}

private struct SD200TimelineView: View {
    let timeline: SD200EdgeTimeline

    private func stage(_ i:Int) -> String {
        if let total=timeline.points.first?.total,total>=4,i>=3 {
            let stage=(i-3)%6
            if stage==0 {return L("Analog edge {0}",1+(i-3)/6)}
            if stage==1 {return L("Hold")}
            return L("Return {0}",stage-1)
        }
        switch i {
        case 0: return L("Armed")
        case 1,4: return L("Hold")
        case 2: return L("Other input")
        case 3: return L("First edge")
        case 5...8: return L("Return {0}",i-4)
        default: return L("Second edge")
        }
    }

    var body: some View {
        DisclosureGroup(L("Hardware trigger checkpoints")) {
            DeskHint(L("Requested internal bias on the selected input, time since arming and completed records."))
            ForEach(timeline.points,id:\.index) { point in
                VStack(alignment:.leading,spacing:2) {
                    HStack {
                        Text(stage(point.index))
                        Spacer()
                        Text(L("{0} of {1}",point.completed,point.total))
                            .foregroundStyle(point.matches ? DeskColor.accent:DeskColor.amber)
                    }
                    HStack {
                        Text(point.biasMV.formatted(.number.precision(.fractionLength(0...3)))+" mV")
                        Spacer()
                        Text(String(point.elapsedUS)+" µs")
                    }
                    if !point.matches {
                        Text(L("Expected {0} · state {1}",point.expected,point.state))
                            .foregroundStyle(DeskColor.amber)
                    }
                }
                .font(mono(11)).textSelection(.enabled)
                if point.index != timeline.points.last?.index { Divider() }
            }
        }
    }
}

/// The level selector uses the qualified range only. Leave the existing
/// offset-step controls independent of this quiet input check.
private extension SenseChoice {
    @ViewBuilder func offsetReadout(_ index:Int)->some View {
        if !held.centered {
            let mv=held.offsetMV(index,rangeMV:splitPreset?.range(index) ?? rangeMV)
            Text(L("Input {0} · {1} mV",index,mv.formatted(.number.precision(.fractionLength(0...5)))))
                .font(mono(11))
        }
    }
}

/// A owns the comparator. B holds its own two paths from before A
/// arms through the last DMA handoff. Never inherit A's impedances.
/// The listener and the two independent stream writers use the same
/// constraints. The summary stays visible even with the controls folded.
private struct SD200HeldInputs:View {
    let listener:TomicProfile
    let enabled,editable,streaming:Bool
    var allowLoad=true
    @Binding var draft:SD200PathDraft

    @ViewBuilder private func path(_ i:Int,_ held:TomicPosition)->some View {
        let center=held.offsetMV(i,rangeMV:listener.range(i))
        let five=listener.range(i)==5000
        let plan=held.plan(listener,input:i)
        Text(listener.card+" · "+held.summary(i,qualifiedMHz:listener.band(i))+" · "+TomicProfile.spanV(listener.range(i))+" Vpp").font(mono(11))
        if allowLoad && listener.range(i)<=5000 {
            Picker(L("Termination"),selection:i==0 ? $draft.term0:$draft.term1) {
                Text(verbatim:"1 MΩ").tag(false)
                Text(verbatim:"50 Ω").tag(true)
            }.pickerStyle(.segmented).disabled(!enabled || (five && center != 0))
        }
        Picker(L("Coupling"),selection:i==0 ? $draft.ac0:$draft.ac1) {
            Text(verbatim:"DC").tag(false)
            Text(verbatim:"AC").tag(true)
        }.pickerStyle(.segmented).disabled(!enabled)
        Stepper(L("Input {0} · {1} mV",i,center.formatted(.number.precision(.fractionLength(0...5)))),
                value:i==0 ? $draft.first:$draft.second,in:-4...4)
            .disabled(!enabled || (five && held.impedanceOhms[i]==50))
        if plan.status==PXIeTomicOK {
            Text(L("Zero code {0} mV · offset DAC {1}",
                   (1000*plan.actualOffset).formatted(.number.precision(.fractionLength(3))),Int(plan.offsetDAC)))
                .font(mono(11))
        }
    }

    var body:some View {
        let held=draft.position
        VStack(alignment:.leading,spacing:5) {
            if editable {
                DisclosureGroup(L("Coupling and offsets · {0} · {1} Vpp",listener.card,listener.spanLabels)) {
                    VStack(alignment:.leading,spacing:5) {
                        ForEach(0..<2,id:\.self) { i in path(i,held) }
                        if allowLoad && (listener.range(0)==5000 || listener.range(1)==5000) {
                            DeskHint(L("At 5 Vpp, center an input before selecting 50 Ω. Its offset stays at zero."))
                        }
                        Button(L("Reset {0} to 1 MΩ DC at zero",listener.card)) {
                            draft=SD200PathDraft()
                        }.disabled(!enabled || held == .zero)
                    }
                }
            }
            ForEach(0..<2,id:\.self) { i in
                let mv=held.offsetMV(i,rangeMV:listener.range(i))
                let label=held.summary(i,qualifiedMHz:listener.band(i))+" · "+TomicProfile.spanV(listener.range(i))+" Vpp"
                let value=mv.formatted(.number.precision(.fractionLength(0...5)))
                Text(listener.card+" · "+label+" · "+value+" mV")
                    .font(mono(11)).fixedSize(horizontal:false,vertical:true)
            }
            if held.loadMask>0 {
                DeskHint(streaming ?
                    L("50 Ω stays selected throughout the stream. Keep all cables disconnected. Impedance and bandwidth are requested values.") :
                    L("50 Ω switches the input relay for both records. Keep all cables disconnected. Impedance and bandwidth are requested values."))
            }
            if held.acMask>0 {
                DeskHint(L("AC coupling uses a hardware relay. Table estimates apply after coupling. The DC component and the settling time are unverified."))
            }
        }
    }
}

private struct SD200DuoControls:View {
    let a,b:TomicProfile
    let title:String
    let enabled:Bool
    @Binding var left:SD200PathDraft
    @Binding var right:SD200PathDraft
    let capture:(DuoPositions)->Void

    var body:some View {
        let valid=a.version>=146 && a.version==b.version && left.qualifies(a) && right.qualifies(b)
        VStack(alignment:.leading,spacing:6) {
            SD200HeldInputs(listener:a,enabled:enabled,editable:true,streaming:true,draft:$left)
            SD200HeldInputs(listener:b,enabled:enabled,editable:true,streaming:true,draft:$right)
            if !valid {DeskHint(L("Check the stream settings against both calibration tables."))}
            Button(title) {capture(DuoPositions(left.position,right.position))}
                .disabled(!valid || !enabled)
        }
    }
}

private struct SD200JointInputControls:View {
    let sender,listener:TomicProfile
    @Binding var segments:DeskSegmentDraft
    @Binding var source:DeskEdgePick
    let enabled:Bool
    @Binding var draft:SD200PathDraft
    let capture:(SenseChoice,TomicPosition,InputDepth,InputOrigin,InputHoldoff,InputDeadline)->Void

    var body:some View {
        let held=draft.position
        let available=listener.version>=145 && sender.version==listener.version
        let valid=held.listenerKey(preset:listener.testPresetField,version:listener.version) != nil &&
                  (try? SenseReport.budget(listener,position:held)) != nil
        VStack(alignment:.leading,spacing:5) {
            SD200HeldInputs(listener:listener,enabled:enabled,editable:available,streaming:false,draft:$draft)
            if !valid { DeskHint(L("The selected receiver settings do not match B’s calibration table.")) }
            SD200SenseControl(profile:sender,receiver:true,joint:true,pick:$source,segments:$segments,enabled:enabled && valid) { c,count,at,_,hold,_,limit in
                capture(c,held,count,at,hold,limit)
            }
        }
    }
}

private struct SD200SenseControl: View {
    @State private var localExpanded=false
    private let expanded:Binding<Bool>?
    let receiver,joint:Bool
    let profile:TomicProfile
    let enabled:Bool
    let check:((SenseChoice,InputDepth,InputOrigin,Int,InputHoldoff,Bool,InputDeadline)->Void)?
    private typealias Renewal=DeskSegmentDraft.Renewal
    @Binding private var segments:DeskSegmentDraft
    private var renewal:Renewal { segments.renewal }
    private var deadline:InputDeadline { segments.deadline }
    private var showDeadline:Bool {
        joint ? (receiver && InputDeadline.long.sharedAvailable(profile.version)):
            (canSegment && renewal == .stop && InputDeadline.long.available(profile.version))
    }
    private var activeDeadline:InputDeadline {showDeadline ? deadline:.standard}
    private var deadlineSelector:some View {
        Picker(L("Edge wait limit"),selection:Binding(get:{deadline},set:{ limit in
            if !holdoff.fits(requested,deadline:limit,version:profile.version) {segments.holdoff = .off}
            segments.deadline=limit
        })) {
            ForEach(InputDeadline.allCases,id:\.self) { limit in
                Text(verbatim:String(limit.us/1000)+" ms").tag(limit)
            }
        }.pickerStyle(.segmented).disabled(!enabled)
    }
    private var series:Bool {canSegment && requested.canRepeatCompleted(profile.version) && renewal == .completed}
    private var requestArm:Int {canSegment && requested.canRenew(profile.version) && (series || renewal == .quiet) ? 1:0}
    @ViewBuilder private var renewalSelector:some View {
        Picker(L("Next manual arm"),selection:Binding(get:{renewal},set:{ policy in
            if policy != .stop && !holdoff.fits(requested) {segments.holdoff = .off}
            segments.renewal=policy
        })) {
            Text(L("Stop after this capture")).tag(Renewal.stop)
            Text(L("After zero edges")).tag(Renewal.quiet)
            if requested.canRepeatCompleted(profile.version) {
                Text(L("After a complete capture")).tag(Renewal.completed)
            }
        }.pickerStyle(.menu).disabled(!enabled)
    }
    private var depth:InputDepth {segments.depth}
    private var origin:InputOrigin {segments.origin}
    private var holdoff:InputHoldoff {segments.holdoff}
    private var activeHoldoff:InputHoldoff {
        if joint {return receiver && holdoff.fits(requested,deadline:activeDeadline,version:profile.version) && holdoff.sharedAvailable(profile.version) ? holdoff:.off}
        return canSegment && holdoff.available(profile.version) && holdoff.fits(requested,deadline:activeDeadline,version:profile.version) ? holdoff:.off
    }
    private var intervals:[InputHoldoff] {
        InputHoldoff.allCases.filter { $0.fits(requested,deadline:activeDeadline,version:profile.version) }
    }
    @ViewBuilder private var holdoffSelector:some View {
        Picker(L("Hardware trigger holdoff"),selection:Binding(get:{activeHoldoff},set:{segments.holdoff=$0})) {
            ForEach(intervals,id:\.self) { h in
                Text(verbatim:h == .off ? L("Default"):String(h.us)+" µs").tag(h)
            }
        }.pickerStyle(.menu).disabled(!enabled)
        if activeHoldoff != .off {
            DeskHint(L("Sets the minimum time between reference edges. This does not extend the wait limit."))
        }
    }
    private var activeOrigin:InputOrigin {
        receiver && profile.version >= (joint ? 165:158) ? origin:.standard
    }
    @ViewBuilder private var originSelector:some View {
        Picker(L("Pre-trigger"),selection:$segments.origin) {
            ForEach(InputOrigin.allCases,id:\.self) { o in
                Text(verbatim:o == .standard ? L("Default"):String(25*o.rawValue)+"%").tag(o)
            }
        }.pickerStyle(.segmented).disabled(!enabled)
        Text(L("Full rate · reference group {0} · ÷1",activeOrigin.before)).font(mono(11))
        if activeOrigin != .standard {
            DeskHint(L("This pre-trigger position has only been tested with simulated hardware."))
        }
    }
    private var canSegment:Bool {receiver && !joint && profile.version>=155}
    private var depthOptions:[InputDepth] {
        receiver ? DeskSegmentDraft.depths(profile.version,joint:joint):[.two]
    }
    private var requested:InputDepth {depthOptions.contains(depth) ? depth:.two}
    @ViewBuilder private var depthSelector:some View {
        Picker(L("Records per arm"),selection:Binding(get:{depth},set:{ count in
            segments.select(count,version:profile.version,joint:joint)
        })) {
            ForEach(depthOptions,id:\.self) { n in
                Text(verbatim:String(n.rawValue)).tag(n)
            }
        }.pickerStyle(.segmented).disabled(!enabled)
    }
    private let selectedEdge:Binding<DeskEdgePick>?
    @State private var localEdge:DeskEdgePick
    private var edge:Binding<DeskEdgePick> { selectedEdge ?? $localEdge }
    private var input:Int { edge.wrappedValue.input }
    private var rising:Bool { edge.wrappedValue.rising }
    private var draft:DeskEdgePick { edge.wrappedValue }
    private var hysteresis:InputHysteresis { draft.hysteresis }
    private var canPosition:Bool {receiver && profile.version>=144}
    private func canLoad(_ i:Int)->Bool {receiver && profile.version>=142 && profile.range(i)<=5000}
    private var span:Int {profile.range(input)}
    private var preset:TomicFrontPreset? {
        profile.split ? TomicFrontPreset(encoded:UInt64(profile.testPresetField),api:profile.api):nil
    }

    init(profile:TomicProfile,receiver:Bool,joint:Bool=false,pick:Binding<DeskEdgePick>?=nil,segments:Binding<DeskSegmentDraft>,enabled:Bool,expanded:Binding<Bool>?=nil,check:((SenseChoice,InputDepth,InputOrigin,Int,InputHoldoff,Bool,InputDeadline)->Void)?=nil) {
        self.expanded=expanded
        self.joint=joint
        self.receiver=receiver
        self.profile=profile
        self.enabled=enabled
        self.check=check
        selectedEdge=pick
        _segments=segments
        _localEdge=State(initialValue:DeskEdgePick(input:profile.card=="A" ? 0:1,rising:profile.card=="A"))
    }

    @ViewBuilder private var widthControl:some View {
        if receiver && profile.version>=147 {
            Picker(L("Hardware hysteresis · fraction of span"),selection:edge.hysteresis) {
                Text(L("Default")).tag(InputHysteresis.automatic)
                Text(verbatim:"1%").tag(InputHysteresis.narrow)
                Text(verbatim:"5%").tag(InputHysteresis.medium)
                Text(verbatim:"10%").tag(InputHysteresis.wide)
            }.pickerStyle(.segmented).disabled(!enabled)
            DeskHint(L("The rearm threshold includes an extra margin from this card’s table. The requested edge level stays fixed."))
        }
    }

    @ViewBuilder private func thresholdResult(_ c:SenseChoice,settings:TomicPosition) -> some View {
        let mv=c.levelText
        if let p=DeskEdgeEstimate(c,profile:profile,path:settings,input:input,rising:rising,receiver:receiver) {
            Text(L("Low DAC {0} · high DAC {1}",p.lowDAC,p.highDAC))
                .font(.caption.monospacedDigit())
            SD200SenseLevels(low:p.lowMV,high:p.highMV,rising:rising)
            if let request=c.hysteresis.requestedMV(rangeMV:c.rangeMV) {
                Text(L("Hysteresis request {0} mV · calibrated spacing {1} mV",
                       request.formatted(),String(format:"%.3f",p.highMV-p.lowMV)))
                    .font(.caption.monospacedDigit())
            }
            if let check {
                Button(joint ? L("{0} edges · A{1} · {2} mV → both cards",requested.rawValue,input,mv) :
                   receiver ? L("{0} edges · {1}{2} · {3} mV",requested.rawValue,profile.card,input,mv)
                            : L("Quiet check · {0}{1} · {2} mV",profile.card,input,mv)) {
                    check(c,requested,activeOrigin,requestArm,activeHoldoff,series,activeDeadline)
                }.disabled(!enabled)
            } else if draft.inMillivolts {
                Button(L("Apply trigger level")) {edge.wrappedValue.setSteps(c.levelUV*2/c.rangeMV)}
            }
        } else {
            DeskHint(L("The calibration table does not support this threshold."))
        }
    }

    @ViewBuilder private func stepPicker(_ settings:TomicPosition) -> some View {
        let fine=receiver && profile.version>=224
        let stride=fine ? 1:SenseChoice.stepUnits(rangeMV:span,version:profile.version,receiver:receiver)
        let first=receiver && profile.version>=136 ? 0:40
        let bound=fine ? 500:100/stride*stride
        let position=Binding<Int>(get:{
            min(bound,max(first,draft.level(span,fine:fine)/stride*stride))
        },set:{ edge.wrappedValue.magnitude=$0 })
        let spacing=fine ? span/2:span*5/2
        let step=SenseChoice.millivolts(spacing*stride)
        let steps=(draft.positive ? 1:-1)*position.wrappedValue
        let uv=steps*spacing
        let mv=SenseChoice.millivolts(uv)
        Picker(L("Threshold · {0} Vpp",TomicProfile.spanV(span)),selection:edge.positive) {
            Text(L("Positive level")).tag(true)
            Text(L("Negative level")).tag(false)
        }.pickerStyle(.segmented).disabled(uv==0)
        Stepper(L("Magnitude · {0} mV",SenseChoice.millivolts(abs(uv))),value:position,in:first...bound,step:stride)
        Text(L("Setpoint {0} mV · step {1} mV",mv,step)).font(.caption.monospacedDigit())
        let selected=fine
            ? SenseChoice.recordRequest(rangeMV:span,input:input,rising:rising,steps:steps,settings:settings,
                                        hysteresis:hysteresis,preset:preset,version:profile.version)
            : SenseChoice.request(rangeMV:span,input:input,rising:rising,steps:steps,settings:settings,
                                  hysteresis:hysteresis,preset:preset,version:profile.version,receiver:receiver)
        if fine {
            DeskHint(L("Adjacent setpoints may use the same trigger DAC code. Check the estimated level."))
        }
        if let c=selected,
           profile.sensePlan(key:c.key,receiver:receiver) != nil,
            (try? SenseReport.budget(profile,position:settings)) != nil {
            thresholdResult(c,settings:settings)
        } else {
            if abs(32*uv-(input==0 ? settings.first:settings.second)*span*1000)>8000*span {
                DeskHint(L("Move the trigger level closer to the selected center or reduce the offset."))
            } else if hysteresis != .automatic {
                DeskHint(L("Reduce hysteresis or move the threshold closer to the center to allow rearming."))
            } else {
                DeskHint(L("The calibration table does not support this threshold."))
            }
        }
    }

    var body:some View {
        let title=joint ? L("{0} hardware edges · A → PXI_Trig0 → B",requested.rawValue) :
            receiver ? L("Hardware edge records · {0}",profile.card):L("Check quiet comparator · {0}",profile.card)
        DisclosureGroup(check == nil ? L("Advanced options"):title,isExpanded:expanded ?? $localExpanded) {
            VStack(alignment:.leading,spacing:6) {
                if joint {
                    if depthOptions.count>1 {depthSelector}
                    if requested.rawValue>=4 {DeskHint(L("This record count has only been tested with simulated hardware."))}
                    if profile.version>=165 {originSelector}
                    if showDeadline {deadlineSelector}
                    if profile.version>=178 && intervals.count>1 {holdoffSelector}
                    if activeDeadline != .standard {
                        DeskHint(L("Keep cables disconnected. All {0} records must finish within {1} ms. One arm, no retry. Tested in simulation only.",requested.rawValue,activeDeadline.us/1000))
                    } else {
                        DeskHint(L("Keep both cards disconnected. A waits 40 ms at fixed offsets. Both cards must record {0} edges before DMA. This ends the driver session.",requested.rawValue))
                    }
                } else if receiver {
                    if canSegment {
                        depthSelector
                        if profile.version>=158 {originSelector}
                        if profile.version>=167 && intervals.count>1 {holdoffSelector}
                        if requested == .sixteen {
                            DeskHint(L("Both cards timed out cleanly with no edges. A full set of 16 external edges still needs verification."))
                        } else if requested != .two {
                            DeskHint(L("This record count has only been tested with simulated hardware."))
                        }
                    }
                    if canSegment && requested.canRenew(profile.version) {
                        renewalSelector
                    }
                    if showDeadline {deadlineSelector}
                    if check == nil {
                        DeskHint(L("All {0} edges must arrive within {1} ms for waveform transfer.",requested.rawValue,activeDeadline.us/1000))
                    } else if series {
                        DeskHint(L("Keep all cables disconnected. Manually capture up to four sets with the same settings. If any edge is missing after 40 ms, the series ends. Tested in simulation only."))
                    } else if requestArm==1 {
                        DeskHint(L("Keep cables disconnected. Each wait lasts up to 40 ms. Only a verified stop with zero records allows another wait. Four waits per card, tested in simulation."))
                    } else if activeDeadline != .standard {
                        DeskHint(L("Keep cables disconnected. All {0} records must finish within {1} ms. One arm, no retry. Tested in simulation only.",requested.rawValue,activeDeadline.us/1000))
                    } else if requested == .one {
                        DeskHint(L("Single shot. Keep cables disconnected. One edge must finish a record within 40 ms. This ends the driver session."))
                    } else {
                        DeskHint(L("Keep cables disconnected. All {0} edges must arrive within 40 ms for DMA. This is the last capture on this binding.",requested.rawValue))
                    }
                } else {
                    DeskHint(L("Keep all cables disconnected. Hold both offsets fixed for at least 10 ms. This check uses the rest of the binding. No waveform or DMA."))
                }
                if let settings=draft.path(profile,receiver:receiver) {
                    inputControls(settings)
                } else {
                    Button(L("Reset input path")) { edge.wrappedValue.resetPath() }
                }
            }.padding(.vertical,5)
        }
    }

    @ViewBuilder private func inputControls(_ settings:TomicPosition) -> some View {
        if receiver && profile.version>=139 {
            ForEach(0..<2,id:\.self) { i in
                let center=settings.offsetMV(i,rangeMV:profile.range(i))
                let capped=profile.range(i)==5000
                if profile.split {
                    Text(verbatim:"CH\(i) · \(TomicProfile.spanV(profile.range(i))) Vpp · \(profile.band(i)) MHz").font(mono(11))
                }
                if canLoad(i) {
                    Text(settings.summary(i,qualifiedMHz:profile.band(i))).font(mono(11))
                    if check != nil {
                        Picker(L("Termination"),selection:i==0 ? edge.load0:edge.load1) {
                            Text(verbatim:"1 MΩ").tag(false)
                            Text(verbatim:"50 Ω").tag(true)
                        }.pickerStyle(.segmented).disabled(!enabled || (capped && center != 0))
                    }
                }
                Picker(canLoad(i) ? L("Coupling"):L("Input {0} · 1 MΩ",i),selection:i==0 ? edge.ac0:edge.ac1) {
                    Text(verbatim:"DC").tag(false)
                    Text(verbatim:"AC").tag(true)
                }.pickerStyle(.segmented).disabled(!enabled)
                if canPosition {
                    Stepper(L("Input {0} · {1} mV",i,center.formatted(.number.precision(.fractionLength(0...5)))),
                            value:i==0 ? edge.offset0:edge.offset1,in:-4...4)
                        .disabled(!enabled || (capped && settings.impedanceOhms[i]==50))
                    let plan=settings.plan(profile,input:i)
                    if plan.status==PXIeTomicOK {
                        Text(L("Zero code {0} mV · offset DAC {1}",
                              (1000*plan.actualOffset).formatted(.number.precision(.fractionLength(3))),Int(plan.offsetDAC)))
                            .font(mono(11))
                    }
                }
            }
            if canPosition {
                Button(L("Center both")) {edge.wrappedValue.offset0=0;edge.wrappedValue.offset1=0}.disabled(!enabled || settings.centered)
                DeskHint(L("Offsets move in steps of 1/32 of the span. Trigger level stays relative to input zero. Keep it within 1/4 span of both zero and the selected center."))
                if profile.range(0)==5000 || profile.range(1)==5000 {
                    DeskHint(L("At 5 Vpp, center an input before selecting 50 Ω. Its offset stays at zero."))
                }
            }
            if settings.acMask>0 {
                DeskHint(L("AC coupling uses a hardware relay. Table estimates apply after coupling. The DC component and the settling time are unverified."))
            }
        }
        if settings.loadMask>0 {
            DeskHint(L("50 Ω switches the input relay for both records. Keep all cables disconnected. Impedance and bandwidth are requested values."))
        }
        if canLoad(input) {
            Text(verbatim:"\(TomicProfile.spanV(span)) Vpp").font(mono(11))
        } else if !profile.split {
            Text(verbatim:"1 MΩ \(settings.coupling.joined(separator:"/")) · \(TomicProfile.spanV(profile.testRangeMV)) Vpp · \(profile.testBandMHz) MHz")
                .font(mono(11))
        }
        Picker(L("Hardware trigger input"),selection:edge.input) {
            Text(profile.card+"0").tag(0)
            Text(profile.card+"1").tag(1)
        }.pickerStyle(.segmented)
        Picker(L("Analog edge"),selection:edge.rising) {
            Text(L("Rising")).tag(true)
            Text(L("Falling")).tag(false)
        }.pickerStyle(.segmented)
        if receiver && profile.version>=223 {
            Toggle(L("Enter trigger level in mV"),isOn:edge.inMillivolts)
        }
        widthControl
        if receiver && draft.inMillivolts && profile.version>=223 {
            if let front=TomicFrontPreset(encoded:UInt64(profile.testPresetField),api:profile.api) {
                SD200ThresholdEntry(profile:profile,preset:front,input:input,rising:rising,width:hysteresis,
                                    path:settings,shared:joint,acquisition:.records) { _,choice in
                    thresholdResult(choice,settings:settings)
                }
            }
        } else {
            stepPicker(settings)
        }
    }
}

private struct SD200SenseLevels: View {
    let low,high:Double
    let rising:Bool

    var body:some View {
        Text(L("From table · trigger {0} mV · rearm {1} mV",
               String(format:"%.3f",rising ? high:low),String(format:"%.3f",rising ? low:high)))
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
    }
}

private struct SD200SenseReadout: View {
    let report:SenseReport

    var body:some View {
        DisclosureGroup(L("Quiet check · {0}{1} · {2} mV",report.card,report.input,report.levelMV)) {
            VStack(alignment:.leading,spacing:5) {
                Text(L("No reference · {0} · {1} Vpp",report.rising ? L("Rising"):L("Falling"),TomicProfile.spanV(report.rangeMV)))
                SD200SenseLevels(low:report.lowMV,high:report.highMV,rising:report.rising)
                Text(L("Low DAC {0} · high DAC {1}",report.lowDAC,report.highDAC))
                    .font(.caption.monospacedDigit())
                ForEach(report.points.indices,id:\.self) { i in
                    let p=report.points[i]
                    Text(L("{0} µs · {1} groups written on board",p.us,p.raw/8))
                        .font(mono(11)).textSelection(.enabled)
                }
                DeskHint(L("The controller stopped and the front-end reset commands completed. The levels are table estimates."))
            }.padding(.vertical,5)
        }
    }
}

private struct SD200ReturnView: View {
    let analysis:ReturnResponse
    let index:Int
    private func number(_ value:Double)->String {value.formatted(.number.precision(.fractionLength(2)))}
    var body: some View {
        let step=analysis.change
        VStack(alignment:.leading,spacing:6) {
            Text(index==0 ? L("First record · hold the initial bias") :
                            L("Second record · change bias after local reference"))
                .foregroundStyle(DeskColor.accent)
            if index==1 {
                Text(L("Input {0} · bias DAC {1} → {2} · latch within {3} µs",
                       step.input,step.initialDAC,step.finalDAC,step.latchUS))
            }
            DeskHint(L("Only the second record changes the bias. Comparator off. Crossings are calculated from ADC codes after recording."))
            DisclosureGroup(L("Post-reference values · ADC codes")) {
                VStack(alignment:.leading,spacing:6) {
                    Text(L("Offline thresholds · {0} to {1} codes",number(step.lowCode),number(step.highCode)))
                    ForEach(0..<4,id:\.self) { n in
                        let lane=analysis.slots[index][n]
                        Text(L("Column {0} · {1} to {2} · change {3}",n,lane.minimum,lane.maximum,
                               number(lane.afterCodes-lane.beforeCodes)))
                        if let count=lane.crossings {
                            if let first=lane.firstCrossing {
                                DeskHint(L("Crossings {0} · first at +{1} groups",count,first))
                            } else {DeskHint(L("No sampled crossing"))}
                            if let t=lane.firstHalfBlock {
                                DeskHint(L("First half-step block · +{0} groups",t))
                            }
                        }
                    }
                }.font(mono(11)).textSelection(.enabled).padding(.vertical,4)
            }
        }
    }
}
