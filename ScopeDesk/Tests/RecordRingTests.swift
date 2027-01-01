import CryptoKit
import Foundation

/// Plays receipts written by the driver's own code on the virtual card back
/// through a ring, with a producer thread that obeys the consumed count.
#if !PXIE_NATIVE_DESK
@main
#endif
enum RecordRingTests {
    struct Shot {
        let decoder:LiveRefDecoder
        let ordinal:Int,prior:UInt64
        let reply:[UInt64],header:Data,log:Data
        let count,stride:Int
        var packets:Int {log.count/stride}
        let buffer:RecordRing.Buffer
        // A buffer that fills stops by itself, after its last record.
        var fills:Bool {buffer.policy == .fill && count==buffer.capacity(decoder.settings.points)}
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
        let asked:RecordRing.Buffer
        var edit:((Int,inout PXIeRecordRingReceipt)->Void)?
        var header:((inout PXIeRecordRingHeader)->Void)?
        var reply:((inout [UInt64])->Void)?
        var damage:((Int,UnsafeMutableRawPointer)->Void)?
        var fails=false
        var beforeArm:Bool?
        var requestStop=true
        // Records on the card when the host stops a buffer that fills.
        var backlog=0
        private(set) var cancelledAt:Int?,maximumHeld=0,beats:UInt32=0
        init(_ s:Shot,_ buffer:RecordRing.Buffer) {
            shot=s;asked=buffer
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
            damage?(i,data)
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
            precondition(host.pointee.policy==asked.policy.rawValue && host.pointee.limit==UInt32(asked.limit))
            precondition(PXIeRecordRingStopAction(host)==PXIeRecordRingKeepClosed)
            beats=PXIeRecordRingPulse(host)
            open()
            if let prepared=beforeArm {
                if requestStop {PXIeLiveRefCancel(control)}
                var v=Array(shot.reply.prefix(3))+[UInt64](repeating:0,count:13)
                v[5]=UInt64(RecordRing.Summary.End.cancelled.rawValue)
                v[12]=shot.prior
                v[13]=(UInt64(prepared ? 3:1)<<32)|UInt64(PXIeRecordRingIdleProof)
                reply?(&v)
                PXIeRecordRingSetPhase(h,PXIeRecordRingClosed.rawValue)
                return v
            }
            var n=0
            var status=PXIeRecordRingStatus()
            var kept=shot.packets
            while n<kept {
                if PXIeLiveRefCancelled(control) != 0 {
                    guard PXIeRecordRingStopAction(host)==PXIeRecordRingKeepClosed else {break}
                    // Like the driver: what is complete still arrives.
                    if kept==shot.packets {kept=min(kept,n+backlog)}
                }
                if n>=kept {break}
                let held=n-Int(PXIeRecordRingConsumed(host))
                precondition((0...capacity).contains(held))
                maximumHeld=max(maximumHeld,held)
                if held==capacity {usleep(50);continue}
                put(n);n+=1
                let entry=shot.receipt(n-1).withUnsafeBytes {$0.loadUnaligned(as:PXIeRecordRingReceipt.self)}
                status.published=UInt64(entry.sequence)+(entry.page==entry.pages ? 1:0)
                status.triggers=status.published+entry.overwritten
                status.overwritten=status.triggers-status.published
                status.runs=1;status.armedUS=900;status.gapUS=100
                PXIeRecordRingReport(h,&status)
                PXIeRecordRingPublish(h,UInt32(n))
                if n%37==0 {usleep(900)}
            }
            beats=PXIeRecordRingPulse(host) &- beats
            if fails {throw ScopeError("card")}
            var v=shot.reply
            if n<shot.packets {
                cancelledAt=n
                // The model stops earlier than the recorded run did.
                v[7]=UInt64(n);v[8]=status.overwritten;v[6]=UInt64(n)+v[8]+2;v[9]=2
                v[5]=v[5] & ~0xffffffff | UInt64(RecordRing.Summary.End.cancelled.rawValue)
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
        let peer=FleetBinding(switchID:77,controller:78,port:10,registryID:457,serviceID:274,bdf:"36:0:0")
        func calibration(_ id:FleetBinding)throws->TomicProfile {
            let table=try CalibrationReport(card:"A",entry:id.registryID,meta:words(16)) {_,n in words(n/8)}
            return TomicProfile(table,card:"A",registryID:table.registryID)!
        }
        let first=try calibration(id),second=try calibration(peer)
        let tx=id
        let shots=try (0..<Int(words(1)[0])).map { _->Shot in
            let v=words(17)
            let bus=LiveRefIO.Bus(rawValue:pxieLiveBusRole(UInt32(v[6])))
            let id=bus == .listener ? peer:tx,table=bus == .listener ? second:first
            var s=LiveRefSettings(id:id,input:Int(v[4]),rising:v[5]==1,steps:Int(v[3]),points:v[14]==0 ? Int(v[0])*4096:Int(v[14]),
                                  hold:true,batch:true,quarter:Int(v[1]),permille:Int(v[12]))
            s.io.divider=Int(v[2])
            s.dual=v[15]==1;s.holdoff=InputHoldoff(rawValue:Int(v[16]))!
            s.io.bus=bus
            s.compactGroup = !s.paged && (s.dual || bus != nil)
            if pxieLiveOneInput(UInt32(v[6])) != 0 {
                s.io.oneChannel=OneChannel(Int(v[6]&1))
                let band=pxieLiveIOBand(UInt32(v[6]))
                s.io.bandMHz=band==20 ? nil:band
                s.compactGroup=false
            } else if v[6] != 0 && bus==nil {s.io.source = .pfi1}
            precondition(s.io.key==UInt32(v[6]) && (s.grouped || RecordRing.supports(s)))
            let reply=words(Int(PXIeRecordRingWords)),head=take(Int(PXIeRecordRingReceiptOffset))
            let stride=256+(s.paged ? Int(PXIeRecordRingPacketBytes):s.points*4),count=Int(v[9])
            let profile=table.qualified(s.io.frontPreset)!
            return Shot(decoder:try LiveRefDecoder(s,profile:profile,binding:id.serviceID),ordinal:Int(v[7]),prior:v[8],
                        reply:reply,header:head,log:take(stride*Int(v[13])),count:count,stride:stride,
                        buffer:.init(policy:RecordRing.Policy(rawValue:UInt32(v[10]))!,limit:Int(v[11])))
        }
        precondition(at==file.count)
        return shots
    }

    static func replay(_ shot:Shot,as buffer:RecordRing.Buffer?=nil,base:RecordRing.Counters=RecordRing.Counters(),stopAfter:Int=Int.max,reference:Bool=false,
                       prepare:(Card)->Void={_ in},each:(LiveRefFrame,Int)->Void={_,_ in})throws->(Card,RecordRing.Summary,RecordRing.Counters,Bool) {
        let buffer=buffer ?? shot.buffer
        let card=Card(shot,buffer)
        prepare(card)
        var n=0,last=RecordRing.Counters()
        let decoder=try RecordRing.Decoder(shot.decoder,ordinal:shot.ordinal,prior:shot.prior,buffer:buffer,base:base,reference:reference)
        let end=try RecordRing.drain(decoder,ring:UnsafeRawPointer(card.ring),control:card.control,call:{try card.run()}) {frames,c in
            for f in frames {each(f,n);n+=1}
            precondition(c.received>=last.received && c.triggers>=last.triggers)
            last=c
            return n<stopAfter
        }
        precondition(n==end.summary.published)
        return (card,end.summary,end.counters,end.again)
    }

    static func roundTrip(_ samples:[LiveRefFrame],_ totals:RecordRing.Counters)throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:root)}
        var history=LiveRefHistory(capacity:samples.count,policy:.fill)
        try history.append(samples,totals,seconds:1)
        let folder=try RecordFile.save(history,in:root)
        func verifyFile(_ valid:Bool)throws {
            let tool=Process()
            tool.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
            tool.arguments=["-B","tools/verify_multi_record.py",folder.path]
            tool.standardOutput=FileHandle.nullDevice
            if !valid {tool.standardError=FileHandle.nullDevice}
            try tool.run()
            tool.waitUntilExit()
            precondition((tool.terminationStatus==0)==valid)
        }
        try verifyFile(true)
        let reopened=try RecordFile.open(folder)
        precondition(reopened.frames.count==samples.count && reopened.stream==totals)
        for (before,after) in zip(samples,reopened.frames) {
            guard let record=MemoryRecord(after) else {fatalError("missing in-memory slot")}
            precondition(before.bytes==after.bytes && before.event==after.event && before.zero==after.zero)
            precondition(before.settings==after.settings && before.slotIdentity != after.slotIdentity)
            let tiles=try RecordEnvelope.tiles(record)
            precondition(tiles.count==RecordEnvelope.columns)
            for start in [0,before.points/2,before.points-DeepBuffer.detail] {
                let f=try record.frame(first:start)
                precondition(f.bytes==before.bytes[start*4..<(start+DeepBuffer.detail)*4] && f.zero==before.zero-Double(start))
            }
            rejects {_=try record.frame(first:-2)}
            rejects {_=try record.frame(first:before.points-2,count:4)}
        }
        let manifest=folder.appendingPathComponent(RecordFile.manifest)
        var info=try JSONSerialization.jsonObject(with:Data(contentsOf:manifest)) as! [String:Any]
        var list=info["records"] as! [[String:Any]]
        list[0]["triggerSample"]=samples[0].zero+1
        info["records"]=list
        let original=try Data(contentsOf:manifest)
        try JSONSerialization.data(withJSONObject:info).write(to:manifest)
        rejects {_=try RecordFile.open(folder)}
        try verifyFile(false)
        try original.write(to:manifest)
        let file=try FileHandle(forWritingTo:folder.appendingPathComponent(RecordFile.codes))
        try file.write(contentsOf:Data([samples[0].bytes[0]^64]))
        try file.close()
        rejects {_=try RecordFile.open(folder)}
        try verifyFile(false)
    }

    static func pages(_ shots:[Shot])throws {
        precondition(shots.count==4)
        var seen=0,odd=0,skips=0
        for shot in shots {
            let s=shot.decoder.settings
            let decoder=try RecordRing.Decoder(shot.decoder,ordinal:shot.ordinal,prior:shot.prior,buffer:shot.buffer)
            precondition(decoder.capacity==8 && decoder.slots==(1<<29)/(s.points+288))
            rejects {_=try s.request(shot.ordinal)}
            var samples=[LiveRefFrame]()
            let (_,end,counters,_)=try replay(shot,each:{frame,_ in
                samples.append(frame)
                let e=frame.event!,written=frame.header[22]
                let t=frame.timing!,start=UInt64(t.referenceGroup-s.visibleBefore/2)
                let ref=Double(t.referenceGroup-Int(start))*2+t.groupFraction*2
                precondition(start*8+UInt64(s.points*4)+256<=written)
                precondition(frame.points==s.points && frame.zero==ref && frame.slotIdentity != nil)
                precondition(abs(ref-Double(s.visibleBefore))<2 && frame.transfers==e.transfers)
                if written%128 != 0 {odd+=1}
                skips+=e.missed
                seen+=1
                // Independently regenerate the card model's signal, including
                // the very first and last groups of an odd STOP.
                frame.bytes.withUnsafeBytes {raw in
                    for i in 0..<s.points/2 {
                        var x=(start+UInt64(i)) &* 0x9e3779b97f4a7c15
                        x=x &+ (UInt64(e.record)<<40) &+ (UInt64(e.run+1) &* 0xd1b54a32d192ed03)
                        x ^= x>>29
                        x &*= 0xbf58476d1ce4e5b9
                        x ^= x>>32
                        precondition(raw.loadUnaligned(fromByteOffset:i*8,as:UInt64.self)==x & 0xffc0ffc0ffc0ffc0)
                    }
                }
            })
            try roundTrip(samples,counters)
            precondition(end.published==shot.count && counters.received==shot.count &&
                         end.witnesses==shot.count && end.end==(shot.fills ? .full:.cancelled))
        }
        precondition(seen==14 && odd>0 && skips>0)
        let a=shots[0]
        rejects {_=try replay(a,prepare:{$0.header={$0.depthProtocol=0}})}
        rejects {_=try replay(a,prepare:{$0.header={$0.leadHigh=1}})}
        rejects {_=try replay(a,prepare:{$0.header={$0.trailHigh=1}})}
        for change in [{$0.page+=1},{$0.pages+=1},{$0.seek+=128},{$0.overlap+=128},{$0.bytes+=128},
                       {$0.written+=64},{$0.armedUS+=1},{$0.observedUS+=1},{$0.event.3^=1},{$0.slot+=1},
                       {$0.sequence+=1},{$0.skipGroups+=1},{$0.dma.0.index+=1},{$0.flags^=2}]
                        as [(inout PXIeRecordRingReceipt)->Void] {
            rejects {_=try replay(a,prepare:{$0.edit={i,x in if i==2 {change(&x)}}})}
        }
        // Corrupt the independent witness, a low ADC bit and the overlap.
        for index in 0...2 {
            rejects {_=try replay(a,prepare:{$0.damage={i,p in if i==index {
                p.assumingMemoryBound(to:UInt8.self).pointee ^= index==1 ? 1:64
            }}})}
        }
        for depth in LiveRefSettings.recordSizes.dropFirst(3) {
            let n=(1<<29)/(depth+288)
            precondition(RecordRing.Buffer.full.total(depth)==n && RecordRing.Buffer.circular.capacity(depth)==n)
            precondition(RecordRing.Buffer.circular.total(depth)==(n==1 ? 1:n*2))
            precondition(RecordRing.Memory.mib512.slots(depth)==0)
        }
        print("Multi-record: \(seen) full slots, \(odd) odd STOPs, \(skips) overwritten. Every sample, seam and witness verified.")
    }

    /// The driver may exhaust the restart budget after delivering good
    /// records. Simulate the producer transition after receipt decoding.
    static func recovery(_ shot:Shot)throws {
        var sample=[LiveRefFrame]()
        _=try replay(shot,stopAfter:8,each:{f,i in if i<5 {sample.append(f)}})
        precondition(sample.count==5)
        let arm=shot.ordinal+3
        let s=sample[0].settings
        var before=RecordRing.Counters()
        before.received=2;before.triggers=sample[1].id+3
        before.overwritten=before.triggers-3;before.discarded=1;before.arms=3
        before.armedUS=90;before.gapUS=10
        var h=LiveRefHistory(capacity:3)
        try h.append(.records(Array(sample.prefix(2)),before),seconds:2)
        func next(_ index:Int,_ ordinal:Int,_ prior:UInt64,quiet:Bool=false,drop:Bool=false)throws->LiveRefFrame {
            let f=sample[index]
            var p=f.header
            p[0]=UInt64(PXIeLiveRefVersion)<<32 | 0x52454631
            p[2]=try s.request(ordinal)
            p[14]=prior
            p[7]=quiet ? 0x100000005:0x10000000a
            if quiet {
                p[3]=0
                for i in 15...20 {p[i]=0}
                p[22]=drop ? 0x53544f5000000200:0
                p[30]=drop ? 1:0
            }
            return LiveRefFrame(settings:s,ordinal:ordinal,scales:f.scales,activeMV:f.activeMV,
                    rearmMV:f.rearmMV,timing:quiet ? nil:f.timing,header:p,bytes:quiet ? Data():f.bytes,
                    tableSHA256:f.tableSHA256)
        }
        let last=sample[1].reference
        rejects {try h.append(.frame(next(2,arm,last)),seconds:2)}
        var fill=LiveRefHistory(capacity:3,policy:.fill)
        try fill.append(.records(Array(sample.prefix(2)),before),seconds:2)
        rejects {try fill.append(.softwareRearm("fault"),seconds:2)}
        try h.append(.softwareRearm("fault"),seconds:2.5)
        let stopped=h
        precondition(stopped.frames.map(\.id)==sample.prefix(2).map(\.id) && stopped.hits==2 &&
                     stopped.attempts==3 && stopped.seconds==2.5 && stopped.waitingRatio==nil)
        rejects {try h.append(.softwareRearm("again"),seconds:3)}
        rejects {try h.append(.records([],before),seconds:3)}
        rejects {try h.append(.frame(next(2,arm,last-1)),seconds:3)}
        rejects {try h.append(.frame(next(2,shot.ordinal,last)),seconds:3)}
        rejects {try h.append(.frame(next(2,arm,last)),seconds:0.1)}
        try h.append(.frame(next(2,arm,last,quiet:true)),seconds:6)
        try h.append(.frame(next(2,arm+1,last,quiet:true,drop:true)),seconds:7)
        precondition(h.frames.count==2 && h.waits==1 && h.discarded==2 && h.discardedAtStop==1)
        let f=try next(2,arm+2,last)
        try h.append(.frame(f),seconds:8)
        let number=before.triggers+2
        precondition(h.frames.last!.id==number && h.frames.last!.label=="\(number)" &&
                     h.frames.last!.event==nil && h.frames.last!.ordinal==f.ordinal && f.header==h.frames.last!.header)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:root)}
        let folder=try RecordFile.save(h,in:root)
        let reopened=try RecordFile.open(folder)
        precondition(reopened.frames.map(\.id)==h.frames.map(\.id) && reopened.stream==h.stream)
        for i in 0..<3 {
            precondition(h.frames[i].bytes==reopened.frames[i].bytes && reopened.frames[i].bytes==sample[i].bytes)
            precondition(reopened.frames.index(of:h.frames[i].id)==i)
        }
        let manifest=folder.appendingPathComponent(RecordFile.manifest)
        var info=try JSONSerialization.jsonObject(with:Data(contentsOf:manifest)) as! [String:Any]
        var rows=info["records"] as! [[String:Any]]
        rows[2]["continuedTrigger"]=number+1
        info["records"]=rows
        try JSONSerialization.data(withJSONObject:info).write(to:manifest)
        rejects {_=try RecordFile.open(folder)}
        for i in 3...4 {try h.append(.frame(next(i,arm+i,sample[i-1].reference)),seconds:Double(6+i))}
        let c=h.stream!
        precondition(h.frames.map(\.id)==[number,number+1,number+2] && c.received==5 && h.hits==5 &&
                     c.arms==h.attempts && h.attempts==8 && c.triggers==c.overwritten+c.received+c.discarded)
        let replayed=try RecordFile.open(RecordFile.save(h,in:root))
        precondition(replayed.frames.map(\.id)==h.frames.map(\.id) && replayed.stream==c)
        print("Recovery: stopped during switch, late loss, retained history, first and last overwrite, archive and counter guards passed")
    }

    static func collect(_ shot:Shot)throws->RecordGroupUpdate.Member {
        let h=shot.header.withUnsafeBytes {$0.loadUnaligned(as:PXIeRecordRingHeader.self)}
        let s=shot.decoder.settings,arm=RecordArm(h.group)
        try arm.verify(s,ordinal:shot.ordinal,count:2,fixture:false)
        var frames=[LiveRefFrame]()
        let (_,end,counts,again)=try replay(shot,each:{f,i in
            var f=f
            f.segment=i;f.recordArm=arm
            frames.append(f)
        })
        precondition(frames.count==2 && counts.triggers==2 && end.arms==1 && !again)
        for edit in [{$0.group.role+=1},{$0.group.holdoffTicks+=1},{$0.group.io^=1},{$0.group.ordinal+=1}]
                    as [(inout PXIeRecordRingHeader)->Void] {
            rejects {_=try replay(shot,prepare:{$0.header=edit})}
        }
        rejects {_=try replay(shot,as:.circular)}
        return .init(frames:frames,counters:counts,arms:[arm])
    }

    static func groups(_ shots:[Shot])throws {
        precondition(shots.count==3)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let a=try collect(shots[0]),b=try collect(shots[1]),c=try collect(shots[2])
        for (member,peer) in [(a,nil),(c,Optional(b))] {
            var u=RecordGroupUpdate(source:member,listener:peer)
            let source=member.frames[0].settings
            var setup=source
            setup.io.bus=nil
            let link=try peer.map {try LiveBusPlan(setup,listener:$0.frames[0].settings.id)}
            let plan=try RecordGroupPlan(source,bus:link,buffer:.init(policy:.fill,limit:2))
            var cursor=RecordGroupCursor()
            try u.finish(plan,cancelled:false,cursor:&cursor)
            precondition(u.complete && !u.partial)
            func history(_ member:RecordGroupUpdate.Member)throws->LiveRefHistory {
                var run=LiveRefHistory(capacity:2,policy:.fill)
                try run.appendGroup(member,partial:false,seconds:0.2)
                precondition(run.hits==2 && run.attempts==1 && run.full)
                return run
            }
            let folder=try RecordFile.save(history(member),listener:peer.map(history),in:root)
            let file=try RecordFile.openGroup(folder)
            let verifier=Process()
            verifier.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
            verifier.arguments=["-B","tools/verify_multi_record.py",folder.path]
            verifier.standardOutput=FileHandle.nullDevice
            try verifier.run();verifier.waitUntilExit()
            precondition(verifier.terminationStatus==0)
            precondition(file.source.frames.last?.bytes==member.frames[1].bytes && file.source.frames.last?.segment==1 &&
                         file.listener?.frames.first?.recordArm==peer?.arms.first && file.listener?.frames.last?.bytes==peer?.frames.last?.bytes)
            for depth in LiveRefSettings.recordSizes.dropFirst(3) {
                let next=LiveRefSettings(id:setup.id,input:0,rising:true,steps:0,points:depth,hold:true,batch:true,
                                        quarter:2,dual:true,holdoff:.us5000,io:setup.io)
                let bus=try peer.map {try LiveBusPlan(next,listener:$0.frames[0].settings.id)}
                let s=bus?.source ?? next
                let p=try RecordGroupPlan(s,bus:bus,buffer:.circular)
                precondition(p.capacity>=2 && p.capacity%2==0 && p.physical.limit==(depth<1<<28 ? 2:1) &&
                             s.splitPair==(depth>=1<<28) && s.comparatorTicks==(s.splitPair ? 0:781250))
                rejects {_=try RecordGroupPlan(s,bus:bus,buffer:.single)}
            }
            var short=u
            short.source.frames.removeLast()
            rejects {try short.finish(plan,cancelled:true,cursor:&cursor)}
            if peer != nil {
                rejects {_=try RecordFile.save(history(member),in:root)}
                try FileManager.default.removeItem(at:folder.appendingPathComponent(RecordFile.receiver))
                rejects {_=try RecordFile.openGroup(folder)}
                var delta=RecordGroupCursor()
                try delta.accept(11,20);try delta.accept(20,30)
                rejects {try delta.accept(30,42)}
                var stopped=RecordGroupUpdate(source:member,listener:.init())
                rejects {try stopped.finish(plan,cancelled:false,cursor:&delta)}
                try stopped.finish(plan,cancelled:true,cursor:&delta)
                precondition(stopped.partial && stopped.source.frames.isEmpty && stopped.source.counters.discarded==2 &&
                             stopped.source.counters.received==0 && stopped.listener?.counters.triggers==0)
            }
        }
        print("Records: local / PXI paired MR replay, whole-group retention, shared timing, missing files and short STOP passed")
    }

    static func reference(_ shot:Shot,after next:Shot)throws->QuadCalibration {
        let s=shot.decoder.settings
        let ch=s.input
        precondition(QuadReference.accepts(s) && s.io.oneChannel?.input==ch)
        rejects {_=try replay(shot)}
        rejects {_=try replay(shot,as:.single,reference:true)}
        rejects {_=try replay(shot,reference:true,prepare:{$0.header={$0.referenceTag=0}})}
        let order=ch==0 ? [2,3,0,1]:[1,0,3,2]
        var totals=RecordRing.Counters()
        func sample(_ changed:Bool=false,rearm:Bool=false,drift:Bool=false)throws->[LiveRefFrame] {
            let arm=rearm ? next:shot
            var result=[LiveRefFrame]()
            // Use the real virtual-driver headers, counts and DMA receipts.
            // Only replace the simulated payload with known sine samples.
            let (_,_,counts,_)=try replay(arm,reference:true,prepare:{$0.damage={i,p in
                let columns=(changed && i==1) ? Array(order.reversed()):order
                let data=p.assumingMemoryBound(to:Int16.self)
                for k in 0..<(s.samples/4) {
                    for (phase,column) in columns.enumerated() {
                        let t=Double(k*800+phase*200+column*3)+Double(i*1037)+(rearm ? 227:0)
                        let gain=drift && column==1 ? 1.03:1
                        let v=gain*(230+Double(column))*cos(t*2*Double.pi*193.7e-6)+Double(column)
                        data[k*4+column]=Int16(v.rounded())<<6
                    }
                }
            }},each:{frame,_ in result.append(frame)})
            totals=counts
            return result
        }
        let frames=try sample()
        var measurement=try QuadReference.Measurement(s,(frames,totals))
        let survey=measurement.survey
        guard let model=survey.candidate,let independent=survey.independent else {fatalError(survey.rejection ?? "reference")}
        precondition(survey.records==2 && model.order==order && independent.fit==model.result.fit &&
                     independent.groupsPerSet==32768 && independent.maxSkewPS<0.3)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        let single=try measurement.save(in:root)
        let plain=try RecordFile.open(single)
        precondition(measurement.count==2 && plain.frames.count==2)
        let verified=try sample(rearm:true)
        try measurement.confirm(s,(verified,totals))
        let bundle=try measurement.save(in:root)
        let folder=bundle.appendingPathComponent("first"),second=bundle.appendingPathComponent("rearm")
        let items=try FileManager.default.contentsOfDirectory(atPath:bundle.path)
        precondition(Set(items)==["first","rearm","report.json"] && measurement.count==4)
        let check=try RecordFile.open(second)
        precondition(check.frames.map(\.bytes)==verified.map(\.bytes))
        let report=try JSONSerialization.jsonObject(with:Data(contentsOf:bundle.appendingPathComponent("report.json"))) as! [String:Any]
        precondition(report["records"] as? Int==2 && report["rearmRecords"] as? Int==2)
        let empty=try QuadReference.Measurement(s,([],RecordRing.Counters()))
        rejects {_=try empty.save(in:root)}
        // Fail after staging the first arm. Neither a partial bundle nor
        // a misleading single-arm folder may escape the failed export.
        var broken=try QuadReference.Measurement(s,(frames,plain.stream!))
        try broken.confirm(s,(verified,.init()))
        rejects {_=try broken.save(in:root)}
        let kept=try FileManager.default.contentsOfDirectory(atPath:root.path)
        precondition(Set(kept)==[single.lastPathComponent,bundle.lastPathComponent])
        let checker=Process(),pipe=Pipe()
        checker.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        checker.arguments=["-B","tools/verify_quad_tone.py"]+(ch==0 ? [bundle.path]:[folder.path,"--rearm",second.path])
        checker.standardOutput=pipe
        try checker.run()
        let output=pipe.fileHandleForReading.readDataToEndOfFile()
        checker.waitUntilExit()
        guard checker.terminationStatus==0,
              let json=try JSONSerialization.jsonObject(with:output) as? [String:Any],
              json["internal_reference"] as? Bool==true,json["sampled_input"] as? Int==ch,
              json["rearm_checked"] as? Bool==true,(json["validation"] as? [[String:Any]])?.count==4,
              (json["report_verified"] as? Bool ?? false)==(ch==0),
              let values=json["columns"] as? [String:Any],values["order"] as? [Int]==order,
              let phase=values["skew_ps"] as? [Double],let gain=values["gain"] as? [Double],
              phase.count==4,gain.count==4 else {fatalError("Internal tone independent replay")}
        for i in 0..<4 {
            precondition(abs(phase[i]-model.result.fit.skewPS[i])<0.3)
            precondition(abs(gain[i]-model.result.fit.gain[i])<0.0004)
        }
        // Opt-in only. Keep pristine, clearly labeled examples outside
        // the negative tests below. Never replace an existing folder.
        if let path=ProcessInfo.processInfo.environment["SCOPEDESK_TEST_QUAD_EXAMPLES"],!path.isEmpty {
            let parent=URL(fileURLWithPath:path,isDirectory:true)
            try FileManager.default.createDirectory(at:parent,withIntermediateDirectories:true)
            let name="Synthetic-CH\(ch)-\(s.io.bandwidth)MHz"
            let example=parent.appendingPathComponent(name,isDirectory:true)
            try FileManager.default.copyItem(at:bundle,to:example)
            let note="Offline synthetic data from RecordRingTests. No device was used. These coefficients are for tests only.\n"
            try Data(note.utf8).write(to:example.appendingPathComponent("SYNTHETIC.txt"),options:.withoutOverwriting)
        }
        let duplicate=Process()
        duplicate.executableURL=checker.executableURL
        if ch==0 {
            duplicate.arguments=["-B","tools/verify_quad_tone.py",folder.path,"--rearm",folder.path]
        } else {
            var bad=report
            bad["input"]=0
            try JSONSerialization.data(withJSONObject:bad).write(to:bundle.appendingPathComponent("report.json"))
            duplicate.arguments=["-B","tools/verify_quad_tone.py",bundle.path]
        }
        duplicate.standardOutput=FileHandle.nullDevice
        duplicate.standardError=FileHandle.nullDevice
        try duplicate.run();duplicate.waitUntilExit()
        precondition(duplicate.terminationStatus != 0)
        let cache=QuadCalibrationCache.shared
        cache.install(model)
        precondition(!model.qualified && cache.current(s)==nil)
        var repeated=measurement.survey
        guard let accepted=repeated.candidate,accepted.qualified else {fatalError("ADC re-entry")}
        precondition(accepted.result==model.result && accepted.confirmation?.ordinal==next.ordinal &&
                     accepted.checks.count==4 && accepted.maximumSkewPS<0.3)
        rejects {try repeated.confirm(s,frames:verified)}
        var reused=survey
        rejects {try reused.confirm(s,frames:frames)}
        for invalid in [[],Array(verified.prefix(1)),try sample(true,rearm:true),try sample(rearm:true,drift:true)] {
            var failed=survey
            try failed.confirm(s,frames:invalid)
            precondition(failed.candidate==nil && failed.rejection != nil)
        }
        cache.install(accepted)
        precondition(cache.current(s)==accepted && cache.snapshot(shot.decoder,ordinal:next.ordinal)==nil)
        let saved=try RecordFile.open(folder)
        precondition(saved.frames.count==2 && saved.frames.allSatisfy {$0.internalQuadReference && $0.quad==nil})
        let recovered=try QuadReference.Survey(s,frames:Array(saved.frames))
        precondition(recovered.candidate==model && recovered.independent==independent)
        let url=folder.appendingPathComponent(RecordFile.manifest)
        var info=try JSONSerialization.jsonObject(with:Data(contentsOf:url)) as! [String:Any]
        info["internalReferenceHz"]=nil
        try JSONSerialization.data(withJSONObject:info).write(to:url)
        rejects {_=try RecordFile.open(folder)}
        let again=try sample()
        precondition(again.allSatisfy {$0.quad==nil})
        let failed=try QuadReference.Survey(s,frames:sample(true))
        precondition(failed.candidate==nil && failed.independent==nil && failed.rejection != nil)
        for length in 0...1 {
            let partial=try QuadReference.Survey(s,frames:Array(frames.prefix(length)))
            precondition(partial.candidate==nil && partial.rejection=="missingReference")
        }
        rejects {_=try QuadReference.Survey(s,frames:Array(frames.reversed()))}
        rejects {_=try QuadReference.Survey(s,frames:[frames[0],frames[0]])}
        var unrelated=s;unrelated.quarter=1
        rejects {_=try QuadReference.Survey(unrelated,frames:frames)}
        cache.remove(s.id,key:s.io.key)
        precondition(cache.current(s)==nil)
        cache.install(accepted)
        cache.invalidate(s.id)
        precondition(cache.current(s)==nil)
        return accepted
    }
    // A refused converter transition never owns a DMA slot. A tagged
    // reply alone cannot clear a fault or consume the next Live ordinal.
    static func unarmed(_ shot:Shot)throws {
        let s=shot.decoder.settings,id=s.id,key=s.io.key,one=s.io.oneChannel!
        let clock=(15<<25) | (236<<14) | (4<<10) | (226<<1)
        func pair(_ a:Int,_ b:Int)->UInt64 {UInt64(a)|UInt64(b)<<32}
        let before=["LiveRefOrdinal":3,"LiveRefVerifiedThrough":3,"LiveRefIO":23,
                    "LiveRefReference":87,"LiveRefBatch":1,"RollingRound":0]
        for skew in [false,true] {
            let pre=skew ? clock:0,stage=skew ? 4:1,fault=skew ? 0:20
            let lanes=skew ? 0x02020102:0
            let words:[UInt64]=[UInt64(PXIeStampAPI),id.registryID,pair(Int(key),one.mode),pair(5,4),
                pair(pre,clock),pair(860000,861000),pair(lanes,0x02020202),pair(stage,fault),0,
                pair(4,0),0,0,1800000,0,1,UInt64(PXIeLiveOneTag)]
            let card=Card(shot,shot.buffer)
            let decode=try RecordRing.Decoder(shot.decoder,ordinal:4,prior:87,buffer:shot.buffer)
            do {
                _=try RecordRing.drain(decode,ring:UnsafeRawPointer(card.ring),control:card.control,
                                        call:{words}) {frames,_ in precondition(frames.isEmpty);return true}
                fatalError("Unarmed request returned a successful ring")
            } catch let declined as OneChannel.Unarmed {precondition(declined.words==words)}
            var p=before
            for field in ["PCICommand","LiveRefInFlight","MultiRecordInFlight","MultiRecordEnd","MultiRecordFault",
                          "MultiRecordProof","MultiRecordCommitted","MultiRecordArms","MultiRecordTriggers",
                          "MultiRecordPublished","MultiRecordOverwritten","MultiRecordDiscarded","MultiRecordTransfers",
                          "QuadReferenceTag","QuadReferenceSelected","QuadReferenceReleased","OneChannelVerified",
                          "OneChannelCaptureUS","OneChannelHomeError","OneChannelAt","OneChannelValue"] {p[field]=0}
            p.merge(["MultiRecordIO":Int(key),"MultiRecordOrdinal":4,"MultiRecordRestored":1,
                     "OneChannelStreaming":1,"OneChannelKey":Int(key),"OneChannelMode":one.mode,
                     "OneChannelRestored":1,"OneChannelElapsed":1800000,"OneChannelStatus":5,
                     "OneChannelHomeStage":4,"OneChannelPreAlignment":pre,"OneChannelPostAlignment":clock,
                     "OneChannelPreAlignUS":860000,"OneChannelPostAlignUS":861000,
                     "OneChannelLanes":lanes,"OneChannelHomeLanes":0x02020202,
                     "OneChannelStage":stage,"OneChannelError":fault]) {_,_ in fatalError()}
            func receipt(_ values:[String:Int])throws->OneChannel.Failure {
                try one.restoredRefusal(words,id:id,key:key,ordinal:4,before:before,after:values)
            }
            let result=try receipt(p)
            precondition(result.restored && result==(skew ? .lanes(lanes):.refused(stage:1,fault:5)))
            for field in p.keys {
                var bad=p;bad[field]=nil
                rejects {_=try receipt(bad)}
                bad[field]=p[field]!+1
                rejects {_=try receipt(bad)}
            }
            rejects {_=try replay(shot,prepare:{$0.reply={reply in reply=words}})}
        }
    }
    /// Break a single independently checked fact at a time. In particular
    /// a different voltage range can have exactly the same zero code.
    static func damagedQuad(_ folder:URL,channel:Int)throws {
        typealias Object=[String:Any]
        let manifest=folder.appendingPathComponent(RecordFile.manifest)
        let samples=folder.appendingPathComponent(RecordFile.codes)
        let plain=try Data(contentsOf:manifest)
        let original=try JSONSerialization.jsonObject(with:plain) as! Object
        func test(_ label:String,_ mutate:(inout Object)->Void)throws {
            var info=original
            mutate(&info)
            try JSONSerialization.data(withJSONObject:info).write(to:manifest)
            rejects({_=try RecordFile.open(folder)},label)
            let verify=Process()
            verify.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
            verify.arguments=["-B","tools/verify_multi_record.py",folder.path]
            verify.standardOutput=FileHandle.nullDevice
            verify.standardError=FileHandle.nullDevice
            try verify.run();verify.waitUntilExit()
            precondition(verify.terminationStatus==2,"Independent reader accepted "+label)
        }
        // Make sure a change of JSON encoder by itself still passes.
        try JSONSerialization.data(withJSONObject:original).write(to:manifest)
        _=try RecordFile.open(folder)
        for field in ["offsetDAC","scale","columns"] {
            try test(field) {info in
                var scales=info["scales"] as! [Object]
                var scale=scales[channel]
                switch field {
                case "scale":
                    for k in ["mvPerCode","zeroMV"] {scale[k]=(scale[k] as! Double)*2}
                case "offsetDAC":scale[field]=(scale[field] as! Int)+1
                default:scale[field]=[3,1,2,0]
                }
                scales[channel]=scale
                info["scales"]=scales
            }
        }
        try test("missing re-entry qualification") {info in
            var profile=info["quad"] as! Object
            profile["confirmation"]=nil
            info["quad"]=profile
        }
        try test("stale re-entry ordinal") {info in
            var profile=info["quad"] as! Object
            var proof=profile["confirmation"] as! Object
            proof["ordinal"]=profile["ordinal"]
            profile["confirmation"]=proof
            info["quad"]=profile
        }
        for i in [2,21,23] {
            try test("receipt \(i)") {info in
                var records=info["records"] as! [Object]
                var header=records[0]["header"] as! [NSNumber]
                header[i]=NSNumber(value:header[i].uint64Value^1)
                records[0]["header"]=header
                info["records"]=records
            }
        }
        let raw=try Data(contentsOf:samples)
        var broken=raw
        broken[broken.count-2]^=1
        try broken.write(to:samples)
        try test("repacked sample") {$0["sha256"]=RecordStorage.hex(SHA256.hash(data:broken))}
        try raw.write(to:samples)
        try plain.write(to:manifest)
        _=try RecordFile.open(folder)
    }

    /// Check the real host page planner even at 2 GiB without reserving a
    /// second, equally large test record. Times on either side of a group
    /// boundary exercise the fine-time borrow as well as slot wraparound.
    static func quadSlots(_ id:FleetBinding)throws {
        var cases=0
        for depth in LiveRefSettings.recordSizes.dropFirst(3) {
            let bytes=(depth+288)*4
            var rotations=Set<Int>()
            for position in [0,1,49,137,250,317,500,663,750,999,1000] {
                var s=LiveRefSettings(id:id,input:0,rising:true,steps:0,points:depth,hold:true,batch:true,
                                      quarter:2,io:LiveRefIO(oneChannel:OneChannel(1)))
                s.position=position
                precondition(s.samples==2*depth && s.sampleBefore==s.visibleBefore*2)
                for extra in [0,1,bytes/64-11,bytes/64-10,bytes/64+1] {
                    let dt=s.leadTicks+extra,ref=UInt64(dt+100),written=(dt+s.trailTicks)*64
                    for borrow in [false,true] {
                        let fine=(ref<<12) | (borrow ? 0x06e:0x16e)
                        guard let t=AnalogTiming(start:100,reference:ref,fine:fine,bounds:70...170,
                                                 divisor:1,triggered:true) else {fatalError("quad timestamp")}
                        let plan=try RecordRing.Slot(s,t,written:written)
                        precondition(plan.bytes==bytes && plan.rotation==(extra*64+640-(borrow ? 8:0))%bytes)
                        rotations.insert(plan.rotation)
                        let sample=Double(s.sampleBefore)+(borrow ? 3.2:1.2)
                        precondition(abs(plan.trigger*2-sample)<1e-6)
                        let witness=plan.seek(0),reference=(dt*64-(borrow ? 8:0))%bytes
                        precondition(witness>=0 && witness+RecordRing.Slot.check<=bytes)
                        precondition(witness<=reference && reference+8<=witness+RecordRing.Slot.check)
                        var prior=0
                        for page in 1...plan.pages {
                            let at=plan.seek(page)
                            precondition(at%128==0 && (page==1 ? at==0 :
                                prior<at && at+Int(PXIeStreamOverlap)<=prior+RecordRing.Slot.size))
                            prior=at
                        }
                        precondition(prior+RecordRing.Slot.size==bytes)
                        if bytes==1<<31 {precondition(plan.pages+1==4371)}
                        rejects {_=try RecordRing.Slot(s,t,written:written+1)}
                        cases+=1
                    }
                }
            }
            precondition(rotations.isSuperset(of:[0,bytes-8,bytes-64]))
        }
        precondition(cases==13*11*5*2)
        print("Quad host: 1430 timing/rotation cases, trigger witnesses, every page and overlap through 2 GiB passed")
    }

    /// The two largest depths have one physical slot. Replay only the
    /// group boundary here. Slot contents are checked by the DMA sweep.
    static func quadSplit(_ live:LiveRefDecoder)throws {
        let setup=live.settings
        for depth in [1<<28,LiveRefSettings.largestRecord] {
            for hold in InputHoldoff.allCases {
                let s=LiveRefSettings(id:setup.id,input:setup.input,rising:true,steps:0,points:depth,
                                      hold:true,batch:true,quarter:2,dual:true,holdoff:hold,io:setup.io)
                let plan=try RecordGroupPlan(s,buffer:.circular)
                precondition(plan.calls==2 && s.armRecords==1 && s.comparatorTicks==0 && plan.capacity==2)
                func group(_ first:Int,_ arms:Int,_ hits:Int,base:RecordRing.Counters = .init())throws->RecordGroupUpdate {
                    var u=RecordGroupUpdate()
                    u.source.counters=base
                    for i in 0..<arms {
                        let n=first+i,hit=i<hits,ref=UInt64(n)*500_000_000,at=UInt64(n)*3_200_000
                        var h=PXIeRecordGroupStamp()
                        h.ordinal=UInt32(n);h.io=s.io.key;h.armed=h.ordinal;h.stopped=h.ordinal
                        h.armedUS=at;h.stoppedUS=at+250_000;h.count=hit ? 1:0
                        let stamp=RecordArm(h)
                        try stamp.verify(s,ordinal:n,count:hit ? 1:0,fixture:false)
                        u.source.arms.append(stamp)
                        u.source.counters.arms+=1
                        guard hit else {continue}
                        let t=AnalogTiming(start:ref-UInt64(s.leadTicks),reference:ref,fine:(ref<<12)|0x16e,
                                           bounds:70...170,divisor:1,triggered:true)!
                        var header=[UInt64](repeating:0,count:PXIeLiveRefWords)
                        header[14]=ref-500_000_000;header[15]=ref
                        u.source.counters.triggers+=1;u.source.counters.received+=1
                        let event=RecordRing.Event(number:u.source.counters.triggers,missed:0,run:0,record:0,
                                armedUS:at,observedUS:at+240_000,readUS:at+260_000,publishedUS:at+3_000_000,
                                dmaUS:2_740_000,transfers:depth==1<<28 ? 2186:4371,backlog:0)
                        let frame=LiveRefFrame(settings:s,ordinal:n,scales:live.scales,activeMV:0,rearmMV:0,
                                timing:t,header:header,bytes:Data(),segment:i,event:event,recordArm:stamp)
                        u.source.frames.append(frame)
                    }
                    return u
                }
                var cursor=RecordGroupCursor(),initial=try group(11,2,2)
                try initial.finish(plan,cancelled:false,cursor:&cursor)
                var ring=LiveRefHistory(capacity:2)
                try ring.appendGroup(initial.source,partial:false,seconds:7)
                precondition(ring.frames.map(\.ordinal)==[11,12])
                for arms in 1...2 {
                    // STOP between arms, or after the next ARM but before
                    // its trigger. Only one unmatched record is discarded.
                    var stop=try group(13,arms,1,base:initial.source.counters)
                    var incomplete=stop
                    rejects {try incomplete.finish(plan,cancelled:false,cursor:&cursor)}
                    try stop.finish(plan,cancelled:true,cursor:&cursor)
                    var kept=ring
                    try kept.appendGroup(stop.source,partial:stop.partial,seconds:14)
                    precondition(stop.partial && !stop.complete && kept.partials==1 && kept.discarded==1)
                    precondition(kept.frames.map(\.ordinal)==[11,12] && kept.hits==2 && kept.stream?.triggers==3)
                    // A subsequent request on this binding has a fresh
                    // session counter and the next hardware ordinal.
                    var again=try group(13+arms,2,2)
                    try again.finish(plan,cancelled:false,cursor:&cursor)
                    var fill=LiveRefHistory(capacity:2,policy:.fill)
                    try fill.appendGroup(again.source,partial:false,seconds:7)
                    precondition(fill.full && fill.frames.map(\.ordinal)==[13+arms,14+arms] && fill.discarded==0)
                }
                var last=try group(13,2,2,base:initial.source.counters)
                try last.finish(plan,cancelled:true,cursor:&cursor)
                try ring.appendGroup(last.source,partial:last.partial,seconds:14)
                precondition(ring.frames.map(\.ordinal)==[13,14] && ring.hits==4 && ring.discarded==0)
                var invalid=try group(13,2,1)
                invalid.source.counters.received=0;invalid.source.counters.triggers=0
                rejects {try invalid.finish(plan,cancelled:true,cursor:&cursor)}
            }
        }
    }

    static func quad(_ all:[Shot])throws {
        precondition(all.count==12)
        let band=all[0].decoder.settings.io.bandwidth
        if band==20 {try quadSlots(all[0].decoder.settings.id)}
        precondition([20,175,300].contains(band) && all.allSatisfy {$0.decoder.settings.io.bandwidth==band})
        let profiles=try [reference(all[0],after:all[1]),reference(all[2],after:all[3])]
        print("Reference DMA: 2 inputs × 2 alignments × 2 records, same-fit verification, missing, repeated, reordered and drifted re-arms rejected")
        let shots=Array(all.dropFirst(4))
        for ch in 0...1 {
            for dual in [false,true] {
                try unarmed(shots.first {$0.decoder.settings.io.oneChannel?.input==ch && $0.decoder.settings.dual==dual}!)
            }
        }
        for channel in 0...1 {
            try quadSplit(shots.first {$0.decoder.settings.io.oneChannel?.input==channel}!.decoder)
        }
        print("Quad split pairs: both single-slot depths, both inputs, all holdoffs, STOP, overwrite and fresh arm passed")
        print("Quad refusal: no ARM, no payload, full restore proof and stale-field rejection passed")
        rejects {_=try replay(shots[0],reference:true)}
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        for shot in shots {
            let s=shot.decoder.settings
            let ch=s.io.oneChannel!.input
            precondition(s.input==1-ch && s.samples==s.points*2 && s.io.sampleNS==0.2)
            if s.points==65536 {
                var rows=[LiveRefFrame]()
                _=try replay(shot,each:{f,_ in rows.append(f)})
                let f=rows[0]
                precondition(f.quad==nil && f.measuredAtRef==nil)
                let profile=profiles[ch]
                let cache=QuadCalibrationCache.shared
                cache.install(profile)
                precondition(cache.snapshot(shot.decoder,ordinal:profile.ordinal)==nil)
                precondition(cache.snapshot(shot.decoder,ordinal:f.ordinal)==profile)
                var other=s;other.io.oneChannel=OneChannel(1-ch)
                precondition(cache.current(other) != profile)
                precondition(!profile.matches(other,digest:f.tableSHA256,ordinal:f.ordinal,scales:f.scales))
                if ch==1 {precondition(cache.current(other)?.key==other.io.key)}
                other=s;other.io.bandMHz=s.io.bandwidth==175 ? 300:175
                precondition(cache.current(other)==nil)
                precondition(!profile.matches(s,digest:"bad",ordinal:f.ordinal,scales:f.scales))
                var selected=f;selected.quad=profile
                let corrected=try LiveRefDisplay(selected,enabled:true)
                precondition(corrected.common==160..<(s.samples-160) && corrected.tracks[ch].usedQuad)
                let canvas=try corrected.canvasFrame()
                precondition(canvas.channels==[ScopeFrame.pairNames[ch]] && canvas.metadata.details["quadCorrection"]=="true")
                precondition(corrected.csv().hasPrefix("time_ns,CH\(ch)_mV,code,dma_column,order_verified,CH\(ch)_quad_mV"))
            }
            var history=LiveRefHistory(capacity:2,policy:.fill)
            if s.grouped {
                let member=try collect(shot)
                try history.appendGroup(member,partial:false,seconds:1)
            } else {
                var frames=[LiveRefFrame]()
                let (_,_,counts,_)=try replay(shot,each:{f,_ in frames.append(f)})
                try history.append(frames,counts,seconds:1)
            }
            rejects {_=try replay(shot,prepare:{$0.damage={i,p in
                if i==0 {p.assumingMemoryBound(to:UInt8.self)[0]^=1}
            }})}
            rejects {_=try replay(shot,prepare:{$0.header={$0.converterKey=0}})}
            rejects {_=try replay(shot,prepare:{$0.header={$0.converterKey^=1}})}
            let folder=try RecordFile.save(history,in:root)
            let saved=try RecordFile.open(folder)
            let verify=Process()
            verify.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
            verify.arguments=["-B","tools/verify_multi_record.py",folder.path]
            try verify.run();verify.waitUntilExit()
            precondition(verify.terminationStatus==0)
            precondition(saved.frames.count==2)
            if !s.dual {try damagedQuad(folder,channel:ch)}
            for (f,replay) in zip(history.frames,saved.frames) {
                precondition(f.inputs==[ch] && f.points==s.samples && f.bytes==replay.bytes && f.zero==replay.zero)
                precondition(f.quad != nil && f.quad==replay.quad && f.settings==replay.settings)
                precondition(abs(f.zero-(Double(s.sampleBefore)+4*f.timing!.groupFraction))<1e-8)
                let shape=RecordShape(s,trigger:f.zero)
                precondition(shape.points==s.samples && shape.place==s.sampleBefore && shape.sampleNS==0.2)
                let tiles=RecordEnvelope.tiles(replay)
                precondition(tiles.count==RecordEnvelope.columns)
                if let deep=MemoryRecord(replay) {
                    for start in [0,1,2,3,1023,s.samples-8192] {
                        let piece=try deep.frame(first:start,count:8192)
                        let raw=try LiveRefDisplay(piece,enabled:false)
                        let filtered=try LiveRefDisplay(piece,enabled:true)
                        precondition(raw.common==0..<8192 && filtered.tracks[ch].usedQuad)
                        precondition(piece.zero==f.zero-Double(start) && raw.tracks[1-ch].mv.isEmpty)
                        for i in stride(from:0,to:8192,by:53) {
                            precondition(piece.value(i,input:ch)==f.value(start+i,input:ch))
                            precondition(piece.timeNS(i)==f.timeNS(start+i))
                        }
                    }
                    for width in [2,4,8,4096] {
                        let tiles=try deep.summary(0..<8192,width:width)
                        let scale=f.scales[ch]
                        for (index,tile) in tiles.enumerated() {
                            let a=(0..<width).map {j in
                                Int(((f.value(index*width+j,input:ch)-scale.zeroMV)/scale.mvPerCode).rounded())
                            }
                            precondition(Int(ch==0 ? tile.first0:tile.first1)==a[0])
                            precondition(Int(ch==0 ? tile.lo0:tile.lo1)==a.min()!)
                            precondition(Int(ch==0 ? tile.hi0:tile.hi1)==a.max()!)
                            precondition(Int(ch==0 ? tile.sum0:tile.sum1)==a.reduce(0,+))
                            precondition(Int(ch==0 ? tile.squares0:tile.squares1)==a.reduce(0){$0+$1*$1})
                        }
                    }
                }
            }
            let manifest=folder.appendingPathComponent(RecordFile.manifest)
            var json=try JSONSerialization.jsonObject(with:Data(contentsOf:manifest)) as! [String:Any]
            for (field,value) in ["sampleRateHz":2_500_000_000,"layout":"paired","format":RecordFile.groups] as [String:Any] {
                var bad=json;bad[field]=value
                try JSONSerialization.data(withJSONObject:bad).write(to:manifest)
                rejects {_=try RecordFile.open(folder)}
            }
            var setup=json["setup"] as! [String:Any]
            setup["sampledInput"]=1-ch
            json["setup"]=setup
            try JSONSerialization.data(withJSONObject:json).write(to:manifest)
            rejects {_=try RecordFile.open(folder)}
        }
        print("5 GS/s DMA → ScopeDesk at \(band) MHz: both inputs, 16 records, dual, holdoff, full slots, 4 detail phases, moments and replay passed")
    }

    static func main() throws {
        let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        let all=try load(CommandLine.arguments[1],id)
        if CommandLine.arguments.last=="--quad" {try quad(all);return}
        for paged in [false,true] {
            try groups(all.filter {$0.decoder.settings.grouped && $0.decoder.settings.paged==paged})
        }
        try pages(all.filter {$0.decoder.settings.paged && !$0.decoder.settings.grouped})
        let shots=all.filter {!$0.decoder.settings.paged && !$0.decoder.settings.grouped}
        try recovery(shots[0])
        var records=0,skipped=0,held=0,spans=0,ends=0,filled=0
        for shot in shots {
            let kept=shot.buffer.capacity(shot.decoder.settings.points)
            var history=LiveRefHistory(capacity:kept,policy:shot.buffer.policy),clock=0.0,previous=0,runs=Set<Int>()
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
            precondition(end.fault==0 && end.end==(shot.fills ? .full:.cancelled) && !again && counters.received==shot.count)
            precondition(counters.triggers==counters.received+counters.overwritten+counters.discarded)
            precondition(history.hits==shot.count && history.frames.count==min(shot.count,kept) && history.full==shot.fills)
            // The list holds exactly the most recent records, in order.
            for (i,f) in history.frames.enumerated() {
                precondition(f.bytes==shot.samples(shot.count-history.frames.count+i))
            }
            if shot.buffer.policy == .fill {
                precondition(counters.overwritten==0 && history.frames.first!.id==1 && history.frames.last!.id==shot.count)
                filled+=shot.count
            }
            precondition(history.latest!.id==previous && history.waitingRatio==0.9 && (card.beats>0 || shot.count<37))
            let shown=try LiveRefDisplay(history.latest!,enabled:true)
            let canvas=try shown.canvasFrame()
            precondition(canvas.count>points/2)
            // Earlier records of the same arm may supply a phase estimate.
            let last=history.latest!,pair=history.training(for:last)
            precondition(pair.count==(shot.count>2 ? 2:0))
            if pair.count==2 {
                let recent=last.event!.observedUS-pair[0].event!.observedUS<=1_000_000 && pair[0].event!.run==last.event!.run
                precondition(LiveRefDisplay.compatible(pair,last)==recent)
                precondition(!LiveRefDisplay.compatible(pair.reversed(),last) && !LiveRefDisplay.compatible([pair[1]],last))
            }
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

        let (drained,tail,received,resume)=try replay(first,stopAfter:40,prepare:{$0.backlog=100})
        precondition(!resume && (drained.cancelledAt ?? first.count)==received.received && tail.published>=140)

        // Stop when full, on the same engine. A stop by the host keeps what
        // the card had completed. A single shot is full after one record.
        let whole=shots[6],one=shots[7],early=shots[8]
        precondition(whole.fills && whole.count==512 && whole.buffer.limit==512 && one.fills && one.count==1 && !early.fills && early.buffer == .full)
        for backlog in [0,1,90] {
            var arrived=0
            let (card,end,total,again)=try replay(whole,stopAfter:40,prepare:{$0.backlog=backlog},each:{f,i in
                precondition(f.id==i+1 && f.event!.missed==0)
                arrived+=1
            })
            precondition(!again && end.end == .cancelled && arrived==end.published && total.received==arrived)
            precondition(card.cancelledAt==arrived && arrived>=40+backlog)
        }
        // The policy that ran must be the one that was asked for.
        rejects {_=try replay(whole,as:.circular)}
        rejects {_=try replay(whole,as:.full)}
        rejects {_=try replay(whole,as:.init(policy:.fill,limit:511))}
        rejects {_=try replay(shots[0],as:.full)}
        rejects {_=try replay(whole,prepare:{$0.header={$0.policy=0}})}
        rejects {_=try replay(whole,prepare:{$0.header={$0.total=0}})}
        rejects {_=try replay(whole,prepare:{$0.header={$0.policy=0;$0.total=0}})}
        rejects {_=try replay(whole,prepare:{$0.edit={i,x in if i==9 {x.overwritten=1;x.trigger+=1}}})}
        rejects {_=try replay(whole,prepare:{$0.edit={i,x in if i==9 {x.run=1;x.record=0;x.trigger=12288;x.slot=0}}})}
        for change in [{$0[5]=$0[5] & ~0xffffffff | 1;$0[9]=1;$0[6]+=1},{$0[5]+=1<<32},{$0[8]=1;$0[6]+=1},
                       {$0[7]-=1;$0[9]=1}] as [(inout [UInt64])->Void] {
            rejects {_=try replay(whole,prepare:{$0.reply=change})}
        }
        rejects {_=try replay(shots[2],prepare:{$0.reply={$0[5]=$0[5] & ~0xffffffff | 5}})}
        typealias B=RecordRing.Buffer
        typealias M=RecordRing.Memory
        // Build 407 divides a quarter of the memory and leaves both policy
        // words at zero. Neither driver passes for the other.
        let small=B(policy:.circular,memory:.mib512)
        let build407:(inout PXIeRecordRingHeader)->Void={$0.boardSlots=512;$0.policy=0;$0.total=0}
        precondition(shots[2].decoder.settings.points==65536 && shots[2].count<512)
        _=try replay(shots[2],as:small,prepare:{$0.header=build407})
        rejects {_=try replay(shots[2],as:small)}
        rejects {_=try replay(shots[2],prepare:{$0.header=build407})}
        rejects {_=try replay(shots[2],prepare:{$0.header={$0.total=0}})}
        rejects {_=try replay(shots[2],as:small,prepare:{$0.header={build407(&$0);$0.total=3968}})}
        rejects {_=try replay(whole,as:.init(policy:.fill,limit:512,memory:.mib512),prepare:{$0.header={$0.boardSlots=512}})}
        for points in [4096,16384,65536] {
            for memory in M.allCases {
                let n=(points==65536 ? 1:4)*memory.rawValue
                let full=B(policy:.fill,memory:memory),circular=B(policy:.circular,memory:memory)
                precondition(memory.slots(points)==n && full.total(points)==n && full.capacity(points)==n)
                precondition(circular.total(points)==(memory == .mib512 ? 3968:12288) && circular.capacity(points)==n)
                precondition(B(policy:.fill,limit:n,memory:memory).total(points)==n && B(policy:.fill,limit:n+1,memory:memory).total(points)==nil)
                precondition(B(policy:.circular,limit:1,memory:memory).total(points)==nil && B(policy:.fill,limit:-1,memory:memory).total(points)==nil)
                precondition(full.remaining(5,points:points)==B(policy:.fill,limit:n-5,memory:memory) && full.remaining(n,points:points)==nil)
                precondition(circular.remaining(99999,points:points)==circular)
            }
            precondition(B.single.total(points)==1 && B.single.remaining(1,points:points)==nil)
        }
        precondition(B.full.memory == .mib2048 && B.full.total(8192)==nil && M.mib2048.slots(8192)==0)
        let banks=["Bank0MiB":1024,"Bank1MiB":1024]
        precondition(M([:]) == .mib512 && M(banks) == .mib512)
        precondition(M(banks.merging(["MultiRecordMemoryMiB":2048]) {$1}) == .mib2048)
        precondition(M(["MultiRecordMemoryMiB":2048])==nil && M(banks.merging(["MultiRecordMemoryMiB":4096]) {$1})==nil)
        precondition(M(["Bank0MiB":1024,"Bank1MiB":0,"MultiRecordMemoryMiB":2048])==nil)

        // Snapshots stay as they were while the list moves on.
        let sample=try LiveRefSamples.frames(shots[0],replay:{shot,each in _=try replay(shot,each:each)})
        for capacity in [1,2,63,64,65,150] {
            var list=LiveRefRecords(capacity:capacity),plain=[LiveRefFrame](),old=[(LiveRefRecords,[Int])]()
            for (i,f) in sample.enumerated() {
                if i%5==0 {list.append(f)} else {list.append(contentsOf:[f])}
                plain.append(f)
                if plain.count>capacity {plain.removeFirst()}
                precondition(list.count==plain.count && list.first!.id==plain.first!.id && list.last!.id==f.id)
                if i%37==0 {old.append((list,plain.map(\.id)))}
            }
            precondition(list.map(\.id)==plain.map(\.id) && old.allSatisfy({$0.0.map(\.id)==$0.1}))
            var burst=LiveRefRecords(capacity:capacity)
            burst.append(contentsOf:sample)
            precondition(burst.map(\.id)==plain.map(\.id))
        }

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
            {$0.highDAC-=1},{$0.offsetDAC.0+=1},{$0.offsetDAC.1+=1},{$0.minCode+=1},{$0.maxCode-=1},{$0.priorReference+=1},{$0.priorTrailTicks=1},{$0.priorTrailTicks=UInt64.max}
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
        // STOP before a trigger ARM. No new counters. Only a front
        // already programmed by the driver can produce a new ordinal.
        for shot in [first,all.first(where:{$0.decoder.settings.paged})!] {
            for prepared in [false,true] {
                let (_,closed,unchanged,again)=try replay(shot,base:before,prepare:{$0.beforeArm=prepared})
                precondition(closed.stoppedBeforeArm && closed.committed==prepared && unchanged==before && !again)
                let last=prepared ? shot.ordinal:shot.ordinal-1
                var idle=row
                idle["MultiRecordArms"]=0
                idle["MultiRecordEnd"]=closed.end.rawValue
                idle["MultiRecordProof"]=Int(PXIeRecordRingIdleProof)
                idle["MultiRecordPolicy"]=Int(shot.buffer.policy.rawValue)
                idle["MultiRecordOrdinal"]=shot.ordinal
                idle["MultiRecordCommitted"]=prepared ? 1:0
                idle["MultiRecordPublished"]=0
                idle["MultiRecordTriggers"]=0
                idle["LiveRefOrdinal"]=last
                idle["LiveRefVerifiedThrough"]=last
                idle["LiveRefReference"]=Int(shot.prior)
                precondition(closed.verified(idle,ordinal:shot.ordinal,buffer:shot.buffer))
                for key in ["MultiRecordEnd","MultiRecordArms","MultiRecordProof","MultiRecordCommitted",
                            "LiveRefOrdinal","LiveRefVerifiedThrough","LiveRefReference"] {
                    var stale=idle
                    stale[key]! += 1
                    precondition(!closed.verified(stale,ordinal:shot.ordinal,buffer:shot.buffer))
                }
                rejects {_=try replay(shot,prepare:{$0.beforeArm=prepared;$0.requestStop=false})}
                for index in [3,4,6,7,8,9,10,11,12,13,14,15] {
                    rejects {_=try replay(shot,prepare:{$0.beforeArm=prepared;$0.reply={$0[index]^=1}})}
                }
            }
        }
        let good=try RecordRing.Summary(first.reply,registry:456,ticket:first.reply[2])
        precondition(good.verified(row,ordinal:first.ordinal))
        precondition(!good.verified(row,ordinal:first.ordinal,buffer:.full))
        row["MultiRecordPolicy"]=1
        precondition(good.verified(row,ordinal:first.ordinal,buffer:.full) && !good.verified(row,ordinal:first.ordinal))
        row["MultiRecordPolicy"]=nil
        for key in row.keys {
            let old=row[key]
            row[key]=77;precondition(!good.verified(row,ordinal:first.ordinal))
            row[key]=nil;precondition(good.verified(row,ordinal:first.ordinal)==(key=="LiveRefRetained"))
            row[key]=old
        }
        print("Record ring: \(records) records of \(shots.count) driver runs replayed, \(skipped) lost triggers explained, up to \(held) held, \(ends) damaged replies refused, \(filled) records kept by buffers that stop when full")
    }
}

private enum LiveRefSamples {
    static func frames(_ shot:RecordRingTests.Shot,
                       replay:(RecordRingTests.Shot,@escaping (LiveRefFrame,Int)->Void)throws->Void)throws->[LiveRefFrame] {
        final class Box {var frames=[LiveRefFrame]()}
        let box=Box()
        try replay(shot) {f,_ in box.frames.append(f)}
        return box.frames
    }
}
