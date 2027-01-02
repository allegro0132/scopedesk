import SwiftUI

extension DeskDevices {
    var stateTitle: String {
        if state == .fault, let report=observation.bufferStop { return report.headline }
        return state.title
    }
}

/// One device entry point on the main toolbar, independent of the displayed trace.
struct DeskDeviceButton: View {
    @ObservedObject var desk: DeskModel
    var body: some View {
        Button { desk.openHardwareSettings() } label: {
            HStack(spacing: 6) {
                Circle().fill(desk.devices.state.tint).frame(width: 6, height: 6)
                Text(L("Hardware"))
                    .font(.system(size: 12, weight: .medium))
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold))
            }
            .padding(.horizontal, 9).frame(height: 28)
            .background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 7))
        }
        .buttonStyle(.plain).disabled(desk.locked)
        .help(desk.devices.stateTitle + " · " + L("Device settings"))
    }
}

private extension DeskDevices {
    var hardwareOverview:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        return !bufferMode && list.contains {$0.probe["FleetProtocol"]==1}
        #else
        return false
        #endif
    }
}

struct DeskDeviceToolbar: View {
    @ObservedObject var desk: DeskModel
    @ObservedObject var language: DeskLanguage

    var body: some View {
        HStack(spacing: 10) {
            PulseMark().frame(width: 32, height: 24)
            #if PXIE_NATIVE_DESK
            DeskNavigation(desk:desk)
            #else
            DeskDeviceButton(desk:desk)
            #endif
            WaveformUnitMenu()
            if !desk.devices.list.isEmpty {
                ViewThatFits(in:.horizontal) {
                    shortcuts(showTitles:true)
                    shortcuts(showTitles:false)
                }
            }
            Spacer(minLength:2)
            #if PXIE_NATIVE_DESK
            if !desk.devices.bufferMode && (desk.clockTarget != nil || desk.hasClock) {
                DeskClockButton(desk:desk,compact:true)
            }
            #endif
            Toggle(L("Auto-connect"), isOn: Binding(get: { desk.devices.automatic },
                                                    set: { desk.setAutomatic($0) }))
                .toggleStyle(.switch).controlSize(.small).fixedSize().disabled(desk.locked)
            Button { desk.rescanDevices() } label: {
                Label(desk.devices.automatic ? L("Rescan") : L("Connect once"), systemImage: "arrow.clockwise")
                    .frame(height: 27)
            }
            .buttonStyle(.borderless).disabled(desk.locked || desk.devices.scanning)
            .keyboardShortcut("r", modifiers: .command)
            DeskDivider(vertical: true).frame(height: 20)
            LanguageMenu(language: language)
            Button { desk.choose() } label: { Label(L("Open"), systemImage: "folder") }
                .buttonStyle(.plain).keyboardShortcut("o").disabled(desk.locked)
            Button {
                desk.returnFromDevices()
            } label: {
                Label(L("Back to trace"),
                      systemImage: "waveform")
                    .padding(.horizontal, 11).frame(height: 29)
                    .background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).disabled(desk.locked)
        }
        .font(.system(size: 12, weight: .medium)).lineLimit(1)
        .padding(.horizontal, 18).frame(height: 60).background(DeskColor.panel)
    }

    private func shortcuts(showTitles:Bool)->some View {
        HStack(spacing:5) {
            jump(.overview,L("Chassis"),"square.split.2x1",showTitles)
            if desk.devices.selectedCard != nil {
                jump(.module,L("Card details"),"memorychip",showTitles)
            }
            if !desk.devices.trigger && desk.duoMatch != nil {
                jump(.recordings,L("Playback"),"play.rectangle",showTitles)
            } else if !desk.devices.hardwareOverview && !desk.devices.trigger && desk.devices.selectedCard != nil && desk.hardware != nil {
                jump(.controls,desk.devices.bufferMode ? L("Advanced options"):L("Acquisition options"),"waveform",showTitles)
            }
        }.fixedSize()
    }

    private func jump(_ point:DeskDeviceJump.Place,_ label:String,_ icon:String,_ full:Bool)->some View {
        Button {desk.devices.jump=DeskDeviceJump(place:point)} label:{
            HStack(spacing:5) {
                Image(systemName:icon)
                if full {Text(label)}
            }
            .font(.system(size:12,weight:.medium))
            .padding(.horizontal,9).frame(height:28)
            .background(DeskColor.well,in:RoundedRectangle(cornerRadius:6))
        }
        .buttonStyle(.plain).accessibilityLabel(label).help(label)
    }
}

#if PXIE_NATIVE_DESK && os(macOS)
private struct DeskInputImpedance:View {
    @ObservedObject var scan:DeskFleetConsole.ScanState
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject var scope:DeskScopeGroup
    private var plan:FleetPlan {console.selected}
    private var mode:DeskScopeGroup.Mode {scope.mode(plan)}
    private var locked:Bool {
        desk.locked || desk.devicesSleeping || desk.replacingDriver || scope.locked(console)
    }
    @State private var pendingLoad:ScopeInput?
    let endpoint:InstrumentStatus.Card
    private var member:FleetPlan.Member? {
        plan.members.first {
            $0.id.port==endpoint.port && $0.id.registryID==endpoint.registryID &&
            $0.id.serviceID==endpoint.serviceID && $0.id.bdf==endpoint.bdf
        }
    }
    private var linkedLoad:Bool {
        plan.members.count==2 && plan.members.allSatisfy { member in
            console.rows.contains {$0.id==member.id && $0.supportsRecordLoad}
        }
    }
    private func canTerminate(_ key:ScopeInput)->Bool {
        !locked && !desk.readingTables && !scan.active && (mode == .independent || linkedLoad) && plan.buffer==nil &&
            !scope.layout.probe10.contains(key) && !console.reserved.contains(key.card) &&
            !console.squareModules.contains(key.card) &&
            console.rows.contains {$0.id==key.card && $0.state == .ready && $0.supportsLiveLoad && ($0.recordRing || ($0.supportsRecordLoad && $0.liveRefAvailable))}
    }
    private func setLoad(_ key:ScopeInput,low:Bool) {
        guard member?.id==key.card,desk.devices.current==endpoint,desk.devices.input==key.channel,
              desk.devices.selectedJack==nil,!desk.devices.trigger,!low || canTerminate(key) else {return}
        guard !locked else {return}
        if !low {scope.restoreHighImpedance(key,console:console);return}
        console.edit {draft in
            guard let i=draft.members.firstIndex(where:{$0.id==key.card}) else {return}
            let bit=1<<key.channel,old=draft.members[i].loadMask ?? 0
            draft.members[i].loadMask=old|bit
        }
        scope.issue=nil
        scope.reconcile(console)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:12) {
                let ch=desk.devices.input
                Text(verbatim:"P\(endpoint.port ?? 0) · CH\(ch)").font(mono(14,.bold))
                    .foregroundStyle(member.map {ScopeInput(card:$0.id,channel:ch).color} ?? DeskColor.accent)
                Label(L("Input impedance"),systemImage:"waveform.path").font(.headline)
                if let member,(0...1).contains(ch) {
                    loadControls(ScopeInput(card:member.id,channel:ch),low:((member.loadMask ?? 0) & (1<<ch)) != 0)
                }
                Text(verbatim:plan.name).foregroundStyle(DeskColor.muted).lineLimit(1)
                Spacer(minLength:0)
            }
            if let member {
                let key=ScopeInput(card:member.id,channel:desk.devices.input)
                Text(L("Applied during capture. Inputs return to 1 MΩ after stopping."))
                    .foregroundStyle(DeskColor.muted)
                if scope.locked(console) {
                    Text(L("Stop the group before changing its setup."))
                } else if (mode != .independent && !linkedLoad) || plan.buffer != nil {
                    Text(L("Select independent acquisition to enable 50 Ω."))
                } else if scope.layout.probe10.contains(key) {
                    Text(L("50 Ω is unavailable with a 10× passive probe."))
                } else if console.squareModules.contains(key.card) {
                    Text(L("Turn off PFI 1 before selecting 50 Ω."))
                }
            } else {
                Text(L("Select this module in the acquisition group to configure its inputs."))
            }
        }.font(.system(size:12)).padding(15)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:14))
        .accessibilityIdentifier("desk.hardware.impedance")
            .alert(item:$pendingLoad) {key in
                Alert(title:Text(verbatim:key.card.label+" CH \(key.channel) · 50 Ω"),
                      message:Text(L("Disconnect passive probes. Verify the source supports 50 Ω and peaks never exceed ±5 V. Applies to software and hardware capture until changed. Stop restores high impedance.")),
                      primaryButton:.destructive(Text(L("Use 50 Ω"))) {setLoad(key,low:true)},
                      secondaryButton:.cancel())
            }
        .task {
            if console.rows.isEmpty { _=await scope.discover(console,desk:desk,force:true) }
        }
    }

    private func loadControls(_ key:ScopeInput,low:Bool)->some View {
        HStack(spacing:4) {
            Button("1 MΩ") {setLoad(key,low:false)}
                .buttonStyle(Chip(color:DeskColor.accent,active:!low)).disabled(locked)
                .accessibilityAddTraits(low ? []:.isSelected)
                .accessibilityIdentifier("desk.load.\(key.card.port).\(key.channel).high")
            Button("50 Ω") {pendingLoad=key}
                .buttonStyle(Chip(color:DeskColor.amber,active:low)).disabled(low || !canTerminate(key))
                .accessibilityAddTraits(low ? .isSelected:[])
                .accessibilityIdentifier("desk.load.\(key.card.port).\(key.channel).low")
        }.fixedSize()
        .accessibilityElement(children:.contain)
        .accessibilityLabel(Text(verbatim:key.card.label+" CH\(key.channel)"))
    }
}
#endif

