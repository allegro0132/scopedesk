import SwiftUI

/// A latest-window preview in the device panel. The main plot only
/// changes after the complete recording and the driver's receipt pass.
struct SD200WindowPreview:View {
    let monitor:SD200StreamMonitor
    var expanded = false

    @State private var fit=false
    @State private var showInputs=false

    var body:some View {
        TimelineView(.periodic(from:.now,by:0.125)) { _ in
            let handoff=monitor.handoff
            let displays=monitor.display()
            VStack(alignment:.leading,spacing:12) {
                if let handoff {
                    SD200MemoryProgress(handoff:handoff)
                }
                if handoff==nil || !displays.isEmpty {
                    SD200WindowSnapshot(displays:displays,waiting:displays.isEmpty && monitor.snapshot().isEmpty,
                                        fit:$fit,showInputs:$showInputs,expanded:expanded,
                                        volume:handoff==nil ? monitor.volume:nil)
                }
            }
        }
    }
}

struct SD200MemoryProgress:View {
    let handoff:SD200PreviewPipe.Handoff

    private var phase:String {
        if handoff.receiving {
            return handoff.done==handoff.total ? L("Verifying the recording in RAM…"):L("Receiving the recording in RAM")
        }
        return L("Loading the previous recording for the host")
    }

    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(alignment:.firstTextBaseline,spacing:12) {
                Label(phase,systemImage:"memorychip")
                    .font(.callout.weight(.medium)).fixedSize(horizontal:false,vertical:true)
                Spacer(minLength:0)
                Text(L("{0} / {1} bytes",handoff.done.formatted(),handoff.total.formatted()))
                    .font(mono(11)).monospacedDigit().foregroundStyle(DeskColor.muted)
            }
            ProgressView(value:handoff.fraction).tint(DeskColor.accent)
        }.padding(12).background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
    }
}

struct SD200WindowSnapshot:View {
    let displays:[SD200StreamMonitor.Display]
    let waiting:Bool
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts
    private var unitsMV:Bool { preference == .millivolts || preference == .volts }
    @Binding var fit:Bool
    @Binding var showInputs:Bool
    var expanded = false
    var volume:SD200StreamMonitor.Volume?

    private func megabytes(_ bytes:Int) -> String {
        (Double(bytes)/1e6).formatted(.number.precision(.fractionLength(2)))
    }

    private func amount(_ v:SD200StreamMonitor.Volume) -> some View {
        HStack(alignment:.firstTextBaseline,spacing:10) {
            Label(v.staged ? L("Received in ScopeDesk RAM"):L("Captured in host RAM"),systemImage:"memorychip")
                .font(.callout.weight(.medium))
            Spacer(minLength:0)
            Text(L("{0} / {1} MB",megabytes(v.bytes),megabytes(v.target)))
                .font(mono(12,.medium)).monospacedDigit().foregroundStyle(DeskColor.accent)
            Text(L("Payload · provisional")).font(.caption).foregroundStyle(DeskColor.muted)
        }
        .help(L("Complete windows across the selected cards, excluding overlap and headers. Final checks follow capture."))
    }

