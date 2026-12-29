import Foundation

extension RollingTests {
    enum PairFault:CaseIterable {
        case none,missingPeer,wrongBoard,earlyDMA,badSecondGrant,mixedMethod,lostFrame,
             reversedTransfers,wrongTail,otherLaunch,stopMismatch,badATime,badAFrame,badASeam
    }

    /// Independent C++ bus transcripts are clocked from one synthetic
    /// backplane pulse. The two workers only exchange host page signals.
    final class Endpoint {
        let card:String,fixture:Data,info:PXIeRollingInfo,memory:RollingMemory
        let count:Int,manifest:[UInt64],initial:[UInt64],final:[UInt64],samples:[Int16]
        let data,control:UnsafeMutableRawPointer
        let header:UnsafeMutablePointer<PXIeRingHeader>
        let request:UnsafeMutablePointer<PXIeRingControl>
        let reader:RollingReader
        static let offset=MemoryLayout<PXIeRollingInfo>.stride
        static let stride=(PXIeRingWords+2)*8

        init(_ directory:URL,_ name:String,_ history:RollingMemory,file:String?=nil) throws {
            let input=try Data(contentsOf:directory.appendingPathComponent("live-"+(file ?? name)+".pair"))
            let n=(input.count-Self.offset-640)/Self.stride
            let config=input.withUnsafeBytes {$0.loadUnaligned(as:PXIeRollingInfo.self)}
            precondition(UInt64(config.method)==history.rate.pairSelector && n==PXIeRollingLapSize(UInt64(config.method))+1)
            let suffix=input.suffix(640).withUnsafeBytes {Array($0.bindMemory(to:UInt64.self))}
            card=name;fixture=input;info=config;memory=history;count=n
            manifest=Array(suffix.prefix(16));initial=Array(suffix[16..<48]);final=Array(suffix.suffix(32))
            let length=history.rate.mappedBytes
            data=UnsafeMutableRawPointer.allocate(byteCount:length,alignment:16)
            control=UnsafeMutableRawPointer.allocate(byteCount:PXIeRingPage,alignment:16)
            data.initializeMemory(as:UInt8.self,repeating:0,count:PXIeRingPage)
            control.initializeMemory(as:UInt8.self,repeating:0,count:PXIeRingPage)
            header=data.assumingMemoryBound(to:PXIeRingHeader.self)
            request=control.assumingMemoryBound(to:PXIeRingControl.self)
            reader=RollingReader(test:header,control:request,memory:history,centers:config.centers,card:name,id:config.registry,
                                 round:Int(config.round),previous:config.previous)
            let delta=name=="A" ? 0:64
            let words=(history.rate.block+PXIeStreamOverlap)/2
            samples=(0..<words+73).map {Int16(($0%73)-delta)<<6}
        }
        deinit {control.deallocate();data.deallocate()}

