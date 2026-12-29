import Foundation

/// A single card's comparator, rearmed only after the previous STOP. A
/// diagnostic is a separate, signed CLI operation. The panel never steps a DAC.
struct LiveRefSettings: Equatable, Sendable {
    let id:FleetBinding
    let input:Int
    let rising:Bool
    let steps:Int
    let points:Int
    var diagnostic=false
    var hold=false
    static let sizes=[4096,16384,65536]
    var deadline:InputDeadline {diagnostic ? .standard:.long}
    var levelMV:Double {Double(steps)*2.5}
    var choice:SenseChoice? {
        guard id.valid,Self.sizes.contains(points),!diagnostic || (!hold && steps==(rising ? -16:16)),
              let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20) else {return nil}
        return SenseChoice.request(rangeMV:1000,input:input,rising:rising,steps:steps,preset:preset)
    }
    func request(_ ordinal:Int) throws -> UInt64 {
        guard let number=UInt32(exactly:ordinal),let key=choice?.key else {throw LiveRefFrame.invalid}
        let token=hold ? PXIeLiveRefHold(number,UInt32(key),UInt32(points/4096)) :
            PXIeLiveRefRequest(number,UInt32(key),UInt32(points/4096),diagnostic ? 1:0)
        guard token != 0 else {throw LiveRefFrame.invalid}
        return token
    }
}

/// Calibration is taken from the bound card and checked once per session.
/// The receiver returns a new, read-only CPU copy for each accepted ordinal.
struct LiveRefDecoder {
    let settings:LiveRefSettings
    let scales:[CenteredLevels.Scale]
    let tdc:ClosedRange<Int>
    let commands,waitUS,lowDAC,highDAC:Int
    let activeMV,rearmMV:Double
    init(_ settings:LiveRefSettings,front:StreamFrontPlan) throws {
        let p=try front.qualified()
        guard front.binding==settings.id.serviceID,
              p.registryID=="0x"+String(settings.id.registryID,radix:16),
              p.testPresetField==PXIeRollingFront,let t=p.tdc,
              t.lowerBound>=60,t.upperBound<=200,t.lowerBound<t.upperBound,
              let choice=settings.choice,let trigger=p.sensePlan(key:choice.key,receiver:true),
              trigger.lowV.isFinite,trigger.highV.isFinite,trigger.lowV<trigger.highV else {throw LiveRefFrame.invalid}
        let budget=try SenseReport.budget(p)
        let centers=UInt64(budget.centers[0])|(UInt64(budget.centers[1])<<16)
        scales=try CenteredLevels.conversion(p,.zero,centers)
        guard scales.count==2,scales[choice.input].offsetDAC==trigger.offsetDAC else {throw LiveRefFrame.invalid}
        self.settings=settings
        commands=budget.commands
        waitUS=budget.waitUS
        lowDAC=Int(trigger.lowDAC)
        highDAC=Int(trigger.highDAC)
        activeMV=(choice.rising ? trigger.highV:trigger.lowV)*1000
        rearmMV=(choice.rising ? trigger.lowV:trigger.highV)*1000
        tdc=t
    }

    /// Exactly one START and one STOP enclose these three independent tags.
    /// Decode by identity without reordering the archived receipt.
    static func segment(_ words:ArraySlice<UInt64>)->TimedSegment? {
        guard words.count==5,let first=words.first,first>>61==2,let end=words.last,end>>61==4 else {return nil}
        let triplet=words.dropFirst().dropLast()
        guard let ref=triplet.first(where:{$0>>61==3}),let sync=triplet.first(where:{$0>>61==7}),
              let tdc=triplet.first(where:{$0>>61==5}) else {return nil}
        return TimedSegment.decode([first,ref,sync,tdc,end],records:1)?.first
    }

