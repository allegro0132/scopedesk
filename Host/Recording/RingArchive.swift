import Foundation
import CryptoKit
import Darwin

/// Immutable copy from the signed extension's CPU page. No pointers
/// survive an acknowledgement. Never use live evidence to open a file.
struct StreamPreviewClock:Equatable,Sendable,Codable {
    let api,registry:UInt64
    let method,limit,divisor,round,frontKey,centers,source,steps,ratio,normalADC:Int
    init(_ v:PXIeRingLiveClock) {
        api=v.api; registry=v.registry
        method=Int(v.method); limit=Int(v.limit); divisor=Int(v.divisor); round=Int(v.round)
        frontKey=Int(v.frontKey); centers=Int(v.centers); source=Int(v.source)
        steps=Int(v.steps); ratio=Int(v.ratio); normalADC=Int(v.normalADC)
    }
}

/// Streaming file. A fixed-size header is committed last. Frames retain every
/// DMA status vector and the overlap. Raw exports omit the duplicate groups.
/// Monotonic host time brackets the arm sequence. It does not identify
/// the first ADC sample or establish a common hardware trigger.
struct RingArmTime: Codable, Equatable {
    let beginUS,endUS:UInt64
    var valid:Bool {
        beginUS>0 && beginUS<=endUS && endUS-beginUS<UInt64(PXIeDuoMaxArmGapUS) &&
        endUS<=UInt64.max-UInt64(10*PXIeRingDeadlineUS)
    }
}
struct RingTurn:Equatable {
    let beginUS,endUS:UInt64
}

/// Disconnected comparator start or timeout. Cursor motion can follow an
/// internal step or a passively observed edge. The first motion bounds
/// the start time but does not identify a sample or verify accuracy.
struct RingStep:Equatable {
    let tag,stagedUS,elapsedUS:Int
    let times,raw,levels,initial:[Int]
    var passive:Bool {PXIeRingWaitChoice(UInt64(tag)) != 0}
    var quiet:Bool {passive && raw.last==0}
    var key:Int {passive ? Int(PXIeRingWaitChoice(UInt64(tag))):tag&255}
    var internalKey:Int? {passive ? nil:key}
    var waitKey:Int? {passive ? key:nil}
    var waitPreset:Int? {
        let n=Int(PXIeRingWaitPreset(UInt64(tag)))
        return n==0 ? nil:n
    }
    private var inputSetting:PXIeSenseChoice {
        var x=PXIeSenseChoice(),pos=PXIeTomicPosition(),cfg=PXIeTomicPreset()
        _=pxieInputFromSweep(UInt64(key),UInt64(waitPreset ?? 0),UInt64(PXIeStampAPI),&x,&pos,&cfg)
        return x
    }
    var channel:Int {passive ? Int(inputSetting.input):(key-1)&1}
    var rising:Bool {passive ? inputSetting.rising != 0:key<=2}
    var levelUV:Int {passive ? Int(inputSetting.levelUV):rising ? -40000:40000}
    var levelText:String {
        levelUV%1000==0 ? String(levelUV/1000):String(Double(levelUV)/1000)
    }
    var hysteresisPercent:Int {passive ? Int(pxieInputHysteresisPercent(UInt64(key))):0}
    var delay:Int {quiet ? elapsedUS:times[times.count-3]}
    var trace:[UInt64] {
        [UInt64(tag)|(UInt64(delay)<<32),
         UInt64(levels[0])|(UInt64(levels[1])<<16)|(UInt64(initial[0])<<32)|(UInt64(initial[1])<<48),
         UInt64(times.last!)|(UInt64(raw.last!)<<32)]
    }
    // The token identifies all three analog settings. The command parser
    // does not accept voltage, slope, load or route overrides.
    static let tokens=[1:"40s-ch0-rise",2:"40s-ch1-rise",67:"40s-ch0-fall",68:"40s-ch1-fall"]
    static func tokenKey(_ token:String) -> Int? {tokens.first(where:{$0.value==token})?.key}
    static let prefix="RingFrontStep"
    static func marker(_ key:Int)->Int? {
        guard [1,2,67,68].contains(key) else {return nil}
        let tag=Int(PXIeRingStepBase)|key
        return PXIeRingStepChoice(UInt64(tag))==key ? tag:nil
    }
    static let inputPrefix="RingFrontEdge"
    static func waitSelector(_ seconds:Int,version:Int)->Int? {
        switch seconds {
        case 40 where version>=207: return PXIeRingWaitForty
        case 20 where version>=210: return PXIeRingWaitTwenty
        default: return nil
        }
    }
    var seconds:Int {PXIeRingFastWaitTag(UInt64(tag)) != 0 ? 20:40}
    static func waitMarker(_ key:Int,preset:Int,version:Int,seconds:Int=40)->Int? {
        guard (1...65535).contains(key),(1...65535).contains(preset),
              (207...(Int(PXIeStampAPI)-0x51600000+5)).contains(version) else {return nil}
        guard let method=waitSelector(seconds,version:version) else {return nil}
        let tag=PXIeRingTimedMarker(UInt32(method),UInt64(preset),UInt64(key),UInt64(0x51600000+version-5))
        return tag==0 ? nil:Int(tag)
    }
    static func waitPresent(_ f:[String:Int]) -> Bool {f.keys.contains(where:{$0.hasPrefix(inputPrefix)})}
    /// The single-card clock and the START readbacks are one observation.
    /// The readback cannot be used as a selector or a trigger indication.
    private static func localStart(_ before:[Int],_ active:[Int],_ after:[Int],version:Int)->Bool {
        guard before[1]==0x10df,active[1]==0x11df,after[1]==0x10df else {return false}
        let initial:Int
        if version>=238 {
            guard let value=StartProof.setupSelector(before[0],tag:PXIeRingAnalogSetupTag) else {return false}
            initial=value
        } else {
            guard [0,2,0x4000].contains(before[0]) else {return false}
            initial=before[0]
        }
        if active[0]==0x47 {
            return version>=230 && version<=PXIeStampAPI-0x51600000+5 && initial==2 &&
                   (after[0]==0x3c076 || after[0]==0x3c077)
        }
        return ([initial,0x3c076,0x3c077,0x10148,0x46].contains(active[0]) || (initial==2 && active[0]==3)) &&
               [initial,0x3c076,0x3c077,0x4000].contains(after[0])
    }
    static func waitDecode(_ f:[String:Int],version:Int)->Self? {
        guard version>=207,let preset=f["RingFrontKey"],!f.keys.contains(where:{$0.hasPrefix(prefix)}),
              let tag=f[inputPrefix+"Tag"],let rawTag=UInt64(exactly:tag),
              waitMarker(Int(PXIeRingWaitChoice(rawTag)),preset:preset,version:version,
                         seconds:PXIeRingFastWaitTag(rawTag) != 0 ? 20:40)==tag else {return nil}
        func pair(_ key:String,_ n:Int=32)->[Int]? {
            guard let w=f[inputPrefix+key],w>=0,n==32 || w<=0xffffffff else {return nil}
            return [w&((1<<n)-1),w>>n]
        }
        guard let levels=pair("DAC",16),levels[0] != levels[1],levels.allSatisfy({(1024...3072).contains($0)}),
              let center=pair("Center",16),f["RingFrontOffset0"]==center[0],f["RingFrontOffset1"]==center[1],
              let before=pair("Before"),let active=pair("Active"),let after=pair("After"),
              localStart(before,active,after,version:version),
              let checks=pair("Checks"),checks[1]==127,(3...PXIeRingWaitMaximum).contains(checks[0]),
              let modes=pair("Modes"),let fill=f[inputPrefix+"Fill"],fill>=0,fill<1<<31,
              let elapsed=pair("Elapsed"),(1000..<30000).contains(elapsed[0]),elapsed[1]<120000 else {return nil}
        let n=checks[0],mask=(1<<n)-1,waiting=modes[0],moving=modes[1]
        let quiet=waiting==(1<<PXIeRingWaitQuiet)-1
        guard f.keys.filter({$0.hasPrefix(inputPrefix)}).count==11+n,pair("Inputs")==[mask,mask],
              waiting<1<<PXIeRingWaitQuiet,waiting&(waiting+1)==0,waiting|fill|moving==mask,
              waiting&fill==0,waiting&moving==0,fill&moving==0,
              quiet ? (n==PXIeRingWaitQuiet && elapsed[1]>=40000):(moving==7<<(n-3)) else {return nil}
        var times=[Int](),raw=[Int]()
        for i in 0..<n {
            let bit=1<<i
            guard let x=pair(String(i)),x[0]>0,x[0]<=elapsed[1],x[1]%8==0,
                  x[1]<64+PXIeStreamWindowBytes+PXIeStreamGuard,
                  i==0 || (x[0]>=times[i-1]+PXIeComparatorSpacingUS && x[1]>=raw[i-1]),
                  waiting&bit==0 || x[1]==0,
                  moving&bit==0 || (x[1]>=64 && (i==n-3 || x[1]>raw[i-1])) else {return nil}
            times.append(x[0]);raw.append(x[1])
        }
        return RingStep(tag:tag,stagedUS:elapsed[0],elapsedUS:elapsed[1],times:times,raw:raw,
                        levels:levels,initial:center)
    }
    static func present(_ f:[String:Int])->Bool {waitPresent(f) || f.keys.contains(where:{$0.hasPrefix(prefix)})}
    static func decode(_ f:[String:Int],version:Int)->Self? {
        if waitPresent(f) {return waitDecode(f,version:version)}
        guard version>=206,f["RingFrontKey"]==1000,
              f.keys.filter({$0.hasPrefix(prefix)}).count==21,
              let tag=f[prefix+"Tag"],marker(tag&255)==tag else {return nil}
        func pair(_ key:String,_ n:Int=32) -> [Int]? {
            guard let w=f[prefix+key],w>=0,n==32 || w<=0xffffffff else {return nil}
            return [w&((1<<n)-1),w>>n]
        }
        guard let levels=pair("DAC",16),levels[0] != levels[1],levels.allSatisfy({(1024...3072).contains($0)}),
              let initial=pair("From",16),let before=pair("Before"),let active=pair("Active"),let after=pair("After"),
              pair("Checks")==[9,127],pair("Modes")==[63,448],pair("Inputs")==[511,511],
              let elapsed=pair("Elapsed"),(61000..<100000).contains(elapsed[0]),elapsed[1]<120000,
              localStart(before,active,after,version:version) else {return nil}
        for i in 0...1 {
            guard let center=f["RingFrontOffset"+String(i)],(24576...40960).contains(center),
                  (8192...57344).contains(initial[i]),
                  (500...12000).contains((tag&255)<=2 ? center-initial[i]:initial[i]-center)
            else {return nil}
        }
        var times=[Int](),raw=[Int]()
        for i in 0..<9 {
            guard let x=pair(String(i)),x[0]<=elapsed[1],
                  i==0 || x[0]>=times[i-1]+PXIeComparatorSpacingUS,
                  i<6 ? x[1]==0:(x[1]>=64 && x[1]%8==0 && x[1]>raw[i-1] &&
                    x[1]<64+PXIeStreamWindowBytes+PXIeStreamGuard) else {return nil}
            times.append(x[0]);raw.append(x[1])
        }
        for j in 0...1 {
            guard let bounds=pair(j==0 ? "Other":"Selected"),bounds[0]>=times[j*3+2],
                  bounds[1]>=bounds[0]+30000,bounds[1]<=times[j*3+3] else {return nil}
        }
        return RingStep(tag:tag,stagedUS:elapsed[0],elapsedUS:elapsed[1],times:times,raw:raw,levels:levels,initial:initial)
    }
    func accepts(_ r:RingReport)->Bool {
        guard !quiet,r.probeVersion>=206,r.seconds==seconds,r.round==1,r.previousStop==0,
              r.pairedArm==nil,r.sharedStart==nil,r.finiteSource==PXIeRingAfterFront,
              r.trace.count==16,r.summary.count==16,r.control.count==16,
              r.trace[11...13].elementsEqual(trace),r.summary[9]&0xffffffff==1 else {return false}
        let fresh=StreamBlocks.Point(r.summary,6)
        return fresh.status==0xc03 && fresh.rawBytes>=raw.last! && fresh.beforeUS>=elapsedUS &&
            fresh.rawBytes<64+PXIeStreamWindowBytes+PXIeStreamGuard
    }
}

/// A streaming front-end receipt records control settings only. The
/// decimated lane order and analog transfer function need separate tests.
/// Driver times are relative to the start of this card's acquisition.
/// Neither a zero readback nor the route shadow establishes pin voltage.
struct PFI1Burst:Codable,Equatable,Sendable {
    let round,echo,startUS,stopUS,checks:Int
    // v291 saved no attenuation declaration. Do not infer the cable type
    // from a signal's amplitude or from the configured full scale.
    var probeX:Int?=nil
    static func available(_ key:Int?,version:Int) -> Int? {
        if version>=291 && key==10000 {return 1}
        if version>=292 && (key==1000 || key==33768) {return 10}
        return nil
    }
    static func ready(_ boards:[[String:Int]]) -> Int? {
        guard boards.count==2,let version=boards[0]["ProbeVersion"],boards[1]["ProbeVersion"]==version,
              let key=RingFront.settings(boards[0]),RingFront.settings(boards[1])==key else {return nil}
        return available(key,version:version)
    }
    func matches(_ key:Int?,version:Int) -> Bool {
        guard valid,let x=Self.available(key,version:version) else {return false}
        return version>=292 ? probeX==x:probeX==nil
    }
    var valid:Bool {
        (1...16).contains(round) && (echo==0 || echo==0x130) && (5...36).contains(checks) &&
        (probeX==nil || probeX==1 || probeX==10) &&
        (98000..<(probeX==nil ? 140000:240000)).contains(startUS) &&
        (startUS+64000..<startUS+100000).contains(stopUS)
    }
    var registry:[String:Int] {
        var v=["PFI1Round":round,"PFI1Stage":6,"PFI1Ready":1,"PFI1Routed":1,"PFI1Echo":echo,
         "PFI1Started":1,"PFI1Stopped":1,"PFI1Released":1,"PFI1Restored":1,"PFI1StartUS":startUS,
         "PFI1StopUS":stopUS,"PFI1Checks":checks,"PFI1Reads":4*checks+4,"PFI1Writes":5]
        v["PFI1ProbeX"]=probeX
        return v
    }
    static func read(_ p:[String:Int]) -> Self? {
        guard let round=p["PFI1Round"],let echo=p["PFI1Echo"],let start=p["PFI1StartUS"],
              let stop=p["PFI1StopUS"],let checks=p["PFI1Checks"],p["RingRound"]==round,
              p["RingLimit"]==PXIeRingOneCount,let v=p["ProbeVersion"] else {return nil}
        let x=Self(round:round,echo:echo,startUS:start,stopUS:stop,checks:checks,probeX:p["PFI1ProbeX"])
        guard x.matches(p["RingFrontKey"],version:v),p.filter({$0.key.hasPrefix("PFI1")})==x.registry else {return nil}
        return x
    }
}

struct RingFront:Codable,Equatable {
    var pfi1:PFI1Burst?=nil
    let binding:UInt64
    let tableSHA256:String
    let fields:[String:Int]

