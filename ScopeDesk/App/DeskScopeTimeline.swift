#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

struct ScopeInput:Hashable,Identifiable,Sendable {
    let card:FleetBinding
    let channel:Int
    var id:Self {self}
    var name:String {card.label+" CH "+String(channel)}
    static func list(_ members:[FleetBinding])->[Self] {
        members.sorted {$0.port<$1.port}.flatMap {id in (0...1).map {Self(card:id,channel:$0)}}
    }
}

/// The same mathematical time base for every input. All values here are
/// nanoseconds relative to a trigger or to the right edge of a RAM window.
/// It does not turn two unrelated hardware counters into a single epoch.
struct ScopeSpan:Equatable,Sendable {
    let lower,upper:Double
    var width:Double {upper-lower}
    func time(_ x:Double)->Double {lower+x*width}
    func position(_ ns:Double)->Double {(ns-lower)/width}
    /// Keep adjacent tick labels distinct when panned to the far end of
    /// a long record, even at a few samples per division.
    var timeDigits:Int {
        guard width>0,width.isFinite else {return 5}
        let ratio=max(abs(lower),abs(upper))/width
        return min(13,max(5,Int(ceil(log10(max(1,ratio))))+2))
    }
    func label(_ ns:Double)->String {
        abs(ns)<width*1e-10 ? "0 s":compact(ns*1e-9,"s",digits:timeDigits)
    }
    func union(_ b:Self)->Self {.init(lower:min(lower,b.lower),upper:max(upper,b.upper))}
    func intersects(_ b:Self)->Bool {lower<b.upper && b.lower<upper}
}

struct ScopeClock:Equatable,Sendable {
    let samples:Int
    let stepNS,zero:Double
    var shiftPS=0.0
    var latest=false
    var span:ScopeSpan {ScopeSpan(lower:time(0),upper:time(latest ? samples-1:samples))}
    func time(_ sample:Int)->Double {(Double(sample)-zero)*stepNS+shiftPS/1000}
    func index(_ ns:Double)->Double {(ns-shiftPS/1000)/stepNS+zero}
    func visible(_ window:ScopeSpan)->Range<Int>? {
        guard window.intersects(span) else {return nil}
        let lo=max(0,Int(floor(index(window.lower)))-1)
        let end=min(samples,Int(ceil(index(window.upper)))+1)
        return lo<end ? lo..<end:nil
    }
}

struct ScopeCamera:Equatable,Sendable {
    private(set) var selected:ScopeSpan?
    func visible(_ full:ScopeSpan,minimum:Double=0)->ScopeSpan {
        guard let chosen=selected else {return full}
        // The same camera survives a rate change or a return to rolling
        // capture. A magnified full-rate window may be shorter than a
        // single sample of the new signal.
        let width=max(minimum,chosen.width)
        guard width<full.width else {return full}
        let left=min(full.upper-width,max(full.lower,chosen.lower-(width-chosen.width)/2))
        return .init(lower:left,upper:left+width)
    }
    mutating func zoom(_ factor:Double,full:ScopeSpan,anchor:Double,minimum:Double) {
        guard factor.isFinite,factor>0,anchor.isFinite,full.width>0 else {return}
        let old=visible(full,minimum:minimum),n=min(full.width,max(minimum,old.width/factor))
        if n>=full.width {selected=nil;return}
        let x=min(1,max(0,anchor))
        let left=min(full.upper-n,max(full.lower,old.time(x)-x*n))
        selected = .init(lower:left,upper:left+n)
    }
    mutating func pan(_ delta:Double,full:ScopeSpan,minimum:Double=0) {
        guard delta.isFinite,selected != nil else {return}
        let old=visible(full,minimum:minimum)
        let left=min(full.upper-old.width,max(full.lower,old.lower+delta))
        selected = .init(lower:left,upper:left+old.width)
    }
}

