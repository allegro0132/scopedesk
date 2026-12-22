import SwiftUI

/// Both views edit the same validated settings. The chassis view only
/// configures them. Exactly one capture button lives in the inspector.
struct DeskGroupPanel:View {
    @ObservedObject var desk:DeskModel
    let target:SD200Target
    let draft:DeskGroupDraft
    let profile:TomicProfile

    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack(spacing:8) {
                Image(systemName:"waveform.path.ecg").foregroundStyle(DeskColor.accent)
                Text(L("Internal edges on A → B")).font(.headline)
                Spacer(minLength:4)
                Text(verbatim:"1 Vpp  ·  20 MHz  ·  1 MΩ DC")
                    .foregroundStyle(DeskColor.muted).font(mono(11))
            }
            HStack(spacing:16) {
                VStack(alignment:.leading,spacing:10) {
                    DeskGroupEditor(desk:desk,target:target,draft:draft)
                    if draft.series {DeskGroupProgress(current:draft.number)}
                }
                .frame(minWidth:180,maxWidth:264)
                Divider()
                comparator.layoutPriority(1)
            }
            HStack(spacing:10) {
                Text(verbatim:draft.source).font(mono(13,.semibold))
                    .foregroundStyle(DeskColor.trace(draft.source))
                Image(systemName:"arrow.right")
                Text(verbatim:"PXI_Trig0").font(mono(12))
                Image(systemName:"arrow.right")
                Text(L("B · receive only")).font(.callout)
                Spacer(minLength:2)
                Text(L("{0} pages · {1} MiB",draft.pages,draft.megabytes)).font(mono(11))
                Button {
                    desk.devices.jump=DeskDeviceJump(place:.safety)
                } label:{
                    Label(L("Acquisition options"),systemImage:"sidebar.right")
                }.controlSize(.small).accessibilityIdentifier("desk.series.options")
            }.foregroundStyle(DeskColor.muted)
        }
        .padding(17).foregroundStyle(DeskColor.ink)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .disabled(desk.locked || desk.waitingForDevice)
    }

    @ViewBuilder private var comparator:some View {
        if let choice=draft.choice,let scale=TomicStepScale(profile,choice:choice,fullRate:true) {
            let trip=draft.rising ? scale.highMV:scale.lowMV
            let rearm=draft.rising ? scale.lowMV:scale.highMV
            let tag=String(draft.mv)+" mV"
            let color=DeskColor.trace(draft.source)
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Text(L("Threshold estimate")).font(.callout.weight(.medium))
                    Spacer()
                    Text(verbatim:tag).font(mono(13,.semibold)).foregroundStyle(color)
                }
                DeskLevelRuler(top:DeskGroupDraft.position(40),bottom:DeskGroupDraft.position(-40),zero:0.5,
                    dot:DeskGroupDraft.position(Double(draft.mv)),
                    levels:(DeskGroupDraft.position(trip),DeskGroupDraft.position(rearm)),
                    requested:tag,hint:L("Drag to set the trigger level in 5 mV steps."),color:color,
                    label:{String(format:"%.0f mV",110-$0*220)},
                    drag:{ value in desk.changeGroup(target,draft){$0.choose(value)} },
                    adjust:{ direction in desk.changeGroup(target,draft){$0.mv+=direction*5} })
                HStack {
                    threshold(L("Trigger"),value:trip,dac:draft.rising ? scale.highDAC:scale.lowDAC,color:color)
                    Spacer()
                    threshold(L("Rearm"),value:rearm,dac:draft.rising ? scale.lowDAC:scale.highDAC,color:DeskColor.holdMean)
                }
                Text(L("Predicted step · {0} ADC codes",String(format:"%+.1f",scale.predictedCodes)))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }.frame(minWidth:248,maxWidth:.infinity)
        } else {
            DeskHint(L("This table cannot set both thresholds within the internal step."))
        }
    }

    private func threshold(_ title:String,value:Double,dac:Int,color:Color) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(verbatim:title+"  "+String(format:"%.2f mV",value)).foregroundStyle(color)
            Text(verbatim:"DAC  "+String(dac)).foregroundStyle(DeskColor.muted)
        }.font(mono(11))
    }
}

struct DeskGroupEditor:View {
    @ObservedObject var desk:DeskModel
    let target:SD200Target
    let draft:DeskGroupDraft

