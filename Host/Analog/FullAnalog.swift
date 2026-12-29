import Foundation
import CryptoKit

/// Driver-owned state stamped at start and on each page. The prior
/// reference belongs to the last completed record on the same card.
struct FullRound: Codable, Equatable {
    let number:Int
    let previousReference:UInt64
    let initialRecords:UInt64
    // Nil is the cold or ordinary input state. Only the exact analog
    // status observed on a previous committed slot may carry forward.
    let previousReceiver:UInt32?
    var words:[UInt64] {
        [UInt64(number),previousReference,initialRecords | (UInt64(previousReceiver ?? 0)<<32)]
    }
    init?(words:[UInt64]) {
        guard words.count==3, let n=Int(exactly:words[0]) else { return nil }
        number=n
        previousReference=words[1]
        initialRecords=words[2]&0xffff_ffff
        let receiver=UInt32(words[2]>>32)
        previousReceiver=receiver==0 ? nil:receiver
        guard valid else { return nil }
    }
    var valid:Bool {
        if let rx=previousReceiver, rx != 0x3c076 || number<=1 { return false }
        if number==1 { return previousReference==0 && initialRecords==0 }
        return (2...PXIeFullPasses).contains(number) &&
            previousReference>0 && previousReference<1<<61 && (initialRecords==0 || initialRecords==2)
    }
}

/// Offline verifier for the complete pair of full-rate analog records.
/// Counts remain in board units. A slot wrap changes the physical read
/// addresses only. Neither a physical timestamp nor a voltage is inferred.
struct FullAnalogSource: Codable {
    let source: String
    let table: CalibrationReport
    let front, edge: AnalogReport
    let events: [UInt64]
    var bindings: [String]? = nil
    var trim: TomicTrimReport? = nil
    var round:FullRound? = nil

    var card: String { table.card }
    var trigger:FullTriggerChoice { edge.fullChoice ?? .standard(card) }
    var input:Int { trigger.input }
    var rising:Bool { trigger.rising }
    var entry: UInt64 { edge.meta.count == 16 ? edge.meta[1]:0 }
    static let invalid = ScopeError("Full-rate analog acquisition evidence failed verification.")

    func records(replay:Bool=false) throws -> [FullAnalogRecord] {
        let use:CalibrationReport.Use = replay ? .fastArchive(fixture:source=="fixture") : .live
        if source=="directDMA" {
            guard let bindings, bindings.count==2, Set(bindings).count==2,
                  bindings.allSatisfy({ id in
                      guard let n=UInt64(id.dropFirst(2),radix:16) else { return false }
                      return n>0 && "0x"+String(n,radix:16)==id
                  }) else { throw Self.invalid }
        } else if source != "fixture" || bindings != nil { throw Self.invalid }
        guard table.version>=101 ? round?.valid==true : round==nil else { throw Self.invalid }
        guard table.version>=102 || round?.previousReceiver==nil else { throw Self.invalid }
        let prior=round?.previousReference ?? 0
        guard ["A","B"].contains(card),
              front.preset==edge.preset,
              let profile=TomicProfile(table,card:card,registryID:table.registryID,use:use)?.qualified(front.preset),
              trim?.verified(against:profile) ?? true,
              let tdc=profile.tdc, tdc.lowerBound >= 60, tdc.upperBound <= 200,
              tdc.lowerBound < tdc.upperBound, front.test == .front,
              front.verified(against:profile), edge.fullRateEdge(against:profile,previousReceiver:round?.previousReceiver),
              events.count==48 else { throw Self.invalid }
        let timing=try DMAEvents(card:card,id:table.registryID,link:Array(events[..<16]),
                                 details:Array(events[16..<32]),trace:Array(events[32...]),previousReference:prior,analog:true)
        guard timing.verified, timing.deferred == true, timing.tagMask==0xbc,
              timing.changedWords==10, timing.observedBytes==80, timing.segments.count==2,
              timing.statusAtCompletion==0xc03, timing.hostWindowUS[1]-timing.hostWindowUS[0]>=124000
        else { throw Self.invalid }
        let trace=edge.trace
        var records=[FullAnalogRecord]()
        for (index,segment) in timing.segments.enumerated() {
            let result=try FullAnalogRecord(segment,after:records.last?.reference ?? (prior==0 ? nil:prior),tdc:tdc)
            for i in (3*index)..<(index == 0 ? 3:edge.checkpointCount-1) {
                let count=trace[i*4+2]
                guard count%8==0, count<=(result.reference-result.start)*64 else { throw Self.invalid }
            }
            records.append(result)
        }
        return records
    }
}

struct FullAnalogRecord {
    static let groups=PXIeDepthPre+PXIeDepthPost
    static let bytes=groups*8
    static let span=PXIeCrossStride
    static let tail=bytes+128-PXIeStreamWindowBytes
    static let windows=PXIeDepthCount+1

    let depth:InputDepth
    let origin:InputOrigin
    let start,reference,tdcWord: UInt64
    let timing:AnalogTiming?
    let first,written: Int
    var base: Int { first*8/128*128 }
    var anchor: Int { base + 8*(origin.before-PXIeRecordPoints/2) }

