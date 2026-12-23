import Foundation

/// Stages 1...4 close the phase calibration. Stages 5...7 reuse the same
/// verified oscillator state and cannot issue an oscillator operation.
struct DeskClockEvidence:Codable,Equatable,Sendable {
    static let command="desk-clock"
    static let wiring=["open","same-initial","same-shifted","same-verify","measure","measure","measure"]
    static let pulses=["pfi1-open","pfi1-initial","pfi1-shifted","pfi1-verify","pfi1-return","pfi1-return","pfi1-return"]
    static func isPulse(_ label:String)->Bool {pulses.contains(label)}
    // Optional declarations, available only after the independent reference
    // check. They have no effect on the hardware command or its settings.
    static let split="split-a0-b1-10x",swap="swap-a0-b1-10x",again="same-return"
    static func accepts(_ label:String,stage:Int,version:Int)->Bool {
        guard (1...wiring.count).contains(stage) else {return false}
        if label==wiring[stage-1] {return true}
        if isPulse(label) {return version>=304 && label==pulses[stage-1]}
        guard version>=299 else {return false}
        switch label {
        case split:return (5...6).contains(stage)
        case swap:return (6...7).contains(stage)
        case again:return (5...7).contains(stage)
        default:return false
        }
    }
    static func follows(_ label:String,prior:String?)->Bool {
        if isPulse(label) {
            guard let i=pulses.firstIndex(of:label) else {return false}
            if i==0 {return prior==nil}
            return prior==pulses[i-1] || (i==4 && prior==label)
        }
        if let prior,isPulse(prior) {return label=="measure" && pulses[3...].contains(prior)}
        return label != swap || prior==split
    }
    let observations:[ClockDeskew.Measurement]
    let correction:ClockDeskew.Correction?
    let receipts:[OscillatorReceipt]
    let fileSHA256:String
    let previousSHA256:String?
    let verifiedAgainstPilot:Bool

    /// Distinguish an early fourth reference from a failed clock write.
    /// This explains the latched state only. It never authorizes another arm.
    static func pilotStop(_ rows:[[String:Int]],group:Int) -> String? {
        guard rows.count==2,(1...JointSeriesPass.clockLimit).contains(group),
              rows[0]["JointSource"]==1,rows[1]["JointSource"]==0,
              rows[0]["JointChoice"]==34,rows[1]["JointChoice"]==0,
              rows[0]["JointStage"]==7,rows[0]["JointControl"]==17,
              rows[0]["JointRouteRestored"]==1,rows[0]["JointObserved"]==0xc03,
              let checkpoint=rows[0]["JointPoints"],(17...21).contains(checkpoint),
              rows[1]["JointPoints"]==4,rows[1]["JointRecords"]==4,rows[1]["JointControl"]==7,
              rows.allSatisfy({ r in
                  r["JointPreset"]==Int(PXIeWidePilotFront) && r["JointPass"]==group &&
                  r["JointBurstCount"]==4 && r["JointPhase"]==5 && r["JointState"]==10 &&
                  r["JointEventStage"]==13 && r["JointEventFailure"]==28 && r["JointEventFlags"]==192 &&
                  r["JointEventBytes"]==0 && r["JointRetained"]==0 && r["PCICommand"]==0 &&
                  r["JointPages"]==0 && r["JointTransfers"]==0 && r["JointArchived"]==0 &&
                  (group==1 ? r["OscStep"]==nil : r["OscStep"]==min(group-1,4))
              }) else {return nil}
        return L("The fourth reference arrived early during the A1 return at checkpoint {0}. No waveform or clock adjustment for this group. Keep the connections unchanged until the source is safe to disconnect.",checkpoint)
    }

    static var invalid:ScopeError {ScopeError(L("The clock calibration does not match this acquisition or failed its independent check."))}

    func check(_ file:PairedAnalogFile,round:Int,order:[JointSeriesPass]) throws {
        let source=file.header.source
        guard (1...Self.wiring.count).contains(round),file.fileSHA256==fileSHA256,
              verifiedAgainstPilot==(round>=4),observations.count==min(round-1,3),
              receipts.count==2,order.count==2,
              round==1 ? previousSHA256==nil : previousSHA256?.count==64
        else {throw Self.invalid}
        if round<=4 || source.pulseClock {
            guard observations.allSatisfy({($0.hz==PulsePilot.hz)==source.pulseClock})
            else {throw Self.invalid}
        }
        let plan=try ClockDeskew.plan(observations)
        guard plan.fit==correction else {throw Self.invalid}
        for (i,table) in [source.a.table,source.b.table].enumerated() {
            let r=receipts[i]
            let expected=try OscillatorReceipt(r.words,table:table,reference:r.reference,step:min(round,4),
                                               previous:r.prior,fs:i==0 ? 0:plan.fs)
            guard r==expected,round<=4 ? order[i].last==r.reference : order[i].previous>=r.reference
            else {throw Self.invalid}
        }
    }

    func follows(_ old:Self,round:Int) -> Bool {
        guard previousSHA256==old.fileSHA256,round>1,
              observations.starts(with:old.observations),
              receipts.count==2,old.receipts.count==2 else {return false}
        if round>4 {return receipts==old.receipts}
        return receipts.map(\.prior)==old.receipts.map(\.code)
    }
    func matches(_ rows:[[String:Int]]) -> Bool {
        guard rows.count==2,receipts.count==2 else {return false}
        return rows.indices.allSatisfy { i in
            let expected=receipts[i].fields
            return !expected.isEmpty && rows[i].filter{$0.key.hasPrefix("Osc")}==expected
        }
    }
}

extension DeskProbeChain {
    /// Re-read every archived phase observation before making a physical
    /// adjustment. A JSON fit is never an input to the DAC by itself.
    func validateClockHistory() throws {
        var node=self
        while true {
            try Task.checkCancellation()
            guard let clock=node.note.oscillator else {throw DeskClockEvidence.invalid}
            let n=node.note.round
            if n<=4 {
                let measured=try DeskAperture.clockPilot(node.file,open:n==1)
                if let measured {
                    guard let saved=clock.observations.last,saved.epoch==measured.epoch,
                          abs(saved.hz-measured.hz)<0.01,abs(saved.delayPS-measured.delayPS)<0.001,
                          zip(saved.segmentsPS,measured.segmentsPS).allSatisfy({abs($0-$1)<0.001})
                    else {throw DeskClockEvidence.invalid}
                } else if n != 1 {throw DeskClockEvidence.invalid}
            }
            if n==1 {return}
            node=try node.previous()
        }
    }
}
