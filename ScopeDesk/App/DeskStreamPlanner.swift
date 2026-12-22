import SwiftUI

/// Two endpoints show the start path only. They are deliberately not
/// sampled traces: the time between ADC apertures has not been measured.
struct DeskDuoDiagram:View {
    let options:DeskDuoRoutes
    var showTrigger:(()->Void)?=nil
    let select:(DeskDuoRoute)->Void

    private var route:DeskDuoRoute {options.route}
    private var detail:String {
        if !options.allowed.contains(route) {
            return L("The previous route is unavailable. Choose a supported start before continuing.")
        }
        if !options.allowed.contains(.pulse) {
            return L("Independent starts for this duration. Select 20, 150 or 900 seconds to compare shared starts.")
        }
        if options.offline {
            return L("Preview only. Analog start requires both front-end checks and their calibration tables.")
        }
        switch route {
        case .independent:return L("Both cards record concurrently. Each has its own time origin. Stop saves the last complete pair of windows.")
        case .pulse:return L("Isolate the chassis and keep other drivers off PXI_Trig0. Both boards must wait before A sends the pulse. Sample phase is unverified.")
        case .analog:return L("Select the analog start level for A in the sidebar. B listens on PXI_Trig0. Sample phase is unverified.")
        case .step:return L("A generates a test edge with an internal step. B listens on PXI_Trig0. Sample phase is unverified.")
        }
    }

    private func note(_ value:DeskDuoRoute)->String {
        if options.allowed.contains(value) {return value.label}
        if !options.allowed.contains(.pulse) {return L("Shared starts require 20, 150 or 900 seconds.")}
        if value == .step && options.seconds != 20 {return L("The internal step needs a 20 s recording.")}
        if !options.tablesAvailable && !options.offline {
            return L("Both calibration tables and front-end checks are required.")
        }
        return L("This start is unavailable with the current hardware settings.")
    }

    private var source:String {
        switch route {
        case .independent:return L("Local start")
        case .pulse:return L("Send pulse")
        case .analog:return L("Input comparator")
        case .step:return L("Internal step")
        }
    }

    private func endpoint(_ name:String,_ role:String)->some View {
        HStack(spacing:8) {
            Text(verbatim:name).font(mono(14,.bold)).foregroundStyle(DeskColor.background)
                .frame(width:24,height:24)
                .background(DeskColor.trace(name+"0"),in:RoundedRectangle(cornerRadius:5))
            Text(role).font(.system(size:12,weight:.medium)).lineLimit(2)
        }
        .frame(maxWidth:.infinity,minHeight:44)
        .background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
    }

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(L("Dual-card start path"),systemImage:"point.3.connected.trianglepath.dotted").font(.headline)
                if options.offline {Text(L("Offline estimate")).foregroundStyle(DeskColor.amber)}
                Spacer()
                if route.edge,options.allowed.contains(route),let showTrigger {
                    Button(action:showTrigger) {
                        Label(L("Show trigger settings"),systemImage:"sidebar.right")
                    }.buttonStyle(.borderless)
                }
                Text(verbatim:String(options.seconds)+" s").font(mono(13,.bold)).foregroundStyle(DeskColor.muted)
            }
            HStack(spacing:5) {
                ForEach(DeskDuoRoute.allCases) { item in
                    let active=route==item
                    let valid=options.allowed.contains(item)
                    Button {select(item)} label:{
                        Text(item.label).font(.system(size:12,weight:.medium))
                            .lineLimit(2).minimumScaleFactor(0.90).multilineTextAlignment(.center)
                            .foregroundStyle(active && valid ? DeskColor.background:active ? DeskColor.amber:DeskColor.ink)
                            .frame(maxWidth:.infinity,minHeight:32)
                            .background(active && valid ? DeskColor.accent:DeskColor.well,in:RoundedRectangle(cornerRadius:7))
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(active ? .isSelected:[])
                    .disabled(!valid).opacity(valid || active ? 1:0.42).help(note(item))
                }
            }
            HStack(spacing:12) {
                endpoint("A",source)
                if route.shared {
                    HStack(spacing:3) {
                        Rectangle().frame(height:1.5)
                        Text(verbatim:"PXI_Trig0").font(mono(12,.semibold)).fixedSize().padding(.horizontal,6)
                        Rectangle().frame(height:1.5)
                        Image(systemName:"arrowtriangle.right.fill").font(.caption)
                    }.foregroundStyle(DeskColor.accent).frame(maxWidth:.infinity)
                } else {
                    Text(L("Separate time origins")).font(.caption)
                        .foregroundStyle(DeskColor.muted).frame(maxWidth:.infinity)
                }
                endpoint("B",route.shared ? L("Receive start"):L("Local start"))
            }
            Text(detail).foregroundStyle(options.allowed.contains(route) ? DeskColor.muted:DeskColor.amber)
                .fixedSize(horizontal:false,vertical:true)
        }
        .font(.system(size:12)).padding(16)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
    }
}

