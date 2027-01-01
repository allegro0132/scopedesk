import Foundation

@main enum QuadInterleaveTests {
    static let center = -4.5, n=16384
    static let skew=[-24.75,8.5,21.25,-5.0],gain=[0.965,1.011,1/0.965,1/1.011]
    static let dc=[-5.5,7.25,1.25,-3.0]
    static func signal(_ timePS:Double,_ hz:Double)->Double {
        let phase=2*Double.pi*hz*1e-12*timePS
        return 32+280*cos(phase+1.23)
    }
    static func synth(_ order:[Int],_ hz:Double,slip:Bool=false)->[[Double]] {
        var lanes=[[Double]](repeating:[],count:4)
        for (i,lane) in order.enumerated() {
            let time=Double(i)*200+skew[lane]+(slip && lane==order[1] ? 800:0)
            for k in 0..<n {
                let y=signal(Double(k)*800+time,hz)
                lanes[lane].append((center+dc[lane]+gain[lane]*y).rounded())
            }
        }
        return lanes
    }
    /// A second alignment can see an unrelated start phase, amplitude,
    /// DC level and slightly different oscillator frequency. Noise is in
    /// 10-bit converter codes and time errors are in picoseconds.
    static func noisy(_ order:[Int],_ trial:Int,_ shot:Int,driftPS:Double=0)->[[Double]] {
        var state=UInt64(53+211*trial+31*shot)
        func uniform()->Double {
            state=state &* 6364136223846793005 &+ 1442695040888963407
            return Double(state>>32)/4294967296-0.5
        }
        let amplitude=[188.0,117,228,96][shot],level=[68.0,-17,-53,91][shot]
        let frequency=193.7e6+[0,3500,-2400,7200][shot]+Double(trial-12)*53000
        let tau=2*Double.pi,omega=tau*frequency*1e-12,phase=tau*uniform()
        var columns=[[Double]](repeating:[Double](repeating:0,count:32768),count:4)
        for (step,col) in order.enumerated() {
            let delay=Double(step)*200+skew[col]+(col==2 ? driftPS:0)
            for k in columns[col].indices {
                let jitter=2*sqrt(12.0)*uniform()
                let t=omega*(Double(k*800)+delay+jitter)+phase
                let ac=cos(t)+0.018*cos(2*t+0.7)-0.012*sin(3*t-0.5)
                let noise=3*(uniform()+uniform()+uniform())
                columns[col][k]=(center+dc[col]+gain[col]*(level+amplitude*ac)+noise).rounded()
            }
        }
        return columns
    }

    static func noiseCheck(_ order:[Int],_ trial:Int)throws->(Double,Double,Double) {
        let target=193.7e6
        let fit=try QuadInterleave.calibrate(noisy(order,trial,0),near:target,zero:center)
        precondition(fit.fit.order==order)
        var residuals=[fit]
        for k in 1...3 {
            residuals.append(try QuadInterleave.verify(fit.fit,trainingHz:fit.trainingHz,
                             columns:noisy(order,trial,k),near:target,zero:center))
        }
        do {
            _=try QuadInterleave.verify(fit.fit,trainingHz:fit.trainingHz,
                                         columns:noisy(order,trial,3,driftPS:9),near:target,zero:center)
            fatalError("A 9 ps one-column drift on re-entry must fail")
        } catch QuadInterleave.Failure.unstable {}
        // Equal opposite errors would disappear in a whole-frame mean.
        var reversed=noisy(order,trial,3,driftPS:9)
        let earlier=noisy(order,trial,3,driftPS:-9)
        reversed[2].replaceSubrange(16384...,with:earlier[2][16384...])
        do {
            _=try QuadInterleave.verify(fit.fit,trainingHz:fit.trainingHz,
                                         columns:reversed,near:target,zero:center)
            fatalError("Opposite 9 ps phase steps must not cancel")
        } catch QuadInterleave.Failure.unstable {}
        return (residuals.map(\.maxSkewPS).max()!,residuals.map(\.maxGainError).max()!,residuals.map(\.maxOffsetCode).max()!)
    }

    static func main()throws {
        var noisySkew=0.0,noisyGain=0.0,noisyOffset=0.0
        var count=0,worstSkew=0.0,worstGain=0.0,worstImage = -240.0,worstRMS=0.0
        for a in 0..<4 {for b in 0..<4 where b != a {for c in 0..<4 where c != a && c != b {
            let order=[a,b,c,6-a-b-c]
            let (delay,residual,offset)=try noiseCheck(order,count/4)
            noisySkew=max(noisySkew,delay)
            noisyGain=max(noisyGain,residual)
            noisyOffset=max(noisyOffset,offset)
            for hz in [79.82e6,193.69e6,302.4e6,476.31e6] {
                let x=synth(order,hz)
                let r=try QuadInterleave.calibrate(x,near:hz*1.002,zero:center)
                let copy=try JSONDecoder().decode(QuadInterleave.Result.self,from:JSONEncoder().encode(r))
                precondition(r==copy && r.valid && r.fit.order==order)
                let (range,filtered)=try r.fit.apply(x,zero:center)
                precondition(range==40..<(n-40))
                var sum=0.0
                for (i,lane) in order.enumerated() {
                    worstSkew=max(worstSkew,abs(skew[lane]-r.fit.skewPS[lane]))
                    worstGain=max(worstGain,abs(gain[lane]-r.fit.gain[lane]))
                    for (j,k) in range.enumerated() {
                        let y=signal(Double(k*800+i*200),hz)
                        let error=filtered[lane][j]-center-y
                        sum+=error*error
                    }
                }
                worstRMS=max(worstRMS,sqrt(sum/Double(4*range.count)))
                worstImage=max(worstImage,r.afterDBc)
                precondition(r.afterDBc<=r.beforeDBc-20)
                count+=1
            }
        }}}
        print("Quad DMA: \(count) fits, max time error \(worstSkew) ps, gain \(worstGain), image \(worstImage) dBc, RMS \(worstRMS) codes")
        precondition(worstSkew<1 && worstGain<0.001 && worstRMS<0.4 && worstImage < -60)
        print("Quad noisy re-entry: 24 orders × 4 records, 24 drifts and 24 opposite phase steps rejected. Max delay \(noisySkew) ps, gain \(noisyGain), offset \(noisyOffset) codes")
        precondition(noisySkew<3 && noisyGain<0.004 && noisyOffset<0.6)
        let a=[0,2,1,3],f=193.7e6
        let x=synth(a,f)
        func reject(_ sample:[[Double]],_ hz:Double=193.7e6) {
            do {
                _=try QuadInterleave.calibrate(sample,near:hz,zero:center)
                fatalError("Invalid calibration accepted")
            } catch {}
        }
        reject(synth(a,f,slip:true))
        reject(x,123e6)
        reject(x,.nan)
        reject([x[0],x[1],x[0],x[1]])
        reject(Array(x.dropLast()))
        reject(x.map{Array($0.dropLast())})
        for k in 0..<4 {
            var y=x
            y[k][3]=511;reject(y)
            y=x;y[k][n-1] = -512;reject(y)
            y=x;y[k][n/2] = .infinity;reject(y)
            y=x;y[k]=y[k].map {_ in 0};reject(y)
            y=x
            for j in n/2..<n {y[k][j]*=1.02}
            reject(y)
            y=x
            for j in n/2..<n {y[k][j]=x[k][j-1]}
            reject(y)
        }
        print("Quad DMA: weak, clipped, split, repeated, slipped, unstable and malformed column sets rejected")
    }
}
