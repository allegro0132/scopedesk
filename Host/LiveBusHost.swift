#if PXIE_NATIVE_DESK && os(macOS)
import Foundation
import Darwin

/// Only a notification of actual state 5 can allow a source arm. Never
/// pass pointers between workers, even when both endpoints are local.
/// Both copies must be checked before releasing either ACK. On compatible
/// endpoints the next two idle setups may overlap, but the receiver must
/// still issue its new state-5 ticket before TX can drive the bus.
final class LiveBusExchange:@unchecked Sendable {
    let plan:LiveBusPlan
    let stop=StreamStop(),listenerStop=StreamStop()
    private let parent:StreamStop
    private let submit:@Sendable (LiveBusFrame)throws->Bool
    private let condition=NSCondition()
    private var ended=false
    let overlap:Bool
    let traceDMA,gated:Bool
    var passiveGate:Bool {gated && !plan.source.diagnostic}
    private var lastRelease=[FleetBinding:UInt32]()
    private var parkedReaders=Set<FleetBinding>()
    private var preparing:Int?
    private var error:(FleetBinding,Error)?
    private var ready:(number:UInt32,time:UInt64)?
    private var granted:(number:UInt32,time:UInt64)?
    private var pending:(LiveRefFrame,PXIeLiveBusStamp)?
    private var prior:LiveBusFrame.Anchor?
    private var started=Set<FleetBinding>()
    private var arriving=Set<FleetBinding>()
    private var round=0