    static let prefix="RingFront"
    static func subset(_ p:[String:Int])->[String:Int] {
        p.filter{$0.key.hasPrefix(prefix)}
    }
    static func settings(_ p:[String:Int])->Int? {
        let pairFields=["AnalogSweep","AnalogRange0MV","AnalogBandwidth0MHz","AnalogRange1MV","AnalogBandwidth1MHz"]
        if pairFields.contains(where:{p[$0] != nil}) {
            guard let v=p["ProbeVersion"], (150...Int(PXIeStampAPI)-0x51600000+5).contains(v),
                  p["AnalogRangeMV"]==nil,p["AnalogBandwidthMHz"]==nil,
                  let key=p["AnalogSweep"],let value=UInt64(exactly:key),value>=PXIeDualPresetBase else {return nil}
            for i in 0...1 {
                var cfg=PXIeTomicPreset()
                guard pxieTomicPairMember(value,UInt64(0x51600000+v-5),UInt32(i),&cfg) != 0,
                      p["AnalogRange"+String(i)+"MV"]==Int(cfg.rangeMV),
                      p["AnalogBandwidth"+String(i)+"MHz"]==Int(cfg.bandMHz) else {return nil}
            }
            return key
        }
        guard let x=p["AnalogRangeMV"],let y=p["AnalogBandwidthMHz"],
              let mv=UInt64(exactly:x),let band=UInt64(exactly:y) else {return nil}
        let code=Int(pxieTomicLivePreset(mv,band))
        return code==0 ? nil:code
    }
    static func prepared(_ p:[String:Int])->Bool {
        guard (118...(Int(PXIeStampAPI)-0x51600000+5)).contains(p["ProbeVersion",default:0]),
              p["PCICommand"]==0,p["CalReady"]==1,p["CalMatched"]==63,p["CalRestored"]==1,
              p["TrimStage"]==6,p["TrimReady"]==1,p["TrimFailure"]==0,p["TrimRestored"]==1,
              p["TrimApplied"]==15,p["TrimBefore"]==15,p["TrimAfter"]==15,p["TrimFlags"]==0x6003,
              let count=p["TrimStatus"],(8...516).contains(count),p["TrimWrites"]==212+3*count,
              p["AnalogReady"]==1,p["AnalogFlags"]==0x4003,p["AnalogStage"]==6,
              p["AnalogFrames"]==7,p["AnalogReturned"]==1,p["AnalogFailure"]==0,
              let a=p["AnalogMask0"],let b=p["AnalogMask1"],(1...15).contains(a),(1...15).contains(b),
              a&b==0,a.nonzeroBitCount==b.nonzeroBitCount,settings(p) != nil,
              !p.keys.contains(where:{key in
                p.hasLiveActivity(key) || ["Sense","Input","Manual","Tick","Fast","Comparator","Gate","Launch","Edge","Joint","Record","Repeat",
                 "Events","Listen","Cross","Depth","Response","Preview","Wave","SecondWave"].contains(where:key.hasPrefix)
              }) else {return false}
        return true
    }
    // The selector contains only the sweep preset and normalized steps.
    // Its high bits must also be present in the independent ring summary.
    static func steps(_ fields:[String:Int],version:Int) -> [Int]? {
        var choice=PXIeTomicPosition()
        guard (118...(Int(PXIeStampAPI)-0x51600000+5)).contains(version),
              let packed=fields["RingFrontKey"],let key=UInt64(exactly:packed),
              key<=0xffff || version>=125,
              pxieTomicStreamTagValid(key>>16,UInt64(0x51600000+version-5)) != 0,
              pxieTomicRingPosition(key,UInt64(0x51600000+version-5),&choice) != 0 else {return nil}
        return [Int(choice.first),Int(choice.second)]
    }
    func stimulus(_ version:Int) -> RingStep? {RingStep.decode(fields,version:version)}
    var gateTag:Int? {fields["RingFrontGate"]}
    var gateSource:Bool {
        guard let gateTag,let v=UInt32(exactly:gateTag) else {return false}
        return PXIeDuoGateChoice(UInt64(v)) != 0 && PXIeDuoSource(v) != 0
    }
    var tag:Int {fields["RingFrontKey",default:-1]>>16}
    var acMask:Int {(tag>>8)&3}
    var loadMask:Int {tag>>10}
    var impedanceOhms:[Int] {(0...1).map { loadMask & (1 << $0) == 0 ? 1_000_000:50 }}
    var bandwidthMHz:[Int] { zip(impedanceOhms,bandsMHz).map { $0==50 && $1==300 ? 500:$1 } }
    var coupling:[String] {(0...1).map { acMask & (1 << $0) == 0 ? "DC":"AC" }}
    func steps(version:Int) -> [Int]? {Self.steps(fields,version:version)}
    static func validFields(_ p:[String:Int],key:Int,version:Int)->Bool {
        guard let positions=steps(p,version:version),let actual=p["RingFrontKey"],actual&0xffff==key,
              key>0,p["RingFrontPhase"]==5,p["RingFrontReady"]==1,
              p["RingFrontReturned"]==1,p["RingFrontFailure"]==0,p["RingFrontIdleChecks"]==3,
              let polls=p["RingFrontReadyPolls"],let first=p["RingFrontSetupUS"],
              let last=p["RingFrontReleaseUS"] else {return false}
        let api=UInt64(0x51600000+version-5)
        let term=UInt32(actual>>26),ac=UInt32((actual>>24)&3)
        let triggered=RingStep.present(p)
        let gate=RingStep.decode(p,version:version)
        var gated=false,internalStep=false
        if let marker=p["RingFrontGate"] {
            let proof=term==0 ? nil:(0x0c030c03^Int(term))
            guard version>=213,(term==0 || version>=218),p.count==(term==0 ? 19:20),
                  !triggered,p["RingFrontTermination"]==proof,
                  let raw=UInt32(exactly:marker),PXIeDuoGatePreset(UInt64(raw),api)==key,
                  PXIeDuoGatePositions(UInt64(raw),UInt64(actual>>16),api) != 0,
                  let codes=p["RingFrontLevel"],codes>=0 else {return false}
            gated=PXIeDuoSource(raw) != 0
            internalStep=gated && PXIeDuoStepRole(UInt64(raw)) != 0
            let low=codes&65535,high=codes>>16
            if gated {
                guard (1024...3072).contains(low),(1024...3072).contains(high),low != high else {return false}
            } else if codes != 0 {return false}
        } else if p["RingFrontLevel"] != nil {return false}
        else if triggered {
            guard actual==key,p["RingFrontTermination"]==nil,let gate,(gate.waitPreset ?? 1000)==key,
                  p.count==(gate.passive ? 28+gate.times.count:38) else {return false}
        } else if version>=174 && term != 0 {
            guard p.count==18,p["RingFrontTermination"]==(0x0c030c03^Int(term)) else {return false}
        } else if p.count != 17 || p["RingFrontTermination"] != nil {return false}
        let loads=term.nonzeroBitCount
        var n=12+4*loads,setup=20500+loads*1000,release=10000+loads*1000
        for i in 0...1 {
            var cfg=PXIeTomicPreset()
            guard pxieTomicPairMember(UInt64(key),api,UInt32(i),&cfg) != 0 else {return false}
            let allowed=positions[i]==0 ? 24576...40960:8192...57344
            guard let dac=p["RingFrontOffset"+String(i)],allowed.contains(dac),
                  let cap=p["RingFrontCap"+String(i)],(0...65535).contains(cap) else {return false}
            let settle=(dac==32768 ? 0:30000)+(cap==0 ? 0:10000)
            setup+=Int(pxieTomicHeldWait(cfg.rangeMV,ac,term,UInt32(i),UInt32(settle),0))
            release+=Int(pxieTomicHeldWait(cfg.rangeMV,ac,term,UInt32(i),UInt32(settle),1))
            n+=(dac==32768 ? 0:2)+(cap==0 ? 0:2)
        }
        let latchBits=Int(pxieTomicSweepProof(UInt32(key),api,ac,term))<<16
        let passive=gate?.passive==true || (gated && !internalStep)
        let commands=n+(passive ? 9:(triggered || internalStep) ? 21:0)
        let reads=triggered ? 97+6*(gate?.times.count ?? 0):60
        let maxPolls=version>=128 ? min(256*commands,PXIeStreamMaxReads-reads):256
        return p["RingFrontCommands"]==commands && p["RingFrontAtArm"]==latchBits+n+4+loads &&
            p["RingFrontWrites"]==2*n+4+2*loads+(passive ? 22:(triggered || internalStep) ? 50:0) &&
            p["RingFrontWaitUS"]==setup+release+(passive ? 2000:(triggered || internalStep) ? 122000:0) && (2*commands...maxPolls).contains(polls) &&
            ((setup+(gated ? 1000:0))..<160000).contains(first) && ((release+(triggered || gated ? 1000:0))..<150000).contains(last)
    }
    var presetKey:Int {fields["RingFrontKey",default:0]&0xffff}
    var split:Bool {presetKey>=PXIeDualPresetBase}
    private func preset(_ i:Int)->PXIeTomicPreset {
        var cfg=PXIeTomicPreset()
        guard pxieTomicPairMember(UInt64(presetKey),UInt64(PXIeStampAPI),UInt32(i),&cfg) != 0 else {return PXIeTomicPreset()}
        return cfg
    }
    var rangesMV:[Int] {(0...1).map{Int(preset($0).rangeMV)}}
    var bandsMHz:[Int] {(0...1).map{Int(preset($0).bandMHz)}}
    var rangeMV:Int {Int(preset(0).rangeMV)}
    var bandMHz:Int {Int(preset(0).bandMHz)}
    func valid(version:Int)->Bool {
        (pfi1==nil || pfi1?.matches(fields["RingFrontKey"],version:version)==true) &&
        binding>0 && version>=118 && version<=Int(PXIeStampAPI)-0x51600000+5 &&
        tableSHA256.utf8.count==64 && tableSHA256.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)} &&
        Self.validFields(fields,key:presetKey,version:version)
    }
}

// A D500 wide read yields exactly two ordinary 3,840-group preview blocks.
// Physical counts refer to PCI transactions. Acknowledgements and checksums
// cover the entire transaction, including the single 256-byte read-ahead.
/// The selector, divider and exact number of physical reads travel
/// together. The client never chooses a byte count or a DMA address.
enum BulkRate:String,CaseIterable,Sendable {
    case mb80="1s-80",mb100="1s-100",mb125="1s-125",mb200="1s-200"
    case turn80="4s-80",turn100="4s-100",turn125="4s-125",turn200="4s-200"
    case large250="4s-250",large333="4s-333",large400="4s-400",large500="4s-500"
    case eight200="4s-200-8m",eight400="4s-400-8m",eight500="4s-500-8m"
    case eight667="1s-667-8m"
    var token:String {rawValue}
    init?(token:String) {self.init(rawValue:token)}
    var selector:Int {
        switch self {
        case .mb80:return PXIeRingBulk80
        case .mb100:return PXIeRingBulk100
        case .mb125:return PXIeRingBulk125
        case .mb200:return PXIeRingBulk200
        case .turn80:return PXIeRingTurn80
        case .turn100:return PXIeRingTurn100
        case .turn125:return PXIeRingTurn125
        case .turn200:return PXIeRingTurn200
        case .large250:return PXIeRingLarge250
        case .large333:return PXIeRingLarge333
        case .large400:return PXIeRingLarge400
        case .large500:return PXIeRingLarge500
        case .eight200:return PXIeRingEight200
        case .eight400:return PXIeRingEight400
        case .eight500:return PXIeRingEight500
        case .eight667:return PXIeRingEight667
        }
    }
    static let short=allCases.filter {!$0.turns}
    // A bare stop identifies a clock family. A retained selector also
    // identifies the width, which has its own minimum stop position.
    func acceptsTerminal(_ stop:Int) -> Bool {
        guard turns,let raw=UInt32(exactly:stop) else {return false}
        return PXIeTurnTerminal(UInt32(selector),raw) != 0
    }
    static func terminal(at stop:Int)->BulkRate? {
        guard let raw=UInt32(exactly:stop) else {return nil}
        return allCases.first { $0.turns && PXIeTurnTerminal(UInt32($0.selector),raw) != 0 }
    }
    var turns:Bool {PXIeTurnMethod(UInt32(selector)) != 0}
    var seconds:Int {turns && self != .eight667 ? 4:1}
    var large:Bool {PXIeLargeMethod(UInt32(selector)) != 0}
    var eight:Bool {PXIeLargeMethod(UInt32(selector))==PXIeSweep8M}
    var minimumVersion:Int {self == .eight667 ? 289:eight ? 287:large ? 285:turns ? 283:281}
    var nominalRate:String {self == .eight667 ? "666.67":self == .large333 ? "333.33":String(megabytes)}
    var megabytes:Int {8000/periodNS}
    var count:Int {Int(PXIeRingLimit(UInt32(selector)))}
    var divisor:Int {Int(PXIeRingDivisor(UInt32(selector)))}
    var periodNS:Int {Int(PXIeRingPeriodNS(UInt32(selector)))}
    init?(limit:Int) {
        guard let n=UInt32(exactly:limit),let r=Self.allCases.first(where:{$0.selector==PXIeBulkForLimit(n)})
        else {return nil}
        self=r
    }
}

struct RingLayout:Equatable,Sendable {
    let doubleWindow:Bool
    let bulk:BulkRate?
    init(doubleWindow:Bool) {self.doubleWindow=doubleWindow;bulk=nil}
    init(bulk:BulkRate) {self.bulk=bulk;doubleWindow=false}
    init(limit:Int) {
        doubleWindow=limit==PXIeDoubleCount
        bulk=BulkRate(limit:limit)
    }
    var turns:Bool {bulk?.turns==true}
    var large:Bool {bulk?.large==true}
    var eight:Bool {bulk?.eight==true}
    var largeFlag:Int32 {Int32(eight ? PXIeSweep8M:large ? PXIeSweep2M:PXIeSweep512K)}
    var storage:Int {eight ? PXIeEightBytes:large ? PXIeLargeBytes:PXIeRingBytes}
    var units:Int {eight ? PXIeEightUnits:large ? PXIeLargeUnits:bulk != nil ? PXIeBulkUnits:doubleWindow ? 2:1}
    var block:Int {units*PXIeStreamBlockBytes}
    var window:Int {block+PXIeStreamOverlap}
    var incoming:Int {PXIeRingWords*8+window}
    var frame:Int {incoming+16}
    var slots:Int {large ? PXIeBulkSlots:PXIeRingSlots/units}
    func limit(_ seconds:Int) -> Int {
        if let bulk {return seconds==bulk.seconds ? bulk.count:0}
        return doubleWindow ? (seconds==1 ? PXIeDoubleCount:0):RingReport.limit(seconds)
    }
    func divisor(_ seconds:Int) -> Int {bulk?.divisor ?? RingReport.divider(seconds)}
    func periodNS(_ seconds:Int) -> Int {bulk?.periodNS ?? RingReport.periodNS(seconds)}
    func deadline(_ seconds:Int) -> Int {turns ? Int(PXIeTurnDeadline(UInt32(limit(seconds)))):bulk.map{PXIeRingDeadlineUS/1000*$0.periodNS} ?? RingReport.deadline(seconds)}
    func method(_ seconds:Int) -> Int {bulk?.selector ?? (doubleWindow ? PXIeRingDoubleOne:RingReport.selector(seconds))}
    func logicalLimit(_ seconds:Int) -> Int {
        if bulk != nil {return logicalPrefix(limit(seconds),circular:turns)}
        return RingReport.logicalLimit(seconds)
    }
    func hasFrontClock(_ seconds:Int,version:Int) -> Bool {
        if let bulk {return seconds==bulk.seconds && version>=bulk.minimumVersion}
        return RingReport.frontClock(seconds,version:version)
    }
    /// The last check before a wide or bulk arm and the preview use the
    /// same selector contract. Only the original double window is confined
    /// to round one. A bulk selector owns its duration and minimum ABI.
    func acceptsWindow(seconds:Int,version:Int,round:Int,frontKey:Int) -> Bool {
        guard frontKey==1000,(1...PXIeRingRounds).contains(round) else {return false}
        if doubleWindow {return version>=268 && seconds==1 && round==1}
        return bulk != nil && hasFrontClock(seconds,version:version)
    }
    // Archives and progress expose the original 30 KiB views. A partial
    // pair at a board turn must not be published as a completed view.
    func logicalPrefix(_ frames:Int,circular:Bool) -> Int {
        if turns {return Int(PXIeSweepLogical(UInt32(frames),largeFlag))*units}
        return circular ? Int(PXIeFlowLogical(UInt32(frames))):frames*units
    }
    func readPrefix(_ views:Int,circular:Bool) -> Int {
        if turns {return Int(PXIeSweepPrefix(UInt32(views/units),largeFlag))}
        return circular ? Int(PXIeFlowPrefix(UInt32(views))):views/units
    }
    /// Each 32-block page authenticates the full corresponding read or
    /// group of reads, even when one DMA block spans eight pages.
    func pageReads(_ start:Int,_ end:Int,circular:Bool) -> Range<Int> {
        let lo=start/units*units,hi=(end+units-1)/units*units
        return readPrefix(lo,circular:circular)..<readPrefix(hi,circular:circular)
    }
    func retained(_ index:Int,circular:Bool) -> (skip:Int,keep:Int) {
        let i=UInt32(index)
        if turns {
            let span=PXIeSweepAt(i,largeFlag)
            return (Int(span.skip),Int(span.keep))
        }
        return circular ? (Int(PXIeFlowSkip(i)),Int(PXIeFlowKeep(i))):(0,block)
    }
    func previous(_ x:Int,version:Int) -> Bool {
        if turns,let previous=BulkRate.terminal(at:x) {return version>=previous.minimumVersion}
        return RingReport.plausibleStop(x,frames:bulk==nil ? 1:units)
    }
    func stable(_ x:Int,count:Int,seconds:Int) -> Bool {
        if turns {
            let bound=limit(seconds)
            return bound>0 && (1...bound).contains(count) && x>=0 && x<=Int(UInt32.max) && x%64==0 &&
                PXIeSweepComplete(UInt32(count),largeFlag) != 0 && PXIeTurnWithin(UInt32(count-1),UInt32(x),UInt32(bound)) != 0
        }
        return RingReport.plausibleStop(x,frames:count*units,flowLimit:RingReport.wraps(seconds) ? limit(seconds):0)
    }
    static let ordinary=RingLayout(doubleWindow:false)
    static let wide=RingLayout(doubleWindow:true)
}

struct RingReport: Codable, Equatable {
    let origin, card, registryID: String
    let probeVersion, seconds: Int
    let summary, control, trace: [UInt64]
    let stats: RingStats
    let sha256: String
    let referenceSource: String
    let calibrated, timebaseVerified, synchronized: Bool
    var pairedArm:RingArmTime?=nil
    var front:RingFront?=nil
    var sharedStart:RingStart?=nil
    var stimulus:RingStep? {front?.stimulus(probeVersion)}
    // Every page retains the original ADC codes. No consumer should use
    // the transition at the beginning of a gated file for voltage scaling.
    var settlingGroups:Int {
        let moves=sharedStart?.stepped==true && card=="A"
        guard moves || stimulus?.passive==false,summary.count==16 else {return 0}
        return min(groups,(Int(summary[7]&0xffffffff)+7)/8)
    }
    var validStimulus:Bool {
        guard trace.count==16 else {return false}
        if let front,RingStep.present(front.fields) {return stimulus?.accepts(self)==true}
        return PXIeRingStepChoice(trace[11]&0xffffffff)==0 && PXIeRingWaitChoice(trace[11]&0xffffffff)==0
    }

    var frames: Int { stats.frames }
    var layout:RingLayout {summary.count==16 ? RingLayout(limit:Int(summary[11]&0xffffffff)):.ordinary}
    var periodNS:Int {layout.periodNS(seconds)}
    var hostBytesPerSecond:Int? {stats.hostBytesPerSecond(block:layout.block)}
    var frameLimit:Int {layout.limit(seconds)}
    static func wraps(_ seconds:Int)->Bool { seconds==45 || seconds==180 || seconds==900 }
    static func wrappingDuration(_ state:[String:Int])->Int? {
        guard let requested=state["RingLimit"],let divisor=state["StreamDivisor"],
              let seconds=duration(limit:requested,divider:divisor),wraps(seconds) else {return nil}
        return seconds
    }
    var circular:Bool { layout.turns || Self.wraps(seconds) }
    var logicalWindows:Int {
        guard frames>0,frames<=frameLimit else {return 0}
        return layout.logicalPrefix(frames,circular:circular)
    }
    var groups: Int { logicalWindows * PXIeStreamBlockBytes / 8 }
    var slotRollovers:Int {
        guard circular,logicalWindows>0 else {return 0}
        return Int(layout.turns ? PXIeSweepLaps(UInt32(frames),layout.largeFlag):PXIeFlowLaps(UInt32(frames)))
    }
    static func logicalLimit(_ seconds:Int)->Int {
        wraps(seconds) ? Int(PXIeFlowLogical(UInt32(limit(seconds)))):limit(seconds)
    }
    static func accepts(_ seconds:Int,version:Int)->Bool {
        (!clockCheck(seconds) || version >= (seconds==5 ? 191:198)) && (seconds != 45 || version>=184) && (limit(seconds) != PXIeLongFlowLimit || version>=186) &&
            limit(seconds)>0 && supports(divider(seconds),version:version)
    }
    static func deadline(_ seconds:Int)->Int {
        wraps(seconds) ? Int(PXIeFlowDeadline(UInt32(limit(seconds)),UInt32(divider(seconds)))) :
            PXIeRingDeadlineUS/1000*periodNS(seconds)
    }
    var stoppedEarly: Bool { frames>0 && frames < frameLimit }

