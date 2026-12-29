import Foundation

/// One scoped, non-streaming clock check on one verified module. Frequency
/// here is the input to the ADC. This counter does not measure 10 MHz ppm.
struct ClockCheck:Sendable,Equatable,Encodable {
    struct Realignment:Sendable,Equatable,Encodable {
        let code,initial,adcWrites,patternWrites,trimWrites,verifiedCores,elapsedUS:Int
        init?(_ code:Int,_ us:Int) {
            let cold=code&1,adc=code>>1&511,pattern=code>>10&15,trim=code>>14&2047
            guard code>>25==15,adc==226+cold,pattern==4,(236...1760).contains(trim),
                  (trim-212)%3==0,(701000..<5300000).contains(us) else {return nil}
            self.code=code
            initial=cold==1 ? 0x10805:0x8e0
            adcWrites=adc;patternWrites=pattern;trimWrites=trim
            verifiedCores=4;elapsedUS=us
        }
        static func valid(_ p:[String:Int],_ prefix:String)->Bool {
            guard let bits=p[prefix+"Alignment"],let us=p[prefix+"AlignUS"] else {return false}
            return Self(bits,us) != nil
        }
    }
    enum Source:String,CaseIterable,Sendable,Encodable {
        case pxi10,clk10,sample
        var code:Int {self == .pxi10 ? 1:self == .clk10 ? 2:3}
        var mux:Int {self == .pxi10 ? 0x10df:self == .clk10 ? 0x20df:0x10dd}
    }
    enum Outcome:String,Sendable,Encodable,CaseIterable {
        case verified,noLock,noSignal,wrongRate,unstable,resetTimeout,armDrift
        var code:Int {Self.allCases.firstIndex(of:self)!+1}
    }
    struct Request:Sendable,Encodable,Equatable {
        let source:Source
        let hz:Int
        init?(_ source:Source,_ hz:Int) {
            guard source == .sample ? (1_250_000_000...2_500_000_000).contains(hz):hz==10_000_000 else {return nil}
            self.source=source
            self.hz=hz
        }
        var token:UInt64 {UInt64(PXIeClockInputTag|source.code)<<32|UInt64(hz)}
        var expected:Int {source == .sample ? hz/16000:156250}
        var key:UInt32 {pxieLiveClockKey(UInt32(source.code),UInt32(hz))}
        var rate:Int {source == .sample ? hz:2_500_000_000}
        func qualified(_ p:[String:Int]) -> Bool {
            guard source != .pxi10,p["LiveClockProtocol"]==2,p["ClockInputProtocol"]==2,
                  Realignment.valid(p,"ClockInput"),
                  p["ClockInputReady"]==1,p["ClockInputResult"]==1,p["ClockInputRestored"]==1,
                  p["ClockInputFailure"]==0,p["ClockInputMode"]==source.code,p["ClockInputHz"]==hz,
                  let a=p["ClockInputFirst"],let b=p["ClockInputSecond"],
                  let lo=p["ClockInputLow"],let hi=p["ClockInputHigh"] else {return false}
            return inRange(a,b) && extremes(lo,hi)
        }
        func extremes(_ lo:Int,_ hi:Int)->Bool {
            guard source == .sample else {return lo==0 && hi==0}
            let valid=(expected-1562)...(expected+1562)
            return valid.contains(lo) && valid.contains(hi) && hi>=lo && hi-lo<=1562
        }
        func inRange(_ a:Int,_ b:Int)->Bool {
            let range=(expected-16)...(expected+16)
            return range.contains(a) && range.contains(b) && abs(a-b)<=16
        }
        func stable(_ counts:[Int])->Bool {
            let valid=(expected-16)...(expected+16)
            guard counts.allSatisfy(valid.contains),let low=counts.min(),let high=counts.max() else {return false}
            return high-low<=16
        }
        func verifiedCapture(_ p:[String:Int])->Bool {
            guard qualified(p),p["LiveClockKey"]==Int(key),
                  Realignment.valid(p,"LiveClockPre"),Realignment.valid(p,"LiveClockPost"),
                  p["LiveClockVerified"]==1,p["LiveClockRestored"]==1,
                  p["LiveClockResult"]==1,p["LiveClockStatus"]==0,p["PCICommand"]==0,
                  let a=p["LiveClockFirst"],let b=p["LiveClockSecond"],
                  let u=p["LiveClockArmFirst"],let v=p["LiveClockArmSecond"],
                  let c=p["LiveClockEndFirst"],let d=p["LiveClockEndSecond"],
                  (154688...157812).contains(p["LiveClockBefore"] ?? 0),
                  (154688...157812).contains(p["LiveClockAfter"] ?? 0),
                  (1..<6_500_000).contains(p["LiveClockCaptureUS"] ?? 0),
                  ((source == .sample ? 587_000:1_159_000)..<2_800_000).contains(p["LiveClockSwitchUS"] ?? 0),
                  stable([a,b,u,v,c,d]) else {return false}
            for stage in ["LiveClock","LiveClockArm","LiveClockEnd"] {
                guard let lo=p[stage+"Low"],let hi=p[stage+"High"],extremes(lo,hi) else {return false}
            }
            return true
        }
    }

