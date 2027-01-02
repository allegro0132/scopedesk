#if PXIE_NATIVE_DESK && os(macOS)
import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DeskPointPicker:View {
    @Binding var count:Int
    let choices:[Int]
    let dual:Bool
    var density:Int=1
    private func pointLabel(_ n:Int)->String {
        let count=(n*density).formatted(.number.grouping(.automatic))
        if n==LiveRefSettings.largestPair {return count+" · "+L("Largest single-arm pair")}
        if dual && n>LiveRefSettings.largestPair {return count+" · "+L("Two arms")}
        return n<=65536 ? count:count+" · "+RecordRing.capacity(n)
    }
    var body:some View {
        Picker(L("Points per input"),selection:$count) {
            if !choices.contains(count) {
                Text(verbatim:pointLabel(count)).tag(count).disabled(true)
            }
            ForEach(choices,id:\.self) {n in Text(verbatim:pointLabel(n)).tag(n)}
        }.pickerStyle(.menu)
    }
}

struct DeskHardwareRate:View {
    @ObservedObject var scope:DeskScopeGroup
    @ObservedObject var console:DeskFleetConsole
    var pin:FleetBinding?=nil
    var displayed:Double?=nil

    var body:some View {
        let plan=console.selected
        let receivers=pin.map {id in [scope.pointReceiver(id,in:plan)].compactMap {$0}} ?? scope.armers(plan)
        let values=Set(receivers.map(\.rateHz))
        let choices=scope.triggerRates(plan,on:pin,console:console)
        let rate=values.count==1 ? values.first:nil
        let divisor=rate==nil ? nil:receivers.first?.io.divider
        let fixed=choices.isEmpty || (choices.count==1 && choices.first==divisor)
        let changed=displayed.map {abs($0*(rate ?? 0)-1)>0.00001} ?? false
        HStack(spacing:6) {
            if receivers.contains(where:{$0.io.oneChannel != nil}) {
                if pin != nil {Text(L("Sample rate"))}
                if changed,let displayed {Text(verbatim:compact(1/displayed,"S/s")).font(mono())}
                let title=rate.map {compact($0,"S/s",digits:5)} ?? L("Per-card rates")
                Text(verbatim:(changed && rate != nil ? L("Next record")+" · ":"")+title)
                    .font(mono()).foregroundStyle(DeskColor.accent)
                    .accessibilityIdentifier(pin.map {"fleet.trigger.rate.\($0.port)"} ?? "desk.liveRef.rate")
            } else if let pin {
                Text(L("Sample rate"))
                Picker(L("Sample rate"),selection:Binding(get:{divisor ?? 1},set:{
                    scope.setTriggerRate($0,on:pin,plan:plan,console:console)
                })) {
                    if let divisor,!choices.contains(divisor) {
                        Text(verbatim:compact(2.5e9/Double(divisor),"S/s",digits:5)).tag(divisor).disabled(true)
                    }
                    ForEach(choices,id:\.self) {d in
                        Text(verbatim:compact(2.5e9/Double(d),"S/s",digits:5)).tag(d)
                    }
                }.labelsHidden().fixedSize().disabled(fixed)
                    .accessibilityIdentifier("fleet.trigger.rate.\(pin.port)")
            } else {
                if changed,let displayed {Text(verbatim:compact(1/displayed,"S/s")).font(mono())}
                Menu {
                    Text(L("Sample rate"))
                    ForEach(choices,id:\.self) {d in
                        Button {scope.setTriggerRate(d,plan:plan,console:console)} label:{
                            let title=compact(2.5e9/Double(d),"S/s",digits:5)
                            if d==divisor {Label(title,systemImage:"checkmark")}
                            else {Text(verbatim:title)}
                        }
                    }
                } label:{
                    let title=divisor.map {compact(2.5e9/Double($0),"S/s",digits:5)} ?? L("Per-card rates")
                    Text(verbatim:(changed ? L("Next record")+" · ":"")+title).font(mono())
                }.menuStyle(.borderlessButton).fixedSize().disabled(fixed)
                    .help(L("Sample rate")).accessibilityIdentifier("desk.liveRef.rate")
            }
        }
    }
}

struct DeskGroupPoints:View {
    @ObservedObject var scope:DeskScopeGroup
    @ObservedObject var console:DeskFleetConsole
    let id:FleetBinding
    var body:some View {
        let plan=console.selected
        if let rx=scope.pointReceiver(id,in:plan) {
            HStack(spacing:16) {
                DeskHardwareRate(scope:scope,console:console,pin:id)
                DeskPointPicker(count:Binding(get:{rx.points},set:{
                    scope.setPoints($0,on:id,plan:plan,console:console)
                }),choices:rx.pointChoices(console,phase:plan.source==rx.id && scope.mode(plan) == .phase),
                    dual:rx.dual,density:rx.settings.density)
                    .frame(width:370)
                    .disabled(!scope.canSetPoints(id,console:console))
                    .accessibilityIdentifier("fleet.trigger.points.\(id.port)")
                if plan.source != nil,plan.members.contains(where:{$0.id==id}) {
                    Text(id==rx.id ? L("Trigger source"):L("Listener")+" · "+rx.id.label)
                        .foregroundStyle(DeskColor.accent)
                }
                Spacer()
            }
        }
    }
}

/// In the toolbar next to the run buttons. Acquire, Trigger and the canvas
/// all depend on it.
struct DeskTriggerModePicker:View {
    @Environment(\.toolbarWidth) private var width
    let hardware:Bool
    let switchMode:()->Void
    var body:some View {
        let dense=width<1350
        Picker(L("Trigger"),selection:Binding(get:{hardware},set:{next in
            if next != hardware {switchMode()}
        })) {
            Text(dense ? L("SW trigger"):L("Software trigger")).tag(false)
            Text(dense ? L("HW trigger"):L("Hardware trigger")).tag(true)
        }
        .pickerStyle(.segmented).labelsHidden().fixedSize()
        .help(L("Software trigger")+" / "+L("Hardware trigger"))
        .accessibilityIdentifier("desk.trigger.mode")
    }
}

/// Results are indexed by raw DMA column. The chronological position of
/// each column is measured. A physical converter letter is never inferred.
struct DeskQuadDetails:View {
    let model:QuadCalibration
    // Show the weakest image suppression and the largest error of
    // each kind over all independent checks, including re-entry.
    private var result:QuadInterleave.Result {
        model.checks.max {$0.afterDBc<$1.afterDBc} ?? model.result
    }
    var body:some View {
        let fit=model.result.fit
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(L("Four-core calibration")).font(.headline)
                Spacer()
                Text(verbatim:"\(model.binding.label) · CH \(Int(pxieLiveOneInput(model.key))-1)")
                    .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.accent)
            }
            Text(L("Relative to the four-column mean · {0} MHz",String(format:"%.3f",result.validationHz/1e6)))
                .foregroundStyle(DeskColor.muted)
            Grid(alignment:.trailing,horizontalSpacing:20,verticalSpacing:7) {
                GridRow {
                    Text(L("Sample"))
                    Text(verbatim:"DMA")
                    Text(L("Gain error"))
                    Text(L("Offset · codes"))
                    Text(L("Skew"))
                }.foregroundStyle(DeskColor.muted)
                ForEach(0..<4,id:\.self) {i in
                    let column=fit.order[i]
                    GridRow {
                        Text(verbatim:"\(i*200) ps")
                        Text(verbatim:String(column)).foregroundStyle(DeskColor.accent)
                        Text(verbatim:String(format:"%+.3f%%",(fit.gain[column]-1)*100))
                        Text(verbatim:String(format:"%+.2f",fit.offsetCode[column]))
                        Text(verbatim:String(format:"%+.2f ps",fit.skewPS[column]))
                    }
                }
            }.font(.system(.caption,design:.monospaced))
            Divider()
            if model.qualified {
                Text(L("Two ADC alignments · four records · same coefficients"))
                    .foregroundStyle(DeskColor.accent)
            }
            Text(L("After correction · image {0} → {1} dBc",
                   String(format:"%.1f",result.beforeDBc),String(format:"%.1f",result.afterDBc)))
            Text(L("Max residual · gain {0}% · skew {1} ps · offset {2} codes",
                   String(format:"%.3f",(model.checks.map(\.maxGainError).max() ?? 0)*100),
                   String(format:"%.2f",model.maximumSkewPS),
                   String(format:"%.2f",model.checks.map(\.maxOffsetCode).max() ?? 0)))
                .foregroundStyle(DeskColor.muted)
            Text(L("Positive skew means a later sample. These are relative measurements. Absolute voltage and timebase are unverified."))
                .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }.font(.caption.monospacedDigit()).padding(16).frame(width:428,alignment:.leading)
    }
}

@MainActor private func chooseLiveFolder(_ message:String)->URL? {
    let panel=NSOpenPanel()
    panel.canChooseDirectories=true
    panel.canChooseFiles=false
    panel.canCreateDirectories=true
    panel.allowsMultipleSelection=false
    panel.message=message
    return panel.runModal() == .OK ? panel.url:nil
}

/// The menu edits a physical receiver independently of plot focus.
/// A hardware selection also seeds the independent Live input. Changing
/// the Live input on its own never changes how a hardware record is armed.
struct DeskInterleavingMenu:View {
    @ObservedObject var scope:DeskScopeGroup
    @ObservedObject var console:DeskFleetConsole

    var rolling=false
    var body:some View {
        let devices=console.rows.filter {row in
            if rolling {return row.supportsSingleLive && console.selected.members.contains {$0.id==row.id}}
            return row.supportsOneRecord || scope.receivers[row.id]?.io.oneChannel != nil
        }
        if !devices.isEmpty {
            Menu(rolling ? L("Live input"):L("5 GS/s interleaving")) {
                ForEach(devices) {row in
                    Section(row.id.label+" · PXIe-5160") {
                        if rolling {
                            DeskStreamInputPicker(scope:scope,console:console,id:row.id,inline:true)
                        } else if let rx=scope.receivers[row.id] {
                            DeskInterleavingChoice(scope:scope,console:console,rx:rx,inline:true)
                        }
                    }
                }
            }.accessibilityIdentifier("desk.hardware.interleave")
        }
    }
}

struct DeskStreamInputPicker:View {
    @ObservedObject var scope:DeskScopeGroup
    @ObservedObject var console:DeskFleetConsole
    let id:FleetBinding
    var inline=false
    var body:some View {
        let selected=Binding<Int>(get:{
            console.selected.members.first(where:{$0.id==id})?.liveInput ?? -1
        },set:{index in
            guard (-1...1).contains(index) else {return}
            scope.setStreamInput(index<0 ? nil:index,on:id,console:console)
        })
        let picker=Picker(L("ADC input"),selection:selected) {
            Text(verbatim:"CH 0 + CH 1").tag(-1)
            Text(verbatim:"CH 0").tag(0)
            Text(verbatim:"CH 1").tag(1)
        }
        Group {
            if inline {picker.pickerStyle(.inline).labelsHidden()}
            else {picker.pickerStyle(.menu)}
        }
        .disabled(!scope.canSetStreamInput(on:id,console:console))
        .accessibilityIdentifier("fleet.stream.input.\(id.port)")
        .help(L("A single input doubles the Live history duration at the same sample rate. Stop Live to change inputs."))
    }
}

private struct DeskInterleavingChoice:View {
    @ObservedObject var scope:DeskScopeGroup
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject var rx:DeskLiveReceiver
    var inline=false
    var body:some View {
        let enable=scope.canSetSampling(OneChannel(0),on:rx.id,console:console)
        let restore=scope.canSetSampling(nil,on:rx.id,console:console)
        let selected=Binding<Int>(get:{rx.io.oneChannel?.input ?? -1},set:{index in
            guard (-1...1).contains(index) else {return}
            scope.setSampling(OneChannel(index),on:rx.id,console:console)
        })
        let picker=Picker(L("ADC input"),selection:selected) {
            Text(L("CH 0 + CH 1 · up to 2.5 GS/s")).tag(-1)
            Text(verbatim:"CH 0 · 5 GS/s").tag(0).disabled(!enable)
            Text(verbatim:"CH 1 · 5 GS/s").tag(1).disabled(!enable)
        }
        Group {
            if inline {picker.pickerStyle(.inline).labelsHidden()}
            else {picker.pickerStyle(.menu)}
        }
        .accessibilityIdentifier("desk.liveRef.adcInput.\(rx.id.port)")
        .disabled(!enable && !restore)
        .help(L("Hardware trigger and acquisition use the selected input."))
    }
}

struct DeskQuadPicker:View {
    @ObservedObject var scope:DeskScopeGroup
    @ObservedObject var rx:DeskLiveReceiver
    @ObservedObject var console:DeskFleetConsole
    @State private var confirming=false
    @State private var details=false
    let row:FleetDevice
    var body:some View {
        let blocked=scope.mode(console.selected) != .independent || console.squareModules.contains(row.id) ||
            !rx.canSelectQuad || !row.supportsOneRecord || row.livePhaseStep != 0
        VStack(alignment:.leading,spacing:5) {
            DeskInterleavingChoice(scope:scope,console:console,rx:rx)
            if blocked {
                Text(L("5 GS/s requires an independent module with a local edge trigger and no panel outputs."))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            } else if let one=rx.io.oneChannel {
                Text(L("Experimental · four cores on CH {0} · 200 ps per sample",one.input))
                    .font(.caption).foregroundStyle(DeskColor.amber)
                let model=QuadCalibrationCache.shared.current(rx.settings)
                if let model {
                    Button {details=true} label:{
                        HStack(spacing:5) {
                            Text(L("DMA order {0} · residual {1} ps",model.order.map(String.init).joined(separator:" → "),
                                String(format:"%.2f",model.maximumSkewPS)))
                            Image(systemName:"info.circle")
                        }
                    }.font(.caption.monospacedDigit()).buttonStyle(.plain).foregroundStyle(DeskColor.accent)
                        .accessibilityIdentifier("desk.liveRef.quadDetails.\(rx.id.port)")
                        .help(L("Show relative gain, offset and skew by DMA column."))
                        .popover(isPresented:$details) {DeskQuadDetails(model:model)}
                } else {
                    Text(L("Unverified DMA order. Showing nominal timing and factory scaling."))
                        .font(.caption).foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
                }
                if row.supportsQuadReference {
                    HStack {
                        Button(L("Calibrate four cores…")) {confirming=true}
                            .accessibilityIdentifier("desk.liveRef.quadReference.\(rx.id.port)")
                            .disabled(!rx.canCheckQuad(console))
                            .alert(L("Calibrate {0} CH {1} at 5 GS/s?",rx.id.label,one.input),isPresented:$confirming) {
                                Button(L("Cancel"),role:.cancel) {}
                                Button(L("Cables disconnected · calibrate")) {rx.checkQuad(console)}
                            } message:{
                                Text(L("Disconnect all cables from this module. At 1 MΩ, two ADC alignments and four internal records check DMA order, gain and phase. Starting clears the previous correction for this channel and bandwidth. Existing records are unchanged."))
                            }
                        if model != nil {
                            Button(L("Clear correction")) {rx.clearQuad()}
                                .disabled(rx.running || rx.openingRecords)
                        }
                    }.controlSize(.small)
                    if let note=rx.quadNote {
                        Text(verbatim:note).foregroundStyle(model==nil ? DeskColor.amber:DeskColor.muted)
                            .font(.caption.monospacedDigit()).fixedSize(horizontal:false,vertical:true)
                    }
                    if !rx.checkingQuad,let check=rx.quadMeasurement,check.count>0 {
                        HStack {
                            Button(L("Export reference…")) {
                                if let root=chooseLiveFolder(L("Choose a folder for these records.")) {
                                    rx.saveQuad(in:root)
                                }
                            }.accessibilityIdentifier("desk.liveRef.quadExport.\(rx.id.port)")
                             .disabled(rx.savingQuad || rx.running)
                            if rx.savingQuad {ProgressView().controlSize(.small)}
                            else if let folder=rx.savedQuad {
                                Button(L("Show in Finder")) {NSWorkspace.shared.activateFileViewerSelecting([folder])}
                            } else {
                                Text(L("{0} raw reference records in RAM",check.count))
                                    .font(.caption).foregroundStyle(DeskColor.muted)
                            }
                        }.controlSize(.small)
                        if let error=rx.quadSaveError {
                            Text(verbatim:error).foregroundStyle(DeskColor.amber).font(.caption)
                        }
                    }
                }
            }
        }
    }
}

struct DeskLiveReferenceButton:View {
    @ObservedObject var desk:DeskModel
    var body:some View {
        Button {desk.enterHardwareCanvas()} label:{
            Label(L("Hardware trigger"),systemImage:"waveform.path.ecg")
        }
        .help(L("Live hardware trigger"))
        .accessibilityIdentifier("desk.liveRef")
    }
}

