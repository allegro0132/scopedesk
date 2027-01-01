import Foundation

/// The receiver reports its live state. A zero mux readback is meaningful
/// only with that state and a driver that checks the command and return.
enum TomicInputRoute {
    static func valid(_ input:Int,_ mux:Int,version:Int)->Bool {
        input==0x46 && (mux==0x6000f || (version>=192 && version<=TomicFrontPreset.current && mux==0))
    }
}

/// Each step places the vertical center at 1/32 of the selected span.
/// The inputs can differ. Only the normalized position crosses DriverKit.
struct TomicPosition:Equatable,Hashable {
    let first,second,acMask,loadMask:Int
    static let zero=Self(0,0)!
    init?(_ first:Int,_ second:Int,acMask:Int=0,loadMask:Int=0) {
        guard (-4...4).contains(first), (-4...4).contains(second), (0...3).contains(acMask),
              (0...3).contains(loadMask) else {return nil}
        self.first=first
        self.second=second
        self.acMask=acMask
        self.loadMask=loadMask
    }
    // A fixed pair of input settings. Coupling can vary by input and round.
    static let acNames=["","ac0","ac1","ac01"]
    static let loadNames=["","50r0","50r1","50r01"]
    var loadCount:Int { loadMask.nonzeroBitCount }
    var impedanceOhms:[Int] { (0...1).map { loadMask & (1 << $0) == 0 ? 1_000_000:50 } }
    func bandwidthMHz(_ qualifiedMHz:Int)->[Int] {
        impedanceOhms.map { $0==50 && qualifiedMHz==300 ? 500:qualifiedMHz }
    }
    var coupling:[String] { (0...1).map { acMask & (1 << $0) == 0 ? "DC":"AC" } }
    var centered:Bool { first==0 && second==0 }
    init?(arguments:[String]) {
        if arguments.isEmpty {self = .zero;return}
        guard (2...4).contains(arguments.count),
              let a=Int(arguments[0]),let b=Int(arguments[1]) else {return nil}
        let ac=Self.acNames.firstIndex(of:arguments.dropFirst(2).first ?? "") ?? 0
        let term=Self.loadNames.firstIndex(of:arguments.last ?? "") ?? 0
        guard let choice=Self(a,b,acMask:ac,loadMask:term),choice.arguments==arguments else {return nil}
        self=choice
    }
    var arguments:[String] {
        if self == .zero {return []}
        var result=[String(first),String(second)]
        if acMask != 0 { result.append(Self.acNames[acMask]) }
        if loadMask != 0 { result.append(Self.loadNames[loadMask]) }
        return result
    }
    init?(key:Int,preset:Int,version:Int) {
        var p=PXIeTomicPosition()
        guard let raw=UInt64(exactly:key), (116...Int(PXIeStampAPI)-0x51600000+5).contains(version),
              pxieTomicManualPosition(raw,UInt64(0x51600000+version-5),&p) != 0, p.preset==preset else {return nil}
        self.init(Int(p.first),Int(p.second),acMask:Int(p.acMask),loadMask:Int(p.loadMask))
    }
    func key(preset:Int,version:Int)->Int? {
        guard let field=UInt32(exactly:preset) else {return nil}
        let raw=Int(pxieTomicManualKey(field,Int32(first),Int32(second),UInt32(acMask),UInt32(loadMask)))
        guard Self(key:raw,preset:preset,version:version)==self else {return nil}
        return raw
    }
    // Accept different spans only on paths which validate both relays.
    func ringKey(preset:Int,version:Int)->Int? {
        guard let field=UInt32(exactly:preset), (116...TomicFrontPreset.current).contains(version) else {return nil}
        let raw=pxieTomicRingKey(field,Int32(first),Int32(second),UInt32(acMask),UInt32(loadMask))
        var p=PXIeTomicPosition()
        guard raw != 0,pxieTomicRingPosition(UInt64(raw),UInt64(0x51600000+version-5),&p) != 0,
              p.preset==field,p.first==first,p.second==second,p.acMask==acMask,p.loadMask==loadMask else {return nil}
        return Int(raw)
    }
    init?(local key:Int,preset:Int,version:Int) {
        var p=PXIeTomicPosition()
        guard let raw=UInt64(exactly:key),(116...TomicFrontPreset.current).contains(version),
              pxieTomicLocalPosition(raw,UInt64(0x51600000+version-5),&p) != 0,
              p.preset==preset else {return nil}
        self.init(Int(p.first),Int(p.second),acMask:Int(p.acMask),loadMask:Int(p.loadMask))
    }
    func localKey(preset:Int,version:Int)->Int? {
        guard let field=UInt32(exactly:preset) else {return nil}
        let raw=Int(pxieTomicRingKey(field,Int32(first),Int32(second),UInt32(acMask),UInt32(loadMask)))
        guard Self(local:raw,preset:preset,version:version)==self else {return nil}
        return raw
    }
    // The listener may only select its own prequalified range and filter.
    // Its compact legacy selector is reserved for high-Z DC at zero.
    static func listener(_ value:UInt64,preset:Int,version:Int) -> Self? {
        guard (127...TomicFrontPreset.current).contains(version),
              preset<Int(PXIeDualPresetBase) || version>=153,
              let key=Int(exactly:value),let result=Self(local:key,preset:preset,version:version),
              version>=145 || result == .zero else {return nil}
        return result
    }
    func listenerKey(preset:Int,version:Int)->Int? {
        guard let raw=localKey(preset:preset,version:version),version>=143,
              Self.listener(UInt64(raw),preset:preset,version:version)==self else {return nil}
        return raw
    }
    var listenerArguments:[String] { self == .zero ? []:["B"]+arguments }
    func offsetMV(_ input:Int,rangeMV:Int)->Double {
        Double(rangeMV)*Double(input==0 ? first:second)/32
    }
    func compensation(_ profile:TomicProfile,input:Int)->TomicCompensation? {
        guard input==0 || input==1 else {return nil}
        var setting=profile.disconnected(input:input)
        setting.ohm=impedanceOhms[input]
        return setting.compensation(profile)
    }
    func plan(_ profile:TomicProfile,input:Int)->PXIeTomicPlan {
        guard input==0 || input==1 else {return PXIeTomicPlan()}
        if loadMask != 0 {
            // Local 50 Ω records predate the equivalent stream setting.
            let selected=profile.split ? ringKey(preset:profile.testPresetField,version:profile.version):
                key(preset:profile.testPresetField,version:profile.version)
            guard selected != nil else {return PXIeTomicPlan()}
            if impedanceOhms[input]==50 {
                var p=PXIeTomicPlan()
                let valid=profile.data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
                    pxieTomicTerminatedInput(bytes.bindMemory(to:UInt8.self).baseAddress,bytes.count,
                        UInt32(input),UInt32(profile.range(input)),UInt32(profile.filter(input)),
                        UInt32((acMask>>input)&1),Int32(input==0 ? first:second),&p)
                }
                return valid==1 ? p:PXIeTomicPlan()
            }
        }
        if centered {return profile.disconnected(input:input).plan(profile)}
        let range=profile.range(input)
        let target=offsetMV(input,rangeMV:range)/1000
        let p=profile.data.withUnsafeBytes { (data:UnsafeRawBufferPointer) in
            pxieTomicFront(data.bindMemory(to:UInt8.self).baseAddress,data.count,UInt32(input),1000000,0,
                           UInt32(profile.filter(input)),UInt32(range),target,1,0)
        }
        let span=Double(range)/1000
        guard p.status==PXIeTomicOK,p.adc==2*input,p.bandMHz==profile.band(input),
              p.actualRange>=0.75*span,p.actualRange<=1.25*span,
              abs(p.actualOffset-target)<=span*0.001,(8192...57344).contains(p.offsetDAC)
        else {return PXIeTomicPlan()}
        return p
    }
}

