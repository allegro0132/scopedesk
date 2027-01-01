import Foundation

/// Four columns sampled once per 800 ps transfer. Subscripts always denote
/// raw DMA columns. Only order[] maps a chronological phase to a column.
/// Relative correction preserves the common gain, latency and DC level.
enum QuadInterleave {
    typealias IQ=InterleaveDSP.IQ
    typealias Failure=InterleaveDSP.Failure
    static let periodPS=800.0,stepPS=200.0
    static let referenceHz=50e6...500e6
    static let minimumGroups=16384
    private static let tau=2*Double.pi

    struct Fit:Codable,Equatable,Sendable {
        let order:[Int]
        let gain,offsetCode,skewPS:[Double]
        var valid:Bool {
            guard order.sorted()==[0,1,2,3],gain.count==4,offsetCode.count==4,skewPS.count==4,
                  gain.allSatisfy({(0.85...1.18).contains($0)}),
                  offsetCode.allSatisfy({abs($0)<=24}),skewPS.allSatisfy({abs($0)<=55}) else {return false}
            return abs(gain.reduce(1,*)-1)<1e-6 && abs(skewPS.reduce(0,+))<1e-5
        }

        /// Remove each core's residual gain and offset, then advance a
        /// late core by its measured delay. Never cross a record boundary.
        func apply(_ columns:[[Double]],zero:Double)throws->(Range<Int>,[[Double]]) {
            guard valid,columns.count==4,zero.isFinite,let n=columns.first?.count,
                  columns.allSatisfy({$0.count==n}) else {throw Failure.geometry}
            let filters=try skewPS.map {try InterleaveDSP.Filter(pair:.identity,odd:false,delayPS:$0)}
            let range=filters[0].valid(n)
            guard !range.isEmpty,filters.allSatisfy({$0.valid(n)==range}) else {throw Failure.geometry}
            var result=[[Double]]()
            for k in 0..<4 {
                try Task.checkCancellation()
                var x=try filters[k].run(columns[k],range,commonZero:zero)
                let bias=offsetCode[k]+zero,slope=1/gain[k]
                for j in x.indices {x[j]=(x[j]-bias)*slope+zero}
                result.append(x)
            }
            return (range,result)
        }
    }

    struct Result:Codable,Equatable,Sendable {
        let fit:Fit
        let trainingHz,validationHz:Double
        let groupsPerSet:Int
        let beforeDBc,afterDBc:Double
        let maxGainError,maxOffsetCode,maxSkewPS:Double

        /// The image measurement uses the second half only. It tests the
        /// actual FIR output, including its sign and the chronological order.
        var valid:Bool {
            fit.valid && referenceHz.contains(trainingHz) && referenceHz.contains(validationHz) &&
            abs(trainingHz-validationHz)<=max(10000,trainingHz*0.0001) &&
            (minimumGroups/2...65536).contains(groupsPerSet) &&
            (-240...0).contains(beforeDBc) && (-240...0).contains(afterDBc) &&
            afterDBc<=max(-58,beforeDBc-6) &&
            (0...0.004).contains(maxGainError) && (0...0.6).contains(maxOffsetCode) &&
            (0...3).contains(maxSkewPS)
        }
    }

    private struct Estimate {
        let fit:Fit
        let imageDBc:Double
    }

    /// Estimate a common tone on each *unwoven* column. Taking the
    /// difference from the first raw column works for all 24 permutations
    /// including rotations. A whole-group slip fails the spacing check.
    private static func estimate(_ columns:[[Double]],hz:Double,zero:Double)throws->Estimate {
        let n=columns[0].count
        let omega=tau*hz/InterleaveDSP.groupHz
        var v=[IQ](),dc=[Double]()
        let window=(0..<n).map {FFTWindow.hann.weight($0,count:n)}
        let weight=window.reduce(0,+)
        var cosines=[Double](),sines=[Double]()
        for k in 0..<n {
            cosines.append(cos(omega*Double(k))*window[k])
            sines.append(-sin(omega*Double(k))*window[k])
        }
        for column in columns {
            try Task.checkCancellation()
            let mean=zip(column,window).reduce(0){$0+$1.0*$1.1}/weight
            var i=0.0,q=0.0,energy=0.0
            for k in 0..<n {
                let x=column[k]-mean
                i+=x*cosines[k];q+=x*sines[k]
                energy+=window[k]*x*x
            }
            let z=IQ(i:2*i/weight,q:2*q/weight)
            guard z.power>=24*24,energy>0,z.power*weight>=1.88*energy else {throw Failure.weak}
            dc.append(mean)
            v.append(z)
        }
        let scale=1e12/(tau*hz)
        let times=v.map {InterleaveDSP.wrap($0.angle-v[0].angle)*scale}
        let order=times.indices.sorted {times[$0]<times[$1]}
        let reference=exp(v.reduce(0){$0+log($1.power)}/8)
        let gain=v.map {sqrt($0.power)/reference}
        let center=dc.reduce(0,+)/4
        var residual=times,offset=dc,baseband=v
        for (rank,column) in order.enumerated() {
            let ideal=Double(rank)*stepPS
            if rank>0 {
                let gap=times[column]-times[order[rank-1]]
                guard (110...290).contains(gap) else {throw Failure.ambiguous}
            }
            residual[column]-=ideal
            offset[column]-=zero+(center-zero)*gain[column]
            baseband[rank]=v[column].cross(IQ.unit(ideal/scale))
        }
        let meanPS=residual.reduce(0,+)/4
        let fit=Fit(order:order,gain:gain,offsetCode:offset,skewPS:residual.map {$0-meanPS})
        guard fit.valid else {throw Failure.mismatch}

        // The three unwanted DFT bins are the interleave sidebands at
        // k*1.25 GHz ± f. This ratio excludes common front-end distortion.
        let carrier=baseband.reduce(IQ.zero,+).power
        guard carrier>0 else {throw Failure.ambiguous}
        var image=0.0
        for k in 1...3 {
            var z=IQ.zero
            for j in 0..<4 {z=z+baseband[j].cross(IQ.unit(tau*Double(j*k)/4))}
            image=max(image,z.power)
        }
        return Estimate(fit:fit,imageDBc:10*log10(max(1e-24,image/carrier)))
    }

