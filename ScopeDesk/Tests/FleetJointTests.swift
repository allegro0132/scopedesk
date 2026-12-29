import Foundation

enum FleetJointTests {
    static func reject(_ f:()throws->Void,line:Int = #line) {
        do {try f();fatalError("Unexpected shared capture acceptance \(line)")} catch {}
    }
    static func run(_ root:URL) throws {
        try run(root,blocks:false)
        let bulk=root.appendingPathComponent("blocks")
        try run(bulk,blocks:true)
        for name in ["shared.pxgroup","three/shared.pxgroup"] {
            guard case .buffer(let legacy)=try FleetArchive.open(root.appendingPathComponent(name)),
                  case .buffer(let blocks)=try FleetArchive.open(bulk.appendingPathComponent(name)) else {
                fatalError("Missing shared Buffer")
            }
            precondition(legacy.tracks.map {$0.report.dataSHA256}==blocks.tracks.map {$0.report.dataSHA256})
        }
    }
    private static func run(_ root:URL,blocks:Bool) throws {
        let data=try Data(contentsOf:root.appendingPathComponent("shared.bin"),options:.mappedIfSafe)
        let next=try Data(contentsOf:root.appendingPathComponent("receiver.bin"),options:.mappedIfSafe)
        try run(root,first:data,second:nil,blocks:blocks)
        let three=root.appendingPathComponent("three")
        try FileManager.default.createDirectory(at:three,withIntermediateDirectories:false)
        try run(three,first:data,second:next,blocks:blocks)
    }
    private static func run(_ root:URL,first:Data,second:Data?,blocks:Bool) throws {
        let frames=blocks ? 120:1378
        let ports=second==nil ? [9,0]:[9,0,7]
        // The transmitter was run twice with the same analog and clock
        // model. Require the two binary source records to match in full.
        if let second {precondition(first.count==second.count)}
        func bytes(_ i:Int)->Data {i==2 ? second!:first}
        func slot(_ i:Int)->Int {i==0 ? 0:1}
        let ids=ports.enumerated().map {i,port in
            FleetBinding(switchID:77,controller:78,port:port,registryID:UInt64(456+i),
                         serviceID:UInt64(310+i),bdf:"\(i+35):0:0")
        }
        let edge=FleetPlan.Edge(input:1,rising:false)
        var members=ids.map {FleetPlan.Member(id:$0)}
        members[0].edge=edge
        members.swapAt(0,1)
        let plan=FleetPlan(id:UUID(),name:"Simulation - Buffer",members:members,
                           timing:.sharedStart,source:ids[0],buffer:.init(segments:2,analog:true))
        var cursor=0
        let frontBytes=144+PXIeAnalogBytes+CalibrationReport.bytes+128
        func front(_ i:Int,_ input:Data?=nil) throws -> StreamFrontPlan {
            let id=ids[i],name=i==0 ? "A":"B"
            let start=cursor+slot(i)*frontBytes,data=input ?? bytes(i)
            func words(_ offset:Int,_ count:Int)->[UInt64] {FullAnalogAudit.words(data,start+offset,count)}
            let cal=144+PXIeAnalogBytes,end=cal+CalibrationReport.bytes
            let table=data.subdata(in:start+cal..<start+end)
            var meta=[UInt64(PXIeStampAPI),id.registryID,0,16384,UInt64(CalibrationReport.bytes),8,50000,7,63,23,0,0,0,0,0,0]
            for (j,r) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
                meta[10+j]=UInt64(table[r].reduce(UInt16(0),{$0 &+ UInt16($1)}))*65537
            }
            let report=try CalibrationReport(card:name,entry:id.registryID,meta:meta) {k,n in
                words(cal+(k-PXIeCalibrationFirst)*n,n/8)
            }
            let pair=words(0,2)
            let preset=TomicFrontPreset(rangeMV:Int(pair[0]),bandMHz:Int(pair[1]))!
            let p=TomicProfile(report,card:name,registryID:report.registryID)!.qualified(preset)!
            let f=try AnalogReport(test:.front,profile:p,meta:words(16,16),words:words(144,PXIeAnalogBytes/8))
            let trim=try TomicTrimReport(profile:p,meta:words(end,16))
            return StreamFrontPlan(binding:id.serviceID,table:report,trim:trim,front:f)
        }
        if ids.count==2 {
            let fixture=try Data(contentsOf:root.appendingPathComponent("dual.bin"),options:.mappedIfSafe)
            var test=plan
            test.members[1].edge = .zero
            let bench=try FleetJoint(test,ids.indices.map {try front($0,fixture)},blocks:blocks)
            let step=PXIeFullBytes+BufferTiming.size
            let stride=8*bench.words+step*bench.pages+128
            func at(_ i:Int)->Int {2*frontBytes+stride*i}
            precondition(fixture.count==at(2))
            let headers=ids.indices.map {FullAnalogAudit.words(fixture,at($0),bench.words)}
            for i in ids.indices {try bench.stepHeader(i,Array(headers[i].prefix(16)),headers[i])}
            try bench.stepHeader(1,Array(headers[1].prefix(16)),headers[1],preview:true)
            var unmaps=[Int](),phases=[[Int]]()
            let traces=ids.map {BufferTiming.Trace($0,blocks:blocks,collect:true)}
            let proof=try bench.measure(headers,traces:traces,verify:{p in
                phases.append(p.map {$0["JointPhase"]!})
            },transfer:{i,cmd,seq,n in
                if n==0 {
                    precondition(cmd==bench.begin+2 && seq==107 && unmaps==[0,1])
                    return (FullAnalogAudit.words(fixture,at(i+1)-128,16),Data())
                }
                precondition(cmd==bench.begin+1 && n==PXIeFullBytes)
                let offset=at(i)+8*bench.words+step*Int(seq-1)
                let page=fixture.subdata(in:offset..<offset+n)
                let trace=fixture.subdata(in:offset+n..<offset+step)
                if seq==1 && i==1 {
                    for k in [0,1,2,3,4,5,6,7,8,9,10,95,99] {
                        var d=trace
                        for j in 0..<8 {d[k*8+j]=255}
                        reject {try BufferTiming.Trace(ids[1],blocks:blocks).append(page,trace:d,page:1)}
                    }
                    reject {try BufferTiming.Trace(ids[1],blocks:!blocks).append(page,trace:trace,page:1)}
                    reject {try BufferTiming.Trace(ids[0],blocks:blocks).append(page,trace:trace,page:1)}
                }
                try traces[i].append(page,trace:trace,page:Int(seq))
                return (FullAnalogAudit.words(page,0,16),page)
            },unmap:{i in unmaps.append(i)})
            precondition(proof.transfers.transfers==[frames,frames] && proof.transfers.overlappingPairs==frames)
            precondition(proof.transfers.blockTransfers==(blocks ? [84,84]:[0,0]))
            precondition(proof.transfers.waitedSeeks==[1,1])
            precondition(proof.intervalDifferenceTicks==0 && proof.transfers.overlapUS>0)
            precondition(proof.counters.map(\.count)==[frames,frames] && proof.counters[0][0][6]==1)
            try JSONEncoder().encode(proof).write(to:root.appendingPathComponent("counters.json"))
            precondition(phases==[[2,2],[3,3],[4,3],[4,4]])
            print("Buffer timing: C++ step, \(frames*2) TTC windows, corrupt timings and Swift commits passed")
        }
        for count in 0...2 {
            let setup=try FleetJoint(plan,ids.indices.map {try front($0)},blocks:blocks)
            precondition(setup.choice.key==515 && setup.words==144 && setup.pages==106)
            for i in ids.indices {
                let route=PXIeFleetJointRequest(2,UInt32(ports[i]),9,UInt32(ids.count))
                precondition(setup.requests[i].route==route)
            }
            if let second {
                precondition(first[cursor..<cursor+frontBytes]==second[cursor..<cursor+frontBytes])
            }
            cursor+=2*frontBytes
            let body=count==2 ? setup.pages*PXIeFullBytes+16*8:0
            let stride=setup.words*8+body
            let rows=ids.indices.map {FullAnalogAudit.words(bytes($0),cursor+slot($0)*stride,setup.words)}
            if let second {
                precondition(first[cursor..<cursor+stride]==second[cursor..<cursor+stride])
                precondition(rows[2][78]>rows[1][91])
                var overlap=rows
                overlap.swapAt(1,2)
                // Each receiver is individually valid, but in reverse order
                // the second event DMA overlaps the first one's grant.
                var reversed=plan
                reversed.members.swapAt(0,2)
                let swapped=[setup.fronts[0],setup.fronts[2],setup.fronts[1]]
                let wrong=try FleetJoint(reversed,swapped,blocks:blocks)
                let witnesses=wrong.ids.indices.map {i in
                    FleetBuffer.Witness(id:wrong.ids[i],planID:plan.id,front:swapped[i],receipt:overlap[i],round:1,blockReadout:blocks ? true:nil)
                }
                reject {_=try FleetJoint.Evidence(reversed,witnesses,replay:false,allowExpiry:true)}
            }
            for i in ids.indices {
                try setup.header(i,Array(rows[i].prefix(16)),rows[i])
                reject {try setup.header(i,Array(rows[(i+1)%ids.count].prefix(16)),rows[i])}
                if i>0 {
                    var preview=rows[i]
                    for j in 80..<96 {preview[j]=0}
                    try setup.preview(i,preview)
                }
            }
            var reads=0,closed=[Int](),committed=[Int](),checks=0
            var last=[UInt64]()
            let group=try setup.receive(rows,verify:{published in
                precondition(published.count==ids.count && published[0]["JointChoice"]==515)
                precondition(published.dropFirst().allSatisfy {$0["JointChoice"]==0})
                for i in ids.indices {
                    precondition(published[i]["JointInputCount"]==count)
                    precondition(published[i]["JointPhase"]==(count<2 || committed.contains(i) ? 4:2))
                }
                checks+=1
            },transfer:{i,cmd,sequence,n in
                precondition(count==2 && i==committed.count)
                if n==0 {
                    precondition(closed.last==i && cmd==setup.begin+2 && sequence==107)
                    precondition(last[9]==1)
                    last[9]=2
                    let ack=FullAnalogAudit.words(bytes(i),cursor+(slot(i)+1)*stride-16*8,16)
                    precondition(ack==last)
                    committed.append(i)
                    return (ack,Data())
                }
                precondition(n==PXIeFullBytes && cmd==setup.begin+1 && sequence==1+reads%106 && closed.count==i)
                reads+=1
                let k=cursor+slot(i)*stride+setup.words*8+Int(sequence-1)*n
                let page=bytes(i).subdata(in:k..<k+n)
                last=FullAnalogAudit.words(page,0,16)
                return (last,page)
            },unmap:{i in closed.append(i)},progress:{i,p,total in
                precondition(total==106 && p+106*i==reads)
            })
            if ids.count==2 {
                func parallel(_ issue:Int)throws {
                    let signals=[DispatchSemaphore(value:0),DispatchSemaphore(value:0)]
                    var progress=[0,0],unmapped=[Int](),commits=[Int](),phases=[[Int]]()
                    defer {
                        precondition(unmapped==[0,1])
                        if issue != 0 {precondition(commits.isEmpty)}
                    }
                    let result=try setup.receive(rows,parallel:true,verify:{fields in
                        let journal=fields.map {$0["JointPhase"]!}
                        phases.append(journal)
                        if journal==[3,3] {
                            precondition(unmapped==[0,1] && commits.isEmpty)
                            for p in fields {
                                precondition(p["JointPages"]==106 && p["JointFrames"]==frames &&
                                             p["JointReady"]==0 && p["JointRestored"]==1)
                            }
                            if issue==3 {throw ScopeError("Peer receipt mismatch")}
                        }
                    },transfer:{i,method,seq,n in
                        precondition(count==2)
                        if n==0 {
                            precondition(unmapped==[0,1] && progress==[106,106] && commits.count==i)
                            precondition(seq==107 && method==setup.begin+2)
                            commits.append(i)
                            return (FullAnalogAudit.words(first,cursor+(i+1)*stride-16*8,16),Data())
                        }
                        precondition(n==PXIeFullBytes && method==setup.begin+1 && unmapped.isEmpty)
                        if seq==1 {
                            // Neither first page can finish until the other has started.
                            signals[i].signal()
                            precondition(signals[1-i].wait(timeout:.now()+3) == .success)
                        }
                        let offset=cursor+i*stride+setup.words*8+Int(seq-1)*n
                        let bytes=first.subdata(in:offset..<offset+n)
                        var header=FullAnalogAudit.words(bytes,0,16)
                        if issue==1 && i==1 && seq==3 {header[0]^=1}
                        return (header,bytes)
                    },unmap:{i in
                        unmapped.append(i)
                        if issue==2 && i==0 {throw ScopeError("Unmap failed")}
                    },progress:{i,page,total in
                        precondition(page==progress[i]+1 && total==106)
                        progress[i]=page
                    })
                    precondition(issue==0)
                    if count<2 {
                        precondition(result==nil && commits.isEmpty && phases==[[4,4]])
                    } else {
                        precondition(commits==[0,1] && phases==[[2,2],[3,3],[4,3],[4,4]])
                        precondition(result?.tracks.map(\.retained)==group?.tracks.map(\.retained))
                        precondition(result?.clock==group?.clock)
                    }
                }
                try parallel(0)
                if count==2 {
                    for issue in 1...3 {reject {try parallel(issue)}}
                    print("Dual Buffer: first calls overlapped, 212 pages verified and committed. Three failed groups withheld.")
                }
            } else {
                reject {
                    _=try setup.receive(rows,parallel:true,verify:{_ in fatalError()},
                         transfer:{_,_,_,_ in fatalError()},unmap:{_ in fatalError()},progress:{_,_,_ in fatalError()})
                }
            }
            cursor+=stride*2
            precondition(closed==Array(ids.indices) && checks==committed.count+1)
            if count<2 {
                precondition(group==nil && reads==0 && committed.isEmpty)
                continue
            }
            guard let group else {fatalError("Missing shared group")}
            precondition(reads==106*ids.count && committed==Array(ids.indices))
            let records=group.tracks.map(\.witness)
            reject {_=try FleetBuffer(plan:plan,tracks:[group.tracks[0]])}
            reject {_=try FleetJoint.Evidence(plan,Array(records.reversed()),replay:true)}
            var changed=plan
            changed.members[1].edge?.rising=true
            reject {_=try FleetJoint.Evidence(changed,records,replay:true)}
            var mismatch=rows[1]
            mismatch[91]=rows[0][22]+1
            let bad=FleetBuffer.Witness(id:ids[1],planID:plan.id,front:setup.fronts[1],receipt:mismatch,round:1,blockReadout:blocks ? true:nil)
            var damaged=records
            damaged[1]=FleetBuffer.Witness(id:ids[1],planID:plan.id,front:setup.fronts[1],
                receipt:rows[1],round:1,blockReadout:blocks ? nil:true)
            reject {_=try FleetJoint.Evidence(plan,damaged,replay:true)}
            damaged[1]=bad
            reject {_=try FleetJoint.Evidence(plan,damaged,replay:true)}
            let url=root.appendingPathComponent("shared.pxgroup")
            try group.export(url)
            guard case .buffer(let replay)=try FleetArchive.open(url) else {fatalError("Wrong recording")}
            precondition(replay.plan==plan && replay.tracks.map(\.id)==ids && replay.missing.isEmpty)
            precondition(replay.clock?.intervalCount==1 && replay.clock?.members.map(\.port)==ports)
            precondition(replay.clock==group.clock && replay.clock?.samplePhaseVerified==false)
            let inputs=Dictionary(uniqueKeysWithValues:ids.map {($0,$0==ids[0] ? 1:0)})
            if ids.count==3 {try toneChecks(replay,ids,root)}
            reject {_=try FleetDeskew(.buffer(replay,2),inputs:inputs)}
            reject {_=try FleetDeskew(.buffer(replay,1),inputs:[ids[0]:0,ids[1]:0])}
            for segment in 0...1 {
                let alignment=try FleetDeskew(.buffer(replay,segment),inputs:inputs)
                let delay=alignment.lanes[1].delay
                precondition(abs(delay-2.375)<0.003 && alignment.periodPS==400,"Delay = \(delay)")
                let a=try alignment.page(0,start:65408,count:4096)
                let b=try alignment.page(1,start:65408,count:4096)
                let rms=sqrt(zip(a,b).map {($0-$1)*($0-$1)}.reduce(0,+)/Double(a.count))
                precondition(rms<0.7,"RMS = \(rms)")
                let source=FleetDeskew.Source.buffer(replay,segment)
                let raw=try source.original(inputs,page:source.preferredPage)
                let corrected=try alignment.aligned(Set(ids),page:source.preferredPage)
                let names=Array(["P9Pair23","P0Pair01","P7Pair01"].prefix(ids.count))
                precondition(raw.channels==names && raw.channels==corrected.channels)
                if ids.count==3 {
                    let third=alignment.lanes[2].delay
                    precondition(abs(third+3.625)<0.003)
                    let chosen:Set=[ids[0],ids[2]]
                    let subset=try FleetDeskew(source,inputs:[ids[0]:1,ids[2]:0],including:chosen)
                    let selected=try subset.aligned(chosen,page:source.preferredPage)
                    precondition(selected.channels==[names[0],names[2]] &&
                                 selected.values[names[2]]==corrected.values[names[2]])
                    print("Third full-rate module segment \(segment+1) delay \(third) Sa")
                }
                precondition(raw.first==corrected.first && raw.intervalS==4e-10 && raw.startS==corrected.startS)
                precondition(raw.startS!<0 && raw.startS!+Double(raw.count)*4e-10>0)
                precondition(corrected.metadata.record==segment+1 && corrected.metadata.details["hardwarePhaseVerified"]=="false")
                precondition(corrected.values[raw.channels[0]]==raw.values[raw.channels[0]])
                precondition(corrected.values[raw.channels[1]] != raw.values[raw.channels[1]])
                reject {_=try source.original(inputs,page:source.pages)}
                reject {_=try alignment.aligned([ids[1]],page:0)}
                if segment==0 {
                    for frame in [raw,corrected] {
                        let clipped=try frame.slice(100..<250)
                        let name=frame.metadata.details["moduleGroupView"]!
                        let path=root.appendingPathComponent(name+".csv")
                        let content=clipped.csv()
                        try content.write(to:path,options:.withoutOverwriting)
                        let header=try ScopeFrame.csvHeader(path)
                        precondition(header.hasPrefix("nominal_time_s,P9Pair23_"+name+",P0Pair01_"+name))
                        let loaded=try ScopeFrame.exportedCSV(path,header:header,first:0,limit:150,raw:false)
                        precondition(loaded.values==clipped.values && loaded.intervalS==4e-10 && loaded.nominalClock)
                        precondition(loaded.metadata.details["moduleGroupView"]==name && loaded.metadata.details["commonStart"]==nil)
                        if frame.metadata.details["encoding"]=="fractionalCode" {
                            reject {_=try ScopeFrame.exportedCSV(path,header:header,first:0,limit:100,raw:true)}
                        }
                    }
                }
                if segment==1 {
                    let derived=try alignment.export(root.appendingPathComponent("full-rate.pxalign"))
                    precondition(derived.firstSampleSinceArm==nil && derived.segment==2 && derived.layout=="01_23")
                    precondition(derived.files.count==ids.count && derived.sourceDataSHA256==replay.tracks.map {$0.report.dataSHA256[1]})
                }
                print("Full-rate shared segment \(segment+1) delay \(delay) Sa, \(rms) code RMS")
            }
            for i in ids.indices {
                precondition(replay.tracks[i].report==group.tracks[i].report)
                let frame=try replay.frame(ids[i],segment:1,page:FullAnalogFile.referencePage)
                precondition(frame.metadata.details["commonStart"]=="PXI_Trig0 P9")
            }
        }
        precondition(first.count==cursor)
        print("Shared Buffer: \(ports), two expiries without DMA, \(ids.count*106) pages, commits and complete-group replay passed")
    }
}

