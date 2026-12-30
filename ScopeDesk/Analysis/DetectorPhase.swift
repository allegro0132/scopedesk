import Foundation

/// Internal TDC measurements of the sampling clocks. The estimator is
/// deliberately independent of the BNC deskew and timestamp display.
/// A whole ADC period is unobservable. Never use this as a frame shift.
enum DetectorPhase {
    enum Reject:Error {case count, saturation, unstable, drift, pilot, range, residual}
    static let period=400.0
    static func wrap(_ ps:Double)->Double {
        let x=ps.remainder(dividingBy:period)
        return x==200 ? -200:x
    }
    private static func center(_ values:[Double])throws->(Double,Double) {
        let scale = 2 * Double.pi / period
        let angles=values.map {wrap($0)*scale}
        let x=angles.reduce(0.0){$0+cos($1)},y=angles.reduce(0.0){$0+sin($1)}
        let length=hypot(x,y)/Double(values.count)
        guard length>=0.90 else {throw Reject.unstable}
        return (wrap(atan2(y,x)/scale),length)
    }
    struct Level:Encodable,Sendable {
        let phasePS:Double
        let blocksPS:[Double]
        let envelopePS:Double
        init(_ ps:Double,_ blocks:[Double],limit:Double)throws {
            phasePS=wrap(ps)
            blocksPS=blocks.map(wrap)
            guard blocksPS.count==4,phasePS.isFinite,blocksPS.allSatisfy(\.isFinite) else {throw Reject.count}
            let center=phasePS
            envelopePS=blocksPS.map{abs(wrap($0-center))}.max() ?? .infinity
            guard envelopePS<=limit else {throw Reject.drift}
        }
        func change(from prior:Level)throws->Level {
            try Level(phasePS-prior.phasePS,zip(blocksPS,prior.blocksPS).map(-),limit:20)
        }
        func unmoved()throws {
            guard abs(phasePS)<=12,blocksPS.allSatisfy({abs($0)<=20}) else {throw Reject.drift}
        }
        func checkPilot()throws {
            let expected=phasePS>0 ? 100.0:-100.0
            guard abs(expected-phasePS)<=15,blocksPS.allSatisfy({abs(wrap($0-expected))<=25})
            else {throw Reject.pilot}
        }
    }
    struct Channel:Encodable,Sendable {
        let level:Level
        let firstPS,concentration,rmsPS,maxPS:Double
        let count=32
        init(_ ps:[Double],clipped:Int)throws {
            guard ps.count==33,ps.allSatisfy(\.isFinite) else {throw Reject.count}
            guard clipped==0 else {throw Reject.saturation}
            firstPS=wrap(ps[0])
            // The first validated pulse starts the measurement. Never
            // omit any of the following four contiguous groups of eight.
            let values=Array(ps.dropFirst())
            let (average,result)=try center(values)
            let residual=values.map{wrap($0-average)}
            concentration=result
            rmsPS=sqrt(residual.reduce(0){$0+$1*$1}/32)
            maxPS=residual.map(abs).max() ?? .infinity
            guard maxPS<=80 else {throw Reject.unstable}
            let groups=try stride(from:0,to:32,by:8).map{try center(Array(values[$0..<$0+8])).0}
            level=try Level(average,groups,limit:12)
        }
    }
    struct Round:Encodable,Sendable {
        let source,listener:Channel
        let difference:Level
        init(_ a:Channel,_ b:Channel)throws {
            source=a;listener=b
            difference=try b.level.change(from:a.level)
        }
        /// A new pulse train after both 64-event batches, with no DAC
        /// change. Require two stable channels as well as a stable difference.
        func recheck(after prior:Round)throws->Double {
            try source.level.change(from:prior.source.level).unmoved()
            try listener.level.change(from:prior.listener.level).unmoved()
            let delta=try difference.change(from:prior.difference)
            guard abs(difference.phasePS)<=6,abs(delta.phasePS)<=6,
                  difference.blocksPS.allSatisfy({abs($0)<=12}),
                  delta.blocksPS.allSatisfy({abs($0)<=12}) else {throw Reject.drift}
            return delta.phasePS
        }
    }
    /// One local secant update is useful where the gain near the final
    /// DAC code differs from that of the +100 ps pilot. Never change
    /// branches. A failed or noisy measurement cannot request another write.
    struct Refinement:Encodable,Sendable {
        let previousPS,localGain,targetPS:Double
        let commandFS:Int
        init?(fit:Fit,center:Round,pilot:Round,corrected:Round,actualPS:Double)throws {
            try fit.verify(center:center,pilot:pilot,final:corrected,actualPS:actualPS)
            let error=corrected.difference.phasePS
            guard abs(error)>4,corrected.difference.blocksPS.allSatisfy({$0*error>0}) else {return nil}
            let travel=actualPS-fit.pilotPS
            let observed=try corrected.difference.change(from:pilot.difference)
            let predicted=travel*fit.gain
            let unwrapped=predicted+wrap(observed.phasePS-predicted)
            let slope=abs(travel)>=50 ? unwrapped/travel:fit.gain
            guard (0.85...1.15).contains(abs(slope)),slope*fit.gain>0 else {return nil}
            let amount=Int((-1000*error/slope).rounded())
            let target=actualPS+Double(amount)/1000
            guard (1...16000).contains(abs(amount)),(0.05...399.95).contains(target) else {return nil}
            previousPS=actualPS;localGain=slope;targetPS=target;commandFS=amount
        }
        func verify(center:Round,pilot:Round,corrected:Round,final:Round,actualPS:Double)throws {
            guard actualPS.isFinite,abs(actualPS-targetPS)<=0.02 else {throw Reject.range}
            for prior in [center,pilot,corrected] {
                try final.source.level.change(from:prior.source.level).unmoved()
            }
            let shift=try final.difference.change(from:corrected.difference)
            let predicted=(actualPS-previousPS)*localGain
            guard abs(wrap(shift.phasePS-predicted))<=5,shift.phasePS*predicted>0,
                  abs(final.difference.phasePS)<=4,
                  final.difference.blocksPS.allSatisfy({abs($0)<=12}) else {throw Reject.residual}
        }
    }
    /// Infer direction and local sensitivity from the isolated +100 ps
    /// command. Use the absolute code offset from zero when the correction
    /// crosses the end of the DAC range. The final packet is independent.
    struct Fit:Encodable,Sendable {
        let sourceDrift,listenerChange,relativeChange:Level
        let pilotPS,gain,targetPS:Double
        let commandFS:Int
        init(center a:Round,pilot b:Round,actualPS:Double)throws {
            guard actualPS.isFinite,abs(actualPS-100)<=0.02 else {throw Reject.range}
            sourceDrift=try b.source.level.change(from:a.source.level)
            try sourceDrift.unmoved()
            listenerChange=try b.listener.level.change(from:a.listener.level)
            relativeChange=try b.difference.change(from:a.difference)
            try listenerChange.checkPilot()
            try relativeChange.checkPilot()
            guard listenerChange.phasePS*relativeChange.phasePS>0 else {throw Reject.pilot}
            pilotPS=actualPS
            gain=relativeChange.phasePS/pilotPS
            let directed=wrap(-a.difference.phasePS*(gain>0 ? 1:-1))
            let phase=directed<0 ? directed+period:directed
            let requested=phase/abs(gain)
            guard (0..<period).contains(requested) else {throw Reject.range}
            commandFS=Int((wrap(requested-pilotPS)*1000).rounded())
            guard (-200000...200000).contains(commandFS) else {throw Reject.range}
            let next=pilotPS+Double(commandFS)*0.001
            targetPS=next<0 ? next+period:next>=period ? next-period:next
            guard abs(targetPS-requested)<0.001 else {throw Reject.range}
        }
        func verify(center a:Round,pilot b:Round,final c:Round,actualPS:Double)throws {
            guard actualPS.isFinite,actualPS>=0,actualPS<=period+0.02,
                  abs(actualPS-targetPS)<=0.02 else {throw Reject.range}
            try c.source.level.change(from:a.source.level).unmoved()
            try c.source.level.change(from:b.source.level).unmoved()
            let observed=try c.difference.change(from:b.difference)
            let predicted=(actualPS-pilotPS)*gain
            guard abs(wrap(observed.phasePS-predicted))<=15,
                  abs(c.difference.phasePS)<=12,c.difference.blocksPS.allSatisfy({abs($0)<=20})
            else {throw Reject.residual}
        }
    }
}
