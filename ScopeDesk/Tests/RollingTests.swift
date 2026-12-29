import Foundation

@main struct RollingTests {
    static func expectFailure<T>(_ f:() throws -> T) {
        do {_=try f();fatalError("Expected rejection")} catch {}
    }

    static func transport(_ fixture:Data,damage:Int) throws -> RollingMemory {
        let m=try RollingMemory(rate:.mb4,capacityMiB:16)
        let src=UnsafeMutableRawPointer.allocate(byteCount:PXIeRingBytes,alignment:16)
        src.initializeMemory(as:UInt8.self,repeating:0,count:PXIeRingBytes)
        defer {src.deallocate()}
        let h=src.assumingMemoryBound(to:PXIeRingHeader.self)
        let c=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
        c.initialize(to:PXIeRingControl())
        defer {c.deinitialize(count:1);c.deallocate()}
        let v=fixture.withUnsafeBytes {$0.loadUnaligned(as:PXIeRollingInfo.self)}
        let r=RollingReader(test:h,control:c,memory:m,centers:v.centers)
        let receipt=try r.run(durationUS:500_000) {
            let width=8*PXIeRingWords+PXIeBulkWindowBytes
            let offset=MemoryLayout<PXIeRollingInfo>.stride
            let count=(fixture.count-offset-128)/width
            precondition(count==11)
            fixture.withUnsafeBytes { (input:UnsafeRawBufferPointer) in
                (src+PXIeRollingInfoOffset).copyMemory(from:input.baseAddress!,byteCount:offset)
            }
            h.pointee.api=v.api;h.pointee.registry=v.registry
            h.pointee.limit=UInt32(PXIeRollingMaxFrames);h.pointee.divisor=2500
            mockRollingState(h,UInt32(PXIeRingRunning))
            for i in 0..<count {
                let dest=src+PXIeRingPage+i%4*PXIeBulkSlotBytes
                fixture.withUnsafeBytes { (input:UnsafeRawBufferPointer) in
                    dest.copyMemory(from:input.baseAddress!+offset+i*width,byteCount:width)
                }
                if i==2,damage>0 {
                    let at=dest.advanced(by:damage)
                    at.storeBytes(of:at.load(as:UInt8.self)^64,as:UInt8.self)
                }
                mockRollingFrame(h,UInt32(i+1))
                let until=DispatchTime.now().uptimeNanoseconds+500_000_000
                while PXIeRingCopied(c)<i+1 {
                    if DispatchTime.now().uptimeNanoseconds>until || (damage>0 && PXIeRingStopping(c) != 0) {
                        mockRollingState(h,UInt32(PXIeRingRejected))
                        throw RollingMemory.invalid
                    }
                    usleep(100)
                }
            }
            let summary=fixture.suffix(128).withUnsafeBytes {Array($0.bindMemory(to:UInt64.self))}
            withUnsafeMutableBytes(of:&h.pointee.summary) {$0.copyBytes(from:fixture.suffix(128))}
            PXIeRingStop(c)
            mockRollingState(h,UInt32(PXIeRingDone))
            return damage<0 ? Array(summary.reversed()):summary
        }
        try m.seal(receipt)
        precondition(receipt.frames==11 && receipt.rate == .mb4 && receipt.acquiredBytes==11*491520)
        let data=try m.read(m.progress.groups)
        data.withUnsafeBytes { (buf:UnsafeRawBufferPointer) in
            for (i,x) in buf.bindMemory(to:UInt16.self).enumerated() {
                precondition(x==UInt16(i%73)<<6)
            }
        }
        return m
    }

