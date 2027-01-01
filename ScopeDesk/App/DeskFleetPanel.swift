#if os(macOS)
import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct DeskFleetPanel:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    let pageMode:DeskFleetPage
    var close:(()->Void)?=nil
    #if PXIE_NATIVE_DESK
    @ObservedObject private var scope:DeskScopeGroup

    init(desk:DeskModel,console:DeskFleetConsole,pageMode:DeskFleetPage,close:(()->Void)?=nil) {
        self.desk=desk
        self.console=console
        self.pageMode=pageMode
        self.close=close
        self.scope=desk.scopeGroup
    }
    #endif
    @State private var editingName:UUID?
    @State private var resizeRequest:WindowChange?
    @State private var resizing=false
    private struct WindowChange {
        let member:FleetBinding
        let memory:RollingMemory
        let size:Int
    }
    @FocusState private var nameFocused:Bool
    @State private var maintenance:Pending?
    @State private var releasing:DeskFleetConsole.Item?
    @State private var estimate=false
    @State private var measuring=false
    @State private var page=0
    @State private var track:FleetBinding?
    private struct Pending:Identifiable {
        let id:FleetBinding
        let task:DeskFleetConsole.Maintenance
    }
    private var draft:FleetPlan {console.selected}
    private var running:Bool {console.inUse(draft.id)}

    var body:some View {
        VStack(spacing:0) {
            header
            #if PXIE_NATIVE_DESK
            if pageMode == .devices,desk.driverStep != nil {
                DeskDriverGuide(desk:desk).disabled(console.usingHardware)
            }
            #endif
            DeskDivider()
            HStack(spacing:0) {
                sidebar.frame(width:235)
                Divider()
                VStack(spacing:0) {
                    if let warning=console.message ?? (pageMode == .devices ? console.groupIssues[draft.id]:nil) {
                        HStack {
                            Image(systemName:"exclamationmark.triangle")
                            Text(warning).textSelection(.enabled).lineLimit(4)
                            Spacer()
                            Button {console.dismissNotice(devices:pageMode == .devices)} label:{Image(systemName:"xmark")}
                                .buttonStyle(.plain).accessibilityLabel(L("Dismiss"))
                        }.padding(12).foregroundStyle(DeskColor.amber).background(DeskColor.amber.opacity(0.08))
                    }
                    if pageMode == .recordings {
                        if let item=console.recording {history(item)}
                        else {Text(L("No recording selected")).foregroundStyle(DeskColor.muted).padding(18)}
                    }
                    #if PXIE_NATIVE_DESK
                    if pageMode == .devices {moduleList}
                    #endif
                }
                .frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            }
        }
        .background(DeskColor.background)
        .onChange(of:console.shown) {_ in track=nil;page=0;estimate=false}
        #if PXIE_NATIVE_DESK
        // A user can go straight to Hardware before Live has created any
        // receivers. Keep one receiver per actual service in both views.
        .onChange(of:console.rows) {_ in if pageMode == .devices {scope.reconcile(console)}}
        .onChange(of:draft) {_ in if pageMode == .devices {scope.reconcile(console)}}
        .task(id:pageMode) {
            guard pageMode == .devices else {return}
            scope.reconcile(console)
            while !Task.isCancelled {
                if !desk.devicesSleeping && !desk.replacingDriver {await console.refresh()}
                do {try await Task.sleep(nanoseconds:2_000_000_000)} catch {return}
            }
        }
        .confirmationDialog(L("Change the Live history cache size?"),isPresented:Binding(
            get:{resizeRequest != nil},set:{if !$0 {resizeRequest=nil}}),presenting:resizeRequest) { change in
            Button(L("Switch to {0} MiB per card",change.size),role:.destructive) {
                guard !resizing,desk.continuous==nil,!desk.sdStopping else {return}
                resizing=true
                Task { @MainActor in
                    defer {resizing=false}
                    do {try await console.resize(change.memory,on:change.member,size:change.size)}
                    catch {console.message=error.scopeDescription}
                }
            }
            Button(L("Cancel"),role:.cancel) {}
        } message:{ change in
            if change.size < change.memory.capacity >> 20 {
                Text(L("Live will continue. Older samples outside the smaller window will be discarded."))
            }
            Text(L("The held view will be released. Live triggering will resume with the same settings."))
        }
        .alert(item:$maintenance) { request in
            let reset=request.task == .reset
            let preset=console.initializationPreset(request.id)
            let settings=" · \(preset.rangeMV) mVpp · \(preset.bandMHz) MHz · DC · 1 MΩ"
            return Alert(title:Text(reset ? L("Reset {0}?",request.id.label):L("Initialize {0}?",request.id.label)),
                         message:Text(reset ? L("Only this module will lose its driver binding. Reselect it after reset.") :
                            L("Disconnect this module’s inputs, probes, external clocks and trigger cables first. Initialization sets the input paths and reads the calibration table.")+settings),
                         primaryButton:.default(Text(reset ? L("Reset"):L("Disconnected, initialize"))) {
                             guard !desk.replacingDriver,!desk.devicesSleeping,!desk.locked else {return}
                             guard reset || console.initializationPreset(request.id)==preset else {return}
                             console.maintain(request.task,request.id)
                         },secondaryButton:.cancel(Text(L("Cancel"))))
        }
        #endif
    }

    private var header:some View {
        HStack(spacing:14) {
            Button {
                if let close {close()} else {desk.showingFleet=false}
            } label:{Label(close==nil ? "ScopeDesk":L("Done"),systemImage:"chevron.left")}
                .buttonStyle(.plain).disabled(desk.locked)
            Divider().frame(height:18)
            Label(pageMode == .recordings ? L("Recordings"):L("Devices"),systemImage:pageMode == .recordings ? "memorychip":"slider.horizontal.3")
                .font(.system(size:16,weight:.semibold))
            Spacer()
            if pageMode == .recordings {
                Button {open()} label:{Label(L("Open group…"),systemImage:"folder")}
                    .disabled(console.opening)
            }
            #if PXIE_NATIVE_DESK
            if pageMode == .devices {
                Text(verbatim:"PXIe-8379  /  \(console.rows.count) × PXIe-5160")
                    .monospacedDigit().foregroundStyle(DeskColor.muted)
                if console.showingScan {ProgressView().controlSize(.small)}
                if close==nil {DeskLiveReferenceButton(desk:desk)}
                Button {Task {_=await desk.scopeGroup.discover(console,desk:desk,force:true)}} label:{
                    Label(L("Rescan"),systemImage:"arrow.clockwise")
                }
                    .disabled(console.showingScan)
                if !console.plans.isEmpty || console.referenceCount>0 {
                    Button(L("Stop all")) {console.stopAll()}.tint(.red)
                }
            }
            #endif
        }.padding(.horizontal,18).frame(height:58).background(DeskColor.panel)
    }
    private var sidebar:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:8) {
                #if PXIE_NATIVE_DESK
                if pageMode == .devices {
                    if !console.plans.isEmpty {
                        TimelineView(.periodic(from:.now,by:1)) {_ in resources(console.usage(measure:true))}
                    }
                    HStack {
                        Text(L("Groups")).font(.headline)
                        Spacer()
                        Menu {
                            Button(L("Load group settings…")) {settings(load:true)}
                            Button(L("Save group settings…")) {settings(load:false)}
                                .disabled(draft.members.isEmpty)
                        } label:{Image(systemName:"ellipsis.circle")}
                            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                            .help(L("Group settings"))
                        Button {console.create()} label:{Image(systemName:"plus")}
                            .accessibilityLabel(L("New group")).accessibilityIdentifier("fleet.new")
                    }.padding(.bottom,4)
                    ForEach(console.groups) {group in
                        let active=console.inUse(group.id)
                        let issue=console.groupIssues[group.id]
                        let mode=group.buffer==nil ? "Live":"Buffer"
                        let source=group.source.map {" · "+$0.label+" ↑"} ?? ""
                        entry(group.name,mode+" · "+L("{0} modules",group.members.count)+source,
                              symbol:issue != nil ? "exclamationmark.triangle":active ? "waveform":"square.stack.3d.up",
                              warning:issue != nil,
                              selected:group.id==draft.id,active:active) {
                            console.select(group.id)
                        }.help(issue ?? group.members.map(\.id.label).joined(separator:" · "))
                    }
                }
                #endif
                if pageMode == .recordings {
                    Text(L("Recordings")).font(.headline)
                    if !console.records.isEmpty {
                        Text(verbatim:console.recordingSummary).fixedSize(horizontal:false,vertical:true)
                            .monospacedDigit().font(.caption).foregroundStyle(DeskColor.muted)
                    }
                    if console.records.isEmpty {
                        Text(L("To keep the rolling window, choose Keep group recording on stop in Record Live."))
                            .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                    }
                    ForEach(console.records.reversed()) {item in
                        let r=item.capture
                        let mode=r.plan.buffer == nil ? "Live":"Buffer"
                        entry(item.title,mode+" · "+item.sizeMiB+" MiB · "+(item.saved==nil ? L("RAM"):L("Saved")),
                              symbol:item.saved==nil ? "memorychip":"doc",selected:item.id==console.shown,active:false) {
                            console.shown=item.id
                        }
                    }
                }
            }.padding(14)
        }.background(DeskColor.panel)
    }

    private func entry(_ title:String,_ detail:String,symbol:String,warning:Bool=false,selected:Bool,active:Bool,
                       action:@escaping ()->Void)->some View {
        Button(action:action) {
            HStack(spacing:10) {
                Image(systemName:symbol).frame(width:21)
                    .foregroundStyle(warning ? DeskColor.amber:active || selected ? DeskColor.accent:DeskColor.muted)
                VStack(alignment:.leading,spacing:4) {
                    Text(title).fontWeight(.medium).lineLimit(1)
                    Text(detail).font(.caption).foregroundStyle(DeskColor.muted).lineLimit(1)
                }
                Spacer(minLength:0)
                if active {Circle().fill(DeskColor.accent).frame(width:7,height:7)}
            }.padding(10).contentShape(Rectangle())
                .background(selected ? DeskColor.accent.opacity(0.12):Color.clear,in:RoundedRectangle(cornerRadius:7))
        }.buttonStyle(.plain)
    }

    #if PXIE_NATIVE_DESK
    private func settings(load:Bool) {
        do {
            if load {
                let panel=NSOpenPanel()
                panel.allowedContentTypes=[.json]
                panel.message=L("Use current modules on these switch ports. Loading only creates a new group.")
                guard panel.runModal() == .OK,let url=panel.url else {return}
                try console.add(FleetProfile.load(url))
            } else {
                let data=try console.profile().encoded()
                let panel=NSSavePanel()
                panel.allowedContentTypes=[.json]
                panel.nameFieldStringValue="ScopeDesk-"+String(draft.id.uuidString.prefix(8))+".json"
                guard panel.runModal() == .OK,let url=panel.url else {return}
                try data.write(to:url,options:.atomic)
                console.message=nil
            }
        } catch {console.message=error.scopeDescription}
    }
    private func resources(_ load:DeskFleetConsole.Usage)->some View {
        VStack(alignment:.leading,spacing:7) {
            Label(L("{0} groups · {1} in use",console.plans.count,load.owners.count),systemImage:"waveform")
                .font(.headline).foregroundStyle(DeskColor.accent)
            if load.nominalMBps>0 {
                let measured=load.measuredMBps.map {String(format:"%.1f",$0)} ?? "—"
                Text(verbatim:"Live   "+measured+String(format:" / %.1f MB/s",load.nominalMBps))
                    .help(L("Sum of per-module average Live throughput and nominal payload. Buffer transfers are excluded."))
                Text(L("Measured / nominal")).foregroundStyle(DeskColor.muted)
            }
            if let source=load.trigger {Text(verbatim:"\(source.label) → PXI_Trig0")}
            Divider()
            Text(L("RAM reserved {0} MiB",String(format:"%.1f",Double(load.ramBytes)/1048576)))
            ProgressView(value:Double(load.ramBytes),total:Double(FleetCoordinator.capacity))
                .help(L("Active reservations use up to one third of physical memory."))
        }
        .font(.caption).monospacedDigit().padding(10).frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.well,in:RoundedRectangle(cornerRadius:8)).padding(.bottom,6)
    }

    // The first text field in a macOS sheet can be selected automatically.
    // Create the editor only after a deliberate rename on this group.
    private var groupName:some View {
        let id=draft.id
        return Group {
            if editingName==id && !running {
                TextField(L("Group name"),text:Binding(get:{draft.name},set:{value in
                    guard console.selected.id==id else {return}
                    console.edit {$0.name=value}
                }))
                .textFieldStyle(.plain)
                .focused($nameFocused)
                .task {
                    // Let the button action complete and AppKit install the
                    // replacement text field before requesting first responder.
                    do {try await Task.sleep(nanoseconds:50_000_000)} catch {return}
                    guard editingName==id,console.selected.id==id,!running else {return}
                    nameFocused=true
                }
                .onSubmit {editingName=nil}
                .onChange(of:nameFocused) {focused in
                    if !focused && editingName==id {editingName=nil}
                }
            } else {
                Button {editingName=id} label:{
                    Text(verbatim:draft.name.isEmpty ? L("Group name"):draft.name)
                        .lineLimit(1).frame(maxWidth:.infinity,alignment:.leading)
                        .contentShape(Rectangle())
                }.buttonStyle(.plain).disabled(running)
            }
        }
        .font(.title3.weight(.medium))
        .frame(maxWidth:240,alignment:.leading)
        .accessibilityIdentifier("fleet.name")
        .onChange(of:id) {_ in editingName=nil}
        .onChange(of:running) {if $0 {editingName=nil}}
    }

    private var moduleList:some View {
        ScrollView {
            LazyVStack(alignment:.leading,spacing:10) {
                if draft.buffer != nil,let run=console.running[draft.id] {
                    DeskFleetBufferProgress(run:run)
                }
                HStack(spacing:10) {
                    groupName
                    Button {console.remove()} label:{Image(systemName:"trash")}
                        .help(L("Delete group")).disabled(running || console.groups.count==1)
                    Spacer()
                    Button(L("Select available")) {console.selectAvailable()}
                        .disabled(running || console.selectable.isEmpty)
                    Button(L("Clear selection")) {console.edit {$0.members=[]}}
                        .disabled(running || draft.members.isEmpty)
                }
                if console.rows.isEmpty {
                    Label(L("No PXIe-5160 detected. Connect the chassis to scan automatically."),
                          systemImage:"cable.connector").foregroundStyle(DeskColor.muted).padding(.vertical,20)
                }
                ForEach(draft.members.filter { member in !console.rows.contains(where:{$0.id==member.id})}) {item in
                    HStack {
                        Label(L("Reselect {0} after reconnection.",item.id.label),systemImage:"cable.connector.slash")
                            .foregroundStyle(DeskColor.amber)
                        Spacer()
                        Button(L("Remove")) {console.toggle(item.id)}.disabled(running)
                    }
                }
                let owners=console.usage().owners
                ForEach(Array(console.rows.enumerated()),id:\.offset) {_,row in
                    module(row,owner:owners[row.id])
                }
            }.padding(18)
        }
    }

    private func rollingSettings(_ row:FleetDevice,_ member:FleetPlan.Member)->some View {
        let id=row.id
        let shared=draft.timing == .sharedStart
        let listener=shared && draft.source != id
        let rate=running ? member.rate:scope.suggestedRate(draft,member:id) ?? member.rate
        let size=max(member.windowMiB,rate.minimumWindowMiB)
        let memory=console.running[draft.id]?.memories[id]
        return HStack(spacing:16) {
            Picker(L("Rate"),selection:Binding(get:{rate},set:{value in
                scope.changeStream(id,console:console,rate:value)
            })) {
                ForEach(RollingRate.choices(paired:shared,version:row.version),id:\.self) {choice in
                    Text(choice.label).tag(choice)
                }
            }.frame(width:290).disabled(running || listener)
                .accessibilityIdentifier("fleet.rate.\(id.port)")
            Picker(L("RAM"),selection:Binding(get:{size},set:{value in
                guard value != size else {return}
                if let memory {
                    resizeRequest=WindowChange(member:id,memory:memory,size:value)
                } else if !running {
                    scope.applyRates(console)
                    scope.changeStream(id,console:console,window:value)
                }
            })) {
                ForEach(rate.windowSizes,id:\.self) {n in Text("\(n) MiB").tag(n)}
            }.frame(width:145)
                .disabled(listener || resizing || desk.continuous != nil || desk.sdStopping ||
                    (running && console.rollingOutput(id)==nil))
                .accessibilityIdentifier("fleet.ram.\(id.port)")
            Text(String(format:"≈ %.3g s",Double(size<<20)/rate.bytesPerSecond))
                .monospacedDigit().foregroundStyle(DeskColor.muted)
            Spacer()
            if shared {
                Text(listener ? L("Listener"):L("Trigger source")).foregroundStyle(DeskColor.accent)
            }
        }
    }

    private func module(_ row:FleetDevice,owner:FleetPlan?)->some View {
        let id=row.id
        let member=draft.members.first {$0.id==id}
        let op=console.operations[id]
        let occupied=owner != nil || op != nil
        return VStack(alignment:.leading,spacing:10) {
            HStack(spacing:12) {
                Toggle(isOn:Binding(get:{member != nil},set:{_ in console.toggle(id)})) {
                    Text(id.label).font(.system(size:15,weight:.semibold,design:.monospaced))
                }.toggleStyle(.checkbox).disabled(running || (member==nil && row.state == .unavailable))
                    .accessibilityIdentifier("fleet.member.\(id.port)")
                Text(verbatim:"PXIe-5160").fontWeight(.medium)
                Text(id.bdf).font(.system(.caption,design:.monospaced)).foregroundStyle(DeskColor.muted)
                Spacer()
                if let op {
                    ProgressView().controlSize(.small)
                    Text(op).foregroundStyle(DeskColor.accent)
                } else if let owner {
                    Button {console.select(owner.id)} label:{
                        Label(owner.name,systemImage:"waveform").lineLimit(1).foregroundStyle(DeskColor.accent)
                    }.buttonStyle(.plain).help(L("{0} is in use by {1}.",id.label,owner.name))
                    if owner.buffer==nil,owner.timing == .independent,let run=console.running[owner.id] {
                        Button(L("Stop module")) {run.stop(id)}
                    }
                } else {
                    let state=stateTitle(row)
                    Label(state,systemImage:row.state == .ready ? "checkmark.circle":"circle")
                        .foregroundStyle(row.state == .ready ? DeskColor.accent:
                                            row.state == .cold ? DeskColor.muted:DeskColor.amber)
                }
                Button(L("Initialize")) {maintenance=Pending(id:id,task:.initialize)}
                    .disabled(occupied || row.state != .cold || desk.devicesSleeping || desk.replacingDriver)
                Button(L("Reset")) {maintenance=Pending(id:id,task:.reset)}
                    .disabled(occupied || !row.canReset || desk.devicesSleeping || desk.replacingDriver)
            }
            if row.state == .cold && row.routeCapacity>0 {
                if row.canChooseHardwareBand,draft.buffer==nil,member != nil {
                    HStack(spacing:14) {
                        Picker(L("Hardware trigger bandwidth"),selection:Binding(
                            get:{console.initializationPreset(id).bandMHz},
                            set:{console.chooseHardwareBand(id,$0)})) {
                            ForEach(TomicFrontPreset.bands,id:\.self) {v in Text(verbatim:"\(v) MHz").tag(v)}
                        }.fixedSize().accessibilityIdentifier("fleet.hardwareBand.\(id.port)")
                        Text(verbatim:"CH 0 + CH 1 · 1 Vpp · DC · 1 MΩ").foregroundStyle(DeskColor.muted)
                        if console.initializationPreset(id).bandMHz != 20 {
                            Text(L("Manual initialization only. RAM streaming needs 20 MHz."))
                                .font(.caption).foregroundStyle(DeskColor.amber)
                        }
                    }.disabled(occupied || running || desk.devicesSleeping || desk.replacingDriver)
                } else {
                    DeskFleetFrontControls(console:console,id:id)
                        .disabled(occupied || (draft.buffer==nil && member != nil))
                }
            }
            if let member,draft.buffer?.analog==true {
                if let source=draft.source,id != source {
                    Label(L("Listener · PXI_Trig0 from {0}",source.label),systemImage:"arrow.turn.down.right")
                        .foregroundStyle(DeskColor.accent)
                } else {
                    DeskFleetEdgeControls(console:console,row:row,member:member).disabled(running)
                }
            } else if let member,draft.buffer==nil {
                if row.supportsOneRecord || row.canChooseHardwareBand {
                    Text(L("Software trigger · RAM stream")).font(.caption.weight(.semibold)).foregroundStyle(DeskColor.muted)
                }
                rollingSettings(row,member)
            }
            #if PXIE_NATIVE_DESK
            if let rx=scope.receivers[id],member != nil,row.supportsOneRecord || rx.io.oneChannel != nil {
                Divider()
                HStack {
                    Text(L("Hardware trigger · Multi-Record")).foregroundStyle(DeskColor.accent)
                    Spacer()
                    if let front=row.front,!front.split,front.rangeMV==1000 {
                        Text(verbatim:"1 Vpp · DC · 1 MΩ · \(front.bandMHz) MHz").foregroundStyle(DeskColor.muted)
                    }
                }.font(.caption.weight(.semibold))
                DeskQuadPicker(rx:rx,console:console,row:row,shared:scope.mode(draft) != .independent)
                    .disabled(running || occupied || desk.devicesSleeping || desk.replacingDriver)
            }
            #endif
            if !row.detail.isEmpty {
                Text(row.detail).font(.caption).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
            }
            if let issue=row.liveRefIncident {
                VStack(alignment:.leading,spacing:3) {
                    Label(issue.completedBeforeStep ?
                          L("Live arm {0} completed before the internal step. Frame rejected.",String(issue.ordinal)):
                          L("Live arm {0} failed. Last verified arm {1}.",String(issue.ordinal),String(issue.verifiedThrough)),
                          systemImage:"exclamationmark.triangle.fill")
                        .font(.caption.bold()).foregroundStyle(DeskColor.amber)
                    Text(L("Stage {0} · timestamp bytes {1} · transfers {2}",
                           String(issue.stage),String(issue.timestampBytes),String(issue.transfers)))
                    if !issue.frontReleased || !issue.pinsReleased {
                        Text(L("Front-end or pin release unconfirmed. Keep wiring in place."))
                    } else if issue.dcReturned==false {
                        Text(L("Front end released. DC offset return unconfirmed."))
                    }
                }
                .font(.caption).fixedSize(horizontal:false,vertical:true)
            }
            if let check=row.adcCheckNotice {
                Label(check.text,systemImage:"exclamationmark.triangle.fill")
                    .font(.caption.bold()).foregroundStyle(DeskColor.amber)
                    .fixedSize(horizontal:false,vertical:true)
            }
            if let notice=row.outputNotice {
                Label(notice.state == .inUse ?
                      L("{0} in use. Keep wiring in place.",notice.names):
                      L("Release of {0} unconfirmed. Check hardware before rewiring.",notice.names),
                      systemImage:"exclamationmark.triangle.fill")
                    .font(.caption.bold()).foregroundStyle(DeskColor.amber)
                    .fixedSize(horizontal:false,vertical:true)
            }
            if let evidence=row.cableSense {
                Text(verbatim:cableStatus(evidence)).font(.caption).foregroundStyle(DeskColor.muted)
                    .textSelection(.enabled).help(L("The read-only table check cannot establish purchase of the option. No CableSense output is enabled."))
            }
        }
        .padding(14).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:9))
        .overlay(RoundedRectangle(cornerRadius:9).stroke(member != nil ? DeskColor.accent.opacity(0.34):DeskColor.line))
    }

    private func cableStatus(_ evidence:CableSenseEvidence)->String {
        switch evidence.status {
        case .uniformSection:return L("CableSense unavailable · no calibration data · map {0}",evidence.mapRevision)
        case .legacyMap:return L("CableSense unavailable · unsupported map {0}",evidence.mapRevision)
        case .incompleteCalibration:return L("CableSense unavailable · missing channel data")
        case .calibrationPresent:return L("CableSense · both voltage fields present · option unverified")
        }
    }
    private func stateTitle(_ row:FleetDevice)->String {
        switch row.state {
        case .unavailable:return L("Unavailable")
        case .cold:return L("Cold")
        case .partial:return L("Check setup")
        case .ready:return L("Ready")
        case .fault:return L("Fault")
        }
    }

    #endif
    private func history(_ item:DeskFleetConsole.Item)->some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Text(verbatim:item.title).font(.title2)
                Text(item.saved?.lastPathComponent ?? L("In memory")).foregroundStyle(DeskColor.muted)
                Spacer()
                Button(L("Release")) {
                    if item.saved == nil {releasing=item} else {console.release(item)}
                }.disabled(item.saving)
                    .confirmationDialog(L("Discard this unsaved group recording?"),isPresented:Binding(
                        get:{releasing != nil},set:{if !$0 {releasing=nil}})) {
                            Button(L("Discard"),role:.destructive) {
                                if let releasing {console.release(releasing)}
                            }
                        }
                Button {save(item)} label:{Label(item.saving ? L("Saving…"):L("Save group…"),systemImage:"square.and.arrow.down")}
                    .disabled(item.saving).buttonStyle(.borderedProminent)
            }
            switch item.capture {
            case .live(let capture):liveHistory(capture)
            case .buffer(let capture):DeskFleetBufferHistory(desk:desk,capture:capture).id(item.id)
            }
        }.padding(18)
    }

    private func liveHistory(_ capture:FleetRecording)->some View {
        let tracks=capture.tracks
        let current=tracks.first(where:{$0.id==track}) ?? tracks[0]
        let size=SD200LiveRecording.pageGroups
        let pages=(current.recording.groups+size-1)/size
        let plan=capture.plan
        return VStack(alignment:.leading,spacing:16) {
            if let source=plan.source {
                HStack {
                    Label(L("{0} → PXI_Trig0 · {1} listener receipts · Phase unverified",source.label,capture.starts.count),
                          systemImage:"point.3.connected.trianglepath.dotted").foregroundStyle(DeskColor.accent)
                    Spacer()
                    if let clock=capture.clock {DeskFleetClock(clock:clock)}
                    Button(L("Compare modules and correct delay")) {measuring=true}
                        .sheet(isPresented:$measuring) {DeskFleetPhase(desk:desk,console:console,capture:.live(capture))}
                }
                if let dma=current.recording.receipt.parallelDMA {
                    Label(L("Parallel DMA · overlap in {0} of {1} measured windows · {2} µs total · {3} µs peak",
                            dma.overlapping,dma.measured,dma.overlapUS,dma.maximumUS),systemImage:"arrow.left.arrow.right")
                        .font(.callout.monospacedDigit()).foregroundStyle(DeskColor.muted)
                }
            } else {
                Text(L("Independent starts. Each module has its own time axis.")).foregroundStyle(DeskColor.muted)
            }
            if !capture.missing.isEmpty {
                Text(L("No verified recording for {0}.",capture.missing.map(\.label).joined(separator:", ")))
                    .foregroundStyle(DeskColor.amber)
            }
            HStack {
                Picker(L("Module"),selection:Binding(get:{current.id},set:{v in track=v;page=0;estimate=false})) {
                    ForEach(tracks) {entry in Text(entry.id.label).tag(entry.id)}
                }.frame(width:145)
                Stepper(L("Page {0}/{1}",min(page+1,pages),pages),value:$page,in:0...(pages-1))
                    .fixedSize().disabled(pages==1)
                Toggle(L("Estimate mV"),isOn:$estimate).disabled(!current.recording.allowsEstimate)
                Spacer()
                Button(L("Inspect waveform")) {
                    desk.inspectGroup(capture,member:current.id,start:min(page,pages-1)*size,
                                      estimate:estimate && current.recording.allowsEstimate)
                }.disabled(desk.locked)
            }
            ScrollView {
                FleetRecordingPreview(plan:plan,memories:Dictionary(uniqueKeysWithValues:tracks.map {($0.id,$0.recording.memory)}))
            }
        }
    }

    private func open() {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=true
        panel.allowsMultipleSelection=false
        panel.resolvesAliases=false
        panel.message=L("Choose a .pxgroup recording.")
        if panel.runModal() == .OK,let url=panel.url {
            console.open(url.lastPathComponent=="index.json" ? url.deletingLastPathComponent() : url)
        }
    }
    private func save(_ item:DeskFleetConsole.Item) {
        let panel=NSSavePanel()
        panel.nameFieldStringValue="ScopeDesk-"+String(item.id.uuidString.prefix(8))+".pxgroup"
        if panel.runModal() == .OK,let url=panel.url {
            console.save(item,to:url.pathExtension.isEmpty ? url.appendingPathExtension("pxgroup"):url)
        }
    }
}

