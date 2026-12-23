import Foundation

@main enum JointBurstTests {
    static func main() throws {
        let args=CommandLine.arguments
        let alternate=args.count==4 && args[3]=="--alternate"
        let eight=args.count==4 && args[3]=="--eight"
        let sixteen=args.count==4 && args[3]=="--sixteen"
        let pulse=args.count==4 && args[3].hasPrefix("--pulse")
        let wide=pulse || (args.count==4 && args[3].hasPrefix("--wide"))
        let suffix=pulse ? "--pulse":wide ? "--wide":"--group"
        let group=args.count==4 ? (1...(wide ? 7:4)).first(where:{args[3]==suffix+String($0)}):nil
        precondition(args.count==3 || alternate || eight || sixteen || group != nil)
        let selected=wide ? 34:group.map{[33,4,65,66][$0-1]} ?? (sixteen ? 65:eight || alternate ? 4:33)
        let wanted=FullTriggerChoice(key:selected)!
        let depth:InputDepth=sixteen ? .sixteen:eight ? .eight:.four
        let layout=JointStepLayout(depth)!,n=depth.rawValue
        precondition(JointStepLayout(.two)==nil && JointStepLayout(.one)==nil)
        precondition(JointStepLayout(depth,version:263).map{$0.count}==(n==4 ? 4:nil))
        for key in 1...68 {
            let value=FullTriggerChoice(key:key)!
            precondition(value.sharedSteps(version:256) && value.sharedSteps(version:255)==(key==33))
            precondition(!value.sharedSteps(version:199))
            precondition(value.sharedStepToken(sender:true)==(key==33 ? 2:UInt64(key<<8)|2))
            precondition(value.sharedStepToken(sender:false)==3)
        }
        let data=try Data(contentsOf:URL(fileURLWithPath:args[1]),options:.mappedIfSafe)
        let path=URL(fileURLWithPath:args[2])
        var offset=0,rejected=0
        func words(_ n:Int)->[UInt64] {
            defer {offset+=n*8}
            return FullAnalogAudit.words(data,offset,n)
        }
        func reject(_ label:String,_ run:() throws -> Void) {
            do { try run();preconditionFailure("accepted \(label)") }
            catch {rejected+=1}
        }
        typealias Source=PairedAnalogSource
        var cards=[Source.Card]()
        for (i,name) in ["A","B"].enumerated() {
            let entry=UInt64(i+456)
            let table=try CalibrationReport(card:name,entry:entry,meta:words(16)) {_,n in words(n/8)}
            let base=TomicProfile(table,card:name,registryID:table.registryID)!
            let trim=try TomicTrimReport(profile:base,meta:words(16))
            let p=base.forTest(1000,bandMHz:wide ? 300:20)!
            let front=try AnalogReport(test:.front,profile:p,meta:words(16),words:words(PXIeAnalogBytes/8))
            cards.append(.init(table:table,front:front,trim:trim,words:[]))
        }
        let count=53*n,buffer=FullAnalogAudit.size
        let head=n==4 ? 160:n==8 ? 228:364
        precondition(head==layout.words && layout.pages==count)
        let stride=(head+16)*8+count*buffer
        let start=offset
        let a=words(head)
        offset=start+stride
        let b=words(head)
        precondition(start+2*stride==data.count)
        func source(_ x:[UInt64],_ y:[UInt64]) -> Source {
            func card(_ i:Int,_ words:[UInt64])->Source.Card {
                let c=cards[i]
                return .init(table:c.table,front:c.front,trim:c.trim,words:words)
            }
            return Source(source:"fixture",bindings:nil,a:card(0,x),b:card(1,y))
        }
        var preview=b
        for i in layout.front..<layout.meta {preview[i]=0}
        let api=a[0]&0xffff_ffff
        // The original provisional format overlapped a 25% input expiry.
        precondition(InputDepth(marker:0x5160f204_00000000|api) == .two)
        precondition(InputDepth(marker:a[0])==nil && InputDepth(local:a[0])==nil &&
                     InputOrigin(jointWord:a[0])==nil)
        let checked=try Source.burstReceiver(preview,id:cards[1].table.registryID,api:api,preview:true)
        precondition(checked.count==n && checked.allSatisfy({$0.tdcWord==0}))
        reject("restored front in preview") {_=try Source.burstReceiver(b,id:cards[1].table.registryID,api:api,preview:true)}
        let src=source(a,b)
        precondition(src.pulseClock==pulse)
        if pulse {
            for j in 26...30 {
                var wrong=a
                wrong[j]&=0xffffffff
                reject("missing pulse receipt") {_=try source(wrong,b).check(replay:true)}
                wrong[j]|=UInt64(60000)<<48
                reject("pulse duration") {_=try source(wrong,b).check(replay:true)}
            }
            var passive=b
            passive[15]=0
            reject("missing listener receipt") {_=try source(a,passive).check(replay:true)}
        }
        let c=try src.check()
        let passes=try JointSeriesPass.metadata(src,c)
        precondition(passes.first?.number==group)
        if wide {
            precondition(a[12]==PXIeWidePilotFront && b[12]==a[12] && a[34]==a[12]<<32|34)
            var wrong=a,other=b
            wrong[12]=1000
            other[12]=1000
            reject("different sender filter") {_=try source(wrong,b).check(replay:true)}
            reject("different listener filter") {_=try source(a,other).check(replay:true)}
            var unmarked=preview
            unmarked[layout.tail+1]=0
            reject("unmarked wide preview") {
                _=try Source.burstReceiver(unmarked,id:cards[1].table.registryID,api:api,preview:true)
            }
            let old=UInt64(PXIeWidePilotAPI)-1
            var legacy=preview
            legacy[0]=layout.word(old)
            reject("pre-v295 wide preview") {
                _=try Source.burstReceiver(legacy,id:cards[1].table.registryID,api:old,preview:true)
            }
        }
        if let group {
            let previous=passes.map { ["JointLast":Int($0.previous)] }
            if api>=UInt64(PXIeJointRearmAPI) {
                let count:UInt64=group==2 || group>=4 ? 4:0
                let before:UInt64=group==1 ? 2:0x3c076
                let aIdle=layout.tail-4,bIdle=layout.ordinals-4
                precondition(a[31]==(count<<32 | 1) && b[63]==count)
                precondition(a[41]&0xffff_ffff==before && b[17]>>32==before)
                if group>1 {
                    precondition(a[aIdle]==(group==4 ? 0:160) && b[bIdle]==(group==4 ? 0:128))
                }
                let forgedPrevious = group==1 ? UInt64(0x3c076):2
                let aBad:[(Int,UInt64)]=[(31,3<<32 | 1),(41,(a[41] & 0xffff_ffff_0000_0000)|forgedPrevious),
                    (aIdle,128),(aIdle,8+160)]
                let bBad:[(Int,UInt64)]=[(63,3),(17,forgedPrevious<<32),(bIdle,160),(bIdle,136),(62,8)]
                for (index,value) in aBad {
                    var x=a
                    x[index]=value
                    reject("source rearm") {_=try source(x,b).check(replay:true)}
                }
                for (index,value) in bBad {
                    var y=b,fresh=preview
                    y[index]=value
                    fresh[index]=value
                    reject("receiver rearm") {_=try source(a,y).check(replay:true)}
                    reject("receiver preview") {
                        _=try Source.burstReceiver(fresh,id:cards[1].table.registryID,api:api,preview:true)
                    }
                }
                if group>1 {
                    for (index,records) in [c.recordsA,c.recordsB].enumerated() {
                        let ticket=UInt64(group)<<61 | (records[0].start-UInt64(PXIeCrossPostTicks)+1)
                        precondition(JointSeriesPass(ticket:ticket,records:records,api:api)==nil)
                        precondition(JointSeriesPass(ticket:ticket-1,records:records,api:api) != nil)
                        var x=a,y=b
                        if index==0 { x[head-1]=ticket } else { y[head-1]=ticket }
                        reject("previous still recording") {_=try source(x,y).check(replay:true)}
                    }
                }
            }
            try JointSeriesPass.check(passes,pass:group,prior:previous)
            reject("wrong group") {try JointSeriesPass.check(passes,pass:group-1,prior:previous)}
            var published=passes.map { $0.fields(archived:true).merging(["JointBurstCount":4,"ProbeVersion":TomicFrontPreset.current]) {_,v in v} }
            if group>4 {
                precondition(JointSeriesPass.confirmed(published)==nil)
                published=published.map{$0.merging(["OscStep":4,"OscReady":1,"OscRestored":1,"OscFailure":0]){_,v in v}}
            }
            precondition(JointSeriesPass.confirmed(published)==passes)
            for i in 0...1 {
                var changed=previous
                changed[i]["JointLast"]=Int(passes[i].previous)+1
                reject("stale prior") {try JointSeriesPass.check(passes,pass:group,prior:changed)}
                published[i]["JointArchived"]=0
                precondition(JointSeriesPass.confirmed(published)==nil)
                published[i]["JointArchived"]=1
                let canonical=try JointSeriesPass.token(wanted.sharedStepToken(sender:i==0),pass:group,clock:wide)
                precondition(canonical>>32==UInt64(PXIeJointSeriesTag)+UInt64(group))
                if pulse {
                    let tagged=try JointSeriesPass.token(wanted.sharedStepToken(sender:i==0),pass:group,clock:true,pulse:true)
                    precondition(tagged>>32==UInt64(PXIePulseSeriesTag)+UInt64(group))
                }
                precondition(!JointSeriesPass.valid(passes[i].ticket,api:UInt64(PXIeJointSeriesAPI)-1,count:4))
                precondition(!JointSeriesPass.valid(passes[i].ticket,api:UInt64(PXIeStampAPI),count:8))
                precondition(passes[i].ack(id:UInt64(i+456),transfers:2756).count==16)
                for bad in [UInt64(0),UInt64(1),UInt64(5)<<61,passes[i].ticket|JointSeriesPass.mask] {
                    var badA=a,badB=b
                    if i==0 {badA[head-1]=bad} else {badB[head-1]=bad}
                    reject("bad series word") {_=try source(badA,badB).check(replay:true)}
                }
            }
        }
        // Only the internal sender carries a TDC. Check each slot against
        // the older decoder with all other slots in canonical order.
        let event=32+layout.train.timing+32
        let packet=Array(a[event..<(event+5*n)])
        precondition(packet[6]>>61==5 && packet[7]>>61==7 && packet[8]>>61==3)
        precondition(TimedSegment.decode(packet,records:n)==nil)
        let proof=TimedSegment.decode(packet,records:n,localSteps:true)!
        var canonical=[UInt64]()
        for j in 0..<n {
            let row=packet[(5*j)..<(5*j+5)]
            for tag in [2,3,7,5,4] { canonical.append(row.first{Int($0>>61)==tag}!) }
        }
        for j in 0..<n {
            let start=j*5
            var before=0,after=0
            func visit(_ prefix:[Int],_ left:[Int]) {
                if !left.isEmpty {
                    for i in left {visit(prefix+[i],left.filter{$0 != i})}
                    return
                }
                var candidate=canonical
                for i in 0..<5 {candidate[start+i]=canonical[start+prefix[i]]}
                let old=TimedSegment.decode(candidate,records:n)
                let current=TimedSegment.decode(candidate,records:n,localSteps:true)
                precondition(old==nil || old==current)
                if old != nil {before+=1}
                if let current {after+=1;precondition(current==proof)}
            }
            visit([],Array(0..<5))
            precondition(before==6 && after==10)
            var invalid=a
            invalid.swapAt(event+start+1,event+start+4)
            reject("early sender stop") {_=try source(invalid,b).check(replay:true)}
            var shifted=b
            shifted.swapAt(layout.trace+1+j*4,layout.trace+2+j*4)
            reject("receiver order") {_=try source(a,shifted).check(replay:true)}
        }
        var ordered=a
        ordered.replaceSubrange(event..<(event+5*n),with:canonical)
        let control=try source(ordered,b).check(replay:true)
        precondition(c.spacings==control.spacings &&
                     c.recordsA.map(\.reference)==control.recordsA.map(\.reference))
        let replay=try src.check(replay:true)
        precondition(c.spacings.count==n*(n-1)/2 && c.sameSpacing && c.spacings==replay.spacings)
        precondition(c.recordsA.count==n && c.recordsA.allSatisfy({$0.tdcWord != 0}))
        precondition(c.trigger?.input==wanted.input && c.trigger?.rising==wanted.rising &&
                     c.trigger?.levelMV==Double(wanted.levelMV) && c.burstTrigger==wanted)
        for field in [13,34] {
            var wrong=a
            wrong[field]=(wrong[field]&0xffff_ffff_0000_0000)|(wanted.key==4 ? 33:4)
            reject("other comparator key") {_=try source(wrong,b).check(replay:true)}
        }
        var wrong=a
        wrong[47] ^= UInt64(1)<<56
        reject("mV changed") {_=try source(wrong,b).check(replay:true)}
        reject("expiry") {_=try src.check(allowExpiry:true)}
        reject("preview commit") {_=try source(a,preview).check(replay:true)}
        reject("swapped") {_=try source(b,a).check(replay:true)}
        for i in 0..<head {
            for m in 0...1 {
                var w=m==0 ? a:b
                w[i]=UInt64.max-1
                reject("journal \(m), \(i)") { _=try (m==0 ? source(w,b):source(a,w)).check(replay:true) }
                reject("truncated \(m), \(i)") {
                    _=try (m==0 ? source(Array(a.prefix(i)),b):source(a,Array(b.prefix(i)))).check(replay:true)
                }
            }
        }
        // Every adjacent interval differs by a single tick, yet the
        // total drift contradicts a common reference sequence.
        var shifted=b
        for i in 1..<n {
            for j in 0..<3 {shifted[layout.trace+4*i+j]+=UInt64(i)}
        }
        reject("nonadjacent drift") {_=try source(a,shifted).check(replay:true)}
        var unit=b
        for j in 0..<3 {unit[layout.trace+4+j]+=1}
        let near=try source(a,unit).check(replay:true)
        precondition(!near.sameSpacing && near.spacings.filter{$0.deltaTicks != 0}.count==n-1)
        func page(_ board:Int,_ sequence:Int)->Data {
            let at=start+board*stride+head*8+(sequence-1)*buffer
            return data.subdata(in:at..<(at+buffer))
        }
        // Insert the wait marker in the first long waveform, independently
        // of the two simulated transients. The DMA payload is unchanged.
        if group==1 && api>=UInt64(PXIeJointSeekAPI) {
            let data=page(0,1)
            func testWait(_ poll:UInt16,frame:Int=1,at:UInt64=api,status:UInt16?=nil) throws {
                var copy=data
                let stride=FullAnalogAudit.frame
                func put<T:FixedWidthInteger>(_ v:T,_ off:Int) {
                    withUnsafeBytes(of:v.littleEndian) { copy.replaceSubrange(off..<off+$0.count,with:$0) }
                }
                put(UInt32(at),0)
                for i in 0..<Int(FullAnalogAudit.words(data,0,4)[3]) { put(UInt32(at),128+stride*i) }
                let proof=128+stride*frame+192+48
                put(poll,proof)
                if let status {put(status,proof+2)}
                var decoder=try FullAnalogAudit(paired:a[1],sender:true,trigger:wanted,api:at,records:c.recordsA)
                try decoder.accept(copy)
            }
            let earlier=UInt64(PXIeJointSeekAPI)-1
            try testWait(1,at:earlier)
            try testWait(0x8002)
            try testWait(0x8100)
            reject("wrong version for wait") {try testWait(0x8002,at:earlier)}
            reject("wait on anchor") {try testWait(0x8002,frame:0)}
            reject("still busy") {try testWait(0x8002,status:0x53)}
            for n:UInt16 in [0,257,0x8000,0x8001,0x8101,0xffff] {
                reject("invalid seek poll count") {try testWait(n)}
            }
        }
        var commits=0,reads=0
        let reports=try PairedAnalogFile.write(to:path,source:src,read:{ board,number in
            precondition(board==commits && reads==board*count+number-1)
            reads+=1
            return page(board,number)
        },commit:{board in
            precondition(board==commits && reads==(board+1)*count)
            let end=start+(board+1)*stride-128
            let commit=FullAnalogAudit.words(data,end,16)
            let last=FullAnalogAudit.words(page(board,count),0,16)
            let id=UInt64(456+board)
            let accepted=try PairedAnalogTrial.commitReceipt(last,id:id,burst:true,stepDepth:depth)
            precondition(commit==accepted)
            for other in InputDepth.allCases where other != depth {
                reject("commit wrong depth") {_=try PairedAnalogTrial.commitReceipt(last,id:id,burst:true,stepDepth:other)}
            }
            reject("commit as two") {_=try PairedAnalogTrial.commitReceipt(last,id:id)}
            reject("fixed") {_=try PairedAnalogTrial.commitReceipt(last,id:id,fixed:true,burst:true,stepDepth:depth)}
            reject("wrong card") {_=try PairedAnalogTrial.commitReceipt(last,id:id+1,burst:true,stepDepth:depth)}
            reject("wrong origin") {_=try PairedAnalogTrial.commitReceipt(last,id:id,burst:true,stepDepth:depth,origin:InputOrigin(rawValue:1)!)}
            for field in [0,1,2,4,5,6,9,13,14,15] {
                var bad=last
                bad[field]=UInt64.max
                reject("wrong receipt") {_=try PairedAnalogTrial.commitReceipt(bad,id:id,burst:true,stepDepth:depth)}
            }
            commits+=1
        })
        precondition(commits==2 && reads==2*count && reports.count==2)
        precondition(reports.allSatisfy { $0.deltas.count==n && $0.deltas.allSatisfy({$0.count==4}) })
        let responding=2*wanted.input
        for deltas in reports[0].deltas {
            precondition((deltas[responding]>0)==wanted.rising && (deltas[responding+1]>0)==wanted.rising)
            precondition(abs(deltas[2-responding])<=12*4096 && abs(deltas[3-responding])<=12*4096)
        }
        precondition(reports[1].deltas.joined().allSatisfy { abs($0)<=12*4096 })
        reject("same destination") {
            _=try PairedAnalogFile.write(to:path,source:src,read:{_,_ in fatalError()},commit:{_ in fatalError()})
        }
        let file=try PairedAnalogFile.open(path)
        guard let ranges=BurstRanges(file),let paired=ranges.paired else {preconditionFailure()}
        precondition(ranges.card=="A" && ranges.input==wanted.input && ranges.rising==wanted.rising && ranges.levelMV==wanted.levelMV &&
                     ranges.sourceSHA256==file.fileSHA256 && ranges.tableSHA256==file.header.source.a.front.tableSHA256 &&
                     ranges.columns.count==2 && ranges.records==n && ranges.columns.allSatisfy({$0.equivalentMV.valid==n}))
        precondition(paired.intervals==c.spacings && paired.maximumIntervalDifferenceTicks==0 &&
                     !paired.relativeDelayVerified && paired.fixture &&
                     paired.listenerTableSHA256==file.header.source.b.front.tableSHA256)
        precondition(file.format==layout.format && file.header.summaries==reports && file.checks.spacings==c.spacings)
        precondition(reports.map { $0.waitedSeeks ?? 0 } == [group==3 ? 1:0,group==2 ? 1:0])
        precondition(file.edges.count==n && file.edges.allSatisfy({$0 != nil}) && file.listenerLevels?.slots.count==n)
        for i in 0..<n {
            let raw=try file.page(FullAnalogFile.referencePage,slot:i,stepView:true)
            precondition(raw.columns.count==8 && raw.columns.allSatisfy({!$0.isEmpty}))
            precondition((raw.columns[responding].first!<0)==wanted.rising &&
                         (raw.columns[responding].last!>0)==wanted.rising)
            if pulse && group != 1 {
                precondition(raw.columns[4...5].joined().allSatisfy({(-6...6).contains($0)}))
                precondition(raw.columns[6...7].joined().allSatisfy({(-6...330).contains($0)}))
            } else {
                precondition(raw.columns.dropFirst(4).joined().allSatisfy({(-6...6).contains($0)}))
            }
        }
        reject("overflow") {_=try file.page(1,slot:n)}
        print("Joint burst replay: \(2*count) pages, \(n) paired steps, \(c.spacings.count) common intervals and \(rejected) rejected cases")
    }
}
