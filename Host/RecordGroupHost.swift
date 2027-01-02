#if PXIE_NATIVE_DESK && os(macOS)
import Foundation
import Darwin

/// One hardware ARM on every member. Never share a mapping across threads.
/// TX waits with both of its mappings ready while RX fills its pretrigger.
/// Only the driver's acquired ready marker can authorize a shared REF.
final class RecordGroupExchange:@unchecked Sendable {
    let plan:RecordGroupPlan
    let parent:StreamStop
    let fixture:Bool
    let source=StreamStop(),listener=StreamStop()
    private let condition=NSCondition()
    private var registered=Set<FleetBinding>()
    private var ready:(ordinal:UInt32,at:UInt64)?
    private var txArmed:UInt64?
    private var rxIdle=false,txIdle=false
    private var oneIdleSince:UInt64?
    private var granted=false
    private var stopping=false
    private var proofs=[FleetBinding:RecordArm]()
    private var results=[FleetBinding:RecordGroupUpdate.Member]()
    private var failed:(FleetBinding,Error)?
    // Port::nowUS includes system sleep. Dispatch uptime does not.
    private static let timebase:mach_timebase_info_data_t = {
        var scale=mach_timebase_info_data_t()
        mach_timebase_info(&scale)
        return scale
    }()
    private static var now:UInt64 {
        let t=mach_continuous_time(),n=UInt64(timebase.numer),d=UInt64(timebase.denom)
        return d>0 ? (t/d*n+t%d*n/d)/1000:0
    }

