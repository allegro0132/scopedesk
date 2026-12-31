import Foundation

/// Plays receipts written by the driver's own code on the virtual card back
/// through a ring, with a producer thread that obeys the consumed count.
@main enum RecordRingTests {
    struct Shot {
        let decoder:LiveRefDecoder
        let ordinal:Int,prior:UInt64
        let reply:[UInt64],header:Data,log:Data
        let count,stride:Int
        func receipt(_ i:Int)->Data {log.subdata(in:log.startIndex+i*stride..<log.startIndex+i*stride+256)}
        func samples(_ i:Int)->Data {log.subdata(in:log.startIndex+i*stride+256..<log.startIndex+(i+1)*stride)}
    }
    static func rejects(_ body:()throws->Void,_ label:String="",line:Int=#line) {
        do {try body()} catch {return}
        fatalError("line \(line) accepted invalid data \(label)")
    }

    /// Owns both pages. Edits apply to a copy of the recorded data.
    final class Card:@unchecked Sendable {
        let ring=UnsafeMutableRawPointer.allocate(byteCount:Int(PXIeRecordRingBytes),alignment:16384)
        let page=UnsafeMutableRawPointer.allocate(byteCount:16384,alignment:16384)
        let shot:Shot
        var edit:((Int,inout PXIeRecordRingReceipt)->Void)?
        var header:((inout PXIeRecordRingHeader)->Void)?
        var reply:((inout [UInt64])->Void)?
        var fails=false
        private(set) var cancelledAt:Int?,maximumHeld=0,beats:UInt32=0
        init(_ s:Shot) {
            shot=s
            ring.initializeMemory(as:UInt8.self,repeating:0,count:Int(PXIeRecordRingBytes))
            page.initializeMemory(as:UInt8.self,repeating:0,count:16384)
        }
        deinit {ring.deallocate();page.deallocate()}
        var control:UnsafeMutablePointer<PXIeLiveRefControl> {page.assumingMemoryBound(to:PXIeLiveRefControl.self)}
        func put(_ i:Int) {
            let capacity=Int(PXIeRecordRingCapacity(UInt32(shot.decoder.settings.points)))
            var x=shot.receipt(i).withUnsafeBytes {$0.loadUnaligned(as:PXIeRecordRingReceipt.self)}
            edit?(i,&x)
            let to=UnsafeMutableRawPointer(mutating:PXIeRecordRingReceiptAt(ring,UInt32(i%capacity))!)
            withUnsafeBytes(of:&x) {to.copyMemory(from:$0.baseAddress!,byteCount:256)}
            let data=UnsafeMutableRawPointer(mutating:PXIeRecordRingDataAt(ring,UInt32(shot.decoder.settings.points),UInt32(i%capacity))!)
            shot.samples(i).withUnsafeBytes {data.copyMemory(from:$0.baseAddress!,byteCount:$0.count)}
        }
        func open() {
            let h=ring.assumingMemoryBound(to:PXIeRecordRingHeader.self)
            var x=shot.header.withUnsafeBytes {$0.loadUnaligned(as:PXIeRecordRingHeader.self)}
            x.produced=0;x.phase=PXIeRecordRingIdle.rawValue;x.revision=0;x.status=PXIeRecordRingStatus()
            header?(&x)
            h.pointee=x
            PXIeRecordRingSetPhase(h,PXIeRecordRingRunning.rawValue)
        }
        func run() throws ->[UInt64] {
            let h=ring.assumingMemoryBound(to:PXIeRecordRingHeader.self),host=PXIeRecordRingControlAt(control)!
            let capacity=Int(PXIeRecordRingCapacity(UInt32(shot.decoder.settings.points)))
            beats=PXIeRecordRingPulse(host)
            open()
            var n=0
            var status=PXIeRecordRingStatus()
            while n<shot.count {
                if PXIeLiveRefCancelled(control) != 0 {break}
                let held=n-Int(PXIeRecordRingConsumed(host))
                precondition((0...capacity).contains(held))
                maximumHeld=max(maximumHeld,held)
                if held==capacity {usleep(50);continue}
                put(n);n+=1
                status.published=UInt64(n)
                status.triggers=UInt64(n)+shot.receipt(n-1).withUnsafeBytes {$0.loadUnaligned(as:PXIeRecordRingReceipt.self)}.overwritten
                status.overwritten=status.triggers-status.published
                status.runs=1;status.armedUS=900;status.gapUS=100
                PXIeRecordRingReport(h,&status)
                PXIeRecordRingPublish(h,UInt32(n))
                if n%37==0 {usleep(900)}
            }
            beats=PXIeRecordRingPulse(host) &- beats
            if fails {throw ScopeError("card")}
            var v=shot.reply
            if n<shot.count {
                cancelledAt=n
                // The model stops earlier than the recorded run did.
                v[7]=UInt64(n);v[8]=status.overwritten;v[6]=UInt64(n)+v[8]+2;v[9]=2
            }
            reply?(&v)
            PXIeRecordRingSetPhase(h,PXIeRecordRingClosed.rawValue)
            return v
        }
    }

