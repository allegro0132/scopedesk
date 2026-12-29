import Accelerate
import Foundation

/// Local even/odd correction. Two lanes running at half the sample rate see
/// the same band-limited input. Sample each at a common time, halfway
/// between their nominal apertures. Never train on two different inputs.
enum LiveInterleave {
    typealias Pair=InterleaveDSP.Pair
    static let radius=InterleaveDSP.radius
    static let groupPS=InterleaveDSP.groupPS
    enum Failure: Error, Equatable, Sendable {
        case geometry, clipped, weak, inconsistent, noBenefit
    }

    struct Fit:Equatable,Sendable,Codable {
        let pair:Pair
        let beforeRMS,afterRMS:Double  // held-out lane disagreement, ADC codes
        let tested:Int
        var frequencyHz:Double?=nil   // non-nil for coherent, narrowband checks only
        var reductionDB:Double {20*log10(beforeRMS/max(1e-10,afterRMS))}
    }
    struct Correction:Sendable {
        let fit:Fit
        let center:Double // common code about which the gain was fitted
        let range:Range<Int> // original sample indices, excludes unsupported ends
        let codes:[Double]   // first value is range.lowerBound
    }

    /// A full-band fit is supported up to 500 MHz. Suppress the extreme
    /// end of each ADC's Nyquist band to keep interpolation well-conditioned.
    private struct Kernel {
        let taps:[Double]
        init(at delay:Double,derivative:Bool=false) {
            func kernel(_ offset:Double)->[Double] {
                var t=[Double]()
                for j in -radius...radius {
                    let q=Double(j)*Double.pi/Double(radius)
                    let a=(Double(j)-offset)*Double.pi
                    let weight=0.42+0.5*cos(q)+0.08*cos(2*q)
                    t.append(weight*(abs(a)<1e-12 ? 0.90:sin(0.90*a)/a))
                }
                let gain=t.reduce(0,+)
                return t.map {$0/gain}
            }
            if derivative {
                let h=1e-4
                let plus=kernel(delay+h),minus=kernel(delay-h)
                taps=plus.indices.map {(plus[$0]-minus[$0])/(2*h)}
            } else {taps=kernel(delay)}
        }
        func sample(_ lane:[Double])->[Double] {
            let n=lane.count-2*radius
            var values=[Double](repeating:0,count:n)
            vDSP_convD(lane,1,taps,1,&values,1,vDSP_Length(n),vDSP_Length(taps.count))
            return values
        }
    }

    private static let early=Kernel(at:0.25),late=Kernel(at:-0.25)
    private static let de=Kernel(at:0.25,derivative:true),dl=Kernel(at:-0.25,derivative:true)

    /// A weak coherent clock can be measurable even when wideband slope
    /// regression is noise dominated. Use only the training half to find
    /// the carrier. No user-entered frequency, no assumed clock standard.
    static func frequency(_ x:[Double],_ n:Int,isolated:Bool=false)throws -> Double {
        guard n>=1024,n<=x.count else {throw Failure.weak}
        var fft=ScopeDSP.FFT(atLeast:2*n)
        let dc=x.prefix(n).reduce(0,+)/Double(n)
        for k in 0..<n {fft.real[k]=(x[k]-dc)*FFTWindow.hann.weight(k,count:n)}
        try fft.transform()
        let step=InterleaveDSP.groupHz/Double(fft.real.count)
        func power(_ k:Int)->Double {fft.real[k]*fft.real[k]+fft.imag[k]*fft.imag[k]}
        var k=2
        for j in 3..<(fft.real.count/2-1) where power(j)>power(k) {k=j}
        if isolated {
            let limit=0.10*power(k)
            for j in 1..<(fft.real.count/2) where abs(j-k)>5 {
                if power(j)>limit {throw Failure.inconsistent}
            }
        }
        let a=log(max(1e-90,power(k-1))),b=log(max(1e-90,power(k))),c=log(max(1e-90,power(k+1)))
        guard a+c-2*b < -1e-6 else {throw Failure.weak}
        let hz=(Double(k)+0.5*(a-c)/(a+c-2*b))*step
        guard (25e6...500.05e6).contains(hz) else {throw Failure.weak}
        return hz
    }

