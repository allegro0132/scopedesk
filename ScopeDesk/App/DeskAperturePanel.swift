import SwiftUI

struct DeskApertureButton:View {
    @ObservedObject var desk:DeskModel
    let source:SD200Recording
    @State private var show=false
    var body:some View {
        Button {show=true} label:{
            Label(L("Align"),systemImage:"waveform.badge.magnifyingglass")
        }.fixedSize().help(L("Measure interleave mismatch and align the recorded samples."))
        .accessibilityIdentifier("desk.aperture.open")
        .sheet(isPresented:$show) {DeskAperturePanel(desk:desk,source:source)}
    }
}

struct DeskAperturePanel:View {
    @ObservedObject var desk:DeskModel
    let source:SD200Recording
    @Environment(\.dismiss) private var dismiss
    @State private var input=0
    @State private var selected:Int
    private let selectedPage:Int
    private let pulse:Bool
    private let needsPulseHistory:Bool
    @State private var branch=0
    @State private var target="100"
    @State private var useThird=false
    @State private var useFifth=false
    @State private var reference:URL?
    @State private var display:ScopeFrame.FIRDisplay = .codes
    @State private var result:DeskAperture.Report?
    @State private var issue:String?
    @State private var job:UUID?
    @State private var done=0
    @State private var total=1
    @State private var saved:URL?
    @State private var saving:URL?
    private var paired:Bool { if case .joint=source {return true};return false }
    private var needsPilot:Bool { !paired && source.sections.count==1 }
    private var hz:Double? {
        if pulse {return needsPulseHistory ? nil:PulsePilot.hz}
        guard let value=Double(target),(2...500).contains(value) else {return nil}
        return value*1e6
    }
    init(desk:DeskModel,source:SD200Recording) {
        self.desk=desk
        self.source=source
        self.selectedPage=desk.sdPage
        if case .joint(let file,_)=source {
            let proof=(try? DeskProbeChain(file))?.note.oscillator
            let gated=file.header.source.pulseClock || proof?.observations.first?.hz==PulsePilot.hz
            pulse=gated
            needsPulseHistory=gated && proof?.verifiedAgainstPilot != true
        } else {pulse=false;needsPulseHistory=false}
        _selected=State(initialValue:source.sections.firstIndex(of:source.section) ?? 0)
    }

    init(desk:DeskModel,selection:DeskCorrected,stability:Bool=false) {
        if stability {_tab=State(initialValue:.stability)}
        self.desk=desk
        source=selection.source
        selectedPage=selection.page
        let report=selection.report
        pulse=report.pulse;needsPulseHistory=false
        _selected=State(initialValue:selection.slot)
        _input=State(initialValue:report.inputs.first?.last?.wholeNumberValue ?? 0)
        _target=State(initialValue:String(report.nominalHz/1e6))
        _branch=State(initialValue:report.alignment?.cycleBranch ?? 0)
        _useThird=State(initialValue:report.thirdHarmonic != nil)
        _useFifth=State(initialValue:report.thirdHarmonic?.fifth != nil)
        _reference=State(initialValue:selection.pilotURL)
        _result=State(initialValue:report)
        _display=State(initialValue:selection.display)
    }

    private func reset() {result=nil;issue=nil;saved=nil;tab=nil;cursor=nil}
    private func start(_ destination:URL?=nil) {
        if destination==nil {reset()}
        saving=destination
        done=0;total=1;job=UUID()
    }
    private func selectReference() {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=false
        panel.allowsMultipleSelection=false
        panel.directoryURL=source.file.deletingLastPathComponent().deletingLastPathComponent()
        panel.message=L("Select a full-rate pilot from this binding with the same front end.")
        guard panel.runModal() == .OK,let file=panel.url else {return}
        reset()
        reference=file==source.file ? nil:file
    }

    private func save() {
        let dialog=NSSavePanel()
        dialog.nameFieldStringValue="ScopeDesk-"+source.file.deletingPathExtension().lastPathComponent+".pxphase"
        dialog.canCreateDirectories=true
        if dialog.runModal() == .OK,let file=dialog.url {start(file)}
    }
    @MainActor private func run() async {
        guard let id=job,let f=hz else {return}
        let original=source, channel=input, turns=branch, destination=saving, ready=result
        let path=reference,third=useThird,fifth=useFifth
        let worker=Task.detached(priority:.userInitiated) { () throws -> DeskAperture.Report in
            if let destination,let ready {
                _=try DeskAperture.export(original,ready,to:destination)
                return ready
            }
            let pilot=try path.map{try SD200Recording.open($0)}
            return try DeskAperture.analyze(original,input:channel,hz:f,branch:turns,pilot:pilot,useThird:third,useFifth:fifth) { n,count in
                Task { @MainActor in
                    guard job==id else {return}
                    total=count;done=max(done,n)
                }
            }
        }
        let output=await withTaskCancellationHandler {await worker.result} onCancel:{worker.cancel()}
        guard !Task.isCancelled,job==id else {return}
        switch output {
        case .success(let report):
            result=report;saved=destination;issue=nil
            if !report.displays.contains(display) {display = .codes}
        case .failure(let error):issue=error.scopeDescription
        }
        job=nil
    }

