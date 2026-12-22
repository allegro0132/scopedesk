import Foundation

// Standalone offline test for the complete 2.5 GS/s candidate layout.
// The synthetic direct-DMA fixture never leaves the private test directory.
@main struct BufferToneTests {
    static func expected(_ input:Int, _ mhz:Int) -> [Double] {
        let phase=Double.pi*Double(input)/8
        let amplitude=Double(input==0 ? 311:193)
        return (0..<250).map { sample in
            let radians=Double(sample*mhz)*2*Double.pi/2500+phase
            return (amplitude*sin(radians)).rounded()
        }
    }

    static func verify(_ file:ManualFile, mask:Int, segment:Int) throws -> Int {
        let item=SD200Recording.manual(file,segment),event=file.records[segment]
        let impedance=(0..<2).map { mask & (1 << $0) != 0 ? 50:1_000_000 }
        let band=impedance.map { $0==50 ? 500:300 }
        guard let levels=file.levels else {throw ManualReport.invalid}
        // A uniform high-Z preset is encoded without per-input overrides.
        precondition((levels.impedanceOhms ?? [1_000_000,1_000_000])==impedance)
        precondition((levels.bandwidthMHz ?? [levels.bandMHz,levels.bandMHz])==band)
        precondition((levels.impedanceOhms==nil && levels.bandwidthMHz==nil)==(mask==0))
        precondition(item.supportsPairs && item.supportsNominalClock)
        let signals=(0...1).map { expected($0,segment==0 ? 10:band[$0]) }
        let tick=1/2.5e9
        var cursor=0
        for page in 1...item.pages {
            try autoreleasepool {
                let frame=try item.frame(page:page,previewPairs:true,nominalClock:true)
                let details=frame.metadata.details
                precondition(details["layout"]=="candidate01_23" && details["orderVerified"]=="false")
                precondition(details["physicalChannelsVerified"]=="false" && details["timebaseVerified"]=="false")
                precondition(frame.metadata.record==segment+1 && frame.metadata.records==2)
                precondition(frame.first==cursor && frame.channels.count==2 && frame.count>0)
                precondition(frame.intervalS==tick)
                let lead=event.origin.before*2-cursor
                precondition(details["referenceIndex"]==String(lead) && abs(frame.startS!+Double(lead)*tick)<1e-15)
                let scaled=page==item.focus ? try item.frame(page:page,previewPairs:true,nominalClock:true,estimateMV:true):nil
                let reference=item.bufferReference(in:frame,page:page)
                precondition(reference==(page==item.focus ? lead:nil))
                if let scaled {
                    precondition(item.bufferReference(in:scaled,page:page)==lead)
                    let raw=try item.frame(page:page)
                    precondition(item.bufferReference(in:raw,page:page)==nil)
                    for span in FullRateSpan.allCases {
                        let view=span.window(reference:lead,count:frame.count)!
                        let seconds=Double(view.upperBound-1-view.lowerBound)*frame.intervalS!
                        precondition(abs(seconds-Double(span.rawValue)*1e-9)<1e-15)
                        precondition(view.contains(lead) && lead-view.lowerBound==span.intervals/2)
                    }
                }
                for input in 0...1 {
                    precondition(details["requestedBandwidthMHz\(input)"]==String(band[input]))
                    precondition(details["requestedImpedanceOhms\(input)"]==String(impedance[input]))
                    let values=frame.values[frame.channels[input]]!
                    let pattern=signals[input]
                    let start=(event.first*2+cursor)%pattern.count
                    for i in values.indices {
                        let code=pattern[(start+i)%pattern.count]
                        precondition(values[i]==code,"Buffer mismatch at \(mask)/\(segment)/\(input)/\(cursor+i)")
                    }
                    if let scaled {
                        let samples=scaled.values[scaled.channels[input]]!
                        let scale=levels.scales[input]
                        precondition(samples.count==values.count && scaled.unit==ScopeFrame.estimatedMV)
                        for i in values.indices {
                            let mv=values[i]*scale.mvPerCode+scale.zeroMV
                            precondition(abs(mv-samples[i])<1e-9)
                        }
                    }
                }
                cursor+=frame.count
            }
        }
        precondition(cursor==FullAnalogRecord.groups*2)
        return cursor*2
    }

