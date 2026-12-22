import Foundation

@main enum AnalogChecks {
    static func words(_ data: Data) -> [UInt64] {
        precondition(data.count % 8 == 0)
        return data.withUnsafeBytes { buffer in
            (0..<(buffer.count/8)).map { buffer.loadUnaligned(fromByteOffset:$0*8,as:UInt64.self) }
        }
    }
    static func checkDrafts(_ name:String, _ entry:UInt64, _ base:Data,
                            _ cases:[(TomicProfile.Choice,Float,UInt32)],
                            _ meta:[UInt64], drafts:inout TomicDrafts) throws -> TomicProfile {
        var data=base, header=meta
        func put(_ i:UInt32,_ n:UInt32) {
            withUnsafeBytes(of:n.littleEndian) { data.replaceSubrange(Int(i)..<(Int(i)+4),with:$0) }
        }
        put(8120,name=="A" ? 0x5651ff09:0x56534c0c)
        put(8124,name=="A" ? 21223:21152)
        put(8044,79)
        put(8040,183)
        put(8048,Float(-1.0e-9).bitPattern)
        put(8052,Float(42e-9).bitPattern)
        put(8056,Float(-800e-9).bitPattern)
        put(8060,Float(1e-9).bitPattern)
        for (c,_,_) in cases {
            var k=PXIeTomicKeys()
            let keys=pxieTomicKeys(UInt32(c.input),UInt32(c.ohm),c.ac && c.ohm==50 ? 1:0,
                                   UInt32(c.bandMHz),UInt32(c.rangeMV),c.rising ? 1:0,&k)
            precondition(keys==PXIeTomicOK)
            put(k.lowSlope,Float(2250).bitPattern)
            put(k.highSlope,Float(2220).bitPattern)
            put(k.range,(Float(c.rangeMV)/1000*1.05).bitPattern)
        }
        let sum=data[CalibrationReport.internalTable].reduce(UInt16(0),{ $0 &+ UInt16($1) })
        header[15]=UInt64(sum)*65537
        let report=try CalibrationReport(card:name,entry:entry,meta:header) { n,bytes in
            let start=(n-PXIeCalibrationFirst)*bytes
            return words(data[start..<(start+bytes)])
        }
        let profile=TomicProfile(report,card:name,registryID:report.registryID)!
        guard let phase=profile.clockPhase else { fatalError("Missing VCXO phase keys") }
        precondition(phase.zero == (name=="A" ? 21223:21152))
        precondition(phase.stepAS == (name=="A" ? 17324:17217))
        let before=data
        for s in [Float.zero, -.zero, -1, .nan, .infinity, -.infinity,
                  .leastNonzeroMagnitude, .greatestFiniteMagnitude, 1] {
            put(8120,s.bitPattern)
            precondition(TomicClockPhase(numeric:data)==nil)
        }
        data=before
        for code:UInt32 in [0,65535,65536,UInt32.max] {
            put(8124,code)
            precondition(TomicClockPhase(numeric:data)==nil)
        }
        data=before
        precondition(TomicClockPhase(numeric:Data(data.dropLast()))==nil)
        precondition(TomicClockPhase(numeric:data+Data([0]))==nil)
        precondition(phase == TomicClockPhase(numeric:data))
        let scan=TomicScreening(profile)
        precondition(scan.card==name && scan.checked==408 && scan.usable==408 && scan.directions.count==4)
        precondition(scan.directions.allSatisfy { $0.firstWarning==nil && $0.checked==102 &&
            $0.usable==102 && $0.issueMask==0 && $0.flagged==0 && $0.unresolved==0 })
        // Corrupt only the high comparator of input 1 on the falling edge.
        var bad=PXIeTomicKeys()
        _=pxieTomicKeys(1,50,1,20,1000,0,&bad)
        put(bad.highSlope,Float.nan.bitPattern)
        let badSum=data[CalibrationReport.internalTable].reduce(UInt16(0),{ $0 &+ UInt16($1) })
        header[15]=UInt64(badSum)*65537
        let fault=try CalibrationReport(card:name,entry:entry,meta:header) { n,bytes in
            let start=(n-PXIeCalibrationFirst)*bytes
            return words(data[start..<(start+bytes)])
        }
        let changed=TomicProfile(fault,card:name,registryID:fault.registryID)!
        let alarm=TomicScreening(changed)
        precondition(alarm.checked==408 && alarm.usable==306)
        let warnings=alarm.directions.filter { $0.firstWarning != nil }
        precondition(warnings.count==1 && warnings[0].input==1 && !warnings[0].rising)
        precondition(warnings[0].flagged==102 && warnings[0].unresolved==102)
        precondition(warnings[0].issueMask==Int(PXIeHealthHighSlope|PXIeHealthHighGuard))
        let publicData=String(decoding:try JSONEncoder().encode(alarm),as:UTF8.self)
        for key in ["numeric","registryID","sha256",changed.sha256,"offsetDAC","highSlope"] {
            precondition(!publicData.contains(key))
        }
        let initial=TomicProfile.Choice()
        let peer=TomicProfile.Choice(input:1)
        precondition(drafts[profile,0]==initial && drafts[profile,1]==peer)
        precondition(profile.timing(input:0,rising:true,divisor:1)?.samples==105)
        precondition(profile.timing(input:0,rising:false,divisor:1)?.clocks == -1)
        precondition(profile.timing(input:1,rising:false,divisor:1250)?.samples == -2)
        precondition(profile.timing(input:1,rising:true,divisor:12500)?.samples==0)
        for i in [-1,2,Int.max] { precondition(profile.timing(input:i,rising:false,divisor:1)==nil) }
        for d in [0,-1,3000,Int.max] { precondition(profile.timing(input:0,rising:false,divisor:d)==nil) }
        let baseline=drafts[route:profile], trigger=baseline.source
        precondition(drafts.comparison(profile)==nil && drafts.pin(profile))
        precondition(drafts.comparison(profile)?.serialCount==0 && drafts.comparison(changed)==nil)
        drafts[profile,1-trigger].rising=false
        precondition(drafts.comparison(profile)?.serialCount==0)
        drafts[profile,trigger].levelV=0.125
        let delta=drafts.comparison(profile)!
        precondition(delta.levels==1 && delta.delayUS==500 && delta.serialCount==6)
        drafts[route:profile]=TomicRouting(source:trigger,recorded:1<<trigger)
        precondition(drafts.comparison(profile)==nil && !drafts.pin(profile))
        drafts[route:profile]=baseline
        precondition(drafts.comparison(profile)?.levels==1 && drafts.pin(profile))
        precondition(drafts.comparison(profile)?.delayUS==0)
        drafts[profile,trigger].levelV=2
        precondition(drafts.comparison(profile)==nil && !drafts.pin(profile))
        drafts[profile,0]=initial
        drafts[profile,1]=peer
        precondition(drafts.comparison(profile)?.levels==1)
        drafts.unpin(profile)
        precondition(drafts.comparison(profile)==nil)
        precondition(profile.combined(initial,initial,source:0)==nil)
        precondition(profile.combined(peer,initial,source:0)==nil)
        precondition(profile.combined(initial,peer,source:Int.max)==nil)
        precondition(profile.combined(.init(ohm:-1),peer,source:1)==nil)
        for (c,_,_) in cases {
            drafts[profile,c.input]=c
            let joint=drafts.preview(profile,source:c.input)!
            let plan=c.plan(profile)
            let src=c.input==0 ? joint.path.0:joint.path.1
            let other=c.input==1 ? joint.path.0:joint.path.1
            precondition(joint.ready==1 && joint.source==UInt32(c.input))
            precondition(joint.rising==(c.rising ? 1:0))
            precondition(src.numeric.lowDAC==plan.lowDAC && src.numeric.highDAC==plan.highDAC)
            precondition(src.numeric.offsetDAC==plan.offsetDAC && src.numeric.actualRange==plan.actualRange)
            precondition(other.numeric.lowDAC==0 && other.numeric.highDAC==0)
            precondition(src.compensation.code==UInt32(c.compensation(profile)!.code))
        }
        var a=TomicProfile.Choice(ohm:50,ac:true,bandMHz:20,rangeMV:500)
        a.offsetV=name=="A" ? 0.1 : -0.1
        drafts[profile,0]=a
        drafts[profile,1]=peer
        drafts[profile,1].levelV=3
        drafts[profile,1].rising=false
        drafts[profile,0]=peer
        precondition(drafts[profile,0]==a && !drafts[profile,1].rising)
        let joint=drafts.preview(profile,source:0)!
        precondition(joint.ready==1 && joint.relayTimeUS==84300 && joint.latch==8)
        precondition(drafts.preview(profile,source:1)!.ready==0)
        let initialRoute=TomicRouting(source:name=="A" ? 0:1)
        precondition(drafts[route:profile]==initialRoute)
        for source in 0...1 {
            for recorded in 1...3 {
                let route=TomicRouting(source:source,recorded:recorded)
                drafts[route:profile]=route
                precondition(route.enabled==recorded | (1<<source))
                precondition(route.triggerOnly==(recorded==(1<<(1-source))))
                let plan=drafts.routed(profile)
                precondition((plan != nil)==route.dualPath)
                if let plan {
                    precondition(plan.ready==(source==0 ? 1:0) && plan.source==source)
                }
                precondition(drafts[profile,0]==a && drafts[profile,1].levelV==3)
                precondition(drafts[route:changed]==initialRoute)
            }
        }
        let final=drafts[route:profile]
        for bad in [TomicRouting(source:Int.max),TomicRouting(source:-1),TomicRouting(source:0,recorded:0),
                    TomicRouting(source:1,recorded:4)] {
            drafts[route:profile]=bad
            precondition(!bad.valid && bad.enabled==0 && drafts[route:profile]==final)
        }
        return profile
    }

