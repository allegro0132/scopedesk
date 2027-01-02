import Foundation
import Darwin

extension RingReport {
    var sharedSetpoint:DuoSetpoint? {
        guard card=="A",(213...TomicFrontPreset.current).contains(probeVersion),
              let key=sharedStart?.edgeKey,let field=front?.fields["RingFrontKey"] else {return nil}
        return DuoSetpoint(key:key,preset:field&65535,api:UInt64(0x51600000+probeVersion-5),held:field>>16)
    }
}

extension RingStep {
    // Decode against the last successful front-end check for this card.
    // Pass only signed level and optional hysteresis. The two inputs stay centered.
    static func inputChoice(_ args:[String],board:[String:Int])->SenseChoice? {
        guard let preset=TomicFrontPreset(snapshot:board),let version=board["ProbeVersion"],
              args.count==3 || (args.count==4 && version>=209),
              let choice=SenseChoice.decode(args,preset:preset,version:version),choice.held == .zero,
              waitMarker(choice.key,preset:preset.field,version:version) != nil else {return nil}
        return choice
    }
    /// Signed 1/400 increments preserve sub-mV levels. Neither the UI
    /// nor the host accepts an out-of-range rearm comparator.
    static func waitSetpoint(_ preset:TomicFrontPreset,input:Int,rising:Bool,steps:Int,
                             hysteresis:InputHysteresis,version:Int) -> SenseChoice? {
        guard version>=209,(0...1).contains(input),
              let t=SenseChoice.request(rangeMV:preset.range(input),input:input,rising:rising,
                                        steps:steps,hysteresis:hysteresis,preset:preset,version:version),
              waitMarker(t.key,preset:preset.field,version:version) != nil else {return nil}
        return t
    }
    // Exact v207 and v208 compatibility menu.
    static func waitOptions(_ preset:TomicFrontPreset,input:Int,rising:Bool,positive:Bool,version:Int)->[SenseChoice] {
        guard input==0 || input==1 else {return []}
        return (0..<PXIeSenseGridCount).compactMap { i -> SenseChoice? in
            let key=Int(pxieSenseGridKey(UInt32(i)))
            guard waitMarker(key,preset:preset.field,version:version) != nil,
                  let choice=SenseChoice(key:key,preset:preset,version:version),
                  choice.input==input,choice.rising==rising,(choice.levelUV>0)==positive else {return nil}
            return choice
        }.sorted {abs($0.levelUV)<abs($1.levelUV)}
    }
    func matches(_ p:TomicProfile) -> Bool {
        if passive {
            guard p.version>=207,p.testPresetField==waitPreset,
                  RingStep.waitMarker(key,preset:p.testPresetField,version:p.version,seconds:seconds)==tag,
                  let v=p.sensePlan(key:key,archive:true,receiver:true),levels==[Int(v.lowDAC),Int(v.highDAC)] else {return false}
            return (0...1).allSatisfy {
                let plan=p.disconnected(input:$0,rising:rising).plan(p)
                return plan.status==PXIeTomicOK && plan.adc==2*$0 && initial[$0]==Int(plan.offsetDAC)
            }
        }
        guard p.version>=206,p.testPresetField==1000,!p.split,p.testBandMHz==20,
              let t=FullTriggerChoice(key:key),t.input==channel,t.rising==rising,
              let v=p.fullTrigger(t),levels==[Int(v.lowDAC),Int(v.highDAC)] else {return false}
        for i in 0...1 {
            let x=p.disconnected(input:i,offsetV:rising ? 0.125: -0.125,rising:rising).plan(p)
            guard x.status==PXIeTomicOK,x.adc==2*i,initial[i]==Int(x.offsetDAC) else {return false}
        }
        return true
    }
}

/// Material captured before any mapping or writer is opened. Host-side
/// keys cannot change the DACs. They check what the board-specific path
/// must publish after returning to idle.
struct StreamFrontPlan:Codable,Equatable {
    let binding:UInt64
    let table:CalibrationReport
    let trim:TomicTrimReport
    let front:AnalogReport

    /// Bind a complete live cache reply to one exact registry row.
    /// This check also applies to Buffer, which can use a wider input filter.
    func captureProfile(_ name:String,_ id:String,binding expected:UInt64?,row:[String:Int]) throws -> TomicProfile {
        guard binding>0,binding==expected,row["PCICommand"]==0,row["ProbeVersion"]==table.version,
              let p=TomicProfile(table,card:name,registryID:id),p.api==PXIeStampAPI,
              table.published.allSatisfy({row[$0.key]==$0.value}),
              trim.verified(against:p),trim.published.allSatisfy({row[$0.key]==$0.value}),
              front.test == .front,front.card==name,front.registryID==id,
              front.preset==TomicFrontPreset(snapshot:row),front.verified(against:p),
              front.published.allSatisfy({row[$0.key]==$0.value}) else {throw Self.invalid}
        return p
    }

    func qualified(replay:Bool=false) throws -> TomicProfile {
        guard binding>0,let p=TomicProfile(table,card:table.card,registryID:table.registryID,
              use:replay ? .fastArchive(fixture:false):.live)?.qualified(front.preset),
              replay || p.api==PXIeStampAPI,trim.verified(against:p),front.test == .front,front.verified(against:p)
        else {throw Self.invalid}
        return p
    }
    static var invalid:ScopeError {ScopeError("Stream calibration table, ADC trim, front-end settings or restore evidence does not match")}
    func checkedKey(_ position:TomicPosition,replay:Bool=false) throws -> Int {
        let p=try qualified(replay:replay)
        guard position.loadMask==0 || table.version>=141,position == .zero || table.version>=125,
              let key=position.ringKey(preset:p.testPresetField,version:table.version) else {throw Self.invalid}
        _=try SenseReport.budget(p,position:position)
        return key
    }
    func receipt(_ row:[String:Int],position:TomicPosition = .zero) throws -> RingFront {
        let p=try qualified()
        let key=try checkedKey(position)
        var result=RingFront(binding:binding,tableSHA256:p.sha256,fields:RingFront.subset(row))
        if let phase=row["PFI1Round"],phase==row["RingRound"] {
            guard let pulse=PFI1Burst.read(row) else {throw Self.invalid}
            result.pfi1=pulse
        }
        guard RingFront.prepared(row),RingFront.settings(row)==p.testPresetField else {throw Self.invalid}
        try check(result,profile:p,position:position,key:key)
        return result
    }

