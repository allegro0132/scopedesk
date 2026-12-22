import Foundation

/// Time available per physical DMA at the configured ADC cadence.
/// Repeated tail/head reads consume time but retain no extra samples.
/// The two cards in these modes run in sequence, each on its own clock.
struct DeskReadCadence:Equatable {
    let reads:Int
    let retainedBlocks:Int
    let retainedBytes:Int
    let extraBytes:Int
    let durationNS:Int
    var budgetNS:Int {durationNS/reads}

    init?(_ layout:RingLayout,reads:Int) {
        guard layout.bulk != nil || layout.doubleWindow else {return nil}
        let seconds=layout.bulk?.seconds ?? 1
        guard reads>0,reads<=layout.limit(seconds),
              !layout.turns || PXIeSweepComplete(UInt32(reads),layout.largeFlag) != 0 else {return nil}
        self.reads=reads
        let logical=layout.logicalPrefix(reads,circular:layout.turns)
        retainedBlocks=logical/layout.units
        guard retainedBlocks>0,retainedBlocks<=reads,logical%layout.units==0 else {return nil}
        retainedBytes=retainedBlocks*layout.block
        extraBytes=reads*layout.window-retainedBytes
        durationNS=(retainedBytes/8)*layout.periodNS(seconds)
    }

    init?(_ rate:BulkRate) {self.init(RingLayout(bulk:rate),reads:rate.count)}

    var retainedSize:String {
        String(format:"%.2f MB",Double(retainedBytes)/1e6)
    }

    /// Suggest a validated larger mapping only when the current pair can
    /// still change rate. Never silently change the settings for card B.
    static func alternative(for rate:BulkRate?, among rates:[BulkRate]) -> BulkRate? {
        guard rate == .large500,rates.contains(.large500),rates.contains(.eight500) else {return nil}
        return .eight500
    }

    // Round once, toward minus infinity so a deficit never displays as
    // spare time. A positive value also has to cover validation and waits.
    func remainingNS(cursorToEndUS:Int) -> Int {
        let difference=durationNS-cursorToEndUS*1000
        return difference>=0 ? difference/reads:-((-difference+reads-1)/reads)
    }
}

/// Draft routing for the dual stream. A duration, mode or cable change
/// invalidates all pending requests to drive the trigger bus.
struct DeskDuoChoice: Equatable {
    var seconds = DuoRecording.seconds {
        didSet { if oldValue != seconds { resetStart() } }
    }
    var shared = false { didSet { if !shared { edge = false } } }
    var edge = false { didSet { if !edge { step = false } } }
    var step = false
    var precise = true
    mutating func resetStart() { shared = false }

    func selected(_ target:SD200Target) -> Int {
        target.nextDuoRound != nil ? 20:RingReport.duoDurations(version:target.version).contains(seconds) ? seconds:DuoRecording.seconds
    }
}

/// One row per hardware divider. The exposed units are groups of four
/// signed words. Do not infer a per-input sample clock from the divider.
struct DeskStreamPlan: Equatable {
    struct Row:Equatable, Identifiable {
        let id:Int
        let seconds:[Int]
        let groupNS:Int
        let payloadMBps:Double
    }
    let both:Bool
    let seconds:Int
    let rows:[Row]
    let selected:Row
    let cost:SD200StreamCost
    let sharedAvailable:Bool
    let wideCost:SD200StreamCost?
    let wideOnly:Bool
    let bulk:BulkRate?

    struct Preset: Equatable {
        let seconds:Int
        let groupNS:Int
        let cost:SD200StreamCost
        let sharedAvailable:Bool
        var divider:Int { groupNS*5/4 }
    }
    enum Priority: Int,CaseIterable { case rate,space }
    enum Advice: Equatable {
        case invalid,unavailable
        case shortBy(Int)
        case match(Preset,capacityKnown:Bool)
    }
    let presets:[Preset]

    /// Choose a real preset, never a synthetic duration. Use integer byte
    /// limits and clock periods for ordering so display rounding is irrelevant.
    func advice(minimum:String,priority:Priority,shared:Bool,free:Int?) -> Advice {
        guard (1...3).contains(minimum.utf8.count),
              minimum.utf8.allSatisfy({(48...57).contains($0)}),
              let limit=Int(minimum), (1...900).contains(limit) else {return .invalid}
        let available=free.flatMap { $0 < 0 ? nil:$0 }
        let choices=presets.filter { $0.seconds>=limit && (!shared || $0.sharedAvailable) }
        guard let least=choices.map({$0.cost.requiredSpace}).min() else {return .unavailable}
        if let available,available<least {return .shortBy(least-available)}
        let fitting=choices.filter { $0.cost.requiredSpace <= (available ?? Int.max) }
        guard let best=fitting.min(by:{ a,b in
            switch priority {
            case .rate:return (a.groupNS,a.seconds) < (b.groupNS,b.seconds)
            case .space:return (a.cost.requiredSpace,a.seconds) < (b.cost.requiredSpace,b.seconds)
            }
        }) else {return .unavailable}
        return .match(best,capacityKnown:available != nil)
    }