    static func samples() throws {
        let m=try RollingMemory(rate:.mb667,capacityMiB:16)
        var display=RollingDisplay()
        let groups=m.capacity/8
        func code(_ i:Int,_ ch:Int) -> Int16 {
            if ch==0 {return i%127<53 ? -20:40}
            return Int16((i+13)%127-63)
        }
        var bytes=0,frames=0
        func write(_ n:Int) throws {
            var data=Data(count:n)
            data.withUnsafeMutableBytes { (buffer:UnsafeMutableRawBufferPointer) in
                let v=buffer.bindMemory(to:Int16.self)
                for i in 0..<(n/4) {
                    let j=i+bytes/4
                    v[2*i]=code(j,0)<<6; v[2*i+1]=code(j,1)<<6
                }
            }
            frames+=1
            try m.append(data,tail:Data(),at:UInt64(bytes),frames:frames,highWater:1,us:UInt64(frames)) {
                // A poll must skip a writer-owned ring, including implicit
                // refreshes caused by dragging the view in the app.
                precondition(m.detailView(.init(samples:256))==nil)
                return true
            }
            bytes+=n
        }
        let held=RollingDetail(samples:256,edge:.up1,threshold:4)
        precondition(m.detailView(held)==nil)
        try write(1<<17)
        precondition(display.poll(m,hold:false,division:1,detail:held))
        let old=display.trace!.firstSample
        for _ in 0..<2 {try write(m.rate.block)}
        try write(1<<20)
        precondition(display.poll(m,hold:true,division:1,detail:held))
        precondition(display.trace?.firstSample==old && display.overwritten==1024)
        let kept=m.progress.groups
        let invalid:[RollingDetail]=[.init(samples:0),.init(samples:1023),.init(samples:Int.max),
            .init(samples:64,threshold:510),.init(samples:64,threshold:Int.min),
            .init(samples:256,startGroup:.max),.init(samples:64,startGroup:kept.lowerBound-1),
            .init(samples:64,startGroup:kept.upperBound-31),.init(samples:64,edge:.up1,startGroup:kept.lowerBound)]
        for req in invalid {precondition(m.detailView(req)==nil)}
        func check(_ req:RollingDetail) -> RollingMemory.View {
            precondition(display.poll(m,hold:false,division:1,detail:req))
            precondition(!display.poll(m,hold:false,division:1,detail:req))
            let plot=display.trace!
            precondition(plot.detail==req && plot.endSample==plot.firstSample+UInt64(req.samples))
            precondition(plot.columns.count==req.samples && display.overwritten==0)
            for (j,v) in plot.columns.enumerated() {
                let k=Int(plot.firstSample)+j
                precondition(v.lo0==v.hi0 && v.lo1==v.hi1 && v.lo0==code(k,0) && v.lo1==code(k,1))
            }
            return plot
        }
        for n in RollingDetail.sizes {
            for start in [kept.lowerBound,kept.upperBound-UInt64(n/2),UInt64(groups-15)] {
                let v=check(.init(samples:n,startGroup:start))
                precondition(v.firstSample==start*2 && v.crossing==nil)
            }
            for edge in RollingDetail.Edge.allCases {
                let v=check(.init(samples:n,edge:edge,threshold:4))
                if edge == .free {
                    precondition(v.endSample==UInt64(bytes/4) && v.crossing==nil)
                    continue
                }
                // Independent reference scans backward from the last
                // possible post-trigger sample, ignoring pair boundaries.
                let last=bytes/4-n+n/4
                let k=(0..<127).map{last-$0}.first { i in
                    let a=code(i-1,edge.input),b=code(i,edge.input)
                    return edge.rising ? (a<4 && b>=4):(a>4 && b<=4)
                }!
                precondition(v.firstSample==UInt64(k-n/4))
                let a=Double(code(k-1,edge.input)),b=Double(code(k,edge.input))
                precondition(abs(v.crossing!-(Double(n/4-1)+(4-a)/(b-a)))<1e-9)
            }
            let missed=check(.init(samples:n,edge:.up0,threshold:509))
            precondition(missed.endSample==UInt64(bytes/4) && missed.crossing==nil)
            precondition(display.poll(m,hold:false,division:64) && display.trace?.detail==nil)
        }
        let weak=Data(repeating:0,count:RollingDetail.scanLimit*4)
        try m.append(weak,tail:Data(),at:UInt64(bytes),frames:frames+1,highWater:2,us:UInt64(frames+1)) {true}
        precondition(m.detailView(.init(samples:64,edge:.up1))?.crossing==nil)
        print("Live sample view · 4 spans, both slopes and inputs, wrap, held views and free-run checks passed")
    }