    static func load(_ path:String,_ id:FleetBinding)throws->[Shot] {
        let file=try Data(contentsOf:URL(fileURLWithPath:path),options:.mappedIfSafe)
        var at=0
        func take(_ n:Int)->Data {defer {at+=n};return file.subdata(in:at..<at+n)}
        func words(_ n:Int)->[UInt64] {FullAnalogAudit.words(take(n*8),0,n)}
        let table=try CalibrationReport(card:"A",entry:id.registryID,meta:words(16)) {_,n in words(n/8)}
        let base=TomicProfile(table,card:"A",registryID:table.registryID)!
        let profile=base.qualified(TomicFrontPreset(rangeMV:1000,bandMHz:20)!)!
        let shots=try (0..<Int(words(1)[0])).map { _->Shot in
            let v=words(10)
            var s=LiveRefSettings(id:id,input:Int(v[4]),rising:v[5]==1,steps:Int(v[3]),points:Int(v[0])*4096,
                                  hold:true,batch:true,quarter:Int(v[1]))
            s.io.divider=Int(v[2])
            if v[6] != 0 {s.io.source = .pfi1}
            precondition(s.io.key==UInt32(v[6]) && RecordRing.supports(s))
            let reply=words(Int(PXIeRecordRingWords)),head=take(Int(PXIeRecordRingReceiptOffset))
            let stride=256+s.points*4,count=Int(v[9])
            return Shot(decoder:try LiveRefDecoder(s,profile:profile,binding:id.serviceID),ordinal:Int(v[7]),prior:v[8],
                        reply:reply,header:head,log:take(stride*count),count:count,stride:stride)
        }
        precondition(at==file.count)
        return shots
    }

    static func replay(_ shot:Shot,base:RecordRing.Counters=RecordRing.Counters(),stopAfter:Int=Int.max,
                       prepare:(Card)->Void={_ in},each:(LiveRefFrame,Int)->Void={_,_ in})throws->(Card,RecordRing.Summary,RecordRing.Counters,Bool) {
        let card=Card(shot)
        prepare(card)
        var n=0,last=RecordRing.Counters()
        let decoder=try RecordRing.Decoder(shot.decoder,ordinal:shot.ordinal,prior:shot.prior,base:base)
        let end=try RecordRing.drain(decoder,ring:UnsafeRawPointer(card.ring),control:card.control,call:{try card.run()}) {frames,c in
            for f in frames {each(f,n);n+=1}
            precondition(c.received>=last.received && c.triggers>=last.triggers)
            last=c
            return n<stopAfter
        }
        precondition(n==end.summary.published)
        return (card,end.summary,end.counters,end.again)
    }