    struct Tone {
        let pair:Pair
        let center,level,rms:Double
        // Complex amplitudes relative to each lane's first sample and
        // the exact worst-lane residual after DC + I/Q regression.
        let even,odd:InterleaveDSP.IQ
        let residualRMS:Double
        init(_ x:[Double],_ y:[Double],_ band:Range<Int>,_ hz:Double)throws {
            let omega=InterleaveDSP.tau*hz/InterleaveDSP.groupHz
            let n=Double(band.count)
            var c=0.0,s=0.0,cc=0.0,ss=0.0,cs=0.0
            var u=0.0,v=0.0,uu=0.0,vv=0.0,uc=0.0,us=0.0,vc=0.0,vs=0.0
            // Solve the two three-term least-squares fits (DC, I, Q)
            // together. A partial last period must not enter the DC trim.
            for k in band {
                let angle=Double(k-band.lowerBound)*omega
                let a=cos(angle),b = -sin(angle),e=x[k],o=y[k]
                c+=a;s+=b;cc+=a*a;ss+=b*b;cs+=a*b
                u+=e;v+=o;uu+=e*e;vv+=o*o;uc+=e*a;us+=e*b;vc+=o*a;vs+=o*b
            }
            cc-=c*c/n;ss-=s*s/n;cs-=c*s/n
            func lane(_ sum:Double,_ power:Double,_ cosSum:Double,_ sinSum:Double)throws -> (Double,InterleaveDSP.IQ,Double) {
                let det=cc*ss-cs*cs
                let a=cosSum-sum*c/n,b=sinSum-sum*s/n
                let z=InterleaveDSP.IQ(i:(a*ss-b*cs)/det,q:(b*cc-a*cs)/det)
                // Require a visible component and a well resolved phasor.
                // A fixed peak/RMS limit alone rejects coherent clocks as
                // soon as the bandwidth filter attenuates them below noise.
                let variance=max(0,(power-sum*sum/n)/n)
                let residual=max(0,variance-z.power*0.5)
                guard z.power>=0.25,z.power>variance*0.1,z.power*n>1400*residual
                else {throw Failure.weak}
                let error=max(0,variance-(a*z.i+b*z.q)/n)
                return ((sum-c*z.i-s*z.q)/n,z,sqrt(error))
            }
            let (dc0,z0,e0)=try lane(u,uu,uc,us),(dc1,z1,e1)=try lane(v,vv,vc,vs)
            even=z0
            odd=z1
            residualRMS=max(e0,e1)
            let delta=InterleaveDSP.wrap(z0.cross(z1).angle-omega/2)
            pair=Pair(oddMinusEvenCode:dc1-dc0,oddOverEven:sqrt(z1.power/z0.power),
                      skewPS:delta*groupPS/omega)
            guard pair.valid else {throw Failure.inconsistent}
            center=(dc0+dc1)/2
            level=sqrt((z0.power+z1.power)/2)
            rms=sqrt(max(0,level*level-sqrt(z0.power*z1.power)*cos(delta)))
        }
    }

    /// The interpolation operates on sample indices. Internally 800 ps
    /// means one lane period regardless of clock source. Convert to real
    /// picoseconds before comparing against the physical skew limits, and
    /// before reporting the result. Do not rescale the FIR twice.
    private struct Rate {
        let ratio:Double
        init(_ hz:Int) throws {
            guard (1_250_000_000...2_500_000_000).contains(hz) else {throw Failure.geometry}
            ratio=Double(hz)/2_500_000_000
        }
        func checked(_ p:Pair)throws -> Pair {
            let value=Pair(oddMinusEvenCode:p.oddMinusEvenCode,oddOverEven:p.oddOverEven,
                           skewPS:p.skewPS/ratio)
            guard value.valid else {throw Failure.inconsistent}
            return value
        }
    }