    private func value<T>(_ key:WritableKeyPath<DeskGroupDraft,T>) -> Binding<T> {
        Binding(get:{draft[keyPath:key]},set:{ next in desk.changeGroup(target,draft) {$0[keyPath:key]=next} })
    }
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            Text(L("Hardware trigger input")).font(.caption).foregroundStyle(DeskColor.muted)
            Picker(L("Hardware trigger input"),selection:value(\.input)) {
                Text(verbatim:"A0").tag(0)
                Text(verbatim:"A1").tag(1)
            }.labelsHidden().pickerStyle(.segmented).accessibilityIdentifier("desk.group.source")
            Picker(L("Analog edge"),selection:value(\.rising)) {
                Text(L("Rising")).tag(true)
                Text(L("Falling")).tag(false)
            }.labelsHidden().pickerStyle(.segmented).accessibilityIdentifier("desk.group.edge")
            Stepper(L("Trigger level · {0} mV",draft.mv),value:value(\.mv),in:-40...40,step:5)
                .monospacedDigit().accessibilityIdentifier("desk.group.level")
            if draft.number==1 {
                Text(L("Shared records per card")).font(.caption).foregroundStyle(DeskColor.muted)
                Picker(L("Shared records per card"),selection:value(\.depth)) {
                    ForEach(draft.depths,id:\.self) { depth in Text(String(depth.rawValue)).tag(depth) }
                }.labelsHidden().pickerStyle(.segmented).accessibilityIdentifier("desk.group.depth")
                if draft.depth == .four {
                    Toggle(L("Allow another four-record group"),isOn:value(\.allowMore))
                        .toggleStyle(.switch).controlSize(.small)
                        .accessibilityIdentifier("desk.group.repeat")
                }
            }
        }
        .disabled(desk.locked || desk.waitingForDevice)
    }
}

struct DeskGroupControls:View {
    @ObservedObject var desk:DeskModel
    let target:SD200Target
    let draft:DeskGroupDraft
    let profile:TomicProfile
    let enabled:Bool

    var body:some View {
        let panel=desk.devices.displaying && desk.devices.selectedCard != nil && !desk.devices.trigger && desk.groupEditor(target) != nil
        VStack(alignment:.leading,spacing:9) {
            if panel {
                HStack {
                    Text(verbatim:draft.source+(draft.rising ? "  ↑  ":"  ↓  ")+String(draft.mv)+" mV")
                        .font(mono(13,.semibold)).foregroundStyle(DeskColor.trace(draft.source))
                    Spacer()
                    Button(L("Edit")) {desk.devices.jump=DeskDeviceJump(place:.module)}
                        .controlSize(.small)
                }
            } else {
                Text(L("Shared hardware edge · A → PXI_Trig0 → B")).font(.headline)
                DeskHint(L("Disconnect all leads. Both cards use 1 Vpp, 20 MHz and 1 MΩ DC. A triggers on internal steps and B receives PXI_Trig0."))
                DeskGroupEditor(desk:desk,target:target,draft:draft)
                if draft.series {DeskGroupProgress(current:draft.number)}
            }
            if let choice=draft.choice,let plan=draft.plan(target),
               TomicStepScale(profile,choice:choice,fullRate:true) != nil {
                Button(draft.series ? L("Record group {0} · 4 records per card",draft.number):
                        draft.depth == .two ? choice.jointTitle:choice.jointBurstTitle(draft.depth.rawValue)) {
                    guard desk.groupEditor(target)==draft else {return}
                    desk.captureSD200(plan)
                }.disabled(!enabled || desk.locked || desk.waitingForDevice || desk.groupEditor(target) != draft)
                .controlSize(.regular).buttonStyle(.borderedProminent)
                .accessibilityIdentifier("desk.series.record")
                if draft.series {
                    DeskHint(L("One group per click. A new group replaces board memory and saves a separate file."))
                }
                SD200DelayHint(value:profile.timing(input:draft.input,rising:draft.rising,divisor:1),divisor:1)
                DeskHint(L("One arm per card · {0} DMA pages total · about {1} MiB on disk.",draft.pages,draft.megabytes))
            } else {DeskHint(L("This table cannot set both thresholds within the internal step."))}
        }
    }
}
