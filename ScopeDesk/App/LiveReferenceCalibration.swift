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
    // Only the internal calibration stimulus is measured at this lead.
    // It never shifts the displayed waveform or the common reference.
    var measurementLeadPS:Int?=nil
    /// Only this requested 2.5 mV step is verified. Never interpolate an
    /// exact reading or use it as one of the five full-profile nodes.
    var exactStep:Int?=nil
    /// Nil is the original dual-input comparator fit. Four-core captures
    /// have their own gain path and must be checked on the selected jack.
    var quadInput:Int?=nil
    func covers(_ steps:Int)->Bool {
        if let exactStep {return valid && steps==exactStep}
        return valid && (-16...16).contains(steps)
    }
    var valid:Bool {
        if let quadInput {
            guard source.input==quadInput,bandMHz==nil,exactStep==nil,measurementLeadPS==nil else {return false}
        }
        if let exactStep {
            guard LiveRefAlignment.canCheck(exactStep,source,bandMHz),measurementLeadPS != nil
            else {return false}
        }
        if let ps=measurementLeadPS {
            guard !source.rising,bandMHz != nil,LiveRefAlignment.Timing.inRange(ps) else {return false}
        }
        guard source.valid,LiveRefIO.calibrationBand(bandMHz),(-8...8).contains(deltaSteps),abs(biasMV)<=22.5,
              abs(biasMV+2.5*Double(deltaSteps))<=2.5,(0...3.75).contains(maximumMedianErrorMV),
              nodeSteps.count==(exactStep==nil ? 5:1),nodeBiasMV.count==nodeSteps.count else {return false}
        return zip(nodeSteps,nodeBiasMV).allSatisfy {d,z in
            (-8...8).contains(d) && abs(d-deltaSteps)<=1 && abs(z+2.5*Double(d))<4.75
        }
    }
    // Interpolate within the five independently checked nodes only.
    // The requested comparator grid is still the driver's 2.5 mV grid.
    private func interpolate(_ target:Int,_ a:[Double])->Double {
        if let exactStep {return target==exactStep && a.count==1 ? a[0]:0}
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
        let tableMV,beforeMV,afterMV,evenMV,oddMV:Double
        let peerMV:Double?
        var quarterMeansMV:[Double]?=nil
        var source:LiveRefComparator = .ch1Falling
        var bandMHz:UInt32?=nil
        var internalSample:InternalSample?=nil
        var envelopeMV:Double {(evenMV+oddMV)*0.5}
        var meanMV:Double {internalSample?.value ?? envelopeMV}
        var residual:Double {meanMV-tableMV}
        var valid:Bool {
            guard rampValid,abs(residual)<=30 else {return false}
            if let q=internalSample {
                guard !source.rising,bandMHz != nil,q.valid(self) else {return false}
                if q.slewMVPerNS != nil && q.peakMV>=Timing.cut {
                    // The ramp may be above the crossing by an independently
                    // measured dip. Both direct and compensated levels have
                    // to be within 30 mV of the table, even in that case.
                    return abs(q.directMV-tableMV)<=30
                }
            }
            return abs(envelopeMV-tableMV)<=30
        }
        var canMeasureWindow:Bool {
            // Temporary, unchecked level until Window resolves the dip.
            // Neither the fit nor the cache accepts a provisional point.
            internalSample==nil && (valid || (!source.rising && bandMHz==300 && rampValid &&
                (30...48).contains(envelopeMV-tableMV)))
        }
        private var rampValid:Bool {
            let sign:Double=source.rising ? 1:-1
            return source.valid && LiveRefIO.calibrationBand(bandMHz) && (1..<Int(UInt32.max)).contains(ordinal) && reference>0 && reference<1<<61 &&
            (-24...24).contains(steps) && abs(tableMV-Double(steps)*2.5)<1 &&
            abs(evenMV-oddMV)<6 && inputsValid &&
            abs(beforeMV)<160 && abs(afterMV)<160 && (envelopeMV-beforeMV)*sign>4 &&
            (afterMV-envelopeMV)*sign>4
        }
        private var inputsValid:Bool {
            guard let lanes=quarterMeansMV else {return peerMV.map {abs($0)<15} ?? false}
            guard peerMV==nil,bandMHz==nil,internalSample==nil,lanes.count==4,
                  lanes.allSatisfy({$0.isFinite}),let low=lanes.min(),let high=lanes.max() else {return false}
            return high-low<6 && abs((lanes[0]+lanes[2])*0.5-evenMV)<1e-6 &&
                abs((lanes[1]+lanes[3])*0.5-oddMV)<1e-6
        }
        static func measure(_ frame:LiveRefFrame,forWindow:Bool=false)throws->Self {
            let s=frame.settings,quad=s.io.oneChannel != nil
            guard frame.hit,s.diagnostic,s.traverse,!s.batch,s.source.valid,s.correction==nil,
                  s.io.analogCorrection,!s.io.drives,s.io.dcSlot==nil,
                  s.quarter==(quad ? 2:0),s.hysteresis == .automatic,
                  !quad || (!forWindow && s.input==s.io.oneChannel?.input && s.io.bandMHz==nil && frame.quad==nil),
                  s.points==65536,frame.points==s.samples,frame.scales.count==2 else {throw invalid}
            // Equal time aperture (409.6 ns) for either sampling mode.
            // No peer channel exists in a four-core record.
            let y=frame.millivolts(s.input),m=y.count/2,k=y.count/8,n=512*s.density
            guard y.count==s.samples else {throw invalid}
            var sums=[Double](repeating:0,count:4),peer=0.0
            for j in (m-n)..<(m+n) {
                sums[j%4]+=y[j]
                if !quad {peer+=frame.value(j,input:1-s.input)}
            }
            let means=sums.map {$0/Double(n/2)}
            let result=Self(ordinal:frame.ordinal,steps:s.steps,reference:frame.reference,
                tableMV:frame.activeMV,beforeMV:y.prefix(k).reduce(0,+)/Double(k),
                afterMV:y.suffix(k).reduce(0,+)/Double(k),
                evenMV:(means[0]+means[2])*0.5,oddMV:(means[1]+means[3])*0.5,
                peerMV:quad ? nil:peer/Double(2*n),quarterMeansMV:quad ? means:nil,
                source:s.source,bandMHz:s.io.bandMHz)
            guard forWindow ? result.canMeasureWindow : result.valid else {throw invalid}
            return result
        }
    }
    /// A rejected fit is local to this calibration. Driver and transport
    /// failures still follow the normal per-device fault isolation path.
    struct Validation:Sendable {
        let maximumPointMV,maximumMedianMV:Double
        let worstLevelMV:Int
        let medianWithinBound,improved:Bool
        let worstRecord:Int
    }
    struct Rejected:LocalizedError,CustomStringConvertible {
        let sample:Int?
        var source:LiveRefComparator?
        var fit:FitCheck?
        var total=LiveRefAlignment.count
        var validation:Validation?
        var timingIssue:TimingIssue?
        var description:String {
            var text=L("Edge calibration did not pass. No correction was saved.")
            if let source {text=source.label+" · "+text}
            if let sample {text+=" "+L("Checked {0} of {1} steps.",sample,total)}
            if let timingIssue {return text+" "+timingIssue.message}
            func mv(_ value:Double)->String {String(format:"%.3f",value)}
            if let q=validation {
                text+=" "+L("Worst median {0} mV at {1} mV. Largest error {2} mV.",
                            mv(q.maximumMedianMV),q.worstLevelMV,mv(q.maximumPointMV))
                text+=" "+L("The largest error was in record {0}.",q.worstRecord)
                if !q.medianWithinBound || q.maximumPointMV>7.5 {
                    text+=" "+L("Limits are 3.75 mV per median and 7.5 mV per record.")
                }
                if !q.improved {text+=" "+L("The new setting did not reduce the initial bias enough.")}
                return text
            }
            guard let fit,!fit.passed else {return text}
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
    static func canCheck(_ step:Int,_ source:LiveRefComparator,_ bandMHz:UInt32?)->Bool {
        source.valid && targets.contains(step) && Timing.applies(source,bandMHz)
    }
    // All schedules are chosen before the first measurement. An exact
    // check starts from a fresh timing fit. None of the earlier samples
    // can serve as its independent validation.
    static let checksPerLevel=9
    struct Schedule {
        let targets,check:[Int]
        init(_ step:Int?)throws {
            if let step {
                guard LiveRefAlignment.targets.contains(step) else {throw LiveRefAlignment.invalid}
                targets=[step];check=Array(repeating:step,count:checksPerLevel)
            } else {
                targets=LiveRefAlignment.targets;check=LiveRefAlignment.check
            }
        }
        var count:Int {fit.count+3*check.count}
        func index(_ step:Int)->Int {targets.count==1 ? 0:(step+16)/8}
    }
    static var count:Int {fit.count+3*check.count}
    static let exactCount=Timing.controlSteps.count+fit.count+3*checksPerLevel
    static func count(_ source:LiveRefComparator,_ bandMHz:UInt32?)->Int {
        count+(Timing.applies(source,bandMHz) ? Timing.controlSteps.count:0)
    }
    let id:FleetBinding
    let tableSHA256,boot:String
    let points:[Point]
    var timing:Timing?=nil
    var quadInput:Int? {points.first?.quarterMeansMV == nil ? nil:source.input}
    var firstPoint:Point? {timing?.controls.first?.point ?? points.first}
    var bandMHz:UInt32? {points.first?.bandMHz}
    var source:LiveRefComparator = .ch1Falling
    var exactStep:Int?=nil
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
    static func pass(_ rows:[Point],_ number:Int,_ shifts:[Int],_ plan:Schedule)throws->[[Double]] {
        let targets=plan.targets,check=plan.check
        let start=fit.count+number*check.count
        guard rows.count>=start+check.count,shifts.count==targets.count else {throw invalid}
        var errors=[[Double]](repeating:[],count:targets.count)
        for (j,t) in check.enumerated() {
            let pt=rows[start+j], k=plan.index(t)
            guard pt.valid,pt.steps==t+shifts[k] else {throw invalid}
            errors[k].append(pt.meanMV-Double(t)*2.5)
        }
        return errors
    }
    static func settings(_ rows:[Point],pass number:Int,anchor:Double?=nil,plan:Schedule)throws->[Int] {
        let targets=plan.targets
        let (delta,_)=try fitOffset(Array(rows.prefix(fit.count)))
        let base=targets.map{_ in delta}
        if number==0 {return base}
        let original=try pass(rows,0,base,plan)
        let adjacent=original.map {samples->Int in
            let n=delta+(median(samples)<0 ? 1 : -1)
            return (-8...8).contains(n) ? n:2*delta-n
        }
        if number==1 {return adjacent}
        guard number==2 else {throw invalid}
        let alternative=try pass(rows,1,adjacent,plan)
        return targets.indices.map {i in
            guard median(alternative[i].map({abs($0)}))<median(original[i].map({abs($0)})) else {return delta}
            if let anchor {
                // A small improvement in absolute error alone can choose
                // the wrong neighbor when the comparator sees a fast dip.
                let prior=median([anchor,median(original[i])-Double(delta)*2.5,
                                  median(alternative[i])-Double(adjacent[i])*2.5])
                if abs(prior+Double(adjacent[i])*2.5)>=abs(prior+Double(delta)*2.5) {return delta}
            }
            return adjacent[i]
        }
    }
    static func nextStep(_ rows:[Point],anchor:Double?=nil,exactStep:Int?=nil)throws->Int? {
        let plan=try Schedule(exactStep)
        let count=plan.count,check=plan.check
        if rows.count<fit.count {return fit[rows.count]}
        if rows.count==count {return nil}
        guard rows.count<count else {throw invalid}
        let i=rows.count-fit.count,target=check[i%check.count]
        let shifts=try settings(rows,pass:i/check.count,anchor:anchor,plan:plan)
        return target+shifts[plan.index(target)]
    }
    func checked(for module:FleetBinding,boot session:String,hash:String,bandMHz expected:UInt32?=nil,
                 quadInput expectedInput:Int?=nil)throws->LiveRefCorrection {
        let plan=try Schedule(exactStep)
        if let exactStep {
            guard timing != nil,Self.canCheck(exactStep,source,expected),
                  expected != 300 || points.first?.internalSample?.slewMVPerNS != nil else {throw Self.invalid}
        }
        guard id==module,id.valid,boot==session,!session.isEmpty,tableSHA256==hash,hash.utf8.count==64,
              source.valid,bandMHz==expected,points.count==plan.count,
              quadInput==expectedInput,expectedInput==nil || (expected==nil && timing==nil && exactStep==nil),
              points.allSatisfy({$0.valid && $0.source==source && $0.bandMHz==expected &&
                  ($0.quarterMeansMV != nil)==(expectedInput != nil)}),
              zip(points,points.dropFirst()).allSatisfy({$1.ordinal==$0.ordinal+1 && $1.reference>$0.reference})
        else {throw Self.invalid}
        let (delta,bias)=try Self.fitOffset(Array(points.prefix(Self.fit.count)))
        if let timing {try timing.check(points)}
        else if points.contains(where:{$0.internalSample != nil}) {throw Self.invalid}
        let shifts=try Self.settings(points,pass:2,anchor:timing?.anchorMV,plan:plan)
        let errors=try Self.pass(points,2,shifts,plan)
        let medians=errors.map{abs(Self.median($0))}
        guard let worst=medians.max(),let i=medians.firstIndex(of:worst),
              let largest=errors.joined().map({abs($0)}).max() else {throw Self.invalid}
        let verification=Array(points.suffix(plan.check.count))
        let offsets=plan.targets.map {t in
            Self.median(plan.check.indices.filter{plan.check[$0]==t}.map{verification[$0].residual})
        }
        let correction=LiveRefCorrection(deltaSteps:delta,biasMV:bias,maximumMedianErrorMV:worst,
                                         nodeSteps:shifts,nodeBiasMV:offsets,source:source,bandMHz:expected,
                                         measurementLeadPS:timing?.leadPS,exactStep:exactStep,quadInput:quadInput)
        let improved=abs(bias)<5 || worst<abs(bias)*0.75
        guard largest<=7.5,correction.valid,improved else {
            let n=points.count+(timing?.controls.count ?? 0)
            let j=plan.check.indices.max {a,b in
                abs(verification[a].meanMV-Double(plan.check[a])*2.5) <
                    abs(verification[b].meanMV-Double(plan.check[b])*2.5)
            } ?? 0
            let why=Validation(maximumPointMV:largest,maximumMedianMV:worst,
                               worstLevelMV:plan.targets[i]*5/2,medianWithinBound:worst<=3.75,
                               improved:improved,worstRecord:n-plan.check.count+j+1)
            throw Rejected(sample:n,source:source,total:n,validation:why)
        }
        return correction
    }
}

// Only the falling edge at wide input bandwidths has shown a narrow
// transient during the internal DAC sweep. Retain the broad ramp and
// lane checks on every observation, including the holds used for fitting.
extension LiveRefAlignment {
    // A timing rejection can occur before the nine corrected points exist.
    // Carry only the failed check and its scalar observations out of the
    // temporary training windows. Never use this diagnostic as a fit.
    enum TimingIssue:Equatable,Sendable {
        case window,peak(Double),controls(Int),bias(Double),spread(Double)
        case controlLevel(Int),measurement(Int),transients(Int),search(Int)
        case rms(Double),improvement(Double,Double),median(Double)

        var message:String {
            func mv(_ x:Double)->String {String(format:"%.3f",x)}
            switch self {
            case .window:
                return L("The internal edge or its 1,024-sample timing window failed validation.")
            case .peak(let depth):
                return L("The negative peak is {0} mV deep. The limit is 100 mV.",mv(depth))
            case .controls(let n):
                return L("Found {0} quiet readings. At least two must have a negative peak below 8 mV.",n)
            case .bias(let v):
                return L("The timing baseline is {0} mV. The limit is ±22.5 mV.",mv(v))
            case .spread(let v):
                return L("A quiet reading differs from the baseline by {0} mV. The limit is below 4 mV.",mv(v))
            case .controlLevel(let n):
                return L("Control record {0} failed the level check.",n)
            case .measurement(let n):
                return L("Record {0} failed the level or timing check at the fitted instant.",n)
            case .transients(let n):
                return L("Found {0} timing markers. At least two of nine peaks must reach 8 mV.",n)
            case .search(let ps):
                return L("The fitted lead of {0} ps lies outside the open interval from 48 to 80 ns.",ps)
            case .rms(let v):
                return L("Timing fit RMS error is {0} mV. The limit is 4 mV.",mv(v))
            case .improvement(let initial,let fitted):
                return L("RMS error changed from {0} to {1} mV. It must decrease by more than 15%.",mv(initial),mv(fitted))
            case .median(let v):
                return L("The fitted median differs from the baseline by {0} mV. The limit is 4 mV.",mv(v))
            }
        }
    }
    static func timingRejected(_ why:TimingIssue)->Rejected {Rejected(sample:nil,timingIssue:why)}

    struct InternalSample:Codable,Equatable,Sendable {
        let leadPS:Int
        let peakMV,evenMV,oddMV:Double
        var slewMVPerNS:Double?=nil
        var peakLeadPS:Int?=nil
        var directMV:Double {(evenMV+oddMV)*0.5}
        // Local first-order time-walk estimate for the internal 300 MHz
        // falling stimulus. The coefficient is fixed before any sweep.
        // The time adjustment is at most one sample, the voltage at most
        // 4 mV. Nothing here changes the event time or recorded samples.
        static func walkMV(_ s:Double)->Double {
            let dtNS=min(0.15,max(-0.40,-0.35-0.0105*s))
            return min(4,max(-4,dtNS*s))
        }
        var value:Double {directMV+(slewMVPerNS.map(Self.walkMV) ?? 0)}
        func valid(_ point:Point)->Bool {
            if let s=slewMVPerNS {
                let drop=point.envelopeMV-directMV
                guard point.bandMHz==300,Timing.inRange(leadPS),abs(s)<=40,
                      (-30...48).contains(point.envelopeMV-point.tableMV) else {return false}
                if peakMV>=Timing.cut {
                    // The trigger pipeline can move after a cold start.
                    // Check the measured dip in this frame, not an absolute
                    // delay learned with a previous driver binding.
                    guard let peakLeadPS,(32000...96800).contains(peakLeadPS),
                          (-800...3600).contains(leadPS-peakLeadPS),
                          drop >= -6,drop<=peakMV+6 else {return false}
                } else if s != 0 || peakLeadPS != nil {return false}
            } else if peakLeadPS != nil {return false}
            guard Timing.inRange(leadPS),Timing.validPeak(peakMV),abs(evenMV-oddMV)<6 else {return false}
            if peakMV<Timing.cut {return evenMV==point.evenMV && oddMV==point.oddMV}
            // The interpolated value must be compatible with the
            // underlying unshifted ramp and the negative excursion.
            return value>=point.envelopeMV-peakMV-6 && value<=point.envelopeMV+6
        }
    }
    struct Control:Codable,Equatable,Sendable {
        let point:Point
        let peakMV:Double
    }

    // Only the temporary training windows contain samples. The cache
    // holds scalar measurements and aggregate error scores for the fit.
    struct Window {
        let point:Point
        let offsetPS,peakMV:Double
        let peakLeadPS:Int?
        private let y:[Double]
        init(_ point:Point,_ values:[Double],_ offsetPS:Double)throws {
            guard point.canMeasureWindow,Timing.applies(point.source,point.bandMHz),
                  values.count==1024,(0..<800).contains(offsetPS),values.allSatisfy({$0.isFinite && abs($0)<250})
            else {throw invalid}
            self.point=point
            self.offsetPS=offsetPS
            y=values
            let center=point.envelopeMV
            guard abs(values.reduce(0,+)/1024-center)<1e-6 else {throw invalid}
            var moment=0.0
            for j in values.indices {moment+=(Double(j)-511.5)*values[j]}
            let slope=moment/89_478_400.0
            var peak=0.0
            // 32 to 96 ns ahead of REF. An unrelated impulse near the
            // other end of the 409.6 ns window is not a timing marker.
            var index=272
            for j in 272...432 {
                let depth=center+(Double(j)-511.5)*slope-values[j]
                if depth>peak {peak=depth;index=j}
            }
            guard Timing.validPeak(peak) else {throw timingRejected(.peak(peak))}
            peakMV=peak
            peakLeadPS=peak>=Timing.cut ? (512-index)*400+Int(offsetPS.rounded()):nil
        }
        init(_ frame:LiveRefFrame)throws {
            do {
                let point=try Point.measure(frame,forWindow:true)
                guard let time=frame.timing,time.divisor==1 else {throw invalid}
                let j=frame.points/2-512
                try self.init(point,(j..<j+1024).map{frame.value($0,input:point.source.input)},time.nominalOffsetPS)
            } catch let cause as Rejected where cause.timingIssue==nil {
                throw timingRejected(.window)
            }
        }
        func pick(_ ps:Int)throws->Point {
            guard (47000...81000).contains(ps) else {throw invalid}
            let z=512+(offsetPS-Double(ps))/400
            // Interpolate each lane on its own 800 ps grid, then average
            // one symmetric pair per lane. Both estimates have the same
            // time origin even on a steep edge.
            func value(_ t:Double,_ lane:Int)->Double {
                let k=Int((t-Double(lane))/2)*2+lane
                return y[k]+(t-Double(k))/2*(y[k+2]-y[k])
            }
            func level(_ lane:Int)->Double {(value(z-1,lane)+value(z+1,lane))/2}
            var q=point
            if point.bandMHz==300 {
                let calm=peakMV<Timing.cut
                // Centered difference on the same 800 ps per-lane grid.
                // Evaluate both columns over the same aperture. Linear
                // interpolation at a single point smooths one column much
                // more than the other when the event falls on a sample.
                func cubic(_ t:Double,_ lane:Int)->Double {
                    let k=Int((t-Double(lane))/2)*2+lane
                    let u=(t-Double(k))/2
                    let left=y[k-2]-2*y[k]+y[k+2]
                    let right=y[k]-2*y[k+2]+y[k+4]
                    return value(t,lane)-u*(1-u)*((2-u)*left+(1+u)*right)/6
                }
                func average(_ lane:Int)->Double {
                    (cubic(z-1,lane)+cubic(z,lane)+cubic(z+1,lane))/3
                }
                func diff(_ lane:Int)->Double {value(z+1,lane)-value(z-1,lane)}
                q.internalSample=InternalSample(leadPS:ps,peakMV:peakMV,
                    evenMV:calm ? point.evenMV:average(0),oddMV:calm ? point.oddMV:average(1),
                    slewMVPerNS:calm ? 0:(diff(0)+diff(1))/1.6,peakLeadPS:peakLeadPS)
            } else {
                q.internalSample=InternalSample(leadPS:ps,peakMV:peakMV,
                    evenMV:peakMV<Timing.cut ? point.evenMV:level(0),
                    oddMV:peakMV<Timing.cut ? point.oddMV:level(1))
            }
            return q
        }
    }

    struct Timing:Codable,Equatable,Sendable {
        static let controlSteps=[24,22,20,24,20,22]
        static let cut=8.0
        static func validPeak(_ v:Double)->Bool {(0...100).contains(v)}
        static func applies(_ source:LiveRefComparator,_ bandMHz:UInt32?)->Bool {
            source.valid && !source.rising && (bandMHz==175 || bandMHz==300)
        }
        static func inRange(_ ps:Int)->Bool {ps>48000 && ps<80000 && ps%20==0}
        let controls:[Control]
        let anchorMV:Double
        let leadPS:Int
        let coarse,fine:[Int]
        static func anchor(_ rows:[Control])throws->Double {
            let values=rows.compactMap {q -> Double? in
                guard validPeak(q.peakMV),q.peakMV<cut else {return nil}
                return q.point.envelopeMV-q.point.tableMV
            }.sorted()
            guard values.count>=2 else {throw timingRejected(.controls(values.count))}
            guard values.allSatisfy({$0.isFinite}) else {throw invalid}
            let v=(values[(values.count-1)/2]+values[values.count/2])/2
            guard abs(v)<=22.5 else {throw timingRejected(.bias(v))}
            let largest=values.map{abs($0-v)}.max()!
            guard largest<4 else {throw timingRejected(.spread(largest))}
            return v
        }
        static func error(_ rows:[Point],_ anchor:Double)->Int {
            let total=rows.reduce(0.0) {s,p in let a=p.residual-anchor;return s+a*a}
            return Int((total/Double(rows.count)*1e6).rounded())
        }
        private static func minimum(_ scores:[Int],_ n:Int)throws->Int {
            guard scores.count==n,scores.allSatisfy({(0...1000000000000).contains($0)}),
                  let low=scores.min(),let index=scores.firstIndex(of:low) else {throw invalid}
            return index
        }
        // Both scores are mean squared errors in square microvolts.
        // Compare the original integer scores before formatting any RMS.
        static func verifyErrors(_ score:Int,baseline:Int,deviation:Double)throws {
            guard score>=0,baseline>=0,deviation.isFinite,deviation>=0 else {throw invalid}
            func rms(_ value:Int)->Double {sqrt(Double(value))/1000}
            guard score<=16000000 else {throw timingRejected(.rms(rms(score)))}
            guard Double(score)<0.85*0.85*Double(baseline) else {
                throw timingRejected(.improvement(rms(baseline),rms(score)))
            }
            guard deviation<=4 else {throw timingRejected(.median(deviation))}
        }
        static func estimate(_ windows:[Window])throws->(Timing,[Point]) {
            guard windows.count==controlSteps.count+fit.count else {throw invalid}
            let input=windows.map{Control(point:$0.point,peakMV:$0.peakMV)}
            let refs=Array(input.prefix(controlSteps.count))
            let shifts=windows.suffix(fit.count)
            let anchor=try anchor(refs+input.suffix(fit.count).filter{$0.point.steps==16})
            func measurements(_ lead:Int)throws->[Point] {try shifts.map{try $0.pick(lead)}}
            func cost(_ ps:Int)throws->Int {try error(measurements(ps),anchor)}
            let coarse=try stride(from:48000,through:80000,by:200).map(cost)
            let center=48000+200*(try minimum(coarse,161))
            let fine=try stride(from:center-180,through:center+180,by:20).map(cost)
            let lead=center-180+20*(try minimum(fine,19))
            let t=Self(controls:refs,anchorMV:anchor,leadPS:lead,coarse:coarse,fine:fine)
            let rows=try measurements(lead)
            try t.check(rows)
            return (t,rows)
        }
        func check(_ rows:[Point])throws {
            guard let first=rows.first,Self.applies(first.source,first.bandMHz),rows.count>=fit.count,
                  controls.map({$0.point.steps})==Self.controlSteps,
                  controls.allSatisfy({$0.point.source==first.source &&
                      $0.point.bandMHz==first.bandMHz && $0.point.internalSample==nil && Self.validPeak($0.peakMV)}),
                  rows.allSatisfy({$0.internalSample?.leadPS==leadPS &&
                      ($0.internalSample?.slewMVPerNS != nil)==(first.internalSample?.slewMVPerNS != nil) &&
                      $0.source==first.source && $0.bandMHz==first.bandMHz}) else {throw invalid}
            if let i=controls.firstIndex(where:{!$0.point.valid}) {throw timingRejected(.controlLevel(i+1))}
            let training=Array(rows.prefix(fit.count))
            let markers=training.filter{($0.internalSample?.peakMV ?? 0)>=Self.cut}.count
            guard markers>=2 else {throw timingRejected(.transients(markers))}
            guard leadPS%20==0 else {throw invalid}
            guard Self.inRange(leadPS) else {throw timingRejected(.search(leadPS))}
            if let i=rows.firstIndex(where:{!$0.valid}) {throw timingRejected(.measurement(controls.count+i+1))}
            let all=controls.map{$0.point}+rows
            guard zip(all,all.dropFirst()).allSatisfy({$0.ordinal+1==$1.ordinal && $0.reference<$1.reference})
            else {throw invalid}
            let extra=training.compactMap {p -> Control? in
                guard p.steps==16,let q=p.internalSample else {return nil}
                return Control(point:p,peakMV:q.peakMV)
            }
            let center=48000+200*(try Self.minimum(coarse,161))
            let k=try Self.minimum(fine,19)
            let reference=try Self.anchor(controls+extra)
            let smooth=training.map {p -> Point in var q=p;q.internalSample=nil;return q}
            guard training.map({$0.steps})==fit,abs(reference-anchorMV)<1e-7,
                  leadPS==center-180+20*k,fine[9]==coarse[(center-48000)/200],
                  fine[k]==Self.error(training,reference) else {throw invalid}
            let deviation=abs(median(training.map{$0.residual})-reference)
            try Self.verifyErrors(fine[k],baseline:Self.error(smooth,reference),deviation:deviation)
        }
    }
}
