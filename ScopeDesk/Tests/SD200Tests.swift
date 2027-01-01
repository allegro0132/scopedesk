import Foundation
import CryptoKit

/// Offline only. Even in a tree with historical device reports, the tests
/// cannot reach a user client or spawn the installed host.
@main struct SD200Tests {
    private static func rejected(line: UInt = #line, _ f: () throws -> Void) {
        do { try f(); preconditionFailure("Invalid SD200 operation accepted", line: line) } catch {}
    }

    #if PXIE_NATIVE_DESK
    private static func oscillatorTable(_ i:Int) throws -> CalibrationReport {
        var table=[UInt8](repeating:0,count:CalibrationReport.bytes)
        table[400]=42
        let slope:UInt32=i==0 ? 0x5651ff09:0x56534c0c
        let zero:UInt32=i==0 ? 21223:21152
        for k in 0...3 {
            table[8120+k]=UInt8(truncatingIfNeeded:slope>>(8*k))
            table[8124+k]=UInt8(truncatingIfNeeded:zero>>(8*k))
        }
        let meta:[UInt64]=[UInt64(PXIeStampAPI),UInt64(10+i),0,0x500,0x7000,8,1100,7,63,0,0,0,0,
                  42*65537,0,table[8040...].reduce(UInt64(0)){$0+UInt64($1)}*65537]
        return try CalibrationReport(card:i==0 ? "A":"B",entry:UInt64(10+i),meta:meta) { page,count in
            let start=Int(page-PXIeCalibrationFirst)*count
            return table.withUnsafeBytes { p in
                stride(from:start,to:start+count,by:8).map {p.loadUnaligned(fromByteOffset:$0,as:UInt64.self)}
            }
        }
    }

    private static func clockSession(_ a:[String:Int],_ b:[String:Int],folder:URL,
                                     status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let tables=try [0,1].map(oscillatorTable)
        var states=[a,b]
        let edge=SD200ClockSession.edge
        let preset=JointSeriesPass.clockFront(states)!
        let wide=preset.field==PXIeWidePilotFront
        precondition((preset.bandMHz==300)==wide)
        for i in 0...1 {
            var mixed=states
            mixed[i]["AnalogBandwidthMHz"]=wide ? 20:300
            precondition(JointSeriesPass.clockFront(mixed)==nil)
            precondition(!JointSeriesPass.workflow(mixed,clock:true,burst:true,depth:.four,pass:1,trigger:edge))
        }
        if wide {
            let old=states.map {$0.merging(["ProbeVersion":294]){_,v in v}}
            precondition(JointSeriesPass.clockFront(old)==nil)
            precondition(!PairedAnalogTrial.mayArm(states,burst:true))
            precondition(!PairedAnalogTrial.mayArm(states,burst:true,stepDepth:.eight,widePilot:true))
            precondition(!JointSeriesPass.admits(states,burst:true,depth:.four,pass:0))
        }
        precondition(edge.key==34 && edge.sharedStepToken(sender:true)==0x2202)
        var receipts=[OscillatorReceipt]()
        var rejectedWire=0
        for n in 1...JointSeriesPass.clockLimit {
            let before=status(states[0],states[1])
            let target=try SD200Target(before)
            precondition(SD200ClockSession.next(target)==n)
            let previous=n==1 ? nil:UUID()
            let session=try SD200ClockSession(target,round:n,previous:previous)
            precondition(session.wiring==SD200ClockSession.labels[n-1])
            for role in [DeskClockEvidence.split,DeskClockEvidence.swap,DeskClockEvidence.again,"measure","unknown"] {
                if DeskClockEvidence.accepts(role,stage:n,version:target.version) {
                    let item=try SD200ClockSession(target,round:n,previous:previous,wiring:role)
                    precondition(item.wiring==role && item.previous==previous)
                } else {
                    rejected {_=try SD200ClockSession(target,round:n,previous:previous,wiring:role)}
                }
            }
            rejected {_=try SD200ClockSession(target,round:n,previous:n==1 ? UUID():nil)}
            rejected {_=try SD200ClockSession(target,round:n+1,previous:UUID())}
            let plan=SD200Plan(target:target,action:.joint,trigger:edge,jointBurst:true,jointPass:n,clockSeries:true)
            let args=try plan.arguments(before:before,folder:folder)
            precondition(args==[PairedAnalogTrial.seriesCommand,"0xa","0xb",folder.path,String(n),"1","rising","0"])
            if n>1 || wide {
                rejected {_=try SD200Plan(target:target,action:.joint,trigger:edge,jointBurst:true,jointPass:n)
                        .arguments(before:before,folder:folder)}
                precondition(!JointSeriesPass.workflow(states,clock:false,burst:true,depth:.four,pass:n,trigger:edge))
            }
            if n>1 {
                for i in 0...1 {
                    for key in ["OscStep","OscReference","OscReady","OscRestored","OscFailure","OscChecks","OscAt","OscLast"] {
                        var bad=states
                        bad[i][key]=nil
                        precondition(!JointSeriesPass.workflow(bad,clock:true,burst:true,depth:.four,pass:n,trigger:edge))
                    }
                }
            }
            for j in [1,33,35,66] {
                let wrong=SD200Plan(target:target,action:.joint,trigger:FullTriggerChoice(key:j),
                                    jointBurst:true,jointPass:n,clockSeries:true)
                rejected {_=try wrong.arguments(before:before,folder:folder)}
            }
            for i in 0...1 {
                states[i].merge(PairedAnalogTrial.fields(i,phase:4,pages:212,transfers:2756+i,
                                                        preset:preset.field,trigger:edge,burst:true)) {_,v in v}
                states[i]["JointPass"]=n
                states[i]["JointArchived"]=1
                states[i]["JointPrevious"]=states[i]["JointLast"] ?? 0
                states[i]["JointFirst"]=n*1_000_000_000+i*3_000_000
                states[i]["JointLast"]=states[i]["JointFirst"]!+77_000_000+i
            }
            let archived=try SD200Target(status(states[0],states[1]))
            precondition(PairedAnalogTrial.committed(states,expected:edge,burst:true))
            if n<=4 {
                precondition(SD200ClockSession.next(archived)==nil)
                var applied=[OscillatorReceipt]()
                for (i,t) in tables.enumerated() {
                    let current=states[i]["OscCode"] ?? 0
                    let tick=UInt64(states[i]["JointLast"]!)
                    let fs=i==0 ? 0:[0,100000,-160000,0][n-1]
                    let scale=TomicClockPhase(numeric:t.numeric!)!
                    let next=try OscillatorReceipt.target(scale,current:current,fs:fs)
                    let doSet=current != next
                    let wire=try OscillatorReceipt.wire(card:t.card,step:n,requestedFS:fs)
                    var w=[UInt64](repeating:0,count:16)
                    w[0]=UInt64(PXIeStampAPI);w[1]=UInt64(10+i);w[2]=wire;w[3]=tick
                    w[4]=UInt64(scale.zero)|UInt64(scale.stepAS)<<32
                    w[5]=UInt64(current)|UInt64(next)<<32
                    w[6]=doSet ? 0x500000059:84
                    w[7]=doSet ? 0x200000002:0x200000000
                    w[8]=doSet ? 572120:120
                    w[9]=0x100000001
                    func read(_ words:[UInt64]) throws -> OscillatorReceipt {
                        try OscillatorReceipt(words,table:t,reference:tick,step:n,previous:current,fs:fs)
                    }
                    let r=try read(w)
                    for k in w.indices {
                        var broken=w
                        broken[k]=UInt64.max
                        rejected { _=try read(broken) }
                        rejectedWire+=1
                    }
                    rejected {_=try read(Array(w.dropLast()))}
                    rejected {_=try OscillatorReceipt(w,table:tables[1-i],reference:tick,step:n,previous:current,fs:fs)}
                    var json=try JSONSerialization.jsonObject(with:JSONEncoder().encode(r)) as! [String:Any]
                    json["requestedFS"]=Int.max
                    let altered=try JSONDecoder().decode(OscillatorReceipt.self,from:JSONSerialization.data(withJSONObject:json))
                    precondition(altered.fields.isEmpty)
                    states[i].merge(r.fields){_,v in v}
                    applied.append(r)
                    if i==0 {precondition(JointSeriesPass.next(states)==nil)}
                }
                receipts=applied
            }
            let finish=try SD200Target(status(states[0],states[1]))
            let expected=n==JointSeriesPass.clockLimit ? nil:n+1
            precondition(SD200ClockSession.next(finish)==expected)
            precondition(JointSeriesPass.next(states)==expected)
            if n>4 {
                precondition(states.indices.allSatisfy { i in
                    states[i].filter{$0.key.hasPrefix("Osc")}==receipts[i].fields
                })
            }
        }
        print("Clock calibration · 4 stages, 3 measurements, \(rejectedWire) malformed receipts rejected, A1 fixed")
    }

    private static func pairedProbes(_ a:[String:Int],_ b:[String:Int],folder:URL,
                                     status:([String:Int],[String:Int])->InstrumentStatus) throws {
        var states=[a,b]
        let base=["desk-p6139b-pair","0xa","0xb"]
        let tag="BC2F869F-0E53-4607-A505-F821F937653B"
        let edge=FullTriggerChoice(input:1,rising:true,levelMV:0)!
        let declarations=["open","same-a0-b1-10x","split-a0-b1-10x","swap-a0-b1-10x"]
        for n in 1...4 {
            let snapshot=status(states[0],states[1])
            let target=try SD200Target(snapshot)
            let args=base+[String(n),declarations[n-1]]+(n==1 ? []:[tag])
            let request=try SD200DualProbeRequest(args,target:target)
            let plan=try request.plan(target)
            let wire=try plan.arguments(before:snapshot,folder:folder)
            precondition(wire==[PairedAnalogTrial.seriesCommand,"0xa","0xb",folder.path,String(n),"1","rising","0"])
            precondition(request.round==n && request.previous?.uuidString==(n>1 ? tag:nil))
            precondition(plan.action == .joint && plan.jointBurst && plan.burstDepth == .four &&
                         plan.jointPass==n && plan.trigger==edge && !plan.pfi1 && plan.position == .zero)
            let bad:[[String]]=[[],base,Array(args.dropLast()),args+["50r0"],args+["ac1"],args+[tag],
                               [base[0],"0xb","0xa"]+Array(args.dropFirst(3)),
                               [base[0],"0xa","0xc"]+Array(args.dropFirst(3)),
                               base+["0"+String(n)]+Array(args.dropFirst(4))]
            for wrong in bad {rejected { _=try SD200DualProbeRequest(wrong,target:target) }}
            if n>1 {
                for prev in ["x","/tmp/file",tag.lowercased()] {
                    rejected { _=try SD200DualProbeRequest(Array(args.prefix(5))+[prev],target:target) }
                }
            }
            for token in declarations+["only-a0-10x","same-a0-a1-10x","only-b1","pfi","50r0"] where token != declarations[n-1] {
                var wrong=args
                wrong[4]=token
                rejected { _=try SD200DualProbeRequest(wrong,target:target) }
            }
            for i in 0...1 {
                for (k,v) in [("AnalogRangeMV",10000),("AnalogBandwidthMHz",300),("AnalogBandwidthMHz",175),("PCICommand",2)] {
                    var corrupted=states
                    corrupted[i][k]=v
                    rejected {_=try request.plan(SD200Target(status(corrupted[0],corrupted[1]))) }
                }
                if n>1 {
                    var wrong=states
                    wrong[i]["JointArchived"]=0
                    rejected { _=try request.plan(SD200Target(status(wrong[0],wrong[1]))) }
                }
                states[i].merge(PairedAnalogTrial.fields(i,phase:4,pages:212,transfers:2756+i,
                                                        preset:1000,trigger:edge,burst:true)) {_,new in new}
                states[i]["JointPass"]=n
                states[i]["JointArchived"]=1
                states[i]["JointPrevious"]=states[i]["JointLast"] ?? 0
                states[i]["JointFirst"]=n*1_000_000_000+i*3_000_000
                states[i]["JointLast"]=states[i]["JointFirst"]!+77_000_000+i
            }
            rejected { _=try request.plan(SD200Target(status(states[0],states[1]))) }
        }
        precondition(JointSeriesPass.next(states)==nil)
        print("P6139B pair: 4 passes, prior UUID, dedicated A1 trigger, A0/B1, fixed 1 Mohm, no PFI")
    }
    #endif

    private static func jointSeries(_ a:[String:Int],_ b:[String:Int],folder:URL,
                                    status:([String:Int],[String:Int])->InstrumentStatus) throws {
        var states=[a,b]
        let refs=[1_111_000,3_999_500]
        let ids=["0xa","0xb"]
        for n in 1...4 {
            let before=status(states[0],states[1]),target=try SD200Target(before)
            precondition(JointSeriesPass.next(states)==n)
            if n>1 {
                precondition(target.actions(seconds:0)==[.joint] && target.actions(seconds:20)==[.joint])
                rejected { _=try SD200Plan(target:target,action:.joint,trigger:.standard("A")).arguments(before:before,folder:folder) }
                rejected { _=try SD200Plan(target:target,action:.joint,trigger:.standard("A"),jointBurst:true).arguments(before:before,folder:folder) }
                rejected { _=try SD200Plan(target:target,action:.jointInput).arguments(before:before,folder:folder) }
            }
            let edge=FullTriggerChoice(key:[33,4,65,66][n-1])!
            for wrong in [-1,1,2,3,4,5] where wrong != n {
                let plan=SD200Plan(target:target,action:.joint,trigger:edge,jointBurst:true,jointPass:wrong)
                rejected {_=try plan.arguments(before:before,folder:folder)}
            }
            for depth in [InputDepth.two,.eight,.sixteen] {
                let plan=SD200Plan(target:target,action:.joint,trigger:edge,burstDepth:depth,jointBurst:true,jointPass:n)
                rejected {_=try plan.arguments(before:before,folder:folder)}
            }
            let plan=SD200Plan(target:target,action:.joint,trigger:edge,jointBurst:true,jointPass:n)
            let args=try plan.arguments(before:before,folder:folder)
            precondition(args==[PairedAnalogTrial.seriesCommand]+ids+[folder.path,String(n)]+edge.arguments &&
                         !ScopeHost.accepts(args))
            for i in 0...1 {
                let data=PairedAnalogTrial.fields(i,phase:4,pages:212,transfers:2756+i,
                                                 preset:1000,trigger:edge,burst:true)
                states[i].merge(data) {_,v in v}
                let start=n*1_000_000_000+refs[i]
                states[i]["JointPass"]=n
                states[i]["JointArchived"]=1
                states[i]["JointPrevious"]=states[i]["JointLast"] ?? 0
                states[i]["JointFirst"]=start
                states[i]["JointLast"]=start+77_033_009+i
            }
            precondition(PairedAnalogTrial.committed(states,expected:edge,burst:true))
            precondition(JointSeriesPass.next(states)==(n==4 ? nil:n+1))
            for i in 0...1 {
                for k in ["JointPass","JointArchived","JointFirst","JointLast","JointPrevious","JointReady",
                          "JointRestored","JointRetained","JointFailure","JointPages","JointBurstCount"] {
                    for value:Int? in [nil,-1,Int.max] {
                        var corrupt=states
                        corrupt[i][k]=value
                        precondition(JointSeriesPass.next(corrupt)==nil)
                        rejected {_=try SD200Target(status(corrupt[0],corrupt[1]))}
                    }
                }
                var rechecked=states
                rechecked[i]["Recheck"]=3
                precondition(JointSeriesPass.next(rechecked)==nil)
                var pending=states
                pending[i]["JointArchived"]=0
                precondition(JointSeriesPass.next(pending)==nil)
                rejected { _=try SD200Target(status(pending[0],pending[1])) }
            }
        }
        let done=try SD200Target(status(states[0],states[1]))
        precondition(done.actions(seconds:0).isEmpty && done.sharedRecordCount==4)
        print("Joint series · each state admits exactly the next group, then closes. Partial archives fail closed.")
    }

    #if PXIE_NATIVE_DESK
    private static func repeatCaptures(_ a:[String:Int],_ b:[String:Int],folder:URL,
                                      status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let ca=SenseChoice.standard("A",rangeMV:1000)!
        let cb=SenseChoice.standard("B",rangeMV:1000)!
        var plans=0,partial=0,later=0,held=0,excluded=0
        for name in ["A","B"] {
            let choice=name=="A" ? ca:cb
            for d in InputDepth.allCases {
                let hold:InputHoldoff=d == .four ? .us10000:d == .eight ? .us5000:.off
                let route=["desk-input-disconnected",name,"0xa","0xb"]+choice.arguments
                let args=route+d.suffix+["pre25"]+hold.suffix
                func published(_ choice:SenseChoice,_ n:Int,_ count:Int,_ idle:Bool=true)->[String:Int] {
                    let w=InputWait(n,holdoff:hold,series:true)!
                    let full=count==d.rawValue
                    return InputReport.publication(choice,count,61,full ? 38400:40387,full ? d.frames:0,
                        depth:d,origin:.quarter,wait:w,receiverIdle:idle)
                }
                func state(_ row:[String:Int])->InstrumentStatus {
                    if name=="A" {return status(a.merging(row){_,v in v},b)}
                    return status(a.merging(published(ca,1,d.rawValue)){_,v in v},b.merging(row){_,v in v})
                }
                var before=state([:])
                if InputDeadline.long.available(try SD200Target(before).version) {
                    let target=try SD200Target(before)
                    for deadline in [InputDeadline.medium,.long] {
                        if target.version>=270 {
                            let maximum=deadline == .medium ? [2:4,4:4,8:3,16:2]:[2:4,4:4,8:4,16:3]
                            for spacing in InputHoldoff.allCases where spacing != .off {
                                let cmd=route+d.suffix+["pre25"]+spacing.suffix+deadline.suffix
                                let test=SD200Plan(target:target,action:.input(name),sense:choice,inputDepth:d,
                                                   inputOrigin:.quarter,inputHoldoff:spacing,inputDeadline:deadline)
                                guard spacing.rawValue<=maximum[d.rawValue,default:0] else {
                                    rejected { _=try SD200InputRequest(cmd,target:target) }
                                    rejected { _=try test.arguments(before:before,folder:folder) }
                                    excluded+=1
                                    continue
                                }
                                let item=try SD200InputRequest(cmd,target:target)
                                precondition(item.depth==d && item.holdoff==spacing && item.deadline==deadline)
                                let issued=try test.arguments(before:before,folder:folder)
                                precondition(Array(issued.dropFirst().dropLast())==Array(cmd.dropFirst()))
                                try test.dispatchInput { role,ids,c,depth,o,w in
                                    precondition(role.rawValue==name && ids==["0xa","0xb"] && c==choice && depth==d &&
                                                 o == .quarter && w.number==0 && w.holdoff==spacing && !w.series &&
                                                 !w.canWait && w.deadline==deadline && w.prefix>>48==0xa6a0+deadline.rawValue)
                                }
                                let accepted=InputWait(0,holdoff:spacing,deadline:deadline)!
                                let done=InputReport.publication(choice,d.rawValue,76,75*deadline.period+249,d.frames,
                                    depth:d,origin:.quarter,wait:accepted,receiverIdle:true)
                                let sealed=try SD200Target(state(done))
                                precondition(!sealed.actions(seconds:4).contains(.input(name)))
                                if !spacing.fits(d) {
                                    var changed=done
                                    changed.removeValue(forKey:"InputDeadlineUS")
                                    rejected { _=try SD200Target(state(changed)) }
                                }
                                held+=1
                            }
                        }
                        let wanted=args+deadline.suffix
                        let req=try SD200InputRequest(wanted,target:target)
                        precondition(req.name==name && req.choice==choice && req.depth==d && req.arm==0 &&
                                     !req.series && req.origin == .quarter && req.holdoff==hold && req.deadline==deadline)
                        let plan=SD200Plan(target:target,action:.input(name),sense:choice,inputDepth:d,
                                           inputOrigin:.quarter,inputHoldoff:hold,inputDeadline:deadline)
                        let command=try plan.arguments(before:before,folder:folder)
                        precondition(Array(command.dropFirst().dropLast())==Array(wanted.dropFirst()))
                        precondition(!SD200Plan.acceptsCache(command) && !ScopeHost.accepts(command))
                        try plan.dispatchInput { role,ids,c,depth,o,w in
                            precondition(role.rawValue==name && ids==["0xa","0xb"] && c==choice && depth==d &&
                                         o == .quarter && w.number==0 && w.holdoff==hold && !w.series &&
                                         !w.canWait && w.deadline==deadline && w.prefix>>48==0xa6a0+deadline.rawValue)
                        }
                        for tail in ["arm1","series1","wait100ms","wait200ms","wait40ms","wait101ms","wait-1ms"] {
                            rejected { _=try SD200InputRequest(wanted+[tail],target:target) }
                            rejected { _=try SD200InputRequest(args+[tail]+deadline.suffix,target:target) }
                        }
                        let w=InputWait(0,holdoff:hold,deadline:deadline)!
                        for count in 0...d.rawValue {
                            let full=count==d.rawValue
                            let fields=InputReport.publication(choice,count,full ? 77:81,
                                full ? 76*deadline.period+249:deadline.us+257,full ? d.frames:0,
                                depth:d,origin:.quarter,wait:w,receiverIdle:true)
                            let after=try SD200Target(state(fields))
                            precondition(!after.actions(seconds:4).contains(.input(name)))
                            precondition(fields["InputDeadlineUS"]==deadline.us &&
                                         fields["InputMaster"]==(full ? 1:0) &&
                                         fields["InputEventBytes"]==(full ? 40*d.rawValue:0))
                            rejected { _=try SD200InputRequest(wanted,target:after) }
                            for bad in [0,40000,100001,200001,deadline == .medium ? 200000:100000] {
                                var altered=fields
                                altered["InputDeadlineUS"]=bad
                                rejected { _=try SD200Target(state(altered)) }
                            }
                            later+=1
                        }
                    }
                }
                for n in 1...PXIeInputArmLimit {
                    let target=try SD200Target(before)
                    let suffix="series"+String(n)
                    let req=try SD200InputRequest(args+[suffix],target:target)
                    precondition(req.name==name && req.choice==choice && req.series && req.depth==d &&
                                 req.origin == .quarter && req.arm==n && req.holdoff==hold)
                    let plan=SD200Plan(target:target,action:.input(name),sense:choice,inputDepth:d,
                        inputOrigin:.quarter,inputArm:n,inputHoldoff:hold,inputSeries:true)
                    let command=try plan.arguments(before:before,folder:folder)
                    precondition(Array(command.dropFirst().dropLast())==Array(args.dropFirst())+[suffix])
                    precondition(!SD200Plan.acceptsCache(command) && !ScopeHost.accepts(command))
                    try plan.dispatchInput { role,ids,c,depth,o,w in
                        precondition(role.rawValue==name && ids==["0xa","0xb"] && c==choice && depth==d &&
                                     o == .quarter && w.number==n && w.holdoff==hold && w.series && w.repeated==(n>1))
                    }
                    if n>1 {
                        rejected { _=try SD200InputRequest(args+["arm"+String(n)],target:target) }
                        rejected { _=try SD200InputRequest(args+["series"+String(n-1)],target:target) }
                        let wrong=route+d.suffix+["pre75"]+hold.suffix+[suffix]
                        rejected { _=try SD200InputRequest(wrong,target:target) }
                        for depth in InputDepth.allCases where depth != d {
                            let changed=route+depth.suffix+["pre25"]+hold.suffix+[suffix]
                            rejected { _=try SD200InputRequest(changed,target:target) }
                        }
                    }
                    plans+=1
                    for count in 0..<d.rawValue {
                        var invalid=published(choice,n,count)
                        let stopped=try SD200Target(state(invalid))
                        precondition(!stopped.actions(seconds:4).contains(.input(name)))
                        rejected { _=try SD200InputRequest(args+["series"+String(n+1)],target:stopped) }
                        invalid["InputCanPair"]=1
                        rejected { _=try SD200Target(state(invalid)) }
                        partial+=1
                    }
                    let notReady=try SD200Target(state(published(choice,n,d.rawValue,false)))
                    precondition(!notReady.actions(seconds:4).contains(.input(name)))
                    before=state(published(choice,n,d.rawValue))
                    let after=try SD200Target(before)
                    precondition(after.actions(seconds:4).contains(.input(name))==(n<4))
                    if name=="B" {precondition(!after.actions(seconds:4).contains(.input("A")))}
                    if n==4 {rejected { _=try SD200InputRequest(args+["series5"],target:after) }}
                }
            }
        }
        if InputDeadline.long.available(a["ProbeVersion"] ?? 0) {
            precondition(later==144)
            if (a["ProbeVersion"] ?? 0)>=270 {
                precondition(held==56 && excluded==24)
                print("ScopeDesk long holdoff: 56 routed, 24 excluded across both inputs")
            }
            print("Extended edge wait: 20 selections, 20 full sets, 124 quiet or incomplete stops, no repeat")
        }
        precondition(plans==40 && partial==248)
        print("ScopeDesk manual rearm: 40 direct plans, 248 stopped waits, five depths, two cards")
    }

    private static func renewedSixteen(_ a:[String:Int],_ b:[String:Int],folder:URL,
                                         status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let ca=SenseChoice.standard("A",rangeMV:1000)!
        let cb=SenseChoice.standard("B",rangeMV:1000)!
        func row(_ base:[String:Int],_ choice:SenseChoice,_ n:Int,_ seen:Int=0)->[String:Int] {
            let w=InputWait(n,canWait:seen==0 && n<PXIeInputArmLimit)!
            let complete=seen==16
            let receipt=InputReport.publication(choice,seen,61,complete ? 38400:40387,complete ? InputDepth.sixteen.frames:0,
                                                depth:.sixteen,origin:.quarter,wait:w)
            return base.merging(receipt){_,v in v}
        }
        var checked=0
        for name in ["A","B"] {
            let first=name=="A"
            let choice=first ? ca:cb
            let base=first ? a:b
            let prior=row(a,ca,1)
            func pair(_ state:[String:Int])->InstrumentStatus {
                first ? status(state,b):status(prior,state)
            }
            let path=["desk-input-disconnected",name,"0xa","0xb"]+choice.arguments+["16r","pre25"]
            for n in 1...PXIeInputArmLimit {
                let before=pair(n==1 ? base:row(base,choice,n-1))
                let target=try SD200Target(before)
                let arm="arm"+String(n)
                let req=try SD200InputRequest(path+[arm],target:target)
                precondition(req.name==name && req.depth == .sixteen && req.arm==n && req.origin == .quarter &&
                             req.choice==choice && !req.series && req.holdoff == .off)
                let plan=SD200Plan(target:target,action:.input(name),sense:choice,inputDepth:.sixteen,
                                   inputOrigin:.quarter,inputArm:n)
                let args=try plan.arguments(before:before,folder:folder)
                precondition(args.suffix(4).elementsEqual(["16r","pre25",arm,folder.path]))
                precondition(!SD200Plan.acceptsCache(args) && !ScopeHost.accepts(args))
                try plan.dispatchInput { role,ids,c,d,o,w in
                    precondition(role.rawValue==name && ids==["0xa","0xb"] && c==choice && d == .sixteen &&
                                 o == .quarter && w.number==n && !w.series && w.holdoff == .off)
                }
                rejected { _=try SD200InputRequest(path+["hold2500us",arm],target:target) }
                if n>1 || !InputDepth.sixteen.canRepeatCompleted(target.version) {
                    rejected { _=try SD200InputRequest(path+["series"+String(n)],target:target) }
                } else {
                    let new=try SD200InputRequest(path+["series1"],target:target)
                    precondition(new.series && new.arm==1 && new.depth == .sixteen)
                }
                if n>1 {
                    rejected { _=try SD200InputRequest(path,target:target) }
                    rejected { _=try SD200InputRequest(path+["arm"+String(n-1)],target:target) }
                    rejected { _=try SD200InputRequest(Array(path.dropLast())+["pre75",arm],target:target) }
                    rejected { _=try SD200InputRequest(Array(path.dropLast(2))+["8r","pre25",arm],target:target) }
                    let other=Array(path.prefix(4))+(first ? cb:ca).arguments+["16r","pre25",arm]
                    rejected { _=try SD200InputRequest(other,target:target) }
                }
                let current=row(base,choice,n)
                let state=try SD200Target(pair(current))
                precondition(state.actions(seconds:4).contains(.input(name))==(n<PXIeInputArmLimit))
                if !first {precondition(!state.actions(seconds:4).contains(.input("A")))}
                for field in ["InputArm","InputCanWait","InputMaster","InputObservedUS"] {
                    var forged=current
                    forged[field]=nil
                    rejected { _=try SD200Target(pair(forged)) }
                }
                for seen in 1...16 {
                    var partial=row(base,choice,n,seen)
                    let stopped=try SD200Target(pair(partial))
                    precondition(!stopped.actions(seconds:4).contains(.input(name)))
                    rejected { _=try SD200InputRequest(path+["arm"+String(n+1)],target:stopped) }
                    partial["InputCanWait"]=1
                    rejected { _=try SD200Target(pair(partial)) }
                    checked+=1
                }
                if n==PXIeInputArmLimit {
                    rejected { _=try SD200InputRequest(path+["arm5"],target:state) }
                }
            }
        }
        precondition(checked==128)
        print("SD200 16-record waits: eight manual requests, 128 terminal observations, no fifth arm")
    }
    private static func probeBurst(_ a:[String:Int],_ b:[String:Int],
                                   status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let mem=StreamMemory()
        var x=a,y=b
        x["AnalogRangeMV"]=10000
        y["AnalogRangeMV"]=10000
        let target=try SD200Target(status(x,y))
        let invalid=try SD200Target(status(x,b))
        let mode=try SD200RAMStream.Mode("1")
        let cmd=["desk-pfi1-burst","0xa","0xb"]
        let request=try SD200RAMStream.ProbeRequest(cmd+["AB","open"])
        for card in ["A","B","AB"] {
            for wire in ["open","coax-ch0","coax-ch1"] {
                for save in [[],["--save"]] {
                    let probe=try SD200RAMStream.ProbeRequest(cmd+[card,wire]+save)
                    let planned=try mode.plan(for:target,card:"A",session:mem.id,probe:probe)
                    precondition(planned.pfi1==card.contains("A") && planned.action == .stream("A",1,1,"front"))
                    _=try planned.arguments(before:status(x,y),folder:mem.folder)
                }
            }
        }
        for words in [[],["AB"],["C","open"],["AB","coax"],["A","open","save"],["A","open","--save","--save"]] {
            rejected {_=try SD200RAMStream.ProbeRequest(cmd+words)}
        }
        rejected {_=try mode.plan(for:invalid,card:"A",session:mem.id,probe:request)}
        rejected {_=try mode.plan(for:target,card:"A",session:mem.id)}
        for key in ["4","1s-500-8m","duo-1"] {
            rejected {_=try SD200RAMStream.Mode(key).plan(for:target,card:"A",session:mem.id,probe:request)}
        }
        let pulse=PFI1Burst(round:1,echo:0,startUS:100000,stopUS:164000,checks:36)
        let fields=pulse.registry.merging(["ProbeVersion":291,"RingRound":1,"RingFrontKey":10000,"RingLimit":PXIeRingOneCount]) {_,v in v}
        precondition(PFI1Burst.read(fields)==pulse)
        for key in fields.keys {
            var z=fields
            z[key] = -1
            precondition(PFI1Burst.read(z)==nil)
        }
        for change in [("ProbeVersion",290),("PFI1Checks",35),("PFI1Extra",1),("PFI1Echo",0x133),("RingFrontKey",1000),
                       ("PFI1StartUS",100001),("PFI1StopUS",200000),("PFI1Round",2)] {
            var z=fields
            z[change.0]=change.1
            precondition(PFI1Burst.read(z)==nil)
        }
        if target.version>=292 {
            let hiZ=try SD200Target(status(a,b))
            for wire in ["p6139b-open","p6139b-ch0","p6139b-ch1"] {
                let probe=try SD200RAMStream.ProbeRequest(cmd+["AB",wire])
                precondition(probe.factor==10)
                let shot=try mode.plan(for:hiZ,card:"A",session:mem.id,probe:probe)
                precondition(shot.pfi1 && shot.action == .stream("A",1,1,"front"))
                _=try shot.arguments(before:status(a,b),folder:mem.folder)
                for incompatible in [invalid,target] {
                    rejected {_=try mode.plan(for:incompatible,card:"A",session:mem.id,probe:probe)}
                }
            }
            rejected {_=try mode.plan(for:hiZ,card:"A",session:mem.id,probe:request)}
            for (key,multiplier) in [(10000,1),(1000,10),(33768,10)] {
                let gate=PFI1Burst(round:2,echo:0,startUS:239999,stopUS:303999,checks:32,probeX:multiplier)
                let proof=gate.registry.merging(["ProbeVersion":292,"RingRound":2,"RingFrontKey":key,"RingLimit":PXIeRingOneCount]) {_,v in v}
                precondition(PFI1Burst.read(proof)==gate)
                for change in [("ProbeVersion",291),("PFI1ProbeX",11-multiplier),("RingFrontKey",17384),
                               ("PFI1StartUS",240000),("PFI1StopUS",339999)] {
                    var changed=proof
                    changed[change.0]=change.1
                    precondition(PFI1Burst.read(changed)==nil)
                }
                var missing=proof
                missing["PFI1ProbeX"]=nil
                precondition(PFI1Burst.read(missing)==nil)
            }
        }
        let groups=600000
        let scan=try StreamProbe.Burst.scan(pulse,groups:groups) { take in
            let high=UInt64(330)<<6
            for offset in stride(from:0,to:groups,by:3001) {
                var data=Data(count:min(3001,groups-offset)*8)
                data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                    for i in 0..<(raw.count/8) {
                        let n=offset+i
                        let level=n%2500<1250 ? high:0
                        let active=(250000..<410000).contains(n) ? level:0
                        let word=(level<<48)|(active<<32)|active
                        raw.storeBytes(of:word.littleEndian,toByteOffset:8*i,as:UInt64.self)
                    }
                }
                try take(data)
            }
        }
        precondition(scan.active.candidateLanes==[0,2,3] && scan.matchedLanes==[0,2])
        precondition(scan.startGroups==[100000,267500,435000] && !scan.timebaseVerified && !scan.voltageVerified)
        rejected {_=try StreamProbe.Burst.scan(pulse,groups:groups) {_ in}}
        rejected {_=try StreamProbe.Burst.scan(pulse,groups:groups) {try $0(Data(count:7))}}
        rejected {_=try StreamProbe.Burst.scan(pulse,groups:559999) {_ in}}
        print("PFI1 gated burst: high-Z target, explicit request, bounded receipt, silent and continuous controls")
    }

    private static func bulkWindows(_ a:[String:Int],_ b:[String:Int],
                                    closed:(Int,Int)->[String:Int],
                                    status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let initial=status(a,b)
        let target=try SD200Target(initial)
        let mem=StreamMemory()
        if target.version>=291 {try probeBurst(a,b,status:status)}
        var count=0
        for both in [false,true] {
            for duration in both ? RingReport.duoDurations:RingReport.durations {
                for pulse in [false,true] {
                    let name=(both ? "duo-":"")+String(duration)+(pulse ? "-pxi0":"")
                    if pulse && (!both || ![20,150,900].contains(duration)) {
                        rejected { _=try SD200RAMStream.Mode(name) }
                        continue
                    }
                    let mode=try SD200RAMStream.Mode(name)
                    let plan=try mode.plan(for:target,card:"A",session:mem.id)
                    precondition(mode.seconds==duration && mode.both==both && mode.shared==pulse)
                    precondition(both ? plan.action == .duo && plan.duoStart==pulse && plan.duoSeconds==duration :
                                 plan.action == .stream("A",duration,1,"front"))
                    let args=try plan.arguments(before:initial,folder:mem.folder)
                    let helper=try SD200MemoryHost.plan(args,target:target)
                    let decoded=try helper.arguments(before:initial,folder:mem.folder)
                    precondition(decoded==args)
                    rejected { _=try mode.plan(for:target,card:"B",session:mem.id) }
                    count+=1
                }
            }
        }
        precondition(count==36)
        for mode in ["","-","01","5","7","0012","1s-50","1s-0200","4s-80-8m","4s-500-8M","4s-0500-8m","1s-666-8m","4s-667-8m","1s-667","duo-","duo-1s-80","duo-4-pxi0",
                     "duo-01","duo-20-PXI0","duo-20-pxi0-pxi0","duo-20-","duo-20--save","duo-000"," 20"] {
            rejected { _=try SD200RAMStream.Mode(mode) }
        }
        print("RAM modes: 19 sequential, 14 concurrent, 3 shared starts, no extra routing or ambiguous durations")
        var cards=[a,b]
        var previous=0
        let modes=BulkRate.allCases.filter {$0.minimumVersion<=target.version}
        // Exercise the final arm gate as well as the desk's action parser.
        // In particular 1s-200 -> 4s-80 is a valid fifth round on hardware.
        let wide=RingLayout(doubleWindow:true)
        precondition(wide.acceptsWindow(seconds:1,version:268,round:1,frontKey:1000))
        precondition(!wide.acceptsWindow(seconds:4,version:285,round:1,frontKey:1000))
        precondition(!wide.acceptsWindow(seconds:1,version:267,round:1,frontKey:1000))
        precondition(!wide.acceptsWindow(seconds:1,version:285,round:2,frontKey:1000))
        precondition(!RingLayout.ordinary.acceptsWindow(seconds:4,version:285,round:1,frontKey:1000))
        for rate in BulkRate.allCases {
            let layout=RingLayout(bulk:rate)
            for duration in [0,1,2,4,5,45] {
                for version in [280,281,282,283,284,285,286,287,288,289] {
                    for r in [0,1,5,PXIeRingRounds,PXIeRingRounds+1] {
                        for key in [1000,2000] {
                            let ok=duration==rate.seconds && version>=rate.minimumVersion &&
                                r>0 && r<=PXIeRingRounds && key==1000
                            precondition(layout.acceptsWindow(seconds:duration,version:version,round:r,frontKey:key)==ok)
                        }
                    }
                }
            }
        }
        print("RAM arm gate: 16 profiles, 9600 duration/version/round/key combinations")
        for (n,rate) in modes.enumerated() {
            let round=n+1,seconds=rate.seconds
            let memory=StreamMemory()
            let largeLaps:[BulkRate:Int]=[.large250:3,.large333:4,.large400:5,.large500:7,
                                             .eight200:2,.eight400:5,.eight500:7,.eight667:2]
            let rolls=largeLaps[rate] ?? (rate.turns ? (rate == .turn200 ? 2:1):0)
            let width=rate.eight ? 7864320:rate.large ? 1966080:491520
            let stable=(rate.count-3*rolls)*width+32768
            if rate == .eight667 {
                precondition(rate.acceptsTerminal(stable) && BulkRate.terminal(at:stable)==rate)
                precondition(!rate.acceptsTerminal(800_000_000) && rate.acceptsTerminal(799_999_936))
                precondition(!rate.acceptsTerminal(668_467_200))
            } else if rate.eight {
                let narrow:[BulkRate:(BulkRate,Int)]=[.eight200:(.turn200,800194560),
                    .eight400:(.large400,1600389120),.eight500:(.large500,2001469440)]
                let (prior,minimum)=narrow[rate]!
                precondition(prior.divisor==rate.divisor && prior.acceptsTerminal(minimum+32768))
                precondition(!rate.acceptsTerminal(minimum+32768) && rate.acceptsTerminal(stable))
                precondition(BulkRate.terminal(at:stable)==prior)
            }
            for (i,card) in ["A","B"].enumerated() {
                let before=status(cards[0],cards[1])
                let target=try SD200Target(before)
                let step=SD200Action.stream(card,seconds,round,rate.token)
                let menu=SD200SingleStreams(target,preferred:seconds)
                let choices=SD200SingleStreams.RateChoices(menu.actions,preferred:i==0 ? rate:nil)
                precondition(choices.selected==rate && choices.optional==(i==0 && round==1))
                let previousTurn=n>0 && modes[n-1].turns
                let sameDuration=modes.filter {$0.seconds==seconds && (!previousTurn || $0.turns)}
                precondition(choices.available==(i==0 ? sameDuration:[rate]))
                precondition(choices.layout(for:seconds).divisor(seconds)==rate.divisor && choices.layout(for:seconds).limit(seconds)==rate.count)
                for other in RingReport.durations where other != seconds {
                    precondition(choices.layout(for:other).divisor(other)==RingReport.divider(other))
                }
                precondition(menu.actions.contains(step) && SD200Operation(step) == .single)
                let monitor=["desk-monitor-disconnected",card,"0xa","0xb",rate.token] +
                    (i==0 ? []:[memory.id.uuidString])
                let mode=try SD200RAMStream.Mode(rate.token)
                let selected=try mode.plan(for:target,card:card,session:memory.id)
                precondition(selected.action==step && mode.layout.bulk==rate)
                let request=try SD200FrontStreamRequest(monitor,target:target)
                precondition(request.action==step && request.monitored && request.position == .zero)
                precondition(SD200StreamMonitor(step) != nil)
                let p=SD200Plan(target:target,action:step)
                let args=try p.arguments(before:before,folder:memory.folder)
                precondition(args==["stream-disconnected",card,String(seconds),"0xa","0xb",memory.folder.path,String(round),rate.token])
                func decoded(_ words:[String]) throws -> SD200Action {
                    let result=try SD200MemoryHost.plan(words,target:target)
                    guard try result.arguments(before:before,folder:memory.folder)==words else {throw SD200Plan.changed}
                    return result.action
                }
                let action=try decoded(args)
                precondition(action==step)
                rejected {_=try decoded([])}
                rejected {_=try decoded(args+["0","0","50r0"])}
                rejected {_=try decoded(args+["1","0"])}
                rejected {_=try SD200FrontStreamRequest(monitor+["0","0"],target:target)}
                for (k,v) in [(0,"manual-disconnected"),(1,i==0 ? "B":"A"),(2,"01"),(3,"0xc"),
                              (4,"0xa"),(5,"/tmp"),(6,String(round+1)),(7,"1s-500")] {
                    var wrong=args
                    wrong[k]=v
                    rejected {_=try decoded(wrong)}
                }
                var receipt=closed(1000,round)
                let count=rate.count
                receipt.merge(["RingWindowBytes":width+256,"StreamClockSteps":31,"StreamClockRatio":0x02000000|rate.divisor,
                               "StreamDivisor":rate.divisor,"RingLimit":count,"StreamWrites":67,
                               "RingPrevious":previous,"StreamStable":stable,"RingEarly":0,"StreamEntered":count,
                               "StreamCompleted":count,"StreamMatches":count-1-rolls,"RingAck":count-1]) {_,v in v}
                cards[i].merge(receipt) {_,v in v}
                precondition(RingReport.closedRound(cards[i],source:4)==round)
                for (key,value) in [("RingWindowBytes",61696),("RingHighWater",5),("RingSource",0),
                                    ("StreamStable",143360),("StreamDivisor",500),("RingDuo",1),("RingClosed",0)] {
                    var bad=cards[i]
                    bad[key]=value
                    precondition(RingReport.closedRound(bad,source:4)==nil)
                }
            }
            previous=stable
            if rate.turns {
                for method in modes {
                    let next=RingReport.nextRound(cards,card:"A",seconds:method.seconds,bulk:method)
                    precondition(next==(method.turns && round<PXIeRingRounds ? round+1:nil))
                }
                for index in cards.indices {
                    var stopped=cards
                    stopped[index].merge(["RingEarly":1,"StreamStable":width+32768,"StreamEntered":1,
                        "StreamCompleted":1,"StreamMatches":0,"RingAck":0,"RingHighWater":1]) {_,v in v}
                    precondition(RingReport.closedRound(stopped[index],source:4)==round)
                    precondition(RingReport.nextRound(stopped,card:"A",seconds:rate.seconds,bulk:rate)==nil)
                }
                if n>4 {
                    if rate == .turn100 {
                        var future=cards[0]
                        future["ProbeVersion"]=284
                        future["RingPrevious"]=1000734720+32768
                        precondition(RingReport.closedRound(future,source:4)==nil)
                    }
                    var mismatch=cards
                    // Untagged stops retain the clock family, even when two DMA widths
                    // can reach it. Forge a different clock, not a different counter.
                    let forged=modes[n-1].divisor==50 ? 320471040:800194560
                    mismatch[0]["RingPrevious"]=forged+32768
                    precondition(RingReport.closedRound(mismatch[0],source:4)==round)
                    precondition(RingReport.nextRound(mismatch,card:"A",seconds:rate.seconds,bulk:rate)==nil,rate.token)
                    for invalid in [268435456,320471040,358400000,399999936,896000000,Int.max] {
                        mismatch[0]["RingPrevious"]=invalid
                        precondition(RingReport.closedRound(mismatch[0],source:4)==nil)
                    }
                }
            }
        }
        print("Bulk RAM controls:",modes.count,"rates and durations, fixed A/B order, native and anonymous pipe commands checked")
    }

    private static func wideWindows(_ a:[String:Int],_ b:[String:Int],folder:URL,
                                      closed:(Int,Int)->[String:Int],
                                      status:([String:Int],[String:Int])->InstrumentStatus) throws {
        var pair=[a,b]
        let session="7818E220-F14A-438A-92F9-23EDEC25563F"
        for (i,name) in ["A","B"].enumerated() {
            let before=status(pair[0],pair[1])
            let target=try SD200Target(before)
            let action=SD200Action.stream(name,1,1,"wide")
            let offered=target.actions(seconds:1)
            precondition(offered.contains(action) && !target.actions(seconds:2).contains(action))
            precondition(action.positionCard==nil && SD200Operation(action) == .single)
            let slot=SD200SingleStreams(target,preferred:i==0 ? 1:4)
            precondition(slot.seconds==1 && slot.clock==nil)
            if i==1 {
                precondition(slot.durations==[1] && offered==[action])
                precondition(target.actions(seconds:4).isEmpty && slot.hostStep==nil)
                precondition(DeskDiscovery.verifiedState(target) == .ready)
                precondition(RingReport.nextRound(pair,card:name,seconds:1)==nil)
            }
            let plan=SD200Plan(target:target,action:action)
            let args=try plan.arguments(before:before,folder:folder)
            precondition(args==["stream-disconnected",name,"1","0xa","0xb",folder.path,"1","wide"])
            precondition(!SD200Plan.acceptsCache(args) && !ScopeHost.accepts(args))
            for cmd in ["desk-monitor-disconnected","desk-front-stream-disconnected"] {
                let path=[cmd,name,"0xa","0xb","1s-wide"]+(i==0 ? []:[session])
                let request=try SD200FrontStreamRequest(path,target:target)
                precondition(request.action==action && request.monitored==(cmd=="desk-monitor-disconnected"))
                precondition(request.trigger==nil && request.sense==nil && request.position == .zero)
                for suffix in [["0","0"],["1","0"],["0","1","ac0"],["50r0"],["0","rising","0"],[session]] {
                    rejected { _=try SD200FrontStreamRequest(path+suffix,target:target) }
                }
                rejected { _=try SD200FrontStreamRequest([cmd,i==1 ? "A":"B","0xa","0xb","1s-wide"]+(i==1 ? []:[session]),target:target) }
                rejected { _=try SD200FrontStreamRequest([cmd,name,"0xb","0xa","1s-wide"]+(i==0 ? []:[session]),target:target) }
                if i==1 {
                    rejected { _=try SD200FrontStreamRequest([cmd,name,"0xa","0xb","1s-wide"],target:target) }
                    rejected { _=try SD200FrontStreamRequest([cmd,name,"0xa","0xb","1",session],target:target) }
                }
            }
            rejected {
                _=try SD200Plan(target:target,action:action,position:TomicPosition(1,0)!).arguments(before:before,folder:folder)
            }
            precondition(SD200StreamMonitor(action) != nil && SD200StreamMonitor(.stream(name,1,2,"wide"))==nil &&
                         SD200StreamMonitor(.stream(name,2,1,"wide"))==nil)
            var receipt=closed(1000,1)
            receipt.merge(["RingWindowBytes":61696,"StreamClockSteps":31,"StreamClockRatio":0x020001f4,
                           "StreamDivisor":500,"RingLimit":326,"StreamWrites":67,"StreamStable":143360]) {_,v in v}
            pair[i].merge(receipt){_,v in v}
            precondition(RingReport.closedRound(pair[i],source:4)==1)
            for (key,value) in [("RingWindowBytes",30976),("StreamStable",75008),("StreamDivisor",750),
                                ("RingLimit",652),("RingHighWater",33),("RingClosed",2),("StreamClockSteps",0),
                                ("RingFrontKey",10000),("RingTickets",3),("RingDuo",1),("RingStart",100),
                                ("StreamClockRatio",500),("RingSource",0),("ProbeVersion",267)] {
                var bad=pair
                bad[i][key]=value
                precondition(RingReport.closedRound(bad[i],source:4)==nil)
                precondition(RingReport.nextRound(bad,card:"B",seconds:1,doubleWindow:true)==nil)
            }
            var old=pair
            old[i]["RingWindowBytes"]=nil
            precondition(RingReport.closedRound(old[i],source:4)==nil)
            precondition(RingReport.nextRound(pair,card:"A",seconds:1,doubleWindow:true)==nil)
            precondition(RingReport.nextRound(pair,card:"B",seconds:1,doubleWindow:true)==(i==0 ? 1:nil))
        }
        let completed=try SD200Target(status(pair[0],pair[1]))
        precondition(completed.actions(seconds:1).isEmpty)
        precondition(DeskDiscovery.verifiedState(completed) == .finished)
        print("D500 wide controls: two physical selections, four native requests, isolated first round")
    }
    private static func ordinaryClocks(_ a:[String:Int],_ b:[String:Int],folder:URL,
                                       closed:(Int,Int)->[String:Int],
                                       status:([String:Int],[String:Int])->InstrumentStatus) throws {
        var pair=[a,b]
        let session="7818E220-F14A-438A-92F9-23EDEC25563F"
        let durations=[1,4,2,12,8,60,4,16,120,40,300,4]
        let divisors=[500,1250,500,500,2500,2500,1250,5000,5000,12500,12500,1250]
        for (i,seconds) in durations.enumerated() {
            let div=divisors[i]
            let switched=seconds != 4
            for (index,name) in ["A","B"].enumerated() {
                let before=status(pair[0],pair[1])
                let target=try SD200Target(before)
                let view=SD200SingleStreams(target,preferred:seconds)
                precondition(!view.inProgress && view.clock==nil && view.seconds==seconds)
                precondition(!view.durations.contains(where:RingReport.clockCheck))
                let args=["desk-front-stream-disconnected",name,"0xa","0xb",String(seconds)]
                let suffix=index==0 ? []:[session]
                let request=try SD200FrontStreamRequest(args+suffix,target:target)
                precondition(!request.monitored && request.action == .stream(name,seconds,i+1,"front"))
                let optIn=["desk-monitor-disconnected"]+Array(args.dropFirst())+suffix
                if switched {
                    let monitor=try SD200FrontStreamRequest(optIn,target:target)
                    precondition(monitor.monitored && monitor.action==request.action &&
                                 monitor.position==request.position && monitor.previous==request.previous)
                } else {
                    rejected { _=try SD200FrontStreamRequest(optIn,target:target) }
                }
                let plan=SD200Plan(target:target,action:request.action)
                let issued=try plan.arguments(before:before,folder:folder)
                precondition(issued==["stream-disconnected",name,String(seconds),"0xa","0xb",
                                     folder.path,String(i+1),"front"])
                var receipt=closed(1000,i+1)
                receipt["StreamClockSteps"]=switched ? 31:0
                receipt["StreamClockRatio"]=switched ? 0x02000000|div:div
                receipt["StreamDivisor"]=div
                receipt["RingLimit"]=RingReport.limit(seconds)
                receipt["StreamWrites"]=switched ? 67:65
                pair[index].merge(receipt){_,value in value}
                for key in ["StreamClockSteps","StreamClockRatio"] {
                    var missing=pair
                    missing[index][key]=nil
                    rejected { _=try SD200Target(status(missing[0],missing[1])) }
                    var stale=pair
                    stale[index][key]! ^= 1
                    rejected { _=try SD200Target(status(stale[0],stale[1])) }
                }
            }
        }
        let done=try SD200Target(status(pair[0],pair[1]))
        precondition(done.actions(seconds:1)==[.stream("A",1,13,"front")])
        print("SD200 ordinary clocks, 24 front-end requests and 96 damaged reports rejected")
    }

    private static func clockSweep(_ a:[String:Int], _ b:[String:Int], folder:URL,five:Bool=false,
                                   closed:(Int,Int)->[String:Int],
                                   status:([String:Int],[String:Int])->InstrumentStatus) throws {
        var pair=[a,b]
        let session="15F90034-6959-4F8F-B1A3-C85FB7C03BFC"
        let rounds=five ? 4:12
        for i in 0..<rounds {
            let seconds=five ? 5:[6,9,15][i/4],limit=five ? 3256:[782,586,391][i/4]
            let divisor=five ? 500:[2500,5000,12500][i/4]
            let tag=[0,141,171,0][i%4]
            let expected=[[],["-3","0"],["0","3"],[]][i%4]
            for (index,name) in ["A","B"].enumerated() {
                let before=status(pair[0],pair[1])
                let target=try SD200Target(before)
                let view=SD200SingleStreams(target,preferred:i==0 && index==0 ? seconds:4)
                precondition(view.seconds==seconds && view.inProgress==(i>0 || index>0))
                precondition(view.hostStep==nil && DeskDiscovery.verifiedState(target) == .ready)
                guard let step=view.clock else {preconditionFailure("Missing clock point")}
                precondition(step.card==name && step.position.arguments==expected && step.round==i+1)
                precondition(step.total==rounds && step.action == .stream(name,seconds,i+1,"front"))
                precondition(SD200StreamCost(seconds:seconds,both:true)==nil)
                let cost=SD200StreamCost(seconds:seconds,both:false)
                precondition(cost?.bytes==RingWriter.waveformBytes(seconds:seconds))
                precondition(cost?.payloadMBps==8000.0/Double(RingReport.periodNS(seconds)))
                if view.inProgress {
                    precondition(view.durations==[seconds])
                    for stale in [-1,5,6,9,15,40,180] {
                        let restored=SD200SingleStreams(target,preferred:stale)
                        precondition(restored.clock==step && restored.seconds==seconds)
                    }
                } else {
                    precondition(view.durations.filter(RingReport.clockCheck)==[5,6])
                    for bad in [9,15,Int.max] {
                        let other=SD200SingleStreams(target,preferred:bad)
                        precondition(other.seconds==4 && other.clock==nil)
                    }
                }
                let args=["desk-front-stream-disconnected",name,"0xa","0xb",String(seconds)]
                let suffix=index==0 ? []:[session]
                let request=try SD200FrontStreamRequest(args+suffix+expected,target:target)
                precondition(request.name==name && request.position.arguments==expected)
                precondition(request.previous?.uuidString==(index==0 ? nil:session))
                precondition(request.action == .stream(name,seconds,i+1,"front"))
                let plan=SD200Plan(target:target,action:request.action,position:request.position)
                let issued=try plan.arguments(before:before,folder:folder)
                let call=["stream-disconnected",name,String(seconds),"0xa","0xb",folder.path,String(i+1),"front"]
                precondition(issued==call+expected && !ScopeHost.accepts(issued))
                for bad in [[],["-3","0"],["0","3"],["-2","0"],["0","3","ac0"],["0","0"]] where bad != expected {
                    rejected { _=try SD200FrontStreamRequest(args+suffix+bad,target:target) }
                }
                for other in [1,5,6,9,15] where other != seconds && (index==1 || i>0 || other==9 || other==15) {
                    var swapped=args
                    swapped[4]=String(other)
                    rejected { _=try SD200FrontStreamRequest(swapped+suffix+expected,target:target) }
                }
                let wrong=index==1 ? []:[session]
                rejected { _=try SD200FrontStreamRequest(args+wrong+expected,target:target) }
                var swapped=args
                swapped[1]=index==0 ? "B":"A"
                rejected { _=try SD200FrontStreamRequest(swapped+wrong+expected,target:target) }
                var receipt=closed(10000,i+1)
                receipt["RingFrontKey"]=10000+(tag<<16)
                receipt["StreamClockSteps"]=31
                receipt["StreamClockRatio"]=0x02000000|divisor
                receipt["StreamDivisor"]=divisor
                receipt["RingLimit"]=limit
                receipt["StreamWrites"]=67
                pair[index].merge(receipt){_,r in r}
                rejected { _=try plan.arguments(before:status(pair[0],pair[1]),folder:folder) }
            }
        }
        let done=try SD200Target(status(pair[0],pair[1]))
        for seconds in RingReport.durations+RingReport.clockDurations {
            precondition(done.actions(seconds:seconds).isEmpty)
        }
        let terminal=SD200SingleStreams(done,preferred:5)
        precondition(terminal.inProgress && terminal.clock==nil && terminal.durations.isEmpty && terminal.seconds==0)
        precondition(terminal.hostStep==nil && DeskDiscovery.verifiedState(done) == .finished)
        print("SD200 clock sweep · \(rounds) rounds · \(rounds*2) signed-host plans, positions and crossovers checked")
    }
    #endif

    private static func independentPreparation(_ initial:SD200Target,folder:URL,
                    ready:[String:Int],read:[String:Int],adjusted:[String:Int],verified:[String:Int],
                    status:([String:Int],[String:Int])->InstrumentStatus) throws {
        var x=SD200FrontSelection(rangeMV:50,bandMHz:20,independent:true)
        x.copyFirst()
        let unchanged=try x.second(version:initial.version)
        precondition(unchanged==nil)
        x.secondMV=50000
        x.secondMHz=300
        var y=SD200FrontSelection(rangeMV:5000,bandMHz:175,independent:true,secondMV:100,secondMHz:20)
        let request=["desk-analog-prepare-disconnected","0xa","0xb"]
        for mask in 0...3 {
            x.independent=mask&1 != 0
            y.independent=mask&2 != 0
            var state=try SD200AnalogSetup(target:initial,first:x,second:y)
            let pair=state.presets
            precondition(pair[0].split==x.independent && pair[1].split==y.independent)
            let args=request+pair.flatMap {[$0.rangeMV,$0.bandMHz,$0.range1MV,$0.band1MHz].map { String($0) }}
            precondition(!ScopeHost.accepts(args))
            #if PXIE_NATIVE_DESK
            let parsed=try SD200PrepareAnalogRequest(args,target:initial)
            precondition(parsed.start.presets==pair)
            for i in args.indices {
                for wrong in [args[i]+"999","0"+args[i],"-1","+20"," 20","20.0","500000","0x14",""] {
                    var changed=args
                    changed[i]=wrong
                    rejected { _=try SD200PrepareAnalogRequest(changed,target:initial) }
                }
            }
            for wrong in [Array(args.dropLast()),args+["arm"],[request[0],"0xb","0xa"]+Array(args.dropFirst(3))] {
                rejected { _=try SD200PrepareAnalogRequest(wrong,target:initial) }
            }
            #endif
            var bare=verified
            for key in ["AnalogRangeMV","AnalogBandwidthMHz"]+TomicFrontPreset.splitFields {bare[key]=nil}
            let a=bare.merging(pair[0].fields){_,n in n}
            let b=bare.merging(pair[1].fields){_,n in n}
            let stages=[status(ready,ready),status(read,ready),status(read,read),
                        status(adjusted,read),status(adjusted,adjusted),status(a,adjusted),status(a,b)]
            for n in 0..<6 {
                let plan=try state.plan()
                let sent=try plan.arguments(before:stages[n],folder:folder)
                precondition(plan.action==SD200AnalogSetup.actions[n])
                if n>=4 {
                    let i=n-4
                    let base=i==0 ? ["front-test-a-once","0xa","50"]:["front-test-b-once","0xb","5000","175"]
                    let extra=i==0 ? ["20","50000","300"]:["100","20"]
                    precondition(sent==base+(pair[i].split ? extra:[]))
                    rejected { try state.advance(i==0 ? status(b,adjusted):status(a,a)) }
                    if pair[i].split {
                        let single=TomicFrontPreset(rangeMV:pair[i].rangeMV,bandMHz:pair[i].bandMHz)!
                        let substitute=bare.merging(single.fields){_,v in v}
                        rejected { try state.advance(i==0 ? status(substitute,adjusted):status(a,substitute)) }
                    }
                }
                // The active side changes its published probe fields on
                // every step. Its driver identity must remain unchanged.
                let after=stages[n+1]
                var rebound=after.cards
                rebound[n%2].serviceID=UInt64(900+n)
                let replacement=InstrumentStatus(cards:rebound,errors:after.errors,probeOK:after.probeOK,
                                                 capabilitiesOK:after.capabilitiesOK,adcAlignmentOK:after.adcAlignmentOK)
                _=try SD200Target(replacement)
                rejected { try state.advance(replacement) }
                precondition(state.completed==n)
                try state.advance(after)
                #if PXIE_NATIVE_DESK
                rejected { _=try SD200PrepareAnalogRequest(args,target:state.current) }
                rejected { _=try SD200Preparation(state) }
                #endif
            }
            rejected { _=try state.plan() }
            precondition(state.current.actions(seconds:0).contains(.input("A")))
            precondition(state.current.actions(seconds:0).contains(.jointInput))
        }
        y.secondMHz=500
        rejected { _=try SD200AnalogSetup(target:initial,first:x,second:y) }
        let same=TomicFrontPreset(rangeMV:50,bandMHz:20)!
        let nested=TomicFrontPreset(rangeMV:1000,bandMHz:20,second:same)!
        rejected { _=try SD200AnalogSetup(target:initial,a:50,b:1000,aSecond:same) }
        rejected { _=try SD200AnalogSetup(target:initial,a:50,b:1000,bSecond:nested) }
    }

    private static func checkFineWait(_ snapshot:InstrumentStatus,card:String,preset:TomicFrontPreset,
                                      seconds:Int=40,folder:URL) throws -> Int {
        let current=try SD200Target(snapshot)
        let action=SD200Action.stream(card,seconds,1,"wait")
        precondition(current.actions(seconds:seconds).contains(action))
        precondition(!current.actions(seconds:20).contains(.stream(card,20,1,"step")))
        let index=card=="A" ? 0:1
        var board=current.cards[index].probe
        board["ProbeVersion"]=208
        let id="15F90034-6959-4F8F-B1A3-C85FB7C03BFC"
        let start=["desk-front-stream-disconnected",card,"0xa","0xb",String(seconds)+"s-edge"]+(index==0 ? []:[id])
        let direct=["stream-disconnected",card,String(seconds),"0xa","0xb",folder.path,"1","wait"]
        var n=0
        for source in 0...1 {
            let mv=preset.range(source)
            for rising in [true,false] {
                for steps in [-100,-71,-1,0,1,71,100] {
                    for h in InputHysteresis.allCases {
                        let t=RingStep.waitSetpoint(preset,input:source,rising:rising,steps:steps,
                                                     hysteresis:h,version:current.version)
                        if abs(steps+(rising ? -4:4)*h.percent)>110 {
                            precondition(t==nil)
                            continue
                        }
                        let choice=t!
                        precondition(choice.levelUV==mv*5/2*steps && choice.hysteresis==h)
                        precondition((RingStep.inputChoice(choice.arguments,board:board) != nil)==(choice.key<=495))
                        let plan=SD200Plan(target:current,action:action,sense:choice)
                        let line=try plan.arguments(before:snapshot,folder:folder)
                        precondition(line==direct+choice.arguments && !ScopeHost.accepts(line))
                        #if PXIE_NATIVE_DESK
                        let request=try SD200FrontStreamRequest(start+choice.arguments,target:current)
                        precondition(request.action==action && request.sense==choice && request.position == .zero)
                        precondition(request.previous?.uuidString==(index==0 ? nil:id))
                        #endif
                        n+=1
                    }
                }
            }
        }
        #if PXIE_NATIVE_DESK
        for suffix in [["0","rising","0","h0"],["1","falling","0","h2"],["0","rising","0","h1","h1"],
                       ["0","rising","0","ac0"],["1","falling","0","50r1"],["0","falling","0","0","0"],
                       ["0","falling","-0"],["2","rising","0"],["1","rising","0.0001"]] {
            rejected {_=try SD200FrontStreamRequest(start+suffix,target:current)}
        }
        #endif
        return n
    }

    private static func testWaitStream(_ a:[String:Int],_ b:[String:Int],closed:[String:Int],folder:URL,
                                       status:([String:Int],[String:Int])->InstrumentStatus) throws {
        func pair(_ low:Int,_ high:Int)->Int {low|(high<<32)}
        var quiet=closed
        let mask=(1<<21)-1
        quiet.merge(["RingFrontEdgeTag":0x5160b601,"RingFrontEdgeDAC":1900+(2048<<16),
                     "RingFrontEdgeCenter":32600+(32580<<16),"RingFrontEdgeBefore":pair(0x51b40002,0x10df),
                     "RingFrontEdgeActive":pair(0x46,0x11df),"RingFrontEdgeAfter":pair(0x3c076,0x10df),
                     "RingFrontEdgeChecks":pair(21,127),"RingFrontEdgeModes":mask,"RingFrontEdgeFill":0,
                     "RingFrontEdgeInputs":pair(mask,mask),"RingFrontEdgeElapsed":pair(1200,42200),
                     "RingFrontCommands":25,"RingFrontWrites":58,"RingFrontReadyPolls":60,
                     "RingFrontWaitUS":155100,"RingFrontReleaseUS":73000,"StreamDivisor":12500,
                     "RingNoStart":1,"StreamReady":0,"StreamCompleted":0,"StreamEntered":0,"StreamMatches":0,
                     "StreamStable":0,"StreamWrites":56,"StreamReads":105,
                     "RingEarly":0,"RingHighWater":0,"RingAck":0]){_,v in v}
        for n in 0..<21 {quiet["RingFrontEdge"+String(n)]=200+n*2100}
        let left=a.merging(quiet){_,v in v},right=b.merging(quiet){_,v in v}
        for value in [2,0x51a40002,0x51b40000,0x51b50002] {
            var forged=left
            forged["RingFrontEdgeBefore"]=pair(value,0x10df)
            rejected { _=try SD200Target(status(forged,b)) }
        }
        var stale=left
        stale["StreamReads"]=104
        rejected { _=try SD200Target(status(stale,b)) }
        let stages=[status(a,b),status(left,b),status(left,right)]
        let done=try SD200Target(stages[2])
        precondition(RingReport.closedRound(left,source:PXIeRingAfterFront)==1)
        for seconds in RingReport.durations {precondition(done.actions(seconds:seconds).isEmpty)}
        var tested=0
        for (i,name) in ["A","B"].enumerated() {
            let target=try SD200Target(stages[i]),action=SD200Action.stream(name,40,1,"wait")
            precondition(target.actions(seconds:40).contains(action))
            if i>0 {
                precondition(target.actions(seconds:40)==[action])
                precondition(target.actions(seconds:20).isEmpty)
            }
            rejected {_=try SD200Plan(target:target,action:action).arguments(before:stages[i],folder:folder)}
            let choices=SenseChoice.choices(rangeMV:1000,version:target.version)
            precondition(choices.count==248)
            for t in choices {
                let plan=SD200Plan(target:target,action:action,sense:t)
                let line=try plan.arguments(before:stages[i],folder:folder)
                precondition(line==["stream-disconnected",name,"40","0xa","0xb",folder.path,"1","wait"]+t.arguments)
                precondition(!ScopeHost.accepts(line))
                let step=SD200Plan(target:target,action:action,trigger:.standard(name),sense:t)
                let shifted=SD200Plan(target:target,action:action,sense:t,position:TomicPosition(1,-2)!)
                rejected {_=try step.arguments(before:stages[i],folder:folder)}
                rejected {_=try shifted.arguments(before:stages[i],folder:folder)}
                rejected {_=try plan.arguments(before:stages[1-i],folder:folder)}
                #if PXIE_NATIVE_DESK
                let id="15F90034-6959-4F8F-B1A3-C85FB7C03BFC"
                let args=["desk-front-stream-disconnected",name,"0xa","0xb","40s-edge"]+(i==0 ? []:[id])+t.arguments
                let request=try SD200FrontStreamRequest(args,target:target)
                precondition(request.sense==t && request.trigger==nil && request.action==action && request.position == .zero)
                precondition(request.previous?.uuidString==(i==0 ? nil:id))
                if tested%31==0 {
                    rejected {_=try SD200FrontStreamRequest(args+["0"],target:target)}
                    rejected {_=try SD200FrontStreamRequest(args,target:done)}
                    for index in args.indices {
                        var bad=args
                        bad[index]=index==1 ? (name=="A" ? "B":"A"):"other"
                        rejected {_=try SD200FrontStreamRequest(bad,target:target)}
                    }
                    for bad in ["-0","-99","0100","+100","106","110.0","250.1","nan","-255"] {
                        rejected {_=try SD200FrontStreamRequest(Array(args.dropLast())+[bad],target:target)}
                    }
                }
                #endif
                tested+=1
            }
        }
        precondition(tested==496)
        if a["ProbeVersion",default:0]>=208 {
            var testedPresets=0,fineCount=0
            for n in 0..<30 {
                let alt=(n+11)%30
                let field=pxieTomicSweepKey(UInt64(pxieTomicPresetAt(UInt32(n))),
                                            UInt64(pxieTomicPresetAt(UInt32(alt))),UInt64(PXIeStampAPI))
                let preset=TomicFrontPreset(encoded:UInt64(field),api:UInt64(PXIeStampAPI))!
                func board(_ old:[String:Int])->[String:Int] {
                    var row=old
                    row.removeValue(forKey:"AnalogRangeMV")
                    row.removeValue(forKey:"AnalogBandwidthMHz")
                    row.merge(preset.fields){_,v in v}
                    return row
                }
                for (i,name) in ["A","B"].enumerated() {
                    let snapshot=i==0 ? status(board(a),b):status(left,board(b))
                    let target=try SD200Target(snapshot)
                    let action=SD200Action.stream(name,40,1,"wait")
                    precondition(target.actions(seconds:40).contains(action))
                    precondition(!target.actions(seconds:40).contains(.stream(name,40,1,"step")))
                    if target.version>=209 {fineCount+=try checkFineWait(snapshot,card:name,preset:preset,folder:folder)}
                    if target.version>=210 {
                        var fast=left
                        fast["StreamDivisor"]=6250
                        fast["RingFrontEdgeTag"]! ^= 1<<28
                        let second=i==0 ? snapshot:status(fast,board(b))
                        fineCount+=try checkFineWait(second,card:name,preset:preset,seconds:20,folder:folder)
                        if i==1 {
                            let fastB=try SD200Target(second)
                            precondition(fastB.actions(seconds:40).isEmpty)
                            precondition(target.actions(seconds:20).isEmpty)
                            var partial=left
                            partial["StreamDivisor"]=6250
                            precondition(RingReport.closedRound(partial,source:4)==nil)
                            #if PXIE_NATIVE_DESK
                            let id="15F90034-6959-4F8F-B1A3-C85FB7C03BFC"
                            let prefix=["desk-front-stream-disconnected","B","0xa","0xb"]
                            let tail=[id,"0","rising","0"]
                            rejected {_=try SD200FrontStreamRequest(prefix+["40s-edge"]+tail,target:fastB)}
                            rejected {_=try SD200FrontStreamRequest(prefix+["20s-edge"]+tail,target:target)}
                            #endif
                        }
                    }
                    let source=n%2
                    let options=RingStep.waitOptions(preset,input:source,rising:i==0,positive:n%3==0,version:target.version)
                    for t in [options.first!,options.last!] {
                        let plan=SD200Plan(target:target,action:action,sense:t)
                        let line=try plan.arguments(before:snapshot,folder:folder)
                        precondition(line==["stream-disconnected",name,"40","0xa","0xb",folder.path,"1","wait"]+t.arguments)
                        rejected {_=try plan.arguments(before:stages[i],folder:folder)}
                        #if PXIE_NATIVE_DESK
                        let id="15F90034-6959-4F8F-B1A3-C85FB7C03BFC"
                        let args=["desk-front-stream-disconnected",name,"0xa","0xb","40s-edge"]+(i==0 ? []:[id])+t.arguments
                        let actual=try SD200FrontStreamRequest(args,target:target)
                        precondition(actual.sense==t && actual.trigger==nil && actual.action==action && actual.position == .zero)
                        rejected {_=try SD200FrontStreamRequest(Array(args.dropLast())+["-0"],target:target)}
                        rejected {_=try SD200FrontStreamRequest(Array(args.dropLast())+["1.23"],target:target)}
                        #endif
                        testedPresets+=1
                    }
                }
            }
            if a["ProbeVersion",default:0]>=209 {
                precondition(fineCount==(a["ProbeVersion",default:0]>=210 ? 12000:6000))
                print("SD200 signed input grid: \(fineCount) threshold and hysteresis requests across 30 mixed presets")
            }
            precondition(testedPresets==120)
            print("SD200 input edge start: 120 split range, channel and slope selections")
        }

        for k in quiet.keys {
            var p=left
            p.removeValue(forKey:k)
            precondition(RingReport.nextRound([p,b],card:"B",seconds:40,waitKey:1)==nil)
        }
        print("SD200 input edge start: 496 stream settings, no DMA on quiet end, A before B")
    }

    private static func testStepStream(_ a:[String:Int],_ b:[String:Int],closed:[String:Int],folder:URL,
                                       status:([String:Int],[String:Int])->InstrumentStatus) throws {
        var receipt=closed
        func pair(_ first:Int,_ last:Int)->Int {first | (last<<32)}
        receipt.merge(["RingFrontStepTag":0x5160b501,"RingFrontStepDAC":1900+(2048<<16),
                       "RingFrontStepFrom":27000+(27020<<16),"RingFrontStepBefore":pair(0x51b40002,0x10df),
                       "RingFrontStepActive":pair(0x46,0x11df),"RingFrontStepAfter":pair(0x3c076,0x10df),
                       "RingFrontStepChecks":pair(9,127),"RingFrontStepModes":pair(63,448),
                       "RingFrontStepInputs":pair(511,511),"RingFrontStepOther":pair(4500,34500),
                       "RingFrontStepSelected":pair(39000,69000),"RingFrontStepElapsed":pair(62000,74400),
                       "RingFrontCommands":37,"RingFrontWrites":86,"RingFrontReadyPolls":80,
                       "RingFrontWaitUS":275100,"RingFrontReleaseUS":73000,"StreamDivisor":12500]){_,v in v}
        for (i,t) in [150,2250,4350,34600,36700,38800,69100,71200,73300].enumerated() {
            receipt["RingFrontStep"+String(i)]=pair(t,i<6 ? 0:24064+(i-6)*1600)
        }
        let left=a.merging(receipt){_,v in v},right=b.merging(receipt){_,v in v}
        for value in [2,0x51a40002,0x51b40000,0x51b50002] {
            var forged=left
            forged["RingFrontStepBefore"]=pair(value,0x10df)
            rejected { _=try SD200Target(status(forged,b)) }
        }
        let stages=[status(a,b),status(left,b),status(left,right)]
        let first=try SD200Target(stages[0]),second=try SD200Target(stages[1]),done=try SD200Target(stages[2])
        precondition(first.actions(seconds:40).contains(.stream("A",40,1,"step")))
        precondition(second.actions(seconds:40)==[.stream("B",40,1,"step")])
        precondition(RingReport.closedRound(left,source:PXIeRingAfterFront)==1)
        for seconds in RingReport.durations {
            if seconds != 40 {precondition(second.actions(seconds:seconds).isEmpty)}
            precondition(done.actions(seconds:seconds).isEmpty)
        }
        var tested=0
        for (index,name) in ["A","B"].enumerated() {
            let target=index==0 ? first:second
            let action=SD200Action.stream(name,40,1,"step")
            rejected {_=try SD200Plan(target:target,action:action).arguments(before:stages[index],folder:folder)}
            for n in 1...68 {
                let t=FullTriggerChoice(key:n)!
                let plan=SD200Plan(target:target,action:action,trigger:t)
                guard let token=RingStep.tokens[n] else {
                    rejected {_=try plan.arguments(before:stages[index],folder:folder)}
                    continue
                }
                let line=try plan.arguments(before:stages[index],folder:folder)
                precondition(line==["stream-disconnected",name,"40","0xa","0xb",folder.path,"1","step",token])
                precondition(!ScopeHost.accepts(line))
                rejected {_=try plan.arguments(before:stages[1-index],folder:folder)}
                let shifted=SD200Plan(target:target,action:action,trigger:t,position:TomicPosition(1,-2)!)
                rejected {_=try shifted.arguments(before:stages[index],folder:folder)}
                #if PXIE_NATIVE_DESK
                let session="15F90034-6959-4F8F-B1A3-C85FB7C03BFC"
                let args=["desk-front-stream-disconnected",name,"0xa","0xb",token]+(index==0 ? []:[session])
                let got=try SD200FrontStreamRequest(args,target:target)
                precondition(got.action==action && got.position == .zero && got.trigger==t)
                precondition(got.previous?.uuidString==(index==0 ? nil:session))
                for i in args.indices {
                    var bad=args
                    bad[i]=i==1 ? (name=="A" ? "B":"A"):"other"
                    rejected {_=try SD200FrontStreamRequest(bad,target:target)}
                }
                rejected {_=try SD200FrontStreamRequest(args+["0","0"],target:target)}
                rejected {_=try SD200FrontStreamRequest(args,target:done)}
                #endif
                tested+=1
            }
        }
        precondition(tested==8)
        for k in receipt.keys.filter({$0.hasPrefix("RingFrontStep")}) {
            var f=left
            f.removeValue(forKey:k)
            precondition(RingReport.nextRound([f,b],card:"B",seconds:40,stepKey:68)==nil)
        }
        print("SD200 stream start: 8 accepted, 128 other trigger keys denied, no rearm or mix with free runs")
    }

    private static func testGatedDuo(_ a:[String:Int],_ b:[String:Int],closed:[String:Int],folder:URL,
                                     status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let before=status(a,b),target=try SD200Target(before)
        let shifted=DuoPositions(TomicPosition(1,-2)!,.zero)
        if target.version>=215 {
            var checked=0
            for n in 0..<30 {
                func board(_ original:[String:Int],_ i:Int,_ j:Int) -> [String:Int] {
                    let api=UInt64(PXIeStampAPI)
                    let code=pxieTomicSweepKey(UInt64(pxieTomicPresetAt(UInt32(i))),
                                              UInt64(pxieTomicPresetAt(UInt32(j))),api)
                    let row=TomicFrontPreset(encoded:UInt64(code),api:api)!
                    var state=original
                    state.removeValue(forKey:"AnalogRangeMV")
                    state.removeValue(forKey:"AnalogBandwidthMHz")
                    state.merge(row.fields){_,v in v}
                    return state
                }
                let rows=[board(a,n,(n+11)%30),board(b,(n+25)%30,(n+8)%30)]
                let snapshot=status(rows[0],rows[1])
                let current=try SD200Target(snapshot)
                let p=TomicFrontPreset(snapshot:rows[0])!
                precondition(!JointGate.eligible(rows) && !current.actions(seconds:0).contains(.gate))
                for k in 1...68 {
                    let choice=FullTriggerChoice(key:k)!
                    let maximum=min(40,p.range(choice.input)/125*5)
                    let valid=abs(choice.levelMV)<=maximum
                    let tags=JointGate.streamTags(rows,key:k)
                    precondition((tags != nil)==valid)
                    if let tags {
                        for i in 0...1 {
                            let tag=UInt64(tags[i])
                            precondition(PXIeDuoGatePreset(tag,UInt64(PXIeStampAPI))==RingFront.settings(rows[i])!)
                            precondition(PXIeDuoGatePreset(tag,UInt64(PXIeDuoFrontAPI)-1)==0)
                            precondition(PXIeDuoGateChoice(tag)==k)
                        }
                    }
                    checked+=1
                }
                for k in [1,2,33,34,67,68] {
                    let choice=FullTriggerChoice(key:k)!
                    let t=[20,150,900][n%3]
                    let plan=SD200Plan(target:current,action:.duo,trigger:choice,duoSeconds:t,duoStart:true)
                    if JointGate.streamTags(rows,key:k) != nil {
                        let args=try plan.arguments(before:snapshot,folder:folder)
                        precondition(args==[DuoRecording.frontCommand,"0xa","0xb",folder.path,"\(t)s-pxi0-edge"]+choice.arguments)
                        rejected {_=try plan.arguments(before:before,folder:folder)}
                    } else {
                        rejected {_=try plan.arguments(before:snapshot,folder:folder)}
                    }
                }
                var stale=rows
                stale[1]["AnalogBandwidth0MHz"]=99
                precondition(JointGate.streamTags(stale,key:33)==nil)
            }
            print("Paired stream selections checked on four independently configured inputs",checked)
        }
        if target.version>=216 {
            var checked=0
            for k in 4096..<8192 {
                let t=((k>>2)&255)-100
                let allowed=t<=100 && abs(t+(k&2==0 ? -1:1)*[10,4,20,40][k>>10&3])<=110
                let level=DuoLevel(key:k)
                precondition((level != nil)==allowed)
                guard let level else {continue}
                precondition(level.input==k&1 && level.steps==t && level.rising==(k&2==0))
                precondition(DuoLevel(arguments:level.arguments)==level)
                precondition(DuoPositions.capture(["20s-pxi0-level"]+level.arguments,conditioned:true)?.4==level)
                precondition(DuoPositions.capture(["20s-pxi0-level"]+level.arguments,conditioned:false)==nil)
                checked+=1
            }
            precondition(checked==3056)
            for value in [Int.min,-1,0,1,68,69,4095,8192,Int.max] {
                precondition(DuoLevel(key:value)==nil)
            }
            for k in [4096,5524,6907,7289,4499] {
                let level=DuoLevel(key:k)!
                for d in [20,150,900] {
                    let plan=SD200Plan(target:target,action:.duo,duoSeconds:d,duoStart:true,duoLevel:level)
                    let args=try plan.arguments(before:before,folder:folder)
                    precondition(args==[DuoRecording.frontCommand,"0xa","0xb",folder.path,"\(d)s-pxi0-level"]+level.arguments)
                    for other in [SD200Plan(target:target,action:.duo,trigger:.standard("A"),duoSeconds:d,duoStart:true,duoLevel:level),
                                  SD200Plan(target:target,action:.duo,duoSeconds:d,duoLevel:level),
                                  SD200Plan(target:target,action:.duo,position:TomicPosition(0,0,loadMask:1)!,
                                             duoSeconds:d,duoStart:true,duoLevel:level),
                                  SD200Plan(target:target,action:.gate,trigger:.standard("A"),duoLevel:level)] {
                        rejected {_=try other.arguments(before:before,folder:folder)}
                    }
                    #if PXIE_NATIVE_DESK
                    let prefix=["desk-acquire-disconnected","duo-front","0xa","0xb","\(d)s-pxi0-level"]
                    let line=prefix+level.arguments
                    let item=try SD200DeskAcquisition(line,expected:["0xa","0xb"])
                    precondition(item.trigger==nil && item.duoLevel==level && item.duoKey==k && item.duoStart &&
                                 item.duoSeconds==d && item.duoPaths == .zero)
                    for bad in [Array(line.dropLast()),line+["h1"],prefix+["1","falling","100","h10"],
                                prefix+["0","falling","-0","auto"],prefix+["1","rising","+1","auto"],
                                prefix+["0","rising","0","h0"],prefix+["0","rise","0","h1"]] {
                        rejected {_=try SD200DeskAcquisition(bad,expected:["0xa","0xb"])}
                    }
                    #endif
                }
            }
            if target.version>=218 {
                let level=DuoLevel(key:5524)!
                for first in 0...3 {
                    for second in 0...3 {
                        let paths=DuoPositions(TomicPosition(-2,0,acMask:1,loadMask:first)!,
                                               TomicPosition(4,-3,acMask:2,loadMask:second)!)
                        for d in [20,150,900] {
                            let parts=[DuoPositions.levelToken(d)]+level.arguments+paths.arguments
                            let plan=SD200Plan(target:target,action:.duo,duoPaths:paths,duoSeconds:d,duoStart:true,duoLevel:level)
                            let args=try plan.arguments(before:before,folder:folder)
                            precondition(args==[DuoRecording.frontCommand,"0xa","0xb",folder.path]+parts)
                            precondition(args.count==17+(first==0 ? 0:1)+(second==0 ? 0:1))
                            precondition(DuoPositions.capture(parts,conditioned:true)?.1==paths)
                            #if PXIE_NATIVE_DESK
                            let line=["desk-acquire-disconnected","duo-front","0xa","0xb"]+parts
                            let item=try SD200DeskAcquisition(line,expected:["0xa","0xb"])
                            precondition(item.duoPaths==paths && item.duoKey==5524 && item.duoSeconds==d)
                            if second==0 {
                                let extra=try SD200DeskAcquisition(line+["50r0"],expected:["0xa","0xb"])
                                precondition(extra.duoPaths.b.loadMask==1)
                            }
                            rejected {_=try SD200DeskAcquisition(line+["50r0","50r1"],expected:["0xa","0xb"])}
                            #endif
                        }
                    }
                }
                print("Shared stream loads: 16 termination combinations with split AC and offsets, three durations")
            }
            if target.version>=217 {
                let paths=DuoPositions(TomicPosition(-2,0,acMask:1)!,TomicPosition(4,-3,acMask:2)!)
                let axes=["A","-2","0","ac0","B","4","-3","ac1"]
                precondition(paths.arguments==axes)
                for k in 4096..<8192 {
                    guard let level=DuoLevel(key:k) else {continue}
                    let y=2*level.steps+(level.input==0 ? 50:0)
                    let reset=y+(level.rising ? -1:1)*[20,8,40,80][level.width]
                    let legal=abs(y)<=200 && abs(reset)<=220
                    let tags=JointGate.streamTags([a,b],key:k,positions:paths)
                    precondition((tags != nil)==legal)
                }
                for d in [20,150,900] {
                    let prefix=["\(d)s-pxi0-level"]
                    for k in [5524,6907,7289] {
                        let level=DuoLevel(key:k)!
                        let parts=prefix+level.arguments+axes
                        let plan=SD200Plan(target:target,action:.duo,duoPaths:paths,duoSeconds:d,duoStart:true,duoLevel:level)
                        let args=try plan.arguments(before:before,folder:folder)
                        precondition(args==[DuoRecording.frontCommand,"0xa","0xb",folder.path]+parts)
                        precondition(DuoPositions.capture(parts,conditioned:true)?.1==paths)
                        #if PXIE_NATIVE_DESK
                        let item=try SD200DeskAcquisition(["desk-acquire-disconnected","duo-front","0xa","0xb"]+parts,expected:["0xa","0xb"])
                        precondition(item.duoPaths==paths && item.duoKey==k && item.duoSeconds==d)
                        #endif
                    }
                    let blocked=DuoLevel(input:0,rising:true,steps:76,width:0)!
                    rejected {_=try SD200Plan(target:target,action:.duo,duoPaths:paths,duoSeconds:d,duoStart:true,duoLevel:blocked)
                                    .arguments(before:before,folder:folder)}
                    let start=prefix+blocked.arguments
                    for bad in [["A","0","0"],["A","0","0","50r1","50r0"],["B","1","2","ac1","A","3","4"],
                                ["B","4","5"],["A","-4","1","A","-4","1"]] {
                        precondition(DuoPositions.capture(start+bad,conditioned:true)==nil)
                    }
                }
                print("Paired held: four offsets, split coupling, trigger and rearm limits verified")
            }
            print("Paired comparator: 3056 settings, 1040 reserved or out of range, all three durations checked")
        }
        if target.version>=225 {
            for input in 0...1 {
                for rising in [true,false] {
                    let step=DuoStep(input:input,rising:rising)!
                    let k=0x2000 | (rising ? 1:67)
                    precondition(step.key==k+input && step.edge.levelMV==(rising ? -40:40))
                    let path=["20s-pxi0-step",String(input),rising ? "rising":"falling"]
                    precondition(step.arguments==path && DuoStep(arguments:path)==step)
                    let values=DuoPositions.capture(path,conditioned:true)!
                    precondition(values.0==20 && values.1 == .zero && values.2 && values.3==nil &&
                                 values.4==nil && values.5==step && DuoPositions.capture(path,conditioned:false)==nil)
                    let tags=JointGate.streamTags([a,b],key:step.key)
                    precondition(tags==[UInt32(0x5160bc00|step.edge.key),UInt32(0x5160bd00|step.edge.key)])
                    precondition(JointGate.streamTags([a,b],key:step.key,positions:shifted)==nil)
                    let item=SD200Plan(target:target,action:.duo,duoSeconds:20,duoStart:true,duoStep:step)
                    let args=try item.arguments(before:before,folder:folder)
                    precondition(args==[DuoRecording.frontCommand,"0xa","0xb",folder.path]+path && !ScopeHost.accepts(args))
                    precondition(item.duoKey==step.key && item.trigger==nil && item.duoLevel==nil)
                    for wrong in [
                        SD200Plan(target:target,action:.duo,duoSeconds:20,duoStep:step),
                        SD200Plan(target:target,action:.duo,duoSeconds:150,duoStart:true,duoStep:step),
                        SD200Plan(target:target,action:.duo,duoPaths:shifted,duoSeconds:20,duoStart:true,duoStep:step),
                        SD200Plan(target:target,action:.duo,trigger:step.edge,duoSeconds:20,duoStart:true,duoStep:step),
                        SD200Plan(target:target,action:.duo,duoSeconds:20,duoStart:true,
                                  duoLevel:DuoLevel(input:input,rising:rising,steps:0,width:0),duoStep:step)] {
                        rejected {_=try wrong.arguments(before:before,folder:folder)}
                    }
                    #if PXIE_NATIVE_DESK
                    let prefix=["desk-acquire-disconnected","duo-front","0xa","0xb"]
                    let request=try SD200DeskAcquisition(prefix+path,expected:["0xa","0xb"])
                    precondition(request.duoStart && request.duoKey==step.key && request.duoStep==step &&
                                 request.duoSeconds==20 && request.duoPaths == .zero && request.trigger==nil)
                    let invalid=[Array(path.dropLast()),path+["0"],path+shifted.arguments,
                                 [path[0],"0"+path[1],path[2]],[path[0],"2",path[2]],
                                 [path[0],path[1],"rise"],["150s-pxi0-step",path[1],path[2]],
                                 ["20s-pxi0-edge",path[1],path[2]],["20s-pxi0",path[1],path[2]]]
                    for suffix in invalid {
                        precondition(DuoPositions.capture(suffix,conditioned:true)==nil)
                        rejected {_=try SD200DeskAcquisition(prefix+suffix,expected:["0xa","0xb"])}
                    }
                    rejected {_=try SD200DeskAcquisition([prefix[0],"duo","0xa","0xb"]+path,expected:["0xa","0xb"])}
                    #endif
                }
            }
            print("Paired step: four explicit return tests, incompatible tokens and settings denied")
        }
        let modes=target.version>=214 ? [20,150,900]:[20]
        for requested in modes {
            let prefix=[DuoRecording.frontCommand,"0xa","0xb",folder.path,"\(requested)s-pxi0-edge"]
            for key in 1...68 {
                let t=FullTriggerChoice(key:key)!
                let plan=SD200Plan(target:target,action:.duo,trigger:t,duoSeconds:requested,duoStart:true)
                let args=try plan.arguments(before:before,folder:folder)
                precondition(args==prefix+t.arguments && !ScopeHost.accepts(args))
                precondition(DuoPositions.capture(Array(args.dropFirst(4)),conditioned:true)?.3==t)
                for other in [SD200Plan(target:target,action:.duo,trigger:t,duoSeconds:requested),
                              SD200Plan(target:target,action:.duo,trigger:t,duoSeconds:10,duoStart:true),
                              SD200Plan(target:target,action:.duo,trigger:t,duoPaths:shifted,duoSeconds:requested,duoStart:true)] {
                    rejected {_=try other.arguments(before:before,folder:folder)}
                }
                #if PXIE_NATIVE_DESK
                let line=["desk-acquire-disconnected","duo-front","0xa","0xb","\(requested)s-pxi0-edge"]+t.arguments
                let request=try SD200DeskAcquisition(line,expected:["0xa","0xb"])
                precondition(request.duoStart && request.trigger==t && request.duoSeconds==requested &&
                             request.action == .duo && request.duoPaths == .zero && request.previous==nil)
                for suffix in [Array(line.dropLast()),line+["0"],line+shifted.arguments,Array(line.dropLast())+["-0"]] {
                    rejected {_=try SD200DeskAcquisition(suffix,expected:["0xa","0xb"])}
                }
                rejected {_=try SD200DeskAcquisition(line,expected:["0xb","0xa"])}
                #endif
            }
            func finish(_ left:Bool,_ quiet:Bool) -> [String:Int] {
                let role=left ? 0x5160ba44:0x5160bb44
                var fields=(left ? a:b).merging(closed){_,v in v}
                fields.merge(["RingLimit":RingReport.limit(requested),"RingDuo":1,"RingTickets":quiet ? 1:3,"StreamDivisor":6250,
                              "RingStart":role,"RingStartReady":1,"RingStartClosed":1,"RingStartPolls":3,
                              "RingStartPins":127,"RingStartPulse":0,"RingFrontGate":role,"RingFrontLevel":left ? 150407280:0,
                              "StreamWrites":left ? 147:81,"StreamReads":left ? 294:170]){_,v in v}
                if left {
                    fields.merge(["RingFrontCommands":25,"RingFrontWrites":58,"RingFrontReadyPolls":50,
                                  "RingFrontWaitUS":155100,"RingFrontSetupUS":83202,"RingFrontReleaseUS":72618]){_,v in v}
                }
                if quiet {
                    fields["RingNoStart"]=1
                    for k in ["StreamCompleted","StreamEntered","StreamMatches","StreamStable","RingEarly",
                              "RingHighWater","RingAck","StreamReady"] {fields[k]=0}
                }
                return fields
            }
            for quiet in [true,false] {
                let rows=[finish(true,quiet),finish(false,quiet)]
                precondition(DuoRecording.completedWait(rows,key:68)==quiet && DuoRecording.committed(rows) != quiet)
                precondition(!DuoRecording.completedWait(rows,key:1))
                precondition(DuoRecording.completedWait(rows,key:68,seconds:requested)==quiet)
                let other=requested==20 ? 150:20
                precondition(!DuoRecording.completedWait(rows,key:68,seconds:other))
                var mismatch=rows
                mismatch[1]["RingLimit"]=RingReport.limit(other)
                precondition(!DuoRecording.completedWait(mismatch) && !DuoRecording.committed(mismatch))
                rejected {_=try SD200Target(status(mismatch[0],mismatch[1]))}
                let done=try SD200Target(status(rows[0],rows[1]))
                for seconds in RingReport.durations {precondition(done.actions(seconds:seconds).isEmpty)}
                rejected {_=try SD200Target(status(rows[0],b))}
                rejected {_=try SD200Target(status(rows[1],rows[0]))}
                rejected {_=try SD200Target(status(rows[0],finish(false,!quiet)))}
                for i in 0...1 {
                    let keys=rows[i].keys.filter{$0.hasPrefix("RingStart") || ["RingTickets","RingDuo","RingFrontGate","RingFrontLevel"].contains($0)}
                    for k in keys {
                        var bad=rows
                        bad[i][k]=nil
                        rejected {_=try SD200Target(status(bad[0],bad[1]))}
                    }
                }
                var torn=rows[1]
                torn["RingStart"]=0x5160bb43
                torn["RingFrontGate"]=0x5160bb43
                rejected {_=try SD200Target(status(rows[0],torn))}
            }
        }
        print("Analog paired stream: \(68*modes.count) starts, \(2*modes.count) clean terminal states, blocked mixed members and stale releases")
    }

    private static func testJointGate(_ current:SD200Target,before:InstrumentStatus,folder:URL,
                                      status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let base=current.cards.map(\.probe)
        precondition(JointGate.eligible(base) && SD200Operation(.gate) == .startEdge)
        precondition(SD200Plan.acceptsCache([JointGate.cache,"AB"]))
        for name in ["A","B","BA","ab",""] {precondition(!SD200Plan.acceptsCache([JointGate.cache,name]))}
        for moved in [0,1] {
            var rows=base
            for i in 0...1 {
                let a=i==0,drive=1-i
                let row=["GateReady":1,"GateStage":10,"GateFailure":0,"GateAt":0,"GateObserved":0,
                         "GateSource":drive,"GateKey":33,"GateMoved":moved,"GateBefore":2,
                         "GateSelected":a ? 0x46:3,"GateReleased":0x3c076,"GatePins":127,"GateEcho":drive*0x120,
                         "GateDriven":drive,"GateDisabled":drive,"GateClock":0x10df,
                         "GateReads":a ? 316:179,"GateWrites":a ? 177:84,"GateCommands":a ? 37:0,
                         "GateSeen":moved==1 ? 36:4,"GateChecks":4+drive,"GateSamples":9,
                         "GateFinal":1,"GateFlags":0x7c7f,"GateRaw":moved*327680,
                         "GateElapsed":a ? 399000:325000,"GateReturned":1]
                rows[i].merge(row){_,v in v}
            }
            let finished=try SD200Target(status(rows[0],rows[1]))
            precondition(finished.actions(seconds:0).isEmpty && finished.actions(seconds:40).isEmpty)
            precondition(!JointGate.eligible(rows) && ComparatorStart.next(rows)==nil)
            for i in rows.indices {
                var partial=rows
                partial[i]=base[i]
                rejected {_=try SD200Target(status(partial[0],partial[1]))}
                for key in rows[i].keys where key.hasPrefix("Gate") {
                    var bad=rows
                    bad[i].removeValue(forKey:key)
                    rejected {_=try SD200Target(status(bad[0],bad[1]))}
                    bad[i][key] = -1
                    rejected {_=try SD200Target(status(bad[0],bad[1]))}
                }
                for (k,v) in [("GateKey",34),("GateSource",i),("ComparatorReady",1),
                              ("GateEcho",0xffff),("GateMoved",1-moved),("GateChecks",3),
                              ("GateRaw",77),("GateUnknown",0),("AnalogBandwidthMHz",175)] {
                    var bad=rows
                    bad[i][k]=v
                    rejected {_=try SD200Target(status(bad[0],bad[1]))}
                }
            }
            for key in 1...68 {
                let t=FullTriggerChoice(key:key)!
                let plan=SD200Plan(target:current,action:.gate,trigger:t)
                let args=try plan.arguments(before:before,folder:folder)
                precondition(args==[JointGate.command,"0xa","0xb"]+t.arguments)
                precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                rejected {_=try plan.arguments(before:status(rows[0],rows[1]),folder:folder)}
                #if PXIE_NATIVE_DESK
                let args2=["desk-"+args[0]]+args.dropFirst()
                let valid=try SD200GateRequest(args2,target:current)
                precondition(valid.choice==t)
                for j in args2.indices {
                    var bad=args2
                    bad[j]="?"
                    rejected {_=try SD200GateRequest(bad,target:current)}
                }
                rejected {_=try SD200GateRequest(args2+["AB"],target:current)}
                rejected {_=try SD200GateRequest(args2,target:finished)}
                #endif
            }
        }
        rejected {_=try SD200Plan(target:current,action:.gate).arguments(before:before,folder:folder)}
        rejected {_=try SD200Plan(target:current,action:.gate,trigger:.standard("A"),duoStart:true)
            .arguments(before:before,folder:folder)}
        print("SD200 shared comparator START: 68 signed choices, coupled wait and motion, partial reports and mixed sessions denied")
    }

    private static func testComparatorStart(_ initial:SD200Target,before:InstrumentStatus,folder:URL,
                                            status:([String:Int],[String:Int])->InstrumentStatus) throws {
        let base=initial.cards.map(\.probe)
        let paths=SD200AnalogPaths(initial)
        precondition(paths.version==initial.version && paths.registryIDs==initial.cards.map(\.identity))
        precondition(!paths.captureRequested && !paths.analogStartVerified)
        precondition(paths.reference.contains(.init(cards:"A",kind:"input",seconds:nil)))
        precondition(paths.reference.contains(.init(cards:"AB",kind:"sharedInput",seconds:nil)))
        precondition(paths.reference.contains(.init(cards:"A",kind:"internalSeries",seconds:nil)))
        precondition(paths.experimentalStart.contains(.init(cards:"A",kind:"cursorCheck",seconds:nil)))
        precondition(paths.experimentalStart.contains(.init(cards:"A",kind:"stepStream",seconds:40)))
        precondition(paths.experimentalStart.contains(.init(cards:"A",kind:"inputStream",seconds:20)))
        precondition(paths.experimentalStart.contains(.init(cards:"A",kind:"inputStream",seconds:40)))
        precondition(paths.experimentalStart.filter{$0.kind=="sharedStream"}.compactMap(\.seconds).sorted()==[20,150,900])
        precondition(ComparatorStart.count(base)==0 && ComparatorStart.next(base)=="A")
        let receipt=["ComparatorReady":1,"ComparatorStage":10,"ComparatorFailure":0,"ComparatorAt":0,
                     "ComparatorObserved":0,"ComparatorKey":33,"ComparatorMoved":1,"ComparatorBefore":2,
                     "ComparatorSelected":0x46,"ComparatorReleased":0x3c076,"ComparatorPins":127,
                     "ComparatorSamples":9,"ComparatorClock":0x10df,"ComparatorWrites":173,
                     "ComparatorReads":324,"ComparatorCommands":37,"ComparatorSeen":36,
                     "ComparatorFinal":1,"ComparatorFlags":0x7c7f,"ComparatorRaw":327680,
                     "ComparatorElapsed":289039,"ComparatorReturned":1]
        var missed=receipt
        missed["ComparatorKey"]=36;missed["ComparatorMoved"]=0;missed["ComparatorSeen"]=4;missed["ComparatorRaw"]=0
        let a=base[0].merging(receipt){_,v in v},b=base[1].merging(missed){_,v in v}
        let peer=status(a,base[1]),second=try SD200Target(peer),finished=try SD200Target(status(a,b))
        let once=SD200AnalogPaths(second),twice=SD200AnalogPaths(finished)
        precondition(once.reference.isEmpty && once.experimentalStart==[.init(cards:"B",kind:"cursorCheck",seconds:nil)])
        precondition(twice.reference.isEmpty && twice.experimentalStart.isEmpty)
        var selected=a
        selected["ComparatorSelected"]=0x47
        precondition(ComparatorStart.next([selected,base[1]])=="B")
        for (key,value) in [("ComparatorBefore",0),("ComparatorSelected",0x48),("ComparatorReleased",2),
                            ("ComparatorReleased",0x4000),("ComparatorReleased",0x47),("ComparatorPins",31),
                            ("ComparatorReads",323),("ComparatorSelected",0x148),("ComparatorSelected",0x10148)] {
            var invalid=selected
            invalid[key]=value
            rejected {_=try SD200Target(status(invalid,base[1]))}
        }
        precondition(second.actions(seconds:0)==[.startEdge("B")] && finished.actions(seconds:0).isEmpty)
        for (target,source,name) in [(initial,before,"A"),(second,peer,"B")] {
            precondition(SD200Plan.acceptsCache([ComparatorStart.cache,name]))
            precondition(!SD200Plan.acceptsCache([ComparatorStart.command,name]))
            let action=SD200Action.startEdge(name)
            for key in 1...68 {
                let t=FullTriggerChoice(key:key)!
                let plan=SD200Plan(target:target,action:action,trigger:t)
                let args=try plan.arguments(before:source,folder:folder)
                precondition(args==[ComparatorStart.command,name,"0xa","0xb"]+t.arguments)
                precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                #if PXIE_NATIVE_DESK
                let native=["desk-"+args[0]]+args.dropFirst()
                let request=try SD200ComparatorRequest(native,target:target)
                precondition(request.choice==t && request.name==name)
                for i in native.indices {
                    var bad=native
                    bad[i]=i==1 ? (name=="A" ? "B":"A"):"invalid"
                    rejected { _=try SD200ComparatorRequest(bad,target:target) }
                }
                rejected { _=try SD200ComparatorRequest(native,target:finished) }
                rejected { _=try SD200ComparatorRequest(native+["20"],target:target) }
                #endif
            }
            rejected { _=try SD200Plan(target:target,action:action).arguments(before:source,folder:folder) }
            rejected { _=try SD200Plan(target:target,action:action,trigger:.standard(name),duoStart:true)
                .arguments(before:source,folder:folder) }
        }
        rejected { _=try SD200Target(status(base[0],b)) }
        for key in receipt.keys {
            var changed=a
            changed.removeValue(forKey:key)
            rejected { _=try SD200Target(status(changed,b)) }
            changed[key] = -1
            rejected { _=try SD200Target(status(changed,b)) }
        }
        for (key,value) in [("ComparatorMoved",0),("ComparatorSelected",0xbad),("ComparatorPins",63),
                            ("ComparatorSamples",8),("ComparatorClock",0x11df),("ComparatorSeen",4),
                            ("ComparatorRaw",0),("ComparatorKey",69),("ComparatorFailure",1),
                            ("AnalogBandwidthMHz",175),("InputReady",1),("LaunchReady",1)] {
            var changed=a
            changed[key]=value
            rejected { _=try SD200Target(status(changed,b)) }
        }
        print("ScopeDesk analog start: all 136 host requests, sequential A and B, moved and quiet, evidence rejection")
    }

    private static func sharedWaitPlans(_ target:SD200Target,_ before:InstrumentStatus,_ folder:URL,
                    _ choice:SenseChoice,_ held:TomicPosition,_ preset:TomicFrontPreset,_ args:[String],
                    _ status:([String:Int],[String:Int])->InstrumentStatus) throws {
        precondition(!InputDeadline.medium.sharedAvailable(271) && InputDeadline.long.sharedAvailable(272))
        var valid=0,stops=0
        for limit in [InputDeadline.medium,.long] {
            let opposite:InputDeadline=limit == .medium ? .long:.medium
            for d in [InputDepth.two,.four,.eight,.sixteen] {
                let n=d.rawValue
                let maxHold=n==16 ? (limit == .long ? 10000:5000):n==8 && limit == .medium ? 10000:20000
                for at in InputOrigin.allCases {
                    for hold in InputHoldoff.allCases {
                        let trial=SD200Plan(target:target,action:.jointInput,sense:choice,position:held,inputDepth:d,
                                           inputOrigin:at,inputHoldoff:hold,inputDeadline:limit)
                        let extras=d.suffix+at.suffix+hold.suffix+limit.suffix
                        let tokens=Array(args.dropFirst(4))+extras
                        precondition(PairedAnalogTrial.inputPlan(tokens,preset:preset,version:271)==nil)
                        if hold.us>maxHold {
                            rejected { _=try trial.arguments(before:before,folder:folder) }
                            precondition(PairedAnalogTrial.inputPlan(tokens,preset:preset)==nil)
                            continue
                        }
                        let sent=try trial.arguments(before:before,folder:folder)
                        precondition(sent==args+extras && !ScopeHost.accepts(sent))
                        let native=["desk-joint-input-disconnected","0xa","0xb"]+tokens
                        guard let (c,b,count,place,h,wait)=PairedAnalogTrial.inputPlan(tokens,preset:preset) else {preconditionFailure()}
                        precondition(c==choice && b==held && count==d && place==at && h==hold && wait==limit)
                        #if PXIE_NATIVE_DESK
                        let request=try SD200JointInputRequest(native,target:target)
                        precondition(request.choice==choice && request.listener==held && request.depth==d)
                        precondition(request.origin==at && request.holdoff==hold && request.deadline==limit)
                        for extra in [limit.suffix[0],opposite.suffix[0],"arm1","series1","wait40ms","hold2500us"] {
                            rejected {_=try SD200JointInputRequest(native+[extra],target:target)}
                        }
                        #else
                        precondition(!ScopeHost.accepts(native))
                        #endif
                        valid+=1
                        if at != .threeQuarters || hold.us != maxHold {continue}
                        for i in 0...n {
                            let rows=try [0,1].map {j in
                                try trial.jointInputState(j,count:i,polls:j==0 ? 79:130,transfers:i==n ? 689*n+j:0)
                            }
                            for row in rows {
                                precondition(row["JointDeadlineUS"]==limit.us && row["JointInputCount"]==i)
                                precondition(row["JointPages"]==(i==n ? 53*n:0) && row["JointMaster"]==(i==n ? 1:0))
                            }
                            let committed=try SD200Target(status(rows[0],rows[1]))
                            precondition(committed.actions(seconds:0).isEmpty)
                            precondition(PairedAnalogTrial.finishedInput(rows,expected:choice,records:i,
                                listener:held,origin:at,holdoff:hold,depth:d,deadline:limit))
                            precondition(!PairedAnalogTrial.finishedInput(rows,deadline:opposite))
                            for j in 0...1 {
                                for wrong in [nil,40000,opposite.us,limit.us+1] as [Int?] {
                                    var bad=rows
                                    bad[j]["JointDeadlineUS"]=wrong
                                    precondition(!PairedAnalogTrial.finishedInput(bad))
                                    rejected { _=try SD200Target(status(bad[0],bad[1])) }
                                }
                            }
                            if i<n {stops+=1}
                        }
                    }
                }
            }
        }
        precondition(valid==144 && stops==60)
        print("ScopeDesk shared wait: 144 matched plans, all 60 quiet or partial stops and both listener deadlines")
    }

    private static func sharedInputs(_ target:SD200Target,before:InstrumentStatus,folder:URL,
                                    status:([String:Int],[String:Int])->InstrumentStatus) throws {
        precondition(target.actions(seconds:0).contains(.jointInput))
        let original=target.cards.map(\.probe)
        let a=TomicFrontPreset(snapshot:original[0])!
        let step=a.rangeMV<=5000 ? 1:0
        let position=a.rangeMV==5000 ? 171:153
        let choice=SenseChoice(key:512|(position<<16)|(3<<24)|(step<<26),preset:a)!
        precondition(choice.held.first==(a.rangeMV==5000 ? 0: -2) && choice.held.second==3)
        let right=TomicFrontPreset(snapshot:original[1])!
        let positionB=TomicPosition(2,right.range(1)==5000 ? 0: -1,acMask:2,loadMask:right.range(1)<=5000 ? 2:0)!
        let keyB=positionB.listenerKey(preset:right.field,version:target.version)!
        let plan=SD200Plan(target:target,action:.jointInput,sense:choice,position:positionB)
        let args=try plan.arguments(before:before,folder:folder)
        let legacy=try SD200Plan(target:target,action:.jointInput,sense:choice).arguments(before:before,folder:folder)
        precondition(legacy==[PairedAnalogTrial.inputCommand,"0xa","0xb",folder.path]+choice.arguments)
        precondition(args==legacy+positionB.listenerArguments)
        if target.version>=201 && ((a.rangeMV==1000 && right.rangeMV==100) || a.split) {
            precondition(PairedAnalogTrial.mayArm(original,fixed:true,depth:.four))
            #if PXIE_NATIVE_DESK
            let base=["desk-joint-input-disconnected","0xa","0xb"]+choice.arguments
            let suffix=positionB.listenerArguments+["4r"]
            for incorrect in [["4r"]+positionB.listenerArguments,suffix+["4r"],suffix+["arm1"],
                              suffix+["hold20000us"],positionB.listenerArguments+["08r"],
                              positionB.listenerArguments+["pre50","4r"],suffix+["hold5000us","pre25"]] {
                rejected {_=try SD200JointInputRequest(base+incorrect,target:target)}
            }
            #endif
            for bad in InputDepth.allCases where !bad.permitsSharedInput(version:target.version) {
                rejected { _=try SD200Plan(target:target,action:.jointInput,sense:choice,inputDepth:bad)
                    .arguments(before:before,folder:folder) }
            }
            for depth in [InputDepth.four,.eight,.sixteen] where depth.permitsSharedInput(version:target.version) {
                let n=depth.rawValue
                let maxUS=n==16 ? 0:n==8 ? 5000:10000
                let suffix=positionB.listenerArguments+[String(n)+"r"]
                precondition(PairedAnalogTrial.mayArm(original,fixed:true,depth:depth))
                precondition(depth.permitsSharedInput(version:n==4 ? 201:265))
                precondition(!depth.permitsSharedInput(version:n==4 ? 200:264))
                #if PXIE_NATIVE_DESK
                for tail in [["arm1"],["pre0"],["8r"],["16r"],["series1"],["2r"],["pre75","pre25"]] {
                    rejected { _=try SD200JointInputRequest(base+suffix+tail,target:target) }
                }
                #endif
                for at in InputOrigin.allCases {
                    for delay in InputHoldoff.allCases {
                        let plan=SD200Plan(target:target,action:.jointInput,sense:choice,position:positionB,
                                           inputDepth:depth,inputOrigin:at,inputHoldoff:delay)
                        if delay.us>maxUS {
                            rejected { _=try plan.arguments(before:before,folder:folder) }
                            continue
                        }
                        let extras=suffix+at.suffix+delay.suffix
                        let sent=try plan.arguments(before:before,folder:folder)
                        precondition(sent==legacy+extras && !ScopeHost.accepts(sent))
                        #if PXIE_NATIVE_DESK
                        let request=try SD200JointInputRequest(base+extras,target:target)
                        precondition(request.depth == depth && request.origin==at && request.holdoff==delay)
                        precondition(request.choice==choice && request.listener==positionB)
                        #endif
                        for count in 0...n {
                            var rows=[[String:Int]]()
                            for i in 0...1 {
                                let reads=count==n ? 689*n+i:0
                                let row=try plan.jointInputState(i,count:count,polls:69,transfers:reads)
                                precondition(row["JointInputTarget"]==n && row["JointInputCount"]==count)
                                precondition(row["JointEventBytes"]==(count==n ? n*(i==0 ? 40:32):0))
                                precondition(row["JointMaster"]==(count==n ? 1:0))
                                rejected { _=try plan.jointInputState(i,count:count,polls:69,transfers:count==n ? 1378:1) }
                                rows.append(row)
                            }
                            let done=status(rows[0],rows[1])
                            let end=try SD200Target(done)
                            precondition(end.actions(seconds:0).isEmpty && end.sharedRecordCount==n)
                            precondition(PairedAnalogTrial.finishedInput(rows,expected:choice,records:count,
                                listener:positionB,origin:at,holdoff:delay,depth:depth))
                            precondition(!PairedAnalogTrial.finishedInput(rows,depth:.two))
                            rejected { _=try plan.arguments(before:done,folder:folder) }
                            if at == .standard && delay == .off {
                                for i in 0...1 {
                                    for key in ["JointInputTarget","JointInputCount","JointEventBytes","JointTransfers","JointMaster"] {
                                        var bad=rows
                                        bad[i][key]=nil
                                        rejected { _=try SD200Target(status(bad[0],bad[1])) }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        if target.version>=272 && (a.split || (a.rangeMV==1000 && right.rangeMV==100)) {
            try sharedWaitPlans(target,before,folder,choice,positionB,a,args,status)
        } else if target.version<272 {
            for limit in [InputDeadline.medium,.long] {
                rejected { _=try SD200Plan(target:target,action:.jointInput,sense:choice,inputDeadline:limit)
                        .arguments(before:before,folder:folder) }
            }
        }
        let values=PairedAnalogTrial.inputSettings(Array(args.dropFirst(4)),preset:a)
        precondition(values?.0==choice && values?.1==positionB)
        if right.range(1)>=5000 {
            rejected { _=try SD200Plan(target:target,action:.jointInput,sense:choice,position:TomicPosition(1,1,loadMask:2)!)
                .arguments(before:before,folder:folder) }
        }
        precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
        rejected { _=try SD200Plan(target:target,action:.jointInput).arguments(before:before,folder:folder) }
        rejected { _=try SD200Plan(target:target,action:.joint,sense:choice).arguments(before:before,folder:folder) }
        rejected { _=try SD200Plan(target:target,action:.jointInput,trigger:.standard("A"),sense:choice)
            .arguments(before:before,folder:folder) }
        if step==0,let invalid=SenseChoice(key:512|(1<<26),rangeMV:a.rangeMV,receiver:true) {
            rejected { _=try SD200Plan(target:target,action:.jointInput,sense:invalid)
                .arguments(before:before,folder:folder) }
        }
        #if PXIE_NATIVE_DESK
        let prefix=["desk-joint-input-disconnected","0xa","0xb"]
        let cmd=prefix+choice.arguments
        for at in InputOrigin.allCases {
            for hold in InputHoldoff.allCases where hold != .off {
                let base=cmd+positionB.listenerArguments
                let exact=base+at.suffix+hold.suffix
                let job=SD200Plan(target:target,action:.jointInput,sense:choice,position:positionB,
                                  inputOrigin:at,inputHoldoff:hold)
                if target.version>=178 {
                    let request=try SD200JointInputRequest(exact,target:target)
                    precondition(request.origin==at && request.holdoff==hold)
                    let sent=try job.arguments(before:before,folder:folder)
                    precondition(sent==args+at.suffix+hold.suffix)
                    rejected { _=try SD200JointInputRequest(exact+hold.suffix,target:target) }
                    rejected { _=try SD200JointInputRequest(exact+["arm1"],target:target) }
                    if at != .standard {rejected { _=try SD200JointInputRequest(base+hold.suffix+at.suffix,target:target) }}
                } else {
                    rejected { _=try SD200JointInputRequest(exact,target:target) }
                    rejected { _=try job.arguments(before:before,folder:folder) }
                }
            }
        }
        if target.version>=159 {
            for input in 0...1 {
                let fine=SenseChoice.request(rangeMV:a.range(input),input:input,rising:input==0,steps:input==0 ? 1:-3,
                                            settings:choice.held,hysteresis:.narrow,preset:a)!
                let prompt=prefix+fine.arguments+positionB.listenerArguments
                let checked=try SD200JointInputRequest(prompt,target:target)
                precondition(checked.choice==fine && checked.listener==positionB)
                let signed=SD200Plan(target:target,action:.jointInput,sense:fine,position:positionB)
                let actual=try signed.arguments(before:before,folder:folder)
                precondition(Array(actual.dropFirst(4))==Array(prompt.dropFirst(3)))
                precondition(SenseChoice.decode(fine.arguments,preset:a,version:158)==nil)
                for origin in InputOrigin.allCases where origin != .standard {
                    let shifted=prompt+origin.suffix
                    rejected { _=try SD200JointInputRequest(shifted+origin.suffix,target:target) }
                    if target.version>=165 {
                        let read=try SD200JointInputRequest(shifted,target:target)
                        precondition(read.choice==fine && read.listener==positionB && read.origin==origin)
                        let job=SD200Plan(target:target,action:.jointInput,sense:fine,position:positionB,inputOrigin:origin)
                        let sent=try job.arguments(before:before,folder:folder)
                        precondition(sent==actual+origin.suffix)
                        rejected { _=try SD200JointInputRequest(prompt+origin.suffix+["4r"],target:target) }
                        rejected { _=try SD200JointInputRequest(prefix+fine.arguments+origin.suffix+positionB.listenerArguments,target:target) }
                    } else {
                        rejected { _=try SD200JointInputRequest(shifted,target:target) }
                    }
                }
            }
        }
        let request=try SD200JointInputRequest(cmd,target:target)
        precondition(request.choice==choice && request.listener == .zero)
        for arg in ["h1","h5","h10"] {
            let selected=try SD200JointInputRequest(cmd+[arg]+positionB.listenerArguments,target:target)
            precondition(selected.choice.hysteresis.argument==arg && selected.listener==positionB)
            let shared=SD200Plan(target:target,action:.jointInput,sense:selected.choice,position:positionB)
            let actual=try shared.arguments(before:before,folder:folder)
            precondition(actual==legacy+[arg]+positionB.listenerArguments)
            rejected { _=try SD200JointInputRequest(cmd+positionB.listenerArguments+[arg],target:target) }
        }
        let both=try SD200JointInputRequest(cmd+positionB.listenerArguments,target:target)
        precondition(both.choice==choice && both.listener==positionB)
        for invalid in [["B"],["B","1"],["B","0","0"],["B","0","5"],["B","ac0"],["B","2","3","B"],
                        ["A","1","2"],["B","2","3","50r1","ac1"],["B","1","1","ac1","ac0"]] {
            rejected { _=try SD200JointInputRequest(cmd+invalid,target:target) }
        }
        rejected { _=try SD200JointInputRequest(args,target:target) }
        rejected { _=try SD200JointInputRequest(["desk-joint-input-disconnected","0xb","0xa"]+choice.arguments,target:target) }
        rejected { _=try SD200JointInputRequest(cmd+[folder.path],target:target) }
        rejected { _=try SD200JointInputRequest(prefix+["0","rising","0","50r1","ac0"],target:target) }
        #endif
        for count in 0...2 {
            let states=(0...1).map { i -> [String:Int] in
                let preset=TomicFrontPreset(snapshot:original[i])!
                let fields=PairedAnalogTrial.inputFields(i,phase:4,pages:count==2 ? 106:0,
                    transfers:count==2 ? 1378+i:0,preset:i==1 ? keyB:preset.field,choice:choice,count:count,polls:i==0 ? 68:99,origin:.standard)
                return original[i].merging(fields) { _,new in new }
            }
            for origin in InputOrigin.allCases where origin == .standard || target.version>=165 {
                for hold in InputHoldoff.allCases where hold.sharedAvailable(target.version) {
                    let expected=SD200Plan(target:target,action:.jointInput,sense:choice,
                                           position:positionB,inputOrigin:origin,inputHoldoff:hold)
                    var proof=states
                    for i in 0...1 {
                        let polls=i==0 ? 68:99
                        let reads=count==2 ? 1378+i:0
                        let observed=try expected.jointInputState(i,count:count,polls:polls,transfers:reads)
                        if origin != .standard {proof[i]["JointPretrigger"]=origin.before}
                        if hold != .off {proof[i]["JointHoldoffTicks"]=hold.ticks}
                        precondition(observed==proof[i])
                        rejected { _=try expected.jointInputState(i,count:count,polls:0,transfers:reads) }
                        rejected { _=try expected.jointInputState(i,count:count,polls:polls,transfers:count==2 ? 0:1) }
                    }
                    for delay in InputHoldoff.allCases {
                        let valid=PairedAnalogTrial.finishedInput(proof,expected:choice,records:count,
                                                                 listener:positionB,origin:origin,holdoff:delay)
                        precondition(valid == (hold==delay))
                    }
                    let detected=try SD200Target(status(proof[0],proof[1]))
                    precondition(detected.actions(seconds:4).isEmpty)
                    for selected in InputOrigin.allCases {
                        let accepted=PairedAnalogTrial.finishedInput(proof,expected:choice,records:count,
                                                                     listener:positionB,origin:selected,holdoff:hold)
                        precondition(accepted == (selected==origin))
                    }
                    for i in 0...1 {
                        var changed=proof
                        changed[i]["JointHoldoffTicks"]=hold.ticks+1
                        precondition(!PairedAnalogTrial.finishedInput(changed,expected:choice,records:count))
                        changed=proof
                        changed[i]["JointPretrigger"]=origin.before+1
                        precondition(!PairedAnalogTrial.finishedInput(changed,expected:choice,records:count,
                                                                      listener:positionB,origin:origin))
                    }
                }
            }
            let ready=status(states[0],states[1])
            let finished=try SD200Target(ready)
            precondition(finished.actions(seconds:4).isEmpty && finished.sharedRecordCount==2)
            precondition(!PairedAnalogTrial.committed(states) && PairedAnalogTrial.finishedInput(states,expected:choice,records:count))
            precondition(PairedAnalogTrial.finishedInput(states,expected:choice,records:count,listener:positionB))
            precondition(!PairedAnalogTrial.finishedInput(states,expected:choice,records:count,listener:.zero))
            for damaged in [keyB|(1<<31),keyB^(1<<16),keyB^(1<<26),right.field] {
                var bad=states
                bad[1]["JointPreset"]=damaged
                precondition(!PairedAnalogTrial.finishedInput(bad,expected:choice,records:count,listener:positionB))
            }
            rejected { _=try plan.arguments(before:ready,folder:folder) }
            #if PXIE_NATIVE_DESK
            rejected { _=try SD200JointInputRequest(cmd,target:finished) }
            #endif
            if a.rangeMV==1000 {
                for slot in 0...1 {
                    for key in states[slot].keys where key.hasPrefix("Joint") {
                        var bad=states
                        bad[slot][key]=Int.max
                        rejected { _=try SD200Target(status(bad[0],bad[1])) }
                        bad[slot].removeValue(forKey:key)
                        rejected { _=try SD200Target(status(bad[0],bad[1])) }
                    }
                    var mixed=states
                    mixed[slot]["JointInputCount"]=(count+1)%3
                    rejected { _=try SD200Target(status(mixed[0],mixed[1])) }
                }
            }
        }
    }

    private static func jointCSV(_ frame:ScopeFrame,simulated:Bool) throws {
        let short=try frame.slice(0..<73)
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        defer {try? FileManager.default.removeItem(at:url)}
        try short.csv().write(to:url,options:.withoutOverwriting)
        let expected=simulated ? "_mV-est-ab-sim":"_mV-est-ab"
        let names=short.channels.map {$0+expected}
        let prefix=short.nominalClock ? "nominal_time_s":"sample"
        let actual=try ScopeFrame.csvHeader(url)
        precondition(actual==([prefix]+names).joined(separator:","))
        let copy=try ScopeFrame.load(url)
        precondition(copy.unit==ScopeFrame.estimatedMV && copy.channels==short.channels && copy.values==short.values)
        precondition(copy.nominalClock==short.nominalClock && copy.metadata.details["perCardScale"]=="true")
        precondition(copy.metadata.details["relativeDelayVerified"]=="false" && copy.metadata.details["calibrated"]=="false")
        precondition(copy.metadata.details["voltageVerified"]=="false" && (copy.metadata.details["simulated"]=="true")==simulated)
        rejected {_=try ScopeFrame.load(url,raw:true)}
        for wrong in ["L0_mV-est-ab","AL0_mV-est","AL0_mV-est-ab,BL0_mV-est-ab-sim",
                      "APair01_mV-est-ab,BL0_mV-est-ab","AL0_mV-est-ab,AL0_mV-est-ab"] {
            let header="sample,"+wrong
            let row=header.split(separator:",").map{_ in "1"}.joined(separator:",")
            try Data((header+"\n"+row+"\n").utf8).write(to:url)
            rejected { _=try ScopeFrame.load(url) }
        }
    }

    static func csvCheck(_ frame:ScopeFrame) throws {
        let short=try frame.slice(0..<min(73,frame.count))
        let name=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        try short.csv().write(to:name,options:.withoutOverwriting)
        defer { try? FileManager.default.removeItem(at:name) }
        let header=try ScopeFrame.csvHeader(name)
        let prefix=frame.nominalClock ? "nominal_time_s":"sample"
        let simulated=short.metadata.details["simulated"]=="true"
        let suffix=simulated ? "_signed10-sim":"_signed10"
        precondition(header==([prefix]+short.channels.map { $0+suffix }).joined(separator:","))
        let reread=try ScopeFrame.load(name)
        precondition((reread.metadata.details["simulated"]=="true")==simulated)
        precondition(reread.channels==short.channels && reread.values==short.values)
        precondition(reread.nominalClock==short.nominalClock && reread.startS==short.startS)
        if let dt=short.intervalS {
            precondition(reread.metadata.details["timebaseVerified"]=="false")
            precondition(abs(reread.intervalS! / dt - 1)<1e-7)
        } else { precondition(reread.intervalS==nil && reread.first==short.first) }
        if short.channels==ScopeFrame.pairNames {
            precondition(reread.metadata.details["orderVerified"]=="false")
        }
    }

    static func estimatedCheck(_ item:SD200Recording) throws {
        if case .joint(let pair,_)=item,let levels=pair.pairedLevels {
            let page=try item.frame(page:1,estimateMV:true)
            precondition(levels.count==2 && item.hasScale && page.channels==ScopeFrame.jointLanes)
            precondition(page.metadata.details["perCardScale"]=="true" && page.metadata.details["relativeDelayVerified"]=="false")
            return
        }
        guard let model=item.fixedLevels else {
            rejected { _=try item.frame(page:1,estimateMV:true) }
            return
        }
        let simulated=model.origin=="fixture" || model.simulated==true
        let axes=["sample","nominal_time_s"]
        let suffix=simulated ? "_mV-est-sim":"_mV-est"
        let name=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        defer { try? FileManager.default.removeItem(at:name) }
        let codes=(0..<4).map { _ in (-512...511).map(Int16.init) }
        let digest=model.slots[0].dataSHA256
        let span=try model.estimatedPage(codes,slot:0,digest:digest)
        for j in 0..<4 {
            let s=model.scales[j/2]
            for i in 0...1023 {
                precondition(span[j][i]==Double(i-512)*s.mvPerCode+s.zeroMV)
            }
        }
        rejected { _=try model.estimatedPage(codes,slot:model.slots.count,digest:digest) }
        rejected { _=try model.estimatedPage(codes,slot:0,digest:digest+"0") }
        rejected { _=try model.estimatedPage(Array(codes.prefix(3)),slot:0,digest:digest) }
        for i in 0..<4 {
            var wrong=codes
            wrong[i][20] = i%2==0 ? 512 : -513
            rejected { _=try model.estimatedPage(wrong,slot:0,digest:digest) }
            wrong[i].removeFirst()
            rejected { _=try model.estimatedPage(wrong,slot:0,digest:digest) }
        }
        for (i,key) in item.sections.enumerated() {
            let selected=try item.selecting(key)
            let slot=model.slots[i]
            for n in [1,selected.focus,selected.pages] {
                let raw=try selected.frame(page:n)
                precondition(raw.unit=="code" && raw.metadata.details["encoding"]=="signed10")
                for pairs in [false,true] {
                    let timed=n==selected.focus
                    let f=try selected.frame(page:n,previewPairs:pairs,nominalClock:timed,estimateMV:true)
                    let d=f.metadata.details
                    precondition(f.first==raw.first*(pairs ? 2:1) && f.count==raw.count*(pairs ? 2:1))
                    precondition(f.unit=="mV-est" && f.nominalClock==timed && d["encoding"]==nil)
                    precondition(d["simulated"]==String(simulated) && d["levelEstimate"]=="fixedOffsetTable")
                    precondition(d["sourceEncoding"]=="signed10" && d["sha256"]==slot.dataSHA256)
                    if let c=model.comparator {
                        guard let band=selected.hardwareGuide(in:f)?.band,
                              let code=selected.hardwareGuide(in:raw)?.band else {throw SD200Recording.invalid}
                        let scale=model.scales[c.input]
                        let names=pairs ? [ScopeFrame.pairNames[c.input]]:
                            [ScopeFrame.laneNames[c.input*2],ScopeFrame.laneNames[c.input*2+1]]
                        precondition(band.channels==names && band.active==c.activeMV && band.rearm==c.rearmMV)
                        precondition(code.channels.count==2 && band.unit==f.unit && code.unit==raw.unit)
                        precondition(abs(code.active*scale.mvPerCode+scale.zeroMV-c.activeMV)<1e-8)
                        precondition(abs(code.rearm*scale.mvPerCode+scale.zeroMV-c.rearmMV)<1e-8)
                    } else {
                        precondition(selected.hardwareGuide(in:f)==nil && selected.hardwareGuide(in:raw)==nil)
                    }
                    precondition(d["tableSHA256"]==model.tableSHA256 && d["voltageVerified"]=="false")
                    precondition(d["physicalChannelsVerified"]=="false" && d["calibrated"]=="false")
                    precondition(d["timebaseVerified"]=="false" && d["digestScope"]==(model.origin=="fixture" ? "simulatedCodes":"rawDMA"))
                    for j in 0..<4 {
                        let adc=raw.values[ScopeFrame.laneNames[j]]!
                        let converted=f.values[pairs ? ScopeFrame.pairNames[j/2]:ScopeFrame.laneNames[j]]!
                        let scale=model.scales[j/2]
                        for k in adc.indices {
                            let expected=adc[k]*scale.mvPerCode+scale.zeroMV
                            precondition(converted[pairs ? 2*k+j%2:k]==expected)
                        }
                    }
                    let part=try f.slice(7..<80)
                    try part.csv().write(to:name)
                    let header=try ScopeFrame.csvHeader(name)
                    precondition(header==([axes[timed ? 1:0]]+part.channels.map{$0+suffix}).joined(separator:","))
                    let copy=try ScopeFrame.load(name)
                    precondition(copy.unit==f.unit && copy.values==part.values && copy.nominalClock==timed)
                    precondition(copy.metadata.details["levelEstimate"]=="importedEstimate")
                    precondition(copy.metadata.details["voltageVerified"]=="false" && copy.metadata.details["tableSHA256"]==nil)
                    precondition((copy.metadata.details["simulated"]=="true")==simulated)
                    rejected { _=try ScopeFrame.load(name,raw:true) }
                }
                let restored=try selected.frame(page:n)
                precondition(restored.values==raw.values && restored.metadata==raw.metadata)
            }
        }
        for header in ["sample,AL0_mV-est","sample,Pair23_mV-est,L1_mV-est","sample,L0_mV-est,L1_signed10",
                       "sample,L0_mV-est,L2_mV-est-sim","time_s,L0_mV-est","sample,DMA_mV-est","sample,A0_mV-est"] {
            let row=header.split(separator:",").map{_ in "1"}.joined(separator:",")
            try Data((header+"\n"+row+"\n").utf8).write(to:name)
            rejected { _=try ScopeFrame.load(name) }
        }
        print("Estimated mV",4096,"codes",model.slots.count,"slots, both layouts",6*model.slots.count,"page exports, raw replay and unit checks passed")
    }

    static func nominalCheck(_ item:SD200Recording,_ n:Int,_ raw:ScopeFrame) throws {
        try csvCheck(raw)
        guard item.supportsNominalClock else {
            rejected { _=try item.frame(page:n,nominalClock:true) }
            return
        }
        let paired=raw.channels==ScopeFrame.pairNames
        let frame=try item.frame(page:n,previewPairs:paired,nominalClock:true)
        let d=Double(raw.metadata.details["divisor"]!)!
        let dt=d/(paired ? 2.5e9:1.25e9)
        precondition(frame.values==raw.values && frame.first==raw.first && frame.nominalClock)
        precondition(frame.metadata.details["cursorFitApplied"]=="false")
        precondition(frame.metadata.details["timebaseVerified"]=="false" && frame.intervalS==dt)
        if let file=item.streamFile {
            precondition(frame.startS==Double(frame.first)*dt)
            precondition(file.levels.card==file.report.card && file.levels.frameSHA256==file.report.sha256 &&
                         file.levels.groups==file.report.groups && file.levels.divisor==file.report.divisor &&
                         file.levels.lanes.count==4 && !file.levels.physicalChannelsVerified &&
                         !file.levels.timebaseVerified && !file.levels.voltageVerified)
            precondition(file.clock.frameSHA256==file.report.sha256 && file.clock.latches==file.report.frames)
            if file.report.circular {
                let rolled=(1...5).filter { n in
                    n*268435456/30720+3*(n-1)+4<=file.report.frames
                }.count
                precondition(frame.metadata.details["logicalWindows"]==String(file.report.logicalWindows))
                precondition(frame.metadata.details["slotRollovers"]==String(rolled))
                precondition(frame.metadata.details["duplicateReads"]==String(2*rolled))
            }
            if file.report.frames>2 {
                precondition(file.clock.fit != nil && !file.clock.timebaseVerified)
            }
        } else {
            let reference=Int(frame.metadata.details["referenceIndex"]!)!
            precondition(frame.startS==(-Double(reference))*dt)
        }
        try csvCheck(frame)
        rejected { _=try item.frame(page:n,tdcOrigin:true) }
        guard let stamp=item.analogReading else {
            precondition(!item.supportsTDCOrigin && frame.metadata.details["tdcCard"]==nil)
            precondition(item.hardwareGuide(in:raw)==nil && item.hardwareGuide(in:frame)==nil)
            rejected {_=try item.frame(page:n,nominalClock:true,tdcOrigin:true)}
            return
        }
        let metadata=frame.metadata.details
        let point=stamp.point
        guard let guide=item.hardwareGuide(in:frame) else {throw SD200Recording.invalid}
        let x=Double(Int(metadata["referenceIndex"]!)!)+Double((paired ? 2:1)*point.groupNumerator)/Double(point.groupDenominator)
        precondition(guide==item.hardwareGuide(in:raw) && abs(guide.edge-x)<1e-8)
        precondition(guide.input==metadata["triggerInput"] && guide.rising==(metadata["analogEdge"]=="rising"))
        precondition((guide.fraction(in:0..<frame.count) != nil)==(n==item.focus))
        precondition(guide.fraction(in:0..<1)==nil && guide.fraction(in:5..<5)==nil)
        if n==item.focus {
            let small=try frame.slice(0..<16)
            for field in ["sha256","triggerInput","analogEdge","tdcCard","tdcGroupNumerator","tdcGroupDenominator","referenceIndex"] {
                var bad=metadata
                bad[field]="wrong"
                var wrong=frame.metadata
                wrong.details=bad
                let changed=try ScopeFrame(channels:small.channels,values:small.values,unit:small.unit,
                    startS:small.startS,intervalS:small.intervalS,source:small.source,first:small.first,metadata:wrong)
                precondition(item.hardwareGuide(in:changed)==nil)
            }
        }
        if point.divisor==1 {
            guard let estimate=stamp.pairEstimate else {throw AnalogCapture.invalid}
            let sub=point.groupNumerator*2/point.groupDenominator
            let expected=item.pretriggerGroups*2+sub
            let preview=metadata["layout"]=="candidate01_23"
            precondition(metadata["tdcSampleInRecord"]==String(expected))
            precondition(metadata["tdcSampleFromStart"]==String(point.referenceGroup*2+sub))
            precondition(metadata["tdcSampleOrderVerified"]=="false" && estimate.withinGroup==sub)
            precondition(metadata["tdcSampleIndex"]==(preview ? String(expected-frame.first):nil))
            let zoom=item.edgeFocus(in:frame,page:n)
            if n==item.focus {
                guard let zoom else {throw SD200Recording.invalid}
                precondition(zoom.a+frame.first==(preview ? expected:item.pretriggerGroups))
                precondition(zoom.b==zoom.a+1 && zoom.visible.contains(zoom.a) && zoom.visible.contains(zoom.b))
                precondition(zoom.visible.count==(preview ? 256:128))
                precondition(item.edgeFocus(in:frame,page:0)==nil)
            } else {
                precondition(zoom==nil && item.edgeFocus(in:frame,page:item.focus)==nil)
            }
        } else {
            precondition(stamp.pairEstimate==nil && metadata["tdcSampleInRecord"]==nil)
            precondition(item.edgeFocus(in:frame,page:n)==nil)
        }
        precondition(metadata["tdcGroupNumerator"]==String(point.groupNumerator) &&
                     metadata["tdcGroupDenominator"]==String(point.groupDenominator))
        precondition((metadata["tdcIntervalNumerator"]==nil)==(stamp.slot==1))
        precondition(metadata["tdcDelayCorrected"]=="false" && metadata["timeOrigin"]=="referenceGroup")
        if case .joint=item {
            precondition(metadata["tdcCard"]=="A" && !item.supportsTDCOrigin)
            rejected {_=try item.frame(page:n,nominalClock:true,tdcOrigin:true)}
            return
        }
        precondition(item.supportsTDCOrigin)
        let refined=try item.frame(page:n,previewPairs:paired,nominalClock:true,tdcOrigin:true)
        precondition(refined.values==raw.values && refined.first==raw.first && refined.intervalS==dt)
        precondition(refined.metadata.details["timeOrigin"]=="analogTDC")
        precondition(item.hardwareGuide(in:refined)==guide)
        let residual=(frame.startS!-refined.startS!)*1e12
        precondition(abs(residual-stamp.nominalOffsetPS)<1e-5)
        if let zoom=item.edgeFocus(in:refined,page:n) {
            let cursor=(refined.startS!+Double(zoom.a)*dt)*1e12
            let want=paired ? stamp.pairEstimate!.nominalResidualPS:stamp.nominalOffsetPS
            precondition(abs(cursor+want)<1e-5 && cursor+dt*1e12>0)
        }
        try csvCheck(refined)
    }

    static func csvNegativeChecks() throws {
        let name=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        defer { try? FileManager.default.removeItem(at:name) }
        for header in ["sample,Pair01_signed10", "nominal_time_s,L0_signed10"] {
            try Data((header+"\n0,-512\n1,511\n").utf8).write(to:name)
            let read=try ScopeFrame.load(name)
            precondition(read.values[read.channels[0]]==[-512,511])
        }
        for header in ["nominal_time_s,DMA_signed10","nominal_time_s,Pair01_code",
                       "time_s,Pair23_signed10","sample,Pair02_signed10",
                       "nominal_time_s,L1_code","nominal_time_s,L2_signed10,Pair01_signed10"] {
            let values=header.filter { $0=="," }.map { _ in ",1" }.joined()
            try Data((header+"\n0"+values+"\n1"+values+"\n").utf8).write(to:name)
            rejected { _=try ScopeFrame.load(name) }
        }
        for value in ["512","-513","0.5"] {
            try Data(("sample,Pair23_signed10\n0,"+value+"\n").utf8).write(to:name)
            rejected { _=try ScopeFrame.load(name) }
        }
    }

    static func checkPairs(_ recording: SD200Recording, _ n: Int, _ raw: ScopeFrame) throws {
        precondition(recording.supportsPairs && raw.channels==ScopeFrame.laneNames)
        let pairs=try recording.frame(page:n,previewPairs:true)
        let info=pairs.metadata.details
        precondition(pairs.channels==["Pair01","Pair23"] && pairs.unit=="code")
        precondition(pairs.startS==nil && pairs.intervalS==nil && pairs.count==2*raw.count)
        precondition(pairs.first==raw.first*2 && pairs.metadata.totalSamples==2*raw.metadata.totalSamples)
        precondition(pairs.metadata.record==raw.metadata.record && pairs.metadata.records==raw.metadata.records)
        for key in ["sha256","referenceGroup","firstBoardGroup","registryID","tableSHA256","divisor","referenceTicks"] {
            precondition(info[key]==raw.metadata.details[key])
        }
        precondition(info["layout"]=="candidate01_23" && info["orderVerified"]=="false")
        precondition(info["physicalChannelsVerified"]=="false" && info["calibrated"]=="false" &&
                     info["timebaseVerified"]=="false" &&
                     info["digestScope"]==(raw.metadata.format==PassiveFile.marker ? "simulatedCodes":"rawDMA"))
        precondition(Int(info["referenceIndex"]!)!+pairs.first==recording.pretriggerGroups*2)
        // Recover every column including the final partial page. This catches
        // silent phase correction, dropped words, reversal and duplication.
        for (column,label) in raw.channels.enumerated() {
            let a=raw.values[label]!, b=pairs.values[pairs.channels[column/2]]!
            for j in a.indices { precondition(a[j]==b[j*2+column%2]) }
        }
        if n==recording.focus || n==recording.pages { try nominalCheck(recording,n,pairs) }
    }

    static func checkStep(_ info:[String:String],_ model:TomicStepScale,_ delta:Double) {
        precondition(info["calibrated"]=="false" && info["unit"]=="signed10")
        precondition(info["tableSHA256"]==model.tableSHA256)
        precondition(info["offsetStepMVPerCode"].flatMap(Double.init)==model.mvPerCode)
        precondition(info["offsetStepPredictedMV"].flatMap(Double.init)==model.predictedMV)
        precondition(info["offsetStepEquivalentMV"].flatMap(Double.init)==model.equivalentMV(deltaCodes:delta))
        precondition(info["offsetStepResidualCodes"].flatMap(Double.init)==delta-model.predictedCodes)
        precondition(info["comparatorLowDAC"].flatMap(Int.init)==model.lowDAC)
        precondition(info["comparatorHighDAC"].flatMap(Int.init)==model.highDAC)
        precondition(info["comparatorLowMV"].flatMap(Double.init)==model.lowMV)
        precondition(info["comparatorHighMV"].flatMap(Double.init)==model.highMV)
        precondition(model.lowMV<model.highMV && model.mvPerCode>0 && model.predictedMV*delta>0)
        for invalid in [Double.nan,Double.infinity,-Double.infinity,1024,-1024] {
            precondition(model.equivalentMV(deltaCodes:invalid)==nil)
        }
    }

    static func checkDelay(_ details:[String:String],_ table:CalibrationReport,_ divisor:Int) {
        // Decode the exact source cell independently of the editor or C bridge.
        let bytes=table.numeric!
        let start=8048 + (details["triggerInput"]?.hasSuffix("1")==true ? 8:0) +
                  (details["analogEdge"]=="rising" ? 4:0)
        let bits=bytes[start..<start+4].reversed().reduce(UInt32(0)) { ($0<<8) | UInt32($1) }
        let seconds=Double(Float(bitPattern:bits))
        precondition(details["delayApplied"]=="false")
        if !(abs(seconds)*2.5e9 <= Double(Int32.max)) {
            precondition(details["tableDelaySeconds"]==nil && details["nominalDelaySamples"]==nil &&
                         details["nominalDelayClocks"]==nil)
            return
        }
        let sign=seconds<0 ? -1:1
        precondition(details["tableDelaySeconds"]==String(seconds))
        precondition(details["nominalDelayClocks"]==String(sign*Int(ceil(abs(seconds)*312500000))))
        precondition(details["nominalDelaySamples"]==String(sign*Int(floor(abs(seconds)/(Double(divisor)/2.5e9)+0.5))))
    }

    #if PXIE_NATIVE_DESK
    static func nativeTests() throws {
        // Parsing a request is independent of opening any transport.
        let ids=["0xa","0xb"]
        let session=UUID()
        let operation="desk-acquire-disconnected"
        let duo=[operation,"duo"]+ids
        let dual=try SD200DeskAcquisition(duo,expected:ids)
        precondition(dual.action == .duo && dual.card=="AB" && dual.round==nil &&
                     dual.trigger==nil && dual.previous==nil)
        for wrong in [duo+["0","rising","0"],duo+[session.uuidString],
                      [operation,"duo-2"]+ids,[operation,"duo",ids[1],ids[0]]] {
            rejected { _=try SD200DeskAcquisition(wrong,expected:ids) }
        }
        let activePair=try SD200DeskAcquisition([operation,"duo-front"]+ids,expected:ids)
        precondition(activePair.action == .duo && activePair.card=="AB" && activePair.previous==nil)
        for malformed in [[operation,"duo-front",ids[1],ids[0]],[operation,"duo-front"]+ids+["8"]] {
            rejected { _=try SD200DeskAcquisition(malformed,expected:ids) }
        }
        let pairOnly=[operation,"duo-front"]+ids
        let left=TomicPosition(-2,1,acMask:1,loadMask:1)!,right=TomicPosition(3,-4,acMask:2,loadMask:2)!
        for x in [TomicPosition.zero,left,right] {
            for y in [TomicPosition.zero,left,right] {
                let paths=DuoPositions(x,y)
                let request=try SD200DeskAcquisition(pairOnly+paths.arguments,expected:ids)
                precondition(request.duoPaths==paths && request.action == .duo && request.trigger==nil)
                if paths != .zero {
                    rejected { _=try SD200DeskAcquisition(duo+paths.arguments,expected:ids) }
                }
            }
        }
        let picked=["A","-2","1","ac0","50r0","B","3","-4","ac1","50r1"]
        precondition(DuoPositions(left,right).arguments==picked)
        precondition(dual.duoSeconds==8 && activePair.duoSeconds==8 && !dual.duoStart && !activePair.duoStart)
        let started=try SD200DeskAcquisition(duo+["20s-pxi0"],expected:ids)
        let held=try SD200DeskAcquisition(pairOnly+["20s-pxi0"]+picked,expected:ids)
        precondition(started.duoSeconds==20 && started.duoStart && held.duoStart &&
                     held.duoSeconds==20 && held.duoPaths==DuoPositions(left,right))
        for d in [150,900] {
            let word="\(d)s-pxi0"
            let front=try SD200DeskAcquisition(pairOnly+[word]+picked,expected:ids)
            let plain=try SD200DeskAcquisition(duo+[word],expected:ids)
            precondition(front.duoSeconds==d && front.duoPaths==DuoPositions(left,right) && front.duoStart)
            precondition(plain.duoSeconds==d && plain.duoStart && plain.trigger==nil)
            rejected {_=try SD200DeskAcquisition(duo+[word+"-edge","0","rising","0"],expected:ids)}
            rejected {_=try SD200DeskAcquisition(pairOnly+["0"+word],expected:ids)}
            rejected {_=try SD200DeskAcquisition(pairOnly+[word,"20s"],expected:ids)}
        }
        for tokens in [["180s-pxi0"],["45s-pxi0"],["20s-pxi1"],["8s-pxi0"],["20s-pxi0","20s"],["20s","20s-pxi0"],
                       ["20s-pxi0","20s-pxi0"],["20s-PXI0"],["20s-pxi0","B"]] {
            rejected { _=try SD200DeskAcquisition(duo+tokens,expected:ids) }
            rejected { _=try SD200DeskAcquisition(pairOnly+tokens,expected:ids) }
        }
        rejected { _=try SD200DeskAcquisition(pairOnly+picked+["20s-pxi0"],expected:ids) }
        for t in RingReport.duoDurations where t != 8 {
            let tokens=[String(t)+"s"]
            let short=try SD200DeskAcquisition(duo+tokens,expected:ids)
            let both=try SD200DeskAcquisition(pairOnly+tokens+picked,expected:ids)
            precondition(short.duoSeconds==t && short.duoPaths == .zero)
            precondition(both.duoSeconds==t && both.duoPaths==DuoPositions(left,right))
            rejected { _=try SD200DeskAcquisition(duo+tokens+picked,expected:ids) }
            rejected { _=try SD200DeskAcquisition(pairOnly+picked+tokens,expected:ids) }
            rejected { _=try SD200DeskAcquisition(pairOnly+tokens+tokens,expected:ids) }
        }
        for token in ["08s","8s","16"," 40s","60S","04s","12s","030s","10S","1200s","+300s","0300s"] {
            rejected { _=try SD200DeskAcquisition(duo+[token],expected:ids) }
            rejected { _=try SD200DeskAcquisition(pairOnly+[token]+picked,expected:ids) }
        }
        for malformed in [["A"],["B"],["A","0","0"],["A","B","-1","2"],["B","-4","4","B","0","0","ac1"],
                          ["A","3","4","A","1","1"],["B","1","0","A","1","0"],["C","-1","2"],
                          ["1","0"],["A","+1","2"],["A","5","4"],["B","0","0","50r01","ac0"],
                          ["B","0","0","50r0","50r0"],picked+["0"]] {
            rejected { _=try SD200DeskAcquisition(pairOnly+malformed,expected:ids) }
        }
        let sequence=[operation,"joint-series"]+ids
        for n in 1...4 {
            for key in 1...68 {
                let choice=FullTriggerChoice(key:key)!
                let command=sequence+[String(n)]+choice.arguments
                let group=try SD200DeskAcquisition(command,expected:ids)
                precondition(group.trigger==choice && group.jointBurst && group.jointPass==n &&
                             group.action == .joint && group.stepDepth == .four && group.round==nil)
                rejected { _=try SD200DeskAcquisition(command+["8r"],expected:ids) }
            }
        }
        for wrong in ["0","5","-1","01","2r","4r","+1",""] {
            rejected { _=try SD200DeskAcquisition(sequence+[wrong,"0","rising","0"],expected:ids) }
        }
        let four=[operation,"joint-burst"]+ids
        let burst=try SD200DeskAcquisition(four,expected:ids)
        precondition(burst.jointBurst && burst.trigger == .standard("A") && burst.card=="AB" &&
                     burst.action == .joint && burst.round==nil && burst.previous==nil)
        for key in 1...68 {
            let choice=FullTriggerChoice(key:key)!
            let request=try SD200DeskAcquisition(four+choice.arguments,expected:ids)
            precondition(request.trigger==choice && request.jointBurst && request.action == .joint && request.stepDepth == .four)
            for d in [InputDepth.four,.eight,.sixteen] {
                let args=four+choice.arguments+[String(d.rawValue)+"r"]
                let train=try SD200DeskAcquisition(args,expected:ids)
                precondition(train.trigger==choice && train.action == .joint && train.stepDepth==d && train.jointBurst)
                rejected { _=try PairedAnalogTrial.stepArguments(Array(args.dropFirst(4)),version:263) }
            }
            for bad in ["", "1r", "2r", "6r", "08r", "16", "16R", "17r"] {
                rejected { _=try SD200DeskAcquisition(four+choice.arguments+[bad],expected:ids) }
            }
            precondition(choice.sharedStepToken(sender:true)==(key==33 ? 2:(UInt64(key)<<8)|2))
            precondition(choice.sharedStepToken(sender:false)==3 && choice.sharedSteps(version:255)==(key==33))
        }
        for wrong in [four+["0","rising","00"],four+["0","rising","45"],four+["1","falling","-41"],
                      four+["2","rising","0"],four+["1","rise","0"],four+["4r"],four+[session.uuidString],
                      [operation,"joint-burst",ids[1],ids[0]],[operation,"joint-burst-2"]+ids] {
            rejected { _=try SD200DeskAcquisition(wrong,expected:ids) }
        }
        let linked=[operation,"joint"]+ids
        let request=try SD200DeskAcquisition(linked,expected:ids)
        precondition(!request.jointBurst)
        precondition(request.action == .joint && request.card=="AB" && request.round==nil &&
                     request.trigger == .standard("A") && request.previous==nil)
        for key in 1...68 {
            let c=FullTriggerChoice(key:key)!
            let choice=try SD200DeskAcquisition(linked+c.arguments,expected:ids)
            precondition(choice.trigger==c && choice.round==nil && choice.action == .joint && choice.previous==nil)
        }
        for wrong in [linked+["0","rising","1"],linked+["0","falling","45"],linked+["1","rising","-0"],
                      linked+["2","rising","0"],linked+["0","rising","0","3"],linked+[session.uuidString],
                      [operation,"joint-2"]+ids,[operation,"joint",ids[1],ids[0]]] {
            rejected { _=try SD200DeskAcquisition(wrong,expected:ids) }
        }
        for kind in ["edge-a","edge-b","full-a","full-b"] {
            let args=[operation,kind]+ids+(kind=="full-b" ? [session.uuidString]:[])
            let request=try SD200DeskAcquisition(args,expected:ids)
            let name=String(kind.suffix(1)).uppercased()
            precondition(request.card==name)
            precondition(request.action==(kind.hasPrefix("edge") ? .edgeRecord(name):.fullEdge(name)))
            precondition(request.previous==(kind=="full-b" ? session:nil))
            let full=kind.hasPrefix("full")
            precondition(request.trigger == .standard(name))
            precondition(request.round==(full ? 1:nil))
            for suffix in ["-0","-1","-2","-3","-4","-5","-02","+2","--2"] {
                var selected=args
                selected[1]+=suffix
                if full && ["-2","-3","-4"].contains(suffix) {
                    let r=try SD200DeskAcquisition(selected,expected:ids)
                    precondition(r.round==Int(suffix.dropFirst()) && r.action==request.action)
                } else {
                    rejected { _=try SD200DeskAcquisition(selected,expected:ids) }
                }
            }
            for key in 1...68 {
                let choice=FullTriggerChoice(key:key)!
                let extended=args+choice.arguments
                let parsed=try SD200DeskAcquisition(extended,expected:ids)
                precondition(parsed.action==request.action && parsed.trigger==choice && parsed.previous==request.previous)
                precondition(!ScopeHost.accepts(extended) && !SD200Plan.acceptsCache(extended))
            }
            for bad in [["0","rising"],["1","falling","0","0"],["01","falling","0"],
                        ["1","rising","0.0"],["0","rising","-0"],["2","rising","15"],
                        ["0","rise","10"],["0","rising","45"],["0","falling","-32"]] {
                rejected { _=try SD200DeskAcquisition(args+bad,expected:ids) }
            }
            precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
            rejected { _=try SD200DeskAcquisition(args.reversed(),expected:ids) }
            rejected { _=try SD200DeskAcquisition(args,expected:ids.reversed()) }
            rejected { _=try SD200DeskAcquisition(args+["other"],expected:ids) }
        }
        for args in [[],[operation],[operation,"edge-A"]+ids,[operation,"dma-wave"]+ids,
                     [operation,"full-b"]+ids,[operation,"full-b"]+ids+["../escape"],
                     [operation,"full-b"]+ids+["00000000-0000-0000-0000-00000000000a"]] {
            rejected { _=try SD200DeskAcquisition(args,expected:ids) }
        }
        // No valid hardware commands or external process paths in this test.
        for bad in [[], ["activate"], ["status","missing"], ["single-b","A"], ["fifo","B","data"],
                    ["dma-wave","A","export.raw"], ["edge-record-a-once","0xa"]] {
            rejected { _=try SD200Native.read(bad) }
            rejected { _=try SD200Native.cached(bad) }
        }
        let stop=SD200Stop()
        let shared:StreamStop=stop
        precondition(!shared.requested)
        stop.request()
        precondition(shared.requested)
        try SD200Native.serialized {
            rejected { _=try SD200Native.serialized { 7 } }
        }
        rejected { try SD200Native.serialized { throw SD200Plan.changed } }
        let value=try SD200Native.serialized { 9 }
        precondition(value==9)
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:false)
        defer { try? FileManager.default.removeItem(at:temp) }
        let raw=try SD200Native.diagnostic([11],valid:true,in:temp)
        precondition(String(decoding:raw,as:UTF8.self)=="[11]")
        rejected { _=try SD200Native.diagnostic([22],valid:false,in:temp) }
        rejected { _=try SD200Native.diagnostic([33],valid:false,in:temp) }
        let saved=try Data(contentsOf:temp.appendingPathComponent("failed.json"))
        precondition(String(decoding:saved,as:UTF8.self)=="[22]")
        print("Native desktop: rejected commands, shared stop, exclusive operation and first fault preservation passed")
    }
    #endif

    static func history(_ paths:[String]) throws {
        let urls=paths.map { URL(fileURLWithPath:$0) }
        let batch=try SD200FastHistory.open(Array(urls.reversed()))
        let ids=batch.entries.map(\.id)
        precondition(ids.count==urls.count && ids.first?.isMultiple(of:2)==true)
        rejected { _=try SD200FastHistory.open(Array(urls.prefix(1))) }
        rejected { _=try SD200FastHistory.open([urls[0],urls[0]]) }
        rejected { _=try SD200FastHistory.open(Array(repeating:urls[0],count:10)) }
        rejected { _=try batch.selecting(-1,slot:0) }
        rejected { _=try batch.selecting(ids[0],slot:2) }
        if urls.count>=4 {
            rejected { _=try SD200FastHistory.open([urls[1],urls[2]]) }
            rejected { _=try SD200FastHistory.open([urls[0],urls[3]]) }
        }
        var live=SD200FastHistory()
        for (i,url) in urls.enumerated() {
            let file=try FullAnalogFile.open(url)
            guard case .fast(let selected,let slot)=try batch.selecting(ids[i],slot:1)
            else { preconditionFailure() }
            precondition(selected.sourceDigest==file.sourceDigest && slot==1 && selected.url==url)
            live=live.including(file).including(file)
            precondition(live.entries.count==i+1)
        }
        precondition(live.entries.map(\.digest)==batch.entries.map(\.digest))
        let manager=FileManager.default
        let dir=manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at:dir,withIntermediateDirectories:false)
        defer { try? manager.removeItem(at:dir) }
        let name=dir.appendingPathComponent("other.pxfast")
        try manager.copyItem(at:urls[0],to:name)
        let archive=try SD200FastHistory.open([name,urls[1]])
        try manager.removeItem(at:name)
        try manager.copyItem(at:urls[1],to:name)
        rejected { _=try archive.selecting(ids[0],slot:0) }
        print("Verified independent hardware recordings, same-session continuity, duplicate, gap and file replacement checks",ids)
    }

    static func checkpointTests() {
        // v103 had a second completion during the second return step.
        var probe=["ProbeVersion":103,"AnalogRangeMV":2000,"FastPhase":5,"FastFailure":3,
                   "FastControl":16,"FastReady":0,"FastTransfers":0,"FastEventBytes":0,
                   "FastRetained":0,"FastPCIRestored":1,"PCICommand":0,"FastFrontReturned":1,
                   "FastChoice":33,"FastInput":0,"FastRising":1,"FastControlPoints":7]
        for (i,t) in [1110,3682,36245,69350,71955,105007,138120].enumerated() {
            let fields=["US":t,"State":i==6 ? 10:5,"Status":0xc03,"Done":i<3 ? 0:i<6 ? 1:2,
                        "Position":[10656832,36371392,362020864,315944256,341985152,672526144,0][i]]
            for (name,value) in fields { probe["FastPoint"+String(i)+name]=value }
        }
        let t=SD200EdgeTimeline(failure:probe)
        precondition(t?.earlyReturn==2 && t?.points.map(\.completed)==[0,0,0,1,1,1,2])
        precondition(t?.points.map(\.biasMV)==[-250,-250,-250,250,250,125,-50])
        for key in probe.keys {
            var copy=probe
            copy.removeValue(forKey:key)
            precondition(SD200EdgeTimeline(failure:copy)==nil)
        }
        let bad=["ProbeVersion":101,"FastPoint5Done":2,"FastPoint4US":70000,
                 "FastPoint7Done":0,"FastPoint1Position":-1,"FastControlPoints":Int.max,
                 "FastPoint6Position":Int.min,"FastEventBytes":80,"FastTransfers":1,
                 "FastPCIRestored":0,"FastFrontReturned":0,"FastRetained":1,
                 "FastChoice":36,"PCICommand":4,"FastReady":1,"FastControl":0]
        for (key,value) in bad {
            var copy=probe
            copy[key]=value
            precondition(SD200EdgeTimeline(failure:copy)==nil)
        }
        probe["ProbeVersion"]=104
        precondition(SD200EdgeTimeline(failure:probe)?.points.map(\.biasMV)==[-250,-250,-250,250,250,100,-25])
        probe["ProbeVersion"]=105
        precondition(SD200EdgeTimeline(failure:probe)?.points.map(\.biasMV)==[-250,-250,-250,250,250,55,-50])
        probe["FastChoice"]=36
        probe["FastInput"]=1
        probe["FastRising"]=0
        probe["AnalogRangeMV"]=5000
        precondition(SD200EdgeTimeline(failure:probe)?.points.map(\.biasMV)==[625,625,625,-625,-625,-250,62.5])
    }

    private static func meanCSV(_ f:ScopeFrame,at url:URL) throws {
        let short=try f.slice(2..<7)
        try short.csv().write(to:url)
        let restored=try ScopeFrame.load(url)
        precondition(restored.channels==short.channels && restored.unit==f.unit && restored.values==short.values)
        precondition(restored.nominalClock==short.nominalClock)
        precondition(restored.metadata.details["layout"]=="streamMean02_13")
        for key in ["divisor","nominalGroupsPerSecond"] {
            precondition(restored.metadata.details[key]==f.metadata.details[key])
        }
        precondition(restored.metadata.details["calibrated"]=="false")
        precondition(restored.metadata.details["streamMeanGroups"]==f.metadata.details["streamMeanGroups"])
        if let dt=short.intervalS {
            precondition(abs(restored.intervalS!-dt)<1e-13 && restored.startS==short.startS)
        } else { precondition(restored.first==short.first) }
        rejected { _=try ScopeFrame.load(url,raw:true) }
        let only=try f.slice(0..<3,channels:[f.channels[1]])
        try only.csv().write(to:url)
        let subset=try ScopeFrame.load(url)
        precondition(subset.channels==only.channels && subset.values==only.values)
        try subset.csv().write(to:url)
        let reopened=try ScopeFrame.load(url)
        precondition(reopened.unit==f.unit && reopened.channels==only.channels)
    }

    private static func mapTests(_ item:SD200Recording) throws {
        guard let file=item.streamFile else {return}
        let overview=file.overview
        let pages=overview.pages
        precondition(overview.groups==file.report.groups && pages.count==file.pages)
        precondition(overview.frameSHA256==file.report.sha256 && overview.card==file.report.card)
        precondition(overview.columns==(file.report.hasPairedColumns ? [[0,2],[1,3]]:[[0],[1],[2],[3]]))
        precondition(overview.page(at:0)==1 && overview.page(at:1)==pages.count)
        for f in [-1,Double.nan,Double.infinity,1.001] {precondition(overview.page(at:f)==nil)}
        for i in pages.indices {
            let p=pages[i]
            precondition(p.number==i+1 && p.firstGroup==i*122880 && p.groups==min(122880,overview.groups-i*122880))
            for offset in [0,p.groups/2,p.groups-1] {
                let x=(Double(p.firstGroup+offset)+0.5)/Double(overview.groups)
                precondition(overview.page(at:x)==i+1)
            }
        }
        for (i,whereTo) in overview.channels.enumerated() {
            let bands=pages.map{$0.bands[i]}
            precondition(bands.firstIndex(where:{$0.low==bands[whereTo.lowestPage-1].low})==whereTo.lowestPage-1)
            precondition(bands.map(\.low).min()==bands[whereTo.lowestPage-1].low)
            precondition(bands.map(\.high).max()==bands[whereTo.highestPage-1].high)
            precondition(bands.map(\.span).max()==bands[whereTo.widestPage-1].span)
            precondition(whereTo.railPages==pages.filter{$0.bands[i].rails>0}.map(\.number))
            precondition(whereTo.nextRail(after:0)==whereTo.railPages.first)
        }
        let turns=overview.boundaryPages
        precondition(overview.nextBoundary(after:0)==turns.first && file.report.frames==file.report.logicalWindows/file.report.layout.units+3*turns.count)
        for page in Set([1,file.pages,1+file.pages/2]+turns) {
            let data=try file.page(page)
            let p=pages[page-1]
            precondition(p.firstGroup==data.firstGroup)
            for (i,indices) in overview.columns.enumerated() {
                let codes=indices.flatMap{data.columns[$0]}
                let b=p.bands[i]
                let sum=codes.reduce(Int64(0)){$0+Int64($1)}
                precondition(codes.count==p.groups*indices.count && b.low==Int(codes.min()!) && b.high==Int(codes.max()!))
                precondition(b.atLowRail==codes.filter{$0 == -512}.count && b.atHighRail==codes.filter{$0==511}.count)
                precondition(b.sum==sum && p.mean(i)==Double(sum)/Double(codes.count))
            }
        }
    }

    private static func recordArrayTests(_ sources:[String]) throws {
        let fm=FileManager.default
        let folder=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:folder)}
        for s in [[],[1],[0,2],[1,1,1],[1,1,1,2],[Int.max,2],[2,-1,2]] {
            rejected {_=try SD200ArrayIO.header(s)}
        }
        for n in [0,3,5,17,Int.max] {precondition(SD200RecordArrays.arrayBytes(n)==nil)}
        let test=folder.appendingPathComponent("refused.pxsegments")
        let fail=SD200Recording.invalid
        rejected {
            let _:Int=try SD200ArrayIO.publish(test,suffix:"pxsegments",error:fail) { stage in
                try SD200ArrayIO.write(stage.appendingPathComponent("A.npy")) { f in
                    try f.write(contentsOf:Data([3,2,1]))
                }
                throw fail
            }
        }
        let contents=try fm.contentsOfDirectory(atPath:folder.path)
        precondition(contents.isEmpty)
        for name in sources {
            try autoreleasepool {
                let input=URL(fileURLWithPath:name)
                let temp=folder.appendingPathComponent(input.lastPathComponent)
                try fm.copyItem(at:input,to:temp)
                defer {try? fm.removeItem(at:temp)}
                let initial=try SD200Recording.open(temp)
                guard let list=SD200TriggerList(initial),let origin=initial.provenance,
                      let last=list.sections.last else {throw fail}
                let item=try initial.selecting(last)
                let fixture=origin.encodedOrigin=="fixture"
                let target=folder.appendingPathComponent("records.pxsegments")
                rejected {_=try SD200RecordArrays.export(item,to:target,fixture:!fixture)}
                rejected {_=try SD200RecordArrays.export(item,to:test.appendingPathExtension("npy"),fixture:fixture)}
                try fm.createSymbolicLink(at:test,withDestinationURL:folder.appendingPathComponent("absent"))
                rejected {_=try SD200RecordArrays.export(item,to:test,fixture:fixture)}
                try fm.removeItem(at:test)
                let result=try SD200RecordArrays.export(item,to:target,fixture:fixture)
                defer {try? fm.removeItem(at:target)}
                let index=target.appendingPathComponent("index.json")
                let original=try Data(contentsOf:index)
                let value=try JSONSerialization.jsonObject(with:original) as! NSDictionary
                let expected=try JSONSerialization.jsonObject(with:JSONEncoder().encode(result)) as! NSDictionary
                precondition(value.isEqual(expected) && result.windows==SD200SavedWindows(item))
                precondition(result.cards.map(\.card)==origin.cards && result.provenance==origin)
                precondition(!result.phaseVerified && !result.sampleOrderVerified && !result.calibrated)
                let csv=try Data(contentsOf:target.appendingPathComponent("triggers.csv"))
                precondition(csv==Data(list.csv().utf8) && result.triggersSHA256==CalibrationReport.digest(csv))
                rejected {_=try SD200RecordArrays.export(item,to:target,fixture:fixture)}
                let reread=try Data(contentsOf:index)
                precondition(original==reread)
                var compared=0
                for (k,card) in result.cards.enumerated() {
                    let data=try Data(contentsOf:target.appendingPathComponent(card.file),options:.mappedIfSafe)
                    let shape=[list.sections.count,FullAnalogRecord.groups*2,2]
                    let prefix=try SD200ArrayIO.header(shape)
                    precondition(card.shape==shape && data.prefix(128)==prefix && card.fileBytes==data.count)
                    precondition(CalibrationReport.digest(data)==card.arraySHA256)
                    for (i,section) in list.sections.enumerated() {
                        let current=try item.selecting(section)
                        for page in Set([1,current.focus,current.pages]) {
                            try autoreleasepool {
                                let frame=try current.frame(page:page,previewPairs:true)
                                for j in 0...1 {
                                    let values=frame.values[frame.channels[2*k+j]]!
                                    data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
                                        for t in values.indices {
                                            let row=i*shape[1]+frame.first+t
                                            let w=bytes.loadUnaligned(fromByteOffset:128+4*row+2*j,as:Int16.self)
                                            precondition(Double(Int16(littleEndian:w))==values[t])
                                        }
                                    }
                                    compared+=values.count
                                }
                            }
                        }
                    }
                }
                let f=try FileHandle(forWritingTo:temp)
                let end=try f.seekToEnd()
                try f.truncate(atOffset:end-1)
                try f.close()
                rejected {_=try SD200RecordArrays.export(item,to:test,fixture:fixture)}
                precondition(!fm.fileExists(atPath:test.path) && compared>0)
                print("Full-rate NPY",input.lastPathComponent,origin.displayOrigin,list.sections.count,
                      "records per card,",compared,"ScopeDesk samples, collision, link and changed source checked")
            }
        }
        let remaining=try fm.contentsOfDirectory(atPath:folder.path)
        precondition(remaining.isEmpty)
    }

    private static func streamArrayTests(_ sources: [String]) throws {
        let fm = FileManager.default
        let temp = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:temp,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:temp)}
        rejected { _ = try SD200StreamArrays.header(groups:0) }
        rejected { _ = try SD200StreamArrays.header(groups:Int.max) }
        let header = try SD200StreamArrays.header(groups:1)
        precondition(header.count==128 && Array(header.prefix(10))==[147,78,85,77,80,89,1,0,118,0] && header.last==10)
        var cards = 0, compared = 0
        for (i,name) in sources.enumerated() {
            let input = URL(fileURLWithPath:name)
            let scratch = temp.appendingPathComponent("source\(i)")
            try fm.createDirectory(at:scratch,withIntermediateDirectories:false)
            let paired = input.pathExtension=="pxduo"
            for part in paired ? ["AB.pxduo","A.pxstream","B.pxstream","A-front.json","B-front.json"]:
                [input.lastPathComponent,"A-front.json","B-front.json"] {
                let path = input.deletingLastPathComponent().appendingPathComponent(part)
                if fm.fileExists(atPath:path.path) {try fm.copyItem(at:path,to:scratch.appendingPathComponent(part))}
            }
            let item = try SD200Recording.open(scratch.appendingPathComponent(input.lastPathComponent))
            let target = temp.appendingPathComponent("test\(i).pxadc")
            precondition(item.supportsStreamArrays && item.streamFile?.report.origin=="fixture")
            rejected { _ = try SD200StreamArrays.export(item,to:target) }
            rejected { _ = try SD200StreamArrays.export(item,to:target.appendingPathExtension("npy"),fixture:true) }
            let playing = try item.selecting(paired ? "B":item.section)
            let saved = try SD200StreamArrays.export(playing,to:target,fixture:true)
            precondition(saved.cards.map(\.card)==item.sections && saved.origin=="fixture" && !saved.phaseVerified)
            let manifest = target.appendingPathComponent("index.json")
            let original = try Data(contentsOf:manifest)
            let bytes = try JSONSerialization.jsonObject(with:original) as! NSDictionary
            let expected = try JSONSerialization.jsonObject(with:JSONEncoder().encode(saved)) as! NSDictionary
            precondition(bytes.isEqual(expected) && (saved.duoManifestSHA256 != nil)==paired)
            rejected { _ = try SD200StreamArrays.export(playing,to:target,fixture:true) }
            let reread = try Data(contentsOf:manifest)
            precondition(reread==original)
            for card in saved.cards {
                let selection = try item.selecting(card.card)
                let file = selection.streamFile!
                let data = try Data(contentsOf:target.appendingPathComponent(card.file))
                let digest = SHA256.hash(data:data).map {String(format:"%02x",$0)}.joined()
                precondition(card.fileBytes==data.count && card.arraySHA256==digest && card.estimates==selection.streamLevels)
                precondition(card.shape==[file.report.groups*2,2] && card.frameSHA256==file.report.sha256)
                precondition(saved.nominalIntervalNS==file.report.divisor*2/5)
                var at = 128
                for page in 1...file.pages {
                    let columns = try file.page(page).columns
                    data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                        for row in columns[0].indices {
                            for lane in columns {
                                let n = p.loadUnaligned(fromByteOffset:at,as:Int16.self)
                                precondition(Int16(littleEndian:n)==lane[row])
                                at += 2
                            }
                        }
                    }
                }
                precondition(at==data.count)
                cards+=1
                compared+=card.shape[0]*2
            }
            let stale = temp.appendingPathComponent("refused\(i).pxadc")
            try fm.createSymbolicLink(at:stale,withDestinationURL:temp.appendingPathComponent("absent"))
            rejected { _ = try SD200StreamArrays.export(item,to:stale,fixture:true) }
            try fm.removeItem(at:stale)
            let changed = playing.streamFile!.url
            let f = try FileHandle(forWritingTo:changed)
            let end = try f.seekToEnd()
            try f.truncate(atOffset:end-1)
            try f.close()
            rejected { _ = try SD200StreamArrays.export(item,to:stale,fixture:true) }
            precondition(!fm.fileExists(atPath:stale.path))
        }
        let contents = try fm.contentsOfDirectory(atPath:temp.path)
        precondition(contents.count==sources.count*2 && cards==3 && compared>0)
        print("SD200 NPY:",cards,"arrays,",compared,"ADC codes, stale member, origin, link and collision rejected")
    }

    private static func streamPairTests(_ original:SD200Recording,whole:Bool) throws {
        try mapTests(original)
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        defer {try? FileManager.default.removeItem(at:url)}
        guard let file=original.streamFile, file.report.hasPairedColumns else {
            precondition(!original.supportsStreamPairs)
            rejected { _=try original.frame(page:1,streamPairs:true) }
            if whole {print("Unpaired recording",original.file.lastPathComponent)}
            return
        }
        for section in original.sections {
            let item=try original.selecting(section)
            guard let report=item.streamFile?.report else {fatalError()}
            let rate=report.divisor
            precondition(item.supportsStreamPairs && !item.supportsPairs && report.hasPairedColumns)
            let allowed=ScopeFrame.streamPairLabels(rate)
            precondition(allowed==["Pair02D"+String(rate),"Pair13D"+String(rate)])
            for width in ScopeFrame.streamMeanWidths {
                rejected {_=try item.frame(page:1,streamMean:width,streamPairs:true)}
            }
            rejected {_=try item.frame(page:1,previewPairs:true,streamPairs:true)}
            rejected {_=try item.frame(page:1,nominalClock:true,tdcOrigin:true,streamPairs:true)}
            rejected {_=try item.frame(page:1,stepView:true,streamPairs:true)}
            rejected {_=try item.frame(page:0,streamPairs:true)}
            rejected {_=try item.frame(page:item.pages+1,streamPairs:true)}
            var hashes=[SHA256(),SHA256()], words=0
            let pages=whole ? Array(1...item.pages):[1]
            for page in pages {
                let endpoint=page==1 || page==item.pages
                for scale in item.hasScale ? [false,true]:[false] {
                    let base=try item.frame(page:page,estimateMV:scale)
                    for timed in endpoint ? [false,true]:[false] {
                        let f=try item.frame(page:page,nominalClock:timed,estimateMV:scale,streamPairs:true)
                        let d=f.metadata.details
                        precondition(f.count==2*base.count && f.first==base.first*2 && f.channels==allowed)
                        precondition(f.metadata.totalSamples==report.groups*2 && f.unit==base.unit)
                        precondition(d["sha256"]==report.sha256 && d["card"]==section &&
                                     d["divisor"]==String(rate) && d["layout"]=="candidate02_13")
                        precondition(d["softwareReduction"]=="none" && d["samplesPerGroup"]=="2" &&
                                     d["streamMeanGroups"]==nil && d["streamInputLayout"]=="02_13")
                        precondition(d["streamFirstGroup"]==String(base.first) && d["streamLastGroup"]==String(base.first+base.count-1))
                        for key in ["orderVerified","sampleOrderVerified","calibrated","physicalChannelsVerified","timebaseVerified","voltageVerified"] {
                            precondition(d[key]=="false",key)
                        }
                        precondition(f.nominalClock==timed)
                        if timed {
                            precondition(f.startS==Double(base.first)*(Double(rate)/1.25e9))
                            precondition(f.intervalS==Double(rate)/2.5e9 && d["timeOrigin"]=="firstRetainedGroup")
                        } else {precondition(f.intervalS==nil && f.startS==nil)}
                        if !scale && !timed {
                            precondition(f.first==words)
                            words+=f.count
                        }
                        for i in 0...1 {
                            let a=base.values["L"+String(i)]!,b=base.values["L"+String(i+2)]!
                            let samples=f.values[allowed[i]]!
                            for j in a.indices {precondition(samples[j*2]==a[j] && samples[j*2+1]==b[j])}
                            if !scale && !timed {
                                let left=samples.map{(Int16(exactly:$0)! << 6).littleEndian}
                                left.withUnsafeBytes {hashes[i].update(bufferPointer:$0)}
                            }
                        }
                        if endpoint {
                            for labels in [f.channels,[f.channels[1]]] {
                                let part=try f.slice(1..<12,channels:labels)
                                try part.csv().write(to:url)
                                let saved=try ScopeFrame.load(url)
                                precondition(part.values==saved.values && saved.channels==labels && saved.unit==f.unit)
                                precondition(saved.metadata.details["layout"]=="candidate02_13" && saved.nominalClock==timed)
                                precondition(ScopeFrame.streamPairDivisor(for:saved.channels)==rate)
                                precondition(saved.metadata.details["sampleOrderVerified"]=="false")
                                precondition(part.first==saved.first && saved.first%2==1)
                                precondition(saved.metadata.details["streamFirstGroup"]==String(saved.first/2))
                                precondition(saved.metadata.details["streamLastGroup"]==String((saved.first+saved.count-1)/2))
                                if timed {
                                    precondition(part.startS==saved.startS && part.intervalS==saved.intervalS)
                                    precondition(saved.metadata.details["timeOrigin"]=="firstRetainedGroup")
                                }
                                let limited=try ScopeFrame.load(url,first:1,limit:3)
                                precondition(limited.first==part.first+1 && limited.first%2==0 && limited.count==3)
                                for key in labels {
                                    precondition(limited.values[key]==Array(part.values[key]![1...3]))
                                }
                                if scale {rejected {_=try ScopeFrame.load(url,raw:true)}}
                            }
                        }
                    }
                }
            }
            if whole {
                precondition(words==report.groups*2)
                let ids=hashes.map{$0.finalize().map{String(format:"%02x",$0)}.joined()}
                print("StreamPairs",section,rate,report.sha256,words,item.pages,item.hasScale,ids[0],ids[1])
            }
        }
        precondition(ScopeFrame.meanBinUS(1,divisor:500)=="0.4" && ScopeFrame.meanBinUS(2,divisor:750)=="1.2")
        precondition(ScopeFrame.meanBinUS(5,divisor:12500)=="50")
        precondition(ScopeFrame.meanBinUS(1,divisor:20)=="0.016" && ScopeFrame.meanBinUS(1,divisor:30)=="0.024")
        precondition(ScopeFrame.meanBinUS(1,divisor:50)=="0.04" && ScopeFrame.meanBinUS(4,divisor:80)=="0.256")
        for value in ["Pair02D0500_signed10","Pair02D500_code","Pair13D1_signed10","Pair13D1250_mean-signed10",
                      "Pair02D1250_mV-est-ab","Pair02D1250_signed10,Pair13D500_signed10",
                      "Pair02D1250_signed10,L1_signed10","Pair02D1250_signed10,Pair23_signed10",
                      "Pair02D500_mV-est,Mean13x1D500_mV-est","Pair02D500_signed10,Pair02D500_signed10"] {
            let fields=value.split(separator:",").map{_ in "1"}.joined(separator:",")
            try Data("sample,\(value)\n0,\(fields)\n1,\(fields)\n".utf8).write(to:url)
            rejected {_=try ScopeFrame.load(url)}
        }
        for start in [-2e-7,1e-7,3e-7,1e5+1e-7,4294967296.0] {
            let text="nominal_time_s,Pair02D500_signed10\n\(start),0\n\(start+2e-7),1\n"
            try Data(text.utf8).write(to:url)
            rejected {_=try ScopeFrame.load(url)}
        }
        for (axis,second,value) in [("time_s","0.0000002","0"),("nominal_time_s","0.0000004","1"),
                                    ("sample","1","-513"),("sample","1","512"),("sample","1","0.5"),("sample","1","nan")] {
            let text="\(axis),Pair02D500_signed10\n0,0\n\(second),\(value)\n"
            try Data(text.utf8).write(to:url)
            rejected {_=try ScopeFrame.load(url)}
        }
    }

    private static func streamMeanTests(_ original:SD200Recording,whole:Bool) throws {
        try streamPairTests(original,whole:false)
        let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
        defer {try? FileManager.default.removeItem(at:url)}
        guard let file=original.streamFile, file.report.hasPairedColumns else {
            precondition(!original.supportsStreamMean)
            for w in ScopeFrame.streamMeanWidths {rejected { _=try original.frame(page:1,streamMean:w) }}
            return
        }
        for section in original.sections {
            let item=try original.selecting(section)
            guard let report=item.streamFile?.report else {fatalError()}
            precondition(item.supportsStreamMean && report.hasPairedColumns)
            let seconds=Double(report.divisor)/1.25e9
            let suffix=report.divisor==1250 ? "":"D"+String(report.divisor)
            for width in [-1,3,8,11,Int.min,Int.max] {rejected { _=try item.frame(page:1,streamMean:width) }}
            rejected { _=try item.frame(page:1,previewPairs:true,streamMean:1) }
            rejected { _=try item.frame(page:1,nominalClock:true,tdcOrigin:true,streamMean:1) }
            rejected { _=try item.frame(page:1,stepView:true,streamMean:1) }
            var seen=[Int:Int]()
            let pages=whole ? Array(1...item.pages) : [1]
            for page in pages {
                for estimate in item.hasScale ? [false,true]:[false] {
                    let base=try item.frame(page:page,estimateMV:estimate)
                    let x=ScopeFrame.laneNames.map {base.values[$0]!}
                    for width in [1,2,4,5,10] {
                        let timed=whole || width%2==0
                        let f=try item.frame(page:page,nominalClock:timed,estimateMV:estimate,streamMean:width)
                        let d=f.metadata.details
                        precondition(f.channels==["Mean02x\(width)\(suffix)","Mean13x\(width)\(suffix)"])
                        precondition(f.first*width==base.first && f.count*width==base.count)
                        precondition(f.metadata.totalSamples*width==report.groups && f.unit==base.unit)
                        precondition(d["layout"]=="streamMean02_13" && d["divisor"]==String(report.divisor))
                        precondition(d["nominalGroupsPerSecond"]==String(1_250_000_000/report.divisor))
                        precondition(d["sha256"]==report.sha256 && d["digestScope"]=="rawDMA")
                        precondition(d["streamMeanGroups"]==String(width) && d["physicalChannelsVerified"]=="false")
                        precondition(d["codesPerMean"]==String(2*width) && d["voltageVerified"]=="false")
                        precondition(d["streamMeanStartGroup"]==String(base.first))
                        precondition(d["streamMeanEndGroup"]==String(base.first+base.count-1))
                        if timed {
                            precondition(f.nominalClock && f.intervalS==seconds*Double(width))
                            let expected=(Double(base.first)+0.5*Double(width-1))*seconds
                            precondition(abs(f.startS!-expected)<1e-13)
                        } else { precondition(f.startS==nil && f.intervalS==nil) }
                        if !estimate {
                            precondition((seen[width] ?? 0)==f.first)
                            seen[width]=f.first+f.count
                            precondition(d["encoding"]=="mean-signed10")
                        }
                        for i in 0...1 {
                            let a=x[i], b=x[i+2], means=f.values[f.channels[i]]!
                            for bin in means.indices {
                                let first=bin*width
                                var left=0.0, right=0.0
                                for j in first..<(first+width) { left+=a[j]; right+=b[j] }
                                let wanted=(left+right)/Double(2*width)
                                let error=abs(wanted-means[bin])
                                precondition(error <= (estimate ? max(1.0,abs(wanted))*1e-10:0))
                            }
                        }
                        if page==1 || page==item.pages {try meanCSV(f,at:url)}
                    }
                }
            }
            if whole {
                for (w,count) in seen {precondition(w*count==report.groups)}
                print(report.card,report.groups,"retained groups",item.pages,"pages, five paired means, scale",item.hasScale)
            }
        }
        for header in ["Mean02x3_mean-signed10","Mean02x01_mean-signed10","Mean02x2_signed10",
                       "Mean02x1D6250_mV-est,Mean13x1_mV-est","Mean13x1D6250_mean-signed10,Mean02x1_mean-signed10",
                       "Mean02x2D0500_mV-est","Mean02x1D500_mV-est,Mean13x1D750_mV-est","Mean13x2D0750_mV-est","Mean02x1D750_mV-est,Mean13x1D6250_mV-est",
                       "Mean02x2D1250_mean-signed10","Mean13x1D2501_mV-est","Mean02x1D2500_mV-est,Mean13x1D5000_mV-est","Mean13x1D012500_mV-est","Mean02x1D06250_mV-est",
                       "Mean13x2_code","Mean02x1_mV-est-ab","Mean13x1_mean-code","Mean02x1_mV-est,Mean13x2_mV-est",
                       "Mean02x1_mean-signed10,Pair01_mean-signed10","Mean02x1_mean-signed10,L0_mean-signed10"] {
            let columns=header.split(separator:",").map { _ in "1" }.joined(separator:",")
            let text="sample,\(header)\n0,\(columns)\n1,\(columns)\n"
            try Data(text.utf8).write(to:url)
            rejected {_=try ScopeFrame.load(url)}
        }
        for second in ["0.000002","0.000004","0.000008","0.000020"] {
            let text="nominal_time_s,Mean02x2D6250_mean-signed10\n0,0\n\(second),1\n"
            try Data(text.utf8).write(to:url)
            rejected {_=try ScopeFrame.load(url)}
        }
        for (axis,second,value) in [("time_s","0.000002","0"),("nominal_time_s","0.000004","1"),
                                   ("sample","1","-513"),("sample","1","512"),("sample","1","nan")] {
            let text="\(axis),Mean02x2_mean-signed10\n0,0\n\(second),\(value)\n"
            try Data(text.utf8).write(to:url)
            rejected {_=try ScopeFrame.load(url)}
        }
    }

    // Mutate only private copies of short synthetic records. Re-opening
    // must drop both front checks on any mismatch. An already-open
    // recording must remain tied to its own immutable evidence.
    private static func savedStreamTests(_ input:URL) throws {
        let duo=input.lastPathComponent=="AB.pxduo"
        let name=duo ? "B-front.json":"A-front.json"
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        for part in (duo ? ["AB.pxduo","A.pxstream","B.pxstream","A-front.json","B-front.json"]:["A.pxstream","A-front.json"]) {
            let raw=try boundedFile(input.deletingLastPathComponent().appendingPathComponent(part),maxMiB:2)
            try raw.write(to:folder.appendingPathComponent(part),options:.withoutOverwriting)
        }
        let file=folder.appendingPathComponent(input.lastPathComponent)
        let item=try SD200Recording.open(file)
        guard let a=item.recordedFronts,a.origin=="fixture",a.cards.count==(duo ? 2:1),
              let selected=item.sections.last else {throw SD200Recording.invalid}
        try savedFrontTests(item)
        let target=folder.appendingPathComponent(name)
        let saved=try Data(contentsOf:target)
        try FileManager.default.removeItem(at:target)
        func verifyMissing() throws {
            let reopened=try SD200Recording.open(file)
            precondition(reopened.recordedFronts==nil && reopened.clockProfiles.isEmpty)
            precondition(reopened.streamLevels==nil && reopened.streamStart==nil)
            let old=try item.selecting(selected)
            precondition(old.recordedFronts==a && old.clockProfiles.count==a.cards.count)
            rejected {_=try SD200Recording.frontDetail(at:file)}
        }
        try verifyMissing()
        try (saved+Data([0x20])).write(to:target,options:.withoutOverwriting)
        try verifyMissing()
        try FileManager.default.removeItem(at:target)
        let moved=folder.appendingPathComponent("moved.json")
        try saved.write(to:moved,options:.withoutOverwriting)
        try FileManager.default.createSymbolicLink(at:target,withDestinationURL:moved)
        try verifyMissing()
        try FileManager.default.removeItem(at:target)
        if duo {
            try FileManager.default.copyItem(at:folder.appendingPathComponent("A-front.json"),to:target)
            try verifyMissing()
            try FileManager.default.removeItem(at:target)
        }
        try saved.write(to:target,options:.withoutOverwriting)
        let restored=try SD200Recording.frontDetail(at:file)
        precondition(restored==a)
        print("Stream front checks",input.lastPathComponent,a.cards.count,"retained, missing, noncanonical and symlink checks passed")
    }

    private static func savedFrontTests(_ item:SD200Recording) throws {
        let count:Int
        switch item {
        case .joint: count=2
        case .manual,.burst,.returnStep,.input,.fast,.passive,.edge: count=1
        case .stream(let file,_,_,let saved):
            guard let saved else {
                precondition(item.recordedFronts==nil && item.clockProfiles.isEmpty)
                return
            }
            precondition(saved.report==file.report && saved.plan.binding==file.report.front?.binding)
            if let levels=item.streamLevels {precondition(levels.planSHA256==saved.digest)}
            count=1
        case .duo(let pair,_,let levels,_,let saved):
            guard let saved else {
                precondition(item.recordedFronts==nil && item.clockProfiles.isEmpty)
                return
            }
            precondition(StreamLevels.Evidence.matches(saved,pair:pair))
            precondition(!StreamLevels.Evidence.matches(Array(saved.reversed()),pair:pair))
            if let levels {precondition(levels.map{$0.planSHA256}==saved.map{$0.digest})}
            count=2
        case .short,.long:
            precondition(item.recordedFronts==nil && item.clockProfiles.isEmpty)
            return
        }
        guard let details=item.recordedFronts,details.cards.count==count,
              ["fixture","simulation","driverCache","directDMA"].contains(details.origin)
        else {preconditionFailure("missing recorded front")}
        if count==2 { precondition(details.cards.map(\.card)==["A","B"]) }
        if case .passive=item {precondition(details.origin=="fixture")}
        let p=item.clockProfiles
        precondition(p.count==count)
        for (i,report) in details.cards.enumerated() {
            precondition(report.version==p[i].version && report.card==p[i].card &&
                         report.registryID==p[i].registryID && report.tableSHA256==p[i].sha256 &&
                         !report.physicalChannelsVerified && !report.voltageVerified)
            precondition(report.channels.count==2 && report.columns.count==4 &&
                         report.columns.allSatisfy{$0.frames.count==7})
        }
        guard let last=item.sections.last else {preconditionFailure()}
        let other=try item.selecting(last)
        precondition(other.recordedFronts==details)
    }

    private static func archiveEvidence(_ args:[String]) throws {
        let a=("A","0x1c8"),b=("B","0x1c9"),ids=["0x111","0x112"]
        let sameEndpoint=[("B","0x1c8")]
        precondition(FullRecordProvenance("directDMA",sameEndpoint,ids,returnStep:true).simulated)
        precondition(!FullRecordProvenance("directDMA",sameEndpoint,["0x111","0x113"],returnStep:true).simulated)
        precondition(!FullRecordProvenance("directDMA",[a,sameEndpoint[0]],ids,returnStep:true).simulated)
        for rows in [[a],[b],[a,b]] {
            let virtual=FullRecordProvenance("directDMA",rows,ids)
            precondition(virtual.displayOrigin=="simulation" && virtual.simulated && !virtual.hardwareVerified)
            let fixture=FullRecordProvenance("fixture",rows,ids)
            precondition(fixture.displayOrigin=="fixture" && fixture.simulated && fixture.evidence=="fixtureTag")
            for bindings in [nil,["0x111"],["0x112","0x111"],["0x111","0x113"]] as [[String]?] {
                let control=FullRecordProvenance("directDMA",rows,bindings)
                precondition(control.evidence=="fileOnly" && !control.hardwareVerified && !control.simulated)
            }
        }
        for rows in [[],[b,a],[a,a],[("B","0x1c8")],[a,("B","0x1ca")],[("A","0x100001404")]] {
            precondition(!FullRecordProvenance("directDMA",rows,ids).simulated)
        }
        precondition(args.count>0 && args.count%2==0)
        var total=0
        for i in stride(from:0,to:args.count,by:2) {
            try autoreleasepool {
                let url=URL(fileURLWithPath:args[i+1])
                let item=try SD200Recording.open(url)
                let label=args[i]
                let simulated=label != "directDMA"
                guard let report=SD200RecordOrigin(item),let list=SD200TriggerList(item) else {preconditionFailure()}
                let proof=report.provenance
                precondition(!proof.hardwareVerified && proof.simulated==simulated && proof.displayOrigin==label)
                precondition(proof.encodedOrigin==(label=="fixture" ? "fixture":"directDMA"))
                precondition(label==list.source && item.recordedFronts?.origin==label)
                precondition(list.events.count==report.totalReferences && report.recordsPerCard==item.sections.count)
                for key in Set([item.sections.first!,item.sections.last!]) {
                    let selected=try item.selecting(key)
                    let raw=try selected.frame(page:selected.focus)
                    precondition(raw.metadata.origin==label && (raw.metadata.details["simulated"]=="true")==simulated)
                    if simulated {
                        precondition(raw.metadata.details["encodedOrigin"]==proof.encodedOrigin &&
                                     raw.metadata.details["simulationEvidence"]==proof.evidence)
                    }
                    try csvCheck(raw)
                    if item.hasScale {
                        let mv=try selected.frame(page:selected.focus,estimateMV:true)
                        precondition(mv.metadata.origin==label && (mv.metadata.details["simulated"]=="true")==simulated)
                        if list.paired {try jointCSV(mv,simulated:simulated)}
                        else {
                            let slice=try mv.slice(0..<67)
                            let tmp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
                            defer {try? FileManager.default.removeItem(at:tmp)}
                            try slice.csv().write(to:tmp,options:.withoutOverwriting)
                            let copy=try ScopeFrame.load(tmp)
                            precondition((copy.metadata.details["simulated"]=="true")==simulated && copy.values==slice.values)
                        }
                    }
                }
                total+=report.totalReferences
                print(label,proof.evidence,report.totalReferences,url.lastPathComponent)
            }
        }
        print("Source markers checked in",args.count/2,"files,",total,"reference events")
    }

    private static func triggerListTests(_ item:SD200Recording,visit:Bool) throws {
        try savedFrontTests(item)
        let paired:Bool
        switch item {
        case .joint: paired=true
        case .manual,.burst,.returnStep,.input,.fast,.passive: paired=false
        default:
            precondition(SD200TriggerList(item)==nil && SD200SavedWindows(item)==nil)
            return
        }
        guard let list=SD200TriggerList(item) else {preconditionFailure("missing trigger index")}
        guard let report=SD200RecordOrigin(item),let origin=item.provenance else {preconditionFailure()}
        precondition(report.provenance==origin && list.source==origin.displayOrigin)
        guard let saved=SD200SavedWindows(item) else {preconditionFailure("missing time windows")}
        precondition(saved.fileSHA256==report.fileSHA256 && saved.source==list.source)
        precondition(!saved.timebaseVerified && !saved.relativeDelayVerified && saved.nominalGroupPS==800)
        precondition(saved.cards.map(\.card)==origin.cards)
        for card in saved.cards {
            precondition(card.records.map(\.section)==item.sections)
            precondition(card.savedGroups==item.sections.count*FullAnalogRecord.groups)
            precondition(card.spanGroups-card.savedGroups==card.unsavedGroups)
            precondition(card.records.compactMap(\.gapBeforeGroups).reduce(0,+)==card.unsavedGroups)
            precondition(card.records.first?.firstGroup==0 && card.records.first?.gapBeforeGroups==nil)
            precondition(card.nearest(0)==item.sections.first && card.nearest(1)==item.sections.last)
            precondition(card.nearest(.nan)==nil && card.nearest(.infinity)==nil)
            precondition(card.nearest(-0.1)==nil && card.nearest(1.01)==nil)
            for w in card.records {
                precondition(w.referenceGroup-w.firstGroup==item.pretriggerGroups)
                precondition(w.endGroupExclusive-w.firstGroup==saved.groupsPerRecord)
                precondition(card.nearest(Double(w.referenceGroup)/Double(card.spanGroups))==w.section)
                precondition((w.fineNumerator==nil)==(w.fineDenominator==nil))
            }
        }
        precondition(list.fileSHA256==report.fileSHA256 && list.sections.count==report.recordsPerCard &&
                     list.events.count==report.totalReferences && !origin.hardwareVerified)
        let csv=list.csv()
        let lines=csv.split(separator:"\n")
        precondition(list.paired==paired && lines.count==list.events.count+1)
        precondition(lines.allSatisfy {$0.split(separator:",",omittingEmptySubsequences:false).count==15})
        precondition(list.sections==item.sections && list.selected==item.section)
        precondition(list.events.count==list.sections.count*(paired ? 2:1))
        var first=[String:UInt64](),last=[String:UInt64]()
        for label in list.sections {
            let record=try item.selecting(label)
            guard let index=SD200TriggerList(record) else {preconditionFailure()}
            precondition(record.section==label && index.selected==label && csv==index.csv())
            precondition(SD200SavedWindows(record)==saved)
            if visit {_=try record.frame(page:record.focus)}
            let rows=index.events.filter {$0.section==label}
            precondition(paired ? rows.map(\.card)==["A","B"]:rows.count==1)
            for row in rows {
                precondition(row.start>0 && row.reference>row.start)
                if let ref=last[row.card] {
                    precondition(row.previous==row.reference-ref && row.nominalIntervalNS!>0)
                    if row.holdoff>0 {precondition(row.excessTicks==row.reference-ref-UInt64(row.holdoff))}
                    if paired && row.card=="B" {
                        precondition(row.corrected==nil && row.holdoff==0)
                    }
                } else {
                    precondition(row.nominalIntervalNS==nil && row.excessTicks==nil && row.previous==nil)
                    first[row.card]=row.reference
                }
                precondition(row.elapsed==row.reference-first[row.card]!)
                last[row.card]=row.reference
            }
        }
        if visit { print("SD200 trigger index",item.file.lastPathComponent,list.events.count,"references") }
    }

    private static func operationMenu() {
        // Include a setup path, each mutually exclusive acquisition family,
        // both possible targets for a retry-free round and both stream modes.
        let paths:[SD200Action]=[
            .prepare,.calibration("A"),.trim("B"),.analog(.front,"A"),
            .input("A"),.jointInput,.manual("A"),.fullEdge("A"),.burst("B"),
            .joint,.shared,.independent(1),.depth("B"),
            .stream("A",4,1,nil),.duo,.stream("A",20,1,"wait"),
            .sense("A"),.startEdge("A"),.returnStep("B"),.tick("A"),.edgeRecord("A"),.analog(.edge,"B")
        ]
        let operations=SD200Operation.allCases
        let groups=SD200OperationGroup.allCases
        precondition(paths.map(SD200Operation.init)==operations && operations.count==22)
        let all=SD200Operations(paths,preferred:nil)
        precondition(all.groups==groups && all.offered==operations && all.actions==[.prepare])
        precondition(groups.map {all.options($0).count} == [4,9,3,6])
        for (index,selected) in operations.enumerated() {
            let full=SD200Operations(paths,preferred:selected)
            precondition(full.selected==selected && full.actions==[paths[index]])
            precondition(!selected.label.isEmpty && !selected.group.label.isEmpty)
            let empty=SD200Operations([],preferred:selected)
            precondition(empty.selected==nil && empty.offered.isEmpty && empty.groups.isEmpty && empty.actions.isEmpty)
            for other in paths {
                let only=SD200Operations([other],preferred:selected)
                precondition(only.actions==[other] && only.selected==SD200Operation(other))
            }
        }
        let remain:[SD200Action]=[.sense("B"),.input("B"),.stream("B",4,2,"s"),.input("A")]
        let two=SD200Operations(remain,preferred:.local)
        precondition(two.groups==[.finite,.stream,.test] && two.selected == .hardware)
        precondition(two.actions==[.input("B"),.input("A")])
        precondition(SD200Operations(remain,preferred:.dual).actions==[.stream("B",4,2,"s")])
        for seconds in RingReport.durations {
            for both in [false,true] {
                let cost=SD200StreamCost(seconds:seconds,both:both)
                if both && !RingReport.duoDurations.contains(seconds) {
                    precondition(cost==nil)
                    continue
                }
                let bytes=(both ? 2:1)*(16384+31312*RingReport.limit(seconds))
                precondition(cost?.bytes==bytes && cost?.mb==(bytes+999999)/1000000)
                #if PXIE_NATIVE_DESK
                precondition(SD200StreamCost.copies==1)
                #else
                precondition(SD200StreamCost.copies==2)
                #endif
                precondition(cost?.requiredSpace==SD200StreamCost.copies*RingWriter.requiredMemory(seconds:seconds,both:both))
                precondition(cost?.throughput.isEmpty==false)
            }
        }
        precondition(SD200StreamCost(seconds:4,both:false)?.payloadMBps==8)
        precondition(SD200StreamCost(seconds:20,both:true)?.payloadMBps==3.2)
        precondition(SD200StreamCost(seconds:180,both:false)?.bytes==1_468_236_064)
        for bad in [Int.min,-1,0,46,901,Int.max] {
            precondition(SD200StreamCost(seconds:bad,both:false)==nil)
            precondition(SD200StreamCost(seconds:bad,both:true)==nil)
        }
        let wait=SD200Action.stream("B",40,1,"wait")
        let step=SD200Action.stream("B",40,1,"step")
        let normal=SD200Action.stream("A",40,1,"front")
        let choices:[SD200Action]=[wait,step,normal,.duo,.startEdge("A"),.gate,.jointInput,.input("A")]
        precondition(SD200Operations(choices,preferred:.single).actions==[normal])
        for method in [SD200Operation.startEdge,.startStream,.dual] {
            let m=SD200Operations(choices,preferred:method)
            precondition(m.referenceAlternative==(method == .dual ? .sharedInput:.hardware))
            let selected=SD200Operations(choices,preferred:m.referenceAlternative)
            let expected:[SD200Action]=method == .dual ? [.jointInput]:[.input("A")]
            precondition(selected.actions==expected)
            precondition(SD200Operations([step,wait],preferred:method).referenceAlternative==nil)
            precondition(SD200Operations([wait,.duo,.startEdge("A"),.jointInput],preferred:method).referenceAlternative == .sharedInput)
        }
        precondition(SD200Operations(choices,preferred:.startStream).actions==[wait,step])
        precondition(SD200Operations(choices,preferred:.hardware).referenceAlternative==nil)
        print("SD200 menu checked all \(operations.count) methods, \(operations.count*operations.count) changes of state and waveform sizes")
    }

    private static func stopReports() throws {
        let version=SD200Target.versionNumber
        func card(_ port:Int,_ fields:[String:Int],_ id:UInt64?=nil)->InstrumentStatus.Card {
            var p=["ProbeVersion":version,"PCICommand":0]
            p.merge(fields,uniquingKeysWith:{_,new in new})
            return .init(registryID:id ?? UInt64(port),port:port,bdf:"\(port):0:0",probe:p)
        }
        func capture(_ a:InstrumentStatus.Card,_ b:InstrumentStatus.Card)->InstrumentStatus {
            .init(cards:[a,b],errors:[],probeOK:true,capabilitiesOK:true,adcAlignmentOK:true)
        }
        let streaming=["StreamDivisor":750,"StreamEntered":1,"StreamCompleted":0,"StreamReady":0,
                       "StreamFailure":1,"StreamRestored":1,"StreamRetained":0,"StreamStep":12,
                       "StreamIssue":9,"StreamOpenWindow":1,"StreamWindow":0,"StreamBytes":30976,
                       "StreamMasterUS":1200,"StreamPrivate":500,"DMAAddress":700,"Other":30]
        var burst=["InputRecords":4,"InputEventBytes":160,"InputReady":0,"InputTarget":4,
                   "InputFailure":3,"InputKey":33,"InputRestored":0,"InputRetained":0,
                   "InputIssue":19,"InputIssueIndex":3,"InputPlanIssue":7,"InputIndexIssue":6,
                   "InputStimulus":1,"InputFrames":0,"InputPages":0,"InputPrivate":600]
        let pair=[2,3,7,5,4,2,5,7,3,4]
        let packed=pair.enumerated().reduce(0) { $0 | ($1.element << (3*$1.offset)) }
        burst.merge(["InputWords":20,"InputTags":0xbc,"InputCredit":8,"InputEventError":0,
                     "InputOrder0":packed,"InputOrder1":packed],uniquingKeysWith:max)
        for depth in [4,8,16] {
            var p=burst
            p["InputRecords"]=depth
            p["InputTarget"]=depth
            p["InputWords"]=5*depth
            p["InputEventBytes"]=40*depth
            p["InputIndexIssue"]=4
            p["InputIssueIndex"]=6
            p["InputPlanIssue"]=0
            for i in 0..<(depth/2) {p["InputOrder"+String(i)]=packed}
            let report=SD200StopReport(card(2,p))
            let expected=Array(repeating:pair,count:depth/2).flatMap{$0}
            precondition(report?.eventTags==expected)
            for i in 0..<(depth/2) {
                let key="InputOrder"+String(i)
                var bad=p
                bad[key]=nil
                precondition(SD200StopReport(card(2,bad))==nil)
                for value in [packed | (1<<30),packed ^ 1,packed & ~7] {
                    bad[key]=value
                    precondition(SD200StopReport(card(2,bad))==nil)
                }
            }
            for (k,v) in ["InputOrder8":1,"InputIssueIndex":5*depth,"InputWords":5*depth-1,
                          "InputEventBytes":40*depth-1,"InputTags":0x9c,"InputCredit":0,
                          "InputEventError":1,"InputIndexIssue":0,"InputIssue":21,"ProbeVersion":239] {
                var bad=p
                bad[k]=v
                precondition(SD200StopReport(card(2,bad))==nil)
            }
        }
        let a=card(2,[:]),b=card(3,[:]),first=card(2,burst),second=card(3,streaming)
        let before=capture(a,b)
        let start=["ComparatorReady":0,"ComparatorStage":3,"ComparatorFailure":10,"ComparatorAt":0x20a50,
                   "ComparatorObserved":0x47,"ComparatorKey":33,"ComparatorMoved":0,"ComparatorBefore":2,
                   "ComparatorSelected":0x47,"ComparatorReleased":0x3c076,"ComparatorPins":1,
                   "ComparatorSamples":0,"ComparatorClock":0x10df,"ComparatorWrites":132,"ComparatorReads":764,
                   "ComparatorCommands":35,"ComparatorSeen":0,"ComparatorFinal":1,"ComparatorFlags":0x7c1f,
                   "ComparatorRaw":Int(UInt32.max),"ComparatorElapsed":284929,"ComparatorReturned":1]
        guard let diagnostic=SD200StopReport.fresh(.analogStart,card:"A",before:before,after:capture(card(2,start),b))
        else {preconditionFailure()}
        precondition(diagnostic.details.count==4 && diagnostic.details[0].contains("0x20a50"))
        precondition(diagnostic.details[1].contains("0x47") && diagnostic.counters.count==23)
        precondition(SD200StopReport.fresh(.analogStart,card:"A",before:before,after:capture(card(2,start),second))==nil)
        for key in start.keys {
            var bad=start
            bad.removeValue(forKey:key)
            precondition(SD200StopReport(card(2,bad))==nil)
        }
        for (k,v) in [("ProbeVersion",204),("ComparatorReady",1),("ComparatorFailure",0),
                      ("ComparatorSamples",1),("ComparatorSelected",-1),("ComparatorMoved",1)] {
            var bad=start
            bad[k]=v
            precondition(SD200StopReport(card(2,bad))==nil)
        }
        guard let x=SD200StopReport.fresh(.stream,card:"B",before:before,after:capture(a,second)),
              let y=SD200StopReport.fresh(.comparator,card:"A",before:before,after:capture(first,b))
        else {preconditionFailure()}
        precondition(!x.headline.isEmpty && !y.headline.isEmpty && x.details.count==4 && y.details.count==5)
        precondition(x.counters["StreamPrivate"]==nil && x.counters["DMAAddress"]==nil &&
                     x.counters["Other"]==nil && y.counters["InputPrivate"]==nil)
        precondition(x.details[1].contains(SD200StopReport.blockName(9)))
        precondition(y.details[1].contains(SD200StopReport.planName(7)))
        precondition(SD200StopReport.fresh(.stream,card:"A",before:before,after:capture(a,second))==nil)
        precondition(SD200StopReport.fresh(.comparator,card:"B",before:before,after:capture(a,second))==nil)
        for bad in [capture(b,a),capture(card(2,[:],4),b),capture(card(2,[:],3),b),capture(a,second),
                    capture(a,card(3,["StreamRetained":1])),capture(card(2,["ProbeVersion":1]),b)] {
            precondition(SD200StopReport.fresh(.stream,card:"B",before:bad,after:capture(a,second))==nil)
        }
        if version>=232 {
            for key in 1...68 {
                var selected=burst
                selected["InputKey"]=key
                let stopped=SD200StopReport(card(2,selected))
                precondition(stopped?.headline.contains(FullTriggerChoice(key:key)!.description("A"))==true)
                selected["ProbeVersion"]=231
                selected["InputOrder0"]=nil
                selected["InputOrder1"]=nil
                precondition((SD200StopReport(card(2,selected)) != nil)==(key==33))
            }
        }
        for (port,initial,changes) in [
            (2,burst,["InputRecords":5,"InputTarget":1,"InputKey":69,"InputStimulus":0,"InputReady":1,
                      "InputFailure":0,"InputEventBytes":169,"InputRetained":2,"InputRestored":2]),
            (3,streaming,["StreamEntered":2,"StreamCompleted":3,"StreamWindow":1,"StreamOpenWindow":0,
                          "StreamReady":1,"StreamFailure":0,"StreamIssue":-1,"StreamDivisor":65536,
                          "StreamRetained":2,"StreamRestored":2])
        ] {
            for (name,value) in changes.merging(["PCICommand":65536,"ProbeVersion":version+1],uniquingKeysWith:max) {
                var p=initial
                p[name]=value
                precondition(SD200StopReport(card(port,p))==nil,name)
            }
        }
        var idle=streaming
        idle["StreamEntered"]=0;idle["StreamOpenWindow"]=0
        idle["StreamIssue"]=nil;idle["StreamWindow"]=nil;idle["StreamStep"]=4
        let closed=SD200StopReport(card(3,idle))
        precondition(closed?.details.count==2)
        let f=FileManager.default
        let base=f.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try f.createDirectory(at:base,withIntermediateDirectories:false)
        defer {try? f.removeItem(at:base)}
        let file=try x.save(in:base), bytes=try Data(contentsOf:file)
        precondition(file.lastPathComponent=="B-driver-stop.json")
        let object=try JSONSerialization.jsonObject(with:bytes) as! [String:Any]
        precondition(object["format"] as? String=="SD200DriverStop1" && object["sessionID"] as? String==base.lastPathComponent)
        precondition(object["rejected"] != nil && object["recording"]==nil && object["result"]==nil)
        rejected {_ = try x.save(in:base)}
        rejected {_ = try SD200Recording.open(file)}
        let check=try Data(contentsOf:file)
        precondition(check==bytes)
        let alias=base.appendingPathComponent(UUID().uuidString)
        try f.createSymbolicLink(at:alias,withDestinationURL:base)
        rejected { _ = try y.save(in:alias) }
        precondition(!f.fileExists(atPath:base.appendingPathComponent("A-driver-stop.json").path))
        for (n,key) in [(19,SD200StopReport.stepName),(15,SD200StopReport.blockName),
                         (23,SD200StopReport.burstName),(10,SD200StopReport.planName)] {
            precondition(Set((0..<n).map(key)).count==n && key(n).contains(String(n)))
        }
        print("Driver stop: 67 named checks, immutable reports, binding, malformed counters and symlink refusals passed")
    }

    /// Decode real C++ wire layouts. The identity and DMA session are simulated.
    /// The same replay path also runs against independently resealed numeric tables.
    private static func gatedStreams(_ input:URL,_ replay:URL,relative:Bool,held:Bool,loaded:Bool,stepped:Bool) throws {
        let tags=loaded ? [1430,2761]:held ? [406,713]:[0,0]
        let fm=FileManager.default
        var plans=[StreamFrontPlan]()
        for (i,name) in ["A","B"].enumerated() {
            let file=try Data(contentsOf:input.appendingPathComponent(name+"-setup.bin"))
            var at=0
            func take(_ n:Int)->[UInt64] {
                precondition(0<=n && at+n*8<=file.count)
                defer {at+=n*8}
                return file.withUnsafeBytes { (b:UnsafeRawBufferPointer) in
                    (0..<n).map {b.loadUnaligned(fromByteOffset:at+8*$0,as:UInt64.self)}
                }
            }
            let table=try CalibrationReport(card:name,entry:UInt64(0x721+i),meta:take(16)) {_,n in take(n/8)}
            let base=TomicProfile(table,card:name,registryID:table.registryID)!
            let trim=try TomicTrimReport(profile:base,meta:take(16))
            let sweep=take(16)
            let preset=TomicFrontPreset(encoded:sweep[5]>>48,api:sweep[0])
            let p=base.qualified(preset)!
            let front=try AnalogReport(test:.front,profile:p,meta:sweep,words:take(PXIeAnalogBytes/8))
            let plan=StreamFrontPlan(binding:UInt64(0x711+i),table:table,trim:trim,front:front)
            _=try plan.qualified()
            plans.append(plan)
            precondition(file.count==at)
        }
        let data=try plans.map {try DuoRecording.bytes($0)}
        let cases=stepped ? [("quiet",0x2001),("short",0x2001),("full",0x2044)]:relative ? [("quiet",6907),("short",5524),("full",7289)]:[("quiet",68),("short",33),("full",2)]
        for (group,key) in cases {
            let folder=replay.appendingPathComponent(group,isDirectory:true)
            let sidecars=["A","B"].map{folder.appendingPathComponent($0+"-front.json")}
            for i in 0...1 {try data[i].write(to:sidecars[i],options:.withoutOverwriting)}
            let (choice,trigger)=try plans[0].qualified().sharedPlan(key,held:tags[0])!
            func verify(_ levels:StreamStartLevels,_ report:RingReport) throws {
                precondition(levels.comparator.requestedHysteresisMV==choice.widthMV)
                precondition(report.front?.tag==tags[0] && report.sharedStart?.heldTag==report.front?.tag)
                precondition(choice==report.sharedSetpoint)
                precondition(levels.card=="A" && levels.comparator.input==choice.input &&
                             levels.levelUV==choice.levelUV && levels.comparator.rising==choice.rising)
                precondition(levels.matches(report) && levels.expired==(group=="quiet") &&
                             levels.tableSHA256==plans[0].table.sha256 && !levels.voltageVerified)
                precondition(levels.activeMV==(choice.rising ? trigger.highV:trigger.lowV)*1000 &&
                             levels.rearmMV==(choice.rising ? trigger.lowV:trigger.highV)*1000)
                try DuoRecording.bytes(levels).write(to:folder.appendingPathComponent("start-levels.json"),options:.withoutOverwriting)
            }
            if group=="quiet" {
                let proof=try DuoNoStart.published(folder,key:key)
                for (i,r) in proof.cards.enumerated() {
                    precondition(r.front?.tag==tags[i] && r.sharedStart?.heldTag==tags[i])
                    _=try plans[i].archived(r)
                    rejected {_=try plans[1-i].archived(r)}
                }
                let checked=try StreamStartLevels.read(folder.appendingPathComponent(DuoNoStart.filename))
                try verify(checked,proof.cards[0])
                rejected {_=try StreamStartLevels.read(folder.appendingPathComponent("A-no-start.json"))}
                rejected {_=try StreamStartLevels.load(proof.cards[1],folder:folder)}
                rejected {_=try SD200Recording.open(folder.appendingPathComponent(DuoNoStart.filename))}
            } else {
                let path=folder.appendingPathComponent(DuoRecording.filename)
                let item=try SD200Recording.open(path)
                if stepped {
                    guard case .duo(let pair,_,nil,let proof,_)=item,let edge=proof,
                          let source=pair.a.report.sharedStart,source.stepped,
                          pair.b.report.sharedStart?.stepped==true else {throw SD200Recording.invalid}
                    let checked=try StreamStartLevels.read(path)
                    precondition(checked==edge && item.streamStart==checked && !item.hasScale)
                    try verify(edge,pair.a.report)
                    precondition(!edge.matches(pair.b.report) && source.primeUS>=60000 && source.otherUS>=30000)
                    let timing=try DuoClock(pair)
                    precondition(timing.triggerShared && !timing.phaseVerified)
                    rejected {_=try StreamLevels.both(pair)}
                    precondition(pair.a.report.settlingGroups>0 && pair.b.report.settlingGroups==0)
                    for section in item.sections {
                        let view=try item.selecting(section)
                        let report=section=="A" ? pair.a.report:pair.b.report
                        precondition(view.streamLevels==nil && view.streamStart==edge && !view.hasScale)
                        for page in Set([1,view.pages]) {
                            let raw=try view.frame(page:page,nominalClock:true)
                            let d=raw.metadata.details
                            precondition(raw.unit=="code" && raw.metadata.format=="SD200U03")
                            precondition(d["phaseVerified"]=="false" && d["sharedTrigger"]=="true" &&
                                         d["startSource"]=="A" && d["startPulses"]=="0" && d["startInternalSteps"]=="2" &&
                                         d["startMode"]=="internalAnalogStep" && d["startComparatorKey"]==String(key))
                            precondition(d["startLevelMV"]==SenseChoice.millivolts(choice.levelUV) &&
                                         d["sourcePreloadUS"]==String(source.primeUS) &&
                                         d["sourceOtherReturnUS"]==String(source.otherUS) &&
                                         d["settlingGroups"]==String(report.settlingGroups))
                            precondition(d["startTableSHA256"]==plans[0].table.sha256 &&
                                         d["startChannel"]==String(choice.input) && d["tableEdgeMV"]==String(edge.activeMV))
                            rejected {_=try view.frame(page:page,estimateMV:true)}
                        }
                    }
                    if group=="short" {
                        for i in 0...1 {
                            try data[1-i].write(to:sidecars[i],options:.atomic)
                            rejected {_=try StreamStartLevels.read(path)}
                            let lost=try SD200Recording.open(path)
                            precondition(lost.streamStart==nil && !lost.hasScale)
                            try fm.removeItem(at:sidecars[i])
                            try fm.createSymbolicLink(at:sidecars[i],withDestinationURL:sidecars[1-i])
                            rejected {_=try StreamStartLevels.read(path)}
                            try fm.removeItem(at:sidecars[i])
                            try data[i].write(to:sidecars[i],options:.withoutOverwriting)
                        }
                    }
                    print("Internal return paired ScopeDesk",group,key,"thresholds, raw-only and timing checked")
                    continue
                }
                guard case .duo(let pair,_,let levels,_,_)=item,let both=levels,let edge=item.streamStart,
                      both.count==2,edge==both[0].start,both[1].start==nil else {throw SD200Recording.invalid}
                let read=try StreamStartLevels.read(path)
                precondition(read==edge)
                try verify(edge,pair.a.report)
                precondition(pair.b.report.front?.tag==tags[1] && pair.b.report.sharedStart?.heldTag==tags[1])
                precondition(!edge.matches(pair.b.report))
                let timing=try DuoClock(pair)
                precondition(timing.triggerShared && !timing.phaseVerified)
                for section in item.sections {
                    let view=try item.selecting(section)
                    precondition(view.streamLevels?.card==section && view.streamStart==edge)
                    for page in Set([1,view.pages]) {
                        let raw=try view.frame(page:page)
                        let mv=try view.frame(page:page,nominalClock:true,estimateMV:true)
                        let d=mv.metadata.details
                        precondition(raw.unit=="code" && mv.unit==ScopeFrame.estimatedMV && mv.metadata.format=="SD200U03")
                        precondition(d["phaseVerified"]=="false" && d["sharedTrigger"]=="true" &&
                                     d["startSource"]=="A" && d["startPulses"]=="0" && d["startInternalSteps"]=="0" &&
                                     d["startMode"]=="analogInputEdge" && d["startComparatorKey"]==String(key))
                        precondition(d["startLevelMV"]==SenseChoice.millivolts(choice.levelUV))
                        let level=DuoLevel(key:key)
                        precondition(d["startLevelSteps"]==level.map({String($0.steps)}) && d["startHysteresis"]==level?.arguments.last)
                        precondition(d["startTableSHA256"]==plans[0].table.sha256 &&
                                     d["startChannel"]==String(choice.input) && d["tableEdgeMV"]==String(edge.activeMV))
                    }
                }
                try DuoRecording.bytes(both).write(to:folder.appendingPathComponent("levels.json"),options:.withoutOverwriting)
                if group=="short" {
                    for i in 0...1 {
                        try data[1-i].write(to:sidecars[i],options:.atomic)
                        rejected {_=try StreamLevels.both(pair)}
                        let lost=try SD200Recording.open(path)
                        precondition(lost.streamStart==nil && !lost.hasScale)
                        rejected {_=try lost.frame(page:1,estimateMV:true)}
                        try fm.removeItem(at:sidecars[i])
                        try fm.createSymbolicLink(at:sidecars[i],withDestinationURL:sidecars[1-i])
                        rejected {_=try StreamLevels.both(pair)}
                        try fm.removeItem(at:sidecars[i])
                        try data[i].write(to:sidecars[i],options:.withoutOverwriting)
                    }
                }
            }
            print("Analog paired ScopeDesk",group,key,"table, thresholds, channel and phase flags checked")
        }
    }

    private static func inspectSeries(_ files:[String]) throws {
        guard files.count==4 else {throw SD200Recording.invalid}
        var sessions=[[JointSeriesPass]]()
        var prior=[["JointLast":0],["JointLast":0]]
        for (i,path) in files.enumerated() {
            let item=try SD200Recording.open(URL(fileURLWithPath:path))
            guard case .joint(let pair,0)=item else {throw SD200Recording.invalid}
            let entry=try JointSeriesPass.metadata(pair.header.source,pair.checks)
            try JointSeriesPass.check(entry,pass:i+1,prior:prior)
            prior=entry.map{$0.fields(archived:true)}
            sessions.append(entry)
            for slot in item.sections {
                let selected=try item.selecting(slot)
                let frame=try selected.frame(page:selected.focus)
                precondition(frame.channels==ScopeFrame.jointLanes && !frame.metadata.details.isEmpty)
            }
        }
        let latest=sessions[3]
        func order(_ indices:[Int]) -> [Int]? {
            JointSeriesPass.chain(indices.map{sessions[$0]},endingAt:latest)?.map{indices[$0]}
        }
        for i in 0..<4 {
            let remaining=[0,1,2,3].filter{$0 != i}
            precondition(order(remaining)==Array((i+1)..<4))
            precondition(order([0,1,2,3,i])==nil)
            for j in remaining {
                let other=remaining.filter{$0 != j}
                for k in 0...1 {
                    precondition(order([i,j,other[k],other[1-k]])==[0,1,2,3])
                }
            }
        }
        for i in 0...1 {
            for n in 1...3 {
                var altered=sessions
                let version=SD200Target.versionNumber
                var p=altered[n][i].fields(archived:true)
                p["ProbeVersion"]=version
                p["JointPrevious"]! -= 1
                altered[n][i]=JointSeriesPass(p)!
                precondition(JointSeriesPass.chain(altered,endingAt:altered[3])==Array(n..<4))
                if n==3 { precondition(JointSeriesPass.chain(altered,endingAt:latest)==[]) }
            }
        }
        print("Four recorded groups · 16 paired references · all 24 orders, gaps, duplicates and stale clocks")
    }

    private static func inspectTrain(_ path:String) throws {
        let item=try SD200Recording.open(URL(fileURLWithPath:path))
        guard case .joint(let paired,0)=item,let layout=paired.header.source.stepLayout,
              let list=SD200TriggerList(item),let timeline=SD200EdgeTimeline(shared:paired),
              let ranges=BurstRanges(paired),let intervals=ranges.paired?.intervals,
              let listener=paired.listenerLevels else {throw PairedAnalogFile.invalid}
        let slots=layout.count
        precondition(item.sections==(1...slots).map({"AB"+String($0)}))
        precondition(item.focus==11 && item.pages==22 && !item.hasScale)
        precondition(timeline.points.count==6*slots-2 && timeline.points.allSatisfy(\.matches))
        precondition(list.paired && list.events.count==2*slots && list.sections==item.sections)
        precondition(intervals.count==slots*(slots-1)/2 && intervals.allSatisfy({$0.deltaTicks.magnitude<=1}))
        precondition(list.csv().split(separator:"\n").count==2*slots+1)
        let y=paired.header.source.b.words,base=72+2*slots
        precondition(y[base]>>32==0x5160b127 && listener.slots.count==slots)
        var pages=0
        for (i,name) in item.sections.enumerated() {
            let chosen=try item.selecting(name)
            var groups=0
            for n in 1...item.pages {
                try autoreleasepool {
                    let frame=try chosen.frame(page:n)
                    let info=frame.metadata.details
                    precondition(frame.channels==ScopeFrame.jointLanes && groups==frame.first)
                    precondition(info["intervalLast"]==String(slots) && info["relativeDelayVerified"]=="false")
                    precondition(info["sharedTrigger"]=="true" && info["triggerLine"]=="PXI_Trig0")
                    precondition(info["armCount"]=="1" && info["inputSource"]=="internalStep" && info["tdcCard"]=="A")
                    precondition(info["listenerSetupUS"]==String(y[base+5]&0xffff_ffff))
                    precondition(info["listenerReleaseUS"]==String(y[base+5]>>32) && info["listenerIdleChecks"]=="3")
                    precondition(info["referenceTicksA"]==String(paired.checks.recordsA[i].reference))
                    precondition(info["referenceTicksB"]==String(paired.checks.recordsB[i].reference))
                    for row in intervals {
                        let key=String(row.first)+"_"+String(row.last)
                        precondition(info["intervalA"+key]==String(row.ticksA))
                        precondition(info["intervalB"+key]==String(row.ticksB))
                        precondition(info["intervalDelta"+key]==String(row.deltaTicks))
                    }
                    groups+=frame.count
                    pages+=1
                }
            }
            precondition(groups==FullAnalogRecord.groups)
        }
        rejected {_=try item.selecting("AB"+String(slots+1))}
        rejected {_=try item.frame(page:1,estimateMV:true)}
        print("Shared train \(slots) · \(pages) pages · \(intervals.count) intervals · B front and A TDC verified")
    }

    private static func inspectFixedTrain(_ path:String) throws {
        let item=try SD200Recording.open(URL(fileURLWithPath:path))
        guard case .joint(let pair,0)=item, pair.header.source.fixedInput,
              let levels=pair.pairedLevels,levels.count==2,
              let threshold=levels[0].comparator,levels[1].comparator==nil,
              let list=SD200TriggerList(item) else {throw PairedAnalogFile.invalid}
        let slots=pair.header.source.slots,intervals=pair.checks.spacings
        precondition([4,8,16].contains(slots) && item.hasScale && item.pages==22)
        precondition(item.sections==(1...slots).map({"AB"+String($0)}))
        precondition(intervals.count==slots*(slots-1)/2 && intervals.allSatisfy({$0.deltaTicks.magnitude<=1}))
        precondition(list.events.count==slots*2 && list.sections==item.sections)
        precondition(levels.allSatisfy({$0.slots.count==slots && !$0.voltageVerified}))
        var pages=0
        for (i,section) in item.sections.enumerated() {
            let chosen=try item.selecting(section)
            var groups=0,focusCount=0
            for n in 1...chosen.pages {
                try autoreleasepool {
                    let scaled=try chosen.frame(page:n,estimateMV:true)
                    let info=scaled.metadata.details
                    precondition(scaled.channels==ScopeFrame.jointLanes && groups==scaled.first)
                    precondition(info["perCardScale"]=="true" && info["voltageVerified"]=="false")
                    precondition(info["intervalLast"]==String(slots) && info["relativeDelayVerified"]=="false")
                    precondition(info["sharedTrigger"]=="true" && info["triggerLine"]=="PXI_Trig0")
                    precondition(info["referenceSource"]=="hardwareEdge" && info["armCount"]=="1")
                    precondition(info["inputSource"]=="sharedAnalogInput" && info["tableEdgeMV"]==String(threshold.activeMV))
                    let limit=pair.header.source.sharedDeadline
                    precondition(info["edgeWaitLimitUS"]==(limit == .standard ? nil:String(limit.us)))
                    precondition(info["edgePollIntervalUS"]==(limit == .standard ? nil:String(limit.period)))
                    precondition(info["tableRearmMV"]==String(threshold.rearmMV))
                    precondition(info["referenceTicksA"]==String(pair.checks.recordsA[i].reference))
                    precondition(info["referenceTicksB"]==String(pair.checks.recordsB[i].reference))
                    precondition(info["listenerSetupUS"]==String(pair.header.source.b.words[85]&0xffffffff))
                    let at=chosen.pretriggerGroups-groups
                    precondition(info["referenceIndex"]==String(at))
                    if (0..<scaled.count).contains(at) {
                        precondition(n==chosen.focus)
                        focusCount+=1
                    }
                    let raw=try chosen.frame(page:n,estimateMV:false)
                    precondition(chosen.stepMarks(in:raw).isEmpty)
                    for lane in 0..<8 {
                        // In this full-rate layout adjacent columns are the
                        // two interleaved conversions of one nominal input.
                        let levels=levels[lane/4],scale=levels.scales[(lane%4)/2]
                        precondition(scale.columns.contains(lane%4))
                        let key=lane<4 ? "A":"B"
                        precondition(info["tableSHA256"+key]==levels.tableSHA256)
                        precondition(info["dataSHA256"+key]==levels.slots[i].dataSHA256)
                        let name=ScopeFrame.jointLanes[lane]
                        guard let codes=raw.values[name],let values=scaled.values[name],
                              codes.count==scaled.count,values.count==scaled.count else {throw PairedAnalogFile.invalid}
                        for k in [0,scaled.count/2,scaled.count-1] {
                            let mv=codes[k]*scale.mvPerCode+scale.zeroMV
                            precondition(abs(mv-values[k])<1e-9)
                        }
                    }
                    for row in intervals {
                        let key=String(row.first)+"_"+String(row.last)
                        precondition(info["intervalDelta"+key]==String(row.deltaTicks))
                    }
                    groups+=scaled.count
                    pages+=1
                }
            }
            precondition(groups==FullAnalogRecord.groups && focusCount==1)
        }
        rejected {_=try item.selecting("AB"+String(slots+1))}
        print("Shared input \(slots) · \(pages) calibrated pages · \(intervals.count) intervals · comparator on A, receiver on B")
    }

    // Keep full integrity verification on open/export. Page timing is
    // observational, so a busy build host cannot produce a false failure.
    private static func pageTimings(_ name:String,_ slots:Int,_ size:Int,
                                    slow:(Int,Int)throws->(Int,[[Int16]]),
                                    fast:(Int,Int)throws->(Int,[[Int16]])) throws {
        precondition(slots>=1 && slots<=16)
        var baseline:UInt64=0,display:UInt64=0
        let last=FullAnalogFile.pages
        for (n,i) in [(1,0),(last,slots-1),(last/2,slots/2),(last-1,0),(last,slots-1)] {
            let t0=DispatchTime.now().uptimeNanoseconds
            let raw=try slow(n,i)
            let t1=DispatchTime.now().uptimeNanoseconds
            let shown=try fast(n,i)
            let t2=DispatchTime.now().uptimeNanoseconds
            precondition(raw.0==shown.0 && raw.1==shown.1)
            baseline+=t1-t0
            display+=t2-t1
        }
        rejected {_=try fast(0,0)}
        rejected {_=try fast(last+1,0)}
        rejected {_=try fast(1,-1)}
        rejected {_=try fast(1,slots)}
        print("Page check",name,slots,size,"bytes, 5 pages identical, digest",baseline,"ns, display",display,"ns")
    }

    private static func pageTimings<S:FullCaptureSource>(_ item:FullCaptureFile<S>) throws {
        let size=try FullRecordInput(item.url).count
        try pageTimings(item.url.pathExtension,item.records.count,size,slow:{ n,i in
            let x=try item.page(n,slot:i)
            return (x.first,x.columns)
        },fast:{ n,i in
            let x=try item.displayPage(n,slot:i)
            return (x.first,x.columns)
        })
    }

    private static func pageTimings(_ url:URL) throws {
        switch try SD200Recording.open(url) {
        case .joint(let f,_):
            try pageTimings(url.pathExtension,f.checks.recordsA.count,FullRecordInput(f.url).count,slow:{ n,i in
                let x=try f.page(n,slot:i)
                return (x.first,x.columns)
            },fast:{ n,i in
                let x=try f.displayPage(n,slot:i)
                return (x.first,x.columns)
            })
        case .input(let f,_):try pageTimings(f)
        case .fast(let f,_):try pageTimings(f)
        case .returnStep(let f,_):try pageTimings(f)
        case .burst(let f,_):try pageTimings(f)
        case .manual(let f,_):try pageTimings(f)
        case .passive(let f,_):try pageTimings(f)
        default:throw SD200Recording.invalid
        }
    }

    /// Only modify a private copy of a synthetic pair. A late edit far
    /// outside the requested display page must invalidate the view.
    private static func changeTests(_ original:URL) throws {
        let fm=FileManager.default
        let base=fm.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:base,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:base)}
        let url=base.appendingPathComponent("Copy.pxjoint")
        try fm.copyItem(at:original,to:url)
        let f=try PairedAnalogFile.open(url)
        let observed=try FullRecordInput(url).identity
        let initial=try FullRecordInput(original).identity
        guard f.header.source.source=="fixture",observed.inode != initial.inode || observed.device != initial.device
        else {throw PairedAnalogFile.invalid}
        let copy=base.appendingPathComponent("Swap.pxjoint")
        try fm.copyItem(at:url,to:copy)
        let last=f.checks.recordsA.count-1
        let ref=try f.displayPage(1,slot:0)
        try f.withVerifiedPages {page in
            let kept=try page(1,0)
            precondition(kept.columns==ref.columns && kept.first==ref.first)
            rejected {_=try page(0,0)}
            rejected {_=try page(1,last+1)}
        }
        let date=try fm.attributesOfItem(atPath:url.path)[.modificationDate] as! Date
        func flip() throws {
            let h=try FileHandle(forUpdating:url)
            defer {try? h.close()}
            let at=UInt64(observed.size)-1
            try h.seek(toOffset:at)
            guard let old=try h.read(upToCount:1)?.first else {throw PairedAnalogFile.invalid}
            try h.seek(toOffset:at)
            try h.write(contentsOf:Data([old^1]))
            try h.synchronize()
            try fm.setAttributes([.modificationDate:date],ofItemAtPath:url.path)
        }
        var changed=false
        rejected {
            try f.withVerifiedPages {page in
                _=try page(1,0)
                try flip()
                changed=true
            }
        }
        precondition(changed)
        rejected {_=try f.displayPage(1,slot:0)}
        rejected {_=try f.page(1,slot:0)}
        try fm.removeItem(at:url)
        try fm.moveItem(at:copy,to:url)
        // An identical replacement is a different view. Reopening
        // validates the replacement's complete contents before use.
        rejected {_=try f.displayPage(1,slot:0)}
        let fresh=try PairedAnalogFile.open(url)
        let again=try fresh.displayPage(1,slot:0)
        precondition(again.columns==ref.columns)
        var swapped=false
        let stable=try FullRecordInput(url).identity
        rejected {
            _=try FullRecordInput.display(url,identity:stable) {
                try fm.moveItem(at:url,to:copy)
                try fm.createSymbolicLink(at:url,withDestinationURL:copy)
                swapped=true
                return 1
            }
        }
        precondition(swapped)
        rejected {_=try fresh.displayPage(1,slot:0)}
        try fm.removeItem(at:url)
        rejected {_=try fresh.displayPage(1,slot:last)}
        let end=try FullRecordInput(original).identity
        precondition(end==initial)
        print("Verified pages rejected late mutation, replacement, path swap, symlink and missing file")
    }

    static func main() throws {
        if CommandLine.arguments.dropFirst().first=="--page-check" {
            guard CommandLine.arguments.count>=3 else {exit(2)}
            for name in CommandLine.arguments.dropFirst(2) {
                try autoreleasepool {try pageTimings(URL(fileURLWithPath:name))}
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--page-change-tests" {
            guard CommandLine.arguments.count==3 else {exit(2)}
            try changeTests(URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        if CommandLine.arguments.dropFirst().first=="--input-trains" {
            guard CommandLine.arguments.count>=3 else {exit(2)}
            for path in CommandLine.arguments.dropFirst(2) {
                try autoreleasepool {try inspectFixedTrain(path)}
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--joint-series" {
            try inspectSeries(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        if CommandLine.arguments.dropFirst().first=="--joint-trains" {
            guard CommandLine.arguments.count>=3 else {exit(2)}
            for path in CommandLine.arguments.dropFirst(2) {
                try autoreleasepool {try inspectTrain(path)}
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--short-choices" {
            guard CommandLine.arguments.count>=3 else {exit(2)}
            for path in CommandLine.arguments.dropFirst(2) {
                let source=try SD200Recording.open(URL(fileURLWithPath:path))
                guard case .edge(let file,0)=source else {throw AnalogCapture.invalid}
                let c=file.capture
                for section in source.sections {
                    let item=try source.selecting(section)
                    let frame=try item.frame(page:1)
                    guard let guide=item.hardwareGuide(in:frame) else { throw SD200Recording.invalid }
                    let info=frame.metadata.details
                    precondition(guide.input==c.card+String(c.trigger.input) && guide.rising==c.trigger.rising)
                    precondition(info["triggerLevelMV"]==String(c.trigger.levelMV) &&
                                 info["triggerChoice"]==c.edge.shortChoice.map { String($0.key) })
                    checkDelay(info,c.table,1250)
                    guard case .edge(_,let slot)=item,let point=item.analogReading?.point else {throw SD200Recording.invalid}
                    let step=file.steps[slot],marks=item.stepMarks(in:frame)
                    precondition(info["activeThresholdCodes"]==String(step.activeCode) && info["edgeAverageGroups"]=="4")
                    precondition(step.lanes.map({ $0.column })==[c.trigger.input,c.trigger.input+2])
                    var total=0
                    for lane in step.lanes {
                        let column=lane.column
                        let choices:[(SD200Recording.StepMark.Kind,Double?,Double)]=[
                            (.start,lane.startGroups,lane.before+0.1*lane.delta),
                            (.half,lane.halfGroups,lane.before+lane.delta/2),
                            (.threshold,lane.levelGroups,step.activeCode),
                            (.finish,lane.finishGroups,lane.before+0.9*lane.delta)]
                        precondition(info["thresholdGroupsColumn"+String(column)]==lane.levelGroups.map { String($0) })
                        for (kind,location,code) in choices {
                            let found=marks.filter { $0.column==column && $0.kind==kind }
                            guard let location else { precondition(found.isEmpty);continue }
                            precondition(found.count==1)
                            let mark=found[0]
                            precondition(mark.channel==ScopeFrame.laneNames[column])
                            precondition(mark.index==1024+location && abs(mark.code-code)<1e-8)
                            precondition(abs(mark.relativeGroups-location+point.groupFraction)<1e-8)
                            precondition(abs(mark.relativeGroups-mark.index+guide.edge)<1e-8)
                            total+=1
                        }
                    }
                    precondition(total==marks.count && total>=2)
                    for field in ["activeThresholdCodes","analogEdge","triggerLevelMV","triggerChoice","referenceIndex","tdcGroupNumerator","sha256"] {
                        var meta=frame.metadata
                        meta.details[field]="corrupt"
                        let changed=try ScopeFrame(channels:frame.channels,values:frame.values,unit:frame.unit,
                            startS:frame.startS,intervalS:frame.intervalS,source:frame.source,first:frame.first,metadata:meta)
                        precondition(item.stepMarks(in:changed).isEmpty)
                    }
                    try nominalCheck(item,1,frame)
                }
                print("Short reference",c.card,c.trigger.key,source.sections)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--front-output" {
            guard CommandLine.arguments.count==3 else {exit(2)}
            do {
                let url=URL(fileURLWithPath:CommandLine.arguments[2])
                let r=try SD200Recording.frontDetail(at:url)
                FileHandle.standardOutput.write(try JSONEncoder().encode(r))
            } catch {exit(2)}
            return
        }
        try stopReports()
        if CommandLine.arguments.dropFirst().first=="--gated-streams" {
            let args=CommandLine.arguments
            precondition(args.count==4 || (args.count==5 && ["--level","--held","--loaded","--step"].contains(args[4])))
            try gatedStreams(URL(fileURLWithPath:args[2]),URL(fileURLWithPath:args[3]),relative:args.count==5 && args.last != "--step",held:args.last=="--held",
                             loaded:args.last=="--loaded",stepped:args.last=="--step")
            return
        }
        if CommandLine.arguments.dropFirst().first=="--start-streams" {
            precondition(CommandLine.arguments.count>=3)
            for path in CommandLine.arguments.dropFirst(2) {
                let item=try SD200Recording.open(URL(fileURLWithPath:path))
                guard case .duo(let pair,_,_,_,_)=item else {throw SD200Recording.invalid}
                let code=try pair.codeReport()
                let timing=try DuoClock(pair)
                precondition(code.index.timing.triggerShared && timing.triggerShared && !timing.phaseVerified)
                precondition(item.sections==["A","B"] && pair.index.format=="SD200U02")
                for section in item.sections {
                    let current=try item.selecting(section)
                    for page in Set([1,current.pages]) {
                        let frame=try current.frame(page:page)
                        let m=frame.metadata,fields=m.details
                        precondition(m.format=="SD200U02" && m.totalSamples==pair.index.groupsPerCard)
                        precondition(fields["card"]==section && fields["startRoute"]=="PXI_Trig0" &&
                            fields["startSource"]=="A" && fields["startPulses"]=="1" &&
                            fields["phaseVerified"]=="false" && fields["sharedTrigger"]=="true" &&
                            fields["independentOrigins"]=="true" && frame.unit=="code")
                        try nominalCheck(current,page,frame)
                    }
                }
                print("SD200 start replay",pair.index.groupsPerCard,"groups/card",pair.index.fronts?.count ?? 0,"fronts")
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--turn-counts" {
            precondition(CommandLine.arguments.count>=3)
            for path in CommandLine.arguments.dropFirst(2) {
                let source=try SD200Recording.open(URL(fileURLWithPath:path))
                for section in source.sections {
                    let item=try source.selecting(section)
                    guard let file=item.streamFile, file.report.circular else {throw SD200Recording.invalid}
                    let turns=file.report.slotRollovers
                    let groups=file.report.groups
                    precondition(turns>0 && turns<=5 && item.pages==(groups+122879)/122880)
                    precondition(file.report.frames==groups/3840+3*turns)
                    var pages:Set<Int>=[1,item.pages]
                    for n in 1...turns {
                        let boundary=n*268435456/8/122880+1
                        for p in boundary-1...boundary+1 where p<=item.pages {pages.insert(p)}
                    }
                    for page in pages.sorted() {
                        let raw=try item.frame(page:page)
                        precondition(raw.first==(page-1)*122880)
                        precondition(raw.count==min(122880,groups-raw.first))
                        try nominalCheck(item,page,raw)
                    }
                    print("SD200 rollovers",file.report.card,turns,"logical",groups/3840,
                          "groups",groups,"checked pages",pages.count,"of",item.pages)
                }
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--driver-stops" {
            precondition([4,5].contains(CommandLine.arguments.count))
            for (i,path) in CommandLine.arguments.dropFirst(2).enumerated() {
                let state=try JSONDecoder().decode(InstrumentStatus.self,from:Data(contentsOf:URL(fileURLWithPath:path)))
                let reports=state.cards.compactMap(SD200StopReport.init)
                precondition(reports.count==1)
                let failure=reports[0]
                if i==0 {
                    precondition(failure.version==183 && failure.kind == .stream && failure.card=="B" &&
                                 failure.counters["StreamCompleted"]==0 && failure.details.count==2)
                } else if i==2 {
                    precondition(failure.version==223 && failure.kind == .analogStart && failure.card=="A" &&
                                 failure.counters["ComparatorObserved"]==0x47 && failure.details.count==4)
                } else {
                    precondition(failure.version==185 && failure.kind == .comparator && failure.card=="A" &&
                                 failure.counters["InputRecords"]==4 && failure.counters["InputEventBytes"]==160 &&
                                 failure.counters["InputRestored"]==0 && failure.details.count==3)
                }
                print(failure.headline,failure.details)
            }
            return
        }
        operationMenu()
        checkpointTests()
        if CommandLine.arguments.dropFirst().first=="--burst" {
            precondition((3...4).contains(CommandLine.arguments.count))
            for name in CommandLine.arguments.dropFirst(2) {
                let url=URL(fileURLWithPath:name)
                let item=try SD200Recording.open(url)
                guard case .burst(let file,0)=item,let timeline=SD200EdgeTimeline(file:file),
                      let triggers=SD200TriggerList(item) else {preconditionFailure()}
                let card=file.source.card
                let n=file.records.count
                precondition([4,8,16].contains(n) && item.sections==(1...n).map{card+String($0)} && item.pages==22 &&
                             timeline.points.count==6*n-2 && timeline.points.allSatisfy({$0.matches && $0.total==n}))
                guard let ranges=BurstRanges(file) else {preconditionFailure()}
                if file.source.table.version>=254 {
                    guard let setting=ranges.frontSetting else {preconditionFailure()}
                    precondition(setting.rangeMV==timeline.rangeMV &&
                                 setting.bandwidthMHz==file.source.front.preset?.bandMHz &&
                                 setting.equivalentRequestsMV.contains(file.source.trigger.levelMV))
                } else {
                    precondition(ranges.frontSetting==nil)
                }
                precondition(ranges.records==n && ranges.card==card && ranges.blockGroups==16 &&
                             !ranges.calibrated && !ranges.physicalChannelsVerified && !ranges.timebaseVerified)
                for (i,field) in ranges.columns.enumerated() {
                    precondition(field.column==2*file.source.trigger.input+i && field.equivalentMV.valid==n)
                    let unavailable=file.edges.indices.filter { file.edges[$0]?.lanes[i].levelGroups==nil }
                    precondition(field.thresholdMinusReference.missing==unavailable.map{$0+1})
                }
                let validPairs=file.edges.compactMap { edge -> Double? in
                    guard let a=edge?.lanes[0].levelGroups,let b=edge?.lanes[1].levelGroups else {return nil}
                    return b-a
                }
                let differences=ranges.secondMinusFirstThresholdGroups
                precondition(differences.valid==validPairs.count)
                if validPairs.count>1 {
                    precondition(differences.minimum?.value==validPairs.min() && differences.maximum?.value==validPairs.max())
                } else {precondition(differences.spread==nil)}
                let intermediate=(1..<n).flatMap{Array(repeating:$0,count:6)}
                precondition(timeline.points.map(\.completed)==[0,0,0]+intermediate+[n])
                let mv=Double(timeline.rangeMV)
                let fraction=mv==2000 ? 0.0275:mv==5000 ? 0.05:0.0625
                precondition(timeline.rangeMV==file.source.front.preset?.rangeMV &&
                             abs(timeline.points[3].biasMV)==mv/8 &&
                             abs(timeline.points[5].biasMV)==mv*fraction)
                precondition(triggers.events.map(\.reference)==file.records.map(\.reference))
                try triggers.csv().write(to:url.appendingPathExtension("csv"),atomically:false,encoding:.utf8)
                try triggerListTests(item,visit:true)
                rejected {_=try item.selecting(card+String(n+1))}
                rejected {_=try item.frame(page:item.focus,estimateMV:true)}
                for (i,key) in item.sections.enumerated() {
                    let r=try item.selecting(key)
                    precondition(r.section==key && r.analogReading?.slot==i+1 && r.internalStep != nil)
                    let f=try r.frame(page:r.focus,nominalClock:true,tdcOrigin:true,stepView:true)
                    let info=f.metadata.details
                    precondition(info["internalStimulus"]=="offset" && info["triggerSource"]=="analogComparator" &&
                                 info["referenceTicks"]==String(file.records[i].reference) &&
                                 info["referenceCount"]==String(n) && info["triggerLevelMV"]==String(file.source.trigger.levelMV) &&
                                 info["triggerPreset"]==String(file.source.trigger.levelMV)+"mV" &&
                                 info["triggerChoice"]==String(file.source.trigger.key) &&
                                 info["analogEdge"]==(file.source.trigger.rising ? "rising":"falling") &&
                                 info["triggerInput"]==card+String(file.source.trigger.input))
                    precondition(r.hardwareGuide(in:f) != nil)
                    let pairs=try r.frame(page:1,previewPairs:true)
                    precondition(!pairs.nominalClock)
                    _=try r.frame(page:r.pages)
                }
            }
            return
        }
        if let mode=CommandLine.arguments.dropFirst().first,["--shared-trigger-list","--four-input-list"].contains(mode) {
            precondition(CommandLine.arguments.count==3)
            let url=URL(fileURLWithPath:CommandLine.arguments[2])
            let item=try SD200Recording.open(url)
            guard case .joint(let file,0)=item,
                  [4,8,16].contains(file.header.source.slots),
                  file.header.source.sharedBurst==(mode=="--shared-trigger-list"),
                  file.header.source.fixedInput==(mode=="--four-input-list"),
                  let triggers=SD200TriggerList(item),triggers.paired,
                  triggers.events.count==2*file.header.source.slots else {throw PairedAnalogFile.invalid}
            try triggerListTests(item,visit:true)
            if file.header.source.sharedBurst {
                guard let trigger=file.checks.burstTrigger,let trace=SD200EdgeTimeline(shared:file),
                      let ranges=BurstRanges(file) else {throw PairedAnalogFile.invalid}
                precondition(trace.trigger==trigger && ranges.input==trigger.input && ranges.rising==trigger.rising &&
                             ranges.levelMV==trigger.levelMV && ranges.records==file.header.source.slots)
                let info=try item.frame(page:1,estimateMV:false).metadata.details
                precondition(info["triggerInput"]=="A"+String(trigger.input) && info["triggerChoice"]==String(trigger.key) &&
                             info["analogEdge"]==(trigger.rising ? "rising":"falling") &&
                             info["triggerLevelMV"]==SenseChoice.text(mv:Double(trigger.levelMV)))
            }
            try Data(triggers.csv().utf8).write(to:url.appendingPathExtension("csv"),options:.withoutOverwriting)
            return
        }
        if CommandLine.arguments.dropFirst().first=="--stream-front-files" {
            precondition(CommandLine.arguments.count>=3)
            for path in CommandLine.arguments.dropFirst(2) {try savedStreamTests(URL(fileURLWithPath:path))}
            return
        }
        if CommandLine.arguments.dropFirst().first=="--saved-front" {
            precondition(CommandLine.arguments.count>=3)
            for path in CommandLine.arguments.dropFirst(2) {
                let url=URL(fileURLWithPath:path)
                let item=try SD200Recording.open(url)
                try savedFrontTests(item)
                if let d=item.recordedFronts {
                    let read=try SD200Recording.frontDetail(at:url)
                    precondition(read==d)
                    print("Front-end replay",url.lastPathComponent,d.origin,d.cards.map(\.card),item.sections.count)
                } else {
                    rejected { _=try SD200Recording.frontDetail(at:url) }
                    print("No seven frames",url.pathExtension)
                }
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--archive-evidence" {
            try archiveEvidence(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        if CommandLine.arguments.dropFirst().first=="--record-arrays" {
            precondition(CommandLine.arguments.count>=3)
            try recordArrayTests(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        if CommandLine.arguments.dropFirst().first=="--trigger-list" {
            precondition(CommandLine.arguments.count>=3)
            for path in CommandLine.arguments.dropFirst(2) {
                try triggerListTests(SD200Recording.open(URL(fileURLWithPath:path)),visit:true)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--clock-views" {
            var switched=0,plain=0,other=0
            for path in CommandLine.arguments.dropFirst(2) {
                try autoreleasepool {
                    let item=try SD200Recording.open(URL(fileURLWithPath:path))
                    guard let file=item.streamFile else {throw SD200Recording.invalid}
                    let r=file.report
                    let independent=r.probeVersion>=228 && r.front != nil && r.pairedArm==nil &&
                        r.sharedStart==nil && !r.circular && r.stimulus==nil &&
                        [1,2,12,8,60,16,120,40,300].contains(r.seconds)
                    let selected=independent || [5,6,9,15].contains(r.seconds)
                    let raw=try item.frame(page:1,nominalClock:true)
                    let d=raw.metadata.details
                    let paired=selected || [750,1250,6250].contains(r.divisor)
                    precondition(r.checkedInputClock==selected && item.supportsStreamMean==paired)
                    precondition(!item.supportsPairs && !file.levels.physicalChannelsVerified)
                    precondition(raw.intervalS==Double(r.divisor)/1.25e9 && d["divisor"]==String(r.divisor))
                    if selected {
                        precondition(d["streamInputLayout"]=="02_13" && d["inputClockRestored"]=="true" &&
                                     d["inputClockReadback"]==String(0x02000000 | r.divisor) && d["voltageVerified"]=="false")
                        switched+=1
                    } else {
                        precondition(d["inputClockRestored"]==nil && d["inputClockReadback"]==nil)
                        if paired {plain+=1}
                        else {precondition(d["streamInputLayout"]=="unknown" && !item.hasScale);other+=1}
                    }
                    try streamMeanTests(item,whole:false)
                }
            }
            precondition(switched>=21 && plain>=3 && other>0)
            print("SD200 clock views:",switched,"switched,",plain,"default,",other,"unpaired")
            return
        }
        if CommandLine.arguments.dropFirst().first=="--stream-map" {
            for name in CommandLine.arguments.dropFirst(2) {
                let item=try SD200Recording.open(URL(fileURLWithPath:name))
                for section in item.sections {
                    let card=try item.selecting(section)
                    try mapTests(card)
                    guard let file=card.streamFile else {throw SD200Recording.invalid}
                    print("Stream map",section,file.report.divisor,file.pages,file.overview.boundaryPages)
                }
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--stream-arrays" {
            try streamArrayTests(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        if CommandLine.arguments.dropFirst().first=="--stream-pairs" {
            precondition(CommandLine.arguments.count>=3)
            for path in CommandLine.arguments.dropFirst(2) {
                let item=try SD200Recording.open(URL(fileURLWithPath:path))
                try streamPairTests(item,whole:true)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--stream-means" {
            precondition(CommandLine.arguments.count>=3)
            for path in CommandLine.arguments.dropFirst(2) {
                let item=try SD200Recording.open(URL(fileURLWithPath:path))
                try streamMeanTests(item,whole:true)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first=="--history" {
            try history(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        if CommandLine.arguments.dropFirst().first=="--reject-history" {
            let urls=CommandLine.arguments.dropFirst(2).map { URL(fileURLWithPath:$0) }
            precondition(urls.count==2)
            for url in urls { _=try FullAnalogFile.open(url) }
            rejected { _=try SD200FastHistory.open(urls) }
            print("Rejected incompatible full-rate session files")
            return
        }
        for name in ["A","B"] {
            for key in ["calibration-cache",CalibrationHistory.cache,AnalogCapture.cache,TomicTrimReport.cache,BurstReport.cache]+AnalogTest.allCases.map(\.cacheCommand) {
                precondition(SD200Plan.acceptsCache([key,name]))
                precondition(!SD200Plan.acceptsCache([key,name,"file"]))
                precondition(!SD200Plan.acceptsCache([key,"C"]))
            }
            for cmd in [AnalogCapture.command(name),TomicTrimReport.command(name),"single-a","activate","calibration-a-once","dma-wave"] {
                precondition(!SD200Plan.acceptsCache([cmd,name]))
            }
        }
        precondition(!SD200Plan.acceptsCache([]))
        #if PXIE_NATIVE_DESK
        try nativeTests()
        #endif
        let version = SD200Target.versionNumber
        let cold = ["PCICommand": 0, "IDStatus": 1, "ProbeVersion": version, "ConfigStatus": 1,
                    "BAR0Bytes": 262144, "LinkStatus": 4161]
        var ready = cold
        ready.merge([
            "ConfigStatus": 32, "ADCIdentifier": 0x41c, "AlignADC": 0x8e0, "PatternMatched": 1,
            "PatternRestored": 1, "PatternCount": 96, "PatternFailure": 0, "Recheck": 2,
            "RecheckRestored": 1, "MapFailure": 0, "MapRestored": 1, "MapReady": 1, "MapPrepared": 4,
            "MapCompleted": 4, "MapReads": 42, "LinkFailure": 0, "LinkReady": 1, "LinkRestored": 1,
            "LinkPrepared": 3, "LinkCompleted": 3, "LinkStopped": 65535, "LinkFlags": 0xeff, "LinkWrites": 57,
            "LinkEvidence": 562, "StampFailure": 0, "StampReady": 1, "StampRestored": 1, "StampPrepared": 3,
            "StampCompleted": 3, "StampStopped": 65535, "StampFlags": 30687, "StampReads": 338,
            "StampWrites": 81, "StampBytes": 16, "StampRoute": 1, "StampDMA": 0xeff, "StampEvidence": 562
        ], uniquingKeysWith: { _, new in new })

        func status(_ p: [String: Int], id: UInt64 = 0xa, other: [String: Int]? = nil, otherID: UInt64 = 11) -> InstrumentStatus {
            InstrumentStatus(cards: [
                .init(registryID: id, port: 2, bdf: "7:0:0", probe: p),
                .init(registryID: otherID, port: 3, bdf: "6:0:0", probe: other ?? p)
            ], errors: [], probeOK: true, capabilitiesOK: true, adcAlignmentOK: true)
        }
        let initial = try SD200Target(status(cold))
        let normal = try SD200Target(status(ready))
        let folder = URL(fileURLWithPath: "/tmp/SD200 sample", isDirectory: true)
        let pinned=SD200Continuation(cards:normal.cards,folder:folder)
        let playback=folder.appendingPathComponent("other")
        precondition(pinned.destination(for:normal,fallback:playback)==folder)
        precondition(pinned.destination(for:initial,fallback:playback)==playback)
        precondition(pinned.destination(for:initial,fallback:nil)==nil)
        precondition(initial.actions(seconds: 4) == [.prepare])
        let start = try SD200Plan(target: initial, action: .prepare).arguments(before: status(cold), folder: folder)
        precondition(start == ["prepare-disconnected", "0xa", "0xb", folder.path])
        let a = SD200Action.calibration("A"), b = SD200Action.calibration("B")
        let firstRead = try SD200Plan(target: normal, action: a).arguments(before: status(ready), folder: folder)
        precondition(firstRead == ["calibration-a-once","0xa"] && !ScopeHost.accepts(firstRead))
        var read = ready
        read.merge(["CalFailure":0,"CalReady":1,"CalCount":28672,"CalMatched":63,"CalChanges":8,
                    "CalBase":8192,"CalRestored":1,"CalUniform":0]) { _,new in new }
        let one = try SD200Target(status(read,other:ready))
        precondition(one.tables == 1 && one.actions(seconds:4) == [b])
        let nextRead = try SD200Plan(target:one,action:b).arguments(before:status(read,other:ready),folder:folder)
        precondition(nextRead == ["calibration-b-once","0xb"] && !ScopeHost.accepts(nextRead))
        let two = try SD200Target(status(read))
        let fa = SD200Action.analog(.front,"A"), fb = SD200Action.analog(.front,"B")
        let ea = SD200Action.analog(.edge,"A"), eb = SD200Action.analog(.edge,"B")
        let ta=SD200Action.trim("A"), tb=SD200Action.trim("B")
        precondition(two.tables==2 && two.adjusted==0 && two.actions(seconds:0)==[ta,.tick("A"),.tick("A",.tone),.launch,fa,.shared,.independent(1)])
        do {
            let plan=SD200Plan(target:two,action:.launch)
            let args=try plan.arguments(before:status(read),folder:folder)
            precondition(args==["start-pair-disconnected","0xa","0xb"] && !ScopeHost.accepts(args))
            precondition(!SD200Plan.acceptsCache(args) && SD200Plan.acceptsCache(["start-pair-cache","AB"]))
            precondition(!SD200Plan.acceptsCache(["start-pair-cache","A"]) && !ScopeHost.accepts(["start-pair-cache","AB"]))
            rejected { _=try plan.arguments(before:status(read,other:ready),folder:folder) }
            rejected { _=try SD200Plan(target:two,action:.launch,rangeMV:1000).arguments(before:status(read),folder:folder) }
            var pins=["LaunchReady":1,"LaunchStage":10,"LaunchFailure":0,"LaunchAt":0,"LaunchObserved":0,
                "LaunchSource":1,"LaunchBefore":2,"LaunchSelected":3,"LaunchReleased":0x3c076,"LaunchEcho":0,
                "LaunchDriven":1,"LaunchDisabled":1,"LaunchPulsed":1,"LaunchPins":127,"LaunchQuiet":3,
                "LaunchProgress":3,"LaunchGates":5,"LaunchPolls":21,"LaunchSeen":40,"LaunchFinal":1,
                "LaunchFlags":0x7c7f,"LaunchRaw":32768,"LaunchReads":182,"LaunchWrites":120,"LaunchElapsed":16192]
            if version>=233 {pins["LaunchAfterSetup"]=0x3c076}
            if version>=241 {pins["LaunchConfirm"]=pins["LaunchSelected"]}
            let sent=read.merging(pins){_,v in v}
            let listen=sent.merging(["LaunchSource":0,"LaunchDriven":0,"LaunchDisabled":0,"LaunchPulsed":0,"LaunchGates":3]){_,v in v}
            let tested=try SD200Target(status(sent,other:listen))
            precondition(tested.actions(seconds:0).isEmpty)
            rejected { _=try plan.arguments(before:status(sent,other:listen),folder:folder) }
            rejected { _=try SD200Target(status(sent,other:read)) }
            rejected { _=try SD200Target(status(listen,other:sent)) }
            for key in pins.keys {
                var invalid=listen
                invalid.removeValue(forKey:key)
                rejected { _=try SD200Target(status(sent,other:invalid)) }
            }
            #if PXIE_NATIVE_DESK
            let native=["desk-start-pair-disconnected","0xa","0xb"]
            try SD200LaunchRequest.validate(native,target:two)
            rejected { try SD200LaunchRequest.validate(native,target:tested) }
            rejected { try SD200LaunchRequest.validate(native,target:one) }
            rejected { try SD200LaunchRequest.validate([native[0],"0xb","0xa"],target:two) }
            rejected { try SD200LaunchRequest.validate(native+["0"],target:two) }
            #endif
        }
        do {
            let start=SD200Plan(target:two,action:.tick("A"))
            let args=try start.arguments(before:status(read),folder:folder)
            precondition(args==["tick-disconnected","A","0xa","0xb"] && !ScopeHost.accepts(args))
            precondition(SD200Plan.acceptsCache(["tick-cache","A"]) && !ScopeHost.accepts(["tick-cache","B"]))
            precondition(!SD200Plan.acceptsCache(args) && !SD200Plan.acceptsCache(["tick-cache","A","0"]))
            rejected { _=try SD200Plan(target:two,action:.tick("B")).arguments(before:status(read),folder:folder) }
            rejected { _=try SD200Plan(target:two,action:.tick("A"),rangeMV:1000).arguments(before:status(read),folder:folder) }
            let raw:[UInt64]=[UInt64(PXIeTickExpired)<<32|UInt64(PXIeStampAPI),10,0x300000002,0x3c07600000000,
                0x9b558000000418,0x136ab4000000812,0x1d200c000000c0c,0x4b4f00000c0f,
                0x2800000047,0x500000003,0xc0300000000,0xb80f2400b7be900,0x55e600007d7f,0xce000000cf,2,0x124020004]
            let info=try TickReport.decode(raw,card:"A",entry:10)
            var tone=raw
            tone[0]=UInt64(PXIeToneExpired)<<32|UInt64(PXIeStampAPI)
            tone[15]=0x133020004
            let listen=try TickReport.decode(tone,card:"A",entry:10)
            precondition(listen.receiver == .tone && info.receiver == .frequency)
            let sr=read.merging(listen.published){_,v in v}
            let waiting=try SD200Target(status(sr,other:read))
            let first=try SD200Plan(target:two,action:.tick("A",.tone)).arguments(before:status(read),folder:folder)
            precondition(first==["tone-disconnected","A","0xa","0xb"] && !ScopeHost.accepts(first))
            precondition(waiting.actions(seconds:4)==[.tick("B",.tone)])
            precondition(!SD200Plan.acceptsCache(first) && !ScopeHost.accepts(["desk-tone-disconnected","A","0xa","0xb"]))
            let second=try SD200Plan(target:waiting,action:.tick("B",.tone))
                .arguments(before:status(sr,other:read),folder:folder)
            precondition(second==["tone-disconnected","B","0xa","0xb"])
            rejected { _=try SD200Plan(target:waiting,action:.tick("B")).arguments(before:status(sr,other:read),folder:folder) }
            rejected { _=try SD200Plan(target:two,action:.tick("B",.tone)).arguments(before:status(read),folder:folder) }
            rejected { _=try SD200Plan(target:two,action:.tick("A",.tone),rangeMV:1000).arguments(before:status(read),folder:folder) }
            let stopped=read.merging(info.published){_,v in v}
            let half=try SD200Target(status(stopped,other:read))
            precondition(half.actions(seconds:4)==[.tick("B")])
            rejected { _=try SD200Target(status(stopped,other:sr)) }
            rejected { _=try SD200Plan(target:half,action:.tick("B",.tone)).arguments(before:status(stopped,other:read),folder:folder) }
            let next=try SD200Plan(target:half,action:.tick("B")).arguments(before:status(stopped,other:read),folder:folder)
            precondition(next==["tick-disconnected","B","0xa","0xb"])
            let done=try SD200Target(status(stopped))
            precondition(done.actions(seconds:4).isEmpty)
            rejected { _=try start.arguments(before:status(stopped,other:read),folder:folder) }
            rejected { _=try SD200Target(status(read,other:stopped)) }
            for key in info.published.keys {
                var corrupted=stopped
                corrupted.removeValue(forKey:key)
                rejected { _=try SD200Target(status(corrupted,other:read)) }
            }
            #if PXIE_NATIVE_DESK
            let initialTone=try SD200TickRequest(["desk-tone-disconnected","A","0xa","0xb"],target:two)
            let endingTone=try SD200TickRequest(["desk-tone-disconnected","B","0xa","0xb"],target:waiting)
            precondition(initialTone.name=="A" && endingTone.name=="B" && initialTone.receiver == .tone && endingTone.receiver == .tone)
            rejected { _=try SD200TickRequest(["desk-tone-disconnected","A","0xa","0xb","1"],target:two) }
            rejected { _=try SD200TickRequest(["desk-tone-disconnected","B","0xa","0xb"],target:half) }
            rejected { _=try SD200TickRequest(["desk-tick-disconnected","B","0xa","0xb"],target:waiting) }
            rejected { _=try SD200TickRequest(["desk-tone-disconnected","A","0xb","0xa"],target:two) }
            let request=try SD200TickRequest(["desk-tick-disconnected","B","0xa","0xb"],target:half)
            precondition(request.name=="B")
            rejected { _=try SD200TickRequest(["desk-tick-disconnected","A","0xb","0xa"],target:two) }
            #endif
        }
        for mv in [1000,2000,5000,10000] {
            let plan=SD200Plan(target:two,action:fa,rangeMV:mv)
            let args=try plan.arguments(before:status(read),folder:folder)
            precondition(args==["front-test-a-once","0xa",String(mv)] && !ScopeHost.accepts(args))
            rejected { _=try SD200Plan(target:two,action:ta,rangeMV:mv).arguments(before:status(read),folder:folder) }
        }
        for mv in [-1000,0,49,51,999,2001,4999,10001,Int.max] {
            rejected { _=try SD200Plan(target:two,action:fa,rangeMV:mv).arguments(before:status(read),folder:folder) }
        }
        let firstTrim=try SD200Plan(target:two,action:ta).arguments(before:status(read),folder:folder)
        precondition(firstTrim==["adc-trim-a-once","0xa"] && !ScopeHost.accepts(firstTrim))
        var adjusted=read
        let fields=["TrimStage":6,"TrimFailure":0,"TrimFlags":0x6003,"TrimAfter":15,
                    "TrimBefore":15,"TrimApplied":15,"TrimReady":1,"TrimRestored":1,
                    "TrimStatus":14,"TrimWrites":254]
        adjusted.merge(fields) { _,new in new }
        let afterA=try SD200Target(status(adjusted,other:read))
        precondition(afterA.adjusted==1 && afterA.actions(seconds:4)==[tb])
        let secondTrim=try SD200Plan(target:afterA,action:tb).arguments(before:status(adjusted,other:read),folder:folder)
        precondition(secondTrim==["adc-trim-b-once","0xb"] && !ScopeHost.accepts(secondTrim))
        rejected { _=try SD200Target(status(read,other:adjusted)) }
        let afterB=try SD200Target(status(adjusted))
        precondition(afterB.adjusted==2 && afterB.actions(seconds:4)==[fa])
        for (k,_) in fields {
            var bad=adjusted
            bad[k,default:0]^=1
            rejected { _=try SD200Target(status(bad)) }
            rejected { _=try SD200Target(status(adjusted,other:bad)) }
            bad[k]=nil
            rejected { _=try SD200Target(status(bad)) }
        }
        rejected { _=try SD200Plan(target:two,action:ta).arguments(before:status(adjusted),folder:folder) }
        rejected { _=try SD200Plan(target:afterA,action:fa).arguments(before:status(adjusted,other:read),folder:folder) }
        rejected { _=try SD200Plan(target:afterB,action:.shared).arguments(before:status(adjusted),folder:folder) }
        var front = read
        front.merge(["AnalogReady":1,"AnalogFailure":0,"AnalogFlags":0x4003,"AnalogReturned":1,
                     "AnalogStage":6,"AnalogFrames":7,"AnalogMask0":3,"AnalogMask1":12]) { _,v in v }
        rejected { _=try SD200Target(status(front)) }
        front["AnalogBandwidthMHz"]=20
        front["AnalogRangeMV"]=5001
        rejected { _=try SD200Target(status(front)) }
        for mv in [2000,5000,10000] {
            front["AnalogRangeMV"]=mv
            _=try SD200Target(status(front))
            precondition(!TomicProfile.allowsTestRange(mv,version:99))
            precondition(TomicProfile.allowsTestRange(mv,version:102)==(mv==10000))
        }
        front["AnalogRangeMV"]=1000
        do {
            func fleet(_ row:[String:Int]) -> [String:Int] {
                row.merging(["FleetProtocol":1,"LiveRefProtocol":Int(PXIeLiveRefVersion),
                             "LiveRefInFlight":0]) { _,v in v }
            }
            let idle=try SD200Target(status(fleet(ready)))
            _=try SD200AnalogSetup(target:idle,a:1000,b:1000)
            let table=read.filter { $0.key.hasPrefix("Cal") }
            var published=fleet(read).merging(ProbeCapabilities.calibration) { _,v in v }
            published.merge(["CableSectionUniform":0,"CableVoltageMask":0,"CableMapRevision":2]) { _,v in v }
            precondition(SD200Plan.calibrationMatches(before:fleet(ready),report:table,after:published))
            for key in ["LiveBusDMA","CableSectionUniform","LiveIOProtocol","LiveUnknown","FleetReadbackExit"] {
                var bad=published
                bad[key,default:0]+=1
                precondition(!SD200Plan.calibrationMatches(before:fleet(ready),report:table,after:bad))
            }
            let partial=try SD200Target(status(published,other:fleet(ready)))
            precondition(partial.actions(seconds:0)==[b])
            let resume=try SD200AnalogSetup(target:partial,a:1000,b:1000,resumeLive:true)
            let nextStep=try resume.plan()
            precondition(resume.completed==1 && nextStep.action==b)
            rejected { _=try SD200AnalogSetup(target:partial,a:1000,b:1000) }
            rejected { _=try SD200AnalogSetup(target:partial,a:1000,b:1000,bBand:300,resumeLive:true) }
            let trimmed=try SD200Target(status(fleet(adjusted)))
            precondition(trimmed.actions(seconds:0)==[fa] && !trimmed.livePairAvailable)
            var passive=published.merging(fields) {_,v in v}
            passive["PassiveLiveProtocol"]=1
            let connected=try SD200Target(status(passive))
            precondition(connected.passiveLive && connected.livePairAvailable && connected.frontTests==0)
            precondition(!connected.canDrivePFI("A") && !connected.canResumeBuffer)
            var pfi=passive
            pfi["PassivePFIProtocol"]=1
            let capable=try SD200Target(status(pfi))
            precondition(capable.canDrivePFI("A") && capable.canDrivePFI("B") && !capable.canResumeBuffer)
            let closedTrigger=pfi.merging([
                "PassiveTriggerProtocol":1,"LiveRefOrdinal":3,"LiveRefVerifiedThrough":3,"LiveRefEpoch":0,
                "LiveRefReady":1,"LiveRefRestored":1,"LiveRefRetained":0,"LiveRefFailure":0,"LiveRefTest":0,
                "LiveRefHold":1,"LiveRefBatch":1,"LiveRefAbandoned":0,"LiveRefFrontReleased":1,
                "LiveRefPinsReleased":1,"LiveBusRequest":0,"LiveClockKey":0]) {_,v in v}
            let identity=FleetBinding(switchID:1,controller:2,port:2,registryID:10,serviceID:3,bdf:"7:0:0")
            var settings=LiveRefSettings(id:identity,input:0,rising:true,steps:16,points:16384,hold:true,batch:true,quarter:2)
            precondition(settings.matchesFront(closedTrigger) && !settings.matchesFront(pfi))
            settings.io.clockOut=true
            precondition(!settings.matchesFront(closedTrigger))
            settings.io.clockOut=false
            let returned=try SD200Target(status(closedTrigger,other:pfi))
            precondition(returned.livePairAvailable && !returned.canDrivePFI("A") && returned.canDrivePFI("B"))
            let passiveLease=closedTrigger.merging(["PassivePFIAfterRef":1]) {_,v in v}
            let afterStop=try SD200Target(status(passiveLease,other:pfi))
            precondition(afterStop.livePairAvailable && afterStop.canDrivePFI("A") && afterStop.canDrivePFI("B"))
            precondition(!SD200Target.passivePFI(closedTrigger.merging(["PassivePFIAfterRef":2]) {_,v in v}))
            for key in ["LiveRefInFlight","LiveRefFrontReleased","LiveRefFailure","LiveRefPinsReleased","LiveRefVerifiedThrough","LiveRefAbandoned"] {
                var invalid=closedTrigger
                invalid[key]=invalid[key]==0 ? 1:0
                precondition(!SD200Target.passiveReady(invalid) && !settings.matchesFront(invalid))
            }
            let mismatched=try SD200Target(status(passive,other:pfi))
            precondition(!mismatched.canDrivePFI("B"))
            let mixed=try SD200Target(status(passive,other:fleet(adjusted)))
            precondition(!mixed.livePairAvailable)
            for key in ["AnalogFailure","LiveRefInFlight","TrimFailure","RollingRetained","InputReady"] {
                var invalid=passive
                invalid[key]=1
                precondition(!SD200Target.passiveReady(invalid))
            }
            let prepared=published.merging(front.merging(fields) { _,v in v }) { _,v in v }
            let live=try SD200Target(status(prepared))
            precondition(live.livePairAvailable)
            for (key,value) in [("LiveRefInFlight",1),("LiveRefProtocol",-1),
                                ("LiveRefOrdinal",1),("LiveRefFailure",0),("LiveUnknown",0)] {
                var busy=fleet(ready)
                busy[key]=value
                let blocked=try SD200Target(status(fleet(ready),other:busy))
                precondition(!blocked.actions(seconds:0).contains(a))
                var used=prepared
                used[key]=value
                precondition(!RingFront.prepared(used))
            }
        }
        for band in TomicFrontPreset.bands {
            for span in TomicProfile.testRanges {
                let plan=SD200Plan(target:afterB,action:fa,rangeMV:span,bandMHz:band)
                let args=try plan.arguments(before:status(adjusted),folder:folder)
                precondition(args==[AnalogTest.front.command("A"),"0xa",String(span),String(band)])
                var tested=front
                tested["AnalogRangeMV"]=span
                tested["AnalogBandwidthMHz"]=band
                tested.merge(fields) { _,v in v }
                let staged=try SD200Target(status(tested,other:adjusted))
                precondition(staged.frontTests==1)
            }
        }
        do {
            var row=front.merging(fields){_,v in v}
            row["AnalogBandwidthMHz"]=300
            let pair=try SD200Target(status(row))
            let preset=TomicFrontPreset(snapshot:row)!
            precondition(pair.version>=282 && preset.rangeMV==1000 && preset.bandMHz==300)
            #if PXIE_NATIVE_DESK
            if pair.version==292 {
                let base=["desk-p6139b-buffer","0xa","0xb"]
                let open=base+["1","open"]
                let blank=try SD200PassiveProbeRequest(open,target:pair)
                let shot=try blank.plan(pair,card:"A")
                precondition(shot.action == .manual("A") && !shot.pfi1 && shot.position == .zero &&
                             shot.localDepth == .two && shot.localRound==1)
                rejected { _=try blank.plan(pair,card:"B") }
                rejected { _=try SD200PassiveProbeRequest(open,target:initial) }
                rejected { _=try SD200PassiveProbeRequest(open,target:normal) }
                for bad in [[],base,base+["1"],base+["01","open"],base+["1","only-a0-10x"],
                    base+["2","only-a0-10x"],base+["1","p6139b-ch0"],open+["50r0"],open+["ac1"],
                    open+["--save"],["desk-pfi1-burst","0xa","0xb","1","open"],
                    [base[0],"0xb","0xa","1","open"],[base[0],"0xa","0xc","1","open"]] {
                    rejected { _=try SD200PassiveProbeRequest(bad,target:pair) }
                }
                for (field,value) in [("AnalogBandwidthMHz",20),("AnalogBandwidthMHz",175),
                                      ("AnalogRangeMV",500),("AnalogRangeMV",10000)] {
                    var wrong=row
                    wrong[field]=value
                    rejected { _=try SD200PassiveProbeRequest(open,target:SD200Target(status(row,other:wrong))) }
                    rejected { _=try SD200PassiveProbeRequest(open,target:SD200Target(status(wrong,other:row))) }
                }
                func after(_ n:Int,_ pos:TomicPosition = .zero)->[String:Int] {
                    if n==0 {return row}
                    let key=pos.localKey(preset:preset.field,version:pair.version)!
                    let publication=ManualReport.publication(key:key,range:1000,polls:8,elapsed:3000,
                                                              transfers:8,round:n,receiver:0x3c076)
                    return row.merging(publication){ _,new in new }
                }
                for n in 1...4 {
                    let state=try SD200Target(status(after(n-1)))
                    let args=base+[String(n),n==1 ? "open":"only-a0-10x"]
                    let request=try SD200PassiveProbeRequest(args,target:state)
                    let first=try request.plan(state,card:"A")
                    precondition(first.position == .zero && !first.pfi1 && first.localRound==n)
                    let midway=try SD200Target(status(after(n),other:after(n-1)))
                    let second=try request.plan(midway,card:"B")
                    precondition(second.position == .zero && !second.pfi1 && second.localRound==n)
                    rejected { _=try SD200PassiveProbeRequest(args,target:midway) }
                    rejected { _=try request.plan(midway,card:"A") }
                    rejected { _=try SD200PassiveProbeRequest(args,target:SD200Target(status(after(n)))) }
                    if n>1 {
                        for wiring in ["open","only-b0-10x","coax-ch0","p6139b-ch0","50r0"] {
                            rejected { _=try SD200PassiveProbeRequest(base+[String(n),wiring],target:state) }
                        }
                        for load in 1...3 {
                            let wrong=after(n-1,TomicPosition(0,0,loadMask:load)!)
                            rejected { _=try SD200PassiveProbeRequest(args,target:SD200Target(status(wrong))) }
                        }
                    }
                }
                print("P6139B receive only: disconnected baseline, fixed 1 Mohm A0, ordered pairs, no PFI")
            }
            #endif
            for mask in 0...3 {
                let pos=TomicPosition(0,0,loadMask:mask)!
                let key=pos.localKey(preset:preset.field,version:pair.version)!
                let one=SD200Plan(target:pair,action:.manual("A"),position:pos)
                let args=try one.arguments(before:status(row),folder:folder)
                precondition(args==[ManualReport.command,"A","0xa","0xb",folder.path]+pos.arguments)
                precondition(one.finitePreview()?.totalPages==8)
                func done(_ count:Int) -> [String:Int] {
                    let report=ManualReport.publication(key:key,range:1000,polls:8,elapsed:3000,
                                                        transfers:count,receiver:0x3c076)
                    return row.merging(report){_,v in v}
                }
                let a=done(8)
                rejected { _=try SD200Target(status(done(88),other:row)) }
                let next=try SD200Target(status(a,other:row))
                precondition(next.actions(seconds:4)==[.manual("B")])
                let two=SD200Plan(target:next,action:.manual("B"),position:pos)
                precondition(two.finitePreview()?.totalPages==8)
                let again=try SD200Target(status(a))
                precondition(again.actions(seconds:4)==[.manual("A")])
                let repeatPlan=SD200Plan(target:again,action:.manual("A"),position:pos)
                precondition(repeatPlan.finitePreview()?.totalPages==8)
                for name in ["InputPages","InputTransfers","InputFrames"] {
                    var torn=a
                    torn[name]=name=="InputPages" ? 106:1378
                    rejected { _=try SD200Target(status(torn,other:row)) }
                }
                rejected { _=try SD200Target(status(done(1378),other:row)) }
            }
            for pos in [TomicPosition(0,0,acMask:1)!,TomicPosition(-1,0)!,TomicPosition(0,2,loadMask:1)!] {
                let other=SD200Plan(target:pair,action:.manual("A"),position:pos)
                precondition(other.finitePreview()?.totalPages==InputDepth.two.pages)
            }
            let edge=SD200Plan(target:pair,action:.input("A"))
            precondition(edge.finitePreview()?.totalPages==InputDepth.two.pages)
            for d in [InputDepth.four,.eight,.sixteen] {
                let n=d.rawValue
                for mask in 0...3 {
                    let pos=TomicPosition(0,0,loadMask:mask)!
                    let key=pos.localKey(preset:preset.field,version:pair.version)!
                    let deeper=SD200Plan(target:pair,action:.manual("A"),position:pos,localDepth:d)
                    let args=try deeper.arguments(before:status(row),folder:folder)
                    precondition(args==[ManualReport.slotsCommand,"A","0xa","0xb",folder.path,"\(n)r"]+pos.arguments)
                    precondition(deeper.finitePreview()?.totalPages==n*45)
                    let fallback=SD200Plan(target:pair,action:.manual("A"),
                                           position:TomicPosition(0,0,acMask:1,loadMask:mask)!,localDepth:d)
                    precondition(fallback.finitePreview()?.totalPages==d.pages)
                    func result(_ count:Int)->[String:Int] {
                        let published=ManualReport.publication(key:key,range:1000,polls:4*n,
                                elapsed:d.localMinimumUS+1000,transfers:count,receiver:0x3c076,depth:d)
                        return row.merging(published){_,v in v}
                    }
                    for transfers in [n*60,n*60+2,n*63] {
                        let published=result(transfers)
                        precondition(published["InputPages"]==n*45 && published["InputFrames"]==n*60)
                        let other=try SD200Target(status(published,other:row))
                        precondition(other.actions(seconds:4)==[.manual("B")])
                        let b=SD200Plan(target:other,action:.manual("B"),position:pos,localDepth:d)
                        precondition(b.finitePreview()?.totalPages==n*45)
                    }
                    for bad in [n*60-1,n*63+1,n*689,88] {
                        rejected { _=try SD200Target(status(result(bad),other:row)) }
                    }
                    for name in ["InputFrames","InputPages"] {
                        var changed=result(n*60)
                        changed[name]=name=="InputFrames" ? n*689:n*53
                        rejected { _=try SD200Target(status(changed,other:row)) }
                    }
                }
            }
            print("Buffer controls passed for 2, 4, 8, 16 records with all four loads. Mixed receipts rejected.")
        }
        do {
            let second=TomicFrontPreset(rangeMV:50000,bandMHz:300)!
            let start=SD200Plan(target:afterB,action:fa,rangeMV:50,bandMHz:175,secondPreset:second)
            let args=try start.arguments(before:status(adjusted),folder:folder)
            precondition(args==[AnalogTest.front.command("A"),"0xa","50","175","50000","300"])
            precondition(!ScopeHost.accepts(args))
            let choice=start.requestedSweep!
            var mixed=front.merging(fields){_,v in v}
            mixed["AnalogRangeMV"]=nil
            mixed["AnalogBandwidthMHz"]=nil
            mixed.merge(choice.fields){_,v in v}
            let first=try SD200Target(status(mixed,other:adjusted))
            let pair=try SD200Target(status(mixed))
            precondition(first.actions(seconds:4)==[.analog(.front,"B")])
            let stream=SD200Action.stream("A",4,1,"front")
            precondition(pair.frontTests==2 && pair.actions(seconds:4)==[.duo,stream,.manual("A"),.input("A"),.jointInput])
            try sharedInputs(pair,before:status(mixed),folder:folder) { status($0,other:$1) }
            let paths=DuoPositions(TomicPosition(-1,4,acMask:2,loadMask:1)!,TomicPosition(2,-4,acMask:1)!)
            let args2=try SD200Plan(target:pair,action:.duo,duoPaths:paths).arguments(before:status(mixed),folder:folder)
            precondition(args2==["duo-front-disconnected","0xa","0xb",folder.path]+paths.arguments)
            let one=try SD200Plan(target:pair,action:stream,position:paths.a).arguments(before:status(mixed),folder:folder)
            precondition(one.suffix(paths.a.arguments.count)==paths.a.arguments[...])
            let manual=SD200Plan(target:pair,action:.manual("A"),position:paths.a)
            let high=paths.a.localKey(preset:choice.field,version:pair.version)!&0xfff0000
            let c=SenseChoice(key:high|513|(2<<10),preset:choice)!
            precondition(c.rangeMV==50000 && c.input==1 && c.levelMV==0 && c.held==paths.a)
            let group=SD200Plan(target:pair,action:.jointInput,sense:c,position:paths.b)
            let grouped=try group.arguments(before:status(mixed),folder:folder)
            precondition(grouped==[PairedAnalogTrial.inputCommand,"0xa","0xb",folder.path]+c.arguments+paths.b.listenerArguments)
            #if PXIE_NATIVE_DESK
            let native=try SD200JointInputRequest(["desk-joint-input-disconnected","0xa","0xb"]+c.arguments+paths.b.listenerArguments,target:pair)
            precondition(native.choice==c && native.listener==paths.b)
            #endif
            let arm=SD200Plan(target:pair,action:.input("A"),sense:c)
            let armArgs=try arm.arguments(before:status(mixed),folder:folder)
            precondition(armArgs==[InputReport.command,"A","0xa","0xb"]+c.arguments+[folder.path])
            let wrong=SenseChoice(key:513,rangeMV:50000,receiver:true)!
            rejected { _=try SD200Plan(target:pair,action:.input("A"),sense:wrong)
                .arguments(before:status(mixed),folder:folder) }
            precondition(SenseChoice(key:513|(2<<26),preset:choice)==nil)
            for n in 0...2 {
                let fields=n==2 ? InputReport.publication(c,2,13,6500,1378):
                                  InputReport.publication(c,n,80,40031,0)
                var state=mixed.merging(fields){_,v in v}
                let after=try SD200Target(status(state,other:mixed))
                precondition(after.actions(seconds:4)==[.input("B")])
                let finished=try SD200Target(status(state))
                precondition(finished.actions(seconds:4).isEmpty)
                state["InputRangeMV"]=50
                rejected { _=try SD200Target(status(state,other:mixed)) }
            }
            let local=try manual.arguments(before:status(mixed),folder:folder)
            precondition(local.suffix(paths.a.arguments.count)==paths.a.arguments[...])
            let bad=TomicPosition(0,0,loadMask:2)!
            rejected { _=try SD200Plan(target:pair,action:.manual("A"),position:bad)
                .arguments(before:status(mixed),folder:folder) }
            let done=ManualReport.publication(key:paths.a.localKey(preset:choice.field,version:pair.version)!,
                range:50,polls:8,elapsed:3000,transfers:1378,receiver:0x3c076)
            let left=mixed.merging(done){_,v in v}
            let next=try SD200Target(status(left,other:mixed))
            precondition(next.actions(seconds:4)==[.manual("B")])
            let again=try SD200Target(status(left))
            precondition(again.actions(seconds:4)==[.manual("A")])
            for key in ["InputRangeMV","InputKey","ManualRound","AnalogRange1MV"] {
                var bad=left
                bad[key,default:0]+=1
                rejected { _=try SD200Target(status(bad,other:mixed)) }
            }
            rejected { _=try SD200Plan(target:pair,action:stream,position:bad).arguments(before:status(mixed),folder:folder) }
            rejected { _=try SD200Plan(target:pair,action:.duo,duoPaths:DuoPositions(bad,.zero))
                .arguments(before:status(mixed),folder:folder) }
            let oneMixed=try SD200Target(status(mixed,other:front.merging(fields){_,v in v}))
            precondition(oneMixed.actions(seconds:4)==[.duo,stream,.manual("A"),.input("A"),.jointInput])
            for key in TomicFrontPreset.splitFields + ["AnalogRangeMV","AnalogBandwidthMHz","FastReady"] {
                var invalid=mixed
                invalid[key]=(invalid[key] ?? 0)+1
                rejected { _=try SD200Target(status(invalid,other:adjusted)) }
            }
            rejected { _=try SD200Plan(target:afterB,action:fa,rangeMV:50000,bandMHz:300,secondPreset:second)
                .arguments(before:status(adjusted),folder:folder) }
            rejected { _=try SD200Plan(target:afterB,action:fa,rangeMV:50,secondPreset:second)
                .arguments(before:status(adjusted),folder:folder) }
            rejected { _=try SD200Plan(target:normal,action:.duo,secondPreset:second)
                .arguments(before:status(ready),folder:folder) }
        }
        try independentPreparation(normal,folder:folder,ready:ready,read:read,
            adjusted:adjusted,verified:front.merging(fields){_,v in v}) { status($0,other:$1) }
        for bad in [-1,0,19,500,Int.max] {
            rejected { _=try SD200AnalogSetup(target:normal,a:1000,b:1000,aBand:bad) }
            rejected { _=try SD200AnalogSetup(target:normal,a:1000,b:1000,bBand:bad) }
            rejected { _=try SD200Plan(target:afterB,action:fa,rangeMV:1000,bandMHz:bad)
                .arguments(before:status(adjusted),folder:folder) }
        }
        rejected { _=try SD200Plan(target:afterB,action:fa,bandMHz:175)
            .arguments(before:status(adjusted),folder:folder) }
        rejected { _=try SD200Plan(target:afterA,action:tb,rangeMV:2000,bandMHz:20)
            .arguments(before:status(adjusted,other:read),folder:folder) }
        for old in [initial,one,two,afterA,afterB] {
            rejected { _=try SD200AnalogSetup(target:old,a:1000,b:1000) }
        }
        for wrong in [-1,49,51,631,1005,3000,9999,0x3001,0x3002,20001,50001] {
            rejected { _=try SD200AnalogSetup(target:normal,a:wrong,b:1000) }
            rejected { _=try SD200AnalogSetup(target:normal,a:1000,b:wrong) }
        }
        let onlyBurst=CommandLine.arguments.dropFirst().first=="--burst-controls"
        let onlyFourInput=CommandLine.arguments.dropFirst().first=="--four-input"
        #if PXIE_NATIVE_DESK
        let onlyPair=CommandLine.arguments.dropFirst().first=="--probe-pair-controls"
        let onlyClock=CommandLine.arguments.dropFirst().first=="--clock-controls"
        let onlyRenew=CommandLine.arguments.dropFirst().first=="--renew16-controls"
        let onlyOrdinary=CommandLine.arguments.dropFirst().first=="--ordinary-clocks"
        #endif
        for rangeA in TomicProfile.testRanges {
            for rangeB in TomicProfile.testRanges {
                if onlyFourInput && (rangeA != 1000 || rangeB != 100) {continue}
                if onlyBurst && (rangeA != 1000 || rangeB != 1000) {continue}
                #if PXIE_NATIVE_DESK
                if onlyClock && (rangeA != 10000 || rangeB != 10000) {continue}
                if (onlyOrdinary || onlyRenew || onlyPair) && (rangeA != 1000 || rangeB != 1000) {continue}
                #endif
                var x=front.merging(fields) { _,v in v }, y=x
                x["AnalogRangeMV"]=rangeA
                y["AnalogRangeMV"]=rangeB
                var setup=try SD200AnalogSetup(target:normal,a:rangeA,b:rangeB)
                let stages=[status(ready),status(read,other:ready),status(read),status(adjusted,other:read),
                            status(adjusted),status(x,other:adjusted),status(x,other:y)]
                for step in 0..<6 {
                    let plan=try setup.plan()
                    precondition(plan.action==[a,b,ta,tb,fa,fb][step])
                    let args=try plan.arguments(before:stages[step],folder:folder)
                    if step>=4 { precondition(args.last==String(step==4 ? rangeA:rangeB)) }
                    for n in stages.indices where n != step+1 {
                        rejected { try setup.advance(stages[n]) }
                    }
                    rejected { try setup.advance(status(stages[step+1].cards[0].probe,id:0xc,
                                                        other:stages[step+1].cards[1].probe)) }
                    if step>=4 {
                        var changed=stages[step+1].cards[step-4].probe
                        changed["AnalogRangeMV"]=(step==4 ? rangeA:rangeB)==1000 ? 5000:1000
                        rejected { try setup.advance(step==4 ? status(changed,other:adjusted):status(x,other:changed)) }
                    }
                    precondition(setup.completed==step)
                    try setup.advance(stages[step+1])
                    rejected { try setup.checkTables([]) }
                }
                rejected { _=try setup.plan() }
                rejected { try setup.advance(stages[6]) }
                precondition(setup.completed==6 && setup.current.frontTests==2)
                if onlyFourInput {
                    precondition(version>=201)
                    try sharedInputs(setup.current,before:stages[6],folder:folder) {status($0,other:$1)}
                    print("SD200 shared hardware input: fixed input, holdoff, mixed channels, coherent stop at all partial counts")
                    return
                }
                let eligible=version>=185 && rangeA==1000 && rangeB==1000
                let localEligible=eligible || version>=254
                precondition(setup.current.actions(seconds:4).contains(.burst("A"))==localEligible)
                let gateEligible=eligible && version>=212
                precondition(setup.current.actions(seconds:0).contains(.gate)==gateEligible)
                if gateEligible {
                    try testJointGate(setup.current,before:stages[6],folder:folder) {status($0,other:$1)}
                }
                let startEligible=eligible && version>=205
                precondition(setup.current.actions(seconds:0).contains(.startEdge("A"))==startEligible)
                if startEligible {
                    try testComparatorStart(setup.current,before:stages[6],folder:folder) {status($0,other:$1)}
                }
                let shared=SD200Plan(target:setup.current,action:.joint,trigger:.standard("A"),jointBurst:true)
                let four=version>=200 && eligible
                precondition(PairedAnalogTrial.mayArm([x,y],burst:true)==four)
                if four {
                    #if PXIE_NATIVE_DESK
                    if version>=OscillatorReceipt.firstVersion {
                        try clockSession(x,y,folder:folder) {status($0,other:$1)}
                        if version>=Int(PXIeWidePilotAPI)-0x51600000+5 {
                            let wide=[x,y].map {$0.merging(["AnalogBandwidthMHz":300]) {_,v in v}}
                            try clockSession(wide[0],wide[1],folder:folder) {status($0,other:$1)}
                        }
                    }
                    if version>=292 {
                        try pairedProbes(x,y,folder:folder) {status($0,other:$1)}
                        if onlyPair {return}
                    }
                    #endif
                    if version>=275 {try jointSeries(x,y,folder:folder) {status($0,other:$1)}}
                    let args=try shared.arguments(before:stages[6],folder:folder)
                    precondition(args==[PairedAnalogTrial.burstCommand,"0xa","0xb",folder.path] && !ScopeHost.accepts(args))
                    let rows=[x,y].enumerated().map { i,p in
                        p.merging(PairedAnalogTrial.fields(i,phase:4,pages:212,transfers:i==0 ? 2756:2768,
                                                        preset:1000,burst:true)) {_,v in v}
                    }
                    for d in [InputDepth.eight,.sixteen] {
                        precondition(PairedAnalogTrial.mayArm([x,y],burst:true,stepDepth:d)==(version>=264))
                        guard version>=264 else {continue}
                        let n=d.rawValue
                        for key in 1...68 {
                            let edge=FullTriggerChoice(key:key)!
                            let job=SD200Plan(target:setup.current,action:.joint,trigger:edge,burstDepth:d,jointBurst:true)
                            let command=try job.arguments(before:stages[6],folder:folder)
                            precondition(command==args+edge.arguments+[String(n)+"r"] && !ScopeHost.accepts(command))
                            let receipts=[x,y].enumerated().map { i,p in
                                p.merging(PairedAnalogTrial.fields(i,phase:4,pages:n*53,transfers:(i==0 ? 689:692)*n,
                                    preset:1000,trigger:edge,burst:true,stepDepth:d)) {_,v in v}
                            }
                            precondition(PairedAnalogTrial.committed(receipts,expected:edge,burst:true,stepDepth:d))
                            precondition(!PairedAnalogTrial.committed(receipts,expected:edge,burst:true))
                            let closed=try SD200Target(status(receipts[0],other:receipts[1]))
                            precondition(closed.sharedRecordCount==n && closed.actions(seconds:4).isEmpty)
                            if key==33 {
                                for side in 0..<2 {
                                    for label in receipts[side].keys where label.hasPrefix("Joint") {
                                        var bad=receipts
                                        bad[side][label]=Int.max
                                        rejected { _=try SD200Target(status(bad[0],other:bad[1])) }
                                    }
                                }
                            }
                        }
                    }
                    if version>=256 {
                        for key in 1...68 {
                            let choice=FullTriggerChoice(key:key)!
                            let plan=SD200Plan(target:setup.current,action:.joint,trigger:choice,jointBurst:true)
                            let selected=try plan.arguments(before:stages[6],folder:folder)
                            precondition(selected==args+(key==33 ? []:choice.arguments) && !ScopeHost.accepts(selected))
                            var receipts=rows
                            receipts[0]["JointChoice"]=key
                            precondition(PairedAnalogTrial.committed(receipts,expected:choice,burst:true))
                            precondition(!PairedAnalogTrial.committed(receipts,expected:FullTriggerChoice(key:key%68+1),burst:true))
                            receipts[1]["JointChoice"]=key
                            precondition(!PairedAnalogTrial.committed(receipts,expected:choice,burst:true))
                        }
                    }
                    let complete=status(rows[0],other:rows[1])
                    let closed=try SD200Target(complete)
                    precondition(closed.actions(seconds:4).isEmpty && PairedAnalogTrial.committed(rows,burst:true))
                    precondition(!PairedAnalogTrial.committed(rows) && !PairedAnalogTrial.finishedInput(rows))
                    rejected { _=try shared.arguments(before:complete,folder:folder) }
                    for i in rows.indices {
                        for k in rows[i].keys where k.hasPrefix("Joint") {
                            var altered=rows
                            altered[i][k]=Int.max
                            rejected { _=try SD200Target(status(altered[0],other:altered[1])) }
                            altered[i].removeValue(forKey:k)
                            rejected { _=try SD200Target(status(altered[0],other:altered[1])) }
                        }
                    }
                    for plan in [SD200Plan(target:setup.current,action:.joint,jointBurst:true),
                                 SD200Plan(target:setup.current,action:.fullEdge("A"),trigger:.standard("A"),jointBurst:true),
                                 SD200Plan(target:setup.current,action:.joint,trigger:.standard("A"),inputDepth:.four,jointBurst:true)] {
                        rejected { _=try plan.arguments(before:stages[6],folder:folder) }
                    }
                    print("SD200 shared burst: two independent final receipts and all torn registry fields rejected")
                } else {
                    rejected { _=try shared.arguments(before:stages[6],folder:folder) }
                }
                if localEligible && (eligible || rangeB==50000 || rangeA==50) {
                    let pa=BurstReport.publication("A",polls:22,us:545000,transfers:2764,rangeMV:rangeA)
                    let pb=BurstReport.publication("B",polls:23,us:548000,transfers:2759,rangeMV:rangeB)
                    let la=x.merging(pa){_,v in v},lb=y.merging(pb){_,v in v}
                    if setup.current.version>=239 {
                        let eight=BurstReport.publication("A",polls:46,us:1186000,transfers:5528,depth:.eight,rangeMV:rangeA)
                        let sixteen=BurstReport.publication("B",polls:94,us:2410000,transfers:11056,depth:.sixteen,rangeMV:rangeB)
                        let final=[x.merging(eight){_,v in v},y.merging(sixteen){_,v in v}]
                        precondition(BurstReport.count(final)==2)
                        for k in ["InputPages","InputTarget","InputRecords","InputEventBytes","InputFrames"] {
                            var malformed=final
                            malformed[1][k]=eight[k]
                            precondition(BurstReport.count(malformed)==nil)
                        }
                    }
                    let beforeA=stages[6],beforeB=status(la,other:y),done=status(la,other:lb)
                    let pending=try SD200Target(beforeB),finished=try SD200Target(done)
                    precondition(pending.actions(seconds:4)==[.burst("B")] && finished.actions(seconds:4).isEmpty)
                    for (name,before,current) in [("A",beforeA,setup.current),("B",beforeB,pending)] {
                        let span=name=="A" ? rangeA:rangeB
                        let plan=SD200Plan(target:current,action:.burst(name))
                        let args=try plan.arguments(before:before,folder:folder)
                        precondition(args==[BurstReport.command,name,"0xa","0xb",folder.path])
                        precondition(!ScopeHost.accepts(args))
                        rejected {_=try plan.arguments(before:done,folder:folder)}
                        for key in 1...68 {
                            let edge=FullTriggerChoice(key:key)!
                            let selected=SD200Plan(target:current,action:.burst(name),trigger:edge)
                            if current.version>=232 && edge.allowed(rangeMV:span) {
                                let command=try selected.arguments(before:before,folder:folder)
                                precondition(command==[BurstReport.command,name,"0xa","0xb"]+edge.arguments+[folder.path])
                                precondition(!ScopeHost.accepts(command))
                                let proof=BurstReport.publication(name,polls:22,us:545000,transfers:2764,trigger:edge,rangeMV:span)
                                let cards=name=="A" ? [x.merging(proof){_,v in v},y]:[la,y.merging(proof){_,v in v}]
                                precondition(BurstReport.count(cards)==(name=="A" ? 1:2))
                            } else {
                                rejected {_=try selected.arguments(before:before,folder:folder)}
                            }
                        }
                        rejected {_=try SD200Plan(target:current,action:.burst(name),position:TomicPosition(1,0)!)
                            .arguments(before:before,folder:folder)}
                        rejected {_=try SD200Plan(target:current,action:.burst(name),localDepth:.four)
                            .arguments(before:before,folder:folder)}
                        #if PXIE_NATIVE_DESK
                        let cmd=["desk-burst-disconnected",name,"0xa","0xb"]
                        for depth in [InputDepth.one,.two,.four,.eight,.sixteen] {
                            let suffix=String(depth.rawValue)+"r"
                            let trigger=FullTriggerChoice.standard(name)
                            let extra=trigger.arguments+[suffix]
                            let plan=SD200Plan(target:current,action:.burst(name),trigger:trigger,burstDepth:depth)
                            if current.version>=239 && depth.rawValue>=4 {
                                let r=try SD200BurstRequest(cmd+extra,target:current)
                                precondition(r.depth==depth && r.trigger==trigger)
                                let sent=try plan.arguments(before:before,folder:folder)
                                let expected=[BurstReport.command,name,"0xa","0xb"]+(depth == .four ? trigger.arguments:extra)+[folder.path]
                                precondition(sent==expected && !ScopeHost.accepts(sent))
                            } else {
                                rejected { _=try SD200BurstRequest(cmd+extra,target:current) }
                                if depth != .four {rejected { _=try plan.arguments(before:before,folder:folder) }}
                            }
                        }
                        for tail in ["","0r","1r","3r","08r","16","16R","32r","-8r"] {
                            rejected {_=try SD200BurstRequest(cmd+["1","falling","0",tail],target:current)}
                        }
                        let parsed=try SD200BurstRequest(cmd,target:current)
                        precondition(parsed.name==name && parsed.trigger==nil)
                        if current.version>=232 {
                            for key in 1...68 {
                                let choice=FullTriggerChoice(key:key)!
                                if choice.allowed(rangeMV:span) {
                                    let selected=try SD200BurstRequest(cmd+choice.arguments,target:current)
                                    precondition(selected.trigger==choice && selected.name==name)
                                } else {
                                    rejected {_=try SD200BurstRequest(cmd+choice.arguments,target:current)}
                                }
                            }
                        } else {
                            rejected {_=try SD200BurstRequest(cmd+["0","rising","0"],target:current)}
                        }
                        for suffix in [["2","rising","0"],["0","falling","+5"],["0","rise","5"],
                                       ["1","falling","45"],["0","falling","3"],["0","rising","-0"]] {
                            rejected {_=try SD200BurstRequest(cmd+suffix,target:current)}
                        }
                        rejected {_=try SD200BurstRequest(cmd+["4r"],target:current)}
                        rejected {_=try SD200BurstRequest(cmd,target:finished)}
                        rejected {_=try SD200BurstRequest(cmd,target:name=="A" ? pending:setup.current)}
                        for i in cmd.indices {
                            var bad=cmd
                            bad[i]=i==1 ? (name=="A" ? "B":"A"):cmd[i]+"0"
                            rejected {_=try SD200BurstRequest(bad,target:current)}
                        }
                        #endif
                    }
                    for field in pa.keys {
                        var lost=la,wrong=lb
                        lost[field]=nil
                        wrong[field]=Int.max
                        rejected {_=try SD200Target(status(lost,other:y))}
                        rejected {_=try SD200Target(status(la,other:wrong))}
                    }
                    rejected {_=try SD200Target(status(x,other:lb))}
                    rejected {_=try SD200Target(status(la.merging(["ManualSource":1]){_,v in v},other:y))}
                    print("SD200 four comparator references · A then B · isolated command and terminal publications")

                }
                do {
                    func closed(_ mv:Int,_ round:Int=1)->[String:Int] {
                        ["StreamReady":1,"StreamRestored":1,"StreamIdle":1,"StreamFlags":0x7c7f,
                         "StreamStopped":65535,"StreamFailure":0,"StreamBias":0,"StreamRetained":0,
                         "StreamPrior":0,"StreamCompleted":2,"StreamEntered":2,"StreamMatches":1,
                         "StreamDivisor":1250,"StreamStable":75008,"StreamReads":146,"StreamWrites":65,
                         "RingSource":4,"RingLimit":1042,"RingEarly":1,"RingHighWater":1,"RingAck":1,
                         "RingRound":round,"RingClosed":round,"RingPrevious":round==1 ? 0:75008,
                         "RingFrontKey":Int(pxieTomicLivePreset(UInt64(mv),20)),"RingFrontPhase":5,"RingFrontReady":1,"RingFrontReturned":1,
                         "RingFrontFailure":0,"RingFrontIdleChecks":3,"RingFrontReadyPolls":32,
                         "RingFrontOffset0":32600,"RingFrontOffset1":32580,"RingFrontCap0":0,"RingFrontCap1":0,
                         "RingFrontCommands":16,"RingFrontAtArm":20,"RingFrontWrites":36,
                         "RingFrontWaitUS":mv==50000 ? 152900:153100,"RingFrontSetupUS":82000,"RingFrontReleaseUS":71560]
                    }
                    if startEligible && version>=213 {
                        try testGatedDuo(x,y,closed:closed(1000),folder:folder) {status($0,other:$1)}
                    }
                    if startEligible && version>=207 {
                        try testWaitStream(x,y,closed:closed(1000,1),folder:folder) {status($0,other:$1)}
                    } else {
                        precondition(setup.current.actions(seconds:40).contains(.stream("A",40,1,"wait"))==(version>=208))
                    }
                    if startEligible && version>=206 {
                        try testStepStream(x,y,closed:closed(1000,1),folder:folder) {status($0,other:$1)}
                    } else {precondition(!setup.current.actions(seconds:40).contains(.stream("A",40,1,"step")))}
                    if onlyBurst {return}
                    let baseA=x.merging(closed(rangeA)){_,v in v}
                    let baseB=y.merging(closed(rangeB)){_,v in v}
                    let inactive=version>=228 ? ["StreamClockSteps":0,"StreamClockRatio":1250]:[:]
                    let left=baseA.merging(inactive){_,v in v}
                    let right=baseB.merging(inactive){_,v in v}
                    let pending=try SD200Target(status(left,other:y))
                    let next=try SD200Target(status(left,other:right))
                    precondition(RingReport.trimContext([left,right])==[x,y])
                    precondition(!DuoRecording.mayArm([x,y]) && DuoRecording.mayArm([x,y],conditioned:true))
                    let concurrent=SD200Plan(target:setup.current,action:.duo)
                    precondition(concurrent.conditionedDuo && setup.current.actions(seconds:4).contains(.duo))
                    let pairArgs=try concurrent.arguments(before:stages[6],folder:folder)
                    precondition(pairArgs==["duo-front-disconnected","0xa","0xb",folder.path] &&
                                 !ScopeHost.accepts(pairArgs))
                    let offset=TomicPosition(-4,3)!
                    rejected { _=try SD200Plan(target:setup.current,action:.duo,position:offset)
                        .arguments(before:stages[6],folder:folder) }
                    let paths=DuoPositions(TomicPosition(-2,1,acMask:1,loadMask:1)!,
                                           TomicPosition(3,-4,acMask:2,loadMask:2)!)
                    let routed=SD200Plan(target:setup.current,action:.duo,duoPaths:paths)
                    if rangeA<5000 && rangeB<5000 {
                        let args=try routed.arguments(before:stages[6],folder:folder)
                        precondition(args==pairArgs+paths.arguments && !ScopeHost.accepts(args))
                        precondition(!paths.valid([x,y],version:145))
                        for t in RingReport.duoDurations where t != 8 {
                            let plan=SD200Plan(target:setup.current,action:.duo,duoPaths:paths,duoSeconds:t)
                            let issued=try plan.arguments(before:stages[6],folder:folder)
                            precondition(issued==pairArgs+[String(t)+"s"]+paths.arguments && !ScopeHost.accepts(issued))
                        }
                        rejected { _=try routed.arguments(before:status(left,other:y),folder:folder) }
                    } else {
                        rejected { _=try routed.arguments(before:stages[6],folder:folder) }
                    }
                    let zeroLoaded=TomicPosition(0,0,acMask:3,loadMask:3)!
                    let centered=DuoPositions(zeroLoaded,zeroLoaded)
                    precondition(centered.valid([x,y],version:version)==(rangeA<=5000 && rangeB<=5000))
                    rejected { _=try SD200Plan(target:setup.current,action:.manual("A"),duoPaths:paths)
                        .arguments(before:stages[6],folder:folder) }
                    var shifted=left
                    shifted["RingFrontKey"]=offset.key(preset:left["RingFrontKey"]!,version:version)
                    precondition(RingReport.nextRound([shifted,y],card:"B")==1)
                    for tag in [1,127,168,209,65535,65536] {
                        var invalid=shifted
                        invalid["RingFrontKey"]=(tag<<16)|left["RingFrontKey"]!
                        precondition(RingReport.nextRound([invalid,y],card:"B")==nil)
                    }
                    let tags=["RingDuo":1,"RingTickets":3,"StreamDivisor":2500]
                    let alpha=baseA.merging(tags){_,v in v}, beta=baseB.merging(tags){_,v in v}
                    let committed=try SD200Target(status(alpha,other:beta))
                    precondition(committed.actions(seconds:8).isEmpty && DuoRecording.committed([alpha,beta]))
                    for t in RingReport.duoDurations where t != 8 {
                        let fields=["StreamDivisor":RingReport.divider(t),"RingLimit":RingReport.limit(t)]
                        let first=alpha.merging(fields){_,v in v},second=beta.merging(fields){_,v in v}
                        // The two-window fixture stopped early. Only the independent
                        // 20 s selector at the 1 V / 20 MHz front end publishes a
                        // release decision, separately for each card. Shared starts
                        // below still use the snapshots without this field.
                        var independent=[first,second]
                        if version>=280 && t==20 {
                            for (i,range) in [rangeA,rangeB].enumerated() where range==1000 {
                                independent[i]["RingDuoReady"]=0
                            }
                        }
                        precondition(DuoRecording.committed(independent) &&
                                     !DuoRecording.committed([independent[0],beta]))
                        precondition(DuoRecording.nextIndependent(independent)==nil)
                        if version>=280 && t==20 {
                            for i in independent.indices {
                                var wrong=independent
                                wrong[i]["RingDuoReady"] = independent[i]["RingDuoReady"] == nil ? 0:nil
                                precondition(!DuoRecording.committed(wrong))
                                wrong[i]["RingDuoReady"]=1
                                precondition(!DuoRecording.committed(wrong))
                            }
                        }
                        if t==20 {
                            let tx=["RingStart":Int(PXIeLaunchSource),"RingStartReady":1,"RingStartClosed":1,
                                    "RingStartPolls":22,"RingStartPins":127,"RingStartPulse":1]
                            let rx=tx.merging(["RingStart":Int(PXIeLaunchListener),"RingStartPulse":0]){_,v in v}
                            let p=first.merging(tx){_,v in v},q=second.merging(rx){_,v in v}
                            precondition(DuoRecording.committed([p,q]) && !DuoRecording.committed([q,p]))
                            precondition(!DuoRecording.committed([p,second]) && !DuoRecording.committed([first,q]))
                            for key in tx.keys {
                                var torn=q
                                torn.removeValue(forKey:key)
                                precondition(!DuoRecording.committed([p,torn]))
                            }
                        }
                        rejected { _=try SD200Target(status(alpha,other:second)) }
                    }
                    rejected { _=try SD200Target(status(alpha,other:right)) }
                    rejected { _=try SD200Target(status(alpha,other:y)) }
                    rejected { _=try concurrent.arguments(before:status(left,other:y),folder:folder) }
                    for field in tags.keys {
                        var invalid=alpha
                        invalid[field]=nil
                        rejected { _=try SD200Target(status(invalid,other:beta)) }
                    }
                    let timing=SD200Action.stream("A",5,1,"front")
                    let offered=rangeA==10000 && rangeB==10000 && version>=191
                    precondition(setup.current.actions(seconds:5).contains(timing)==offered)
                    let clockMenu=SD200SingleStreams(setup.current,preferred:5)
                    #if PXIE_NATIVE_DESK
                    precondition((clockMenu.clock != nil)==offered)
                    #else
                    precondition(clockMenu.clock==nil && !clockMenu.durations.contains(where:RingReport.clockCheck))
                    #endif
                    #if PXIE_NATIVE_DESK
                    if offered && version>=198 {
                        try clockSweep(x,y,folder:folder,five:true,closed:closed,status:{status($0,other:$1)})
                        try clockSweep(x,y,folder:folder,closed:closed,status:{status($0,other:$1)})
                        if onlyClock {return}
                    } else {
                        rejected { _=try SD200FrontStreamRequest(["desk-front-stream-disconnected","A","0xa","0xb","6"],target:setup.current) }
                    }
                    if rangeA==1000 && rangeB==1000 && version>=228 {
                        if version>=281 {try bulkWindows(x,y,closed:closed,status:{status($0,other:$1)})}
                        if version>=268 {try wideWindows(x,y,folder:folder,closed:closed,status:{status($0,other:$1)})}
                        try ordinaryClocks(x,y,folder:folder,closed:closed,status:{status($0,other:$1)})
                        if onlyOrdinary {return}
                    }
                    let timed=["desk-front-stream-disconnected","A","0xa","0xb","5"]
                    if offered {
                        let base=try SD200FrontStreamRequest(timed,target:setup.current)
                        precondition(base.action==timing && base.position == .zero)
                        rejected { _=try SD200FrontStreamRequest(timed+["-3","0"],target:setup.current) }
                        let proof=["StreamClockSteps":31,"StreamClockRatio":0x020001f4,"StreamDivisor":500,
                                   "RingLimit":3256,"StreamWrites":67]
                        let first=left.merging(proof){_,v in v}
                        let both=try SD200Target(status(first,other:right.merging(proof){_,v in v}))
                        let second=try SD200FrontStreamRequest(timed+["-3","0"],target:both)
                        precondition(second.action == .stream("A",5,2,"front"))
                        rejected { _=try SD200FrontStreamRequest(timed,target:both) }
                        rejected { _=try SD200FrontStreamRequest(timed+["-3","0","ac0"],target:both) }
                        rejected { _=try SD200FrontStreamRequest(timed+["0","3"],target:both) }
                        rejected { _=try SD200Plan(target:both,action:second.action)
                            .arguments(before:status(first,other:right.merging(proof){_,v in v}),folder:folder) }
                        precondition(both.actions(seconds:1).isEmpty)
                    } else {rejected { _=try SD200FrontStreamRequest(timed,target:setup.current) }}
                    #endif
                    let circular=try SD200Target(status(baseA.merging(["RingLimit":PXIeFlowLimit]){_,v in v},other:y))
                    let ordinary=pending
                    precondition(circular.actions(seconds:4).isEmpty && ordinary.actions(seconds:45).isEmpty)
                    for seconds in RingReport.durations {
                        let pending:SD200Target
                        if RingReport.wraps(seconds) {
                            var wrapped=baseA
                            wrapped["RingLimit"]=RingReport.limit(seconds)
                            wrapped["StreamDivisor"]=RingReport.divider(seconds)
                            pending=try SD200Target(status(wrapped,other:y))
                            for other in [45,180,900] where other != seconds {
                                precondition(pending.actions(seconds:other).isEmpty)
                            }
                        } else {pending=ordinary}
                        let a=SD200Action.stream("A",seconds,1,"front")
                        let b=SD200Action.stream("B",seconds,1,"front")
                        precondition(setup.current.actions(seconds:seconds).contains(a))
                        precondition(pending.actions(seconds:seconds)==[b])
                        precondition(next.actions(seconds:seconds)==(RingReport.wraps(seconds) ? []:[.stream("A",seconds,2,"front")]))
                        let plan=SD200Plan(target:setup.current,action:a)
                        let args=try plan.arguments(before:stages[6],folder:folder)
                        precondition(args==["stream-disconnected","A",String(seconds),"0xa","0xb",folder.path,"1","front"])
                        rejected { _=try plan.arguments(before:status(left,other:y),folder:folder) }
                        #if PXIE_NATIVE_DESK
                        let cmd="desk-front-stream-disconnected",id=UUID().uuidString
                        let start=[cmd,"A","0xa","0xb",String(seconds)]
                        let finish=[cmd,"B","0xa","0xb",String(seconds),id]
                        let request=try SD200FrontStreamRequest(start,target:setup.current)
                        let peer=try SD200FrontStreamRequest(finish,target:pending)
                        precondition(request.action==a && peer.action==b && peer.previous?.uuidString==id)
                        precondition(request.position == .zero && peer.position == .zero)
                        for term in 1...3 {
                            let load=TomicPosition(0,0,acMask:term==3 ? 0:2,loadMask:term)!
                            let plan=SD200Plan(target:setup.current,action:a,position:load)
                            if rangeA<=5000 {
                                let choice=try SD200FrontStreamRequest(start+load.arguments,target:setup.current)
                                let arguments=try plan.arguments(before:stages[6],folder:folder)
                                precondition(choice.position==load && arguments.suffix(load.arguments.count)==load.arguments[...])
                            } else {
                                rejected { _=try SD200FrontStreamRequest(start+load.arguments,target:setup.current) }
                                rejected { _=try plan.arguments(before:stages[6],folder:folder) }
                            }
                            if rangeB<=5000 {
                                let choice=try SD200FrontStreamRequest(finish+load.arguments,target:pending)
                                precondition(choice.position==load && choice.previous?.uuidString==id)
                            } else {
                                rejected { _=try SD200FrontStreamRequest(finish+load.arguments,target:pending) }
                            }
                            if rangeA==5000 {
                                let bad=TomicPosition(1,-2,loadMask:term)!
                                rejected { _=try SD200FrontStreamRequest(start+bad.arguments,target:setup.current) }
                            }
                        }
                        for mask in 1...3 {
                            for held in [TomicPosition(0,0,acMask:mask)!,TomicPosition(4,-4,acMask:mask)!] {
                                let one=try SD200FrontStreamRequest(start+held.arguments,target:setup.current)
                                let two=try SD200FrontStreamRequest(finish+held.arguments,target:pending)
                                precondition(one.position==held && two.position==held && two.previous?.uuidString==id)
                                let desired=try SD200Plan(target:setup.current,action:a,position:held)
                                    .arguments(before:stages[6],folder:folder)
                                precondition(desired==args+held.arguments)
                            }
                        }
                        for bad in ["ac","AC0"," ac1","ac10","ac1 ","ac00","ac2","dc",""] {
                            rejected { _=try SD200FrontStreamRequest(start+["0","0",bad],target:setup.current) }
                            rejected { _=try SD200FrontStreamRequest(finish+["-1","1",bad],target:pending) }
                        }
                        for first in -4...4 {
                            for second in -4...4 {
                                let held=TomicPosition(first,second)!
                                let one=try SD200FrontStreamRequest(start+held.arguments,target:setup.current)
                                let two=try SD200FrontStreamRequest(finish+held.arguments,target:pending)
                                precondition(one.position==held && two.position==held && two.previous?.uuidString==id)
                                let desired=try SD200Plan(target:setup.current,action:a,position:held)
                                    .arguments(before:stages[6],folder:folder)
                                precondition(desired==args+held.arguments)
                            }
                        }
                        for bad in [["0","0"],["-5","1"],["00","2"],["1","-0"],["1"],["1","2","3"]] {
                            rejected { _=try SD200FrontStreamRequest(start+bad,target:setup.current) }
                            rejected { _=try SD200FrontStreamRequest(finish+bad,target:pending) }
                        }
                        for invalid in [finish,start+[id],[cmd,"A","0xb","0xa",String(seconds)],
                                        [cmd,"A","0xa","0xb","0"+String(seconds)],args] {
                            rejected { _=try SD200FrontStreamRequest(invalid,target:setup.current) }
                        }
                        for invalid in [start,Array(finish.dropLast()),Array(finish.dropLast())+[folder.path]] {
                            rejected { _=try SD200FrontStreamRequest(invalid,target:pending) }
                        }
                        #endif
                    }
                    for key in closed(rangeA).keys where key.hasPrefix("RingFront") || key=="RingClosed" {
                        var broken=left
                        broken[key]=nil
                        precondition(RingReport.nextRound([broken,y],card:"B")==nil)
                        rejected { _=try SD200Target(status(broken,other:y)) }
                    }
                }
                let ca=SenseChoice.standard("A",rangeMV:rangeA)!
                let cb=SenseChoice.standard("B",rangeMV:rangeB)!
                precondition(ca.key==(rangeA==50 ? 352:9) && cb.key==(rangeB==50 ? 355:12))
                if rangeA==50 {
                    precondition(ca.levelMV==8 && SenseChoice(key:9,rangeMV:rangeA)==nil)
                }
                if rangeB==50 {
                    precondition(cb.levelMV==8 && SenseChoice(key:12,rangeMV:rangeB)==nil)
                }
                if setup.current.version>=158 {
                    for position in InputOrigin.allCases where position != .standard {
                        let fields=InputReport.publication(ca,2,8,4500,1378,origin:position)
                        let row=x.merging(fields){_,v in v}
                        let current=try SD200Target(status(row,other:y))
                        precondition(fields["InputOrigin"]==position.rawValue && current.actions(seconds:4)==[.input("B")])
                        for bad in [-1,0,4,5,255] {
                            var broken=row
                            broken["InputOrigin"]=bad
                            rejected { _=try SD200Target(status(broken,other:y)) }
                        }
                        let joint=SD200Plan(target:setup.current,action:.jointInput,sense:ca,inputOrigin:position)
                        if setup.current.version>=165 {
                            let args=try joint.arguments(before:stages[6],folder:folder)
                            let request=Array(args.dropFirst(4))
                            precondition(request==ca.arguments+position.suffix)
                            let decoded=PairedAnalogTrial.inputSettings(request,preset:TomicFrontPreset(snapshot:setup.current.cards[0].probe)!)
                            precondition(decoded?.0==ca && decoded?.1 == .zero && decoded?.2==position)
                            precondition(PairedAnalogTrial.inputSettings(request,rangeMV:rangeA,version:164)==nil)
                        } else {
                            rejected { _=try joint.arguments(before:stages[6],folder:folder) }
                        }
                        rejected { _=try SD200Plan(target:setup.current,action:.manual("A"),inputOrigin:position)
                            .arguments(before:stages[6],folder:folder) }
                    }
                }
                if setup.current.version>=155 {
                    for depth in [InputDepth.one,.four,.eight,.sixteen] where setup.current.version>=depth.minimumVersion {
                        let total=depth.rawValue
                        for n in 0...total {
                            let partial=n<total
                            let response=InputReport.publication(ca,n,partial ? 80:24,partial ? 40050:(depth == .sixteen ? 38400:12420),
                                                                 partial ? 0:depth.frames,depth:depth)
                            let row=x.merging(response){_,v in v}
                            let current=try SD200Target(status(row,other:y))
                            precondition(current.actions(seconds:4)==[.input("B")])
                            precondition(response["InputTarget"]==total)
                            if depth == .sixteen {
                                var broken=row
                                broken["InputArm"]=5
                                broken["InputCanWait"]=0
                                rejected { _=try SD200Target(status(broken,other:y)) }
                                if !partial {
                                    broken=row
                                    broken["InputObservedUS"]=32213
                                    rejected { _=try SD200Target(status(broken,other:y)) }
                                }
                            }
                            for k in ["InputTarget","InputMaster","InputFrames","InputEventBytes","InputPages","InputPhase"] {
                                var broken=row
                                broken[k,default:0]+=1
                                rejected { _=try SD200Target(status(broken,other:y)) }
                                broken[k]=nil
                                // A timeout with zero or one edge also has a valid legacy 2-slot
                                // representation. The cached marker distinguishes the receipt.
                                if k != "InputTarget" || n>=2 {
                                    rejected { _=try SD200Target(status(broken,other:y)) }
                                }
                            }
                        }
                        let shared=SD200Plan(target:setup.current,action:.jointInput,sense:ca,inputDepth:depth)
                        let four=depth == .four && setup.current.version>=201
                        let longer=(depth == .eight || depth == .sixteen) && setup.current.version>=265
                        if four || longer {
                            let sent=try shared.arguments(before:stages[6],folder:folder)
                            precondition(sent==[PairedAnalogTrial.inputCommand,"0xa","0xb",folder.path]+ca.arguments+[String(depth.rawValue)+"r"])
                        } else {
                            rejected { _=try shared.arguments(before:stages[6],folder:folder) }
                        }
                        rejected { _=try SD200Plan(target:setup.current,action:.manual("A"),inputDepth:depth)
                            .arguments(before:stages[6],folder:folder) }
                    }
                }
                #if PXIE_NATIVE_DESK
                if setup.current.version>=229 && rangeA==1000 && rangeB==1000 {
                    try renewedSixteen(x,y,folder:folder) {status($0,other:$1)}
                    if InputDepth.sixteen.canRepeatCompleted(setup.current.version) {
                        try repeatCaptures(x,y,folder:folder) {status($0,other:$1)}
                    }
                    if onlyRenew {return}
                }
                #endif
                if setup.current.version>=161 && rangeA==1000 && rangeB==1000 {
                    let depth=InputDepth.four,origin=InputOrigin.quarter
                    let seed=SD200Plan(target:setup.current,action:.input("A"),sense:ca,
                                       inputDepth:depth,inputOrigin:origin,inputArm:1)
                    let first=try seed.arguments(before:stages[6],folder:folder)
                    precondition(first.suffix(4).elementsEqual(["4r","pre25","arm1",folder.path]))
                    let path=["desk-input-disconnected","A","0xa","0xb"]+ca.arguments+["4r","pre25"]
                    #if PXIE_NATIVE_DESK
                    let one=try SD200InputRequest(path+["arm1"],target:setup.current)
                    precondition(one.arm==1)
                    try seed.dispatchInput { role,ids,choice,depth,origin,wait in
                        precondition(wait.holdoff == .off && !wait.series)
                        precondition(role.rawValue=="A" && ids==["0xa","0xb"] && choice==ca &&
                                     depth == .four && origin == .quarter && wait.number==1)
                    }
                    if setup.current.version>=167 {
                        let interval=SD200Plan(target:setup.current,action:.input("A"),sense:ca,
                            inputDepth:.four,inputOrigin:.quarter,inputArm:1,inputHoldoff:.us10000)
                        let args=try interval.arguments(before:stages[6],folder:folder)
                        precondition(args.suffix(5).elementsEqual(["4r","pre25","hold10000us","arm1",folder.path]))
                        let parsed=try SD200InputRequest(path+["hold10000us","arm1"],target:setup.current)
                        precondition(parsed.holdoff == .us10000 && parsed.depth == .four)
                        try interval.dispatchInput { _,_,_,d,_,w in
                            precondition(d == .four && w.number==1 && w.holdoff == .us10000)
                        }
                        rejected { _=try SD200InputRequest(path+["hold20000us","arm1"],target:setup.current) }
                        rejected { _=try SD200InputRequest(path+["arm1","hold2500us"],target:setup.current) }
                        let sharedWait=SD200Plan(target:setup.current,action:.jointInput,sense:ca,inputHoldoff:.us2500)
                        if setup.current.version>=178 {
                            let request=try sharedWait.arguments(before:stages[6],folder:folder)
                            precondition(request.last=="hold2500us")
                        } else {
                            rejected { _=try sharedWait.arguments(before:stages[6],folder:folder) }
                        }
                        rejected { _=try SD200Plan(target:setup.current,action:.input("A"),sense:ca,inputDepth:.one,inputHoldoff:.us2500)
                            .arguments(before:stages[6],folder:folder) }
                    }
                    rejected { _=try SD200InputRequest(path+["arm2"],target:setup.current) }
                    #endif
                    if setup.current.version>=168 {
                        #if PXIE_NATIVE_DESK
                        let names=["desk-input-disconnected","A","0xa","0xb"]+ca.arguments+["pre25","hold2500us"]
                        #endif
                        for i in 1...PXIeInputArmLimit {
                            let prior=InputWait(i,holdoff:.us2500,series:true)!
                            let closed=InputReport.publication(ca,2,39,23100,1378,origin:.quarter,wait:prior,receiverIdle:true)
                            let snapshot=status(x.merging(closed){_,v in v},other:y)
                            let idle=try SD200Target(snapshot)
                            precondition(idle.actions(seconds:4).contains(.input("A"))==(i<4))
                            let again=SD200Plan(target:idle,action:.input("A"),sense:ca,inputOrigin:.quarter,
                                                inputArm:i+1,inputHoldoff:.us2500,inputSeries:true)
                            if i<4 {
                                let args=try again.arguments(before:snapshot,folder:folder)
                                precondition(args.suffix(4).elementsEqual(["pre25","hold2500us","series"+String(i+1),folder.path]))
                                #if PXIE_NATIVE_DESK
                                let direct=try SD200InputRequest(names+["series"+String(i+1)],target:idle)
                                precondition(direct.series && direct.arm==i+1 && direct.holdoff == .us2500)
                                try again.dispatchInput { role,_,_,d,o,w in
                                    precondition(role.rawValue=="A" && d == .two && o == .quarter && w.repeated && w.number==i+1)
                                }
                                rejected { _=try SD200InputRequest(names+["arm"+String(i+1)],target:idle) }
                                rejected { _=try SD200InputRequest(names+["series"+String(i)],target:idle) }
                                #endif
                            } else {
                                rejected { _=try again.arguments(before:snapshot,folder:folder) }
                            }
                            for n in 0...1 {
                                let expired=InputReport.publication(ca,n,70,40900,0,origin:.quarter,wait:prior)
                                let stop=try SD200Target(status(x.merging(expired){_,v in v},other:y))
                                precondition(!stop.actions(seconds:4).contains(.input("A")))
                            }
                            rejected { _=try SD200Plan(target:idle,action:.input("A"),sense:ca,inputOrigin:.quarter,
                                inputArm:i+1,inputHoldoff:.us5000,inputSeries:true).arguments(before:snapshot,folder:folder) }
                        }
                        print("SD200 saved pairs: four explicit ordinals, terminal expiry and unchanged settings")
                    }
                    for i in 1...PXIeInputArmLimit {
                        let wait=InputWait(i,canWait:i<PXIeInputArmLimit)!
                        let active=InputReport.publication(ca,0,61,40387,0,depth:depth,origin:origin,wait:wait)
                        let a=x.merging(active){_,v in v}
                        let snapshot=status(a,other:y)
                        let idle=try SD200Target(snapshot)
                        precondition(idle.actions(seconds:4).contains(.input("A"))==wait.canWait)
                        precondition(idle.actions(seconds:4).contains(.input("B")))
                        let pass=i+1
                        let plan=SD200Plan(target:idle,action:.input("A"),sense:ca,
                                          inputDepth:depth,inputOrigin:origin,inputArm:pass)
                        if !wait.canWait {
                            rejected { _=try plan.arguments(before:snapshot,folder:folder) }
                            break
                        }
                        let args=try plan.arguments(before:snapshot,folder:folder)
                        precondition(args.suffix(4).elementsEqual(["4r","pre25","arm"+String(pass),folder.path]))
                        precondition(!SD200Plan.acceptsCache(args) && !ScopeHost.accepts(args))
                        for other in [0,1,i,pass+1] {
                            rejected { _=try SD200Plan(target:idle,action:.input("A"),sense:ca,
                                                       inputDepth:depth,inputOrigin:origin,inputArm:other)
                                .arguments(before:snapshot,folder:folder) }
                        }
                        for key in ["InputArm","InputCanWait","InputObservedUS","InputMaster"] {
                            var altered=a
                            altered.removeValue(forKey:key)
                            rejected { _=try SD200Target(status(altered,other:y)) }
                        }
                        rejected { _=try plan.arguments(before:stages[6],folder:folder) }
                        rejected { _=try SD200Plan(target:idle,action:.input("A"),sense:ca,inputDepth:.one,
                                                    inputOrigin:origin,inputArm:pass).arguments(before:snapshot,folder:folder) }
                        rejected { _=try SD200Plan(target:idle,action:.input("A"),sense:ca,inputDepth:depth,
                                                    inputOrigin:.half,inputArm:pass).arguments(before:snapshot,folder:folder) }
                        rejected { _=try SD200Plan(target:idle,action:.input("A"),sense:cb,inputDepth:depth,
                                                    inputOrigin:origin,inputArm:pass).arguments(before:snapshot,folder:folder) }
                        let b=y.merging(InputReport.publication(cb,0,61,40308,0,wait:wait)){_,v in v}
                        let both=status(a,other:b)
                        let last=try SD200Target(both)
                        precondition(last.actions(seconds:4)==[.input("B")])
                        let second=SD200Plan(target:last,action:.input("B"),sense:cb,inputArm:pass)
                        let next=try second.arguments(before:both,folder:folder)
                        precondition(next.suffix(2).elementsEqual(["arm"+String(pass),folder.path]))
                        rejected { _=try plan.arguments(before:both,folder:folder) }
                        #if PXIE_NATIVE_DESK
                        let arg=path+["arm"+String(pass)]
                        let direct=try SD200InputRequest(arg,target:idle)
                        precondition(direct.arm==pass && direct.choice==ca)
                        try plan.dispatchInput { role,ids,choice,d,o,nextWait in
                            precondition(role.rawValue=="A" && ids==["0xa","0xb"] && choice==ca &&
                                         d==depth && o==origin && nextWait.number==pass)
                        }
                        try second.dispatchInput { role,_,choice,d,o,nextWait in
                            precondition(role.rawValue=="B" && choice==cb && d == .two && o == .standard && nextWait.number==pass)
                        }
                        rejected {
                            try SD200Plan(target:idle,action:.input("A"),sense:ca,inputDepth:depth,
                                          inputOrigin:origin,inputArm:i).dispatchInput { _,_,_,_,_,_ in
                                preconditionFailure("stale command reached the typed receiver")
                            }
                        }
                        rejected { _=try SD200InputRequest(arg,target:last) }
                        rejected { _=try SD200InputRequest(path,target:idle) }
                        rejected { _=try SD200InputRequest(path+["arm"+String(i)],target:idle) }
                        rejected { _=try SD200InputRequest(arg+["arm1"],target:idle) }
                        #endif
                        let partial=x.merging(InputReport.publication(ca,1,61,40387,0,depth:depth,
                            origin:origin,wait:InputWait(i)!)){_,v in v}
                        let blocked=try SD200Target(status(partial,other:y))
                        precondition(blocked.actions(seconds:4)==[.input("B")])
                        var falseFlag=partial
                        falseFlag["InputCanWait"]=1
                        rejected { _=try SD200Target(status(falseFlag,other:y)) }
                    }
                    print("SD200 manual waits: four ordinals, both cards, unchanged trigger and last-card ownership")
                }
                let completed=InputReport.publication(ca,2,13,6500,1380)
                let expired=InputReport.publication(cb,1,80,40031,0)
                let doneA=x.merging(completed){_,v in v},doneB=y.merging(expired){_,v in v}
                let aState=status(doneA,other:y),abState=status(doneA,other:doneB)
                let awaitingB=try SD200Target(aState),done=try SD200Target(abState)
                precondition(awaitingB.actions(seconds:4)==[.input("B")] && done.actions(seconds:4).isEmpty)
                precondition(setup.current.actions(seconds:4).contains(.input("A")))
                precondition(!PairedAnalogTrial.mayArm([doneA,y]) && FullAnalogTrial.next([doneA,y])==nil)
                rejected { _=try SD200Target(status(x,other:doneB)) }
                for (name,span,current,before) in [("A",rangeA,setup.current,stages[6]),
                                                    ("B",rangeB,awaitingB,aState)] {
                    let action=SD200Action.input(name)
                    var settings=SenseChoice.choices(rangeMV:span,receiver:true)
                    if current.version>=159 {
                        for i in 0...1 {
                            for slope in [false,true] {
                                for n in [-99,-41,-3,1,39,91,99] {
                                    let value=SenseChoice.request(rangeMV:span,input:i,rising:slope,steps:n)!
                                    precondition(value.levelUV==n*span*5/2 && value.key&0xf000==0xe000)
                                    settings.append(value)
                                }
                            }
                        }
                    }
                    for mask in 1...3 {
                        let paths=SenseChoice.choices(rangeMV:span,receiver:true,acMask:mask)
                        let cases=paths.filter { [1,32,352,495,512,515,520,671].contains($0.key&0xffffff) }
                        precondition(!cases.isEmpty && paths.allSatisfy { $0.acMask==mask })
                        settings+=cases
                    }
                    for load in 1...3 {
                        for mask in 0...3 {
                            let paths=SenseChoice.choices(rangeMV:span,receiver:true,acMask:mask,loadMask:load)
                            precondition(paths.isEmpty==(span>5000))
                            let cases=paths.filter { [1,32,512,515,671].contains($0.key&0xffffff) }
                            precondition(cases.allSatisfy { $0.acMask==mask && $0.loadMask==load })
                            settings+=cases
                        }
                    }
                    #if PXIE_NATIVE_DESK
                    let partial=["desk-input-disconnected",name,"0xa","0xb","0","rising","0"]
                    if current.version>=159 {
                        let fine=Array(partial.dropLast())+[SenseChoice.millivolts(span*5/2),"h1","8r","pre75"]
                        let direct=try SD200InputRequest(fine,target:current)
                        precondition(direct.choice.levelUV==span*5/2 && direct.choice.hysteresis == .narrow &&
                                     direct.depth == .eight && direct.origin == .threeQuarters)
                        for text in ["-0","+0.125","0.1250","0.125e0","NaN","0.001"] {
                            rejected { _=try SD200InputRequest(Array(partial.dropLast())+[text],target:current) }
                        }
                    }
                    for depth in [InputDepth.one,.four,.eight,.sixteen] {
                        if current.version<depth.minimumVersion {
                            rejected { _=try SD200InputRequest(partial+depth.suffix,target:current) }
                        } else {
                            let request=try SD200InputRequest(partial+depth.suffix,target:current)
                            precondition(request.depth==depth && request.name==name)
                            let selected=SD200Plan(target:current,action:action,sense:request.choice,inputDepth:depth)
                            let cmd=try selected.arguments(before:before,folder:folder)
                            precondition(Array(cmd.dropFirst(4).dropLast())==Array(partial.dropFirst(4))+depth.suffix)
                            precondition(!SD200Plan.acceptsCache(cmd) && !ScopeHost.accepts(cmd))
                        }
                    }
                    for o in InputOrigin.allCases where o != .standard {
                        for d in InputDepth.allCases {
                            let args=partial+d.suffix+o.suffix
                            if current.version<158 || current.version<d.minimumVersion {
                                rejected { _=try SD200InputRequest(args,target:current) }
                            } else {
                                let req=try SD200InputRequest(args,target:current)
                                precondition(req.depth==d && req.origin==o && req.name==name)
                                let p=SD200Plan(target:current,action:action,sense:req.choice,inputDepth:d,inputOrigin:o)
                                let cmd=try p.arguments(before:before,folder:folder)
                                precondition(Array(cmd.dropFirst(4).dropLast())==Array(args.dropFirst(4)))
                                precondition(!SD200Plan.acceptsCache(cmd) && !ScopeHost.accepts(cmd))
                            }
                        }
                    }
                    for tail in [["pre0"],["pre025"],["pre100"],["pre25","1r"],["pre50","pre25"],
                                 ["2r","pre75"],["pre75","ac0"],["PRE50"],["pre75 "],["2r"],["4R"],["6r"],["12r"],["016r"],["16r","arm5"],["16r","pre25","series2"],["16r","hold2500us"],["08r"],[" 8r"],["4r","4r"],["4r","ac0"],["8r","h5"]] {
                        rejected { _=try SD200InputRequest(partial+tail,target:current) }
                    }
                    for width in ["h1","h5","h10"] {
                        let arg=["-1","2","ac1",width]
                        let selected=try SD200InputRequest(partial+arg,target:current)
                        precondition(selected.choice.hysteresis.argument==width && selected.choice.acMask==2)
                        let armed=SD200Plan(target:current,action:.input(name),sense:selected.choice)
                        let actual=try armed.arguments(before:before,folder:folder)
                        precondition(Array(actual.dropFirst(4).dropLast())==["0","rising","0"]+arg)
                    }
                    for bad in [["50r0","ac0"],["ac1","50r01","50r1"],["50r0","50r0"],["50r2"],["50r10"],["50R0"]] {
                        rejected { _=try SD200InputRequest(partial+bad,target:current) }
                    }
                    for bad in ["AC1","ac","ac2","ac10","ac11"," ac1","ac01 ","","dc"] {
                        rejected { _=try SD200InputRequest(partial+[bad],target:current) }
                    }
                    #endif
                    for c in settings {
                        let plan=SD200Plan(target:current,action:action,sense:c)
                        if c.key>=512 {
                            rejected { _=try SD200Plan(target:current,action:.sense(name),sense:c)
                                .arguments(before:before,folder:folder) }
                        }
                        let args=try plan.arguments(before:before,folder:folder)
                        let prefix=[InputReport.command,name,"0xa","0xb"]
                        precondition(args==prefix+c.arguments+[folder.path])
                        precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                        rejected { _=try plan.arguments(before:abState,folder:folder) }
                        #if PXIE_NATIVE_DESK
                        let desk=["desk-input-disconnected",name,"0xa","0xb"]+c.arguments
                        let request=try SD200InputRequest(desk,target:current)
                        precondition(request.choice==c && request.name==name)
                        rejected { _=try SD200InputRequest(desk+[folder.path],target:current) }
                        rejected { _=try SD200InputRequest(desk,target:done) }
                        rejected { _=try SD200InputRequest(args,target:current) }
                        #endif
                    }
                    rejected { _=try SD200Plan(target:current,action:action).arguments(before:before,folder:folder) }
                    let wrong=SenseChoice.standard(name,rangeMV:span==1000 ? 5000:1000)
                    rejected { _=try SD200Plan(target:current,action:action,sense:wrong)
                        .arguments(before:before,folder:folder) }
                    precondition(SD200Plan.acceptsCache([InputReport.cache,name]))
                    precondition(!ScopeHost.accepts([InputReport.cache,name]))
                }
                for key in completed.keys {
                    var torn=doneA
                    torn.removeValue(forKey:key)
                    rejected { _=try SD200Target(status(torn,other:y)) }
                    torn=doneB
                    torn[key]=Int.max
                    rejected { _=try SD200Target(status(doneA,other:torn)) }
                }
                do {
                    func local(_ mv:Int)->[String:Int] {
                        let preset=TomicFrontPreset(rangeMV:mv,bandMHz:20,version:version)!
                        return ManualReport.publication(key:preset.field,range:mv,polls:41,elapsed:6600,transfers:1378,
                                                       receiver:version>=133 ? 0x3c076:nil)
                    }
                    let left=x.merging(local(rangeA)){_,new in new}, right=y.merging(local(rangeB)){_,new in new}
                    let single=status(left,other:y),both=status(left,other:right)
                    let pending=try SD200Target(single), pair=try SD200Target(both)
                    let stepAllowed=rangeA==2000 && rangeB==2000
                    precondition(setup.current.actions(seconds:4).contains(.returnStep("A"))==stepAllowed)
                    if stepAllowed {
                        func stimulus(_ name:String) -> [String:Int] {
                            ManualReport.publication(key:ReturnChange.key(name),range:2000,
                                                     polls:36,elapsed:34600,transfers:1378)
                        }
                        let lhs=x.merging(stimulus("A")){_,v in v},rhs=y.merging(stimulus("B")){_,v in v}
                        let started=try SD200Target(status(lhs,other:y))
                        let completed=try SD200Target(status(lhs,other:rhs))
                        precondition(started.actions(seconds:4)==[.returnStep("B")] && completed.actions(seconds:4).isEmpty)
                        rejected {_=try SD200Target(status(left,other:rhs))}
                        rejected {_=try SD200Target(status(lhs,other:right))}
                        for (name,target,before) in [("A",setup.current,stages[6]),("B",started,status(lhs,other:y))] {
                            let action=SD200Action.returnStep(name)
                            let args=try SD200Plan(target:target,action:action).arguments(before:before,folder:folder)
                            precondition(args==[ManualReport.stepCommand,name,"0xa","0xb",folder.path])
                            precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                            #if PXIE_NATIVE_DESK
                            let cmd=["desk-return-disconnected",name,"0xa","0xb"]
                            let req=try SD200ManualRequest(cmd,target:target)
                            precondition(req.name==name && req.change)
                            rejected { _=try SD200ManualRequest(cmd+[folder.path],target:target) }
                            rejected { _=try SD200ManualRequest(cmd,target:pending) }
                            rejected { _=try SD200ManualRequest(cmd,target:completed) }
                            #endif
                        }
                    }
                    precondition(setup.current.actions(seconds:4).contains(.manual("A")))
                    precondition(pending.actions(seconds:4)==[.manual("B")])
                    precondition(pair.actions(seconds:4)==(version>=133 ? [.manual("A")]:[]))
                    if version>=133 {
                        var a=left,b=right
                        for round in 2...4 {
                            for name in ["A","B"] {
                                let before=status(a,other:b)
                                let target=try SD200Target(before)
                                let next=ManualReport.continuation([a,b])
                                precondition(next?.card==name && next?.round==round)
                                precondition(target.actions(seconds:4)==[.manual(name)])
                                let plan=SD200Plan(target:target,action:.manual(name),position:TomicPosition(-3,4)!)
                                let args=try plan.arguments(before:before,folder:folder)
                                precondition(args==[ManualReport.repeatCommand,name,"0xa","0xb",folder.path,String(round),"-3","4"])
                                precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                                #if PXIE_NATIVE_DESK
                                let cmd=["desk-manual-repeat-disconnected",name,"0xa","0xb"]
                                let req=try SD200ManualRequest(cmd+[String(round),"-3","4"],target:target)
                                precondition(req.round==round && req.position==TomicPosition(-3,4)!)
                                for mask in 1...3 {
                                    let held=TomicPosition(0,0,acMask:mask)!
                                    let request=try SD200ManualRequest(cmd+[String(round)]+held.arguments,target:target)
                                    precondition(request.round==round && request.position==held)
                                    let plan=SD200Plan(target:target,action:.manual(name),position:held)
                                    let desired=try plan.arguments(before:before,folder:folder)
                                    precondition(desired==Array(args.dropLast(2))+held.arguments)
                                }
                                if (name=="A" ? rangeA:rangeB)<=5000 {
                                    let hold=TomicPosition(0,0,acMask:2,loadMask:3)!
                                    let native=try SD200ManualRequest(cmd+[String(round)]+hold.arguments,target:target)
                                    precondition(native.round==round && native.position==hold)
                                    let loaded=try SD200Plan(target:target,action:.manual(name),position:hold)
                                        .arguments(before:before,folder:folder)
                                    precondition(loaded==Array(args.dropLast(2))+hold.arguments)
                                }
                                for value in ["1","5","-1","0"+String(round),String(round-1),String(round+1)] {
                                    rejected {_=try SD200ManualRequest(cmd+[value],target:target)}
                                }
                                rejected {_=try SD200ManualRequest(["desk-manual-disconnected",name,"0xa","0xb"],target:target)}
                                #endif
                                if name=="A" { a["ManualRound"]=round } else { b["ManualRound"]=round }
                                rejected {_=try plan.arguments(before:status(a,other:b),folder:folder)}
                            }
                        }
                        precondition(ManualReport.continuation([a,b])==nil)
                        let done=try SD200Target(status(a,other:b))
                        precondition(done.actions(seconds:4).isEmpty)
                        for bad in [0,2,3,4,5,Int.max] {
                            var x=right
                            x["ManualRound"]=bad
                            rejected {_=try SD200Target(status(left,other:x))}
                        }
                        var idle=left
                        idle["ManualReceiver"]=2
                        let final=try SD200Target(status(idle,other:right))
                        precondition(final.actions(seconds:4).isEmpty)
                    }
                    if version>=182 {
                        func multi(_ n:InputDepth,_ lane:[String:Int],_ mv:Int)->[String:Int] {
                            let preset=TomicFrontPreset(rangeMV:mv,bandMHz:20,version:version)!
                            let report=ManualReport.publication(key:preset.field,range:mv,polls:n.rawValue*18,
                                elapsed:n.rawValue*3410,transfers:n.frames+1,receiver:0x3c076,depth:n)
                            return lane.merging(report){_,value in value}
                        }
                        if version>=197 {
                            let a=multi(.sixteen,x,rangeA),b=multi(.sixteen,y,rangeB)
                            precondition(ManualReport.count([a,b])==2 && ManualReport.continuation([a,b])==nil)
                            let next=try SD200Target(status(a,other:y))
                            precondition(next.actions(seconds:4)==[.manual("B")])
                            let end=try SD200Target(status(a,other:b))
                            precondition(end.actions(seconds:4).isEmpty)
                            for invalid in [16000,32213,80000] {
                                var broken=a
                                broken["InputObservedUS"]=invalid
                                rejected {_=try SD200Target(status(broken,other:y))}
                            }
                        }
                        let a=multi(.four,x,rangeA),b=multi(.eight,y,rangeB)
                        let middle=status(a,other:y),all=status(a,other:b)
                        let next=try SD200Target(middle),ended=try SD200Target(all)
                        precondition(next.actions(seconds:4)==[.manual("B")] && ended.actions(seconds:4).isEmpty)
                        precondition(ManualReport.count([a,b])==2 && ManualReport.continuation([a,b])==nil)
                        for key in ["InputTarget","InputRecords","InputPages","InputFrames","InputEventBytes","InputTransfers","ManualRound"] {
                            var bad=b
                            bad[key]=a[key]==b[key] ? 2:a[key]
                            rejected { _=try SD200Target(status(a,other:bad)) }
                        }
                        for (name,t,initial) in [("A",setup.current,stages[6]),("B",next,middle)] {
                            for d in [InputDepth.four,.eight,.sixteen] where d.localAllowed(version) {
                                let steps=TomicPosition(-3,2)!
                                let run=SD200Plan(target:t,action:.manual(name),position:steps,localDepth:d)
                                let args=try run.arguments(before:initial,folder:folder)
                                let label=String(d.rawValue)+"r"
                                precondition(args==[ManualReport.slotsCommand,name,"0xa","0xb",folder.path,label]+steps.arguments)
                                precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                                rejected { _=try SD200Plan(target:t,action:.input(name),localDepth:d)
                                    .arguments(before:initial,folder:folder) }
                                rejected { _=try SD200Plan(target:pair,action:.manual("A"),localDepth:d)
                                    .arguments(before:both,folder:folder) }
                                #if PXIE_NATIVE_DESK
                                let prefix=["desk-manual-slots-disconnected",name,"0xa","0xb"]
                                let command=prefix+[label]+steps.arguments
                                let parsed=try SD200ManualRequest(command,target:t)
                                precondition(parsed.position==steps && parsed.depth==d && parsed.round==1 && parsed.name==name)
                                for item in ["1r","2r","04r","4","8r ","016r","12r","16R","hold5000us","pre25"] {
                                    rejected { _=try SD200ManualRequest(prefix+[item],target:t) }
                                }
                                rejected { _=try SD200ManualRequest(command,target:ended) }
                                rejected { _=try SD200ManualRequest(command+[folder.path],target:t) }
                                rejected { _=try SD200ManualRequest(command,target:pair) }
                                #endif
                            }
                        }
                        rejected { _=try SD200Plan(target:setup.current,action:.manual("A"),localDepth:.one)
                            .arguments(before:stages[6],folder:folder) }
                    }
                    precondition(InputReport.count([left,y])==0 && InputReport.next([left,y])==nil)
                    precondition(ManualReport.next([doneA,y])==nil && ManualReport.next([left,right])==nil)
                    rejected { _=try SD200Target(status(x,other:right)) }
                    rejected { _=try SD200Target(status(doneA,other:right)) }
                    rejected { _=try SD200Target(status(left,other:doneB)) }
                    for (name,current,before) in [("A",setup.current,stages[6]),("B",pending,single)] {
                        let plan=SD200Plan(target:current,action:.manual(name))
                        let args=try plan.arguments(before:before,folder:folder)
                        precondition(args==[ManualReport.command,name,"0xa","0xb",folder.path])
                        for i in -4...4 {
                            for j in -4...4 {
                                let offset=TomicPosition(i,j)!
                                let candidate=SD200Plan(target:current,action:.manual(name),position:offset)
                                let cmd=try candidate.arguments(before:before,folder:folder)
                                precondition(cmd==args+offset.arguments && !ScopeHost.accepts(cmd))
                                var item=name=="A" ? left:right
                                item["InputKey"]=offset.key(preset:item["InputKey"]!,version:version)
                                let state=name=="A" ? [item,y]:[left,item]
                                precondition(ManualReport.count(state)==(name=="A" ? 1:2))
                                #if PXIE_NATIVE_DESK
                                let native=try SD200ManualRequest(
                                    ["desk-manual-disconnected",name,"0xa","0xb"]+offset.arguments,target:current)
                                precondition(native.position==offset && native.name==name && !native.change)
                                #endif
                            }
                        }
                        let span=name=="A" ? rangeA:rangeB
                        for term in 1...3 {
                            let offset=TomicPosition(0,span==5000 ? 0:4,acMask:term==3 ? 0:term,loadMask:term)!
                            let candidate=SD200Plan(target:current,action:.manual(name),position:offset)
                            #if PXIE_NATIVE_DESK
                            let cmd=["desk-manual-disconnected",name,"0xa","0xb"]+offset.arguments
                            #endif
                            if span>5000 {
                                rejected { _=try candidate.arguments(before:before,folder:folder) }
                                #if PXIE_NATIVE_DESK
                                rejected { _=try SD200ManualRequest(cmd,target:current) }
                                #endif
                            } else {
                                let parsed=try candidate.arguments(before:before,folder:folder)
                                precondition(parsed==args+offset.arguments && !ScopeHost.accepts(parsed))
                                #if PXIE_NATIVE_DESK
                                let native=try SD200ManualRequest(cmd,target:current)
                                precondition(native.position==offset && native.name==name)
                                #endif
                            }
                            if span==5000 {
                                let bad=TomicPosition(-1,2,loadMask:term)!
                                rejected { _=try SD200Plan(target:current,action:.manual(name),position:bad)
                                    .arguments(before:before,folder:folder) }
                                #if PXIE_NATIVE_DESK
                                rejected { _=try SD200ManualRequest(Array(cmd.prefix(4))+bad.arguments,target:current) }
                                #endif
                            }
                        }
                        for action in [SD200Action.input(name),.returnStep(name),.duo] {
                            rejected { _=try SD200Plan(target:current,action:action,position:TomicPosition(1,1)!)
                                .arguments(before:before,folder:folder) }
                        }
                        let fs=FileManager.default, dirName=UUID().uuidString
                        let trial=fs.temporaryDirectory.appendingPathComponent(dirName,isDirectory:true)
                        try plan.createOutputDirectoryIfNeeded(trial)
                        defer { try? fs.removeItem(at:trial) }
                        let contents=try fs.contentsOfDirectory(atPath:trial.path)
                        let attributes=try fs.attributesOfItem(atPath:trial.path)
                        precondition(contents.isEmpty && (attributes[.posixPermissions] as? NSNumber)?.intValue==0o700)
                        rejected { try plan.createOutputDirectoryIfNeeded(trial) }
                        precondition(SD200Plan.acceptsCache([ManualReport.cache,name]))
                        precondition(!ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                        rejected { _=try plan.arguments(before:both,folder:folder) }
                        rejected { _=try SD200Plan(target:current,action:.manual(name),sense:ca)
                            .arguments(before:before,folder:folder) }
                        #if PXIE_NATIVE_DESK
                        let desk=["desk-manual-disconnected",name,"0xa","0xb"]
                        let request=try SD200ManualRequest(desk,target:current)
                        precondition(request.name==name)
                        for mask in 1...3 {
                            for held in [TomicPosition(0,0,acMask:mask)!,TomicPosition(-2,4,acMask:mask)!] {
                                let request=try SD200ManualRequest(desk+held.arguments,target:current)
                                precondition(request.position==held && request.name==name && !request.change)
                                let next=SD200Plan(target:current,action:.manual(name),position:held)
                                let desired=try next.arguments(before:before,folder:folder)
                                precondition(desired==args+held.arguments)
                            }
                        }
                        for bad in ["ac","AC1"," ac0","ac10","ac0 ","ac11","ac2","dc",""] {
                            rejected { _=try SD200ManualRequest(desk+["0","0",bad],target:current) }
                        }
                        for wrong in [desk+[folder.path],desk+ca.arguments,[desk[0],name,"0xb","0xa"],
                                      desk+["0","0"],desk+["1","5"],desk+["-1","04"],desk+["-0","1"],
                                      ["desk-return-disconnected",name,"0xa","0xb","1","-1"]] {
                            rejected { _=try SD200ManualRequest(wrong,target:current) }
                        }
                        rejected { _=try SD200ManualRequest(desk,target:pair) }
                        #endif
                    }
                    for k in local(rangeA).keys {
                        var a=left
                        a.removeValue(forKey:k)
                        rejected { _=try SD200Target(status(a,other:y)) }
                        var b=right
                        b[k]=Int.max
                        rejected { _=try SD200Target(status(left,other:b)) }
                    }
                }
                func quiet(_ mv:Int,_ key:Int) -> [String:Int] {
                    ["SenseReady":1,"SenseFailure":0,"SenseStage":10,"SenseFlags":0x7d7f,"SenseReturned":1,
                     "SenseAt":0,"SenseObserved":0,"SenseMask":65535,"SenseState":5,"SenseStopped":1,
                     "SenseAfterRecords":0,"SensePointCount":6,"SenseKey":key,"SenseRangeMV":mv,"SensePolls":7,
                     "SenseAfterRaw":0,"SenseCommands":29,"SenseSerialWrites":66,"SenseStatus":0xc03,
                     "SenseWaitUS":mv==50000 ? 194900:195100,"SenseElapsedUS":207444,"SenseReads":263,"SenseWrites":169,
                     "SenseRXBefore":2,"SenseRXActive":0x3c076,"SenseRXAfter":0x3c076]
                }
                let first=x.merging(quiet(rangeA,ca.key)){_,v in v}
                let last=y.merging(quiet(rangeB,cb.key)){_,v in v}
                rejected { _=try SD200Target(status(first,other:doneB)) }
                rejected { _=try SD200Target(status(doneA,other:last)) }
                rejected { _=try SD200Target(status(doneA.merging(quiet(rangeA,ca.key)){_,v in v},other:y)) }
                let half=status(first,other:y),end=status(first,other:last)
                let peer=try SD200Target(half),closed=try SD200Target(end)
                precondition(peer.actions(seconds:4)==[.sense("B")] && closed.actions(seconds:4).isEmpty)
                precondition(setup.current.actions(seconds:4).contains(.sense("A")))
                precondition(!PairedAnalogTrial.mayArm([first,y]) && FullAnalogTrial.next([first,y])==nil)
                rejected { _=try SD200Target(status(x,other:last)) }
                for (name,span,current,before) in [("A",rangeA,setup.current,stages[6]),("B",rangeB,peer,half)] {
                    let action=SD200Action.sense(name)
                    for value in SenseChoice.choices(rangeMV:span) {
                        let test=SD200Plan(target:current,action:action,sense:value)
                        let args=try test.arguments(before:before,folder:folder)
                        precondition(args==[SenseReport.command,name,"0xa","0xb"]+value.arguments &&
                            !ScopeHost.accepts(args) && !SD200Plan.acceptsCache(args))
                        rejected { _=try test.arguments(before:end,folder:folder) }
                        #if PXIE_NATIVE_DESK
                        let desk=["desk-sense-disconnected"]+args.dropFirst()
                        let decoded=try SD200SenseRequest(Array(desk),target:current)
                        precondition(decoded.name==name && decoded.choice==value)
                        rejected { _=try SD200SenseRequest(args,target:current) }
                        rejected { _=try SD200SenseRequest(Array(desk)+["x"],target:current) }
                        rejected { _=try SD200SenseRequest(Array(desk),target:closed) }
                        #endif
                    }
                    rejected { _=try SD200Plan(target:current,action:action).arguments(before:before,folder:folder) }
                    let wrong=SenseChoice.standard(name,rangeMV:span==1000 ? 2000:1000)
                    rejected { _=try SD200Plan(target:current,action:action,sense:wrong)
                        .arguments(before:before,folder:folder) }
                }
                for key in quiet(rangeA,ca.key).keys {
                    var torn=first
                    torn.removeValue(forKey:key)
                    rejected { _=try SD200Target(status(torn,other:y)) }
                }
                var bad=last
                bad["SenseAfterRecords"]=1
                rejected { _=try SD200Target(status(first,other:bad)) }
                bad=last;bad["SenseKey"]=Int.max
                rejected { _=try SD200Target(status(first,other:bad)) }
                var checked=first
                checked["Recheck"]=3
                rejected { _=try SD200Target(status(checked,other:y)) }
                _=try SD200Target(status(checked,other:last))
                try sharedInputs(setup.current,before:stages[6],folder:folder) { status($0,other:$1) }
                precondition(setup.current.actions(seconds:4).contains(.joint))
                let plan=SD200Plan(target:setup.current,action:.joint)
                do {
                    let cmd=try plan.arguments(before:stages[6],folder:folder)
                    precondition(cmd==["joint-edge-once","0xa","0xb",folder.path] && !ScopeHost.accepts(cmd))
                    let source=x.merging(PairedAnalogTrial.fields(0,phase:4,pages:106,transfers:1378,preset:TomicFrontPreset(snapshot:x)!.field)) { _,v in v }
                    let receiver=y.merging(PairedAnalogTrial.fields(1,phase:4,pages:106,transfers:1384,preset:TomicFrontPreset(snapshot:y)!.field)) { _,v in v }
                    let terminal=try SD200Target(status(source,other:receiver))
                    precondition(terminal.actions(seconds:4).isEmpty)
                    rejected { _=try plan.arguments(before:status(source,other:receiver),folder:folder) }
                    rejected { _=try SD200Target(status(source,other:y)) }
                    rejected { _=try SD200Target(status(receiver,other:source)) }
                    for k in source.keys where k.hasPrefix("Joint") {
                        var altered=source
                        altered.removeValue(forKey:k)
                        rejected { _=try SD200Target(status(altered,other:receiver)) }
                    }
                    for k in 1...68 {
                        let c=FullTriggerChoice(key:k)!
                        let pick=SD200Plan(target:setup.current,action:.joint,trigger:c)
                        if !c.allowed(rangeMV:rangeA) {
                            rejected { _=try pick.arguments(before:stages[6],folder:folder) }
                            var invalid=source
                            invalid["JointChoice"]=k
                            precondition(!PairedAnalogTrial.committed([invalid,receiver],expected:c))
                            continue
                        }
                        let args=try pick.arguments(before:stages[6],folder:folder)
                        precondition(args==cmd+c.arguments && !ScopeHost.accepts(args))
                        var selected=source
                        selected["JointChoice"]=k
                        precondition(PairedAnalogTrial.committed([selected,receiver],expected:c))
                        precondition(PairedAnalogTrial.committed([selected,receiver],expected:.standard("A"))==(k==33))
                    }
                    for k in [-1,0,69,Int.max] {
                        var wrong=source
                        wrong["JointChoice"]=k
                        rejected { _=try SD200Target(status(wrong,other:receiver)) }
                    }
                    var wrong=receiver
                    wrong["JointChoice"]=33
                    rejected { _=try SD200Target(status(source,other:wrong)) }
                    wrong=receiver
                    wrong["JointPreset"]=TomicFrontPreset(snapshot:y)!.field+16384
                    rejected { _=try SD200Target(status(source,other:wrong)) }
                }
            }
        }
        let edgeFiles=CommandLine.arguments.dropFirst().filter { $0.hasSuffix(".pxedge") }
        if edgeFiles.count==2 {
            let profiles=try edgeFiles.compactMap { name -> TomicProfile? in
                guard case .edge(let f,_)=try SD200Recording.open(URL(fileURLWithPath:name)),
                      f.capture.source=="fixture" else { return nil }
                return TomicProfile(f.capture.table,card:f.capture.card,registryID:f.capture.registryID)
            }
            if profiles.count==2 {
                let fresh=try SD200Target(status(ready,id:456,otherID:457))
                // The edge fixtures intentionally omit most 175/300 MHz rows.
                let second=TomicFrontPreset(rangeMV:50000,bandMHz:20)!
                var valid=try SD200AnalogSetup(target:fresh,a:50,b:5000,aSecond:second)
                try valid.advance(status(read,id:456,other:ready,otherID:457))
                try valid.advance(status(read,id:456,otherID:457))
                try valid.checkTables(profiles)
                let missing=TomicFrontPreset(rangeMV:50000,bandMHz:175)!
                for index in 0...1 {
                    var invalid=try SD200AnalogSetup(target:fresh,a:50,b:5000,
                        aSecond:index==0 ? missing:second,bSecond:index==1 ? missing:second)
                    try invalid.advance(status(read,id:456,other:ready,otherID:457))
                    try invalid.advance(status(read,id:456,otherID:457))
                    rejected { try invalid.checkTables(profiles) }
                    precondition(invalid.completed==2 && invalid.current.adjusted==0)
                }
                for mv in TomicProfile.testRanges {
                    let choices=SenseChoice.choices(rangeMV:mv)
                    let expected=mv==50 ? 64:[100,500].contains(mv) ? 128:248
                    precondition(choices.count==expected && Set(choices.map { $0.key }).count==expected)
                    if mv==50 {
                        precondition(Set(choices.map { abs($0.levelMV) })==Set((5...12).map(Double.init)))
                    }
                    var setup=try SD200AnalogSetup(target:fresh,a:mv,b:mv)
                    try setup.advance(status(read,id:456,other:ready,otherID:457))
                    try setup.advance(status(read,id:456,otherID:457))
                    try setup.checkTables(profiles)
                    rejected { try setup.checkTables(Array(profiles.reversed())) }
                }
            }
        }
        var rising = front
        rising.merge(["EdgeReady":1,"EdgeFailure":0,"EdgeFlags":0x7fff,"EdgeReturned":1,
                      "EdgeStage":10,"EdgeInput":0,"EdgeRising":1,"EdgePoints":PXIeEdgeCheckpoints]) { _,v in v }
        var falling = rising
        falling["EdgeInput"] = 1
        falling["EdgeRising"] = 0
        let qualified = try SD200Target(status(rising,other:falling))
        precondition(qualified.actions(seconds:4).isEmpty && qualified.frontTests==2 && qualified.edgeTests==2)
        var dma=rising
        dma.merge(AnalogCapture.fields) { _,v in v }
        dma["EdgeChoice"]=33
        var dmaB=falling
        dmaB.merge(AnalogCapture.fields) { _,v in v }
        dmaB["EdgeChoice"]=36
        let edgeA=SD200Action.edgeRecord("A"), edgeB=SD200Action.edgeRecord("B")
        let waiting=try SD200Target(status(dma,other:front))
        precondition(waiting.actions(seconds:4)==[edgeB])
        let complete=try SD200Target(status(dma,other:dmaB))
        precondition(complete.actions(seconds:4).isEmpty)
        precondition(SD200EdgeCache.cards(qualified).isEmpty && SD200EdgeCache.cards(waiting)==["A"])
        precondition(SD200EdgeCache.cards(complete)==["A","B"])
        for name in ["A","B"] {
            let args=try SD200EdgeCache.arguments(name,target:complete,before:status(dma,other:dmaB))
            precondition(args==["edge-record-cache",name] && !ScopeHost.accepts(args))
        }
        rejected { _=try SD200EdgeCache.arguments("B",target:waiting,before:status(dma,other:front)) }
        rejected { _=try SD200EdgeCache.arguments("A",target:waiting,before:status(dma,other:dmaB)) }
        rejected { _=try SD200EdgeCache.arguments("A",target:complete,before:status(dma,id:12,other:dmaB)) }
        for name in ["","a","B1","A/..","edge-record-a-once"] {
            rejected { _=try SD200EdgeCache.arguments(name,target:complete,before:status(dma,other:dmaB)) }
        }
        let r0=try SD200Target(status(front))
        let fullA=SD200Action.fullEdge("A"),fullB=SD200Action.fullEdge("B")
        let fastA=try SD200Plan(target:r0,action:fullA).arguments(before:status(front),folder:folder)
        precondition(fastA==["full-edge-a-once","0xa","0xb",folder.path] && !ScopeHost.accepts(fastA))
        var doneA=front,doneB=front
        doneA.merge(FullAnalogTrial.fields(0,transfers:1382,round:1,last:777_100)) { _,v in v }
        doneB.merge(FullAnalogTrial.fields(1,transfers:1378,round:1,last:777_101)) { _,v in v }
        let thenB=try SD200Target(status(doneA,other:front))
        precondition(thenB.actions(seconds:4)==[fullB] && AnalogTest.next([doneA,front])==nil)
        let fastB=try SD200Plan(target:thenB,action:fullB).arguments(before:status(doneA,other:front),folder:folder)
        precondition(fastB==["full-edge-b-once","0xa","0xb",folder.path] && !ScopeHost.accepts(fastB))
        let allFast=try SD200Target(status(doneA,other:doneB))
        var selections=Set<Int>()
        for input in 0...1 {
            for rising in [true,false] {
                for mv in stride(from:-40,through:40,by:5) {
                    let value=FullTriggerChoice(input:input,rising:rising,levelMV:mv)!
                    let args=[String(input),rising ? "rising":"falling",String(mv)]
                    precondition(selections.insert(value.key).inserted && value.arguments==args)
                    precondition(FullTriggerChoice(arguments:args)==value && FullTriggerChoice(key:value.key)==value)
                    let job=SD200Plan(target:r0,action:fullA,trigger:value)
                    let command=try job.arguments(before:status(front),folder:folder)
                    precondition(command==fastA+args && !ScopeHost.accepts(command))
                    let next=front.merging(FullAnalogTrial.fields(0,transfers:1382,choice:value,round:1,last:777_100)) { _,v in v }
                    let selected=try SD200Target(status(next,other:front))
                    let b=try SD200Plan(target:selected,action:fullB,trigger:value)
                        .arguments(before:status(next,other:front),folder:folder)
                    precondition(b==fastB+args && !ScopeHost.accepts(b))
                    var stale=next
                    stale["FastRising"]=rising ? 0:1
                    rejected { _=try SD200Target(status(stale,other:front)) }
                }
            }
        }
        precondition(selections==Set(1...68))
        for key in [Int.min,-1,0,69,65569,Int.max] { precondition(FullTriggerChoice(key:key)==nil) }
        for bad in [[],["0","rising"],["1","falling","0","extra"],["-1","rising","0"],["2","rising","0"],
                    ["0","either","0"],["0","rising","-0"],["01","falling","5"],["0","rising","41"],
                    ["1","falling","-45"],["1","falling","1"],["1","falling",String(Int.min)]] {
            precondition(FullTriggerChoice(arguments:bad)==nil)
        }
        rejected {
            _=try SD200Plan(target:r0,action:.analog(.edge,"A"),trigger:.standard("A"))
                .arguments(before:status(front),folder:folder)
        }
        precondition(allFast.actions(seconds:8)==[fullA])
        var successive=[doneA,doneB]
        for cycle in 2...PXIeFullPasses {
            for (index,action) in [fullA,fullB].enumerated() {
                let snapshot=status(successive[0],other:successive[1])
                let target=try SD200Target(snapshot)
                precondition(target.actions(seconds:8)==[action])
                let plan=SD200Plan(target:target,action:action)
                let key="full-edge-"+(index==0 ? "a":"b")+"-round-"+String(cycle)
                let args=try plan.arguments(before:snapshot,folder:folder)
                precondition(args.first==key && !ScopeHost.accepts(args) && plan.fullRound==cycle)
                precondition(FullAnalogTrial.commandRound(key,index==0 ? "A":"B")==cycle)
                let value=UInt64(1)<<40 | UInt64(100*cycle+index)
                successive[index].merge(FullAnalogTrial.fields(index,transfers:1380,round:cycle,last:value)) { _,v in v }
                precondition(FullAnalogTrial.last(successive[index])==value)
                rejected { _=try plan.arguments(before:status(successive[0],other:successive[1]),folder:folder) }
            }
        }
        let drained=try SD200Target(status(successive[0],other:successive[1]))
        precondition(drained.actions(seconds:8).isEmpty)
        rejected { _=try SD200Target(status(successive[0],other:doneB)) }
        rejected { _=try SD200Target(status(doneA,other:successive[1])) }
        for (k,num) in [("FastRound",0),("FastRound",5),("FastLastHi",1<<29),
                        ("FastLastLo",-1),("FastLastHi",-1),("FastLastLo",0)] {
            var malformed=doneA
            malformed[k]=num
            rejected { _=try SD200Target(status(malformed,other:front)) }
        }
        rejected { _=try SD200Plan(target:r0,action:fullB).arguments(before:status(front),folder:folder) }
        rejected { _=try SD200Target(status(front,other:doneB)) }
        rejected { _=try SD200Target(status(doneA,other:falling)) }
        rejected { _=try SD200Target(status(doneA,other:read)) }
        for key in FullAnalogTrial.fields(0,transfers:1382,round:1,last:777_100).keys {
            var missing=doneA
            missing.removeValue(forKey:key)
            rejected { _=try SD200Target(status(missing,other:front)) }
            var wrong=doneA
            wrong[key]=Int.max
            rejected { _=try SD200Target(status(wrong,other:front)) }
        }
        let firstArgs=try SD200Plan(target:r0,action:edgeA).arguments(before:status(front),folder:folder)
        let nextArgs=try SD200Plan(target:waiting,action:edgeB).arguments(before:status(dma,other:front),folder:folder)
        precondition(firstArgs==["edge-record-a-once","0xa"] && nextArgs==["edge-record-b-once","0xb"])
        precondition(!ScopeHost.accepts(firstArgs) && !ScopeHost.accepts(nextArgs))
        precondition(SD200AnalogPaths(r0).reference.contains(.init(cards:"A",kind:"internalShort",seconds:nil)))
        for key in 1...68 {
            let t=FullTriggerChoice(key:key)!
            let a=try SD200Plan(target:r0,action:edgeA,trigger:t).arguments(before:status(front),folder:folder)
            precondition(a==firstArgs+t.arguments && !ScopeHost.accepts(a) && !SD200Plan.acceptsCache(a))
            var receipt=dma
            receipt["EdgeChoice"]=key
            receipt["EdgeInput"]=t.input
            receipt["EdgeRising"]=t.rising ? 1:0
            let after=try SD200Target(status(receipt,other:front))
            let b=try SD200Plan(target:after,action:edgeB,trigger:t)
                .arguments(before:status(receipt,other:front),folder:folder)
            precondition(b==nextArgs+t.arguments && !ScopeHost.accepts(b) && !SD200Plan.acceptsCache(b))
            precondition(SD200AnalogPaths(after).reference==[.init(cards:"B",kind:"internalShort",seconds:nil)])
            for k in ["EdgeChoice","EdgeInput","EdgeRising"] {
                var broken=receipt
                broken[k]=k=="EdgeChoice" ? (key==68 ? 1:key+1):1-broken[k]!
                rejected { _=try SD200Target(status(broken,other:front)) }
                broken.removeValue(forKey:k)
                rejected { _=try SD200Target(status(broken,other:front)) }
            }
        }
        for key in [Int.min,-1,0,69,65569,Int.max] {
            var broken=dma
            broken["EdgeChoice"]=key
            rejected { _=try SD200Target(status(broken,other:front)) }
        }
        print("Short DMA: 136 plans, A before B, 414 missing or inconsistent fields rejected")
        rejected { _ = try SD200Target(status(dma,other:falling)) }
        rejected { _ = try SD200Target(status(rising,other:dmaB)) }
        for key in AnalogCapture.fields.keys {
            var corrupted=dma
            corrupted[key]=1+(corrupted[key] ?? 0)
            rejected { _ = try SD200Target(status(corrupted,other:front)) }
        }
        let paths = [(status(read),fa,"front-test-a-once","0xa"),(status(front,other:read),fb,"front-test-b-once","0xb"),
                     (status(front),ea,"edge-test-a-once","0xa"),(status(rising,other:front),eb,"edge-test-b-once","0xb")]
        for (current,action,key,rid) in paths {
            let t = try SD200Target(current)
            if action==ea {
                precondition(Array(t.actions(seconds:4).prefix(3))==[fullA,ea,edgeA])
            } else if action==fa {
                precondition(Array(t.actions(seconds:4).prefix(5))==[ta,.tick("A"),.tick("A",.tone),.launch,fa])
            } else {
                precondition(t.actions(seconds:4).first == action)
            }
            let args = try SD200Plan(target:t,action:action).arguments(before:current,folder:folder)
            precondition(args==[key,rid] && !ScopeHost.accepts(args))
            if action==fb || action==eb { precondition(t.actions(seconds:4)==[action]) }
            for other in [fa,fb,ea,eb] where action != other {
                rejected { _ = try SD200Plan(target:t,action:other).arguments(before:current,folder:folder) }
            }
        }
        var crossed = front
        crossed["AnalogMask1"]=3
        rejected { _ = try SD200Target(status(crossed)) }
        rejected { _ = try SD200Target(status(read,other:front)) }
        rejected { _ = try SD200Target(status(rising,other:read)) }
        rejected { _ = try SD200Target(status(rising,other:rising)) }
        rejected { _ = try SD200Target(status(falling,other:rising)) }
        rejected { _ = try SD200Target(status(front,other:falling)) }
        var atZero = read
        atZero["CalBase"]=0x500
        let bothAtZero=try SD200Target(status(atZero))
        precondition(bothAtZero.tables==2)
        for (offset,changes) in [(0,8),(0x4fc,8),(0x504,8),(0x500,7),(0x500,9),(0x9004,9)] {
            var bad=atZero
            bad["CalBase"]=offset
            bad["CalChanges"]=changes
            rejected { _ = try SD200Target(status(bad)) }
        }
        for key in ["CalFailure","CalReady","CalMatched","CalRestored","CalUniform","CalBase","CalChanges","CalCount"] {
            var bad = read
            bad.removeValue(forKey:key)
            rejected { _ = try SD200Target(status(bad)) }
        }
        rejected { _ = try SD200Target(status(ready,other:read)) }
        rejected { _ = try SD200Plan(target:normal,action:b).arguments(before:status(ready),folder:folder) }
        rejected { _ = try SD200Plan(target:one,action:a).arguments(before:status(read,other:ready),folder:folder) }
        precondition(normal.actions(seconds: -1) == [a,.shared, .independent(1), .duo])
        let both=SD200Plan(target:normal,action:.duo)
        let plot=SD200StreamMonitor(.duo)!
        var buf=Data(count:PXIeStreamWindowBytes)
        buf[1]=0x80
        buf[8]=0xc0
        buf[9]=0x7f
        buf[PXIeStreamBlockBytes+1]=0x80
        func push(_ name:String,_ i:Int,_ divisor:Int=2500) {
            plot.push(.init(name:name,index:i,target:1042,divisor:divisor,bytes:buf))
        }
        push("B",0)
        push("A",0)
        push("B",1)
        push("B",0,1250)
        precondition(plot.snapshot().isEmpty)
        push("A",1)
        push("B",1)
        push("B",0)
        push("A",2)
        let shots=plot.snapshot()
        precondition(shots.map(\.index)==[1,1] && shots.map(\.name)==["A","B"])
        let bins=shots[0].bins(0)
        precondition(bins.count==128 && bins[0].low == -512 && bins[0].high==511 &&
                     bins[127].low==0 && shots[0].bins(1)[0].high==0 && shots[0].bins(4).isEmpty)
        let solo=SD200StreamMonitor(.stream("B",8,1,nil))!
        solo.push(shots[1])
        precondition(solo.snapshot().count==1 && SD200StreamMonitor(.joint)==nil)
        let duoArgs=try both.arguments(before:status(ready),folder:folder)
        precondition(duoArgs==["duo-stream-disconnected","0xa","0xb",folder.path] && !ScopeHost.accepts(duoArgs))
        let startPlan=SD200Plan(target:normal,action:.duo,duoSeconds:20,duoStart:true)
        let startArgs=try startPlan.arguments(before:status(ready),folder:folder)
        precondition(startArgs==duoArgs+["20s-pxi0"] && !ScopeHost.accepts(startArgs))
        rejected { _=try SD200Plan(target:normal,action:a,duoStart:true).arguments(before:status(ready),folder:folder) }
        for t in RingReport.duoDurations {
            if [20,150,900].contains(t) {
                let started=SD200Plan(target:normal,action:.duo,duoSeconds:t,duoStart:true)
                let command=try started.arguments(before:status(ready),folder:folder)
                precondition(command==duoArgs+["\(t)s-pxi0"] && !ScopeHost.accepts(command))
            } else {
                rejected { _=try SD200Plan(target:normal,action:.duo,duoSeconds:t,duoStart:true)
                    .arguments(before:status(ready),folder:folder) }
            }
            let plan=SD200Plan(target:normal,action:.duo,duoSeconds:t)
            let args=try plan.arguments(before:status(ready),folder:folder)
            precondition(args==duoArgs+(t==8 ? []:[String(t)+"s"]) && !ScopeHost.accepts(args))
            let display=SD200StreamMonitor(.duo,duoSeconds:t)!
            let d=RingReport.divider(t),n=RingReport.logicalLimit(t)
            display.push(.init(name:"A",index:0,target:n,divisor:d+1,bytes:buf))
            display.push(.init(name:"B",index:0,target:n,divisor:d,bytes:buf))
            precondition(display.snapshot().isEmpty)
            for k in ["A","B"] {display.push(.init(name:k,index:n-1,target:n,divisor:d,bytes:buf))}
            precondition(display.snapshot().map(\.index)==[n-1,n-1])
        }
        for t in [-1,0,1,2,3,5,9,11,12,29,31,301] {
            precondition(SD200StreamMonitor(.duo,duoSeconds:t)==nil)
            rejected { _=try SD200Plan(target:normal,action:.duo,duoSeconds:t)
                .arguments(before:status(ready),folder:folder) }
        }
        rejected { _=try SD200Plan(target:normal,action:a,duoSeconds:16)
            .arguments(before:status(ready),folder:folder) }
        for key in ["RingTickets","RingDuo","StreamEntered","CalReady","TrimReady","FastRound","JointReady","ResponseReady"] {
            var p=ready
            p[key]=1
            precondition(!DuoRecording.mayArm([ready,p]) && !DuoRecording.mayArm([p,ready]))
        }
        rejected { _=try SD200Plan(target:normal,action:.duo,trigger:.standard("A"))
                              .arguments(before:status(ready),folder:folder) }
        for seconds in RingReport.durations {
            let actions = normal.actions(seconds: seconds)
            precondition(actions == [a,.shared, .independent(1), .duo, .stream("A", seconds, 1, nil)])
            for (i, action) in actions.dropFirst().filter({$0 != .duo}).enumerated() {
                let plan = SD200Plan(target: normal, action: action)
                let args = try plan.arguments(before: status(ready), folder: folder)
                precondition(args == (i < 2
                    ? ["acquire-disconnected", i == 0 ? "shared" : "finite", "1", "0xa", "0xb", folder.path]
                    : ["stream-disconnected", "A", String(seconds), "0xa", "0xb", folder.path, "1"]))
                precondition(!ScopeHost.accepts(args))
                rejected { _ = try plan.arguments(before: status(ready, id: 0xc), folder: folder) }
            }
        }
        let forbidden: [SD200Action] = [.prepare, .independent(2), .depth("A1"), .depth("../A1"),
                                      .stream("B", 4, 1, nil), .stream("A", 8, 2, nil),
                                      .stream("A", 41, 1, nil), .stream("A", 4, 1, "depth")]
        for action in forbidden {
            rejected { _ = try SD200Plan(target: normal, action: action).arguments(before: status(ready), folder: folder) }
        }
        rejected { _ = try SD200Target(status(cold, other: ready)) }
        rejected { _ = try SD200Target(status(cold, id: 11)) }
        for (key, value) in ["StampBytes": 0, "PCICommand": 4, "PatternFailure": 1, "MapRestored": 0,
                             "LinkEvidence": 0, "DepthRetained": 1, "StreamFailure": 3, "ProbeVersion": version - 1] {
            var p = ready
            p[key] = value
            rejected { _ = try SD200Target(status(ready, other: p)) }
        }
        let stop = SD200Stop()
        precondition(!stop.requested)
        stop.request()
        stop.request()
        precondition(stop.requested)
        let base = URL(fileURLWithPath: "docs/v85-shared", isDirectory: true)
        let url = base.appendingPathComponent("v85-session.json")
        try csvNegativeChecks()
        let original = try SD200Recording.open(url)
        precondition(original.sections == DepthSource.labels && original.pages == 1)
        for key in original.sections {
            let item = try original.selecting(key)
            let page = try item.frame(page: 1)
            try nominalCheck(item,1,page)
            let m = page.metadata
            precondition(item.section == key && page.unit == "code" && page.intervalS == nil && page.startS == nil)
            precondition(page.count == 2048 && page.channels == ScopeFrame.laneNames && m.records == 2)
            precondition(m.origin == "directDMA" && m.details["sharedTrigger"] == "true" &&
                         m.details["calibrated"] == "false" && m.details["registryID"] != nil)
            precondition(m.details["delayApplied"] == nil && item.edgeTiming == nil)
            precondition(m.record == Int(String(key.suffix(1))))
            guard case .short(let window) = item else { preconditionFailure("Short record expected") }
            for (i, lane) in page.channels.enumerated() {
                let values = page.values[lane]!
                precondition(values.indices.allSatisfy { values[$0] == Double(window.values[$0 * 4 + i]) })
            }
        }
        rejected { _ = try original.selecting("B3") }
        rejected { _ = try original.frame(page: 0) }
        rejected { _ = try original.frame(page: 2) }
        rejected { _ = try original.frame(page: 1, previewPairs:true) }
        rejected { _ = try SD200Recording.open(base.appendingPathComponent("v85-A-wave.raw")) }
        let manager = FileManager.default
        let dir = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try manager.copyItem(at: base, to: dir)
        defer { try? manager.removeItem(at: dir) }
        let copy = dir.appendingPathComponent(url.lastPathComponent)
        let snapshot = try SD200Recording.open(copy)
        var data = try Data(contentsOf: copy)
        data.append(10)
        try data.write(to: copy)
        rejected { _ = try snapshot.selecting("A2") }
        rejected { _ = try snapshot.frame(page: 1) }
        let raw = dir.appendingPathComponent("v85-B-wave2.raw")
        var samples = try Data(contentsOf: raw)
        samples[7] ^= 1
        try samples.write(to: raw)
        rejected { _ = try SD200Recording.open(copy) }
        var pageCount = 0
        func checkRecording(_ path:String) throws {
            var location=URL(fileURLWithPath:path)
            // Exercise the signed-host format using temporary model captures only.
            // A fixture stays invisible to the normal recording picker.
            let model=location.pathExtension=="fixture"
            if model {
                let name=location.deletingPathExtension().lastPathComponent
                precondition(["segments-1","segments-4","segments-8","segments-16","segments-1-1","segments-2-2","segments-4-3","model-9","model-12","model-360","model-363","model-512","model-515","model-520","model-671","model-16777728","model-33554444","model-50332319","model-83886592","model-184549923","model-201327263","model-67109379","model-93913600","model-243794403","model-77856798","model-13107225","model-1536","model-2563","model-93916672","mixed-0","mixed-1","local-50","local-200","local-100","local-500","local-20000","local-50000","local-5000","local-1000","local-10000","return-A","return-B","round-1","round-2","round-3","round-4"].contains(name))
                rejected { _=try SD200Recording.open(location) }
                let folder=dir.appendingPathComponent(UUID().uuidString)
                try manager.createDirectory(at:folder,withIntermediateDirectories:false,
                                            attributes:[.posixPermissions:0o700])
                let destination=folder.appendingPathComponent(name+(name.hasPrefix("return-") ? ".pxreturn":(name.hasPrefix("local-") || name.hasPrefix("round-")) ? ".pxmanual":".pxinput"))
                try manager.copyItem(at:location,to:destination)
                location=destination
            }
            let item = try SD200Recording.open(location)
            try estimatedCheck(item)
            try triggerListTests(item,visit:false)
            try streamMeanTests(item,whole:false)
            if let file=item.streamFile,file.report.divisor==750 {
                let first=try item.frame(page:1,nominalClock:true)
                let last=try item.frame(page:file.pages,nominalClock:true)
                precondition(first.intervalS==6e-7 && first.startS==0 && last.intervalS==first.intervalS)
                precondition(last.startS==Double((file.pages-1)*32*3840)*6e-7)
                precondition(first.metadata.details["divisor"]=="750" && last.metadata.details["timeOrigin"]=="firstRetainedGroup")
                precondition(file.clock.nominalGroupsPerSecond==1.25e9/750 && !file.clock.timebaseVerified)
                precondition(!item.supportsPairs && item.supportsStreamMean && !file.levels.physicalChannelsVerified)
            }
            if let file=item.streamFile,file.report.divisor==500 {
                let timed=try item.frame(page:1,nominalClock:true)
                precondition(timed.intervalS==4e-7 && timed.metadata.details["divisor"]=="500")
                precondition(item.supportsStreamMean==file.report.checkedInputClock)
                if file.report.probeVersion<228 {
                    precondition(item.supportsStreamMean == (file.report.seconds==5))
                }
                precondition(file.clock.nominalGroupsPerSecond==2500000 && !file.clock.timebaseVerified)
                precondition(!item.supportsPairs && !file.levels.physicalChannelsVerified)
            }
            if let file=item.streamFile,let front=file.report.front {
                let frame=try item.frame(page:1)
                let meta=frame.metadata
                let info=meta.details
                let expectedFormat:String
                switch item {
                case .stream: expectedFormat="SD200R01"
                case .duo: expectedFormat=DuoRecording.marker
                default: preconditionFailure("Only a stream or a pair can carry a ring front end")
                }
                precondition(meta.origin==file.report.origin && meta.format==expectedFormat)
                let steps=front.steps(version:file.report.probeVersion)!
                for i in 0...1 {
                    let expected=Double(steps[i]*front.rangesMV[i])/32
                    precondition(info["requestedRangeMV"+String(i)]==String(front.rangesMV[i]))
                    precondition(info["preflightBandwidthMHz"+String(i)]==String(front.bandsMHz[i]))
                    precondition(info["coupling"+String(i)]==front.coupling[i])
                    precondition(info["requestedBandwidthMHz"+String(i)]==String(front.bandwidthMHz[i]))
                    precondition(info["requestedImpedanceOhms"+String(i)]==String(front.impedanceOhms[i]))
                    precondition(info["requestedVCAP"+String(i)]==String(front.fields["RingFrontCap"+String(i)]!))
                    precondition(info["requestedOffsetMV"+String(i)]==String(expected))
                    precondition(info["offsetDAC"+String(i)]==String(front.fields["RingFrontOffset"+String(i)]!))
                }
                precondition(info["inputSource"]=="fixedOffsetStream" && info["adcTrimReadback"]=="4/4" &&
                             info["frontRestored"]=="true" && info["tableSHA256"]==front.tableSHA256 &&
                             info["requestedRangeMV"]==(front.split ? nil:String(front.rangeMV)) &&
                             info["requestedBandwidthMHz"]==(front.bandwidthMHz[0]==front.bandwidthMHz[1] ?
                                 String(front.bandwidthMHz[0]):nil) &&
                             info["calibrated"]=="false" && info["sharedTrigger"]=="false")
                precondition(frame.unit=="code" && frame.intervalS==nil)
                precondition(item.edgeTiming==nil && !item.supportsPairs)
            }
            if model,case .returnStep(let f,0)=item {
                let card=f.source.card
                guard let response=f.returnResponse else {throw ManualReport.invalid}
                precondition(item.sections==[card+"1",card+"2"] && item.edgeTiming==nil)
                precondition(item.supportsPairs && item.focus==11 && item.pages==22)
                precondition(f.levels==nil && response.change.input==(card=="A" ? 0:1))
                for (i,key) in item.sections.enumerated() {
                    let section=try item.selecting(key)
                    var total=0
                    for page in 1...section.pages {
                        try autoreleasepool {
                            let frame=try section.frame(page:page)
                            let info=frame.metadata.details
                            precondition(frame.metadata.format=="SD200T01" && frame.metadata.origin==f.source.provenance.displayOrigin)
                            precondition(frame.first==total && frame.intervalS==nil && frame.unit=="code")
                            precondition(info["referenceSource"]=="localCommand" && info["inputSource"]=="biasReturn")
                            precondition(info["calibrated"]=="false" && info["voltageVerified"]=="false")
                            precondition(info["biasChange"]==String(i==1) && (info["biasLatchUS"] != nil)==(i==1))
                            precondition(info["levelEstimate"]==nil && info["analogEdge"]==nil && info["tdcCode"]==nil)
                            precondition(info["offlineCrossingsL"+String(2*response.change.input+1)]==String(i))
                            precondition(info["offlineCrossingsL"+String(2-2*response.change.input)]==nil)
                            try checkPairs(section,page,frame)
                            if page==section.focus {try nominalCheck(section,page,frame)}
                            total+=frame.count
                            pageCount+=1
                        }
                    }
                    precondition(total==FullAnalogRecord.groups)
                }
                return
            }
            if model,case .manual(let file,0)=item {
                let name=location.deletingPathExtension().lastPathComponent
                let again=name.hasPrefix("round-")
                let ordinal=again ? Int(name.dropFirst(6))!:1
                let mv=again ? 10000:Int(name.dropFirst(6))!
                let first=again || mv==20000 || mv==1000 || mv==100 || mv==50
                precondition(item.supportsPairs && item.focus==11 && item.pages==22)
                precondition(item.sections==["A1","A2"] && item.edgeTiming==nil)
                precondition(file.levels?.rangeMV==mv && file.levels?.comparator==nil)
                precondition(file.levels?.bandMHz==(first ? 20:300))
                rejected { _=try item.selecting("B1") }
                rejected { _=try item.frame(page:0) }
                for (i,k) in item.sections.enumerated() {
                    let section=try item.selecting(k)
                    var cursor=0
                    for n in 1...section.pages {
                        try autoreleasepool {
                            let raw=try section.frame(page:n)
                            let info=raw.metadata.details, event=file.records[i]
                            precondition(raw.first==cursor && raw.unit=="code" && raw.intervalS==nil)
                            precondition(raw.metadata.format==ManualFile.marker && raw.metadata.origin==file.source.provenance.displayOrigin)
                            precondition(info["inputSource"]=="fixedOffset" && info["referenceSource"]=="localCommand")
                            if file.source.table.version>=133 {
                                precondition(info["captureRound"]==String(ordinal))
                                precondition(info["previousReference"]==String(file.source.receipt[56]))
                                precondition(info["initialRecords"]==String(ordinal==1 ? 0:2))
                                precondition(info["previousReceiver"]==(ordinal==1 ? nil:String(0x3c076)))
                            }
                            let field=Int(file.source.receipt[2]&0xffff_ffff)
                            let preset=file.source.front.preset!
                            let expected=TomicPosition(local:field,preset:preset.field,
                                                       version:file.source.table.version)!
                            for j in 0..<2 {
                                let requested=Double(info["requestedOffsetMV"+String(j)]!)!
                                let actual=file.levels!.scales[j]
                                precondition(info["coupling"+String(j)]==expected.coupling[j])
                                let bands=(0...1).map{expected.bandwidthMHz(preset.band($0))[$0]}
                                precondition(info["requestedRangeMV"+String(j)]==String(preset.range(j)))
                                precondition(info["preflightBandwidthMHz"+String(j)]==String(preset.band(j)))
                                precondition(info["requestedRangeMV"]==(preset.split ? nil:String(mv)))
                                precondition(info["requestedBandwidthMHz"+String(j)]==String(bands[j]))
                                precondition(info["requestedImpedanceOhms"+String(j)]==String(expected.impedanceOhms[j]))
                                precondition(info["requestedVCAP"+String(j)]==String((file.source.receipt[3]>>(16*j))&65535))
                                if expected.loadMask != 0 {
                                    precondition(file.levels?.impedanceOhms==expected.impedanceOhms)
                                    precondition(file.levels?.bandwidthMHz==bands)
                                    precondition(info["requestedBandwidthMHz"]==(bands[0]==bands[1] ? String(bands[0]):nil))
                                    precondition(info["preflightBandwidthMHz"]==(preset.split ? nil:(first ? "20":"300")))
                                }
                                let held=file.levels!.coupling ?? ["DC","DC"]
                                precondition(held==expected.coupling)
                                precondition(requested==expected.offsetMV(j,rangeMV:preset.range(j)))
                                precondition(abs(actual.zeroMV-requested)<Double(preset.range(j))/1000)
                                precondition(Int(info["appliedOffsetDAC"+String(j)]!)==actual.offsetDAC)
                            }
                            for k in ["analogEdge","triggerInput","triggerLevelMV","triggerChoice","tdcCode",
                                      "tdcPhase","sampledEdgeRadiusGroups","sampledCrossingsL0"] {
                                precondition(info[k]==nil)
                            }
                            precondition(info["levelEstimate"]=="fixedOffsetTable" && info["voltageVerified"]=="false")
                            precondition(info["adcTrimReadback"]=="4/4")
                            precondition(info["referenceTicks"]==String(event.reference))
                            precondition(info["firstBoardGroup"]==String(event.first+cursor))
                            precondition(info["referenceIndex"]==String(PXIeDepthPre-cursor))
                            try checkPairs(section,n,raw)
                            if n==section.focus { try nominalCheck(section,n,raw) }
                            cursor+=raw.count
                            pageCount+=1
                        }
                    }
                    precondition(cursor==FullAnalogRecord.groups)
                }
                return
            }
            if model {
                guard case .input(let file,0)=item,let choice=file.source.choice else {preconditionFailure()}
                let id=location.deletingPathExtension().lastPathComponent
                if id.hasPrefix("mixed-") || id.hasPrefix("segments-") {
                    let components=id.split(separator:"-")
                    let count=id.hasPrefix("mixed-") ? 2:Int(components[1])!
                    let code=components.count>2 ? Int(components[2])!:0
                    let before=[1280000,659984,1319968,1979952][code]
                    let i=id.hasPrefix("mixed-") ? Int(id.dropFirst(6))!:count==8 ? 1:0
                    precondition(item.pretriggerGroups==before && item.focus==[11,6,11,17][code])
                    let card=count==8 ? "B":"A"
                    let spans=i==1 ? [50000,2000]:[50,20000]
                    let bands=i==1 ? [300,175]:[500,20]
                    let filters=i==1 ? [300,175]:[300,20]
                    let written=id=="segments-1-1" ? "0.125":id=="segments-4-3" ? "-4.875":
                        id=="segments-16" ? "-9.675":id=="segments-8" ? "381":i==1 ? "30":"1"
                    precondition(choice.input==i && choice.levelText==written && choice.rising==(i==0))
                    precondition(file.levels?.rangesMV==spans && file.levels?.bandsMHz==filters)
                    precondition(item.sections==(1...count).map{card+String($0)} && item.edgeTiming != nil)
                    precondition(file.records.count==count && file.levels?.slots.count==count)
                    precondition(file.report.pages==53*count && file.report.seams==687*count)
                    rejected { _=try item.selecting(card+String(count+1)) }
                    for (index,key) in item.sections.enumerated() {
                        let section=try item.selecting(key)
                        var cursor=0
                        for n in 1...section.pages {
                            try autoreleasepool {
                                let raw=try section.frame(page:n)
                                let info=raw.metadata.details
                                precondition(raw.first==cursor && raw.unit=="code" && raw.intervalS==nil)
                                precondition(info["triggerInput"]==card+String(i) && info["triggerLevelMV"]==choice.levelText)
                                precondition(raw.metadata.records==count && raw.metadata.record==index+1)
                                let record=file.records[index]
                                precondition(section.pretriggerGroups==before && record.origin.rawValue==code)
                                precondition(info["pretriggerGroups"]==String(before) && info["referenceIndex"]==String(before-cursor))
                                precondition(info["referenceGroup"]==String(record.first+before))
                                precondition(info["recordsPerArm"]==String(count) && info["slotSpanBytes"]==String(2*PXIeCrossStride/count))
                                precondition(info["referenceTicks"]==String(record.reference))
                                precondition(info["referenceIntervalTicks"]==(index==0 ? nil:String(record.reference-file.records[index-1].reference)))
                                precondition(info["sha256"]==file.report.dataSHA256[index])
                                precondition(info["requestedRangeMV"]==String(spans[i]) && info["requestedBandwidthMHz"]==String(bands[i]))
                                precondition(info["requestedHysteresisMV"]==String(i==1 ? 100.0:0.5))
                                for j in 0...1 {
                                    let suffix=String(j)
                                    let mv=choice.held.offsetMV(j,rangeMV:spans[j])
                                    precondition(info["requestedOffsetMV"+suffix]==String(mv))
                                    precondition(info["requestedRangeMV"+suffix]==String(spans[j]))
                                    precondition(info["requestedBandwidthMHz"+suffix]==String(bands[j]))
                                    precondition(info["preflightBandwidthMHz"+suffix]==String(filters[j]))
                                    precondition(info["requestedImpedanceOhms"+suffix]==String(choice.held.impedanceOhms[j]))
                                }
                                try checkPairs(section,n,raw)
                                cursor+=raw.count
                            }
                        }
                        precondition(cursor==FullAnalogRecord.groups)
                    }
                    print("Mixed trigger source",card,i,choice.levelMV,"mV",spans,bands,count,"slots",before,"pre-trigger groups")
                    return
                }
                let modelKey=Int(id.dropFirst(6))!
                let selector=modelKey&1023
                let rising=[9,25,30,360,512,520].contains(selector)
                precondition(choice.acMask==(modelKey>>24)&3 && choice.loadMask==modelKey>>26)
                let band=[9:175,12:300,83886592:300,201327263:300,67109379:175,93913600:300,77856798:175,13107225:300,93916672:300][modelKey] ?? 20
                let bands=choice.held.bandwidthMHz(band)
                let span=[83886592:1000,184549923:50,201327263:5000,67109379:2000,93913600:1000,243794403:50,77856798:5000,13107225:50000,93916672:1000][modelKey] ?? 10000
                precondition(file.levels?.bandMHz==band && file.levels?.rangeMV==span)
                precondition((file.levels?.coupling ?? ["DC","DC"])==choice.held.coupling)
                let expected=[9:1500,12:1500,360:1650,363:1650,512:0,515:0,520:50,547:200,671:-950,25:2500,30:-2500,483:2400][selector]!*span/10000
                let card=file.source.card
                precondition(card=="A" && choice.key==modelKey && choice.levelMV==Double(expected))
                precondition(item.supportsPairs && item.focus==11 && item.pages==22)
                precondition(item.sections==["A1","A2"] && item.edgeTiming != nil)
                rejected { _=try item.selecting("B1") }
                rejected { _=try item.frame(page:item.pages+1) }
                for (slot,key) in item.sections.enumerated() {
                    let section=try item.selecting(key)
                    var cursor=0
                    for n in 1...section.pages {
                        try autoreleasepool {
                            let raw=try section.frame(page:n)
                            let info=raw.metadata.details
                            let event=file.records[slot]
                            precondition(raw.first==cursor && raw.unit=="code" && raw.intervalS==nil)
                            precondition(raw.metadata.format==InputFile.marker && raw.metadata.origin==file.source.provenance.displayOrigin)
                            let request=choice.hysteresis.requestedMV(rangeMV:span)
                            precondition(info["requestedHysteresisMV"]==request.map{String($0)})
                            precondition(Double(info["tableHysteresisMV"]!)! > (request ?? 0))
                            checkDelay(info,file.source.table,1)
                            for i in 0...1 {
                                if !choice.held.centered {
                                    let mv=choice.held.offsetMV(i,rangeMV:span)
                                    precondition(info["requestedOffsetMV"+String(i)]==String(mv))
                                }
                                precondition(info["coupling"+String(i)]==choice.held.coupling[i])
                                precondition(info["requestedImpedanceOhms"+String(i)]==String(choice.held.impedanceOhms[i]))
                                precondition(info["requestedBandwidthMHz"+String(i)]==String(bands[i]))
                                precondition(info["appliedOffsetDAC"+String(i)]==String(file.levels!.scales[i].offsetDAC))
                            }
                            precondition(info["simulated"]==String(file.source.provenance.simulated) && info["inputSource"]==(choice.held.centered ? "centered":"positionedAnalogInput"))
                            precondition(info["triggerInput"]==(rising && selector != 30 ? "A0":"A1") &&
                                         info["analogEdge"]==(rising ? "rising":"falling"))
                            precondition(info["triggerLevelMV"]==String(expected) && info["adcTrimReadback"]=="4/4")
                            precondition(info["sharedTrigger"]=="false" && info["calibrated"]=="false")
                            precondition(info["stepCodesColumn0"]==nil && info["requestedBandwidthMHz"]==(bands[0]==bands[1] ? String(bands[0]):nil))
                            precondition(info["preflightBandwidthMHz"]==(choice.loadMask==0 ? nil:String(band)))
                            precondition(info["levelEstimate"]=="fixedOffsetTable" && info["voltageVerified"]=="false")
                            precondition(info["sampledEdgeRadiusGroups"]=="4096" && info["tableEdgeMV"] != nil)
                            for j in 0..<4 {
                                let k=String(j),active=j/2==choice.input
                                precondition(info["recordRMSMVL"+k] != nil && info["recordPeakToPeakMVL"+k] != nil)
                                let unarmed=modelKey==33554444 || modelKey==77856798
                                if active && unarmed {
                                    guard let levels=file.levels,let c=levels.comparator else {preconditionFailure()}
                                    let row=levels.slots[slot].lanes[j]
                                    let scale=levels.scales[row.input]
                                    let peak=Double(row.maxCode)*scale.mvPerCode+scale.zeroMV
                                    let low=Double(row.minCode)*scale.mvPerCode+scale.zeroMV
                                    // One model per direction crosses the active threshold but
                                    // never visits the rearm level. No sampled edge is valid.
                                    precondition(low<c.activeMV && peak>c.activeMV)
                                    if modelKey==77856798 {
                                        precondition(c.rising && low>c.rearmMV)
                                    } else {
                                        precondition(!c.rising && peak<c.rearmMV)
                                    }
                                    precondition(row.crossings==0 && row.closestCrossingGroups==nil)
                                }
                                precondition(info["sampledCrossingsL"+k]==(active ? (unarmed ? "0":"1"):nil))
                                precondition(info["nearestCrossingGroupsL"+k]==(active && !unarmed ? "0":nil))
                            }
                            precondition(info["referenceTicks"]==String(event.reference) &&
                                         info["firstBoardGroup"]==String(event.first+cursor))
                            precondition(info["referenceIndex"]==String(PXIeDepthPre-cursor))
                            try checkPairs(section,n,raw)
                            if n==section.focus { try nominalCheck(section,n,raw) }
                            cursor+=raw.count
                            pageCount+=1
                        }
                    }
                    precondition(cursor==FullAnalogRecord.groups)
                }
                return
            }
            if case .passive(let file,0)=item {
                let card=file.source.card
                precondition(item.supportsPairs && item.focus==11 && item.pages==22)
                precondition(item.sections==[card+"1",card+"2"] && item.edgeTiming==nil)
                rejected { _=try item.selecting(card+"3") }
                rejected { _=try item.frame(page:0) }
                for key in item.sections {
                    let piece=try item.selecting(key)
                    var first=0
                    for n in 1...piece.pages {
                        try autoreleasepool {
                            let raw=try piece.frame(page:n)
                            let info=raw.metadata.details
                            precondition(raw.metadata.format==PassiveFile.marker && raw.metadata.origin=="fixture")
                            precondition(info["levelEstimate"]=="fixedOffsetTable" && info["voltageVerified"]=="false")
                            for j in 0..<4 {
                                let k=String(j),active=j/2==(card=="A" ? 0:1)
                                precondition(info["tableMVPerCodeL"+k] != nil && info["recordMeanMVL"+k] != nil)
                                precondition(info["nearestCrossingGroupsL"+k]==(active ? "0":nil))
                                precondition(info["recordRailCountL"+k]=="0")
                            }
                            precondition(info["simulated"]=="true" && info["inputSource"]=="modelPulse" &&
                                         info["triggerInput"]==card+(card=="A" ? "0":"1") &&
                                         info["triggerLevelMV"]=="1500" && info["requestedRangeMV"]=="10000")
                            precondition(info["analogEdge"]==(card=="A" ? "rising":"falling"))
                            precondition(info["stepCodesColumn0"]==nil && info["tableDelaySeconds"]==nil)
                            precondition(raw.source.contains(L("SD200 simulation")) && raw.first==first)
                            try checkPairs(piece,n,raw)
                            if n==piece.focus { try nominalCheck(piece,n,raw) }
                            first+=raw.count
                            pageCount+=1
                        }
                    }
                    precondition(first==FullAnalogRecord.groups)
                }
                return
            }
            if case .duo(let pair,0,_,_,_)=item {
                precondition(item.sections==["A","B"] && item.focus==1 && !item.supportsPairs)
                precondition(pair.index.origin=="fixture" && item.pages==pair.a.pages)
                let timing=pair.index.timing
                precondition(!timing.phaseVerified && !timing.triggerShared && timing.overlapUS>0)
                rejected { _=try item.selecting("AB") }
                rejected { _=try item.frame(page:1,previewPairs:true) }
                rejected { _=try SD200Recording.open(pair.b.url) }
                for section in item.sections {
                    let selected=try item.selecting(section)
                    var count=0
                    for n in 1...item.pages {
                        let raw=try selected.frame(page:n)
                        let info=raw.metadata.details
                        precondition(raw.channels==ScopeFrame.laneNames && info["card"]==section)
                        precondition(info["requestedSeconds"]==String(pair.index.duration))
                        precondition(info["divisor"]==String(pair.index.divisor))
                        precondition(info["stoppedEarly"]==String(pair.index.stoppedEarly))
                        precondition(info["independentOrigins"]=="true" && info["sharedTrigger"]=="false")
                        precondition(info["peerSHA256"]==pair.index.frameSHA256[section=="A" ? 1:0])
                        if let state=pair.index.fronts?[section=="A" ? 0:1] {
                            precondition(raw.metadata.format==DuoRecording.marker && raw.metadata.origin==pair.index.origin)
                            precondition(info["inputSource"]=="fixedOffsetStream" && info["adcTrimReadback"]=="4/4")
                            precondition(info["frontRestored"]=="true" && info["tableSHA256"]==state.tableSHA256)
                            precondition(info["requestedRangeMV"]==(state.split ? nil:String(state.rangeMV)))
                            precondition(state.split==[30,120].contains(pair.index.duration))
                            #if PXIE_NATIVE_DESK
                            if n==1 {
                                let v=pair.index.probeVersion
                                let steps=state.steps(version:v)!
                                let pos=TomicPosition(steps[0],steps[1],acMask:state.acMask,loadMask:state.loadMask)!
                                precondition(SD200DeskAcquisition.matchesDuo(state,held:pos,version:v,details:info))
                                for key in ["requestedRangeMV1","preflightBandwidthMHz1","requestedOffsetMV1","requestedBandwidthMHz0"] {
                                    var wrong=info
                                    wrong[key]=nil
                                    precondition(!SD200DeskAcquisition.matchesDuo(state,held:pos,version:v,details:wrong))
                                }
                            }
                            #endif
                            let bands=state.bandwidthMHz
                            precondition(info["requestedBandwidthMHz"]==(bands[0]==bands[1] ? String(bands[0]):nil))
                            for j in 0...1 {
                                let n=String(j)
                                precondition(info["coupling"+n]==state.coupling[j])
                                precondition(info["requestedImpedanceOhms"+n]==String(state.impedanceOhms[j]))
                                precondition(info["requestedBandwidthMHz"+n]==String(bands[j]))
                                if state.tag != 0 {
                                    let values=section=="A" ? ["-62.5",state.split ? "1562.5":"31.25"]:
                                        ["187.5",state.split ? "-12.5":"-250.0"]
                                    precondition(info["requestedOffsetMV"+n]==values[j])
                                }
                            }
                        } else {precondition(info["frontRestored"]==nil)}
                        precondition(raw.first==count && raw.metadata.totalSamples==pair.index.groupsPerCard)
                        if n==1 || n==item.pages {try nominalCheck(selected,n,raw)}
                        count+=raw.count
                        pageCount+=1
                    }
                    precondition(count==pair.index.groupsPerCard)
                }
                print("Dual stream: A/B navigation, independent time origins, CSV and every page passed")
                return
            }
            if case .joint(let paired,_)=item {
                let before=paired.checks.recordsA[0].origin.before
                let slots=paired.header.source.slots
                precondition(item.sections==(1...slots).map({"AB"+String($0)}) && item.focus==before/120000+1 && item.pages==22)
                precondition(item.pretriggerGroups==before && paired.checks.recordsB.allSatisfy{$0.origin.before==before})
                let model=paired.header.source.source=="fixture"
                let live=paired.header.source.source=="directDMA"
                precondition((model || live) && (model ? paired.checks.sameSpacing:paired.checks.spacings.allSatisfy{$0.deltaTicks.magnitude<=1}))
                let checkTables=model && location.lastPathComponent=="test-AB.pxjoint"
                let currentTables=paired.header.source.a.table.version==TomicFrontPreset.current
                if checkTables && !currentTables {
                    // Old fixtures can be inspected. They must never authorize a
                    // front-end setup for the current driver binding.
                    for t in [paired.header.source.a.table,paired.header.source.b.table] {
                        precondition(TomicProfile(t,card:t.card,registryID:t.registryID)==nil)
                        precondition(TomicProfile(t,card:t.card,registryID:t.registryID,
                                                  use:.fastArchive(fixture:true)) != nil)
                    }
                }
                if checkTables && currentTables {
                    let a=paired.header.source.a.table,b=paired.header.source.b.table
                    guard let first=TomicProfile(a,card:"A",registryID:"0x1c8"),
                          let second=TomicProfile(b,card:"B",registryID:"0x1c9") else {
                        throw ScopeError("Current simulator profiles are invalid")
                    }
                    let profiles=[first,second]
                    let fresh=try SD200Target(status(ready,id:456,otherID:457))
                    for band in TomicFrontPreset.bands {
                        for (i,span) in TomicProfile.testRanges.enumerated() {
                            let second=TomicFrontPreset(rangeMV:Array(TomicProfile.testRanges.reversed())[i],
                                                        bandMHz:band==20 ? 175:20)!
                            var setup=try SD200AnalogSetup(target:fresh,a:span,b:span,aBand:band,bBand:band,
                                                           aSecond:second,bSecond:second)
                            try setup.advance(status(read,id:456,other:ready,otherID:457))
                            try setup.advance(status(read,id:456,otherID:457))
                            try setup.checkTables(profiles)
                            rejected { try setup.checkTables([profiles[0],profiles[0]]) }
                            let swapped=profiles[0].forTest(span,bandMHz:band)!
                            rejected { try setup.checkTables([swapped,profiles[1]]) }
                        }
                    }
                }
                precondition(model == (paired.header.source.bindings==nil))
                if live {
                    precondition(paired.header.source.a.trim != nil && paired.header.source.b.trim != nil)
                    if paired.header.source.a.table.version<127 {
                        precondition(paired.header.source.a.front.bandMHz==20 && paired.header.source.b.front.bandMHz==20)
                    }
                }
                let ranges=BurstRanges(paired)
                precondition((ranges != nil)==paired.header.source.sharedBurst)
                if let sender=paired.checks.source {
                    precondition(SD200EdgeTimeline(source:sender) != nil && !item.hasScale)
                } else if paired.header.source.sharedBurst {
                    precondition(ranges?.card=="A" && ranges?.records==slots && ranges?.paired?.fixture == !live &&
                                 ranges?.paired?.intervals==paired.checks.spacings && ranges?.paired?.relativeDelayVerified==false)
                    guard let timeline=SD200EdgeTimeline(shared:paired),let list=SD200TriggerList(item) else {throw PairedAnalogFile.invalid}
                    precondition(timeline.points.count==6*slots-2 && timeline.points.allSatisfy(\.matches))
                    precondition(timeline.trigger==paired.checks.burstTrigger && ranges?.input==timeline.trigger.input &&
                                 ranges?.rising==timeline.trigger.rising && ranges?.levelMV==timeline.trigger.levelMV)
                    precondition(list.paired && list.events.count==2*slots && paired.checks.spacings.count==slots*(slots-1)/2)
                    precondition(paired.senderLevels==nil && !item.hasScale && paired.listenerLevels?.slots.count==slots)
                    rejected { _=try item.selecting("AB"+String(slots+1)) }
                    rejected { _=try item.frame(page:1,estimateMV:true) }
                } else {
                    precondition(paired.checks.choice != nil && paired.pairedLevels != nil && item.hasScale)
                }
                for section in item.sections {
                    let chosen=try item.selecting(section)
                    for n in [1,item.focus,22] {
                        let raw=try chosen.frame(page:n)
                        precondition(raw.metadata.details["referenceIndex"]==String(before-raw.first))
                        precondition(raw.channels==ScopeFrame.jointLanes && raw.metadata.details["card"]=="AB")
                        precondition(raw.metadata.details["intervalDeltaTicks"]==String(paired.checks.deltaTicks) && raw.metadata.details["relativeDelayVerified"]=="false")
                        precondition(raw.metadata.details["triggerLine"]=="PXI_Trig0" && raw.metadata.details["sharedTrigger"]=="true")
                        guard let choice=paired.checks.trigger else {throw PairedAnalogFile.invalid}
                        let info=raw.metadata.details
                        if let hold=paired.checks.input?.holdoff,hold != .off {
                            precondition(info["holdoffTicks"]==String(hold.ticks) && info["holdoffUS"]==String(hold.us))
                            precondition(info["holdoffSource"]=="A")
                        } else {precondition(info["holdoffTicks"]==nil && info["holdoffSource"]==nil)}
                        if paired.header.source.a.table.version>=127 {
                            precondition(info["appliedFrontB"]=="true")
                            let front=paired.header.source.sharedBurst ? 72+2*slots:80
                            let witness=paired.header.source.b.words
                            precondition(info["listenerSetupUS"]==String(witness[front+5]&0xffff_ffff) &&
                                         info["listenerReleaseUS"]==String(witness[front+5]>>32) &&
                                         info["listenerIdleChecks"]=="3")
                            if slots>=4 {
                                precondition(info["armCount"]=="1" && info["intervalLast"]==String(slots))
                                for row in paired.checks.spacings {
                                    let key=String(row.first)+"_"+String(row.last)
                                    precondition(info["intervalA"+key]==String(row.ticksA) &&
                                                 info["intervalB"+key]==String(row.ticksB))
                                }
                                if let fixed=paired.checks.choice {
                                    precondition(info["triggerChoice"]==String(fixed.key) && info["inputSource"]=="sharedAnalogInput")
                                    precondition(paired.pairedLevels?.map{$0.slots.count}==[4,4] && info["voltageVerified"]=="false")
                                    precondition(info["tableEdgeMV"] != nil && info["tableRearmMV"] != nil)
                                    if model {
                                        precondition(info["requestedRangeMVA"]=="1000" && info["requestedBandwidthMHzA"]=="300")
                                        precondition(info["requestedRangeMVB"]=="100" && info["requestedBandwidthMHzB"]=="175")
                                    }
                                } else {
                                    precondition(info["requestedRangeMVA"]=="1000" && info["requestedBandwidthMHzA"]=="20")
                                    precondition(info["requestedRangeMVB"]=="1000" && info["requestedBandwidthMHzB"]=="20")
                                    guard let step=paired.checks.burstTrigger else {throw PairedAnalogFile.invalid}
                                    precondition(info["triggerChoice"]==String(step.key) && info["triggerInput"]=="A"+String(step.input))
                                    precondition(info["analogEdge"]==(step.rising ? "rising":"falling") &&
                                                 info["triggerLevelMV"]==SenseChoice.text(mv:Double(step.levelMV)))
                                }
                                for row in paired.checks.spacings {
                                    let suffix=String(row.first)+"_"+String(row.last)
                                    precondition(info["intervalA"+suffix]==String(row.ticksA))
                                    precondition(info["intervalB"+suffix]==String(row.ticksB))
                                    precondition(info["intervalDelta"+suffix]==String(row.deltaTicks))
                                }
                            } else if model && paired.header.source.a.front.preset?.split==true {
                                precondition(info["inputSource"]=="sharedAnalogInput" && choice.input==1)
                                precondition(info["requestedRangeMV"]=="50" && info["requestedBandwidthMHz"]=="175")
                                precondition(info["requestedRangeMVA"]==nil && info["requestedRangeMVB"]==nil)
                                precondition(info["requestedHysteresisMV"]=="2.5")
                                let channels=["A0","A1","B0","B1"]
                                for (j,k) in channels.enumerated() {
                                    precondition(info["requestedRangeMV"+k]==["1000","50","5000","50000"][j])
                                    precondition(info["requestedOffsetMV"+k]==["-62.5","1.5625","0.0","-3125.0"][j])
                                    precondition(info["requestedBandwidthMHz"+k]==["300","175","20","300"][j])
                                    precondition(info["requestedImpedanceOhms"+k]==["1000000","50","50","1000000"][j])
                                }
                            } else if model {
                                if paired.checks.choice != nil {
                                    precondition(info["requestedRangeMVA"]=="1000" && info["requestedBandwidthMHzA"]==nil)
                                    precondition(info["requestedBandwidthMHzA0"]=="500" && info["requestedBandwidthMHzA1"]=="300")
                                    precondition(info["couplingA0"]=="AC" && info["couplingA1"]=="DC" && info["couplingB0"]=="DC")
                                    precondition(info["requestedImpedanceOhmsA0"]=="50" && info["requestedImpedanceOhmsB0"]=="1000000")
                                    if !paired.checks.choice!.held.centered {
                                        precondition(info["requestedOffsetMVA0"]=="-62.5" && info["requestedOffsetMVA1"]=="93.75")
                                        if let b=paired.header.source.listenerPosition,b != .zero {
                                            precondition(info["requestedOffsetMVB0"]=="6.25" && info["requestedOffsetMVB1"]=="-3.125")
                                            precondition(info["couplingB1"]=="AC" && info["requestedImpedanceOhmsB1"]=="50")
                                            precondition(info["requestedBandwidthMHzB0"]=="175" && info["requestedBandwidthMHzB1"]=="175")
                                        } else {
                                            precondition(info["requestedOffsetMVB0"]==nil && info["requestedOffsetMVB1"]==nil)
                                        }
                                    }
                                    precondition(info["inputSource"]=="sharedAnalogInput" && info["voltageVerified"]=="false")
                                } else {
                                    precondition(info["requestedRangeMVA"]=="500" && info["requestedBandwidthMHzA"]=="300")
                                }
                                precondition(info["requestedRangeMVB"]=="100" && info["requestedBandwidthMHzB"]=="175")
                            }
                        } else {precondition(info["appliedFrontB"]=="false" && info["requestedRangeMVB"]==nil)}
                        precondition(raw.metadata.details["triggerInput"]=="A"+String(choice.input))
                        checkDelay(info,paired.header.source.a.table,1)
                        if paired.header.source.b.table.version>=127 {
                            guard let levels=paired.listenerLevels else {throw CenteredLevels.invalid}
                            precondition(levels.card=="B" && levels.tableSHA256==paired.header.source.b.table.sha256 &&
                                         levels.comparator==nil && levels.slots.count==paired.header.source.slots)
                        } else {precondition(paired.listenerLevels==nil)}
                        precondition(raw.metadata.details["triggerLevelMV"]==SenseChoice.text(mv:choice.levelMV))
                        precondition(raw.metadata.details["analogEdge"]==(choice.rising ? "rising":"falling"))
                        precondition(raw.count==(n==22 ? 119936:120000))
                        try csvCheck(raw)
                        let interleaved=try chosen.frame(page:n,previewPairs:true,nominalClock:true)
                        precondition(interleaved.channels==ScopeFrame.jointPairs && interleaved.count==2*raw.count)
                        if let levels=paired.pairedLevels {
                            let scaled=try chosen.frame(page:n,estimateMV:true)
                            let mixed=try chosen.frame(page:n,previewPairs:true,nominalClock:true,estimateMV:true)
                            precondition(scaled.unit==ScopeFrame.estimatedMV && mixed.unit==scaled.unit)
                            precondition(scaled.metadata.details["digestScope"]=="twoCardFile")
                            precondition(mixed.metadata.details["digestScope"]=="twoCardFile")
                            try jointCSV(scaled,simulated:paired.header.source.provenance.simulated)
                            try jointCSV(mixed,simulated:paired.header.source.provenance.simulated)
                            for j in 0..<8 {
                                let scale=levels[j/4].scales[(j%4)/2]
                                let name=raw.channels[j],key=mixed.channels[j/2]
                                for i in [0,77,raw.count-1] {
                                    let code=Int(raw.values[name]![i])
                                    precondition(scaled.values[name]![i]==scale.mv(code))
                                    precondition(mixed.values[key]![2*i+j%2]==scale.mv(code))
                                }
                            }
                        } else { rejected { _=try chosen.frame(page:n,estimateMV:true) } }
                        for j in 0..<8 {
                            let lane=raw.values[raw.channels[j]]!
                            let pair=interleaved.values[interleaved.channels[j/2]]!
                            for i in [0,77,raw.count-1] { precondition(lane[i]==pair[2*i+j%2]) }
                        }
                        try csvCheck(interleaved)
                    }
                }
                rejected { _=try item.selecting("A1") }
                rejected { _=try item.frame(page:23) }
                print(slots>4 ? "\(slots) paired records, \(paired.checks.spacings.count) intervals and eight ADC columns verified":
                      slots==4 ? "Four paired records, six intervals and eight ADC columns verified":
                      "Two paired records, eight ADC columns, interleaving, timing and signed CSV passed")
                return
            }
            if case .fast(let file,_) = item {
                if file.source.table.version>=97 {
                    guard let timeline=SD200EdgeTimeline(file:file) else { preconditionFailure() }
                    precondition(!timeline.stopped && timeline.earlyReturn==nil)
                    precondition(timeline.points.count==10 && timeline.points.allSatisfy(\.matches))
                    precondition(timeline.trigger==file.source.trigger && timeline.rangeMV==file.source.edge.rangeMV)
                }
                if file.source.source=="fixture" {
                    precondition(SD200FastHistory().including(file).entries.isEmpty)
                    rejected { _=try SD200FastHistory.open([file.url,file.url]) }
                }
                let card=file.source.card
                precondition(item.focus==11 && item.pages==22 && item.sections==[card+"1",card+"2"])
                rejected { _=try item.selecting(card+"3") }
                rejected { _=try item.frame(page:23) }
                for key in item.sections {
                    let piece=try item.selecting(key)
                    let focus=try piece.frame(page:piece.focus)
                    try checkPairs(piece,piece.focus,focus)
                    let meta=focus.metadata.details
                    precondition(meta["requestedRangeMV"]==file.source.front.rangeMV.map(String.init))
                    precondition(meta["requestedBandwidthMHz"]==file.source.front.bandMHz.map(String.init))
                    precondition(meta["requestedVCAP"]==file.source.front.compensationCodes?.map(String.init).joined(separator:","))
                    precondition(meta["adcTrimReadback"]==(file.source.trim==nil ? nil:"4/4"))
                    checkDelay(meta,file.source.table,1)
                    guard case .fast(_,let slot)=piece, let reading=file.edges[slot]
                    else { preconditionFailure("Missing internal step scale") }
                    checkStep(meta,reading.scale,(reading.lanes[0].delta+reading.lanes[1].delta)/2)
                    precondition(meta["captureRound"].flatMap(Int.init)==file.source.round?.number)
                    precondition(meta["previousReference"].flatMap(UInt64.init)==file.source.round?.previousReference)
                    precondition(meta["previousReceiver"].flatMap(UInt32.init)==file.source.round?.previousReceiver)
                    precondition(piece.section==key && focus.metadata.records==2 && focus.first==1200000)
                    precondition(meta["sharedTrigger"]=="false" && meta["divisor"]=="1" && meta["referenceIndex"]=="80000")
                    precondition(meta["edgeAverageGroups"]=="16")
                    precondition(meta["expectedStepCodes"].flatMap(Double.init)?.isFinite==true)
                    precondition(meta["activeThresholdCodes"].flatMap(Double.init)?.isFinite==true)
                    for col in 0..<4 {
                        let suffix = "Column\(col)"
                        if col/2==file.source.input {
                            let a=Double(meta["plateauBeforeCodes"+suffix]!)!
                            let b=Double(meta["plateauAfterCodes"+suffix]!)!
                            precondition(b-a==Double(meta["stepCodes"+suffix]!)!)
                        } else {
                            precondition(meta["plateauBeforeCodes"+suffix]==nil)
                            precondition(meta["thresholdGroups"+suffix]==nil)
                        }
                    }
                    precondition(meta["triggerInput"]==card+String(file.source.input) &&
                                 meta["analogEdge"]==(file.source.rising ? "rising":"falling") &&
                                 meta["triggerLevelMV"]==String(file.source.trigger.levelMV))
                    precondition(meta["calibrated"]=="false" && meta["timebaseVerified"]=="false")
                    precondition(focus.metadata.origin==file.source.provenance.displayOrigin && focus.metadata.format=="SD200F01")
                }
            }
            if case .edge(let file,_) = item {
                let card = file.capture.card
                let value=file.capture, table=value.table
                var here=ready
                for fields in [table.published,value.front.published,value.edge.published,AnalogCapture.fields] {
                    here.merge(fields) { _,v in v }
                }
                let entry=UInt64(value.registryID.dropFirst(2),radix:16)!
                if table.version==SD200Target.versionNumber {
                    let target=try SD200Target(card=="A" ? status(here,id:entry,other:front) :
                        status(dma,other:here,otherID:entry))
                    let raw=try Data(contentsOf:item.file)
                    if value.source=="fixture" {
                        rejected { _=try SD200EdgeCache.validate(raw,card:card,target:target,table:table) }
                    }
                    let cached=AnalogCapture(format:value.format,source:"driverCache",table:table,
                        front:value.front,edge:value.edge,events:value.events,waves:value.waves)
                    let packet=try JSONEncoder().encode(cached)
                    let decoded=try SD200EdgeCache.validate(packet,card:card,target:target,table:table)
                    precondition(decoded.card==card && decoded.edge.payload==value.edge.payload)
                    if let proof=value.trim {
                        var augmented=cached
                        augmented.trim=proof
                        let withTrim=try JSONEncoder().encode(augmented)
                        let full=here.merging(proof.published) { _,v in v }
                        let other=(card=="A" ? front:dma).merging(proof.published) { _,v in v }
                        let armed=try SD200Target(card=="A" ? status(full,id:entry,other:other) :
                            status(other,other:full,otherID:entry))
                        rejected { _=try SD200EdgeCache.validate(packet,card:card,target:armed,table:table) }
                        rejected { _=try SD200EdgeCache.validate(withTrim,card:card,target:target,table:table) }
                        _=try SD200EdgeCache.validate(withTrim,card:card,target:armed,table:table)
                    }
                    let peer=card=="A" ? "B" : "A"
                    rejected { _=try SD200EdgeCache.validate(packet,card:peer,target:target,table:table) }
                    rejected { _=try SD200EdgeCache.validate(packet,card:card,target:qualified,table:table) }
                    var stale=here
                    stale["CalBase"]=table.offset<8192 ? table.offset+4096 : table.offset-4096
                    let mismatch=try SD200Target(card=="A" ? status(stale,id:entry,other:front) :
                        status(dma,other:stale,otherID:entry))
                    rejected { _=try SD200EdgeCache.validate(packet,card:card,target:mismatch,table:table) }
                } else {
                    precondition((90..<SD200Target.versionNumber).contains(table.version) && !table.verified)
                    rejected { _=try value.verified() }
                    rejected { _=try SD200Target(card=="A" ? status(here,id:entry,other:front) :
                        status(dma,other:here,otherID:entry)) }
                }
                precondition(item.sections==[card+"1",card+"2"])
                for (i,key) in item.sections.enumerated() {
                    let selected=try item.selecting(key)
                    let frame=try selected.frame(page:1)
                    let details=frame.metadata.details
                    checkDelay(details,file.capture.table,1250)
                    let codes=file.windows[i].steps, input=file.capture.input
                    checkStep(details,file.windows[i].scale,(codes[input]+codes[input+2])/2)
                    precondition(details["captureRound"]==nil)
                    precondition(details["requestedRangeMV"]==file.capture.front.rangeMV.map(String.init))
                    precondition(details["requestedBandwidthMHz"]==file.capture.front.bandMHz.map(String.init))
                    precondition(details["requestedVCAP"]==file.capture.front.compensationCodes?.map(String.init).joined(separator:","))
                    precondition(details["adcTrimReadback"]==(file.capture.trim==nil ? nil:"4/4"))
                    precondition(frame.metadata.record==i+1 && frame.metadata.records==2)
                    precondition(frame.count==2048 && frame.unit=="code" && frame.intervalS==nil)
                    precondition(details["referenceIndex"]=="1024" && details["divisor"]=="1250")
                    precondition(details["analogEdge"]==(value.trigger.rising ? "rising":"falling"))
                    precondition(details["triggerInput"]==card+String(input))
                    precondition(details["triggerLevelMV"]==String(value.trigger.levelMV))
                    precondition(details["triggerChoice"]==value.edge.shortChoice.map {String($0.key)})
                    precondition(details["sharedTrigger"]=="false" && details["tableSHA256"]==file.capture.table.sha256)
                    precondition(details["tdcCode"]==String(file.windows[i].tdcCode))
                    precondition(details["tdcMin"]==String(file.windows[i].tdcBounds.lowerBound))
                    if file.capture.source=="fixture" {
                        precondition(details["tdcClamped"]==(i==0 ? "172" : "80"))
                        precondition(details["halfStepGroupsColumn\(file.capture.input)"]=="0")
                        precondition(details["halfStepGroupsColumn\(file.capture.input+2)"]=="0")
                    }
                    for (j,k) in frame.channels.enumerated() {
                        precondition(frame.values[k]==file.windows[i].columns[j].map(Double.init))
                    }
                }
                rejected { _=try item.selecting(card+"3") }
                rejected { _=try item.frame(page:2) }
                let scratch=dir.appendingPathComponent(UUID().uuidString+".pxedge")
                try manager.copyItem(at:item.file,to:scratch)
                let held=try SD200Recording.open(scratch)
                var copy=try Data(contentsOf:scratch)
                copy.append(32)
                try copy.write(to:scratch)
                rejected { _=try held.selecting(card+"2") }
                rejected { _=try held.frame(page:1) }
            }
            var first = 0
            for n in 1...item.pages {
                try autoreleasepool {
                    let frame = try item.frame(page: n)
                    if n==item.focus || n==item.pages { try nominalCheck(item,n,frame) }
                    if item.supportsPairs { try checkPairs(item,n,frame) }
                    else if n==1 { rejected { _ = try item.frame(page:n,previewPairs:true) } }
                    precondition(frame.first == first && frame.unit == "code" && frame.intervalS == nil)
                    precondition(frame.metadata.details["calibrated"] == "false")
                    first += frame.count
                    if n == item.pages { precondition(first == frame.metadata.totalSamples) }
                    pageCount += 1
                }
            }
            print(item.file.lastPathComponent, item.pages, first)
        }
        // Foundation can retain temporary file and buffer objects until
        // an autorelease pool drains. Bound the lifetime to one recording.
        for path in CommandLine.arguments.dropFirst() {
            try autoreleasepool { try checkRecording(path) }
        }
        print("SD200: cold pair, signed-host arguments, stale targets, \(RingReport.durations.count) durations, all 32768 shared ADC words and \(pageCount) additional pages passed")
    }
}
