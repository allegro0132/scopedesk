import Foundation
import CryptoKit

/// The ring writer tests generate complete fixture streams with placeholder
/// table hashes. Reissue only their fixture headers with the corresponding
/// model ADC and calibration receipts. Never alter an input file.
@main enum StreamLevelsTest {
    static func attach(_ file:RingFile,_ plan:StreamFrontPlan,_ folder:URL) throws -> RingFile {
        var r=file.report
        guard r.origin=="fixture",let original=r.front,let digest=plan.table.sha256 else {throw SD200Plan.changed}
        let target=folder.appendingPathComponent(r.card+".pxstream")
        let side=folder.appendingPathComponent(r.card+"-front.json")
        let enc=JSONEncoder()
        enc.outputFormatting=r.pairedArm==nil ? [.sortedKeys]:[.sortedKeys,.withoutEscapingSlashes]
        try enc.encode(plan).write(to:side,options:.withoutOverwriting)
        r.front=RingFront(binding:original.binding,tableSHA256:digest,fields:original.fields)
        enc.outputFormatting=[.sortedKeys]
        let payload=try enc.encode(r)
        let prefix=r.layout.eight ? "SD200R06":r.layout.large ? "SD200R05":r.layout.turns ? "SD200R04":r.layout.bulk != nil ? "SD200R03":r.layout.doubleWindow ? "SD200R02":"SD200R01"
        var header=Data(prefix.utf8)
        withUnsafeBytes(of:UInt64(payload.count).littleEndian) {header.append(contentsOf:$0)}
        header.append(contentsOf:SHA256.hash(data:payload))
        header.append(payload)
        precondition(header.count<=16384)
        header.append(Data(count:16384-header.count))
        try FileManager.default.copyItem(at:file.url,to:target)
        let writer=try FileHandle(forWritingTo:target)
        try writer.write(contentsOf:header)
        try writer.close()
        return try RingFile.open(target,pairedMember:r.pairedArm != nil)
    }

    // Feed the virtual extension's actual CPU sideband to the workbench
    // with the archived DMA copies. The two paths differ only in proof.
    static func preview(_ file:RingFile,plan:StreamFrontPlan,proofs:URL) throws {
        let r=file.report
        guard r.normalInputClock else {return}
        let bytes=try Data(contentsOf:file.url)
        // A stored frame adds the two UInt64 receive counters after the
        // DMA payload. RingWriter.frameBytes covers the incoming data only.
        let stride=RingWriter.frameBytes+2*MemoryLayout<UInt64>.size
        precondition(bytes.count==16384+r.frames*stride)
        let live=try Data(contentsOf:proofs)
        let n=MemoryLayout<PXIeRingLiveClock>.size
        let proof=live.withUnsafeBytes {
            $0.loadUnaligned(fromByteOffset:(r.round-1)*n,as:PXIeRingLiveClock.self)
        }
        let position=try plan.archived(r).1
        guard let scale=StreamPreviewScale(plan,position,card:r.card,registryID:r.registryID,binding:plan.binding)
        else {throw ScopeError("virtual preview plan invalid")}
        precondition(n==56 && r.frames==2 && r.origin=="fixture")
        for missing in [true,false] {
            let m=SD200StreamMonitor(.stream(r.card,r.seconds,r.round,"front"))!
            m.useScales([scale])
            for i in 0..<r.frames {
                let base=16384+stride*i+PXIeRingWords*8
                let samples=bytes.subdata(in:base..<base+PXIeStreamWindowBytes)
                m.push(.init(name:r.card,index:i,target:RingReport.limit(r.seconds),
                             divisor:r.divisor,bytes:samples,previewClock:missing ? nil:StreamPreviewClock(proof)))
                guard let d=m.display().first else {throw ScopeError("virtual preview window missing")}
                let snap=SD200StreamMonitor.Receipt(d)
                guard snap.matches(r)==(i==r.frames-1) else {
                    throw ScopeError("receipt mismatch, round \(r.round) i \(i) raw \(missing)")
                }
                guard snap.index==i && (snap.estimates==nil)==missing && (snap.clock==nil)==missing else {
                    throw ScopeError("measurement mismatch, round \(r.round) i \(i) raw \(missing)")
                }
                if i==r.frames-1 {
                    let suffix=missing ? "raw-preview":"preview"
                    try JSONEncoder().encode(snap).write(to:file.url.appendingPathExtension(suffix),
                                                         options:.withoutOverwriting)
                }
            }
        }
    }

