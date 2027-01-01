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
                     drift:Int=0,previousHit:UInt64?=nil,cancel:Bool=false,late:Bool=false,code:UInt64=95,
                     discarded:Bool=false)throws->(LiveRefFrame,PXIeLiveBusStamp) {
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
        // At 50% pretrigger a 16k record needs 4096 groups plus room
        // for TDC borrowing. The older 512 tick fixture yields only 4095.
        let origin=tick-UInt64(s.points>4096 ? s.points/8:512)
        if hit {h[16]=(2<<61)|origin;h[30]=1}
        if discarded {
            precondition(!hit && !s.diagnostic)
            h[6]=0x7d7f<<32;h[7]=0x100000005;h[23]=0x300000001
            h[22]=UInt64(PXIeLiveRefStopTag)<<32|2510;h[29]=2048;h[30]=1
        }
        let timing=hit ? (source ? AnalogTiming(start:origin,reference:tick,fine:(tick<<12)|code,
                          bounds:70...170,divisor:1):AnalogTiming(digitalStart:origin,reference:tick)):nil
        let scales=(0...1).map {
            CenteredLevels.Scale(input:$0,columns:[2*$0,2*$0+1],offsetDAC:0x8000,mvPerCode:1,zeroMV:0)
        }
        let f=LiveRefFrame(settings:s,ordinal:i,scales:scales,activeMV:40,rearmMV:s.rising ? 15:65,timing:timing,
                header:h,bytes:hit ? (seq==1 ? trace(s,source ? 0.2:0.85):Data(count:s.points*4)):Data(),cycle:cycle,
                tableSHA256:String(repeating:source ? "a":"b",count:64))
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
                     hit:Bool=true,drift:Int=0,damage:Int=0,code:UInt64=95)throws->LiveBusFrame {
        var a=try make(plan.source,seq,source:true,hit:hit,previousHit:p?.txTick,code:code)
        let b=try make(plan.listener,seq,source:false,hit:damage==4 ? !hit:hit,drift:drift,previousHit:p?.rxTick,late:damage==5)
        if damage==1 {a.1.peerOrdinal+=1}
        if damage==2 {a.1.peerReadyUS+=1}
        if damage==3 {a.1.enabledUS=a.1.peerReadyUS-1}
        return try LiveBusFrame(plan:plan,source:a.0,listener:b.0,sent:a.1,received:b.1,after:p)
    }
}
extension FleetDesktopTests {
    static func digitalMargin(_ normal:LiveBusPlan)throws {
        let plan=try LivePilot.plan(normal.source.id,normal.listener.id,mode:.stability,band:20)
        precondition(plan.source.diagnostic && plan.source.points==4096 && plan.source.input==1 &&
                     !plan.source.rising && plan.source.steps==16 && !plan.source.io.drives)
        var first:Int64?
        for stable in [false,true] {
            let group=LivePilot.Batch(plan,mode:.stability)
            var prior:LiveBusFrame.Anchor?
            for i in 1...128 {
                let offset=stable ? 0:(i==65 || i==66 || i==111 ? 1:0)
                let a=try BusMock.make(plan.source,i,source:true,previousHit:prior?.txTick)
                let b=try BusMock.make(plan.listener,i,source:false,drift:offset,previousHit:prior?.rxTick)
                let pair=try LiveBusFrame(plan:plan,source:a.0,listener:b.0,sent:a.1,received:b.1,after:i==65 ? nil:prior)
                precondition(group.receive(pair) == !i.isMultiple(of:64))
                prior=pair.anchor
            }
            let r=group.result
            precondition(r.epochs.count==128 && r.rows.isEmpty && r.failure==nil)
            first=first ?? r.epochs.first
            let result=try LivePilot.Stability(r.epochs,trial:stable,initial:first!)
            precondition(result.constant==stable && result.changes==(stable ? 0:4))
            precondition(result.minority==(stable ? 0:3) && result.receiverRequestPS==(stable ? 100:0))
            precondition(result.ticksFromFirst.count==128 && result.ticksFromFirst[64]==(stable ? 0:1))
        }
        for n in [0,1,64,127,129] {
            requireFailure {try LivePilot.Stability(Array(repeating:0,count:n),trial:false,initial:0)}
        }
        for value in [Int64.min,-2,2,Int64.max] {
            var samples=[Int64](repeating:0,count:128)
            samples[99]=value
            requireFailure {try LivePilot.Stability(samples,trial:true,initial:0)}
            requireFailure {try LivePilot.Stability(Array(repeating:0,count:128),trial:false,initial:value)}
        }
        print("Backplane stability · 128 consecutive events per state, trial, split at the batch boundary and range checks passed")
    }
    static func compareSharedTiming(_ plan:LiveBusPlan,_ frame:LiveBusFrame)throws {
        guard let origin=LiveBusTiming.Origin(frame.source,frame.listener),
              let preset=plan.source.io.frontPreset else {fatalError("missing timing")}
        precondition(origin.finePS == -100)
        func reference(_ epoch:Int64,_ skip:Int=0,_ sourceTable:String?=nil)->LiveBusTiming.Calibration {
            .init(source:plan.source.id,listener:plan.listener.id,sourceOrdinal:skip,listenerOrdinal:1,
                  sourceTable:sourceTable ?? frame.source.tableSHA256!,listenerTable:frame.listener.tableSHA256!,
                  preset:preset,epoch:epoch,delayPS:1205,hz:100e6,residualPS:5)
        }
        typealias BP=LiveBusTiming.Backplane
        for tick:Int64 in [-(1<<60),0,1<<60] {
            let ref=BP(firstTick:tick,fractionalPS:1729.25,triggerTick:tick+18)!
            precondition(ref.coarsePS==113470.75)
            precondition(ref.offset(epoch:tick+18,finePS:-100)==113570.75)
            precondition(ref.offset(epoch:tick+17,finePS:0)==107070.75)
            precondition(ref.offset(epoch:tick+19,finePS:0)==119870.75)
            for bad:Int64 in [tick+20,tick+16,.min,.max] {precondition(ref.offset(epoch:bad,finePS:0)==nil)}
            for bad in [Double.nan,.infinity,-401,6001] {precondition(ref.offset(epoch:tick+18,finePS:bad)==nil)}
            for bad:Int64 in [tick-1,tick+33,.min,.max] {
                precondition(BP(firstTick:tick,fractionalPS:1729,triggerTick:bad)==nil)
            }
        }
        let pulse=BP(firstTick:origin.epoch-18,fractionalPS:1729,triggerTick:origin.epoch)!
        func aligned(_ ordinal:Int=0,_ sourceTable:String?=nil,_ residual:Double=5)->LiveBusTiming.ClockReference {
            .init(source:plan.source.id,listener:plan.listener.id,sourceOrdinal:ordinal,listenerOrdinal:1,
                  sourceTable:sourceTable ?? frame.source.tableSHA256!,listenerTable:frame.listener.tableSHA256!,
                  preset:preset,alignment:pulse,residualPS:residual)
        }
        for code:UInt64 in [0,69,70,170,171,255] {
            let sample=try BusMock.pair(plan,1,after:nil,code:code)
            let ok=(70...170).contains(code)
            let now=LiveBusTiming.Origin(sample.source,sample.listener)!
            let t=LiveBusTiming(sample.source,sample.listener,baseline:origin,
                                calibration:reference(origin.epoch),clock:aligned())!
            precondition(t.fineInRange==ok && t.firstFineInRange && t.deltaTicks==0)
            precondition((t.relativePS != nil)==ok && (t.commonPS != nil)==ok && (t.backplanePS != nil)==ok)
            let next=LiveBusTiming(frame.source,frame.listener,baseline:now,
                                   calibration:reference(origin.epoch),clock:aligned())!
            precondition(next.fineInRange && next.firstFineInRange==ok && (next.relativePS != nil)==ok)
            precondition(next.commonPS != nil && next.backplanePS != nil)
            if code==171 {
                var clipped=LiveBusHistory(plan,calibration:reference(origin.epoch),clock:aligned())
                try clipped.append(sample,seconds:1)
                let display=try LiveRefPresentation(sample.source,enabled:false,calibration:nil,prior:[],
                                                    pair:clipped,peerCal:nil,train:false)
                let csv=try display.csv().split(separator:"\n")
                precondition(clipped.alignedSegments==0 && csv[0].hasSuffix("_relative_change_ps"))
                precondition(csv[1].hasSuffix(",0,") && csv.count==sample.source.points+1)
            }
        }
        for bad in [aligned(frame.source.ordinal),aligned(0,"wrong"),aligned(0,nil,-13)] {
            precondition(bad.offset(origin,frame.source,frame.listener)==nil)
            var fallback=LiveBusHistory(plan,calibration:nil,clock:bad)
            try fallback.append(frame,seconds:1)
            precondition(fallback.alignedSegments==0 && fallback.source.hits>0)
        }
        var track=LiveBusHistory(plan,calibration:nil,clock:aligned())
        try track.append(frame,seconds:1)
        let alignedFrame=try LiveRefPresentation(frame.source,enabled:false,calibration:nil,prior:[],
                                                pair:track,peerCal:nil,train:false)
        precondition(track.alignedSegments==track.source.hits && track.alignedSegments>0)
        var pointer=LiveRefCursor()
        let tx=plan.source.id,rx=plan.listener.id
        pointer.hover(on:tx,peer:rx,at:0.45)
        precondition(pointer.position(on:rx,pairedWith:nil)==nil)
        precondition(pointer.position(on:rx,pairedWith:tx)==0.45)
        pointer.hover(on:rx,peer:tx,at:0.6)
        pointer.hover(on:tx,peer:rx,at:nil)
        precondition(pointer.position(on:tx,pairedWith:rx)==0.6)
        for bad in [Double.nan,-0.1,.infinity,1.01] {
            pointer.hover(on:rx,peer:tx,at:bad)
            precondition(pointer.position(on:tx,pairedWith:rx)==nil)
            pointer.hover(on:rx,peer:tx,at:0.9)
        }
        let dt=alignedFrame.timing!.offset(.backplane)!
        precondition(dt==113571 && alignedFrame.timing?.commonPS==nil)
        for zoom in [1,4,16,64,256] {
            let a=LiveRefAxis(plan.source,frame:frame.source,zoom:zoom)
            let b=LiveRefAxis(plan.listener,frame:frame.listener,zoom:zoom,offsetPS:dt,leader:a)
            for x in [0.0,0.25,0.5,0.75,1.0] {precondition(abs(a.timeNS(x)-b.timeNS(x))<1e-9)}
            precondition(abs(b.tickNS(frame.listener.points/2)-113.571)<1e-9)
            for k in 0...128 {
                let x=Double(k)/128
                pointer.hover(on:tx,peer:rx,at:x)
                guard let pos=pointer.position(on:rx,pairedWith:tx) else {fatalError("missing linked cursor")}
                if let i=b.visibleSample(pos,count:frame.listener.points) {
                    precondition(abs(b.tickNS(i)-a.timeNS(x))<=0.200001)
                } else {
                    precondition(a.timeNS(x)<=b.tickNS(0) || a.timeNS(x)>=b.tickNS(frame.listener.points-1))
                }
            }
        }
        let exported=try alignedFrame.csv().split(separator:"\n")
        let refRow=exported[1+frame.listener.points/2].split(separator:",")
        precondition(exported[0].hasSuffix(",P10_internal_REF_offset_ps,P10_backplane_ns"))
        precondition(refRow.count==12 && Double(refRow[3])==0 && Double(refRow[11])==113.571)
        let profile=reference(origin.epoch)
        for delta in -1...1 {
            let f=try BusMock.pair(plan,2,after:frame.anchor,drift:delta)
            let t=LiveBusTiming(f.source,f.listener,baseline:origin,calibration:profile)!
            let elapsed=Double(delta)*6400
            precondition(t.relativePS==elapsed && t.commonPS==elapsed+1305)
            for zoom in [1,4,16,64,256] {
                let a=LiveRefAxis(plan.source,frame:f.source,zoom:zoom)
                let b=LiveRefAxis(plan.listener,frame:f.listener,zoom:zoom,offsetPS:t.commonPS,leader:a)
                for x in [0.0,0.25,0.5,0.75,1.0] {precondition(abs(a.timeNS(x)-b.timeNS(x))<1e-9)}
                let k=f.listener.points/2
                precondition(abs(b.tickNS(k)-f.listener.timeNS(k)-t.commonPS!/1000)<1e-8)
                if zoom==1 {precondition(b.visibleSample(delta<0 ? 1:0,count:f.listener.points)==nil)}
            }
        }
        for cal in [reference(origin.epoch,frame.source.ordinal),reference(origin.epoch,0,"invalid"),
                    reference(origin.epoch+2),reference(Int64.min)] {
            precondition(cal.offset(origin,frame.source,frame.listener)==nil)
        }
        var history=LiveBusHistory(plan,calibration:profile)
        try history.append(frame,seconds:1)
        let second=try BusMock.pair(plan,2,after:frame.anchor,drift:1)
        try history.append(second,seconds:2)
        let fit=try LiveRefPresentation(second.source,enabled:false,calibration:nil,prior:[],
                                       pair:history,peerCal:nil,train:false)
        let csv=try fit.csv().split(separator:"\n")
        precondition(csv[0].hasSuffix(",pilot_Hz,P10_CH1_to_P9_CH0_offset_ps,P10_pilot_branch0_ns"))
        let row=csv[1+second.listener.points/2].split(separator:",")
        precondition(row.count==13 && Double(row[3])==0 && Double(row[9])==6400 && Double(row[12])==7.705)
        var prior=second
        for n in 3...40 {
            let next=try BusMock.pair(plan,n,after:prior.anchor,drift:1)
            try history.append(next,seconds:Double(n));prior=next
        }
        precondition(history.tickChanges==1 && history.first?.epoch==origin.epoch && history.source.frames.count==32)
        let slipped=try BusMock.pair(plan,41,after:prior.anchor,drift:2)
        try history.append(slipped,seconds:41)
        let t=LiveBusTiming(slipped.source,slipped.listener,baseline:history.first,calibration:profile)
        precondition(t?.deltaTicks==2 && t?.commonPS==nil && t?.relativePS==nil && history.tickChanges==2)
        // Both cards share one policy. The pair stops with its records in place.
        var fill=LiveBusHistory(plan,calibration:nil,policy:.fill),last=frame
        try fill.append(frame,seconds:1)
        for n in 2...LiveRefHistory.paired {
            precondition(!fill.source.full && !fill.listener.full)
            let next=try BusMock.pair(plan,n,after:last.anchor,drift:0)
            try fill.append(next,seconds:Double(n));last=next
        }
        precondition(fill.source.full && fill.listener.full && fill.source.frames.first?.reference==frame.source.reference)
        precondition(!history.source.full && history.source.policy == .circular)
        print("Receiver timing · signed TDC, 3 tick offsets, 5 zooms, calibration lifetime, rollover, CSV and stale channels passed")
    }
    static func sharedPhasePilot(_ leader:FleetBinding,_ peer:FleetBinding)throws {
        let setup=try LivePilot.plan(leader,peer,mode:.board,band:20)
        let passive=try LivePilot.plan(leader,peer,mode:.external,band:175)
        let initial=try LivePilot.plan(leader,peer,mode:.prepare,band:20)
        let internalClock=try LivePilot.plan(leader,peer,mode:.detector,band:20)
        precondition(internalClock.source.diagnostic && internalClock.source.points==4096 &&
            internalClock.source.input==1 && !internalClock.source.rising && internalClock.source.steps==16 &&
            !internalClock.source.io.drives && !internalClock.listener.io.drives &&
            internalClock.source.io.key==0x53ac0000 && internalClock.listener.io.key==0x53ca0000)
        for band in [175,300] {
            let paired=try LivePilot.plan(leader,peer,mode:.detector,band:band)
            precondition(paired.source.io.bandwidth==band && paired.listener.io.bandwidth==band)
            precondition(!paired.source.io.drives && !paired.listener.io.drives && paired.source.diagnostic)
        }
        for bad in [0,100,500] {requireFailure {try LivePilot.plan(leader,peer,mode:.detector,band:bad)}}
        precondition(setup.source.io.key==PXIeLivePilotRoute && setup.source.io.clockOut)
        precondition(!setup.listener.io.drives && !passive.source.io.drives && !initial.source.io.drives)
        requireFailure {try LivePilot.plan(leader,peer,mode:.board,band:175)}
        requireFailure {try LiveBusPlan(setup.source,listener:peer)}
        for m in 0..<7 {
            var s=setup.source
            switch m {
            case 0:s=LiveRefSettings(id:leader,input:0,rising:true,steps:61,points:65536,hold:true,batch:true,
                                    quarter:2,io:setup.source.io)
            case 1:s.quarter=1
            case 2:s.dual=true
            case 3:s.io.clockOut=false
            case 4:s.io.pin=1
            case 5:s.io.clockPilot=false
            default:s.io.event = .reference
            }
            precondition(s.choice==nil)
        }
        func encode(_ s:LiveRefSettings,_ seq:Int,_ lead:Bool,_ period:Double=100000,
                    quiet:Bool=false)throws->(LiveRefFrame,PXIeLiveBusStamp) {
            let (base,stamp)=try BusMock.make(s,seq,source:lead)
            // Fine floor borrows one 800 ps group. An interpolated trigger
            // origin would give an incorrect 100 ps sample displacement.
            let ref=base.reference,start=ref-9000
            let timing=lead ? AnalogTiming(start:start,reference:ref,fine:(ref<<12)|95,bounds:70...170,divisor:1):
                AnalogTiming(digitalStart:start,reference:ref)
            var data=Data(count:4*s.points)
            data.withUnsafeMutableBytes {(p:UnsafeMutableRawBufferPointer) in
                for j in 0..<s.points {
                    let x=Double(j)*400+(lead ? 0:800+1342.25)
                    let phase=x*(2*Double.pi/period)+Double(seq)
                    let y=quiet ? Int16(0):Int16((127+160*cos(phase)+0.75*sin(Double(j)*0.83)).rounded())*64
                    p.storeBytes(of:y.littleEndian,toByteOffset:8*(j/2)+2*(j%2)+(lead ? 0:4),as:Int16.self)
                }
            }
            var h=base.header;h[16]=(2<<61)|start
            let f=LiveRefFrame(settings:s,ordinal:base.ordinal,scales:base.scales,activeMV:150,rearmMV:125,
                               timing:timing,header:h,bytes:data,cycle:base.cycle)
            return (f,stamp)
        }
        var rows=[SharedClockPilot.Reading]()
        var prior:LiveBusFrame.Anchor?
        for i in 1...4 {
            let a=try encode(setup.source,i,true)
            let b=try encode(setup.listener,i,false)
            let frame=try LiveBusFrame(plan:setup,source:a.0,listener:b.0,sent:a.1,received:b.1,after:prior)
            prior=frame.anchor
            rows.append(try LivePilot.read(frame,plan:setup,mode:.board))
            requireFailure {try LivePilot.read(frame,plan:passive,mode:.external)}
            requireFailure {try LivePilot.read(frame,plan:setup,mode:.prepare)}
        }
        let measurement=try SharedClockPilot.Evidence(rows)
        precondition(abs(measurement.measurement.delayPS-1342.25)<6)
        for band in [20,175,300] {
            let weak=try LivePilot.plan(leader,peer,mode:.weak,band:band)
            let key=pxieLiveStepPilotKey(UInt32(band))
            precondition(weak.source.io.key==key && pxieLiveStepPilot(key)==1)
            precondition(!weak.source.io.drives && !weak.listener.io.drives && weak.source.diagnostic)
            precondition(weak.source.input==1 && weak.source.steps==16 && !weak.source.rising)
            precondition(!weak.listener.diagnostic && !weak.listener.io.stepPilot)
            requireFailure {try LiveBusPlan(weak.source,listener:peer)}
            for m in 0..<8 {
                var s=weak.source
                switch m {
                case 0:s=LiveRefSettings(id:leader,input:0,rising:false,steps:16,points:65536,
                        diagnostic:true,batch:true,quarter:2,io:weak.source.io)
                case 1:s.quarter=1
                case 2:s.dual=true
                case 3:s.io.clockOut=true
                case 4:s.io.pin=1
                case 5:s.io.clockPilot=true
                case 6:s.hold=true;s.diagnostic=false
                default:s.io.event = .reference
                }
                precondition(s.choice==nil)
            }
        }
        let weak=try LivePilot.plan(leader,peer,mode:.weak,band:20)
        for quiet in [false,true] {
            let test=LivePilot.Batch(weak,mode:quiet ? .stepOpen:.weak)
            var last:LiveBusFrame.Anchor?
            for seq in 1...128 {
                let a=try encode(weak.source,seq,true,10000,quiet:quiet)
                let b=try encode(weak.listener,seq,false,10000,quiet:quiet)
                let frame=try LiveBusFrame(plan:weak,source:a.0,listener:b.0,sent:a.1,received:b.1,after:seq==65 ? nil:last)
                if seq==65,let prev=last {
                    try frame.verifyBoundary(after:prev)
                    let wrong=LiveBusFrame.Anchor(ordinal:prev.ordinal,peerOrdinal:prev.peerOrdinal,
                        sequence:prev.sequence,txTick:prev.txTick,rxTick:prev.rxTick-1,txExit:prev.txExit,rxExit:prev.rxExit)
                    requireFailure {try frame.verifyBoundary(after:wrong)}
                    let duplicate=LivePilot.Batch(weak,mode:.weak)
                    precondition(duplicate.receive(frame) != quiet)
                    precondition(!duplicate.receive(frame) && duplicate.result.failure != nil)
                }
                let more=test.receive(frame)
                if let failure=test.result.failure {throw failure}
                precondition(more == !seq.isMultiple(of:64))
                last=frame.anchor
            }
            let result=test.result
            precondition(result.count==128 && test.batches==2 && result.weakInputs==(quiet ? 128:0))
            if quiet {requireFailure {try result.evidence()}}
            else {
                let fit=try result.evidence()
                precondition(abs(fit.measurement.delayPS-1342.25)<4)
            }
        }
        print("Live shared phase · 256 paired open / 100 MHz records, two bounded transfers, signed group floor and 10 MHz output passed")
    }
    static func sharedConsole(_ leader:FleetBinding,centered:Bool=false) async throws ->DeskFleetConsole {
        let peer=FleetBinding(switchID:77,controller:78,port:10,registryID:457,serviceID:274,bdf:"36:0:0")
        let setup=LiveRefSettings(id:leader,input:1,rising:false,steps:16,points:4096,hold:true,batch:true,quarter:2)
        let plan=try LiveBusPlan(setup,listener:peer)
        let cards=plan.devices.map {id -> FleetDevice in
            var d=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,detail:"",version:356)
            d.supportsLiveBus=true;d.liveRefAvailable=true;d.front=setup.io.frontPreset
            d.supportsInternalCal=true;d.supportsClockCheck = !centered
            d.supportsClockDetector=true
            d.supportsLivePhase=true;d.supportsLivePilot=true;d.supportsStepPilot=true
            if centered {d.livePhaseRole=id==leader ? 1:2;d.livePhaseStep=1;d.livePhaseSessionUS=7780}
            return d
        }
        let panel=DeskFleetConsole(inventory:{_ in cards},prepare:{_ in fatalError("No hardware operation")})
        await panel.refresh()
        let rx=DeskLiveReceiver(leader),stop=StreamStop()
        rx.listenerID=peer
        precondition(rx.canShare(panel))
        precondition((rx.normalAfterAlignment(panel) != nil) != centered)
        if !centered {
            guard let frozen=rx.normalAfterAlignment(panel) else {fatalError("no aligned launch")}
            precondition(frozen==rx.busPlan && frozen.devices==[leader,peer] && !frozen.source.diagnostic)
            rx.points=65536
            rx.pilot(panel,.detector,expected:peer,thenNormal:frozen)
            precondition(!rx.running && !rx.pendingNormal && rx.message != nil)
            rx.points=frozen.source.points
            rx.pilot(panel,.detector,expected:leader,thenNormal:frozen)
            precondition(!rx.running && !rx.pendingNormal)
            rx.dual=true
            precondition(rx.normalAfterAlignment(panel)?.source.dual==true)
            rx.dual=false
            rx.listenerID=nil
            precondition(rx.normalAfterAlignment(panel)==nil)
            rx.listenerID=peer
            precondition(rx.normalAfterAlignment(panel)==frozen)
        }
        precondition((rx.pilotPlan(panel,.prepare) != nil) != centered)
        precondition((rx.pilotPlan(panel,.board) != nil)==centered)
        precondition((rx.pilotPlan(panel,.home) != nil)==centered)
        if centered {
            try LivePilot.validate(cards[0],cards[1],.weak)
            var other=cards[1];other.supportsStepPilot=false
            requireFailure {try LivePilot.validate(cards[0],other,.weak)}
            other.livePhaseSessionUS+=1
            requireFailure {try LivePilot.validate(cards[0],other,.board)}
            requireFailure {try LivePilot.validate(cards[1],cards[0],.board)}
        }
        rx.selectConnector(3)
        precondition(!rx.canShare(panel) && rx.normalAfterAlignment(panel)==nil)
        rx.selectConnector(1)
        rx.io.clockOut=true
        precondition(!rx.canShare(panel) && rx.normalAfterAlignment(panel)==nil)
        rx.io.clockOut=false
        try await panel.ownReference(leader,stop:stop,bus:plan)
        precondition(rx.normalAfterAlignment(panel)==nil)
        precondition(panel.reserved==Set(plan.devices) && panel.liveSources[peer]==leader && !rx.canShare(panel))
        do {try await panel.ownReference(peer,stop:StreamStop());fatalError("Listener claimed")}
        catch {}
        panel.stopAll()
        precondition(stop.requested)
        await panel.endReference(leader,stop:stop)
        precondition(panel.reserved.isEmpty && panel.liveSources.isEmpty && rx.canShare(panel))
        return panel
    }
    static func stoppedReaders(_ trial:LiveBusPlan)throws {
        let done=DispatchGroup(),permitted=DispatchSemaphore(value:0)
        let passive=trial.passiveReadout
        let hits=passive ? [2,5,6,8,10]:[1,2,3,4,5]
        let link=LiveBusExchange(trial,parent:StreamStop(),overlap:true,traceDMA:true,gated:true) { frame in
            precondition(frame.hit ? frame.dmaOverlapUS==70:frame.dmaOverlapUS==nil)
            if passive && frame.tx.ordinal==16 {
                precondition(frame.discardedAtStop && !frame.hit && frame.sequence==3 &&
                             frame.sourceDiscarded==1 && frame.listenerDiscarded==1 &&
                             frame.source.transfer!.releasedUS>0 && frame.listener.transfer!.releasedUS==0)
            }
            if passive && frame.tx.ordinal==17 {precondition(frame.hit && frame.intervalErrors.isEmpty)}
            precondition((frame.source.transfer?.passiveGate==true)==passive)
            return frame.sequence<5
        }
        for leader in [false,true] {
            done.enter()
            let worker=Thread {
                defer {done.leave()}
                let s=leader ? trial.source:trial.listener
                do {
                    let started=try link.join(s)
                    precondition(started)
                    var c=PXIeLiveRefControl()
                    if passive {PXIeLivePairPassiveReads(&c)} else {PXIeLivePairReads(&c)}
                    var last:UInt64=0
                    for n in 1...hits.last! {
                        // RX closes just as the last edge arrives. Only
                        // the completed TX may leave the DMA gate, and
                        // the next complete pair starts a new comparison.
                        let race=passive && n==7
                        let (f,proof)=try BusMock.make(s,n,source:leader,hit:hits.contains(n) || (race && leader),
                                                       previousHit:last,discarded:race && !leader)
                        last=f.lastReference
                        let ordinal=f.ordinal,old=n==1 ? 0:UInt32(ordinal-1)
                        if leader {
                            if n>1 {
                                try link.prepare(ordinal,&c)
                                PXIeLiveRefAcknowledge(&c,old)
                            }
                            let granted=try link.permit(ordinal,&c)
                            precondition(granted)
                            permitted.signal()
                            Thread.sleep(forTimeInterval:0.003)
                        } else {
                            PXIeLiveRefAcknowledge(&c,old)
                            try withUnsafePointer(to:proof) {try link.poll(s,$0,ordinal:ordinal,previous:old)}
                            // The sender cannot park before receiving our state-5 stamp.
                            precondition(permitted.wait(timeout:.now()+1) == .success)
                        }
                        var trace=PXIeLiveDMATrace()
                        trace.ordinal=UInt32(ordinal);trace.entry=s.id.registryID
                        trace.version=UInt32(passive ? PXIeLiveDMAPassiveVersion:PXIeLiveDMAProtocol)
                        let prior=PXIeLiveReadPermit(&c)
                        PXIeLivePark(&trace,prior)
                        try link.parked(s,&trace,ordinal:ordinal,previous:old,control:&c)
                        if !f.hit {
                            precondition(passive && prior<ordinal)
                            if prior>0 {
                                var stale=trace
                                PXIeLivePark(&stale,prior-1)
                                do {
                                    try link.parked(s,&stale,ordinal:ordinal,previous:old,control:&c)
                                    preconditionFailure("Accepted a stale DMA handoff")
                                } catch {}
                                precondition(PXIeLiveReadPermit(&c)==prior)
                            }
                            var empty=f
                            empty.transfer=try LiveBusTransfer(&trace,empty,gated:true,passive:true)
                            let more=try link.accept(empty,proof)
                            precondition(more && PXIeLiveReadPermit(&c)==prior)
                            continue
                        }
                        var h=f.header
                        h[3]=2<<32
                        h[12]=(100<<32)|13
                        var frame=LiveRefFrame(settings:s,ordinal:ordinal,scales:f.scales,activeMV:40,
                            rearmMV:65,timing:f.timing,header:h,bytes:f.bytes,cycle:f.cycle)
                        trace.count=2
                        let sizes=try LiveBusTransfer.sizes(frame)
                        precondition(sizes.count==2)
                        PXIeLivePark(&trace,UInt32(ordinal))
                        for _ in 0..<2 {
                            try link.parked(s,&trace,ordinal:ordinal,previous:old,control:&c)
                            precondition(PXIeLiveReadPermit(&c)==ordinal)
                        }
                        trace.releasedUS=f.cycle!.capturedUS+1
                        let begin=trace.releasedUS+(leader ? 10:15)
                        for i in 0..<2 {
                            let t=begin+UInt64(150*i)
                            let sample=PXIeRollingDMA(issuedUS:t,firstUS:t+20,lastUS:t+60,doneUS:t+90,
                                firstBytes:128,lastBytes:1152,index:UInt32(i),
                                bytes:UInt32(sizes[i]))
                            if i==0 {trace.slots.0=sample;trace.masterUS.0=100}
                            else {trace.slots.1=sample;trace.masterUS.1=100}
                        }
                        for j in 0..<13 {
                            var bad=trace
                            switch j {
                            case 0: bad.version=0
                            case 1: bad.entry=0
                            case 2: bad.ordinal+=1
                            case 3: bad.parked=0
                            case 4: bad.count=9
                            case 5: bad.slots.1.lastBytes=1
                            case 6: bad.slots.0.index=1
                            case 7: bad.slots.0.bytes=8192
                            case 8: bad.slots.1.issuedUS=begin
                            case 9: bad.slots.1.doneUS+=400
                            case 10: bad.masterUS.0=30
                            case 11: bad.masterUS.1=102
                            default: bad.releasedUS=0
                            }
                            do {
                                _=try LiveBusTransfer(&bad,frame,gated:true,passive:passive)
                                preconditionFailure("Accepted bad DMA receipt")
                            } catch {}
                        }
                        frame.transfer=try LiveBusTransfer(&trace,frame,gated:true,passive:passive)
                        let more=try link.accept(frame,proof)
                        precondition(more==(n<hits.last!))
                    }
                } catch {link.abort(s.id,error)}
            }
            worker.start()
        }
        precondition(done.wait(timeout:.now()+3) == .success)
        if let (module,reason)=link.failure {
            throw ScopeError("Paired reader failure (passive \(passive), \(module.label)) · \(reason)")
        }
        print("Live readers: \(hits.last!-5) idle arms, 5 paired gates, 20 guarded windows and 130 damaged receipts passed")
    }
    static func quietBus(_ plan:LiveBusPlan,cancel:Bool,overlap:Bool=false)throws {
        let done=DispatchGroup(),armed=DispatchSemaphore(value:0)
        let stop=StreamStop()
        let cancelAt=cancel ? (overlap ? 3:1):0
        let link=LiveBusExchange(plan,parent:stop,overlap:overlap) {f in
            precondition(!f.hit && f.cancelled==(f.tx.ordinal==9+cancelAt) && f.sequence==0)
            return f.tx.ordinal<12 && !f.cancelled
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
                    for n in 1...(cancel ? cancelAt:3) {
                        let cancel=n==cancelAt
                        let (frame,proof)=try BusMock.make(s,n,source:leader,hit:false,previousHit:0,cancel:cancel)
                        let old=UInt32(frame.ordinal-1)
                        if leader {
                            if overlap && n>1 {
                                try link.prepare(frame.ordinal,&ctrl)
                                precondition(PXIeLiveBusPrepared(&ctrl)==frame.ordinal && PXIeLiveBusPermit(&ctrl)==old)
                                PXIeLiveRefAcknowledge(&ctrl,old)
                                if cancel {
                                    stop.request()
                                    // A stop landing between the CPU ACK and
                                    // actual grant cannot disarm the receiver yet.
                                    try withUnsafePointer(to:proof) {p in
                                        try link.poll(s,p,ordinal:frame.ordinal,previous:old,control:&ctrl)
                                    }
                                    precondition(!link.listenerStop.requested && !link.stop.requested)
                                }
                            }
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
    static func clockTickets()throws {
        for token in ["hold-0s","hold-060s","hold-61s","hold-1m","", "hold-300s "] {
            precondition(ClockDetector.Pause(argument:token)==nil)
        }
        for option in ClockDetector.Pause.allCases {
            precondition(ClockDetector.Pause(argument:"hold-\(option.rawValue)s")==option)
            let us=UInt64(option.rawValue)*1_000_000
            let ticks=(us+400_000)*625/4
            func check(_ gap:UInt64,_ a:UInt64,_ b:UInt64)throws->ClockDetector.Hold {
                try .init(option,released:20,resumed:gap+20,tx:a,rx:b,
                          shortest:us+340_000,longest:us+460_000)
            }
            let x=try check(us+200_000,ticks,ticks)
            precondition(x.seconds==option.rawValue && x.idleUS==us+200_000 && x.referenceTicks==ticks)
            requireFailure {try check(us-1,ticks,ticks)}
            requireFailure {try check(us+5_000_001,ticks,ticks)}
            requireFailure {try check(us,ticks+1,ticks)}
            requireFailure {try check(us,.max,.max)}
            let over=(us+3_000_000)*625/4
            requireFailure {try check(us,over,over)}
            let short=us*625/4-1
            requireFailure {try check(us,short,short)}
            let stopped=StreamStop()
            stopped.request()
            requireFailure {try option.wait(stop:stopped,progress:{_ in fatalError("unexpected hold")})}
        }
        typealias P=ClockExchange.Page
        let p=P.allocate(capacity:12)
        p.initialize(repeating:PXIeBarrier(),count:12)
        defer {p.deinitialize(count:12);p.deallocate()}
        typealias Point=(tick:Int64,phase:Int,fine:Double)
        let base:Int64=(1<<60)+7
        for sign:Int64 in [-1,1] {
            var points=[Point](repeating:(base*sign,12,126),count:33)
            points[16]=(base*sign+1,-4,128)
            let summary=try ClockDetector.Continuity(points)
            precondition(summary.firstTick==base*sign && summary.fractionalPS==4674-2.0/32)
            let moved=try ClockDetector.Continuity(Array(repeating:(base*sign+1,-4,234),count:33))
            try moved.verifyMotion(from:summary,predictedPS:108)
            requireFailure {try moved.verifyMotion(from:summary,predictedPS:-292)}
            requireFailure {try moved.verifyMotion(from:summary,predictedPS:508)}
            precondition(summary.coarseChanges==1 && summary.sampleChanges==0 && summary.spanPS==2)
            points[19]=(base*sign,11,127)
            requireFailure {try ClockDetector.Continuity(points)}
            points[19]=(base*sign+2,-4,127)
            requireFailure {try ClockDetector.Continuity(points)}
        }
        for fault in -1..<7 {
            p.update(repeating:PXIeBarrier(),count:12)
            let pages=[p,p+6]
            func driver(_ role:Int)throws->[UInt64] {
                let page=pages[role]
                for k in 0..<5 {
                    if role==1 && k==fault {throw ClockExchange.invalid}
                    let tick=JointExchange.now()
                    guard PXIeOffer(page+k,tick) != 0 else {throw ClockExchange.invalid}
                    if role==1 && fault==5 && k==2 {PXIeCancel(page+k)}
                    while PXIeReleased(page+k)==0 {
                        if JointExchange.now()-tick>100000 {throw ClockExchange.invalid}
                        usleep(60)
                    }
                    guard PXIeReleased(page+k)==tick else {throw ClockExchange.invalid}
                }
                return [UInt64(role)]
            }
            let calls:[ClockExchange.Call]=[{try driver(0)},{try driver(1)}]
            if fault>=0 {
                requireFailure {try ClockExchange.run(pages,calls){fault==6}}
                continue
            }
            let done=try ClockExchange.run(pages,calls){false}
            precondition(done.words==[[0],[1]])
            requireFailure {try ClockExchange.run(pages,calls){false}}
            var regs=[[String:Int]](repeating:[:],count:2)
            for side in 0...1 {
                for k in 0..<5 {
                    regs[side]["SyncPulseOpen"+String(k)]=Int(done.tickets[side][k])
                    regs[side]["SyncPulseClose"+String(k)]=Int(max(done.tickets[0][k],done.tickets[1][k]))
                }
            }
            _=try ClockHandoff(done.tickets,regs)
            for side in 0...1 {
                for k in 0..<5 {
                    for field in ["Open","Close"] {
                        var corrupt=regs
                        corrupt[side]["SyncPulse"+field+String(k)]=1
                        requireFailure {try ClockHandoff(done.tickets,corrupt)}
                    }
                }
            }
        }
    }
    static func pulseWords(_ fields:[String:Int],id:FleetBinding,source:Bool)throws {
        var p=fields
        p["SyncPulseProtocol"]=Int(PXIeSyncPulseVersion)
        p["LiveRefTest"]=source ? 1:0
        p["LiveRefSlots"]=1
        let q=try SyncPulseIntent(p,id:id,source:source)
        for field in ["PCICommand","SyncPulseProtocol","SyncPulseFailure","SyncPulseRetained","LiveRefTest",
                      "LivePhaseOrdinal","LivePhaseReference","LiveRefSlots","LiveRefFailure","LiveRefInFlight","LiveRefIO"] {
            var bad=p
            bad[field,default:0]+=1
            requireFailure {try SyncPulseIntent(bad,id:id,source:source)}
        }
        requireFailure {try SyncPulseIntent(p,id:id,source:!source)}
        for n in [-1,0,65,Int.max] {requireFailure{try q.token(n)}}
        func pair(_ a:Int,_ b:Int)->UInt64 {UInt64(UInt32(truncatingIfNeeded:a)) | (UInt64(b)<<32)}
        let start=q.reference+1_000_000,ref=start+256
        let scale=73...171
        let delayed=(ref-19)<<12 | 0x565
        let v:[UInt64]=[UInt64(PXIeStampAPI),q.id.registryID,try q.token(1),q.reference,
                       pair(q.ordinal,q.code),pair(73,171),pair(305298,98),pair(12000,1300),
                       2<<61|start,3<<61|ref,7<<61|(ref+195),5<<61|delayed,4<<61|519,
                       pair(3,21),pair(0x0b027fff,0x420),q.sessionUS]
        func parse(_ x:[UInt64])throws->SyncPulseReading {
            try SyncPulseReading(x,intent:q,index:1,bounds:scale,after:q.reference)
        }
        let x=try parse(v)
        precondition(x.rawCode==101 && x.phase==5 && !x.clipped && x.reference==ref && x.units==305298)
        var noEcho=v
        noEcho[14]=pair(0x0b007fff,0x420)
        let silent=try parse(noEcho)
        precondition(x.armEcho==2 && silent.armEcho==0)
        for proof in [0x7fff,0x0b017fff,0x0b037fff,0x0b047fff,0x0a027fff,0x09027fff,0x08027fff,0x06027fff,0x07027fff] {
            var invalid=v;invalid[14]=pair(proof,0x420)
            requireFailure {try parse(invalid)}
        }
        for k in v.indices {
            var broken=v;broken[k]=0
            requireFailure {try parse(broken)}
        }
        for stop in [322,516,526] {
            var bad=v;bad[12]=(4<<61)|UInt64(stop)
            requireFailure {try parse(bad)}
        }
        var signed=v
        signed[10]=(7<<61)|(ref-1)
        signed[12]=(4<<61)|323
        signed[6]=pair(-2030,98)
        let negative=try parse(signed)
        precondition(negative.internalDelayPS<0 && negative.units == -2030)
        signed[10]=signed[9]
        requireFailure {try parse(signed)}
        requireFailure {try SyncPulseReading(v,intent:q,index:2,bounds:scale,after:q.reference)}
        requireFailure {try SyncPulseReading(v,intent:q,index:1,bounds:scale,after:start)}
        requireFailure {try SyncPulseReading(v,intent:q,index:1,bounds:74...171,after:1)}
        for band in [175,300] {
            var banded=p
            banded["LiveRefBand"]=band
            requireFailure {try SyncPulseIntent(banded,id:id,source:source,paired:true)}
            banded["LiveBusHit"]=Int(pxieLiveBusKey(source ? 1:2,0,0,UInt32(band)))
            banded["LiveRefIO"]=banded["LiveBusHit"]
            let choice=try SyncPulseIntent(banded,id:id,source:source,paired:true)
            precondition(choice.role==q.role)
            requireFailure {try SyncPulseIntent(banded,id:id,source:source)}
        }
        let dual=try SyncPulseIntent(p,id:id,source:source,paired:true)
        for audible in [false,true] {
            var msg=v
            let echo=audible ? (source ? 2:8):0
            let route=(source ? (audible ? 0x50:0x10):0x20)|echo
            msg[14]=pair(0x0b007fff|(route<<16),0x420)
            msg[2]=try dual.token(1)
            let read=try SyncPulseReading(msg,intent:dual,index:1,bounds:scale,after:q.reference)
            precondition(read.armEcho==echo && read.txEcho==(source && audible ? 0x102:0))
            for (after,us) in [(10,5),(5,999),(10,4),(10,1000),(3,77),(14,42),(0,1),(6,100)] {
                var test=msg;test[13] |= UInt64((after<<16)|(us<<20))
                if after==6 {test[14] |= 1<<38}
                func relatch()throws->SyncPulseReading {
                    try SyncPulseReading(test,intent:dual,index:1,bounds:scale,after:q.reference)
                }
                if !source && [5,6,10].contains(after) && (5..<1000).contains(us) {
                    let r=try relatch()
                    precondition(r.latchAfter==after && r.latchUS==us)
                } else {requireFailure {try relatch()}}
            }
            requireFailure {try parse(msg)}
            requireFailure {try SyncPulseReading(v,intent:dual,index:1,bounds:scale,after:q.reference)}
            for mask:UInt64 in [1,4,16,32,128] {
                var bad=msg;bad[14] ^= mask<<16
                requireFailure {try SyncPulseReading(bad,intent:dual,index:1,bounds:scale,after:q.reference)}
            }
        }
        p["SyncPulseSequence"]=q.sequence;p["SyncPulseIndex"]=1;p["SyncPulseOrdinal"]=q.ordinal
        p["SyncPulseRestored"]=1
        p["SyncPulseDividerWrites"]=0xfff;p["SyncPulseDividerAcks"]=0xfff
        p["SyncPulseDivider"]=125;p["SyncPulseCleared"]=1
        p["SyncPulseCountProof"]=15
        p["SyncPulseArmProof"]=0x7f;p["SyncPulseArmActive"]=2
        p["SyncPulseLocalEcho"]=2;p["SyncPulseLineEcho"]=Int(UInt32.max)
        p["SyncPulseDriveEcho"]=Int(UInt32.max);p["SyncPulseRoute"]=0
        p["SyncPulseArmBefore"]=0;p["SyncPulseArmAfter"]=0
        try q.matches(p,after:1)
        for name in ["DividerWrites","DividerAcks","Divider","Cleared","CountProof","ArmProof","ArmActive","ArmBefore","ArmAfter"] {
            var broken=p;broken["SyncPulse"+name]=nil
            requireFailure {try q.matches(broken,after:1)}
        }
        requireFailure {try q.matches(p,after:0)}
        let next=try SyncPulseIntent(p,id:id,source:source)
        requireFailure {try next.token(1)}
        p["SyncPulseArmActive"]=0;p["SyncPulseLocalEcho"]=0
        try q.matches(p,after:1)
        requireFailure {try next.matches(p,after:1)}
        for invalid in [1,3,8] {
            p["SyncPulseArmActive"]=invalid
            requireFailure {try q.matches(p,after:1)}
        }
        // Both paths end in a fresh pulse group after the phase check.
        p["SyncPulseArmActive"]=0;p["SyncPulseLineEcho"]=0
        p["SyncPulseRoute"]=q.role;p["SyncPulseIndex"]=33
        p["LivePhaseStep"]=4;p["LivePhasePrevious"]=q.code;p["LivePhaseWrites"]=0
        p["LivePhaseAmount"]=200000
        for key in ["LivePhaseOrdinal","LiveRefOrdinal","LiveRefVerifiedThrough"] {p[key]=q.ordinal+128}
        for stage in [3,6] {
            var props=p
            props["LivePhaseSequence"]=stage==3 ? 4:5
            props["SyncPulseSequence"]=props["LivePhaseSequence"]!-1
            props["SyncPulseCheckpoint"]=stage
            func check(_ row:[String:Int])throws->SyncPulseIntent {
                try SyncPulseIntent(row,id:id,source:source,paired:true)
            }
            let initial=try check(props)
            precondition(initial.cursor==0 && initial.step==4)
            for key in ["LivePhasePrevious","LivePhaseAmount","LivePhaseWrites","SyncPulseOrdinal",
                        "SyncPulseSequence","SyncPulseCheckpoint","SyncPulseIndex","SyncPulseRoute"] {
                var damaged=props;damaged[key,default:0]+=1
                requireFailure {try check(damaged)}
            }
            for i in 1...33 {
                let held=try check(props)
                _=try held.token(i)
                props["SyncPulseOrdinal"]=initial.ordinal
                props["SyncPulseSequence"]=initial.sequence
                props["SyncPulseIndex"]=i
                props["SyncPulseCheckpoint"]=i==33 ? 4:0
                try held.matches(props,after:i)
                requireFailure {try held.token(34)}
            }
            var stale=props
            stale["SyncPulseCheckpoint"]=0
            requireFailure {try check(stale)}
        }
    }
    static func phaseBus(_ plan:LiveBusPlan)throws {
        typealias Intent=LivePhaseIntent
        typealias Action=Intent.Action
        var data=Data(repeating:0,count:CalibrationReport.bytes)
        for (offset,value) in [(8120,UInt32(0x56534c0c)),(8124,UInt32(21152))] {
            for k in 0..<4 {data[offset+k]=UInt8(truncatingIfNeeded:value>>(8*k))}
        }
        let scale=TomicClockPhase(numeric:data)!
        let hash=String(repeating:"8",count:64)
        func reply(_ q:Intent)throws->LivePhaseReceipt {
            let step=q.action == .home ? 1:q.action == .refine ? 3:q.action.rawValue
            let before=step==1 ? 0:q.previous
            let after=try OscillatorReceipt.target(scale,current:before,fs:q.fs)
            let write=after != before
            func both(_ a:Int,_ b:Int)->UInt64 {UInt64(a)|(UInt64(b)<<32)}
            let wire=try OscillatorReceipt.wire(card:q.role==1 ? "A":"B",step:step,requestedFS:q.fs)
            let words:[UInt64]=[UInt64(PXIeStampAPI),q.id.registryID,wire,q.reference,both(scale.zero,scale.stepAS),
                both(before,after),write ? both(89,5):84,both(write ? 2:0,2),write ? 572010:60,
                0x100000001,0,0,q.token,both(q.previous,q.sequence),UInt64(q.route),UInt64(q.preset)]
            for i in words.indices where i != 8 {
                var bad=words;bad[i]^=1
                requireFailure {try LivePhaseReceipt(bad,intent:q,phase:scale,hash:hash)}
            }
            var bad=words;bad[8]=write ? 571999:1500000
            requireFailure {try LivePhaseReceipt(bad,intent:q,phase:scale,hash:hash)}
            requireFailure {try LivePhaseReceipt(words,intent:q,phase:scale,hash:"bad")}
            let r=try LivePhaseReceipt(words,intent:q,phase:scale,hash:hash)
            precondition(!r.physicalPhaseMeasured && r.code==after && r.sequence==q.sequence)
            return r
        }
        let cards=[plan.source,plan.listener]
        var props=[[String:Int](),[String:Int]()]
        let sequence:[Action]=[.center,.pilot,.correct,.check,.home,.center,.pilot,.home,
                               .center,.pilot,.correct,.refine,.check,.home]
        for (k,action) in sequence.enumerated() {
            let correction=action == .correct ? -146730:action == .refine ? 9200:nil
            var pair=[Intent]()
            for (j,card) in cards.enumerated() {
                let offset=k+(k>=11 ? 3:0)+(k>=12 ? 127:0)
                let ordinal=9+54*j+offset
                var d=props[j]
                let update:[String:Int]=[
                    "LivePhaseProtocol":Int(PXIeLivePhaseVersion),"LiveBusProtocol":Int(PXIeLiveBusProtocol),
                    "PCICommand":0,"LiveRefReady":1,"LiveRefRestored":1,"LiveRefFailure":0,
                    "LiveRefRetained":0,"LiveRefInFlight":0,"LiveRefAbandoned":0,
                    "LiveRefFrontReleased":1,"LiveRefPinsReleased":1,"LiveRefOrdinal":ordinal,
                    "LiveRefVerifiedThrough":ordinal,"LiveRefReference":944765*ordinal,"LiveBusHit":Int(card.io.key),
                    "LiveBusListener":63+offset,"LiveBusReadyUS":567891+k,"LiveRefBand":card.io.bandwidth,
                    "LiveRefIO":Int(card.io.key),"LiveRefRecordOK":1,"LiveRefSlotOK":1,"LiveRefTest":0]
                d.merge(update){_,v in v}
                if action == .refine || (action == .check && k>=12) {
                    d["LiveRefTest"]=j==0 ? 1:0
                    d["SyncPulseProtocol"]=Int(PXIeSyncPulseVersion)
                    d["SyncPulseSequence"]=d["LivePhaseSequence"]
                    d["SyncPulseRoute"]=j+1
                    d["SyncPulseCheckpoint"]=d["LivePhaseStep"]
                    d["SyncPulseIndex"]=33
                    d["SyncPulseRestored"]=1
                    d["SyncPulseRetained"]=0
                    d["SyncPulseFailure"]=0
                    for key in ["LivePhaseOrdinal","SyncPulseSequence","SyncPulseProtocol","SyncPulseIndex",
                                "SyncPulseCheckpoint","SyncPulseRoute","SyncPulseRestored","SyncPulseFailure","SyncPulseRetained"] {
                        var bad=d;bad[key,default:0]+=1
                        requireFailure {try Intent(bad,id:card.id,source:j==0,action:action,correctionFS:correction)}
                    }
                    if action == .refine && j==1 {
                        for n in [0,16001,-16001] {
                            requireFailure {try Intent(d,id:card.id,source:false,action:.refine,correctionFS:n)}
                        }
                    }
                }
                if action == .home && k==7 {
                    for field in ["LiveBusHit","LiveBusListener","LiveBusReadyUS","LiveRefRecordOK","LiveRefSlotOK"] {d[field]=0}
                    d["LiveRefReference"]=props[j]["LivePhaseReference"]
                }
                let q=try Intent(d,id:card.id,source:j==0,action:action,correctionFS:correction)
                try q.validate(d)
                for field in ["PCICommand","LiveRefVerifiedThrough","LiveRefInFlight","LiveRefRetained","LiveRefPinsReleased",
                              "LiveRefAbandoned","LivePhaseSequence","LiveRefReference","LiveBusReadyUS","LiveBusListener"] {
                    var bad=d;bad[field,default:0]+=1
                    requireFailure {try q.validate(bad)}
                    if field=="LiveBusReadyUS",j==1,action != .home {
                        let other=try Intent(bad,id:card.id,source:false,action:action,correctionFS:correction)
                        requireFailure {try pair[0].paired(with:other)}
                    }
                }
                requireFailure {try Intent(d,id:card.id,source:j==1,action:action,correctionFS:correction)}
                if action == .correct {
                    for bad in [-200001,200001] {requireFailure {try Intent(d,id:card.id,source:j==0,action:action,correctionFS:bad)}}
                }
                let r=try reply(q)
                for (key,value) in r.fields {d["LivePhase"+key]=value}
                precondition(r.matches(d))
                if action == .center || action == .pilot {try pulseWords(d,id:card.id,source:j==0)}
                requireFailure {try q.validate(d)}
                if action == .center {requireFailure {try Intent(d,id:card.id,source:j==0,action:.pilot)}}
                if action == .home {precondition(r.code==scale.zero && r.writes==5)}
                props[j]=d;pair.append(q)
            }
            try pair[0].paired(with:pair[1])
            requireFailure {try pair[1].paired(with:pair[0])}
        }
        print("Live physical clock control · 28 receipts, 448 word corruptions, single refinement, role, quiet restore and freshness gates passed")
    }
    static func diagnosticLoopbackLimits()throws {
        let p2=FleetBinding(switchID:77,controller:78,port:2,registryID:456,serviceID:273,bdf:"35:0:0")
        let p3=FleetBinding(switchID:77,controller:78,port:3,registryID:457,serviceID:274,bdf:"36:0:0")
        func test(_ n:Int,_ groups:Int,input:Int=0,steps:Int=60,reverse:Bool=false,
                  divider:Int=1,override:RecordRing.Buffer?=nil)throws {
            var setup=LiveRefSettings(id:reverse ? p3:p2,input:input,rising:true,steps:steps,
                                      points:n,hold:true,batch:true,quarter:2,dual:true,holdoff:.us5000)
            setup.compactGroup = !setup.paged
            setup.io.divider=divider
            let bus=try LiveBusPlan(setup,listener:reverse ? p2:p3)
            let count=max(1,groups)*2
            let normal=RecordGroupPlan.capacity(bus.source)>=count ?
                RecordRing.Buffer(policy:.fill,limit:count):.circular
            let request=try RecordGroupPlan(bus.source,bus:bus,buffer:override ?? normal)
            try RecordGroupRun.permitLoopback(request,groups:groups)
        }
        for depth in LiveRefSettings.recordSizes {
            try test(depth,1)
            if depth<=1<<27 {try test(depth,4)}
            else {requireFailure {try test(depth,2)}}
        }
        for n in [-1,0,5] {requireFailure {try test(4096,n)}}
        requireFailure {try test(65536,1,input:1)}
        requireFailure {try test(65536,1,steps:59)}
        requireFailure {try test(65536,1,reverse:true)}
        requireFailure {try test(1<<21,1,divider:2500)}
        requireFailure {try test(65536,1,override:.circular)}
        requireFailure {try test(65536,2,override:.init(policy:.fill,limit:2))}
    }
    static func desktopPairLaunch(_ leader:FleetBinding) async throws {
        let peer=FleetBinding(switchID:77,controller:78,port:10,registryID:457,serviceID:274,bdf:"36:0:0")
        let cmd=["desk-live-bus","9","0x1c8","273","10","0x1c9","274","1","falling","40","4096","normal"]
        let plan=try DeskBusStartup.plan(cmd,leader,peer)
        let plain=try DeskBusStartup.request(cmd,leader,peer)
        let explicit=try DeskBusStartup.request(Array(cmd.dropLast())+["align-disconnected-normal"],leader,peer)
        precondition(!plain.align && explicit.align && explicit.plan==plan && plain.plan==plan)
        requireFailure {try DeskBusStartup.request(Array(cmd.dropLast())+["align"],leader,peer)}
        for i in cmd.indices {
            var bad=cmd;bad[i]="invalid"
            requireFailure {try DeskBusStartup.plan(bad,leader,peer)}
        }
        for (i,v) in [(3,"275"),(6,"276"),(7,"trig"),(7,"pfi0"),(11,"single")] {
            var bad=cmd;bad[i]=v
            requireFailure {try DeskBusStartup.plan(bad,leader,peer)}
        }
        requireFailure {try DeskBusStartup.plan(Array(cmd.dropLast()),leader,peer)}
        for band in [175,300] {
            let normal=try DeskBusStartup.request(cmd+["band"+String(band)],leader,peer)
            let calibrated=try DeskBusStartup.request(Array(cmd.dropLast())+["align-disconnected-normal","band"+String(band)],leader,peer)
            precondition(!normal.align && normal.plan.source.io.bandwidth==band && calibrated.align)
            precondition(calibrated.plan==normal.plan && normal.plan.listener.io.bandwidth==band)
        }
        for invalid in ["clk-out","band500","band20","hold5000us","trig","","pair2","div0"] {
            requireFailure {try DeskBusStartup.plan(cmd+[invalid],leader,peer)}
        }
        requireFailure {try DeskBusStartup.plan(cmd,peer,leader)}
        let cards=[leader,peer].map {id -> FleetDevice in
            var d=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,detail:"",version:364)
            d.supportsLiveBus=true;d.liveRefAvailable=true;d.front=plan.source.io.frontPreset
            return d
        }
        let receiver=DeskLiveReceiver(leader)
        let console=DeskFleetConsole(inventory:{_ in cards})
        requireFailure {try DeskBusStartup.apply(plan,to:receiver,console:console)}
        await console.refresh()
        requireFailure {try DeskBusStartup.apply(plan,to:DeskLiveReceiver(peer),console:console)}
        try DeskBusStartup.apply(plan,to:receiver,console:console)
        precondition(receiver.busPlan==plan && !receiver.running && receiver.listenerID==peer)
        precondition(receiver.input==1 && !receiver.rising && receiver.steps==16 && receiver.points==4096)
        receiver.pilot(console,.detector,expected:peer,thenNormal:plan)
        precondition(!receiver.running && receiver.pilotMode==nil)
        receiver.start(console,once:false,requiredPhase:400)
        precondition(!receiver.running)
        precondition(DeskBusStartup.take()==nil)
        requireFailure {try DeskBusStartup.plan(Array(cmd.dropLast())+["align-disconnected-normal","pair"],leader,peer)}
        let current=cards.map {card -> FleetDevice in
            var row=card
            row.recordGroups=true;row.recordMemory = .mib2048;row.recordDepths=true
            row.passiveRate=true;row.freePosition=true
            return row
        }
        let ready=DeskFleetConsole(inventory:{_ in current})
        await ready.refresh()
        for n in LiveRefSettings.recordSizes {
            var line=cmd
            line[10]=String(n)
            let pair=try DeskBusStartup.plan(line+["pre33.3","hold5000us","pair","div25"],leader,peer)
            requireFailure {try DeskBusStartup.apply(pair,to:DeskLiveReceiver(leader),console:console)}
            let desk=DeskLiveReceiver(leader)
            desk.reflectFront(current[0])
            try DeskBusStartup.apply(pair,to:desk,console:ready)
            precondition(desk.listenerChoices(current)==[peer] && desk.listenerChoices(cards).isEmpty)
            var mixed=current
            mixed[1].passiveRate=false
            precondition(desk.listenerChoices(mixed).isEmpty)
            let other=try RecordGroupPlan(pair.source,bus:pair,buffer:.init(policy:.fill,limit:2))
            requireFailure {try RecordGroupRun.permitLoopback(other,groups:1)}
            precondition(desk.points==n && desk.recordPosition==333 && desk.groupSelection.grouped &&
                         desk.pairHoldoff == .us5000 && desk.dual && desk.io.divider==25 &&
                         desk.bufferCapacity>=2 && desk.bufferCapacity%2==0 && desk.busPlan==pair)
            for s in [pair.source,pair.listener] {
                let raw=Int(try s.request(8,multiRecord:true))
                let fields=["LiveBusProtocol":Int(PXIeLiveBusProtocol),"LiveRefInFlight":8,
                            "MultiRecordGroupProtocol":Int(PXIeRecordGroupProtocol),"MultiRecordInFlight":8,
                            "MultiRecordGroupPrior":7,"MultiRecordGroupRequest":raw,"MultiRecordGroupPoints":n,
                            "MultiRecordGroupDivider":25,"MultiRecordIO":Int(s.io.key),"MultiRecordGroupPermille":333]
                let r=LiveBusActivity(fields)
                precondition(r?.points==n && r?.segments==2 && r?.holdoffUS==5000 && r?.divider==25 &&
                             r?.recordsPerArm==s.armRecords && r?.role==(s.io.bus == .source ? "source":"listener"))
                for key in fields.keys {
                    var bad=fields
                    bad[key] = -1
                    precondition(LiveBusActivity(bad)==nil,key)
                }
            }
        }
        try diagnosticLoopbackLimits()
        print("Shared trigger launch, 16 depths, finite arm count, holdoff, loopback limits, mixed drivers and in-flight status passed")
        print("Desktop shared Normal launch: pinned pair, fresh discovery, stale identities and option refusals passed")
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
        var paired=cmd;paired[0]="live-bus-dma-disconnected"
        let (stopped,arms)=try checked {try LiveBusCLI.parse(paired,lead:leader,peer:peer)}
        precondition(stopped==trial && arms==n)
        try checked {try stoppedReaders(stopped)}
        var normal=cmd;normal[0]="live-bus"
        let (plan,_)=try checked {try LiveBusCLI.parse(normal,lead:leader,peer:peer)}
        precondition(!plan.passiveReadout && !trial.passiveReadout)
        var wide=normal
        wide[10]="16384"
        let (passive,_)=try checked {try LiveBusCLI.parse(wide,lead:leader,peer:peer)}
        precondition(passive.passiveReadout)
        try checked {try stoppedReaders(passive)}
        for cancelled in [false,true] {
            for solo in [false,true] {
                let (a,tx)=try BusMock.make(passive.source,1,source:true,hit:solo,
                        cancel:cancelled && !solo,discarded:!solo)
                let (b,rx)=try BusMock.make(passive.listener,1,source:false,hit:false,
                        cancel:cancelled,discarded:true)
                let last=try LiveBusFrame(plan:passive,source:a,listener:b,sent:tx,received:rx,after:nil)
                var journal=LiveBusHistory(passive)
                try journal.append(last,seconds:0.01)
                precondition(last.discardedAtStop && !last.hit && last.cancelled==cancelled && last.sequence==0)
                for history in [journal.source,journal.listener] {
                    precondition(history.attempts==1 && history.discardedAtStop==1 &&
                                 history.waits==0 && history.hits==0 && history.frames.isEmpty)
                }
                var broken=rx
                broken.readyUS+=1
                requireFailure {try LiveBusFrame(plan:passive,source:a,listener:b,sent:tx,received:broken,after:nil)}
            }
        }
        // Both cards record the same free position. Its value is published
        // beside the request.
        for (word,at) in [("pre33.3",333),("pre0",0),("pre100",1000)] {
            var place=wide
            place[12]=word
            let (free,_)=try checked {try LiveBusCLI.parse(place,lead:leader,peer:peer)}
            for s in [free.source,free.listener] {
                precondition(s.position==at && s.freePosition && s.visibleBefore==free.source.visibleBefore)
                var props=["LiveBusProtocol":Int(PXIeLiveBusProtocol),"LiveRefBatch":1,"LiveRefInFlight":7,"LiveRefVerifiedThrough":6,
                           "LiveBusRequest":Int(try s.request(7)),"LiveRefIO":Int(s.io.key),"LiveRefPermille":at]
                precondition(LiveBusActivity(props)?.pretriggerPercent==Double(at)/10)
                for bad in [-1,250,500,750,1001] {
                    props["LiveRefPermille"]=bad
                    precondition(LiveBusActivity(props)==nil)
                }
                var preset=s
                preset.position=250
                props["LiveBusRequest"]=Int(try preset.request(7))
                precondition(LiveBusActivity(props)==nil)
                props["LiveRefPermille"]=0
                precondition(LiveBusActivity(props)?.pretriggerPercent==25)
            }
            var unplugged=cmd
            unplugged[12]=word
            requireFailure {try LiveBusCLI.parse(unplugged,lead:leader,peer:peer)}
        }
        for test in [false,true] {
            for band in [20,175,300] {
                for tail in [[],["pair"]]+InputHoldoff.allCases.dropFirst().map({$0.suffix+["pair"]}) {
                    let args=(test ? cmd:normal)+tail+(band==20 ? []:["band"+String(band)])
                    let (request,_)=try LiveBusCLI.parse(args,lead:leader,peer:peer)
                    for s in [request.source,request.listener] {
                        let tx=s.io.bus == .source
                        for n in [1,65536,Int(UInt32.max)-1] {
                            let props=["LiveBusProtocol":Int(PXIeLiveBusProtocol),"LiveRefBatch":1,
                                "LiveRefInFlight":n,"LiveRefVerifiedThrough":n-1,
                                "LiveBusRequest":Int(try s.request(n)),"LiveRefIO":Int(s.io.key)]
                            guard let status=LiveBusActivity(props) else {fatalError("missing active trigger")}
                            precondition(status.role==(tx ? "source":"listener") && status.bandwidthMHz==band)
                            precondition(status.segments==s.segments && status.points==4096 && status.ordinal==n)
                            precondition(status.pretriggerPercent==50 && status.holdoffUS==s.holdoff.us)
                            precondition(status.edge==(tx ? "falling":nil) && status.input==(tx ? "CH 1":"PXI_Trig0"))
                            precondition(status.programmedMV==(tx ? s.programmedMV:nil) && status.diagnostic==s.diagnostic)
                            precondition(status.pairedReadout == nil)
                            var pairedProps=props
                            pairedProps["LiveBusReadMode"]=0
                            precondition(LiveBusActivity(pairedProps)?.pairedReadout==false)
                            pairedProps["LiveBusReadMode"]=Int(PXIeLiveReadDiagnostic)
                            precondition((LiveBusActivity(pairedProps)?.pairedReadout==true)==(!tx || test))
                            pairedProps["LiveBusReadMode"]=Int(PXIeLiveReadPassive)
                            pairedProps["LiveBusPassiveDMA"]=Int(PXIeLiveBusPassiveDMAProtocol)
                            precondition(LiveBusActivity(pairedProps)==nil) // short records never use this mode
                            for tiles in [4,16] {
                                // Replace only the tile count, preserving the edge, preset, segment count and ordinal.
                                let raw=props["LiveBusRequest"]!
                                pairedProps["LiveBusRequest"]=(raw & ~(31 << 48)) | (tiles << 48)
                                let read=LiveBusActivity(pairedProps)
                                precondition(test && tx ? read==nil:read?.pairedReadout==true && read?.points==4096*tiles)
                                var old=pairedProps
                                old["LiveBusPassiveDMA"]=nil
                                precondition(LiveBusActivity(old)==nil)
                                old["LiveBusPassiveDMA"]=0
                                precondition(LiveBusActivity(old)==nil)
                                old=pairedProps
                                old["LiveBusReadMode"]=3
                                precondition(LiveBusActivity(old)==nil)
                            }
                            for name in props.keys {
                                var bad=props;bad[name]=nil
                                precondition(LiveBusActivity(bad)==nil)
                                bad[name] = -1
                                precondition(LiveBusActivity(bad)==nil)
                            }
                            for key in ["LiveRefInFlight","LiveRefVerifiedThrough","LiveBusRequest"] {
                                var bad=props
                                bad[key,default:0]+=key=="LiveBusRequest" ? 1<<16:1
                                precondition(LiveBusActivity(bad)==nil)
                            }
                        }
                    }
                }
            }
        }
        print("Shared Live status: 216 requests, 3 lengths, both roles, paired readout modes, stale counters and missing fields passed")
        try checked {try clockTickets()}
        try checked {try phaseBus(plan)}
        try checked {try sharedPhasePilot(leader,peer)}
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
        precondition(memory.deliveredUS.stats?.median==1900 && memory.rearmUS.stats==nil && memory.idleUS.stats==nil)
        try memory.append(quiet,seconds:2)
        precondition(memory.deliveredUS.samples==[1900] && memory.rearmUS.samples==[997500] && memory.idleUS.stats==nil)
        try memory.append(final,seconds:3)
        precondition(memory.deliveredUS.samples==[1900,1900] && memory.rearmUS.samples==[997500] &&
                     memory.idleUS.samples==[997500] && memory.listenerIdleUS.samples==[999800] && memory.closeUS.samples==[400])
        precondition(memory.source.waits==1 && memory.listener.waits==1 && memory.comparisons==1)
        let fit=try LiveRefPresentation(frame.source,enabled:false,calibration:nil,prior:[],
                                       pair:memory,peerCal:nil,train:false)
        let csv=try fit.csv().split(separator:"\n")
        precondition(fit.listener?.frame.ordinal==64 && csv.count==4097)
        precondition(csv[0]=="P9_time_ns,P9_CH0_mV,P9_CH1_mV,P10_time_ns,P10_CH0_mV,P10_CH1_mV,P9_REF_ticks,P10_REF_ticks,P10_delta_ticks_since_first,P10_relative_change_ps")
        precondition(csv[1].split(separator:",").count==10 && csv[1].hasSuffix(",1562500000,10000000000,0,0.0"))
        try compareSharedTiming(plan,frame)
        try digitalMargin(plan)
        var latest=final
        for j in 4...42 {
            latest=try BusMock.pair(plan,j,after:latest.anchor)
            try memory.append(latest,seconds:Double(j))
        }
        precondition(memory.source.frames.count==32 && memory.listener.frames.count==32 && memory.listener.hits==41)
        precondition(memory.deliveredUS.stats?.count==32 && memory.rearmUS.stats?.count==32 && memory.idleUS.stats?.count==1 &&
                     memory.listenerIdleUS.samples==[999800] && memory.closeUS.samples==[400])
        var timings=LiveBusHistory.Durations()
        for n in 0..<40 {timings.add(UInt64(n))}
        precondition(timings.stats?.median==23.5 && timings.stats?.p95==38 && timings.stats?.last==39)
        print("Shared Live timing: last 32 complete groups, median, P95, gaps after idle and after hits passed")
        precondition(memory.other(frame.source)==nil && memory.other(latest.source)?.reference==latest.listener.reference)
        requireFailure {try LiveRefPresentation(frame.source,enabled:false,calibration:nil,prior:[],
                                               pair:memory,peerCal:nil,train:false)}
        requireFailure {try memory.append(latest,seconds:43)}
        precondition(memory.source.attempts==42 && memory.listener.attempts==42)
        try quietBus(plan,cancel:false)
        try quietBus(plan,cancel:true)
        try quietBus(plan,cancel:false,overlap:true)
        try quietBus(plan,cancel:true,overlap:true)
        print("Backplane: verified RX publication before TX release on idle waits and STOP before and after a committed preflight")
        try concurrentBus(plan,overlap:false)
        try concurrentBus(plan,overlap:true)
    }
    static func concurrentBus(_ plan:LiveBusPlan,overlap:Bool)throws {
        let ex=LiveBusExchange(plan,parent:StreamStop(),overlap:overlap) {f in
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
                            if overlap && j>1 {
                                try ex.prepare(f.ordinal,&ptr)
                                precondition(PXIeLiveBusPrepared(&ptr)==f.ordinal && PXIeLiveBusPermit(&ptr)==f.ordinal-1)
                                PXIeLiveRefAcknowledge(&ptr,UInt32(f.ordinal-1))
                            }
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
