import Foundation

/// Measure two probes on one physical PFI 1 square wave. Neither the
/// nominal 1 kHz phase nor a 100 MHz harmonic is a timing observation.
/// Each ADC independently sees the fast transition every half-period.
enum PulsePilot {
    typealias DSP=InterleaveDSP
    typealias Problem=DSP.Failure
    static let hz=1000.0
    static let method="PFI1-edge-128"
    static let half=625000
    static let bins=Array(1...18)
    static let n=128

    struct Edge:Encodable,Sendable {
        let group:Int
        let rising:Bool
        let relativePS:Double
        let skewPS:[Double]
        let minCoherence:Double
    }
    struct Reading:Encodable,Sendable {
        let low,high:[Double]
        let pairs:[DSP.Pair]
        let edges:[Edge]
        let relativePS,risingPS,fallingPS,worstSpreadPS,periodGroups:Double
        // A and B can begin a segment several whole groups apart.
        // Remove this acquisition offset before comparing the two paths.
        func delayPS(origin:DSP.Origin,epoch:Int64) throws -> Double {
            try relativePS-origin.geometricPS(reference:epoch)
        }
        var frequencyHz:Double {1e12/(periodGroups*DSP.groupPS)}
        var dutyPercent:Double {
            // Every pair of like-polarity edges brackets a full period.
            // This also handles a falling first edge and a partial fifth edge.
            var high=0,total=0
            for i in 0..<(edges.count-2) {
                let j=edges[i].rising ? i:i+1
                high+=edges[j+1].group-edges[j].group
                total+=edges[i+2].group-edges[i].group
            }
            return 100*Double(high)/Double(total)
        }
        var plateauSteps:[Double] {
            [0,2].map { k in
                let even=high[k]-low[k],odd=high[k+1]-low[k+1]
                return (even+odd)*0.5
            }
        }
        var centers:[Double] {
            [0,2].map { (low[$0]+low[$0+1]+high[$0]+high[$0+1])/4 }
        }
    }
    struct Position {
        let group:Int
        let rising:Bool
    }
    struct Lane {
        let low,high:Double
        let edges:[Position]
        var amplitude:Double {high-low}
        init(_ x:[Double],_ raw:Bool) throws {
            guard x.count>4*half, x.count<=3_000_000 else {throw Problem.geometry}
            // Estimate the two plateaux independently of any assumed
            // trigger phase. Discard edge and overshoot samples.
            let sample=stride(from:0,to:x.count,by:64).map{x[$0]}.sorted()
            let a=sample[sample.count/5],b=sample[sample.count*4/5],span=b-a
            guard (200...410).contains(span) else {throw Problem.weak}
            func level(_ value:Double) throws -> Double {
                let good=sample.filter{abs($0-value)<span*0.15}
                guard good.count*10>4*sample.count else {throw Problem.unstable}
                return good.reduce(0,+)/Double(good.count)
            }
            let lo=try level(a),hi=try level(b)
            let mid=(lo+hi)*0.5,h=(hi-lo)*0.2
            var active=x[0]>mid,all=[Position]()
            for i in x.indices {
                let v=x[i]
                guard v.isFinite,!raw || (v > -512 && v < 511) else {throw Problem.clipped}
                if active ? (v>=mid-h):(v<=mid+h) {continue}
                active.toggle()
                var j=i
                while j>0 && i-j<64 && (x[j-1]>mid)==active {j-=1}
                guard i-j<64 else {throw Problem.unstable}
                if j<256 || j+256>=x.count {continue}
                if let prior=all.last {
                    guard prior.rising != active, abs(j-prior.group-half)<3125 else {throw Problem.unstable}
                }
                if all.count>=2 && abs(j-all[all.count-2].group-2*half)>125 {
                    throw Problem.unstable
                }
                all.append(Position(group:j,rising:active))
            }
            guard (4...5).contains(all.count) else {throw Problem.unstable}
            low=lo;high=hi;edges=all
        }
    }

