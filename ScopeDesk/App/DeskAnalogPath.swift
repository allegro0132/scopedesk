import Foundation

/// Two pending channel paths. A draft is local to this verified acquisition
/// method and is not a persistent input preset or an I/O request.
struct SD200PathDraft:Equatable {
    private(set) var position:TomicPosition
    init(_ position:TomicPosition = .zero) {self.position=position}

    var first:Int {
        get {position.first}
        set {change(first:newValue)}
    }
    var second:Int {
        get {position.second}
        set {change(second:newValue)}
    }
    var ac0:Bool {
        get {position.acMask & 1 != 0}
        set {change(ac:(position.acMask & 2) | (newValue ? 1:0))}
    }
    var ac1:Bool {
        get {position.acMask & 2 != 0}
        set {change(ac:(position.acMask & 1) | (newValue ? 2:0))}
    }
    var term0:Bool {
        get {position.loadMask & 1 != 0}
        set {change(load:(position.loadMask & 2) | (newValue ? 1:0))}
    }
    var term1:Bool {
        get {position.loadMask & 2 != 0}
        set {change(load:(position.loadMask & 1) | (newValue ? 2:0))}
    }

    private mutating func change(first:Int?=nil,second:Int?=nil,ac:Int?=nil,load:Int?=nil) {
        if let next=TomicPosition(first ?? position.first,second ?? position.second,
                                  acMask:ac ?? position.acMask,loadMask:load ?? position.loadMask) {
            position=next
        }
    }

    func qualifies(_ profile:TomicProfile)->Bool {
        position.ringKey(preset:profile.testPresetField,version:profile.version) != nil &&
        (try? SenseReport.budget(profile,position:position)) != nil
    }
}

extension DeskEdgePick {
    mutating func apply(_ path:SD200PathDraft) {
        ac0=path.ac0
        ac1=path.ac1
        load0=path.term0
        load1=path.term1
        offset0=path.first
        offset1=path.second
    }
}

struct DeskAnalogPath:Identifiable {
    enum Route:Equatable { case edge,send,listen,local,stream }
    let profile:TomicProfile
    let route:Route
    let draft:SD200PathDraft
    let action:SD200Action
    let pair:DeskDuoChoice
    let services:[UInt64]
    var id:String {profile.card}

    func matches(_ next:Self) -> Bool {
        id==next.id && route==next.route && action==next.action && pair==next.pair &&
        draft==next.draft && services==next.services && profile.registryID==next.profile.registryID &&
        profile.sha256==next.profile.sha256 && profile.testPresetField==next.profile.testPresetField
    }

    func allows(_ path:SD200PathDraft) -> Bool {
        let position=path.position
        for i in 0...1 where position.impedanceOhms[i]==50 {
            let span=profile.range(i)
            guard span<=5000,span<5000 || position.offsetMV(i,rangeMV:span)==0 else {return false}
        }
        let key=profile.testPresetField,version=profile.version
        switch route {
        case .stream:
            guard path.qualifies(profile) else {return false}
        case .listen:
            guard position.listenerKey(preset:key,version:version) != nil,
                  (try? SenseReport.budget(profile,position:position)) != nil else {return false}
        case .local:
            guard position.localKey(preset:key,version:version) != nil else {return false}
        case .edge,.send:
            guard (try? SenseReport.budget(profile,position:position)) != nil else {return false}
        }
        return (0...1).allSatisfy {position.plan(profile,input:$0).status==PXIeTomicOK}
    }
}

@MainActor
extension DeskModel {
    /// Mirror only methods with configurable inputs. Fixed internal
    /// patterns, clock checks, renewals and expired commands are excluded.
    func analogPaths(_ target:SD200Target) -> [DeskAnalogPath] {
        guard request.source == .device,devices.displaying,!devices.trigger,
              devices.selectedCard != nil,!waitingForDevice,!locked,
              let status=hardware,status.cards==target.cards,devices.observation.trusted==status,
              target.frontTests==2,sdProfiles.count==2,target.version>=274 else {return []}
        let durations=SD200SingleStreams(target,preferred:sdSeconds)
        guard !durations.inProgress,durations.clock==nil else {return []}
        let menu=SD200Operations(durations.actions,preferred:devices.preferred)
        // A high-rate window uses the fixed 1 Vpp / 20 MHz DC inputs, even
        // when the same one-second menu also offers an adjustable stream.
        let rates=SD200SingleStreams.RateChoices(menu.actions,preferred:sdRate)
        guard rates.selected==nil else {return []}
        let actions=menu.actions
        let boards=target.cards.map(\.probe)
        let services=target.cards.compactMap(\.serviceID)
        guard services.count==2 else {return []}
        var result=[DeskAnalogPath]()
        func include(_ card:String,_ route:DeskAnalogPath.Route,_ action:SD200Action) {
            let node=target.cards[card=="A" ? 0:1]
            guard let profile=sdProfiles.first(where:{$0.card==card && $0.registryID==node.identity})?
                .qualified(TomicFrontPreset(snapshot:node.probe)), profile.version==target.version else {return}
            let position:TomicPosition?
            switch route {
            case .edge:position=(card=="A" ? devices.edgeA:devices.edgeB).path(profile,receiver:true)
            case .send:position=devices.sharedEdge.path(profile,receiver:true)
            default:position=(card=="A" ? devices.pathA:devices.pathB).position
            }
            guard let position,!result.contains(where:{$0.id==card}) else {return}
            result.append(DeskAnalogPath(profile:profile,route:route,draft:SD200PathDraft(position),
                                         action:action,pair:devices.pair,services:services))
        }
        for action in actions {
            switch action {
            case .input(let card) where InputReport.repeatable(boards) != card:
                include(card,.edge,action)
            case .jointInput:
                include("A",.send,action)
                include("B",.listen,action)
            case .manual(let card):
                include(card,.local,action)
            case .stream(let card,_,_,"front"):
                include(card,.stream,action)
            case .duo:
                guard target.nextDuoRound==nil,RingReport.predecessor(boards)==PXIeRingAfterFront else {continue}
                if devices.pair.shared && devices.pair.edge {
                    guard !devices.pair.step,devices.pair.precise,JointGate.streamTags(boards,key:33) != nil,
                          RingReport.duoSelector(devices.pair.selected(target),version:target.version,sharedStart:true) != nil
                    else {continue}
                }
                include("A",.stream,action)
                include("B",.stream,action)
            default:break
            }
        }
        if (actions.contains(.duo) || actions.contains(.jointInput)) && result.count != 2 {return []}
        return result
    }