    private func formatted(_ v:Double,_ digits:Int=2)->String {
        String(format:"%.*f",locale:Locale(identifier:"en_US_POSIX"),digits,v)
    }

    private func metric(_ label:String,_ value:String,_ detail:String,_ tint:Color)->some View {
        VStack(alignment:.leading,spacing:5) {
            Text(label).font(.callout).foregroundStyle(DeskColor.muted)
            Text(verbatim:value).font(mono(19,.semibold)).foregroundStyle(tint)
            Text(detail).font(.caption).foregroundStyle(DeskColor.muted)
        }.frame(maxWidth:.infinity,alignment:.leading)
            .padding(12).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
    }

    private func calibrationRow(_ input:String,_ k:Int,_ pair:InterleaveDSP.Pair,
                                _ before:[Double],_ after:[Double],harmonic:Int=1)->some View {
        GridRow {
            Text(verbatim:input+(harmonic>1 ? " · "+String(harmonic)+"×":"")).foregroundStyle(k==0 ? DeskColor.amber:DeskColor.blue)
            Text(verbatim:formatted(pair.oddOverEven,5))
            Text(verbatim:formatted(pair.skewPS,2)+" ps")
            // All fitted components share one DC calibration.
            Text(verbatim:harmonic>1 ? "—":formatted(pair.oddMinusEvenCode,3)+" code")
            Text(verbatim:before.indices.contains(k) ?
                formatted(before[k],1)+" dBc":"—").foregroundStyle(DeskColor.muted)
            Text(verbatim:after.indices.contains(k) ?
                formatted(after[k],1)+" dBc":"—").foregroundStyle(DeskColor.accent)
        }.font(mono(12))
    }

    private enum ResultTab {case alignment, check, stability}
    @State private var tab:ResultTab?
    @State private var cursor:Int?

    private func stabilityPlot(_ trace:InterleaveDSP.PhaseTrace,point:Int)->some View {
        let ps=trace.deviationPS,n=Double(ps.count)
        let start=Double(trace.firstGroup)*0.0008
        let width=Double(trace.groupsPerWindow)*0.0008
        let mean=ps.reduce(0,+)/n
        let bound=max(trace.peakPS,abs(mean)+abs(trace.fitChangePS)*0.5)
        let span=max(0.01,bound*1.15)
        return GeometryReader { proxy in
            Canvas { context,size in
                let g=PlotGeometry(size)
                g.grid(&context,rows:4,columns:4)
                for i in 0...4 {
                    let t=Double(i)/4
                    g.label(String(format:"%.1f µs",start+n*width*t),g.x(t),g.y(1)+14,&context,
                            anchor:i==0 ? .leading:i==4 ? .trailing:.center)
                    g.label(String(format:"%.3g",span*(1-2*t)),g.left-7,g.y(t),&context,anchor:.trailing)
                }
                let band=CGRect(x:g.x(Double(point)/n),y:g.top,width:g.width/n,height:g.height)
                context.fill(Path(band),with:.color(DeskColor.blue.opacity(0.15)))
                var line=Path(),trend=Path()
                for (i,v) in ps.enumerated() {
                    let x=g.x((Double(i)+0.5)/n)
                    let spot=CGPoint(x:x,y:g.y(0.5-0.5*v/span))
                    let fit=mean+trace.fitChangePS*(Double(i)/(n-1)-0.5)
                    let onLine=CGPoint(x:x,y:g.y(0.5-0.5*fit/span))
                    if i==0 {line.move(to:spot);trend.move(to:onLine)}
                    else {line.addLine(to:spot);trend.addLine(to:onLine)}
                    let r:CGFloat=i==point ? 4.5:2.5
                    context.fill(Path(ellipseIn:CGRect(x:x-r,y:spot.y-r,width:2*r,height:2*r)),with:.color(DeskColor.blue))
                }
                context.stroke(trend,with:.color(DeskColor.amber),style:StrokeStyle(lineWidth:1.5,dash:[5,4]))
                context.stroke(line,with:.color(DeskColor.blue),lineWidth:1.5)
            }.contentShape(Rectangle())
                .onContinuousHover { event in
                    if case .active(let p)=event {
                        cursor=min(ps.count-1,Int(PlotGeometry(proxy.size).fraction(p)*n))
                    }
                }
        }.frame(height:171).padding(8)
            .background(DeskColor.background,in:RoundedRectangle(cornerRadius:9))
    }

