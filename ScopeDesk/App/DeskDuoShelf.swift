import SwiftUI

/// One common host clock with discrete register observations. There
/// is no interpolation between reads and no claim of ADC phase lock.
struct DeskStartChart:View {
    let trace:DeskStartTrace
    @State private var details=false

    private func x(_ us:Int,_ width:CGFloat)->CGFloat {
        8+max(0,width-16)*CGFloat(us)/CGFloat(max(1,trace.endUS))
    }

    private var timeline:some View {
        GeometryReader { geometry in
            let width=geometry.size.width
            let pulse=x(trace.pulseUS,width)
            ZStack(alignment:.topLeading) {
                Canvas { context,size in
                    for tick in 0...4 {
                        let mark=8+max(0,size.width-16)*CGFloat(tick)/4
                        let rect=CGRect(x:mark,y:19,width:1,height:62)
                        context.fill(Path(rect),with:.color(DeskColor.line))
                    }
                    for (i,lane) in trace.lanes.enumerated() {
                        let y=CGFloat(33+i*34),ink=DeskColor.trace(lane.card+"0")
                        let axis=CGRect(x:8,y:y-0.5,width:max(0,size.width-16),height:1)
                        context.fill(Path(axis),with:.color(DeskColor.line))
                        for t in lane.quietUS {
                            let rect=CGRect(x:x(t,size.width)-3.5,y:y-3.5,width:7,height:7)
                            context.stroke(Path(ellipseIn:rect),with:.color(ink),lineWidth:1.4)
                        }
                        for t in lane.advancedUS {
                            let rect=CGRect(x:x(t,size.width)-4,y:y-4,width:8,height:8)
                            context.fill(Path(roundedRect:rect,cornerRadius:1.5),with:.color(ink))
                        }
                    }
                    let line=CGRect(x:pulse-0.75,y:18,width:1.5,height:64)
                    context.fill(Path(line),with:.color(DeskColor.accent))
                }
                Text(verbatim:"PXI_Trig0 · \(trace.pulseUS) µs")
                    .font(mono(11,.semibold)).foregroundStyle(DeskColor.accent)
                    .fixedSize().position(x:max(76,min(width-76,pulse)),y:8)
                HStack {
                    Text(verbatim:"0 µs")
                    Spacer()
                    Text(verbatim:"\(trace.endUS) µs")
                }.font(mono(10)).foregroundStyle(DeskColor.muted).padding(.horizontal,3).offset(y:85)
            }
        }.frame(height:100).accessibilityHidden(true)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:16) {
                Label(L("Waiting"),systemImage:"circle")
                Label(L("Cursor advanced"),systemImage:"square.fill")
                Spacer(minLength:0)
                Text(L("Host time from A arm")).lineLimit(1)
            }.font(.caption).foregroundStyle(DeskColor.muted)
            HStack(spacing:12) {
                VStack(spacing:0) {
                    ForEach(trace.lanes,id:\.card) { lane in
                        Text(verbatim:lane.card).font(mono(14,.bold))
                            .foregroundStyle(DeskColor.trace(lane.card+"0")).frame(height:34)
                    }
                }
                timeline
                VStack(alignment:.trailing,spacing:0) {
                    ForEach(trace.lanes,id:\.card) { lane in
                        Text(verbatim:lane.progressBytes.map(String.init).joined(separator:" → ")+" B")
                            .font(mono(11)).foregroundStyle(DeskColor.trace(lane.card+"0"))
                            .frame(height:34).accessibilityLabel(lane.card)
                            .accessibilityValue(lane.progressBytes.map(String.init).joined(separator:", ")+" B")
                    }
                }.fixedSize()
            }.padding(12).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
            DisclosureGroup(isExpanded:$details) {
                VStack(alignment:.leading,spacing:6) {
                    ForEach(trace.lanes,id:\.card) { lane in
                        let times=(lane.quietUS+lane.advancedUS).map(String.init).joined(separator:"  ")
                        HStack {
                            Text(verbatim:lane.card+"   "+times+" µs").font(mono(11))
                            Spacer()
                            if let n=lane.stoppedBytes {Text(L("At stop · {0} B",n))}
                        }
                    }
                }.padding(.top,5).textSelection(.enabled)
            } label:{
                Text(L("A sent the start {0} µs after B armed",trace.waitUS))
                    .monospacedDigit().accessibilityValue("PXI_Trig0 · \(trace.pulseUS) µs")
            }
        }
        .font(.system(size:12)).foregroundStyle(DeskColor.ink)
        .accessibilityIdentifier("desk.pulse.timing")
    }
}

