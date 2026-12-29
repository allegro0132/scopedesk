import Accelerate
import Foundation

/// Offline calibration of a real, common sinusoidal component. One group
/// holds the even and odd samples of each input. All public delays are ps.
/// A positive delay means that the measured aperture is late.
enum InterleaveDSP {
    static let groupHz = 1_250_000_000.0
    static let groupPS = 800.0
    static let samplePS = 400.0
    static let tau = 2 * Double.pi
    static let block = 8192
    static let radius = 40

    enum Failure: Error, Equatable {
        case geometry, clipped, weak, ambiguous, unstable, mismatch, invalidDelay
    }

    struct IQ {
        let i, q: Double
        var angle: Double { atan2(q,i) }
        var power: Double { i*i + q*q }
        static let zero = IQ(i:0,q:0)
        static func +(a: Self, b: Self) -> Self { Self(i:a.i+b.i,q:a.q+b.q) }
        func cross(_ b:Self) -> Self { Self(i:i*b.i+q*b.q,q:i*b.q-q*b.i) }
        static func unit(_ angle:Double) -> Self { Self(i:cos(angle),q:sin(angle)) }
    }

    static func wrap(_ angle:Double) -> Double { atan2(sin(angle),cos(angle)) }

    static func meanAngle(_ values:[Double]) throws -> Double {
        let sum=values.map(IQ.unit).reduce(.zero,+)
        guard !values.isEmpty,sum.power>0.98*Double(values.count*values.count) else {throw Failure.unstable}
        return sum.angle
    }

    /// For two otherwise unchanged connections, f = d + b and r = -d + b.
    /// Swapping only the tips identifies b modulo 180 degrees. Choose the
    /// branch nearest zero. This result must never set a clock or a filter.
    struct Reversal:Encodable,Sendable {
        struct Direction:Encodable,Sendable {
            let fileSHA256:String
            let segmentsDeg:[Double]
            let meanDeg,spreadDeg:Double

            init(_ digest:String,_ values:[Double]) throws {
                guard values.count==4,values.allSatisfy({abs($0)<=180}) else {throw Failure.geometry}
                let angle=try meanAngle(values.map{$0 * .pi/180})
                fileSHA256=digest
                segmentsDeg=values
                meanDeg=angle*180 / .pi
                spreadDeg=values.map{abs(wrap($0 * .pi/180-angle))*180 / .pi}.max()!
                guard spreadDeg<=1.5 else {throw Failure.unstable}
            }
        }
        let forward,reverse:Direction
        let referenceSHA256:String
        let sameNodeMaxDeg,closureDeg,commonDeg,commonPS,conditionalForwardDeg:Double
        let outsideObservedSpread:Bool
        let ambiguityDeg=180
        let applied=false
        let wiringVerified=false

        init(forward:Direction,reverse:Direction,reference:String,holdout:[Double],hz:Double) throws {
            guard Set([forward.fileSHA256,reverse.fileSHA256,reference]).count==3,
                  holdout.count==2,holdout.allSatisfy({abs($0)<=1.5}),(2e6...500e6).contains(hz)
            else {throw Failure.geometry}
            self.forward=forward;self.reverse=reverse
            referenceSHA256=reference
            sameNodeMaxDeg=holdout.map(abs).max()!
            closureDeg=wrap((forward.meanDeg+reverse.meanDeg) * .pi/180)*180 / .pi
            commonDeg=closureDeg/2
            let spread=(forward.spreadDeg+reverse.spreadDeg)/2
            guard abs(commonDeg)+spread+sameNodeMaxDeg<90 else {throw Failure.ambiguous}
            commonPS=commonDeg*1e12/(360*hz)
            conditionalForwardDeg=wrap((forward.meanDeg-commonDeg) * .pi/180)*180 / .pi
            // Descriptive only. Neither bound estimates instrument accuracy.
            outsideObservedSpread=abs(commonDeg)>sameNodeMaxDeg+spread
        }
    }