    @ViewBuilder private func stability(_ report:DeskAperture.Report)->some View {
        let row=report.segments[selected]
        HStack {
            Picker(L("Segment"),selection:$selected) {
                ForEach(report.segments.indices,id:\.self){i in Text(String(i+1)).tag(i)}
            }.frame(width:200).onChange(of:selected){_ in cursor=nil}
            Spacer()
            Text(L("B1 − A0 · raw phase variation in ps")).foregroundStyle(DeskColor.blue)
        }
        if let trace=row.before?.phaseTrace {
            let samples=trace.deviationPS
            let peak=samples.indices.max{abs(samples[$0])<abs(samples[$1])} ?? 0
            let i=cursor.flatMap{samples.indices.contains($0) ? $0:nil} ?? peak
            let width=Double(trace.groupsPerWindow)*0.0008
            let time=Double(trace.firstGroup)*0.0008+(Double(i)+0.5)*width
            HStack(spacing:10) {
                metric(L("Window RMS"),formatted(trace.rmsPS)+" ps",L("Relative to segment phase"),DeskColor.blue)
                metric(L("Peak deviation"),formatted(trace.peakPS)+" ps",L("16 equal windows"),DeskColor.ink)
                metric(L("Linear change"),String(format:"%+.2f ps",trace.fitChangePS),
                       L("First to last center"),DeskColor.amber)
            }
            stabilityPlot(trace,point:i)
            HStack {
                Stepper(L("Window {0} of 16",i+1),value:Binding(get:{i},set:{cursor=$0}),in:0...(samples.count-1))
                    .fixedSize()
                Text(verbatim:String(format:"%.2f µs    %+.2f ps",time,samples[i])).font(mono(12,.medium)).foregroundStyle(DeskColor.blue)
                Spacer()
                Text(L("Width {0} µs",formatted(width)))
                Text(L("Min. coherence {0}",formatted(trace.minCoherence,5)))
            }.font(.callout)
            Text(L("Times start at the first sample. Each point compares the pilot phase with its segment average. Probe and input noise contribute to these values. They do not measure clock jitter in isolation."))
                .font(.callout).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        } else {
            Text(L("No stable common tone in every window. Choose a segment with two unclipped, coherent signals."))
                .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
        }
    }


    private func phaseRow(_ title:String,_ d:InterleaveDSP.Reversal.Direction,_ tint:Color)->some View {
        GridRow {
            Text(title).foregroundStyle(tint)
            ForEach(d.segmentsDeg.indices,id:\.self) { i in
                Text(verbatim:formatted(d.segmentsDeg[i],3)+"°").font(mono(12,.medium))
            }
            Text(verbatim:formatted(d.spreadDeg,3)+"°").font(mono(12,.medium))
        }
    }

    private func comparison(_ value:DeskAperture.Report)->some View {
        let ref=value.referenceHoldout.compactMap{$0.spectrum?.after.phaseDeg.map(abs)}.max() ?? 0
        return VStack(alignment:.leading,spacing:14) {
            if let pair=value.reversal {
                let tone=pair.outsideObservedSpread ? DeskColor.amber:DeskColor.accent
                HStack(spacing:10) {
                    metric(L("Two points"),formatted(pair.forward.meanDeg,3)+"°",L("Mean B1 − A0"),DeskColor.blue)
                    metric(L("Tips reversed"),formatted(pair.reverse.meanDeg,3)+"°",L("Mean B1 − A0"),DeskColor.accent)
                    metric(L("Common component"),formatted(pair.commonDeg,3)+"°",
                           L("Equivalent to {0} ps",formatted(pair.commonPS,1)),tone)
                }
            } else if let d=value.repeatedReference {
                HStack(spacing:10) {
                    metric(L("Repeat reference"),formatted(d.meanDeg,3)+"°",L("Mean B1 − A0"),DeskColor.blue)
                    metric(L("Equivalent delay"),formatted(d.meanDeg*1e12/(360*value.referenceHz),1)+" ps",
                           L("Within one period"),DeskColor.ink)
                    metric(L("Reference residual"),formatted(ref,3)+"°",L("FFT · worst validation segment"),DeskColor.accent)
                }
            }
            if value.reversal != nil || value.repeatedReference != nil {
                Grid(alignment:.trailing,horizontalSpacing:16,verticalSpacing:10) {
                    GridRow {
                        Text(L("Tip positions"))
                        ForEach(1...4,id:\.self){n in Text(L("Segment {0}",n))}
                        Text(L("Max deviation"))
                    }.font(.caption).foregroundStyle(DeskColor.muted)
                    if let pair=value.reversal {
                        phaseRow(L("Two points"),pair.forward,DeskColor.blue)
                        phaseRow(L("Tips reversed"),pair.reverse,DeskColor.accent)
                    }
                    if let row=value.repeatedReference {
                        phaseRow(L("Repeat reference"),row,DeskColor.blue)
                    }
                }.frame(maxWidth:.infinity,alignment:.leading)
            }
            if let pair=value.reversal {
                if pair.outsideObservedSpread {
                    Label(L("The common component exceeds the observed scatter and the {0}° holdout residual.",formatted(ref,3)),
                          systemImage:"exclamationmark.triangle").foregroundStyle(DeskColor.amber)
                }
                Text(L("If the signals and probe paths stayed stable, the implied forward phase is {0}°. The common component is half the wrapped sum, ambiguous by 180°. Contact, loading or drift can also change it.",formatted(pair.conditionalForwardDeg,3)))
                Text(L("This check does not change the alignment or the measured phase.")).foregroundStyle(DeskColor.muted)
            } else if value.repeatedReference != nil {
                Text(L("Group 4 sets the alignment. This repeat includes contact changes and drift in both probes, inputs and clocks. No additional correction is applied."))
            } else {
                Text(L("This check needs four stable, unclipped segments in each group. Phase estimates must agree and the branch must be unambiguous.")).foregroundStyle(DeskColor.amber)
            }
        }.font(.callout).fixedSize(horizontal:false,vertical:true)
    }

