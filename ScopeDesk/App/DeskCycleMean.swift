import Foundation

/// A diagnostic for one steady periodic component of a corrected full-rate
/// page. It never supplies samples to a capture, a clock fit, or an ADC fit.
struct DeskCycleMean:Sendable {
    private typealias DSP=InterleaveDSP
    private typealias IQ=DSP.IQ
    private static let sampleHz=2.5e9
    private static let blocks=16
    static let searchHz=2e6...500e6
    static var weak:ScopeError {ScopeError(L("No stable common tone near the selected frequency. Check the page and frequency. Single events cannot be cycle averaged."))}
    struct Trace:Sendable {
        let name:String
        let mean,peak,phaseSpanDeg:Double
        let values,scatter:[Double]
    }
    let frequencyHz:Double
    let cycles:Int
    let samples:Range<Int>
    let timesPS:[Double]
    let counts:[Int]
    let traces:[Trace]
    let phaseDeg:Double?
    let display:ScopeFrame.FIRDisplay
    let simulated:Bool
    var periodPS:Double {1e12/frequencyHz}

    static func accepts(_ frame:ScopeFrame)->Bool {
        guard let label=frame.metadata.details["firDisplay"],
              let axis=ScopeFrame.FIRDisplay(rawValue:label),
              axis.accepts(frame.channels,simulated:frame.metadata.details["simulated"]=="true"),
              frame.nominalClock,frame.intervalS==4e-10,frame.unit==axis.unit,
              let t=frame.startS,t.isFinite,abs(t)<=0.01,
              (131072...262144).contains(frame.count) else {return false}
        return true
    }

    private struct Observation {
        let mean:IQ
        let drift:Double
        let phaseSpan:Double
    }

    /// Assess the tone in independent portions of this page. Refine the
    /// windowed FFT estimate using residual phase versus sample index.
    private static func detect(_ x:[Double],dc:Double,rms:Double,hz:Double,final:Bool) throws -> Observation {
        let width=x.count/blocks
        let step=hz*DSP.tau/sampleHz
        var vectors=[IQ]()
        for j in 0..<blocks {
            try Task.checkCancellation()
            var a=0.0,b=0.0
            for k in 0..<width {
                let i=j*width+k
                let z=(x[i]-dc)*(1.0-cos(Double(k)*DSP.tau/Double(width)))
                let p=step*Double(i)
                a+=z*cos(p)
                b-=z*sin(p)
            }
            vectors.append(IQ(i:2*a/Double(width),q:2*b/Double(width)))
        }
        let sum=vectors.reduce(.zero,+),n=Double(blocks)
        let carrier=IQ(i:sum.i/n,q:sum.q/n)
        let mag=sqrt(carrier.power)
        guard mag.isFinite,mag>=0.15*rms,mag>0 else {throw weak}
        var residual=0.0,denominator=0.0,numerator=0.0
        var lo=Double.infinity,hi = -Double.infinity
        for (k,v) in vectors.enumerated() {
            let error=carrier.cross(v).angle
            let t=(Double(k)-(n-1)/2)*Double(width)
            numerator+=t*error
            denominator+=t*t
            residual+=(v.i-carrier.i)*(v.i-carrier.i)+(v.q-carrier.q)*(v.q-carrier.q)
            lo=min(lo,error);hi=max(hi,error)
            guard v.power>0.25*carrier.power,v.power<2.25*carrier.power else {throw weak}
        }
        let drift=numerator/denominator*sampleHz/DSP.tau
        guard hi-lo<(final ? 0.30:0.85),
              residual<carrier.power*n*(final ? 0.025:0.09) else {throw weak}
        return Observation(mean:carrier,drift:drift,phaseSpan:(hi-lo)*360/DSP.tau)
    }

