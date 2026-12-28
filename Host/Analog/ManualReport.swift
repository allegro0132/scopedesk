import Foundation

/// A diagnostic step is clocked by the second local reference. The first
/// slot sees the same initial offset but never receives a step. The two
/// counterfactual thresholds are for offline comparisons only.
struct ReturnChange:Codable,Equatable {
    let input,initialDAC,finalDAC,latchUS:Int
    let expectedDeltaCodes,lowCode,highCode:Double
    var rising:Bool {input==1}
    var levelMV:Int {rising ? 20:-20}
    static func key(_ name:String)->Int {name=="A" ? PXIeReturnA:name=="B" ? PXIeReturnB:0}
    init(_ profile:TomicProfile,latency:Int) throws {
        let slot=profile.card=="A" ? 0:1,positive=slot==1
        let a=positive ? -0.055:0.055,b=positive ? 0.050:-0.050
        func entry(_ v:Double)throws -> PXIeTomicPlan {
            let p=profile.disconnected(input:slot,offsetV:v,rising:positive).plan(profile)
            guard p.status==PXIeTomicOK,p.adc==2*slot,p.bandMHz==20,
                  (24576...40960).contains(p.offsetDAC),p.offsetDAC != 32768,
                  abs(p.actualOffset-v)<=0.002 else {throw ManualReport.invalid}
            return p
        }
        guard profile.api>=0x51600072,profile.testPresetField==2000,
              (1...PXIeReturnLatchUS).contains(latency),Self.key(profile.card)>0,
              let choice=FullTriggerChoice(input:slot,rising:positive,levelMV:positive ? 20:-20),
              let thresholds=profile.fullTrigger(choice),let scale=TomicPreviewScale(thresholds)
        else {throw ManualReport.invalid}
        let start=try entry(a),end=try entry(b),base=try entry(0)
        guard thresholds.offsetDAC==base.offsetDAC,start.actualRange==base.actualRange,
              end.actualRange==base.actualRange,
              positive ? start.offsetDAC>base.offsetDAC && end.offsetDAC<base.offsetDAC :
                         start.offsetDAC<base.offsetDAC && end.offsetDAC>base.offsetDAC
        else {throw ManualReport.invalid}
        input=slot
        initialDAC=Int(start.offsetDAC)
        finalDAC=Int(end.offsetDAC)
        latchUS=latency
        expectedDeltaCodes=(start.actualOffset-end.actualOffset)/scale.voltsPerCode
        lowCode=(thresholds.lowV-scale.zeroCodeVolts)/scale.voltsPerCode
        highCode=(thresholds.highV-scale.zeroCodeVolts)/scale.voltsPerCode
        guard (30...85).contains(abs(expectedDeltaCodes)),expectedDeltaCodes*(positive ? -1:1)>0,
              (-512...511).contains(lowCode),(-512...511).contains(highCode),lowCode<highCode
        else {throw ManualReport.invalid}
    }
}

/// The centered, local reference uses neither the external comparator nor
/// an assumed TDC correction. The query can only return the first receipt
/// of a committed two-slot recording.
struct ManualReport:Codable,Equatable {
    static let command="manual-disconnected",cache="manual-cache"
    static let slotsCommand="manual-slots-disconnected"
    static func slotCount(_ s:String)->InputDepth? {
        s=="4r" ? .four:s=="8r" ? .eight:s=="16r" ? .sixteen:nil
    }
    static let stepCommand="return-disconnected",repeatCommand="manual-repeat-disconnected"
    /// One-based preceding slots where an extra controller observation was needed.
    var state14After:[Int] {Self.waitedSlots(words)}
    static func waitedSlots(_ words:[UInt64])->[Int] {
        guard words.count>8 else {return []}
        let mask=Int((words[8]>>16)&0x7fff)
        return (1...15).filter {mask&(1<<($0-1)) != 0}
    }
    var depth:InputDepth? { words.first.flatMap(InputDepth.init(local:)) }
    var round:Int { fields["ManualRound",default:1] }
    static var invalid:ScopeError { ScopeError("Local reference, fixed offset or DMA handoff evidence is inconsistent") }
    let card,registryID,tableSHA256:String
    let words:[UInt64]
    let rangeMV,bandMHz,elapsedUS:Int
    let offsetDAC,compensation:[Int]
    let fields:[String:Int]
    let change:ReturnChange?

