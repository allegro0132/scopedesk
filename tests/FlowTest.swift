import Foundation

extension RingTests {
    static func runFlow(_ root:URL,seconds:Int=45,inMemory:Bool=false,saveCopy:Bool=false) throws {
        let ram=inMemory ? StreamMemory():nil
        let size=RingWriter.frameBytes
        let folder=ram?.folder ?? root.appendingPathComponent(seconds==45 ? "flow":"flow-\(seconds)")
        let initial=try FileManager.default.contentsOfDirectory(atPath:root.path)
        if ram==nil {try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)}
        let version=seconds==45 ? 184:186,limit=seconds==45 ? 11722:46890
        let edges=[8738,17479,26220,34961,43702]
        precondition(RingReport.duoSelector(seconds,version:version)==nil && RingReport.limit(seconds)==limit)
        reject {try RingWriter(folder:folder,card:"A",id:"0x123",seconds:seconds,version:version-1)}
        let writer=try RingWriter(folder:folder,card:"A",id:"0x123",seconds:seconds,version:version,memory:ram)
        var preview=RingPreviewJoiner(limit:limit),blocks=0,receipt=Data(),latest=Data()
        reject {try preview.accept(1,Data(count:PXIeStreamWindowBytes))}
        let handle=FileHandle.standardInput
        while true {
            // FileHandle creates autoreleased input storage. Bound its
            // lifetime just as the real reader bounds a mapped DMA slot.
            let frame=autoreleasepool {handle.readData(ofLength:size)}
            if frame.count != size {receipt=frame;break}
            try autoreleasepool {
                let i=writer.frames
                try writer.append(frame,receivedUS:UInt64(10000+i*(seconds==900 ? 19200:3840)),published:UInt32(i+1))
                if let (index,samples)=try preview.accept(i,frame.subdata(in:PXIeRingWords*8..<size)) {
                    precondition(index==blocks && samples.count==30976)
                    latest=samples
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
        let file:RingFile
        if let ram {
            try ram.seal()
            guard let opened=ram.wave("A") else {throw StreamMemory.invalid}
            file=opened
            precondition(file.report==saved.report && file.url.scheme=="sd200-ram")
            precondition(ram.byteCount==16384+n*(size+16) && file.matchesLastPreview(latest))
            latest[latest.count-1] ^= 1
            precondition(!file.matchesLastPreview(latest))
        } else {file=try RingFile.open(saved.url)}
        let r=file.report
        let b=file.budget
        precondition(b.circular && b.rollovers==r.slotRollovers && b.fetch.count==r.frames)
        precondition(b.blockInterval?.count==r.frames-3*r.slotRollovers-1 && b.projections.isEmpty)
        precondition(b.blockInterval?.totalUS==b.lastEndUS-b.firstEndUS && b.minLeadBytes>=0)
        let laps=edges.filter {$0+4<=n}.count
        precondition(r.divisor==(seconds==900 ? 6250:1250) && r.frames==n && r.stoppedEarly==(n<limit) && !r.timebaseVerified)
        precondition(r.circular && r.logicalWindows==blocks && blocks==n-3*laps && r.groups==blocks*3840)
        precondition(r.stats.matches==n-1-laps && r.stats.retainedBytes==r.groups*8)
        // Independent moments of the source period, including each column's
        // partial tail. A duplicate group at a wrap changes the totals.
        for (index,lane) in file.levels.lanes.enumerated() {
            let full=r.groups/73
            let tail=(0..<(r.groups%73)).map{($0*4+index)%73}
            let sum=full*72*73/2+tail.reduce(0,+)
            let squares=full*72*73*145/6+tail.reduce(0){$0+$1*$1}
            precondition(lane.minCode==0 && lane.maxCode==72 && lane.atMinRail+lane.atMaxRail==0)
            precondition(lane.sum==Int64(sum) && lane.sumOfSquares==Int64(squares))
        }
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
        if let ram {
            let current=try FileManager.default.contentsOfDirectory(atPath:root.path)
            precondition(Set(current)==Set(initial))
            print("RAM circular readback:",ram.byteCount,"bytes across",laps,"board-memory wrap(s), no files")
            precondition(ram.importBudget==RingWriter.requiredMemory(frames:n,layout:r.layout))
            precondition(ram.importBudget>ram.byteCount)
            if saveCopy {
                let copy=root.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString,isDirectory:true)
                let progress=StreamSaveProgress()
                let start=DispatchTime.now().uptimeNanoseconds
                try ram.export(to:copy,progress:progress) { _,checked in
                    precondition(checked.count==1 && checked["A"]?.image==nil)
                    precondition(checked["A"]?.report==r && checked["A"]?.levels==file.levels)
                    precondition(checked["A"]?.budget==b && checked["A"]?.overview==file.overview)
                    precondition(progress.snapshot.stage == .checking("A",n,n) && progress.timing==nil)
                }
                let duration=DispatchTime.now().uptimeNanoseconds-start
                let size=try copy.appendingPathComponent("A.pxstream").resourceValues(forKeys:[.fileSizeKey]).fileSize
                precondition(size==ram.byteCount && ram.ready && ram.wave("A")?.report==r)
                guard let timing=progress.timing else {throw StreamMemory.invalid}
                precondition(timing.waveforms==1 && timing.waveformBytes==ram.byteCount && timing.metadataBytes==0)
                precondition(timing.writeUS>0 && timing.verifyUS>0 && timing.elapsedUS>=timing.verifyUS+timing.writeUS)
                precondition(timing.elapsedUS<=Int(duration/1000))
                print("Copy in µs, waveform and sync",timing.writeUS,"read back",timing.verifyUS,"total",timing.elapsedUS)
                try FileManager.default.removeItem(at:copy)
                print("Verified requested test copy and removed its directory",ram.byteCount,"bytes in",duration/1_000_000,"ms")
            }
        }
        print("Circular stream: \(n) DMA windows, \(blocks) previews, \(r.groups*4) signed codes, \(file.pages) pages")
    }
}