    private func check(_ result:RingFront,profile p:TomicProfile,position:TomicPosition,key:Int) throws {
        let f=result.fields
        let budget=try SenseReport.budget(p,position:position)
        let step=result.stimulus(p.version)
        if let step,position != .zero || !step.matches(p) {throw Self.invalid}
        if let tag=result.gateTag {
            guard let raw=UInt32(exactly:tag),
                  result.gateSource==(p.card=="A"),result.tag==key>>16,
                  PXIeDuoGatePositions(UInt64(raw),UInt64(key>>16),p.api) != 0,
                  PXIeDuoGatePreset(UInt64(raw),p.api)==p.testPresetField else {throw Self.invalid}
            if result.gateSource {
                guard let (_,plan)=p.sharedPlan(Int(PXIeDuoGateChoice(UInt64(raw))),held:result.tag),f["RingFrontLevel"]==Int(plan.lowDAC)|(Int(plan.highDAC)<<16)
                else {throw Self.invalid}
            }
        }
        let pairedMove=result.gateSource && result.gateTag.map {PXIeDuoStepRole(UInt64($0)) != 0}==true
        let active=pairedMove || step?.passive==false
        let watching=result.gateSource || step != nil
        guard result.binding==binding,result.tableSHA256==p.sha256,result.valid(version:table.version),
              f["RingFrontKey"]==key,f["RingFrontWaitUS"]==budget.waitUS-2000+(active ? 122000:watching ? 2000:0),
              f["RingFrontCommands"]==budget.commands-9+(active ? 21:watching ? 9:0) else {throw Self.invalid}
        for i in 0...1 {
            guard let code=position.compensation(p,input:i)?.code,
                  f["RingFrontOffset"+String(i)]==budget.centers[i],
                  f["RingFrontCap"+String(i)]==Int(code) else {throw Self.invalid}
        }
    }

    /// Validate A before starting B. Decode the saved offset, coupling and
    /// termination together. B's independent settings cannot stand in for A.
    func checkPrevious(_ report:RingReport,board:[String:Int]) throws {
        guard report.card=="A",report.pairedArm==nil,board["ProbeVersion"]==table.version else {
            throw Self.invalid
        }
        let (_,held)=try archived(report)
        guard try receipt(board,position:held)==report.front else {throw Self.invalid}
    }

    func archived(_ report:RingReport) throws -> (TomicProfile,TomicPosition) {
        guard report.validPrior || report.validNoStart,let saved=report.front,table.version==report.probeVersion,
              table.card==report.card,table.registryID==report.registryID,
              let steps=saved.steps(version:table.version),steps.count==2,
              let position=TomicPosition(steps[0],steps[1],acMask:saved.acMask,loadMask:saved.loadMask) else {throw Self.invalid}
        let p=try qualified(replay:true)
        let key=try checkedKey(position,replay:true)
        try check(saved,profile:p,position:position,key:key)
        // FIFO startup uses adjacency. Require the correct response
        // there, then select the decimated layout separately for DMA.
        guard front.meta[9]==0x0000000c00000003 else {throw Self.invalid}
        return (p,position)
    }
}

/// Provisional coefficients for live display only. A validated front plan
/// precedes arming. The independent, post-stop receipt is still required
/// for StreamLevels and all calibrated replay or export.
struct StreamPreviewScale:Equatable,Sendable {
    let version,frontKey:Int
    let card,registryID,tableSHA256:String
    let binding:UInt64
    let scales:[CenteredLevels.Scale]

    init?(_ plan:StreamFrontPlan,_ position:TomicPosition,card:String,registryID:String,binding:UInt64) {
        guard card==plan.table.card,registryID==plan.table.registryID,binding==plan.binding,binding>0,
              plan.front.meta.count>9,plan.front.meta[9]==0x0000000c00000003,
              let profile=try? plan.qualified(),let key=try? plan.checkedKey(position) else {return nil}
        self.init(profile,position,key:key,binding:binding,version:plan.table.version)
    }

    // Preview only. No measured front-end response is inferred from the trim.
    init?(passive table:CalibrationReport,trim:TomicTrimReport,binding:UInt64,row:[String:Int],position:TomicPosition = .zero) {
        guard position.centered,position.acMask==0,let profile=Self.passiveProfile(table,trim:trim,binding:binding,row:row) else {return nil}
        self.init(profile,position,key:PXIeRollingFront|(position.loadMask<<26),binding:binding,version:table.version)
    }