    static func sineOverlay()throws {
        let m=try RollingMemory(rate:.mb270,capacityMiB:16,paired:true)
        let other=m.companion!
        var display=RollingDisplay()
        let n=1<<17
        func append(_ memory:RollingMemory,_ firstChannel:Int,_ round:Int)throws {
            var bytes=Data(count:n)
            bytes.withUnsafeMutableBytes { (buffer:UnsafeMutableRawBufferPointer) in
                let v=buffer.bindMemory(to:Int16.self)
                for j in 0..<(n/4) {
                    for ch in 0...1 {
                        let input=firstChannel+ch
                        let f=0.021+0.0321*Double(input)
                        let gain=j.isMultiple(of:2) ? 1.0:1.03
                        let x=202*gain*cos(2*Double.pi*f*Double(j)+0.94)
                        v[2*j+ch]=Int16(x.rounded())<<6
                    }
                }
            }
            try memory.append(bytes,tail:Data(),at:UInt64(round*n),frames:round+1,
                              highWater:1,us:UInt64(round+1)) {true}
        }
        try append(m,0,0);try append(other,2,0)
        let detail=RollingDetail(samples:4096,edge:.up1)
        precondition(display.poll(m,hold:false,division:1,detail:nil))
        precondition(RollingSine(display,channel:0)==nil)
        precondition(display.poll(m,hold:false,division:1,detail:.init(samples:1024)))
        precondition(RollingSine(display,channel:0)==nil)
        precondition(display.poll(m,hold:false,division:1,detail:detail))
        precondition(RollingSine(display,channel:2)==nil && RollingSine(display,channel:-1)==nil)
        let solo=try RollingSine(display,channel:1)!.analyze()
        precondition(display.poll(m,hold:false,division:1,detail:detail,companion:other,triggerOnB:true))
        let held=display.revision,raw=display.trace!.columns.map(\.lo0)
        precondition(display.trace!.triggerOnB && display.trace!.crossing != nil)
        precondition(solo.key != RollingSine(display,channel:1)?.key && RollingSine(display,channel:4)==nil)
        for input in 0...3 {
            let r=try RollingSine(display,channel:input)!.analyze()
            let fit=try r.result.get()
            let hz=m.rate.samplesPerSecond*(0.021+0.0321*Double(input))
            precondition(abs(fit.frequencyHz-hz)<40 && abs(fit.oddOverEven-1.03)<0.001)
            precondition(fit.reductionDB>20)
        }
        try append(m,0,1);try append(other,2,1)
        precondition(display.poll(m,hold:true,division:1,detail:detail,companion:other,triggerOnB:true))
        precondition(display.revision==held && raw==display.trace?.columns.map(\.lo0))
        precondition(display.poll(m,hold:false,division:1,detail:detail,companion:other,triggerOnB:true))
        precondition(display.revision != held)
        precondition(display.poll(nil,hold:false,division:1,detail:nil))
        precondition(display.rate==nil && RollingSine(display,channel:0)==nil)
        print("Rolling sine overlay: independent 02/13 inputs, peer edge, hold, replacement and retention passed")
    }

