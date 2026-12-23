import Foundation

/// Common 32-word receipt for an isolated start or a paired stream.
/// Before the first DMA, release and stop are explicitly unavailable.
enum StartProof {
    static var invalid:ScopeError { ScopeError("Invalid timing or order for the dual-board shared start") }
    private static let earliest=0x516000c6

    static func profile(_ seconds:Int,api:Int) -> Int? {
        if seconds==20 {return 0}
        guard api>=PXIeDuoLongAPI else {return nil}
        switch seconds {
        case 150: return 1<<24
        case 900: return 2<<24
        default: return nil
        }
    }

    // Paired pulse and individual analog streams distinguish the two
    // kinds of START receipt by tag. Legacy streams kept the initial read.
    static func selector(_ word:Int,api:Int,stream:Bool,selected:Int?=nil)->Int? {
        let cold=[0,2,0x4000]
        guard stream && api>=PXIeRingPulseSetupAPI else {return cold.contains(word) ? word:nil}
        if api>=PXIeRingPulseConfirmAPI {
            guard word>=0,word<=0xffff_ffff,let selected,word&0xffffff==selected else {return nil}
            switch word>>24 {
            case 0x61,0x63:return 0
            case 0x62,0x64,0x66:return 2
            case 0x65:return 0x4000
            default:return nil
            }
        }
        return setupSelector(word,tag:PXIeRingPulseSetupTag)
    }

    static func setupSelector(_ word:Int,tag:Int)->Int? {
        let before=word&0xffff
        let code=(word>>16)&15
        guard word>=0,word<=0xffff_ffff,[0,2,0x4000].contains(before),word&0xfff0_0000==tag,
              (1...4).contains(code) else {return nil}
        let after=[0,2,0x4000,0x3c076][code-1]
        guard before==after || after==0x4000 || (before==2 && after==0x3c076) else {return nil}
        return before
    }

