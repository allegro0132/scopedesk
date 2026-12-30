import Foundation

extension ApertureTests {
    /// Reuse the verified .pxjoint readers. Keep each set of 32 disjoint
    /// short windows in its original physical segment; never shuffle a
    /// long-term drift into the four holdout groups.
    static func replayLiveClock(_ paths:[String])throws {
        typealias P=SharedClockPilot
        for path in paths {
            guard case .joint(let file,_) = try SD200Recording.open(URL(fileURLWithPath:path))
            else {throw P.Failure.shape}
            let chain=try DeskProbeChain(file)
            guard chain.note.command=="desk-p6139b-pair",chain.note.oscillator==nil else {throw P.Failure.shape}
            var records=[P.Reading](),denied=0
            let count=32*P.groups
            try file.withVerifiedPages {fetch in
                for slot in 0..<4 {
                    let o=try chain.origin(slot)
                    var lanes=[[Int16]](repeating:[],count:4)
                    for index in 1...((count-1)/FullAnalogFile.pageSize+1) {
                        let page=try fetch(index,slot)
                        guard page.first==lanes[0].count,page.columns.count==8 else {throw P.Failure.shape}
                        for (j,lane) in [0,1,6,7].enumerated() {lanes[j]+=page.columns[lane]}
                    }
                    for n in 0..<32 {
                        let window=n*P.groups..<(n+1)*P.groups
                        let values=lanes.map{DSP.codes(Array($0[window]))}
                        do {records.append(try P.read(values,origin:o,source:.external,pooled:true))}
                        catch {denied+=1}
                    }
                }
            }
            let fit=try? P.Evidence(records)
            let label=chain.note.declaredWiring
            let eligible=label=="same-a0-b1-10x" && denied==0 && fit != nil
            print("Live pilot replay",label,"rejected",denied,"of 128, same-point declaration and fit",eligible)
            if eligible,let fit {
                let row=fit.measurement
                print("carrier",row.hz,"delayPS",row.delayPS,"max scatter",row.maxScatterPS,
                      "group estimates",row.segmentsPS,"scatter of mean",fit.scatterOfMeanPS,"peak",fit.peakBlockErrorPS)
            }
        }
    }
    static func sharedPilot()throws {
        typealias P=SharedClockPilot
        var seed:UInt64=32640531
        func roundADC(_ lanes:[[Double]])->[[Double]] {
            lanes.map { x in x.map {sample in
                seed=seed &* 6364136223846793005 &+ 1442695040888963407
                let noise=1.8*(Double(seed>>48)/65536-0.5)
                return (sample+noise).rounded()
            }}
        }
        var worst=0.0,rounds=0
        for source:P.Source in [.clkOut,.external] {
            let hz=source.hz+(source == .clkOut ? 26:-5170)
            let amp=source == .clkOut ? 182.0:28.0
            let period=1e12/hz
            for start in [period/2-4,-4213.5,151.2] {
                for sign in [-1.0,1.0] {
                    var stages=[ClockDeskew.Measurement]()
                    var previous=start
                    for phase in 0...2 {
                        let plan=try ClockDeskew.plan(stages)
                        previous+=Double(plan.fs)*0.001*sign
                        var rows=[P.Reading]()
                        for j in 0..<4 {
                            let origin=DSP.Origin(senderGroup:[0,-1,4,7][j],receiverGroup:0,
                                tickDelta:-315131840+Int64([0,0,1,-1][j]))
                            let delay=previous+(try origin.geometricPS(reference:-315131840))
                            let initial=Double(j)+0.05*Double(phase)
                            let a=tone(hz:hz,skew:-9.4,ratio:1.015,shift:0,phase:initial,count:P.groups,amplitude:amp)
                            let b=tone(hz:hz,skew:7.1,ratio:0.977,shift:delay,phase:initial,count:P.groups,amplitude:amp*0.9)
                            let x=roundADC(a+b)
                            let row=try P.read(x,origin:origin,source:source)
                            rows.append(row)
                            if j==0 && phase==0 {
                                var clip=x;clip[0][P.groups/2] = -512
                                var muted=x;muted[1]=Array(repeating:0,count:P.groups)
                                var clocks=x;clocks[3]=Array(x[3].reversed())
                                var drift=x
                                for k in 2...3 {
                                    for i in 15000..<18000 {drift[k][i]=x[k][i+4]}
                                }
                                for bad in [clip,muted,clocks,drift] {reject {_=try P.read(bad,origin:origin,source:source)}}
                                reject {_=try P.read(x,origin:origin,source:source == .clkOut ? .external:.clkOut)}
                            }
                        }
                        let measure=try P.Evidence(rows).measurement
                        stages.append(measure)
                        let error=abs((measure.delayPS-previous).remainder(dividingBy:period))
                        worst=max(worst,error)
                        precondition(error<6,"Shared phase error \(error)")
                    }
                    let check=try ClockDeskew.plan(stages)
                    precondition(check.fit?.sign==Int(sign) && abs(stages[2].residualPS)<12)
                    rounds+=1
                }
            }
        }
        print("Live common pilot · \(rounds) loops, both signs, 10 and 100 MHz, worst phase error \(worst) ps")
    }
}
