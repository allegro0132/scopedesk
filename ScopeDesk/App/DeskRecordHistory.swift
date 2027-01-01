#if PXIE_NATIVE_DESK && os(macOS)
import AppKit
import SwiftUI

extension DeskLiveReceiver {
    /// Changes the length around the same center. The complete record stays
    /// selected at every depth.
    func selectWindow(_ samples:Int) {
        let shape=recordShape,old=shape.range(window)
        var next=RecordWindow(samples:samples>=shape.points ? .max:samples)
        if window.start != nil {
            next=next.centered(on:old.lowerBound+old.count/2,shape.points,place:shape.place,trigger:Int(shape.trigger.rounded()))
        }
        window=next
    }
    func moveWindow(to fraction:Double) {
        guard fraction.isFinite else {return}
        let shape=recordShape
        window=window.centered(on:Int(fraction*Double(shape.points)),shape.points,place:shape.place,
                               trigger:Int(shape.trigger.rounded()))
    }
}

/// The analysis window of Live history, for one hardware record.
struct DeskRecordWindowMenu:View {
    @ObservedObject var rx:DeskLiveReceiver
    var body:some View {
        let shape=rx.recordShape,count=rx.window.count(shape.points)
        Menu {
            Text(L("Analysis window"))
            ForEach(RecordWindow.choices(shape.points),id:\.self) {n in
                Button {rx.selectWindow(n)} label:{
                    let label=(n==shape.points ? L("Whole record")+" · ":"")+sampleCountText(n)+" · "+compact(shape.seconds(Double(n)),"s")
                    if n==count {Label(label,systemImage:"checkmark")} else {Text(verbatim:label)}
                }
            }
            Divider()
            Button(L("Move window to trigger")) {rx.window.start=nil}
                .disabled(rx.window.start==nil || count==shape.points)
        } label:{
            Text(verbatim:L("Analysis window")+" · "+sampleCountText(count)).font(mono(11))
        }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .help(L("Samples of each record used for the canvas and all analysis. History shows the whole record."))
            .accessibilityIdentifier("desk.record.window")
    }
}

/// Steps through the records of a run. Any choice holds the display.
struct DeskRecordSlider:View {
    @ObservedObject var rx:DeskLiveReceiver
    var body:some View {
        let count=rx.history.frames.count,at=rx.recordIndex ?? 0
        HStack(spacing:6) {
            Button {rx.selectRecord(at-1)} label:{Image(systemName:"chevron.left")}
                .disabled(at==0).accessibilityLabel(L("Previous record")).help(L("Previous record"))
            // Without `step`: thousands of tick marks hide the track.
            Slider(value:Binding(get:{Double(at)},set:{rx.selectRecord(Int($0.rounded()))}),in:0...Double(max(1,count-1)))
                .accessibilityLabel(L("Trigger history"))
                .accessibilityValue(L("{0} of {1}",at+1,count))
                .help(L("{0} of {1}",at+1,count))
            Button {rx.selectRecord(at+1)} label:{Image(systemName:"chevron.right")}
                .disabled(at>=count-1).accessibilityLabel(L("Next record")).help(L("Next record"))
        }.disabled(!rx.canSelectRecord).controlSize(.small)
    }
}

/// Position of the selected record in its run and in time.
struct DeskTriggerBrowser:View {
    @ObservedObject var rx:DeskLiveReceiver
    @State private var typed=""

    private func go() {
        // The number that the card gave to the trigger, not the place in RAM.
        guard let n=Int(typed.trimmingCharacters(in:.whitespaces)) else {return}
        let list=rx.history.frames
        let at=list.index(of:n) ?? list.firstIndex {$0.label==typed || $0.ordinal==n}
        if let at {rx.selectRecord(at);typed=""}
    }
    private func fact(_ key:String,_ value:String)->some View {
        HStack {
            Text(verbatim:key).foregroundStyle(DeskColor.muted)
            Spacer()
            Text(verbatim:value).monospacedDigit()
        }
    }
    private func ticks(_ a:LiveRefFrame,_ b:LiveRefFrame)->String {
        compact(Double(b.reference-a.reference)*6.4e-9,"s",digits:6)
    }
    var body:some View {
        let list=rx.history.frames,at=rx.recordIndex
        VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(L("Record {0} / {1}",at.map {String($0+1)} ?? "—",list.count)).fontWeight(.semibold).monospacedDigit()
                Spacer()
                Button(L("Latest")) {rx.position=nil}.disabled(rx.position==nil)
                    .help(rx.running ? L("Show each new record as it arrives."):L("Show the last record of the run."))
                    .accessibilityIdentifier("desk.record.latest")
            }
            DeskRecordSlider(rx:rx)
            HStack {
                TextField(L("Trigger number"),text:$typed).textFieldStyle(.roundedBorder).onSubmit(go)
                    .accessibilityIdentifier("desk.record.number")
                Button(L("Go"),action:go).disabled(Int(typed.trimmingCharacters(in:.whitespaces))==nil)
            }.disabled(!rx.canSelectRecord)
            if let frame=rx.showing {
                fact(L("Trigger number"),frame.label)
                if let at,at>0 {
                    fact(L("Since previous record"),ticks(list[at-1],frame))
                    fact(L("Since first record"),ticks(list[0],frame))
                }
                if let missed=frame.event?.missed,missed>0 {
                    Text(L("{0} records before this one were overwritten.",missed)).foregroundStyle(DeskColor.amber)
                        .fixedSize(horizontal:false,vertical:true)
                }
                if at==nil {
                    Text(L("The buffer has overwritten this record. It stays here until you select another one."))
                        .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
                }
            }
        }.font(.callout).controlSize(.small)
    }
}