    // Compute synthetic mode-0 offsets in the order of the runtime image.
    static func singleAddresses(_ c:TomicProfile.Choice) -> (UInt32,UInt32,UInt32) {
        let range = [50,100,200,500,631,1000,2000,5000,10000,20000,50000].firstIndex(of:c.rangeMV)!
        let filter = [20,175,0].firstIndex(of:c.bandMHz)!
        let row = c.input*3+filter
        if c.ohm == 50 {
            let at = UInt32(4*((2*row + (c.ac ? 1:0))*8+range))
            return (8256+at,10176+at,12096+at)
        }
        let at = UInt32(4*(row*11+range))
        return (14016+at,15336+at,16656+at)
    }

    static func compareBanks(_ profile:TomicProfile,board:Int,data:Data,
                             cases:[(TomicProfile.Choice,Float,UInt32)]) {
        for (c,span,mid) in cases {
            guard let comparison=TomicBankComparison(profile,c) else {fatalError("missing bank")}
            let i=c.input*2,base=board*200+50+i
            let trim=TomicConverterTrim(adc:i,offset:base,gain:base+10,phase:base+20)
            precondition(comparison.single.primary==trim)
            precondition(comparison.paired.primary==profile.converter(i))
            precondition(comparison.paired.spanV==Double(span))
            precondition(comparison.single.spanV==Double(span*0.97))
            precondition(comparison.paired.baselineV==Double(Float(0.000012)))
            precondition(comparison.single.baselineV==Double(Float(-0.000012)))
            precondition(comparison.paired.centerDAC==Int(mid)+1)
            precondition(comparison.single.centerDAC==Int(mid)-440)
            precondition(comparison.centerDelta == -441)
            var draft=c
            draft.offsetV=0.25
            draft.levelV=1.5
            precondition(TomicBankComparison(profile,draft)==comparison)
        }
        // An unusable comparison must not change the primary profile.
        let c=TomicProfile.Choice()
        let (center,span,zero)=singleAddresses(c)
        let broken:[(UInt32,UInt32)] = [
            (center,0),(center,65535),(span,0),(span,Float.nan.bitPattern),
            (span,Float.infinity.bitPattern),(zero,Float.nan.bitPattern),(zero,Float(2).bitPattern),
            (zero,Float(1).bitPattern),(zero,Float(-1).bitPattern),
            (18064,1024),(18160,UInt32.max),(18256,65536),
            (18048,1024),(18144,65536),(18240,UInt32.max)]
        let peer=TomicProfile.Choice(input:1)
        for (index,word) in broken {
            var bad=data
            withUnsafeBytes(of:word.littleEndian) {bad.replaceSubrange(Int(index)..<Int(index)+4,with:$0)}
            precondition(TomicBankComparison(image:bad,choice:c)==nil)
            precondition(TomicBankComparison(image:bad,choice:peer)==TomicBankComparison(profile,peer))
        }
        for bad in [data.dropLast(),data+Data([0]),Data()] {
            precondition(TomicBankComparison(image:bad,choice:c)==nil)
        }
        for invalid in [TomicProfile.Choice(input:2),.init(input:Int.min),.init(ohm:0),
                        .init(rangeMV:631),.init(bandMHz:1750),.init(ohm:50,rangeMV:10000)] {
            precondition(TomicBankComparison(profile,invalid)==nil)
        }
    }

