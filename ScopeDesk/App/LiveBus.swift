import Foundation

/// Passive status only. This is the current in-flight request, including
/// setup, hardware wait and readback. Never infer a hit from a request.
struct LiveBusActivity:Encodable,Equatable,Sendable {
    let ordinal:Int
    let role,input:String
    let diagnostic:Bool
    let pairedReadout:Bool?
    let edge:String?
    let programmedMV:Double?
    let bandwidthMHz,points,segments,holdoffUS:Int
    let divider,recordsPerArm:Int
    let probeLoopback:Bool
    let pretriggerPercent:Double
    init?(_ p:[String:Int]) {
        let mr=(p["MultiRecordInFlight"] ?? 0)>0
        guard p["LiveBusProtocol"]==PXIeLiveBusProtocol,
              let n=p["LiveRefInFlight"],let seq=UInt32(exactly:n),seq>0,seq<UInt32.max,
              mr ? (p["MultiRecordGroupProtocol"]==PXIeRecordGroupProtocol && p["MultiRecordInFlight"]==n):p["LiveRefBatch"]==1,
              p[mr ? "MultiRecordGroupPrior":"LiveRefVerifiedThrough"]==n-1,
              let raw=p[mr ? "MultiRecordGroupRequest":"LiveBusRequest"],let word=UInt64(exactly:raw),word>0,
              let route=p[mr ? "MultiRecordIO":"LiveRefIO"],let io=UInt32(exactly:route) else {return nil}
        let key=UInt32(word&65535),tiles=UInt32(word>>48&31)
        let position=UInt32(word>>53&7),side=pxieLiveBusRole(io)
        var level=PXIeSenseChoice(),config=PXIeLiveIOPlan()
        // The request only says that the position is free, not where it is.
        let free=position==UInt32(3+PXIeFreePosition),permille=p[mr ? "MultiRecordGroupPermille":"LiveRefPermille"] ?? 0
        guard free ? (0...1000).contains(permille) && ![250,500,750].contains(permille):
                (4...6).contains(position) && permille==0,[1,4,16].contains(tiles),
              side==1 || side==2,pxieLiveStepPilot(io)==0,io != PXIeLivePilotRoute,
              pxieInputLevel(UInt64(key),1000,&level) != 0,
              pxieLiveIOSetting(UInt64(io),key,&config) != 0 else {return nil}
        var parsed:(test:Bool,count:Int,delay:Int)?
        for test in [false,true] {
            let single=PXIeLiveRefPosition(PXIeLiveRefBatch(seq,key,tiles,test ? 1:0),position-3)
            if word==single {parsed=(test,1,0)}
            for h in InputHoldoff.allCases where word==PXIeLiveRefHoldoff(single,0,UInt32(h.rawValue)) {
                parsed=(test,2,h.us)
            }
        }
        guard let parsed,!parsed.test || (!free && side==1 && config.bnc==0 && config.filter==0 &&
              level.levelUV==(level.rising==1 ? -40000:40000)) else {return nil}
        if mr {
            guard let length=p["MultiRecordGroupPoints"],let points=UInt32(exactly:length),
                  PXIeRecordRingPaged(points) != 0 ? tiles==4:points==tiles*4096,!parsed.test,
                  let div=p["MultiRecordGroupDivider"],let d=UInt32(exactly:div),pxieTriggerDivider(d) != 0,
                  (pxieLiveIOBand(io)==20 || p["RoutedLoadProtocol"]==1) else {return nil}
            self.points=length;divider=div
            recordsPerArm=Int(PXIeRecordGroupCount(points,parsed.count==2 ? 1:0))
            probeLoopback=side==2 && p["MultiRecordGroupProbe"]==1
            pairedReadout=nil
        } else {
            points=Int(tiles)*4096;divider=1;recordsPerArm=parsed.count;probeLoopback=false
            if let mode=p["LiveBusReadMode"] {
            switch mode {
            case 0:pairedReadout=false
            case Int(PXIeLiveReadDiagnostic):
                guard side==2 || parsed.test else {return nil}
                pairedReadout=true
            case Int(PXIeLiveReadPassive):
                guard p["LiveBusPassiveDMA"]==Int(PXIeLiveBusPassiveDMAProtocol),
                      !parsed.test,tiles>=4 else {return nil}
                pairedReadout=true
            default:return nil
            }
            } else {pairedReadout=nil}
        }
        ordinal=n;diagnostic=parsed.test
        role=side==1 ? "source":"listener"
        input=side==2 ? "PXI_Trig0":config.bnc==1 ? "TRIG":"CH "+String(level.input)
        edge=side==2 ? nil:level.rising==1 ? "rising":"falling"
        programmedMV=side==2 ? nil:Double(config.levelUV)/1000
        bandwidthMHz=Int(pxieLiveIOBand(io))
        segments=parsed.count
        holdoffUS=parsed.delay
        pretriggerPercent=free ? Double(permille)/10:Double(position-3)*25
    }
}