    static func passiveProfile(_ table:CalibrationReport,trim:TomicTrimReport,binding:UInt64,row:[String:Int])->TomicProfile? {
        guard binding>0,table.version==row["ProbeVersion"],row["PassiveLiveProtocol"]==1,
              table.published.allSatisfy({row[$0.key]==$0.value}),
              let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20,version:table.version),
              preset.field==PXIeRollingFront,
              let base=TomicProfile(table,card:table.card,registryID:table.registryID),
              base.api==PXIeStampAPI,trim.verified(against:base),
              trim.published.allSatisfy({row[$0.key]==$0.value}),
              let profile=base.qualified(preset) else {return nil}
        return profile
    }

    private init?(_ profile:TomicProfile,_ position:TomicPosition,key:Int,binding:UInt64,version:Int) {
        guard
              let centers=try? SenseReport.budget(profile,position:position).centers,centers.count==2,
              centers.allSatisfy({(0...65535).contains($0)}),
              let values=try? CenteredLevels.conversion(profile,position,UInt64(centers[0])|(UInt64(centers[1])<<16),layout:.decimated),
              values.count==2,values.allSatisfy({$0.mvPerCode.isFinite && $0.mvPerCode>0 && $0.zeroMV.isFinite})
        else {return nil}
        self.card=profile.card
        self.registryID=profile.registryID
        self.binding=binding
        self.version=version
        frontKey=key
        tableSHA256=profile.sha256
        scales=values
    }
}

extension StreamPreviewClock {
    func matches(_ plan:StreamPreviewScale,seconds:Int,round expected:Int,doubleWindow:Bool=false,bulk:BulkRate?=nil)->Bool {
        let layout=bulk.map(RingLayout.init(bulk:)) ?? RingLayout(doubleWindow:doubleWindow)
        if bulk != nil && doubleWindow {return false}
        if bulk != nil || doubleWindow {
            guard layout.acceptsWindow(seconds:seconds,version:plan.version,round:round,frontKey:frontKey) else {return false}
        }
        guard api==PXIeStampAPI,plan.version>=231,plan.version==Int(api)-0x51600000+5,
              layout.hasFrontClock(seconds,version:plan.version),method==layout.method(seconds),
              source==PXIeRingAfterFront,steps==15,normalADC==PXIeStreamNormalADC,
              divisor==layout.divisor(seconds),ratio==(0x02000000 | divisor),limit==layout.limit(seconds),
              (1...PXIeRingRounds).contains(round),round==expected,frontKey==plan.frontKey,registry>0,
              plan.registryID=="0x"+String(registry,radix:16),plan.scales.count==2 else {return false}
        return centers==(plan.scales[0].offsetDAC | (plan.scales[1].offsetDAC<<16))
    }
}

/// Per-card comparator settings computed from exactly the plan used for
/// this attempt. A clean expiry can prove settings, never a crossing.
struct StreamStartLevels:Encodable,Equatable {
    let card,registryID,origin,tableSHA256,planSHA256:String
    let binding:UInt64
    let version,seconds,tag,levelUV:Int
    let expired:Bool
    let frameSHA256:String?
    let comparator:CenteredLevels.Comparator
    let activeMV,rearmMV,spacingMV:Double
    let voltageVerified=false,physicalChannelsVerified=false,timebaseVerified=false
    let unit="mV-est"

    // START uses A's full comparator plan. The listening board has its
    // own analog scale and never contributes a second pair of thresholds.
    private init(_ r:RingReport,source g:RingStart,profile p:TomicProfile,digest:String) throws {
        guard r.probeVersion>=213,r.card=="A",p.card=="A",let f=r.front,f.gateSource,
              g.expired ? r.validNoStart:(r.identityOK && r.validPrior),
              let key=g.edgeKey,let (choice,v)=p.sharedPlan(key,held:f.tag),
              g.tag==f.gateTag,g.gateCodes==f.fields["RingFrontLevel"],
              g.gateCodes==Int(v.lowDAC)|(Int(v.highDAC)<<16),
              v.lowV.isFinite,v.highV.isFinite,v.lowV<v.highV else {throw StreamFrontPlan.invalid}
        let c=CenteredLevels.Comparator(input:choice.input,rising:choice.rising,requestedMV:Double(choice.levelUV)/1000,
                lowDAC:Int(v.lowDAC),highDAC:Int(v.highDAC),lowMV:v.lowV*1000,highMV:v.highV*1000,
                requestedHysteresisMV:choice.widthMV)
        comparator=c
        activeMV=c.activeMV
        rearmMV=c.rearmMV
        spacingMV=c.highMV-c.lowMV
        tag=g.tag
        levelUV=choice.levelUV
        expired=g.expired
        frameSHA256=g.expired ? nil:r.sha256
        card=r.card
        registryID=r.registryID
        version=r.probeVersion
        origin=r.origin
        seconds=r.seconds
        binding=f.binding
        tableSHA256=f.tableSHA256
        planSHA256=digest
    }

    fileprivate static func resolve(_ r:RingReport,profile p:TomicProfile,planSHA256:String) throws -> Self {
        if let g=r.sharedStart,g.edgeKey != nil {
            return try Self(r,source:g,profile:p,digest:planSHA256)
        }
        return try Self(r,profile:p,planSHA256:planSHA256)
    }

