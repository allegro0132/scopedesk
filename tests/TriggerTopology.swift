import Foundation

@main struct TriggerTopology {
    static func main() {
        do {
            let c=try Chassis.scan()
            try c.verifyTriggerTopology()
            guard CommandLine.arguments.count==2,let v=Int(CommandLine.arguments[1]),
                  c.cards.allSatisfy({ card in
                      card.probe["ProbeVersion"]==v && card.probe["PCICommand"]==0 &&
                      card.probe["CrossArmed"]==nil && card.probe["CrossReady"]==nil &&
                      Chassis.pendingTriggerWait(card.registryID)==nil
                  }) else {throw ScopeError("Version, device or wait state mismatch before trigger")}
            print("Topology: only 2 / 3 / 4 and no waiting flag")
        } catch {
            print(error.localizedDescription)
            exit(1)
        }
    }
}