/// On the second row of the canvas while a run has more than one record.
struct DeskRecordSelector:View {
    @ObservedObject var rx:DeskLiveReceiver
    @State private var browsing=false
    private func step(_ offset:Int,_ icon:String,_ label:String,_ at:Int?)->some View {
        Button {rx.selectRecord((at ?? 0)+offset)} label:{Image(systemName:icon)}
            .accessibilityLabel(label).help(label)
            .disabled(!rx.canSelectRecord || (offset<0 ? (at ?? 0)==0:at.map {$0>=rx.history.frames.count-1} ?? false))
    }
    var body:some View {
        let count=rx.history.frames.count,at=rx.recordIndex
        HStack(spacing:6) {
            step(-1,"chevron.left",L("Previous record"),at)
            Button {browsing.toggle()} label:{
                Text(L("Record {0} / {1}",at.map {String($0+1)} ?? "—",count)).font(mono(11))
                    .foregroundStyle(rx.position==nil ? DeskColor.ink:DeskColor.accent)
            }
            .help(L("Select a record")).accessibilityIdentifier("desk.record.selector")
            .popover(isPresented:$browsing,arrowEdge:.bottom) {
                DeskTriggerBrowser(rx:rx).padding(14).frame(width:290).foregroundStyle(DeskColor.ink)
                    .environment(\.colorScheme,.dark)
            }
            step(1,"chevron.right",L("Next record"),at)
            if rx.running,rx.position != nil {
                Button {rx.position=nil} label:{Image(systemName:"forward.end.fill")}
                    .help(L("Latest")).accessibilityLabel(L("Latest"))
            }
        }.buttonStyle(.plain).fixedSize()
    }
}

/// The complete record, as History shows the complete memory of a software
/// trigger. The marked part is what the canvas gets.
struct DeskRecordHistory:View {
    private struct Wave {
        let key:UUID
        let view:RollingMemory.View
        let scales:[CenteredLevels.Scale]
        let card,peer:String
    }
    @ObservedObject var rx:DeskLiveReceiver
    let navigation:AnyView
    let recordMenu:AnyView
    let actions:AnyView
    let progress:AnyView?
    let analyze:()->Void
    @State private var wave:Wave?
    @State private var failure:String?
    @State private var automatic=true

    nonisolated private static func name(_ id:FleetBinding)->String {id.port==2 ? "A":id.port==3 ? "B":id.label}
    private var key:UUID? {rx.deepMode ? rx.deepCapture?.identity:rx.presentation?.revision}
    private var linked:Bool {!rx.deepMode && rx.busHistory != nil}
    private var state:String {rx.running && rx.held ? L("Display held"):rx.status}

    private func load() async {
        guard let key else {wave=nil;return}
        let deep=rx.deepMode ? rx.deepCapture:nil,shown=rx.presentation
        do {
            let next=try await Task.detached(priority:.userInitiated) { () throws -> Wave? in
                if let deep {
                    return Wave(key:key,view:RecordEnvelope.view(try RecordEnvelope.tiles(deep),points:deep.points,trigger:deep.triggerSample),
                                scales:deep.arm.scales,card:Self.name(deep.arm.settings.id),peer:"")
                }
                guard let frame=shown?.source.frame else {return nil}
                let other=shown?.listener?.frame
                return Wave(key:key,view:RecordEnvelope.view(RecordEnvelope.tiles(frame),points:frame.points,trigger:frame.zero,
                                                             other:other.map(RecordEnvelope.tiles)),
                            scales:frame.scales+(other?.scales ?? []),card:Self.name(frame.settings.id),peer:other.map {Self.name($0.settings.id)} ?? "")
            }.value
            guard !Task.isCancelled else {return}
            wave=next
            failure=nil
        } catch {if !Task.isCancelled {failure=error.scopeDescription}}
    }