    var body:some View {
        let available = !displays.isEmpty && displays.allSatisfy { $0.inputs != nil }
        let paired = showInputs && available
        let scaled = !displays.isEmpty && displays.allSatisfy { paired ? $0.inputs?.estimates != nil:$0.estimates != nil }
        VStack(alignment:.leading,spacing:6) {
            if expanded,let volume {amount(volume)}
            if let first=displays.first {
                let sample=first.window
                GeometryReader { g in
                    let fraction=volume.map {CGFloat($0.fraction)} ?? CGFloat(sample.index+1)/CGFloat(sample.target)
                    Capsule().fill(DeskColor.raised).overlay(alignment:.leading) {
                        Capsule().fill(DeskColor.accent).frame(width:max(2,g.size.width*fraction))
                    }
                }.frame(height:4).accessibilityHidden(true)
                let layout = expanded ? AnyLayout(HStackLayout(spacing:16)) : AnyLayout(VStackLayout(alignment:.leading,spacing:6))
                layout {
                    Text(L("Preview · window {0} of {1} · ÷{2}",sample.index+1,sample.target,sample.divisor))
                        .font(mono(expanded ? 12:11)).monospacedDigit()
                    Text(L("Window · {0} groups · nominal {1} ms",PXIeStreamBlockBytes/8,
                           first.nominalMS.formatted(.number.precision(.fractionLength(0...4)))))
                        .font(mono(expanded ? 12:11))
                }
                layout {
                    switches(available:available,scaled:scaled)
                }
                .padding(.vertical,expanded ? 6:0)
                if expanded {
                    HStack(alignment:.top,spacing:16) {
                        ForEach(displays,id:\.window.name) { row in
                            VStack(alignment:.leading,spacing:9) {
                                preview(row,paired)
                                measurements(row,paired,scaled && unitsMV)
                            }
                            .padding(11).frame(maxWidth:.infinity,alignment:.leading)
                            .background(DeskColor.well,in:RoundedRectangle(cornerRadius:10))
                        }
                    }
                } else {
                    ForEach(displays,id:\.window.name) { row in
                        preview(row,paired)
                        measurements(row,paired,scaled && unitsMV)
                    }
                }
                if scaled && sample.previewClock != nil {
                    DeskHint(L("Both inputs passed the clock readback. The driver checks clock restoration when recording stops."))
                }
                if paired {
                    DeskHint(L("02 uses L0 and L2. 13 uses L1 and L3. Each input has {0} samples. BNC mapping unverified.",PXIeStreamBlockBytes/4))
                }
                if scaled && unitsMV {
                    DeskHint(L("The preview uses the planned offset and each card’s table. The full recording is checked in RAM after capture."))
                } else if !paired {
                    DeskHint(L("Latest window · four raw ADC columns per card. The full recording stays in RAM. Save a copy separately."))
                }
            } else if waiting {
                ProgressView(volume==nil ? L("Waiting for the first complete window…"):L("Waiting for the first preview…")).controlSize(.small)
            } else {
                DeskHint(L("No valid preview for this window. Check the recording after capture."))
            }
        }
    }

    @ViewBuilder private func switches(available:Bool,scaled:Bool) -> some View {
        if available {
            Toggle(L("Show two inputs per card"),isOn:$showInputs)
                .help(L("02 includes L0 and L2. 13 includes L1 and L3. Each range preserves both extremes."))
        }
        Toggle(L("Fit each preview trace"),isOn:$fit)
            .help(L("Each column is centered and scaled separately. The numbers still use the full data."))
        if scaled {
            WaveformUnitPicker()
        }
    }

    private func label(_ index:Int,_ paired:Bool)->String {
        paired ? (index==0 ? "02":"13"):"L"+String(index)
    }

    private func measurements(_ display:SD200StreamMonitor.Display,_ paired:Bool,_ mv:Bool) -> some View {
        let source=paired ? display.inputs:nil
        let codes=source?.codes ?? display.codes
        let rows=mv ? (source?.estimates ?? display.estimates ?? codes):codes
        let format=displayUnit(mv ? ScopeFrame.estimatedMV:"code",preference:preference)
        let name=display.window.name
        return VStack(alignment:.leading,spacing:3) {
            HStack(spacing:6) {
                Text(name+" · "+format.label+(mv ? " · "+String((display.tableSHA256 ?? "").prefix(10)):""))
                    .foregroundStyle(.secondary).lineLimit(1)
                if let actual=display.window.hostBytesPerSecond {
                    let rate=(Double(actual)/1e6).formatted(.number.precision(.fractionLength(2)))
                    Text(L("Mac · {0} MB/s",rate)).monospacedDigit()
                        .foregroundStyle(DeskColor.accent)
                        .help(L("Average payload rate on this card since the first DMA arrived in Mac memory."))
                }
            }
            Grid(alignment:.trailing,horizontalSpacing:expanded ? 21:8,verticalSpacing:expanded ? 4:2) {
                GridRow {
                    Text(" ")
                    Text(L("Mean"))
                    Text(L("Peak-to-peak"))
                    Text(L("AC RMS"))
                }.foregroundStyle(.secondary)
                ForEach(rows,id:\.column) { row in
                    GridRow {
                        Text(label(row.column,paired)).foregroundStyle(DeskColor.trace(name+"L"+String(row.column)))
                        Text(compact(row.mean * format.gain))
                        Text(compact(row.peakToPeak * format.gain))
                        Text(compact(row.acRMS * format.gain))
                    }
                }
            }.lineLimit(1).minimumScaleFactor(0.72)
            ForEach(rows.filter { $0.atMinRail+$0.atMaxRail>0 },id:\.column) { row in
                Text(label(row.column,paired)+" · "+L("Rail samples · low {0} · high {1}",row.atMinRail,row.atMaxRail))
                    .foregroundStyle(DeskColor.amber)
            }
        }.font(mono(expanded ? 12:10))
    }

