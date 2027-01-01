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
        let count=rx.displayHistory.frames.count,at=rx.recordIndex ?? 0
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
        let list=rx.displayHistory.frames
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
        let list=rx.displayHistory.frames,at=rx.recordIndex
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
            .disabled(!rx.canSelectRecord || (offset<0 ? (at ?? 0)==0:at.map {$0>=rx.displayHistory.frames.count-1} ?? false))
    }
    var body:some View {
        let count=rx.displayHistory.frames.count,at=rx.recordIndex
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

/// History has its own viewport. Navigating it never edits the analysis window.
struct HistoryMotion {
    mutating func track(_ event:NSEvent,_ point:CGPoint,_ size:CGSize,points:Int,view:RollingMemory.View?,automatic:Bool,sampledInput:Int?=nil)->Bool {
        guard let view=view else {return false}
        let anchor=point.x/size.width
        switch event.type {
        case .smartMagnify:
            smartZoom(points,anchor:anchor)
        case .magnify:
            zoom(points,anchor:anchor,delta:event.magnification,began:event.phase.contains(.began),
                        ended:event.phase.contains(.ended) || event.phase.contains(.cancelled))
        case .scrollWheel:
            guard event.hasPreciseScrollingDeltas else {return false}
            let momentum = !event.momentumPhase.isEmpty
            scroll(points,view:view,automatic:automatic,location:point,size:size,dx:event.scrollingDeltaX,
                          dy:event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY:event.scrollingDeltaY,
                          began:event.phase.contains(.began) || (event.phase.isEmpty && !momentum),momentum:momentum,sampledInput:sampledInput)
        default:return false
        }
        return true
    }

    private enum Axis {case time,channel(Int)}
    private var pan=ScopePan()
    private var axis:Axis?
    private var pinch:TimeZoomMotion?
    private var magnification=1.0
    private(set) var horizontal:ScopeViewport?
    var vertical=[Int:DeskModel.Vertical]()

    func viewport(_ points:Int)->ScopeViewport {
        let bounds=0..<points
        if let horizontal,horizontal.bounds==bounds {return horizontal}
        return ScopeViewport(bounds)
    }
    mutating func smartZoom(_ points:Int,anchor:Double) {
        var next=viewport(points)
        if next.travel>0 || !vertical.isEmpty {self=Self();return}
        next.magnify(2,anchor:anchor)
        horizontal=next
    }
    mutating func zoom(_ points:Int,anchor:Double,delta:Double,began:Bool,ended:Bool) {
        if began || pinch==nil {
            pinch=TimeZoomMotion(origin:viewport(points),anchor:anchor,triggerAnchor:nil,centered:false,pan:nil)
            magnification=1
        }
        magnification=max(0.001,magnification+delta)
        horizontal=pinch?.view(magnification)
        if ended {pinch=nil}
    }
    mutating func scroll(_ points:Int,view:RollingMemory.View,automatic:Bool,location:CGPoint,size:CGSize,
                         dx:Double,dy:Double,began:Bool,momentum:Bool,sampledInput:Int?=nil) {
        if began {pan=ScopePan();axis=nil}
        guard dx != 0 || dy != 0 else {return}
        if axis==nil {
            guard !momentum else {return}
            let count=view.other==nil ? 2:4
            let lane=sampledInput ?? min(count-1,max(0,Int(location.y/size.height*Double(count))))
            axis=abs(dx)>abs(dy) ? .time:.channel(lane)
        }
        switch axis {
        case .time:
            var next=viewport(points)
            pan.move(&next,deltaX:dx,width:size.width)
            horizontal=next
        case .channel(let lane):
            guard !momentum,dy != 0 else {return}
            var style=vertical[lane] ?? .init()
            if style.baseDivision==nil {
                let tiles=lane<2 ? view.columns:(view.other ?? [])
                guard !tiles.isEmpty else {return}
                let low=tiles.reduce(511) {min($0,Int(lane%2==0 ? $1.lo0:$1.lo1))}
                let high=tiles.reduce(-512) {max($0,Int(lane%2==0 ? $1.hi0:$1.hi1))}
                style.center=automatic ? Double(high+low)/2:0
                style.baseDivision=automatic ? Double(max(16,high-low)):1024
            }
            style.zoom(delta:dy,division:style.baseDivision ?? 1024)
            vertical[lane]=style
        case nil:break
        }
    }
}

/// The complete record, as History shows the complete memory of a software
/// trigger. The marked part is what the canvas gets.
struct DeskRecordHistory:View {
    private struct Wave {
        let view:RollingMemory.View
        let scales:[CenteredLevels.Scale]
        let card,peer:String
        let sampledInput:Int?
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
    private var key:UUID? {rx.windowedRecord?.identity ?? rx.presentation?.revision}
    private var linked:Bool {rx.busHistory != nil}
    private var state:String {rx.running && rx.held ? L("Display held"):rx.status}

    private struct Request:Equatable {
        let key:UUID?
        let range:Range<Int>
    }
    @State private var sampler=HistorySampler()
    @State private var motion=HistoryMotion()
    private var viewport:ScopeViewport {motion.viewport(rx.recordShape.points)}
    private var visible:Range<Int> {
        guard let view=wave?.view,view.endSample<=rx.recordShape.points else {return viewport.range}
        return Int(view.firstSample)..<Int(view.endSample)
    }
    private func reset() {motion=HistoryMotion()}

    private func track(_ event:NSEvent,_ point:CGPoint,_ size:CGSize)->Bool {
        motion.track(event,point,size,points:rx.recordShape.points,view:wave?.view,automatic:automatic,sampledInput:wave?.sampledInput)
    }

    private func load(_ request:Request) async {
        let pair=rx.matchedGroup,shown=rx.presentation
        let deep:(any RecordSamples)?=pair.flatMap {MemoryRecord($0.source)} ?? rx.windowedRecord
        guard request.key != nil,let frame=deep?.arm ?? pair?.source ?? shown?.source.frame else {wave=nil;return}
        let other=pair?.listener ?? (deep==nil ? shown?.listener?.frame:nil)
        do {
            let view=try await sampler.read(frame,deep:deep,other:other,range:request.range)
            guard !Task.isCancelled else {return}
            wave=Wave(view:view,scales:frame.scales+(other?.scales ?? []),card:Self.name(frame.settings.id),
                      peer:other.map {Self.name($0.settings.id)} ?? "",sampledInput:frame.settings.io.oneChannel?.input)
            failure=nil
        } catch {if !Task.isCancelled {failure=error.scopeDescription}}
    }

    private var times:some View {
        let shape=rx.recordShape,range=visible
        func time(_ n:Int)->String {
            let seconds=shape.seconds(Double(n)-shape.trigger)
            return (seconds>0 ? "+":"")+compact(seconds,"s",digits:7)
        }
        return HStack {
            Text(verbatim:time(range.lowerBound))
            Spacer()
            Text(verbatim:sampleCountText(range.count)+" · "+compact(shape.seconds(Double(range.count)),"s")+" · "+compact(1e9/shape.sampleNS,"S/s"))
            Spacer()
            Text(verbatim:time(range.upperBound))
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
            Text(L("Pinch to zoom. Swipe with two fingers horizontally to pan or vertically to scale a channel. Drag to move the analysis window. Press ⌘0 for the whole record."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
    }

    var body:some View {
        let shape=rx.recordShape,range=shape.range(rx.window)
        let shown=visible,selection=range.clamped(to:shown)
        let start=Double(selection.lowerBound-shown.lowerBound)/Double(shown.count)
        let end=Double(selection.upperBound-shown.lowerBound)/Double(shown.count)
        let request=Request(key:key,range:viewport.range)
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
                        Button(action:reset) {Text(L("Whole record")).font(.headline)}
                            .buttonStyle(.plain).keyboardShortcut("0",modifiers:.command)
                            .foregroundStyle(viewport.travel>0 || !motion.vertical.isEmpty ? DeskColor.accent:DeskColor.ink)
                        if viewport.travel>0 {Text(verbatim:compact(viewport.zoom)+"×").font(mono(11))}
                        if rx.displayHistory.frames.count>1 {DeskRecordSelector(rx:rx)}
                        Spacer()
                        progress
                        WaveformUnitPicker().labelsHidden().frame(width:95)
                        Toggle(L("Auto scale"),isOn:$automatic)
                            .onChange(of:automatic) {_ in motion.vertical.removeAll()}
                    }.controlSize(.small).frame(height:25)
                    DeskLivePlot(view:wave?.view,automatic:automatic,card:wave?.card ?? "A",scales:wave?.scales,sine:nil,
                                 marker:linked || wave==nil || selection.isEmpty ? nil:start...end,
                                 choose:{fraction in
                                     rx.moveWindow(to:(Double(shown.lowerBound)+fraction*Double(shown.count))/Double(shape.points))
                                 },peer:wave?.peer ?? "B",vertical:motion.vertical,selectable:!linked && wave != nil,
                                 sampledInput:wave?.sampledInput)
                        .background(PlotTrackpad(history:track))
                        .frame(minHeight:224)
                    times
                    if let text=failure ?? rx.message {
                        Text(verbatim:text).font(.callout).foregroundStyle(DeskColor.amber).textSelection(.enabled).lineLimit(3)
                    }
                }.padding(20)
                DeskDivider(vertical:true)
                ScrollView {
                    VStack(alignment:.leading,spacing:16) {
                        if rx.displayHistory.frames.count>1 {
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
        .onChange(of:shape.points) {_ in reset()}
        .task(id:request) {await load(request)}
    }
}

/// Sample indices are local to the retained interval. Read only the selected
/// raw window for analysis, even after the ring has wrapped many times.
struct LiveHistoryRange:Sendable {
    let card:FleetBinding
    let recording:SD200LiveRecording
    let progress:RollingMemory.Progress
    var count:Int {progress.retained/4}
    var rate:Double {recording.memory.rate.samplesPerSecond}
    var choices:[Int] {
        let limit=min(count,2*SD200LiveRecording.pageGroups)
        return (10...19).map {1 << $0}.filter {$0<limit}+[limit]
    }
    init?(_ live:FleetRecording,card:FleetBinding) {
        let peers=live.plan.timing == .sharedStart ? live.tracks.map {$0.recording.memory}:[]
        guard let rec=live.tracks.first(where:{$0.id==card})?.recording,
              let p=rec.memory.retained(with:peers),p.retained>0 else {return nil}
        self.card=card
        recording=rec
        progress=p
    }
    func window(samples:Int,secondsBehind:Double)->Range<Int> {
        let n=min(count,2*SD200LiveRecording.pageGroups,max(2,samples & ~1))
        let center=Double(count)-secondsBehind*rate
        let start=min(count-n,max(0,Int(((center-Double(n)/2)/2).rounded())*2))
        return start..<(start+n)
    }
    func secondsBehind(_ range:Range<Int>)->Double {
        Double(count-range.lowerBound-range.count/2)/rate
    }
    func initial(_ frame:ScopeFrame?)->Range<Int> {
        let first=frame?.startS.map {Int(($0*rate).rounded())-Int(progress.groups.lowerBound)*2} ?? count
        let n=frame?.count ?? 65536
        let behind=first<0 || first+n>count ? 0:Double(count-first-n/2)/rate
        return window(samples:n,secondsBehind:behind)
    }
    func feed(_ range:Range<Int>)->DeskFeed {
        let base=Int(progress.groups.lowerBound-recording.receipt.firstGroup)
        return .saved(recording,base+range.lowerBound/2+range.count/4)
    }
    func overview(_ range:Range<Int>)->RollingMemory.View? {
        let memory=recording.memory,q=RollingMemory.tile/4
        guard !range.isEmpty,range.lowerBound>=0,range.upperBound<=count else {return nil}
        if range.count>262144 {
            let a=range.lowerBound/q,b=(range.upperBound+q-1)/q
            return memory.view(columns:4096,latestGroups:(b-a)*q/2,shared:progress,skipTiles:count/q-b)
        }
        let first=progress.groups.lowerBound*2+UInt64(range.lowerBound),end=first+UInt64(range.count)
        guard let (data,_)=DeskFeed.copy(memory,(first/2)..<((end+1)/2)) else {return nil}
        let width=(range.count+4095)/4096,full=range.count/width,tail=range.count%width
        var bins=[PXIeRollingTile](repeating:.init(),count:full+(tail==0 ? 0:1))
        data.withUnsafeBytes {raw in
            let start=raw.baseAddress!.assumingMemoryBound(to:Int16.self)+2*Int(first%2)
            PXIeRollingEnvelopeWidth(start,&bins,UInt32(full),UInt32(width))
            if tail>0 {PXIeRollingEnvelopeWidth(start+2*full*width,&bins[full],1,UInt32(tail))}
        }
        return .init(progress:progress,firstSample:first,endSample:end,columns:bins,detail:nil,crossing:nil)
    }
}

struct DeskStoppedHistory:View {
    let history:LiveHistoryRange
    let initial:Range<Int>
    let navigation:AnyView
    let analyze:(Range<Int>)->Void
    @State private var chosen:Range<Int>?
    @State private var motion=HistoryMotion()
    @State private var automatic=true
    @State private var wave:RollingMemory.View?
    private var range:Range<Int> {chosen ?? initial}
    private var viewport:ScopeViewport {motion.viewport(history.count)}
    private var visible:Range<Int> {
        guard let wave else {return viewport.range}
        let base=history.progress.groups.lowerBound*2
        return Int(wave.firstSample-base)..<Int(wave.endSample-base)
    }
    private func track(_ event:NSEvent,_ point:CGPoint,_ size:CGSize)->Bool {
        motion.track(event,point,size,points:history.count,view:wave,automatic:automatic)
    }
    private func time(_ sample:Int)->String {compact(Double(sample-history.count)/history.rate,"s",digits:7)}
    private var controls:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(L("Analysis window")).font(.headline)
            Menu {
                ForEach(history.choices,id:\.self) {n in
                    Button {
                        chosen=history.window(samples:n,secondsBehind:history.secondsBehind(range))
                    } label:{
                        let label=sampleCountText(n)+" · "+compact(Double(n)/history.rate,"s")
                        if n==range.count {Label(label,systemImage:"checkmark")} else {Text(verbatim:label)}
                    }
                }
            } label:{Text(verbatim:sampleCountText(range.count))}
                .accessibilityIdentifier("desk.live.window")
            Text(verbatim:time(range.lowerBound)+" … "+time(range.upperBound)).monospacedDigit()
                .accessibilityIdentifier("desk.live.selectedRange")
            HStack {
                ForEach([-1,1],id:\.self) {direction in
                    Button {
                        let shift=Double(direction*range.count)/2/history.rate
                        chosen=history.window(samples:range.count,secondsBehind:history.secondsBehind(range)-shift)
                    } label:{Image(systemName:direction<0 ? "chevron.left":"chevron.right")}
                    .disabled(direction<0 ? range.lowerBound==0:range.upperBound==history.count)
                    .help(direction<0 ? L("Back half a window"):L("Forward half a window"))
                }
                Button(L("Latest")) {chosen=history.window(samples:range.count,secondsBehind:0)}
                    .disabled(range.upperBound==history.count)
            }
            Text(L("Pinch to zoom. Swipe with two fingers horizontally to pan or vertically to scale a channel. Drag to move the analysis window. Press ⌘0 for the whole record."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }.padding(20).frame(maxWidth:.infinity,alignment:.leading)
    }
    var body:some View {
        let shown=visible,selection=range.clamped(to:shown),request=viewport.range
        let start=Double(selection.lowerBound-shown.lowerBound)/Double(shown.count)
        let end=Double(selection.upperBound-shown.lowerBound)/Double(shown.count)
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"waveform.path").font(.title2).foregroundStyle(DeskColor.accent)
                navigation
                Spacer()
                Text(verbatim:history.card.label+" · "+L("Stopped · in RAM"))
                Button {analyze(range)} label:{Label(L("Analyze"),systemImage:"chart.xyaxis.line")}
                    .buttonStyle(.borderedProminent).tint(DeskColor.accent).accessibilityIdentifier("desk.live.analyze")
            }.padding(.horizontal,18).frame(height:60)
            DeskDivider()
            HStack(spacing:0) {
                VStack(alignment:.leading,spacing:12) {
                    HStack(spacing:12) {
                        Button {motion=HistoryMotion()} label:{Text(L("Whole record")).font(.headline)}
                            .buttonStyle(.plain).keyboardShortcut("0",modifiers:.command)
                        if viewport.travel>0 {Text(verbatim:compact(viewport.zoom)+"×").font(mono(11))}
                        Spacer()
                        WaveformUnitPicker().labelsHidden().frame(width:95)
                        Toggle(L("Auto scale"),isOn:$automatic).onChange(of:automatic) {_ in motion.vertical.removeAll()}
                    }.controlSize(.small).frame(height:25)
                    DeskLivePlot(view:wave,automatic:automatic,card:history.card.label,scales:history.recording.scale?.scales,
                        sine:nil,marker:selection.isEmpty ? nil:start...end,choose:{fraction in
                            let p=Double(shown.lowerBound)+fraction*Double(shown.count)
                            chosen=history.window(samples:range.count,secondsBehind:(Double(history.count)-p)/history.rate)
                        },vertical:motion.vertical,selectable:wave != nil)
                        .background(PlotTrackpad(history:track)).frame(minHeight:224)
                    HStack {
                        Text(verbatim:time(shown.lowerBound))
                        Spacer()
                        Text(verbatim:sampleCountText(shown.count)+" · "+compact(Double(shown.count)/history.rate,"s")+" · "+compact(history.rate,"S/s"))
                        Spacer()
                        Text(verbatim:time(shown.upperBound))
                    }.monospacedDigit().font(.caption).foregroundStyle(DeskColor.muted)
                }.padding(20)
                DeskDivider(vertical:true)
                ScrollView {controls}.frame(width:322).background(DeskColor.panel)
            }
        }.task(id:request) {
            let source=history
            let result=await Task.detached(priority:.userInitiated) {source.overview(request)}.value
            if !Task.isCancelled {wave=result}
        }
    }
}
#endif
