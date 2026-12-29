import Foundation

/// Fixed analog edge export to a set of listeners. The endpoint firmware
/// calls the sender role A and each receiver role B. Identities and file
/// names always come from the physical bindings, never those role labels.
struct FleetJoint {
    typealias Witness=FleetBuffer.Witness
    private static var invalid:ScopeError {ScopeError("Invalid shared input group, trigger, journal or page")}
    let plan:FleetPlan
    let ids:[FleetBinding]
    let fronts:[StreamFrontPlan]
    let choice:SenseChoice
    let depth:InputDepth
    let begin:Int
    let words:Int
    let presets:[Int]
    let pages:Int
    let blocks:Bool
    let requests:[(key:UInt64,route:UInt64)]

    init(_ plan:FleetPlan,_ fronts:[StreamFrontPlan],replay:Bool=false,blocks:Bool=false) throws {
        try plan.validate()
        let members=plan.ordered
        guard plan.timing == .sharedStart,let spec=plan.buffer,spec.analog,let depth=spec.depth,
              let layout=depth.jointLayout,members.count==fronts.count,
              PXIeFullBytes==FullAnalogAudit.size,PXIeFullBatches==FullAnalogAudit.pages,
              let preset=fronts[0].front.preset,let choice=(members[0].edge ?? .zero).choice(preset)
        else {throw Self.invalid}
        let ids=members.map(\.id)
        let presets=try fronts.indices.map {i -> Int in
            let f=fronts[i],id=ids[i]
            let p=try f.qualified(replay:replay)
            guard f.binding==id.serviceID,f.table.registryID=="0x"+String(id.registryID,radix:16),
                  f.table.card==(i==0 ? "A":"B"),f.front.card==f.table.card,!p.split,
                  members[i].setup==nil || members[i].setup?.preset==f.front.preset,
                  depth.permitsSharedInput(version:p.version),
                  let tdc=p.tdc,tdc.lowerBound>=60,tdc.upperBound<=200,tdc.lowerBound<tdc.upperBound
            else {throw Self.invalid}
            let position:TomicPosition=i==0 ? choice.held:.zero
            if i==0 {
                guard p.sensePlan(key:choice.key,receiver:true) != nil,
                      position.localKey(preset:p.testPresetField,version:p.version) != nil
                else {throw Self.invalid}
            } else {
                guard position.listenerKey(preset:p.testPresetField,version:p.version) != nil else {throw Self.invalid}
            }
            _=try SenseReport.budget(p,position:position)
            return p.testPresetField
        }
        let tag=InputOrigin.standard.jointTag(.off,depth:depth,deadline:.standard)
        requests=try ids.indices.map {i in
            let route=PXIeFleetJointRequest(UInt32(depth.rawValue),UInt32(ids[i].port),UInt32(ids[0].port),UInt32(ids.count))
            guard route != 0 else {throw Self.invalid}
            return (tag | (i==0 ? (UInt64(choice.key)<<8)|2 : 3),route)
        }
        self.blocks=blocks
        self.plan=plan
        self.ids=ids
        self.fronts=fronts
        self.choice=choice
        self.depth=depth
        self.presets=presets
        begin=layout.begin
        words=layout.words
        pages=PXIeFullBatches*(depth.rawValue/2)
    }

    func header(_ i:Int,_ head:[UInt64],_ v:[UInt64]) throws {
        let origin=InputOrigin.standard
        guard ids.indices.contains(i),v.count==words,head==Array(v.prefix(16)),
              v[0]==origin.jointWord(UInt64(PXIeStampAPI),closed:v[11]==depth.rawValue,holdoff:.off,depth:depth,deadline:.standard),
              v[1]==ids[i].registryID,v[2]==(i==0 ? 2:3),v[3]==words,v[4]==depth.span,
              v[5]==origin.lead,v[6]==origin.trail,v[7]==origin.before,v[8]==origin.after,
              v[9]==pages,v[10]==1,v[11]<=depth.rawValue,v[12]==presets[i],v[13]==(i==0 ? choice.key:0),
              v[14]==0,v[15]==0 else {throw Self.invalid}
    }

    func preview(_ i:Int,_ v:[UInt64]) throws {
        guard i>0,ids.indices.contains(i) else {throw Self.invalid}
        _=try PairedAnalogSource.fixedReceiver(v,id:fronts[i].table.registryID,api:UInt64(PXIeStampAPI),
                                               preset:presets[i],preview:true,depth:depth)
    }