    // Check the live decoder independently of the file reader. An invalid
    // response must terminally fail this audit, even if a valid copy follows.
    static func damaged(_ source:ManualSource, _ data:Data, _ offset:Int) throws {
        let stride=7_040_256+448
        let payload=128+320
        func page(_ n:Int) -> Data {
            let short=16_640+448
            let start=n==1 ? offset:offset+short+(n-2)*stride
            return data.subdata(in:start..<(start+(n==1 ? short:stride)))
        }
        // Page version and marker, frame version, input key, read/length,
        // direction, aligned code, seam, tail, incomplete payload, descriptor and grant.
        let cases=[(1,0),(1,4),(1,128),(1,96),(2,168),(2,172),(2,184),
                   (2,payload+128),(3,payload+1),(4,payload+895),(3,-1),
                   (2,128+64+128+15*8),(2,128+64+128+15*8+4),(1,-1),(2,-2)]
        for (index,at) in cases {
            var audit=try source.audit(replay:false)
            for p in 1..<index {try audit.accept(page(p))}
            let valid=page(index)
            var broken=valid
            if at == -2 {broken.append(0)} else if at<0 {broken.removeLast()} else {broken[at]^=1}
            do {try audit.accept(broken);preconditionFailure("corrupt Buffer page \(index):\(at)")} catch {}
            do {try audit.accept(valid);preconditionFailure("accepted after failure")} catch {}
        }
        var duplicate=try source.audit(replay:false)
        try duplicate.accept(page(1))
        do {try duplicate.accept(page(1));preconditionFailure("duplicate witness")} catch {}
        do {_ = try duplicate.result();preconditionFailure("partial publication")} catch {}
    }

    static func boundaries() {
        let length=FullAnalogFile.pageSize*2
        for span in FullRateSpan.allCases {
            precondition(span.window(reference:-1,count:length)==nil)
            precondition(span.window(reference:length,count:length)==nil)
            precondition(span.window(reference:0,count:span.intervals)==nil)
            precondition(span.window(reference:0,count:span.samples)==0..<span.samples)
            precondition(span.window(reference:Int.max,count:Int.max)==nil)
            for origin in InputOrigin.allCases {
                let reference=2*origin.before%length
                let view=span.window(reference:reference,count:length)!
                precondition(view.contains(reference) && view.lowerBound>=0 && view.upperBound<=length)
                precondition(view.count==span.samples && (view.count-1)*2==span.rawValue*5)
                if origin == .half && span.rawValue>40 {
                    precondition(view.upperBound==length && length-reference==64)
                } else {
                    precondition(view.lowerBound+span.intervals/2==reference)
                }
            }
        }
    }

    static func captureProfile(_ table:CalibrationReport,_ trim:TomicTrimReport,_ front:AnalogReport) throws {
        let plan=StreamFrontPlan(binding:0x111,table:table,trim:trim,front:front)
        var row=["ProbeVersion":table.version,"PCICommand":0]
        for fields in [table.published,trim.published,front.published] {
            precondition(!fields.isEmpty)
            row.merge(fields) { _,_ in preconditionFailure("Duplicated field") }
        }
        let profile=try plan.captureProfile("A",table.registryID,binding:0x111,row:row)
        precondition(profile.sha256==table.sha256 && profile.card=="A")
        for binding:UInt64? in [nil,0,0x112] {
            precondition((try? plan.captureProfile("A",table.registryID,binding:binding,row:row))==nil)
        }
        precondition((try? plan.captureProfile("B",table.registryID,binding:0x111,row:row))==nil)
        precondition((try? plan.captureProfile("A","0xabcd",binding:0x111,row:row))==nil)
        for (field,value) in row {
            for alternative:Int? in [nil,value ^ 1] {
                var bad=row
                bad[field]=alternative
                precondition((try? plan.captureProfile("A",table.registryID,binding:0x111,row:bad))==nil,field)
            }
        }
        print("Front snapshot validated, rejected",row.count*2+5,"changed identities, bindings and fields")
    }