    static let duoDurations=[4,8,10,16,20,30,40,45,60,120,150,180,300,900]
    static func duoDurations(version:Int)->[Int] {
        duoDurations.filter { duoSelector($0,version:version) != nil }
    }
    static func duoSelector(_ seconds:Int,version:Int,sharedStart:Bool=false,gateKey:Int?=nil) -> Int? {
        guard (108...(Int(PXIeStampAPI)-0x51600000+5)).contains(version),
              seconds==8 || version>=148 else {return nil}
        if let gateKey {
            if let raw=UInt64(exactly:gateKey),PXIeDuoStepChoice(raw) != 0 {
                return sharedStart && version>=225 && seconds==20 ? PXIeRingDuoStepTwenty:nil
            }
            guard sharedStart,version>=213,(1...68).contains(gateKey) ||
                  (version>=216 && gateKey>=0 && PXIeDuoRelativeInput(UInt64(gateKey),1000,UInt64(PXIeStampAPI)) != 0) else {return nil}
        }
        if sharedStart {
            switch seconds {
            case 20 where version>=204: return gateKey==nil ? PXIeRingDuoStartTwenty:PXIeRingDuoGateTwenty
            case 150 where version>=214: return gateKey==nil ? PXIeRingDuoStart150:PXIeRingDuoGate150
            case 900 where version>=214: return gateKey==nil ? PXIeRingDuoStart900:PXIeRingDuoGate900
            default: return nil
            }
        }
        switch seconds {
        case 45 where version>=199: return PXIeRingDuoFortyFive
        case 180 where version>=199: return PXIeRingDuo180
        case 900 where version>=199: return PXIeRingDuo900
        case 20 where version>=170: return PXIeRingDuoTwenty
        case 150 where version>=170: return PXIeRingDuo150
        case 4 where version>=166: return PXIeRingDuoFour
        case 10 where version>=166: return PXIeRingDuoTen
        case 30 where version>=166: return PXIeRingDuoThirty
        case 8: return PXIeRingDuoEight
        case 16: return PXIeRingDuoSixteen
        case 40: return PXIeRingDuoForty
        case 60: return PXIeRingDuoSixty
        case 120: return PXIeRingDuo120
        case 300: return PXIeRingDuo300
        default: return nil
        }
    }
    static let durations=[1,2,3,4,8,10,12,16,18,20,30,40,45,60,120,150,180,300,900]
    static func periodNS(_ seconds:Int) -> Int {
        Int(PXIeRingPeriodNS(UInt32(selector(seconds))))
    }
    // Verified by independent bias sweeps on both cards, not inferred
    // from decimation parity. This applies to stream words only.
    static func hasTwoInputs(_ divisor:Int) -> Bool { divisor==750 || divisor==1250 || divisor==6250 }
    // These selectors require the verified clock path only with a stable
    // front end on one card. A dual stream or edge wait can share a
    // duration and divisor without selecting this clock.
    static func frontClock(_ seconds:Int,version:Int)->Bool {
        version>=228 && PXIeFrontClockMethod(UInt32(selector(seconds))) != 0
    }
    var singleFrontClock:Bool {
        probeVersion>=228 && front != nil && pairedArm==nil && sharedStart==nil &&
            !Self.wraps(seconds) && front.map{!RingStep.present($0.fields)}==true
    }
    var normalInputClock:Bool {singleFrontClock && layout.hasFrontClock(seconds,version:probeVersion)}
    // A duration alone never identifies the two ADC inputs.
    var checkedInputClock:Bool {
        guard Self.clockCheck(seconds) || normalInputClock,identityOK,validPrior,pairedArm==nil,sharedStart==nil,
              finiteSource==PXIeRingAfterFront,
              summary[3]==UInt64(divisor)|(UInt64(PXIeStreamNormalADC)<<32),
              trace[7]==UInt64(divisor)|(UInt64(layout.block)<<32),
              UInt32(truncatingIfNeeded:summary[11])==frameLimit,
              control[12]>>32==UInt64(0x02000000 | divisor) else {return false}
        return StreamBlocks.pairedClockTrace(trace,divisor:divisor)
    }


    var hasPairedColumns:Bool {
        if let front,RingStep.present(front.fields) {
            // The 20 s passive gate changes START only. Require the normal
            // ADC group, programmed ratio and cursor stride throughout this
            // recording. A timeout, test step or older file stays raw.
            guard probeVersion>=211,seconds==20,divisor==6250,identityOK,validPrior,
                  let gate=stimulus,gate.passive,!gate.quiet,gate.seconds==seconds,
                  summary[3]==UInt64(divisor)|(UInt64(PXIeStreamNormalADC)<<32),
                  trace[7]==UInt64(divisor)|(UInt64(PXIeStreamBlockBytes)<<32),
                  control[12]>>32==UInt64(divisor) else {return false}
            return true
        }
        if front?.gateTag != nil || sharedStart?.edgeKey != nil {
            // A returns to center during the first window. Keep the complete
            // pair in raw units, independent of the comparator estimate.
            guard sharedStart?.stepped==false,divisor==6250,frames>0,identityOK,validPrior,
                  let gate=sharedStart,let key=gate.edgeKey,!gate.expired,
                  Self.duoSelector(seconds,version:probeVersion,sharedStart:true,gateKey:key) != nil,
                  summary[3]==UInt64(divisor)|(UInt64(PXIeStreamNormalADC)<<32),
                  trace[7]==UInt64(divisor)|(UInt64(PXIeStreamBlockBytes)<<32),
                  control[12]>>32==UInt64(divisor) else {return false}
            return true
        }
        return Self.hasTwoInputs(divisor) || checkedInputClock
    }
    static func divider(_ seconds:Int) -> Int {Int(PXIeRingDivisor(UInt32(selector(seconds))))}
    static func supports(_ divider:Int,version:Int) -> Bool {
        switch divider {
        case 500: return version>=137
        case 750: return version>=183
        case 6250: return version>=170
        case 1250: return true
        case 2500,5000,12500: return version>=86
        default: return false
        }
    }
    var divisor:Int {layout.divisor(seconds)}
    static func duration(limit:Int,divider:Int) -> Int? {
        if let rate=BulkRate(limit:limit) {return rate.divisor==divider ? rate.seconds:nil}
        if limit==PXIeDoubleCount && divider==500 {return 1}
        if let matched=clockDurations.first(where:{Self.limit($0)==limit && Self.divider($0)==divider}) {return matched}
        return durations.first {Self.limit($0)==limit && Self.divider($0)==divider}
    }

    static func selector(_ seconds: Int) -> Int {
        switch seconds {
        case 1: return PXIeRingOne
        case 2: return PXIeRingTwo
        case 3: return PXIeRingThree
        case 5: return PXIeRingClockFive
        case 6: return PXIeRingClockSix
        case 9: return PXIeRingClockNine
        case 15: return PXIeRingClockFifteen
        case 18: return PXIeRingEighteen
        case 45: return PXIeRingFortyFive
        case 180: return PXIeRing180
        case 900: return PXIeRing900
        case 12: return PXIeRingTwelve
        case 4: return PXIeRingFour
        case 10: return PXIeRingTen
        case 30: return PXIeRingThirty
        case 8: return PXIeRingEight
        case 60: return PXIeRingSixty
        case 16: return PXIeRingSixteen
        case 120: return PXIeRing120
        case 20: return PXIeRingTwenty
        case 150: return PXIeRing150
        case 40: return PXIeRingForty
        case 300: return PXIeRing300
        default: return 0
        }
    }

    static func limit(_ seconds: Int) -> Int {
        Int(PXIeRingLimit(UInt32(selector(seconds))))
    }

    // A check is only available through the conditioned stream path.
    // The earlier 5 s profile and the ordered sweep are separate sessions.
    static let clockDurations=[5,6,9,15]
    static func clockCheck(_ seconds:Int) -> Bool { clockDurations.contains(seconds) }
    static func sweepReceipt(_ board:[String:Int]) -> Bool {
        guard let limit=board["RingLimit"],let divisor=board["StreamDivisor"],
              let seconds=duration(limit:limit,divider:divisor) else {return false}
        return clockCheck(seconds)
    }
    static func clockPoint(_ round:Int,key:Int?,seconds:Int=5)->Bool {
        guard let n=UInt32(exactly:round),let key,let raw=UInt64(exactly:key) else {return false}
        return PXIeClockRequest(UInt32(selector(seconds)),n,raw) != 0
    }
    static func clockDuration(round:Int,sweep:Bool) -> Int? {
        guard let n=UInt32(exactly:round) else {return nil}
        return clockDurations.first { ($0 != 5)==sweep && PXIeClockPointIndex(UInt32(selector($0)),n)>0 }
    }
    var identityOK: Bool {
        guard ["A","B"].contains(card), ["directDMA","fixture"].contains(origin),
              !Self.clockCheck(seconds) || (pairedArm==nil && Self.clockPoint(round,key:front?.fields["RingFrontKey"],seconds:seconds)),
              (83...9999).contains(probeVersion), Self.accepts(seconds,version:probeVersion),logicalWindows>0,
              stats.seekWaits.map({probeVersion>=220 && $0.valid(frames)}) ?? true,
              let n=UInt64(registryID.dropFirst(2),radix:16), n>0, registryID=="0x"+String(n,radix:16),
              frameLimit>0,(1...frameLimit).contains(frames), sha256.utf8.count==64,
              referenceSource=="PXI_Clk10", !calibrated, !timebaseVerified, !synchronized,
              summary.count==16, control.count==16, trace.count==16,
              Int((summary[10]>>16)&0xffff)==(front?.tag ?? 0) else {return false}
        guard (summary[4]&0xffffffff)==layout.block else {return false}
        if let rate=layout.bulk {
            guard seconds==rate.seconds,probeVersion>=rate.minimumVersion,normalInputClock,finiteSource==PXIeRingAfterFront,
                  front?.fields["RingFrontKey"]==1000,front?.tag==0,front?.gateTag==nil,
                  stats.peakOutstanding>0,stats.peakOutstanding<=PXIeBulkSlots,
                  summary[3]==(UInt64(1)<<32|UInt64(rate.divisor)),
                  trace[7]==(UInt64(layout.block)<<32|UInt64(rate.divisor)),
                  stats.retainedBytes==groups*8 else {return false}
        }
        if layout.doubleWindow {
            guard seconds==1,probeVersion>=268,normalInputClock,summary[10]==0x400,
                  front?.fields["RingFrontKey"]==1000,front?.tag==0,front?.gateTag==nil,
                  stats.peakOutstanding>0,stats.peakOutstanding<=PXIeDoubleSlots,
                  trace[7]==(UInt64(PXIeDoubleBlockBytes)<<32|500),stats.retainedBytes==groups*8
            else {return false}
        }
        if let front {
            guard front.valid(version:probeVersion),finiteSource==PXIeRingAfterFront,
                  pairedArm==nil || (probeVersion>=121 && (front.tag==0 || probeVersion>=146)) else {return false}
        } else if finiteSource==PXIeRingAfterFront {return false}
        guard front?.gateTag==(sharedStart?.edgeKey==nil ? nil:sharedStart?.tag),validStimulus else {return false}
        if let sharedStart,!sharedStart.accepts(self,id:n) {return false}
        if let arm=pairedArm {
            let passOK=round==1 ? previousStop==0 :
                Self.duoContinuation(version:probeVersion,seconds:seconds,round:round,previous:previousStop) &&
                !circular && !layout.doubleWindow && sharedStart==nil && front?.fields["RingFrontKey"]==1000 &&
                front?.tag==0 && front?.gateTag==nil && finiteSource==PXIeRingAfterFront && validPrior
            return Self.duoSelector(seconds,version:probeVersion) != nil && arm.valid && passOK &&
                (finiteSource==0 || (front != nil && probeVersion>=121)) && stats.peakOutstanding==1 && stats.lastAcknowledgement==frames-1
        }
        return true
    }

    var round:Int {summary.count==16 ? 1+Int(summary[10]&0xff):0}
    var finiteSource:Int {
        summary.count==16 ? Int((summary[10]&0xffff)>>PXIeRingSourceShift) : -1
    }
    var previousStop:Int {summary.count==16 ? Int(summary[10]>>32):0}

    static func plausibleStop(_ x:Int,frames:Int=1,flowLimit:Int=0)->Bool {
        if flowLimit != 0 {
            return [PXIeFlowLimit,PXIeLongFlowLimit].contains(flowLimit) && (1...flowLimit).contains(frames) &&
                PXIeFlowComplete(UInt32(frames)) != 0 && x>=0 && x<PXIeLongFlowCursorLimit && x%64==0 &&
                PXIeFlowWithin(UInt32(frames-1),UInt32(x),UInt32(flowLimit)) != 0
        }
        return (1...PXIeRingMaxCount).contains(frames) && x>=frames*PXIeStreamBlockBytes+64+PXIeStreamOverlap+PXIeStreamGuard &&
            x<PXIeRingStride && x%64==0
    }

    // A repeated pair always starts from a fresh producer. The previous
    // cursor is a cross-check, never the start of contiguous samples.
    static func duoContinuation(version:Int,seconds:Int,round:Int,previous:Int)->Bool {
        version>=Int(PXIeDuoRepeatAPI)-0x51600000+5 && seconds==20 &&
        (2...Int(PXIeDuoRepeatLimit)).contains(round) && plausibleStop(previous,frames:PXIeRingFourCount)
    }

    var validPrior:Bool {
        guard summary.count==16,trace.count==16,validStimulus,(0...PXIeRingAfterFront).contains(finiteSource),
              !Self.clockCheck(seconds) || (Self.accepts(seconds,version:probeVersion) &&
                  Self.clockPoint(round,key:front?.fields["RingFrontKey"],seconds:seconds)),
              (front != nil)==(finiteSource==PXIeRingAfterFront),
              pairedArm==nil || Self.duoSelector(seconds,version:probeVersion) != nil,
              pairedArm==nil || (front?.tag ?? 0)==0 || probeVersion>=146,
              Int((summary[10]>>16)&0xffff)==(front?.tag ?? 0),
              probeVersion>=87 || finiteSource==0,
              trace[15]==0 || (round==1 && (1...PXIeRingAfterDepth).contains(finiteSource) && trace[15]==UInt64(PXIeRecordSegments)) else {return false}
        if Self.wraps(seconds) {
            return Self.accepts(seconds,version:probeVersion) && round==1 && previousStop==0 && trace[14]==0 && trace[15]==0 &&
                (finiteSource==0 || finiteSource==PXIeRingAfterFront) &&
                Self.plausibleStop(Int(summary[2]&0xffffffff),frames:frames,flowLimit:Self.limit(seconds))
        }
        if probeVersion==83 {return summary[10]==0 && trace[14]==0}
        guard (1...PXIeRingRounds).contains(round),layout.stable(Int(summary[2]&0xffffffff),count:frames,seconds:seconds)
        else {return false}
        if round==1 {return previousStop==0 && trace[14]==0}
        return layout.previous(previousStop,version:probeVersion) && (trace[14]==0 || trace[14]==UInt64(previousStop))
    }

    static func depthCounts(_ boards:[[String:Int]]) -> [Int]? {
        guard boards.count==2, SharedCapture.completed(boards) else {return nil}
        var done=[Int]()
        for p in boards {
            let short=SharedCapture.waveFields(p)
            guard DMAWave.published(short),DMAWave.published(short,record:2),
                  let checks=p["Recheck"],(2...3).contains(checks),p["PCICommand"]==0 else {return nil}
            let fields=p.filter{$0.key.hasPrefix("Depth")}
            if fields.isEmpty {done.append(0);continue}
            guard fields.count==12,let n=p["DepthClosed"],(1...2).contains(n),p["DepthSlot"]==n-1,
                  p["DepthReady"]==1,p["DepthRestored"]==1,p["DepthFailure"]==0,
                  p["DepthCompleted"]==PXIeDepthCount,p["DepthMatches"]==PXIeDepthCount-1,
                  p["DepthAnchor"]==1,let first=p["DepthFirst"],let stop=p["DepthStop"],
                  (0..<(PXIeCrossStride/8)).contains(first),first%8==0,stop%64==0,
                  stop<=(PXIeCrossStride),first/16*128+(PXIeDepthPre+PXIeDepthPost)*8+128<=stop,
                  let peak=p["DepthMaxUS"],let total=p["DepthTotalUS"],
                  (0..<50000).contains(peak),(peak...peak*PXIeDepthCount).contains(total) else {return nil}
            done.append(n)
        }
        return done
    }

    // Evaluate all previous capture evidence on both cards before choosing
    // the next writer. Never hide a failed or half-finished stream.
    static func predecessor(_ boards:[[String:Int]]) -> Int? {
        guard boards.count==2 else {return nil}
        let base=boards.map { $0.filter { !$0.key.hasPrefix("Stream") && !$0.key.hasPrefix("Ring") } }
        if base.contains(where:{$0["TrimReady"] != nil}) {
            guard base.allSatisfy(RingFront.prepared),
                  base[0]["ProbeVersion"]==base[1]["ProbeVersion"] else {return nil}
            return PXIeRingAfterFront
        }
        if base.contains(where: { p in p.keys.contains { $0.hasPrefix("Cross") || $0.hasPrefix("Depth") } }) {
            guard depthCounts(base)==[2,2] else {return nil}
            return PXIeRingAfterDepth
        }
        guard let prior=StreamBlocks.priorRounds(base[0]),StreamBlocks.priorRounds(base[1])==prior else {return nil}
        return prior
    }

    // Trim was read back before this stream. Its original verifier checks
    // the unmodified preparation prefix, only after both journals agree
    // that the last transfer is closed and its front end has been released.
    static func trimContext(_ pair:[[String:Int]])->[[String:Int]] {
        guard predecessor(pair)==PXIeRingAfterFront,
              let a=closedRound(pair[0],source:PXIeRingAfterFront),
              let b=closedRound(pair[1],source:PXIeRingAfterFront),a==b || a==b+1 else {return pair}
        if pair.contains(where:{$0["RingLimit"]==PXIeDoubleCount}) {
            guard a==1,pair[0]["RingLimit"]==PXIeDoubleCount,b==0 || pair[1]["RingLimit"]==PXIeDoubleCount,
                  pair.allSatisfy({RingFront.settings($0)==1000}) else {return pair}
        }
        return pair.map{$0.filter{ !$0.key.hasPrefix("Ring") && !$0.key.hasPrefix("Stream") }}
    }

    static func finiteRounds(_ predecessor:Int) -> Int {
        predecessor==PXIeRingAfterFront ? 0:predecessor==PXIeRingAfterDepth ? 1:predecessor
    }

    /// The driver sees the shared stop bit until it closes the receipt.
    /// A full last page alone is insufficient evidence for another arm.
    static func validDuoReady(_ p:[String:Int],closed:Bool=true)->Bool {
        let version=p["ProbeVersion"] ?? 0
        let hasBit=version>=Int(PXIeDuoReadyAPI)-0x51600000+5 && p["RingDuo"]==1 &&
            p["RingSource"]==PXIeRingAfterFront && p["RingFrontKey"]==1000 &&
            p["StreamDivisor"]==6250 && p["RingLimit"]==PXIeRingFourCount &&
            p["RingFrontGate"]==nil && !p.keys.contains(where:{$0.hasPrefix("RingStart")})
        guard hasBit else {return p["RingDuoReady"]==nil}
        guard let bit=p["RingDuoReady"] else {return false}
        return bit==0 || (bit==1 && closed && p["RingEarly"]==0 &&
            p["StreamCompleted"]==PXIeRingFourCount && (1..<Int(PXIeDuoRepeatLimit)).contains(p["RingClosed"] ?? 0))
    }