    /// Recheck the free space at the click. If it now suggests a different
    /// preset, only refresh the suggestion. A second click chooses that row.
    func confirmed(_ shown:Preset,minimum:String,priority:Priority,shared:Bool,free:Int?) -> Int? {
        guard shown.seconds != seconds,
              advice(minimum:minimum,priority:priority,shared:shared,free:free) == .match(shown,capacityKnown:true)
              else {return nil}
        return shown.seconds
    }

    var maximumRate:Double { rows.map(\.payloadMBps).max() ?? 0 }
    var groupsPerSecond:Double { 1e9/Double(selected.groupNS) }
    func offers(_ duration:Int) -> Bool { rows.contains { $0.seconds.contains(duration) } }
    func hasRoom(_ freeBytes:Int) -> Bool { freeBytes >= cost.requiredSpace }

    // The offline view reads exactly the same sizing rules but cannot
    // change the active draft, resolve a service or construct a command.
    init?(seconds:Int,both:Bool) {
        let choices = both ? RingReport.duoDurations(version:SD200Target.versionNumber) :
            RingReport.durations.filter { RingReport.accepts($0,version:SD200Target.versionNumber) }
        self.init(seconds:seconds,both:both,version:SD200Target.versionNumber,choices:choices)
    }

    init?(_ target:SD200Target,preferred:SD200Operation?,single:Int,duo:DeskDuoChoice,bulk:BulkRate?=nil,importBytes:Int=0) {
        let preview=SD200SingleStreams(target,preferred:single)
        let menu=SD200Operations(preview.actions,preferred:preferred)
        guard let op=menu.selected, op.group == .stream else { return nil }
        if op == .dual {
            guard menu.actions.contains(.duo) else { return nil }
            let fixed=target.nextDuoRound != nil
            self.init(seconds:duo.selected(target),both:true,version:target.version,
                      choices:fixed ? [20]:RingReport.duoDurations(version:target.version),fixed:fixed,importBytes:importBytes)
            return
        }
        guard !preview.inProgress, preview.clock==nil, !RingReport.clockCheck(preview.seconds) else {return nil}
        if let rate=SD200SingleStreams.RateChoices(menu.actions,preferred:bulk).selected {
            self.init(seconds:rate.seconds,both:false,version:target.version,choices:[rate.seconds],bulk:rate,importBytes:importBytes)
            return
        }
        let permitted=preview.durations.filter { n in
            !RingReport.clockCheck(n) && preview.actions(seconds:n).contains { SD200Operation($0)==op }
        }
        // A one-second recommendation needs the available layouts even
        // while a different duration is highlighted. A pending B may have
        // only the two-block layout left.
        let one=permitted.contains(1) ? preview.actions(seconds:1).filter { SD200Operation($0)==op }:[]
        let wide=one.filter {
            if case .stream(_,_,_,"wide")=$0 {return true}
            return false
        }
        self.init(seconds:preview.seconds,both:false,version:target.version,choices:permitted,
                  wide:!wide.isEmpty,wideOnly:!wide.isEmpty && wide.count==one.count,importBytes:importBytes)
    }

    private init?(seconds:Int,both:Bool,version:Int,choices:[Int],wide:Bool=false,wideOnly:Bool=false,fixed:Bool=false,bulk:BulkRate?=nil,importBytes:Int=0) {
        guard choices.contains(seconds), !choices.isEmpty,
              Set(choices).count==choices.count, choices.allSatisfy(RingReport.durations.contains) else {return nil}
        self.bulk=bulk
        let layout=bulk.map(RingLayout.init(bulk:)) ?? .ordinary
        let buckets=Dictionary(grouping:choices,by:layout.divisor)
        let rows=buckets.keys.sorted().compactMap { d -> Row? in
            guard let options=buckets[d]?.sorted(), let first=options.first, d>0,
                  let spec=SD200StreamCost(seconds:first,both:both,layout:layout) else {return nil}
            let period=layout.periodNS(first)
            guard period>0,options.allSatisfy({layout.periodNS($0)==period}) else {return nil}
            return Row(id:d,seconds:options,groupNS:period,payloadMBps:spec.payloadMBps)
        }
        guard rows.count==buckets.count, let selected=rows.first(where:{$0.seconds.contains(seconds)}) else {return nil}
        self.rows=rows
        self.selected=selected
        self.seconds=seconds
        self.both=both
        let double=wide ? SD200StreamCost(seconds:1,both:both,layout:.wide,importBytes:importBytes):nil
        guard !wide || (choices.contains(1) && double != nil) else {return nil}
        let presets=choices.compactMap { n -> Preset? in
            guard let standard=SD200StreamCost(seconds:n,both:both,layout:layout,importBytes:importBytes) else {return nil}
            let bound:SD200StreamCost
            if n==1, let double, wideOnly || double.requiredSpace>standard.requiredSpace {
                bound=double
            } else {bound=standard}
            return Preset(seconds:n,groupNS:layout.periodNS(n),cost:bound,
                          sharedAvailable:both && !fixed && RingReport.duoSelector(n,version:version,sharedStart:true) != nil)
        }
        guard presets.count==choices.count, let active=presets.first(where:{$0.seconds==seconds}) else {return nil}
        self.presets=presets
        self.wideOnly=seconds==1 && wideOnly
        wideCost=seconds==1 ? double:nil
        cost=active.cost
        sharedAvailable=active.sharedAvailable
    }

