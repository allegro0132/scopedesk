import Foundation

/// Separate selectors, cache and attempt marker for each finite acquisition.
enum FinitePass: Int {
    case first = 1, second = 2

    var offset: Int { (rawValue-1)*PXIeShotStride }
    var rearmed: Bool { self == .second }
    var directory: String { rearmed ? "Again/" : "" }

    func canArm(_ boards:[[String:Int]],card:String) -> Bool {
        guard boards.count==2, let here=["A","B"].firstIndex(of:card) else { return false }
        for (i,p) in boards.enumerated() {
            let q=fields(p)
            if rearmed {
                guard FiniteRecord.published(p), DMAEvents.published(p),
                      (1...PXIeRecordSegments).allSatisfy({ DMAWave.published(p,record:$0) })
                else { return false }
            } else if !Self.second.fields(p).isEmpty { return false }
            if q.keys.contains(where: { $0.hasPrefix("Wave") || $0.hasPrefix("SecondWave") }) { return false }
            if i<here {
                guard FiniteRecord.published(q,rearmed:rearmed), DMAEvents.published(q) else { return false }
            } else if q.keys.contains(where: { $0.hasPrefix("Record") || $0.hasPrefix("Events") }) { return false }
        }
        return true
    }

    func fields(_ p:[String:Int]) -> [String:Int] {
        if !rearmed { return p.filter { !$0.key.hasPrefix("Again") } }
        var fields=[String:Int]()
        for (key,value) in p where key.hasPrefix("Again") {
            fields[String(key.dropFirst(5))]=value
        }
        return fields
    }
}

/// The controller count alone says nothing about volts, rate, channel
/// order or the quality of samples in DRAM. Waveform DMA is a later step.
struct FiniteRecord: Encodable {
    let card: String
    let registryID: String
    let verified: Bool
    let waveformDMAVerified = false
    let triggerMetadataVerified = false
    let recordLengthVerified = false
    let counterBaseline: [UInt64]
    let rearmed: Bool
    let calibrated = false
    let source = ["ADC internal test pattern","ADC normal"][PXIeRecordNormalADC]
    let requestedRecords = PXIeRecordSegments
    let requestedSamples = PXIeRecordPoints
    let pretrigger = 1024
    let recordStrideBytes = PXIeRecordStride
    let divisor = PXIeRecordDivisor
    let timingFactor = PXIeRecordTimeFactor
    let error: String
    let stage: String
    let flags: Int
    let pciRestored: Bool
    let registerReads: Int
    let registerWrites: Int
    let elapsedUS: Int
    let ioStatus: String
    let fault: [String]
    let states: [Int]
    let statePolls: Int
    let stateMask: String
    let byteCounts: [UInt64]
    let recordCounts: [UInt64]
    let status: String
    let ratio: String
    let memoryState: [String]
    let stoppedMasks: [Int]
    let streams: [String]
    let control: [String]
    let route: [String]
    let adc: String
    let clock: String
    let idlePolls: Int
    let biasChannel: Int?
    let biasApplied: Bool
    let biasMidpointCommanded: Bool
    let serialPolls: Int
    let configPolls: Int
    let softwareSources: Int
    let triggerMask: Int
    let triggerPulses: Int
    let softwareReference = PXIeRecordWaitReference==1
    let referencePulseCount: Int
    let referenceRouteCommands: Int
    struct Observation: Encodable {
        let record, beforeUS, afterUS, rawBytes, completedRecords: Int
    }
    let writeProgress: [Observation]
    let progressVerified: Bool
    private static func observations(_ block:[UInt64]) throws -> ([Observation],Bool) {
        let invalid=ScopeError("Invalid capture progress report format")
        guard block.count==PXIeRecordScalars, block[0]<=UInt64(PXIeProgressCount),
              block[1]<=1, block.dropFirst(2+Int(block[0])*2).allSatisfy({$0==0}) else { throw invalid }
        var values=[Observation]()
        var valid=Int(block[0])==PXIeProgressCount
        for i in 0..<Int(block[0]) {
            let slot=i/PXIeProgressPerSlot
            let time=block[2+i*2], counters=block[3+i*2]
            let p=Observation(record:slot+1, beforeUS:Int(time&0xffff_ffff), afterUS:Int(time>>32),
                              rawBytes:Int(counters&0xffff_ffff),completedRecords:Int(counters>>32))
            valid = valid && p.completedRecords==slot && (64...PXIeRecordStride).contains(p.rawBytes) &&
                p.beforeUS<=p.afterUS && p.afterUS<12000
            if let previous=values.last {
                valid = valid && p.beforeUS>=previous.afterUS
                if previous.record==p.record {
                    valid = valid && p.rawBytes>previous.rawBytes && p.beforeUS-previous.afterUS>=(slot==0 ? 200 : 400)
                }
            }
            values.append(p)
        }
        guard (block[1]==1)==valid else { throw invalid }
        return (values,valid)
    }
    let transitions: [[Int]]