    static func archivedBanks(_ file:String) throws {
        let report=try JSONDecoder().decode(CalibrationReport.self,from:Data(contentsOf:URL(fileURLWithPath:file)))
        guard let p=TomicProfile(report,card:report.card,registryID:report.registryID,use:.edgeArchive) else {
            fatalError("invalid archive")
        }
        func columns(_ row:TomicBankComparison.Row)->[Int] {
            [row.centerDAC,Int(Float(row.spanV).bitPattern),Int(Float(row.baselineV).bitPattern),
             row.primary.adc,row.primary.offset,row.primary.gain,row.primary.phase]
        }
        var rows=[[Int]]()
        for input in 0...1 {
            for z in [50,1_000_000] {
                for mv in TomicProfile.Choice(ohm:z).ranges {
                    for ac in [false,true] {
                        for filter in [0,20,175] {
                            let c=TomicProfile.Choice(input:input,ohm:z,ac:ac,bandMHz:filter,rangeMV:mv)
                            guard let b=TomicBankComparison(p,c) else {fatalError("invalid comparison")}
                            rows.append([input,z,mv,ac ? 1:0,filter] + columns(b.paired) + columns(b.single))
                        }
                    }
                }
            }
        }
        precondition(rows.count==204)
        FileHandle.standardOutput.write(try JSONEncoder().encode(rows))
    }

