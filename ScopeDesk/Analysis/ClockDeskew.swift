import Foundation

/// The source and receiver already share a frequency reference. A
/// same-node pilot measures their relative end-to-end sampling error.
/// Integer delay belongs to the replay filter. Only the fractional
/// remainder modulo one 400 ps sample is sent to the oscillator.
enum ClockDeskew {
    typealias DSP=InterleaveDSP
    static let nominalHz=100e6
    static let referenceHz=10e6
    static let periodPS=400.0
    static let ditherPS=100.0
    static let tolerancePS=12.0
    static func wrap(_ ps:Double) -> Double {
        ps.remainder(dividingBy:periodPS)
    }
    enum Reject:Error {case carrier, repeatability, response, verification}

    /// A transient in the middle of a record could leave both outer
    /// thirds unchanged. A change as large as the test step must stop
    /// the sequence. Check the fitted drift over the same two-thirds
    /// baseline as the existing test on the outer blocks.
    static func steady(_ trace:DSP.PhaseTrace?) -> Bool {
        guard let trace else {return false}
        let n=Double(DSP.PhaseTrace.windows)
        let change=trace.fitChangePS*(2/3.0)*n/(n-1)
        return trace.minCoherence>0.98 && trace.peakPS<ditherPS && abs(change)<=25
    }

    struct Measurement:Codable,Equatable,Sendable {
        let epoch:Int64
        let hz,delayPS:Double
        let segmentsPS:[Double]
        let residualPS:Double
        let maxScatterPS:Double

        /// Keep a single branch within a record. At 100 MHz one cycle
        /// spans 25 nominal samples. This check does not identify which
        /// cycle is common to the two inputs.
        init(epoch:Int64,hz:Double,delayPS:Double,segmentsPS:[Double]) throws {
            guard (hz==PulsePilot.hz ? abs(delayPS)<100000:((99.95e6...100.05e6).contains(hz) || abs(hz-referenceHz)<=250)),delayPS.isFinite,
                  abs(delayPS)<=1e12/hz/2+1e-6,segmentsPS.count==4,
                  segmentsPS.allSatisfy(\.isFinite) else {throw Reject.carrier}
            let scatter=segmentsPS.map{abs($0-delayPS)}.max() ?? .infinity
            guard scatter<=tolerancePS,abs(segmentsPS.reduce(0,+)/4-delayPS)<0.01
            else {throw Reject.repeatability}
            self.epoch=epoch;self.hz=hz;self.delayPS=delayPS;self.segmentsPS=segmentsPS
            maxScatterPS=scatter;residualPS=wrap(delayPS)
        }

        init(_ readings:[(DSP.Origin,DSP.Reading)]) throws {
            guard readings.count==4 else {throw Reject.carrier}
            // Disjoint train/test pairs. Each fit independently validates
            // both odd/even gain and aperture, before any clock operation.
            _=try DSP.Alignment.fit(Array(readings.prefix(2)))
            _=try DSP.Alignment.fit(Array(readings.suffix(2)))
            let fit=try DSP.Alignment.fit(readings)
            var values=[Double]()
            for (o,v) in readings {
                guard ClockDeskew.steady(v.phaseTrace),let phase=v.relativePhaseRad,let drift=v.phaseDriftRad,
                      abs(v.hz/fit.calibrationHz-1)<0.0001,
                      abs(drift)*1e12/(v.hz*DSP.tau)<=25 else {throw Reject.repeatability}
                let predicted=try fit.delay(at:o)
                let diff=DSP.wrap(phase-predicted*v.hz*DSP.tau*1e-12)
                values.append(fit.delayPS+diff*1e12/(v.hz*DSP.tau))
            }
            try self.init(epoch:fit.clockEpoch,hz:fit.calibrationHz,delayPS:fit.delayPS,segmentsPS:values)
        }

        func checked() throws {
            guard self == (try Measurement(epoch:epoch,hz:hz,delayPS:delayPS,segmentsPS:segmentsPS))
            else {throw Reject.verification}
        }
        func change(from other:Self) throws -> Double {
            try checked();try other.checked()
            let (dt,overflow)=epoch.subtractingReportingOverflow(other.epoch)
            guard !overflow,(-1...1).contains(dt),abs(hz/other.hz-1)<0.0001 else {throw Reject.repeatability}
            if hz==PulsePilot.hz {return wrap(delayPS-other.delayPS)}
            // A one-tick borrow is 6400 ps, exactly 16 samples. Near a
            // pilot cycle boundary, unwrap the difference using the mean
            // observed carrier period before taking its sample remainder.
            let cycle=2e12/(hz+other.hz)
            return wrap((delayPS-other.delayPS).remainder(dividingBy:cycle))
        }
    }

    struct Correction:Codable,Equatable,Sendable {
        let responsePS:Double
        let sign:Int
        let commandFS:Int
        init(before:Measurement,trial:Measurement) throws {
            let response=try trial.change(from:before)
            guard abs(abs(response)-ditherPS)<=15 else {throw Reject.response}
            responsePS=response
            sign=response>0 ? 1:-1
            // Use the board's calibrated physical step size. Estimating a
            // slope from one noisy measurement would amplify pilot noise.
            commandFS=Int((-trial.residualPS*Double(sign)*1000).rounded())
            guard abs(commandFS)<=200000 else {throw Reject.response}
        }
        func verify(trial:Measurement,final:Measurement) throws {
            let observed=try final.change(from:trial)
            guard sign==1 || sign == -1,(-200000...200000).contains(commandFS),
                  abs(wrap(observed-Double(commandFS*sign)*0.001))<=15,
                  abs(final.residualPS)<=tolerancePS,
                  final.segmentsPS.allSatisfy({abs(wrap($0))<=20})
            else {throw Reject.verification}
        }
    }

    /// Strict planning inputs allow the same decision to be reproduced
    /// from the saved raw records, independently of the hardware session.
    static func plan(_ observations:[Measurement]) throws -> (fs:Int,fit:Correction?) {
        switch observations.count {
        case 0:return (0,nil)
        case 1:
            try observations[0].checked()
            return (100000,nil)
        case 2,3:
            let fit=try Correction(before:observations[0],trial:observations[1])
            if observations.count==2 {return (fit.commandFS,fit)}
            try fit.verify(trial:observations[1],final:observations[2])
            return (0,fit)
        default:throw Reject.verification
        }
    }
}