    private func preview(_ display:SD200StreamMonitor.Display,_ paired:Bool) -> some View {
        let window=display.window
        let fitTraces=fit
        let codes=(paired ? display.inputs?.codes:nil) ?? display.codes
        let columns=codes.indices.map {paired ? display.inputBins($0,expanded:expanded):window.bins($0,expanded:expanded)}
        let n=codes.count
        let height:CGFloat = expanded ? (paired ? 170:212):88
        return HStack(spacing:5) {
            VStack(alignment:.leading,spacing:0) {
                ForEach(0..<n,id:\.self) { lane in
                    Text(window.name+" "+label(lane,paired)).font(mono(expanded ? 12:10))
                        .foregroundStyle(DeskColor.trace(window.name+"L"+String(lane))).frame(height:height/CGFloat(n))
                }
            }
            Canvas { context,size in
                if expanded { drawSD200Grid(&context,size:size) }
                let dy=size.height/CGFloat(n)
                for lane in 0..<n {
                    let points=columns[lane]
                    guard !points.isEmpty else {continue}
                    let y=dy*(CGFloat(lane)+0.5)
                    context.stroke(Path{ p in
                        p.move(to:CGPoint(x:0,y:y))
                        p.addLine(to:CGPoint(x:size.width,y:y))
                    },with:.color(DeskColor.line),lineWidth:1)
                    let v=codes[lane]
                    let center=fitTraces ? CGFloat((v.low+v.high)/2):0
                    let span=fitTraces ? max(12,CGFloat(v.peakToPeak)*1.20):1024
                    let scale=(dy-1)/span
                    var trace=Path()
                    for (i,bin) in points.enumerated() {
                        let x=(CGFloat(i)+0.5)*size.width/CGFloat(points.count)
                        trace.move(to:CGPoint(x:x,y:y-(CGFloat(bin.high)-center)*scale-0.5))
                        trace.addLine(to:CGPoint(x:x,y:y-(CGFloat(bin.low)-center)*scale+0.5))
                    }
                    context.stroke(trace,with:.color(DeskColor.trace(window.name+"L"+String(lane))),
                                   lineWidth:max(1,size.width/CGFloat(points.count)))
                }
            }.frame(height:height).background(DeskColor.well)
        }
    }
}

/// Unlike streaming, each full-rate record is already in board memory.
/// Progress here is host readback. Keep the main plot on the last committed file.
struct SD200FullPreview: View {
    let monitor: FullReadMonitor
    var expanded = false
    @State private var mode=SD200FullView.record
    @State private var fit=false

    var body: some View {
        TimelineView(.periodic(from:.now,by:0.125)) { _ in
            if let sample=monitor.snapshot() {
                SD200FullSnapshot(sample:sample,mode:$mode,fit:$fit,expanded:expanded)
            } else {
                DeskHint(L("Preview cleared. Check the acquisition report."))
            }
        }
    }
}

enum SD200FullView:CaseIterable {case record,detail,samples}

struct SD200FullSnapshot: View {
    let sample: FullReadMonitor.Snapshot
    @Binding var mode: SD200FullView
    @Binding var fit: Bool
    var expanded = false

