import Foundation

/// Explicit shortcut for a freshly prepared pair. It uses the same six
/// typed operations as the individual buttons. There is no recovery path,
/// retry, trigger command or caller-supplied register value here.
struct SD200AnalogSetup {
    static let actions:[SD200Action]=[
        .calibration("A"), .calibration("B"), .trim("A"), .trim("B"),
        .analog(.front,"A"), .analog(.front,"B")
    ]
    let initial:SD200Target
    let presets:[TomicFrontPreset]
    private(set) var completed=0
    private(set) var current:SD200Target

    init(target:SD200Target, a:Int, b:Int,aBand:Int=20,bBand:Int=20,
         aSecond:TomicFrontPreset?=nil,bSecond:TomicFrontPreset?=nil,resumeLive:Bool=false) throws {
        let done=target.tables+target.adjusted+target.frontTests
        guard !target.cold, Self.actions.indices.contains(done),
              done==0 || (resumeLive && target.edgeTests==0 && a==1000 && b==1000 &&
                  aBand==20 && bBand==20 && aSecond==nil && bSecond==nil),
              target.actions(seconds:0).contains(Self.actions[done]),
              target.version>=154 || (aSecond==nil && bSecond==nil),
              let pa=TomicFrontPreset(rangeMV:a,bandMHz:aBand,version:target.version,second:aSecond),
              let pb=TomicFrontPreset(rangeMV:b,bandMHz:bBand,version:target.version,second:bSecond)
        else { throw SD200Plan.changed }
        initial=target
        current=target
        presets=[pa,pb]
        if target.frontTests==1 {
            guard TomicFrontPreset(snapshot:target.cards[0].probe)==pa else {throw SD200Plan.changed}
        }
        completed=done
    }

    func plan() throws -> SD200Plan {
        guard Self.actions.indices.contains(completed) else { throw SD200Plan.changed }
        let action=Self.actions[completed]
        guard current.actions(seconds:0).contains(action) else { throw SD200Plan.changed }
        if completed<4 { return SD200Plan(target:current,action:action) }
        let p=presets[completed-4]
        let second=p.split ? TomicFrontPreset(rangeMV:p.range1MV,bandMHz:p.band1MHz,version:current.version):nil
        let plan=SD200Plan(target:current,action:action,rangeMV:p.rangeMV,
                           bandMHz:p.split || p.bandMHz != 20 ? p.bandMHz:nil,secondPreset:second)
        guard plan.requestedSweep==p else { throw SD200Plan.changed }
        return plan
    }

    /// Recheck both endpoints between steps. SD200Plan also checks the
    /// exact property changes, signature, identity and stored replies.
    mutating func advance(_ status:InstrumentStatus) throws {
        let after=try SD200Target(status), count=completed+1
        guard count<=Self.actions.count, !after.cold,
              after.cards.map(\.attachment)==initial.cards.map(\.attachment),
              after.version==initial.version, after.cards[count%2]==current.cards[count%2],
              after.tables==min(count,2), after.adjusted==min(max(count-2,0),2),
              after.frontTests==max(count-4,0), after.edgeTests==0
        else { throw SD200Plan.changed }
        for index in 0..<after.frontTests {
            guard let applied=TomicFrontPreset(snapshot:after.cards[index].probe),
                  applied==presets[index] else {throw SD200Plan.changed}
        }
        let capture:SD200Action=presets.contains(where:{$0.split}) ? .input("A"):.fullEdge("A")
        let next=count==Self.actions.count ? capture:Self.actions[count]
        guard after.actions(seconds:0).contains(next) else { throw SD200Plan.changed }
        current=after
        completed=count
    }

    /// Gate the shortcut before either ADC is changed. The two tables
    /// must support both inputs, both slopes and the full threshold list.
    func checkTables(_ profiles:[TomicProfile]) throws {
        guard completed>=2, profiles.count==2 else { throw SD200Plan.changed }
        for i in 0...1 {
            let name=i==0 ? "A":"B"
            let preset=presets[i]
            guard profiles[i].card==name, profiles[i].registryID==current.cards[i].identity,
                  profiles[i].version==current.version, let profile=profiles[i].qualified(preset),
                  let t=profile.tdc,t.lowerBound>=60,t.upperBound<=200,t.lowerBound<t.upperBound,
                  Self.checkInputs(profile,preset)
            else { throw ScopeError(L("Card {0} cannot verify every trigger setting for this range. ADC adjustment has not started.",name)) }
        }
    }

