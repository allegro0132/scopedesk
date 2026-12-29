import Foundation

/// Diagnostic only. Physical core order, FIFO order and odd/even DMA order
/// are distinct. Estimate the sign of the FIFO step on separate short shots.
/// No guessed lane order or frequency is ever committed to calibration.
struct ADCBalance:Sendable,Encodable {
    typealias IQ=InterleaveDSP.IQ
    typealias Shots=[[Double]]
    struct Reference:Sendable,Encodable {
        let frequencyMHz,ratio,phaseResidualPS:Double
        let step:Int
    }
    struct Group:Sendable,Encodable {
        let frequencyMHz,ratio,phaseResidualPS,coherence,phaseConcentration:Double
        let minFundamentalFraction,minimumPeakCode,maximumPeakCode:Double
    }
    struct Pair:Sendable,Encodable {
        let channel:Int
        let fifoPositions,dmaPositions:[Int]
        let groups:[Group]
        let dmaOddOverEven,dmaOddMinusEvenPS:Double?
        var stable:Bool {dmaOddOverEven != nil && dmaOddMinusEvenPS != nil}
    }
    enum State:String,Sendable,Encodable {
        case absent, clipped, mapMissing, inconsistent, repeatable
    }
    let id:FleetBinding
    let state:State
    let channels:[Pair]
    let trimsApplied=false
    let calibrationVerified=false
    static let shots=256

    private static func center(_ raw:[Double])->[Double] {
        let dc=raw.reduce(0,+)/Double(raw.count)
        return raw.map {$0-dc}
    }
    private static func dot(_ a:[Double],_ b:[Double])->Double {
        var sum=0.0
        for j in 0..<24 {sum+=a[j]*b[j]}
        return sum
    }
    /// Separate phase and DC for each 24-code snapshot. A burst is not
    /// a long waveform. The six-column fit projects away H3 and H2 before
    /// measuring the carrier. The small one-tone fit tests spectral purity.
    private struct Basis {
        let vectors:[[Double]]
        let co,si:[Double]
        init(_ mhz:Double,harmonics:Bool) {
            let omega=2*Double.pi*mhz/1250
            var q=[[Double]](),dual=[[Double]]()
            for h in stride(from:harmonics ? 3:1,through:1,by:-1) {
                let angles=(0..<24).map {(Double($0)-11.5)*omega*Double(h)}
                for values in [angles.map {cos($0)},angles.map {sin($0)}] {
                    var v=center(values)
                    for r in q {
                        let scale=dot(r,v)
                        for k in 0..<24 {v[k]-=scale*r[k]}
                    }
                    // Only the bounded frequency grids below are used.
                    let power=dot(v,v),length=sqrt(power)
                    q.append(v.map {$0/length})
                    if h==1 {dual.append(v.map {$0/power})}
                }
            }
            vectors=q;co=dual[0];si=dual[1]
        }
        func phasor(_ x:[Double])->IQ {IQ(i:dot(x,co),q: -dot(x,si))}
        func power(_ x:[Double])->Double {
            vectors.reduce(0.0) {sum,v in let a=dot(v,x);return sum+a*a}
        }
    }
    private static func carrier(_ rows:Shots,extended:Bool)->Double {
        // A common frequency, fitted to the sum of all independent
        // projections. Cache the 24 × 24 matrix before the fine search.
        var gram=Array(repeating:0.0,count:24*24)
        for row in rows {
            for i in 0..<24 {for j in 0...i {gram[24*i+j]+=row[i]*row[j]}}
        }
        func score(_ f:Double)->Double {
            var power=0.0
            for q in Basis(f,harmonics:extended).vectors {
                for i in 0..<24 {
                    var p=0.0
                    for j in 0..<i {p+=q[j]*gram[i*24+j]}
                    power+=q[i]*(2*p+q[i]*gram[i*24+i])
                }
            }
            return power
        }
        func best(_ limits:ClosedRange<Int>,_ scale:Double)->Int {
            var found=limits.lowerBound,maximum = -Double.infinity
            for j in limits {
                let value=score(Double(j)/scale)
                if value>maximum {maximum=value;found=j}
            }
            return found
        }
        if !extended {
            let peak=best(280...500,2)*50
            return Double(best(max(14000,peak-25)...min(25000,peak+25),100))/100
        }
        let peak=Double(best(378...396,2))/2
        var lo=peak-0.5,hi=peak+0.5
        for _ in 0..<29 {
            let d=(hi-lo)/3
            if score(lo+d)<score(hi-d) {lo+=d} else {hi-=d}
        }
        return (lo+hi)/2
    }

