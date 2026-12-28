import Foundation

enum FleetToneTests {
    // Pure analytic samples exercise the low-frequency FIR margins and
    // principal phase wrap without making time-domain interpolation the oracle.
    static func samples(hz:Double,cycles:Double,skewPS:Double,gain:Double,
                        drifting:Bool=false) throws -> FleetTone.Windows {
        let span=FleetTone.width+FleetTone.guardSamples*2
        let base=2*Double.pi*hz*1e-12
        let ratio=sqrt(gain)
        var raw=[[Double]]()
        for index in 0..<4 {
            let phase=0.37*Double(index)-cycles*2*Double.pi
            let lead=drifting && index==3 ? 75.0:0
            var values=[Double]()
            values.reserveCapacity(span)
            for i in 0..<span {
                let side=i%2==0 ? -1.0:1.0
                let t=400*Double(i)+side*skewPS/2+lead
                let swing=side>0 ? 85*ratio:85/ratio
                values.append(2*side+swing*sin(base*t+phase))
            }
            raw.append(values)
        }
        return try FleetTone.Windows(raw)
    }

    static func analytic() throws {
        func rejected(_ work:() throws->Void,line:Int = #line) {
            do {try work();fatalError("Unexpected phase acceptance \(line)")} catch {}
        }
        rejected {_=try FleetTone.Windows([[1],[2],[3],[4]])}
        rejected {_=try FleetTone.split([1])}
        for (hz,cycles) in [(2e6,0.493),(100e6,1.27),(500e6,-0.31)] {
            let a=try samples(hz:hz,cycles:0,skewPS:-18,gain:0.97)
            let reference=try FleetTone.fit(a,near:hz)
            let b=try samples(hz:hz,cycles:cycles,skewPS:24,gain:1.12)
            let comparison=try FleetTone.fit(b,near:hz,reference:(a,reference))
            let fraction=cycles-cycles.rounded()
            precondition(abs(comparison.phaseLagDegrees-360*fraction)<0.01)
            precondition(abs(comparison.delayPS-1e12*fraction/hz)<3)
            precondition(abs(comparison.pair.skewPS-24)<1 && comparison.residualPS<3)
            if hz==100e6 {
                let changed=try samples(hz:hz,cycles:cycles,skewPS:24,gain:1.12,drifting:true)
                rejected {_=try FleetTone.fit(changed,near:hz,reference:(a,reference))}
                rejected {_=try FleetTone.fit(a,near:hz+1,reference:(a,reference))}
                var flat=Array(repeating:[Double](repeating:0,count:FleetTone.width+2*FleetTone.guardSamples),count:4)
                rejected {_=try FleetTone.fit(.init(flat),near:hz)}
                for i in 0..<4 {
                    for j in flat[i].indices {flat[i][j]=a.points[i][j%2][j/2]}
                }
                flat[1][512]=511
                rejected {_=try FleetTone.fit(.init(flat),near:hz)}
                // A perfectly coherent weak spur embedded in a stronger
                // unrelated clock must not qualify as the common carrier.
                for i in 0..<4 {
                    for j in flat[i].indices {
                        flat[i][j]=0.1*a.points[i][j%2][j/2]+140*sin(0.42*Double(j))
                    }
                }
                rejected {_=try FleetTone.fit(.init(flat),near:hz)}
            }
            print("Analytic common tone \(hz) Hz, \(cycles) cycles, principal lag \(comparison.phaseLagDegrees) degrees")
        }
    }

    /// Optional diagnostic on an existing full-rate A0/B1 common-clock
    /// capture. Preserve its original file type, tick geometry and digest.
    // The optional NumPy checker supplies an empty private temporary
    // directory and erases it after comparison. The estimator never reads
    // its validation buffers back to refine a fitted gain or phase.
    static func paired(_ url:URL,spectralCheck:URL?=nil) throws {
        let file=try PairedAnalogFile.open(url)
        let groups=FullAnalogRecord.groups
        let size=FullAnalogFile.pageSize
        let width=FleetTone.width/2+FleetTone.guardSamples
        guard file.header.source.sharedBurst,!file.header.source.provenance.simulated else {
            throw PairedAnalogFile.invalid
        }
        var observations=[FleetTone.Observation]()
        try file.withVerifiedPages {fetch in
            for slot in 0..<file.header.source.slots {
                var rawA=[[Double]](),rawB=[[Double]]()
                for window in [1,3,5,7] {
                    let start=groups*window/8-width/2
                    let span=start..<(start+width)
                    var a=[Double](),b=[Double]()
                    for page in (start/size+1)...((span.upperBound-1)/size+1) {
                        let data=try fetch(page,slot)
                        let first=data.first,columns=data.columns
                        for i in span.clamped(to:first..<(first+columns[0].count)) {
                            let j=i-first
                            a.append(Double(columns[0][j]))
                            a.append(Double(columns[1][j]))
                            b.append(Double(columns[6][j]))
                            b.append(Double(columns[7][j]))
                        }
                    }
                    rawA.append(a)
                    rawB.append(b)
                }
                let a=try FleetTone.Windows(rawA)
                let reference=try FleetTone.fit(a,near:100e6)
                let peer=try FleetTone.fit(.init(rawB),near:100e6,reference:(a,reference))
                observations.append(try .init(segment:slot,tone:peer,source:file.checks.recordsA,
                                               listener:file.checks.recordsB,digest:file.header.summaries[1].dataSHA256[slot]))
                if let folder=spectralCheck {
                    for i in FleetTone.validation {
                        var values=[Float]()
                        values.reserveCapacity(FleetTone.width*2)
                        let source=try reference.corrected(rawA[i])
                        let listener=try peer.corrected(rawB[i])
                        precondition(source.count==FleetTone.width && listener.count==source.count)
                        for n in source.indices {
                            values.append(Float(source[n]))
                            values.append(Float(listener[n]))
                        }
                        let path=folder.appendingPathComponent("s\(slot)-w\(i).f32")
                        try values.withUnsafeBytes {try Data($0).write(to:path,options:.withoutOverwriting)}
                    }
                }
                print("Paired archive segment \(slot+1) · \(peer.measuredHz) Hz · principal lag \(peer.delayPS) ps · max holdout \(peer.residualPS) ps")
                print("Min. peak \(peer.minimumPeakCode) code · AC power fraction \(peer.minimumTonePowerFraction) · coherence \(peer.minimumCoherence)")
                print("Pair corrections \(reference.pair) \(peer.pair)")
            }
        }
        let series=try FleetTone.Series(port:3,input:1,observations:observations)
        print("Origin-corrected lags \(observations.map(\.normalizedLagPS)) ps")
        guard let average=series.meanLagPS,let worst=series.maxDeviationPS,series.consistent else {
            throw FleetPhase.Failure.drift
        }
        if let folder=spectralCheck {
            try JSONEncoder().encode(observations).write(
                to:folder.appendingPathComponent("observations.json"),options:.withoutOverwriting)
        }
        print("Principal lag after correcting trigger origins \(average) ps, max deviation \(worst) ps")
    }
}
