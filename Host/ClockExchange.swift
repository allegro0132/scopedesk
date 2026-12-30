#if PXIE_NATIVE_DESK && os(macOS)
import Foundation
import IOKit

/// Each side has a private, zero-initialized CPU control page. The host
/// relays readiness only. Neither wait times nor wall clock readings
/// enter the detector delay. Always join both calls before unmapping.
enum ClockExchange {
    typealias Page=JointExchange.Ticket
    typealias Call=JointExchange.Call
    static let steps=5
    static var invalid:ScopeError {ScopeError("Paired clock pulse cancelled or handoff failed")}
    struct Result {
        let words:[[UInt64]]
        let tickets:[[UInt64]]
    }
    static func run(_ pages:[Page],_ calls:[Call],cancelled:()->Bool)throws->Result {
        guard pages.count==2,calls.count==2,pages.allSatisfy({JointExchange.fresh($0,fixed:true)}),
              !cancelled() else {throw invalid}
        let a=UInt(bitPattern:pages[0]),b=UInt(bitPattern:pages[1])
        guard max(a,b)-min(a,b)>=UInt(6*MemoryLayout<PXIeBarrier>.stride) else {throw invalid}
        let jobs=calls.map {JointExchange.Worker($0)}
        var joined=false
        defer {
            if !joined {
                for p in pages {for k in 0..<steps {PXIeCancel(p+k)}}
                for job in jobs {job.finish()}
            }
        }
        guard jobs.allSatisfy({$0.prepare()}),!cancelled() else {throw invalid}
        var tickets=[[UInt64]](repeating:[],count:2)
        let start=JointExchange.now()
        guard start>0 else {throw invalid}
        for job in jobs {job.begin()}
        for step in 0..<steps {
            let limit:UInt64=step==2 ? 8000:15000
            while true {
                let opened=pages.map {PXIeWaiting($0+step)}
                let now=JointExchange.now()
                guard now>=start,now-start<250000,!cancelled(),
                      !jobs.contains(where:{$0.ended}),pages.allSatisfy({PXIeReleased($0+step)==0}) else {throw invalid}
                for (side,t) in opened.enumerated() where t != 0 {
                    guard t>=start,t<=now,now-t<limit,t >= (tickets[side].last ?? start) else {throw invalid}
                }
                if opened.allSatisfy({$0 != 0}) {
                    // Wake RX first. TX has sole ownership of the pulse.
                    guard PXIeAnswer(pages[1]+step,opened[1]) != 0,
                          PXIeAnswer(pages[0]+step,opened[0]) != 0 else {throw invalid}
                    for (side,t) in opened.enumerated() {tickets[side].append(t)}
                    break
                }
                usleep(50)
            }
        }
        for job in jobs {job.finish()}
        joined=true
        guard !cancelled(),pages.enumerated().allSatisfy({side,p in
            (0..<steps).allSatisfy({PXIeWaiting(p+$0)==tickets[side][$0] &&
                PXIeReleased(p+$0)==tickets[side][$0]}) &&
                PXIeWaiting(p+steps)==0 && PXIeReleased(p+steps)==0
        }) else {throw invalid}
        return Result(words:try jobs.map {try $0.value()},tickets:tickets)
    }
}

struct ClockHandoff:Encodable,Sendable {
    let opened,closed:[[UInt64]]
    init(_ tickets:[[UInt64]],_ probes:[[String:Int]])throws {
        let bad=ClockExchange.invalid
        guard probes.count==2,tickets.count==2,tickets.allSatisfy({$0.count==ClockExchange.steps})
        else {throw bad}
        var ends=[[UInt64]](repeating:[],count:2)
        for i in 0..<ClockExchange.steps {
            for side in 0...1 {
                let value=tickets[side][i]
                guard value>0,value >= (ends[side].last ?? 0),
                      let start=probes[side]["SyncPulseOpen"+String(i)],UInt64(exactly:start)==value,
                      let end=probes[side]["SyncPulseClose"+String(i)],let stop=UInt64(exactly:end),
                      stop>=max(tickets[0][i],tickets[1][i]),stop-value<(i==2 ? 8000:15000),
                      stop-tickets[side][0]<60000 else {throw bad}
                ends[side].append(stop)
            }
        }
        opened=tickets;closed=ends
    }
}
final class ClockBridgeConnection {
    let mapping:RingMapping
    let conn:io_connect_t
    let page:ClockExchange.Page
    let hash:String
    let bounds:ClosedRange<Int>
    let call:ClockExchange.Call
    private var closed:Bool?
    init(_ conn:io_connect_t,hash:String,bounds:ClosedRange<Int>,call:@escaping ClockExchange.Call)throws {
        let m=try RingMapping(conn,payload:false)
        guard let p=UnsafeMutablePointer<PXIeRingControl>(bitPattern:UInt(m.address)),
              let gates=PXIeDuoStartGates(p),JointExchange.fresh(gates,fixed:true) else {
            m.close()
            throw ClockExchange.invalid
        }
        self.mapping=m;self.conn=conn;page=gates;self.hash=hash;self.bounds=bounds;self.call=call
    }
    @discardableResult func close()->Bool {
        if let closed {return closed}
        let unmapped=mapping.close()
        let released=IOServiceClose(conn)==KERN_SUCCESS
        closed=unmapped && released
        return unmapped && released
    }
    deinit {close()}
}

