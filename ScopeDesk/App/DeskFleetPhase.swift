#if os(macOS)
import AppKit
import SwiftUI

struct DeskFleetClock:View {
    let clock:FleetClock
    @State private var visible=false
    var body:some View {
        Button {visible=true} label:{Label(L("Trigger timing"),systemImage:"timer")}
            .popover(isPresented:$visible) {DeskFleetTimingReport(clock:clock)}
    }
}

struct DeskFleetTimingReport:View {
    let clock:FleetClock
    @State private var segment=0
    var body:some View {
        VStack(alignment:.leading,spacing:13) {
            Text(L("Trigger timing")).font(.title3.bold())
            HStack {
                Label(clock.reference,systemImage:"clock")
                Spacer()
                Text(verbatim:"P\(clock.sourcePort) → \(clock.route)")
            }.monospacedDigit().foregroundStyle(DeskColor.accent)
            if let pulse=clock.pulseWritesUS {
                Text(L("One shared start · Host pulse write interval {0} µs",pulse))
                Text(L("Time from listener arm to pulse request")).foregroundStyle(DeskColor.muted)
            }
            if let t=clock.nominalTickPS,let worst=clock.maxIntervalSpreadTicks,
               let events=clock.members.first?.elapsedTicks {
                Text(L("{0} event intervals · Largest spread {1} ticks · {2} ps per tick",
                       clock.intervalCount,String(worst),t))
                HStack {
                    Picker(L("Segment"),selection:$segment) {
                        ForEach(events.indices,id:\.self) {i in Text(String(i+1)).tag(i)}
                    }.frame(width:130)
                    Spacer()
                    Text(L("Elapsed ticks from segment 1 · Difference from source"))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                }.onAppear {segment=events.count-1}
            }
            ScrollView {
                LazyVStack(spacing:8) {
                    ForEach(clock.members,id:\.port) {entry in
                        HStack {
                            Text(verbatim:"P\(entry.port)").bold()
                            if entry.port==clock.sourcePort {Text(L("Trigger source")).foregroundStyle(DeskColor.accent)}
                            Spacer()
                            if let us=entry.armedBeforePulseUS {Text(verbatim:"\(us) µs")}
                            if let ticks=entry.elapsedTicks,let errors=entry.elapsedMinusSourceTicks,
                               ticks.indices.contains(segment) {
                                Text(verbatim:String(ticks[segment]))
                                Text(verbatim:String(format:"%+lld",errors[segment]))
                                    .frame(width:55,alignment:.trailing)
                            }
                        }.monospacedDigit().padding(10).background(DeskColor.well,in:RoundedRectangle(cornerRadius:7))
                    }
                }
            }.frame(height:CGFloat(min(6,clock.members.count))*50)
            Text(L("These checks establish trigger order or event spacing. ADC sampling phase remains unverified."))
                .font(.caption).fixedSize(horizontal:false,vertical:true).foregroundStyle(DeskColor.muted)
        }.padding(18).frame(width:530).background(DeskColor.panel).foregroundStyle(DeskColor.ink)
    }
}

