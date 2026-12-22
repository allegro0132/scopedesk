import Foundation

/// The two and four channel PXIe-5160 have the same four SMB jacks.
/// These labels do not add any route or selector to the DriverKit protocol.
enum DeskSMBJack:String,CaseIterable,Identifiable,Sendable {
    case clockIn="CLK IN",clockOut="CLK OUT",pfi0="PFI 0",pfi1="PFI 1"
    var id:String {rawValue}
    var clock:Bool {self == .clockIn || self == .clockOut}
    var purpose:String {
        switch self {
        case .clockIn:return L("Reference or sample clock input")
        case .clockOut:return L("Reference clock output")
        case .pfi0:return L("Digital trigger and event I/O")
        case .pfi1:return L("Digital trigger and probe compensation")
        }
    }
}

/// Independent requests observed with NI's route allocator and clock
/// field writers. This local draft is never passed to a driver operation.
struct DeskClockLayout:Equatable,Sendable {
    enum Reference:CaseIterable,Sendable {case backplane,board,jack}
    enum Sample:CaseIterable,Sendable {case internalSource,jack}
    enum Result:Sendable {
        case twoInputsOnOneJack, sharedControl, unverifiedExport, unverifiedClock, testedSetup
    }

    var reference:Reference = .backplane
    var sample:Sample = .internalSource
    var export=false

    var result:Result {
        if reference == .jack && sample == .jack {return .twoInputsOnOneJack}
        if reference == .backplane && export {return .sharedControl}
        if export {return .unverifiedExport}
        if sample == .jack || reference != .backplane {return .unverifiedClock}
        return .testedSetup
    }

    var conflict:Bool {result == .sharedControl || result == .twoInputsOnOneJack}

    // Separate route requests on one card. Do not join two graph edges to
    // claim that CLK IN can drive CLK OUT. 48 and 49 share a single field.
    var routes:[[Int]] {
        let ref:Int
        switch reference {
        case .backplane:ref=54
        case .board:ref=47
        case .jack:ref=10
        }
        return [[ref,46],[sample == .jack ? 10:48,45]]+(export ? [[46,11]]:[])
    }
}

/// NI PXIe-5160 Specifications, Real-time sample rate range, note 25.
/// Four-channel models expose a specific fast pair. These display values
/// never enter the two-card command protocol.
enum DeskFourInputMode:CaseIterable,Sendable {
    case selected,pair,all
    func inputs(focused:Int)->[Int] {
        guard (0..<4).contains(focused) else {return []}
        switch self {
        case .selected:return [focused]
        case .pair:return [0,2]
        case .all:return [0,1,2,3]
        }
    }
    var maximumHz:Int {self == .all ? 1_250_000_000:2_500_000_000}
}

struct DeskSMBSelection:Identifiable,Sendable {
    let id=UUID()
    let jack:DeskSMBJack
    let index:Int
    let slot:String?
    let endpoint:InstrumentStatus.Card.Attachment
    let binding:DeskBinding?

    init?(_ jack:DeskSMBJack,in devices:DeskDevices,index:Int) {
        guard devices.list.indices.contains(index) else {return nil}
        let item=devices.list[index]
        guard item.channels==2 || item.channels==4 else {return nil}
        self.index=index
        self.jack=jack
        self.endpoint=item.attachment
        binding=devices.observation.binding
        // A/B archives belong to the two-input configuration only. Never
        // infer a slot from position in an incomplete or ambiguous list.
        if item.channels==2,devices.list.filter({$0.port==item.port}).count==1 {
            slot=item.port==2 ? "A":item.port==3 ? "B":nil
        } else {slot=nil}
    }

    func current(in devices:DeskDevices)->Bool {
        guard devices.displaying,devices.list.indices.contains(index),
              let now=Self(jack,in:devices,index:index) else {return false}
        return now.slot==slot && now.endpoint==endpoint && now.binding==binding
    }
}

/// Select a sealed stream. A previous B trace must not cause A's jack
/// to scan the wrong data. For a duo, recheck both members against the
/// original index before analyzing one of them.
struct DeskProbeSource:Sendable,Equatable {
    let url:URL
    let card:String
    private let expected:[RingReport]
    private var retained:SD200Recording?

    static func ==(a:Self,b:Self)->Bool {
        a.url==b.url && a.card==b.card && a.expected==b.expected
    }

    /// A result needs identity and statistics only. Do not keep entire
    /// DMA records alive after the in-memory session has been released.
    var identity:Self {
        var copy=self
        copy.retained=nil
        return copy
    }

    var label:String {url.isFileURL ? url.lastPathComponent:L("RAM · card {0}",card)}

