import Foundation

/// Inject actual receipt layouts at the two independent drain boundaries.
/// The tests never open DriverKit or scan PCI devices.
private enum BusMock {
    static func make(_ s:LiveRefSettings,_ seq:Int,source:Bool,hit:Bool=true,
                     drift:Int=0,previousHit:UInt64?=nil)throws->(LiveRefFrame,PXIeLiveBusStamp) {
        let i=seq+(source ? 9:63)
        let base=UInt64(seq)*1_000_000
        var h=[UInt64](repeating:0,count:32)
        h[4]=2500
        var t=PXIeLiveRefTrailer()
        t.ordinal=UInt32(i);t.firstOrdinal=UInt32(i-seq+1)
        t.leaseFirst=t.firstOrdinal;t.leaseBeganUS=1
        t.beganUS=base+(source ? 600:1)
        t.armedUS=base+(source ? 1100:300)
        // In an idle round TX times out first and drops its route before RX stops.
        t.observedUS=base+(!hit && !source ? 4100:3600);t.capturedUS=base+4500;t.readUS=base+5000;t.publishedUS=base+5500
        let cycle=try LiveRefCycle(t,first:Int(t.firstOrdinal),ordinal:i)
        let tick=UInt64(i*156_250_000+drift)
        let previous=seq==1 ? 0:UInt64((i-1)*156_250_000)
        h[14]=previousHit ?? previous;h[15]=hit ? tick:0
        let timing=hit ? AnalogTiming(digitalStart:tick-512,reference:tick):nil
        let scales=(0...1).map {
            CenteredLevels.Scale(input:$0,columns:[2*$0,2*$0+1],offsetDAC:0x8000,mvPerCode:1,zeroMV:0)
        }
        let f=LiveRefFrame(settings:s,ordinal:i,scales:scales,activeMV:40,rearmMV:65,timing:timing,
                header:h,bytes:Data(count:hit ? s.points*4:0),cycle:cycle)
        var stamp=PXIeLiveBusStamp()
        stamp.code=s.io.key;stamp.readyOrdinal=UInt32(i)
        if source {
            stamp.enabledUS=base+850;stamp.peerReadyUS=base+400;stamp.peerOrdinal=UInt32(seq+63)
            stamp.idleChecks=2;stamp.releasedUS=base+3700
        } else {
            stamp.readyUS=base+400;stamp.counter=4000
        }
        return (f,stamp)
    }
    static func pair(_ plan:LiveBusPlan,_ seq:Int,after p:LiveBusFrame.Anchor?,
                     hit:Bool=true,drift:Int=0,damage:Int=0)throws->LiveBusFrame {
        var a=try make(plan.source,seq,source:true,hit:hit,previousHit:p?.txTick)
        let b=try make(plan.listener,seq,source:false,hit:damage==4 ? !hit:hit,drift:drift,previousHit:p?.rxTick)
        if damage==1 {a.1.peerOrdinal+=1}
        if damage==2 {a.1.peerReadyUS+=1}
        if damage==3 {a.1.enabledUS=a.1.peerReadyUS-1}
        if damage==5 {a.1.releasedUS=b.0.cycle!.observedUS+1}
        return try LiveBusFrame(plan:plan,source:a.0,listener:b.0,sent:a.1,received:b.1,after:p)
    }
}
extension FleetDesktopTests {
    static func sharedBus(_ leader:FleetBinding)throws {
        func checked<T>(_ line:Int = #line,_ body:()throws->T)throws->T {
            do { return try body() }
            catch {throw ScopeError("Shared Live test failed on line \(line): \(error)")}
        }
        let peer=FleetBinding(switchID:77,controller:78,port:10,registryID:457,serviceID:274,bdf:"36:0:0")
        let cmd=["live-bus-test-disconnected","9","0x1c8","273","10","0x1c9","274","1","falling","40","4096","4","pre50"]
        let (trial,n)=try checked {try LiveBusCLI.parse(cmd,lead:leader,peer:peer)}
        precondition(trial.source.diagnostic && n==4 && trial.listener.io.coarse && !trial.listener.diagnostic)
        var normal=cmd;normal[0]="live-bus"
        let (plan,_)=try checked {try LiveBusCLI.parse(normal,lead:leader,peer:peer)}
        precondition(plan.listener.io.label(0)=="PXI_Trig0" && plan.source.io.bus == .source)
        for bad in ["clk-out","out0:started","out1:reference-trigger"] {
            requireFailure {try LiveBusCLI.parse(normal+[bad],lead:leader,peer:peer)}
        }
        var trig=normal;trig[7]="trig";trig[9]="1000"
        let (filtered,_)=try checked {try LiveBusCLI.parse(trig+["reject-hf","band300"],lead:leader,peer:peer)}
        precondition(filtered.source.io.reject == .high && filtered.listener.io.bandwidth==300)
        requireFailure {try LiveBusCLI.parse(cmd,lead:leader,peer:leader)}
        let cards=[leader,peer].map {id -> FleetDevice in
            var d=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,detail:"",version:353)
            d.supportsLiveBus=true;d.liveRefAvailable=true;d.front=plan.source.io.frontPreset
            return d
        }
        let owner=FleetCoordinator()
        let booking=FleetCoordinator.Operation.sharedReference(leader,peer)
        var bad=cards;bad[1].supportsLiveBus=false
        requireFailure {try owner.begin(booking,inventory:bad)}
        bad=cards;bad[0].front=filtered.source.io.frontPreset
        requireFailure {try owner.begin(booking,inventory:bad)}
        let lease=try checked {try owner.begin(booking,inventory:cards)}
        precondition(lease.devices==[leader,peer] && lease.trigger==leader.switchID)
        requireFailure {try owner.begin(.liveReference,on:leader,inventory:cards)}
        requireFailure {try owner.begin(.reset,on:peer,inventory:cards)}
        owner.finish(lease)
        let frame=try checked {try BusMock.pair(plan,1,after:nil)}
        precondition(frame.intervalErrors.isEmpty && frame.listenerLeadUS==450)
        for delta in -1...1 {
            let next=try checked {try BusMock.pair(plan,2,after:frame.anchor,drift:delta)}
            precondition(next.intervalErrors==[delta])
        }
        for delta in [-2,2,156_250_000] {requireFailure {try BusMock.pair(plan,2,after:frame.anchor,drift:delta)}}
        for fault in 1...4 {requireFailure {try BusMock.pair(plan,2,after:frame.anchor,damage:fault)}}
        requireFailure {try BusMock.pair(plan,3,after:frame.anchor)}
        requireFailure {try BusMock.pair(plan,2,after:frame.anchor,hit:false,damage:5)}
        let quiet=try checked {try BusMock.pair(plan,2,after:frame.anchor,hit:false)}
        precondition(!quiet.hit && quiet.sequence==1)
        let final=try checked {try BusMock.pair(plan,3,after:quiet.anchor)}
        precondition(final.intervalErrors==[0])
        let ex=LiveBusExchange(plan,parent:StreamStop()) {f in
            precondition(f.tx.ordinal==f.sequence+9 && f.rx.ordinal==f.sequence+63)
            return f.sequence<40
        }
        let workers=DispatchGroup()
        // On the actual rig an edge cannot reach RX until TX has
        // consumed its grant and enabled the output. Model that ordering.
        let edge=DispatchSemaphore(value:0)
        for lead in [true,false] {
            workers.enter()
            let worker=Thread {
                defer {workers.leave()}
                let s=lead ? plan.source:plan.listener
                do {
                    var ptr=PXIeLiveRefControl()
                    let joined=try ex.join(s)
                    precondition(joined)
                    for j in 1...40 {
                        let (f,stamp)=try BusMock.make(s,j,source:lead)
                        if lead {
                            let granted=try ex.permit(f.ordinal,&ptr)
                            precondition(granted && PXIeLiveBusPermit(&ptr)==f.ordinal)
                            precondition(PXIeLiveBusPeerOrdinal(&ptr)==stamp.peerOrdinal)
                            edge.signal()
                        } else {
                            try withUnsafePointer(to:stamp) {p in
                                try ex.poll(s,p,ordinal:f.ordinal,previous:UInt32(f.ordinal-1))
                                try ex.poll(s,p,ordinal:f.ordinal,previous:UInt32(f.ordinal-1))
                            }
                            precondition(edge.wait(timeout:.now()+1) == .success)
                        }
                        let keep=try ex.accept(f,stamp)
                        precondition(keep==(j<40),"Unexpected termination on arm \(j), failure: \(String(describing:ex.failure))")
                    }
                } catch {ex.abort(s.id,error)}
            }
            worker.start()
        }
        precondition(workers.wait(timeout:.now()+8) == .success && ex.failure==nil)
        print("Live bus: 40 concurrent RX-first grants and paired ACKs, clock drift, invalid routes and leases passed")
    }
}
