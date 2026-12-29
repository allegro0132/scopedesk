import Foundation

enum BufferInterleaveTests {
    static func make(_ n:Int,frequency:Double=100,weak:Bool=false,drift:Bool=false)->Data {
        var data=Data(count:8*n)
        data.withUnsafeMutableBytes {(p:UnsafeMutableRawBufferPointer) in
            for i in 0..<n {
                for channel in 0..<2 {
                    let ratio=channel==0 ? 1.048:0.974
                    let gain=sqrt(ratio)
                    let skew=channel==0 ? 29.5 : -37.0
                    for lane in 0..<2 {
                        let side=lane==0 ? -1.0:1.0
                        let t=Double(i)+Double(lane)*0.5+side*skew/1600
                        let v=LiveInterleaveTests.signal(t,frequency)*(lane==0 ? 1/gain:gain)
                        let err=drift && i>=n/2 && lane==1 ? 0.06*v:0
                        let sample=(weak && channel==1) ? 27:(v+side*1.25+err).rounded()
                        let at=8*i+4*channel+2*lane
                        p.storeBytes(of:(Int16(sample)<<6).littleEndian,toByteOffset:at,as:Int16.self)
                    }
                }
            }
        }
        return data
    }

    /// Use known, independent gain and time errors on noisy carriers.
    /// No sample from a second time interval may extend the measurement.
    static func staggeredWindows()throws {
        typealias DSP=InterleaveDSP
        var seed:UInt32=9173454
        func noise()->Double {
            seed=seed &* 1664525 &+ 1013904223
            return Double(seed>>8)/16777216-0.5
        }
        var gain=[0.0,0.0],phase=[0.0,0.0],runs=0
        for hz in [25.531e6,65.789e6,100.02625e6,173.233e6,293.744e6,478.539e6] {
            let omega=hz*DSP.tau/DSP.groupHz
            for i in 0..<32 {
                let groups=(32+i%5)*DSP.block+37*i
                let a=Double(i%3)*0.7+1.45,p=Double(i)*0.4
                let ratio=1+noise()*0.12,delay=60*noise()
                let shift=omega*(0.5+delay/DSP.groupPS)
                var x=[Double](),y=[Double]()
                x.reserveCapacity(groups);y.reserveCapacity(groups)
                for k in 0..<groups {
                    let t=Double(k)*omega+p
                    let z=1.7*(noise()+noise())
                    let w=1.7*(noise()+noise())
                    x.append((a*cos(t)+z-0.1).rounded())
                    y.append((ratio*a*cos(t+shift)+w+0.2).rounded())
                }
                for g in 0..<2 {
                    let r=try DSP.measure([x,y],near:hz,weakTone:g==1)
                    let fit=r.pairs[0]
                    let dg=log(fit.oddOverEven/ratio)
                    let dp=(fit.skewPS-delay)*omega/DSP.groupPS
                    phase[g]+=dp*dp
                    gain[g]+=dg*dg
                    precondition(r.groups==groups && r.blocks==groups/DSP.block)
                    precondition(r.phaseTrace==nil && r.minCoherence>0.99)
                    precondition(abs(dg)<0.02 && abs(dp)<0.02)
                }
                runs+=1
            }
        }
        let a=sqrt(gain[1]/gain[0]),b=sqrt(phase[1]/phase[0])
        print("Weak carrier: \(runs) comparisons, gain and phase RMS ratios",a,b)
        precondition(a<0.97 && b<0.97)

        let n=32*DSP.block,hz=100.02625e6
        let x=(0..<n).map { cos(Double($0)*hz*DSP.tau/DSP.groupHz) }
        do {
            _=try DSP.measure([x,x,x,x],near:hz,weakTone:true)
            preconditionFailure("A two-input phase trace must retain its original time grid")
        } catch DSP.Failure.geometry {}
        // Each non-overlapping block here has a quiet seam. The second
        // grid sees whole missing bursts on the seams and must reject them.
        let y=(0..<n).map { cos((Double($0)+0.5)*hz*DSP.tau/DSP.groupHz) }
        let gated=[x,y].map { lane in
            (0..<n).map { k -> Double in
                let i=k%DSP.block
                return (i<DSP.block/4 || i>=3*DSP.block/4) ? 0:lane[k]
            }
        }
        _=try DSP.measure(gated,near:hz)
        do {
            _=try DSP.measure(gated,near:hz,weakTone:true)
            preconditionFailure("Missing signal on the staggered grid")
        } catch DSP.Failure.weak {}
        // The first grid sees 8.4 codes at the carrier. Averaging it
        // with a weaker second grid would put the pooled amplitude below 8.
        let modulated=[x,y].map { lane in
            lane.enumerated().map { i, v in v*(7.4-2*cos(Double(i)*DSP.tau/Double(DSP.block))) }
        }
        let original=try DSP.measure(modulated,near:hz)
        precondition(original.peaksCode.min()!>8)
        do {
            _=try DSP.measure(modulated,near:hz,weakTone:true)
            preconditionFailure("Out-of-range weak carrier on one grid")
        } catch DSP.Failure.weak {}
        // Start/stop discontinuities, other-lane frequency and clipping.
        for i in 0..<3 {
            var failed=y
            switch i {
            case 0: for k in (n/4)..<(n/2) {failed[k]=0}
            case 1: for k in 0..<n {failed[k]=cos(Double(k)*(hz+1e6)*DSP.tau/DSP.groupHz)}
            default: failed[n-1]=511
            }
            do {
                _=try DSP.measure([x,failed],near:hz,weakTone:true)
                preconditionFailure("Interrupted or damaged clock")
            } catch is DSP.Failure {}
        }
    }

