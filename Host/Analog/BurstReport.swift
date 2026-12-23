import Foundation

/// All comparator references must come from a single arm, while the
/// external ports are disconnected. Unlike a centered acquisition, every
/// observed step moves an input DAC. Never label its raw lanes as BNC volts.
struct BurstSource:FullCaptureSource {
    var provenance:FullRecordProvenance {FullRecordProvenance(source,[table],bindings)}
    static var fileMarker:String {"SD200B01"}
    static let invalid=ScopeError("Invalid multi-record comparator self-test evidence.")
    let source:String
    let table:CalibrationReport
    let front:AnalogReport
    let trim:TomicTrimReport
    let bindings:[String]
    let receipt:[UInt64]
    var card:String {table.card}
    var trigger:FullTriggerChoice {
        guard receipt.count>=3,let t=Self.choice(key:Int(receipt[2]&0xffff_ffff),card:card,version:table.version)
        else {return .standard(card)}
        return t
    }

    static func choice(key:Int,card:String,version:Int) -> FullTriggerChoice? {
        guard ["A","B"].contains(card),version>=185,let edge=FullTriggerChoice(key:key),
              version>=232 || edge == .standard(card) else {return nil}
        return edge
    }

    static func localPreset(_ row:[String:Int])->TomicFrontPreset? {
        guard let version=row["ProbeVersion"],version>=185,
              let preset=TomicFrontPreset(snapshot:row),!preset.split,
              version>=254 || preset.field==1000 else {return nil}
        return preset
    }

    func edgePreview(_ retained:Data) -> FullEdgeReadout? {
        FullEdgeReadout(retained,table:table,front:front,trigger:trigger)
    }

    /// Recompute the exact serial budget from the two independently
    /// calibrated rows, including any no-op capacitor and midpoint writes.
    fileprivate static func verifyPaths(_ v:[UInt64],_ p:TomicProfile,_ layout:BurstLayout,widePilot:Bool) throws -> UInt64 {
        func pack(_ x:Int,_ y:Int)->UInt64 { FullAnalogAudit.packed(x,y) }
        func pair(_ x:Int,_ y:Int)->Int { x | (y<<16) }
        guard v.count>=16,let t=choice(key:Int(v[2]&0xffff_ffff),card:p.card,version:p.version),
              !p.split,p.version>=254 || p.testPresetField==1000,t.allowed(rangeMV:p.testRangeMV),
              !widePilot || layout.depth == .four,
              let edge=widePilot ? p.pilotTrigger(t):p.fullTrigger(t),
              v[2]==pack(t.key,p.testPresetField),edge.status==PXIeTomicOK
        else {throw Self.invalid}
        let mv=p.testRangeMV,scale=Double(mv)/1000
        let bucket=mv>=20000 ? 2:mv>=2000 ? 1:0
        var centers=[Int](),caps=[Int](),active=[Int]()
        let moves=5*layout.extra
        var arm=45,count=78+3*moves,wait=602500+30000*moves
        for input in 0...1 {
            let path=p.disconnected(input:input,rising:t.rising)
            guard let cap=path.compensation(p),cap.keyMV==[50,2000,20000][bucket],
                  cap.offset==692+4*bucket+12*input else {throw Self.invalid}
            let center=path.plan(p)
            let up=p.disconnected(input:input,offsetV: -p.excursionV,rising:t.rising).plan(p)
            let down=p.disconnected(input:input,offsetV:p.excursionV,rising:t.rising).plan(p)
            guard [center,up,down].allSatisfy({$0.status==PXIeTomicOK && $0.adc==2*input}),
                  down.offsetDAC<center.offsetDAC,center.offsetDAC<up.offsetDAC else {throw Self.invalid}
            let c=Int(cap.code)
            centers.append(Int(center.offsetDAC))
            caps.append(c)
            active.append(pair(Int(down.offsetDAC),Int(up.offsetDAC)))
            for (n,bias) in [center,t.rising ? up:down].enumerated() {
                let shift=bias.offsetDAC != 0x8000
                let extra=(shift ? 1:0)+(c != 0 ? 1:0)
                if n==0 { arm+=2*extra }
                count+=extra
                let delay=(shift ? 30000:0)+(c != 0 ? 10000:0)
                wait+=Int(pxieTomicTransitionUS(UInt32(mv),UInt32(delay)))
            }
        }
        let fractions=widePilot ? [0.042,0.004,-0.057]:mv==2000 ? [0.0275,-0.025,-0.075] :
                      mv==5000 ? [0.05,-0.0125,-0.075] : [0.0625,-0.025,-0.0875]
        let back=try fractions.map { fraction -> Int in
            let request=scale*(t.rising ? -fraction:fraction)
            let s=p.disconnected(input:t.input,offsetV:request,rising:t.rising).plan(p)
            guard s.status==PXIeTomicOK,s.adc==t.input*2,s.bandMHz==p.testBandMHz,
                  abs(s.actualOffset-request)<=0.001*scale,
                  (8192...57344).contains(s.offsetDAC) else {throw Self.invalid}
            return Int(s.offsetDAC)
        }
        let signedMV=p.version>=254 ? Int(UInt8(truncatingIfNeeded:t.levelMV)):0
        let ratioAndLevel=1 | (signedMV<<8)
        let row=active[t.input]
        let order=t.rising ? [row>>16]+back+[row&65535]:[row&65535]+back+[row>>16]
        if widePilot || mv==2000 || mv==5000 {
            let bound=widePilot ? [332,152,244,272]:mv==2000 ? [390,210,200,200]:[300,250,250,200]
            let distance=abs(order[0]-order[4])
            for j in 0..<4 where abs(order[j]-order[j+1])*1000>bound[j]*(distance+1)+1000 {
                throw Self.invalid
            }
        }
        guard zip(order,order.dropFirst()).allSatisfy({ t.rising ? $0.0>$0.1:$0.0<$0.1 }),
              edge.offsetDAC==centers[t.input],
              v[3]==pack(pair(Int(edge.lowDAC),Int(edge.highDAC)),pair(caps[0],caps[1])),
              v[4]==pack(2*count+27+moves,count),v[5]&0xffff_ffff==wait,v[12]==pack(arm,layout.count+2),
              v[14]==pack(active[0],active[1]),v[15]==pack(pair(back[0],back[1]),pair(back[2],ratioAndLevel)) else {throw Self.invalid}
        return pack(centers[0],centers[1])
    }

