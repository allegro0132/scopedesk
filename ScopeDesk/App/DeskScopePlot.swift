import SwiftUI

#if PXIE_NATIVE_DESK && os(macOS)
extension ScopeInput {
    var color:Color {
        if card.port==2 || card.port==3 {
            return DeskColor.trace((card.port==2 ? "A":"B")+String(channel))
        }
        let hue=(0.071+Double(card.port)*0.61803399+Double(channel)*0.42).truncatingRemainder(dividingBy:1)
        return Color(hue:hue,saturation:0.55,brightness:1)
    }
    var short:String {card.label+"·CH"+String(channel)}
}

/// A focus change never transfers a hardware lease. The analysis model
/// owns one native sample grid. Peers use physical time, even when one
/// module has thousands of times more points than the other.
@MainActor struct ScopeLiveLink {
    let scope:DeskScopeGroup
    let console:DeskFleetConsole
    let rolling:Bool
    let running:Bool
    var held=false
    var spanMV:Double?=nil
    let scene:()->ScopeScene?
    var plan:FleetPlan {console.selected}
    var input:ScopeInput? {scope.analysisInput(plan,rolling:rolling)}
    var inputs:[ScopeInput] {scope.activeInputs(plan,rolling:rolling)}
    var focus:FleetBinding? {input?.card}
    var sharedReader:DeskFeed.Group? {
        guard rolling,plan.timing == .sharedStart,let focus else {return nil}
        // One lock acquisition for the whole dictionary. A live rate
        // change must not join one old ring to one new ring.
        let members=plan.ordered
        let rings:[FleetBinding:RollingMemory]
        if let run=console.running[plan.id] {rings=run.memories}
        else if let stopped=console.frozen {
            rings=Dictionary(uniqueKeysWithValues:stopped.live.tracks.map {($0.id,$0.recording.memory)})
        } else {return nil}
        let memories=members.compactMap {rings[$0.id]}
        guard members.count>1,memories.count==members.count else {return nil}
        return .init(memories:memories,members:members,focus:focus)
    }
    var rollingGroup:[RollingMemory] {sharedReader?.memories ?? []}
    var layout:ScopeLayout {scope.layout}
    var shown:[ScopeInput] {layout.shown(inputs)}
    func soloTrack(_ desk:DeskModel)->Bool {desk.stacked && shown.count==1}
    func select(_ key:ScopeInput,_ desk:DeskModel) {
        if desk.serial>1,key.card==focus,desk.frame.channels.count==1,
           desk.frame.metadata.details["sampledInput"]==String(key.channel) {
            desk.selectInput(desk.frame.channels[0])
        } else if desk.serial>1,key.card==focus,desk.frame.channels.count==2,desk.frame.channels.indices.contains(key.channel) {
            desk.selectInput(desk.frame.channels[key.channel])
        }
        var view:ScopeTransfer?
        if key.card != focus,desk.serial>1 {
            scope.rememberVertical(desk)
            let grid=desk.liveGrid.flatMap {$0.page==desk.page.id ? $0.axis:nil} ??
                scene()?.traces.first(where:{$0.card==focus}).flatMap {
                    ScopeGrid(desk,trace:$0,shared:plan.timing == .sharedStart)
                }
            if let grid {view=ScopeTransfer(from:desk,grid:grid,plan:plan,to:key,rolling:rolling)}
        }
        if rolling,running {
            scope.selectLive(key,console:console,view:view)
        } else {
            if let view {scope.transfer=view}
            scope.inspect(key,console:console)
        }
    }
    func toggle(_ key:ScopeInput,_ desk:DeskModel) {
        scope.layout.toggle(key,among:inputs)
        if let input,!shown.contains(input),let first=shown.first {select(first,desk)}
    }
    func move(_ key:ScopeInput,to n:Int) {
        var order=shown
        guard let i=order.firstIndex(of:key),order.indices.contains(n),i != n else {return}
        order.remove(at:i)
        order.insert(key,at:n)
        scope.layout.order=order
    }
    // The idle editor has no samples. On STOP the new reader still has
    // its placeholder channels until the frozen page is installed. Wait
    // for DeskLiveStage's ready transition to bind the real channel and
    // scale before restoring the search or writing back its settings.
    private var editingWithoutSamples:Bool {
        !running && console.displayedRecording==nil && console.frozen==nil
    }
    func restoreSoftware(_ desk:DeskModel) {
        guard rolling,let input else {return}
        let saved=scope.software[input]
        if desk.serial==1 {
            guard editingWithoutSamples else {return}
            let setup=saved ?? .init()
            desk.trigger=setup.settings
            desk.armed=setup.armed
        } else if let saved {
            let mono=desk.frame.channels.count==1 && desk.frame.metadata.details["sampledInput"]==String(input.channel)
            guard mono || desk.frame.channels.count==2 else {return}
            desk.selectTriggerInput(desk.frame.channels[mono ? 0:input.channel])
            if let adjusted=saved.adjusted(desk.triggerScale) {
                desk.trigger=adjusted
                desk.armed=saved.armed
                if saved.armed {desk.search(keepingView:true)}
            } else {desk.armed=false}
        }
    }
    func rememberSoftware(_ desk:DeskModel) {
        guard rolling,let input,!desk.hasDDC,desk.pcmBus==nil else {return}
        let key:ScopeInput
        let mv:Bool
        if desk.serial>1 {
            guard let i=desk.frame.channels.firstIndex(of:desk.triggerChannel),i<2 else {return}
            let channel=desk.frame.metadata.details["sampledInput"].flatMap(Int.init) ?? i
            guard inputs.contains(.init(card:input.card,channel:channel)) else {return}
            key=ScopeInput(card:input.card,channel:channel)
            mv=desk.frame.unit==ScopeFrame.estimatedMV
        } else {
            guard editingWithoutSamples else {return}
            key=input;mv=scope.software[input]?.millivolts ?? false
        }
        scope.software[key] = .init(settings:desk.trigger,armed:desk.armed,millivolts:mv)
    }
    func applySelection(_ desk:DeskModel,force:Bool=false) {
        guard let input else {return}
        desk.livePort=input.card.port
        if desk.stacked==layout.overlay {desk.stacked = !layout.overlay}
        guard desk.serial>1,!desk.hasDDC,desk.pcmBus==nil else {return}
        if desk.frame.channels.count==1,desk.frame.metadata.details["sampledInput"]==String(input.channel) {
            desk.liveProbes([layout.probe10.contains(input) ? 10:1])
            return
        }
        guard desk.frame.channels.count==2 else {return}
        desk.liveProbes((0...1).map {layout.probe10.contains(.init(card:input.card,channel:$0)) ? 10:1})
        if force {
            let name=desk.frame.channels[input.channel]
            if desk.primary != name {desk.selectInput(name)}
        }
    }
    var waiting:String {
        if inputs.isEmpty {return L("Select one or more modules.")}
        if rolling {return running ? L("Waiting for data"):L("Stopped")}
        return running ? L("Waiting for a hardware edge"):L("No trigger records yet")
    }
}

