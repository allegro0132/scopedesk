import Foundation

enum RollingInterleaveTests {
    typealias Fit=RollingInterleave
    static let divisors=[15,16,17,18,19,20,25,36,37,38,40,50,80,125,500,2500]
    private static func sine(_ hz:Double,_ cycles:Double,_ gain:Double,_ ps:Double,_ start:Int,
                             level:Double=210,extra:Double=0,drift:Double=0) -> [Int16] {
        var result=[Int16]()
        let w=2*Double.pi*cycles
        for j in 0..<4096 {
            let k=j+start,odd = !k.isMultiple(of:2)
            let d=odd ? 0.5 : -0.5
            let t=Double(k)+d*ps*hz*1e-12
            let amplitude=level*pow(gain,d)
            let a=amplitude*cos(t*w+0.937+(j>=2048 ? drift:0))
            let b=extra*sin(0.847*t*w-1.3)
            let noise=0.52*sin(Double(k)*1.17)
            let code=Int16((41+2*d+a+b+noise).rounded())
            result.append(min(511,max(-512,code)))
        }
        return result
    }

    static func check()throws {
        let start=Date()
        var accepted=0,rejected=0,maxHz=0.0,maxGain=0.0,maxPhase=0.0,leastDB=999.0
        func reject(_ s:[Int16],_ fs:Double=100e6,_ first:UInt64=0) {
            do {_=try Fit.preview(s,firstSample:first,sampleHz:fs);fatalError("accepted negative \(rejected)")}
            catch is Fit.Failure {rejected+=1}
            catch {fatalError("unexpected \(error)")}
        }
        for d in divisors {
            let fs=2.5e9/Double(d)
            for f in [0.01371,0.087143,0.18531] {
                for parity in 0...1 {
                    for sign in [-1.0,1.0] {
                        let gain=1+sign*0.024,ps = -sign*72
                        let data=sine(fs,f,gain,ps,parity)
                        let measured:Fit.Overlay
                        do {measured=try Fit.preview(data,firstSample:UInt64(502+parity),sampleHz:fs)}
                        catch {print("Miss d=\(d), f=\(f), parity=\(parity), sign=\(sign): \(error)")
                            throw error}
                        precondition(measured.codes.count==data.count)
                        let image=measured.reductionDB
                        leastDB=min(leastDB,image)
                        maxHz=max(maxHz,abs(measured.frequencyHz/fs-f))
                        maxPhase=max(maxPhase,abs(measured.phaseDegrees-360*ps*1e-12*f*fs))
                        maxGain=max(maxGain,abs(measured.oddOverEven-gain))
                        // Independently project the added waveform onto the
                        // true carrier and the alternating image. Check DC too.
                        var real=0.0,imag=0.0,mirror=0.0,mirrorI=0.0,dc=0.0
                        for j in data.indices {
                            let w=2*Double.pi*f*Double(j)
                            let delta=measured.codes[j]-Double(data[j])
                            let a=cos(w)*delta,b=sin(w)*delta
                            let s=j.isMultiple(of:2) ? 1.0 : -1.0
                            real+=a;imag+=b;dc+=delta;mirror+=s*a;mirrorI+=s*b
                        }
                        precondition(abs(dc)<15 && hypot(real,imag)<16 && hypot(mirror,mirrorI)>3800)
                        accepted+=1
                    }
                }
                reject(sine(fs,f,1,0,0),fs)
                reject(sine(fs,f,1.03,50,0,level:5),fs)
                reject(sine(fs,f,1.03,50,0,extra:15),fs)
                reject(sine(fs,f,1.03,50,0,drift:0.15),fs)
                reject(sine(fs,f,1.03,50,0,level:470),fs)
                reject(sine(fs,f,1.15,50,0),fs)
                var inverted=sine(fs,f,1.03,30,0)
                inverted.replaceSubrange(2048...,with:sine(fs,f,0.97,-30,0).suffix(2048))
                reject(inverted,fs)
            }
        }
        let fs=2.5e9/15
        for ps in [-76.0,76.0] {
            let phased=sine(fs,0.180713,1,ps,1)
            let fit=try Fit.preview(phased,firstSample:7,sampleHz:fs)
            precondition(abs(fit.phaseDegrees-360*ps*1e-12*fs*0.180713)<0.025)
            accepted+=1
        }
        let good=sine(fs,0.113,1.03,28,0)
        for rate in [Double.nan,Double.infinity,-1,0,999999,167e6,1.25e9,2.5e9] {reject(good,rate)}
        for f in [0.0001,0.009,0.199,0.249,0.30,0.42,0.49] {reject(sine(fs,f,1.03,40,0),fs)}
        for n in [0,64,256,1024,4095] {reject(Array(good.prefix(n)),fs)}
        reject(good+[0],fs)
        reject(good,fs,.max)
        reject([Int16](repeating:23,count:4096),fs)
        for code:Int16 in [-512,-508,508,511,Int16.min,Int16.max] {
            var clipped=good;clipped[3051]=code;reject(clipped,fs)
        }
        print(String(format:"Rolling sine %d retained / %d rejected, max frequency/Fs %.3g, gain %.3g, phase %.4g°, min mirror %.2f dB, %.1f ms",accepted,rejected,maxHz,maxGain,maxPhase,leastDB,1000*Date().timeIntervalSince(start)))
        precondition(maxHz<1e-6 && maxGain<0.001 && maxPhase<0.025 && leastDB>20)
    }
}
