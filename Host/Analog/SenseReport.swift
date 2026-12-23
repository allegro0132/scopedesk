import Foundation

/// An explicit value is the separation requested from the driver.
/// The calibrated comparator margin is additional to this request.
enum InputHysteresis:Int,CaseIterable {
    case automatic=0,narrow=1,medium=2,wide=3
    var bits:Int {rawValue<<10}
    var percent:Int {Int(pxieInputHysteresisPercent(UInt64(bits)))}
    var argument:String? {self == .automatic ? nil:"h"+String(percent)}
    func requestedMV(rangeMV:Int)->Double? {
        self == .automatic ? nil:Double(rangeMV)*Double(percent)/100
    }
}

/// The voltage scale comes from the active input range on this card.
/// A plan selects an edge and its rearm level, never raw control codes.
struct SenseChoice:Equatable,Hashable {
    let key,input,rangeMV,levelUV:Int
    var levelMV:Double { Double(levelUV)/1000 }
    var levelText:String { Self.millivolts(levelUV) }
    static func millivolts(_ uv:Int)->String {
        // The smallest record step is 25 µV. Conversion back to a key uses integer arithmetic.
        uv.isMultiple(of:1000) ? String(uv/1000):String(Double(uv)/1000)
    }
    // Locale-independent mV, down to 1 µV. Limit the digits before doing
    // arithmetic so non-finite or oversized values cannot reach a conversion.
    static func microvolts(_ text:String) -> Int? {
        let bytes=text.utf8
        guard !bytes.isEmpty,bytes.count<=10 else {return nil}
        let sign=bytes.first==45 ? -1:1
        var value=0,whole=0,fraction=0,point=false
        for digit in bytes.dropFirst(bytes.first==43 || bytes.first==45 ? 1:0) {
            if digit==46 && !point {point=true;continue}
            guard (48...57).contains(digit) else {return nil}
            if point {fraction+=1} else {whole+=1}
            guard whole<=5,fraction<=3 else {return nil}
            value=10*value+Int(digit-48)
        }
        guard point ? fraction>0:whole>0 else {return nil}
        for _ in fraction..<3 {value*=10}
        return value<=12_500_000 ? sign*value:nil
    }

