import Foundation

@main enum ManualTest {
    static func main() throws {
        let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        let dir=URL(fileURLWithPath:CommandLine.arguments[2])
        let small=CommandLine.arguments.last=="--small"
        let minimum=CommandLine.arguments.last=="--50mv"
        let again=CommandLine.arguments.last=="--again"
        let wide=CommandLine.arguments.last=="--wide"
        let coupled=CommandLine.arguments.last=="--coupling"
        let mixed=CommandLine.arguments.last=="--mixed"
        let load=mixed || CommandLine.arguments.last=="--load"
        let shifted=coupled || wide || minimum || small || CommandLine.arguments.last=="--positions"
        var offset=0,rejected=0
        for a in -4...4 {
            for b in -4...4 {
                let position=TomicPosition(a,b)!
                precondition(TomicPosition(arguments:position.arguments)==position)
                for mask in 1...3 {
                    let ac=TomicPosition(a,b,acMask:mask)!
                    precondition(TomicPosition(arguments:ac.arguments)==ac && ac.arguments.count==3)
                    precondition(ac.key(preset:1000,version:137)==nil)
                    let key=ac.key(preset:1000,version:138)!
                    precondition(TomicPosition(key:key,preset:1000,version:138)==ac)
                    precondition(TomicPosition(key:key,preset:1000,version:137)==nil)
                }
                for ac in 0...3 {
                    for term in 1...3 {
                        let c=TomicPosition(a,b,acMask:ac,loadMask:term)!
                        precondition(TomicPosition(arguments:c.arguments)==c && c.arguments.count==(ac==0 ? 3:4))
                        precondition(c.key(preset:1000,version:139)==nil)
                        precondition(c.key(preset:10000,version:140)==nil)
                        for mv in [50,100,200,500,1000,2000,5000] {
                            for band in [20,175,300] {
                                let preset=TomicFrontPreset(rangeMV:mv,bandMHz:band,version:140)!
                                let allowed=mv<5000 || ((a==0 || term&1==0) && (b==0 || term&2==0))
                                let k=c.key(preset:preset.field,version:140)
                                precondition((k != nil)==allowed)
                                if let k {
                                    precondition(TomicPosition(key:k,preset:preset.field,version:140)==c)
                                    precondition(TomicPosition(key:k|(1<<28),preset:preset.field,version:140)==nil)
                                    precondition(TomicPosition(key:k,preset:preset.field,version:139)==nil)
                                }
                            }
                        }
                    }
                }
                for v in [116,119,121,122,123] {
                    let token=position.key(preset:1000,version:v)
                    precondition((token != nil)==(v>=123 || a==0 && b==0))
                    if let token {
                        precondition(TomicPosition(key:token,preset:1000,version:v)==position)
                        precondition(TomicPosition(key:token,preset:5000,version:v)==nil)
                    }
                }
            }
        }
        precondition(TomicPosition(0,0,loadMask:4)==nil && TomicPosition(-4,4,loadMask: -1)==nil)
        for wrong in [["0","0","50r"],["0","0","50r10"],["0","0","50r1","ac1"],
                      ["0","0","50r1","50r01"],["1","0","ac01",""],["1","0","AC0","50r0"],
                      ["0","0"],["+1","2"],["-0","1"],["0","4","1"],["5","0"],["1"],["1","-5"],["1","04"]] {
            precondition(TomicPosition(arguments:wrong)==nil)
        }
        for bad in [Int.min,-1,0,Int.max,1000|(168<<16),1000|(209<<16),1000|(127<<16),PXIeReturnA,PXIeReturnB] {
            precondition(TomicPosition(key:bad,preset:1000,version:123)==nil)
        }
        func words(_ n:Int)->[UInt64] {
            defer {offset+=n*8}
            return FullAnalogAudit.words(data,offset,n)
        }
        func reject(_ body:() throws -> Void) {
            do {try body();preconditionFailure("manual accepted case \(rejected)")} catch {rejected+=1}
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
        let base=TomicProfile(table,card:"A",registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:base,meta:words(16))
        var previous:AnalogReport?,lastRef:UInt64=0,firstPage:Data?
        let spans=load ? [50,5000]:again ? [10000,10000,10000,10000]:(wide ? [20000,50000]:minimum ? [50,200]:small ? [100,500]:[1000,10000])
        for (pair,mv) in spans.enumerated() {
            let other=mixed ? TomicFrontPreset(rangeMV:pair==0 ? 50000:100,bandMHz:pair==0 ? 300:175):nil
            let preset=TomicFrontPreset(rangeMV:mv,bandMHz:again || pair==0 ? 20:300,second:other)!
            let p=base.qualified(preset)!
            if !again || pair==0 { previous=try AnalogReport(test:.front,profile:p,meta:words(16),words:words(PXIeAnalogBytes/8)) }
            let f=previous!
            let v=words(PXIeManualWords)
            func make(_ header:[UInt64],_ name:String="directDMA",_ ids:[String]=["0x111","0x112"])->ManualSource {
                ManualSource(source:name,table:table,front:f,trim:trim,bindings:ids,receipt:header)
            }
            let expected:TomicPosition
            if load {
                expected=pair==0 ? TomicPosition(-4,3,acMask:1,loadMask:1)!:TomicPosition(0,mixed ? -3:0,acMask:2,loadMask:3)!
                let status=UInt64(0xc03^expected.loadMask)
                precondition(v[6]>>32==status && v[63]&0xffff_ffff==status && v[9]>>40==0xc03)
                for (i,base) in [(6,32),(9,40),(63,0)] {
                    for diff:UInt64 in [1,2,3,0x100,0x400,0x800,0x800000] {
                        var bad=v
                        bad[i]^=diff<<base
                        reject { _=try make(bad).audit(replay:true) }
                    }
                }
                for field in [3,4,5] {
                    for bit in 0..<64 {
                        var bad=v
                        bad[field]^=UInt64(1)<<bit
                        reject { _=try make(bad).audit(replay:true) }
                    }
                }
            } else {
                expected=again ? [TomicPosition.zero,TomicPosition(-3,0)!,TomicPosition(0,3)!,.zero][pair]:shifted ? (pair==0 ? TomicPosition(-4,3,acMask:coupled ? 1:0)!:TomicPosition(2,-1,acMask:coupled ? 2:0)!):.zero
            }
            if mixed {
                precondition(expected.localKey(preset:p.testPresetField,version:150)==nil)
                precondition(expected.listenerKey(preset:p.testPresetField,version:152)==nil)
                precondition(expected.listenerKey(preset:p.testPresetField,version:p.version)==Int(v[2]&0xffff_ffff))
                for bit in 0..<16 {
                    var bad=v
                    bad[2]^=1<<bit
                    reject { _=try make(bad).audit(replay:true) }
                }
            }
            precondition(expected.localKey(preset:p.testPresetField,version:p.version)==Int(v[2]&0xffff_ffff))
            let s=make(v)
            for flip:UInt64 in [1<<16,1<<24,1<<25,1<<26,1<<27,1<<28,1<<32,1<<48] {
                var bad=v
                bad[2]^=flip
                reject { _=try make(bad).audit(replay:true) }
            }
            let plan=try s.audit(replay:false)
            precondition(plan.records.count==2 && plan.records.allSatisfy {$0.tdcWord==0})
            reject { _=try make(v,"fixture").audit(replay:true) }
            reject { _=try make(v,"directDMA",["0x111","0x111"]).audit(replay:true) }
            reject { _=try make(Array(v.dropLast())).audit(replay:true) }
            for i in v.indices {
                var bad=v
                bad[i]=UInt64.max
                reject { _=try make(bad).audit(replay:true) }
            }
            if again {
                precondition(v[56]==lastRef && v[10]>>40==pair)
                let page=data.subdata(in:offset..<(offset+FullAnalogAudit.size))
                if let stale=firstPage {
                    var check=plan
                    reject {try check.accept(stale)}
                    for i in 13...15 {
                        var mutated=page
                        mutated[i*8]^=1
                        var badPlan=plan
                        reject {try badPlan.accept(mutated)}
                    }
                    for (i,word) in [(56,0),(56,UInt64(1)<<61),(56,plan.records[0].start),
                                     (57,2),(57,UInt64(1)<<32|0x3c076),(58,1),(60,80),(60,8)] {
                        var bad=v
                        bad[i]=word
                        reject { _=try make(bad).audit(replay:true) }
                    }
                } else { firstPage=page }
                lastRef=plan.records[1].reference
            }
            let fileKey=again ? "round-\(pair+1)":"local-\(mv)"
            let url=dir.appendingPathComponent(fileKey+".fixture")
            var count=0,committed=false
            let summary=try ManualFile.write(to:url,source:s,read:{ page in
                count+=1
                precondition(count==page && !committed)
                defer {offset+=FullAnalogAudit.size}
                return data.subdata(in:offset..<(offset+FullAnalogAudit.size))
            },commit:{precondition(count==106 && !committed);committed=true})
            let r=try ManualReport.decode(Array(v.prefix(16)),profile:p,transfers:summary.physicalReads)
            precondition(r.position==expected && r.round==(again ? pair+1:1))
            if again {precondition(r.fields["ManualReceiver"]==0x3c076)}
            var row=r.fields
            row["ProbeVersion"]=p.version
            row.merge(preset.fields){_,v in v}
            precondition(committed && r.verified(profile:p,row:row))
            for k in row.keys {
                var bad=row
                bad[k]=nil
                precondition(!r.verified(profile:p,row:bad))
            }
            let file=try ManualFile.open(url)
            precondition(file.report==summary && file.levels?.comparator==nil && file.levels?.searchRadius==0)
            guard let levels=file.levels else {throw ManualReport.invalid}
            precondition(levels.coupling==(coupled || load ? expected.coupling:nil))
            precondition(levels.impedanceOhms==(load ? expected.impedanceOhms:nil))
            let bandwidth=mixed ? (pair==0 ? [20,300]:[500,175]):(pair==0 ? [20,20]:[500,500])
            precondition(levels.bandwidthMHz==(load ? bandwidth:nil))
            precondition(levels.rangesMV==(mixed ? [mv,p.range(1)]:nil))
            precondition(levels.bandsMHz==(mixed ? [p.testBandMHz,p.band(1)]:nil))
            for (index,scale) in levels.scales.enumerated() {
                let target=expected.offsetMV(index,rangeMV:p.range(index))
                precondition(abs(scale.zeroMV-target)<Double(p.range(index))*0.001 && scale.offsetDAC==r.offsetDAC[index])
            }
            for (index,slot) in levels.slots.enumerated() {
                for lane in slot.lanes {
                    precondition(lane.crossings==nil && lane.closestCrossingGroups==nil)
                    precondition((index==0 ? lane.atMaxRail:lane.atMinRail)>0)
                    precondition(lane.minCode<lane.maxCode && lane.peakToPeakMV>0 && lane.acRMSMV>0)
                }
            }
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys]
            try encoder.encode(levels).write(to:url.appendingPathExtension("json"),options:.withoutOverwriting)
            reject { _=try InputFile.open(url) }
            reject { _=try PassiveFile.open(url) }
            reject { _=try FullAnalogFile.open(url) }
        }
        precondition(offset==data.count)
        print("Manual replay: \(spans.count*106) pages, \(spans.count*2) records, \(rejected) rejections")
    }
}