    func audit(replay:Bool) throws -> FullAnalogAudit {
        let v=receipt
        guard source=="directDMA",table.version>=185,["A","B"].contains(card),
              bindings.count==2,Set(bindings).count==2,
              bindings.allSatisfy({x in
                  guard let n=UInt64(x.dropFirst(2),radix:16),n>0 else {return false}
                  return x=="0x"+String(n,radix:16)
              }), let preset=front.preset,!preset.split,front.test == .front,
              let p=TomicProfile(table,card:card,registryID:table.registryID,
                                 use:replay ? .fastArchive(fixture:false):.live)?.qualified(preset),
              trim.verified(against:p),front.verified(against:p),let first=v.first,
              let layout=BurstLayout(word:first),v.count==layout.words,
              v[0]==p.api | (UInt64(layout.marker)<<32),v[1]>0,v[1]==front.meta[1],
              "0x"+String(v[1],radix:16)==table.registryID else { throw Self.invalid }
        let records=try Self.decodeSteps(v,profile:p,depth:layout.depth,localSteps:table.version>=240).records
        return try FullAnalogAudit(burst:v[1],card:card,api:p.api,trigger:trigger,records:records)
    }

    // Shared and local A use the same four analog steps and ADC path.
    // Each container verifies its own binding, front end and trigger role.
    static func decodeSteps(_ v:[UInt64],profile p:TomicProfile,depth:InputDepth = .four,
                            localSteps:Bool=false,jointPrevious:UInt64=0,widePilot:Bool=false) throws -> (records:[FullAnalogRecord],events:DMAEvents) {
        guard let layout=BurstLayout(depth,version:p.version),v.count==layout.words,let tdc=p.tdc,tdc.lowerBound>=60,
              tdc.upperBound<=200,tdc.lowerBound<tdc.upperBound else {throw invalid}
        let resumed=jointPrevious != 0
        guard !resumed || (p.api>=UInt64(PXIeJointRearmAPI) && depth == .four && p.card=="A" &&
            localSteps && jointPrevious<=JointSeriesPass.mask) else {throw invalid}
        _=try BurstReport.decode(Array(v.prefix(16)),profile:p,transfers:depth.frames,resumedJoint:resumed,widePilot:widePilot)
        func lo(_ n:Int)->Int {Int(v[n]&0xffff_ffff)}
        func hi(_ n:Int)->Int {Int(v[n]>>32)}
        let points=layout.points,base=layout.timing,n=layout.count
        guard v[16]==(try Self.verifyPaths(v,p,layout,widePilot:widePilot)),hi(13)==lo(24+2*(points-1)),
              lo(17)==65535,hi(17)==65535,lo(18)==0x10df,hi(18)==0x11df,
              v[19]==0x10df,v[20]==0,lo(21)>=4+2*hi(4),lo(21)<=lo(6),hi(21)==4,
              lo(22)==n,hi(22)==n,lo(23)==10,hi(23)==15 else {throw Self.invalid}
        let timing=try DMAEvents(card:p.card,id:p.registryID,link:Array(v[base..<(base+16)]),
                                 details:Array(v[(base+16)..<(base+32)]),trace:Array(v[(base+32)...]),
                                 previousReference:jointPrevious,analog:true,depth:depth,internalBurst:true,
                                 localSteps:localSteps,jointRepeat:resumed)
        let window=timing.hostWindowUS
        guard timing.verified,timing.deferred==true,timing.statusAtCompletion==0xc03,
              timing.observedBytes==40*n,timing.changedWords==5*n,timing.tagMask==0xbc,
              timing.segments.count==n,window.count==2,window[1]>window[0],
              window[1]-window[0]>=UInt64(hi(13)),window[1]-window[0]<=UInt64(timing.dma.elapsedUS),
              timing.dma.elapsedUS<=hi(5),
              (1..<50000).contains(timing.dma.busMasterWindowUS),
              UInt64(timing.dma.busMasterWindowUS)<=window[1]-window[0] else {throw Self.invalid}
        var records=[FullAnalogRecord]()
        for segment in timing.segments {
            let prior=records.last?.reference
            let r=try FullAnalogRecord(segment,after:prior,tdc:tdc,depth:depth,steps:true)
            if let prior,r.reference-prior<15000000 {throw Self.invalid}
            records.append(r)
        }
        guard records[n-1].reference-records[0].start+UInt64(PXIeCrossPostTicks)<=UInt64(hi(13))*200+512
        else {throw Self.invalid}
        var previous=0,previousRaw=0,previousDone=0
        for i in 0..<points {
            let idx=24+2*i,us=lo(idx),raw=hi(idx)
            let done=i<3 ? 0:1+(i-3)/6,last=i==points-1
            let gap=i==0 ? 0:(i==1 || i%6==4 ? 2000:30000)
            guard us>=previous+gap,us<layout.armLimit,hi(idx+1)==0xc03,
                  lo(idx+1)==((done<<16)|(last ? 10:5)) else {throw Self.invalid}
            if last {
                guard raw==0 else {throw Self.invalid}
            } else {
                let r=records[done]
                guard raw>=64,raw%8==0,raw<64*PXIeBurstMaxTicks,
                      UInt64(raw)<=(r.reference-r.start)*64,previousDone != done || raw>previousRaw
                else {throw Self.invalid}
            }
            previous=us
            previousRaw=raw
            previousDone=done
        }
        return (records,timing)
    }
}