    var preset:TomicFrontPreset? {
        guard change==nil,words.count==16,let key=fields["InputKey"] else {return nil}
        let version=Int(words[0]&0xffff_ffff)-0x51600000+5
        guard (116...TomicFrontPreset.current).contains(version),
              let preset=TomicFrontPreset(encoded:UInt64(key&65535),api:UInt64(0x51600000+version-5)),
              preset.rangeMV==rangeMV,preset.bandMHz==bandMHz else {return nil}
        return preset
    }

    var position:TomicPosition? {
        guard let p=preset,let key=fields["InputKey"] else {return nil}
        let version=Int(words[0]&0xffff_ffff)-0x51600000+5
        return TomicPosition(local:key,preset:p.field,version:version)
    }

    static func largeBuffer(version:Int,key:Int,depth:InputDepth) -> Bool {
        guard (116...Int(PXIeStampAPI)-0x51600000+5).contains(version), (0..<(1<<28)).contains(key) else {return false}
        return pxieTomicBufferLayout(UInt64(0x51600000+version-5),UInt64(depth.rawValue),UInt64(key)) != 0
    }
    static func accepts(_ transfers:Int,version:Int,key:Int,depth:InputDepth) -> Bool {
        guard largeBuffer(version:version,key:key,depth:depth) else {return depth.transfers.contains(transfers)}
        let layout=FullReadLayout(api:UInt64(0x51600000+version-5),depth:depth,key:UInt64(key))
        return layout.transfers(depth).contains(transfers)
    }
    static func publication(key:Int,range:Int,polls:Int,elapsed:Int,transfers:Int,
                            round:Int=1,receiver:Int?=nil,depth:InputDepth = .two)->[String:Int] {
        // Caller has already validated the version, preset and read count.
        let choices:[FullReadLayout]=[.pair,.legacyPair,.segmented]
        let layout=choices.first {$0.allows(depth) && $0.transfers(depth).contains(transfers)} ?? .regular
        var fields=["ManualSource":1,"InputReady":1,"InputPhase":4,"InputFailure":0,"InputReadFailure":0,
         "InputControl":0,"InputStage":10,"InputKey":key,"InputRangeMV":range,
         "InputRecords":depth.rawValue,"InputPolls":polls,"InputObservedUS":elapsed,
         "InputEventBytes":32*depth.rawValue,"InputMaster":1,"InputRestored":1,"InputRetained":0,
         "InputPages":layout.pages(depth),"InputFrames":layout.readsPerSlot*depth.rawValue,"InputTransfers":transfers]
        if depth != .two {fields["InputTarget"]=depth.rawValue}
        if let receiver {
            fields["ManualRound"]=round
            fields["ManualReceiver"]=receiver
        }
        return fields
    }
    static func quiet(_ v:[UInt64],depth:InputDepth,complete:Bool) throws {
        let count=complete ? 12+2*depth.rawValue:16
        guard v.count>=count else {throw invalid}
        func us(_ i:Int)->Int {Int(v[i]&0xffff_ffff)}
        func raw(_ i:Int)->Int {Int(v[i]>>32)}
        for i in 12..<count {
            guard us(i)>0,us(i)<us(10),us(i)<depth.localLimitUS,
                  (64..<(depth.span-PXIeStreamGuard)).contains(raw(i)),raw(i)%8==0,
                  i==12 || us(i)>us(i-1),
                  i%2==0 || (us(i)>=us(i-1)+PXIeManualQuietUS && raw(i)>raw(i-1))
            else {throw invalid}
        }
    }
    static func decode(_ v:[UInt64],profile:TomicProfile,transfers:Int) throws -> Self {
        func lo(_ i:Int)->Int {Int(v[i]&0xffff_ffff)}
        func hi(_ i:Int)->Int {Int(v[i]>>32)}
        guard v.count==16,profile.api>=0x5160006f,profile.api==lo(0),
              let depth=InputDepth(local:v[0]),v[1]>0,profile.registryID=="0x"+String(v[1],radix:16),
              ["A","B"].contains(profile.card),
              accepts(transfers,version:profile.version,key:lo(2),depth:depth) else {throw invalid}
        let step=lo(2)==ReturnChange.key(profile.card)
        guard depth == .two || !step else {throw invalid}
        let number=depth == .two ? 1+(hi(10)>>8):1,series=profile.version>=133 && !step
        let pulses=((1<<depth.rawValue)-1)<<2
        let sent=pulses|((number-1)<<8)
        let preset=profile.testPresetField
        guard let pos=TomicPosition(local:step ? preset:lo(2),preset:preset,version:profile.version)
        else {throw invalid}
        let b=try SenseReport.budget(profile,position:pos)
        let codes=try (0...1).map { i -> Int in
            guard let cap=pos.compensation(profile,input:i) else {throw invalid}
            return Int(cap.code)
        }
        // This sequence omits the comparator and its route. Account only
        // for the four normal/idle source commands, two conditioner pairs
        // per input, and actual changes to center and compensation.
        let load=profile.version>=171 ? pos.loadMask:0
        let change=try step ? ReturnChange(profile,latency:hi(9)>>8):nil
        let releaseOrLatency=load != 0 ? 0xc03:(change?.latchUS ?? 0)
        let commands=b.commands-9,delay=b.waitUS-2000
        let moved=step ? 1:0
        let latchBits=Int(pxieTomicSweepProof(UInt32(preset),profile.api,UInt32(pos.acMask),UInt32(pos.loadMask)))<<16
        let settle=moved*PXIeReturnSettleUS
        let programmed=change.map { [$0.initialDAC,$0.finalDAC] } ?? b.centers
        let polls=lo(7),seen=hi(7),completed=lo(10)
        let first=lo(8)&65535,slots=lo(8)>>16
        guard slots==0 || (profile.version>=219 && depth.rawValue==16 && slots<=0x7fff),
              (seen&0x4000 != 0)==(slots != 0),polls>=3*depth.rawValue+slots.nonzeroBitCount
        else {throw invalid}
        guard [hi(2)&65535,hi(2)>>16]==programmed,[lo(3)&65535,lo(3)>>16]==codes,
              hi(3)==commands+6*moved,lo(4)==2*commands+4+2*pos.loadCount+14*moved,hi(4)==delay+2*settle,
              lo(5)==0x7fff,hi(5)==latchBits+commands+4+pos.loadCount+7*moved,lo(6)>=delay+settle+completed,lo(6)<=400000,
              hi(6)==(0xc03^load),depth.localPolls.contains(polls),seen & ~0x4468==0,seen&0x420==0x420,
              seen&0x48 != 0,[3,5].contains(first),seen&(1<<first) != 0,
              profile.version>=128 ? hi(8)==3 : [2,0x18000,0x3c076,0x3c077].contains(hi(8)),
              [2,0x4000,0x3c076,0x3c077].contains(lo(9)),hi(9)==(profile.version>=128 ? 0x22+depth.rawValue:4)+256*releaseOrLatency,
              completed<depth.localLimitUS+settle,completed>=depth.localMinimumUS+settle,
              completed>=lo(15)+settle+(change?.latchUS ?? 0),hi(10)==sent,
              (1...PXIeFullPasses).contains(number),number==1 || (series && lo(9)==0x3c076),
              (polls...PXIeStreamMaxReads).contains(lo(11)),
              (lo(4)+2*polls...PXIeStreamMaxWrites).contains(hi(11))
        else {throw invalid}
        try quiet(v,depth:depth,complete:false)
        let fields=publication(key:lo(2),range:profile.testRangeMV,polls:polls,
                               elapsed:completed,transfers:transfers,round:number,receiver:series ? lo(9):nil,depth:depth)
        return Self(card:profile.card,registryID:profile.registryID,tableSHA256:profile.sha256,
                    words:v,rangeMV:profile.testRangeMV,bandMHz:profile.testBandMHz,
                    elapsedUS:completed,offsetDAC:b.centers,compensation:codes,fields:fields,change:change)
    }
    func verified(profile:TomicProfile,row:[String:Int])->Bool {
        guard row.filter({$0.key.hasPrefix("Input") || $0.key.hasPrefix("Manual")})==fields,
              TomicFrontPreset(snapshot:row)?.field==profile.testPresetField,
              let n=fields["InputTransfers"] else {return false}
        return (try? Self.decode(words,profile:profile,transfers:n))==self
    }