    /// Pair mismatch is measured around, not relative to, either ADC.
    /// Preserve the mean zero, geometric mean gain and mean clock phase.
    struct Pair: Codable, Equatable, Sendable {
        let oddMinusEvenCode, oddOverEven, skewPS: Double
        var valid: Bool {
            abs(oddMinusEvenCode)<=32 && (0.7...1.4).contains(oddOverEven) && abs(skewPS)<=100
        }
        static let identity = Pair(oddMinusEvenCode:0,oddOverEven:1,skewPS:0)
        static func average(_ pairs:[Pair]) throws -> Self {
            guard !pairs.isEmpty,pairs.allSatisfy(\.valid) else {throw Failure.mismatch}
            let n=Double(pairs.count)
            let avg=Self(oddMinusEvenCode:pairs.reduce(0){$0+$1.oddMinusEvenCode}/n,
                         oddOverEven:exp(pairs.reduce(0){$0+log($1.oddOverEven)}/n),
                         skewPS:pairs.reduce(0){$0+$1.skewPS}/n)
            guard avg.valid,pairs.allSatisfy({ abs($0.skewPS-avg.skewPS)<15 &&
                abs(log($0.oddOverEven/avg.oddOverEven))<0.025 &&
                abs($0.oddMinusEvenCode-avg.oddMinusEvenCode)<1.5 }) else {throw Failure.unstable}
            return avg
        }
        /// The image of a tone at f is at fs/2 - f. This ratio excludes
        /// broadband noise and the DC mismatch spur at Nyquist.
        func imageDBc(_ frequencyHz:Double) -> Double {
            let p=skewPS*frequencyHz*(tau*1e-12)
            let i=oddOverEven*cos(p),q=oddOverEven*sin(p)
            return 20*log10(max(1e-12,hypot(1-i,q)/hypot(1+i,q)))
        }
    }

    /// Relative phase inside one paired record, before recombining ADCs.
    /// Each point is a difference from the corresponding full-record phase.
    /// It includes probe, front-end and estimator noise. Never feed a local
    /// estimate back to a clock or to the interpolation coefficients.
    struct PhaseTrace:Encodable,Sendable {
        static let windows=16
        let firstGroup,groupsPerWindow:Int
        let deviationPS:[Double]
        let rmsPS,peakPS,fitChangePS,minCoherence:Double

        init?(_ vectors:[[IQ]],count:Int,at:Int,hz:Double,even:Double,odd:Double) {
            let width=count/Self.windows
            guard vectors.count==4,width>=8,at>=0,vectors.allSatisfy({$0.count==count}),
                  hz>0,hz.isFinite else {return nil}
            let begin=(count-Self.windows*width)/2
            firstGroup=at+begin*block
            groupsPerWindow=block*width
            var q=1.0,raw=[Double]()
            for k in 0..<Self.windows {
                let start=begin+k*width
                var phi=[Double]()
                for j in 0..<2 {
                    var a=0.0,b=0.0,c=IQ.zero
                    for i in start..<(start+width) {
                        let x=vectors[j][i],y=vectors[j+2][i]
                        a+=x.power;b+=y.power;c=c+x.cross(y)
                    }
                    let coherence=sqrt(c.power/(a*b))
                    guard a>0.0625*Double(width),b>0.0625*Double(width),
                          coherence>0.95,coherence.isFinite else {return nil}
                    q=min(q,coherence)
                    phi.append(wrap(c.angle-(j==0 ? even:odd)))
                }
                // The two separate phases may straddle ±π in absolute
                // coordinates. Compare local changes on the short arc.
                let difference=wrap(phi[1]-phi[0])
                guard abs(difference)<0.2 else {return nil}
                let value=wrap(phi[0]+difference/2)
                guard abs(value)<Double.pi/2 else {return nil}
                raw.append(value*1e12/(tau*hz))
            }
            let last=Double(raw.count-1)
            var xy=0.0,xx=0.0
            for (i,y) in raw.enumerated() {
                let x=Double(i)-0.5*last
                xy+=x*y;xx+=x*x
            }
            deviationPS=raw
            rmsPS=sqrt(raw.reduce(0){$0+$1*$1}/Double(raw.count))
            peakPS=raw.map(abs).max()!
            fitChangePS=last*xy/xx
            minCoherence=q
        }
    }

    struct Reading: Encodable, Sendable {
        let hz:Double
        let groups, blocks:Int
        let peaksCode,commonCode:[Double]
        let pairs:[Pair]
        let coherence:[Double]
        let relativePhaseRad:Double?
        let phaseDriftRad:Double?
        let phaseTrace:PhaseTrace?
        var minCoherence:Double {coherence.min() ?? 0}
    }

    static func codes(_ input:[Int16]) -> [Double] {
        var data=[Double](repeating:0,count:input.count)
        if !input.isEmpty {vDSP_vflt16D(input,1,&data,1,vDSP_Length(input.count))}
        return data
    }