/// The domain for both the original TimePlot and every extra trace.
/// Display decimation changes the spacing of the primary page, never the
/// sampling interval of any other input. Peer lanes retain their own clocks.
struct ScopeGrid:Equatable,Sendable {
    var firstNS:Double
    var stepNS:Double
    var display:ScopeSpan
    func time(_ i:Int)->Double {firstNS+Double(i)*stepNS}

    @MainActor init?(_ desk:DeskModel,trace:ScopeTrace,shared:Bool) {
        guard desk.serial>1 else {return nil}
        self.init(frame:desk.frame,trace:trace,shared:shared,range:desk.viewport.range,
                  offset:desk.displayOffset,scale:desk.pendingTimeScale,
                  history:desk.historyTrace,edge:desk.liveReferenceGuide?.edge)
    }
    init?(frame:ScopeFrame,trace:ScopeTrace,shared:Bool,range:Range<Int>,offset:Double=0,
          scale:Double=1,history:DeskFeed.Window?=nil,edge:Double?=nil) {
        guard let dt=frame.intervalS,dt>0,dt.isFinite else {return nil}
        let step=dt*1e9
        var first=frame.startS.map {$0*1e9} ?? 0
        if trace.frozen != nil {
            first = -Double(frame.count-1)*step
        } else if let (_,progress)=trace.streaming {
            // Shared pulses have a common group index. In independent
            // mode the only comparable origin is each card's own tail.
            if shared || frame.metadata.details["retainedGroups"] != nil {
                let width=frame.metadata.details["liveStride"].flatMap(Int.init) ?? 1
                let start=frame.metadata.details["firstGroupSinceArm"].flatMap(UInt64.init)
                let base=Double(start.map {$0*UInt64(progress.samplesPerGroup)} ?? UInt64(frame.first)*UInt64(width))
                let sampled=(frame.startS ?? 0)*1e9/trace.clock.stepNS
                let exact=abs(sampled-base)<Double(progress.samplesPerGroup) ? sampled.rounded():base
                first=(exact-Double(progress.endSample-1))*trace.clock.stepNS
            } else if let window=history {
                first = -Double(window.behind+window.span-1)*trace.clock.stepNS
            } else {
                first = -Double(frame.count-1)*step
            }
        } else {
            if let edge {first = -edge*step}
            first+=trace.clock.shiftPS/1000
        }
        let n=Double(max(1,range.count-1))
        let leading=Double(range.lowerBound)-n*offset/scale
        let lo=first+leading*step,hi=lo+n*step/scale
        guard lo.isFinite,hi.isFinite,hi>lo else {return nil}
        firstNS=first;stepNS=step;display = .init(lower:lo,upper:hi)
    }
}