    private static func checkInputs(_ profile:TomicProfile,_ preset:TomicFrontPreset) -> Bool {
        guard (try? SenseReport.budget(profile)) != nil else {return false}
        for input in 0...1 {
            let span=profile.range(input),delta=profile.excursion(input)
            guard [-delta,delta].allSatisfy({
                profile.disconnected(input:input,offsetV:$0).plan(profile).status==PXIeTomicOK
            }) else {return false}
            if profile.version>=159 {
                // Validate both comparator slopes against the actual table before arming.
                for rising in [true,false] {
                    var last:Int?
                    for n in -100...100 {
                        guard let c=SenseChoice.request(rangeMV:span,input:input,rising:rising,steps:n,
                                                        preset:preset,version:profile.version),
                              let p=profile.sensePlan(key:c.key,receiver:true) else {return false}
                        let dac=Int(rising ? p.highDAC:p.lowDAC)
                        guard last.map({$0<dac}) ?? true else { return false }
                        last=dac
                    }
                }
            } else if profile.version>=154 {
                let grid=SenseChoice.choices(rangeMV:span,version:profile.version,receiver:true,preset:preset)
                    .filter { $0.input==input }
                // One zero level and each signed integer-mV point on both slopes.
                let count=2*(1+2*(50/SenseChoice.gridStep(span)))
                guard grid.count==count,Set(grid.map { $0.key }).count==count,
                      grid.allSatisfy({profile.sensePlan(key:$0.key,receiver:true) != nil})
                else {return false}
            }
        }
        if preset.split {return true}
        let choices=SenseChoice.choices(rangeMV:preset.rangeMV,version:profile.version)
        let expected=8*(1+30/SenseChoice.gridStep(preset.rangeMV))
        return choices.count==expected && Set(choices).count==expected &&
            choices.allSatisfy({profile.sensePlan(key:$0.key) != nil}) &&
            (1...68).allSatisfy({ key in
                guard let choice=FullTriggerChoice(key:key) else { return false }
                return (profile.fullTrigger(choice) != nil)==choice.allowed(rangeMV:preset.rangeMV)
            })
    }
}

/// The shortcut, per-card controls and signed CLI all use the same
/// canonical encoding. Only a difference between inputs adds an argument.
struct SD200FrontSelection {
    var rangeMV=1000
    var bandMHz=20
    var independent=false
    var secondMV=1000
    var secondMHz=20

    mutating func copyFirst() {
        secondMV=rangeMV
        secondMHz=bandMHz
    }
    func second(version:Int) throws -> TomicFrontPreset? {
        guard independent && (rangeMV != secondMV || bandMHz != secondMHz) else {return nil}
        guard let other=TomicFrontPreset(rangeMV:secondMV,bandMHz:secondMHz,version:version)
        else {throw SD200Plan.changed}
        return other
    }
}

extension SD200AnalogSetup {
    init(target:SD200Target,first:SD200FrontSelection,second:SD200FrontSelection,resumeLive:Bool=false) throws {
        try self.init(target:target,a:first.rangeMV,b:second.rangeMV,
                      aBand:first.bandMHz,bBand:second.bandMHz,
                      aSecond:first.second(version:target.version),bSecond:second.second(version:target.version),resumeLive:resumeLive)
    }
}

#if PXIE_NATIVE_DESK
/// Keep a single execution path for the integrated UI and the typed CLI.
/// Only advance after all evidence for this step has been verified.
struct SD200Preparation {
    private(set) var setup:SD200AnalogSetup
    private(set) var profiles=[TomicProfile]()
    private(set) var trims=[TomicTrimReport]()
    private(set) var reports=[AnalogReport]()
    private(set) var folders=[URL]()

    init(_ start:SD200AnalogSetup) throws {
        guard start.initial.cards==start.current.cards else {throw SD200Plan.changed}
        setup=start
        guard start.completed>0 else {return}
        // Resume only from verified driver caches on the same attachment.
        let target=start.current
        profiles=try SD200Plan.profiles(in:target)
        if target.tables==2 {try start.checkTables(profiles)}
        trims=try SD200Plan.trims(in:target,profiles:profiles)
        reports=try SD200Plan.reports(in:target,profiles:profiles)
        guard profiles.count==target.tables,trims.count==target.adjusted,
              reports.count==target.frontTests,
              reports.enumerated().allSatisfy({ index,report in
                  report.preset==start.presets[index] && report.frontResponse(profiles[index])?.count==2
              }) else {throw SD200Plan.changed}
    }

    mutating func step() throws -> SD200Result {
        let plan=try setup.plan()
        let result=try plan.run(previous:nil,stop:SD200Stop())
        var next=setup
        try next.advance(result.status)
        if next.completed==2 {
            let both=try SD200Plan.profiles(in:next.current)
            try next.checkTables(both)
            profiles=both
        }
        if case .trim=plan.action {
            guard result.readbacks.count==next.current.adjusted,
                  result.readbacks.starts(with:trims),profiles.count==2,
                  zip(result.readbacks,profiles).allSatisfy({$0.0.verified(against:$0.1)})
            else {throw SD200Plan.changed}
            trims=result.readbacks
        }
        if case .analog=plan.action {
            let i=reports.count
            guard trims.count==2, let report=result.report, i<profiles.count,
                  report.preset==setup.presets[i],report.frontResponse(profiles[i])?.count==2
            else {throw SD200Plan.changed}
            reports.append(report)
        }
        folders.append(result.folder)
        setup=next
        return result
    }
}
#endif
