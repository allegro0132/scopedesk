import Foundation
import CryptoKit

/// Keep the file validators used by PXIeHost, including per-page rechecks.
/// A raw hardware group has four signed word positions, not four BNC inputs.
enum SD200Recording {
    case edge(EdgeFile,Int)
    case burst(BurstFile,Int)
    case fast(FullAnalogFile,Int)
    case passive(PassiveFile,Int)
    case input(InputFile,Int)
    case manual(ManualFile,Int)
    case returnStep(ReturnFile,Int)
    case joint(PairedAnalogFile,Int)
    case short(DMAWindow)
    case long(DepthFile)
    case stream(RingFile,StreamLevels?=nil,StreamStartLevels?=nil,StreamLevels.Evidence?=nil)
    case duo(DuoRecording,Int,[StreamLevels]?=nil,StreamStartLevels?=nil,[StreamLevels.Evidence]?=nil)

    var provenance:FullRecordProvenance? {
        switch self {
        case .input(let file,_):return file.source.provenance
        case .manual(let file,_):return file.source.provenance
        case .returnStep(let file,_):return file.source.provenance
        case .burst(let file,_):return file.source.provenance
        case .fast(let file,_):return file.source.provenance
        case .passive(let file,_):return file.source.provenance
        case .joint(let file,_):return file.header.source.provenance
        case .edge,.short,.long,.stream,.duo:return nil
        }
    }

    var streamFile:RingFile? {
        switch self {
        case .stream(let file,_,_,_): return file
        case .duo(let file,let i,_,_,_): return i==0 ? file.a:file.b
        default: return nil
        }
    }

    struct EdgeFile {
        let url: URL
        let capture: AnalogCapture
        let windows: [AnalogCapture.Window]
        let steps: [FullEdgeReadout]
        private let digest: Data

        init(_ url: URL) throws {
            self.url = url
            let raw = try boundedFile(url, maxMiB:1)
            digest = Data(SHA256.hash(data:raw))
            capture = try JSONDecoder().decode(AnalogCapture.self,from:raw)
            windows = try capture.verifiedArchive()
            let trigger=capture.trigger
            let checked=windows.compactMap { FullEdgeReadout(short:$0,trigger:trigger) }
            guard checked.count==windows.count else {throw invalid}
            steps=checked
        }

        func window(_ index:Int) throws -> AnalogCapture.Window {
            let raw = try boundedFile(url,maxMiB:1)
            guard windows.indices.contains(index), digest == Data(SHA256.hash(data:raw)) else { throw invalid }
            return windows[index]
        }
    }

    struct Identity: Decodable {
        struct Board: Decodable {
            struct Slot: Decodable { let registryID: String? }
            let registryID: String?
            let wave, secondWave: Slot?
        }
        let source, mode: String?
        let round: Int?
        let cards: [String: Board]
    }

    static func identity(_ window: DMAWindow) throws -> Identity {
        let raw = try boundedFile(window.manifest, maxMiB: 4)
        guard Data(SHA256.hash(data: raw)) == window.digest else { throw invalid }
        return try JSONDecoder().decode(Identity.self, from: raw)
    }

    static func open(_ url: URL) throws -> Self {
        guard url.isFileURL else { throw invalid }
        switch url.pathExtension.lowercased() {
        case "pxjoint": return .joint(try PairedAnalogFile.open(url),0)
        case "pxinput": return .input(try InputFile.open(url),0)
        case "pxmanual": return .manual(try ManualFile.open(url),0)
        case "pxreturn": return .returnStep(try ReturnFile.open(url),0)
        case "pxpassive": return .passive(try PassiveFile.open(url),0)
        case "pxburst": return .burst(try BurstFile.open(url),0)
        case "pxfast": return .fast(try FullAnalogFile.open(url),0)
        case "pxedge": return .edge(try EdgeFile(url),0)
        case "pxdepth": return .long(try DepthFile.open(url))
        case "pxduo":
            return try pairedRecording(DuoRecording.open(url))
        case "pxstream":
            let file=try RingFile.open(url)
            return try streamRecording(file)
        case "json":
            let w = try DMAWindow.open(url)
            guard !w.pattern, w.position != nil, !w.available.isEmpty,
                  Set(w.available).isSubset(of: Set(["A1", "A2", "B1", "B2"])) else { throw invalid }
            return .short(w)
        default: throw invalid
        }
    }

    static var invalid: ScopeError { ScopeError(L("SD200 recording, page or card identity did not match.")) }

    var file: URL {
        switch self {
        case .joint(let f,_): return f.url
        case .burst(let f,_): return f.url
        case .fast(let f,_): return f.url
        case .passive(let f,_): return f.url
        case .input(let f,_): return f.url
        case .manual(let f,_): return f.url
        case .returnStep(let f,_): return f.url
        case .edge(let f,_): return f.url
        case .short(let w): return w.manifest
        case .long(let f): return f.url
        case .duo(let f,_,_,_,_): return f.url
        case .stream(let f,_,_,_): return f.url
        }
    }
    var section: String {
        switch self {
        case .joint(_,let i): return "AB"+String(i+1)
        case .burst(let f,let i): return f.source.card + String(i+1)
        case .fast(let f,let i): return f.source.card + String(i+1)
        case .passive(let f,let i): return f.source.card + String(i+1)
        case .input(let f,let i): return f.source.card + String(i+1)
        case .manual(let f,let i): return f.source.card + String(i+1)
        case .returnStep(let f,let i): return f.source.card + String(i+1)
        case .edge(let f,let i): return f.capture.card + String(i+1)
        case .short(let w): return w.label
        case .long(let f): return f.report.label
        case .duo(_,let i,_,_,_): return i==0 ? "A":"B"
        case .stream(let f,_,_,_): return f.report.card
        }
    }
    var sections: [String] {
        if case .duo = self { return ["A","B"] }
        if case .joint(let file,_) = self {return file.checks.recordsA.indices.map {"AB"+String($0+1)}}
        if case .passive(let f,_) = self { return [f.source.card+"1", f.source.card+"2"] }
        if case .input(let f,_) = self { return f.records.indices.map {f.source.card+String($0+1)} }
        if case .burst(let f,_) = self { return f.records.indices.map {f.source.card+String($0+1)} }
        if case .manual(let f,_) = self { return f.records.indices.map {f.source.card+String($0+1)} }
        if case .returnStep(let f,_) = self { return [f.source.card+"1", f.source.card+"2"] }
        if case .fast(let f,_) = self { return [f.source.card+"1", f.source.card+"2"] }
        if case .edge(let f,_) = self { return [f.capture.card+"1", f.capture.card+"2"] }
        if case .short(let w) = self { return w.available }
        return [section]
    }
    var pages: Int {
        switch self {
        case .fast, .burst, .joint, .passive, .input, .manual, .returnStep: return FullAnalogFile.pages
        case .edge, .short: return 1
        case .long(let f): return f.pages
        case .duo(let f,_,_,_,_): return f.a.pages
        case .stream(let f,_,_,_): return f.pages
        }
    }
    var pretriggerGroups:Int {
        if case .joint(let file,let i) = self,file.checks.recordsA.indices.contains(i) {
            return file.checks.recordsA[i].origin.before
        }
        if case .input(let file,let i) = self,file.records.indices.contains(i) {
            return file.records[i].origin.before
        }
        return PXIeDepthPre
    }
    var focus: Int {
        if case .joint = self { return 1+pretriggerGroups/FullAnalogFile.pageSize }
        if case .burst = self { return BurstFile.referencePage }
        if case .fast = self { return FullAnalogFile.referencePage }
        if case .passive = self { return PassiveFile.referencePage }
        if case .input = self { return 1+pretriggerGroups/InputFile.pageSize }
        if case .manual = self { return ManualFile.referencePage }
        if case .returnStep = self { return ReturnFile.referencePage }
        if case .long(let f) = self { return f.referencePage }
        if case .stream(let file,_,_,_) = self,let pulse=file.report.front?.pfi1,
           let regions=try? StreamProbe.Burst.windows(pulse),file.report.periodNS==400 {
            // Center on the verified 50 ms measurement, not the quiet lead-in.
            let center=regions[1].lowerBound+regions[1].count/2
            return min(file.pages,1+center/(RingOverview.pageGroups))
        }
        return 1
    }

    func selecting(_ key: String) throws -> Self {
        guard let index=sections.firstIndex(of:key) else { throw Self.invalid }
        if case .duo(let f,_,let values,let start,let saved) = self { return .duo(f,index,values,start,saved) }
        if case .joint(let f,_) = self { return .joint(f,index) }
        if case .burst(let f,_) = self { return .burst(f,index) }
        if case .fast(let f,_) = self { return .fast(f,index) }
        if case .passive(let f,_) = self { return .passive(f,index) }
        if case .input(let f,_) = self { return .input(f,index) }
        if case .manual(let f,_) = self { return .manual(f,index) }
        if case .returnStep(let f,_) = self { return .returnStep(f,index) }
        if case .edge(let f,_) = self {
            _ = try f.window(index)
            return .edge(f,index)
        }
        if case .short(let w) = self {
            let another = try DMAWindow.open(w.manifest, selection: key, expectedDigest: w.digest)
            guard !another.pattern, another.label == key, another.position != nil else { throw Self.invalid }
            return .short(another)
        }
        return self
    }

    // Capture tables belong to the recording, even when a different device
    // is now connected. Ring files do not carry an embedded numeric table.
    // Keep each channel's original table next to the seven-frame test
    // from the same card. A/B must be exposed together for shared input.
    private var recordedChecks:(origin:String,items:[(CalibrationReport,AnalogReport)])? {
        switch self {
        case .joint(let file,_):
            let h=file.header.source
            return (h.source,[(h.a.table,h.a.front),(h.b.table,h.b.front)])
        case .fast(let file,_): return (file.source.source,[(file.source.table,file.source.front)])
        case .burst(let file,_): return (file.source.source,[(file.source.table,file.source.front)])
        case .passive(let file,_): return (file.source.source,[(file.source.table,file.source.front)])
        case .input(let file,_): return (file.source.source,[(file.source.table,file.source.front)])
        case .manual(let file,_): return (file.source.source,[(file.source.table,file.source.front)])
        case .returnStep(let file,_):
            let local=file.source.local
            return (local.source,[(local.table,local.front)])
        case .edge(let file,_): return (file.capture.source,[(file.capture.table,file.capture.front)])
        case .stream(let file,_,_,let saved):
            guard let saved,saved.report==file.report else {return nil}
            return (file.report.origin,[(saved.plan.table,saved.plan.front)])
        case .duo(let pair,_,_,_,let saved):
            guard let saved,StreamLevels.Evidence.matches(saved,pair:pair) else {return nil}
            return (pair.index.origin,saved.map {($0.plan.table,$0.plan.front)})
        case .short, .long: return nil
        }
    }