/// Both inputs remain local to their respective module. Only the
/// source comparator's reference event is shared over PXI_Trig0.
struct LiveBusPlan:Sendable,Equatable {
    let source,listener:LiveRefSettings
    var devices:[FleetBinding] {[source.id,listener.id]}
    var passiveReadout:Bool {
        source.hold && !source.diagnostic && source.io.key>>16==0x53ac &&
        (source.points==16384 || source.points==65536)
    }

    init(_ setup:LiveRefSettings,listener id:FleetBinding,listenerLoad:Int=0)throws {
        try self.init(setup,listener:id,pilot:false,listenerLoad:listenerLoad)
    }
    static func clockPilot(_ tx:FleetBinding,listener rx:FleetBinding)throws->Self {
        let setup=LiveRefSettings(id:tx,input:0,rising:true,steps:60,points:65536,hold:true,batch:true,quarter:2)
        return try Self(setup,listener:rx,pilot:true)
    }
    static func stepPilot(_ tx:FleetBinding,listener rx:FleetBinding,band:UInt32?)throws->Self {
        let setup=LiveRefSettings(id:tx,input:1,rising:false,steps:16,points:65536,diagnostic:true,
            batch:true,quarter:2,io:LiveRefIO(bandMHz:band))
        return try Self(setup,listener:rx,pilot:false,step:true)
    }
    private init(_ setup:LiveRefSettings,listener id:FleetBinding,pilot:Bool,step:Bool=false,listenerLoad:Int=0)throws {
        let a=setup.id
        guard a.valid,id.valid,a.switchID==id.switchID,a.controller==id.controller,
              a.port != id.port,a.registryID != id.registryID,a.serviceID != id.serviceID,a.bdf != id.bdf,
              setup.batch,setup.quarter>0,!setup.traverse,!setup.incompleteTest,
              setup.io.bus==nil,setup.io.clockInput==nil,!setup.io.drives,setup.io.pin==0,
              setup.io.dcSlot==nil,!setup.io.digital,setup.choice != nil else {throw LiveRefFrame.invalid}
        var lead=setup
        lead.io.bus = .source
        if pilot {lead.io.clockOut=true;lead.io.clockPilot=true}
        if step {lead.io.stepPilot=true}
        var listen=LiveRefSettings(id:id,input:0,rising:true,steps:0,points:setup.points,
            hold:true,batch:true,quarter:setup.quarter,permille:setup.permille,dual:setup.dual,holdoff:setup.holdoff,
            io:LiveRefIO(bus:.listener,bandMHz:setup.io.bandMHz,divider:setup.io.divider))
        listen.loadMask=listenerLoad
        listen.compactGroup=setup.compactGroup
        guard (lead.loadMask==0 && listenerLoad==0) || (lead.grouped && listen.grouped) else {throw LiveRefFrame.invalid}
        guard lead.choice != nil,listen.choice != nil else {throw LiveRefFrame.invalid}
        source=lead;listener=listen
    }
}