extension FleetJointTests {
    static func toneChecks(_ capture:FleetBuffer,_ ids:[FleetBinding],_ root:URL) throws {
        let inputs=Dictionary(uniqueKeysWithValues:ids.map {($0,$0==ids[0] ? 0:1)})
        let source=FleetDeskew.Source.buffer(capture,1)
        let local=FleetDeskew.Source.buffer(capture,1,module:ids[2])
        let one=try FleetDeskew(local,inputs:[ids[2]:1],toneHz:100e6)
        precondition(one.lanes.map(\.name)==["P7.23"] && one.lanes[0].delay==0)
        precondition(!one.matchesBuffer(source) && !one.matchesBuffer(.buffer(capture,1,module:ids[1])))
        reject {_=try FleetDeskew(local,inputs:inputs,toneHz:100e6)}
        let lone=try one.aligned([ids[2]],page:1)
        precondition(lone.metadata.details["commonStart"]==nil && lone.channels==["P7Pair23"])
        reject {_=try FleetDeskew(source,inputs:inputs,toneHz:1e6)}
        reject {_=try FleetDeskew(source,inputs:inputs,toneHz:.nan)}
        reject {_=try FleetDeskew(source,inputs:inputs,toneHz:105e6)}
        var bad=inputs
        bad[ids[2]]=0
        reject {_=try FleetDeskew(source,inputs:bad,toneHz:100e6)}
        let result=try FleetDeskew(source,inputs:inputs,toneHz:100e6)
        precondition(result.periodic && result.count==FullAnalogRecord.groups*2-1536)
        let original=try source.original(inputs,page:1,periodic:true)
        let derived=try result.aligned(Set(ids),page:1)
        precondition(original.startS==derived.startS && original.first==derived.first)
        precondition(derived.metadata.details["wholeCyclesResolved"]=="false")
        precondition(derived.metadata.details["hardwarePhaseVerified"]=="false")
        precondition(derived.metadata.details["moduleGroupView"]=="group-tone")
        let expected=[0.0,950.0,-1450.0]
        // The ADC rounds a sine to the nearest integer code. Integrate
        // the first Fourier component of its staircase analytically. The
        // common factor 4/π drops out of the ratio. Each lane's DC is integer.
        func fundamental(_ amplitude:Double) -> Double {
            var value=0.0
            for k in 0..<Int(amplitude+0.5) {
                let step=(Double(k)+0.5)/amplitude
                value+=sqrt(1-step*step)
            }
            return value
        }
        for (i,lane) in result.lanes.enumerated() {
            guard let tone=lane.tone else {fatalError("Missing phase")}
            precondition(lane.fit==nil && abs(tone.measuredHz-99.997e6)<100)
            precondition(abs(tone.delayPS-expected[i])<0.3,"Lag \(tone.delayPS)")
            precondition(abs(tone.pair.skewPS-[16.0,-26,38][i])<0.3)
            let gain=sqrt([1.08,0.94,1.03][i])
            let ratio=fundamental(146*gain)/fundamental(146/gain)
            precondition(abs(tone.pair.oddOverEven-ratio)<0.00005)
            precondition(abs(tone.pair.oddMinusEvenCode-[6.0,-4,10][i])<0.02)
            precondition(tone.residualPS<0.35 && tone.validationChecks.map(\.window)==[1,3])
            let reference=derived.values[derived.channels[0]]!
            let x=derived.values[derived.channels[i]]!
            let rms=sqrt(zip(reference,x).reduce(0.0) {$0+($1.0-$1.1)*($1.0-$1.1)}/Double(x.count))
            precondition(rms<0.6 && x != original.values[original.channels[i]]!)
            let part=try result.page(i,start:65536-128,count:256)
            let head=try result.page(i,start:65536-128,count:128)
            precondition(part==head+Array(x.prefix(128)))
            let tail=try result.page(i,start:result.count-2,count:2)
            precondition(tail.count==2)
            print("Common tone \(lane.name): \(tone.delayPS) ps, ratio \(tone.pair.oddOverEven), skew \(tone.pair.skewPS) ps, holdout \(tone.residualPS) ps")
        }
        let reviewed=try result.checkingSegments()
        guard let series=reviewed.series else {fatalError("No segment check")}
        precondition(series.map(\.port)==ids.map(\.port) && series[0].consistent)
        for (i,row) in series.enumerated() {
            precondition(row.observations.count==2 && row.observations.map(\.inputSHA256)==capture.tracks[i].report.dataSHA256)
            precondition(abs(row.observations[1].arrayLagPS-expected[i])<0.3)
            print("Checked P\(row.port): geometry \(row.observations.map(\.geometryPS)), consistent \(row.consistent)")
        }
        let exported=try reviewed.export(root.appendingPathComponent("tone.pxalign"))
        precondition(exported.segmentCheck?.count==3)
        precondition(exported.wholeCyclesResolved==false && exported.files.count==ids.count && exported.segment==2)
        let file=root.appendingPathComponent("phase.csv")
        let short=try derived.slice(16..<272)
        try short.csv().write(to:file,options:.withoutOverwriting)
        let header=try ScopeFrame.csvHeader(file)
        let replay=try ScopeFrame.exportedCSV(file,header:header,first:0,limit:256,raw:false)
        precondition(header.contains("P7Pair23_group-tone") && replay.values==short.values)
        precondition(replay.metadata.details["wholeCyclesResolved"]=="false" && replay.nominalClock)
        reject {_=try ScopeFrame.exportedCSV(file,header:header,first:0,limit:256,raw:true)}
    }
}
