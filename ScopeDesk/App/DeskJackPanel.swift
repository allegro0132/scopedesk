import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Deliberately local to the SMB sheet. Both jacks show the same plan.
struct DeskClockPreview:View {
    @Binding var draft:DeskClockLayout
    private var tint:Color {
        if draft.conflict {return DeskColor.amber}
        return draft.result == .testedSetup ? DeskColor.accent:DeskColor.muted
    }
    private var message:String {
        switch draft.result {
        case .testedSetup:return L("The driver uses PXI_Clk10 as a shared reference. ADC phase alignment is unverified.")
        case .sharedControl:return L("PXI_Clk10 and CLK OUT share a control bit. This combination is unavailable.")
        case .twoInputsOnOneJack:return L("CLK IN has one socket. Choose either a reference or a sample clock.")
        case .unverifiedExport:return L("CLK OUT has a reference selector. Output from this source has not been verified.")
        case .unverifiedClock:return L("Preview only. This clock source has not been verified on the connected cards.")
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:8) {
                Label(L("Clock routing preview"),systemImage:"arrow.triangle.branch")
                    .font(.callout.weight(.semibold))
                Spacer()
                Text(L("Preview only")).font(.caption).foregroundStyle(DeskColor.muted)
                Button(L("Reset preview")) {draft=DeskClockLayout()}
                    .controlSize(.small).disabled(draft==DeskClockLayout())
                    .accessibilityIdentifier("desk.clock.reset")
            }
            Grid(alignment:.leading,horizontalSpacing:11,verticalSpacing:8) {
                GridRow {
                    Text(L("Reference clock")).font(.callout)
                    Picker(L("Reference clock source"),selection:$draft.reference) {
                        Text(verbatim:"PXI_Clk10").tag(DeskClockLayout.Reference.backplane)
                        Text(L("Onboard")).tag(DeskClockLayout.Reference.board)
                        Text(verbatim:"CLK IN").tag(DeskClockLayout.Reference.jack)
                    }
                    .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("desk.clock.reference")
                    link(draft.reference == .jack && draft.sample == .jack)
                    node("REF")
                    link(draft.result == .sharedControl,live:draft.export)
                    Toggle(isOn:$draft.export) {Text(verbatim:"CLK OUT").font(mono(12,.semibold))}
                        .toggleStyle(.switch).controlSize(.small)
                        .accessibilityLabel(L("Preview reference output"))
                        .accessibilityIdentifier("desk.clock.export")
                }
                GridRow {
                    Text(L("Sample clock")).font(.callout)
                    Picker(L("Sample clock source"),selection:$draft.sample) {
                        Text(L("Internal")).tag(DeskClockLayout.Sample.internalSource)
                        Text(verbatim:"CLK IN").tag(DeskClockLayout.Sample.jack)
                    }
                    .pickerStyle(.segmented).labelsHidden().accessibilityIdentifier("desk.clock.sample")
                    link(draft.reference == .jack && draft.sample == .jack)
                    node("CLK")
                    link(false)
                    Text(verbatim:"CH0 + CH1").font(mono(12,.semibold)).foregroundStyle(DeskColor.muted)
                }
            }
            HStack(alignment:.firstTextBaseline,spacing:7) {
                Image(systemName:draft.conflict ? "exclamationmark.triangle":"info.circle")
                Text(message).font(.callout).fixedSize(horizontal:false,vertical:true)
            }
            .foregroundStyle(tint)
            .accessibilityElement(children:.combine)
        }
        .padding(12).background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
    }
    private func link(_ conflict:Bool,live:Bool=true)->some View {
        Image(systemName:conflict ? "xmark.circle":live ? "arrow.right":"minus")
            .foregroundStyle(conflict ? DeskColor.amber:live ? DeskColor.accent:DeskColor.muted)
            .frame(width:18).accessibilityHidden(true)
    }
    private func node(_ name:String)->some View {
        Text(verbatim:name).font(mono(12,.semibold)).frame(width:47,height:24)
            .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:5))
            .overlay(RoundedRectangle(cornerRadius:5).stroke(DeskColor.line))
    }
}

