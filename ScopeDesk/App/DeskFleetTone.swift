import Foundation
import Accelerate

/// Full-rate shared Buffer only. An input delayed by +t has an IQ phase
/// difference of -ωt. Retain the principal branch with that sign convention
/// exposed as a phase *lag*. No tick count or analog cable length disambiguates
/// the number of cycles, and no correction escapes the selected segment.
struct FleetTone: Encodable,Sendable {
    typealias DSP=InterleaveDSP
    static let frequencies=2e6...500e6
    // Four non-overlapping regions cover ~79% of a full-rate segment.
    // Average 64 phasors per ADC even for sub-code carriers.
    static let width=2*DSP.block*64
    // At 2 MHz (with the estimator's 2.5% search tolerance) the largest
    // principal shift is 321 ADC groups, plus 40 for the Blackman FIR.
    static let guardSamples=768
    static let training=[0,2],validation=[1,3]

    struct Check:Encodable,Sendable {
        let window:Int
        let residualPS:Double
        let residualPair:DSP.Pair
        let coherence:Double
    }
    let requestedHz:Double
    let measuredHz:Double
    let delayPS:Double
    let phaseLagDegrees:Double
    let commonCode:Double
    let pair:DSP.Pair
    let windowFrequenciesHz:[Double]
    let windowLagsDegrees:[Double]
    let minimumPeakCode:Double
    let minimumTonePowerFraction:Double
    let minimumCoherence:Double
    let validationChecks:[Check]
    var residualPS:Double {validationChecks.map {abs($0.residualPS)}.max() ?? 0}

    /// Keep the common zero and both filters fixed across all pages.
    struct Correction:Sendable {
        let filters:[DSP.Filter]
        let center:Double
        init(_ pair:DSP.Pair,center:Double,delayPS:Double) throws {
            self.center=center
            filters=try [false,true].map {try DSP.Filter(pair:pair,odd:$0,delayPS:-delayPS)}
        }
        func apply(_ x:[[Double]]) throws -> [[Double]] {
            let margin=FleetTone.guardSamples/2
            guard x.count==2,x[0].count==x[1].count,x[0].count>margin*2 else {throw FleetPhase.Failure.extent}
            let region=margin..<(x[0].count-margin)
            return try filters.indices.map {i in try filters[i].run(x[i],region,commonZero:center)}
        }
    }
    var correction:Correction {
        get throws {try Correction(pair,center:commonCode,delayPS:delayPS)}
    }

    static func split(_ samples:[Double]) throws -> [[Double]] {
        guard !samples.isEmpty,samples.count%2==0 else {throw FleetPhase.Failure.extent}
        let n=samples.count/2
        var a=[Double](),b=[Double]()
        a.reserveCapacity(n)
        b.reserveCapacity(n)
        for i in 0..<n {
            a.append(samples[2*i])
            b.append(samples[2*i+1])
        }
        return [a,b]
    }

    func corrected(_ samples:[Double]) throws -> [Double] {
        let lanes=try correction.apply(Self.split(samples))
        var data=[Double]()
        data.reserveCapacity(2*lanes[0].count)
        for i in lanes[0].indices {
            data.append(lanes[0][i])
            data.append(lanes[1][i])
        }
        return data
    }

    struct Windows {
        let points:[[[Double]]]
        init(_ raw:[[Double]]) throws {
            guard raw.count==4,raw.allSatisfy({$0.count==width+2*guardSamples}) else {throw FleetPhase.Failure.extent}
            points=try raw.map(FleetTone.split)
        }
    }