    var body: some View {
        VStack(alignment:.leading,spacing:6) {
            HStack {
                Text(L("Full rate · {0}",sample.card)).font(.caption.bold())
                Spacer()
                Text(L("{0}/{1} DMA pages",sample.pages,sample.totalPages))
                    .font(mono(10)).foregroundStyle(.secondary)
            }
            GeometryReader { geometry in
                let fraction=CGFloat(sample.pages)/CGFloat(sample.totalPages)
                Capsule().fill(DeskColor.raised).overlay(alignment:.leading) {
                    Capsule().fill(DeskColor.accent).frame(width:geometry.size.width*fraction)
                }
            }.frame(height:expanded ? 6:4).accessibilityHidden(true)
            if expanded {
                HStack(spacing:5) {
                    ForEach(1...sample.records,id:\.self) { record in
                        let committed = record <= (sample.plot?.number ?? 0)
                        Text(verbatim:String(record)).font(mono(11,.semibold))
                            .foregroundStyle(committed ? DeskColor.accent:DeskColor.muted)
                            .padding(.vertical,5).frame(maxWidth:.infinity)
                            .background(committed ? DeskColor.accent.opacity(0.12):DeskColor.well,
                                        in:RoundedRectangle(cornerRadius:4))
                    }
                }.padding(.vertical,4)
            }
            if let plot=sample.plot {
                HStack {
                    Text(L("Preview · record {0} of {1}",plot.number,sample.records))
                        .font(.caption.bold())
                    Spacer()
                    Label(L("Record reference"),systemImage:"arrowtriangle.down.fill")
                        .foregroundStyle(.orange).font(.caption2)
                }
                if mode == .samples {
                    sampleTraces(plot.samples)
                    Text(L("51 ADC points per pair · nominal 400 ps · sample order and clock unverified"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                } else {
                    let span=mode == .detail ? plot.detail:plot.record
                    traces(span,reference:plot.referenceGroup)
                    Text(L("{0} to {1} groups from reference · ADC codes",
                           span.firstGroup-plot.referenceGroup,span.start(span.bins.count)-plot.referenceGroup-1))
                        .font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal:false,vertical:true)
                }
                let layout = expanded ? AnyLayout(HStackLayout(spacing:16)) : AnyLayout(VStackLayout(alignment:.leading,spacing:6))
                layout {
                    HStack(spacing:2) {
                        ForEach(SD200FullView.allCases,id:\.self) { option in
                            let title=option == .record ? L("Whole record"):
                                option == .detail ? L("2,048 groups"):"20 ns"
                            Button {mode=option} label:{
                                Text(verbatim:title).font(.system(size:11,weight:.medium))
                                    .lineLimit(1).minimumScaleFactor(0.85)
                                    .frame(maxWidth:.infinity,minHeight:24)
                                    .foregroundStyle(mode==option ? DeskColor.background:DeskColor.ink)
                                    .background(mode==option ? DeskColor.accent:Color.clear,
                                                in:RoundedRectangle(cornerRadius:4))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(mode==option ? .isSelected:[])
                        }
                    }
                    .padding(2).background(DeskColor.well,in:RoundedRectangle(cornerRadius:6))
                    .frame(maxWidth:expanded ? 342:242)
                    .accessibilityElement(children:.contain).accessibilityLabel(L("Buffer preview"))
                    .help(L("The 20 ns view shows every sample in candidate L0/L1 and L2/L3 order."))
                    Toggle(L("Fit each preview trace"),isOn:$fit)
                }
                DeskHint(sample.pages==sample.totalPages
                         ? L("Checking the file and driver receipt…")
                         : L("Provisional trace. Other records are still transferring."))
            } else {
                DeskHint(sample.pages==0
                         ? L("Waiting for the first DMA page…")
                         : L("The trace appears after one complete record passes its checks."))
            }
        }.controlSize(.small)
    }

    private func sampleTraces(_ samples:[SIMD2<Int16>]) -> some View {
        let fitEach=fit, size:CGFloat=expanded ? 302:124
        let labels=ScopeFrame.pairNames
        return HStack(spacing:5) {
            VStack(spacing:0) {
                ForEach(labels,id:\.self) { label in
                    Text(verbatim:label).font(mono(expanded ? 12:9))
                        .foregroundStyle(DeskColor.trace(label)).frame(height:size/2)
                }
            }
            Canvas { context,box in
                guard samples.count>1,box.width>6 else {return}
                let dx=(box.width-6)/CGFloat(samples.count-1)
                let dy=box.height/2
                if expanded {drawSD200Grid(&context,size:box)}
                for lane in 0..<2 {
                    let tint=DeskColor.trace(labels[lane])
                    let row=samples.map {CGFloat($0[lane])}
                    let low=fitEach ? (row.min() ?? 0):-512
                    let high=fitEach ? (row.max() ?? 0):512
                    let center=(low+high)/2
                    let gain=(dy-12)/max(12,high-low)
                    let mid=dy*(CGFloat(lane)+0.5)
                    var axis=Path()
                    axis.move(to:CGPoint(x:0,y:mid))
                    axis.addLine(to:CGPoint(x:box.width,y:mid))
                    context.stroke(axis,with:.color(.secondary.opacity(0.38)),lineWidth:0.75)
                    let r:CGFloat=expanded ? 2.3:1.35
                    var path=Path(),dots=Path()
                    for (i,code) in row.enumerated() {
                        let point=CGPoint(x:3+CGFloat(i)*dx,y:mid-(code-center)*gain)
                        if i==0 {path.move(to:point)} else {path.addLine(to:point)}
                        dots.addEllipse(in:CGRect(x:point.x-r,y:point.y-r,width:r*2,height:r*2))
                    }
                    context.stroke(path,with:.color(tint.opacity(0.7)),lineWidth:expanded ? 1.25:0.85)
                    context.fill(dots,with:.color(tint))
                }
                var line=Path()
                line.move(to:CGPoint(x:box.width/2,y:0))
                line.addLine(to:CGPoint(x:box.width/2,y:box.height))
                context.stroke(line,with:.color(.orange),style:StrokeStyle(lineWidth:1.25,dash:[4,2]))
            }.frame(height:size).background(DeskColor.well)
        }
    }

    private func traces(_ span: FullReadMonitor.Envelope,reference: Int) -> some View {
        let card=sample.card
        let fitEach=fit
        let height:CGFloat=expanded ? 302:124
        return HStack(spacing:5) {
            VStack(spacing:0) {
                ForEach(0..<4,id:\.self) { i in
                    Text("L"+String(i)).font(mono(expanded ? 12:10))
                        .foregroundStyle(DeskColor.trace(card+"L"+String(i))).frame(height:height/4)
                }
            }
            Canvas { context,size in
                if expanded { drawSD200Grid(&context,size:size) }
                let dy=size.height/4
                for i in 0..<4 {
                    let mid=dy*(CGFloat(i)+0.5)
                    var axis=Path()
                    axis.move(to:CGPoint(x:0,y:mid))
                    axis.addLine(to:CGPoint(x:size.width,y:mid))
                    context.stroke(axis,with:.color(.secondary.opacity(0.25)),lineWidth:0.5)
                    let bottom=fitEach ? CGFloat(span.bins.map { $0.low[i] }.min() ?? 0) : -512
                    let top=fitEach ? CGFloat(span.bins.map { $0.high[i] }.max() ?? 0) : 512
                    let center=(top+bottom)/2
                    let gain=(dy-4)/max(8,top-bottom)
                    var path=Path()
                    for (n,bin) in span.bins.enumerated() {
                        let offset=span.start(n)+span.start(n+1)-2*span.firstGroup
                        let x=CGFloat(offset)*size.width/CGFloat(2*span.count)
                        path.move(to:CGPoint(x:x,y:mid-(CGFloat(bin.high[i])-center)*gain-0.5))
                        path.addLine(to:CGPoint(x:x,y:mid-(CGFloat(bin.low[i])-center)*gain+0.5))
                    }
                    context.stroke(path,with:.color(DeskColor.trace(card+"L"+String(i))),
                                   lineWidth:max(1,size.width/CGFloat(span.bins.count)))
                }
                let x=CGFloat(reference-span.firstGroup)*size.width/CGFloat(span.count)
                var line=Path()
                line.move(to:CGPoint(x:x,y:0))
                line.addLine(to:CGPoint(x:x,y:size.height))
                context.stroke(line,with:.color(.orange),style:StrokeStyle(lineWidth:1.25,dash:[4,2]))
            }.frame(height:height).background(DeskColor.well)
        }
    }
}

private func drawSD200Grid(_ context: inout GraphicsContext, size: CGSize) {
    var lines = Path()
    for i in 0...8 {
        let x = CGFloat(i)*size.width/8
        lines.move(to:CGPoint(x:x,y:0)); lines.addLine(to:CGPoint(x:x,y:size.height))
    }
    context.stroke(lines,with:.color(DeskColor.line.opacity(0.7)),lineWidth:0.65)
}