    /// 128 adjacent first differences at 1.25 GS/s. A flat center keeps
    /// the time shift invariant. Roll off both tails before projection.
    private static let basis:[[DSP.IQ]]=bins.map { k in
        (-64..<64).map { j in
            let d=abs(Double(j)+0.5)
            let w=d<=16 ? 1:(d>=48 ? 0:(1+cos(Double.pi*(d-16)/32))/2)
            let angle = -DSP.tau*Double(k*j)/Double(n)
            return .init(i:w*cos(angle),q:w*sin(angle))
        }
    }
    private static func project(_ x:[Double],_ e:Position,_ amplitude:Double) throws -> [DSP.IQ] {
        let a=e.group-64
        let direction=(e.rising ? 1.0:-1.0)/amplitude
        let slope=(a..<(a+n)).map{(x[$0+1]-x[$0])*direction}
        guard abs(slope.reduce(0,+)-1)<0.15 else {throw Problem.unstable}
        return basis.map { row in
            var re=0.0,im=0.0
            for i in 0..<n {re+=row[i].i*slope[i];im+=row[i].q*slope[i]}
            return .init(i:re,q:im)
        }
    }
    /// Fit one real delay to the phase slope. Subtract the nearest
    /// half-height positions before fitting to keep phases on one branch.
    private static func fit(_ a:[DSP.IQ],_ b:[DSP.IQ],_ groups:Int) throws -> (ps:Double,quality:Double) {
        var xy=0.0,xx=0.0,aa=0.0,bb=0.0,bandPower=0.0
        var products=[DSP.IQ]()
        for i in bins.indices {
            let z=a[i].cross(b[i]),w=sqrt(z.power)
            let omega=DSP.tau*Double(bins[i])/Double(n)
            // A first difference scales white ADC noise power by
            // 4 sin²(ω/2). Remove that factor from the fit weights,
            // retaining the raw bandwidth and correlation checks.
            let h=2*sin(0.5*omega)
            let weight=w/(h*h)
            bandPower+=w*omega*omega
            xx+=weight*omega*omega
            xy+=weight*omega*z.angle
            aa+=a[i].power;bb+=b[i].power
            products.append(z)
        }
        guard min(aa,bb)>0.35,bandPower>0.015,abs(xy/xx)<3 else {throw Problem.weak}
        let shift=xy/xx
        var inner=0.0
        for i in bins.indices {
            let expected=DSP.tau*Double(bins[i])/Double(n)*shift
            inner+=products[i].cross(.unit(expected)).i
        }
        let quality=min(1,inner/sqrt(aa*bb))
        guard quality>0.94 else {throw Problem.unstable}
        return ((Double(groups)+shift)*DSP.groupPS,quality)
    }
    static func open(_ x:[[Double]]) throws {
        guard x.count==4 else {throw Problem.geometry}
        for lane in x {
            guard lane.count>4*half,let lo=lane.min(),let hi=lane.max(),lo > -512,hi<511,
                  hi-lo<120,lane.allSatisfy(\.isFinite) else {throw Problem.unstable}
        }
    }
    static func measure(_ x:[[Double]],raw:Bool=true) throws -> Reading {
        guard x.count==4,x.allSatisfy({$0.count==x[0].count}) else {throw Problem.geometry}
        let lanes=try x.map {try Lane($0,raw)}
        let count=lanes[0].edges.count
        guard lanes.allSatisfy({$0.edges.count==count}) else {throw Problem.unstable}
        var edges=[Edge]()
        for i in 0..<count {
            let at=lanes.map{$0.edges[i]}
            guard at.allSatisfy({$0.rising==at[0].rising && abs($0.group-at[0].group)<128})
            else {throw Problem.unstable}
            let z=try lanes.indices.map {try project(x[$0],at[$0],lanes[$0].amplitude)}
            func offset(_ a:Int,_ b:Int) throws -> (ps:Double,quality:Double) {
                try fit(z[a],z[b],at[a].group-at[b].group)
            }
            let a=try offset(0,1),b=try offset(2,3)
            let even=try offset(0,2),odd=try offset(1,3)
            guard abs((odd.ps-even.ps)-(b.ps-a.ps))<40 else {throw Problem.unstable}
            edges.append(Edge(group:at[0].group,rising:at[0].rising,relativePS:(even.ps+odd.ps)/2,
                              skewPS:[a.ps-DSP.samplePS,b.ps-DSP.samplePS],
                              minCoherence:min(a.quality,b.quality,even.quality,odd.quality)))
        }
        // A partial fifth transition must not give one polarity more
        // influence than the other. Keep both directions for diagnosis.
        func mean(_ rising:Bool,_ f:(Edge)->Double) -> Double {
            let set=edges.filter{$0.rising==rising}
            return set.map(f).reduce(0,+)/Double(set.count)
        }
        let rise=mean(true,{$0.relativePS}),fall=mean(false,{$0.relativePS})
        let spread=edges.map{abs($0.relativePS-($0.rising ? rise:fall))}.max()!
        guard spread<100,abs(rise-fall)<200 else {throw Problem.unstable}
        let pairs=try [0,2].map { lane -> DSP.Pair in
            let a=lanes[lane],b=lanes[lane+1],i=lane/2
            let skew=(mean(true,{$0.skewPS[i]})+mean(false,{$0.skewPS[i]}))/2
            let p=DSP.Pair(oddMinusEvenCode:(b.low+b.high-a.low-a.high)/2,
                           oddOverEven:b.amplitude/a.amplitude,skewPS:skew)
            guard p.valid,edges.allSatisfy({abs($0.skewPS[i]-skew)<120}) else {throw Problem.unstable}
            return p
        }
        let cycles=(2..<count).map{Double(edges[$0].group-edges[$0-2].group)}
        return Reading(low:lanes.map(\.low),high:lanes.map(\.high),pairs:pairs,edges:edges,
                       relativePS:(rise+fall)/2,risingPS:rise,fallingPS:fall,worstSpreadPS:spread,
                       periodGroups:cycles.reduce(0,+)/Double(cycles.count))
    }
    typealias Reference=(DSP.Origin,Reading)
    static func alignment(_ rows:[Reference]) throws -> DSP.Alignment {
        guard (2...4).contains(rows.count),let first=rows.first else {throw Problem.geometry}
        let epoch=first.0.tickDelta
        let values=try rows.map { try $0.1.delayPS(origin:$0.0,epoch:epoch) }
        let delay=values.reduce(0,+)/Double(rows.count)
        guard abs(delay)<100000,values.allSatisfy({abs($0-delay)<=ClockDeskew.tolerancePS})
        else {throw Problem.unstable}
        let pairs=try (0...1).map {i in try DSP.Pair.average(rows.map{$0.1.pairs[i]})}
        return DSP.Alignment(clockEpoch:epoch,delayPS:delay,calibrationHz:hz,periodPS:1e12/hz,
                             cycleBranch:0,pairs:pairs)
    }
    static func observation(_ rows:[Reference]) throws -> ClockDeskew.Measurement {
        guard rows.count==4 else {throw Problem.geometry}
        guard rows.allSatisfy({$0.1.edges.allSatisfy{$0.minCoherence>0.98}}) else {throw Problem.unstable}
        _=try alignment(Array(rows.prefix(2)))
        _=try alignment(Array(rows.suffix(2)))
        let fit=try alignment(rows)
        let values=try rows.map{try $0.1.delayPS(origin:$0.0,epoch:fit.clockEpoch)}
        return try .init(epoch:fit.clockEpoch,hz:hz,delayPS:fit.delayPS,segmentsPS:values)
    }
}