/// SMB pins are deliberately separate from the analog input editor.
/// Inspecting them cannot change the active relay, reference or trigger.
struct DeskJackPanel:View {
    @ObservedObject var desk:DeskModel
    let selection:DeskSMBSelection
    @Environment(\.dismiss) private var dismiss
    @State private var choice:DeskSMBJack
    @State private var clocks=DeskClockLayout()
    @State private var loopbackChecked=false
    @State private var outputFactor=1
    @State private var job:DeskProbeJob?
    @State private var result:DeskProbeResult?
    @State private var failed=false

    init(desk:DeskModel,selection:DeskSMBSelection,measured:DeskProbeResult?=nil,initialFactor:Int=1) {
        self.desk=desk
        self.selection=selection
        _choice=State(initialValue:selection.jack)
        _outputFactor=State(initialValue:initialFactor)
        _result=State(initialValue:measured)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack(spacing:10) {
                Text(verbatim:"PXIe-5160").font(mono(18,.bold))
                if let slot=selection.slot {Text(verbatim:slot).font(mono(15,.bold)).foregroundStyle(DeskColor.accent)}
                if let port=selection.endpoint.port {Text(L("Port {0}",port)).foregroundStyle(DeskColor.muted)}
                Spacer()
                if choice != .pfi1 || selection.slot==nil {
                    Text(L("SMB · view only")).font(.caption.bold()).foregroundStyle(DeskColor.muted)
                }
                Button(L("Done")) {end()}.keyboardShortcut(.cancelAction)
            }
            HStack(spacing:7) {
                ForEach(DeskSMBJack.allCases) { pin in
                    let chosen=choice==pin
                    Button {
                        if !chosen {job?.stop();job=nil;choice=pin}
                    } label:{
                        HStack(spacing:8) {
                            Image(systemName:pin.clock ? "clock":"bolt.horizontal.circle")
                            Text(verbatim:pin.rawValue).font(mono(13,.semibold))
                        }
                        .foregroundStyle(chosen ? DeskColor.background:DeskColor.muted)
                        .frame(maxWidth:.infinity,minHeight:35)
                        .background(chosen ? DeskColor.accent:DeskColor.well,in:RoundedRectangle(cornerRadius:7))
                    }
                    .buttonStyle(.plain).help(pin.purpose)
                    .accessibilityAddTraits(chosen ? .isSelected:[])
                }
            }
            Text(choice.purpose).font(.system(size:17,weight:.semibold))
            if choice == .pfi1,let result,let trace=result.trace {
                DeskProbePlot(trace:trace).id(result.probe.retainedSHA256)
            } else {details}
            if choice.clock && selection.slot != nil {DeskClockPreview(draft:$clocks)}
            if choice == .pfi1,let slot=selection.slot {
                if result==nil && job==nil {output(slot)}
                DeskDivider()
                analysis(slot)
            } else {
                Text(L("Keep this jack disconnected during internal tests."))
                    .font(.callout).foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
            }
        }
        .foregroundStyle(DeskColor.ink)
        .padding(22).frame(width:730)
        .background(DeskColor.panel)
        .tint(DeskColor.accent)
        .task(id:job?.id) {await run()}
        .onChange(of:choice) {_ in loopbackChecked=false}
        .onChange(of:outputFactor) {_ in loopbackChecked=false}
        .onChange(of:desk.hardware?.cards) {_ in loopbackChecked=false}
        .onDisappear {job?.stop()}
        .onChange(of:selection.current(in:desk.devices)) { valid in if !valid {end()} }
    }

    @ViewBuilder private var details:some View {
        switch choice {
        case .clockIn:
            row(L("External reference"),"10 MHz  ·  ±25 ppm")
            row(L("External sample clock"),"1.25–2.5 GHz")
            row(L("Input"),"AC  ·  50 Ω")
        case .clockOut:
            row(L("Output"),"3.3 V CMOS  ·  50 Ω")
            Text(L("This jack exports a reference clock. It does not carry ADC samples."))
                .foregroundStyle(DeskColor.muted)
        case .pfi0,.pfi1:
            if choice == .pfi1 {
                HStack(alignment:.center,spacing:18) {
                    DeskProbeTiming().frame(width:280,height:72)
                    VStack(alignment:.leading,spacing:7) {
                        Text(L("Nominal timing · no measurement")).font(.caption.weight(.medium)).foregroundStyle(DeskColor.muted)
                        Text(verbatim:"1 kHz   ·   50%   ·   1 ms").font(mono(15,.semibold))
                        Text(verbatim:"3.3 V CMOS   ·   50 Ω   ·   ±10 mA").font(mono(12)).foregroundStyle(DeskColor.muted)
                    }
                }
                .padding(12).frame(maxWidth:.infinity,alignment:.leading)
                .background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
                Text(L("50 Ω is the nominal output impedance. Do not connect this output directly to a 50 Ω input."))
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
            } else {
                row(L("Digital trigger input"),"10 kΩ  ·  ≤25 MHz")
                row(L("Event output"),"3.3 V CMOS  ·  ≤25 MHz")
                Text(L("Probe compensation is available on PFI 1 only.")).foregroundStyle(DeskColor.muted)
            }
        }
    }

    private func row(_ label:String,_ value:String)->some View {
        HStack {
            Text(label).foregroundStyle(DeskColor.muted)
            Spacer()
            Text(verbatim:value).font(mono(13,.semibold))
        }
    }

    private func end() {job?.stop();job=nil;dismiss()}

    @ViewBuilder private func output(_ slot:String)->some View {
        #if PXIE_NATIVE_DESK
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Label(L("PFI 1 · timed loopback"),systemImage:"waveform.path").font(.headline)
                Spacer()
                Picker(L("Wiring"),selection:$outputFactor) {
                    Text(L("Coax 1×")).tag(1)
                    Text(verbatim:"P6139B 10×").tag(10)
                }.labelsHidden().pickerStyle(.segmented).frame(width:248)
            }
            if let plan=desk.probePlan(selection,factor:outputFactor) {
                let band=plan.target.cards.first?.probe["AnalogBandwidthMHz"] ?? 20
                Text(verbatim:"\(outputFactor==10 ? 1:10) Vpp   ·   1 MΩ   ·   DC   ·   \(band) MHz").font(mono(12))
                Text(outputFactor==10
                    ? L("Use a P6139B 10× probe on the same card or leave PFI 1 open. Connect ground first. No direct cable, external source or terminator.")
                    : L("Use one SMB–BNC cable from PFI 1 to CH 0 or CH 1 on the same card, or leave the output open. Remove other sources and terminators."))
                    .font(.callout).fixedSize(horizontal:false,vertical:true)
                HStack {
                    Toggle(L("I checked the cable and high impedance"),isOn:$loopbackChecked).toggleStyle(.checkbox)
                    Spacer()
                    Button(L("Output 64 ms and capture · {0}",slot)) {
                        guard loopbackChecked,choice == .pfi1,desk.probePlan(selection,factor:outputFactor) != nil else {return}
                        loopbackChecked=false
                        desk.captureProbe(selection,factor:outputFactor)
                        end()
                    }.buttonStyle(.borderedProminent).disabled(!loopbackChecked)
                }
                Text(L("One second in RAM. The driver releases PFI 1 before DMA resumes."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            } else {
                Text(outputFactor==10
                    ? L("Disconnect cables for setup. Prepare both cards at 1 Vpp, DC, 1 MΩ, both at 20 or both at 300 MHz. Use P6139B 10× only. Capture A before B. Requires signed v292 or later.")
                    : L("Keep cables disconnected for setup. Prepare both cards at 10 Vpp, 20 MHz, DC, 1 MΩ. Capture A first, then B. Requires the signed v291 host or later."))
                    .font(.callout).fixedSize(horizontal:false,vertical:true).foregroundStyle(DeskColor.muted)
            }
        }.padding(12).background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
        #else
        Text(L("Open the signed PXIeHost to use the PFI 1 loopback. Keep cables disconnected for setup."))
            .font(.callout).foregroundStyle(DeskColor.muted)
        #endif
    }

    @ViewBuilder private func analysis(_ slot:String)->some View {
        HStack(spacing:9) {
            Label(L("Stream · card {0}",slot),systemImage:"waveform").font(.headline)
            Spacer()
            if result != nil {Button(L("Back to wiring")) {result=nil;loopbackChecked=false}}
            if let job {
                Button(L("Stop analysis")) {job.stop();self.job=nil}
            } else {
                if let source=DeskProbeSource(desk.sdRecording,card:slot) {
                    Button(L("Check open stream")) {start(source)}.help(source.label)
                }
                Button {choose(slot)} label:{Label(L("Choose recording…"),systemImage:"folder")}
            }
        }
        if let job {
            DeskProbeProgress(job:job)
        } else if let result {
            DeskProbeTable(result:result)
        } else {
            if failed {
                Text(L("Cannot verify the stream for card {0}. Check the card selection and both members of a pair.",slot))
                    .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
            }
            Text(L("Check the open RAM recording or choose a saved .pxstream or AB.pxduo. The displayed waveform stays open."))
                .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
        Text(L("Scan the recorded ADC columns using nominal time. This does not enable PFI or verify the source, timebase, or input mapping."))
            .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
    }

    private func choose(_ slot:String) {
        let dialog=NSOpenPanel()
        dialog.allowedContentTypes=["pxstream","pxduo"].compactMap {UTType(filenameExtension:$0)}
        if let folder=desk.sdFolder {dialog.directoryURL=folder}
        guard dialog.runModal() == .OK,let url=dialog.url else {return}
        guard let source=DeskProbeSource(url,card:slot) else {result=nil;failed=true;return}
        start(source)
    }

    private func start(_ source:DeskProbeSource) {
        guard selection.current(in:desk.devices),choice == .pfi1,selection.slot==source.card,job==nil else {return}
        failed=false
        result=nil
        job=DeskProbeJob(source)
    }

    @MainActor private func run()async {
        guard let running=job else {return}
        let worker=Task.detached(priority:.utility) {try running.read()}
        let reply=await withTaskCancellationHandler {
            await worker.result
        } onCancel:{
            running.stop()
            worker.cancel()
        }
        guard !Task.isCancelled,job?.id==running.id,selection.current(in:desk.devices) else {return}
        switch reply {
        case .success(let value): result=value
        case .failure: failed=true
        }
        job=nil
    }
}

