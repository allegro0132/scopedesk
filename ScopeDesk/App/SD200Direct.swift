import CryptoKit
import Darwin
import Foundation
import Security

/// Local app entry points. The service has no access to these actions and
/// cannot supply a process path, arguments, duration, output folder or ID.
enum SD200Action: Equatable {
    case prepare, launch, gate, startEdge(String), calibration(String), trim(String), tick(String, TickReceiver = .frequency), sense(String), input(String), manual(String), burst(String), returnStep(String), analog(AnalogTest,String), edgeRecord(String), fullEdge(String), joint, jointInput, duo, shared, independent(Int), depth(String), stream(String, Int, Int, String?)

    var title: String {
        switch self {
        case .prepare: return L("Prepare both digitizers")
        case .gate: return L("Shared analog start · A → PXI_Trig0 → B")
        case .startEdge(let name): return L("Check analog start · {0}",name)
        case .launch: return L("Check one shared start · A → B")
        case .tick(let name,let receiver): return L("Test {0} receiver · {1}",receiver.rawValue,name)
        case .trim(let name): return L("Apply and read back four ADC trims · {0}",name)
        case .calibration(let name): return L("Read calibration table · {0}", name)
        case .analog(.front,let name): return L("Verify front end · {0} · 1 MΩ DC · {1} Vpp · {2} MHz",name,1,20)
        case .analog(.edge,let name):
            return name == "A" ? L("Verify analog edge · A0 rising") : L("Verify analog edge · B1 falling")
        case .edgeRecord(let name):
            return name == "A" ? L("Capture two edges · A0 rising · DMA") : L("Capture two edges · B1 falling · DMA")
        case .fullEdge(let name):
            return name=="A" ? L("Full rate · A0 rising · two long records") : L("Full rate · B1 falling · two long records")
        case .burst(let name): return L("Test four analog edges · {0}",name)
        case .returnStep(let name): return L("Measure return step · {0} · two records",name)
        case .manual(let name): return L("Capture fixed offset · {0} · two records",name)
        case .input(let name): return L("Hardware edge records · {0}",name)
        case .sense(let name): return L("Check quiet comparator · {0}",name)
        case .duo: return L("Record both cards · {0} s · ÷{1}",DuoRecording.seconds,RingReport.divider(DuoRecording.seconds))
        case .jointInput: return L("Shared hardware edge · A → PXI_Trig0 → B")
        case .joint: return FullTriggerChoice.standard("A").jointTitle
        case .shared: return L("Full rate · shared trigger · two records")
        case .independent(let n): return L("Full rate · independent pass {0}", n)
        case .depth(let label): return L("Read full record {0}", label)
        case .stream(let card, 20, 1, "wait"):
            return L("Wait for input edge · {0} · 20 s",card)
        case .stream(let card, let length, 1, "wait"):
            return L("Wait for input edge · {0} · {1} s · raw codes",card,length)
        case .stream(let card, 40, 1, "step"):
            return L("Analog start · {0} · 40 s · raw codes",card)
        case .stream(let card, 1, 1, "wide"):
            return L("Wide DMA test · {0} · 1 s · 326 reads",card)
        case .stream(let card, let duration, let round, "front"):
            return L("Record with verified front end · {0} · {1} s · round {2}",card,duration,round)
        case .stream(let card, let duration, let round, let token):
            if let rate=token.flatMap(BulkRate.init(token:)) {
                return L("Stream {0} to memory · {1} s at {2} MB/s · round {3}",card,rate.seconds,rate.nominalRate,round)
            }
            return L("Record {0} · {1} s · round {2}", card, duration, round)
        }
    }

    /// A nil target means one operation involves both modules.
    var singleCard: String? {
        switch self {
        case .startEdge(let name), .calibration(let name), .trim(let name), .tick(let name,_),
             .sense(let name), .input(let name), .manual(let name), .burst(let name),
             .returnStep(let name), .analog(_,let name), .edgeRecord(let name),
             .fullEdge(let name), .stream(let name,_,_,_):
            return name
        case .depth(let label): return String(label.prefix(1))
        case .prepare, .launch, .gate, .joint, .jointInput, .duo, .shared, .independent:
            return nil
        }
    }

    var bulkRate:BulkRate? {
        guard case .stream(_,let seconds,_,let token)=self,
              let rate=token.flatMap(BulkRate.init(token:)),seconds==rate.seconds else {return nil}
        return rate
    }
    var positionCard:String? {
        switch self {
        case .manual(let name), .stream(let name,_,_,"front"):return name
        default:return nil
        }
    }
    var centeredCard:String? {
        switch self {
        case .input(let name),.sense(let name): return name
        default:return nil
        }
    }
    var readsInput:Bool {
        if case .input = self {return true}
        if self == .jointInput {return true}
        return false
    }
    var seconds: Int {
        if self == .duo { return DuoRecording.seconds }
        if case .stream(_, let duration, _, _) = self { return duration }
        return 0
    }
}

/// Display choices are a projection of SD200Target.actions. They hold no
/// acquisition parameters and never grant access to a new action.
enum SD200OperationGroup:CaseIterable, Hashable {
    case setup, finite, stream, test
    var label:String {
        switch self {
        case .setup: return L("Setup")
        case .finite: return "Buffer"
        case .stream: return L("Stream")
        case .test: return L("Tests")
        }
    }
}

enum SD200Operation:CaseIterable, Hashable {
    case prepare, table, trim, front
    case hardware, sharedInput, local, internalEdge, four, sharedSteps, chassis, independent, readout
    case single, dual, startStream
    case comparator, startEdge, returnStep, quiet, shortEdge, edgeTest

    init(_ action:SD200Action) {
        switch action {
        case .prepare: self = .prepare
        case .calibration: self = .table
        case .trim: self = .trim
        case .analog(.front,_): self = .front
        case .input: self = .hardware
        case .jointInput: self = .sharedInput
        case .manual: self = .local
        case .fullEdge: self = .internalEdge
        case .burst: self = .four
        case .joint: self = .sharedSteps
        case .shared: self = .chassis
        case .independent: self = .independent
        case .depth: self = .readout
        case .stream(_,_,1,"wait"),.stream(_,40,1,"step"): self = .startStream
        case .stream: self = .single
        case .duo: self = .dual
        case .sense: self = .comparator
        case .startEdge, .gate: self = .startEdge
        case .returnStep: self = .returnStep
        case .tick, .launch: self = .quiet
        case .edgeRecord: self = .shortEdge
        case .analog(.edge,_): self = .edgeTest
        }
    }

    var group:SD200OperationGroup {
        switch self {
        case .prepare, .table, .trim, .front: return .setup
        case .hardware, .sharedInput, .local, .internalEdge, .four, .sharedSteps, .chassis, .independent, .readout: return .finite
        case .single, .dual, .startStream: return .stream
        case .comparator, .startEdge, .returnStep, .quiet, .shortEdge, .edgeTest: return .test
        }
    }

    var label:String {
        switch self {
        case .prepare: return L("Initialize both cards")
        case .table: return L("Read calibration")
        case .trim: return L("ADC adjustment")
        case .front: return L("Verify front ends")
        case .hardware: return L("Input edge · reference trigger")
        case .sharedInput: return L("Input edge on A → B · reference trigger")
        case .local: return L("Local references")
        case .internalEdge: return L("Two internal edges")
        case .four: return L("Multiple internal edges")
        case .sharedSteps: return L("Internal edges on A → B")
        case .chassis: return L("Shared reference")
        case .independent: return L("Independent references")
        case .readout: return L("Read stored record")
        case .single: return L("Single-card stream")
        case .dual: return L("Dual-card stream")
        case .comparator: return L("Comparator check")
        case .startEdge: return L("Analog start check · experimental")
        case .startStream: return L("Analog stream start · experimental")
        case .returnStep: return L("Offset return")
        case .quiet: return L("Timer and start checks")
        case .shortEdge: return L("Short edge records")
        case .edgeTest: return L("Edge verification")
        }
    }

    var hint:String? {
        switch self {
        case .table: return L("The table belongs to one card. Read both before applying ADC adjustments.")
        case .hardware: return L("The FPGA samples before the edge and uses the comparator event as the record reference. DMA starts after the records finish.")
        case .sharedInput: return L("A uses the input edge as a record reference. B receives it on PXI_Trig0. The sampling phases are unverified.")
        case .startEdge,.startStream:
            return L("The comparator is routed to START. A stationary cursor cannot tell whether the input crossed the threshold. Use a finite record to trigger on a reference edge.")
        case .local: return L("The driver sends one local reference per record at a fixed offset. The analog comparator is idle.")
        case .internalEdge,.shortEdge: return L("The comparator triggers on internal offset steps. Use the input edge option to wait without generating steps.")
        case .four: return L("One arm captures a series of comparator events. The driver changes the internal offset between events.")
        case .chassis: return L("A supplies the reference over the backplane. Sharing a trigger does not establish sample phase.")
        case .independent: return L("Each card records on its own time axis.")
        default: return nil
        }
    }
}

/// Describe already offered analog methods, without accepting settings,
/// returning a command or opening the driver. The card states determine
/// which methods remain available, not what will happen after arming.
struct SD200AnalogPaths: Encodable, Equatable {
    struct Entry:Encodable,Equatable {
        let cards:String
        let kind:String
        let seconds:Int?
    }
    let version:Int
    let registryIDs:[String]
    let captureRequested=false
    let analogStartVerified=false
    let reference:[Entry]
    let experimentalStart:[Entry]

    init(_ target:SD200Target) {
        version=target.version
        registryIDs=target.cards.map(\.identity)
        var refs=[Entry](),starts=[Entry]()
        let states=target.cards.map(\.probe)
        for action in target.actions(seconds:0) {
            switch action {
            case .input(let card):
                refs.append(Entry(cards:card,kind:"input",seconds:nil))
            case .jointInput:
                refs.append(Entry(cards:"AB",kind:"sharedInput",seconds:nil))
            case .edgeRecord(let card):
                refs.append(Entry(cards:card,kind:"internalShort",seconds:nil))
            case .fullEdge(let card):
                refs.append(Entry(cards:card,kind:"internalPair",seconds:nil))
            case .burst(let card):
                refs.append(Entry(cards:card,kind:"internalSeries",seconds:nil))
            case .joint:
                refs.append(Entry(cards:"AB",kind:"sharedSteps",seconds:nil))
            case .startEdge(let card):
                starts.append(Entry(cards:card,kind:"cursorCheck",seconds:nil))
            case .gate:
                starts.append(Entry(cards:"AB",kind:"sharedCursorCheck",seconds:nil))
            case .duo:
                guard RingReport.predecessor(states)==PXIeRingAfterFront,
                      JointGate.streamTags(states,key:33) != nil else {continue}
                for s in RingReport.duoDurations(version:target.version)
                where RingReport.duoSelector(s,version:target.version,sharedStart:true,gateKey:33) != nil {
                    starts.append(Entry(cards:"AB",kind:"sharedStream",seconds:s))
                }
            default: break
            }
        }
        for s in [20,40] {
            for action in target.actions(seconds:s) {
                guard case .stream(let card,let duration,1,let type)=action,
                      duration==s,SD200Operation(action) == .startStream else {continue}
                starts.append(Entry(cards:card,kind:type=="wait" ? "inputStream":"stepStream",seconds:s))
            }
        }
        reference=refs
        experimentalStart=starts
    }
}

struct SD200Operations {
    // Stream transport remains available to legacy readers and driver tests.
    // Live owns all recording. Only setup and Buffer are offered here.
    static func buffer(_ actions:[SD200Action],preferred:SD200Operation?,edgesOnly:Bool=true) -> Self {
        let available=actions.filter {
            let operation=SD200Operation($0)
            if operation.group == .setup {return true}
            if edgesOnly {return operation == .hardware || operation == .sharedInput}
            return operation.group == .finite
        }
        return Self(available,preferred:preferred)
    }

    let groups:[SD200OperationGroup]
    let offered:[SD200Operation]
    let selected:SD200Operation?
    let actions:[SD200Action]

    init(_ allowed:[SD200Action],preferred:SD200Operation?) {
        let available=SD200Operation.allCases.filter { item in
            allowed.contains { SD200Operation($0)==item }
        }
        let retained=preferred.flatMap { available.contains($0) ? $0:nil }
        let related=available.first { $0.group==preferred?.group }
        let current=retained ?? related ?? available.first
        groups=SD200OperationGroup.allCases.filter { group in available.contains { $0.group==group } }
        offered=available
        selected=current
        // Keep both cards when the operator can either re-arm A or move to B.
        actions=allowed.filter { SD200Operation($0)==current }
    }

    /// A selection can offer a repeat on A and a first arm on B at once.
    /// Do not suggest a specific card until every action agrees.
    var onlyCard: String? {
        guard let name=actions.first?.singleCard, actions.allSatisfy({ $0.singleCard==name }) else {return nil}
        return name
    }

    /// A shortcut only changes the picker. The operator must issue
    /// a separate command using a plan validated for the new method.
    var referenceAlternative:SD200Operation? {
        switch selected {
        case .dual: return offered.contains(.sharedInput) ? .sharedInput:nil
        case .startEdge,.startStream:
            if offered.contains(.hardware) {return .hardware}
            return offered.contains(.sharedInput) ? .sharedInput:nil
        default: return nil
        }
    }

    func options(_ group:SD200OperationGroup)->[SD200Operation] {
        offered.filter { $0.group==group }
    }
}

/// The clock experiments alternate A and B. Resolve the next position from
/// both verified registry receipts each time, including a change of rate.
struct SD200ClockStep:Equatable {
    let action:SD200Action
    let position:TomicPosition
    let card:String
    let round,total:Int

    fileprivate init?(_ menu:SD200Target.Menu,seconds:Int) {
        let target=menu.target
        guard let history=menu.history,
              RingReport.clockCheck(seconds),target.tables==2,target.adjusted==2,
              target.frontTests==2,RingReport.accepts(seconds,version:target.version)
        else {return nil}
        let states=target.cards.map(\.probe)
        let eligible=menu.actions(seconds:seconds).filter{$0.seconds==seconds}
        guard eligible.count==1,case .stream(let name,_,let n,"front")=eligible[0],
              RingReport.nextRound(history,card:name,seconds:seconds)==n,
              let preset=TomicFrontPreset(snapshot:states[name=="A" ? 0:1]) else {return nil}
        let selector=UInt32(RingReport.selector(seconds))
        let point=PXIeClockPointIndex(selector,UInt32(n))
        guard point>0,let position=TomicPosition(point==2 ? -3:0,point==3 ? 3:0),
              RingReport.clockPoint(n,key:position.ringKey(preset:preset.field,version:target.version),seconds:seconds)
        else {return nil}
        self.position=position
        action=eligible[0]
        card=name
        round=n
        total=Int(PXIeClockRounds(selector))
    }
}

/// Only the in-process app can start a clock check. During a sweep an
/// ordinary duration must never replace a missing or invalid next step.
struct SD200SingleStreams {
    let durations:[Int],seconds:Int
    let clock:SD200ClockStep?
    let inProgress:Bool
    /// A valid remaining step may be started only by the in-process host.
    /// The standalone viewer can identify it without offering an operation.
    let hostStep:SD200ClockStep?
    private let menu:SD200Target.Menu

    var actions:[SD200Action] {menu.actions(seconds:seconds)}
    func actions(seconds:Int)->[SD200Action] {menu.actions(seconds:seconds)}

    struct RateChoices:Equatable {
        let available:[BulkRate]
        let selected:BulkRate?
        let optional:Bool
        let standard:[Int]
        private let onlyWide:Bool
        func layout(for seconds:Int) -> RingLayout {
            if let selected,selected.seconds==seconds {return RingLayout(bulk:selected)}
            return seconds==1 && onlyWide ? .wide:.ordinary
        }
        init(_ actions:[SD200Action],preferred:BulkRate?) {
            // The device menu groups actions by duration. Preserve the
            // published rate order when a short profile also wraps.
            let offered=Set(actions.compactMap(\.bulkRate))
            available=BulkRate.allCases.filter(offered.contains)
            let regular=actions.filter {$0.bulkRate==nil}
            standard=Array(Set(regular.map(\.seconds))).sorted()
            let one=regular.filter {$0.seconds==1}
            onlyWide = !one.isEmpty && one.allSatisfy {
                if case .stream(_,_,_,"wide")=$0 {return true}
                return false
            }
            optional = !standard.isEmpty
            if let preferred,available.contains(preferred) {selected=preferred}
            else {selected=optional ? nil:available.first}
        }
    }

    init(_ target:SD200Target,preferred:Int) {
        let menu=SD200Target.Menu(target,includeDurations:true)
        self.menu=menu
        let states=target.cards.map(\.probe)
        inProgress=states.contains(where:RingReport.sweepReceipt)
        #if PXIE_NATIVE_DESK
        let checks=RingReport.clockDurations.compactMap {SD200ClockStep(menu,seconds:$0)}
        hostStep=nil
        #else
        let checks=[SD200ClockStep]()
        let pending=inProgress ? RingReport.clockDurations.compactMap {SD200ClockStep(menu,seconds:$0)} : []
        hostStep=pending.count==1 ? pending.first:nil
        #endif
        if inProgress {
            let only=checks.count==1 ? checks.first:nil
            clock=only
            durations=only.map{[$0.action.seconds]} ?? []
            seconds=only?.action.seconds ?? 0
        } else if let rate=BulkRate(limit:states.first?["RingLimit"] ?? 0) {
            clock=nil
            let possible=[1,4].filter { n in menu.actions(seconds:n).contains {$0.bulkRate != nil} }
            durations=possible.isEmpty ? [rate.seconds]:possible
            seconds=durations.contains(preferred) ? preferred:
                durations.contains(rate.seconds) ? rate.seconds:durations[0]
        } else if states.first?["RingLimit"]==PXIeDoubleCount {
            clock=nil
            durations=[1]
            seconds=1
        } else if let prior=states.first.flatMap(RingReport.wrappingDuration) {
            clock=nil
            durations=[prior]
            seconds=prior
        } else {
            let ordinary=RingReport.durations.filter { duration in
                guard RingReport.accepts(duration,version:target.version) else {return false}
                guard RingReport.wraps(duration) else {return true}
                guard let history=menu.history else {return false}
                return RingReport.nextRound(history,card:"A",seconds:duration)==1
            }
            durations=ordinary+checks.map{$0.action.seconds}
            seconds=durations.contains(preferred) ? preferred:4
            clock=checks.first{$0.action.seconds==preferred}
        }
    }
}