    static func count(_ pair:[[String:Int]]) -> Int? {
        guard pair.count==2 else {return nil}
        if !pair.contains(where:{$0.keys.contains(where:{$0.hasPrefix("Manual")})}) {return 0}
        var used=0
        var active:Bool?
        var rounds=[0,0]
        for (i,row) in pair.enumerated() {
            let fields=row.filter { $0.key.hasPrefix("Input") || $0.key.hasPrefix("Manual") }
            if fields.isEmpty {continue}
            let key=row["InputKey",default:0]
            let step=key==ReturnChange.key(i==0 ? "A":"B")
            let extra=step ? PXIeReturnSettleUS:0
            guard let depth=InputDepth(rawValue:row["InputTarget",default:2]),
                  depth.localAllowed(row["ProbeVersion",default:0]),depth == .two || !step
            else {return nil}
            guard i==used,let version=row["ProbeVersion"],version>=116,
                  let preset=TomicFrontPreset(snapshot:row),
                  active==nil || active==step,
                  step ? version>=119 && preset.field==2000 :
                      TomicPosition(local:key,preset:preset.field,version:version) != nil,
                  let polls=row["InputPolls"],depth.localPolls.contains(polls),
                  let elapsed=row["InputObservedUS"],(depth.localMinimumUS+extra..<depth.localLimitUS+extra).contains(elapsed),
                  let n=row["InputTransfers"],accepts(n,version:version,key:key,depth:depth),
                  let receiver=version>=133 && !step ? row["ManualReceiver"]:0,
                  let number=version>=133 && !step ? row["ManualRound"]:1,
                  (1...PXIeFullPasses).contains(number),number==1 || (depth == .two && receiver==0x3c076),
                  version<133 || step || [2,0x4000,0x3c076,0x3c077].contains(receiver),
                  fields==publication(key:key,range:preset.rangeMV,polls:polls,elapsed:elapsed,transfers:n,
                                      round:number,receiver:version>=133 && !step ? receiver:nil,depth:depth)
            else {return nil}
            rounds[i]=number
            active=step
            used+=1
        }
        if used==0 {return 0}
        guard rounds[0]==rounds[1] || rounds[0]==rounds[1]+1 else {return nil}
        if rounds[0]>1 && !pair.allSatisfy({ $0["InputTarget"]==nil && $0["ManualReceiver"]==0x3c076 && $0["ProbeVersion"]==pair[0]["ProbeVersion"] })
            {return nil}
        if active==true && !pair.allSatisfy({ $0["ProbeVersion",default:0]>=119 &&
            $0["AnalogRangeMV"]==2000 && $0["AnalogBandwidthMHz"]==20 }) {return nil}
        var base=pair.map { $0.filter { !$0.key.hasPrefix("Input") && !$0.key.hasPrefix("Manual") } }
        if used==2 {
            for i in base.indices {
                guard [2,3].contains(base[i]["Recheck"] ?? 0) else {return nil}
                base[i]["Recheck"]=2
            }
        }
        return SenseReport.readyForLocal(base) ? used:nil
    }
    // Re-arming is separately named and always requires an explicit
    // ordinal. The original command remains single-use.
    static func continuation(_ pair:[[String:Int]]) -> (card:String,round:Int)? {
        guard count(pair)==2,let a=pair[0]["ManualRound"],let b=pair[1]["ManualRound"],
              pair.allSatisfy({ $0["InputTarget"]==nil && $0["ManualReceiver"]==0x3c076 && $0["Recheck"]==2 &&
                  $0["ProbeVersion"]==pair[0]["ProbeVersion"] }),
              b<PXIeFullPasses else {return nil}
        return (a==b ? "A":"B",b+1)
    }
    static func next(_ pair:[[String:Int]],change:Bool=false,round:Int=1) -> String? {
        if round != 1 {
            guard !change,let next=continuation(pair),next.round==round else {return nil}
            return next.card
        }
        guard let n=count(pair),n<2 else {return nil}
        if change && !pair.allSatisfy({ row in
            row["ProbeVersion",default:0]>=119 && row["AnalogRangeMV"]==2000 && row["AnalogBandwidthMHz"]==20
        }) {return nil}
        if n==0 {return pair.allSatisfy({$0["InputReady"]==nil}) && SenseReport.readyForLocal(pair) ? "A":nil}
        return change==(pair[0]["InputKey"]==PXIeReturnA) ? "B":nil
    }
}