typealias BurstFile=FullCaptureFile<BurstSource>

/// Compact immutable receipt for the post-commit read-only selector.
/// A publication alone never substitutes for the event and waveform checks.
struct BurstReport:Codable,Equatable {
    static let command="burst-disconnected"
    static let cache="burst-cache"

    // A segment count is accepted only after an explicit edge. Keep
    // the original four-edge forms byte-for-byte compatible.
    static func arguments(_ args:[String],version:Int) throws -> (FullTriggerChoice?,InputDepth) {
        if args.isEmpty { return (nil,.four) }
        guard version>=232,args.count==3 || (args.count==4 && version>=239),
              let trigger=FullTriggerChoice(arguments:Array(args.prefix(3))) else {throw BurstSource.invalid}
        if args.count==3 {return (trigger,.four)}
        guard let depth=InputDepth.allCases.first(where:{args[3]==String($0.rawValue)+"r"}),
              BurstLayout(depth,version:version) != nil else {throw BurstSource.invalid}
        return (trigger,depth)
    }
    let card,registryID,tableSHA256:String
    let words:[UInt64]
    let fields:[String:Int]

    static func publication(_ card:String,polls:Int,us:Int,transfers:Int,trigger:FullTriggerChoice?=nil,depth:InputDepth = .four,rangeMV:Int=1000)->[String:Int] {
        ["InputStimulus":1,"InputReady":1,"InputPhase":4,"InputFailure":0,"InputReadFailure":0,
         "InputControl":0,"InputStage":10,"InputKey":(trigger ?? .standard(card)).key,
         "InputRangeMV":rangeMV,"InputTarget":depth.rawValue,"InputRecords":depth.rawValue,"InputPolls":polls,"InputObservedUS":us,
         "InputEventBytes":40*depth.rawValue,"InputMaster":1,"InputRestored":1,"InputRetained":0,
         "InputPages":depth.pages,"InputFrames":depth.frames,"InputTransfers":transfers]
    }

