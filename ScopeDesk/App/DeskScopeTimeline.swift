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
    var overlay=false
    var gain=[ScopeInput:Double]()
    var probe10=Set<ScopeInput>()
    var offset=[ScopeInput:Double]()
    var camera=ScopeCamera()
    func shown(_ all:[ScopeInput])->[ScopeInput] {
        let subset=all.filter {!hidden.contains($0)}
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
    var frame:LiveRefFrame?
    var display:LiveRefDisplay?
    var deep:(any RecordSamples)?
    var corrected=false
    var calibration:LiveRefDC.Checked?
    var revision:UUID?
    var streaming:(RollingMemory,RollingMemory.Progress)?
    var finite:Data?

    struct Stamp:Equatable,Sendable {
        let card:FleetBinding
        let clock:ScopeClock
        let ordinal,record:Int?
        let ref:UInt64?
        let key,view:UUID?
        let corrected:Bool
        let bytes:UInt64?
    }
    var stamp:Stamp {
        .init(card:card,clock:clock,ordinal:frame?.ordinal,record:frame?.id,
              ref:frame?.reference,key:deep?.identity,view:revision,corrected:corrected,bytes:streaming?.1.bytes)
    }

    static func capture(_ s:LiveRefSettings,frame:LiveRefFrame?,view:LiveRefDisplay?=nil,
                        archive:(any RecordSamples)?=nil,shift:Double?=nil,corrected:Bool=false,
                        calibration:LiveRefDC.Checked?=nil,revision:UUID?=nil)->Self {
        let deep=archive ?? frame.flatMap(MemoryRecord.init)
        let actual=deep?.arm ?? frame
        let setup=actual?.settings ?? s
        let points=deep?.points ?? actual?.points ?? setup.points
        let trigger=deep?.triggerSample ?? actual?.zero ?? Double(setup.visibleBefore)
        let offset=shift.flatMap {$0.isFinite && abs($0)<204800 ? $0:nil} ?? 0
        let clock=ScopeClock(samples:points,stepNS:setup.io.sampleNS,zero:trigger,shiftPS:offset)
        return .init(card:s.id,clock:clock,lanes:setup.io.divider==1 ? ScopeFrame.pairNames:
            ScopeFrame.streamPairLabels(setup.io.divider),frame:actual,display:view,deep:deep,
            corrected:corrected,calibration:calibration,revision:revision)
    }
    static func stream(_ member:FleetPlan.Member,_ memory:RollingMemory,_ p:RollingMemory.Progress)->Self {
        let points=p.retained/4
        return .init(card:member.id,clock:.init(samples:points,stepNS:1e9/member.rate.samplesPerSecond,zero:Double(points-1),latest:true),
                     lanes:ScopeFrame.streamPairLabels(member.rate.divisor),streaming:(memory,p))
    }
    static func segment(_ t:FleetBuffer.Track,_ index:Int,key:UUID)->Self? {
        guard t.events.indices.contains(index),t.retained.indices.contains(index) else {return nil}
        let zero=Double(t.events[index].origin.before)*2,body=t.retained[index]
        guard body.count==FullAnalogRecord.groups*8 else {return nil}
        return .init(card:t.id,clock:.init(samples:body.count/4,stepNS:0.4,zero:zero),lanes:ScopeFrame.pairNames,
                     revision:key,finite:body)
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
    private var readers=[FleetBinding:HistorySampler]()
    private var cache=[FleetBinding:(ScopeTrace.Stamp,ScopeSpan,[ScopeLine])]()
    func read(_ scene:ScopeScene,window:ScopeSpan)async throws->[ScopeInput:ScopeLine] {
        let ids=Set(scene.traces.map(\.card))
        readers=readers.filter {ids.contains($0.key)}
        cache=cache.filter {ids.contains($0.key)}
        var result=[ScopeInput:ScopeLine]()
        for trace in scene.traces {
            try Task.checkCancellation()
            guard let range=trace.clock.visible(window) else {continue}
            let lines:[ScopeLine]
            if let old=cache[trace.card],old.0==trace.stamp,old.1==window {
                lines=old.2
            } else {
                lines=try await render(trace,range)
                try Task.checkCancellation()
                if !lines.isEmpty {cache[trace.card]=(trace.stamp,window,lines)}
            }
            for line in lines {result[line.input]=line}
        }
        return result
    }

    private func tracks(_ view:LiveRefDisplay,_ trace:ScopeTrace,_ range:Range<Int>,base:Int=0)->[ScopeLine] {
        (0...1).map {channel in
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
                millivolts:true,corrected:track.fit != nil || track.dc != nil,lanes:trace.lanes[channel])
        }
    }

    private func fromTiles(_ tiles:[PXIeRollingTile],trace:ScopeTrace,scales:[CenteredLevels.Scale]?,
                           bounds:(Int)->(Int,Int))->[ScopeLine] {
        (0...1).map {channel in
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
        let q=RollingMemory.tile/4,n=p.retained/4
        let view:RollingMemory.View?
        if let length=RollingDetail.sizes.first(where:{$0>=range.count && $0<=n}) {
            let start=p.groups.lowerBound*2+UInt64(min(range.lowerBound,n-length))
            view=memory.detailView(.init(samples:length),shared:p,at:start)
        } else {
            let first=range.lowerBound/q,end=min(n/q,(range.upperBound+q-1)/q)
            view=memory.view(columns:2048,latestGroups:(end-first)*q/2,shared:p,skipTiles:n/q-end)
        }
        guard let view,!view.columns.isEmpty else {throw RollingMemory.invalid}
        let base=Int(view.firstSample-p.groups.lowerBound*2)
        let block=view.detail==nil ? q:1
        let count=Int(view.endSample-view.firstSample)/block
        let size=view.columns.count
        let key="0x"+String(trace.card.registryID,radix:16)
        let scales=view.preview?.registryID==key ? view.preview?.scales:nil
        return fromTiles(view.columns,trace:trace,scales:scales) {i in
            (base+i*count/size*block,base+(i+1)*count/size*block-1)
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
    func scene(_ plan:FleetPlan)->ScopeScene {
        let all=cards(plan),shared=mode(plan) != .independent
        let comparison=all.count>1 ? L("Local triggers · independent records"):L("Hardware REF")
        var scene=ScopeScene(traces:[],timing:comparison)
        if shared,let tx=selected(plan),let bus=tx.busPlan,bus.devices==plan.ordered.map(\.id) {
            let a:LiveRefFrame?,b:LiveRefFrame?
            let timing:LiveBusTiming?
            var primary:LiveRefDisplay?,peer:LiveRefDisplay?
            if let pair=tx.matchedGroup,pair.source.settings.id==bus.source.id,pair.listener.settings.id==bus.listener.id {
                a=pair.source;b=pair.listener
                timing=LiveBusTiming(pair.source,pair.listener,baseline:tx.groupOrigin,calibration:nil,clock:nil)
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
