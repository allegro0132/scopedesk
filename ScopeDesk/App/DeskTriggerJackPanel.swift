import SwiftUI
import UniformTypeIdentifiers

/// A preview can load an archive, but it cannot install a table or select
/// TRIG for acquisition. Only the live table follows the driver session.
struct DeskTriggerJackPanel:View {
    @ObservedObject var desk:DeskModel
    let jack:DeskTriggerJack
    @State private var reading:URL?
    @State private var failed=false
    @State private var archive:DeskCalibrationSource?
    @State private var owner:DeskTriggerJack?
    @State private var draft=DeskJackThreshold()

    var body:some View {
        let current=desk.currentJackTable(jack)
        let saved=owner==jack ? archive:nil
        let table=saved ?? current
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:10) {
                Label("TRIG · "+jack.card,systemImage:"bolt.horizontal.circle").font(.headline)
                Text(L("Preview only")).foregroundStyle(DeskColor.amber)
                Spacer()
                if reading != nil {ProgressView().controlSize(.small)}
                if saved != nil {
                    Button(current==nil ? L("Close saved table"):L("Return to driver table")) {
                        archive=nil
                        failed=false
                    }
                }
                Button(L("Open saved table…"),action:choose)
                    .disabled(reading != nil || desk.waitingForDevice)
            }
            HStack {
                Text(L("TRIG supplies a trigger only. External triggering is unverified."))
                    .foregroundStyle(DeskColor.muted)
                Spacer(minLength:4)
                Label(L("Drag the scale · mV"),systemImage:"arrow.up.and.down").foregroundStyle(DeskColor.muted)
            }.fixedSize(horizontal:false,vertical:true)
            if failed {
                Label(L("Choose an intact {0} calibration JSON file. The table must match this card label.",jack.card),
                      systemImage:"exclamationmark.triangle").foregroundStyle(DeskColor.amber)
            }
            DeskJackComparator(card:jack.card,table:table,draft:$draft)
        }
        .font(.system(size:12)).controlSize(.small).padding(17)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12)).disabled(desk.locked)
        .onChange(of:jack) { _ in
            reading=nil
            archive=nil
            owner=nil
            draft=DeskJackThreshold()
            failed=false
        }
        .task(id:reading) {
            guard let url=reading,owner==jack else {return}
            let slot=jack
            let result=await Task.detached(priority:.userInitiated) {
                DeskCalibrationSource.saved(url,card:slot.card)
            }.value
            guard !Task.isCancelled,reading==url,owner==slot,DeskTriggerJack(desk.devices)==slot else {return}
            archive=result
            failed=result==nil
            reading=nil
        }
    }

    private func choose() {
        let panel=NSOpenPanel()
        panel.allowedContentTypes=[.json]
        if let folder=desk.sdFolder {panel.directoryURL=folder}
        panel.message=L("Select a saved numeric calibration table for {0}. Only the preview will change.",jack.card)
        guard panel.runModal() == .OK,let url=panel.url,DeskTriggerJack(desk.devices)==jack else {return}
        failed=false
        archive=nil
        owner=jack
        reading=url
    }
}

struct DeskJackComparator:View {
    let card:String
    let table:DeskCalibrationSource?
    @Binding var draft:DeskJackThreshold