    static func main() throws {
        boundaries()
        if CommandLine.arguments.dropFirst().first=="--disconnected" {
            return try BufferResponseTests.history(Array(CommandLine.arguments.dropFirst(2)))
        }
        try BufferResponseTests.analysis()
        if CommandLine.arguments.dropFirst().elementsEqual(["--analysis"]) {return}
        let fm=FileManager.default
        let dir=fm.temporaryDirectory.appendingPathComponent("BufferTone-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:dir,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? fm.removeItem(at:dir)}
        guard let data=try FileHandle.standardInput.readToEnd() else {throw ManualReport.invalid}
        var offset=0,checked=0
        func words(_ n:Int) -> [UInt64] {
            defer {offset+=n*8}
            return FullAnalogAudit.words(data,offset,n)
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
        let base=TomicProfile(table,card:"A",registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:base,meta:words(16))
        let profile=base.qualified(TomicFrontPreset(rangeMV:1000,bandMHz:300)!)!
        let series=CommandLine.arguments.dropFirst().elementsEqual(["--series"])
        let masks=series ? [3,1,2,0]:[3,1]
        for (index,mask) in masks.enumerated() {
            let front=try AnalogReport(test:.front,profile:profile,meta:words(16),words:words(PXIeAnalogBytes/8))
            if index==0 {try captureProfile(table,trim,front)}
            let source=ManualSource(source:"directDMA",table:table,front:front,trim:trim,
                                    bindings:["0x111","0x112"],receipt:words(PXIeManualWords))
            let url=dir.appendingPathComponent("mask-\(mask).fixture")
            var pages=0,done=false
            let expected=8
            let monitor=FullReadMonitor(card:"A",entry:456,depth:.two,layout:.pair)!
            let key=Int(source.receipt[2]&0xffff_ffff),version=table.version
            let round=series ? index+1:1
            precondition(source.captureRound?.number==round)
            precondition(ManualReport.accepts(8,version:version,key:key,depth:.two))
            precondition(!ManualReport.accepts(88,version:version,key:key,depth:.two))
            precondition(ManualReport.accepts(88,version:287,key:key,depth:.two))
            precondition(!ManualReport.accepts(8,version:287,key:key,depth:.two))
            precondition(!ManualReport.accepts(88,version:281,key:key,depth:.two))
            precondition(!ManualReport.accepts(1_378,version:version,key:key,depth:.two))
            precondition(ManualReport.accepts(1_378,version:281,key:key,depth:.two))
            let row=ManualReport.publication(key:key,range:1000,polls:1,elapsed:1000,
                                             transfers:expected,round:round,receiver:0x3c076)
            precondition(["InputFrames","InputPages","InputTransfers"].allSatisfy {row[$0]==expected})
            precondition(row["ManualRound"]==round && row["InputKey"]==key)
            if index==0 {try damaged(source,data,offset)}
            let records=try source.audit(replay:false).records
            var plots=0
            func checkProgress() {
                let state=monitor.snapshot()!
                precondition(state.pages==pages && state.totalPages==expected && state.records==2)
                let completed=pages/4
                precondition((state.plot?.number ?? 0)==completed)
                if let plot=state.plot,plot.number>plots {
                    plots+=1
                    let reference=2*records[completed-1].first+2*plot.referenceGroup
                    let delta=FullReadMonitor.Plot.span.intervals/2
                    precondition(plot.samples.count==51)
                    for input in 0...1 {
                        let tone=completed==1 ? 10:(mask & (1<<input) != 0 ? 500:300)
                        let expected=Self.expected(input,tone)
                        for (i,pair) in plot.samples.enumerated() {
                            precondition(Double(pair[input])==expected[(reference-delta+i)%expected.count])
                        }
                    }
                    precondition(plot.record.count==FullAnalogRecord.groups && plot.detail.count==PXIeRecordPoints)
                    precondition(plot.record.bins.count==256 && plot.detail.bins.count==256)
                }
            }
            let summary=try ManualFile.write(to:url,source:source,preview:monitor,read:{ page in
                checkProgress()
                pages+=1
                precondition(pages==page && !done)
                let size=448+((page-1)%4==0 ? 16_640:7_040_256)
                defer {offset+=size}
                return data.subdata(in:offset..<(offset+size))
            },commit:{checkProgress();precondition(pages==expected && !done);done=true})
            let file=try ManualFile.open(url)
            precondition(done && plots==2 && file.report==summary && file.records.count==2)
            precondition(file.source.captureRound?.number==round)
            precondition(summary.pages==8 && summary.seams==4 && summary.anchors==2 && summary.splitWindows==0 &&
                         summary.physicalReads==8 && summary.retainedBytes==42_238_976)
            for segment in 0...1 {checked+=try verify(file,mask:mask,segment:segment)}
            if series {
                try BufferResponseTests.compare(file,mask:mask)
                if mask==0 {try BufferResponseTests.replacedDuringRead(file,privateDirectory:dir)}
            }
        }
        precondition(offset==data.count && checked==21_119_488*masks.count)
        print("Six reference spans, four pretrigger positions, both 51-sample previews verified")
        print("Synthetic Buffer, \(checked) codes verified at 10/300/500 MHz, 0.4 ns, \(masks.count) loads, two segments, raw and estimated mV, all pages monitored and 16 damaged inputs refused")
    }
}
