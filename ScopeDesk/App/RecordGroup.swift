import Foundation

/// The storage limit counts records per member, never individual channels.
/// A two-record selection is atomic in host memory even when the physical
/// board can hold only a single complete record.
struct RecordGroupPlan:Equatable,Sendable {
    let source:LiveRefSettings
    let bus:LiveBusPlan?
    let buffer:RecordRing.Buffer
    let capacity:Int
    var members:[LiveRefSettings] {bus.map {[$0.listener,source]} ?? [source]}
    var devices:[FleetBinding] {bus?.devices ?? [source.id]}
    var physical:RecordRing.Buffer {.init(policy:.fill,limit:source.armRecords)}
    var calls:Int {source.splitPair ? 2:1}
    var segments:Int {source.segments}

    static func capacity(_ settings:LiveRefSettings)->Int {
        let slots=RecordRing.Memory.mib2048.slots(settings.points),n=settings.segments
        guard settings.grouped,slots>0 else {return 0}
        return max(n,(settings.io.bus==nil ? slots:min(slots,LiveRefHistory.paired))/n*n)
    }
    init(_ source:LiveRefSettings,bus:LiveBusPlan?=nil,buffer:RecordRing.Buffer) throws {
        let n=Self.capacity(source)
        guard n>0,source.choice != nil,source.grouped,source.armRecords>0,
              source.io.bus==(bus==nil ? nil:.source),bus==nil || bus?.source==source,
              !source.splitPair || UInt64(source.leadTicks+source.trailTicks)>source.holdoffTicks,
              buffer.memory == .mib2048,buffer.limit>=0,buffer.limit<=n,buffer.limit%source.segments==0,
              buffer.policy == .fill || buffer.limit==0 else {throw RecordRing.invalid}
        self.source=source;self.bus=bus;self.buffer=buffer
        capacity=buffer.limit==0 ? n:buffer.limit
    }
}

/// Copied from the driver's read-only stamp after the scalar method joins.
/// All times are host microseconds. The actual inter-trigger intervals come
/// from the 61-bit hardware REF words carried by each individual record.
struct RecordArm:Equatable,Codable,Sendable {
    let role,ordinal,io,holdoffTicks,peerOrdinal:UInt32
    let readyUS,readyBytes,enabledUS,peerReadyUS,armedUS,stoppedUS,releasedUS:UInt64
    let testOnUS,testOffUS:UInt64
    let idleChecks,enableRead,count,testChecks,ready,armed,stopped,peerClosed:UInt32

    init(_ h:PXIeRecordGroupStamp) {
        role=h.role;ordinal=h.ordinal;io=h.io;holdoffTicks=h.holdoffTicks;peerOrdinal=h.peerOrdinal
        readyUS=h.readyUS;readyBytes=h.readyBytes;enabledUS=h.enabledUS;peerReadyUS=h.peerReadyUS
        armedUS=h.armedUS;stoppedUS=h.stoppedUS;releasedUS=h.releasedUS
        testOnUS=h.testOnUS;testOffUS=h.testOffUS;idleChecks=h.idleChecks;enableRead=h.enableRead
        count=h.count;testChecks=h.testChecks;ready=h.ready;armed=h.armed;stopped=h.stopped;peerClosed=h.peerClosed
    }
    func verify(_ s:LiveRefSettings,ordinal expected:Int,count received:Int,fixture:Bool)throws {
        let bad=RecordRing.invalid
        guard s.grouped,role==(s.io.bus?.rawValue ?? 0),ordinal>0,ordinal==expected,io==s.io.key,
              holdoffTicks==s.comparatorTicks,armed==ordinal,stopped==ordinal,armedUS>0,
              stoppedUS>=armedUS,count==received,received<=s.armRecords else {throw bad}
        if s.io.bus == .source {
            guard peerOrdinal>0,peerReadyUS>0,peerReadyUS<=enabledUS,enabledUS<=armedUS,
                  armedUS-peerReadyUS<PXIeLiveBusLeadUS,releasedUS>=stoppedUS,idleChecks==2,
                  enableRead==0 || enableRead==0x2322,peerClosed==ordinal else {throw bad}
        } else {
            guard peerOrdinal==0,peerReadyUS==0,enabledUS==0,releasedUS==0,idleChecks==0,
                  enableRead==0,peerClosed==0 else {throw bad}
        }
        if ready>0 {
            guard s.io.bus == .listener,ready==ordinal,readyUS>=armedUS,readyUS<=stoppedUS,
                  readyBytes>=64,readyBytes%8==0,readyBytes<1<<56 else {throw bad}
        } else {
            guard readyUS==0,readyBytes==0,s.io.bus != .listener || count==0 else {throw bad}
        }
        if testOnUS>0 {
            guard fixture,s.io.bus == .listener,ready==ordinal,testOnUS>=readyUS,testOffUS>=testOnUS,
                  testOffUS<=stoppedUS,testOffUS-testOnUS<=PXIeRecordGroupProbeUS+100000,testChecks==2
            else {throw bad}
        } else {
            guard testOffUS==0,testChecks==0,!fixture || count==0 else {throw bad}
        }
    }
    /// The source must have driven PXI_Trig0 only inside the matching
    /// listener's enabled window, and kept it driven until RX stopped.
    func matches(_ rx:RecordArm)->Bool {
        role==1 && rx.role==2 && rx.ready==rx.ordinal && peerOrdinal==rx.ordinal &&
            peerReadyUS==rx.readyUS && rx.stoppedUS<=releasedUS &&
            (rx.testOnUS==0 || rx.testOnUS>=armedUS)
    }
}