    static func decode(_ v:[UInt64],profile p:TomicProfile,transfers:Int,resumedJoint:Bool=false,widePilot:Bool=false) throws -> Self {
        func lo(_ n:Int)->Int {Int(v[n]&0xffff_ffff)}
        func hi(_ n:Int)->Int {Int(v[n]>>32)}
        guard v.count==16,let layout=BurstLayout(word:v[0]),p.version>=185,["A","B"].contains(p.card),
              v[0]==p.api | (UInt64(layout.marker)<<32),v[1]>0,
              p.registryID=="0x"+String(v[1],radix:16),layout.depth.transfers.contains(transfers)
        else {throw BurstSource.invalid}
        _=try BurstSource.verifyPaths(v,p,layout,widePilot:widePilot)
        guard hi(5)>=lo(5)+8000,hi(5)<=layout.totalLimit,lo(6)<=PXIeStreamMaxReads,
              lo(6)>=4+2*hi(4),(lo(4)...PXIeStreamMaxWrites).contains(hi(6)),lo(7)==0x7fff,hi(7)==0xc03,
              layout.accepts(observations:lo(8),elapsed:hi(13)),hi(8)==(lo(11)==3 ? 0x428:0x420),
              lo(9)==(resumedJoint ? 0x3c076:2),hi(9)==0x3c076,lo(10)==0x46,[0,0x6000f].contains(hi(10)),
              [3,5].contains(lo(11)),hi(11)==1,lo(13)==layout.points,
              hi(13)<hi(5) else {throw BurstSource.invalid}
        return Self(card:p.card,registryID:p.registryID,tableSHA256:p.sha256,words:v,
                    fields:publication(p.card,polls:lo(8),us:hi(13),transfers:transfers,trigger:FullTriggerChoice(key:lo(2)),depth:layout.depth,rangeMV:p.testRangeMV))
    }

    func verified(profile:TomicProfile,row:[String:Int])->Bool {
        guard row.filter({$0.key.hasPrefix("Input") || $0.key.hasPrefix("Manual")})==fields,
              row["ProbeVersion"]==profile.version,BurstSource.localPreset(row)?.field==profile.testPresetField,
              let n=fields["InputTransfers"] else {return false}
        return (try? Self.decode(words,profile:profile,transfers:n))==self
    }