    /// Detect material energy beyond the flat part of the fractional-delay
    /// filter. Use one complex FFT for both real ADC lanes. Summing opposite
    /// frequency bins cancels the cross term. Include a small absolute noise
    /// floor so an otherwise usable low-level clock isn't rejected for noise.
    private static func checkBand(_ x:[Double],_ y:[Double])throws {
        let n=x.count
        var f=ScopeDSP.FFT(atLeast:n)
        let mx=x.reduce(0,+)/Double(n),my=y.reduce(0,+)/Double(n)
        for i in 0..<n {
            let w=FFTWindow.hann.weight(i,count:n)
            f.real[i]=(x[i]-mx)*w
            f.imag[i]=(y[i]-my)*w
        }
        try f.transform()
        let size=f.real.count,limit=2*size/5+3
        var total=0.0,outside=0.0
        for i in 1..<size {
            let p=f.real[i]*f.real[i]+f.imag[i]*f.imag[i]
            total+=p
            if min(i,size-i)>limit {outside+=p}
        }
        guard outside<=0.005*total+Double(n*size) else {throw Failure.inconsistent}
    }

    /// The held-out fit can improve when a weak carrier has a transient
    /// near the middle of a record. Check the entire visible trace with
    /// three different weights before accepting the requested correction.
    private struct Images {
        typealias IQ=InterleaveDSP.IQ
        var source=IQ.zero,sourceImage=IQ.zero,output=IQ.zero,outputImage=IQ.zero
        var weight=0.0
        mutating func add(_ a:Double,_ b:Double,_ u:IQ,_ sign:Double,_ w:Double) {
            weight+=w
            let x=a*w,y=b*w
            let raw=IQ(i:x*u.i,q:x*u.q),value=IQ(i:y*u.i,q:y*u.q)
            source=source+raw
            output=output+value
            sourceImage=sourceImage+IQ(i:sign*raw.i,q:sign*raw.q)
            outputImage=outputImage+IQ(i:sign*value.i,q:sign*value.q)
        }
        var improved:Bool {
            // Alternating signs translate the interleaving image into
            // the same frequency bin. Check the image-to-carrier ratio.
            let a=source.power,b=output.power
            return a>weight*weight/64 && abs(sqrt(b/a)-1)<0.01 &&
                   outputImage.power*a < 0.49*sourceImage.power*b
        }
    }

    private static func verifyImage(_ x:[Double],_ y:[Double],_ lanes:[[Double]],
                                    _ hz:Double,_ center:Double)throws {
        let count=lanes[0].count*2
        let omega=InterleaveDSP.tau*hz/(2*InterleaveDSP.groupHz)
        let step=InterleaveDSP.tau/Double(count-1)
        var flat=Images(),hann=Images(),blackman=Images()
        for j in 0..<count {
            let i=j/2,k=i+radius
            let a=(j.isMultiple(of:2) ? x[k]:y[k])-center
            let b=lanes[j%2][i]-center
            let sign=j.isMultiple(of:2) ? 1.0:-1.0
            let t=Double(j),c=cos(step*t)
            let p=InterleaveDSP.IQ.unit(omega*t)
            flat.add(a,b,p,sign,1)
            hann.add(a,b,p,sign,0.5*(1-c))
            blackman.add(a,b,p,sign,0.34-0.5*c+0.16*c*c)
        }
        guard flat.improved,hann.improved,blackman.improved else {throw Failure.noBenefit}
    }

