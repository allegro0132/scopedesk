import Foundation

/// Per-binding draft for the independent comparator. Graph and sidebar
/// both select a request. Only the explicit capture action consumes it.
struct DeskEdgePick: Equatable {
    var input: Int
    var rising: Bool
    var hysteresis: InputHysteresis = .automatic
    var magnitude: Int?
    var positive = true
    var inMillivolts = false
    var ac0 = false, ac1 = false
    var load0 = false, load1 = false
    var offset0 = 0, offset1 = 0

    mutating func resetPath() {
        ac0 = false; ac1 = false
        load0 = false; load1 = false
        offset0 = 0; offset1 = 0
    }

    func level(_ span: Int, fine: Bool) -> Int {
        magnitude ?? ((span == 50 ? 64:60) * (fine ? 5:1))
    }

    func path(_ profile: TomicProfile, receiver: Bool) -> TomicPosition? {
        let movable = receiver && profile.version >= 144
        let ac = receiver && profile.version >= 139 ? (ac0 ? 1:0) | (ac1 ? 2:0) : 0
        let load = (load0 ? 1:0) | (load1 ? 2:0)
        for i in 0...1 where load & (1 << i) != 0 {
            guard receiver, profile.version >= 142, profile.range(i) <= 5000,
                  profile.range(i) != 5000 || (i == 0 ? offset0:offset1) == 0 else { return nil }
        }
        return TomicPosition(movable ? offset0:0,movable ? offset1:0,acMask:ac,loadMask:load)
    }

    mutating func setSteps(_ n: Int) {
        guard (-500...500).contains(n) else { return }
        positive = n >= 0
        magnitude = abs(n)
        inMillivolts = false
    }

    /// Move in the requested voltage direction. The DAC slope is table
    /// dependent, so never increment raw DAC codes or cross an invalid step.
    func nextLevel(_ direction: Int, profile: TomicProfile) -> Int? {
        guard direction == -1 || direction == 1, let current = DeskEdgeEstimate(self,profile:profile),
              let origin = steps(current.choice.rangeMV) else { return nil }
        var pick = self
        var value = origin + direction
        while (-500...500).contains(value) {
            pick.setSteps(value)
            guard let candidate = DeskEdgeEstimate(pick,profile:profile) else { return nil }
            if candidate.triggerDAC != current.triggerDAC { return value }
            value += direction
        }
        return nil
    }

    func steps(_ span: Int) -> Int? {
        let n = level(span,fine:true)
        guard (0...500).contains(n), !inMillivolts else { return nil }
        return positive ? n : -n
    }
}

/// The vertical plot covers the complete nominal span, centered at
/// offset/32. 2000 fine trigger steps equal one span. Keep all requests
/// in integer steps, including sub-mV settings at the 50 mV range.
struct DeskTriggerAxis: Equatable {
    let offset: Int
    init?(_ offset: Int) {
        guard (-4...4).contains(offset) else { return nil }
        self.offset = offset
    }

    private var center: Double { Double(offset) * 62.5 }
    var limits: ClosedRange<Int> {
        let lo = max(-500,Int(ceil(center-500)))
        let hi = min(500,Int(floor(center+500)))
        return lo...hi
    }

    func steps(at fraction: Double) -> Int? {
        guard fraction.isFinite else { return nil }
        let n = Int((center + (0.5 - max(0,min(1,fraction))) * 2000).rounded())
        return max(limits.lowerBound,min(limits.upperBound,n))
    }

    func fraction(_ steps: Double) -> Double { 0.5 + (center-steps)/2000 }
}

/// Calibration resolves the held path, low and high DACs and rearm level.
/// This is the same check for the graph and the final capture button.
struct DeskEdgeEstimate {
    let choice: SenseChoice
    let lowMV, highMV: Double
    let lowDAC, highDAC: Int
    var triggerMV: Double { choice.rising ? highMV : lowMV }
    var rearmMV: Double { choice.rising ? lowMV : highMV }
    var triggerDAC: Int { choice.rising ? highDAC : lowDAC }
    var rearmDAC: Int { choice.rising ? lowDAC : highDAC }

    init?(_ choice: SenseChoice, profile: TomicProfile, path: TomicPosition,
          input: Int, rising: Bool, receiver: Bool) {
        guard (0...1).contains(input), choice.input == input, choice.rising == rising,
              choice.rangeMV == profile.range(input), choice.held == path,
              let plan = profile.sensePlan(key:choice.key,receiver:receiver),
              let budget = try? SenseReport.budget(profile,position:path),
              Int(plan.offsetDAC) == budget.centers[input],
              plan.lowV.isFinite, plan.highV.isFinite, plan.lowV < plan.highV else { return nil }
        self.choice = choice
        lowMV = plan.lowV*1000; highMV = plan.highV*1000
        lowDAC = Int(plan.lowDAC); highDAC = Int(plan.highDAC)
    }

    init?(_ draft: DeskEdgePick, profile: TomicProfile) {
        guard profile.version >= 224, (0...1).contains(draft.input),
              let path = draft.path(profile,receiver:true) else { return nil }
        let span = profile.range(draft.input)
        let preset = profile.split ? TomicFrontPreset(encoded:UInt64(profile.testPresetField),api:profile.api) : nil
        guard let n = draft.steps(span),
              let choice = SenseChoice.recordRequest(rangeMV:span,input:draft.input,rising:draft.rising,
                    steps:n,settings:path,hysteresis:draft.hysteresis,preset:preset,version:profile.version)
        else { return nil }
        self.init(choice,profile:profile,path:path,input:draft.input,rising:draft.rising,receiver:true)
    }
}
