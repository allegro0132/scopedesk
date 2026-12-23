import Foundation

/// An internal PXI_Trig0 start. Neither endpoint performs waveform or
/// timestamp DMA in the independent check. Host times are in microseconds.
struct LaunchReport: Codable, Equatable {
    let card,registryID:String
    let words:[UInt64]
    let waitingUS,progressUS,progressBytes:[Int]
    let stoppedBytes:Int
    let pulseCount:Int

    static var invalid:ScopeError { ScopeError("Dual-board start trigger wait, start or stop records disagree") }
    // The extra status is present only in a no-DMA pair's third page.
    static func validSetup(before:Int,after:Int) -> Bool {
        [0,2,0x4000].contains(before) && (after==before || after==0x4000 || (before==2 && after==0x3c076))
    }
    static func decode(_ v:[UInt64],card:String,entry:UInt64,replay:Bool=false) throws -> Self {
        guard v.count==48,v[32]==v[0],v[33]==v[1] else {throw invalid}
        let obs=try StartProof.inspect(Array(v.prefix(32)),card:card,entry:entry,replay:replay,trial:v[46])
        let begin=v[30],end=v[31],bytes=obs.bytes
        func lo(_ i:Int) -> Int {Int(v[i] & 0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(v[i]>>32)}
        if lo(0)>=0x516000e4 {
            let tag=lo(0)>=0x516000ec ? Int(PXIeLaunchConfirmTag)|hi(24):Int(PXIeLaunchSetupTag)
            guard hi(46)==tag,validSetup(before:lo(24),after:lo(46)) else {throw invalid}
        } else if v[46] != 0 {throw invalid}
        guard lo(34)==0x7c7f,hi(34)<350000,UInt64(hi(34))>=end-begin,
              (1...2048).contains(lo(35)),(1...1024).contains(hi(35)),v[36]==0x0000ffff0000ffff,
              hi(37)==lo(37),[0,4].contains(lo(37)),hi(38)==lo(38),[0,2].contains(lo(38)),
              lo(39)==6250,hi(39)==0xd3,lo(40)==1,hi(40)==1,
              v[41]==v[42],v[41]>=UInt64(bytes[2]),v[41]<UInt64(PXIeRingStride),v[41]%8==0,
              v[43]==0,v[44]==0,lo(45)==15,hi(45)==4,lo(47)==0,hi(47)==10 else {throw invalid}
        return Self(card:card,registryID:"0x"+String(entry,radix:16),words:v,waitingUS:obs.waiting,
                    progressUS:obs.times,progressBytes:bytes,stoppedBytes:Int(v[41]),pulseCount:obs.source ? 1:0)
    }

    func verified() -> Bool {
        words.count==48 && (try? Self.decode(words,card:card,entry:words[1],replay:true))==self
    }
    var published:[String:Int] {
        guard verified() else {return [:]}
        func lo(_ i:Int) -> Int {Int(words[i]&0xffff_ffff)}
        func hi(_ i:Int) -> Int {Int(words[i]>>32)}
        var result=["LaunchReady":1,"LaunchStage":10,"LaunchFailure":0,"LaunchAt":0,"LaunchObserved":0,
                "LaunchSource":pulseCount,"LaunchBefore":lo(24),"LaunchSelected":hi(24),
                "LaunchReleased":lo(25),"LaunchEcho":hi(25),"LaunchDriven":pulseCount,
                "LaunchDisabled":pulseCount,"LaunchPulsed":pulseCount,"LaunchPins":127,"LaunchQuiet":3,
                "LaunchProgress":3,"LaunchGates":hi(29),"LaunchPolls":hi(27),"LaunchSeen":hi(28),
                "LaunchFinal":1,"LaunchFlags":lo(34),"LaunchRaw":stoppedBytes,"LaunchReads":lo(35),
                "LaunchWrites":hi(35),"LaunchElapsed":hi(34)]
        if lo(0)>=0x516000e4 {result["LaunchAfterSetup"]=lo(46)}
        if lo(0)>=0x516000ec {result["LaunchConfirm"]=hi(46)&0xff_ffff}
        return result
    }
}

struct LaunchPair: Codable, Equatable {
    static let command="start-pair-disconnected", cache="start-pair-cache"
    let cards:[LaunchReport]
    let pulseWritesUS,waitAfterBArmUS:Int
    let waveformBytes:Int
    let phaseVerified:Bool