    init(_ plan:LiveBusPlan,parent:StreamStop,overlap:Bool=false,
         traceDMA:Bool=false,gated:Bool=false,receive:@escaping @Sendable (LiveBusFrame)throws->Bool) {
        self.plan=plan;self.parent=parent;submit=receive
        self.overlap=overlap && plan.source.io.key>>16==0x53ac
        self.traceDMA=traceDMA
        self.gated=gated
    }
    private func close() {
        ended=true
        condition.broadcast()
    }
    func abort(_ id:FleetBinding?=nil,_ reason:Error?=nil) {
        condition.lock()
        if let id,let reason,error==nil {error=(id,reason)}
        close()
        condition.unlock()
        stop.request()
        listenerStop.request()
    }
    var failure:(FleetBinding,Error)? {
        condition.lock();defer {condition.unlock()}
        return error
    }
    private func wait(_ us:Int,until test:()->Bool)throws {
        let until=DispatchTime.now()+(.microseconds(us))
        while !ended && !test() {
            if parent.requested && granted==nil && preparing==nil {close();return}
            guard DispatchTime.now()<until else {
                throw ScopeError("Shared trigger handshake timed out")
            }
            _=condition.wait(until:Date(timeIntervalSinceNow:0.003))
        }
    }
    /// Before the first hardware call both clients must have completed
    /// inventory, calibration and mapping. No device has a DMA grant.
    func join(_ s:LiveRefSettings)throws->Bool {
        condition.lock();defer {condition.unlock()}
        guard s==plan.source || s==plan.listener,
              started.insert(s.id).inserted else {throw LiveRefFrame.invalid}
        condition.broadcast()
        try wait(3_000_000) {started.count==2}
        if parent.requested {close()}
        return !ended
    }
    /// Authorize only the disarmed preflight. This does not advance the
    /// trigger permit. The caller publishes this word before the CPU ACK.
    func prepare(_ ordinal:Int,_ control:UnsafeMutablePointer<PXIeLiveRefControl>)throws {
        condition.lock();defer {condition.unlock()}
        guard overlap,!ended,granted==nil,preparing==ordinal,
              let before=prior,before.ordinal+1==ordinal,
              let value=UInt32(exactly:ordinal),value>1,
              PXIeLiveBusPermit(control)==value-1,
              PXIeLiveRefConsumed(control)==value-2 || (round==1 && PXIeLiveRefConsumed(control)==0),
              PXIeLiveRefCancelled(control)==0 else {throw LiveRefFrame.invalid}
        PXIeLiveBusPrepare(control,value)
    }
    func permit(_ ordinal:Int,_ control:UnsafeMutablePointer<PXIeLiveRefControl>)throws->Bool {
        condition.lock();defer {condition.unlock()}
        let staged=preparing != nil
        guard ordinal>0,staged==(overlap && prior != nil),!staged ||
              (preparing==ordinal && PXIeLiveBusPrepared(control)==ordinal &&
               PXIeLiveRefConsumed(control)==ordinal-1) else {throw LiveRefFrame.invalid}
        try wait(prior==nil ? 1_000_000:155_000) {ready != nil}
        if parent.requested && !staged {close()}
        guard !ended else {return false}
        let previous=PXIeLiveBusPermit(control)
        guard let ready,granted==nil,let value=UInt32(exactly:ordinal),value>0,
              previous==0 || previous==value-1,prior.map({$0.ordinal+1==ordinal}) != false,
              PXIeLiveRefCancelled(control)==0 else {throw LiveRefFrame.invalid}
        PXIeLiveBusGrant(control,value,ready.number,ready.time)
        preparing=nil
        granted=ready
        self.ready=nil
        return true
    }
    func poll(_ setup:LiveRefSettings,_ pointer:UnsafePointer<PXIeLiveBusStamp>,
              ordinal:Int,previous:UInt32,control:UnsafeMutablePointer<PXIeLiveRefControl>?=nil)throws {
        // On STOP quiesce the receiver first. Releasing a driven, low
        // backplane line while RX still listens can register a false edge.
        if parent.requested {
            // A committed next pair must first complete its two disarmed
            // setups. Never stop RX between its ACK and TX accepting the
            // grant. The next receiver poll services STOP normally.
            condition.lock()
            let canStop=preparing==nil
            condition.unlock()
            if canStop {listenerStop.request()}
        }
        if setup.io.bus == .source {
            condition.lock();defer {condition.unlock()}
            guard !ended,let slot=pending,!slot.0.hit,slot.0.settings==plan.listener else {return}
            let closed=try LiveBusReceipt(slot.1,frame:slot.0)
            guard let control,let grant=granted,grant.time==closed.readyUS,grant.number==closed.ordinal,
                  PXIeLiveBusPermit(control)==ordinal,PXIeLiveBusPeerOrdinal(control)==closed.ordinal,
                  PXIeLiveBusPeerTime(control)==closed.readyUS else {throw LiveRefFrame.invalid}
            if slot.0.cancelled {stop.request()}
            else {PXIeLiveBusClose(control,UInt32(ordinal))}
            return
        }
        guard setup.io.bus == .listener else {throw LiveRefFrame.invalid}
        let marker=PXIeLiveBusReady(pointer)
        if marker==0 || marker==previous {return}
        guard marker==ordinal else {throw LiveRefFrame.invalid}
        condition.lock();defer {condition.unlock()}
        if ended || ready?.number==marker || granted?.number==marker {return}
        // Read only fields published by the state-5 release. The terminal
        // receipt may still be pending at this point.
        let stamp=pointer.pointee
        guard ready==nil,granted==nil,stamp.readyUS>0,stamp.counter>=64,stamp.counter%8==0,
              stamp.counter<UInt64(PXIeLiveRefStrideLimit)*UInt64(PXIeCrossStride),
              stamp.code==plan.listener.io.key,setup==plan.listener,
              prior.map({$0.peerOrdinal+1==ordinal && $0.rxExit<stamp.readyUS}) != false,
              PXIeLiveBusReady(pointer)==marker else {throw LiveRefFrame.invalid}
        ready=(marker,stamp.readyUS)
        condition.broadcast()
    }
    /// Synchronize stopped readers in long Normal records and in the
    /// disconnected test. Quiet arms never spend a read permit.
    /// Each worker retains its own control page. No pointer crosses
    /// between boards and the barrier cannot release an ARM.
    func parked(_ setup:LiveRefSettings,_ trace:UnsafePointer<PXIeLiveDMATrace>,ordinal:Int,
                previous:UInt32,control:UnsafeMutablePointer<PXIeLiveRefControl>)throws {
        let marker=PXIeLiveParked(trace),permit=PXIeLiveReadPermit(control)
        let mode=UInt32(passiveGate ? PXIeLiveReadPassive:PXIeLiveReadDiagnostic)
        guard gated,setup==plan.source || setup==plan.listener,ordinal>0,
              PXIeLiveWantsPairedReads(control)==mode else {throw LiveRefFrame.invalid}
        if marker==0 && permit==0 {return}
        condition.lock();defer {condition.unlock()}
        let last=lastRelease[setup.id] ?? 0
        guard permit==last else {throw LiveRefFrame.invalid}
        if marker==last && (last<=previous || last==ordinal) {return}
        // The previous published ordinal may be a quiet wait. Match the
        // last *hit* independently on each card, including across renewals.
        guard !ended,let grant=granted,last<=previous,marker==ordinal,
              PXIeLiveRefConsumed(control)==previous,
              setup==plan.source ? (PXIeLiveBusPermit(control)==marker &&
                  PXIeLiveBusPeerOrdinal(control)==grant.number &&
                  PXIeLiveBusPeerTime(control)==grant.time):grant.number==marker,
              parkedReaders.insert(setup.id).inserted
        else {throw LiveRefFrame.invalid}
        condition.broadcast()
        // RX can publish a stopped, zero-credit receipt while a
        // completed TX is waiting here. Authorize only that TX, and
        // only after verifying the actual RX grant and terminal stamp.
        try wait(115_000) {
            parkedReaders.count==2 || (passiveGate && setup==plan.source && pending != nil)
        }
        if parkedReaders.count==1 {
            guard passiveGate,setup==plan.source,let (frame,stamp)=pending,
                  frame.settings==plan.listener,frame.stoppedInWait,
                  frame.transfer?.passiveGate==true,frame.transfer?.releasedUS==0 else {throw LiveRefFrame.invalid}
            let receipt=try LiveBusReceipt(stamp,frame:frame)
            guard receipt.readyUS==grant.time,receipt.ordinal==grant.number else {throw LiveRefFrame.invalid}
        }
        guard !ended,PXIeLiveParked(trace)==marker,PXIeLiveRefConsumed(control)==previous
        else {throw LiveRefFrame.invalid}
        guard PXIeLiveReadPermit(control)==last,PXIeLiveWantsPairedReads(control)==mode
        else {throw LiveRefFrame.invalid}
        lastRelease[setup.id]=marker
        PXIeLivePermitRead(control,marker)
    }
    func accept(_ f:LiveRefFrame,_ stamp:PXIeLiveBusStamp)throws->Bool {
        condition.lock();defer {condition.unlock()}
        guard !ended else {return false}
        guard (f.settings==plan.source || f.settings==plan.listener),
              arriving.insert(f.settings.id).inserted else {throw LiveRefFrame.invalid}
        if let other=pending {
            let lead=f.settings==plan.source
            let matched=try LiveBusFrame(plan:plan,source:lead ? f:other.0,listener:lead ? other.0:f,
                    sent:lead ? stamp:other.1,received:lead ? other.1:stamp,after:prior)
            guard let token=granted,token.number==matched.rx.ordinal,token.time==matched.rx.readyUS else {
                throw LiveRefFrame.invalid
            }
            if gated {
                for side in [matched.source,matched.listener] {
                    let id=side.settings.id
                    guard parkedReaders.contains(id)==side.hit,
                          !side.hit || lastRelease[id,default:0]==side.ordinal else {throw LiveRefFrame.invalid}
                }
            }
            parkedReaders.removeAll(keepingCapacity:true)
            prior=matched.anchor
            pending=nil
            granted=nil
            arriving.removeAll(keepingCapacity:true)
            round+=1
            let more=try submit(matched)
            if !more || parent.requested || matched.cancelled {close()}
            else if overlap {preparing=matched.tx.ordinal+1}
            condition.broadcast()
        } else {
            if granted==nil && parent.requested && f.cancelled {close();return false}
            guard granted != nil else {throw LiveRefFrame.invalid}
            pending=(f,stamp)
            condition.broadcast()
            let expected=round
            try wait(415_000) {round>expected}
        }
        return !ended
    }
}

