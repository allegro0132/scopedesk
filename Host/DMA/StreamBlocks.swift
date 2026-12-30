import Foundation

/// OSData pages are local to one validated connection and one device.
/// Expose the same 16-word pieces as the scalar protocol to the decoder.
struct StreamCache {
    private var cachedKey = -1
    private var words = [UInt64]()
    private(set) var pagesRead = 0

    mutating func fetch(_ selector:Int, scalar:(Int)throws->[UInt64],
                        page:(Int,Int)throws->[UInt64]) throws -> [UInt64] {
        guard selector>=PXIeStreamFirst else { return try scalar(selector) }
        let block=(selector-PXIeStreamFirst)/PXIeStreamSelectorStride
        let method=(selector-PXIeStreamFirst)%PXIeStreamSelectorStride
        guard block<PXIeStreamBlocks else { throw ScopeError("Cached window index out of range") }
        guard (PXIeWaveFirst...PXIeStreamLast).contains(method) else {
            return try scalar(selector)
        }
        let offset=(method-PXIeWaveFirst)*PXIeWaveScalars*8
        let index=offset/PXIeStreamPageBytes
        let local=(offset%PXIeStreamPageBytes)/8
        let bytes=min(PXIeStreamPageBytes,PXIeStreamWindowBytes-index*PXIeStreamPageBytes)
        let key=PXIeStreamFirst+block*PXIeStreamSelectorStride+PXIeStreamPageFirst+index
        if cachedKey != key {
            let next=try page(key,bytes)
            guard next.count*8==bytes else { throw ScopeError("Cached page byte count mismatch") }
            words=next
            cachedKey=key
            pagesRead+=1
        }
        guard local+PXIeWaveScalars<=words.count else { throw ScopeError("Invalid cached page boundary") }
        return Array(words[local..<(local+PXIeWaveScalars)])
    }
}

/// Independently mapped read windows in one pending record. A successful
/// run is still bounded by its one slot. Raw data has no calibrated time axis.
struct StreamBlocks: Encodable {
    struct Point: Encodable, Equatable {
        let beforeUS, afterUS, rawBytes, completedRecords, state, status: Int

        init(_ v:[UInt64],_ i:Int) {
            beforeUS=low(v[i]); afterUS=high(v[i])
            rawBytes=low(v[i+1]); completedRecords=high(v[i+1])
            state=low(v[i+2]); status=high(v[i+2])
        }

        var valid:Bool { fits(ring:false) }
        func fits(ring:Bool,periodNS:Int=1000,flowLimit:Int=0) -> Bool {
            let circular=flowLimit != 0,extended=flowLimit==PXIeLongFlowLimit
            let turn=PXIeTurnForLimit(UInt32(exactly:flowLimit) ?? 0)
            guard !circular || (turn != 0 && ring && periodNS==PXIeRingPeriodNS(turn)) ||
                  (ring && (extended || flowLimit==PXIeFlowLimit) &&
                (periodNS==1000 || (extended && periodNS==5000))) else {return false}
            guard periodNS==1000 || PXIeLargeMethod(turn) != 0 || (ring && [40,64,80,100,400,600,2000,4000,5000,10000].contains(periodNS)) else {return false}
            let extent=turn != 0 ? Int(PXIeTurnCursorLimit(UInt32(flowLimit))) : extended ? PXIeLongFlowCursorLimit : circular ? PXIeFlowCursorLimit : ring ? PXIeRingStride : PXIeStreamStride
            let limit=turn != 0 ? Int(PXIeTurnDeadline(UInt32(flowLimit))) : circular ? Int(PXIeFlowDeadline(UInt32(flowLimit),UInt32(periodNS*5/4))) : ring ? (PXIeRingDeadlineUS/1000)*periodNS : PXIeStreamDeadlineUS
            return state==5 && status&256==0 && completedRecords==0 &&
                (64..<(extent-PXIeStreamGuard)).contains(rawBytes) &&
                beforeUS<=afterUS && afterUS<limit
        }