    static func reads(_ middle:Int,groups:Int) -> Int {
        let span=2*PXIeCrossStride
        func parts(_ at:Int,_ size:Int)->Int {at%span+size>span ? 2:1}
        let start=(middle-groups/2)/16*128
        var total=parts((middle/16*16-PXIeLiveRefTile/2)*8,PXIeWaveBytes)
        for offset in stride(from:0,to:groups*8,by:PXIeStreamBlockBytes) {
            total+=parts(start+offset,PXIeStreamWindowBytes)
        }
        return total
    }

    func decode(_ reply:[UInt64],_ page:Data,ordinal:Int,prior:UInt64,stopRequested:Bool=false) throws -> LiveRefFrame {
        let bad=LiveRefFrame.invalid,diagnostic=settings.diagnostic
        let words=Int(PXIeLiveRefWords),offset=words*8
        guard page.count>=offset,reply.count==16 else {throw bad}
        let v=FullAnalogAudit.words(page,0,words)
        func lo(_ i:Int)->Int {Int(v[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(v[i]>>32)}
        func half(_ i:Int,_ j:Int)->Int {Int((v[i]>>(16*j))&65535)}
        let ticket=try settings.request(ordinal)
        let deadline=settings.deadline
        let hold=settings.hold
        let armUS=hold ? PXIeLiveRefHoldUS:deadline.us
        let period=hold ? PXIeLiveRefPeriodUS:deadline.period
        let grace=hold ? 20000:10000
        let maxPolls=hold ? armUS/period+2:(diagnostic ? 81:82)
        let cancelled=hold && v[21]==1
        let hit=lo(3)>0,done=lo(4),duration=hi(4),polls=lo(12),seen=hi(8)
        guard v.prefix(16).elementsEqual(reply),
              lo(0)==PXIeLiveRefSignature,hi(0)==PXIeLiveRefVersion,
              v[1]==settings.id.registryID,v[2]==ticket,v[14]==prior,prior<(1<<61),
              lo(3)==(hit ? settings.points/2:0),page.count==offset+lo(3)*8,
              half(5,0)==lowDAC,half(5,1)==highDAC,
              half(5,2)==scales[0].offsetDAC,half(5,3)==scales[1].offsetDAC,
              half(6,0)==tdc.lowerBound,half(6,1)==tdc.upperBound,
              hi(7)==1,lo(8)==0xc03,[2,0x3c076].contains(lo(9)),hi(9)==0x46,
              lo(10)==0x3c076,hi(10)==0x10df,hi(11)==0,lo(23)==1,
              lo(26)==0x10df,hi(26)==0x11df,hi(28)==0,
              lo(27)==commands+(diagnostic ? 6:0),hi(27)==2*commands+8+(diagnostic ? 14:0),
              hi(31)==waitUS+(diagnostic ? 60000:0),
              lo(28)>0,lo(28)<PXIeInputDefaultUS,(1...maxPolls).contains(polls),
              done>=lo(28)+period*(polls-1),
              // The diagnostic return-to-centre settles while the comparator is armed.
              duration>=hi(31)+done-(diagnostic ? 30000:0),
              duration<=PXIeStreamDeadlineUS+200000+(hold ? done:0),hi(30)==0,
              v[24]<UInt64(PXIeLiveRefStrideLimit)*UInt64(PXIeCrossStride),
              v[25]<=1,v[24]%8==0,(v[24]==0 || (v[24]>=64 && v[25]==0)) else {throw bad}
        if diagnostic {
            let center=scales[settings.input].offsetDAC
            guard hit,v[21]>=64,v[21]%8==0,lo(22)>0,lo(22)<9000,lo(22)+30000<=done,
                  (8192...57344).contains(hi(22)),settings.rising ? hi(22)+500<center:center+500<hi(22) else {throw bad}
        } else if cancelled {
            guard !hit,stopRequested,done<armUS,v[22]==0 else {throw bad}
        } else if v[21] != 0 || v[22] != 0 {throw bad}
        let time:AnalogTiming?
        if hit {
            guard done<armUS+(diagnostic ? 0:grace),
                  hi(6)==0x7fff,lo(7)==10,seen & ~0x468==0,seen&0x400 != 0,seen.nonzeroBitCount<=polls,
                  lo(11)==40,(1..<50000).contains(hi(12)),v[13]==0,hi(23)==4,v[29]==0,
                  lo(30)==1,(1..<50000).contains(lo(31)),
                  let segment=Self.segment(v[16...20]) else {throw bad}
            let record=try FullAnalogRecord(segment,after:prior==0 ? nil:prior,tdc:tdc,depth:.one,deadline:deadline,heldReference:hold)
            guard let point=record.timing,record.reference==v[15],
                  hi(3)==Self.reads(point.referenceGroup,groups:lo(3)),
                  record.reference-record.start+UInt64(PXIeCrossPostTicks)<=UInt64(done)*(diagnostic ? 200:157)+512,
                  v[21]<=(record.reference-record.start)*64 else {throw bad}
            time=point
        } else {
            let bound=UInt64(hold ? PXIeLiveRefStrideLimit*PXIeCrossStride:deadline.cursorBound)
            guard hi(3)==0,cancelled || (armUS..<(armUS+grace)).contains(done),
                  hi(6)==0x7d7f,lo(7)==5,seen & ~0x28==0,seen&32 != 0,
                  lo(11)==0,hi(12)==0,v[15...20].allSatisfy({$0==0}),hi(23)==3,
                  v[29]>=64,v[29]<bound,v[29]%8==0,
                  (v[13]==0 || (v[13]>=v[29] && v[13]<bound && v[13]%8==0)),
                  lo(30)==0,lo(31)==0 else {throw bad}
            time=nil
        }
        let payload=page.subdata(in:offset..<page.count)
        guard payload.withUnsafeBytes({ (raw:UnsafeRawBufferPointer) in
            raw.bindMemory(to:UInt64.self).allSatisfy {$0&0x003f003f003f003f==0}
        }) else {throw bad}
        return LiveRefFrame(settings:settings,ordinal:ordinal,scales:scales,activeMV:activeMV,rearmMV:rearmMV,
                            timing:time,header:v,bytes:payload)
    }
}

struct LiveRefFrame: Sendable, Identifiable {
    static var invalid:ScopeError {ScopeError("Hardware trigger, timing, calibration or DMA receipt mismatch")}
    let settings:LiveRefSettings
    let ordinal:Int
    let scales:[CenteredLevels.Scale]
    let activeMV,rearmMV:Double
    let timing:AnalogTiming?
    let header:[UInt64]
    let bytes:Data
    var id:Int {ordinal}
    var hit:Bool {timing != nil}
    var cancelled:Bool {settings.hold && header[21]==1}
    var reference:UInt64 {header[15]}
    var lastReference:UInt64 {hit ? reference:header[14]}
    var waitUS:Int {Int(header[4]&0xffffffff)}
    var elapsedUS:Int {Int(header[4]>>32)}
    var transfers:Int {Int(header[3]>>32)}
    var points:Int {bytes.count/4}
    var zero:Double {Double(points/2)+2*(timing?.groupFraction ?? 0)}
    // A linear estimate at the hardware timestamp. Never translate the
    // trace to force agreement with the nominal comparator setting.
    var measuredAtRef:Double? {
        guard hit else {return nil}
        let i=Int(zero)
        guard i>=0,i+1<points else {return nil}
        let a=value(i,input:settings.input)
        return a+(value(i+1,input:settings.input)-a)*(zero-Double(i))
    }
    func timeNS(_ index:Int)->Double {(Double(index)-zero)*0.4}
    func value(_ index:Int,input:Int) -> Double {
        guard input==0 || input==1,(0..<points).contains(index) else {return .nan}
        let offset=8*(index/2)+4*input+2*(index%2)
        let word=bytes.withUnsafeBytes {$0.loadUnaligned(fromByteOffset:offset,as:Int16.self)}
        return Double(Int16(littleEndian:word)>>6)*scales[input].mvPerCode+scales[input].zeroMV
    }

    /// Full-rate DMA orders words 01 / 23. Rolling and FIFO have different layouts.
    func millivolts(_ input:Int) -> [Double] {
        guard (0...1).contains(input),hit else {return []}
        let scale=scales[input]
        return bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            var values=[Double]()
            values.reserveCapacity(points)
            for i in 0..<points {
                let offset=8*(i/2)+4*input+2*(i%2)
                let word=Int16(littleEndian:raw.loadUnaligned(fromByteOffset:offset,as:Int16.self))
                values.append(Double(word>>6)*scale.mvPerCode+scale.zeroMV)
            }
            return values
        }
    }
    func verified(_ p:[String:Int],epoch:Int) -> Bool {
        let order=hit ? header[16...20].reduce(0) {$0*10+Int($1>>61)} : 0
        return p["LiveRefProtocol"]==PXIeLiveRefVersion && p["LiveRefEpoch"]==epoch &&
        (p["LiveRefInFlight"] ?? 0)==0 &&
        p["LiveRefOrder"]==order && p["LiveRefWindow"]==settings.deadline.rawValue &&
        p["LiveRefIndex"]==0 && p["LiveRefPlan"]==0 &&
        p["LiveRefEventOK"]==(hit ? 1:0) && p["LiveRefRecordOK"]==(hit ? 1:0) &&
        p["LiveRefSlotOK"]==(hit ? 1:0) && p["LiveRefRecords"]==(hit ? 1:0) &&
        p["LiveRefReady"]==1 && p["LiveRefOrdinal"]==ordinal &&
        p["LiveRefKey"]==Int(header[2]&0xffff) && p["LiveRefTest"]==(settings.diagnostic ? 1:0) &&
        p["LiveRefHold"]==(settings.hold ? 1:0) && p["LiveRefCancelled"]==(cancelled ? 1:0) &&
        p["LiveRefState"]==(hit ? 10:5) && p["LiveRefReference"]==Int(lastReference) &&
        p["LiveRefElapsed"]==waitUS && p["LiveRefTransfers"]==transfers &&
        p["LiveRefTimestampBytes"]==(hit ? 40:0) && p["LiveRefStage"]==8 &&
        p["LiveRefFailure"]==0 && p["LiveRefRetained"]==0 && p["LiveRefRestored"]==1 &&
        p["PCICommand"]==0 && (p["RollingRound"] ?? 0)==epoch
    }
}

/// Keep complete events. An idle wait updates counters only. The producer
/// and the display exchange bounded snapshots, never a view onto a DMA page.
struct LiveRefHistory:Sendable {
    static let capacity=32
    private(set) var frames=[LiveRefFrame]()
    private(set) var latest:LiveRefFrame?
    private(set) var hits=0
    private(set) var attempts=0
    private(set) var seconds=0.0
    private(set) var waitingSeconds=0.0
    var waits:Int {attempts-hits-(latest?.cancelled==true ? 1:0)}
    var waitingRatio:Double? {
        guard seconds>0,waitingSeconds<=seconds else {return nil}
        return waitingSeconds/seconds
    }

    mutating func append(_ frame:LiveRefFrame,seconds:Double) throws {
        guard seconds.isFinite,seconds>=self.seconds,!frame.settings.diagnostic else {throw LiveRefFrame.invalid}
        if let last=latest {
            guard !last.cancelled,last.settings==frame.settings,last.ordinal+1==frame.ordinal,
                  last.lastReference==frame.header[14] else {throw LiveRefFrame.invalid}
        }
        if frame.hit {
            if frames.count==Self.capacity {frames.removeFirst()}
            frames.append(frame)
            hits+=1
        }
        latest=frame
        attempts+=1
        waitingSeconds+=Double(frame.waitUS-Int(frame.header[28]&0xffffffff))*1e-6
        self.seconds=seconds
    }
}
