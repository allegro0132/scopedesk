import Foundation

/// Disconnected diagnostic. The FPGA's write cursor distinguishes waiting
/// from a running acquisition. No signal, phase or voltage is inferred.
struct ComparatorStart: Codable, Equatable {
    static let command = "comparator-start-disconnected"
    static let cache = "comparator-start-cache"
    static var invalid:ScopeError {ScopeError("Analog start front-end, routing or write-pointer evidence is inconsistent")}
    let card,registryID,tableSHA256:String
    let key,input,levelMV,lowDAC,highDAC:Int
    let rising,started:Bool
    let words:[UInt64]
    let observationUS,cursorBytes:[Int]
    let stoppedBytes:Int
    let selectorStatus:[Int]?

    static func optionBase(_ version:Int)->Int {
        version>=245 ? 0x20000 : version>=234 ? 0:0x10000
    }
    private static func sample(_ selected:Int,_ value:Int)->Bool {
        let pair=selected & ~1
        return selected==value || ([0x46,0x3c076,2].contains(pair) && (value & ~1)==pair)
    }

    private static func allowed(_ before:Int,_ value:Int,active:Bool,version:Int) -> Bool {
        [0,2,0x4000].contains(before) &&
        ([before,0x3c076,0x3c077].contains(value) ||
         (active ? ([0x46,optionBase(version)|0x148].contains(value) || (before==2 && value==3)) : value==0x4000))
    }
    private static func localReadback(_ before:Int,_ selected:Int,_ released:Int,version:Int) -> Bool {
        if selected==0x47 {
            return version>=227 && before==2 && [0x3c076,0x3c077].contains(released)
        }
        return allowed(before,selected,active:true,version:version) && allowed(before,released,active:false,version:version)
    }
    private static func validCursor(_ v:Int) -> Bool {v>=64 && v<PXIeRingStride && v%8==0}

