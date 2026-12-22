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