    var clockProfiles:[TomicProfile] {
        switch self {
        case .stream(let file,_,_,let saved):
            guard let saved,saved.report==file.report else {return []}
            return [saved.profile]
        case .duo(let pair,_,_,_,let saved):
            guard let saved,StreamLevels.Evidence.matches(saved,pair:pair) else {return []}
            return saved.map { $0.profile }
        default:break
        }
        guard let checks=recordedChecks else {return []}
        return checks.items.compactMap { table,_ in
            TomicProfile(table,card:table.card,registryID:table.registryID,use:.edgeArchive)
        }
    }

    struct RecordedFronts: Encodable, Equatable {
        let origin:String
        let cards:[FrontDiagnostics]
    }
    var recordedFronts:RecordedFronts? {
        guard let checks=recordedChecks else {return nil}
        let profiles=clockProfiles
        guard profiles.count==checks.items.count else {return nil}
        var result=[FrontDiagnostics]()
        for (i,item) in checks.items.enumerated() {
            guard let detail=FrontDiagnostics(item.1,profile:profiles[i]) else {return nil}
            result.append(detail)
        }
        guard result.count==1 || result.map(\.card)==["A","B"] else {return nil}
        return RecordedFronts(origin:provenance?.displayOrigin ?? checks.origin,cards:result)
    }

    static func frontDetail(at url:URL) throws -> RecordedFronts {
        guard ["pxjoint","pxedge","pxburst","pxfast","pxinput","pxpassive","pxmanual","pxreturn","pxstream","pxduo"]
                .contains(url.pathExtension.lowercased()),
              let checks=try open(url).recordedFronts else {throw invalid}
        return checks
    }

    /// Derive the hint only from the immutable, verified table in this
    /// recording. A new connection or a changed editor cannot affect it.
    var edgeTiming: PXIeTomicTiming? {
        let table: CalibrationReport, use: CalibrationReport.Use
        let input, divisor: Int
        let rising:Bool
        switch self {
        case .joint(let file,_):
            table=file.header.source.a.table
            use = .fastArchive(fixture:file.header.source.source=="fixture")
            guard let t=file.checks.trigger else {return nil}
            input=t.input
            rising=t.rising
            divisor=1
        case .input(let file,_):
            guard let trigger=file.source.choice else {return nil}
            table=file.source.table
            use = .fastArchive(fixture:false)
            input=trigger.input
            rising=trigger.rising
            divisor=1
        case .burst(let file,_):
            table=file.source.table
            use = .fastArchive(fixture:false)
            input=file.source.trigger.input
            rising=file.source.trigger.rising
            divisor=1
        case .fast(let file,_):
            table=file.source.table
            use = .fastArchive(fixture:file.source.source=="fixture")
            input=file.source.input
            rising=file.source.rising
            divisor=1
        case .edge(let file,_):
            table=file.capture.table
            use = .edgeArchive
            input=file.capture.input
            rising=file.capture.trigger.rising
            divisor=1250
        default: return nil
        }
        // Full-rate and short records can carry a source and polarity.
        return TomicProfile(table,card:table.card,registryID:table.registryID,use:use)?
            .timing(input:input,rising:rising,divisor:divisor)
    }

    // Only the un-divided long-record formats have evidence for
    // 01 / 23 adjacency. Short and decimated paths use other layouts.
    var supportsPairs: Bool {
        switch self {
        case .long, .fast, .burst, .joint, .passive, .input, .manual, .returnStep: return true
        case .short, .edge, .stream, .duo: return false
        }
    }

    /// Only the comparator source has a calibrated fine field. Keep the
    /// shared A+B view on the two reference groups, even when A has TDC.
    var analogReading: AnalogTiming.Reading? {
        let list:[AnalogTiming?], slot:Int
        switch self {
        case .edge(let f,let i): list=f.windows.map(\.timing); slot=i
        case .burst(let f,let i): list=f.records.map(\.timing); slot=i
        case .fast(let f,let i): list=f.records.map(\.timing); slot=i
        case .passive(let f,let i): list=f.records.map(\.timing); slot=i
        case .input(let f,let i): list=f.records.map(\.timing); slot=i
        case .joint(let f,let i): list=f.checks.recordsA.map(\.timing); slot=i
        default:return nil
        }
        guard let result=AnalogTiming.readings(list),result.indices.contains(slot) else {return nil}
        return result[slot]
    }

    /// Frame indices are local to the requested page. Cursor A marks the
    /// displayed value at or just before the estimate, B the next value.
    struct EdgeFocus:Equatable {
        let a,b:Int
        let visible:Range<Int>
    }
    func edgeFocus(in frame:ScopeFrame,page:Int)->EdgeFocus? {
        let info=frame.metadata.details
        guard supportsPairs,page==focus,let r=analogReading,let estimate=r.pairEstimate,
              r.slot==frame.metadata.record,info["tdcCard"] != nil,
              info["tdcGroupNumerator"]==String(r.point.groupNumerator),
              info["tdcGroupDenominator"]==String(r.point.groupDenominator),
              let inRecord=estimate.sampleInRecord(pretriggerGroups:pretriggerGroups),
              info["tdcSampleInRecord"]==String(inRecord) else {return nil}
        let pairs=info["layout"]=="candidate01_23"
        let width=pairs ? 2:1
        let a=(pairs ? inRecord:pretriggerGroups)-frame.first
        guard a>=0,a+1<frame.count,
              info["referenceIndex"]==String(pretriggerGroups*width-frame.first),
              !pairs || (info["orderVerified"]=="false" && info["tdcSampleIndex"]==String(a))
        else {return nil}
        let count=min(frame.count,128*width)
        let start=max(0,min(frame.count-count,a+1-count/2))
        return EdgeFocus(a:a,b:a+1,visible:start..<(start+count))
    }

    /// The first candidate sample in the original reference group.
    /// This is independent of the optional fractional comparator estimate.
    func bufferReference(in frame:ScopeFrame,page:Int) -> Int? {
        let info=frame.metadata.details
        guard supportsPairs,page==focus,info["page"]==String(page),
              frame.channels==ScopeFrame.pairNames || frame.channels==ScopeFrame.jointPairs,
              frame.intervalS==1.0/2.5e9,info["divisor"]=="1",info["timingMode"]=="nominal",
              info["layout"]=="candidate01_23",info["orderVerified"]=="false",
              info["samplesPerGroup"]=="2",info["referenceIndexMeaning"]=="firstSampleOfGroup",
              info["timeOrigin"]=="referenceGroup" || info["timeOrigin"]=="analogTDC",
              info["timebaseVerified"]=="false",info["window"]==nil,
              let index=Int(info["referenceIndex"] ?? ""),index>=0,index<frame.count,
              frame.first>=0,frame.first<=2*pretriggerGroups,index==2*pretriggerGroups-frame.first
        else {return nil}
        return index
    }

    var supportsTDCOrigin:Bool {
        if case .joint=self {return false}
        return analogReading != nil
    }

    var supportsNominalClock: Bool {
        if case .short(let w) = self { return w.version>=56 && w.position?.divisor==1 }
        return true
    }

    // The optional scale belongs to the files inspected on open. Switching
    // pages or members never looks up the currently installed driver.
    static func pairedRecording(_ pair:DuoRecording,direct:Bool=false) throws -> Self {
        guard let saved=try? StreamLevels.Evidence.pair(pair) else {
            if direct && pair.index.fronts != nil {throw StreamFrontPlan.invalid}
            return .duo(pair,0)
        }
        if pair.a.report.sharedStart?.stepped==true {
            return .duo(pair,0,nil,try? StreamStartLevels.internalStart(pair,evidence:saved),saved)
        }
        return .duo(pair,0,try? StreamLevels.both(pair,evidence:saved),nil,saved)
    }

    /// Reopen a disk recording. An in-memory stream instead owns the
    /// immutable frames and front-end evidence checked at close. Rebuild
    /// reports from those images, without interpreting RAM URLs as paths.
    static func recheckStream(_ item:SD200Recording) throws -> SD200Recording {
        if item.file.isFileURL {
            guard item.streamFile?.image==nil else {throw SD200Recording.invalid}
            return try SD200Recording.open(item.file)
        }
        let folder=item.file.deletingLastPathComponent()
        guard let id=UUID(uuidString:folder.lastPathComponent),folder==StreamMemory(id:id).folder
        else {throw SD200Recording.invalid}
        func verify(_ file:RingFile,paired:Bool) throws -> RingFile {
            guard let image=file.image,file.url==folder.appendingPathComponent(file.report.card+".pxstream"),
                  (file.report.pairedArm != nil)==paired,
                  (file.report.front != nil)==(image.front != nil) else {throw SD200Recording.invalid}
            try Task.checkCancellation()
            let checked=try RingFile(verify:file.url,image:image)
            guard checked.report==file.report else {throw SD200Recording.invalid}
            return checked
        }
        switch item {
        case .stream(let file,_,_,let prior):
            let result=try SD200Recording.streamRecording(verify(file,paired:false),direct:true)
            guard case .stream(_,_,_,let saved)=result,prior?.digest==saved?.digest
            else {throw SD200Recording.invalid}
            return result
        case .duo(let pair,let selection,_,_,let prior):
            guard (0...1).contains(selection),pair.url==folder.appendingPathComponent(DuoRecording.filename)
            else {throw SD200Recording.invalid}
            let a=try verify(pair.a,paired:true),b=try verify(pair.b,paired:true)
            let index=try DuoRecording.build(a,b)
            guard index==pair.index else {throw SD200Recording.invalid}
            let rebuilt=DuoRecording(url:pair.url,index:index,a:a,b:b)
            let result=try SD200Recording.pairedRecording(rebuilt,direct:true)
            guard case .duo(_,_,_,_,let saved)=result,prior?.map(\.digest)==saved?.map(\.digest)
            else {throw SD200Recording.invalid}
            return result
        default:throw SD200Recording.invalid
        }
    }