/// Clock epochs are unrelated. Subtract the original integers before
/// converting a fraction of one coarse tick to picoseconds. Each source
/// REF has a TDC measurement, while a PXI_Trig0 listener has none.
struct LiveBusTiming:Sendable {
    enum Axis:Int,Sendable {case local,relative,common,backplane}
    struct Origin:Sendable {
        let epoch:Int64
        let finePS:Double
        // Bounds are still used for local sample addressing. A clipped
        // code cannot establish a fractional interval between modules.
        let fineInRange:Bool
        init?(_ tx:LiveRefFrame,_ rx:LiveRefFrame) {
            guard tx.settings.io.bus == .source,rx.settings.io.bus == .listener,
                  tx.segment==rx.segment,tx.settings.visibleBefore==rx.settings.visibleBefore,
                  let a=tx.timing,let b=rx.timing,a.hasFineTime,!b.hasFineTime,
                  a.divisor==1,b.divisor==1,a.referenceTicks>0,b.referenceTicks>0,
                  a.referenceTicks<(1<<61),b.referenceTicks<(1<<61),
                  (0...15).contains(a.phase),a.minCode<a.maxCode else {return nil}
            epoch=Int64(b.referenceTicks)-Int64(a.referenceTicks)
            fineInRange=(a.minCode...a.maxCode).contains(a.rawCode)
            let u=Double(a.clampedCode-a.minCode)/Double(a.maxCode-a.minCode)
            finePS=400*(Double(a.phase)-u)
        }
    }
    /// Frozen when starting a new capture under the pair lock. Preserve
    /// the pilot cycle ambiguity. An integer number of pilot periods
    /// cannot be recovered by fitting a single carrier.
    struct Calibration:Sendable {
        let source,listener:FleetBinding
        let sourceOrdinal,listenerOrdinal:Int
        let sourceTable,listenerTable:String
        let preset:TomicFrontPreset
        let epoch:Int64
        let delayPS,hz,residualPS:Double
        func offset(_ now:Origin,_ tx:LiveRefFrame,_ rx:LiveRefFrame)->Double? {
            guard tx.settings.id==source,rx.settings.id==listener,
                  tx.ordinal>sourceOrdinal,rx.ordinal>listenerOrdinal,
                  tx.tableSHA256==sourceTable,rx.tableSHA256==listenerTable,
                  tx.settings.io.frontPreset==preset,rx.settings.io.frontPreset==preset,
                  tx.settings.io.clockInput==nil,rx.settings.io.clockInput==nil,
                  now.fineInRange,delayPS.isFinite,hz.isFinite,hz>0,abs(delayPS)<=5e11/hz+0.00001,
                  abs(residualPS)<=12 else {return nil}
            let (dt,overflow)=now.epoch.subtractingReportingOverflow(epoch)
            guard !overflow,(-1...1).contains(dt) else {return nil}
            // At the same array index the listener samples later by
            // delay + 6400*dt - 800*floor(TDC/2). Its local time origin
            // omits the sender's remaining fractional DMA group.
            return delayPS+6400*Double(dt)-now.finePS
        }
    }
    /// REF on the listener minus REF on the source, with the difference
    /// of counter origins estimated on their common internal pulse. This
    /// includes the pulse routing and TDC paths. Never subtract half a
    /// round trip or claim an absolute front-panel delay.
    struct Backplane:Sendable,Encodable {
        let firstTick,triggerTick:Int64
        let fractionalPS,coarsePS:Double
        init?(firstTick:Int64,fractionalPS:Double,triggerTick:Int64) {
            let bound:Int64=1<<61
            guard (-bound..<bound).contains(firstTick),(-bound..<bound).contains(triggerTick),
                  fractionalPS.isFinite,abs(fractionalPS)<=6480 else {return nil}
            let ticks=triggerTick-firstTick
            // Limit the optional display shift to 1/8 of even a 4096 point
            // record. Reject counter resets before conversion to Double.
            guard (0...32).contains(ticks) else {return nil}
            let ps=Double(ticks)*6400-fractionalPS
            guard ps>0,ps<204800 else {return nil}
            self.firstTick=firstTick;self.fractionalPS=fractionalPS
            self.triggerTick=triggerTick;self.coarsePS=ps
        }
        func offset(epoch:Int64,finePS:Double)->Double? {
            let (ticks,overflow)=epoch.subtractingReportingOverflow(triggerTick)
            guard !overflow,(-1...1).contains(ticks),finePS.isFinite,(-400...6000).contains(finePS)
            else {return nil}
            let value=coarsePS+Double(ticks)*6400-finePS
            return value>0 && value<204800 ? value:nil
        }
    }
    struct ClockReference:Sendable {
        let source,listener:FleetBinding
        let sourceOrdinal,listenerOrdinal:Int
        let sourceTable,listenerTable:String
        let preset:TomicFrontPreset
        let alignment:Backplane
        let residualPS:Double
        func offset(_ now:Origin,_ tx:LiveRefFrame,_ rx:LiveRefFrame)->Double? {
            guard tx.settings.id==source,rx.settings.id==listener,
                  tx.ordinal>sourceOrdinal,rx.ordinal>listenerOrdinal,
                  tx.tableSHA256==sourceTable,rx.tableSHA256==listenerTable,
                  tx.settings.io.frontPreset==preset,rx.settings.io.frontPreset==preset,
                  tx.settings.io.clockInput==nil,rx.settings.io.clockInput==nil,
                  !tx.settings.diagnostic,!rx.settings.diagnostic,
                  let t=tx.timing,t.rawCode>=t.minCode,t.rawCode<=t.maxCode,
                  residualPS.isFinite,abs(residualPS)<=12 else {return nil}
            return alignment.offset(epoch:now.epoch,finePS:now.finePS)
        }
    }
    let deltaTicks:Int64
    let fineInRange,firstFineInRange:Bool
    let relativePS:Double?
    let commonPS,backplanePS:Double?
    let reference:Calibration?
    init?(_ tx:LiveRefFrame,_ rx:LiveRefFrame,baseline:Origin?,calibration:Calibration?,clock:ClockReference?=nil) {
        guard let baseline,let now=Origin(tx,rx) else {return nil}
        deltaTicks=now.epoch-baseline.epoch
        fineInRange=now.fineInRange;firstFineInRange=baseline.fineInRange
        relativePS=fineInRange && firstFineInRange && (-1...1).contains(deltaTicks) ?
            6400*Double(deltaTicks)-(now.finePS-baseline.finePS):nil
        commonPS=calibration?.offset(now,tx,rx)
        backplanePS=clock?.offset(now,tx,rx)
        reference=commonPS==nil ? nil:calibration
    }
    func offset(_ mode:Axis)->Double? {
        switch mode {
        case .local:return nil
        case .relative:return relativePS
        case .common:return commonPS
        case .backplane:return backplanePS
        }
    }
}

