import Foundation

extension RingTests {
    static func runFlow(_ root:URL,seconds:Int=45) throws {
        let size=RingWriter.frameBytes,folder=root.appendingPathComponent(seconds==45 ? "flow":"flow-\(seconds)")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let version=seconds==45 ? 184:186,limit=seconds==45 ? 11722:46890
        let edges=[8738,17479,26220,34961,43702]
        precondition(RingReport.duoSelector(seconds,version:version)==nil && RingReport.limit(seconds)==limit)
        reject {try RingWriter(folder:folder,card:"A",id:"0x123",seconds:seconds,version:version-1)}
        let writer=try RingWriter(folder:folder,card:"A",id:"0x123",seconds:seconds,version:version)
        var preview=RingPreviewJoiner(limit:limit),blocks=0,receipt=Data()
        reject {try preview.accept(1,Data(count:PXIeStreamWindowBytes))}
        let handle=FileHandle.standardInput
        while true {
            let frame=handle.readData(ofLength:size)
            if frame.count != size {receipt=frame;break}
            try autoreleasepool {
                let i=writer.frames
                try writer.append(frame,receivedUS:UInt64(10000+i*(seconds==900 ? 19200:3840)),published:UInt32(i+1))
                if let (index,samples)=try preview.accept(i,frame.subdata(in:PXIeRingWords*8..<size)) {
                    precondition(index==blocks && samples.count==30976)
                    samples.withUnsafeBytes {raw in
                        let words=raw.bindMemory(to:Int16.self)
                        for j in words.indices {precondition(Int(words[j])==((index*15360+j)%73)<<6)}
                    }
                    blocks+=1
                } else {
                    precondition(edges.contains { i >= $0 && i<$0+3 } && !preview.finished)
                }
            }
        }
        precondition(preview.finished && receipt.count==416 && (seconds==45 ? [8742,11722]:[43706,46890]).contains(writer.frames))
        let n=writer.frames
        func words(_ offset:Int)->[UInt64] {
            receipt.withUnsafeBytes {raw in
                (0..<16).map {raw.loadUnaligned(fromByteOffset:32+(offset*16+$0)*8,as:UInt64.self)}
            }
        }
        let saved=try writer.finish(summary:words(0),control:words(1),trace:words(2),origin:"fixture")
        let file=try RingFile.open(saved.url),r=file.report
        let b=file.budget
        precondition(b.circular && b.rollovers==r.slotRollovers && b.fetch.count==r.frames)
        precondition(b.blockInterval?.count==r.frames-3*r.slotRollovers-1 && b.projections.isEmpty)
        precondition(b.blockInterval?.totalUS==b.lastEndUS-b.firstEndUS && b.minLeadBytes>=0)
        let laps=edges.filter {$0+4<=n}.count
        precondition(r.divisor==(seconds==900 ? 6250:1250) && r.frames==n && r.stoppedEarly==(n<limit) && !r.timebaseVerified)
        precondition(r.circular && r.logicalWindows==blocks && blocks==n-3*laps && r.groups==blocks*3840)
        precondition(r.stats.matches==n-1-laps && r.stats.retainedBytes==r.groups*8)
        var total=0
        for i in 1...file.pages {
            try autoreleasepool {
                let page=try file.page(i)
                precondition(page.firstGroup==total && page.columns.count==4)
                for (j,column) in page.columns.enumerated() {
                    precondition(column.count==page.columns[0].count)
                    for k in column.indices {precondition(column[k]==((page.firstGroup+k)*4+j)%73)}
                }
                total+=page.columns[0].count
            }
        }
        precondition(total==r.groups)
        print("Circular stream: \(n) DMA windows, \(blocks) previews, \(r.groups*4) signed codes, \(file.pages) pages")
    }
}