struct ManualResult:Codable,Equatable {
    let report:ManualReport
    let recording:FullAnalogAudit.Summary
}

struct ManualSource:FullCaptureSource {
    var provenance:FullRecordProvenance {FullRecordProvenance(source,[table],bindings)}
    static var fileMarker:String {"SD200M01"}
    let source:String
    let table:CalibrationReport
    let front:AnalogReport
    let trim:TomicTrimReport
    let bindings:[String]
    let receipt:[UInt64]
    var card:String {table.card}
    var choice:SenseChoice? {nil}
    // Expose the same committed sequence in the desktop view and CSV
    // manifest. The two trace tail words store RX and count in wire order.
    var captureRound:FullRound? {
        guard table.version>=133,receipt.count==PXIeManualWords else {return nil}
        let n=1+(receipt[10]>>40)
        return FullRound(words:[n,receipt[56],(receipt[57]>>32)|(receipt[57]<<32)])
    }
    func edgePreview(_ retained:Data) -> FullEdgeReadout? {nil}

    func audit(replay:Bool) throws -> FullAnalogAudit {
        try audit(replay:replay,change:false)
    }
    // A module recording has its own container and exactly one binding.
    // The legacy file decoder above always requires the original pair.
    func auditModule(_ binding:UInt64,replay:Bool) throws -> FullAnalogAudit {
        guard binding>0, bindings==["0x"+String(binding,radix:16)] else {throw ManualReport.invalid}
        return try auditBound(replay:replay,change:false)
    }
    fileprivate func audit(replay:Bool,change:Bool) throws -> FullAnalogAudit {
        guard bindings.count==2,Set(bindings).count==2,
              bindings.allSatisfy({ x in
                  guard let id=UInt64(x.dropFirst(2),radix:16),id>0 else {return false}
                  return x=="0x"+String(id,radix:16)
              }) else {throw ManualReport.invalid}
        return try auditBound(replay:replay,change:change)
    }
    private func auditBound(replay:Bool,change:Bool) throws -> FullAnalogAudit {
        guard source=="directDMA",table.version>=116,let p=TomicProfile(table,card:card,registryID:table.registryID,
                      use:replay ? .fastArchive(fixture:false):.live)?.qualified(front.preset),
              trim.verified(against:p),front.test == .front,front.verified(against:p),
              let first=receipt.first,let depth=InputDepth(local:first),receipt.count==depth.localWords,
              depth == .two || !change else {throw ManualReport.invalid}
        let v=receipt
        let number=depth == .two ? 1+Int(v[10]>>40):1
        try ManualReport.quiet(v,depth:depth,complete:true)
        let offset=12+2*depth.rawValue
        var trace=Array(v[(offset+32)...]),tail:[UInt64]=[0,0,0]
        if number>1 {
            guard p.version>=133,!change,number<=PXIeFullPasses,
                  v[56]>UInt64(PXIeCrossPreTicks),v[56]<1<<61,v[57]&0xffff_ffff==0x3c076,
                  [0,2].contains(v[57]>>32) else {throw ManualReport.invalid}
            tail=[UInt64(number)|(v[2]<<32),v[56],v[57]]
            trace[8]=0
            trace[9]=0
        }
        let load=p.version>=171 ? Int((v[2]>>26)&3):0
        let timing=try DMAEvents(card:card,id:table.registryID,link:Array(v[offset..<(offset+16)]),
                                 details:Array(v[(offset+16)..<(offset+32)]),trace:trace,previousReference:tail[1],
                                 routed:true,localRepeat:number>1,loadMask:load,depth:depth)
        let w=timing.hostWindowUS
        guard timing.verified,timing.deferred==true,timing.statusAtCompletion==(0xc03^load),
              timing.observedBytes==32*depth.rawValue,timing.changedWords==4*depth.rawValue,timing.tagMask==0x9c,
              timing.segments.count==depth.rawValue,w.count==2,w[1]>w[0],
              w[1]-w[0]<=v[6]&0xffff_ffff,(1..<50000).contains(timing.dma.busMasterWindowUS),
              UInt64(timing.dma.busMasterWindowUS)<=w[1]-w[0] else {throw ManualReport.invalid}
        var records=[FullAnalogRecord]()
        var reads=0
        let key=v[2]&0xffff_ffff
        let layout=FullReadLayout(api:p.api,depth:depth,key:key)
        for (k,segment) in timing.segments.enumerated() {
            let cursor=v[13+2*k]>>32
            let record=try FullAnalogRecord(receiver:segment,after:records.last?.reference,cursor:cursor,
                                            depth:depth,ordinal:k+1)
            guard record.reference-record.start>=cursor/64 else {throw ManualReport.invalid}
            records.append(record)
            for i in 0..<layout.readsPerSlot {
                reads+=try record.plan(i,layout:layout).reads.count
            }
        }
        let meta=try ManualReport.decode(Array(v.prefix(16)),profile:p,transfers:reads)
        guard (meta.change != nil)==change,w[1]-w[0]>=UInt64(meta.elapsedUS+500),
              let last=records.last,let first=records.first,
              last.reference-first.start+UInt64(PXIeCrossPostTicks)<=UInt64(meta.elapsedUS-(change ? PXIeReturnSettleUS:0))*(depth == .sixteen ? 157:200)+512
        else {throw ManualReport.invalid}
        return try FullAnalogAudit(manual:v[1],card:card,api:p.api,records:records,tail:tail,key:key)
    }
}
typealias ManualFile=FullCaptureFile<ManualSource>

