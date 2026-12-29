import Foundation

@main enum LiveInterleaveTests {
    static func signal(_ i:Double,_ mhz:Double)->Double {
        let w=2*Double.pi*mhz*0.0008
        return 201*sin(i*w+0.8)+52*cos(0.427*i*w-0.71)+19*sin(0.8*i*w)+45
    }

    static func synth(_ n:Int,_ mhz:Double,_ ratio:Double,_ skew:Double,_ zero:Double,
                      unstable:Bool=false)->([Double],[Double]) {
        let g=sqrt(ratio)
        var e=[Double](),o=[Double]()
        for k in 0..<n {
            let dt=skew/1600
            let a=(signal(Double(k)-dt,mhz)-1.75)/g+zero
            let changed=unstable && (k/min(n/4,2048))%2==1
            let b=(signal(Double(k)+0.5+dt,mhz)+1.75)*g*(changed ? 1.04:1)+zero
            e.append(a.rounded());o.append(b.rounded())
        }
        return (e,o)
    }

    static func reject(_ x:[Double],_ y:[Double],_ reason:LiveInterleave.Failure?=nil) {
        do {
            _=try LiveInterleave.calibrate(even:x,odd:y,center:0)
            fatalError("Unexpected correction")
        } catch let f as LiveInterleave.Failure {
            precondition(reason==nil || f==reason,"Unexpected reason \(f)")
        } catch {fatalError("Unexpected failure \(error)")}
    }

    static func replay(_ path:String)throws {
        let d=path=="-" ? FileHandle.standardInput.readDataToEndOfFile():try Data(contentsOf:URL(fileURLWithPath:path))
        guard d.count%4==0 else {throw LiveInterleave.Failure.geometry}
        let lanes=d.withUnsafeBytes {p in [0,1].map {lane in
            (0..<(d.count/4)).map {k in Double(Int16(littleEndian:p.loadUnaligned(fromByteOffset:4*k+lane*2,as:Int16.self))>>6)}
        }}
        do {
            let result=try LiveInterleave.calibrate(even:lanes[0],odd:lanes[1],center:0)
            let line=try JSONEncoder().encode(result.fit)+Data([10])
            FileHandle.standardOutput.write(line)
            if path=="-" {result.codes.withUnsafeBytes {FileHandle.standardOutput.write(Data($0))}}
        } catch {print("raw \(error)")}
    }

