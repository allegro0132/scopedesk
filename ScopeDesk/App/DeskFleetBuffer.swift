#if os(macOS)
import SwiftUI

#if PXIE_NATIVE_DESK
struct DeskFleetBufferControls:View {
    @ObservedObject var console:DeskFleetConsole
    let settings:FleetPlan.Buffer
    var body:some View {
        HStack(spacing:16) {
            Picker(L("Trigger"),selection:Binding(get:{settings.analog},set:{v in
                console.edit {p in
                    p.buffer?.analog=v
                    if !v && settings.segments==1 {p.buffer?.segments=2}
                }
            })) {
                Text(L("Internal reference")).tag(false)
                Text(L("Analog edge")).tag(true)
            }.pickerStyle(.segmented).frame(width:270)
            Picker(L("Record count"),selection:Binding(get:{settings.segments},set:{v in
                console.edit {$0.buffer?.segments=v}
            })) {
                ForEach(settings.analog ? [1,2,4,8,16]:[2,4,8,16],id:\.self) {n in Text(String(n)).tag(n)}
            }.frame(width:132)
            Text(verbatim:"2.5 GS/s/ch").monospacedDigit()
            Spacer()
            Label(String(format:"≤ %.0f MiB",ceil(Double(console.selected.reservedBytes)/1048576)),
                  systemImage:"memorychip")
        }
    }
}

struct DeskFleetFrontControls:View {
    @ObservedObject var console:DeskFleetConsole
    let id:FleetBinding
    var body:some View {
        let preset=console.preset(id)
        return HStack(spacing:14) {
            Picker(L("Input span"),selection:Binding(get:{preset.rangeMV},set:{v in console.configure(id,mv:v)})) {
                ForEach(TomicProfile.testRanges,id:\.self) {v in
                    Text(verbatim:"\(v) mVpp").tag(v)
                }
            }.frame(width:174)
            Picker(L("Bandwidth"),selection:Binding(get:{preset.bandMHz},set:{v in console.configure(id,mhz:v)})) {
                ForEach(TomicFrontPreset.bands,id:\.self) {v in Text(verbatim:"\(v) MHz").tag(v)}
            }.frame(width:155)
            Text(verbatim:"CH 0 + CH 1 · DC · 1 MΩ").foregroundStyle(DeskColor.muted)
            if preset.field != PXIeRollingFront {
                Text(preset.rangeMV==1000 ? L("Buffer and hardware trigger"):L("Buffer only")).foregroundStyle(DeskColor.amber)
            }
        }
    }
}

struct DeskFleetEdgeControls:View {
    @ObservedObject var console:DeskFleetConsole
    let row:FleetDevice
    let member:FleetPlan.Member
    private var edge:FleetPlan.Edge {member.edge ?? .zero}
    private var preset:TomicFrontPreset {row.front ?? console.preset(row.id)}
    private func binding<T>(_ key:WritableKeyPath<FleetPlan.Edge,T>) -> Binding<T> {
        Binding(get:{edge[keyPath:key]},set:{v in console.editEdge(row.id) {$0[keyPath:key]=v}})
    }
    var body:some View {
        HStack(spacing:14) {
            Picker(L("Trigger"),selection:binding(\.input)) {
                Text(verbatim:"CH 0").tag(0)
                Text(verbatim:"CH 1").tag(1)
            }.frame(width:142)
            Picker(L("Analog edge"),selection:binding(\.rising)) {
                Text(L("Rising")).tag(true)
                Text(L("Falling")).tag(false)
            }.labelsHidden().pickerStyle(.segmented).frame(width:140)
            Text(L("Trigger level")).foregroundStyle(DeskColor.muted)
            Slider(value:Binding(get:{Double(edge.steps)},set:{v in
                console.editEdge(row.id) {$0.steps=Int(v.rounded())}
            }),in:-100...100,step:1).frame(maxWidth:210)
            Stepper((edge.choice(preset)?.levelText ?? "—")+" mV",value:binding(\.steps),in:-100...100)
                .monospacedDigit().fixedSize()
        }
    }
}

struct DeskFleetBufferProgress:View {
    let run:any FleetPreview
    var body:some View {
        TimelineView(.periodic(from:.now,by:0.16)) { _ in
            let progress=run.fractions
            let finished=run.finished
            let failures=run.failures
            ForEach(run.plan.ordered) {m in
                HStack {
                    Text(m.id.label).monospaced().frame(width:48)
                    if let failure=failures[m.id] {
                        Text(failure).foregroundStyle(DeskColor.amber)
                    } else if finished.contains(m.id) {
                        Label(L("Readout verified"),systemImage:"checkmark.circle").foregroundStyle(DeskColor.accent)
                    } else if let fraction=progress[m.id] {
                        ProgressView(value:fraction)
                        Text(String(format:"%.0f%%",100*fraction)).monospacedDigit()
                    } else {
                        ProgressView().controlSize(.small)
                        Text(L("Arming or waiting for trigger…"))
                    }
                    Spacer()
                }
            }
        }
    }
}
#endif