/// Rendering consumes reduced immutable tiles, never a live DMA page.
/// In shared mode show only the intersection that every board still holds.
private struct FleetRecordingPreview:View {
    let plan:FleetPlan
    let memories:[FleetBinding:RollingMemory]
    @State private var frames=[FleetBinding:RollingMemory.View]()
    private var identity:[ObjectIdentifier] {plan.ordered.compactMap {memories[$0.id].map(ObjectIdentifier.init)}}
    var body:some View {
        LazyVStack(alignment:.leading,spacing:12) {
            ForEach(plan.ordered) {member in
                if memories[member.id] != nil {
                    VStack(alignment:.leading,spacing:7) {
                        HStack {
                            Text(member.id.label).fontWeight(.semibold)
                            Text(verbatim:"Pair 02").foregroundStyle(DeskColor.trace("A0"))
                            Text(verbatim:"Pair 13").foregroundStyle(DeskColor.trace("A1"))
                            Spacer()
                            if let frame=frames[member.id] {
                                Text(String(format:"%.2f MS/s/ch    %.1f MB/s    %.2f MiB",
                                            member.rate.samplesPerSecond/1e6,frame.progress.throughput,
                                            Double(frame.progress.retained)/1048576)).monospacedDigit()
                            }
                        }
                        FleetTrace(frame:frames[member.id]).frame(height:128)
                            .background(DeskColor.well,in:RoundedRectangle(cornerRadius:6))
                    }
                }
            }
        }
        .task(id:identity) {
            frames=[:]
            let data=memories,shared=plan.timing == .sharedStart
            let views=await Task.detached(priority:.utility) { () -> [FleetBinding:RollingMemory.View] in
                var common:RollingMemory.Progress?
                if shared {
                    for memory in data.values {
                        let p=memory.progress
                        if let old=common {
                            guard let both=old.intersection(p) else {return [:]}
                            common=both
                        } else {common=p}
                    }
                }
                let next=data.compactMapValues {$0.view(columns:1400,shared:common)}
                return shared && next.count != data.count ? [:]:next
            }.value
            guard !Task.isCancelled else {return}
            frames=views
        }
    }
}