    private init(_ r:RingReport,profile p:TomicProfile,planSHA256:String) throws {
        guard r.probeVersion>=211,let f=r.front,let gate=r.stimulus,gate.passive,
              gate.quiet ? r.validNoStart : (r.identityOK && r.validPrior),
              let preset=TomicFrontPreset(encoded:UInt64(p.testPresetField),api:p.api),
              let choice=SenseChoice(key:gate.key,preset:preset,version:p.version),
              choice.input==gate.channel,choice.levelUV==gate.levelUV,choice.rising==gate.rising,
              choice.hysteresis.percent==gate.hysteresisPercent,choice.held == .zero,
              let v=p.sensePlan(key:gate.key,archive:true,receiver:true),
              v.lowV.isFinite,v.highV.isFinite,v.lowV<v.highV,
              [Int(v.lowDAC),Int(v.highDAC)]==gate.levels else {throw StreamFrontPlan.invalid}
        let held=choice.held.plan(p,input:choice.input)
        guard held.status==PXIeTomicOK,held.actualOffset==v.actualOffset,
              held.offsetDAC==v.offsetDAC,held.actualRange==v.actualRange,
              gate.initial[choice.input]==Int(v.offsetDAC) else {throw StreamFrontPlan.invalid}
        let c=CenteredLevels.Comparator(input:choice.input,rising:choice.rising,requestedMV:choice.levelMV,
                lowDAC:Int(v.lowDAC),highDAC:Int(v.highDAC),lowMV:v.lowV*1000,highMV:v.highV*1000,
                requestedHysteresisMV:choice.hysteresis.requestedMV(rangeMV:choice.rangeMV))
        comparator=c
        activeMV=c.activeMV
        rearmMV=c.rearmMV
        spacingMV=c.highMV-c.lowMV
        tag=gate.tag
        levelUV=gate.levelUV
        expired=gate.quiet
        frameSHA256=gate.quiet ? nil:r.sha256
        card=r.card
        registryID=r.registryID
        version=r.probeVersion
        origin=r.origin
        seconds=r.seconds
        binding=f.binding
        tableSHA256=f.tableSHA256
        self.planSHA256=planSHA256
    }

    func matches(_ r:RingReport)->Bool {
        if let g=r.sharedStart,g.edgeKey != nil {
            guard g.source,card=="A",g.tag==tag,g.expired==expired,
                  let edge=r.sharedSetpoint,
                  levelUV==edge.levelUV,edge.input==comparator.input,edge.rising==comparator.rising,
                  comparator.requestedMV==Double(edge.levelUV)/1000,comparator.requestedHysteresisMV==edge.widthMV,
                  g.gateCodes==comparator.lowDAC|(comparator.highDAC<<16) else {return false}
        } else {
            guard let gate=r.stimulus,gate.passive,tag==gate.tag,levelUV==gate.levelUV,gate.quiet==expired,
                  gate.levels==[comparator.lowDAC,comparator.highDAC],
                  comparator.input==gate.channel,comparator.rising==gate.rising else {return false}
        }
        return r.card==card && r.registryID==registryID && r.origin==origin && r.probeVersion==version &&
            r.front?.binding==binding && r.front?.tableSHA256==tableSHA256 && r.seconds==seconds &&
            (expired ? r.validNoStart:frameSHA256==r.sha256 && r.identityOK && r.validPrior)
    }

    static func load(_ r:RingReport,folder:URL,evidence:StreamLevels.Evidence?=nil) throws -> Self {
        guard r.probeVersion>=211,r.stimulus?.passive==true || r.front?.gateSource==true else {throw StreamFrontPlan.invalid}
        let (profile,held,digest)=try StreamLevels.context(r,folder:folder,evidence:evidence)
        guard held == .zero || (r.front?.gateSource==true && r.probeVersion>=217) else {throw StreamFrontPlan.invalid}
        return try resolve(r,profile:profile,planSHA256:digest)
    }

    static func internalStart(_ pair:DuoRecording,evidence:[StreamLevels.Evidence]?=nil) throws -> Self {
        guard pair.a.report.sharedStart?.stepped==true,pair.b.report.sharedStart?.stepped==true
        else {throw StreamFrontPlan.invalid}
        let folder=pair.url.deletingLastPathComponent()
        let saved=try evidence ?? StreamLevels.Evidence.pair(pair)
        guard StreamLevels.Evidence.matches(saved,pair:pair) else {throw StreamFrontPlan.invalid}
        let result=try load(pair.a.report,folder:folder,evidence:saved[0])
        guard result.matches(pair.a.report) else {throw StreamFrontPlan.invalid}
        return result
    }
    static func read(_ url:URL) throws -> Self {
        let leaf=url.lastPathComponent,folder=url.deletingLastPathComponent()
        guard url.isFileURL else {throw StreamFrontPlan.invalid}
        if leaf==DuoNoStart.filename {
            let pair=try DuoNoStart.published(folder)
            _=try StreamLevels.context(pair.cards[1],folder:folder)
            return try load(pair.cards[0],folder:folder)
        }
        if leaf==DuoRecording.filename {
            let pair=try DuoRecording.open(url)
            guard pair.index.timing.start?.comparatorKey != nil else {throw StreamFrontPlan.invalid}
            if pair.a.report.sharedStart?.stepped==true {return try internalStart(pair)}
            let levels=try StreamLevels.both(pair)
            guard let first=levels.first?.start,levels.last?.start==nil,first.matches(pair.a.report)
            else {throw StreamFrontPlan.invalid}
            return first
        }
        let quiet=leaf.hasSuffix("-no-start.json")
        guard let name=["A","B"].first(where:{leaf==$0+(quiet ? "-no-start.json":".pxstream")})
        else {throw StreamFrontPlan.invalid}
        let single=try RingReport.reopen(folder,card:name,noStart:quiet)
        guard single.pairedArm==nil else {throw StreamFrontPlan.invalid}
        return try load(single,folder:folder)
    }
}

/// A scale is retained only after both the acquisition and the separate
/// front-end plan have been verified. No device calls are made on replay.
struct StreamLevels:Encodable,Equatable {
    static func hasTwoInputs(_ divisor:Int)->Bool { RingReport.hasTwoInputs(divisor) }
    static var unknownLayout:ScopeError {
        ScopeError("Stable dual-input lane grouping could not be verified. Use stream-codes or duo-codes to inspect raw codes.")
    }