    /// Search only near the operator's reference. Estimate frequency on
    /// one ADC so that its interleave image cannot be mistaken for a tone.
    static func carrier(_ x:[Double], _ nominal:Double,wholePage:Bool=false) throws -> Double {
        let n=min(x.count,wholePage ? 262144:131072)
        guard n>=8192,(2e6...510e6).contains(nominal) else {throw Failure.geometry}
        let skip=(x.count-n)/2
        var fft=ScopeDSP.FFT(atLeast:2*n)
        let size=fft.real.count
        var dc=0.0
        x.withUnsafeBufferPointer { vDSP_meanvD($0.baseAddress!+skip,1,&dc,vDSP_Length(n)) }
        for k in 0..<n {fft.real[k]=(x[skip+k]-dc)*FFTWindow.hann.weight(k,count:n)}
        try fft.transform()
        func power(_ k:Int)->Double {fft.real[k]*fft.real[k]+fft.imag[k]*fft.imag[k]}
        let spacing=(wholePage ? 2*groupHz:groupHz)/Double(size)
        let lo=max(2,Int(0.97*nominal/spacing)), hi=min(size/2-2,Int(1.03*nominal/spacing))
        guard lo+4<hi else {throw Failure.geometry}
        var k=lo
        for j in lo...hi where power(j)>power(k) {k=j}
        guard k>lo,k<hi,power(k)>0 else {throw Failure.weak}
        let a=log(max(power(k-1),1e-90)),b=log(power(k)),c=log(max(power(k+1),1e-90))
        guard a+c-2*b < -1e-8 else {throw Failure.ambiguous}
        let hz=(Double(k)+0.5*(a-c)/(a+c-2*b))*spacing
        guard hz.isFinite,abs(hz/nominal-1)<0.025 else {throw Failure.weak}
        return hz
    }

    private static func extrema(_ x:[Double]) -> (Double,Double) {
        var lo=0.0,hi=0.0
        vDSP_minvD(x,1,&lo,vDSP_Length(x.count))
        vDSP_maxvD(x,1,&hi,vDSP_Length(x.count))
        return (lo,hi)
    }

    /// Hann-windowed synchronous detection, with a separate unknown carrier
    /// phase for each short block. Never average unrelated absolute phases.
    /// A single weak tone may use a second grid offset by half a block.
    /// Each grid must independently pass the full-block stability tests.
    /// Two-input phase traces always use their original disjoint blocks.
    static func measure(_ lanes:[[Double]], near nominal:Double, raw:Bool=true, weakTone:Bool=false) throws -> Reading {
        guard lanes.count==2 || (!weakTone && lanes.count==4),(2e6...500e6).contains(nominal),
              let n=lanes.first?.count,(8*block...4_194_304).contains(n),
              lanes.allSatisfy({$0.count==n}) else {throw Failure.geometry}
        var means=[Double]()
        for x in lanes {
            try Task.checkCancellation()
            let (lo,hi)=extrema(x)
            guard lo >= -2048, hi <= 2048 else {throw Failure.geometry}
            if raw && (lo <= -512 || hi >= 511) {throw Failure.clipped}
            var m=0.0
            vDSP_meanvD(x,1,&m,vDSP_Length(n))
            guard m.isFinite else {throw Failure.geometry}
            means.append(m)
        }
        let hz=try carrier(lanes[0],nominal)
        let omega=tau*hz/groupHz
        let covered=n/block
        let grids=weakTone ? 2:1
        let count=(covered-1)*grids+1,hop=block/grids
        let at=(n-covered*block)/2
        var re=[Double](),im=[Double]()
        for j in 0..<block {
            let w=FFTWindow.hann.weight(j,count:block)*4/Double(block)
            let a=Double(j)*omega
            re.append(w*cos(a))
            im.append(-w*sin(a))
        }
        let vectors=lanes.map { x in
            x.withUnsafeBufferPointer { p in
                (0..<count).map { k in
                    let start=p.baseAddress!+at+k*hop
                    var a=0.0,b=0.0
                    vDSP_dotprD(start,1,re,1,&a,vDSP_Length(block))
                    vDSP_dotprD(start,1,im,1,&b,vDSP_Length(block))
                    return IQ(i:a,q:b)
                }
            }
        }
        let energy=vectors.map { $0.reduce(0){$0+$1.power} }
        let centers=stride(from:0,to:lanes.count,by:2).map { (means[$0]+means[$0+1])/2 }
        let amplitude=energy.map {sqrt($0/Double(count))}
        guard amplitude.allSatisfy({$0.isFinite && $0>0.25}) else {throw Failure.weak}
        // Reject a large spur or a carrier that appeared in only a few
        // acquisition windows. Also reject a different clock on one lane.
        // A high-amplitude or noisy block on one grid must not be
        // hidden by averaging it with the other grid.
        var acPower=[Double]()
        if weakTone && raw {
            for (j,x) in lanes.enumerated() {
                var power=0.0
                vDSP_measqvD(x,1,&power,vDSP_Length(n))
                acPower.append(power-means[j]*means[j])
            }
        }
        for g in 0..<grids {
            let indices=stride(from:g,to:count,by:grids)
            let points=Double(covered-g)
            for (j,z) in vectors.enumerated() {
                var progression=IQ.zero,weight=0.0
                let mean=(weakTone ? indices.reduce(0.0){$0+z[$1].power}:energy[j])/points
                guard mean>0.25*0.25 else {throw Failure.weak}
                if weakTone && raw {
                    guard acPower[j]>0,mean<=8*8,mean>=0.20*acPower[j] else {throw Failure.weak}
                }
                var strong=0
                for k in indices {
                    if z[k].power>0.25*mean {strong+=1}
                    if k==g {continue}
                    progression=progression+z[k-grids].cross(z[k])
                    weight+=sqrt(z[k-grids].power*z[k].power)
                }
                guard weight>0,progression.power>0.90*weight*weight,
                      abs(wrap(progression.angle-omega*Double(block)))<0.25,
                      strong*10>=9*(covered-g) else {throw Failure.unstable}
            }
        }
        var coherences=[Double]()
        func phase(_ a:Int,_ b:Int) throws -> Double {
            let c=(0..<count).reduce(IQ.zero){$0+vectors[a][$1].cross(vectors[b][$1])}
            var coherence=sqrt(c.power/(energy[a]*energy[b]))
            if weakTone {
                for g in 0..<grids {
                    var cross=IQ.zero,ea=0.0,eb=0.0
                    for k in stride(from:g,to:count,by:grids) {
                        let va=vectors[a][k],vb=vectors[b][k]
                        cross=cross+va.cross(vb)
                        ea+=va.power;eb+=vb.power
                    }
                    coherence=min(coherence,sqrt(cross.power/(ea*eb)))
                }
            }
            guard coherence>0.95 else {throw Failure.unstable}
            coherences.append(min(1,coherence))
            return c.angle
        }
        var pairs=[Pair](),angles=[Double]()
        for even in stride(from:0,to:lanes.count,by:2) {
            let odd=even+1
            let skew=wrap(try phase(even,odd)-omega/2)
            let p=Pair(oddMinusEvenCode:means[odd]-means[even],
                       oddOverEven:amplitude[odd]/amplitude[even],
                       skewPS:skew*groupPS/omega)
            guard p.valid else {throw Failure.mismatch}
            pairs.append(p)
            angles.append(skew)
        }
        var relative:Double?,drift:Double?,trace:PhaseTrace?
        if lanes.count==4 {
            let even=try phase(0,2),odd=try phase(1,3)
            let center=wrap(even+(angles[1]-angles[0])/2)
            guard abs(wrap(odd-center+(angles[0]-angles[1])/2))<0.02 else {throw Failure.unstable}
            relative=center
            func section(_ r:Range<Int>) -> Double {
                r.reduce(IQ.zero){$0+vectors[0][$1].cross(vectors[2][$1])}.angle
            }
            let shift=wrap(section((count-count/3)..<count)-section(0..<(count/3)))
            guard abs(shift)<0.08 else {throw Failure.unstable}
            drift=shift
            trace=PhaseTrace(vectors,count:count,at:at,hz:hz,even:even,odd:odd)
        }
        // Only count the unique time span, including for half-overlapping windows.
        return Reading(hz:hz,groups:n,blocks:covered,peaksCode:amplitude,commonCode:centers,pairs:pairs,
                       coherence:coherences,relativePhaseRad:relative,phaseDriftRad:drift,phaseTrace:trace)
    }

