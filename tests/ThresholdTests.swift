import Foundation

extension WaitRingTests {
    // The input is the same CRC-checked, synthetic transport envelope used for
    // the C++ wait tests. It may also carry a previously verified numeric image.
    static func thresholds(_ data:Data,card:String,steps:Bool,adc:Bool) throws {
        precondition(!steps || !adc)
        if adc {
            typealias Point=ThresholdADC.Point
            for code in -512...511 {
                let mv=Double(code)*0.125-1.25
                let a=Point(mv,zero:-1.25,step:0.125)!
                precondition(a.inside && a.nearestCode==code && a.residualMV==0 && a.code==Double(code))
            }
            for mv in [-512.001,511.001] {
                let a=Point(mv,zero:0,step:1)!
                precondition(!a.inside && a.marginMV<0 && a.nearestCode==nil && a.residualMV==nil)
            }
            for t in [-1.5,1.5] {precondition(Point(t,zero:0,step:1)?.nearestCode==Int(t.rounded()))}
            for step in [Double.zero,-1,Double.leastNonzeroMagnitude,Double.greatestFiniteMagnitude,.nan,.infinity] {
                precondition(Point(0,zero:1,step:step)==nil)
            }
            precondition(Point(.nan,zero:0,step:1)==nil && Point(0,zero:.infinity,step:1)==nil)
        }
        typealias Request=ThresholdRequest
        for (text,uv) in [("0",0),("+.125",125),("-0.001",-1),("001.05",1050),
                          ("-12.5",-12500),("+12500.000",12500000),("-12500",-12500000)] {
            precondition(Request.microvolts(text)==uv)
        }
        for text in [""," ","+","-",".","+.","5.","0.0001","12.5000","12500.001","+12501",
                     "000000","1e2","nan","-Inf","0x10","- 1.0","1,000","1..2","123 mV",
                     "０","−1.5","1\n","100\u{0}","1.1.1",String(repeating:"1", count:120)] {
            precondition(Request.microvolts(text)==nil)
        }
        let valid=[card,"1","falling","-9.125"]
        precondition(Request(arguments:valid)==Request(arguments:valid+["auto"]))
        for w in InputHysteresis.allCases {
            precondition(Request(arguments:valid+[w.argument ?? "auto"])?.width==w)
        }
        for x in [["C","1","falling","0"],[card,"01","falling","0"],[card,"-1","rising","0"],
                  [card,"0","Rise","0"],valid+["h2"],valid+["h5","h5"],valid+[""],[]] {
            precondition(Request(arguments:x)==nil)
        }
        var offset=0
        func take(_ count:Int)->[UInt64] {
            defer {offset+=8*count}
            return data.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
                (0..<count).map {bytes.loadUnaligned(fromByteOffset:offset+$0*8,as:UInt64.self)}
            }
        }
        let table=try CalibrationReport(card:card,entry:456,meta:take(16)) {_,n in take(n/8)}
        let origin=TomicProfile(table,card:card,registryID:table.registryID)!
        let base=TomicFrontPreset(rangeMV:1000,bandMHz:20)!
        let split=TomicFrontPreset(rangeMV:1000,bandMHz:20,second:TomicFrontPreset(rangeMV:2000,bandMHz:175)!)!
        let moved=TomicPosition(-2,1,acMask:1,loadMask:2)!
        let center=origin.qualified(base)!
        let other=origin.qualified(split)!
        let high=Request(card:card,input:0,rising:true,millivolts:"250.001",width:.automatic)!
        let lower=Request(card:card,input:0,rising:true,millivolts:"-249",width:.wide)!
        let upper=Request(card:card,input:0,rising:false,millivolts:"249",width:.wide)!
        let quiet=Request(card:card,input:0,rising:true,millivolts:"0",width:.automatic)!
        for r in [high,lower,upper] {
            precondition(ThresholdMatch.nearest(r,profile:center,preset:base)==nil)
            precondition(ThresholdSteps.resolve(r,profile:center,preset:base)==nil)
        }
        precondition(ThresholdMatch.nearest(quiet,profile:other,preset:base)==nil)
        precondition(ThresholdMatch.nearest(quiet,profile:center,preset:base,position:moved)==nil)
        precondition((ThresholdMatch.nearest(quiet,profile:center,preset:base,shared:true) != nil)==(card=="A"))
        let recordArgs=valid+["h1"]
        for path in [moved, .zero,TomicPosition(0,0,acMask:2,loadMask:1)!] {
            let preview=RecordThresholdRequest(arguments:recordArgs+path.arguments)!
            precondition(preview.position==path && preview.trigger.width == .narrow)
        }
        for extra in [["0","0"],["5","0"],["-2"],["-2","1","AC0"],["-2","1","50r0","ac0"],
                      ["-2","1","ac0","h5"],["0","0","ac0","50r1","4r"]] {
            precondition(RecordThresholdRequest(arguments:recordArgs+extra)==nil)
        }
        precondition(RecordThresholdRequest(arguments:valid)==nil)
        precondition(ThresholdMatch.nearest(quiet,profile:center,preset:base,shared:true,
                                            acquisition:.records) != nil ? card=="A":card=="B")
        let badRange=TomicFrontPreset(rangeMV:10000,bandMHz:20)!
        precondition(ThresholdMatch.nearest(quiet,profile:origin.qualified(badRange)!,preset:badRange,
                                            position:moved,acquisition:.records)==nil)
        let shifted=Request(card:card,input:0,rising:true,millivolts:"225",width:.automatic)!
        precondition(ThresholdMatch.nearest(shifted,profile:center,preset:base,position:moved,
                                            acquisition:.records)==nil)
        var rows=[ThresholdMatch]()
        var grids=[ThresholdSteps]()
        var estimates=[ThresholdADC]()
        func run(_ preset:TomicFrontPreset,shared:Bool,position:TomicPosition,
                 acquisition:ThresholdAcquisition = .stream) {
            let p=origin.qualified(preset)!
            for side in 0...3 {
                let ch=side&1,rising=side<2,unit=p.range(ch)*5/2
                for w in InputHysteresis.allCases {
                    // Between adjacent legal levels and deliberately on
                    // opposite sides of zero for the two comparator directions.
                    let requested=(rising ? 1:-1)*(unit*16+unit/2)
                    let text=SenseChoice.millivolts(requested)
                    let r=Request(card:card,input:ch,rising:rising,millivolts:text,width:w)!
                    guard let m=ThresholdMatch.nearest(r,profile:p,preset:preset,position:position,shared:shared,acquisition:acquisition),
                          let choice=m.choice(for:r,profile:p,preset:preset,position:position,shared:shared,acquisition:acquisition)
                    else {preconditionFailure("Missing \(card) \(preset.field) side \(side) width \(w) shared \(shared)")}
                    precondition(m.nominalUV==choice.levelUV && m.requestedUV==requested && m.input==ch)
                    let spacing=p.range(ch)/2
                    precondition(m.stepUV==(acquisition == .records ? spacing:nil))
                    precondition(m.nominalUV==m.step*(m.stepUV ?? spacing*5))
                    precondition(abs(m.errorMV)*1000<=Double(m.stepUV ?? spacing*5))
                    precondition(m.rising==rising && (m.activeMV>m.rearmMV)==rising)
                    precondition(m.tableSHA256==table.sha256 && m.registryID==table.registryID && !m.applied && !m.voltageVerified)
                    precondition(m.choice(for:r,profile:p,preset:preset,position:position,shared:!shared,acquisition:acquisition)==nil)
                    precondition(m.choice(for:r,profile:p,preset:preset,position:position == .zero ? moved:.zero,shared:shared,acquisition:acquisition)==nil)
                    let stale=[Request(card:card,input:ch,rising:!rising,millivolts:text,width:w)!,
                               Request(card:card,input:1-ch,rising:rising,millivolts:text,width:w)!,
                               Request(card:card,input:ch,rising:rising,millivolts:"0.001",width:w)!,
                               Request(card:card,input:ch,rising:rising,millivolts:text,width:w == .automatic ? .wide:.automatic)!,
                               Request(card:card=="A" ? "B":"A",input:ch,rising:rising,millivolts:text,width:w)!]
                    for old in stale {
                        precondition(m.choice(for:old,profile:p,preset:preset,position:position,shared:shared,acquisition:acquisition)==nil)
                    }
                    precondition(m.choice(for:r,profile:p,preset:preset,position:position,shared:shared,
                                          acquisition:acquisition == .stream ? .records:.stream)==nil)
                    if acquisition == .records {
                        precondition(choice.held==position && m.acquisition == .records)
                        precondition(SenseChoice.decode(choice.arguments,preset:preset,version:p.version)==choice)
                        precondition(m.impedanceOhms==position.impedanceOhms[ch])
                        precondition(m.bandwidthMHz==position.bandwidthMHz(p.band(ch))[ch])
                    } else if !shared {
                        var snapshot=preset.fields
                        snapshot["ProbeVersion"]=p.version
                        precondition(RingStep.inputChoice(choice.arguments,board:snapshot)==choice)
                    } else {
                        let level=DuoLevel(input:ch,rising:rising,steps:m.step,width:w.rawValue)!
                        precondition(DuoLevel(arguments:level.arguments)==level)
                        precondition(p.sharedPlan(level.key,held:m.pathKey>>16)?.0.levelUV==choice.levelUV)
                    }
                    if adc {
                        let placed=ThresholdADC.resolve(m,request:r,profile:p,preset:preset,
                                                         position:position,shared:shared,acquisition:acquisition)!
                        precondition(placed.selected==m && placed.offsetDAC==position.plan(p,input:ch).offsetDAC)
                        precondition((placed.edge.code>placed.rearm.code)==rising && !placed.physicalChannelsVerified)
                        precondition(placed.lowMV<placed.zeroMV && placed.highMV>placed.zeroMV && placed.separationCodes>0)
                        for point in [placed.edge,placed.rearm] {
                            precondition(point.inside==(point.nearestCode != nil) && point.inside==(point.marginMV>=0))
                            if let delta=point.residualMV {precondition(abs(delta)<=placed.mvPerCode/2+1e-12)}
                        }
                        precondition(ThresholdADC.resolve(m,request:stale[0],profile:p,preset:preset,
                                                           position:position,shared:shared,acquisition:acquisition)==nil)
                        precondition(ThresholdADC.resolve(m,request:r,profile:p,preset:preset,
                                                           position:position,shared:!shared,acquisition:acquisition)==nil)
                        estimates.append(placed)
                    }
                    if steps {
                        let result=ThresholdSteps.resolve(r,profile:p,preset:preset,position:position,
                                                          shared:shared,acquisition:acquisition)!
                        precondition(result.selected==m)
                        precondition(result.samePairUV.contains(m.nominalUV))
                        precondition(Set(result.samePairUV).isSubset(of:Set(result.sameEdgeUV)))
                        precondition(result.samePairUV==result.samePairUV.sorted() && result.sameEdgeUV==result.sameEdgeUV.sorted())
                        precondition(result.validSettings>=result.distinctPairs && result.distinctPairs>=result.distinctEdgeCodes)
                        if let lower=result.lower {precondition(lower.activeMV<m.activeMV)}
                        if let upper=result.upper {precondition(upper.activeMV>m.activeMV)}
                        grids.append(result)
                    }
                    rows.append(m)
                }
            }
        }
        for band in [20,175,300] {
            for mv in TomicProfile.testRanges {
                let preset=TomicFrontPreset(rangeMV:mv,bandMHz:band)!
                run(preset,shared:false,position:.zero)
                if card=="A" {run(preset,shared:true,position:.zero)}
            }
        }
        run(split,shared:false,position:.zero)
        if card=="A" {run(split,shared:true,position:moved)}
        let wide=TomicFrontPreset(rangeMV:1000,bandMHz:300)!
        let loadBoth=TomicPosition(1,-1,acMask:2,loadMask:3)!
        func record(_ preset:TomicFrontPreset,_ position:TomicPosition) {
            run(preset,shared:false,position:position,acquisition:.records)
            if card=="A" {run(preset,shared:true,position:position,acquisition:.records)}
        }
        for band in [20,175,300] {
            for mv in TomicProfile.testRanges {record(TomicFrontPreset(rangeMV:mv,bandMHz:band)!,.zero)}
        }
        record(split,moved)
        record(wide,loadBoth)
        let encoded=try adc ? JSONEncoder().encode(estimates):
            (steps ? JSONEncoder().encode(grids):JSONEncoder().encode(rows))
        FileHandle.standardOutput.write(encoded)
    }
}