    struct Evidence {
        let setup:FleetJoint
        let witnesses:[Witness]
        let report:InputReport
        let clock:FleetClock?
        private let records:[[FullAnalogRecord]]
        private let replay:Bool

        /// Check every receiver against exactly the same exporter. In
        /// addition to the pairwise receipts check that the timestamp
        /// transfers were serialized and all channels saw one count.
        /// The subsequent waveform page reads may overlap across cards.
        init(_ plan:FleetPlan,_ witnesses:[Witness],replay:Bool,allowExpiry:Bool=false) throws {
            let blocks=witnesses.first?.blockReadout==true
            let setup=try FleetJoint(plan,witnesses.map(\.front),replay:replay,blocks:blocks)
            guard witnesses.map(\.id)==setup.ids,witnesses.allSatisfy({$0.blockReadout==(blocks ? true:nil)}),
                  !blocks || witnesses.allSatisfy({($0.receipt.first ?? 0)&0xffffffff>=0x51600130}),
                  witnesses.allSatisfy({$0.planID==plan.id && $0.round==1 && $0.receipt.count==setup.words})
            else {throw FleetJoint.invalid}
            func card(_ w:Witness)->PairedAnalogSource.Card {
                .init(table:w.front.table,front:w.front.front,trim:w.front.trim,words:w.receipt)
            }
            let a=witnesses[0]
            var input:InputReport?
            var records=[[FullAnalogRecord]]()
            var previous=a.receipt[54]
            for b in witnesses.dropFirst() {
                let pair=PairedAnalogSource(source:"directDMA",
                    bindings:[a,b].map {"0x"+String($0.id.serviceID,radix:16)},a:card(a),b:card(b))
                let result=try pair.check(replay:replay,allowExpiry:allowExpiry)
                guard pair.fixedInput,pair.inputDepth==setup.depth,pair.listenerPosition == .zero,
                      result.choice==setup.choice,let r=result.input,r.origin == .standard,r.holdoff == .off,
                      r.deadline == .standard,r.depth==setup.depth,r.records==a.receipt[11],
                      r.records==b.receipt[11],(allowExpiry && !replay) || !r.expired,
                      b.receipt[78]>=previous,b.receipt[91]>=b.receipt[28],b.receipt[91]<=a.receipt[22]
                else {throw FleetJoint.invalid}
                previous=b.receipt[91]
                if input==nil {records.append(result.recordsA);input=r}
                records.append(result.recordsB)
            }
            guard let input,records.count==witnesses.count else {throw FleetJoint.invalid}
            clock=input.expired ? nil:try FleetClock(ports:setup.ids.map(\.port),
                                                      events:records.map {$0.map(\.reference)})
            self.setup=setup
            self.witnesses=witnesses
            self.records=records
            self.replay=replay
            report=input
        }

        func audit(_ plan:FleetPlan,witness:Witness,replay:Bool) throws -> FullAnalogAudit {
            guard plan==setup.plan,replay==self.replay,!report.expired,
                  let i=setup.ids.firstIndex(of:witness.id),witnesses[i]==witness else {throw FleetJoint.invalid}
            return try FullAnalogAudit(shared:witness.id.registryID,sender:i==0,api:witness.receipt[0]&0xffffffff,
                choice:setup.choice,holdoff:.off,deadline:.standard,records:records[i]).forFleetReadout(blocks:setup.blocks)
        }

        func published(_ i:Int,done:Bool,transfers:Int=0,received:Bool=false) -> [String:Int] {
            let polls=i==0 ? report.fields["InputPolls",default:0]:Int(witnesses[i].receipt[39]&0xffffffff)
            var fields=PairedAnalogTrial.inputFields(i,phase:done ? 4:received ? 3:2,
                pages:(done || received) && !report.expired ? setup.pages:0,
                transfers:transfers,preset:setup.presets[i],choice:setup.choice,count:report.records,
                polls:polls,origin:.standard,depth:setup.depth)
            if setup.blocks && !report.expired && (done || received) {
                fields["JointFrames"]=setup.depth.rawValue*PXIeSegmentBufferFrames
            }
            return fields
        }
    }