/// Keep raw payload, exact encoded waveform length and RAM preflight
/// separate. The signed integrated app and standalone viewer have different
/// ownership during the anonymous pipe handoff.
extension BulkRate {
    var rollovers:Int {
        turns ? Int(PXIeSweepLaps(UInt32(count),RingLayout(bulk:self).largeFlag)):0
    }
    var dmaSizeLabel:String {eight ? "8 MiB":large ? "2 MiB":"512 KiB"}
    var menuLabel:String {nominalRate+" MB/s · "+dmaSizeLabel}
    var memoryHint:String {
        if self == .eight667 {
            return L("{0} DMA reads to RAM · {1} rollovers. Wait for both cards to finish before the next pass.",count,rollovers)
        }
        if turns {
            return L("{0} DMA reads to memory · {1} rollovers. Stop finishes the current check. Complete both cards to start another 4 s pass.",count,rollovers)
        }
        return L("One card · {0} DMA reads · all 16 blocks per read stay in memory.",count)
    }
}

struct SD200StreamCost: Equatable {
    #if PXIE_NATIVE_DESK
    static let copies=1
    #else
    static let copies=2
    #endif
    let bytes:Int
    let mb:Int
    let payloadMBps:Double
    let importBytes:Int
    let requiredSpace:Int
    var throughput:String {
        payloadMBps.formatted(.number.precision(.fractionLength(0...2)))
    }
    init?(seconds:Int,both:Bool,layout:RingLayout = .ordinary,importBytes:Int=0) {
        let modes=both ? RingReport.duoDurations:RingReport.durations+RingReport.clockDurations
        guard modes.contains(seconds), layout.units==1 || (!both && layout.limit(seconds)>0) else {return nil}
        let count=both ? 2:1
        bytes=count*RingWriter.waveformBytes(seconds:seconds,layout:layout)
        let fresh=Self.copies*RingWriter.requiredMemory(seconds:seconds,both:both,layout:layout)
        guard importBytes>=0,importBytes<=Int.max-fresh else {return nil}
        self.importBytes=importBytes
        requiredSpace=fresh+importBytes
        mb=(bytes+999_999)/1_000_000
        payloadMBps=Double(count*8000)/Double(layout.periodNS(seconds))
    }
}


/// Latest driver-validated copy for the display. The GUI never holds a
/// ring slot or delays a DMA turn. Dropping a preview leaves the recording
/// untouched. A paired snapshot only replaces the prior one after B.
final class SD200StreamMonitor: @unchecked Sendable {
    struct Envelope:Encodable {
        let low,high:Int
    }
    struct Window:Sendable,Codable {
        let name:String
        let index,target,divisor:Int
        let bytes:Data
        var previewClock:StreamPreviewClock?=nil
        var hostBytesPerSecond:Int?=nil

        // Retain all signed extremes. Skip the final overlap, which is
        // the beginning of the next window and may still change.
        func bins(_ lane:Int,expanded:Bool=false)->[Envelope] {
            guard (0..<4).contains(lane),bytes.count==PXIeStreamWindowBytes else {return []}
            // Four groups per bin in the full workspace. Compact views and
            // diagnostic receipts retain the original 30-group envelopes.
            let width=expanded ? 4:30
            return bytes.withUnsafeBytes { p in
                return (0..<(PXIeStreamBlockBytes/8/width)).map { j in
                    var lo=511,hi = -512
                    for i in j*width..<(j+1)*width {
                        let x=p.loadUnaligned(fromByteOffset:i*8+lane*2,as:Int16.self)
                        let code=Int(Int16(littleEndian:x))>>6
                        lo=min(lo,code)
                        hi=max(hi,code)
                    }
                    return Envelope(low:lo,high:hi)
                }
            }
        }
    }

    private let lock=NSLock()
    struct Reading:Equatable,Encodable {
        let column:Int
        let low,high,mean,acRMS,rms,peakToPeak:Double
        let atMinRail,atMaxRail:Int
        init(_ lane:RingCodeLevels.Lane,scale:CenteredLevels.Scale?) {
            column=lane.column
            let gain=scale?.mvPerCode ?? 1,zero=scale?.zeroMV ?? 0
            mean=lane.mean*gain+zero
            low=Double(lane.minCode)*gain+zero
            high=Double(lane.maxCode)*gain+zero
            acRMS=lane.acRMS*gain
            rms=scale==nil ? lane.rms:hypot(mean,acRMS)
            peakToPeak=Double(lane.maxCode-lane.minCode)*gain
            atMinRail=lane.atMinRail
            atMaxRail=lane.atMaxRail
        }
    }
    struct Inputs {
        let codes:[Reading]
        let estimates:[Reading]?
    }
    struct Display {
        let window:Window
        let inputs:Inputs?
        let scales:[CenteredLevels.Scale]?
        // Match the unpaired view, merging both lanes at every x.
        func inputBins(_ input:Int,expanded:Bool=false)->[Envelope] {
            guard inputs != nil,(0...1).contains(input) else {return []}
            return zip(window.bins(input,expanded:expanded),window.bins(input+2,expanded:expanded)).map { a,b in
                Envelope(low:min(a.low,b.low),high:max(a.high,b.high))
            }
        }
        let codes:[Reading]
        let estimates:[Reading]?
        let tableSHA256:String?
        let binding:UInt64?
        var nominalMS:Double {Double(PXIeStreamBlockBytes/8)*Double(window.divisor)*0.8e-6}
    }

    /// Freeze the same post-ACK copy consumed by the workbench. An
    /// opt-in local diagnostic performs this once after acquisition. The
    /// digest includes the overlap. Bins and levels exclude the overlap.
    struct Receipt:Encodable {
        let card,unit,windowSHA256:String
        let index,target,divisor,groups:Int
        let nominalMS:Double
        let bins:[[Envelope]]
        let codes:[Reading]
        let estimates:[Reading]?
        let tableSHA256:String?
        let binding:UInt64?
        let clock:StreamPreviewClock?
        let timebaseVerified=false,physicalChannelsVerified=false,voltageVerified=false
        init(_ d:Display) {
            let w=d.window
            card=w.name
            index=w.index
            target=w.target
            divisor=w.divisor
            groups=PXIeStreamBlockBytes/8
            nominalMS=d.nominalMS
            windowSHA256=SHA256.hash(data:w.bytes).map {String(format:"%02x",$0)}.joined()
            bins=(0..<4).map {w.bins($0)}
            codes=d.codes
            estimates=d.estimates
            tableSHA256=d.tableSHA256
            binding=d.binding
            clock=d.estimates==nil ? nil:w.previewClock
            unit=d.estimates==nil ? "code":"mV-est"
        }
        func matches(_ report:RingReport)->Bool {
            guard report.normalInputClock,report.probeVersion>=237,report.card==card,
                  let front=report.front,index==report.logicalWindows-1,index>=0,
                  target==report.layout.logicalLimit(report.seconds),divisor==report.divisor,
                  codes.count==4,bins.count==4,bins.allSatisfy({$0.count==128})
            else {return false}
            guard let estimates else {return tableSHA256==nil && binding==nil && clock==nil}
            guard estimates.count==4,tableSHA256==front.tableSHA256,binding==front.binding,
                  let clock,clock.round==report.round,clock.frontKey==front.fields["RingFrontKey"],
                  let low=front.fields["RingFrontOffset0"],let high=front.fields["RingFrontOffset1"]
            else {return false}
            return report.registryID=="0x"+String(clock.registry,radix:16) &&
                clock.centers==low | (high<<16) && clock.limit==report.frameLimit &&
                clock.method==report.layout.method(report.seconds)
        }
    }

    // Called before the first acquisition. Missing or partial scale
    // evidence leaves the entire preview in raw ADC units.
    private var scales=[StreamPreviewScale]()
    private var configured=false
    func useScales(_ values:[StreamPreviewScale]) {
        lock.lock()
        defer {lock.unlock()}
        guard allowsScales,StreamLevels.hasTwoInputs(divider) || switched != nil,
              !configured,partial==nil,latest.isEmpty else {return}
        configured=true
        guard values.map(\.card)==names,
              Set(values.map(\.registryID)).count==names.count,
              Set(values.map(\.binding)).count==names.count,
              values.allSatisfy({$0.scales.count==2}) else {return}
        scales=values
    }

    /// A single private window, copied after ACK. Do all statistics and
    /// conversion *after* dropping the lock. Never ask the board for data.
    func display()->[Display] {
        lock.lock()
        let windows=latest,plans=scales
        lock.unlock()
        guard windows.count==names.count else {return []}
        var result=[Display]()
        for (i,w) in windows.enumerated() {
            guard let traces=RingCodeLevels.previewColumns(w.bytes) else {return []}
            let lanes=traces.lanes
            let plan:StreamPreviewScale?
            if let context=switched {
                if let scale=plans.first,plans.count==1,
                   w.previewClock?.matches(scale,seconds:context.seconds,round:context.round,doubleWindow:context.layout.doubleWindow,bulk:context.layout.bulk)==true {
                    plan=scale
                } else {plan=nil}
            } else {
                plan=plans.indices.contains(i) && w.previewClock==nil ? plans[i]:nil
            }
            let codes=lanes.map {Reading($0,scale:nil)}
            let estimates=plan.map { p in lanes.map {Reading($0,scale:p.scales[CenteredLevels.Layout.decimated.input(for:$0.column)])} }
            // Regular two-input selectors have a measured layout even
            // without scaling. A switched selector needs this very window's
            // clock, binding and centre readbacks to match its saved plan.
            let paired=switched==nil ? (StreamLevels.hasTwoInputs(w.divisor) && w.previewClock==nil):plan != nil
            let inputs=paired ? Inputs(codes:traces.inputs.map {Reading($0,scale:nil)},
                estimates:plan.map { p in traces.inputs.map {Reading($0,scale:p.scales[$0.column])} }):nil
            result.append(Display(window:w,inputs:inputs,scales:plan?.scales,codes:codes,estimates:estimates,
                                  tableSHA256:plan?.tableSHA256,binding:plan?.binding))
        }
        return result
    }
    private let names:[String],count:Int,divider:Int
    private let allowsScales:Bool
    private let switched:(seconds:Int,round:Int,layout:RingLayout)?
    private var partial:Window?
    private var latest=[Window]()
    private var transfer:SD200PreviewPipe.Handoff?
    var handoff:SD200PreviewPipe.Handoff? {lock.withLock {transfer}}
    func showHandoff(_ next:SD200PreviewPipe.Handoff?) {
        lock.withLock {transfer=next}
    }

    struct Volume:Equatable,Sendable {
        let bytes,target:Int
        let staged:Bool
        var fraction:Double {Double(bytes)/Double(target)}
    }
    private var delivered=0
    var volume:Volume? {
        lock.withLock {
            let current=forward ? delivered:(latest.first?.index ?? -1)+1
            guard current>0,current<=count else {return nil}
            let unit=names.count*PXIeStreamBlockBytes
            return Volume(bytes:current*unit,target:count*unit,staged:forward)
        }
    }
    func received(windows:Int) throws {
        try lock.withLock {
            guard forward,windows>=delivered,windows<=count else {throw StreamMemory.invalid}
            delivered=windows
        }
    }

    let forward:Bool
    init?(_ action:SD200Action,duoSeconds:Int=DuoRecording.seconds,conditionedDuo:Bool=false,forward:Bool=false) {
        self.forward=forward
        switch action {
        case .stream(let card,let seconds,let round,let prior):
            guard ["A","B"].contains(card),RingReport.limit(seconds)>0 else {return nil}
            let wide=prior=="wide",bulk=prior.flatMap(BulkRate.init(token:))
            if let bulk,seconds != bulk.seconds || !(1...PXIeRingRounds).contains(round) {return nil}
            let layout=bulk.map(RingLayout.init(bulk:)) ?? RingLayout(doubleWindow:wide)
            if wide && (seconds != 1 || round != 1) {return nil}
            allowsScales=prior=="front" || wide || bulk != nil
            switched=allowsScales && layout.hasFrontClock(seconds,version:PXIeStampAPI-0x51600000+5)
                ? (seconds,round,layout):nil
            names=[card]
            count=layout.logicalLimit(seconds)
            divider=layout.divisor(seconds)
        case .duo:
            guard RingReport.duoDurations.contains(duoSeconds) else {return nil}
            names=["A","B"]
            allowsScales=conditionedDuo
            switched=nil
            count=RingReport.logicalLimit(duoSeconds)
            divider=RingReport.divider(duoSeconds)
        default: return nil
        }
    }
    func push(_ w:Window) {
        guard names.contains(w.name),w.target==count,w.divisor==divider,(0..<count).contains(w.index),
              w.bytes.count==PXIeStreamWindowBytes,lock.try() else {return}
        defer {lock.unlock()}
        guard (latest.first?.index ?? -1)<w.index else {return}
        if names.count==1 {latest=[w];return}
        if w.name=="A" {
            if (partial?.index ?? -1)<w.index {partial=w}
        } else if let a=partial,a.index==w.index {
            latest=[a,w]
            partial=nil
        }
    }
    // The sender only samples the latest coherent snapshot. Its queue
    // never holds this lock while encoding a packet or writing the pipe.
    func previewSnapshot()->([Window],[StreamPreviewScale]) {
        lock.lock()
        defer {lock.unlock()}
        return (latest,scales)
    }

    // Standalone receives the entire pair in one publication. Require the
    // same route, pacing and order as push(), even if previews were skipped.
    func acceptPreview(_ windows:[Window],plans:[StreamPreviewScale]) throws {
        guard windows.map(\.name)==names,let index=windows.first?.index,(0..<count).contains(index),
              windows.allSatisfy({ w in
                  w.index==index && w.target==count && w.divisor==divider &&
                  w.bytes.count==PXIeStreamWindowBytes && (w.hostBytesPerSecond ?? 0)>=0
              }),plans.isEmpty || (allowsScales && (StreamLevels.hasTwoInputs(divider) || switched != nil) &&
                  plans.map(\.card)==names && Set(plans.map(\.binding)).count==names.count &&
                  Set(plans.map(\.registryID)).count==names.count)
        else {throw StreamMemory.invalid}
        lock.lock()
        defer {lock.unlock()}
        guard (latest.first?.index ?? -1)<index,partial==nil,
              latest.isEmpty || scales==plans else {throw StreamMemory.invalid}
        configured=true
        scales=plans
        latest=windows
    }

    func snapshot()->[Window] {
        lock.lock()
        defer {lock.unlock()}
        return latest
    }
}

extension LaunchPair {
    /// A valid offline report alone cannot identify the active driver.
    func matchesLaunch(_ target:SD200Target) -> Bool {
        let rows=target.cards.map(\.probe)
        guard LaunchPair.hasData(rows),LaunchPair.validState(rows),verified(),
              cards.map(\.registryID)==target.cards.map(\.identity) else {return false}
        return zip(cards,rows).allSatisfy { report,row in
            report.words[0]&0xffff_ffff==UInt64(PXIeStampAPI) &&
                report.published==row.filter{$0.key.hasPrefix("Launch")}
        }
    }
}

struct SD200Target {
    /// Only used on an already validated pair of terminal publications.
    var sharedRecordCount:Int {
        if let n=cards.first?.probe["JointBurstCount"],[4,8,16].contains(n),
           cards.allSatisfy({$0.probe["JointBurstCount"]==n}) {return n}
        if let n=cards.first?.probe["JointInputTarget"],[4,8,16].contains(n),
           cards.allSatisfy({$0.probe["JointInputTarget"]==n}) {return n}
        return 2
    }

    let cards: [InstrumentStatus.Card]
    let version: Int
    let cold: Bool
    let tables, adjusted: Int
    let frontTests, edgeTests: Int
    let otherTunnelFunctions:Int

    static var versionNumber: Int { Int(PXIeStampAPI) - 0x51600000 + 5 }