struct DeskDeviceWorkspace: View {
    @ObservedObject var desk: DeskModel
    @State private var signalMap:DeskSignalMap?
    private var devices: DeskDevices { desk.devices }
    private var state: DeskDeviceState { devices.state }
    private var completedLaunch:SD200Target? {
        guard state == .finished,devices.observation.state == .finished,
              let status=devices.observation.trusted,status==desk.hardware,
              let target=try? SD200Target(status),LaunchPair.hasData(target.cards.map(\.probe)) else {return nil}
        return target
    }
    private var stopped:DeskJointHalt? {
        guard state==devices.observation.state else {return nil}
        return DeskJointHalt(devices.observation)
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    #if PXIE_NATIVE_DESK
                    recoveryActions
                    DeskDriverGuide(desk:desk)
                    #endif
                    if devices.bufferMode,let target=desk.hardware.flatMap({try? SD200Target($0)}) {
                        if target.hasLiveHistory && !target.canResumeBuffer {
                            Label(L("Buffer unavailable. Check the last transfer and driver status."),systemImage:"exclamationmark.triangle")
                                .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
                        }
                    }
                    if devices.list.isEmpty {
                        empty
                    } else {
                        chassis
                        if let selection=devices.selectedJack {
                            DeskJackPanel(desk:desk,selection:selection)
                                .id(selection.id)
                                .id(DeskDeviceJump.Place.module)
                        } else {
                            moduleContent
                        }
                    }
                }
                .padding(.horizontal, 24).padding(.vertical, 22)
                .frame(maxWidth: 1100, alignment: .leading)
                .frame(maxWidth: .infinity)
                .id(DeskDeviceJump.Place.overview)
            }
            .onAppear {
                if devices.jump?.place == .module {reader.scrollTo(DeskDeviceJump.Place.module,anchor:.top)}
            }
            .onChange(of:devices.jump) { target in
                guard let point=target?.place,point == .overview || point == .module || point == .held || point == .recordings || point == .controls || point == .threshold || point == .safety else {return}
                reader.scrollTo(point,anchor:.top)
            }
        }
        .background(DeskColor.background)
        .sheet(item:$signalMap) { map in
            DeskSignalPanel(desk:desk,map:map)
        }
    }

    @ViewBuilder private var moduleContent:some View {
        #if PXIE_NATIVE_DESK && os(macOS)
        if devices.hardwareOverview,let endpoint=devices.current,endpoint.channels==2,!devices.trigger {
            DeskInputImpedance(scan:desk.fleet.scanState,desk:desk,console:desk.fleet,scope:desk.scopeGroup,endpoint:endpoint)
                .id(endpoint.attachment.registryID)
        }
        #endif
        if let stopped {DeskJointStopPanel(stop:stopped)}
        if let target=completedLaunch,let receipt=desk.sdStartCheck,
           let trace=DeskStartTrace(receipt,target:target) {
            DeskLaunchResult(trace:trace)
        }
        if !devices.hardwareOverview,!devices.bufferMode,!devices.trigger,devices.selectedCard != nil,
           let target=desk.hardware.flatMap({try? SD200Target($0)}) {
            DeskDeviceMethods(desk:desk,target:target)
        }
        let match=devices.trigger && stopped==nil ? nil:desk.jointMatch
        let resume=devices.selectedCard != nil && match?.latest.first.map({$0.number<JointSeriesPass.limit})==true && devices.state == .ready
        // Route-specific controls belong next to the connector.
        // Keep stopped analog records prominent on CH0/CH1.
        let settingsFirst = resume || devices.trigger || devices.current?.channels != 2
        let duo=devices.trigger ? nil:desk.duoMatch
        if let duo,!settingsFirst {
            DeskDuoShelf(desk:desk,match:duo).id(DeskDeviceJump.Place.recordings)
        }
        if let match,!settingsFirst {
            DeskJointShelf(desk:desk,match:match).id(DeskDeviceJump.Place.recordings)
        }
        if let offer=desk.planOffer {
            DeskHeldPlanView(desk:desk,offer:offer).id(DeskDeviceJump.Place.held)
        }
        if let endpoint = devices.current,
           !devices.hardwareOverview || devices.state != .ready || endpoint.channels != 2 || devices.trigger {
            details(endpoint)
        }
        if let duo,settingsFirst {
            DeskDuoShelf(desk:desk,match:duo).id(DeskDeviceJump.Place.recordings)
        }
        if let match,settingsFirst {
            DeskJointShelf(desk:desk,match:match).id(DeskDeviceJump.Place.recordings)
        }
        if !devices.hardwareOverview,desk.bufferTimeout == nil, !devices.trigger, let target = desk.hardware.flatMap({ try? SD200Target($0) }) {
            let paths=desk.analogPaths(target)
            if !paths.isEmpty {DeskAnalogPanel(desk:desk,target:target,paths:paths)}
        }
        DeskConnectionControls(desk:desk).id(DeskDeviceJump.Place.module)
            .font(.system(size:12.5)).controlSize(.small).disabled(desk.locked)
    }

    #if PXIE_NATIVE_DESK
    // Recovery belongs with the device status, outside the scope toolbars.
    @ViewBuilder private var recoveryActions:some View {
        let snapshot=devices.observation
        if desk.resettingPair {
            ProgressView(L("Resetting both cards…"))
        } else if state == .fault {
            Label(snapshot.resetPair == nil ? L("Reset unavailable. Check PCI and DMA status before continuing.") :
                  L("Release both card sessions and reconnect."),systemImage:"exclamationmark.triangle")
                .foregroundStyle(DeskColor.amber)
            Button(L("Reset")) {desk.resetPair(snapshot)}
                .disabled(!desk.recoveryAllowed || snapshot.resetPair == nil)
                .accessibilityIdentifier("desk.resetPair")
        } else if let plan=desk.recoverySetup,desk.showingLive || !desk.selfTestAvailable || devices.bufferMode {
            Text(L("Disconnect all external cables for setup. Configure inputs after setup passes."))
                .fixedSize(horizontal:false,vertical:true)
            Button(L("Cables disconnected · Reinitialize")) {desk.reinitialize(plan)}
                .disabled(!desk.recoveryAllowed)
                .accessibilityIdentifier("desk.reinitialize")
        }
    }
    #endif

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 12) {
                Text(devices.bufferMode ? "Buffer":devices.list.isEmpty ? L("Device discovery") : "NI SD200")
                    .font(.system(size: 25, weight: .semibold))
                HStack(spacing: 6) {
                    Circle().fill(state.tint).frame(width: 6, height: 6)
                    Text(stopped==nil || state != .fault ? devices.stateTitle:L("Cards found · capture stopped"))
                }
                .font(.system(size: 12, weight: .medium)).foregroundStyle(state.tint)
                .padding(.horizontal, 10).padding(.vertical, 5)
                .background(state.tint.opacity(0.10), in: Capsule())
                Spacer()
                if devices.scanning {
                    ProgressView().controlSize(.small)
                } else if let time = devices.checkedAt {
                    HStack(spacing: 5) {
                        Image(systemName: "clock")
                        Text(time, style: .time).monospacedDigit()
                    }.font(.caption).foregroundStyle(DeskColor.muted)
                        .help(L("Last change or manual scan"))
                }
            }
            if let extra=devices.observation.status?.otherTunnelFunctions,extra>0 {
                Label(L("The 8379 inventory includes {0} additional PCI functions. Pair setup and dual-card capture are unavailable.",extra),
                      systemImage:"exclamationmark.triangle")
                    .font(.system(size:13)).foregroundStyle(DeskColor.amber)
                    .fixedSize(horizontal:false,vertical:true)
            }
            if let report=devices.observation.bufferStop,state == .fault {
                Text((report.details+[L("Hardware controls are locked. Saved records can still be opened.")]).joined(separator:"\n"))
                    .font(.system(size:13)).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true)
            } else if stopped != nil,state == .fault {
                Text(L("Hardware controls are locked. Saved records can still be opened."))
                    .font(.system(size:13)).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true)
            } else if completedLaunch != nil {
                Text(launchSummary)
                    .font(.system(size:13)).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true)
            } else if devices.trigger,state == .ready,DeskTriggerJack(devices) != nil {
                Text(L("Preview TRIG thresholds or select CH0 or CH1 for capture settings."))
                    .font(.system(size:13)).foregroundStyle(DeskColor.muted)
            } else if (!devices.hardwareOverview || state != .ready) &&
                        (state != .cold || (devices.observation.status?.otherTunnelFunctions ?? 0)==0) {
                Text(devices.bufferMode && state == .ready ?
                     L("Check the trigger input, edge and segment count before starting capture."):state.explanation)
                    .font(.system(size: 13)).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var launchSummary:String {
        if let target=completedLaunch,let receipt=desk.sdStartCheck,DeskStartTrace(receipt,target:target) != nil {
            return L("A + B · both write cursors advanced after one start. No waveform DMA.")
        }
        if desk.readingTables || desk.tablePreview == .idle && desk.sdProfiles.isEmpty {
            return L("Checking the saved start receipt…")
        }
        return L("Start details unavailable. Load the driver reports to check the receipt.")
    }

    private var empty: some View {
        VStack(spacing: 19) {
            Image(systemName: "cable.connector")
                .font(.system(size: 42, weight: .light)).foregroundStyle(DeskColor.accent)
                .frame(width: 94, height: 94)
                .background(DeskColor.accent.opacity(0.08), in: Circle())
            Text("PXIe-8379  +  PXIe-5160").font(mono(16, .medium))
            Text(L("Local Thunderbolt connection")).font(.callout).foregroundStyle(DeskColor.muted)
            Button(desk.devices.automatic ? L("Rescan") : L("Connect once")) { desk.rescanDevices() }
                .controlSize(.large).disabled(desk.locked || devices.scanning)
        }
        .frame(maxWidth: .infinity, minHeight: 350)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 14))
    }

    private var chassis: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Label(L("Chassis layout"), systemImage: "square.split.2x1")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if devices.offlinePair {
                    Button {signalMap=DeskSignalMap(desk.devices)} label:{
                        Label(L("Signal paths"),systemImage:"point.3.connected.trianglepath.dotted")
                            .font(.system(size:12,weight:.medium))
                    }
                    .buttonStyle(.borderless).foregroundStyle(DeskColor.accent)
                    .disabled(desk.locked || desk.waitingForDevice || devices.scanning || devices.rechecking)
                    DeskDivider(vertical:true).frame(height:15)
                }
                if let card=devices.selectedCard {
                    DeskCalibrationButton(desk:desk,card:card).id(card)
                    DeskDivider(vertical:true).frame(height:15)
                }
                let controllers=devices.observation.status?.controllers?.count ?? 0
                let modules=devices.observation.status?.cards.count ?? 0
                let bridges=controllers==1 ? L("1 controller"):L("{0} controllers",controllers)
                let cards=modules==1 ? L("1 digitizer"):L("{0} digitizers",modules)
                Text(verbatim:bridges+" · "+cards)
                    .font(.system(size: 12)).foregroundStyle(DeskColor.muted)
            }
            let marker=desk.triggerMarker
            let columns = min(3, max(1, devices.list.count))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: columns), spacing: 10) {
                ForEach(devices.list.indices, id: \.self) { i in
                    DeskModule(desk: desk, endpoint: devices.list[i], index: i, marker:marker)
                }
            }
        }
        .padding(15)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(DeskColor.line))
    }

    @ViewBuilder private func details(_ item: InstrumentStatus.Card) -> some View {
        if item.channels == 0 {
            if let map=DeskBusMap(devices) {DeskBackplane(desk:desk,map:map)}
        } else if devices.trigger {
            if let jack=DeskTriggerJack(devices) {
                DeskTriggerJackPanel(desk:desk,jack:jack)
            } else {
                DeskModuleDetails(endpoint:item)
            }
        } else if let name = devices.selectedCard, let status = desk.hardware,
                  let target = try? SD200Target(status), status.card(name) == item {
            let edge = name == "A" ? $desk.devices.edgeA : $desk.devices.edgeB
            if let draft=desk.groupEditor(target),desk.sdProfiles.count==2,
               let first=desk.sdProfiles.first,first.card=="A",
               first.registryID==target.cards[0].identity,
               let p=first.qualified(TomicFrontPreset(snapshot:target.cards[0].probe)) {
                DeskGroupPanel(desk:desk,target:target,draft:draft,profile:p)
            } else if devices.preferred == .hardware, edge.wrappedValue.input == devices.input,
               desk.canConfigureEdge(name,target:target), target.frontTests > (name == "A" ? 0:1) {
                if let profile=desk.sdProfiles.first(where: { $0.card == name && $0.registryID == item.identity })?
                    .qualified(TomicFrontPreset(snapshot:item.probe)), profile.version >= 224 {
                    DeskTriggerPanel(profile:profile,pick:edge)
                } else {
                    DeskInputDetails(desk:desk,target:target,name:name)
                }
                DeskSegmentPlanner(draft:name=="A" ? $desk.devices.segmentsA:$desk.devices.segmentsB,
                                   version:target.version,joint:false,label:L("Full rate")+" · "+name)
                    .disabled(desk.locked || desk.readingTables)
            } else if devices.preferred == .sharedInput,
                      target.actions(seconds:desk.sdSeconds).contains(.jointInput) {
                DeskSegmentPlanner(draft:$desk.devices.segmentsAB,version:target.version,joint:true,
                                   label:L("A → B · shared reference"))
                    .disabled(desk.locked || desk.readingTables)
                if desk.sdProfiles.count==2, name=="A", devices.sharedEdge.input == devices.input,
                   let profile=desk.sdProfiles.first(where:{$0.card=="A" && $0.registryID==item.identity})?
                    .qualified(TomicFrontPreset(snapshot:item.probe)), profile.version >= 224 {
                    DeskTriggerPanel(profile:profile,pick:$desk.devices.sharedEdge)
                } else {
                    DeskInputDetails(desk:desk,target:target,name:name)
                }
            } else {
                DeskInputDetails(desk: desk, target: target, name: name)
            }
        } else {
            DeskModuleDetails(endpoint: item)
            if item.channels==4,(0..<4).contains(devices.input) {
                DeskFourInputPreview(input:devices.input).id(item.attachment.registryID)
            }
            if let name = devices.selectedCard, desk.canDraftInput(name) {
                VStack(alignment:.leading,spacing:12) {
                    HStack {
                        let path = name + String(devices.input)
                        Text(verbatim:path).font(mono(14,.bold)).foregroundStyle(DeskColor.trace(path))
                        Text(L("Offline input preset")).font(.headline)
                        Spacer()
                        Text(L("Setup · 1 MΩ DC")).font(.caption).foregroundStyle(DeskColor.muted)
                    }
                    Text(L("Review and recall this preset after the driver connects. Saving never changes the card."))
                        .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                    DeskFrontEditor(desk:desk,name:name,offline:true)
                }
                .font(.system(size:12)).padding(17)
                .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12)).disabled(desk.locked)
            }
        }
        if let name=devices.selectedCard,desk.canDraftInput(name) {
            let editor=desk.planEditor(name)
            DeskOfflineSegmentPlanner(dual:devices.offlinePair,editor:editor)
                .id("seg-"+item.identity)
        }
    }
}