/// Transfer a zoom and cursors as physical times, never as sample
/// indices. Switching the analysis input neither moves the reference
/// nor resamples either record. Clamp to the reader's actual bounds.
struct ScopeTransfer {
    let plan:FleetPlan
    let target:ScopeInput
    let rolling:Bool
    let window:ScopeSpan
    let cursors:(Double,Double)?
    let gate:DeskGate
    var transferredLiveWindow=false

    @MainActor init(from desk:DeskModel,grid:ScopeGrid,plan:FleetPlan,to target:ScopeInput,rolling:Bool) {
        self.plan=plan;self.target=target;self.rolling=rolling
        window=grid.display
        cursors=desk.cursors ? (grid.time(desk.a),grid.time(desk.b)):nil
        gate=desk.gate
    }
    @MainActor func apply(_ desk:DeskModel,grid:ScopeGrid) {
        var view=desk.horizontalView
        let width=Double(desk.historyTrace?.span ?? desk.frame.count)/Double(max(1,desk.frame.count))
        func index(_ ns:Double)->Double {(ns-grid.firstNS)/grid.stepNS}
        let lower=index(window.lower),upper=index(window.upper)
        if !transferredLiveWindow,lower.isFinite,upper.isFinite,lower<Double(desk.frame.count),upper>=0 {
            let origin=desk.historyTrace==nil ? 0:view.range.lowerBound
            let first=Double(origin)+lower*width
            let count=max(2,(upper-lower+1)*width)
            if let start=Int(exactly:first.rounded()),let n=Int(exactly:count.rounded()) {
                view.set(first:start,count:n)
                if view != desk.horizontalView {desk.moveHorizontal(view,panning:false)}
            }
        }
        if let (left,right)=cursors {
            func local(_ ns:Double)->Int {
                let value=index(ns).rounded()
                return Int(max(0,min(Double(desk.frame.count-1),value)))
            }
            desk.a=local(left);desk.b=local(right)
            desk.cursors=true
        }
        desk.gate=gate
    }
}

struct ScopePeers:Sendable {
    var grid:ScopeGrid?
    var lines=[ScopeInput:ScopeLine]()
    var timing=""
    var warning=false
    var stats=[ScopeInput:TraceMetrics]()
    var frame:UUID?
    var stamps=[ScopeTrace.Stamp]()
    var window:ScopeSpan?
    var common:RollingMemory.Progress?
    var search:ScopeSpan?
}

extension DeskPage {
    /// A later zoom can refine this page. A late result for an older
    /// UUID may never overwrite the batch or clear its listening lanes.
    func displayPeers(_ latest:ScopePeers,shared:Bool)->ScopePeers {
        guard shared,latest.frame != id else {return latest}
        return sharedPeers ?? ScopePeers()
    }
}

extension DeskFeed.Group {
    func matches(_ memory:RollingMemory)->Bool {
        guard members.count==memories.count,let i=members.firstIndex(where:{$0.id==focus}) else {return false}
        return memories[i]===memory
    }