    /// Coarse counters have unrelated epochs. A shared analog edge also
    /// carries a sender fine position which may borrow one 800 ps group.
    /// Preserve its sign. A passive listener must use its coarse boundary.
    func phaseOrigin(to listener:Self) -> (sender:Int,listener:Int,ticks:Int64)? {
        func group(_ record:Self) -> Int {
            record.first+record.origin.before-8*Int(record.reference-record.start)
        }
        let fine=group(self)
        guard group(listener)==0,listener.timing==nil,let t=timing,t.divisor==1,
              t.referenceGroup==first+origin.before,t.maxCode>t.minCode,
              fine==Int(floor((Double(t.phase)-Double(t.clampedCode-t.minCode)/Double(t.maxCode-t.minCode))/2))
        else {return nil}
        return (fine,0,Int64(listener.reference)-Int64(reference))
    }

    struct Read {
        let seek,skip,keep: Int
    }
    struct Plan {
        let logical,length,skip,keep: Int
        let reads: [Read]
    }

    init(_ segment: TimedSegment, after previous: UInt64?, tdc: ClosedRange<Int>, depth:InputDepth = .two, origin:InputOrigin = .standard,steps:Bool=false,deadline:InputDeadline = .standard,heldReference:Bool=false) throws {
        self.depth=depth
        self.origin=origin
        let armUS=heldReference ? PXIeLiveRefHoldUS:deadline.us
        guard let a=UInt64(segment.start), let b=UInt64(segment.reference), b>a, a>0,
              b<1<<61, let count=Int(segment.stopCount),
              let code=segment.tdc.flatMap({ UInt64($0) }), code<1<<61,
              pxieTomicReferenceOK(code,b,1) != 0, segment.reference==segment.sync,
              tdc.lowerBound>=60,tdc.upperBound<=200,tdc.lowerBound<tdc.upperBound,
              !steps || (depth.rawValue>=4 && origin == .standard && deadline == .standard),
              !heldReference || (!steps && depth == .one && origin == .standard && deadline == .long),
              (UInt64(origin.lead)...UInt64(steps ? PXIeBurstMaxTicks:deadline == .standard ? 16*depth.span/64:armUS*157+512)).contains(b-a)
        else { throw FullAnalogSource.invalid }
        if let previous {
            guard a>previous, a-previous>=UInt64(origin.trail) else { throw FullAnalogSource.invalid }
        }
        let ticks=Int(b-a),minimum=ticks+origin.trail
        guard (minimum...minimum+8).contains(count) else { throw FullAnalogSource.invalid }
        start=a
        reference=b
        written=count*64
        tdcWord=code
        guard let point=AnalogTiming(start:a,reference:b,fine:code,bounds:tdc,divisor:1)
        else { throw FullAnalogSource.invalid }
        timing=point
        first=point.referenceGroup-origin.before
        guard first>=0 else { throw FullAnalogSource.invalid }
        for w in 0..<Self.windows { _=try plan(w) }
    }

    /// Passive PXI_Trig0 records have coarse counters only. Validate both
    /// complete physical reads at a wrap, just as for the analog source.
    init(receiver segment:TimedSegment, after previous:UInt64?, cursor:UInt64?, origin:InputOrigin = .standard,
         depth:InputDepth = .two, ordinal:Int?=nil, sharedInput:Bool=false, sharedSteps:Bool=false,deadline:InputDeadline = .standard) throws {
        self.depth=depth
        self.origin=origin
        guard deadline == .standard || (sharedInput && !sharedSteps) else {throw FullAnalogSource.invalid}
        let maxTicks=deadline != .standard ? deadline.listenerLimit*157+512:
            (sharedSteps ? PXIeBurstMaxTicks:16*depth.span/64)
        guard !sharedSteps || (!sharedInput && ordinal != nil && cursor != nil &&
              origin == .standard && JointStepLayout(depth) != nil),
              sharedInput ? ((depth.rawValue>=4 || (depth == .two && deadline != .standard)) && ordinal != nil && (cursor != nil)==(previous==nil)):
              (depth == .two || ((depth == .four || depth == .eight || depth == .sixteen) && cursor != nil && origin == .standard)),
              segment.record==(ordinal ?? (previous==nil ? 1:2)), (1...depth.rawValue).contains(segment.record),
              segment.tdc==nil,let a=UInt64(segment.start),let b=UInt64(segment.reference),
              a>0,b>a,b<1<<61,segment.reference==segment.sync,
              UInt64(origin.lead)...UInt64(maxTicks) ~= b-a,
              let stop=Int(segment.stopCount),
              cursor.map({$0>=64 && $0%8==0 && $0-64<=(b-a)*64}) ?? (previous != nil),
              segment.referenceMinusStart==String(b-a) else { throw FullAnalogSource.invalid }
        if let previous {
            guard a>previous,a-previous>=UInt64(origin.trail),
                  segment.record>1,segment.referenceSpacing==String(b-previous)
            else { throw FullAnalogSource.invalid }
        } else if segment.record != 1 || segment.referenceSpacing != nil { throw FullAnalogSource.invalid }
        let minimum=Int(b-a)+origin.trail
        guard (minimum...minimum+8).contains(stop) else { throw FullAnalogSource.invalid }
        start=a
        reference=b
        written=stop*64
        tdcWord=0
        timing=nil
        first=Int(b-a)*8-origin.before
        guard first>=0 else { throw FullAnalogSource.invalid }
        for w in 0..<Self.windows { _=try plan(w) }
    }

