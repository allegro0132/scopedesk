import SwiftUI

/// A per-input view of the same held paths consumed by the capture controls.
/// The DAC estimate is from this card's cached numeric table.
struct DeskAnalogPanel:View {
    @ObservedObject var desk:DeskModel
    let target:SD200Target
    let paths:[DeskAnalogPath]

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:10) {
                Label(L("Analog inputs for this capture"),systemImage:"slider.horizontal.3")
                    .font(.system(size:14,weight:.semibold))
                Spacer()
                if paths.contains(where:{$0.route == .send}) {
                    Text(L("A triggers · B receives")).foregroundStyle(DeskColor.accent)
                }
                Button(L("Reset input paths")) {
                    for row in paths {desk.editAnalogPath(.init(),row:row,target:target)}
                }.disabled(!desk.sdDisconnected || paths.allSatisfy{$0.draft.position == .zero})
            }
            HStack(spacing:12) {
                Text(L("Input")).frame(width:126,alignment:.leading)
                Text(L("Coupling")).frame(width:82)
                Text(L("Termination")).frame(width:117)
                Text(L("Offset · 1/32 span")).frame(maxWidth:.infinity)
                Text(L("Estimated center")).frame(width:111,alignment:.trailing)
            }.font(.caption).foregroundStyle(DeskColor.muted)
            ForEach(paths) { row in
                ForEach(0..<2,id:\.self) { input in
                    DeskAnalogInput(desk:desk,target:target,row:row,i:input)
                }
            }
            if !desk.sdDisconnected {
                Text(L("Disconnect all external cables and confirm in the sidebar to edit these settings."))
                    .foregroundStyle(DeskColor.muted)
            } else {
                Text(L("Settings apply when you start the capture. Bandwidth is requested. The center is estimated from this card’s table."))
                    .foregroundStyle(DeskColor.muted)
            }
            if paths.contains(where:{$0.route != .stream && ($0.profile.band(0)==300 || $0.profile.band(1)==300)}) {
                Label(L("Buffer · up to 2.5 GS/s per input. Full bandwidth requests 500 MHz at 50 Ω and 300 MHz at 1 MΩ. Check the probe rating."),
                      systemImage:"waveform.path.ecg")
                    .foregroundStyle(DeskColor.accent).fixedSize(horizontal:false,vertical:true)
            }
            let buffer=paths.filter {$0.route != .stream}
            if !buffer.isEmpty {
                DeskBandwidthGuide(desk:desk,inputs:buffer.flatMap {row in (0...1).map {DeskBandwidthInput(row,input:$0)}})
            }
            if paths.contains(where:{$0.profile.range(0)>5000 || $0.profile.range(1)>5000}) {
                Text(L("Above 5 Vpp, only 1 MΩ is available.")).foregroundStyle(DeskColor.amber)
            }
            if paths.contains(where:{$0.profile.range(0)==5000 || $0.profile.range(1)==5000}) {
                Text(L("At 5 Vpp, center an input before selecting 50 Ω. Its offset stays at zero."))
                    .foregroundStyle(DeskColor.amber)
            }
            if paths.contains(where:{$0.route == .stream && $0.action.seconds==1}),
               target.actions(seconds:1).contains(where:{if case .stream(_,_,_,"wide")=$0{return true};return false}) {
                Text(L("These controls apply to the standard stream. Double windows use fixed inputs."))
                    .foregroundStyle(DeskColor.amber)
            }
        }
        .font(.system(size:12)).padding(16)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
    }
}

private struct DeskAnalogInput:View {
    @ObservedObject var desk:DeskModel
    let target:SD200Target
    let row:DeskAnalogPath
    let i:Int

    private var name:String {row.id+String(i)}
    private var tint:Color {DeskColor.trace(name)}
    private var draft:Binding<SD200PathDraft> {
        Binding(get:{row.draft},set:{desk.editAnalogPath($0,row:row,target:target)})
    }
    private var mv:Int {row.profile.range(i)}
    private var position:TomicPosition {row.draft.position}
    private var selected:Bool {desk.devices.selectedCard==row.id && desk.devices.input==i}
    private var loadLocked:Bool {mv>5000 || (mv==5000 && steps != 0)}
    private var offsetLocked:Bool {mv==5000 && position.impedanceOhms[i]==50}
    private var steps:Int { i==0 ? position.first:position.second }
    private func voltage(_ value:Double) -> String {
        value.formatted(.number.precision(.fractionLength(0...5)).grouping(.never))+" mV"
    }