    static func measure(_ frame:ScopeFrame,near nominal:Double) throws -> Self {
        guard accepts(frame),searchHz.contains(nominal),let t0=frame.startS,
              let axis=ScopeFrame.FIRDisplay(rawValue:frame.metadata.details["firDisplay"] ?? "") else {throw weak}
        let count=frame.count,scale=Double(count)/sampleHz
        var candidates=[Double]()
        var columns=[[Double]](),levels=[Double](),noise=[Double]()
        for name in frame.channels {
            try Task.checkCancellation()
            guard let x=frame.values[name],x.count==count,x.allSatisfy({abs($0)<1e7}) else {throw weak}
            let dc=x.reduce(0,+)/Double(count)
            let rms=sqrt(x.reduce(0){$0+($1-dc)*($1-dc)}/Double(count))
            guard rms>1e-10 else {throw weak}
            let hz:Double
            do {hz=try DSP.carrier(x,nominal,wholePage:true)}
            catch {throw weak}
            let first=try detect(x,dc:dc,rms:rms,hz:hz,final:false)
            candidates.append(hz+first.drift)
            columns.append(x)
            levels.append(dc)
            noise.append(rms)
        }
        let f=candidates.reduce(0,+)/Double(candidates.count)
        guard abs(f/nominal-1)<0.025,candidates.allSatisfy({abs($0-f)*scale<0.018}) else {throw weak}
        var tones=[Observation]()
        for k in columns.indices {
            let tone=try detect(columns[k],dc:levels[k],rms:noise[k],hz:f,final:true)
            guard abs(tone.drift)*scale<0.02 else {throw weak}
            tones.append(tone)
        }
        let difference=tones.count==2 ? tones[0].mean.cross(tones[1].mean).angle*360/DSP.tau:nil

        // Use only full periods referenced to the page's nominal t = 0.
        // Bin real timestamps. Store the measured centroid in each bin,
        // including when an exact integer number of samples fits a period.
        let offset=t0*f,step=f/sampleHz,first=ceil(offset),end=floor(offset+Double(count)*step)
        let cycles=Int(end-first)
        let lo=Int(ceil((first-offset)/step)),hi=Int(ceil((end-offset)/step))
        guard cycles>=96,lo>=0,lo<hi,hi<=count else {throw weak}
        let bins=min(128,max(4,Int(floor(1/step))))
        var counts=[Int](repeating:0,count:bins)
        var time=[Double](repeating:0,count:bins)
        var means=columns.map{_ in [Double](repeating:0,count:bins)},m2=means
        for j in lo..<hi {
            let epoch=offset+Double(j)*step
            let phase=epoch-floor(epoch)
            let b=Int(phase*Double(bins))
            counts[b]+=1
            time[b]+=phase
            for k in columns.indices {
                let value=columns[k][j]
                let delta=value-means[k][b]
                means[k][b]+=delta/Double(counts[b])
                m2[k][b]+=delta*(value-means[k][b])
            }
        }
        guard counts.allSatisfy({$0>=max(16,(hi-lo)/bins/4)}) else {throw weak}
        let centers=time.indices.map {time[$0]/Double(counts[$0])*1e12/f}
        var traces=[Trace]()
        for k in columns.indices {
            let scatter=counts.indices.map{sqrt(max(0,m2[k][$0])/Double(counts[$0]))}
            let dc=columns[k][lo..<hi].reduce(0,+)/Double(hi-lo)
            traces.append(Trace(name:frame.channels[k],mean:dc,peak:sqrt(tones[k].mean.power),
                                phaseSpanDeg:tones[k].phaseSpan,values:means[k],scatter:scatter))
        }
        return Self(frequencyHz:f,cycles:cycles,samples:lo..<hi,timesPS:centers,counts:counts,traces:traces,
                    phaseDeg:difference,display:axis,simulated:frame.metadata.details["simulated"]=="true")
    }

    /// Separate headings keep the phase-domain average out of raw readers.
    func csv()->Data {
        let label=display.rawValue+(simulated ? "-sim":"")
        var fields=["nominal_frequency_hz","cycles","time_within_period_ps","samples"]
        for t in traces {
            fields += [t.name+"_mean_"+label,t.name+"_ac_mean_"+label,t.name+"_std_"+label]
        }
        var csv=fields.joined(separator:",")+"\n"
        for b in counts.indices {
            var line=[String(frequencyHz),String(cycles),String(timesPS[b]),String(counts[b])]
            for t in traces {
                line += [String(t.values[b]),String(t.values[b]-t.mean),String(t.scatter[b])]
            }
            csv+=line.joined(separator:",")+"\n"
        }
        return Data(csv.utf8)
    }
}