    /// Raw record origins need not occur at the same fraction of a coarse
    /// tick. Use the *signed* fine-time floor (it can borrow one group).
    /// Clock epochs are private to each card. Only differences from a
    /// same-binding reference acquisition are meaningful.
    struct Origin: Encodable, Equatable, Sendable {
        let senderGroup:Int
        let receiverGroup:Int
        let tickDelta:Int64

        func geometricPS(reference:Int64) throws -> Double {
            let (delta,overflow)=tickDelta.subtractingReportingOverflow(reference)
            guard !overflow,(-1...1).contains(delta),(-1...7).contains(senderGroup),
                  (-1...7).contains(receiverGroup) else {throw Failure.geometry}
            return Double(Int(delta)*8+receiverGroup-senderGroup)*groupPS
        }
    }

    struct Alignment: Encodable, Sendable {
        let clockEpoch:Int64
        let delayPS, calibrationHz, periodPS:Double
        let cycleBranch:Int
        let pairs:[Pair]

        func delay(at origin:Origin) throws -> Double {
            try origin.geometricPS(reference:clockEpoch)+delayPS
        }

        /// This is a phase reference, not a broadband absolute delay
        /// measurement. Branch zero chooses the shortest same-node shift.
        static func fit(_ same:[(Origin,Reading)],branch:Int=0) throws -> Self {
            guard same.count>=2,let base=same.first,(-8...8).contains(branch) else {throw Failure.geometry}
            let epoch=base.0.tickDelta
            let hz=same.reduce(0){$0+$1.1.hz}/Double(same.count)
            let phases=try same.map {origin,reading -> Double in
                guard reading.pairs.count==2,let angle=reading.relativePhaseRad,
                      abs(reading.hz/hz-1)<0.001 else {throw Failure.unstable}
                let offset=try origin.geometricPS(reference:epoch)
                return wrap(angle-offset*reading.hz*tau*1e-12)
            }
            let center=try meanAngle(phases)
            guard phases.allSatisfy({abs(wrap($0-center))<0.035}) else {throw Failure.unstable}
            let period=1e12/hz
            let shift=(center/tau+Double(branch))*period
            guard shift.isFinite,abs(shift)<400_000 else {throw Failure.invalidDelay}
            let p=try (0...1).map { k in try Pair.average(same.map{$0.1.pairs[k]}) }
            return Self(clockEpoch:epoch,delayPS:shift,calibrationHz:hz,periodPS:period,
                        cycleBranch:branch,pairs:p)
        }
    }

