import SwiftUI

/// Calibration ruler, not a time trace. Y coordinates use the selected span
/// and offset. The drag gesture can only change the local step selection.
private struct DeskTriggerRuler: View {
    let axis: DeskTriggerAxis
    let span: Int
    let steps: Int
    let estimate: DeskEdgeEstimate?
    let color: Color
    let select: (Int) -> Void
    var showMarker=true

    private func label(_ t: Double) -> String {
        (Double(span) * (0.5 - t + Double(axis.offset)/32))
            .formatted(.number.precision(.fractionLength(0...4)).grouping(.never))
    }

    var body:some View {
        let levels=estimate.map { (trip:axis.fraction($0.triggerMV*2000/Double(span)),
                                    rearm:axis.fraction($0.rearmMV*2000/Double(span))) }
        DeskLevelRuler(top:axis.fraction(Double(axis.limits.upperBound)),
                       bottom:axis.fraction(Double(axis.limits.lowerBound)),zero:axis.fraction(0),
                       dot:showMarker ? axis.fraction(Double(steps)):nil,levels:levels,
                       requested:showMarker ? SenseChoice.millivolts(steps*(span/2)):nil,
                       hint:L("Drag vertically to set the requested level. Shading shows the span and center limits."),
                       color:color,label:label,drag:{ f in
            if let n=axis.steps(at:f),!showMarker || n != steps { select(n) }
        },adjust:{ delta in
            select(min(axis.limits.upperBound,max(axis.limits.lowerBound,steps+delta)))
        })
    }
}

/// Display positions are normalized fractions from the top of the scale.
/// The caller owns the units and rounding. The sampled inputs and TRIG
/// intentionally have different grids and limits.
struct DeskLevelRuler:View {
    let top,bottom,zero:Double
    let dot:Double?
    let levels:(trip:Double,rearm:Double)?
    let requested:String?
    let hint:String
    let color:Color
    let label:(Double)->String
    let drag:(Double)->Void
    let adjust:(Int)->Void

    var body: some View {
        GeometryReader { proxy in
            Canvas { c,size in
                let left = CGFloat(82), right = size.width-14
                let height = size.height-20
                guard right > left, height > 0 else { return }
                func y(_ f:Double) -> CGFloat {10+height*max(0,min(1,f))}
                func line(_ a: CGFloat, _ b: CGFloat, _ h: CGFloat, _ color: Color,
                          width: CGFloat = 1, dash: [CGFloat] = []) {
                    var p = Path()
                    p.move(to:CGPoint(x:a,y:h)); p.addLine(to:CGPoint(x:b,y:h))
                    c.stroke(p,with:.color(color),style:StrokeStyle(lineWidth:width,dash:dash))
                }
                let upper=y(top),lower=y(bottom)
                c.fill(Path(CGRect(x:left,y:upper,width:right-left,height:lower-upper)),
                       with:.color(color.opacity(0.07)))
                for i in 0...8 {
                    let f = Double(i)/8, yy = 10+height*f
                    line(left,right,yy,DeskColor.line.opacity(i.isMultiple(of:2) ? 1:0.5))
                    if i.isMultiple(of:2) {
                        c.draw(Text(verbatim:label(f)).font(mono(10)).foregroundColor(DeskColor.muted),
                               at:CGPoint(x:left-10,y:yy),anchor:.trailing)
                    }
                }
                for i in 0...8 {
                    let x = left + CGFloat(i) * (right-left)/8
                    var p = Path()
                    p.move(to:CGPoint(x:x,y:10)); p.addLine(to:CGPoint(x:x,y:10+height))
                    c.stroke(p,with:.color(DeskColor.line.opacity(0.55)))
                }
                line(left,right,y(zero),DeskColor.muted.opacity(0.75),dash:[2,4])
                if let levels {
                    let rise=y(levels.trip),reset=y(levels.rearm)
                    c.fill(Path(CGRect(x:left,y:min(rise,reset),width:right-left,height:abs(reset-rise))),
                           with:.color(DeskColor.holdMean.opacity(0.12)))
                    line(left,right,reset,DeskColor.holdMean,width:1.6,dash:[6,4])
                    line(left,right,rise,color,width:1.6)
                }
                if let dot {
                    let handle=y(dot)
                    let marker = levels == nil ? DeskColor.amber:color
                    if levels == nil { line(left,right,handle,marker,dash:[4,3]) }
                    var p = Path()
                    p.move(to:CGPoint(x:left+10,y:handle))
                    p.addLine(to:CGPoint(x:left-2,y:handle-6))
                    p.addLine(to:CGPoint(x:left-2,y:handle+6))
                    p.closeSubpath()
                    c.fill(p,with:.color(marker))
                    c.fill(Path(ellipseIn:CGRect(x:right-5,y:handle-5,width:10,height:10)),with:.color(marker))
                }
            }
            .background(DeskColor.background,in:RoundedRectangle(cornerRadius:8))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { value in
                let h = proxy.size.height-20
                guard h > 0 else {return}
                drag((value.location.y-10)/h)
            })
            .help(hint)
            .accessibilityElement(children:.ignore)
            .accessibilityLabel(L("Trigger level in millivolts"))
            .accessibilityValue(requested ?? L("No matching step"))
            .accessibilityAdjustableAction { direction in
                adjust(direction == .increment ? 1:-1)
            }
        }.frame(height:147)
    }
}

