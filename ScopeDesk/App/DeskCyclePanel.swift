import SwiftUI

struct DeskCycleButton:View {
    let frame:ScopeFrame
    let hz:Double
    @State private var shown=false

    var body:some View {
        Button {shown=true} label:{
            Label(L("Cycle mean"),systemImage:"waveform.path")
        }.controlSize(.small).fixedSize()
            .accessibilityIdentifier("desk.aperture.cycles")
            .help(L("Average complete cycles on the full page using a measured spectral component."))
            .sheet(isPresented:$shown) {DeskCyclePanel(frame:frame,hz:hz)}
    }
}

struct DeskCyclePanel:View {
    @Environment(\.dismiss) private var dismiss
    let frame:ScopeFrame
    @State private var target:String
    @State private var run=0
    @State private var result:DeskCycleMean?
    @State private var error:String?
    @State private var ioError:String?
    @State private var cursor:Int?

    init(frame:ScopeFrame,hz:Double,preview:DeskCycleMean?=nil) {
        self.frame=frame
        _target=State(initialValue:String(format:"%.9g",hz/1e6))
        _result=State(initialValue:preview)
    }
    private var pending:Bool {result==nil && error==nil}
    private func calculate() async {
        guard result==nil else {return}
        let source=frame
        guard let mhz=Double(target.trimmingCharacters(in:.whitespacesAndNewlines)),
              DeskCycleMean.searchHz.contains(mhz*1e6) else {
            error=L("Enter a frequency from 2 to 500 MHz.")
            return
        }
        let job=Task.detached(priority:.userInitiated) {
            try DeskCycleMean.measure(source,near:mhz*1e6)
        }
        do {
            let value=try await withTaskCancellationHandler(operation:{try await job.value},onCancel:{job.cancel()})
            if !Task.isCancelled {result=value}
        } catch {if !Task.isCancelled {self.error=error.scopeDescription}}
    }
    private func save(_ data:DeskCycleMean) {
        let dialog=NSSavePanel()
        dialog.nameFieldStringValue="ScopeDesk-Cycle-Mean.csv"
        guard dialog.runModal() == .OK,let url=dialog.url else {return}
        do {
            try data.csv().write(to:url,options:.atomic)
            ioError=nil
        } catch {ioError=error.scopeDescription}
    }
    private func readout(_ title:String,_ value:String,_ color:Color)->some View {
        VStack(alignment:.leading,spacing:5) {
            Text(title).font(.system(size:11)).foregroundStyle(DeskColor.muted)
            Text(verbatim:value).font(mono(17,.semibold)).foregroundStyle(color)
        }.frame(maxWidth:.infinity,alignment:.leading).padding(12)
            .background(DeskColor.background,in:RoundedRectangle(cornerRadius:8))
    }
    private func number(_ v:Double)->String {String(format:"%.5g",v)}

    private func graph(_ data:DeskCycleMean)->some View {
        let span=max(1e-10,data.traces.flatMap { t in t.values.map{abs($0-t.mean)} }.max() ?? 0)*1.12
        return GeometryReader { proxy in
            Canvas { context,size in
                let g=PlotGeometry(size)
                g.grid(&context,rows:4,columns:5)
                for i in 0...5 {
                    let p=Double(i)/5
                    let ns=p*data.periodPS*0.001
                    g.label(String(format:"%.4g ns",ns),g.x(p),g.y(1)+14,&context,
                            anchor:i==0 ? .leading:i==5 ? .trailing:.center)
                }
                for j in 0...4 {
                    g.label(String(format:"%.3g",span*Double(2-j)/2),g.left-7,g.y(Double(j)/4),
                            &context,anchor:.trailing)
                }
                if let i=cursor,data.timesPS.indices.contains(i) {
                    g.rule(data.timesPS[i]/data.periodPS,color:DeskColor.muted,&context)
                }
                for trace in data.traces {
                    let color=DeskColor.trace(trace.name)
                    var line=Path()
                    for i in trace.values.indices {
                        let t=data.timesPS[i]/data.periodPS
                        let point=CGPoint(x:g.x(t),y:g.y(0.5-0.5*(trace.values[i]-trace.mean)/span))
                        if i==0 {line.move(to:point)} else {line.addLine(to:point)}
                        let r:CGFloat=i==cursor ? 4:data.counts.count>64 ? 1.5:2.5
                        context.fill(Path(ellipseIn:CGRect(x:point.x-r,y:point.y-r,width:2*r,height:2*r)),with:.color(color))
                    }
                    context.stroke(line,with:.color(color.opacity(0.9)),lineWidth:1.5)
                }
            }.contentShape(Rectangle())
                .onContinuousHover { event in
                    switch event {
                    case .active(let p):
                        let ps=PlotGeometry(proxy.size).fraction(p)*data.periodPS
                        cursor=data.timesPS.indices.min{abs(data.timesPS[$0]-ps)<abs(data.timesPS[$1]-ps)}
                    case .ended:cursor=nil
                    }
                }
        }.frame(height:218).padding(.horizontal,10).padding(.vertical,6)
            .background(DeskColor.background,in:RoundedRectangle(cornerRadius:9))
    }

