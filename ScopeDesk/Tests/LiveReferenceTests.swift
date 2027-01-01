import Foundation

@main enum LiveReferenceTests {
    /// Start with a driver page. Change only the counter snapshots
    /// and STOP evidence, never the payload or credits.
    static func lateStops(_ data:Data,_ decode:(Data)throws->LiveRefFrame)throws {
        let base=try decode(data),slots=base.settings.segments
        precondition(!base.hit && !base.settings.diagnostic && base.header[22]==0)
        func edit(_ data:Data,_ i:Int,_ value:UInt64)->Data {
            var copy=data
            copy.withUnsafeMutableBytes { $0.storeBytes(of:value.littleEndian,toByteOffset:8*i,as:UInt64.self) }
            return copy
        }
        for finished in 1...slots {
            for count in [finished-1,finished] where count<finished || finished==slots {
                let proof=UInt64(PXIeLiveRefStopTag|count)<<32 | UInt64(base.waitUS+1)
                var stop=edit(data,22,proof)
                stop=edit(stop,13,finished==slots ? 0:128)
                stop=edit(stop,30,UInt64(finished))
                if count==slots {stop=edit(stop,29,0)}
                let aperture=base.settings.leadTicks+base.settings.trailTicks
                let minimum=aperture+(finished-1)*max(aperture,base.settings.holdoff.ticks)
                if (base.waitUS+1)*157+512<minimum {
                    reject {_=try decode(stop)}
                    continue
                }
                let closed=try decode(stop)
                var log=LiveRefHistory()
                try log.append(closed,seconds:4.5)
                precondition(!closed.hit && closed.cancelled==base.cancelled && closed.discardedAtStop==finished)
                precondition(log.attempts==1 && log.waits==0 && log.partials==0 && log.discardedAtStop==finished &&
                             log.hits==0 && log.frames.isEmpty && closed.lastReference==base.lastReference)
                let badWords:[(Int,UInt64)]=[(22,proof^(1<<42)),(22,proof&0xffffffff00000000),
                            (22,proof|0xffffffff),(30,UInt64(slots+1)),(30,0),(13,7),
                            (29,7),(11,40),(7,0x100000006)]
                for (i,bad) in badWords {
                    reject {_=try decode(edit(stop,i,bad))}
                }
                if finished==slots {
                    reject {_=try decode(edit(stop,22,0))}
                    reject {_=try decode(edit(stop,13,128))}
                }
            }
        }
    }

    static func display(_ frame:LiveRefFrame)throws {
        guard frame.hit else {reject {_=try LiveRefDisplay(frame,enabled:true)};return}
        let input=frame.settings.input
        let peer=1-input
        var samples=Data()
        for group in 0..<(frame.points/2) {
            for ch in 0...1 { for lane in 0...1 {
                let time=Double(group)+(lane==0 ? -0.01:0.51)
                let signal=146.0*sin(2*Double.pi*0.0797*time)*(lane==0 ? 1:1.025)
                let code=ch==input ? Int(signal.rounded())+lane*3:(group==1 ? 510:2)
                var word=(Int16(code)<<6).littleEndian
                withUnsafeBytes(of:&word) {samples.append(contentsOf:$0)}
            }}
        }
        let f=LiveRefFrame(settings:frame.settings,ordinal:frame.ordinal,scales:frame.scales,
                activeMV:frame.activeMV,rearmMV:frame.rearmMV,timing:frame.timing,header:frame.header,bytes:samples)
        let off=try LiveRefDisplay(f,enabled:false),on=try LiveRefDisplay(f,enabled:true)
        let raw=try off.canvasFrame(),trimmed=try on.canvasFrame()
        precondition(raw.count==f.points && raw.startS==f.timeNS(0)*1e-9)
        precondition(trimmed.count==f.points-160 && trimmed.startS==f.timeNS(80)*1e-9)
        for i in 0...1 {
            precondition(trimmed.values[ScopeFrame.pairNames[i]]==Array(on.tracks[i].mv[80..<(f.points-80)]))
        }
        precondition(off.measuredAtRef==f.measuredAtRef && on.measuredAtRef != nil)
        precondition(on.tracks[peer].reason == .clipped && on.tracks[peer].fit==nil)
        let t=on.tracks[input]
        precondition(t.fit != nil && abs(t.fit!.pair.skewPS-16)<1)
        precondition(abs(t.fit!.pair.oddOverEven-1.025)<0.001)
        precondition(t.mv.indices==80..<(f.points-80) && t.value(79)==nil && t.value(f.points-80)==nil)
        for i in 0...1 {
            precondition(off.tracks[i].raw==on.tracks[i].raw && on.tracks[i].raw==f.millivolts(i))
            precondition(off.tracks[i].fit==nil && off.tracks[i].value(0)==f.value(0,input:i))
        }
        let lines=on.csv().split(separator:"\n")
        precondition(lines.count==frame.points+1 && lines[0]=="time_ns,CH0_mV,CH1_mV,CH\(input)_interleave_mV")
        precondition(lines[1].last=="," && lines.last!.last=="," && lines[81].hasSuffix(",\(t.mv[80])"))
        precondition(off.csv().hasPrefix("time_ns,CH0_mV,CH1_mV\n") && f.bytes==samples)
    }