    init(_ plan:RecordGroupPlan,stop:StreamStop,fixture:Bool=false) {
        self.plan=plan;parent=stop;self.fixture=fixture
    }
    var operation:FleetCoordinator.Operation {
        plan.bus.map {.sharedReference($0.source.id,$0.listener.id)} ?? .liveReference
    }
    func admits(_ s:LiveRefSettings,_ lease:FleetCoordinator.Lease)->Bool {
        lease.operation==operation && Set(lease.devices)==Set(plan.devices) && plan.members.contains(s)
    }
    func prepare(_ s:LiveRefSettings,ordinal:Int,control:UnsafeMutablePointer<PXIeLiveRefControl>)throws {
        condition.lock();defer {condition.unlock()}
        guard plan.members.contains(s),let local=UInt32(exactly:ordinal),local>0,
              let host=PXIeRecordRingControlAt(control),registered.insert(s.id).inserted else {throw RecordRing.invalid}
        PXIeRecordGroupChoose(host,fixture && s.io.bus == .listener ? 1:0)
        condition.broadcast()
        let until=Self.now+5_000_000+UInt64(s.leadTicks)*4/625
        while registered.count<plan.devices.count || (s.io.bus == .source && ready==nil) {
            guard failed==nil,!parent.requested,!stopping else {throw CancellationError()}
            guard Self.now<until else {throw ScopeError("Shared trigger receiver did not enter hardware wait")}
            _=condition.wait(until:Date(timeIntervalSinceNow:0.005))
        }
        guard !parent.requested,failed==nil,!stopping else {throw CancellationError()}
        if s.io.bus == .source {
            let now=Self.now
            guard let ready,!granted,!rxIdle,now>=ready.at,now-ready.at<PXIeLiveBusLeadUS
            else {throw ScopeError("Shared trigger receiver readiness expired")}
            PXIeLiveBusGrant(control,local,ready.ordinal,ready.at)
            granted=true
        }
    }
    func poll(_ s:LiveRefSettings,_ h:UnsafePointer<PXIeRecordRingHeader>,
              _ control:UnsafeMutablePointer<PXIeLiveRefControl>)throws {
        let armed=PXIeRecordGroupArmed(h),marker=PXIeRecordGroupReady(h),idle=PXIeRecordGroupStopped(h)
        let number=h.pointee.group.ordinal
        guard number>0,(armed==0 || armed==number),(marker==0 || marker==number),(idle==0 || idle==number)
        else {throw RecordRing.invalid}
        condition.lock();defer {condition.unlock()}
        let now=Self.now
        if s.io.bus == .listener {
            if marker != 0 && ready==nil {
                let at=h.pointee.group.readyUS,n=h.pointee.group.readyBytes
                guard at>0,at>=h.pointee.group.armedUS,n>=64,n%8==0,n<1<<56 else {throw RecordRing.invalid}
                ready=(marker,at)
                condition.broadcast()
            }
            if idle != 0 {rxIdle=true}
            if fixture,let txArmed,!rxIdle,!parent.requested,failed==nil,
               now>=txArmed+(UInt64(s.leadTicks)*4+624)/625+1000,
               let host=PXIeRecordRingControlAt(control) {
                PXIeRecordGroupTestReady(host,number)
            }
        } else if s.io.bus == .source {
            if armed != 0 {
                guard granted,let ready,ready.at==h.pointee.group.peerReadyUS,
                      ready.ordinal==h.pointee.group.peerOrdinal,
                      h.pointee.group.armedUS>=ready.at else {throw RecordRing.invalid}
                txArmed=h.pointee.group.armedUS
                if rxIdle {PXIeLiveBusClose(control,number)}
            }
            if idle != 0 {txIdle=true}
        }
        if parent.requested || failed != nil {
            // Do not let a TX release look like a rising edge. First
            // disarm RX and obtain its post-STOP record count.
            stopping=true
            if plan.bus==nil || rxIdle {source.request()}
            else if !granted || txArmed != nil || failed != nil {listener.request()}
            condition.broadcast()
        }
        // Both members have the same tail. Once one engine has actually
        // stopped, a missed peer REF must never become an infinite wait.
        if plan.bus != nil && txIdle != rxIdle {
            if let since=oneIdleSince,now>=since+500_000 {
                throw ScopeError("The peer did not stop on the shared hardware REF")
            }
            if oneIdleSince==nil {oneIdleSince=now}
        }
    }
    func verify(_ s:LiveRefSettings,ordinal:Int,stamp:PXIeRecordGroupStamp,end:RecordRing.Summary)throws {
        guard end.end == .full || (end.end == .cancelled && (parent.requested || cancelled)) else {
            throw ScopeError("Multi-record group " + end.code)
        }
        if end.stoppedBeforeArm {
            guard stamp.armed==0,stamp.count==0,stamp.testOnUS==0,
                  stamp.enabledUS==0 || (stamp.releasedUS>=stamp.enabledUS && stamp.idleChecks==2)
            else {throw RecordRing.invalid}
            return
        }
        let arm=RecordArm(stamp)
        guard end.arms==1,end.overwritten==0,end.discarded==0,end.published==end.triggers,
              end.gapUS==0,arm.stoppedUS>=arm.armedUS,end.armedUS<=arm.stoppedUS-arm.armedUS else {throw RecordRing.invalid}
        try arm.verify(s,ordinal:ordinal,count:end.triggers,fixture:fixture && s.io.bus == .listener)
        condition.lock();defer {condition.unlock()}
        proofs[s.id]=arm
    }
    private var cancelled:Bool {
        condition.lock();defer {condition.unlock()}
        return stopping
    }
    func finish(_ s:LiveRefSettings,_ member:RecordGroupUpdate.Member) {
        condition.lock();defer {condition.unlock()}
        results[s.id]=member
    }
    func abort(_ id:FleetBinding,_ error:Error) {
        condition.lock();defer {condition.unlock()}
        if failed==nil && (!(error is CancellationError) || !parent.requested) {failed=(id,error)}
        stopping=true
        listener.request()
        if rxIdle || failed != nil || plan.bus==nil {source.request()}
        condition.broadcast()
    }
    /// Only after all workers have returned and their mappings are closed.
    func collect(_ s:LiveRefSettings,into member:inout RecordGroupUpdate.Member)throws {
        if let (id,error)=failed,id==s.id {throw error}
        guard let result=results[s.id] else {
            guard parent.requested else {throw RecordRing.invalid}
            return
        }
        let frames=result.frames
        if let proof=proofs[s.id] {
            guard frames.count==proof.count else {throw RecordRing.invalid}
            member.arms.append(proof)
            for var f in frames {
                f.segment=member.frames.count
                f.recordArm=proof
                member.frames.append(f)
            }
        } else if !frames.isEmpty || !parent.requested {throw RecordRing.invalid}
        member.counters=result.counters
    }
    var failure:(FleetBinding,Error)? {failed}
}

/// Keep one lease and reservation until the last group is either delivered
/// or explicitly discarded. Each ARM uses the same MR selector, decoder
/// and STOP handoff as an unshared capture, including at maximum depth.
enum RecordGroupRun {
    /// Bench-only. Every physical arm has a separate pin release check.
    /// Limit repetitions here too, independently of the CLI receive closure.
    static func permitLoopback(_ plan:RecordGroupPlan,groups:Int)throws {
        let a=plan.source
        guard (1...4).contains(groups),let b=plan.bus?.listener,a.id.port==2,b.id.port==3,
              a.input==0,a.io.source == .local,a.io.reject == .off,a.steps==60,
              a.hysteresis == .automatic,a.io.bandwidth==20,a.correction==nil,plan.members.allSatisfy({$0.loadMask==0}),
              groups==1 || a.points<=1<<27,
              a.armRecords==1 || a.leadTicks+a.trailTicks<100_000_000 else {throw RecordRing.invalid}
        let records=groups*plan.segments
        if records<=RecordGroupPlan.capacity(a) {
            guard plan.buffer.policy == .fill,plan.capacity==records else {throw RecordRing.invalid}
        } else {
            guard plan.buffer.policy == .circular else {throw RecordRing.invalid}
        }
    }