private struct DeskFourInputPreview:View {
    let input:Int
    @State private var choice=DeskFourInputMode.selected
    private var members:[Int] {choice.inputs(focused:input)}
    var body:some View {
        VStack(alignment:.leading,spacing:11) {
            HStack(spacing:12) {
                Text(L("Four-channel rate preview")).font(.headline)
                Spacer(minLength:5)
                Text(L("Inventory only")).foregroundStyle(DeskColor.amber).font(.caption.bold())
            }
            Picker(L("Channel combination"),selection:$choice) {
                Text(verbatim:"CH"+String(input)).tag(DeskFourInputMode.selected)
                Text(verbatim:"CH0 + CH2").tag(DeskFourInputMode.pair)
                Text(L("All four inputs")).tag(DeskFourInputMode.all)
            }
            .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("desk.four.mode")
            HStack(spacing:12) {
                ForEach(0..<4,id:\.self) { ch in
                    let on=members.contains(ch)
                    VStack(spacing:5) {
                        Text(verbatim:"CH"+String(ch)).font(mono(12,.semibold))
                        GeometryReader { g in
                            ZStack(alignment:.leading) {
                                Capsule().fill(DeskColor.raised)
                                Capsule().fill(DeskColor.accent)
                                    .frame(width:on ? g.size.width*CGFloat(choice.maximumHz)/2_500_000_000:0)
                            }
                        }.frame(height:6)
                        Text(verbatim:on ? (choice == .all ? "1.25 GS/s":"2.5 GS/s"):"—").font(mono(12))
                    }.frame(maxWidth:.infinity).foregroundStyle(on ? DeskColor.ink:DeskColor.muted)
                }
            }
            .padding(12).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
            Text(L("NI maximum per active input. CH0 and CH2 form the high-rate pair. Capture controls require two 2-channel modules."))
                .font(.callout).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
        .padding(16).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .onChange(of:input) { _ in choice = .selected }
    }
}

private struct DeskModule: View {
    @ObservedObject var desk: DeskModel
    let endpoint: InstrumentStatus.Card
    let index: Int
    let marker:DeskTriggerMarker?
    private var bridge: Bool { endpoint.channels == 0 }
    private var chosen: Bool { desk.devices.selected == index }
    private var name: String {
        if bridge { return "PXIe-8379" }
        return "PXIe-5160"
    }
    private var role: String {
        guard endpoint.channels==2, desk.devices.list.filter({ $0.port == endpoint.port }).count == 1 else { return "" }
        return endpoint.port == 2 ? "A" : endpoint.port == 3 ? "B" : ""
    }
    private var edge: Color { chosen ? DeskColor.accent : DeskColor.line }

