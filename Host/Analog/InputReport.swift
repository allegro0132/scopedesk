import Foundation

/// A completed finite input or a certified expiry. The cache is the
/// first 16 words of the original receipt, never another acquisition.
struct InputReport:Codable,Equatable {
    static let command="input-disconnected",cache="input-cache"
    static var invalid:ScopeError { ScopeError("Incomplete front-end, timestamp or stop evidence for fixed-offset capture") }
    let card,registryID,tableSHA256:String
    let words:[UInt64]
    let key,input,rangeMV:Int
    let levelMV:Double
    let records,waitUS:Int
    let rising:Bool
    let lowDAC,highDAC:Int
    let fields:[String:Int]
    var depth:InputDepth {words.first.flatMap(InputDepth.init(marker:)) ?? .two}
    var origin:InputOrigin {words.first.flatMap(InputOrigin.init(marker:)) ?? .standard}
    var holdoff:InputHoldoff {words.first.flatMap(InputWait.init(marker:))?.holdoff ?? .off}
    var deadline:InputDeadline {words.first.flatMap(InputWait.init(marker:))?.deadline ?? .standard}
    var arm:Int {fields["InputArm"] ?? 0}
    var series:Bool {fields["InputSeries"]==1}
    var canPair:Bool {series && fields["InputCanPair"]==1}
    var canWait:Bool {fields["InputCanWait"]==1}
    var expired:Bool {records<depth.rawValue}
    var choice:SenseChoice? {
        guard words.count==16 else {return nil}
        let api=words[0]&0xffff_ffff
        guard let preset=TomicFrontPreset(encoded:words[2]>>32,api:api),
              let c=SenseChoice(key:key,preset:preset,version:Int(api)-0x51600000+5),
              c.rangeMV==rangeMV,c.input==input,c.rising==rising,c.levelMV==levelMV else {return nil}
        return c
    }

    static func decode(_ v:[UInt64],profile:TomicProfile,choice:SenseChoice,
                       transfers:Int,replay:Bool=false) throws -> Self {
        guard v.count==16,let trigger=profile.sensePlan(key:choice.key,archive:replay,receiver:true),
              profile.api>=0x5160006c,profile.range(choice.input)==choice.rangeMV,
              let preset=TomicFrontPreset(encoded:UInt64(profile.testPresetField),api:profile.api),
              SenseChoice(key:choice.key,preset:preset,version:profile.version)==choice,
              ["A","B"].contains(profile.card) else {throw invalid}
        func lo(_ i:Int)->Int {Int(v[i]&0xffff_ffff)}
        func hi(_ i:Int)->Int {Int(v[i]>>32)}
        func code(_ i:Int)->Int {Int(v[3]>>(16*i)&65535)}
        let (n,delay,centers)=try SenseReport.budget(profile,position:choice.held)
        let done=hi(6)
        guard let depth=InputDepth(marker:v[0]),let origin=InputOrigin(marker:v[0]),
              let wait=InputWait(marker:v[0]),let polls=wait.deadline.polls(hi(8)) else {throw invalid}
        let expired=hi(0)==wait.tag(origin.marker(depth.expiry))
        guard lo(0)==profile.api,expired || (!wait.canWait && hi(0)==wait.tag(origin.marker(depth.success))),
              v[1]>0,profile.registryID=="0x"+String(v[1],radix:16),
              lo(2)==choice.key,hi(2)==profile.testPresetField,
              centers==[code(0),code(1)],code(choice.input)==trigger.offsetDAC,
              code(2)==trigger.lowDAC,code(3)==trigger.highDAC,
              lo(4)==2*n+8+2*choice.held.loadCount,hi(4)==delay,lo(7)==n,
              hi(7)>=delay+done,hi(7)<=PXIeStreamDeadlineUS+200000,
              lo(8)==choice.armEvidence(commands:n),
              (1...81).contains(polls),
              done>0,done>=lo(6)+wait.deadline.period*(polls-1),lo(6)<PXIeInputDefaultUS else {throw invalid}
        let count:Int
        let load=choice.statusLoad(version:profile.version)
        let status=choice.statusProof(version:profile.version)
        if expired {
            count=lo(10)
            let raw=lo(9),after=hi(9),seen=hi(12)
            guard !wait.canWait || (count==0 && after>0 && lo(11)==5 && seen & ~0x28==0 &&
                    hi(5)==status && lo(12)==(0xc03^load)),
                  transfers==0,wait.deadline.expiry.contains(done),
                  lo(5)==0x7d7f,load==0 ? (1...65535).contains(hi(5)) :
                      (hi(5)==status && lo(12)==(0xc03^load)),hi(5)&0x100==0,
                  (64..<wait.deadline.cursorBound).contains(raw),raw%8==0,
                  after==0 || (after>=raw && after<wait.deadline.cursorBound && after%8==0),
                  count<depth.rawValue,count==hi(10),[3,5,6].contains(lo(11)),hi(11)==1,
                  (1...65535).contains(lo(12)),lo(12)&0x100==0,
                  seen & ~0x68==0,seen&(1<<lo(11)) != 0,seen.nonzeroBitCount<=polls,
                  lo(13)==0x281,hi(13)==0xc0,lo(14)==3,(1...512).contains(hi(14)),
                  lo(15) & ~0x40000==0x402,wait.repeated ? [0,40*depth.rawValue].contains(hi(15)) : hi(15)<=40 && hi(15)%8==0
            else {throw invalid}
        } else {
            count=depth.rawValue
            let first=lo(9),seen=hi(9)
            guard depth.transfers.contains(transfers),depth.completed(in:done,deadline:wait.deadline,holdoff:wait.holdoff),
                  lo(5)==0x7fff,hi(5)==status,[3,5,6,10].contains(first),seen & ~0x468==0,
                  seen&(1<<first) != 0,seen&0x400 != 0,seen.nonzeroBitCount<=polls,
                  lo(10)==10,hi(10)==1,lo(11)==count,hi(11)==count,
                  (polls...PXIeStreamMaxReads).contains(lo(12)),
                  (lo(4)...PXIeStreamMaxWrites).contains(hi(12)),
                  wait.acceptsInitialRX(lo(13),version:profile.version),[2,0x3c076].contains(hi(13)),
                  TomicInputRoute.valid(lo(14),hi(14),version:profile.version),lo(15)==0x10df,hi(15)==0x11df
            else {throw invalid}
        }
        let data=publication(choice,count,polls,done,transfers,depth:depth,origin:origin,wait:wait,receiverIdle:!expired && hi(13)==0x3c076)
        return Self(card:profile.card,registryID:profile.registryID,tableSHA256:profile.sha256,
                    words:v,key:choice.key,input:choice.input,rangeMV:choice.rangeMV,
                    levelMV:choice.levelMV,records:count,waitUS:done,rising:choice.rising,
                    lowDAC:code(2),highDAC:code(3),fields:data)
    }