/// A read-only measurement on a sealed group or a single shared segment.
/// A fresh choice of inputs invalidates all fits.
struct DeskFleetPhase:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    let capture:FleetDeskew.Source
    var remembered:Binding<FleetDeskew?>?
    @Environment(\.dismiss) private var dismiss
    @State private var choices=[FleetBinding:Int]()
    @State private var result:FleetDeskew?
    @State private var message:String?
    @State private var exported:URL?
    @State private var peer=1
    @State private var aligned=true
    @State private var selected=Set<FleetBinding>()
    @State private var page=0
    @State private var periodic=false
    @State private var frequency="100"
    @State private var checking:Task<FleetDeskew,Error>?
    @State private var checkedSegments=0
    @State private var showReport=false
    private var solo:Bool {capture.module != nil}
    private var minimumInputs:Int {solo ? 1:2}
    private var toneHz:Double? {
        guard let mhz=Double(frequency.trimmingCharacters(in:.whitespaces).replacingOccurrences(of:",",with:".")),
              FleetTone.frequencies.contains(mhz*1e6) else {return nil}
        return mhz*1e6
    }
    private var pages:Int {capture.pageCount(periodic:periodic)}
    private var referencePage:Int {capture.referencePage(periodic:periodic)}
    private var inputs:[FleetBinding:Int] {
        Dictionary(uniqueKeysWithValues:selected.map {($0,choices[$0] ?? 0)})
    }
    private func invalidate() {
        result=nil
        message=nil
        exported=nil
        peer=1
    }

    var body:some View {
        VStack(alignment:.leading,spacing:14) {
            HStack {
                Label(solo ? L("ADC interleaving"):L("Compare modules and correct delay"),
                      systemImage:"waveform.path").font(.title2.bold())
                if let segment=capture.segment {Text(L("Segment {0}",segment+1)).foregroundStyle(DeskColor.muted)}
                Spacer()
                Button(L("Done")) {dismiss()}.disabled(console.processing)
            }
            if capture.segment != nil {method}
            Text(solo ? L("Choose one ADC pair that captured a stable tone. Correct its offset, gain and timing in this segment only. No other module is required.") : periodic ?
                 L("Use one common tone. Phase includes the input paths and is known only within one cycle. A positive lag means the listener signal arrived later."):
                 L("Compare any inputs on the shared time axis. For delay measurement select the same broadband signal. The result includes probes and cables and applies only to this selection."))
                .fixedSize(horizontal:false,vertical:true).foregroundStyle(DeskColor.muted)
            ScrollView {
                VStack(spacing:8) {
                    ForEach(Array(capture.ids.enumerated()),id:\.element) {i,id in
                        row(id,i)
                    }
                }
            }.frame(maxHeight:min(CGFloat(capture.ids.count)*(periodic ? 64:56),192))
            HStack(spacing:12) {
                if capture.ids.count>8 {
                    Button(L("Select all")) {selected=Set(capture.ids);invalidate()}
                }
                Stepper(L("Page {0}/{1}",page+1,pages),value:$page,in:0...max(0,pages-1))
                    .fixedSize()
                Button(capture.segment==nil ? L("Latest page"):L("Reference page")) {page=referencePage}
                Spacer()
                Button(result != nil && aligned ? L("Inspect aligned traces"):L("Inspect original traces")) {
                    inspect()
                }.disabled(!(minimumInputs...8).contains(selected.count) || desk.locked || pages==0)
            }.disabled(console.processing)
            if selected.count>8 {
                Text(L("Select up to eight traces for the scope. Delay measurement and array export include every selected module."))
                    .foregroundStyle(DeskColor.muted)
            }
            if let result {comparison(result)}
            if let message {Text(message).foregroundStyle(DeskColor.amber).textSelection(.enabled)}
            if let url=exported {
                Label(url.lastPathComponent,systemImage:"checkmark.circle").foregroundStyle(DeskColor.accent)
            }
            HStack {
                Text(L("Software alignment only · Original codes preserved"))
                    .foregroundStyle(DeskColor.muted).font(.caption)
                Spacer()
                if console.processing {ProgressView().controlSize(.small)}
                if let result,result.periodic,result.segmentCount>1 {
                    if let series=result.series {
                        Button(L("Segment phase")) {showReport=true}
                            .popover(isPresented:$showReport) {DeskFleetPhaseReport(series:series)}
                    } else if let checking {
                        Text("\(checkedSegments)/\(result.segmentCount)").monospacedDigit()
                        Button(L("Cancel")) {checking.cancel()}
                    } else {
                        Button(L("Check all segments")) {verify(result)}.disabled(console.processing)
                            .help(L("Use only when every segment contains the same common tone."))
                    }
                }
                if let result {
                    Button(L("Export aligned arrays…")) {export(result)}
                        .disabled(console.processing)
                }
                Button(solo ? L("Measure interleaving"):(periodic ? L("Measure phase"):L("Measure delay"))) {measure()}
                    .buttonStyle(.borderedProminent)
                    .disabled(console.processing || selected.count<minimumInputs || (periodic && toneHz==nil))
            }
        }.padding(20).frame(width:820).background(DeskColor.panel)
            .interactiveDismissDisabled(console.processing)
            .onAppear {
                guard selected.isEmpty else {return}
                if let prior=remembered?.wrappedValue,prior.matchesBuffer(capture) {
                    choices=Dictionary(uniqueKeysWithValues:prior.lanes.map {($0.id,$0.input)})
                    selected=Set(choices.keys)
                    result=prior
                    periodic=prior.periodic
                    if let tone=prior.lanes.first?.tone {frequency=String(tone.requestedHz/1e6)}
                    page=capture.referencePage(periodic:prior.periodic)
                } else {
                    selected=Set(capture.ids.prefix(8))
                    periodic=solo
                    page=capture.referencePage(periodic:solo)
                }
            }
            .onDisappear {remembered?.wrappedValue=result}
    }

    private var method:some View {
        HStack(spacing:10) {
            if solo {Text(L("Input frequency"))}
            else {
                Picker(L("Measurement"),selection:Binding(get:{periodic},set:{v in
                    periodic=v
                    invalidate()
                    page=capture.referencePage(periodic:v)
                })) {
                    Text(L("Broadband delay")).tag(false)
                    Text(L("Common tone")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:275)
            }
            if periodic {
                TextField("2–500",text:Binding(get:{frequency},set:{frequency=$0;invalidate()}))
                    .textFieldStyle(.roundedBorder).frame(width:78)
                    .accessibilityLabel(L("Input frequency"))
                Text(verbatim:"MHz")
                if toneHz==nil {Text(verbatim:"2–500 MHz").foregroundStyle(DeskColor.amber)}
                Spacer()
                if let tone=result?.lanes.first?.tone {
                    Text(verbatim:String(format:"%.6f MHz",tone.measuredHz/1e6))
                        .monospacedDigit().foregroundStyle(DeskColor.accent)
                }
            }
        }.disabled(console.processing)
    }

    private func row(_ id:FleetBinding,_ i:Int) -> some View {
        HStack(spacing:12) {
            Toggle(id.label,isOn:Binding(get:{selected.contains(id)},set:{v in
                if v {selected.insert(id)} else {selected.remove(id)}
                invalidate()
            })).toggleStyle(.checkbox).disabled(i==0 || console.processing)
                .monospaced().bold().frame(width:72,alignment:.leading)
            Picker(id.label,selection:Binding(get:{choices[id] ?? 0},set:{v in
                choices[id]=v
                invalidate()
            })) {
                Text(capture.pairs[0]).tag(0)
                Text(capture.pairs[1]).tag(1)
            }.pickerStyle(.segmented).labelsHidden().frame(width:98)
                .disabled(console.processing || !selected.contains(id))
            if let tone=result?.lanes.first(where:{$0.id==id})?.tone {
                VStack(alignment:.leading,spacing:3) {
                    if solo {
                        Text(L("Odd/even offset {0} codes",String(format:"%+.3f",tone.pair.oddMinusEvenCode)))
                            .foregroundStyle(DeskColor.accent)
                    } else if i==0 {Text(L("Reference input")).foregroundStyle(DeskColor.accent)}
                    else {
                        Text(verbatim:String(format:"%+.3f°   %+.2f ps",tone.phaseLagDegrees,tone.delayPS))
                            .foregroundStyle(DeskColor.amber)
                    }
                    Text(L("Odd/even gain {0} · ADC skew {1} ps",
                           String(format:"%.5f",tone.pair.oddOverEven),String(format:"%+.2f",tone.pair.skewPS)))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                }.monospacedDigit()
                Spacer()
                if solo {
                    let peak=tone.validationChecks.map {abs($0.residualPair.skewPS)}.max() ?? 0
                    Text(L("Residual ADC skew ≤ {0} ps",String(format:"%.2f",ceil(peak*100)/100)))
                        .font(.caption).foregroundStyle(DeskColor.accent).monospacedDigit()
                } else if i>0 {
                    Text(L("Validation residual ≤ {0} ps",String(format:"%.2f",ceil(tone.residualPS*100)/100)))
                        .font(.caption).foregroundStyle(DeskColor.accent).monospacedDigit()
                }
            } else if solo {Text(L("ADC pair")).foregroundStyle(DeskColor.accent)}
            else if i==0 {Text(L("Reference input")).foregroundStyle(DeskColor.accent)}
            else if let result,let fit=result.lanes.first(where:{$0.id==id})?.fit {
                Text(String(format:"%+.4f Sa   %+.2f ps",fit.samples,fit.samples*result.periodPS))
                    .monospacedDigit()
                Spacer()
                Text(String(format:"ρ %.4f → %.4f",fit.originalCorrelation,fit.minimumCorrelation))
                    .monospacedDigit().foregroundStyle(DeskColor.accent)
                Text(L("Residual ≤ {0} Sa",String(format:"%.4f",fit.holdoutResidual)))
                    .monospacedDigit().foregroundStyle(DeskColor.muted)
            } else if selected.contains(id) {Text(L("Listener")).foregroundStyle(DeskColor.muted)}
            Spacer(minLength:0)
        }.lineLimit(1).padding(10).background(DeskColor.well,in:RoundedRectangle(cornerRadius:7))
    }

    private func comparison(_ value:FleetDeskew) -> some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(value.lanes[0].name).foregroundStyle(DeskColor.accent)
                if !solo {
                    Picker(L("Listener"),selection:$peer) {
                        ForEach(1..<value.lanes.count,id:\.self) {i in
                            Text(value.lanes[i].name).tag(i)
                        }
                    }.foregroundStyle(DeskColor.amber).frame(width:170)
                }
                Spacer()
                Picker(L("Display"),selection:$aligned) {
                    Text(L("Before correction")).tag(false)
                    Text(L("After correction")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width:240)
            }
            DeskFleetOverlay(profile:value,peer:peer,align:aligned).frame(height:periodic ? 116:160)
            Text(solo ? L("Normalized preview · Last validation window · ADC interleaving only"):
                 periodic ? L("Normalized preview · Last validation window · Interleaving and phase within one cycle"):
                 L("Normalized preview · 128 samples from the last validation window · Nominal timebase"))
                .foregroundStyle(DeskColor.muted).font(.caption)
        }
    }

    private func inspect() {
        guard !console.processing,let source=capture.module ?? capture.plan.source else {return}
        let fit=aligned ? result:nil
        let channels=inputs,group=selected,index=page,tone=periodic
        dismiss()
        desk.inspectModule(capture.plan,member:source) { [capture] in
            if let fit {return try fit.aligned(group,page:index)}
            return try capture.original(channels,page:index,periodic:tone)
        }
    }
    private func measure() {
        guard !console.processing,!periodic || toneHz != nil else {return}
        let inputs=inputs,group=selected,hz=periodic ? toneHz:nil
        console.processing=true
        message=nil
        exported=nil
        result=nil
        Task {
            defer {console.processing=false}
            do {
                result=try await Task.detached(priority:.userInitiated) { [capture] in
                    try FleetDeskew(capture,inputs:inputs,including:group,toneHz:hz)
                }.value
            } catch let e as FleetDeskew.Rejected {
                let issue:String
                if hz != nil {
                    switch e.reason {
                    case .signal:issue=L("No usable tone. Check frequency, amplitude and clipping.")
                    case .coherence,.ambiguous:issue=L("The selected ADCs do not share a stable tone.")
                    case .drift:issue=L("Phase or interleaving changed between windows.")
                    case .extent:issue=L("Insufficient data for four independent windows.")
                    }
                    message=e.id.label+" · "+issue
                    return
                }
                switch e.reason {
                case .drift:issue=L("Delay changes between windows.")
                case .signal:issue=L("Signal is flat, clipped or too small.")
                case .coherence:issue=L("No matching waveform in the search range.")
                case .ambiguous:issue=L("Multiple matching delays. Use a nonrepeating signal.")
                case .extent:issue=L("Delay exceeds the measurement range.")
                }
                message=e.id.label+" · "+issue
            } catch {message=L("Insufficient data for four independent windows.")}
        }
    }
    private func verify(_ value:FleetDeskew) {
        guard !console.processing else {return}
        console.processing=true
        checkedSegments=0
        message=nil
        exported=nil
        let task=Task.detached(priority:.userInitiated) {
            try value.checkingSegments {n in
                Task { @MainActor in checkedSegments=n }
            }
        }
        checking=task
        Task {
            defer {checking=nil;console.processing=false}
            do {
                let next=try await task.value
                guard !task.isCancelled else {return}
                result=next
                showReport=true
            } catch is CancellationError {
                return
            } catch let error as FleetDeskew.SegmentRejected {
                message=L("Segment {0} · {1} failed the common tone check.",error.segment,error.id.label)
            } catch {message=error.scopeDescription}
        }
    }
    private func export(_ profile:FleetDeskew) {
        guard !console.processing else {return}
        let panel=NSSavePanel()
        let segment=capture.segment.map {"-segment-\($0+1)"} ?? ""
        let suffix=solo ? "-"+profile.lanes[0].name+"-adc.pxalign":(profile.periodic ? "-tone.pxalign":".pxalign")
        panel.nameFieldStringValue="ScopeDesk-"+String(capture.plan.id.uuidString.prefix(8))+segment+suffix
        guard panel.runModal() == .OK,let path=panel.url else {return}
        let url=path.pathExtension.isEmpty ? path.appendingPathExtension("pxalign"):path
        console.processing=true
        message=nil
        exported=nil
        Task {
            defer {console.processing=false}
            do {
                try await Task.detached(priority:.utility) {_=try profile.export(url)}.value
                exported=url
            } catch {message=error.scopeDescription}
        }
    }
}