/// One worker for each selected physical service. Switching the visible
/// traces does not transfer setup, evidence or ownership to another slot.
@MainActor final class DeskLiveReceiver:ObservableObject,Identifiable {
    enum Pane:String,CaseIterable,Identifiable {
        var id:String {rawValue}
        case outputs, clock, calibration
        var title:String {
            switch self {
            case .outputs:return L("Outputs")
            case .clock:return L("Clock")
            case .calibration:return L("Cal")
            }
        }
    }
    let id:FleetBinding
    @Published var input=0 {didSet {changeSource()}}
    @Published var io=LiveRefIO()
    @Published var liveLoad=0
    @Published var listenerLoad=0
    private var previousDivider=1
    // Keep wire depth, trigger level and fraction. The scope presents a
    // single connector in quad mode, even when CH 1 was selected.
    var samplingLabel:String {io.oneChannel.map {"CH \($0.input)"} ?? "CH 0 + CH 1"}
    var canSelectQuad:Bool {
        listenerID==nil && !io.drives && !outputUncertain && !balanceUnconfirmed &&
        io.source == .local && io.reject == .off && io.bus==nil && io.dcSlot==nil &&
        io.clockInput==nil && !io.clockPilot && !io.stepPilot
    }
    @discardableResult func selectSampling(_ one:OneChannel?,on row:FleetDevice)->Bool {
        guard !running,!openingRecords,row.id==id,row.adcCheckNotice==nil,row.outputNotice==nil else {return false}
        if let one {
            guard canSelectQuad,row.supportsOneRecord,row.livePhaseStep==0 else {return false}
            if io.oneChannel==nil {previousDivider=io.divider}
            var next=io
            next.oneChannel=one
            next.divider=1
            guard next.key != .max else {return false}
            io=next
            input=one.input
        } else if io.oneChannel != nil {
            var next=io
            next.oneChannel=nil
            next.divider=row.passiveRate && LiveRefSettings.dividers(extended:row.extendedTriggerRates)
                .contains(previousDivider) ? previousDivider:1
            io=next
            if fullSlot && !row.recordDepths {points=65536}
        }
        changeSource()
        return true
    }
    func routedLoad(on row:FleetDevice)->Bool {
        row.supportsRecordLoad && (liveLoad != 0 || listenerLoad != 0)
    }
    func acceptsRecords(_ s:LiveRefSettings,on row:FleetDevice)->Bool {
        if routedLoad(on:row) && listenerID != nil {return busPlan != nil}
        if s.loadMask != 0 {
            guard row.supportsLiveLoad,s.choice != nil,
                  row.supportsRecordLoad || (row.recordRing && s.io.key==0 && listenerID==nil) else {return false}
            if row.supportsRecordLoad && s.io.oneChannel==nil {
                return (s.io.divider==1 || row.passiveRate) && (s.grouped || RecordRing.supports(s))
            }
        }
        if s.io.oneChannel != nil {
            return row.supportsOneRecord && row.livePhaseStep==0 && row.recordMemory == .mib2048 &&
                row.outputNotice==nil && listenerID==nil && canSelectQuad &&
                (s.grouped ? s.dual && s.choice != nil:RecordRing.supports(s))
        }
        return !s.paged || (row.recordDepths && row.recordMemory == .mib2048 &&
            (row.passiveRate || s.io.divider==1) && (groupSelection.grouped ? row.recordGroups:RecordRing.supports(s)))
    }
    @Published var listenerID:FleetBinding? {
        didSet {if oldValue != listenerID {pilotMessage=nil;timeAxis = .local}}
    }
    // Busy devices can lose their advertised capabilities during a scan.
    // Keep only the picker choices, never a cached authorization to arm.
    private var runListeners:[FleetBinding]?
    func listenerChoices(_ rows:[FleetDevice])->[FleetBinding] {
        if let runListeners {return runListeners}
        if io.oneChannel != nil {return []}
        let needsGroup=fullSlot || io.divider != 1
        guard let source=rows.first(where:{$0.id==id}),source.supportsLiveBus,
              !needsGroup || source.recordGroups else {return []}
        return rows.filter {d in
            d.id.switchID==id.switchID && d.id.controller==id.controller &&
            d.id.port != id.port && d.supportsLiveBus && d.front==io.frontPreset &&
            (!needsGroup || d.recordGroups) && (io.divider==1 || (d.passiveRate && source.passiveRate))
        }.map(\.id)
    }
    @Published private(set) var busHistory:LiveBusHistory?
    @Published private(set) var groupListener:LiveRefHistory?
    private(set) var groupOrigin:LiveBusTiming.Origin?
    private(set) var groupClock:LiveBusTiming.ClockReference?
    @Published var showListener=false {
        didSet {
            guard oldValue != showListener else {return}
            presentationEpoch &+= 1
            presentation=nil
            scheduleDisplay()
        }
    }
    @Published private var groupProgress:RecordRing.Progress?
    var displayHistory:LiveRefHistory {showListener ? groupListener ?? history:history}
    var groupSelection:LiveRefSettings {busPlan?.source ?? settings}
    private var peerPinned:LiveRefFrame?
    private var listenerCalibration:LiveRefDC.Checked?
    var peerADC:LiveRefDC.Checked? {listenerCalibration}
    var busPlan:LiveBusPlan? {
        guard let listenerID else {return nil}
        var s=settings
        // The fast short receiver uses the full-rate backplane clock.
        // Divided pairs use the same finite MR route as long captures.
        if !s.paged && (s.io.divider != 1 || liveLoad != 0 || listenerLoad != 0) {s.compactGroup=true}
        return try? LiveBusPlan(s,listener:listenerID,listenerLoad:listenerLoad)
    }
    func canArm(_ console:DeskFleetConsole)->Bool {
        let s=settings
        guard !running,!openingRecords,!balanceUnconfirmed,!outputUncertain,
              !console.reserved.contains(id),s.choice != nil,canShare(console),
              let row=console.rows.first(where:{$0.id==id}),row.liveRefAvailable,
              row.state == .ready,row.front==s.io.frontPreset,row.adcCheckNotice==nil,
              row.accepts(position:s.position,deep:s.paged),
              pxieExtendedTriggerDivider(UInt32(clamping:s.io.divider))==0 || row.extendedTriggerRates,
              s.io.divider==1 || row.passiveRate else {return false}
        return acceptsRecords(s,on:row)
    }
    func canShare(_ console:DeskFleetConsole)->Bool {
        guard let busPlan else {return listenerID==nil}
        return !outputUncertain && !balanceUnconfirmed && console.availableForBus(busPlan)
    }
    var connector:Int {io.source == .local ? input:Int(io.source.rawValue)+1}
    func selectConnector(_ index:Int) {
        guard !running,(0...5).contains(index),index != connector,io.oneChannel==nil || index<2 else {return}
        let previous=io
        io.source = index<2 ? .local:index==2 ? .trig:index==3 ? .pfi0:index==4 ? .pfi1:.pfi0Fine
        if io.digital {
            io.reject = .off
            if io.pin==io.inputPin || (io.coarse && io.event == .reference) {io.event = .off;io.pin=0}
            hysteresis = .automatic
            steps=0
        } else if previous.source != io.source {
            steps=0
        }
        input=index==1 ? 1:0
    }
    func setEvent(_ event:LiveRefIO.Event) {
        guard !running,io.oneChannel==nil,!(io.coarse && event == .reference) else {return}
        io.event=event
        if event == .off {io.pin=0}
        else if let pin=io.inputPin {io.pin=1-pin}
    }
    @Published var rising=true {didSet {changeSource()}}
    @Published var steps=16 {didSet {checkLevel()}}
    @Published var points=16384
    /// Requested trigger position in 1/1000 of the record, for every depth.
    @Published var pretrigger=500
    /// This card's driver takes every position. An older one has 25, 50 and
    /// 75% for short records and 50% for deep ones.
    @Published private(set) var freePosition=false
    private func placed(_ position:Int)->Int {
        if freePosition {return min(1000,max(0,position))}
        return fullSlot ? 500:min(750,max(250,(position+125)/250*250))
    }
    /// Of the next record.
    var recordPosition:Int {placed(pretrigger)}
    var nextRecord:LiveRefSettings {settings}
    /// Where the card puts the trigger, as a part of the record.
    func triggerPlace(_ position:Int)->Double {
        var s=nextRecord
        s.position=placed(position)
        return Double(s.visibleBefore)/Double(s.points)
    }
    var recordPoints:Int {points}
    var fullSlot:Bool {PXIeRecordRingPaged(UInt32(clamping:points)) != 0}
    func pointChoices(_ console:DeskFleetConsole,phase:Bool)->[Int] {
        let row=console.rows.first {$0.id==id}
        if phase {return LiveRefSettings.sizes}
        if io.oneChannel != nil,row?.supportsOneRecord==true {return LiveRefSettings.recordSizes}
        if let row,routedLoad(on:row),!io.drives,io.clockInput==nil {return LiveRefSettings.recordSizes}
        guard row?.recordDepths==true,io.bandwidth==20,!io.drives,io.clockInput==nil else {return LiveRefSettings.sizes}
        if let peer=listenerID {
            guard row?.recordGroups==true,console.rows.contains(where:{$0.id==peer && $0.recordGroups})
            else {return LiveRefSettings.sizes}
        }
        return LiveRefSettings.recordSizes.filter {row?.recordGroups==true || $0 != LiveRefSettings.largestPair}
    }
    func selectPoints(_ count:Int) {
        guard !running,LiveRefSettings.recordSizes.contains(count),
              count<=65536 || (!io.drives && io.clockInput==nil) else {return}
        points=count
    }
    // The selected record, not the next request, determines the renderer.
    // An old capture.json folder is replay-only. It never takes a lease.
    @Published private(set) var archive:DeepBuffer.Capture?
    @Published private(set) var checkingArchive:Double?
    var windowedRecord:(any RecordSamples)? {
        if let archive {return archive}
        return showing.flatMap(MemoryRecord.init)
    }
    var windowed:Bool {archive != nil || showing?.settings.paged==true}
    var recordProgress:RecordRing.Progress? {
        if let checkingArchive {return .checking(checkingArchive)}
        guard running,fullSlot else {return nil}
        return groupProgress ?? history.stream?.progress ?? .waiting
    }
    var rateHz:Double {1e9/settings.io.sampleNS}
    var recordSeconds:Double {Double(settings.samples)/rateHz}
    private func openArchive(_ directory:URL,completion:((String?)->Void)?) {
        let port=id.port
        openingRecords=true
        checkingArchive=0
        message=nil
        Task {
            defer {openingRecords=false;checkingArchive=nil}
            let (updates,relay)=AsyncStream<Double>.makeStream(bufferingPolicy:.bufferingNewest(1))
            let worker=Task.detached(priority:.userInitiated) {
                defer {relay.finish()}
                return try DeepBuffer.reopen(directory,port:port,cancelled:{Task.isCancelled}) {step in
                    if case .checking(let n)=step {relay.yield(n)}
                }
            }
            for await progress in updates {checkingArchive=progress}
            do {
                let record=try await worker.value
                guard !running else {return}
                position=nil
                history=LiveRefHistory()
                busHistory=nil;groupListener=nil;showListener=false
                single=true
                savedRecords=directory
                replayingRecords=true
                archive=record
                completion?(nil)
            } catch {message=error.scopeDescription;completion?(error.scopeDescription)}
        }
    }
    @Published var dual=false
    @Published var pairHoldoff:InputHoldoff = .off
    /// When the record buffer is full. Independent of all trigger settings.
    @Published var bufferPolicy=RecordRing.Policy.circular
    /// Onboard memory for records, as published by this card's driver.
    @Published private(set) var recordMemory=RecordRing.Memory.mib512
    private func buffer(once:Bool)->RecordRing.Buffer {
        RecordRing.Buffer(policy:once ? .fill:bufferPolicy,limit:once ? 1:0,memory:recordMemory)
    }
    /// Records that stay available. Two linked cards keep fewer.
    var bufferCapacity:Int {
        let s=groupSelection
        if s.grouped {return RecordGroupPlan.capacity(s)}
        let n=listenerID != nil ? LiveRefHistory.paired:buffer(once:false).capacity(points)
        return max(s.segments,n/s.segments*s.segments)
    }
    /// The last run ended by itself with every record in place.
    var bufferFull:Bool {!running && !single && history.full}
    @Published private(set) var hysteresis:InputHysteresis = .automatic
    @Published private(set) var widthNotice:String?
    @Published var timeAxis:LiveBusTiming.Axis = .local
    var timingShift:Double? {presentation?.timing?.offset(timeAxis)}
    @Published var span=0 // 0 follows the main plot’s automatic scaling.
    @Published var history=LiveRefHistory() {didSet {scheduleDisplay()}}
    // The worker keeps collecting into its bounded history. Publish only
    // the newest complete snapshot after the pointer leaves the handle.
    private(set) var editingAxes=false
    private var pendingHistory:LiveRefHistory?
    func editAxes(_ on:Bool) {
        editingAxes=on
        if !on,let last=pendingHistory {pendingHistory=nil;history=last}
    }
    func presentHistory(_ update:LiveRefHistory) {
        if editingAxes {pendingHistory=update}
        else {history=update}
    }
    /// The selected record, or nil for the latest one. The selected one stays
    /// available after the buffer has overwritten its slot.
    @Published var position:Int? {
        didSet {
            pinned=position.flatMap {id in history.frames.index(of:id).map {history.frames[$0]}}
            peerPinned=groupListener.flatMap {peer in position.flatMap {id in peer.frames.index(of:id).map {peer.frames[$0]}}}
            scheduleDisplay()
        }
    }
    private var pinned:LiveRefFrame?
    /// The History page instead of the canvas.
    @Published var showsHistory=false
    /// The part of a record on the canvas, for every depth.
    @Published var window=RecordWindow()
    /// The records come from a file.
    @Published private(set) var replayingRecords=false
    @Published private(set) var openingRecords=false
    @Published var timedCapture=true
    @Published var captureSeconds=5.0
    @Published private(set) var recordingID:UUID?
    @Published private(set) var finalizing=false
    private let spool=RecordSpool()
    private var deadline:Task<Void,Never>?
    func startWriting(to root:URL,seconds:Double) {
        guard running,!stopping,recordingID==nil,(0...86400).contains(seconds) else {return}
        let token=UUID(),stream=spool.begin()
        recordingID=token
        savedRecords=nil
        if message==L("No trigger records yet") {message=nil}
        if seconds>0 {
            deadline=Task { [weak self] in
                do {try await Task.sleep(nanoseconds:UInt64(seconds*1e9))} catch {return}
                if self?.recordingID==token {self?.stopWriting()}
            }
        }
        Task {
            do {
                savedRecords=try await Task.detached(priority:.utility) { () throws -> URL? in
                    var last:URL?
                    for try await batch in stream {last=try batch.save(in:root)}
                    return last
                }.value
                if savedRecords==nil && message==nil {message=L("No trigger records yet")}
            } catch {message=error.scopeDescription}
            spool.finish()
            deadline?.cancel()
            deadline=nil
            finalizing=false
            recordingID=nil
        }
    }
    func stopWriting() {
        guard recordingID != nil,!finalizing else {return}
        finalizing=true
        deadline?.cancel()
        spool.finish()
    }
    @Published private(set) var savingRecords=false
    @Published private(set) var savedRecords:URL?
    var held:Bool {position != nil}
    /// Acquisition continues behind a held display.
    func hold(_ on:Bool) {
        position=on ? (preview?.frame ?? showing)?.id:nil
    }
    /// Place of the record on the canvas among those in memory.
    var recordIndex:Int? {showing.flatMap {history.frames.index(of:$0.id)}}
    /// Linked cards show a record only while both of them still have it.
    var canSelectRecord:Bool {history.frames.count>1 && (!running || busHistory==nil)}
    func selectRecord(_ index:Int) {
        guard canSelectRecord else {return}
        position=history.frames[min(max(0,index),history.frames.count-1)].id
    }
    /// The record on the canvas, or the next one before the first arrives.
    var recordShape:RecordShape {
        if let archive {return RecordShape(deep:archive.arm.settings,trigger:archive.triggerSample)}
        if let frame=showing,frame.settings.paged {return RecordShape(frame.settings,trigger:frame.zero)}
        return RecordShape((preview?.frame ?? showing)?.settings ?? settings)
    }
    @Published var compensateADC=true {didSet {scheduleDisplay()}}
    @Published var usePrevious=false {
        didSet {
            guard oldValue != usePrevious else {return}
            presentationEpoch &+= 1
            presentation=nil
            scheduleDisplay()
        }
    }
    @Published private(set) var presentation:LiveRefPresentation?
    var preview:LiveRefDisplay? {presentation?.source}
    private var preparing=false
    private var presentationEpoch:UInt64=0
    @Published private(set) var stop:StreamStop?
    @Published private(set) var stopping=false
    @Published private(set) var single=false
    @Published private(set) var correction:LiveRefCorrection?
    @Published private(set) var calibrationStep:Int?
    private var calibrationCount=0
    @Published private(set) var boardStep:Int?
    @Published var clockSource:ClockCheck.Source = .pxi10
    @Published var clockHz="2500000000"
    @Published private(set) var checkingClock=false
    @Published private(set) var clockReport:ClockCheck?
    @Published private(set) var runningClock:ClockCheck.Request?
    var clockedSettings:LiveRefSettings? {
        guard listenerID==nil,let c=clockReport,c.request==clockRequest,c.canArm else {return nil}
        var s=settings
        s.batch=false
        s.io.clockInput=c.request
        s.correction=nil
        return s.choice != nil ? s:nil
    }
    var clockRequest:ClockCheck.Request? {
        if clockSource != .sample {return ClockCheck.Request(clockSource,10_000_000)}
        guard let hz=Int(clockHz),String(hz)==clockHz else {return nil}
        return ClockCheck.Request(.sample,hz)
    }
    @Published private(set) var calibrationReport:NativeBoardCalibration.Report?
    @Published private(set) var temperatureReport:BoardTemperature?
    @Published private(set) var checkingTemperature=false
    @Published private(set) var balanceReport:ADCBalance?
    @Published private(set) var balanceStep:Int?
    @Published private(set) var checkingQuad=false
    // One check per input and band. The immutable observations belong
    // to this receiver, independently of whether correction is enabled.
    @Published private var quadChecks=[UInt32:QuadReference.Measurement]()
    @Published private var quadExports=[UInt32:URL]()
    @Published private var quadErrors=[UInt32:String]()
    @Published private(set) var savingQuad=false
    var quadMeasurement:QuadReference.Measurement? {quadChecks[io.key]}
    var quadSurvey:QuadReference.Survey? {quadMeasurement?.survey}
    var savedQuad:URL? {quadExports[io.key]}
    var quadSaveError:String? {quadErrors[io.key]}
    @Published private(set) var balanceUnconfirmed=false
    @Published private(set) var outputUncertain=false
    var adc:LiveRefDC.Checked? {calibrationReport?.adc}
    @Published var useCorrection=true {didSet {preferences[source]=useCorrection}}
    private var preferences=[LiveRefComparator:Bool]()
    @Published var message:String?
    var running:Bool {stop != nil}
    // Independent of Stop. Finish the current record before changing the comparator.
    private var rearm:StreamStop?
    var canAdjustAxes:Bool { !running || (rearm != nil && !stopping && stop?.requested == false) }
    func adjustAxes(steps nextSteps:Int?=nil,position nextPosition:Int?=nil) {
        guard canAdjustAxes else {return}
        if let nextSteps,levelRange.contains(nextSteps),nextSteps != steps {
            steps=nextSteps
        } else if let nextPosition,(0...1000).contains(nextPosition),placed(nextPosition) != recordPosition {
            pretrigger=nextPosition
            if running,window.start != nil {window.start=nil}
        } else {return}
        rearm?.request()
    }
    var source:LiveRefComparator {LiveRefComparator(input:input,rising:rising)}
    private func changeSource() {
        let selected=source
        correction=LiveRefAlignmentCache.load(id,source:selected,bandMHz:io.bandMHz,steps:steps,quadInput:io.oneChannel?.input)
        useCorrection=abs(steps)<=16 && (preferences[selected] ?? true)
        widthNotice=nil
        // Preserve the chosen voltage across changes of polarity.
        if !levelRange.contains(steps) {
            hysteresis = .automatic
            widthNotice=L("Reset would exceed the input range. Restored Auto and kept the level.")
        }
    }
    func selectWidth(_ value:InputHysteresis) {
        guard !running else {return}
        let range=LiveRefSettings.stepRange(rising:rising,hysteresis:value)
        guard range.contains(steps) else {
            widthNotice=L("For {0}% choose a level between {1} and {2} mV.",
                          value.percent,range.lowerBound*5/2,range.upperBound*5/2)
            return
        }
        widthNotice=nil
        hysteresis=value
    }
    private func checkLevel() {
        widthNotice=nil
        if correction?.exactStep != nil || LiveRefAlignment.canCheck(steps,source,io.bandMHz) {
            correction=LiveRefAlignmentCache.load(id,source:source,bandMHz:io.bandMHz,steps:steps,quadInput:io.oneChannel?.input)
        }
        // A wide-range level carried over from another comparator must
        // not silently switch to a different scale while moving the knob.
        if abs(steps)>16 && useCorrection {useCorrection=false}
    }
    var corrected:Bool {
        liveLoad==0 && io.analogCorrection && useCorrection && correction?.source==source && correction?.bandMHz==io.bandMHz &&
        correction?.quadInput==io.oneChannel?.input && correction?.covers(steps)==true
    }
    var levelRange:ClosedRange<Int> {
        corrected ? -16...16 : LiveRefSettings.stepRange(rising:rising,hysteresis:hysteresis)
    }
    var settings:LiveRefSettings {
        var s=LiveRefSettings(id:id,input:input,rising:rising,steps:steps,points:points,hold:true,batch:true,
                              correction:corrected ? correction:nil,hysteresis:hysteresis,dual:dual,
                              holdoff:dual ? pairHoldoff:.off,io:io)
        s.position=recordPosition
        s.loadMask=liveLoad
        if liveLoad != 0 && dual && !s.paged {s.compactGroup=true}
        return s
    }
    var showing:LiveRefFrame? {
        // Linked cards need the matching record of the other card, too.
        if showListener,let groupListener {return peerPinned ?? groupListener.frames.last}
        if let pinned,busHistory==nil || history.frames.index(of:pinned.id) != nil {return pinned}
        return history.frames.last
    }
    private func matches(_ frame:LiveRefFrame)->Bool {
        guard let current=preview else {return false}
        if let busHistory {
            guard let target=busHistory.other(frame),let peer=presentation?.listener,
                  peer.frame.id==target.id,peer.frame.reference==target.reference,
                  peer.frame.settings==target.settings,peer.enabled==compensateADC else {return false}
        } else if presentation?.listener != nil {return false}
        return current.enabled==compensateADC && current.frame.id==frame.id &&
               current.frame.reference==frame.reference && current.frame.settings==frame.settings
    }
    var canExport:Bool {(!running || pinned != nil) && showing.map(matches)==true}
    // Never delay ACK/rearm on a fit or a redraw. At most one fit is in
    // progress, and the next item always comes from the current selection.
    private func scheduleDisplay() {
        guard let frame=showing,!frame.settings.paged else {
            presentationEpoch &+= 1
            if presentation != nil {presentation=nil}
            return
        }
        guard !matches(frame),!preparing else {return}
        preparing=true
        // Today's self-calibration does not belong to records from a file.
        let enabled=compensateADC,epoch=presentationEpoch
        let checked=replayingRecords ? nil:frame.settings.id==id ? adc:listenerCalibration
        let train=enabled && usePrevious
        let prior=train ? displayHistory.training(for:frame):[]
        let pair=busHistory,peerCal=listenerCalibration
        let group=matchedGroup,groupMember=matchedGroup != nil
        Task {
            let work=Task.detached(priority:.userInitiated) {
                try LiveRefPresentation(frame,enabled:enabled,calibration:checked,prior:prior,
                                        pair:pair,peerCal:peerCal,train:train,groupMember:groupMember)
            }
            do {
                let ready=try await work.value
                if epoch==presentationEpoch,enabled==compensateADC,
                   let target=showing,target.settings.id==frame.settings.id,
                   (target.id==frame.id && target.reference==frame.reference) ||
                   (running && position==nil && target.ordinal>=frame.ordinal) {
                    // The analysis reader can lag rearm. Keep the other
                    // member of this exact sealed arm, never the newest one.
                    var checkedPair=ready
                    checkedPair.group=group
                    presentation=checkedPair
                }
            } catch {
                if epoch==presentationEpoch {message=error.scopeDescription}
                preparing=false
                if epoch != presentationEpoch || enabled != compensateADC || frame.id != showing?.id {scheduleDisplay()}
                return
            }
            preparing=false
            scheduleDisplay()
        }
    }
    @Published private(set) var pilotReport:LivePilot.Report?
    @Published private(set) var pilotMode:LivePilot.Mode?
    @Published private(set) var pilotStage=0
    @Published private(set) var pendingNormal=false
    @Published private(set) var restoringPhase=false
    @Published private(set) var pilotMessage:String?
    func measuredPhase(_ console:DeskFleetConsole)->Double? {
        guard let report=pilotReport,report.measuredAperture,report.source==id,
              report.listener==listenerID,let session=report.sessionUS,
              let a=console.rows.first(where:{$0.id==id}),
              let b=console.rows.first(where:{$0.id==report.listener}),
              a.livePhaseStep==4,b.livePhaseStep==4,a.livePhaseRole==1,b.livePhaseRole==2,
              a.livePhaseSessionUS==session,b.livePhaseSessionUS==session else {return nil}
        return report.finalPS
    }
    func pilotPlan(_ console:DeskFleetConsole,_ mode:LivePilot.Mode)->LiveBusPlan? {
        guard !running,let peer=listenerID,
              let a=console.rows.first(where:{$0.id==id}),
              let b=console.rows.first(where:{$0.id==peer}),
              !outputUncertain,!balanceUnconfirmed,!io.drives,let band=a.front?.bandMHz,
              let plan=try? LivePilot.plan(id,peer,mode:mode,band:band),console.availableForBus(plan) else {return nil}
        do {try LivePilot.validate(a,b,mode);return plan} catch {return nil}
    }
    /// Snapshot the user's ordinary trigger separately from the internal
    /// diagnostic plan. Both paths are checked against the same devices.
    var phaseRecordSupported:Bool {
        // Loaded pairs use the finite receiver under the verified clock lease.
        let s=groupSelection
        return ((!s.grouped && !s.compactGroup) || liveLoad != 0 || listenerLoad != 0) && !s.paged && s.io.divider==1 &&
            LiveRefSettings.sizes.contains(s.points) && !s.diagnostic && s.io.clockInput==nil
    }
    func normalAfterAlignment(_ console:DeskFleetConsole)->LiveBusPlan? {
        guard phaseRecordSupported,let plan=busPlan,let check=pilotPlan(console,.detector),
              !plan.source.diagnostic,plan.source.hold,!plan.source.io.drives,
              plan.devices==check.devices,plan.source.io.frontPreset==check.source.io.frontPreset,
              console.availableForBus(plan) else {return nil}
        return plan
    }
    func pilot(_ console:DeskFleetConsole,_ mode:LivePilot.Mode,expected:FleetBinding,
               thenNormal requested:LiveBusPlan?=nil,pause:ClockDetector.Pause?=nil) {
        guard mode == .detector || pause==nil else {message=SD200Plan.changed.scopeDescription;return}
        if let requested {
            guard mode == .detector,requested==normalAfterAlignment(console),expected==requested.listener.id
            else {message=SD200Plan.changed.scopeDescription;return}
        }
        guard let plan=pilotPlan(console,mode),plan.listener.id==expected else {return}
        let module=id,cancel=StreamStop(),generation=FleetNative.coordinator.generation
        stop=cancel;pilotMode=mode;pilotStage=0;pendingNormal=requested != nil
        message=nil;pilotMessage=nil;clockReport=nil
        Task {
            var accepted:UInt64?
            do {
                try await console.ownReference(module,stop:cancel,label:L("Shared clock calibration"),bus:plan)
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) { [self] in
                        try LivePilot.run(module,expected,mode,stop:cancel,generation:generation,pause:pause) {stage in
                            Task { @MainActor in
                                if self.stop === cancel {self.pilotStage=stage}
                            }
                        }
                    }
                    let result=try await worker.value
                    pilotReport=result
                    switch mode {
                    case .prepare:pilotMessage=L("Both modules are at factory zero. No output is active.")
                    case .home:pilotMessage=L("Both phase settings returned to factory zero.")
                    case .detector:
                        if result.detector?.held==true {
                            if result.detector?.reference != nil {accepted=result.sessionUS}
                            pilotMessage=L("Internal clocks aligned · 128 consecutive shared triggers verified.")
                        } else if result.stability.last?.constant==false {
                            pilotMessage=L("The shared trigger moved between ticks. Both clocks returned to factory zero.")
                        } else {
                            pilotMessage=L("Internal timing check rejected. Both clocks returned to factory zero.")
                        }
                    case .stability:
                        guard let first=result.stability.first,let last=result.stability.last else {
                            throw LivePhaseIntent.invalid
                        }
                        if first.constant {pilotMessage=L("No tick changes in 128 events. Factory zero retained.")}
                        else if last.constant {
                            pilotMessage=L("Tick changes in 128 events · {0} → 0. Receiver held at +100 ps.",first.changes)
                        } else {
                            pilotMessage=L("Tick changes in 128 events · {0} → {1}. Both clocks returned to zero.",first.changes,last.changes)
                        }
                    case .stepOpen:pilotMessage=L("No common reference met the detection threshold.")
                    case .board,.external,.weak:pilotMessage=L("Verified with fresh pairs. Keep the same probes and input paths.")
                    case .blank:pilotMessage=L("Open-input check complete. CLK OUT is off.")
                    }
                }
            } catch is CancellationError {
                pilotMessage=L("Calibration stopped. Check the phase state before continuing.")
            } catch is SharedClockPilot.Failure {
                pilotMessage=L("No stable common signal. Check the two 10× probes and the reference.")
            } catch is ClockDeskew.Reject {
                pilotMessage=L("Phase response or residual outside tolerance. No phase result accepted.")
            } catch is InterleaveDSP.Failure {
                pilotMessage=L("The four groups did not agree. No phase result accepted.")
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            if mode.output && !console.rows.contains(where:{$0.id==module && $0.outputNotice==nil &&
                                                            $0.state == .ready && $0.liveRefAvailable}) {
                outputUncertain=true
            }
            pendingNormal=false;pilotMode=nil;stopping=false;stop=nil
            guard let requested,let session=accepted,!cancel.requested,!Task.isCancelled else {return}
            // Only this explicit startup or panel request may continue into Normal.
            // Closing the window, a missed validation or another binding
            // invalidates that one request even during the final rescan.
            guard session>0,pilotReport?.sessionUS==session,busPlan==requested,canShare(console),
                  requested.devices.enumerated().allSatisfy({ i,member in
                      console.rows.contains(where:{$0.id==member && $0.livePhaseStep==4 &&
                          $0.livePhaseRole==i+1 && UInt64(exactly:$0.livePhaseSessionUS)==session})
                  }) else {message=SD200Plan.changed.scopeDescription;return}
            timeAxis = .backplane
            start(console,once:false,requiredPhase:session)
            if !running {message=SD200Plan.changed.scopeDescription}
        }
    }
    func restoreLocalPhase(_ console:DeskFleetConsole) {
        guard !running,!console.reserved.contains(id),console.rows.contains(where:{
            $0.id==id && $0.supportsLivePilot && $0.liveRefAvailable && $0.livePhaseStep>0
        }) else {return}
        let module=id,cancel=StreamStop(),generation=FleetNative.coordinator.generation
        stop=cancel;restoringPhase=true;pilotMessage=nil;message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel,label:L("Return to factory phase"))
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) {
                        try LivePhaseRun.restoreOne(module,generation:generation)
                    }
                    _=try await worker.value
                    pilotReport=nil
                    pilotMessage=L("This module returned to factory zero.")
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            restoringPhase=false;stopping=false;stop=nil
        }
    }
    var status:String {
        if restoringPhase {return L("Return to factory phase")}
        if stopping {return L("Stopping…")}
        if let mode=pilotMode {
            if mode == .detector {
                if (-900 ..< 0).contains(pilotStage) {return L("Phase hold · 64 of 128 triggers · {0} s left",-pilotStage)}
                if pilotStage==6 {return L("Rechecking both clocks after 128 triggers…")}
                if pilotStage==5 {return L("Verifying 128 shared triggers…")}
                if pilotStage==4 {return L("Checking the fine adjustment…")}
                return L("Internal timing · {0} / 3",max(1,pilotStage))
            }
            if mode == .stability {
                return pilotStage<2 ? L("Verifying the backplane · factory zero"):L("Verifying the backplane · +100 ps")
            }
            return mode.measures ? L("Measuring phase · {0} / 3",max(1,pilotStage)):L("Shared clock calibration")
        }
        if checkingClock {return L("Checking clock and restoring PXI_Clk10…")}
        if checkingTemperature {return L("Reading local sensor…")}
        if checkingQuad {return L("Internal reference · checking all four cores…")}
        if let step=balanceStep {
            return step<0 ? L("Checking internal sine · 50 Ω") :
                L("Identifying ADC cores · {0} / {1}",step,Int(PXIeADCMapSteps))
        }
        if runningClock != nil {return L("CLK IN · single acquisition")}
        if let n=boardStep {return L("Self-calibration · {0} / {1}",n,NativeBoardCalibration.count(io.bandMHz))}
        if let n=calibrationStep {return L("Checking {0} · {1} / {2}",source.label,n,calibrationCount)}
        if running {
            if busHistory?.last?.hit ?? (history.latest?.hit==true) {return L("Triggered")}
            if settings.dual {return single ? L("Single · waiting for two edges"):L("Normal · waiting for two edges")}
            return single ? L("Single · waiting for edge"):L("Normal · waiting for edge")
        }
        if message != nil {return L("Stopped")}
        if replayingRecords {return L("Replay")}
        if bufferFull {return L("Buffer full")}
        if history.attempts>0 {return history.hits>0 ? L("Hold"):L("Stopped")}
        return L("Ready")
    }
    init(_ id:FleetBinding) {
        self.id=id
        calibrationReport=NativeBoardCalibration.latest(id)
        correction=LiveRefAlignmentCache.load(id,source:source)
    }
    func reflectFront(_ row:FleetDevice) {
        if row.id==id,!running,recordMemory != row.recordMemory {recordMemory=row.recordMemory}
        if row.id==id,!running,freePosition != row.freePosition {freePosition=row.freePosition}
        guard row.id==id,!running,let preset=row.front,!preset.split,
              preset.rangeMV==1000,io.bandwidth != preset.bandMHz else {return}
        io.bandMHz=preset.bandMHz==20 ? nil:UInt32(preset.bandMHz)
        // Read back the prepared path. No relay change or persistent output request.
        io.event = .off
        io.pin=0
        io.clockOut=false
        clockReport=nil
        calibrationReport=NativeBoardCalibration.latest(id,bandMHz:io.bandMHz)
        changeSource()
        temperatureReport=nil
        balanceReport=nil
    }
    func checkClock(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!console.reserved.contains(id),let q=clockRequest,
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsClockCheck})
        else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        clockReport=nil
        checkingClock=true
        stop=cancel
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) {
                        try LiveRefRun.checkClock(module,q,generation:generation)
                    }
                    clockReport=try await worker.value
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            checkingClock=false
            stopping=false
            stop=nil
        }
    }
    func readTemperature(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsTemperature})
        else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        temperatureReport=nil
        checkingTemperature=true
        stop=cancel
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                if !cancel.requested {
                    let worker=Task.detached(priority:.userInitiated) {
                        try LiveRefRun.temperature(module,generation:generation)
                    }
                    temperatureReport=try await worker.value
                    calibrationReport=NativeBoardCalibration.latest(module)
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            checkingTemperature=false
            stopping=false
            stop=nil
        }
    }
    var quadNote:String? {
        guard !checkingQuad,let survey=quadSurvey,survey.binding==id,survey.input==io.oneChannel?.input,
              survey.bandwidthMHz==io.bandwidth else {return nil}
        if let model=survey.candidate,model.qualified,
           let result=model.confirmation?.checks.suffix(2).max(by:{$0.afterDBc<$1.afterDBc}) {
            guard QuadCalibrationCache.shared.current(settings)==model else {return nil}
            return L("Re-entry verified · {0} MHz · images {1} → {2} dBc",
                     String(format:"%.3f",result.validationHz/1e6),String(format:"%.1f",result.beforeDBc),
                     String(format:"%.1f",result.afterDBc))
        }
        if survey.records<QuadReference.buffer.limit || survey.rejection=="missingRearm" {
            return L("Internal reference incomplete. Four-core correction is off.")
        }
        return L("The reference failed validation. Four-core correction is off.")
    }
    func canCheckQuad(_ console:DeskFleetConsole)->Bool {
        guard canSelectQuad,let one=io.oneChannel,!running,!savingQuad,!openingRecords,!console.reserved.contains(id),
              QuadReference.accepts(QuadReference.settings(id,one:one,band:io.bandMHz)),
              let row=console.rows.first(where:{$0.id==id}) else {return false}
        return row.liveRefAvailable && row.state == .ready && row.front==io.frontPreset &&
            row.supportsQuadReference && row.livePhaseStep==0 && row.adcCheckNotice==nil && row.outputNotice==nil
    }
    func clearQuad() {
        guard !running,!openingRecords,io.oneChannel != nil else {return}
        objectWillChange.send()
        QuadCalibrationCache.shared.remove(id,key:io.key)
    }
    func saveQuad(in folder:URL) {
        guard !savingQuad,!running,let check=quadMeasurement,check.count>0 else {return}
        let key=io.key
        savingQuad=true
        quadErrors[key]=nil
        Task {
            defer {savingQuad=false}
            do {quadExports[key]=try await Task.detached(priority:.utility) {try check.save(in:folder)}.value}
            catch {quadErrors[key]=error.scopeDescription}
        }
    }
    func rememberQuad(_ check:QuadReference.Measurement) {
        let report=check.survey
        guard report.binding==id,report.input==io.oneChannel?.input,report.bandwidthMHz==io.bandwidth,
              io.key != .max,!savingQuad else {return}
        if let model=report.candidate,model.qualified {QuadCalibrationCache.shared.install(model)}
        quadChecks[io.key]=check
        quadExports[io.key]=nil
        quadErrors[io.key]=nil
    }
    func checkQuad(_ console:DeskFleetConsole) {
        guard canCheckQuad(console),let one=io.oneChannel else {return}
        let s=QuadReference.settings(id,one:one,band:io.bandMHz)
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        stop=cancel
        checkingQuad=true
        message=nil
        Task {
            var submitted=false
            do {
                try await console.ownReference(module,stop:cancel,label:L("Internal ADC check · do not connect inputs"))
                if !cancel.requested {
                    submitted=true
                    let worker=Task.detached(priority:.userInitiated) {
                        QuadCalibrationCache.shared.remove(module,key:s.io.key)
                        return try LiveRefRun.quadReference(s,stop:cancel,generation:generation,confirmReentry:true)
                    }
                    let check=try await worker.value
                    if !cancel.requested,io==s.io,stop === cancel {rememberQuad(check)}
                }
            } catch is CancellationError where cancel.requested {
                // A clean user STOP has already been verified in liveRecords.
            } catch {
                if submitted,(error as? OneChannel.Failure)?.restored != true {balanceUnconfirmed=true}
                message=error.scopeDescription
            }
            await console.endReference(module,stop:cancel)
            checkingQuad=false
            stopping=false
            stop=nil
        }
    }
    func checkBalance(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!outputUncertain,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsADCBalance}) else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        stop=cancel
        balanceStep = -1
        balanceReport=nil
        clockReport=nil
        message=nil
        Task {
            var submitted=false
            do {
                try await console.ownReference(module,stop:cancel,label:L("Internal ADC check · do not connect inputs"))
                if !cancel.requested {
                    submitted=true
                    let worker=Task.detached(priority:.userInitiated) { [self] in
                        try LiveRefRun.adcBalance(module,stop:cancel,generation:generation) { count in
                            Task { @MainActor in
                                if self.stop === cancel,let n=self.balanceStep {self.balanceStep=max(n,count)}
                            }
                        }
                    }
                    let report=try await worker.value
                    balanceUnconfirmed=false
                    if !cancel.requested,report?.id==module {balanceReport=report}
                }
            } catch {
                if submitted {balanceUnconfirmed=true}
                message=error.scopeDescription
            }
            await console.endReference(module,stop:cancel)
            balanceStep=nil
            stopping=false
            stop=nil
        }
    }
    func selfCalibrate(_ console:DeskFleetConsole) {
        guard !running,!io.drives,!console.reserved.contains(id),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && $0.supportsInternalCal})
        else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation
        let band=io.bandMHz
        stop=cancel
        boardStep=0
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                let worker=Task.detached(priority:.userInitiated) { [self] in
                    try LiveRefRun.selfCalibrate(module,full:true,stop:cancel,generation:generation,bandMHz:band) { count in
                        Task { @MainActor in
                            if self.stop === cancel,let n=self.boardStep {self.boardStep=max(n,count)}
                        }
                    }
                }
                let report=try await worker.value
                calibrationReport=report
                temperatureReport=nil
                changeSource()
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            boardStep=nil
            stopping=false
            stop=nil
        }
    }
    func calibrate(_ console:DeskFleetConsole,exactStep:Int?=nil) {
        if let exactStep {
            guard steps==exactStep,LiveRefAlignment.canCheck(exactStep,source,io.bandMHz) else {return}
        }
        let one=io.oneChannel
        guard !running,source.valid,io.analogCorrection,!io.drives,!console.reserved.contains(id),
              one==nil || (one?.input==input && !console.squareModules.contains(id) && canSelectQuad),
              console.rows.contains(where:{$0.id==id && $0.liveRefAvailable && (one==nil || $0.supportsQuadComparator)}) else {return}
        let cancel=StreamStop(),module=id,generation=FleetNative.coordinator.generation,selected=source
        let band=io.bandMHz
        stop=cancel
        calibrationCount=exactStep==nil ? LiveRefAlignment.count(selected,band):LiveRefAlignment.exactCount
        calibrationStep=0
        message=nil
        Task {
            do {
                try await console.ownReference(module,stop:cancel)
                let worker=Task.detached(priority:.userInitiated) { [self] in
                    let entry=try LiveRefRun.calibrate(module,source:selected,stop:cancel,generation:generation,
                                                       bandMHz:band,exactStep:exactStep,oneChannel:one) { _ in
                        Task { @MainActor in
                            if self.stop === cancel,let n=self.calibrationStep {self.calibrationStep=n+1}
                        }
                    }
                    return try entry.checked(for:module,boot:LiveRefAlignmentCache.boot,hash:entry.tableSHA256,
                                             bandMHz:band,quadInput:one?.input)
                }
                let accepted=try await worker.value
                if selected==source && io.bandMHz==band && io.oneChannel==one && (exactStep==nil || steps==exactStep) {
                    correction=accepted
                    useCorrection=abs(steps)<=16
                }
            } catch {message=error.scopeDescription}
            await console.endReference(module,stop:cancel)
            calibrationStep=nil
            stopping=false
            stop=nil
        }
    }
    private struct GroupDisplay:Sendable {
        var origin:LiveBusTiming.Origin?
        var clock:LiveBusTiming.ClockReference?
        var source:LiveRefHistory
        var listener:LiveRefHistory?
    }
    // A slow fit or refresh may skip an intermediate view. The actual
    // history and both cards are advanced together on the worker.
    private func receiveGroups(_ plan:RecordGroupPlan,stop:StreamStop,generation:UUID,requiredPhase:UInt64?)async throws {
        let phase=pilotReport,spool=self.spool
        let (updates,relay)=AsyncStream<GroupDisplay>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let (progress,stages)=AsyncStream<RecordRing.Progress>.makeStream(bufferingPolicy:.bufferingNewest(1))
        let monitor=Task {for await value in progress {groupProgress=value}}
        let worker=Task.detached(priority:.userInitiated) {
            defer {stages.finish();relay.finish()}
            let empty=LiveRefHistory(capacity:plan.capacity,policy:plan.buffer.policy)
            var display=GroupDisplay(source:empty,listener:plan.bus==nil ? nil:empty)
            let start=ProcessInfo.processInfo.systemUptime
            var reservation:LiveBusReservation?
            if let requiredPhase {
                guard let bus=plan.bus,let phase,phase.sessionUS==requiredPhase else {throw SD200Plan.changed}
                let lock=try LiveBusReservation(bus.devices)
                guard let clock=try phase.clockReference(bus,lock) else {throw SD200Plan.changed}
                display.clock=clock
                reservation=lock
            }
            try RecordGroupRun.run(plan,stop:stop,generation:generation,reservation:reservation,progress:{id,stage in
                if id==plan.source.id,let stage {stages.yield(stage)}
            }) {group in
                let seconds=ProcessInfo.processInfo.systemUptime-start
                let before=display.source.hits
                try display.source.appendGroup(group.source,partial:group.partial,seconds:seconds)
                if let peer=group.listener {
                    if display.origin==nil,let a=group.source.frames.first,let b=peer.frames.first {
                        display.origin=LiveBusTiming.Origin(a,b)
                    }
                    try display.listener?.appendGroup(peer,partial:group.partial,seconds:seconds)
                }
                spool.append(display.source,after:before,peer:display.listener)
                relay.yield(display)
                return !stop.requested
            }
        }
        for await display in updates {
            groupOrigin=display.origin
            groupClock=display.clock
            groupListener=display.listener
            history=display.source
        }
        await monitor.value
        try await worker.value
    }
    var matchedGroup:(source:LiveRefFrame,listener:LiveRefFrame)? {
        guard let a=pinned ?? history.frames.last,let b=peerPinned ?? groupListener?.frames.last,
              a.id==b.id,a.segment==b.segment,let tx=a.recordArm,let rx=b.recordArm,tx.matches(rx) else {return nil}
        return (a,b)
    }
    func publish(_ update:LiveBusHistory) {
        groupListener=nil;showListener=false
        guard update.plan.source.id==id,update.plan.listener.id==listenerID else {return}
        busHistory=update
        history=update.source
    }
    func halt() {
        guard let stop else {return}
        stopping=true
        stop.request()
    }
    /// A `limit` ends the run after that many records.
    func start(_ console:DeskFleetConsole,once:Bool,limit:Int?=nil,clock:ClockCheck.Request?=nil,requiredPhase:UInt64?=nil) {
        if let limit {guard !once,clock==nil,listenerID==nil || groupSelection.grouped,
                            limit%settings.segments==0 else {return}}
        if let requiredPhase {
            guard clock==nil,phaseRecordSupported,listenerID != nil,requiredPhase>0,requiredPhase==pilotReport?.sessionUS,
                  pilotReport?.source==id,pilotReport?.listener==listenerID,
                  pilotReport?.detector?.held==true,pilotReport?.detector?.reference != nil else {return}
        }
        guard listenerID==nil || (clock==nil && canShare(console)) else {return}
        let bus=busPlan
        let request:LiveRefSettings
        if let clock {
            guard once,let s=clockedSettings,s.io.clockInput==clock,
                  console.rows.contains(where:{$0.id==id && $0.supportsLiveClock}) else {return}
            request=s
        } else {request=settings}
        guard !running,!openingRecords,request.choice != nil,!console.reserved.contains(id),
              let row=console.rows.first(where:{$0.id==id && $0.liveRefAvailable && $0.front==request.io.frontPreset}),
              row.accepts(position:request.position,deep:request.paged),
              acceptsRecords(request,on:row) else {return}
        recordMemory=row.recordMemory
        let selected=bus?.source ?? request
        var requestedBuffer=self.buffer(once:once)
        if once && selected.grouped {requestedBuffer.limit=selected.segments}
        if let limit {
            requestedBuffer = .init(policy:.fill,limit:min(max(selected.segments,limit),bufferCapacity),memory:recordMemory)
        }
        let buffer=requestedBuffer
        let group:RecordGroupPlan?
        do {group=selected.grouped ? try RecordGroupPlan(selected,bus:bus,buffer:buffer):nil}
        catch {message=error.scopeDescription;return}
        let cancel=StreamStop()
        let generation=FleetNative.coordinator.generation
        calibrationReport=NativeBoardCalibration.latest(id,bandMHz:request.io.bandMHz)
        runListeners=listenerChoices(console.rows)
        stop=cancel
        single=once
        runningClock=clock
        if clock != nil {clockReport=nil}
        stopping=false
        position=nil
        replayingRecords=false
        savedRecords=nil
        message=nil
        let policy=bufferPolicy,spool=self.spool
        // One acquisition engine for every policy. CLK IN and panel outputs
        // need a new arm per event.
        let stream=clock==nil && !request.io.drives
        // A pair of edges is one event with two records.
        let room=group?.capacity ?? max(buffer.capacity(request.points)/request.segments*request.segments,request.segments)
        func empty()->LiveRefHistory {LiveRefHistory(capacity:room,policy:buffer.policy)}
        Task {
            var submitted=false
            do {
                try await console.ownReference(id,stop:cancel,bus:bus)
                submitted=true
                archive=nil
                busHistory=group==nil ? bus.map(LiveBusHistory.init):nil
                groupListener=nil;showListener=false;groupProgress=nil
                groupOrigin=nil;groupClock=nil
                history=bus==nil || group != nil ? empty():LiveRefHistory()
                if let group {
                    listenerCalibration=bus.flatMap {NativeBoardCalibration.latest($0.listener.id,bandMHz:$0.listener.io.bandMHz)?.adc}
                    try await receiveGroups(group,stop:cancel,generation:generation,requiredPhase:requiredPhase)
                } else if let bus {
                    listenerCalibration=NativeBoardCalibration.latest(bus.listener.id,bandMHz:bus.listener.io.bandMHz)?.adc
                    let phase=pilotReport
                    let (stream,relay)=AsyncStream<LiveBusHistory>.makeStream(bufferingPolicy:.bufferingNewest(1))
                    let worker=Task.detached(priority:.userInitiated) {
                        defer {relay.finish()}
                        let lock=try LiveBusReservation(bus.devices)
                        let calibration=try phase?.calibration(bus,lock)
                        let clock=try phase?.clockReference(bus,lock)
                        if requiredPhase != nil && clock==nil {throw SD200Plan.changed}
                        let collector=LiveBusCollector(bus,relay:relay,once:once,policy:policy,calibration:calibration,clock:clock,spool:spool)
                        try LiveBusRun.run(bus,stop:cancel,generation:generation,reservation:lock) {try collector.receive($0)}
                    }
                    for await update in stream {publish(update)}
                    try await worker.value
                } else {
                    listenerCalibration=nil
                    var current=request
                    while !cancel.requested {
                        let arm=current
                        let change=StreamStop()
                        // A level that moves during a run starts a new list.
                        // Never discard a buffer that is meant to keep all.
                        if stream && buffer.policy == .circular {rearm=change}
                        let blank=empty()
                        let (updates,relay)=AsyncStream<LiveRefHistory>.makeStream(bufferingPolicy:.bufferingNewest(1))
                        let worker=Task.detached(priority:.userInitiated) {
                            defer {relay.finish()}
                            var fresh=blank
                            let began=ProcessInfo.processInfo.systemUptime
                            if stream {
                                try LiveRefRun.stream(arm,buffer:buffer,stop:cancel,generation:generation) {update in
                                    let before=fresh.hits
                                    try fresh.append(update,seconds:ProcessInfo.processInfo.systemUptime-began)
                                    spool.append(fresh,after:before)
                                    relay.yield(fresh)
                                    return !change.requested
                                }
                                return
                            }
                            try LiveRefRun.run(arm,stop:cancel,generation:generation) {frame in
                                let before=fresh.hits
                                try fresh.append(frame,seconds:ProcessInfo.processInfo.systemUptime-began)
                                spool.append(fresh,after:before)
                                relay.yield(fresh)
                                return !change.requested && clock==nil && !fresh.full
                            }
                        }
                        // The worker owns the complete history. Coalesce UI updates
                        // at the stream boundary, including while tracking a handle.
                        for await update in updates {
                            presentHistory(update)
                            if stream && !once && !change.requested && !cancel.requested {
                                // Leave time for mouse-down and the first drag event
                                // between costly full-panel layout transactions.
                                try? await Task.sleep(nanoseconds:80_000_000)
                            }
                        }
                        editAxes(false)
                        try await worker.value
                        guard change.requested,!cancel.requested,!stopping else {break}
                        current=settings
                        guard current.io==request.io,current.input==request.input,
                              current.choice != nil else {throw LiveRefFrame.invalid}
                        // A history only accepts records with identical settings and ordinals.
                        position=nil
                        history=empty()
                    }
                }
                if request.io.drives && history.attempts>0 {outputUncertain=false}
            } catch {
                if submitted && request.io.drives {outputUncertain=true}
                message=error.scopeDescription
            }
            editAxes(false)
            rearm=nil
            stopWriting()
            await console.endReference(id,stop:cancel)
            groupProgress=nil
            runningClock=nil
            runListeners=nil
            stopping=false
            stop=nil
        }
    }
    func save() {
        guard canExport,let presentation else {return}
        let frame=presentation.source.frame
        let names=[id.label,presentation.listener?.frame.settings.id.label].compactMap{$0}.joined(separator:"-")
        let panel=NSSavePanel()
        panel.nameFieldStringValue="Live-\(names)-\(frame.label).csv"
        panel.allowedContentTypes=[.commaSeparatedText]
        guard panel.runModal() == .OK,let url=panel.url else {return}
        do {
            try presentation.csv().write(to:url,atomically:true,encoding:.utf8)
        } catch {message=error.scopeDescription}
    }
    /// All records in memory. A run that continues is not interrupted.
    var canSaveRecords:Bool {
        recordingID==nil && !savingRecords && !replayingRecords && busHistory==nil && !history.frames.isEmpty &&
            history.frames.last?.settings.io.clockInput==nil
    }
    func saveRecords(in folder:URL) {
        guard canSaveRecords else {return}
        let list=history,peer=groupListener
        savingRecords=true
        savedRecords=nil
        message=nil
        Task {
            defer {savingRecords=false}
            do {savedRecords=try await Task.detached(priority:.utility) {try RecordFile.save(list,listener:peer,in:folder)}.value}
            catch {message=error.scopeDescription}
        }
    }
    /// A complete run or a legacy single-record archive.
    func openRecords(_ folder:URL,completion:((String?)->Void)?=nil) {
        guard !running,!openingRecords else {return}
        if FileManager.default.fileExists(atPath:folder.appendingPathComponent("capture.json").path) {
            openArchive(folder,completion:completion)
            return
        }
        openingRecords=true
        message=nil
        Task {
            defer {openingRecords=false}
            do {
                let list=try await Task.detached(priority:.userInitiated) {try RecordFile.openGroup(folder)}.value
                guard !running else {return}
                archive=nil
                position=nil
                busHistory=nil;groupListener=nil;showListener=false
                single=false
                savedRecords=nil
                replayingRecords=true
                groupListener=list.listener;showListener=false
                history=list.source
                completion?(nil)
            } catch {message=error.scopeDescription;completion?(error.scopeDescription)}
        }
    }
}

