import Foundation

@main enum ApertureTests {
    typealias DSP=InterleaveDSP
    static let n=131072
    static func reject(_ work:() throws -> Void) {
        do {try work(); fatalError("accepted invalid calibration")} catch {}
    }
    static func tone(hz:Double,skew:Double,ratio:Double,shift:Double,phase:Double,
                     count:Int=n,amplitude:Double=63)->[[Double]] {
        [false,true].map { odd in
            let sign=odd ? 1.0 : -1.0
            let gain=odd ? sqrt(ratio) : 1/sqrt(ratio)
            let dt=(odd ? 400.0 : 0)+sign*skew/2+shift
            let omega=hz*DSP.tau*1e-12
            return (0..<count).map { i in
                10+sign*0.4+gain*amplitude*cos(omega*(Double(i)*800+dt)+phase)
            }
        }
    }
    static func test(_ hz:Double) throws {
        var calibration=[(DSP.Origin,DSP.Reading)]()
        var maxError=0.0
        let principal=min(861.375,0.37e12/hz)
        for i in 0..<5 {
            let p=DSP.Origin(senderGroup:[-1,0,7,3,0][i],receiverGroup:0,tickDelta:-315131840+Int64([0,0,1,-1,0][i]))
            let t=principal+(try p.geometricPS(reference:-315131840))
            let phase=0.112+Double(i)*2.37
            let testPhase=i==4 ? -1.58:0
            let x=tone(hz:hz,skew:18.31,ratio:0.912,shift:0,phase:phase)
            let y=tone(hz:hz,skew:-35.77,ratio:1.06,shift:t,phase:phase+testPhase)
            let z=x+y
            let measurement=try DSP.measure(z,near:hz)
            guard abs(measurement.hz-hz)<75,measurement.minCoherence>0.9999 else {fatalError("carrier")}
            if i<2 {calibration.append((p,measurement));continue}
            let model=try DSP.Alignment.fit(calibration)
            let applied=try model.delay(at:p)
            precondition(abs(applied-t)<0.05)
            let filter=try DSP.Transform(pairs:model.pairs,delayPS:applied)
            let rows=filter.valid(n)
            let corrected=try filter.apply(z,range:rows,centers:[10,10])
            let result=try DSP.measure(corrected,near:hz,raw:false)
            precondition(abs(DSP.wrap(result.relativePhaseRad!-testPhase))<0.0001)
            for pair in result.pairs {
                precondition(abs(pair.skewPS)<0.05 && abs(pair.oddOverEven-1)<0.0003 && pair.imageDBc(hz) < -75)
            }
            let boundary=rows.lowerBound+rows.count/2
            let sub=try filter.apply(z,range:boundary..<rows.upperBound,centers:[10,10])
            for k in 0..<4 {
                let target=k<2 ? 0.0:testPhase
                for j in rows {
                    let ideal=10+63*cos(DSP.tau*hz*1e-12*Double(j*800+(k%2)*400)+phase+target)
                    maxError=max(maxError,abs(ideal-corrected[k][j-rows.lowerBound]))
                    if j>=boundary {precondition(abs(sub[k][j-boundary]-corrected[k][j-rows.lowerBound])<1e-10)}
                }
            }
            reject {_=try filter.apply(z,range:0..<n,centers:[10,10])}
        }
        print("Synthetic",hz,"Hz, maximum error in codes",maxError)
        precondition(maxError<0.01)
    }

    static func phaseStability() throws {
        let size=8*DSP.block,blocks=16,n=16*size,hz=100_000_000.0
        let origin=DSP.Origin(senderGroup:0,receiverGroup:0,tickDelta:12755)
        func trace(_ trend:Double,_ pulse:Double=0,weak:Bool=false,common:Bool=false) throws -> DSP.Reading {
            var x=tone(hz:hz,skew:42,ratio:0.9,shift:0,phase:0,count:n)
            x+=tone(hz:hz,skew:-42,ratio:1.1,shift:5000,phase:0,count:n)
            for j in (common ? 0:2)..<4 {
                let sign=j%2==0 ? -1.0:1.0
                let skew=j>=2 ? -42.0:42.0
                let gain=pow(j>=2 ? 1.1:0.9,0.5*sign)
                let base=(j>=2 ? 5000.0:0.0)+(j%2==1 ? 400.0:0)+0.5*sign*skew
                for i in 0..<n {
                    let k=i/size
                    let ramp=(Double(i)+0.5-Double(n)/2)/Double(n-size)
                    let dt=base+trend*ramp+(k==7 ? pulse:0)
                    let q=(weak && k==9) ? 0.05:gain*63
                    x[j][i]=10+sign*0.4+q*cos((800*Double(i)+dt)*hz*DSP.tau*1e-12)
                }
            }
            return try DSP.measure(x,near:hz)
        }
        for target in [-25.0,0.0,25.0,42.0,-42.0] {
            let r=try trace(target)
            let t=r.phaseTrace!
            precondition(t.firstGroup==0 && t.groupsPerWindow==size && t.deviationPS.count==blocks)
            precondition(abs(t.fitChangePS-target)<0.005 && abs(t.peakPS-abs(target)/2)<0.005)
            precondition(abs(t.rmsPS-abs(target)*sqrt(17/180.0))<0.005)
            precondition(ClockDeskew.steady(t)==(abs(target)<=25))
            let rows=Array(repeating:(origin,r),count:4)
            if abs(target)<=25 {_=try ClockDeskew.Measurement(rows)}
            else {reject {_=try ClockDeskew.Measurement(rows)}}
        }
        let middle=try trace(0,155)
        precondition(abs(middle.phaseDriftRad!)<1e-6 && middle.minCoherence>0.999)
        precondition(middle.phaseTrace!.peakPS>140 && !ClockDeskew.steady(middle.phaseTrace))
        reject {_=try ClockDeskew.Measurement(Array(repeating:(origin,middle),count:4))}
        let loss=try trace(0,weak:true)
        precondition(loss.phaseTrace==nil && !ClockDeskew.steady(loss.phaseTrace))
        let common=try trace(-45,150,common:true)
        precondition(ClockDeskew.steady(common.phaseTrace) && common.phaseTrace!.peakPS<0.001)
        let single=try DSP.measure(tone(hz:hz,skew:0,ratio:1,shift:0,phase:0,count:n),near:hz)
        precondition(single.phaseTrace==nil)
        print("Phase stability · signed ramps across ±π, hidden middle step, dropout, common-mode and single input passed")
    }