    init(_ status: InstrumentStatus) throws {
        let cards = status.cards
        let supported = Self.versionNumber
        guard status.probeOK, status.capabilitiesOK, status.errors.isEmpty,
              cards.map(\.port) == [2, 3], Set(cards.map(\.registryID)).count == 2,
              cards.allSatisfy({ c in
                  c.registryID != 0 && c.probe["PCICommand"] == 0 && c.probe["ProbeVersion"] == supported &&
                  (c.probe["ChassisPort"] == nil || c.probe["ChassisPort"] == c.port) &&
                  (c.channels == nil || c.channels == 2) &&
                  c.probe["IDStatus"] == 1 && c.probe["BAR0Bytes"] == 262144 &&
                  !c.probe.contains { ($0.key.hasSuffix("Failure") || $0.key.hasSuffix("Retained")) && $0.value != 0 }
              }) else { throw Self.unavailable }
        var seen = 0
        for (index, card) in cards.enumerated() where card.probe.keys.contains(where: { $0.hasPrefix("Cal") }) {
            let p = card.probe
            guard index == seen, p["CalFailure"] == 0, p["CalRestored"] == 1, p["CalReady"] == 1,
                  p["CalMatched"] == 63, p["CalCount"] == CalibrationReport.bytes,
                  let start = p["CalBase"], let changes = p["CalChanges"],
                  CalibrationReport.validLocation(start, changes:changes),
                  let uniform = p["CalUniform"], (0...63).contains(uniform), uniform & 40 == 0
            else { throw Self.unavailable }
            seen += 1
        }
        tables = seen
        guard let trims=TomicTrimReport.count(RingReport.trimContext(cards.map(\.probe))), trims==0 || seen==2 else { throw Self.unavailable }
        adjusted=trims
        var n = 0
        for test in AnalogTest.allCases {
            let prefix = test == .front ? "Analog" : "Edge"
            for (i,c) in cards.enumerated() where c.probe.keys.contains(where: { $0.hasPrefix(prefix) }) {
                guard seen == 2, n == (test == .front ? i : 2+i), test.qualified(c.probe,index:i)
                else { throw Self.unavailable }
                n += 1
            }
        }
        frontTests = min(n,2)
        edgeTests = max(n-2,0)
        var recorded = 0
        for (index,c) in cards.enumerated() where c.probe.keys.contains(where:{ AnalogCapture.fields[$0] != nil }) {
            guard index==recorded, index<edgeTests, AnalogCapture.published(c.probe) else { throw Self.unavailable }
            recorded += 1
        }
        guard recorded==0 || recorded==edgeTests,
              let full=FullAnalogTrial.count(cards.map(\.probe)),
              full==0 || (frontTests==2 && edgeTests==0) else { throw Self.unavailable }
        let states=cards.map(\.probe)
        if states.contains(where:{$0["AnalogSweep"] != nil}) {
            guard full==0,edgeTests==0,!states.contains(where:{ row in
                row.keys.contains { k in
                    ["Sense","Tick","Launch","Fast","Comparator","Gate"].contains(where:k.hasPrefix)
                }
            }) else {throw Self.unavailable}
            if states.contains(where:{$0.keys.contains(where:{$0.hasPrefix("Joint")})}) {
                guard supported>=153,PairedAnalogTrial.finishedInput(states) else {throw Self.unavailable}
            }
            if states.contains(where:{$0.keys.contains(where:{$0.hasPrefix("Manual") || $0.hasPrefix("Input")})}) {
                guard supported>=151,frontTests==2,adjusted==2,
                      let local=ManualReport.count(states),let input=InputReport.count(states),
                      local>0 || (supported>=152 && input>0)
                else {throw Self.unavailable}
            }
            if states.contains(where:{$0.keys.contains(where:{$0.hasPrefix("Ring") || $0.hasPrefix("Stream")})}) {
                guard supported>=150,frontTests==2,adjusted==2,RingReport.predecessor(states)==PXIeRingAfterFront,
                      DuoRecording.committed(states) || DuoRecording.completedWait(states) || RingReport.trimContext(states) != states
                else {throw Self.unavailable}
            }
        }
        if states.contains(where:{$0["InputStimulus"] != nil}) {
            guard full==0,adjusted==2,frontTests==2,edgeTests==0,
                  let bursts=BurstReport.count(states),bursts>0 else {throw Self.unavailable}
        }
        guard JointGate.validState(states),ComparatorStart.count(states) != nil,LaunchPair.validState(states),TickReport.count(states) != nil,SenseReport.count(states) != nil,InputReport.count(states) != nil,ManualReport.count(states) != nil else {throw Self.unavailable}
        if states.contains(where:{ state in state.keys.contains { $0.hasPrefix("Joint") } }) {
            guard full==0, frontTests==2, edgeTests==0, adjusted==2,
                  PairedAnalogTrial.committed(states) ||
                  [InputDepth.four,.eight,.sixteen].contains(where: {PairedAnalogTrial.committed(states,burst:true,stepDepth:$0)}) ||
                  PairedAnalogTrial.finishedInput(states) else { throw Self.unavailable }
        }
        if states.contains(where:{$0["RingDuo"] != nil || $0["RingTickets"] != nil || $0["RingFrontGate"] != nil ||
                                   $0.keys.contains(where:{$0.hasPrefix("RingStart")})}) {
            guard DuoRecording.committed(states) || DuoRecording.completedWait(states) else {throw Self.unavailable}
        }
        cold = cards.allSatisfy { c in
            c.probe["ConfigStatus"] == 1 && c.probe["Recheck"] == nil &&
                !c.probe.keys.contains { k in
                    k != "LinkStatus" && ["Cal", "Stamp", "Link", "Map", "Ring", "Stream", "Depth", "Cross", "Pattern", "Record", "Align", "Start", "Listen", "Recheck"].contains(where: k.hasPrefix)
                }
        }
        guard cold || (status.adcAlignmentOK && cards.allSatisfy({ c in
            let p = c.probe
            return c.patternReported && p["ConfigStatus"] == 32 && p["RecheckRestored"] == 1 &&
                (p["Recheck"] == 2 || p["Recheck"] == 3 && (p["RingClosed"] != nil || p["CalReady"] == 1)) &&
                p["ADCIdentifier"] == 0x41c && p["AlignADC"] == 0x8e0 &&
                DMAMapping.published(p) && DMALink.published(p, wide: true) && DMAStamp.published(p)
        })) else { throw Self.unavailable }
        self.cards = cards
        otherTunnelFunctions=status.otherTunnelFunctions ?? 0
        version = supported
    }

    static var unavailable: ScopeError {
        ScopeError(L("No matching ready SD200 pair. Check the signed host, card state and extension version."))
    }

    func actions(seconds: Int) -> [SD200Action] {
        Menu(self).actions(seconds:seconds)
    }

    private enum StreamSlot {
        case front(Int)
        case ordinary
    }

    /// Menu generation is pure and local to one immutable target. Reuse
    /// expensive receipt checks when presenting many duration choices.
    /// Never persist this value or pass it to a device operation.
    fileprivate struct Menu {
        let target:SD200Target
        let history:RingReport.SingleHistory?
        private let fixed:[SD200Action]
        private let slot:StreamSlot?

        init(_ target:SD200Target, includeDurations:Bool=false) {
            self.target=target
            var insertion:StreamSlot?
            fixed=target.fixedActions(stream:&insertion)
            slot=insertion
            history=includeDurations || insertion != nil ? RingReport.SingleHistory(target.cards.map(\.probe)):nil
        }

        func actions(seconds:Int)->[SD200Action] {
            var proposed=fixed
            if let slot,let history {
                switch slot {
                case .front(let index):
                    let version=target.version
                    var choices:[SD200Action]=[]
                    if RingReport.clockCheck(seconds) || RingReport.durations.contains(seconds) {
                        for name in ["A","B"] {
                            if let n=RingReport.nextRound(history,card:name,seconds:seconds) {
                                choices.append(.stream(name,seconds,n,"front"))
                            }
                            if seconds==1 && RingReport.nextRound(history,card:name,seconds:1,doubleWindow:true)==1 {
                                choices.append(.stream(name,1,1,"wide"))
                            }
                            if version>=281 && (seconds==1 || seconds==4) {
                                for rate in BulkRate.allCases where rate.seconds==seconds && version>=rate.minimumVersion {
                                    if let n=RingReport.nextRound(history,card:name,seconds:seconds,bulk:rate) {
                                        choices.append(.stream(name,seconds,n,rate.token))
                                    }
                                }
                            }
                            if RingStep.waitSelector(seconds,version:version) != nil,
                               RingReport.nextRound(history,card:name,seconds:seconds,waitKey:1)==1 {
                                choices.append(.stream(name,seconds,1,"wait"))
                            }
                            if seconds==40,version>=206,RingReport.nextRound(history,card:name,seconds:40,stepKey:1)==1 {
                                choices.append(.stream(name,40,1,"step"))
                            }
                        }
                    }
                    proposed.insert(contentsOf:choices,at:index)
                case .ordinary:
                    if RingReport.durations.contains(seconds) {
                        let prior:String?
                        switch history.source {
                        case PXIeRingAfterDepth: prior="depth"
                        case 1...2: prior="finite"+String(history.source)
                        default: prior=nil
                        }
                        for name in ["A","B"] {
                            if let n=RingReport.nextRound(history,card:name,seconds:seconds) {
                                proposed.append(.stream(name,seconds,n,prior))
                            }
                        }
                    }
                }
            }
            guard target.otherTunnelFunctions != 0 else {return proposed}
            // Match the signed host's independent live topology checks. Local
            // operations and historical file access are unaffected.
            return proposed.filter { action in
                switch action {
                case .prepare,.launch,.gate,.duo,.shared,.joint,.jointInput:return false
                default:return true
                }
            }
        }
    }

    var nextDuoRound:Int? {
        guard !cold,otherTunnelFunctions==0,cards.first?.probe["RingDuo"]==1 else {return nil}
        return DuoRecording.nextIndependent(cards.map(\.probe))
    }

    private func fixedActions(stream:inout StreamSlot?)->[SD200Action] {
        if hasLiveHistory {
            guard canResumeBuffer else {return []}
            let rows=cards.map(\.probe)
            var options:[SD200Action]=[]
            if let name=InputReport.repeatable(rows) {options.append(.input(name))}
            if let name=InputReport.next(rows) {options.append(.input(name))}
            return options
        }
        if cold { return [.prepare] }
        let p = cards.map(\.probe)
        if JointGate.hasData(p) {return []}
        if ComparatorStart.hasData(p) {
            guard let card=ComparatorStart.next(p) else {return []}
            return [.startEdge(card)]
        }
        if LaunchPair.hasData(p) {return []}
        if p.contains(where:{$0["RingDuo"] != nil}) {return nextDuoRound==nil ? []:[.duo]}
        if p.contains(where:{ state in state.keys.contains { $0.hasPrefix("Joint") } }) {
            return JointSeriesPass.next(p) != nil ? [.joint]:[]
        }
        if tables > 0 && p.contains(where: { $0["Recheck"] != 2 && $0["RingClosed"] == nil }) { return [] }
        let fresh = !p.contains { board in
            board.keys.contains { k in
                board.hasLiveActivity(k) || ["Record","Events","Listen","Cross","Depth","Preview","Response","Ring","Stream"].contains(where:k.hasPrefix)
            }
        }
        if tables == 1 { return fresh ? [.calibration("B")] : [] }
        let mixed=p.contains(where:{$0["AnalogSweep"] != nil})
        if mixed {
            if let (test,name)=AnalogTest.next(p),test == .front {return [.analog(.front,name)]}
            guard version>=150,adjusted==2,frontTests==2,edgeTests==0 else {return []}
        }
        var choices: [SD200Action] = []
        if fresh, let card=TomicTrimReport.next(p) { choices.append(.trim(card)) }
        for receiver in TickReceiver.allCases {
            if let card=TickReport.next(p,receiver:receiver) {choices.append(.tick(card,receiver))}
        }
        if fresh,version>=203,tables==2,LaunchPair.eligible(p) {choices.append(.launch)}
        if p.contains(where:{$0["TickReady"] != nil}) {return choices}
        if adjusted==1 { return choices }
        let priorFull=p.contains { row in row.keys.contains { $0.hasPrefix("Fast") } }
        if adjusted==2 && frontTests==2 && edgeTests==0 && RingReport.predecessor(p)==PXIeRingAfterFront {
            if DuoRecording.mayArm(p,conditioned:true) {choices.append(.duo)}
            stream = .front(choices.count)
            if p.contains(where:{$0["RingSource"] != nil}) {return choices}
        }
        if mixed && version<151 {return choices}
        if let name=BurstReport.next(p) {choices.append(.burst(name))}
        if p.contains(where:{$0["InputStimulus"] != nil}) {return choices}
        if let name=ManualReport.next(p) {choices.append(.manual(name))}
        if let next=ManualReport.continuation(p) {choices.append(.manual(next.card))}
        if !mixed,let name=ManualReport.next(p,change:true) {choices.append(.returnStep(name))}
        if version>=161,let name=InputReport.repeatable(p) {choices.append(.input(name))}
        if (!mixed || version>=152),let name=InputReport.next(p) {choices.append(.input(name))}
        if mixed {
            if PairedAnalogTrial.mayArm(p,fixed:true) {choices.append(.jointInput)}
            return choices
        }
        if p.contains(where:{ $0["InputReady"] != nil }) {return choices}
        if let name=SenseReport.next(p) {choices.append(.sense(name))}
        if JointGate.eligible(p) {choices.append(.gate)}
        if let name=ComparatorStart.next(p) {choices.append(.startEdge(name))}
        if p.contains(where:{ $0["SenseReady"] != nil }) {return choices}
        if PairedAnalogTrial.mayArm(p) {
            choices.append(.joint)
            if version>=143 {choices.append(.jointInput)}
        }
        if let name=FullAnalogTrial.next(p) { choices.append(.fullEdge(name)) }
        if priorFull { return choices }
        if let (test,name) = AnalogTest.next(p) {
            let recorded=AnalogCapture.published(p[0])
            if !recorded { choices.append(.analog(test,name)) }
            if test == .edge && (name=="A" || recorded) { choices.append(.edgeRecord(name)) }
        }
        if adjusted>0 || frontTests == 1 || edgeTests > 0 { return choices }
        if !p.contains(where: { $0.keys.contains { $0.hasPrefix("Ring") || $0.hasPrefix("Stream") } }) {
            if let closed = RingReport.depthCounts(p) {
                let sequence = [[0,0], [1,0], [2,0], [2,1]]
                if let i = sequence.firstIndex(of: closed) {
                    choices.append(.depth(DepthSource.labels[i]))
                }
            } else if !p.contains(where: { b in b.keys.contains { k in
                b.hasLiveActivity(k) || ["Listen","Cross","Depth","Preview","Response"].contains(where:k.hasPrefix)
            } }) {
                if FinitePass.first.canArm(p, card: "A") {
                    if fresh && tables == 0 { choices.append(.calibration("A")) }
                    choices += [.shared, .independent(1)]
                } else if FinitePass.second.canArm(p, card: "A") {
                    choices.append(.independent(2))
                }
            }
        }
        if DuoRecording.mayArm(p) { choices.append(.duo) }
        stream = .ordinary
        return choices
    }
}

#if PXIE_NATIVE_DESK
typealias SD200Stop = StreamStop
#else
/// An ordinary stop is sent only after the signed host has opened the
/// private staging file and installed its cooperative SIGINT handler.
final class SD200Stop: @unchecked Sendable {
    private let lock = NSLock()
    private var pending = false
    func request() { lock.lock(); pending = true; lock.unlock() }
    var requested: Bool { lock.lock(); defer { lock.unlock() }; return pending }
}

#endif

struct SD200Result {
    let status: InstrumentStatus
    let folder: URL
    let recording: SD200Recording?
    var duoNoStart:DuoNoStart?=nil
    var noStart:RingReport?=nil
    var quietLevels:StreamStartLevels?=nil
    var report: AnalogReport?
    var readbacks: [TomicTrimReport] = []
    var tickChecks:[TickReport]=[]
    var startCheck:LaunchPair?
    var gateCheck:JointGate?
    var comparatorChecks:[ComparatorStart]=[]
    var centerChecks:[SenseReport]=[]
    var manuals:[ManualReport]=[]
    var bursts:[BurstReport]=[]
    var inputs:[InputReport]=[]
}

struct SD200Plan {
    // Only an explicit local user action may request the bounded PFI test.
    // Never transport this setting through the generic command pipe.
    var pfi1=false
    let target: SD200Target
    let action: SD200Action
    var localRound:Int {
        guard case .manual=action else {return 1}
        return ManualReport.continuation(target.cards.map(\.probe))?.round ?? 1
    }
    let sense:SenseChoice?
    let burstDepth:InputDepth
    let localDepth:InputDepth
    let inputDepth:InputDepth
    let inputOrigin:InputOrigin
    let inputArm:Int
    let inputHoldoff:InputHoldoff
    let inputSeries:Bool
    let inputDeadline:InputDeadline
    let trigger:FullTriggerChoice?
    let rangeMV,bandMHz:Int?
    let secondPreset:TomicFrontPreset?
    var requestedSweep:TomicFrontPreset? {
        TomicFrontPreset(rangeMV:rangeMV ?? 1000,bandMHz:bandMHz ?? 20,version:target.version,second:secondPreset)
    }
    let position:TomicPosition
    let duoPaths:DuoPositions
    let duoSeconds:Int
    let duoRound:Int
    let duoStart:Bool
    let duoLevel:DuoLevel?
    let duoStep:DuoStep?
    var duoKey:Int? {duoStep?.key ?? duoLevel?.key ?? trigger?.key}
    let jointBurst:Bool
    let jointPass:Int
    let clockSeries,pulseClock:Bool
    init(target:SD200Target,action:SD200Action,trigger:FullTriggerChoice?=nil,rangeMV:Int?=nil,bandMHz:Int?=nil,sense:SenseChoice?=nil,
         position:TomicPosition = .zero,duoPaths:DuoPositions = .zero,duoSeconds:Int=DuoRecording.seconds,duoRound:Int=1,duoStart:Bool=false,duoLevel:DuoLevel?=nil,duoStep:DuoStep?=nil,secondPreset:TomicFrontPreset?=nil,burstDepth:InputDepth = .four,localDepth:InputDepth = .two,inputDepth:InputDepth = .two,inputOrigin:InputOrigin = .standard,inputArm:Int=0,inputHoldoff:InputHoldoff = .off,inputSeries:Bool=false,inputDeadline:InputDeadline = .standard,jointBurst:Bool=false,jointPass:Int=0,clockSeries:Bool=false,pulseClock:Bool=false) {
        self.burstDepth=burstDepth
        self.localDepth=localDepth
        self.inputDepth=inputDepth
        self.inputOrigin=inputOrigin
        self.inputArm=inputArm
        self.inputHoldoff=inputHoldoff
        self.inputSeries=inputSeries
        self.inputDeadline=inputDeadline
        self.jointBurst=jointBurst
        self.jointPass=jointPass;self.clockSeries=clockSeries;self.pulseClock=pulseClock
        self.secondPreset=secondPreset
        self.duoSeconds=duoSeconds
        self.duoRound=duoRound
        self.duoStart=duoStart
        self.duoLevel=duoLevel
        self.duoStep=duoStep
        self.position=position
        self.duoPaths=duoPaths
        self.sense=sense
        self.target=target
        self.action=action
        self.trigger=trigger
        self.rangeMV=rangeMV
        self.bandMHz=bandMHz
    }

