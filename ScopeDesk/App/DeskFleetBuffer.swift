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
            if preset.field != PXIeRollingFront {Text(L("Buffer only")).foregroundStyle(DeskColor.amber)}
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
    private var current:FleetBuffer.Track {capture.tracks.first {$0.id==selected} ?? capture.tracks[0]}

    var body:some View {
        let t=current
        let spec=capture.plan.buffer!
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
                        try capture.frame(member,segment:segment,page:page)
                    }
                }.disabled(desk.locked).buttonStyle(.borderedProminent)
            }
            DeskFleetBufferPreview(track:t,segment:segment,page:page)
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
    }
}

private struct DeskFleetBufferPreview:View {
    let track:FleetBuffer.Track
    let segment:Int
    let page:Int
    struct Bin {
        var low=Int16(511)
        var high=Int16(-512)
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
        .task(id:[track.id.port,segment,page]) {
            rows=[];marker=nil
            let start=(page-1)*FullAnalogFile.pageSize
            let n=min(FullAnalogFile.pageSize,FullAnalogRecord.groups-start)
            let at=track.events[segment].origin.before-start
            let data=track.retained[segment]
            let result=await Task.detached(priority:.userInitiated) {
                let count=min(1200,n)
                return data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                    var bins=Array(repeating:Array(repeating:Bin(),count:count),count:2)
                    for j in 0..<(n*4) {
                        let index=(j/4)*count/n,ch=j%4/2
                        let word=raw.loadUnaligned(fromByteOffset:start*8+2*j,as:Int16.self)
                        let y=Int16(littleEndian:word)>>6
                        if y<bins[ch][index].low {bins[ch][index].low=y}
                        if y>bins[ch][index].high {bins[ch][index].high=y}
                    }
                    return bins
                }
            }.value
            guard !Task.isCancelled else {return}
            rows=result
            if (0..<n).contains(at) {marker=Double(at)/Double(n)}
        }
    }
}
#endif