    static func streamRecording(_ file:RingFile,direct:Bool=false) throws -> Self {
        let r=file.report
        let folder=file.url.deletingLastPathComponent()
        let passive=r.probeVersion>=211 && r.stimulus?.passive==true
        let saved:StreamLevels.Evidence
        do {saved=try StreamLevels.Evidence(file)}
        catch {
            if direct && (passive || (file.image != nil && r.front != nil)) {throw error}
            return .stream(file)
        }
        if passive && r.seconds != 20 {
            let t=direct ? try StreamStartLevels.load(r,folder:folder,evidence:saved):
                try? StreamStartLevels.load(r,folder:folder,evidence:saved)
            return .stream(file,nil,t,saved)
        }
        // A new gated capture must validate its saved plan. Raw replay
        // remains available when a recording has no verified ADC layout.
        let v=direct && passive ? try StreamLevels(file,evidence:saved):try? StreamLevels(file,evidence:saved)
        return .stream(file,v,nil,saved)
    }

    var streamStart:StreamStartLevels? {
        if case .duo(let pair,_,let estimates,let trigger,_)=self,let start=trigger ?? estimates?.first?.start,
           start.matches(pair.a.report) {return start}
        guard case .stream(_,let values,let thresholds,_)=self else {return nil}
        return values?.start ?? thresholds
    }

    var streamLevels:StreamLevels? {
        guard let file=streamFile,file.report.hasPairedColumns else {return nil}
        switch self {
        case .stream(_,let levels,_,_):return levels
        case .duo(_,let i,let values,_,_):
            guard let values,values.count==2,values.indices.contains(i) else {return nil}
            return values[i]
        default:return nil
        }
    }
    /// Only the internal analog ramp has well-defined before/after
    /// plateaus. A receiver with an independent offset has no ramp.
    var internalStep:FullEdgeReadout? {
        switch self {
        case .burst(let f,let i):return f.edges.indices.contains(i) ? f.edges[i]:nil
        case .fast(let f,let i):return f.edges.indices.contains(i) ? f.edges[i]:nil
        case .joint(let f,let i):
            guard !f.header.source.fixedInput,f.edges.indices.contains(i) else {return nil}
            return f.edges[i]
        default:return nil
        }
    }

    struct StepMark:Equatable {
        enum Kind {case start,half,threshold,finish}
        let kind:Kind
        let column:Int
        let channel:String
        let index,code:Double
        // Each ADC column is compared in groups. Do not assign a 400 ps
        // phase to any core when reporting the difference with the TDC.
        let relativeGroups:Double
    }

    func stepMarks(in frame:ScopeFrame)->[StepMark] {
        guard let time=analogReading,let guide=hardwareGuide(in:frame),frame.unit=="code",
              guide.band==nil,guide.fraction(in:0..<frame.count) != nil else {return []}
        let pairs=frame.metadata.details["layout"]=="candidate01_23"
        let width=pairs ? 2:1
        let step:FullEdgeReadout
        let reference:Int
        let divided:Bool
        if case .edge(let file,let i)=self {
            guard !pairs,time.point.divisor==1250,file.steps.indices.contains(i),frame.count==2048,
                  frame.first==0,frame.metadata.details["window"]==nil else {return []}
            step=file.steps[i]
            divided=true
            reference=1024
        } else {
            let span=FullEdgeReadout.stepWindow
            guard let full=internalStep,time.point.divisor==1,frame.metadata.details["window"]=="internalStep",
                  frame.count==span.count*width,frame.first==span.lowerBound*width else {return []}
            step=full
            divided=false
            reference=pretriggerGroups-span.lowerBound
        }
        guard frame.metadata.details["activeThresholdCodes"]==String(step.activeCode) else {return []}
        var marks=[StepMark]()
        for lane in step.lanes {
            let column=lane.column
            let input=divided ? column%2:column/2
            guard (0...3).contains(column),guide.input.last.map(String.init)==String(input) else {return []}
            let name=frame.channels[pairs ? column/2:column]
            func add(_ kind:StepMark.Kind,_ distance:Double?,_ code:Double) {
                guard let distance,distance.isFinite,code.isFinite,
                      code >= -512, code <= 511 else {return}
                let group=Double(reference)+distance
                let sub=pairs ? column%2:0
                let position=group*Double(width)+Double(sub)
                guard position>=0,position<=Double(frame.count-1) else {return}
                marks.append(StepMark(kind:kind,column:column,channel:name,index:position,code:code,
                                      relativeGroups:distance-time.point.groupFraction))
            }
            add(.start,lane.startGroups,lane.before+lane.delta*0.1)
            add(.half,lane.halfGroups,lane.before+lane.delta*0.5)
            add(.threshold,lane.levelGroups,step.activeCode)
            add(.finish,lane.finishGroups,lane.before+lane.delta*0.9)
        }
        return marks
    }

    var hasScale:Bool {
        if case .joint(let f,_)=self {return f.pairedLevels != nil}
        return fixedLevels != nil || streamLevels != nil
    }

    var fixedLevels:CenteredLevels? {
        switch self {
        case .passive(let f,_): return f.levels
        case .input(let f,_): return f.levels
        case .manual(let f,_): return f.levels
        default: return nil
        }
    }

    /// Pool each proven stream pair without choosing a sample order.
    var supportsStreamMean: Bool {
        guard let file=streamFile else { return false }
        return file.report.hasPairedColumns
    }

    /// A verified input pair has two words per retained group. NI's
    /// normal reader supplies the candidate order. DC steps cannot time
    /// the two converters within a group, so no phase correction is made.
    var supportsStreamPairs:Bool {
        guard let r=streamFile?.report else {return false}
        return r.hasPairedColumns && ScopeFrame.streamDivisors.contains(r.divisor)
    }

    static func streamPairCSV(_ url:URL, arguments:[String]) throws -> Data {
        guard ["pxstream","pxduo"].contains(url.pathExtension),
              arguments.count==3 || (arguments.count==4 && arguments[3]=="--fixture"),
              ["A","B"].contains(arguments[0]), let page=Int(arguments[1]), page>=1, String(page)==arguments[1],
              ["codes","nominal","mv","nominal-mv"].contains(arguments[2]) else {throw invalid}
        let item=try open(url).selecting(arguments[0])
        guard let file=item.streamFile, file.report.card==arguments[0],item.supportsStreamPairs,
              (file.report.origin=="fixture")==(arguments.count==4) else {throw invalid}
        let frame=try item.frame(page:page,nominalClock:arguments[2].hasPrefix("nominal"),
                                 estimateMV:arguments[2].hasSuffix("mv"),streamPairs:true)
        return frame.csv()
    }

    private func streamPairFrame(columns:[[Int16]],scaled:[[Double]]?,start:Int,groups:Int,
                                 format:String,origin:String,unit:String,source:String,period:Double?,
                                 details:[String:String]) throws -> ScopeFrame {
        guard supportsStreamPairs,let r=streamFile?.report,let n=columns.first?.count,n>0,
              columns.count==4, columns.allSatisfy({$0.count==n}),
              start>=0,groups>=n,start<=groups-n,groups<=Int.max/2,
              groups==r.groups, details["sha256"]==r.sha256,details["card"]==r.card,
              details["divisor"]==String(r.divisor),details["streamInputLayout"] != "unknown",
              details["sharedTrigger"]==String(r.sharedStart != nil)
        else {throw Self.invalid}
        if let scaled {
            guard scaled.count==4,scaled.allSatisfy({$0.count==n}) else {throw Self.invalid}
        }
        let labels=ScopeFrame.streamPairLabels(r.divisor)
        var samples=[String:[Double]]()
        for (i,label) in labels.enumerated() {
            var data=[Double]()
            data.reserveCapacity(2*n)
            for j in 0..<n {
                data.append(scaled?[i][j] ?? Double(columns[i][j]))
                data.append(scaled?[i+2][j] ?? Double(columns[i+2][j]))
            }
            samples[label]=data
        }
        var info=details
        ScopeFrame.describeStreamPairs(r.divisor,in:&info)
        info["sourceEncoding"]="signed10"
        info["digestScope"]="rawDMA"
        info["sourceGroups"]=String(groups)
        info["streamFirstGroup"]=String(start)
        info["streamLastGroup"]=String(start+n-1)
        if origin=="fixture" {info["simulated"]="true"}
        let metadata=ScopeFrame.Metadata(format:format,origin:origin,totalSamples:2*groups,details:info)
        return try ScopeFrame(channels:labels,values:samples,unit:unit,
                              startS:period.map{Double(start)*$0},intervalS:period.map{$0/2},
                              source:source+" · Pair02/13",first:2*start,metadata:metadata)
    }

    private func meanFrame(_ width:Int, columns:[[Int16]], scaled:[[Double]]?, start:Int, groups:Int,
                           format:String, origin:String, unit:String, source:String, period:Double?,
                           details:[String:String]) throws -> ScopeFrame {
        guard supportsStreamMean, let rate=streamFile?.report.divisor, ScopeFrame.streamMeanWidths.contains(width),
              let n=columns.first?.count, columns.count==4, n>0, n%width==0, start%width==0,
              groups%width==0, columns.allSatisfy({$0.count==n}),
              details["divisor"]==String(rate),
              details["sharedTrigger"]==String(streamFile?.report.sharedStart != nil) else { throw Self.invalid }
        let labels=ScopeFrame.streamMeanLabels(width,divisor:rate)
        var info=details
        ScopeFrame.describeStreamMean(width,divisor:rate,in:&info)
        info["digestScope"]="rawDMA"
        info["sourceEncoding"]="signed10"
        if scaled == nil { info["encoding"]="mean-signed10" }
        info["sourceGroups"]=String(groups)
        info["streamMeanStartGroup"]=String(start)
        info["streamMeanEndGroup"]=String(start+n-1)
        if origin=="fixture" { info["simulated"]="true" }
        let count=n/width
        var averages=[String:[Double]]()
        let divisor=Double(2*width)
        // The two lanes use the same input scale. Average the already
        // converted values to preserve the scale and offset of this file.
        for i in 0...1 {
            var values=[Double]()
            values.reserveCapacity(count)
            if let scaled {
                guard scaled.count==4, scaled[i].count==n, scaled[i+2].count==n else {throw Self.invalid}
                let a=scaled[i], b=scaled[i+2]
                for first in stride(from:0,to:n,by:width) {
                    var sum=0.0
                    for j in first..<(first+width) {sum += a[j]+b[j]}
                    values.append(sum/divisor)
                }
            } else {
                let a=columns[i], b=columns[i+2]
                for first in stride(from:0,to:n,by:width) {
                    var sum=0
                    for j in first..<(first+width) {sum += Int(a[j])+Int(b[j])}
                    values.append(Double(sum)/divisor)
                }
            }
            averages[labels[i]]=values
        }
        // Ring pages consist of complete 3840-group transfers. Use the
        // center of the included nominal group positions, not the DMA time.
        let t=period.map { (Double(start)+Double(width-1)/2) * $0 }
        let dt=period.map { Double(width)*$0 }
        if period != nil { info["timeOrigin"]="firstRetainedGroup"; info["binTime"]="meanGroupPosition" }
        let meta=ScopeFrame.Metadata(format:format,origin:origin,totalSamples:groups/width,details:info)
        return try ScopeFrame(channels:labels,values:averages,unit:unit,startS:t,intervalS:dt,
                              source:source+" · "+L("Mean · {0} groups",width),first:start/width,metadata:meta)
    }