    var conditionedDuo:Bool {
        action == .duo && RingReport.predecessor(target.cards.map(\.probe))==PXIeRingAfterFront
    }

    var fullRound:Int? {
        guard case .fullEdge(let name)=action else { return nil }
        return FullAnalogTrial.nextRound(target.cards.map(\.probe),card:name)
    }

    var title:String {
        if case .stream(let name,_,1,"wait")=action,let sense {
            return L("Wait on {0}{1} · {2} · {3} mV",name,sense.input,sense.rising ? "↑":"↓",sense.levelText)
        }
        if case .stream(let name,40,1,"step")=action,let trigger {
            return L("Start {0}{1} · {2} mV · 40 s",name,trigger.input,trigger.rising ? "↑ −40":"↓ +40")
        }
        if case .burst(let name)=action {
            return L("Test {0} analog edges · {1}",burstDepth.rawValue,(trigger ?? .standard(name)).description(name))
        }
        if case .manual(let name)=action,localDepth != .two {
            return L("Local references · {0} · {1} records",name,localDepth.rawValue)
        }
        if action == .duo {
            if duoRound>1 {return L("Record both again · 20 s · run {0} of {1}",duoRound,Int(PXIeDuoRepeatLimit))}
            if let step=duoStep {
                return L("Test both cards with an internal step on A{0} · 20 s",step.edge.input)
            }
            if duoStart,let input=duoLevel?.input ?? trigger?.input {return L("Wait for A{0} · both cards · {1} s · ÷6250",input,duoSeconds)}
            if duoStart {return L("Start both on PXI_Trig0 · {0} s · ÷6250",duoSeconds)}
            let d=RingReport.divider(duoSeconds)
            return conditionedDuo ? L("Both front ends · {0} s · ÷{1}",duoSeconds,d) :
                L("Record both cards · {0} s · ÷{1}",duoSeconds,d)
        }
        if case .input(let name)=action,let sense {
            let summary=L("{0} edges · {1}{2} · {3} mV",inputDepth.rawValue,name,sense.input,sense.levelText)
            var label=inputOrigin == .standard ? summary:summary+" · "+L("Pre-trigger")+" "+String(inputOrigin.rawValue*25)+"%"
            if inputHoldoff != .off {label+=" · "+L("Trigger holdoff · {0} µs",inputHoldoff.us)}
            if inputDeadline != .standard {label+=" · "+L("Edge wait · {0} ms",inputDeadline.us/1000)}
            if inputSeries {return L("Capture {0} of {1} · {2}",inputArm,PXIeInputArmLimit,label)}
            return inputArm==0 ? label:L("Wait {0} of {1} · {2}",inputArm,PXIeInputArmLimit,label)
        }
        if case .sense(let name)=action,let sense {
            return L("Quiet check · {0}{1} · {2} mV",name,sense.input,sense.levelText)
        }
        if case .analog(.front,let name)=action,let rangeMV {
            if secondPreset != nil {return L("Verify {0} · independent input settings",name)}
            return L("Verify front end · {0} · 1 MΩ DC · {1} Vpp · {2} MHz",name,TomicProfile.spanV(rangeMV),bandMHz ?? 20)
        }
        if jointBurst,let trigger {
            let label=trigger.jointBurstTitle(burstDepth.rawValue)
            return jointPass>0 ? L("Group {0} of {1}",jointPass,clockSeries ? JointSeriesPass.clockLimit:JointSeriesPass.limit)+" · "+label:label
        }
        if case .joint=action,let trigger {return trigger.jointTitle}
        if action == .jointInput,let sense {
            let label=L("{0} edges · A{1} · {2} mV → both cards",inputDepth.rawValue,sense.input,sense.levelText)
            let pre=inputOrigin == .standard ? label:label+" · "+L("Pre-trigger")+" "+String(inputOrigin.rawValue*25)+"%"
            var summary=pre
            if inputHoldoff != .off {summary+=" · "+L("Trigger holdoff · {0} µs",inputHoldoff.us)}
            if inputDeadline != .standard {summary+=" · "+L("Edge wait · {0} ms",inputDeadline.us/1000)}
            return summary
        }
        if case .edgeRecord(let name)=action {
            return L("Two short records · {0} · ÷1250",(trigger ?? .standard(name)).description(name))
        }
        if case .fullEdge(let name)=action,let round=fullRound {
            return L("Round {0} of {1} · {2}",round,PXIeFullPasses,trigger?.captureTitle(name) ?? action.title)
        }
        return action.title
    }

    static var changed: ScopeError { ScopeError(L("The selected card, acquisition order or driver binding changed.")) }

    static func checkedHost() throws {
        #if PXIE_PAD_MINI
        throw changed
        #elseif os(iOS)
        try SD200Native.checkIdentity()
        #else
        guard let rule = DeskHostIdentity.verifiedRule() else {
            throw ScopeError(L("The installed PXIeHost did not pass the app and team signature checks."))
        }
        #if PXIE_NATIVE_DESK
        try SD200Native.checkIdentity(rule)
        #else
        _ = rule
        #endif
        #endif
    }

    static func acceptsCache(_ args:[String]) -> Bool {
        args==[JointGate.cache,"AB"] || args==[LaunchPair.cache,"AB"] || args.count==2 && ["A","B"].contains(args[1]) &&
            (args[0]=="calibration-cache" || args[0]==CalibrationHistory.cache || args[0]==TomicTrimReport.cache || args[0]==TickReport.cache || args[0]==ComparatorStart.cache || args[0]==SenseReport.cache || args[0]==InputReport.cache || args[0]==ManualReport.cache || args[0]==BurstReport.cache || args[0]==AnalogCapture.cache ||
             AnalogTest.allCases.contains { $0.cacheCommand==args[0] })
    }

    static func cacheReply(_ args:[String]) throws -> Data {
        guard acceptsCache(args) else { throw changed }
        try checkedHost()
        #if PXIE_NATIVE_DESK
        return try SD200Native.cached(args)
        #elseif os(macOS)
        let process=Process()
        process.executableURL=ScopeHost.executable
        process.arguments=args
        return try ScopeHost.collect(process)
        #else
        throw changed
        #endif
    }

    static func root() throws -> URL {
        let manager = FileManager.default
        let base = try manager.url(for:.applicationSupportDirectory, in:.userDomainMask, appropriateFor:nil, create:true)
            .appendingPathComponent("ScopeDesk/SD200", isDirectory:true)
        try manager.createDirectory(at:base, withIntermediateDirectories:true, attributes:[.posixPermissions:0o700])
        return base.resolvingSymlinksInPath().standardizedFileURL
    }

    // Check the returned registry row against the original plan and the
    // file. Use the requested origin even when there were no DMA pages.
    func jointInputState(_ i:Int, count:Int, polls:Int, transfers:Int) throws -> [String:Int] {
        guard action == .jointInput,let sense,target.cards.indices.contains(i),
              inputDepth.permitsSharedInput(version:target.version),inputDeadline.sharedAvailable(target.version),
              inputHoldoff.fits(inputDepth,deadline:inputDeadline,version:target.version),
              (0...1).contains(i),(0...inputDepth.rawValue).contains(count),(1...(i==0 ? 81:220)).contains(polls),
              count==inputDepth.rawValue ? inputDepth.transfers.contains(transfers):transfers==0,
              inputOrigin == .standard || target.version>=165,inputHoldoff.sharedAvailable(target.version) else {throw Self.changed}
        let row=target.cards[i].probe
        guard let preset=TomicFrontPreset(snapshot:row),
              let packed=(i==0 ? TomicPosition.zero:position).listenerKey(
                preset:preset.field,version:target.version) else {throw Self.changed}
        let proof=PairedAnalogTrial.inputFields(i,phase:4,pages:count==inputDepth.rawValue ? inputDepth.pages:0,
            transfers:transfers,preset:packed,choice:sense,count:count,polls:polls,origin:inputOrigin,holdoff:inputHoldoff,depth:inputDepth,deadline:inputDeadline)
        return row.merging(proof) { _,new in new }
    }

    func arguments(before: InstrumentStatus, folder: URL) throws -> [String] {
        let current = try SD200Target(before)
        if inputDeadline != .standard {
            guard inputArm==0,!inputSeries else {throw Self.changed}
            switch action {
            case .input where inputDeadline.available(current.version): break
            case .jointInput where inputDeadline.sharedAvailable(current.version): break
            default: throw Self.changed
            }
        }
        if inputSeries {
            guard case .input=action,inputArm>0,inputDepth.canRepeatCompleted(current.version) else {throw Self.changed}
        }
        if inputHoldoff != .off {
            switch action {
            case .input where inputHoldoff.available(current.version) && inputHoldoff.fits(inputDepth,deadline:inputDeadline,version:current.version): break
            case .jointInput where inputHoldoff.sharedAvailable(current.version) && inputHoldoff.fits(inputDepth,deadline:inputDeadline,version:current.version): break
            default: throw Self.changed
            }
        }
        if inputArm != 0 {
            guard case .input=action,current.version>=161 else {throw Self.changed}
        }
        if inputOrigin != .standard {
            switch action {
            case .input where current.version>=158, .jointInput where current.version>=165: break
            default: throw Self.changed
            }
        }
        if case .burst(let name)=action {
            guard BurstLayout(burstDepth,version:current.version) != nil,
                  let preset=BurstSource.localPreset(current.cards[name=="A" ? 0:1].probe),
                  (trigger ?? .standard(name)).allowed(rangeMV:preset.rangeMV) else {throw Self.changed}
        } else if burstDepth != .four && !jointBurst { throw Self.changed }
        if localDepth != .two {
            guard case .manual=action,localRound==1,
                  localDepth.localRequest(round:localRound,version:current.version) != nil
            else {throw Self.changed}
        }
        if action == .jointInput && inputDepth != .two {
            guard inputDepth.permitsSharedInput(version:current.version),
                  PairedAnalogTrial.mayArm(current.cards.map(\.probe),fixed:true,depth:inputDepth)
            else {throw Self.changed}
        } else if inputDepth != .two {
            guard case .input=action,current.version>=inputDepth.minimumVersion,
                  inputDepth != .sixteen || inputArm==0 || inputDepth.canRenew(current.version)
            else {throw Self.changed}
        }
        guard current.cards == target.cards, current.cold == target.cold,
              current.actions(seconds:action.seconds).contains(action) else { throw Self.changed }
        let ids = current.cards.map(\.identity)
        if jointPass != 0 && !jointBurst {throw Self.changed}
        guard !pulseClock || (action == .joint && clockSeries && jointBurst && jointPass>0 &&
              current.version>=304 && JointSeriesPass.clockFront(current.cards.map(\.probe))?.field==PXIeWidePilotFront),
              JointSeriesPass.workflow(current.cards.map(\.probe),clock:clockSeries,burst:jointBurst,
                                      depth:burstDepth,pass:jointPass,trigger:trigger) else {throw Self.changed}
        if jointBurst {
            guard action == .joint,trigger?.sharedSteps(version:current.version)==true,
                  JointSeriesPass.admits(current.cards.map(\.probe),burst:true,depth:burstDepth,pass:jointPass)
            else {throw Self.changed}
        } else if action == .joint && !PairedAnalogTrial.mayArm(current.cards.map(\.probe)) {
            throw Self.changed
        }
        if action == .duo {
            guard duoRound==(current.nextDuoRound ?? 1),
                  duoRound==1 || (duoSeconds==20 && !duoStart && duoKey==nil && duoPaths == .zero && conditionedDuo),
                  duoLevel==nil || trigger==nil,
                  duoStep==nil || (trigger==nil && duoLevel==nil && duoPaths == .zero && duoStart && duoSeconds==20),
                  RingReport.duoSelector(duoSeconds,version:current.version,sharedStart:duoStart,gateKey:duoKey) != nil,
                  duoKey==nil || conditionedDuo
            else {throw Self.changed}
            if let key=duoKey,JointGate.streamTags(current.cards.map(\.probe),key:key,positions:duoPaths)==nil {throw Self.changed}
        } else if duoRound != 1 || duoStep != nil || duoLevel != nil || duoStart || duoSeconds != DuoRecording.seconds {throw Self.changed}
        if duoPaths != .zero {
            guard conditionedDuo,duoPaths.valid(current.cards.map(\.probe),version:current.version)
            else {throw Self.changed}
        }
        if RingReport.clockCheck(action.seconds) {
            guard case .stream(let name,_,let round,"front")=action,
                  let preset=TomicFrontPreset(snapshot:current.cards[name=="A" ? 0:1].probe),
                  RingReport.clockPoint(round,key:position.ringKey(preset:preset.field,version:current.version),seconds:action.seconds)
            else {throw Self.changed}
        }
        if position != .zero && action != .jointInput {
            guard let name=action.positionCard,action.seconds==0 || current.version>=125,
                  action.seconds==0 || position.loadMask==0 || current.version>=141,
                  let preset=TomicFrontPreset(snapshot:current.cards[name=="A" ? 0:1].probe),
                  (action.seconds==0 ? position.localKey(preset:preset.field,version:current.version):
                   position.ringKey(preset:preset.field,version:current.version)) != nil else {throw Self.changed}
        }
        if rangeMV != nil || bandMHz != nil || secondPreset != nil {
            guard case .analog(.front,_) = action,rangeMV != nil,
                  secondPreset==nil || bandMHz != nil,requestedSweep != nil
            else { throw Self.changed }
        }
        if case .stream(let name,let length,1,"wait")=action {
            guard let sense,trigger==nil,position == .zero,current.version>=207,
                  RingStep.inputChoice(sense.arguments,board:current.cards[name=="A" ? 0:1].probe)==sense,
                  RingReport.nextRound(current.cards.map(\.probe),card:name,seconds:length,waitKey:sense.key)==1
            else {throw Self.changed}
        }
        if case .stream(let name,40,1,"step")=action {
            guard let trigger,position == .zero,current.version>=206,
                  RingReport.nextRound(current.cards.map(\.probe),card:name,seconds:40,stepKey:trigger.key)==1
            else {throw Self.changed}
        }
        if let trigger {
            let index:Int
            switch action {
            case .joint,.gate,.duo: index=0
            case .burst(let name):
                guard current.version>=232, BurstSource.choice(key:trigger.key,card:name,version:current.version)==trigger
                else { throw Self.changed }
                index=name=="A" ? 0:1
            case .edgeRecord(let name):
                guard current.version>=249 else { throw Self.changed }
                index=name=="A" ? 0:1
            case .fullEdge(let name),.startEdge(let name),.stream(let name,40,1,"step"): index=name=="A" ? 0:1
            default: throw Self.changed
            }
            let row=current.cards[index].probe
            let span=action == .duo ? TomicFrontPreset(snapshot:row)?.range(trigger.input):row["AnalogRangeMV"]
            guard let span,trigger.allowed(rangeMV:span) else { throw Self.changed }
        }
        if sense != nil {
            switch action {
            case .sense,.input,.jointInput,.stream(_,_,1,"wait"): break
            default: throw Self.changed
            }
        }
        switch action {
        case .burst(let name):
            var args=[BurstReport.command,name]+ids
            if burstDepth == .four {args+=trigger?.arguments ?? []}
            else {args+=(trigger ?? .standard(name)).arguments+[String(burstDepth.rawValue)+"r"]}
            return args+[folder.path]
        case .returnStep(let name): return [ManualReport.stepCommand,name]+ids+[folder.path]
        case .manual(let name):
            if localDepth != .two {
                return [ManualReport.slotsCommand,name]+ids+[folder.path,String(localDepth.rawValue)+"r"]+position.arguments
            }
            if localRound>1 {
                return [ManualReport.repeatCommand,name]+ids+[folder.path,String(localRound)]+position.arguments
            }
            return [ManualReport.command,name]+ids+[folder.path]+position.arguments
        case .gate:
            guard let trigger,JointGate.eligible(current.cards.map(\.probe)) else {throw Self.changed}
            return [JointGate.command]+ids+trigger.arguments
        case .launch: return [LaunchPair.command]+ids
        case .startEdge(let name):
            guard let trigger,ComparatorStart.next(current.cards.map(\.probe))==name else {throw Self.changed}
            return [ComparatorStart.command,name]+ids+trigger.arguments
        case .tick(let name,let receiver): return [receiver.command,name]+ids
        case .input(let name):
            guard let sense,let preset=TomicFrontPreset(snapshot:current.cards[name=="A" ? 0:1].probe),
                  let wait=InputWait(inputArm,holdoff:inputHoldoff,series:inputSeries,deadline:inputDeadline,version:current.version),
                  InputReport.accepts(current.cards.map(\.probe),name:name,choice:sense,
                                      depth:inputDepth,origin:inputOrigin,arm:inputArm,holdoff:inputHoldoff,series:inputSeries,deadline:inputDeadline),
                  SenseChoice(key:sense.key,preset:preset,version:current.version)==sense
            else {throw Self.changed}
            let arguments=[InputReport.command,name]+ids+sense.arguments+inputDepth.suffix
            return arguments+inputOrigin.suffix+wait.suffix+[folder.path]
        case .sense(let name):
            guard let sense,SenseChoice(key:sense.key,rangeMV:sense.rangeMV,version:target.version)==sense,
                  current.cards[name=="A" ? 0:1].probe["AnalogRangeMV"]==sense.rangeMV
            else {throw Self.changed}
            return [SenseReport.command,name]+ids+sense.arguments
        case .duo:
            if duoRound>1 {return [DuoRecording.nextCommand]+ids+[folder.path,String(duoRound)]}
            if let duoStep {
                return [DuoRecording.frontCommand]+ids+[folder.path]+duoStep.arguments
            }
            if let duoLevel {
                return [DuoRecording.frontCommand]+ids+[folder.path,DuoPositions.levelToken(duoSeconds)]+duoLevel.arguments+duoPaths.arguments
            }
            if let trigger {
                return [DuoRecording.frontCommand]+ids+[folder.path,DuoPositions.gateToken(duoSeconds)]+trigger.arguments
            }
            let mode=duoStart ? [DuoPositions.startToken(duoSeconds)]:duoSeconds==DuoRecording.seconds ? []:[String(duoSeconds)+"s"]
            return [conditionedDuo ? DuoRecording.frontCommand:DuoRecording.command]+ids+[folder.path]+mode+duoPaths.arguments
        case .jointInput:
            guard let sense,let preset=TomicFrontPreset(snapshot:current.cards[0].probe),
                  SenseChoice(key:sense.key,preset:preset,version:current.version)==sense,
                  sense.held.localKey(preset:preset.field,version:current.version) != nil,
                  let right=TomicFrontPreset(snapshot:current.cards[1].probe),
                  position.listenerKey(preset:right.field,version:current.version) != nil else {throw Self.changed}
            let args=[PairedAnalogTrial.inputCommand]+ids+[folder.path]+sense.arguments
            let paths=args+position.listenerArguments+inputDepth.suffix
            return paths+inputOrigin.suffix+inputHoldoff.suffix+inputDeadline.suffix
        case .joint:
            if jointBurst {
                guard let trigger else {throw Self.changed}
                if jointPass != 0 {
                    return [PairedAnalogTrial.seriesCommand]+ids+[folder.path,String(jointPass)]+trigger.arguments
                }
                let prefix=[PairedAnalogTrial.burstCommand]+ids+[folder.path]
                if burstDepth != .four {return prefix+trigger.arguments+[String(burstDepth.rawValue)+"r"]}
                return trigger == .standard("A") ? prefix:prefix+trigger.arguments
            }
            return [PairedAnalogTrial.command]+ids+[folder.path]+(trigger?.arguments ?? [])
        case .prepare: return ["prepare-disconnected"] + ids + [folder.path]
        case .trim(let name):
            return [TomicTrimReport.command(name),ids[name=="A" ? 0:1]]
        case .calibration(let name):
            return ["calibration-" + name.lowercased() + "-once", ids[name == "A" ? 0 : 1]]
        case .fullEdge(let name):
            guard let round=fullRound else { throw Self.changed }
            return [FullAnalogTrial.command(name,round:round)]+ids+[folder.path]+(trigger?.arguments ?? [])
        case .edgeRecord(let name):
            return [AnalogCapture.command(name),ids[name == "A" ? 0 : 1]] + (trigger?.arguments ?? [])
        case .analog(let test,let name):
            let first=[rangeMV,bandMHz].compactMap { $0.map(String.init) }
            let second=secondPreset.map { [String($0.rangeMV),String($0.bandMHz)] } ?? []
            return [test.command(name),ids[name == "A" ? 0 : 1]] + first + second
        case .shared, .independent:
            let mode: String, pass: Int
            if case .independent(let n) = action { mode = "finite"; pass = n }
            else { mode = "shared"; pass = 1 }
            return ["acquire-disconnected", mode, String(pass)] + ids + [folder.path]
        case .depth(let label):
            let manifest = folder.appendingPathComponent("v\(target.version)-session.json")
            return ["depth-read-disconnected", label] + ids + [manifest.path, folder.appendingPathComponent("depth").path]
        case .stream(let card, let seconds, let round, let previous):
            var args = ["stream-disconnected", card, String(seconds)] + ids
            args += [folder.path, String(round)]
            if let previous { args.append(previous) }
            if previous=="wait" {
                guard let sense else {throw Self.changed}
                return args+sense.arguments
            }
            if previous=="step" {
                guard let trigger,let token=RingStep.tokens[trigger.key] else {throw Self.changed}
                return args+[token]
            }
            return args+position.arguments
        }
    }