    var body: some View {
        let binding = desk.devices.observation.binding
        VStack(spacing: 0) {
            Button { desk.showModule(index,binding:binding,endpoint:endpoint) } label: {
                HStack(spacing: 6) {
                    if !role.isEmpty {
                        Text(role).font(mono(12, .bold)).foregroundStyle(DeskColor.well)
                            .frame(width: 20, height: 20)
                            .background(DeskColor.trace(role+"0"), in: RoundedRectangle(cornerRadius: 4))
                    } else if bridge {
                        Image(systemName: "bolt.fill").foregroundStyle(DeskColor.accent)
                    }
                    Text(name).font(.system(size: 14, weight: .semibold))
                    Spacer(minLength: 3)
                    Text(endpoint.port.map { L("Port {0}", $0) } ?? "—")
                        .font(.caption).foregroundStyle(DeskColor.muted)
                }
                .frame(height: 29).contentShape(Rectangle())
            }
            if bridge {
                Button { desk.showModule(index,binding:binding,endpoint:endpoint) } label: {
                    VStack(spacing: 9) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 12)
                                .fill(DeskColor.well)
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(DeskColor.muted, lineWidth: 2))
                                .frame(width: 62, height: 25)
                            Capsule().fill(DeskColor.muted).frame(width: 37, height: 4)
                        }
                        Text("Thunderbolt").font(mono(11, .medium))
                    }
                    .frame(maxWidth: .infinity, minHeight: 119).contentShape(Rectangle())
                }
            } else {
                HStack(spacing: 4) {
                    ForEach(0..<min(4, max(0, endpoint.channels ?? 0)), id: \.self) { n in
                        connector(n, false)
                    }
                    if endpoint.channels == 2 { connector(0, true) }
                }
                .frame(height: 83)
                HStack(spacing:3) {
                    ForEach(DeskSMBJack.allCases) { jack in
                        if let selection=DeskSMBSelection(jack,in:desk.devices,index:index) {
                            let active=chosen && desk.devices.selectedJack?.jack==jack
                            let tint=active ? DeskColor.accent:DeskColor.muted
                            Button {desk.inspectJack(selection)} label:{
                                VStack(spacing:4) {
                                    Circle().fill(DeskColor.background)
                                        .frame(width:9,height:9)
                                        .overlay(Circle().stroke(tint,lineWidth:1.5))
                                        .overlay(Circle().fill(tint).frame(width:3,height:3))
                                        .accessibilityHidden(true)
                                    Text(verbatim:jack.rawValue).font(mono(10,.medium))
                                        .foregroundStyle(tint).lineLimit(1).minimumScaleFactor(0.85)
                                }.frame(maxWidth:.infinity,minHeight:29).background(active ? DeskColor.accent.opacity(0.12):.clear,in:RoundedRectangle(cornerRadius:5)).contentShape(Rectangle())
                            }
                            .accessibilityAddTraits(active ? .isSelected:[])
                            .accessibilityLabel([role,jack.rawValue,jack.purpose].joined(separator:" "))
                            .help(jack.rawValue+" · SMB · "+jack.purpose)
                        }
                    }
                }.frame(height:29).padding(.bottom,7)
            }
            DeskDivider()
            Button { desk.showModule(index,binding:binding,endpoint:endpoint) } label: {
                HStack {
                    Text(endpoint.linkLabel)
                    Spacer()
                    Text(endpoint.bdf).foregroundStyle(DeskColor.muted)
                }
                .font(mono(11)).padding(.top, 10).contentShape(Rectangle())
            }
        }
        .padding(12)
        .background(chosen ? DeskColor.accent.opacity(0.055) : DeskColor.well.opacity(0.7),
                    in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(edge, lineWidth: chosen ? 1.35 : 1).allowsHitTesting(false))
        .buttonStyle(.plain).disabled(desk.locked)
    }

    private func connector(_ n: Int, _ trigger: Bool) -> some View {
        let active = chosen && desk.devices.selectedJack==nil && desk.devices.trigger == trigger && (trigger || desk.devices.input == n)
        let color = trigger ? (active ? DeskColor.holdMean:DeskColor.muted) : (role.isEmpty ? DeskColor.blue : DeskColor.trace(role+String(n)))
        let label = trigger ? "TRIG" : "CH" + String(n)
        let source = !trigger && marker?.source==role+String(n)
        let hint = source ? L("Trigger source · {0} {1}",role+String(n),marker?.arrow ?? ""):label
        let observed=desk.devices.observation.binding
        return Button { desk.selectJack(index,input:n,trigger:trigger,expected:observed) } label: {
            VStack(spacing: 7) {
                ZStack {
                    Circle().fill(LinearGradient(colors: [Color.white.opacity(0.76),Color.gray.opacity(0.35),
                                                          Color.white.opacity(0.65)], startPoint: .topLeading, endPoint: .bottomTrailing))
                    Circle().fill(DeskColor.well).padding(3)
                    Circle().stroke(color.opacity(0.85), lineWidth: 1.5).padding(6)
                    Circle().fill(color).padding(12)
                }
                .frame(width: endpoint.channels == 4 ? 29 : 34, height: endpoint.channels == 4 ? 29 : 34)
                .overlay(Circle().stroke(active ? color : .clear, lineWidth: 1.5).padding(-3))
                Text(verbatim:source ? label+" "+(marker?.arrow ?? ""):label)
                    .font(mono(11,source ? .bold:.medium)).foregroundStyle(active || source ? color : DeskColor.muted)
            }
            .frame(maxWidth: .infinity).frame(height: 75).contentShape(Rectangle())
        }
        .accessibilityLabel(name + " " + role + " " + hint).help(hint)
        .accessibilityIdentifier("desk.jack."+String(endpoint.port ?? 0)+"."+label)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

extension InstrumentStatus.Card {
    var linkLabel: String {
        guard let generation, let lanes, generation > 0, lanes > 0 else { return L("Link unknown") }
        return "Gen\(generation) ×\(lanes)"
    }
}


private struct DeskModuleDetails: View {
    let endpoint: InstrumentStatus.Card

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(endpoint.channels == 0 ? "PXIe-8379" : "PXIe-5160").font(.headline)
                if let count = endpoint.channels, count > 0 { Text(L("{0} inputs", count)).foregroundStyle(DeskColor.muted) }
                Spacer()
                DeskDriverLabel(card:endpoint, missing:L("Inventory only"))
                    .foregroundStyle(DeskColor.muted)
            }
            HStack {
                Text("PCI  " + endpoint.bdf)
                Spacer()
                Text(endpoint.linkLabel)
                Spacer()
                Text(endpoint.identity).textSelection(.enabled)
            }.font(mono(12))
            if let assigned = endpoint.probe["ChassisPort"], assigned != endpoint.port {
                Text(L("The service has no valid binding for this port.")).foregroundStyle(DeskColor.amber)
            }
        }
        .padding(16).background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct DeskFrontEditor: View {
    @ObservedObject var desk: DeskModel
    let name: String
    let offline: Bool
    private var draft: Binding<SD200FrontSelection> { name == "A" ? $desk.devices.a : $desk.devices.b }
    private var path: String { name + String(desk.devices.input) }
    private var port: Int { name == "A" ? 2 : 3 }
    private var current: DeskInputPreset? { DeskInputPreset(draft.wrappedValue,port:port) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            DeskFrontGrid(desk:desk)
            if !offline {
                Text(draft.wrappedValue.independent
                     ? L("Draft for {0}. Applied during the front-end check.",path)
                     : L("Both inputs on {0} share this draft until the front-end check.",name))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
            Divider()
            if let memory=desk.presetSelection {
                DeskPresetBar(desk:desk,memory:memory)
            }
            if let draft=desk.frontTriggerDraft,let card=desk.devices.current {
                Divider()
                DeskDraftTriggerView(draft:draft)
                    .id(card.identity+"-"+String(card.serviceID ?? 0)+"-"+draft.source)
                    .disabled(desk.waitingForDevice)
            }
        }.onChange(of:current) { _ in
            desk.sdDisconnected = false
            desk.confirmSingle = false
        }
    }

}

private struct DeskInputDetails: View {
    @ObservedObject var desk: DeskModel
    let target: SD200Target
    let name: String
    private var path: String { name + String(desk.devices.input) }
    private var row: Int { name == "A" ? 0 : 1 }
    private var card: InstrumentStatus.Card { target.cards[row] }

