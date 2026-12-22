import Foundation

@main enum BurstTests {
    private static func checkOrder(_ v:[UInt64],_ count:Int,_ mixed:Bool) {
        let head=20+12*count+32
        var events=Array(v[head..<(head+5*count)])
        let reference=TimedSegment.decode(events,records:count,localSteps:true)!
        precondition((TimedSegment.decode(events,records:count)==nil)==mixed)
        // Rebuild a canonical stream from the bus's one boundary swap and
        // controlled phase/mirror permutations. Never alter the source.
        events.swapAt(4,5)
        for j in 0..<count {
            let i=5*j
            let row=Array(events[i..<(i+5)])
            for (k,t) in [2,3,7,5,4].enumerated() {
                events[i+k]=row.first(where: {Int($0>>61)==t})!
            }
        }
        var total=0,allowed=0
        func visit(_ order:[Int],_ left:[Int]) {
            if !left.isEmpty {
                for k in left {visit(order+[k],left.filter {$0 != k})}
                return
            }
            total+=1
            var x=events
            for k in 0..<5 {x[5+k]=events[5+order[k]]}
            let normal=order[0]==0 && order[1]==1
            let triplet=order[0]==0 && order[4]==4
            let legacy=TimedSegment.decode(x,records:count)
            let local=TimedSegment.decode(x,records:count,localSteps:true)
            precondition(legacy==(normal ? reference:nil))
            precondition(local==(normal || triplet ? reference:nil))
            if local != nil {allowed+=1}
            if triplet {
                for mask in 1...3 {
                    var y=x
                    if mask&1 != 0 {y.swapAt(4,5)}
                    if mask&2 != 0 {y.swapAt(9,10)}
                    precondition(TimedSegment.decode(y,records:count,localSteps:true)==reference)
                    precondition(TimedSegment.decode(y,records:count)==(normal ? reference:nil))
                }
            }
        }
        visit([],Array(0..<5))
        precondition(total==120 && allowed==10)
    }
    static func main() throws {
        let dir=URL(fileURLWithPath:CommandLine.arguments[2])
        let arg=CommandLine.arguments.dropFirst(3).first
        let n=arg=="--16" ? 16:arg=="--8" ? 8:4
        let depth=InputDepth(rawValue:n)!
        let layout=BurstLayout(depth,version:239)!
        let alternate=arg=="--alternate" || n>4
        precondition(BurstLayout(depth,version:238).map { $0.count==4 } == (n==4 ? true:nil))
        precondition(BurstLayout(.one,version:239)==nil && BurstLayout(.two,version:239)==nil)
        let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]),options:.mappedIfSafe)
        var offset=0,rejected=0
        func words(_ n:Int)->[UInt64] {
            defer {offset+=n*8}
            return FullAnalogAudit.words(data,offset,n)
        }
        func reject(_ label:String,_ body:() throws -> Void) {
            do {try body();preconditionFailure("accepted \(label)")} catch {rejected+=1}
        }
        var first:Data?
        for (i,card) in ["A","B"].enumerated() {
            if (n==8 && i==1) || (n==16 && i==0) { continue }
            let entry=UInt64(456+i)
            let table=try CalibrationReport(card:card,entry:entry,meta:words(16)) {_,n in words(n/8)}
            let base=TomicProfile(table,card:card,registryID:table.registryID)!
            let trim=try TomicTrimReport(profile:base,meta:words(16))
            let span = !alternate ? 1000:n==8 ? 20000:n==16 ? 50000:i==1 ? 5000:2000
            let band = !alternate ? 20:i==1 ? 300:175
            let p=base.forTest(span,bandMHz:band)!
            let front=try AnalogReport(test:.front,profile:p,meta:words(16),words:words(PXIeAnalogBytes/8))
            let v=words(layout.words)
            func make(_ words:[UInt64],name:String="directDMA",ids:[String]=["0x111","0x112"])->BurstSource {
                BurstSource(source:name,table:table,front:front,trim:trim,bindings:ids,receipt:words)
            }
            checkOrder(v,n,alternate)
            let source=make(v)
            let a=try source.audit(replay:false)
            precondition(a.totalPages==53*n && a.records.count==n)
            let t=source.trigger
            let expected=alternate ? (i==0 ? 66:3):(i==0 ? 33:36)
            precondition(v[15]>>56==UInt8(truncatingIfNeeded:t.levelMV))
            var altered=v
            altered[15]^=UInt64(1)<<56
            reject("changed mV request") {_=try make(altered).audit(replay:true)}
            precondition(t.key==expected && t.input==(alternate ? 1-i:i) && t.rising==(i==0))
            precondition(t.levelMV==(alternate ? (i==0 ? 40:-40):0))
            for key in 0...69 {
                let edge=BurstSource.choice(key:key,card:card,version:232)
                precondition((edge != nil)==((1...68).contains(key)))
                let old=BurstSource.choice(key:key,card:card,version:231)
                precondition((old != nil)==(key==FullTriggerChoice.standard(card).key))
                if key==expected { continue }
                var bad=v
                bad[2]=(UInt64(p.testPresetField)<<32)|UInt64(key)
                reject("other trigger") { _=try make(bad).audit(replay:true) }
            }
            reject("unqualified source") {_=try make(v,name:"fixture").audit(replay:true)}
            for ids in [["0x111"],["0x1","0x1"],["0","0x23"],["0x111","0x0003"]] {
                reject("bad ids") {_=try make(v,ids:ids).audit(replay:true)}
            }
            for n in v.indices {
                var bad=v
                bad[n]=UInt64.max
                reject("header word \(n)") {_=try make(bad).audit(replay:true)}
            }
            for n in [v[layout.timing+PXIeLinkTiming]&0xffffffff,UInt64(1)] {
                var bad=v
                bad[5]=((n-1)<<32)|(v[5]&0xffffffff)
                reject("outer interval shorter than link") {_=try make(bad).audit(replay:true)}
            }
            for n in 0...v.count {
                if n != v.count {reject("truncated \(n)") {_=try make(Array(v.prefix(n))).audit(replay:true)}}
            }
            reject("appended") {_=try make(v+[0]).audit(replay:true)}
            for other in [4,8,16] where other != n {
                let marker=BurstLayout(InputDepth(rawValue:other)!,version:239)!.marker
                var bad=v
                bad[0]=UInt64(marker)<<32 | (v[0]&0xffffffff)
                reject("wrong depth"){_=try make(bad).audit(replay:true)}
            }
            for n in 0..<layout.points {
                let j=24+2*n
                var bad=v
                bad[j+1] ^= 1<<16
                reject("edge count \(n)") {_=try make(bad).audit(replay:true)}
                bad=v
                bad[j] ^= 1<<32
                reject("cursor \(n)") {_=try make(bad).audit(replay:true)}
                if n>0 {
                    bad=v
                    bad[j]=(bad[j]&0xffff_ffff_0000_0000)|(v[j-2]&0xffff_ffff)
                    if n==layout.points-1 {bad[13]=(bad[j]<<32)|UInt64(layout.points)}
                    reject("settling \(n)") {_=try make(bad).audit(replay:true)}
                }
            }
            func page(_ k:Int)->Data {
                let start=offset+FullAnalogAudit.size*k
                return data.subdata(in:start..<(start+FullAnalogAudit.size))
            }
            if let first {
                var read=a
                reject("previous board") {try read.accept(first)}
            } else {first=page(0)}
            for k in [1,53,106,159,53*n-1] {
                var read=a
                reject("out of sequence") {try read.accept(page(k))}
                reject("poisoned") {try read.accept(page(0))}
            }
            let dest=dir.appendingPathComponent(card+".pxburst")
            var commits=0
            reject("interrupted") {
                _=try BurstFile.write(to:dest,source:source,read:{i in page(i==12 ? 10:i-1)},commit:{commits+=1})
            }
            precondition(commits==0 && !FileManager.default.fileExists(atPath:dest.path))
            let summary=try BurstFile.write(to:dest,source:source,read:{ n in page(n-1) },commit:{commits+=1})
            precondition(commits==1 && summary.pages==53*n && summary.deltas.count==n &&
                         summary.triggerChoice==t.key && summary.retainedBytes==21119488*n &&
                         summary.seams==n*687 && summary.anchors==n && summary.dataSHA256.count==n)
            let compact=try BurstReport.decode(Array(v.prefix(16)),profile:p,transfers:summary.physicalReads)
            precondition(compact.fields["InputRangeMV"]==span && v[2]>>32==p.testPresetField)
            for different in [base.forTest(span,bandMHz:band==20 ? 175:20)!,base.forTest(span==1000 ? 2000:1000,bandMHz:band)!] {
                reject("wrong front") {
                    _=try BurstReport.decode(Array(v.prefix(16)),profile:different,transfers:summary.physicalReads)
                }
            }
            var row=compact.fields.merging(front.published){ _,v in v }
            precondition(!compact.verified(profile:p,row:row))
            row["ProbeVersion"]=p.version-1
            precondition(!compact.verified(profile:p,row:row))
            row["ProbeVersion"]=p.version
            precondition(compact.verified(profile:p,row:row))
            for k in compact.fields.keys {
                var other=row
                other[k,default:0]+=1
                precondition(!compact.verified(profile:p,row:other))
            }
            for n in compact.words.indices {
                var bad=compact.words
                bad[n]=UInt64.max
                reject("compact \(n)") {_=try BurstReport.decode(bad,profile:p,transfers:summary.physicalReads)}
            }
            let file=try BurstFile.open(dest)
            precondition(file.report==summary && file.records.count==n && file.edges.count==n &&
                         file.levels==nil && file.returnResponse==nil)
            guard let ranges=BurstRanges(file) else { preconditionFailure() }
            guard let setting=ranges.frontSetting else {preconditionFailure()}
            precondition(setting.rangeMV==span && setting.bandwidthMHz==band &&
                         setting.equivalentRequestsMV.contains(t.levelMV))
            if span==50000 {
                precondition(setting.equivalentRequestsMV.count>1)
                for mv in setting.equivalentRequestsMV where mv != t.levelMV {
                    let other=FullTriggerChoice(input:t.input,rising:t.rising,levelMV:mv)!
                    var wrong=v
                    wrong[2]=(v[2]&0xffff_ffff_0000_0000)|UInt64(other.key)
                    reject("equivalent code, wrong level") {_=try make(wrong).audit(replay:true)}
                }
            }
            precondition(ranges.records==n && ranges.tableSHA256==file.source.front.tableSHA256)
            precondition(ranges.columns.count==2 && ranges.columns.allSatisfy {
                $0.equivalentMV.valid==n && $0.residualCodes.valid==n &&
                $0.thresholdMinusReference.valid+$0.thresholdMinusReference.missing.count==n
            })
            let none=BurstRanges.Span([nil,nil,nil,nil])
            let one=BurstRanges.Span([nil,1,nil,.infinity])
            let two=BurstRanges.Span([-7,4,nil,-7,4,.nan])
            let equal=BurstRanges.Span([nil,-3,-3,nil])
            precondition(none.valid==0 && none.minimum==nil && none.maximum==nil && none.spread==nil)
            precondition(one.valid==1 && one.missing==[1,3,4] && one.minimum==nil && one.maximum==nil && one.spread==nil)
            precondition(two.valid==4 && two.missing==[3,6] && two.minimum?.record==1 &&
                         two.maximum?.record==2 && two.spread==11)
            precondition(equal.spread==0 && equal.minimum==equal.maximum && equal.minimum?.record==2)
            reject("fixed input") {_=try FullCaptureFile<InputSource>.open(dest)}
            reject("local trigger") {_=try ManualFile.open(dest)}
            reject("two edges") {_=try FullAnalogFile.open(dest)}
            reject("slot overflow") {_=try file.page(1,slot:n)}
            for slot in file.records.indices {
                let rec=file.records[slot]
                precondition(rec.timing != nil && rec.depth==depth && file.edges[slot] != nil)
                let around=try file.page(BurstFile.referencePage,slot:slot,stepView:true)
                precondition(around.columns.count==4 && around.first==FullEdgeReadout.stepWindow.lowerBound)
                let last=try file.page(BurstFile.pages,slot:slot)
                precondition(last.first+last.columns[0].count==FullAnalogRecord.groups)
            }
            offset+=summary.pages*FullAnalogAudit.size
            print("Comparator self-test \(card) · \(n) references · \(summary.physicalReads) DMA reads · \(summary.retainedBytes) bytes")
        }
        precondition(data.count==offset)
        print("Comparator self-test audit · \(rejected) invalid cases rejected")
    }
}