    static func cachedTable(_ name: String, in target: SD200Target) throws -> CalibrationReport {
        guard let index = ["A", "B"].firstIndex(of:name), index < target.tables else { throw changed }
        let raw = try cacheReply(["calibration-cache",name])
        let report = try JSONDecoder().decode(CalibrationReport.self, from:raw)
        let card = target.cards[index]
        guard report.verified, report.card == name, report.registryID == card.identity,
              report.published.allSatisfy({ card.probe[$0.key] == $0.value }) else { throw changed }
        return report
    }

    static func histories(in target:SD200Target) throws -> [CalibrationHistory] {
        guard (1...2).contains(target.tables),try InstrumentStatus.scan().cards == target.cards else { throw changed }
        var result=[CalibrationHistory]()
        for name in ["A","B"].prefix(target.tables) {
            let table=try cachedTable(name,in:target)
            let raw=try cacheReply([CalibrationHistory.cache,name])
            let entry=try JSONDecoder().decode(CalibrationHistory.self,from:raw)
            guard entry.matches(table) else { throw changed }
            result.append(entry)
        }
        guard try InstrumentStatus.scan().cards == target.cards else { throw changed }
        return result
    }

    // Require the exact table delta, including the driver's capability block.
    // Older drivers only published the calibration fields.
    static func calibrationMatches(before:[String:Int],report:[String:Int],after:[String:Int]) -> Bool {
        var expected=before.merging(report) { _,v in v }
        if expected==after {return true}
        guard before["ProbeVersion"]==309, CableSenseEvidence(after) != nil else {return false}
        for (key,value) in ProbeCapabilities.calibration {
            guard expected[key]==nil || expected[key]==value else {return false}
            expected[key]=value
        }
        for key in ["CableMapRevision","CableVoltageMask","CableSectionUniform"] {
            guard expected[key]==nil || expected[key]==after[key] else {return false}
            expected[key]=after[key]
        }
        return expected==after
    }

    static func profiles(in target: SD200Target) throws -> [TomicProfile] {
        guard target.tables > 0, try InstrumentStatus.scan().cards == target.cards else { throw changed }
        let profiles = try ["A","B"].prefix(target.tables).enumerated().map { index,name -> TomicProfile in
            let report = try cachedTable(name, in:target)
            guard let profile = TomicProfile(report, card:name, registryID:target.cards[index].identity)
            else { throw changed }
            return profile
        }
        guard try InstrumentStatus.scan().cards == target.cards else { throw changed }
        return profiles
    }

    static func bursts(in target:SD200Target,profiles:[TomicProfile]) throws -> [BurstReport] {
        guard let n=BurstReport.count(target.cards.map(\.probe)) else {throw changed}
        if n==0 {return []}
        guard profiles.count==2,try InstrumentStatus.scan().cards==target.cards else {throw changed}
        var result=[BurstReport]()
        for i in 0..<n {
            let card=target.cards[i],name=i==0 ? "A":"B"
            let raw=try cacheReply([BurstReport.cache,name])
            let report=try JSONDecoder().decode(BurstReport.self,from:raw)
            guard let p=profiles[i].qualified(TomicFrontPreset(snapshot:card.probe)),
                  report.card==name,report.registryID==card.identity,
                  report.verified(profile:p,row:card.probe) else {throw changed}
            result.append(report)
        }
        guard try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return result
    }

    static func manuals(in target:SD200Target,profiles:[TomicProfile]) throws -> [ManualReport] {
        guard let n=ManualReport.count(target.cards.map(\.probe)) else {throw changed}
        if n==0 {return []}
        guard profiles.count==2,try InstrumentStatus.scan().cards==target.cards else {throw changed}
        var result=[ManualReport]()
        for i in 0..<n {
            let card=target.cards[i],name=i==0 ? "A":"B"
            let raw=try cacheReply([ManualReport.cache,name])
            let report=try JSONDecoder().decode(ManualReport.self,from:raw)
            guard let p=profiles[i].qualified(TomicFrontPreset(snapshot:card.probe)),
                  report.card==name,report.registryID==card.identity,
                  report.verified(profile:p,row:card.probe) else {throw changed}
            result.append(report)
        }
        guard try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return result
    }

    static func inputs(in target:SD200Target,profiles:[TomicProfile]) throws -> [InputReport] {
        guard let n=InputReport.count(target.cards.map(\.probe)) else {throw changed}
        if n==0 {return []}
        guard profiles.count==2,try InstrumentStatus.scan().cards==target.cards else {throw changed}
        var result=[InputReport]()
        for i in 0..<n {
            let card=target.cards[i],name=i==0 ? "A":"B"
            let raw=try cacheReply([InputReport.cache,name])
            let report=try JSONDecoder().decode(InputReport.self,from:raw)
            guard let preset=TomicFrontPreset(snapshot:card.probe),let p=profiles[i].qualified(preset),
                  let key=card.probe["InputKey"],let choice=SenseChoice(key:key,preset:preset,version:p.version),
                  report.card==name,report.registryID==card.identity,
                  report.verified(profile:p,choice:choice,row:card.probe) else {throw changed}
            result.append(report)
        }
        guard try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return result
    }

    static func launch(in target:SD200Target) throws -> LaunchPair? {
        let rows=target.cards.map(\.probe)
        guard LaunchPair.validState(rows) else {throw changed}
        if !LaunchPair.hasData(rows) {return nil}
        let data=try cacheReply([LaunchPair.cache,"AB"])
        let pair=try JSONDecoder().decode(LaunchPair.self,from:data)
        guard pair.matchesLaunch(target),try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return pair
    }

    static func ticks(in target:SD200Target) throws -> [TickReport] {
        guard let n=TickReport.count(target.cards.map(\.probe)) else {throw changed}
        if n==0 {return []}
        guard target.tables==2,try InstrumentStatus.scan().cards==target.cards else {throw changed}
        var result=[TickReport]()
        for i in 0..<n {
            let card=target.cards[i],name=i==0 ? "A":"B"
            let raw=try cacheReply([TickReport.cache,name])
            let report=try JSONDecoder().decode(TickReport.self,from:raw)
            guard report.card==name,report.registryID==card.identity,report.verified(),
                  card.probe.filter({$0.key.hasPrefix("Tick")})==report.published else {throw changed}
            result.append(report)
        }
        guard try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return result
    }

    static func gate(in target:SD200Target,profiles:[TomicProfile]) throws -> JointGate? {
        let rows=target.cards.map(\.probe)
        guard JointGate.validState(rows) else {throw changed}
        if !JointGate.hasData(rows) {return nil}
        guard profiles.count==2,try InstrumentStatus.scan().cards==target.cards else {throw changed}
        let active=try profiles.enumerated().map { index,p -> TomicProfile in
            let card=target.cards[index]
            guard p.registryID==card.identity,
                  let q=p.qualified(TomicFrontPreset(snapshot:card.probe)) else {throw changed}
            return q
        }
        let wire=try cacheReply([JointGate.cache,"AB"])
        let pair=try JSONDecoder().decode(JointGate.self,from:wire)
        guard pair.verified(active,rows:rows),try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return pair
    }

    static func starts(in target:SD200Target,profiles:[TomicProfile]) throws -> [ComparatorStart] {
        guard let n=ComparatorStart.count(target.cards.map(\.probe)) else {throw changed}
        if n==0 {return []}
        guard profiles.count==2,try InstrumentStatus.scan().cards==target.cards else {throw changed}
        var result=[ComparatorStart]()
        for i in 0..<n {
            let card=target.cards[i],name=i==0 ? "A":"B"
            let raw=try cacheReply([ComparatorStart.cache,name])
            let report=try JSONDecoder().decode(ComparatorStart.self,from:raw)
            guard let p=profiles[i].qualified(TomicFrontPreset(snapshot:card.probe)),
                  report.card==name,report.registryID==card.identity,
                  report.verified(p,probe:card.probe) else {throw changed}
            result.append(report)
        }
        guard try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return result
    }

    static func senses(in target:SD200Target,profiles:[TomicProfile]) throws -> [SenseReport] {
        guard let n=SenseReport.count(target.cards.map(\.probe)) else {throw changed}
        if n==0 {return []}
        guard profiles.count==2,try InstrumentStatus.scan().cards==target.cards else {throw changed}
        var result=[SenseReport]()
        for i in 0..<n {
            let card=target.cards[i],name=i==0 ? "A":"B"
            let raw=try cacheReply([SenseReport.cache,name])
            let report=try JSONDecoder().decode(SenseReport.self,from:raw)
            guard let p=profiles[i].qualified(TomicFrontPreset(snapshot:card.probe)),
                  let key=card.probe["SenseKey"],let choice=SenseChoice(key:key,rangeMV:p.testRangeMV),
                  report.card==name,report.registryID==card.identity,
                  report.verified(p,choice:choice,probe:card.probe) else {throw changed}
            result.append(report)
        }
        guard try InstrumentStatus.scan().cards==target.cards else {throw changed}
        return result
    }

    static func trims(in target:SD200Target, profiles:[TomicProfile]) throws -> [TomicTrimReport] {
        guard target.adjusted>0 else { return [] }
        guard profiles.count==2, try InstrumentStatus.scan().cards==target.cards else { throw changed }
        var results=[TomicTrimReport]()
        for (i,name) in ["A","B"].prefix(target.adjusted).enumerated() {
            let raw=try cacheReply([TomicTrimReport.cache,name])
            let report=try JSONDecoder().decode(TomicTrimReport.self,from:raw)
            guard report.card==name, report.registryID==target.cards[i].identity,
                  report.verified(against:profiles[i]),
                  report.published.allSatisfy({ target.cards[i].probe[$0.key]==$0.value }) else { throw changed }
            results.append(report)
        }
        guard try InstrumentStatus.scan().cards==target.cards else { throw changed }
        return results
    }

    static func reports(in target: SD200Target, profiles: [TomicProfile]) throws -> [AnalogReport] {
        guard profiles.count == target.tables, try InstrumentStatus.scan().cards == target.cards else { throw changed }
        var result: [AnalogReport] = []
        for test in AnalogTest.allCases {
            for index in 0..<(test == .front ? target.frontTests : target.edgeTests) {
                let card = target.cards[index]
                let name = index == 0 ? "A" : "B"
                let data = try cacheReply([test.cacheCommand,name])
                let report = try JSONDecoder().decode(AnalogReport.self,from:data)
                guard report.test == test, report.card == name, report.registryID == card.identity,
                      report.verified(against:profiles[index]), report.preset==TomicFrontPreset(snapshot:card.probe),
                      report.published.allSatisfy({ card.probe[$0.key] == $0.value }) else { throw changed }
                result.append(report)
            }
        }
        guard try InstrumentStatus.scan().cards == target.cards else { throw changed }
        return result
    }

    // Some writers own their directory. Centered captures expect a fresh,
    // empty directory before they reserve a card or request a DMA page.
    func createOutputDirectoryIfNeeded(_ folder:URL) throws {
        switch action {
        case .calibration, .trim, .tick, .launch, .gate, .startEdge, .sense, .input, .manual, .burst, .returnStep, .analog, .edgeRecord, .fullEdge("A"), .joint, .jointInput, .duo:
            try FileManager.default.createDirectory(at:folder, withIntermediateDirectories:false,
                                                    attributes:[.posixPermissions:0o700])
        default: break
        }
    }

    private static func streamReadback(_ values:[Int:RingFront],in checked:SD200Target,
                                       folder:URL,positions:DuoPositions,memory:StreamMemory?=nil) throws -> [TomicTrimReport] {
        #if PXIE_NATIVE_DESK
        let plans=try SD200Native.captureFronts(checked,stream:true)
        let profiles=try plans.map { try $0.qualified() }
        let readbacks=plans.map(\.trim)
        let fronts=plans.map(\.front)
        #else
        let profiles=try Self.profiles(in:checked)
        let readbacks=try Self.trims(in:checked,profiles:profiles)
        let fronts=try Self.reports(in:checked,profiles:profiles)
        #endif
        guard readbacks.count==2,fronts.count==2,profiles.count==2 else {throw Self.changed}
        for (i,receipt) in values {
            guard checked.cards.indices.contains(i) else {throw Self.changed}
            let position=positions[i]
            if let gate=receipt.stimulus(checked.version) {
                guard let profile=profiles[i].qualified(fronts[i].preset),gate.matches(profile) else {throw Self.changed}
            }
            guard profiles[i].sha256==receipt.tableSHA256,receipt.loadMask==position.loadMask,
                  receipt.steps(version:checked.version)==[position.first,position.second],receipt.acMask==position.acMask,
                  fronts[i].preset==TomicFrontPreset(snapshot:checked.cards[i].probe) else {throw Self.changed}
            #if PXIE_NATIVE_DESK
            let key=(i==0 ? "A":"B")+"-front.json"
            let saved=try memory?.data(key) ?? boundedFile(folder.appendingPathComponent(key),maxMiB:1)
            guard try JSONDecoder().decode(StreamFrontPlan.self,from:saved)==plans[i],
                  try plans[i].receipt(checked.cards[i].probe,position:position)==receipt else {throw Self.changed}
            #endif
        }
        return readbacks
    }