    func frame(page: Int, previewPairs: Bool = false, nominalClock: Bool = false,
               estimateMV: Bool = false, tdcOrigin: Bool = false, stepView:Bool=false,
               streamMean:Int=0,streamPairs:Bool=false) throws -> ScopeFrame {
        guard !streamPairs || (supportsStreamPairs && streamMean==0 && !previewPairs && !tdcOrigin && !stepView)
        else {throw Self.invalid}
        guard streamMean==0 || (supportsStreamMean && ScopeFrame.streamMeanWidths.contains(streamMean) &&
                                 !previewPairs && !tdcOrigin && !stepView) else {throw Self.invalid}
        guard !stepView || (internalStep != nil && page==focus && !estimateMV) else {throw Self.invalid}
        guard !tdcOrigin || (nominalClock && supportsTDCOrigin),
              !previewPairs || supportsPairs, !nominalClock || supportsNominalClock,
              !estimateMV || hasScale else { throw Self.invalid }
        guard (1...pages).contains(page) else { throw Self.invalid }
        let columns: [[Int16]]
        let groups, start, record, records, version: Int
        let digest, format, origin: String
        var info = ["unit": "signed10", "card": String(section.prefix(1)),
                    "physicalChannelsVerified": "false", "timebaseVerified": "false",
                    "calibrated": "false", "page": String(page), "pages": String(pages)]
        func centered(_ trigger:SenseChoice?,_ card:String,_ front:AnalogReport,
                      _ event:FullAnalogRecord,_ start:Int,_ version:Int,
                      _ levels:CenteredLevels?,_ index:Int) throws {
            guard let levels,levels.slots.indices.contains(index),
                  levels.slots[index].referenceGroup==event.first+event.origin.before,
                  levels.tableSHA256==front.tableSHA256 else {throw Self.invalid}
            info["levelEstimate"]="fixedOffsetTable"
            info["voltageVerified"]="false"
            if let comparator=levels.comparator {
                info["sampledEdgeRadiusGroups"]=String(levels.searchRadius)
                info["tableEdgeMV"]=String(comparator.activeMV)
                info["tableRearmMV"]=String(comparator.rearmMV)
                info["tableHysteresisMV"]=String(comparator.highMV-comparator.lowMV)
                info["requestedHysteresisMV"]=comparator.requestedHysteresisMV.map {String($0)}
            }
            for lane in levels.slots[index].lanes {
                let n=String(lane.column),scale=levels.scales[lane.input]
                info["tableMVPerCodeL"+n]=String(scale.mvPerCode)
                info["tableZeroMVL"+n]=String(scale.zeroMV)
                info["recordMeanMVL"+n]=String(lane.meanMV)
                info["recordRMSMVL"+n]=String(lane.rmsMV)
                info["recordPeakToPeakMVL"+n]=String(lane.peakToPeakMV)
                info["recordRailCountL"+n]=String(lane.atMinRail+lane.atMaxRail)
                info["sampledCrossingsL"+n]=lane.crossings.map(String.init)
                info["nearestCrossingGroupsL"+n]=lane.closestCrossingGroups.map(String.init)
            }
            info["sharedTrigger"]="false"
            if let trigger {
                info["analogEdge"]=trigger.rising ? "rising":"falling"
                info["triggerInput"]=card+String(trigger.input)
                info["triggerLevelMV"]=trigger.levelText
                info["triggerChoice"]=String(trigger.key)
            } else {
                guard levels.comparator==nil && event.tdcWord==0 else {throw Self.invalid}
                info["referenceSource"]="localCommand"
            }
            info["requestedRangeMV"]=String(levels.rangeMV)
            info["requestedBandwidthMHz"]=front.bandMHz.map(String.init)
            if let trigger {
                let position=trigger.held
                guard let preset=front.preset,position.coupling==(levels.coupling ?? ["DC","DC"]),
                      trigger.splitPreset==(preset.split ? preset:nil),
                      trigger.rangeMV==preset.range(trigger.input),
                      (levels.rangesMV ?? [levels.rangeMV,levels.rangeMV])==[preset.rangeMV,preset.range1MV],
                      (levels.bandsMHz ?? [levels.bandMHz,levels.bandMHz])==[preset.bandMHz,preset.band1MHz]
                else {throw Self.invalid}
                let bands=(0...1).map {position.bandwidthMHz(preset.band($0))[$0]}
                guard (levels.impedanceOhms ?? [1000000,1000000])==position.impedanceOhms,
                      (levels.bandwidthMHz ?? [preset.bandMHz,preset.bandMHz])==bands else {throw Self.invalid}
                if preset.split {
                    info["requestedRangeMV"]=String(trigger.rangeMV)
                    info["requestedBandwidthMHz"]=String(bands[trigger.input])
                } else if position.loadMask != 0 {
                    info["preflightBandwidthMHz"]=String(preset.bandMHz)
                    info["requestedBandwidthMHz"]=bands[0]==bands[1] ? String(bands[0]):nil
                }
                for i in 0...1 {
                    info["requestedRangeMV"+String(i)]=String(preset.range(i))
                    info["preflightBandwidthMHz"+String(i)]=String(preset.band(i))
                    if !position.centered {
                        let request=position.offsetMV(i,rangeMV:preset.range(i))
                        guard levels.requestedOffsetMV?[i]==request else {throw Self.invalid}
                        info["requestedOffsetMV"+String(i)]=String(request)
                    }
                    info["coupling"+String(i)]=position.coupling[i]
                    info["requestedBandwidthMHz"+String(i)]=String(bands[i])
                    info["requestedImpedanceOhms"+String(i)]=String(position.impedanceOhms[i])
                    info["appliedOffsetDAC"+String(i)]=String(levels.scales[i].offsetDAC)
                }
            }
            info["tableSHA256"]=front.tableSHA256
            info["firstBoardGroup"]=String(event.first+start)
            info["referenceGroup"]=String(event.first+event.origin.before)
            info["referenceIndex"]=String(event.origin.before-start)
            info["referenceTicks"]=String(event.reference)
            info["divisor"]="1"
        }
        switch self {
        case .joint(let file,let i):
            let item=try file.displayPage(page,slot:i,stepView:stepView)
            let header=file.header.source, source=file.checks
            let a=source.recordsA[i],b=source.recordsB[i]
            guard a.origin==b.origin,a.origin.before==pretriggerGroups else {throw Self.invalid}
            columns=item.columns
            groups=FullAnalogRecord.groups
            start=item.first
            record=i+1
            records=header.slots
            version=header.a.table.version
            digest=file.fileSHA256
            format=file.format
            origin=header.source
            info["card"]="AB"
            info["sharedTrigger"]="true"
            info["simulated"]=String(header.source=="fixture")
            info["triggerLine"]="PXI_Trig0"
            guard let trigger=source.trigger else {throw Self.invalid}
            info["triggerInput"]="A"+String(trigger.input)
            info["analogEdge"]=trigger.rising ? "rising":"falling"
            info["triggerLevelMV"]=SenseChoice.text(mv:trigger.levelMV)
            guard let sourcePreset=header.a.front.preset else {throw Self.invalid}
            info["requestedRangeMV"]=String(sourcePreset.range(trigger.input))
            info["requestedBandwidthMHz"]=String(sourcePreset.band(trigger.input))
            info["referenceIndex"]=String(pretriggerGroups-start)
            info["pretriggerGroups"]=String(pretriggerGroups)
            info["intervalDeltaTicks"]=String(source.deltaTicks)
            if header.slots>=4 {
                // The fixed-input branch below derives the active band from the per-input tables.
                if source.choice==nil {
                    guard header.sharedBurst,let selected=source.burstTrigger else {throw Self.invalid}
                    info["triggerChoice"]=String(selected.key)
                    info["inputSource"]="internalStep"
                }
                info["referenceSource"]="hardwareEdge"
                info["armCount"]="1"
                info["intervalFirst"]="1"
                info["intervalLast"]=String(header.slots)
                for row in source.spacings {
                    let key=String(row.first)+"_"+String(row.last)
                    info["intervalA"+key]=String(row.ticksA)
                    info["intervalB"+key]=String(row.ticksB)
                    info["intervalDelta"+key]=String(row.deltaTicks)
                }
            }
            if let limit=source.input?.deadline,limit != .standard {
                info["edgeWaitLimitUS"]=String(limit.us)
                info["edgePollIntervalUS"]=String(limit.period)
            }
            if let hold=source.input?.holdoff,hold != .off {
                info["holdoffSource"]="A"
                info["holdoffTicks"]=String(hold.ticks)
                info["holdoffUS"]=String(hold.us)
            }
            info["relativeDelayVerified"]="false"
            info["digestScope"]="twoCardFile"
            info["divisor"]="1"
            info["tdcCard"]="A"
            for (idx,c) in [header.a,header.b].enumerated() {
                let event=idx==0 ? a:b, key=c.table.card
                let applied=idx==0 || version>=127
                info["appliedFront"+key]=String(applied)
                if applied {
                    guard let preset=c.front.preset else {throw Self.invalid}
                    info["requestedRangeMV"+key]=preset.split ? nil:String(preset.rangeMV)
                    info["requestedBandwidthMHz"+key]=String(preset.bandMHz)
                }
                if let fixed=source.choice {
                    guard let pair=file.pairedLevels,let preset=c.front.preset else {throw Self.invalid}
                    guard let listener=header.listenerPosition else {throw Self.invalid}
                    let levels=pair[idx],pos=idx==0 ? fixed.held:listener
                    let bands=(0...1).map {pos.bandwidthMHz(preset.band($0))[$0]}
                    guard levels.card==key,levels.origin==origin,levels.version==version,
                          levels.tableSHA256==c.front.tableSHA256,levels.rangeMV==preset.rangeMV,
                          (levels.rangesMV ?? [levels.rangeMV,levels.rangeMV])==[preset.rangeMV,preset.range1MV],
                          (levels.bandsMHz ?? [levels.bandMHz,levels.bandMHz])==[preset.bandMHz,preset.band1MHz],
                          levels.slots[i].referenceGroup==event.first+pretriggerGroups,
                          levels.slots[i].dataSHA256==file.header.summaries[idx].dataSHA256[i],
                          (levels.coupling ?? ["DC","DC"])==pos.coupling,
                          (levels.impedanceOhms ?? [1000000,1000000])==pos.impedanceOhms,
                          (levels.bandwidthMHz ?? [preset.bandMHz,preset.bandMHz])==bands else {throw Self.invalid}
                    if idx==0 {
                        guard let comparator=levels.comparator else {throw Self.invalid}
                        info["triggerChoice"]=String(fixed.key)
                        info["inputSource"]="sharedAnalogInput"
                        info["referenceSource"]="hardwareEdge"
                        info["sampledEdgeRadiusGroups"]=String(levels.searchRadius)
                        info["tableEdgeMV"]=String(comparator.activeMV)
                        info["tableRearmMV"]=String(comparator.rearmMV)
                        info["tableHysteresisMV"]=String(comparator.highMV-comparator.lowMV)
                        info["requestedHysteresisMV"]=comparator.requestedHysteresisMV.map {String($0)}
                        info["requestedBandwidthMHz"]=String(bands[fixed.input])
                        info["levelEstimate"]="fixedOffsetTable"
                        info["voltageVerified"]="false"
                    } else if levels.comparator != nil {throw Self.invalid}
                    info["preflightBandwidthMHz"+key]=preset.split ? nil:String(preset.bandMHz)
                    info["requestedBandwidthMHz"+key]=bands[0]==bands[1] ? String(bands[0]):nil
                    for slot in 0...1 {
                        let channel=key+String(slot)
                        info["requestedRangeMV"+channel]=String(preset.range(slot))
                        info["preflightBandwidthMHz"+channel]=String(preset.band(slot))
                        if !pos.centered {
                            let request=pos.offsetMV(slot,rangeMV:preset.range(slot))
                            guard levels.requestedOffsetMV?[slot]==request else {throw Self.invalid}
                            info["requestedOffsetMV"+channel]=String(request)
                        }
                        info["coupling"+channel]=pos.coupling[slot]
                        info["requestedBandwidthMHz"+channel]=String(bands[slot])
                        info["requestedImpedanceOhms"+channel]=String(pos.impedanceOhms[slot])
                        info["appliedOffsetDAC"+channel]=String(levels.scales[slot].offsetDAC)
                    }
                    for lane in levels.slots[i].lanes {
                        let suffix=key+"L"+String(lane.column),scale=levels.scales[lane.input]
                        info["tableMVPerCode"+suffix]=String(scale.mvPerCode)
                        info["tableZeroMV"+suffix]=String(scale.zeroMV)
                        info["recordMeanMV"+suffix]=String(lane.meanMV)
                        info["recordRMSMV"+suffix]=String(lane.rmsMV)
                        info["recordRailCount"+suffix]=String(lane.atMinRail+lane.atMaxRail)
                        info["nearestCrossingGroups"+suffix]=lane.closestCrossingGroups.map(String.init)
                    }
                }
                if idx==1 && applied {
                    let front=header.stepLayout?.front ?? 80
                    info["listenerSetupUS"]=String(c.words[front+5]&0xffffffff)
                    info["listenerReleaseUS"]=String(c.words[front+5]>>32)
                    info["listenerIdleChecks"]=String(c.words[front+6]>>32)
                }
                info["registryID"+key]=c.table.registryID
                info["firstBoardGroup"+key]=String(event.first+start)
                info["referenceGroup"+key]=String(event.first+pretriggerGroups)
                info["referenceTicks"+key]=String(event.reference)
                info["tableSHA256"+key]=c.front.tableSHA256
                info["dataSHA256"+key]=file.header.summaries[idx].dataSHA256[i]
                if c.trim != nil { info["adcTrimReadback"+key]="4/4" }
            }
            file.edges[i]?.publish(&info)
        case .passive(let file,let i):
            let item=try file.displayPage(page,slot:i),header=file.source,event=file.records[i]
            guard let trigger=header.choice,header.source=="fixture" else { throw Self.invalid }
            columns=item.columns
            groups=FullAnalogRecord.groups
            start=item.first
            record=i+1
            records=2
            version=header.table.version
            digest=file.report.dataSHA256[i]
            format=PassiveFile.marker
            origin=header.source
            info["simulated"]="true"
            info["inputSource"]="modelPulse"
            try centered(trigger,header.card,header.front,event,item.first,header.table.version,file.levels,i)
        case .input(let file,let i):
            let item=try file.displayPage(page,slot:i),header=file.source,event=file.records[i]
            guard let trigger=header.choice,header.source=="directDMA",
                  let wait=header.receipt.first.flatMap(InputWait.init(marker:)) else { throw Self.invalid }
            if wait.deadline != .standard {
                info["edgeWaitLimitUS"]=String(wait.deadline.us)
                info["edgePollIntervalUS"]=String(wait.deadline.period)
            }
            columns=item.columns
            groups=FullAnalogRecord.groups
            start=item.first
            record=i+1
            records=file.records.count
            version=header.table.version
            digest=file.report.dataSHA256[i]
            format=InputFile.marker
            info["recordsPerArm"]=String(records)
            info["pretriggerGroups"]=String(event.origin.before)
            info["slotSpanBytes"]=String(event.depth.span)
            if i>0 {info["referenceIntervalTicks"]=String(event.reference-file.records[i-1].reference)}
            origin=header.source
            info["simulated"]="false"
            info["inputSource"]=trigger.held.centered ? "centered":"positionedAnalogInput"
            info["registryID"]=header.table.registryID
            info["adcTrimReadback"]="4/4"
            try centered(trigger,header.card,header.front,event,item.first,header.table.version,file.levels,i)
        case .returnStep(let file,let i):
            let item=try file.displayPage(page,slot:i),header=file.source.local,event=file.records[i]
            guard let data=file.returnResponse,header.source=="directDMA",event.tdcWord==0 else {throw Self.invalid}
            columns=item.columns
            groups=FullAnalogRecord.groups
            start=item.first
            record=i+1
            records=2
            version=header.table.version
            digest=file.report.dataSHA256[i]
            format=ReturnFile.marker
            origin=header.source
            info["simulated"]="false"
            info["inputSource"]="biasReturn"
            info["referenceSource"]="localCommand"
            info["registryID"]=header.table.registryID
            info["sharedTrigger"]="false"
            info["voltageVerified"]="false"
            info["adcTrimReadback"]="4/4"
            info["requestedRangeMV"]="2000"
            info["requestedBandwidthMHz"]="20"
            info["tableSHA256"]=data.tableSHA256
            info["firstBoardGroup"]=String(event.first+start)
            info["referenceGroup"]=String(event.first+PXIeDepthPre)
            info["referenceIndex"]=String(PXIeDepthPre-start)
            info["referenceTicks"]=String(event.reference)
            info["divisor"]="1"
            info["biasInput"]=String(data.change.input)
            info["biasInitialDAC"]=String(data.change.initialDAC)
            info["biasFinalDAC"]=String(i==0 ? data.change.initialDAC:data.change.finalDAC)
            info["biasChange"]=String(i==1)
            if i==1 {info["biasLatchUS"]=String(data.change.latchUS)}
            for (lane,v) in data.slots[i].enumerated() {
                let suffix="L"+String(lane)
                info["deltaCodes"+suffix]=String(v.afterCodes-v.beforeCodes)
                info["offlineCrossings"+suffix]=v.crossings.map(String.init)
                info["firstOfflineCrossing"+suffix]=v.firstCrossing.map(String.init)
            }
        case .manual(let file,let i):
            let item=try file.displayPage(page,slot:i),header=file.source,event=file.records[i]
            guard header.source=="directDMA" else { throw Self.invalid }
            columns=item.columns
            groups=FullAnalogRecord.groups
            start=item.first
            record=i+1
            records=file.records.count
            version=header.table.version
            digest=file.report.dataSHA256[i]
            format=ManualFile.marker
            origin=header.source
            info["simulated"]="false"
            info["inputSource"]="fixedOffset"
            info["registryID"]=header.table.registryID
            info["adcTrimReadback"]="4/4"
            if records>2 {
                guard version>=182,header.captureRound==nil else {throw Self.invalid}
                info["triggerSource"]="localReference"
                info["referenceTicks"]=String(event.reference)
                if i>0 { info["referenceIntervalTicks"]=String(event.reference-file.records[i-1].reference) }
            } else if version>=133 {
                guard let round=header.captureRound else {throw Self.invalid}
                info["captureRound"]=String(round.number)
                info["previousReference"]=String(round.previousReference)
                info["initialRecords"]=String(round.initialRecords)
                if let rx=round.previousReceiver {info["previousReceiver"]=String(rx)}
            }
            try centered(nil,header.card,header.front,event,item.first,header.table.version,file.levels,i)
            guard let model=file.levels,let preset=header.front.preset,
                  let position=TomicPosition(local:Int(header.receipt[2]&0xffff_ffff),
                      preset:preset.field,version:version) else {throw Self.invalid}
            let bands=(0...1).map {position.bandwidthMHz(preset.band($0))[$0]}
            guard (model.impedanceOhms ?? [1000000,1000000])==position.impedanceOhms,
                  (model.bandwidthMHz ?? [preset.bandMHz,preset.bandMHz])==bands,
                  (model.rangesMV ?? [model.rangeMV,model.rangeMV])==[preset.range(0),preset.range(1)],
                  (model.bandsMHz ?? [model.bandMHz,model.bandMHz])==[preset.band(0),preset.band(1)] else {throw Self.invalid}
            if preset.split {info["requestedRangeMV"]=nil}
            if position.loadMask != 0 && !preset.split {info["preflightBandwidthMHz"]=String(preset.bandMHz)}
            info["requestedBandwidthMHz"]=bands[0]==bands[1] ? String(bands[0]):nil
            for j in 0..<2 {
                info["requestedRangeMV"+String(j)]=String(preset.range(j))
                info["preflightBandwidthMHz"+String(j)]=String(preset.band(j))
                info["requestedBandwidthMHz"+String(j)]=String(bands[j])
                info["requestedImpedanceOhms"+String(j)]=String(position.impedanceOhms[j])
                info["requestedVCAP"+String(j)]=String((header.receipt[3]>>(16*j))&65535)
                info["coupling"+String(j)]=position.coupling[j]
                info["requestedOffsetMV"+String(j)]=String(position.offsetMV(j,rangeMV:preset.range(j)))
                info["appliedOffsetDAC"+String(j)]=String(model.scales[j].offsetDAC)
            }
        case .burst(let file,let i):
            let item=try file.displayPage(page,slot:i,stepView:stepView), header=file.source, event=file.records[i]
            columns=item.columns
            groups=FullAnalogRecord.groups
            start=item.first
            record=i+1
            records=file.records.count
            version=header.table.version
            digest=file.report.dataSHA256[i]
            format=BurstFile.marker
            origin=header.source
            info["registryID"]=header.table.registryID
            info["sharedTrigger"]="false"
            info["analogEdge"]=header.trigger.rising ? "rising":"falling"
            info["triggerLevelMV"]=String(header.trigger.levelMV)
            info["triggerChoice"]=String(header.trigger.key)
            info["internalStimulus"]="offset"
            info["triggerSource"]="analogComparator"
            info["referenceCount"]=String(file.records.count)
            info["triggerPreset"]=String(header.trigger.levelMV)+"mV"
            info["programmedLowDAC"]=String(header.receipt[3]&65535)
            info["programmedHighDAC"]=String((header.receipt[3]>>16)&65535)
            info["triggerInput"]=header.card+String(header.trigger.input)
            info["requestedRangeMV"]=header.front.rangeMV.map(String.init)
            info["requestedBandwidthMHz"]=header.front.bandMHz.map(String.init)
            info["firstBoardGroup"]=String(event.first+start)
            info["referenceGroup"]=String(event.first+PXIeDepthPre)
            info["referenceIndex"]=String(PXIeDepthPre-start)
            info["referenceTicks"]=String(event.reference)
            info["divisor"]="1"
            info["tableSHA256"]=header.front.tableSHA256
            if let codes=header.front.compensationCodes { info["requestedVCAP"]=codes.map(String.init).joined(separator:",") }
            info["adcTrimReadback"]="4/4"
            file.edges[i]?.publish(&info)
            for column in 0..<4 {
                info["stepCodesColumn\(column)"]=String(Double(file.report.deltas[i][column])/4096)
            }
        case .fast(let file,let i):
            let item=try file.displayPage(page,slot:i,stepView:stepView), header=file.source, event=file.records[i]
            columns=item.columns
            groups=FullAnalogRecord.groups
            start=item.first
            record=i+1
            records=2
            version=header.table.version
            digest=file.report.dataSHA256[i]
            format=FullAnalogFile.marker
            origin=header.source
            info["registryID"]=header.table.registryID
            info["sharedTrigger"]="false"
            info["analogEdge"]=header.rising ? "rising":"falling"
            info["triggerLevelMV"]=String(header.trigger.levelMV)
            if let round=header.round {
                info["captureRound"]=String(round.number)
                info["previousReference"]=String(round.previousReference)
                info["initialRecords"]=String(round.initialRecords)
                if let rx=round.previousReceiver { info["previousReceiver"]=String(rx) }
            }
            if let key=header.edge.fullChoice?.key { info["triggerChoice"]=String(key) }
            info["triggerInput"]=header.card+String(header.input)
            info["requestedRangeMV"]=header.front.rangeMV.map(String.init)
            info["requestedBandwidthMHz"]=header.front.bandMHz.map(String.init)
            info["firstBoardGroup"]=String(event.first+start)
            info["referenceGroup"]=String(event.first+PXIeDepthPre)
            info["referenceIndex"]=String(PXIeDepthPre-start)
            info["referenceTicks"]=String(event.reference)
            info["divisor"]="1"
            info["tableSHA256"]=header.edge.tableSHA256
            if let codes=header.front.compensationCodes { info["requestedVCAP"]=codes.map(String.init).joined(separator:",") }
            if header.trim != nil { info["adcTrimReadback"]="4/4" }
            file.edges[i]?.publish(&info)
            for column in 0..<4 {
                info["stepCodesColumn\(column)"]=String(Double(file.report.deltas[i][column])/4096)
            }
        case .edge(let file,let i):
            let point=try file.window(i), capture=file.capture
            columns=point.columns
            groups=2048
            start=0
            record=i+1
            records=2
            version=capture.table.version
            digest=capture.waves[i].sha256
            format=capture.format
            origin=capture.source
            info["registryID"]=capture.registryID
            info["sharedTrigger"]="false"
            info["analogEdge"]=capture.trigger.rising ? "rising" : "falling"
            info["triggerLevelMV"]=String(capture.trigger.levelMV)
            if let choice=capture.edge.shortChoice {info["triggerChoice"]=String(choice.key)}
            info["triggerInput"]=capture.card+String(capture.input)
            info["requestedRangeMV"]=capture.front.rangeMV.map(String.init)
            info["requestedBandwidthMHz"]=capture.front.bandMHz.map(String.init)
            info["firstBoardGroup"]=String(point.first)
            info["referenceGroup"]=String(point.first+1024)
            info["referenceIndex"]="1024"
            info["referenceTicks"]=String(point.reference)
            info["divisor"]="1250"
            info["tableSHA256"]=capture.edge.tableSHA256
            if let codes=capture.front.compensationCodes { info["requestedVCAP"]=codes.map(String.init).joined(separator:",") }
            if capture.trim != nil { info["adcTrimReadback"]="4/4" }
            file.steps[i].publish(&info,divided:true)
            info["predictedStepCodes"]=String(point.expectedStep)
            info["stepAverageGroups"]=String(FullEdgeReadout.shortBlock)
        case .short(let w):
            guard let pos = w.position else { throw Self.invalid }
            columns = Playback.dma(w).codeTraces.map(\.data)
            start = 0
            groups = columns.first?.count ?? 0
            record = w.record
            records = w.available.contains(w.card + "2") ? 2 : 1
            version = w.version
            digest = w.sha256
            format = "SD200-short"
            let header = try Self.identity(w)
            origin = ["directDMA", "driverCache", "fixture"].first { $0 == header.source } ?? "verifiedSession"
            info["registryID"] = header.cards[w.card]?.registryID
            info["sharedTrigger"] = String(w.sharedIntervalDelta != nil)
            info["firstBoardGroup"] = String(pos.firstGroup)
            info["referenceGroup"] = String(pos.referenceGroup)
            if supportsNominalClock {
                guard groups==2048, pos.referenceGroup==pos.firstGroup+1024 else { throw Self.invalid }
                info["referenceIndex"]="1024"
            }
            info["divisor"] = String(pos.divisor)
            if let delta = w.sharedIntervalDelta { info["intervalDeltaTicks"] = String(delta) }
        case .long(let file):
            let item = try file.page(page), r = file.report
            columns = item.columns
            start = item.firstGroup - r.firstGroup
            groups = r.groups
            record = r.record
            records = 2
            version = r.probeVersion
            digest = r.retainedSHA256
            origin = r.origin
            format = "SD200D01"
            info["sharedTrigger"] = "true"
            info["firstBoardGroup"] = String(item.firstGroup)
            info["referenceGroup"] = String(r.referenceGroup)
            info["referenceIndex"] = String(item.referenceIndex)
            info["divisor"] = "1"
        case .stream, .duo:
            guard let file=streamFile else {throw Self.invalid}
            let item = try file.page(page), r = file.report
            columns = item.columns
            start = item.firstGroup
            groups = r.groups
            record = 1
            records = 1
            version = r.probeVersion
            digest = r.sha256
            origin = r.origin
            if case .duo(let pair,let i,_,_,_) = self {
                let m=pair.index
                format=m.format
                if let start=m.timing.start {
                    info["startRoute"]=start.route
                    info["startSource"]=start.source
                    info["startPulses"]=String(start.pulses)
                    info["startPulseWritesUS"]=String(start.pulseWritesUS)
                    info["startWaitAfterBArmUS"]=String(start.waitAfterBArmUS)
                    if let key=start.comparatorKey,let edge=pair.a.report.sharedSetpoint {
                        info["startComparatorKey"]=String(key)
                        info["startChannel"]=String(edge.input)
                        info["startDirection"]=edge.rising ? "rising":"falling"
                        info["startLevelMV"]=SenseChoice.millivolts(edge.levelUV)
                        if let level=DuoLevel(key:key) {
                            info["startLevelSteps"]=String(level.steps)
                            info["startHysteresis"]=level.arguments.last
                        }
                        let stepped=pair.a.report.sharedStart?.stepped==true
                        info["startMode"]=stepped ? "internalAnalogStep":"analogInputEdge"
                        info["startInternalSteps"]=stepped ? "2":"0"
                        if stepped,let proof=pair.a.report.sharedStart {
                            info["sourcePreloadUS"]=String(proof.primeUS)
                            info["sourceOtherReturnUS"]=String(proof.otherUS)
                            info["settlingGroups"]=String(r.settlingGroups)
                        }
                        if let thresholds=streamStart {
                            info["tableEdgeMV"]=String(thresholds.activeMV)
                            info["tableRearmMV"]=String(thresholds.rearmMV)
                            info["tableSpacingMV"]=String(thresholds.spacingMV)
                            info["startPlanSHA256"]=thresholds.planSHA256
                            info["startTableSHA256"]=thresholds.tableSHA256
                            info["voltageVerified"]="false"
                        }
                    }
                }
                info["card"]=r.card
                info["peerCard"]=i==0 ? "B":"A"
                info["peerSHA256"]=m.frameSHA256[1-i]
                info["writerOverlapUS"]=String(m.timing.overlapUS)
                info["minTurnGapUS"]=String(m.timing.minIdleUS)
                info["phaseVerified"]="false"
                info["independentOrigins"]="true"
            } else {
                format = file.report.layout.eight ? "SD200R06":file.report.layout.large ? "SD200R05":file.report.layout.turns ? "SD200R04":file.report.layout.bulk != nil ? "SD200R03":file.report.layout.doubleWindow ? "SD200R02":"SD200R01"
            }
            info["sharedTrigger"] = String(r.sharedStart != nil)
            if let step=r.stimulus {
                info["startSource"]=step.passive ? "analogInputEdge":"internalAnalogStep"
                info["startChannel"]=String(step.channel)
                info["startDirection"]=step.rising ? "rising":"falling"
                info["startLevelMV"]=step.levelText
                if step.passive && r.probeVersion>=209 {
                    info["startLevelUV"]=String(step.levelUV)
                    info["startHysteresis"]=step.hysteresisPercent==0 ? "automatic":String(step.hysteresisPercent)+"%"
                }
                if let levels=streamStart {
                    guard levels.matches(r),streamLevels?.planSHA256==nil || streamLevels?.planSHA256==levels.planSHA256
                    else {throw Self.invalid}
                    info["tableEdgeMV"]=String(levels.activeMV)
                    info["tableRearmMV"]=String(levels.rearmMV)
                    info["tableSpacingMV"]=String(levels.spacingMV)
                    info["requestedHysteresisMV"]=levels.comparator.requestedHysteresisMV.map {String($0)}
                    info["frontPlanSHA256"]=levels.planSHA256
                    info["physicalChannelsVerified"]="false"
                    info["voltageVerified"]="false"
                }
                info["startThresholdDAC"]=step.levels.map(String.init).joined(separator:",")
                info["startObservationUS"]=step.times.map(String.init).joined(separator:",")
                info["startCursorBytes"]=step.raw.map(String.init).joined(separator:",")
                info["settlingGroups"]=String(r.settlingGroups)
                info["timebaseVerified"]="false"
            }
            if let front=r.front {
                guard let positions=front.steps(version:version) else {throw Self.invalid}
                for i in 0...1 {
                    info["coupling"+String(i)]=front.coupling[i]
                    info["requestedImpedanceOhms"+String(i)]=String(front.impedanceOhms[i])
                    info["requestedBandwidthMHz"+String(i)]=String(front.bandwidthMHz[i])
                    info["requestedVCAP"+String(i)]=front.fields["RingFrontCap"+String(i)].map(String.init)
                    info["requestedRangeMV"+String(i)]=String(front.rangesMV[i])
                    info["preflightBandwidthMHz"+String(i)]=String(front.bandsMHz[i])
                    info["requestedOffsetMV"+String(i)]=String(Double(positions[i]*front.rangesMV[i])/32)
                    info["offsetDAC"+String(i)]=front.fields["RingFrontOffset"+String(i)].map(String.init)
                }
                info["inputSource"]="fixedOffsetStream"
                info["requestedRangeMV"]=front.split ? nil:String(front.rangeMV)
                let bands=front.bandwidthMHz
                if front.loadMask != 0 && !front.split {info["preflightBandwidthMHz"]=String(front.bandMHz)}
                info["requestedBandwidthMHz"]=bands[0]==bands[1] ? String(bands[0]):nil
                info["tableSHA256"]=front.tableSHA256
                info["adcTrimReadback"]="4/4"
                info["frontRestored"]="true"
                if let values=streamLevels {
                    guard values.card==r.card,values.origin==origin,values.frameSHA256==digest,
                          values.registryID==r.registryID,values.binding==front.binding,
                          values.tableSHA256==front.tableSHA256 else {throw Self.invalid}
                    info["levelEstimate"]="fixedOffsetTable"
                    info["voltageVerified"]="false"
                    info["frontPlanSHA256"]=values.planSHA256
                    info["streamInputLayout"]="02_13"
                    for lane in values.lanes {
                        let scale=values.scales[lane.input],key=String(lane.column)
                        info["tableInputL"+key]=String(lane.input)
                        info["tableMVPerCodeL"+key]=String(scale.mvPerCode)
                        info["tableZeroMVL"+key]=String(scale.zeroMV)
                        info["recordMeanMVL"+key]=String(lane.meanMV)
                        info["recordRMSMVL"+key]=String(lane.rmsMV)
                        info["recordACRMSMVL"+key]=String(lane.acRMSMV)
                        info["recordPeakToPeakMVL"+key]=String(lane.peakToPeakMV)
                    }
                }
            }
            info["frames"] = String(r.frames)
            if r.circular {
                info["logicalWindows"]=String(r.logicalWindows)
                info["slotRollovers"]=String(r.slotRollovers)
                info["duplicateReads"]=String(2*r.slotRollovers)
            }
            info["divisor"] = String(r.divisor)
            if r.checkedInputClock {
                info["streamInputLayout"]="02_13"
                info["inputClockRestored"]="true"
                info["inputClockReadback"]=String(r.control[12]>>32)
                info["voltageVerified"]="false"
            } else if !r.hasPairedColumns {
                info["streamInputLayout"]="unknown"
                info["voltageVerified"]="false"
            }
            info["stoppedEarly"] = String(r.stoppedEarly)
            info["requestedSeconds"] = String(r.seconds)
            let budget=file.budget
            info["nominalBytesPerSecond"]=String(budget.nominalBytesPerSecond)
            info["payloadBytesPerSecond"]=budget.payloadBytesPerSecond.map(String.init)
            info["excessElapsedNS"]=budget.excessElapsedNS.map(String.init)
            info["firstLeadBytes"]=String(budget.firstLeadBytes)
            info["lastLeadBytes"]=String(budget.lastLeadBytes)
            info["remainingUS"]=String(budget.remainingUS)
            info["fetchP95US"]=String(budget.fetch.p95US)
            info["masterP95US"]=String(budget.master.p95US)
            if let fit=file.clock.fit {
                info["cursorRateGroupsPerSecond"]=String(fit.groupsPerSecond)
                info["cursorRelativePPM"]=String(fit.relativePPM)
            }
        }
        // Retain the encoded origin for the checks against the calibration
        // and page reports. Only presentation uses the derived origin.
        let displayOrigin=provenance?.displayOrigin ?? origin
        if let evidence=provenance, evidence.simulated {
            info["simulated"]="true"
            info["encodedOrigin"]=evidence.encodedOrigin
            info["simulationEvidence"]=evidence.evidence
        }
        let title=(format==PassiveFile.marker || displayOrigin=="fixture" || displayOrigin=="simulation") ? L("SD200 simulation"):"SD200"
        let both=PairedAnalogFile.formats.contains(format)
        guard columns.count == (both ? 8:4), columns.allSatisfy({ $0.allSatisfy { (-512...511).contains($0) } })
        else { throw Self.invalid }
        if info["analogEdge"] != nil {
            info["delayApplied"]="false"
            if let timing=edgeTiming {
                info["tableDelaySeconds"]=String(timing.seconds)
                info["nominalDelayClocks"]=String(timing.clocks)
                info["nominalDelaySamples"]=String(timing.samples)
            }
        }
        if stepView {
            let span=FullEdgeReadout.stepWindow
            guard start==span.lowerBound,columns.allSatisfy({$0.count==span.count}),
                  info["analogEdge"] != nil else { throw Self.invalid }
            info["window"]="internalStep"
            info["page"]=nil
            info["pages"]=nil
            info["windowFirstGroup"]=String(start)
            info["windowGroups"]=String(span.count)
        }
        info["probeVersion"] = String(version)
        info["sha256"] = digest
        let unit=estimateMV ? ScopeFrame.estimatedMV:"code"
        let scaled:[[Double]]?
        if estimateMV {
            guard info["levelEstimate"]=="fixedOffsetTable",info["voltageVerified"]=="false" else {throw Self.invalid}
            if case .joint(let pair,let i)=self {
                guard both,let values=pair.pairedLevels,values.count==2 else {throw Self.invalid}
                info["perCardScale"]="true"
                var result=[[Double]]()
                for k in 0...1 {
                    let raw=Array(columns[(k*4)..<(k*4+4)])
                    let hash=pair.header.summaries[k].dataSHA256[i]
                    result+=try values[k].estimatedPage(raw,slot:i,digest:hash)
                }
                scaled=result
            } else if let file=streamFile,let values=streamLevels {
                scaled=try values.estimatedPage(columns,for:file)
            } else {
                guard let levels=fixedLevels,levels.card==info["card"],levels.origin==origin,
                      levels.version==version,levels.tableSHA256==info["tableSHA256"] else {throw Self.invalid}
                scaled=try levels.estimatedPage(columns,slot:record-1,digest:digest)
            }
            info["unit"]=unit
            info["sourceEncoding"]="signed10"
            if !both {info["digestScope"]=format==PassiveFile.marker ? "simulatedCodes":"rawDMA"}
        } else {
            scaled=nil
            info["encoding"]="signed10"
        }
        let source = title+" · "+section+(estimateMV ? " · "+unit:"")
        let reading=analogReading
        if let r=reading {
            let t=r.point
            guard r.slot==record, info["divisor"]==String(t.divisor) else {throw Self.invalid}
            if case .joint=self { info["tdcCard"]="A" }
            else {
                guard info["referenceGroup"]==String(t.referenceGroup),
                      info["referenceTicks"]==String(t.referenceTicks) else { throw Self.invalid }
                info["tdcCard"]=info["card"]
            }
            info["tdcMin"]=String(t.minCode)
            info["tdcMax"]=String(t.maxCode)
            info["tdcPhase"]=String(t.phase)
            info["tdcCode"]=String(t.rawCode)
            info["tdcClamped"]=String(t.clampedCode)
            info["tdcGroupNumerator"]=String(t.groupNumerator)
            info["tdcGroupDenominator"]=String(t.groupDenominator)
            info["tdcNominalOffsetPS"]=String(r.nominalOffsetPS)
            info["tdcDelayCorrected"]="false"
            if let estimate=r.pairEstimate {
                guard supportsPairs,let sample=estimate.sampleInRecord(pretriggerGroups:pretriggerGroups)
                else {throw Self.invalid}
                info["tdcSampleInRecord"]=String(sample)
                info["tdcSampleFromStart"]=String(estimate.sampleFromStart)
                info["tdcSampleNumerator"]=String(estimate.numerator)
                info["tdcSampleDenominator"]=String(estimate.denominator)
                info["tdcNominalResidualPS"]=String(estimate.nominalResidualPS)
                info["tdcSampleOrderVerified"]="false"
                if previewPairs { info["tdcSampleIndex"]=String(sample-start*2) }
            }
            if let gap=r.sincePrevious {
                info["tdcIntervalTicks"]=String(gap.wholeTicks)
                info["tdcIntervalNumerator"]=String(gap.numerator)
                info["tdcIntervalDenominator"]=String(gap.denominator)
                info["tdcNominalIntervalNS"]=String(gap.nominalNS)
            }
        }
        var time:Double?, interval:Double?
        if nominalClock {
            // A nominal group tick comes from the recorded divisor and
            // mode-4 geometry. The cursor fit is diagnostic only.
            guard let d=Int(info["divisor"] ?? ""), d==1 || ScopeFrame.streamDivisors.contains(d)
            else { throw Self.invalid }
            let period=Double(d)/1.25e9
            if streamFile != nil {
                time=Double(start)*period
                info["timeOrigin"]="firstRetainedGroup"
            } else {
                guard let ref=Int(info["referenceIndex"] ?? "") else { throw Self.invalid }
                if tdcOrigin {
                    guard let t=reading?.point else {throw Self.invalid}
                    time = -(Double(ref)+t.groupFraction)*period
                    info["timeOrigin"]="analogTDC"
                } else {
                    time = -Double(ref)*period
                    info["timeOrigin"]="referenceGroup"
                }
            }
            interval=previewPairs ? period/2:period
            info["timingMode"]="nominal"
            info["nominalGroupIntervalS"]=String(period)
            info["cursorFitApplied"]="false"
        }
        if streamPairs {
            return try streamPairFrame(columns:columns,scaled:scaled,start:start,groups:groups,
                                       format:format,origin:origin,unit:unit,source:source,period:interval,details:info)
        }
        if streamMean != 0 {
            return try meanFrame(streamMean,columns:columns,scaled:scaled,start:start,groups:groups,
                                 format:format,origin:origin,unit:unit,source:source,period:interval,details:info)
        }
        if previewPairs {
            guard info["divisor"]=="1", let reference=Int(info["referenceIndex"] ?? ""),
                  reference==pretriggerGroups-start, start>=0, start<groups, groups==FullAnalogRecord.groups,
                  let count=columns.first?.count, count>0, count<=groups-start,
                  columns.allSatisfy({ $0.count==count }) else { throw Self.invalid }
            // Only reorder. Both layouts use the same code or table value
            // for every word. Never smooth or subtract a measured pedestal.
            func pair(_ n: Int) -> [Double] {
                var result=[Double]()
                result.reserveCapacity(2*count)
                for i in 0..<count {
                    result.append(scaled?[n][i] ?? Double(columns[n][i]))
                    result.append(scaled?[n+1][i] ?? Double(columns[n+1][i]))
                }
                return result
            }
            let names=both ? ScopeFrame.jointPairs:ScopeFrame.pairNames
            let values=Dictionary(uniqueKeysWithValues:names.enumerated().map { ($0.element,pair(2*$0.offset)) })
            info["layout"]="candidate01_23"
            info["orderVerified"]="false"
            info["samplesPerGroup"]="2"
            info["referenceIndex"]=String(reference*2)
            info["referenceIndexMeaning"]="firstSampleOfGroup"
            if !both { info["digestScope"]=format==PassiveFile.marker ? "simulatedCodes":"rawDMA" }
            let meta=ScopeFrame.Metadata(format:format,origin:displayOrigin,record:record,records:records,
                                         totalSamples:groups*2,details:info)
            return try ScopeFrame(channels:names,values:values,unit:unit,startS:time,intervalS:interval,
                                  source:source+" · Pair01/23",first:start*2,metadata:meta)
        }
        let labels=both ? ScopeFrame.jointLanes:ScopeFrame.laneNames
        let values = Dictionary(uniqueKeysWithValues: zip(labels, scaled ?? columns.map { $0.map(Double.init) }))
        let meta = ScopeFrame.Metadata(format: format, origin: displayOrigin, record: record, records: records,
                                       totalSamples: groups, details: info)
        return try ScopeFrame(channels: labels, values: values, unit: unit,
                              startS: time, intervalS: interval, source: source,
                              first: start, metadata: meta)
    }
}