    static func alignment(_ id:FleetBinding,front:StreamFrontPlan)throws {
        var p=["CalReady":1,"CalFailure":0,"CalMatched":63,"CalCount":0x7000,"CalRestored":1,
               "CalUniform":2,"CableMapRevision":4,"CableVoltageMask":0,"CableSectionUniform":1]
        precondition(CableSenseEvidence(p)?.status == .uniformSection)
        for k in p.keys {var bad=p;bad[k]=nil;precondition(CableSenseEvidence(bad)==nil)}
        p["CableVoltageMask"]=3
        precondition(CableSenseEvidence(p)==nil)
        p["CalUniform"]=0;p["CableSectionUniform"]=0
        precondition(CableSenseEvidence(p)?.status == .calibrationPresent)
        p["CableVoltageMask"]=2
        precondition(CableSenseEvidence(p)?.status == .incompleteCalibration)
        p["CableMapRevision"]=2
        precondition(CableSenseEvidence(p)==nil)
        p["CableVoltageMask"]=0
        precondition(CableSenseEvidence(p)?.status == .legacyMap)
        p["CalMatched"]=61
        precondition(CableSenseEvidence(p)==nil)
        typealias Model=LiveRefAlignment
        let hash=String(repeating:"a",count:64)
        let session="session-1"
        for (bias,expected) in [(-18.7,7),(-9.5,4),(2.1,-1),(0,0)] {
            var points=[Model.Point]()
            for (i,target) in (Model.fit+Model.check+Model.check+Model.check).enumerated() {
                let alternative=expected+((bias+Double(expected)*2.5)<0 ? 1 : -1)
                let neighbor=abs(alternative)<=8 ? alternative:2*expected-alternative
                let step=target+(i<Model.fit.count ? 0:(24..<39).contains(i) ? neighbor:expected)
                let programmed=Double(step)*2.5
                let reading=programmed+bias
                let next=try Model.nextStep(points)
                precondition(next==step)
                points.append(.init(ordinal:23+i,steps:step,reference:20000+UInt64(i)*500,
                                    tableMV:programmed,beforeMV:reading+15,afterMV:reading-13,
                                    evenMV:reading-0.4,oddMV:reading+0.4,peerMV:2))
            }
            func check(_ rows:[Model.Point],_ boot:String=session,_ table:String=hash)throws->LiveRefCorrection {
                try Model(id:id,tableSHA256:hash,boot:session,points:rows).checked(for:id,boot:boot,hash:table)
            }
            let c=try check(points)
            for input in 0...1 {for rising in [false,true] {
                let source=LiveRefComparator(input:input,rising:rising)
                var rows=points.map {p in
                    Model.Point(ordinal:p.ordinal,steps:p.steps,reference:p.reference,tableMV:p.tableMV,
                                beforeMV:rising ? p.afterMV:p.beforeMV,afterMV:rising ? p.beforeMV:p.afterMV,
                                evenMV:p.evenMV,oddMV:p.oddMV,peerMV:p.peerMV,source:source)
                }
                func verify()throws->LiveRefCorrection {
                    try Model(id:id,tableSHA256:hash,boot:session,points:rows,source:source)
                        .checked(for:id,boot:session,hash:hash)
                }
                let fit=try verify()
                precondition(fit.source==source && fit.deltaSteps==expected)
                var quad=rows.map {p in Model.Point(ordinal:p.ordinal,steps:p.steps,reference:p.reference,
                    tableMV:p.tableMV,beforeMV:p.beforeMV,afterMV:p.afterMV,
                    evenMV:p.evenMV,oddMV:p.oddMV,peerMV:nil,
                    quarterMeansMV:[p.evenMV,p.oddMV,p.evenMV,p.oddMV],source:source)}
                func checkQuad(_ channel:Int?)throws->LiveRefCorrection {
                    let record=Model(id:id,tableSHA256:hash,boot:session,points:quad,source:source)
                    return try record.checked(for:id,boot:session,hash:hash,quadInput:channel)
                }
                let four=try checkQuad(input)
                precondition(four.quadInput==input && four.deltaSteps==expected)
                precondition((try? checkQuad(nil))==nil && (try? checkQuad(1-input))==nil)
                var hold=LiveRefSettings(id:id,input:input,rising:rising,steps:16,points:4096,
                          hold:true,correction:four,quarter:2,io:LiveRefIO(oneChannel:OneChannel(input)))
                precondition(hold.choice != nil)
                hold.correction=fit
                precondition(hold.choice==nil)
                hold.io.oneChannel=nil
                precondition(hold.choice != nil)
                hold.correction=four
                precondition(hold.choice==nil)
                quad[1].quarterMeansMV?[2]+=7
                precondition((try? checkQuad(input))==nil)
                quad[1]=rows[1]
                precondition((try? checkQuad(input))==nil)
                for band:UInt32 in [175,300] {
                    var wide=rows
                    for i in wide.indices {wide[i].bandMHz=band}
                    func checkWide(_ tag:UInt32?)throws->LiveRefCorrection {
                        try Model(id:id,tableSHA256:hash,boot:session,points:wide,source:source)
                           .checked(for:id,boot:session,hash:hash,bandMHz:tag)
                    }
                    let c=try checkWide(band)
                    precondition(c.source==source && c.deltaSteps==expected && c.bandMHz==band)
                    var use=LiveRefSettings(id:id,input:input,rising:rising,steps:16,points:4096,
                        hold:true,batch:true,correction:c,quarter:2,io:LiveRefIO(bandMHz:band))
                    precondition(use.choice != nil)
                    use.correction=fit
                    precondition(use.choice==nil)
                    use.correction=c;use.io.bandMHz=band==175 ? 300:175
                    precondition(use.choice==nil)
                    reject {_=try checkWide(nil)}
                    wide[3].bandMHz=nil
                    reject {_=try checkWide(band)}
                }
                for width in InputHysteresis.allCases {
                    let request=LiveRefSettings(id:id,input:input,rising:rising,steps:16,points:4096,
                                                correction:fit,hysteresis:width)
                    let trim=try LiveRefDecoder(request,front:front)
                    precondition(abs(trim.activeMV+bias-40)<2 && request.choice?.hysteresis==width)
                    let other=LiveRefSettings(id:id,input:input,rising:!rising,steps:16,points:4096,
                                              correction:fit,hysteresis:width)
                    precondition(other.choice==nil)
                }
                rows[0].source = .init(input:1-input,rising:rising)
                reject {_=try verify()}
                rows[0].source = .init(input:input,rising:!rising)
                precondition(!rows[0].valid)
                reject {_=try verify()}
            }}
            precondition(c.deltaSteps==expected && abs(c.biasMV-bias)<0.0001)
            for t in -16...16 {precondition(c.shift(t)==expected && abs(c.bias(t)-bias)<0.0001)}
            let original=LiveRefSettings(id:id,input:1,rising:false,steps:16,points:16384,hold:true,batch:true)
            var corrected=original
            corrected.correction=c
            let raw=try LiveRefDecoder(original,front:front),trim=try LiveRefDecoder(corrected,front:front)
            precondition(trim.scales==raw.scales && trim.settings.levelMV==40)
            precondition((raw.lowDAC==trim.lowDAC)==(expected==0) && abs(trim.activeMV+bias-40)<2)
            reject {_=try check(points,"next boot")}
            reject {_=try check(points,session,String(repeating:"b",count:64))}
            reject {_=try check(Array(points.dropLast()))}
            let other=FleetBinding(switchID:id.switchID,controller:id.controller,port:id.port,registryID:id.registryID,
                                   serviceID:id.serviceID+1,bdf:id.bdf)
            let model=Model(id:id,tableSHA256:hash,boot:session,points:points)
            reject {_=try model.checked(for:other,boot:session,hash:hash)}
            var swapped=points
            swapped.swapAt(12,13)
            reject {_=try check(swapped)}
            for mode in 0..<6 {
                var changed=points
                for i in (39..<points.count) where Model.check[i-39]==8 {
                    let v=points[i],shift=mode==0 ? 5.0:0.0
                    changed[i] = .init(ordinal:v.ordinal,steps:mode==1 ? v.steps+1:v.steps,reference:v.reference,
                            tableMV:v.tableMV,beforeMV:mode==2 ? v.meanMV:v.beforeMV,afterMV:v.afterMV,
                            evenMV:mode==3 ? v.meanMV+7:v.evenMV+shift,oddMV:mode==4 ? .nan:v.oddMV+shift,
                            peerMV:mode==5 ? 16:v.peerMV)
                }
                reject {_=try check(changed)}
            }
            for (input,rising,steps,diagnostic) in [(1,true,16,false),(0,false,16,false),(1,false,17,false),
                                                     (1,false,16,true),(1,false,Int.max,false)] {
                let invalid=LiveRefSettings(id:id,input:input,rising:rising,steps:steps,points:4096,
                                            diagnostic:diagnostic,correction:c)
                precondition(invalid.choice==nil)
            }
        }
        var curved=[Model.Point]()
        for i in 0..<Model.count {
            guard let step=try Model.nextStep(curved) else {preconditionFailure()}
            let code=Double(step)*2.5,reading=code*0.96-18.5
            curved.append(.init(ordinal:1+i,steps:step,reference:20000+UInt64(i)*500,tableMV:code,
                                beforeMV:reading+15,afterMV:reading-13,evenMV:reading,oddMV:reading,peerMV:0))
        }
        let profile=try Model(id:id,tableSHA256:hash,boot:session,points:curved)
            .checked(for:id,boot:session,hash:hash)
        precondition(profile.shift(-16)==7 && profile.shift(16)==8 && profile.maximumMedianErrorMV<1.5)
        let codes=(-16...16).map{$0+profile.shift($0)}
        precondition(zip(codes,codes.dropFirst()).allSatisfy{$1 >= $0 && $1-$0<=2})
        print("CH 1 falling: neighbor selection, independent validation, monotonic grid, original ADC scales, session isolation and outliers passed")
    }
    static func reject(_ body:() throws->Void, line:UInt=#line) {
        do {try body();fatalError("Accepted invalid Live REF at \(line)")} catch {}
    }
    static func testOrders(_ row:LiveRefFrame,decoder:LiveRefDecoder,data:Data) throws {
        let raw=Array(row.header[16...20]),reply=Array(row.header.prefix(16))
        var count=0,accepted=0
        func exercise(_ prefix:[UInt64],_ left:[UInt64]) throws {
            if !left.isEmpty {
                for i in left.indices {
                    var others=left
                    let next=others.remove(at:i)
                    try exercise(prefix+[next],others)
                }
                return
            }
            count+=1
            var page=data
            prefix.map(\.littleEndian).withUnsafeBytes {page.replaceSubrange(128..<168,with:$0)}
            func check() throws -> LiveRefFrame {
                try decoder.decode(reply,page,ordinal:row.ordinal,prior:row.header[14])
            }
            if prefix[0]==raw[0] && prefix[4]==raw[4] {
                let result=try check()
                precondition(result.reference==row.reference && result.zero==row.zero)
                precondition(result.header[16...20].elementsEqual(prefix))
                accepted+=1
            } else {reject {_=try check()}}
        }
        try exercise([],raw)
        precondition(count==120 && accepted==6)
    }
    // The panel evicts whole pairs, and each half keeps its own fine time
    // and ADC bytes. Exercise this independently of the lifetime of the page.
    static func pairHistory(_ row:LiveRefFrame) throws {
        let a=row.firstFrame!
        precondition(abs(abs(a.zero-row.zero)-1)<1e-8)
        for f in [a,row] {
            for zoom in [1,2,4,8,16,32,64] {
                let axis=LiveRefAxis(row.settings,frame:f,zoom:zoom)
                let nearest=axis.sample(axis.marker,count:f.points)
                precondition(abs(axis.timeNS(axis.marker))<1e-8 && abs(f.timeNS(nearest))<=0.200001)
            }
        }
        var history=LiveRefHistory()
        for i in 0..<40 {
            var v=row.header
            if let last=history.latest {v[14]=last.lastReference}
            // Reuse the two decoded samples as display fixtures only.
            let f=LiveRefFrame(settings:row.settings,ordinal:row.ordinal+i,scales:row.scales,
                    activeMV:row.activeMV,rearmMV:row.rearmMV,timing:row.timing,header:v,
                    bytes:row.bytes,pair:row.pair,segment:1)
            try history.append(f,seconds:Double(i+1))
            let kept=min(i+1,16)
            precondition(history.hits==2*(i+1) && history.frames.count==2*kept)
            for depth in InputDepth.allCases {
                let plan=TriggerBufferPlan(depth:depth)
                precondition(plan.paired==(depth != .one))
                precondition(plan.needsNext(hits:history.hits,hit:f.hit,cancelled:false)==(history.hits<depth.rawValue))
                precondition(!plan.needsNext(hits:history.hits,hit:false,cancelled:false))
                precondition(!plan.needsNext(hits:history.hits,hit:true,cancelled:true))
            }
            for (j,visible) in history.frames.enumerated() {
                let expected=j.isMultiple(of:2) ? a:row
                let ordinal=f.ordinal-kept+1+j/2
                precondition(visible.ordinal==ordinal && visible.id==2*ordinal+j%2 &&
                             visible.label=="\(ordinal).\(1+j%2)" && visible.segment==j%2 &&
                             visible.bytes==expected.bytes && visible.zero==expected.zero)
            }
        }
    }
    /// The driver's own times of one batch arm that keeps no lease.
    static func cycle(_ v:[UInt64],_ decoder:LiveRefDecoder,ordinal:Int,hit:Bool,_ clock:inout UInt64)throws->LiveRefCycle {
        var t=PXIeLiveRefTrailer()
        t.firstOrdinal=UInt32(ordinal);t.leaseFirst=t.firstOrdinal;t.ordinal=t.firstOrdinal
        t.beganUS=clock;t.leaseBeganUS=clock
        t.diagnosticBiasUS=decoder.settings.diagnostic ? 30000:0
        t.armedUS=clock+UInt64(decoder.entryWaitUS)+1000
        t.observedUS=t.armedUS+(v[4]&0xffffffff)-(v[28]&0xffffffff)
        t.capturedUS=max(clock+(v[4]>>32),t.observedUS)+2000
        t.readUS=t.capturedUS+(hit ? 6000:0)
        t.publishedUS=t.readUS+100
        clock=t.publishedUS+250
        return try LiveRefCycle(t,first:ordinal,ordinal:ordinal)
    }
    /// The trigger anywhere in the record: one edge at three rates, and pairs.
    static func freePositions(_ file:FullRecordInput,_ id:FleetBinding,_ config:StreamFrontPlan)throws {
        var clock:UInt64=1000,records=0,refused=0
        func expected(_ points:Int,_ at:Int)->Int {
            16*min(points/16-1,Int((Double(points/16*at)/1000).rounded()))
        }
        func check(_ s:LiveRefSettings,_ at:Int,ordinal:Int,prior:UInt64,hit:Bool)throws->LiveRefFrame {
            let before=expected(s.points,at),d=s.io.divider
            precondition(s.position==at && s.freePosition && s.visibleBefore==before)
            precondition(s.leadTicks==(s.transferGroups+before/2)/8*d && s.trailTicks==((2*s.transferGroups-before/2)/8+8)*d+1)
            precondition(s.route==UInt64(0x58000000|at<<12|d)<<32)
            let decoder=try LiveRefDecoder(s,front:config)
            var data=try file.read(s.headerWords*8)
            if hit {for _ in 0..<s.segments {data.append(try file.read(4*s.points))}}
            let v=FullAnalogAudit.words(data,0,s.headerWords)
            let proof=try cycle(v,decoder,ordinal:ordinal,hit:hit,&clock)
            let f=try decoder.decode(Array(v.prefix(16)),data,ordinal:ordinal,prior:prior,cycle:proof)
            precondition(f.hit==hit)
            guard hit else {return f}
            for part in [f.firstFrame,f].compactMap({$0}) {
                precondition(part.zero>=Double(before) && part.zero<Double(before+2) && part.points==s.points)
                let plot=try LiveRefDisplay(part,enabled:false).canvasFrame()
                precondition(plot.count==s.points && abs(plot.startS!*1e9+part.zero*s.io.sampleNS)<1e-3*Double(d))
                for zoom in [1,8,64] {
                    let axis=LiveRefAxis(s,frame:part,zoom:zoom)
                    precondition(axis.left>=0 && axis.left+axis.width<=Double(s.points)+1e-6)
                    precondition(abs(axis.timeNS(axis.marker))<1e-6*Double(d))
                }
                records+=1
            }
            // More than the slack of the programmed STOP away from here.
            for other in [0,120,250,500,750,880,1000] where abs(expected(s.points,other)-before)>=256 {
                var wrong=s
                wrong.position=other
                let reader=try LiveRefDecoder(wrong,front:config)
                reject {_=try reader.decode(Array(v.prefix(16)),data,ordinal:ordinal,prior:prior,cycle:proof)}
                refused+=1
            }
            return f
        }
        for points in LiveRefSettings.sizes {
            for d in [1,38,2500] {for at in [0,1,333,940,1000] {
                var s=LiveRefSettings(id:id,input:d==1 ? 1:0,rising:true,steps:-16,points:points,hold:true,batch:true)
                s.io.divider=d
                s.position=at
                _=try check(s,at,ordinal:1,prior:0,hit:at != 940)
            }}
            for at in [0,333,1000] {
                var s=LiveRefSettings(id:id,input:0,rising:true,steps:-16,points:points,hold:true,batch:true,dual:true)
                s.position=at
                var prior:UInt64=0
                for ordinal in 1...2 {
                    let f=try check(s,at,ordinal:ordinal,prior:prior,hit:true)
                    precondition(f.firstFrame != nil && f.transfers>=4)
                    prior=f.lastReference
                }
            }
        }
        // One spelling per position, and none where a test needs its place.
        var s=LiveRefSettings(id:id,input:0,rising:true,steps:-16,points:4096,hold:true,batch:true)
        for at in 0...1000 {
            s.position=at
            precondition(s.position==at && s.choice != nil && s.freePosition != [250,500,750].contains(at))
            precondition(s.freePosition || (s.route==nil && s.permille==0))
            let word=at%10==0 ? "pre\(at/10)":"pre\(at/10).\(at%10)"
            precondition(LiveRefSettings.position(word)==at)
        }
        for word in ["pre","pre-1","pre100.1","pre101","pre050","pre50.0","pre12.55","pre1e1","pre 5","50","prenan","preinf"] {
            precondition(LiveRefSettings.position(word)==nil)
        }
        for value in [-1,1001,250,500,750] {
            var bad=s
            bad.quarter=PXIeFreePosition
            bad.permille=value
            precondition(bad.choice==nil)
        }
        s.position=333
        let changes:[(inout LiveRefSettings)->Void]=[
            {$0.hold=false;$0.diagnostic=true},{$0.quarter=2},{$0.quarter=5},{$0.io.clockPilot=true}
        ]
        for change in changes {
            var bad=s
            change(&bad)
            precondition(bad.choice==nil)
        }
        print("Live REF: \(records) records at free positions decoded, \(refused) wrong positions refused")
    }
    /// Pairs on a 1 kHz signal with a 5 ms holdoff. The engine was seen in
    /// state 13 between the records, which no other arm may report.
    static func holdoffs(_ file:FullRecordInput,_ id:FleetBinding,_ config:StreamFrontPlan)throws {
        var clock:UInt64=1000,refused=0
        for points in LiveRefSettings.sizes {
            var s=LiveRefSettings(id:id,input:0,rising:true,steps:-16,points:points,hold:true,batch:true,dual:true,holdoff:.us5000)
            s.position=900
            let decoder=try LiveRefDecoder(s,front:config)
            var prior:UInt64=0
            for ordinal in 1...4 {
                let hit=ordinal<3,stopped=ordinal==3
                var data=try file.read(s.headerWords*8)
                if hit {for _ in 0..<2 {data.append(try file.read(4*points))}}
                let v=FullAnalogAudit.words(data,0,40),seen=Int(v[8]>>32),done=Int(v[4]&0xffffffff)
                precondition(seen&0x2000 != 0 && v[7]&0xffffffff==(hit ? 10:5))
                let proof=try cycle(v,decoder,ordinal:ordinal,hit:hit,&clock)
                func decode(_ data:Data,_ reader:LiveRefDecoder?=nil)throws->LiveRefFrame {
                    try (reader ?? decoder).decode(FullAnalogAudit.words(data,0,16),data,ordinal:ordinal,prior:prior,
                                                   stopRequested:stopped,cycle:proof)
                }
                let f=try decode(data)
                precondition(f.hit==hit && f.partial != hit && f.cancelled==stopped)
                if hit {precondition(f.pair!.spacingNS>=5e6 && f.pair!.spacingNS<7.1e6)}
                // The end of the last one lies beyond the shortened window.
                if ordinal==4 {precondition(done>=3_995_000+4900 && done<4_015_000)}
                // Without a holdoff this state is an error, on a hit or a stop.
                // The ticket names the holdoff too, so restate it first.
                var plain=s
                plain.holdoff = .off
                let reader=try LiveRefDecoder(plain,front:config)
                var other=data
                let ticket=try plain.request(ordinal)
                withUnsafeBytes(of:ticket.littleEndian) {other.replaceSubrange(16..<24,with:$0)}
                reject {_=try decode(other,reader)}
                other[69] &= ~0x20   // word 8, upper half, state 13
                precondition((try? decode(other,reader)) != nil || ordinal==4)
                // States 12 and 14 never appear, and only a finished record leads to 13.
                for bit:UInt8 in [0x10,0x40] {
                    var bad=data
                    bad[69] ^= bit
                    reject {_=try decode(bad)}
                    refused+=1
                }
                if !hit {
                    var bad=data
                    bad[30*8]=0
                    reject {_=try decode(bad)}
                    for late in [3_994_999,4_020_000] where ordinal==4 {
                        var bad=data
                        withUnsafeBytes(of:UInt32(late).littleEndian) {bad.replaceSubrange(32..<36,with:$0)}
                        reject {_=try decode(bad)}
                    }
                }
                prior=f.lastReference
            }
        }
        var slow=LiveRefSettings(id:id,input:0,rising:true,steps:-16,points:65536,hold:true,batch:true,quarter:2,dual:true)
        slow.io.divider=2500
        let decoder=try LiveRefDecoder(slow,front:config)
        var partial:LiveRefFrame?
        for ordinal in 1...2 {
            let hit=ordinal==2
            var data=try file.read(slow.headerWords*8)
            if hit {for _ in 0..<2 {data.append(try file.read(4*slow.points))}}
            let v=FullAnalogAudit.words(data,0,40)
            let proof=try cycle(v,decoder,ordinal:ordinal,hit:hit,&clock)
            let frame=try decoder.decode(Array(v.prefix(16)),data,ordinal:ordinal,prior:0,cycle:proof)
            if let partial {
                precondition(frame.hit && frame.follows(partial) && frame.firstFrame != nil)
            } else {
                precondition(!frame.hit && frame.partial && !frame.cancelled &&
                             frame.discardedAtStop==0 && (3_880_000..<3_900_000).contains(frame.waitUS))
                partial=frame
            }
        }
        print("Live REF: divided pair expiry, prefill and rearm decoded")
        print("Live REF: 12 pairs with a holdoff decoded, \(refused) foreign states refused")
    }
    static func pairs(_ file:FullRecordInput,_ id:FleetBinding,_ config:StreamFrontPlan,
                      ordinal:inout Int,prior:inout UInt64) throws {
        var clock:UInt64=1000
        for points in [4096,16384,65536] {for q in 1...3 {
            var h=LiveRefHistory()
            for m in 0...6 {
                let diagnostic=m>=5,hit=m<2 || m==6,partial=(3...5).contains(m)
                let s=LiveRefSettings(id:id,input:q%2,rising:q==2,steps:q==2 ? -16:16,points:points,
                                      diagnostic:diagnostic,hold:!diagnostic,batch:true,quarter:q,
                                      dual:true,incompleteTest:m==5,
                                      holdoff:diagnostic ? InputHoldoff(rawValue:q)!:points>=16384 && q==3 ? .us20000:.off)
                let decoder=try LiveRefDecoder(s,front:config)
                // The largest paired receipt spans more than one file reader
                // page. Assemble it in memory without changing archive limits.
                var data=try file.read(PXIeLiveRefPairWords*8)
                if hit {
                    for _ in 0..<2 {data.append(try file.read(4*points))}
                }
                precondition(data.count<=PXIeLiveRefTrailerOffset)
                let v=FullAnalogAudit.words(data,0,40)
                ordinal+=1
                let proof=try cycle(v,decoder,ordinal:ordinal,hit:hit,&clock)
                func decode(_ data:Data) throws ->LiveRefFrame {
                    try decoder.decode(FullAnalogAudit.words(data,0,16),data,ordinal:ordinal,prior:prior,
                                       stopRequested:m==4,cycle:proof)
                }
                let f=try decode(data)
                precondition(f.hit==hit && f.partial==partial && f.cancelled==(m==4))
                if m==2 || m==4 {try lateStops(data,decode)}
                if diagnostic || (points>=16384 && q==3) {
                    precondition(s.holdoff != .off)
                    var invalid=s
                    invalid.dual=false
                    precondition(invalid.choice==nil)
                    var changed=data
                    changed[23]^=4
                    reject {_=try decode(changed)}
                }
                if let last=h.latest,!diagnostic {precondition(f.follows(last))}
                if m>=4,q != 3 {
                    precondition(v[25]==6<<32 && v[24]>0)
                    for offset in [25*8,25*8+4] {
                        var bad=data
                        bad[offset]^=1
                        reject {_=try decode(bad)}
                    }
                    if m==4 {
                        var stale=data
                        stale[24*8+4]^=1
                        precondition((try? decode(stale).follows(h.latest!)) != true)
                    }
                }
                if m==4 {reject {_=try decoder.decode(Array(v.prefix(16)),data,ordinal:ordinal,prior:prior,cycle:proof)}}
                if !diagnostic {try h.append(f,seconds:Double(clock)*1e-6)}
                if hit {
                    let a=f.firstFrame!
                    precondition(a.id != f.id && a.reference<f.reference && a.lastReference==f.reference)
                    precondition(a.bytes != f.bytes && a.points==points && f.points==points)
                    precondition(a.zero==f.zero && a.zero>=Double(s.visibleBefore))
                    precondition(f.pair?.idleTicks==20)
                    if m==0 {
                        // Move only the second TDC phase by one sample.
                        var offset=data
                        let fine=(33...35).first {v[$0]>>61==5}!
                        offset[8*fine+1]^=1
                        let shifted=try decode(offset)
                        precondition(shifted.firstFrame!.zero==a.zero &&
                            abs(abs(shifted.pair!.spacingNS-f.pair!.spacingNS)-0.4)<1e-6)
                        try pairHistory(shifted)
                    }
                    if m==6 {precondition(v[38]>UInt64(1<<29))}
                    precondition(f.transfers==(m==1 ? 8:4))
                    reject { _=try decode(data.dropLast(4*points)) }
                    // Payload, per-segment read count, cross-slot tags, cursor and step proof.
                    for offset in [320,320+4*points,37*8,37*8+4,20*8+7,32*8+7,33*8+7,34*8+7,35*8+7,36*8+7,38*8,39*8+3] {
                        var bad=data
                        bad[offset]^=(offset%8==7 ? 0x20:1)
                        reject({_=try decode(bad)},line:UInt(offset))
                    }
                } else {
                    precondition(f.bytes.isEmpty && f.firstFrame==nil && f.lastReference==prior)
                    for index in 32..<40 {
                        var bad=data
                        bad[index*8]=1
                        reject {_=try decode(bad)}
                    }
                }
                var bad=s
                bad.quarter=0;precondition(bad.choice==nil)
                bad=s;bad.dual=false
                if let single=try? LiveRefDecoder(bad,front:config) {
                    reject {_=try single.decode(Array(v.prefix(16)),data,ordinal:ordinal,prior:prior,cycle:proof)}
                }
                prior=f.lastReference
            }
            precondition(h.hits==4 && h.waits==1 && h.partials==2 && h.attempts==5 && h.frames.count==4)
            precondition(Set(h.frames.map(\.id)).count==4 && h.frames.map(\.segment)==[0,1,0,1])
        }}
        let single=LiveRefSettings(id:id,input:1,rising:false,steps:16,points:4096)
        let decoder=try LiveRefDecoder(single,front:config)
        let data=try file.read(256+4*4096)
        ordinal+=1
        let f=try decoder.decode(FullAnalogAudit.words(data,0,16),data,ordinal:ordinal,prior:prior)
        precondition(f.hit && f.firstFrame==nil && f.header[25]>>32==2)
        prior=f.lastReference
        print("Live REF paired records: both slots, history, timing, incomplete waits, STOP and single-slot handoff passed")
    }
    static func frontIO(_ file:FullRecordInput,_ id:FleetBinding,_ profile:StreamFrontPlan,band:Int) throws {
        var count=0
        for source in LiveRefIO.Source.allCases {
            for filter in LiveRefIO.Reject.allCases {
                for pin:UInt32 in 0...1 {
                    for event in LiveRefIO.Event.allCases {
                        for rising in [false,true] {
                            let io=LiveRefIO(source:source,reject:filter,event:event,pin:pin,
                                      clockOut:(event.rawValue+(rising ? 1:0))%2==1,bandMHz:band==20 ? nil:UInt32(band))
                            let input=source == .local ? Int(event.rawValue%2):0
                            let setup=LiveRefSettings(id:id,input:input,rising:rising,steps:io.digital ? 0:16,
                                    points:4096,hold:true,batch:true,quarter:2,io:io)
                            if io.key==UInt32.max {
                                precondition(setup.choice==nil)
                                continue
                            }
                            if io.key==0 || (source == .trig && event == .done && !rising) {continue}
                            let decoder=try LiveRefDecoder(setup,front:profile)
                            let data=try file.read(256+4096*4)
                            let v=FullAnalogAudit.words(data,0,32)
                            var t=PXIeLiveRefTrailer()
                            t.firstOrdinal=1;t.leaseFirst=1;t.ordinal=1
                            t.beganUS=100;t.leaseBeganUS=100
                            t.armedUS=UInt64(decoder.entryWaitUS)+1100
                            t.observedUS=t.armedUS+(v[4]&0xffffffff)-(v[28]&0xffffffff)
                            t.capturedUS=max(100+(v[4]>>32),t.observedUS)+2000
                            t.readUS=t.capturedUS+6000;t.publishedUS=t.readUS+100
                            let cycle=try LiveRefCycle(t,first:1,ordinal:1)
                            func decode(_ page:Data)throws->LiveRefFrame {
                                try decoder.decode(FullAnalogAudit.words(page,0,16),page,ordinal:1,prior:0,cycle:cycle)
                            }
                            let f=try decode(data)
                            precondition(f.hit && f.timing?.hasFineTime == !io.coarse)
                            precondition(io.inputPin.map {io.event == .off || $0 != io.pin} ?? true)
                            precondition(io.eventBytes==Int(v[11]))
                            precondition((f.measuredAtRef != nil)==io.localComparator)
                            precondition(io.analogCorrection==io.localComparator)
                            if count==0 {
                                var mismatched=setup
                                mismatched.io.bandMHz=band==20 ? 175:nil
                                reject {_=try LiveRefDecoder(mismatched,front:profile)}
                                mismatched.io.bandMHz=500
                                precondition(mismatched.choice==nil)
                            }
                            precondition(f.points==4096 && f.transfers==(input==1 && rising ? 4:2))
                            for at in [28*8+4,26*8+4,11*8,5*8,20*8,9*8+4] {
                                var corrupt=data
                                corrupt[at] ^= at==20*8 ? 128:1
                                reject {_=try decode(corrupt)}
                            }
                            count+=1
                        }
                    }
                }
            }
        }
        precondition(count==(band==20 ? 307:308))
        print("Front I/O at \(band) MHz: \(count) DriverKit frames and \(6*count) corrupted receipts checked in Swift")
    }