    #if PXIE_NATIVE_DESK
    /// Only a new stop on the original pair is eligible. The read is an
    /// IORegistry snapshot and never reopens the user client.
    private func withDriverStop(_ original:Error,in folder:URL,before:InstrumentStatus) -> Error {
        let kind:SD200StopReport.Kind, cards:[String]
        switch action {
        case .input(let name): kind = .buffer; cards=[name]
        case .startEdge(let name): kind = .analogStart; cards=[name]
        case .burst(let name): kind = .comparator; cards=[name]
        case .stream(let name,_,_,_): kind = .stream; cards=[name]
        case .duo: kind = .stream; cards=["A","B"]
        default: return original
        }
        guard let current=try? InstrumentStatus.scan(run:SD200Native.read) else {return original}
        var lines=[original.scopeDescription]
        for name in cards {
            guard let report=SD200StopReport.fresh(kind,card:name,before:before,after:current) else {continue}
            lines.append(report.headline)
            lines.append(contentsOf:report.details)
            if folder.isFileURL,let saved=try? report.save(in:folder) {
                lines.append(L("First stop report saved in {0}",saved.path))
            }
        }
        return lines.count>1 ? ScopeError(lines.joined(separator:"\n")):original
    }

    #endif

    func finitePreview() -> FullReadMonitor? {
        let name:String, depth:InputDepth
        switch action {
        case .fullEdge(let card): name=card; depth = .two
        case .input(let card): name=card; depth=inputDepth
        case .manual(let card),.returnStep(let card): name=card; depth=localDepth
        case .burst(let card): name=card; depth=burstDepth
        default: return nil
        }
        guard name=="A" || name=="B",target.cards.count==2 else {return nil}
        let card=target.cards[name=="A" ? 0:1]
        var layout=FullReadLayout.regular
        if case .manual=action,let preset=TomicFrontPreset(snapshot:card.probe),
           let key=position.localKey(preset:preset.field,version:target.version),
           ManualReport.largeBuffer(version:target.version,key:key,depth:depth) {
            layout=FullReadLayout(api:UInt64(0x51600000+target.version-5),depth:depth,key:UInt64(key))
        }
        return FullReadMonitor(card:name,entry:card.registryID,depth:depth,layout:layout)
    }

    func streamPreview(forward:Bool=false) -> SD200StreamMonitor? {
        SD200StreamMonitor(action,duoSeconds:duoSeconds,conditionedDuo:conditionedDuo && duoStep==nil,forward:forward)
    }