    func scene(at common:RollingMemory.Progress)->ScopeScene {
        let traces=zip(members,memories).map {ScopeTrace.stream($0,$1,common)}
        return ScopeScene(traces:traces,timing:L("Shared start · common retained interval"))
    }

    /// Prepare the side traces before publishing the focused page. Bound
    /// the work to one viewport and one measurement gate. If a writer wins
    /// the race, skip the entire redraw, never just the listening module.
    func preview(_ page:DeskPage,common:RollingMemory.Progress,range:Range<Int>,offset:Double=0,
                 gate:Range<Int>?) async ->ScopePeers? {
        let scene=scene(at:common)
        guard let source=scene.traces.first(where:{$0.card==focus}),
              let grid=ScopeGrid(frame:page.frame,trace:source,shared:true,range:range,offset:offset) else {return nil}
        let search=gate.map {ScopeSpan(lower:grid.time($0.lowerBound),upper:grid.time($0.upperBound))}
        return try? await sampler.shared(scene,focus:focus,grid:grid,search:search,frame:page.id,common:common)
    }
}

extension ScopeSampler {
    /// All members use the counter that bounded the primary read. Sampling
    /// the producer again here would shift the origin while analysis runs.
    func shared(_ scene:ScopeScene,focus:FleetBinding,grid:ScopeGrid,search:ScopeSpan?,
                frame:UUID,common:RollingMemory.Progress) async throws ->ScopePeers? {
        var others=scene
        others.traces.removeAll {$0.card==focus}
        guard let clock=others.traces.first?.clock,scene.traces.allSatisfy({$0.clock==clock}) else {return nil}
        // Shared clocks have the same sample indices. Snap back to them
        // before applying half-open boundaries, even at fractional rates.
        // A generic plot requests a neighbour for interpolation; including
        // it in the first envelope bin would leak the previous frame.
        func snapped(_ span:ScopeSpan)->ScopeSpan {
            let lo=clock.index(span.lower).rounded(),hi=clock.index(span.upper).rounded()
            return ScopeSpan(lower:clock.time(Int(max(0,min(Double(clock.samples),lo)))),
                             upper:clock.time(Int(max(0,min(Double(clock.samples),hi)))))
        }
        let view=snapped(ScopeSpan(lower:grid.display.lower,upper:grid.display.upper+grid.stepNS))
        let lines=try await read(others,window:view,exact:true)
        let gate=search.map(snapped)
        let stats=try gate.map {try metrics(others,gate:$0)} ?? [:]
        let count=gate.flatMap {clock.samples(in:$0)}?.count ?? 0
        for trace in others.traces {
            for channel in trace.inputs {
                let key=ScopeInput(card:trace.card,channel:channel)
                guard let line=lines[key],!line.bands.isEmpty else {return nil}
                // The exact native measurement path is bounded to 256 Ki
                // samples. A busy writer can make a shorter read transiently
                // unavailable; do not flash dashes on that frame.
                if (2...Self.metricLimit).contains(count),stats[key]==nil {return nil}
            }
        }
        try Task.checkCancellation()
        return ScopePeers(grid:grid,lines:lines,timing:scene.timing,warning:scene.warning,stats:stats,
                          frame:frame,stamps:scene.traces.map(\.stamp),window:grid.display,common:common,search:search)
    }
}

/// Composition for the standard toolbar, TimePlot and measurements table.
/// A side trace is never treated as an array indexed on the primary card.
@MainActor struct ScopePresentation {
    let link:ScopeLiveLink
    let peers:ScopePeers
    let ready:Bool
    var inputs:[ScopeInput] {link.inputs}
    func localName(_ key:ScopeInput,_ desk:DeskModel)->String? {
        guard ready,key.card==link.focus else {return nil}
        if let physical=desk.frame.metadata.details["sampledInput"] {
            return physical==String(key.channel) ? desk.frame.channels.first:nil
        }
        guard desk.frame.channels.indices.contains(key.channel) else {return nil}
        return desk.frame.channels[key.channel]
    }
    func name(_ key:ScopeInput,_ desk:DeskModel)->String {localName(key,desk) ?? key.short}
    func key(_ name:String,_ desk:DeskModel)->ScopeInput? {
        inputs.first {self.name($0,desk)==name}
    }
    func scale(_ key:ScopeInput,_ desk:DeskModel)->TriggerScale? {
        if let name=localName(key,desk) {
            if var s=desk.adcScale(name) {s.probeFactor=factor(key);return s}
            if desk.frame.unit==ScopeFrame.estimatedMV {
                return .init(calibration:nil,estimated:true,probeFactor:factor(key))
            }
            if desk.frame.unit != "code" {return nil}
        }
        let mv=peers.lines[key]?.millivolts ?? true
        return .init(calibration:nil,estimated:mv,probeFactor:factor(key))
    }
    func factor(_ key:ScopeInput)->Double {link.layout.probe10.contains(key) ? 10:1}