    static func published(_ p: [String:Int], rearmed:Bool=false) -> Bool {
        guard let n = p["RecordPolls"], (1...128).contains(n), p["RecordSources"]==4,
              let mask=p["RecordPulses"], (0...(PXIeRecordWaitReference==1 ? 15 : 7)).contains(mask), mask&8==0 || mask&4 != 0,
              let snapshots=p["RecordProgressCount"],snapshots==(PXIeRecordWaitReference==1 ? PXIeProgressCount : 0),
              let idle=p["RecordIdlePolls"], (3...384).contains(idle) else { return false }
        guard let r=p["RecordBytes"], r==p["RecordAfterBytes"], let status=p["RecordStatus"],
              status&256==0, r==4160 || (r==0 && p["RecordState"]==10 && status==0xc03)
        else { return false }
        return p["RecordReady"]==1 && p["RecordFailure"]==0 && p["RecordFlags"]==32767 &&
            p["RecordRestored"]==1 && [1,10].contains(p["RecordState"] ?? 0) && p["RecordIdle"]==1 &&
            (100...2304).contains(p["RecordReads"] ?? 0) && p["RecordWrites"]==49+snapshots+PXIeRecordRouteWrites+PXIeRecordBiasWrites+2*(n+mask.nonzeroBitCount+idle-3) &&
            p["RecordStopped"]==65535 && p["RecordInitialBytes"]==0 && (p["RecordInitialCount"]==0 || rearmed && p["RecordInitialCount"]==PXIeRecordSegments) &&
            p["RecordCount"]==PXIeRecordSegments && p["RecordAfterCount"]==PXIeRecordSegments
    }