    /// Opposite phase or gain jumps can cancel in a whole-record tone
    /// projection. Bound each local residual with the *same* four filters.
    /// Never refit the correction or the frequency inside these windows.
    private struct Residual {
        var gain=0.0,offset=0.0,skew=0.0
        mutating func include(_ fit:Fit,_ order:[Int])throws {
            guard fit.order==order else {throw Failure.unstable}
            for k in 0..<4 {
                gain=max(gain,abs(fit.gain[k]-1))
                offset=max(offset,abs(fit.offsetCode[k]))
                skew=max(skew,abs(fit.skewPS[k]))
            }
            guard gain<=0.004,offset<=0.6,skew<=3 else {throw Failure.unstable}
        }
    }

    private static func local(_ corrected:[[Double]],groups:Int,hz:Double,zero:Double,
                              order:[Int])throws->Residual {
        let n=corrected[0].count,parts=groups>=32768 ? 4:2
        var peaks=Residual()
        for i in 0..<parts {
            let range=(i*n/parts)..<((i+1)*n/parts)
            let check=try estimate(corrected.map {Array($0[range])},hz:hz,zero:zero)
            try peaks.include(check.fit,order)
        }
        return peaks
    }

    /// Fit on the leading half. The second half independently locates
    /// the frequency and order and is never used to adjust a coefficient.
    static func calibrate(_ columns:[[Double]],near nominal:Double,zero:Double)throws->Result {
        guard referenceHz.contains(nominal),abs(zero)<128,columns.count==4,
              let count=columns.first?.count,count>=minimumGroups,count<=131072,
              columns.allSatisfy({$0.count==count}) else {throw Failure.geometry}
        guard columns.allSatisfy({$0.allSatisfy {$0 > -512 && $0 < 511}}) else {throw Failure.clipped}
        let n=count/2
        let training=columns.map {Array($0.prefix(n))}
        let test=columns.map {Array($0.suffix(n))}
        let f=try InterleaveDSP.carrier(training[0],nominal)
        let model=try estimate(training,hz:f,zero:zero).fit
        let (_,corrected)=try model.apply(training,zero:zero)
        _=try local(corrected,groups:n,hz:f,zero:zero,order:model.order)
        return try verify(model,trainingHz:f,columns:test,near:nominal,zero:zero)
    }

    /// Apply the frozen model to a second, wholly independent capture.
    /// No gain or delay is re-fitted to improve the verification result.
    static func verify(_ model:Fit,trainingHz f:Double,columns test:[[Double]],near nominal:Double,zero:Double)throws->Result {
        guard model.valid,referenceHz.contains(nominal),referenceHz.contains(f),
              abs(zero)<128,test.count==4,let n=test.first?.count,
              (minimumGroups/2...65536).contains(n),test.allSatisfy({$0.count==n})
        else {throw Failure.geometry}
        guard test.allSatisfy({$0.allSatisfy {$0 > -512 && $0 < 511}}) else {throw Failure.clipped}
        let g=try InterleaveDSP.carrier(test[0],nominal)
        let before=try estimate(test,hz:g,zero:zero)
        guard before.fit.order==model.order else {throw Failure.unstable}
        let (_,adjusted)=try model.apply(test,zero:zero)
        let after=try estimate(adjusted,hz:g,zero:zero)
        var residual=try local(adjusted,groups:n,hz:g,zero:zero,order:model.order)
        try residual.include(after.fit,model.order)
        let result=Result(fit:model,trainingHz:f,validationHz:g,groupsPerSet:n,
            beforeDBc:before.imageDBc,afterDBc:after.imageDBc,
            maxGainError:residual.gain,maxOffsetCode:residual.offset,maxSkewPS:residual.skew)
        guard result.valid else {throw Failure.unstable}
        return result
    }
}