/// Filtering is local to the visible planner. No acquisition commands,
/// clocks or shared start paths are inferred from a rate recommendation.
struct DeskStreamFinder:View {
    struct Filter {
        var minimum="1"
        var priority=DeskStreamPlan.Priority.rate
        var shared=false
    }
    let plan:DeskStreamPlan
    let offline:Bool
    @Binding var free:Int?
    @State var filter=Filter()
    let select:(Int)->Void

    private var shared:Bool { plan.both && filter.shared }
    private var answer:DeskStreamPlan.Advice {
        plan.advice(minimum:filter.minimum,priority:filter.priority,shared:shared,free:free)
    }
    private func choose(_ preset:DeskStreamPlan.Preset) {
        let current=DeskStreamPlan.freeBytes()
        free=current
        if let n=plan.confirmed(preset,minimum:filter.minimum,priority:filter.priority,shared:shared,free:current) {
            select(n)
        }
    }

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:9) {
                Text(L("At least"))
                TextField("1–900",text:$filter.minimum)
                    .accessibilityLabel(L("Minimum duration in seconds"))
                    .font(mono(12,.medium)).multilineTextAlignment(.trailing).frame(width:55)
                Text(verbatim:"s")
                Picker(L("Rank durations by"),selection:$filter.priority) {
                    Text(L("Highest rate")).tag(DeskStreamPlan.Priority.rate)
                    Text(L("Least space")).tag(DeskStreamPlan.Priority.space)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                Spacer(minLength:1)
                if plan.both {
                    Toggle(L("Shared starts only"),isOn:$filter.shared)
                        .toggleStyle(.checkbox).fixedSize()
                }
            }
            switch answer {
            case .invalid:
                warning(L("Enter a whole number from 1 to 900 seconds."))
            case .unavailable:
                warning(L("No available duration matches. Lower the minimum or change the stream settings."))
            case .shortBy(let amount):
                let bytes=amount.formatted()+" B"
                warning(L("Free at least {0} more to fit the smallest matching recording.",
                          amount<1_000_000 ? bytes:DeskStreamPlan.storage(amount))).help(bytes)
            case .match(let preset,let known):
                result(preset,known)
            }
        }
        .font(.system(size:12)).padding(12)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
    }

    private func warning(_ note:String)->some View {
        Label(note,systemImage:"info.circle")
            .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
    }

    @ViewBuilder
    private func result(_ preset:DeskStreamPlan.Preset,_ known:Bool)->some View {
        let current=preset.seconds==plan.seconds
        HStack(spacing:12) {
            Text(verbatim:"\(preset.seconds) s").font(mono(16,.bold)).foregroundStyle(DeskColor.accent)
            Text(verbatim:"÷\(preset.divider)").font(mono(12,.semibold))
            Text(verbatim:preset.cost.throughput+" MB/s").font(mono(12,.semibold))
            Text(L("{0} required",DeskStreamPlan.storage(preset.cost.requiredSpace)))
            Spacer(minLength:0)
            if current {
                Label(L("Selected"),systemImage:"checkmark.circle.fill").foregroundStyle(DeskColor.accent)
            } else {
                Button(offline ? L("Preview duration"):L("Use duration")) {choose(preset)}
                    .disabled(!known)
            }
        }
        if !known {
            warning(L("Available space is unknown. Refresh Free on disk to check this preset."))
        } else if !offline && !current {
            Text(plan.both ? L("Changing duration resets path edits and selects independent starts. Choose the start path again.")
                           : L("Changing duration resets path edits. It does not start recording."))
                .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
    }
}