    static func closedRound(_ p:[String:Int],source:Int=0)->Int? {
        let version=p["ProbeVersion"] ?? 0
        guard (0...PXIeRingAfterFront).contains(source),source==0 || version>=87,
              source==PXIeRingAfterFront ? RingFront.prepared(p) : (RingFront.subset(p).isEmpty && p["TrimReady"]==nil),
              StreamBlocks.priorRounds(p)==(source>=PXIeRingAfterDepth ? 0:source),
              p["PCICommand"]==0,let recheck=p["Recheck"],recheck>=2,
              !p.contains(where:{ pair in
                  p.hasLiveActivity(pair.key) || ["Repeat","Preview","Response","Listen"].contains(where:pair.key.hasPrefix) ||
                  (source != PXIeRingAfterDepth && (pair.key.hasPrefix("Cross") || pair.key.hasPrefix("Depth"))) ||
                  ((pair.key.hasSuffix("Failure") || pair.key.hasSuffix("Retained")) && pair.value != 0)
              }) else {return nil}
        if !p.keys.contains(where:{$0.hasPrefix("Stream") || $0.hasPrefix("Ring")}) {return 0}
        guard validDuoReady(p) else {return nil}
        if source==PXIeRingAfterFront {
            guard let key=RingFront.settings(p),RingFront.validFields(RingFront.subset(p),key:key,version:version),
                  p["RingDuo"]==nil || p["RingFrontKey"]==key || version>=146 else {return nil}
        }
        if let marker=p["RingFrontGate"] {
            guard p["RingDuo"]==1,p["RingStart"]==marker,p["StreamDivisor"]==6250,
                  let n=p["RingLimit"],let t=duration(limit:n,divider:6250),
                  let value=UInt64(exactly:marker),
                  duoSelector(t,version:version,sharedStart:true,gateKey:Int(PXIeDuoGateChoice(value))) != nil,
                  p["RingRound"]==1,p["RingStartPulse"]==0 else {return nil}
        }
        if p["RingNoStart"] != nil || RingStep.decode(p,version:version)?.quiet==true {
            return quietRegistry(p,version:version,source:source) ? 1:nil
        }
        let layout=RingLayout(limit:p["RingLimit"] ?? 0)
        guard let round=p["RingRound"],(1...PXIeRingRounds).contains(round),p["RingClosed"]==round,
              let prev=p["RingPrevious"],round==1 ? prev==0 : layout.previous(prev,version:version),
              let count=p["StreamCompleted"],let limit=p["RingLimit"],
              let divider=p["StreamDivisor"],let seconds=duration(limit:limit,divider:divider),
              accepts(seconds,version:version),(1...limit).contains(count),
              p["RingWindowBytes"]==(layout.units>1 ? layout.window:nil),
              !wraps(seconds) || (round==1 && (source==0 || source==PXIeRingAfterFront) &&
                ((p["RingDuo"]==nil && p["RingTickets"]==nil) ||
                 (duoSelector(seconds,version:version) != nil && p["RingDuo"]==1 && p["RingTickets"]==count+1 &&
                  p["RingHighWater"]==1 && p["RingAck"]==count-1))),
              p["RingEarly"]==(count<limit ? 1:0),
              let stable=p["StreamStable"],layout.stable(stable,count:count,seconds:seconds),
              let high=p["RingHighWater"],(1...min(layout.slots,count)).contains(high),
              let ack=p["RingAck"],(max(0,count-high)..<count).contains(ack),
              p["StreamMatches"]==(layout.turns ? Int(PXIeSweepMatches(UInt32(count),layout.largeFlag)):
                   wraps(seconds) ? Int(PXIeFlowMatches(UInt32(count))):count-1),p["StreamEntered"]==count,
              p["StreamReady"]==1,p["StreamRestored"]==1,p["StreamIdle"]==1,
              p["StreamStopped"]==65535,p["StreamFailure"]==0,p["StreamFlags"]==0x7c7f,
              p["StreamBias"]==0,p["StreamRetained"]==0,p["StreamPrior"]==finiteRounds(source),
              (version>=87 ? p["RingSource"]==source : p["RingSource"]==nil)
        else {return nil}
        if round>1 && (p["RingDuo"] != nil || p["RingTickets"] != nil) {
            guard duoContinuation(version:version,seconds:seconds,round:round,previous:prev),
                  p["RingDuo"]==1,p["RingTickets"]==count+1,high==1,ack==count-1,
                  source==PXIeRingAfterFront,p["RingFrontKey"]==1000,RingFront.settings(p)==1000,
                  p["RingFrontGate"]==nil,!p.keys.contains(where:{$0.hasPrefix("RingStart")})
            else {return nil}
        }
        if RingStep.present(p) && (version<206 || RingStep.decode(p,version:version)?.seconds != seconds ||
            source != PXIeRingAfterFront || round != 1 ||
            p["RingDuo"] != nil || p["RingTickets"] != nil || p.keys.contains(where:{$0.hasPrefix("RingStart")})) {return nil}
        let sweep=clockCheck(seconds)
        let single=source==PXIeRingAfterFront && p["RingDuo"]==nil && !RingStep.present(p) && !wraps(seconds)
        if let rate=layout.bulk {
            guard version>=rate.minimumVersion,single,seconds==rate.seconds,p["RingFrontKey"]==1000,divider==rate.divisor,
                  p["RingTickets"]==nil,p["RingFrontGate"]==nil,!p.keys.contains(where:{$0.hasPrefix("RingStart")})
            else {return nil}
        }
        if limit==PXIeDoubleCount {
            guard version>=268,single,seconds==1,round==1,p["RingFrontKey"]==1000,p["RingTickets"]==nil,
                  p["RingFrontGate"]==nil,!p.keys.contains(where:{$0.hasPrefix("RingStart")}) else {return nil}
        }
        if sweep && (!single || !clockPoint(round,key:p["RingFrontKey"],seconds:seconds)) {return nil}
        if sweep || (single && layout.hasFrontClock(seconds,version:version)) {
            guard p["StreamClockSteps"]==31,p["StreamClockRatio"]==(0x02000000 | divider) else {return nil}
        } else if single && version>=228 {
            guard p["StreamClockSteps"]==0,p["StreamClockRatio"]==divider else {return nil}
        } else if p["StreamClockSteps"] != nil || p["StreamClockRatio"] != nil {return nil}
        return round
    }

    /// Evaluate the preparation and both completed journals together.
    /// One immutable copy can answer all duration choices for this snapshot.
    /// A live request builds its own history from the newly read boards.
    struct SingleHistory: Sendable {
        fileprivate let boards:[[String:Int]]
        fileprivate let a,b:Int
        let source:Int

        init?(_ boards:[[String:Int]]) {
            guard boards.allSatisfy({ $0["RingDuo"]==nil && $0["RingTickets"]==nil }),
                  let source=RingReport.predecessor(boards),
                  let a=RingReport.closedRound(boards[0],source:source),
                  let b=RingReport.closedRound(boards[1],source:source) else {return nil}
            self.boards=boards
            self.source=source
            self.a=a
            self.b=b
        }
    }

    /// Only one card is eligible. The caller must validate its retained data
    /// and close the round before either card can start again.
    static func nextRound(_ boards:[[String:Int]],card:String,seconds:Int?=nil,stepKey:Int?=nil,waitKey:Int?=nil,doubleWindow:Bool=false,bulk:BulkRate?=nil)->Int? {
        guard let history=SingleHistory(boards) else {return nil}
        return nextRound(history,card:card,seconds:seconds,stepKey:stepKey,waitKey:waitKey,doubleWindow:doubleWindow,bulk:bulk)
    }

    static func nextRound(_ history:SingleHistory,card:String,seconds:Int?=nil,stepKey:Int?=nil,waitKey:Int?=nil,doubleWindow:Bool=false,bulk:BulkRate?=nil)->Int? {
        let boards=history.boards,source=history.source,a=history.a,b=history.b
        let rates=boards.map {BulkRate(limit:$0["RingLimit"] ?? 0)}
        if let bulk {
            // A and B each need their own completely closed turn. A later
            // rate may be selected only after both finish the same profile.
            func canContinue(_ i:Int)->Bool {
                guard let rate=rates[i],rate.turns else {return true}
                let row=boards[i]
                return bulk.turns && row["RingEarly"]==0 && row["StreamCompleted"]==rate.count &&
                    rate.acceptsTerminal(row["StreamStable"] ?? 0)
            }
            let priorA=BulkRate.terminal(at:boards[0]["RingPrevious"] ?? 0)
            let priorB=BulkRate.terminal(at:boards[1]["RingPrevious"] ?? 0)
            guard !doubleWindow,seconds==bulk.seconds,stepKey==nil,waitKey==nil,source==PXIeRingAfterFront,b<PXIeRingRounds,
                  boards.allSatisfy({($0["ProbeVersion"] ?? 0)>=bulk.minimumVersion && $0["Recheck"]==2 && RingFront.settings($0)==1000}),
                  boards[0]["ProbeVersion"]==boards[1]["ProbeVersion"],(a==0 || rates[0] != nil),(b==0 || rates[1] != nil),
                  (card=="A" && a==b && rates[0]==rates[1] && priorA==priorB && canContinue(0) && canContinue(1)) ||
                  (card=="B" && a==b+1 && rates[0]==bulk && canContinue(1) &&
                   (rates[1]?.turns==true ? rates[1]?.acceptsTerminal(boards[0]["RingPrevious"] ?? 0)==true:priorA==nil))
            else {return nil}
            return b+1
        }
        guard !rates.contains(where:{$0 != nil}) else {return nil}
        if doubleWindow {
            guard seconds==1,stepKey==nil,waitKey==nil,source==PXIeRingAfterFront,b==0,
                  boards.allSatisfy({($0["ProbeVersion"] ?? 0)>=268 && $0["Recheck"]==2 && RingFront.settings($0)==1000}),
                  boards[0]["ProbeVersion"]==boards[1]["ProbeVersion"],
                  (card=="A" && a==0) || (card=="B" && a==1 && boards[0]["RingLimit"]==PXIeDoubleCount)
            else {return nil}
            return 1
        }
        if boards.contains(where:{$0["RingLimit"]==PXIeDoubleCount}) {return nil}
        if stepKey != nil || waitKey != nil {
            let passive=waitKey != nil
            guard (stepKey==nil) != (waitKey==nil),source==PXIeRingAfterFront,let seconds,b==0,
                  boards.allSatisfy({$0["Recheck"]==2}),let version=boards[0]["ProbeVersion"],
                  boards[1]["ProbeVersion"]==version,passive || seconds==40,
                  let selected=RingFront.settings(boards[card=="A" ? 0:1]),
                  version>=208 && passive || boards.allSatisfy({RingFront.settings($0)==1000}),
                  (passive ? waitKey.flatMap {RingStep.waitMarker($0,preset:selected,version:version,seconds:seconds)}:
                             stepKey.flatMap(RingStep.marker)) != nil,version>=206,
                  (card=="A" && a==0) || (card=="B" && a==1 && RingStep.decode(boards[0],version:version)?.seconds==seconds && RingStep.waitPresent(boards[0])==passive) else {return nil}
            return 1
        }
        if boards.contains(where:RingStep.present) {return nil}
        let active=boards.contains(where:sweepReceipt)
        if seconds.map(clockCheck)==true || active {
            // At the transition A can be on the new rate while B still
            // reports the preceding one. Each card must match its own
            // closed ordinal and both must belong to the same sweep.
            let sweep=active ? boards[0]["RingLimit"] != PXIeRingClockCount:seconds != 5
            let next=b+1
            guard source==PXIeRingAfterFront,
                  (a==b && card=="A") || (a==next && card=="B"),
                  let duration=clockDuration(round:next,sweep:sweep),
                  seconds==nil || seconds==duration else {return nil}
            for (board,prior) in zip(boards,[a,b]) {
                guard accepts(duration,version:board["ProbeVersion"] ?? 0),board["Recheck"]==2,
                      RingFront.settings(board)==Int(pxieTomicLivePreset(10000,20)) else {return nil}
                if prior>0 {
                    guard let priorDuration=clockDuration(round:prior,sweep:sweep),
                          board["RingLimit"]==limit(priorDuration),board["StreamClockSteps"]==31
                    else {return nil}
                }
            }
            return next
        }
        let first=wrappingDuration(boards[0])
        if let seconds {
            if card=="B" && first != (wraps(seconds) ? seconds:nil) {return nil}
            if wraps(seconds) && (!(source==0 || source==PXIeRingAfterFront) || b != 0 ||
                (card=="A" && a != 0) ||
                boards.contains(where:{!accepts(seconds,version:$0["ProbeVersion"] ?? 0)})) {return nil}
        }
        if first != nil || wrappingDuration(boards[1]) != nil {
            return a==1 && b==0 && card=="B" ? 1:nil
        }
        if card=="A" && a==b && a<PXIeRingRounds {return a+1}
        if card=="B" && a==b+1 {return a}
        return nil
    }

    static func canStart(_ boards:[[String:Int]],card:String)->Bool {
        nextRound(boards,card:card) != nil
    }

    func checkRegistry(_ fields:[String:Int],closed:Bool=true) -> Bool {
        let quiet=validNoStart
        guard quiet || (identityOK && validPrior),origin=="directDMA" else {return false}
        if let pulse=front?.pfi1 {
            guard pulse.valid,pulse.round==round,PFI1Burst.read(fields)==pulse else {return false}
        } else if fields["PFI1Round"]==round {return false}
        var expected=["RingLimit":frameLimit,"RingEarly":stoppedEarly ? 1:0,
                      "RingHighWater":stats.peakOutstanding,"RingAck":stats.lastAcknowledgement,
                      "StreamReady":quiet ? 0:1,"StreamPrior":Self.finiteRounds(finiteSource),"StreamFailure":0,"StreamFlags":0x7c7f,
                      "StreamEntered":frames,"StreamCompleted":frames,"StreamMatches":stats.matches,
                      "StreamBias":0,"StreamDivisor":divisor,"StreamIdle":1,"StreamStopped":65535,
                      "StreamStable":Int(summary[2]&0xffffffff),"StreamRetained":0,"StreamRestored":1,
                      "StreamReads":Int(control[2]&0xffffffff),"StreamWrites":Int(control[2]>>32)]
        if layout.units>1 {expected["RingWindowBytes"]=layout.window}
        if quiet {expected["RingNoStart"]=1}
        if let front {
            // The sweep preset is the low half of the key. Retain the entire
            // key for the exact register comparison including the position tag.
            guard fields["ProbeVersion"]==probeVersion,RingFront.prepared(fields),
                  let preset=RingFront.settings(fields),
                  RingFront.validFields(front.fields,key:preset,version:probeVersion) else {return false}
            expected.merge(front.fields){_,v in v}
        }
        if let sharedStart {
            expected.merge(sharedStart.registry){_,v in v}
        }
        if Self.clockCheck(seconds) || normalInputClock {
            expected["StreamClockSteps"]=31
            expected["StreamClockRatio"]=0x02000000 | divisor
        } else if singleFrontClock {
            expected["StreamClockSteps"]=0
            expected["StreamClockRatio"]=divisor
        }
        if pairedArm != nil {
            expected["RingDuo"]=1
            expected["RingTickets"]=frames+1
        }
        if probeVersion>=87 {expected["RingSource"]=finiteSource}
        if probeVersion>=84 {
            expected["RingRound"]=round
            expected["RingClosed"]=closed ? round:round-1
            expected["RingPrevious"]=previousStop
        }
        guard Self.validDuoReady(fields,closed:closed) else {return false}
        if let ready=fields["RingDuoReady"] {expected["RingDuoReady"]=ready}
        return expected==fields.filter {$0.key.hasPrefix("Stream") || $0.key.hasPrefix("Ring")}
    }
}


extension RingReport {
    // A passive edge can time out while the controller stays armed. This
    // receipt proves a zero cursor before and after stop. It must never
    // satisfy the waveform decoder or contribute timing/voltage estimates.
    var validNoStart:Bool {
        guard ["A","B"].contains(card),["directDMA","fixture"].contains(origin),
              stats==RingStats(),
              let n=UInt64(registryID.dropFirst(2),radix:16),n>0,registryID=="0x"+String(n,radix:16),
              referenceSource=="PXI_Clk10",!calibrated,!timebaseVerified,!synchronized,
              sha256==RingFormat.hex(SHA256.hash(data:Data())),
              let front,front.valid(version:probeVersion),
              let first=front.fields["RingFrontSetupUS"],let last=front.fields["RingFrontReleaseUS"],
              control.count==16,trace.count==16 else {return false}
        let gateTrace:[UInt64],extraReads:Int,extraWrites:Int,elapsed:UInt64
        if let start=sharedStart {
            guard let key=start.edgeKey,Self.duoSelector(seconds,version:probeVersion,sharedStart:true,gateKey:key) != nil,
                  start.expired,stimulus==nil,front.gateTag==start.tag,front.tag==start.heldTag,
                  front.fields["RingFrontLevel"]==start.gateCodes,let arm=pairedArm,arm.valid,arm==start.arm,
                  start.validatesGate(card:card,id:n,running:false,version:probeVersion,seconds:seconds)
            else {return false}
            gateTrace=[0,0,0]
            extraReads=(start.source ? 67+6*start.gateChecks:63)+3
            extraWrites=(start.source ? 25+3*start.gateChecks:19)+6
            elapsed=start.words[31]-start.words[30]
        } else {
            guard RingStep.waitSelector(seconds,version:probeVersion) != nil,
                  pairedArm==nil,front.gateTag==nil,let gate=stimulus,gate.quiet,gate.seconds==seconds
            else {return false}
            gateTrace=gate.trace
            extraReads=probeVersion>=238 ? 1:0;extraWrites=0
            elapsed=UInt64(gate.stagedUS+gate.elapsedUS)
        }
        func lo(_ word:UInt64)->Int {Int(word&0xffffffff)}
        func hi(_ word:UInt64)->Int {Int(word>>32)}
        func pair(_ a:Int,_ b:Int)->UInt64 {UInt64(a)|(UInt64(b)<<32)}
        let idle=lo(trace[4]),serial=hi(trace[4]),config=lo(trace[5])
        guard summary==[0,1<<32,0,pair(divisor,1),pair(30720,256),pair(PXIeRingStride,Self.deadline(seconds)),
                        0,0,0,0,0x400|(UInt64(front.tag)<<16),UInt64(Self.limit(seconds)),0,0,0,0],
              trace[0]==0 || trace[0]==pair(4,4),[0,2].contains(lo(trace[1])),hi(trace[1])==16,
              lo(trace[1])==lo(trace[2]),[0x13,0xd3].contains(hi(trace[2])),
              trace[3]==pair(0x8e0,0x80000440),(3...384).contains(idle),
              (4...512).contains(serial),(4...512).contains(config),hi(trace[5])&3==2,
              Array(trace[6...10])==[pair(2048,PXIeRingStride),pair(divisor,30720),0xf004,1,0x102],
              Array(trace[11...13])==gateTrace,trace[14]==0,trace[15]==0,
              control[3]>=UInt64(first+last)+elapsed,control[3]<500000,
              [lo(control[15]),hi(control[15])].allSatisfy({$0 & ~0x40000 == 0x402}) else {return false}
        let expected:[UInt64]=[10<<32,0x100007c7f,pair(93+idle+serial+config+extraReads,50+2*idle+extraWrites),control[3],0,
                               pair(1,2),pair(2,1),pair(1,4),0,0,0,0,pair(0xc03^front.loadMask,divisor),0xd3,
                               pair(65535,65535),control[15]]
        return control==expected
    }