    func centerSoloTrack(_ desk:DeskModel) {
        guard link.soloTrack(desk),let key=link.shown.first else {return}
        link.scope.layout[offset:key,solo:true]=nil
        link.scope.channelStyles[key]=nil
        if let name=localName(key,desk) {desk.resetVertical(name)}
    }

    func lanes(_ native:[Lane],desk:DeskModel)->[Lane] {
        let visible=link.shown
        var extra=native.filter {!desk.frame.channels.contains($0.name)}
        let n=visible.count+extra.count
        let rows=desk.stacked ? max(1,n):1
        let divisions=rows==1 ? 8:rows==2 ? 4:2
        var result=[Lane]()
        for (i,key) in visible.enumerated() {
            let local=localName(key,desk)
            let own=native.first {$0.name==local}
            let line=peers.lines[key]
            // A missing peer gets a labelled, empty row. Never duplicate
            // an available card to fill a slot which did not trigger.
            let name=local ?? key.short
            let center,division:Double
            if let span=link.spanMV {
                center=0;division=span/Double(divisions)
            } else if let own {
                center=own.center;division=own.division*Double(own.divisions)/Double(divisions)
            } else if let line,let limits=(peers.common == nil ? nil:desk.liveLevels[key.short]) ?? line.limits {
                center=desk.stacked ? (limits.lowerBound+limits.upperBound)*0.5:0
                let span=desk.stacked ? limits.upperBound-limits.lowerBound:
                    2*max(abs(limits.lowerBound),abs(limits.upperBound))
                let count=native.first?.divisions ?? divisions
                division=Lane.automaticDivision(span:span,divisions:count)*Double(count)/Double(divisions)
            } else {center=0;division=1000/Double(divisions)}
            let saved=link.scope.channelStyles[key]
            let remote=local==nil && saved?.unit==desk.frame.unit ? saved:nil
            let style=remote?.style
            let base=style?.baseDivision.map {$0*Double(remote?.divisions ?? divisions)/Double(divisions)}
            let gain=link.layout.gain[key] ?? 1
            let offset=link.layout[offset:key,solo:desk.stacked && visible.count==1] ?? 0
            // index is dereferenced only for local lanes, never for peers.
            let channel=local.flatMap {desk.page.index($0)}
            guard let index=own?.index ?? (local==nil ? native.first?.index:channel) else {continue}
            var lane=Lane(name:name,index:index,color:key.color,
                center:desk.stacked ? style?.center ?? center:center,
                division:(base ?? division)/gain/(style?.gain ?? 1),
                position:(Double(desk.stacked ? i:0)+0.5)/Double(rows),height:1/Double(rows),divisions:divisions,
                shift:(own?.shift ?? (desk.stacked ? 0:style?.shift ?? 0))+2*offset)
            lane.physical=key
            if local==nil {lane.remote=true}
            result.append(lane)
        }
        if !desk.stacked {
            // Overlay equal input units on the same vertical scale unless
            // explicitly adjusted. Probe factors are a readout convention.
            func adjustment(_ lane:Lane)->DeskModel.Vertical? {
                guard lane.remote,let key=lane.physical else {return desk.vertical[lane.name]}
                guard let saved=link.scope.channelStyles[key],saved.unit==desk.frame.unit else {return nil}
                return saved.style
            }
            let peak=result.compactMap {lane -> Double? in
                guard let key=lane.physical else {return nil}
                return lane.division*(link.layout.gain[key] ?? 1)*(adjustment(lane)?.gain ?? 1)
            }.max() ?? 1
            for i in result.indices {
                if let key=result[i].physical,adjustment(result[i])?.baseDivision==nil {
                    result[i].division=peak/(link.layout.gain[key] ?? 1)/(adjustment(result[i])?.gain ?? 1)
                }
            }
        }
        for i in extra.indices {
            extra[i].position=(Double(desk.stacked ? i+visible.count:0)+0.5)/Double(rows)
            extra[i].height=1/Double(rows)
        }
        return result+extra
    }
}