/// Rows only change a duration. Arming, cable confirmation, routes and
/// front-end choices stay in the checked acquisition controls.
struct DeskStreamPlanner:View {
    let plan:DeskStreamPlan
    let offline:Bool
    let select:(Int)->Void
    @State private var free:Int?
    @State private var finding=false
    private var shade:Color { offline ? DeskColor.muted:DeskColor.accent }

    private func number(_ n:Double) -> String {
        n.formatted(.number.precision(.fractionLength(0...2)))
    }

    private var spaceWarning:Bool { free.map { !plan.hasRoom($0) } ?? false }

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:12) {
                Label(plan.both ? L("Dual-card stream"):L("Single-card stream"),systemImage:"waveform")
                    .font(.headline)
                if offline { Text(L("Offline estimate")).foregroundStyle(DeskColor.amber) }
                Spacer(minLength:4)
                Text(verbatim:"\(plan.seconds) s").font(mono(16,.bold)).foregroundStyle(DeskColor.accent)
                Text(verbatim:"÷\(plan.selected.id)   ·   \(plan.selected.groupNS) ns")
                    .font(mono(12,.medium)).foregroundStyle(DeskColor.muted)
            }
            VStack(alignment:.leading,spacing:6) {
                HStack(spacing:14) {
                    Text(L("Divider")).frame(width:74,alignment:.leading)
                    Text(L("Nominal · MB/s")).frame(width:167,alignment:.leading)
                    Text(L("Duration · s")).frame(maxWidth:.infinity,alignment:.leading)
                }.font(.caption).foregroundStyle(DeskColor.muted)
                ForEach(plan.rows) { item in row(item) }
            }
            Divider()
            HStack(alignment:.firstTextBaseline,spacing:12) {
                value(L("Per card · M groups/s"),number(plan.groupsPerSecond/1e6))
                Spacer()
                value(L("Waveform limit"),DeskStreamPlan.storage(plan.cost.bytes))
                Spacer()
                value(L("Required space"),DeskStreamPlan.storage(plan.cost.requiredSpace))
                Spacer()
                Button { refreshSpace() } label:{
                    HStack(spacing:5) {
                        value(L("Free on disk"),free.map{DeskStreamPlan.storage($0,roundUp:false)} ?? "—")
                        Image(systemName:"arrow.clockwise").font(.caption)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                .help(L("Refresh available recording space"))
                .foregroundStyle(spaceWarning ? DeskColor.amber:DeskColor.ink)
            }
            if spaceWarning {
                Label(L("The selected recording may exceed available space. Choose a shorter duration or a lower data rate."),
                      systemImage:"exclamationmark.triangle")
                    .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
            }
            Text(caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            DisclosureGroup(isExpanded:$finding) {
                if finding {
                    DeskStreamFinder(plan:plan,offline:offline,free:$free,select:select)
                        .id(plan.both).padding(.top,7)
                }
            } label:{
                Label(L("Find a duration"),systemImage:"slider.horizontal.3").font(.system(size:12,weight:.medium))
            }
        }
        .font(.system(size:12))
        .padding(16)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .task(id:plan) { refreshSpace() }
        .onChange(of:finding) { open in if open { refreshSpace() } }
    }

    private func refreshSpace() {
        free = DeskStreamPlan.freeBytes()
    }

    private var caption:String {
        if offline { return L("Estimates only. An active driver session determines the available durations and routes.") }
        if plan.both {
            return plan.sharedAvailable
                ? L("Total for both cards. A shared start is available at this duration. Sample phase is unverified.")
                : L("Total for both cards. Independent starts at this duration.")
        }
        if plan.wideOnly { return L("Two preview blocks per transfer. The file limit includes headers and overlap.") }
        if plan.wideCost != nil { return L("One or two preview blocks per transfer. The larger file limit is shown.") }
        return L("Per run. An ADC group contains four signed words. Input mapping depends on the verified clock path.")
    }

    private func value(_ label:String,_ text:String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(label).font(.caption).foregroundStyle(DeskColor.muted)
            Text(verbatim:text).font(mono(13,.semibold))
        }
    }

    private func row(_ item:DeskStreamPlan.Row) -> some View {
        let current=item.id==plan.selected.id
        let tint=current ? DeskColor.accent:shade.opacity(0.48)
        return HStack(spacing:14) {
            Text(verbatim:"÷\(item.id)").font(mono(12,.medium))
                .foregroundStyle(current ? DeskColor.accent:DeskColor.muted)
                .frame(width:74,alignment:.leading)
            HStack(spacing:5) {
                GeometryReader { g in
                    Capsule().fill(DeskColor.raised)
                        .overlay(alignment:.leading) {
                            Capsule().fill(tint)
                                .frame(width:g.size.width*item.payloadMBps/plan.maximumRate)
                        }
                }.frame(height:7).accessibilityHidden(true)
                Text(verbatim:number(item.payloadMBps)).font(mono(12,.medium))
                    .frame(width:56,alignment:.trailing)
            }.frame(width:167)
            ForEach(item.seconds,id:\.self) { s in
                Button { select(s) } label:{
                    Text(verbatim:String(s)).font(mono(12,.medium))
                        .frame(width:51,height:23)
                        .foregroundStyle(s==plan.seconds ? DeskColor.background:DeskColor.ink)
                        .background(s==plan.seconds ? DeskColor.accent:DeskColor.raised,
                                    in:RoundedRectangle(cornerRadius:5))
                        .contentShape(Rectangle())
                }.buttonStyle(.plain)
                .accessibilityLabel(L("{0} s · ÷{1}",s,item.id))
                .accessibilityValue(number(item.payloadMBps)+" MB/s")
                .accessibilityAddTraits(s==plan.seconds ? .isSelected:[])
            }
            Spacer(minLength:0)
        }
    }
}