    private static func quietRegistry(_ p:[String:Int],version:Int,source:Int)->Bool {
        guard version>=207,source==PXIeRingAfterFront,let writes=p["StreamWrites"],let reads=p["StreamReads"]
        else {return false}
        var extra=[String:Int]()
        let seconds:Int,moreReads:Int,moreWrites:Int
        if let marker=p["RingFrontGate"] {
            guard version>=213,let raw=UInt32(exactly:marker),PXIeDuoGateChoice(UInt64(raw)) != 0,
                  !RingStep.present(p) else {return false}
            let source=PXIeDuoSource(raw) != 0
            guard let n=p["RingLimit"],let t=duration(limit:n,divider:6250),
                  duoSelector(t,version:version,sharedStart:true,gateKey:Int(PXIeDuoGateChoice(UInt64(raw)))) != nil
            else {return false}
            seconds=t
            moreReads=(source ? 67+6*Int(PXIeRingGatePolls):63)+3
            moreWrites=(source ? 25+3*Int(PXIeRingGatePolls):19)+6
            extra=["RingStart":marker,"RingStartReady":1,"RingStartClosed":1,"RingStartPolls":3,
                   "RingStartPins":127,"RingStartPulse":0,"RingDuo":1,"RingTickets":1]
        } else {
            guard let gate=RingStep.decode(p,version:version),gate.quiet else {return false}
            seconds=gate.seconds
            moreReads=version>=238 ? 1:0
            moreWrites=0
        }
        guard (56+moreWrites...818+moreWrites).contains(writes),(writes-moreWrites)%2==0,
              (104+moreReads...1501+moreReads).contains(reads),
              (8...1024).contains(reads-moreReads-(writes-moreWrites-50)/2-93) else {return false}
        var required=["RingNoStart":1,"RingLimit":limit(seconds),"RingSource":source,"RingClosed":1,"RingRound":1,
                      "RingAck":0,"RingHighWater":0,"RingPrevious":0,"RingEarly":0,
                      "StreamEntered":0,"StreamCompleted":0,"StreamMatches":0,"StreamReady":0,
                      "StreamFailure":0,"StreamBias":0,"StreamRetained":0,"StreamRestored":1,
                      "StreamStable":0,"StreamStopped":65535,"StreamFlags":0x7c7f,"StreamIdle":1,
                      "StreamPrior":0,"StreamDivisor":divider(seconds),"StreamWrites":writes,"StreamReads":reads]
        required.merge(extra){_,value in value}
        return p.filter{($0.key.hasPrefix("Ring") && !$0.key.hasPrefix("RingFront")) ||
                        $0.key.hasPrefix("Stream")}==required
    }

    func noStartData() throws -> Data {
        guard validNoStart else {throw RingFormat.invalid}
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        return try encoder.encode(self)
    }

    static func openNoStart(_ url:URL) throws -> Self {
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else {throw RingFormat.invalid}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close()}
        var info=stat()
        guard fstat(fd,&info)==0,info.st_mode & S_IFMT == S_IFREG,(1...65536).contains(info.st_size)
        else {throw RingFormat.invalid}
        let data=try RingFormat.read(file,Int(info.st_size))
        let report=try JSONDecoder().decode(Self.self,from:data)
        guard try file.read(upToCount:1)?.isEmpty != false,try report.noStartData()==data else {throw RingFormat.invalid}
        return report
    }

    static func reopen(_ folder:URL,card:String,noStart:Bool) throws -> Self {
        return try outcome(folder,card:card,noStart:noStart).report
    }
    static func outcome(_ folder:URL,card:String,noStart:Bool) throws -> RingOutcome {
        guard ["A","B"].contains(card) else {throw RingFormat.invalid}
        let wave=folder.appendingPathComponent(card+".pxstream"),quiet=folder.appendingPathComponent(card+"-no-start.json")
        var info=stat()
        guard lstat((noStart ? wave:quiet).path,&info) != 0,errno==ENOENT else {throw RingFormat.invalid}
        let result:RingOutcome=try noStart ? .quiet(openNoStart(quiet)):.file(RingFile.open(wave))
        guard result.report.card==card else {throw RingFormat.invalid}
        return result
    }
}

enum RingOutcome {
    case file(RingFile)
    case quiet(RingReport)
    var report:RingReport {
        switch self {
        case .file(let saved): return saved.report
        case .quiet(let report): return report
        }
    }
    func waveform() throws -> RingFile {
        guard case .file(let result)=self else {throw ScopeError("No analog edge detected. Only the stop report is available")}
        return result
    }
}

/// Window ordinals in the UI and exports are one-based, including every
/// physical window at a wrap. Each marked window had one deferred read.
struct RingSeekWaits: Codable, Equatable {
    var count,firstWindow,lastWindow,maxPolls:Int

    func valid(_ frames:Int) -> Bool {
        firstWindow>=1 && firstWindow<=lastWindow && lastWindow<=frames &&
            count>0 && count<=lastWindow-firstWindow+1 &&
            (count==1)==(firstWindow==lastWindow) && (2...256).contains(maxPolls)
    }
}

struct RingStats: Codable, Equatable {
    fileprivate(set) var seekWaits:RingSeekWaits?

    fileprivate mutating func recordWait(_ polls:Int) {
        if var seen=seekWaits {
            seen.count+=1
            seen.lastWindow=frames+1
            seen.maxPolls=max(polls,seen.maxPolls)
            seekWaits=seen
        } else {
            seekWaits=RingSeekWaits(count:1,firstWindow:frames+1,lastWindow:frames+1,maxPolls:polls)
        }
    }

    fileprivate(set) var frames=0, matches=0, retainedBytes=0, peakOutstanding=0, lastAcknowledgement=0
    fileprivate(set) var firstReceiveUS=0, lastReceiveUS=0, maxMasterUS=0, totalMasterUS=0
    fileprivate(set) var firstProgress=0, lastProgress=0, lastPublished=0, minMargin=Int.max
    fileprivate(set) var firstEndUS=0, lastEndUS=0, maxBatch=0

    // The Mac clock is independent of the driver and ADC clocks. Exclude
    // the already received first transfer and all duplicated overlap.
    func hostBytesPerSecond(block:Int) -> Int? {
        guard block>0,retainedBytes>block,firstReceiveUS>=0,lastReceiveUS>firstReceiveUS else {return nil}
        let (value,overflow)=(retainedBytes-block).multipliedReportingOverflow(by:1_000_000)
        guard !overflow else {return nil}
        return value/(lastReceiveUS-firstReceiveUS)
    }
}

private enum RingFormat {
    static let prefix=Data("SD200R01".utf8)
    static let widePrefix=Data("SD200R02".utf8)
    static let bulkPrefix=Data("SD200R03".utf8)
    static let turnPrefix=Data("SD200R04".utf8)
    static let largePrefix=Data("SD200R05".utf8)
    static let eightPrefix=Data("SD200R06".utf8)
    static let header=16384
    static let sampleOffset=PXIeRingWords*8
    static let incoming=sampleOffset+PXIeStreamWindowBytes
    static let frame=incoming+16
    static let groups=PXIeStreamBlockBytes/8
    static let invalid=ScopeError("Stream file failed format, state or integrity verification")

    static func digest(_ bytes:Data) -> Data { Data(SHA256.hash(data:bytes)) }
    static func hex(_ bytes:SHA256.Digest) -> String { bytes.map { String(format:"%02x",$0) }.joined() }
    static func word(_ bytes:Data,_ offset:Int) -> UInt64 {
        bytes.withUnsafeBytes { UInt64(littleEndian:$0.loadUnaligned(fromByteOffset:offset,as:UInt64.self)) }
    }
    static func headerData(_ report: RingReport) throws -> Data {
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        let data=try encoder.encode(report)
        guard data.count<=header-48 else { throw invalid }
        var out=report.layout.eight ? eightPrefix:report.layout.large ? largePrefix:report.layout.turns ? turnPrefix:report.layout.bulk != nil ? bulkPrefix:report.layout.doubleWindow ? widePrefix:prefix
        var n=UInt64(data.count).littleEndian
        withUnsafeBytes(of:&n) {out.append(contentsOf:$0)}
        out.append(digest(data))
        out.append(data)
        out.append(Data(count:header-out.count))
        return out
    }
    static func read(_ f:FileHandle,_ n:Int) throws -> Data {
        guard let bytes=try f.read(upToCount:n), bytes.count==n else {throw invalid}
        return bytes
    }
    static func readHeader(_ f:FileHandle) throws -> RingReport {
        try decodeHeader(read(f,header))
    }
    static func decodeHeader(_ bytes:Data) throws -> RingReport {
        guard bytes.count==header,bytes.startIndex==0 else {throw invalid}
        let length=word(bytes,8)
        guard bytes.prefix(8)==prefix || bytes.prefix(8)==widePrefix || bytes.prefix(8)==bulkPrefix || bytes.prefix(8)==turnPrefix || bytes.prefix(8)==largePrefix || bytes.prefix(8)==eightPrefix,length>0,length<=UInt64(header-48) else {throw invalid}
        let end=48+Int(length)
        let payload=bytes.subdata(in:48..<end)
        guard digest(payload)==bytes[16..<48],bytes[end...].allSatisfy({$0==0}) else {throw invalid}
        let result=try JSONDecoder().decode(RingReport.self,from:payload)
        guard result.identityOK,(bytes.prefix(8)==widePrefix)==result.layout.doubleWindow,
              (bytes.prefix(8)==eightPrefix)==result.layout.eight,
              (bytes.prefix(8)==largePrefix)==(result.layout.large && !result.layout.eight),
              (bytes.prefix(8)==turnPrefix)==(result.layout.turns && !result.layout.large),
              (bytes.prefix(8)==bulkPrefix)==(result.layout.bulk != nil && !result.layout.turns) else {throw invalid}
        if result.pairedArm != nil || result.front != nil || result.probeVersion>=118, try headerData(result) != bytes {throw invalid}
        return result
    }
}

/// The producer checks DMA metadata, raw codes, time and overlap before
/// ACK. Its cumulative digest is only needed at STOP. Keep it in order on
/// a separate queue, using the exact same private frames. The independent
/// replay audit still computes its own digest synchronously.
private final class RingDigestWorker: @unchecked Sendable {
    private let queue=DispatchQueue(label:"com.allegro.sd200.ring.digest",qos:.userInitiated,
                                    autoreleaseFrequency:.workItem)
    private var hash=SHA256()

    func submit(_ data:Data) {
        queue.async { [weak self] in self?.hash.update(data:data) }
    }

    func digest()->String {queue.sync {RingFormat.hex(hash.finalize())}}
}

private struct RingAudit {
    let card,id:String
    let limit,periodNS:Int
    let layout:RingLayout
    private var hash=SHA256()
    private let digestWorker:RingDigestWorker?
    private var sameStatus=true
    private var first:StreamBlocks.Point?
    private var last:StreamBlocks.Point?
    private var previousTail=Data()
    private var circular:Bool {layout.turns || limit==PXIeFlowLimit || limit==PXIeLongFlowLimit}
    private var deadline:Int {
        layout.turns ? Int(PXIeTurnDeadline(UInt32(limit))):
        circular ? Int(PXIeFlowDeadline(UInt32(limit),UInt32(periodNS*5/4))):PXIeRingDeadlineUS/1000*periodNS
    }
    private(set) var arm:RingArmTime?
    private var startTag=0
    private var gateWords=[UInt64]()
    private var probePriorEnd:Int?
    private var probeNextLatch:Int?
    private var smallestDelay=Int.max
    private(set) var turns=[RingTurn]()
    private(set) var stats=RingStats()

    init(card:String,id:String,seconds:Int,layout:RingLayout = .ordinary,parallelDigest:Bool=false) throws {
        digestWorker=parallelDigest ? RingDigestWorker():nil
        self.card=card;self.id=id
        self.layout=layout
        limit=layout.limit(seconds)
        periodNS=layout.periodNS(seconds)
        guard periodNS>0,limit>0,["A","B"].contains(card) else { throw RingFormat.invalid }
    }
    static func low(_ x:UInt64) -> Int {Int(x&0xffffffff)}
    static func high(_ x:UInt64) -> Int {Int(x>>32)}

    @discardableResult
    mutating func accept(_ data: Data) throws -> StreamBlocks.Point {
        let index=stats.frames
        guard index<limit,data.count==layout.frame else {throw RingFormat.invalid}
        let lo=Self.low,hi=Self.high
        let v=(0..<PXIeRingWords).map {RingFormat.word(data,8*$0)}
        let position=StreamBlocks.Point(v,2)
        if let first,first.status != position.status {sameStatus=false}
        let i=UInt32(index)
        let turn=layout.turns ? PXIeSweepAt(i,layout.largeFlag):nil
        let absolute=turn.map {Int($0.start)} ?? (circular ? Int(PXIeFlowStart(i)):index*layout.block)
        let offset=absolute%PXIeRingStride
        let pace=turn.map {Int($0.pace)} ?? (circular ? Int(PXIeFlowPace(i)):absolute)
        let common=turn.map {Int($0.overlap)} ?? (circular ? Int(PXIeFlowOverlap(i)):PXIeStreamOverlap)
        let begin=lo(v[1]), end=hi(v[1])
        let receipt=RingFormat.word(data,layout.incoming)
        let total=RingFormat.word(data,layout.incoming+8)
        // The driver waits for 1,152 groups beyond the retained block.
        // A changing rate cannot be authenticated by header fields alone.
        let earliest=((1152+(pace+layout.block)/8)*periodNS+999)/1000
        let tag=hi(v[5]),ack=lo(v[5])
        let internalStep=PXIeRingStepChoice(UInt64(tag)) != 0 || PXIeRingWaitChoice(UInt64(tag)) != 0
        let timing=internalStep || (v[6]==0 && v[7]==0) ? nil:RingArmTime(beginUS:v[6],endUS:v[7])
        guard index==0 || (timing==arm && tag==startTag) else {throw RingFormat.invalid}
        if internalStep {
            let pair=[v[6],v[7]]
            guard periodNS==(PXIeRingFastWaitTag(UInt64(tag)) != 0 ? 5000:10000),limit==PXIeRingFourCount,position.status==0xc03,
                  index==0 || gateWords==pair else {throw RingFormat.invalid}
            gateWords=pair
            startTag=tag
            smallestDelay=min(smallestDelay,position.beforeUS+1-earliest)
        } else if tag != 0 {
            guard timing != nil,periodNS==5000,PXIeDuoStartLimit(UInt32(limit)) != 0,
                  tag==(card=="A" ? PXIeLaunchSource:PXIeLaunchListener) ||
                    (PXIeDuoGateChoice(UInt64(tag)) != 0 && (card=="A")==Bool(PXIeDuoSource(UInt32(tag)) != 0)) else {throw RingFormat.invalid}
            startTag=tag
            smallestDelay=min(smallestDelay,position.beforeUS+1-earliest)
        }
        if let t=timing {
            guard t.valid,PXIeDuoShape(UInt32(periodNS*5/4),UInt32(limit))==1,ack==index,
                  total==UInt64(index)+1,t.endUS-t.beginUS<=UInt64(position.beforeUS)
            else { throw RingFormat.invalid }
        }
        guard lo(v[0])==index, hi(v[0])==offset, position.fits(ring:true,periodNS:periodNS,flowLimit:circular ? limit:0),
              (periodNS==1000 && !circular) || position.beforeUS+1>=earliest,
              !circular || (layout.turns ?
                PXIeTurnWithin(UInt32(max(0,index-1)),UInt32(position.rawBytes),UInt32(limit)) != 0 &&
                PXIeTurnWithin(i,UInt32(position.rawBytes),UInt32(limit)) != 0 :
                PXIeFlowWithin(UInt32(max(0,index-1)),UInt32(position.rawBytes),UInt32(limit)) != 0),
              position.rawBytes>=pace+layout.window+PXIeStreamGuard+64,
              position.afterUS<=begin, begin<end,end<deadline,
              !layout.doubleWindow || (tag==0 && timing==nil && end<earliest+PXIeDoubleLagUS),
              position.beforeUS>=stats.lastEndUS, position.rawBytes>stats.lastProgress,
              ack<=index, ack>=stats.lastAcknowledgement,
              index-ack<layout.slots,
              total>UInt64(index),total<=UInt64(min(limit,index+layout.slots)),
              total>=UInt64(stats.lastPublished),
              receipt>=UInt64(stats.lastReceiveUS),receipt<UInt64(deadline+8_000_000) else {
            throw ScopeError("Stream window \(index+1) has invalid progress, handoff or timing")
        }
        let samples=data[RingFormat.sampleOffset..<layout.incoming]
        if index>0 && (common>previousTail.count || common>samples.count ||
                       (common==0 && !(circular && (turn?.part ?? PXIeFlowPart(i))==2)) ||
                       samples.prefix(common) != previousTail.suffix(common)) {
            throw ScopeError("Stream window \(index+1) overlap mismatch")
        }
        let wave=try DMAWave.checkRing(samples,card:card,id:id,link:Array(v[8..<24]),details:Array(v[24..<40]),
                                       offset:offset,doubleWindow:layout.doubleWindow,bulkWindow:layout.bulk != nil,largeWindow:layout.large,eightWindow:layout.eight,turn:layout.turns ? i:nil)
        if index==63 {probePriorEnd=end}
        if index==64 {probeNextLatch=position.beforeUS}
        if first==nil {first=position;stats.firstProgress=position.rawBytes;stats.firstEndUS=end;stats.firstReceiveUS=Int(receipt)}
        if let t=timing {
            arm=t
            turns.append(RingTurn(beginUS:t.beginUS+UInt64(begin),endUS:t.beginUS+UInt64(end)))
        }
        if let wait=wave.wait {stats.recordWait(wait)}
        stats.frames+=1
        stats.retainedBytes+=layout.retained(index,circular:circular).keep
        if index>0 && common>0 {stats.matches+=1}
        stats.lastAcknowledgement=ack
        stats.peakOutstanding=max(stats.peakOutstanding,stats.frames-ack)
        stats.maxMasterUS=max(stats.maxMasterUS,wave.masterUS)
        stats.totalMasterUS+=wave.masterUS
        stats.lastReceiveUS=Int(receipt)
        stats.lastPublished=Int(total)
        stats.maxBatch=max(stats.maxBatch,Int(total)-index)
        stats.lastEndUS=end
        stats.lastProgress=position.rawBytes
        stats.minMargin=min(stats.minMargin,position.rawBytes-absolute-layout.window)
        last=position
        if layout.turns {
            let commonNext=index+1<limit ? Int(PXIeSweepAt(i+1,layout.largeFlag).overlap):0
            previousTail=Data(samples.suffix(commonNext))
        } else {previousTail=circular ? Data(samples):Data(samples.suffix(PXIeStreamOverlap))}
        if let digestWorker {digestWorker.submit(data)}
        else {hash.update(data:data)}
        return position
    }

    func digest() -> String { digestWorker?.digest() ?? RingFormat.hex(hash.finalize()) }

