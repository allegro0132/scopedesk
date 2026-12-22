import Foundation

// Feed one page at a time from tests/local_slots.cpp. Check the completed
// file with the actual ScopeDesk importer. No hardware calls are made.
@main struct SegmentBufferTests {
    static func read(_ n:Int)->Data {
        var d=Data()
        while d.count<n {
            let piece=FileHandle.standardInput.readData(ofLength:n-d.count)
            precondition(!piece.isEmpty)
            d.append(piece)
        }
        return d
    }
    static func words(_ n:Int)->[UInt64] {FullAnalogAudit.words(read(n*8),0,n)}

    static func verify(_ file:ManualFile,_ mask:Int) throws {
        for i in file.records.indices {
            let item=SD200Recording.manual(file,i), event=file.records[i]
            var next=0
            for number in 1...item.pages {
                try autoreleasepool {
                    let frame=try item.frame(page:number,previewPairs:true,nominalClock:true)
                    precondition(frame.channels.count==2 && frame.count>0 && frame.first==next)
                    precondition(frame.intervalS==1/2.5e9)
                    let d=frame.metadata.details
                    precondition(d["layout"]=="candidate01_23" && d["orderVerified"]=="false")
                    for lane in 0...1 {
                        let loaded=(mask>>lane)&1 != 0
                        precondition(d["requestedBandwidthMHz\(lane)"]==(loaded ? "500":"300"))
                        precondition(d["requestedImpedanceOhms\(lane)"]==(loaded ? "50":"1000000"))
                        let values=frame.values[frame.channels[lane]]!
                        precondition(values.count==frame.count)
                        for j in values.indices {
                            let group=(event.first+(next+j)/2)%(event.depth.span/8)
                            let column=lane*2+(next+j)%2
                            let code=(group*37+i*79+column*3)%1024-512
                            precondition(values[j]==Double(code))
                        }
                    }
                    next+=frame.count
                }
            }
            precondition(next==FullAnalogRecord.groups*2)
        }
    }

    // The simulated last slot deliberately splits both its witness and a
    // compact frame. A changed, discarded prefix must still be compared
    // with samples retained from a neighboring transaction at slot close.
    static func tamper(_ url:URL,_ source:ManualSource) throws {
        let input=try FileHandle(forReadingFrom:url)
        defer {try? input.close()}
        try input.seek(toOffset:UInt64(ManualFile.headerSize))
        var audit=try source.audit(replay:false)
        let stride=PXIeDepthFrameBytes, payload=448
        let cuts:[Int:[Int]]=[
            1:[4,24,32,128,152,160,payload+PXIeWaveBytes],
            2:[168,172,184,320,448,448+PXIeBulkWindowBytes],
            3:[payload+1],
            44:[24,32,128+stride,128+7*stride+40,payload+stride+1,128+8*stride],
            45:[payload+8*stride+1],
            136:[152,160,152+stride,168+stride,payload+stride+PXIeWaveBytes],
            158:[24,128+6*stride+24,128+7*stride+40,128+9*stride+56,128+10*stride],
            180:[72,80,112,PXIeFullBytes-1]
        ]
        var discarded:FullAnalogAudit?
        var denied=0
        for n in 1...180 {
            try autoreleasepool {
                guard let page=try input.read(upToCount:PXIeFullBytes),page.count==PXIeFullBytes
                else {throw ManualReport.invalid}
                for at in cuts[n] ?? [] {
                    var bad=page, branch=audit
                    bad[at]^=1
                    do {try branch.accept(bad);preconditionFailure("page \(n), byte \(at) accepted")} catch {denied+=1}
                    do {try branch.accept(page);preconditionFailure("retried a failed page")} catch {}
                }
                if n==158 {
                    var changed=page
                    changed[payload+6*stride]^=64
                    discarded=audit
                    try discarded!.accept(changed)
                } else if n==180 {
                    do {try discarded!.accept(page);preconditionFailure("discarded prefix accepted")} catch {denied+=1}
                } else if n>158 {
                    try discarded!.accept(page)
                }
                if n==179 {
                    do {_=try audit.result();preconditionFailure("early publication")} catch {denied+=1}
                }
                try audit.accept(page)
            }
        }
        _=try audit.result()
        precondition(denied==cuts.values.reduce(2){$0+$1.count})
        print("Completed Buffer rejected \(denied) malformed pages and premature results")
    }

    static func main() throws {
        precondition(CommandLine.arguments.count==2)
        let dest=URL(fileURLWithPath:CommandLine.arguments[1])
        let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
        let base=TomicProfile(table,card:"A",registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:base,meta:words(16))
        let profile=base.qualified(TomicFrontPreset(rangeMV:1000,bandMHz:300)!)!
        let front=try AnalogReport(test:.front,profile:profile,meta:words(16),words:words(PXIeAnalogBytes/8))
        for depth in [InputDepth.four,.eight,.sixteen] {
            try autoreleasepool {
                let count=depth.rawValue, mask=count==4 ? 3:count==8 ? 2:1
                let source=ManualSource(source:"directDMA",table:table,front:front,trim:trim,
                                        bindings:["0x111","0x112"],receipt:words(depth.localWords))
                let url=dest.appendingPathComponent("local\(count).pxmanual")
                let monitor=FullReadMonitor(card:"A",entry:456,depth:depth,layout:.segmented)!
                let key=Int(source.receipt[2]&0xffff_ffff)
                precondition(key==0x83e8 | mask<<26)
                precondition(!ManualReport.largeBuffer(version:283,key:key,depth:depth))
                precondition(ManualReport.accepts(689*count,version:283,key:key,depth:depth))
                precondition(ManualReport.largeBuffer(version:table.version,key:key,depth:depth))
                for bad in [60*count-1,63*count+1,689*count,88] {
                    precondition(!ManualReport.accepts(bad,version:table.version,key:key,depth:depth))
                }
                for other in [key | (1<<24),key | (128<<16),1000] {
                    precondition(!ManualReport.largeBuffer(version:table.version,key:other,depth:depth))
                }
                var pages=0, closed=false
                func check() {
                    let status=monitor.snapshot()!
                    precondition(status.pages==pages && status.totalPages==45*count && status.records==count)
                    precondition((status.plot?.number ?? 0)==pages/45)
                }
                let report=try ManualFile.write(to:url,source:source,preview:monitor,read:{ n in
                    check()
                    precondition(n==pages+1 && !closed)
                    pages+=1
                    return read(PXIeFullBytes)
                },commit:{
                    check()
                    precondition(pages==count*45 && !closed)
                    closed=true
                })
                let decoded=try ManualReport.decode(Array(source.receipt.prefix(16)),profile:profile,
                                                    transfers:report.physicalReads)
                precondition(closed && decoded.position?.loadMask==mask && decoded.depth==depth)
                precondition(report.pages==count*45 && report.anchors==count && report.splitWindows==2)
                precondition(report.physicalReads==60*count+2 && report.seams==58*count)
                precondition(decoded.fields["InputFrames"]==60*count && decoded.fields["InputPages"]==count*45)
                precondition(decoded.fields["InputTransfers"]==report.physicalReads)
                let file=try ManualFile.open(url)
                precondition(file.report==report && file.records.count==count)
                if count==4 {try tamper(url,source)}
                try verify(file,mask)
                print("Buffer \(count) records, \(report.pages) pages, \(report.physicalReads) reads, \(report.retainedBytes/2) codes")
            }
        }
        precondition(FileHandle.standardInput.readData(ofLength:1).isEmpty)
    }
}
