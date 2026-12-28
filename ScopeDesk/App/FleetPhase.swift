import Foundation
import Accelerate

/// A measured delay on one recording's nominal sample grid. Gain, DC,
/// sample clock phase and cable delay cannot be separated by this test.
/// A positive delay means that the peer signal arrived later. To display
/// time i we evaluate the peer at i+delay, without extrapolating the edges.
enum FleetPhase {
    static let search=32, radius=16, count=4096
    static let guardSamples=search+radius
    static let width=count+2*guardSamples

    enum Failure:Error,Equatable {
        case signal, ambiguous, coherence, drift, extent
    }
    struct Window {
        let reference:[Double]
        let peer:[Double]
    }
    struct Fit:Encodable,Sendable {
        let samples:Double
        let delays:[Double]
        let holdoutResidual:Double
        let minimumCorrelation:Double
        let originalCorrelation:Double
    }

    static func corrected(_ data:[Double],delay:Double) throws -> [Double] {
        guard delay.isFinite,abs(delay)<=Double(search),data.count>guardSamples*2 else {throw Failure.extent}
        let center=Int(delay.rounded()),fraction=delay-Double(center)
        let start=guardSamples+center,n=data.count-2*guardSamples
        if abs(fraction)<1e-12 {return Array(data[start..<(start+n)])}
        // A symmetric window about the requested fractional sample gives
        // both halves of the delay range the same numerical response.
        var taps=(-radius...radius).map { k -> Double in
            let x=Double(k)-fraction
            let a=Double.pi*x/Double(radius+1)
            return sin(.pi*x)/(.pi*x)*(0.42+0.5*cos(a)+0.08*cos(2*a))
        }
        let dc=taps.reduce(0,+)
        for i in taps.indices {taps[i] /= dc}
        var out=[Double](repeating:0,count:n)
        data.withUnsafeBufferPointer {values in
            vDSP_desampD(values.baseAddress!+start-radius,1,taps,&out,vDSP_Length(n),vDSP_Length(taps.count))
        }
        return out
    }

    private struct Reference {
        let trace:[Double]
        let norm:Double

        init(_ raw:[Double]) throws {
            guard raw.count==width, raw.allSatisfy({$0.isFinite && abs($0)<511}) else {throw Failure.signal}
            let slice=raw[guardSamples..<(guardSamples+count)]
            let mean=slice.reduce(0,+)/Double(count)
            let x=slice.map {$0-mean}
            var power=0.0
            vDSP_svesqD(x,1,&power,vDSP_Length(count))
            guard power>Double(count)*16 else {throw Failure.signal}
            trace=x
            norm=sqrt(power)
        }
        func coefficient(_ raw:[Double],at offset:Int=0) throws -> Double {
            try raw.withUnsafeBufferPointer {buffer in
                guard offset>=0,offset+count<=raw.count,let base=buffer.baseAddress else {throw Failure.extent}
                let v=base+offset,n=vDSP_Length(count)
                var sum=0.0,power=0.0,dot=0.0
                vDSP_sveD(v,1,&sum,n)
                vDSP_svesqD(v,1,&power,n)
                vDSP_dotprD(trace,1,v,1,&dot,n)
                power-=sum*sum/Double(count)
                guard power>Double(count)*16 else {throw Failure.signal}
                return min(1,max(-1,dot/(norm*sqrt(power))))
            }
        }
        func measure(_ y:[Double]) throws -> Double {
            guard y.count==width,y.allSatisfy({$0.isFinite && abs($0)<511}) else {throw Failure.signal}
            let coarse=try (-search...search).map {try coefficient(y,at:guardSamples+$0)}
            guard let best=coarse.indices.max(by:{coarse[$0]<coarse[$1]}),
                  coarse[best]>0.55 else {throw Failure.coherence}
            guard coarse.indices.allSatisfy({abs($0-best)<=2 || coarse[$0]<coarse[best]-0.06}) else {
                throw Failure.ambiguous
            }
            guard best>0,best<coarse.count-1 else {throw Failure.extent}
            // Optimize the actual resampled correlation. A parabolic fit to
            // three integer taps can bias a broadband signal substantially.
            var lo=Double(best-search)-1,hi=lo+2
            for _ in 0..<18 {
                let left=(lo*2+hi)/3,right=(hi*2+lo)/3
                let l=try coefficient(corrected(y,delay:left))
                let r=try coefficient(corrected(y,delay:right))
                if l>=r {hi=right} else {lo=left}
            }
            return (lo+hi)*0.5
        }
    }

    static func fit(_ windows:[Window]) throws -> Fit {
        guard windows.count==4 else {throw Failure.extent}
        let refs=try windows.map {try Reference($0.reference)}
        let d=try windows.indices.map {try refs[$0].measure(windows[$0].peer)}
        // Two disjoint training windows. Neither hold-out is used to refine
        // the correction, including after the consistency check.
        let mean=(d[0]+d[2])/2
        let residual=max(abs(d[1]-mean),abs(d[3]-mean))
        guard residual<0.04,abs(d[0]-d[2])<0.06 else {throw Failure.drift}
        var minimum=1.0,original=1.0
        for i in windows.indices {
            let before=try refs[i].coefficient(windows[i].peer,at:guardSamples)
            let after=try refs[i].coefficient(corrected(windows[i].peer,delay:mean))
            guard after>=0.985,after+0.0002>=before else {throw Failure.coherence}
            minimum=min(minimum,after)
            original=min(original,before)
        }
        return Fit(samples:mean,delays:d,holdoutResidual:residual,minimumCorrelation:minimum,originalCorrelation:original)
    }
}