/// Ordered A/B front-end choices for an overlapping stream. In the
/// command spelling, a missing board always means its verified DC center.
/// PXI_Trig0 listeners must carry the exact selection even if their own
/// voltage spans differ. Bind the 1/400 units to A only during preflight.
struct DuoLevel:Equatable,Hashable {
    let key:Int
    var input:Int {key&1}
    var rising:Bool {key&2==0}
    var steps:Int {((key>>2)&255)-100}
    var width:Int {(key>>10)&3}
    var arguments:[String] {
        [String(input),rising ? "rising":"falling",String(steps),Self.widths[width]]
    }
    private static let widths=["auto","h1","h5","h10"]
    init?(key:Int) {
        // Check the normalized envelope without assuming A's real span.
        guard let raw=UInt64(exactly:key),PXIeDuoRelativeInput(raw,1000,UInt64(PXIeStampAPI)) != 0 else {return nil}
        self.key=key
    }
    init?(input:Int,rising:Bool,steps:Int,width:Int) {
        guard let ch=UInt32(exactly:input),let step=Int32(exactly:steps),let w=UInt32(exactly:width) else {return nil}
        self.init(key:Int(PXIeDuoRelativeKey(ch,rising ? 1:0,step,w)))
    }
    init?(arguments:[String]) {
        guard arguments.count==4,let ch=Int(arguments[0]),let step=Int(arguments[2]),
              let width=Self.widths.firstIndex(of:arguments[3]),
              let choice=Self(input:ch,rising:arguments[1]=="rising",steps:step,width:width),
              arguments==choice.arguments else {return nil}
        self=choice
    }
}

/// A's selected slope, physical setpoint and width, independent of the
/// old millivolt encoding. An automatic width has no explicit request.
struct DuoSetpoint:Equatable {
    let input,levelUV:Int
    let rising:Bool
    let widthMV:Double?
    let relativeInput:Int?
    init?(key:Int,preset:Int,api:UInt64,held:Int=0) {
        guard let token=UInt64(exactly:key),let field=UInt64(exactly:preset),let tag=UInt64(exactly:held),
              PXIeDuoGatePositions(UInt64(PXIeDuoGateTag(1,field,token,api)),tag,api) != 0 else {return nil}
        let relative=PXIeDuoRelativeInput(token,field,api) | (UInt32(tag)<<16)
        var cfg=PXIeTomicPreset()
        if relative != 0 {
            var c=PXIeSenseChoice(),center=PXIeTomicPosition()
            guard pxieInputFromSweep(UInt64(relative),field,api,&c,&center,&cfg) != 0 else {return nil}
            input=Int(c.input)
            rising=c.rising != 0
            levelUV=Int(c.levelUV)
            let pct=pxieInputHysteresisPercent(UInt64(relative))
            widthMV=pct==0 ? nil:Double(cfg.rangeMV)*Double(pct)/100
            relativeInput=Int(relative)
        } else {
            let internalKey=Int(PXIeDuoStepChoice(token))
            guard let c=FullTriggerChoice(key:internalKey==0 ? key:internalKey),
                  pxieTomicPreset(UInt64(pxieTomicSweepMember(field,api,UInt32(c.input))),api,&cfg) != 0 else {return nil}
            input=c.input
            rising=c.rising
            levelUV=c.levelMV*1000
            let width=pxieTomicFullWidthMV(api,cfg.rangeMV)
            widthMV=width==0 ? nil:Double(width)
            relativeInput=nil
        }
    }
}

/// Explicit disconnected self-test. The step and a passive edge with
/// the same thresholds must never share a selector or a command token.
struct DuoStep:Equatable,Hashable {
    static let token="20s-pxi0-step"
    let edge:FullTriggerChoice
    var key:Int {0x2000 | edge.key}
    var arguments:[String] {[Self.token,String(edge.input),edge.rising ? "rising":"falling"]}
    init?(input:Int,rising:Bool) {
        guard let point=FullTriggerChoice(input:input,rising:rising,levelMV:rising ? -40:40),
              PXIeDuoStepChoice(UInt64(0x2000 | point.key))==point.key else {return nil}
        edge=point
    }
    init?(arguments:[String]) {
        guard arguments.count==3,let ch=Int(arguments[1]),
              let result=Self(input:ch,rising:arguments[2]=="rising"),
              arguments==result.arguments else {return nil}
        self=result
    }
}

struct DuoPositions:Equatable {
    let a,b:TomicPosition
    static let zero=Self(.zero,.zero)
    init(_ a:TomicPosition,_ b:TomicPosition) { self.a=a; self.b=b }

    init?(arguments:[String]) {
        var parts=arguments[...]
        func take(_ board:String)->TomicPosition? {
            guard parts.first==board else {return .zero}
            parts=parts.dropFirst()
            let tail=parts.prefix(while:{$0 != "B"})
            parts=parts.dropFirst(tail.count)
            guard !tail.isEmpty else {return nil}
            return TomicPosition(arguments:Array(tail))
        }
        guard let a=take("A"),let b=take("B"),parts.isEmpty else {return nil}
        self.init(a,b)
        guard self.arguments==arguments else {return nil}
    }
    static let sharedSeconds=[20,150,900]
    static func startToken(_ seconds:Int)->String {String(seconds)+"s-pxi0"}
    static func gateToken(_ seconds:Int)->String {startToken(seconds)+"-edge"}

    static func levelToken(_ seconds:Int)->String {startToken(seconds)+"-level"}

    static func capture(_ arguments:[String],conditioned:Bool) -> (Int,Self,Bool,FullTriggerChoice?,DuoLevel?,DuoStep?)? {
        if arguments.first==DuoStep.token {
            guard conditioned,let step=DuoStep(arguments:arguments) else {return nil}
            return (20,.zero,true,nil,nil,step)
        }
        if let duration=sharedSeconds.first(where:{arguments.first==levelToken($0)}) {
            guard conditioned,let level=DuoLevel(arguments:Array(arguments.dropFirst().prefix(4))),
                  let paths=DuoPositions(arguments:Array(arguments.dropFirst(5))) else {return nil}
            return (duration,paths,true,nil,level,nil)
        }
        if let duration=sharedSeconds.first(where:{arguments.first==gateToken($0)}) {
            guard conditioned,let edge=FullTriggerChoice(arguments:Array(arguments.dropFirst())) else {return nil}
            return (duration,.zero,true,edge,nil,nil)
        }
        guard let (seconds,paths,start)=request(arguments,conditioned:conditioned) else {return nil}
        return (seconds,paths,start,nil,nil,nil)
    }
    /// A numeric duration never selects a backplane output. The new
    /// form occupies the same slot and binds the fixed duration too.
    static func request(_ arguments:[String],conditioned:Bool) -> (Int,Self,Bool)? {
        let duration=sharedSeconds.first(where:{arguments.first==startToken($0)})
        let normalized=duration.map{[String($0)+"s"]+arguments.dropFirst()} ?? arguments
        guard let (seconds,paths)=decode(normalized,conditioned:conditioned) else {return nil}
        return (seconds,paths,duration != nil)
    }