    static func publication(_ choice:SenseChoice,_ records:Int,_ polls:Int,
                            _ elapsed:Int,_ transfers:Int,depth:InputDepth = .two,origin:InputOrigin = .standard,wait:InputWait = .once,receiverIdle:Bool=false)->[String:Int] {
        let closed=records==depth.rawValue
        var row=["InputReady":1,"InputPhase":closed ? 4:5,"InputFailure":0,"InputReadFailure":0,
                "InputControl":0,"InputStage":10,"InputKey":choice.key,"InputRangeMV":choice.rangeMV,
                "InputRecords":records,"InputPolls":polls,"InputObservedUS":elapsed,
                "InputEventBytes":closed ? 40*records:0,"InputMaster":closed ? 1:0,"InputRestored":1,
                "InputRetained":0,"InputPages":closed ? depth.pages:0,"InputFrames":closed ? depth.frames:0,
                "InputTransfers":transfers]
        if depth != .two {row["InputTarget"]=depth.rawValue}
        if origin != .standard {row["InputOrigin"]=origin.rawValue}
        if wait.series {
            row["InputSeries"]=1
            row["InputCanPair"]=closed && receiverIdle && wait.number<PXIeInputArmLimit ? 1:0
        }
        if wait.deadline != .standard {row["InputDeadlineUS"]=wait.deadline.us}
        if wait.holdoff != .off {row["InputHoldoffTicks"]=wait.holdoff.ticks}
        if wait.number != 0 {
            row["InputArm"]=wait.number
            row["InputCanWait"]=wait.canWait ? 1:0
        }
        return row
    }
    func verified(profile:TomicProfile,choice:SenseChoice,row:[String:Int]) -> Bool {
        let actual=row.filter { $0.key.hasPrefix("Input") }
        var snapshot=row
        if snapshot["ProbeVersion"]==nil && !profile.split {snapshot["ProbeVersion"]=profile.version}
        guard actual==fields,let preset=TomicFrontPreset(snapshot:snapshot),preset.field==profile.testPresetField,
              snapshot["ProbeVersion"]==profile.version,let n=fields["InputTransfers"] else {return false}
        return (try? Self.decode(words,profile:profile,choice:choice,transfers:n))==self
    }
    static func count(_ pair:[[String:Int]]) -> Int? {
        guard pair.count==2 else {return nil}
        if pair.contains(where:{$0["InputStimulus"] != nil}) {return BurstReport.count(pair)==nil ? nil:0}
        if pair.contains(where:{$0["ManualSource"] != nil}) {return ManualReport.count(pair)==nil ? nil:0}
        var used=0
        for (i,row) in pair.enumerated() {
            let fields=row.filter { $0.key.hasPrefix("Input") }
            if fields.isEmpty {continue}
            guard used==i,let key=row["InputKey"],let preset=TomicFrontPreset(snapshot:row),
                  let c=SenseChoice(key:key,preset:preset,version:row["ProbeVersion"] ?? 113),let count=row["InputRecords"],
                  let depth=InputDepth(rawValue:row["InputTarget"] ?? 2),
                  let origin=InputOrigin(rawValue:row["InputOrigin"] ?? 0),
                  origin == .standard || (row["ProbeVersion"] ?? 0)>=158 && (row["ProbeVersion"] ?? 0)<=PXIeStampAPI-0x51600000+5,
                  depth == .two || (depth.minimumVersion...max(depth.minimumVersion,PXIeStampAPI-0x51600000+5)).contains(row["ProbeVersion"] ?? 0),
                  (0...depth.rawValue).contains(count),let polls=row["InputPolls"],(1...81).contains(polls),
                  let wait=InputWait(row:row),wait.supports(depth,version:row["ProbeVersion"] ?? 0),
                  let elapsed=row["InputObservedUS"],elapsed>=wait.deadline.period*(polls-1),
                  let n=row["InputTransfers"],
                  count==depth.rawValue ? (depth.transfers.contains(n) && depth.completed(in:elapsed,deadline:wait.deadline,holdoff:wait.holdoff)):
                              (n==0 && wait.deadline.expiry.contains(elapsed)),
                  !wait.canWait || count==0,
                  fields==publication(c,count,polls,elapsed,n,depth:depth,origin:origin,wait:wait,receiverIdle:row["InputCanPair"]==1) else {return nil}
            used+=1
        }
        if used==0 {return used}
        var base=pair.map { $0.filter { !$0.key.hasPrefix("Input") } }
        if used==2 {
            for i in base.indices {
                guard [2,3].contains(base[i]["Recheck"] ?? 0) else {return nil}
                base[i]["Recheck"]=2
            }
        }
        return SenseReport.count(base)==0 && SenseReport.readyForLocal(base) ? used:nil
    }
    /// A can be renewed until B starts. Once B has started, only its
    /// most recent wait can be renewed. A final recheck closes the pair.
    static func repeatable(_ pair:[[String:Int]]) -> String? {
        guard let n=count(pair),n>0,pair.allSatisfy({$0["Recheck"]==2}),
              let w=InputWait(row:pair[n-1]),w.canWait || (w.series && pair[n-1]["InputCanPair"]==1) else {return nil}
        return n==1 ? "A":"B"
    }
    static func accepts(_ pair:[[String:Int]],name:String,choice:SenseChoice,
                        depth:InputDepth,origin:InputOrigin,arm:Int,holdoff:InputHoldoff = .off,series:Bool=false,deadline:InputDeadline = .standard)->Bool {
        guard ["A","B"].contains(name),pair.count==2 else {return false}
        let row=pair[name=="A" ? 0:1]
        guard depth != .sixteen || (row["ProbeVersion"] ?? 0)>=depth.minimumVersion,
              let attempt=InputWait(arm,holdoff:holdoff,series:series,deadline:deadline,version:row["ProbeVersion"] ?? 0),attempt.supports(depth,version:row["ProbeVersion"] ?? 0) else {return false}
        if attempt.number<=1 {return next(pair)==name}
        guard repeatable(pair)==name,let w=InputWait(row:row),w.number+1==arm,w.holdoff==holdoff,w.series==series,
              let p=TomicFrontPreset(snapshot:row),row["InputKey"]==choice.key,
              SenseChoice(key:choice.key,preset:p,version:row["ProbeVersion"] ?? 0)==choice,
              row["InputTarget",default:2]==depth.rawValue,
              row["InputOrigin",default:0]==origin.rawValue else {return false}
        return true
    }
    static func next(_ pair:[[String:Int]]) -> String? {
        guard let n=count(pair),n<2 else {return nil}
        if n==0 {return pair.allSatisfy({$0["ManualSource"]==nil}) && SenseReport.count(pair)==0 && SenseReport.readyForLocal(pair) ? "A":nil}
        return "B"
    }
}

