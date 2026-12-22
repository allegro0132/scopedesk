import Foundation

@main struct LocalSlotsTest {
    static func main() throws {
        let source=URL(fileURLWithPath:CommandLine.arguments[1])
        let dest=URL(fileURLWithPath:CommandLine.arguments[2])
        let data=try Data(contentsOf:source,options:.mappedIfSafe)
        var offset=0,rejected=0
        func words(_ n:Int)->[UInt64] {
            defer {offset+=n*8}
            return FullAnalogAudit.words(data,offset,n)
        }
        func reject(_ action:() throws -> Void) {
            do {try action();preconditionFailure("unexpected acceptance \(rejected)")} catch {rejected+=1}
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
        let base=TomicProfile(table,card:"A",registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:base,meta:words(16))
        let profile=base.qualified(TomicFrontPreset(rangeMV:1000,bandMHz:20)!)!
        let front=try AnalogReport(test:.front,profile:profile,meta:words(16),words:words(PXIeAnalogBytes/8))
        precondition(InputDepth.one.localRequest(round:1,version:182)==nil)
        precondition(InputDepth.two.localRequest(round:4,version:171)==3<<32)
        for depth in [InputDepth.four,.eight,.sixteen] {
            let k=depth.rawValue
            let raw=words(depth.localWords)
            let token=UInt64(k==4 ? PXIeLocalFourRequest:k==8 ? PXIeLocalEightRequest:PXIeLocalSixteenRequest)<<32
            precondition(depth.localRequest(round:1,version:181)==nil)
            let minimum=k==16 ? 197:182
            precondition(depth.localRequest(round:1,version:minimum)==token)
            precondition(depth.localRequest(round:1,version:minimum-1)==nil)
            precondition(depth.localRequest(round:2,version:minimum)==nil)
            precondition(ManualReport.slotCount(String(k)+"r")==depth)
            precondition(InputDepth(local:(raw[0]&0xffff_ffff_0000_0000)|UInt64(0x51600000+minimum-6))==nil)
            if k==16 {
                precondition(depth.localWords==162 && depth.localLimitUS==80000 && depth.pages==848)
                precondition(token>>32==0x5160b010 && raw[0]>>32==0x5160b110)
                precondition(raw[10]>>32==0x3fffc)
                precondition(depth.expiry != depth.localMarker && depth.success != depth.localMarker)
            }
            precondition(InputDepth(local:raw[0])==depth && InputDepth(marker:raw[0])==nil)
            precondition(InputDepth(local:(raw[0]&0xffff_ffff_0000_0000)|0x516000b0)==nil)
            func make(_ v:[UInt64])->ManualSource {
                ManualSource(source:"directDMA",table:table,front:front,trim:trim,
                             bindings:["0x111","0x112"],receipt:v)
            }
            let src=make(raw)
            let audit=try src.audit(replay:true)
            precondition(audit.totalPages==depth.pages && audit.records.count==k)
            precondition(src.captureRound==nil && audit.records.allSatisfy {$0.depth==depth && $0.timing==nil})
            for i in raw.indices {
                var bad=raw
                bad[i]=UInt64.max
                reject { _=try make(bad).audit(replay:true) }
            }
            for i in 0..<k {
                let pos=12+i*2
                for replacement in [raw[pos],raw[pos]+999,UInt64(depth.span-PXIeStreamGuard)<<32|(raw[pos+1]&0xffff_ffff)] {
                    var bad=raw
                    bad[pos+1]=replacement
                    reject { _=try make(bad).audit(replay:true) }
                }
            }
            var bad=raw
            bad[0]=UInt64(PXIeManualMarker)<<32|(raw[0]&0xffff_ffff)
            reject { _=try make(bad).audit(replay:true) }
            reject { _=try make(Array(bad.prefix(PXIeManualWords))).audit(replay:true) }
            reject { _=try make(raw+[0]).audit(replay:true) }
            let url=dest.appendingPathComponent("local\(k).pxmanual")
            var next=1,done=false
            let report=try ManualFile.write(to:url,source:src,read:{number in
                precondition(number==next && !done)
                next+=1
                defer {offset+=PXIeFullBytes}
                return data.subdata(in:offset..<(offset+PXIeFullBytes))
            },commit:{
                precondition(!done && next==depth.pages+1)
                done=true
            })
            let file=try ManualFile.open(url)
            let summary=try ManualReport.decode(Array(raw.prefix(16)),profile:profile,transfers:report.physicalReads)
            precondition(summary.state14After==(k==16 ? Array(1...15):[]))
            precondition(summary.fields["InputTarget"]==k && summary.depth==depth && summary.round==1)
            precondition(summary.position?.loadMask==(k==8 ? 2:1))
            precondition(file.report==report && done && report.pages==53*k && report.splitWindows==2)
            precondition(file.levels?.slots.count==k && file.levels?.comparator==nil)
            precondition(report.physicalReads==depth.frames+2 && report.anchors==k)
            for (i,event) in file.records.enumerated() {
                let page=try file.page(ManualFile.referencePage,slot:i)
                for lane in 0..<4 {
                    for (j,word) in page.columns[lane].enumerated() {
                        let position=(event.first+page.first+j)%(depth.span/8)
                        let value=(position*37+i*79+lane*3)%1024-512
                        precondition(Int(word)==value)
                    }
                }
            }
            reject { _=try file.page(1,slot:k) }
            reject { _=try InputFile.open(url) }
            reject { _=try ReturnFile.open(url) }
            print("Local \(k) slots, \(report.pages) pages, \(report.physicalReads) reads, all reference pages checked")
        }
        precondition(offset==data.count)
        print("Local slot timing, metadata and replay",rejected,"rejections")
    }
}