        func later(than other:Self) -> Bool {
            valid && other.valid && other.afterUS<=beforeUS && other.rawBytes<rawBytes
        }
    }
    struct Window: Encodable {
        let index, beginUS, endUS:Int
        let before, after:Point
        let wave:DMAWave
    }
    struct Preview:Codable {
        let receivedUS:[UInt64]
        let availableAtReceipt:[Int]
        let initialBatch,beforeLastWindow,checkedBytes:Int
        var valid:Bool {
            receivedUS.count==PXIeStreamBlocks &&
                zip(receivedUS,receivedUS.dropFirst()).allSatisfy({$0<=$1}) &&
                (receivedUS.last ?? UInt64.max)<4_000_000 &&
                availableAtReceipt.count==PXIeStreamBlocks &&
                availableAtReceipt.enumerated().allSatisfy({ $0.offset<$0.element && $0.element<=PXIeStreamBlocks }) &&
                zip(availableAtReceipt,availableAtReceipt.dropFirst()).allSatisfy({$0<=$1}) &&
                beforeLastWindow==availableAtReceipt.filter({$0<PXIeStreamBlocks}).count &&
                initialBatch==(beforeLastWindow==0 ? 0:availableAtReceipt[0]) &&
                checkedBytes==PXIeStreamBlocks*PXIeStreamWindowBytes
        }
    }
    var preview:Preview?
    struct Diagnostics:Encodable {
        let progress, link, details:[UInt64]
    }
    let card,registryID:String
    let verified,driverVerified,normalADC:Bool
    let entered,completed,matched,divisor,stoppedPosition,stablePosition:Int
    let registerReads,registerWrites,elapsedUS,retainedBytes:Int
    let startupPolls,cursorPolls,priorFiniteRounds:Int
    let summary,control,trace:[UInt64]
    let fresh:Point
    private(set) var windows:[Window]
    private(set) var sha256:String?
    private(set) var tailSHA256:String?
    private(set) var groups:Int?
    private(set) var overlapBytes:Int?
    func metadata(windows:[Window],sha256:String,tailSHA256:String) -> Self {
        var copy=self
        copy.windows=windows
        copy.sha256=sha256
        copy.tailSHA256=tailSHA256
        copy.groups=retainedBytes/8
        copy.overlapBytes=PXIeStreamOverlap
        return copy
    }
    let rejected:[Diagnostics]
    let biasChannel:Int?
    let biasMidpointCommanded:Bool
    let synchronized=false, calibrated=false, timebaseVerified=false

    private static func low(_ n:UInt64) -> Int { Int(UInt32(truncatingIfNeeded:n)) }
    private static func high(_ n:UInt64) -> Int { Int(n>>32) }
    private static func pair(_ n:UInt64) -> [Int] { [low(n),high(n)] }

    static func priorRounds(_ p:[String:Int]) -> Int? {
        var completed=0
        for pass in [FinitePass.first,.second] {
            let q=pass.fields(p)
            let hasRecord=q.keys.contains { k in
                k.hasPrefix("Record") || k.hasPrefix("Events") || k.hasPrefix("Wave") || k.hasPrefix("SecondWave")
            }
            if !hasRecord && (!pass.rearmed || q.isEmpty) { continue }
            guard completed==pass.rawValue-1, FiniteRecord.published(q,rearmed:pass.rearmed),
                  q["RecordAfterBytes"]==0, DMAEvents.published(q),
                  (1...PXIeRecordSegments).allSatisfy({ DMAWave.published(q,record:$0) })
            else { return nil }
            completed+=1
        }
        return completed
    }

    static func published(_ p:[String:Int]) -> Bool {
        guard p["RingLimit"]==nil,let prior=priorRounds(p) else { return false }
        let expected=["Prior":prior,"Ready":1,"Failure":0,"Flags":0x7c7f,"Entered":PXIeStreamBlocks,
                      "Completed":PXIeStreamBlocks,"Matches":PXIeStreamBlocks-1,"Divisor":PXIeStreamDivisor,
                      "Idle":1,"Stopped":65535,"Retained":0,"Restored":1,"Bias":PXIeStreamBiasProof]
        guard expected.allSatisfy({ p["Stream"+$0.key]==$0.value }),
              let stable=p["StreamStable"], stable>=64+PXIeStreamBlocks*PXIeStreamBlockBytes+PXIeStreamOverlap+PXIeStreamGuard,
              stable<PXIeStreamStride else { return false }
        return true
    }