    func plan(_ window: Int,layout:FullReadLayout = .regular) throws -> Plan {
        let buffer=layout != .regular, count=layout.readsPerSlot-1
        guard layout.allows(depth),(0...count).contains(window),
              !buffer || (depth != .one && origin == .standard &&
                          (layout == .jointBlocks || (tdcWord==0 && first%8==0 && (depth != .two || written<=depth.span))) &&
                          base+Self.bytes+128<=written && written-base<=depth.span)
        else {throw FullAnalogSource.invalid}
        let short=window==0, segmented=layout == .segmented || layout == .jointBlocks
        let length,logical,end:Int
        if segmented {
            let group=PXIeSegmentGroup(UInt64(base),UInt32(depth.span))
            let read=PXIeSegmentAt(group,UInt32(window))
            guard read.length>0 else {throw FullAnalogSource.invalid}
            length=Int(read.length)
            logical=base+Int(read.offset)
            end=window==count ? (first+Self.groups)*8:base+Int(PXIeSegmentAt(group,UInt32(window+1)).offset)
        } else {
            let stride=layout == .pair ? PXIePairBufferBlock:buffer ? PXIeBulkBlockBytes:PXIeStreamBlockBytes
            let payload=layout == .pair ? PXIePairBufferWindow:buffer ? PXIeBulkWindowBytes:PXIeStreamWindowBytes
            let tail=buffer ? Self.bytes+128-payload:Self.tail
            length=short ? PXIeWaveBytes:payload
            logical=short ? anchor:base+min(tail,(window-1)*stride)
            end=window==count ? (first+Self.groups)*8:base+min(tail,window*stride)
        }
        let skip=window<=1 ? first*8-base:0
        let keep=short ? 8*PXIeRecordPoints:end-logical-skip
        let pos=logical%depth.span, remaining=depth.span-pos
        guard logical%128==0,keep>0,skip>=0,skip+keep<=length else { throw FullAnalogSource.invalid }
        let reads: [Read]
        if buffer && (!segmented || length==PXIeBulkWindowBytes) && remaining<length {throw FullAnalogSource.invalid}
        if remaining>=length {
            reads=[Read(seek:pos,skip:0,keep:length)]
        } else {
            reads=[Read(seek:depth.span-length,skip:length-remaining,keep:remaining),
                   Read(seek:0,skip:0,keep:length-remaining)]
        }
        var index=logical
        for part in reads {
            let start=index-part.skip
            guard start>=max(0,written-depth.span),start+length<=written,part.keep>0,
                  start%depth.span==part.seek,part.seek%128==0,part.seek+length<=depth.span
            else { throw FullAnalogSource.invalid }
            index+=part.keep
        }
        return Plan(logical:logical,length:length,skip:skip,keep:keep,reads:reads)
    }
}

/// Large transfers own a whole page. A multi-slot Buffer also uses two
/// pages of narrow reads near the slot boundary. Split requests always
/// carry two complete, independently verifiable transactions.
struct FullAnalogAudit {
    static let frame=PXIeDepthFrameBytes
    static let size=128+16*frame
    static let pages=106
    private let marker:UInt64
    static let invalid=FullAnalogSource.invalid
    private struct Endpoint {
        let entry:UInt64
        let card,id:String
        let input:Int
        let rising:Bool
        let key:Int?
        let tail:[UInt64]
    }
    private let source:Endpoint
    private var periodicInput:Int?
    let records: [FullAnalogRecord]
    private(set) var accepted=0,transfers=0,splits=0,seams=0,anchors=0
    private(set) var maxUS=0,totalUS=0
    private var waitedSeeks=0
    // Only a validated Fleet joint journal can opt into stopped-window
    // seek waits. Preserve the historical checks on legacy file formats.
    private var fleetSeek=false
    private var fleetBlocks=false
    func forFleetReadout(blocks:Bool=false) -> Self {
        var copy=self
        copy.fleetSeek=marker&0xffff_ffff >= 0x51600130
        copy.fleetBlocks=blocks && copy.fleetSeek
        return copy
    }
    private var hasher=SHA256()
    private var failed=false
    private var retained=[Data(),Data()]
    private var reference=Data(), prior=Data()
    private var redundancy=[(Int,Data)]()
    private var steps=[[Int]]()
    private var total: Int { retained.reduce(0) { $0+$1.count } }
    var layout:FullReadLayout {fleetBlocks ? .jointBlocks:FullReadLayout(marker:marker)}
    private var segmented:Bool {layout == .segmented || fleetBlocks}
    private var buffer:Bool {layout != .regular}
    private var readsPerSlot:Int {layout.readsPerSlot}
    private var pagesPerSlot:Int {layout.pagesPerSlot}
    var totalPages:Int { records.count*pagesPerSlot }

    init(_ source: FullAnalogSource,replay:Bool=false) throws {
        self.source=Endpoint(entry:source.entry,card:source.card,id:source.table.registryID,
                             input:source.input,rising:source.rising,key:source.edge.fullChoice?.key,
                             tail:source.round?.words ?? [0,0,0])
        records=try source.records(replay:replay)
        marker=source.edge.meta[0] | (UInt64(0x5160f101)<<32)
        for i in 0..<2 { retained[i].reserveCapacity(FullAnalogRecord.bytes) }
    }

