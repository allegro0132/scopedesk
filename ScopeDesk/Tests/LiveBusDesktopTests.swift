import Foundation

/// Inject actual receipt layouts at the two independent drain boundaries.
/// The tests never open DriverKit or scan PCI devices.
enum BusMock {
    static func trace(_ s:LiveRefSettings,_ phase:Double)->Data {
        var data=Data(count:s.points*4)
        data.withUnsafeMutableBytes {(p:UnsafeMutableRawBufferPointer) in
            for i in 0..<s.points {
                let x=Double(i-s.visibleBefore)*0.005
                let start=8*(i/2)+2*(i%2)
                let a=Int16(170*sin(x+phase))*64
                let b=Int16(40-110*sin(x*1.8+phase-0.2))*64
                p.storeBytes(of:a.littleEndian,toByteOffset:start,as:Int16.self)
                p.storeBytes(of:b.littleEndian,toByteOffset:start+4,as:Int16.self)
            }
        }
        return data
    }
    static func make(_ s:LiveRefSettings,_ seq:Int,source:Bool,hit:Bool=true,
                     drift:Int=0,previousHit:UInt64?=nil,cancel:Bool=false,late:Bool=false)throws->(LiveRefFrame,PXIeLiveBusStamp) {
        let i=seq+(source ? 9:63)
        let base=UInt64(seq)*1_000_000
        var h=[UInt64](repeating:0,count:32)
        h[4]=2500
        var t=PXIeLiveRefTrailer()
        t.ordinal=UInt32(i);t.firstOrdinal=UInt32(i-seq+1)
        t.leaseFirst=t.firstOrdinal;t.leaseBeganUS=1
        t.beganUS=base+(source ? 600:1)
        t.armedUS=base+(source ? 1100:300)
        // RX must be stopped and its frame published before TX closes.
        let quietLead:UInt64 = !hit && !source && !late ? 2300:0
        t.observedUS=base+3600-quietLead;t.capturedUS=base+4500-quietLead
        t.readUS=base+5000-quietLead;t.publishedUS=base+5500-quietLead
        if cancel {h[21]=1}
        else if !hit && source {h[21]=2}
        let cycle=try LiveRefCycle(t,first:Int(t.firstOrdinal),ordinal:i)
        let tick=UInt64(i*156_250_000+drift)
        let previous=seq==1 ? 0:UInt64((i-1)*156_250_000)
        h[14]=previousHit ?? previous;h[15]=hit ? tick:0
        let timing=hit ? AnalogTiming(digitalStart:tick-512,reference:tick):nil
        let scales=(0...1).map {
            CenteredLevels.Scale(input:$0,columns:[2*$0,2*$0+1],offsetDAC:0x8000,mvPerCode:1,zeroMV:0)
        }
        let f=LiveRefFrame(settings:s,ordinal:i,scales:scales,activeMV:40,rearmMV:65,timing:timing,
                header:h,bytes:hit ? (seq==1 ? trace(s,source ? 0.2:0.85):Data(count:s.points*4)):Data(),cycle:cycle)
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
        let b=try make(plan.listener,seq,source:false,hit:damage==4 ? !hit:hit,drift:drift,previousHit:p?.rxTick,late:damage==5)
        if damage==1 {a.1.peerOrdinal+=1}
        if damage==2 {a.1.peerReadyUS+=1}
        if damage==3 {a.1.enabledUS=a.1.peerReadyUS-1}
        return try LiveBusFrame(plan:plan,source:a.0,listener:b.0,sent:a.1,received:b.1,after:p)
    }
}
extension FleetDesktopTests {
    static func sharedConsole(_ leader:FleetBinding) async throws ->DeskFleetConsole {
        let peer=FleetBinding(switchID:77,controller:78,port:10,registryID:457,serviceID:274,bdf:"36:0:0")
        let setup=LiveRefSettings(id:leader,input:1,rising:false,steps:16,points:4096,hold:true,batch:true,quarter:2)
        let plan=try LiveBusPlan(setup,listener:peer)
        let cards=plan.devices.map {id -> FleetDevice in
            var d=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,detail:"",version:354)
            d.supportsLiveBus=true;d.liveRefAvailable=true;d.front=setup.io.frontPreset
            d.supportsInternalCal=true;d.supportsClockCheck=true
            return d
        }
        let panel=DeskFleetConsole(inventory:{_ in cards},prepare:{_ in fatalError("No hardware operation")})
        await panel.refresh()
        let rx=DeskLiveReceiver(leader),stop=StreamStop()
        rx.listenerID=peer
        precondition(rx.canShare(panel))
        rx.selectConnector(3)
        precondition(!rx.canShare(panel))
        rx.selectConnector(1)
        rx.io.clockOut=true
        precondition(!rx.canShare(panel))
        rx.io.clockOut=false
        try await panel.ownReference(leader,stop:stop,bus:plan)
        precondition(panel.reserved==Set(plan.devices) && panel.liveSources[peer]==leader && !rx.canShare(panel))
        do {try await panel.ownReference(peer,stop:StreamStop());fatalError("Listener claimed")}
        catch {}
        panel.stopAll()
        precondition(stop.requested)
        await panel.endReference(leader,stop:stop)
        precondition(panel.reserved.isEmpty && panel.liveSources.isEmpty && rx.canShare(panel))
        return panel
    }
    static func quietBus(_ plan:LiveBusPlan,cancel:Bool)throws {
        let done=DispatchGroup(),armed=DispatchSemaphore(value:0)
        let stop=StreamStop()
        let link=LiveBusExchange(plan,parent:stop) {f in
            precondition(!f.hit && f.cancelled==cancel && f.sequence==0)
            return f.tx.ordinal<12 && !cancel
        }
        for leader in [false,true] {
            done.enter()
            let worker=Thread {
                defer {done.leave()}
                let s=leader ? plan.source:plan.listener
                do {
                    let joined=try link.join(s)
                    precondition(joined)
                    var ctrl=PXIeLiveRefControl()
                    for n in 1...(cancel ? 1:3) {
                        let (frame,proof)=try BusMock.make(s,n,source:leader,hit:false,previousHit:0,cancel:cancel)
                        let old=UInt32(frame.ordinal-1)
                        if leader {
                            let granted=try link.permit(frame.ordinal,&ctrl)
                            precondition(granted && PXIeLiveBusClosed(&ctrl)<frame.ordinal)
                            if cancel {stop.request()}
                            armed.signal()
                            let deadline=DispatchTime.now()+(.milliseconds(200))
                            while !link.stop.requested && PXIeLiveBusClosed(&ctrl) != frame.ordinal {
                                try withUnsafePointer(to:proof) {p in
                                    try link.poll(s,p,ordinal:frame.ordinal,previous:old,control:&ctrl)
                                }
                                precondition(DispatchTime.now()<deadline)
                                Thread.sleep(forTimeInterval:0.0001)
                            }
                            precondition(link.stop.requested==cancel)
                        } else {
                            try withUnsafePointer(to:proof) {p in
                                try link.poll(s,p,ordinal:frame.ordinal,previous:old)
                                precondition(armed.wait(timeout:.now()+1) == .success)
                                try link.poll(s,p,ordinal:frame.ordinal,previous:old)
                            }
                            precondition(link.listenerStop.requested==cancel)
                        }
                        let again=try link.accept(frame,proof)
                        precondition(again==(!cancel && n<3),"Quiet arm \(n), cancel \(cancel), failure \(String(describing:link.failure))")
                    }
                } catch {link.abort(s.id,error)}
            }
            worker.start()
        }
        precondition(done.wait(timeout:.now()+4) == .success && link.failure==nil)
    }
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
        var memory=LiveBusHistory(plan)
        try memory.append(frame,seconds:1)
        try memory.append(quiet,seconds:2)
        try memory.append(final,seconds:3)
        precondition(memory.source.waits==1 && memory.listener.waits==1 && memory.comparisons==1)
        let fit=try LiveRefPresentation(frame.source,enabled:false,calibration:nil,prior:[],
                                       pair:memory,peerCal:nil,train:false)
        let csv=try fit.csv().split(separator:"\n")
        precondition(fit.listener?.frame.ordinal==64 && csv.count==4097)
        precondition(csv[0]=="P9_time_ns,P9_CH0_mV,P9_CH1_mV,P10_time_ns,P10_CH0_mV,P10_CH1_mV,P9_REF_ticks,P10_REF_ticks")
        precondition(csv[1].split(separator:",").count==8 && csv[1].hasSuffix(",1562500000,10000000000"))
        var latest=final
        for j in 4...42 {
            latest=try BusMock.pair(plan,j,after:latest.anchor)
            try memory.append(latest,seconds:Double(j))
        }
        precondition(memory.source.frames.count==32 && memory.listener.frames.count==32 && memory.listener.hits==41)
        precondition(memory.other(frame.source)==nil && memory.other(latest.source)?.reference==latest.listener.reference)
        requireFailure {try LiveRefPresentation(frame.source,enabled:false,calibration:nil,prior:[],
                                               pair:memory,peerCal:nil,train:false)}
        requireFailure {try memory.append(latest,seconds:43)}
        precondition(memory.source.attempts==42 && memory.listener.attempts==42)
        try quietBus(plan,cancel:false)
        try quietBus(plan,cancel:true)
        print("Backplane: verified RX publication before TX release on 3 idle waits and STOP")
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