    static func text(mv:Double)->String {
        let value=String(mv)
        return value.hasSuffix(".0") ? String(value.dropLast(2)):value
    }
    let rising:Bool
    let splitPreset:TomicFrontPreset?
    init?(key:Int,preset:TomicFrontPreset,version:Int=TomicFrontPreset.current) {
        guard key>=0 else {return nil}
        let source=Int(pxieInputChannel(UInt64(key)))
        self.init(key:key,rangeMV:preset.range(source),version:version,receiver:true,preset:preset)
    }
    init?(key:Int,rangeMV:Int,version:Int=TomicFrontPreset.current,receiver:Bool=false,preset:TomicFrontPreset?=nil) {
        var x=PXIeSenseChoice(),pos=PXIeTomicPosition(),cfg=PXIeTomicPreset()
        let split=preset?.split==true
        guard let k=UInt64(exactly:key),let mv=UInt32(exactly:rangeMV),
              (111...TomicFrontPreset.current).contains(version),TomicProfile.allowsTestRange(rangeMV,version:version),
              receiver || pxieSenseKeyValid(k,UInt64(0x51600000+version-5)) != 0,
              pxieInputKeyValid(k,UInt64(0x51600000+version-5)) != 0,
              split ? (receiver && pxieInputFromSweep(k,UInt64(preset?.field ?? 0),UInt64(0x51600000+version-5),
                             &x,&pos,&cfg) != 0 && cfg.rangeMV==mv):pxieInputSetting(k,mv,&x,&pos) != 0,
              preset==nil || preset?.range(Int(x.input))==rangeMV,
              let selected=TomicPosition(Int(pos.first),Int(pos.second),acMask:Int(pos.acMask),loadMask:Int(pos.loadMask))
        else {return nil}
        splitPreset=split ? preset:nil
        held=selected
        self.key=key;self.rangeMV=rangeMV
        input=Int(x.input);levelUV=Int(x.levelUV);rising=x.rising==1
    }
    var hysteresis:InputHysteresis {InputHysteresis(rawValue:(key>>10)&3)!}
    var acMask:Int {(key>>24)&3}
    var loadMask:Int {key>>26}
    func statusLoad(version:Int)->Int {version>=172 ? loadMask:0}
    func statusProof(version:Int)->Int {
        let mask=statusLoad(version:version)
        return (0xc03^mask) | (mask==0 ? 0 : 0xc03<<16)
    }
    func armEvidence(commands:Int) -> Int {
        let latch=splitPreset.map {
            pxieTomicSweepProof(UInt32($0.field),UInt64(PXIeStampAPI),UInt32(acMask),UInt32(loadMask))
        } ?? pxieTomicHeldProof(UInt32(rangeMV),UInt32(acMask),UInt32(loadMask))
        return (commands+10+held.loadCount)|(Int(latch)<<16)
    }
    let held:TomicPosition
    var arguments:[String] {
        let suffix=held.centered ? Array(held.arguments.dropFirst(2)):held.arguments
        var args=[String(input),rising ? "rising":"falling",levelText]+suffix
        if let width=hysteresis.argument {args.append(width)}
        return args
    }
    private static func prefix(_ settings:TomicPosition,rangeMV:Int,preset pair:TomicFrontPreset?,version:Int)->Int? {
        if let pair,pair.split {
            guard version>=152,let held=settings.localKey(preset:pair.field,version:version) else {return nil}
            return held&0xfff0000
        }
        guard let width=UInt64(exactly:rangeMV) else {return nil}
        let preset=pxieTomicLivePreset(width,20)
        let key=pxieTomicManualKey(preset,Int32(settings.first),Int32(settings.second),
                                   UInt32(settings.acMask),UInt32(settings.loadMask))
        return key==0 ? nil:Int(key&0xfff0000)
    }
    static func request(rangeMV:Int,input:Int,rising:Bool,steps:Int,settings:TomicPosition = .zero,
                        hysteresis:InputHysteresis = .automatic,preset:TomicFrontPreset?=nil,
                        version:Int=TomicFrontPreset.current,receiver:Bool=true) -> Self? {
        guard (111...TomicFrontPreset.current).contains(version),TomicProfile.testRanges.contains(rangeMV),
              (0...1).contains(input),(-100...100).contains(steps),
              receiver || (settings == .zero && hysteresis == .automatic),
              let high=prefix(settings,rangeMV:rangeMV,preset:preset,version:version) else {return nil}
        let selector=pxieInputSetpoint(UInt32(rangeMV),Int32(steps),UInt32(input),rising ? 1:0,
                                        UInt64(0x51600000+version-5))
        guard selector != 0 else {return nil}
        return Self(key:Int(selector)|high|hysteresis.bits,rangeMV:rangeMV,version:version,
                    receiver:receiver,preset:preset)
    }
    // In full-rate receiver mode a unit is now 1/2000 of the selected
    // span. The wire key is identical to the earlier one every fifth unit.
    static func recordRequest(rangeMV:Int,input:Int,rising:Bool,steps:Int,settings:TomicPosition = .zero,
                              hysteresis:InputHysteresis = .automatic,preset:TomicFrontPreset?=nil,
                              version:Int=TomicFrontPreset.current) -> Self? {
        guard (111...TomicFrontPreset.current).contains(version),TomicProfile.testRanges.contains(rangeMV),
              (0...1).contains(input),(-500...500).contains(steps),
              let high=prefix(settings,rangeMV:rangeMV,preset:preset,version:version) else {return nil}
        let key=pxieRecordSetpoint(UInt32(rangeMV),Int32(steps),UInt32(input),rising ? 1:0,
                                   UInt64(0x51600000+version-5))
        guard key != 0 else {return nil}
        return Self(key:Int(key)|high|hysteresis.bits,rangeMV:rangeMV,version:version,receiver:true,preset:preset)
    }

