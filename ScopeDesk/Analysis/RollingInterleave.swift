import Foundation

/// Preview for ONE known, steady sinusoid in a decimated 02/13 window.
/// A real tone at fs/2 - f is indistinguishable from an ADC image. Never
/// infer the user's signal model or install this fit as a board trim.
enum RollingInterleave {
    typealias IQ=InterleaveDSP.IQ
    private typealias Tone=LiveInterleave.Tone
    static let count=4096
    enum Failure: Error, Sendable, Equatable {
        case window, clipped, carrier, unstable, noBenefit
    }
    struct Overlay:Sendable {
        let frequencyHz,oddOverEven,phaseDegrees:Double
        let before,after:Double // held-out mirror amplitude, peak ADC codes
        let codes:[Double]
        var reductionDB:Double {20*log10(before/max(1e-10,after))}
    }

    /// Tone's frequency parameter is expressed in units of a 1.25 GHz
    /// lane. Convert only the dimensionless ratio, never its ADC skew.
    private static func amplitudes(_ fit:Tone,_ w:Double) -> (carrier:IQ,image:IQ) {
        let a=fit.even,b=IQ.unit(w).cross(fit.odd)
        return (IQ(i:(a.i+b.i)/2,q:(a.q+b.q)/2),IQ(i:(a.i-b.i)/2,q:(a.q-b.q)/2))
    }

    static func preview(_ samples:[Int16],firstSample:UInt64,sampleHz:Double) throws -> Overlay {
        guard samples.count==count,(1e6...2.5e9/15).contains(sampleHz),
              firstSample<=UInt64.max-UInt64(count) else {throw Failure.window}
        var x=[Double](),y=[Double]()
        x.reserveCapacity(count/2);y.reserveCapacity(count/2)
        for j in stride(from:0,to:count,by:2) {
            let a=Double(samples[j]),b=Double(samples[j+1])
            guard abs(a)<508,abs(b)<508 else {throw Failure.clipped}
            x.append(a);y.append(b)
        }
        try Task.checkCancellation()
        let half=count/4,train=0..<half,hold=half..<2*half
        guard let peak=try? LiveInterleave.frequency(x,half),peak<=0.38*InterleaveDSP.groupHz,
              let initial=try? Tone(x,y,train,peak),initial.level>=24 else {throw Failure.carrier}
        // Refine the Hann estimate using only the two training quarters.
        // The phase increment is over 'half' individual samples.
        let w0=Double.pi*peak/InterleaveDSP.groupHz
        guard let a=try? Tone(x,y,0..<(half/2),peak),
              let b=try? Tone(x,y,(half/2)..<half,peak) else {throw Failure.unstable}
        let phase=(a.even.cross(b.even)+a.odd.cross(b.odd)).angle
        let drift=InterleaveDSP.wrap(phase-w0*Double(half))
        guard abs(drift)<0.05 else {throw Failure.unstable}
        let w=w0+drift/Double(half)
        let normalized=w/Double.pi*InterleaveDSP.groupHz
        let hz=w/InterleaveDSP.tau*sampleHz
        guard let p=try? Tone(x,y,train,normalized),
              let q=try? Tone(x,y,hold,normalized) else {throw Failure.unstable}
        for t in [p,q] {
            let phaseError=t.pair.skewPS*2*w/InterleaveDSP.groupPS
            guard t.level>=24,t.residualRMS<=min(2.5,t.level*0.035),
                  abs(log(t.pair.oddOverEven))<0.09,
                  abs(phaseError)<=0.003+InterleaveDSP.tau*hz*100e-12
            else {throw Failure.unstable}
        }
        let basis=amplitudes(p,w),original=amplitudes(q,w)
        let temporal=basis.carrier.cross(original.carrier)
        guard abs(p.center-q.center)<0.5,abs(p.pair.oddMinusEvenCode-q.pair.oddMinusEvenCode)<0.35,
              abs(log(p.level/q.level))<0.01,
              abs(InterleaveDSP.wrap(temporal.angle-w*Double(2*half)))<0.025 else {throw Failure.unstable}
        let threshold=max(0.18,8*max(p.residualRMS,q.residualRMS)/sqrt(Double(half)))
        let before=sqrt(original.image.power)
        guard min(sqrt(basis.image.power),before)>=threshold else {throw Failure.noBenefit}

        try Task.checkCancellation()
        // Subtract only the alternating phasor inferred on training data.
        // Retain both DC terms, all other bins and the measured noise.
        var codes=[Double]()
        codes.reserveCapacity(count)
        for j in 0..<count {
            let angle=Double(j)*w
            let image=basis.image.i*cos(angle)-basis.image.q*sin(angle)
            let value=Double(samples[j])+(j.isMultiple(of:2) ? -image:image)
            guard abs(value)<508 else {throw Failure.clipped}
            codes.append(value)
            if j.isMultiple(of:2) {x[j/2]=value} else {y[j/2]=value}
        }
        guard let test=try? Tone(x,y,hold,normalized) else {throw Failure.noBenefit}
        let result=amplitudes(test,w),after=sqrt(result.image.power)
        guard after<0.30*before,
              abs(log(result.carrier.power/original.carrier.power))<0.002,
              abs(result.carrier.cross(original.carrier).angle)<0.001 else {throw Failure.noBenefit}
        // The displayed slice can start on the second sample of a group.
        // Report signs relative to absolute stream parity, not screen X.
        let reversed = !firstSample.isMultiple(of:2)
        let degrees=p.pair.skewPS*2*w/InterleaveDSP.groupPS*180/Double.pi
        return Overlay(frequencyHz:hz,oddOverEven:reversed ? 1/p.pair.oddOverEven:p.pair.oddOverEven,
                       phaseDegrees:reversed ? -degrees:degrees,before:before,after:after,codes:codes)
    }
}