struct DeskFleetBufferHistory:View {
    @ObservedObject var desk:DeskModel
    let capture:FleetBuffer
    @State private var selected:FleetBinding?
    @State private var segment=0
    @State private var measuring=false
    @State private var phase:FleetDeskew?
    @State private var editingADC=false
    @State private var interleave:FleetDeskew?
    @State private var page=FullAnalogFile.referencePage
    @State private var compensate=true
    @State private var checked:FleetBuffer.Compensation?
    @State private var rejected:FleetBuffer.SignalKey?
    private func explanation(_ result:Result<BufferInterleave.Channel,LiveInterleave.Failure>)->String {
        switch result {
        case .success(let channel):
            let f=channel.fit
            let metrics=String(format:"%+.2f%%  %+.1f ps  %.1f dB",
                               (f.pair.oddOverEven-1)*100,f.pair.skewPS,f.reductionDB)
            if let hz=f.frequencyHz {
                return metrics+" · "+L("Tone at {0} MHz",String(format:"%.3f",hz*1e-6))
            }
            return metrics
        case .failure(.weak):return L("Raw · insufficient signal")
        case .failure(.clipped):return L("Raw · near clipping")
        case .failure(.inconsistent):return L("Raw · inconsistent fit")
        default:return L("Raw · no verified improvement")
        }
    }
    private var current:FleetBuffer.Track {capture.tracks.first {$0.id==selected} ?? capture.tracks[0]}

    var body:some View {
        let t=current
        let spec=capture.plan.buffer!
        let key=compensate ? FleetBuffer.SignalKey(t,segment):nil
        let fit=key==checked?.key ? checked:nil
        let active=fit?.mode != nil ? fit:nil
        let pending=key != nil && fit==nil && rejected != key
        return VStack(alignment:.leading,spacing:14) {
            HStack {
                Label((spec.analog ? L("Analog edge"):L("Internal reference"))+" · 2.5 GS/s/ch",
                      systemImage:"waveform").foregroundStyle(DeskColor.accent)
                Spacer()
                Text(String(format:"%.3f MSa/ch · %d DMA",Double(2*FullAnalogRecord.groups)/1e6,t.report.physicalReads))
                    .monospacedDigit().foregroundStyle(DeskColor.muted)
            }
            if let source=capture.plan.source {
                HStack {
                    Label(L("{0} → PXI_Trig0 · {1} listener receipts · Phase unverified",source.label,capture.tracks.count-1),
                          systemImage:"point.3.connected.trianglepath.dotted").foregroundStyle(DeskColor.accent)
                    Spacer()
                    if let clock=capture.clock {DeskFleetClock(clock:clock)}
                    Button(L("Compare modules and correct delay")) {measuring=true}
                        .sheet(isPresented:$measuring) {
                            DeskFleetPhase(desk:desk,console:desk.fleet,capture:.buffer(capture,segment),remembered:$phase)
                        }
                }
            }
            if let dma=capture.parallelDMA {
                HStack {
                    Label(L("Parallel Buffer readout"),systemImage:"arrow.down.to.line")
                    Text(verbatim:String(format:"%.1f MB/s",dma.aggregateMBs))
                    Spacer()
                    Text(L("{0} overlapping intervals · {1} µs",dma.overlappingPairs,String(dma.overlapUS)))
                }.font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                 .help(L("Total DMA bytes including alignment and wrap reads divided by the readout time. Overlap requires increasing hardware byte counts on both modules."))
            }
            if !capture.missing.isEmpty {
                Text(L("No verified recording for {0}.",capture.missing.map(\.label).joined(separator:", ")))
                    .foregroundStyle(DeskColor.amber)
            }
            HStack {
                Picker(L("Module"),selection:Binding(get:{t.id},set:{v in selected=v})) {
                    ForEach(capture.tracks) {entry in Text(entry.id.label).tag(entry.id)}
                }.frame(width:133)
                Picker(L("Record count"),selection:$segment) {
                    ForEach(t.events.indices,id:\.self) {i in Text(L("Segment {0}",i+1)).tag(i)}
                }.labelsHidden().frame(width:115)
                Stepper(L("Page {0}/{1}",page,FullAnalogFile.pages),value:$page,in:1...FullAnalogFile.pages)
                    .fixedSize()
                Button(L("Reference page")) {page=FullAnalogFile.referencePage}
                Spacer()
                Button(L("Inspect waveform")) {
                    let plan=capture.plan,member=t.id
                    desk.inspectModule(plan,member:member) { [capture,segment,page] in
                        try capture.frame(member,segment:segment,page:page,compensation:active)
                    }
                }.disabled(desk.locked || pending).buttonStyle(.borderedProminent)
            }
            HStack(spacing:14) {
                Toggle(L("Interleaved ADC correction"),isOn:$compensate)
                    .toggleStyle(.switch).controlSize(.small)
                    .help(L("Per segment and input. Shows gain mismatch, ADC skew and validation improvement. The DMA recording stays raw."))
                if pending {
                    ProgressView().controlSize(.small)
                    Text(L("Checking this segment…")).foregroundStyle(DeskColor.muted)
                } else if let fit {
                    ForEach(0..<2,id:\.self) {i in
                        Text(verbatim:ScopeFrame.pairNames[i]+"  "+explanation(fit.view.channels[i]))
                            .foregroundStyle(i==0 ? DeskColor.accent:DeskColor.amber)
                            .fixedSize(horizontal:false,vertical:true)
                    }
                } else if compensate {
                    Text(L("Raw · no verified improvement")).foregroundStyle(DeskColor.muted)
                }
                Spacer(minLength:0)
            }.font(.caption.monospacedDigit())
            DeskFleetBufferPreview(track:t,segment:segment,page:page,compensation:active)
            HStack(spacing:18) {
                Text(verbatim:"Pair 01").foregroundStyle(DeskColor.accent)
                Text(verbatim:"Pair 23").foregroundStyle(DeskColor.amber)
                Text(L("Nominal timing")).foregroundStyle(DeskColor.muted)
                Spacer()
                Button(L("ADC interleaving")) {editingADC=true}
                    .sheet(isPresented:$editingADC) {
                        DeskFleetPhase(desk:desk,console:desk.fleet,
                            capture:.buffer(capture,segment,module:t.id),remembered:$interleave)
                    }
                Text(verbatim:"T = \(t.events[segment].reference) · TDC 0x\(String(t.events[segment].tdcWord,radix:16))")
                    .font(.system(.caption,design:.monospaced))
            }
        }
        .task(id:key) {
            guard let key,checked?.key != key else {return}
            checked=nil
            rejected=nil
            let worker=Task.detached(priority:.userInitiated) {
                try FleetBuffer.Compensation(t,segment:key.segment)
            }
            do {
                let value=try await withTaskCancellationHandler(operation:{try await worker.value},
                                                                onCancel:{worker.cancel()})
                guard !Task.isCancelled,value.key==key else {return}
                checked=value
            } catch {
                if !Task.isCancelled {rejected=key}
            }
        }
    }
}