    private func plateau(_ value:DeskAperture.Report,_ reading:PulsePilot.Reading,_ k:Int)->String {
        let span=reading.plateauSteps[k]
        if display != .codes,let levels=value.levels,levels.indices.contains(k),
           let scale=try? levels[k].coefficients(display) {
            return formatted(span*scale.gain,1)+" mV"
        }
        return formatted(span,1)+" code"
    }

    private func pulseLevels(_ value:DeskAperture.Report,_ edge:PulsePilot.Reading)->some View {
        HStack(spacing:14) {
            Text(L("Plateau difference"))
            Text(verbatim:"A0  "+plateau(value,edge,0)).foregroundStyle(DeskColor.amber)
            Text(verbatim:"B1  "+plateau(value,edge,1)).foregroundStyle(DeskColor.blue)
            Spacer()
            Text(verbatim:formatted(edge.frequencyHz,3)+" Hz  ·  "+formatted(edge.dutyPercent,3)+" %")
                .help(L("Frequency and duty use complete cycles on A0 and the nominal sample clock."))
        }.font(mono(12))
    }

    private func transitions(_ value:DeskAperture.Report)->some View {
        let row=value.segments[selected]
        let worst=value.referenceHoldout.compactMap{$0.pulseAfter?.relativePS}.map(abs).max()
        return VStack(alignment:.leading,spacing:13) {
            HStack(spacing:10) {
                metric(L("Paired transitions"),"1 kHz",L("Nominal timebase"),DeskColor.ink)
                if let a=value.alignment {
                    metric(L("Same-node delay"),formatted(a.delayPS)+" ps","B1 − A0",DeskColor.blue)
                }
                if let worst {
                    metric(L("Worst residual"),formatted(worst)+" ps",
                           L("Reference segments 3 and 4"),DeskColor.accent)
                }
            }
            HStack {
                Picker(L("Segment"),selection:$selected) {
                    ForEach(value.segments.indices,id:\.self){i in Text(String(i+1)).tag(i)}
                }.frame(maxWidth:240)
                Spacer()
                if let a=row.pulseBefore,let b=row.pulseAfter,let origin=row.timing,
                   let fit=value.alignment,let raw=try? a.delayPS(origin:origin,epoch:fit.clockEpoch) {
                    VStack(alignment:.trailing,spacing:3) {
                        Text(verbatim:"B1 − A0   "+formatted(raw)+" → "+formatted(b.relativePS)+" ps")
                            .font(mono(12,.medium))
                        Text(L("Phase before filtering · {0} ps",formatted(ClockDeskew.wrap(raw))))
                            .font(.caption).foregroundStyle(DeskColor.muted)
                    }
                    .help(L("The raw delay excludes the difference in record origins. Phase is its remainder within one 400 ps sample."))
                }
            }
            Grid(alignment:.leading,horizontalSpacing:23,verticalSpacing:8) {
                GridRow {
                    Text(L("Input"));Text(L("Odd / even"));Text(L("Fitted skew"))
                    Text(L("Gain after"));Text(L("Skew after"))
                }.font(.caption).foregroundStyle(DeskColor.muted)
                ForEach(value.inputs.indices,id:\.self) {k in
                    let pair=value.corrections[k]
                    let out=row.pulseAfter?.pairs[k]
                    GridRow {
                        Text(verbatim:value.inputs[k]).foregroundStyle(k==0 ? DeskColor.amber:DeskColor.blue)
                        Text(verbatim:formatted(pair.oddOverEven,5))
                        Text(verbatim:formatted(pair.skewPS)+" ps")
                        Text(verbatim:out.map{formatted($0.oddOverEven,5)} ?? "—")
                        Text(verbatim:out.map{formatted($0.skewPS)+" ps"} ?? "—")
                    }.font(mono(12))
                }
            }
            if let b=row.pulseAfter {
                pulseLevels(value,b)
                HStack(spacing:20) {
                    Label(L("Transition timing"),systemImage:"waveform.path")
                    Text(verbatim:L("Rising")+"  "+formatted(b.risingPS)+" ps")
                    Text(verbatim:L("Falling")+"  "+formatted(b.fallingPS)+" ps")
                }.font(.callout).foregroundStyle(DeskColor.accent)
                ForEach(b.edges.indices,id:\.self) {j in
                    let edge=b.edges[j]
                    HStack(spacing:14) {
                        Image(systemName:edge.rising ? "arrow.up.right":"arrow.down.right")
                        Text(verbatim:String(j+1)).foregroundStyle(DeskColor.muted)
                        Text(verbatim:"B1 − A0   "+formatted(edge.relativePS)+" ps").font(mono(12))
                        Spacer()
                        let page=1+(row.firstGroup+edge.group)/FullAnalogFile.pageSize
                        Button(L("View edge")) {
                            let entry=DeskCorrected(source:source,report:value,slot:selected,page:page,display:display)
                            dismiss()
                            desk.showCorrected(entry,from:desk.page.id)
                        }.disabled(job != nil || desk.locked)
                    }
                }
            } else {
                Text(L("The calibration applies unchanged to this measurement. No PFI 1 output was requested."))
            }
            if row.railCounts.contains(where:{$0>0}) {
                Text(L("At least one raw sample reaches an ADC rail. Clipping cannot be corrected."))
                    .font(.callout).foregroundStyle(DeskColor.amber)
            }
            Text(L("These delays include both probes and front ends. The square wave does not verify the full analog bandwidth."))
                .font(.callout).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
    }
    @ViewBuilder private func results(_ value:DeskAperture.Report)->some View {
        let swapped=value.reviewWiring==DeskClockEvidence.swap
        let check=swapped || value.reviewWiring==DeskClockEvidence.again
        if value.pulse {
            transitions(value)
        } else if value.inputs.count==2 {
            let active=tab ?? (check ? .check:.alignment)
            Picker(L("Results"),selection:Binding(get:{active},set:{tab=$0})) {
                Text(L("Interleave and clock alignment")).tag(ResultTab.alignment)
                Text(L("Phase stability")).tag(ResultTab.stability)
                if check {Text(swapped ? L("Probe reversal check"):L("Repeat reference")).tag(ResultTab.check)}
            }.pickerStyle(.segmented)
            switch active {
            case .alignment:evidence(value)
            case .stability:stability(value)
            case .check:comparison(value)
            }
        } else {evidence(value)}
    }
    private func evidence(_ value:DeskAperture.Report)->some View {
        let row=value.segments[selected]
        let hold=value.referenceHoldout
        let error=hold.compactMap{$0.spectrum?.after.phaseDeg.map(abs)}.max()
        let amplitude=hold.flatMap{$0.spectrum?.after.imageDBc ?? []}.max()
        return VStack(alignment:.leading,spacing:15){
            HStack(spacing:10){
                metric(L("Pilot frequency"),formatted(value.referenceHz/1e6,5)+" MHz",
                       L("Nominal timebase"),DeskColor.ink)
                if let model=value.alignment,let error {
                    metric(L("Same-node delay"),formatted(model.delayPS,1)+" ps",
                           L("Period {0} ns",formatted(model.periodPS/1000,4)),DeskColor.blue)
                    metric(L("Residual phase"),formatted(error,3)+"°",
                           L("FFT · worst validation segment"),DeskColor.accent)
                } else if let amplitude {
                    metric(L("Coherent image"),formatted(amplitude,1)+" dBc",
                           L("FFT · worst validation segment"),DeskColor.accent)
                }
            }
            HStack{
                Picker(L("Segment"),selection:$selected) {
                    ForEach(value.segments.indices,id:\.self){i in Text(String(i+1)).tag(i)}
                }.frame(maxWidth:260)
                Spacer()
                if let before=row.spectrum?.before.phaseDeg,let after=row.spectrum?.after.phaseDeg {
                    Text(verbatim:"B1 − A0   "+formatted(before)+"°  →  "+formatted(after)+"°")
                        .font(mono(12,.medium)).foregroundStyle(DeskColor.accent)
                }
            }
            Grid(alignment:.leading,horizontalSpacing:24,verticalSpacing:value.thirdHarmonic?.fifth==nil ? 9:6) {
                GridRow {
                    Text(L("Input"));Text(L("Odd / even"));Text(L("Skew"))
                    Text(L("Odd − even"));Text(L("Image before"));Text(L("Image after"))
                }.font(.caption).foregroundStyle(DeskColor.muted)
                ForEach(value.inputs.indices,id:\.self) {k in
                    calibrationRow(value.inputs[k],k,value.corrections[k],
                                   row.spectrum?.before.imageDBc ?? [],row.spectrum?.after.imageDBc ?? [])
                    if let high=value.thirdHarmonic {
                        calibrationRow(value.inputs[k],k,high.pairs[k],
                                       row.third?.spectrum?.before.imageDBc ?? [],row.third?.spectrum?.after.imageDBc ?? [],harmonic:3)
                        if let edge=high.fifth {
                            calibrationRow(value.inputs[k],k,edge.pairs[k],
                                           row.fifth?.spectrum?.before.imageDBc ?? [],row.fifth?.spectrum?.after.imageDBc ?? [],harmonic:5)
                        }
                    }
                }
            }.frame(maxWidth:.infinity,alignment:.leading)
            if let high=value.thirdHarmonic {
                let db=hold.flatMap{$0.third?.spectrum?.after.imageDBc ?? []}.max()
                HStack(spacing:10) {
                    Text(L("Third harmonic")).foregroundStyle(DeskColor.muted)
                    Text(verbatim:formatted(high.frequencyHz/1e6,4)+" MHz").font(mono(12))
                    Spacer()
                    if let db {
                        Text(L("Worst held-out image")).foregroundStyle(DeskColor.muted)
                        Text(verbatim:formatted(db,1)+" dBc").font(mono(12)).foregroundStyle(DeskColor.accent)
                    }
                }.font(.callout)
            }
            if let fifth=value.thirdHarmonic?.fifth {
                HStack(spacing:10) {
                    Text(L("Fifth harmonic")).foregroundStyle(DeskColor.muted)
                    Text(verbatim:formatted(fifth.frequencyHz/1e6,4)+" MHz").font(mono(12))
                    if let share=row.fifthShares?.min() {
                        Text(L("Minimum applied · {0}%",formatted(100*share,1)))
                            .help(L("The FIR change limit can reduce the fifth-harmonic update on one or more ADC lanes."))
                            .foregroundStyle(DeskColor.muted)
                    }
                    Spacer()
                    if let db=hold.flatMap({$0.fifth?.spectrum?.after.imageDBc ?? []}).max() {
                        Text(L("Worst held-out image")).foregroundStyle(DeskColor.muted)
                        Text(verbatim:formatted(db,1)+" dBc").font(mono(12)).foregroundStyle(DeskColor.accent)
                    }
                }.font(.callout)
            }
            if let fft=row.spectrum {
                Text(L("Coherent image · {0} FFT blocks × 65,536 samples · Blackman window",fft.after.blocks))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                    .help(L("Gain and skew come from the reference. Image levels and phase use the selected segment."))
            }
            if paired {
                Text(L("Applied shift for B1 · {0} ps including the trigger offset",formatted(row.appliedDelayPS,2)))
                    .font(mono(11)).foregroundStyle(DeskColor.blue)
            }
            if row.before==nil {
                Text(L("The selected segment has no stable pilot. Its samples use the saved reference fit."))
                    .font(.callout).foregroundStyle(DeskColor.muted)
            }
            if row.railCounts.contains(where:{$0>0}) {
                Text(L("At least one raw sample reaches an ADC rail. Clipping cannot be corrected."))
                    .font(.callout).foregroundStyle(DeskColor.amber)
            }
            Text(paired ?
                L("The same-node reference includes both probes and analog paths. A single tone leaves a whole-cycle ambiguity. The correction preserves the measured phase between different nodes."):
                L("The first reference segment sets the correction. The remaining reference segments check it independently."))
                .font(.callout).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
    }
    var body:some View {
        VStack(alignment:.leading,spacing:16){
            HStack {
                Label(paired ? L("Interleave and clock alignment"):L("Interleave calibration"),
                      systemImage:"waveform.path").font(.system(size:19,weight:.semibold))
                Spacer()
                Text(L("Recording only")).font(.callout).foregroundStyle(DeskColor.accent)
                Button {dismiss()} label:{Image(systemName:"xmark.circle.fill")}
                    .buttonStyle(.plain).keyboardShortcut(.cancelAction).disabled(job != nil)
            }
            HStack(spacing:10) {
                if paired {
                    Text(verbatim:"A0  +  B1").font(mono(13,.medium))
                } else {
                    Picker(L("Input"),selection:$input) {
                        Text("CH 0").tag(0)
                        Text("CH 1").tag(1)
                    }.frame(width:128)
                }
                if pulse {
                    Text(L("A PFI 1 · 1 kHz")).foregroundStyle(DeskColor.accent)
                } else {
                    Text(L("Pilot frequency"))
                    TextField("MHz",text:$target).frame(width:76)
                    Text("MHz").foregroundStyle(DeskColor.muted)
                }
                if paired && !pulse {
                    Stepper(L("Cycles {0}",branch),value:$branch,in:-8...8)
                        .help(L("Keep zero for the shortest delay. Only change this with an independent timing reference."))
                        .fixedSize()
                }
                Spacer()
                Button(L("Analyze recording")){start()}.disabled(hz==nil || (needsPilot && reference==nil))
                    .accessibilityIdentifier("desk.aperture.measure")
            }.disabled(job != nil)
            .onChange(of:input){_ in reset()}.onChange(of:target){_ in
                if !InterleaveDSP.ThirdHarmonic.supported.contains(hz ?? 0) {useThird=false}
                if !InterleaveDSP.FifthHarmonic.supported.contains(hz ?? 0) {useFifth=false}
                reset()
            }.onChange(of:branch){_ in reset()}
            if !paired {
                HStack {
                    Button(L("Choose pilot…")){selectReference()}
                    if let reference {
                        Text(verbatim:reference.deletingLastPathComponent().lastPathComponent+" / "+reference.lastPathComponent)
                            .font(mono(11)).lineLimit(1).truncationMode(.middle).help(reference.path)
                        Spacer()
                        if !needsPilot {Button(L("Use this recording")){self.reference=nil;reset()}}
                    } else if needsPilot {
                        Text(L("Choose a multi-segment pilot for this single capture.")).foregroundStyle(DeskColor.amber)
                    } else {
                        Text(L("Use this recording as the reference")).foregroundStyle(DeskColor.muted)
                    }
                }.disabled(job != nil)
            }
            if pulse {
                Text(needsPulseHistory ?
                     L("PFI 1 alignment needs the completed fourth group and its three earlier recordings."):
                     L("Use both plateaux for gain and the fast edges for timing. Only segments 1 and 2 of group 4 train the filter."))
                    .foregroundStyle(DeskColor.muted).font(.caption)
            } else {
              HStack {
                Toggle(L("Third harmonic"),isOn:$useThird)
                    .disabled(job != nil || !InterleaveDSP.ThirdHarmonic.supported.contains(hz ?? 0))
                    .onChange(of:useThird) {on in if !on {useFifth=false};reset()}
                Toggle(L("Fifth harmonic"),isOn:$useFifth)
                    .disabled(job != nil || !useThird || !InterleaveDSP.FifthHarmonic.supported.contains(hz ?? 0))
                    .help(L("Enable the third harmonic first. The fifth harmonic requires a stable 50–100 MHz reference."))
                    .onChange(of:useFifth) {_ in reset()}
                Text(useFifth ? L("Verify all three tones. Unmeasured frequencies remain unverified."):
                     L("Use only with a strong 50–166 MHz reference and a clean third harmonic."))
                    .foregroundStyle(DeskColor.muted).font(.caption)
              }
            }
            Divider()
            if let result {
                if result.pulse {
                    let space=(NSScreen.main?.visibleFrame.height ?? 850)-350
                    ScrollView {
                        results(result).padding(.trailing,5)
                    }.frame(height:min(result.segments[selected].pulseAfter==nil ? 326:485,max(210,space)))
                } else {
                    results(result)
                }
            }
            else if job==nil {
                Text(!paired && reference != nil ? L("Only the selected pilot is used for calibration. The current recording can contain any waveform.") :
                     paired ? L("Keep the separate open and same-node recordings in the library. Their bindings, trigger counters and ADC data are checked before alignment.") :
                        L("Select an input carrying a steady reference tone in all segments. The full-rate Buffer file provides both ADC lanes."))
                    .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
            if job != nil {
                HStack {
                    if saving != nil {ProgressView().controlSize(.small);Text(L("Saving corrected samples…"))}
                    else {ProgressView(value:Double(done),total:Double(total));Text(verbatim:"\(done) / \(total)").font(mono(11))}
                    Button(L("Cancel")){job=nil}
                }
            }
            if let issue {Text(issue).foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)}
            if let saved {
                Button(L("Show corrected arrays in Finder")) {NSWorkspace.shared.activateFileViewerSelecting([saved])}
            }
            Text(L("Software correction uses the recorded samples. Hardware clock settings and original codes are unchanged."))
                .foregroundStyle(DeskColor.muted).font(.caption)
            if let result {
                HStack {
                    Button(L("Save corrected NPY…")){save()}
                        .help(L("NPY retains the corrected ADC codes and the conversion coefficients. CSV uses the selected display unit."))
                    Spacer()
                    if result.displays.count>1 {
                        Picker(L("Display unit"),selection:$display) {
                            ForEach(result.displays,id:\.self) { d in Text(d.title).tag(d) }
                        }.labelsHidden().frame(width:214).help(displayHelp(display))
                    }
                    Button(L("View corrected waveforms")) {
                        let page=result.segments[selected].edgePage ?? selectedPage
                        let selection=DeskCorrected(source:source,report:result,slot:selected,page:page,pilotURL:reference,display:display)
                        dismiss()
                        desk.showCorrected(selection,from:desk.page.id)
                    }.buttonStyle(.borderedProminent)
                }.disabled(job != nil || desk.locked)
            }
        }.padding(22).frame(width:746)
            .background(DeskColor.panel).preferredColorScheme(.dark).task(id:job){await run()}
    }
}

private func displayHelp(_ display:ScopeFrame.FIRDisplay)->String {
    switch display {
    case .codes:return L("Fractional ADC codes after interleave correction.")
    case .input:return L("Table estimate at the BNC input. No probe multiplier.")
    case .relative:return L("Subtract each input’s disconnected baseline. Estimate the change in millivolts at the BNC.")
    case .tip10:return L("Change from the disconnected baseline, multiplied by the declared 10× probe ratio. Absolute voltage is unverified.")
    }
}

struct DeskCorrectedBar:View {
    @ObservedObject var desk:DeskModel
    let selection:DeskCorrected
    @State private var details=false
    var body:some View {
        HStack(spacing:14) {
            if selection.report.displays.count>1 {
                Picker(L("Display unit"),selection:Binding(get:{selection.display},set:{unit in
                    var next=selection;next.display=unit
                    desk.showCorrected(next,from:desk.page.id)
                })) {
                    ForEach(selection.report.displays,id:\.self) { d in Text(d.title).tag(d) }
                }.labelsHidden().frame(width:190).help(displayHelp(selection.display))
                    .accessibilityIdentifier("desk.aperture.unit")
            } else {
                Label(L("Corrected ADC"),systemImage:"waveform.path").foregroundStyle(DeskColor.accent)
            }
            Picker(L("Segment"),selection:Binding(get:{selection.slot},set:{i in
                var next=selection;next.slot=i
                if let p=next.report.segments[i].edgePage {next.page=p}
                desk.showCorrected(next,from:desk.page.id)
            })) {
                ForEach(selection.source.sections.indices,id:\.self){k in Text(String(k+1)).tag(k)}
            }.frame(width:120)
            if let edge=selection.report.segments[selection.slot].pulseAfter {
                Text(verbatim:String(format:"B1 − A0   %.2f ps",edge.relativePS)).font(mono(12))
            } else if let angle=selection.report.segments[selection.slot].spectrum?.after.phaseDeg {
                Text(verbatim:String(format:"B1 − A0   %.3f°",angle)).font(mono(12))
            }
            Spacer()
            Button(L("Gain and phase")){details=true}
                .accessibilityIdentifier("desk.aperture.details")
                .sheet(isPresented:$details) {DeskAperturePanel(desk:desk,selection:selection)}
            Button{move(-1)} label:{ Image(systemName:"chevron.left") }.disabled(selection.page==1)
            Text(verbatim:"\(selection.page) / \(selection.source.pages)").font(mono(12))
            Button{move(1)} label:{ Image(systemName:"chevron.right") }.disabled(selection.page>=selection.source.pages)
        }.disabled(desk.locked)
    }
    private func move(_ n:Int) {
        var next=selection
        next.page+=n
        desk.showCorrected(next,from:desk.page.id)
    }
}

struct DeskPhaseBar:View {
    @ObservedObject var desk:DeskModel
    let selection:DeskPhaseSelection
    private func change<Value>(_ key:WritableKeyPath<DeskPhaseSelection,Value>,_ value:Value) {
        var next=selection
        next[keyPath:key]=value
        desk.showPhase(next,from:desk.page.id)
    }
    var body:some View {
        let file=selection.archive
        HStack(spacing:12) {
            Label(file.simulated ? L("Simulated export"):L("Corrected export"),systemImage:"waveform.path")
                .foregroundStyle(DeskColor.accent).lineLimit(1)
                .help(L("The segment arrays match their checksums. Reopen the raw recording to reassess the correction or the clock."))
            if file.displays.count>1 {
                Picker(L("Display unit"),selection:Binding(get:{selection.display},set:{change(\.display,$0)})) {
                    ForEach(file.displays,id:\.self) {d in Text(d.title).tag(d)}
                }.labelsHidden().frame(width:182).help(displayHelp(selection.display))
                    .accessibilityIdentifier("desk.phase.unit")
            }
            Picker(L("Segment"),selection:Binding(get:{selection.slot},set:{change(\.slot,$0)})) {
                ForEach(file.slots,id:\.self){k in Text(String(k+1)).tag(k)}
            }.frame(width:112).disabled(file.slots.count==1)
            Spacer(minLength:0)
            Button {change(\.page,file.focus)} label:{Image(systemName:"scope")}
                .help(L("Reference page")).disabled(selection.page==file.focus)
            Button {change(\.page,selection.page-1)} label:{Image(systemName:"chevron.left")}
                .disabled(selection.page<=1).help(L("Previous page"))
            Picker(L("Page"),selection:Binding(get:{selection.page},set:{change(\.page,$0)})) {
                ForEach(1...FullAnalogFile.pages,id:\.self) {k in Text(verbatim:"\(k) / \(FullAnalogFile.pages)").tag(k)}
            }.labelsHidden().frame(width:90)
            Button {change(\.page,selection.page+1)} label:{Image(systemName:"chevron.right")}
                .disabled(selection.page>=FullAnalogFile.pages).help(L("Next page"))
        }.disabled(desk.locked)
    }
}