    /// Legacy 8 s requests omit the duration, all other modes use one
    /// canonical token before any per-card settings.
    static func decode(_ arguments:[String],conditioned:Bool) -> (Int,Self)? {
        var seconds=8,parts=arguments[...]
        if let token=parts.first,token.hasSuffix("s") {
            guard ["4s","10s","16s","20s","30s","40s","45s","60s","120s","150s","180s","300s","900s"].contains(token),
                  let value=Int(token.dropLast()) else {return nil}
            seconds=value
            parts=parts.dropFirst()
        }
        guard conditioned || parts.isEmpty,let paths=Self(arguments:Array(parts)) else {return nil}
        return (seconds,paths)
    }

    var arguments:[String] { (a == .zero ? []:["A"]+a.arguments)+b.listenerArguments }
    subscript(_ index:Int)->TomicPosition {
        precondition(index==0 || index==1)
        return index==0 ? a:b
    }
    func valid(_ boards:[[String:Int]],version:Int)->Bool {
        guard boards.count==2,version>=146 || self == .zero else {return false}
        return boards.indices.allSatisfy { i in
            guard let preset=TomicFrontPreset(snapshot:boards[i]),boards[i]["ProbeVersion"]==version
            else {return false}
            return self[i].ringKey(preset:preset.field,version:version) != nil
        }
    }
}

/// A single selector describes both channels on this card. The range
/// and filter are never sent as separate hardware transactions.
struct TomicFrontPreset:Equatable,Hashable {
    static let bands=[20,175,300]
    static let current=Int(PXIeStampAPI)-0x51600000+5
    let field:Int,rangeMV:Int,bandMHz:Int,range1MV:Int,band1MHz:Int
    var split:Bool {rangeMV != range1MV || bandMHz != band1MHz}
    func range(_ i:Int)->Int {i==1 ? range1MV:rangeMV}
    func band(_ i:Int)->Int {i==1 ? band1MHz:bandMHz}
    func filter(_ i:Int)->Int {band(i)==300 ? 0:band(i)}
    var fields:[String:Int] {
        if !split {return ["AnalogRangeMV":rangeMV,"AnalogBandwidthMHz":bandMHz]}
        return ["AnalogSweep":field,"AnalogRange0MV":rangeMV,"AnalogBandwidth0MHz":bandMHz,
                "AnalogRange1MV":range1MV,"AnalogBandwidth1MHz":band1MHz]
    }
    static let splitFields=["AnalogSweep","AnalogRange0MV","AnalogBandwidth0MHz","AnalogRange1MV","AnalogBandwidth1MHz"]
    init?(encoded:UInt64,api:UInt64) {
        var value=PXIeTomicPreset(),other=PXIeTomicPreset()
        let old=api<0x5160005f,key=old ? 1000:encoded
        guard !old || encoded==0,
              pxieTomicPreset(UInt64(pxieTomicSweepMember(key,api,0)),api,&value) != 0,
              pxieTomicPreset(UInt64(pxieTomicSweepMember(key,api,1)),api,&other) != 0 else {return nil}
        field=Int(encoded)
        rangeMV=Int(value.rangeMV)
        bandMHz=Int(value.bandMHz)
        range1MV=Int(other.rangeMV)
        band1MHz=Int(other.bandMHz)
    }
    init?(rangeMV:Int,bandMHz:Int,version:Int=current,second:Self?=nil) {
        guard (89...Self.current).contains(version),
              let mv=UInt64(exactly:rangeMV),let band=UInt64(exactly:bandMHz) else {return nil}
        let api=UInt64(0x51600000+version-5)
        var key=version>=114 ? UInt64(pxieTomicLivePreset(mv,band)):version>=100 ? mv:0
        if let y=second {
            guard version>=149,!y.split,y.field>0,UInt64(y.field) != key else {return nil}
            key=UInt64(pxieTomicSweepKey(key,UInt64(y.field),api))
        }
        self.init(encoded:key,api:api)
        guard self.rangeMV==rangeMV,self.bandMHz==bandMHz,split==(second != nil),
              range1MV==(second?.rangeMV ?? rangeMV),band1MHz==(second?.bandMHz ?? bandMHz)
        else {return nil}
    }
    init?(snapshot p:[String:Int]) {
        guard let version=p["ProbeVersion"],(89...Self.current).contains(version) else {return nil}
        if Self.splitFields.contains(where:{p[$0] != nil}) {
            guard p["AnalogRangeMV"]==nil,p["AnalogBandwidthMHz"]==nil,
                  let raw=p["AnalogSweep"],let key=UInt64(exactly:raw) else {return nil}
            self.init(encoded:key,api:UInt64(0x51600000+version-5))
            guard split,fields.allSatisfy({p[$0.key]==$0.value}) else {return nil}
            return
        }
        guard (version>=100)==(p["AnalogRangeMV"] != nil),
              (version>=114)==(p["AnalogBandwidthMHz"] != nil) else {return nil}
        self.init(rangeMV:p["AnalogRangeMV"] ?? 1000,
                  bandMHz:p["AnalogBandwidthMHz"] ?? TomicProfile.testBandwidthMHz(version:version),
                  version:version)
    }
}

// A table-only value. The automatic DAC sentinel is never an applied code.
// The NI phase builder rounds 10^18 / slope to integer attoseconds.
struct TomicClockPhase: Equatable {
    let zero: Int
    let slope: Double
    let stepAS: Int

    init?(numeric:Data) {
        guard numeric.count == CalibrationReport.bytes else {return nil}
        let (s,z) = numeric.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            (UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:8120,as:UInt32.self)),
             UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:8124,as:UInt32.self)))
        }
        slope = Double(Float(bitPattern:s))
        guard slope.isFinite, slope>0, z>0, z<UInt16.max else {return nil}
        let step = (1e18/slope + 0.5).rounded(.towardZero)
        guard let count = UInt32(exactly:step), count>0 else {return nil}
        zero = Int(z)
        stepAS = Int(count)
    }
}

/// Immutable mode 4 numeric view (two enabled inputs, unity probe).
/// Archived profiles check their original stamps and are used only for replay.
struct TomicProfile {
    let card: String
    let registryID: String
    let sha256: String
    fileprivate let data: Data
    let api: UInt64
    let version: Int

    init?(_ report: CalibrationReport, card: String, registryID: String, use: CalibrationReport.Use = .live) {
        guard report.card == card, report.registryID == registryID,
              report.valid(for:use), let data = report.numeric, let hash = report.sha256 else { return nil }
        version=report.version
        api=UInt64(0x51600000+report.version-5)
        self.card = card
        self.registryID = registryID
        self.data = data
        sha256 = hash
    }