    func run(previous: URL?, stop: SD200Stop, monitor:SD200StreamMonitor?=nil,
             finite:FullReadMonitor?=nil,memory:StreamMemory?=nil,previousPair:StreamMemory?=nil) throws -> SD200Result {
        #if PXIE_PAD_MINI
        throw Self.changed
        #else
        try Self.checkedHost()
        if pfi1 {
            #if PXIE_NATIVE_DESK
            guard memory != nil,case .stream(_,1,_,"front")=action,position == .zero,
                  trigger==nil,sense==nil,target.version>=291,target.cards.count==2,
                  PFI1Burst.ready(target.cards.map(\.probe)) != nil
            else {throw Self.changed}
            #else
            throw Self.changed
            #endif
        }
        let folder: URL
        if let memory {
            guard !memory.ready else {throw Self.changed}
            switch action {
            case .stream("B",_,_,_):
                guard previous==memory.folder,!memory.empty,previousPair==nil else {throw Self.changed}
            case .stream("A",_,_,_):
                guard memory.empty,previousPair==nil else {throw Self.changed}
            case .duo:
                guard memory.empty,previousPair==nil || duoRound>1 else {throw Self.changed}
            default: throw Self.changed
            }
            folder=memory.folder
        } else {
            guard previousPair==nil else {throw Self.changed}
            let root = try Self.root()
            switch action {
            case .depth, .fullEdge("B"), .stream("B", _, _, _):
                guard let previous, previous.isFileURL,
                      previous.resolvingSymlinksInPath().standardizedFileURL.path == previous.path,
                      previous.deletingLastPathComponent().standardizedFileURL.path == root.path,
                      UUID(uuidString:previous.lastPathComponent) != nil else {
                    throw ScopeError(L("Open the previous ScopeDesk SD200 session from this binding first."))
                }
                folder = previous
            default:
                folder = root.appendingPathComponent(UUID().uuidString, isDirectory:true)
            }
        }
        let before = try InstrumentStatus.scan()
        let args = try arguments(before:before, folder:folder)
        guard !stop.requested else { throw Self.changed }
        if memory==nil {try createOutputDirectoryIfNeeded(folder)}
        #if PXIE_NATIVE_DESK
        let raw:Data
        do { raw = try nativeReply(folder:folder,stop:stop,monitor:monitor,finite:finite,memory:memory,previousPair:previousPair) }
        catch { throw withDriverStop(error,in:folder,before:before) }
        #else
        let raw:Data
        if let memory {
            raw=try SD200MemoryTransfer().run(args,plan:self,memory:memory,prior:previousPair,stop:stop,monitor:monitor)
        } else {
            let process = Process()
            process.executableURL = ScopeHost.executable
            process.arguments = args
            if action == .duo {
                raw = try ScopeHost.collect(process,timeout:Double(duoSeconds)+130,interrupt:{
                    stop.requested && FileManager.default.fileExists(atPath:folder.appendingPathComponent("B.incomplete").path)
                })
            } else if case .stream(let name, let seconds, _, _) = action {
                let working = folder.appendingPathComponent(name + ".incomplete")
                guard !FileManager.default.fileExists(atPath:working.path) else { throw Self.changed }
                raw = try ScopeHost.collect(process, timeout:Double(seconds) + 130, interrupt: {
                    stop.requested && FileManager.default.fileExists(atPath:working.path)
                })
            } else {
                raw = try ScopeHost.collect(process, timeout:120)
            }
        }
        #endif
        let after = try InstrumentStatus.scan()
        let checked = try SD200Target(after)
        guard !checked.cold, checked.cards.map(\.attachment) == target.cards.map(\.attachment)
        else { throw Self.changed }
        let output: SD200Recording?
        var duoNoStart:DuoNoStart?
        var noStart:RingReport?
        var quietLevels:StreamStartLevels?
        var diagnostic: AnalogReport?
        var readbacks=[TomicTrimReport]()
        var tickChecks=[TickReport]()
        var startCheck:LaunchPair?
        var gateCheck:JointGate?
        var comparatorChecks=[ComparatorStart]()
        var centerChecks=[SenseReport]()
        var manuals=[ManualReport]()
        var bursts=[BurstReport]()
        var inputs=[InputReport]()
        switch action {
        case .burst(let name):
            let index=name=="A" ? 0:1
            let result=try JSONDecoder().decode(BurstResult.self,from:raw)
            let record=result.report
            let profiles=try Self.profiles(in:checked)
            bursts=try Self.bursts(in:checked,profiles:profiles)
            guard bursts.count==index+1,bursts[index]==record,record.fields["InputTarget"]==burstDepth.rawValue,
                  record.fields["InputKey"]==(trigger ?? .standard(name)).key,
                  checked.cards[1-index]==target.cards[1-index],
                  checked.cards[index].probe.filter({!$0.key.hasPrefix("Input")})==target.cards[index].probe
            else {throw Self.changed}
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            let table=try Self.cachedTable(name,in:checked)
            let opened=try SD200Recording.open(folder.appendingPathComponent(name+".pxburst"))
            guard case .burst(let f,0)=opened,f.report==result.recording,f.records.count==burstDepth.rawValue,f.source.trigger==(trigger ?? .standard(name)),
                  readbacks.count==2,fronts.count==2,table.sha256==record.tableSHA256,
                  f.source.table==table,f.source.front==fronts[index],f.source.trim==readbacks[index],
                  f.source.receipt.prefix(16).elementsEqual(record.words) else {throw Self.changed}
            output=opened
            let encoder=JSONEncoder()
            func saveBurst<T:Encodable>(_ value:T,_ part:String) throws {
                let file=folder.appendingPathComponent(name+"-"+part+".json")
                try encoder.encode(value).write(to:file,options:.withoutOverwriting)
            }
            try saveBurst(table,"calibration")
            try saveBurst(readbacks[index],"adc-trim")
            try saveBurst(fronts[index],"front")
            try saveBurst(record,"burst")
        case .manual(let name),.returnStep(let name):
            let changedOffset=action == .returnStep(name)
            let index=name=="A" ? 0:1
            let result=try JSONDecoder().decode(ManualResult.self,from:raw)
            let record=result.report
            #if PXIE_NATIVE_DESK
            let plans=try SD200Native.captureFronts(checked,stream:false)
            let profiles=try plans.map { try $0.qualified() }
            #else
            let profiles=try Self.profiles(in:checked)
            #endif
            manuals=try Self.manuals(in:checked,profiles:profiles)
            let keep:(String)->Bool={ !$0.hasPrefix("Input") && !$0.hasPrefix("Manual") }
            guard manuals.count==(localRound==1 ? index+1:2),manuals[index]==record,record.round==localRound,record.depth==localDepth,
                  checked.cards[1-index]==target.cards[1-index],
                  checked.cards[index].probe.filter({keep($0.key)})==target.cards[index].probe.filter({keep($0.key)})
            else {throw Self.changed}
            #if PXIE_NATIVE_DESK
            readbacks=plans.map(\.trim)
            let fronts=plans.map(\.front)
            let table=plans[index].table
            #else
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            let table=try Self.cachedTable(name,in:checked)
            #endif
            let ext=changedOffset ? ".pxreturn":".pxmanual"
            let opened=try SD200Recording.open(folder.appendingPathComponent(name+ext))
            let source:ManualSource
            switch opened {
            case .returnStep(let f,0) where changedOffset && f.report==result.recording &&
                f.returnResponse?.change==record.change: source=f.source.local
            case .manual(let f,0) where !changedOffset && f.report==result.recording: source=f.source
            default: throw Self.changed
            }
            guard readbacks.count==2,fronts.count==2,table.sha256==record.tableSHA256,
                  changedOffset==(record.change != nil),changedOffset || record.position==position,
                  source.table==table,source.front==fronts[index],source.trim==readbacks[index],
                  source.receipt.prefix(16).elementsEqual(record.words)
            else {throw Self.changed}
            output=opened
            let encoder=JSONEncoder()
            func save<T:Encodable>(_ value:T,_ part:String) throws {
                let file=folder.appendingPathComponent(name+"-"+part+".json")
                try encoder.encode(value).write(to:file,options:.withoutOverwriting)
            }
            try save(table,"calibration")
            try save(readbacks[index],"adc-trim")
            try save(fronts[index],"front")
            try save(record,changedOffset ? "return":"manual")
        case .input(let name):
            let index=name=="A" ? 0:1
            let result=try JSONDecoder().decode(InputResult.self,from:raw)
            let record=result.report
            let profiles=try Self.profiles(in:checked)
            inputs=try Self.inputs(in:checked,profiles:profiles)
            let identity=target.cards[index].probe.filter { !$0.key.hasPrefix("Input") }
            guard inputs.count==index+1,inputs.last==record,record.depth==inputDepth,record.origin==inputOrigin,
                  record.arm==inputArm,record.holdoff==inputHoldoff,record.series==inputSeries,record.deadline==inputDeadline,
                  checked.cards[1-index]==target.cards[1-index],
                  checked.cards[index].probe.filter({ !$0.key.hasPrefix("Input") })==identity,
                  let sense,record.key==sense.key,record.rangeMV==sense.rangeMV else {throw Self.changed}
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            let table=try Self.cachedTable(name,in:checked)
            guard readbacks.count==2,fronts.count==2,table.sha256==record.tableSHA256 else {throw Self.changed}
            let url=folder.appendingPathComponent(name+".pxinput")
            if record.expired {
                guard result.recording==nil,!FileManager.default.fileExists(atPath:url.path) else {throw Self.changed}
                output=nil
            } else {
                let opened=try SD200Recording.open(url)
                guard case .input(let f,0)=opened,f.report==result.recording,
                      f.source.table==table,f.source.front==fronts[index],f.source.trim==readbacks[index],
                      f.source.choice==sense,f.source.receipt.prefix(16).elementsEqual(record.words)
                else {throw Self.changed}
                output=opened
            }
            let encoder=JSONEncoder()
            func save<T:Encodable>(_ value:T,_ part:String) throws {
                let file=folder.appendingPathComponent(name+"-"+part+".json")
                try encoder.encode(value).write(to:file,options:.withoutOverwriting)
            }
            try save(table,"calibration")
            try save(readbacks[index],"adc-trim")
            try save(fronts[index],"front")
            try save(record,"input")
        case .gate:
            let record=try JSONDecoder().decode(JointGate.self,from:raw)
            let profiles=try Self.profiles(in:checked)
            guard let trigger,trigger.key==record.key,let cached=try Self.gate(in:checked,profiles:profiles),
                  cached==record else {throw Self.changed}
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            guard readbacks.count==2,fronts.count==2 else {throw Self.changed}
            let encoder=JSONEncoder()
            for (i,r) in record.cards.enumerated() {
                let table=try Self.cachedTable(r.card,in:checked)
                guard table.sha256==r.tableSHA256,table.registryID==r.registryID,
                      checked.cards[i].probe.filter({!$0.key.hasPrefix("Gate")})==target.cards[i].probe
                else {throw Self.changed}
                func save<T:Encodable>(_ value:T,_ part:String) throws {
                    let file=folder.appendingPathComponent(r.card+"-"+part+".json")
                    try encoder.encode(value).write(to:file,options:.withoutOverwriting)
                }
                try save(table,"calibration")
                try save(readbacks[i],"adc-trim")
                try save(fronts[i],"front")
            }
            try encoder.encode(record).write(to:folder.appendingPathComponent("AB-gate.json"),options:.withoutOverwriting)
            gateCheck=record
            output=nil
        case .launch:
            let record=try JSONDecoder().decode(LaunchPair.self,from:raw)
            guard let cached=try Self.launch(in:checked),record==cached else {throw Self.changed}
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys]
            for i in cached.cards.indices {
                let card=cached.cards[i]
                guard checked.cards[i].probe.filter({!$0.key.hasPrefix("Launch")})==target.cards[i].probe
                else {throw Self.changed}
                let table=try Self.cachedTable(card.card,in:checked)
                guard table.registryID==card.registryID else {throw Self.changed}
                try encoder.encode(table).write(to:folder.appendingPathComponent(card.card+"-calibration.json"),
                                                options:.withoutOverwriting)
            }
            try encoder.encode(record).write(to:folder.appendingPathComponent("AB-start.json"),options:.withoutOverwriting)
            output=nil
            startCheck=record
        case .tick(let name,let receiver):
            let index=name=="A" ? 0:1
            let record=try JSONDecoder().decode(TickReport.self,from:raw)
            tickChecks=try Self.ticks(in:checked)
            guard tickChecks.count==index+1,tickChecks.last==record,record.receiver==receiver,
                  checked.cards[1-index]==target.cards[1-index],
                  checked.cards[index].probe.filter({!$0.key.hasPrefix("Tick")})==target.cards[index].probe
            else {throw Self.changed}
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys]
            for r in tickChecks {
                let table=try Self.cachedTable(r.card,in:checked)
                guard table.registryID==r.registryID else {throw Self.changed}
                try encoder.encode(table).write(to:folder.appendingPathComponent(r.card+"-calibration.json"),
                                                options:.withoutOverwriting)
                try encoder.encode(r).write(to:folder.appendingPathComponent(r.card+"-tick.json"),
                                            options:.withoutOverwriting)
            }
            output=nil
        case .startEdge(let name):
            let index=name=="A" ? 0:1
            let record=try JSONDecoder().decode(ComparatorStart.self,from:raw)
            let profiles=try Self.profiles(in:checked)
            comparatorChecks=try Self.starts(in:checked,profiles:profiles)
            guard comparatorChecks.count==index+1,comparatorChecks.last==record,
                  checked.cards[1-index]==target.cards[1-index],
                  checked.cards[index].probe.filter({ !$0.key.hasPrefix("Comparator") })==target.cards[index].probe,
                  let trigger,record.key==trigger.key else {throw Self.changed}
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            guard readbacks.count==2,fronts.count==2 else {throw Self.changed}
            let encoder=JSONEncoder()
            for (i,r) in comparatorChecks.enumerated() {
                let table=try Self.cachedTable(r.card,in:checked)
                guard table.sha256==r.tableSHA256 else {throw Self.changed}
                func save<T:Encodable>(_ value:T,_ part:String) throws {
                    let file=folder.appendingPathComponent(r.card+"-"+part+".json")
                    try encoder.encode(value).write(to:file,options:.withoutOverwriting)
                }
                try save(table,"calibration")
                try save(readbacks[i],"adc-trim")
                try save(fronts[i],"front")
                try save(r,"comparator-start")
            }
            output=nil
        case .sense(let name):
            let index=name=="A" ? 0:1
            let record=try JSONDecoder().decode(SenseReport.self,from:raw)
            let profiles=try Self.profiles(in:checked)
            centerChecks=try Self.senses(in:checked,profiles:profiles)
            guard centerChecks.count==index+1,centerChecks.last==record,
                  checked.cards[1-index]==target.cards[1-index],
                  checked.cards[index].probe.filter({ !$0.key.hasPrefix("Sense") })==target.cards[index].probe,
                  let sense,record.key==sense.key,record.rangeMV==sense.rangeMV else {throw Self.changed}
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            guard readbacks.count==2,fronts.count==2 else {throw Self.changed}
            let encoder=JSONEncoder()
            for (i,r) in centerChecks.enumerated() {
                let table=try Self.cachedTable(r.card,in:checked)
                guard table.sha256==r.tableSHA256 else {throw Self.changed}
                func save<T:Encodable>(_ value:T,_ part:String) throws {
                    let file=folder.appendingPathComponent(r.card+"-"+part+".json")
                    try encoder.encode(value).write(to:file,options:.withoutOverwriting)
                }
                try save(table,"calibration")
                try save(readbacks[i],"adc-trim")
                try save(fronts[i],"front")
                try save(r,"sense")
            }
            output=nil
        case .duo:
            let rows=checked.cards.map(\.probe)
            if rows.contains(where:{$0["RingNoStart"] != nil}) {
                guard let key=duoKey,duoStart,conditionedDuo,DuoRecording.completedWait(rows,key:key,seconds:duoSeconds) else {throw Self.changed}
                let proof=try memory.map{try DuoNoStart.fromMemory($0,key:key)} ?? DuoNoStart.published(folder,key:key)
                guard try JSONDecoder().decode(DuoNoStart.self,from:raw)==proof,
                      proof.cards.map(\.registryID)==checked.cards.map(\.identity),
                      proof.cards.allSatisfy({$0.origin=="directDMA" && $0.probeVersion==checked.version && $0.seconds==duoSeconds}),
                      rows.indices.allSatisfy({proof.cards[$0].checkRegistry(rows[$0])}) else {throw Self.changed}
                let fronts=proof.cards.compactMap(\.front)
                guard fronts.count==2 else {throw Self.changed}
                readbacks=try Self.streamReadback(Dictionary(uniqueKeysWithValues:zip(fronts.indices,fronts)),
                                                  in:checked,folder:folder,positions:duoPaths,memory:memory)
                let levels=try StreamStartLevels.load(proof.cards[0],folder:folder,evidence:memory.map{try StreamLevels.Evidence(proof.cards[0],folder:folder,bytes:$0.data("A-front.json"))})
                guard levels.matches(proof.cards[0]) else {throw Self.changed}
                quietLevels=levels
                duoNoStart=proof
                output=nil
                break
            }
            let m=try JSONDecoder().decode(DuoRecording.Index.self,from:raw)
            let item=try memory.map{try SD200Recording.pairedRecording(DuoRecording.fromMemory($0),direct:true)}
                ?? SD200Recording.open(folder.appendingPathComponent(DuoRecording.filename))
            guard case .duo(let pair,0,_,_,_)=item,pair.index==m,m.duration==duoSeconds,m.round==duoRound,m.origin=="directDMA",m.timing.triggerShared==duoStart,
                  m.timing.start?.comparatorKey==duoKey,
                  m.registryIDs==checked.cards.map(\.identity),m.probeVersion==checked.version,
                  pair.a.report.checkRegistry(checked.cards[0].probe),
                  pair.b.report.checkRegistry(checked.cards[1].probe),
                  (m.fronts != nil)==conditionedDuo,
                  DuoRecording.committed(checked.cards.map(\.probe)) else {throw Self.changed}
            if duoStep != nil {
                guard let threshold=item.streamStart,threshold.matches(pair.a.report),!item.hasScale,
                      pair.a.report.sharedStart?.stepped==true,pair.b.report.sharedStart?.stepped==true
                else {throw Self.changed}
            }
            if let receipts=m.fronts {
                readbacks=try Self.streamReadback(Dictionary(uniqueKeysWithValues:zip(receipts.indices,receipts)),in:checked,folder:folder,positions:duoPaths,memory:memory)
            }
            output=item
        case .jointInput:
            let result=try JSONDecoder().decode(PairedAnalogTrial.InputResult.self,from:raw)
            let record=result.report,rows=checked.cards.map(\.probe)
            guard let sense,record.key==sense.key,record.card=="A",record.rangeMV==sense.rangeMV,
                  record.origin==inputOrigin,record.holdoff==inputHoldoff,record.depth==inputDepth,record.deadline==inputDeadline,
                  PairedAnalogTrial.finishedInput(rows,expected:sense,records:record.records,listener:position,origin:inputOrigin,holdoff:inputHoldoff,depth:inputDepth,deadline:inputDeadline) else {throw Self.changed}
            let pair:PairedAnalogSource
            let fileURL=folder.appendingPathComponent(PairedAnalogTrial.filename)
            let expiryURL=folder.appendingPathComponent(PairedAnalogTrial.expiration)
            if record.expired {
                guard result.summaries.isEmpty,!FileManager.default.fileExists(atPath:fileURL.path) else {throw Self.changed}
                pair=try PairedAnalogTrial.expiry(expiryURL)
                output=nil
            } else {
                let item=try SD200Recording.open(fileURL)
                guard case .joint(let file,0)=item,file.pairedLevels != nil,
                      !FileManager.default.fileExists(atPath:expiryURL.path),
                      result.summaries==file.header.summaries,result.summaries.count==2 else {throw Self.changed}
                pair=file.header.source
                output=item
            }
            guard pair.source=="directDMA",pair.fixedInput,pair.inputDepth==inputDepth,pair.listenerPosition==position,
                  try pair.check(allowExpiry:true).input==record else {throw Self.changed}
            let profiles=try Self.profiles(in:checked)
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            guard readbacks.count==2,fronts.count==2 else {throw Self.changed}
            for (i,c) in [pair.a,pair.b].enumerated() {
                let card=checked.cards[i]
                let polls=Int(i==0 ? (c.words[40]>>32)&0xffff:c.words[39]&0xffffffff)
                let expected=try jointInputState(i,count:record.records,polls:polls,
                    transfers:record.expired ? 0:result.summaries[i].physicalReads)
                guard card.probe==expected,c.table.registryID==card.identity,
                      c.table == (try Self.cachedTable(c.table.card,in:checked)),
                      c.front==fronts[i],c.trim==readbacks[i] else {throw Self.changed}
                #if PXIE_NATIVE_DESK
                let binding=try Chassis.driverBinding(card.registryID)
                guard pair.bindings?[i]=="0x"+String(binding,radix:16) else {throw Self.changed}
                #endif
            }
            guard try InstrumentStatus.scan().cards==checked.cards else {throw Self.changed}
            inputs=[record]
        case .joint:
            let reports=try JSONDecoder().decode([FullAnalogAudit.Summary].self,from:raw)
            let item=try SD200Recording.open(folder.appendingPathComponent(PairedAnalogTrial.filename))
            let selected=trigger ?? .standard("A")
            guard case .joint(let file,0)=item, file.header.source.source=="directDMA",
                  file.header.source.sharedBurst==jointBurst,
                  jointBurst ? (selected == file.checks.burstTrigger && file.header.source.stepLayout?.depth==burstDepth &&
                      file.checks.spacings.count==burstDepth.rawValue*(burstDepth.rawValue-1)/2):file.checks.source?.trigger==selected,
                  PairedAnalogTrial.committed(checked.cards.map(\.probe),expected:selected,burst:jointBurst,stepDepth:burstDepth),
                  reports==file.header.summaries, reports.count==2 else { throw Self.changed }
            let profiles=try Self.profiles(in:checked)
            readbacks=try Self.trims(in:checked,profiles:profiles)
            let fronts=try Self.reports(in:checked,profiles:profiles)
            guard readbacks.count==2,fronts.count==2 else { throw Self.changed }
            let series=try JointSeriesPass.metadata(file.header.source,file.checks)
            try JointSeriesPass.check(series,pass:jointPass,prior:target.cards.map(\.probe))
            for (i,source) in [file.header.source.a,file.header.source.b].enumerated() {
                let card=checked.cards[i]
                var expected=target.cards[i].probe
                guard let preset=TomicFrontPreset(snapshot:expected) else {throw Self.changed}
                expected.merge(PairedAnalogTrial.fields(i,phase:4,pages:PXIeFullBatches*(jointBurst ? burstDepth.rawValue/2:1),
                                                     transfers:reports[i].physicalReads,preset:preset.field,
                                                     trigger:selected,burst:jointBurst,stepDepth:burstDepth)) { _,v in v }
                if !series.isEmpty {expected.merge(series[i].fields(archived:true)) {_,v in v}}
                #if PXIE_NATIVE_DESK
                let binding=try Chassis.driverBinding(card.registryID)
                guard file.header.source.bindings?[i]=="0x"+String(binding,radix:16) else {throw Self.changed}
                #endif
                guard card.probe==expected,source.table.registryID==card.identity,
                      source.table == (try Self.cachedTable(source.table.card,in:checked)),
                      source.front==fronts[i],source.trim==readbacks[i] else { throw Self.changed }
            }
            guard try InstrumentStatus.scan().cards==checked.cards else { throw Self.changed }
            output=item
            diagnostic=file.checks.source?.edge
        case .fullEdge(let name):
            let index=name=="A" ? 0:1
            let result=try JSONDecoder().decode(FullAnalogAudit.Summary.self,from:raw)
            let item=try SD200Recording.open(folder.appendingPathComponent(name+".pxfast"))
            let cache=try Self.cachedTable(name,in:checked)
            var expected=target.cards[index].probe
            let selected=trigger ?? .standard(name)
            guard case .fast(let file,0)=item, let round=fullRound,
                  let last=file.records.last?.reference,let cycle=file.source.round,
                  cycle.number==round,cycle.previousReference==(FullAnalogTrial.last(expected) ?? 0)
            else { throw Self.changed }
            expected.merge(FullAnalogTrial.fields(index,transfers:result.physicalReads,choice:selected,
                                                  round:round,last:last)) { _,v in v }
            guard file.report==result,file.source.source=="directDMA",
                  file.source.trigger==selected,result.triggerChoice==selected.key,
                  file.source.card==name,file.source.table.registryID==target.cards[index].identity,
                  (file.source.trim != nil)==(checked.adjusted==2),
                  (file.source.trim?.published ?? [:]).allSatisfy({ checked.cards[index].probe[$0.key]==$0.value }),
                  cache==file.source.table,checked.cards[1-index]==target.cards[1-index],
                  expected==checked.cards[index].probe,try InstrumentStatus.scan().cards==checked.cards
            else { throw Self.changed }
            output=item
            diagnostic=file.source.edge
        case .edgeRecord(let name):
            let index=name == "A" ? 0 : 1
            let cached=try Self.cachedTable(name,in:checked)
            let capture=try SD200EdgeCache.validate(raw,card:name,target:checked,table:cached)
            guard capture.trigger==(trigger ?? .standard(name)) else {throw Self.changed}
            var expected=target.cards[index].probe
            expected.merge(capture.edge.published) { _,value in value }
            expected.merge(AnalogCapture.fields) { _,value in value }
            guard checked.cards[1-index]==target.cards[1-index], expected==checked.cards[index].probe,
                  try InstrumentStatus.scan().cards==checked.cards else { throw Self.changed }
            let url=folder.appendingPathComponent(name+".pxedge")
            try raw.write(to:url,options:.withoutOverwriting)
            output=try SD200Recording.open(url)
            diagnostic=capture.edge
        case .trim(let name):
            let index=name=="A" ? 0:1
            let current=try JSONDecoder().decode(TomicTrimReport.self,from:raw)
            let profiles=try Self.profiles(in:checked)
            readbacks=try Self.trims(in:checked,profiles:profiles)
            guard readbacks.count==index+1, readbacks[index]==current,
                  checked.cards[1-index]==target.cards[1-index],
                  target.cards[index].probe.merging(current.published,uniquingKeysWith:{ _,v in v })==checked.cards[index].probe
            else { throw Self.changed }
            for (i,report) in readbacks.enumerated() {
                let table=try Self.cachedTable(report.card,in:checked)
                guard table.sha256==profiles[i].sha256 else { throw Self.changed }
                try JSONEncoder().encode(report).write(to:folder.appendingPathComponent(report.card+"-adc-trim.json"),options:.withoutOverwriting)
                try JSONEncoder().encode(table).write(to:folder.appendingPathComponent(report.card+"-calibration.json"),options:.withoutOverwriting)
            }
            output=nil
        case .analog(let test,let name):
            let index = name == "A" ? 0 : 1
            let report = try JSONDecoder().decode(AnalogReport.self,from:raw)
            let table = try Self.cachedTable(name, in:checked)
            guard let p = TomicProfile(table,card:name,registryID:checked.cards[index].identity),
                  report.test == test, report.verified(against:p),
                  report.preset==TomicFrontPreset(snapshot:checked.cards[index].probe),
                  test != .front || report.preset==requestedSweep,
                  checked.cards[1-index] == target.cards[1-index],
                  target.cards[index].probe.merging(report.published,uniquingKeysWith:{ _,v in v }) == checked.cards[index].probe,
                  try InstrumentStatus.scan().cards == checked.cards else { throw Self.changed }
            try raw.write(to:folder.appendingPathComponent(name + "-" + test.rawValue + ".json"),options:.withoutOverwriting)
            try JSONEncoder().encode(table).write(to:folder.appendingPathComponent(name + "-calibration.json"),options:.withoutOverwriting)
            diagnostic = report
            output = nil
        case .calibration(let name):
            let index = name == "A" ? 0 : 1
            let report = try JSONDecoder().decode(CalibrationReport.self, from:raw)
            guard report.verified, report.card == name, report.registryID == checked.cards[index].identity,
                  checked.tables == target.tables + 1, checked.cards[1-index] == target.cards[1-index],
                  Self.calibrationMatches(before:target.cards[index].probe,report:report.published,after:checked.cards[index].probe)
            else { throw Self.changed }
            try raw.write(to:folder.appendingPathComponent(name + "-calibration.json"), options:.withoutOverwriting)
            if index == 1 {
                let a = try Self.cachedTable("A", in:checked)
                try JSONEncoder().encode(a).write(to:folder.appendingPathComponent("A-calibration.json"), options:.withoutOverwriting)
            }
            output = nil
        case .prepare:
            guard String(decoding:raw,as:UTF8.self).trimmingCharacters(in:.whitespacesAndNewlines) ==
                    folder.appendingPathComponent("prepared.json").path else { throw Self.changed }
            output = nil
        case .shared, .independent:
            let url = folder.appendingPathComponent("v\(target.version)-session.json")
            let receipt = try JSONDecoder().decode([String:String].self,from:raw)
            let item = try SD200Recording.open(url)
            guard receipt["source"] == "directDMA", receipt["manifest"] == url.path,
                  receipt["mode"] == args[1], receipt["round"] == args[2],
                  case .short(let w) = item, w.version == target.version,
                  (w.sharedIntervalDelta != nil) == (action == .shared),
                  Set(w.available) == Set(DepthSource.labels) else { throw Self.changed }
            let header = try SD200Recording.identity(w)
            guard header.source == "directDMA", header.mode == "finite", header.round.map(String.init) == args[2],
                  Set(header.cards.keys) == Set(["A", "B"]) else { throw Self.changed }
            for name in ["A", "B"] {
                guard let id = after.card(name)?.identity, let board = header.cards[name],
                      board.registryID == id, board.wave?.registryID == id, board.secondWave?.registryID == id
                else { throw Self.changed }
            }
            for key in item.sections { _ = try item.selecting(key) }
            output = item
        case .depth(let label):
            let f = try DepthFile.open(folder.appendingPathComponent("depth/" + label + ".pxdepth"))
            let r = f.report
            guard try JSONDecoder().decode(DepthReport.self, from:raw) == r, r.origin == "directDMA",
                  r.probeVersion == target.version, r.label == label,
                  let card = after.card(r.card), card.identity == r.registryID,
                  r.checkRegistry(card.probe, closed:true) else { throw Self.changed }
            output = .long(f)
        case .stream(let name, let seconds, let round, let prior):
            guard let card=after.card(name) else {throw Self.changed}
            let quiet=card.probe["RingNoStart"]==1
            let saved=try memory?.outcome(name,noStart:quiet) ?? RingReport.outcome(folder,card:name,noStart:quiet)
            let r=saved.report
            guard try JSONDecoder().decode(RingReport.self, from:raw) == r, r.origin == "directDMA",
                  r.probeVersion == target.version, r.card == name, r.seconds == seconds, r.round == round,
                  (prior=="wide")==r.layout.doubleWindow,
                  action.bulkRate==r.layout.bulk,
                  (action.bulkRate != nil || prior=="wide" || prior=="front" || prior=="step" || prior=="wait")==(r.front != nil),
                  r.stimulus?.internalKey==trigger?.key,r.stimulus?.waitKey==sense?.key,
                  card.identity == r.registryID,r.checkRegistry(card.probe, closed:true) else { throw Self.changed }
            if let receipt=r.front {
                let choices=name=="A" ? DuoPositions(position,.zero):DuoPositions(.zero,position)
                readbacks=try Self.streamReadback([(name=="A" ? 0:1):receipt],in:checked,folder:folder,positions:choices,memory:memory)
            }
            switch saved {
            case .file(let f):
                output = try .streamRecording(f,direct:true)
            case .quiet(let report):
                guard prior=="wait",report.validNoStart else {throw Self.changed}
                if report.probeVersion>=211 {
                    let evidence=try memory.map{try StreamLevels.Evidence(report,folder:folder,bytes:$0.data(name+"-front.json"))}
                    quietLevels=try StreamStartLevels.load(report,folder:folder,evidence:evidence)
                }
                noStart=report
                output=nil
            }
        }
        try memory?.seal()
        return SD200Result(status:after, folder:folder, recording:output, duoNoStart:duoNoStart, noStart:noStart, quietLevels:quietLevels, report:diagnostic, readbacks:readbacks,tickChecks:tickChecks,startCheck:startCheck,gateCheck:gateCheck,comparatorChecks:comparatorChecks,centerChecks:centerChecks,manuals:manuals,bursts:bursts,inputs:inputs)
        #endif
    }
}