    static func fit(_ windows:Windows,near hz:Double,reference:(Windows,FleetTone)?=nil) throws -> FleetTone {
        guard frequencies.contains(hz),reference.map({$0.1.requestedHz==hz}) ?? true else {
            throw FleetPhase.Failure.extent
        }
        do {
            var fractions=[Double]()
            let raw=try windows.points.indices.map {i -> DSP.Reading in
                try Task.checkCancellation()
                let lanes=(reference?.0.points[i] ?? [])+windows.points[i]
                let x=try DSP.measure(lanes,near:hz)
                // The shared fitter rejects peaks ≤ 0.25 code on any ADC.
                // Coherent integration can resolve a tone below one code.
                // Also require it to carry at least 10% of each ADC's AC
                // power so a coherent but unrelated spur cannot steer the fit.
                for j in lanes.indices {
                    var dc=0.0,ms=0.0
                    let count=vDSP_Length(lanes[j].count)
                    vDSP_meanvD(lanes[j],1,&dc,count)
                    vDSP_measqvD(lanes[j],1,&ms,count)
                    let ac=ms-dc*dc
                    let fraction=x.peaksCode[j]*x.peaksCode[j]/(2*ac)
                    guard ac>0,fraction.isFinite,fraction>=0.1 else {throw FleetPhase.Failure.signal}
                    fractions.append(min(1,fraction))
                }
                guard x.minCoherence>=0.99 else {throw FleetPhase.Failure.coherence}
                return x
            }
            let channel=reference==nil ? 0:1
            let pairs=raw.map {$0.pairs[channel]}
            let pair=try DSP.Pair.average(training.map {pairs[$0]})
            let center=training.map {raw[$0].commonCode[channel]}.reduce(0,+)/Double(training.count)
            let frequency=training.map {raw[$0].hz}.reduce(0,+)/Double(training.count)
            let lags=raw.map {-($0.relativePhaseRad ?? 0)}
            let lag=try DSP.meanAngle(training.map {lags[$0]})
            let toPS=1e12/(DSP.tau*frequency)
            let delay=lag*toPS
            guard raw.allSatisfy({abs($0.hz/frequency-1)<0.0005}),
                  training.allSatisfy({abs(DSP.wrap(lags[$0]-lag))*toPS<20}) else {
                throw FleetPhase.Failure.drift
            }
            let filters=try Correction(pair,center:center,delayPS:delay)
            let referenceFilter=try reference?.1.correction
            let checks=try validation.map {i -> Check in
                try Task.checkCancellation()
                var lanes=[[Double]]()
                if let reference,let referenceFilter {
                    lanes=try referenceFilter.apply(reference.0.points[i])
                }
                lanes+=try filters.apply(windows.points[i])
                let checked=try DSP.measure(lanes,near:hz,raw:false)
                let residual = -(checked.relativePhaseRad ?? 0)*1e12/(DSP.tau*checked.hz)
                let remaining=checked.pairs[channel]
                guard checked.minCoherence>=0.99,abs(residual)<20,
                      abs(remaining.skewPS)<15,abs(log(remaining.oddOverEven))<0.025,
                      abs(remaining.oddMinusEvenCode)<1.5 else {throw FleetPhase.Failure.drift}
                return Check(window:i,residualPS:residual,residualPair:remaining,coherence:checked.minCoherence)
            }
            return Self(requestedHz:hz,measuredHz:frequency,delayPS:delay,phaseLagDegrees:lag*360/DSP.tau,
                        commonCode:center,pair:pair,windowFrequenciesHz:raw.map(\.hz),
                        windowLagsDegrees:lags.map {$0*360/DSP.tau},
                        minimumPeakCode:raw.flatMap(\.peaksCode).min() ?? 0,
                        minimumTonePowerFraction:fractions.min() ?? 0,
                        minimumCoherence:raw.map(\.minCoherence).min() ?? 0,validationChecks:checks)
        } catch let e as DSP.Failure {
            switch e {
            case .clipped,.weak:throw FleetPhase.Failure.signal
            case .geometry,.invalidDelay:throw FleetPhase.Failure.extent
            case .ambiguous,.mismatch:throw FleetPhase.Failure.ambiguous
            case .unstable:throw FleetPhase.Failure.coherence
            }
        }
    }
}

extension FleetTone {
    /// The lag for resampling the recorded arrays includes their individual
    /// trigger positions. Remove that contribution only when comparing phases
    /// across segments. Never treat absolute timestamps as a shared epoch.
    struct Observation:Encodable,Sendable {
        let segment:Int
        let origin:DSP.Origin?
        let firstTickDelta:Int64?
        let geometryPS:Double
        let measuredHz:Double
        let arrayLagPS:Double
        let normalizedLagRad:Double
        let normalizedLagPS:Double
        let maxResidualPS:Double
        let pair:DSP.Pair
        let inputSHA256:String

        init(segment:Int,tone:FleetTone,source:[FullAnalogRecord],listener:[FullAnalogRecord]?,
             digest:String) throws {
            guard source.indices.contains(segment) else {throw FleetPhase.Failure.extent}
            if let listener {
                guard listener.count==source.count,let baseline=source[0].phaseOrigin(to:listener[0]),
                      let edge=source[segment].phaseOrigin(to:listener[segment]) else {
                    throw FleetPhase.Failure.extent
                }
                let event=DSP.Origin(senderGroup:edge.sender,receiverGroup:edge.listener,tickDelta:edge.ticks)
                origin=event
                firstTickDelta=baseline.ticks
                geometryPS=try event.geometricPS(reference:baseline.ticks)
            } else {
                origin=nil
                firstTickDelta=nil
                geometryPS=0
            }
            self.segment=segment+1
            measuredHz=tone.measuredHz
            arrayLagPS=tone.delayPS
            let radiansPerPS=DSP.tau*measuredHz*1e-12
            normalizedLagRad=DSP.wrap((arrayLagPS+geometryPS)*radiansPerPS)
            normalizedLagPS=normalizedLagRad/radiansPerPS
            maxResidualPS=tone.residualPS
            pair=tone.pair
            inputSHA256=digest
        }
    }

    struct Series:Encodable,Sendable {
        let port:Int
        let input:Int
        let observations:[Observation]
        let averagePair:DSP.Pair?
        let meanLagPS:Double?
        let maxDeviationPS:Double?
        let wholeCyclesResolved=false
        let hardwarePhaseVerified=false
        var consistent:Bool {meanLagPS != nil && averagePair != nil}
        init(port:Int,input:Int,observations:[Observation]) throws {
            guard let first=observations.first,[2,4,8,16].contains(observations.count),
                  observations.enumerated().allSatisfy({i,x in
                      x.segment==i+1 && x.firstTickDelta==first.firstTickDelta &&
                      x.measuredHz.isFinite && x.measuredHz>0
                  }) else {throw FleetPhase.Failure.extent}
            self.port=port
            self.input=input
            self.observations=observations
            averagePair=try? DSP.Pair.average(observations.map(\.pair))
            let hz=observations.map(\.measuredHz).reduce(0,+)/Double(observations.count)
            if observations.allSatisfy({abs($0.measuredHz/hz-1)<0.0005}),
               let center=try? DSP.meanAngle(observations.map(\.normalizedLagRad)) {
                let toPS=1e12/(DSP.tau*hz)
                let peak=observations.map {abs(DSP.wrap($0.normalizedLagRad-center))*toPS}.max()!
                maxDeviationPS=peak
                meanLagPS=peak<20 ? center*toPS:nil
            } else {
                maxDeviationPS=nil
                meanLagPS=nil
            }
        }
    }
}