    private static func coherent(_ x:[Double],_ y:[Double],_ rate:Rate)throws -> Correction {
        let n=x.count,half=n/2
        let hz=try frequency(x,half)
        let train=try Tone(x,y,0..<half,hz)
        let hold=(half+radius)..<(n-radius)
        let test=try Tone(x,y,hold,hz)
        let measured=try rate.checked(train.pair)
        _=try rate.checked(test.pair)
        guard abs(train.center-test.center)<0.5,abs(train.level/test.level-1)<0.10,
              abs(train.pair.oddMinusEvenCode-test.pair.oddMinusEvenCode)<0.12,
              abs(log(train.pair.oddOverEven/test.pair.oddOverEven))<0.035,
              abs(train.pair.skewPS-test.pair.skewPS)<35*rate.ratio else {throw Failure.inconsistent}
        let transform=try InterleaveDSP.Transform(pairs:[train.pair],delayPS:0)
        let range=transform.valid(n)
        guard range==radius..<(n-radius) else {throw Failure.geometry}
        let lanes=try transform.apply([x,y],range:range,centers:[train.center])
        let check=try Tone(lanes[0],lanes[1],half..<(n-2*radius),hz)
        // Compare only the coherent component on held-out samples. The
        // original interleave images must shrink and the carrier must survive.
        guard check.rms<test.rms*0.70,check.rms/check.level<0.025,
              abs(check.level/test.level-1)<0.01 else {throw Failure.noBenefit}
        let fit=Fit(pair:measured,beforeRMS:test.rms,afterRMS:check.rms,tested:hold.count,frequencyHz:hz*rate.ratio)
        try verifyImage(x,y,lanes,hz,train.center)
        return interleave(lanes,range,fit,center:train.center)
    }

    /// History is optional and is decoded only for a plausible carrier
    /// after the current observation failed the independent fit.
    static func forDisplay(even x:[Double],odd y:[Double],center:Double,sampleHz:Int,
                           previous:(()->[([Double],[Double])])?)throws->(result:Correction,usedPrevious:Bool) {
        do {
            return (try calibrate(even:x,odd:y,center:center,sampleHz:sampleHz),false)
        } catch let why as Failure {
            guard let previous,why != .geometry,why != .clipped,sampleHz==2_500_000_000 else {throw why}
            do {return (try recent(x,y,previous),true)}
            catch is CancellationError {throw CancellationError()}
            catch {throw why}
        }
    }

    /// Fit the previous two complete frames. The current samples cannot
    /// change the transform and must independently verify its benefit.
    private static func recent(_ x:[Double],_ y:[Double],_ previous:()->[([Double],[Double])])throws -> Correction {
        let n=x.count
        guard [2048,8192,32768].contains(n) else {throw Failure.geometry}
        let hold=radius..<(n-radius)
        func read(_ a:[Double],_ b:[Double],_ range:Range<Int>)throws->(Double,Tone) {
            try Task.checkCancellation()
            guard a.count==n,b.count==n else {throw Failure.geometry}
            guard a.allSatisfy({abs($0)<508}),b.allSatisfy({abs($0)<508}) else {throw Failure.clipped}
            let hz=try frequency(a,n,isolated:true)
            let odd=try frequency(b,n,isolated:true)
            guard abs(odd-hz)<0.15*InterleaveDSP.groupHz/Double(n) else {throw Failure.inconsistent}
            let r=try Tone(a,b,range,hz)
            guard r.level<=8, max(r.even.power,r.odd.power)<=64,
                  a.allSatisfy({abs($0-r.center)<20}),b.allSatisfy({abs($0-r.center)<20})
            else {throw Failure.inconsistent}
            try checkBand(a,b)
            return (hz,r)
        }
        let (hz,test)=try read(x,y,hold)
        let traces=previous()
        guard traces.count==2 else {throw Failure.geometry}
        let train=try traces.map {try read($0.0,$0.1,0..<n)}
        for (f,t) in train {
            guard abs(hz-f)<0.15*InterleaveDSP.groupHz/Double(n),
                  abs(t.center-test.center)<0.5,abs(t.level/test.level-1)<0.10,
                  abs(t.pair.oddMinusEvenCode-test.pair.oddMinusEvenCode)<0.12,
                  abs(log(t.pair.oddOverEven/test.pair.oddOverEven))<0.035,
                  abs(t.pair.skewPS-test.pair.skewPS)<35 else {throw Failure.inconsistent}
        }
        let center=(train[0].1.center+train[1].1.center)/2
        let p:Pair
        do {p=try Pair.average(train.map{$0.1.pair})}
        catch {throw Failure.inconsistent}
        let transform=try InterleaveDSP.Transform(pairs:[p],delayPS:0)
        guard transform.valid(n)==hold else {throw Failure.geometry}
        let lanes=try transform.apply([x,y],range:hold,centers:[center])
        let check=try Tone(lanes[0],lanes[1],0..<hold.count,hz)
        guard check.rms<test.rms*0.70,check.rms/check.level<0.025,
              abs(check.level/test.level-1)<0.01 else {throw Failure.noBenefit}
        let fit=Fit(pair:p,beforeRMS:test.rms,afterRMS:check.rms,tested:hold.count,frequencyHz:hz)
        try verifyImage(x,y,lanes,hz,center)
        return interleave(lanes,hold,fit,center:center)
    }

