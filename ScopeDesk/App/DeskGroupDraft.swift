import Foundation

/// A draft belongs to one discovery result and one position within a
/// series. Only the inspector's explicit action can submit the plan.
struct DeskGroupDraft:Equatable {
    let number:Int
    var input:Int
    var rising:Bool
    var mv:Int
    var depth=InputDepth.four
    var allowMore=true

    init(number:Int,choice:FullTriggerChoice) {
        self.number=number
        input=choice.input
        rising=choice.rising
        mv=choice.levelMV
    }
    var choice:FullTriggerChoice? {FullTriggerChoice(input:input,rising:rising,levelMV:mv)}
    var series:Bool {depth == .four && (number>1 || allowMore)}
    var pass:Int {series ? number:0}
    var pages:Int {depth.rawValue*106}
    var megabytes:Int {(PairedAnalogFile.headerSize+pages*PXIeFullBytes+1048575)/1048576}
    var source:String {"A"+String(input)}
    var depths:[InputDepth] {number==1 ? [.two,.four,.eight,.sixteen]:[.four]}
    var valid:Bool {
        (1...JointSeriesPass.limit).contains(number) && choice != nil &&
            depths.contains(depth) && (number==1 || allowMore)
    }
    // 1 Vpp, centered, 5 mV increments. The visible margin includes
    // the hysteresis return path outside the selectable +/-40 mV span.
    static func position(_ millivolts:Double) -> Double { (110-millivolts)/220 }
    mutating func choose(_ fraction:Double) {
        guard fraction.isFinite else {return}
        let value=110-220*min(1,max(0,fraction))
        mv=Int((min(40,max(-40,value))/5).rounded())*5
    }
    func plan(_ target:SD200Target) -> SD200Plan? {
        guard valid,let choice,target.actions(seconds:0).contains(.joint),
              JointSeriesPass.next(target.cards.map(\.probe))==number else {return nil}
        return SD200Plan(target:target,action:.joint,trigger:choice,burstDepth:depth == .two ? .four:depth,
                         jointBurst:depth != .two,jointPass:pass)
    }
}

/// The viewing ring may be on another port. Show the configured source
/// independently, only while an editable trigger is offered for that port.
struct DeskTriggerMarker:Equatable {
    let card:String
    let input:Int
    let rising:Bool
    var source:String {card+String(input)}
    var arrow:String {rising ? "↑":"↓"}
}

@MainActor extension DeskModel {
    var triggerMarker:DeskTriggerMarker? {
        guard let status=hardware,devices.observation.trusted==status,
              let target=try? SD200Target(status) else {return nil}
        if let draft=groupEditor(target) {
            return DeskTriggerMarker(card:"A",input:draft.input,rising:draft.rising)
        }
        if devices.preferred == .sharedInput,target.actions(seconds:sdSeconds).contains(.jointInput) {
            return DeskTriggerMarker(card:"A",input:devices.sharedEdge.input,rising:devices.sharedEdge.rising)
        }
        guard devices.preferred == .hardware else {return nil}
        let possible=target.actions(seconds:sdSeconds).compactMap { action -> String? in
            if case .input(let card)=action {return card}
            return nil
        }
        guard let card=devices.selectedCard.flatMap({possible.contains($0) ? $0:nil}) ?? possible.first,
              InputReport.repeatable(target.cards.map(\.probe)) != card else {return nil}
        let edge=card=="B" ? devices.edgeB:devices.edgeA
        return DeskTriggerMarker(card:card,input:edge.input,rising:edge.rising)
    }