    // Generate from seconds and the physical skew, independently of
    // the solver's choice of nominal lane interval.
    static func externalClocks()throws {
        var count=0,worst=0.0,worstGain=0.0,smallest=Double.infinity,tones=0
        func leavesRaw(_ x:[Double],_ y:[Double],_ hz:Int) {
            do {
                _=try LiveInterleave.calibrate(even:x,odd:y,center:0,sampleHz:hz)
                fatalError("Invalid rate, passband or physical delay accepted")
            } catch {}
        }
        for rate in [1_250_000_000,1_333_333_333,1_600_000_000,2_000_000_000,2_400_000_000,2_500_000_000] {
            let fs=Double(rate)
            for n in [2048,8192,32768] {
                for frequency in [19_650_000,98_907_000,fs*0.2] {
                    for skew in [-72.0,19,61] {
                        func source(_ s:Double)->Double {
                            let a=2*Double.pi*frequency*s
                            return 193*sin(a+0.08)+41*cos(0.627*a+0.4)+18*sin(0.391*a)-15
                        }
                        var x=[Double](),y=[Double]()
                        for k in 0..<n {
                            let t=Double(2*k)/fs
                            x.append((source(t-0.5e-12*skew)*0.985-2).rounded())
                            y.append((source(t+1/fs+0.5e-12*skew)*1.015+2).rounded())
                        }
                        let result=try LiveInterleave.calibrate(even:x,odd:y,center:0,sampleHz:rate)
                        let fit=result.fit
                        worst=max(worst,abs(skew-fit.pair.skewPS))
                        worstGain=max(worstGain,abs(fit.pair.oddOverEven-1.015/0.985))
                        smallest=min(smallest,fit.reductionDB)
                        var error=0.0
                        for (j,k) in result.range.enumerated() {
                            let delta=result.codes[j]-source(Double(k)/fs)
                            error+=delta*delta
                        }
                        let rms=sqrt(error/Double(result.range.count))
                        precondition(rms<1.5,"\(rate) \(frequency) \(skew) ps \(rms) codes")
                        count+=1
                    }
                }
                var x=[Double](),y=[Double]()
                let tone=fs*0.041345
                for j in 0..<n {
                    let t=Double(2*j)/fs
                    x.append(2.25*cos(2*Double.pi*tone*t))
                    y.append(2.31*cos(2*Double.pi*tone*(t+1/fs+48e-12))+0.05)
                }
                let fit=try LiveInterleave.calibrate(even:x,odd:y,center:0,sampleHz:rate).fit
                precondition(abs(fit.pair.skewPS-48)<0.4 && abs((fit.frequencyHz ?? 0)-tone)<12_000)
                tones+=1
            }
        }
        let (x,y)=synth(8192,120,1.03,64,0)
        leavesRaw(x,y,1_250_000_000) // 128 ps at half speed
        for rate in [0,1_249_999_999,2_500_000_001,Int.max] {leavesRaw(x,y,rate)}
        let (a,b)=synth(8192,543,1.03,17,0)
        leavesRaw(a,b,2_500_000_000)
        print("External clock timebases: \(count) fits, \(tones) weak tones, worst skew \(worst) ps, gain \(worstGain), least improvement \(smallest) dB")
        precondition(worst<4 && worstGain<0.003 && smallest>12)
    }
    /// Replay contiguous slices from one previously verified Buffer
    /// segment through the same numerical path as the Live display.
    static func priorPages()throws {
        let groups=2_639_936
        let data=try FileHandle.standardInput.readToEnd() ?? Data()
        guard data.count==groups*8 else {throw LiveInterleave.Failure.geometry}
        let out=FileHandle.standardOutput
        for input in 0...1 {
            for n in [2048,8192,32768] {
                var preceding=[([Double],[Double])]()
                for j in 0..<24 {
                    let start=groups/2+(j-12)*n
                    var x=[Double](),y=[Double]()
                    x.reserveCapacity(n);y.reserveCapacity(n)
                    data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                        for k in start..<(start+n) {
                            let i=k*8+input*4
                            x.append(Double(Int16(littleEndian:p.loadUnaligned(fromByteOffset:i,as:Int16.self))>>6))
                            y.append(Double(Int16(littleEndian:p.loadUnaligned(fromByteOffset:i+2,as:Int16.self))>>6))
                        }
                    }
                    var method="raw",codes=[Double]()
                    do {
                        let fit=try LiveInterleave.forDisplay(even:x,odd:y,center:0,sampleHz:2_500_000_000,
                            previous:preceding.count==2 ? {preceding}:nil)
                        method=fit.usedPrevious ? "prior":"single"
                        codes=fit.result.codes
                        precondition(fit.result.range==80..<(2*n-80) && codes.count==2*n-160)
                    } catch let reason as LiveInterleave.Failure {
                        if reason == .geometry {throw reason}
                    }
                    try out.write(contentsOf:Data("\(input) \(2*n) \(j) \(method)\n".utf8))
                    try codes.withUnsafeBytes {try out.write(contentsOf:Data($0))}
                    preceding.append((x,y))
                    if preceding.count>2 {preceding.removeFirst()}
                }
            }
        }
    }
    static func main()throws {
        if CommandLine.arguments.count==2,CommandLine.arguments[1]=="--live-prior" {
            try priorPages()
            return
        }
        if CommandLine.arguments.count==3,["--buffer","--buffer-pages"].contains(CommandLine.arguments[1]) {
            try BufferInterleaveTests.replay(CommandLine.arguments[2],pages:CommandLine.arguments[1]=="--buffer-pages")
            return
        }
        if CommandLine.arguments.count>1 {
            for path in CommandLine.arguments.dropFirst() {try replay(path)}
            return
        }
        try BufferInterleaveTests.check()
        try RollingInterleaveTests.check()
        var count=0,worstGain=0.0,worstOffset=0.0,worstPhase=0.0,minDB=200.0
        for n in [2048,8192,32768] {
            for mhz in [9.72,19.8,100.0,103.2,331.72,489.63,500] {
                for g in [0.965,1.0,1.047] {
                    for ps in [-48.5,0.0,26.75] {
                        let zero=13.25
                        let (x,y)=synth(n,mhz,g,ps,zero)
                        let r=try LiveInterleave.calibrate(even:x,odd:y,center:zero)
                        precondition(r.range==80..<(2*n-80) && r.codes.count==r.range.count)
                        let p=r.fit.pair
                        worstGain=max(worstGain,abs(p.oddOverEven-g))
                        worstOffset=max(worstOffset,abs(p.oddMinusEvenCode-3.5))
                        worstPhase=max(worstPhase,abs(p.skewPS-ps))
                        minDB=min(minDB,r.fit.reductionDB)
                        var err=0.0
                        for (j,z) in r.codes.enumerated() {
                            let t=Double(j+r.range.lowerBound)*0.5
                            let e=z-(signal(t,mhz)+zero)
                            err+=e*e
                        }
                        let rms=sqrt(err/Double(r.codes.count))
                        precondition(rms<0.8,"\(n) \(mhz) MHz \(g) \(ps) ps \(p) rms \(rms)")
                        count+=1
                    }
                }
            }
        }
        let z=[Double](repeating:2,count:2048)
        reject(z,z,.weak);reject(z,[],.geometry)
        for v in [Double.nan,Double.infinity,511,-512] {
            var c=z;c[17]=v;reject(z,c,.clipped)
        }
        let (a,b)=synth(8192,99,1.01,17,0,unstable:true)
        reject(a,b,.inconsistent)
        let weak=(0..<65536).map {j -> Double in
            let odd = !j.isMultiple(of:2)
            let t=Double(j)*0.4+(odd ? -0.015:0.015)
            let carrier=sin(2*Double.pi*0.099996*t)*(odd ? 1.32:1.40)
            return 92+carrier+(odd ? 0.23:0)
        }
        let we=stride(from:0,to:weak.count,by:2).map {weak[$0]}
        let wo=stride(from:1,to:weak.count,by:2).map {weak[$0]}
        let tone=try LiveInterleave.calibrate(even:we,odd:wo,center:0)
        precondition(abs((tone.fit.frequencyHz ?? 0)-99_996_000)<1000 && tone.fit.reductionDB>35)
        precondition(abs(tone.fit.pair.skewPS+30)<0.1 && abs(tone.fit.pair.oddOverEven-1.32/1.40)<0.0003)
        // Both halves have the same average mismatch. Equalising it
        // helps with a rectangular window but increases the image
        // around the middle, where the converters already agree.
        var modEven=[Double](),modOdd=[Double]()
        for j in 0..<32768 {
            let delta=0.025+0.024*cos(2*Double.pi*Double(j)/32768)
            let phase=Double(j)*2*Double.pi*0.08
            modEven.append(1.5*(1+delta)*cos(phase))
            modOdd.append(1.5*(1-delta)*cos(phase+Double.pi*0.08))
        }
        reject(modEven,modOdd,.noBenefit)
        reject(we,Array(wo.reversed()))
        reject(we,Array(wo.prefix(16384))+Array(repeating:92.0,count:16384))
        let noise=(0..<8192).map {sin(Double($0*$0)*1.31)}
        reject(noise,Array(noise.reversed()))
        let clean=(0..<4096).map {signal(Double($0)*0.5,100)}
        reject(stride(from:0,to:4096,by:2).map {clean[$0]},stride(from:1,to:4096,by:2).map {clean[$0]},.noBenefit)
        print("Live ADC: \(count) fits, worst gain \(worstGain), offset \(worstOffset), phase \(worstPhase) ps, minimum improvement \(minDB) dB")
        precondition(worstGain<0.002 && worstOffset<0.15 && worstPhase<3 && minDB>12)
        try externalClocks()
        let (x,y)=synth(32768,98.1,1.012,15,0)
        var times=[Double]()
        for _ in 0..<40 {
            let start=DispatchTime.now().uptimeNanoseconds
            let c=try LiveInterleave.calibrate(even:x,odd:y,center:0)
            precondition(c.codes.count==65376)
            times.append(Double(DispatchTime.now().uptimeNanoseconds-start)/1e6)
        }
        print("65536 pts, one channel, ms median / p95",times.sorted()[20],times.sorted()[37])
    }
}