    static func main() throws {
        let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        let shots=try load(CommandLine.arguments[1],id)
        var records=0,skipped=0,held=0,spans=0,ends=0
        for shot in shots {
            var history=LiveRefHistory(),clock=0.0,previous=0,runs=Set<Int>()
            let points=shot.decoder.settings.points
            let (card,end,counters,again)=try replay(shot,each:{frame,i in
                let e=frame.event!
                precondition(frame.hit && !frame.cancelled && !frame.partial && frame.points==points && frame.id==e.number)
                precondition(frame.bytes==shot.samples(i) && frame.label=="\(e.number)" && frame.ordinal==shot.ordinal)
                precondition(e.number==previous+e.missed+1)
                precondition((0..<1).contains(frame.timing!.groupFraction))
                skipped+=e.missed
                previous=e.number
                runs.insert(e.run)
                clock+=0.001
                var c=RecordRing.Counters();c.received=i+1;c.triggers=e.number;c.armedUS=9;c.gapUS=1
                try! history.append([frame],c,seconds:clock)
            })
            precondition(end.fault==0 && end.end == .cancelled && !again && counters.received==shot.count)
            precondition(counters.triggers==counters.received+counters.overwritten+counters.discarded)
            precondition(history.hits==shot.count && history.frames.count==min(shot.count,LiveRefHistory.capacity))
            precondition(history.latest!.id==previous && history.waitingRatio==0.9 && card.beats>0)
            let shown=try LiveRefDisplay(history.latest!,enabled:true)
            let canvas=try shown.canvasFrame()
            precondition(canvas.count>points/2)
            // Earlier records of the same arm may supply a phase estimate.
            let last=history.latest!,pair=history.training(for:last)
            precondition(pair.count==2)
            let recent=last.event!.observedUS-pair[0].event!.observedUS<=1_000_000 && pair[0].event!.run==last.event!.run
            precondition(LiveRefDisplay.compatible(pair,last)==recent)
            precondition(!LiveRefDisplay.compatible(pair.reversed(),last) && !LiveRefDisplay.compatible([pair[1]],last))
            // A repeated number and a frame of the software path are refused.
            rejects {try history.append([history.latest!],counters,seconds:clock)}
            var plain=history.latest!;plain.event=nil
            rejects {try history.append([plain],counters,seconds:clock)}
            records+=shot.count;held=max(held,card.maximumHeld);spans+=runs.count
        }
        precondition(skipped>1000 && spans>shots.count)

        // A host that is busy for longer than the ring lasts holds back the
        // producer, and loses nothing that was already published.
        let (busy,_,_,_)=try replay(shots[4],each:{_,i in if i%64==0 {usleep(9000)}})
        precondition(busy.maximumHeld==64)

        // Stop in the middle, and a second request that continues counting.
        let first=shots[0]
        var before=RecordRing.Counters();before.triggers=1000;before.received=900;before.overwritten=100
        let (card,end,total,again)=try replay(first,base:before,stopAfter:40,each:{f,i in precondition(f.id==1001+i)})
        precondition(!again && card.cancelledAt != nil && end.published>=40 && total.received==900+end.published)
        precondition(total.triggers==1000+end.triggers && total.discarded==2)

        // Every receipt field that the frame depends on.
        typealias R=PXIeRecordRingReceipt
        let edits:[(inout R)->Void]=[
            {$0.commit+=1},{$0.sequence+=1},{$0.trigger+=1},{$0.overwritten+=1},{$0.record+=1},{$0.slot^=1},{$0.run+=1},
            {$0.bytes-=8},{$0.flags^=UInt32(PXIeRecordRingFirst)},{$0.flags^=UInt32(PXIeRecordRingWrapped)},
            {$0.skipGroups=($0.skipGroups+1)%16},{$0.transfers+=1},{$0.dmaUS+=1},{$0.dma.0.bytes-=128},{$0.dma.0.index=1},
            {$0.dma.0.doneUS=$0.readUS+1},{$0.dma.1.bytes=1},{$0.publishedUS=$0.readUS-1},{$0.observedUS=$0.armedUS-1},
            {$0.event.0+=1<<40},{$0.event.0=0},{$0.event.0^=1<<61},{$0.event.1+=1},{$0.event.2+=1},
            {$0.event.3^=1<<63},{$0.event.4+=9},{$0.event.4-=10},{$0.event.4=0}
        ]
        for shot in [shots[0],shots[1]] {
            for (k,change) in edits.enumerated() {
                for index in [0,1,5] {
                    rejects({_=try replay(shot,prepare:{$0.edit={i,x in if i==index {change(&x)}}})},"edit \(k) of record \(index), \(shot.decoder.settings.points)")
                    ends+=1
                }
            }
        }
        rejects {_=try replay(shots[3],prepare:{$0.edit={_,x in x.event.3=5<<61|9}})}
        typealias H=PXIeRecordRingHeader
        let headers:[(inout H)->Void]=[
            {$0.signature=0},{$0.version+=1},{$0.registry+=1},{$0.ticket+=1},{$0.points*=4},{$0.capacity/=2},{$0.boardSlots/=2},
            {$0.boardSpan*=2},{$0.divider+=1},{$0.leadTicks+=1},{$0.trailTicks-=1},{$0.eventWords^=1},{$0.lowDAC+=1},
            {$0.highDAC-=1},{$0.offsetDAC.0+=1},{$0.offsetDAC.1+=1},{$0.minCode+=1},{$0.maxCode-=1},{$0.priorReference+=1}
        ]
        for change in headers {rejects {_=try replay(first,prepare:{$0.header=change})};ends+=1}
        let replies:[(inout [UInt64])->Void]=[
            {$0[0]+=1},{$0[1]+=1},{$0[2]+=1},{$0[3]=9},{$0[5]=0},{$0[5]&=0xffffffff},{$0[6]+=1},{$0[7]-=1},{$0[8]+=1},{$0[12]=5},
            {$0[13]&=0xffffffff},{$0[13]=($0[13]&0xffffffff)|1<<32},{$0.removeLast()}
        ]
        for change in replies {rejects {_=try replay(first,prepare:{$0.reply=change})};ends+=1}
        rejects {_=try replay(first,prepare:{$0.fails=true})}

        // A checked fault keeps all published records and allows a restart.
        let (_,stopped,kept,retry)=try replay(first,prepare:{$0.reply={v in
            v[3]=UInt64(12)|4<<32;v[4]=0x2098|0x55<<32;v[5]=4|1<<32;v[6]+=3;v[13]=(v[13]&0xffffffff)|3<<32
        }})
        precondition(stopped.fault==12 && stopped.end == .failed && stopped.committed && retry && kept.received==first.count)
        precondition(stopped.code=="R12.4 @02098 00000055")
        var policy=RecordRing.Restarts()
        precondition(policy.permits(received:0,at:1) && !policy.permits(received:0,at:2))
        policy=RecordRing.Restarts()
        precondition((0..<3).allSatisfy({policy.permits(received:5,at:Double($0))}) && !policy.permits(received:5,at:9))
        policy=RecordRing.Restarts()
        precondition((0..<9).allSatisfy({policy.permits(received:5,at:Double($0)*40)}))

        // Settings that stay on the original path.
        var s=first.decoder.settings
        precondition(RecordRing.supports(s))
        s.dual=true;precondition(!RecordRing.supports(s));s.dual=false
        s.batch=false;precondition(!RecordRing.supports(s));s.batch=true
        s.quarter=0;precondition(!RecordRing.supports(s));s.quarter=2
        s.io.clockOut=true;precondition(!RecordRing.supports(s));s.io.clockOut=false
        s.io.bus = .source;precondition(!RecordRing.supports(s));s.io.bus=nil
        s.io.bandMHz=175;precondition(!RecordRing.supports(s));s.io.bandMHz=nil
        precondition(RecordRing.supports(s))
        var row=["MultiRecordInFlight":0,"MultiRecordOrdinal":first.ordinal,"MultiRecordRestored":1,"MultiRecordFault":0,
                 "MultiRecordPublished":first.count,"MultiRecordTriggers":Int(first.reply[6]),"MultiRecordCommitted":1,
                 "LiveRefInFlight":0,"LiveRefRetained":0,"PCICommand":0,"LiveRefOrdinal":first.ordinal,
                 "LiveRefVerifiedThrough":first.ordinal,"LiveRefReady":1,"LiveRefRestored":1,"LiveRefReference":Int(first.reply[12])]
        let good=try RecordRing.Summary(first.reply,registry:456,ticket:first.reply[2])
        precondition(good.verified(row,ordinal:first.ordinal))
        for key in row.keys {
            let old=row[key]
            row[key]=77;precondition(!good.verified(row,ordinal:first.ordinal))
            row[key]=nil;precondition(good.verified(row,ordinal:first.ordinal)==(key=="LiveRefRetained"))
            row[key]=old
        }
        print("Record ring: \(records) records of \(shots.count) driver runs replayed, \(skipped) lost triggers explained, up to \(held) held, \(ends) damaged replies refused")
    }
}