    struct Observations {
        let waiting,times,bytes:[Int]
        let source:Bool
    }
    static func inspect(_ v:[UInt64],card:String,entry:UInt64,replay:Bool=false,
                        running:Bool=false,stream:Bool=false,seconds:Int=20,trial:UInt64?=nil,
                        liveFrames:Int?=nil,liveRearm:Bool=false) throws -> Observations {
        guard v.count==32,entry>0,entry<UInt64.max,v[1]==entry,card=="A" || card=="B" else {throw invalid}
        let source=card=="A"
        let count=source ? PXIeLaunchSteps:PXIeLaunchListenSteps
        let window=UInt64(PXIeLaunchDeadlineUS)
        func lo(_ i:Int) -> Int {Int(v[i] & 0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(v[i]>>32)}
        func offer(_ i:Int) -> UInt64 {v[2+i*2]}
        func ack(_ i:Int) -> UInt64 {v[3+i*2]}
        let arm=v[12],armed=v[13],begin=v[30],end=running ? ack(count-1):v[31]
        let span:UInt64
        if let liveFrames {
            guard stream,!running,trial==nil,lo(0)>=PXIeRollingPairAPI,
                  (1...Int(PXIeRollingMaxFrames)).contains(liveFrames) else {throw invalid}
            span=UInt64(liveFrames+2)*UInt64(PXIeRollingLeaseUS)
        } else {span=stream ? 1200000000:350000}
        guard let stamp=profile(seconds,api:lo(0)),stream || stamp==0,
              (earliest...Int(PXIeStampAPI)).contains(lo(0)),replay || lo(0)==PXIeStampAPI,
              hi(0)==(source ? PXIeLaunchSource:PXIeLaunchListener),
              !running || (stream && v[31]==0),begin>0,end>begin,end-begin<span,
              arm>=begin,arm<=UInt64.max-window,armed>=arm,armed-arm<window,armed<=end
        else {throw invalid}
        var previous=begin
        for i in 0..<PXIeLaunchSteps {
            if i>=count {
                guard offer(i)==0,ack(i)==0 else {throw invalid}
                continue
            }
            guard offer(i)>=previous,ack(i)>=offer(i),ack(i)<=end,
                  ack(i)-offer(i)<(i==0 ? UInt64(PXIeLaunchSetupUS):window) else {throw invalid}
            previous=ack(i)
        }
        guard arm>=ack(0),armed<=offer(1),previous>=arm,previous-arm<window else {throw invalid}
        let waiting=(18...20).map(lo),times=(21...23).map(lo),bytes=(21...23).map(hi)
        for i in 0...2 {
            guard hi(18+i)==0,waiting[i]<PXIeLaunchDeadlineUS,times[i]<PXIeLaunchDeadlineUS,
                  arm+UInt64(waiting[i])>=armed,arm+UInt64(waiting[i])<=offer(1),
                  arm+UInt64(times[i])>=ack(source ? 2:1),arm+UInt64(times[i])<=offer(source ? 3:2),
                  bytes[i]>=64,bytes[i]<PXIeRingStride,bytes[i]%8==0,
                  i==0 || (waiting[i]>=waiting[i-1]+PXIeLaunchSpacingUS &&
                           times[i]>=times[i-1]+PXIeLaunchSpacingUS && bytes[i]>bytes[i-1])
            else {throw invalid}
        }
        if liveRearm {
            // START read 0x3c076 both before and after setup. The two
            // selected reads and the final release must agree with the role.
            let expected=source ? 0x2003:0x3c077
            guard stream,running || liveFrames != nil,trial==nil,lo(0)>=PXIeRollingRearmAPI,
                  lo(24)==(0x67000000 | expected),hi(24)==expected,
                  lo(25)==(running ? 0xffffffff:0x3c076) else {throw invalid}
        } else {
            guard let before=selector(lo(24),api:lo(0),stream:stream,selected:hi(24)) else {throw invalid}
            let selected=[before,0x3c076,0x3c077,source ? 0x458100:0x10108]
            let repeated=source && !stream && !running && lo(0)>=0x516000ec && before==2 && hi(24)==0x2003 &&
                trial==(UInt64(PXIeLaunchConfirmTag | 0x2003)<<32 | 0x3c076) &&
                (lo(25)==0x3c076 || lo(25)==0x3c077)
            // Only the source with 2 → 0x3c076 and two matching selector
            // observations may report 0x2003. Release is checked at closure.
            let pulse=source && stream && lo(0)>=PXIeRingPulseConfirmAPI &&
                lo(24)==0x66002003 && hi(24)==0x2003 &&
                (running || lo(25)==0x3c076 || lo(25)==0x3c077)
            guard [0,2,0x4000].contains(before),selected.contains(hi(24)) || (before==2 && hi(24)==3) || repeated || pulse,
                  running ? lo(25)==0xffffffff:[before,0x4000,0x3c076,0x3c077].contains(lo(25)) else {throw invalid}
        }
        guard [hi(26),lo(27)].allSatisfy({(1...65535).contains($0) && $0&0x100==0}),
              (3...Int(PXIeLaunchMaxPolls)).contains(hi(27)),
              (lo(28)==3 && hi(28)==40 && hi(27)>3) || (lo(28)==5 && hi(28)==32 && hi(27)==3),
              lo(29)==(stamp | (running ? 0x3033f:0x3037f)),hi(29)==count else {throw invalid}
        if source {
            guard [0,0x120].contains(hi(25)),v[14]>=ack(0),v[14]<=arm,lo(26)<PXIeLaunchDeadlineUS,
                  arm+UInt64(lo(26))>=ack(1),arm+UInt64(lo(26))<=v[15],v[15]<=v[16],
                  v[16]<=offer(2),v[17]>=ack(3),v[17]<=offer(4) else {throw invalid}
        } else {
            guard v[14...17].allSatisfy({$0==0}),hi(25)==0,lo(26)==0 else {throw invalid}
        }
        return Observations(waiting:waiting,times:times,bytes:bytes,source:source)
    }

    // Both word vectors have passed local observation checks.
    static func timing(_ a:[UInt64],_ b:[UInt64]) throws -> (pulse:Int,wait:Int) {
        // Both routes precede A drive. B is armed after A is waiting.
        // A pulses once after B's third quiet check. The line stays on
        // until *both* cursors advance. B is then released by A's off gate.
        guard a.count>=32,b.count>=32,a[1] != b[1],a[0]&0xffffffff==b[0]&0xffffffff,
              a[16]>=a[15],b[13]>=b[12],b[12]<=UInt64.max-UInt64(UInt32.max),
              a[3]>=b[2],b[3]>=a[4],a[5]>=b[4],b[5]>=a[6],
              a[9]>=b[6],b[7]>=a[10],a[15]>=b[13],
              b[12]>=a[12],b[13]-a[12]<UInt64(PXIeDuoMaxArmGapUS),
              a[17]>=b[12]+(b[23]&0xffffffff),let pulse=Int(exactly:a[16]-a[15]),
              let wait=Int(exactly:a[15]-b[13]) else {throw invalid}
        return (pulse,wait)
    }
}

/// Each member carries its own immutable receipt. The pair index records
/// the shared source only after verifying their cross-card order.
struct RingStart: Codable, Equatable {
    let words:[UInt64]