    private static func reference(_ tone:ADCTone,_ u:Int,_ v:Int)->Reference? {
        let signal=tone.frames[2...5]
        let x=signal.map {center($0.samples(slot:u))}
        let y=signal.map {center($0.samples(slot:v))}
        let f=carrier(Array(x.prefix(2)+y.prefix(2)),extended:false)
        let hold=carrier(Array(x.suffix(2)+y.suffix(2)),extended:false)
        guard abs(f-193.7)<=3,abs(hold-f)<=1 else {return nil}
        let basis=Basis(f,harmonics:false)
        var ratios=[IQ]()
        for j in 0..<4 {
            let a=basis.phasor(x[j]),b=basis.phasor(y[j])
            guard min(a.power,b.power)>0,basis.power(x[j])>=0.95*dot(x[j],x[j]),
                  basis.power(y[j])>=0.95*dot(y[j],y[j]) else {return nil}
            let r=a.cross(b)
            ratios.append(IQ(i:r.i/a.power,q:r.q/a.power))
        }
        let step=(ratios[0]+ratios[1]).angle>=0 ? 1 : -1
        let offset=Double(step)*InterleaveDSP.tau*f/2500
        let residuals=ratios.map {InterleaveDSP.wrap($0.angle-offset)*1e6/(InterleaveDSP.tau*f)}
        let gains=ratios.map {sqrt($0.power)}
        let ps=(residuals[0]+residuals[1])/2,gain=(gains[0]+gains[1])/2
        guard gains.allSatisfy({(0.8...1.2).contains($0) && abs($0-gain)<=0.04}),
              residuals.allSatisfy({abs($0)<=100 && abs($0-ps)<=30}) else {return nil}
        return Reference(frequencyMHz:f,ratio:gain,phaseResidualPS:ps,step:step)
    }

    private static func group(_ x:Shots,_ y:Shots,_ step:Int)->Group? {
        let all=x+y
        guard all.allSatisfy({dot($0,$0)>=24*16*16}) else {return nil}
        let f=carrier(all,extended:true)
        guard abs(f-193.7)<=3 else {return nil}
        let model=Basis(f,harmonics:true),pure=Basis(f,harmonics:false)
        var aa=0.0,bb=0.0,ab=IQ.zero
        var low=Double.infinity,high=0.0,fraction=1.0
        var harmonic=Array(repeating:IQ.zero,count:4)
        for j in 0..<shots {
            let a=model.phasor(x[j]),b=model.phasor(y[j])
            let u=sqrt(a.power),v=sqrt(b.power)
            guard min(u,v)>=16 else {return nil}
            aa+=a.power;bb+=b.power;ab=ab+a.cross(b)
            low=min(low,u,v);high=max(high,u,v)
            for k in 0..<4 {harmonic[k]=harmonic[k]+IQ.unit(Double(k+1)*a.angle)}
            for row in [x[j],y[j]] {fraction=min(fraction,pure.power(row)/dot(row,row))}
        }
        let cross=sqrt(ab.power),coherence=cross/sqrt(aa*bb)
        let concentration=sqrt(harmonic.map(\.power).max() ?? 0)/Double(shots)
        guard low>=0.7*high,fraction>=0.90,coherence>=0.995,concentration<=0.65 else {return nil}
        // Total least squares, as both members carry quantization noise.
        let ratio=(hypot(aa-bb,2*cross)+bb-aa)/(2*cross)
        let error=InterleaveDSP.wrap(ab.angle-Double(step)*InterleaveDSP.tau*f/2500)
        let residual=error*1e6/(InterleaveDSP.tau*f)
        guard (0.8...1.2).contains(ratio),abs(residual)<=100 else {return nil}
        return Group(frequencyMHz:f,ratio:ratio,phaseResidualPS:residual,
                     coherence:coherence,phaseConcentration:concentration,
                     minFundamentalFraction:fraction,minimumPeakCode:low,maximumPeakCode:high)
    }

    static func estimate(_ channel:Int,_ x:Shots,_ y:Shots,reference:Reference,
                         fifo:[Int],dma:[Int])throws->Pair {
        guard (0...1).contains(channel),Set(dma)==Set([2*channel,2*channel+1]),dma.count==2,
              Set(fifo).count==2,fifo.count==2,fifo.allSatisfy({(0...3).contains($0)}),
              [-1,1].contains(reference.step),x.count==shots*4,y.count==shots*4,
              (x+y).allSatisfy({$0.count==24 && $0.allSatisfy({abs($0)<1024})})
        else {throw ADCBurst.invalid}
        var groups=[Group]()
        func result(_ ratio:Double?=nil,_ delay:Double?=nil)->Pair {
            Pair(channel:channel,fifoPositions:fifo,dmaPositions:dma,groups:groups,
                 dmaOddOverEven:ratio,dmaOddMinusEvenPS:delay)
        }
        for first in stride(from:0,to:shots*4,by:shots) {
            try Task.checkCancellation()
            let r=first..<(first+shots)
            guard let q=group(Array(x[r]),Array(y[r]),reference.step) else {return result()}
            groups.append(q)
        }
        let fs=groups.map(\.frequencyMHz)
        let ratio=(groups[0].ratio+groups[1].ratio)/2
        let ps=(groups[0].phaseResidualPS+groups[1].phaseResidualPS)/2
        guard let lo=fs.min(),let hi=fs.max(),hi-lo<=0.1,
              abs(fs.reduce(0,+)/4-reference.frequencyMHz)<=1,
              abs(ratio-reference.ratio)<=0.025,abs(ps-reference.phaseResidualPS)<=25,
              groups.allSatisfy({abs($0.ratio-ratio)<=0.002 && abs($0.phaseResidualPS-ps)<=2})
        else {return result()}
        return dma[1].isMultiple(of:2) ? result(1/ratio,-ps):result(ratio,ps)
    }