    func verify(_ report:RingReport) throws {
        guard report.identityOK,card==report.card,id==report.registryID,stats==report.stats,
              arm==report.pairedArm,turns.count==(arm==nil ? 0:stats.frames),
              startTag==(report.stimulus?.tag ?? report.sharedStart?.tag ?? 0),
              gateWords==Array((report.stimulus?.trace ?? []).dropFirst()),
              smallestDelay>=(report.stimulus?.delay ?? report.sharedStart?.delay ?? 0),
              digest()==report.sha256,let first,let last,layout==report.layout,limit==report.frameLimit,periodNS==report.periodNS
        else {throw RingFormat.invalid}
        let s=report.summary,lo=Self.low,hi=Self.high,n=stats.frames
        let fresh=StreamBlocks.Point(s,6),final=StreamBlocks.Point(s,13)
        if let pulse=report.front?.pfi1 {
            guard pulse.valid,pulse.round==report.round,report.probeVersion>=291,
                  report.seconds==1,layout == .ordinary,periodNS==400,report.normalInputClock,
                  report.finiteSource==PXIeRingAfterFront,report.stimulus==nil,
                  report.pairedArm==nil,report.sharedStart==nil,sameStatus,
                  first.status==0xc03,fresh.status==0xc03,final.status==0xc03,
                  let prior=probePriorEnd,let next=probeNextLatch,
                  prior<=pulse.startUS,pulse.stopUS<=next else {throw RingFormat.invalid}
        }
        var totalLimit=deadline+150000
        if let front=report.front {
            if report.probeVersion>=174 && front.loadMask != 0 {
                let expected=0xc03^front.loadMask
                guard sameStatus,fresh.status==expected,first.status==expected,final.status==expected
                else {throw RingFormat.invalid}
            }
            if report.stimulus != nil || report.sharedStart?.edgeKey != nil {
                let expected=0xc03^front.loadMask
                guard sameStatus,first.status==expected,final.status==expected else {throw RingFormat.invalid}
            }
            guard let before=front.fields["RingFrontSetupUS"],let after=front.fields["RingFrontReleaseUS"],
                  UInt64(before+after+final.afterUS+(report.stimulus?.stagedUS ?? 0))<=report.control[3] else {throw RingFormat.invalid}
            if layout.bulk == .eight667 && report.probeVersion>=290 {
                guard (1..<160000).contains(before) else {throw RingFormat.invalid}
                totalLimit+=before
            }
        }
        guard lo(s[0])==n,hi(s[0])==n,lo(s[1])==stats.matches,hi(s[1])==1,
              stats.retainedBytes==report.groups*8,
              lo(s[3])==report.divisor,hi(s[3])==1,lo(s[4])==layout.block,hi(s[4])==256,
              lo(s[5])==PXIeRingStride,hi(s[5])==deadline,
              (1...PXIeStreamStartupPolls).contains(lo(s[9])),report.validPrior,
              lo(s[11])==limit,hi(s[11])==(n<limit ? 1:0),
              lo(s[12])==stats.peakOutstanding,hi(s[12])==stats.lastAcknowledgement,
              fresh.fits(ring:true,periodNS:periodNS,flowLimit:layout.turns ? limit:0),
              fresh.rawBytes<64+(layout.bulk != nil ? layout.window:PXIeStreamWindowBytes)+PXIeStreamGuard+(report.sharedStart?.stepped==true ? layout.block:0),
              fresh.afterUS<=first.beforeUS, fresh.rawBytes<first.rawBytes,
              last.rawBytes<final.rawBytes,stats.lastEndUS<=final.beforeUS,stats.lastPublished==n,
              report.control[3]<UInt64(totalLimit),
              StreamBlocks.controller(s,report.control,report.trace,count:n,firstBytes:first.rawBytes,last:final,ring:true,periodNS:periodNS,
                  flowLimit:circular ? limit:0,frontClock:report.normalInputClock,doubleWindow:layout.doubleWindow,bulkWindow:layout.bulk != nil,
                  startTag:report.sharedStart?.tag ?? 0,startVersion:report.probeVersion,
                  startPolls:report.sharedStart?.polls ?? 0,gateChecks:report.sharedStart?.gateChecks ?? 0,stepTrace:report.stimulus?.trace ?? [])
        else {throw ScopeError("Stream start, end, stop or PCI restore evidence does not match")}
    }
}

/// One writer per connection. Neither the RAM image nor a legacy output
/// file is published until STOP, PCI restoration and an independent pass.
final class RingWriter {
    private var audit:RingAudit
    let seconds,version:Int
    private let folder,partial:URL
    private var file:FileHandle?
    private let memory:StreamMemory?
    private let review:RingReview?
    private let relay:RingForwarder?
    /// Only after PXIeRingAcknowledge. No I/O on the acquisition queue.
    func acknowledged(_ bytes:Data,index:Int) {
        relay?.enqueue(bytes,card:audit.card,index:index)
    }
    private var retained=[Data]()
    private var finished=false
    var beforePublish:((RingReport) throws -> Void)?
    private(set) var failed=false
    var frames:Int { audit.stats.frames }
    var layout:RingLayout {audit.layout}
    var hostBytesPerSecond:Int? {audit.stats.hostBytesPerSecond(block:layout.block)}
    static var frameBytes:Int { RingFormat.incoming }

    // Includes each frame trailer and the fixed per-file header.
    static func waveformBytes(seconds:Int,layout:RingLayout = .ordinary)->Int {
        RingFormat.header+layout.limit(seconds)*layout.frame
    }
    // Disk preflight for an explicitly requested archive, with sidecars.
    static func requiredSpace(seconds:Int,both:Bool,layout:RingLayout = .ordinary)->Int {
        (both ? 2:1) * (waveformBytes(seconds:seconds,layout:layout) + 4*1024*1024)
    }
    // Budget an arm64 allocation boundary per owned frame, plus per-frame
    // hashes, positions, timing arrays, work items and the session metadata.
    // The retained file length alone understates the cost of a RAM capture.
    static func requiredMemory(frames:Int,layout:RingLayout) -> Int {
        let granule=16*1024
        let rounded=(layout.frame+granule-1)/granule*granule
        // Streaming workspaces and the peak during verification are in
        // addition to the immutable frames. Includes the four shared slots,
        // two in-flight driver buffers and extra room for a digest pass.
        // A standalone viewer budgets both ends of its pipe independently.
        let transferMiB=layout.eight ? 192:layout.large ? 48:layout.bulk == nil ? 0:24
        let transfer=transferMiB*1024*1024
        return RingFormat.header+frames*(rounded+1024)+4*1024*1024+transfer
    }
    static func requiredMemory(seconds:Int,both:Bool,layout:RingLayout = .ordinary) -> Int {
        (both ? 2:1)*requiredMemory(frames:layout.limit(seconds),layout:layout)
    }

    static var maximumFileBytes:Int {
        max(RingFormat.header+PXIeLongFlowLimit*RingFormat.frame,
            waveformBytes(seconds:4,layout:RingLayout(bulk:.eight500)))
    }

    init(folder:URL,card:String,id:String,seconds:Int,version:Int,layout:RingLayout = .ordinary,memory:StreamMemory?=nil) throws {
        guard RingReport.accepts(seconds,version:version),!layout.doubleWindow || (version>=268 && seconds==1),
              layout.bulk==nil || layout.hasFrontClock(seconds,version:version) else {throw RingFormat.invalid}
        audit=try RingAudit(card:card,id:id,seconds:seconds,layout:layout,
                            parallelDigest:memory != nil && layout.bulk != nil)
        self.folder=folder; self.seconds=seconds; self.version=version
        partial=folder.appendingPathComponent(card+".incomplete")
        self.memory=memory
        relay=memory?.forwarder
        if let memory {
            guard folder==memory.folder,!memory.ready,memory.wave(card)==nil,
                  memory.note(card+"-no-start.json")==nil else {throw RingFormat.invalid}
            try StreamMemory.require(Self.requiredMemory(seconds:seconds,both:false,layout:layout))
            review=try RingReview(card:card,id:id,seconds:seconds,layout:layout)
            return
        }
        review=nil
        retained.reserveCapacity(layout.limit(seconds))
        guard folder.isFileURL else {throw RingFormat.invalid}
        let fd=Darwin.open(partial.path,O_CREAT|O_EXCL|O_NOFOLLOW|O_WRONLY|O_CLOEXEC,0o600)
        guard fd>=0 else { throw ScopeError("Could not create the stream file. Choose an empty directory") }
        // Explicit archive commands reserve a name for cancellation and
        // collision handling only. No waveform I/O while either card runs.
        file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
    }
    deinit {try? file?.close()}

    func append(_ bytes:Data,receivedUS:UInt64,published:UInt32) throws {
        guard !failed,!finished,bytes.count==layout.incoming else {failed=true;throw RingFormat.invalid}
        var data=Data(capacity:layout.frame)
        data.append(bytes)
        try appendOwned(&data,receivedUS:receivedUS,published:published)
    }

    /// Copy directly from the mapped slot once, leaving room for the host
    /// trailer. Its storage is also the preview source after acknowledgement.
    func copySlot(_ raw:UnsafeRawPointer) -> Data {
        var bytes=Data(capacity:layout.frame)
        bytes.append(raw.assumingMemoryBound(to:UInt8.self),count:layout.incoming)
        return bytes
    }

    func appendOwned(_ data:inout Data,receivedUS:UInt64,published:UInt32) throws {
        guard !failed,!finished,data.count==layout.incoming,data.startIndex==0 else {
            failed=true
            throw RingFormat.invalid
        }
        var values=(receivedUS.littleEndian,UInt64(published).littleEndian)
        withUnsafeBytes(of:&values) {data.append(contentsOf:$0)}
        do {
            try audit.accept(data)
            if let review {review.submit(data)}
            else {retained.append(data)}
        } catch {failed=true;throw error}
    }

    private func reservedOutput() throws -> FileHandle {
        guard let f=file else {throw RingFormat.invalid}
        var openInfo=stat(),entry=stat()
        guard fstat(f.fileDescriptor,&openInfo)==0,lstat(partial.path,&entry)==0,
              openInfo.st_nlink==1,openInfo.st_size==0,openInfo.st_uid==geteuid(),
              openInfo.st_mode&S_IFMT==S_IFREG,openInfo.st_dev==entry.st_dev,openInfo.st_ino==entry.st_ino
        else { throw RingFormat.invalid }
        file=nil
        return f
    }

    func finishNoStart(summary:[UInt64],control:[UInt64],trace:[UInt64],origin:String,
                       front:RingFront?,sharedStart:RingStart?=nil) throws -> RingReport {
        guard !finished,!failed,frames==0,layout.units==1 else {throw RingFormat.invalid}
        finished=true
        let report=RingReport(origin:origin,card:audit.card,registryID:audit.id,probeVersion:version,
                              seconds:seconds,summary:summary,control:control,trace:trace,stats:audit.stats,
                              sha256:audit.digest(),referenceSource:"PXI_Clk10",calibrated:false,
                              timebaseVerified:false,synchronized:false,pairedArm:sharedStart?.arm ?? audit.arm,front:front,sharedStart:sharedStart)
        let data=try report.noStartData()
        if let memory {
            guard try JSONDecoder().decode(RingReport.self,from:data)==report else {throw RingFormat.invalid}
            try beforePublish?(report)
            try memory.put(data,audit.card+"-no-start.json")
            return report
        }
        let f=try reservedOutput()
        defer {try? f.close()}
        try f.write(contentsOf:data)
        try f.synchronize()
        try f.close()
        let url=folder.appendingPathComponent(audit.card+"-no-start.json")
        guard try RingReport.openNoStart(partial)==report else {throw RingFormat.invalid}
        try beforePublish?(report)
        var info=stat()
        guard lstat(folder.appendingPathComponent(audit.card+".pxstream").path,&info) != 0,
              errno==ENOENT,Darwin.link(partial.path,url.path)==0 else {throw RingFormat.invalid}
        try FileManager.default.removeItem(at:partial)
        return report
    }

    func finish(summary:[UInt64],control:[UInt64],trace:[UInt64],origin:String="directDMA",front:RingFront?=nil,sharedStart:RingStart?=nil) throws -> RingFile {
        guard !finished,!failed else {throw RingFormat.invalid}
        finished=true
        let report=RingReport(origin:origin,card:audit.card,registryID:audit.id,probeVersion:version,
                              seconds:seconds,summary:summary,control:control,trace:trace,stats:audit.stats,
                              sha256:audit.digest(),referenceSource:"PXI_Clk10",calibrated:false,
                              timebaseVerified:false,synchronized:false,pairedArm:audit.arm,front:front,sharedStart:sharedStart)
        try audit.verify(report)
        if let memory {
            let url=folder.appendingPathComponent(audit.card+".pxstream")
            guard let review else {throw RingFormat.invalid}
            let verified=try review.finish(url,header:RingFormat.headerData(report),
                                           front:memory.note(audit.card+"-front.json"))
            guard verified.report==report else {throw RingFormat.invalid}
            try beforePublish?(report)
            try memory.put(verified)
            return verified
        }
        let f=try reservedOutput()
        defer {try? f.close()}
        guard retained.count==report.frames else { throw RingFormat.invalid }
        try f.write(contentsOf:RingFormat.headerData(report))
        for frame in retained {try f.write(contentsOf:frame)}
        retained=[]
        try f.synchronize()
        try f.close()
        let url=folder.appendingPathComponent(audit.card+".pxstream")
        var file=try RingFile(verify:partial)
        guard file.report==report else {throw RingFormat.invalid}
        try beforePublish?(report)
        // Publish via a no-replace link. The file never becomes visible with a
        // partial header, even if a second process chose the same destination.
        guard Darwin.link(partial.path,url.path)==0 else {throw ScopeError("Stream file already exists or cannot be published in this directory")}
        try FileManager.default.removeItem(at:partial)
        file.url=url
        return file
    }
}

/// Verified physical reads include overlap and, at a slot boundary, four
/// reads for one retained block. Only whole blocks count towards the
/// payload rate. All intervals use the driver's clock on a single card.
struct RingBudget: Encodable, Equatable, Sendable {
    struct Distribution: Encodable, Equatable, Sendable {
        let count,totalUS,medianUS,p95US,peakUS,peakWindow:Int
        // Nearest rank. Indices are one-based, naming the ending window.
        fileprivate init(_ values:[Int],firstWindow:Int=1) {
            let sorted=values.sorted()
            count=sorted.count
            totalUS=sorted.reduce(0,+)
            medianUS=sorted[(sorted.count-1)/2]
            p95US=sorted[(sorted.count*95-1)/100]
            let high=sorted[sorted.count-1]
            peakUS=high
            peakWindow=firstWindow+(values.firstIndex(of:high) ?? 0)
        }
    }

    struct Projection: Encodable, Equatable, Sendable {
        let seconds,blocks,estimatedEndUS,remainingUS:Int
    }

    let origin,card,registryID,frameSHA256:String
    let version,divisor,seconds,frames,logicalWindows,retainedBytes,rollovers:Int
    let paired,circular,stoppedEarly:Bool
    let deadlineUS,firstEndUS,lastEndUS,remainingUS,peakOutstanding:Int
    let nominalBlockNS,nominalBytesPerSecond:Int
    let payloadBytesPerSecond,excessElapsedNS:Int?
    let firstLeadBytes,lastLeadBytes,minLeadBytes,maxLeadBytes:Int
    let beforeCursor,cursorRead,afterCursor,fetch,master:Distribution
    let blockInterval:Distribution?
    let projections:[Projection]
    let timebaseVerified=false

    fileprivate struct Builder {
        private var before=[Int](),cursor=[Int](),after=[Int](),reads=[Int](),bus=[Int]()
        private var lead=[Int](),intervals=[Int]()
        private var priorEnd=0,blockEnd=0,previousMaster=0
        mutating func append(_ frame:Data,_ p:StreamBlocks.Point,_ stats:RingStats,circular:Bool,layout:RingLayout = .ordinary) {
            let i=UInt32(stats.frames-1)
            let pace=layout.turns ? Int(PXIeSweepAt(i,layout.largeFlag).pace):circular ? Int(PXIeFlowPace(i)):Int(i)*layout.block
            let begin=RingAudit.low(RingFormat.word(frame,8))
            let end=stats.lastEndUS
            before.append(p.beforeUS-priorEnd)
            cursor.append(p.afterUS-p.beforeUS)
            after.append(begin-p.afterUS)
            reads.append(end-begin)
            bus.append(stats.totalMasterUS-previousMaster)
            previousMaster=stats.totalMasterUS
            priorEnd=end
            // Space above the minimum safe write cursor at this latch.
            // This is not a measurement of bytes in the host's queue.
            lead.append(p.rawBytes-pace-layout.window-PXIeStreamGuard-64)
            if !circular || (layout.turns ? PXIeSweepComplete(i+1,layout.largeFlag):PXIeFlowComplete(i+1)) != 0 {
                if blockEnd != 0 {intervals.append(end-blockEnd)}
                blockEnd=end
            }
        }

        func finish(_ r:RingReport) throws -> RingBudget {
            let s=r.stats,n=r.logicalWindows/r.layout.units-1
            guard lead.count==r.frames,intervals.count==n,blockEnd==s.lastEndUS,
                  let first=lead.first,let last=lead.last,let low=lead.min(),let high=lead.max(),
                  low>=0,previousMaster==s.totalMasterUS else {throw RingFormat.invalid}
            let deadline=r.layout.deadline(r.seconds)
            let period=r.periodNS,step=period*RingFormat.groups*r.layout.units
            let elapsed=s.lastEndUS-s.firstEndUS
            guard n==0 || elapsed>0 else {throw RingFormat.invalid}
            // The initial arm, settle and first DMA are a one-off cost.
            // Never extrapolate a stopped, synthetic, gated or paired run.
            var estimates=[Projection]()
            if r.origin=="directDMA",r.layout.units==1,!r.stoppedEarly,!r.circular,r.pairedArm==nil,
               r.sharedStart==nil,r.stimulus==nil,n>0 {
                for seconds in RingReport.durations where seconds>r.seconds &&
                    !RingReport.wraps(seconds) && RingReport.accepts(seconds,version:r.probeVersion) &&
                    RingReport.divider(seconds)==r.divisor {
                    let blocks=RingReport.logicalLimit(seconds)
                    guard blocks>r.logicalWindows else {continue}
                    let end=s.firstEndUS+(elapsed*(blocks-1)+n-1)/n
                    estimates.append(Projection(seconds:seconds,blocks:blocks,estimatedEndUS:end,
                                                remainingUS:RingReport.deadline(seconds)-end))
                }
            }
            return RingBudget(origin:r.origin,card:r.card,registryID:r.registryID,frameSHA256:r.sha256,
                version:r.probeVersion,divisor:r.divisor,seconds:r.seconds,frames:r.frames,
                logicalWindows:r.logicalWindows,retainedBytes:s.retainedBytes,rollovers:r.slotRollovers,
                paired:r.pairedArm != nil,circular:r.circular,stoppedEarly:r.stoppedEarly,
                deadlineUS:deadline,firstEndUS:s.firstEndUS,lastEndUS:s.lastEndUS,
                remainingUS:deadline-s.lastEndUS,peakOutstanding:s.peakOutstanding,
                nominalBlockNS:step,nominalBytesPerSecond:8_000_000_000/period,
                payloadBytesPerSecond:n>0 ? n*r.layout.block*1_000_000/elapsed:nil,
                excessElapsedNS:n>0 ? elapsed*1000-n*step:nil,firstLeadBytes:first,lastLeadBytes:last,
                minLeadBytes:low,maxLeadBytes:high,beforeCursor:Distribution(before),cursorRead:Distribution(cursor),
                afterCursor:Distribution(after),fetch:Distribution(reads),master:Distribution(bus),
                blockInterval:n>0 ? Distribution(intervals,firstWindow:2):nil,projections:estimates)
        }
    }
}