    init?(_ url:URL,card:String) {
        guard url.isFileURL,["A","B"].contains(card),
              url.pathExtension.lowercased()=="pxstream" || url.lastPathComponent==DuoRecording.filename else {return nil}
        self.card=card
        self.url=url
        self.expected=[]
    }

    init?(_ item:SD200Recording?,card:String) {
        guard let item,["A","B"].contains(card) else {return nil}
        self.card=card
        switch item {
        case .stream(let file,_,_,_):
            guard file.report.card==card,file.report.pairedArm==nil else {return nil}
            url=file.url
            expected=[file.report]
        case .duo(let pair,_,_,_,_):
            url=pair.url
            expected=[pair.a.report,pair.b.report]
        default:return nil
        }
        if !url.isFileURL {
            guard item.streamFile?.image != nil else {return nil}
            retained=item
        }
    }

    func open()throws->(file:RingFile,index:Data?) {
        if !url.isFileURL {
            guard let retained,retained.file==url else {throw StreamProbe.invalid}
            let checked=try SD200Recording.recheckStream(retained)
            let selected=try checked.selecting(card)
            guard let file=selected.streamFile,file.image != nil,file.report.card==card,
                  expected.contains(file.report) else {throw StreamProbe.invalid}
            return (file,nil)
        }
        let selected:RingFile
        var index:Data?
        if url.lastPathComponent==DuoRecording.filename {
            let pair=try DuoRecording.open(url)
            guard expected.isEmpty || expected==[pair.a.report,pair.b.report] else {throw StreamProbe.invalid}
            selected=card=="A" ? pair.a:pair.b
            index=try DuoRecording.bytes(pair.index)
        } else {
            let file=try RingFile.open(url)
            guard file.report.pairedArm==nil,expected.isEmpty || expected==[file.report] else {throw StreamProbe.invalid}
            selected=file
        }
        guard selected.report.card==card else {throw StreamProbe.invalid}
        return (selected,index)
    }
}

extension StreamProbe.Reason {
    var deskExplanation:String {
        switch self {
        case .separation: return L("Small level difference")
        case .plateau: return L("Unstable plateaus")
        case .clipping: return L("Possible clipping")
        case .few: return L("Fewer than eight cycles")
        case .partial: return L("Activity covers only part of the recording")
        case .period: return L("Period outside tolerance")
        case .duty: return L("Pulse width outside tolerance")
        }
    }
}

extension StreamProbe.Lane {
    // Coverage is expressed in *nominal* periods. A continuous 500 Hz
    // signal can also miss that bound, so surface frequency first.
    var deskReason:StreamProbe.Reason? {
        [.clipping,.separation,.plateau,.few,.period,.duty,.partial].first {reasons.contains($0)}
    }
}

/// Small verified excerpts for the SMB panel and the replay inspector.
/// Keeping a result must never pin a whole RAM session or require a live card.
struct DeskProbeTrace:Sendable {
    struct Level:Sendable {
        let spanMV,risingPercent,fallingPercent:Double
        let cycles:Int
    }
    let firstGroup:Int
    let columns:[[Int16]]
    let scales:[CenteredLevels.Scale]?
    let levels:[Level?]
    let matched:[Int]
    let probeX:Int?
    let rangeMV,bandMHz:Int

    static func plateau(_ values:[Int16],_ lane:StreamProbe.Lane,
                        _ scale:CenteredLevels.Scale) -> Level? {
        let low=lane.lowQuartileCode,high=lane.highQuartileCode,span=high-low
        guard lane.candidate,lane.railSamples==0,values.count==lane.groups,
              span>=16,scale.columns.contains(lane.lane) else {return nil}
        let negative=low+span*35/100,positive=high-span*35/100
        var above:Bool?,rise:Int?,fall:Int?,count=0
        var hi0=0,hi1=0,lo0=0,lo1=0
        func sum(_ i:Int,_ n:Int)->Int {
            values[i..<(i+n)].reduce(0) {$0+Int($1)}
        }
        // Same hysteresis as StreamProbe. The last incomplete pulse,
        // power-up edge and the first 4 µs of each plateau are excluded.
        for i in values.indices {
            let value=Int(values[i])
            if above != true && value>=positive {
                if above==false {
                    if let a=rise {
                        guard let b=fall,a+1125<=b,b+1125<=i else {return nil}
                        hi0+=sum(a+10,50)
                        lo0+=sum(b+10,50)
                        hi1+=sum(a+1000,125)
                        lo1+=sum(b+1000,125)
                        count+=1
                    }
                    rise=i
                    fall=nil
                }
                above=true
            } else if above != false && value<=negative {
                if above==true {fall=i}
                above=false
            }
        }
        guard count==lane.completeCycles,count>=45,hi1>lo1 else {return nil}
        let delta=Double(hi1-lo1)
        return Level(spanMV:scale.mvPerCode*delta/Double(count*125),
                     risingPercent:(Double(hi0)*2.5-Double(hi1))*100/delta,
                     fallingPercent:(Double(lo0)*2.5-Double(lo1))*100/delta,cycles:count)
    }