struct ScopeLayout:Equatable,Sendable {
    var hidden=Set<ScopeInput>()
    var order=[ScopeInput]()
    var overlay=false
    var gain=[ScopeInput:Double]()
    var probe10=Set<ScopeInput>()
    var offset=[ScopeInput:Double]()
    // Overlay and multi-track offsets are relative to a different plot.
    // A single stacked trace starts centered and remembers its own edits.
    private var soloOffset=[ScopeInput:Double]()
    subscript(offset key:ScopeInput,solo solo:Bool)->Double? {
        get {solo ? soloOffset[key]:offset[key]}
        set {
            if solo {soloOffset[key]=newValue}
            else {offset[key]=newValue}
        }
    }
    var camera=ScopeCamera()
    func shown(_ all:[ScopeInput])->[ScopeInput] {
        let ordered=order.filter {all.contains($0)}+all.filter {!order.contains($0)}
        let subset=ordered.filter {!hidden.contains($0)}
        return subset.isEmpty ? Array(all.prefix(1)):subset
    }
    mutating func toggle(_ input:ScopeInput,among all:[ScopeInput]) {
        let visible=shown(all)
        if visible.contains(input) && visible.count==1 {return}
        hidden.subtract(visible)
        if !hidden.insert(input).inserted {hidden.remove(input)}
    }
    mutating func solo(_ input:ScopeInput,among all:[ScopeInput]) {
        hidden.subtract(all)
        hidden.formUnion(all.filter {$0 != input})
    }
}

/// Each column has its own endpoints. The final partial page, cropped
/// filters and differing rates are never stretched to fill the viewport.
struct ScopeBand:Sendable {
    let first,last:Int
    let low,high:Double

    // When a step falls between adjacent columns, neither column contains
    // its slope. Only the interval between the facing limits is certain.
    func bridge(from prior:ScopeBand)->(start:Double,end:Double)? {
        guard prior.last+1==first else {return nil}
        if prior.high<low {return (prior.high,low)}
        if prior.low>high {return (prior.low,high)}
        return nil
    }
}
struct ScopeLine:Sendable {
    let input:ScopeInput
    let clock:ScopeClock
    let bands:[ScopeBand]
    let millivolts:Bool
    let corrected:Bool
    let lanes:String
    var points:Bool {bands.first.map {$0.first==$0.last} ?? false}

    func read(_ ns:Double)->ScopeBand? {
        let span=clock.span
        guard ns.isFinite,ns>=span.lower,clock.latest ? ns<=span.upper:ns<span.upper,
              let nearest=Int(exactly:clock.index(ns).rounded()) else {return nil}
        // The inverse can round across an integer at an exact sample time
        // (e.g. -3e-8 instead of 0 on a 536M record). Decide which side
        // of an envelope boundary is visible in the original time domain.
        let index = !points && ns<clock.time(nearest) ? nearest-1:nearest
        var lo=0,hi=bands.count
        while lo<hi {
            let mid=(lo+hi)/2
            if bands[mid].last<index {lo=mid+1} else {hi=mid}
        }
        return lo<bands.count && bands[lo].first<=index ? bands[lo]:nil
    }
}

struct ScopeTrace:Sendable {
    let card:FleetBinding
    let clock:ScopeClock
    let lanes:[String]
    var inputs:[Int]=[0,1]
    var frame:LiveRefFrame?
    var display:LiveRefDisplay?
    var deep:(any RecordSamples)?
    var corrected=false
    var calibration:LiveRefDC.Checked?
    var revision:UUID?
    var streaming:(RollingMemory,RollingMemory.Progress)?
    var frozen:ScopeFrame?
    var finite:Data?
    var segmentIndex:Int?

    struct Stamp:Equatable,Sendable {
        let card:FleetBinding
        let clock:ScopeClock
        let ordinal,record:Int?
        let ref:UInt64?
        let key,view:UUID?
        let corrected:Bool
        let memory:ObjectIdentifier?
        let bytes:UInt64?
    }
    var stamp:Stamp {
        .init(card:card,clock:clock,ordinal:frame?.ordinal,record:frame?.id ?? segmentIndex,
              ref:frame?.reference,key:deep?.identity,view:revision,corrected:corrected,
              memory:streaming.map {ObjectIdentifier($0.0)},bytes:streaming?.1.bytes)
    }