    static func canStart(_ boards:[[String:Int]],card:String) -> Bool {
        guard boards.count==2,let pos=["A","B"].firstIndex(of:card) else { return false }
        guard let prior=priorRounds(boards[0]), priorRounds(boards[1])==prior else { return false }
        for (i,p) in boards.enumerated() {
            let busy=["Repeat","Preview","Response","Listen","Cross"]
            if p.keys.contains(where:{ k in p.hasLiveActivity(k) || busy.contains(where:{ k.hasPrefix($0) }) }) { return false }
            if i<pos {
                guard published(p) else { return false }
            } else if p.keys.contains(where:{$0.hasPrefix("Stream")}) { return false }
        }
        return true
    }

    static func adjacent(_ a:[UInt16],_ b:[UInt16]) -> Bool {
        let n=PXIeStreamOverlap/2
        return a.count==PXIeStreamWindowBytes/2 && b.count==a.count &&
               a.suffix(n).elementsEqual(b.prefix(n))
    }

    init(card:String,id:String,summary s:[UInt64],read:(Int)throws->[UInt64]) throws {
        let lo=Self.low,hi=Self.high,pair=Self.pair
        func values(_ selector:Int) throws -> [UInt64] {
            let v=try read(selector)
            guard v.count==16 else { throw ScopeError("Incomplete stream read state") }
            return v
        }
        let n=PXIeStreamBlocks
        guard s.count==16, ["A","B"].contains(card),lo(s[0])<=n,hi(s[0])<=lo(s[0]),lo(s[1])<n,hi(s[1])<=1,
              pair(s[3])==[PXIeStreamDivisor,PXIeStreamNormalADC],pair(s[4])==[PXIeStreamBlockBytes,PXIeStreamOverlap],
              pair(s[5])==[PXIeStreamStride,PXIeStreamDeadlineUS],lo(s[9])<=PXIeStreamStartupPolls,hi(s[9])<=n+1,s[10]<=UInt64(PXIeShotCount),s[11...].allSatisfy({ $0==0 })
        else { throw ScopeError("Stream buffer configuration or count mismatch") }
        let v=try values(PXIeStreamMeta), t=try values(PXIeStreamTrace)
        self.card=card
        registryID=id
        summary=s; control=v; trace=t
        startupPolls=lo(s[9]); cursorPolls=hi(s[9]); priorFiniteRounds=lo(s[10])
        driverVerified=hi(s[1])==1
        entered=lo(s[0]); completed=hi(s[0]); matched=lo(s[1])
        stoppedPosition=lo(s[2]); stablePosition=hi(s[2])
        divisor=lo(s[3]); normalADC=hi(s[3])==1
        let bias=(lo(t[8])>>8)&15
        biasChannel=bias&3==0 ? nil : (bias&3)-1
        biasMidpointCommanded=bias&12==12
        registerReads=lo(v[2]); registerWrites=hi(v[2]); elapsedUS=lo(v[3])
        fresh=Point(s,6)
        var rejected=[Diagnostics](), blocks=[Window]()
        var ok=fresh.valid && fresh.rawBytes<64+PXIeStreamWindowBytes+PXIeStreamGuard
        var previous=fresh
        for i in 0..<entered {
            let base=PXIeStreamFirst+i*PXIeStreamSelectorStride
            let p=try values(base+PXIeStreamProgress)
            let l=try values(base+PXIeWaveQuery), d=try values(base+PXIeWaveDetails)
            if !driverVerified {
                rejected.append(Diagnostics(progress:p,link:l,details:d))
                continue
            }
            let wave=try DMAWave(card:card,id:id,link:l,details:d,normal:normalADC,stream:true) { try values(base+$0) }
            let b=Point(p,2), a=Point(p,5), start=lo(p[1]), end=hi(p[1])
            let offset=i*PXIeStreamBlockBytes
            ok = ok && pair(p[0])==[i,offset] && p[8...].allSatisfy({ $0==0 }) &&
                (i==0 ? b.later(than:previous) : b==previous) && a.later(than:b) &&
                b.rawBytes>=64+offset+PXIeStreamWindowBytes+PXIeStreamGuard && b.afterUS<=start && start<end &&
                end<=a.beforeUS && wave.record==1 && wave.slotOffsetBytes==offset &&
                wave.payloadQualified && ["0x00000013","0x00000093","0x000000D3"].contains(wave.firstSeekState) &&
                ["0x00000013","0x00000093","0x000000D3"].contains(wave.memoryState[0])
            if let prior=blocks.last {
                ok = ok && Self.adjacent(prior.wave.rawWords16,wave.rawWords16)
            }
            previous=a
            blocks.append(Window(index:i,beginUS:start,endUS:end,before:b,after:a,wave:wave))
        }
        self.rejected=rejected
        windows=blocks
        verified=ok && driverVerified && completed==n && matched==n-1 && blocks.count==n &&
            Self.controller(s,v,t,count:n,firstBytes:blocks.first?.before.rawBytes ?? 0,last:previous,ring:false)
        retainedBytes=verified ? n*PXIeStreamBlockBytes : 0
    }

