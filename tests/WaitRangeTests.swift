import Foundation

extension WaitRingTests {
    // Reconstruct the menu and all DACs without using the tags in the
    // generated rows to choose the source or either input's preset.
    static func ranges(_ root:URL,data:Data,grid:Bool,seconds:Int) throws {
        let version=Int(PXIeStampAPI)-0x51600000+5
        var offset=0,total=0,invalid=0,active=0,quiet=0
        func take(_ n:Int)->[UInt64] {
            defer {offset+=8*n}
            return data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                (0..<n).map {p.loadUnaligned(fromByteOffset:offset+8*$0,as:UInt64.self)}
            }
        }
        func word()->Int {
            defer {offset+=4}
            return data.withUnsafeBytes {Int($0.loadUnaligned(fromByteOffset:offset,as:UInt32.self))}
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:take(16)) {_,n in take(n/8)}
        let origin=TomicProfile(table,card:"A",registryID:table.registryID)!
        let proof=try grid ? Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]+".plans")):Data()
        var proofOffset=0,scaled=0,thresholds=0
        func read(_ n:Int)->[UInt64] {
            defer {proofOffset+=8*n}
            return proof.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                (0..<n).map {p.loadUnaligned(fromByteOffset:proofOffset+8*$0,as:UInt64.self)}
            }
        }
        let trim=try grid ? TomicTrimReport(profile:origin,meta:read(16)):nil
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        for a in 0..<30 {
            for b in 0..<30 {
                let selected=pxieTomicSweepKey(UInt64(pxieTomicPresetAt(UInt32(a))),
                                               UInt64(pxieTomicPresetAt(UInt32(b))),UInt64(PXIeStampAPI))
                let preset=TomicFrontPreset(encoded:UInt64(selected),api:UInt64(PXIeStampAPI))!
                let profile=origin.qualified(preset)!
                let plan=try trim.map { item -> StreamFrontPlan in
                    let scan=try AnalogReport(test:.front,profile:profile,meta:read(16),words:read(PXIeAnalogBytes/8))
                    return StreamFrontPlan(binding:456,table:table,trim:item,front:scan)
                }
                var board=preset.fields
                board["ProbeVersion"]=version
                let budget=try SenseReport.budget(profile)
                let cap=(0...1).map {Int(TomicPosition.zero.compensation(profile,input:$0)!.code)}
                let image=budget.centers+cap
                let packed=image.enumerated().reduce(UInt64(0)) {$0|UInt64($1.element)<<($1.offset*16)}
                func choice(_ side:Int,_ step:Int,_ width:Int) -> SenseChoice? {
                    RingStep.waitSetpoint(preset,input:side&1,rising:side<2,steps:step,
                                          hysteresis:InputHysteresis(rawValue:width)!,version:version)
                }
                if grid && a==b {
                    var seen=Set<Int>()
                    for side in 0...3 {
                        for step in -100...100 {
                            for h in InputHysteresis.allCases {
                                let t=choice(side,step,h.rawValue)
                                if abs(step+(side<2 ? -4:4)*h.percent)>110 {
                                    precondition(t==nil)
                                    invalid+=1
                                    continue
                                }
                                let point=t!
                                let key=word(),tag=word(),dac=word()
                                precondition(point.key==key && seen.insert(tag).inserted)
                                precondition(point.levelUV==preset.range(side&1)*5/2*step && point.input==side&1)
                                precondition(point.rising==(side<2) && point.hysteresis==h)
                                precondition(RingStep.inputChoice(point.arguments,board:board)==point)
                                precondition(RingStep.waitMarker(key,preset:preset.field,version:version,seconds:seconds)==tag)
                                precondition((RingStep.waitMarker(key,preset:preset.field,version:208,seconds:seconds)==tag)==(key<=495 && seconds==40))
                                let plan=profile.sensePlan(key:key,receiver:true)!
                                precondition(plan.offsetDAC==budget.centers[side&1])
                                precondition(Int(plan.lowDAC)==dac&65535 && Int(plan.highDAC)==dac>>16)
                                total+=1
                            }
                        }
                    }
                    precondition(seen.count==3056)
                }
                if !grid {
                    var menu=Set<Int>()
                    for input in 0...1 {
                        for rising in [true,false] {
                            for positive in [true,false] {
                                let list=RingStep.waitOptions(preset,input:input,rising:rising,positive:positive,version:version)
                                let mv=preset.range(input)
                                let expected=(20...50).filter{($0*mv)%200==0}.map{($0*mv/200)*(positive ? 1: -1)}
                                precondition(list.map{Int($0.levelMV)}==expected)
                                for t in list {
                                    precondition(menu.insert(t.key).inserted)
                                    precondition(RingStep.inputChoice(t.arguments,board:board)==t)
                                }
                            }
                        }
                    }
                    for index in 0..<248 {
                        let key=Int(pxieSenseGridKey(UInt32(index)))
                        guard let tag=RingStep.waitMarker(key,preset:preset.field,version:version,seconds:seconds) else {
                            precondition(!menu.contains(key))
                            invalid+=1
                            continue
                        }
                        precondition(menu.remove(key) != nil)
                        let row=take(2)
                        let t=SenseChoice(key:key,preset:preset,version:version)!
                        let plan=profile.sensePlan(key:key,receiver:true)!
                        precondition(Int(row[0]&0xffffffff)==tag && row[1]==packed)
                        precondition(Int((row[0]>>32)&65535)==plan.lowDAC && Int(row[0]>>48)==plan.highDAC)
                        precondition(plan.offsetDAC==budget.centers[t.input])
                        precondition((RingStep.waitMarker(key,preset:preset.field,version:207) != nil)==(selected==1000))
                        total+=1
                    }
                    precondition(menu.isEmpty)
                }
                func check(_ n:Int,key:Int) throws {
                    let at=offset,width=RingWriter.frameBytes
                    offset+=n*width
                    let prefix=take(4),summary=take(16),control=take(16),trace=take(16)
                    precondition(prefix[0]==PXIeStampAPI && prefix[1]==456 && prefix[2]&0xffffffff==(n==0 ? 4:2))
                    _=take(1)
                    let head=take(18)
                    let fields=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                                "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
                    let proof=(0..<Int(head[17])).map{String($0)}+["Tag","DAC","Center","Before","Active","After","Checks","Modes","Fill","Inputs","Elapsed"]
                    let names=fields.map{"RingFront"+$0}+proof.map{"RingFrontEdge"+$0}
                    let values=(head.prefix(17)+take(proof.count)).map{Int($0)}
                    let f=Dictionary(uniqueKeysWithValues:zip(names,values))
                    let front=RingFront(binding:456,tableSHA256:profile.sha256,fields:f)
                    let t=SenseChoice(key:key,preset:preset,version:version)!
                    guard f["RingFrontKey"]==preset.field,f["RingFrontCommands"]==budget.commands,
                          f["RingFrontWaitUS"]==budget.waitUS,front.valid(version:version),
                          let gate=front.stimulus(version),gate.waitKey==key,gate.matches(profile),
                          gate.channel==t.input,gate.rising==t.rising,gate.levelUV==t.levelUV && gate.levelText==t.levelText,
                          gate.waitPreset==preset.field,gate.seconds==seconds,gate.quiet==(n==0),gate.trace==Array(trace[11...13])
                    else {fatalError("Invalid range \(a)/\(b) \(key) \(f)")}
                    // Historical captures stored only the original selector. Reject
                    // cross-version relabeling before checking the legacy menus.
                    precondition(!front.valid(version:237))
                    var prior=f
                    let before=prior["RingFrontEdgeBefore"]!
                    precondition(before&0xffffffff==0x51b20002)
                    prior["RingFrontEdgeBefore"]=(before & ~0xffffffff) | 2
                    let legacy=RingFront(binding:456,tableSHA256:profile.sha256,fields:prior)
                    precondition(!legacy.valid(version:version) && legacy.valid(version:237))
                    precondition(legacy.valid(version:207)==(seconds==40 && preset.field==1000 && key<=495))
                    precondition(legacy.valid(version:208)==(seconds==40 && key<=495))
                    precondition(legacy.valid(version:209)==(seconds==40))
                    precondition(gate.hysteresisPercent==t.hysteresis.percent)
                    precondition(RingStep.inputChoice(t.arguments,board:board)==t)
                    var bad=f
                    bad["RingFrontKey"]=preset.field==1000 ? 500:1000
                    precondition(RingStep.decode(bad,version:version)==nil)
                    bad=f
                    bad["RingFrontEdgeTag"]=gate.tag^(1<<(key<=495 ? 9:12))
                    precondition(RingStep.decode(bad,version:version)==nil)
                    let prefixName=grid ? "level":"range"
                    let dir=root.appendingPathComponent("\(prefixName)-\(a)-\(b)-\(n)")
                    try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                    let writer=try RingWriter(folder:dir,card:"A",id:"0x1c8",seconds:seconds,version:version)
                    let r:RingReport
                    if n==0 {
                        r=try writer.finishNoStart(summary:summary,control:control,trace:trace,origin:"fixture",front:front)
                        quiet+=1
                    } else {
                        for j in 0..<n {
                            let start=at+j*width
                            try writer.append(data.subdata(in:start..<start+width),receivedUS:UInt64(400000+j*(seconds*960)),published:UInt32(j+1))
                        }
                        r=try writer.finish(summary:summary,control:control,trace:trace,origin:"fixture",front:front).report
                        active+=1
                    }
                    let replay=try RingReport.reopen(dir,card:"A",noStart:n==0)
                    let grouped=n>0 && seconds==20
                    precondition(r==replay && r.hasPairedColumns==grouped && r.validNoStart==(n==0))
                    if let plan {
                        let leaf=n==0 ? "A-no-start.json":"A.pxstream"
                        let url=dir.appendingPathComponent(leaf)
                        let path=dir.appendingPathComponent("A-front.json")
                        let (verified,held)=try plan.archived(r)
                        precondition(verified.sha256==profile.sha256 && held == .zero)
                        // Keep a quiet case per shared preset and every moving case.
                        if n>0 || a==b {
                            precondition((try? StreamStartLevels.load(r,folder:dir))==nil)
                            try encoder.encode(plan).write(to:path,options:.withoutOverwriting)
                            let expected=profile.sensePlan(key:key,archive:true,receiver:true)!
                            let start=try StreamStartLevels.read(url)
                            let low=expected.lowV*1000,high=expected.highV*1000
                            precondition(start.matches(r) && start.expired==(n==0) && start.levelUV==gate.levelUV)
                            precondition(start.activeMV==(gate.rising ? high:low) && start.rearmMV==(gate.rising ? low:high))
                            precondition(start.spacingMV==high-low && start.comparator.requestedMV==t.levelMV)
                            precondition(start.comparator.requestedHysteresisMV==t.hysteresis.requestedMV(rangeMV:t.rangeMV))
                            precondition(!start.voltageVerified && !start.physicalChannelsVerified && !start.timebaseVerified)
                            try encoder.encode(start).write(to:dir.appendingPathComponent("start.json"),options:.withoutOverwriting)
                            thresholds+=1
                            if grouped {
                                let values=try StreamLevels.read(url)
                                precondition(values.count==1 && values[0].start==start &&
                                    values[0].lanes.map{$0.input}==[0,1,0,1])
                                try encoder.encode(values).write(to:dir.appendingPathComponent("levels.json"),options:.withoutOverwriting)
                                scaled+=1
                            } else {
                                precondition((try? StreamLevels.read(url))==nil)
                            }
                        }
                    }
                    precondition((try? RingReport.reopen(dir,card:"B",noStart:n==0))==nil)
                }
                if grid {
                    let silent=choice((a+2*b)%4,a==b ? 0:(27*a+13*b)%135-67,(a+b)%4)!
                    try check(0,key:silent.key)
                    if a==b || (a+11)%30==b {
                        let live=choice((a%2)*2+(a==b ? 0:1),a%3==0 ? -1:1,(a+b/2)%4)!
                        try check(a==0 && b==11 ? 1042:3,key:live.key)
                    }
                } else {
                    try check(0,key:1+((3*a+b)&7))
                    if a==b || (a+11)%30==b {
                        try check(a==0 && b==11 ? 1042:3,key:1+(a%4)*2+(a==b ? 0:1))
                    }
                }
            }
        }
        precondition(offset==data.count && active==60 && quiet==900)
        precondition(proofOffset==proof.count && scaled==(grid && seconds==20 ? 60:0) && thresholds==(grid ? 90:0))
        print("Input edge receipts: \(thresholds) comparator pairs, \(scaled) scaled waveforms")
        precondition(grid ? total==91680 && invalid==4800:total==185040 && invalid==38160)
        print("Calibrated waits: \(total) choices, \(invalid) excluded choices, \(quiet) timeouts, \(active) files")
    }
}