/// This view has no DeskModel, action or hardware binding. At this stage
/// a row can still change. Keep only the operator's local preview text.
struct DeskDraftTriggerView:View {
    let draft:DeskDraftTrigger
    @State var text="0"
    @State var rising=true
    @State var expanded=false

    private var color:Color { DeskColor.trace(draft.source) }
    private var increment:String {SenseChoice.millivolts(draft.stepUV)}
    private var bound:String {SenseChoice.millivolts(draft.limitUV)}

    var body:some View {
        DisclosureGroup(isExpanded:$expanded) {
            if expanded {
                editor.padding(.vertical,8)
            }
        } label:{
            HStack(spacing:8) {
                Label(L("Preview edge level · {0}",draft.source),systemImage:"waveform.path")
                    .font(.system(size:12,weight:.medium))
                Text(verbatim:"±"+bound+" mV").font(mono(11,.medium)).foregroundStyle(color)
                Spacer(minLength:4)
                Text(L("Step {0} mV",increment)).font(mono(11)).foregroundStyle(DeskColor.muted)
            }
        }
        .font(.system(size:12))
    }

    private var editor:some View {
        let match=draft.match(text)
        let estimate=draft.estimate(text,rising:rising)
        let matching=draft.spans(text).map(TomicProfile.spanV).joined(separator:"   ")
        return VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(verbatim:draft.source+"  ·  "+TomicProfile.spanV(draft.span)+" Vpp  ·  "+String(draft.band)+" MHz")
                    .font(mono(12,.semibold)).foregroundStyle(color)
                Text(L("1 MΩ DC · zero offset · automatic hysteresis"))
                    .lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(DeskColor.muted)
                Spacer(minLength:4)
                Picker(L("Analog edge"),selection:$rising) {
                    Text(L("Rising")).tag(true)
                    Text(L("Falling")).tag(false)
                }.labelsHidden().pickerStyle(.segmented).frame(width:156)
            }
            HStack(alignment:.top,spacing:18) {
                if let axis=DeskTriggerAxis(0) {
                    DeskTriggerRuler(axis:axis,span:draft.span,steps:match.marker ?? 0,
                        estimate:estimate,color:color,select:{ n in
                            if let value=draft.level(n) {text=value}
                        },showMarker:match.marker != nil)
                }
                VStack(alignment:.leading,spacing:9) {
                    HStack {
                        Text(L("Setpoint"))
                        TextField(L("Trigger level in millivolts"),text:$text)
                            .labelsHidden().textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing)
                            .font(mono(12))
                        Text(verbatim:"mV")
                        Button("0 mV") {text="0"}.controlSize(.small)
                    }
                    switch match {
                    case .invalid:
                        Text(L("Enter a signed level in mV, using up to three decimal places."))
                            .foregroundStyle(DeskColor.amber)
                    case .outside:
                        Text(L("Outside the centered request range of ±{0} mV.",bound))
                            .foregroundStyle(DeskColor.amber)
                    case .nearby(let n):
                        if let nearby=draft.level(n) {
                            Text(L("Between steps. The dashed line shows the nearest request."))
                                .foregroundStyle(DeskColor.amber)
                            Button(L("Use {0} mV",nearby)) {text=nearby}
                        }
                    case .exact:
                        if let estimate {
                            valueRow(L("Trigger"),estimate.triggerMV,estimate.triggerDAC,color)
                            valueRow(L("Rearm"),estimate.rearmMV,rising ? estimate.lowDAC:estimate.highDAC,DeskColor.holdMean)
                            Text(L("Estimates from this card’s current table."))
                                .font(.caption).foregroundStyle(DeskColor.muted)
                        } else if draft.profile != nil {
                            Text(L("This calibration table does not allow the requested threshold pair."))
                                .foregroundStyle(DeskColor.amber)
                        } else {
                            Text(L("On the nominal grid. Trigger and rearm levels require this card’s calibration table."))
                                .foregroundStyle(DeskColor.muted)
                        }
                    }
                }
                .fixedSize(horizontal:false,vertical:true)
                .frame(width:245,alignment:.leading)
            }
            if match != .invalid {
                HStack(spacing:8) {
                    Text(L("Exact request · Vpp")).foregroundStyle(DeskColor.muted)
                    Text(verbatim:matching.isEmpty ? L("No matching step"):matching)
                        .font(mono(11,.medium)).textSelection(.enabled)
                }.fixedSize(horizontal:false,vertical:true)
            }
            Text(L("Preview only. Set the actual edge after checking the front end. Range matches describe the request grid only."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
    }

    private func valueRow(_ label:String,_ mv:Double,_ dac:Int,_ tint:Color)->some View {
        HStack {
            Text(label)
            Spacer(minLength:4)
            Text(verbatim:String(format:"%.3f mV",mv)).foregroundStyle(tint)
            Text(verbatim:"DAC "+String(dac)).foregroundStyle(DeskColor.muted)
        }.font(mono(11)).lineLimit(1).minimumScaleFactor(0.84)
    }
}