/// Deliberately contains no DeskModel, service or plan for an acquisition.
struct DeskOfflineStreamPlanner:View {
    let dual:Bool
    let editor:DeskPlanEditor?
    @State private var both=false
    @State private var singleSeconds=4
    @State private var draft=DeskDuoChoice()
    @State private var expanded=false
    @State private var restored:UUID?

    var body:some View {
        DisclosureGroup(isExpanded:$expanded) {
            if expanded {
                VStack(alignment:.leading,spacing:9) {
                    if dual {
                        Picker(L("Stream configuration"),selection:$both) {
                            Text(L("Single-card stream")).tag(false)
                            Text(L("Dual-card stream")).tag(true)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    let paired=both && dual
                    if let plan=DeskStreamPlan(seconds:paired ? draft.seconds:singleSeconds,both:paired) {
                        if paired,let options=DeskDuoRoutes(plan,choice:draft) {
                            DeskDuoDiagram(options:options) { value in
                                guard options.allowed.contains(value),options.seconds==draft.seconds else {return}
                                draft.route=value
                            }
                        }
                        DeskStreamPlanner(plan:plan,offline:true) { n in
                            if paired { draft.seconds=n } else { singleSeconds=n }
                        }
                        if let editor {
                            DeskKeepEstimate(editor:editor,both:paired,size:.stream(plan.seconds))
                        }
                    }
                }.padding(.top,10)
            }
        } label:{
            Label(L("Estimate stream rate and storage"),systemImage:"externaldrive")
                .font(.system(size:13,weight:.medium))
        }
        .task(id:editor?.held?.id) {
            guard !Task.isCancelled,let editor,let held=editor.held,held.id != restored,
                  (held.both && dual) || held.cards==editor.card,
                  case .stream(let seconds)=held.size else {return}
            restored=held.id
            both=held.both
            if both {draft.seconds=seconds} else {singleSeconds=seconds}
        }
    }
}