struct ClockBridgeReport:Sendable,Encodable {
    let reports:[SyncPulseReport]
    let handoffs:[ClockHandoff]
    let line="PXI_Trig0"
    let transmittedByRole=1
    let samplePhaseMeasured=false
    let externalSignalMeasured=false
    static func cli(_ args:[String])throws->Self {
        let bad=ClockExchange.invalid
        guard args.count==8,let count=Int(args[7]),(1...64).contains(count) else {throw bad}
        let a=try LiveRefCLI.pin(args),b=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        return try run(a,b,count:count,generation:FleetNative.coordinator.generation)
    }
    static func run(_ a:FleetBinding,_ b:FleetBinding,count:Int,generation:UUID,
                    reservation:LiveBusReservation?=nil,controls:[LivePhaseReceipt]?=nil,
                    stop:StreamStop?=nil)throws->Self {
        let bad=ClockExchange.invalid
        guard (1...64).contains(count),controls==nil || (count==33 && controls?.count==2) else {throw bad}
        try SD200Plan.checkedHost()
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.sharedReference(a,b),inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let lock=try reservation ?? LiveBusReservation([a,b])
        defer {withExtendedLifetime(lock) {}}
        try lock.require([a,b])
        let ids=[a,b],clients=ids.map {TopazClient(module:$0)}
        let start=try Chassis.scan()
        let sides=[0,1]
        let fronts=try sides.map { i in
            try clients[i].captureFront(start.fleetEndpoint(ids[i]),binding:ids[i].serviceID)
        }
        var rows=[[SyncPulseReading]](repeating:[],count:2)
        var stamps=[ClockHandoff]()
        var reports=[SyncPulseReport]()
        for n in 0..<count {
            if stop?.requested==true {throw CancellationError()}
            let scan=try Chassis.scan(),regs=try ids.map {try scan.fleetEndpoint($0).probe}
            let x=try LivePhaseIntent(regs[0],id:a,source:true,action:.home)
            let y=try LivePhaseIntent(regs[1],id:b,source:false,action:.home)
            try x.paired(with:y)
            let qs=try sides.map {i in
                try SyncPulseIntent(regs[i],id:ids[i],source:i==0,paired:true)
            }
            let tx=qs[0],rx=qs[1],index=tx.cursor+1
            guard x.listener==rx.ordinal,y.listener==rx.ordinal,tx.readyUS==rx.readyUS,
                  tx.step==rx.step,tx.sessionUS==rx.sessionUS,tx.cursor==rx.cursor,
                  count-n<=64-tx.cursor else {throw bad}
            if let controls {
                guard index==n+1 else {throw bad}
                for i in sides {
                    let r=controls[i],q=qs[i]
                    guard r.id==ids[i],r.role==i+1,r.sequence==q.sequence,r.step==q.step,
                          r.sessionUS==q.sessionUS,r.reference==q.reference,r.ordinal==q.ordinal,
                          r.code==q.code,r.matches(regs[i]) else {throw bad}
                }
            } else if tx.step>2 {throw bad}
            let ports=try sides.map { i in
                try clients[i].openClockBridge(qs[i],index:index,scan:scan,front:fronts[i],lease:lease)
            }
            defer {for port in ports {port.close()}}
            if n==0 {
                for i in sides {try lease.beginTransfer(ids[i])}
            } else {
                for i in sides {
                    let prior=reports[i]
                    guard prior.id==ids[i],prior.tableSHA256==ports[i].hash,
                          prior.lower==ports[i].bounds.lowerBound,prior.upper==ports[i].bounds.upperBound,
                          prior.phaseSequence==qs[i].sequence,prior.dacCode==qs[i].code,
                          prior.samples.last?.index==index-1 else {throw bad}
                }
            }
            do {
                let pair=try ClockExchange.run(ports.map(\.page),ports.map(\.call)) {
                    lease.cancelled(a) || lease.cancelled(b)
                }
                let closed=ports.map {$0.close()}
                guard closed==[true,true] else {throw bad}
                let after=try Chassis.scan(),status=try ids.map {try after.fleetEndpoint($0).probe}
                let receipt=try ClockHandoff(pair.tickets,status)
                var batch=[SyncPulseReport]()
                for i in sides {
                    let q=qs[i],s=status[i],port=ports[i]
                    try q.matches(s,after:index)
                    let value=try SyncPulseReading(pair.words[i],intent:q,index:index,bounds:port.bounds,
                                                   after:rows[i].last?.reference ?? q.reference)
                    if let controls {
                        guard controls[i].tableSHA256==port.hash,
                              s["SyncPulseCheckpoint"]==(index==33 ? q.step:0) else {throw bad}
                    }
                    guard try Chassis.driverBinding(ids[i].registryID)==ids[i].serviceID,value.matches(s,q),
                          rows[i].last.map({$0.armEcho==value.armEcho && $0.txEcho==value.txEcho}) != false
                    else {throw bad}
                    rows[i].append(value)
                    batch.append(SyncPulseReport(id:ids[i],tableSHA256:port.hash,phaseStep:q.step,
                        phaseSequence:q.sequence,dacCode:q.code,role:q.role,lower:port.bounds.lowerBound,
                        upper:port.bounds.upperBound,samples:rows[i],tdcArm:i==0 ? "Clock10Pulse":"PXI_Trig0"))
                }
                reports=batch
                stamps.append(receipt)
            } catch {
                for id in ids {
                    if let why=lease.failure(error,for:id) {failures[id]=why}
                }
                throw error
            }
        }
        try SD200Plan.checkedHost()
        return Self(reports:reports,handoffs:stamps)
    }
}
#endif
