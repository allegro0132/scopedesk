import Foundation

/// Only the active comparator on the fixed Live REF preset. The two
/// directions have distinct trip DACs, even on the same input.
struct LiveRefComparator:Codable,Hashable,Sendable {
    let input:Int
    let rising:Bool
    static let ch1Falling=Self(input:1,rising:false)
    var valid:Bool {(0...1).contains(input)}
    var label:String {"CH \(input) \(rising ? "↑":"↓")"}
}

/// A correction selects an existing signed 2.5 mV step. No DAC word, ADC
/// scaling, physical sample or reference timestamp is supplied by a client.
struct LiveRefCorrection:Codable,Equatable,Sendable {
    let deltaSteps:Int
    let biasMV,maximumMedianErrorMV:Double
    let nodeSteps:[Int]
    let nodeBiasMV:[Double]
    var source:LiveRefComparator = .ch1Falling
    var bandMHz:UInt32?=nil
    var valid:Bool {
        guard source.valid,LiveRefIO.calibrationBand(bandMHz),(-8...8).contains(deltaSteps),abs(biasMV)<=22.5,
              abs(biasMV+2.5*Double(deltaSteps))<=2.5,(0...3.75).contains(maximumMedianErrorMV),
              nodeSteps.count==5,nodeBiasMV.count==5 else {return false}
        return zip(nodeSteps,nodeBiasMV).allSatisfy {d,z in
            (-8...8).contains(d) && abs(d-deltaSteps)<=1 && abs(z+2.5*Double(d))<4.75
        }
    }
    // Interpolate within the five independently checked nodes only.
    // The requested comparator grid is still the driver's 2.5 mV grid.
    private func interpolate(_ target:Int,_ a:[Double])->Double {
        guard (-16...16).contains(target),a.count==5 else {return 0}
        let k=min(3,(target+16)/8), f=Double(target+16-8*k)/8
        return a[k]+(a[k+1]-a[k])*f
    }
    func shift(_ target:Int)->Int {
        guard valid else {return 0}
        return Int(interpolate(target,nodeSteps.map(Double.init)).rounded())
    }
    func bias(_ target:Int)->Double {interpolate(target,nodeBiasMV)}
}