/// Keep matched records in RAM, independently of the redraw rate. The
/// exchange can release the final ACK from either of its two threads.
private final class LiveBusCollector:@unchecked Sendable {
    private let lock=NSLock()
    private let began=ProcessInfo.processInfo.systemUptime
    private let relay:AsyncStream<LiveBusHistory>.Continuation
    private let once:Bool
    private var history:LiveBusHistory
    private let spool:RecordSpool?
    init(_ plan:LiveBusPlan,relay:AsyncStream<LiveBusHistory>.Continuation,once:Bool,policy:RecordRing.Policy = .circular,
         calibration:LiveBusTiming.Calibration?=nil,clock:LiveBusTiming.ClockReference?=nil,spool:RecordSpool?=nil) {
        self.spool=spool
        history=LiveBusHistory(plan,calibration:calibration,clock:clock,policy:policy);self.relay=relay;self.once=once
    }
    func receive(_ frame:LiveBusFrame)throws->Bool {
        try lock.withLock {
            let before=history.source.hits
            try history.append(frame,seconds:ProcessInfo.processInfo.systemUptime-began)
            spool?.append(history.source,after:before,peer:history.listener)
            if case .terminated=relay.yield(history) {return false}
            return !(once && frame.hit) && !history.source.full
        }
    }
}