    struct Lane:Encodable,Equatable {
        let column,input,minCode,maxCode,atMinRail,atMaxRail:Int
        let meanMV,acRMSMV,rmsMV,peakToPeakMV:Double
    }
    let card,registryID,origin,tableSHA256,planSHA256,frameSHA256:String
    let version,round,groups,divisor,rangeMV,bandMHz:Int
    let binding:UInt64
    let scales:[CenteredLevels.Scale]
    let start:StreamStartLevels?
    let lanes:[Lane]
    let stoppedEarly:Bool
    let coupling:[String]?
    let impedanceOhms,bandwidthMHz:[Int]?
    let rangesMV,bandsMHz:[Int]?
    let timebaseVerified=false,physicalChannelsVerified=false,voltageVerified=false
    let unit="mV-est"

    static func data(_ file:RingFile) throws -> Data {
        try file.image?.front ?? sidecar(file.report,folder:file.url.deletingLastPathComponent())
    }
    private static func sidecar(_ report:RingReport,folder:URL) throws -> Data {
        let card=report.card
        guard folder.isFileURL,["A","B"].contains(card),report.front != nil else {throw StreamFrontPlan.invalid}
        let path=folder.appendingPathComponent(card+"-front.json")
        let fd=path.withUnsafeFileSystemRepresentation { p in
            p.map {Darwin.open($0,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)} ?? -1
        }
        guard fd>=0 else {throw StreamFrontPlan.invalid}
        let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? f.close()}
        var meta=stat()
        guard fstat(fd,&meta)==0,meta.st_mode&S_IFMT==S_IFREG,
              meta.st_size>0,meta.st_size<=262144,
              let raw=try f.read(upToCount:Int(meta.st_size)+1),raw.count==meta.st_size else {throw StreamFrontPlan.invalid}
        return raw
    }

    /// Read the calibration, ADC and startup evidence once when opening a
    /// stream. Both voltage conversion and FIFO diagnostics use this value,
    /// never a later read or data from a currently attached device.
    struct Evidence {
        let report:RingReport
        let plan:StreamFrontPlan
        let profile:TomicProfile
        let position:TomicPosition
        let digest:String

        init(_ file:RingFile) throws {
            try self.init(file.report,folder:file.url.deletingLastPathComponent(),bytes:file.image?.front)
        }

        init(_ report:RingReport,folder:URL,bytes:Data?=nil) throws {
            let data=try bytes ?? StreamLevels.sidecar(report,folder:folder)
            guard !data.isEmpty,data.count<=1048576 else {throw StreamFrontPlan.invalid}
            let plan=try JSONDecoder().decode(StreamFrontPlan.self,from:data)
            let encoder=JSONEncoder()
            encoder.outputFormatting=report.pairedArm==nil ? [.sortedKeys]:[.sortedKeys,.withoutEscapingSlashes]
            guard try encoder.encode(plan)==data else {throw StreamFrontPlan.invalid}
            let (profile,position)=try plan.archived(report)
            self.report=report
            self.plan=plan
            self.profile=profile
            self.position=position
            self.digest=CalibrationReport.digest(data)
        }

        static func pair(_ pair:DuoRecording) throws -> [Self] {
            let result=try [pair.a,pair.b].map {try Self($0)}
            guard matches(result,pair:pair) else {throw StreamFrontPlan.invalid}
            return result
        }
        static func matches(_ saved:[Self],pair:DuoRecording)->Bool {
            guard let plans=pair.index.fronts,plans.count==2,saved.count==2 else {return false}
            return saved[0].report==pair.a.report && saved[1].report==pair.b.report &&
                plans[0]==pair.a.report.front && plans[1]==pair.b.report.front &&
                saved[0].plan.binding != saved[1].plan.binding &&
                saved[0].profile.card=="A" && saved[1].profile.card=="B"
        }
    }
    fileprivate static func context(_ report:RingReport,folder:URL,evidence:Evidence?=nil) throws -> (TomicProfile,TomicPosition,String) {
        let saved=try evidence ?? Evidence(report,folder:folder)
        guard saved.report==report else {throw StreamFrontPlan.invalid}
        return (saved.profile,saved.position,saved.digest)
    }

    init(_ file:RingFile,evidence:Evidence?=nil) throws {
        let report=file.report
        guard report.hasPairedColumns else {throw Self.unknownLayout}
        let codes=file.levels
        guard let front=report.front,
              codes.card==report.card,codes.registryID==report.registryID,codes.origin==report.origin,
              codes.frameSHA256==report.sha256,codes.groups==report.groups,codes.lanes.count==4,
              let a=front.fields["RingFrontOffset0"],let b=front.fields["RingFrontOffset1"] else {throw StreamFrontPlan.invalid}
        let (profile,position,digest)=try Self.context(report,folder:file.url.deletingLastPathComponent(),evidence:evidence ?? Evidence(file))
        start=try report.stimulus != nil || front.gateSource ?
            StreamStartLevels.resolve(report,profile:profile,planSHA256:digest):nil
        let factors=try CenteredLevels.conversion(profile,position,UInt64(a)|(UInt64(b)<<16),layout:.decimated)
        scales=factors
        lanes=try codes.lanes.enumerated().map { index,lane in
            guard lane.column==index else {throw StreamFrontPlan.invalid}
            let input=CenteredLevels.Layout.decimated.input(for:index),scale=factors[input]
            let mean=lane.mean*scale.mvPerCode+scale.zeroMV
            // A constant offset affects the mean and total RMS, never AC RMS.
            let ac=lane.acRMS*scale.mvPerCode
            let pp=Double(lane.maxCode-lane.minCode)*scale.mvPerCode
            guard mean.isFinite,ac.isFinite,pp.isFinite else {throw StreamFrontPlan.invalid}
            return Lane(column:index,input:input,minCode:lane.minCode,maxCode:lane.maxCode,
                        atMinRail:lane.atMinRail,atMaxRail:lane.atMaxRail,meanMV:mean,acRMSMV:ac,
                        rmsMV:hypot(mean,ac),peakToPeakMV:pp)
        }
        card=report.card
        registryID=report.registryID
        origin=report.origin
        version=report.probeVersion
        binding=front.binding
        tableSHA256=front.tableSHA256
        planSHA256=digest
        frameSHA256=report.sha256
        rangeMV=front.rangeMV
        bandMHz=front.bandMHz
        coupling=position.acMask==0 ? nil:position.coupling
        impedanceOhms=position.loadMask==0 ? nil:position.impedanceOhms
        rangesMV=front.split ? front.rangesMV:nil
        bandsMHz=front.split ? front.bandsMHz:nil
        bandwidthMHz=position.loadMask==0 && !front.split ? nil:front.bandwidthMHz
        guard front.impedanceOhms==position.impedanceOhms,
              front.rangesMV==(0...1).map({profile.range($0)}),front.bandsMHz==(0...1).map({profile.band($0)}),
              front.bandwidthMHz==(0...1).map({position.bandwidthMHz(profile.band($0))[$0]})
        else {throw StreamFrontPlan.invalid}
        round=report.round
        groups=report.groups
        divisor=report.divisor
        stoppedEarly=report.stoppedEarly
    }

    static func both(_ pair:DuoRecording,evidence:[Evidence]?=nil) throws -> [Self] {
        let saved=try evidence ?? Evidence.pair(pair)
        guard Evidence.matches(saved,pair:pair) else {throw StreamFrontPlan.invalid}
        let a=try Self(pair.a,evidence:saved[0]),b=try Self(pair.b,evidence:saved[1])
        guard a.card=="A",b.card=="B",a.registryID != b.registryID,a.binding != b.binding,
              a.version==b.version,a.origin==b.origin else {throw StreamFrontPlan.invalid}
        return [a,b]
    }

    func estimatedPage(_ raw:[[Int16]],for file:RingFile) throws -> [[Double]] {
        let r=file.report
        guard r.hasPairedColumns,start?.matches(r) ?? (r.stimulus==nil && r.front?.gateSource != true),r.card==card,r.registryID==registryID,r.origin==origin,r.probeVersion==version,
              r.round==round,r.sha256==frameSHA256,r.groups==groups,r.divisor==divisor,
              r.front?.binding==binding,r.front?.tableSHA256==tableSHA256,
              r.front?.fields["RingFrontOffset0"]==scales[0].offsetDAC,
              r.front?.fields["RingFrontOffset1"]==scales[1].offsetDAC,
              r.front?.rangeMV==rangeMV,r.front?.bandMHz==bandMHz,
              r.front?.impedanceOhms==(impedanceOhms ?? [1_000_000,1_000_000]),
              r.front?.rangesMV==(rangesMV ?? [rangeMV,rangeMV]),
              r.front?.bandsMHz==(bandsMHz ?? [bandMHz,bandMHz]),
              r.front?.bandwidthMHz==(bandwidthMHz ?? [bandMHz,bandMHz]),
              r.front?.coupling==(coupling ?? ["DC","DC"]) else {throw StreamFrontPlan.invalid}
        return try CenteredLevels.convert(raw,scales:scales,maxGroups:RingFile.pageFrames*(PXIeStreamBlockBytes/8),layout:.decimated)
    }

    static func read(_ url:URL) throws -> [Self] {
        switch url.pathExtension.lowercased() {
        case "pxduo":return try both(DuoRecording.open(url))
        case "pxstream":return [try Self(RingFile.open(url))]
        default:throw StreamFrontPlan.invalid
        }
    }
}

