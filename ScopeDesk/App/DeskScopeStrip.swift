#if PXIE_NATIVE_DESK && os(macOS)
import SwiftUI

/// Keep normal selections one click away. A clipped row also needs a
/// mouse and keyboard route to every item, including off-screen modules.
@MainActor
func scopeChoiceRow<Controls:View,Choices:View>(_ title:String,id:String,
                                               @ViewBuilder controls:()->Controls,
                                               @ViewBuilder choices:@escaping ()->Choices)->some View {
    let row=controls().fixedSize()
    return ViewThatFits(in:.horizontal) {
        row
        HStack(spacing:5) {
            ScrollView(.horizontal,showsIndicators:false) {row}
            Menu(content:choices) {
                Image(systemName:"list.bullet").frame(width:20,height:24)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help(title).accessibilityLabel(title).accessibilityIdentifier(id)
        }
    }.frame(maxWidth:.infinity,alignment:.leading)
}

/// The group editor stays in the acquisition toolbar. Only maintenance,
/// profile import/export and the recording library need more room.
struct DeskScopeStrip:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject var scope:DeskScopeGroup
    var rolling=false
    var changeMode:((DeskScopeGroup.Mode)->Void)?
    var editingLocked=false
    private var plan:FleetPlan {console.selected}
    private var locked:Bool {editingLocked || scope.locked(console) || desk.devicesSleeping || desk.replacingDriver}
    private var mode:DeskScopeGroup.Mode {scope.mode(plan)}
    private var devices:[FleetBinding] {
        let known=Set(console.rows.map(\.id))
        return (Array(known)+plan.members.map(\.id).filter {!known.contains($0)})
            .sorted {($0.port,$0.serviceID)<($1.port,$1.serviceID)}
    }

    private func configure(_ work:()->Void) {
        guard !locked else {return}
        work()
        scope.inspecting=false;scope.issue=nil
        scope.reconcile(console)
    }

    private var menu:some View {
        Menu {
            ForEach(console.groups) { item in
                Button {configure {console.select(item.id)}} label:{
                    if item.id==plan.id {Label(item.name,systemImage:"checkmark")}
                    else {Text(verbatim:item.name)}
                }.disabled(locked)
            }
            Divider()
            Button(L("New group")) {configure {console.create()}}.disabled(locked)
            Button(L("Delete group")) {configure {console.remove()}}.disabled(locked || console.groups.count==1)
            Divider()
            Button(L("Select all available")) {configure {console.selectAvailable()}}
                .disabled(locked || console.selectable.isEmpty)
            Button(L("Rescan")) {Task {_=await scope.discover(console,desk:desk,force:true)}}
                .disabled(console.scanning || editingLocked)
            Button(L("Devices and recordings…")) {scope.configuring=true}
                .disabled(editingLocked || scope.anyRunning || console.referenceCount>0)
        } label:{
            Label(plan.name,systemImage:"square.stack.3d.up")
                .lineLimit(1).truncationMode(.middle).font(.system(size:12,weight:.semibold))
        }.menuStyle(.borderlessButton).frame(width:178,alignment:.leading)
            .help(plan.name).accessibilityIdentifier("scope.group.menu")
    }

    @ViewBuilder private func chip(_ id:FleetBinding,list:Bool=false)->some View {
        let row=console.rows.first {$0.id==id}
        let included=plan.members.contains {$0.id==id}
        let stale=row==nil || row?.state == .unavailable || row?.state == .fault
        let reserved=console.reserved.contains(id)
        let available=console.selectable.contains {$0.id==id}
        let warning=stale || scope.receivers[id]?.message != nil
        let binding=Binding<Bool>(get:{included},set:{value in
            if value != included {scope.toggle(id,console:console,rolling:rolling)}
        })
        if list {
            Toggle(isOn:binding) {Text(verbatim:id.label+" · "+id.bdf)}
                .disabled(locked || (!included && !available))
        } else {
            let color:Color=warning ? DeskColor.amber:(included ? DeskColor.ink:DeskColor.muted)
            let fill:Color=included ? DeskColor.accent.opacity(0.09):DeskColor.well
            let border:Color=included ? DeskColor.accent.opacity(0.32):DeskColor.line
            let detail=console.operations[id] ?? row?.detail ?? L("Driver service disconnected.")
            let label=HStack(spacing:6) {
                Text(verbatim:id.label).font(mono(12,.semibold))
                if stale {Text(row==nil ? L("Offline"):L("Unavailable")).font(.caption)}
                else if row?.state == .cold {Text(L("Cold")).font(.caption)}
                else if reserved {Circle().fill(DeskColor.accent).frame(width:6,height:6)}
                else {Text(verbatim:"5160").font(mono(11)).foregroundStyle(DeskColor.muted)}
            }
            Toggle(isOn:binding) {label}
                .toggleStyle(.checkbox)
                .padding(.horizontal,9).frame(height:27)
                .foregroundStyle(color)
                .background(fill,in:RoundedRectangle(cornerRadius:6))
                .overlay(RoundedRectangle(cornerRadius:6).stroke(border))
                .disabled(locked || (!included && !available))
                .help(id.label+" · "+id.bdf+"\n"+detail)
                .accessibilityIdentifier("scope.member."+String(id.port))
        }
    }

    private var cards:some View {
        scopeChoiceRow(L("Devices"),id:"scope.members.all") {
            HStack(spacing:6) {
                ForEach(devices) {id in chip(id)}
                if devices.isEmpty {Text(L("No connected modules")).foregroundStyle(DeskColor.muted)}
            }
        } choices:{
            ForEach(devices) {id in chip(id,list:true)}
        }.frame(height:30)
    }
    private var modePicker:some View {
        Picker(L("Group timing"),selection:Binding(get:{mode},set:{next in
            if let changeMode {changeMode(next)}
            else {scope.choose(next,console:console)}
        })) {
            ForEach(DeskScopeGroup.Mode.allCases,id:\.self) {value in
                Text(rolling && value == .shared ? L("Shared start"):value.title).tag(value).disabled(value == .phase && plan.members.count != 2)
            }
        }.labelsHidden().pickerStyle(.segmented).fixedSize()
            .accessibilityIdentifier("scope.timing")
            .disabled(locked || plan.members.count<2)
            .help(plan.members.count==2 ? L("Phase sync uses the backplane clock check."):
                    L("Shared trigger needs at least two modules. Phase sync needs exactly two."))
    }
    @ViewBuilder private var focus:some View {
        if let chosen=scope.focus(plan),plan.members.count>1 {
            HStack(spacing:5) {
                Text(mode == .independent ? L("Adjust"):L("Source module"))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                Picker(mode == .independent ? L("Adjust"):L("Source module"),selection:Binding(get:{chosen},set:{
                    scope.select($0,console:console)
                })) {
                    ForEach(plan.members) {member in Text(verbatim:member.id.label).tag(member.id)}
                }.labelsHidden().frame(width:76)
                    .disabled(locked && mode != .independent)
                    .accessibilityIdentifier("scope.focus")
            }
        } else if plan.members.count==1 {
            Label(L("Single module"),systemImage:"checkmark.circle")
                .foregroundStyle(DeskColor.muted).font(.caption)
        }
    }

    var body:some View {
        VStack(spacing:0) {
            DeskDivider()
            HStack(spacing:12) {
                menu
                DeskDivider(vertical:true).frame(height:18)
                cards
                if console.scanning {ProgressView().controlSize(.small)}
                if devices.count>1 {modePicker}
                focus
                Button {scope.configuring=true} label:{
                    HStack(spacing:5) {
                        Image(systemName:"slider.horizontal.3")
                        if console.unsaved>0 {
                            Text(L("{0} unsaved",console.unsaved)).font(.caption.monospacedDigit())
                                .foregroundStyle(DeskColor.amber)
                        }
                    }
                }.fixedSize()
                .help(L("Devices and recordings…")).accessibilityLabel(L("Devices and recordings…"))
                .accessibilityValue(console.records.isEmpty ? "":console.recordingSummary)
                .disabled(editingLocked || scope.anyRunning || console.referenceCount>0)
                .accessibilityIdentifier("scope.devices")
            }.padding(.horizontal,16).frame(height:46).background(DeskColor.panel)
        }
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
struct DeskScopeRun:View {
    @ObservedObject var scope:DeskScopeGroup
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject var rx:DeskLiveReceiver
    let enabled:Bool
    private var plan:FleetPlan {console.selected}

    var body:some View {
        let sources=scope.armers(plan)
        let reason=scope.reason(console)
        let running=sources.filter(\.running)
        let fills=sources.allSatisfy {$0.bufferPolicy == .fill}
        HStack(spacing:9) {
            if running.isEmpty {
                Button {scope.start(console,once:true)} label:{
                    Text(L("Single")).modifier(LiveActionLabel(secondary:true))
                }.accessibilityIdentifier("desk.liveRef.single")
                Button {scope.start(console,once:false)} label:{
                    Label(fills ? L("Fill"):sources.allSatisfy {$0.bufferPolicy == .circular} ? L("Continuous"):L("Run"),
                          systemImage:"play.fill").modifier(LiveActionLabel())
                }.keyboardShortcut(.space,modifiers:[])
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("desk.liveRef.run")
            } else {
                if running.contains(where:{$0.history.hits>0 && $0.busHistory==nil}) {
                    let held=running.contains(where:\.held)
                    Button {
                        for card in running where card.busHistory==nil {card.hold(!held)}
                    } label:{
                        Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                            .labelStyle(ToolbarLabelStyle()).modifier(LiveActionLabel(secondary:true))
                    }.accessibilityIdentifier("desk.liveRef.hold")
                }
                Button {scope.stop(plan)} label:{
                    Label(plan.members.count>1 ? L("Stop group"):L("Stop"),systemImage:"stop.fill")
                        .modifier(LiveActionLabel())
                }.buttonStyle(.borderedProminent).tint(.red)
                    .keyboardShortcut(.space,modifiers:[]).disabled(running.allSatisfy(\.stopping))
                    .accessibilityIdentifier("desk.liveRef.stop")
            }
        }.disabled(running.isEmpty && (!enabled || reason != nil))
            .help(running.isEmpty ? reason ?? L("Apply each module’s trigger settings."):L("Stop group"))
    }
}

struct DeskScopeCardStatus:View {
    @ObservedObject var rx:DeskLiveReceiver
    let active:Bool
    let select:()->Void
    var body:some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:8) {
                Button(action:select) {
                    HStack(spacing:6) {
                        Circle().fill(rx.running ? DeskColor.accent:DeskColor.muted).frame(width:6,height:6)
                        Text(verbatim:rx.id.label).font(mono(12,.bold))
                        Text(rx.status).lineLimit(1)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(active ? DeskColor.accent:DeskColor.ink)
                Spacer(minLength:1)
                Text(verbatim:compact(rx.rateHz,"S/s")).font(mono(11))
                if rx.running {
                    Button {rx.halt()} label:{Image(systemName:"stop.fill")}
                        .tint(.red).help(L("Stop module")).disabled(rx.stopping)
                        .accessibilityIdentifier("scope.stop.\(rx.id.port)")
                }
            }
            HStack {
                Text(verbatim:rx.settings.io.digital ? "PFI":rx.settings.io.source == .trig ? "TRIG":"CH "+String(rx.input))
                Image(systemName:rx.rising ? "arrow.up.right":"arrow.down.right")
                if !rx.settings.io.digital {Text(verbatim:SenseChoice.text(mv:rx.settings.levelMV)+" mV")}
                Spacer()
                Text(L("{0} triggers",rx.history.hits))
            }.font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
            if let error=rx.message,!active {
                Text(verbatim:error).foregroundStyle(DeskColor.amber).font(.caption)
            }
        }.padding(9).background(DeskColor.background,in:RoundedRectangle(cornerRadius:7))
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
/// The software edge inspector still operates on the two-port rolling
/// format. It edits the same exact pins as the hardware and RAM views.
struct DeskScopeSoftwareStrip:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject var scope:DeskScopeGroup
    let blocked:Bool

    private func sync() {
        guard !blocked,desk.softwareScope,!desk.hardwareCanvas else {return}
        scope.reconcile(console)
        if scope.mode(console.selected) != .independent || console.selected.buffer != nil {
            desk.enterHardwareCanvas()
        } else {desk.syncSoftwareSelection()}
    }
    var body:some View {
        HStack(spacing:8) {
            DeskScopeStrip(desk:desk,console:console,scope:scope,changeMode:{mode in
                guard !blocked else {return}
                scope.choose(mode,console:console)
                if mode != .independent {desk.enterHardwareCanvas()}
            },editingLocked:blocked)
            Button(L("Rolling memory")) {desk.openGroupStream()}
                .disabled(blocked).padding(.trailing,14)
                .accessibilityIdentifier("scope.software.rolling")
        }
        .onAppear {sync()}
        .onChange(of:console.selected) {_ in sync()}
        .onChange(of:console.rows) {_ in sync()}
        .onChange(of:blocked) {_ in sync()}
    }
}

struct DeskScopeOptions:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var scope:DeskScopeGroup
    var body:some View {
        Color.clear.frame(width:0,height:0)
            .sheet(isPresented:$scope.configuring,onDismiss:{
                scope.reconcile(desk.fleet)
                if desk.fleet.inUse(desk.fleet.selected.id),desk.fleet.selected.buffer==nil {
                    desk.openGroupStream()
                }
            }) {
                DeskFleetPanel(desk:desk,console:desk.fleet,close:{scope.configuring=false})
                    .frame(minWidth:1040,idealWidth:1140,minHeight:624,idealHeight:680)
                    .foregroundStyle(DeskColor.ink).tint(DeskColor.accent).preferredColorScheme(.dark)
            }
    }
}
#endif