        func play(_ fault:PairFault,watch:Endpoint?=nil,parallel:Bool=false,corrupt:Bool=false) throws -> [UInt64] {
            let b=card=="B"
            let start=DispatchTime.now().uptimeNanoseconds
            var success=false
            defer {if !success {mockRollingState(header,UInt32(PXIeRingRejected))}}
            func check() throws {
                if PXIeDuoCancelled(request) != 0 || DispatchTime.now().uptimeNanoseconds>start+8_000_000_000 {
                    throw RollingMemory.invalid
                }
            }
            func wait(_ done:()->Bool) throws {
                while !done() {try check();usleep(35)}
                try check()
            }
            if b && fault == .missingPeer {throw RollingMemory.invalid}
            let rate=memory.rate
            header.pointee.api=info.api
            header.pointee.registry=b && fault == .wrongBoard ? info.registry-1:info.registry
            header.pointee.limit=UInt32(PXIeRollingMaxFrames)
            header.pointee.divisor=UInt32(rate.divisor)
            header.pointee.duo=info.method
            if parallel {
                data.storeBytes(of:PXIeRollingFormat(info.method),toByteOffset:PXIeRollingDMAOffset,as:UInt64.self)
            }
            let gates=PXIeDuoStartGates(request)!
            mockRollingState(header,UInt32(PXIeRingRunning))
            for i in 0..<(b ? PXIeLaunchListenSteps:PXIeLaunchSteps) {
                let ticket=initial[2+2*i]
                mockRollingGate(gates+i,ticket)
                try wait {PXIeReleased(gates+i)==ticket}
            }
            func publish(_ values:[UInt64],at offset:Int) {
                values.withUnsafeBytes {p in (data+offset).copyMemory(from:p.baseAddress!,byteCount:p.count)}
            }
            publish(initial,at:PXIeRingStartOffset)
            var method=info
            if b && fault == .mixedMethod {method.method=rate.method}
            data.storeBytes(of:method,toByteOffset:PXIeRollingInfoOffset,as:PXIeRollingInfo.self)
            let step=Int(PXIeRollingSlotSize(UInt64(info.method)))
            let width=rate.block+PXIeStreamOverlap
            try fixture.withUnsafeBytes { (input:UnsafeRawBufferPointer) in
                try samples.withUnsafeBytes { (signal:UnsafeRawBufferPointer) in
                    for i in 0..<count {
                        if b && i==0 && fault == .earlyDMA {mockRollingFrame(header,1)}
                        let ticket=i+1
                        let extra=b && fault == .badSecondGrant && i==1 ? 1:0
                        mockRollingOffer(header,UInt32(ticket+extra))
                        try wait {PXIeDuoReleased(request)==ticket}
                        if b && i==1 && fault == .lostFrame {throw RollingMemory.invalid}
                        let p=input.baseAddress!+Self.offset+i*Self.stride
                        let dst=data+PXIeRingPage+(i%PXIeBulkSlots)*step
                        let words=dst.assumingMemoryBound(to:UInt64.self)
                        dst.copyMemory(from:p,byteCount:PXIeRingWords*8)
                        if b && i==0 && fault == .reversedTransfers {
                            words[1]=101;words[2]=102;words[4]=103;words[5]=104
                        }
                        if fault == .none {
                            let due=start+words[5]*1000
                            try wait {DispatchTime.now().uptimeNanoseconds>=due}
                        }
                        let offset=Int(UInt32(truncatingIfNeeded:words[7]))/2%73*2
                        let payload=dst+PXIeRingWords*8
                        payload.copyMemory(from:signal.baseAddress!+offset,byteCount:width)
                        let probe=p+PXIeRingWords*8
                        precondition(payload.load(as:UInt64.self)==probe.loadUnaligned(as:UInt64.self))
                        precondition((payload+width-8).load(as:UInt64.self)==(probe+8).loadUnaligned(as:UInt64.self))
                        if b && i==count-3 && fault == .wrongTail {payload.storeBytes(of:UInt64.max,toByteOffset:0,as:UInt64.self)}
                        if b && i==count-4 { memory.requestStop() }
                        if let watch,fault == .none {
                            if parallel {
                                // A cannot publish before B has its same-index grant.
                                try wait {PXIeDuoReleased(watch.request)==ticket}
                            } else {precondition(PXIeDuoReleased(watch.request)==i)}
                        }
                        if parallel {
                            var t=PXIeRollingDMA()
                            t.index=UInt32(i)
                            t.bytes=UInt32(width)
                            t.issuedUS=initial[12]+words[4]
                            t.doneUS=t.issuedUS+1
                            if b && corrupt && i==2 {t.index-=1}
                            data.storeBytes(of:t,toByteOffset:PXIeRollingDMAOffset+8 +
                                (i%PXIeBulkSlots)*MemoryLayout<PXIeRollingDMA>.stride,as:PXIeRollingDMA.self)
                        }
                        if !b && i==0 && fault == .badATime {
                            words[1]=101;words[2]=102;words[4]=103;words[5]=104
                        }
                        if !b && i==0 && fault == .badAFrame {words[7]+=8}
                        if !b && i==1 && fault == .badASeam {
                            payload.storeBytes(of:UInt64.max,as:UInt64.self)
                        }
                        mockRollingFrame(header,UInt32(ticket))
                        try wait {PXIeRingCopied(request)==ticket}
                        if let watch,fault == .none {
                            precondition(PXIeDuoReleased(watch.request)==ticket)
                        }
                    }
                }
            }
            mockRollingOffer(header,UInt32(count+1))
            try wait {PXIeRingStopping(request)==1}
            var last=final
            if b && fault == .otherLaunch {last[12]+=1}
            publish(last,at:PXIeRingStartOffset+PXIeRingStartWords*8)
            var report=manifest
            if b && fault == .stopMismatch {report[7]+=8}
            withUnsafeMutableBytes(of:&header.pointee.summary) {dst in report.withUnsafeBytes {dst.copyMemory(from:$0)}}
            // Include setup and route restoration in the elapsed host time.
            let duration=final[31]-final[30]
            try wait {DispatchTime.now().uptimeNanoseconds>=start+duration*1000}
            success=true
            mockRollingState(header,UInt32(PXIeRingDone))
            return report
        }
    }