/// Evidence is bound to each arm. A listener-ready notification only
/// permits starting the source. It cannot publish or complete a pair.
struct LiveBusReceipt:Sendable,Encodable,Equatable {
    let ordinal,peerOrdinal:Int
    let readyUS,counter,peerReadyUS,enabledUS,releasedUS:UInt64
    let code,enableRead,idleChecks:UInt32
    init(_ t:PXIeLiveBusStamp,frame f:LiveRefFrame)throws {
        let bad=LiveRefFrame.invalid
        guard let role=f.settings.io.bus,let cycle=f.cycle,cycle.ordinal==f.ordinal,
              t.code==f.settings.io.key,t.reserved==0,t.readyOrdinal==f.ordinal,f.ordinal>0 else {throw bad}
        switch role {
        case .listener:
            guard t.peerOrdinal==0,t.peerReadyUS==0,t.enabledUS==0,t.releasedUS==0,
                  t.idleChecks==0,t.enableRead==0,t.readyUS>=cycle.armedUS,
                  t.readyUS<=cycle.observedUS,t.counter>=64,t.counter%8==0,
                  t.counter<UInt64(PXIeLiveRefStrideLimit)*UInt64(PXIeCrossStride) else {throw bad}
        case .source:
            guard t.readyUS==0,t.counter==0,t.peerOrdinal>0,t.peerReadyUS>0,
                  t.peerReadyUS<=t.enabledUS,t.enabledUS<=cycle.armedUS,
                  cycle.beganUS<=t.enabledUS,cycle.armedUS-t.peerReadyUS<UInt64(PXIeLiveBusLeadUS),
                  cycle.observedUS<=t.releasedUS,t.releasedUS<=cycle.capturedUS,
                  t.releasedUS-t.peerReadyUS<UInt64(PXIeLiveRefHoldUS),
                  t.enableRead==0 || t.enableRead==0x2322,t.idleChecks==2 else {throw bad}
        }
        ordinal=f.ordinal;peerOrdinal=Int(t.peerOrdinal)
        readyUS=t.readyUS;counter=t.counter;peerReadyUS=t.peerReadyUS
        enabledUS=t.enabledUS;releasedUS=t.releasedUS;code=t.code
        enableRead=t.enableRead;idleChecks=t.idleChecks
    }
}