    /// Use alternating blocks for training and validation. Omit both
    /// convolution radii at every boundary so the underlying ADC words
    /// used in the two passes are disjoint, even after the output FIR.
    private struct Blocks {
        let training,validation:[Range<Int>]
        init(_ n:Int) {
            let stride=min(2048,n/4)
            var train=[Range<Int>](),test=train
            for i in 0..<(n/stride) {
                let r=(i*stride+2*radius)..<((i+1)*stride-2*radius)
                if i.isMultiple(of:2) {train.append(r)} else {test.append(r)}
            }
            training=train;validation=test
        }
    }

    private struct Midpoint {
        let even,odd:[Double]
        init(_ x:[Double],_ y:[Double]) {
            even=early.sample(x);odd=late.sample(y)
        }
        func rms(_ blocks:[Range<Int>],removed:Int=0)->Double {
            var total=0.0,n=0
            for r in blocks {
                for k in r {
                    let i=k-radius-removed
                    let d=odd[i]-even[i]
                    total+=d*d
                }
                n+=r.count
            }
            return sqrt(total/Double(n))
        }
        // Regress Y-X against M=(Y+X)/2 and its time derivative.
        // alpha = 2(g-1)/(g+1), where g is the odd/even gain ratio.
        // With a 400 ps lane spacing, the skew is relative to that
        // nominal spacing. A positive value means that the odd ADC is late.
        func solve(_ blocks:[Range<Int>],_ dx:[Double],_ dy:[Double],center:Double) throws -> Pair {
            var n=0.0,m=0.0,d=0.0,s=0.0
            var mm=0.0,ss=0.0,ms=0.0,md=0.0,sd=0.0
            for block in blocks {
                for k in block {
                    let i=k-radius
                    let amplitude=(even[i]+odd[i])*0.5-center
                    let slope=(dx[i]+dy[i])*0.5
                    let delta=odd[i]-even[i]
                    m+=amplitude;d+=delta;s+=slope;n+=1
                    mm+=amplitude*amplitude;ss+=slope*slope;ms+=amplitude*slope
                    md+=amplitude*delta;sd+=slope*delta
                }
            }
            mm-=m*m/n;ss-=s*s/n;ms-=m*s/n;md-=m*d/n;sd-=s*d/n
            let det=mm*ss-ms*ms
            guard mm>n*64,ss>n*2.25,det>mm*ss*0.25 else {throw Failure.weak}
            let alpha=(ss*md-ms*sd)/det
            let tau=(mm*sd-ms*md)/det
            let pair=Pair(oddMinusEvenCode:(d-alpha*m-tau*s)/n,oddOverEven:(2+alpha)/(2-alpha),
                          skewPS:tau*groupPS/(1-alpha*alpha*0.25))
            guard pair.valid else {throw Failure.inconsistent}
            return pair
        }
    }