    static func pairedSchedule(_ directory:URL,_ fault:PairFault,rate:RollingRate,
                               parallel:Bool=false,corrupt:Bool=false) throws -> SD200LiveRecording {
        let a=try RollingMemory(rate:rate,capacityMiB:16,paired:true)
        let b=a.companion!
        let first=try Endpoint(directory,"A",a)
        let second=try Endpoint(directory,"B",b)
        defer {
            if fault == .badATime || fault == .badAFrame || fault == .badASeam {
                let completed=fault == .badASeam ? 1:0
                precondition(PXIeDuoReleased(second.request)==completed)
                precondition(PXIeRingCopied(first.request)==completed)
                precondition(a.receipt==nil && b.receipt==nil)
            }
        }
        let reports=try RollingReader.runPair([first.reader,second.reader],durationUS:nil,
                         now:{first.initial[11]},perform:[{try first.play(fault,watch:second,parallel:parallel)},
                                {try second.play(fault,parallel:parallel,corrupt:corrupt)}])
        precondition(!corrupt && reports.allSatisfy {$0.parallelDMA==(parallel ? RollingParallelDMA():nil)})
        precondition(fault == .none && reports.count==2 && reports[0].frames==38 && reports[0].laps==1)
        try a.seal(reports[0]);try b.seal(reports[1])
        let peer=try SD200LiveRecording(memory:b,scale:nil)
        let pair=try SD200LiveRecording(memory:a,scale:nil,companion:peer)
        for off in stride(from:0,to:pair.groups,by:SD200LiveRecording.pageGroups) {
            try autoreleasepool {
                let wave=try pair.frame(start:off)
                precondition(wave.channels==ScopeFrame.jointStreamLabels(rate.divisor) && wave.channels.count==4)
                for (i,name) in wave.channels.enumerated() {
                    let column=wave.values[name]!
                    let delta=i<2 ? 0:64
                    let start=(Int(pair.receipt.firstGroup)+off)*4+i%2
                    for j in column.indices {precondition(column[j]==Double((start+2*j)%73-delta))}
                }
            }
        }
        return pair
    }