    init(_ file:RingFile,burst:StreamProbe.Burst) throws {
        let report=file.report
        guard let front=report.front,front.pfi1==burst.trigger,burst.startGroups.count==3,
              burst.active.groups==125000,burst.active.lanes.count==4,
              burst.startGroups[1]>=0,burst.startGroups[1]<=report.groups-burst.active.groups
        else {throw StreamProbe.invalid}
        let start=burst.startGroups[1],end=start+burst.active.groups
        let size=RingOverview.pageGroups
        var data=Array(repeating:[Int16](),count:4)
        for number in (1+start/size)...(1+(end-1)/size) {
            try Task.checkCancellation()
            let page=try file.page(number)
            let a=max(0,start-page.firstGroup),b=min(page.columns[0].count,end-page.firstGroup)
            guard a<b else {throw StreamProbe.invalid}
            for i in 0..<4 {data[i].append(contentsOf:page.columns[i][a..<b])}
        }
        guard data.allSatisfy({$0.count==end-start}) else {throw StreamProbe.invalid}
        let estimates=try? StreamLevels(file)
        let hits=burst.matchedLanes
        matched=hits
        scales=estimates?.scales
        levels=burst.active.lanes.map { lane in
            guard hits.contains(lane.lane),
                  let scale=estimates?.scales.first(where:{$0.columns.contains(lane.lane)})
            else {return nil}
            return Self.plateau(data[lane.lane],lane,scale)
        }
        rangeMV=front.rangeMV
        bandMHz=front.bandMHz
        probeX=burst.trigger.probeX
        // Four 5 ms traces, 100 kB total. Include a quarter of a cycle
        // before a matched rising edge so the first transition is visible.
        let rise=burst.active.lanes[hits.first ?? 0].firstRisingGroup ?? 625
        let offset=max(0,min(data[0].count-12500,rise+10*2500-625))
        firstGroup=start+offset
        columns=data.map {Array($0[offset..<(offset+12500)])}
    }
}

struct DeskProbeMeasurement:Sendable {
    let report:StreamProbe
    let burst:StreamProbe.Burst?
    let trace:DeskProbeTrace?

    init(_ file:RingFile,progress:((_ done:Int,_ total:Int)throws->Void)?=nil) throws {
        if file.report.front?.pfi1 != nil {
            let gated=try StreamProbe.Burst.measure(file,progress:progress)
            report=gated.active
            burst=gated
            trace=try DeskProbeTrace(file,burst:gated)
        } else {
            report=try StreamProbe.measure(file,progress:progress)
            burst=nil
            trace=nil
        }
    }
}

struct DeskProbeResult:Sendable {
    let source:DeskProbeSource
    let fixture:Bool
    let probe:StreamProbe
    var burst:StreamProbe.Burst?=nil
    var trace:DeskProbeTrace?=nil
}

/// Local progress only. Never read the connected device or feed the
/// result back into the active input selection or acquisition plan.
final class DeskProbeJob:@unchecked Sendable,Identifiable {
    let id=UUID()
    let source:DeskProbeSource
    let check:DeskRecordingOpen
    private let lock=NSLock()
    private var progress:(Int,Int)?
    var groups:(Int,Int)? {lock.withLock {progress}}

    init(_ source:DeskProbeSource) {
        self.source=source
        check=DeskRecordingOpen(source.url)
    }

    func stop() {check.requestStop()}

    func read()throws->DeskProbeResult {
        try Task.checkCancellation()
        let observe=check.observer
        try observe(.header)
        let (file,index)=try SD200ReadStage.$observer.withValue(observe) { try source.open() }
        try observe(.decode)
        func update(_ n:Int,_ total:Int) throws {
            try observe(.decode)
            self.lock.withLock {self.progress=(n,total)}
        }
        let measured=try DeskProbeMeasurement(file,progress:update)
        try Task.checkCancellation()
        if let index {
            guard try boundedFile(source.url,maxMiB:1)==index else {throw StreamProbe.invalid}
        }
        try observe(.measurements)
        return .init(source:source.identity,fixture:file.report.origin=="fixture",probe:measured.report,
                     burst:measured.burst,trace:measured.trace)
    }
}
