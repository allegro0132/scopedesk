import Foundation

@main enum FullAnalogTest {
    static func crossingChecks() {
        let n = 12288, center = n/2
        func ramp(_ position: Int, _ rising: Bool, _ column: Int, bounce: Bool = false) -> Data {
            let sign = rising ? 1 : -1
            var words = [Int16](repeating: 0, count: n*4)
            for i in 0..<n {
                let noise = ((i*29+column*31) % 7) - 3
                let value = min(128,max(-128,i-position))
                let v = bounce && (position+256..<position+512).contains(i) ? -128:value
                words[i*4+column] = Int16(sign*v+noise) << 6
            }
            return words.withUnsafeBytes { Data($0) }
        }
        var count = 0
        for rising in [true,false] {
            for offset in -8...7 {
                let column = (offset+8)%4
                let data = ramp(center+offset,rising,column)
                for k in stride(from:-40,through:40,by:5) {
                    let p = FullEdgeReadout.lane(data,column:column,reference:center,
                                                 rising:rising,levelCode:Double(k))!
                    precondition(abs(p.delta - (rising ? 256 : -256))<0.01)
                    precondition(abs(p.halfGroups! - Double(offset))<1)
                    precondition(abs(p.transitionGroups! - 204.8)<2)
                    precondition(abs(p.startGroups! - (Double(offset)-102.4))<1)
                    precondition(abs(p.finishGroups! - (Double(offset)+102.4))<1)
                    precondition(abs(p.finishGroups!-p.startGroups!-p.transitionGroups!)<1e-8)
                    precondition(abs(p.levelGroups! - Double(offset+(rising ? k:-k)))<1)
                    count += 1
                }
                for c in 0..<4 where c != column {
                    precondition(FullEdgeReadout.lane(data,column:c,reference:center,rising:rising,levelCode:0)==nil)
                }
                precondition(FullEdgeReadout.lane(data,column:column,reference:center,rising:!rising,levelCode:0)==nil)
                let repeated = ramp(center+offset,rising,column,bounce:true)
                let ambiguous = FullEdgeReadout.lane(repeated,column:column,reference:center,rising:rising,levelCode:0)!
                precondition(ambiguous.halfGroups==nil && ambiguous.levelGroups==nil && ambiguous.transitionGroups==nil)
                precondition(ambiguous.startGroups==nil && ambiguous.finishGroups==nil)
                let missed = FullEdgeReadout.lane(data,column:column,reference:center,rising:rising,levelCode:256)!
                precondition(missed.halfGroups != nil && missed.levelGroups==nil)
            }
        }
        for rising in [true,false] {
            let s=rising ? 1 : -1
            var ramp=[Int16]()
            for j in 0..<2048 {
                let code=min(100,max(-100,j-1024))
                ramp.append(Int16(s*code+(j%3)-1))
            }
            let span=FullEdgeReadout.shortTransition(ramp,rising:rising)
            precondition(abs(span!-160)<2)
            for column in 0..<4 {
                for level in stride(from:-80,through:80,by:5) {
                    let q=FullEdgeReadout.shortLane(ramp,column:column,rising:rising,levelCode:Double(level))!
                    precondition(q.column==column && q.transitionGroups==span)
                    precondition(abs(q.levelGroups!-Double(s*level))<1)
                }
                for level:Double in [-110,-95,95,110] {
                    precondition(FullEdgeReadout.shortLane(ramp,column:column,rising:rising,levelCode:level)!.levelGroups==nil)
                }
            }
            for level:Double in [-513,512,.nan,.infinity] {
                precondition(FullEdgeReadout.shortLane(ramp,column:0,rising:rising,levelCode:level)==nil)
            }
            for column in [-1,4] {
                precondition(FullEdgeReadout.shortLane(ramp,column:column,rising:rising,levelCode:0)==nil)
            }
            for offset in [-360,-319,319,360] {
                let shifted=(0..<2048).map { ramp[min(2047,max(0,$0-offset))] }
                let q=FullEdgeReadout.shortLane(shifted,column:1,rising:rising,levelCode:0)!
                if abs(offset)==360 { precondition(q.levelGroups==nil) }
                else { precondition(abs(q.levelGroups!-Double(offset))<1) }
            }
            precondition(FullEdgeReadout.shortTransition(ramp,rising:!rising)==nil)
            var bounce=ramp
            bounce.replaceSubrange(1390..<1490,with:ramp[0..<100])
            precondition(FullEdgeReadout.shortTransition(bounce,rising:rising)==nil)
            precondition(FullEdgeReadout.shortLane(bounce,column:0,rising:rising,levelCode:0)!.levelGroups==nil)
            var spike=ramp
            spike.replaceSubrange(512..<516,with:[Int16](repeating:Int16(100*s),count:4))
            precondition(FullEdgeReadout.shortLane(spike,column:1,rising:rising,levelCode:12)!.levelGroups==nil)
            ramp[500]=511
            precondition(FullEdgeReadout.shortTransition(ramp,rising:rising)==nil)
        }
        let instant=[Int16](repeating:-110,count:1024)+[Int16](repeating:110,count:1024)
        precondition(FullEdgeReadout.shortTransition(instant,rising:true)==nil)
        precondition(FullEdgeReadout.shortLane(instant,column:3,rising:true,levelCode:0)!.levelGroups == -0.5)
        precondition(FullEdgeReadout.shortTransition([],rising:true)==nil)
        let data = ramp(center,true,0)
        for (x,c,r,t) in [(data,0,-1,0.0),(data,4,center,0),(data,-1,center,0),(data,0,n,0),
                          (data,0,center,.nan),(data,0,center,.infinity),(data,0,center,512),
                          (Data(),0,0,0),(Data(data.dropLast()),0,center,0)] {
            precondition(FullEdgeReadout.lane(x,column:c,reference:r,rising:true,levelCode:t)==nil)
        }
        print("Full-rate readout",count,"noisy crossings, both slopes, ambiguous and missing crossings suppressed")
    }