/// A new process can explicitly request Normal for a pinned, ready pair.
/// Consume the request before awaiting discovery. Restoring/reopening a
/// window or reconnecting a device must never start a new acquisition.
@MainActor enum DeskBusStartup {
    struct Request {
        let plan:LiveBusPlan
        let align:Bool
    }
    private static var pending:Request?
    static func prepare(_ args:[String])throws {
        guard pending==nil,(12...17).contains(args.count),args.first=="desk-live-bus" else {throw LiveRefFrame.invalid}
        try SD200Plan.checkedHost()
        let lead=try LiveRefCLI.pin(args)
        let peer=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        pending=try request(args,lead,peer)
    }
    static func request(_ args:[String],_ a:FleetBinding,_ b:FleetBinding)throws->Request {
        let plan=try plan(args,a,b)
        return Request(plan:plan,align:args[11]=="align-disconnected-normal")
    }
    static func take()->Request? {
        defer {pending=nil}
        return pending
    }
    static func plan(_ args:[String],_ a:FleetBinding,_ b:FleetBinding)throws->LiveBusPlan {
        func pinned(_ id:FleetBinding,_ i:Int)->Bool {
            Int(args[i])==id.port && args[i+1].hasPrefix("0x") &&
            UInt64(args[i+1].dropFirst(2),radix:16)==id.registryID && UInt64(args[i+2])==id.serviceID
        }
        guard (12...17).contains(args.count),args.first=="desk-live-bus",
              ["normal","align-disconnected-normal"].contains(args[11]),
              pinned(a,1),pinned(b,4),["0","1"].contains(args[7]) else {throw LiveRefFrame.invalid}
        var options=Array(args.dropFirst(12))
        if args[11]=="align-disconnected-normal" {
            // Existing calibration workflow is limited to one short record.
            guard options.isEmpty || options==["band175"] || options==["band300"] else {throw LiveRefFrame.invalid}
            let cmd=["live-bus"]+Array(args[1...10])+["1","pre50"]+options
            return try LiveBusCLI.parse(cmd,lead:a,peer:b).0
        }
        if options.first.flatMap(LiveRefSettings.position)==nil {options.insert("pre50",at:0)}
        guard options.dropFirst().allSatisfy({word in
            ["pair","band175","band300"].contains(word) || word.hasPrefix("div") ||
                InputHoldoff.allCases.contains(where:{$0.suffix.first==word})
        }) else {throw LiveRefFrame.invalid}
        let cmd=["live-ref-fast"]+Array(args[1...3])+Array(args[7...10])+["1"]+options
        var (s,_)=try LiveRefCLI.settings(cmd,id:a,records:true)
        if !s.paged && s.io.divider != 1 {s.compactGroup=true}
        return try LiveBusPlan(s,listener:b)
    }
    static func apply(_ plan:LiveBusPlan,to receiver:DeskLiveReceiver,console:DeskFleetConsole)throws {
        let s=plan.source
        guard console.availableForBus(plan),receiver.id==s.id,!receiver.running,
              receiver.history.attempts==0,!receiver.outputUncertain,!receiver.balanceUnconfirmed,
              !s.diagnostic,!s.io.drives,s.io.source == .local,s.hold,s.batch,
              s.io.clockInput==nil,s.io.bandMHz==receiver.io.bandMHz,s.quarter>0,
              s.hysteresis == .automatic,s.io.reject == .off else {throw SD200Plan.changed}
        receiver.selectPoints(s.points)
        receiver.pretrigger=s.position
        receiver.dual=s.dual
        receiver.pairHoldoff=s.holdoff
        receiver.io.divider=s.io.divider
        receiver.selectConnector(s.input)
        receiver.rising=s.rising
        receiver.steps=s.steps
        receiver.listenerID=plan.listener.id
        guard receiver.busPlan==plan,receiver.canShare(console) else {throw SD200Plan.changed}
    }
}

struct DeskLiveReference:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject private var group:DeskScopeGroup
    @State private var exiting=false
    @State private var editingLocked=false
    // Start and STOP swap a live reader and a sealed recording. Keep the page
    // outside the reader's identity while rebuilding its analysis model.
    @State private var liveOverview=false
    @State private var footerNotice:DeskLiveNotice?
    var language:DeskLanguage?

    init(desk:DeskModel,console:DeskFleetConsole,language:DeskLanguage?=nil) {
        self.desk=desk;self.console=console;self.language=language
        group=desk.scopeGroup
    }
    private var receivers:[FleetBinding:DeskLiveReceiver] {group.receivers}
    private func reconcile() {group.reconcile(console)}
    private var outputReady:Bool {
        !desk.squareStopping && (desk.squareSource==nil || (!console.squareModules.isEmpty && desk.squareActive))
    }

    private var direct:Bool {!desk.hardwareCanvas && (desk.liveActive != nil || desk.liveRecording != nil)}
    private var finite:Bool {desk.hardwareCanvas && console.selected.members.count>2 && group.mode(console.selected) == .shared}
    private var transport:DeskScopeCapture {
        .init(desk:desk,console:console,scope:group,hardware:desk.hardwareCanvas,switchTrigger:{
            guard !exiting,desk.continuous==nil else {return}
            desk.showSoftwareTriggerOnReturn=desk.hardwareCanvas
            exiting=true
        })
    }

    private var moduleActions:some View {
        HStack(spacing:8) {
            Spacer()
            if console.referenceCount>0 {
                Button(L("Stop all triggers")) {receivers.values.forEach {$0.halt()}}
            }
            if console.showingScan {ProgressView().controlSize(.small)}
        }
    }
    var body:some View {
        VStack(spacing:0) {
            if direct {
                // PFI handoff and direct point captures already own their
                // transport. Keep the group and lock it to the captured pins.
                DeskLivePanel(desk:desk,language:language,groupOverview:$liveOverview)
            } else if !desk.hardwareCanvas || finite || group.selected(console.selected)==nil {
                DeskLivePanel(desk:desk,language:language,capture:transport,
                              groupOverview:desk.hardwareCanvas ? nil:$liveOverview)
                    .id(transport.identity)
            } else if let rx=group.selected(console.selected) {
                DeskLiveRefDetails(rx:rx,console:console,
                    owner:desk,language:language,
                    modules:console.referenceCount>0 || console.showingScan ? AnyView(moduleActions):nil,
                    sourceCards:group.cards(console.selected),
                    selectCard:{group.select($0,console:console)},scope:group,
                    controlsEnabled:outputReady || console.usingHardware,
                    softwareTrigger:{
                        desk.showSoftwareTriggerOnReturn=true
                        exiting=true
                    }).id(transport.identity)
            }
            // A single footer spans the graph, measurements and inspector.
            // It stays in place across analysis tabs and trigger changes.
            DeskScopeStrip(desk:desk,console:console,scope:group,rolling:!desk.hardwareCanvas,
                changeMode:{next in
                    group.choose(next,console:console,rolling:!desk.hardwareCanvas)
                    if !desk.hardwareCanvas && next == .phase {transport.switchTrigger()}
                },editingLocked:direct || editingLocked || desk.continuous != nil,notice:footerNotice)
        }
        .onChange(of:console.selected.id) { _ in liveOverview=false }
        .onChange(of:desk.hardwareCanvas) { _ in liveOverview=false }
        .onPreferenceChange(DeskLiveNoticeKey.self) {footerNotice=$0}
        .onPreferenceChange(DeskScopeEditing.self) {editingLocked=$0}
        .foregroundStyle(DeskColor.ink).background(DeskColor.background)
        .tint(DeskColor.accent).preferredColorScheme(.dark)
        .disabled(exiting || group.resolvingLaunch)
        .task(id:exiting) {
            guard exiting else {return}
            // Keep the same plan and transfer control only after STOP has
            // published the final recording and released the hardware.
            group.cancelLive()
            let wasHardware=desk.hardwareCanvas
            let plan=console.selected.id
            if console.inUse(plan) {console.stop(plan)}
            while console.inUse(plan) {
                do {try await Task.sleep(nanoseconds:30_000_000)} catch {return}
            }
            let binding=desk.devices.observation.binding
            receivers.values.forEach {$0.halt()}
            while receivers.values.contains(where:{$0.running}) || console.referenceCount>0 {
                do {try await Task.sleep(nanoseconds:30_000_000)} catch {return}
            }
            // A final trigger can start an inventory refresh. Allow transient
            // work to finish, without trapping the user on a disconnected card.
            for _ in 0..<100 {
                if !console.scanning && desk.deviceRead==nil && !desk.locked && !desk.readingTables &&
                    !desk.squareStopping && !desk.liveSaving {break}
                do {try await Task.sleep(nanoseconds:30_000_000)} catch {return}
            }
            // Trigger arms publish new probe counters even without an edge.
            // Refresh before Live snapshots its target, not on the next idle
            // poll. An active PFI lease performs its own scan during handoff.
            if desk.squareLease==nil {await desk.refreshDevices(force:true)}
            guard !Task.isCancelled else {return}
            exiting=false
            guard console.selected.id==plan,wasHardware==desk.hardwareCanvas else {return}
            if wasHardware {desk.resumeLiveAfterTrigger(binding:binding)}
            else {desk.enterHardwareCanvas()}
        }
        .onAppear {
            transport.configure()
            group.prepareProbes(console.selected,from:desk.devices.liveConnections)
        }
        .task(id:group.softwareEntry?.id) {
            if let entry=group.softwareEntry {await transport.startOnEntry(entry)}
        }
        .task {
            guard desk.hardwareCanvas else {return}
            let request=DeskBusStartup.take(),plan=request?.plan
            let complete=await group.discover(console,desk:desk,force:true,launch:plan != nil)
            guard !Task.isCancelled,!exiting,let plan else {return}
            do {
                guard complete,!console.scanning,let receiver=receivers[plan.source.id] else {throw SD200Plan.changed}
                try group.adopt(plan,aligned:request?.align==true,console:console)
                if request?.align==true {
                    receiver.pilot(console,.detector,expected:plan.listener.id,thenNormal:plan)
                } else {
                    receiver.start(console,once:false)
                }
                guard receiver.running else {throw SD200Plan.changed}
            } catch {
                receivers[plan.source.id]?.message=error.scopeDescription
                let text=L("Could not arm {0} and {1}. No other module was started.",plan.source.id.label,plan.listener.id.label)
                group.issue=text+" "+error.scopeDescription
                FileHandle.standardError.write(Data(("ScopeDesk: "+error.scopeDescription+"\n").utf8))
            }
        }
        .task {
            // Refresh idle rows after hot-plug or a temporary lock. This
            // refresh never adopts a new service into an existing draft.
            while !Task.isCancelled {
                do {try await Task.sleep(nanoseconds:2_000_000_000)} catch {return}
                if !exiting,desk.liveActive==nil,group.softwareEntry==nil,!console.usingHardware,!group.anyRunning,!group.configuring {
                    _=await group.discover(console,desk:desk)
                }
            }
        }
        .onChange(of:desk.liveActive != nil) {active in
            guard !active else {return}
            Task {
                while console.scanning && !Task.isCancelled {try? await Task.sleep(nanoseconds:50_000_000)}
                guard !Task.isCancelled,desk.liveActive==nil else {return}
                _=await group.discover(console,desk:desk,force:true)
            }
        }
        .onChange(of:console.squareModules) {modules in
            if modules.isEmpty {Task {_=await group.discover(console,desk:desk,force:true)}}
            else {reconcile()}
        }
        .onChange(of:console.rows) {_ in reconcile()}
        .onChange(of:console.selected) {plan in
            transport.configure()
            group.prepareProbes(plan,from:desk.devices.liveConnections)
        }
        .onChange(of:desk.hardwareCanvas) {_ in transport.configure()}
        .onChange(of:console.usingHardware) {busy in if !busy {desk.scheduleInventory()} }
    }
}