    func editAnalogPath(_ draft:SD200PathDraft,row:DeskAnalogPath,target:SD200Target) {
        guard sdDisconnected,analogPaths(target).contains(where:row.matches),row.allows(draft) else {return}
        switch row.route {
        case .edge:
            if row.id=="A" { devices.edgeA.apply(draft) } else { devices.edgeB.apply(draft) }
        case .send:devices.sharedEdge.apply(draft)
        case .listen,.local,.stream:
            if row.id=="A" {devices.pathA=draft} else {devices.pathB=draft}
        }
    }
}

/// Display-only comparison for one PXIe-5160 input. The full-band selector
/// is encoded as 300 for both terminations. NI specifies different ratings
/// at the BNC depending on termination and range. See docs/stream-memory.md.
struct DeskBandwidthInput:Identifiable,Equatable {
    let id:String
    let rangeMV,filter:Int
    let selectedOhms:Int?
    let allow50:Bool

    init(_ row:DeskFrontRow,input:Int) {
        self.init(id:row.id+String(input),rangeMV:row.range(input),filter:row.band(input))
    }

    init(_ row:DeskAnalogPath,input:Int) {
        let pos=row.draft.position
        self.init(id:row.id+String(input),rangeMV:row.profile.range(input),filter:row.profile.band(input),
                  ohms:pos.impedanceOhms[input],centered:(input==0 ? pos.first:pos.second)==0)
    }

    init(id:String,rangeMV:Int,filter:Int,ohms:Int?=nil,centered:Bool=true) {
        self.id=id
        self.rangeMV=rangeMV
        self.filter=filter
        selectedOhms=ohms
        allow50=rangeMV<5000 || (rangeMV==5000 && centered)
    }

    struct Rating:Equatable {
        enum Kind {case filter,typical,nominal,warranted}
        let mhz:Int
        let kind:Kind
        let warranted:Int?

        /// Compare ratings only. This is not a measurement or a combined
        /// frequency response. The source, cable and loading also matter.
        func probeIsLower(_ khz:Int?) -> Bool {
            guard let khz,khz>0 else {return false}
            return khz<mhz*1000
        }
    }

    func rating(fifty:Bool)->Rating? {
        guard (!fifty || allow50),TomicFrontPreset.bands.contains(filter) else {return nil}
        if filter != 300 {return Rating(mhz:filter,kind:.filter,warranted:nil)}
        if fifty {return Rating(mhz:500,kind:.typical,warranted:475)}
        if rangeMV<=1000 {return Rating(mhz:300,kind:.warranted,warranted:300)}
        return Rating(mhz:300,kind:.nominal,warranted:rangeMV<=10000 ? 250:nil)
    }

    /// MHz with up to three decimal places. Preserve empty or invalid text
    /// in the field without silently assigning a rating to an unknown probe.
    static func probeKHz(_ input:String) -> Int? {
        guard input.utf8.count<=24 else {return nil}
        let text=input.trimmingCharacters(in:.whitespaces)
        let parts=text.split(separator:".",omittingEmptySubsequences:false)
        guard (1...2).contains(parts.count),parts[0].utf8.count<=6,
              parts.count==1 || (1...3).contains(parts[1].utf8.count),
              parts.allSatisfy({$0.utf8.allSatisfy{(48...57).contains($0)}}) else {return nil}
        let frac=parts.count==2 ? String(parts[1]):""
        guard let khz=Int(String(parts[0])+frac+String(repeating:"0",count:3-frac.count)),khz>0 else {return nil}
        return khz
    }
}

extension DeskDevices {
    mutating func setProbeRating(_ value:String,input:String,for current:DeskBinding?) {
        guard let current,current==observation.binding,["A0","A1","B0","B1"].contains(input) else {return}
        probeRatings[input]=value.isEmpty ? nil:String(value.prefix(25))
    }
}