    @ViewBuilder private func summary(_ data:DeskCycleMean)->some View {
        HStack(spacing:10) {
            readout(L("Measured tone"),String(format:"%.6f MHz",data.frequencyHz/1e6),DeskColor.accent)
            readout(L("Complete cycles"),String(data.cycles),DeskColor.ink)
            if let angle=data.phaseDeg {
                readout(data.traces[1].name+" − "+data.traces[0].name,String(format:"%+.3f°",angle),DeskColor.blue)
            } else {
                readout(L("Period"),String(format:"%.5g ns",data.periodPS/1000),DeskColor.blue)
            }
        }
        HStack {
            Text(L("One period · mean removed per input"))
            Spacer()
            Text(data.display.title).foregroundStyle(DeskColor.muted)
        }.font(.system(size:12,weight:.medium))
        graph(data)
        HStack(spacing:14) {
            if let i=cursor,data.counts.indices.contains(i) {
                Text(verbatim:String(format:"%.4f ns",data.timesPS[i]*0.001))
                Text(sampleCountText(data.counts[i]))
                ForEach(data.traces,id:\.name) { t in
                    Text(verbatim:t.name+"  Δ "+number(t.values[i]-t.mean)+"   σ "+number(t.scatter[i]))
                        .foregroundStyle(DeskColor.trace(t.name))
                }
            } else {
                Text(L("{0} bins · {1} to {2} samples per bin",data.counts.count,data.counts.min()!,data.counts.max()!))
                Spacer()
                Text(L("Hover for the mean and sample spread."))
            }
        }.font(mono(11)).foregroundStyle(DeskColor.muted).frame(height:16)
        Grid(horizontalSpacing:18,verticalSpacing:6) {
            GridRow {
                Text(L("Channel"))
                Text(L("Mean"))
                Text(L("Tone peak"))
                Text(L("Phase span · 16 blocks"))
            }.font(.caption).foregroundStyle(DeskColor.muted)
            ForEach(data.traces,id:\.name) { t in
                GridRow {
                    Text(verbatim:t.name).foregroundStyle(DeskColor.trace(t.name)).frame(width:70)
                    Text(verbatim:compact(t.mean,frame.unit,digits:6)).frame(maxWidth:.infinity)
                    Text(verbatim:compact(t.peak,frame.unit,digits:6)).frame(maxWidth:.infinity)
                    Text(verbatim:String(format:"%.3f°",t.phaseSpanDeg)).frame(maxWidth:.infinity)
                }.font(mono(12))
            }
        }
    }

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(L("Cycle mean"),systemImage:"waveform.path").font(.title2.bold())
                Spacer()
                Text(frame.metadata.details["simulated"]=="true" ? L("Simulation"):L("Nominal timing"))
                    .font(.callout).foregroundStyle(DeskColor.amber)
                Button {dismiss()} label:{Image(systemName:"xmark.circle.fill")}.buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction).accessibilityLabel(L("Close"))
            }
            Text(frame.source).lineLimit(1).truncationMode(.middle).foregroundStyle(DeskColor.muted)
            HStack {
                Text(L("Search near"))
                TextField("MHz",text:$target).frame(width:92).disabled(pending)
                Text(verbatim:"MHz")
                Button(L("Measure")){result=nil;cursor=nil;error=nil;ioError=nil;run+=1}
                    .disabled(pending).keyboardShortcut(.defaultAction)
                Spacer()
                Text(L("Full page · {0} samples",frame.count)).foregroundStyle(DeskColor.muted)
            }
            if let result { summary(result) }
            else if let error {
                Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(DeskColor.amber)
                    .frame(maxWidth:.infinity,minHeight:340)
            } else {
                ProgressView().frame(maxWidth:.infinity,minHeight:340)
            }
            HStack(spacing:16) {
                Text(ioError ?? L("Points show bin averages from this page. Averaging hides single events. Phase here cannot verify hardware synchronization."))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                Spacer()
                Button(L("Save cycle CSV…")){if let result {save(result)}}.disabled(result==nil)
            }
        }.padding(22).frame(width:762).background(DeskColor.panel)
            .preferredColorScheme(.dark).task(id:run){await calculate()}
    }
}