    static func run(_ plan:RecordGroupPlan,stop:StreamStop,generation:UUID,
                    loopbackGroups:Int=0,reservation:LiveBusReservation?=nil,progress:(@Sendable (FleetBinding,RecordRing.Progress?) -> Void)?=nil,
                    receive:(RecordGroupUpdate)throws->Bool)throws {
        try SD200Plan.checkedHost()
        let fixture=loopbackGroups != 0
        if fixture {try permitLoopback(plan,groups:loopbackGroups)}
        let owner=FleetNative.coordinator
        let operation:FleetCoordinator.Operation=plan.bus.map {.sharedReference($0.source.id,$0.listener.id)} ?? .liveReference
        let lease=try owner.begin(operation,on:plan.bus==nil ? plan.source.id:nil,
                                  inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let lock:FleetReservation?
        if let reservation {
            guard plan.bus != nil,!fixture else {throw SD200Plan.changed}
            try reservation.require(plan.devices)
            lock=nil
        } else {lock=try FleetReservation(plan.devices,shared:plan.bus != nil)}
        defer {withExtendedLifetime((lock,reservation)) {}}
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                          reason:"ScopeDesk hardware trigger group")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        let inventory=try Chassis.scan()
        for s in plan.members {
            let p=try inventory.fleetEndpoint(s.id).probe
            guard (p["LivePhaseActive"]==1)==(reservation != nil),
                  s.matchesFront(p),p["MultiRecordGroupProtocol"]==Int(PXIeRecordGroupProtocol),
                  p["MultiRecordDepthProtocol"]==Int(PXIeRecordRingDepthProtocol),
                  RecordRing.Memory(p) == .mib2048 else {throw SD200Plan.changed}
        }
        var totals=[FleetBinding:RecordRing.Counters](),lastClose=[FleetBinding:UInt64]()
        var cursor=RecordGroupCursor(),first=true
        var groupsStarted=0
        while !stop.requested && (!fixture || groupsStarted<loopbackGroups) {
            groupsStarted+=1
            var update=RecordGroupUpdate()
            update.source.counters=totals[plan.source.id] ?? .init()
            if let bus=plan.bus {update.listener = .init(counters:totals[bus.listener.id] ?? .init())}
            for _ in 0..<plan.calls {
                if stop.requested {break}
                let link=RecordGroupExchange(plan,stop:stop,fixture:fixture)
                let jobs=DispatchGroup()
                for s in plan.members {
                    let base=totals[s.id] ?? .init(),initial=first
                    let previous=lastClose[s.id]
                    jobs.enter()
                    let worker=Thread {
                        defer {jobs.leave()}
                        do {
                            var fresh=initial
                            var member=RecordGroupUpdate.Member()
                            let cancel=s.io.bus == .listener ? link.listener:link.source
                            guard let run=try TopazClient(module:s.id).liveRecords(s,buffer:plan.physical,lease:lease,
                                stop:cancel,first:&fresh,base:base,group:link,receive:{frames,status in
                                    member.frames.append(contentsOf:frames)
                                    progress?(s.id,status.progress)
                                    return true
                                }) else {throw SD200Plan.changed}
                            member.counters=run.counters
                            if let at=member.frames.first?.event?.armedUS,let previous {
                                guard at>=previous else {throw RecordRing.invalid}
                                member.counters.gapUS+=at-previous
                            }
                            link.finish(s,member)
                        } catch {link.abort(s.id,error)}
                    }
                    worker.name="ScopeDesk.Records."+s.id.label
                    worker.qualityOfService = .userInitiated
                    worker.start()
                }
                jobs.wait()
                first=false
                if let (id,error)=link.failure {
                    if (error as? OneChannel.Failure)?.restored != true,
                       let message=lease.failure(error,for:id) {failures[id]=message}
                    throw error
                }
                func merge(_ s:LiveRefSettings,_ member:inout RecordGroupUpdate.Member)throws {
                    let old=member.arms.count,previous=member.counters
                    try link.collect(s,into:&member)
                    totals[s.id]=member.counters
                    if member.arms.count>old,let proof=member.arms.last {
                        let elapsed=member.counters.armedUS-previous.armedUS
                        guard proof.armedUS+elapsed<=proof.stoppedUS else {throw RecordRing.invalid}
                        lastClose[s.id]=proof.armedUS+elapsed
                    }
                }
                try merge(plan.source,&update.source)
                if let bus=plan.bus {try merge(bus.listener,&update.listener!)}
            }
            try update.finish(plan,cancelled:stop.requested,cursor:&cursor)
            if try !receive(update) || stop.requested ||
                (plan.buffer.policy == .fill && update.source.counters.received>=plan.capacity) {break}
        }
        try SD200Plan.checkedHost()
    }
}
#endif