extension SD200Recording {
    /// Only created from an open, verified analog recording. Software
    /// trigger settings, imported metadata and the live card never supply
    /// a level, input name or position for this overlay.
    struct HardwareGuide:Equatable {
        struct Band:Equatable {
            let channels:[String]
            let active,rearm:Double
            let activeMV,rearmMV:Double
            let unit:String

            // A hardware REF clip has already applied its own saved
            // scale, so both comparator levels are in input millivolts.
            init?(channel:String,activeMV:Double,rearmMV:Double,rising:Bool) {
                guard !channel.isEmpty,activeMV.isFinite,rearmMV.isFinite,
                      rising ? activeMV>rearmMV:activeMV<rearmMV else {return nil}
                channels=[channel]
                unit=ScopeFrame.estimatedMV
                self.activeMV=activeMV
                self.rearmMV=rearmMV
                active=activeMV
                rearm=rearmMV
            }

            init?(_ levels:CenteredLevels,reference:CenteredLevels.Comparator,
                  channels:[String],unit:String) {
                guard levels.scales.indices.contains(reference.input),
                      !channels.isEmpty,Set(channels).count==channels.count,
                      reference.activeMV.isFinite,reference.rearmMV.isFinite,
                      reference.highMV>reference.lowMV else {return nil}
                let scale=levels.scales[reference.input]
                guard scale.input==reference.input,scale.mvPerCode.isFinite,
                      scale.mvPerCode>0,scale.zeroMV.isFinite else {return nil}
                self.channels=channels
                self.unit=unit
                activeMV=reference.activeMV
                rearmMV=reference.rearmMV
                switch unit {
                case ScopeFrame.estimatedMV:
                    active=activeMV
                    rearm=rearmMV
                case "code":
                    active=(activeMV-scale.zeroMV)/scale.mvPerCode
                    rearm=(rearmMV-scale.zeroMV)/scale.mvPerCode
                default:return nil
                }
                guard active.isFinite,rearm.isFinite,
                      reference.rising ? active>rearm : active<rearm else {return nil}
            }
        }
        /// Where the reference was requested, in samples of this page. The
        /// record can be longer than the page, which may omit its edges.
        struct Pretrigger:Equatable {
            let fraction,length:Double
        }
        let input:String
        let rising:Bool
        let edge:Double
        let band:Band?
        var pretrigger:Pretrigger?=nil