/// A voltage request never carries a register address, DAC code, or capture
/// selector. Only an existing, fully checked SenseChoice can reach a plan.
struct ThresholdRequest:Equatable {
    let card:String
    let input:Int
    let rising:Bool
    let requestedUV:Int
    let width:InputHysteresis

    static func microvolts(_ text:String) -> Int? { SenseChoice.microvolts(text) }

    init?(card:String,input:Int,rising:Bool,millivolts:String,width:InputHysteresis) {
        guard card=="A" || card=="B",(0...1).contains(input),
              let uv=Self.microvolts(millivolts) else {return nil}
        self.card=card
        self.input=input
        self.rising=rising
        requestedUV=uv
        self.width=width
    }
    init?(arguments:[String]) {
        guard (4...5).contains(arguments.count),
              ["0","1"].contains(arguments[1]),["rising","falling"].contains(arguments[2]),
              let width=InputHysteresis.allCases.first(where:{
                  ($0.argument ?? "auto") == (arguments.count==5 ? arguments[4]:"auto")
              }) else {return nil}
        self.init(card:arguments[0],input:arguments[1]=="0" ? 0:1,rising:arguments[2]=="rising",
                  millivolts:arguments[3],width:width)
    }
}

enum ThresholdAcquisition:String,Encodable {
    case stream,records
}

/// Read-only preview of the full-speed trigger path. A record request
/// includes both input settings even when only one supplies the edge.
struct RecordThresholdRequest {
    let trigger:ThresholdRequest
    let position:TomicPosition
    init?(arguments:[String]) {
        guard (5...9).contains(arguments.count),
              let trigger=ThresholdRequest(arguments:Array(arguments.prefix(5))),
              let position=TomicPosition(arguments:Array(arguments.dropFirst(5))) else {return nil}
        self.trigger=trigger
        self.position=position
    }
}