    static func spectra() throws {
        let n=32*32768+127,hz=99_996_705.0
        func signal(_ ratio:Double,_ angle:Double) -> [[Double]] {
            var a=tone(hz:hz,skew:0,ratio:ratio,shift:0,phase:angle,count:n)
            let b=tone(hz:3*hz,skew:0,ratio:ratio,shift:0,phase:3*angle,count:n,amplitude:8)
            for lane in 0..<2 {for j in 0..<n {a[lane][j]+=b[lane][j]}}
            return a
        }
        let a=signal(0.98,0),b=signal(1.05,0.43)
        let spectra=try DSP.Spectrum.measure(a+b,frequencies:[hz,3*hz])
        for (k,row) in spectra.enumerated() {
            precondition(row.blocks==32 && row.coherence!>0.999999)
            precondition(abs(row.phaseDeg!-(k==0 ? 1:3)*0.43*180 / .pi)<1e-6)
            for (i,r) in [0.98,1.05].enumerated() {
                let expected=20*log10(abs((r-1)/(r+1)))
                precondition(abs(row.imageDBc[i]-expected)<1e-4)
                precondition(abs(row.peakCode[i]-(k==0 ? 63:8)*(1+r)/(2*sqrt(r)))<0.001)
            }
        }
        let single=try DSP.Spectrum.measure(b,frequencies:[hz])[0]
        precondition(single.phaseDeg==nil && single.coherence==nil && single.peakCode==[spectra[0].peakCode[1]])
        reject {_=try DSP.Spectrum.measure(a,frequencies:[200e6])}
        reject {_=try DSP.Spectrum.measure([a[0],b[1],a[1]],frequencies:[hz])}
        reject {_=try DSP.Spectrum.measure(a,frequencies:[Double.nan])}
        reject {_=try DSP.Spectrum.measure([[1],[2]],frequencies:[hz])}
        print("Woven 65536-point FFT · levels, coherent mirror, signed A/B phase and third harmonic verified")
    }

    static func slicing() throws {
        let n=251249
        let z=tone(hz:102e6,skew:2,ratio:1.1,shift:0,phase:1,count:n) +
              tone(hz:102e6,skew:-5,ratio:0.95,shift:18,phase:0,count:n)
        let step=FullAnalogFile.pageSize
        for delay in [-499999.0,-987.5,0,100,123456.78,499999] {
            let filter=try DSP.Transform(pairs:[.identity,.identity],delayPS:delay)
            let full=filter.valid(n)
            let y=try filter.apply(z,range:full,centers:[0,0])
            var output=0
            for start in stride(from:0,to:n,by:step) {
                let range=full.clamped(to:start..<(start+step))
                let needed=try filter.inputRange(for:range,count:n)
                precondition(needed.count<=range.count+2*DSP.radius+625)
                let offset=range.lowerBound-needed.lowerBound
                let preview=try filter.apply(z.map{Array($0[needed])},range:offset..<(offset+range.count),centers:[0,0])
                for k in 0..<4 {
                    for j in 0..<range.count {precondition(abs(preview[k][j]-y[k][j+output])<1e-10)}
                }
                output+=range.count
            }
            precondition(output==full.count)
            reject {_=try filter.inputRange(for:0..<n,count:n)}
            reject {_=try filter.inputRange(for:1..<1,count:n)}
        }
        print("FIR page support · 6 delays across both signs, seams and clipped first/last pages")
    }