    // Independent of draft previews. Archived captures retain the actual
    // row selected at capture, including the wideband v89–97 route.
    static func testBandwidthMHz(version:Int) -> Int { version>=98 ? 20:300 }
    private var qualifiedPreset:TomicFrontPreset?
    var testBandMHz:Int { qualifiedPreset?.bandMHz ?? Self.testBandwidthMHz(version:version) }
    var testFilterMHz:Int { testBandMHz==300 ? 0:testBandMHz }
    var testPresetField:Int { qualifiedPreset?.field ?? (version>=100 ? 1000:0) }
    /// Factory row for all four cores on this input. The DAC is the one
    /// the two-input plan has already selected and the driver has written.
    func oneChannelScale(input i:Int,offsetDAC:Int)->CenteredLevels.Scale? {
        guard i==0 || i==1,let dac=UInt32(exactly:offsetDAC) else {return nil}
        var span=0.0,zero=0.0
        let valid=data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
            pxieTomicOneScale(bytes.bindMemory(to:UInt8.self).baseAddress,bytes.count,UInt32(i),
                UInt32(filter(i)),UInt32(range(i)),dac,&span,&zero)
        }
        guard valid==1,span.isNormal,span>0,zero.isFinite else {return nil}
        return CenteredLevels.Scale(input:i,columns:OneChannel.order,offsetDAC:offsetDAC,
                                    mvPerCode:1000*span/1024,zeroMV:1000*zero)
    }
    // The disconnected test is pinned by the front-end report. A draft
    // preview cannot change a range already qualified on the card.
    static let testRanges = [50,100,200,500,1000,2000,5000,10000,20000,50000]
    static func spanV(_ rangeMV:Int)->String {
        (Double(rangeMV)/1000).formatted(.number.precision(.fractionLength(0...3)))
    }
    static func allowsTestRange(_ mv:Int,version:Int) -> Bool {
        switch mv {
        case 20000,50000: return version>=135
        case 50: return version>=130
        case 100,200,500: return version>=126
        case 1000: return true
        case 10000: return version>=100
        case 2000,5000: return version>=103
        default: return false
        }
    }
    var testRangeMV:Int { qualifiedPreset?.rangeMV ?? 1000 }
    var split:Bool {qualifiedPreset?.split==true}
    func range(_ i:Int)->Int {qualifiedPreset?.range(i) ?? testRangeMV}
    func band(_ i:Int)->Int {qualifiedPreset?.band(i) ?? testBandMHz}
    func filter(_ i:Int)->Int {band(i)==300 ? 0:band(i)}
    func excursion(_ i:Int)->Double {Double(range(i))/8000}
    var excursionV:Double { Double(testRangeMV)/8000 }
    func forTest(_ mv:Int?,bandMHz:Int?=nil) -> Self? {
        guard let mv else {return nil}
        return qualified(TomicFrontPreset(rangeMV:mv,bandMHz:bandMHz ?? testBandMHz,version:version))
    }
    func qualified(_ preset:TomicFrontPreset?) -> Self? {
        guard let preset,qualifiedPreset==nil || qualifiedPreset==preset,
              TomicFrontPreset(encoded:UInt64(preset.field),api:api)==preset else {return nil}
        var selected=self
        selected.qualifiedPreset=preset
        return selected
    }
    func disconnected(input:Int,offsetV:Double=0,rising:Bool=true,levelV:Double=0) -> Choice {
        Choice(input:input,bandMHz:filter(input),rangeMV:range(input),offsetV:offsetV,rising:rising,levelV:levelV)
    }

    var clockPhase: TomicClockPhase? { TomicClockPhase(numeric:data) }

    var tdc: ClosedRange<Int>? {
        var value=PXIeTomicTDC()
        let valid=data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            pxieTomicTDC(raw.bindMemory(to:UInt8.self).baseAddress,raw.count,&value)
        }
        guard valid != 0 else { return nil }
        return Int(value.minCode)...Int(value.maxCode)
    }

    /// Numeric hint for the normal analog route. The hardware record stays
    /// in group indices even when this field is available.
    func timing(input: Int, rising: Bool, divisor: Int) -> PXIeTomicTiming? {
        guard let ch=UInt32(exactly:input), let d=UInt32(exactly:divisor) else { return nil }
        var value=PXIeTomicTiming()
        let valid=data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            pxieTomicTiming(raw.bindMemory(to:UInt8.self).baseAddress,raw.count,ch,rising ? 1:0,d,&value)
        }
        return valid != 0 ? value:nil
    }

    func converter(_ adc: Int) -> TomicConverterTrim? {
        guard let index = UInt32(exactly:adc) else { return nil }
        var trim=PXIeTomicTrim()
        let valid = data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            pxieTomicTrim(raw.bindMemory(to:UInt8.self).baseAddress,raw.count,index,&trim)
        }
        guard valid != 0 else { return nil }
        return TomicConverterTrim(adc:adc, offset:Int(trim.offset), gain:Int(trim.gain), phase:Int(trim.phase))
    }

    /// Preview both physical paths on the same board. The inactive trigger
    /// fields of the peer have no effect, including its previous direction.
    func combined(_ first: Choice, _ second: Choice, source: Int) -> PXIeTomicSetup? {
        guard first.input==0, second.input==1, (0...1).contains(source),
              let a=first.inputSettings, let b=second.inputSettings else { return nil }
        let edge = source==0 ? first:second
        return data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
            pxieTomicSetup(bytes.bindMemory(to:UInt8.self).baseAddress,bytes.count,a,b,
                           UInt32(source),edge.rising ? 1:0,edge.levelV)
        }
    }

    struct Choice: Equatable {
        var input = 0
        var ohm = 1_000_000
        var ac = false
        var bandMHz = 0
        var rangeMV = 1000
        var offsetV = 0.0
        var rising = true
        var levelV = 0.0

        fileprivate var inputSettings: PXIeTomicInput? {
            guard let z=UInt32(exactly:ohm), let f=UInt32(exactly:bandMHz),
                  let mv=UInt32(exactly:rangeMV) else { return nil }
            return PXIeTomicInput(ohm:z, ac:ac ? 1:0, filterMHz:f, rangeMV:mv, offsetV:offsetV)
        }

        // R 0x941aa resolves all 198 mode-4, 1 MΩ AC references to
        // their DC numeric cells. The coupling relay remains an AC choice.
        var sharedACRow: Bool { ac && ohm == 1_000_000 }

        var ranges: [Int] {
            (Channel.offsets[ohm] ?? [:]).keys.map { Int(($0 * 1000).rounded()) }.sorted()
        }
        var maxOffsetV: Double {
            Channel.offsets[ohm]?[Double(rangeMV)/1000] ?? 0
        }
        mutating func selectImpedance(_ value: Int) {
            ohm = value
            if !ranges.contains(rangeMV) { rangeMV = 1000 }
            offsetV = 0
            levelV = 0
        }

        /// The setting identifies a table row. Edited offset and level are
        /// checked separately by plan(), so they cannot hide table warnings.
        func issues(_ profile: TomicProfile) -> Int {
            guard let ch=UInt32(exactly:input), let z=UInt32(exactly:ohm),
                  let filter=UInt32(exactly:bandMHz), let span=UInt32(exactly:rangeMV)
            else { return Int(PXIeHealthSelection) }
            return profile.data.withUnsafeBytes { (b:UnsafeRawBufferPointer) in
                Int(pxieTomicHealth(b.bindMemory(to:UInt8.self).baseAddress,b.count,
                                    ch,z,ac ? 1:0,filter,span,rising ? 1:0))
            }
        }

        func compensation(_ profile: TomicProfile) -> TomicCompensation? {
            guard let ch=UInt32(exactly:input), let z=UInt32(exactly:ohm), let span=UInt32(exactly:rangeMV),
                  [0,20,175].contains(bandMHz) else { return nil }
            var cap=PXIeTomicCompensation()
            let valid = profile.data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                pxieTomicCompensation(raw.bindMemory(to:UInt8.self).baseAddress,raw.count,ch,z,span,&cap)
            }
            guard valid != 0, let code=UInt16(exactly:cap.code) else { return nil }
            return TomicCompensation(offset:Int(cap.offset),keyMV:Int(cap.keyMV),code:code)
        }

        func plan(_ profile: TomicProfile) -> PXIeTomicPlan {
            guard let channel = UInt32(exactly:input), let z = UInt32(exactly:ohm),
                  let filter = UInt32(exactly:bandMHz), let span = UInt32(exactly:rangeMV)
            else { return PXIeTomicPlan() }
            return profile.data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> PXIeTomicPlan in
                pxieTomicResolve(bytes.bindMemory(to:UInt8.self).baseAddress, bytes.count, channel, z,
                                 ac && !sharedACRow ? 1 : 0, filter, span, offsetV, rising ? 1 : 0, levelV)
            }
        }
    }
}

