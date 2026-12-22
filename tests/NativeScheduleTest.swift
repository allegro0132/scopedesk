import Foundation
@main struct ScheduleTest {
    static func main() throws {
        let actions=NativePrepare.actions
        precondition(actions.count==20 && Set(actions.map(\.key)).count==20)
        precondition(actions[0].role == .a && actions[1].role == .b)
        precondition(actions[2].step == .load && actions[7].step == .checkPattern && actions[8].role == .b)
        precondition(actions.suffix(6).map(\.key)==["A-map","B-map","A-link","B-link","A-stamp","B-stamp"])
        for limit in 0...actions.count {
            var seen=[NativePrepare.Action]()
            do {
                try NativePrepare.execute { action in
                    if seen.count==limit {throw ScopeError("injected")}
                    seen.append(action)
                }
                precondition(limit==20)
            } catch { precondition(limit<20) }
            precondition(seen==Array(actions.prefix(limit)))
        }
        if CommandLine.arguments.contains("--live") {
            let chassis=try Chassis.scan()
            let ids=try chassis.cards.map {try Chassis.driverBinding($0.registryID)}
            precondition(ids.count==2 && ids[0] != ids[1])
            print("Unique active PXIeProbe bindings: \(ids.count)")
        }
        print("Preparation: one ordered run, 20 stopping points, no retry")
    }
}

