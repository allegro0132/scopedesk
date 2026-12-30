import Foundation
import Accelerate

/// Four disjoint, equal-length full-rate Live records of one physical point.
/// Measure the differential fundamental before deskew, interpolation, DC
/// correction or display alignment. The result includes probe and path skew.
enum SharedClockPilot {
    typealias IQ=InterleaveDSP.IQ
    typealias Origin=InterleaveDSP.Origin
    typealias Measurement=ClockDeskew.Measurement
    static let blocks=8, groups=32768
    static let block=groups/blocks
    static let rate=InterleaveDSP.groupHz
    static let tau=InterleaveDSP.tau
    enum Source:String,Codable,Sendable {
        case clkOut, external
        var hz:Double {self == .clkOut ? ClockDeskew.referenceHz:ClockDeskew.nominalHz}
        var tolerance:Double {self == .clkOut ? 250:50_000}
    }
    enum Failure:Error {
        case shape, clipped, weak, frequency, progression, reference, aperture, unstable
    }
    struct Reading:Encodable,Sendable {
        let origin:Origin
        let source:Source
        let pooled:Bool
        let hz,angle,peakVariationPS:Double
        let carrierPeaks,skewPS,gainRatios,blocksPS:[Double]
    }
    struct Evidence:Encodable,Sendable {
        let measurement:Measurement
        let records:[Reading]
        let peakBlockErrorPS:Double
        let scatterOfMeanPS:Double
        /// Four group estimates are kept independent. The weak external
        /// clock uses 32 short records per estimate, with equal weights to
        /// avoid silently dropping a bad arm. No root-N benefit is assumed
        /// for the four group estimates themselves.
        init(_ records:[Reading])throws {
            guard let first=records.first,
                  records.allSatisfy({$0.source==first.source && $0.pooled==first.pooled}),
                  records.count==(first.pooled ? 128:4),!first.pooled || first.source == .external
            else {throw Failure.shape}
            let count=records.count
            let group=count/4
            let hz=records.reduce(0){$0+$1.hz}/Double(count)
            let epoch=records.map(\.origin.tickDelta).sorted()[(count-1)/2]
            let period=1e12/hz
            let shifts=try records.map {r->Double in
                guard abs(r.hz/hz-1)<0.00002,r.blocksPS.count==blocks else {throw Failure.frequency}
                let origin=try r.origin.geometricPS(reference:epoch)
                return (r.angle*1e12/(tau*r.hz)-origin).remainder(dividingBy:period)
            }
            let unwrapped=shifts.map {shifts[0]+($0-shifts[0]).remainder(dividingBy:period)}
            let mean=unwrapped.reduce(0,+)/Double(count)
            let center=mean.remainder(dividingBy:period)
            let offsets=unwrapped.map {$0-mean}
            let noise=sqrt(offsets.reduce(0){$0+$1*$1}/Double(count*(count-1)))
            guard !first.pooled || (noise<=5 && offsets.allSatisfy({abs($0)<160})) else {throw Failure.unstable}
            var values=[Double](),peak=0.0
            for i in 0..<4 {
                let range=(i*group)..<((i+1)*group)
                let drift=offsets[range].reduce(0,+)/Double(group)
                values.append(center+drift)
                for k in 0..<blocks {
                    let error=range.reduce(0.0){$0+records[$1].blocksPS[k]}/Double(group)
                    peak=max(peak,abs(drift+error))
                }
            }
            guard abs((values[0]+values[1]-values[2]-values[3])/2)<=12,peak<=45 else {throw Failure.unstable}
            self.records=records
            peakBlockErrorPS=peak
            scatterOfMeanPS=noise
            measurement=try Measurement(epoch:epoch,hz:hz,delayPS:center,segmentsPS:values)
        }
    }
    /// Inputs are in raw ADC code units, ordered A even, A odd, B even, B odd.
    static func read(_ lanes:[[Double]],origin:Origin,source:Source,pooled:Bool=false)throws->Reading {
        guard (!pooled || source == .external),lanes.count==4,lanes.allSatisfy({$0.count==groups}) else {throw Failure.shape}
        let delta=tau*source.hz/rate
        var re=[Double](),im=[Double]()
        re.reserveCapacity(block);im.reserveCapacity(block)
        for i in 0..<block {
            let phase=delta*Double(i)
            let w=(1-cos(tau*Double(i)/Double(block)))*2/Double(block)
            re.append(w*cos(phase));im.append(-w*sin(phase))
        }
        var peaks=[Double](),frequencies=[Double](),v=[[IQ]]()
        for lane in lanes {
            var power=0.0,mean=0.0
            guard lane.allSatisfy({$0 > -512 && $0 < 511}) else {throw Failure.clipped}
            vDSP_measqvD(lane,1,&power,vDSP_Length(groups))
            vDSP_meanvD(lane,1,&mean,vDSP_Length(groups))
            let values=lane.withUnsafeBufferPointer {buffer in
                (0..<blocks).map { k->IQ in
                    let start=buffer.baseAddress!+k*block
                    var a=0.0,b=0.0
                    vDSP_dotprD(start,1,re,1,&a,vDSP_Length(block))
                    vDSP_dotprD(start,1,im,1,&b,vDSP_Length(block))
                    return IQ(i:a,q:b)
                }
            }
            let peak=sqrt(values.reduce(0){$0+$1.power}/Double(blocks))
            let ac=power-mean*mean
            guard ac>0,peak>(source == .clkOut ? 48:pooled ? 0.5:0.8),
                  peak*peak>(pooled ? 0.18:0.40)*ac,
                  values.allSatisfy({abs(sqrt($0.power)/peak-1)<(pooled ? 0.25:0.15)}) else {throw Failure.weak}
            let rotation=zip(values,values.dropFirst()).map {
                InterleaveDSP.wrap($0.cross($1).angle-delta*Double(block))
            }
            let meanRotation=try InterleaveDSP.meanAngle(rotation)
            let hz=source.hz+meanRotation*rate/(tau*Double(block))
            guard abs(hz-source.hz)<=source.tolerance else {throw Failure.frequency}
            guard rotation.allSatisfy({abs($0-meanRotation)<(pooled ? 0.17:0.05)}) else {throw Failure.progression}
            frequencies.append(hz)
            peaks.append(peak)
            v.append(values)
        }
        let hz=frequencies.reduce(0,+)/4
        let factor=1e12/(tau*hz)
        guard frequencies.allSatisfy({abs($0/hz-1)<(pooled ? 0.000022:0.000005)}) else {throw Failure.frequency}
        guard (0.5...2).contains(peaks[2]/peaks[0]) else {throw Failure.reference}
        var skew=[Double](),gain=[Double]()
        for j in [0,2] {
            let relative=zip(v[j],v[j+1]).map{$0.cross($1).angle}
            let gap=InterleaveDSP.wrap(try InterleaveDSP.meanAngle(relative)-tau*hz/(2*rate))*factor
            let ratio=peaks[j+1]/peaks[j]
            guard abs(gap)<100,(0.85...1.15).contains(ratio) else {throw Failure.aperture}
            gain.append(ratio);skew.append(gap)
        }
        let offsets=try (0..<blocks).map {i in
            try InterleaveDSP.meanAngle([v[0][i].cross(v[2][i]).angle,v[1][i].cross(v[3][i]).angle])
        }
        let center=try InterleaveDSP.meanAngle(offsets)
        let residuals=offsets.map{InterleaveDSP.wrap($0-center)*factor}
        let peak=residuals.map(abs).max() ?? .infinity
        let n=Double(blocks)
        let drift=zip(residuals.indices,residuals).reduce(0.0) {result,p in
            result+(Double(p.0)-(n-1)/2)*p.1
        }*12/(n*(n+1))
        guard peak<=(pooled ? 220:40),abs(drift)<=(pooled ? 225:25) else {throw Failure.unstable}
        return Reading(origin:origin,source:source,pooled:pooled,hz:hz,angle:center,peakVariationPS:peak,
                       carrierPeaks:peaks,skewPS:skew,gainRatios:gain,blocksPS:residuals)
    }
}