private struct DeskFleetBufferPreview:View {
    let track:FleetBuffer.Track
    let segment:Int
    let page:Int
    let compensation:FleetBuffer.Compensation?
    struct Key:Equatable {
        let source:FleetBuffer.SignalKey?
        let page:Int
        let mode:ScopeFrame.BufferView?
    }
    struct Bin:Sendable {
        var low=Double.infinity
        var high = -Double.infinity
    }
    @State private var rows=[[Bin]]()
    @State private var marker:Double?
    var body:some View {
        Canvas {context,size in
            for (i,row) in rows.enumerated() {
                var p=Path()
                let center=size.height*(i==0 ? 0.25:0.75)
                for (j,bin) in row.enumerated() {
                    let x=size.width*(Double(j)+0.5)/Double(row.count)
                    let a=center-size.height*Double(bin.high)/2160
                    let b=center-size.height*Double(bin.low)/2160
                    p.move(to:.init(x:x,y:a))
                    p.addLine(to:.init(x:x,y:max(a+1,b)))
                }
                context.stroke(p,with:.color(i==0 ? DeskColor.accent:DeskColor.amber),lineWidth:1)
            }
            if let marker {
                var p=Path()
                p.move(to:.init(x:size.width*marker,y:0))
                p.addLine(to:.init(x:size.width*marker,y:size.height))
                context.stroke(p,with:.color(DeskColor.muted),style:StrokeStyle(lineWidth:1,dash:[4,4]))
            }
        }.background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
        .task(id:Key(source:FleetBuffer.SignalKey(track,segment),page:page,mode:compensation?.mode)) {
            rows=[];marker=nil
            let start=(page-1)*FullAnalogFile.pageSize
            let length=min(FullAnalogFile.pageSize,FullAnalogRecord.groups-start)
            let at=track.events[segment].origin.before
            let work=Task.detached(priority:.userInitiated) {
                let data:[[Double]],first:Int
                if let compensation {
                    guard compensation.key==FleetBuffer.SignalKey(track,segment) else {throw FleetBuffer.Witness.invalid}
                    let part=try compensation.view.page(start..<(start+length))
                    data=part.codes;first=part.groups.lowerBound
                } else {
                    data=try track.codes(segment:segment,start:start,count:length)
                    first=start
                }
                let n=data[0].count/2,count=min(1200,n)
                var bins=Array(repeating:Array(repeating:Bin(),count:count),count:2)
                for i in 0..<2 {
                    try Task.checkCancellation()
                    for (k,y) in data[i].enumerated() {
                        let j=k/2*count/n
                        if y<bins[i][j].low {bins[i][j].low=y}
                        if y>bins[i][j].high {bins[i][j].high=y}
                    }
                }
                return (bins,first,n)
            }
            let result=await withTaskCancellationHandler(operation:{try? await work.value},onCancel:{work.cancel()})
            guard !Task.isCancelled,let (bins,first,n)=result else {return}
            rows=bins
            if (0..<n).contains(at-first) {marker=Double(at-first)/Double(n)}
        }
    }
}
#endif