    static func storage(_ bytes:Int,roundUp:Bool=true) -> String {
        // Show the requirement rounded up and available space rounded down.
        let unit=bytes >= 10_000_000_000 ? 1_000_000_000:1_000_000
        let n=roundUp ? bytes/unit+(bytes%unit==0 ? 0:1):bytes/unit
        return String(n)+(unit==1_000_000_000 ? " GB":" MB")
    }

    /// Reserve headroom for the OS and display. The signed host checks
    /// the current allowance again before it arms the first channel.
    static func freeBytes() -> Int? {StreamMemory.availableBytes()}
}

/// A drawing can only select a draft. The sidebar still builds and checks
/// the exact trigger key, paths, confirmation and final capture request.
enum DeskDuoRoute:Int,CaseIterable,Identifiable {
    case independent,pulse,analog,step
    var id:Int {rawValue}
    var shared:Bool {self != .independent}
    var edge:Bool {self == .analog || self == .step}
    var label:String {
        switch self {
        case .independent:return L("Independent starts")
        case .pulse:return L("One pulse from A")
        case .analog:return L("Analog edge on A")
        case .step:return L("Internal step on A")
        }
    }
}

extension DeskDuoChoice {
    var route:DeskDuoRoute {
        get {!shared ? .independent:!edge ? .pulse:step ? .step:.analog}
        set {
            shared=newValue.shared
            edge=newValue.edge
            step=newValue == .step
        }
    }
}

struct DeskDuoRoutes:Equatable {
    let seconds:Int
    let route:DeskDuoRoute
    let allowed:[DeskDuoRoute]
    let offline:Bool
    let tablesAvailable:Bool
    private let attachments:[InstrumentStatus.Card.Attachment]
    private let tables:[String]

    // Nil target means a detached example. It never edits the desk draft.
    init?(_ plan:DeskStreamPlan,choice:DeskDuoChoice,target:SD200Target?=nil,profiles:[TomicProfile]=[]) {
        let fixed=target?.nextDuoRound != nil
        guard plan.both,fixed ? plan.seconds==20 && !plan.sharedAvailable:plan.seconds==choice.seconds else {return nil}
        seconds=plan.seconds
        route=fixed ? .independent:choice.route
        offline=target==nil
        attachments=target?.cards.map(\.attachment) ?? []
        let version=target?.version ?? SD200Target.versionNumber
        let states=target?.cards.map(\.probe) ?? []
        var verified=[String]()
        if let target,target.cards.count==2,profiles.count==2 {
            for (i,card) in target.cards.enumerated() {
                let name=i==0 ? "A":"B"
                if let profile=profiles.first(where:{$0.card==name && $0.registryID==card.identity}),
                   profile.version==target.version,profile.qualified(TomicFrontPreset(snapshot:card.probe)) != nil {
                    verified.append(profile.sha256)
                }
            }
        }
        tables=verified
        tablesAvailable=verified.count==2
        var routes:[DeskDuoRoute]=[.independent]
        if plan.sharedAvailable {
            routes.append(.pulse)
            if RingReport.duoSelector(plan.seconds,version:version,sharedStart:true,gateKey:33) != nil,
               target==nil || (verified.count==2 && RingReport.predecessor(states)==PXIeRingAfterFront &&
                               JointGate.streamTags(states,key:33) != nil) {
                routes.append(.analog)
                if RingReport.duoSelector(plan.seconds,version:version,sharedStart:true,gateKey:0x2001) != nil,
                   target==nil || JointGate.streamTags(states,key:0x2001) != nil {
                    routes.append(.step)
                }
            }
        }
        allowed=routes
    }
}

extension DeskModel {
    func duoRoutes(_ target:SD200Target,plan:DeskStreamPlan)->DeskDuoRoutes? {
        guard plan.both,streamPlan(target)==plan else {return nil}
        return DeskDuoRoutes(plan,choice:devices.pair,target:target,profiles:sdProfiles)
    }

    func selectDuoRoute(_ route:DeskDuoRoute,from options:DeskDuoRoutes,
                        for target:SD200Target,plan:DeskStreamPlan) {
        guard !locked,!waitingForDevice,!devices.scanning,!devices.trigger,devices.selectedCard != nil,
              !options.offline,options.route != route,options.allowed.contains(route),
              duoRoutes(target,plan:plan)==options else {return}
        devices.pair.route=route
    }
}
