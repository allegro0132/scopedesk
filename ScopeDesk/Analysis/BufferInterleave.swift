import Foundation
import Accelerate

/// One immutable, full-rate 5160 segment. Evaluating a channel never
/// accesses another segment or imports calibration from a different input.
/// No filtered samples, scratch arrays or waveform copies survive a page.
struct BufferInterleave:Sendable {
    typealias DSP=InterleaveDSP
    typealias Failure=LiveInterleave.Failure
    struct Channel:Sendable {
        let fit:LiveInterleave.Fit
        let center:Double
        fileprivate let transform:DSP.Transform
    }
    struct Page:Sendable {
        let groups:Range<Int>
        let codes:[[Double]]
    }

    private let bytes:Data
    let count:Int // one group holds even and odd for each input
    let channels:[Result<Channel,Failure>]
    var corrected:[Int] {channels.indices.filter {channel($0) != nil}}
    func channel(_ i:Int)->Channel? {
        guard channels.indices.contains(i),case .success(let fit)=channels[i] else {return nil}
        return fit
    }
    init(_ segment:Data)throws {
        let n=segment.count/8
        guard n*8==segment.count,(8*16384...4_194_304).contains(n) else {throw Failure.geometry}
        bytes=segment
        count=n
        channels=try (0..<2).map {i in
            try Task.checkCancellation()
            do {return .success(try Self.measure(segment,n,i))}
            catch let why as Failure {return .failure(why)}
            catch is DSP.Failure {return .failure(.inconsistent)}
        }
    }

    private static func lanes(_ data:Data,_ input:Int,_ groups:Range<Int>)throws->[[Double]] {
        guard input==0 || input==1,!groups.isEmpty,groups.lowerBound>=0,
              groups.upperBound<=data.count/8 else {throw Failure.geometry}
        try Task.checkCancellation()
        return data.withUnsafeBytes {(p:UnsafeRawBufferPointer) in
            var a=[Double](),b=[Double]()
            a.reserveCapacity(groups.count);b.reserveCapacity(groups.count)
            for k in groups {
                let at=8*k+4*input
                a.append(Double(Int16(littleEndian:p.loadUnaligned(fromByteOffset:at,as:Int16.self))>>6))
                b.append(Double(Int16(littleEndian:p.loadUnaligned(fromByteOffset:at+2,as:Int16.self))>>6))
            }
            return [a,b]
        }
    }

    private static func measure(_ data:Data,_ n:Int,_ input:Int)throws->Channel {
        do {return try wide(data,n,input)}
        catch let why as Failure {
            // A coherent line below a few codes may be unresolved in
            // 16 k groups. An overrange or malformed input can never retry.
            guard n>=4*32*DSP.block,why != .clipped,why != .geometry else {throw why}
            do {return try tone(data,n,input)}
            catch is CancellationError {throw CancellationError()}
            catch Failure.clipped {throw Failure.clipped}
            catch {throw why}
        }
    }

    /// Resolve only a stable, weak line with a long coherent integration.
    /// Two quarters estimate the pair. Gain, phase and carrier strength
    /// must verify independently on each of the other two quarters.
    private static func tone(_ data:Data,_ n:Int,_ input:Int)throws->Channel {
        let probe=try lanes(data,input,0..<131072)
        let candidate=try LiveInterleave.frequency(probe[0],probe[0].count)
        let hz=min(candidate,500e6)
        func region(_ i:Int)throws->[[Double]] {
            let values=try lanes(data,input,(i*n/4)..<((i+1)*n/4))
            guard values.allSatisfy({$0.allSatisfy({abs($0)<508})}) else {throw Failure.clipped}
            return values
        }
        func proof(_ x:[[Double]])throws->DSP.Reading {
            let r=try DSP.measure(x,near:hz)
            guard r.minCoherence>=0.99,abs(r.hz/hz-1)<0.0005 else {throw Failure.inconsistent}
            for i in x.indices {
                var mean=0.0,power=0.0
                let count=vDSP_Length(x[i].count)
                vDSP_meanvD(x[i],1,&mean,count)
                vDSP_measqvD(x[i],1,&power,count)
                let ac=power-mean*mean
                let a=r.peaksCode[i]
                guard ac>0,a<=8,a*a>=0.20*ac else {throw Failure.weak}
            }
            return r
        }
        let training=try [0,2].map {try proof(region($0))}
        let pair=try DSP.Pair.average(training.map {$0.pairs[0]})
        let center=training.map {$0.commonCode[0]}.reduce(0,+)/2
        let observedHz=training.map(\.hz).reduce(0,+)/2
        let transform=try DSP.Transform(pairs:[pair],delayPS:0)
        func mismatch(_ r:DSP.Reading)->Double {
            let a=r.peaksCode[0],b=r.peaksCode[1],p=r.pairs[0].skewPS*DSP.tau*r.hz*1e-12
            return hypot(a-b*cos(p),b*sin(p))/sqrt(2)
        }
        var before=0.0,after=0.0,tests=0
        for i in [1,3] {
            let x=try region(i)
            let raw=try proof(x)
            let valid=transform.valid(x[0].count)
            let y=try transform.apply(x,range:valid,centers:[center])
            let checked=try DSP.measure(y,near:hz,raw:false)
            let residual=checked.pairs[0],a=mismatch(raw),b=mismatch(checked)
            let level=sqrt(checked.peaksCode[0]*checked.peaksCode[1] /
                           (raw.peaksCode[0]*raw.peaksCode[1]))
            guard checked.minCoherence>=0.99,abs(checked.hz/observedHz-1)<0.0005,
                  abs(level-1)<0.01,abs(residual.skewPS)<15,
                  abs(log(residual.oddOverEven))<0.025,
                  abs(residual.oddMinusEvenCode)<1.5,b<a*0.70 else {throw Failure.noBenefit}
            before+=a*a;after+=b*b;tests+=checked.blocks*DSP.block
        }
        let fit=LiveInterleave.Fit(pair:pair,beforeRMS:sqrt(before/2),afterRMS:sqrt(after/2),
                                  tested:tests,frequencyHz:observedHz)
        return Channel(fit:fit,center:center,transform:transform)
    }