    static func capture(_ s:LiveRefSettings,frame:LiveRefFrame?,view:LiveRefDisplay?=nil,
                        archive:(any RecordSamples)?=nil,shift:Double?=nil,corrected:Bool=false,
                        calibration:LiveRefDC.Checked?=nil,revision:UUID?=nil)->Self {
        let deep=archive ?? frame.flatMap(MemoryRecord.init)
        let actual=deep?.arm ?? frame
        let setup=actual?.settings ?? s
        let points=deep?.points ?? actual?.points ?? setup.samples
        let trigger=deep?.triggerSample ?? actual?.zero ?? Double(setup.sampleBefore)
        let offset=shift.flatMap {$0.isFinite && abs($0)<204800 ? $0:nil} ?? 0
        let clock=ScopeClock(samples:points,stepNS:setup.io.sampleNS,zero:trigger,shiftPS:offset)
        return .init(card:s.id,clock:clock,lanes:setup.io.divider==1 ? ScopeFrame.pairNames:
            ScopeFrame.streamPairLabels(setup.io.divider),inputs:setup.inputs,frame:actual,display:view,deep:deep,
            corrected:corrected,calibration:calibration,revision:revision)
    }
    static func stream(_ member:FleetPlan.Member,_ memory:RollingMemory,_ p:RollingMemory.Progress)->Self {
        // A switch can publish the next ring before the UI receives its
        // updated plan. Always interpret samples with their own clock.
        let points=p.samples,rate=memory.rate
        return .init(card:member.id,clock:.init(samples:points,stepNS:1e9/rate.samplesPerSecond,zero:Double(points-1),latest:true),
                     lanes:ScopeFrame.streamPairLabels(rate.divisor),inputs:memory.activeInputs,streaming:(memory,p))
    }
    static func segment(_ t:FleetBuffer.Track,_ index:Int,key:UUID)->Self? {
        guard t.events.indices.contains(index),t.retained.indices.contains(index) else {return nil}
        let zero=Double(t.events[index].origin.before)*2,body=t.retained[index]
        guard body.count==FullAnalogRecord.groups*8 else {return nil}
        return .init(card:t.id,clock:.init(samples:body.count/4,stepNS:0.4,zero:zero),lanes:ScopeFrame.pairNames,
                     revision:key,finite:body,segmentIndex:index)
    }
}
struct ScopeScene:Sendable {
    var traces:[ScopeTrace]
    var timing:String
    var warning=false
    var full:ScopeSpan {
        let spans=traces.map(\.clock.span)
        guard let first=spans.first else {return .init(lower:-1,upper:1)}
        return spans.dropFirst().reduce(first) {$0.union($1)}
    }
    var minimum:Double {8*(traces.map(\.clock.stepNS).min() ?? 1)}
}