extension ScopeLine {
    var limits:ClosedRange<Double>? {
        guard let head=bands.first else {return nil}
        var lo=head.low,hi=head.high
        for bin in bands {lo=min(lo,bin.low);hi=max(hi,bin.high)}
        return lo...hi
    }

    /// Physical times for each endpoint, including the partial last tile.
    /// Never connect across a data gap.
    func draw(_ ctx:inout GraphicsContext,_ grid:PlotGeometry,_ lane:Lane,window:ScopeSpan) {
        var trace=ctx
        let clip=CGRect(x:grid.left,y:grid.y(lane.position-lane.height/2),
                        width:grid.width,height:grid.height*lane.height)
        trace.clip(to:Path(clip))
        var shape=Path(),bars=Path(),prior:ScopeBand?
        for band in bands {
            let x=grid.x(window.position(clock.time(band.first)))
            let top=grid.y(lane.y(band.high)),bottom=grid.y(lane.y(band.low))
            if let p=prior,p.first != p.last || band.first != band.last,
               let step=band.bridge(from:p) {
                let last=grid.x(window.position(clock.time(p.last)))
                shape.move(to:CGPoint(x:last,y:grid.y(lane.y(step.start))))
                shape.addLine(to:CGPoint(x:x,y:grid.y(lane.y(step.end))))
            }
            if band.first==band.last {
                let dot=CGPoint(x:x,y:top)
                if let p=prior,p.first==p.last,p.last+1==band.first {shape.addLine(to:dot)}
                else {shape.move(to:dot)}
                if bands.count<=64 {bars.addEllipse(in:CGRect(x:x-1.6,y:top-1.6,width:3.2,height:3.2))}
            } else {
                let right=grid.x(window.position(clock.time(band.last+1)))
                bars.addRect(CGRect(x:x,y:top,width:max(1,right-x),height:max(1.25,bottom-top)))
            }
            prior=band
        }
        trace.fill(bars,with:.color(lane.color.opacity(0.88)))
        trace.stroke(shape,with:.color(lane.color),lineWidth:1.25)
    }
}
#else
struct ScopeLiveLink {}
struct ScopePresentation {}
struct DeskScopeCapture {}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
/// The original eye, input and probe controls address physical inputs.
struct DeskPhysicalChannels:View {
    let group:ScopePresentation
    @ObservedObject var desk:DeskModel
    @State private var adjusting:ScopeInput?
    private var link:ScopeLiveLink {group.link}
    private var layout:ScopeLayout {link.layout}
    private var members:[ScopeInput] {group.inputs}