    // Compatibility grid for integer-mV diagnostics and old recordings.
    static func choices(rangeMV:Int,version:Int=TomicFrontPreset.current,receiver:Bool=false,
                        acMask:Int=0,loadMask:Int=0,first:Int=0,second:Int=0,
                        hysteresis:InputHysteresis = .automatic,preset:TomicFrontPreset?=nil) -> [Self] {
        guard let settings=TomicPosition(first,second,acMask:acMask,loadMask:loadMask),
              receiver || (settings == .zero && hysteresis == .automatic),let high=prefix(settings,rangeMV:rangeMV,preset:preset,version:version) else {return []}
        let count=receiver ? PXIeInputGridCount:PXIeSenseGridCount
        return (0..<count).compactMap {
            Self(key:Int(pxieInputGridKey(UInt32($0)))|high|hysteresis.bits,rangeMV:rangeMV,version:version,receiver:receiver,preset:preset)
        }
    }
    static func decode(_ arguments:[String],preset:TomicFrontPreset,version:Int=TomicFrontPreset.current) -> Self? {
        guard let first=arguments.first,let source=Int(first),(0...1).contains(source) else {return nil}
        return decode(arguments,rangeMV:preset.range(source),receiver:true,preset:preset,version:version)
    }
    static func decode(_ arguments:[String],rangeMV:Int,receiver:Bool=false,preset:TomicFrontPreset?=nil,
                       version:Int=TomicFrontPreset.current) -> Self? {
        guard arguments.count==3 || (receiver && (4...8).contains(arguments.count)) else {return nil}
        var suffix=Array(arguments.dropFirst(3))
        let width=InputHysteresis.allCases.first(where:{$0.argument==suffix.last}) ?? .automatic
        if width != .automatic {suffix.removeLast()}
        let addsZero=suffix.first.map { Int($0)==nil } ?? false
        guard let settings=TomicPosition(arguments:addsZero ? ["0","0"]+suffix:suffix),
              TomicProfile.testRanges.contains(rangeMV),let channel=Int(arguments[0]),
              let uv=microvolts(arguments[2]),abs(uv)<=rangeMV*250 else {return nil}
        let unit=receiver ? rangeMV/2:rangeMV*5/2
        guard uv.isMultiple(of:unit) else {return nil}
        let choice=receiver
            ? recordRequest(rangeMV:rangeMV,input:channel,rising:arguments[1]=="rising",steps:uv/unit,
                            settings:settings,hysteresis:width,preset:preset,version:version)
            : request(rangeMV:rangeMV,input:channel,rising:arguments[1]=="rising",steps:uv/unit,
                      settings:settings,hysteresis:width,preset:preset,version:version,receiver:false)
        guard let choice,choice.levelUV==uv,choice.arguments==arguments else {return nil}
        return choice
    }
    static func stepUnits(rangeMV:Int,version:Int,receiver:Bool) -> Int {
        receiver && version>=159 ? 1:2*gridStep(rangeMV)
    }
    static func gridStep(_ rangeMV:Int) -> Int {
        rangeMV==50 ? 4 : rangeMV.isMultiple(of:200) ? 1:2
    }
    static func standard(_ card:String,rangeMV:Int) -> Self? {
        guard card=="A" || card=="B" else {return nil}
        // At 50 mVpp a 15% setting would require a half mV.
        // Choose +8 mV (16%), a unique integer-mV grid point.
        if rangeMV==50 {return Self(key:card=="A" ? 352:355,rangeMV:rangeMV)}
        return Self(key:card=="A" ? 9:12,rangeMV:rangeMV)
    }
}

struct SenseReport:Codable,Equatable {
    struct Point:Codable,Equatable {
        let us,raw,status:Int
    }
    let card,registryID,tableSHA256:String
    let meta:[UInt64]
    let rangeMV,key,input,levelMV:Int
    let rising:Bool
    let lowMV,highMV:Double
    let offsetDAC:[Int]
    let lowDAC,highDAC:Int
    let points:[Point]
    let fields:[String:Int]
    static let cache="sense-cache",command="sense-disconnected"
    static var invalid:ScopeError { ScopeError("Analog comparator quiet check, calibration or restore evidence is inconsistent") }

    // Both fixed receiver paths send the same requests before ARM
    // and after STOP. Recompute the serial budget from this board's table.
    static func budget(_ profile:TomicProfile,position:TomicPosition = .zero) throws -> (commands:Int,waitUS:Int,centers:[Int]) {
        var commands=21+4*position.loadCount,wait=32500+2000*position.loadCount,centers=[Int]()
        for i in 0...1 {
            let p=position.plan(profile,input:i)
            guard p.status==PXIeTomicOK,let cap=position.compensation(profile,input:i)
            else {throw SenseReport.invalid}
            centers.append(Int(p.offsetDAC))
            let bias=p.offsetDAC != 0x8000,vcap=cap.code != 0
            commands+=(bias ? 2:0)+(vcap ? 2:0)
            let change=(bias ? 30000:0)+(vcap ? 10000:0)
            for release:Int32 in [0,1] {
                wait+=Int(pxieTomicHeldWait(UInt32(profile.range(i)),UInt32(position.acMask),
                    UInt32(position.loadMask),UInt32(i),UInt32(change),release))
            }
        }
        return (commands,wait,centers)
    }