/// Per-card screening at nominal zero center and zero trigger level.
/// Counts refer to user-visible choices, so shared table aliases count
/// separately. No coefficients, system identities or sample data in JSON.
struct TomicScreening: Encodable, Equatable {
    struct Candidate: Encodable, Equatable {
        let ohm: Int
        let ac: Bool
        let bandMHz, rangeMV, issues, status: Int
    }

    struct Direction: Encodable, Equatable {
        let input: Int
        let rising: Bool
        var checked=0, usable=0, flagged=0, unresolved=0
        var issueMask=0
        var firstWarning: Candidate?
    }

    let card: String
    let directions: [Direction]
    var checked: Int { directions.reduce(0) { $0+$1.checked } }
    var usable: Int { directions.reduce(0) { $0+$1.usable } }

    init(_ profile: TomicProfile) {
        card=profile.card
        var rows=[Direction]()
        for input in 0...1 {
            for rising in [true,false] {
                var row=Direction(input:input,rising:rising)
                for ohm in [1_000_000,50] {
                    var choice=TomicProfile.Choice(input:input,ohm:ohm,rising:rising)
                    for mv in choice.ranges {
                        choice.rangeMV=mv
                        for ac in [false,true] {
                            choice.ac=ac
                            for band in [0,20,175] {
                                choice.bandMHz=band
                                let issues=choice.issues(profile)
                                let status=Int(choice.plan(profile).status)
                                row.checked+=1
                                row.issueMask |= issues
                                if issues != 0 { row.flagged+=1 }
                                if status != PXIeTomicOK { row.unresolved+=1 }
                                if issues==0 && status==PXIeTomicOK {
                                    row.usable+=1
                                } else if row.firstWarning==nil {
                                    row.firstWarning=Candidate(ohm:ohm,ac:ac,bandMHz:band,
                                                              rangeMV:mv,issues:issues,status:status)
                                }
                            }
                        }
                    }
                }
                rows.append(row)
            }
        }
        directions=rows
    }
}

/// A saved waveform and a reference input have distinct enable bits in
/// the expert graph. ScopeDesk's trace visibility is a third, independent
/// display setting. These values describe a draft, never a live command.
struct TomicRouting: Equatable {
    var source: Int
    var recorded = 3
    var valid: Bool { (0...1).contains(source) && (1...3).contains(recorded) }
    var enabled: Int { valid ? recorded | (1 << source) : 0 }
    var triggerOnly: Bool { valid && recorded != enabled }
    var dualPath: Bool { enabled == 3 }
}

/// Only user settings are kept here. An edited path never supplies
/// calibration data. A different registry ID or digest gets new defaults.
struct TomicDrafts {
    private struct Key: Hashable {
        let card: String
        let registry: String
        let digest: String
        let input: Int

        init(_ profile: TomicProfile, _ input: Int) {
            card=profile.card
            registry=profile.registryID
            digest=profile.sha256
            self.input=input
        }
    }

    private var choices = [Key: TomicProfile.Choice]()
    private var routes = [Key: TomicRouting]()
    private var baselines = [Key: Baseline]()

    /// The pin is a user choice, not a live hardware snapshot. Keep the
    /// settings only, and resolve both previews against the same table.
    private struct Baseline {
        let first,second:TomicProfile.Choice
        let source:Int
    }

    @discardableResult
    mutating func pin(_ profile:TomicProfile) -> Bool {
        guard routed(profile)?.ready==1 else { return false }
        let base=Baseline(first:self[profile,0],second:self[profile,1],source:self[route:profile].source)
        baselines[Key(profile,0)]=base
        return true
    }

    mutating func unpin(_ profile:TomicProfile) {
        baselines.removeValue(forKey:Key(profile,0))
    }

    func comparison(_ profile:TomicProfile) -> PXIeTomicUpdate? {
        guard let base=baselines[Key(profile,0)],
              var prior=profile.combined(base.first,base.second,source:base.source),
              var current=routed(profile) else { return nil }
        let result=pxieTomicUpdate(&prior,&current)
        return result.valid==1 ? result:nil
    }

    subscript(route profile: TomicProfile) -> TomicRouting {
        get { routes[Key(profile,0)] ?? TomicRouting(source:profile.card=="A" ? 0:1) }
        set {
            guard newValue.valid else { return }
            routes[Key(profile,0)]=newValue
        }
    }

    func routed(_ profile:TomicProfile) -> PXIeTomicSetup? {
        let route=self[route:profile]
        guard route.dualPath else { return nil }
        return preview(profile,source:route.source)
    }

    subscript(_ profile: TomicProfile, _ input: Int) -> TomicProfile.Choice {
        get { choices[Key(profile,input)] ?? TomicProfile.Choice(input:input) }
        set {
            guard (0...1).contains(input), newValue.input==input else { return }
            choices[Key(profile,input)] = newValue
        }
    }

    func preview(_ profile: TomicProfile, source: Int) -> PXIeTomicSetup? {
        profile.combined(self[profile,0], self[profile,1], source:source)
    }
}

/// Mode 4 fields 90, 91 and 92 are unsigned ten-bit control words.
/// Read-only comparison for the selected range, coupling and bandwidth at
/// zero requested offset. No transaction accepts this type as a command.
struct TomicBankComparison: Equatable {
    struct Row: Equatable {
        let centerDAC: Int
        let spanV: Double
        let baselineV: Double
        let primary: TomicConverterTrim
    }
    let paired, single: Row
    var centerDelta: Int { single.centerDAC - paired.centerDAC }

    init?(_ profile: TomicProfile, _ choice: TomicProfile.Choice) {
        self.init(image: profile.data, choice: choice)
    }