    static func calibrate(even x:[Double],odd y:[Double],center:Double,sampleHz:Int=2_500_000_000) throws -> Correction {
        let rate=try Rate(sampleHz)
        let n=x.count
        guard n==y.count,(2048...32768).contains(n),n.isMultiple(of:256),center.isFinite,abs(center)<512
        else {throw Failure.geometry}
        guard x.allSatisfy({abs($0)<508}),y.allSatisfy({abs($0)<508}) else {throw Failure.clipped}
        try Task.checkCancellation()
        try checkBand(x,y)
        let blocks=Blocks(n),mid=Midpoint(x,y)
        let dx=de.sample(x),dy=dl.sample(y)
        let p:Pair
        do {p=try mid.solve(blocks.training,dx,dy,center:center)}
        catch Failure.weak {return try coherent(x,y,rate)}
        let check=try mid.solve(blocks.validation,dx,dy,center:center)
        let measured=try rate.checked(p)
        _=try rate.checked(check)
        guard abs(p.skewPS-check.skewPS)<12*rate.ratio,abs(log(p.oddOverEven/check.oddOverEven))<0.012,
              abs(p.oddMinusEvenCode-check.oddMinusEvenCode)<1 else {throw Failure.inconsistent}
        let transform=try InterleaveDSP.Transform(pairs:[p],delayPS:0)
        let range=transform.valid(n)
        guard range==radius..<(n-radius) else {throw Failure.geometry}
        let lanes=try transform.apply([x,y],range:range,centers:[center])
        let before=mid.rms(blocks.validation)
        let after=Midpoint(lanes[0],lanes[1]).rms(blocks.validation,removed:radius)
        guard after.isFinite,after<5,after<before*0.99,before*before-after*after>0.02
        else {throw Failure.noBenefit}
        let fit=Fit(pair:measured,beforeRMS:before,afterRMS:after,
                    tested:blocks.validation.reduce(0){$0+$1.count})
        return interleave(lanes,range,fit,center:center)
    }

    /// Test a *fixed* full-rate transform on disjoint evidence. The FIR
    /// and the midpoint interpolator each need support at both ends.
    static func verify(_ lanes:[[Double]],_ transform:InterleaveDSP.Transform,
                       center:Double)throws->(before:Double,after:Double,n:Int) {
        guard lanes.count==2,let n=lanes.first?.count,n==lanes[1].count,
              (2048...32768).contains(n),transform.filters.count==2 else {throw Failure.geometry}
        try Task.checkCancellation()
        guard lanes.allSatisfy({$0.allSatisfy({abs($0)<508})}) else {throw Failure.clipped}
        try checkBand(lanes[0],lanes[1])
        let valid=transform.valid(n)
        guard valid==radius..<(n-radius) else {throw Failure.geometry}
        let corrected=try transform.apply(lanes,range:valid,centers:[center])
        let tested=(2*radius)..<(n-2*radius)
        let before=Midpoint(lanes[0],lanes[1]).rms([tested])
        let after=Midpoint(corrected[0],corrected[1]).rms([tested],removed:radius)
        guard after.isFinite,before.isFinite,after<5,after<=before+0.10
        else {throw Failure.noBenefit}
        return (before,after,tested.count)
    }

    private static func interleave(_ lanes:[[Double]],_ range:Range<Int>,_ fit:Fit,center:Double)->Correction {
        var codes=[Double]();codes.reserveCapacity(2*range.count)
        for j in lanes[0].indices {codes.append(lanes[0][j]);codes.append(lanes[1][j])}
        return Correction(fit:fit,center:center,range:2*range.lowerBound..<2*range.upperBound,codes:codes)
    }
}