    static func decode(_ raw:[UInt64],profile:TomicProfile,choice:SenseChoice) throws -> Self {
        guard raw.count==PXIeSenseWords,raw[0]==profile.api,raw[0]==UInt64(PXIeStampAPI),
              raw[1] != 0,profile.registryID=="0x"+String(raw[1],radix:16),
              ["A","B"].contains(profile.card),profile.testRangeMV==choice.rangeMV,
              let trigger=profile.sensePlan(key:choice.key)
        else {throw invalid}
        func lo(_ i:Int)->Int { Int(UInt32(truncatingIfNeeded:raw[i])) }
        func hi(_ i:Int)->Int { Int(raw[i]>>32) }
        func half(_ i:Int,_ j:Int)->Int {Int(raw[i]>>(16*j)&65535)}
        guard lo(2)==choice.key,hi(2)==profile.testPresetField,lo(5)==0x7d7f,hi(5)&0x100==0,
              half(3,2)==trigger.lowDAC,half(3,3)==trigger.highDAC,
              (PXIeSenseSamples...PXIeSenseSamples+127).contains(hi(6)),
              raw[14]>>48==0,raw[15]>>48==0 else {throw invalid}
        let (commands,wait,centers)=try Self.budget(profile)
        guard centers[0]==half(3,0),centers[1]==half(3,1),
              centers[choice.input]==trigger.offsetDAC,lo(7)==commands,lo(4)==2*commands+8,
              hi(4)==wait, hi(7)<=PXIeStreamDeadlineUS+200000 else { throw invalid }
        var points=[Point]()
        for i in 0..<PXIeSenseSamples {
            let p=Point(us:hi(8+i),raw:lo(8+i),status:half(14+i/3,i%3))
            guard p.status&0x100==0,p.us<PXIeSenseLimitUS,(64..<PXIeCrossStride).contains(p.raw),
                  p.raw%8==0 else {throw invalid}
            if let prev=points.last {
                guard p.us>=prev.us+PXIeSenseSpacingUS,p.raw>prev.raw else {throw invalid}
            }
            points.append(p)
        }
        guard choice.levelUV.isMultiple(of:1000),let end=points.last,hi(7)>=wait+end.us,lo(6)<PXIeCrossStride,
              lo(6)==0 || (lo(6)>=end.raw && lo(6)%8==0) else {throw invalid}
        let fields=["SenseReady":1,"SenseFailure":0,"SenseStage":10,"SenseFlags":lo(5),
                    "SenseReturned":1,"SenseAt":0,"SenseObserved":0,"SenseKey":lo(2),
                    "SenseRangeMV":choice.rangeMV,"SensePointCount":points.count,"SensePolls":hi(6),
                    "SenseState":5,"SenseStopped":1,"SenseAfterRecords":0,"SenseAfterRaw":lo(6),
                    "SenseSerialWrites":lo(4),"SenseCommands":commands,"SenseWaitUS":wait,
                    "SenseElapsedUS":hi(7),"SenseStatus":hi(5),"SenseMask":65535]
        return Self(card:profile.card,registryID:profile.registryID,tableSHA256:profile.sha256,meta:raw,
                    rangeMV:choice.rangeMV,key:choice.key,input:choice.input,levelMV:choice.levelUV/1000,
                    rising:choice.rising,lowMV:trigger.lowV*1000,highMV:trigger.highV*1000,offsetDAC:centers,
                    lowDAC:Int(trigger.lowDAC),highDAC:Int(trigger.highDAC),points:points,fields:fields)
    }

