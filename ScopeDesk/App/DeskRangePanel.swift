import SwiftUI

/// The estimate lives in the sheet. Leaving it never saves the entered signal
/// or acknowledges the cable check. The sole edit is a checked range change.
struct DeskRangeButton:View {
    @ObservedObject var desk:DeskModel
    @State private var selected:DeskRangeSelection?

    var body:some View {
        if let value=desk.rangeSelection {
            Button {selected=value} label:{
                Label(L("Fit range…"),systemImage:"ruler")
            }
            .controlSize(.small)
            .disabled(desk.locked || desk.waitingForDevice || desk.devices.scanning)
            .help(L("Compare expected signal levels with the input ranges for {0}.",value.name))
            .sheet(item:$selected) { view in
                DeskRangePanel(desk:desk,selection:view)
            }
        }
    }
}

struct DeskRangePanel:View {
    @ObservedObject var desk:DeskModel
    let selection:DeskRangeSelection
    @Environment(\.dismiss) private var dismiss
    @State private var plan:DeskRangePlan
    @State private var inspecting:Int?
    @State private var expired=false

    init(desk:DeskModel,selection:DeskRangeSelection,plan:DeskRangePlan = .init()) {
        self.desk=desk
        self.selection=selection
        _plan=State(initialValue:plan)
    }