    /// An independently qualified fifth harmonic. This is a local
    /// differential response measurement. It cannot select clock timing.
    struct FifthHarmonic:Codable,Equatable,Sendable {
        static let supported=50e6...100e6
        let frequencyHz:Double
        let pairs:[Pair]

        static func compatible(_ primary:Pair,_ high:Pair)->Bool {
            primary.valid && high.valid && abs(log(primary.oddOverEven/high.oddOverEven))<0.04 &&
                abs(primary.skewPS-high.skewPS)<32
        }
        static func usable(_ high:Reading,baseHz:Double,primary:[Pair])->Bool {
            supported.contains(baseHz) && high.hz<=500e6 && abs(high.hz/(5*baseHz)-1)<0.0001 &&
            high.pairs.count==primary.count && high.peaksCode.count==2*primary.count &&
            high.peaksCode.allSatisfy({$0>=1}) && high.minCoherence>0.999 &&
            zip(primary,high.pairs).allSatisfy{compatible($0,$1)}
        }

        static func measure(_ x:[[Double]],base:Reading) throws -> Reading {
            guard supported.contains(base.hz),base.minCoherence>0.998,
                  base.peaksCode.allSatisfy({$0>=8}) else {throw Failure.weak}
            let high=try InterleaveDSP.measure(x,near:5*base.hz)
            guard usable(high,baseHz:base.hz,primary:base.pairs) else {throw Failure.unstable}
            return high
        }

        init(baseHz:Double,training:[Reading],primary:[Pair]) throws {
            guard !training.isEmpty,(1...2).contains(primary.count),
                  training.allSatisfy({Self.usable($0,baseHz:baseHz,primary:primary)}) else {throw Failure.weak}
            frequencyHz=training.reduce(0){$0+$1.hz}/Double(training.count)
            pairs=try primary.indices.map { i in
                let p=try Pair.average(training.map{$0.pairs[i]})
                guard training.allSatisfy({abs($0.pairs[i].skewPS-p.skewPS)<4 &&
                      abs(log($0.pairs[i].oddOverEven/p.oddOverEven))<0.01}) else {throw Failure.mismatch}
                return p
            }
        }

        func valid(baseHz:Double,primary:[Pair])->Bool {
            Self.supported.contains(baseHz) && frequencyHz<=500e6 && abs(frequencyHz/(5*baseHz)-1)<0.0001 &&
            pairs.count==primary.count && zip(primary,pairs).allSatisfy{Self.compatible($0,$1)}
        }
    }

    /// Interpolate each ADC at 1.25 GS/s *before* weaving the two columns.
    /// Optional second calibration point. It only describes the differential
    /// response of the ADC lanes. The oscillator and the common delay continue
    /// to use the fundamental, so a harmonic cannot select a delay branch.
    struct ThirdHarmonic:Codable,Equatable,Sendable {
        static let supported=50e6...166e6
        let fundamentalHz,frequencyHz:Double
        let fifth:FifthHarmonic?
        let pairs:[Pair]

        static func measure(_ x:[[Double]],base:Reading) throws -> Reading {
            guard supported.contains(base.hz),base.peaksCode.allSatisfy({$0>=8}),
                  base.minCoherence>0.998 else {throw Failure.weak}
            let high=try InterleaveDSP.measure(x,near:base.hz*3)
            guard abs(high.hz/(3*base.hz)-1)<0.0001,
                  high.peaksCode.allSatisfy({$0>=4}),high.minCoherence>0.998,
                  base.pairs.count==high.pairs.count,
                  zip(base.pairs,high.pairs).allSatisfy({a,b in
                      abs(log(a.oddOverEven/b.oddOverEven))<0.015 && abs(a.skewPS-b.skewPS)<5
                  }) else {throw Failure.unstable}
            return high
        }