    // Exercise a real monitor update and a saved replay against the same
    // clock proof and simulated front end, including the second turn.
    static func bulkMonitor(_ source:URL,plan:StreamFrontPlan,into folder:URL) throws {
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let file=try attach(RingFile.open(source.appendingPathComponent("A.pxstream")),plan,folder)
        let r=file.report
        let sample=try Data(contentsOf:source.appendingPathComponent("monitor.fixture"))
        let n=MemoryLayout<PXIeRingLiveClock>.size
        guard let rate=r.layout.bulk,n==56,sample.count==n+PXIeStreamWindowBytes,r.normalInputClock,
              let scale=StreamPreviewScale(plan,try plan.archived(r).1,card:r.card,registryID:r.registryID,binding:plan.binding)
        else {throw SD200Plan.changed}
        let samples=Data(sample.dropFirst(n))
        let proof=sample.withUnsafeBytes {$0.loadUnaligned(as:PXIeRingLiveClock.self)}
        let action=SD200Action.stream(r.card,r.seconds,r.round,rate.token)
        let encoder=JSONEncoder()
        for missing in [false,true] {
            guard let monitor=SD200StreamMonitor(action) else {throw SD200Plan.changed}
            monitor.useScales([scale])
            monitor.push(.init(name:r.card,index:r.logicalWindows-1,target:r.layout.logicalLimit(r.seconds),
                               divisor:r.divisor,bytes:samples,previewClock:missing ? nil:StreamPreviewClock(proof)))
            guard let visible=monitor.display().first else {throw SD200Plan.changed}
            let receipt=SD200StreamMonitor.Receipt(visible)
            guard receipt.matches(r),(receipt.estimates==nil)==missing,(receipt.clock==nil)==missing
            else {throw ScopeError("bulk preview or scale mismatch")}
            let suffix=missing ? "raw-preview":"preview"
            try encoder.encode(receipt).write(to:file.url.appendingPathExtension(suffix),options:.withoutOverwriting)
        }
        let levels=try StreamLevels(file)
        try encoder.encode([levels]).write(to:file.url.appendingPathExtension("levels"),options:.withoutOverwriting)
        let record=try SD200Recording.open(file.url)
        guard record.hasScale,record.streamLevels==levels,record.pages==file.pages else {throw SD200Plan.changed}
        try encoder.encode(file.overview).write(to:file.url.appendingPathExtension("map"),options:.withoutOverwriting)
        let boundaries=file.overview.boundaryPages
        precondition(boundaries==(rate.large ? [274]:rate.turns ? [274,547]:[]))
        precondition(record.supportsStreamArrays && record.supportsStreamPairs && record.supportsStreamMean)
        for page in [1]+boundaries+[record.pages] {
            let codes=try record.frame(page:page,nominalClock:true)
            let mv=try record.frame(page:page,nominalClock:true,estimateMV:true)
            precondition(mv.unit==ScopeFrame.estimatedMV && codes.unit=="code" && mv.channels==codes.channels)
            precondition(codes.first==mv.first && codes.intervalS==mv.intervalS && mv.startS==codes.startS)
            let dt=Double(rate.divisor)/1.25e9
            precondition(codes.intervalS==dt && codes.startS==Double(codes.first)*dt)
            let pairs=try record.frame(page:page,nominalClock:true,streamPairs:true)
            precondition(pairs.first==2*codes.first && pairs.startS==codes.startS && pairs.intervalS==dt/2)
            precondition(ScopeFrame.streamPairDivisor(for:pairs.channels)==r.divisor)
            let mean=try record.frame(page:page,nominalClock:true,estimateMV:true,streamMean:5)
            precondition(mean.first*5==codes.first && mean.intervalS==dt*5)
            precondition(ScopeFrame.streamMeanSpec(for:mean.channels)?.divisor==r.divisor)
            precondition(mean.startS==Double(codes.first+2)*dt)
            for (i,channel) in mv.channels.enumerated() {
                let code=codes.values[channel]!,converted=mv.values[channel]!,lane=levels.scales[i%2]
                precondition(code.count==converted.count)
                for k in code.indices {
                    let wanted=Double(code[k])*lane.mvPerCode+lane.zeroMV
                    precondition(abs(Double(converted[k])-wanted)<0.001)
                }
            }
        }
        if rate.eight {
            let url=folder.appendingPathComponent("export.pxadc")
            let result=try SD200StreamArrays.export(record,to:url,fixture:true)
            precondition(result.cards.count==1 && result.cards[0].retainedGroups==r.groups)
            precondition(result.divisor==r.divisor && result.nominalIntervalNS*5==2*r.divisor)
        }
        print("Bulk replay",rate.token,r.logicalWindows,"views, boundary pages",boundaries,"preview and estimated levels checked")
    }