/// Each interval is inside a single, stopped-record waveform DMA.
/// The two interior times bracket different, incomplete TTC byte counts.
/// The outer issue/done bounds alone do not establish concurrent progress.
struct LiveBusTransfer:Sendable,Encodable {
    struct Window:Sendable,Encodable {
        let index,bytes,firstBytes,lastBytes,masterUS:UInt32
        let issuedUS,firstUS,lastUS,doneUS:UInt64
        init(_ slot:PXIeRollingDMA,_ master:UInt32) {
            index=slot.index;bytes=slot.bytes
            firstBytes=slot.firstBytes;lastBytes=slot.lastBytes;masterUS=master
            issuedUS=slot.issuedUS;firstUS=slot.firstUS;lastUS=slot.lastUS;doneUS=slot.doneUS
        }
        var interior:Bool {firstBytes>0 && firstBytes<lastBytes && firstUS<lastUS}
    }
    let ordinal:Int
    let releasedUS:UInt64
    // Older traces use version 1 with no passive gate. Keep their shape.
    let passiveGate:Bool?
    let windows:[Window]

    static func sizes(_ frame:LiveRefFrame)throws->[Int] {
        if !frame.hit {return []}
        let s=frame.settings,span=PXIeCrossStride*2/s.segments
        var sizes=[Int]()
        for f in [frame.firstFrame,frame].compactMap({$0}) {
            guard let t=f.timing,t.referenceGroup>=s.visibleBefore/2 else {throw LiveRefFrame.invalid}
            let start=(t.referenceGroup-s.visibleBefore/2)/16*128
            let anchor=start+s.witnessGroups*8
            for (offset,width) in [(anchor,PXIeWaveBytes),(start,s.transferGroups*8)] {
                guard offset>=0,width>0 else {throw LiveRefFrame.invalid}
                sizes.append(width)
                if offset%span+width>span {sizes.append(width)}
            }
        }
        return sizes
    }

    init(_ trace:UnsafePointer<PXIeLiveDMATrace>,_ frame:LiveRefFrame,gated:Bool,passive:Bool=false)throws {
        let bad=LiveRefFrame.invalid
        let h=trace.pointee
        guard frame.settings.io.bus != nil,let t=frame.cycle,frame.header.count>=32,
              !passive || (gated && frame.settings.hold && !frame.settings.diagnostic &&
                  (frame.settings.points==16384 || frame.settings.points==65536)),
              h.version==(passive ? PXIeLiveDMAPassiveVersion:PXIeLiveDMAProtocol),h.entry==frame.settings.id.registryID,
              h.ordinal==frame.ordinal,h.count==frame.transfers,h.count<=PXIeLiveDMAMax,
              gated && frame.hit ? (h.parked==frame.ordinal && h.releasedUS>=t.capturedUS &&
                  h.releasedUS-t.capturedUS<UInt64(PXIeLiveGateUS) && h.releasedUS<=t.readUS):
                  (h.releasedUS==0 && (gated ? h.parked<frame.ordinal:h.parked==0))
        else {throw bad}
        let sizes=try Self.sizes(frame)
        guard sizes.count==frame.transfers else {throw bad}
        var out=[Window]()
        var start=max(h.releasedUS,t.capturedUS)
        for (i,n) in sizes.enumerated() {
            var slot=PXIeRollingDMA()
            let master=PXIeLiveWindow(trace,UInt32(i),&slot)
            guard master>0,PXIeRollingDMAValid(&slot,UInt32(i),UInt32(n),start,t.readUS,UInt64(master)) != 0
            else {throw bad}
            out.append(Window(slot,master))
            start=slot.doneUS
        }
        guard (out.map(\.masterUS).max() ?? 0)==UInt32(frame.header[12]>>32) else {throw bad}
        passiveGate=passive ? true:nil
        ordinal=frame.ordinal;releasedUS=h.releasedUS;windows=out
    }