struct ReturnSource:FullCaptureSource {
    var provenance:FullRecordProvenance {
        FullRecordProvenance(local.source,[(local.card,local.table.registryID)],local.bindings,returnStep:true)
    }
    static var fileMarker:String {"SD200T01"}
    let local:ManualSource
    var card:String {local.card}
    func audit(replay:Bool) throws -> FullAnalogAudit {
        try local.audit(replay:replay,change:true)
    }
    func edgePreview(_ retained:Data) -> FullEdgeReadout? {nil}
}
typealias ReturnFile=FullCaptureFile<ReturnSource>

/// All coordinates remain relative to the local FPGA reference. Threshold
/// crossings are interpreted offline and cannot substitute for a TDC tag.
struct ReturnResponse:Codable,Equatable {
    struct Lane:Codable,Equatable {
        let beforeCodes,afterCodes:Double
        let minimum,maximum,rails:Int
        let firstHalfBlock:Int?
        let crossings,firstCrossing:Int?
    }
    let change:ReturnChange
    let tableSHA256:String
    let slots:[[Lane]]
    static let block=16,average=8192
    init(_ source:ReturnSource,_ retained:[Data],_ transfers:Int) throws {
        let record=source.local
        guard let p=TomicProfile(record.table,card:source.card,registryID:record.table.registryID,
                                 use:.fastArchive(fixture:false))?.qualified(record.front.preset),
              retained.count==2,retained.allSatisfy({$0.count==FullAnalogRecord.groups*8})
        else {throw ManualReport.invalid}
        let report=try ManualReport.decode(Array(record.receipt.prefix(16)),profile:p,transfers:transfers)
        guard let stimulus=report.change else {throw ManualReport.invalid}
        change=stimulus
        tableSHA256=p.sha256
        slots=retained.map { data in
            data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
                (0..<4).map {Self.analyze(bytes,$0,stimulus)}
            }
        }
    }

    private static func analyze(_ bytes:UnsafeRawBufferPointer,_ lane:Int,_ c:ReturnChange)->Lane {
        let end=FullAnalogRecord.groups
        let selected=lane/2==c.input
        func sample(_ index:Int)->Int {
            Int(Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:index*8+lane*2,as:Int16.self)))>>6
        }
        func mean(until:Int)->Double {
            var sum=0
            for j in (until-average)..<until {sum+=sample(j)}
            return Double(sum)/Double(average)
        }
        let before=mean(until:PXIeDepthPre),after=mean(until:end)
        let midpoint=before+c.expectedDeltaCodes*0.5
        var low=512,high = -513,rails=0,sum=0,armed=false,n=0
        var half:Int?,first:Int?
        for i in PXIeDepthPre..<end {
            let code=sample(i),j=i-PXIeDepthPre
            low=min(code,low)
            high=max(code,high)
            if code == -512 || code==511 {rails+=1}
            if !selected {continue}
            if half==nil {
                sum+=code
                if j%block==block-1 {
                    let y=Double(sum)/Double(block)
                    if c.expectedDeltaCodes>0 ? y>=midpoint:y<=midpoint {half=j+1-block}
                    sum=0
                }
            }
            if !armed {
                armed=c.rising ? Double(code)<=c.lowCode:Double(code)>=c.highCode
            } else if c.rising ? Double(code)>=c.highCode:Double(code)<=c.lowCode {
                if n==0 {first=j}
                n+=1
                armed=false
            }
        }
        return Lane(beforeCodes:before,afterCodes:after,minimum:low,maximum:high,rails:rails,
                    firstHalfBlock:half,crossings:selected ? n:nil,firstCrossing:first)
    }
}