    var tag:Int {words.count==32 ? Int(words[0]>>32):0}
    var stepped:Bool {PXIeDuoStepRole(UInt64(tag)) != 0}
    var polls:Int {words.count==32 ? Int(words[27]>>32)&(stepped && source ? 255:0xffffffff):0}
    var primeUS:Int {words.count==32 && stepped && source ? Int(words[27]>>40):0}
    var otherUS:Int {words.count==32 && stepped && source ? Int(words[28]>>41):0}
    var arm:RingArmTime? {
        guard words.count==32 else {return nil}
        return RingArmTime(beginUS:words[12],endUS:words[13])
    }
    var source:Bool {PXIeDuoSource(UInt32(tag)) != 0}
    var registry:[String:Int] {
        ["RingStart":tag,"RingStartReady":1,"RingStartClosed":1,"RingStartPolls":polls,
         "RingStartPins":127,"RingStartPulse":source && edgeKey==nil ? 1:0]
    }
    /// The first allowed transfer is paced from a post-pulse acknowledgement.
    var delay:Int? {
        guard words.count==32 else {return nil}
        if edgeKey != nil {return expired ? nil:Int(words[21]&0xffffffff)}
        let t=words[source ? 7:5]
        guard t>=words[12],t-words[12]<PXIeLaunchDeadlineUS else {return nil}
        return Int(t-words[12])
    }
    func accepts(_ report:RingReport,id:UInt64) -> Bool {
        if edgeKey != nil {
            guard report.probeVersion>=213,!expired,
                  validatesGate(card:report.card,id:id,running:false,version:report.probeVersion,seconds:report.seconds),
                  let arm,arm==report.pairedArm,arm.valid,
                  report.front?.gateTag==tag,report.front?.tag==heldTag,report.front?.fields["RingFrontLevel"]==gateCodes,
                  report.summary.count==16,report.control.count==16 else {return false}
            let first=StreamBlocks.Point(report.summary,6),last=StreamBlocks.Point(report.summary,13)
            return first.beforeUS>=0 && last.afterUS>=0 &&
                lastAck-arm.beginUS<=UInt64(first.beforeUS) && Int(words[23]>>32)<=first.rawBytes &&
                words[31]-arm.beginUS>=UInt64(last.afterUS) && words[31]-words[30]<=report.control[3] &&
                report.summary[9]&0xffffffff==1 && first.status==inputStatus && last.status==inputStatus
        }
        guard report.probeVersion>=204,report.probeVersion<=Int(PXIeStampAPI)-0x51600000+5,
              words.count==32,(words[0]&0xffffffff)==UInt64(0x51600000+report.probeVersion-5),
              let arm,arm.valid,arm==report.pairedArm,delay != nil,
              let observations=try? StartProof.inspect(words,card:report.card,entry:id,replay:true,stream:true,seconds:report.seconds),
              report.summary.count==16,report.control.count==16 else {return false}
        let first=StreamBlocks.Point(report.summary,6),final=StreamBlocks.Point(report.summary,13)
        guard first.beforeUS>=0,final.afterUS>=0,words[31]>arm.beginUS else {return false}
        return words[source ? 11:7]-arm.beginUS<=UInt64(first.beforeUS) &&
            observations.bytes[2]<=first.rawBytes && words[31]-arm.beginUS>=UInt64(final.afterUS) &&
            words[31]-words[30]<=report.control[3] && report.summary[9]&0xffffffff==1
    }
    func finishes(_ prior:Self) -> Bool {
        guard words.count==32,prior.words.count==32 else {return false}
        var expected=words
        expected[25]|=0xffffffff
        expected[29] &= ~UInt64(64)
        expected[31]=0
        return expected==prior.words
    }
}

struct DuoStart: Codable, Equatable {
    let route,source:String
    let pulses,pulseWritesUS,waitAfterBArmUS:Int
    var comparatorKey:Int?=nil
    static func check(_ cards:[RingStart],ids:[UInt64],running:Bool=false,seconds:Int=20,
                      liveFrames:Int?=nil,liveRearm:[Bool]?=nil) throws -> Self {
        guard cards.count==2,ids.count==2,
              liveRearm==nil || (liveRearm?.count==2 && cards.allSatisfy({$0.edgeKey==nil})),
              liveFrames==nil || cards.allSatisfy({$0.edgeKey==nil}) else {throw StartProof.invalid}
        if let key=cards[0].edgeKey {
            guard RingStart.gatePair(cards,ids:ids,running:running,seconds:seconds) else {throw StartProof.invalid}
            return Self(route:"PXI_Trig0",source:"A",pulses:0,pulseWritesUS:0,
                        waitAfterBArmUS:Int(cards[0].words[15]-cards[1].words[13]),comparatorKey:key)
        }
        for i in 0...1 {
            let item=cards[i]
            guard let arm=item.arm,arm.valid,item.delay != nil,item.words[0]&0xffffffff>=0x516000c7 else {
                throw StartProof.invalid
            }
            _=try StartProof.inspect(item.words,card:i==0 ? "A":"B",entry:ids[i],
                                     replay:!running,running:running,stream:true,seconds:seconds,liveFrames:liveFrames,
                                     liveRearm:liveRearm?[i] ?? false)
        }
        let t=try StartProof.timing(cards[0].words,cards[1].words)
        return Self(route:"PXI_Trig0",source:"A",pulses:1,pulseWritesUS:t.pulse,waitAfterBArmUS:t.wait)
    }
}

// An analog source and a passive listener use the same 32-word envelope
// as the one-pulse trial, with disjoint role tags and no pulse fields.
extension RingStart {
    var edgeKey:Int? {
        let n=Int(PXIeDuoGateChoice(UInt64(tag)))
        return n==0 ? nil:n
    }
    private var seen:Int {words.count==32 ? Int(words[28]>>32)&(stepped && source ? 511:0xffffffff):0}
    var expired:Bool {edgeKey != nil && seen==0x104}
    private var inputStatus:Int {0xc03^(heldTag>>10)}
    var heldTag:Int {words.count==32 ? Int(words[29]>>48):0}
    var gateChecks:Int {edgeKey==nil ? 0:Int((words[28]>>16)&65535)}
    var gateCodes:Int {edgeKey==nil ? 0:Int(words[26]>>48)|Int(words[27]&0xffff0000)}
    var lastAck:UInt64 {words.count != 32 ? 0:words[source ? 11:edgeKey==nil ? 7:9]}

