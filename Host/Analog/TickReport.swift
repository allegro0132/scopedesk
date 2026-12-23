import Foundation

enum TickReceiver:String,Codable,CaseIterable {
    case frequency="FrequencyOut", tone="TestTone"

    var node:Int { self == .tone ? PXIeReceiverTone : PXIeReceiverFrequency }
    var start:Int { self == .tone ? PXIeToneStart : PXIeTickStart }
    var command:String { self == .tone ? "tone-disconnected" : "tick-disconnected" }
}

/// One-shot internal reference timer. No pin voltage, propagation, ADC scale,
/// physical frequency or reference-edge polarity can be inferred from this test.
struct TickReport:Codable,Equatable {
    static let command=TickReceiver.frequency.command,cache="tick-cache"
    let receiver:TickReceiver?
    var selected:TickReceiver {receiver ?? .frequency}
    static var invalid:ScopeError { ScopeError("Incomplete internal counter routing, timestamp or stop evidence") }
    let card,registryID:String
    let words:[UInt64]
    let records,activeUS:Int
    let quietBytes:[Int]
    let segments:[TimedSegment]
    let spacingTicks:Int?
    let masterUS:Int
    var expired:Bool { records<2 }

    static func decode(_ v:[UInt64],card:String,entry:UInt64,replay:Bool=false) throws -> Self {
        guard ["A","B"].contains(card),entry>0,[16,64].contains(v.count),v[1]==entry else {throw invalid}
        func lo(_ i:Int)->Int { Int(v[i]&0xffff_ffff) }
        func hi(_ i:Int)->Int { Int(v[i]>>32) }
        let tagged=lo(0)>=0x516000c5
        let tone=hi(0)==PXIeToneMarker || hi(0)==PXIeToneExpired
        let expired=hi(0)==PXIeTickExpired || hi(0)==PXIeToneExpired
        let source:TickReceiver=tone ? .tone : .frequency
        let tag=tagged ? (source.node << 24):0
        let polls=lo(8),seen=hi(8),first=lo(9),state=hi(9),records=lo(10)
        let start=lo(7),stop=hi(7),span=stop-start
        let limit=PXIeCrossStride
        let id="0x"+String(entry,radix:16)
        let twoReads=lo(0)>=0x51600070
        let routeOK=twoReads ? (hi(2)==3 && lo(3)==0) :
            ([0x10130,2,0x3c076,0x3c077].contains(hi(2)) && [0,0x6000f].contains(lo(3)))
        guard (0x5160006e...Int(PXIeStampAPI)).contains(lo(0)),
              replay || lo(0)==PXIeStampAPI, !tone || tagged,
              expired || hi(0)==PXIeTickMarker || hi(0)==PXIeToneMarker,
              v.count==(expired ? 16 : 64),lo(2)==2,
              routeOK,
              [2,0x4000,0x3c076,0x3c077].contains(hi(3)),
              start>=lo(6),start<6000,span>=PXIeTickPollUS,
              span<PXIeTickActiveUS+5000,stop<=hi(12),hi(12)<350000,
              (4...96).contains(polls),[3,5].contains(first),seen&32==32,
              seen & ~0x468 == 0,seen&(1<<first) != 0,
              hi(10)>0,hi(10)<=65535,hi(10)&0x100==0,
              (1...2304).contains(lo(13)),(1...1120).contains(hi(13)),
              [0,2].contains(lo(14)),[0,4].contains(hi(14)),
              lo(15)==((twoReads ? 0x20004:4)|tag),hi(15)==1 else {throw invalid}
        for i in 4...6 {
            guard hi(i)>=64,hi(i)<limit,hi(i)%8==0,
                  i==4 || (lo(i)>=lo(i-1)+PXIeTickQuietUS && hi(i)>hi(i-1)) else {throw invalid}
        }
        let quiet=(4...6).map(hi)
        if expired {
            guard span>=PXIeTickActiveUS,records<2,lo(12)==0x7d7f,
                  seen&0x400==0,[3,5,6].contains(state),seen&(1<<state) != 0,
                  lo(11)>=64,lo(11)<limit,lo(11)%8==0,
                  hi(11)==0 || (hi(11)>=lo(11) && hi(11)<limit && hi(11)%8==0) else {throw invalid}
            return Self(receiver:tagged ? source:nil,card:card,registryID:id,words:v,records:records,activeUS:span,
                        quietBytes:quiet,segments:[],spacingTicks:nil,masterUS:0)
        }
        guard span<PXIeTickActiveUS,records==2,state==10,seen&0x400==0x400,
              hi(10)==0xc03,v[11]==0,lo(12)==0x7fff else {throw invalid}
        let e=try DMAEvents(card:card,id:id,link:Array(v[16..<32]),details:Array(v[32..<48]),
                            trace:Array(v[48..<64]),routed:true)
        guard e.verified,e.segments.count==2,e.observedBytes==64,e.statusAtCompletion==0xc03,
              e.originalTiming==hi(14),e.originalEvent==lo(14),
              e.hostWindowUS[1]>e.hostWindowUS[0],
              UInt64(stop)...UInt64(hi(12)) ~= e.hostWindowUS[1]-e.hostWindowUS[0],
              (1..<50000).contains(e.dma.busMasterWindowUS),
              UInt64(e.dma.busMasterWindowUS)<=e.hostWindowUS[1]-e.hostWindowUS[0] else {throw invalid}
        func value(_ n:Int)->Int {Int(v[48+n] & 0x1fff_ffff_ffff_ffff)}
        let post=PXIeCrossPostTicks
        for n in [0,4] {
            let ticks=value(n+1)-value(n)
            guard ticks>=PXIeCrossPreTicks,value(n+3)<=limit/64,value(n+3)>=ticks+post else {throw invalid}
        }
        guard value(4)-value(1)>=post,value(5)-value(0)+post<=stop*200+512,
              value(1)-value(0)>=hi(6)/64 else {throw invalid}
        return Self(receiver:tagged ? source:nil,card:card,registryID:id,words:v,records:records,activeUS:span,
                    quietBytes:quiet,segments:e.segments,spacingTicks:value(5)-value(1),
                    masterUS:Int(e.dma.busMasterWindowUS))
    }