    init(paired entry:UInt64,sender:Bool,trigger:FullTriggerChoice?,api:UInt64,records:[FullAnalogRecord],pulse:Bool=false) throws {
        if pulse {
            guard api>=PXIePulseClockAPI,records.count==4,!sender || trigger?.key==34 else {throw Self.invalid}
            periodicInput=sender ? 0:1
        }
        guard api<=UInt64(PXIeStampAPI) else {throw Self.invalid}
        let steps=InputDepth(rawValue:records.count).flatMap {JointStepLayout($0,version:Int(api)-0x51600000+5)}
        guard entry>0,records.count==2 || (steps != nil && (!sender || api>=0x516000fb || trigger?.key==33)),
              api<=UInt64(PXIeStampAPI),api>=0x51600065,
              records.allSatisfy({$0.depth.rawValue==records.count && $0.origin == .standard}),
              sender==(trigger != nil), (!sender || api>=0x51600073 || trigger?.key==33),
              records.allSatisfy({ ($0.tdcWord != 0)==sender }) else { throw Self.invalid }
        self.records=records
        source=Endpoint(entry:entry,card:sender ? "A":"B",id:"0x"+String(entry,radix:16),
                        input:trigger?.input ?? 2,rising:trigger?.rising ?? true,key:trigger?.key,tail:[0,0,0])
        marker=api | (UInt64(steps?.marker ?? 0x5160f102)<<32)
        // A routed step must always check the plateaus on A and quiet inputs on B.
        guard InputDepth(marker:marker)==nil,InputDepth(local:marker)==nil,
              InputOrigin(jointWord:marker)==nil else {throw Self.invalid}
        retained=Array(repeating:Data(),count:records.count)
        for i in records.indices { retained[i].reserveCapacity(FullAnalogRecord.bytes) }
    }

    init(burst entry:UInt64,card:String,api:UInt64,trigger:FullTriggerChoice,records:[FullAnalogRecord]) throws {
        guard entry>0,["A","B"].contains(card),api>=0x516000b4,api<=UInt64(PXIeStampAPI),
              api>=0x516000e3 || trigger == .standard(card),
              let depth=InputDepth(rawValue:records.count),
              let layout=BurstLayout(depth,version:Int(api)-0x51600000+5),records.allSatisfy({
                  $0.tdcWord != 0 && $0.depth==depth && $0.origin == .standard
              }) else {throw Self.invalid}
        self.records=records
        source=Endpoint(entry:entry,card:card,id:"0x"+String(entry,radix:16),
                        input:trigger.input,rising:trigger.rising,key:trigger.key,tail:[0,0,0])
        marker=api | (UInt64(layout.marker)<<32)
        retained=Array(repeating:Data(),count:records.count)
        for i in records.indices { retained[i].reserveCapacity(FullAnalogRecord.bytes) }
    }

    init(centered entry:UInt64,card:String,api:UInt64,choice:SenseChoice,wait:InputWait = .once,
         records:[FullAnalogRecord],previous:UInt64=0,initial:UInt64=0) throws {
        let (input,rising,key)=(choice.input,choice.rising,choice.key)
        guard !wait.canWait,wait.holdoff.matches(records.map(\.reference),deadline:wait.deadline),
              InputWait(wait.number,holdoff:wait.holdoff,series:wait.series,deadline:wait.deadline,version:Int(truncatingIfNeeded:api&0xffff_ffff)-0x51600000+5)==wait,
              entry>0,["A","B"].contains(card),let depth=InputDepth(rawValue:records.count),depth.available(api),wait.supports(depth,version:Int(truncatingIfNeeded:api&0xffff_ffff)-0x51600000+5),let origin=records.first?.origin,origin.available(api),
              api>=0x5160006b,api<=UInt64(PXIeStampAPI),
              SenseChoice(key:key,rangeMV:choice.rangeMV,version:Int(api)-0x51600000+5,receiver:true,preset:choice.splitPreset)==choice,
              records.allSatisfy({ $0.tdcWord != 0 && $0.depth==depth && $0.origin==origin }) else {throw Self.invalid}
        var tail:[UInt64]=[0,0,0]
        if wait.repeated {
            guard [0,UInt64(depth.rawValue)].contains(initial),previous>PXIeCrossPreTicks,previous<1<<61,previous<records[0].start,
                  records[0].start-previous>=UInt64(max(origin.trail,PXIeCrossPostTicks)) else {throw Self.invalid}
            tail=[Self.packed(wait.number,key),previous,0x3c076 | initial<<32]
        } else if initial != 0 || previous != 0 {throw Self.invalid}
        self.records=records
        source=Endpoint(entry:entry,card:card,id:"0x"+String(entry,radix:16),
                        input:input,rising:rising,key:key,tail:tail)
        marker=api | (UInt64(wait.tag(origin.marker(depth.success)))<<32)
        retained=Array(repeating:Data(),count:records.count)
        for i in records.indices { retained[i].reserveCapacity(FullAnalogRecord.bytes) }
    }

    init(manual entry:UInt64,card:String,api:UInt64,records:[FullAnalogRecord],tail:[UInt64]=[0,0,0],key:UInt64=0) throws {
        guard entry>0,["A","B"].contains(card),api>=0x5160006f,api<=UInt64(PXIeStampAPI),
              let depth=InputDepth(rawValue:records.count),let format=depth.localMarker,
              depth.localAllowed(Int(api)-0x51600000+5),
              records.allSatisfy({$0.tdcWord==0 && $0.depth==depth && $0.origin == .standard}),
              tail.count==3,depth == .two || tail==[0,0,0],
              tail==[0,0,0] || (api>=0x51600080 && (2...4).contains(tail[0]&0xffff_ffff) &&
                  tail[0]>>32>0 && tail[1]>PXIeCrossPreTicks && tail[1]<records[0].start &&
                  records[0].start-tail[1]>=UInt64(PXIeCrossPostTicks) &&
                  tail[2]&0xffff_ffff==0x3c076 && [0,2].contains(tail[2]>>32)) else {throw Self.invalid}
        self.records=records
        source=Endpoint(entry:entry,card:card,id:"0x"+String(entry,radix:16),
                        input:2,rising:false,key:nil,tail:tail)
        let layout=FullReadLayout(api:api,depth:depth,key:key)
        if layout != .regular {
            guard tail[0]==0 || tail[0]>>32==key else {throw Self.invalid}
            for r in records { _=try r.plan(layout.readsPerSlot-1,layout:layout) }
        }
        marker=api | (UInt64(layout.marker ?? format)<<32)
        retained=Array(repeating:Data(),count:records.count)
        for i in records.indices {retained[i].reserveCapacity(FullAnalogRecord.bytes)}
    }