    // Compare stitched previews to a separate whole-record export. This
    // checks absolute positions, nominal time, channel order and every code.
    static func pages(_ args:[String]) throws {
        precondition(args.count==2 || args.count==3)
        let file=try SD200Recording.open(URL(fileURLWithPath:args[0]))
        let folder=URL(fileURLWithPath:args[1],isDirectory:true)
        let reference=try args.count==3 ? SD200Recording.open(URL(fileURLWithPath:args[2])):nil
        let info=try JSONSerialization.jsonObject(with:Data(contentsOf:folder.appendingPathComponent("index.json"))) as! [String:Any]
        let expected=info["report"] as! [String:Any]
        let report=try DeskAperture.analyze(file,pilot:reference,useThird:expected["thirdHarmonic"] != nil,
                                             useFifth:info["format"] as? String=="SD200-FIR-3")
        precondition(expected["fileSHA256"] as? String==report.fileSHA256 &&
                     expected["referenceSHA256"] as? String==report.referenceSHA256)
        let channels=report.inputs.count
        var worst=0.0,points=0,elapsed:UInt64=0
        for (slot,r) in report.segments.enumerated() {
            let array=folder.appendingPathComponent("segment-\(slot+1).npy")
            let bytes=try Data(contentsOf:array)
            precondition(bytes.count==128+8*channels*r.groups)
            var seen=0
            for p in 1...file.pages {
                let begin=DispatchTime.now().uptimeNanoseconds
                let page=try DeskAperture.frame(file,report,slot:slot,page:p)
                elapsed+=DispatchTime.now().uptimeNanoseconds-begin
                precondition(page.first==2*r.firstGroup+seen && page.channels==report.inputs)
                precondition(page.startS==DeskAperture.timeOffset(file,slot:slot,group:page.first/2) &&
                             page.intervalS==4e-10 && page.count<=2*FullAnalogFile.pageSize)
                bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                    for (ch,name) in page.channels.enumerated() {
                        for (i,v) in page.values[name]!.enumerated() {
                            let base=128+4*((seen+i)*channels+ch)
                            let f=raw.loadUnaligned(fromByteOffset:base,as:Float.self)
                            precondition(v.isFinite && f.isFinite)
                            worst=max(worst,abs(v-Double(f)))
                            points+=1
                        }
                    }
                }
                seen+=page.count
            }
            precondition(seen==2*r.groups)
        }
        precondition(worst<0.0000611)
        print("Preview ·",file.pages*file.sections.count,"pages ·",points,"codes · max error",worst,
              "· mean ms",Double(elapsed)/Double(file.pages*file.sections.count)/1e6)
    }

    static func negatives() throws {
        let signal=tone(hz:1e8,skew:8,ratio:1.02,shift:0,phase:0.24)
        var rail=signal
        rail[0][n-1]=511
        reject {_=try DSP.measure(rail,near:1e8)}
        reject {_=try DSP.measure(signal,near:.nan)}
        reject {_=try DSP.measure(signal,near:1e7)}
        reject {_=try DSP.measure(signal+signal.dropLast(),near:1e8)}
        reject {_=try DSP.measure(tone(hz:1e8,skew:110,ratio:1,shift:0,phase:0),near:1e8)}
        reject {_=try DSP.measure(tone(hz:1e8,skew:0,ratio:1.6,shift:0,phase:0),near:1e8)}
        reject {_=try DSP.measure(tone(hz:1e8,skew:0,ratio:1,shift:0,phase:0,amplitude:0.1),near:1e8)}
        reject {_=try DSP.measure(signal+tone(hz:1.00001e8,skew:5,ratio:1,shift:0,phase:0),near:1e8)}
        reject {_=try DSP.Transform(pairs:[.identity,.identity],delayPS:.infinity)}
        reject {_=try DSP.Origin(senderGroup:0,receiverGroup:0,tickDelta:Int64.min).geometricPS(reference:Int64.max)}
        reject {_=try DSP.Origin(senderGroup:0,receiverGroup:0,tickDelta:2).geometricPS(reference:0)}
        reject {_=try DSP.Alignment.fit([])}
        print("Rejection checks passed")
    }

    static func clocks() throws {
        typealias M=ClockDeskew.Measurement
        func read(_ delay:Double,_ epoch:Int64=323) throws -> M {
            try M(epoch:epoch,hz:1e8,delayPS:delay,segmentsPS:[delay+3,delay-2,delay,delay-1])
        }
        for sign in [-1,1] {
            for base in stride(from:-4900.5,through:4999.0,by:123.456) {
                let a=try read(base),moved=base+Double(sign)*100
                let b=try read(moved.remainder(dividingBy:10000),324)
                let plan=try ClockDeskew.plan([a,b])
                precondition(plan.fit?.sign==sign && abs(plan.fs)<=200000)
                let c=try read((moved+Double(plan.fs*sign)*0.001).remainder(dividingBy:10000))
                let done=try ClockDeskew.plan([a,b,c])
                precondition(done.fs==0 && abs(c.residualPS)<0.001)
            }
        }
        for bad in [33.0,88.0,511.0,1950.0] {
            reject {_=try ClockDeskew.plan([read(33),read(bad)])}
        }
        reject {_=try ClockDeskew.plan([read(100),read(200,327)])}
        reject {_=try ClockDeskew.plan([read(100),read(200),read(50)])}
        reject {_=try M(epoch:1,hz:97e6,delayPS:0,segmentsPS:[0,0,0,0])}
        reject {_=try M(epoch:1,hz:1e8,delayPS:0,segmentsPS:[-13,0,0,13])}
        print("Clock response, signed closure, branch wrapping, jitter and stale epochs passed")
    }

    static func fifthHarmonic() throws {
        var total=0,limited=0
        for hz in [51_456_789.0,75_432_100,99_996_500] {
            func generate(_ phase:Double,_ shift:Double,edge:Double = -25.0,peak:Double=5) -> [[Double]] {
                let a=tone(hz:hz,skew:1,ratio:0.996,shift:shift,phase:phase)
                let b=tone(hz:3*hz,skew:-0.3,ratio:0.999,shift:shift,phase:phase*3+0.23,amplitude:8)
                let c=tone(hz:5*hz,skew:edge,ratio:1.016,shift:shift,phase:phase*5-0.31,amplitude:peak)
                return a.indices.map {k in zip(zip(a[k],b[k]).map(+),c[k]).map(+)}
            }
            for delay in [0.0,1354.61,-12271.7] {
                let sample=generate(1.0,0)+(delay==0 ? []:generate(1.0,delay))
                let pilot=try DSP.measure(sample,near:hz)
                let third=try DSP.ThirdHarmonic.measure(sample,base:pilot)
                let fifth=try DSP.FifthHarmonic.measure(sample,base:pilot)
                let band=try DSP.ThirdHarmonic(baseHz:pilot.hz,training:[third],primary:pilot.pairs,fifthTraining:[fifth])
                let two=try DSP.ThirdHarmonic(baseHz:pilot.hz,training:[third],primary:pilot.pairs)
                let all=try DSP.Transform(pairs:pilot.pairs,delayPS:delay,third:band)
                let low=try DSP.Transform(pairs:pilot.pairs,delayPS:delay,third:two)
                let base=try DSP.Transform(pairs:pilot.pairs,delayPS:delay)
                for i in all.filters.indices {
                    let taps=all.filters[i].taps
                    let share=all.filters[i].fifthShare!
                    precondition(share>=0.75 && share<=1 && all.filters[i].start==base.filters[i].start)
                    if share<1 {limited+=1}
                    precondition(zip(taps,base.filters[i].taps).map(-).map(abs).reduce(0,+)<=0.05)
                    let delta=zip(taps,low.filters[i].taps).map(-)
                    for frequency in [0.0,band.fundamentalHz,band.frequencyHz] {
                        let w=frequency*DSP.tau/DSP.groupHz
                        let z=delta.enumerated().reduce(DSP.IQ.zero) {v,p in
                            let a=w*Double(p.offset)
                            return v+DSP.IQ(i:p.element*cos(a),q:p.element*sin(a))
                        }
                        precondition(z.power<1e-24)
                    }
                }
                let hold=generate(0.33,0)+(delay==0 ? []:generate(0.33,delay))
                let y=try all.apply(hold,range:all.valid(n),centers:pilot.commonCode)
                let final=try DSP.measure(y,near:5*hz,raw:false)
                let before=fifth.pairs.map{$0.imageDBc(fifth.hz)}
                let after=final.pairs.map{$0.imageDBc(final.hz)}
                precondition(zip(before,after).allSatisfy{DeskAperture.HarmonicResult.fifthPass($0,$1)})
                precondition(abs(final.relativePhaseRad ?? 0)<0.01)
                total+=1
            }
            let base=try DSP.measure(generate(0.2,0),near:hz)
            reject{_=try DSP.FifthHarmonic.measure(generate(0.2,0,peak:0.45),base:base)}
            reject{_=try DSP.FifthHarmonic.measure(generate(0.2,0,edge:55),base:base)}
            reject{_=try DSP.FifthHarmonic(baseHz:hz,training:[base],primary:base.pairs)}
            reject{_=try DSP.FifthHarmonic(baseHz:150e6,training:[],primary:base.pairs)}
        }
        precondition(limited>0)
        print("Fifth harmonic ·",total,"delay and frequency cases,",limited,"bounded updates, 12 refusals")
    }

    static func thirdHarmonic() throws {
        for freq in [51_002_347.0,99_996_650.0,165_712_345.0] {
            func generate(_ phase:Double,_ shift:Double,_ bad:Bool=false)->[[Double]] {
                let x=tone(hz:freq,skew:2.1,ratio:0.992,shift:shift,phase:phase)
                let y=tone(hz:3*freq,skew:bad ? 22.0:-0.75,ratio:1.001,shift:shift,phase:phase*3+0.27,amplitude:8.0)
                return zip(x,y).map {a,b in zip(a,b).map(+)}
            }
            let pilot=generate(1.259,0)
            let measured=try DSP.measure(pilot,near:freq)
            let third=try DSP.ThirdHarmonic.measure(pilot,base:measured)
            let band=try DSP.ThirdHarmonic(baseHz:measured.hz,training:[third],primary:measured.pairs)
            let f=try DSP.Transform(pairs:measured.pairs,delayPS:0,third:band)
            let ordinary=try DSP.Transform(pairs:measured.pairs,delayPS:0)
            let range=f.valid(n)
            for (left,right) in zip(f.filters,ordinary.filters) {
                precondition(left.start==right.start)
                let dt=zip(left.taps,right.taps).map(-)
                for hz in [0,band.fundamentalHz] {
                    let a=hz*DSP.tau/DSP.groupHz
                    let delta=dt.enumerated().reduce(DSP.IQ.zero) {sum,pair in
                        let u=a*Double(pair.offset)
                        return sum+DSP.IQ(i:pair.element*cos(u),q:pair.element*sin(u))
                    }
                    precondition(delta.power<1e-24)
                }
                precondition(dt.map(abs).reduce(0,+)<0.05)
            }
            let hold=generate(0.172,0)
            let corrected=try f.apply(hold,range:range,centers:measured.commonCode)
            let primary=try DSP.measure(corrected,near:freq,raw:false)
            let h3=try DSP.measure(corrected,near:freq*3,raw:false)
            precondition(primary.pairs[0].imageDBc(freq) < -78)
            precondition(h3.pairs[0].imageDBc(freq*3) < -78)
            // A noninteger cross-card shift must still advance both
            // frequency components by the same physical time.
            for shift in [-12271.7,1354.9] {
                let both=pilot+generate(1.259,shift)
                let reading=try DSP.measure(both,near:freq)
                let secondary=try DSP.ThirdHarmonic.measure(both,base:reading)
                let two=try DSP.ThirdHarmonic(baseHz:reading.hz,training:[secondary],primary:reading.pairs)
                let align=try DSP.Transform(pairs:reading.pairs,delayPS:shift,third:two)
                let results=try align.apply(hold+generate(0.172,shift),range:align.valid(n),centers:reading.commonCode)
                for hz in [freq,freq*3] {
                    let r=try DSP.measure(results,near:hz,raw:false)
                    precondition(r.pairs.allSatisfy({$0.imageDBc(hz) < -78}) && abs(r.relativePhaseRad!)<0.0004)
                }
            }
            let bad=generate(0.172,0,true)
            reject {_=try DSP.ThirdHarmonic.measure(bad,base:measured)}
            let single=tone(hz:freq,skew:0,ratio:1,shift:0,phase:0)
            reject {_=try DSP.ThirdHarmonic.measure(single,base:measured)}
            reject {_=try DSP.ThirdHarmonic(baseHz:3e6,training:[third],primary:measured.pairs)}
            reject {_=try DSP.ThirdHarmonic(baseHz:freq,training:[],primary:measured.pairs)}
            reject {_=try DSP.Transform(pairs:measured.pairs+measured.pairs,delayPS:0,third:band)}
        }
        print("Two-frequency response · DC and fundamental invariance, 3 bands, 6 paired shifts, weak and mismatched pilots rejected")
    }

    /// Close the control loop through quantized, interleaved samples.
    /// Exercise the actual calibration code rounding and both response
    /// polarities, including a DAC wrap and a pilot-cycle crossing.
    static func sampledClock() throws {
        typealias M=ClockDeskew.Measurement
        var data=Data(repeating:0,count:CalibrationReport.bytes)
        for (offset,value) in [(8120,UInt32(0x56534c0c)),(8124,UInt32(21152))] {
            for k in 0..<4 {data[offset+k]=UInt8(truncatingIfNeeded:value>>(8*k))}
        }
        let scale=TomicClockPhase(numeric:data)!
        let initial=try OscillatorReceipt.target(scale,current:0,fs:0)
        precondition(initial==21152 && scale.stepAS==17217)
        var seed:UInt64=0xc09de691ea24d452
        func white()->Double {
            seed=seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed>>48)/65536-0.5
        }
        let nominal=ClockDeskew.nominalHz
        let n=32*(DSP.Spectrum.size/2)+256 // 32 complete FFT blocks after FIR trimming
        var worst=0.0,peak=0.0,worstCorrected=0.0,wraps=0
        let delays=[-4981.25,-178.93,0.0,121.4,1354.7,4963.9]
        for sign in [-1,1] {
            for base in delays {
                var observations=[M]()
                var code=initial
                for step in 0..<3 {
                    let request=try ClockDeskew.plan(observations)
                    let next=try OscillatorReceipt.target(scale,current:code,fs:request.fs)
                    if next>code && request.fs<0 {wraps+=1}
                    code=next
                    let epoch=Int64(-157831+step%2)
                    let shift=Double((code-initial)*scale.stepAS*sign)*1e-6
                    var rows=[(DSP.Origin,DSP.Reading)]()
                    for k in 0..<4 {
                        let o=DSP.Origin(senderGroup:[-1,0,4,7][k],receiverGroup:0,
                                         tickDelta:epoch+(k==2 ? (step==1 ? -1:1):0))
                        let dt=base+shift+(try o.geometricPS(reference:epoch))+white()*2
                        let hz=99_996_550.0+Double(k*23+step*42)
                        let phase=2.61*Double(k+3*step)
                        var samples=[[Double]]()
                        for j in 0..<4 {
                            let odd=j%2==1,receiver=j>=2
                            let offset=(receiver ? dt:0)+(odd ? 400:0)
                            let skew=(receiver ? -6.2:3.7)*(odd ? 0.5 : -0.5)
                            let ratio=receiver ? 1.013:0.988
                            let gain=odd ? sqrt(ratio):1/sqrt(ratio)
                            let amp=(receiver ? 42.0:53.0)*gain
                            let zero=Double([1.24,0.38,-4.2,-3.86][j])
                            let omega=hz*DSP.tau*1e-12
                            var values=[Double]()
                            values.reserveCapacity(n)
                            for i in 0..<n {
                                let angle=phase+omega*(Double(i)*800+offset+skew)
                                let v=zero+amp*(cos(angle)+0.127*cos(3*angle+0.72))
                                values.append((v+white()+white()+white()).rounded())
                            }
                            samples.append(values)
                        }
                        let reading=try DSP.measure(samples,near:nominal)
                        let cross=try DSP.Spectrum.measure(samples,frequencies:[reading.hz])[0]
                        let error=abs(DSP.wrap(cross.phaseDeg! * .pi/180-reading.relativePhaseRad!))
                        let ps=error*1e12/(DSP.tau*reading.hz)
                        peak=max(peak,ps)
                        precondition(cross.coherence!>0.98 && ps<10)
                        rows.append((o,reading))
                        if step==2 && k>=2 {
                            let fit=try DSP.Alignment.fit(Array(rows.prefix(2)))
                            let fir=try DSP.Transform(pairs:fit.pairs,delayPS:fit.delay(at:o))
                            let fixed=try fir.apply(samples,range:fir.valid(n),centers:[0,0])
                            let after=try DSP.Spectrum.measure(fixed,frequencies:[fit.calibrationHz])[0]
                            worstCorrected=max(worstCorrected,abs(after.phaseDeg!)*1e12/(360*fit.calibrationHz))
                            precondition(after.imageDBc.allSatisfy{$0 < -57})
                        }
                    }
                    observations.append(try M(rows))
                }
                let final=try ClockDeskew.plan(observations)
                precondition(final.fit?.sign==sign && final.fs==0)
                worst=max(worst,abs(observations[2].residualPS))
                reject {_=try ClockDeskew.plan([observations[0],observations[0]])}
            }
        }
        precondition(worst<4 && worstCorrected<5 && wraps>0)
        print("Sampled clock model · 144 10-bit records, DAC wraps",wraps,
              "worst residual ps",worst,"FFT agreement ps",peak,"after digital alignment ps",worstCorrected)
    }

    static func reversal() throws {
        typealias R=InterleaveDSP.Reversal
        let hz=100e6,hold=[-0.08,0.03]
        let f=try R.Direction("f",[-174.3,-174.1,-174.1,-174.3])
        let r=try R.Direction("r",[-173.5,-173.9,-173.9,-173.9])
        let result=try R(forward:f,reverse:r,reference:"s",holdout:hold,hz:hz)
        precondition(abs(result.commonDeg-6)<1e-5 && abs(result.commonPS-166.66667)<0.001)
        precondition(abs(result.conditionalForwardDeg-179.8)<1e-5 && result.outsideObservedSpread && !result.applied)
        for d in [-180.0,-179.99,-164,-0.2,0,47,125,179.96,180] {
            for b in [-13.0,-2.5,0,2,18.5] {
                func circular(_ center:Double) -> [Double] {
                    [-0.23,0.23,0.03,-0.03].map {($0+center).remainder(dividingBy:360)}
                }
                let a=try R.Direction("a",circular(d+b)),c=try R.Direction("c",circular(b-d))
                let check=try R(forward:a,reverse:c,reference:"s",holdout:hold,hz:hz)
                precondition(abs(check.commonDeg-b)<1e-9 && abs(check.forward.spreadDeg-0.23)<1e-9)
                precondition(abs((check.conditionalForwardDeg-d).remainder(dividingBy:360))<1e-9)
                precondition(check.outsideObservedSpread==(b != 0))
            }
        }
        for bad:[Double] in [[],[0,0,0],[0,0,0,0,0],[0,0,0,.nan],[0,0,0,181],[1,-1,-160,160],[0,3,0,0]] {
            reject {_=try R.Direction("x",bad)}
        }
        let half=try R.Direction("half",[90,90,90,90])
        reject {_=try R(forward:half,reverse:R.Direction("edge",[89.9,89.9,89.9,89.9]),reference:"s",holdout:hold,hz:hz)}
        reject {_=try R(forward:f,reverse:f,reference:"s",holdout:hold,hz:hz)}
        reject {_=try R(forward:f,reverse:r,reference:"f",holdout:hold,hz:hz)}
        reject {_=try R(forward:f,reverse:r,reference:"s",holdout:[0],hz:hz)}
        reject {_=try R(forward:f,reverse:r,reference:"s",holdout:hold,hz:0)}
        typealias E=DeskClockEvidence
        for n in 0...8 {
            for v in [295,298,299] {
                precondition(E.accepts(E.split,stage:n,version:v)==(v>=299 && (5...6).contains(n)))
                precondition(E.accepts(E.swap,stage:n,version:v)==(v>=299 && (6...7).contains(n)))
                precondition(E.accepts(E.again,stage:n,version:v)==(v>=299 && (5...7).contains(n)))
                precondition(E.accepts("measure",stage:n,version:v)==((5...7).contains(n)))
                precondition(!E.accepts("other",stage:n,version:v))
            }
        }
        precondition(E.follows(E.swap,prior:E.split) && !E.follows(E.swap,prior:"measure") && !E.follows(E.swap,prior:nil))
        print("Probe reversal · 45 circular pairs, 12 faults and versioned wiring declarations")
    }

    static func verticalUnits() throws {
        typealias Axis=ScopeFrame.FIRDisplay
        typealias Scale=DeskAperture.Level
        let quiet=[[117.0,115.0,3.0,1.0],[118,116,4,2],[117,115,3,1],[116.5,114.5,2,0]]
        let pair=DSP.Pair(oddMinusEvenCode:-2,oddOverEven:1.0404,skewPS:3)
        let result=Scale.baseline(quiet,channel:0,pair:pair,center:116)!
        precondition(abs(result[0]-116)<1e-10)
        precondition(abs(result[1]-116-(1.02+1/1.02)/2)<1e-10)
        var bad=quiet
        bad[0][0]=530
        precondition(Scale.baseline(bad,channel:0,pair:pair,center:116)==nil)
        precondition(Scale.baseline(Array(quiet.dropFirst()),channel:1,pair:pair,center:116)==nil)
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        let csv=folder.appendingPathComponent("input.csv")
        var tested=0
        for mode in Axis.allCases {
            for band in ScopeFrame.FIRBand.allCases {
                for simulated in [false,true] {
                    let inputs=mode.fromOpen ? ["A0","B1"]:["B0"]
                    guard mode.accepts(inputs,simulated:simulated) else {continue}
                    var info=["timingMode":"nominal","simulated":String(simulated)]
                    mode.describe(&info,band:band)
                    let samples=Dictionary(uniqueKeysWithValues:inputs.map{($0,[17.27,-1,0.0,mode == .codes ? 1.13:6361.5])})
                    let f=try ScopeFrame(channels:inputs,values:samples,unit:mode.unit,
                                         startS:-4e-10,intervalS:4e-10,source:"FIR",
                                         metadata:.init(format:"SD200-FIR",origin:"simulation",record:1,records:1,totalSamples:4,details:info))
                    let bytes=f.csv()
                    try bytes.write(to:csv)
                    let h=try ScopeFrame.csvHeader(csv)
                    precondition(h.hasPrefix("nominal_time_s,") && h.hasSuffix(mode.suffix(band:band,simulated:simulated)))
                    let other=try ScopeFrame.exportedCSV(csv,header:h,first:0,limit:4,raw:false)
                    precondition(other.csv()==bytes && other.unit==mode.unit && other.values==f.values &&
                                 other.metadata.details["softwareCorrection"]==info["softwareCorrection"])
                    reject {_=try ScopeFrame.exportedCSV(csv,header:h,first:0,limit:4,raw:true)}
                    tested+=1
                }
            }
        }
        for h in ["nominal_time_s,A1_fir-delta-mv-est-10x","nominal_time_s,B1_fir-delta-mv-est-sim",
                  "nominal_time_s,A0_fir-mv-est,B1_fir-mv-est","time_s,A0_fir3-code","nominal_time_s,A0_fir-code-10x"] {
            var data=h+"\n"
            for i in 0...2 {data+=String(4e-10*Double(i))+String(repeating:",2",count:h.split(separator:",").count-1)+"\n"}
            try Data(data.utf8).write(to:csv)
            reject {_=try ScopeFrame.exportedCSV(csv,header:h,first:0,limit:3,raw:false)}
        }
        print("Corrected CSV ·",tested,"unit and harmonic combinations, five wrong labels, raw mode and changing baseline rejected")
    }

    static func displayData(_ args:[String]) throws {
        typealias Axis=ScopeFrame.FIRDisplay
        let base=URL(fileURLWithPath:args[0])
        let pilot=args.count>2 ? try SD200Recording.open(URL(fileURLWithPath:args[2])):nil
        let target=try SD200Recording.open(URL(fileURLWithPath:args[1]))
        let report=try DeskAperture.analyze(target,pilot:pilot,useThird:pilot != nil)
        let paired=report.inputs.count==2
        guard let levels=report.levels,report.displays==(paired ? [.codes,.relative,.tip10]:[.codes,.input]) else {
            throw DeskAperture.invalid
        }
        _=try DeskAperture.export(target,report,to:base.appendingPathComponent("arrays.pxphase"))
        var original=[String:[Double]]()
        for d in report.displays {
            let f=try DeskAperture.frame(target,report,slot:1,page:target.focus,display:d)
            if d == .codes {original=f.values}
            let file=base.appendingPathComponent(d.rawValue+".csv")
            let bytes=f.csv()
            try bytes.write(to:file,options:.withoutOverwriting)
            let h=try ScopeFrame.csvHeader(file)
            let v=try ScopeFrame.exportedCSV(file,header:h,first:0,limit:f.count,raw:false)
            precondition(v.csv()==bytes && v.values==f.values && v.unit==d.unit && v.intervalS==4e-10)
            for row in levels {
                let before=original[row.input]!,after=f.values[row.input]!
                for i in before.indices {
                    let y:Double
                    switch d {
                    case .codes:y=before[i]
                    case .input:y=before[i]*row.mvPerCode+row.tableZeroMV
                    case .relative,.tip10:y=(before[i]-row.openMeanCode!)*row.mvPerCode*Double(d.factor)
                    }
                    precondition(abs(y-after[i])<1e-9)
                }
                print(row.input,d.rawValue,"zero",row.openMeanCode ?? 0,"gain",row.mvPerCode,
                      "mean",after.reduce(0,+)/Double(after.count),"samples",after.count)
            }
        }
        for wrong in Axis.allCases where !report.displays.contains(wrong) {
            reject {_=try DeskAperture.frame(target,report,slot:1,page:target.focus,display:wrong)}
        }
    }

    static func main() throws {
        try pulseMetrics()
        if CommandLine.arguments.dropFirst().first=="--pulse-fixture" {
            try pulseReplays(Array(CommandLine.arguments.dropFirst(2)));return
        }
        if CommandLine.arguments.count>1 {
            if CommandLine.arguments[1]=="--live-clock" {
                try replayLiveClock(Array(CommandLine.arguments.dropFirst(2)))
                return
            }
            if CommandLine.arguments[1]=="--cycles" {
                try clockAverage(Array(CommandLine.arguments.dropFirst(2)))
                return
            }
            if CommandLine.arguments[1]=="--archive" {
                try archivePages(Array(CommandLine.arguments.dropFirst(2)))
                return
            }
            if CommandLine.arguments[1]=="--display" {
                try displayData(Array(CommandLine.arguments.dropFirst(2)))
                return
            }
            if CommandLine.arguments[1]=="--weak-third" {
                let r=try SD200Recording.open(URL(fileURLWithPath:CommandLine.arguments[2]))
                _=try DeskAperture.analyze(r)
                reject {_=try DeskAperture.analyze(r,useThird:true)}
                reject {_=try DeskAperture.analyze(r,useThird:true,useFifth:true)}
                print("Accepted the fundamental only. Rejected the weak third harmonic.")
                return
            }
            if CommandLine.arguments[1]=="--origins" {
                for name in CommandLine.arguments.dropFirst(2) {
                    let r=try SD200Recording.open(URL(fileURLWithPath:name))
                    guard let selected=r.sections.last else {fatalError("no trigger")}
                    let source=try r.selecting(selected)
                    var times=[Double]()
                    for slot in r.sections.indices {
                        guard let t=DeskAperture.fineTime(source,slot:slot),t>=0,t<1 else {fatalError("TDC")}
                        let group=source.pretriggerGroups
                        let first=DeskAperture.timeOffset(source,slot:slot,group:0)
                        precondition(abs(first+Double(group)*8e-10+t*8e-10)<1e-18)
                        precondition(DeskAperture.timeOffset(source,slot:slot,group:group) == -t*8e-10)
                        times.append(t)
                    }
                    if r.provenance?.simulated==true && r.sections.count==1 {
                        precondition(!DeskAperture.accepts(r))
                    }
                    print(r.pretriggerGroups,times)
                }
                return
            }
            if CommandLine.arguments[1]=="--pages" {
                try pages(Array(CommandLine.arguments.dropFirst(2)));return
            }
            if CommandLine.arguments[1]=="--transfer" {
                let args=Array(CommandLine.arguments.dropFirst(2))
                try FileHandle.standardOutput.write(contentsOf:DeskAperture.cli(Array(args.dropFirst()),pilot:URL(fileURLWithPath:args[0])))
                return
            }
            if CommandLine.arguments[1]=="--use" {
                let args=Array(CommandLine.arguments.dropFirst(2))
                let reference=try SD200Recording.open(URL(fileURLWithPath:args[0]))
                let target=try SD200Recording.open(URL(fileURLWithPath:args[1]))
                let invalid=try SD200Recording.open(URL(fileURLWithPath:args[2]))
                reject {_=try DeskAperture.analyze(invalid,pilot:reference)}
                let model=try DeskAperture.analyze(reference)
                let report=try DeskAperture.analyze(target,pilot:reference)
                precondition(report.referenceSHA256==model.fileSHA256 && report.fileSHA256 != model.fileSHA256 &&
                             model.centers==report.centers && report.corrections==model.corrections &&
                             report.segments.count==target.sections.count && !report.simulated)
                let page=try DeskAperture.frame(target,report,slot:0,page:target.focus)
                precondition(page.count>0 && page.metadata.details["referenceSHA256"]==model.fileSHA256)
                reject {_=try DeskAperture.frame(reference,report,slot:0,page:target.focus)}
                if args.count==4 {
                    let folder=URL(fileURLWithPath:args[3])
                    let manifest=try DeskAperture.export(target,report,to:folder)
                    precondition(manifest.arrays.count==target.sections.count)
                }
                print("Transferred reference",report.referenceHz,report.segments.map{$0.before == nil},
                      "image",report.segments.map(\.imageAfterDBc),"rails",report.segments.map(\.railCounts))
                return
            }
            if CommandLine.arguments[1]=="--cli" {
                try FileHandle.standardOutput.write(contentsOf:DeskAperture.cli(Array(CommandLine.arguments.dropFirst(2))))
                return
            }
            for f in CommandLine.arguments.dropFirst() {
                let source=try SD200Recording.open(URL(fileURLWithPath:f))
                if case .joint(let file,_)=source,try DeskProbeChain(file).note.round==2 {
                    let reading=try DeskAperture.clockPilot(file,open:false)
                    print("Pilot:",reading as Any)
                    precondition(reading != nil)
                }
                let report=try DeskAperture.analyze(source)
                precondition(!report.simulated && !report.hardwareClockAdjusted && !report.absoluteDelayVerified)
                for row in report.segments {
                    print("Segment",row.segment,"phase",row.phaseAfterDeg ?? 0,"dBc",row.imageAfterDBc)
                }
                let page=try DeskAperture.frame(source,report,slot:source.sections.count-1,page:source.focus)
                let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".csv")
                defer {try? FileManager.default.removeItem(at:url)}
                try page.csv().write(to:url,options:.withoutOverwriting)
                let header=try ScopeFrame.csvHeader(url)
                precondition(header.hasPrefix("nominal_time_s,"))
                let q=try ScopeFrame.exportedCSV(url,header:header,first:0,limit:page.count,raw:false)
                precondition(q.nominalClock && q.intervalS==4e-10 && q.values==page.values)
                reject {_=try ScopeFrame.exportedCSV(url,header:header,first:0,limit:page.count,raw:true)}
            }
            return
        }
        for hz in [12_345_678.0,99_996_700.0,300_123_456.0,500_000_000.0] {try test(hz)}
        try negatives();try clocks();try thirdHarmonic();try fifthHarmonic();try slicing();try spectra();try reversal();try verticalUnits();try archiveDamage();try meanModel();try phaseStability();try sampledClock();try sharedPilot()
    }
}
