import Foundation

/// Capture from a four-slot shared mapping, trash each slot after ACK, and
/// check every logical preview block and every replayed ADC code. Feed the
/// fixture via stdin so the throughput test does not involve a recording disk.
extension FrontRingTests {
    private static func blocks(_ n:Int,_ rate:BulkRate) -> Int {
        guard rate.turns else {return n}
        var completed=0,physical=0
        let width=rate.eight ? 7864320:rate.large ? 1966080:491520
        while physical<n {
            let whereInSlot=completed*width%268435456
            physical+=whereInSlot+width+256>268435456 ? 4:1
            completed+=1
        }
        precondition(physical==n)
        return completed
    }
    private final class BulkViews: @unchecked Sendable {
        var seen=0,end=0,progress=0,latest=Data(),callbacks=0
        var hostRate:Int?
        func accept(_ u:ScopeUpdate,stop:StreamStop,frames:Int,rate:BulkRate,compact:Bool) {
            callbacks+=1
            let units=rate.eight ? 256:rate.large ? 64:16
            if compact {seen+=units-1}
            if seen<units {precondition(u.hostBytesPerSecond==nil)}
            hostRate=u.hostBytesPerSecond
            precondition(u.card=="A" && u.index==seen && u.target==blocks(rate.count,rate)*units)
            precondition(u.previewClock?.method==rate.selector && u.previewClock?.limit==rate.count)
            precondition(u.divisor==rate.divisor && u.data.count==PXIeStreamWindowBytes)
            if compact || seen%units==0 {precondition(u.atUS>end && u.progress>progress)}
            else {precondition(u.atUS==end && u.progress==progress)}
            end=u.atUS
            progress=u.progress
            u.data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                precondition(raw.loadUnaligned(as:UInt16.self)==UInt16((seen*15360)%73)<<6)
                precondition(raw.loadUnaligned(fromByteOffset:PXIeStreamWindowBytes-2,as:UInt16.self)==UInt16((seen*15360+15487)%73)<<6)
            }
            latest=u.data
            seen+=1
            if frames<rate.count && seen==units*blocks(frames,rate) {stop.request()}
        }
    }
    private static func fixtureFront(_ meta:[UInt64]) -> RingFront {
        let names=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                   "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
        var fields=Dictionary(uniqueKeysWithValues:zip(names.map{"RingFront"+$0},meta.prefix(13).map{Int($0)}+[1,5,0,1]))
        if meta[13] != 0 {fields["RingFrontTermination"]=Int(meta[13])}
        return RingFront(binding:456,tableSHA256:String(repeating:"c",count:64),fields:fields)
    }

    /// Viewer-side work is independent of the four mutable slots. Block
    /// it deliberately in the slow case until the entire fixture closes.
    private final class EarlyViewer:@unchecked Sendable {
        private let pipe=Pipe(),done=DispatchSemaphore(value:0),gate=DispatchSemaphore(value:0)
        private let output:RingForwarder
        private let copy:StreamMemory
        private let lock=NSLock()
        private var count=0
        private var result=Data()
        private let slow:Bool

        init(_ memory:StreamMemory,layout:RingLayout,version:Int,slow:Bool) throws {
            self.slow=slow
            copy=StreamMemory(id:memory.id)
            let sender=pipe.fileHandleForWriting
            precondition(fcntl(sender.fileDescriptor,F_SETNOSIGPIPE,1) != -1)
            output=RingForwarder(sender){preconditionFailure("viewer pipe failure")}
            try memory.forward(to:output)
            let inbox=try RingInbox(id:memory.id,part:.a,identities:["A":"0x1c8"],seconds:layout.bulk!.seconds,version:version,layout:layout)
            DispatchQueue.global(qos:.userInitiated).async { [self] in
                defer {done.signal()}
                if slow {gate.wait()}
                let reader=pipe.fileHandleForReading
                func read(_ n:Int) throws -> Data {try StreamMemory.exactRead(reader,count:n)}
                while true {
                    let prefix=try! read(8).withUnsafeBytes {UInt64(littleEndian:$0.loadUnaligned(as:UInt64.self))}
                    if prefix==0 {break}
                    let previous=inbox.windows
                    try! inbox.accept(prefix,read:read)
                    let n=lock.withLock {count+=1;return count}
                    let expected=layout.logicalPrefix(n,circular:true)
                    precondition(inbox.windows==(expected==0 ? previous:expected))
                }
                try! inbox.closeFrames()
                var received=inbox.received-1
                result=try! copy.receive(.a,reply:true,staged:inbox,progress:{n,total in
                    precondition(n>received && n<=total)
                    received=n
                },read:read)
                try! StreamMemory.checkEOF(reader)
                try! reader.close()
                try! copy.seal()
                precondition(received==copy.byteCount+result.count)
            }
        }

        func finish(_ memory:StreamMemory,report:RingReport,stopped:UInt64) throws {
            let start=DispatchTime.now().uptimeNanoseconds
            let early=lock.withLock {count}
            if slow {precondition(early==0);gate.signal()}
            let sent=try output.finish()
            precondition(sent==["A":report.frames])
            let sender=pipe.fileHandleForWriting
            try sender.write(contentsOf:Data(repeating:0,count:8))
            let response=try JSONEncoder().encode(report)
            try memory.send(.a,result:response,forwarded:sent) {try sender.write(contentsOf:$0)}
            try sender.close()
            precondition(done.wait(timeout:.now() + .seconds(12)) == .success)
            let ready=DispatchTime.now().uptimeNanoseconds
            let tail=ready-start
            precondition(result==response && copy.byteCount==memory.byteCount && copy.wave("A")?.report==report)
            let item=copy.wave("A")!,source=memory.wave("A")!
            precondition(item.image?.frames==source.image?.frames)
            for p in [1]+item.overview.boundaryPages+[item.pages] {
                let stored=try item.page(p),original=try source.page(p)
                precondition(stored.columns==original.columns)
            }
            print("Early RAM relay",early,"of",report.frames,"at host close, tail",tail/1000,"us",slow ? "delayed":"normal")
            print("STOP to verified viewer",(ready-stopped)/1000,"us")
        }
    }

    /// Exercise the production four-slot reader without holding a second
    /// archive as the test source. The C++ bus feeds one slot at a time.
    static func liveTurnMemory(_ root:URL,large:Bool=false,eight:Bool=false,forward:Bool=false,slow:Bool=false,
                               replay:Bool=true,fast:Bool=false) throws {
        func peakRSS() -> Int {
            var usage=rusage()
            precondition(getrusage(RUSAGE_SELF,&usage)==0)
            return Int(usage.ru_maxrss)
        }
        let baseline=peakRSS()
        let input=FileHandle.standardInput.fileDescriptor
        func fill(_ dst:UnsafeMutableRawPointer,_ size:Int) throws {
            var offset=0
            while offset<size {
                let got=Darwin.read(input,dst.advanced(by:offset),size-offset)
                if got<0 && errno==EINTR {continue}
                guard got>0 else {throw StreamMemory.invalid}
                offset+=got
            }
        }
        let before=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
        let memory=StreamMemory(),rate=fast ? BulkRate.eight667:eight ? .eight500:large ? .large500:.turn200,layout=RingLayout(bulk:rate)
        let version=Int(PXIeStampAPI)-0x51600000+5
        let viewer=forward ? try EarlyViewer(memory,layout:layout,version:version,slow:slow):nil
        let writer=try RingWriter(folder:memory.folder,card:"A",id:"0x1c8",seconds:rate.seconds,
                                  version:version,layout:layout,memory:memory)
        let buf=UnsafeMutableRawPointer.allocate(byteCount:layout.storage,alignment:16)
        defer {buf.deallocate()}
        buf.initializeMemory(as:UInt8.self,repeating:0,count:layout.storage)
        let h=buf.assumingMemoryBound(to:PXIeRingHeader.self)
        let c=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
        c.initialize(to:PXIeRingControl())
        defer {c.deinitialize(count:1);c.deallocate()}
        let stop=StreamStop(),views=BulkViews()
        let reader=RingReader(testing:h,control:c,writer:writer,stop:stop,registry:456,lastPreviewOnly:true)
        let clock=buf.advanced(by:PXIeRingLiveClockOffset)
        try fill(clock,56)
        let footer=UnsafeMutableRawPointer.allocate(byteCount:592,alignment:8)
        defer {footer.deallocate()}
        func words(_ start:Int,_ count:Int) -> [UInt64] {
            (0..<count).map {footer.load(fromByteOffset:start+$0*8,as:UInt64.self)}
        }
        // Serial, pessimistic producer. Timing starts before each stdin
        // read and distinguishes the synthetic source from real slot ACK.
        var fillNS=[UInt64](),ackNS=[UInt64](),lateNS=[UInt64]()
        fillNS.reserveCapacity(rate.count)
        ackNS.reserveCapacity(rate.count)
        lateNS.reserveCapacity(rate.count)
        var stopped:UInt64=0
        let start=DispatchTime.now().uptimeNanoseconds
        let wave=try reader.run({views.accept($0,stop:stop,frames:rate.count,rate:rate,compact:true)},
                                front:{fixtureFront(words(424,14))}) {
            h.pointee.api=UInt64(PXIeStampAPI)
            h.pointee.registry=456
            h.pointee.limit=UInt32(rate.count)
            h.pointee.divisor=UInt32(rate.divisor)
            FixtureRingState(h,UInt32(PXIeRingRunning))
            for i in 0..<rate.count {
                let slot=buf.advanced(by:PXIeRingPage+i%4*(layout.storage-PXIeRingPage)/4)
                let startRead=DispatchTime.now().uptimeNanoseconds
                try fill(slot,layout.incoming)
                let ready=(UInt64(PXIeSweepAt(UInt32(i),layout.largeFlag).pace)+UInt64(layout.block))/8
                let now=DispatchTime.now().uptimeNanoseconds
                let due=start+ready*UInt64(rate.periodNS)
                fillNS.append(now-startRead)
                if due>now {usleep(useconds_t((due-now)/1000))}
                let published=DispatchTime.now().uptimeNanoseconds
                lateNS.append(published>due ? published-due:0)
                FixtureRingPublish(h,UInt32(i+1))
                let end=DispatchTime.now() + .seconds(2)
                while PXIeRingCopied(c)<=i && PXIeRingStopping(c)==0 && DispatchTime.now()<end {usleep(20)}
                guard PXIeRingCopied(c)==i+1 else {throw StreamMemory.invalid}
                ackNS.append(DispatchTime.now().uptimeNanoseconds-published)
                slot.initializeMemory(as:UInt8.self,repeating:0,count:layout.incoming)
            }
            try fill(footer,592)
            guard memcmp(clock,footer.advanced(by:536),56)==0 else {throw StreamMemory.invalid}
            buf.advanced(by:32).copyMemory(from:footer.advanced(by:32),byteCount:384)
            stopped=DispatchTime.now().uptimeNanoseconds
            FixtureRingState(h,UInt32(PXIeRingDone))
            return words(32,16)
        }
        try memory.seal()
        let captured=peakRSS()
        let report=wave.report
        precondition(report.stats.retainedBytes==(fast ? 668467200:eight ? 2005401600:large ? 2001469440:800194560))
        precondition(report.slotRollovers==(!fast && large ? 7:2) && report.frames==(fast ? 91:eight ? 276:large ? 1039:1634))
        precondition(views.seen==(fast ? 21760:eight ? 65280:large ? 65152:26048) && views.callbacks==(fast ? 85:eight ? 255:large ? 1018:1628))
        precondition(wave.matchesLastPreview(views.latest))
        if let viewer {
            try viewer.finish(memory,report:report,stopped:stopped)
        } else if large && replay {
            // The pipe replay creates a second independent store. Keep it
            // out of the integrated host's peak-memory measurement.
            try checkPipeLimits(layout)
            for reply in [true,false] {
                try autoreleasepool {try pipeReplay(memory,report:report,reply:reply,stopped:stopped)}
            }
        }
        if !forward {
            // Hash of the uninterrupted ascending 0...72 ADC word sequence,
            // including every split at two or seven onboard rollovers.
            let expected=fast ? "c4890c9de2ffb7f9bb534ddf90051077bd9f5e3f032804be6ff5e029d8402c7d":
                eight ? "6a34cb854f2974e5434348049a276462e83e6bcc8d8060480431df6f6fab1b6d":
                large ? "2ddd540fbd24ca91cdd2ee4b04f7760aca7d90c7d35dbda0ac62be0e6ce635bf":
                "8b96014381aa2f400402af8877cf78f4f4fda8c69d72e0b3eded4c8554888c21"
            let scan=try StreamProbe.measure(wave)
            precondition(scan.groups==report.groups && scan.retainedSHA256==expected && scan.candidateLanes.isEmpty)
            print("Verified contiguous RAM response",scan.groups,"groups across",report.slotRollovers,"turns")
        }
        let after=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
        precondition(before==after && !wave.url.isFileURL && memory.byteCount==(fast ? 715723376:eight ? 2170732096:large ? 2043388592:804127392))
        func describe(_ ns:[UInt64])->[UInt64] {
            let ordered=ns.sorted().map {$0/1000}
            return [ordered[ns.count/2],ordered[ns.count*95/100],ordered.last!,ns.reduce(0,+)/1000]
        }
        print("Peak RSS bytes [startup, sealed, checked] ",[baseline,captured,peakRSS()],
              "growth to seal",captured-baseline)
        print("Fixture us [p50,p95,max,sum] read",describe(fillNS),"ack",describe(ackNS),"lag",describe(lateNS))
        print("Live RAM fixture",report.frames,"reads",memory.byteCount,"bytes",report.hostBytesPerSecond ?? 0,
              "bytes/s, no input archive, no file, budget",RingWriter.requiredMemory(seconds:rate.seconds,both:false,layout:layout))
    }

    // Larger frames have one exact length. An invalid count must be
    // rejected before even one byte of the next envelope is consumed.
    private static func checkPipeLimits(_ layout:RingLayout) throws {
        precondition(layout.frame==(layout.eight ? 7864912:1966672))
        let pipe=Pipe(),reader=pipe.fileHandleForReading
        try pipe.fileHandleForWriting.write(contentsOf:Data([0xa7]))
        try pipe.fileHandleForWriting.close()
        for n in [0,-1,1048577,layout.frame-1,layout.frame+1,Int.max] {
            do {
                _=try StreamMemory.exactRead(reader,count:n)
                preconditionFailure("Invalid pipe read")
            } catch {}
        }
        let marker=try StreamMemory.exactRead(reader,count:1)
        precondition(marker==Data([0xa7]))
        try StreamMemory.checkEOF(reader)
        try reader.close()
    }

    private static func pipeReplay(_ memory:StreamMemory,report:RingReport,reply:Bool,stopped:UInt64?=nil) throws {
        let begin=DispatchTime.now().uptimeNanoseconds
        let pipe=Pipe(),sender=pipe.fileHandleForWriting,reader=pipe.fileHandleForReading
        precondition(fcntl(sender.fileDescriptor,F_SETNOSIGPIPE,1) != -1)
        let done=DispatchSemaphore(value:0)
        let response=reply ? try JSONEncoder().encode(report):nil
        let expected=memory.byteCount+(response?.count ?? 0)
        DispatchQueue.global(qos:.userInitiated).async {
            defer {done.signal()}
            var sent = -1
            try! memory.send(.a,result:response,progress:{ n,total in
                precondition(total==expected && n>sent && n<=total && (sent >= 0 || n==0))
                sent=n
            }) {try sender.write(contentsOf:$0)}
            precondition(sent==expected)
            try! sender.close()
        }
        let copy=StreamMemory(id:memory.id)
        var received = -1
        let bytes=try copy.receive(.a,reply:reply,progress:{ n,total in
            precondition(total==expected && n>received && n<=total && (received >= 0 || n==0))
            received=n
        }) {try StreamMemory.exactRead(reader,count:$0)}
        precondition(received==expected)
        try StreamMemory.checkEOF(reader)
        try reader.close()
        try copy.seal()
        precondition(done.wait(timeout:.now() + .seconds(4)) == .success)
        if reply,let stopped {print("STOP to verified viewer",(DispatchTime.now().uptimeNanoseconds-stopped)/1000,"us")}
        precondition(bytes==(response ?? Data()) && copy.byteCount==memory.byteCount && copy.wave("A")?.report==report)
        let item=copy.wave("A")!,source=memory.wave("A")!
        precondition(item.image?.frames==source.image?.frames)
        for p in [3]+item.overview.boundaryPages+[item.pages] {
            let stored=try item.page(p),original=try source.page(p)
            precondition(stored.columns==original.columns)
        }
        let elapsed=DispatchTime.now().uptimeNanoseconds-begin
        print("Anonymous pipe",reply ? "host to viewer":"viewer to host",memory.byteCount,"bytes, measured",received,"body bytes, verified in",elapsed/1000000,"ms")
    }

    private static func exchange(_ memory:StreamMemory,report:RingReport) throws {
        try pipeReplay(memory,report:report,reply:true)
        var wire=Data()
        try memory.send(.a) {wire.append($0)}
        // Cancel after two fully checked frames. Neither an in-flight
        // review nor a valid prefix may publish a partial waveform.
        let cancelled=StreamMemory(id:memory.id)
        var position=0
        do {
            _=try SD200ReadStage.$observer.withValue({ stage in
                if stage == .frames("A",2,report.frames) {throw CancellationError()}
            }) {
                try cancelled.receive(.a,reply:false) { n in
                    defer {position+=n}
                    return wire.subdata(in:position..<(position+n))
                }
            }
            preconditionFailure("Cancelled import published a wave")
        } catch is CancellationError {
            precondition(cancelled.wave("A")==nil && !cancelled.ready)
            precondition(wire.count-position==(report.frames-2)*report.layout.frame)
        }
        func invalid(_ blob:Data,into target:StreamMemory,as part:StreamMemory.Part = .a) {
            var offset=0
            do {
                _=try target.receive(part,reply:false) { n in
                    guard offset+n<=blob.count else {throw StreamMemory.invalid}
                    defer {offset+=n}
                    return blob.subdata(in:offset..<(offset+n))
                }
                fatalError("bad memory transfer")
            } catch {if target !== memory {precondition(target.wave("A")==nil && !target.ready)}}
        }
        precondition(wire.prefix(8)==Data("SD200W01".utf8))
        invalid(Data("SD200M01".utf8)+wire.dropFirst(8),into:StreamMemory(id:memory.id))
        invalid(wire,into:StreamMemory())
        invalid(wire,into:StreamMemory(id:memory.id),as:.pair)
        invalid(wire,into:memory)
        for count in [0,7,15,18,wire.count-1] {invalid(Data(wire.prefix(count)),into:StreamMemory(id:memory.id))}
        for i in [0,8,10,13,16,25,wire.count-20] {
            var bad=wire
            bad[i]^=1
            invalid(bad,into:StreamMemory(id:memory.id))
        }
        precondition(memory.ready && memory.wave("A")?.report==report)
        print("RAM exchange: anonymous pipe, complete image, identity, role, truncation and 7 corruptions")
    }
    /// Independent scalar reference, including the negative rail, DC,
    /// pooled pairs, unaligned slices and a non-data overlap.
    private static func checkMoments() {
        func match(_ lane:RingCodeLevels.Lane,_ values:[Int]) {
            let sum=values.reduce(0,+)
            let squares=values.reduce(0){$0+$1*$1}
            let n=Double(values.count),mean=Double(sum)/n
            let variance=values.reduce(0.0){a,x in let d=Double(x)-mean;return a+d*d}/n
            precondition(lane.sum==sum && lane.sumOfSquares==squares)
            precondition(lane.atMinRail==values.filter{$0 == -512}.count)
            precondition(lane.atMaxRail==values.filter{$0 == 511}.count)
            precondition(lane.minCode==values.min() && lane.maxCode==values.max())
            precondition(lane.mean==mean && abs(lane.acRMS-sqrt(variance))<1e-8)
            precondition(abs(lane.rms-sqrt(Double(squares)/n))<1e-10)
        }
        let n=PXIeStreamBlockBytes/8
        for offset in 0..<16 {
            var raw=Data(repeating:255,count:offset+PXIeStreamWindowBytes)
            var columns=Array(repeating:[Int](),count:4)
            raw.withUnsafeMutableBytes { (p:UnsafeMutableRawBufferPointer) in
                for j in 0..<n {
                    let values=[-512,511-(j==n-1 ? offset%2:0),(j*613+offset)%1024-512,(j*j+offset*7)%1024-512]
                    for c in 0...3 {
                        let value=values[(c+offset)%4]
                        columns[c].append(value)
                        p.storeBytes(of:Int16(value*64).littleEndian,toByteOffset:offset+8*j+2*c,as:Int16.self)
                    }
                }
            }
            guard let levels=RingCodeLevels.previewColumns(raw[offset...]) else {preconditionFailure()}
            for i in 0...3 {match(levels.lanes[i],columns[i])}
            for i in 0...1 {match(levels.inputs[i],columns[i]+columns[i+2])}
            for i in 0...3 {
                var invalid=raw
                invalid[offset+(n-1)*8+2*i]|=1
                precondition(RingCodeLevels.previewColumns(invalid[offset...])==nil)
            }
        }
        print("Stream statistics matched 96 scalar traces with both rails, RMS, pooled columns and 64 alignment errors")
    }
    private static func payloadChecks() throws {
        checkMoments()
        for size in [PXIeStreamWindowBytes,PXIeDoubleWindowBytes,PXIeBulkWindowBytes] {
            // A slice deliberately starts at an unaligned, non-zero offset.
            func compare(_ words:[UInt16],expected:Bool) throws {
                var raw=Data([0x7f])
                words.withUnsafeBytes {raw.append(contentsOf:$0)}
                let slice=raw[1...]
                let accepted=try DMAWave.normalRingCodes(slice)
                let normal=DMAWave.properties(words)
                let complete=normal.aligned && normal.distinct>=2 && DMAWave.pattern(words)==nil
                precondition(accepted==expected && accepted==complete)
            }
            var codes=[UInt16](repeating:0,count:size/2)
            try compare(codes,expected:false)
            codes[codes.count-1]=64
            try compare(codes,expected:true)
            codes[1]=128
            try compare(codes,expected:true)
            for i in [0,1,2,3,codes.count/2,codes.count-1] {
                for k in 0..<6 {
                    codes[i]^=1<<k
                    try compare(codes,expected:false)
                    codes[i]^=1<<k
                }
            }
            for j in stride(from:0,to:size,by:8) {
                precondition(DMAWave.canary(at:j)&0x003f003f003f003f != 0)
            }
            for i in [0,512] {
                for j in codes.indices {codes[j]=UInt16(((j/4%11==j%4 ? 341:1023)^i)<<6)}
                try compare(codes,expected:false)
                codes[codes.count-1] ^= 64
                try compare(codes,expected:true)
            }
        }
    }
    static func bulkWindow(_ root:URL,queued:Bool=false,turns:Bool=false,saveTurn:Bool=false,large:Bool=false,eight:Bool=false,d15:Bool=false) throws {
        try payloadChecks()
        for limit in [PXIeFlowLimit,PXIeLongFlowLimit,16] {
            for units in [0,1,2,3,16,Int.max] {
                var joiner=RingPreviewJoiner(limit:limit)
                do {try joiner.skipToLast(1,units:units);preconditionFailure()} catch {}
                do {
                    try joiner.skipToLast(0,units:units)
                    precondition(limit==16 && [2,16].contains(units))
                    do {try joiner.skipToLast(0,units:units);preconditionFailure()} catch {}
                } catch {precondition(limit != 16 || ![2,16].contains(units))}
            }
        }
        let version=Int(PXIeStampAPI)-0x51600000+5
        let stdin=FileHandle.standardInput
        let width=eight ? 7864576+320:large ? 1966336+320:MemoryLayout<PXIeBulkFrame>.size
        precondition(eight ? (version>=287 && turns && large):large ? (version>=285 && turns):width==492096 && version>=281)
        let before=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
        let sustained:[BulkRate]=[.turn80,.turn100,.turn125,.turn200,.turn200,.mb80,.turn80]
        let fast:[BulkRate]=[.large250,.large333,.large400,.large500,.large500]
        let wide:[BulkRate]=[.eight200,.eight400,.eight500,.eight500]
        let modes=d15 ? [.eight667,.eight667]:eight ? wide:large ? fast:turns ? sustained:BulkRate.short+(queued ? [.mb200]:[.mb80,.mb200])
        for (j,rate) in modes.enumerated() {
          try autoreleasepool {
            let n=d15 ? [91,38][j]:eight ? [108,219,276,38][j]:large ? [518,691,829,1039,140][j]:turns ? [655,817,1021,1634,1099,1,550][j]:[163,204,255,407,queued ? 4:1,5][j],layout=RingLayout(bulk:rate)
            precondition(BulkRate(token:rate.token)==rate && layout.window==(eight ? 7864576:large ? 1966336:491776) && layout.slots==4)
            let h=n*width
            var bytes=Data(count:h+592)
            try bytes.withUnsafeMutableBytes { (p:UnsafeMutableRawBufferPointer) in
                var off=0
                while off<p.count {
                    // Darwin rejects a single read over INT_MAX. A full 8 MiB sweep fixture crosses 2 GiB.
                    let k=Darwin.read(stdin.fileDescriptor,p.baseAddress!.advanced(by:off),min(p.count-off,1024*1024))
                    if k<0 && errno==EINTR {continue}
                    guard k>0 else {throw StreamMemory.invalid}
                    off+=k
                }
            }
            let raw=bytes
            bytes=Data()
            func words(_ at:Int,_ n:Int=16)->[UInt64] {
                raw.withUnsafeBytes {p in (0..<n).map{p.loadUnaligned(fromByteOffset:at+8*$0,as:UInt64.self)}}
            }
            let meta=words(h+424,14)
            let front=fixtureFront(meta)
            let summary=words(h+32)
            for compact in [false,true] {
              try autoreleasepool {
                try checkRun(rate:rate,layout:layout,n:n,j:turns ? [0,1,2,3,4,0,1][j]:j,version:version,raw:raw,width:width,h:h,
                             front:front,summary:summary,root:root,before:before,compact:compact,queued:turns ? j<(d15 ? 1:eight ? 3:4):queued,saveTurn:saveTurn)
              }
            }
          }
        }
        let after=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
        let extra=saveTurn ? [d15 ? "saved-fast":eight ? "saved-eight":large ? "saved-large":"saved-turn"]:queued || turns ? []:["saved-bulk"]
        precondition((before+extra).sorted()==after)
        let trailing=try stdin.read(upToCount:1)
        precondition(trailing?.isEmpty != false)
    }

    private static func checkRun(rate:BulkRate,layout:RingLayout,n:Int,j:Int,version:Int,raw:Data,width:Int,h:Int,
                                 front:RingFront,summary:[UInt64],root:URL,before:[String],compact:Bool,queued:Bool,saveTurn:Bool) throws {
        precondition(front.valid(version:version) && front.presetKey==1000)
        let memory=StreamMemory()
        let buf=UnsafeMutableRawPointer.allocate(byteCount:layout.storage,alignment:16)
        defer {buf.deallocate()}
        buf.initializeMemory(as:UInt8.self,repeating:0,count:layout.storage)
        let header=buf.assumingMemoryBound(to:PXIeRingHeader.self)
        let ack=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
        ack.initialize(to:PXIeRingControl())
        defer {ack.deinitialize(count:1);ack.deallocate()}
        let writer=try RingWriter(folder:memory.folder,card:"A",id:"0x1c8",seconds:rate.seconds,version:version,layout:layout,memory:memory)
        let stop=StreamStop(),views=BulkViews()
        let reader=RingReader(testing:header,control:ack,writer:writer,stop:stop,registry:456,lastPreviewOnly:compact)
        let start=DispatchTime.now().uptimeNanoseconds
        var copied=start
        var drainUS=[UInt64]()
        let paced=queued && compact
        let file=try reader.run({views.accept($0,stop:stop,frames:n,rate:rate,compact:compact)},front:{front}) {
            header.pointee.api=UInt64(PXIeStampAPI)
            header.pointee.registry=456
            header.pointee.limit=UInt32(rate.count)
            header.pointee.divisor=UInt32(rate.divisor)
            raw.withUnsafeBytes {p in
                buf.advanced(by:PXIeRingLiveClockOffset).copyMemory(from:p.baseAddress!.advanced(by:h+536),byteCount:56)
            }
            FixtureRingState(header,UInt32(PXIeRingRunning))
            // Publish several slots before the consumer can run. Each
            // batch uses the actual ACK values stamped by the C++ producer.
            // The last batch fills every slot, including circular reuse.
            var i=0
            while i<n {
                let end=queued ? (i==n-4 ? n:min(i+3,n-4)):i+1
                precondition(i<end && end-i<=4 && PXIeRingCopied(ack)==i)
                func slot(_ index:Int)->UnsafeMutableRawPointer {
                    buf.advanced(by:PXIeRingPage+index%4*(layout.storage-PXIeRingPage)/4)
                }
                for k in i..<end {
                    raw.withUnsafeBytes { (source:UnsafeRawBufferPointer) in
                        precondition(source.loadUnaligned(fromByteOffset:k*width+40,as:UInt32.self)==i)
                        slot(k).copyMemory(from:source.baseAddress!.advanced(by:k*width),byteCount:width)
                    }
                }
                if paced {
                    let ready=rate.turns ? (Int(PXIeSweepAt(UInt32(end-1),layout.largeFlag).pace)+layout.block)/8:end*61440
                    let due=start+UInt64(ready*rate.periodNS)
                    let now=DispatchTime.now().uptimeNanoseconds
                    if due>now {usleep(useconds_t((due-now)/1000))}
                }
                let release=DispatchTime.now().uptimeNanoseconds
                FixtureRingPublish(header,UInt32(end))
                // Bound each offline consumer stall independently of earlier pacing and fixture copies.
                let deadline=DispatchTime.now() + .seconds(10)
                for k in i..<end {
                    while PXIeRingCopied(ack)<=k && PXIeRingStopping(ack)==0 && DispatchTime.now()<deadline {usleep(15)}
                    if PXIeRingCopied(ack)<=k {
                        FixtureRingState(header,UInt32(PXIeRingRejected))
                        return summary
                    }
                    slot(k).initializeMemory(as:UInt8.self,repeating:255,count:width)
                }
                drainUS.append((DispatchTime.now().uptimeNanoseconds-release)/1000)
                i=end
            }
            copied=DispatchTime.now().uptimeNanoseconds
            if n<rate.count {
                let deadline=DispatchTime.now() + .seconds(10)
                while PXIeRingStopping(ack)==0 && DispatchTime.now()<deadline {usleep(50)}
                precondition(PXIeRingStopping(ack)==1)
            }
            raw.withUnsafeBytes {buf.advanced(by:32).copyMemory(from:$0.baseAddress!.advanced(by:h+32),byteCount:384)}
            FixtureRingState(header,UInt32(PXIeRingDone))
            return summary
        }
        let elapsed=DispatchTime.now().uptimeNanoseconds-start
        let r=file.report
        try memory.seal()
        precondition(r.origin=="fixture" && r.round==j+1 && r.layout==layout && r.frameLimit==rate.count)
        if rate == .large400 && version>=286 {
            precondition(r.stats.seekWaits==RingSeekWaits(count:1,firstWindow:359,lastWindow:359,maxPolls:2))
        }
        if rate.turns {
            let prior:[BulkRate?]=rate == .eight667 ? [nil,.eight667]:rate.eight ? [nil,.eight200,.eight400,.eight500]:rate.large ? [nil,.large250,.large333,.large400,.large500]:[nil,.turn80,.turn100,.turn125,.turn200]
            if n==550 || j==0 {precondition(BulkRate.terminal(at:r.previousStop)==nil)}
            else {precondition(prior[j]?.acceptsTerminal(r.previousStop)==true)}
            if j>0 {precondition(r.trace[14]==(rate != .eight667 && j==(rate.eight ? 1:2) ? 0:UInt64(r.previousStop)))}
        }
        let unique=blocks(n,rate)
        let units=rate.eight ? 256:rate.large ? 64:16,step=units*30720
        precondition(views.seen==unique*units && r.frames==n && r.logicalWindows==views.seen)
        let crossings=(1...7).compactMap {lap->Int? in
            let boundary=lap*268435456
            guard boundary<unique*step else {return nil}
            return rate.large ? 1+boundary/983040:1+(boundary/step)*16/RingFile.pageFrames
        }
        precondition(file.overview.boundaryPages==crossings && crossings.count==r.slotRollovers)
        precondition(file.overview.nextBoundary(after:0)==crossings.first)
        if let last=crossings.last,crossings.count>1 {precondition(file.overview.nextBoundary(after:last)==crossings.first)}
        precondition(file.matchesLastPreview(views.latest))
        precondition(views.callbacks==(compact ? unique:unique*units) && views.hostRate==r.hostBytesPerSecond)
        let span=r.stats.lastReceiveUS-r.stats.firstReceiveUS
        precondition(n==1 ? views.hostRate==nil:views.hostRate==(unique-1)*step*1_000_000/span)
        var damaged=views.latest
        damaged[damaged.count-1] ^= 1
        precondition(!file.matchesLastPreview(damaged) && file.matchesLastPreview(views.latest))
        precondition(r.stoppedEarly==(n<rate.count) && r.hasPairedColumns && r.checkedInputClock)
        precondition(r.stats.retainedBytes==step*unique && r.groups==unique*(step/8) && file.pages==(unique*units+31)/32)
        precondition(file.budget.nominalBytesPerSecond==8_000_000_000/rate.periodNS)
        precondition(file.budget.nominalBlockNS==step/8*rate.periodNS)
        precondition(file.clock.latches==n && r.stats.matches==n-1-(n-unique)/3 && file.levels.groups==r.groups)
        precondition(!file.url.isFileURL && memory.byteCount==16384+n*(width+16))
        precondition(file.image?.header.prefix(8)==Data((rate.eight ? "SD200R06":rate.large ? "SD200R05":rate.turns ? "SD200R04":"SD200R03").utf8))
        precondition(r.slotRollovers==(n-unique)/3 && r.seconds==rate.seconds)
        var group=0
        for page in 1...file.pages {
            let block=try file.page(page)
            precondition(block.firstGroup==group && block.columns.count==4)
            for k in 0..<4 {
                precondition(block.columns[k].count==min(122880,r.groups-group))
                for (i,word) in block.columns[k].enumerated() {precondition(Int(word)==((group+i)*4+k)%73)}
            }
            group+=block.columns[0].count
        }
        precondition(group==r.groups)
        if queued {
            precondition(r.stats.peakOutstanding==4 && r.stats.lastAcknowledgement==n-4 &&
                         r.stats.maxBatch==4 && r.stats.lastPublished==n)
            let sorted=drainUS.sorted()
            print(n==4 ? "Stop while full":"Four-slot drain",rate.token,paced ? "paced":"unpaced",sorted.count,
                  "batches, acknowledgment and slot overwrite us p50",sorted[sorted.count/2],
                  "p95",sorted[(sorted.count-1)*95/100],"peak",sorted.last!)
        }
        // Test-only monitor evidence is saved with an explicitly exported
        // fixture. A default memory run must not create even a sidecar.
        func savePreview(in folder:URL) throws {
            let live=raw.subdata(in:h+536..<h+592)
            let sample=live+views.latest
            try sample.write(to:folder.appendingPathComponent("monitor.fixture"),options:.withoutOverwriting)
        }
        if saveTurn && n==(rate.eight ? 38:rate.large ? 140:1099) && compact {
            // Explicit export only, after verifying the final joined head.
            let unchanged=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
            precondition(before==unchanged)
            let target=root.resolvingSymlinksInPath().appendingPathComponent(rate == .eight667 ? "saved-fast":rate.eight ? "saved-eight":rate.large ? "saved-large":"saved-turn")
            try memory.export(to:target,progress:StreamSaveProgress())
            precondition(memory.wave("A")?.report==r)
            try savePreview(in:target)
        }
        if n==5 && compact {
            try exchange(memory,report:r)
            let unchanged=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
            precondition(before==unchanged)
            let target=root.resolvingSymlinksInPath().appendingPathComponent("saved-bulk")
            // Cancellation is local, abortable through validation, and
            // cannot leave either a published prefix or a staging folder.
            for point in 0...2 {
                let progress=StreamSaveProgress()
                if point==0 {precondition(progress.requestStop())}
                do {
                    try SD200ReadStage.$observer.withValue({ stage in
                        if stage == .frames("A",2,5), point==1 {
                            precondition(progress.snapshot.stage == .checking("A",2,5))
                            precondition(progress.requestStop())
                        }
                    }) {
                        try memory.export(to:target,progress:progress) { _,members in
                            precondition(point==2 && members["A"]?.report==r)
                            precondition(progress.requestStop())
                        }
                    }
                    preconditionFailure("Cancelled save published a file")
                } catch is CancellationError {}
                let names=try FileManager.default.contentsOfDirectory(atPath:root.path).sorted()
                precondition(before==names && progress.snapshot.stopping && progress.timing==nil && memory.ready)
            }
            let progress=StreamSaveProgress()
            try memory.export(to:target,progress:progress)
            precondition(progress.snapshot.stage == .publishing && !progress.requestStop())
            guard let timing=progress.timing else {throw StreamMemory.invalid}
            precondition(timing.waveforms==1 && timing.waveformBytes+timing.metadataBytes==memory.byteCount)
            precondition(timing.writeUS>0 && timing.verifyUS>0 && timing.elapsedUS>=timing.writeUS+timing.verifyUS)
            let duplicate=root.resolvingSymlinksInPath().appendingPathComponent("never-published")
            do {
                try memory.export(to:duplicate,progress:progress)
                preconditionFailure("a control was reused for a second save")
            } catch {}
            precondition(!FileManager.default.fileExists(atPath:duplicate.path) && progress.timing==timing)
            precondition(memory.wave("A")?.report==r)
            try savePreview(in:target)
            for x in [4,24,40,64,312,320,320+491518,width-2,width] {
                var frames=file.image!.frames
                frames[1][x]^=1
                do {
                    _=try RingFile(verify:file.url,image:RingImage(header:file.image!.header,frames:frames,front:nil))
                    fatalError("damaged frame accepted")
                } catch {}
            }
        }
        print("RAM",rate.token,n,views.callbacks,"previews, synthetic copy and check",UInt64(unique*step*1000)/(copied-start),"MB/s, close",Int(elapsed-(copied-start))/1_000_000,"ms")
    }
}