private struct FleetTrace:View {
    let frame:RollingMemory.View?
    var body:some View {
        Canvas {context,size in
            var grid=Path()
            for i in 1..<10 {
                let x=size.width*CGFloat(i)/10
                grid.move(to:.init(x:x,y:0))
                grid.addLine(to:.init(x:x,y:size.height))
            }
            for i in 1..<8 {
                let y=size.height*CGFloat(i)/8
                grid.move(to:.init(x:0,y:y))
                grid.addLine(to:.init(x:size.width,y:y))
            }
            context.stroke(grid,with:.color(DeskColor.line),lineWidth:0.6)
            guard let bins=frame?.columns,!bins.isEmpty else {return}
            for input in 0...1 {
                var path=Path()
                let axis=size.height*(input==0 ? 0.25:0.75)
                let gain=size.height/2150
                for (n,tile) in bins.enumerated() {
                    let x=size.width*(CGFloat(n)+0.5)/CGFloat(bins.count)
                    let y=axis-CGFloat(input==0 ? tile.hi0:tile.hi1)*gain
                    let last=axis-CGFloat(input==0 ? tile.lo0:tile.lo1)*gain
                    path.move(to:.init(x:x,y:y))
                    path.addLine(to:.init(x:x,y:max(y+0.7,last)))
                }
                context.stroke(path,with:.color(DeskColor.trace(input==0 ? "A0":"A1")),
                               lineWidth:max(1,size.width/CGFloat(bins.count)))
            }
        }
    }
}
#endif
