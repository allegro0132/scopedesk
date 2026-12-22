import Foundation

/// Offline comparison of two records from one fixed acquisition. Every
/// frequency assumes the provisional 01/23 pairing and a 400 ps ADC clock.
/// The amplitude ratio is in raw codes. A common calibration slope cancels.
enum DeskBufferTones {
    static let sampleRate=2.5e9
    enum Issue:String,Sendable {
        case rail, weak, unresolved, distortion, frequencyDrift, amplitudeDrift
    }

    struct Fit:Sendable {
        let frequency,peak,residual:Double
        let issue:Issue?
        let samples:Int

        static func analyze(_ input:[Double]) throws -> Fit {
            let n=input.count
            guard (256...2*FullAnalogFile.pageSize).contains(n) else {throw SD200Recording.invalid}
            func reject(_ issue:Issue)->Fit {Fit(frequency:0,peak:0,residual:1,issue:issue,samples:n)}
            var sum=0.0,rail=false
            for x in input {
                guard (-512...511).contains(x) else {throw SD200Recording.invalid}
                if x == -512 || x==511 {rail=true}
                sum+=x
            }
            if rail {return reject(.rail)}
            let mean=sum/Double(n)
            var spectrum=ScopeDSP.FFT(atLeast:n*2)
            var energy=0.0
            for i in input.indices {
                let y=input[i]-mean
                energy+=y*y
                spectrum.real[i]=y*FFTWindow.hann.weight(i,count:n)
            }
            guard energy>Double(n) else {return reject(.weak)}
            try spectrum.transform()
            let length=spectrum.real.count
            func power(_ k:Int)->Double {
                let a=spectrum.real[k],b=spectrum.imag[k]
                return a*a+b*b
            }
            var bin=1
            var best=power(bin)
            for k in 2...length/2 {
                let level=power(k)
                if level>best {best=level;bin=k}
            }
            guard bin>1,bin<length/2,best>0 else {return reject(.unresolved)}
            // Interpolate the Hann main lobe. Its amplitude is never used
            // as the signal amplitude, even when very few points fit a cycle.
            let a=log(max(power(bin-1),Double.leastNormalMagnitude))
            let b=log(best),c=log(max(power(bin+1),Double.leastNormalMagnitude))
            let curvature=a-2*b+c
            guard curvature<0 else {return reject(.unresolved)}
            let k=Double(bin)+0.5*(a-c)/curvature
            let step=k/Double(length),cycles=Double(n)*step
            guard cycles>=8,Double(n)/2-cycles>=8 else {return reject(.unresolved)}

            // Least-squares DC + cosine + sine on the unwindowed samples.
            // Centering time makes sine odd and cosine even, so only the
            // cosine basis needs its DC component removed.
            let center=Double(n-1)*0.5,angular=2*Double.pi*step
            var sumC=0.0,cc=0.0,xc=0.0,xs=0.0
            for i in input.indices {
                let phase=(Double(i)-center)*angular
                let cosPhase=cos(phase),sinPhase=sin(phase)
                let x=input[i]-mean
                sumC+=cosPhase
                cc+=cosPhase*cosPhase
                xc+=x*cosPhase
                xs+=x*sinPhase
            }
            let normC=cc-sumC*sumC/Double(n),normS=Double(n)-cc
            guard normC>0,normS>0 else {return reject(.unresolved)}
            let u=xc/normC,v=xs/normS
            let peak=hypot(u,v)
            let residual=sqrt(max(0,1-(xc*u+xs*v)/energy))
            guard peak.isFinite,residual.isFinite else {throw SD200Recording.invalid}
            let issue:Issue?=residual>0.10 ? .distortion:peak<4 ? .weak:nil
            return Fit(frequency:step*sampleRate,peak:peak,residual:residual,issue:issue,samples:n)
        }
    }

    struct Segment:Sendable {
        let samples,pages:Int
        let issue:Issue?
        let problemPage:Int?
        let frequency,peak,worstResidual:Double

