import Foundation

/// One side of the disconnected comparator START test. The two timers
/// use the same host clock. The samples are controller states, never ADCs.
struct JointGateReport: Codable, Equatable {
    let card,registryID,tableSHA256:String
    let key:Int
    let started:Bool
    let observationUS,cursorBytes:[Int]
    let stoppedBytes:Int
    let words:[UInt64]
    static var invalid:ScopeError {ScopeError("Dual-board analog start threshold, routing, timing or write pointer is inconsistent")}

    static func status(_ before:Int,_ x:Int,source:Bool,active:Bool) -> Bool {
        guard [0,2,0x4000].contains(before) else {return false}
        if [before,0x3c076,0x3c077].contains(x) {return true}
        if !active {return x==0x4000}
        return x==(source ? 0x450148:0x10108) || (source && x==0x46) || (before==2 && x==3)
    }
    static func cursor(_ x:Int) -> Bool {x>=64 && x<PXIeRingStride && x%8==0}

    private static func timing(_ v:[UInt64],_ us:[Int],source:Bool,elapsed:Int) -> Bool {
        let n=source ? PXIeGateSteps:PXIeGateListenSteps,limit=UInt64(PXIeGateDeadlineUS)
        func offer(_ i:Int) -> UInt64 {v[48+2*i]}
        func ack(_ i:Int) -> UInt64 {v[49+2*i]}
        let begin=v[58],arm=v[59],armed=v[60],end=v[63]
        guard begin>0,end>begin,end-begin<=UInt64(elapsed),end<UInt64.max-limit,
              arm>0,arm<=armed,armed<=end else {return false}
        var prev=begin
        for i in 0..<PXIeGateSteps {
            guard i<n else {
                if offer(i)>0 || ack(i)>0 {return false}
                continue
            }
            guard offer(i)>=prev,ack(i)>=offer(i),ack(i)<=end,
                  ack(i)-offer(i)<(i==0 ? UInt64(PXIeGateSetupUS):limit) else {return false}
            prev=ack(i)
        }
        guard arm>=ack(source ? 1:0),prev>=arm,prev-arm<limit else {return false}
        if source {
            guard ack(0)<=v[61],v[61]<=offer(1),ack(3)<=v[62],v[62]<=offer(4) else {return false}
        } else if v[61]>0 || v[62]>0 {return false}
        for i in 0..<3 {
            let before=source ? (i==2 ? 2:1):i
            let after=source ? (i==2 ? 3:2):i+1
            guard arm+UInt64(us[3*i]) >= (i==0 ? armed:ack(before)),
                  arm+UInt64(us[3*i+2]) <= offer(after) else {return false}
        }
        for j in 0...1 {
            if !source {
                if v[34+j] != 0 {return false}
                continue
            }
            let start=v[34+j]&0xffff_ffff,done=v[34+j]>>32
            guard start>=UInt64(us[2+3*j]),done>=start+30000,done<=UInt64(us[3+3*j]),
                  arm+start>=ack(j+1) else {return false}
        }
        return true
    }