    func sharedDraft(_ target:SD200Target) -> DeskGroupDraft? {
        guard target.frontTests==2,target.otherTunnelFunctions==0,
              target.actions(seconds:0).contains(.joint),
              target.version>=JointSeriesPass.firstVersion,
              let prior=target.cards.first?.probe,let number=JointSeriesPass.next(target.cards.map(\.probe))
        else {return nil}
        if let existing=devices.groupDraft,existing.number==number,existing.valid {return existing}
        let fallback=FullTriggerChoice.standard("A")
        let choice=FullTriggerChoice(key:prior["JointChoice",default:0]) ?? fallback
        var draft=DeskGroupDraft(number:number,choice:choice)
        if number==1,devices.selectedCard=="A",!devices.trigger {draft.input=devices.input}
        return draft
    }

    func groupEditor(_ target:SD200Target) -> DeskGroupDraft? {
        guard devices.preferred == .sharedSteps || target.cards.first?.probe["JointPass"] != nil,
              let draft=sharedDraft(target) else {return nil}
        return draft
    }

    /// These changes can only select a draft. Revalidate both the observed
    /// pair and the visible mode so a stale button cannot edit a fresh pair.
    func changeGroup(_ target:SD200Target,_ draft:DeskGroupDraft,
                     _ edit:(inout DeskGroupDraft)->Void) {
        guard !locked,!waitingForDevice,!devices.rechecking,
              hardware?.cards==target.cards,groupEditor(target)==draft else {return}
        var next=draft
        edit(&next)
        guard next.number==draft.number,next.valid,next != draft else {return}
        devices.groupDraft=next
        if next.input != draft.input {
            if sdDisconnected {sdDisconnected=false}
            if let a=devices.list.firstIndex(where:{$0.port==2 && $0.channels==2}) {
                focusDevice(a,input:next.input)
            }
        }
    }

    /// A four-input module supports inventory navigation only. Keep this
    /// independent of paired trigger selection, which requires two 2-CH cards.
    @discardableResult
    func selectJack(_ i:Int,input:Int,trigger:Bool,expected:DeskBinding?=nil) -> Bool {
        guard !locked,devices.list.indices.contains(i),
              expected==nil || devices.observation.binding==expected,
              let count=devices.list[i].channels,count==2 || count==4,(0..<count).contains(input),
              !trigger || (count==2 && input==0) else {return false}
        if count==2,!waitingForDevice,!devices.rechecking,let status=hardware,
           devices.observation.trusted==status,status.cards.contains(devices.list[i]),
           let target=try? SD200Target(status),let draft=groupEditor(target) {
            // Pin the inferred A channel before the user inspects B, TRIG
            // or the bridge. Only a CH jack on the sender edits the draft.
            if devices.groupDraft==nil {devices.groupDraft=draft}
            if !trigger,devices.list[i].port==2 {changeGroup(target,draft) {$0.input=input}}
        }
        focusDevice(i,input:input,trigger:trigger)
        return true
    }

    func selectMethod(_ mode:SD200Operation,for target:SD200Target) {
        guard !locked,!waitingForDevice,!devices.rechecking,request.source == .device,
              let status=hardware,status==devices.observation.trusted,
              status.cards==target.cards,let now=try? SD200Target(status) else {return}
        let streams=SD200SingleStreams(now,preferred:sdSeconds)
        let menu=SD200Operations(streams.actions,preferred:mode)
        guard menu.selected==mode else {return}
        if devices.preferred != mode {
            if sdDisconnected {sdDisconnected=false}
            sdRate=nil
        }
        devices.preferred=mode
        inspector=0
        if mode == .sharedSteps,let draft=sharedDraft(now) {
            devices.groupDraft=draft
            if let index=devices.list.firstIndex(of:now.cards[0]) {
                focusDevice(index,input:draft.input)
            }
        } else if mode == .sharedInput {
            focusSharedSource(target:now)
        } else if let name=menu.onlyCard,
                  let card=status.card(name),let i=devices.list.firstIndex(of:card) {
            let channel=mode == .hardware ? (name=="B" ? devices.edgeB.input:devices.edgeA.input):
                         devices.selectedCard==name ? devices.input:0
            focusDevice(i,input:channel)
        }
    }
}