struct DeskFleetPhaseReport:View {
    let series:[FleetTone.Series]
    @State private var segment=0
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(L("Segment phase"),systemImage:"waveform").font(.title3.bold())
                Spacer()
                Picker(L("Segment"),selection:$segment) {
                    ForEach(0..<(series.first?.observations.count ?? 0),id:\.self) {i in
                        Text(String(i+1)).tag(i)
                    }
                }.frame(width:148)
            }
            Text(series.count==1 ? L("Check the same ADC pair across all segments. Each segment keeps its own correction."):
                 L("The phase check accounts for the sender’s fine trigger position and changes in the counter difference since segment 1. Each segment keeps its own correction."))
                .fixedSize(horizontal:false,vertical:true).foregroundStyle(DeskColor.muted)
            ScrollView {
                LazyVStack(spacing:8) {
                    ForEach(series,id:\.port) {item in
                        let row=item.observations[segment]
                        VStack(alignment:.leading,spacing:5) {
                            HStack {
                                Text(verbatim:"P\(item.port) · "+(item.input==0 ? "01":"23")).bold()
                                Spacer()
                                if item.consistent,let mean=item.meanLagPS,let peak=item.maxDeviationPS {
                                    if row.origin != nil {
                                        Text(L("Mean lag {0} ps · Max deviation {1} ps",
                                               String(format:"%+.2f",mean),String(format:"%.2f",peak)))
                                            .foregroundStyle(DeskColor.accent)
                                    } else {
                                        Text(series.count==1 ? L("ADC pair"):L("Reference input")).foregroundStyle(DeskColor.accent)
                                    }
                                } else {Text(L("Inconsistent segments")).foregroundStyle(DeskColor.amber)}
                            }
                            if row.origin != nil {
                                Text(L("Array lag {0} ps · Trigger term {1} ps · Adjusted lag {2} ps",
                                       String(format:"%+.2f",row.arrayLagPS),String(format:"%+.0f",row.geometryPS),
                                       String(format:"%+.2f",row.normalizedLagPS)))
                                    .font(.caption)
                            }
                            Text(L("Odd/even gain {0} · ADC skew {1} ps",
                                   String(format:"%.5f",row.pair.oddOverEven),String(format:"%+.2f",row.pair.skewPS)))
                                .font(.caption).foregroundStyle(DeskColor.muted)
                        }.monospacedDigit().padding(10).background(DeskColor.well,in:RoundedRectangle(cornerRadius:7))
                    }
                }
            }.frame(height:CGFloat(min(5,series.count))*87)
            Text(L("One cycle only. These data do not establish absolute delay or hardware clock phase."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }.padding(18).frame(width:540).background(DeskColor.panel).foregroundStyle(DeskColor.ink)
    }
}

struct DeskFleetOverlay:View {
    let profile:FleetDeskew
    let peer:Int
    let align:Bool
    var body:some View {
        Canvas {context,size in
            let hz=profile.lanes.first?.tone?.measuredHz ?? 100e6
            let n=max(128,4*Int(ceil(1.25e9/hz)))
            let start=profile.centers[3]-n/2-profile.margin
            for lane in (profile.lanes.count==1 ? [0]:[0,peer]) {
                guard let y=try? profile.page(lane,start:start,count:n,align:align) else {return}
                let mean=y.reduce(0,+)/Double(n)
                let peak=max(1,y.map {abs($0-mean)}.max() ?? 0)
                var path=Path()
                for (i,v) in y.enumerated() {
                    let point=CGPoint(x:size.width*Double(i)/Double(n-1),y:size.height*(0.5-0.44*(v-mean)/peak))
                    if i==0 {path.move(to:point)} else {path.addLine(to:point)}
                }
                let color=lane==0 ? DeskColor.accent:DeskColor.amber
                context.stroke(path,with:.color(color),style:StrokeStyle(lineWidth:1.4,dash:lane==0 ? []:[5,3]))
            }
        }.background(DeskColor.well,in:RoundedRectangle(cornerRadius:7))
    }
}
#endif
