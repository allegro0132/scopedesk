import Foundation

@main
struct PlaybackTests {
    static func reject<T>(_ value: () throws -> T) {
        do { _=try value(); fatalError("accepted invalid selection") } catch {}
    }
    static func cursorMeasurements() {
        precondition(RawMarkers.initial(in:0..<0)==nil && RawMarkers.initial(in:(-1)..<20)==nil)
        precondition(RawMarkers.index(.nan,width:100,in:7..<20)==nil)
        precondition(RawMarkers.index(20,width:0,in:7..<20)==nil)
        precondition(RawMarkers.index(1,width:20,in:7..<7)==nil)
        precondition(RawMarkers.index(-10,width:12,in:7..<20)==7)
        precondition(RawMarkers.index(7,width:12,in:7..<20)==14)
        precondition(RawMarkers.index(25,width:12,in:7..<20)==19)
        let markers=RawMarkers.initial(in:0..<2048)!
        precondition(markers.first==512 && markers.second==1536 && markers.distance==1024)
        precondition(markers.nearest(513) == .first && markers.nearest(1537) == .second)
        let clipped=markers.fitted(to:1000..<1600)!
        precondition(clipped.first==1000 && clipped.second==1536)
        precondition(markers.fitted(to:0..<200)==RawMarkers.initial(in:0..<200))
        let point=markers.fitted(to:7..<8)!
        precondition(point.first==7 && point.second==7 && point.interval.count==1)
        precondition(point.nearest(6) == .first && point.nearest(8) == .second)
        var input=(0..<4097).map {Int16(($0*97+7)%1024-512)}
        input[127] = .min
        input[128] = .max
        let trace=CodeTrace(name:"boundaries",data:input)
        precondition(trace.reading(RawMarkers(first:-1,second:0))==nil)
        precondition(trace.reading(RawMarkers(first:0,second:Int.max))==nil)
        let bounds=trace.reading(RawMarkers(first:128,second:127))!
        precondition(bounds.delta == -65535 && bounds.peakToPeak==65535 && bounds.mean == -0.5)
        var tried=0
        for i in [0,1,2,7,126,127,128,129,256,2048,3840,4096] {
            for j in stride(from:0,through:4096,by:32) {
                let selection=RawMarkers(first:i,second:j)
                let interval=input[min(i,j)...max(i,j)]
                let reading=trace.reading(selection)!
                let sum=interval.reduce(0.0) {$0+Double($1)}
                let square=interval.reduce(0.0) {$0+Double($1)*Double($1)}
                precondition(reading.count==interval.count && reading.count==abs(selection.distance)+1)
                precondition(reading.first==Int(input[i]) && reading.second==Int(input[j]))
                precondition(reading.low==Int(interval.min()!) && reading.high==Int(interval.max()!))
                precondition(reading.mean==sum/Double(interval.count))
                precondition(reading.rms==sqrt(square/Double(interval.count)))
                tried+=1
            }
        }
        let large=CodeTrace(name:"maximum page",data:Array(repeating:Int16.min,count:1013760))
        let full=large.reading(RawMarkers(first:0,second:large.data.count-1))!
        precondition(full.peakToPeak==0 && full.mean == -32768 && full.rms==32768)
        print("Raw cursors: \(tried) exact slices, reversed order, 16-bit extremes, single point and large page checked")
    }