    /// Both inputs stay at constant offsets. B has no comparator or TDC.
    init(shared entry:UInt64,sender:Bool,api:UInt64,choice:SenseChoice,holdoff:InputHoldoff,deadline:InputDeadline = .standard,records:[FullAnalogRecord]) throws {
        guard entry>0,let depth=InputDepth(rawValue:records.count),
              (0x5160008a...UInt64(PXIeStampAPI)).contains(api),
              depth.permitsSharedInput(version:Int(api)-0x51600000+5),
              choice.splitPreset==nil || api>=UInt64(PXIeJointSweepAPI),
              SenseChoice(key:choice.key,rangeMV:choice.rangeMV,version:Int(api)-0x51600000+5,receiver:true,preset:choice.splitPreset)==choice,
              let origin=records.first?.origin,origin.sharedAvailable(api),
              holdoff.sharedAvailable(Int(api)-0x51600000+5),
              deadline.sharedAvailable(Int(api)-0x51600000+5),
              holdoff.fits(depth,deadline:deadline,version:Int(api)-0x51600000+5),
              sender ? holdoff.matches(records.map(\.reference),deadline:deadline):
                zip(records,records.dropFirst()).allSatisfy({holdoff.acceptsReceiver($0.reference,$1.reference)}),
              records.allSatisfy({ ($0.tdcWord != 0)==sender && $0.origin==origin && $0.depth==depth }) else { throw Self.invalid }
        self.records=records
        source=Endpoint(entry:entry,card:sender ? "A":"B",id:"0x"+String(entry,radix:16),
                        input:sender ? choice.input:2,rising:!sender || choice.rising,key:sender ? choice.key:nil,tail:[0,0,0])
        marker=origin.jointWord(api,closed:true,holdoff:holdoff,depth:depth,deadline:deadline)
        retained=Array(repeating:Data(),count:records.count)
        for i in records.indices {retained[i].reserveCapacity(FullAnalogRecord.bytes)}
    }

    private var centered:Bool {
        (buffer && !fleetBlocks) || InputDepth(marker:marker) != nil || InputDepth(local:marker) != nil || InputOrigin(jointWord:marker) != nil
    }