    init?(image: Data, choice: TomicProfile.Choice) {
        guard image.count == 0x7000, let input = UInt32(exactly: choice.input),
              let config = choice.inputSettings else { return nil }
        // For both banks the runtime aliases high-impedance AC to the DC
        // numeric row. Only 50 Ω AC has its own values.
        let values = image.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> (Row, Row)? in
            guard let p = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let front = pxieTomicFront(p, raw.count, input, config.ohm,
                                      choice.sharedACRow ? 0 : config.ac, config.filterMHz,
                                      config.rangeMV, 0, 0, 0)
            guard front.status == PXIeTomicOK else { return nil }
            let adc = front.adc
            var word = PXIeTomicTrim()
            guard pxieTomicTrim(p, raw.count, adc, &word) != 0 else { return nil }
            let normal = TomicConverterTrim(adc: Int(adc), offset: Int(word.offset),
                                            gain: Int(word.gain), phase: Int(word.phase))
            let paired = Row(centerDAC: Int(front.offsetDAC), spanV: front.actualRange,
                             baselineV: pxieTomicF32(p, front.keys.zero), primary: normal)

            // Fields 11–13 use logical input, while field 114 and the
            // converter adjustments use the first physical core (0 or 2).
            // Mode 0 precedes mode 4 by eight paths of three filter settings.
            let stride: UInt32 = 8 * 3 * 4 * (config.ohm == 50 ? 16 : 11)
            let keys = front.keys
            guard keys.mid >= stride, keys.range >= stride, keys.zero >= stride else { return nil }
            let mid = pxieTomicU32(p, keys.mid - stride)
            let span = pxieTomicF32(p, keys.range - stride)
            let zero = pxieTomicF32(p, keys.zero - stride)
            let nominal = Double(config.rangeMV) / 1000
            let center = (zero * front.offsetSlope + Double(mid)) + 0.5
            guard (8192...57344).contains(mid), abs(zero) <= nominal,
                  span >= nominal * 0.5, span <= nominal * 1.5,
                  center >= 0, center < 65536 else { return nil }
            let index = 18064 + 4 * adc
            let offset = pxieTomicU32(p, index)
            let gain = pxieTomicU32(p, index + 96)
            let phase = pxieTomicU32(p, index + 192)
            guard (offset | gain | phase) <= 1023 else { return nil }
            let single = TomicConverterTrim(adc: Int(adc), offset: Int(offset),
                                            gain: Int(gain), phase: Int(phase))
            return (paired, Row(centerDAC: Int(center), spanV: span, baselineV: zero, primary: single))
        }
        guard let values else { return nil }
        (paired, single) = values
    }
}

struct TomicConverterTrim: Equatable {
    let adc, offset, gain, phase: Int
}

/// Read-only field 7, with the resolved calibration key in millivolts.
struct TomicCompensation: Equatable {
    let offset, keyMV: Int
    let code: UInt16
}

/// Nominal code conversion for a mode-4 plan only. NI-SCOPE's standard
/// unaveraged path uses signed 10-bit codes or left-aligned 16-bit words.
/// A preview never supplies measurement units to an unrelated capture.
struct TomicPreviewScale {
    let voltsPerCode: Double
    let zeroCodeVolts: Double

    init?(_ plan: PXIeTomicPlan) {
        guard plan.status == PXIeTomicOK, plan.actualRange.isFinite, plan.actualRange > 0,
              plan.actualOffset.isFinite else { return nil }
        voltsPerCode = plan.actualRange / 1024
        zeroCodeVolts = plan.actualOffset
        guard voltsPerCode > 0, voltsPerCode.isNormal,
              (zeroCodeVolts - 512 * voltsPerCode).isFinite,
              (zeroCodeVolts + 511 * voltsPerCode).isFinite else { return nil }
    }

    func volts(code: Int) -> Double? {
        guard (-512...511).contains(code) else { return nil }
        return Double(code) * voltsPerCode + zeroCodeVolts
    }

    func volts(alignedWord: UInt16) -> Double? {
        guard alignedWord & 63 == 0 else { return nil }
        return volts(code:Int(Int16(bitPattern:alignedWord) >> 6))
    }
}

/// One disconnected internal step trigger. Neither the CLI nor the desktop
/// passes an analog voltage or a DAC code to the driver.
struct FullTriggerChoice: Equatable, Hashable {
    let key, input, levelMV:Int
    let rising:Bool

    init?(key:Int) {
        var choice=PXIeTomicEdgeChoice()
        guard let value=UInt64(exactly:key), pxieTomicEdgeChoice(value,&choice) != 0 else { return nil }
        self.key=key
        input=Int(choice.input)
        rising=choice.rising != 0
        levelMV=Int(choice.levelMV)
    }

    init?(input:Int,rising:Bool,levelMV:Int) {
        guard (0...1).contains(input), (-40...40).contains(levelMV), levelMV%5==0 else { return nil }
        self.init(key:1+(levelMV/5+8)*4+input+(rising ? 0:2))
    }

    static func limit(rangeMV:Int) -> Int {
        guard let range=UInt32(exactly:rangeMV) else {return -1}
        return Int(pxieTomicInternalLimitMV(range))
    }
    func allowed(rangeMV:Int) -> Bool {
        abs(levelMV)<=Self.limit(rangeMV:rangeMV)
    }
    func sharedSteps(version:Int) -> Bool {
        (200...TomicFrontPreset.current).contains(version) && (version>=256 || key==33) && allowed(rangeMV:1000)
    }
    /// A0 rising at 0 mV retains the original short token. B is always
    /// the digital listener, with neither an analog choice nor a DAC field.
    func sharedStepToken(sender:Bool)->UInt64 {
        sender ? (key==33 ? 2:(UInt64(key)<<8)|2):3
    }

    static func standard(_ card:String) -> Self {
        // Two constants in the middle of the bounded choice table.
        Self(key:card=="A" ? 33:36)!
    }

    var arguments:[String] { [String(input),rising ? "rising":"falling",String(levelMV)] }

    init?(arguments:[String]) {
        guard arguments.count==3, let i=Int(arguments[0]), let mv=Int(arguments[2]),
              let value=Self(input:i,rising:arguments[1]=="rising",levelMV:mv),
              arguments==value.arguments else { return nil }
        self=value
    }
}