struct DeskLaunchResult:View {
    let trace:DeskStartTrace

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:9) {
                Image(systemName:"checkmark.circle.fill").foregroundStyle(DeskColor.accent)
                Text(L("Dual-card start check")).font(.headline)
                Spacer()
                Text(verbatim:"A → PXI_Trig0 → B").font(mono(12,.semibold)).foregroundStyle(DeskColor.accent)
            }
            DeskStartChart(trace:trace)
            Text(L("Both cards stopped. No waveform or sample phase measurement."))
                .font(.callout).foregroundStyle(DeskColor.muted)
        }
        .padding(16).frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .accessibilityIdentifier("desk.launch.result")
    }
}

/// Page offsets are local to each run. Time here is host arm time
/// relative to the first available run, never an ADC phase correction.
struct DeskDuoRunPicker:View {
    let history:DeskDuoHistory
    let current:Int
    let choose:(Int)->Void

    private var times:String? {
        guard let a=history.entries.first?.index.timing.arms.map(\.beginUS).min(),
              let b=history.entries.first(where:{$0.match.round==current})?.index.timing.arms.map(\.beginUS).min(),
              b>=a else {return nil}
        return String(format:"+%.3f s",Double(b-a)/1e6)
    }
    var body: some View {
        HStack(spacing:10) {
            Label(L("Saved runs"),systemImage:"rectangle.stack")
                .font(.system(size:12,weight:.medium)).foregroundStyle(DeskColor.muted)
            HStack(spacing:3) {
                ForEach(history.entries,id:\.url) { row in
                    let n=row.match.round
                    let on=current==n
                    Button {
                        if !on {choose(n)}
                    } label:{
                        HStack(spacing:5) {
                            Text(L("Run {0}",n))
                            if row.index.stoppedEarly {Image(systemName:"stop.circle")}
                        }
                        .font(.system(size:12,weight:.semibold)).lineLimit(1)
                        .padding(.horizontal,10).frame(height:26)
                        .foregroundStyle(on ? DeskColor.background:DeskColor.ink)
                        .background(on ? DeskColor.accent:Color.clear,in:RoundedRectangle(cornerRadius:6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected:[])
                    .accessibilityIdentifier("desk.duo.run."+String(n))
                    .help(row.url.path)
                }
            }.padding(3).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
            if let times {
                ViewThatFits(in:.horizontal) {
                    Text(L("Host arm time · {0}",times)).fixedSize()
                    Text(verbatim:times).fixedSize()
                    EmptyView()
                }.font(mono(11)).foregroundStyle(DeskColor.muted)
            }
            Spacer(minLength:0)
        }
        .accessibilityIdentifier("desk.duo.runs")
    }
}

/// Discovery is scoped to the current two services. Displaying the
/// timeline reads headers. Opening a page verifies the complete pair.
struct DeskDuoShelf:View {
    @ObservedObject var desk:DeskModel
    let match:DeskDuoMatch
    @State private var results:[DeskDuoSession]?
    @State private var history:DeskDuoHistory?
    @State private var chosen:Int?
    @State private var reload=0
    private var selected:DeskDuoSession? {
        guard let history,history.entries.last?.match==match else {return nil}
        return history.entries.first(where:{$0.match.round==chosen}) ?? history.entries.last
    }

    private struct Search:Equatable {
        let match:DeskDuoMatch
        let request:Int
    }
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:8) {
                Image(systemName:"rectangle.stack").foregroundStyle(DeskColor.accent)
                Text(L("Saved dual-card stream")).font(.headline)
                Spacer(minLength:2)
                if let item=selected {
                    Text(verbatim:"AB.pxduo · "+item.shortName).lineLimit(1)
                        .font(mono(11)).foregroundStyle(DeskColor.muted).help(item.url.path)
                }
                Button {reload+=1} label:{Image(systemName:"arrow.clockwise")}
                    .controlSize(.small).disabled(results==nil)
                    .help(L("Search this session again"))
                    .accessibilityLabel(L("Search this session again"))
                Button(L("Open SD200…")) {desk.chooseSD200()}.controlSize(.small)
            }
            if let results {
                if results.count==1,let record=selected,record.liveMatch==match {
                    if let history,history.entries.count>1 {
                        DeskDuoRunPicker(history:history,current:record.match.round) {chosen=$0}
                    } else if record.index.round>1 {
                        Text(L("Saved {0} of {1} dual-card runs",record.index.round,Int(PXIeDuoRepeatLimit)))
                            .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.accent)
                    }
                    DeskDuoTimeline(record:record) { card,page in
                        desk.openDuo(record,card:card,page:page)
                    }.id(match.round)
                } else {
                    Text(results.isEmpty ?
                         L("No matching dual-card record here. You can open a moved file.") :
                         L("More than one record matches this pair. Choose a file to open."))
                        .font(.callout).foregroundStyle(DeskColor.muted)
                }
            } else {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(L("Checking both stream headers…")).font(.callout)
                }
            }
        }
        .padding(16).frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .disabled(desk.locked || desk.waitingForDevice || desk.duoMatch != match)
        .accessibilityIdentifier("desk.duo.shelf")
        .task(id:Search(match:match,request:reload)) {
            results=nil
            history=nil
            guard let root=desk.streamLibrary else {return}
            let worker=Task.detached(priority:.utility) {
                let hits=DeskDuoSession.candidates(in:root,for:match)
                let runs=hits.count==1 ? DeskDuoHistory.recent(hits[0],in:root):nil
                return (hits,runs)
            }
            let (records,runs)=await withTaskCancellationHandler(operation:{await worker.value},onCancel:{worker.cancel()})
            if !Task.isCancelled,desk.duoMatch==match {
                results=records
                history=runs
                chosen=runs?.current(desk.sdRecording)
            }
        }
    }
}