    static func checked(_ pair:[LaunchReport]) throws -> Self {
        guard pair.count==2,pair.map(\.card)==["A","B"],pair.allSatisfy({$0.verified()}),
              pair[0].registryID != pair[1].registryID else {throw LaunchReport.invalid}
        let t=try StartProof.timing(pair[0].words,pair[1].words)
        return Self(cards:pair,pulseWritesUS:t.pulse,waitAfterBArmUS:t.wait,waveformBytes:0,phaseVerified:false)
    }

    func verified() -> Bool { (try? Self.checked(cards))==self }

    static func hasData(_ rows:[[String:Int]]) -> Bool {
        rows.contains{row in row.keys.contains{$0.hasPrefix("Launch")}}
    }
    static func eligible(_ rows:[[String:Int]]) -> Bool {
        !hasData(rows) && TickReport.next(rows)=="A"
    }
    static func validState(_ rows:[[String:Int]]) -> Bool {
        guard rows.count==2 else {return false}
        if !hasData(rows) {return true}
        var base=rows
        for (i,row) in rows.enumerated() {
            let drive=1-i
            let fields=row.filter{$0.key.hasPrefix("Launch")}
            let hasSetup=row["ProbeVersion",default:0]>=233
            let repeated=row["ProbeVersion",default:0]>=241
            let sourceStatus=repeated && drive==1 && row["LaunchBefore"]==2 &&
                row["LaunchAfterSetup"]==0x3c076 && row["LaunchSelected"]==0x2003 &&
                [0x3c076,0x3c077].contains(row["LaunchReleased",default:-1])
            guard fields.count==(repeated ? 27:hasSetup ? 26:25),row["LaunchReady"]==1,row["LaunchStage"]==10,row["LaunchFailure"]==0,
                  row["LaunchAt"]==0,row["LaunchObserved"]==0,row["LaunchSource"]==drive,
                  row["LaunchDriven"]==drive,row["LaunchDisabled"]==drive,row["LaunchPulsed"]==drive,
                  row["LaunchPins"]==127,row["LaunchQuiet"]==3,row["LaunchProgress"]==3,
                  row["LaunchGates"]==(drive==1 ? 5:3),row["LaunchFinal"]==1,row["LaunchFlags"]==0x7c7f,
                  [2,3].contains(row["Recheck",default:0]),
                  let raw=row["LaunchRaw"],raw>=64,raw%8==0,raw<PXIeRingStride,
                  let echo=row["LaunchEcho"],echo==0 || (drive==1 && echo==0x120),
                  let polls=row["LaunchPolls"],(3...Int(PXIeLaunchMaxPolls)).contains(polls),
                  row["LaunchSeen"]==(polls==3 ? 32:40),
                  let reads=row["LaunchReads"],reads>0,reads<=2048,
                  let writes=row["LaunchWrites"],writes>0,writes<=1024,
                  let elapsed=row["LaunchElapsed"],elapsed>0,elapsed<350000,
                  let before=row["LaunchBefore"],[0,2,0x4000].contains(before),
                  hasSetup ? LaunchReport.validSetup(before:before,after:row["LaunchAfterSetup",default:-1]) :
                      row["LaunchAfterSetup"]==nil,
                  let selected=row["LaunchSelected"],
                  repeated ? row["LaunchConfirm"]==selected:row["LaunchConfirm"]==nil,
                  [before,0x3c076,0x3c077,drive==1 ? 0x458100:0x10108].contains(selected) || (before==2 && selected==3) || sourceStatus,
                  let after=row["LaunchReleased"],[before,0x4000,0x3c076,0x3c077].contains(after)
            else {return false}
            base[i]=row.filter{!$0.key.hasPrefix("Launch")}
            base[i]["Recheck"]=2
        }
        return eligible(base)
    }
}

extension LaunchPair {
    func matches(offered:[[UInt64]],replies:[[UInt64]]) -> Bool {
        guard verified(),offered.count==2,replies.count==2 else {return false}
        return (0...1).allSatisfy { i in
            let words=cards[i].words
            return offered[i]==(0..<PXIeLaunchSteps).map{words[2+2*$0]} &&
                replies[i]==Array(words.prefix(16))
        }
    }
}