    static func main() throws {
        cursorMeasurements()
        let root=URL(fileURLWithPath:CommandLine.arguments[1])
        let f=root.appendingPathComponent("finite.pxcap")
        let s=root.appendingPathComponent("stream.pxcap")
        let file=try CapturePage(url:f,capacity:257)
        let last=try file.selecting(record:3,page:4)
        precondition(file.count==257 && file.pages==4 && file.samples==1024 && file.number==1)
        precondition(file.waveform?.time(at:64)==0 && last.record==3 && last.first==771 && last.count==253)
        precondition(last.summary.selectedTrigger?.correctedSkewTicks==1)
        reject { try file.selecting(record:0,page:1) }
        reject { try file.selecting(record:4,page:1) }
        reject { try file.selecting(record:1,page:5) }
        reject { try CapturePage(url:f,page:UInt64.max,capacity:2) }
        reject { try CapturePage(url:f,capacity:0) }
        reject { try CapturePage(url:f,matching:"invalid") }
        let stream=try CapturePage(url:s,capacity:1024)
        let tail=try stream.selecting(record:1,page:3)
        precondition(stream.pages==3 && stream.waveform==nil && tail.first==2048 && tail.count==7)
        let codes=Playback.capture(tail)
        precondition(codes.calibrated==nil && codes.codeTraces.count==4 && codes.first==2048)
        precondition(String(decoding:codes.unscaledCSV(),as:UTF8.self).contains("2054,6,4102,8198,12294"))
        var raw=Array(repeating:Int16(0),count:4097)
        raw[31] = .max
        raw[32] = .min
        raw[2047] = .max
        raw[2048] = .min
        let signal=CodeTrace(name:"test",data:raw)
        for range in [0..<4097,7..<3906,120..<2050,32..<33] {
            for width in [1,2,3,15,31,127,512,8192] {
                let indices=signal.displayIndices(range,columns:width)
                precondition(indices.first==range.lowerBound && indices.last==range.upperBound-1)
                precondition(indices==Set(indices).sorted() && indices.count<=width*2+2)
                precondition(indices.allSatisfy { range.contains($0) })
                let bins=min(width,range.count)
                let selected=Set(indices)
                for i in 0..<bins {
                    let start=range.lowerBound+range.count*i/bins
                    let end=range.lowerBound+range.count*(i+1)/bins
                    let part=raw[start..<end]
                    let reduced=part.indices.filter { selected.contains($0) }.map { raw[$0] }
                    precondition(reduced.min()==part.min() && reduced.max()==part.max())
                }
            }
        }
        precondition(signal.displayIndices(0..<0,columns:1).isEmpty)
        precondition(signal.displayIndices(4096..<4098,columns:50).isEmpty)
        precondition(signal.displayIndices(0..<1024,columns:0).isEmpty)
        for div in [1,125] {
            let ref=UInt64(500+128*div+31)
            let stop=UInt64(div==1 ? 298 : 265)
            for phase in 0...15 {
                let tdc=(ref+4)<<12 | UInt64(phase)<<8
                let p=try RecordPosition(start:500,reference:ref,sync:ref,tdc:tdc,stop:stop,divisor:div)
                precondition(p.seekBytes==(div==1 ? 1920 : 0))
                precondition(p.coarseGroup==(div==1 ? 248 : 1))
                precondition(p.firstGroup==(div==1 ? 248+phase/2 : (phase<4 ? 1 : 2)))
                reject { try RecordPosition(start:500,reference:ref,sync:ref,tdc:tdc,stop:stop-1,divisor:div) }
            }
        }
        let start:UInt64=100000
        let ref=start+28531
        let phase=(ref+2)<<12
        let wait=try RecordPosition(start:start,reference:ref,sync:ref,tdc:phase,stop:365,divisor:125,waiting:true)
        precondition(wait.firstGroup==801 && wait.seekBytes==6400)
        reject { try RecordPosition(start:start,reference:ref,sync:ref,tdc:phase,stop:359,divisor:125,waiting:true) }
        reject { try RecordPosition(start:start,reference:ref,sync:ref,tdc:phase,stop:365,divisor:125) }
        var total=0
        let routed=try RecordPosition(start:4776148867,reference:4776167859,sync:4776167859,tdc:nil,stop:288,divisor:125,waiting:true)
        precondition(!routed.hasTDC && routed.firstGroup==191 && routed.seekBytes==1408 && routed.discardBefore==15)
        reject { try RecordPosition(start:4776148867,reference:4776167859,sync:4776167859,tdc:nil,stop:281,divisor:125,waiting:true) }
        reject { try RecordPosition(start:500,reference:16531,sync:16531,tdc:nil,stop:265,divisor:125) }
        for v in [28,31,35,36,37,38,39,40,41,42,44,45,46,49,50,51,52,53,54,55,57,58,59,60,61,62,63,64,65,66,67,68,69] {
            let page=try DMAWindow.open(URL(fileURLWithPath:"docs/v\(v)-session.json"))
            for id in page.available {
                let selected=try DMAWindow.open(page.manifest,selection:id,expectedDigest:page.digest)
                precondition(selected.label==id && selected.csv().count>1000)
                if (51...55).contains(v) {
                    precondition(selected.activeProgress?.count==3 && selected.position==nil)
                    precondition(selected.pattern==[51,53].contains(v) && selected.values.count==8192)
                    precondition(selected.summary.divisor==250 && selected.summary.referenceIndexEstimate==nil)
                    let raw=URL(fileURLWithPath:"docs/v\(v)-\(selected.card)-\(id.hasSuffix("R") ? "repeat":"stream").raw")
                    let direct=try DMAWindow.open(raw)
                    precondition(direct.label==id && direct.values==selected.values)
                }
                if (58...61).contains(v) {
                    precondition(selected.summary.inputBiasGroups==[[0,1],[2,3]])
                    precondition(!selected.summary.chronologicalOrderVerified)
                }
                if (62...69).contains(v) {
                    let n=v>=66 ? 264 : v>=64 ? 16 : 4
                    if v==66 || v==68 { precondition(selected.available==["AS"]) }
                    precondition(selected.biasChannel==((64...65).contains(v) ? v-64 : nil))
                    precondition(selected.activeProgress?.count==n+1 && selected.summary.divisor==1250)
                    precondition(selected.streamBlockCount==n && selected.values.count==n*(v==62 ? 8192 : 15360) && selected.pattern==(v==62))
                    let direct=try DMAWindow.open(URL(fileURLWithPath:"docs/v\(v)-\(selected.card)-blocks.raw"))
                    precondition(direct.values==selected.values && direct.label==id && id.hasSuffix("S"))
                }
                if v==49 {
                    precondition(selected.summary.tdcWordPresent==false)
                    precondition(selected.position?.firstGroup==["A1":114,"A2":124,"B1":69,"B2":67][id])
                }
                if v==44 {
                    guard let p=selected.position else { fatalError("missing position") }
                    precondition(p.divisor==125 && p.firstGroup==selected.record)
                    precondition(selected.values.count==8192 && p.discardBefore==p.firstGroup)
                    let raw=try Data(contentsOf:URL(fileURLWithPath:"docs/v44-\(selected.card)-wave\(selected.record==2 ? "2" : "").raw"))
                    for n in selected.values.indices {
                        let offset=8*p.discardBefore+2*n
                        let word=Int16(bitPattern:UInt16(raw[offset]) | UInt16(raw[offset+1])<<8)
                        precondition(word>>6==selected.values[n])
                    }
                    let exported=String(decoding:selected.csv(),as:UTF8.self).split(separator:"\n")
                    precondition(exported.count==8193 && exported[1].split(separator:",")[2]==Substring(String(p.firstGroup*4)))
                }
                let traces=Playback.dma(selected).codeTraces
                precondition(traces.count==4 && traces.allSatisfy({$0.data.count==selected.values.count/4}))
                if (63...69).contains(v) {
                    precondition(selected.inputBiasGroups==[[0,2],[1,3]])
                    precondition(traces.map(\.name)==["4n · Offset 0","4n+1 · Offset 1","4n+2 · Offset 0","4n+3 · Offset 1"])
                }
                for i in selected.values.indices { precondition(traces[i%4].data[i/4]==selected.values[i]) }
                total+=1
            }
            reject { try DMAWindow.open(page.manifest,selection:"C1") }
            reject { try DMAWindow.open(page.manifest,expectedDigest:Data()) }
        }
        let source=URL(fileURLWithPath:"docs/v37-A-wave.raw")
        let report=URL(fileURLWithPath:"docs/v37-session.json")
        let other=root.appendingPathComponent(source.lastPathComponent)
        try FileManager.default.copyItem(at:report,to:root.appendingPathComponent(report.lastPathComponent))
        var bad=try Data(contentsOf:source)
        bad[0]^=64
        try bad.write(to:other)
        reject { try DMAWindow.open(other) }
        for phase in ["first","second","stream"] {
            let file=URL(fileURLWithPath:"docs/v70-\(phase)/v70-session.json")
            let stream=phase=="stream"
            let first=try DMAWindow.open(file)
            precondition(first.available==(stream ? ["AS","BS"] : ["A1","A2","B1","B2"]))
            for key in first.available {
                let w=try DMAWindow.open(file,selection:key,expectedDigest:first.digest)
                precondition(w.values.count==(stream ? 4055040 : 8192))
                precondition(w.inputBiasGroups==(stream ? [[0,2],[1,3]] : [[0,1],[2,3]]))
                precondition(!w.pattern && !w.summary.chronologicalOrderVerified)
                total+=1
            }
        }
        let paired=URL(fileURLWithPath:"docs/v80-shared/v80-session.json")
        let loaded=try DMAWindow.open(paired)
        precondition(loaded.available==["A1","A2","B1","B2"])
        for (label,first) in [("A1",8304),("A2",8339),("B1",17618),("B2",8339)] {
            let w=try DMAWindow.open(paired,selection:label,expectedDigest:loaded.digest)
            precondition(w.summary.sharedTriggerVerified==true && !w.summary.synchronizationVerified)
            precondition(w.sharedIntervalDelta==0 && w.values.count==8192 && w.position?.firstGroup==first)
            precondition(w.inputBiasGroups==[[0,2],[1,3]] && w.summary.divisor==1250)
            total+=1
        }
        let preview=URL(fileURLWithPath:"docs/v81-stream/v81-session.json")
        for label in ["AS","BS"] {
            let w=try DMAWindow.open(preview,selection:label)
            precondition(w.streamBlockCount==264 && w.values.count==4055040)
            precondition(w.available==["AS","BS"] && !w.pattern && w.inputBiasGroups==[[0,2],[1,3]])
            precondition(w.sharedIntervalDelta==nil && w.summary.divisor==1250)
            total+=1
        }
        for v in [80,82] {
            let document=URL(fileURLWithPath:"docs/v\(v)-shared/v\(v)-session.json")
            let baseline=try Data(contentsOf:document.deletingLastPathComponent().appendingPathComponent("paired.csv"))
            var csv=Data()
            for record in 1...2 {
                let both=try SharedWindow(document,record:record)
                let play=Playback.paired(both), traces=play.codeTraces
                precondition(both.divisor==(v==82 ? 1 : 1250) && both.delta==0)
                precondition(both.a.record==record && both.b.record==record && traces.count==8)
                precondition(play.calibrated==nil && play.first==0 && play.unscaledCSV()==both.csv())
                for (i,c) in [both.a,both.b].enumerated() {
                    for j in 0..<4 {
                        let column=traces[i*4+j]
                        precondition(column.data.count==2048)
                        for k in 0..<2048 {precondition(column.data[k]==c.values[k*4+j])}
                    }
                }
                if v==82 {
                    precondition(both.a.inputBiasGroups==[[0,1],[2,3]])
                    precondition(both.firstA==(record==1 ? 11718536 : 11792848))
                    precondition(both.firstB==(record==1 ? 28504640 : 11792848))
                    total+=2
                }
                csv.append(both.csv(header:record==1))
            }
            precondition(csv==baseline)
            reject {try SharedWindow(document,record:0)}
            reject {try SharedWindow(document,record:3)}
            reject {try SharedWindow(document,record:1,expectedDigest:Data())}
        }
        reject {try SharedWindow(URL(fileURLWithPath:"docs/v77-finite/v77-session.json"),record:1)}
        reject {try SharedWindow(preview,record:1)}
        precondition(total==119)
        print("Playback: \(total) DMA windows, byte integrity, raw lanes, calibrated pages and partial tail passed")
    }
}