        // Fractional sample indices are page relative. Off-screen markers
        // must not be clamped to the nearest visible sample.
        func fraction(in range:Range<Int>)->Double? {
            guard range.count>1,edge>=Double(range.lowerBound),edge<=Double(range.upperBound-1)
            else {return nil}
            return (edge-Double(range.lowerBound))/Double(range.count-1)
        }
    }

    func hardwareGuide(in frame:ScopeFrame)->HardwareGuide? {
        guard let stamp=analogReading,stamp.slot==frame.metadata.record else {return nil}
        let info=frame.metadata.details,t=stamp.point
        let pairs=info["layout"]=="candidate01_23"
        let levels:CenteredLevels?
        let expected:(digest:String,card:String,input:Int,rising:Bool)
        let joint:Bool
        switch self {
        case .joint(let f,_):
            guard let trigger=f.checks.trigger else {return nil}
            expected=(f.fileSHA256,"A",trigger.input,trigger.rising)
            levels=f.pairedLevels?.first
            joint=true
        case .input(let f,let i):
            guard let c=f.source.choice else {return nil}
            expected=(f.report.dataSHA256[i],f.source.card,c.input,c.rising)
            levels=f.levels
            joint=false
        case .passive(let f,let i):
            guard let c=f.source.choice else {return nil}
            expected=(f.report.dataSHA256[i],f.source.card,c.input,c.rising)
            levels=f.levels
            joint=false
        case .burst(let f,let i):
            expected=(f.report.dataSHA256[i],f.source.card,f.source.trigger.input,f.source.trigger.rising)
            levels=nil
            joint=false
        case .fast(let f,let i):
            expected=(f.report.dataSHA256[i],f.source.card,f.source.input,f.source.rising)
            levels=nil
            joint=false
        case .edge(let f,let i):
            let c=f.capture
            guard info["triggerLevelMV"]==String(c.trigger.levelMV),
                  info["triggerChoice"]==c.edge.shortChoice.map({ String($0.key) }) else {return nil}
            expected=(c.waves[i].sha256,c.card,c.input,c.trigger.rising)
            levels=nil
            joint=false
        default:return nil
        }
        let names=pairs ? (joint ? ScopeFrame.jointPairs:ScopeFrame.pairNames)
                        : (joint ? ScopeFrame.jointLanes:ScopeFrame.laneNames)
        let width=pairs ? 2:1, lead=t.divisor==1 ? pretriggerGroups:1024
        let reference=lead*width-frame.first
        let label=expected.card+String(expected.input)
        guard info["sha256"]==expected.digest,info["tdcCard"]==expected.card,
              info["triggerInput"]==label,info["analogEdge"]==(expected.rising ? "rising":"falling"),
              (0...1).contains(expected.input),frame.channels==names,
              info["referenceIndex"]==String(reference),
              info["tdcGroupNumerator"]==String(t.groupNumerator),
              info["tdcGroupDenominator"]==String(t.groupDenominator),
              !pairs || (supportsPairs && info["orderVerified"]=="false"),
              t.groupNumerator>=0,t.groupDenominator>t.groupNumerator else {return nil}
        let edge=Double(reference)+Double(width*t.groupNumerator)/Double(t.groupDenominator)
        var band:HardwareGuide.Band?
        if let levels {
            guard let c=levels.comparator,c.input==expected.input,c.rising==expected.rising,
                  levels.card==expected.card,info["levelEstimate"]=="fixedOffsetTable",
                  info["tableEdgeMV"]==String(c.activeMV),info["tableRearmMV"]==String(c.rearmMV)
            else {return nil}
            let j=expected.input
            let channels=pairs ? [names[j]]:[names[2*j],names[2*j+1]]
            guard let b=HardwareGuide.Band(levels,reference:c,channels:channels,unit:frame.unit)
            else {return nil}
            band=b
        }
        return HardwareGuide(input:label,rising:expected.rising,edge:edge,band:band)
    }
}