/// Only an explicit action in this panel can turn on CLK OUT for a
/// common-point measurement. Changing tabs or discovering a device never does.
private struct LivePilotPanel:View {
    @ObservedObject var rx:DeskLiveReceiver
    @ObservedObject var console:DeskFleetConsole
    let row:FleetDevice
    private struct Request:Identifiable {
        let id=UUID()
        let mode:LivePilot.Mode
        let peer:FleetBinding?
        let title,details:String
        var normal:LiveBusPlan?=nil
        var pause:ClockDetector.Pause?=nil
    }
    @State private var pause:ClockDetector.Pause?
    @State private var request:Request?
    private var holdNotice:String {
        guard let pause else {return ""}
        return "\n\n"+L("After 64 triggers, both modules stop acquiring for {0} s. Keep all cables disconnected until the remaining 64 triggers and the final clock check finish.",pause.rawValue)
    }
    private var holdChoice:some View {
        Picker(L("Pause before trigger 65"),selection:$pause) {
            Text(L("No extra wait")).tag(ClockDetector.Pause?.none)
            ForEach(ClockDetector.Pause.allCases,id:\.rawValue) {duration in
                Text(L("{0} min",duration.rawValue/60)).tag(Optional(duration))
            }
        }
        .disabled(rx.pilotPlan(console,.detector)==nil)
        .accessibilityIdentifier("desk.liveRef.phase.interval")
    }
    private var peer:FleetDevice? {console.rows.first {$0.id==rx.listenerID}}
    private var canHome:Bool {rx.pilotPlan(console,.home) != nil}
    private var source:String {rx.id.label}
    private var target:String {rx.listenerID?.label ?? "—"}
    private func action(_ mode:LivePilot.Mode,_ label:String,_ name:String,_ detail:String)->some View {
        Button(label) {
            request=Request(mode:mode,peer:rx.listenerID,title:label,details:detail+(mode == .detector ? holdNotice:""),
                            pause:mode == .detector ? pause:nil)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .disabled(rx.pilotPlan(console,mode)==nil)
        .accessibilityIdentifier("desk.liveRef.phase."+name)
    }
    private var alignAndRun:some View {
        let plan=rx.normalAfterAlignment(console)
        let title=L("Align and start Normal…")
        return Button(title) {
            guard let plan else {return}
            let s=plan.source
            let edge=s.io.label(s.input)+(s.rising ? " ↑ ":" ↓ ")+SenseChoice.text(mv:s.levelMV)+" mV"
            var settings=L("{0} · {1} points × {2} · {3}% pretrigger",edge,s.samples,s.segments,String(format:"%g",Double(s.position)/10))
            if s.programmedMV != s.levelMV {
                settings+="\n"+L("Calibrated command {0} mV",SenseChoice.text(mv:s.programmedMV))
            }
            let warning=L("Disconnect every cable from {0} and {1} and reserve PXI_Trig0. Only the receiving clock will be adjusted. After 128 shared triggers and a fresh clock check, Normal starts with these settings. PFI and CLK OUT stay off.",source,target)
            request=Request(mode:.detector,peer:plan.listener.id,title:title,
                            details:warning+"\n\n"+settings+holdNotice,normal:plan,pause:pause)
        }
        .disabled(plan==nil)
        .accessibilityIdentifier("desk.liveRef.phase.alignNormal")
    }
    private var detector:ClockDetector.Summary? {
        guard let report=rx.pilotReport,let result=report.detector,result.held,
              let peer,report.source==row.id,report.listener==peer.id,row.livePhaseStep==4,peer.livePhaseStep==4,
              row.livePhaseRole==1,peer.livePhaseRole==2,let session=report.sessionUS,
              session==UInt64(exactly:row.livePhaseSessionUS),peer.livePhaseSessionUS==row.livePhaseSessionUS
        else {return nil}
        return result
    }
    private var status:String {
        if let final=detector?.recheck?.round {
            return L("Internal timing · {0} ps",String(format:"%+.2f",final.difference.phasePS))
        }
        if let ps=rx.measuredPhase(console) {return L("Residual · {0} ps",String(format:"%+.2f",ps))}
        switch row.livePhaseStep {
        case 0:return L("No active phase adjustment")
        case 1:return L("Factory zero set")
        case 2:
            if let report=rx.pilotReport,let peer,report.listener==peer.id,report.source==row.id,
               report.sessionUS==UInt64(exactly:row.livePhaseSessionUS),peer.livePhaseSessionUS==row.livePhaseSessionUS,
               peer.livePhaseStep==2,report.stability.count==2,report.stability.last?.constant==true {
                return L("Backplane check · +100 ps held")
            }
            return L("Pilot applied · return to zero")
        case 3,6:return L("Correction pending verification")
        default:return L("Phase setting held · no current evidence")
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            Text(L("Shared clock calibration")).font(.headline)
            Text(verbatim:source+"  →  "+target).font(mono(12,.semibold))
            Text(verbatim:"PXI_Clk10 · 2.5 GS/s · "+String(rx.io.bandwidth)+" MHz")
                .font(.caption).foregroundStyle(DeskColor.muted)
            Text(verbatim:status).font(.body.bold()).foregroundStyle(
                rx.measuredPhase(console) == nil && detector==nil ? DeskColor.amber:DeskColor.accent)
            if rx.pendingNormal {
                Text(L("Normal starts after verification. Stop cancels both steps."))
                    .font(.caption).foregroundStyle(DeskColor.accent).fixedSize(horizontal:false,vertical:true)
            }
            if let note=rx.pilotMessage,rx.pilotReport?.detector?.held != true || detector != nil {
                Text(verbatim:note).font(.caption).fixedSize(horizontal:false,vertical:true)
            }
            if let d=detector,let first=d.rounds.first,let post=d.recheck,let fit=d.fit {
                Text(L("Initial {0} ps · final {1} ps",String(format:"%+.2f",first.difference.phasePS),
                       String(format:"%+.2f",post.round.difference.phasePS))).font(.caption.monospacedDigit())
                Text(L("Drift across 128 triggers · {0} ps",String(format:"%+.2f",post.driftPS)))
                    .font(.caption.monospacedDigit())
                if let hold=d.hold {
                    Text(L("Both stopped · {0} s · {1} REF ticks apart",
                           String(format:"%.3f",Double(hold.idleUS)/1e6),String(hold.referenceTicks)))
                        .font(.caption.monospacedDigit())
                }
                Text(L("Pilot response {0} ps · adjustment {1} ps",String(format:"%+.1f",fit.relativeChange.phasePS),
                       String(format:"%+.2f",Double(fit.commandFS)*0.001))).font(.caption.monospacedDigit())
                if let fine=d.refinement {
                    Text(L("Fine adjustment {0} ps",String(format:"%+.2f",Double(fine.commandFS)*0.001)))
                        .font(.caption.monospacedDigit())
                }
                Text(L("Backplane only. Analog input and probe delays are not measured."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else if rx.pilotReport?.detector==nil && rx.pilotReport?.stability.isEmpty==false {
                Text(L("Digital reference check only. ADC phase remains unverified."))
                    .font(.caption).foregroundStyle(DeskColor.amber)
            }
            if let report=rx.pilotReport,rx.measuredPhase(console) != nil,let fit=report.fit {
                Text(L("Pilot response {0} ps · adjustment {1} ps",String(format:"%+.1f",fit.responsePS),
                       String(format:"%+.2f",Double(fit.commandFS)*0.001))).font(.caption.monospacedDigit())
            }
            Divider()
            if let peer,peer.supportsLivePilot {
                if row.livePhaseStep==0 && peer.livePhaseStep==0 {
                    Text(L("First disconnect both modules. Reserve PXI_Trig0 for this pair."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                    if row.supportsClockDetector && peer.supportsClockDetector && row.front==peer.front {
                        holdChoice
                        alignAndRun
                        action(.detector,L("Align internal clocks…"),"align",
                            L("Disconnect all external cables from {0} and {1}. Reserve PXI_Trig0. The driver measures a common clock pulse, adjusts only the receiving phase, then checks 128 shared triggers. The setting is volatile. BNC inputs are not calibrated.",source,target))
                        Text(L("Backplane only. Analog input and probe delays are not measured."))
                            .font(.caption).foregroundStyle(DeskColor.muted)
                        Divider()
                        Text(L("Same-point probe test")).font(.subheadline.bold())
                    }
                    action(.prepare,L("1. Set factory zero…"),"prepare",
                           L("Disconnect every external cable from {0} and {1}. Four internal steps will test the shared line before both volatile phase controls are centered.",source,target))
                } else if row.livePhaseStep==1 && peer.livePhaseStep==1 && row.livePhaseRole==1 && canHome {
                    Text(L("Internal trigger test only. No cables or probes."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                    action(.stability,L("Stabilize PXI_Trig0…"),"stability",
                           L("Disconnect all external cables from {0} and {1}. Verify 128 events. If the digital reference moves between adjacent ticks, try +100 ps on {1} and verify 128 more. Restore zero if the split persists. ADC phase is not measured.",source,target))
                    Divider()
                    Text(verbatim:source+" CH 0  →  "+target+" CH 1").font(mono(12,.semibold))
                    Text(L("Use two 10× probes on one low-voltage test point with a common ground. Keep all other inputs open."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                    if row.front?.bandMHz==20 {
                        action(.board,L("2. Measure with CLK OUT…"),"clockOut",
                            L("Connect both 10× probes to the same {0} CLK OUT point and ground. Connect the probes to {0} CH 0 and {1} CH 1. Never connect CLK OUT directly to CLK IN or a 50 Ω load. The output turns on during capture. Keep the probes still.",source,target))
                    }
                    if row.supportsStepPilot && peer.supportsStepPilot {
                        action(.weak,L("2. Use a common 100 MHz signal…"),"external",
                            L("Leave {0} CH 1 and {1} CH 0 disconnected. Probe the same grounded 100 MHz signal on {0} CH 0 and {1} CH 1 with 10× probes. Internal steps on {0} CH 1 trigger both modules. CLK OUT and PFI outputs stay off.",source,target))
                    } else {
                        action(.external,L("2. Use a common 100 MHz signal…"),"external",
                            L("Place {0} CH 0 and {1} CH 1 on the same grounded 100 MHz reference using 10× probes. The signal must cross 0 mV. No clock output will be enabled.",source,target))
                    }
                    Text(L("Each step uses 4 pairs from CLK OUT or 128 from the external reference. Only the receiving clock is adjusted."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                } else if !canHome && row.livePhaseStep != 0 {
                    Text(L("Select the original source and receiving module or restore this module separately."))
                        .font(.caption).foregroundStyle(DeskColor.amber)
                } else if !canHome {
                    Text(L("Restore the other module before starting a new pair.")).font(.caption)
                }
                if canHome {
                    action(.home,L("Return both clocks to zero…"),"home",
                        L("Clear the volatile phase adjustment on {0} and {1}. Factory calibration data is unchanged.",source,target))
                }
            }
            if row.livePhaseStep>0 && !canHome {
                Button(L("Restore this module only…")) {
                    request=Request(mode:.home,peer:nil,title:L("Return to factory phase"),
                                   details:L("Only {0} will return to its factory phase. Any earlier pair measurement is invalid.",source))
                }
                .disabled(rx.running || console.reserved.contains(rx.id))
                .accessibilityIdentifier("desk.liveRef.phase.local")
            }
            if rx.measuredPhase(console) != nil {
                Text(L("The residual includes both probes and front ends. It is modulo 400 ps. Recheck after any wiring or configuration change."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
        }.fixedSize(horizontal:false,vertical:true)
        .disabled(rx.running)
        .alert(item:$request) {q in
            Alert(title:Text(verbatim:q.title),message:Text(verbatim:q.details),
                  primaryButton:.default(Text(L("Continue"))) {
                    if let peer=q.peer {rx.pilot(console,q.mode,expected:peer,thenNormal:q.normal,pause:q.pause)}
                    else {rx.restoreLocalPhase(console)}
                  },secondaryButton:.cancel())
        }
    }
}

struct HardwareTriggerSource:Hashable {
    let card:FleetBinding
    let connector:Int

    var label:String {
        let input=["CH 0","CH 1","TRIG · BNC","PFI 0","PFI 1","PFI 0 · TDC"][connector]
        return card.label+" · "+input
    }

    @MainActor static func choices(_ cards:[DeskLiveReceiver],console:DeskFleetConsole,
                                   current:DeskLiveReceiver)->[Self] {
        var local=[Self](),external=[Self]()
        for target in cards {
            let row=console.rows.first {$0.id==target.id}
            if target.id != current.id && (row==nil || console.liveSources[target.id] != nil) {continue}
            for connector in 0...5 {
                let source=Self(card:target.id,connector:connector)
                let selected=target === current && connector==target.connector
                if !selected && connector==5 && row?.supportsLiveIO2 != true {continue}
                if let one=target.io.oneChannel,connector != one.input {continue}
                if connector<2 {local.append(source)} else {external.append(source)}
            }
        }
        return local+external
    }

    @MainActor func select(in cards:[DeskLiveReceiver],console:DeskFleetConsole,
                           current:DeskLiveReceiver)->FleetBinding? {
        guard !current.running,enabled(console),
              let target=cards.first(where:{$0.id==card}),!target.running,
              Self.choices(cards,console:console,current:current).contains(self) else {return nil}
        target.selectConnector(connector)
        return card
    }

    @MainActor func enabled(_ console:DeskFleetConsole)->Bool {
        // Selecting a connector edits only the draft for this exact
        // service. A background read cannot arm it or replace its binding.
        !console.showingScan && !console.reserved.contains(card) &&
        console.rows.contains {$0.id==card && $0.state != .unavailable && $0.state != .fault && $0.adcCheckNotice==nil}
    }
}

struct DeskLiveRefDetails:View {
    @ObservedObject var rx:DeskLiveReceiver
    @ObservedObject var console:DeskFleetConsole
    let owner:DeskModel?
    @ObservedObject var language:DeskLanguage
    let modules:AnyView?
    let sourceCards:[DeskLiveReceiver]
    let selectCard:(FleetBinding)->Void
    let scope:DeskScopeGroup?
    let controlsEnabled:Bool
    let softwareTrigger:(()->Void)?
    @StateObject private var analysis=DeskModel(keepsRecentFrames:false)
    @State private var frozen=false
    @State private var displayed:UUID?
    private var canvasReady:Bool {analysis.serial>1}
    private var showsCanvas:Bool {canvasReady}

    init(rx:DeskLiveReceiver,console:DeskFleetConsole,
         owner:DeskModel?=nil,language:DeskLanguage?=nil,modules:AnyView?=nil,
         sourceCards:[DeskLiveReceiver]?=nil,selectCard:@escaping (FleetBinding)->Void={_ in},
         scope:DeskScopeGroup?=nil,controlsEnabled:Bool=true,
         softwareTrigger:(()->Void)?=nil) {
        self.rx=rx
        self.console=console
        self.owner=owner
        self.language=language ?? DeskLanguage()
        self.modules=modules
        self.sourceCards=sourceCards ?? [rx]
        self.selectCard=selectCard
        self.scope=scope
        self.controlsEnabled=controlsEnabled
        self.softwareTrigger=softwareTrigger
    }
    @State private var hardwarePane:DeskLiveReceiver.Pane?
    @State private var confirmingAlignment=false
    @State private var exactRequest:LiveRefSettings?
    @State private var pairedScene:ScopeScene?
    private var reader:FleetBinding? {scope?.analysisInput(console.selected)?.card}
    private var wantsListener:Bool {reader != nil && reader==rx.listenerID}
    private var shared:Bool {scope != nil && scope?.mode(console.selected) != .independent}
    private var followListener:Bool {shared && wantsListener && rx.groupListener != nil}
    @State private var confirmingSelfCal=false
    @State private var confirmingBalance=false
    private var row:FleetDevice? {console.rows.first {$0.id==rx.id}}
    private var canStart:Bool {
        row?.liveRefAvailable==true && row?.front==rx.io.frontPreset && !console.reserved.contains(rx.id) &&
            !rx.running && rx.settings.choice != nil && rx.canShare(console)
    }
    private var blocked:String? {
        if rx.running {return nil}
        guard let row else {return L("Driver service disconnected.")}
        if rx.io.oneChannel != nil && (shared || !rx.acceptsRecords(rx.settings,on:row)) {
            return L("5 GS/s requires an independent module with a local edge trigger and no panel outputs.")
        }
        if rx.io.oneChannel==nil && rx.groupSelection.grouped && !row.recordGroups && !rx.routedLoad(on:row) {return L("Update the driver to use long edge pairs and shared triggers.")}
        if rx.io.oneChannel==nil && rx.fullSlot && !row.recordDepths && !rx.routedLoad(on:row) {return L("All record lengths require the 2 GiB multi-record driver.")}
        if console.reserved.contains(rx.id) {return L("{0} is busy.",rx.id.label)}
        if row.liveRefAvailable {
            if rx.listenerID != nil {
                guard rx.busPlan != nil else {
                    return L("Choose CH 0, CH 1 or TRIG. Turn off PFI and CLK OUT to share a trigger.")
                }
                if !rx.canShare(console) {return L("Both modules must be idle and locked to PXI_Clk10 with matching inputs. Check the selected services.")}
            }
            return nil
        }
        if row.state == .fault || row.state == .unavailable {return row.detail}
        if row.routeCapacity==0 {return L("This module needs the Live hardware trigger driver.")}
        if row.state == .ready && row.front?.field==PXIeRollingFront {
            return L("This binding cannot rearm. Check the driver and module state in Acquisition groups.")
        }
        return L("In Acquisition groups, prepare both inputs at 1 Vpp, DC, 1 MΩ with the same 20, 175 or 300 MHz filter.")
    }
    @ViewBuilder private var recordingMenus:some View {
        if let owner {
            DeskImportMenu(desk:owner).disabled(rx.running || rx.openingRecords)
            recordMenu
        }
    }
    private var runActions:some View {
        ZStack(alignment:.trailing) {
            if scope==nil && rx.running {idleActions.disabled(true).hidden().accessibilityHidden(true)}
            actions.disabled(!controlsEnabled)
        }.frame(minWidth:owner?.liveRunWidth ?? 0,alignment:.trailing)
    }
    private var toolbarActions:some View {
        HStack(spacing:10) {
            recordingMenus
            Button {rx.showsHistory=true} label:{
                Label(L("History"),systemImage:"waveform").labelStyle(ToolbarLabelStyle())
            }.help(L("Show the whole record")).accessibilityIdentifier("desk.liveRef.history")
            if let softwareTrigger {
                DeskTriggerModePicker(hardware:true) {
                    owner?.triggerPlot=analysis.plot
                    owner?.triggerTab=analysis.inspector
                    softwareTrigger()
                }
            }
            runActions
        }
            .fixedSize(horizontal:true,vertical:false)
            .frame(minWidth:owner?.liveActionsWidth ?? 0,alignment:.trailing)
    }

    // Memory for this many records of the selected length, below the buffer.
    private var recordCounts:[Int] {
        [2,3,4,5,8,10,16,20,32,50,64,100,128,200,256,500,512,1000,1024,2000,5000].filter {$0<rx.bufferCapacity && $0%rx.settings.segments==0}
    }
    private var groupLimitReady:Bool {
        guard let scope else {return true}
        return scope.armers(console.selected).count==1 && scope.reason(console)==nil
    }
    private var writers:[DeskLiveReceiver] {scope?.armers(console.selected) ?? [rx]}
    private var writing:Bool {writers.contains {$0.recordingID != nil}}
    private var canWrite:Bool {
        let cards=writers
        guard controlsEnabled,!cards.isEmpty,cards.allSatisfy({
            !$0.openingRecords && !$0.savingRecords && !$0.stopping && $0.recordingID==nil
        }) else {return false}
        if cards.contains(where:{$0.running}) {
            return cards.allSatisfy {$0.running && !$0.single && $0.runningClock==nil && $0.bufferPolicy == .circular}
        }
        if let scope {return scope.reason(console)==nil}
        return recordReady
    }
    private var durationOK:Bool {!rx.timedCapture || (0.001...86400).contains(rx.captureSeconds)}
    private func toggleWriting() {
        let cards=writers
        if writing {cards.forEach {$0.stopWriting()};return}
        let active=cards.first?.running
        guard canWrite,durationOK,
              let root=chooseLiveFolder(L("Choose a folder for these records.")),
              cards.elementsEqual(writers,by:{$0 === $1}),active==cards.first?.running,canWrite,durationOK else {return}
        if active==false {
            for card in cards {card.bufferPolicy = .circular}
            if let scope {
                guard scope.start(console,once:false) else {return}
            } else {rx.start(console,once:false)}
        }
        for card in cards {card.startWriting(to:root,seconds:rx.timedCapture ? rx.captureSeconds:0)}
    }
    private var hardwareRecordingControls:some View {
        VStack(alignment:.leading,spacing:8) {
            Text(L("Record Live")).font(.headline)
            Picker(L("Record Live"),selection:$rx.timedCapture) {
                Text(L("Timed")).tag(true)
                Text(L("Continuous")).tag(false)
            }.labelsHidden().pickerStyle(.segmented).disabled(writing)
            if rx.timedCapture {
                HStack {
                    Text(L("Recording length"))
                    TextField("",value:$rx.captureSeconds,format:.number).multilineTextAlignment(.trailing)
                    Text("s")
                }.disabled(writing)
                if !durationOK {Text("0.001 – 86400 s").foregroundStyle(DeskColor.amber)}
            } else {Text(L("Until stopped"))}
            let finishing=writing && !writers.contains {$0.recordingID != nil && !$0.finalizing}
            Button(finishing ? L("Saving…"):writing ? L("Stop recording"):L("Start recording")) {toggleWriting()}
                .disabled(finishing || (!writing && (!canWrite || !durationOK)))
                .accessibilityIdentifier("desk.liveRef.record.start")
            if !writing,let saved=rx.savedRecords {
                Button(saved.lastPathComponent) {NSWorkspace.shared.activateFileViewerSelecting([saved])}
                    .lineLimit(1).truncationMode(.middle)
            }
        }
    }
    private var recordMenu:some View {
        Menu {
            if writing {
                Button(L("Stop recording")) {toggleWriting()}
            } else {
                Menu(L("Timed recording")) {
                    ForEach([0.1,0.5,1.0,2.0,5.0,10.0,30.0,60.0,300.0],id:\.self) {seconds in
                        Button(compact(seconds,"s")) {
                            rx.timedCapture=true
                            rx.captureSeconds=seconds
                            toggleWriting()
                        }
                    }
                }.disabled(!canWrite)
                Button(L("Continuous recording…")) {
                    rx.timedCapture=false
                    toggleWriting()
                }.disabled(!canWrite)
            }
            Divider()
            Menu(L("Record by trigger count")) {
                Text(L("Keep every record, then stop."))
                Divider()
                ForEach(recordCounts,id:\.self) {n in
                    Button(L("{0} records",n)+" · "+DeskStreamPlan.storage(n*rx.points*4)) {
                        if let scope {scope.start(console,once:false,limit:n)}
                        else if recordReady {rx.start(console,once:false,limit:n)}
                    }
                }
            }.disabled(!groupLimitReady || rx.running || recordCounts.isEmpty || (rx.listenerID != nil && !rx.groupSelection.grouped) || !recordReady || !controlsEnabled)
            Divider()
            if !rx.windowed {
                Button(L("Save this record as CSV…")) {rx.save()}.disabled(!rx.canExport)
            }
            Button(L("Save all {0} records…",rx.history.frames.count)) {
                if let folder=chooseLiveFolder(L("Choose a folder for these records.")) {rx.saveRecords(in:folder)}
            }.disabled(!rx.canSaveRecords)
        } label:{
            Label(writing ? L("Stop recording"):L("Record Live"),systemImage:writing ? "stop.circle":"record.circle").labelStyle(ToolbarLabelStyle())
        } primaryAction:{toggleWriting()}
        .help(writing ? L("Stop recording"):L("Record Live")).fixedSize().accessibilityIdentifier("desk.liveRef.record")
    }
    @ViewBuilder private var navigation:some View {
        if let owner {
            DeskNavigation(desk:owner,hardware:{owner.openLiveSettings()},
                live:{rx.showsHistory=false;analysis.showAcquisition()},navigationLocked:console.usingHardware || !controlsEnabled,
                hardwareOptions:AnyView(hardwareMenu))
        }
    }

    // Time each record separately, even when the FPGA rearms without a pause.
    private struct ProgressID:Equatable {
        let run:ObjectIdentifier
        let received:Int
    }
    @State private var visibleProgress:ProgressID?
    private var pendingProgress:ProgressID? {
        guard let stop=rx.stop,rx.fullSlot,rx.checkingArchive==nil else {return nil}
        return ProgressID(run:ObjectIdentifier(stop),received:rx.history.hits)
    }
    private var recordProgress:AnyView? {
        guard let step=rx.recordProgress,pendingProgress==visibleProgress else {return nil}
        return AnyView(DeskRecordProgress(step:step,settings:rx.settings,stopping:rx.stopping,compact:true).font(.system(size:12)))
    }

    private var hardwareAxes:HardwareTriggerAxes {
        let frame=analysis.frame
        let card=rx.id.port==2 ? "A":rx.id.port==3 ? "B":rx.id.label
        let joint=ScopeFrame.jointStreamDivisor(for:frame.channels) != nil
        let inputs=joint ? frame.channels.filter {$0.hasPrefix(card)} : frame.channels
        let local=rx.io.source == .local
        let matches=joint || frame.metadata.details["card"]==card
        let selected=frame.metadata.details["sampledInput"].flatMap(Int.init)
        let index=selected==nil ? rx.input:(selected==rx.input ? 0:-1)
        let channel=local && matches && frame.unit==ScopeFrame.estimatedMV && inputs.indices.contains(index)
            ? inputs[index]:nil
        let editable=controlsEnabled && row?.adcCheckNotice==nil && rx.canAdjustAxes
        return HardwareTriggerAxes(channel:channel,steps:rx.steps,limits:rx.levelRange,
            position:rx.recordPosition,place:rx.triggerPlace,
            setSteps:editable && channel != nil ? {rx.adjustAxes(steps:$0)}:nil,
            setPosition:editable && positionAdjustable ? {rx.adjustAxes(position:$0)}:nil,
            editing:{[weak rx,weak analysis] on in
                analysis?.draggingHardwareAxis=on
                rx?.editAxes(on)
            },levelText:{[weak analysis] mv in
                guard let analysis,let channel else {return compact(mv,"mV")}
                return analysis.amplitude(mv,channel)
            })
    }

    /// The canvas row shows one record and the part of it to analyze.
    @ViewBuilder private var canvasMenus:some View {
        let showWindow = !frozen && rx.busHistory==nil
        if showWindow || rx.history.frames.count>1 {
            HStack(spacing:9) {
                DeskDivider(vertical:true).frame(height:13)
                if scope==nil || rx.replayingRecords,let pair=rx.matchedGroup {
                    Picker(L("Analysis module"),selection:$rx.showListener) {
                        Text(verbatim:pair.source.settings.id.label).tag(false)
                        Text(verbatim:pair.listener.settings.id.label).tag(true)
                    }.labelsHidden().pickerStyle(.segmented).fixedSize()
                        .accessibilityIdentifier("desk.liveRef.groupDisplay")
                }
                if showWindow {DeskRecordWindowMenu(rx:rx)}
                recordSelector
            }
        }
    }
    @ViewBuilder private var recordSelector:some View {
        if rx.history.frames.count>1 {DeskRecordSelector(rx:rx)}
    }

    var body:some View {
        // One container for all pages. The canvas follows the records and
        // keeps its zoom while another page is open.
        ZStack {
            if rx.showsHistory {
                DeskRecordHistory(rx:rx,navigation:AnyView(navigation),
                                  recordMenu:AnyView(recordingMenus),
                                  actions:AnyView(runActions),progress:recordProgress,
                                  onBack:{rx.showsHistory=false})
            } else {canvasPage}
        }
        .onAppear {
            if let plot=owner?.triggerPlot,analysis.canSelectPlot(plot) {analysis.plot=plot}
            analysis.inspector=owner?.triggerTab ?? 1
            if scope != nil,!rx.replayingRecords {rx.showListener=followListener}
            rx.showsHistory=false
            let receiver=rx
            analysis.showTriggerWindow={[weak receiver] in receiver?.window.start=nil}
            syncRate()
        }
        .task(id:pendingProgress) {
            visibleProgress=nil
            guard let pending=pendingProgress else {return}
            do {try await Task.sleep(nanoseconds:300_000_000)} catch {return}
            if pending==pendingProgress {visibleProgress=pending}
        }
        .sheet(item:$hardwarePane) { pane in hardwarePanel(pane) }
        .onChange(of:rateAvailable) {_ in syncRate()}
        .onChange(of:owner?.liveRate) {_ in syncRate()}
        .onChange(of:rx.fullSlot) {_ in syncRate()}
        .preference(key:DeskScopeEditing.self,value:rx.showsHistory)
        .onChange(of:analysis.plot) {owner?.triggerPlot=$0}
        .onChange(of:analysis.inspector) {owner?.triggerTab=$0}
        .onChange(of:followListener) {if scope != nil,!rx.replayingRecords {rx.showListener=$0}}
        .onChange(of:rx.timeAxis) {_ in
            if shared,rx.windowed || displayed==rx.presentation?.revision {pairedScene=matchingScene()}
        }
        .onChange(of:rx.windowed) {_ in frozen=canvasReady}
        .onChange(of:rx.window) {_ in if rx.windowed {analysis.returnToDeep()}}
        .task(id:rx.windowed) {await followFrames()}
        .task(id:analysis.key) {
            if analysis.serial>1 && analysis.current==nil {await analysis.refreshForView()}
        }
    }

    private func matchingScene()->ScopeScene? {
        guard shared,let scope else {return nil}
        return scope.scene(console.selected,presented:!rx.windowed)
    }
    private var liveLink:ScopeLiveLink? {
        guard let scope,!rx.replayingRecords else {return nil}
        return ScopeLiveLink(scope:scope,console:console,rolling:false,running:scope.busy(console.selected),
            held:rx.held,spanMV:rx.busHistory != nil && rx.span>0 ? Double(rx.span):nil,
            scene:{shared ? pairedScene:scope.scene(console.selected)})
    }
    private var canvasPage:some View {
        DeskLiveStage(analysis:analysis,language:language,navigation:AnyView(navigation),
            actions:AnyView(toolbarActions),link:liveLink,
            receiving:rx.running && !frozen && !rx.held,hardwareAxes:hardwareAxes,
            analysisMenu:AnyView(canvasMenus),sampleRateMenu:rateAvailable || rx.io.oneChannel != nil ? AnyView(triggerRateMenu):nil,
            progress:recordProgress,controls:AnyView(acquisition.disabled(!controlsEnabled)),
            hardwareControls:AnyView(triggerSettings.disabled(!controlsEnabled)),
            waitingControls:AnyView(previewSummary))
    }

    private func accepts(_ frame:LiveRefFrame)->Bool {
        guard scope != nil,!rx.replayingRecords else {return true}
        guard frame.settings.id==reader else {return false}
        if !shared {return frame.settings.io.bus==nil && rx.busHistory==nil && rx.groupListener==nil}
        return frame.settings.io.bus==(wantsListener ? .listener:.source) &&
               (rx.busHistory != nil || rx.groupListener != nil)
    }
    private var previewSummary:some View {
        DeskSection(L("Display"), "waveform") {
            if let bus=rx.busHistory {
                Text(verbatim:bus.plan.source.id.label+" → PXI_Trig0 → "+bus.plan.listener.id.label)
                    .font(mono(11))
            } else if rx.preview==nil {
                DeskHint(rx.recordProgress?.stage.caption ??
                         (rx.running ? L("Waiting for a hardware edge"):L("No trigger records yet")))
            }
            LabeledContent(L("Vertical span"),value:rx.span>0 ? "\(rx.span) mV":L("Auto"))
        }
    }

    // Serialize conversions. A fast rearm may supersede a preview, but never
    // cancels the frame already being analyzed or queues an unbounded backlog.
    @MainActor private func followFrames() async {
        do {
            if scope==nil,!canvasReady,!rx.windowed,rx.preview==nil,let recording=owner?.liveRecording,!recording.replay,recording.groups>0 {
                let source=DeskFeed.saved(recording,recording.groups-1)
                analysis.prepareHistory(source,wiring:owner?.devices.liveConnections)
                frozen=try await analysis.updateFeed(source,samples:min(65536,recording.groups*recording.memory.samplesPerGroup),estimate:true,after:nil) != nil
                if frozen {displayed=nil}
            }
        } catch {rx.message=error.scopeDescription}
        var prepared=false,shown:RecordWindow?
        while !Task.isCancelled {
            if analysis.draggingHardwareAxis {
                try? await Task.sleep(nanoseconds:16_000_000)
                continue
            }
            // The canvas reads an onboard record like Live history: zoom,
            // pan and the overview ask for a view, and this loads it.
            if rx.windowed {
                var loaded=false
                if let record=rx.windowedRecord,accepts(record.arm) {
                    let scene=matchingScene()
                    do {
                        loaded=try await analysis.refreshDeep(record,window:rx.window,corrected:rx.compensateADC,
                            livePosition:rx.running ? rx.recordPosition:nil)
                        if loaded {pairedScene=scene;frozen=false;displayed=nil}
                    } catch is CancellationError {return}
                    catch {rx.message=error.scopeDescription}
                }
                try? await Task.sleep(nanoseconds:loaded ? (rx.running ? 40_000_000:8_000_000):30_000_000)
                continue
            }
            let window=rx.window
            if let item=rx.presentation,item.revision != displayed || shown != window,
               let view=wantsListener && rx.busHistory != nil ? item.listener:item.source,accepts(view.frame) {
                let scene=matchingScene()
                do {
                    let clip=try await Task.detached(priority:.userInitiated) {try DeskFeed.Clip(reference:view,window:window)}.value
                    try Task.checkCancellation()
                    let source=DeskFeed.clip(clip)
                    if !prepared {analysis.prepareHistory(source);prepared=true}
                    if try await analysis.updateFeed(source,samples:clip.frame.count,estimate:true,after:nil) != nil {
                        pairedScene=scene
                        displayed=item.revision
                        shown=window
                        frozen=false
                    }
                } catch is CancellationError {return}
                catch {rx.message=error.scopeDescription}
            }
            try? await Task.sleep(nanoseconds:40_000_000)
        }
    }

    @ViewBuilder private func scopeStatus(_ scope:DeskScopeGroup,showCards:Bool)->some View {
        let plan=console.selected
        let mode=scope.mode(plan)
        if showCards && mode == .independent && plan.members.count>1 {
            ForEach(scope.cards(plan)) {card in
                DeskScopeCardStatus(rx:card,active:card.id==rx.id) {scope.select(card.id,console:console)}
            }
        } else if mode != .independent {
            if let peer=rx.listenerID {
                Label(rx.id.label+" → PXI_Trig0 → "+peer.label,systemImage:"point.3.connected.trianglepath.dotted")
                    .font(mono(12,.semibold)).foregroundStyle(DeskColor.accent)
            }
            if mode == .phase {
                let ready=scope.heldSession(console) != nil
                HStack {
                    Text(ready ? L("Internal clocks aligned"):L("Clock alignment required"))
                        .foregroundStyle(ready ? DeskColor.accent:DeskColor.amber)
                    Spacer()
                    if scope.supportsAlignment(console) {
                        Button(L("Clock setup…")) {hardwarePane = .clock}
                            .disabled(rx.running).accessibilityIdentifier("scope.clock")
                    } else {
                        Button(L("Devices…")) {scope.panel = .devices}
                            .disabled(rx.running).accessibilityIdentifier("scope.prepareClock")
                    }
                }
                Text(L("Backplane only. Analog input and probe delays are not measured."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else {
                Text(L("Shared event · sample phase unverified"))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
        }
    }

    private var acquisition:some View {
        VStack(alignment:.leading,spacing:12) {
            if let scope {scopeStatus(scope,showCards:true)} else {modules}
            triggerStatus
            issue
            triggerPointMenu
            Divider()
            hardwareRecordingControls
            Divider()
            recordBuffer.disabled(rx.running || row?.adcCheckNotice != nil)
            Text(rx.settings.splitPair ? L("Two arms per pair. Readout interrupts triggering. The record duration exceeds all holdoff settings.") :
                 rx.groupSelection.grouped && rx.dual ? L("Both edges use one hardware arm. The first record can transfer while waiting for the second edge.") :
                 rx.settings.dual ? L("The FPGA captures two edges before readout. A gap remains between pairs.") :
                 hardwareRearm ? L("The FPGA rearms itself after each edge. Records are read while it waits for the next one.") :
                           L("The FPGA waits for each edge. There is a gap while the card reads out and rearms."))
                .foregroundStyle(DeskColor.muted).font(.caption)
            if let code=rx.history.softwareRearm {
                Text(L("Hardware rearm stopped ({0}). Each edge now has its own arm, with a gap in between.",code))
                    .foregroundStyle(DeskColor.amber).font(.caption).textSelection(.enabled)
                    .fixedSize(horizontal:false,vertical:true)
            }
        }
    }

    // Both inspectors share one warning. The generic front-end setup hint
    // describes high impedance and does not apply to a loaded group.
    private var setupProblem:String? {
        if let message=rx.message {return message}
        guard let scope,!scope.busy(console.selected) else {return blocked}
        if let problem=scope.issue {return problem}
        if console.selected.members.contains(where:{$0.loadMask != nil}) {
            return scope.reason(console) ?? blocked
        }
        return blocked ?? scope.reason(console)
    }

    // A failed arm concerns both the status and the settings.
    @ViewBuilder private var issue:some View {
        if let check=row?.adcCheckNotice {
            outputWarning(check.text)
        } else if rx.balanceUnconfirmed {
            outputWarning(ADCCheckNotice.unconfirmed.text)
        } else if let text=setupProblem {
            Text(verbatim:text).foregroundStyle(DeskColor.amber).textSelection(.enabled)
                .fixedSize(horizontal:false,vertical:true)
        }
    }

    private var triggerSettings:some View {
        VStack(alignment:.leading,spacing:10) {
                if let scope {scopeStatus(scope,showCards:false)}
                triggerSourcePicker
                Divider()
                issue
                setup.disabled(rx.running || row?.adcCheckNotice != nil)
                Divider()
                Text(L("Display")).fontWeight(.semibold)
                display
                if rx.preview != nil || !rx.history.frames.isEmpty {
                    Divider()
                    readings
                }
                Divider()
                if let notice=row?.outputNotice {
                    outputWarning(notice.state == .inUse ?
                        L("{0} in use. Keep wiring in place.",notice.names):
                        L("Release of {0} unconfirmed. Check hardware before rewiring.",notice.names))
                } else if rx.outputUncertain {
                    outputWarning(L("Panel output release could not be verified. Check the module before rewiring."))
                } else if rx.pilotMode?.output==true {
                    Label(L("CLK OUT in use. Keep wiring in place."),systemImage:"bolt.fill")
                        .font(.caption.bold()).foregroundStyle(DeskColor.amber).padding(.top,8)
                } else if !rx.fullSlot && rx.io.drives {
                    Text(verbatim:[rx.io.event == .off ? nil:"PFI \(rx.io.pin) · "+eventName(rx.io.event),
                                   rx.io.clockOut ? "CLK OUT":nil].compactMap{$0}.joined(separator:"  •  "))
                        .font(.caption.bold()).foregroundStyle(DeskColor.amber).padding(.top,8)
                }
        }
    }

    /// One acquisition for both policies. Only the end differs.
    @ViewBuilder private var recordBuffer:some View {
        HStack {
            Text(L("Multi-record acquisition")).fontWeight(.semibold)
            Spacer(minLength:0)
            Text(L("Holds {0}",rx.bufferCapacity)).font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                .help(L("Records that fit into the buffer with the selected number of points."))
        }
        Picker(L("When the buffer is full"),selection:$rx.bufferPolicy) {
            Text(L("Circular Buffer")).tag(RecordRing.Policy.circular)
            Text(L("Stop When Full")).tag(RecordRing.Policy.fill)
        }
        .pickerStyle(.segmented).labelsHidden()
        .help(L("When the buffer is full"))
        .accessibilityIdentifier("desk.liveRef.bufferPolicy")
        Text(fills ? L("Stops by itself when the buffer is full. Every captured record is kept."):
                     L("Runs until you stop it. When the buffer is full, the oldest record is overwritten."))
            .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
    }

    // Device capabilities affect menu actions only, never the trigger layout.
    private var panes:[DeskLiveReceiver.Pane] {
        guard rx.io.oneChannel==nil,!rx.fullSlot,let device=row,!device.passiveTrigger else {return []}
        var items:[DeskLiveReceiver.Pane]=[.outputs]
        if row?.supportsClockCheck==true || rx.checkingClock || rx.runningClock != nil ||
            (row?.supportsLivePilot==true && (rx.listenerID != nil || row?.livePhaseStep != 0)) || rx.pilotMode != nil {
            items.append(.clock)
        }
        if device.supportsInternalCal || device.supportsADCBalance || (rx.io.bandMHz==nil && rx.io.analogCorrection) || rx.balanceStep != nil ||
            rx.boardStep != nil || rx.calibrationStep != nil || rx.checkingTemperature {
            items.append(.calibration)
        }
        return items
    }
    @ViewBuilder private var hardwareMenu:some View {
        ForEach(panes) { item in
            Button(item.title+"…") {hardwarePane=item}
                .disabled(rx.running || row?.adcCheckNotice != nil || row?.liveRefAvailable != true)
                .accessibilityIdentifier("desk.liveRef.menu."+item.rawValue)
        }
    }

    func hardwarePanel(_ pane:DeskLiveReceiver.Pane)->some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(verbatim:rx.id.label+" · "+pane.title).font(.headline)
                Spacer()
                if rx.running {
                    Button(L("Stop")) {rx.halt()}.disabled(rx.stopping)
                }
                Button(L("Done")) {hardwarePane=nil}.keyboardShortcut(.cancelAction)
            }
            Divider()
            ScrollView {
                VStack(alignment:.leading,spacing:10) {
                    if let message=rx.message {outputWarning(message)}
                    if rx.balanceStep != nil {outputWarning(L("Internal ADC check · do not connect inputs"))}
                    hardwareControls(pane)
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
        }.padding(18).frame(width:420,height:480)
    }

    @ViewBuilder private func hardwareControls(_ pane:DeskLiveReceiver.Pane)->some View {
        switch pane {
        case .outputs:
            frontConnectors.disabled(rx.running || row?.adcCheckNotice != nil)
        case .clock:
            if let row,row.supportsLivePilot,(rx.listenerID != nil || row.livePhaseStep != 0 || rx.restoringPhase) {
                LivePilotPanel(rx:rx,console:console,row:row)
            } else {clockPanel}
        case .calibration:
            if row?.supportsInternalCal==true || rx.boardStep != nil || rx.checkingTemperature {selfCalibration}
            if row?.supportsADCBalance==true || rx.balanceStep != nil {balancePanel}
            if rx.io.analogCorrection && (rx.io.bandMHz==nil || row?.supportsInternalCal==true) &&
                (rx.io.oneChannel==nil || row?.supportsQuadComparator==true) {
                Divider()
                Text(L("Trigger calibration")+(rx.io.oneChannel==nil ? "":" · 5 GS/s")).font(.headline)
                alignment.disabled(rx.running || row?.adcCheckNotice != nil)
            }
        }
    }
    private func outputWarning(_ text:String)->some View {
        Label(text,systemImage:"exclamationmark.triangle.fill")
            .font(.caption.bold()).foregroundStyle(DeskColor.amber)
            .fixedSize(horizontal:false,vertical:true).padding(.horizontal,12).padding(.top,8)
            .accessibilityIdentifier("desk.liveRef.outputWarning")
    }
    @ViewBuilder private var sharing:some View {
        let candidates=rx.listenerChoices(console.rows)
        if !candidates.isEmpty || rx.listenerID != nil {
            Text(L("Shared analog trigger")).font(.headline)
            Picker(L("Receiving module"),selection:$rx.listenerID) {
                Text(L("This module only")).tag(FleetBinding?.none)
                ForEach(candidates,id:\.self) {id in
                    Text(verbatim:rx.id.label+" → "+id.label+" · PXI_Trig0").tag(Optional(id))
                }
                if let id=rx.listenerID,!candidates.contains(id) {
                    Text(L("{0} unavailable",id.label)).tag(Optional(id)).disabled(true)
                }
            }.labelsHidden().pickerStyle(.menu).accessibilityIdentifier("desk.liveRef.listener")
            if rx.listenerID != nil {
                Text(L("Reserve PXI_Trig0 for this pair. Check that no other instrument drives it."))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
            Divider()
        }
    }
    private var triggerStatus:some View {
        VStack(alignment:.leading,spacing:5) {
            HStack(spacing:6) {
                Circle().fill(rx.running ? DeskColor.accent:DeskColor.muted).frame(width:8,height:8)
                Text(rx.outputUncertain ? L("Output release unconfirmed"):
                     !rx.running && blocked != nil ? L("Unavailable"):rx.status).fontWeight(.semibold)
                Spacer(minLength:0)
                if rx.busHistory==nil && frozen {
                    Text(L("Frozen Live history · waiting for hardware capture")).foregroundStyle(DeskColor.muted)
                } else if rx.history.seconds>0 {
                    Text(verbatim:String(format:"%.2f evt/s",Double(rx.history.hits)/rx.history.seconds))
                        .help(L("Received events per second, including gaps."))
                }
            }
            HStack {
                if let stream=rx.history.stream {
                    Text(L("{0} triggers",stream.triggers))
                    recordCount
                    if stream.overwritten>0 {
                        Text(L("{0} overwritten",stream.overwritten)).foregroundStyle(DeskColor.amber)
                            .help(L("Triggers came faster than their records could be read, and the onboard buffer was reused. Fewer points or a lower trigger rate avoids this."))
                    }
                } else {
                    if rx.history.policy == .fill && !rx.single {recordCount} else {Text(L("{0} triggers",rx.history.hits))}
                    Text(L("{0} waits",rx.history.waits)).foregroundStyle(DeskColor.muted)
                }
                let discarded=rx.history.discarded
                if let peer=rx.groupListener,peer.discarded>0 {
                    Text(L("Receiver discarded {0}",peer.discarded)).foregroundStyle(DeskColor.amber)
                }
                if discarded>0 {
                    Text(L("{0} discarded at stop",discarded)).foregroundStyle(DeskColor.amber)
                }
                if rx.history.partials>0 {
                    Text(L("{0} incomplete",rx.history.partials)).foregroundStyle(DeskColor.amber)
                        .help(rx.groupSelection.grouped ? L("Wait for both edges. Stop discards incomplete groups.") :
                          L("One edge arrived before timeout or Stop. No data was read for that pair."))
                }
            }
        }
        .font(.caption.monospacedDigit()).lineLimit(1).minimumScaleFactor(0.8)
        .frame(height:36,alignment:.leading)
    }
    /// A buffer that stops by itself shows how far it is.
    private var recordCount:some View {
        let h=rx.history,filling=h.policy == .fill && !rx.single
        return Text(filling ? L("{0} of {1} records",h.hits,h.capacity):L("{0} records",h.hits))
            .foregroundStyle(h.full && !rx.single ? DeskColor.accent:DeskColor.muted)
    }
    private var hardwareRearm:Bool {
        rx.bufferCapacity>1 && (rx.io.oneChannel != nil ? row?.supportsOneRecord==true:(row?.recordRing==true || (rx.liveLoad != 0 && row?.supportsRecordLoad==true))) && RecordRing.supports(rx.settings) && rx.history.softwareRearm==nil && rx.listenerID==nil &&
            (rx.bufferPolicy == .circular || row?.recordPolicy==true || rx.io.oneChannel != nil)
    }
    private var differentTrigger:Bool {
        guard let saved=rx.windowedRecord?.arm.settings ?? rx.showing?.settings else {return false}
        return saved.io.source != rx.io.source || saved.input != rx.input || saved.rising != rx.rising || saved.steps != rx.steps ||
            saved.hysteresis != rx.hysteresis
    }
    private var triggerSourcePicker:some View {
        let choices=HardwareTriggerSource.choices(sourceCards,console:console,current:rx).filter {item in
            // In a linked group the source comparator is analog. Do not
            // offer a setting that would silently drop the receiver.
            scope==nil || rx.listenerID==nil || item.connector<3 ||
                (item.card==rx.id && item.connector==rx.connector)
        }
        let selection=Binding<HardwareTriggerSource>(get:{
            HardwareTriggerSource(card:rx.id,connector:rx.connector)
        },set:{source in
            if let card=source.select(in:sourceCards,console:console,current:rx) {
                selectCard(card)
            }
        })
        return Picker(differentTrigger ? L("Next trigger source"):L("Trigger source"),selection:selection) {
            ForEach(choices,id:\.self) {source in
                Text(verbatim:source.label).tag(source).disabled(!source.enabled(console))
            }
        }.pickerStyle(.menu).disabled(rx.running || console.showingScan)
            .accessibilityIdentifier("desk.liveRef.source")
    }

    private var setup:some View {
        VStack(alignment:.leading,spacing:10) {
            if scope==nil {sharing}
            Picker(L("Edge"),selection:$rx.rising) {
                Text(L("Rising")).tag(true)
                Text(L("Falling")).tag(false)
            }.labelsHidden().pickerStyle(.segmented)
            if rx.io.source == .pfi0Fine {
                Text(L("TTL · Fine timing on PFI 0. Both inputs are recorded. Cable delay is not subtracted."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else if rx.io.digital {
                Text(L("Digital input · TTL · 6.4 ns timestamp steps. CH 0 and CH 1 are both recorded."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else {
                triggerLevel
            }
            triggerPosition
            Text(verbatim:rx.samplingLabel+" · "+compact(rx.rateHz,"S/s")+" · "+compact(rx.recordSeconds,"s"))
                .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
            if !rx.fullSlot || rx.io.oneChannel != nil || row?.recordGroups==true || row.map({rx.routedLoad(on:$0)})==true || rx.dual {
                Picker(L("Records per group"),selection:$rx.dual) {
                    Text(L("One edge")).tag(false)
                    Text(L("Edge pair")).tag(true)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("desk.liveRef.pair")
            }
            if rx.dual {
                Picker(L("Hardware trigger holdoff"),selection:$rx.pairHoldoff) {
                    ForEach(InputHoldoff.allCases,id:\.rawValue) {value in
                        Text(verbatim:value == .off ? L("Off"):String(format:"%g ms",Double(value.us)/1000))
                            .tag(value)
                    }
                }.pickerStyle(.menu)
                    .accessibilityIdentifier("desk.liveRef.holdoff")
                    .help(L("Minimum time between the two hardware references in one pair. Does not delay the first edge."))
                Text(rx.settings.splitPair ? (rx.io.oneChannel==nil ? L("Use 268,435,168 points or fewer for an uninterrupted pair."):
                     L("Use 536,870,336 samples or fewer for an uninterrupted pair.")) :
                     rx.groupSelection.grouped ? L("Wait for both edges. Stop discards incomplete groups.") :
                     L("Two edges in 4 s. Incomplete pairs are counted and discarded."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
            if !rx.io.digital {
                Divider()
                Text(L("Advanced options")).fontWeight(.semibold)
                analogOptions
            }
        }
    }
    @ViewBuilder private var triggerLevel:some View {
        let scale=rx.io.levelScale
        if rx.io.source == .trig {
            Text(L("TRIG · 10 Vpp · DC · 1 MΩ. The external input has no trace."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
        HStack {
            Text(differentTrigger ? L("Next level"):L("Level"))
            Spacer()
            Text(verbatim:SenseChoice.text(mv:rx.settings.levelMV)+" mV").font(mono(14,.semibold))
                .foregroundStyle(rx.io.source == .local ? ScopeInput(card:rx.id,channel:rx.input).color:DeskColor.accent)
            Stepper(L("Level"),value:$rx.steps,in:rx.levelRange).labelsHidden()
        }
        Slider(value:Binding(get:{Double(rx.steps)},set:{rx.steps=Int($0.rounded())}),
               in:Double(rx.levelRange.lowerBound)...Double(rx.levelRange.upperBound),step:1)
            .accessibilityLabel(L("Level"))
        HStack {
            Text(verbatim:"−\(abs(rx.levelRange.lowerBound)*5*scale/2)")
            Spacer()
            Button("0 mV") {rx.steps=0}.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            Spacer()
            Text(verbatim:"+\(rx.levelRange.upperBound*5*scale/2)")
        }.font(mono(11)).foregroundStyle(DeskColor.muted)
    }
    private var phaseMode:Bool {scope?.mode(console.selected) == .phase}
    private var rateAvailable:Bool {
        guard owner != nil,row?.passiveRate==true,rx.io.oneChannel==nil else {return false}
        if let peer=rx.listenerID {
            guard row?.recordGroups==true,
                  console.rows.contains(where:{$0.id==peer && $0.recordGroups && $0.passiveRate}) else {return false}
        }
        return !rx.io.drives && rx.io.clockInput==nil
    }
    private func syncRate() {
        guard !rx.running,let owner,scope==nil else {return}
        let d=rateAvailable ? owner.triggerDivider:1
        if rx.io.divider != d {rx.io.divider=d}
    }
    @ViewBuilder private var triggerRateMenu:some View {
        if let scope {
            DeskHardwareRate(scope:scope,console:console,displayed:showsCanvas ? analysis.acquiredIntervalS:nil)
                .disabled(!controlsEnabled)
        } else if rx.io.oneChannel != nil {
            Text(verbatim:compact(rx.rateHz,"S/s")).font(mono())
        } else if let owner {
            let rates=LiveRefSettings.dividers(extended:false)
            let current=analysis.acquiredIntervalS
            let changed=showsCanvas && current.map {abs($0*2.5e9-Double(rx.io.divider))>0.00001} ?? false
            HStack(spacing:6) {
                if changed,let current {Text(verbatim:compact(1/current,"S/s")).font(mono())}
                Menu {
                    Text(L("Sample rate"))
                    ForEach(rates,id:\.self) {divider in
                        Button {
                            if let rate=RollingRate.allCases.first(where:{$0.divisor==divider}) {
                                owner.selectTriggerRate(rate);syncRate()
                            }
                        } label:{
                            let title=compact(2.5e9/Double(divider),"S/s",digits:5)
                            if rx.io.divider==divider {Label(title,systemImage:"checkmark")}
                            else {Text(verbatim:title)}
                        }
                    }
                    Divider()
                    Button {
                        owner.selectTriggerRate(nil);syncRate()
                    } label:{
                        if rx.io.divider==1 {Label("2.5 GS/s",systemImage:"checkmark")}
                        else {Text(verbatim:"2.5 GS/s")}
                    }
                } label:{
                    Text(verbatim:(changed ? L("Next record")+" · ":"")+compact(1e9/rx.io.sampleNS,"S/s")).font(mono())
                }.menuStyle(.borderlessButton).fixedSize()
                    .help(L("Sample rate")).accessibilityIdentifier("desk.liveRef.rate")
                    .disabled(rx.running || !controlsEnabled || row?.adcCheckNotice != nil)
            }
        }
    }
    private func pointCount(_ n:Int)->String {
        L("{0} samples",n.formatted(.number.grouping(.automatic)))
    }
    @ViewBuilder private var triggerPointMenu:some View {
        // The window can hide a part of the record. Show its full length.
        let displayedCount = !showsCanvas ? rx.settings.samples:frozen ?
            analysis.frame.metadata.details["onboardSamplesPerInput"].flatMap(Int.init)
            ?? analysis.historyTrace?.span ?? analysis.frame.count:rx.recordShape.points
        Group {
            if scope==nil {
                DeskPointPicker(count:Binding(get:{rx.points},set:{rx.selectPoints($0)}),
                    choices:rx.pointChoices(console,phase:false),dual:rx.dual,density:rx.settings.density)
                    .disabled(rx.running || !controlsEnabled || row?.adcCheckNotice != nil)
            }
            if displayedCount != rx.settings.samples {
                VStack(spacing:3) {
                    LabeledContent(L("Display"),value:pointCount(displayedCount))
                    LabeledContent(L("Next record"),value:pointCount(rx.settings.samples))
                }.font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
            }
        }
    }
    private var positionAdjustable:Bool {rx.freePosition || !rx.fullSlot}
    /// The same control as for the software trigger, at every depth.
    @ViewBuilder private var triggerPosition:some View {
        HStack {
            Text(L("Trigger position"))
            Spacer()
            Button(String(format:"%.1f%%",Double(rx.recordPosition)/10)) {rx.adjustAxes(position:500)}
                .help(L("Center the trigger"))
                .accessibilityIdentifier("desk.liveRef.center")
        }
        if positionAdjustable {
            Slider(value:Binding(get:{Double(rx.recordPosition)/1000},set:{rx.adjustAxes(position:Int(($0*1000).rounded()))}),in:0...1)
                .accessibilityLabel(L("Trigger position"))
                .accessibilityIdentifier("desk.liveRef.position")
        }
        let s=rx.nextRecord,points=s.samples,before=s.sampleBefore
        Text(L("Before {0} · After {1}",compact(Double(before)*s.io.sampleNS*1e-9,"s"),
               compact(Double(points-before)*s.io.sampleNS*1e-9,"s")))
            .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
            .help(rx.fullSlot ? L("Long records retain at least 4,096 points on each side. The length excludes guard samples."):"")
    }
    @ViewBuilder private var analogOptions:some View {
        Picker(L("Trigger filter"),selection:$rx.io.reject) {
            Text(L("Off")).tag(LiveRefIO.Reject.off)
            Text(L("HF reject")).tag(LiveRefIO.Reject.high)
            Text(L("LF reject")).tag(LiveRefIO.Reject.low)
        }.pickerStyle(.menu).accessibilityIdentifier("desk.liveRef.filter").disabled(rx.io.oneChannel != nil)
        if rx.io.reject != .off {
            Text(L("150 kHz nominal. Only the trigger path is filtered."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
        width
    }
    private func eventName(_ event:LiveRefIO.Event)->String {
        switch event {
        case .off:return L("Off")
        case .advanceReady:return L("Ready for advance")
        case .startReady:return L("Ready for start")
        case .started:return L("Acquisition started")
        case .done:return L("Acquisition complete")
        case .endRecord:return L("End of record")
        case .armReady:return L("Ready for reference arm")
        case .referenceReady:return L("Ready for reference")
        case .running:return L("Acquisition running")
        case .active:return L("Acquisition active")
        case .reference:return L("Reference trigger detected")
        }
    }
    @ViewBuilder private var frontConnectors:some View {
        Text(L("Front panel outputs")).font(.headline)
        Picker(L("PFI event"),selection:Binding(get:{rx.io.event},set:rx.setEvent)) {
            ForEach(LiveRefIO.Event.allCases,id:\.rawValue) {e in
                if (e.rawValue<=7 || row?.supportsLiveIO2==true) && !(e == .reference && rx.io.coarse) {
                    Text(verbatim:eventName(e)).tag(e)
                }
            }
        }.accessibilityIdentifier("desk.liveRef.event")
        if rx.io.event != .off {
            Picker(L("Output pin"),selection:$rx.io.pin) {
                Text(verbatim:"PFI 0").tag(UInt32(0))
                Text(verbatim:"PFI 1").tag(UInt32(1))
            }.pickerStyle(.segmented).disabled(rx.io.digital)
        }
        Toggle(L("CLK OUT · reference"),isOn:$rx.io.clockOut)
            .accessibilityIdentifier("desk.liveRef.clockOut")
        if rx.io.drives {
            Text(L("Enabled for each arm. Connect only to a compatible input. Stop before changing cables."))
                .foregroundStyle(DeskColor.amber).font(.caption)
        }
    }
    private func clockVerdict(_ c:ClockCheck)->String {
        switch c.result {
        case .verified:
            return L("ADC clock · {0} MHz",String(format:"%.3f",Double(c.adcHz ?? 0)/1e6))
        case .noLock:return L("No reference lock")
        case .noSignal:return L("No sample clock detected")
        case .unstable:return L("Unstable sample clock")
        case .wrongRate:return L("Unexpected sample rate")
        case .resetTimeout:return L("No clock reset acknowledgement")
        case .armDrift:return L("CLK IN changed during ADC alignment. Not armed. PXI_Clk10 restored.")
        }
    }
    @ViewBuilder private var clockPanel:some View {
        VStack(alignment:.leading,spacing:4) {
            Text(L("Clock input check")).font(.headline)
            VStack(alignment:.leading,spacing:8) {
                Picker(L("Test source"),selection:$rx.clockSource) {
                    Text(verbatim:"PXI_Clk10").tag(ClockCheck.Source.pxi10)
                    Text(L("CLK IN · 10 MHz reference")).tag(ClockCheck.Source.clk10)
                    Text(L("CLK IN · sample clock")).tag(ClockCheck.Source.sample)
                }.accessibilityIdentifier("desk.liveRef.clockSource")
                if rx.clockSource == .sample {
                    HStack {
                        TextField(L("Input frequency (Hz)"),text:$rx.clockHz)
                            .textFieldStyle(.roundedBorder).font(mono(13))
                            .accessibilityLabel(L("Input frequency (Hz)"))
                            .accessibilityIdentifier("desk.liveRef.clockHz")
                        Text(verbatim:"Hz").foregroundStyle(DeskColor.muted)
                    }
                    if let request=rx.clockRequest {
                        Text(verbatim:String(format:"%.10g MHz",Double(request.hz)/1e6))
                            .font(mono(12,.semibold)).foregroundStyle(DeskColor.muted)
                    } else {
                        Text(L("Enter a whole number of hertz from 1250000000 to 2500000000."))
                            .foregroundStyle(DeskColor.amber).font(.caption)
                    }
                    Text(verbatim:"1.25–2.5 GHz · −10…+16 dBm · AC · 50 Ω")
                        .foregroundStyle(rx.clockRequest==nil ? DeskColor.amber:DeskColor.muted)
                        .font(.caption)
                } else if rx.clockSource == .clk10 {
                    Text(verbatim:"10 MHz ±25 ppm · 0.2–4 Vpp · AC · 50 Ω")
                        .foregroundStyle(DeskColor.muted).font(.caption)
                }
                Text(L("Check and restore returns to PXI_Clk10. Normal and Single use the backplane."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                if rx.clockSource != .pxi10 {
                    Text(L("Use a compatible external source. Do not connect CLK OUT directly to CLK IN."))
                        .foregroundStyle(DeskColor.amber).font(.caption)
                }
                if rx.io.drives {
                    Text(L("Turn off the PFI event and CLK OUT for acquisition first."))
                        .foregroundStyle(DeskColor.amber).font(.caption)
                }
                Button(L("Check and restore")) {rx.checkClock(console)}
                    .accessibilityIdentifier("desk.liveRef.clockCheck")
                    .disabled(rx.clockRequest==nil || rx.io.drives || console.reserved.contains(rx.id) ||
                              row?.liveRefAvailable != true)
                if let c=rx.clockReport,c.request==rx.clockRequest {
                    Text(verbatim:clockVerdict(c))
                        .foregroundStyle(c.result == .verified ? DeskColor.muted:DeskColor.amber)
                        .font(.caption.bold().monospacedDigit())
                    Text(L("Last check · PXI_Clk10 restored"))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                    if row?.supportsLiveClock==true,c.request.source != .pxi10 {
                        if c.canArm {
                            let dt=1/Double(c.request.rate),before=rx.settings.visibleBefore
                            Text(L("Before {0} · After {1}",compact(Double(before)*dt,"s"),
                                   compact(Double(rx.points-before)*dt,"s")))
                                .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                            Button(L("Single with CLK IN")) {rx.start(console,once:true,clock:c.request)}
                                .accessibilityIdentifier("desk.liveRef.clockSingle")
                                .disabled(rx.clockedSettings==nil || console.reserved.contains(rx.id) ||
                                          row?.liveRefAvailable != true)
                            Text(L("Use CH 0 or CH 1, one edge, no filters or outputs. Arm once for up to 4 s and restore PXI_Clk10."))
                                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                        } else if c.result == .verified {
                            Text(L("CLK IN did not pass the frequency and lock checks"))
                                .font(.caption).foregroundStyle(DeskColor.amber)
                        }
                    }
                }
            }.padding(.top,6)
        }.disabled(rx.running)
    }
    private var width:some View {
        VStack(alignment:.leading,spacing:5) {
            Text(L("Reset hysteresis")).font(.subheadline)
            Picker(L("Reset hysteresis"),selection:Binding(get:{rx.hysteresis},set:{rx.selectWidth($0)})) {
                ForEach(InputHysteresis.allCases,id:\.rawValue) {h in
                    Text(verbatim:h == .automatic ? L("Auto"):"\(h.percent)%").tag(h)
                }
            }
            .labelsHidden().pickerStyle(.segmented)
            .accessibilityIdentifier("desk.liveRef.hysteresis")
            Text(L("{0} mV requested plus calibrated margin. Only the reset threshold moves.",
                   (rx.hysteresis == .automatic ? 25:rx.hysteresis.percent*10)*(rx.io.levelScale)))
                .font(.caption).foregroundStyle(DeskColor.muted)
            if let notice=rx.widthNotice {
                Text(verbatim:notice).font(.caption).foregroundStyle(DeskColor.amber)
            }
        }
    }
    @ViewBuilder private var thermalPanel:some View {
        let window=rx.calibrationReport?.temperature
        VStack(alignment:.leading,spacing:4) {
            Button(L("Read board temperature")) {rx.readTemperature(console)}
                .accessibilityIdentifier("desk.liveRef.temperature")
                .disabled(rx.running || rx.io.drives || console.reserved.contains(rx.id) || row?.liveRefAvailable != true)
                .help(L("One reading on the idle module. No polling during acquisition."))
            if let a=window?.start.celsius,let b=window?.end.celsius {
                Text(L("At calibration · {0} → {1} °C",a,b))
                if abs(b-a)>3 {
                    Text(L("Temperature changed during calibration. Allow more warm-up time."))
                        .foregroundStyle(DeskColor.amber)
                }
            } else if window != nil {
                Text(L("Calibration temperature unavailable")).foregroundStyle(DeskColor.muted)
            }
            if let measured=rx.temperatureReport {
                if let c=measured.celsius {
                    Text(L("Last manual reading · {0} °C",c))
                    if let delta=window?.delta(measured),abs(delta)>3 {
                        Text(L("Changed by {0} °C since calibration. Check the setup and recalibrate.",abs(delta)))
                            .foregroundStyle(DeskColor.amber)
                    }
                } else {
                    Text(L("No confirmed temperature reading")).foregroundStyle(DeskColor.muted)
                }
            }
        }
        .font(.caption.monospacedDigit())
    }
    private func balanceTitle(_ state:ADCBalance.State)->String {
        switch state {
        case .absent:return L("Internal sine not confirmed on all four cores")
        case .clipped:return L("ADC burst clipped · no core map requested")
        case .mapMissing:return L("Core to DMA mapping inconclusive")
        case .inconsistent:return L("Gain or phase not repeatable")
        case .repeatable:return L("Both ADC pairs passed the repeatability check")
        }
    }
    @ViewBuilder private var balancePanel:some View {
        Divider()
        if let n=rx.balanceStep {
            if n<0 {ProgressView().controlSize(.small)}
            else {ProgressView(value:Double(n),total:Double(PXIeADCMapSteps))}
            Text(rx.status).font(.caption).foregroundStyle(DeskColor.amber)
            Text(L("Keep all cables disconnected until restoration finishes."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        } else {
            Button(L("Check ADC gain and phase…")) {confirmingBalance=true}
                .accessibilityIdentifier("desk.liveRef.balance")
                .disabled(rx.running || rx.io.drives || rx.outputUncertain || console.reserved.contains(rx.id) ||
                          row?.liveRefAvailable != true || row?.supportsADCBalance != true)
                .alert(L("Check the four ADC cores on {0}?",rx.id.label),isPresented:$confirmingBalance) {
                    Button(L("Cancel"),role:.cancel) {}
                    Button(L("All cables removed · check ADCs")) {rx.checkBalance(console)}
                } message:{
                    Text(L("Disconnect all cables from this module. Both inputs temporarily switch to 50 Ω. If the internal sine passes, 16 offset checks identify the cores. Settings are restored after each test. No calibration values are saved."))
                }
            if let report=rx.balanceReport {
                Text(balanceTitle(report.state)).font(.caption.bold())
                    .foregroundStyle(report.state == .repeatable ? DeskColor.accent:DeskColor.amber)
                if report.state == .repeatable {
                    ForEach(report.channels,id:\.channel) {p in
                        if let g=p.dmaOddOverEven,let ps=p.dmaOddMinusEvenPS {
                            Text(verbatim:String(format:"CH %d    ×%.5f    %+.2f ps",p.channel,g,ps))
                                .font(mono(12)).textSelection(.enabled)
                        }
                    }
                    Text(L("Odd/even gain and odd minus even delay at the internal sine frequency. Diagnostic only."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                }
            }
        }
    }
    @ViewBuilder private var selfCalibration:some View {
        Text(L("Board calibration")).font(.headline)
        if let step=rx.boardStep {
            ProgressView(value:Double(step),total:Double(NativeBoardCalibration.count(rx.io.bandMHz)))
            Text(step<LiveRefDC.count ? L("Checking ADC pairs") : L("Checking all four trigger directions"))
                .font(.caption).foregroundStyle(DeskColor.muted)
        } else {
            if row?.supportsTemperature==true {thermalPanel}
            Button(L("Self-calibrate this module…")) {confirmingSelfCal=true}
                .accessibilityIdentifier("desk.liveRef.selfCal")
                .disabled(rx.running || rx.io.drives || console.reserved.contains(rx.id) || row?.liveRefAvailable != true)
                .alert(L("Self-calibrate {0} at {1} MHz?",rx.id.label,rx.io.bandwidth),isPresented:$confirmingSelfCal) {
                    Button(L("Cancel"),role:.cancel) {}
                    Button(L("Cables disconnected · calibrate")) {rx.selfCalibrate(console)}
                } message:{
                    Text(L("Warm up the module, then disconnect all cables from it. This measures five internal DC levels and all four trigger directions. Verified adjustments apply to new records on this connection only. The factory table and stored waveforms stay unchanged."))
                }
            if let cal=rx.adc {
                Text(L("DC check · 1 Vpp · {0} MHz · this connection",cal.bandwidthMHz))
                    .font(.caption.bold()).foregroundStyle(DeskColor.muted)
                ForEach(cal.fits,id:\.input) {fit in
                    Text(verbatim:String(format:"CH %d   %.3f → %.3f mV",fit.input,fit.beforeMV,fit.afterMV)
                         + "  ·  " + (fit.apply ? L("Verified"):L("Raw ADC")))
                        .font(.caption.monospacedDigit())
                        .help(L("RMS mismatch of even and odd samples at five independent test levels. This does not certify absolute voltage accuracy."))
                }
            }
        }
    }
    @ViewBuilder private var correctionSwitch:some View {
        if let c=rx.correction {
            if let lead=c.measurementLeadPS {
                Text(L("Internal step measured {0} ns before REF",String(format:"%.2f",Double(lead)/1000)))
                    .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                    .help(L("Applies only to the calibration step. Waveform and trigger times stay unchanged."))
            }
            let label=c.exactStep.map {L("{0} correction · {1} mV only",rx.source.label,$0*5/2)} ??
                L("{0} correction · ±40 mV",rx.source.label)
            Toggle(label,isOn:$rx.useCorrection)
                .disabled(!c.covers(rx.steps))
                .accessibilityIdentifier("desk.liveRef.correct")
            if rx.corrected {
                Text(L("Set {0} mV · worst median error {1} mV",
                       String(format:"%+.1f",rx.settings.programmedMV),
                       String(format:"%.2f",c.maximumMedianErrorMV)))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else {
                Text(L("Using the factory table. Return to ±40 mV to enable correction."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
        }
    }
    @ViewBuilder private var exactAlignment:some View {
        if LiveRefAlignment.canCheck(rx.steps,rx.source,rx.io.bandMHz) {
            Button(L("Calibrate only {0} mV…",rx.steps*5/2)) {exactRequest=rx.settings}
                .font(.caption).disabled(!canStart || rx.io.drives)
                .accessibilityIdentifier("desk.liveRef.calibrateLevel")
                .alert(L("Check the selected trigger level?"),
                       isPresented:Binding(get:{exactRequest != nil},set:{if !$0 {exactRequest=nil}}),
                       presenting:exactRequest) {s in
                    Button(L("Cancel"),role:.cancel) {}
                    Button(L("Cables disconnected · calibrate")) {
                        if s==rx.settings {rx.calibrate(console,exactStep:s.steps)}
                    }
                } message:{s in
                    Text(L("Disconnect all cables from {0}. Test {1} at {2} mV and {3} MHz with 42 new internal steps. Only this level can use the result. PFI stays off.",s.id.label,s.source.label,s.steps*5/2,s.io.bandwidth))
                }
        } else if LiveRefAlignment.Timing.applies(rx.source,rx.io.bandMHz) {
            Text(L("To check a single level, select −40, −20, 0, +20 or +40 mV in Trigger."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
    }
    @ViewBuilder private var alignment:some View {
        correctionSwitch
        exactAlignment
        Button(L("Calibrate {0} with cables disconnected…",rx.source.label)) {confirmingAlignment=true}
            .font(.caption).disabled(!canStart || rx.io.drives)
            .accessibilityIdentifier("desk.liveRef.calibrate")
            .alert(L("Calibrate {0} {1} at {2} MHz?",rx.id.label,rx.source.label,rx.io.bandwidth),isPresented:$confirmingAlignment) {
                Button(L("Cancel"),role:.cancel) {}
                Button(L("Cables disconnected · calibrate")) {rx.calibrate(console)}
            } message:{
                Text(L("Disconnect all cables on this module. This runs {0} internal offset steps. Only verified settings for this connection are saved. PFI stays off. This does not verify external voltage accuracy.",LiveRefAlignment.count(rx.source,rx.io.bandMHz)))
            }
    }
    private var recordReady:Bool {
        canStart && !rx.openingRecords && row?.adcCheckNotice==nil && rx.pointChoices(console,phase:phaseMode).contains(rx.points) &&
            (row.map {rx.acceptsRecords(rx.settings,on:$0)} ?? false)
    }
    private var fills:Bool {rx.bufferPolicy == .fill}
    private func runLabel(_ policy:RecordRing.Policy)->String {policy == .fill ? L("Fill"):L("Continuous")}
    private var runHint:String {
        if fills {return L("Record until the buffer is full, then stop.")}
        return rx.dual ? L("Rearm after each complete pair."):L("Rearm after each edge. Hold the last trace while waiting.")
    }
    private func startRecord(once:Bool) {
        guard recordReady else {return}
        rx.start(console,once:once)
    }
    @ViewBuilder private var actions:some View {
        if let scope {
            DeskScopeRun(scope:scope,console:console,rx:rx,enabled:controlsEnabled)
        } else if rx.running {
            HStack(spacing:10) {
            if rx.showing != nil && rx.busHistory==nil {
                Button {rx.hold(!rx.held)} label:{
                    Label(rx.held ? L("Resume display"):L("Hold display"),systemImage:rx.held ? "play":"pause")
                        .labelStyle(ToolbarLabelStyle()).modifier(LiveActionLabel(secondary:true))
                }.help(rx.held ? L("Resume display"):L("Hold display")).disabled(rx.stopping)
                    .accessibilityIdentifier("desk.liveRef.hold")
            }
            Button {rx.halt()} label:{
                Label(console.liveSources.values.contains(rx.id) ? L("Stop both modules"):L("Stop"),systemImage:"stop.fill")
                    .modifier(LiveActionLabel())
            }
                .buttonStyle(.borderedProminent).tint(.red).disabled(rx.stopping)
                .keyboardShortcut(.space,modifiers:[]).controlSize(.regular)
                .accessibilityIdentifier("desk.liveRef.stop")
            }
        } else {
            idleActions
        }
    }
    private var idleActions:some View {
        HStack(spacing:10) {
            Button {startRecord(once:true)} label:{
                Text(L("Single")).modifier(LiveActionLabel(secondary:true))
            }
                .help(rx.dual ? L("Wait for one complete pair, then stop."):L("Wait for one verified edge, then stop."))
                .accessibilityIdentifier("desk.liveRef.single")
            Button {startRecord(once:false)} label:{
                Label(runLabel(fills ? .fill:.circular),systemImage:"play.fill").modifier(LiveActionLabel())
            }.keyboardShortcut(.space,modifiers:[])
                .buttonStyle(.borderedProminent).accessibilityIdentifier("desk.liveRef.run")
                .help(runHint)
        }.controlSize(.regular).disabled(!recordReady)
    }
    @ViewBuilder private func duration(_ label:String,_ values:LiveBusHistory.Durations,_ hint:String)->some View {
        if let result=values.stats {
            VStack(alignment:.leading,spacing:2) {
                Text(L("{0} · {1} ms",label,String(format:"%.2f",Double(result.last)/1000)))
                if result.count>1 {
                    Text(L("Last {0} · median {1} · P95 {2} ms",result.count,
                           String(format:"%.2f",result.median/1000),String(format:"%.2f",Double(result.p95)/1000)))
                        .foregroundStyle(DeskColor.muted)
                }
            }
            .font(.caption.monospacedDigit()).fixedSize(horizontal:false,vertical:true).help(hint)
        }
    }
    private var display:some View {
        VStack(alignment:.leading,spacing:8) {
            if rx.busHistory != nil,scope != nil {
                LabeledContent(L("Time zoom")) {
                    Menu {
                        ForEach([1,4,16,64,256],id:\.self) {n in
                            Button("\(n)×") {
                                var view=analysis.horizontalView
                                let count=max(2,view.bounds.count/n)
                                let center=analysis.liveReferenceGuide.map {Int($0.edge.rounded())}
                                    ?? view.index(at:0.5)
                                view.set(first:center-count/2,count:count)
                                analysis.moveHorizontal(view,panning:false)
                            }
                        }
                    } label:{
                        Text(verbatim:String(format:"%.3g×",analysis.horizontalView.zoom))
                    }.disabled(!canvasReady)
                }
                Picker(L("Vertical span"),selection:$rx.span) {
                    Text(L("Auto")).tag(0)
                    ForEach([1000,500,250,100,50,20],id:\.self) {n in Text(verbatim:"\(n) mV").tag(n)}
                }
            }
            if let shared=rx.busHistory {
                Picker(L("Receiver time axis"),selection:$rx.timeAxis) {
                    Text(L("Local hardware REF")).tag(LiveBusTiming.Axis.local)
                    Text(L("Relative to first pair")).tag(LiveBusTiming.Axis.relative)
                    if shared.clock != nil || rx.timeAxis == .backplane {
                        Text(L("Backplane reference")).tag(LiveBusTiming.Axis.backplane)
                            .disabled(shared.clock==nil)
                    }
                    if shared.calibration != nil || rx.timeAxis == .common {
                        Text(L("Common point · cycle 0")).tag(LiveBusTiming.Axis.common)
                            .disabled(shared.calibration==nil)
                    }
                }
                .accessibilityIdentifier("desk.liveRef.receiverTime")
                Text(L("{0} tick changes in {1} intervals",shared.tickChanges,shared.comparisons))
                    .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                if shared.clock != nil && shared.source.hits>0 {
                    Text(L("Backplane timing · {0}/{1} segments",shared.alignedSegments,shared.source.hits))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(shared.alignedSegments==shared.source.hits ? DeskColor.muted:DeskColor.amber)
                }
                if rx.timingShift != nil {
                    Text(L("Hover over either trace to compare the nearest samples. Each time is the sample time."))
                        .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                }
                duration(L("Both records ready"),shared.deliveredUS,
                         L("From source completion detection until both drivers publish the verified records."))
                duration(L("Rearm after hit"),shared.rearmUS,
                         L("From source completion detection to the next source arm, including both cards."))
                if !shared.listenerIdleUS.samples.isEmpty {
                    duration(L("Rearm after idle"),shared.listenerIdleUS,
                             L("From listener expiry detection to the next source arm. Excludes incomplete groups and stops."))
                    DisclosureGroup(L("Idle handoff")) {
                        duration(L("Source response"),shared.closeUS,
                                 L("From the verified listener receipt to source stop detection."))
                        duration(L("Source rearm"),shared.idleUS,
                                 L("From source stop detection to the next source arm."))
                    }
                    .font(.caption)
                    .accessibilityIdentifier("desk.liveRef.idleHandoff")
                }
                if shared.passiveGate {
                    Text(shared.releaseSkewUS.map {L("Paired DMA · last release gap {0} µs",$0)} ??
                         L("Paired DMA · waiting for a complete pair"))
                        .help(L("The driver waits until both readers have stopped. Release time is independent of sampling phase."))
                        .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                }
                if shared.readouts>0 {
                    Text(L("DMA progress overlap · {0}/{1}",shared.overlapping,shared.readouts))
                        .help(L("Pairs with overlapping byte-count progress on both cards. A short read can finish between polls."))
                        .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                }
                if let timing=rx.presentation?.timing {
                    if !timing.fineInRange {
                        Text(L("Source TDC outside the calibration table. Only local time and coarse ticks are available."))
                            .foregroundStyle(DeskColor.amber).font(.caption)
                    } else if !timing.firstFineInRange {
                        Text(L("The first TDC code was outside the calibration table. Relative time is unavailable."))
                            .foregroundStyle(DeskColor.amber).font(.caption)
                    }
                    if let ps=timing.relativePS {
                        Text(L("Since first pair · {0} ticks · {1} ns",timing.deltaTicks,String(format:"%+.3f",ps/1000)))
                            .font(.caption.monospacedDigit())
                    }
                    if let ps=timing.backplanePS {
                        Text(L("Backplane REF offset · {0} ns",String(format:"%+.3f",ps/1000)))
                            .font(.caption.monospacedDigit())
                    }
                    if rx.timeAxis != .local && rx.timingShift==nil {
                        Text(L("Timing check unavailable. Showing local REF.")).foregroundStyle(DeskColor.amber).font(.caption)
                    }
                }
                if rx.timeAxis == .relative {
                    Text(L("Only changes since the first paired event are removed. The initial delay is unknown."))
                        .foregroundStyle(DeskColor.amber).font(.caption).fixedSize(horizontal:false,vertical:true)
                } else if rx.timeAxis == .backplane {
                    Text(L("From the common internal pulse and sender TDC. Includes routing delays. Analog inputs and probes are uncalibrated."))
                        .foregroundStyle(DeskColor.amber).font(.caption).fixedSize(horizontal:false,vertical:true)
                } else if rx.timeAxis == .common {
                    Text(L("Uses the shortest pilot cycle on TX CH 0 and RX CH 1, including probe delay. The other channels were not calibrated."))
                        .foregroundStyle(DeskColor.amber).font(.caption).fixedSize(horizontal:false,vertical:true)
                }
            }
            if ((rx.archive?.arm.settings ?? rx.showing?.settings)?.io.divider ?? rx.io.divider)==1 {
            Toggle(L("Interleaved ADC correction"),isOn:$rx.compensateADC)
                .accessibilityIdentifier("desk.liveRef.interleave")
                .help(L("Estimate gain, offset and timing skew on each trace. Apply only if independent samples improve. Raw samples are retained."))
            if rx.compensateADC && !rx.windowed && rx.showing?.settings.io.clockInput==nil && rx.showing?.settings.io.oneChannel==nil && rx.io.oneChannel==nil {
                Toggle(L("Use two prior frames for weak clocks"),isOn:$rx.usePrevious)
                    .accessibilityIdentifier("desk.liveRef.prior2")
                    .help(L("Only after a single-frame fit fails. Same input, same segment and three consecutive arms within one second. The current frame must verify the correction."))
            }
            }
            if let view=rx.preview,let q=view.frame.settings.io.clockInput {
                Text(verbatim:String(format:"CLK IN  ·  %.6g GS/s",Double(q.rate)/1e9))
                    .font(.caption.monospacedDigit())
                if rx.compensateADC,q.rate != 2_500_000_000 {
                    Text(L("Interleaving correction uses this recording’s sample clock. The internal DC check is disabled."))
                        .foregroundStyle(DeskColor.muted).font(.caption)
                }
            }
            if rx.compensateADC,rx.windowed,analysis.deepFit==nil {
                let active=rx.archive?.arm ?? rx.showing
                let limit=DeepBufferView.detailLimit.formatted()
                Text(active?.settings.io.oneChannel==nil ?
                     L("Zoom in to {0} samples or fewer to correct the trace.",limit):
                     (active?.quad==nil ? L("This record has no four-core calibration. Showing raw data."):
                       L("Raw overview. Zoom in to {0} samples or fewer for four-core correction.",limit)))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
            if rx.compensateADC,let preview=rx.windowed ? analysis.deepFit:rx.preview,preview.enabled {
                ForEach(preview.frame.inputs,id:\.self) {i in
                    Text(verbatim:"CH \(i)   "+fitSummary(preview.tracks[i]))
                        .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.trace("A\(i)"))
                        .fixedSize(horizontal:false,vertical:true)
                }
                if !rx.windowed,preview.tracks.contains(where:{$0.usedQuad}) {
                    Text(L("The corrected trace omits 160 samples at each end. CSV retains every raw sample."))
                        .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                }
                if !rx.windowed,preview.tracks.contains(where:{$0.fit != nil}) {
                    Text(L("Corrected traces omit 80 samples per end. CSV includes all raw samples."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                }
            }
        }
    }
    private func fitSummary(_ track:LiveRefDisplay.Track)->String {
        if track.usedQuad {return L("Four-core correction applied")}
        if let dc=track.dc {
            return L("DC self-cal · {0}% · {1} mV",String(format:"%+.2f",(dc.ratio-1)*100),
                     String(format:"%+.2f",dc.offsetMV))
        }
        if let fit=track.fit {
            let part=String(format:"%+.2f%%   %+.1f ps   %.1f dB",
                            (fit.pair.oddOverEven-1)*100,fit.pair.skewPS,fit.reductionDB)
            if let f=fit.frequencyHz {
                let tone=L("Tone at {0} MHz",String(format:"%.3f",f*1e-6))
                return part+"\n"+tone+(track.usedPrevious ? " · "+L("Fit from two prior frames"):"")
            }
            return part
        }
        switch track.reason {
        case .clipped:return L("Raw · near clipping")
        case .weak:return L("Raw · insufficient signal")
        case .inconsistent:return L("Raw · inconsistent fit")
        default:return L("Raw · no verified improvement")
        }
    }
    private var readings:some View {
        VStack(alignment:.leading,spacing:4) {
            if let f=rx.showing {
                Text(verbatim:"\(rx.id.label) · \(f.settings.io.label(f.settings.input)) \(f.settings.rising ? "↑":"↓")")
                    .foregroundStyle(DeskColor.trace("A\(f.settings.input)"))
                if f.settings.io.source == .pfi0Fine {
                    Text(verbatim:"TTL · TDC")
                } else if f.settings.io.digital {
                    Text(verbatim:"TTL · 6.4 ns")
                } else if f.settings.correction != nil {
                    Text(L("Estimated trip {0} mV",String(format:"%.2f",f.estimatedTripMV)))
                        .help(L("Internal step estimate. Table trip {0} mV. Rearm uses the table value.",
                                String(format:"%.2f",f.activeMV)))
                } else {
                    Text(L("Trip {0} mV",String(format:"%.2f",f.activeMV)))
                        .help(L("Comparator setting from the module calibration table."))
                }
                if !f.settings.io.digital && f.settings.io.reject == .off {
                    Text(L("Rearm {0} mV",String(format:"%.2f",f.rearmMV)))
                }
                if let gap=rx.history.lastGapUS {
                    Text(L("Rearm gap {0} ms",String(format:"%.2f",Double(gap)*0.001)))
                        .help(L("From the last completion poll to the next ARM, including readout. Trigger detection and pretrigger fill take additional time."))
                }
                if let fraction=rx.history.waitingRatio {
                    Text(L("Waiting {0}%",String(format:"%.1f",100*fraction)))
                        .help(L("Share of elapsed time in hardware waits, for completed arms only."))
                }
                if let event=f.event {
                    Text(L("Readout {0} ms",String(format:"%.2f",Double(event.latencyUS)*0.001)))
                        .help(L("Time to read and verify both inputs for the most recent event."))
                } else if let last=rx.history.frames.last?.cycle {
                    Text(L("Readout {0} ms",String(format:"%.2f",Double(last.readoutUS)*0.001)))
                        .help(L("Time to read and verify both inputs for the most recent event."))
                } else {
                    Text(L("Last wait {0} ms",String(format:"%.2f",Double(f.waitUS)*0.001)))
                }
            } else {
                Text(L("Only verified events update the plot. No automatic disk recording."))
            }
        }.font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
    }
}

enum LiveRefScope {
    static func divisionLabel(_ span:Int)->String {
        String(format:span%4==0 ? "%.1f mV/div":"%.2f mV/div",Double(span)/8)
    }
}
#endif
