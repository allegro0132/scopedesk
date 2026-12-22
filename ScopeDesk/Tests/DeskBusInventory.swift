import Foundation

/// Explicit live integration test. Inventory only, no IOServiceOpen or
/// register accesses. A stable pair is expected on this Mac.
@main enum DeskBusInventory {
    static func main() throws {
        let before=try Chassis.scan()
        let (actual,other)=try Chassis.scanForDesk()
        guard actual==before,actual.controllers.map(\.port)==[4],
              actual.cards.map(\.port)==[2,3],actual.cards.map(\.channels)==[2,2],
              actual.errors.isEmpty,other==0 else {throw ScopeError("Inconsistent inventory")}
        try actual.verifyTunnelMembers()
        let c=actual.controllers[0],a=actual.cards[0],b=actual.cards[1]
        func changed(_ id:UInt64)->Endpoint {
            .init(registryID:id,switchID:b.switchID,port:b.port,bdf:b.bdf,
                  revision:b.revision,channels:b.channels,barBytes:b.barBytes,resourced:b.resourced,
                  generation:b.generation,lanes:b.lanes,probe:b.probe)
        }
        for wrong in [[c,a],[c,b],[a,b],[c,c,a,b],[c,a,changed(a.registryID)],[c,a,changed(UInt64.max)]] {
            guard (try? Chassis(wrong).verifyTunnelMembers())==nil else {
                throw ScopeError("Stale or incomplete membership accepted")
            }
        }
        guard try Chassis.scan()==before else {throw ScopeError("Bus changed")}
        print("Controller · A · B · ports 4 / 2 / 3 · extra functions",other,"· rejected 6 invalid snapshots")
    }
}