    private struct Readback:Sendable {
        let track:FleetBuffer.Track
        let commit:[UInt64]
    }
    /// One outstanding page per card. Only progress callbacks and result
    /// publication need a lock. No lock covers a driver call or a page scan.
    final class Pair<T>:@unchecked Sendable {
        private let lock=NSLock()
        private var error:Error?
        private var data=[T?](repeating:nil,count:2)
        func check()throws {
            try lock.withLock {if let error {throw error}}
        }
        func progress(_ report:()->Void) {lock.withLock {if error==nil {report()}}}
        private func read(_ i:Int,_ get:()throws->T) {
            do {
                let result=try get()
                lock.withLock {data[i]=result}
            } catch let issue {
                lock.withLock {if error==nil {error=issue}}
            }
        }
        func run(unmap:(Int)throws->Void,read get:(Int)throws->T)throws->[T] {
            DispatchQueue.concurrentPerform(iterations:2) {i in
                self.read(i) {try get(i)}
            }
            // Join both before unmapping either. Both mappings must close
            // even if the first failed. No commit precedes checking BOTH
            // complete page journals, including the received state.
            var issue:Error?
            for i in 0...1 {
                do {try unmap(i)} catch {if issue==nil {issue=error}}
            }
            try check()
            if let issue {throw issue}
            guard let a=data[0],let b=data[1] else {throw FleetJoint.invalid}
            return [a,b]
        }
    }

    /// The simulator supplies the same start journals and physical DMA
    /// pages as the native transport. An expiry cannot enter the page loop.
    func receive(_ journals:[[UInt64]],parallel:Bool=false,traces:[BufferTiming.Trace]?=nil,
                 verify:([[String:Int]]) throws -> Void,
                 transfer:(Int,Int,UInt64,Int) throws -> ([UInt64],Data),
                 unmap:(Int)throws->Void,progress:(Int,Int,Int)->Void) throws -> FleetBuffer? {
        guard journals.count==ids.count,!parallel || ids.count==2,
              traces==nil || (parallel && traces?.map(\.id)==ids && traces?.allSatisfy({$0.blocks==blocks})==true) else {throw Self.invalid}
        let rows=ids.indices.map {i in Witness(id:ids[i],planID:plan.id,front:fronts[i],receipt:journals[i],
                                               round:1,blockReadout:blocks ? true:nil)}
        let group=try Evidence(plan,rows,replay:false,allowExpiry:true)
        let expired=group.report.expired
        var published=ids.indices.map {group.published($0,done:expired)}
        try verify(published)
        if expired {
            for i in ids.indices {try unmap(i)}
            return nil
        }
        func read(_ i:Int,_ pair:Pair<Readback>?)throws->Readback {
            var last=[UInt64]()
            let track=try FleetBuffer.Track(plan:plan,witness:rows[i],replay:false,joint:group,read:{page,n in
                guard n==PXIeFullBytes else {throw Self.invalid}
                try pair?.check()
                let (reply,bytes)=try transfer(i,begin+1,UInt64(page),n)
                guard bytes.count==n,reply==FullAnalogAudit.words(bytes,0,16) else {throw Self.invalid}
                last=reply
                return bytes
            },progress:{page,total in
                if let pair {pair.progress {progress(i,page,total)}}
                else {progress(i,page,total)}
            })
            guard track.report.triggerChoice==(i==0 ? choice.key:nil) else {throw Self.invalid}
            let expected=try PairedAnalogTrial.commitReceipt(last,id:ids[i].registryID,fixed:true,depth:depth,blocks:blocks)
            guard expected[5]==track.report.physicalReads else {throw Self.invalid}
            return Readback(track:track,commit:expected)
        }
        func commit(_ i:Int,_ readback:Readback)throws {
            let (ack,empty)=try transfer(i,begin+2,UInt64(pages+1),0)
            guard empty.isEmpty,ack==readback.commit else {throw Self.invalid}
            published[i]=group.published(i,done:true,transfers:readback.track.report.physicalReads)
            try verify(published)
        }
        if parallel {
            let pair=Pair<Readback>()
            let complete=try pair.run(unmap:unmap) {i in try read(i,pair)}
            for i in ids.indices {
                published[i]=group.published(i,done:false,
                    transfers:complete[i].track.report.physicalReads,received:true)
            }
            try verify(published)
            var result=try FleetBuffer(plan:plan,tracks:complete.map(\.track))
            if let traces {
                result.parallelDMA=try BufferTiming(traces,pages:pages,counts:result.tracks.map {$0.report.physicalReads})
            }
            for i in ids.indices {try commit(i,complete[i])}
            return result
        }
        var tracks=[FleetBuffer.Track]()
        for i in ids.indices {
            let result=try read(i,nil)
            try unmap(i)
            try commit(i,result)
            tracks.append(result.track)
        }
        return try FleetBuffer(plan:plan,tracks:tracks)
    }
}