    static func pairedClockTrace(_ t:[UInt64],divisor:Int=500) -> Bool {
        [15,20,25,30,40,50,80,100,125,500,2500,5000,12500].contains(divisor) &&
            t.count == 16 && pair(t[11]) == [31,0x02000000 | divisor] &&
            pair(t[12]) == [0xe801e848,0x6801e848] &&
            pair(t[13]) == [0x32000000 | divisor,0x0a000000 | divisor]
    }

    // Shared final-state and exact register accounting for both transports.
    static func controller(_ s:[UInt64],_ v:[UInt64],_ t:[UInt64],count n:Int,
                           firstBytes:Int,last previous:Point,ring:Bool,periodNS:Int=1000,flowLimit:Int=0,frontClock:Bool=false,doubleWindow:Bool=false,bulkWindow:Bool=false,
                           startTag:Int=0,startVersion:Int=0,startPolls:Int=0,gateChecks:Int=0,stepTrace:[UInt64]=[]) -> Bool {
        let extended=flowLimit==PXIeLongFlowLimit,circular=flowLimit != 0
        guard s.count==16,v.count==16,t.count==16,
              previous.fits(ring:ring,periodNS:periodNS,flowLimit:flowLimit),
              (1...(circular ? flowLimit:PXIeRingMaxCount)).contains(n), firstBytes>0 else {return false}
        let lo=Self.low,hi=Self.high,pair=Self.pair
        let extent=ring ? PXIeRingStride : PXIeStreamStride
        let turn=PXIeTurnForLimit(UInt32(exactly:flowLimit) ?? 0) != 0
        let maxReads=turn ? PXIeRingMaxReads:extended ? PXIeLongFlowMaxReads:circular ? PXIeFlowMaxReads:ring ? PXIeRingMaxReads : PXIeStreamMaxReads
        let maxWrites=turn ? PXIeRingMaxWrites:extended ? PXIeLongFlowMaxWrites:circular ? PXIeFlowMaxWrites:ring ? PXIeRingMaxWrites : PXIeStreamMaxWrites
        let startupPolls=lo(s[9]),cursorPolls=hi(s[9]),priorFiniteRounds=lo(s[10])
        let stoppedPosition=lo(s[2]),stablePosition=hi(s[2]),divisor=lo(s[3])
        let registerReads=lo(v[2]),registerWrites=hi(v[2]),elapsedUS=lo(v[3])
        let polls=lo(v[7]), idle=lo(t[4]), serial=hi(t[4]), config=lo(t[5])
        let startupOK=startupPolls>0 && cursorPolls==n+1 && polls==startupPolls+cursorPolls &&
            pair(t[10])==(startupPolls==1 ? [0x105,0] : [0x103,startupPolls*256+5]) &&
            lo(t[9])==(startupPolls==1 ? 1 : 2)
        let clockSelector=ring ? PXIeClockSelectorForLimit(UInt32(truncatingIfNeeded:s[11])):0
        let bulk=PXIeBulkForLimit(UInt32(truncatingIfNeeded:s[11]))
        let large=PXIeLargeMethod(bulk)
        let block=Int(PXIeSweepBlock(large))
        guard doubleWindow==(ring && lo(s[11])==PXIeDoubleCount),
              bulkWindow==(ring && bulk != 0),bulkWindow==(periodNS<400) else {return false}
        if bulkWindow {
            guard startVersion>=(bulk==PXIeRingEight667 ? 289:large==PXIeSweep8M ? 287:large != 0 ? 285:turn ? 283:281),frontClock,periodNS==PXIeRingPeriodNS(bulk),
                  turn==(PXIeTurnMethod(bulk) != 0),turn ? flowLimit==lo(s[11]):!circular,
                  divisor==PXIeRingDivisor(bulk),n<=lo(s[11]),lo(s[4])==block else {return false}
        }
        if doubleWindow {
            guard startVersion>=268,frontClock,periodNS==400,divisor==500,n<=PXIeDoubleCount,
                  s[10]==0x400,lo(s[4])==PXIeDoubleBlockBytes else {return false}
        }
        if frontClock {
            guard ring,!circular || turn,clockSelector==0,stepTrace.isEmpty,startTag==0,
                  ((lo(s[10])>>8)&255)==PXIeRingAfterFront,
                  let d=UInt32(exactly:divisor),let requested=UInt32(exactly:lo(s[11])),
                  PXIeFrontClockShape(d,requested) != 0,periodNS==divisor*4/5 else {return false}
        }
        let clockPair=clockSelector != 0 || frontClock
        let readback=clockPair ? divisor|0x02000000:divisor
        let clockTraceOK:Bool
        if !stepTrace.isEmpty {
            guard stepTrace.count==3,ring,!circular,!clockPair,startTag==0,
                  periodNS==(PXIeRingFastWaitTag(stepTrace[0]&0xffffffff) != 0 ? 5000:10000),
                  startupPolls==1,lo(s[11])==PXIeRingFourCount,
                  PXIeRingStepChoice(stepTrace[0]&0xffffffff) != 0 || PXIeRingWaitChoice(stepTrace[0]&0xffffffff) != 0 else {return false}
            clockTraceOK=t[11...13].elementsEqual(stepTrace)
        } else if frontClock {
            clockTraceOK=pairedClockTrace(t,divisor:divisor)
        } else if clockPair {
            clockTraceOK=Int(PXIeRingPeriodNS(clockSelector))==periodNS &&
                Int(PXIeRingDivisor(clockSelector))==divisor && pairedClockTrace(t,divisor:divisor)
        } else {
            clockTraceOK=t[11...13].allSatisfy {$0==0}
        }
        let extraTraceOK = !ring || (hi(t[5])&3==2 && clockTraceOK)
        guard let full=UInt64(exactly:startTag) else {return false}
        let gated=PXIeDuoGateChoice(full) != 0
        let source=gated && PXIeDuoSource(UInt32(truncatingIfNeeded:full)) != 0
        guard source ? (1...PXIeRingGatePolls).contains(gateChecks):gateChecks==0 else {return false}
        let started=startTag != 0
        if started {
            guard ring,!clockPair,periodNS==5000,PXIeDuoStartLimit(UInt32(lo(s[11]))) != 0,
                  circular==(lo(s[11])==PXIeLongFlowLimit),startupPolls==1,
                  gated || startTag==PXIeLaunchSource || startTag==PXIeLaunchListener,
                  (3...Int(PXIeLaunchMaxPolls)).contains(startPolls) else {return false}
        } else if startPolls != 0 {return false}
        let gateReads=source ? 67+gateChecks+5*(gateChecks-1):63
        let gateWrites=source ? 25+2*gateChecks+gateChecks-1:19
        let pulseReads=(startTag==PXIeLaunchSource ? 64:57)+(startVersion>=278 ? 2:startVersion>=236 ? 1:0)
        let localReads=startVersion>=238 && !stepTrace.isEmpty ? 1:0
        let moreReads=started ? (gated ? gateReads:pulseReads)+startPolls:localReads
        let moreWrites=started ? (gated ? gateWrites:startTag==PXIeLaunchSource ? 25:16)+2*startPolls:0
        let expectedReads=92+5*(n+1)+polls+idle+serial+config+moreReads
        let counts=extraTraceOK && startupOK && registerReads==expectedReads &&
            registerWrites==48+n+1+moreWrites+PXIeStreamBiasWrites+2*(polls+idle)+(clockPair ? 2:0) && (n+2...(n+1+PXIeStreamStartupPolls)).contains(polls) &&
            registerReads<=maxReads && registerWrites<=maxWrites &&
            (3...384).contains(idle) && serial>=4+PXIeStreamBiasMinReads && config>=4 && elapsedUS>=previous.afterUS
        let clean=lo(t[0])==hi(t[0]) && [0,4].contains(lo(t[0])) && [0,2].contains(lo(t[1])) &&
            lo(t[1])==lo(t[2]) && hi(t[1])==16 && [0x13,0xd3].contains(hi(t[2])) &&
            pair(t[3])==[0x8e0,0x80000440] && pair(v[13])==[0xd3,0] && pair(v[14])==[65535,65535] &&
            pair(v[15]).allSatisfy { $0 & ~0x40000 == 0x402 }
        let baseline:Bool
        if ring {
            let source=(lo(s[10])&0xffff)>>PXIeRingSourceShift
            let tag=lo(s[10])>>16
            guard (0...PXIeRingAfterFront).contains(source),
                  tag==0 || (source==PXIeRingAfterFront && pxieTomicStreamTagValid(UInt64(tag),UInt64(PXIeStampAPI)) != 0)
            else {return false}
            let first=lo(s[10])&0xff==0
            let afterFinite=first && (1...PXIeRingAfterDepth).contains(source)
            baseline=(t[15]==0 || (afterFinite && t[15]==UInt64(PXIeRecordSegments))) &&
                (t[14]==0 || (!first && t[14]==UInt64(hi(s[10]))))
        } else {
            baseline=t[14]==0 && (t[15]==0 || priorFiniteRounds>0 && t[15]==UInt64(PXIeRecordSegments))
        }
        let timing=lo(v[5])==1 && [3,5].contains(hi(v[5])) && pair(v[6])==[5,1] &&
            [32,40].contains(hi(v[7])) && pair(v[12])==[previous.status,readback] &&
            pair(t[6])==[PXIeRecordPoints,extent] && pair(t[7])==[divisor,bulkWindow ? block:doubleWindow ? PXIeDoubleBlockBytes:PXIeStreamBlockBytes] &&
            t[8]==UInt64(0xf004 | (PXIeStreamBiasProof<<8)) && hi(t[9])==0 && baseline
        let ceiling=turn ? Int(PXIeTurnCursorLimit(UInt32(flowLimit))) : extended ? PXIeLongFlowCursorLimit:circular ? PXIeFlowCursorLimit:extent
        let final=stoppedPosition==stablePosition && stablePosition>=previous.rawBytes && stablePosition<ceiling &&
            (!turn || (PXIeSweepComplete(UInt32(n),large) != 0 && PXIeTurnWithin(UInt32(n-1),UInt32(stablePosition),UInt32(flowLimit)) != 0)) &&
            v[8]==UInt64(firstBytes) && v[9]==0 && v[10]==UInt64(previous.rawBytes) && v[11]==0
        return counts &&
            clean && timing && final && pair(v[0])==[0,10] && pair(v[1])==[0x7c7f,1] && hi(v[3])==0 && v[4]==0
    }

    func data() throws -> Data {
        guard verified else { throw ScopeError("Stream capture failed verification") }
        var result=Data(capacity:retainedBytes)
        for b in windows { result.append(try b.wave.data().prefix(PXIeStreamBlockBytes)) }
        return result
    }
}