struct InputResult:Codable,Equatable {
    let report:InputReport
    let recording:FullAnalogAudit.Summary?
}

/// The direct receiver and the offline pulse model have different file
/// markers. The direct path requires a verified ADC adjustment and the
/// binding identities of both authenticated services.
struct InputSource:FullCaptureSource {
    var provenance:FullRecordProvenance {FullRecordProvenance(source,[table],bindings)}
    static var fileMarker:String { "SD200I01" }
    let source:String
    let table:CalibrationReport
    let front:AnalogReport
    let trim:TomicTrimReport
    let bindings:[String]
    let receipt:[UInt64]
    var card:String {table.card}
    var choice:SenseChoice? {
        guard let marker=receipt.first,let depth=InputDepth(marker:marker),receipt.count==depth.receiptWords else {return nil}
        guard let preset=front.preset,receipt[2]>>32==UInt64(preset.field) else {return nil}
        return SenseChoice(key:Int(receipt[2]&0xffff_ffff),preset:preset,version:table.version)
    }
    func edgePreview(_ retained:Data) -> FullEdgeReadout? {nil}
    func auditModule(_ binding:UInt64,replay:Bool) throws -> FullAnalogAudit {
        guard binding>0,bindings==["0x"+String(binding,radix:16)] else {throw InputReport.invalid}
        return try auditBound(replay:replay)
    }
    func audit(replay:Bool) throws -> FullAnalogAudit {
        guard bindings.count==2,
              Set(bindings).count==2,bindings.allSatisfy({ x in
                  guard let id=UInt64(x.dropFirst(2),radix:16),id>0 else {return false}
                  return x=="0x"+String(id,radix:16)
              }) else {throw InputReport.invalid}
        return try auditBound(replay:replay)
    }
    private func auditBound(replay:Bool) throws -> FullAnalogAudit {
        guard source=="directDMA",table.version>=113,let choice,let p=TomicProfile(table,card:card,registryID:table.registryID,
                      use:replay ? .fastArchive(fixture:false):.live)?.qualified(front.preset),
              trim.verified(against:p),let depth=InputDepth(marker:receipt[0]),let origin=InputOrigin(marker:receipt[0]),
              let wait=InputWait(marker:receipt[0]),!wait.canWait,
              receipt[0]>>32==wait.tag(origin.marker(depth.success))
        else {throw InputReport.invalid}
        let plan=try PassiveSource(source:source,table:table,front:front,receipt:receipt)
            .checked(replay:replay,liveInput:true,depth:depth)
        var reads=0
        for record in plan.records {
            for i in 0..<FullAnalogRecord.windows { reads+=try record.plan(i).reads.count }
        }
        _=try InputReport.decode(Array(receipt.prefix(16)),profile:p,choice:choice,
                                 transfers:reads,replay:replay)
        return plan
    }
}