    static func decode(_ v:[UInt64],profile p:TomicProfile,choice t:FullTriggerChoice) throws -> Self {
        func lo(_ i:Int) -> Int {Int(v[i]&0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(v[i]>>32)}
        let a=p.card=="A"
        guard v.count==64,p.api==UInt64(PXIeStampAPI),p.version>=212,p.testPresetField==1000,
              !p.split,p.testBandMHz==20,a || p.card=="B",v[1] != 0,
              p.registryID=="0x"+String(v[1],radix:16),lo(0)==PXIeStampAPI,
              hi(0)==(a ? PXIeGateSource:PXIeGateListener),lo(2)==t.key,hi(2)==1000 else {throw invalid}
        let commands:Int,serial:Int,wait:Int
        if a {
            (commands,wait)=try ComparatorStart.accounting(v,p,t)
            serial=2*commands+12
            guard [0,0x120].contains(lo(13)),lo(12)==0x120,hi(12)==0x20 else {throw invalid}
        } else {
            commands=0;serial=0;wait=0
            guard v[3...7].allSatisfy({$0==0}),v[12]==0,lo(13)==0 else {throw invalid}
        }
        let moved=hi(14)==36
        guard status(lo(8),lo(9),source:a,active:true),status(lo(8),lo(10),source:a,active:false),
              hi(8)==0x10df,hi(9)==(a ? 0x11df:0x10df),hi(10)==0x10df,
              lo(11)==(a ? 0x450148:0x10108),hi(11)==(a ? 0x450048:0x10008),
              hi(13)==127,lo(14)==9,moved || hi(14)==4,lo(15)==4,hi(15)==15 else {throw invalid}
        let us=(16..<25).map(lo),raw=(16..<25).map(hi)
        for i in 0..<9 {
            let active=moved && i>=6
            guard us[i]<PXIeGateDeadlineUS,i==0 || us[i]>=us[i-1]+PXIeComparatorSpacingUS,
                  lo(25+i)==(active ? 5:2),hi(25+i)==0xc03,
                  active ? cursor(raw[i]) && raw[i]>raw[i-1] : raw[i]==0 else {throw invalid}
        }
        let idle=lo(38)&65535,config=lo(38)>>16,ready=hi(38),elapsed=hi(37)
        guard lo(36)==serial,hi(36)==commands,lo(37)==wait,elapsed<PXIeComparatorTotalUS,
              !a || elapsed>=us[8]+wait-59000,
              (3...384).contains(idle),(4...512).contains(config),
              (4+2*commands...128*(4+2*commands)).contains(ready),
              lo(39)==(a ? 231:168)+idle+config+ready,lo(39)<=8192,
              hi(39)==(a ? 85:78)+serial+2*idle,hi(39)<=1024,
              lo(40)==65535,hi(40)==65535,[0,2].contains(lo(41)),hi(41)==lo(41),
              [0,4].contains(lo(42)),hi(42)==lo(42),lo(43)==1,hi(43)==1,lo(44)==0x7c7f,
              hi(44)==0xd3,lo(45)==1250,hi(45)==10,v[46]==v[47],let stop=Int(exactly:v[46]),
              moved ? cursor(stop) && stop>=raw[8]:stop==0,timing(v,us,source:a,elapsed:elapsed)
        else {throw invalid}
        return Self(card:p.card,registryID:p.registryID,tableSHA256:p.sha256,key:t.key,started:moved,
                    observationUS:us,cursorBytes:raw,stoppedBytes:stop,words:v)
    }

    var published:[String:Int] {
        guard words.count==64 else {return [:]}
        func lo(_ i:Int) -> Int {Int(words[i]&0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(words[i]>>32)}
        let source=card=="A" ? 1:0
        return ["GateReady":1,"GateStage":10,"GateFailure":0,"GateAt":0,"GateObserved":0,
                "GateKey":key,"GateSource":source,"GateMoved":started ? 1:0,
                "GateBefore":lo(8),"GateSelected":lo(9),"GateReleased":lo(10),
                "GatePins":127,"GateEcho":lo(13),"GateDriven":source,"GateDisabled":source,
                "GateClock":0x10df,"GateReads":lo(39),"GateWrites":hi(39),"GateCommands":hi(36),
                "GateSeen":hi(14),"GateSamples":9,"GateChecks":4+source,"GateFinal":1,
                "GateFlags":0x7c7f,"GateRaw":stoppedBytes,"GateElapsed":hi(37),"GateReturned":1]
    }
}

struct JointGate: Codable, Equatable {
    static let command="joint-gate-disconnected",cache="joint-gate-cache"
    let cards:[JointGateReport]
    let key,input,levelMV,lowDAC,highDAC:Int
    let rising,started:Bool
    let waveformBytes:Int
    let phaseVerified:Bool

    static func checked(_ words:[[UInt64]],profiles:[TomicProfile],choice t:FullTriggerChoice) throws -> Self {
        let bad=JointGateReport.invalid
        guard words.count==2,profiles.map(\.card)==["A","B"],
              profiles[0].registryID != profiles[1].registryID else {throw bad}
        let reports=try (0...1).map{try JointGateReport.decode(words[$0],profile:profiles[$0],choice:t)}
        let a=words[0],b=words[1]
        // Cross-check *both* sides of the shared ticket hand-off. In
        // particular B must still be waiting after the unrelated change.
        guard b[48]<=a[49],a[50]<=b[49],b[50]<=a[51],a[52]<=b[51],
              b[52]<=a[53],a[54]<=b[53],b[54]<=a[55],a[56]<=b[55],
              reports[0].started==reports[1].started else {throw bad}
        return Self(cards:reports,key:t.key,input:t.input,levelMV:t.levelMV,
                    lowDAC:Int(a[3]&0xffff_ffff),highDAC:Int(a[3]>>32),rising:t.rising,
                    started:reports[0].started,waveformBytes:0,phaseVerified:false)
    }

    func matches(offered:[[UInt64]],replies:[[UInt64]]) -> Bool {
        guard cards.count==2,offered.count==2,replies.count==2 else {return false}
        for i in 0...1 {
            let raw=cards[i].words
            if raw.count != 64 || replies[i] != Array(raw.prefix(16)) ||
                offered[i] != (0..<PXIeGateSteps).map({raw[48+2*$0]}) {return false}
        }
        return true
    }

    func verified(_ profiles:[TomicProfile],rows:[[String:Int]]) -> Bool {
        guard rows.count==2,let choice=FullTriggerChoice(key:key),
              let proof=try? Self.checked(cards.map(\.words),profiles:profiles,choice:choice),
              proof==self else {return false}
        return rows.indices.allSatisfy { i in
            cards[i].published==rows[i].filter{$0.key.hasPrefix("Gate")}
        }
    }
    static func hasData(_ rows:[[String:Int]]) -> Bool {
        rows.contains{row in row.keys.contains{$0.hasPrefix("Gate")}}
    }
    // Only passive dual streams accept split front ends. The standalone
    // stepped check below is still restricted to its two original presets.
    static func streamTags(_ rows:[[String:Int]],key:Int,positions:DuoPositions = .zero) -> [UInt32]? {
        guard rows.count==2,let k=UInt64(exactly:key),SenseReport.readyForLocal(rows),
              DuoRecording.mayArm(rows,conditioned:true),!hasData(rows),
              !rows.contains(where:{$0.keys.contains(where:{$0.hasPrefix("Comparator")})}) else {return nil}
        var tags=[UInt32]()
        for i in rows.indices {
            guard let preset=RingFront.settings(rows[i]),let field=UInt64(exactly:preset),
                  let version=rows[i]["ProbeVersion"],(213...TomicFrontPreset.current).contains(version) else {return nil}
            let api=UInt64(0x51600000+version-5)
            let marker=PXIeDuoGateTag(i==0 ? 1:0,field,k,api)
            guard let path=positions[i].ringKey(preset:preset,version:version),
                  PXIeDuoGatePositions(UInt64(marker),UInt64(path>>16),api) != 0 else {return nil}
            tags.append(marker)
        }
        return tags
    }

    static func eligible(_ rows:[[String:Int]]) -> Bool {
        rows.count==2 && ComparatorStart.eligible(rows) && rows.allSatisfy{$0["ProbeVersion",default:0]>=212}
    }
    static func validState(_ rows:[[String:Int]]) -> Bool {
        guard rows.count==2 else {return false}
        if !hasData(rows) {return true}
        var base=rows
        for (i,r) in rows.enumerated() {
            let a=i==0,drive=a ? 1:0
            guard [2,3].contains(r["Recheck"] ?? -1),r.keys.filter({$0.hasPrefix("Gate")}).count==27,
                  r["GateReady"]==1,r["GateStage"]==10,r["GateFailure"]==0,r["GateAt"]==0,
                  r["GateObserved"]==0,r["GateSource"]==drive,r["GateDriven"]==drive,r["GateDisabled"]==drive,
                  r["GateChecks"]==4+drive,r["GateSamples"]==9,r["GateClock"]==0x10df,r["GatePins"]==127,
                  r["GateReturned"]==1,r["GateFinal"]==1,r["GateFlags"]==0x7c7f,
                  let echo=r["GateEcho"],echo==0 || (a && echo==0x120),
                  let key=r["GateKey"],FullTriggerChoice(key:key) != nil,key==rows[0]["GateKey"],
                  let before=r["GateBefore"],let active=r["GateSelected"],let after=r["GateReleased"],
                  JointGateReport.status(before,active,source:a,active:true),
                  JointGateReport.status(before,after,source:a,active:false),
                  let moved=r["GateMoved"],[0,1].contains(moved),moved==rows[0]["GateMoved"],
                  r["GateSeen"]==(moved==1 ? 36:4),let raw=r["GateRaw"],moved==1 ? JointGateReport.cursor(raw):raw==0,
                  let elapsed=r["GateElapsed"],elapsed>0,elapsed<PXIeComparatorTotalUS,
                  let cmds=r["GateCommands"],a ? (35...41).contains(cmds):cmds==0,
                  let reads=r["GateReads"],reads>=(a ? 242+2*cmds:179),reads<=8192,
                  let writes=r["GateWrites"],writes>=(a ? 103+2*cmds:84),writes<=1024,writes%2==drive
            else {return false}
            base[i]=r.filter{!$0.key.hasPrefix("Gate")}
            base[i]["Recheck"]=2
        }
        return eligible(base)
    }
}