/// Match the changes of hardware time, never the unrelated clock origins
/// or the order in which host DMA threads finished.
struct RecordGroupCursor:Sendable {
    private var prior:(tx:UInt64,rx:UInt64)?
    mutating func accept(_ tx:UInt64,_ rx:UInt64)throws {
        guard tx>0,rx>0,tx<1<<61,rx<1<<61 else {throw RecordRing.invalid}
        if let prior {
            guard tx>prior.tx,rx>prior.rx else {throw RecordRing.invalid}
            let a=tx-prior.tx,b=rx-prior.rx
            guard max(a,b)-min(a,b)<=1 else {throw ScopeError("Shared hardware REF intervals do not match")}
        }
        prior=(tx,rx)
    }
}

struct RecordGroupUpdate:Sendable {
    struct Member:Sendable {
        var frames=[LiveRefFrame]()
        var counters=RecordRing.Counters()
        var arms=[RecordArm]()
    }
    var source=Member()
    var listener:Member?
    var partial=false
    var complete:Bool {!source.frames.isEmpty}
    /// A STOP can seal one member, or the first record of a pair. Keep
    /// the trigger count for each board, but expose no unmatched samples.
    mutating func finish(_ plan:RecordGroupPlan,cancelled:Bool,cursor:inout RecordGroupCursor)throws {
        let bad=RecordRing.invalid
        guard (listener != nil)==(plan.bus != nil) else {throw bad}
        func validate(_ m:Member,_ s:LiveRefSettings)throws {
            // A STOP below reclassifies the current frames from received
            // to discarded. Never consume more than the session reported.
            guard m.arms.count<=plan.calls,m.frames.count<=plan.segments,
                  m.counters.received>=m.frames.count,
                  m.frames.count==m.arms.reduce(0,{$0+Int($1.count)}),
                  m.counters.triggers==m.counters.received+m.counters.overwritten+m.counters.discarded
            else {throw bad}
            for (i,f) in m.frames.enumerated() {
                let arm=m.arms[i/s.armRecords]
                guard let event=f.event,f.settings==s,f.hit,f.ordinal==arm.ordinal,
                      f.header.count==PXIeLiveRefWords,event.armedUS==arm.armedUS,event.run==0,event.missed==0,
                      event.record==i%s.armRecords,f.segment==i,f.recordArm==arm else {throw bad}
                if i>0 {
                    let previous=m.frames[i-1]
                    let tolerance:UInt64=s.io.bus == .listener ? 1:0
                    guard previous.id+1==f.id,previous.ordinal+(s.splitPair ? 1:0)==f.ordinal,
                          f.reference>previous.reference,f.reference-previous.reference+tolerance>=s.holdoffTicks,
                          f.header[14]==previous.reference else {throw bad}
                }
            }
        }
        try validate(source,plan.source)
        if let listener,let bus=plan.bus {
            try validate(listener,bus.listener)
            for (a,b) in zip(source.arms,listener.arms) {
                guard a.matches(b) else {throw bad}
            }
        }
        if source.frames.count != plan.segments || (listener?.frames.count ?? plan.segments) != plan.segments {
            guard cancelled else {throw ScopeError("Hardware trigger group ended before every member completed")}
            partial = !source.frames.isEmpty || !(listener?.frames.isEmpty ?? true)
            func discard(_ m:inout Member) {
                m.counters.discarded+=m.frames.count
                m.counters.received-=m.frames.count
                m.frames.removeAll()
            }
            discard(&source)
            if listener != nil {discard(&listener!)}
            return
        }
        if let listener {
            var next=cursor
            for (a,b) in zip(source.frames,listener.frames) {
                guard a.id==b.id else {throw bad}
                try next.accept(a.reference,b.reference)
            }
            cursor=next
        }
    }
}