    static func weakClock()throws {
        let n=4*32*8192+3
        var data=Data(count:n*8),state:UInt32=7091
        func noise()->Double {
            state=state &* 1664525 &+ 1013904223
            return Double(state>>8)/16777216-0.5
        }
        data.withUnsafeMutableBytes { (p:UnsafeMutableRawBufferPointer) in
            for j in 0..<n {
                for k in 0..<2 {
                    let side=k==0 ? -1.0:1.0
                    let t=Double(j)+Double(k)/2+side*25/1600
                    let carrier=1.6*sin(t*2*Double.pi*0.080021)
                    let sample=carrier*(k==0 ? 1.031:0.969)+noise()+noise()+0.15*side
                    p.storeBytes(of:(Int16(sample.rounded())<<6).littleEndian,toByteOffset:8*j+2*k,as:Int16.self)
                    let idle=(noise()+noise()).rounded()
                    p.storeBytes(of:(Int16(idle)<<6).littleEndian,toByteOffset:8*j+4+2*k,as:Int16.self)
                }
            }
        }
        let view=try BufferInterleave(data)
        guard let fit=view.channel(0)?.fit,let hz=fit.frequencyHz else {fatalError("unresolved weak tone")}
        precondition(view.channel(1)==nil && abs(hz-100026250)<100 && fit.reductionDB>10)
        precondition(abs(fit.pair.skewPS-25)<8 && abs(fit.pair.oddOverEven-0.94)<0.01)
        // An inconsistent final quarter cannot be rescued by a strong
        // training result on the exact same first three quarters.
        data.resetBytes(in:(3*n/4*8)..<data.count)
        let interrupted=try BufferInterleave(data)
        precondition(interrupted.corrected.isEmpty)
        print("Independent weak carrier, noise-only input and interrupted last quarter passed")
    }