    var body: some View {
        Group {
            if desk.canDraftInput(name) {
                VStack(alignment:.leading,spacing:12) {
                    heading
                    DeskFrontEditor(desk:desk,name:name,offline:false)
                    DeskDivider()
                    HStack(spacing:15) {
                        Text(L("Card {0}",name)).fontWeight(.medium)
                        rowCheck(L("FPGA and ADC"), !target.cold)
                        rowCheck(L("Calibration table"), target.tables > row)
                        rowCheck(L("ADC adjustment"), target.adjusted > row)
                        rowCheck(L("Analog front end"), target.frontTests > row)
                    }.font(.caption)
                }
            } else {
                fixedDetails
            }
        }
        .font(.system(size: 12)).padding(17)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 12))
        .disabled(desk.locked)
    }

    private var heading:some View {
        HStack(spacing: 9) {
            Text(path).font(mono(14, .bold)).foregroundStyle(DeskColor.trace(path))
            Text(L("Analog front end")).font(.headline)
            Spacer()
            Text(L("Setup · 1 MΩ DC")).font(.caption).foregroundStyle(DeskColor.muted)
        }
    }

    private var fixedDetails:some View {
        HStack(alignment: .top, spacing: 21) {
            VStack(alignment: .leading, spacing: 13) {
                heading
                if let preset = TomicFrontPreset(snapshot:card.probe), row < target.frontTests {
                    let i = desk.devices.input
                    Text(TomicProfile.spanV(preset.range(i))+" Vpp   ·   "+String(preset.band(i))+" MHz")
                        .font(mono(16,.medium))
                    Text(L("Front-end check complete. Range and filter are fixed for this session."))
                        .foregroundStyle(DeskColor.muted)
                    triggerPick
                } else {
                    Text(L("Input setup is unavailable for the current acquisition path."))
                        .foregroundStyle(DeskColor.muted)
                }
            }.frame(maxWidth:.infinity, alignment:.leading)
            DeskDivider(vertical: true)
            VStack(alignment:.leading, spacing:10) {
                Text(L("Card {0}",name)).font(.headline)
                rowCheck(L("FPGA and ADC"), !target.cold)
                rowCheck(L("Calibration table"), target.tables > row)
                rowCheck(L("ADC adjustment"), target.adjusted > row)
                rowCheck(L("Analog front end"), target.frontTests > row)
            }.frame(width: 198, alignment: .leading)
        }
    }

    private func rowCheck(_ label:String, _ ready:Bool) -> some View {
        HStack(spacing:7) {
            Image(systemName:ready ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(ready ? DeskColor.accent : DeskColor.muted)
            Text(label).foregroundStyle(ready ? DeskColor.ink : DeskColor.muted)
        }
    }

    @ViewBuilder private var triggerPick: some View {
        let selection = name == "A" ? $desk.devices.edgeA : $desk.devices.edgeB
        if desk.devices.preferred == .sharedInput, name=="B", desk.canConfigureEdge("A",target:target) {
            Text(L("B receives the reference from A on PXI_Trig0.")).foregroundStyle(DeskColor.muted)
            Button(L("View shared trigger · A{0}",desk.devices.sharedEdge.input)) {
                desk.focusSharedSource(target:target)
            }
        } else if desk.canConfigureEdge(name, target:target) {
            if desk.devices.preferred == .hardware && selection.wrappedValue.input == desk.devices.input {
                HStack(spacing:12) {
                    Label(L("Trigger source · {0}", path), systemImage:"waveform.path")
                        .foregroundStyle(DeskColor.trace(path))
                    Picker(L("Analog edge"),selection:selection.rising) {
                        Text(L("Rising")).tag(true)
                        Text(L("Falling")).tag(false)
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:215)
                }
            } else {
                Button { desk.chooseEdge(name, target:target) } label: {
                    Label(L("Use {0} as trigger source",path),systemImage:"waveform.path")
                }
            }
            if !desk.readingTables && (desk.devices.preferred == .hardware ||
                (desk.devices.preferred == .sharedInput && name=="A")) && !desk.sdProfiles.contains(where: { $0.card == name }) {
                Button(L("Load calibration for the trigger level")) { desk.loadSD200Profiles(target) }
            }
        }
    }
}

private struct DeskSetupSteps: View {
    let target: SD200Target

    var body: some View {
        let steps = [L("FPGA and ADC"), L("Calibration table"), L("Analog front end"), L("Acquire")]
        let next = target.cold ? 0 : target.tables < 2 ? 1 : target.frontTests < 2 ? 2 : 3
        HStack(spacing: 10) {
            ForEach(steps.indices,id:\.self) { i in
                if i > 0 {
                    Rectangle().fill(DeskColor.line).frame(height:1)
                }
                HStack(spacing: 7) {
                    ZStack {
                        Circle().fill(i == next ? DeskColor.accent : DeskColor.raised)
                        if i < next {
                            Image(systemName:"checkmark").font(.system(size: 10, weight:.bold))
                                .foregroundStyle(DeskColor.accent)
                        } else {
                            Text(String(i+1)).font(mono(11,.semibold))
                                .foregroundStyle(i == next ? DeskColor.well : DeskColor.muted)
                        }
                    }.frame(width:21,height:21)
                    Text(steps[i]).font(.system(size:12,weight:i == next ? .semibold : .regular))
                        .foregroundStyle(i == next ? DeskColor.accent : DeskColor.muted)
                        .fixedSize()
                }
            }
        }.padding(.horizontal,4)
    }
}

private struct DeskDeviceMethods: View {
    @ObservedObject var desk: DeskModel
    let target: SD200Target
    var body: some View {
        let streams = SD200SingleStreams(target, preferred:desk.sdSeconds)
        let menu = SD200Operations.buffer(streams.actions,preferred:desk.devices.preferred,edgesOnly:desk.devices.bufferMode)
        if menu.groups == [.setup] {
            DeskSetupSteps(target:target)
        } else if let current = menu.selected {
            let methods=menu.options(current.group)
            HStack(spacing:14) {
                if menu.groups.count>1 {
                    Picker(L("Acquisition mode"),selection:Binding(get:{current.group},set:{ group in
                        if let mode=menu.options(group).first {desk.selectMethod(mode,for:target)}
                    })) {
                        ForEach(menu.groups,id:\.self) { group in
                            Text(group.label).tag(group)
                        }
                    }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:308)
                    .accessibilityIdentifier("desk.module.mode")
                } else {
                    Label(current.group.label,systemImage:symbol(current.group))
                        .font(.system(size:12,weight:.semibold)).foregroundStyle(DeskColor.accent)
                }
                if methods.count>1 {
                    Picker(L("Capture method"),selection:Binding(get:{current},set:{ mode in
                        if methods.contains(mode) {desk.selectMethod(mode,for:target)}
                    })) {
                        ForEach(methods,id:\.self) { method in
                            Text(method.label).tag(method)
                        }
                    }.pickerStyle(.menu).frame(maxWidth:.infinity,alignment:.leading)
                    .accessibilityIdentifier("desk.module.method")
                } else {
                    Text(current.label).font(.callout).foregroundStyle(DeskColor.muted)
                    Spacer(minLength:0)
                }
                if current == .sharedSteps,let previous=desk.jointMatch?.latest.first {
                    Button {
                        desk.devices.jump=DeskDeviceJump(place:.recordings)
                    } label:{
                        Label(L("Review {0} saved",previous.number),systemImage:"clock.arrow.circlepath")
                    }.controlSize(.small).accessibilityIdentifier("desk.series.history")
                }
            }.padding(.horizontal,15).padding(.vertical,10)
                .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
                .disabled(desk.locked || desk.waitingForDevice || desk.devices.rechecking)
        }
    }

    private func symbol(_ group: SD200OperationGroup) -> String {
        switch group {
        case .setup: return "slider.horizontal.3"
        case .finite: return "waveform.path.ecg"
        case .stream: return "waveform.path"
        case .test: return "checkmark.shield"
        }
    }
}

private struct DeskRegisteredDrivers:View {
    let check:DeskDriverCheck
    private func label(_ state:DeskDriverEntry.State) -> String {
        switch state {
        case .enabled:return L("Enabled")
        case .approval:return L("Awaiting approval")
        case .removing:return L("Exiting")
        case .disabled:return L("Disabled")
        case .reboot:return L("Restart pending")
        case .unknown:return L("Status unknown")
        }
    }
    var body:some View {
        if check != .idle {
            VStack(alignment:.leading,spacing:6) {
                HStack {
                    Text(L("macOS registration")).font(.caption.weight(.semibold))
                    Spacer()
                    if check == .checking {ProgressView().controlSize(.small)}
                }
                if case .observed(let entries)=check {
                    ForEach(entries,id:\.build) { entry in
                        HStack {
                            Text(L("Build {0}",String(entry.build))).font(mono(11))
                            Spacer()
                            Text(label(entry.state)).foregroundStyle(entry.state == .enabled ? DeskColor.accent:DeskColor.amber)
                        }
                    }
                    if entries.contains(where:{$0.state == .removing}) {
                        DeskHint(L("A previous extension is still exiting. Check both ports again when it finishes."))
                    } else if entries.contains(where:{$0.state == .approval}) {
                        DeskHint(L("Enable ScopeDesk (PXIeProbe) in System Settings → General → Login Items → Extensions → By Category → Driver Extensions."))
                    } else if entries.contains(where:{$0.state == .enabled}) {
                        DeskHint(L("Check the active driver on each port before connecting."))
                    }
                } else if check == .unavailable {
                    DeskHint(L("No matching registration could be confirmed. Check Driver Extensions in System Settings."))
                }
            }.padding(9).background(DeskColor.raised,in:RoundedRectangle(cornerRadius:7))
                .textSelection(.enabled)
        }
    }
}

struct DeskConnectionControls: View {
    @ObservedObject var desk: DeskModel

    private func cacheTitle(_ kind:ScopeCacheKind) -> String {
        switch kind {
        case .normal: return L("Normal FIFO")
        case .pattern: return L("Internal pattern")
        case .dma: return L("DMA waveform")
        }
    }
    private var devices: DeskDevices { desk.devices }

