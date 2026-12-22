import Foundation

/// Replay the CPU copy protocol. The same physical ring is reused, and
/// overwritten immediately after each acknowledgement. No IOKit connection.
extension FrontRingTests {
    final class DoubleViews: @unchecked Sendable {
        // The worker is the only writer. The caller reads after run() joins.
        var seen=0,callbacks=0
        var rate:Int?
        var compact=false
        var previousEnd=0,previousRaw=0
        func accept(_ u:ScopeUpdate,stop:StreamStop,frames:Int,raw:Data,base:Int) {
            callbacks+=1
            rate=u.hostBytesPerSecond
            if compact {seen+=1}
            let i=seen/2
            let pos=base+i*RingLayout.wide.incoming+320+(seen%2)*PXIeStreamBlockBytes
            precondition(u.data==raw[pos..<(pos+PXIeStreamWindowBytes)])
            precondition(u.index==seen && u.target==652 && u.divisor==500 && u.card=="A")
            precondition(u.previewClock?.method==PXIeRingDoubleOne && u.previewClock?.limit==326)
            if compact || seen%2==0 {
                precondition(u.atUS>previousEnd && u.progress>previousRaw)
            } else {
                precondition(u.atUS==previousEnd && u.progress==previousRaw)
            }
            previousEnd=u.atUS
            previousRaw=u.progress
            seen+=1
            if frames<326 && seen==2*frames {stop.request()}
        }
    }
    static func doubleWindow(_ root:URL,_ url:URL) throws {
        let raw=try Data(contentsOf:url),width=RingLayout.wide.incoming
        let version=Int(PXIeStampAPI)-0x51600000+5
        precondition(width==62016 && MemoryLayout<PXIeDoubleFrame>.size==width && version>=268)
        precondition(RingWriter.waveformBytes(seconds:1,layout:.wide)==16384+326*62032)
        func reject<T>(_ work:() throws -> T) {
            do {_=try work();fatalError("unexpected wide acceptance")} catch {}
        }
        func words(_ at:Int,_ n:Int=16)->[UInt64] {
            raw.withUnsafeBytes {p in (0..<n).map{p.loadUnaligned(fromByteOffset:at+8*$0,as:UInt64.self)}}
        }
        func folder(_ name:String)throws->URL {
            let d=root.appendingPathComponent("wide-"+name)
            try FileManager.default.createDirectory(at:d,withIntermediateDirectories:false)
            return d
        }
        var start=0
        for n in [326,1,33] {
            let base=start,h=base+n*width
            precondition(h+592<=raw.count)
            start=h+592
            let meta=words(h+424,14)
            let names=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                       "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
            var fields=Dictionary(uniqueKeysWithValues:zip(names.map{"RingFront"+$0},meta.prefix(13).map{Int($0)}+[1,5,0,1]))
            if meta[13] != 0 {fields["RingFrontTermination"]=Int(meta[13])}
            let front=RingFront(binding:456,tableSHA256:String(repeating:"c",count:64),fields:fields)
            let summary=words(h+32)
            precondition(front.valid(version:version) && front.presetKey==1000)
            if n==33 {precondition(h+592==raw.count)}
            func session(_ mode:String,memory:StreamMemory?=nil) throws -> RingFile {
                let d=try memory?.folder ?? folder("\(n)-"+mode)
                let buf=UnsafeMutableRawPointer.allocate(byteCount:PXIeRingBytes,alignment:16)
                defer {buf.deallocate()}
                buf.initializeMemory(as:UInt8.self,repeating:0,count:PXIeRingBytes)
                let header=buf.assumingMemoryBound(to:PXIeRingHeader.self)
                let ack=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
                ack.initialize(to:PXIeRingControl())
                defer {ack.deinitialize(count:1);ack.deallocate()}
                let writer=try RingWriter(folder:d,card:"A",id:"0x1c8",seconds:1,version:version,
                                          layout:mode=="narrow" ? .ordinary:.wide,memory:memory)
                let stop=StreamStop(),views=DoubleViews()
                views.compact=memory != nil
                let reader=RingReader(testing:header,control:ack,writer:writer,stop:stop,registry:456,lastPreviewOnly:views.compact)
                let result=try reader.run({views.accept($0,stop:stop,frames:n,raw:raw,base:base)},front:{front}) {
                    header.pointee.api=UInt64(PXIeStampAPI)
                    header.pointee.registry=456
                    header.pointee.limit=UInt32(mode=="limit" ? 652:326)
                    header.pointee.divisor=500
                    raw.withUnsafeBytes {p in
                        buf.advanced(by:PXIeRingLiveClockOffset).copyMemory(from:p.baseAddress!.advanced(by:h+536),byteCount:56)
                    }
                    if mode=="clock" {buf.storeBytes(of:UInt64(0),toByteOffset:PXIeRingLiveClockOffset,as:UInt64.self)}
                    FixtureRingState(header,UInt32(PXIeRingRunning))
                    if mode=="overflow" {FixtureRingPublish(header,33);return summary}
                    let deadline=DispatchTime.now() + .seconds(16)
                    for i in 0..<n {
                        let p=buf.advanced(by:PXIeRingPage+i%32*PXIeDoubleSlotBytes)
                        raw.withUnsafeBytes {p.copyMemory(from:$0.baseAddress!.advanced(by:base+i*width),byteCount:width)}
                        if i==0 {
                            let offsets=["seek":4,"limitWord":312,"link":64,"cursor":24,"marker":40,
                                "suffix":width-2,"padding":320+55_000]
                            if let x=offsets[mode] {p.storeBytes(of:p.load(fromByteOffset:x,as:UInt8.self)^1,toByteOffset:x,as:UInt8.self)}
                        } else if mode=="seam" && i==1 {
                            p.storeBytes(of:p.load(fromByteOffset:320,as:UInt8.self)^64,toByteOffset:320,as:UInt8.self)
                        }
                        FixtureRingPublish(header,UInt32(i+1))
                        while PXIeRingCopied(ack)<=i && PXIeRingStopping(ack)==0 && DispatchTime.now()<deadline {usleep(50)}
                        if PXIeRingCopied(ack)<=i {
                            precondition(mode != "ok" && PXIeRingStopping(ack)==1)
                            FixtureRingState(header,UInt32(PXIeRingRejected))
                            return summary
                        }
                        if memory==nil && mode=="ok" && (i==0 || i==n-1) {
                            let pending=d.appendingPathComponent("A.incomplete")
                            let size=try pending.resourceValues(forKeys:[.fileSizeKey]).fileSize
                            precondition(size==0 && !FileManager.default.fileExists(atPath:d.appendingPathComponent("A.pxstream").path))
                        }
                        p.initializeMemory(as:UInt8.self,repeating:255,count:width)
                    }
                    if n<326 {
                        while PXIeRingStopping(ack)==0 && DispatchTime.now()<deadline {usleep(50)}
                        precondition(PXIeRingStopping(ack)==1)
                    }
                    raw.withUnsafeBytes {buf.advanced(by:32).copyMemory(from:$0.baseAddress!.advanced(by:h+32),byteCount:384)}
                    FixtureRingState(header,UInt32(PXIeRingDone))
                    return mode=="result" ? []:summary
                }
                precondition(views.seen==2*n && views.previousEnd==result.report.stats.lastEndUS)
                precondition(views.callbacks==(views.compact ? n:2*n) && views.rate==result.report.hostBytesPerSecond)
                reject {try reader.run({_ in}) {summary}}
                return result
            }
            // Both the complete recording and the two short stops must play
            // after the producer has overwritten every acknowledged slot.
            let ram=StreamMemory()
            let directory=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
            let live=try session("ok",memory:ram)
            let unchanged=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
            precondition(directory==unchanged && !live.url.isFileURL && ram.byteCount==16384+n*62032)
            let saved=root.resolvingSymlinksInPath().appendingPathComponent("memory-\(n)")
            reject {try ram.export(to:saved)}
            reject {try ram.put(Data([1]),"../bad.json")}
            try ram.seal()
            reject {try ram.seal()}
            reject {try ram.put(Data([1]),"before.json")}
            reject {try ram.export(to:saved) {_,_ in throw StreamMemory.invalid}}
            precondition(!FileManager.default.fileExists(atPath:saved.path))
            try ram.export(to:saved)
            reject {try ram.export(to:saved)}
            let disk=try RingFile.open(saved.appendingPathComponent("A.pxstream"))
            precondition(disk.report==live.report && disk.overview==live.overview && disk.budget==live.budget)
            for i in 1...live.pages {
                let screen=try live.page(i),copy=try disk.page(i)
                precondition(screen.columns==copy.columns)
            }
            var kept=0
            try live.visitRetained { chunk in
                let pos=base+kept*width+320
                precondition(chunk==raw[pos..<(pos+PXIeDoubleBlockBytes)])
                kept+=1
            }
            precondition(kept==n)
            let file=try session("ok")
            let r=file.report
            precondition(r.origin=="fixture" && r.layout == .wide && r.frameLimit==326 && r.frames==n)
            precondition(r.stoppedEarly==(n<326) && r.normalInputClock && r.hasPairedColumns)
            precondition(r.groups==n*7680 && r.logicalWindows==2*n && r.stats.matches==n-1)
            precondition(r.stats.retainedBytes==n*61440 && file.pages==(n+15)/16)
            precondition(file.budget.nominalBlockNS==3072000 && file.budget.nominalBytesPerSecond==20_000_000)
            precondition(file.clock.latches==n && file.budget.projections.isEmpty)
            if n==1 {
                // Two preview blocks share one physical completion. They
                // provide no interval for a rate or a write-cursor fit.
                precondition(file.budget.blockInterval==nil && file.budget.payloadBytesPerSecond==nil)
                precondition(file.budget.excessElapsedNS==nil && file.clock.fit==nil)
            } else {precondition(file.budget.blockInterval?.count==n-1)}
            precondition(file.overview.boundaryPages.isEmpty && file.levels.groups==r.groups)
            let reopened=try RingFile.open(file.url)
            precondition(reopened.report==r)
            var group=0
            for page in 1...file.pages {
                let block=try reopened.page(page)
                precondition(block.firstGroup==group && block.columns.count==4)
                for k in 0..<4 {
                    precondition(block.columns[k].count==min(122880,r.groups-group))
                    for (i,word) in block.columns[k].enumerated() {
                        precondition(Int(word)==((group+i)*4+k)%73)
                    }
                }
                group+=block.columns[0].count
            }
            precondition(group==r.groups)
            var reads=0
            try file.visitRetained {part in
                let x=base+reads*width+320
                precondition(part==raw[x..<(x+PXIeDoubleBlockBytes)])
                reads+=1
            }
            precondition(reads==n)
            if n==33 {
                let broken=StreamMemory()
                reject {try session("seam",memory:broken)}
                reject {try broken.seal()}
                var image=live.image!.frames
                image[0][8]^=1
                reject {try RingFile(verify:live.url,image:RingImage(header:live.image!.header,frames:image,front:nil))}
                for mode in ["clock","overflow","narrow","limit","seek","limitWord","link","cursor",
                             "marker","suffix","padding","seam","result"] {
                    reject {try session(mode)}
                }
                let dir=try folder("invalid")
                for (seconds,v) in [(1,267),(2,version),(45,version)] {
                    reject {try RingWriter(folder:dir,card:"A",id:"0x1c8",seconds:seconds,version:v,layout:.wide)}
                }
                let damaged=dir.appendingPathComponent("B.pxstream")
                var bytes=try Data(contentsOf:file.url)
                for x in [7,16384,16384+width,bytes.count-1] {
                    bytes[x]^=3
                    try bytes.write(to:damaged)
                    reject {try RingFile.open(damaged)}
                    bytes[x]^=3
                }
            }
        }
        precondition(StreamMemory.allowance(physical:4<<30,available:10<<20)==0)
        precondition(StreamMemory.allowance(physical:4<<30,available:4<<30)<2<<30)
        print("RAM streams: no capture directory, all pages and windows, explicit save, collision, failure and retry")
        print("Wide D500 host: 360 physical reads, 720 previews, 11,059,200 exact ADC codes, 20 rejections")
    }
}