    /// Short and extended frames have already passed the signed decoder,
    /// including page order, release, PCI state and calibration table checks.
    static func screen(_ survey:ADCSurvey)throws -> State? {
        let tone=survey.screen
        guard tone.allSlotsCandidate else {
            guard survey.burst==nil else {throw ADCBurst.invalid}
            return .absent
        }
        guard let b=survey.burst,b.envelope.id==tone.id,b.envelope.tableSHA256==tone.tableSHA256,
              b.envelope.round==tone.round+1,b.envelope.afterOrdinal==tone.afterOrdinal,
              b.pages.count==PXIeACBurstPages else {throw ADCBurst.invalid}
        guard b.envelope.allSlotsCandidate else {return .inconsistent}
        for page in b.pages {
            for frame in page.frames {
                if frame.raw.contains(where:{let c=$0&1023;return c==512 || c==511}) {return .clipped}
            }
        }
        return nil
    }

    /// Only evaluate published readiness, never probe a device from the UI.
    static func supported(_ p:[String:Int])->Bool {
        let previous=p["ToneRound"] ?? 0,ordinal=p["LiveRefOrdinal"] ?? 0
        return p["ToneProtocol"]==PXIeToneVersion && p["ACBurstProtocol"]==PXIeACBurstVersion &&
            p["ADCMapProtocol"]==PXIeADCMapVersion && p["PCICommand"]==0 &&
            (p["ToneInFlight"] ?? 0)==0 && (p["ADCMapInFlight"] ?? 0)==0 &&
            (p["LiveRefInFlight"] ?? 0)==0 && (0..<(Int(UInt32.max)-1)).contains(previous) &&
            (previous==0 || p["ToneOK"]==1 && p["ToneRestored"]==1) &&
            (0...(Int(UInt32.max)-PXIeADCMapSteps)).contains(ordinal) &&
            (p["LiveRefVerifiedThrough"] ?? 0)==ordinal
    }

    static func inspect(_ survey:ADCSurvey,stopped:()->Bool,
                        acquire:(ADCBurst)throws->ADCMap?)throws->Self? {
        if stopped() {return nil}
        if let reason=try screen(survey) {return Self(survey.screen.id,reason)}
        guard let burst=survey.burst else {throw ADCBurst.invalid}
        guard !stopped(),let map=try acquire(burst),!stopped() else {return nil}
        return try Self(survey,map)
    }

    private init(_ binding:FleetBinding,_ reason:State) {
        id=binding
        state=reason
        channels=[]
    }
    init(_ survey:ADCSurvey,_ map:ADCMap)throws {
        let tone=survey.screen
        guard tone.id==map.id,tone.tableSHA256==map.tableSHA256,
              let ordinal=map.measurements.first?.receipt.ordinal,ordinal>tone.afterOrdinal
        else {throw ADCMap.invalid}
        id=tone.id
        if let reason=try Self.screen(survey) {state=reason;channels=[];return}
        guard map.identified,let b=survey.burst else {state = .mapMissing;channels=[];return}
        let frames=b.pages.flatMap(\.frames)
        var results=[Pair]()
        for ch in 0...1 {
            let core=map.positions[2*ch...2*ch+1]
            let fifo=core.compactMap {$0.fifo?.position},dma=core.compactMap {$0.dma?.position}
            guard fifo.count==2,dma.count==2 else {throw ADCMap.invalid}
            let u=fifo[0],v=fifo[1]
            guard let ref=Self.reference(tone,u,v),let again=Self.reference(b.envelope,u,v),
                  ref.step==again.step else {state = .inconsistent;channels=[];return}
            let x=frames.map {Self.center($0.samples(slot:u))}
            let y=frames.map {Self.center($0.samples(slot:v))}
            results.append(try Self.estimate(ch,x,y,reference:ref,fifo:fifo,dma:dma))
        }
        channels=results
        state=results.allSatisfy(\.stable) ? .repeatable:.inconsistent
    }
}