    static func words(_ bytes: Data, _ offset: Int, _ count: Int) -> [UInt64] {
        bytes.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
            (0..<count).map { UInt64(littleEndian:p.loadUnaligned(fromByteOffset:offset+$0*8,as:UInt64.self)) }
        }
    }
    static func packed(_ a:Int,_ b:Int) -> UInt64 { UInt64(a)|(UInt64(b)<<32) }

    mutating func accept(_ page: Data) throws {
        guard !failed, accepted<totalPages else { throw Self.invalid }
        failed=true
        guard page.count==layout.pageBytes(at:accepted) else { throw Self.invalid }
        // Normalize slices with nonzero startIndex before indexing.
        let data=page.startIndex==0 ? page:Data(page)
        let v=Self.words(data,0,16)
        let seq=accepted+1, index=accepted/pagesPerSlot
        let first,logical:Int
        if segmented {
            let r=records[index]
            let group=PXIeSegmentGroup(UInt64(r.base),UInt32(r.depth.span))
            let pageIndex=UInt32(accepted%pagesPerSlot)
            let range=fleetBlocks ? PXIeJointBlockPageAt(group,pageIndex):PXIeSegmentPageAt(group,pageIndex)
            first=index*readsPerSlot+Int(range.first)
            logical=Int(range.count)
            guard logical>0,Int(range.first)+logical<=readsPerSlot else {throw Self.invalid}
        } else {
            logical=buffer ? 1:13
            first=accepted*logical
        }
        // A page containing one compact wrap candidate still carries
        // two physical records when that window crosses a slot boundary.
        let single:Bool
        if fleetBlocks {
            single=try records[index].plan(first%readsPerSlot,layout:layout).length==PXIeBulkWindowBytes
            guard !single || logical==1 else {throw Self.invalid}
        } else {single=buffer && logical==1 && (!segmented || first%readsPerSlot != 0)}
        let limit=single ? 1:16
        let frame=single ? data.count-128:Self.frame
        guard v[0]==marker, v[1]==source.entry,v[2]==seq,(UInt64(logical)...UInt64(limit)).contains(v[3]),
              v[4]==first+logical, v[5]==UInt64(transfers)+v[3], v[9]==(seq==totalPages ? 1:0),
              v[10]==source.input,v[11]==(source.rising ? 1:0),
              v[12]==(source.key ?? 0),Array(v[13...])==(fleetBlocks ? [0,0,UInt64(PXIeJointBlocksTag)]:source.tail)
        else { throw Self.invalid }
        var n=0
        for j in 0..<logical {
            let number=first+j, local=number%readsPerSlot
            let plan=try records[index].plan(local,layout:layout)
            var assembled=Data()
            for (part,read) in plan.reads.enumerated() {
                guard n<Int(v[3]) else { throw Self.invalid }
                let pos=128+frame*n
                let f=Self.words(data,pos,40)
                guard f[0]==marker,f[1]==source.entry,f[2]==Self.packed(seq,number),
                      f[3]==Self.packed(part,plan.reads.count),f[4]==plan.logical,
                      f[5]==Self.packed(read.seek,plan.length),f[6]==Self.packed(plan.skip,plan.keep),
                      f[7]==Self.packed(index,transfers) else { throw Self.invalid }
                let start=pos+320,end=start+plan.length
                guard end<=pos+frame,data[end..<(pos+frame)].allSatisfy({$0==0}) else { throw Self.invalid }
                let wave=try DMAWave(archive:data[start..<end],card:source.card,id:source.id,
                    link:Array(f[8..<24]),details:Array(f[24..<40]),record:index+1,
                    stream:local>0,routedSeek:read.seek,depth:local>0,records:records.count,
                    bulkWindow:buffer && (plan.length==PXIeBulkWindowBytes || plan.length==PXIePairBufferWindow),
                    pairWindow:layout == .pair && local>0,jointWindow:local>0 && marker>>32 == UInt64(PXIeJointBurstMarker) &&
                        marker&0xffff_ffff >= UInt64(PXIeJointSeekAPI),fleetWindow:local>0 && fleetSeek)
                if wave.deferredSeek == true { waitedSeeks+=1 }
                guard wave.payloadQualified,wave.slotOffsetBytes==read.seek,
                      wave.slotStartBytes==index*records[index].depth.span,wave.transferLimit==plan.length
                else { throw Self.invalid }
                if plan.reads.count==2 {
                    let origin=plan.logical+assembled.count-read.skip
                    redundancy.append((origin,data.subdata(in:start..<end)))
                }
                assembled.append(data[(start+read.skip)..<(start+read.skip+read.keep)])
                maxUS=max(maxUS,wave.dma.busMasterWindowUS)
                totalUS+=wave.dma.busMasterWindowUS
                transfers+=1
                n+=1
            }
            guard assembled.count==plan.length else { throw Self.invalid }
            if plan.reads.count==2 { splits+=1 }
            try consume(assembled,plan,index,local)
        }
        guard n==v[3], total==v[6], maxUS==v[7], totalUS==v[8],
              data[(128+n*frame)...].allSatisfy({$0==0}) else { throw Self.invalid }
        accepted=seq
        hasher.update(data:data)
        failed=false
    }


    private mutating func consume(_ bytes: Data, _ plan: FullAnalogRecord.Plan, _ slot: Int, _ local: Int) throws {
        let record=records[slot]
        if local==0 {
            guard reference.isEmpty, prior.isEmpty, retained[slot].isEmpty else { throw Self.invalid }
            reference=bytes
            return
        }
        guard plan.logical+plan.skip==record.first*8+retained[slot].count else { throw Self.invalid }
        if local>1 {
            let last=try record.plan(local-1,layout:layout)
            let overlap=last.logical+last.length-plan.logical
            guard overlap>0, overlap<bytes.count,bytes.prefix(overlap)==prior.suffix(overlap) else {
                throw ScopeError("Adjacent full-rate windows have different samples in their overlap.")
            }
            seams+=1
        }
        retained[slot].append(bytes[plan.skip..<plan.skip+plan.keep])
        prior=bytes
        if local==readsPerSlot-1 {
            // A reference window may straddle two DMA windows. Compare the
            // entire witness against the assembled, de-duplicated payload.
            let offset=record.anchor-record.first*8
            guard retained[slot].count==FullAnalogRecord.bytes, anchors==slot, redundancy.count<=6,
                  offset>=0,offset<=FullAnalogRecord.bytes-PXIeWaveBytes,reference.count==PXIeWaveBytes,
                  retained[slot][offset..<offset+PXIeWaveBytes]==reference
            else { throw Self.invalid }
            anchors+=1
            // Check discarded split bytes wherever another transfer retained
            // the same sample. This is independent of the driver's seam check.
            for (logical,data) in redundancy {
                let at=logical-record.first*8
                let start=max(0,at), end=min(FullAnalogRecord.bytes,at+data.count)
                guard end>start, retained[slot][start..<end]==data[(start-at)..<(end-at)]
                else { throw Self.invalid }
            }
            // A centered external receiver has no injected step. Its
            // 10-bit alignment is checked on each physical waveform above.
            if !centered { steps.append(try Self.shape(retained[slot],source.input,source.rising,periodicInput)) }
            reference=Data()
            prior=Data()
            redundancy.removeAll()
        }
    }

    // Full-rate adjacent lane pairs differ from divided-rate interleaving.
    private static func shape(_ data:Data, _ input:Int, _ rising:Bool,_ periodic:Int?) throws -> [Int] {
        let count=4096, groups=FullAnalogRecord.groups
        var a=[Int](repeating:0,count:4),b=a
        try data.withUnsafeBytes { (buffer:UnsafeRawBufferPointer) in
            for k in 0..<groups {
                let word=UInt64(littleEndian:buffer.loadUnaligned(fromByteOffset:k*8,as:UInt64.self))
                guard word & 0x003f003f003f003f == 0 else { throw invalid }
                for i in 0..<4 {
                    let value=Int(Int16(truncatingIfNeeded:word>>(16*i))>>6)
                    guard value > -512, value < 511 else { throw invalid }
                    if k<count { a[i]+=value }
                    let at=periodic==i/2 ? Int(PXIePulseSpacingGroups):groups-count
                    if k>=at && k<at+count { b[i]+=value }
                }
            }
        }
        let direction=rising ? 1 : -1
        let delta=(0..<4).map { b[$0]-a[$0] }
        for i in 0..<4 {
            // Channel 2 denotes the passive backplane receiver. Every
            // one of its four columns must pass the quiet-channel test.
            if i/2==input {
                guard a[i]*direction<0, b[i]*direction>0, (64*count...576*count).contains(delta[i]*direction),
                      abs(delta[i]-delta[i^1])<=32*count else { throw invalid }
            } else if abs(delta[i])>12*count { throw invalid }
        }
        return delta
    }

    struct Summary: Codable, Equatable {
        let pages, physicalReads, splitWindows, seams, anchors, retainedBytes, longestMasterUS, totalMasterUS: Int
        let deltas: [[Int]]
        let dataSHA256: [String]
        let bodySHA256: String
        var triggerChoice:Int?=nil
        var waitedSeeks:Int?=nil
    }

    func result() throws -> (Summary,[Data]) {
        let n=records.count
        guard !failed, accepted==totalPages, anchors==n, seams==n*(readsPerSlot-2),
              total==n*FullAnalogRecord.bytes, splits<=(buffer && !segmented ? 0:3*n), transfers==n*readsPerSlot+splits,
              steps.count==(centered ? 0:n) else { throw Self.invalid }
        let digest=hasher.finalize().map { String(format:"%02x",$0) }.joined()
        return (Summary(pages:accepted,physicalReads:transfers,splitWindows:splits,seams:seams,anchors:anchors,
                        retainedBytes:total,longestMasterUS:maxUS,totalMasterUS:totalUS,deltas:steps,
                        dataSHA256:retained.map(CalibrationReport.digest),bodySHA256:digest,triggerChoice:source.key,
                        waitedSeeks:waitedSeeks>0 ? waitedSeeks:nil),retained)
    }
}