    static func count(_ pair:[[String:Int]]) -> Int? {
        guard pair.count==2 else {return nil}
        if !pair.contains(where:{$0["InputStimulus"] != nil}) {return 0}
        var used=0
        for (i,row) in pair.enumerated() {
            guard let preset=BurstSource.localPreset(row) else {return nil}
            let fields=row.filter { $0.key.hasPrefix("Input") || $0.key.hasPrefix("Manual") }
            if fields.isEmpty {continue}
            guard i==used,let version=row["ProbeVersion"],let target=row["InputTarget"],
                  let depth=InputDepth(rawValue:target),let layout=BurstLayout(depth,version:version),
                  let n=row["InputTransfers"],depth.transfers.contains(n),
                  let polls=row["InputPolls"],let us=row["InputObservedUS"],
                  layout.accepts(observations:polls,elapsed:us),let key=fields["InputKey"],
                  let edge=BurstSource.choice(key:key,card:i==0 ? "A":"B",version:version),
                  edge.allowed(rangeMV:preset.rangeMV),
                  fields==publication(i==0 ? "A":"B",polls:polls,us:us,transfers:n,trigger:edge,depth:depth,rangeMV:preset.rangeMV)
            else {return nil}
            used+=1
        }
        var base=pair.map {$0.filter{!$0.key.hasPrefix("Input")}}
        if used==2 {
            for i in base.indices {
                guard [2,3].contains(base[i]["Recheck",default:0]) else {return nil}
                base[i]["Recheck"]=2
            }
        }
        return SenseReport.readyForLocal(base) ? used:nil
    }

    static func next(_ pair:[[String:Int]]) -> String? {
        guard let n=count(pair),n<2,pair.allSatisfy({
            BurstSource.localPreset($0) != nil
        }) else {return nil}
        if n==0 {return SenseReport.readyForLocal(pair) ? "A":nil}
        return "B"
    }
}

struct BurstResult:Codable,Equatable {
    let report:BurstReport
    let recording:FullAnalogAudit.Summary
}

/// Statistics of the retained, calibrated offset step on one comparator.
/// Keep the hardware reference of each record at group zero. In particular,
/// subtract columns within a record before reducing across records.
struct BurstRanges: Encodable, Equatable {
    struct Span: Encodable, Equatable {
        struct Bound: Encodable, Equatable {
            let record: Int
            let value: Double
        }
        let valid: Int
        let missing: [Int]
        let minimum, maximum: Bound?
        let spread: Double?

        init(_ observations: [Double?]) {
            var lo:Bound?, hi:Bound?, gaps=[Int]()
            for (index, value) in observations.enumerated() {
                guard let value, value.isFinite else { gaps.append(index+1); continue }
                let b=Bound(record:index+1, value:value)
                if value < (lo?.value ?? .infinity) { lo=b }
                if value > (hi?.value ?? -.infinity) { hi=b }
            }
            valid=observations.count-gaps.count
            missing=gaps
            if valid >= 2, let lo, let hi {
                minimum=lo
                maximum=hi
                spread=hi.value-lo.value
            } else {
                minimum=nil
                maximum=nil
                spread=nil
            }
        }
    }

    struct Column: Encodable, Equatable {
        let column: Int
        let equivalentMV, residualCodes, thresholdMinusReference, halfStepMinusReference, transitionGroups: Span
    }

    let sourceSHA256, tableSHA256, card: String
    let version, input, levelMV, records, blockGroups: Int
    let rising: Bool
    let calibrated=false, physicalChannelsVerified=false, timebaseVerified=false
    let predictedStepMV: Double
    let columns: [Column]
    let secondMinusFirstThresholdGroups: Span

    struct Pair: Encodable, Equatable {
        let listenerTableSHA256:String
        let fixture:Bool
        let intervals:[PairedAnalogSource.Check.Spacing]
        let maximumIntervalDifferenceTicks:UInt64
        let relativeDelayVerified=false

        init?(_ file:PairedAnalogFile) {
            let boot=file.header.source
            guard boot.sharedBurst, boot.a.table.card=="A", boot.b.table.card=="B",
                  boot.a.table.version==boot.b.table.version, file.checks.recordsA.count==boot.slots,
                  file.checks.recordsB.count==boot.slots else { return nil }
            let rows=file.checks.spacings
            guard rows.count==boot.slots*(boot.slots-1)/2,let maximum=rows.map({ $0.deltaTicks.magnitude }).max(),maximum<=1 else { return nil }
            intervals=rows
            maximumIntervalDifferenceTicks=maximum
            listenerTableSHA256=boot.b.front.tableSHA256
            fixture=boot.source=="fixture"
        }
    }
    let paired:Pair?
    let frontSetting:BurstSetting?