/// Copy verified edge records from the current extension instance. This
/// path has no setup, arm, retry or register commands, even on failure.
enum SD200EdgeCache {
    static func cards(_ target: SD200Target) -> [String] {
        ["A", "B"].enumerated().compactMap { index, name in
            AnalogCapture.published(target.cards[index].probe) ? name : nil
        }
    }

    static func arguments(_ card: String, target: SD200Target, before: InstrumentStatus) throws -> [String] {
        let current=try SD200Target(before)
        guard current.cards==target.cards, cards(current).contains(card) else { throw SD200Plan.changed }
        return [AnalogCapture.cache, card]
    }

    static func validate(_ raw: Data, card: String, target: SD200Target,
                         table: CalibrationReport) throws -> AnalogCapture {
        guard let index = ["A","B"].firstIndex(of:card), cards(target).contains(card),
              raw.count<=1_048_576 else { throw SD200Plan.changed }
        let copy=try JSONDecoder().decode(AnalogCapture.self,from:raw)
        let board=target.cards[index]
        guard copy.card==card, copy.source=="driverCache", copy.registryID==board.identity,
              table.card==card, table.registryID==board.identity, table.verified,
              copy.table.sha256==table.sha256, copy.table.expected==table.expected,
              copy.table.elapsedUS==table.elapsedUS, copy.table.published==table.published,
              (copy.trim != nil)==(target.adjusted==2),
              [table.published,copy.front.published,copy.edge.published,copy.trim?.published ?? [:],AnalogCapture.fields]
                .allSatisfy({ values in values.allSatisfy { board.probe[$0.key]==$0.value } }),
              try copy.verified().count==2 else { throw SD200Plan.changed }
        return copy
    }

    static func save(_ card: String, in target: SD200Target) throws -> SD200Result {
        let args=try arguments(card,target:target,before:InstrumentStatus.scan())
        let raw=try SD200Plan.cacheReply(args)
        let table=try SD200Plan.cachedTable(card,in:target)
        let copy=try validate(raw,card:card,target:target,table:table)
        let after=try InstrumentStatus.scan()
        guard after.cards==target.cards, try SD200Target(after).cards==target.cards else { throw SD200Plan.changed }
        let dir=try SD200Plan.root().appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false,
                                                attributes:[.posixPermissions:0o700])
        let file=dir.appendingPathComponent(card+".pxedge")
        try raw.write(to:file,options:.withoutOverwriting)
        return SD200Result(status:after,folder:dir,recording:try SD200Recording.open(file),report:copy.edge)
    }
}

extension FullTriggerChoice {
    func jointBurstTitle(_ count:Int)->String {
        L("{0} shared steps · {1} → PXI_Trig0 → B",count,description("A"))
    }
    var jointTitle:String {
        L("Both cards · {0} · two full-rate records",description("A"))
    }
    func description(_ card:String) -> String {
        L("{0} · {1} · {2} mV",card+String(input),rising ? L("Rising"):L("Falling"),levelMV)
    }
    func captureTitle(_ card:String) -> String {
        L("Capture two full-rate records · {0}",description(card))
    }
}


#if !PXIE_NATIVE_DESK && os(macOS)
/// Keep samples off the filesystem even in the standalone app. Transfer a
/// validated image using two unidirectional pipes. When supported, stage
/// frames as they arrive and wait for the closed image before publication.
/// A stream stop is cooperative and sent only after the helper is ready.
private final class SD200MemoryTransfer: @unchecked Sendable {
    private let process=Process()
    private let lock=NSLock()
    private var diagnostic=Data()
    private var ready=false
    private var sentStop=false
    private var expired=false

    private func capture(_ text:Data) {
        lock.withLock {diagnostic.append(text.prefix(8192-diagnostic.count))}
    }

    private func poll(_ stop:SD200Stop,deadline:DispatchTime) {
        guard process.isRunning else {return}
        let decision=lock.withLock { ()->Int in
            if expired {return 0}
            if DispatchTime.now()>=deadline {expired=true;return 2}
            if ready && !sentStop && stop.requested {sentStop=true;return 1}
            return 0
        }
        if decision==1 && process.isRunning {process.interrupt()}
        if decision==2 && process.isRunning {process.terminate()}
    }

    func run(_ args:[String],plan:SD200Plan,memory:StreamMemory,prior:StreamMemory?,stop:SD200Stop,
             monitor:SD200StreamMonitor?) throws -> Data {
        let part:StreamMemory.Part
        switch plan.action {
        case .stream("A",_,_,_):part = .a
        case .stream("B",_,_,_):part = .b
        case .duo:part = .pair
        default:throw SD200Plan.changed
        }
        let seconds=part == .pair ? plan.duoSeconds:plan.action.seconds
        let shape:RingLayout
        if case .stream(_,_,_,"wide")=plan.action {shape = .wide}
        else {shape=plan.action.bulkRate.map(RingLayout.init(bulk:)) ?? .ordinary}
        // For a brief interval both processes can own the new recording.
        // Importing a predecessor also requires one additional helper copy.
        let importing=prior?.importBudget ?? memory.importBudget
        guard let cost=SD200StreamCost(seconds:seconds,both:part == .pair,layout:shape,importBytes:importing)
        else {throw SD200Plan.changed}
        try StreamMemory.require(cost.requiredSpace)
        let input=Pipe(),output=Pipe(),errors=Pipe(),finished=DispatchSemaphore(value:0)
        let sender=input.fileHandleForWriting,reader=output.fileHandleForReading,diagnostics=errors.fileHandleForReading
        process.executableURL=ScopeHost.executable
        let forwarding=monitor?.forward==true
        let staged:RingInbox?
        if forwarding {
            guard plan.target.cards.count==2 else {throw SD200Plan.changed}
            let ids=Dictionary(uniqueKeysWithValues:part.cards.map { ($0,plan.target.cards[$0=="A" ? 0:1].identity) })
            staged=try RingInbox(id:memory.id,part:part,identities:ids,seconds:seconds,
                                 version:plan.target.version,layout:shape)
        } else {staged=nil}
        let command=forwarding ? SD200PreviewPipe.forwardCommand:
            monitor==nil ? StreamMemory.pipeCommand:SD200PreviewPipe.command
        process.arguments=[command,memory.id.uuidString,prior?.id.uuidString ?? "-"]+args
        process.standardInput=input
        process.standardOutput=output
        process.standardError=errors
        process.terminationHandler={_ in finished.signal()}
        diagnostics.readabilityHandler={ [weak self] fd in
            let chunk=fd.availableData
            if chunk.isEmpty {fd.readabilityHandler=nil}
            else {self?.capture(chunk)}
        }
        defer {
            diagnostics.readabilityHandler=nil
            try? diagnostics.close()
            try? reader.close()
            try? sender.close()
        }
        guard !stop.requested,fcntl(sender.fileDescriptor,F_SETNOSIGPIPE,1) != -1 else {throw SD200Plan.changed}
        let timer=DispatchSource.makeTimerSource(queue:.global(qos:.userInitiated))
        let deadline=DispatchTime.now() + .seconds(seconds+130)
        timer.schedule(deadline:.now(),repeating:.milliseconds(40))
        timer.setEventHandler { [weak self] in self?.poll(stop,deadline:deadline) }
        try process.run()
        timer.resume()
        defer {timer.cancel()}
        var cancelledBeforeStart=false
        func checkStart() throws {
            if monitor != nil && stop.requested {
                cancelledBeforeStart=true
                throw StreamMemory.invalid
            }
        }
        do {
            func send(_ source:StreamMemory,_ role:StreamMemory.Part) throws {
                try source.send(role,progress:{ done,total in
                    monitor?.showHandoff(.init(receiving:false,done:done,total:total))
                }) { data in
                    try checkStart()
                    try sender.write(contentsOf:data)
                }
            }
            if part == .b {try send(memory,.a)}
            if let prior {try send(prior,.pair)}
            if let monitor {
                try checkStart()
                try sender.write(contentsOf:forwarding ? SD200PreviewPipe.forwardBegin:SD200PreviewPipe.begin)
                monitor.showHandoff(nil)
            }
            try sender.close()
            let readyTag=SD200PreviewPipe.ready(live:monitor != nil,forward:forwarding)
            guard try StreamMemory.exactRead(reader,count:readyTag.count)==readyTag else {throw SD200Plan.changed}
            lock.withLock {ready=true}
            if let monitor {
                try SD200PreviewPipe.receive(reader,id:memory.id,target:plan.target,monitor:monitor,inbox:staged)
                lock.withLock {ready=false}
            }
            let result=try memory.receive(part,reply:true,staged:staged,progress:{ done,total in
                monitor?.showHandoff(.init(receiving:true,done:done,total:total))
            }) {try StreamMemory.exactRead(reader,count:$0)}
            try StreamMemory.checkEOF(reader)
            guard finished.wait(timeout:deadline) == .success,process.terminationReason == .exit,
                  process.terminationStatus==0 else {throw SD200Plan.changed}
            return result
        } catch {
            try? sender.close()
            try? reader.close()
            if process.isRunning {
                if finished.wait(timeout:.now() + .seconds(2)) != .success && process.isRunning {process.terminate()}
            }
            let (timeout,message)=lock.withLock {(expired,String(decoding:diagnostic,as:UTF8.self))}
            if cancelledBeforeStart {
                throw ScopeError(L("Capture canceled before arming. The previous recording is unchanged."))
            }
            if timeout {throw ScopeError(L("The host timed out. Check the card status before trying again. No automatic retry was made."))}
            if !message.isEmpty {throw ScopeError(message.trimmingCharacters(in:.whitespacesAndNewlines))}
            throw error
        }
    }
}
#endif

extension SD200Target {
    var hasLiveHistory:Bool {
        cards.contains {$0.probe.keys.contains(where:{$0.hasPrefix("Rolling")})}
    }
    static func supportsPassive(_ p:[String:Int]) -> Bool {
        p["ProbeVersion"]==309 && p["FleetProtocol"]==1 && p["PassiveLiveProtocol"]==1
    }
    static func passiveReady(_ p:[String:Int]) -> Bool {
        supportsPassive(p) && p["CalReady"]==1 && p["CalMatched"]==63 && p["CalRestored"]==1 &&
        p["PCICommand"]==0 && TomicTrimReport.published(p) &&
        !p.contains {key,value in
            p.hasLiveActivity(key) || ((key.hasSuffix("Failure") || key.hasSuffix("Retained")) && value != 0) ||
            ["Analog","Input","Edge","Manual","Burst","Preview","Response","Events"].contains(where:key.hasPrefix)
        }
    }
    var canReadSensors:Bool {
        canRestartForTest && cards.allSatisfy {c in
            let p=c.probe
            return p["IdleTemperatureProtocol"]==1 && p["TemperatureProtocol"]==1 &&
                (0..<Int(UInt32.max)).contains(p["TemperatureRound"] ?? 0) &&
                p["InputReady"]==nil && p["LaunchReady"]==nil &&
                (p["LiveRefVerifiedThrough"] ?? 0)==(p["LiveRefOrdinal"] ?? 0)
        }
    }
    var canRestartForTest:Bool {
        otherTunnelFunctions==0 && livePairAvailable &&
        cards.allSatisfy { Self.supportsPassive($0.probe) && $0.probe["UpgradeProtocol"]==1 &&
            ($0.probe["PanelOutputInFlight"] ?? 0)==0 && ($0.probe["ADCMapInFlight"] ?? 0)==0 &&
            ($0.probe["ToneInFlight"] ?? 0)==0 && ($0.probe["LiveRefInFlight"] ?? 0)==0 }
    }
    var passiveLive:Bool {
        frontTests==0 && adjusted==2 && cards.allSatisfy {Self.passiveReady($0.probe)}
    }
    var canResumeBuffer:Bool {
        guard frontTests==2,hasLiveHistory,version>=305 else {return false}
        return ["A","B"].allSatisfy { (liveRound(card:$0) ?? Int.max)<=65535 }
    }

    // InputReport validates all retained slots, restored hardware, DMA
    // closure and the timeout receipt before checking the underlying front.
    private var livePredecessor:Bool {
        let rows=cards.map(\.probe)
        if !rows.contains(where:{$0.keys.contains(where:{$0.hasPrefix("Input")})}) {
            return RingReport.predecessor(rows)==PXIeRingAfterFront
        }
        guard version>=305,(InputReport.count(rows) ?? 0)>0,
              rows.allSatisfy({$0["ManualSource"]==nil && $0["InputStimulus"]==nil}) else {return false}
        return RingReport.predecessor(rows.map{$0.filter{!$0.key.hasPrefix("Input")}})==PXIeRingAfterFront
    }
    /// Independent start/stop
    /// histories on A and B do not establish simultaneous acquisition.
    var livePairAvailable:Bool {
        version>=RollingRate.pairVersion && ["A","B"].allSatisfy {(liveRound(card:$0) ?? Int.max)<=65535}
    }
    static func passivePFI(_ p:[String:Int]) -> Bool {
        let pending=p["LiveRefReady"]==1 && p["LiveRefEpoch"]==(p["RollingRound"] ?? 0)
        return p["PassivePFIProtocol"]==1 && (!pending || p["PassivePFIAfterRef"]==1)
    }
    func canDrivePFI(_ card:String) -> Bool {
        guard ["A","B"].contains(card), liveAvailable(card:card,rate:.mb200) else {return false}
        if passiveLive {
            return cards.allSatisfy { $0.probe["PassivePFIProtocol"]==1 } &&
                Self.passivePFI(cards[card=="A" ? 0:1].probe)
        }
        return version>=307 && cards.allSatisfy { $0.probe["InputReady"]==nil && RingFront.settings($0.probe)==PXIeRollingFront }
    }

    func liveAvailable(card:String,rate:RollingRate)->Bool {
        if card=="AB" {return version>=rate.firstVersion && livePairAvailable && rate.pairSelector != nil}
        if card=="A",cards[1].probe["InputReady"] != nil {return false}
        return version>=rate.firstVersion && (liveRound(card:card) ?? Int.max)<=65535
    }
    func liveRound(card:String)->Int? {
        guard version>=293,!cold,otherTunnelFunctions==0,adjusted==2,tables==2,
              edgeTests==0,cards.count==2,["A","B"].contains(card),
              (frontTests==2 && livePredecessor) || passiveLive else {return nil}

        let names=["A","B"]
        var next:Int?
        for (i,c) in cards.enumerated() {
            guard let n=Self.nextRollingRound(c.probe,version:version) else {return nil}
            if names[i]==card {next=n}
        }
        return next
    }

    static func nextRollingRound(_ p:[String:Int],version:Int) -> Int? {
        guard p["PCICommand"]==0,p["Recheck"]==2,
              RingFront.settings(p)==PXIeRollingFront || (version==309 && passiveReady(p)),
              p["PatternMatched"]==1,p["PatternRestored"]==1,p["RecheckRestored"]==1,
              !p.keys.contains(where:{ key in
                  ["Record","Ring","Stream","PFI1","Cross","Depth","Joint","Manual","Fast",
                   "Edge","Sense","Tick","Launch","Comparator","Gate","Listen"].contains(where:key.hasPrefix)
              }) else {return nil}
        if !p.keys.contains(where:{$0.hasPrefix("Rolling")}) {
            return 1
        }
        guard let n=p["RollingRound"],(1...65535).contains(n),
              let selector=p["RollingMethod"],selector>0,
              let rate=RollingRate.allCases.first(where:{$0.selector==PXIeRollingBase(UInt64(selector)) ||
                  (version>=RollingRate.pairVersion && $0.pairSelector==UInt64(selector) && p["RollingHighWater"]==1)}),
              PXIeRollingInput(UInt64(selector))==0 || (version>=309 && rate.admitsSingleReceipt(p["SingleLiveProtocol"])),
              version>=rate.firstVersion,rate != .mb370 || p["RateD27"]==1,
              let frames=p["RollingFrames"],(1...Int(PXIeRollingMaxFrames)).contains(frames),
              let stop=p["RollingStop"],let raw=p["RollingRaw"],stop>=raw,raw>0,
              let old=p["RollingPrevious"],old>=0,old%64==0,(n==1)==(old==0),
              p["RollingReady"]==1,p["RollingRestored"]==1,p["RollingReturned"]==1,
              p["RollingFailure"]==0,p["RollingRetained"]==0,p["RollingIssue"]==0,
              p["RollingClock"]==31,p["RollingRatio"]==Int(PXIeRollingRatio(UInt64(selector))),
              let key=p["RollingFront"],key==PXIeRollingFront ||
                  (p["LiveLoadProtocol"]==1 && PXIeRollingPaired(UInt64(selector))==0 && key & ~0xc000000 == PXIeRollingFront),
              (1...PXIeBulkSlots).contains(p["RollingHighWater"] ?? 0),
              PXIeRollingBoundary(rate.selector,UInt32(frames))==1 else {return nil}
        var last=PXIeRollingPath()
        guard PXIeRollingAt(rate.selector,UInt32(frames-1),&last)==1,
              p["RollingBytes"]==Int(last.end),PXIeRollingWithin(&last,UInt64(raw))==1,
              PXIeRollingWithin(&last,UInt64(stop))==1 else {return nil}
        return n+1
    }
}