    static func allScales() throws {
        var drafts=TomicDrafts()
        var profiles=[TomicProfile]()
        var count = 0
        var digests = Set<String>()
        for (board,name) in ["A","B"].enumerated() {
            var data = Data(count:CalibrationReport.bytes)
            var cases = [(TomicProfile.Choice,Float,UInt32)]()
            func put(_ index:UInt32, _ value:UInt32) {
                let start = Int(index)
                withUnsafeBytes(of:value.littleEndian) { data.replaceSubrange(start..<(start+4),with:$0) }
            }
            for adc in 0...3 {
                for i in 0...2 {
                    put(UInt32(18048+96*i+4*adc),UInt32(480+20*board+4*i+adc))
                    put(UInt32(18064+96*i+4*adc),UInt32(50+200*board+10*i+adc))
                }
            }
            for input in 0...1 {
                for bucket in 0...2 {
                    put(UInt32(692+12*input+4*bucket), UInt32(0x7000 + 100*board + 10*input + bucket))
                }
                for ohm in [50,1_000_000] {
                    for mv in TomicProfile.Choice(ohm:ohm).ranges {
                        for ac in [false,true] {
                            for bw in [0,20,175] {
                                for rising in [false,true] {
                                    let choice = TomicProfile.Choice(input:input,ohm:ohm,ac:ac,bandMHz:bw,rangeMV:mv,rising:rising)
                                    var keys = PXIeTomicKeys()
                                    let coupling:UInt32 = ac && ohm==50 ? 1 : 0
                                    let result = pxieTomicKeys(UInt32(input),UInt32(ohm),coupling,UInt32(bw),UInt32(mv),
                                                               rising ? 1 : 0,&keys)
                                    precondition(result==PXIeTomicOK)
                                    let mid = 31700 + UInt32(board*1000+input*100+bw/10) + coupling*30
                                    let span = Float(mv)/1000 * Float(mid)/32000
                                    put(keys.slope,Float(42751).bitPattern)
                                    put(keys.mid,mid)
                                    put(keys.range,span.bitPattern)
                                    let (a,b,d)=singleAddresses(choice)
                                    put(a,mid-439)
                                    put(b,(span*0.97).bitPattern)
                                    put(d,Float(-0.000012).bitPattern)
                                    put(keys.zero,Float(0.000012).bitPattern)
                                    put(keys.lowMid,2020)
                                    put(keys.lowSlope,Float(2722).bitPattern)
                                    put(keys.highMid,2047)
                                    put(keys.highSlope,Float(2757).bitPattern)
                                    cases.append((choice,span,mid))
                                }
                            }
                        }
                    }
                }
            }
            let entry=UInt64(129+board)
            var meta:[UInt64] = [UInt64(PXIeStampAPI),entry,0,16384,UInt64(data.count),8,50000,7,63,23,0,0,0,0,0,0]
            for (i,range) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
                meta[i+10] = UInt64(data[range].reduce(UInt16(0),{ $0 &+ UInt16($1) }))*65537
            }
            let cal = try CalibrationReport(card:name,entry:entry,meta:meta) { n,bytes in
                let start=(n-PXIeCalibrationFirst)*bytes
                return words(data[start..<(start+bytes)])
            }
            guard let profile = TomicProfile(cal,card:name,registryID:cal.registryID) else { fatalError() }
            compareBanks(profile,board:board,data:data,cases:cases)
            let noted=TomicScreening(profile)
            precondition(noted.checked==408 && noted.usable==0)
            precondition(noted.directions.allSatisfy { $0.unresolved==0 && $0.flagged==102 })
            digests.insert(profile.sha256)
            profiles.append(try checkDrafts(name,entry,data,cases,meta,drafts:&drafts))
            for (index,saved) in profiles.enumerated() {
                precondition(drafts[saved,0].offsetV==(index==0 ? 0.1:-0.1))
            }
            precondition(drafts[profile,0]==TomicProfile.Choice())
            precondition(drafts[profile,1]==TomicProfile.Choice(input:1))
            for invalid in [TomicProfile.Choice(input:-1), .init(input:Int.max), .init(ohm:75),
                            .init(rangeMV:631), .init(ohm:50,rangeMV:10000), .init(bandMHz:500)] {
                precondition(invalid.compensation(profile)==nil)
                precondition(invalid.issues(profile)==Int(PXIeHealthSelection))
            }
            for adc in 0...3 {
                let base = 480+20*board+adc
                precondition(profile.converter(adc)==TomicConverterTrim(adc:adc,offset:base,gain:base+4,phase:base+8))
            }
            for a in [-1,4,Int.min,Int.max] { precondition(profile.converter(a)==nil) }
            put(18048,1024)
            put(18148,0x80000000)
            put(18248,.max)
            meta[15] = UInt64(data[CalibrationReport.internalTable].reduce(UInt16(0),{ $0 &+ UInt16($1) }))*65537
            put(692,0x10000)
            meta[13] = UInt64(data[CalibrationReport.external].reduce(UInt16(0),{ $0 &+ UInt16($1) }))*65537
            let wide = try CalibrationReport(card:name,entry:entry,meta:meta) { n,bytes in
                let start=(n-PXIeCalibrationFirst)*bytes
                return words(data[start..<(start+bytes)])
            }
            let wideProfile=TomicProfile(wide,card:name,registryID:wide.registryID)!
            for badADC in 0...2 { precondition(wideProfile.converter(badADC)==nil) }
            precondition(wideProfile.converter(3)==profile.converter(3))
            precondition(TomicProfile.Choice().compensation(wideProfile)==nil)
            precondition(TomicProfile.Choice(input:1).compensation(wideProfile) != nil)
            for (choice,span,mid) in cases {
                let key: Int
                switch (choice.ohm,choice.rangeMV) {
                case (1_000_000,50...1000): key=0
                case (1_000_000,2000...10000): key=1
                default: key=2
                }
                let cap = TomicCompensation(offset:692+12*choice.input+4*key, keyMV:[50,2000,20000][key],
                    code:UInt16(0x7000+100*board+10*choice.input+key))
                precondition(choice.compensation(profile)==cap)
                var flags = Int(PXIeHealthLowSlope|PXIeHealthHighSlope|PXIeHealthTDC)
                if board==0 { flags |= Int(PXIeHealthRange) }
                precondition(choice.issues(profile)==flags)
                flags |= Int(PXIeHealthTrim)
                if choice.input==0 && key==0 { flags |= Int(PXIeHealthCaps) }
                precondition(choice.issues(wideProfile)==flags)
                var plan = choice.plan(profile)
                guard let scale = TomicPreviewScale(plan) else { fatalError() }
                precondition(scale.voltsPerCode == Double(span)/1024 && plan.offsetDAC==mid+1)
                precondition(scale.volts(code:0)==Double(Float(0.000012))-1.0/42751.0)
                precondition(scale.volts(code:Int.min)==nil && scale.volts(code:Int.max)==nil)
                precondition(scale.volts(code:-513)==nil && scale.volts(code:512)==nil)
                for code in -512...511 {
                    let aligned = UInt16(bitPattern:Int16(code*64))
                    precondition(scale.volts(code:code)==scale.volts(alignedWord:aligned))
                    precondition(scale.volts(code:code)==Double(code)*Double(span)/1024+plan.actualOffset)
                    precondition(scale.volts(alignedWord:aligned | 1)==nil)
                }
                count += 1
                let range = plan.actualRange
                for bad in [0,-1,Double.nan,Double.infinity,Double.leastNonzeroMagnitude] {
                    plan.actualRange = bad
                    precondition(TomicPreviewScale(plan)==nil)
                }
                plan.actualRange=range
                plan.actualOffset = .nan
                precondition(TomicPreviewScale(plan)==nil)
            }
        }
        precondition(count==816 && digests.count==2 && TomicPreviewScale(PXIeTomicPlan())==nil)
        print("Preview: 816 choices, joint controls, per-edge table screening and compensation keys across two independent tables, all signed and aligned 10-bit codes checked")
    }

    static func checkTrims(_ file: String) throws {
        let data=try Data(contentsOf:URL(fileURLWithPath:file))
        precondition(data.count==128+CalibrationReport.bytes)
        let meta=words(data.prefix(128)), numeric=Data(data.dropFirst(128))
        var header:[UInt64]=[UInt64(PXIeStampAPI),0x123,0,16384,UInt64(numeric.count),8,56000,7,63,23,0,0,0,0,0,0]
        for (i,range) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
            let sum=numeric[range].reduce(UInt16(0),{ $0 &+ UInt16($1) })
            header[i+10]=UInt64(sum)*65537
        }
        let table=try CalibrationReport(card:"A",entry:0x123,meta:header) { n,bytes in
            let start=(n-PXIeCalibrationFirst)*bytes
            return words(numeric[start..<(start+bytes)])
        }
        guard let profile=TomicProfile(table,card:"A",registryID:"0x123") else { fatalError() }
        let report=try TomicTrimReport(profile:profile,meta:meta)
        let copy=try JSONDecoder().decode(TomicTrimReport.self,from:JSONEncoder().encode(report))
        precondition(report==copy && copy.verified(against:profile) && TomicTrimReport.usable(profile))
        precondition(copy.published["TrimStatus"]==14 && copy.published["TrimWrites"]==254)
        for i in 0..<4 {
            precondition(copy.value(.before,i)==TomicConverterTrim(adc:i,offset:512,gain:513,phase:514))
            precondition(copy.value(.active,i)==TomicConverterTrim(adc:i,offset:480+i,gain:500+i,phase:520+i))
        }
        precondition(copy.value(.active,-1)==nil && copy.value(.before,4)==nil)
        var mutations=0
        for i in 0..<16 {
            for bit in 0..<64 {
                // Unconstrained observations (elapsed time, previous selector,
                // old trim words and initial trimmer) can legitimately differ.
                if (i==4 && bit<32) || (i==5 && (32...34).contains(bit)) ||
                   ((8...11).contains(i) && bit<30) || (i>=12 && (32...35).contains(bit)) { continue }
                var changed=meta
                changed[i]^=1<<bit
                if let candidate=try? TomicTrimReport(profile:profile,meta:changed) {
                    precondition(!candidate.verified(against:profile))
                }
                mutations+=1
            }
        }
        try JSONEncoder().encode(copy).write(to:URL(fileURLWithPath:file+".json"))
        try JSONEncoder().encode(table).write(to:URL(fileURLWithPath:file+".table"))
        print("ADC trim: four pre/post triples, table lookup and",mutations,"single-bit mutations passed")
    }
    static func main() throws {
        if CommandLine.arguments.count==4 && CommandLine.arguments[1]=="--front-detail" {
            do {
                let urls=CommandLine.arguments.dropFirst(2).map{URL(fileURLWithPath:$0)}
                let d=try FrontDiagnostics.archived(table:boundedFile(urls[0],maxMiB:1),
                                                    front:boundedFile(urls[1],maxMiB:1))
                FileHandle.standardOutput.write(try JSONEncoder().encode(d))
            } catch { exit(2) }
            return
        }
        if CommandLine.arguments.count==4 && CommandLine.arguments[1]=="--clock" {
            for (name,path) in zip(["A","B"],CommandLine.arguments.dropFirst(2)) {
                let table=try JSONDecoder().decode(CalibrationReport.self,from:Data(contentsOf:URL(fileURLWithPath:path)))
                guard let p=TomicProfile(table,card:name,registryID:table.registryID,use:.edgeArchive),
                      let c=p.clockPhase else { throw ScopeError("Invalid stored clock phase calibration") }
                print(name,p.sha256,c.zero,c.stepAS,String(Float(c.slope).bitPattern,radix:16))
            }
            return
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[1]=="--banks" {
            try archivedBanks(CommandLine.arguments[2])
            return
        }
        if CommandLine.arguments.count==4 { try checkTrims(CommandLine.arguments[3]) }
        try allScales()
        let sweep=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        let edge=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
        let numeric=Data(sweep.suffix(CalibrationReport.bytes))
        var header=[UInt64](repeating:0,count:16)
        header[0]=UInt64(PXIeStampAPI)
        header[3]=16384; header[4]=UInt64(numeric.count); header[5]=8
        header[6]=56000; header[7]=7; header[8]=63; header[9]=23
        for (i,range) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
            let sum=numeric[range].reduce(UInt16(0),{ $0 &+ UInt16($1) })
            header[i+10]=UInt64(sum)*65537
        }
        let base=["CalReady":1,"CalMatched":63,"CalRestored":1,"Recheck":2,"RecheckRestored":1,"PCICommand":0]
        var pair=[base,base]
        let missing=AnalogTest.next(pair)
        precondition(missing?.0 == .front && missing?.1 == "A")
        var reports=[AnalogReport]()
        for test in AnalogTest.allCases {
            for (i,name) in ["A","B"].enumerated() {
                let id=UInt64(456+i)
                header[1]=id
                let cal=try CalibrationReport(card:name,entry:id,meta:header) { n,bytes in
                    let start=(n-PXIeCalibrationFirst)*bytes
                    return words(numeric[start..<(start+bytes)])
                }
                let rid="0x"+String(id,radix:16)
                guard let p=TomicProfile(cal,card:name,registryID:rid) else { fatalError() }
                precondition(TomicProfile(cal,card:name,registryID:"0x111")==nil)
                precondition(TomicProfile(cal,card:name=="A" ? "B":"A",registryID:rid)==nil)
                var draft=TomicProfile.Choice()
                precondition(draft.ranges.count==10 && draft.maxOffsetV==0.5)
                draft.ac=true
                precondition(draft.sharedACRow && draft.plan(p).status==PXIeTomicOK)
                precondition(draft.plan(p).offsetDAC==TomicProfile.Choice().plan(p).offsetDAC)
                draft.selectImpedance(50)
                precondition(!draft.sharedACRow && draft.ranges.count==7 && !draft.ranges.contains(631))
                draft.selectImpedance(1_000_000)
                draft.ac=false
                draft.input = -1
                precondition(draft.plan(p).status==PXIeTomicInvalid)
                draft.input=i
                let plan=draft.plan(p)
                precondition(plan.status==PXIeTomicOK && plan.offsetDAC==32933+i*45 && plan.bandMHz==300)
                let actual=p.disconnected(input:i).plan(p)
                precondition(actual.status==PXIeTomicOK && actual.offsetDAC==32733+i*45 && actual.bandMHz==20)
                precondition(plan.keys.mid != actual.keys.mid && plan.keys.range != actual.keys.range)
                let size=test.byteCount+128
                let start=test == .edge ? i*size : 0
                let data=words((test == .edge ? edge : sweep)[start..<(start+size)])
                var meta=Array(data.prefix(16))
                meta[1]=id
                let raw=Array(data.dropFirst(16))
                func decode(_ v:[UInt64], _ bytes:[UInt64]) throws -> AnalogReport {
                    try AnalogReport(test:test,profile:p,meta:v,words:bytes)
                }
                let report=try decode(meta,raw)
                precondition(report.verified(against:p))
                let copy=try JSONDecoder().decode(AnalogReport.self,from:JSONEncoder().encode(report))
                precondition(copy.verified(against:p) && copy.published==report.published)
                let next=AnalogTest.next(pair)
                precondition(next?.0==test && next?.1==name)
                var bad=pair
                bad[1]["RecordFailure"]=0
                precondition(AnalogTest.next(bad)==nil)
                bad=pair
                bad[0]["CalRestored"]=0
                precondition(AnalogTest.next(bad)==nil)
                if i==0 {
                    bad=pair
                    bad[1].merge(report.published) { _,v in v }
                    precondition(AnalogTest.next(bad)==nil)
                }
                pair[i].merge(report.published) { _,v in v }
                reports.append(report)
                let invalidMeta=test == .front ? [2,3,4,5,7,9,10,11,12,13,14,15] : [2,3,4,5,6,7,9,10,11,12,13,15]
                for n in invalidMeta {
                    var fault=meta
                    fault[n]^=1
                    let bad=try decode(fault,raw)
                    precondition(!bad.verified(against:p))
                }
                if test == .front {
                    precondition(report.sums.count==7)
                    guard let d=FrontDiagnostics(report,profile:p) else { fatalError("per-column response") }
                    let replay=try FrontDiagnostics.archived(table:JSONEncoder().encode(cal),front:JSONEncoder().encode(report))
                    precondition(d==replay && d.columns.count==4 && d.channels.count==2)
                    for (n,c) in d.columns.enumerated() {
                        precondition(c.column==n && c.input==n/2 && c.frames.count==7)
                        precondition(c.otherPeakCodes==0 && c.driftCodes==0)
                        precondition(c.errorCodes==c.responseCodes[n/2]-d.channels[n/2].predictedStep)
                        for (j,f) in c.frames.enumerated() {
                            precondition(f.sum==report.sums[j][n] && f.mean==Double(f.sum)/24 && f.acRMS>=0)
                            precondition(f.minimum<=f.maximum && f.minimum > -512 && f.maximum<511)
                        }
                    }
                    guard let rows=report.frontResponse(p), rows.count==2 else { fatalError("front display") }
                    for (j,row) in rows.enumerated() {
                        precondition(row.input==j && row.card==name && row.columns==[2*j,2*j+1])
                        precondition(row.initial==Double(2*j)-2.5 && row.returned==row.initial)
                        precondition(row.positive>row.initial && row.negative<row.initial)
                        precondition(row.measuredStep==row.positive-row.negative && row.predictedStep>0)
                    }
                    for bit in [32,40,41,48,52,56,57,63] {
                        var altered=meta
                        altered[10]^=UInt64(1)<<bit
                        let rejected=try decode(altered,raw)
                        precondition(rejected.frontResponse(p)==nil)
                    }
                    var fault=raw
                    fault[0]=511
                    let bad=try decode(meta,fault)
                    precondition(!bad.verified(against:p) && FrontDiagnostics(bad,profile:p)==nil)
                } else {
                    precondition(FrontDiagnostics(report,profile:p)==nil)
                    precondition(report.trace.count==PXIeEdgeTraceWords)
                    for j in 0..<PXIeEdgeTraceWords {
                        var fault=raw
                        fault[j]=UInt64.max
                        let bad=try decode(meta,fault)
                        precondition(!bad.verified(against:p))
                    }
                }
                do { _=try decode(meta,Array(raw.dropLast())); fatalError() } catch {}
                do { _=try decode(Array(meta.dropLast()),raw); fatalError() } catch {}
            }
        }
        precondition(reports.count==4 && AnalogTest.next(pair)==nil)
        print("Analog Swift: both reports, table association, FPGA counters and sequence fail-closed checks passed")
    }
}