/// Keep both ports and the chassis line locked across stop, analysis and
/// the next short-lived lease. Never accept a guard for a different pair.
final class LiveBusReservation {
    private let ids:[FleetBinding]
    private let reservation:FleetReservation
    init(_ pair:[FleetBinding])throws {
        guard pair.count==2 else {throw SD200Plan.changed}
        ids=pair
        reservation=try FleetReservation(pair,shared:true)
    }
    func require(_ pair:[FleetBinding])throws {
        guard ids==pair else {throw SD200Plan.changed}
    }
}

enum LiveBusRun {
    static func run(_ plan:LiveBusPlan,stop:StreamStop,generation:UUID,reservation:LiveBusReservation?=nil,gated:Bool=false,
                    receive:@escaping @Sendable (LiveBusFrame)throws->Bool)throws {
        try SD200Plan.checkedHost()
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.sharedReference(plan.source.id,plan.listener.id),
            inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let lock=try reservation ?? LiveBusReservation(plan.devices)
        try lock.require(plan.devices)
        defer {withExtendedLifetime(lock) {}}
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                           reason:"ScopeDesk shared trigger")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        guard !stop.requested else {return}
        let scan=try Chassis.scan()
        let overlap=try plan.devices.allSatisfy {id in
            try scan.fleetEndpoint(id).probe["LiveBusOverlap"]==Int(PXIeLiveBusOverlapProtocol)
        }
        let trace=try plan.devices.allSatisfy {id in
            try scan.fleetEndpoint(id).probe["LiveBusDMA"]==Int(PXIeLiveDMAProtocol)
        }
        guard !gated || (trace && plan.source.diagnostic && plan.source.io.key>>16==0x53ac)
        else {throw LiveRefFrame.invalid}
        let supportsPassive=try trace && plan.passiveReadout && plan.devices.allSatisfy {id in
            try scan.fleetEndpoint(id).probe["LiveBusPassiveDMA"]==Int(PXIeLiveBusPassiveDMAProtocol)
        }
        let link=LiveBusExchange(plan,parent:stop,overlap:overlap,traceDMA:trace,
                                 gated:gated || supportsPassive,receive:receive)
        let done=DispatchGroup()
        for settings in [plan.listener,plan.source] {
            let id=settings.id
            done.enter()
            let thread=Thread {
                defer {done.leave()}
                do {
                    try TopazClient(module:id).liveReference(settings,lease:lease,
                        stop:settings.io.bus == .source ? link.stop:link.listenerStop,bus:link) { _ in
                            throw LiveRefFrame.invalid
                        }
                } catch {link.abort(id,error)}
            }
            thread.name="ScopeDesk.Live."+id.label
            thread.qualityOfService = .userInitiated
            thread.start()
        }
        done.wait()
        if let (id,error)=link.failure {
            if let why=lease.failure(error,for:id) {failures[id]=why}
            throw error
        }
        try SD200Plan.checkedHost()
    }
}
enum LiveBusCLI {
    struct Arm:Sendable,Encodable {
        let sequence:Int,hit:Bool,cancelled:Bool,partial:Bool
        let sourceDiscarded,listenerDiscarded:Int
        let a,b:LiveBusReceipt
        let sourceCycle,listenerCycle:LiveRefCycle?
        let sourceDMA,listenerDMA:LiveBusTransfer?
        let dmaProgressOverlapUS:UInt64?
        let sourceHeader,listenerHeader:[String]
        let tickErrors:[Int]
        let sourceFirst,listenerFirst:UInt64?
        let sourceREF,listenerREF:UInt64?
        let sourceAtREF:Double?
        let sourceTripMV,sourceTableMV:Double
        let listenerLeadUS:UInt64
        init(_ f:LiveBusFrame) {
            sourceDMA=f.source.transfer;listenerDMA=f.listener.transfer;dmaProgressOverlapUS=f.dmaOverlapUS
            sequence=f.sequence;hit=f.hit;partial=f.partial;cancelled=f.cancelled
            sourceDiscarded=f.sourceDiscarded;listenerDiscarded=f.listenerDiscarded
            a=f.tx;b=f.rx;sourceCycle=f.source.cycle;listenerCycle=f.listener.cycle
            sourceHeader=f.source.header.map {"0x"+String($0,radix:16)}
            listenerHeader=f.listener.header.map {"0x"+String($0,radix:16)}
            tickErrors=f.intervalErrors
            sourceFirst=f.source.firstFrame?.reference;listenerFirst=f.listener.firstFrame?.reference
            sourceREF=f.source.timing?.referenceTicks;listenerREF=f.listener.timing?.referenceTicks
            sourceAtREF=f.source.measuredAtRef;sourceTripMV=f.source.estimatedTripMV
            sourceTableMV=f.source.activeMV
            listenerLeadUS=f.listenerLeadUS
        }
    }
    struct Result:Sendable,Encodable {
        let source,listener:FleetBinding
        let input:String,rising:Bool,programmedMV:Double,requestedMV:Double
        let correction:LiveRefCorrection?
        let points:Int,segments:Int,diagnostic:Bool,bandMHz:Int
        let arms:[Arm]
        let route="PXI_Trig0",reference="PXI_Clk10"
        let samplePhaseVerified=false
    }
    private final class Log:@unchecked Sendable {
        private let lock=NSLock()
        private var rows=[Arm]()
        func append(_ f:LiveBusFrame,max:Int)->Bool {
            lock.withLock {rows.append(Arm(f));return rows.count<max}
        }
        var arms:[Arm] {lock.withLock {rows}}
    }
    static func parse(_ args:[String],lead:FleetBinding,peer:FleetBinding)throws->(LiveBusPlan,Int) {
        guard (13...18).contains(args.count),["live-bus","live-bus-test-disconnected","live-bus-dma-disconnected"].contains(args[0]),
              ["0","1","trig"].contains(args[7]) else {throw LiveRefFrame.invalid}
        let test=args[0] != "live-bus"
        var request=[test ? "live-ref-bench-disconnected":"live-ref-fast"]
        request.append(contentsOf:args[1...3])
        request.append(contentsOf:args.dropFirst(7))
        let (setup,n)=try LiveRefCLI.settings(request,id:lead)
        return (try LiveBusPlan(setup,listener:peer),n)
    }
    static func run(_ args:[String],stop:StreamStop)throws->Result {
        guard (13...18).contains(args.count) else {throw LiveRefFrame.invalid}
        let lead=try LiveRefCLI.pin(args)
        let peer=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        let (plan,n)=try parse(args,lead:lead,peer:peer)
        let records=Log()
        try LiveBusRun.run(plan,stop:stop,generation:FleetNative.coordinator.generation,
                            gated:args[0]=="live-bus-dma-disconnected") { f in
            records.append(f,max:n)
        }
        let arms=records.arms
        guard arms.count==n || stop.requested || arms.last?.cancelled==true else {throw LiveRefFrame.invalid}
        let f=plan.source
        return Result(source:f.id,listener:peer,input:f.io.label(f.input),rising:f.rising,programmedMV:f.programmedMV,
                      requestedMV:f.levelMV,correction:f.correction,
                      points:f.points,segments:f.segments,diagnostic:f.diagnostic,bandMHz:f.io.bandwidth,arms:arms)
    }
}
#endif