    static func pairedPreview() throws {
        let a=try RollingMemory(rate:.mb80,capacityMiB:16,paired:true),b=a.companion!
        var display=RollingDisplay()
        func scales(_ base:Int) -> [CenteredLevels.Scale] {
            (0...1).map { i in
                CenteredLevels.Scale(input:i,columns:[i,i+2],offsetDAC:31000+base+i,
                    mvPerCode:Double(base+i+1)/4,zeroMV:Double((base+i)*10))
            }
        }
        func preview(_ card:String,_ scales:[CenteredLevels.Scale])->RollingMemory.Preview {
            .init(card:card,registryID:"0x"+card,version:299,round:1,scales:scales)
        }
        let alpha=scales(0),beta=scales(2),both=alpha+beta
        func refuse(_ block:() throws -> Void) {
            do {try block();fatalError("accepted ambiguous Live levels")} catch {}
        }
        for wrong in [[],[alpha[0]],[alpha[1],alpha[0]],[alpha[0],alpha[0]]] {
            refuse {try a.installPreview(preview("A",wrong))}
        }
        for change in [[0.0,1],[1.0,Double.nan],[-1.0,0],[Double.infinity,0],[1.0,1000]] {
            let invalid=CenteredLevels.Scale(input:0,columns:[0,2],offsetDAC:31000,mvPerCode:change[0],zeroMV:change[1])
            refuse {try a.installPreview(preview("A",[invalid,alpha[1]]))}
        }
        let misplaced=CenteredLevels.Scale(input:0,columns:[0,1],offsetDAC:31000,mvPerCode:1,zeroMV:0)
        refuse {try a.installPreview(preview("A",[misplaced,alpha[1]]))}
        try a.installPreview(preview("A",alpha))
        refuse {try a.installPreview(preview("A",alpha))}
        try b.installPreview(preview("B",beta))
        let n=1<<20
        func supply(_ m:RollingMemory,_ i:Int) throws {
            var data=Data(count:n)
            data.withUnsafeMutableBytes { (dst:UnsafeMutableRawBufferPointer) in
                let words=dst.bindMemory(to:Int16.self)
                for s in 0..<(n/4) {
                    let code=Int16(s%64-32)
                    words[2*s]=(m===a ? code:code-67)<<6
                    words[2*s+1]=(m===a ? -code:code+8)<<6
                }
            }
            let lag=RollingBacklog(m===a ? 128:65536)
            try m.append(data,tail:Data(),at:UInt64(i*n),frames:i+1,highWater:1,
                         us:UInt64(i+1)*20000,backlog:lag) {true}
        }
        try supply(a,0)
        display.poll(a,hold:false,division:1,companion:b)
        precondition(display.trace==nil)
        try supply(b,0)
        let q=RollingDetail(samples:256,edge:.up1,threshold:13)
        precondition(display.poll(a,hold:false,division:1,detail:q,companion:b,triggerOnB:true))
        let trace=display.trace!
        precondition(trace.triggerOnB && trace.firstSample%2==1 && trace.crossing==64)
        precondition(trace.displayScales(card:"A")==both && trace.displayScales(card:"B")==nil)
        precondition(trace.displayScales(card:"A")![3].mv(q.threshold)==43)
        precondition(b.detailView(q)?.displayScales(card:"B")==beta)
        var missing=trace
        missing.peerPreview=nil
        precondition(missing.displayScales(card:"A")==nil)
        refuse {try b.installPreview(preview("B",alpha))}
        for (i,second) in trace.other!.enumerated() {
            let code=Int16((Int(trace.firstSample)+i)%64-32)
            precondition(second.lo0==code-67 && second.hi1==code+8)
            precondition(trace.columns[i].lo0==code && trace.columns[i].lo1 == -code)
            let levels=trace.displayScales(card:"A")!
            for (k,raw) in [trace.columns[i].lo0,trace.columns[i].lo1,second.lo0,second.lo1].enumerated() {
                precondition(levels[k].mv(Int(raw))==Double(raw)*Double(k+1)/4+Double(k*10))
            }
        }
        for i in 1...16 {
            try supply(a,i)
            display.poll(a,hold:true,division:1,detail:q,companion:b,triggerOnB:true)
            precondition(display.trace?.firstSample==trace.firstSample && display.trace?.displayScales(card:"A")==both)
            if i<16 {try supply(b,i)}
        }
        precondition(display.overwritten==UInt64(4*q.samples))
        precondition(display.poll(a,hold:false,division:1,companion:b))
        let common=display.trace!
        precondition(common.displayScales(card:"A")==both)
        print("Live mV · four different input scales, odd B trigger, hold, wrap and rejected tables passed")
        precondition(common.firstSample==UInt64(n/4) && common.endSample==UInt64(16*n/4))
        precondition(common.progress.backlog?.latestBytes==65536)
        precondition(common.other!.allSatisfy {$0.lo0 == -99 && $0.hi0 == -36 && $0.hi1==39})
        try supply(b,16)
        precondition(display.poll(a,hold:false,division:4,companion:b))
        precondition(display.trace?.endSample==UInt64(17*n/4))
        b.discard()
        precondition(display.poll(a,hold:false,division:1,companion:b))
        precondition(display.trace==nil && display.progress==nil)
        print("Four traces: odd B1 edge, overlapping histories, held display, larger backlog and peer loss")
    }