    func validatesGate(card:String,id:UInt64,running:Bool,version:Int?=nil,seconds:Int=20) -> Bool {
        let v=words,a=card=="A",span=UInt64(PXIeGateDeadlineUS)
        guard v.count==32,(a || card=="B"),a==source,edgeKey != nil,id>0,id<UInt64.max,id==v[1] else {return false}
        func lo(_ i:Int) -> Int {Int(v[i]&0xffffffff)}
        func hi(_ i:Int) -> Int {Int(v[i]>>32)}
        func offer(_ i:Int) -> UInt64 {v[2+2*i]}
        func ack(_ i:Int) -> UInt64 {v[3+2*i]}
        let end=running ? lastAck:v[31],arm=v[12],armed=v[13],count=a ? 5:4
        let api=lo(0)
        guard let stamp=StartProof.profile(seconds,api:api),api>=PXIeRingGateAPI,api<=PXIeStampAPI,
              PXIeDuoGatePositions(UInt64(tag),UInt64(heldTag),UInt64(api)) != 0,
              version.map({$0==api-0x51600000+5}) ?? (api==PXIeStampAPI),
              (!running || v[31]==0),v[30]>0,end>v[30],end-v[30]<1_200_000_000,end<UInt64.max-span,
              arm>=v[30],armed>=arm,armed<=end,armed-arm<PXIeDuoMaxArmGapUS else {return false}
        var previous=v[30]
        for i in 0..<5 {
            guard i<count else {
                if offer(i)>0 || ack(i)>0 {return false}
                continue
            }
            guard offer(i)>=previous,ack(i)>=offer(i),ack(i)<=end,
                  ack(i)-offer(i)<(i==0 ? UInt64(PXIeGateSetupUS):span) else {return false}
            previous=ack(i)
        }
        let last=UInt64(lo(26)),status=lo(24),now=hi(24)
        let cold=[status,0x3c076,0x3c077],ready=cold+[a ? 0x450148:0x10108]
        guard arm>=ack(a ? 1:0),previous>=armed,previous-arm<span,last<span,
              arm+last>=ack(a ? 2:1),arm+last<=offer(a ? 3:2),
              [0,2,0x4000].contains(status),ready.contains(now) || (a && now==0x46) || (status==2 && now==3),
              running ? lo(25)==Int(UInt32.max):(cold+[0x4000]).contains(lo(25)),
              hi(26)&65535==inputStatus,lo(27)&65535==inputStatus,hi(29)&65535==count,
              lo(29)==(stamp | (running ? 0x3033f:0x3037f)) else {return false}
        let first=lo(28)&255,detected=(lo(28)>>8)&255,n=gateChecks
        if stepped {
            guard seconds==20,heldTag==0 else {return false}
            if a {
                guard (2...PXIeRingGatePolls).contains(n),
                      (60000..<100000).contains(primeUS),v[30]+UInt64(primeUS)<=offer(0),
                      otherUS<PXIeGateDeadlineUS,v[15]<=end,
                      arm+UInt64(otherUS)>=v[15]+UInt64(30000+PXIeRingGateSpacingUS),
                      v[16]>=arm+UInt64(otherUS+30000+(n-1)*PXIeRingGateSpacingUS) else {return false}
            }
        }
        if a {
            let low=hi(26)>>16,high=lo(27)>>16
            guard (1024...3072).contains(low),(1024...3072).contains(high),low != high,
                  [0,0x120].contains(hi(25)),v[14]>=ack(0),v[14]<=offer(1),
                  v[17]>=ack(3),v[17]<=offer(4),(1...PXIeRingGatePolls).contains(n),
                  v[15]>=arm+last,v[15]<=end,v[16]>=v[15]+UInt64(n*PXIeRingGateSpacingUS),
                  v[16]<=arm+UInt64(lo(21)),
                  expired ? n==PXIeRingGatePolls && detected==2 : detected==3 || (detected==5 && first==5)
            else {return false}
        } else if gateCodes != 0 || hi(25) != 0 || v[14...17].contains(where:{$0 != 0}) ||
                    n != 0 || detected != 0 {return false}
        if expired {
            guard first==2,polls==3 else {return false}
        } else {
            guard (first==3 && seen==40 && (4...PXIeLaunchMaxPolls).contains(polls)) ||
                  (first==5 && seen==32 && polls==3) else {return false}
        }
        for j in 0...2 {
            let before=UInt64(lo(18+j)),after=UInt64(lo(21+j)),x=hi(21+j)
            guard hi(18+j)==0,before<span,after<span,arm+before>=armed,arm+before<=offer(a ? 2:1),
                  arm+after>=ack(2),arm+after<=offer(3),
                  expired ? x==0:x>=64 && x<PXIeRingStride && x%8==0,
                  j==0 || (lo(18+j)>=lo(17+j)+PXIeLaunchSpacingUS &&
                             lo(21+j)>=lo(20+j)+PXIeLaunchSpacingUS && (expired || x>hi(20+j)))
            else {return false}
        }
        return true
    }

    static func gatePair(_ pair:[Self],ids:[UInt64],running:Bool=false,expired:Bool=false,seconds:Int=20) -> Bool {
        guard pair.count==2,ids.count==2,ids[0] != ids[1],pair[0].edgeKey != nil,
              pair[0].edgeKey==pair[1].edgeKey,pair.allSatisfy({$0.expired==expired}) else {return false}
        let a=pair[0].words,b=pair[1].words
        guard a.count==32,b.count==32,a[0]&0xffffffff==b[0]&0xffffffff else {return false}
        let version=Int(a[0]&0xffffffff)-0x51600000+5
        for i in 0...1 {
            guard pair[i].validatesGate(card:i==0 ? "A":"B",id:ids[i],running:running,version:running ? nil:version,seconds:seconds)
            else {return false}
        }
        for j in 0..<4 {
            if b[2+2*j]>a[3+2*j] || a[4+2*j]>b[3+2*j] {return false}
        }
        return a[12]>=b[13] && a[13]-b[12]<UInt64(PXIeDuoMaxArmGapUS)
    }
}