extension TomicProfile {
    func liveIO(code:UInt32,key:Int) -> PXIeLiveIOPlan? {
        guard api==UInt64(PXIeStampAPI),testPresetField==Int(pxieLiveIOPreset(code)),let k=UInt32(exactly:key) else {return nil}
        var result=PXIeLiveIOPlan()
        let valid=data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
            pxieLiveIOPlan(p.bindMemory(to:UInt8.self).baseAddress,p.count,code,k,&result)
        }
        return valid != 0 ? result:nil
    }

    func sensePlan(key:Int,archive:Bool=false,receiver:Bool=false) -> PXIeTomicPlan? {
        guard (api==UInt64(PXIeStampAPI) || (archive && api>=0x5160006b && api<UInt64(PXIeStampAPI))), let token=UInt64(exactly:key),
              !split || (receiver && version>=152),
              receiver || pxieSenseKeyValid(token,api) != 0,pxieInputKeyValid(token,api) != 0 else {return nil}
        var result=PXIeTomicPlan()
        let valid=data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
            pxieInputPlanForPreset(p.bindMemory(to:UInt8.self).baseAddress,p.count,
                                   token,UInt64(testPresetField),&result)
        }
        return valid != 0 ? result:nil
    }

    var fullHysteresisMV:Int { Int(pxieTomicFullWidthMV(api,UInt32(testRangeMV))) }

    func fullTrigger(_ choice:FullTriggerChoice) -> PXIeTomicPlan? {
        edgePlan(choice,rangeMV:testRangeMV,filterMHz:testFilterMHz)
    }

    /// Only the wide A1 0 mV clock train uses the fixed deeper return.
    func pilotTrigger(_ choice:FullTriggerChoice) -> PXIeTomicPlan? {
        guard card=="A",!split,testPresetField==Int(PXIeWidePilotFront),
              choice.key==34,api>=PXIePilotReturnAPI else {return nil}
        var result=PXIeTomicPlan()
        let valid=data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
            pxieTomicPilotPlan(p.bindMemory(to:UInt8.self).baseAddress,p.count,api,&result)
        }
        return valid != 0 ? result:nil
    }

    // A passive shared START may use different spans and filters on A0
    // and A1. Full-speed internal step trials keep their original profile.
    func sharedEdge(_ choice:FullTriggerChoice) -> PXIeTomicPlan? {
        guard card=="A",PXIeDuoGateTag(1,UInt64(testPresetField),UInt64(choice.key),api) != 0 else {return nil}
        return edgePlan(choice,rangeMV:range(choice.input),filterMHz:filter(choice.input))
    }
    func sharedPlan(_ key:Int,held:Int=0) -> (DuoSetpoint,PXIeTomicPlan)? {
        guard card=="A",let choice=DuoSetpoint(key:key,preset:testPresetField,api:api,held:held) else {return nil}
        if let raw=choice.relativeInput {
            guard let plan=sensePlan(key:raw,archive:true,receiver:true) else {return nil}
            return (choice,plan)
        }
        let internalKey=Int(PXIeDuoStepChoice(UInt64(key)))
        guard let legacy=FullTriggerChoice(key:internalKey==0 ? key:internalKey),let plan=sharedEdge(legacy) else {return nil}
        return (choice,plan)
    }
    func sharedWidth(_ input:Int)->Int {Int(pxieTomicFullWidthMV(api,UInt32(range(input))))}
    private func edgePlan(_ choice:FullTriggerChoice,rangeMV:Int,filterMHz:Int)->PXIeTomicPlan? {
        guard api>=0x51600059 else { return nil }
        var result=PXIeTomicPlan()
        let valid=data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
            pxieTomicEdgePlanForAPI(p.bindMemory(to:UInt8.self).baseAddress,p.count,
                                      UInt64(choice.key),UInt32(filterMHz),UInt32(rangeMV),api,&result)
        }
        return valid != 0 ? result:nil
    }
}


/// Differential scale of a verified, disconnected offset-step experiment.
/// The offset changes while recording. A single zero-code intercept cannot
/// turn the trace into an absolute voltage, so expose differences only.
struct TomicStepScale: Codable, Equatable {
    let tableSHA256: String
    let mvPerCode, predictedMV: Double
    let lowMV, highMV, activeCode: Double
    let lowDAC, highDAC: Int
    var predictedCodes: Double { predictedMV / mvPerCode }

    init?(_ profile: TomicProfile, choice: FullTriggerChoice, fullRate:Bool) {
        let input=choice.input, rising=choice.rising
        let plan:PXIeTomicPlan
        if (fullRate && profile.api>=0x51600059) || (!fullRate && profile.api>=PXIeShortChoiceAPI) {
            guard let p=profile.fullTrigger(choice) else { return nil }
            plan=p
        } else {
            plan=profile.disconnected(input:input,rising:rising,levelV:Double(choice.levelMV)/1000).plan(profile)
        }
        let start=rising ? profile.excursionV : -profile.excursionV
        let before=profile.disconnected(input:input,offsetV:start,rising:rising).plan(profile)
        let after=profile.disconnected(input:input,offsetV:-start,rising:rising).plan(profile)
        guard [before,plan,after].allSatisfy({ $0.status==PXIeTomicOK && $0.adc==2*input &&
            $0.actualRange==plan.actualRange && $0.actualOffset.isFinite }),
              let scale=TomicPreviewScale(plan),plan.lowV.isFinite,plan.highV.isFinite,plan.lowV<plan.highV
        else { return nil }
        tableSHA256=profile.sha256
        mvPerCode=scale.voltsPerCode*1000
        predictedMV=(before.actualOffset-after.actualOffset)*1000
        lowDAC=Int(plan.lowDAC)
        highDAC=Int(plan.highDAC)
        lowMV=plan.lowV*1000
        highMV=plan.highV*1000
        let active=rising ? plan.highV:plan.lowV
        activeCode=(active-scale.zeroCodeVolts)/scale.voltsPerCode
        guard predictedMV.isFinite, predictedMV*(rising ? 1 : -1)>0,
              mvPerCode.isNormal, activeCode.isFinite, (-512...511).contains(activeCode) else { return nil }
    }

    func equivalentMV(deltaCodes: Double) -> Double? {
        guard (-1023...1023).contains(deltaCodes) else { return nil }
        let value=deltaCodes*mvPerCode
        return value.isFinite ? value:nil
    }

    func publish(_ info:inout [String:String],deltaCodes:Double) {
        guard let equivalent=equivalentMV(deltaCodes:deltaCodes) else { return }
        info["offsetStepMVPerCode"]=String(mvPerCode)
        info["offsetStepPredictedMV"]=String(predictedMV)
        info["offsetStepEquivalentMV"]=String(equivalent)
        info["offsetStepResidualCodes"]=String(deltaCodes-predictedCodes)
        info["comparatorLowDAC"]=String(lowDAC)
        info["comparatorHighDAC"]=String(highDAC)
        info["comparatorLowMV"]=String(lowMV)
        info["comparatorHighMV"]=String(highMV)
    }
}

/// A TRIG BNC calculation cannot be submitted through the sampled-input APIs.
/// The source selector belongs to a third analog path on the two-input model.
struct TomicBNCRequest: Equatable, Sendable {
    let card: String
    let ohm: Int
    let ac, rising: Bool
    let levelMV, widthMV: Int

    init?(card:String, ohm:Int, ac:Bool, rising:Bool, levelMV:Int, widthMV:Int=0) {
        let limit=ohm==50 ? 2500:5000
        guard card=="A" || card=="B", ohm==50 || ohm==1_000_000,
              (-limit...limit).contains(levelMV),
              (0...(rising ? levelMV+limit:limit-levelMV)).contains(widthMV) else {return nil}
        self.card=card
        self.ohm=ohm
        self.ac=ac
        self.rising=rising
        self.levelMV=levelMV
        self.widthMV=widthMV
    }

    init?(arguments args:[String]) {
        guard (5...6).contains(args.count),let z=Int(args[1]),String(z)==args[1],
              ["dc","ac"].contains(args[2]),["rising","falling"].contains(args[3]),
              let level=Int(args[4]),String(level)==args[4] else {return nil}
        var width=0
        if args.count==6 && args[5] != "auto" {
            guard let n=Int(args[5]), n>0, String(n)==args[5] else {return nil}
            width=n
        }
        self.init(card:args[0],ohm:z,ac:args[2]=="ac",rising:args[3]=="rising",
                  levelMV:level,widthMV:width)
    }
}

/// A comparison for NI's analog trigger filter, deliberately separate from
/// the acquisition settings. No driver selector accepts this type.
enum TomicTriggerShape: UInt32, CaseIterable, Sendable {
    case unfiltered = 0, rejectHigh = 1, rejectLow = 2
}

struct TomicFilterPreview: Equatable, Sendable {
    let shape: TomicTriggerShape
    let channel: Int
    let rising, routeRising, invertedScale: Bool
    let lowDAC, highDAC: UInt32
    let comparatorCenterV, lowerV, upperV: Double