/// Validate the *entire* registry publication. A partial page, a fault or
/// mixed edge experiment never enables the following digitizer.
enum FullAnalogTrial {
    static func command(_ card:String,round:Int=1) -> String {
        "full-edge-"+card.lowercased()+(round==1 ? "-once":"-round-"+String(round))
    }
    static func commandRound(_ key:String,_ card:String) -> Int? {
        (1...PXIeFullPasses).first { command(card,round:$0)==key }
    }
    static func last(_ card:[String:Int]) -> UInt64? {
        guard let lo=card["FastLastLo"], let hi=card["FastLastHi"],
              let a=UInt32(exactly:lo), let b=UInt32(exactly:hi) else { return nil }
        let value=UInt64(a) | UInt64(b)<<32
        return value>0 && value<1<<61 ? value:nil
    }
    static func fields(_ index:Int,transfers:Int,choice:FullTriggerChoice?=nil,
                       round:Int,last:UInt64) -> [String:Int] {
        let trigger=choice ?? .standard(index==0 ? "A":"B")
        return ["FastRound":round,"FastLastLo":Int(last&0xffffffff),"FastLastHi":Int(last>>32),
         "FastPhase":4,"FastFailure":0,"FastReadFailure":0,"FastStage":10,"FastControl":0,
         "FastChoice":trigger.key,"FastInput":trigger.input,"FastRising":trigger.rising ? 1:0,"FastRestored":1,"FastRetained":0,
         "FastEventFailure":0,"FastEventBytes":80,"FastTags":188,"FastPages":106,
         "FastFrames":1378,"FastTransfers":transfers,"FastReady":1]
    }
    static func count(_ pair:[[String:Int]]) -> Int? {
        guard pair.count==2 else { return nil }
        var completed=[0,0]
        for (i,card) in pair.enumerated() {
            let actual=card.filter { $0.key.hasPrefix("Fast") }
            if actual.isEmpty { continue }
            guard let n=actual["FastTransfers"], (1378...1384).contains(n),
                  let k=actual["FastRound"],(1...PXIeFullPasses).contains(k),let end=last(actual),
                  let key=actual["FastChoice"],let choice=FullTriggerChoice(key:key),
                  choice.allowed(rangeMV:card["AnalogRangeMV"] ?? 1000),
                  actual==fields(i,transfers:n,choice:choice,round:k,last:end) else { return nil }
            completed[i]=k
        }
        // A always starts a pair. Before another A, B must have committed.
        guard (0...1).contains(completed[0]-completed[1]) else { return nil }
        return completed[0]+completed[1]
    }
    static func next(_ pair:[[String:Int]]) -> String? {
        guard let n=count(pair),n<2*PXIeFullPasses else { return nil }
        let clean=pair.map { $0.filter { !$0.key.hasPrefix("Fast") } }
        guard let (kind,card)=AnalogTest.next(clean),kind == .edge, card=="A",
              !clean.contains(where: { $0.keys.contains(where: { $0.hasPrefix("Edge") || $0.hasPrefix("Sense") || $0.hasPrefix("Input") }) })
        else { return nil }
        return n%2==0 ? "A":"B"
    }
    static func nextRound(_ pair:[[String:Int]],card:String) -> Int? {
        guard next(pair)==card,let n=count(pair) else { return nil }
        return n/2+1
    }
}


/// Nominal 400 ps per sample in the full-rate candidate pair layout.
/// A window of N sample intervals always includes both endpoints.
enum FullRateSpan:Int,CaseIterable,Sendable {
    case ns4=4, ns10=10, ns20=20, ns40=40, ns100=100, ns500=500
    var intervals:Int {rawValue*5/2}
    var samples:Int {intervals+1}

