import SwiftUI
import UniformTypeIdentifiers

/// Local to the selected two-channel digitizer. No device actions or
/// mutations of the main front-end and trigger drafts are available here.
struct DeskCalibrationButton:View {
    @ObservedObject var desk:DeskModel
    let card:String
    @State private var presented=false

    var body:some View {
        Button {
            presented=true
        } label:{
            Label(L("{0} · Calibration map",card),systemImage:"tablecells")
        }
        .font(.system(size:12,weight:.medium)).buttonStyle(.borderless)
        .foregroundStyle(DeskColor.accent).disabled(desk.locked || desk.waitingForDevice)
        .sheet(isPresented:$presented) {
            DeskCalibrationViewer(desk:desk,card:card,input:desk.devices.input)
        }
    }
}

private struct DeskCalibrationViewer:View {
    @ObservedObject var desk:DeskModel
    let card:String
    let input:Int
    @Environment(\.dismiss) private var dismiss
    @State private var current:DeskCalibrationMap?
    @State private var saved:DeskCalibrationMap?
    @State private var reading:URL?
    @State private var failed=false

    var body:some View {
        VStack(alignment:.leading,spacing:13) {
            HStack(spacing:12) {
                Label(L("{0} · Calibration map",card),systemImage:"tablecells")
                    .font(.system(size:18,weight:.semibold))
                Spacer()
                if saved != nil && current != nil {
                    Button(L("Return to driver table")) { saved=nil;failed=false }
                }
                if reading != nil { ProgressView().controlSize(.small) }
                if saved != nil || current != nil {
                    Button(L("Open saved table…"),action:choose).disabled(reading != nil)
                }
                Button(L("Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if failed {
                Label(L("Choose an intact {0} calibration JSON file. The table must match this card label.",card),
                      systemImage:"exclamationmark.triangle")
                    .font(.callout).foregroundStyle(DeskColor.amber)
            }
            if let map=saved ?? current {
                DeskCalibrationGrid(map:map,input:input)
                    .id(map.id)
            } else {
                VStack(spacing:14) {
                    Image(systemName:"tablecells").font(.system(size:38)).foregroundStyle(DeskColor.accent)
                    Text(L("No verified table for this connection")).font(.headline)
                    Text(L("Open a saved numeric table for {0} to inspect both inputs. To use current values, connect the driver and complete the calibration read.",card))
                        .frame(maxWidth:476).foregroundStyle(DeskColor.muted).multilineTextAlignment(.center)
                    Button(L("Open saved table…"),action:choose).disabled(reading != nil)
                }
                .frame(maxWidth:.infinity,minHeight:242)
                .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
            }
        }
        .padding(20).frame(width:926)
        .background(DeskColor.background).foregroundStyle(DeskColor.ink)
        .task(id:reading) {
            guard let url=reading else {return}
            let name=card
            let result=await Task.detached(priority:.userInitiated) {
                DeskCalibrationMap.saved(url,card:name)
            }.value
            guard !Task.isCancelled,reading==url else {return}
            if let result {saved=result}
            failed=result==nil
            reading=nil
        }
        .task(id:desk.devices.observation) {
            current=nil
            let observation=desk.devices.observation
            guard !desk.waitingForDevice,desk.hardware==observation.trusted,
                  let profile=desk.sdProfiles.first(where:{$0.card==card}) else {return}
            current=DeskCalibrationMap.current(profile,card:card,observation:observation)
        }
        .onChange(of:desk.waitingForDevice){if $0 {dismiss()}}
        .onChange(of:desk.devices.selectedCard){if $0 != card {dismiss()}}
        .onChange(of:desk.devices.observation.binding){_ in dismiss()}
    }

    private func choose() {
        let panel=NSOpenPanel()
        panel.allowedContentTypes=[.json]
        if let folder=desk.sdFolder {panel.directoryURL=folder}
        panel.message=L("Select a saved numeric calibration table for {0}. Only the preview will change.",card)
        guard panel.runModal() == .OK,let url=panel.url else {return}
        failed=false
        reading=url
    }
}

/// Use the profiles the reader validated with the recording. This view
/// has no dependency on discovery, the selected module or the live cache.
struct DeskRecordedTables:View {
    let profiles:[TomicProfile]
    let simulation:Bool
    @State private var selected:DeskCalibrationMap?

    var body:some View {
        if !profiles.isEmpty {
            VStack(alignment:.leading,spacing:7) {
                Text(L("Calibration stored with this recording")).font(.caption).foregroundStyle(DeskColor.muted)
                HStack(spacing:8) {
                    ForEach(profiles,id:\.card) { profile in
                        Button {
                            selected=DeskCalibrationMap.recorded(profile)
                        } label:{
                            Label(L("{0} · Calibration map",profile.card),systemImage:"tablecells")
                        }.controlSize(.small)
                    }
                }
            }
            .sheet(item:$selected) { map in
                VStack(alignment:.leading,spacing:13) {
                    HStack {
                        Label(L("{0} · Calibration map",map.card),systemImage:"tablecells")
                            .font(.system(size:18,weight:.semibold))
                        if simulation {
                            Text(L("SD200 simulation")).font(.caption).foregroundStyle(DeskColor.amber)
                        }
                        Spacer()
                        Button(L("Close")) {selected=nil}.keyboardShortcut(.cancelAction)
                    }
                    DeskCalibrationGrid(map:map,input:0)
                }
                .padding(20).frame(width:926)
                .background(DeskColor.background).foregroundStyle(DeskColor.ink)
            }
        }
    }
}

struct DeskCalibrationGrid:View {
    let map:DeskCalibrationMap
    @State private var section:Int
    @State private var row=0
    @State private var range=1000
    @State private var metric:Metric = .step

    init(map:DeskCalibrationMap,input:Int) {
        self.map=map
        _section=State(initialValue:input==1 ? 2:0)
    }

    private enum Metric:CaseIterable {
        case step,center,trip,rearm

        var name:String {
            switch self {
            case .step:return L("Step · µV/code")
            case .center:return L("Offset DAC")
            case .trip:return L("Trigger DAC")
            case .rearm:return L("Rearm DAC")
            }
        }

        func display(_ v:DeskCalibrationMap.Values) -> String {
            switch self {
            case .step:return String(format:"%.5g",v.stepUV)
            case .center:return String(v.centerDAC)
            case .trip:return String(v.triggerDAC)
            case .rearm:return String(v.rearmDAC)
            }
        }
    }

    private var group:DeskCalibrationMap.Section {map.sections[section]}
    private var name:String {map.card+String(group.input)}
    private var color:Color {DeskColor.trace(name)}
    private var direction:String {group.rising ? L("Rising"):L("Falling")}
    private func title(_ line:DeskCalibrationMap.Row) -> String {
        let z=line.ohm==50 ? "50 Ω":"1 MΩ"
        return z+(line.ac ? " AC":" DC")
    }
    private func band(_ line:DeskCalibrationMap.Row) -> String {
        line.bandMHz==0 ? L("Full bandwidth"):L("{0} MHz",line.bandMHz)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:10) {
                Label(map.archived ? L("Saved table · preview only"):L("Verified driver cache"),
                      systemImage:map.archived ? "doc.text":"checkmark.shield")
                    .foregroundStyle(map.archived ? DeskColor.amber:DeskColor.accent)
                Text(verbatim:"v"+String(map.version)+"   SHA-256  "+String(map.hash.prefix(12))+"…")
                    .foregroundStyle(DeskColor.muted).font(mono(11)).help(map.hash)
                Spacer()
                Text(L("{0} of {1} settings passed",map.usable,map.total))
                    .foregroundStyle(map.usable==map.total ? DeskColor.accent:DeskColor.amber)
            }.font(.system(size:12,weight:.medium))
            HStack(spacing:12) {
                Picker(L("Input and edge"),selection:$section) {
                    ForEach(map.sections.indices,id:\.self) { i in
                        let s=map.sections[i]
                        Text(verbatim:map.card+String(s.input)+(s.rising ? " ↑":" ↓")).tag(i)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width:226)
                Text(verbatim:"\(group.usable) / \(group.total)").font(mono(12,.medium))
                    .foregroundStyle(group.usable==group.total ? color:DeskColor.amber)
                Spacer()
                Picker(L("Displayed quantity"),selection:$metric) {
                    ForEach(Metric.allCases,id:\.self){ option in
                        Text(option.name).tag(option)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width:462)
            }
            matrix
            selection
            Text(map.archived
                 ? L("Saved values at zero offset and trigger. The card label cannot verify the physical module. No settings will be applied.")
                 : L("Preview at zero offset and trigger. Selecting a cell leaves the input, trigger and acquisition settings unchanged."))
                .font(.caption).foregroundStyle(DeskColor.muted)
                .fixedSize(horizontal:false,vertical:true)
        }
    }

    private var matrix:some View {
        VStack(spacing:3) {
            HStack(spacing:4) {
                Text(L("Input range · Vpp")).frame(width:153,alignment:.leading)
                ForEach(DeskCalibrationMap.ranges,id:\.self) { span in
                    Text(verbatim:TomicProfile.spanV(span)).frame(maxWidth:.infinity)
                        .foregroundStyle(span==range ? color:DeskColor.muted)
                }
            }.frame(height:20).font(mono(11,.semibold)).foregroundStyle(DeskColor.muted)
            ForEach(group.rows.indices,id:\.self) { i in
                if i>0 && i%3==0 {Rectangle().fill(DeskColor.line).frame(height:1).padding(.vertical,1)}
                let line=group.rows[i]
                HStack(spacing:4) {
                    HStack(spacing:3) {
                        Text(verbatim:title(line)).font(mono(11,.medium))
                        Spacer(minLength:0)
                        Text(band(line)).font(.system(size:11))
                    }
                    .frame(width:153,alignment:.leading)
                    .foregroundStyle(row==i ? color:DeskColor.muted)
                    ForEach(DeskCalibrationMap.ranges,id:\.self) { span in
                        cell(line,i,span)
                    }
                }
            }
        }
        .padding(11).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
    }
    @ViewBuilder private func cell(_ line:DeskCalibrationMap.Row,_ i:Int,_ span:Int) -> some View {
        if let cell=line.cells[span] {
            let chosen=i==row && span==range
            let foreground=cell.values==nil ? DeskColor.amber:color
            let value=cell.values.map(metric.display) ?? "!"
            let label=[title(line),band(line),TomicProfile.spanV(span)+" Vpp"].joined(separator:" · ")
            let spoken=metric.name+" "+(cell.values==nil ? L("Review required"):value)
            let ink:Color=chosen ? DeskColor.background:foreground
            let tint:Color=chosen ? foreground:foreground.opacity(0.085)
            let font=mono(11,chosen ? Font.Weight.bold:Font.Weight.medium)
            Button { row=i;range=span } label:{
                Text(verbatim:value).font(font).foregroundColor(ink)
                    .frame(maxWidth:.infinity,minHeight:22)
                    .background(tint,in:RoundedRectangle(cornerRadius:4))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(verbatim:label))
            .accessibilityValue(Text(verbatim:spoken))
            .accessibilityAddTraits(chosen ? AccessibilityTraits.isSelected:[])
        } else {
            Text(verbatim:"—").font(mono(10)).foregroundStyle(DeskColor.muted.opacity(0.48))
                .frame(maxWidth:.infinity,minHeight:22).help(L("Unsupported range for this impedance"))
        }
    }

    private func measure(_ label:String,_ value:String,_ detail:String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(label).font(.caption).foregroundStyle(DeskColor.muted)
            Text(verbatim:value).font(mono(14,.semibold))
            Text(verbatim:detail).font(mono(11)).foregroundStyle(DeskColor.muted)
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    @ViewBuilder private var selection:some View {
        let selected=group.rows[row]
        if let entry=selected.cells[range] {
            VStack(alignment:.leading,spacing:8) {
                HStack(spacing:10) {
                    Text(verbatim:name).font(mono(14,.bold)).foregroundStyle(color)
                    Text(direction)
                    Text(verbatim:title(selected))
                    Text(verbatim:TomicProfile.spanV(range)+" Vpp")
                    Text(band(selected))
                    Spacer()
                    if selected.ac && selected.ohm==1_000_000 {
                        Text(L("AC uses the DC coefficients")).foregroundStyle(DeskColor.muted)
                    }
                }.font(.system(size:12,weight:.medium))
                if let v=entry.values {
                    HStack(spacing:12) {
                        measure(L("Estimated span"),String(format:"%.7g mV",v.spanMV),metricStep(v.stepUV))
                        measure(L("Estimated center"),number(v.centerMV),"DAC "+String(v.centerDAC))
                        measure(L("Trigger level"),number(v.triggerMV),"DAC "+String(v.triggerDAC))
                        measure(L("Rearm level"),number(v.rearmMV),"DAC "+String(v.rearmDAC))
                    }.textSelection(.enabled)
                } else {
                    ScrollView {
                        let problems=SD200AnalogControls.issues(entry.issues)
                        VStack(alignment:.leading,spacing:4) {
                            if problems.isEmpty {Text(L("No usable calibration coefficients for this combination."))}
                            ForEach(problems,id:\.self) {Text($0)}
                        }
                        .font(.caption).foregroundStyle(DeskColor.amber)
                        .frame(maxWidth:.infinity,alignment:.leading)
                    }.frame(height:52)
                }
            }.padding(12)
                .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
        }
    }

    private func number(_ mv:Double)->String {String(format:"%.6g mV",mv)}
    private func metricStep(_ uv:Double)->String {L("{0} µV/code",String(format:"%.6g",uv))}
}