    static func rollover() throws {
        let m=try RollingMemory(rate:.mb500,capacityMiB:16)
        var all=Data()
        var monitor=RollingDisplay()
        for i in 0..<13 {
            var body=Data(count:1_966_080)
            body.withUnsafeMutableBytes { (buf:UnsafeMutableRawBufferPointer) in
                let words=buf.bindMemory(to:Int16.self)
                for j in 0..<words.count {words[j]=Int16((j+37*i)%1024-512)*64}
            }
            let tail=i%3==2 ? Data(body.prefix(1<<20)):Data()
            let data=body.dropFirst(tail.count)
            try m.append(data,tail:tail,at:UInt64(all.count),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
            all.append(body)
            guard let view=m.view(columns:127) else {fatalError()}
            precondition(monitor.poll(m,hold:i>0,division:1))
            precondition(monitor.progress?.bytes==UInt64(all.count) && monitor.trace?.progress.bytes==UInt64(body.count))
            precondition(monitor.overwritten==UInt64(max(0,min(body.count,all.count-m.capacity))))
            precondition(!monitor.poll(m,hold:true,division:1))
            let keep=view.progress.groups
            precondition(keep.lowerBound==view.firstGroup && keep.upperBound==all.count/8)
            let lo=Int(keep.lowerBound)*8
            let width=keep.count/256
            precondition(view.columns.count==127)
            all.withUnsafeBytes { (buf:UnsafeRawBufferPointer) in
                let v=buf.bindMemory(to:Int16.self)
                for j in 0..<127 {
                    let tile=view.columns[j]
                    let first=(lo+(j*width/127)*2048)/2
                    let end=(lo+((j+1)*width/127)*2048)/2
                    var a=Int16.max,b=Int16.min,c=a,d=b
                    for k in stride(from:first,to:end,by:2) {
                        a=min(v[k],a);b=max(v[k],b);c=min(v[k+1],c);d=max(v[k+1],d)
                    }
                    precondition(tile.lo0==a/64 && tile.hi0==b/64 && tile.lo1==c/64 && tile.hi1==d/64)
                }
            }
            var start=lo
            while start<all.count {
                let stop=min(start+8*91_171,all.count)
                let samples=try m.read(UInt64(start/8)..<UInt64(stop/8))
                precondition(samples==all[start..<stop])
                start=stop
            }
        }
        precondition(monitor.overwritten==1_966_080)
        precondition(monitor.poll(m,hold:false,division:1))
        precondition(monitor.overwritten==0 && monitor.trace?.progress.bytes==UInt64(all.count))
        for ratio in [4,16,64,1] {
            precondition(monitor.poll(m,hold:false,division:ratio))
            precondition(monitor.trace?.firstGroup==UInt64((all.count-m.capacity/ratio)/8))
        }
        expectFailure {try m.read(0..<1)}
        expectFailure {try m.append(Data(count:2048),tail:Data(),at:0,frames:14,highWater:1,us:14) {true}}
        expectFailure {try m.append(Data(count:2048),tail:Data(),at:UInt64(all.count),frames:14,highWater:1,us:14) {false}}
        precondition(m.view(columns:2)==nil)
        precondition(monitor.poll(m,hold:true,division:1) && monitor.trace==nil && monitor.progress==nil)
        print("Held display stayed fixed during eviction, progress advanced, resume and 4 scales passed")
        expectFailure {try m.read(m.progress.groups.suffix(1))}
    }
    static func archiveTests(_ saved:SD200LiveRecording,_ url:URL) throws {
        let current=try SD200LiveRecording.open(url)
        precondition(current.receipt==saved.receipt && current.replay && !saved.replay)
        precondition(current.memory.progress.backlog == saved.receipt.backlog)
        let original=try saved.frame(start:117,count:400)
        let loaded=try current.frame(start:117,count:400)
        precondition(original.values==loaded.values && original.intervalS==loaded.intervalS)
        let index=url.appendingPathComponent("index.json"),path=url.appendingPathComponent("A.npy")
        let json=try Data(contentsOf:index)
        let dictionary=try JSONSerialization.jsonObject(with:json) as! [String:Any]
        for key in ["dtype","verifiedVoltage","shape","channels","format","file","arraySHA256"] {
            var data=dictionary
            data[key]="unexpected"
            try JSONSerialization.data(withJSONObject:data,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
                .write(to:index)
            expectFailure {try SD200LiveRecording.open(url)}
        }
        for key in ["frames","centers","capacityBytes","startCursor","elapsedUS","finalCursor","firstGroup",
                    "acquiredBytes","retainedBytes","round","previousStop","maximumMasterUS","laps","restored"] {
            var data=dictionary
            var receipt=data["receipt"] as! [String:Any]
            receipt[key]=Int.max
            data["receipt"]=receipt
            try JSONSerialization.data(withJSONObject:data,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
                .write(to:index)
            expectFailure {try SD200LiveRecording.open(url)}
        }
        for bad in [nil, ["latestBytes":64,"peakBytes":0], ["latestBytes":0,"peakBytes":1<<28],
                    ["latestBytes":0,"peakBytes":33]] {
            var data=dictionary
            var receipt=data["receipt"] as! [String:Any]
            receipt["backlog"]=bad
            data["receipt"]=receipt
            try JSONSerialization.data(withJSONObject:data,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes])
                .write(to:index)
            expectFailure {try SD200LiveRecording.open(url)}
        }
        try json.write(to:index)
        let raw=try Data(contentsOf:path)
        for offset in [0,64,128,raw.count-1] {
            var bad=raw
            bad[offset]^=1
            try bad.write(to:path)
            expectFailure {try SD200LiveRecording.open(url)}
        }
        try raw.dropLast().write(to:path)
        expectFailure {try SD200LiveRecording.open(url)}
        try raw.write(to:path)
        let linked=url.deletingLastPathComponent().appendingPathComponent("linked.pxlive")
        try FileManager.default.createSymbolicLink(at:linked,withDestinationURL:url)
        expectFailure {try SD200LiveRecording.open(linked)}
        try FileManager.default.removeItem(at:linked)
        _=try SD200LiveRecording.open(url)

        let rate=RollingRate.mb667
        let bytes=3*rate.block
        let limit=16<<20
        let skip=bytes-limit
        let r=RollingReceipt(card:"B",registryID:"0xcafeb",version:294,round:2,rate:rate,capacityBytes:limit,
            retainedBytes:limit,acquiredBytes:UInt64(bytes),firstGroup:UInt64(skip/8),droppedFromHistory:UInt64(skip),
            frames:3,laps:0,peakOutstanding:2,maximumMasterUS:350,startCursor:128,previousStop:491520+50048,
            finalCursor:UInt64(bytes+8192),stopCursor:UInt64(bytes+16384),elapsedUS:40000,elapsedHostUS:40200,
            nominalBytesPerSecond:rate.bytesPerSecond,measuredBytesPerSecond:Double(bytes)*25,
            sampleIntervalNS:6,centers:[32000,33000],restored:true)
        let ram=try RollingMemory.restore(r) { write in
            for i in 0..<8 {
                var part=Data(count:2<<20)
                part.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                    let values=raw.bindMemory(to:Int16.self)
                    for k in values.indices {values[k]=Int16((k+30*i)%1024-512)*64}
                }
                try write(part)
            }
        }
        // A resize after the first wrap cannot bring discarded samples back.
        // Stop before the enlarged window fills and replay only the valid tail.
        var grownJSON=try JSONSerialization.jsonObject(with:JSONEncoder().encode(r)) as! [String:Any]
        grownJSON["capacityBytes"]=32<<20
        grownJSON["resizeFloor"]=skip
        let grown=try JSONDecoder().decode(RollingReceipt.self,from:JSONSerialization.data(withJSONObject:grownJSON))
        let restored=try RollingMemory.restore(grown) { write in
            for i in 0..<16 {
                let first=r.firstGroup+UInt64(i<<17)
                try write(ram.read(first..<(first+131072)))
            }
        }
        precondition(restored.capacity==32<<20 && restored.progress.groups==ram.progress.groups)
        precondition(restored.view(columns:512)?.firstSample==UInt64(skip/4))
        let forB=url.deletingLastPathComponent().appendingPathComponent("replay-B.pxlive")
        let scales=[CenteredLevels.Scale(input:0,columns:[0,2],offsetDAC:32000,mvPerCode:.init(0.98),zeroMV:0.1),
                    CenteredLevels.Scale(input:1,columns:[1,3],offsetDAC:33000,mvPerCode:.init(0.97),zeroMV:0.2)]
        let levels=SD200LiveRecording.Levels(scales:scales,tableSHA256:String(repeating:"a",count:64))
        let example=SD200LiveRecording(replay:ram,receipt:r,scale:levels)
        _=try example.export(forB)
        let result=try SD200LiveRecording.open(forB)
        let view=result.memory.view(columns:1024)
        precondition(result.receipt==r && view?.firstGroup==UInt64(skip/8))
        precondition(view?.displayScales(card:"B")==scales && view?.displayScales(card:"A")==nil)
        precondition(result.memory.detailView(.init(samples:256))?.displayScales(card:"B")==scales)
        let stale=RollingMemory.Preview(card:"B",registryID:r.registryID,version:r.version,round:r.round-1,scales:scales)
        precondition(!stale.matches(r) && view?.preview?.matches(r)==true)
        for i in stride(from:0,to:result.groups,by:183313) {
            let a=try example.frame(start:i,count:184000,estimate:true)
            let b=try result.frame(start:i,count:184000,estimate:true)
            precondition(a.values==b.values && a.first==b.first)
        }
        print("Live replay · A and wrapped B histories, estimated voltage, 27 corrupt imports and links checked")
    }

    static func main() throws {
        if CommandLine.arguments==[CommandLine.arguments[0],"--capacity"] {
            try capacities()
            return
        }
        let paired:[String:RollingRate]=["--paired":.mb200,"--paired250":.mb250,"--paired263":.mb263,
                                          "--paired270":.mb270,"--paired278":.mb278]
        if CommandLine.arguments.count==3,let rate=paired[CommandLine.arguments[1]] {
            try pairedMatrix(URL(fileURLWithPath:CommandLine.arguments[2]),rate:rate)
            return
        }
        if CommandLine.arguments.count==3,CommandLine.arguments[1]=="--independent" {
            try independentReceivers(URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        if CommandLine.arguments.count==3,CommandLine.arguments[1]=="--transport" {
            try transportMatrix(CommandLine.arguments[2])
            return
        }
        let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        for rate in RollingRate.allCases {
            precondition(rate.block>0 && rate.period>0 && abs(rate.bytesPerSecond/1e6-Double(rate.rawValue))<0.5)
        }
        try rollover()
        try samples()
        try sineOverlay()
        for d in [8,24,64,192,320,-1] {expectFailure {try transport(data,damage:d)}}
        let memory=try transport(data,damage:0)
        precondition(memory.receipt?.restored==true)
        let saved=try SD200LiveRecording(memory:memory,scale:nil)
        let frame=try saved.frame(start:117,count:400)
        precondition(frame.count==800 && abs(frame.intervalS!-1.0e-6)<1.0e-16 && frame.first==234)
        for (i,name) in frame.channels.enumerated() {
            for j in 0..<800 {
                precondition(frame.values[name]![j]==Double((117*4+2*j+i)%73))
            }
        }
        if CommandLine.arguments.count>=3 {
            let dest=URL(fileURLWithPath:CommandLine.arguments[2])
            let manifest=try saved.export(dest)
            precondition(manifest.receipt==saved.receipt && manifest.shape==[saved.groups*2,2])
            expectFailure {try saved.export(dest)}
            try archiveTests(saved,dest)
            let bytes=try Data(contentsOf:dest.appendingPathComponent("A.npy"))
            precondition(bytes.count==128+saved.groups*8)
            bytes.dropFirst(128).withUnsafeBytes { (buf:UnsafeRawBufferPointer) in
                for (i,x) in buf.bindMemory(to:Int16.self).enumerated() {
                    precondition(x==Int16(i%73))
                }
            }
        }
        print("Live receipt, damage rejection, absolute reads, wrap, tiles, eviction, NPY and page decoding passed")
    }
}