typealias InputFile=FullCaptureFile<InputSource>

/// Only standalone receivers accept a count then a reference position.
/// Both tokens are independent of the signed comparator setting.
extension InputDepth {
    var suffix:[String] { self == .two ? []:[String(rawValue)+"r"] }
    var prefix:UInt64 {
        let selector=self == .sixteen ? PXIeSixteenRequest:rawValue
        return self == .two ? 0:UInt64(selector)<<32
    }

    static func parse(_ arguments:[String],preset:TomicFrontPreset,version:Int=PXIeStampAPI-0x51600000+5)
    -> (SenseChoice,InputDepth,InputOrigin,Int,InputHoldoff,Bool,InputDeadline)? {
        let series=arguments.last?.hasPrefix("series")==true
        let attempt=(1...PXIeInputArmLimit).first { (series ? "series":"arm")+String($0)==arguments.last } ?? 0
        let deadline=InputDeadline.allCases.first { $0 != .standard && $0.suffix.first==arguments.last } ?? .standard
        let last=arguments.dropLast(attempt==0 && deadline == .standard ? 0:1).last
        let hold=InputHoldoff.allCases.first { $0 != .off && $0.suffix.first==last } ?? .off
        guard let wait=InputWait(attempt,holdoff:hold,series:series,deadline:deadline,version:version) else {return nil}
        let args=arguments.dropLast(wait.suffix.count)
        let origin=InputOrigin.allCases.first { $0 != .standard && $0.suffix.first==args.last } ?? .standard
        let remaining=args.dropLast(origin.suffix.count)
        let depth:InputDepth
        switch remaining.last {
        case "1r": depth = .one
        case "4r": depth = .four
        case "8r": depth = .eight
        case "16r": depth = .sixteen
        default: depth = .two
        }
        guard wait.supports(depth,version:version),origin == .standard || version>=158,depth == .two || version>=depth.minimumVersion,
              let choice=SenseChoice.decode(Array(remaining.dropLast(depth.suffix.count)),
                                            preset:preset,version:version),
              choice.arguments+depth.suffix+origin.suffix+wait.suffix==arguments else {return nil}
        return (choice,depth,origin,attempt,hold,series,deadline)
    }
}