    // Keep the full duration and the reference visible when a page edge
    // is closer than half the requested span (e.g. 50% pretrigger).
    func window(reference:Int,count:Int) -> Range<Int>? {
        guard count>=samples,reference>=0,reference<count else {return nil}
        let first=max(0,min(count-samples,reference-intervals/2))
        return first..<(first+samples)
    }
}

/// All data comes from signed, checked DMA pages. A plot is provisional until
/// the separate driver commit, file re-read and binding checks have succeeded.
/// Reading the monitor can never advance an acquisition.
final class FullReadMonitor: @unchecked Sendable {
    struct Envelope: Equatable, Sendable {
        struct Bin: Equatable, Sendable {
            let low,high: SIMD4<Int16>
        }
        static let resolution = 256
        let firstGroup, count: Int
        let bins: [Bin]

        // Positions in the immutable retained record. Keep the actual bin
        // edges so non-integral spans align the reference with the raw data.
        func start(_ i: Int) -> Int { firstGroup + i*count/Self.resolution }

        fileprivate init(_ raw: UnsafeRawBufferPointer, _ range: Range<Int>) {
            firstGroup = range.lowerBound
            count = range.count
            var output: [Bin] = []
            output.reserveCapacity(Self.resolution)
            for i in 0..<Self.resolution {
                let a = firstGroup + i*count/Self.resolution
                let b = firstGroup + (i+1)*count/Self.resolution
                var low = SIMD4<Int16>(repeating:.max)
                var high = SIMD4<Int16>(repeating:.min)
                for index in a..<b {
                    // PXIe DMA and the Apple Silicon host are little endian.
                    let word = raw.loadUnaligned(fromByteOffset:index*8, as:SIMD4<Int16>.self)
                    low = pointwiseMin(low,word)
                    high = pointwiseMax(high,word)
                }
                output.append(Bin(low:low &>> 6,high:high &>> 6))
            }
            bins = output
        }
    }

    struct Plot: Equatable, Sendable {
        let number, referenceGroup: Int
        let record, detail: Envelope
        // One immutable, unbinned view, independent of both envelopes.
        // Keep the order provisional, as in the full-record decoder.
        static let span=FullRateSpan.ns20
        let samples:[SIMD2<Int16>]

        fileprivate init(_ raw:UnsafeRawBufferPointer,number:Int,referenceGroup:Int) {
            self.number=number
            self.referenceGroup=referenceGroup
            record=Envelope(raw,0..<FullAnalogRecord.groups)
            let half=PXIeRecordPoints/2
            detail=Envelope(raw,(referenceGroup-half)..<(referenceGroup+half))
            let start=referenceGroup*2-Self.span.intervals/2
            samples=(start..<(start+Self.span.samples)).map { i in
                let index=i%2
                let group=raw.loadUnaligned(fromByteOffset:(i/2)*8,as:SIMD4<Int16>.self)
                return SIMD2(group[index],group[index+2]) &>> 6
            }
        }
    }

    struct Snapshot: Equatable, Sendable {
        let card: String
        let pages, totalPages, records: Int
        let plot: Plot?
    }

    let card: String
    let entry: UInt64
    let depth: InputDepth
    let totalPages:Int
    private let lock = NSLock()
    private var page = 0
    private var last: Plot?
    private var failed = false

    init?(card: String, entry: UInt64, depth: InputDepth, layout:FullReadLayout = .regular) {
        guard entry>0,card=="A" || card=="B",layout.allows(depth) else { return nil }
        totalPages=layout.pages(depth)
        self.card=card
        self.entry=entry
        self.depth=depth
    }

    func snapshot() -> Snapshot? {
        lock.lock()
        defer { lock.unlock() }
        guard !failed else { return nil }
        return Snapshot(card:card,pages:page,totalPages:totalPages,records:depth.rawValue,plot:last)
    }

    func invalidate() {
        lock.lock()
        failed=true
        last=nil
        lock.unlock()
    }

    fileprivate func publish(page next: Int, plot: Plot?) {
        lock.lock()
        defer { lock.unlock() }
        guard !failed, next==page+1, next<=totalPages else {
            failed=true
            last=nil
            return
        }
        page=next
        if let plot { last=plot }
    }
}

extension FullAnalogAudit {
    /// Called after accept and the write of that exact page to the temporary
    /// file. Capture and validation are independent of preview availability.
    func preview(_ monitor: FullReadMonitor) {
        guard !failed, source.card==monitor.card, source.entry==monitor.entry,
              records.count==monitor.depth.rawValue, totalPages==monitor.totalPages,
              accepted>0, accepted<=totalPages else {
            monitor.invalidate()
            return
        }
        let pagesPerRecord=totalPages/records.count
        let completed=accepted/pagesPerRecord
        guard anchors==completed else { monitor.invalidate(); return }
        guard accepted%pagesPerRecord==0 else {
            monitor.publish(page:accepted,plot:nil)
            return
        }
        let index=completed-1
        let center=records[index].origin.before
        let half=PXIeRecordPoints/2
        guard retained[index].count==FullAnalogRecord.bytes,
              FullReadMonitor.Plot.span.samples<=half*2,
              center>=half, center<=FullAnalogRecord.groups-half else {
            monitor.invalidate()
            return
        }
        let plot=retained[index].withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            FullReadMonitor.Plot(raw,number:completed,referenceGroup:center)
        }
        monitor.publish(page:accepted,plot:plot)
    }
}
