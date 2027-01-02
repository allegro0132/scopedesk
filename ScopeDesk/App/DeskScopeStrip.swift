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

/// A transient copy or navigation owns the current selection. Reading
/// the preference does not give child views control over another run.
struct DeskScopeEditing:PreferenceKey {
    static let defaultValue=false
    static func reduce(value:inout Bool,nextValue:()->Bool) {value=value || nextValue()}
}

/// The group bar is anchored below the complete Live workspace. Only maintenance,
/// and profile import/export need more room.
struct DeskScopeStrip:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject var scope:DeskScopeGroup
    var rolling=false
    var changeMode:((DeskScopeGroup.Mode)->Void)?
    var editingLocked=false
    var notice:DeskLiveNotice?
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
        scope.issue=nil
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
                .disabled(console.showingScan || editingLocked)
            Button(L("Devices…")) {scope.panel = .devices}
                .disabled(editingLocked || scope.anyRunning || console.referenceCount>0)
        } label:{
            Label(plan.name,systemImage:"square.stack.3d.up")
                .lineLimit(1).truncationMode(.middle).font(.system(size:12,weight:.semibold))
        }.menuStyle(.borderlessButton).frame(width:178,alignment:.leading)
            .help(plan.name).accessibilityIdentifier("scope.group.menu")
    }

    @ViewBuilder private func chip(_ id:FleetBinding,list:Bool=false)->some View {
        let row=console.rows.first {$0.id==id}
        let draft=plan
        let member=draft.members.first {$0.id==id}
        let included=member != nil
        let selectedInput=rolling ? member?.liveInput : scope.receivers[id]?.io.oneChannel?.input
        let stale=row==nil || row?.state == .unavailable || row?.state == .fault
        let reserved=console.reserved.contains(id) ||
            (included && desk.liveActive != nil && desk.liveGroup.ports.contains(id.port))
        let available=scope.canAdd(id,console:console,rolling:rolling)
        let warning=stale || scope.receivers[id]?.message != nil
        let binding=Binding<Bool>(get:{included},set:{value in
            guard !locked,console.selected==draft,value != included else {return}
            scope.toggle(id,console:console,rolling:rolling)
        })
        if list {
            let channel=selectedInput.map {" · CH \($0)"} ?? ""
            Toggle(isOn:binding) {Text(verbatim:id.label+" · 5160"+channel+" · "+id.bdf+(reserved ? " ●":""))}
                .disabled(locked || (!included && !available))
        } else {
            let color:Color=warning ? DeskColor.amber:(included ? DeskColor.ink:DeskColor.muted)
            let fill:Color=included ? DeskColor.accent.opacity(0.09):DeskColor.well
            let border:Color=included ? DeskColor.accent.opacity(0.32):DeskColor.line
            let detail=console.operations[id] ?? row?.detail ?? L("Driver service disconnected.")
            let label=HStack(spacing:6) {
                Text(verbatim:id.label).font(mono(12,.semibold))
                Text(verbatim:"5160").font(mono(11)).foregroundStyle(DeskColor.muted)
                if let selectedInput {
                    Text(verbatim:"CH \(selectedInput)").font(mono(11))
                }
                if stale {Text(row==nil ? L("Offline"):L("Unavailable")).font(.caption)}
                else if row?.state == .cold {Text(L("Cold")).font(.caption)}
                Circle().fill(DeskColor.accent).frame(width:6,height:6).opacity(reserved ? 1:0)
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

    private var chips:some View {
        HStack(spacing:6) {
            ForEach(devices) {id in chip(id)}
            if devices.isEmpty {Text(L("No connected modules")).foregroundStyle(DeskColor.muted)}
        }
    }

    private var cards:some View {
        ViewThatFits(in:.horizontal) {
            if let notice {
                HStack(spacing:12) {
                    chips.fixedSize()
                    Spacer(minLength:0)
                    notice.label(compact:false).fixedSize().font(.callout)
                        .accessibilityIdentifier("scope.live.notice")
                    Spacer(minLength:0)
                }
            }
            HStack(spacing:8) {
                scopeChoiceRow(L("Devices"),id:"scope.members.all") {chips} choices:{
                    ForEach(devices) {id in chip(id,list:true)}
                }
                if let notice {
                    notice.label(compact:true).font(.caption).lineLimit(1)
                        .accessibilityIdentifier("scope.live.notice")
                }
            }
        }.frame(maxWidth:.infinity,alignment:.leading).frame(height:30)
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
                let title=mode == .independent ? L("Adjust"):L("Source module")
                // Reserve the wider localized title so the segmented control stays put.
                ZStack(alignment:.leading) {
                    Text(L("Adjust")).hidden()
                    Text(L("Source module")).hidden()
                    Text(title)
                }
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize()
                Picker(title,selection:Binding(get:{chosen},set:{
                    if rolling,console.running[plan.id] != nil {
                        let port=$0
                        let inputs=scope.activeInputs(plan,rolling:true).filter {$0.card==port}
                        let channel=scope.analysisInput(plan,rolling:true)?.channel
                        if let input=inputs.first(where:{$0.channel==channel}) ?? inputs.first {
                            scope.selectLive(input,console:console)
                        }
                    } else {scope.selectFocus($0,console:console)}
                })) {
                    ForEach(plan.members) {member in Text(verbatim:member.id.label).tag(member.id)}
                }.labelsHidden().frame(width:76)
                    .disabled(editingLocked || (locked && mode != .independent))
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
                if console.showingScan {ProgressView().controlSize(.small)}
                if devices.count>1 {modePicker}
                focus
                Button {scope.panel = .devices} label:{
                    Image(systemName:"slider.horizontal.3")
                }.fixedSize()
                .help(L("Devices…")).accessibilityLabel(L("Devices…"))
                .disabled(editingLocked || scope.anyRunning || console.referenceCount>0)
                .accessibilityIdentifier("scope.devices")
            }.padding(.horizontal,16).frame(height:44).background(DeskColor.panel)
                .accessibilityElement(children:.contain)
                .accessibilityIdentifier("scope.group.bar")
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
        // Keep both slots occupied while waiting, even before the first
        // edge. Otherwise the entire trailing toolbar moves by one button.
        let canHold=running.contains {$0.history.hits>0 && $0.busHistory==nil}
        HStack(spacing:9) {
            if canHold {
                let held=running.contains(where:\.held)
                Button {
                    for card in running where card.busHistory==nil {card.hold(!held)}
                } label:{
                    Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                        .labelStyle(ToolbarLabelStyle()).modifier(LiveActionLabel(secondary:true))
                }.accessibilityIdentifier("desk.liveRef.hold")
            } else {
                Button {scope.start(console,once:true)} label:{
                    Text(L("Single")).modifier(LiveActionLabel(secondary:true))
                }.disabled(!running.isEmpty).accessibilityIdentifier("desk.liveRef.single")
            }
            if running.isEmpty {
                Button {scope.start(console,once:false)} label:{
                    Label(fills ? L("Fill"):sources.allSatisfy {$0.bufferPolicy == .circular} ? L("Continuous"):L("Run"),
                          systemImage:"play.fill").modifier(LiveActionLabel())
                }.keyboardShortcut(.space,modifiers:[])
                    .buttonStyle(.borderedProminent).accessibilityIdentifier("desk.liveRef.run")
            } else {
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
                if let one=rx.io.oneChannel {Text(verbatim:"CH \(one.input)").font(mono(11))}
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
struct DeskScopeOptions:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var scope:DeskScopeGroup
    @State private var editingDevices=false
    var body:some View {
        Color.clear.frame(width:0,height:0)
            .sheet(item:$scope.panel,onDismiss:{
                guard editingDevices else {return}
                editingDevices=false
                scope.reconcile(desk.fleet)
                if desk.fleet.inUse(desk.fleet.selected.id),desk.fleet.selected.buffer==nil {
                    desk.openGroupStream()
                }
            }) {page in
                DeskFleetPanel(desk:desk,console:desk.fleet,pageMode:page,close:{scope.panel=nil})
                    .onAppear {editingDevices = page == .devices}
                    .frame(minWidth:1040,idealWidth:1140,minHeight:624,idealHeight:680)
                    .foregroundStyle(DeskColor.ink).tint(DeskColor.accent).preferredColorScheme(.dark)
            }
    }
}
#endif