    private var channel:some View {
        let band=position.bandwidthMHz(row.profile.band(i))[i]
        return Button {
            if let item=desk.hardware?.card(row.id),let index=desk.devices.list.firstIndex(of:item) {
                desk.focusDevice(index,input:i)
            }
        } label:{
            HStack(spacing:8) {
                Text(verbatim:name).font(mono(13,.semibold))
                    .foregroundStyle(tint).frame(width:32,height:28)
                    .background(tint.opacity(selected ? 0.20:0.07),in:RoundedRectangle(cornerRadius:5))
                    .overlay(RoundedRectangle(cornerRadius:5).stroke(tint.opacity(selected ? 0.80:0)))
                VStack(alignment:.leading,spacing:1) {
                    Text(verbatim:TomicProfile.spanV(mv)+" Vpp")
                    Text(verbatim:String(band)+" MHz").foregroundStyle(DeskColor.muted)
                }.font(mono(11))
            }.frame(width:126,alignment:.leading)
        }.buttonStyle(.plain)
    }

    private var offset:some View {
        HStack(spacing:5) {
            HStack(spacing:0) {
                ForEach(-4...4,id:\.self) { n in
                    let label=voltage(Double(mv)*Double(n)/32)
                    Button {
                        var next=row.draft
                        if i==0 {next.first=n} else {next.second=n}
                        desk.editAnalogPath(next,row:row,target:target)
                    } label:{
                        Capsule().fill(n==steps ? tint:DeskColor.muted.opacity(n==0 ? 0.9:0.45))
                            .frame(width:n==steps ? 5:2,height:n==steps ? 18:n==0 ? 14:8)
                            .frame(maxWidth:.infinity,minHeight:26).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).help(name+" · "+label)
                    .accessibilityLabel(name+" · "+label)
                    .accessibilityAddTraits(n==steps ? .isSelected:[])
                }
            }.frame(minWidth:90,maxWidth:205).disabled(offsetLocked).opacity(offsetLocked ? 0.4:1)
            Text(verbatim:voltage(position.offsetMV(i,rangeMV:mv)))
                .font(mono(11)).frame(width:94,alignment:.trailing)
        }.frame(maxWidth:.infinity)
    }

    var body:some View {
        let plan=position.plan(row.profile,input:i)
        HStack(spacing:12) {
            channel
            Group {
                Picker(name+" · "+L("Coupling"),selection:i==0 ? draft.ac0:draft.ac1) {
                    Text(verbatim:"DC").tag(false)
                    Text(verbatim:"AC").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:82)
                Picker(name+" · "+L("Termination"),selection:i==0 ? draft.term0:draft.term1) {
                    Text(verbatim:"1 MΩ").tag(false)
                    Text(verbatim:"50 Ω").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:117).disabled(loadLocked)
                    .help(loadLocked ? L("Use 5 Vpp or less and center the input at 5 Vpp.") :
                          row.profile.band(i)==300 ? L("1 MΩ · 300 MHz   /   50 Ω · 500 MHz"):L("Termination"))
                offset
            }.disabled(!desk.sdDisconnected)
            VStack(alignment:.trailing,spacing:1) {
                if plan.status==PXIeTomicOK {
                    Text(verbatim:voltage(plan.actualOffset*1000))
                    Text(verbatim:"DAC "+String(plan.offsetDAC)).foregroundStyle(DeskColor.muted)
                } else {
                    Text(L("Check table")).foregroundStyle(DeskColor.amber)
                }
            }.font(mono(11)).frame(width:111,alignment:.trailing)
        }.frame(height:36)
    }
}

/// Compare published BNC ratings, the requested relay path and an optional
/// probe rating. This view has no driver or preset mutation entry point.
struct DeskBandwidthGuide:View {
    @ObservedObject var desk:DeskModel
    let inputs:[DeskBandwidthInput]
    @State var expanded=false