        init(baseHz:Double,training:[Reading],primary:[Pair],fifthTraining:[Reading]?=nil) throws {
            guard Self.supported.contains(baseHz),!training.isEmpty,(1...2).contains(primary.count),
                  training.allSatisfy({abs($0.hz/(3*baseHz)-1)<0.0001 && $0.pairs.count==primary.count &&
                      $0.peaksCode.count==2*primary.count && $0.peaksCode.allSatisfy({$0>=4}) &&
                      $0.minCoherence>0.998}) else {throw Failure.weak}
            if let extra=fifthTraining {
                guard extra.count==training.count else {throw Failure.geometry}
                fifth=try FifthHarmonic(baseHz:baseHz,training:extra,primary:primary)
            } else {fifth=nil}
            fundamentalHz=baseHz
            frequencyHz=training.reduce(0){$0+$1.hz}/Double(training.count)
            pairs=try primary.indices.map { i in
                let next=try Pair.average(training.map{$0.pairs[i]})
                let base=primary[i]
                guard abs(log(next.oddOverEven/base.oddOverEven))<0.015,
                      abs(next.skewPS-base.skewPS)<5 else {throw Failure.mismatch}
                return next
            }
        }

        /// Minimum weighted-energy update. Preserve DC and the complex
        /// response at each preceding tone. The new target contributes
        /// just the last two rows of the real constraint system.
        private static func delta(_ taps:[Double],at frequencies:[Double],target:Pair,
                                  primary:Pair,side:Double,fraction:Double) throws -> [Double] {
            guard let hz=frequencies.last,frequencies.count==2 || frequencies.count==3 else {throw Failure.geometry}
            let shift=fraction+side*0.5*(target.skewPS-primary.skewPS)/groupPS
            let factor=pow(target.oddOverEven,side*0.5)
            let n=1+2*frequencies.count
            let a=hz*tau/groupHz
            var rhs=[Double](repeating:0,count:n)
            rhs[n-2]=factor*cos(shift*a)
            rhs[n-1]=factor*sin(shift*a)
            var basis=[[Double]](),weights=[Double]()
            var matrix=Array(repeating:[Double](repeating:0,count:n),count:n)
            for (i,c) in taps.enumerated() {
                let j=Double(i-radius),u=j*Double.pi/Double(radius)
                let w=max(0,0.42+0.50*cos(u)+0.08*cos(2*u))
                var row=[1.0]
                for f in frequencies {
                    let angle=j*(f*tau/groupHz)
                    row.append(cos(angle));row.append(sin(angle))
                }
                basis.append(row)
                weights.append(w)
                rhs[n-2]-=c*row[n-2]
                rhs[n-1]-=c*row[n-1]
                for r in 0..<n {
                    for k in 0..<n {matrix[r][k]+=w*row[r]*row[k]}
                }
            }
            for j in 0..<n {
                guard matrix[j][j]>1e-6 else {throw Failure.geometry}
                for i in (j+1)..<n {
                    let f=matrix[i][j]/matrix[j][j]
                    for k in j..<n {matrix[i][k]-=f*matrix[j][k]}
                    rhs[i]-=f*rhs[j]
                }
            }
            for i in (0..<n).reversed() {
                for j in (i+1)..<n {rhs[i]-=matrix[i][j]*rhs[j]}
                rhs[i]/=matrix[i][i]
            }
            return taps.indices.map {i in
                var value=0.0
                for k in 0..<n {value+=basis[i][k]*rhs[k]}
                return value*weights[i]
            }
        }

        func adjusted(_ taps:[Double],lane:Int,primary:Pair,side:Double,
                      fraction:Double) throws -> (taps:[Double],fifthShare:Double?) {
            guard pairs.indices.contains(lane),taps.count==2*radius+1 else {throw Failure.geometry}
            let low=try Self.delta(taps,at:[fundamentalHz,frequencyHz],target:pairs[lane],
                                   primary:primary,side:side,fraction:fraction)
            let result=zip(taps,low).map(+)
            guard low.reduce(0,{$0+abs($1)})<=0.05 else {throw Failure.mismatch}
            guard let fifth else {return (result,nil)}
            guard fifth.pairs.indices.contains(lane),FifthHarmonic.compatible(primary,fifth.pairs[lane])
            else {throw Failure.mismatch}
            let high=try Self.delta(result,at:[fundamentalHz,frequencyHz,fifth.frequencyHz],
                                    target:fifth.pairs[lane],primary:primary,side:side,fraction:fraction)

            // The feasible set along this line is an interval containing
            // zero. Limit only the extra update. Never increase the original
            // bound, and leave the fundamental and third harmonic unchanged.
            func within(_ share:Double)->Bool {
                low.indices.reduce(0){$0+abs(low[$1]+share*high[$1])}<=0.04999
            }
            var share=1.0
            if !within(share) {
                var lower=0.0,upper=1.0
                guard within(0) else {throw Failure.mismatch}
                for _ in 0..<44 {
                    let mid=(lower+upper)*0.5
                    if within(mid) {lower=mid} else {upper=mid}
                }
                share=lower
            }
            guard share>=0.75 else {throw Failure.mismatch}
            return (result.indices.map{result[$0]+high[$0]*share},share)
        }
    }

