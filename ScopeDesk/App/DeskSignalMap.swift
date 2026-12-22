import Foundation

/// An illustration of one SD200 topology. Nothing in this file can send a
/// selector, reserve a route, acknowledge cabling, or start the DAQ.
struct DeskSignalMap:Identifiable,Sendable {
    let id=UUID()
    private let endpoints:[InstrumentStatus.Card.Attachment]
    private let binding:DeskBinding?
    let initial:DeskSignalChoice

    init?(_ devices:DeskDevices) {
        // Includes the two-channel inventory during driver installation.
        // Don't reuse the A/B diagram for isolated or four-channel boards.
        guard devices.displaying,devices.offlinePair else {return nil}
        endpoints=devices.list.map(\.attachment)
        binding=devices.observation.binding
        guard binding == nil || binding?.nodes==endpoints else {return nil}
        var pick=DeskSignalChoice()
        pick.slot=devices.selectedCard=="B" ? .b:.a
        switch devices.preferred {
        case .sharedInput,.sharedSteps,.chassis:pick.path = .reference
        case .dual:pick.path = .start
        case .quiet:pick.path = .timer
        default:break
        }
        if devices.observation.trusted==nil,devices.selectedCard != nil,!devices.trigger {
            pick.chooseInput(devices.input)
        }
        initial=pick
    }

    func current(in devices:DeskDevices)->Bool {
        guard let now=Self(devices) else {return false}
        return now.endpoints==endpoints && now.binding==binding
    }
}

struct DeskSignalChoice:Equatable,Sendable {
    enum Path:CaseIterable,Sendable {
        case local,reference,start,timer,probe,clock
        var shared:Bool {self == .reference || self == .start}
    }
    enum Slot:String,CaseIterable,Sendable {case a="A",b="B"}
    enum Clock:CaseIterable,Sendable {case reference,sample,output}
    var path:Path = .local
    var slot:Slot = .a
    var receiver:TickReceiver = .frequency
    var clock:Clock = .reference

    // Keep the three independent previews when comparing cards or paths.
    // They live only as long as this particular sheet.
    var inputA:Int?
    var inputB:Int?
    var sharedInput:Int?

    mutating func chooseInput(_ number:Int) {
        guard (0...1).contains(number) else {return}
        switch path {
        case .local:
            if slot == .a {inputA=number} else {inputB=number}
        case .reference:sharedInput=number
        default:break
        }
    }

    var card:String {path.shared ? "A":slot.rawValue}
    var jack:DeskSMBJack? {
        switch path {
        case .probe:return .pfi1
        case .clock:return clock == .output ? .clockOut:.clockIn
        default:return nil
        }
    }

    // Directed portions of the NI-MRU graph. Every sequence occupies one
    // card. Never join A and B in one graph, infer an analog edge via node
    // 41, or use the internal clock endpoint 61 as front-panel PFI 1.
    var graph:[[Int]] {
        switch path {
        case .local:return []
        case .reference:return [[40,2],[2,69,40]]
        case .start:return [[57,68,39],[39,2],[2,68,39]]
        case .timer:return [[receiver.node,69,40]]
        case .probe:return [[36,13]]
        case .clock:
            switch clock {
            case .reference:return [[10,46]]
            case .sample:return [[10,45]]
            case .output:return [[46,11]]
            }
        }
    }

    /// A navigation target is never an acquisition request. In particular
    /// a diagnostics menu with only a PXI pulse must not enable the timer.
    var menuAction:SD200Action? {
        switch path {
        case .local:return .input(card)
        case .reference:return .jointInput
        case .start:return .duo
        case .timer:return .tick(card,receiver)
        case .clock,.probe:return nil
        }
    }

    func input(in devices:DeskDevices)->Int {
        switch path {
        case .local:return (slot == .a ? inputA:inputB) ?? source(in:devices)
        case .reference:return sharedInput ?? source(in:devices)
        default:return 0
        }
    }

    func source(in devices:DeskDevices)->Int {
        switch path {
        case .local:return slot == .a ? devices.edgeA.input:devices.edgeB.input
        case .reference:
            if devices.preferred == .sharedSteps || devices.observation.trusted?.cards.first?.probe["JointPass"] != nil {
                if let draft=devices.groupDraft {return draft.input}
                if let key=devices.observation.trusted?.cards.first?.probe["JointChoice"],
                   let choice=FullTriggerChoice(key:key) {return choice.input}
                if devices.selectedCard=="A",!devices.trigger {return devices.input}
                return 0
            }
            return devices.sharedEdge.input
        default:return 0
        }
    }
}

extension DeskModel {
    func signalIndex(_ map:DeskSignalMap,choice:DeskSignalChoice)->Int? {
        guard !locked,!waitingForDevice,!devices.scanning,!devices.rechecking,
              map.current(in:devices),request.source == .device,
              let card=devices.observation.status?.card(choice.card) else {return nil}
        return devices.list.firstIndex(of:card)
    }

    func signalMenu(_ map:DeskSignalMap,choice:DeskSignalChoice)->SD200Operation? {
        guard signalIndex(map,choice:choice) != nil,let action=choice.menuAction,
              let status=hardware,devices.observation.trusted==status,
              let target=try? SD200Target(status) else {return nil}
        if choice.path == .reference,groupEditor(target) != nil {return .sharedSteps}
        let streams=SD200SingleStreams(target,preferred:sdSeconds)
        guard streams.actions.contains(action) else {return nil}
        // An immutable repeat must use its previous source. Only offer a
        // new input selection when the ordinary side panel permits one.
        if choice.path == .local,InputReport.repeatable(target.cards.map(\.probe))==choice.card {return nil}
        return SD200Operation(action)
    }

    @discardableResult
    func showSignalSettings(_ map:DeskSignalMap,choice:DeskSignalChoice,mode:SD200Operation?)->Bool {
        let input=choice.input(in:devices)
        guard let index=signalIndex(map,choice:choice),choice.jack==nil,(0...1).contains(input) else {return false}
        if let mode {
            guard signalMenu(map,choice:choice)==mode,let status=hardware,
                  let target=try? SD200Target(status) else {return false}
            let change=input != choice.source(in:devices)
            devices.preferred=mode
            if mode == .sharedSteps {
                selectJack(index,input:input,trigger:false)
            } else {
                focusDevice(index,input:input)
            }
            if change && mode != .sharedSteps {
                if sdDisconnected {sdDisconnected=false} else {devices.resetInputPaths()}
                chooseEdge(choice.card,target:target)
            }
        } else {
            focusDevice(index,input:input)
        }
        devices.jump=DeskDeviceJump(place:mode == .quiet ? .controls:.module)
        return true
    }

    func signalTick(_ map:DeskSignalMap,choice:DeskSignalChoice)->TickReport? {
        guard choice.path == .timer,signalIndex(map,choice:choice) != nil,
              let status=hardware,devices.observation.trusted==status,
              let card=status.card(choice.card) else {return nil}
        return sdTicks.first { $0.card==choice.card && $0.registryID==card.identity &&
                                $0.selected==choice.receiver }
    }
}