    static func main() throws {
        let bulkFiles=["--bulk-levels":["saved-bulk","saved-turn"],"--large-levels":["saved-large"],
                       "--eight-levels":["saved-eight"],"--fast-levels":["saved-fast"]]
        if CommandLine.arguments.count==5,let names=bulkFiles[CommandLine.arguments[1]] {
            let paths=CommandLine.arguments.dropFirst(2).map {URL(fileURLWithPath:$0)}
            let plan=try streamPlanFixtures(paths[0],bulk:true)[0]
            for name in names {
                try bulkMonitor(paths[1].appendingPathComponent(name),plan:plan,into:paths[2].appendingPathComponent(name))
            }
            return
        }
        if CommandLine.arguments.count==4,CommandLine.arguments[1]=="--wait" {
            let seconds=Int(CommandLine.arguments[2])!
            precondition([20,40].contains(seconds))
            return try edgeLevels(URL(fileURLWithPath:CommandLine.arguments[3]),seconds:seconds)
        }
        let paths=CommandLine.arguments.dropFirst().map {URL(fileURLWithPath:$0)}
        let fs=FileManager.default
        var checks=0,points=0
        func reject(_ test:() throws -> Void) {
            do {try test();preconditionFailure("corruption accepted at \(checks)")} catch {checks+=1}
        }
        let plans=try streamPlanFixtures(paths[0])
        func open(_ url:URL)throws -> SD200Recording {
            let item=try SD200Recording.open(url)
            precondition(!item.hasScale)
            reject { _=try item.frame(page:1,estimateMV:true) }
            return item
        }
        func check(_ url:URL) throws {
            let item=try SD200Recording.open(url)
            guard let first=item.streamFile else {throw SD200Plan.changed}
            if first.report.seconds==5 {
                precondition(first.report.divisor==500 && first.report.hasPairedColumns)
            }
            if RingReport.clockCheck(first.report.seconds) || first.report.normalInputClock {
                precondition(first.report.checkedInputClock && first.report.hasPairedColumns)
            }
            if !first.report.hasPairedColumns {
                reject { _=try StreamLevels.read(url) }
                for name in item.sections {
                    let view=try item.selecting(name)
                    guard let file=view.streamFile,let front=file.report.front,
                          view.streamLevels==nil,!view.hasScale else {throw SD200Plan.changed}
                    reject { _=try StreamLevels(file) }
                    reject { _=try view.frame(page:1,estimateMV:true) }
                    for page in 1...view.pages {
                        let raw=try view.frame(page:page,nominalClock:true)
                        let info=raw.metadata.details
                        precondition(raw.unit=="code" && info["streamInputLayout"]=="unknown")
                        precondition(info["frontRestored"]=="true" && info["tableSHA256"]==front.tableSHA256)
                        precondition(info["levelEstimate"]==nil && info["frontPlanSHA256"]==nil)
                        for j in 0..<4 {
                            precondition(info["tableInputL"+String(j)]==nil && info["tableMVPerCodeL"+String(j)]==nil)
                        }
                    }
                }
                return
            }
            let bundle=try StreamLevels.read(url)
            precondition(bundle.count==item.sections.count)
            for (idx,name) in item.sections.enumerated() {
                let view=try item.selecting(name)
                guard let level=view.streamLevels,let file=view.streamFile,view.hasScale,
                      level==bundle[idx],level.card==name,level.origin=="fixture",level.lanes.count==4,
                      !level.timebaseVerified,!level.voltageVerified,!level.physicalChannelsVerified
                else {throw SD200Plan.changed}
                for page in 1...view.pages {
                    let codes=try view.frame(page:page,nominalClock:true)
                    let mv=try view.frame(page:page,nominalClock:true,estimateMV:true)
                    precondition(mv.unit==ScopeFrame.estimatedMV && codes.unit=="code" && mv.channels==codes.channels)
                    precondition(codes.first==mv.first && codes.intervalS==mv.intervalS && mv.startS==codes.startS)
                    let tags=mv.metadata.details
                    let front=file.report.front!
                    let coupling=front.coupling
                    precondition((level.impedanceOhms ?? [1000000,1000000])==front.impedanceOhms)
                    precondition((level.bandwidthMHz ?? [level.bandMHz,level.bandMHz])==front.bandwidthMHz)
                    precondition((level.rangesMV ?? [level.rangeMV,level.rangeMV])==front.rangesMV)
                    precondition((level.bandsMHz ?? [level.bandMHz,level.bandMHz])==front.bandsMHz)
                    precondition(coupling==(level.coupling ?? ["DC","DC"]))
                    for input in 0...1 {
                        if front.split {
                            precondition(tags["requestedRangeMV"+String(input)]==String(front.rangesMV[input]))
                            precondition(tags["requestedRangeMV"]==nil)
                        }
                        precondition(tags["requestedBandwidthMHz"+String(input)]==String(front.bandwidthMHz[input]))
                        precondition(tags["requestedImpedanceOhms"+String(input)]==String(front.impedanceOhms[input]))
                        let key="coupling"+String(input)
                        precondition(tags[key]==coupling[input] && codes.metadata.details[key]==coupling[input])
                    }
                    precondition(tags["voltageVerified"]=="false" && tags["frontPlanSHA256"]==level.planSHA256 &&
                                 tags["tableSHA256"]==level.tableSHA256 && tags["card"]==level.card)
                    for (j,c) in mv.channels.enumerated() {
                        let scale=level.scales[j%2],result=mv.values[c]!,input=codes.values[c]!
                        precondition(level.lanes[j].input==j%2 && scale.columns==[j%2,j%2+2])
                        precondition(tags["streamInputLayout"]=="02_13" && tags["tableInputL"+String(j)]==String(j%2))
                        precondition(tags["tableMVPerCodeL"+String(j)]==String(scale.mvPerCode))
                        precondition(tags["tableZeroMVL"+String(j)]==String(scale.zeroMV))
                        precondition(input.count==result.count && input.count==mv.count)
                        for k in input.indices {precondition(abs(input[k]*scale.mvPerCode+scale.zeroMV-result[k])<1e-8)}
                        points+=input.count
                    }
                }
                let legacy=try file.page(1)
                reject { _=try level.estimatedPage(Array(legacy.columns.dropLast()),for:file) }
                var bad=legacy.columns
                bad[0][0] = -513
                reject { _=try level.estimatedPage(bad,for:file) }
                if bundle.count==2 {reject { _=try bundle[1-idx].estimatedPage(legacy.columns,for:file) }}
                let side=file.url.deletingLastPathComponent().appendingPathComponent(name+"-front.json")
                let saved=try Data(contentsOf:side)
                for key in ["binding","trim","table","front"] {
                    var doc=try JSONSerialization.jsonObject(with:saved) as! [String:Any]
                    doc[key]=nil
                    try JSONSerialization.data(withJSONObject:doc,options:[.sortedKeys]).write(to:side)
                    reject { _=try StreamLevels(file) }
                }
                try (saved+Data([10])).write(to:side)
                reject { _=try StreamLevels(file) }
                let backup=side.appendingPathExtension("saved")
                try saved.write(to:backup,options:.withoutOverwriting)
                try fs.removeItem(at:side)
                reject { _=try StreamLevels(file) }
                try fs.createSymbolicLink(at:side,withDestinationURL:backup)
                reject { _=try StreamLevels(file) }
                try fs.removeItem(at:side)
                try fs.moveItem(at:backup,to:side)
                let updated=try StreamLevels(file)
                precondition(updated==level)
            }
            let encoded=try DuoRecording.bytes(bundle)
            try encoded.write(to:url.appendingPathExtension("levels"),options:.withoutOverwriting)
        }
        let root=paths[3]
        try fs.createDirectory(at:root,withIntermediateDirectories:false)
        // Each number selects an independently generated front plan.
        // For pairs the listener uses the next plan in the fixture.
        let full=CommandLine.arguments.last=="--full-1250"
        let singles:[(String,Int)]=full ? []:[
            ("conditioned-4",0),("conditioned-16",1),("held-4",0),("held-5",0),("held-16",1),
            ("ac1-4",0),("ac2-16",1),("ac3-4",0),
            ("load1-16",4),("load2-4",5),("load3-16",6),
            ("split-4",9),("split-16",10)
        ]+(1...12).map {("changes-"+String($0),4)}
        let pairs:[(String,Int)]=CommandLine.arguments.last=="--singles" ? []:full ? [("time4",7),("time30",11)]:[
            ("short",2),("front",2),("brief",7),("loads",7),
            ("time4",7),("time16",7),("time20",7),("time150",7),("time30",11),("time120",11),("time300",7),
            ("time45",7),("time180",7),("time900",7)
        ]
        for (i,entry) in (singles+pairs).enumerated() {
            let (name,selection)=entry
            let folder=root.appendingPathComponent(name)
            try fs.createDirectory(at:folder,withIntermediateDirectories:false)
            if i<singles.count {
                let item=try open(paths[1].appendingPathComponent(name+"/A.pxstream"))
                let file=try attach(item.streamFile!,plans[selection],folder)
                let plan=plans[selection]
                guard let front=file.report.front else {throw SD200Plan.changed}
                var board=["ProbeVersion":plan.table.version,"PCICommand":0,"CalReady":1,"CalMatched":63,"CalRestored":1,
                           "TrimStage":6,"TrimReady":1,"TrimFailure":0,"TrimRestored":1,"TrimApplied":15,
                           "TrimBefore":15,"TrimAfter":15,"TrimFlags":0x6003,"TrimStatus":8,"TrimWrites":236,
                           "AnalogReady":1,"AnalogFlags":0x4003,"AnalogStage":6,"AnalogFrames":7,
                           "AnalogFailure":0,"AnalogReturned":1,"AnalogMask0":3,"AnalogMask1":12]
                if front.split {
                    board["AnalogSweep"]=front.presetKey
                    for j in 0...1 {
                        board["AnalogRange"+String(j)+"MV"]=front.rangesMV[j]
                        board["AnalogBandwidth"+String(j)+"MHz"]=front.bandsMHz[j]
                    }
                } else {
                    board["AnalogRangeMV"]=front.rangeMV
                    board["AnalogBandwidthMHz"]=front.bandMHz
                }
                board.merge(front.fields){_,v in v}
                try plan.checkPrevious(file.report,board:board)
                for bit in [0,16,24,25,26,27] {
                    var altered=board
                    altered["RingFrontKey"]=board["RingFrontKey"]! ^ (1<<bit)
                    reject {try plan.checkPrevious(file.report,board:altered)}
                }
                for field in ["ProbeVersion","RingFrontReturned","RingFrontCap0","RingFrontOffset1"] {
                    var altered=board
                    altered.removeValue(forKey:field)
                    reject {try plan.checkPrevious(file.report,board:altered)}
                }
                try check(file.url)
                if name.hasPrefix("changes-") {
                    try preview(file,plan:plan,proofs:paths[1].appendingPathComponent("changes.bin.preview"))
                }
                for plan in plans where plan != plans[selection] {
                    reject { _=try plan.archived(file.report) }
                }
            } else {
                let item=try open(paths[2].appendingPathComponent(name+"/AB.pxduo"))
                guard case .duo(let pair,0,_,_,_)=item else {throw SD200Plan.changed}
                let selected=selection
                let a=try attach(pair.a,plans[selected],folder),b=try attach(pair.b,plans[selected+1],folder)
                for other in plans where other != plans[selected] {reject {_=try other.archived(a.report)}}
                for other in plans where other != plans[selected+1] {reject {_=try other.archived(b.report)}}
                let all=try DuoRecording.publish(folder,expected:DuoRecording.build(a,b))
                try check(all.url)
                let side=folder.appendingPathComponent("B-front.json")
                let saved=try Data(contentsOf:side)
                try Data(contentsOf:folder.appendingPathComponent("A-front.json")).write(to:side)
                reject { _=try StreamLevels.both(all) }
                let raw=try open(all.url)
                let other=try raw.selecting("B")
                precondition(!other.hasScale)
                try saved.write(to:side)
            }
        }
        print("Stream scale: \(points) page samples, \(checks) mismatched plans, states and inputs rejected")
    }
}