    /// A normalized, windowed-sinc FIR preserves DC. Never wrap, extrapolate,
    /// or convolve across a record boundary. Adjacent pages share the halo.
    /// Direct check on the woven 2.5 GS/s trace, independent of the
    /// odd/even fits. Pair each carrier bin with its reflected bin about
    /// fs/4. Averaging the complex cross products rejects unrelated noise.
    struct Spectrum: Encodable,Sendable {
        static let exponent=16
        static let size=1<<exponent
        private static let window:[Double]=(0..<size).map { n in
            let a=Double(n)*tau/Double(size-1)
            return 0.42-0.5*cos(a)+0.08*cos(2*a)
        }
        private static let energy=window.reduce(0){$0+$1*$1}
        let blocks:Int
        let peakCode,imageDBc:[Double]
        let phaseDeg,coherence:Double?

        private struct Bin {
            var power=0.0,real=0.0,imag=0.0
            mutating func add(_ r:Double,_ i:Double,_ mirrorR:Double,_ mirrorI:Double) {
                power+=r*r+i*i
                real+=r*mirrorR-i*mirrorI
                imag-=r*mirrorI+i*mirrorR
            }
            var image:Double {20*log10(max(1e-12,hypot(real,imag)/power))}
        }
        private struct Tone {
            let center:Int
            var a=Bin(),b=Bin()
            var real=0.0,imag=0.0
            mutating func collect(_ r:[Double],_ i:[Double],_ ar:[Double],_ ai:[Double],receiver:Bool) {
                for k in (center-3)...(center+3) {
                    let m=Spectrum.size/2-k
                    if receiver {
                        b.add(r[k],i[k],r[m],i[m])
                        real+=ar[k]*r[k]+ai[k]*i[k]
                        imag+=ar[k]*i[k]-ai[k]*r[k]
                    } else {a.add(r[k],i[k],r[m],i[m])}
                }
            }
            func value(blocks:Int,paired:Bool) throws -> Spectrum {
                let items=paired ? [a,b]:[a]
                let denominator=Double(blocks*Spectrum.size)*Spectrum.energy
                // The packed vDSP forward real transform doubles the DFT.
                let levels=items.map{sqrt($0.power/denominator)}
                let leak=items.map(\.image)
                guard levels.allSatisfy({$0.isFinite && $0>0.25}),leak.allSatisfy(\.isFinite)
                else {throw Failure.weak}
                var angle:Double?,strength:Double?
                if paired {
                    let coherence=hypot(real,imag)/sqrt(a.power*b.power)
                    guard coherence.isFinite,coherence>0.95 else {throw Failure.unstable}
                    angle=atan2(imag,real)*180 / .pi
                    strength=min(1,coherence)
                }
                return Spectrum(blocks:blocks,peakCode:levels,imageDBc:leak,phaseDeg:angle,coherence:strength)
            }
        }

        static func measure(_ samples:[[Double]],frequencies:[Double]) throws -> [Spectrum] {
            let half=size/2
            guard samples.count==2 || samples.count==4,
                  samples.allSatisfy({$0.count==samples[0].count}),
                  (1...3).contains(frequencies.count),frequencies.allSatisfy({(1.9e6...501e6).contains($0)})
            else {throw Failure.geometry}
            let blocks=samples[0].count/half
            var tones=frequencies.map{Tone(center:Int(($0*Double(size)/(groupHz*2)).rounded(.toNearestOrEven)))}
            guard blocks>=32,tones.allSatisfy({$0.center>4 && $0.center<half-4}),
                  let plan=vDSP_create_fftsetupD(vDSP_Length(exponent),FFTRadix(kFFTRadix2))
            else {throw Failure.geometry}
            defer {vDSP_destroy_fftsetupD(plan)}
            var r=Array(repeating:0.0,count:half),i=r,ar=r,ai=r
            for block in 0..<blocks {
                try Task.checkCancellation()
                let start=block*half
                for channel in 0..<(samples.count/2) {
                    // Pack even and odd columns without constructing another
                    // 5.28 million sample array. DC and Nyquist are excluded.
                    window.withUnsafeBufferPointer { w in
                        samples[2*channel].withUnsafeBufferPointer { a in
                            vDSP_vmulD(a.baseAddress!+start,1,w.baseAddress!,2,&r,1,vDSP_Length(half))
                        }
                        samples[2*channel+1].withUnsafeBufferPointer { a in
                            vDSP_vmulD(a.baseAddress!+start,1,w.baseAddress!+1,2,&i,1,vDSP_Length(half))
                        }
                    }
                    r.withUnsafeMutableBufferPointer { re in
                        i.withUnsafeMutableBufferPointer { im in
                            var z=DSPDoubleSplitComplex(realp:re.baseAddress!,imagp:im.baseAddress!)
                            vDSP_fft_zripD(plan,&z,1,vDSP_Length(exponent),FFTDirection(FFT_FORWARD))
                        }
                    }
                    for n in tones.indices {tones[n].collect(r,i,ar,ai,receiver:channel==1)}
                    if channel==0 && samples.count==4 {swap(&r,&ar);swap(&i,&ai)}
                }
            }
            return try tones.map{try $0.value(blocks:blocks,paired:samples.count==4)}
        }
    }