    func progressOverlap(_ other:Self)->UInt64 {
        var overlap:UInt64=0
        for a in windows where a.interior {
            for b in other.windows where b.interior {
                let lo=max(a.firstUS,b.firstUS),hi=min(a.lastUS,b.lastUS)
                if lo<hi {overlap+=hi-lo}
            }
        }
        return overlap
    }
}

struct LiveBusFrame:Sendable {
    let source,listener:LiveRefFrame
    let tx,rx:LiveBusReceipt
    // The difference of consecutive REF intervals in the two independent
    // timebases. A common trigger is not a measurement of sample skew.
    let intervalErrors:[Int]
    let sequence:Int
    var hit:Bool {source.hit && listener.hit}
    var cancelled:Bool {source.cancelled || listener.cancelled}
    var partial:Bool {source.partial && listener.partial && !discardedAtStop}
    /// A real, unmatched completion on either side of RX-first STOP.
    /// No member of this arm is eligible for the synchronized history.
    let discardedAtStop:Bool
    var sourceDiscarded:Int {discardedAtStop ? Int(source.header[30]&0xffffffff):0}
    var listenerDiscarded:Int {discardedAtStop ? Int(listener.header[30]&0xffffffff):0}
    var listenerLeadUS:UInt64 {tx.enabledUS-rx.readyUS}
    var dmaOverlapUS:UInt64? {
        guard hit,let a=source.transfer,let b=listener.transfer else {return nil}
        return a.progressOverlap(b)
    }
    struct Anchor:Sendable {
        let ordinal,peerOrdinal,sequence:Int
        let txTick,rxTick:UInt64
        let txExit,rxExit:UInt64
        var comparable=true
    }
    let anchor:Anchor
    /// Across two finite driver calls the local sequence restarts. All
    /// hardware identities, ordinals and reference continuity still apply.
    func verifyBoundary(after prior:Anchor)throws {
        guard prior.sequence>0,prior.comparable,sequence==1,hit,!partial,!cancelled,
              source.ordinal==prior.ordinal+1,listener.ordinal==prior.peerOrdinal+1,
              let a=source.cycle,let b=listener.cycle,
              prior.txExit<=a.beganUS,prior.rxExit<=b.beganUS,
              source.header[14]==prior.txTick,listener.header[14]==prior.rxTick,
              source.reference>prior.txTick,listener.reference>prior.rxTick else {throw LiveRefFrame.invalid}
        let tx=source.reference-prior.txTick,rx=listener.reference-prior.rxTick
        guard max(tx,rx)-min(tx,rx)<=1 else {throw LiveRefFrame.invalid}
    }
    init(plan:LiveBusPlan,source a:LiveRefFrame,listener b:LiveRefFrame,
         sent:PXIeLiveBusStamp,received:PXIeLiveBusStamp,after prior:Anchor?)throws {
        let bad=LiveRefFrame.invalid
        guard a.settings==plan.source,b.settings==plan.listener,let c=a.cycle,let d=b.cycle,
              a.header.count==a.settings.headerWords,b.header.count==b.settings.headerWords,
              a.points==(a.hit ? a.settings.points:0),b.points==(b.hit ? b.settings.points:0),
              (!a.hit || !a.cancelled) && (!b.hit || !b.cancelled) else {throw bad}
        tx=try LiveBusReceipt(sent,frame:a)
        rx=try LiveBusReceipt(received,frame:b)
        guard tx.peerOrdinal==rx.ordinal,tx.peerReadyUS==rx.readyUS,
              c.armedUS<=d.observedUS || (b.cancelled && (a.cancelled || a.hit)) else {throw bad}
        let lost=a.discardedAtStop>0 || b.discardedAtStop>0 || a.hit != b.hit || a.partial != b.partial
        if lost {
            // Only RX can finish waiting first. Never use this path for
            // a diagnostic mismatch, a missing grant or a lone RX hit.
            let sentCount=Int(a.header[30]&0xffffffff),receivedCount=Int(b.header[30]&0xffffffff)
            guard !plan.source.diagnostic,!b.hit,b.stoppedInWait,
                  (1...a.settings.segments).contains(sentCount),receivedCount<=sentCount,
                  !a.hit || sentCount==a.settings.segments else {throw bad}
            if a.hit && b.discardedAtStop==0 {
                // TX remained armed after the final RX state sample. An
                // earlier unmatched trigger is a routing fault, even if
                // the host did not observe its completion until later.
                let start=a.header[16]&((1<<61)-1)
                guard a.header[16]>>61==2,a.reference>start,c.observedUS>=d.observedUS,
                      (a.reference-start)*4/625>=d.observedUS-min(c.armedUS,d.observedUS)
                else {throw bad}
            }
        } else {
            guard a.segment==b.segment,(a.firstFrame != nil)==(b.firstFrame != nil) else {throw bad}
        }
        if !a.hit {
            guard a.cancelled==b.cancelled,(a.cancelled || a.header[21]==2),
                  d.publishedUS<=c.observedUS && d.publishedUS<=tx.releasedUS else {throw bad}
        }
        guard (a.transfer==nil)==(b.transfer==nil) else {throw bad}
        if let left=a.transfer,let right=b.transfer {
            let passive=left.passiveGate==true
            guard left.ordinal==a.ordinal,right.ordinal==b.ordinal,
                  left.passiveGate==right.passiveGate,!passive || plan.passiveReadout else {throw bad}
            if lost && a.hit && passive {
                guard right.releasedUS==0,right.windows.isEmpty,
                      left.releasedUS>=max(c.capturedUS,d.publishedUS) else {throw bad}
            } else {
                guard (left.releasedUS==0 && right.releasedUS==0 && (!passive || !a.hit)) ||
                      ((passive || a.settings.diagnostic) && a.hit && b.hit &&
                       min(left.releasedUS,right.releasedUS)>=max(c.capturedUS,d.capturedUS)) else {throw bad}
            }
        }
        if let p=prior {
            guard a.ordinal==p.ordinal+1,b.ordinal==p.peerOrdinal+1,
                  p.txExit<=c.beganUS,p.rxExit<=d.beganUS,
                  a.header[14]==p.txTick,b.header[14]==p.rxTick else {throw bad}
        }
        var errors=[Int]()
        var x=prior?.txTick ?? 0,y=prior?.rxTick ?? 0
        // A predecessor of the very first shared arm can be an unrelated
        // local acquisition on either card. Never compare to that event.
        var known=(prior?.sequence ?? 0)>0 && prior?.comparable==true
        func check(_ i:UInt64,_ j:UInt64)throws {
            guard i>x,j>y else {throw bad}
            if known {
                let left=i-x,right=j-y
                guard left<=UInt64(Int64.max),right<=UInt64(Int64.max) else {throw bad}
                let delta=Int64(right)-Int64(left)
                guard (-1...1).contains(delta) else {throw bad}
                errors.append(Int(delta))
            }
            x=i;y=j;known=true
        }
        if let lead=a.firstFrame,let peer=b.firstFrame {try check(lead.reference,peer.reference)}
        if a.hit && b.hit {try check(a.reference,b.reference)}
        let completed=(prior?.sequence ?? 0)+(a.hit && b.hit ? 1:0)
        discardedAtStop=lost
        source=a;listener=b;intervalErrors=errors;sequence=completed
        anchor=Anchor(ordinal:a.ordinal,peerOrdinal:b.ordinal,sequence:completed,
                      txTick:a.lastReference,rxTick:b.lastReference,txExit:c.publishedUS,rxExit:d.publishedUS,
                      comparable:a.hit ? b.hit:prior?.comparable ?? true)
    }
}
