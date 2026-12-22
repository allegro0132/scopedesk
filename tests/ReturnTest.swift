import Foundation

@main enum ReturnTest {
    static func main() throws {
        let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        let dir=URL(fileURLWithPath:CommandLine.arguments[2])
        var offset=0,negative=0
        func words(_ n:Int)->[UInt64] {
            defer {offset+=n*8}
            return FullAnalogAudit.words(data,offset,n)
        }
        let cm=words(16)
        let numeric=words(28672/8)
        let tm=words(16)
        func reject(_ body:() throws -> Void) {
            do {try body();preconditionFailure("return accepted case \(negative)")} catch {negative+=1}
        }
        for (index,name) in ["A","B"].enumerated() {
            var pos=0
            let table=try CalibrationReport(card:name,entry:456,meta:cm) {_,n in
                defer {pos+=n/8}
                return Array(numeric[pos..<(pos+n/8)])
            }
            let base=TomicProfile(table,card:name,registryID:table.registryID)!
            let trim=try TomicTrimReport(profile:base,meta:tm)
            let p=base.forTest(2000,bandMHz:20)!
            let front=try AnalogReport(test:.front,profile:p,meta:words(16),words:words(PXIeAnalogBytes/8))
            let v=words(PXIeManualWords)
            func make(_ w:[UInt64])->ReturnSource {
                ReturnSource(local:ManualSource(source:"directDMA",table:table,front:front,
                                               trim:trim,bindings:["0x111","0x112"],receipt:w))
            }
            let source=make(v)
            let audit=try source.audit(replay:false)
            precondition(audit.records.count==2 && audit.records.allSatisfy{$0.tdcWord==0})
            reject {_=try source.local.audit(replay:true)}
            for k in v.indices {
                var bad=v
                bad[k]=UInt64.max
                reject { _=try make(bad).audit(replay:true) }
            }
            let alt=UInt64(index==0 ? PXIeReturnB:PXIeReturnA)
            for item in [alt,2000,0,UInt64(0x30000+2000)] {
                var w=v
                w[2]=(v[2] & ~0xffff_ffff)|item
                reject {_=try make(w).audit(replay:true)}
            }
            for t in [UInt64(0),UInt64(PXIeReturnLatchUS+1)] {
                var w=v
                w[9]=(v[9]&0xFF_FFFF_FFFF) | (t<<40)
                reject {_=try make(w).audit(replay:true)}
            }
            let file=dir.appendingPathComponent("return-"+name+".fixture")
            var count=0
            let summary=try ReturnFile.write(to:file,source:source,read:{ q in
                count+=1
                precondition(q==count)
                defer {offset+=FullAnalogAudit.size}
                return data.subdata(in:offset..<(offset+FullAnalogAudit.size))
            },commit:{precondition(count==106)})
            let replay=try ReturnFile.open(file)
            guard let stats=replay.returnResponse else {throw ManualReport.invalid}
            precondition(summary==replay.report && replay.levels==nil && stats.slots.count==2)
            precondition(stats.change.input==index && stats.tableSHA256==table.sha256)
            for k in 0..<4 {
                let initial=stats.slots[0][k],response=stats.slots[1][k]
                precondition(initial.firstHalfBlock==nil && initial.firstCrossing==nil)
                if k/2==index {
                    let sign=index==0 ? 1:-1
                    var total=0
                    for group in 624..<640 {
                        let noise=(335000*8+group+k)%5-2
                        total+=noise+sign*(group<631 ? -25:23)
                    }
                    let target=response.beforeCodes+stats.change.expectedDeltaCodes/2
                    let passed=(Double(total)/16-target)*Double(sign)>=0
                    precondition(response.firstHalfBlock==(passed ? 624:640) && response.crossings==k%2)
                    precondition(response.firstCrossing==(k%2==0 ? nil:900))
                } else {
                    precondition(response.firstHalfBlock==nil && response.crossings==nil)
                }
            }
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys]
            try encoder.encode(stats).write(to:file.appendingPathExtension("json"),options:.withoutOverwriting)
            reject { _=try ManualFile.open(file) }
            reject { _=try InputFile.open(file) }
            reject { _=try PassiveFile.open(file) }
            reject { _=try FullAnalogFile.open(file) }
        }
        precondition(offset==data.count)
        print("Return archives: 212 pages and 16 lanes, \(negative) altered reports rejected")
    }
}