/// Two ideal periods, without an amplitude scale or simulated ADC data.
private struct DeskProbeTiming:View {
    var body:some View {
        GeometryReader { bounds in
            let w=bounds.size.width/4
            let h=bounds.size.height-22
            Path { path in
                for i in 0...4 {
                    path.move(to:CGPoint(x:CGFloat(i)*w,y:0))
                    path.addLine(to:CGPoint(x:CGFloat(i)*w,y:h))
                }
            }.stroke(DeskColor.muted.opacity(0.45),style:StrokeStyle(lineWidth:1,dash:[3,3]))
            Path { path in
                path.move(to:CGPoint(x:0,y:h-5))
                for i in 0..<4 {
                    let y=i.isMultiple(of:2) ? CGFloat(5):h-5
                    path.addLine(to:CGPoint(x:CGFloat(i)*w,y:y))
                    path.addLine(to:CGPoint(x:CGFloat(i+1)*w,y:y))
                }
                path.addLine(to:CGPoint(x:w*4,y:5))
            }.stroke(DeskColor.accent,style:StrokeStyle(lineWidth:2,lineJoin:.round))
            ForEach(0..<3) { i in
                Text(verbatim:String(i)+" ms").font(mono(10)).foregroundStyle(DeskColor.muted)
                    .position(x:w*CGFloat(2*i)+CGFloat(1-i)*14,y:h+12)
            }
        }.accessibilityHidden(true)
    }
}

