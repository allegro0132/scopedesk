import Foundation

extension ApertureTests {
    static func pulseMetrics() throws {
        // The two windows may borrow one reference tick. The path delay
        // must be unchanged in both cases, including a negative fine floor.
        for startsHigh in [false,true] {
            for count in [4,5] {
                var edges=[PulsePilot.Edge]()
                var at=9214
                for i in 0..<count {
                    let rising=(i%2==0) != startsHigh
                    edges.append(.init(group:at,rising:rising,relativePS:0,skewPS:[0,0],minCoherence:1))
                    at+=rising ? 626250:623750
                }
                for dt in -1...1 {
                    for fine in -1...7 {
                        let epoch:Int64 = -750200
                        let geometry=DSP.Origin(senderGroup:fine,receiverGroup:0,tickDelta:epoch+Int64(dt))
                        let delta=Double(8*dt-fine)*800+1603.5
                        let m=PulsePilot.Reading(low:[100,101,-4,-3],high:[402,401,300,303],
                            pairs:[],edges:edges,relativePS:delta,risingPS:delta,fallingPS:delta,
                            worstSpreadPS:0,periodGroups:1250000)
                        let before=try m.delayPS(origin:geometry,epoch:epoch)
                        precondition(before==1603.5 && ClockDeskew.wrap(before)==3.5)
                        precondition(m.frequencyHz==1000 && abs(m.dutyPercent-50.1)<1e-7)
                        precondition(m.plateauSteps==[301,305])
                        reject {_=try m.delayPS(origin:geometry,epoch:epoch+4)}
                    }
                }
            }
        }
        print("PFI 1 relative time, plateau spans and duty passed")
    }
    private struct TransitionCheck:Encodable {
        let group,slot:Int
        let raw:PulsePilot.Reading
        let corrected:PulsePilot.Reading?
        let alignment:DSP.Alignment?
        let centers:[Double]?
    }
    static func pulseGroup(_ path:String) throws -> [(DSP.Origin,PulsePilot.Reading)] {
        let file=try PairedAnalogFile.open(URL(fileURLWithPath:path))
        guard file.header.source.pulseClock,file.header.source.provenance.simulated,
              let pass=try JointSeriesPass.metadata(file.header.source,file.checks).first?.number
        else {fatalError("Expected a generated PFI group")}
        let expected=[0,0,1332.0,1432.0,1600.0,1603.0,1607.0,1604.0][pass]
        var rows=[PulsePilot.Reference]()
        var fit:DSP.Alignment?
        try file.withVerifiedPages {read in
            for slot in 0..<4 {
                try autoreleasepool {
                    let origin=try DeskProbeChain.origin(file,slot)
                    var raw=Array(repeating:[Int16](),count:4)
                    for page in 1...FullAnalogFile.pages {
                        let body=try read(page,slot)
                        for (i,lane) in [0,1,6,7].enumerated() {
                            raw[i].append(contentsOf:body.columns[lane])
                        }
                    }
                    let x=raw.map(DSP.codes)
                    if pass==1 {
                        try PulsePilot.open(x)
                        reject {_=try PulsePilot.measure(x)}
                        return
                    }
                    let measured=try PulsePilot.measure(x)
                    let epoch=rows.first?.0.tickDelta ?? origin.tickDelta
                    let actual=try measured.delayPS(origin:origin,epoch:epoch)
                    precondition(abs(measured.frequencyHz-1000)<0.1 && abs(measured.dutyPercent-50)<0.3)
                    precondition(measured.plateauSteps.allSatisfy{(200...410).contains($0)})
                    print("PFI fixture",pass,slot+1,actual,measured.pairs.map(\.skewPS),measured.pairs.map(\.oddOverEven))
                    precondition(abs(actual-expected)<10 && measured.edges.count==5)
                    precondition(abs(measured.pairs[0].oddOverEven-302/300.0)<0.001)
                    precondition(abs(measured.pairs[1].oddOverEven-294/296.0)<0.001)
                    precondition(abs(measured.pairs[0].skewPS-16)<7 && abs(measured.pairs[1].skewPS+8)<7)
                    rows.append((origin,measured))
                    if slot==1 {fit=try PulsePilot.alignment(rows)}
                    var corrected:PulsePilot.Reading?
                    let means=fit==nil ? nil:zip(rows[0].1.centers,rows[1].1.centers).map {($0+$1)/2}
                    if slot>=2,let fit,let means {
                        let delay=try fit.delay(at:origin)
                        let filter=try DSP.Transform(pairs:fit.pairs,delayPS:delay)
                        let y=try filter.apply(x,range:filter.valid(x[0].count),centers:means)
                        let after=try PulsePilot.measure(y,raw:false)
                        corrected=after
                        print("corrected",after.relativePS,after.pairs.map(\.skewPS))
                        precondition(abs(after.relativePS)<10)
                        precondition(after.pairs.allSatisfy{abs($0.skewPS)<15 && abs($0.oddOverEven-1)<0.001})
                    }
                    if ProcessInfo.processInfo.environment["SCOPE_TEST_PULSE_DETAILS"]=="1" {
                        let detail=TransitionCheck(group:pass,slot:slot+1,raw:measured,corrected:corrected,
                                                   alignment:fit,centers:means)
                        let data=try JSONEncoder().encode(detail)
                        print("PFI-CHECK",String(decoding:data,as:UTF8.self))
                    }
                    if slot==0 && pass==2 {
                        reject {try PulsePilot.open(x)}
                        var bad=x
                        bad[1][1953] = -512
                        reject {_=try PulsePilot.measure(bad)}
                        bad=x
                        bad[3]=Array(repeating:0,count:x[3].count)
                        reject {_=try PulsePilot.measure(bad)}
                        bad=x
                        bad[2].replaceSubrange(1_101_001..<1_101_008,with:Array(repeating:310,count:7))
                        reject {_=try PulsePilot.measure(bad)}
                    }
                }
            }
        }
        if pass>1 {
            let measurement=try PulsePilot.observation(rows)
            precondition(abs(measurement.delayPS-expected)<5)
        }
        return rows
    }
    static func pulseReplays(_ paths:[String]) throws {
        precondition(paths.count==7)
        let groups=try paths.map(pulseGroup)
        let observations=try groups[1...3].map(PulsePilot.observation)
        let plan=try ClockDeskew.plan(observations)
        let fit=try PulsePilot.alignment(Array(groups[3].prefix(2)))
        precondition(plan.fs==0 && plan.fit?.sign==1 && abs(fit.delayPS-1600)<5)
        for (g,expected) in zip(groups.suffix(3),[3.0,7.0,4.0]) {
            let drift=try g.map {origin,edge in try edge.relativePS-fit.delay(at:origin)}
            precondition(drift.allSatisfy({abs($0)<=20}) && abs(drift.reduce(0,+)/4-expected)<5)
        }
        typealias E=DeskClockEvidence
        for (i,label) in E.pulses.enumerated() {
            precondition(E.accepts(label,stage:i+1,version:304))
            precondition(!E.accepts(label,stage:i+1,version:303))
            precondition(E.follows(label,prior:i==0 ? nil:E.pulses[i-1]))
            precondition(!E.follows(label,prior:E.wiring[i]))
            if i>0 {precondition(!E.follows(E.wiring[min(i,3)],prior:E.pulses[i-1]))}
        }
        precondition(E.follows("measure",prior:E.pulses[3]))
        reject {_=try observations[0].change(from:ClockDeskew.Measurement(epoch:observations[0].epoch,
            hz:100e6,delayPS:0,segmentsPS:[0,0,0,0]))}
        print("PFI 1 synthetic edge calibration, 120 transitions and blind holdouts passed")
    }
}