/// A comparison of two clocks, never a calibration. This uses the two
/// driver timestamps around the counter read. The user-space arrival
/// time and the planned window spacing do not enter the fitted slope.
struct RingClock: Encodable, Equatable {
    let origin,card,frameSHA256:String
    let version,divisor,latches,cursorQuantumBytes:Int
    let firstMidUS,lastMidUS,nominalGroupsPerSecond:Double
    let maxReadUS:Int
    let fit: Fit?
    let timebaseVerified:Bool
    struct Fit: Encodable, Equatable {
        let groupsPerSecond,relativePPM,endpointPPM:Double
        let maxResidualGroups,rmsResidualGroups:Double
    }

    fileprivate init(_ r:RingReport,points:[StreamBlocks.Point]) throws {
        guard points.count==r.frames,let first=points.first,let last=points.last,
              RingReport.accepts(r.seconds,version:r.probeVersion) else { throw RingFormat.invalid }
        origin=r.origin
        card=r.card
        frameSHA256=r.sha256
        version=r.probeVersion
        divisor=r.divisor
        latches=points.count
        timebaseVerified=false
        func midpoint(_ p:StreamBlocks.Point) -> Double { Double(p.beforeUS+p.afterUS)/2 }
        firstMidUS=midpoint(first)
        lastMidUS=midpoint(last)
        maxReadUS=points.map { $0.afterUS-$0.beforeUS }.max() ?? 0
        // This observed common factor is descriptive. A short file may
        // skip some cursor positions, so do not treat it as the HW width.
        cursorQuantumBytes=points.reduce(0) { factor,p in
            var a=factor,b=p.rawBytes
            while b != 0 { (a,b)=(b,a%b) }
            return a
        }
        let nominal=1.25e9/Double(r.divisor)
        nominalGroupsPerSecond=nominal
        guard latches>=3,firstMidUS<lastMidUS,first.rawBytes<last.rawBytes else {
            fit=nil
            return
        }
        let n=Double(latches)
        let meanT=points.reduce(0.0){ $0+midpoint($1) }/n
        let meanG=points.reduce(0.0){ $0+Double($1.rawBytes)/8 }/n
        var xx=0.0,xy=0.0
        for p in points {
            let x=midpoint(p)-meanT
            xx+=x*x
            xy+=x*(Double(p.rawBytes)/8-meanG)
        }
        guard xx>0,xy>0 else { fit=nil; return }
        let slope=xy/xx
        var biggest=0.0,total=0.0
        for p in points {
            let residual=Double(p.rawBytes)/8-meanG-slope*(midpoint(p)-meanT)
            biggest=max(biggest,abs(residual))
            total+=residual*residual
        }
        let endpoint=Double(last.rawBytes-first.rawBytes)/8/(lastMidUS-firstMidUS)
        fit=Fit(groupsPerSecond:slope*1e6,relativePPM:(slope*1e6/nominal-1)*1e6,
                endpointPPM:(endpoint*1e6/nominal-1)*1e6,
                maxResidualGroups:biggest,rmsResidualGroups:sqrt(total/n))
    }
}

/// Accumulate only the retained 3,840 groups of a DMA window. Keeping this
/// off the writer's acquisition thread avoids increasing ring backpressure.
struct RingCodeLevels:Encodable,Equatable {
    struct Lane:Encodable,Equatable {
        let column,minCode,maxCode,atMinRail,atMaxRail:Int
        let sum,sumOfSquares:Int64
        let mean,acRMS,rms:Double
    }
    private struct Counter {
        var lo=511,hi = -512,bottom=0,top=0
        var sum:Int64=0,squares:Int64=0
        // Pools two columns from one retained window. Add the integer
        // moments before computing AC RMS so differences of DC level count.
        func pooled(with other:Counter)->Counter {
            Counter(lo:min(lo,other.lo),hi:max(hi,other.hi),
                    bottom:bottom+other.bottom,top:top+other.top,
                    sum:sum+other.sum,squares:squares+other.squares)
        }
        func result(_ column:Int,_ n:Int64) -> Lane {
            // n * sum(x²) can exceed Int64. Shift by the integral mean
            // before converting to Double, even for near-DC recordings.
            let center=sum/n, residual=sum-center*n
            let shifted=squares-center*sum-center*residual
            let fraction=Double(residual)/Double(n)
            let variance=Double(shifted)/Double(n)-fraction*fraction
            return Lane(column:column,minCode:lo,maxCode:hi,atMinRail:bottom,atMaxRail:top,
                        sum:sum,sumOfSquares:squares,mean:Double(sum)/Double(n),
                        acRMS:sqrt(max(0,variance)),rms:sqrt(Double(squares)/Double(n)))
        }
    }
    struct Builder {
        private var a=Counter(),b=Counter(),c=Counter(),d=Counter()
        private var frames=0
        private var groups=0
        mutating func append(_ frame:Data,circular:Bool=false,layout:RingLayout = .ordinary) throws {
            let limit=layout.bulk?.count ?? (circular ? PXIeLongFlowLimit:layout.doubleWindow ? PXIeDoubleCount:PXIeRingMaxCount)
            guard layout.units==1 || layout.turns==circular,frames<limit,frame.count==layout.frame else {throw RingFormat.invalid}
            let span=layout.retained(frames,circular:circular),kept=span.keep/8
            // Tail and head lengths are not multiples of 30 KiB. Keep the
            // same bound on each Int32 accumulation, including the residue.
            for n in stride(from:0,to:kept,by:RingFormat.groups) {
                try accumulate(frame,start:RingFormat.sampleOffset+span.skip+n*8,count:min(RingFormat.groups,kept-n))
            }
            groups+=kept
            frames+=1
        }
        // A large block occupies either two or eight display pages. A
        // physical tail or head may cross a page boundary itself. Split
        // only the retained part, using bounded accumulators as above.
        fileprivate mutating func appendLarge(_ frame:Data,layout:RingLayout,
                                              total:inout Self,pages:inout [RingOverview.Page]) throws {
            guard layout.large,let rate=layout.bulk,frames<rate.count,frame.count==layout.frame else {throw RingFormat.invalid}
            let w=PXIeSweepAt(UInt32(frames),layout.largeFlag)
            let kept=Int(w.keep),skip=Int(w.skip)
            guard kept%8==0,skip%8==0,kept+skip<=layout.window,
                  kept==0 || Int(w.start)+skip==groups*8 else {throw RingFormat.invalid}
            frames+=1
            var n=0
            while n<kept/8 {
                let room=RingOverview.pageGroups-groups%RingOverview.pageGroups
                let count=min(room,RingFormat.groups,kept/8-n)
                try accumulate(frame,start:RingFormat.sampleOffset+skip+n*8,count:count)
                groups+=count
                n+=count
                if count==room {
                    pages.append(try finishPage(into:&total,paired:false,layout:layout))
                }
            }
        }
        fileprivate mutating func accumulate(_ frame:Data,start:Int,count:Int=RingFormat.groups) throws {
            guard start>=0,start<=frame.count,(1...RingFormat.groups).contains(count),
                  count<=Int(Int32.max)/(512*512),frame.count-start>=count*8 else {throw RingFormat.invalid}
            // One vector per group, one accumulator per lane. The read is
            // unaligned, including in the two halves of a board-memory wrap.
            // 3,840 * 512² = 1,006,632,960. Even an entire block at the
            // negative rail fits in Int32. Widen before pooling blocks.
            try frame.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
                typealias Lanes=SIMD4<Int32>
                var low=Lanes(repeating:511),high=Lanes(repeating:-512)
                var bottom=Lanes.zero,top=Lanes.zero,sum=Lanes.zero,squares=Lanes.zero
                var bits=SIMD4<Int16>.zero
                let one=Lanes(repeating:1)
                for i in 0..<count {
                    let word=bytes.loadUnaligned(fromByteOffset:start+i*8,as:SIMD4<Int16>.self)
                    #if _endian(little)
                    let raw=word
                    #else
                    let raw=SIMD4<Int16>(word[0].littleEndian,word[1].littleEndian,word[2].littleEndian,word[3].littleEndian)
                    #endif
                    bits |= raw
                    let x=Lanes(truncatingIfNeeded:raw &>> 6)
                    low=low.replacing(with:x,where:x .< low)
                    high=high.replacing(with:x,where:x .> high)
                    bottom &+= Lanes.zero.replacing(with:one,where:x .== -512)
                    top &+= Lanes.zero.replacing(with:one,where:x .== 511)
                    sum &+= x
                    squares &+= x &* x
                }
                guard bits & SIMD4<Int16>(repeating:63) == .zero else {throw RingFormat.invalid}
                func lane(_ i:Int)->Counter {
                    Counter(lo:Int(low[i]),hi:Int(high[i]),bottom:Int(bottom[i]),top:Int(top[i]),
                            sum:Int64(sum[i]),squares:Int64(squares[i]))
                }
                a=a.pooled(with:lane(0))
                b=b.pooled(with:lane(1))
                c=c.pooled(with:lane(2))
                d=d.pooled(with:lane(3))
            }
        }
        fileprivate func lanes(_ n:Int64)->[Lane] {
            [a.result(0,n),b.result(1,n),c.result(2,n),d.result(3,n)]
        }
        fileprivate func snapshot()->(lanes:[Lane],inputs:[Lane]) {
            let n=Int64(RingFormat.groups)
            return (lanes(n),[a.pooled(with:c).result(0,n*2),b.pooled(with:d).result(1,n*2)])
        }
        // The active counters cover one page, but frame and group ordinals
        // stay absolute so that a split ring read cannot reset the skip rule.
        mutating func finishPage(into total: inout Self, paired: Bool,layout:RingLayout = .ordinary) throws -> RingOverview.Page {
            let count=groups-total.groups
            let groupsPerRead=RingFormat.groups*layout.units
            guard count>0,count<=RingOverview.pageGroups,total.groups%RingOverview.pageGroups==0 else {throw RingFormat.invalid}
            let first,reads:Int
            let crossed:Bool
            if layout.large {
                guard count==RingOverview.pageGroups,frames>=total.frames else {throw RingFormat.invalid}
                let range=layout.pageReads(total.groups/RingFormat.groups,groups/RingFormat.groups,circular:true)
                guard range.contains(frames-1) else {throw RingFormat.invalid}
                first=range.lowerBound
                reads=range.count
                crossed=total.groups*8/PXIeRingStride != (groups*8-1)/PXIeRingStride
            } else {
                guard count%groupsPerRead==0,frames>total.frames else {throw RingFormat.invalid}
                first=total.frames
                reads=frames-total.frames
                crossed=reads>count/groupsPerRead
            }
            let values=paired ? [a.pooled(with:c),b.pooled(with:d)]:[a,b,c,d]
            let bands=values.map { RingOverview.Band(low:$0.lo,high:$0.hi,atLowRail:$0.bottom,
                                                      atHighRail:$0.top,sum:$0.sum) }
            let page=RingOverview.Page(number:1+total.groups/RingOverview.pageGroups,
                firstGroup:total.groups,groups:count,firstRead:first,reads:reads,bands:bands,
                crossesBoundary:crossed)
            total.a=total.a.pooled(with:a)
            total.b=total.b.pooled(with:b)
            total.c=total.c.pooled(with:c)
            total.d=total.d.pooled(with:d)
            total.frames=frames
            total.groups=groups
            a=Counter();b=Counter();c=Counter();d=Counter()
            return page
        }
        func finish(_ report:RingReport) throws -> RingCodeLevels {
            guard frames==report.frames,frames>0,report.groups==groups,groups>0 else {throw RingFormat.invalid}
            let n=Int64(report.groups)
            return RingCodeLevels(card:report.card,registryID:report.registryID,origin:report.origin,
                frameSHA256:report.sha256,probeVersion:report.probeVersion,round:report.round,
                divisor:report.divisor,groups:report.groups,stoppedEarly:report.stoppedEarly,
                lanes:lanes(n))
        }
    }
    static func preview(_ bytes:Data)->[Lane]? { previewColumns(bytes)?.lanes }
    // Only the monitor can decide whether the captured divisor and the
    // card's current clock evidence support a two-input interpretation.
    static func previewColumns(_ bytes:Data)->(lanes:[Lane],inputs:[Lane])? {
        guard bytes.count==PXIeStreamWindowBytes else {return nil}
        var builder=Builder()
        do {
            try builder.accumulate(bytes,start:0)
            return builder.snapshot()
        } catch {return nil}
    }
    let card,registryID,origin,frameSHA256:String
    let probeVersion,round,divisor,groups:Int
    let stoppedEarly:Bool
    let lanes:[Lane]
    let encoding="signed10"
    let physicalChannelsVerified=false,voltageVerified=false,timebaseVerified=false
}

/// Page statistics come from the same retained groups as the verified
/// waveform. The horizontal axis counts groups, including a short final page.
struct RingOverview: Encodable, Equatable, Sendable {
    struct Band: Encodable, Equatable, Sendable {
        let low, high, atLowRail, atHighRail: Int
        let sum: Int64

        var span: Int { high-low }
        var rails: Int { atLowRail+atHighRail }
        func merged(_ other: Self) -> Self {
            Self(low:min(low,other.low),high:max(high,other.high),
                 atLowRail:atLowRail+other.atLowRail,atHighRail:atHighRail+other.atHighRail,
                 sum:sum+other.sum)
        }
    }
    struct Page: Encodable, Equatable, Sendable {
        let number, firstGroup, groups, firstRead, reads: Int
        let bands: [Band]
        var end: Int { firstGroup+groups }
        // Only the page containing the slot boundary is marked. A large
        // read (or a four-read group) may back two consecutive pages.
        let crossesBoundary: Bool
        private enum CodingKeys:String,CodingKey {case number,firstGroup,groups,firstRead,reads,bands}
        func mean(_ channel: Int) -> Double {
            Double(bands[channel].sum)/Double(groups*(4/bands.count))
        }
    }
    struct Markers: Encodable, Equatable, Sendable {
        let lowestPage, highestPage, widestPage: Int
        let railPages: [Int]
        func nextRail(after number: Int) -> Int? {
            railPages.first(where:{$0>number}) ?? railPages.first(where:{$0<number})
        }
    }

    let origin, card, registryID, frameSHA256: String
    let probeVersion, divisor, groups: Int
    let stoppedEarly: Bool
    let samplesPerGroup: Int
    let columns: [[Int]]
    let pages: [Page]
    let channels: [Markers]
    let timebaseVerified = false, sampleOrderVerified = false, physicalChannelsVerified = false

    static var pageGroups: Int { RingFile.pageFrames*RingFormat.groups }

    fileprivate init(_ report: RingReport, _ levels: RingCodeLevels, _ rows: [Page]) throws {
        origin=report.origin
        card=report.card
        registryID=report.registryID
        probeVersion=report.probeVersion
        divisor=report.divisor
        frameSHA256=report.sha256
        groups=report.groups
        stoppedEarly=report.stoppedEarly
        pages=rows
        let paired=report.hasPairedColumns
        let layout=paired ? [[0,2],[1,3]]:[[0],[1],[2],[3]]
        columns=layout
        samplesPerGroup=paired ? 2:1
        guard !rows.isEmpty, rows.count==(report.groups+Self.pageGroups-1)/Self.pageGroups,
              rows.last?.end==report.groups, levels.lanes.count==4 else {throw RingFormat.invalid}
        var seen=0
        for (i,row) in rows.enumerated() {
            let start=i*Self.pageGroups, n=min(Self.pageGroups,report.groups-start)
            let end=(start+n)/RingFormat.groups
            let range=report.layout.pageReads(start/RingFormat.groups,end,circular:report.circular)
            guard row.number==i+1, row.firstGroup==start, row.groups==n, row.bands.count==layout.count,
                  row.firstRead==range.lowerBound, row.reads>0, row.reads==range.count, range.upperBound<=report.frames,
                  report.layout.large ? (seen==row.firstRead || seen==range.upperBound):seen==row.firstRead
            else {throw RingFormat.invalid}
            seen=range.upperBound
        }
        guard seen==report.frames,rows.filter(\.crossesBoundary).count==report.slotRollovers else {
            throw RingFormat.invalid
        }
        channels=try layout.enumerated().map { i, lanes in
            var lowest=0,highest=0,widest=0,rails=[Int]()
            var total=Band(low:511,high:-512,atLowRail:0,atHighRail:0,sum:0)
            for (j,row) in rows.enumerated() {
                let b=row.bands[i]
                if b.low<rows[lowest].bands[i].low {lowest=j}
                if b.high>rows[highest].bands[i].high {highest=j}
                if b.span>rows[widest].bands[i].span {widest=j}
                if b.rails>0 {rails.append(j+1)}
                total=total.merged(b)
            }
            let expected=lanes.map {levels.lanes[$0]}
            guard total.low==expected.map(\.minCode).min(),total.high==expected.map(\.maxCode).max(),
                  total.atLowRail==expected.reduce(0,{$0+$1.atMinRail}),
                  total.atHighRail==expected.reduce(0,{$0+$1.atMaxRail}),
                  total.sum==expected.reduce(0,{$0+$1.sum}) else {throw RingFormat.invalid}
            return Markers(lowestPage:lowest+1,highestPage:highest+1,widestPage:widest+1,railPages:rails)
        }
    }

    var boundaryPages: [Int] {pages.filter(\.crossesBoundary).map(\.number)}
    func nextBoundary(after number: Int) -> Int? {
        let turns=boundaryPages
        return turns.first(where:{$0>number}) ?? turns.first(where:{$0<number})
    }

    /// A tap at the right edge selects the final retained group.
    func page(at fraction: Double) -> Int? {
        guard fraction.isFinite, (0...1).contains(fraction) else {return nil}
        let group=min(groups-1,Int(fraction*Double(groups)))
        return 1+group/Self.pageGroups
    }
}

