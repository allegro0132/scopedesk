import Foundation
import CryptoKit
import Darwin

/// Immutable copy from the signed extension's CPU page. No pointers
/// survive an acknowledgement. Never use live evidence to open a file.
struct StreamPreviewClock:Equatable,Sendable,Encodable {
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
struct RingFront:Codable,Equatable {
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
                ["Sense","Input","Manual","Tick","Fast","Comparator","Gate","Launch","Edge","Joint","Live","Record","Repeat",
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
        binding>0 && version>=118 && version<=Int(PXIeStampAPI)-0x51600000+5 &&
        tableSHA256.utf8.count==64 && tableSHA256.utf8.allSatisfy{(48...57).contains($0)||(97...102).contains($0)} &&
        Self.validFields(fields,key:presetKey,version:version)
    }
}

// A D500 wide read yields exactly two ordinary 3,840-group preview blocks.
// Physical counts refer to PCI transactions. Acknowledgements and checksums
// cover the entire transaction, including the single 256-byte read-ahead.
struct RingLayout: Equatable {
    let doubleWindow:Bool
    var units:Int {doubleWindow ? 2:1}
    var block:Int {doubleWindow ? PXIeDoubleBlockBytes:PXIeStreamBlockBytes}
    var window:Int {block+PXIeStreamOverlap}
    var incoming:Int {PXIeRingWords*8+window}
    var frame:Int {incoming+16}
    var slots:Int {doubleWindow ? PXIeDoubleSlots:PXIeRingSlots}
    func limit(_ seconds:Int) -> Int {doubleWindow ? (seconds==1 ? PXIeDoubleCount:0):RingReport.limit(seconds)}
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
    var layout:RingLayout {summary.count==16 && (summary[11]&0xffffffff)==PXIeDoubleCount ? .wide:.ordinary}
    var frameLimit:Int {layout.limit(seconds)}
    static func wraps(_ seconds:Int)->Bool { seconds==45 || seconds==180 || seconds==900 }
    static func wrappingDuration(_ state:[String:Int])->Int? {
        guard let requested=state["RingLimit"],let divisor=state["StreamDivisor"],
              let seconds=duration(limit:requested,divider:divisor),wraps(seconds) else {return nil}
        return seconds
    }
    var circular:Bool { Self.wraps(seconds) }
    var logicalWindows:Int {
        guard frames>0,frames<=frameLimit else {return 0}
        return circular ? Int(PXIeFlowLogical(UInt32(frames))):frames*layout.units
    }
    var groups: Int { logicalWindows * PXIeStreamBlockBytes / 8 }
    var slotRollovers:Int {
        guard circular,logicalWindows>0 else {return 0}
        return Int(PXIeFlowLaps(UInt32(frames)))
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
            !circular && front.map{!RingStep.present($0.fields)}==true
    }
    var normalInputClock:Bool {singleFrontClock && Self.frontClock(seconds,version:probeVersion)}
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
    var divisor:Int {Self.divider(seconds)}
    static func duration(limit:Int,divider:Int) -> Int? {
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
        if circular {
            return Self.accepts(seconds,version:probeVersion) && round==1 && previousStop==0 && trace[14]==0 && trace[15]==0 &&
                (finiteSource==0 || finiteSource==PXIeRingAfterFront) &&
                Self.plausibleStop(Int(summary[2]&0xffffffff),frames:frames,flowLimit:Self.limit(seconds))
        }
        if probeVersion==83 {return summary[10]==0 && trace[14]==0}
        guard (1...PXIeRingRounds).contains(round),Self.plausibleStop(Int(summary[2]&0xffffffff),frames:frames*layout.units)
        else {return false}
        if round==1 {return previousStop==0 && trace[14]==0}
        return Self.plausibleStop(previousStop) && (trace[14]==0 || trace[14]==UInt64(previousStop))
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
                  ["Live","Repeat","Preview","Response","Listen"].contains(where:pair.key.hasPrefix) ||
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
        guard let round=p["RingRound"],(1...PXIeRingRounds).contains(round),p["RingClosed"]==round,
              let prev=p["RingPrevious"],round==1 ? prev==0 : plausibleStop(prev),
              let count=p["StreamCompleted"],let limit=p["RingLimit"],
              let divider=p["StreamDivisor"],let seconds=duration(limit:limit,divider:divider),
              accepts(seconds,version:version),(1...limit).contains(count),
              p["RingWindowBytes"]==(limit==PXIeDoubleCount ? PXIeDoubleWindowBytes:nil),
              !wraps(seconds) || (round==1 && (source==0 || source==PXIeRingAfterFront) &&
                ((p["RingDuo"]==nil && p["RingTickets"]==nil) ||
                 (duoSelector(seconds,version:version) != nil && p["RingDuo"]==1 && p["RingTickets"]==count+1 &&
                  p["RingHighWater"]==1 && p["RingAck"]==count-1))),
              p["RingEarly"]==(count<limit ? 1:0),
              let stable=p["StreamStable"],plausibleStop(stable,frames:count*(limit==PXIeDoubleCount ? 2:1),flowLimit:wraps(seconds) ? limit:0),
              let high=p["RingHighWater"],(1...min(limit==PXIeDoubleCount ? PXIeDoubleSlots:PXIeRingSlots,count)).contains(high),
              let ack=p["RingAck"],(max(0,count-high)..<count).contains(ack),
              p["StreamMatches"]==(wraps(seconds) ? Int(PXIeFlowMatches(UInt32(count))):count-1),p["StreamEntered"]==count,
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
        if limit==PXIeDoubleCount {
            guard version>=268,single,seconds==1,round==1,p["RingFrontKey"]==1000,p["RingTickets"]==nil,
                  p["RingFrontGate"]==nil,!p.keys.contains(where:{$0.hasPrefix("RingStart")}) else {return nil}
        }
        if sweep && (!single || !clockPoint(round,key:p["RingFrontKey"],seconds:seconds)) {return nil}
        if sweep || (single && frontClock(seconds,version:version)) {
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

    /// Only one card is eligible. While the prior caller is publishing to
    /// disk, RingClosed still trails RingRound, so both cards stay blocked.
    static func nextRound(_ boards:[[String:Int]],card:String,seconds:Int?=nil,stepKey:Int?=nil,waitKey:Int?=nil,doubleWindow:Bool=false)->Int? {
        guard let history=SingleHistory(boards) else {return nil}
        return nextRound(history,card:card,seconds:seconds,stepKey:stepKey,waitKey:waitKey,doubleWindow:doubleWindow)
    }

    static func nextRound(_ history:SingleHistory,card:String,seconds:Int?=nil,stepKey:Int?=nil,waitKey:Int?=nil,doubleWindow:Bool=false)->Int? {
        let boards=history.boards,source=history.source,a=history.a,b=history.b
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
        var expected=["RingLimit":frameLimit,"RingEarly":stoppedEarly ? 1:0,
                      "RingHighWater":stats.peakOutstanding,"RingAck":stats.lastAcknowledgement,
                      "StreamReady":quiet ? 0:1,"StreamPrior":Self.finiteRounds(finiteSource),"StreamFailure":0,"StreamFlags":0x7c7f,
                      "StreamEntered":frames,"StreamCompleted":frames,"StreamMatches":stats.matches,
                      "StreamBias":0,"StreamDivisor":divisor,"StreamIdle":1,"StreamStopped":65535,
                      "StreamStable":Int(summary[2]&0xffffffff),"StreamRetained":0,"StreamRestored":1,
                      "StreamReads":Int(control[2]&0xffffffff),"StreamWrites":Int(control[2]>>32)]
        if layout.doubleWindow {expected["RingWindowBytes"]=PXIeDoubleWindowBytes}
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

    fileprivate func noStartData() throws -> Data {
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
        guard case .file(let result)=self else {throw ScopeError("未检测到模拟边沿，只有停机报告")}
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
}

private enum RingFormat {
    static let prefix=Data("SD200R01".utf8)
    static let widePrefix=Data("SD200R02".utf8)
    static let header=16384
    static let sampleOffset=PXIeRingWords*8
    static let incoming=sampleOffset+PXIeStreamWindowBytes
    static let frame=incoming+16
    static let groups=PXIeStreamBlockBytes/8
    static let invalid=ScopeError("流式文件的格式、状态或完整性校验失败")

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
        var out=report.layout.doubleWindow ? widePrefix:prefix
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
        let bytes=try read(f,header)
        let length=word(bytes,8)
        guard bytes.prefix(8)==prefix || bytes.prefix(8)==widePrefix,length>0,length<=UInt64(header-48) else {throw invalid}
        let end=48+Int(length)
        let payload=bytes.subdata(in:48..<end)
        guard digest(payload)==bytes[16..<48],bytes[end...].allSatisfy({$0==0}) else {throw invalid}
        let result=try JSONDecoder().decode(RingReport.self,from:payload)
        guard result.identityOK,(bytes.prefix(8)==widePrefix)==result.layout.doubleWindow else {throw invalid}
        if result.pairedArm != nil || result.front != nil || result.probeVersion>=118, try headerData(result) != bytes {throw invalid}
        return result
    }
}

private struct RingAudit {
    let card,id:String
    let limit,periodNS:Int
    let layout:RingLayout
    private var hash=SHA256()
    private var sameStatus=true
    private var first:StreamBlocks.Point?
    private var last:StreamBlocks.Point?
    private var previousTail=Data()
    private var circular:Bool {limit==PXIeFlowLimit || limit==PXIeLongFlowLimit}
    private var deadline:Int {
        circular ? Int(PXIeFlowDeadline(UInt32(limit),UInt32(periodNS*5/4))):PXIeRingDeadlineUS/1000*periodNS
    }
    private(set) var arm:RingArmTime?
    private var startTag=0
    private var gateWords=[UInt64]()
    private var smallestDelay=Int.max
    private(set) var turns=[RingTurn]()
    private(set) var stats=RingStats()

    init(card:String,id:String,seconds:Int,layout:RingLayout = .ordinary) throws {
        self.card=card;self.id=id
        self.layout=layout
        limit=layout.limit(seconds)
        periodNS=RingReport.periodNS(seconds)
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
        let absolute=circular ? Int(PXIeFlowStart(UInt32(index))):index*layout.block
        let offset=absolute%PXIeRingStride
        let pace=circular ? Int(PXIeFlowPace(UInt32(index))):absolute
        let common=circular ? Int(PXIeFlowOverlap(UInt32(index))):PXIeStreamOverlap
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
              !circular || PXIeFlowWithin(UInt32(max(0,index-1)),UInt32(position.rawBytes),UInt32(limit)) != 0,
              position.rawBytes>=pace+layout.window+PXIeStreamGuard+64,
              position.afterUS<=begin, begin<end,end<deadline,
              !layout.doubleWindow || (tag==0 && timing==nil && end<earliest+PXIeDoubleLagUS),
              position.beforeUS>=stats.lastEndUS, position.rawBytes>stats.lastProgress,
              ack<=index, ack>=stats.lastAcknowledgement,
              index-ack<layout.slots,
              total>UInt64(index),total<=UInt64(min(limit,index+layout.slots)),
              total>=UInt64(stats.lastPublished),
              receipt>=UInt64(stats.lastReceiveUS),receipt<UInt64(deadline+8_000_000) else {
            throw ScopeError("流式窗口 \(index+1) 的进度、交接或时序异常")
        }
        let samples=data.subdata(in:RingFormat.sampleOffset..<layout.incoming)
        if index>0 && (common>previousTail.count || common>samples.count ||
                       (common==0 && !(circular && PXIeFlowPart(UInt32(index))==2)) ||
                       samples.prefix(common) != previousTail.suffix(common)) {
            throw ScopeError("流式窗口 \(index+1) 重叠区不一致")
        }
        let wave=try DMAWave(archive:samples,card:card,id:id,link:Array(v[8..<24]),
                             details:Array(v[24..<40]),stream:true,ring:true,doubleWindow:layout.doubleWindow)
        guard wave.payloadQualified,wave.slotStartBytes==0,wave.slotOffsetBytes==offset,
              wave.transferLimit==layout.window else {
            throw ScopeError("流式窗口 \(index+1) 的 DMA 状态或码值校验失败")
        }
        if first==nil {first=position;stats.firstProgress=position.rawBytes;stats.firstEndUS=end;stats.firstReceiveUS=Int(receipt)}
        if let t=timing {
            arm=t
            turns.append(RingTurn(beginUS:t.beginUS+UInt64(begin),endUS:t.beginUS+UInt64(end)))
        }
        if wave.deferredSeek==true {stats.recordWait(wave.seekPolls)}
        stats.frames+=1
        stats.retainedBytes+=circular ? Int(PXIeFlowKeep(UInt32(index))):layout.block
        if index>0 && common>0 {stats.matches+=1}
        stats.lastAcknowledgement=ack
        stats.peakOutstanding=max(stats.peakOutstanding,stats.frames-ack)
        stats.maxMasterUS=max(stats.maxMasterUS,wave.dma.busMasterWindowUS)
        stats.totalMasterUS+=wave.dma.busMasterWindowUS
        stats.lastReceiveUS=Int(receipt)
        stats.lastPublished=Int(total)
        stats.maxBatch=max(stats.maxBatch,Int(total)-index)
        stats.lastEndUS=end
        stats.lastProgress=position.rawBytes
        stats.minMargin=min(stats.minMargin,position.rawBytes-absolute-layout.window)
        last=position
        previousTail=circular ? samples:Data(samples.suffix(PXIeStreamOverlap))
        hash.update(data:data)
        return position
    }

    func digest() -> String { RingFormat.hex(hash.finalize()) }

    func verify(_ report:RingReport) throws {
        guard report.identityOK,card==report.card,id==report.registryID,stats==report.stats,
              arm==report.pairedArm,turns.count==(arm==nil ? 0:stats.frames),
              startTag==(report.stimulus?.tag ?? report.sharedStart?.tag ?? 0),
              gateWords==Array((report.stimulus?.trace ?? []).dropFirst()),
              smallestDelay>=(report.stimulus?.delay ?? report.sharedStart?.delay ?? 0),
              digest()==report.sha256,let first,let last,layout==report.layout,limit==report.frameLimit,periodNS==RingReport.periodNS(report.seconds)
        else {throw RingFormat.invalid}
        let s=report.summary,lo=Self.low,hi=Self.high,n=stats.frames
        let fresh=StreamBlocks.Point(s,6),final=StreamBlocks.Point(s,13)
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
        }
        guard lo(s[0])==n,hi(s[0])==n,lo(s[1])==stats.matches,hi(s[1])==1,
              stats.retainedBytes==report.groups*8,
              lo(s[3])==report.divisor,hi(s[3])==1,lo(s[4])==layout.block,hi(s[4])==256,
              lo(s[5])==PXIeRingStride,hi(s[5])==deadline,
              (1...PXIeStreamStartupPolls).contains(lo(s[9])),report.validPrior,
              lo(s[11])==limit,hi(s[11])==(n<limit ? 1:0),
              lo(s[12])==stats.peakOutstanding,hi(s[12])==stats.lastAcknowledgement,
              fresh.fits(ring:true,periodNS:periodNS),
              fresh.rawBytes<64+PXIeStreamWindowBytes+PXIeStreamGuard+(report.sharedStart?.stepped==true ? layout.block:0),
              fresh.afterUS<=first.beforeUS, fresh.rawBytes<first.rawBytes,
              last.rawBytes<final.rawBytes,stats.lastEndUS<=final.beforeUS,stats.lastPublished==n,
              report.control[3]<UInt64(deadline+150000),
              StreamBlocks.controller(s,report.control,report.trace,count:n,firstBytes:first.rawBytes,last:final,ring:true,periodNS:periodNS,
                  flowLimit:circular ? limit:0,frontClock:report.normalInputClock,doubleWindow:layout.doubleWindow,
                  startTag:report.sharedStart?.tag ?? 0,startVersion:report.probeVersion,
                  startPolls:report.sharedStart?.polls ?? 0,gateChecks:report.sharedStart?.gateChecks ?? 0,stepTrace:report.stimulus?.trace ?? [])
        else {throw ScopeError("连续流的起点、末尾、停机或 PCI 复原证据不一致")}
    }
}

/// One writer per connection. The partial file remains deliberately unreadable
/// until a clean STOP, command restoration and independent disk pass succeed.
final class RingWriter {
    private var audit:RingAudit
    let seconds,version:Int
    private let folder,partial:URL
    private var file:FileHandle?
    var beforePublish:((RingReport) throws -> Void)?
    private(set) var failed=false
    var frames:Int { audit.stats.frames }
    var layout:RingLayout {audit.layout}
    static var frameBytes:Int { RingFormat.incoming }

    // Includes each frame trailer and the fixed per-file header.
    static func waveformBytes(seconds:Int,layout:RingLayout = .ordinary)->Int {
        RingFormat.header+layout.limit(seconds)*layout.frame
    }
    // Exact preflight requirement for one run, including the space for
    // reports and sidecars. UI estimates and both writers share this formula.
    static func requiredSpace(seconds:Int,both:Bool,layout:RingLayout = .ordinary)->Int {
        (both ? 2:1) * (waveformBytes(seconds:seconds,layout:layout) + 4*1024*1024)
    }
    static var maximumFileBytes:Int { RingFormat.header+PXIeLongFlowLimit*RingFormat.frame }

    init(folder:URL,card:String,id:String,seconds:Int,version:Int,layout:RingLayout = .ordinary) throws {
        guard RingReport.accepts(seconds,version:version),!layout.doubleWindow || (version>=268 && seconds==1) else {throw RingFormat.invalid}
        audit=try RingAudit(card:card,id:id,seconds:seconds,layout:layout)
        self.folder=folder; self.seconds=seconds; self.version=version
        partial=folder.appendingPathComponent(card+".incomplete")
        let fd=Darwin.open(partial.path,O_CREAT|O_EXCL|O_NOFOLLOW|O_WRONLY|O_CLOEXEC,0o600)
        guard fd>=0 else { throw ScopeError("无法创建连续流文件，请选择空目录") }
        let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        file=handle
        try handle.write(contentsOf:Data(count:RingFormat.header))
    }
    deinit {try? file?.close()}

    func append(_ bytes:Data,receivedUS:UInt64,published:UInt32) throws {
        guard let file,!failed,bytes.count==layout.incoming else {failed=true;throw RingFormat.invalid}
        var data=bytes
        var values=(receivedUS.littleEndian,UInt64(published).littleEndian)
        withUnsafeBytes(of:&values) {data.append(contentsOf:$0)}
        do {
            try audit.accept(data)
            try file.write(contentsOf:data)
        } catch {failed=true;throw error}
    }

    func finishNoStart(summary:[UInt64],control:[UInt64],trace:[UInt64],origin:String,
                       front:RingFront?,sharedStart:RingStart?=nil) throws -> RingReport {
        guard let f=file,!failed,frames==0,!layout.doubleWindow else {throw RingFormat.invalid}
        file=nil
        defer {try? f.close()}
        let report=RingReport(origin:origin,card:audit.card,registryID:audit.id,probeVersion:version,
                              seconds:seconds,summary:summary,control:control,trace:trace,stats:audit.stats,
                              sha256:audit.digest(),referenceSource:"PXI_Clk10",calibrated:false,
                              timebaseVerified:false,synchronized:false,pairedArm:sharedStart?.arm ?? audit.arm,front:front,sharedStart:sharedStart)
        let data=try report.noStartData()
        try f.truncate(atOffset:0)
        try f.seek(toOffset:0)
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
        guard let f=file,!failed else {throw RingFormat.invalid}
        file=nil
        defer {try? f.close()}
        let report=RingReport(origin:origin,card:audit.card,registryID:audit.id,probeVersion:version,
                              seconds:seconds,summary:summary,control:control,trace:trace,stats:audit.stats,
                              sha256:audit.digest(),referenceSource:"PXI_Clk10",calibrated:false,
                              timebaseVerified:false,synchronized:false,pairedArm:audit.arm,front:front,sharedStart:sharedStart)
        try audit.verify(report)
        try f.seek(toOffset:0)
        try f.write(contentsOf:RingFormat.headerData(report))
        try f.synchronize()
        try f.close()
        let url=folder.appendingPathComponent(audit.card+".pxstream")
        var file=try RingFile(verify:partial)
        guard file.report==report else {throw RingFormat.invalid}
        try beforePublish?(report)
        // Publish via a no-replace link. The file never becomes visible with a
        // partial header, even if a second process chose the same destination.
        guard Darwin.link(partial.path,url.path)==0 else {throw ScopeError("连续流文件已存在或目录无法发布文件")}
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
            let pace=circular ? Int(PXIeFlowPace(i)):Int(i)*layout.block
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
            if !circular || PXIeFlowComplete(i+1) != 0 {
                if blockEnd != 0 {intervals.append(end-blockEnd)}
                blockEnd=end
            }
        }

        func finish(_ r:RingReport) throws -> RingBudget {
            let s=r.stats,n=r.logicalWindows/r.layout.units-1
            guard lead.count==r.frames,intervals.count==n,blockEnd==s.lastEndUS,
                  let first=lead.first,let last=lead.last,let low=lead.min(),let high=lead.max(),
                  low>=0,previousMaster==s.totalMasterUS else {throw RingFormat.invalid}
            let deadline=RingReport.deadline(r.seconds)
            let period=RingReport.periodNS(r.seconds),step=period*RingFormat.groups*r.layout.units
            let elapsed=s.lastEndUS-s.firstEndUS
            guard n==0 || elapsed>0 else {throw RingFormat.invalid}
            // The initial arm, settle and first DMA are a one-off cost.
            // Never extrapolate a stopped, synthetic, gated or paired run.
            var estimates=[Projection]()
            if r.origin=="directDMA",!r.layout.doubleWindow,!r.stoppedEarly,!r.circular,r.pairedArm==nil,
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
        @inline(__always) mutating func add(_ raw:UInt64) {
            let x=Int(Int16(truncatingIfNeeded:raw)>>6)
            lo=min(x,lo)
            hi=max(x,hi)
            bottom += x == -512 ? 1:0
            top += x == 511 ? 1:0
            sum+=Int64(x)
            squares+=Int64(x*x)
        }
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
            guard !layout.doubleWindow || !circular,frames<(circular ? PXIeLongFlowLimit:layout.doubleWindow ? PXIeDoubleCount:PXIeRingMaxCount),frame.count==layout.frame else {throw RingFormat.invalid}
            let kept=circular ? Int(PXIeFlowKeep(UInt32(frames)))/8:layout.block/8
            let skip=circular ? Int(PXIeFlowSkip(UInt32(frames))):0
            if layout.doubleWindow {
                try accumulate(frame,start:RingFormat.sampleOffset)
                try accumulate(frame,start:RingFormat.sampleOffset+PXIeStreamBlockBytes)
            } else if kept>0 {try accumulate(frame,start:RingFormat.sampleOffset+skip,count:kept)}
            groups+=kept
            frames+=1
        }
        fileprivate mutating func accumulate(_ frame:Data,start:Int,count:Int=RingFormat.groups) throws {
            guard start>=0,start<=frame.count,(1...RingFormat.groups).contains(count),frame.count-start>=count*8 else {throw RingFormat.invalid}
            try frame.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
                var bits:UInt64=0
                for i in 0..<count {
                    let offset=start+i*8
                    let w=UInt64(littleEndian:bytes.loadUnaligned(fromByteOffset:offset,as:UInt64.self))
                    bits |= w
                    a.add(w)
                    b.add(w>>16)
                    c.add(w>>32)
                    d.add(w>>48)
                }
                guard bits&0x003f003f003f003f==0 else {throw RingFormat.invalid}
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
        mutating func finishPage(into total: inout Self, paired: Bool) throws -> RingOverview.Page {
            let count=groups-total.groups
            guard count>0,count<=RingOverview.pageGroups,count%RingFormat.groups==0,
                  total.groups%RingOverview.pageGroups==0,frames>total.frames else {throw RingFormat.invalid}
            let values=paired ? [a.pooled(with:c),b.pooled(with:d)]:[a,b,c,d]
            let bands=values.map { RingOverview.Band(low:$0.lo,high:$0.hi,atLowRail:$0.bottom,
                                                      atHighRail:$0.top,sum:$0.sum) }
            let page=RingOverview.Page(number:1+total.groups/RingOverview.pageGroups,
                firstGroup:total.groups,groups:count,firstRead:total.frames,reads:frames-total.frames,bands:bands)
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
        var crossesBoundary: Bool { reads > groups/RingFormat.groups }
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
            let readEnd=report.circular ? Int(PXIeFlowPrefix(UInt32(end))):end/report.layout.units
            guard row.number==i+1, row.firstGroup==start, row.groups==n, row.bands.count==layout.count,
                  row.firstRead==seen, row.reads>0, seen+row.reads==readEnd, readEnd<=report.frames
            else {throw RingFormat.invalid}
            seen=readEnd
        }
        guard seen==report.frames else {throw RingFormat.invalid}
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

struct RingFile {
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
            throw ScopeError("双卡连续流请从 AB.pxduo 打开，需同时核对两张卡")
        }
        return file
    }

    fileprivate init(verify url:URL) throws {
        let f=try FileHandle(forReadingFrom:url)
        defer { try? f.close() }
        let report=try RingFormat.readHeader(f)
        guard try f.seekToEnd()==UInt64(RingFormat.header+report.layout.frame*report.frames) else {throw RingFormat.invalid}
        try f.seek(toOffset:UInt64(RingFormat.header))
        var hashes=[Data]()
        var positions=[StreamBlocks.Point]()
        var codes=RingCodeLevels.Builder(), total=RingCodeLevels.Builder()
        var rows=[RingOverview.Page]()
        let paired=report.hasPairedColumns
        func pageEnd(_ number:Int) -> Int {
            let n=min(number*Self.pageFrames,report.logicalWindows)
            return report.circular ? Int(PXIeFlowPrefix(UInt32(n))):n/report.layout.units
        }
        var end=pageEnd(1)
        var budget=RingBudget.Builder()
        var audit=try RingAudit(card:report.card,id:report.registryID,seconds:report.seconds,layout:report.layout)
        let observe=SD200ReadStage.observer
        try observe?(.frames(report.card,0,report.frames))
        for ordinal in 0..<report.frames {
            try autoreleasepool {
                let frame=try RingFormat.read(f,report.layout.frame)
                let point=try audit.accept(frame)
                positions.append(point)
                budget.append(frame,point,audit.stats,circular:report.circular,layout:report.layout)
                try codes.append(frame,circular:report.circular,layout:report.layout)
                if ordinal+1==end {
                    rows.append(try codes.finishPage(into:&total,paired:paired))
                    end=pageEnd(rows.count+1)
                }
                hashes.append(RingFormat.digest(frame))
            }
            try observe?(.frames(report.card,ordinal+1,report.frames))
        }
        try audit.verify(report)
        self.url=url
        self.report=report
        self.hashes=hashes
        self.pairedLatches=report.pairedArm==nil ? []:positions
        let levels=try total.finish(report)
        self.levels=levels
        self.overview=try RingOverview(report,levels,rows)
        self.turns=audit.turns
        self.clock=try RingClock(report,points:positions)
        self.budget=try budget.finish(report)
    }

    /// Run an offline measurement against the already checked file. Hash
    /// even the redundant boundary reads and expose each ADC group once.
    func visitRetained(_ consume:(Data)throws->Void) throws {
        let expected=UInt64(RingFormat.header+report.layout.frame*report.frames)
        func identity() throws -> [FileAttributeKey:AnyHashable] {
            let attrs=try FileManager.default.attributesOfItem(atPath:url.path)
            var values=[FileAttributeKey:AnyHashable]()
            for k in [FileAttributeKey.systemNumber,.systemFileNumber,.modificationDate,.size] {
                guard let v=attrs[k] as? AnyHashable else {throw RingFormat.invalid}
                values[k]=v
            }
            return values
        }
        let first=try identity()
        let f=try FileHandle(forReadingFrom:url)
        defer {try? f.close()}
        guard hashes.count==report.frames,try f.seekToEnd()==expected else {throw RingFormat.invalid}
        try f.seek(toOffset:0)
        guard try RingFormat.readHeader(f)==report else {throw RingFormat.invalid}
        try f.seek(toOffset:UInt64(RingFormat.header))
        var groups=0
        for i in hashes.indices {
            try autoreleasepool {
                let frame=try RingFormat.read(f,report.layout.frame)
                guard RingFormat.digest(frame)==hashes[i] else {throw RingFormat.invalid}
                let n=report.circular ? Int(PXIeFlowKeep(UInt32(i))):report.layout.block
                let skip=report.circular ? Int(PXIeFlowSkip(UInt32(i))):0
                guard n%8==0,skip%8==0,n<=report.layout.block,skip+n<=report.layout.window
                else {throw RingFormat.invalid}
                if n>0 {
                    let start=RingFormat.sampleOffset+skip
                    try consume(frame.subdata(in:start..<start+n))
                    groups+=n/8
                }
            }
        }
        guard groups==report.groups,try f.seekToEnd()==expected,try identity()==first
        else {throw RingFormat.invalid}
    }

    /// Return one bounded page with its original board group indices.
    /// Rehash this page so a later file replacement cannot alter the plot.
    func page(_ number:Int) throws -> RingPage {
        guard (1...pages).contains(number) else {throw ScopeError("流式页号超出范围")}
        let start=(number-1)*Self.pageFrames, end=min(start+Self.pageFrames,report.logicalWindows)
        let f=try FileHandle(forReadingFrom:url)
        defer {try? f.close()}
        guard try RingFormat.readHeader(f)==report,
              try f.seekToEnd()==UInt64(RingFormat.header+report.layout.frame*report.frames) else {
            throw ScopeError("流式文件已改变，请重新打开")
        }
        let firstRead=report.circular ? Int(PXIeFlowPhysical(UInt32(start))):start/report.layout.units
        let endRead=report.circular ? Int(PXIeFlowPrefix(UInt32(end))):end/report.layout.units
        guard firstRead<endRead,endRead<=report.frames else {throw RingFormat.invalid}
        try f.seek(toOffset:UInt64(RingFormat.header+report.layout.frame*firstRead))
        var columns=Array(repeating:[Int16](),count:4)
        for i in 0..<4 {columns[i].reserveCapacity((end-start)*RingFormat.groups)}
        for i in firstRead..<endRead {
            let frame=try RingFormat.read(f,report.layout.frame)
            guard RingFormat.digest(frame)==hashes[i] else {throw RingFormat.invalid}
            let kept=report.circular ? Int(PXIeFlowKeep(UInt32(i))):report.layout.block
            let skip=report.circular ? Int(PXIeFlowSkip(UInt32(i))):0
            guard kept%8==0,kept+skip<=report.layout.window else {throw RingFormat.invalid}
            frame.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                for j in 0..<(kept/2) {
                    let v=p.loadUnaligned(fromByteOffset:RingFormat.sampleOffset+skip+j*2,as:Int16.self)
                    columns[j&3].append(Int16(littleEndian:v)>>6)
                }
            }
        }
        guard columns.allSatisfy({$0.count==(end-start)*RingFormat.groups}) else {throw RingFormat.invalid}
        return RingPage(file:self,number:number,firstGroup:start*RingFormat.groups,columns:columns)
    }

    func export(_ to:URL) throws {
        let staged=to.deletingLastPathComponent().appendingPathComponent(".pxstream-"+UUID().uuidString)
        let fd=Darwin.open(staged.path,O_CREAT|O_EXCL|O_NOFOLLOW|O_WRONLY|O_CLOEXEC,0o600)
        guard fd>=0 else {throw ScopeError("导出文件已存在或目录不可写")}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? f.close(); try? FileManager.default.removeItem(at:staged)}
        for number in 1...pages {
            try autoreleasepool {try f.write(contentsOf:page(number).csv(header:number==1))}
        }
        try f.synchronize()
        try f.close()
        guard Darwin.link(staged.path,to.path)==0 else {throw ScopeError("无法导出 CSV，目标可能已存在")}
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
