import SwiftUI

/// This panel is a pure function of an immutable table and a local draft.
/// It has no device reference, operation binding or submit button.
struct SD200BNCPanel: View {
    let profiles: [TomicProfile]
    let saved: Bool

    var body: some View {
        if !profiles.isEmpty {
            DisclosureGroup(L("TRIG connector · preview")) {
                VStack(alignment:.leading,spacing:9) {
                    DeskHint(saved
                        ? L("Uses the recording’s calibration table. These settings were not used for this recording.")
                        : L("Uses the cached table. Changing these controls leaves the input relays and trigger untouched."))
                    DeskHint(L("TRIG supplies a trigger only. External triggering is unverified."))
                    ForEach(profiles,id:\.card) { profile in
                        BNCControls(profile:profile)
                            .id(profile.card+":"+profile.registryID+":"+profile.sha256)
                    }
                }.padding(.vertical,6)
            }
        }
    }
}

private struct BNCControls: View {
    let profile:TomicProfile
    @State private var fifty=false
    @State private var ac=false
    @State private var rising=true
    @State private var level="0"
    @State private var automatic=true
    @State private var width="100"

    private var request:TomicBNCRequest? {
        TomicBNCRequest(arguments:[profile.card, fifty ? "50":"1000000", ac ? "ac":"dc",
                                   rising ? "rising":"falling",level,automatic ? "auto":width])
    }

    private func field(_ label:String,_ value:Binding<String>)->some View {
        HStack {
            Text(label).font(.caption)
            Spacer(minLength:2)
            TextField(label,text:value).labelsHidden().multilineTextAlignment(.trailing)
                .font(mono(12)).frame(width:77)
            Text(verbatim:"mV").font(mono(11)).foregroundStyle(DeskColor.muted)
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:7) {
            HStack {
                Text(verbatim:"TRIG  ·  "+profile.card).font(mono(12,.semibold))
                    .foregroundStyle(DeskColor.accent)
                Spacer()
                Text(String(profile.sha256.prefix(10))).font(mono(10)).foregroundStyle(DeskColor.muted)
            }
            Picker(L("TRIG impedance"),selection:$fifty) {
                Text(verbatim:"1 MΩ").tag(false)
                Text(verbatim:"50 Ω").tag(true)
            }.pickerStyle(.segmented).labelsHidden()
            HStack {
                Picker(L("TRIG coupling"),selection:$ac) {
                    Text(verbatim:"DC").tag(false)
                    Text(verbatim:"AC").tag(true)
                }.pickerStyle(.segmented).labelsHidden().frame(maxWidth:86)
                Picker(L("Analog edge"),selection:$rising) {
                    Text(L("Rising")).tag(true)
                    Text(L("Falling")).tag(false)
                }.pickerStyle(.segmented).labelsHidden()
            }
            field(L("Trip level"),$level)
            Toggle(L("Default hysteresis"),isOn:$automatic).font(.caption)
            if !automatic { field(L("Hysteresis width"),$width) }
            if let request {
                if let preview=TomicBNCPreview(request,profile:profile) {
                    SD200BNCResult(preview:preview)
                    SD200FilterComparison(bnc:request,profile:profile)
                    HStack(spacing:5) {
                        Button {
                            if let point=preview.lower {level=String(point.levelMV)}
                        } label: { Label(L("Lower code"),systemImage:"chevron.down") }
                        .disabled(preview.lower==nil)
                        Button {
                            if let point=preview.upper {level=String(point.levelMV)}
                        } label: { Label(L("Higher code"),systemImage:"chevron.up") }
                        .disabled(preview.upper==nil)
                    }.controlSize(.small)
                } else {
                    DeskHint(L("This table cannot resolve both TRIG thresholds."))
                }
            } else {
                DeskHint(L("Enter whole mV. Keep the trip level and the requested return level within ±{0} mV.",
                           fifty ? "2500":"5000"))
            }
        }.controlSize(.small).padding(9)
            .background(DeskColor.raised,in:RoundedRectangle(cornerRadius:9))
    }
}

/// Show the two register codes separately. Their order can be reversed
/// for HF reject. The unfiltered voltages above do not describe these rows.
struct SD200FilterComparison: View {
    let name: String
    let acBNC: Bool
    let rows: [TomicFilterPreview]

    init(input:TomicProfile.Choice, profile:TomicProfile) {
        name = profile.card + String(input.input)
        acBNC = false
        rows = TomicTriggerShape.allCases.compactMap { TomicFilterPreview($0,profile:profile,input:input) }
    }
    init(bnc:TomicBNCRequest, profile:TomicProfile) {
        name = "TRIG · " + profile.card
        acBNC = bnc.ac
        rows = TomicTriggerShape.allCases.compactMap { TomicFilterPreview($0,profile:profile,bnc:bnc) }
    }

    private func title(_ shape:TomicTriggerShape) -> String {
        switch shape {
        case .unfiltered: return L("Unfiltered")
        case .rejectHigh: return L("Reject HF")
        case .rejectLow: return L("Reject LF")
        }
    }