        init(_ fits:[Fit]) throws {
            guard !fits.isEmpty else {throw SD200Recording.invalid}
            samples=fits.reduce(0) {$0+$1.samples}
            pages=fits.count
            worstResidual=fits.map(\.residual).max()!
            func median(_ list:[Double])->Double {
                let ordered=list.sorted()
                return (ordered[(list.count-1)/2]+ordered[list.count/2])*0.5
            }
            let f=median(fits.map(\.frequency)),a=median(fits.map(\.peak))
            frequency=f
            peak=a
            if let i=fits.firstIndex(where:{$0.issue == .rail}) ?? fits.firstIndex(where:{$0.issue != nil}) {
                issue=fits[i].issue
                problemPage=i+1
            } else if let i=fits.firstIndex(where:{abs($0.frequency-f)>0.002*f}) {
                issue = .frequencyDrift
                problemPage=i+1
            } else if let i=fits.firstIndex(where:{abs($0.peak-a)>0.05*a}) {
                issue = .amplitudeDrift
                problemPage=i+1
            } else {
                issue=nil
                problemPage=nil
            }
        }
    }

    struct Channel:Sendable {
        let index,impedance,bandMHz:Int
        let mVPerCode:Double
        let reference,comparison:Segment
        var changeDB:Double? {
            guard reference.issue==nil,comparison.issue==nil,reference.peak>0,comparison.peak>0 else {return nil}
            return 20*log10(comparison.peak/reference.peak)
        }
    }
    struct Report:Sendable {
        let card:String
        let reference,comparison:Int
        let channels:[Channel]
    }

    static func supports(_ recording:SD200Recording) -> Bool {
        recording.fixedLevels != nil && recording.supportsPairs && recording.sections.count>=2
    }

    static func measure(_ recording:SD200Recording,reference:Int,comparison:Int,
                        progress:(_ done:Int,_ total:Int)->Void={_,_ in}) throws -> Report {
        guard supports(recording),recording.sections.indices.contains(reference),
              recording.sections.indices.contains(comparison),reference != comparison,
              let levels=recording.fixedLevels else {throw SD200Recording.invalid}
        let ohms=levels.impedanceOhms ?? [1_000_000,1_000_000]
        let bands=levels.bandwidthMHz ?? levels.bandsMHz ?? [levels.bandMHz,levels.bandMHz]
        guard ohms.count==2,bands.count==2,levels.scales.count==2 else {throw SD200Recording.invalid}
        func scan<S>(_ file:FullCaptureFile<S>) throws -> Report {
            try Task.checkCancellation()
            return try file.withVerifiedPages { read in
                var rows=Array(repeating:[Segment](),count:2)
                var done=0
                for record in [reference,comparison] {
                    var fits=Array(repeating:[Fit](),count:2)
                    var cursor=0
                    for page in 1...recording.pages {
                        try Task.checkCancellation()
                        try autoreleasepool {
                            let (first,columns)=try read(page,record)
                            guard first==cursor,columns.count==4,
                                  columns.allSatisfy({$0.count==columns[0].count}) else {throw SD200Recording.invalid}
                            let n=columns[0].count
                            for ch in 0...1 {
                                try Task.checkCancellation()
                                let scale=levels.scales[ch]
                                guard scale.input==ch,scale.columns==[2*ch,2*ch+1],scale.mvPerCode.isFinite,
                                      scale.mvPerCode != 0 else {throw SD200Recording.invalid}
                                let even=columns[ch*2],odd=columns[ch*2+1]
                                var input=[Double]()
                                input.reserveCapacity(n*2)
                                for j in 0..<n {
                                    input.append(Double(even[j]))
                                    input.append(Double(odd[j]))
                                }
                                fits[ch].append(try Fit.analyze(input))
                            }
                            cursor+=n
                        }
                        done+=1
                        progress(done,recording.pages*2)
                    }
                    guard cursor==FullAnalogRecord.groups else {throw SD200Recording.invalid}
                    for ch in 0...1 {rows[ch].append(try Segment(fits[ch]))}
                }
                try Task.checkCancellation()
                let channels=(0...1).map {
                    Channel(index:$0,impedance:ohms[$0],bandMHz:bands[$0],mVPerCode:abs(levels.scales[$0].mvPerCode),
                            reference:rows[$0][0],comparison:rows[$0][1])
                }
                return Report(card:levels.card,reference:reference,comparison:comparison,channels:channels)
            }
        }
        switch recording {
        case .manual(let f,_):return try scan(f)
        case .input(let f,_):return try scan(f)
        case .passive(let f,_):return try scan(f)
        default:throw SD200Recording.invalid
        }
    }
}