    static func dcCalibration(_ file:FullRecordInput,_ id:FleetBinding,_ profile:StreamFrontPlan,_ band:UInt32?)throws {
        var checks=0
        for ch in 0...1 {for rising in [false,true] {for slot:UInt32 in 1...5 {
            let s=LiveRefSettings(id:id,input:ch,rising:rising,steps:rising ? -16:16,
                 points:65536,diagnostic:true,batch:true,quarter:2,io:LiveRefIO(dcSlot:slot,bandMHz:band))
            for i in 0..<8 {
                var bad=s
                switch i {
                case 0:bad.quarter=3
                case 1:bad.diagnostic=false;bad.hold=true
                case 2:bad=LiveRefSettings(id:id,input:ch,rising:rising,steps:s.steps,points:4096,
                                           diagnostic:true,batch:true,quarter:2,io:s.io)
                case 3:bad.io.clockOut=true
                case 4:bad.io.event = .done
                case 5:bad.dual=true
                case 6:bad.io.dcSlot=6
                default:bad.io.dcSlot=0
                }
                precondition(bad.choice==nil)
            }
            var crossed=s
            crossed.io.bandMHz=band==nil ? 300:nil
            reject {_=try LiveRefDecoder(crossed,front:profile)}
            let decoder=try LiveRefDecoder(s,front:profile)
            let data=try file.read(256+65536*4)
            let v=FullAnalogAudit.words(data,0,32)
            var t=PXIeLiveRefTrailer()
            t.firstOrdinal=1;t.leaseFirst=1;t.ordinal=1
            t.beganUS=100;t.leaseBeganUS=100;t.diagnosticBiasUS=30000
            t.armedUS=UInt64(decoder.entryWaitUS+s.io.dcMoves*15000)+1100+(band==nil ? 0:30000)
            t.observedUS=t.armedUS+(v[4]&0xffffffff)-(v[28]&0xffffffff)
            t.capturedUS=max(100+(v[4]>>32),t.observedUS)+2000
            t.readUS=t.capturedUS+6000;t.publishedUS=t.readUS+100
            let cycle=try LiveRefCycle(t,first:1,ordinal:1)
            func decode(_ page:Data)throws->LiveRefFrame {
                try decoder.decode(FullAnalogAudit.words(page,0,16),page,ordinal:1,prior:0,cycle:cycle)
            }
            let f=try decode(data)
            precondition(f.hit && f.settings.io.dcSlot==slot && f.points==65536 && f.measuredAtRef != nil)
            precondition(abs(decoder.dcModelMV!-Double(Int(slot)-3)*62.5)<2)
            for at in [28*8+5,27*8,27*8+4,31*8+4] {
                var bad=data;bad[at]^=1;reject {_=try decode(bad)}
            }
            checks+=1
        }}}
        let hash=String(repeating:"e",count:64)
        func records(_ perturb:Int=0)throws->LiveRefDC.Checked {
            var points=[LiveRefDC.Reading]()
            for n in 0..<LiveRefDC.count {
                let s=LiveRefDC.request(id,n,bandMHz:band)!
                let slot=Int(s.io.dcSlot!),v=Double(slot-3)*62.5
                let gain=n%2==0 ? 1.02:0.985
                let x=v+0.4*sin(Double(n))
                let d=n%2==0 ? 0.73 : -0.19
                let odd=x*gain+d/2+(perturb==1 && n>30 ? 5:0)
                points.append(.init(ordinal:n+31,input:1-s.input,slot:slot,rising:s.rising,
                    reference:UInt64(20000+n*1024),modelMV:v,evenMV:x-d/2,oddMV:odd,
                    noiseMV:1.24,driftMV:perturb==2 && n==45 ? 10:1.5,bandMHz:band))
            }
            if perturb==3 {points.swapAt(4,20)}
            if perturb==4 {points.removeLast()}
            if perturb==7 {points[0].bandMHz=band==nil ? 175:nil}
            return try LiveRefDC(id:id,tableSHA256:hash,boot:"a",readings:points)
                .checked(for:id,boot:perturb==5 ? "b":"a",hash:perturb==6 ? "bad":hash,
                         bandMHz:perturb==8 ? (band==nil ? 300:nil):band)
        }
        let fit=try records()
        precondition(fit.fits.allSatisfy{$0.apply && $0.afterMV<0.01})
        precondition(abs(fit.fits[0].ratio-1.02)<1e-6 && abs(fit.fits[1].ratio-0.985)<1e-6)
        precondition(fit.bandwidthMHz==Int(band ?? 20))
        for bad in 1...8 {reject {_=try records(bad)}}
        print("Internal self-calibration at \(band ?? 20) MHz: \(checks) receipts, 48 ADC levels, bindings and outliers checked")
    }