/// Compare the active comparator after each table lookup. The nominal grid
/// may be exactly midway between steps while the two DAC errors differ.
struct ThresholdMatch:Encodable,Equatable {
    let card,registryID,tableSHA256:String
    let version,rangeMV,bandwidthMHz,presetField,pathKey,input:Int
    let rising,shared:Bool
    let acquisition:ThresholdAcquisition
    let impedanceOhms,centerSteps,qualifiedBandwidthMHz:Int
    let coupling:String
    let requestedUV,hysteresisPercent,step,nominalUV:Int
    // Encoded for the new full-rate grid. Old stream previews retain
    // their original 1/400 step and their byte-compatible field set.
    let stepUV:Int?
    let activeMV,rearmMV,errorMV:Double
    let lowDAC,highDAC:Int
    let applied=false
    let voltageVerified=false

    private static func candidate(_ request:ThresholdRequest,profile p:TomicProfile,preset:TomicFrontPreset,
                                  position:TomicPosition,shared:Bool,acquisition:ThresholdAcquisition,step:Int,center:Int) -> (Self,SenseChoice)? {
        let i=request.input
        guard p.version==TomicFrontPreset.current,p.card==request.card,
              p.testPresetField==preset.field,p.range(i)==preset.range(i),p.band(i)==preset.band(i),
              !shared || p.card=="A" else {return nil}
        let path:Int,choice:SenseChoice,key:Int
        switch acquisition {
        case .stream:
            guard shared || position == .zero,
                  let route=position.ringKey(preset:preset.field,version:p.version),
                  let t=RingStep.waitSetpoint(preset,input:i,rising:request.rising,steps:step,
                                               hysteresis:request.width,version:p.version) else {return nil}
            path=route
            choice=t
            key=t.key|(route & 0xffff0000)
        case .records:
            guard let route=position.localKey(preset:preset.field,version:p.version),
                  let t=SenseChoice.recordRequest(rangeMV:p.range(i),input:i,rising:request.rising,steps:step,
                                            settings:position,hysteresis:request.width,preset:preset,version:p.version),
                  t.held==position,(t.key >> 16)==(route >> 16),
                  SenseChoice.decode(t.arguments,preset:preset,version:p.version)==t else {return nil}
            path=route
            choice=t
            key=t.key
        }
        guard let plan=p.sensePlan(key:key,receiver:true),plan.status==PXIeTomicOK,plan.adc==2*i,
              Int(plan.offsetDAC)==center,plan.lowV.isFinite,plan.highV.isFinite,plan.lowV<plan.highV else {return nil}
        if shared && acquisition == .stream {
            guard let level=DuoLevel(input:i,rising:request.rising,steps:step,width:request.width.rawValue),
                  let (point,bound)=p.sharedPlan(level.key,held:path>>16),
                  point.relativeInput==key,point.input==i,point.rising==request.rising,point.levelUV==choice.levelUV,
                  bound.lowDAC==plan.lowDAC,bound.highDAC==plan.highDAC else {return nil}
        }
        let active=(request.rising ? plan.highV:plan.lowV)*1000
        let rearm=(request.rising ? plan.lowV:plan.highV)*1000
        return (Self(card:p.card,registryID:p.registryID,tableSHA256:p.sha256,version:p.version,
                     rangeMV:p.range(i),bandwidthMHz:position.bandwidthMHz(p.band(i))[i],
                     presetField:preset.field,pathKey:path,input:i,rising:request.rising,shared:shared,
                     acquisition:acquisition,impedanceOhms:position.impedanceOhms[i],
                     centerSteps:i==0 ? position.first:position.second,qualifiedBandwidthMHz:p.band(i),
                     coupling:position.coupling[i],requestedUV:request.requestedUV,
                     hysteresisPercent:request.width.percent,step:step,nominalUV:choice.levelUV,
                     stepUV:acquisition == .records ? p.range(i)/2:nil,
                     activeMV:active,rearmMV:rearm,errorMV:active-Double(request.requestedUV)/1000,
                     lowDAC:Int(plan.lowDAC),highDAC:Int(plan.highDAC)),choice)
    }

    static func nearest(_ request:ThresholdRequest,profile:TomicProfile,preset:TomicFrontPreset,
                        position:TomicPosition = .zero,shared:Bool=false,
                        acquisition:ThresholdAcquisition = .stream) -> Self? {
        search(request,profile:profile,preset:preset,position:position,shared:shared,
               acquisition:acquisition,visit:{_ in})
    }

    fileprivate static func search(_ request:ThresholdRequest,profile:TomicProfile,preset:TomicFrontPreset,
                                   position:TomicPosition,shared:Bool,acquisition:ThresholdAcquisition,
                                   visit:(Self)->Void) -> Self? {
        let bound=acquisition == .records ? 500:100
        let increment=preset.range(request.input)*250/bound
        guard abs(request.requestedUV)<=bound*increment,
              let budget=try? SenseReport.budget(profile,position:position) else {return nil}
        let center=budget.centers[request.input]
        var best:Self?,first:Int?,last:Int?
        for step in -bound...bound {
            guard let (match,_)=candidate(request,profile:profile,preset:preset,position:position,
                                          shared:shared,acquisition:acquisition,step:step,center:center) else {continue}
            visit(match)
            if first==nil {first=match.nominalUV}
            last=match.nominalUV
            if let old=best {
                func rank(_ m:Self)->(Double,Int,Int,Int) {
                    (abs(m.errorMV),abs(m.nominalUV-request.requestedUV),abs(m.step),m.step)
                }
                if rank(match)>=rank(old) {continue}
            }
            best=match
        }
        // Do not clamp to a rearm/offset limit or jump over missing levels.
        guard let first,let last,first<=request.requestedUV,request.requestedUV<=last,
              let best,abs(best.errorMV)*1000<=Double(increment) else {return nil}
        return best
    }