private struct DeskProbeProgress:View {
    let job:DeskProbeJob
    var body:some View {
        TimelineView(.periodic(from:.now,by:0.15)) { _ in
            let state=job.check.snapshot
            let counts=job.groups
            VStack(alignment:.leading,spacing:8) {
                HStack {
                    Text(job.source.label).font(mono(12)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let (n,total)=counts {
                        Text(L("ADC groups · {0} / {1}",n,total))
                    } else if case .frames(let card,let n,let total)=state.stage {
                        Text(L("Card {0} · frames {1} / {2}",card,n,total))
                    } else {
                        Text(L("Checking the recording…"))
                    }
                }.font(.caption.monospacedDigit())
                if let (n,total)=counts {
                    ProgressView(value:Double(n),total:Double(total))
                } else if let pass=state.count {
                    ProgressView(value:Double(pass.done),total:Double(pass.total))
                } else {ProgressView().progressViewStyle(.linear)}
            }
        }
    }
}

/// Five milliseconds of actual ADC values. Each horizontal screen column
/// retains both extrema so a short transient is not hidden by decimation.
struct DeskProbePlot:View {
    let trace:DeskProbeTrace
    @State private var selected:Int?
    @State private var legacyFactor=1

    private var lane:Int {selected ?? trace.matched.first ?? 0}
    private var color:Color {DeskColor.trace("L"+String(lane))}
    private var scale:CenteredLevels.Scale? {trace.scales?.first {$0.columns.contains(lane)}}
    private var factor:Int {trace.probeX ?? legacyFactor}
    private func tick(_ value:Double)->String {
        guard let scale else {return String(format:"%.0f",value)}
        let mv=value*scale.mvPerCode+scale.zeroMV
        return abs(mv)<1000 ? String(format:"%.1f mV",mv):String(format:"%.2f V",mv/1000)
    }
    private func plot(_ values:[Int16])->some View {
        let a=Double(values.min() ?? 0),b=Double(values.max() ?? 0)
        let pad=max(4,(b-a)*0.12),bottom=a-pad,top=b+pad
        let ink=color
        return HStack(spacing:7) {
            VStack(alignment:.trailing) {
                Text(verbatim:tick(top))
                Spacer()
                Text(verbatim:tick((top+bottom)/2))
                Spacer()
                Text(verbatim:tick(bottom))
            }.font(mono(10)).foregroundStyle(DeskColor.muted).frame(width:70,alignment:.trailing)
            Canvas { context,size in
                let w=size.width,h=size.height
                var graticule=Path()
                for i in 0...10 {
                    let x=w*CGFloat(i)/10
                    graticule.move(to:CGPoint(x:x,y:0))
                    graticule.addLine(to:CGPoint(x:x,y:h))
                }
                for i in 0...4 {
                    let y=h*CGFloat(i)/4
                    graticule.move(to:CGPoint(x:0,y:y))
                    graticule.addLine(to:CGPoint(x:w,y:y))
                }
                context.stroke(graticule,with:.color(DeskColor.line),lineWidth:1)
                let n=max(1,min(values.count,Int(w*2)))
                func y(_ code:Int16)->CGFloat {h*CGFloat((top-Double(code))/(top-bottom))}
                var path=Path()
                for i in 0..<n {
                    let chunk=values[(i*values.count/n)..<((i+1)*values.count/n)]
                    guard let first=chunk.first,let last=chunk.last,
                          let low=chunk.min(),let high=chunk.max() else {continue}
                    let x=w*(CGFloat(i)+0.5)/CGFloat(n)
                    let p=CGPoint(x:x,y:y(first))
                    if i==0 {path.move(to:p)} else {path.addLine(to:p)}
                    path.addLine(to:CGPoint(x:x,y:y(low)))
                    path.addLine(to:CGPoint(x:x,y:y(high)))
                    path.addLine(to:CGPoint(x:x,y:y(last)))
                }
                context.stroke(path,with:.color(ink),lineWidth:1.25)
            }
        }
        .frame(height:110)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel(L("Recorded ADC waveform · L{0} · 5 ms",lane))
    }