    static func replay(_ path:String,pages:Bool)throws {
        let segment=try path=="-" ? FileHandle.standardInput.readToEnd() ?? Data():
            Data(contentsOf:URL(fileURLWithPath:path),options:.mappedIfSafe)
        let result=try BufferInterleave(segment)
        let out=FileHandle.standardOutput
        for i in 0...1 {
            if let channel=result.channel(i) {
                try out.write(contentsOf:JSONEncoder().encode(channel.fit)+Data([10]))
            } else if case .failure(let e)=result.channels[i] {
                try out.write(contentsOf:Data("raw \(e)\n".utf8))
            }
        }
        if pages && !result.corrected.isEmpty {
            for lo in stride(from:0,to:result.count,by:120000) {
                let f=try result.page(lo..<min(result.count,lo+120000))
                for i in result.corrected {
                    try f.codes[i].withUnsafeBytes {try out.write(contentsOf:Data($0))}
                }
            }
        }
    }

    static func check()throws {
        try staggeredWindows()
        try weakClock()
        typealias I=BufferInterleave
        func reject(_ work:()throws->Void) {
            do {try work();fatalError("unexpected Buffer geometry")} catch {}
        }
        reject {_=try I(Data(count:8*131072-1))}
        let n=2_639_936
        let data=make(n)
        let then=DispatchTime.now().uptimeNanoseconds
        let fit=try I(data)
        let ms=Double(DispatchTime.now().uptimeNanoseconds-then)/1e6
        precondition(fit.corrected==[0,1])
        for i in 0...1 {
            let f=fit.channel(i)!.fit
            precondition(f.tested>n*9/10 && f.reductionDB>15)
            precondition(abs(f.pair.oddOverEven-(i==0 ? 1.048:0.974))<0.001)
            precondition(abs(f.pair.skewPS-(i==0 ? 29.5 : -37))<2.5)
        }
        reject {_=try fit.page(-1..<5)}
        reject {_=try fit.page(0..<12)}
        reject {_=try fit.page(0..<131073)}
        reject {_=try fit.page(0..<(n+1))}
        reject {_=try fit.page(n..<n)}
        var lo=0,next=InterleaveDSP.radius,previous=[[Double]]()
        var before=0.0,after=0.0
        while lo<n {
            let end=min(n,lo+120000)
            let page=try fit.page(lo..<end)
            precondition(page.groups.lowerBound==next)
            next=page.groups.upperBound
            if !previous.isEmpty {
                let across=try fit.page((lo-200)..<(lo+200))
                for i in 0...1 {
                    let reference=Array(previous[i].suffix(400))+page.codes[i].prefix(400)
                    let worst=zip(across.codes[i],reference).reduce(0.0) {max($0,abs($1.0-$1.1))}
                    precondition(worst<1e-9)
                }
            }
            for i in stride(from:0,to:page.codes[0].count,by:31) {
                let j=i+page.groups.lowerBound*2
                let truth=LiveInterleaveTests.signal(Double(j)*0.5,100)
                let raw=data.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                    Double(Int16(littleEndian:p.loadUnaligned(fromByteOffset:(j/2)*8+2*(j%2),as:Int16.self))>>6)
                }
                before+=pow(raw-truth,2)
                after+=pow(page.codes[0][i]-truth,2)
            }
            previous=page.codes
            lo=end
        }
        precondition(next==n-InterleaveDSP.radius && before>after*50)
        print("Buffer 2 × 5,279,872 samples, 21 seams, waveform error reduced by",10*log10(before/after),"dB. Check ms",ms)
        let m=262177
        var single=make(m,frequency:300,weak:true)
        let channel=try I(single)
        precondition(channel.corrected==[0])
        let page=try channel.page(405..<806)
        precondition(page.codes[1].allSatisfy{$0==27})
        single.withUnsafeMutableBytes {(p:UnsafeMutableRawBufferPointer) in
            p.storeBytes(of:(Int16(511)<<6).littleEndian,toByteOffset:8*(m-1)+2,as:Int16.self)
        }
        let clipped=try I(single)
        if case .failure(.clipped)=clipped.channels[0] {} else {fatalError("Missed clipped tail")}
        let raw=try clipped.page(0..<50)
        precondition(raw.groups==0..<50 && raw.codes[1].count==100)
        let unstable=try I(make(m,drift:true))
        precondition(unstable.corrected.isEmpty)
    }
}