    private var fit:DeskRangePlan.Fit? {plan.fit(linked:selection.linked)}
    private var span:Int {inspecting ?? fit?.smallest ?? (fit==nil ? selection.currentMV:50000)}
    private var matches:Bool {desk.matchesRangeSelection(selection)}
    private var stale:Bool {expired || !matches}
    private var active:Bool {
        !stale && !desk.locked && !desk.waitingForDevice && !desk.devices.scanning && !desk.devices.rechecking
    }
    private var allowed:Bool {fit?.allows(span)==true}
    private var canApply:Bool {active && allowed && span != selection.currentMV}
    private var affected:String {selection.linked ? selection.row.id+"0 + "+selection.row.id+"1":selection.name}
    private func vpp(_ n:Int)->String {TomicProfile.spanV(n)+" Vpp"}

    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Label(L("Input range estimate"),systemImage:"ruler")
                    .font(.system(size:16,weight:.semibold))
                Text(verbatim:"PXIe-5160").font(mono(12)).foregroundStyle(DeskColor.muted)
                Spacer()
                Image(systemName:selection.linked ? "link":"slider.horizontal.3")
                Text(verbatim:affected).font(mono(13,.semibold))
                Text(verbatim:"·   1 MΩ DC").font(mono(11)).foregroundStyle(DeskColor.muted)
            }
            Divider()
            HStack(alignment:.top,spacing:26) {
                VStack(alignment:.leading,spacing:8) {
                    Text(L("Expected levels at the input · mV")).fontWeight(.medium)
                    entry(selection.name,$plan.primary,optional:false)
                    if selection.linked {entry(selection.other,$plan.other,optional:true)}
                }
                Spacer(minLength:0)
                VStack(alignment:.leading,spacing:8) {
                    Text(L("Headroom on each side of zero")).fontWeight(.medium)
                    Picker(L("Headroom"),selection:$plan.reserve) {
                        ForEach(DeskRangePlan.Reserve.allCases,id:\.self) { p in
                            Text(verbatim:String(p.rawValue)+"%").tag(p)
                        }
                    }.pickerStyle(.segmented).labelsHidden()
                    Text(L("Shading marks the reserved part of each half of the range."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                        .fixedSize(horizontal:false,vertical:true)
                }.frame(width:226,alignment:.leading)
            }
            VStack(alignment:.leading,spacing:9) {
                gauge(selection.currentMV,title:L("Draft"))
                Divider()
                gauge(span,title:L("Preview"))
            }
            .padding(14).background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Text(L("Compare ranges · Vpp")).fontWeight(.medium)
                    Spacer()
                    if let best=fit?.smallest {
                        Button {
                            inspecting=nil
                        } label:{
                            Label(L("Smallest fit · {0}",vpp(best)),systemImage:"scope")
                        }
                        .buttonStyle(.plain).foregroundStyle(DeskColor.accent)
                    }
                }
                HStack(spacing:5) {
                    ForEach(TomicProfile.testRanges,id:\.self) { n in
                        rangeCell(n)
                    }
                }
                result
                    .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,minHeight:30,alignment:.leading)
            }
            Text(L("Zero offset. Display estimates do not establish electrical limits. Keep external cables disconnected."))
                .foregroundStyle(DeskColor.muted).font(.caption).fixedSize(horizontal:false,vertical:true)
            Divider()
            HStack(spacing:12) {
                if stale {
                    Text(L("The input or connection changed. Reopen the range estimate."))
                        .foregroundStyle(DeskColor.amber).font(.caption)
                } else {
                    Text(L("Only the draft range for {0} will change.",affected)).foregroundStyle(DeskColor.muted)
                        .font(.caption)
                }
                Spacer(minLength:4)
                Button(L("Cancel")) {dismiss()}.keyboardShortcut(.cancelAction)
                Button {
                    if canApply,desk.useRange(span,for:plan,selection:selection) {dismiss()}
                } label:{
                    Text(L("Use {0}",vpp(span))).fontWeight(.semibold)
                        .padding(.horizontal,12).frame(minWidth:110,minHeight:27)
                        .foregroundStyle(canApply ? DeskColor.well:DeskColor.muted)
                        .background(canApply ? DeskColor.accent:DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
                }
                .buttonStyle(.plain).disabled(!canApply)
            }
        }
        .onChange(of:plan) { _ in inspecting=nil }
        .onChange(of:matches) { if !$0 {expired=true} }
        .font(.system(size:12)).foregroundStyle(DeskColor.ink).padding(22)
        .frame(width:734).background(DeskColor.panel).environment(\.colorScheme,.dark)
    }

    private func entry(_ name:String,_ value:Binding<DeskRangeEntry>,optional:Bool) -> some View {
        HStack(spacing:8) {
            Text(verbatim:name).foregroundStyle(DeskColor.trace(name)).font(mono(13,.semibold))
            TextField(L("Minimum"),text:value.low)
                .accessibilityLabel(L("Minimum on {0} in mV",name))
            Text(verbatim:"…").foregroundStyle(DeskColor.muted)
            TextField(L("Maximum"),text:value.high)
                .accessibilityLabel(L("Maximum on {0} in mV",name))
            Text(optional ? L("Optional"):L("Required"))
                .font(.caption).foregroundStyle(DeskColor.muted).frame(width:62,alignment:.leading)
        }.textFieldStyle(.roundedBorder).frame(width:376)
    }

    private func rangeCell(_ n:Int) -> some View {
        let fits=fit?.allows(n)==true
        let on=n==span
        let tint=fits ? DeskColor.accent:(fit==nil ? DeskColor.muted:DeskColor.amber)
        return Button {inspecting=n} label:{
            Text(verbatim:TomicProfile.spanV(n)).font(mono(12,on ? .bold:.medium))
                .frame(maxWidth:.infinity,minHeight:27)
                .foregroundStyle(on ? DeskColor.background:(fits ? tint:DeskColor.muted))
                .background(on ? tint:tint.opacity(fits ? 0.11:0.06),in:RoundedRectangle(cornerRadius:5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(L("Preview {0}",vpp(n)))
        .accessibilityValue(fit==nil ? "":(fits ? L("Fits"):L("Insufficient headroom")))
        .accessibilityAddTraits(on ? .isSelected:[])
    }

    @ViewBuilder private var result:some View {
        if let fit {
            if fit.smallest==nil {
                Label(L("No available range fits these levels with the selected headroom."),systemImage:"exclamationmark.triangle")
                    .foregroundStyle(DeskColor.amber)
            } else if !allowed {
                Label(L("This preview does not fit. Select a larger range or review the headroom."),systemImage:"exclamationmark.triangle")
                    .foregroundStyle(DeskColor.amber)
            } else if selection.linked && fit.second==nil {
                Label(L("Only {0} was checked. The linked range also changes {1}.",selection.name,selection.other),systemImage:"link")
                    .foregroundStyle(DeskColor.amber)
            } else if span==selection.currentMV {
                Label(L("This range already matches the draft."),systemImage:"checkmark.circle")
                    .foregroundStyle(DeskColor.accent)
            } else {
                Label(L("The entered levels fit with the selected headroom."),systemImage:"checkmark.circle")
                    .foregroundStyle(DeskColor.accent)
            }
        } else if plan.primary.empty && plan.other.empty {
            Text(L("Enter both levels in mV, including any DC component. Use the same value twice for a constant level."))
                .foregroundStyle(DeskColor.muted)
        } else {
            Text(L("Enter a minimum and maximum in mV for each included input. Use up to three decimal places and put the lower value first."))
                .foregroundStyle(DeskColor.amber)
        }
    }

    private func gauge(_ mv:Int,title:String) -> some View {
        let limit=mv*500
        let half=SenseChoice.millivolts(limit)
        return HStack(spacing:16) {
            VStack(alignment:.leading,spacing:4) {
                Text(title).foregroundStyle(DeskColor.muted).font(.caption)
                Text(verbatim:vpp(mv)).font(mono(13,.semibold))
            }.frame(width:98,alignment:.leading)
            VStack(spacing:3) {
                DeskExtentBar(fit:fit,limit:limit,selection:selection,reserve:plan.reserve)
                    .frame(height:36)
                ZStack {
                    HStack {
                        Text(verbatim:"−"+half)
                        Spacer()
                        Text(verbatim:"+"+half)
                    }
                    Text(verbatim:"0 mV")
                }.font(mono(10)).foregroundStyle(DeskColor.muted)
            }
            VStack(alignment:.trailing,spacing:4) {
                if let fit {
                    let margin=fit.marginUV(mv)
                    Text(margin<0 ? L("Beyond span"):L("Nearest edge"))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                    Text(verbatim:SenseChoice.millivolts(abs(margin))+" mV").font(mono(12,.medium))
                        .foregroundStyle(fit.allows(mv) ? DeskColor.accent:DeskColor.amber)
                } else {
                    Text(verbatim:"—").foregroundStyle(DeskColor.muted)
                }
            }.frame(width:129,alignment:.trailing)
        }
    }
}

private struct DeskExtentBar:View {
    let fit:DeskRangePlan.Fit?
    let limit:Int
    let selection:DeskRangeSelection
    let reserve:DeskRangePlan.Reserve

    var body:some View {
        GeometryReader { g in
            let w=g.size.width
            let pad=w*CGFloat(reserve.rawValue)/200
            ZStack {
                Rectangle().fill(DeskColor.raised)
                HStack {
                    Rectangle().fill(DeskColor.amber.opacity(0.2)).frame(width:pad)
                    Spacer(minLength:0)
                    Rectangle().fill(DeskColor.amber.opacity(0.2)).frame(width:pad)
                }
                ForEach(1...9,id:\.self) { i in
                    Rectangle().fill(i==5 ? DeskColor.muted:DeskColor.line)
                        .frame(width:1).offset(x:w*CGFloat(i-5)/10)
                }
                if let fit {
                    lane(fit.first,selection.name,width:w).offset(y:fit.second==nil ? 0:-8)
                    if let second=fit.second {lane(second,selection.other,width:w).offset(y:8)}
                }
            }
        }.clipShape(RoundedRectangle(cornerRadius:4)).accessibilityHidden(true)
    }

    private func lane(_ extent:DeskSignalExtent,_ channel:String,width:CGFloat)->some View {
        func position(_ value:Int)->CGFloat {
            let fraction=CGFloat(min(limit,max(-limit,value))+limit)/CGFloat(limit*2)
            return max(2,min(width-2,fraction*width))
        }
        let low=position(extent.lowUV),high=position(extent.highUV)
        return ZStack {
            if extent.lowUV<=limit && extent.highUV >= -limit {
                RoundedRectangle(cornerRadius:2)
                    .fill(DeskColor.trace(channel))
                    .frame(width:max(3,high-low),height:8)
                    .offset(x:(high+low-width)/2)
            }
            HStack(spacing:0) {
                if extent.lowUV < -limit {Image(systemName:"arrowtriangle.left.fill")}
                Spacer(minLength:0)
                if extent.highUV>limit {Image(systemName:"arrowtriangle.right.fill")}
            }.font(.system(size:12)).foregroundStyle(DeskColor.amber)
        }
    }
}