    func verified() -> Bool {
        guard words.count>=2 else {return false}
        return (try? Self.decode(words,card:card,entry:words[1],replay:true))==self
    }
}

extension TickReport {
    var published:[String:Int] {
        guard verified() else {return [:]}
        func lo(_ i:Int)->Int {Int(words[i]&0xffff_ffff)}
        func hi(_ i:Int)->Int {Int(words[i]>>32)}
        var result=[
            "TickReady":1,"TickPhase":expired ? 2:3,"TickStage":9,"TickFailure":0,
            "TickSourceStarted":1,"TickSourceStopped":1,"TickSelected":1,"TickReleased":1,
            "TickBefore":2,"TickActive":hi(2),"TickAfter":hi(3),"TickMux":lo(3),
            "TickChecks":4,"TickQuiet":3,"TickStartUS":lo(7),"TickStopUS":hi(7),
            "TickAt":0,"TickObserved":0,"TickFlags":lo(12),"TickStatus":hi(10),
            "TickState":hi(9),"TickRecords":records,"TickRaw":lo(11),"TickFinal":1,
            "TickReads":lo(13),"TickWrites":hi(13),"TickEventBytes":expired ? 0:64,
            "TickDelta":spacingTicks ?? 0,"TickDMAFault":expired ? 28:0,
            "TickDMAPhase":expired ? 13:0,"TickDMAFlags":expired ? 192:0xeff,
            "TickMasterUS":masterUS,"TickRetained":0
        ]
        if lo(0)>=0x51600070 { result["TickRouteChecks"]=(lo(15)>>16)&0xff }
        if let receiver {result["TickReceiver"]=receiver.node}
        return result
    }

    static func count(_ rows:[[String:Int]]) -> Int? {
        guard rows.count==2 else {return nil}
        var n=0
        for (i,row) in rows.enumerated() where row.keys.contains(where:{$0.hasPrefix("Tick")}) {
            guard n==i,row["TickReady"]==1,row["TickFailure"]==0,row["TickStage"]==9,
                  row["TickRetained"]==0,row["TickFinal"]==1,row["TickChecks"]==4,
                  row["TickSourceStopped"]==1,row["TickReleased"]==1,
                  row["TickRouteChecks"]==2,row["TickBefore"]==2,row["TickActive"]==3,row["TickMux"]==0,
                  let node=row["TickReceiver"],node==rows[0]["TickReceiver"],
                  TickReceiver.allCases.contains(where:{$0.node==node}),
                  row.keys.filter({$0.hasPrefix("Tick")}).count==35 else {return nil}
            n+=1
        }
        if n==0 {return 0}
        guard ready(rows) else {return nil}
        return n
    }

    private static func ready(_ rows:[[String:Int]]) -> Bool {
        guard rows.count==2 else {return false}
        var base=rows
        for i in 0..<2 {
            guard rows[i]["ProbeVersion"]==Int(PXIeStampAPI)-0x51600000+5,
                  [2,3].contains(rows[i]["Recheck",default:-1]),
                  !rows[i].keys.contains(where:{ k in
                      ["Analog","Trim","Sense","Input","Joint","Fast","Edge","Launch"].contains(where:k.hasPrefix)
                  }) else {return false}
            base[i]=rows[i].filter{!$0.key.hasPrefix("Tick")}
            base[i]["Recheck"]=2
        }
        return TomicTrimReport.next(base)=="A"
    }

    static func next(_ rows:[[String:Int]],receiver:TickReceiver = .frequency) -> String? {
        guard let n=count(rows),n<2,n==0 || rows[0]["TickReceiver"]==receiver.node,
              rows.allSatisfy({$0["Recheck"]==2}),ready(rows) else {return nil}
        return n==0 ? "A":"B"
    }
}