    private func probe(_ key:ScopeInput) {
        if layout.probe10.contains(key) {link.scope.layout.probe10.remove(key)}
        else {link.scope.layout.probe10.insert(key)}
    }
    @ViewBuilder private func commands(_ key:ScopeInput)->some View {
        Button(L("Solo {0}",key.name)) {
            link.scope.layout.solo(key,among:members)
            link.select(key,desk)
        }
        Button(L("Show all channels")) {link.scope.layout.hidden.subtract(members)}
        Button(L("Channel settings")) {adjusting=key}
        Button(L("Reset vertical scale")) {
            link.scope.channelStyles[key]=nil
            link.scope.layout.gain[key]=nil;link.scope.layout[offset:key,solo:link.soloTrack(desk)]=nil
            if let local=group.localName(key,desk) {desk.resetVertical(local)}
            else if group.peers.common != nil {desk.resetVertical(key.short)}
        }
    }
    private func channel(_ key:ScopeInput,compact:Bool=false)->some View {
        let on=link.shown.contains(key),selected=link.input==key
        return HStack(spacing:compact ? 2:4) {
            Button {link.toggle(key,desk)} label:{
                Image(systemName:on ? "eye":"eye.slash").font(.system(size:11)).frame(width:17,height:25)
            }.disabled(on && link.shown.count==1)
                .help(L("Show or hide {0}",key.name)).accessibilityIdentifier("scope.trace.\(key.card.port).\(key.channel)")
                .accessibilityValue(on ? L("Visible"):L("Hidden"))
            Button {link.select(key,desk)} label:{Text(verbatim:key.short).font(mono(compact ? 10:11,.bold))}
                .accessibilityAddTraits(selected ? .isSelected:[])
                .accessibilityIdentifier("scope.input.\(key.card.port).\(key.channel)")
                .help(L("Analyze {0}",key.name))
            if !compact {Button {probe(key)} label:{
                Text(verbatim:layout.probe10.contains(key) ? "10×":"1×").font(mono(10,.semibold)).frame(width:22,height:25)
            }.help(L("Display only. Trigger levels refer to the BNC input."))
                .accessibilityIdentifier("scope.probe.\(key.card.port).\(key.channel)")
            }
            Button {adjusting=key} label:{
                if compact,layout.probe10.contains(key) {Text(verbatim:"10×").font(mono(9,.bold))}
                else {Image(systemName:"chevron.down").font(.system(size:8,weight:.bold)).frame(width:10,height:24)}
            }
                .accessibilityLabel(key.name+" · "+L("Channel settings"))
        }.buttonStyle(.plain)
            .foregroundStyle(selected ? DeskColor.background:key.color).opacity(on ? 1:0.5)
            .padding(.horizontal,compact ? 3:6).frame(height:26)
            .background(key.color.opacity(selected ? 1:0.08),in:RoundedRectangle(cornerRadius:5))
            .contextMenu {commands(key)}
    }
    private func settings(_ key:ScopeInput)->some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(verbatim:key.name).font(mono(13,.bold)).foregroundStyle(key.color)
                Spacer()
                if let line=group.peers.lines[key] {Text(compact(1e9/line.clock.stepNS,"S/s"))}
            }
            Picker(L("Vertical gain"),selection:Binding(get:{link.layout.gain[key] ?? 1},set:{link.scope.layout.gain[key]=$0})) {
                ForEach([0.25,0.5,1,2,4,8,16,32],id:\.self) {n in Text(verbatim:String(format:"%g×",n)).tag(n)}
            }
            HStack {
                Text(L("Position"))
                Slider(value:Binding(get:{link.layout[offset:key,solo:link.soloTrack(desk)] ?? 0},
                    set:{link.scope.layout[offset:key,solo:link.soloTrack(desk)]=$0}),in:-0.48...0.48)
            }
            Picker(L("Probe"),selection:Binding(get:{link.layout.probe10.contains(key)},set:{
                if $0 != link.layout.probe10.contains(key) {probe(key)}
            })) {
                Text(verbatim:"1×").tag(false)
                Text(verbatim:"10×").tag(true)
            }.pickerStyle(.segmented)
            Text(L("Display only. Trigger levels refer to the BNC input."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            Divider()
            commands(key)
        }.frame(width:238).padding(14)
    }
    private func inputs(_ compact:Bool)->some View {
        HStack(spacing:compact ? 4:6) {
                ForEach(members) {key in channel(key,compact:compact)}
                if group.ready,desk.page.math != nil {
                    Button("M") {desk.select("M")}.foregroundStyle(DeskColor.trace("M"))
                        .contextMenu {Button(L("Show or hide {0}","M")) {desk.toggle("M")}}
                }
        }.fixedSize()
    }
    var body:some View {
        ViewThatFits(in:.horizontal) {
            inputs(false)
            inputs(true)
            scopeChoiceRow(L("All channels"),id:"scope.traces.all") {
                inputs(true)
            } choices:{allChoices}
        }.frame(maxWidth:.infinity,alignment:.leading).frame(height:28)
            .popover(item:$adjusting) {key in settings(key)}
    }
    @ViewBuilder private var allChoices:some View {
            Button(L("Show all channels")) {link.scope.layout.hidden.subtract(members)}
            Divider()
            ForEach(members) {key in
                Menu(key.name) {
                    Button(L("Analyze {0}",key.name)) {link.select(key,desk)}
                    Toggle(L("Visible"),isOn:Binding(get:{link.shown.contains(key)},set:{
                        if $0 != link.shown.contains(key) {link.toggle(key,desk)}
                    }))
                    commands(key)
                }
            }
    }
}
#endif
