import SwiftUI

/// A latest-window preview in the device panel. The main plot only
/// changes after both the on-disk file and the driver's receipt pass.
struct SD200WindowPreview:View {
    let monitor:SD200StreamMonitor
    var expanded = false

    @State private var unitsMV=true
    @State private var fit=false
    @State private var showInputs=false

    var body:some View {
        TimelineView(.periodic(from:.now,by:0.125)) { _ in
            let displays=monitor.display()
            SD200WindowSnapshot(displays:displays,waiting:displays.isEmpty && monitor.snapshot().isEmpty,
                                unitsMV:$unitsMV,fit:$fit,showInputs:$showInputs,expanded:expanded)
        }
    }
}

struct SD200WindowSnapshot:View {
    let displays:[SD200StreamMonitor.Display]
    let waiting:Bool
    @Binding var unitsMV:Bool
    @Binding var fit:Bool
    @Binding var showInputs:Bool
    var expanded = false

    var body:some View {
        let available = !displays.isEmpty && displays.allSatisfy { $0.inputs != nil }
        let paired = showInputs && available
        let scaled = !displays.isEmpty && displays.allSatisfy { paired ? $0.inputs?.estimates != nil:$0.estimates != nil }
        VStack(alignment:.leading,spacing:6) {
            if let first=displays.first {
                let sample=first.window
                GeometryReader { g in
                    let fraction=CGFloat(sample.index+1)/CGFloat(sample.target)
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
                    DeskHint(L("Preview uses the planned offset and each card’s table. Confirmation follows shutdown and file verification."))
                } else if !paired {
                    DeskHint(L("Latest window · four raw ADC columns per card. File verification follows capture."))
                }
            } else if waiting {
                ProgressView(L("Waiting for the first complete window…")).controlSize(.small)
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
            Toggle(L("Estimate mV from the front-end plan"),isOn:$unitsMV)
        }
    }

    private func label(_ index:Int,_ paired:Bool)->String {
        paired ? (index==0 ? "02":"13"):"L"+String(index)
    }

    private func measurements(_ display:SD200StreamMonitor.Display,_ paired:Bool,_ mv:Bool) -> some View {
        let source=paired ? display.inputs:nil
        let codes=source?.codes ?? display.codes
        let rows=mv ? (source?.estimates ?? display.estimates ?? codes):codes
        let unit=mv ? L("Estimated mV"):L("ADC codes")
        let name=display.window.name
        return VStack(alignment:.leading,spacing:3) {
            Text(name+" · "+unit+(mv ? " · "+String((display.tableSHA256 ?? "").prefix(10)):""))
                .foregroundStyle(.secondary)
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
                        Text(compact(row.mean))
                        Text(compact(row.peakToPeak))
                        Text(compact(row.acRMS))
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
        let columns=codes.indices.map {paired ? display.inputBins($0):window.bins($0)}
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
                                   lineWidth:max(1,size.width/128))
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
    @State private var detail=false
    @State private var fit=false

    var body: some View {
        TimelineView(.periodic(from:.now,by:0.125)) { _ in
            if let sample=monitor.snapshot() {
                SD200FullSnapshot(sample:sample,detail:$detail,fit:$fit,expanded:expanded)
            } else {
                DeskHint(L("Preview cleared. Check the acquisition report."))
            }
        }
    }
}

struct SD200FullSnapshot: View {
    let sample: FullReadMonitor.Snapshot
    @Binding var detail: Bool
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
                let span=detail ? plot.detail:plot.record
                traces(span,reference:plot.referenceGroup)
                Text(L("{0} to {1} groups from reference · ADC codes",
                       span.firstGroup-plot.referenceGroup,span.start(span.bins.count)-plot.referenceGroup-1))
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal:false,vertical:true)
                let layout = expanded ? AnyLayout(HStackLayout(spacing:16)) : AnyLayout(VStackLayout(alignment:.leading,spacing:6))
                layout {
                    Toggle(L("2,048 groups around reference"),isOn:$detail)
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