    func verified(_ profile:TomicProfile,choice:SenseChoice,probe:[String:Int]) -> Bool {
        probe["AnalogBandwidthMHz"]==profile.testBandMHz &&
        fields.allSatisfy { probe[$0.key]==$0.value } && Self.published(probe) &&
        (try? Self.decode(meta,profile:profile,choice:choice))==self
    }
    // Registry commands count both directions. Reconstruct all legal
    // combinations of bias and compensation writes on the two inputs.
    static func validBudget(_ rangeMV:Int,_ commands:Int,_ us:Int) -> Bool {
        guard TomicProfile.testRanges.contains(rangeMV) else {return false}
        let costs=[0,10000,30000,40000].map {Int(pxieTomicTransitionUS(UInt32(rangeMV),UInt32($0)))}
        for mask in 0..<16 where commands==21+2*mask.nonzeroBitCount {
            if us==32500+2*(costs[mask&3]+costs[mask>>2]) {return true}
        }
        return false
    }
    static func published(_ p:[String:Int]) -> Bool {
        guard p.keys.filter({$0.hasPrefix("Sense")}).count==26,
              let key=p["SenseKey"],let mv=p["AnalogRangeMV"],p["SenseRangeMV"]==mv,
              SenseChoice(key:key,rangeMV:mv,version:p["ProbeVersion"] ?? TomicFrontPreset.current) != nil,
              p["SenseReady"]==1,p["SenseFailure"]==0,p["SenseStage"]==10,p["SenseFlags"]==0x7d7f,
              p["SenseReturned"]==1,p["SenseAt"]==0,p["SenseObserved"]==0,p["SenseMask"]==65535,
              p["SenseState"]==5,p["SenseStopped"]==1,p["SenseAfterRecords"]==0,
              p["SensePointCount"]==PXIeSenseSamples, let polls=p["SensePolls"],
              (PXIeSenseSamples...PXIeSenseSamples+127).contains(polls),
              let bytes=p["SenseAfterRaw"],(0..<PXIeCrossStride).contains(bytes),bytes%8==0,
              let commands=p["SenseCommands"],(21...29).contains(commands),commands%2==1,
              p["SenseSerialWrites"]==2*commands+8,let status=p["SenseStatus"],
              UInt32(exactly:status) != nil,status&0x100==0,
              let wait=p["SenseWaitUS"],validBudget(mv,commands,wait),
              let us=p["SenseElapsedUS"],(wait+10000...PXIeStreamDeadlineUS+200000).contains(us),
              [0,2,0x4000].contains(p["SenseRXBefore"] ?? -1),
              (1...PXIeStreamMaxReads).contains(p["SenseReads"] ?? -1),
              (2*commands+8...PXIeStreamMaxWrites).contains(p["SenseWrites"] ?? -1)
        else {return false}
        return ["SenseRXActive","SenseRXAfter"].allSatisfy { (0..<Int(UInt32.max)).contains(p[$0] ?? -1) }
    }

    static func count(_ pair:[[String:Int]]) -> Int? {
        guard pair.count==2 else {return nil}
        var n=0
        for (i,row) in pair.enumerated() where row.keys.contains(where:{$0.hasPrefix("Sense")}) {
            guard i==n,published(row) else {return nil}
            n+=1
        }
        if n==0 {return 0}
        var base=pair.map { $0.filter { !$0.key.hasPrefix("Sense") } }
        if n==2 {
            for i in base.indices {
                guard [2,3].contains(base[i]["Recheck"] ?? -1) else {return nil}
                base[i]["Recheck"]=2
            }
        }
        return mayBegin(base) ? n:nil
    }
    static func readyForLocal(_ pair:[[String:Int]]) -> Bool {
        TomicTrimReport.count(pair)==2 && AnalogTest.bothPrepared(pair) &&
        pair.allSatisfy { p in
            p["ProbeVersion"]==Int(PXIeStampAPI)-0x51600000+5 && p["PatternMatched"]==1 &&
            p["PatternCount"]==96 && p["PatternRestored"]==1 && p["PatternFailure"]==0 &&
            TomicFrontPreset(snapshot:p) != nil
        }
    }
    private static func mayBegin(_ pair:[[String:Int]]) -> Bool {
        readyForLocal(pair) && !pair.contains(where:{$0["AnalogSweep"] != nil})
    }
    static func next(_ pair:[[String:Int]]) -> String? {
        guard let n=count(pair),n<2 else {return nil}
        if n==0 {return mayBegin(pair) ? "A":nil}
        return "B"
    }
}