    init?(_ shape: TomicTriggerShape, profile: TomicProfile, input: TomicProfile.Choice) {
        guard (0...1).contains(input.input), let settings = input.inputSettings else { return nil }
        self.init(shape,profile:profile,settings:settings,channel:input.input,
                  rising:input.rising,level:input.levelV,width:0)
    }

    init?(_ shape: TomicTriggerShape, profile: TomicProfile, bnc: TomicBNCRequest) {
        guard profile.card == bnc.card else { return nil }
        let settings = PXIeTomicInput(ohm:UInt32(bnc.ohm),ac:bnc.ac ? 1:0,filterMHz:0,
                                      rangeMV:bnc.ohm == 50 ? 5000:10000,offsetV:0)
        self.init(shape,profile:profile,settings:settings,channel:2,rising:bnc.rising,
                  level:Double(bnc.levelMV)/1000,width:Double(bnc.widthMV)/1000)
    }

    private init?(_ shape:TomicTriggerShape, profile:TomicProfile, settings:PXIeTomicInput,
                  channel:Int, rising:Bool, level:Double, width:Double) {
        var p = PXIeTomicFilterPlan()
        let ok = profile.data.withUnsafeBytes { (buffer:UnsafeRawBufferPointer) in
            pxieTomicTriggerFilter(buffer.bindMemory(to:UInt8.self).baseAddress,buffer.count,
                                   settings,UInt32(channel),rising ? 1:0,shape.rawValue,level,width,&p)
        }
        guard ok != 0, p.filter == shape.rawValue, p.source == UInt32(channel) else { return nil }
        self.shape = shape
        self.channel = channel
        self.rising = rising
        routeRising = p.routeRising == 1
        invertedScale = p.invertedScale == 1
        lowDAC = p.lowDAC
        highDAC = p.highDAC
        comparatorCenterV = p.comparatorCenter
        lowerV = p.lowerRequest
        upperV = p.upperRequest
    }
}

struct TomicBNCPreview: Encodable, Equatable, Sendable {
    struct Threshold: Encodable, Equatable, Sendable {
        let dac: UInt32
        let estimatedMV: Double
        let midKey,slopeKey: UInt32
    }
    let source="TRIG"
    let applied=false, captureAvailable=false, externalSignalVerified=false
    let sampledInput=false
    let slot=2
    let card, tableSHA256: String
    let tableVersion: Int
    let impedanceOhm, levelMV, requestedWidthMV: Int
    let coupling, direction: String
    let defaultWidth: Bool
    let spanMV, bandwidthKeyMHz, rangeID: UInt32
    let calibratedSpanV, offsetV, comparatorCenterV: Double
    let offsetDAC, compensationDAC, offsetADCCalibrationKey: UInt32
    let calibrationOffsets: [String:UInt32]
    let low, high: Threshold
    let tdcMinimum,tdcMaximum: UInt32
    let tableDelayNS: Double
    let estimatedTripMV, estimatedRearmMV: Double

    struct Adjacent: Encodable, Equatable, Sendable {
        let levelMV: Int
        let tripDAC: UInt32
        let estimatedTripMV: Double
    }
    // Inclusive, contiguous integer-mV bounds. Rearm DAC changes are
    // independent of the trip DAC and can narrow the matching interval.
    let sameTripMV,samePairMV:[Int]
    let lower,upper:Adjacent?

    private static func resolve(_ request:TomicBNCRequest, level:Int, profile:TomicProfile) -> PXIeTomicBNC? {
        var output=PXIeTomicBNC()
        let ok=profile.data.withUnsafeBytes { (memory:UnsafeRawBufferPointer) in
            pxieTomicTrigBNC(memory.bindMemory(to:UInt8.self).baseAddress,memory.count,
                UInt32(request.ohm),request.ac ? 1:0,request.rising ? 1:0,
                Int32(level),UInt32(request.widthMV),&output)
        }
        return ok != 0 ? output:nil
    }

    init?(_ request:TomicBNCRequest,profile:TomicProfile) {
        guard request.card==profile.card,
              let output=Self.resolve(request,level:request.levelMV,profile:profile) else {return nil}
        let p=output.levels,k=p.keys
        func adjacent(_ direction:Int) -> (Int,Int,Adjacent?) {
            var edge=request.levelMV,pair=edge
            let target=request.rising ? p.highDAC:p.lowDAC
            // The integer domain is bounded by ±5000 mV. Stop at the
            // first unavailable setting, including a manual width limit.
            while abs(edge+direction)<=Int(output.rangeMV)/2,
                  let next=Self.resolve(request,level:edge+direction,profile:profile) {
                let line=next.levels
                let dac=request.rising ? line.highDAC:line.lowDAC
                if dac != target {
                    let mv=(request.rising ? line.highV:line.lowV)*1000
                    return (edge,pair,Adjacent(levelMV:edge+direction,tripDAC:dac,estimatedTripMV:mv))
                }
                if pair==edge && p.highDAC==line.highDAC && p.lowDAC==line.lowDAC {pair+=direction}
                edge+=direction
            }
            return (edge,pair,nil)
        }
        let left=adjacent(-1),right=adjacent(1)
        sameTripMV=[left.0,right.0]
        samePairMV=[left.1,right.1]
        lower=left.2
        upper=right.2
        card=profile.card
        tableSHA256=profile.sha256
        tableVersion=profile.version
        impedanceOhm=request.ohm
        coupling=request.ac ? "AC":"DC"
        direction=request.rising ? "rising":"falling"
        levelMV=request.levelMV
        requestedWidthMV=request.widthMV
        defaultWidth=request.widthMV==0
        spanMV=output.rangeMV
        rangeID=output.relay.rangeID
        bandwidthKeyMHz=p.bandMHz
        calibratedSpanV=p.actualRange
        offsetV=p.actualOffset
        comparatorCenterV=output.comparatorCenter
        offsetDAC=p.offsetDAC
        compensationDAC=output.capacitor.code
        offsetADCCalibrationKey=p.adc
        calibrationOffsets=["slope":k.slope,"mid":k.mid,"range":k.range,"zero":k.zero,
                            "compensation":output.capacitor.offset,"delay":output.delayKey]
        low=Threshold(dac:p.lowDAC,estimatedMV:p.lowV*1000,midKey:k.lowMid,slopeKey:k.lowSlope)
        high=Threshold(dac:p.highDAC,estimatedMV:p.highV*1000,midKey:k.highMid,slopeKey:k.highSlope)
        estimatedTripMV=request.rising ? high.estimatedMV:low.estimatedMV
        estimatedRearmMV=request.rising ? low.estimatedMV:high.estimatedMV
        tdcMinimum=output.tdc.minCode
        tdcMaximum=output.tdc.maxCode
        tableDelayNS=output.delaySeconds*1e9
    }

    static func archived(_ data:Data, request:TomicBNCRequest) throws -> Self {
        let report=try JSONDecoder().decode(CalibrationReport.self,from:data)
        guard let profile=TomicProfile(report,card:request.card,registryID:report.registryID,use:.edgeArchive),
              let preview=Self(request,profile:profile) else {
            throw ScopeError("TRIG preview requires a complete calibration table for this board and valid comparator settings")
        }
        return preview
    }
}
