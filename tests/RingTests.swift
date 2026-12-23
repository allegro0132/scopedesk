import Foundation

@main
struct RingTests {
    static func reject<T>(_ operation:() throws -> T) {
        do {_=try operation(); fatalError("corrupt ring accepted")} catch {}
    }
    static func rate(_ root:URL,_ input:Data,quick:Bool) throws {
        precondition(!RingReport.supports(6250,version:169) && RingReport.supports(6250,version:170))
        let profiles=[(1,500,652),(2,500,1303),(3,750,1303),(4,1250,1042),(8,2500,1042),(10,1250,2605),(12,500,7813),(16,5000,1042),(18,750,7813),(20,6250,1042),(30,1250,7813),
                      (40,12500,1042),(45,1250,11722),(60,2500,7813),(120,5000,7813),(150,6250,7813),(180,1250,46890),(300,12500,7813),(900,6250,46890)]
        precondition(RingReport.durations==profiles.map{$0.0})
        for (seconds,divisor,limit) in profiles {
            precondition(RingReport.limit(seconds)==limit && RingReport.divider(seconds)==divisor)
            precondition(RingReport.duration(limit:limit,divider:divisor)==seconds)
        }
        precondition(RingReport.limit(-1)==0 && RingReport.limit(Int.max)==0)
        precondition(RingReport.duration(limit:2605,divider:2500)==nil)
        let length=RingWriter.frameBytes,n=(input.count-416)/length
        precondition((quick ? n==652 : (n==1111 || n==7813)) && input.count==n*length+416)
        let folder=root.appendingPathComponent(quick ? "quick":"slow")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let output=try RingWriter(folder:folder,card:"A",id:"0x123",seconds:quick ? 1:300,version:quick ? 137:86)
        func words(_ offset:Int)->[UInt64] {
            input.withUnsafeBytes {raw in
                (0..<16).map {raw.loadUnaligned(fromByteOffset:n*length+32+(offset*16+$0)*8,as:UInt64.self)}
            }
        }
        for i in 0..<n {
            let frame=input.subdata(in:i*length..<(i+1)*length)
            try output.append(frame,receivedUS:UInt64(quick ? (3000+i*1536):(54000+i*38400)),published:UInt32(i+1))
        }
        let saved=try output.finish(summary:words(0),control:words(1),trace:words(2),origin:"fixture")
        let stored=try RingFile.open(saved.url),report=stored.report
        precondition(report.frames==n)
        if quick {
            precondition(report.divisor==500 && !report.stoppedEarly && report.groups==2_503_680)
            let b=stored.budget
            precondition(b==saved.budget && b.logicalWindows==652 && b.fetch.count==652 && b.projections.isEmpty)
            precondition(b.blockInterval?.count==651 && b.blockInterval?.p95US==1536)
            precondition(b.excessElapsedNS==0 && b.payloadBytesPerSecond==20_000_000)
            precondition(b.beforeCursor.totalUS+b.cursorRead.totalUS+b.afterCursor.totalUS+b.fetch.totalUS==b.lastEndUS)
            precondition(report.stats.lastEndUS>1_000_000 && report.stats.lastEndUS<1_010_000)
        } else {
            precondition(report.divisor==12500 && report.stoppedEarly==(n<7813))
            precondition(report.stats.lastReceiveUS>40_000_000 && report.stats.lastEndUS>40_000_000)
        }
        for i in 1...stored.pages {
            let page=try stored.page(i)
            precondition(page.firstGroup==(i-1)*32*3840 && page.traces.count==4)
            precondition(page.traces.allSatisfy{!$0.name.contains("Offset")})
            for (j,column) in page.columns.enumerated() {
                for k in column.indices {precondition(column[k]==((page.firstGroup+k)*4+j)%73)}
            }
        }
        print("Stream rates: \(profiles.count) profiles, \(report.frames) windows, \(report.groups*4) signed codes, \(stored.pages) pages, \(report.stats.lastEndUS) us simulated")
    }
    static func rate750(_ root:URL, _ input:Data, seconds:Int) throws {
        let size=RingWriter.frameBytes,n=(input.count-416)/size
        precondition(input.count==n*size+416 && (seconds==3 ? n==1303 : seconds==18 && (n==65 || n==7813)))
        precondition(RingReport.hasTwoInputs(750) && RingReport.duoSelector(seconds,version:183)==nil)
        precondition(!RingReport.supports(750,version:182) && RingReport.supports(750,version:183))
        for limit in [652,1042,2605] {precondition(RingReport.duration(limit:limit,divider:750)==nil)}
        let folder=root.appendingPathComponent("rate750-\(seconds)")
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        guard (try? RingWriter(folder:folder,card:"A",id:"0x123",seconds:seconds,version:182))==nil
        else { throw ScopeError("accepted a 600 ns profile on an earlier build") }
        let writer=try RingWriter(folder:folder,card:"A",id:"0x123",seconds:seconds,version:183)
        for i in 0..<n {
            let frame=input.subdata(in:i*size..<(i+1)*size)
            try writer.append(frame,receivedUS:UInt64(4100+i*2304),published:UInt32(i+1))
        }
        func words(_ offset:Int)->[UInt64] {
            input.withUnsafeBytes {raw in
                (0..<16).map {raw.loadUnaligned(fromByteOffset:n*size+32+(offset*16+$0)*8,as:UInt64.self)}
            }
        }
        let saved=try writer.finish(summary:words(0),control:words(1),trace:words(2),origin:"fixture")
        let file=try RingFile.open(saved.url),r=file.report
        precondition(r.divisor==750 && r.groups==n*3840 && r.frames==n && r.stoppedEarly==(n==65))
        precondition(r.stats.lastEndUS>n*2304 && r.stats.lastEndUS<n*2304+10_000)
        for i in 1...file.pages {
            let page=try file.page(i)
            precondition(page.firstGroup==(i-1)*32*3840 && page.traces.count==4)
            for (j,x) in page.columns.enumerated() {
                for k in x.indices {precondition(x[k]==((page.firstGroup+k)*4+j)%73)}
            }
        }
        print("Ring D750: \(seconds) s, \(r.frames) windows, \(r.groups*4) signed codes, \(file.pages) pages")
    }
    static func seekTest(_ root:URL) throws {
        let n=71,size=RingWriter.frameBytes,expected=RingSeekWaits(count:3,firstWindow:1,lastWindow:71,maxPolls:6)
        let input=try Data(contentsOf:root.appendingPathComponent("wait.fixture"))
        precondition(input.count==n*size+416 && size==31296)
        func words(_ at:Int) -> [UInt64] {
            input.withUnsafeBytes { raw in
                (0..<16).map {raw.loadUnaligned(fromByteOffset:n*size+32+(at*16+$0)*8,as:UInt64.self)}
            }
        }
        func create(_ folder:String,_ version:Int,_ damage:Int?=nil) throws -> RingFile {
            let url=root.appendingPathComponent(folder)
            try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
            let out=try RingWriter(folder:url,card:"A",id:"0x123",seconds:4,version:version)
            for i in 0..<n {
                var frame=input.subdata(in:i*size..<(i+1)*size)
                if i==0,let damage {
                    frame[240]=UInt8(truncatingIfNeeded:damage)
                    frame[241]=UInt8(truncatingIfNeeded:damage>>8)
                }
                try out.append(frame,receivedUS:UInt64(7000+3840*i),published:UInt32(i+1))
            }
            _=try out.finish(summary:words(0),control:words(1),trace:words(2),origin:"fixture")
            return try RingFile.open(url.appendingPathComponent("A.pxstream"))
        }
        let file=try create("marked",220)
        precondition(file.report.stats.seekWaits==expected && expected.valid(n))
        reject {try create("prior",219)}
        for bits in [0,257,0x8000,0x8001,0x8101,0xffff]+(9...14).map({2|(1<<$0)}) {
            reject {try create("bad-"+String(bits),220,bits)}
        }
        let limit=try create("maximum",220,0x8100)
        precondition(limit.report.stats.seekWaits?.maxPolls==256)
        let sparse=try create("sparse",220,2)
        precondition(sparse.report.stats.seekWaits==RingSeekWaits(count:2,firstWindow:13,lastWindow:71,maxPolls:6))
        print("Ring seek evidence: first, busy and last window, reserved bits, legacy version and maximum count passed")
    }