/// Read either an immutable in-process image or the existing on-disk format.
/// The same validator and frame hashes guard both playback paths.
private final class RingSource {
    private let image:RingImage?
    private let file:FileHandle?
    let report:RingReport
    init(_ url:URL,image:RingImage?) throws {
        self.image=image
        if let image {
            guard url.scheme=="sd200-ram" else {throw RingFormat.invalid}
            file=nil
            report=try RingFormat.decodeHeader(image.header)
            guard image.frames.count==report.frames,url.lastPathComponent==report.card+".pxstream"
            else {throw RingFormat.invalid}
        } else {
            guard url.isFileURL else {throw RingFormat.invalid}
            let f=try FileHandle(forReadingFrom:url)
            file=f
            report=try RingFormat.readHeader(f)
        }
        try checkSize()
        try seek(0)
    }
    deinit {try? file?.close()}
    func checkSize() throws {
        if let file, try file.seekToEnd() != UInt64(RingFormat.header+report.layout.frame*report.frames) {
            throw RingFormat.invalid
        }
    }
    func seek(_ i:Int) throws {
        guard i>=0,i<=report.frames else {throw RingFormat.invalid}
        try file?.seek(toOffset:UInt64(RingFormat.header+report.layout.frame*i))
    }
    func read(_ i:Int) throws -> Data {
        if let file {return try RingFormat.read(file,report.layout.frame)}
        guard let image,image.frames.indices.contains(i),image.frames[i].count==report.layout.frame
        else {throw RingFormat.invalid}
        return image.frames[i]
    }
}

/// Both disk replay and acquisition perform a complete validation independent
/// of the producer's RingAudit. The channel pairing is only known once the
/// terminal clock and trigger evidence is available. Preserve all four lanes
/// until then, including across a split at a device-memory boundary.
private struct RingInspection {
    private(set) var audit:RingAudit
    private(set) var hashes=[Data]()
    private(set) var positions=[StreamBlocks.Point]()
    private(set) var budget=RingBudget.Builder()
    private var codes=RingCodeLevels.Builder(),total=RingCodeLevels.Builder()
    private var pages=[RingOverview.Page]()
    private let circular:Bool

    init(card:String,id:String,seconds:Int,layout:RingLayout) throws {
        audit=try RingAudit(card:card,id:id,seconds:seconds,layout:layout)
        circular=layout.turns || RingReport.wraps(seconds)
    }

    mutating func append(_ frame:Data) throws {
        let point=try audit.accept(frame)
        positions.append(point)
        budget.append(frame,point,audit.stats,circular:circular,layout:audit.layout)
        if audit.layout.large {
            try codes.appendLarge(frame,layout:audit.layout,total:&total,pages:&pages)
        } else {
            try codes.append(frame,circular:circular,layout:audit.layout)
            let blocks=audit.layout.logicalPrefix(positions.count,circular:circular)
            if blocks>0 && blocks % RingFile.pageFrames==0 {
                pages.append(try codes.finishPage(into:&total,paired:false,layout:audit.layout))
            }
        }
        hashes.append(RingFormat.digest(frame))
    }

    mutating func finish(_ report:RingReport) throws -> (RingCodeLevels,RingOverview) {
        try audit.verify(report)
        guard hashes.count==report.frames,positions.count==report.frames,circular==report.circular else {
            throw RingFormat.invalid
        }
        if report.logicalWindows % RingFile.pageFrames != 0 {
            pages.append(try codes.finishPage(into:&total,paired:false,layout:audit.layout))
        }
        if report.hasPairedColumns {
            pages=try pages.map { p in
                let b=p.bands
                guard b.count==4 else {throw RingFormat.invalid}
                return RingOverview.Page(number:p.number,firstGroup:p.firstGroup,groups:p.groups,
                    firstRead:p.firstRead,reads:p.reads,bands:[b[0].merged(b[2]),b[1].merged(b[3])],crossesBoundary:p.crossesBoundary)
            }
        }
        let levels=try total.finish(report)
        return (levels,try RingOverview(report,levels,pages))
    }
}

/// All mutable state belongs to the serial queue. Enqueue only the private
/// Data after the inline audit. The same immutable values form the image.
/// The queue can never have more entries than the admitted capture length.
/// Aborting a capture drops any remaining work and publishes nothing.
private final class RingReview: @unchecked Sendable {
    private let queue=DispatchQueue(label:"com.allegro.sd200.memory.review",qos:.userInitiated,
                                    autoreleaseFrequency:.workItem)
    private var inspection:RingInspection
    private var frames=[Data]()
    private var failure:Error?

    init(card:String,id:String,seconds:Int,layout:RingLayout) throws {
        inspection=try RingInspection(card:card,id:id,seconds:seconds,layout:layout)
        frames.reserveCapacity(layout.limit(seconds))
    }

    func submit(_ frame:Data,releasing credit:DispatchSemaphore?=nil) {
        queue.async { [weak self] in
            defer {credit?.signal()}
            guard let self,self.failure==nil else {return}
            do {
                try self.inspection.append(frame)
                self.frames.append(frame)
            } catch { self.failure=error }
        }
    }

    func checkpoint() throws {
        try queue.sync {if let failure {throw failure}}
    }

    func finish(_ url:URL,header:Data,front:Data?) throws -> RingFile {
        try queue.sync {
            if let failure {throw failure}
            let image=RingImage(header:header,frames:frames,front:front)
            let source=try RingSource(url,image:image)
            return try RingFile(inspected:url,image:image,report:source.report,inspection:&inspection)
        }
    }
}

/// Provisional, viewer-only input. Stream order is authenticated by the
/// fixed plan, per-card physical indices, the unchanged byte-level checks
/// and the final signed helper's result. No frame becomes a RingFile
/// until the terminal header and every per-frame check agree.
final class RingInbox {
    let id:UUID
    let part:StreamMemory.Part
    private let identities:[String:String]
    private let version,seconds,limit:Int
    private let layout:RingLayout
    private var counts=[String:Int]()
    private var reviews=[String:RingReview]()
    private var failed=false,terminal=false
    private let credits=DispatchSemaphore(value:4)
    private(set) var received=0
    private(set) var windows=0
    var sizes:[String:Int] {counts.mapValues {RingFormat.header+$0*layout.frame}}

    init(id:UUID,part:StreamMemory.Part,identities:[String:String],seconds:Int,
         version:Int,layout:RingLayout) throws {
        self.id=id
        self.part=part
        self.identities=identities
        self.seconds=seconds
        self.version=version
        self.layout=layout
        limit=layout.limit(seconds)
        guard Set(identities.keys)==Set(part.cards),Set(identities.values).count==identities.count,
              RingReport.accepts(seconds,version:version),limit>0,
              !layout.doubleWindow || version>=268,
              layout.bulk==nil || layout.hasFrontClock(seconds,version:version),
              part != .pair || (layout == .ordinary && RingReport.duoSelector(seconds,version:version) != nil),
              limit<=(RingWriter.maximumFileBytes-RingFormat.header)/layout.frame
        else {throw StreamMemory.invalid}
        try StreamMemory.require(RingWriter.requiredMemory(seconds:seconds,both:part == .pair,layout:layout))
        for (card,registry) in identities {
            reviews[card]=try RingReview(card:card,id:registry,seconds:seconds,layout:layout)
        }
    }

    func accept(_ prefix:UInt64,read:(Int)throws->Data) throws {
        guard !failed,!terminal else {throw StreamMemory.invalid}
        failed=true
        let tag=prefix & 0xffff_ffff_0000_0000
        let index=Int(prefix & 0xffff_ffff)
        guard let card=part.cards.first(where:{RingForwarder.tag($0)==tag}),
              let review=reviews[card],index==counts[card,default:0],index<limit else {throw StreamMemory.invalid}
        let frame=try read(layout.frame)
        guard frame.startIndex==0,frame.count==layout.frame else {throw StreamMemory.invalid}
        credits.wait()
        review.submit(frame,releasing:credits)
        counts[card]=index+1
        // Don't advance for a partial four-read rollover or an unmatched
        // A/B member. A provisional count is never a commit or a checksum.
        let common=part == .pair ? min(counts["A"] ?? 0,counts["B"] ?? 0):index+1
        let circular=layout.turns || RingReport.wraps(seconds)
        windows=max(windows,layout.logicalPrefix(common,circular:circular))
        received+=frame.count
        failed=false
    }

    func closeFrames() throws {
        guard !failed,!terminal else {throw StreamMemory.invalid}
        terminal=true
        failed=true
        for review in reviews.values {try review.checkpoint()}
        failed=false
    }

    var completeFrames:Bool {terminal && !failed}

    func complete(card:String,into memory:StreamMemory,read:(Int)throws->Data) throws {
        guard completeFrames,memory.id==id,!memory.ready,memory.wave(card)==nil,
              let n=counts[card],let review=reviews.removeValue(forKey:card) else {throw StreamMemory.invalid}
        failed=true
        let header=try read(RingFormat.header)
        let report=try RingFormat.decodeHeader(header)
        guard report.card==card,report.registryID==identities[card],report.frames==n,
              report.probeVersion==version,report.layout==layout,report.seconds==seconds,
              (report.pairedArm != nil)==(part == .pair) else {throw StreamMemory.invalid}
        let url=memory.folder.appendingPathComponent(card+".pxstream")
        let file=try review.finish(url,header:header,front:memory.note(card+"-front.json"))
        try memory.put(file)
        failed=false
    }
}

struct RingFile {
    let image:RingImage?
    let levels:RingCodeLevels
    let overview:RingOverview
    fileprivate(set) var url:URL
    let report:RingReport
    let clock:RingClock
    let budget:RingBudget
    private let hashes:[Data]
    let pairedLatches:[StreamBlocks.Point]
    let turns:[RingTurn]
    static let pageFrames=32
    var pages:Int { (report.logicalWindows+Self.pageFrames-1)/Self.pageFrames }

    /// Discovery reads at most the fixed header. Reopen both entire streams
    /// with DuoRecording.open before displaying samples or measurements.
    static func pairedHeader(_ file:FileHandle,_ size:Int) throws -> RingReport? {
        let report=try RingFormat.readHeader(file)
        guard report.origin=="directDMA",report.pairedArm != nil,
              size==RingFormat.header+report.layout.frame*report.frames else {return nil}
        return report
    }

    static func open(_ url:URL,pairedMember:Bool=false) throws -> Self {
        guard url.pathExtension.lowercased()=="pxstream" else {throw RingFormat.invalid}
        let file=try Self(verify:url)
        guard (file.report.pairedArm != nil)==pairedMember else {
            throw ScopeError("Open dual-board streams from AB.pxduo so both boards can be verified together")
        }
        return file
    }

    /// Read a previously closed A session once before a continuation, or
    /// receive an image from a trusted local host. The image is checked by
    /// exactly the same validator used for disk replay and live DMA pages.
    static func readImage(card:String,into memory:StreamMemory,bytes:Int,
                          read:(Int)throws->Data) throws {
        guard ["A","B"].contains(card),!memory.ready,memory.wave(card)==nil,
              bytes>RingFormat.header,bytes<=RingWriter.maximumFileBytes else {throw RingFormat.invalid}
        let header=try read(RingFormat.header)
        let r=try RingFormat.decodeHeader(header)
        guard r.card==card,r.frames>0,r.frames<=r.layout.limit(r.seconds),
              bytes==RingFormat.header+r.layout.frame*r.frames else {throw RingFormat.invalid}
        try StreamMemory.require(RingWriter.requiredMemory(frames:r.frames,layout:r.layout))
        // Pipeline the same inspection as live RAM capture with the next
        // read. Four credits bound the import backlog. The live DMA path
        // never waits on these credits. Publish only after the final audit.
        let review=try RingReview(card:r.card,id:r.registryID,seconds:r.seconds,layout:r.layout)
        let credits=DispatchSemaphore(value:4)
        let observe=SD200ReadStage.observer
        try observe?(.frames(r.card,0,r.frames))
        for i in 0..<r.frames {
            let frame=try autoreleasepool {try read(r.layout.frame)}
            guard frame.count==r.layout.frame,frame.startIndex==0 else {throw RingFormat.invalid}
            credits.wait()
            review.submit(frame,releasing:credits)
            if let observe {
                // A cancellation callback must see only verified frames.
                try review.checkpoint()
                try observe(.frames(r.card,i+1,r.frames))
            }
        }
        let url=memory.folder.appendingPathComponent(card+".pxstream")
        let file=try review.finish(url,header:header,front:memory.note(card+"-front.json"))
        try memory.put(file)
    }

    init(verify url:URL,image:RingImage?=nil) throws {
        let f=try RingSource(url,image:image)
        let r=f.report
        var check=try RingInspection(card:r.card,id:r.registryID,seconds:r.seconds,layout:r.layout)
        let observe=SD200ReadStage.observer
        try observe?(.frames(r.card,0,r.frames))
        for ordinal in 0..<r.frames {
            try autoreleasepool { try check.append(f.read(ordinal)) }
            try observe?(.frames(r.card,ordinal+1,r.frames))
        }
        try self.init(inspected:url,image:image,report:r,inspection:&check)
    }

    fileprivate init(inspected url:URL,image:RingImage?,report:RingReport,inspection:inout RingInspection) throws {
        (levels,overview)=try inspection.finish(report)
        self.image=image
        self.url=url
        self.report=report
        hashes=inspection.hashes
        pairedLatches=report.pairedArm==nil ? []:inspection.positions
        turns=inspection.audit.turns
        clock=try RingClock(report,points:inspection.positions)
        budget=try inspection.budget.finish(report)
    }

    /// Match the final live block to the sealed copy, including look-ahead
    /// and the possible split at a board-memory boundary. Never re-enter DMA.
    func matchesLastPreview(_ samples:Data)->Bool {
        guard let image,let frame=image.frames.last,samples.count==PXIeStreamWindowBytes,
              frame.count==report.layout.frame,hashes.last==RingFormat.digest(frame) else {return false}
        let i=image.frames.count-1
        let kept=report.layout.turns ? Int(PXIeSweepAt(UInt32(i),report.layout.largeFlag).keep):report.layout.block
        guard kept>=PXIeStreamBlockBytes else {return false}
        let start=RingFormat.sampleOffset+kept-PXIeStreamBlockBytes
        let tail=frame[start..<(start+PXIeStreamWindowBytes)]
        if report.circular && !report.layout.turns && PXIeFlowPart(UInt32(i))==3 {
            guard i>=3 else {return false}
            let previous=image.frames[i-2]
            let n=Int(PXIeFlowKeep(UInt32(i-2)))
            guard n>0,n<PXIeStreamBlockBytes,previous.count==frame.count,
                  hashes[i-2]==RingFormat.digest(previous) else {return false}
            return samples.prefix(n)==previous[(report.layout.incoming-n)..<report.layout.incoming] &&
                   samples.dropFirst(n)==tail.dropLast(n)
        }
        return samples==tail
    }

    /// Run an offline measurement against the already checked file. Hash
    /// even the redundant boundary reads and expose each ADC group once.
    /// Slices share an immutable frame. Their startIndex can be nonzero.
    func visitRetained(_ consume:(Data)throws->Void) throws {
        func identity() throws -> [FileAttributeKey:AnyHashable] {
            if image != nil {return [:]}
            let attrs=try FileManager.default.attributesOfItem(atPath:url.path)
            var values=[FileAttributeKey:AnyHashable]()
            for k in [FileAttributeKey.systemNumber,.systemFileNumber,.modificationDate,.size] {
                guard let v=attrs[k] as? AnyHashable else {throw RingFormat.invalid}
                values[k]=v
            }
            return values
        }
        let first=try identity()
        let f=try RingSource(url,image:image)
        guard hashes.count==report.frames,f.report==report else {throw RingFormat.invalid}
        var groups=0
        for i in hashes.indices {
            try autoreleasepool {
                let frame=try f.read(i)
                guard RingFormat.digest(frame)==hashes[i] else {throw RingFormat.invalid}
                let (skip,n)=report.layout.retained(i,circular:report.circular)
                guard n%8==0,skip%8==0,n<=report.layout.block,skip+n<=report.layout.window
                else {throw RingFormat.invalid}
                if n>0 {
                    let start=RingFormat.sampleOffset+skip
                    try consume(frame[start..<start+n])
                    groups+=n/8
                }
            }
        }
        try f.checkSize()
        guard groups==report.groups,try identity()==first
        else {throw RingFormat.invalid}
    }

    /// Return one bounded page with its original board group indices.
    /// Rehash this page so a later file replacement cannot alter the plot.
    func page(_ number:Int) throws -> RingPage {
        guard (1...pages).contains(number) else {throw ScopeError("Stream page number out of range")}
        let start=(number-1)*Self.pageFrames, end=min(start+Self.pageFrames,report.logicalWindows)
        let f=try RingSource(url,image:image)
        guard f.report==report else {
            throw ScopeError("Stream file changed. Reopen it")
        }
        let range=report.layout.pageReads(start,end,circular:report.circular)
        guard !range.isEmpty,range.upperBound<=report.frames else {throw RingFormat.invalid}
        try f.seek(range.lowerBound)
        var skipBytes=start%report.layout.units*PXIeStreamBlockBytes
        var needed=(end-start)*PXIeStreamBlockBytes
        var columns=Array(repeating:[Int16](),count:4)
        for i in 0..<4 {columns[i].reserveCapacity((end-start)*RingFormat.groups)}
        for i in range {
            let frame=try f.read(i)
            guard RingFormat.digest(frame)==hashes[i] else {throw RingFormat.invalid}
            let (skip,kept)=report.layout.retained(i,circular:report.circular)
            guard kept%8==0,kept+skip<=report.layout.window else {throw RingFormat.invalid}
            let omit=min(kept,skipBytes),take=min(needed,kept-omit)
            skipBytes-=omit
            needed-=take
            frame.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                for j in 0..<(take/2) {
                    let v=p.loadUnaligned(fromByteOffset:RingFormat.sampleOffset+skip+omit+j*2,as:Int16.self)
                    columns[j&3].append(Int16(littleEndian:v)>>6)
                }
            }
        }
        guard needed==0,skipBytes==0,columns.allSatisfy({$0.count==(end-start)*RingFormat.groups}) else {throw RingFormat.invalid}
        return RingPage(file:self,number:number,firstGroup:start*RingFormat.groups,columns:columns)
    }

    func export(_ to:URL) throws {
        let staged=to.deletingLastPathComponent().appendingPathComponent(".pxstream-"+UUID().uuidString)
        let fd=Darwin.open(staged.path,O_CREAT|O_EXCL|O_NOFOLLOW|O_WRONLY|O_CLOEXEC,0o600)
        guard fd>=0 else {throw ScopeError("Export file already exists or its directory is not writable")}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? f.close(); try? FileManager.default.removeItem(at:staged)}
        for number in 1...pages {
            try autoreleasepool {try f.write(contentsOf:page(number).csv(header:number==1))}
        }
        try f.synchronize()
        try f.close()
        guard Darwin.link(staged.path,to.path)==0 else {throw ScopeError("Could not export CSV. The destination may already exist")}
    }
}

struct RingPage {
    let file:RingFile
    let number, firstGroup:Int
    let columns:[[Int16]]
    func csv(header:Bool=true) -> Data {
        var text=header ? "group,word_0,word_1,word_2,word_3\n" : ""
        for i in columns[0].indices {
            text+="\(firstGroup+i),\(columns[0][i]),\(columns[1][i]),\(columns[2][i]),\(columns[3][i])\n"
        }
        return Data(text.utf8)
    }
}