    var body: some View {
        VStack(alignment:.leading, spacing:13) {
            if (!devices.hardwareOverview || devices.state != .ready || !devices.automatic) && (!devices.bufferMode || !devices.state.linked || devices.current?.channels != 2) {
            DeskSection(L("Connection"), "cable.connector") {
                Text(devices.state == .fault && DeskJointHalt(devices.observation) != nil
                     ? L("Cards found · capture stopped"):devices.stateTitle).foregroundStyle(devices.state.tint)
                if let host = devices.observation.installed, !devices.state.linked {
                    HStack {
                        Text(verbatim:"ScopeDesk")
                        Spacer()
                        Text(L("Build {0}",String(host.number))).font(mono(11))
                    }
                    if let api = host.linkVersion {
                        Text(L("Host interface · {0}",deskContract(api))).foregroundStyle(DeskColor.muted)
                        #if !PXIE_NATIVE_DESK
                        if api == SD200Target.versionNumber,
                           devices.state == .noService || devices.state == .incompatible,
                           let pane = URL(string:"x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                            Link(L("Open Login Items"),destination:pane)
                                .help(L("View Driver Extensions in System Settings."))
                        }
                        #endif
                    } else if [.noService,.incompatible,.accessDenied].contains(devices.state) {
                        DeskHint(L("This host package does not advertise a ScopeDesk connection. Install the matching integrated host."))
                    }
                }
                if devices.state.needsDriverInfo {
                    DeskRegisteredDrivers(check:desk.driverCheck)
                    Text(L("Driver on each port")).font(.caption.weight(.semibold))
                }
                if !devices.state.linked || devices.current?.channels == 0 {
                    ForEach(devices.list.indices, id:\.self) { i in
                        let item = devices.list[i]
                        if item.channels != 0 {
                            HStack {
                                Text(item.port.map { L("Port {0}", $0) } ?? "—")
                                Spacer()
                                DeskDriverLabel(card:item)
                                    .font(mono(11)).foregroundStyle(DeskColor.muted)
                            }
                        }
                    }
                }
                if devices.state.linked {
                    #if PXIE_NATIVE_DESK
                    Text(L("Direct DriverKit connection · ScopeDesk")).font(.caption)
                    #else
                    Text(L("Connected through the signed ScopeDesk app")).font(.caption)
                    if devices.observation.hasNativeWorkspace {
                        Button {
                            Task {await desk.openNativeWorkspace()}
                        } label:{
                            Label(L("Open built-in ScopeDesk"),systemImage:"arrow.up.forward.app")
                        }
                        .help(L("Use ScopeDesk for guided setup and live DMA previews. It checks both cards again."))
                        .disabled(desk.locked || desk.waitingForDevice || devices.scanning ||
                                  desk.hardware != devices.observation.trusted)
                    }
                    #endif
                }
                if !devices.automatic && devices.state.linked {
                    Button(L("Disconnect")) { desk.disconnectDevices() }
                }
            }
            }
            if !devices.hardwareOverview || devices.state != .ready {
                if devices.current?.channels == 0 {
                    DeskDivider()
                    DeskSection(L("Backplane"), "point.3.connected.trianglepath.dotted") {
                        DeskHint(L("Select a module to edit its input settings. Both cards must pass verification before setup."))
                        ForEach(devices.list.indices,id:\.self) { i in
                            let item = devices.list[i]
                            if let port = item.port, item.channels != 0 {
                                let binding = devices.observation.binding
                                Button("PXIe-5160  ·  " + L("Port {0}",port)) {
                                    if desk.showModule(i,binding:binding,endpoint:item) {
                                        desk.devices.jump=DeskDeviceJump(place:.module)
                                    }
                                }
                            }
                        }
                    }
                } else if devices.trigger {
                    DeskDivider()
                    DeskSection(L("TRIG connector · preview"),"bolt.horizontal.circle") {
                        DeskHint(L("Choose CH0 or CH1 to return to input settings. This preview cannot arm a trigger or switch termination."))
                        if let jack=DeskTriggerJack(devices) {
                            HStack {
                                ForEach(0...1,id:\.self) { input in
                                    Button {
                                        desk.showSampleInput(input,from:jack)
                                    } label:{
                                        Text(verbatim:jack.card+String(input)+"  ·  CH"+String(input))
                                            .font(mono(11,.medium)).foregroundStyle(DeskColor.trace(jack.card+String(input)))
                                    }
                                }
                            }.disabled(desk.locked || desk.waitingForDevice || devices.scanning)
                        }
                    }
                } else if let timeout=desk.bufferTimeout {
                    DeskSection(L("Trigger timeout"),"clock") {
                        DeskHint(timeout.detail)
                        DeskHint(timeout.retry ? L("Retry with the same trigger settings.") :
                            L("Use Live to record by sample count without an edge."))
                    }.id(DeskDeviceJump.Place.controls)
                } else if !devices.list.isEmpty || desk.sdRecording != nil {
                    if devices.bufferMode || desk.replayedSD200 != nil {DeskDivider()}
                    SD200Controls(desk:desk).disabled(desk.verifyAfterWake).id(DeskDeviceJump.Place.controls)
                } else {
                    DeskHint(L("Automatic discovery checks the local PCI bus. It never loads firmware or changes input termination."))
                }
                if let name = devices.selectedCard, !devices.trigger, let card = desk.hardware?.card(name),
                   !card.reportedCaches.isEmpty {
                    DisclosureGroup(L("Read saved data · {0}",name)) {
                        VStack(alignment:.leading,spacing:9) {
                            ForEach(ScopeCacheKind.allCases, id:\.self) { kind in
                                if card.reportedCaches.contains(kind.rawValue) {
                                    Button(cacheTitle(kind)) {
                                        desk.request.card = name
                                        desk.request.cache = kind
                                        desk.request.raw = false
                                        desk.request.splitLanes = false
                                        desk.acquire()
                                    }
                                }
                            }
                            DeskHint(L("Reads an existing driver buffer without arming a trigger."))
                        }.padding(.top,7)
                    }
                }
            }
        }
    }
}

struct DeskHardwareInfo:View {
    @ObservedObject var desk:DeskModel
    private var devices:DeskDevices {desk.devices}

    var body:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                if let item=devices.current {
                    if let n = item.channels, n == 2 || n == 4 {
                        DeskSection(L("PXIe-5160 specifications"),"memorychip") {
                            VStack(alignment:.leading,spacing:6) {
                                Text(n == 2 ? L("Two inputs · up to 2.5 GS/s per input") : L("Four inputs · up to 1.25 GS/s per input"))
                                Text(n == 2 ? L("Analog trigger · CH0, CH1, TRIG") : L("Analog trigger · CH0 to CH3"))
                                Text(L("PFI 1 · 1 kHz probe compensation"))
                                DeskHint(L("PFI outputs are off by default. Select PFI 1 for the timed loopback."))
                            }.font(.caption).padding(.top,7)
                        }
                    }
                    DeskSection(L("Connection details"),"cable.connector") {
                        VStack(alignment:.leading,spacing:6) {
                            LabeledContent("PCI", value:item.bdf)
                            LabeledContent(L("Registry ID"),value:item.identity)
                            if let service = item.serviceID {
                                LabeledContent(L("Driver instance"),value:"0x"+String(service,radix:16))
                            }
                            if item.probe["ProbeVersion"] != nil {
                                DeskDriverLabel(card:item).frame(maxWidth:.infinity, alignment:.leading)
                            }
                            if let size = item.barBytes, size>0 {
                                LabeledContent("BAR0",value:"\(size/1024) KiB")
                            }
                            if let name = devices.selectedCard, let status = desk.hardware, status.card(name) == item {
                                if let map = status.transportByCard?[name] {
                                    LabeledContent(L("DMA engines"), value:String(map.dmaChannels))
                                    LabeledContent(L("DMA address width"), value:"\(map.addressBits) bit")
                                }
                                if let memory = status.inventoryByCard?[name], let capacity = memory.capacityMiB {
                                    LabeledContent(L("Onboard memory"),value:"\(capacity) MiB")
                                    LabeledContent(L("Hardware revision"),value:String(memory.hardwareVersion))
                                }
                            }
                        }.font(mono(11)).padding(.top,6).textSelection(.enabled)
                    }
                }
            }.padding(17).frame(maxWidth:.infinity,alignment:.leading)

        }
    }
}

#if PXIE_NATIVE_DESK
struct DeskDriverGuide: View {
    @ObservedObject var desk: DeskModel

    @State private var confirmRemoval=false
    @State private var removalSnapshot=DeskDriverCheck.idle

    private func version(_ port: Int) -> String {
        guard let card = desk.devices.list.first(where: { $0.port == port }),
              let version = card.probe["ProbeVersion"] else { return "—" }
        return deskContract(version)
    }