    static func main() throws {
        if CommandLine.arguments.count==3 && CommandLine.arguments[1]=="--seek-proof" {
            try seekTest(URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[1]=="--open-proof" {
            do { _=try RingFile.open(URL(fileURLWithPath:CommandLine.arguments[2])) }
            catch { exit(2) }
            return
        }

        if CommandLine.arguments.count==3,CommandLine.arguments[1]=="--ram-save-900" {
            try runFlow(URL(fileURLWithPath:CommandLine.arguments[2]),seconds:900,inMemory:true,saveCopy:true)
            return
        }
        if CommandLine.arguments.count==3 && ["--ram-45","--ram-180","--ram-900"].contains(CommandLine.arguments[1]) {
            let seconds=Int(CommandLine.arguments[1].dropFirst(6))!
            try runFlow(URL(fileURLWithPath:CommandLine.arguments[2]),seconds:seconds,inMemory:true)
            return
        }
        if CommandLine.arguments.count==3 && ["--flow-180","--flow-900","--flow-last-turn"].contains(CommandLine.arguments[1]) {
            try runFlow(URL(fileURLWithPath:CommandLine.arguments[2]),seconds:CommandLine.arguments[1]=="--flow-180" ? 180:900)
            return
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[1]=="--flow" {
            try runFlow(URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        let root=URL(fileURLWithPath:CommandLine.arguments[1])
        let input=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
        try rate(root,Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[4])),quick:false)
        try rate(root,Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[6])),quick:true)
        try rate750(root,Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[7])),seconds:3)
        try rate750(root,Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[8])),seconds:18)
        let n=71
        let length=RingWriter.frameBytes
        precondition(length==31296 && input.count==n*length+416)
        func words(_ at:Int) -> [UInt64] {
            input.withUnsafeBytes { raw in
                (0..<16).map {raw.loadUnaligned(fromByteOffset:n*length+32+(at*16+$0)*8,as:UInt64.self)}
            }
        }
        let s=words(0),v=words(1),t=words(2)
        func writer(_ name:String,_ version:Int=83) throws -> RingWriter {
            let url=root.appendingPathComponent(name)
            try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false)
            return try RingWriter(folder:url,card:"A",id:"0x123",seconds:4,version:version)
        }
        func bytes(_ i:Int) -> Data {input.subdata(in:i*length..<(i+1)*length)}
        func fill(_ out:RingWriter,_ count:Int) throws {
            for i in 0..<count {
                try out.append(bytes(i),receivedUS:UInt64(7000+3840*i),published:UInt32(i+1))
            }
        }
        // Run the host worker against a release/acquire producer. Recycle
        // slots 0...6 only after the private copy has been acknowledged.
        func session(_ mode:String) throws -> RingFile {
            let arena=UnsafeMutableRawPointer.allocate(byteCount:PXIeRingBytes,alignment:16)
            defer {arena.deallocate()}
            arena.initializeMemory(as:UInt8.self,repeating:0,count:PXIeRingBytes)
            let header=arena.assumingMemoryBound(to:PXIeRingHeader.self)
            let ptr=UnsafeMutablePointer<PXIeRingControl>.allocate(capacity:1)
            ptr.initialize(to:PXIeRingControl())
            defer {ptr.deinitialize(count:1); ptr.deallocate()}
            let sink=try writer("worker-"+mode), stop=StreamStop(), box=PreviewMailbox()
            let worker=RingReader(testing:header,control:ptr,writer:sink,stop:stop)
            if mode=="cancelled" {stop.request()}
            let result=try worker.run({ frame in
                box.accept(frame)
                if frame.index==69 && mode != "unsolicited" {stop.request()}
            }) {
                precondition(mode != "cancelled")
                if mode=="no-start" {return s}
                header.pointee.api=UInt64(PXIeStampAPI)
                header.pointee.registry=mode=="identity" ? 0x124:0x123
                header.pointee.limit=UInt32(PXIeRingFourCount)
                header.pointee.divisor=1250
                FixtureRingState(header,UInt32(PXIeRingRunning))
                if mode=="identity" {return s}
                if mode=="overflow" {FixtureRingPublish(header,65);return s}
                let deadline=DispatchTime.now() + .seconds(6)
                for i in 0..<n {
                    var data=bytes(i)
                    if mode=="malformed" && i==5 {data[320]^=64}
                    data.withUnsafeBytes { p in
                        arena.advanced(by:PXIeRingPage+(i%PXIeRingSlots)*PXIeRingSlotBytes)
                            .copyMemory(from:p.baseAddress!,byteCount:length)
                    }
                    FixtureRingPublish(header,UInt32(i+1))
                    if mode=="malformed" && i==5 {
                        while PXIeRingStopping(ptr)==0 && DispatchTime.now()<deadline {usleep(100)}
                        precondition(PXIeRingStopping(ptr)==1 && PXIeRingCopied(ptr)==5)
                        FixtureRingState(header,UInt32(PXIeRingRejected))
                        return s
                    }
                    while PXIeRingCopied(ptr)<=i && DispatchTime.now()<deadline {usleep(100)}
                    precondition(PXIeRingCopied(ptr)==i+1)
                }
                let end=input.suffix(416)
                end.withUnsafeBytes { p in
                    arena.advanced(by:32).copyMemory(from:p.baseAddress!.advanced(by:32),byteCount:384)
                }
                FixtureRingState(header,UInt32(mode=="rejected" ? PXIeRingRejected:PXIeRingDone))
                return mode=="mismatch" ? t:s
            }
            reject {try worker.run({_ in}) {s}}
            let last=box.latest()!
            precondition(last.index==70 && last.target==1042 && last.card=="A" && last.columns().count==4)
            precondition(last.atUS==result.report.stats.lastEndUS && last.progress==result.report.stats.lastProgress)
            precondition(last.data==bytes(70).suffix(PXIeStreamWindowBytes))
            return result
        }
        let testRead=try session("ok")
        precondition(testRead.report.frames==n && testRead.report.origin=="fixture")
        for name in ["cancelled","no-start","identity","overflow","malformed","unsolicited","mismatch","rejected"] {
            reject {try session(name)}
            precondition(!FileManager.default.fileExists(atPath:root.appendingPathComponent("worker-"+name+"/A.pxstream").path))
        }
        let resumed=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[3]))
        precondition(resumed.count==input.count && resumed.prefix(n*length)==input.prefix(n*length))
        func again(_ at:Int)->[UInt64] {
            resumed.withUnsafeBytes { raw in
                (0..<16).map {raw.loadUnaligned(fromByteOffset:n*length+32+(at*16+$0)*8,as:UInt64.self)}
            }
        }
        let previous=s[2]&0xffffffff
        precondition(again(0)[10]==(previous<<32|1) && again(1)==v && again(2)[14]==previous)
        func finish(_ name:String,_ version:Int,prior:UInt64,observed:UInt64,complete:UInt64=0) throws -> RingFile {
            let sink=try writer(name,version)
            try fill(sink,n)
            var summary=s,trace=t
            summary[10]=prior
            trace[14]=observed;trace[15]=complete
            return try sink.finish(summary:summary,control:v,trace:trace,origin:"fixture")
        }
        let depth=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[5]))
        precondition(depth.count==input.count && depth.prefix(n*length)==input.prefix(n*length))
        func depthWords(_ vec:Int) -> [UInt64] {
            depth.withUnsafeBytes {raw in
                (0..<16).map {raw.loadUnaligned(fromByteOffset:n*length+32+(vec*16+$0)*8,as:UInt64.self)}
            }
        }
        let depthSink=try writer("depth",87)
        try fill(depthSink,n)
        let shifted=try depthSink.finish(summary:depthWords(0),control:depthWords(1),trace:depthWords(2),origin:"fixture")
        precondition(shifted.report.round==1 && shifted.report.trace[15]==2 &&
                     shifted.report.finiteSource==PXIeRingAfterDepth && shifted.report.validPrior)
        for i in 1...3 {
            let tag=UInt64(i<<PXIeRingSourceShift)
            let reset=try finish("from-\(i)",87,prior:tag,observed:0)
            precondition(reset.report.round==1 && reset.report.finiteSource==i)
            let again=try finish("next-\(i)",87,prior:tag|1|(previous<<32),observed:previous)
            precondition(again.report.round==2 && again.report.finiteSource==i)
            reject {try finish("bad-old-\(i)",86,prior:tag,observed:0)}
            reject {try finish("bad-done-\(i)",87,prior:tag,observed:0,complete:1)}
            reject {try finish("bad-tail-\(i)",87,prior:tag|1|(previous<<32),observed:0,complete:2)}
        }
        reject {try finish("bad-missing",87,prior:0,observed:0,complete:2)}
        reject {try finish("bad-source",87,prior:0x400,observed:0)}
        reject {try finish("bad-shift",87,prior:0x10100,observed:0)}
        print("Mode transition: version, source, counts, continuation and post-depth proof checked")
        let continued=try finish("second",84,prior:again(0)[10],observed:previous)
        precondition(continued.report.round==2 && continued.report.previousStop==previous)
        _=try finish("reset",84,prior:again(0)[10],observed:0)
        _=try finish("initial",84,prior:0,observed:0)
        reject {try finish("invalid-old",83,prior:again(0)[10],observed:previous)}
        reject {try finish("invalid-position",84,prior:again(0)[10],observed:previous+64)}
        reject {try finish("invalid-complete",84,prior:again(0)[10],observed:0,complete:2)}
        let badPositions:[UInt64]=[1,previous<<32,previous<<32|16,(previous+1)<<32|1,64<<32|2]
        for (i,bad) in badPositions.enumerated() {
            reject {try finish("invalid-prior-\(i)",84,prior:bad,observed:0)}
        }
        let file=try writer("valid")
        let writeStart=DispatchTime.now().uptimeNanoseconds
        try fill(file,n)
        let elapsed=(DispatchTime.now().uptimeNanoseconds-writeStart)/1000
        let verified=try file.finish(summary:s,control:v,trace:t,origin:"fixture")
        reject {try file.append(bytes(0),receivedUS:0,published:1)}
        reject {try file.finish(summary:s,control:v,trace:t)}
        let stored=try RingFile.open(verified.url)
        precondition(stored.report==verified.report && stored.report.stoppedEarly)
        precondition(stored.report.stats.frames==71 && stored.report.stats.matches==70 && stored.pages==3)
        precondition(stored.report.groups==272640 && stored.report.stats.retainedBytes==2181120)
        let pages=try (1...3).map {try stored.page($0)}
        for p in pages {
            precondition(p.columns.count==4 && p.traces.count==4)
            let groups=(p.number<3 ? 32:7)*3840
            precondition(p.columns.allSatisfy({$0.count==groups}))
            for j in 0..<4 {
                for i in 0..<groups {precondition(p.columns[j][i]==((p.firstGroup+i)*4+j)%73)}
            }
        }
        reject {try stored.page(0)}
        reject {try stored.page(4)}
        let csv=root.appendingPathComponent("codes.csv")
        try stored.export(csv)
        reject {try stored.export(csv)}
        let content=try Data(contentsOf:csv)
        precondition(content.split(separator:10).count==272641)
        precondition(String(decoding:content.prefix(64),as:UTF8.self).contains("0,0,1,2,3\n1,4,5,6,7\n"))
        for offset in [0,4,15,28,32,44,48,64,192,193,248,320,321,322,323,324,325,326,327] {
            let b=try writer("bad\(offset)")
            try fill(b,1)
            var altered=bytes(1)
            altered[offset]^=offset==15 ? 128:1
            reject {try b.append(altered,receivedUS:12000,published:2)}
            precondition(b.failed)
        }
        for (index,field) in [(0,1),(0,3),(0,9),(0,11),(0,12),(0,13),(1,0),(1,1),(1,2),(2,7)] {
            var responses=[s,v,t]
            responses[index][field]^=(field==13 ? 1<<31 : 1)
            let b=try writer("closed\(index)-\(field)")
            try fill(b,n)
            reject {try b.finish(summary:responses[0],control:responses[1],trace:responses[2],origin:"fixture")}
        }
        let raw=try Data(contentsOf:verified.url)
        let test=root.appendingPathComponent("corrupt.pxstream")
        for offset in [0,8,16,48,16382,16384,16384+8,16384+31296,raw.count-1] {
            var copy=raw
            copy[offset]^=255
            try copy.write(to:test)
            reject {try RingFile.open(test)}
        }
        try raw.dropLast().write(to:test)
        reject {try RingFile.open(test)}
        try raw.write(to:test)
        let checked=try RingFile.open(test)
        var replaced=raw
        replaced[16384+360]^=64
        try replaced.write(to:test)
        reject {try checked.page(1)}
        let late=root.appendingPathComponent("late.csv")
        reject {try checked.export(late)}
        precondition(!FileManager.default.fileExists(atPath:late.path))
        let playback=try Playback.read(stored.url)
        guard case .stream(let first)=playback else {fatalError("missing playback")}
        let last=Playback.stream(pages[2])
        precondition(first.number==1 && last.first==245760 && last.codeTraces.count==4 && last.calibrated==nil)
        precondition(last.unscaledCSV()==pages[2].csv())
        print("Ring file: \(n) windows, \(elapsed) us writer, 272640 aligned groups, 3 pages, late replacement and truncation rejected")
    }
}
