import SwiftUI

extension DeskSignalChoice.Path {
    var title:String {
        switch self {
        case .local:return L("Local edge")
        case .reference:return L("Shared reference")
        case .start:return L("Shared start")
        case .timer:return L("Internal timer")
        case .probe:return L("Probe signal")
        case .clock:return L("Clocks")
        }
    }
}

extension DeskSignalChoice.Clock {
    var title:String {
        switch self {
        case .reference:return L("Reference in")
        case .sample:return L("Sample clock in")
        case .output:return L("Reference out")
        }
    }
}

/// The open diagram is a local selection. Only the explicit settings button
/// can change which editor is visible. Other views keep the acquisition gates.
struct DeskSignalPanel:View {
    @ObservedObject var desk:DeskModel
    let map:DeskSignalMap
    @State private var pick:DeskSignalChoice
    @State private var auxiliary:DeskSMBSelection?
    @Environment(\.dismiss) private var dismiss

    init(desk:DeskModel,map:DeskSignalMap,preview:DeskSignalChoice?=nil) {
        self.desk=desk
        self.map=map
        _pick=State(initialValue:preview ?? map.initial)
    }

    private var path:DeskSignalChoice.Path {pick.path}
    private var channel:String {pick.card+String(pick.input(in:desk.devices))}
    private var color:Color {DeskColor.trace(channel)}
    private var current:Bool {map.current(in:desk.devices)}
    private var changingSource:Bool {pick.input(in:desk.devices) != pick.source(in:desk.devices)}
    private var menu:SD200Operation? {desk.signalMenu(map,choice:pick)}
    private var tick:TickReport? {desk.signalTick(map,choice:pick)}

    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Label(L("Signal paths"),systemImage:"point.3.connected.trianglepath.dotted")
                    .font(.system(size:18,weight:.semibold))
                Text(verbatim:"SD200").font(mono(13,.semibold)).foregroundStyle(DeskColor.muted)
                Spacer()
                Text(L("Preview · no switching")).font(.caption).foregroundStyle(DeskColor.muted)
                Button(L("Done")) {dismiss()}.keyboardShortcut(.cancelAction)
            }
            Picker(L("Signal paths"),selection:$pick.path) {
                ForEach(DeskSignalChoice.Path.allCases,id:\.self) { route in
                    Text(route.title).tag(route)
                }
            }.labelsHidden().pickerStyle(.segmented)
            options
            HStack(spacing:10) {
                ForEach(stages.indices,id:\.self) { i in
                    if i>0 {
                        Image(systemName:"arrow.right").font(.system(size:15,weight:.semibold))
                            .foregroundStyle(DeskColor.muted).accessibilityHidden(true)
                    }
                    stage(stages[i])
                }
            }
            .accessibilityElement(children:.combine)
            .help(routeNote)
            explanation
            DeskDivider()
            footer
        }
        .font(.system(size:13))
        .foregroundStyle(DeskColor.ink)
        .padding(22).frame(width:760)
        .background(DeskColor.panel).tint(DeskColor.accent)
        .sheet(item:$auxiliary) { item in DeskJackPanel(desk:desk,selection:item) }
        .onChange(of:current) { valid in if !valid {auxiliary=nil;dismiss()} }
    }

    private var options:some View {
        HStack(spacing:12) {
            if path.shared {
                Text(L("Card A sends · card B receives")).font(.callout.weight(.medium))
            } else {
                Picker(L("Digitizer"),selection:$pick.slot) {
                    ForEach(DeskSignalChoice.Slot.allCases,id:\.self) { slot in
                        Text(L("Card {0}",slot.rawValue)).tag(slot)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width:152)
            }
            Spacer()
            if path == .local || path == .reference {
                Picker(L("Trigger source"),selection:Binding(get:{pick.input(in:desk.devices)},
                       set:{pick.chooseInput($0)})) {
                    ForEach(0..<2,id:\.self) { input in
                        Text(verbatim:pick.card+String(input)).tag(input)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width:124)
                Text(L("Full rate")).font(.caption.weight(.medium)).foregroundStyle(DeskColor.muted)
            } else if path == .timer {
                Picker(L("Timer receiver"),selection:$pick.receiver) {
                    ForEach(TickReceiver.allCases,id:\.self) { receiver in
                        Text(verbatim:receiver.rawValue).tag(receiver)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width:244)
            } else if path == .clock {
                Picker(L("Clock path"),selection:$pick.clock) {
                    ForEach(DeskSignalChoice.Clock.allCases,id:\.self) { item in
                        Text(item.title).tag(item)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width:407)
            } else {
                Text(path == .probe ? L("Nominal timing · no measurement"):
                     L("Dual-card stream"))
                    .foregroundStyle(DeskColor.muted).font(.caption.weight(.medium))
            }
        }.frame(height:24)
    }

    private var routeNote:String {
        let paths=pick.graph.map { $0.map(String.init).joined(separator:" → ") }
        return paths.isEmpty ? L("Analog comparator · separate front-end path"):
            L("NI-MRU · offline node IDs")+"\n"+paths.joined(separator:"\n")
    }

    private struct Stage {
        let title,note,icon:String
        let tint:Color
        init(_ title:String,_ note:String,_ icon:String,_ tint:Color) {
            self.title=title;self.note=note;self.icon=icon;self.tint=tint
        }
    }

    private func stage(_ item:Stage)->some View {
        VStack(spacing:7) {
            Image(systemName:item.icon).font(.system(size:20,weight:.medium)).frame(height:24)
            Text(item.title).font(.system(size:14,weight:.semibold)).lineLimit(2)
            Text(item.note).font(.caption).foregroundStyle(DeskColor.muted).lineLimit(2)
        }
        .foregroundStyle(item.tint).multilineTextAlignment(.center)
        .padding(.horizontal,8).frame(maxWidth:.infinity,minHeight:108)
        .background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
        .overlay(RoundedRectangle(cornerRadius:9).stroke(item.tint.opacity(0.21)))
    }

    private var stages:[Stage] {
        let edge=pick.slot == .a ? desk.devices.edgeA:desk.devices.edgeB
        let input=Stage(channel,L("Input draft"),"waveform",color)
        let line=Stage("PXI_Trig0",L("Backplane"),"arrow.right.to.line",DeskColor.accent)
        let reference=L("Reference trigger")
        let card=L("Card {0}",pick.card)
        switch path {
        case .local:
            return [input,
                    Stage(L("Analog comparator"),edge.rising ? L("Rising"):L("Falling"),edge.rising ? "arrow.up.right":"arrow.down.right",DeskColor.accent),
                    Stage(reference,card,"scope",color)]
        case .reference:
            return [Stage(channel,reference,"waveform",color),line,
                    Stage(L("Card {0}","B"),reference,"scope",DeskColor.trace("B0"))]
        case .start:
            return [Stage(L("Card {0}","A"),L("Send pulse"),"bolt.horizontal",DeskColor.trace("A0")),line,
                    Stage(L("Card {0}","B"),L("Start writing"),"play.circle",DeskColor.trace("B0"))]
        case .timer:
            return [Stage(pick.receiver.rawValue,card,"timer",color),
                    Stage(L("Internal selector"),L("PFI outputs off"),"switch.2",DeskColor.blue),
                    Stage(reference,card,"scope",color)]
        case .probe:
            return [Stage("1 kHz",L("Nominal · 50%"),"waveform",DeskColor.muted),
                    Stage("FrequencyOut",card,"timer",color),
                    Stage("PFI 1",L("No output control"),"lock",DeskColor.amber)]
        case .clock:
            let input=Stage("CLK IN",card,"arrow.right.circle",DeskColor.blue)
            let ref=Stage(L("Reference clock"),card,"clock",color)
            switch pick.clock {
            case .reference:return [input,ref]
            case .sample:return [input,Stage(L("Sample clock"),card,"metronome",color)]
            case .output:return [ref,Stage("CLK OUT",L("No output control"),"lock",DeskColor.amber)]
            }
        }
    }

    private var detail:String {
        switch path {
        case .local:return L("The comparator marks each segment on this digitizer. Set the threshold from its own calibration table. External voltage is unverified.")
        case .reference:return L("A marks every segment and sends its reference to B. Both cards are already recording. Sample phase is unverified.")
        case .start:return L("A shared start requests one pulse for both streams. It requires an isolated chassis and a shared start preset. This preview leaves your settings unchanged.")
        case .timer:return L("Choose one internal source. This diagnostic listens for two events and leaves PFI and backplane outputs off.")
        case .probe:return L("Probe compensation uses PFI 1. Its 50 Ω output impedance does not specify an input load. Keep cables disconnected.")
        case .clock:return L("The clock jacks are separate. No external clock or direct feedthrough is enabled. Keep cables disconnected.")
        }
    }

    private var evidence:String {
        switch path {
        case .local:return L("Archive v240 · internal steps · four segments per card on A1 and B0")
        case .reference:return L("Archive v132 · two segments per card using internal steps on A")
        case .start:return L("Archive v233 · stopped before arming · shared start unverified")
        case .probe:return L("NI offline route only · pin voltage unverified")
        case .clock:return L("NI offline route only · clock at the jack unverified")
        case .timer:
            if let r=tick {
                return L("Current session · {0} of 2 events · {1} µs enabled",r.records,r.activeUS)
            }
            return L("Archive v{0} · {1} · 0 of 2 events before timeout",
                     pick.receiver == .frequency ? 117:235,pick.card)
        }
    }

    private var explanation:some View {
        VStack(alignment:.leading,spacing:10) {
            Text(detail).fixedSize(horizontal:false,vertical:true)
            if path.shared {
                Label(L("A can send start pulses or segment references on PXI_Trig0. Choose one use per capture."),
                      systemImage:"arrow.triangle.branch")
                    .font(.callout).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Label(evidence,systemImage:tick == nil ? "doc.text.magnifyingglass":"memorychip")
                .font(.callout.weight(.medium)).fixedSize(horizontal:false,vertical:true)
                .foregroundStyle(tick?.records == 2 ? DeskColor.accent:
                    (path == .local || path == .reference ? DeskColor.blue:DeskColor.amber))
        }.frame(maxWidth:.infinity,minHeight:74,alignment:.leading)
    }

    private var unavailable:String {
        switch desk.devices.state {
        case .incompatible:
            return L("Input previews are available. Trigger settings require a matching driver.")
        case .cold:
            return L("Initialize both digitizers from the device page first.")
        default:break
        }
        if pick.path == .local || pick.path == .timer {
            var other=pick
            other.slot=pick.slot == .a ? .b:.a
            if desk.signalMenu(map,choice:other) != nil {
                return L("The next operation is on card {0}. Change cards above to view its settings.",other.card)
            }
        }
        if path == .timer,desk.hardware != nil {
            return L("Select the timer after reading both calibration tables and before ADC adjustment.")
        }
        return L("This action is unavailable in the current session.")
    }

    private var footer:some View {
        HStack(spacing:16) {
            VStack(alignment:.leading,spacing:5) {
                Text(desk.devices.state.title).font(.callout.weight(.semibold))
                    .foregroundStyle(desk.devices.state.tint)
                if changingSource,menu != nil {
                    Text(L("Changing source clears cable confirmation and pending path settings."))
                } else if let menu {
                    Text(desk.devices.preferred == menu ? L("View settings without arming."):
                        L("Switching modes resets pending input paths and start options."))
                } else if pick.jack != nil {
                    Text(L("Jack details are read-only."))
                } else {
                    Text(unavailable)
                }
            }
            .foregroundStyle(DeskColor.muted).font(.caption).fixedSize(horizontal:false,vertical:true)
            Spacer()
            if let jack=pick.jack {
                Button(L("Inspect {0}",jack.rawValue)) {
                    guard let i=desk.signalIndex(map,choice:pick) else {return}
                    auxiliary=DeskSMBSelection(jack,in:desk.devices,index:i)
                }
            } else if let menu {
                Button(changingSource ? L("Use {0} as trigger source",channel):menu.label) {
                    if desk.showSignalSettings(map,choice:pick,mode:menu) {dismiss()}
                }.buttonStyle(.borderedProminent)
            } else {
                Button(path == .local || path == .reference ? L("View input {0}",channel):L("View card {0}",pick.card)) {
                    if desk.showSignalSettings(map,choice:pick,mode:nil) {dismiss()}
                }
            }
        }
        .controlSize(.regular)
        .disabled(desk.signalIndex(map,choice:pick)==nil)
    }
}