/// The renderer requests bounded extrema at overview scale and individual
/// samples on zoom. The main actor never iterates over a resident DMA slot.
actor ScopeSampler {
    static let recordMetricLimit=262144
    private var readers=[FleetBinding:HistorySampler]()
    private var cache=[FleetBinding:(ScopeTrace.Stamp,Range<Int>,[ScopeLine])]()
    func read(_ scene:ScopeScene,window:ScopeSpan,exact:Bool=false)async throws->[ScopeInput:ScopeLine] {
        let ids=Set(scene.traces.map(\.card))
        readers=readers.filter {ids.contains($0.key)}
        cache=cache.filter {ids.contains($0.key)}
        var result=[ScopeInput:ScopeLine]()
        for trace in scene.traces {
            try Task.checkCancellation()
            guard let range=exact ? trace.clock.samples(in:window):trace.clock.visible(window) else {continue}
            let lines:[ScopeLine]
            if let old=cache[trace.card],old.0==trace.stamp,old.1==range {
                lines=old.2
            } else {
                lines=try await render(trace,range)
                try Task.checkCancellation()
                if !lines.isEmpty {cache[trace.card]=(trace.stamp,range,lines)}
            }
            for line in lines {result[line.input]=line}
        }
        return result
    }

    private func tracks(_ view:LiveRefDisplay,_ trace:ScopeTrace,_ range:Range<Int>,base:Int=0)->[ScopeLine] {
        trace.inputs.map {channel in
            let track=view.tracks[channel]
            let valid=track.mv.indices.clamped(to:(range.lowerBound-base)..<(range.upperBound-base))
            let strideSize=max(1,(valid.count+4095)/4096)
            var bands=[ScopeBand]()
            for i in stride(from:valid.lowerBound,to:valid.upperBound,by:strideSize) {
                let end=min(i+strideSize,valid.upperBound)
                var a=track.mv[i],b=a
                for j in (i+1)..<end {
                    let v=track.mv[j]
                    a=min(a,v);b=max(b,v)
                }
                bands.append(.init(first:i+base,last:end+base-1,low:a,high:b))
            }
            return ScopeLine(input:.init(card:trace.card,channel:channel),clock:trace.clock,bands:bands,
                millivolts:true,corrected:track.usedQuad || track.fit != nil || track.dc != nil,lanes:trace.lanes[channel])
        }
    }

    private func fromTiles(_ tiles:[PXIeRollingTile],trace:ScopeTrace,scales:[CenteredLevels.Scale]?,
                           bounds:(Int)->(Int,Int))->[ScopeLine] {
        trace.inputs.map {channel in
            let scale=scales.flatMap {$0.count==2 ? $0[channel]:nil}
            let k=scale?.mvPerCode ?? 1,bias=scale?.zeroMV ?? 0
            var bands=[ScopeBand]()
            bands.reserveCapacity(tiles.count)
            for (i,tile) in tiles.enumerated() {
                let (a,b)=bounds(i)
                let lo=Double(channel==0 ? tile.lo0:tile.lo1)*k+bias
                let hi=Double(channel==0 ? tile.hi0:tile.hi1)*k+bias
                bands.append(.init(first:a,last:b,low:min(lo,hi),high:max(lo,hi)))
            }
            return ScopeLine(input:.init(card:trace.card,channel:channel),clock:trace.clock,bands:bands,
                             millivolts:scale != nil,corrected:false,lanes:trace.lanes[channel])
        }
    }
    private func render(_ trace:ScopeTrace,_ range:Range<Int>)async throws->[ScopeLine] {
        if let (memory,p)=trace.streaming {return try rolling(trace,memory,p,range)}
        if let frozen=trace.frozen {
            let width=max(1,(range.count+4095)/4096)
            return frozen.channels.enumerated().compactMap {i,name in
                guard trace.inputs.indices.contains(i),let values=frozen.values[name] else {return nil}
                var bands=[ScopeBand]()
                for a in stride(from:range.lowerBound,to:range.upperBound,by:width) {
                    let b=min(a+width,range.upperBound),slice=values[a..<b]
                    bands.append(.init(first:a,last:b-1,low:slice.min()!,high:slice.max()!))
                }
                return ScopeLine(input:.init(card:trace.card,channel:trace.inputs[i]),clock:trace.clock,bands:bands,
                    millivolts:frozen.unit==ScopeFrame.estimatedMV,corrected:false,lanes:name)
            }
        }
        if let body=trace.finite {return try finite(trace,body,range)}
        guard let frame=trace.frame,frame.hit else {return []}
        if let view=trace.display {return tracks(view,trace,range)}
        if trace.corrected,let deep=trace.deep,range.count<=DeepBufferView.detailLimit,
           frame.settings.io.divider==1 {
            // Include a filter margin at both sides and keep the ADC parity.
            let center=(range.lowerBound+range.upperBound)/2
            let n=min(deep.points,RecordStorage.detail)
            let first=min(max(0,center-n/2),deep.points-n)/2*2
            let slice=try deep.frame(first:first,count:n)
            let view=try LiveRefDisplay(slice,enabled:true,calibration:trace.calibration)
            return tracks(view,trace,range,base:first)
        }
        let sampler=readers[trace.card] ?? HistorySampler()
        readers[trace.card]=sampler
        let view=try await sampler.read(frame,deep:trace.deep,other:nil,range:range)
        let width=range.count<=4096 ? 1:RecordEnvelope.columnWidth(range.count,columns:4096)
        return fromTiles(view.columns,trace:trace,scales:frame.scales) {i in
            let a=Int(view.firstSample)+width*i
            return (a,min(Int(view.endSample),a+width)-1)
        }
    }

    private func rolling(_ trace:ScopeTrace,_ memory:RollingMemory,_ p:RollingMemory.Progress,
                         _ range:Range<Int>)throws->[ScopeLine] {
        let q=p.tileSamples,n=p.samples
        let key="0x"+String(trace.card.registryID,radix:16)
        guard !range.isEmpty,range.lowerBound>=0,range.upperBound<=n,!memory.previewBacklogged else {
            throw RollingMemory.invalid
        }
        // A normal 65,536-point window spans only 128 hardware tiles.
        // Build up to 4,096 columns from the actual samples. Include the
        // two neighbors requested by visible(), but no extra edge tile.
        if range.count<=262144+2 {
            let first=p.firstSample+UInt64(range.lowerBound)
            let width=(range.count+4095)/4096
            guard let (bins,preview)=DeskFeed.envelope(memory,first:first,count:range.count,width:width) else {
                throw RollingMemory.invalid
            }
            try Task.checkCancellation()
            let scales=preview?.registryID==key ? preview?.scales:nil
            return fromTiles(bins,trace:trace,scales:scales) {i in
                let a=range.lowerBound+i*width
                return (a,min(range.upperBound,a+width)-1)
            }
        }
        let first=range.lowerBound/q,end=min(n/q,(range.upperBound+q-1)/q)
        guard let view=memory.view(columns:2048,latestGroups:(end-first)*q/p.samplesPerGroup,shared:p,skipTiles:n/q-end),
              !view.columns.isEmpty else {throw RollingMemory.invalid}
        let base=Int(view.firstSample-p.firstSample)
        let count=Int(view.endSample-view.firstSample)/q,size=view.columns.count
        let scales=view.preview?.registryID==key ? view.preview?.scales:nil
        return fromTiles(view.columns,trace:trace,scales:scales) {i in
            (base+i*count/size*q,base+(i+1)*count/size*q-1)
        }
    }

    private func finite(_ trace:ScopeTrace,_ body:Data,_ range:Range<Int>)throws->[ScopeLine] {
        let width=range.count<=4096 ? 1:RecordEnvelope.columnWidth(range.count,columns:4096)
        let start=range.lowerBound/width*width
        let end=min(trace.clock.samples,(range.upperBound+width-1)/width*width)
        let bins=body.withUnsafeBytes {raw -> [PXIeRollingTile] in
            let samples=raw.baseAddress!.assumingMemoryBound(to:Int16.self)
            if width==1 {
                return (start..<end).map {i in
                    let at=i/2*4+i%2
                    let a=Int16(littleEndian:samples[at])>>6,b=Int16(littleEndian:samples[at+2])>>6
                    var tile=PXIeRollingTile()
                    tile.lo0=a;tile.hi0=a;tile.lo1=b;tile.hi1=b
                    return tile
                }
            }
            var result=[PXIeRollingTile](repeating:.init(),count:(end-start+width-1)/width)
            let n=(end-start)/width
            if n>0 {_=PXIeDeepEnvelope(samples+start*2,&result,UInt32(n),UInt32(width),false)}
            if start+n*width<end {
                var tile=PXIeRollingTile()
                _=PXIeDeepEnvelope(samples+(start+n*width)*2,&tile,1,UInt32(end-start-n*width),false)
                result[n]=tile
            }
            return result
        }
        return fromTiles(bins,trace:trace,scales:nil) {i in
            let a=start+width*i
            return (a,min(end,a+width)-1)
        }
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
extension DeskScopeGroup {
    func scene(_ plan:FleetPlan,presented:Bool=false)->ScopeScene {
        let all=cards(plan),shared=mode(plan) != .independent
        let comparison=all.count>1 ? L("Local triggers · independent records"):L("Hardware REF")
        var scene=ScopeScene(traces:[],timing:comparison)
        if shared,let tx=selected(plan),let bus=tx.busPlan,bus.devices==plan.ordered.map(\.id) {
            let a:LiveRefFrame?,b:LiveRefFrame?
            let timing:LiveBusTiming?
            var primary:LiveRefDisplay?,peer:LiveRefDisplay?
            if let pair=presented ? tx.presentation?.group:tx.matchedGroup,pair.source.settings.id==bus.source.id,pair.listener.settings.id==bus.listener.id {
                a=pair.source;b=pair.listener
                timing=LiveBusTiming(pair.source,pair.listener,baseline:tx.groupOrigin,calibration:nil,clock:tx.groupClock)
            } else if let view=tx.presentation,let second=view.listener,view.source.frame.settings.id==bus.source.id,
                      second.frame.settings.id==bus.listener.id,tx.busHistory?.plan.devices==bus.devices {
                primary=view.source;peer=second;a=primary?.frame;b=peer?.frame
                timing=view.timing
            } else {a=nil;b=nil;timing=nil}
            let axis:LiveBusTiming.Axis=mode(plan) == .phase ? .backplane:tx.timeAxis
            let offset=timing?.offset(axis)
            let path=bus.source.id.label+" → PXI_Trig0 → "+bus.listener.id.label
            scene.timing=path
            if let offset {
                let name=axis == .backplane ? L("Backplane reference"):axis == .common ?
                    L("Common point · cycle 0"):L("Relative to first pair")
                scene.timing+="  ·  "+name+String(format:" %+.3f ns",offset/1000)
            } else if a != nil {
                scene.timing+="  ·  "+L("Local hardware REF")
                scene.warning=axis != .local
            }
            scene.traces=[
                .capture(bus.source,frame:a,view:primary,corrected:tx.compensateADC,
                         calibration:tx.adc,revision:primary==nil ? nil:tx.presentation?.revision),
                .capture(bus.listener,frame:b,view:peer,shift:offset,corrected:tx.compensateADC,
                         calibration:tx.peerADC,revision:peer==nil ? nil:tx.presentation?.revision)
            ]
        } else {
            for rx in all {
                // Never replace a missing peer with an independently
                // acquired trace, or reuse the previous paired run as local.
                let visible=rx.showing
                let local = !shared && rx.busHistory==nil && rx.groupListener==nil &&
                    visible?.settings.io.bus==nil && (visible==nil || visible?.settings.id==rx.id)
                let view=local && !rx.windowed ? rx.preview:nil
                let frame=local ? view?.frame ?? visible:nil
                scene.traces.append(.capture(rx.settings,frame:frame,view:view,
                    archive:local ? rx.archive:nil,corrected:rx.compensateADC,
                    calibration:rx.replayingRecords ? nil:rx.adc,revision:view==nil ? nil:rx.presentation?.revision))
            }
        }
        return scene
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
extension ScopeClock {
    /// Exact half-open boundaries. A point on an event boundary belongs
    /// to the interval on its right, also at the end of a 536M record.
    func samples(in window:ScopeSpan)->Range<Int>? {
        guard window.lower.isFinite,window.upper.isFinite,window.width>0 else {return nil}
        func lowerBound(_ target:Double)->Int {
            var lo=0,hi=samples
            while lo<hi {
                let mid=(lo+hi)/2
                if time(mid)<target {lo=mid+1} else {hi=mid}
            }
            return lo
        }
        let a=lowerBound(window.lower),b=lowerBound(window.upper)
        return a<b ? a..<b:nil
    }
}

extension ScopeSampler {
    // Match the focused Live window: keep timing on a bounded sample grid,
    // and include every ADC sample in the voltage statistics, even a short
    // last bin. Read absolute indices so a wrap cannot splice two windows.
    private func largeLiveMetrics(_ trace:ScopeTrace,_ memory:RollingMemory,_ p:RollingMemory.Progress,
                                  _ range:Range<Int>)throws->[ScopeInput:TraceMetrics] {
        let first=p.firstSample+UInt64(range.lowerBound)
        var width=p.samplesPerGroup
        while range.count>524288*width {width*=2}
        let tile=UInt64(p.tileSamples)
        var bins=[PXIeRollingTile]()
        var preview:RollingMemory.Preview?
        if width==p.tileSamples,first%tile==0,range.count%width==0 {
            let group=first/UInt64(p.samplesPerGroup)
            guard let (_,scale)=memory.analysisCopy(group..<(group+1),waitForWriter:true),
                  let index=memory.historyTiles(first/tile..<(first/tile+UInt64(range.count/width))) else {return [:]}
            preview=scale
            bins=index
        } else {
            bins.reserveCapacity((range.count+width-1)/width)
            for offset in stride(from:0,to:range.count,by:1<<20) {
                try Task.checkCancellation()
                let count=min(1<<20,range.count-offset)
                guard let (part,scale)=DeskFeed.envelope(memory,first:first+UInt64(offset),count:count,
                                                         width:width,waitForWriter:true) else {return [:]}
                bins.append(contentsOf:part)
                preview=scale
            }
        }
        let key="0x"+String(trace.card.registryID,radix:16)
        let scales=preview?.registryID==key ? preview?.scales:nil
        let dt=trace.clock.stepNS*1e-9*Double(width)
        var result=[ScopeInput:TraceMetrics]()
        for i in trace.inputs {
            try Task.checkCancellation()
            let gain=scales?[i].mvPerCode ?? 1,zero=scales?[i].zeroMV ?? 0
            let moments=DeskPage.Moments(tiles:bins,stride:width,second:i==1,gain:gain,zero:zero)
            let x=bins.map {Double(i==0 ? $0.first0:$0.first1)*gain+zero}
            let timing=try ScopeDSP.measure(x[...],intervalS:dt)
            result[ScopeInput(card:trace.card,channel:i)]=moments.measure(bins.indices,timing:timing,dt:dt,sampleCount:range.count)
        }
        return result
    }

    func metrics(_ scene:ScopeScene,gate:ScopeSpan)throws->[ScopeInput:TraceMetrics] {
        var values=[ScopeInput:TraceMetrics]()
        for trace in scene.traces {
            try Task.checkCancellation()
            guard let range=trace.clock.samples(in:gate),range.count>=2 else {continue}
            if trace.streaming==nil && trace.frozen==nil && range.count>Self.recordMetricLimit {continue}
            let samples:[[Double]]
            if let (memory,p)=trace.streaming {
                guard !memory.previewBacklogged else {continue}
                if range.count>Waveform.maxSamples {
                    values.merge(try largeLiveMetrics(trace,memory,p,range)) {_,new in new}
                    continue
                }
                let first=p.firstSample+UInt64(range.lowerBound),density=UInt64(p.samplesPerGroup)
                let last=first+UInt64(range.count)
                var cursor=first/density
                let limit=(last+density-1)/density
                var rows=[[Double](),[Double]()]
                for i in trace.inputs {rows[i].reserveCapacity(range.count)}
                while cursor<limit {
                    try Task.checkCancellation()
                    let end=min(cursor+16384,limit)
                    guard let (raw,preview)=memory.analysisCopy(cursor..<end,waitForWriter:true) else {break}
                    let key="0x"+String(trace.card.registryID,radix:16)
                    let scales=preview?.registryID==key ? preview?.scales:nil
                    raw.withUnsafeBytes {buf in
                        for i in trace.inputs {
                            let gain=scales?[i].mvPerCode ?? 1,bias=scales?[i].zeroMV ?? 0
                            let offset=memory.sampledInput==nil ? i*2:0
                            for j in max(cursor*density,first)..<min(end*density,last) {
                                let word=buf.loadUnaligned(fromByteOffset:Int(j-cursor*density)*p.bytesPerSample+offset,as:Int16.self)
                                rows[i].append(Double(Int16(littleEndian:word)>>6)*gain+bias)
                            }
                        }
                    }
                    cursor=end
                }
                guard trace.inputs.allSatisfy({rows[$0].count==range.count}) else {continue}
                samples=rows
            } else if let frame=trace.frozen {
                var rows=[[Double](),[Double]()]
                for (i,name) in zip(trace.inputs,frame.channels) {
                    if let values=frame.values[name] {rows[i]=Array(values[range])}
                }
                samples=rows
            } else if let data=trace.finite {
                samples=data.withUnsafeBytes {raw in
                    (0...1).map {ch in
                        range.map {i -> Double in
                            let off=(i/2*4+i%2+ch*2)*2
                            return Double(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:off,as:Int16.self))>>6)
                        }
                    }
                }
            } else if let frame=trace.frame,frame.hit {
                let view:LiveRefDisplay,base:Int
                if let deep=trace.deep {
                    let margin=trace.corrected && range.count<=DeepBufferView.detailLimit ? DeepBufferView.margin(frame.settings):0
                    base=max(0,range.lowerBound-margin) & ~1
                    let end=min(deep.points,range.upperBound+margin+1) & ~1
                    guard end-base<=RecordStorage.detail else {continue}
                    let cut=try deep.frame(first:base,count:end-base)
                    view=try LiveRefDisplay(cut,enabled:margin>0,calibration:trace.calibration)
                } else {
                    base=0
                    view=try trace.display ?? LiveRefDisplay(frame,enabled:trace.corrected,calibration:trace.calibration)
                }
                let slice=(range.lowerBound-base)..<(range.upperBound-base)
                guard slice.clamped(to:view.common)==slice else {continue}
                samples=view.tracks.map {$0.mv.isEmpty ? []:Array($0.mv[slice])}
            } else {continue}
            for (i,x) in samples.enumerated() where x.count>=2 {
                values[ScopeInput(card:trace.card,channel:i)]=try ScopeDSP.measure(x[...],intervalS:trace.clock.stepNS*1e-9)
            }
        }
        return values
    }
}
#endif
