import SwiftUI

/// Each small block is one complete record, never a continuous time axis.
/// The large bar represents the pre/post split within any one record.
struct DeskSegmentPlanner:View {
    @Binding var draft:DeskSegmentDraft
    let version:Int
    let joint:Bool
    let label:String
    var offline=false

    private func ms(_ groups:Int) -> String {
        (Double(groups)/1_250_000).formatted(.number.precision(.fractionLength(3...5)))+" ms"
    }

    var body:some View {
        if let budget=DeskSegmentBudget(draft,version:version,joint:joint) {
            VStack(alignment:.leading,spacing:11) {
                HStack(spacing:10) {
                    Label(label,systemImage:"rectangle.split.3x1")
                        .font(.headline)
                    if offline {Text(L("Offline estimate")).foregroundStyle(DeskColor.amber)}
                    Spacer()
                    Text(L("Records per arm")).foregroundStyle(DeskColor.muted)
                    Picker(L("Records per arm"),selection:Binding(get:{draft.depth},set:{ n in
                        draft.select(n,version:version,joint:joint)
                    })) {
                        ForEach(DeskSegmentDraft.depths(version,joint:joint),id:\.self) { n in
                            Text(verbatim:String(n.rawValue)).tag(n)
                        }
                    }.labelsHidden().pickerStyle(.segmented).frame(width:242)
                }
                HStack(spacing:5) {
                    ForEach(1...budget.count,id:\.self) { i in
                        GeometryReader { rect in
                            RoundedRectangle(cornerRadius:4).fill(DeskColor.raised)
                                .overlay(alignment:.leading) {
                                    Rectangle().fill(DeskColor.accent.opacity(0.23))
                                        .frame(width:rect.size.width*budget.reference)
                                }
                                .overlay {
                                    Text(verbatim:String(i)).font(mono(11,.medium))
                                }
                                .clipShape(RoundedRectangle(cornerRadius:4))
                        }
                    }
                }.frame(height:23).accessibilityHidden(true)
                HStack {
                    Text(L("Pre-trigger")).foregroundStyle(DeskColor.muted)
                    if version >= (joint ? 165:158) {
                        Picker(L("Pre-trigger"),selection:$draft.origin) {
                            ForEach(InputOrigin.allCases,id:\.self) { point in
                                Text(verbatim:point == .standard ? L("Default"):String(point.rawValue*25)+"%").tag(point)
                            }
                        }.labelsHidden().pickerStyle(.segmented).frame(width:258)
                    }
                    Spacer()
                    Text(L("Per record · {0}",ms(budget.groups))).font(mono(12))
                }
                split(budget)
                HStack(spacing:12) {
                    Text(L("Reference group {0}",budget.before))
                    Spacer()
                    Text(L("{0} DMA pages",budget.pages))
                    Text(L("Required space"))
                    Text(verbatim:DeskStreamPlan.storage(budget.requiredSpace)).font(mono(13,.semibold))
                }.monospacedDigit()
                Text(note).font(.caption).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true)
            }
            .font(.system(size:12)).padding(16)
            .frame(maxWidth:.infinity,alignment:.leading)
            .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        }
    }

    private var note:String {
        if offline {return L("Nominal full-rate timing. Estimates do not configure the digitizers.")}
        if joint {return L("A supplies the reference to B. Totals include both cards. Sample phase is unverified.")}
        return L("Nominal times exclude waits between records. DMA starts only after all requested edges arrive.")
    }

    private func split(_ budget:DeskSegmentBudget) -> some View {
        GeometryReader { rect in
            let w=rect.size.width, x=w*budget.reference
            ZStack(alignment:.leading) {
                HStack(spacing:0) {
                    Text(verbatim:"−"+ms(budget.before)).frame(width:x,height:29)
                        .background(DeskColor.accent.opacity(0.19))
                    Text(verbatim:"+"+ms(budget.after)).frame(width:max(0,w-x),height:29)
                        .background(DeskColor.raised)
                }.font(mono(11,.medium)).clipShape(RoundedRectangle(cornerRadius:5))
                Rectangle().fill(DeskColor.amber).frame(width:2,height:33).offset(x:x-1)
                Image(systemName:"arrowtriangle.down.fill").font(.system(size:10)).foregroundStyle(DeskColor.amber)
                    .frame(width:12,height:12).offset(x:x-6,y:-14)
            }
            .frame(width:w,height:37)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { value in
                guard version >= (joint ? 165:158),
                      let point=DeskSegmentBudget.nearest(value.location.x,width:w),
                      point != draft.origin else {return}
                draft.origin=point
            })
        }.frame(height:37)
        .help(L("Drag the reference marker to a supported pre-trigger position."))
        .accessibilityElement(children:.combine)
        .accessibilityLabel(L("Pre-trigger")+" "+ms(budget.before))
        .accessibilityValue(L("After reference · {0}",ms(budget.after)))
    }
}

/// Separate local estimates for a detected dual-channel 5160. No driver
/// session, trigger routing, approval or live draft is accessible here.
struct DeskOfflineSegmentPlanner:View {
    let dual:Bool
    let editor:DeskPlanEditor?
    @State private var joint=false
    @State private var single=DeskSegmentDraft()
    @State private var pair=DeskSegmentDraft()
    @State private var expanded=false
    @State private var restored:UUID?
    var body:some View {
        DisclosureGroup(isExpanded:$expanded) {
            if expanded {
                VStack(alignment:.leading,spacing:9) {
                    if dual {
                        Picker(L("Reference source"),selection:$joint) {
                            Text(L("Single card")).tag(false)
                            Text(L("A → B · shared reference")).tag(true)
                        }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    }
                    DeskSegmentPlanner(draft:joint && dual ? $pair:$single,version:SD200Target.versionNumber,
                                       joint:joint && dual,label:L("Full rate"),offline:true)
                    if let editor {
                        let draft=joint && dual ? pair:single
                        DeskKeepEstimate(editor:editor,both:joint && dual,
                                         size:.segments(draft.depth,draft.origin))
                    }
                }.padding(.top,10)
            }
        } label:{
            Label(L("Estimate segmented recording size"),systemImage:"rectangle.split.3x1")
                .font(.system(size:13,weight:.medium))
        }
        .task(id:editor?.held?.id) {
            guard !Task.isCancelled,let editor,let held=editor.held,held.id != restored,
                  (held.both && dual) || held.cards==editor.card,
                  case .segments(let depth,let point)=held.size else {return}
            restored=held.id
            let draft=DeskSegmentDraft(depth:depth,origin:point)
            joint=held.both
            if joint {pair=draft} else {single=draft}
        }
    }
}
