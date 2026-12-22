import Foundation

/// Inventory display only. Port labels refer to the PLX switch, not the
/// numbers printed on a chassis. Only the signed host may open the cards.
struct DeskBusMap:Equatable {
    enum Stage:Equatable {
        case missing,ambiguous,unrouted,unsupported,resources,noService,version(Int),unbound,bound,connected
    }

    struct Slot:Identifiable,Equatable {
        let port:Int
        let endpoint:InstrumentStatus.Card?
        let index:Int?
        let stage:Stage

        var id:Int {port}
        var role:String {port==2 ? "A":"B"}
        var routed:Bool {
            switch stage {
            case .missing,.ambiguous,.unrouted:return false
            default:return true
            }
        }
        var canFocus:Bool {
            guard index != nil,endpoint?.channels==2,endpoint?.revision==0 else {return false}
            return routed
        }
        var bound:Bool {stage == .bound || stage == .connected}
    }

    private let snapshot:DeskObservation
    let controller:InstrumentStatus.Card
    let switchKnown:Bool
    let slots:[Slot]
    let unplaced:Int

    var linked:Bool {slots.allSatisfy(\.routed)}
    var services:Int {slots.filter(\.bound).count}
    var connected:Bool {slots.allSatisfy{$0.stage == .connected}}

    init?(_ devices:DeskDevices) {
        let observed=devices.observation,nodes=devices.list
        guard devices.displaying,let current=devices.current,current.channels==0,
              let status=observed.status else {return nil}
        snapshot=observed
        controller=current
        let validRoot=(status.controllers ?? []).count==1 && current.port==4 &&
            current.registryID != 0 && !current.bdf.isEmpty && (current.switchID ?? 0)>0 &&
            !nodes.contains(where:{$0.registryID==current.switchID}) &&
            nodes.filter({$0.port==4}).count==1
        switchKnown=validRoot
        let proven=observed.trusted==status && !devices.rechecking &&
            observed.binding.map {DeskBinding(status,host:$0.host)==$0} == true
        let rows=[2,3].map { port -> Slot in
            let candidates=nodes.indices.filter{nodes[$0].port==port && nodes[$0].channels != 0}
            guard candidates.count==1,let i=candidates.first else {
                return Slot(port:port,endpoint:nil,index:nil,stage:candidates.isEmpty ? .missing:.ambiguous)
            }
            let card=nodes[i]
            func item(_ stage:Stage)->Slot {
                Slot(port:port,endpoint:card,index:i,stage:stage)
            }
            guard validRoot,card.switchID==current.switchID else {return item(.unrouted)}
            guard card.registryID>0,!card.bdf.isEmpty,
                  nodes.filter({$0.registryID==card.registryID}).count==1,
                  nodes.filter({$0.bdf==card.bdf}).count==1 else {return item(.ambiguous)}
            guard card.channels==2,card.revision==0 else {return item(.unsupported)}
            guard current.resourced==true,card.resourced==true,card.barBytes==262144,
                  card.generation==1,card.lanes==4 else {return item(.resources)}
            guard let service=card.serviceID,service != 0,let version=card.probe["ProbeVersion"] else {
                return item(.noService)
            }
            guard version==SD200Target.versionNumber else {return item(.version(version))}
            guard nodes.filter({$0.serviceID==service}).count==1,card.probe["IDStatus"]==1,
                  card.probe["ChassisPort"]==nil || card.probe["ChassisPort"]==port else {
                return item(.unbound)
            }
            return item(proven ? .connected:.bound)
        }
        slots=rows
        unplaced=status.cards.count-rows.compactMap(\.index).count
    }
}

@MainActor
extension DeskModel {
    /// Selecting a connector is navigation only. Don't copy an input path,
    /// change the current trigger source, or trust a stale row index.
    @discardableResult
    func showBusInput(_ map:DeskBusMap,port:Int,input:Int,trigger:Bool=false)->Bool {
        guard !locked,!waitingForDevice,!devices.scanning,!devices.rechecking,
              request.source == .device,DeskBusMap(devices)==map,
              let slot=map.slots.first(where:{$0.port==port}),slot.canFocus,let index=slot.index,
              (0...1).contains(input),!trigger || input==0 else {return false}
        focusDevice(index,input:input,trigger:trigger)
        devices.jump=DeskDeviceJump(place:.module)
        return true
    }
}