    private var source:DeskCalibrationSource? {table?.profile.card==card ? table:nil}
    private func number(_ value:Double)->String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))+" mV"
    }

    var body:some View {
        let request=draft.request(card)
        let preview=request.flatMap { r in source.flatMap { TomicBNCPreview(r,profile:$0.profile) } }
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:12) {
                Picker(L("TRIG impedance"),selection:$draft.fifty) {
                    Text(verbatim:"1 MΩ").tag(false)
                    Text(verbatim:"50 Ω").tag(true)
                }.frame(maxWidth:176)
                Picker(L("TRIG coupling"),selection:$draft.ac) {
                    Text(verbatim:"DC").tag(false)
                    Text(verbatim:"AC").tag(true)
                }.frame(maxWidth:133)
                Picker(L("Analog edge"),selection:$draft.rising) {
                    Text(L("Rising")).tag(true)
                    Text(L("Falling")).tag(false)
                }.frame(maxWidth:190)
                Spacer(minLength:1)
                Button(L("Reset preview")) {draft=DeskJackThreshold()}
            }.labelsHidden().pickerStyle(.segmented)
            HStack(alignment:.top,spacing:16) {
                scale(preview)
                VStack(alignment:.leading,spacing:10) {
                    field(L("Trip level"),$draft.level)
                    Toggle(L("Default hysteresis"),isOn:$draft.automatic)
                    if !draft.automatic {field(L("Hysteresis width"),$draft.width)}
                    if draft.limits==nil {
                        Text(L("Enter an integer hysteresis width from 1 to {0} mV.",String(2*draft.limit)))
                            .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
                    } else if request==nil {
                        Text(L("Enter whole mV. Keep the trip level and the requested return level within ±{0} mV.",
                               String(draft.limit))).foregroundStyle(DeskColor.amber)
                            .fixedSize(horizontal:false,vertical:true)
                    } else if let result=preview {
                        estimated(L("Trip"),result.estimatedTripMV,draft.rising ? result.high:result.low,DeskColor.accent)
                        estimated(L("Rearm"),result.estimatedRearmMV,draft.rising ? result.low:result.high,DeskColor.holdMean)
                        HStack {
                            Button(L("Lower code")) {
                                if let next=result.lower {draft.level=String(next.levelMV)}
                            }.disabled(result.lower==nil)
                            Button(L("Higher code")) {
                                if let next=result.upper {draft.level=String(next.levelMV)}
                            }.disabled(result.upper==nil)
                        }
                    } else {
                        if let mv=draft.requestedReturn {
                            HStack {
                                Text(L("Requested return"))
                                Spacer()
                                Text(verbatim:String(mv)+" mV").font(mono(12)).foregroundStyle(DeskColor.holdMean)
                            }
                        }
                        if source != nil {
                            DeskHint(L("This table cannot resolve both TRIG thresholds."))
                        } else if draft.automatic {
                            DeskHint(L("Automatic rearm needs a table for card {0}.",card))
                        }
                    }
                }
                .frame(width:260,alignment:.topLeading)
            }
            if let source {
                HStack(spacing:10) {
                    Label(source.archived ? L("Saved table · preview only"):L("Verified driver cache"),
                          systemImage:source.archived ? "doc.text":"checkmark.shield")
                        .foregroundStyle(source.archived ? DeskColor.amber:DeskColor.accent)
                    Text(verbatim:"v"+String(source.profile.version)+"   SHA-256  "+String(source.profile.sha256.prefix(12))+"…")
                        .foregroundStyle(DeskColor.muted).font(mono(11)).help(source.profile.sha256)
                }
                if let request,let preview {
                    Text(L("The dot is the requested level. Solid and dashed lines show the table estimates for trip and rearm."))
                        .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                    DisclosureGroup(L("TRIG calibration details")) {
                        SD200BNCResult(preview:preview)
                    }
                    SD200FilterComparison(bnc:request,profile:source.profile)
                }
            } else {
                Text(L("Requested levels only. Open a saved table or read this card’s calibration to compare the DAC estimates."))
                    .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
        }.font(.system(size:12)).controlSize(.small)
    }

    private func field(_ name:String,_ value:Binding<String>)->some View {
        HStack(spacing:7) {
            Text(name)
            Spacer(minLength:2)
            TextField(name,text:value).labelsHidden().multilineTextAlignment(.trailing)
                .textFieldStyle(.roundedBorder).font(mono(12)).frame(width:82)
            Text(verbatim:"mV").font(mono(11)).foregroundStyle(DeskColor.muted)
        }
    }

    private func estimated(_ title:String,_ value:Double,_ point:TomicBNCPreview.Threshold,_ color:Color)->some View {
        HStack(spacing:8) {
            Text(title).foregroundStyle(color)
            Spacer(minLength:1)
            Text(verbatim:number(value)).font(mono(11))
            Text(verbatim:"DAC "+String(point.dac)).font(mono(11)).foregroundStyle(color)
        }.lineLimit(1).minimumScaleFactor(0.9)
    }

    private func scale(_ preview:TomicBNCPreview?) -> some View {
        let bounds=draft.limits
        let top=bounds.map {draft.fraction(Double($0.upperBound))} ?? 0.5
        let bottom=bounds.map {draft.fraction(Double($0.lowerBound))} ?? 0.5
        let marker=draft.selected.map {draft.fraction(Double($0))}
        let levels:(Double,Double)?
        if let preview {
            levels=(draft.fraction(preview.estimatedTripMV),draft.fraction(preview.estimatedRearmMV))
        } else if let marker,let other=draft.requestedReturn {
            levels=(marker,draft.fraction(Double(other)))
        } else {
            levels=nil
        }
        return DeskLevelRuler(top:top,bottom:bottom,zero:0.5,dot:marker,levels:levels,
            requested:draft.selected.map {String($0)},
            hint:L("Drag vertically to preview a whole-mV level on TRIG. This does not change either input."),
            color:preview==nil ? DeskColor.amber:DeskColor.accent,
            label:{ String(Int((Double(draft.limit)*(1-2*$0)).rounded())) },
            drag:{draft.move(to:$0)},adjust:{draft.adjust($0)})
        .disabled(bounds==nil)
    }
}