    init?(_ file:BurstFile) {
        var setting:BurstSetting?
        if file.source.table.version>=254 {
            let card=file.source.card,table=file.source.table
            guard let p=TomicProfile(table,card:card,registryID:table.registryID,use:.fastArchive(fixture:false))?
                      .qualified(file.source.front.preset),
                  let verified=BurstSetting(p,file.source.trigger) else {return nil}
            setting=verified
        }
        self.init(edges:file.edges,count:file.records.count,table:file.source.front.tableSHA256,
                  source:file.sourceDigest.map{String(format:"%02x",$0)}.joined(),
                  card:file.source.card,version:file.source.table.version,trigger:file.source.trigger,paired:nil,setting:setting)
    }

    init?(_ file:PairedAnalogFile) {
        guard let receiver=Pair(file),let choice=file.checks.burstTrigger else {return nil}
        let boot=file.header.source.a
        self.init(edges:file.edges,count:file.checks.recordsA.count,table:boot.front.tableSHA256,
                  source:file.fileSHA256,card:"A",version:boot.table.version,trigger:choice,paired:receiver)
    }

    private init?(edges:[FullEdgeReadout?],count:Int,table:String,source:String,
                  card:String,version:Int,trigger:FullTriggerChoice,paired:Pair?,setting:BurstSetting?=nil) {
        let first=2*trigger.input
        guard [4,8,16].contains(count), edges.count==count,
              let scale=edges.compactMap({$0?.scale}).first,
              scale.tableSHA256==table, edges.compactMap({$0}).allSatisfy({
                  $0.scale==scale && $0.lanes.map(\.column)==[first,first+1]
              }) else {return nil}
        sourceSHA256=source
        tableSHA256=scale.tableSHA256
        self.card=card
        self.version=version
        self.paired=paired
        frontSetting=setting
        input=trigger.input
        levelMV=trigger.levelMV
        rising=trigger.rising
        records=count
        blockGroups=FullEdgeReadout.width
        predictedStepMV=scale.predictedMV
        columns=(0..<2).map { index in
            let lanes=edges.map { $0?.lanes[index] }
            return Column(column:first+index,
                equivalentMV:Span(lanes.map { lane in lane.flatMap { scale.equivalentMV(deltaCodes:$0.delta) } }),
                residualCodes:Span(lanes.map { lane in lane.map { $0.delta-scale.predictedCodes } }),
                thresholdMinusReference:Span(lanes.map { $0?.levelGroups }),
                halfStepMinusReference:Span(lanes.map { $0?.halfGroups }),
                transitionGroups:Span(lanes.map { $0?.transitionGroups }))
        }
        secondMinusFirstThresholdGroups=Span(edges.map { reading in
            guard let a=reading?.lanes[0].levelGroups, let b=reading?.lanes[1].levelGroups else { return nil }
            return b-a
        })
    }
}

/// Requested levels that compile to the exact same pair on this channel.
/// The DAC conversion includes the selected bandwidth and the rearm edge.
struct BurstSetting:Encodable,Equatable {
    let rangeMV,bandwidthMHz,lowDAC,highDAC:Int
    let triggerMV,rearmMV:Double
    let equivalentRequestsMV:[Int]

    init?(_ p:TomicProfile,_ t:FullTriggerChoice) {
        guard !p.split,t.allowed(rangeMV:p.testRangeMV),let plan=p.fullTrigger(t) else {return nil}
        let limit=FullTriggerChoice.limit(rangeMV:p.testRangeMV)
        var same=[Int]()
        for mv in stride(from:-limit,through:limit,by:5) {
            guard let choice=FullTriggerChoice(input:t.input,rising:t.rising,levelMV:mv),
                  let other=p.fullTrigger(choice) else {continue}
            if plan.lowDAC==other.lowDAC && plan.highDAC==other.highDAC {same.append(mv)}
        }
        guard same.contains(t.levelMV) else {return nil}
        rangeMV=p.testRangeMV
        bandwidthMHz=p.testBandMHz
        lowDAC=Int(plan.lowDAC)
        highDAC=Int(plan.highDAC)
        triggerMV=(t.rising ? plan.highV:plan.lowV)*1000
        rearmMV=(t.rising ? plan.lowV:plan.highV)*1000
        equivalentRequestsMV=same
    }
}