    private var times:some View {
        let shape=rx.recordShape
        return HStack {
            Text(verbatim:compact(-shape.seconds(shape.trigger),"s"))
            Spacer()
            Text(verbatim:sampleCountText(shape.points)+" · "+compact(shape.seconds(Double(shape.points)),"s")+" · "+compact(1e9/shape.sampleNS,"S/s"))
            Spacer()
            Text(verbatim:"+"+compact(shape.seconds(Double(shape.points)-shape.trigger),"s"))
        }.monospacedDigit().font(.caption).foregroundStyle(DeskColor.muted)
            .help(L("Time from the hardware trigger."))
    }

    private var windowControls:some View {
        let shape=rx.recordShape,range=shape.range(rx.window)
        return VStack(alignment:.leading,spacing:9) {
            Text(L("Analysis window")).font(.headline)
            DeskRecordWindowMenu(rx:rx)
            Text(verbatim:compact(shape.seconds(Double(range.lowerBound)-shape.trigger),"s")+" … "+compact(shape.seconds(Double(range.upperBound)-shape.trigger),"s")).monospacedDigit()
            Button(L("Move window to trigger")) {rx.window.start=nil}.controlSize(.small)
                .disabled(rx.window.start==nil || range.count==shape.points)
                .accessibilityIdentifier("desk.record.trigger")
            Text(L("Drag on the waveform to move the window. Analyze shows this part on the canvas."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
    }

    var body:some View {
        let shape=rx.recordShape,range=shape.range(rx.window)
        let part=Double(range.lowerBound)/Double(shape.points)...Double(range.upperBound)/Double(shape.points)
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"waveform.path").font(.title2).foregroundStyle(DeskColor.accent)
                navigation
                Spacer()
                Circle().fill(rx.running && !rx.held ? DeskColor.accent:DeskColor.amber).frame(width:7,height:7)
                Text(verbatim:state).font(.system(size:12,weight:.medium)).lineLimit(1)
                Button(action:analyze) {Label(L("Analyze"),systemImage:"chart.xyaxis.line")}
                    .buttonStyle(.borderedProminent).tint(DeskColor.accent).accessibilityIdentifier("desk.record.analyze")
                recordMenu
                actions
            }.padding(.horizontal,18).frame(height:60)
            DeskDivider()
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:12) {
                    HStack(spacing:12) {
                        Text(L("Whole record")).font(.headline)
                        if rx.history.frames.count>1 && !rx.deepMode {DeskRecordSelector(rx:rx)}
                        Spacer()
                        progress
                        WaveformUnitPicker().labelsHidden().frame(width:95)
                        Toggle(L("Auto scale"),isOn:$automatic)
                    }.controlSize(.small).frame(height:25)
                    DeskLivePlot(view:wave?.view,automatic:automatic,card:wave?.card ?? "A",scales:wave?.scales,sine:nil,
                                 marker:linked || wave==nil ? nil:part,choose:{rx.moveWindow(to:$0)},peer:wave?.peer ?? "B")
                        .frame(minHeight:224)
                    times
                    if let text=failure ?? rx.message {
                        Text(verbatim:text).font(.callout).foregroundStyle(DeskColor.amber).textSelection(.enabled).lineLimit(3)
                    }
                }.padding(20)
                DeskDivider(vertical:true)
                ScrollView {
                    VStack(alignment:.leading,spacing:16) {
                        if !rx.deepMode && rx.history.frames.count>1 {
                            Text(L("Multi-record acquisition")).font(.headline)
                            DeskTriggerBrowser(rx:rx)
                            Divider()
                        }
                        if !linked {windowControls}
                        if rx.savingRecords || rx.openingRecords {
                            Divider()
                            HStack(spacing:8) {
                                ProgressView().controlSize(.small)
                                Text(rx.savingRecords ? L("Saving records…"):L("Reading saved records…"))
                            }
                        } else if let saved=rx.savedRecords {
                            Divider()
                            HStack {
                                Text(verbatim:saved.lastPathComponent).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button(L("Show in Finder")) {NSWorkspace.shared.activateFileViewerSelecting([saved])}
                            }.controlSize(.small)
                        }
                    }.padding(20).frame(maxWidth:.infinity,alignment:.leading)
                }.frame(width:322).background(DeskColor.panel)
            }
        }
        .task(id:key) {await load()}
    }
}
#endif