    /// Both comparison paths must agree with the per-card threshold DAC,
    /// offset DAC and compensation codes before a receipt can be used.
    static func accounting(_ v:[UInt64],_ p:TomicProfile,_ t:FullTriggerChoice)
        throws -> (commands:Int,wait:Int) {
        func lo(_ i:Int) -> Int {Int(v[i]&0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(v[i]>>32)}
        guard v.count>=8,let trigger=p.fullTrigger(t),
              lo(3)==Int(trigger.lowDAC),hi(3)==Int(trigger.highDAC) else {throw invalid}
        var commands=33,wait=152500
        for ch in 0...1 {
            let path=p.disconnected(input:ch,rising:t.rising)
            let center=path.plan(p)
            let down=p.disconnected(input:ch,offsetV:0.125,rising:t.rising).plan(p)
            let up=p.disconnected(input:ch,offsetV: -0.125,rising:t.rising).plan(p)
            guard let cap=path.compensation(p),cap.keyMV==50,cap.offset==692+12*ch,
                  [center,down,up].allSatisfy({$0.status==PXIeTomicOK && $0.adc==2*ch}),
                  center.offsetDAC>down.offsetDAC,center.offsetDAC<up.offsetDAC,
                  ch != t.input || center.offsetDAC==trigger.offsetDAC,
                  lo(4+ch)==Int(center.offsetDAC),hi(4+ch)==Int(cap.code),
                  lo(6+ch)==Int(down.offsetDAC),hi(6+ch)==Int(up.offsetDAC) else {throw invalid}
            for bias in [center,t.rising ? up:down] {
                let shift=bias.offsetDAC != 0x8000,comp=cap.code != 0
                commands+=(shift ? 1:0)+(comp ? 1:0)
                let delay=(shift ? 30000:0)+(comp ? 10000:0)
                wait+=Int(pxieTomicTransitionUS(1000,UInt32(delay)))
            }
        }
        return (commands,wait)
    }

    static func decode(_ v:[UInt64],profile p:TomicProfile,choice t:FullTriggerChoice) throws -> Self {
        func lo(_ i:Int) -> Int {Int(v[i]&0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(v[i]>>32)}
        guard v.count==48,p.api==UInt64(PXIeStampAPI),p.version>=205,p.testPresetField==1000,
              !p.split,p.testBandMHz==20,["A","B"].contains(p.card),v[1] != 0,
              p.registryID=="0x"+String(v[1],radix:16),lo(0)==PXIeStampAPI,
              [PXIeComparatorMoved,PXIeComparatorQuiet].contains(hi(0)),
              lo(2)==t.key,hi(2)==1000 else {throw invalid}
        let (commands,wait)=try accounting(v,p,t)
        let moved=hi(0)==PXIeComparatorMoved
        let base=optionBase(p.version)
        guard localReadback(lo(8),lo(9),lo(10),version:p.version),
              hi(8)==0x10df,hi(9)==0x11df,hi(10)==0x10df,
              lo(11)==base,hi(11)==base|0x148,lo(12)==base|0x48,hi(12)==0x4000,
              lo(13)==4,hi(13)==15,lo(14)==9,hi(14)==(moved ? 36:4),lo(15)==127,hi(15)==9
        else {throw invalid}
        let us=(16..<25).map(lo),cursor=(16..<25).map(hi)
        var samples=[Int]()
        for i in 0..<9 {
            let active=moved && i>=6
            let packed=lo(25+i)
            if p.version>=245 {
                let status=(packed>>4)&0xfffff
                guard packed>>24==0xa0+i,sample(lo(9),status) else {throw invalid}
                samples.append(status)
            }
            let state=p.version>=245 ? packed&15:packed
            guard us[i]<PXIeComparatorLimitUS,i==0 || us[i]>=us[i-1]+PXIeComparatorSpacingUS,
                  state==(active ? 5:2),hi(25+i)==0xc03,
                  active ? validCursor(cursor[i]) && cursor[i]>cursor[i-1] : cursor[i]==0
            else {throw invalid}
        }
        for i in 0...1 {
            guard lo(34+i)>=us[2+3*i],hi(34+i)>=lo(34+i)+30000,hi(34+i)<=us[3+3*i]
            else {throw invalid}
        }
        let idle=lo(38)&65535,config=lo(38)>>16,polls=hi(38),elapsed=hi(37)
        guard lo(36)==2*commands+12,hi(36)==commands,lo(37)==wait,
              elapsed>=us[8]+wait-59000,elapsed<PXIeComparatorTotalUS,
              (3...384).contains(idle),(4...512).contains(config),
              (4+2*commands...128*(4+2*commands)).contains(polls),
              lo(39)==230+samples.count+idle+config+polls,lo(39)<=8192,hi(39)==81+lo(36)+2*idle,hi(39)<=1024,
              lo(40)==65535,hi(40)==65535,[0,2].contains(lo(41)),hi(41)==lo(41),
              [0,4].contains(lo(42)),hi(42)==lo(42),lo(43)==1,hi(43)==1,lo(44)==0x7c7f,
              hi(44)==0xd3,lo(45)==1250,hi(45)==10,v[46]==v[47],let stop=Int(exactly:v[46]),
              moved ? (validCursor(stop) && stop>=cursor[8]) : stop==0 else {throw invalid}
        return Self(card:p.card,registryID:p.registryID,tableSHA256:p.sha256,key:t.key,input:t.input,
                    levelMV:t.levelMV,lowDAC:lo(3),highDAC:hi(3),rising:t.rising,started:moved,
                    words:v,observationUS:us,cursorBytes:cursor,stoppedBytes:stop,
                    selectorStatus:samples.isEmpty ? nil:samples)
    }

    var published:[String:Int] {
        guard words.count==48 else {return [:]}
        func lo(_ i:Int) -> Int {Int(words[i]&0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(words[i]>>32)}
        return ["ComparatorReady":1,"ComparatorStage":10,"ComparatorFailure":0,"ComparatorAt":0,
                "ComparatorObserved":0,"ComparatorKey":key,"ComparatorMoved":started ? 1:0,
                "ComparatorBefore":lo(8),"ComparatorSelected":lo(9),"ComparatorReleased":lo(10),
                "ComparatorPins":127,"ComparatorSamples":9,"ComparatorClock":0x10df,
                "ComparatorWrites":hi(39),"ComparatorReads":lo(39),"ComparatorCommands":hi(36),
                "ComparatorSeen":hi(14),"ComparatorFinal":1,"ComparatorFlags":0x7c7f,
                "ComparatorRaw":stoppedBytes,"ComparatorElapsed":hi(37),"ComparatorReturned":1]
    }

    func verified(_ p:TomicProfile,probe:[String:Int]) -> Bool {
        guard let t=FullTriggerChoice(key:key),let checked=try? Self.decode(words,profile:p,choice:t)
        else {return false}
        return checked==self && checked.published==probe.filter{$0.key.hasPrefix("Comparator")}
    }

    static func hasData(_ rows:[[String:Int]]) -> Bool {
        rows.contains { $0.keys.contains(where:{$0.hasPrefix("Comparator")}) }
    }
    static func eligible(_ rows:[[String:Int]]) -> Bool {
        SenseReport.readyForLocal(rows) && !JointGate.hasData(rows) && rows.allSatisfy { row in
            row["ProbeVersion",default:0]>=205 && row["AnalogRangeMV"]==1000 &&
            row["AnalogBandwidthMHz"]==20 && row["AnalogSweep"]==nil &&
            !row.keys.contains(where:{$0.hasPrefix("Launch") || $0.hasPrefix("Comparator")})
        }
    }
    static func count(_ rows:[[String:Int]]) -> Int? {
        guard rows.count==2 else {return nil}
        if !hasData(rows) {return 0}
        var base=rows,n=0
        for (i,r) in rows.enumerated() {
            let fields=r.filter{$0.key.hasPrefix("Comparator")}
            if fields.isEmpty {continue}
            guard n==i,fields.count==22,r["ComparatorReady"]==1,r["ComparatorStage"]==10,
                  r["ComparatorFailure"]==0,r["ComparatorAt"]==0,r["ComparatorObserved"]==0,
                  let key=r["ComparatorKey"],FullTriggerChoice(key:key) != nil,
                  let before=r["ComparatorBefore"],let active=r["ComparatorSelected"],
                  let after=r["ComparatorReleased"],localReadback(before,active,after,version:r["ProbeVersion"] ?? 0),
                  r["ComparatorPins"]==127,r["ComparatorSamples"]==9,r["ComparatorClock"]==0x10df,
                  let commands=r["ComparatorCommands"],(35...41).contains(commands),
                  let reads=r["ComparatorReads"],reads>=(r["ProbeVersion",default:0]>=245 ? 250:241)+2*commands,reads<=8192,
                  let writes=r["ComparatorWrites"],writes<=1024,writes>=99+2*commands,writes%2==1,
                  r["ComparatorFinal"]==1,r["ComparatorFlags"]==0x7c7f,r["ComparatorReturned"]==1,
                  let elapsed=r["ComparatorElapsed"],(165500..<PXIeComparatorTotalUS).contains(elapsed),
                  let moved=r["ComparatorMoved"],moved==1 || moved==0,r["ComparatorSeen"]==(moved==1 ? 36:4),
                  let raw=r["ComparatorRaw"],moved==1 ? validCursor(raw):raw==0 else {return nil}
            base[i]=r.filter{!$0.key.hasPrefix("Comparator")}
            n+=1
        }
        if n==2 {
            for i in base.indices {
                guard [2,3].contains(base[i]["Recheck"] ?? -1) else {return nil}
                base[i]["Recheck"]=2
            }
        }
        return eligible(base) ? n:nil
    }

    static func next(_ rows:[[String:Int]]) -> String? {
        guard let n=count(rows),n<2 else {return nil}
        if n==1 {return "B"}
        return eligible(rows) ? "A":nil
    }
}
