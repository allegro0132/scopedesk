import Foundation

/// One sizing choice in this window. It intentionally cannot represent an
/// analog setup, channel, threshold, bus drive, arm or automatic repetition.
enum DeskRecordingSize:Equatable {
    case segments(InputDepth,InputOrigin)
    case stream(Int)
}

struct DeskHeldPlan:Equatable {
    let id=UUID()
    let members:[DeskDraftBuffer.Member]
    let size:DeskRecordingSize
    let cards:String
    var both:Bool {cards=="AB"}
    var mode:SD200Operation {
        switch size {
        case .segments:return both ? .sharedInput:.hardware
        case .stream:return both ? .dual:.single
        }
    }

    init?(devices:DeskDevices,both:Bool,size:DeskRecordingSize) {
        guard let card=devices.selectedCard,!devices.trigger,
              let nodes=DeskDraftBuffer.inventory(devices.observation,beforeFront:false) else {return nil}
        switch size {
        case .segments(let depth,let origin):
            guard DeskSegmentBudget(.init(depth:depth,origin:origin),version:SD200Target.versionNumber,
                                    joint:both) != nil else {return nil}
        case .stream(let seconds):
            guard DeskStreamPlan(seconds:seconds,both:both) != nil else {return nil}
        }
        members=nodes
        cards=both ? "AB":card
        self.size=size
    }

    func matches(_ next:DeskObservation)->Bool {
        DeskDraftBuffer.inventory(next,beforeFront:false)==members
    }

    // Only settings exposed by the standard editors can be carried over.
    // Recompute when the session changes, especially after completing A.
    func permits(_ target:SD200Target,currentSeconds:Int)->Bool {
        let state=target.cards.map(\.probe)
        let selected=SD200SingleStreams(target,preferred:currentSeconds)
        let actions=selected.actions
        switch size {
        case .segments(let depth,let point):
            guard DeskSegmentBudget(.init(depth:depth,origin:point),version:target.version,joint:both) != nil
            else {return false}
            if both {return actions.contains(.jointInput)}
            return actions.contains(.input(cards)) && InputReport.repeatable(state) != cards
        case .stream(let seconds):
            guard !selected.inProgress else {return false}
            var pair=DeskDuoChoice()
            if both {pair.seconds=seconds}
            guard let plan=DeskStreamPlan(target,preferred:mode,single:both ? currentSeconds:seconds,duo:pair),
                  plan.both==both,plan.seconds==seconds else {return false}
            if both {return target.nextDuoRound==nil && actions.contains(.duo)}
            // No clock sweep or analog start variant. Let the ordinary
            // stream editor decide which layout and round are available.
            return target.actions(seconds:seconds).contains { action in
                guard case .stream(let card,let n,_,_)=action else {return false}
                return card==cards && n==seconds && SD200Operation(action) == .single
            }
        }
    }
}

/// The offline diagrams receive only the selected dimensions and this
/// callback. They cannot use a saved budget to perform a device request.
struct DeskPlanEditor {
    let card:String
    let held:DeskHeldPlan?
    let reveal:()->Void
    let store:(Bool,DeskRecordingSize)->Void
    func same(_ both:Bool,_ size:DeskRecordingSize)->Bool {
        held?.cards==(both ? "AB":card) && held?.size==size
    }
}

struct DeskPlanOffer:Equatable {
    let plan:DeskHeldPlan
    let observation:DeskObservation
    enum State:Equatable {
        case busy,offline,cold,setup(SD200Action),finishA,unavailable,ready
    }
    let state:State
    var ready:Bool {state == .ready}
}

extension DeskModel {
    private var planEditable:Bool {
        !locked && !waitingForDevice && !devices.scanning && !devices.rechecking &&
            devices.displaying && request.source == .device
    }

    func planEditor(_ name:String)->DeskPlanEditor? {
        guard planEditable,canDraftInput(name),
              DeskDraftBuffer.inventory(devices.observation,beforeFront:false) != nil else {return nil}
        let origin=devices.observation,held=devices.heldPlan
        return DeskPlanEditor(card:name,held:held,reveal:{ [weak self] in
            guard let self,self.planEditable,let held,self.planOffer?.plan==held,
                  self.devices.observation==origin else {return}
            self.devices.jump=DeskDeviceJump(place:.held)
        }) { [weak self] both,size in
            guard let self,self.planEditable,self.canDraftInput(name),
                  self.devices.observation==origin,self.devices.heldPlan==held,
                  let next=DeskHeldPlan(devices:self.devices,both:both,size:size) else {return}
            self.devices.heldPlan=next
        }
    }

    var planOffer:DeskPlanOffer? {
        guard devices.displaying,request.source == .device,let held=devices.heldPlan,
              held.matches(devices.observation) else {return nil}
        func offer(_ state:DeskPlanOffer.State)->DeskPlanOffer {
            .init(plan:held,observation:devices.observation,state:state)
        }
        guard planEditable else {return offer(.busy)}
        guard let status=hardware,devices.observation.trusted==status,
              let target=try? SD200Target(status) else {return offer(.offline)}
        if target.cold {return offer(.cold)}
        if held.permits(target,currentSeconds:sdSeconds) {return offer(.ready)}
        // Keep B selected in the plan. The presence of A alone must
        // never cause B's settings to land on A.
        let actions=target.actions(seconds:sdSeconds)
        if held.cards=="B" {
            switch held.size {
            case .segments:
                if actions.contains(.input("A")),InputReport.next(target.cards.map(\.probe))=="A" {
                    return offer(.finishA)
                }
            case .stream(let seconds):
                if target.actions(seconds:seconds).contains(where:{
                    $0.singleCard=="A" && SD200Operation($0) == .single
                }) {return offer(.finishA)}
            }
        }
        if let prerequisite=actions.first(where:{
            switch $0 {
            case .calibration,.trim,.analog(.front,_):return true
            default:return false
            }
        }) {return offer(.setup(prerequisite))}
        return offer(.unavailable)
    }

    @discardableResult
    func usePlan(_ offer:DeskPlanOffer,discard:Bool=false)->Bool {
        guard planEditable,planOffer==offer else {return false}
        if discard {devices.heldPlan=nil;return true}
        let held=offer.plan
        let name=held.both ? "A":held.cards
        guard offer.ready,let status=hardware,let endpoint=status.card(name),
              let index=devices.list.firstIndex(of:endpoint) else {return false}
        let input:Int
        switch held.size {
        case .segments:input=held.both ? devices.sharedEdge.input:
                          (name=="A" ? devices.edgeA.input:devices.edgeB.input)
        case .stream:input=0
        }
        guard (0...1).contains(input) else {return false}
        sdDisconnected=false
        confirmSingle=false
        devices.resetInputPaths()
        sdRate=nil
        devices.preferred=held.mode
        switch held.size {
        case .segments(let depth,let point):
            let draft=DeskSegmentDraft(depth:depth,origin:point)
            if held.both {devices.segmentsAB=draft}
            else if name=="A" {devices.segmentsA=draft}
            else {devices.segmentsB=draft}
        case .stream(let seconds):
            if held.both {devices.pair=DeskDuoChoice(seconds:seconds)}
            else {sdSeconds=seconds}
        }
        devices.heldPlan=nil
        focusDevice(index,input:input)
        devices.jump=DeskDeviceJump(place:.module)
        return true
    }
}