    var body: some View {
        DisclosureGroup(L("Trigger filter comparison · {0}",name)) {
            VStack(alignment:.leading, spacing:7) {
                DeskHint(L("Preview only. The capture settings and input bandwidth stay unchanged."))
                Grid(alignment:.trailing, horizontalSpacing:11, verticalSpacing:6) {
                    GridRow {
                        Text(L("Filter")).gridColumnAlignment(.leading)
                        Text(verbatim:"DAC L")
                        Text(verbatim:"DAC H")
                    }.foregroundStyle(DeskColor.muted)
                    ForEach(TomicTriggerShape.allCases,id:\.rawValue) { mode in
                        let row = rows.first { $0.shape == mode }
                        GridRow {
                            Text(title(mode))
                            Text(verbatim:row.map { String($0.lowDAC) } ?? "—")
                            Text(verbatim:row.map { String($0.highDAC) } ?? "—")
                        }
                        .foregroundStyle(row == nil ? DeskColor.muted : DeskColor.ink)
                        .accessibilityElement(children:.combine)
                    }
                }.font(.caption.monospacedDigit())
                if acBNC { DeskHint(L("TRIG with AC coupling cannot use LF rejection.")) }
                if rows.count != (acBNC ? 2:3) {
                    DeskHint(L("A dash indicates an unavailable setting. Check the level, offset and calibration table."))
                }
                if rows.contains(where: { $0.invertedScale }) {
                    DeskHint(L("HF rejection reverses the comparator scale. The two codes are not measured voltage thresholds."))
                }
            }.padding(.vertical,6)
        }.font(.caption)
    }
}

struct SD200BNCResult: View {
    let preview:TomicBNCPreview

    private func number(_ value:Double,_ digits:Int=3)->String {
        value.formatted(.number.grouping(.never).precision(.fractionLength(0...digits)))
    }

    private func level(_ label:String,_ point:TomicBNCPreview.Threshold,_ color:Color)->some View {
        HStack(alignment:.firstTextBaseline,spacing:5) {
            Text(label).font(.caption.weight(.semibold)).foregroundStyle(color)
            Spacer(minLength:1)
            Text(number(point.estimatedMV)+" mV").font(mono(11,.medium))
            Text(String(point.dac)).font(mono(11)).foregroundStyle(color)
                .padding(.horizontal,4).padding(.vertical,2)
                .background(color.opacity(0.13),in:RoundedRectangle(cornerRadius:4))
        }
    }

    private func line(_ label:String, _ value:String)->some View {
        HStack(alignment:.firstTextBaseline,spacing:4) {
            Text(label).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            Spacer(minLength:1)
            Text(value).font(mono(11)).fixedSize()
        }
    }

    private var rail: some View {
        let span=Double(preview.spanMV), trip=preview.estimatedTripMV, rearm=preview.estimatedRearmMV
        return Canvas { context,size in
            let w=Double(size.width)-6
            guard w>0 else {return}
            func x(_ mv:Double)->Double {3+w*min(1,max(0,0.5+mv/span))}
            let a=x(trip),b=x(rearm)
            context.fill(Path(CGRect(x:3,y:12,width:w,height:2)),with:.color(DeskColor.muted.opacity(0.4)))
            for i in 0...8 {
                let mark=i==4 ? 10.0:6.0
                context.fill(Path(CGRect(x:3+w*Double(i)/8-0.5,y:13-mark/2,width:1,height:mark)),with:.color(DeskColor.muted))
            }
            context.fill(Path(CGRect(x:min(a,b),y:10,width:abs(a-b),height:6)),with:.color(DeskColor.accent.opacity(0.38)))
            // Markers approach from opposite sides even at the same pixel.
            context.fill(Path(CGRect(x:a-1,y:2,width:2,height:12)),with:.color(DeskColor.accent))
            context.fill(Path(CGRect(x:b-1,y:12,width:2,height:12)),with:.color(DeskColor.amber))
        }.frame(height:26).accessibilityHidden(true)
    }

    var body: some View {
        let up=preview.direction=="rising"
        let bound=String(preview.spanMV/2)
        VStack(alignment:.leading,spacing:6) {
            Text(L("Estimated level · DAC code")).font(.caption).foregroundStyle(DeskColor.muted)
            level(L("Trip"),up ? preview.high:preview.low,DeskColor.accent)
            level(L("Rearm"),up ? preview.low:preview.high,DeskColor.amber)
            VStack(spacing:0) {
                rail
                HStack {
                    Text(verbatim:"−"+bound)
                    Spacer()
                    Text(verbatim:"0 mV")
                    Spacer()
                    Text(verbatim:"+"+bound)
                }.font(mono(10)).foregroundStyle(DeskColor.muted)
            }
            Divider()
            line(L("Same trip code"),String(preview.sameTripMV[0])+"…"+String(preview.sameTripMV[1])+" mV")
            line(L("Trip to rearm"),number(abs(preview.high.estimatedMV-preview.low.estimatedMV))+" mV")
            line(L("Calibrated span"),number(preview.calibratedSpanV,5)+" V")
            line(L("Offset DAC"),String(preview.offsetDAC))
            line(L("Compensation DAC"),String(preview.compensationDAC))
            line(L("Delay coefficient"),number(preview.tableDelayNS,4)+" ns")
        }.font(.caption.monospacedDigit()).textSelection(.enabled)
            .foregroundStyle(DeskColor.ink).padding(9)
            .background(DeskColor.well,in:RoundedRectangle(cornerRadius:7))
            .fixedSize(horizontal:false,vertical:true)
    }
}