    init(card: String, id: String, meta v: [UInt64], trace t: [UInt64], progress: [UInt64] = Array(repeating:0,count:PXIeRecordScalars), rearmed:Bool=false) throws {
        self.rearmed=rearmed
        (writeProgress,progressVerified)=try Self.observations(progress)
        let errors = ["none","context","command","decode","identity","unsafe","offline","timeout","read","budget",
                      "mode","serial","idle","memory","layout","decimation","state","count","status","cleanup","restore"]
        let stages = ["start","snapshot","prepare","input","timing","memory","arm","observe","stop","cleanup","final"]
        func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded:v[i])) }
        func hi(_ i: Int) -> Int { Int(v[i]>>32) }
        func a(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded:t[i])) }
        func b(_ i: Int) -> Int { Int(t[i]>>32) }
        func hex(_ i: Int) -> String { String(format:"0x%08X",UInt32(i)) }
        guard v.count==PXIeRecordScalars, t.count==v.count, errors.indices.contains(lo(0)),
              stages.indices.contains(hi(0)), lo(1)<32768, hi(1)<=1, lo(2)<=2304, hi(2)<=1120, lo(7)<=128,
              a(6)==2048, b(6)==PXIeRecordStride, a(7)==PXIeRecordDivisor, b(7)==4160, a(8)&255<=4, a(8)>>8<=255, b(8)<=(PXIeRecordWaitReference==1 ? 15 : 7), a(9)<=8, b(9)==b(8).nonzeroBitCount
        else { throw ScopeError("Onboard record report length, count or version mismatch") }
        self.card=card
        registryID=id
        error=errors[lo(0)]
        stage=stages[hi(0)]
        flags=lo(1)
        pciRestored=flags & 16384 != 0
        registerReads=lo(2)
        registerWrites=hi(2)
        elapsedUS=lo(3)
        ioStatus=hex(hi(3))
        fault=[lo(4),hi(4)].map(hex)
        states=[lo(5),hi(5),lo(6),hi(6)]
        statePolls=lo(7)
        stateMask=hex(hi(7))
        byteCounts=[v[8],v[10]]
        recordCounts=[v[9],v[11]]
        status=hex(lo(12))
        ratio=hex(hi(12))
        memoryState=[lo(13),hi(13),b(2)].map(hex)
        stoppedMasks=[lo(14),hi(14)]
        streams=[lo(15),hi(15)].map(hex)
        control=[a(0),b(0)].map(hex)
        route=[a(1),b(1),a(2)].map(hex)
        adc=hex(a(3))
        clock=hex(b(3))
        idlePolls=a(4)
        serialPolls=b(4)
        configPolls=a(5)
        softwareSources=a(8)&255
        let proof=(a(8)>>8)&15
        referenceRouteCommands=a(8)>>12
        let lane=proof&3
        biasChannel=lane>0 ? lane-1 : nil
        biasApplied=proof&4 != 0
        biasMidpointCommanded=proof&8 != 0
        triggerMask=b(8)
        referencePulseCount=(b(8)&12).nonzeroBitCount
        triggerPulses=b(9)
        var history = [[Int]]()
        counterBaseline=Array(t[14...15])
        for j in 0..<8 {
            let x = j.isMultiple(of:2) ? a(10+j/2) : b(10+j/2)
            let index=x>>8, state=x&255
            if j<a(9) {
                guard index>(history.last?.first ?? 0), index<=statePolls, (1...16).contains(state),
                      history.last?.last != state, hi(7)&(1<<state) != 0
                else { throw ScopeError("Invalid onboard recording state sequence") }
                history.append([index,state])
            } else if x != 0 { throw ScopeError("Extra data in the state sequence") }
        }
        transitions=history
        let repeatOK=triggerMask&8==0 || (triggerMask&4 != 0 && history.filter({$0[1]==5}).count==2)
        let orderOK = repeatOK && softwareSources==4 && history.first==[1,hi(5)] &&
            history.last==[statePolls,lo(6)] && (triggerMask&1==0 || hi(7)&4 != 0) &&
            (triggerMask&2==0 || hi(7)&16 != 0) && (triggerMask&4==0 || hi(7)&32 != 0)
        let commands = [0,4].contains(a(0)) && a(0)==b(0) && [0,2].contains(a(1)) && b(1)==16 && a(2)==a(1)
        let observed = lo(5)==1 && (1...16).contains(hi(5)) && [1,10].contains(lo(6)) && hi(6)==1 &&
            hi(7) & ~0x1fffe == 0 && hi(7) & (1<<hi(5)) != 0 && hi(7) & (1<<lo(6)) != 0 &&
            hi(7).nonzeroBitCount <= statePolls && (statePolls==1 ? hi(5)==lo(6) : ![1,10].contains(hi(5)))
        let slot = byteCounts==[4160,4160] || (byteCounts==[0,0] && lo(6)==10 && lo(12)==0xc03)
        let counters = (counterBaseline==[0,0] || rearmed && counterBaseline==[0,UInt64(PXIeRecordSegments)]) && slot && recordCounts==[UInt64(PXIeRecordSegments),UInt64(PXIeRecordSegments)] &&
            lo(12)&256==0 && hi(12)==divisor
        let healthy = lo(13)==0xd3 && hi(13)&1==0 && b(2)==0xd3 && a(3)==0x8e0 && b(3)==0x80000440 &&
            stoppedMasks==[65535,65535] && (lo(15)==0x40402 || rearmed && lo(15)==0x402) && hi(15) & ~0x40000 == 0x402 && b(5)&3==2
        let io = referenceRouteCommands==(PXIeRecordWaitReference==1 ? 15 : 0) && idlePolls>=3 && serialPolls>=4+PXIeRecordBiasMinReads && proof==PXIeRecordBiasProof && configPolls>=4 &&
            registerReads==88+4*writeProgress.count+statePolls+idlePolls+serialPolls+configPolls && registerWrites==49+writeProgress.count+PXIeRecordRouteWrites+PXIeRecordBiasWrites+2*(statePolls+triggerPulses+idlePolls-3)
        verified = lo(0)==0 && hi(0)==10 && flags==32767 && hi(1)==1 && hi(3)==0 && v[4]==0 &&
            elapsedUS>=1000+PXIeRecordBiasWait && orderOK && commands && observed && counters && healthy && io
    }
}