    var body:some View {
        let binding=desk.devices.observation.binding
        DisclosureGroup(isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:10) {
                HStack(spacing:14) {
                    Text(L("Input")).frame(width:80,alignment:.leading)
                    Text(verbatim:"1 MΩ").frame(maxWidth:.infinity,alignment:.leading)
                    Text(verbatim:"50 Ω").frame(maxWidth:.infinity,alignment:.leading)
                    Text(L("Probe · MHz")).frame(width:98,alignment:.leading)
                }.font(.caption.weight(.medium)).foregroundStyle(DeskColor.muted)
                ForEach(inputs) { input in
                    line(input,binding)
                }
                Divider()
                HStack(alignment:.firstTextBaseline,spacing:12) {
                    Text(L("The yellow marker shows a lower probe rating. The checkmark shows the selected termination."))
                        .fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:0)
                    Button(L("Clear ratings")) {
                        for item in inputs {desk.devices.setProbeRating("",input:item.id,for:binding)}
                    }.controlSize(.small)
                        .disabled(!inputs.contains(where:{desk.devices.probeRatings[$0.id] != nil}))
                }
                if inputs.contains(where:{$0.filter==300}) {
                    Text(L("NI specifies full bandwidth at the BNC. Warranted values apply at 0–30 °C. The combined bandwidth can be lower."))
                        .fixedSize(horizontal:false,vertical:true)
                }
                Text(L("Ratings are for comparison only. They do not change the hardware or the signal scale."))
                    .fixedSize(horizontal:false,vertical:true)
            }.font(.caption).foregroundStyle(DeskColor.muted)
                .padding(.top,10)
        } label:{
            Label(L("Compare input and probe bandwidth"),systemImage:"waveform.path")
                .font(.callout.weight(.medium))
        }
        .accessibilityIdentifier("desk.inputs.bandwidth")
        .padding(10).background(DeskColor.background.opacity(0.6),in:RoundedRectangle(cornerRadius:9))
    }

    private func line(_ input:DeskBandwidthInput,_ link:DeskBinding?) -> some View {
        let field=Binding(get:{desk.devices.probeRatings[input.id] ?? ""},set:{
            desk.devices.setProbeRating($0,input:input.id,for:link)
        })
        let probe=DeskBandwidthInput.probeKHz(field.wrappedValue)
        let invalid = !field.wrappedValue.isEmpty && probe==nil
        let hint=L("Rated bandwidth of the probe on {0} in MHz",input.id)
        return HStack(spacing:14) {
            VStack(alignment:.leading,spacing:2) {
                Text(verbatim:input.id).font(mono(12,.semibold)).foregroundStyle(DeskColor.trace(input.id))
                Text(verbatim:TomicProfile.spanV(input.rangeMV)+" Vpp").font(mono(11))
            }.frame(width:80,alignment:.leading)
            bar(input,fifty:false,probe:probe)
            bar(input,fifty:true,probe:probe)
            VStack(alignment:.leading,spacing:2) {
                TextField(L("Optional"),text:field)
                    .font(mono(12)).foregroundStyle(invalid ? DeskColor.amber:DeskColor.ink)
                    .textFieldStyle(.roundedBorder).accessibilityLabel(hint).help(hint)
                if invalid {
                    Text(L("Positive MHz, up to 3 decimals")).font(.caption2).foregroundStyle(DeskColor.amber)
                        .fixedSize(horizontal:false,vertical:true)
                }
            }.frame(width:98,alignment:.leading)
        }
    }

    @ViewBuilder private func bar(_ input:DeskBandwidthInput,fifty:Bool,probe:Int?) -> some View {
        let selected=input.selectedOhms==(fifty ? 50:1_000_000)
        if let rating=input.rating(fifty:fifty) {
            let lower=rating.probeIsLower(probe)
            VStack(alignment:.leading,spacing:3) {
                HStack(spacing:4) {
                    if selected {
                        Image(systemName:"checkmark.circle.fill").foregroundStyle(DeskColor.accent)
                            .accessibilityLabel(L("Selected termination"))
                    }
                    Text(verbatim:String(rating.mhz)+" MHz").font(mono(12,.semibold))
                        .foregroundStyle(DeskColor.ink)
                    Text(label(rating.kind)).lineLimit(1).minimumScaleFactor(0.84)
                }
                GeometryReader { g in
                    ZStack(alignment:.leading) {
                        Capsule().fill(DeskColor.line.opacity(0.5))
                        Capsule().fill(DeskColor.accent)
                            .frame(width:g.size.width*CGFloat(rating.mhz)/500)
                        if lower,let probe {
                            Capsule().fill(DeskColor.amber)
                                .frame(width:3,height:10)
                                .offset(x:max(0,min(g.size.width-3,g.size.width*CGFloat(probe)/500000-1.5)))
                        }
                    }.frame(height:6)
                }.frame(height:6).accessibilityHidden(true)
                HStack(spacing:5) {
                    if let value=rating.warranted,value != rating.mhz {
                        Text(L("{0} MHz warranted",value))
                    }
                    if lower {
                        Text(L("Probe lower")).foregroundStyle(DeskColor.amber)
                    }
                }.font(.caption2).lineLimit(1).minimumScaleFactor(0.85)
            }.frame(maxWidth:.infinity,alignment:.leading)
                .opacity(input.selectedOhms==nil || selected ? 1:0.65)
        } else {
            Text(L("Unavailable")).frame(maxWidth:.infinity,alignment:.leading)
        }
    }

    private func label(_ kind:DeskBandwidthInput.Rating.Kind) -> String {
        switch kind {
        case .nominal:return L("Nominal rating")
        case .warranted:return L("Warranted")
        case .typical:return L("Typical")
        case .filter:return L("Filter")
        }
    }
}