/// This control can only create a new, separately indexed pair. Discovery
/// and reconnect never invoke the acquisition closure.
struct DeskDuoRepeatControls:View {
    @ObservedObject var desk:DeskModel
    let target:SD200Target
    let pass:Int
    @State private var attempt=0
    @State private var hits:[DeskDuoSession]?

    private var match:DeskDuoMatch? {
        guard let status=desk.hardware,status.cards==target.cards,
              status==desk.devices.observation.trusted,let m=DeskDuoMatch(status),m.round==pass-1
        else {return nil}
        return m
    }
    private struct Search:Equatable {
        let match:DeskDuoMatch?
        let attempt:Int
    }
    private var inMemory:Bool {
        guard let match else {return false}
        return desk.memoryRecords.contains { entry in
            entry.closed==match.status && entry.paired && entry.reports.count==2 &&
            entry.reports.allSatisfy {$0.pairedArm != nil && !$0.stoppedEarly}
        }
    }
    private var available:Bool {
        if inMemory {return true}
        guard let match,let hits,hits.count==1,let last=hits.first else {return false}
        return last.match==match && last.index.round==pass-1 && !last.index.stoppedEarly
    }
    var body:some View {
        let limit=Int(PXIeDuoRepeatLimit)
        let plan=SD200Plan(target:target,action:.duo,duoSeconds:20,duoRound:pass)
        VStack(alignment:.leading,spacing:9) {
            Text(L("Independent starts · separate recordings")).font(.headline)
            HStack(spacing:5) {
                ForEach(1...limit,id:\.self) { n in
                    let ink=n<pass ? DeskColor.accent:n==pass ? DeskColor.blue:DeskColor.muted
                    HStack(spacing:4) {
                        Image(systemName:n<pass ? "checkmark.circle.fill":n==pass ? "circle.dotted":"circle")
                        Text(verbatim:String(n)).monospacedDigit()
                    }
                    .foregroundStyle(ink).font(.callout.weight(.semibold))
                    .frame(maxWidth:.infinity).padding(.vertical,6)
                    .background(ink.opacity(n==pass ? 0.16:0.055),in:RoundedRectangle(cornerRadius:6))
                }
            }
            .accessibilityElement(children:.ignore)
            .accessibilityLabel(L("Saved {0} of {1} dual-card runs",pass-1,limit))
            Text(L("All four inputs · 1 Vpp · 20 MHz · DC · 1 MΩ · centered"))
                .font(.caption).foregroundStyle(DeskColor.muted)
            Text(L("Keep all cables disconnected. Stopping early ends this series."))
                .font(.callout).foregroundStyle(DeskColor.ink)
            if hits==nil && !inMemory {
                HStack {ProgressView().controlSize(.small); Text(L("Checking both stream headers…"))}
            } else if !available {
                Text(L("A single matching recording is required to continue."))
                    .font(.callout).foregroundStyle(DeskColor.amber)
                Button(L("Search this session again")) {attempt+=1}
            } else {
                Button {
                    guard available,desk.sdDisconnected,target.nextDuoRound==pass,
                          !desk.waitingForDevice,!desk.locked else {return}
                    desk.captureSD200(plan)
                } label:{
                    Label(plan.title,systemImage:"record.circle").frame(maxWidth:.infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!desk.sdDisconnected || desk.waitingForDevice || desk.locked)
                .accessibilityIdentifier("desk.duo.next")
            }
        }
        .task(id:Search(match:match,attempt:attempt)) {
            hits=nil
            guard let query=match,let root=desk.streamLibrary else {hits=[];return}
            let worker=Task.detached(priority:.utility) {DeskDuoSession.candidates(in:root,for:query)}
            let result=await withTaskCancellationHandler(operation:{await worker.value},onCancel:{worker.cancel()})
            if !Task.isCancelled,query==match {hits=result}
        }
    }
}

struct DeskDuoTimeline:View {
    let record:DeskDuoSession
    let open:(String,Int)->Void
    @State private var selection=1
    private var page:Int {max(1,min(record.pages,selection))}
    private var span:String {record.nominalSpan(page) ?? "—"}
    @ViewBuilder private var slider:some View {
        let value=Binding<Double>(get:{Double(page)},set:{selection=Int($0.rounded())})
        if record.pages<=48 {
            Slider(value:value,in:1...Double(record.pages),step:1) {Text(L("Playback position"))}
        } else {
            // With hundreds of pages the native stepped slider draws a
            // dense line of ticks. Keep one-page keyboard navigation.
            Slider(value:value,in:1...Double(record.pages)) {Text(L("Playback position"))}
            Stepper(L("Playback page"),value:$selection,in:1...record.pages)
                .labelsHidden().fixedSize().accessibilityValue(String(page))
        }
    }
    private var startKind:String {
        guard record.index.timing.triggerShared else {return L("Independent starts")}
        return record.index.timing.start?.comparatorKey==nil ? L("Shared start pulse"):L("Shared analog start")
    }
    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            HStack(spacing:8) {
                Text(startKind)
                Text(L("Divide by {0}",record.match.divider)).monospacedDigit()
                if record.index.stoppedEarly {
                    Text(L("Stopped early")).foregroundStyle(DeskColor.amber)
                }
                Spacer(minLength:4)
                Text(L("Nominal time · {0}",span)).monospacedDigit().foregroundStyle(DeskColor.ink)
            }
            if let pulse=record.pulse {
                DisclosureGroup(L("Shared start timing")) {
                    DeskStartChart(trace:pulse).padding(.top,8)
                }.foregroundStyle(DeskColor.ink)
            }
            if record.pages>1 {
                HStack(spacing:10) {
                    Button {selection=1} label:{Image(systemName:"backward.end.fill")}
                        .disabled(page==1).accessibilityLabel(L("Go to first stream page"))
                    slider.labelsHidden().tint(DeskColor.accent).accessibilityValue(span)
                        .accessibilityIdentifier("desk.duo.position")
                    Button {selection=record.pages} label:{Image(systemName:"forward.end.fill")}
                        .disabled(page==record.pages).accessibilityLabel(L("Go to last stream page"))
                }.controlSize(.small)
            }
            HStack(spacing:12) {
                ForEach(["A","B"],id:\.self) {card in
                    Button {open(card,page)} label:{
                        HStack(spacing:9) {
                            Image(systemName:"waveform").foregroundStyle(DeskColor.trace(card+"0"))
                            Text(L("Open card {0}",card)).font(.callout.weight(.medium))
                            Spacer()
                            Text(L("Page {0}/{1}",page,record.pages)).font(.caption.monospacedDigit())
                            Image(systemName:"arrow.up.right").foregroundStyle(DeskColor.accent)
                        }.padding(12).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
                            .contentShape(Rectangle())
                    }.buttonStyle(.plain).foregroundStyle(DeskColor.ink)
                        .accessibilityIdentifier("desk.duo.open."+card)
                }
            }
            Text(L("Opening checks both files. Times are measured from each card’s start. Sample phase is unverified."))
                .font(.caption).fixedSize(horizontal:false,vertical:true)
        }
        .font(.callout).foregroundStyle(DeskColor.muted)
    }
}