    struct Filter:Sendable {
        let start:Int
        let taps:[Double]
        let additive:Double
        let fifthShare:Double?

        init(pair:Pair,odd:Bool,delayPS:Double,third:ThirdHarmonic?=nil,lane:Int=0) throws {
            guard pair.valid,delayPS.isFinite,abs(delayPS)<500_000 else {throw Failure.invalidDelay}
            let side:Double=odd ? -1:1
            let factor=odd ? 1/sqrt(pair.oddOverEven):sqrt(pair.oddOverEven)
            additive=side*0.5*pair.oddMinusEvenCode*factor
            let target=(side*pair.skewPS/2-delayPS)/groupPS
            let mid=Int(target.rounded())
            let fraction=target-Double(mid)
            start=mid-radius
            var values=[Double]()
            for i in -radius...radius {
                let a=Double.pi*(Double(i)-fraction)
                let w=Double.pi*Double(i)/Double(radius)
                let window=0.42+0.50*cos(w)+0.08*cos(2*w)
                let sinc=abs(a)<1e-14 ? 1:sin(a)/a
                values.append(window*sinc)
            }
            let gain=factor/values.reduce(0,+)
            let base=values.map{$0*gain}
            if let third {
                let fitted=try third.adjusted(base,lane:lane,primary:pair,side:side,fraction:fraction)
                taps=fitted.taps;fifthShare=fitted.fifthShare
            } else {taps=base;fifthShare=nil}
        }

        func valid(_ count:Int) -> Range<Int> {
            let first=max(0,-start)
            return first..<max(first,min(count,count-start-taps.count+1))
        }

        func run(_ x:[Double],_ range:Range<Int>,commonZero:Double) throws -> [Double] {
            let allowed=valid(x.count)
            guard !range.isEmpty,range.lowerBound>=allowed.lowerBound,range.upperBound<=allowed.upperBound,
                  commonZero.isFinite else {throw Failure.geometry}
            var result=[Double](repeating:0,count:range.count)
            x.withUnsafeBufferPointer { p in
                // Positive stride is correlation. Tap j samples x[k+start+j].
                vDSP_convD(p.baseAddress!+(range.lowerBound+start),1,taps,1,&result,1,
                           vDSP_Length(range.count),vDSP_Length(taps.count))
            }
            var offset=additive+commonZero*(1-taps.reduce(0,+))
            vDSP_vsaddD(result,1,&offset,&result,1,vDSP_Length(range.count))
            return result
        }
    }

    struct Transform:Sendable {
        let filters:[Filter]
        init(pairs:[Pair],delayPS:Double,third:ThirdHarmonic?=nil) throws {
            guard third==nil || third?.pairs.count==pairs.count else {throw Failure.geometry}
            if let third,let fifth=third.fifth,!fifth.valid(baseHz:third.fundamentalHz,primary:pairs) {throw Failure.geometry}
            guard pairs.count==2 || (pairs.count==1 && delayPS==0) else {throw Failure.geometry}
            var list=[Filter]()
            for (i,p) in pairs.enumerated() {
                for odd in [false,true] {
                    list.append(try Filter(pair:p,odd:odd,delayPS:i==0 ? 0:delayPS,third:third,lane:i))
                }
            }
            filters=list
        }

        func valid(_ count:Int)->Range<Int> {
            filters.reduce(0..<max(0,count)) { $0.clamped(to:$1.valid(count)) }
        }

        /// Smallest shared input interval that contains the output indices
        /// and every lane's complete FIR support. Include the integer part
        /// of the B delay, even if its taps span a different page.
        func inputRange(for range:Range<Int>,count:Int) throws -> Range<Int> {
            guard !range.isEmpty,valid(count).clamped(to:range)==range else {throw Failure.geometry}
            var lo=range.lowerBound,hi=range.upperBound
            for filter in filters {
                lo=min(lo,range.lowerBound+filter.start)
                hi=max(hi,range.upperBound+filter.start+filter.taps.count-1)
            }
            guard lo>=0,hi<=count else {throw Failure.geometry}
            return lo..<hi
        }

        func apply(_ lanes:[[Double]],range:Range<Int>,centers:[Double]) throws -> [[Double]] {
            guard lanes.count==filters.count,centers.count*2==lanes.count,
                  let n=lanes.first?.count,lanes.allSatisfy({$0.count==n}),!range.isEmpty,
                  valid(n).clamped(to:range)==range else {throw Failure.geometry}
            return try filters.indices.map { i in
                try Task.checkCancellation()
                return try filters[i].run(lanes[i],range,commonZero:centers[i/2])
            }
        }
    }
}