    static func fanout(_ folder:URL, fault:PairFault) throws {
        let nodes=try ["A","B","C"].map { name in
            try Endpoint(folder,name=="A" ? "A":"B",RollingMemory(rate:.mb200,capacityMiB:16),file:name)
        }
        let jobs:[JointExchange.Call]=nodes.enumerated().map {i,node in
            {try node.play(i==2 ? fault:.none)}
        }
        let receipts=try RollingReader.runGroup(nodes.map(\.reader),durationUS:nil,
                                               now:{nodes[0].initial[11]},perform:jobs)
        precondition(fault == .none && Set(receipts.map(\.registryID)).count==3)
        for (node,r) in zip(nodes,receipts) {
            try node.memory.seal(r)
            precondition(r.frames==38 && r.laps==1 && r.retainedBytes==16<<20)
        }
        for peer in receipts.dropFirst() {try receipts[0].validatePair(peer)}
        let pins=nodes.enumerated().map { i,node in
            FleetBinding(switchID:1,controller:2,port:[9,0,7][i],registryID:node.info.registry,
                         serviceID:1024+UInt64(i),bdf:"\(10+i):0:0")
        }
        let plan=FleetPlan(id:UUID(),name:"Simulation - Live",
                           members:[pins[1],pins[2],pins[0]].map {.init(id:$0,rate:.mb200,windowMiB:16)},
                           timing:.sharedStart,source:pins[0])
        let tracks=try zip(nodes,pins).map { node,id in
            FleetRecording.Track(id:id,recording:try SD200LiveRecording(fleet:node.memory,scale:nil,
                                                                        peers:receipts,plan:plan))
        }
        let result=try FleetRecording(plan:plan,tracks:tracks)
        precondition(result.starts.count==2 && result.missing.isEmpty)
        expectFailure {try FleetRecording(plan:plan,tracks:Array(tracks.dropLast()))}
        expectFailure {try FleetRecording(plan:plan,tracks:tracks.reversed())}
        let path=folder.appendingPathComponent("fanout.pxgroup")
        let index=try result.export(path)
        precondition(index.boards.map(\.file)==["P9.npy","P0.npy","P7.npy"])
        let restored=try SD200LiveRecording.openGroup(path)
        precondition(restored.plan==plan && restored.starts==result.starts)
        for id in pins {
            let display=try restored.frame(id,start:7,count:64)
            let original=try result.frame(id,start:7,count:64)
            precondition(display.values==original.values && display.metadata.details["card"]==id.label &&
                         display.metadata.details["triggerSource"]=="P9" && display.count==128)
        }
        let indexURL=path.appendingPathComponent("index.json")
        let json=try Data(contentsOf:indexURL)
        let bad=String(decoding:json,as:UTF8.self).replacingOccurrences(of:"P9.npy",with:"P0.npy")
        try Data(bad.utf8).write(to:indexURL)
        expectFailure {try SD200LiveRecording.openGroup(path)}
        try json.write(to:indexURL)
        let last=path.appendingPathComponent("P7.npy")
        let file=try FileHandle(forUpdating:last)
        try file.seek(toOffset:4096)
        let original=try file.read(upToCount:2)!
        try file.seek(toOffset:4096)
        try file.write(contentsOf:Data([0xff,0x7f]))
        expectFailure {try SD200LiveRecording.openGroup(path)}
        try file.seek(toOffset:4096)
        try file.write(contentsOf:original)
        try file.close()
        _=try SD200LiveRecording.openGroup(path)
        try deskewGroup(plan,pins,receipts,folder)
        print("Shared start: 3 physical IDs, 1 source, 2 listeners, 114 DMA windows and 3 receipts")
    }