    @ViewBuilder private func readout(_ level:DeskProbeTrace.Level) -> some View {
        HStack(spacing:8) {
            Text(verbatim:String(format:"%.2f mVpp",level.spanMV)).foregroundStyle(color)
            if factor==10 {
                Text(verbatim:String(format:"≈ %.3f Vpp  ·  10×",level.spanMV/100)).foregroundStyle(DeskColor.accent)
            }
        }.font(mono(12,.semibold))
        Text(L("Early vs late · high {0}% · low {1}% · {2} cycles",
               String(format:"%+.2f",level.risingPercent),String(format:"%+.2f",level.fallingPercent),level.cycles))
            .font(.caption).monospacedDigit().foregroundStyle(DeskColor.muted)
            .help(L("Mean at 4–24 µs compared with 400–450 µs after each edge, as a fraction of late plateau separation."))
    }

    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:6) {
                Picker("ADC",selection:Binding(get:{lane},set:{selected=$0})) {
                    ForEach(0..<4,id:\.self) { i in
                        Text(verbatim:"L"+String(i)+(trace.matched.contains(i) ? " •":"")).tag(i)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(maxWidth:236)
                Spacer(minLength:1)
                if trace.probeX==nil && trace.levels[lane] != nil {
                    Picker(L("Display ratio"),selection:$legacyFactor) {
                        Text(verbatim:"1×").tag(1)
                        Text(verbatim:"10×").tag(10)
                    }.labelsHidden().pickerStyle(.segmented).frame(width:95)
                    .help(L("The original recording has no probe ratio. Only the displayed estimate changes."))
                } else if trace.probeX==10 {
                    Text(verbatim:"P6139B 10×").font(mono(10,.semibold))
                }
            }
            plot(trace.columns[lane])
            HStack {
                Text(scale==nil ? L("ADC codes"):L("Input estimate"))
                Spacer()
                Text(verbatim:"\(trace.rangeMV/1000) Vpp · \(trace.bandMHz) MHz · 500 µs/div")
            }.font(mono(10)).foregroundStyle(DeskColor.muted)
            if let level=trace.levels[lane] {readout(level)}
        }.padding(10).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
    }
}