/// Coefficients are reconstructed from the small measurement record on
/// each load. Persist neither the raw trace nor a user-editable DAC value.
struct LiveRefAlignment:Codable,Equatable,Sendable {
    struct Point:Codable,Equatable,Sendable {
        let ordinal,steps:Int
        let reference:UInt64
        let tableMV,beforeMV,afterMV,evenMV,oddMV,peerMV:Double
        var source:LiveRefComparator = .ch1Falling
        var bandMHz:UInt32?=nil
        var meanMV:Double {(evenMV+oddMV)*0.5}
        var residual:Double {meanMV-tableMV}
        var valid:Bool {
            let sign:Double=source.rising ? 1:-1
            return source.valid && LiveRefIO.calibrationBand(bandMHz) && (1..<Int(UInt32.max)).contains(ordinal) && reference>0 && reference<1<<61 &&
            (-24...24).contains(steps) && abs(tableMV-Double(steps)*2.5)<1 &&
            abs(residual)<=30 && abs(evenMV-oddMV)<6 && abs(peerMV)<15 &&
            abs(beforeMV)<160 && abs(afterMV)<160 && (meanMV-beforeMV)*sign>4 && (afterMV-meanMV)*sign>4
        }
        static func measure(_ frame:LiveRefFrame)throws->Self {
            let s=frame.settings
            guard frame.hit,s.diagnostic,s.traverse,!s.batch,s.source.valid,s.correction==nil,
                  s.io.analogCorrection,!s.io.drives,s.io.dcSlot==nil,
                  s.quarter==0,s.hysteresis == .automatic,
                  frame.points==65536,frame.scales.count==2 else {throw invalid}
            let y=frame.millivolts(s.input),m=y.count/2,k=y.count/8
            var even=0.0,odd=0.0,peer=0.0
            for j in stride(from:m-512,to:m+512,by:2) {
                even+=y[j];odd+=y[j+1]
                peer+=frame.value(j,input:1-s.input)+frame.value(j+1,input:1-s.input)
            }
            let result=Self(ordinal:frame.ordinal,steps:s.steps,reference:frame.reference,
                tableMV:frame.activeMV,beforeMV:y.prefix(k).reduce(0,+)/Double(k),
                afterMV:y.suffix(k).reduce(0,+)/Double(k),evenMV:even/512,oddMV:odd/512,
                peerMV:peer/1024,source:s.source,bandMHz:s.io.bandMHz)
            guard result.valid else {throw invalid}
            return result
        }
    }
    /// A rejected fit is local to this calibration. Driver and transport
    /// failures still follow the normal per-device fault isolation path.
    struct Rejected:LocalizedError,CustomStringConvertible {
        let sample:Int?
        var source:LiveRefComparator?
        var fit:FitCheck?
        var description:String {
            var text=L("Edge calibration did not pass. No correction was saved.")
            if let source {text=source.label+" · "+text}
            if let sample {text+=" "+L("Checked {0} of {1} steps.",sample,LiveRefAlignment.count)}
            guard let fit,!fit.passed else {return text}
            func mv(_ value:Double)->String {String(format:"%.3f",value)}
            if !fit.withinBiasLimit {
                text+=" "+L("Median bias {0} mV exceeds ±22.5 mV.",mv(fit.medianMV))
            }
            if !fit.withinSpreadLimit {
                text+=" "+L("One step differs from the median by {0} mV. The limit is below 7 mV.",mv(fit.maximumDeviationMV))
            }
            if !fit.withinLevelLimit {
                text+=" "+L("A level median differs by {0} mV. The limit is 4 mV.",mv(fit.maximumLevelDeviationMV))
            }
            return text
        }
        var errorDescription:String? {description}
    }
    static var invalid:Rejected {Rejected(sample:nil)}
    static let fit=[-16,0,16, 0,16,-16, 16,-16,0]
    // Five base settings, their nearest alternative, then new data at
    // each selected setting. Never use validation rows for selection.
    static let targets=[-16,-8,0,8,16]
    static let check=[-16,-8,0,8,16, 16,8,0,-8,-16, 0,16,-8,8,-16]
    static var count:Int {fit.count+3*check.count}
    let id:FleetBinding
    let tableSHA256,boot:String
    let points:[Point]
    var bandMHz:UInt32? {points.first?.bandMHz}
    var source:LiveRefComparator = .ch1Falling
    static func median(_ a:[Double])->Double {a.sorted()[a.count/2]}
    static func fitOffset(_ rows:[Point])throws->(Int,Double) {
        guard rows.count==fit.count,rows.map(\.steps)==fit,rows.allSatisfy(\.valid) else {throw invalid}
        let bias=median(rows.map(\.residual))
        let residuals=[-16,0,16].map {n in median(rows.filter{$0.steps==n}.map(\.residual))}
        let delta=min(8,max(-8,Int((-bias/2.5).rounded())))
        guard abs(bias)<=22.5,abs(bias+Double(delta)*2.5)<=2.5,
              residuals.allSatisfy({abs($0-bias)<=4}),rows.allSatisfy({abs($0.residual-bias)<7})
        else {throw invalid}
        return (delta,bias)
    }
    /// Diagnostics use the exact training observations, never the
    /// verification set. This report cannot be applied as a correction.
    struct FitCheck:Encodable {
        let residualsMV,levelMediansMV:[Double]
        let medianMV,maximumDeviationMV,maximumLevelDeviationMV:Double
        let withinBiasLimit,withinSpreadLimit,withinLevelLimit,passed:Bool
        init(_ rows:[Point])throws {
            guard rows.count==fit.count,rows.map(\.steps)==fit,rows.allSatisfy(\.valid),
                  let first=rows.first,rows.allSatisfy({$0.source==first.source && $0.bandMHz==first.bandMHz}),
                  zip(rows,rows.dropFirst()).allSatisfy({$1.ordinal==$0.ordinal+1 && $1.reference>$0.reference})
            else {throw invalid}
            let offsets=rows.map(\.residual),center=median(offsets)
            let groups=[-16,0,16].map {n in median(rows.filter{$0.steps==n}.map(\.residual))}
            residualsMV=offsets;levelMediansMV=groups;medianMV=center
            maximumDeviationMV=offsets.map {abs($0-center)}.max()!
            maximumLevelDeviationMV=groups.map {abs($0-center)}.max()!
            withinBiasLimit=abs(center)<=22.5
            withinSpreadLimit=maximumDeviationMV<7
            withinLevelLimit=maximumLevelDeviationMV<=4
            passed=(try? LiveRefAlignment.fitOffset(rows)) != nil
        }
    }
    // Derive each pass from complete preceding passes. Recheck the
    // measured setpoint at every row when loading the saved summary.
    static func pass(_ rows:[Point],_ number:Int,_ shifts:[Int])throws->[[Double]] {
        let start=fit.count+number*check.count
        guard rows.count>=start+check.count,shifts.count==targets.count else {throw invalid}
        var errors=[[Double]](repeating:[],count:targets.count)
        for (j,t) in check.enumerated() {
            let pt=rows[start+j], k=(t+16)/8
            guard pt.valid,pt.steps==t+shifts[k] else {throw invalid}
            errors[k].append(pt.meanMV-Double(t)*2.5)
        }
        return errors
    }
    static func settings(_ rows:[Point],pass number:Int)throws->[Int] {
        let (delta,_)=try fitOffset(Array(rows.prefix(fit.count)))
        let base=targets.map{_ in delta}
        if number==0 {return base}
        let original=try pass(rows,0,base)
        let adjacent=original.map {samples->Int in
            let n=delta+(median(samples)<0 ? 1 : -1)
            return (-8...8).contains(n) ? n:2*delta-n
        }
        if number==1 {return adjacent}
        guard number==2 else {throw invalid}
        let alternative=try pass(rows,1,adjacent)
        return targets.indices.map {i in
            median(alternative[i].map{abs($0)})<median(original[i].map{abs($0)}) ? adjacent[i]:delta
        }
    }
    static func nextStep(_ rows:[Point])throws->Int? {
        if rows.count<fit.count {return fit[rows.count]}
        if rows.count==count {return nil}
        guard rows.count<count else {throw invalid}
        let i=rows.count-fit.count,target=check[i%check.count]
        let shifts=try settings(rows,pass:i/check.count)
        return target+shifts[(target+16)/8]
    }
    func checked(for module:FleetBinding,boot session:String,hash:String,bandMHz expected:UInt32?=nil)throws->LiveRefCorrection {
        guard id==module,id.valid,boot==session,!session.isEmpty,tableSHA256==hash,hash.utf8.count==64,
              source.valid,bandMHz==expected,points.count==Self.count,
              points.allSatisfy({$0.valid && $0.source==source && $0.bandMHz==expected}),
              zip(points,points.dropFirst()).allSatisfy({$1.ordinal==$0.ordinal+1 && $1.reference>$0.reference})
        else {throw Self.invalid}
        let (delta,bias)=try Self.fitOffset(Array(points.prefix(Self.fit.count)))
        let shifts=try Self.settings(points,pass:2)
        let errors=try Self.pass(points,2,shifts)
        guard errors.joined().allSatisfy({abs($0)<=7.5}) else {throw Self.invalid}
        let worst=errors.map{abs(Self.median($0))}.max() ?? .infinity
        let verification=Array(points.suffix(Self.check.count))
        let offsets=Self.targets.map {t in
            Self.median(Self.check.indices.filter{Self.check[$0]==t}.map{verification[$0].residual})
        }
        let correction=LiveRefCorrection(deltaSteps:delta,biasMV:bias,maximumMedianErrorMV:worst,
                                         nodeSteps:shifts,nodeBiasMV:offsets,source:source,bandMHz:expected)
        guard correction.valid,abs(bias)<5 || worst<abs(bias)*0.75 else {throw Self.invalid}
        return correction
    }
}