    let id:FleetBinding
    let request:Request
    let result:Outcome
    let alignment:Realignment?
    let before,after,first,second,low,high,lock,reads,writes,elapsedUS:Int
    let restoredPXI=true
    let clockCountHz=16000
    var adcHz:Int? {result == .verified ? (first+second)*8000:nil}
    struct Rejected:LocalizedError {
        var afterAlignment=false
        var errorDescription:String? {
            afterAlignment ? L("CLK IN changed during ADC alignment. Not armed. PXI_Clk10 restored."):
                L("CLK IN did not pass the frequency and lock checks")
        }
    }
    static var unqualified:Rejected {Rejected()}
    var canArm:Bool {
        request.source != .pxi10 && result == .verified && request.inRange(first,second) && request.extremes(low,high)
    }

    init(_ data:[UInt64],id:FleetBinding,request q:Request,armReply:Bool=false)throws {
        func lo(_ n:Int)->Int {Int(data[n]&0xffffffff)}
        func hi(_ n:Int)->Int {Int(data[n]>>32)}
        func near(_ x:Int,_ y:Int)->Bool {abs(x-y)<=1562}
        let rejected=ScopeError("Invalid clock receipt or backplane recovery failed")
        guard id.valid,data.count==16,data[0]==UInt64(PXIeStampAPI),data[1]==id.registryID,
              data[2]==q.token,lo(3)==0,let outcome=Outcome.allCases.first(where:{$0.code==hi(3)}),
              near(lo(4),156250),near(hi(4),156250),lo(7)==q.source.mux,hi(7)==0x10df,
              hi(9)==1,(84...10000).contains(lo(10)),data[11]<2_800_000,
              lo(12)==0x20e24,hi(12)==hi(4),lo(13)&1==1,hi(13)&1==1,
              lo(14)==1,hi(14)==(outcome == .verified ? 1:0),data[15]==0x434c4b31 else {throw rejected}
        let sample=q.source == .sample,local=q.source == .pxi10
        let a=lo(5),b=hi(5),low=lo(6),high=hi(6),lock=lo(9),writes=hi(10),time=Int(data[11])
        let ready=(lo(8)&4) != 0 && (hi(8)&4)==0
        let count=local ? 4:sample ? 23:18
        if local {
            guard data[13]==0x100000001 else {throw rejected}
            alignment=nil
        } else {
            guard let restored=Realignment(lo(13)>>1,hi(13)>>1) else {throw rejected}
            alignment=restored
        }
        guard (low|high)==0 || sample,low<0x80000000,high<0x80000000,
              lo(8)<0xffffffff,hi(8)<0xffffffff,lock<0xffffffff,
              local ? (data[8]==0 && time>=5000):time>=572000,
              !local || outcome == .verified, a<0x80000000,b<0x80000000 else {throw rejected}
        if outcome == .armDrift {
            guard armReply,!local,ready,lock==0,writes==count+2,
                  time>=(sample ? 572_000:1_144_000)+10_000,
                  q.inRange(a,b),q.extremes(low,high) else {throw rejected}
        } else if outcome == .resetTimeout {
            guard !ready,!local,writes==(sample ? 19:13),a|b|low|high|lock==0 else {throw rejected}
        } else if outcome == .noLock {
            guard q.source == .clk10,ready,lock != 0,time>=1_144_000,
                  (writes==16 && a|b==0) || (writes==18 && near(a,156250) && near(b,156250) && near(a,b))
            else {throw rejected}
        } else {
            guard (local || ready),lock==0,writes==count,
                  time>=(local ? 0:sample ? 572000:1_144_000)+5000 else {throw rejected}
            let expected:Outcome
            if a==0 || b==0 {expected = .noSignal}
            else if !near(a,q.expected) || !near(b,q.expected) {expected = .wrongRate}
            else if !near(a,b) || (sample && (low==0 || high<low || high-low>1562)) {expected = .unstable}
            else {expected = .verified}
            guard outcome==expected else {throw rejected}
            if !near(a,q.expected) || !near(b,q.expected) || !near(a,b) {
                guard low|high==0 else {throw rejected}
            }
        }
        self.id=id
        request=q
        result=outcome
        before=lo(4);after=hi(4)
        first=a;second=b
        self.low=low;self.high=high;self.lock=lock
        reads=lo(10);self.writes=writes;elapsedUS=time
    }

    func matches(_ p:[String:Int])->Bool {
        let fields=["Protocol":2,"Mode":request.source.code,"Hz":request.hz,
                    "Alignment":alignment?.code ?? 0,"AlignUS":alignment?.elapsedUS ?? 0,
                    "AlignStage":alignment==nil ? 0:4,"AlignError":0,
                    "ADCInitial":alignment?.initial ?? 0,"ADCWrites":alignment?.adcWrites ?? 0,
                    "PatternWrites":alignment?.patternWrites ?? 0,"TrimWrites":alignment?.trimWrites ?? 0,
                    "Before":before,"After":after,"First":first,"Second":second,
                    "High":high,"Low":low,"Status":lock,"Result":result.code,
                    "Ready":result == .verified ? 1:0,"Restored":1,"Writes":writes,
                    "Elapsed":elapsedUS,"Failure":0,"At":0x20e24,"Last":after]
        guard p["PCICommand"]==0,fields.allSatisfy({p["ClockInput"+$0.key]==$0.value}) else {return false}
        guard result == .armDrift else {return true}
        guard p["LiveClockProtocol"]==2,Realignment.valid(p,"ClockInputArm"),
              let a=p["ClockInputArmFirst"],let b=p["ClockInputArmSecond"],
              let lo=p["ClockInputArmLow"],let hi=p["ClockInputArmHigh"],
              [a,b,lo,hi].allSatisfy({(0..<0x80000000).contains($0)}),
              request.source == .sample || (lo==0 && hi==0) else {return false}
        return !request.stable([first,second,a,b]) || !request.extremes(lo,hi)
    }
}