struct DeskProbeTable:View {
    let result:DeskProbeResult
    @State private var copied:Bool?
    private func decimal(_ number:Double?,scale:Double=1)->String {
        guard let number else {return "—"}
        return String(format:"%.3f",number*scale)
    }
    var body:some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(spacing:10) {
                Text(verbatim:result.source.label).font(mono(12))
                    .lineLimit(1).truncationMode(.middle)
                if result.fixture {Text(L("Test fixture")).foregroundStyle(DeskColor.amber)}
                Spacer()
                if let copied {Text(copied ? L("Square wave CSV copied."):L("Couldn’t copy square wave CSV.")).font(.caption)}
                Button(L("Copy square wave CSV")) {
                    let board=NSPasteboard.general
                    board.clearContents()
                    copied=board.setString(result.probe.csv(card:result.source.card),forType:.string)
                }.controlSize(.small)
            }
            if let burst=result.burst {
                let hits=burst.matchedLanes.map{"L"+String($0)}.joined(separator:" · ")
                Label(hits.isEmpty ? L("No ADC column followed the output gate"):
                        L("Quiet before and after · matched {0}",hits),systemImage:"waveform.path")
                    .foregroundStyle(hits.isEmpty ? DeskColor.amber:DeskColor.accent)
                Text(L("The table and CSV cover 50 ms inside the burst. Both quiet windows are 50 ms."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
            }
            Grid(alignment:.leading,horizontalSpacing:16,verticalSpacing:8) {
                GridRow {
                    Text("ADC")
                    Text(L("Complete cycles"))
                    Text(L("Nominal Hz"))
                    Text(L("Duty %"))
                    Text(L("1 kHz check"))
                }.font(.caption.bold()).foregroundStyle(DeskColor.muted)
                ForEach(result.probe.lanes,id:\.lane) { lane in
                    GridRow {
                        Text(verbatim:"L"+String(lane.lane)).foregroundStyle(DeskColor.trace("L"+String(lane.lane)))
                        Text(verbatim:String(lane.completeCycles))
                        Text(verbatim:decimal(lane.nominalHz))
                        Text(verbatim:decimal(lane.dutyFraction,scale:100))
                        Text(lane.candidate ? L("Matches 1 kHz"):lane.deskReason?.deskExplanation ?? "—")
                            .font(.system(size:12,weight:.medium))
                            .foregroundStyle(lane.candidate ? DeskColor.accent:DeskColor.muted)
                            .help(lane.reasons.map(\.deskExplanation).joined(separator:" · "))
                    }.font(mono(12))
                }
            }
            .padding(12).frame(maxWidth:.infinity,alignment:.leading)
            .background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
        }
    }
}