    static func main() throws {
        crossingChecks()
        let url=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let file=try Data(contentsOf:url.appendingPathComponent("wire.bin"),options:.mappedIfSafe)
        var position=0,rejected=0
        func reject(_ run:() throws -> Void) {
            do { try run(); fatalError("Invalid full-rate evidence accepted") }
            catch { rejected+=1 }
        }
        for name in ["A","B"] {
            let sample=try JSONDecoder().decode(AnalogCapture.self,
                from:Data(contentsOf:url.appendingPathComponent("test-"+name+".pxedge")))
            guard let profile=TomicProfile(sample.table,card:name,registryID:sample.registryID)
            else { fatalError("missing test table") }
            let raw=FullAnalogAudit.words(file,position,PXIeFullInitial)
            position+=PXIeFullInitial*8
            let boundary=16+PXIeEdgeTraceWords
            let edge=try AnalogReport(test:.edge,profile:profile,meta:Array(raw[..<16]),words:Array(raw[16..<boundary]))
            precondition(!edge.verified(against:profile) && !sample.edge.fullRateEdge(against:profile))
            guard let round=FullRound(words:Array(raw.suffix(3))) else { fatalError() }
            precondition(round.number==(name=="A" ? 1:2))
            precondition(round.previousReceiver==(name=="A" ? nil:0x3c076))
            precondition(round.words==Array(raw.suffix(3)))
            precondition(edge.fullRateEdge(against:profile)==(name=="A"))
            precondition(edge.fullRateEdge(against:profile,previousReceiver:round.previousReceiver))
            func make(_ t:[UInt64],_ e:AnalogReport) -> FullAnalogSource {
                FullAnalogSource(source:"fixture",table:sample.table,front:sample.front,edge:e,events:t,trim:sample.trim,round:round)
            }
            let times=Array(raw[boundary..<(boundary+48)])
            let source=make(times,edge)
            var missing=source
            missing.round=nil
            reject { _=try FullAnalogAudit(missing) }
            for rawRound:[UInt64] in [[0,0,0],[1,9,2],[1,0,2],[2,0,0],[3,1,1],[3,1,3],
                                      [2,1<<61,0],[5,1,2],[UInt64.max,1,0],[],
                                      [1,0,UInt64(0x3c076)<<32],[2,1,UInt64(0x3c077)<<32],[3,1,1<<32]] {
                precondition(FullRound(words:rawRound)==nil)
            }
            if round.number==2 {
                let first=try source.records()[0].start
                var dropped=source
                dropped.round=FullRound(words:[2,round.previousReference,2])
                reject { _=try FullAnalogAudit(dropped) }
                for prior in [first,first-1,first-UInt64(PXIeCrossPostTicks)+1] {
                    var stale=source
                    stale.round=FullRound(words:[2,prior,round.words[2]])
                    reject { _=try FullAnalogAudit(stale) }
                }
                for bad:UInt64 in [8,16,32,40,72,81,88] {
                    var changed=times
                    changed[44]=bad
                    reject { _=try FullAnalogAudit(make(changed,edge)) }
                }
            }
            precondition(source.trigger.key==(name=="A" ? 33:66) && source.rising)
            let second=CommandLine.arguments.count==3 ? Int(CommandLine.arguments[2])! : 10000
            precondition(source.edge.rangeMV==(name=="A" ? 1000:second))
            for span in [0,1000,2000,5000,10000,5001,65535] where span != source.edge.rangeMV {
                var m=edge.meta
                m[6]=(m[6]&0x0000ffffffffffff)|(UInt64(span)<<48)
                let changed=try AnalogReport(test:.edge,profile:profile,meta:m,words:edge.trace)
                reject { _=try FullAnalogAudit(make(times,changed)) }
            }
            for (index,mask) in [(4,1),(4,1<<16),(4,4<<16),(4,1<<32),(5,1),(5,1<<32)] {
                var m=edge.meta
                m[index]^=UInt64(mask)
                let changed=try AnalogReport(test:.edge,profile:profile,meta:m,words:edge.trace)
                reject { _=try FullAnalogAudit(make(times,changed)) }
            }
            reject { _=try make(times,sample.edge).records() }
            for index in [2,3,4,5,7] {
                var t=times
                let n=(32..<42).first { t[$0]>>61==UInt64(index) }!
                t[n]=UInt64(index)<<61
                reject { _=try make(t,edge).records() }
            }
            var state=try FullAnalogAudit(source)
            func page(_ n:Int)->Data {
                let start=position+n*FullAnalogAudit.size
                return file.subdata(in:start..<start+FullAnalogAudit.size)
            }
            let first=page(0)
            // Check v90 replay without admitting an old profile to a live
            // command, including the stamps on physical page headers.
            func changedVersion<R:Codable>(_ r:R, _ version:Int, retag:Bool=true) throws -> R {
                let encoded=try JSONEncoder().encode(r)
                var text=String(decoding:encoded,as:UTF8.self).replacingOccurrences(
                    of:"\"version\":\(sample.table.version)",with:"\"version\":\(version)")
                if retag {
                    text=text.replacingOccurrences(of:"\"meta\":[\(PXIeStampAPI),",
                                                   with:"\"meta\":[\(0x51600000+version-5),")
                }
                return try JSONDecoder().decode(R.self,from:Data(text.utf8))
            }
            if sample.trim != nil {
                reject { _=try changedVersion(sample,90).verifiedArchive() }
                reject { _=try FullAnalogAudit(changedVersion(source,90),replay:true) }
                precondition(sample.front.compensationCodes==[0x2222,0x2223] &&
                             source.edge.compensationCodes==sample.front.compensationCodes)
                var without=sample
                without.trim=nil
                var retired=source
                retired.trim=nil
                // Older versions never encoded these two extra DACs.
                for version in 90...92 {
                    reject { _=try changedVersion(without,version).verifiedArchive() }
                    reject { _=try FullAnalogAudit(changedVersion(retired,version),replay:true) }
                }
            } else {
                // v90 had neither the three selector steps nor the new
                // front-end event readback. A mere API retag must fail.
                func legacy(_ report:AnalogReport) throws -> AnalogReport {
                    let front=report.test == .front
                    var m=report.meta
                    var body=report.payload
                    if front {
                        // Reconstruct the old full-bandwidth row. The v98
                        // DC low-pass fixture uses different midpoints.
                        for channel in 0...1 {
                            let base=TomicProfile.Choice(input:channel).plan(profile)
                            let up=TomicProfile.Choice(input:channel,offsetV:-0.125).plan(profile)
                            let down=TomicProfile.Choice(input:channel,offsetV:0.125).plan(profile)
                            precondition(base.bandMHz==300 && base.offsetDAC==32933+45*channel)
                            m[12+channel]=UInt64(base.offsetDAC) | UInt64(up.offsetDAC)<<16 | UInt64(down.offsetDAC)<<32
                            m[14+channel]=UInt64(base.lowDAC) | UInt64(base.highDAC)<<32
                        }
                        m[5] &= (UInt64(1)<<48)-1
                        m[5] -= (UInt64(4)<<32)+8
                        m[7] -= 30500
                        m[10] = (UInt64(7)<<32) | 0x4003
                    } else {
                        let choice=TomicProfile.Choice(input:Int(m[4]&0xffff),rising:m[4]>>32==1)
                        let p=choice.plan(profile)
                        precondition(p.bandMHz==300 && p.status==PXIeTomicOK)
                        // v90 stored the card role only. A v249 selection
                        // cannot be replayed by merely replacing the API.
                        m[4] &= ~(UInt64(0xffff)<<16)
                        m[5]=UInt64(p.lowDAC) | UInt64(p.highDAC)<<32
                        m[6] &= (UInt64(1)<<48)-1
                        m[6] -= (UInt64(12)<<32)+27
                        m[7] -= 120500
                        m[9] -= UInt64(3)<<32
                        body.removeSubrange((5*32)..<(8*32))
                    }
                    var object=try JSONSerialization.jsonObject(with:JSONEncoder().encode(report)) as! [String:Any]
                    object["meta"]=m
                    object["payload"]=body.base64EncodedString()
                    object["sha256"]=CalibrationReport.digest(body)
                    return try JSONDecoder().decode(AnalogReport.self,from:JSONSerialization.data(withJSONObject:object))
                }
                reject { _=try changedVersion(sample,90).verifiedArchive() }
                reject { _=try changedVersion(sample,95).verifiedArchive() }
                reject { _=try changedVersion(sample,97).verifiedArchive() }
                reject { _=try FullAnalogAudit(changedVersion(source,97),replay:true) }
                let oldFront=try legacy(sample.front)
                let earlier=try AnalogCapture(format:sample.format,source:sample.source,table:sample.table,
                    front:oldFront,edge:legacy(sample.edge),events:sample.events,waves:sample.waves)
                reject { _=try earlier.verified() }
                let old=try changedVersion(earlier,90)
                precondition(!old.table.verified && TomicProfile(old.table,card:name,registryID:old.registryID)==nil)
                reject { _=try old.verified() }
                let windows=try old.verifiedArchive()
                precondition(windows.count==2)
                for version in [89,sample.table.version+1] {
                    reject { _=try changedVersion(sample,version).verifiedArchive() }
                    reject { _=try FullAnalogAudit(changedVersion(source,version),replay:true) }
                }
                reject { _=try changedVersion(sample,90,retag:false).verifiedArchive() }
                reject { _=try FullAnalogAudit(changedVersion(source,90,retag:false),replay:true) }
                reject { _=try FullAnalogAudit(changedVersion(source,90),replay:true) }
                var rawOld=edge.meta
                rawOld[4] &= ~UInt64(0xffff0000)
                let prior=try AnalogReport(test:.edge,profile:profile,meta:rawOld,words:edge.trace)
                reject { _=try FullAnalogAudit(make(times,prior)) }
                let previous=try FullAnalogSource(source:"fixture",table:sample.table,
                    front:oldFront,edge:legacy(prior),events:times)
                let historical=try changedVersion(previous,90)
                reject { _=try FullAnalogAudit(historical) }
                let impossible=FullAnalogSource(source:"directDMA",table:historical.table,front:historical.front,
                    edge:historical.edge,events:historical.events,bindings:["0xa1","0xb2"])
                reject { _=try FullAnalogAudit(impossible,replay:true) }
                var replay=try FullAnalogAudit(historical,replay:true)
                reject { var copy=replay; try copy.accept(first) }
                var priorPage=first
                priorPage[96]=0
                priorPage.resetBytes(in:104..<128)
                for index in 0...Int(FullAnalogAudit.words(first,0,4)[3]) {
                    let offset=index==0 ? 0:128+(index-1)*FullAnalogAudit.frame
                    var api=UInt32(0x51600000+90-5).littleEndian
                    withUnsafeBytes(of:&api) { priorPage.replaceSubrange(offset..<offset+4,with:$0) }
                }
                try replay.accept(priorPage)
                reject { var copy=state; try copy.accept(priorPage) }
            }
            reject { _=try state.result() }
            reject { var copy=state; try copy.accept(page(1)) }
            reject { var copy=state; try copy.accept(first.dropLast()) }
            for byte in [0,8,16,24,32,40,48,56,64,72,80,88,96,104,112,120,128,136,144,152,160,168,176,184,192+8*16,448,448+PXIeWaveBytes,first.count-1] {
                var copy=state, bad=first
                bad[byte]^=1
                reject { try copy.accept(bad) }
                reject { try copy.accept(first) }
            }
            for i in 0..<FullAnalogAudit.pages {
                let bytes=page(i)
                try state.accept(bytes)
                if i==0 {
                    var copy=state
                    reject { try copy.accept(bytes) }
                }
            }
            let (report,slots)=try state.result()
            precondition(report.retainedBytes==42238976 && report.seams==1374 && report.anchors==2)
            precondition((4...6).contains(report.splitWindows) && slots.count==2)
            for slot in slots { precondition(slot.count==21119488) }
            reject { try state.accept(first) }
            let archive=url.appendingPathComponent("test-"+name+".pxfast")
            precondition(!FileManager.default.fileExists(atPath:archive.path))
            var committed=0
            reject {
                _=try FullAnalogFile.write(to:archive,source:source,read:{ _ in first },commit:{ committed+=1 })
            }
            precondition(committed==0 && !FileManager.default.fileExists(atPath:archive.path))
            let saved=try FullAnalogFile.write(to:archive,source:source,read:{page($0-1)},commit:{ committed+=1 })
            precondition(committed==1 && report==saved)
            reject {
                _=try FullAnalogFile.write(to:archive,source:source,read:{ _ in fatalError() },commit:{ fatalError() })
            }
            let decoded=try FullAnalogFile.open(archive)
            precondition(decoded.report==saved && decoded.source.source=="fixture" && decoded.source.card==name)
            precondition(FullAnalogFile.referencePage==11 && FullAnalogFile.pages==22)
            reject { _=try decoded.page(0,slot:0) }
            reject { _=try decoded.page(23,slot:1) }
            reject { _=try decoded.page(1,slot:2) }
            precondition(decoded.edges.count==2)
            for i in 0..<2 {
                let e = decoded.edges[i]!
                precondition(e.lanes.map(\.column)==[2*source.input, 2*source.input+1])
                precondition(e.expectedCodes*(source.rising ? 1 : -1)>0 && abs(e.activeCode)<64)
                var info=[String:String]()
                e.publish(&info)
                precondition(info["edgeAverageGroups"]=="16")
                for lane in e.lanes {
                    precondition(lane.delta==Double(saved.deltas[i][lane.column])/4096)
                }
                for selected in [1,11,22] {
                    let item=try decoded.page(selected,slot:i)
                    let n=selected==22 ? 119936:120000
                    precondition(item.first==(selected-1)*120000 && item.columns.count==4)
                    precondition(item.columns.allSatisfy { $0.count==n })
                    if selected==11 {
                        let values=item.columns[2*source.input]
                        let sign=source.rising ? 1:-1
                        precondition(Int(values[79000])*sign<0 && Int(values[81000])*sign>0)
                    }
                }
            }
            let rawFile=try Data(contentsOf:archive)
            let header=rawFile.subdata(in:0..<FullAnalogFile.headerSize)
            for byte in [0,8,16,48,FullAnalogFile.headerSize-1] {
                var broken=header
                broken[byte]^=1
                reject { _=try FullAnalogFile.Header.decode(broken) }
            }
            let changed=url.appendingPathComponent("changed-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:changed) }
            var mutation=rawFile
            mutation[FullAnalogFile.headerSize+448+64]^=64
            // Rehash both checksums after changing aligned data in a discarded
            // prefix. A physical split duplicates these samples in a long read.
            let summary=try JSONEncoder().encode(saved)
            var dict=try JSONSerialization.jsonObject(with:summary) as! [String:Any]
            dict["bodySHA256"]=CalibrationReport.digest(mutation.subdata(in:FullAnalogFile.headerSize..<mutation.count))
            let forged=try JSONDecoder().decode(FullAnalogAudit.Summary.self,from:JSONSerialization.data(withJSONObject:dict))
            let revised=try FullAnalogFile.Header(source:source,summary:forged).bytes()
            mutation.replaceSubrange(0..<FullAnalogFile.headerSize,with:revised)
            try mutation.write(to:changed,options:.withoutOverwriting)
            reject { _=try FullAnalogFile.open(changed) }
            position+=FullAnalogAudit.pages*FullAnalogAudit.size
            print(name,report.physicalReads,report.splitWindows,report.retainedBytes)
        }
        precondition(position==file.count)
        print("Full analog verifier: four wrapped records, \(rejected) malformed or stale inputs rejected")
    }
}