    // Rebind a displayed estimate to the current card, preset, path and
    // request. Never arm with a result from a previous front-end check.
    func choice(for request:ThresholdRequest,profile:TomicProfile,preset:TomicFrontPreset,
                position:TomicPosition = .zero,shared:Bool=false,
                acquisition:ThresholdAcquisition = .stream) -> SenseChoice? {
        guard let budget=try? SenseReport.budget(profile,position:position),
              let (proof,choice)=Self.candidate(request,profile:profile,preset:preset,position:position,
                                               shared:shared,acquisition:acquisition,step:step,center:budget.centers[request.input]),
              proof==self else {return nil}
        return choice
    }
}

// A rising edge trips on the high DAC and rearms on the low one. A falling
// edge reverses these roles. Equal trip codes need not mean equal rearm codes.
// All candidates come from one qualified input, slope, width and front end.
struct ThresholdSteps: Encodable, Equatable {
    struct Level: Encodable, Equatable {
        let nominalUV,lowDAC,highDAC:Int
        let activeMV,rearmMV:Double
        init(_ line:ThresholdMatch) {
            nominalUV=line.nominalUV
            lowDAC=line.lowDAC
            highDAC=line.highDAC
            activeMV=line.activeMV
            rearmMV=line.rearmMV
        }
    }

    let selected:ThresholdMatch
    let validSettings,distinctEdgeCodes,distinctPairs:Int
    let sameEdgeUV,samePairUV:[Int]
    let lower,upper:Level?

    static func resolve(_ request:ThresholdRequest,profile:TomicProfile,preset:TomicFrontPreset,
                        position:TomicPosition = .zero,shared:Bool=false,
                        acquisition:ThresholdAcquisition = .stream) -> Self? {
        var levels=[Level]()
        guard let best=ThresholdMatch.search(request,profile:profile,preset:preset,position:position,
                                             shared:shared,acquisition:acquisition,
                                             visit:{levels.append(Level($0))}) else {return nil}
        let selected=Level(best)
        func code(_ line:Level)->Int { best.rising ? line.highDAC:line.lowDAC }
        func rank(_ line:Level)->(Double,Int,Int,Int) {
            let uv=line.nominalUV
            return (abs(line.activeMV-best.activeMV),abs(uv-best.requestedUV),abs(uv),uv)
        }
        var edge=Set<Int>(),pair=Set<Int>(),sameEdge=[Int](),samePair=[Int]()
        var below:Level?,above:Level?
        for line in levels {
            edge.insert(code(line))
            pair.insert((line.highDAC<<16)|line.lowDAC)
            if code(line)==code(selected) {
                sameEdge.append(line.nominalUV)
                if line.highDAC==selected.highDAC && line.lowDAC==selected.lowDAC {
                    samePair.append(line.nominalUV)
                }
            } else if line.activeMV<selected.activeMV {
                if below.map({rank(line)<rank($0)}) ?? true {below=line}
            } else if line.activeMV>selected.activeMV {
                if above.map({rank(line)<rank($0)}) ?? true {above=line}
            }
        }
        return Self(selected:best,validSettings:levels.count,distinctEdgeCodes:edge.count,
                    distinctPairs:pair.count,sameEdgeUV:sameEdge,samePairUV:samePair,
                    lower:below,upper:above)
    }
}

/// Place two calibrated comparator thresholds on the ADC's signed axis.
/// This is a display estimate. The comparator remains an analog circuit
/// and its two DAC thresholds must never be replaced with rounded ADC codes.
struct ThresholdADC:Encodable,Equatable {
    struct Point:Encodable,Equatable {
        let code,marginMV:Double
        let inside:Bool
        let nearestCode:Int?
        let residualMV:Double?

        init?(_ mv:Double,zero:Double,step:Double) {
            guard mv.isFinite,zero.isFinite,step.isNormal,step>0 else {return nil}
            let lower=zero-512*step,upper=zero+511*step
            let projected=(mv-zero)/step
            let margin=min(mv-lower,upper-mv)
            guard lower.isFinite,upper.isFinite,lower<upper,projected.isFinite,margin.isFinite else {return nil}
            code=projected
            marginMV=margin
            inside=margin>=0
            if inside {
                guard let n=Int(exactly:projected.rounded()),(-512...511).contains(n) else {return nil}
                nearestCode=n
                residualMV=zero+Double(n)*step-mv
            } else {
                // Do not suggest an endpoint code for an out-of-span voltage.
                nearestCode=nil
                residualMV=nil
            }
        }
    }
    let selected:ThresholdMatch
    let offsetDAC:Int
    let mvPerCode,zeroMV,lowMV,highMV:Double
    let edge,rearm:Point
    let separationCodes:Double
    let physicalChannelsVerified=false

    static func resolve(_ match:ThresholdMatch,request:ThresholdRequest,profile:TomicProfile,
                        preset:TomicFrontPreset,position:TomicPosition = .zero,shared:Bool=false,
                        acquisition:ThresholdAcquisition = .stream) -> Self? {
        guard match.choice(for:request,profile:profile,preset:preset,position:position,
                           shared:shared,acquisition:acquisition) != nil else {return nil}
        let center=position.plan(profile,input:match.input)
        guard center.adc==2*match.input,let gain=TomicPreviewScale(center) else {return nil}
        let zero=gain.zeroCodeVolts*1000,step=gain.voltsPerCode*1000
        guard let edge=Point(match.activeMV,zero:zero,step:step),
              let rearm=Point(match.rearmMV,zero:zero,step:step),
              match.rising ? edge.code>rearm.code:edge.code<rearm.code,
              abs(edge.code-rearm.code).isFinite else {return nil}
        return Self(selected:match,offsetDAC:Int(center.offsetDAC),mvPerCode:step,
                    zeroMV:zero,lowMV:zero-512*step,highMV:zero+511*step,
                    edge:edge,rearm:rearm,separationCodes:abs(edge.code-rearm.code))
    }
}