    private func instruction(_ step: DeskDriverStep) -> String {
        #if os(macOS)
        if desk.devices.observation.installed?.fleetDriver==true {
            switch step {
            case .reactivate: return L("Reactivate the bundled driver and approve the macOS prompt. ScopeDesk will check each module.")
            case .attach: return L("The driver is enabled. If a module does not attach, verify that its switch port and PCI address are in this chassis build.")
            case .verifying: return L("Checking the driver on each module…")
            default: break
            }
        }
        #endif
        switch step {
        case .previousUpdate(let old, let active):
            return L("Build {0} is still exiting while build {1} is enabled. Remove ScopeDesk (PXIeProbe) in Driver Extensions, then return to reactivate.",old,active)
        case .waitingForRemoval: return L("macOS is still removing the driver. Check again when it disappears from Driver Extensions.")
        case .removingDriver: return L("Waiting for macOS to remove the ScopeDesk driver…")
        case .confirmRemoval: return L("Approve removal of ScopeDesk (PXIeProbe) in macOS, then return here.")
        case .reactivate: return L("Reactivate the bundled driver and approve the macOS prompt. ScopeDesk will check both cards.")
        case .attach: return L("The new driver is enabled. ScopeDesk will check both cards when they are detected.")
        case .checking: return L("Checking the driver with macOS…")
        case .install, .update:
            return L("Use the driver included with ScopeDesk. If macOS asks, approve with Touch ID or an administrator password.")
        case .approval:
            return L("Keep ScopeDesk open. Go to General → Login Items → Extensions → By Category → Driver Extensions. Enable ScopeDesk (PXIeProbe) and approve the macOS prompt.")
        case .verifying: return L("Checking the driver on both cards…")
        case .reconnect:
            return L("Open General → Login Items → Extensions → By Category → Driver Extensions. Remove only ScopeDesk (PXIeProbe), then return here to reactivate. If only a switch appears, use Remove driver here.")
        case .restart:
            return L("macOS requires a restart to finish this update. Save your work before restarting.")
        case .newerApp:
            return L("A newer driver was detected. Install the matching or newer ScopeDesk in Applications.")
        }
    }

    var body: some View {
        if let step = desk.driverStep {
            HStack(spacing: 16) {
                Image(systemName: "cpu").font(.title).foregroundStyle(DeskColor.accent)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 14) {
                        Text(L("Driver setup")).font(.headline)
                        #if os(macOS)
                        if desk.devices.observation.installed?.fleetDriver==true {
                            Text(L("Target build {0} · Interface {1} · {2} modules",desk.driverTargetBuild,deskContract(SD200Target.versionNumber),
                                   desk.devices.observation.status?.cards.count ?? 0))
                                .font(mono(12)).foregroundStyle(DeskColor.amber)
                        } else {
                            Text(L("Required interface {0}   ·   A {1}   ·   B {2}", deskContract(SD200Target.versionNumber), version(2), version(3)))
                                .font(mono(12)).foregroundStyle(DeskColor.amber)
                        }
                        #else
                        Text(L("Required interface {0}   ·   A {1}   ·   B {2}", deskContract(SD200Target.versionNumber), version(2), version(3)))
                            .font(mono(12)).foregroundStyle(DeskColor.amber)
                        #endif
                    }
                    Text(instruction(step)).fixedSize(horizontal: false, vertical: true)
                    if let message = desk.driverMessage {
                        Text(message).font(.caption).foregroundStyle(DeskColor.amber).textSelection(.enabled)
                    }
                }
                Spacer(minLength: 0)
                switch step {
                case .checking, .verifying, .removingDriver:
                    ProgressView().controlSize(.small)
                case .install, .update:
                    Button(step == .install ? L("Enable driver") : L("Update driver"), action: desk.enableDriver)
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("desk.driver.activate")
                case .reactivate:
                    Button(L("Reactivate driver"),action:desk.enableDriver)
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("desk.driver.reactivate")
                case .approval,.confirmRemoval:
                    Button(L("Open Login Items"), action: desk.openDriverSettings)
                        .buttonStyle(.borderedProminent)
                case .previousUpdate, .reconnect:
                    Button(L("Open Login Items"),action:desk.openDriverRepair)
                        .buttonStyle(.borderedProminent).accessibilityIdentifier("desk.driver.settings")
                case .attach, .waitingForRemoval:
                    Button(L("Open Login Items"),action:desk.openDriverRepair)
                case .restart, .newerApp: EmptyView()
                }
                if desk.mayRemoveDriver {
                    Button(L("Remove driver…")) {
                        removalSnapshot=desk.driverCheck
                        confirmRemoval=true
                    }.accessibilityIdentifier("desk.driver.remove")
                }
                if step != .checking && step != .verifying && desk.driverRequest==nil {
                    Button(L("Check again"), action: desk.retryDriverCheck)
                }
            }
            .disabled(desk.locked || desk.waitingForDevice || desk.devices.scanning || desk.releasingDrivers)
            .confirmationDialog(L("Remove the ScopeDesk driver?"),isPresented:$confirmRemoval,titleVisibility:.visible) {
                Button(L("Remove driver"),role:.destructive) {desk.removeDriver(confirmed:removalSnapshot)}
                Button(L("Cancel"),role:.cancel) {}
            } message: {
                Text(L("Both cards will disconnect. Close other capture apps. Saved recordings stay on disk. Reactivate the driver here after removal."))
            }
            .padding(16).background(DeskColor.accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                if desk.continuingDriverUpdate || step == .approval || step == .reconnect || step == .restart {
                    desk.rescanDevices()
                }
            }
        }
    }
}
#endif

#if PXIE_NATIVE_DESK
/// Keep the start command outside both scrolling panes.
struct DeskBufferBar: View {
    @ObservedObject var desk: DeskModel
    private var devices: DeskDevices { desk.devices }
    private var target: SD200Target? { desk.hardware.flatMap {try? SD200Target($0)} }
    private var settings:some View {
        HStack(spacing:14) {
            if let target,desk.setupPlan(target)==nil {
                DeskDeviceMethods(desk:desk,target:target)
            }
            Spacer(minLength:0)
        }.disabled(desk.locked || desk.waitingForDevice || devices.scanning)
    }

    @ViewBuilder private func launch(_ title:String, detail:String, disconnected:Bool=false, action:@escaping () -> Void) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(detail).font(.system(size:13,weight:.semibold)).foregroundStyle(DeskColor.accent)
            Text(disconnected ? L("Start only with all signal, probe, trigger and external clock cables disconnected from both cards.") :
                 desk.squareSource != nil ? L("10× high-impedance probe only. Disconnect all other sources.") :
                 L("Check input ratings and grounding. External signal levels and triggering are unverified."))
                .font(.caption).foregroundStyle(DeskColor.amber)
        }
        Spacer()
        Button(action:action) {
            Label(title,systemImage:"play.fill").font(.system(size:16,weight:.bold))
                .padding(.horizontal,20).frame(minWidth:196,minHeight:46)
                .foregroundStyle(DeskColor.background)
                .background(DeskColor.accent,in:RoundedRectangle(cornerRadius:10))
        }.buttonStyle(.plain).accessibilityIdentifier("desk.startBuffer")
    }

    private func blocked(_ reason:String) -> some View {
        HStack {
            Label(reason,systemImage:"info.circle").foregroundStyle(DeskColor.amber)
            Spacer()
            Button(L("Start capture")) {}.disabled(true)
        }
    }

    @ViewBuilder private var command:some View {
        if desk.locked || devices.scanning || desk.waitingForDevice || devices.rechecking {
            blocked(desk.readingTables ? L("Checking cached calibration…"):desk.status)
        } else if let t=target,devices.observation.trusted==desk.hardware {
            if let start=desk.setupPlan(t) {
                launch(L("Confirm disconnected · Prepare cards"),detail:L("Prepare both cards first. This step does not start capture."),disconnected:true) {
                    guard start.accepts(desk.devices.observation,a:desk.devices.a,b:desk.devices.b) else {return}
                    desk.sdDisconnected=true
                    desk.prepareSD200Analog(start)
                }
            } else if devices.selectedCard == nil || devices.trigger {
                blocked(L("Choose CH0 or CH1 on a card."))
            } else if desk.squareSource != nil {
                blocked(L("Switch off PFI 1 or use Live."))
            } else if let timeout=desk.bufferTimeout {
                VStack(alignment:.leading,spacing:4) {
                    Label(timeout.summary,systemImage:"clock").font(.headline).foregroundStyle(DeskColor.amber)
                    Text(timeout.detail).font(.callout)
                }
                Spacer()
                if timeout.retry {
                    let test=timeout.trigger.held.loadMask != 0
                    Button(test ? L("Confirm disconnected · Start test"):L("Retry capture")) {
                        desk.prepareBufferEdge(t,start:true,confirmedDisconnected:test)
                    }.buttonStyle(.borderedProminent).controlSize(.large)
                } else if t.liveRound(card:timeout.card) != nil {
                    Button("Live",action:{desk.presentLive(automatic:true)}).buttonStyle(.borderedProminent).controlSize(.large)
                }
            } else {
                let menu=SD200Operations.buffer(SD200SingleStreams(t,preferred:desk.sdSeconds).actions,preferred:devices.preferred)
                if let plan=desk.bufferPlan(t,menu:menu) {
                    let slope=plan.sense.map {$0.rising ? " ↑":" ↓"} ?? ""
                    let test = !plan.highImpedanceBuffer
                    launch(test ? L("Confirm disconnected · Start test"):L("Start capture"),detail:plan.title+slope+" · "+L("Nominal 2.5 GS/s"),disconnected:test) {
                        desk.prepareBufferEdge(t,start:true,confirmedDisconnected:test)
                    }
                } else if let card=menu.onlyCard,card != devices.selectedCard {
                    Text(L("Edge capture is currently available on card {0} only.",card))
                    Spacer()
                    Button(L("View card {0}",card)) {desk.focusOperation(menu)}
                } else if t.hasLiveHistory && !t.canResumeBuffer {
                    blocked(L("Buffer unavailable. Check the last transfer and driver status."))
                } else if menu.selected == nil {
                    blocked(L("No further DMA operations are available in this state."))
                } else if let name=devices.selectedCard,menu.actions.contains(.input(name)) || menu.selected == .sharedInput {
                    let repeatArm=InputReport.repeatable(t.cards.map(\.probe))==name
                    let edge=menu.selected == .sharedInput ? devices.sharedEdge:(name=="A" ? devices.edgeA:devices.edgeB)
                    if !desk.bufferTimingReady || (repeatArm && desk.sdInputs.last?.card != name) {
                        let test=menu.selected == .sharedInput || edge.load0 || edge.load1
                        launch(test ? L("Confirm disconnected · Start test"):L("Start capture"),detail:L("Calibration will be checked before capture. No data will be taken if verification fails."),disconnected:test) {
                            desk.prepareBufferEdge(t,start:true,confirmedDisconnected:test)
                        }
                    } else if edge.inMillivolts {
                        blocked(L("Apply the trigger level in Advanced options, then start capture."))
                    } else {
                        blocked(L("Buffer settings changed or are unsupported. Check the trigger level and segment count."))
                    }
                } else {
                    Text(L("This method has its own start button in Advanced options."))
                    Spacer()
                    Button(L("Advanced options")) {desk.devices.jump=DeskDeviceJump(place:.controls)}
                        .buttonStyle(.borderedProminent)
                }
            }
        } else {
            blocked(devices.state.explanation)
        }
    }

    var body:some View {
        VStack(spacing:8) {
            settings
            HStack(spacing:12) {command}.frame(minHeight:44)
        }.font(.system(size:12,weight:.medium)).padding(.horizontal,22).padding(.vertical,10)
            .background(DeskColor.panel)
    }
}
#endif