    // Substitute analytic input data in the simulated ring, using the
    // same full transport and launch receipts as the three workers above.
    static func deskewGroup(_ plan:FleetPlan,_ ids:[FleetBinding],_ receipts:[RollingReceipt],_ root:URL) throws {
        let selected=[0,1,0],delays=[0.0,-1.712,4.421]
        let inputs=Dictionary(uniqueKeysWithValues:zip(ids,selected))
        var tracks=[FleetRecording.Track]()
        for i in ids.indices {
            let r=receipts[i]
            let size=Int(r.retainedBytes)/4
            var bytes=Data(count:size*4)
            bytes.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for center in [1,3,5,7].map({$0*size/8})+[65536+FleetPhase.guardSamples] {
                    for j in (center-3200)..<(center+3200) {
                        let x=FleetPhaseTests.tone(Double(j)-delays[i])
                        words[j*2+selected[i]]=(Int16(x.rounded())<<6).littleEndian
                    }
                }
            }
            let values=try RollingMemory.restore(r) {write in try write(bytes)}
            let saved=try SD200LiveRecording(fleet:values,scale:nil,peers:receipts,plan:plan)
            tracks.append(.init(id:ids[i],recording:saved))
        }
        let capture=try FleetRecording(plan:plan,tracks:tracks)
        let path=root.appendingPathComponent("analytic.pxgroup")
        let checksum=try capture.export(path)
        let restored=try SD200LiveRecording.openGroup(path)
        var wrong=inputs
        wrong[ids[1]]=0
        expectFailure {try FleetDeskew(restored,inputs:wrong)}
        wrong[ids[1]]=nil
        expectFailure {try FleetDeskew(restored,inputs:wrong)}
        let fit=try FleetDeskew(restored,inputs:inputs)
        precondition(zip(fit.lanes,delays).allSatisfy {abs($0.delay-$1)<0.002})
        let source=FleetDeskew.Source.live(restored)
        expectFailure {try FleetDeskew(source,inputs:inputs,toneHz:100e6)}
        expectFailure {try source.original(inputs,page:0,periodic:true)}
        precondition(restored.clock?.members.map(\.port)==ids.map(\.port))
        precondition(restored.clock?.members.dropFirst().allSatisfy {$0.armedBeforePulseUS != nil}==true)
        let first=try source.original(inputs,page:0)
        let together=try fit.aligned(Set(ids),page:0)
        let last=try fit.aligned([ids[0],ids[2]],page:source.pages-1)
        let subset:Set<FleetBinding>=[ids[0],ids[2]]
        let fewer=try FleetDeskew(source,inputs:inputs.filter {subset.contains($0.key)},including:subset)
        let cut=try fewer.aligned(subset,page:source.pages-1)
        precondition(fewer.lanes.map(\.id)==[ids[0],ids[2]] && cut.values==last.values)
        let smaller=try fewer.export(root.appendingPathComponent("selection.pxalign"))
        precondition(smaller.starts==[restored.starts[1]] && smaller.lanes.count==2 && smaller.files.count==2)
        expectFailure {try fewer.aligned(Set(ids),page:0)}
        expectFailure {try FleetDeskew(source,inputs:inputs,including:subset)}
        expectFailure {try FleetDeskew(source,inputs:inputs,including:[ids[1],ids[2]])}
        precondition(first.channels==together.channels && first.channels.count==3)
        precondition(first.first==48 && first.startS==together.startS && together.nominalClock)
        precondition(last.channels==[first.channels[0],first.channels[2]])
        precondition(last.first+last.count==last.metadata.totalSamples-48)
        precondition(last.metadata.details["hardwarePhaseVerified"]=="false")
        let exported=root.appendingPathComponent("group-live.csv")
        let clipped=try together.slice(51..<251,channels:[first.channels[1]])
        try clipped.csv().write(to:exported,options:.withoutOverwriting)
        let header=try ScopeFrame.csvHeader(exported)
        let loaded=try ScopeFrame.exportedCSV(exported,header:header,first:0,limit:200,raw:false)
        precondition(loaded.values==clipped.values && loaded.nominalClock && loaded.intervalS==first.intervalS)
        expectFailure {try fit.aligned([ids[1],ids[2]],page:0)}
        expectFailure {try source.original(inputs,page:-1)}
        expectFailure {try fit.page(0,start:1,count:1024)}
        expectFailure {try fit.page(0,start:fit.count-2,count:4)}
        let url=root.appendingPathComponent("corrected.pxalign")
        let emitted=try fit.export(url)
        precondition(emitted.files.count==3 && emitted.samples==Int(receipts[0].retainedBytes)/4-96)
        expectFailure {try fit.export(url)}
        let repeated=try restored.export(root.appendingPathComponent("unchanged.pxgroup"))
        precondition(checksum.boards==repeated.boards)
    }

    static func pairedMatrix(_ folder:URL,rate:RollingRate) throws {
        if rate == .mb200 {
            var a=PXIeRollingDMA(),b=PXIeRollingDMA(),summary=RollingParallelDMA()
            a.firstUS=50;a.lastUS=190;a.firstBytes=8;a.lastBytes=96
            b.firstUS=100;b.lastUS=220;b.firstBytes=64;b.lastBytes=96
            summary.include(a,b)
            b.firstUS=190;summary.include(a,b)
            b.lastBytes=64;summary.include(a,b)
            precondition(summary.measured==2 && summary.overlapping==1 && summary.maximumUS==90 && summary.overlapUS==90)
            expectFailure {try pairedSchedule(folder,.none,rate:rate,parallel:true,corrupt:true)}
            _=try pairedSchedule(folder,.none,rate:rate)
            try fanout(folder,fault:.none)
            for fault:PairFault in [.missingPeer,.lostFrame,.wrongBoard,.otherLaunch,.stopMismatch] {
                expectFailure {try fanout(folder,fault:fault)}
            }
        }
        try pairedPreview()
        expectFailure {try RollingMemory(rate:.mb667,capacityMiB:16,paired:true)}
        let saved=try pairedSchedule(folder,.none,rate:rate,parallel:true)
        for item in [saved.receipt,saved.companion!.receipt] {
            let warm=rate == .mb270 || rate == .mb278 ||
                (rate == .mb250 && item.card=="A") || (rate == .mb263 && item.card=="B")
            precondition(item.round==(warm ? 2:1) && (item.previousStop>0)==warm)
            let v=item.launch!.words
            precondition((v[24]>>24)&255==(warm ? 0x67:0x66))
            expectFailure {
                try StartProof.inspect(v,card:item.card,entry:v[1],replay:true,stream:true,
                                       liveFrames:item.frames,liveRearm:!warm)
            }
        }
        let url=folder.appendingPathComponent("dual.pxlive")
        let manifest=try saved.export(url)
        precondition(manifest.paired?.first?.receipt==saved.companion?.receipt)
        let read=try SD200LiveRecording.open(url)
        precondition(read.receipt==saved.receipt && read.companion?.receipt==saved.companion?.receipt)
        let wave=try read.frame(start:7,count:1000)
        let file=folder.appendingPathComponent("dual.csv")
        try wave.csv().write(to:file)
        let opened=try ScopeFrame.exportedCSV(file,header:ScopeFrame.csvHeader(file),first:0,limit:4096,raw:false)
        precondition(opened.values==wave.values && opened.nominalClock && opened.metadata.details["relativeDelayVerified"]=="false")
        func scaled(_ member:SD200LiveRecording,_ peer:SD200LiveRecording?=nil) -> SD200LiveRecording {
            let x=member.receipt
            let levels=x.centers.enumerated().map {i,value in
                CenteredLevels.Scale(input:i,columns:[i,i+2],offsetDAC:value,
                                     mvPerCode:x.card=="A" ? 0.98:0.91,zeroMV:-0.25)
            }
            let signature=String(repeating:x.card.lowercased(),count:64)
            return SD200LiveRecording(replay:member.memory,receipt:x,scale:.init(scales:levels,tableSHA256:signature),
                                      companion:peer)
        }
        let estimated=try scaled(read,scaled(read.companion!)).frame(start:205,count:1000,estimate:true)
        try estimated.csv().write(to:file)
        let volt=try ScopeFrame.exportedCSV(file,header:ScopeFrame.csvHeader(file),first:0,limit:4096,raw:false)
        precondition(volt.values==estimated.values && volt.metadata.details["perCardScale"]=="true")
        precondition(volt.unit==ScopeFrame.estimatedMV && volt.metadata.details["relativeDelayVerified"]=="false")
        for failure in PairFault.allCases where failure != .none {
            autoreleasepool {expectFailure {try pairedSchedule(folder,failure,rate:rate)}}
        }
        print("Validated paired \(rate.rawValue) start, parallel DMA, 4 channels, \(saved.receipt.frames) windows, stop mid-wrap, replay, CSV and \(PairFault.allCases.count-1) faults")
    }
}