    static var clockAlignment:Int {1 | (227<<1) | (4<<10) | (254<<14) | (15<<25)}
    static func external(_ file:FullRecordInput,_ id:FleetBinding,_ front:StreamFrontPlan)throws {
        for hz in [10000000,1250000000,1687499123,2500000000] {
            let q=ClockCheck.Request(hz==10000000 ? .clk10:.sample,hz)!
            precondition(pxieLiveClockHz(q.key)==hz && pxieLiveClockSource(q.key)==q.source.code)
            let f=q.expected
            let status:[String:Int]=[
                "PCICommand":0,"LiveClockProtocol":2,"ClockInputProtocol":2,
                "ClockInputAlignment":clockAlignment,"ClockInputAlignUS":720000,
                "LiveClockPreAlignment":clockAlignment,"LiveClockPostAlignment":clockAlignment,
                "LiveClockPreAlignUS":720000,"LiveClockPostAlignUS":720001,
                "ClockInputReady":1,"ClockInputResult":1,"ClockInputRestored":1,
                "ClockInputFailure":0,"ClockInputMode":q.source.code,"ClockInputHz":hz,
                "ClockInputFirst":f,"ClockInputSecond":f+1,
                "ClockInputLow":q.source == .sample ? f-1:0,"ClockInputHigh":q.source == .sample ? f+1:0,
                "LiveClockKey":Int(q.key),"LiveClockRestored":1,"LiveClockVerified":1,"LiveClockStatus":0,
                "LiveClockResult":1,"LiveClockFirst":f,"LiveClockSecond":f,
                "LiveClockEndFirst":f-1,"LiveClockEndSecond":f+1,
                "LiveClockBefore":156250,"LiveClockAfter":156249,
                "LiveClockSwitchUS":1300000,"LiveClockCaptureUS":4200000]
            let e=q.source == .sample ? f:0
            var proof=status
            proof["LiveClockArmFirst"]=f
            proof["LiveClockArmSecond"]=f+1
            for stage in ["LiveClock","LiveClockArm","LiveClockEnd"] {
                proof[stage+"Low"]=e
                proof[stage+"High"]=e
            }
            precondition(!q.verifiedCapture(status))
            precondition(q.verifiedCapture(proof))
            var stale=proof
            stale["LiveClockProtocol"]=1
            precondition(!q.qualified(stale))
            let pairs=["LiveClockFirst","LiveClockSecond","LiveClockArmFirst","LiveClockArmSecond",
                       "LiveClockEndFirst","LiveClockEndSecond"]
            for key in pairs {
                var edge=proof
                edge[key]=f+15
                precondition(q.verifiedCapture(edge))
                for other in pairs where other != key {
                    var mismatch=edge
                    mismatch[other]=f-2
                    precondition(!q.verifiedCapture(mismatch))
                }
            }
            for key in proof.keys {
                var broken=proof;broken[key]=Int.min;precondition(!q.verifiedCapture(broken))
                broken[key]=nil;precondition(!q.verifiedCapture(broken))
            }
            for quarter in 1...3 {
                let points=[4096,16384,65536][quarter-1]
                let s=LiveRefSettings(id:id,input:1,rising:false,steps:16,points:points,hold:true,
                                      quarter:quarter,io:LiveRefIO(clockInput:q))
                let decoder=try LiveRefDecoder(s,front:front)
                let d=try file.read(256+points*4)
                func decode(_ bytes:Data)throws->LiveRefFrame {
                    try decoder.decode(FullAnalogAudit.words(bytes,0,16),bytes,ordinal:1,prior:0)
                }
                let row=try decode(d)
                let view=try LiveRefDisplay(row,enabled:true)
                let axis=LiveRefAxis(s,frame:row,zoom:4)
                precondition(row.hit && row.measuredAtRef==nil && view.measuredAtRef==nil)
                precondition(view.enabled && view.tracks.allSatisfy {$0.dc==nil})
                let plain=try LiveRefDisplay(row,enabled:false)
                precondition(!plain.enabled && plain.tracks.allSatisfy {$0.fit==nil && $0.dc==nil})
                precondition(plain.tracks.map(\.raw)==view.tracks.map(\.raw))
                // Keep the decoded metadata and substitute a known clocked
                // trace for the display only. The other channel is flat.
                var words=[Int16]()
                for j in 0..<(points/2) {
                    let t=Double(2*j)/Double(q.rate)
                    let u=t+1/Double(q.rate)+61e-12
                    let a=200*sin(2*Double.pi*71.56e6*t)
                    let b=202*sin(2*Double.pi*71.56e6*u)
                    words += [Int16(a.rounded()) << 6,Int16(b.rounded()) << 6,0,0]
                }
                let derived=LiveRefFrame(settings:row.settings,ordinal:row.ordinal,scales:row.scales,
                    activeMV:row.activeMV,rearmMV:row.rearmMV,timing:row.timing,header:row.header,
                    bytes:words.withUnsafeBytes {Data($0)})
                let adjusted=try LiveRefDisplay(derived,enabled:true)
                let track=adjusted.tracks[0]
                precondition(abs((track.fit?.pair.skewPS ?? 0)-61)<2.5)
                precondition(track.mv.startIndex==80 && track.mv.endIndex==points-80)
                precondition(adjusted.tracks[1].fit==nil && adjusted.tracks[1].dc==nil)
                precondition(track.raw==derived.millivolts(0))
                if quarter==1 {
                    let lines=adjusted.csv().split(separator:"\n")
                    precondition(lines.count==points+1 && lines[0]=="time_ns,CH0_mV,CH1_mV,CH0_interleave_mV")
                    precondition(lines[1].hasSuffix(",") && lines[points].hasSuffix(",") && !lines[81].hasSuffix(","))
                    let delta=Double(lines[2].split(separator:",")[0])!-Double(lines[1].split(separator:",")[0])!
                    precondition(abs(delta-1e9/Double(q.rate))<1e-8)
                }
                precondition(abs(axis.timeNS(axis.marker))<1e-8)
                precondition(abs(row.timeNS(points-1)-row.timeNS(0)-Double(points-1)*1e9/Double(q.rate))<1e-8)
                for byte in [8*10+4,8*26,8*26+4,8*28+4] {
                    var x=d;x[byte]^=1
                    reject {_=try decode(x)}
                }
                var incompatible=s;incompatible.io.event = .done;precondition(incompatible.choice==nil)
                incompatible=s;incompatible.batch=true;precondition(incompatible.choice==nil)
                incompatible=s;incompatible.io.source = .pfi0;precondition(incompatible.choice==nil)
                incompatible=s;incompatible.io.reject = .high;precondition(incompatible.choice==nil)
                incompatible=s;incompatible.hold=false;precondition(incompatible.choice==nil)
                incompatible=s;incompatible.quarter=0;precondition(incompatible.choice==nil)
            }
        }
        print("CLK IN: 12 complete trigger and DMA frames, 4 time scales and invalid clock receipts checked")
    }
    /// Full records of the virtual card, taken through the production
    /// decoder. The samples are then replaced by a known 5 GS/s waveform.
    static func oneChannel(_ file:FullRecordInput,_ id:FleetBinding,_ front:StreamFrontPlan,band:Int)throws {
        var checked=0
        for input in 0...1 {for rising in [false,true] {for full in [false,true] {
            var io=LiveRefIO(oneChannel:OneChannel(input)!)
            io.bandMHz=band==20 ? nil:UInt32(band)
            let s=LiveRefSettings(id:id,input:input,rising:rising,steps:rising ? -16:16,
                                  points:65536,diagnostic:true,traverse:full,quarter:2,io:io)
            var wrong=s
            wrong.io.oneChannel=OneChannel(1-input)
            precondition(wrong.choice==nil)
            for pos in [0,1,3] {wrong=s;wrong.quarter=pos;precondition(wrong.choice==nil)}
            wrong=s;wrong.batch=true;precondition(wrong.choice==nil)
            if band != 20 {precondition(s.choice==nil);continue}
            for step in -25...25 {
                wrong=LiveRefSettings(id:id,input:input,rising:rising,steps:step,points:65536,
                                      diagnostic:true,traverse:full,quarter:2,io:io)
                precondition((wrong.choice != nil)==(full ? abs(step)<=24:step==s.steps))
            }
            let decoder=try LiveRefDecoder(s,front:front)
            let data=try file.read(256+s.points*4)
            let row=try decoder.decode(FullAnalogAudit.words(data,0,16),data,ordinal:1,prior:0)
            precondition(row.hit && row.inputs==[input] && row.points==131072 && row.header[22] != 0)
            precondition(row.millivolts(input).count==131072 && row.millivolts(1-input).isEmpty)
        }}}
        for input in 0...1 {for trigger in 0...1 {for quarter in 1...3 {
            let one=OneChannel(input)!,points=[4096,16384,65536][quarter-1]
            var io=LiveRefIO(oneChannel:one)
            io.bandMHz=band==20 ? nil:UInt32(band)
            let s=LiveRefSettings(id:id,input:trigger,rising:trigger==0,steps:trigger==0 ? 16:-16,points:points,
                                  hold:true,quarter:quarter,io:io)
            precondition(s.choice != nil && s.io.sampleNS==0.2 && s.density==2 && s.io.baseClock==0x10df)
            precondition(s.route==UInt64(pxieLiveOneKey(UInt32(input),UInt32(band))) && s.io.analogCorrection==(band==20))
            let decoder=try LiveRefDecoder(s,front:front)
            var plain=s;plain.io=LiveRefIO(bandMHz:io.bandMHz)
            let data=try file.read(256+points*4)
            func decode(_ page:Data)throws->LiveRefFrame {
                try decoder.decode(FullAnalogAudit.words(page,0,16),page,ordinal:1,prior:0)
            }
            let row=try decode(data)
            precondition(row.hit && row.inputs==[input] && row.points==2*points && row.millivolts(input).count==2*points)
            precondition(row.millivolts(1-input).isEmpty && row.value(0,input:1-input).isNaN)
            // The factory row of this mode, not the two-input row.
            if quarter==1 && band==20 {
                let pair=try LiveRefDecoder(LiveRefSettings(id:id,input:trigger,rising:trigger==0,steps:16,points:4096),front:front)
                let a=decoder.scales[input],b=pair.scales[input]
                precondition(abs(a.mvPerCode/b.mvPerCode-(input==0 ? 1.0025:1.0035))<1e-6 &&
                             abs(a.zeroMV-b.zeroMV-(input==0 ? 1.25:-6.5))<1e-4)
                precondition(a.columns==[0,2,1,3] && a.offsetDAC==b.offsetDAC)
                precondition(decoder.scales[1-input]==pair.scales[1-input])
            }
            // One instant: twice the index, half the interval.
            let fraction=row.timing!.groupFraction
            precondition(abs(row.zero-2*(Double(s.visibleBefore)+2*fraction))<1e-9)
            precondition(abs(row.timeNS(4)-row.timeNS(0)-0.8)<1e-9)
            let axis=LiveRefAxis(s,frame:row,zoom:1)
            precondition(axis.width==Double(2*points) && abs(axis.timeNS(axis.marker))<1e-8)
            precondition((row.measuredAtRef != nil)==(input==trigger))
            let display=try LiveRefDisplay(row,enabled:true)
            let canvas=try display.canvasFrame()
            precondition(display.common==0..<row.points && display.tracks[1-input].mv.isEmpty)
            precondition(canvas.channels==[ScopeFrame.pairNames[input]] && canvas.count==row.points)
            precondition(canvas.metadata.details["adcOrderVerified"]=="false")

            // Cores A, C, B, D at 0, 200, 400 and 600 ps.
            func record(_ late:[Double])->LiveRefFrame {
                var words=[Int16]()
                words.reserveCapacity(2*points)
                for g in 0..<(points/2) {
                    for column in 0..<4 {
                        let t=(Double(g)*800+late[column])*1e-12
                        words.append(Int16((300*sin(2*Double.pi*181.3e6*t)).rounded())<<6)
                    }
                }
                return LiveRefFrame(settings:row.settings,ordinal:1,scales:row.scales,activeMV:row.activeMV,
                    rearmMV:row.rearmMV,timing:row.timing,header:row.header,bytes:words.withUnsafeBytes {Data($0)})
            }
            let good=record([0,400,200,600]),scale=row.scales[input]
            let mv=good.millivolts(input)
            for i in stride(from:0,to:2*points,by:37) {
                let ideal=300*sin(2*Double.pi*181.3e6*Double(i)*200e-12)
                precondition(abs((mv[i]-scale.zeroMV)/scale.mvPerCode-ideal)<=0.51 && mv[i]==good.value(i,input:input))
            }
            if points>=16384 {
                let exact=try OneChannel.Cores(good,toneHz:181e6)
                precondition(exact.orderConfirmed==true && exact.worstPS!<1.5 && abs(exact.toneHz!-181.3e6)<2000)
                let skewed=try OneChannel.Cores(record([0,412,193,600]),toneHz:181e6)
                precondition(skewed.orderConfirmed==true && abs(skewed.worstPS!-12)<1.5)
                // Lanes in column order, and two inputs that never changed mode.
                for wrong in [[0.0,200,400,600],[0,400,0,400],[0,600,200,400]] {
                    let cores=try OneChannel.Cores(record(wrong),toneHz:181e6)
                    precondition(cores.orderConfirmed==false)
                }
            }
            // Every CSV row carries the code and the core that sampled it.
            let rows=one.csv(good).split(separator:"\n").map {$0.split(separator:",").map(String.init)}
            precondition(rows.count==2*points+1 && rows[0]==["time_ns","CH\(input)_mV","code","core"])
            for i in stride(from:0,to:2*points,by:101) {
                let at=rows[i+1],column=OneChannel.order[i%4],group=i/4
                let t=(Double(group)*800+[0.0,400,200,600][column])*1e-12
                precondition(at.count==4 && at[3]==["A","C","B","D"][i%4])
                precondition(Int(at[2])!==Int((300*sin(2*Double.pi*181.3e6*t)).rounded()))
                precondition(abs(Double(at[0])!-good.timeNS(i))<=5.1e-5 && abs(Double(at[1])!-mv[i])<=5.1e-5)
            }
            precondition(OneChannel(1-input)!.csv(good).isEmpty)
            let untuned=try OneChannel.Cores(good,toneHz:nil)
            precondition(untuned.orderConfirmed==nil && untuned.worstPS==nil)

            let line=["live-ref-5gs","2","0x1","2","ch\(input)","\(trigger)",trigger==0 ? "rising":"falling",trigger==0 ? "40":"-40",
                      "\(2*points)","pre\(25*quarter)","band\(band)","record.csv"]
            precondition(OneChannel.Request(line,id:id)!.settings==s && OneChannel.Request(line,id:id)!.toneHz==nil)
            let tone=OneChannel.Request(line+["181.25"],id:id)?.toneHz
            precondition(tone==(points>=16384 ? 181.25e6:nil))
            for (k,value) in [(4,"0"),(5,"2"),(6,"up"),(7,"41"),(7,"252.5"),(7,"nan"),(7,"1e30"),(8,"\(points)"),(8,"262144"),
                              (9,"pre0"),(10,"band350"),(11,"")] {
                var bad=line;bad[k]=value;precondition(OneChannel.Request(bad,id:id)==nil)
            }
            for tail in [["1"],["501"],["nan"],["181.3","1"]] {precondition(OneChannel.Request(line+tail,id:id)==nil)}
            precondition(OneChannel.Request(Array(line.dropLast()),id:id)==nil)

            for byte in [8*10+4,8*26,8*26+4,8*28+4,256] {
                var bad=data;bad[byte]^=1
                reject {_=try decode(bad)}
            }
            // A two-input receipt never decodes as one input, or the reverse.
            if band==20 {
                let other=try LiveRefDecoder(plain,front:front)
                reject {_=try other.decode(FullAnalogAudit.words(data,0,16),data,ordinal:1,prior:0)}
            }
            for k in 0...8 {
                var bad=s
                switch k {
                case 0:bad.batch=true;bad.diagnostic=true
                case 1:bad.hold=false
                case 2:bad.quarter=0
                case 3:bad.io.clockOut=true
                case 4:bad.io.source = .trig
                case 5:bad.io.reject = .high
                case 6:bad.io.divider=2
                case 7:bad.io.dcSlot=3
                default:bad.io.clockInput=ClockCheck.Request(.clk10,10_000_000)
                }
                precondition(bad.choice==nil)
            }
            let proof:[String:Int]=["OneChannelProtocol":1,"PCICommand":0,"OneChannelKey":Int(io.key),"OneChannelMode":input==0 ? 8:10,
                "OneChannelLanes":0x01010101,"OneChannelPreAlignment":clockAlignment & ~1 & ~(511<<1) | (226<<1),
                "OneChannelPostAlignment":clockAlignment & ~1 & ~(511<<1) | (226<<1),
                "OneChannelPreAlignUS":860000,"OneChannelPostAlignUS":861000,"OneChannelStage":4,"OneChannelHomeStage":4,
                "OneChannelError":0,"OneChannelHomeError":0,"OneChannelStatus":0,"OneChannelCaptureUS":52000,
                "OneChannelElapsed":1800000,"OneChannelRestored":1,"OneChannelVerified":1]
            precondition(OneChannel.supported(proof) && one.verifiedCapture(proof,io.key))
            var multi=s
            multi.batch=true
            precondition(RecordRing.supports(multi) && multi.samples==s.points*2 && multi.inputs==[input])
            reject {_=try multi.request(1)}
            _=try multi.request(1,multiRecord:true)
            var long=proof
            long["OneChannelStreaming"]=1;long["MultiRecordIO"]=Int(io.key)
            long["OneChannelCaptureUS"]=7_000_000_000;long["OneChannelElapsed"]=7_001_800_000
            precondition(one.verifiedCapture(long,io.key,streaming:true) && !one.verifiedCapture(long,io.key))
            var early=long
            early["OneChannelElapsed"]=1_800_000;early["OneChannelCaptureUS"]=0
            precondition(!one.verifiedCapture(early,io.key,streaming:true))
            let proofFields=["End":1,"Proof":Int(PXIeRecordRingIdleProof),"Restored":1,"Fault":0,"Arms":0,
                             "Triggers":0,"Published":0,"Overwritten":0,"Discarded":0]
            for (key,value) in proofFields {early["MultiRecord"+key]=value}
            precondition(one.verifiedCapture(early,io.key,streaming:true))
            for (key,value) in proofFields {
                var stale=early;stale["MultiRecord"+key]=value+1
                precondition(!one.verifiedCapture(stale,io.key,streaming:true))
            }
            for key in ["OneChannelLanes","OneChannelStreaming","MultiRecordIO","OneChannelElapsed"] {
                var bad=long;bad[key]=Int.min
                precondition(!one.verifiedCapture(bad,io.key,streaming:true))
            }
            precondition(!one.verifiedCapture(proof,OneChannel(1-input)!.key(UInt32(band))) && !OneChannel(1-input)!.verifiedCapture(proof,io.key))
            for key in proof.keys where key != "OneChannelProtocol" {
                var bad=proof;bad[key]=Int.min;precondition(!one.verifiedCapture(bad,io.key))
                bad[key]=nil;precondition(!one.verifiedCapture(bad,io.key))
            }
            var bad=proof
            for lanes in [0x01010102,0x02050800,0x0b0b0b0b,0xffffffff] {
                bad["OneChannelLanes"]=lanes;precondition(!one.verifiedCapture(bad,io.key))
            }
            // The refusal of an alignment is a complete receipt of its own.
            var reply=[UInt64](repeating:0,count:16)
            func pair(_ a:Int,_ b:Int)->UInt64 {UInt64(a)|UInt64(b)<<32}
            reply[0]=UInt64(PXIeStampAPI);reply[1]=id.registryID;reply[2]=pair(Int(io.key),one.mode)
            reply[3]=pair(5,4);reply[4]=pair(0,proof["OneChannelPostAlignment"]!);reply[5]=pair(3000,860000)
            reply[7]=pair(1,20);reply[9]=pair(4,0);reply[12]=900000;reply[14]=1;reply[15]=UInt64(PXIeLiveOneTag)
            precondition(OneChannel.isRefusal(reply) && !OneChannel.isRefusal(Array(row.header.prefix(16))))
            let refused=try one.refusal(reply,id:id,key:io.key)
            precondition(refused == .refused(stage:1,fault:5))
            for k in [1,2,3,9,11,14,15] {
                var bad=reply;bad[k]^=(k==3 ? 1<<32:1)
                reject {_=try one.refusal(bad,id:id,key:io.key)}
            }
            checked+=1
        }}}
        precondition(OneChannel(2)==nil && (0..<8).map(OneChannel.offset)==[0,4,2,6,8,12,10,14])
        print("One-channel 5 GS/s at \(band) MHz: \(checked) records, core order, factory scale and receipts passed")
    }
    static func panelOutputChecks(_ id:FleetBinding)throws {
        func pair(_ x:Int,_ y:Int)->UInt64 {UInt64(x)|UInt64(y)<<32}
        precondition(PanelOutput.Source.allCases.map(\.rawValue)==["pfi1-1k","clk-out"])
        for source in PanelOutput.Source.allCases {
            let square=source == .square
            for n in [Int.min,-1,0,Int(UInt32.max)+1,Int.max] {precondition(PanelOutput.token(source,n)==nil)}
            let key=PanelOutput.token(source,7)!
            precondition(key==pair(7,square ? 0x4f555401:0x4f555402))
            func decoded(_ w:[UInt64])throws->PanelOutput {
                try PanelOutput(w,id:id,source:source,round:7,afterOrdinal:11)
            }
            func make(_ polls:Int,_ end:Int,_ us:Int,_ active:Bool=true)->[UInt64] {
                let reads=active ? 104+5*(polls+(square ? 1:0)):99
                let writes=active ? (square ? 5:2):0
                let began=active ? UInt64(50_000_000_000):0
                return [UInt64(PXIeStampAPI),id.registryID,key,pair(0,end),pair(11,polls),pair(reads,writes),
                        pair(active ? 1:0,1),pair(1,1),UInt64(us),active ? pair(square ? 0x10df:0x10db,0):0,
                        pair(1,1),0x4f555432,began,began+UInt64(min(30,us)),active ? began+UInt64(us)+15:0]
            }
            let done=make(200,1,4_005_000)
            let r=try decoded(done)
            precondition(r.end == .finished && r.armed && r.elapsedUS==4_005_000 && r.source==source)
            var p=["PCICommand":0,"LiveRefOrdinal":11,"LiveRefInFlight":0]
            for (key,value) in r.published {p["PanelOutput"+key]=value}
            precondition(r.matches(p))
            for key in Array(p.keys) {
                var bad=p
                bad[key]! += 1
                precondition(!r.matches(bad))
                bad[key]=nil
                if key != "LiveRefInFlight" {precondition(!r.matches(bad))}
            }
            for i in done.indices {
                var bad=done
                bad[i] ^= 0x8000000080000000
                reject {_=try decoded(bad)}
            }
            for w in [Array(done.dropLast()),done+[0],make(201,1,4_005_000),make(200,1,3_999_999),
                      make(180,1,4_500_000),make(0,1,4_000_000),make(0,1,0,false),make(0,2,1,false),
                      make(25,3,499_999),make(1,4,40_000)] {reject {_=try decoded(w)}}
            for (index,value) in [(12,0),(13,done[12]-1),(14,done[12]+done[8]-1),
                                  (13,done[12]+done[8]+1),(14,done[12]+4_500_000),(14,UInt64.max)] {
                var bad=done
                bad[index]=value
                reject {_=try decoded(bad)}
            }
            var echoed=done
            echoed[9] |= UInt64(0x130)<<32
            if square {_=try decoded(echoed)} else {reject {_=try decoded(echoed)}}
            let stop=try decoded(make(0,2,0,false)),loss=try decoded(make(25,3,500_000))
            precondition(stop.end == .stop && !stop.armed && loss.armed && loss.end == .heartbeat)
            for i in 0..<200 {
                let stopped=try decoded(make(i,2,i*20_000))
                precondition(stopped.end == .stop && stopped.armed)
            }
        }
        print("Independent PFI 1 and CLK OUT receipts, two timeouts, 400 stops and stale bindings passed")
    }
    static func toneChecks(_ id:FleetBinding)throws -> ADCSurvey {
        let file=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
        precondition(file.count==32128)
        let header=FullAnalogAudit.words(file,0,16)
        let table=try CalibrationReport(card:"A",entry:456,meta:header) {key,n in
            FullAnalogAudit.words(file,128+n*(key-PXIeCalibrationFirst),n/8)
        }
        let setup=try ADCTone.Setup(table,id:id)
        let meta=FullAnalogAudit.words(file,28800,16)
        let body:[UInt32]=file.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            (0..<800).map {raw.loadUnaligned(fromByteOffset:28928+4*$0,as:UInt32.self)}
        }
        func read(_ m:[UInt64],_ b:[UInt32])throws->ADCTone {
            try ADCTone(m,payload:b,setup:setup,round:1,afterOrdinal:5)
        }
        let a=try read(meta,body)
        let burst=try burstChecks(setup,a)
        precondition(a.allSlotsCandidate && !a.trimsApplied && a.slots.count==4 && a.frames.count==8)
        precondition(a.slots.allSatisfy {abs($0.peakMHz-193.7)<0.15 && $0.controlRMS==0 && $0.clipped==0 &&
            $0.peaks.allSatisfy {abs($0-300)<1} && $0.explained.allSatisfy {$0>0.9999}})
        try JSONEncoder().encode(a).write(to:URL(fileURLWithPath:CommandLine.arguments[2]+".json"))
        var p=["PCICommand":0,"LiveRefInFlight":0,"LiveRefOrdinal":5]
        for (k,v) in a.published {p["Tone"+k]=v}
        precondition(a.matches(p))
        for k in p.keys {var q=p;q[k]!+=1;precondition(!a.matches(q))}
        reject {_=try read(Array(meta.dropLast()),body)}
        reject {_=try read(meta,Array(body.dropFirst()))}
        for bad in [Int.min,-1,0,Int(UInt32.max)+1,Int.max] {precondition(ADCTone.token(bad)==nil)}
        reject {_=try ADCTone(meta,payload:body,setup:setup,round:2,afterOrdinal:5)}
        reject {_=try ADCTone(meta,payload:body,setup:setup,round:1,afterOrdinal:6)}
        for i in 0..<32 {
            var h=meta
            h[i/2] |= UInt64(0xffffffff)<<(32*(i%2))
            reject {_=try read(h,body)}
        }
        for i in body.indices {
            var b=body;b[i]=UInt32.max
            reject {_=try read(meta,b)}
        }
        var direct=body,directHeader=meta
        for i in stride(from:0,to:800,by:100) {direct[i+1]|=2;direct[i+3]=4}
        directHeader[8]-=8;directHeader[12]=0
        let d=try read(directHeader,direct)
        precondition(d.allSlotsCandidate)
        for k in 0...5 {
            var b=body
            for j in 0..<24 {
                let i=4+4*j
                switch k {
                case 0:b[200+i]=body[i]
                case 1:b[600+i]=100
                case 2:b[400+i]=511
                case 3:b[i]=body[300+i]
                case 4:for n in 2...5 {b[100*n+i]=UInt32(truncatingIfNeeded:Int(sin(Double(j)*1.1)*280))&1023}
                default:for n in 0...7 {b[100*n+i]=0}
                }
            }
            let wrong=try read(meta,b)
            precondition(!wrong.allSlotsCandidate && !wrong.slots[0].candidate && ADCBurst.request(after:wrong)==nil)
            precondition(wrong.slots.dropFirst().allSatisfy {$0.candidate})
            let rejected=try ADCBalance.inspect(ADCSurvey(screen:wrong,burst:nil),stopped:{false}) {_ in
                preconditionFailure("A rejected tone cannot start a core map")
            }
            precondition(rejected?.state == .absent && rejected?.channels.isEmpty==true)
        }
        print("ADC tone receipts passed, 32 metadata fields, 800 payload faults and 6 negative signal controls")
        return ADCSurvey(screen:a,burst:burst)
    }
    static func temperatureChecks(_ id:FleetBinding)throws {
        func pair(_ a:Int,_ b:Int)->UInt64 {UInt64(a)|(UInt64(b)<<32)}
        func record(_ round:Int,_ ordinal:Int,_ c:Int)->[UInt64] {
            let reply=0x012a0000|c
            return [UInt64(PXIeStampAPI),id.registryID,BoardTemperature.token(round)!,
                    pair(0,1),pair(0,reply),pair(reply,c),pair(1,3),pair(89,1),
                    302,pair(1,1),pair(1,1),pair(0x544d5031,ordinal)]
        }
        for n in [Int.min,-1,0,Int(UInt32.max)+1,Int.max] {precondition(BoardTemperature.token(n)==nil)}
        let v=record(2,13,37)
        func parse(_ words:[UInt64])throws->BoardTemperature {
            try BoardTemperature(words,id:id,round:2,afterOrdinal:13)
        }
        let value=try parse(v)
        precondition(value.celsius==37 && value.result == .reading && value.elapsedUS==302)
        var high=v
        high[4]=pair(0x812a0000,0x812a0025)
        high[5]=pair(0x812a0025,37)
        let observed=try parse(high)
        precondition(observed.celsius==37 && observed.result == .reading)
        high[4]=pair(0x812b0000,0x812a0025)
        reject {_=try parse(high)}
        var fields=["PCICommand":0,"LiveRefOrdinal":13]
        for (k,v) in value.published {fields["Temperature"+k]=v}
        precondition(value.matches(fields))
        for k in fields.keys {
            var f=fields;f[k] = -1
            precondition(!value.matches(f))
        }
        for n in v.indices {
            var bad=v;bad[n]=UInt64.max
            reject {_=try parse(bad)}
            reject {_=try parse(Array(v.prefix(n)))}
        }
        var untouched=v
        untouched[3]=pair(0,2);untouched[4]=0x100;untouched[5]=0
        untouched[6]=1;untouched[7]=85;untouched[10]=1
        let idle=try parse(untouched)
        precondition(idle.celsius==nil && idle.result == .unknownPort)
        for code in 0...255 {
            var w=record(2,13,code)
            if !(1...125).contains(code) {
                reject {_=try parse(w)}
                w[3]=pair(0,5);w[5] &= 0xffffffff;w[10]=1
            }
            let parsed=try parse(w)
            precondition(parsed.celsius==((1...125).contains(code) ? code:nil))
        }
        var old=v
        old[4]=pair(37,37);old[5]=pair(37,37)
        old[6]=pair(1,1);old[7]=pair(87,1)
        reject {_=try parse(old)}
        old[3]=pair(0,4);old[5]=37;old[10]=1
        let repeated=try parse(old)
        precondition(repeated.result == .unchanged && repeated.celsius==nil)
        var dirty=v
        dirty[5]=pair(0x12a0025,37);dirty[4]=pair(0,0x12a0026)
        reject {_=try parse(dirty)}
        dirty[3]=pair(0,3);dirty[5] &= 0xffffffff;dirty[10]=1
        let changed=try parse(dirty)
        precondition(changed.result == .unknownData && changed.celsius==nil)
        let w=BoardTemperature.Window(start:v,end:record(3,277,39))
        let saved=try JSONEncoder().encode(w)
        let decoded=try JSONDecoder().decode(BoardTemperature.Window.self,from:saved)
        let range=try decoded.verify(id,first:14,through:277)
        precondition(range.start==value && range.drift==2 && range.delta(value)==nil)
        let next=try BoardTemperature(record(4,277,43),id:id,round:4,afterOrdinal:277)
        let stale=try BoardTemperature(record(4,276,43),id:id,round:4,afterOrdinal:276)
        precondition(range.delta(next)==4 && range.delta(stale)==nil)
        for bad in [record(2,277,34),record(4,277,37),record(3,276,38),[]] {
            reject {_=try BoardTemperature.Window(start:v,end:bad).verify(id,first:14,through:277)}
        }
        reject {_=try w.verify(id,first:15,through:277)}
        reject {_=try w.verify(id,first:Int.min,through:277)}
        print("Local thermometer: guarded receipts, 256 raw bytes and calibration boundaries passed")
    }
    static func clockChecks(_ id:FleetBinding)throws {
        for hz in [Int.min,0,9999999,10000001,1249999999,2500000001,Int.max] {
            for source in ClockCheck.Source.allCases {precondition(ClockCheck.Request(source,hz)==nil)}
        }
        func pair(_ a:Int,_ b:Int)->UInt64 {UInt64(a)|(UInt64(b)<<32)}
        for source in ClockCheck.Source.allCases {
            let ref=source == .clk10,sample=source == .sample
            let q=ClockCheck.Request(source,sample ? 1_500_000_000:10_000_000)!
            let f=q.expected
            let writes=sample ? 23:ref ? 18:4
            let align=sample || ref ? pair(1+2*clockAlignment,1+2*720000):pair(1,1)
            let v:[UInt64]=[UInt64(PXIeStampAPI),id.registryID,q.token,pair(0,1),
                pair(156249,156250),pair(f,f+1),sample ? pair(f-1,f+2):0,pair(q.source.mux,0x10df),
                ref || sample ? 13:0,pair(0,1),pair(137,writes),1_294_511,
                pair(0x20e24,156250),align,pair(1,1),0x434c4b31]
            let result=try ClockCheck(v,id:id,request:q)
            precondition(result.adcHz==f*16000+8000 && !result.matches([:]))
            for n in [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15] {
                var d=v;d[n]=UInt64.max
                reject {_=try ClockCheck(d,id:id,request:q)}
            }
            reject {_=try ClockCheck(Array(v.prefix(15)),id:id,request:q)}
            var gap=v
            gap[3]=pair(0,3);gap[5]=0;gap[6]=0;gap[14]=1
            if source == .pxi10 {reject {_=try ClockCheck(gap,id:id,request:q)};continue}
            var drift=v
            drift[3]=pair(0,7);drift[10]=pair(137,writes+2);drift[14]=1
            reject {_=try ClockCheck(drift,id:id,request:q)}
            let stopped=try ClockCheck(drift,id:id,request:q,armReply:true)
            precondition(stopped.result == .armDrift && !stopped.canArm)
            var decline:[String:Int]=[
                "PCICommand":0,"LiveClockProtocol":2,
                "ClockInputProtocol":2,"ClockInputMode":source.code,"ClockInputHz":q.hz,
                "ClockInputBefore":156249,"ClockInputAfter":156250,"ClockInputFirst":f,"ClockInputSecond":f+1,
                "ClockInputLow":sample ? f-1:0,"ClockInputHigh":sample ? f+2:0,"ClockInputStatus":0,
                "ClockInputResult":7,"ClockInputReady":0,"ClockInputRestored":1,
                "ClockInputWrites":writes+2,"ClockInputElapsed":1_294_511,"ClockInputFailure":0,
                "ClockInputAt":0x20e24,"ClockInputLast":156250,
                "ClockInputAlignment":clockAlignment,"ClockInputAlignUS":720000,
                "ClockInputAlignStage":4,"ClockInputAlignError":0,"ClockInputADCInitial":0x10805,
                "ClockInputADCWrites":227,"ClockInputPatternWrites":4,"ClockInputTrimWrites":254,
                "ClockInputArmFirst":0,"ClockInputArmSecond":0,"ClockInputArmLow":0,"ClockInputArmHigh":0,
                "ClockInputArmAlignment":clockAlignment,"ClockInputArmAlignUS":861000]
            precondition(stopped.matches(decline))
            for key in decline.keys {
                var missing=decline;missing[key]=nil
                precondition(!stopped.matches(missing))
                missing[key]=Int.min;precondition(!stopped.matches(missing))
            }
            decline["ClockInputArmFirst"]=f
            decline["ClockInputArmSecond"]=f+1
            if sample {
                precondition(stopped.matches(decline))
                decline["ClockInputArmLow"]=f-1;decline["ClockInputArmHigh"]=f+1
            }
            precondition(!stopped.matches(decline))
            decline["ClockInputArmSecond"]=f-16
            precondition(stopped.matches(decline))
            drift[10]=pair(137,writes)
            reject {_=try ClockCheck(drift,id:id,request:q,armReply:true)}
            let empty=try ClockCheck(gap,id:id,request:q)
            precondition(empty.adcHz==nil && empty.result == .noSignal)
            gap[3]=pair(0,4);gap[5]=pair(f-1563,f)
            _=try ClockCheck(gap,id:id,request:q)
            gap[5]=pair(f-1562,f)
            reject {_=try ClockCheck(gap,id:id,request:q)}
            if ref {
                gap[3]=pair(0,2);gap[9]=pair(8,1);gap[5]=0;gap[10]=pair(211,16)
                _=try ClockCheck(gap,id:id,request:q)
                gap[9]=pair(0,1)
                reject {_=try ClockCheck(gap,id:id,request:q)}
            }
        }
    }
    static func main() throws {
        precondition(!TriggerBufferPlan(depth:.one).needsNext(hits:1,hit:true,cancelled:false))
        precondition(!TriggerBufferPlan(depth:.four).needsNext(hits:1,hit:true,cancelled:false))
        let file=try FullRecordInput(URL(fileURLWithPath:CommandLine.arguments[1]))
        let head=try file.read(16*8+28672+16*8+16*8+PXIeAnalogBytes)
        var cursor=0
        func words(_ n:Int)->[UInt64] {
            defer {cursor+=n*8}
            return FullAnalogAudit.words(head,cursor,n)
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
        let p=TomicProfile(table,card:"A",registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:p,meta:words(16))
        let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20)!
        let front=try AnalogReport(test:.front,profile:p.qualified(preset)!,meta:words(16),words:words(PXIeAnalogBytes/8))
        let config=StreamFrontPlan(binding:273,table:table,trim:trim,front:front)
        let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        for rate in RollingRate.allCases where !rate.singleOnly {
            let d=rate.divisor
            var s=LiveRefSettings(id:id,input:0,rising:true,steps:16,points:4096,hold:true,batch:true,quarter:2)
            s.io.divider=d
            for band:UInt32 in [175,300] {
                var wide=s
                wide.io.bandMHz=band
                precondition(wide.choice != nil && !RecordRing.supports(wide))
                precondition(wide.route == (UInt64(0x52460000|d)<<32 | UInt64(pxieLiveIOWithBand(0,band))))
                wide.io.clockOut=true
                precondition(wide.choice==nil)
            }
            let decoder=try LiveRefDecoder(s,front:config)
            precondition(s.route==UInt64(0x52460000|d)<<32 && s.leadTicks==612*d)
            let t=AnalogTiming(digitalStart:1,reference:UInt64(1+700*d),divisor:d)!
            precondition(t.referenceGroup==5600 && t.groupFraction==0)
            var payload=Data(count:4096*4)
            payload[4]=64
            let sample=LiveRefFrame(settings:s,ordinal:1,scales:decoder.scales,activeMV:0,rearmMV:0,
                                    timing:t,header:[],bytes:payload)
            let plot=try LiveRefDisplay(sample,enabled:true).canvasFrame()
            precondition(plot.count==4096 && plot.channels==ScopeFrame.streamPairLabels(d))
            precondition(abs(plot.intervalS!*rate.samplesPerSecond-1)<1e-10)
            precondition(sample.value(1,input:0)==decoder.scales[0].zeroMV+decoder.scales[0].mvPerCode)
            precondition(sample.millivolts(0)[1]==sample.value(1,input:0))
        }
        try priorDisplay(id)
        try clockChecks(id)
        try panelOutputChecks(id)
        try temperatureChecks(id)
        let survey=try toneChecks(id)
        let coreMap=try coreMapChecks(id)
        try balanceChecks(survey,coreMap)
        try liveBus(file,id,config)
        try external(file,id,config)
        try frontIO(file,id,config,band:20)
        try oneChannel(file,id,config,band:20)
        var bands:[(UInt32?,StreamFrontPlan)]=[(nil,config)]
        for band in [175,300] {
            let bytes=try file.read(128+PXIeAnalogBytes)
            let wider=TomicFrontPreset(rangeMV:1000,bandMHz:band)!
            let capture=try AnalogReport(test:.front,profile:p.qualified(wider)!,
                     meta:FullAnalogAudit.words(bytes,0,16),words:FullAnalogAudit.words(bytes,128,PXIeAnalogBytes/8))
            let fast=StreamFrontPlan(binding:273,table:table,trim:trim,front:capture)
            try frontIO(file,id,fast,band:band)
            try oneChannel(file,id,fast,band:band)
            bands.append((UInt32(band),fast))
        }
        for (band,front) in bands {try dcCalibration(file,id,front,band)}
        for (band,front) in bands.dropFirst() {
            for input in 0...1 {for rising in [false,true] {
                var last:UInt64=0
                for (index,level) in [-24,-16,0,16,24].enumerated() {
                    let s=LiveRefSettings(id:id,input:input,rising:rising,steps:level,points:65536,
                        diagnostic:true,traverse:true,io:LiveRefIO(bandMHz:band))
                    let reader=try LiveRefDecoder(s,front:front)
                    let data=try file.read(256+4*s.points)
                    let frame=try reader.decode(FullAnalogAudit.words(data,0,16),data,ordinal:index+1,prior:last)
                    precondition(frame.hit && frame.settings==s)
                    last=frame.lastReference
                    reject {_=try LiveRefDecoder(s,front:config)}
                    for k in 0...6 {
                        var bad=s
                        switch k {
                        case 0:bad.io.clockOut=true
                        case 1:bad.io.event = .done
                        case 2:bad.io.dcSlot=3
                        case 3:bad.io.reject = .low
                        case 4:bad.quarter=2
                        case 5:bad.hysteresis = .wide
                        default:bad.io.source = .trig
                        }
                        precondition(bad.choice==nil)
                    }
                }
            }}
        }
        print("Two wide presets: 40 full comparator steps and 280 invalid combinations checked")
        try alignment(id,front:config)
        var board=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,detail:"",version:309)
        let owner=FleetCoordinator()
        reject {_=try owner.begin(.liveReference,on:id,inventory:[board])}
        board.liveRefAvailable=true
        let lease=try owner.begin(.liveReference,on:id,inventory:[board])
        reject {_=try owner.begin(.reset,on:id,inventory:[board])}
        reject {_=try owner.begin(.liveReference,on:id,inventory:[board])}
        owner.retire([id.serviceID],known:[id])
        precondition(lease.cancelled(id))
        owner.finish(lease)
        var ordinal=0,prior:UInt64=0,hits=0
        for points in LiveRefSettings.sizes {
            for input in 0...1 {
                for step in 0..<5 {
                    let rising=step==4 ? input==0:step>=2
                    let hit=step==4 || step%2==1
                    let s=LiveRefSettings(id:id,input:input,rising:rising,steps:rising ? -16:16,points:points,diagnostic:step==4)
                    let decoder=try LiveRefDecoder(s,front:config)
                    let data=try file.read(PXIeLiveRefWords*8+(hit ? points*4:0))
                    let reply=FullAnalogAudit.words(data,0,16)
                    ordinal+=1
                    let row=try decoder.decode(reply,data,ordinal:ordinal,prior:prior)
                    if points==4096 && step<=1 {try display(row)}
                    if step==1 {
                        var set=LiveRefHistory()
                        try set.append(row,seconds:0.1)
                        var next=row
                        for n in 1...40 {
                            var proof=next.header
                            proof[14]=next.lastReference
                            next=LiveRefFrame(settings:row.settings,ordinal:row.ordinal+n,scales:row.scales,
                                activeMV:row.activeMV,rearmMV:row.rearmMV,timing:row.timing,header:proof,bytes:row.bytes)
                            try set.append(next,seconds:Double(n))
                        }
                        precondition(set.frames.count==32 && set.attempts==41 && set.hits==41)
                        precondition(set.frames[0].id==row.id+9 && set.frames.last?.id==next.id)
                        reject {try set.append(next,seconds:43)}
                    }
                    if step==4 {
                        var set=LiveRefHistory()
                        reject {try set.append(row,seconds:0.2)}
                    }
                    precondition(row.hit==hit && row.ordinal==ordinal && row.settings==s)
                    precondition(row.points==(hit ? points:0) && row.millivolts(1).count==row.points)
                    if hit {
                        hits+=1
                        if points==4096 && step==4 {try testOrders(row,decoder:decoder,data:data)}
                        precondition(row.timeNS(points/2) <= 0 && row.timeNS(points/2+2)>0)
                        precondition(row.reference>prior && row.reference==row.lastReference)
                        for i in 0...1 {
                            let x=row.millivolts(i),scale=row.scales[i]
                            for j in [0,1,points/2,points/2+1,points-1] {
                                let offset=PXIeLiveRefWords*8+8*(j/2)+4*i+2*(j%2)
                                let code=Int16(bitPattern:UInt16(data[offset])|UInt16(data[offset+1])<<8)>>6
                                precondition(x[j]==scale.mv(Int(code)))
                                precondition(row.value(j,input:i)==x[j])
                            }
                        }
                    } else {precondition(row.lastReference==prior && row.timing==nil)}
                    reject {_=try decoder.decode(reply,data,ordinal:ordinal+1,prior:prior)}
                    reject {_=try decoder.decode(reply,data,ordinal:ordinal,prior:prior+1)}
                    reject {_=try decoder.decode(reply,data.dropLast(),ordinal:ordinal,prior:prior)}
                    for offset in [0,8,16,24,40,48,56,64,80,88,112,120,135,143,151,159,167,184,208,216,240]+(hit ? [256,data.count-2]:[]) {
                        var bad=data
                        bad[offset]^=(128..<168).contains(offset) ? 0x20:1
                        reject({_ = try decoder.decode(FullAnalogAudit.words(bad,0,16),bad,ordinal:ordinal,prior:prior)},line:UInt(offset))
                    }
                    prior=row.lastReference
                }
            }
        }
        precondition(hits==18 && ordinal==30)
        var held=LiveRefSettings(id:id,input:1,rising:true,steps:-16,points:16384,hold:true)
        held.diagnostic=true
        reject {_=try held.request(ordinal+1)}
        held.diagnostic=false
        let decoder=try LiveRefDecoder(held,front:config)
        var monitor=LiveRefHistory()
        for mode in [1,2,3,5,6,8] {
            ordinal+=1
            let hit=[3,6,8].contains(mode)
            let data=try file.read(256+(hit ? held.points*4:0))
            let reply=FullAnalogAudit.words(data,0,16)
            let frame=try decoder.decode(reply,data,ordinal:ordinal,prior:prior,stopRequested:mode>1)
            precondition((frame.measuredAtRef != nil)==frame.hit)
            if mode<=2 {
                try monitor.append(frame,seconds:4.25+0.25*Double(mode-1))
                precondition(monitor.waits==1 && monitor.waitingRatio!>0.88 && monitor.waitingRatio!<0.95)
            } else {reject {try monitor.append(frame,seconds:8.0)}}
            precondition(frame.cancelled==(mode==2) && frame.hit==hit)
            if !hit {
                try lateStops(data) { page in
                    try decoder.decode(FullAnalogAudit.words(page,0,16),page,ordinal:ordinal,prior:prior,stopRequested:mode>1)
                }
            }
            if mode==1 {
                precondition(frame.header[13]>UInt32.max && frame.waitUS>=PXIeLiveRefHoldUS)
                // A long rolling run can precede a quiet hardware arm. Its
                // cursor is never a valid timeout cursor for this new arm.
                let long=LiveRefRollingStop(epoch:6,ordinal:ordinal,method:RollingRate.mb200.pairSelector!,
                                            stop:121400799552,frames:16732)
                let next=try LiveRefDecoder(held,profile:config.qualified(),binding:id.serviceID,rolling:long)
                var words=frame.header
                words[24]=long.stop
                words[25]=0
                func quiet(_ d:LiveRefDecoder)throws->LiveRefFrame {
                    let page=words.withUnsafeBytes {Data($0)}
                    return try d.decode(Array(words.prefix(16)),page,ordinal:ordinal,prior:prior)
                }
                reject {_=try quiet(decoder)}
                let accepted=try quiet(next)
                precondition(accepted.rolling==long && !accepted.hit)
                words[13]=long.stop
                reject {_=try quiet(next)}
                words[29]=long.stop
                reject {_=try quiet(next)}
            }
            if mode==2 {
                // Quiet STOP is handled on the first safe look.
                precondition(frame.header[24]>UInt32.max && (12500..<25000).contains(frame.waitUS))
                reject {_=try decoder.decode(reply,data,ordinal:ordinal,prior:prior)}
            }
            if hit {precondition(frame.timing!.referenceGroup>Int(UInt32.max)/8)}
            if mode>=5 {
                precondition(frame.waitUS>=PXIeLiveRefHoldUS && !frame.cancelled)
                if hit {precondition(frame.timing!.referenceGroup>Int(UInt32.max))}
            }
            if frame.hit {hits+=1}
            prior=frame.lastReference
        }
        precondition(hits==21 && ordinal==36)
        print("Live REF held mode verified 64-bit cursor, early STOP, expiry and completed event during STOP")
        print("Live REF driver → desktop verified \(hits) triggers, \(ordinal-hits) quiet arms, 3 widths, stale and corrupt frames")
        var clock:UInt64=100
        for input in 0...1 {
            for rising in [false,true] {
                for level in [-24,-16,0,16,24] {
                    let span=LiveRefSettings(id:id,input:input,rising:rising,steps:level,points:65536,
                                             diagnostic:true,traverse:true)
                    let reader=try LiveRefDecoder(span,front:config)
                    let data=try file.read(256+4*span.points)
                    ordinal+=1
                    let frame=try reader.decode(FullAnalogAudit.words(data,0,16),data,ordinal:ordinal,prior:prior)
                    precondition(frame.hit)
                    prior=frame.lastReference
                }
                for diagnostic in [false,true] {
                    let settings=LiveRefSettings(id:id,input:input,rising:rising,steps:rising ? -16:16,
                                                 points:16384,diagnostic:diagnostic,hold:!diagnostic,batch:true)
                    let reader=try LiveRefDecoder(settings,front:config)
                    var h=LiveRefHistory()
                    let first=ordinal+1
                    let leaseBegan=clock
                    for n in 0..<4 {
                        let hit=diagnostic || n%2==1
                        let data=try file.read(256+(hit ? 4*settings.points:0))
                        let reply=FullAnalogAudit.words(data,0,16)
                        let header=FullAnalogAudit.words(data,0,32)
                        ordinal+=1
                        var t=PXIeLiveRefTrailer()
                        t.firstOrdinal=UInt32(first)
                        t.leaseFirst=UInt32(first)
                        t.leaseBeganUS=leaseBegan
                        t.diagnosticBiasUS=diagnostic ? 30000:0
                        t.ordinal=UInt32(ordinal)
                        t.beganUS=clock
                        t.armedUS=clock+(header[31]>>32)-(diagnostic ? 60000:0)+1000
                        t.observedUS=t.armedUS+(header[4]&0xffffffff)-(header[28]&0xffffffff)
                        t.capturedUS=max(clock+(header[4]>>32),t.observedUS)+2000
                        t.readUS=t.capturedUS+(hit ? 7000:0)
                        t.publishedUS=t.readUS+100
                        clock=t.publishedUS+250
                        let proof=try LiveRefCycle(t,first:first,ordinal:ordinal)
                        let f=try reader.decode(reply,data,ordinal:ordinal,prior:prior,cycle:proof)
                        precondition(f.hit==hit && f.cycle==proof)
                        reject { _=try reader.decode(reply,data,ordinal:ordinal,prior:prior) }
                        var wrong=t
                        wrong.renewalOffered=1
                        reject {
                            let early=try LiveRefCycle(wrong,first:first,ordinal:ordinal)
                            _=try reader.decode(reply,data,ordinal:ordinal,prior:prior,cycle:early)
                        }
                        wrong=t
                        wrong.leaseFirst=UInt32(ordinal+1)
                        reject { _=try LiveRefCycle(wrong,first:first,ordinal:ordinal) }
                        wrong=t
                        wrong.leaseBeganUS=clock
                        reject { _=try LiveRefCycle(wrong,first:first,ordinal:ordinal) }
                        if let old=h.latest?.cycle {
                            wrong=t
                            wrong.leaseFirst=UInt32(ordinal)
                            wrong.leaseBeganUS=t.beganUS
                            let stale=try LiveRefCycle(wrong,first:first,ordinal:ordinal)
                            precondition(stale.gap(after:old)==nil)
                        }
                        t.capturedUS=t.observedUS-1
                        reject { _=try LiveRefCycle(t,first:first,ordinal:ordinal) }
                        if diagnostic {reject {try h.append(f,seconds:100)}}
                        else {
                            try h.append(f,seconds:Double(clock)*1e-6)
                            precondition((h.lastGapUS != nil)==(n>0))
                        }
                        prior=f.lastReference
                    }
                }
            }
        }
        precondition(ordinal==88)
        print("Live REF: 20 full transitions, 32 batch arms, timing proofs and seven invalid handshake conditions checked")
        for points in LiveRefSettings.sizes {
            for quarter in 1...3 {
                for i in 0...2 {
                    let hit=i>0,step=i==2
                    let s=LiveRefSettings(id:id,input:1,rising:!step,steps:step ? 20:-16,
                                          points:points,diagnostic:step,traverse:step,quarter:quarter)
                    let decoder=try LiveRefDecoder(s,front:config)
                    ordinal+=1
                    let data=try file.read(256+(hit ? points*4:0))
                    let reply=FullAnalogAudit.words(data,0,16)
                    let f=try decoder.decode(reply,data,ordinal:ordinal,prior:prior)
                    precondition(f.hit==hit && s.visibleBefore==points*quarter/4)
                    if hit {
                        precondition(f.transfers==(step ? 2:4))
                        let ref=Double(points*quarter/4)
                        precondition(f.zero>=ref && f.zero<ref+2 && f.measuredAtRef != nil)
                        precondition(abs(f.timeNS(0)+ref*0.4+f.timing!.nominalOffsetPS/1000)<1e-8)
                        for zoom in [1,2,8,64] {
                            var changed=s
                            changed.quarter=quarter==1 ? 3:1
                            let axis=LiveRefAxis(changed,frame:f,zoom:zoom)
                            precondition(axis.left>=0 && axis.left+axis.width<=Double(points))
                            precondition(abs(axis.timeNS(axis.marker))<1e-9)
                            precondition(axis.sample(axis.marker,count:points)==Int(f.zero.rounded()))
                            if zoom==1 {
                                precondition(axis.left==0 && axis.timeNS(0)==f.timeNS(0))
                                precondition(axis.sample(1,count:points)==points-1)
                            } else {precondition(abs(axis.marker-Double(quarter)/4)<1e-10)}
                        }
                        var damaged=data
                        damaged[20*8+1]^=0x10
                        reject {_=try decoder.decode(reply,damaged,ordinal:ordinal,prior:prior)}
                    }
                    for other in [-1,0,1,2,3,4] where other != quarter {
                        var alt=s
                        alt.quarter=other
                        reject {
                            let fake=try LiveRefDecoder(alt,front:config)
                            _=try fake.decode(reply,data,ordinal:ordinal,prior:prior)
                        }
                    }
                    prior=f.lastReference
                }
            }
        }
        precondition(ordinal==115)
        print("Live REF: nine FPGA timing presets, short REF offsets and 135 position mismatches checked")
        var arms=0,traversals=0
        for input in 0...1 {for rising in [false,true] {for h in InputHysteresis.allCases {
            let range=LiveRefSettings.stepRange(rising:rising,hysteresis:h)
            for x in -101...101 {
                var r=LiveRefSettings(id:id,input:input,rising:rising,steps:x,points:4096,hysteresis:h)
                precondition(range.contains(x)==(r.choice != nil))
                if let choice=r.choice {
                    precondition(choice.input==input && choice.rising==rising && choice.hysteresis==h)
                    _=try LiveRefDecoder(r,front:config)
                    arms+=1
                }
                r.diagnostic=true
                r.traverse=true
                if r.choice != nil {traversals+=1}
            }
            if h == .automatic {continue}
            for trial in 0...2 {
                let span=trial==0,hit=trial != 1
                let level=(rising ? -1:1)*(span ? (h == .wide ? -24:0):16)
                let s=LiveRefSettings(id:id,input:input,rising:rising,steps:level,points:span ? 16384:4096,
                                      diagnostic:span,traverse:span,quarter:span ? 2:1,hysteresis:h)
                let decoder=try LiveRefDecoder(s,front:config)
                ordinal+=1
                let data=try file.read(256+(hit ? s.points*4:0))
                let reply=FullAnalogAudit.words(data,0,16)
                let f=try decoder.decode(reply,data,ordinal:ordinal,prior:prior)
                precondition(f.hit==hit && f.settings.hysteresis==h)
                var other=s
                other.hysteresis = .automatic
                let plain=try LiveRefDecoder(other,front:config)
                precondition(plain.activeMV==decoder.activeMV && plain.rearmMV != decoder.rearmMV)
                reject {_=try plain.decode(reply,data,ordinal:ordinal,prior:prior)}
                prior=f.lastReference
            }
        }}}
        precondition(arms==3056 && traversals==576 && ordinal==151)
        print("Live REF: 3056 choices, 576 traverse levels, four isolated fits, 36 explicit hysteresis receipts passed")
        try pairs(file,id,config,ordinal:&ordinal,prior:&prior)
        precondition(ordinal==151+9*7+1)
        for step in 1...16 {
            let settings=ADCMap.request(id,step)!
            let deck=try LiveRefDecoder(settings,front:config)
            let data=try file.read(256+4*settings.points)
            ordinal+=1
            let frame=try deck.decode(FullAnalogAudit.words(data,0,16),data,ordinal:ordinal,prior:prior)
            precondition(frame.hit && frame.firstFrame==nil && frame.tableSHA256==table.sha256)
            prior=frame.lastReference
        }
        print("ADC map DMA: 16 independent trigger, STOP, rearm and readback receipts passed")
        try freePositions(file,id,config)
        try holdoffs(file,id,config)
    }
}
