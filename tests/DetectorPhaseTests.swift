import Foundation

@main enum DetectorPhaseTests {
    typealias D=DetectorPhase
    static func reject<T>(_ f:() throws->T) {
        do {_=try f();preconditionFailure("Invalid clock evidence passed")} catch {}
    }
    static func channel(_ value:Double)throws->D.Channel {
        // Vary the coarse interval, phase code, sign and the first pulse.
        var data=[value+165]
        for k in 0..<32 {
            let base=Double(1536+((k*991)%2020))*400.0
            data.append(base+value+Double(k%4)*2-3)
        }
        return try D.Channel(data,clipped:0)
    }
    static func pair(_ delta:Double,_ drift:Double=0)throws->D.Round {
        try D.Round(channel(197+drift),channel(197+delta+drift))
    }
    static func main()throws {
        let center=try pair(0.75)
        let near=try pair(-1.25,1.5)
        let delta=try near.recheck(after:center)
        precondition(abs(delta+2)<0.001)
        reject {try pair(6.5).recheck(after:center)}
        reject {try pair(-5.75).recheck(after:center)}
        reject {try pair(0.75,13).recheck(after:center)}
        reject {try pair(4,11).recheck(after:center)}
        var cases=0
        for gain in [1.0,1.08,-1.0,-1.08] {
            for pilot in [99.994128,99.996336] {
                for j in 0...124 {
                    let desired=0.1+Double(j)*2.9
                    let before=try pair(-desired*gain)
                    let second=try pair((pilot-desired)*gain,1)
                    let fit=try D.Fit(center:before,pilot:second,actualPS:pilot)
                    precondition(abs(fit.targetPS-desired)<0.001 && abs(fit.commandFS)<=200000)
                    try fit.verify(center:before,pilot:second,final:pair(0),actualPS:desired)
                    reject {try fit.verify(center:before,pilot:second,final:pair(12.5),actualPS:desired)}
                    reject {try fit.verify(center:before,pilot:second,final:pair(0,14),actualPS:desired)}
                    reject {try fit.verify(center:before,pilot:second,final:pair(0),actualPS:desired+0.025)}
                    cases+=1
                }
            }
        }
        var adjusted=0
        for sign in [1.0,-1.0] {
            let a=try pair(125.229*sign),b=try pair(-166.900*sign)
            let fit=try D.Fit(center:a,pilot:b,actualPS:100)
            for error in stride(from:-12.0,through:12.0,by:0.5) {
                let initial=try pair(error*sign)
                let feedback=try D.Refinement(fit:fit,center:a,pilot:b,corrected:initial,actualPS:fit.targetPS)
                if abs(error)<=4 {
                    precondition(feedback==nil)
                } else if let q=feedback {
                    precondition(sign*q.localGain>0 && Double(q.commandFS)*error<0 && abs(q.commandFS)<=16000)
                    try q.verify(center:a,pilot:b,corrected:initial,final:pair(0.2),actualPS:q.targetPS)
                    reject {try q.verify(center:a,pilot:b,corrected:initial,final:pair(5),actualPS:q.targetPS)}
                    reject {try q.verify(center:a,pilot:b,corrected:initial,final:pair(0,14),actualPS:q.targetPS)}
                    reject {try q.verify(center:a,pilot:b,corrected:initial,final:initial,actualPS:q.targetPS)}
                    reject {try q.verify(center:a,pilot:b,corrected:initial,final:pair(0),actualPS:q.targetPS+0.1)}
                    adjusted+=1
                }
            }
            let c=try pair(-9.368*sign)
            let real=try D.Refinement(fit:fit,center:a,pilot:b,corrected:c,actualPS:fit.targetPS)
            precondition(real != nil && abs(real!.targetPS-263.9)<0.1)
            reject {try D.Refinement(fit:fit,center:a,pilot:b,corrected:pair(-12.5),actualPS:fit.targetPS)}
        }
        precondition(adjusted>24)
        print("Clock refinement: \(adjusted) signed responses, fresh verification, drift and unchanged phase passed")
        for bad in [Double.nan,.infinity,-.infinity] {
            reject {try D.Channel([bad]+Array(repeating:0,count:32),clipped:0)}
            reject {try D.Fit(center:pair(0),pilot:pair(100),actualPS:bad)}
        }
        for n in [0,1,32,34,65] {reject {try D.Channel(Array(repeating:1,count:n),clipped:0)}}
        reject {try D.Channel(Array(repeating:1,count:33),clipped:1)}
        reject {try D.Channel([1]+Array(repeating:0,count:16)+Array(repeating:200,count:16),clipped:0)}
        reject {try D.Channel([1]+Array(repeating:0,count:8)+Array(repeating:25,count:24),clipped:0)}
        reject {try D.Channel(Array(repeating:0,count:32)+[110],clipped:0)}
        reject {try D.Fit(center:pair(100),pilot:pair(184),actualPS:100)}
        reject {try D.Fit(center:pair(90),pilot:pair(206),actualPS:100)}
        reject {try D.Fit(center:pair(100),pilot:pair(200,13),actualPS:100)}
        reject {try D.Fit(center:pair(10),pilot:pair(100),actualPS:100)}
        print("Detector phase: \(cases) signed control sweeps, pilot quantization, wrapping, source drift, residual and saturation passed")
    }
}