struct DeskTriggerPanel: View {
    let profile: TomicProfile
    @Binding var pick: DeskEdgePick

    private var span: Int { profile.range(pick.input) }
    private var source: String { profile.card + String(pick.input) }
    private var tint: Color { DeskColor.trace(source) }
    private func set(_ value: Int) {
        var next = pick
        next.setSteps(value)
        pick = next
    }

    private func level(_ title: String, _ value: Double, _ code: Int, _ color: Color) -> some View {
        HStack(spacing:7) {
            Circle().fill(color).frame(width:7,height:7)
            Text(title)
            Spacer()
            Text(value.formatted(.number.precision(.fractionLength(3)).grouping(.never))+" mV")
                .font(mono(12,.medium)).foregroundStyle(color)
        }
        .help("DAC " + String(code))
    }

    private func nudge(_ direction: Int) -> some View {
        let next = pick.nextLevel(direction,profile:profile)
        let label = direction == 1
            ? L("Raise the level to the next distinct trigger DAC code")
            : L("Lower the level to the next distinct trigger DAC code")
        return Button {
            if let step = pick.nextLevel(direction,profile:profile) { set(step) }
        } label: {
            Image(systemName:direction == 1 ? "chevron.up":"chevron.down")
                .frame(width:19)
        }.disabled(next == nil).accessibilityLabel(label).help(label)
    }