#if PXIE_NATIVE_DESK
struct DeskSelfTest:View {
    @ObservedObject var desk:DeskModel
    @State private var pending:DeskObservation?
    var body:some View {
        Button(L("Full self-test…")) {pending=desk.devices.observation}
            .disabled(!desk.selfTestAvailable)
            .alert(L("Full self-test"),isPresented:Binding(get:{pending != nil},set:{if !$0 {pending=nil}}),
                   presenting:pending) { snapshot in
                Button(L("Cancel"),role:.cancel) {}
                Button(L("Disconnect confirmed · Run test")) {desk.resetPair(snapshot,selfTest:true)}
            } message:{ _ in
                Text(L("Disconnect probes, signals, triggers and external clocks from both cards. Keep the chassis connected. This resets both sessions and tests all four inputs."))
            }
    }
}

#if os(macOS)
struct DeskBoardDiagnostics:View {
    @ObservedObject var desk:DeskModel

    @ViewBuilder private func readings(_ card:InstrumentStatus.Card) -> some View {
        let p=card.probe
        let report=desk.boardReadings.first {
            $0.sensor.id.registryID==card.registryID && $0.sensor.id.serviceID==card.serviceID &&
            $0.sensor.matches(p)
        }
        let table=p["CalReady"]==1 && p["CalFailure"]==0 && p["CalRestored"]==1 && p["CalMatched"]==63
        let trim=table && TomicTrimReport.published(p)
        Text(table ? L("EEPROM calibration table verified"):L("Calibration table not verified"))
        Text(trim ? L("ADC gain, offset and phase applied"):L("ADC trim not verified"))
        if let report {
            if let c=report.sensor.celsius {
                Text(L("Board temperature · {0} °C · {1}",c,report.readAt.formatted(date:.omitted,time:.standard)))
            } else {Text(L("No confirmed temperature reading"))}
            if let h=report.history {
                if let time=h.externalCalibration.storedTime {Text(L("External calibration · {0}",time.stamp))}
                if let time=h.selfCalibration.storedTime {Text(L("Stored self-calibration · {0}",time.stamp))}
                if let t=h.selfCalibration.storedTemperatureC {
                    Text(L("Board at calibration · {0} °C",String(format:"%.1f",t)))
                }
                if let delta=report.drift,abs(delta)>3 {
                    Text(L("Temperature difference {0} °C · recheck calibration",String(format:"%+.1f",delta)))
                }
            } else {Text(L("Calibration history unavailable"))}
            Text(report.selfCalibrated ? L("Session self-calibration verified"):L("No session self-calibration"))
        } else {Text(L("Board temperature not read"))}
    }

    var body:some View {
        Menu(L("Calibration and temperature")) {
            ForEach(desk.hardware?.cards ?? [],id:\.registryID) {card in
                Section {
                    readings(card)
                } header: {
                    Text(verbatim:card.port==2 ? "A · PXIe-5160":"B · PXIe-5160")
                }
            }
            Divider()
            Button(L("Read board temperature")) {desk.refreshTemperature()}
                .disabled(!desk.canRefreshTemperature)
            if desk.liveActive != nil {Text(L("Stop Live to refresh temperatures."))}
        }.accessibilityIdentifier("desk.boardDiagnostics")
    }
}
#endif

struct DeskSquareOutput:View {
    @ObservedObject var desk:DeskModel
    var hardwareOptions:AnyView?=nil
    @State private var pending:String?

    #if os(macOS)
    @State private var pendingPin:FleetBinding?
    #endif
    var outputsOnly=false
    private func routed(_ name:String)->Bool {
        if let memory=desk.liveActive ?? desk.bufferCapture {
            return (memory.companion != nil && name=="B" ? memory.companion:memory)?.calibrationActive==true
        }
        return desk.squareIsActive(name)
    }

    var body:some View {
        Menu {
            if !outputsOnly {
                #if os(macOS)
                DeskBoardDiagnostics(desk:desk)
                Divider()
                #endif
                DeskSelfTest(desk:desk)
                #if PXIE_NATIVE_DESK && os(macOS)
                DeskInterleavingMenu(scope:desk.scopeGroup,console:desk.fleet,
                                     rolling:desk.showingLive && !desk.hardwareCanvas)
                    .disabled(desk.devicesSleeping || desk.replacingDriver)
                #endif
                hardwareOptions
            }
            Menu(L("PFI 1 square wave")) {
                Text(verbatim:"1 kHz · 50%")
                ForEach(desk.squareNames,id:\.self) { name in
                    let on=desk.squareSources.contains(name)
                    Button {
                        if on {desk.stopSquare(name)}
                        else {
                            #if os(macOS)
                            pendingPin=desk.hasModuleOutputs ? desk.outputRow(name)?.id:nil
                            #endif
                            pending=name
                        }
                    } label: {
                        Label(on ? L("Turn off card {0}",name):L("Enable card {0}…",name),
                              systemImage:on ? "checkmark.circle.fill":"circle")
                    }
                    .disabled(!on && !desk.canStartSquare(name))
                    .accessibilityIdentifier("desk.pfi1.continuous."+name)
                }
                Divider()
                if desk.squareCard != nil || desk.squareSource != nil || desk.hasModuleOutputs {
                    Text(L("Hardware triggering and PFI 1 output cannot share a card."))
                } else if let target=desk.liveTarget, target.passiveLive,
                          target.cards.contains(where: { $0.probe["PassivePFIProtocol"] != 1 }) {
                    Text(L("Update the driver to use PFI 1 with automatic Live."))
                } else {
                    Text(L("PFI 1 requires ready inputs at 1 Vpp, 1 MΩ, DC and 20 MHz."))
                }
            }
            if !desk.squareSources.isEmpty {
                Button(L("Turn off all PFI 1 outputs")) {desk.stopSquare()}
            }
        } label: {
            if let source=desk.squareSource {
                TimelineView(.periodic(from:.now,by:0.25)) {_ in
                    let active=desk.squareSources.allSatisfy(routed)
                    Label("PFI 1 · "+source,systemImage:active ? "waveform.path":"clock")
                        .foregroundStyle(active ? DeskColor.amber:DeskColor.muted)
                }
            } else {
                Image(systemName:"ellipsis.circle").accessibilityLabel(L("More hardware options"))
            }
        }
        .menuStyle(.borderlessButton).fixedSize().padding(.horizontal,5)
        .help(L("More hardware options")).accessibilityIdentifier("desk.pfi1.options")
        .alert(L("Enable continuous PFI 1 output on {0}?",pending ?? ""),
               isPresented:Binding(get:{pending != nil},set:{if !$0 {pending=nil}}),presenting:pending) { name in
            Button(L("Cancel"),role:.cancel) {}
            Button(L("Enable output")) {
                #if os(macOS)
                guard desk.hasModuleOutputs == (pendingPin != nil),
                      pendingPin==nil || pendingPin==desk.outputRow(name)?.id else {
                    desk.error=SD200Plan.changed.scopeDescription
                    return
                }
                #endif
                desk.startSquare(name)
            }
        } message:{ _ in
            Text(L("Use a 10× high-impedance probe on CH0 or CH1. Connect ground first. Disconnect other sources and terminators. Never connect directly to a 50 Ω input."))
        }
        .onChange(of:desk.hardware?.cards) {_ in pending=nil}
        .onChange(of:desk.devices.observation.binding) {_ in pending=nil}
        .onChange(of:desk.liveCard) {_ in pending=nil}
    }
}
#endif