    private static func wide(_ data:Data,_ n:Int,_ input:Int)throws->Channel {
        // Four disjoint 32,768-sample training windows. Fit gain, phase
        // and offset at the native rate. Keep an explicitly shared center
        // for all pages, including the narrowband estimator's DC reference.
        let width=16384
        let windows=[1,3,5,7].map {i->Range<Int> in
            let lo=i*n/8-width/2
            return lo..<(lo+width)
        }
        var pairs=[DSP.Pair](),centers=[Double]()
        for window in windows {
            let x=try lanes(data,input,window)
            let f=try LiveInterleave.calibrate(even:x[0],odd:x[1],center:0)
            // A short-window carrier fit must keep the same estimator for
            // validation. Midpoint RMS can improve from DC mismatch alone
            // even after a weak carrier vanished from a later quarter.
            if f.fit.frequencyHz != nil && n>=4*32*DSP.block {throw Failure.weak}
            pairs.append(f.fit.pair);centers.append(f.center)
        }
        let center=centers.reduce(0,+)/Double(centers.count)
        guard center.isFinite,abs(center)<512 else {throw Failure.inconsistent}
        // Express each imbalance around the same center before averaging.
        // The change preserves the odd/even difference after correction.
        let common=zip(pairs,centers).map {p,c in
            let g=p.oddOverEven
            return DSP.Pair(oddMinusEvenCode:p.oddMinusEvenCode+2*(center-c)*(g-1)/(g+1),
                            oddOverEven:g,skewPS:p.skewPS)
        }
        let pair=try DSP.Pair.average(common)
        let transform=try DSP.Transform(pairs:[pair],delayPS:0)
        var before=0.0,after=0.0,total=0
        var lo=0
        // Test the same transform over all remaining data, including
        // the start and tail. Each validation block supplies its own FIR
        // history. No validation sample can come from a training window.
        for window in windows+[n..<n] {
            let size=window.lowerBound-lo
            let parts=(size+32767)/32768
            guard parts>=1 else {throw Failure.geometry}
            for i in 0..<parts {
                let r=(lo+i*size/parts)..<(lo+(i+1)*size/parts)
                let evidence=try LiveInterleave.verify(lanes(data,input,r),transform,center:center)
                before+=evidence.before*evidence.before*Double(evidence.n)
                after+=evidence.after*evidence.after*Double(evidence.n)
                total+=evidence.n
            }
            lo=window.upperBound
        }
        guard total>n/3 else {throw Failure.geometry}
        before=sqrt(before/Double(total));after=sqrt(after/Double(total))
        guard after<before*0.99,before*before-after*after>0.02 else {throw Failure.noBenefit}
        return Channel(fit:LiveInterleave.Fit(pair:pair,beforeRMS:before,afterRMS:after,tested:total),
                       center:center,transform:transform)
    }

    /// Both traces keep the same sample indices. Only the segment ends
    /// lack FIR support. At every interior page boundary use real neighbors.
    func page(_ requested:Range<Int>)throws->Page {
        guard requested.lowerBound>=0,requested.upperBound<=count,!requested.isEmpty,
              requested.count<=131072 else {throw Failure.geometry}
        var valid=requested
        for i in corrected {
            guard let lane=channel(i) else {throw Failure.geometry}
            valid=valid.clamped(to:lane.transform.valid(count))
        }
        guard !valid.isEmpty else {throw Failure.geometry}
        let result=try (0..<2).map { input->[Double] in
            let x:[[Double]]
            if let f=channel(input) {
                let needed=try f.transform.inputRange(for:valid,count:count)
                let read=try Self.lanes(bytes,input,needed)
                let first=valid.lowerBound-needed.lowerBound
                x=try f.transform.apply(read,range:first..<(first+valid.count),centers:[f.center])
            } else {
                x=try Self.lanes(bytes,input,valid)
            }
            var codes=[Double]()
            codes.reserveCapacity(2*valid.count)
            for j in 0..<valid.count {codes.append(x[0][j]);codes.append(x[1][j])}
            return codes
        }
        return Page(groups:valid,codes:result)
    }
}