    @ViewBuilder private func editor(_ settings: TomicPosition, axis: DeskTriggerAxis, n: Int) -> some View {
        let result = DeskEdgeEstimate(pick,profile:profile)
        let amount = SenseChoice.millivolts(n*(span/2))
        HStack(alignment:.top,spacing:17) {
            VStack(alignment:.leading,spacing:8) {
                HStack(spacing:9) {
                    Text(L("Trigger level in millivolts"))
                        .font(.system(size:12,weight:.medium))
                    Spacer()
                    Text(settings.summary(pick.input,qualifiedMHz:profile.band(pick.input)))
                        .font(mono(11)).foregroundStyle(DeskColor.muted)
                }
                DeskTriggerRuler(axis:axis,span:span,steps:n,estimate:result,color:tint,select:set)
            }
            VStack(alignment:.leading,spacing:10) {
                HStack {
                    Text(L("Setpoint")).foregroundStyle(DeskColor.muted)
                    Spacer()
                    Text(verbatim:amount+" mV").font(mono(15,.semibold))
                    Stepper(L("Setpoint"),value:Binding(get:{ n },set:set),in:-500...500)
                        .labelsHidden()
                }
                if let result {
                    level(L("Edge estimate"),result.triggerMV,result.triggerDAC,tint)
                    level(L("Rearm estimate"),result.rearmMV,result.rearmDAC,DeskColor.holdMean)
                } else {
                    Text(L("No valid level for this path. Check the offset, hysteresis and calibration."))
                        .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
                }
                HStack {
                    Text(L("Hysteresis"))
                    Spacer()
                    Picker(L("Hardware hysteresis · fraction of span"),selection:$pick.hysteresis) {
                        ForEach(InputHysteresis.allCases,id:\.self) { h in
                            Text(h == .automatic ? L("Default"):String(h.percent)+"%").tag(h)
                        }
                    }.labelsHidden().frame(width:110)
                }
                if let result {
                    HStack(spacing:7) {
                        Text(L("Trigger DAC {0}",String(result.triggerDAC))).font(mono(11))
                        Spacer()
                        nudge(-1)
                        nudge(1)
                    }
                }
                HStack {
                    Button("0 mV") { set(0) }
                    Spacer()
                    Text(L("Step {0} mV",SenseChoice.millivolts(span/2))).foregroundStyle(DeskColor.muted)
                }
            }.frame(width:243)
        }
        Text(L("Estimates from this card’s table. Drag to set the level, then review the record settings before arming."))
            .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
    }

    var body: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:11) {
                Text(L("Trigger source · {0}",source)).font(mono(14,.bold)).foregroundStyle(tint)
                Text(verbatim:TomicProfile.spanV(span)+" Vpp").font(mono(13,.semibold))
                Label(L("Verified front end"),systemImage:"checkmark.circle.fill")
                    .font(.caption).foregroundStyle(DeskColor.accent)
                Spacer()
                Text(L("Analog edge")).foregroundStyle(DeskColor.muted)
                Picker(L("Analog edge"),selection:$pick.rising) {
                    Text(L("Rising")).tag(true)
                    Text(L("Falling")).tag(false)
                }.pickerStyle(.segmented).labelsHidden().frame(width:178)
            }
            if pick.inMillivolts {
                Text(L("The mV entry in the sidebar is active. Switching back restores your last graphical setpoint."))
                    .foregroundStyle(DeskColor.muted)
                Button(L("Use graphical level")) { pick.inMillivolts = false }
            } else if let settings = pick.path(profile,receiver:true), let n = pick.steps(span),
                      let axis = DeskTriggerAxis(pick.input == 0 ? settings.first:settings.second) {
                editor(settings,axis:axis,n:n)
            } else {
                Button(L("Reset input path")) { pick.resetPath(); pick.magnitude = nil }
            }
        }
        .font(.system(size:12)).padding(16)
        .frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
    }
}
