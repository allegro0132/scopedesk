import Foundation
import Security

#if !PXIE_NATIVE_DESK
#error("Only the integrated PXIeHost build has a direct hardware client.")
#endif


/// Built into the signed PXIeHost application only. The desktop invokes
/// the same typed clients as its CLI. No CLI dispatcher, subprocess, generic
/// selector, or user-supplied path is reachable through these calls.
enum SD200Native {
    static let gate=NSLock()

    #if os(macOS)
    static func checkIdentity(_ requirement: SecRequirement) throws {
        var me: SecCode?
        guard Bundle.main.bundleIdentifier == "com.allegro.pxiehost",
              Bundle.main.object(forInfoDictionaryKey:"SD200NativeDesk") as? Bool == true,
              Bundle.main.executableURL?.standardizedFileURL.path == ScopeHost.executable.path,
              SecCodeCopySelf([], &me)==errSecSuccess, let me,
              SecCodeCheckValidity(me, [], requirement)==errSecSuccess
        else { throw SD200Plan.changed }
    }
    #else
    // iPadOS authenticates the app at launch and restricts the user client
    // to the signing team. The DEXT checks the caller's actual entitlements
    // and pinned application identifier on every method and memory mapping.
    static func checkIdentity() throws {
        #if targetEnvironment(simulator)
        throw SD200Plan.changed
        #else
        guard Bundle.main.bundleIdentifier == DeskHostIdentity.identifier,
              Bundle.main.object(forInfoDictionaryKey:"SD200NativeDesk") as? Bool == true,
              Bundle.main.object(forInfoDictionaryKey:"SD200AcquisitionDriver") as? Bool == true,
              Bundle.main.object(forInfoDictionaryKey:"SD200DeskLinkVersion") as? Int == TopazClient.version
        else { throw SD200Plan.changed }
        #endif
    }
    #endif

    static func serialized<T>(_ work: () throws -> T) throws -> T {
        guard gate.try() else { throw SD200Plan.changed }
        defer { gate.unlock() }
        #if os(macOS)
        return try FleetNative.coordinator.withLegacy {try FleetNative.legacy.scope(work)}
        #else
        return try PadDriverAccess.shared.perform(work)
        #endif
    }

    static func link() throws -> DeskLink {
        try SD200Plan.checkedHost()
        return try serialized {
            let chassis = try Chassis.scan()
            #if os(iOS)
            try chassis.verifyTunnelMembers()
            #endif
            let status = try DeskDiscovery.decode(chassis)
            guard DeskDiscovery.eligible(status) == nil else { throw SD200Plan.changed }
            let a = try TopazClient.a.linkState(chassis)
            let b = try TopazClient.b.linkState(chassis)
            guard a.authorized, b.authorized, try Chassis.scan() == chassis else { throw SD200Plan.changed }
            let proof = DeskLink(version: TopazClient.version, entries: [a.registryID,b.registryID],
                                 services: chassis.cards.compactMap(\.serviceID), consumed: [a.consumed,b.consumed])
            guard proof.matches(status) else { throw SD200Plan.changed }
            return proof
        }
    }

    static func analogPaths() throws -> SD200AnalogPaths {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let paths=SD200AnalogPaths(target)
        guard try InstrumentStatus.scan().cards==target.cards else { throw SD200Plan.changed }
        return paths
    }

    // Read only existing receipts. Do not schedule an acquisition or
    // make a new table request if either card is incomplete.
    static func frontDetail(_ name:String) throws -> FrontDiagnostics {
        guard name=="A" || name=="B" else {throw SD200Plan.changed}
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        guard target.tables==2,target.adjusted==2,target.frontTests==2 else {throw SD200Plan.changed}
        let profiles=try SD200Plan.profiles(in:target)
        guard profiles.count==2,try SD200Plan.trims(in:target,profiles:profiles).count==2
        else {throw SD200Plan.changed}
        let fronts=try SD200Plan.reports(in:target,profiles:profiles).filter{$0.test == .front}
        let i=name=="A" ? 0:1
        guard fronts.count==2,fronts[i].card==name,
              let detail=FrontDiagnostics(fronts[i],profile:profiles[i]),
              detail.registryID==target.cards[i].identity,detail.version==target.version,
              try InstrumentStatus.scan().cards==target.cards else {throw SD200Plan.changed}
        return detail
    }

    // Read one verified calibration cache. There is no acquisition request
    // or system-extension selector for the TRIG BNC preview.
    static func previewBNC(_ request:TomicBNCRequest) throws -> TomicBNCPreview {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let index=request.card=="A" ? 0:1
        guard target.cards.indices.contains(index),index<target.tables else {throw SD200Plan.changed}
        let table=try SD200Plan.cachedTable(request.card,in:target)
        guard let profile=TomicProfile(table,card:request.card,registryID:target.cards[index].identity),
              profile.version==target.version, let result=TomicBNCPreview(request,profile:profile),
              try InstrumentStatus.scan().cards==target.cards else {throw SD200Plan.changed}
        return result
    }

    // Read the two existing signed-host caches. This command is deliberately
    // separate from the acquisition dispatcher and never submits a plan.
    static func previewThresholdSteps(_ request:ThresholdRequest,position:TomicPosition = .zero,
                                 acquisition:ThresholdAcquisition = .stream) throws -> (steps:ThresholdSteps,adc:ThresholdADC?) {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        guard target.tables==2,target.adjusted==2,target.frontTests==2 else {throw SD200Plan.changed}
        let profiles=try SD200Plan.profiles(in:target)
        guard try SD200Plan.trims(in:target,profiles:profiles).count==2 else {throw SD200Plan.changed}
        let reports=try SD200Plan.reports(in:target,profiles:profiles)
        let i=request.card=="A" ? 0:1
        guard profiles.count==2,reports.filter({$0.test == .front}).count==2,
              let preset=TomicFrontPreset(snapshot:target.cards[i].probe),
              let p=profiles[i].qualified(preset),p.registryID==target.cards[i].identity,
              p.version==target.version else {throw SD200Plan.changed}
        guard let steps=ThresholdSteps.resolve(request,profile:p,preset:preset,position:position,acquisition:acquisition),
              steps.selected.choice(for:request,profile:p,preset:preset,position:position,acquisition:acquisition) != nil else {
            throw ScopeError(L("No safe match. Check the span, offset and rearm level."))
        }
        let adc=ThresholdADC.resolve(steps.selected,request:request,profile:p,preset:preset,
                                     position:position,acquisition:acquisition)
        guard try InstrumentStatus.scan().cards==target.cards else {throw SD200Plan.changed}
        return (steps,adc)
    }

    /// Status is the same passive IORegistry scan used for the host CLI.
    static func read(_ args: [String]) throws -> Data {
        guard ScopeHost.accepts(args) else { throw SD200Plan.changed }
        if args == ["status"] { return try JSONEncoder().encode(Chassis.scan()) }
        try SD200Plan.checkedHost()
        return try serialized {
            let encoder=JSONEncoder()
            if let role=TopazClient.allCases.first(where: { $0.previewCommand==args[0] }) {
                let frame=try role.single(args[1])
                guard frame.verified else { throw SD200Plan.changed }
                return try encoder.encode(frame)
            }
            guard let role=TopazClient(rawValue:args[1]) else { throw SD200Plan.changed }
            switch args[0] {
            case "fifo":
                let frame=try role.cached(normal:args[2]=="normal")
                guard frame.verified else { throw SD200Plan.changed }
                return try encoder.encode(frame)
            case "dma-wave":
                let wave=try role.wave()
                guard wave.payloadQualified else { throw SD200Plan.changed }
                return try encoder.encode(wave)
            default: throw SD200Plan.changed
            }
        }
    }

    /// One signed, serialized readback per operation. The driver checks
    /// the caller on each open. Changes to either service or its published
    /// state invalidate both reports. Nothing is reused on the next call.
    static func captureFronts(_ target:SD200Target,stream:Bool) throws -> [StreamFrontPlan] {
        try SD200Plan.checkedHost()
        return try serialized {
            let snapshot=try Chassis.scan()
            let current=try InstrumentStatus.scan(run:{ args in
                guard args==["status"] else {throw SD200Plan.changed}
                return try JSONEncoder().encode(snapshot)
            })
            guard current.cards==target.cards,target.tables==2,target.adjusted==2,
                  target.frontTests==2,target.edgeTests==0 else {throw SD200Plan.changed}
            let plans=try stream ? StreamFrontPlan.read(snapshot):TopazClient.captureFronts(snapshot)
            guard try InstrumentStatus.scan().cards==target.cards else {throw SD200Plan.changed}
            try SD200Plan.checkedHost()
            return plans
        }
    }

    static func cached(_ args:[String]) throws -> Data {
        if args==[JointGate.cache,"AB"] {
            return try serialized {try JSONEncoder().encode(TopazClient.jointGate())}
        }
        if args==[LaunchPair.cache,"AB"] {
            return try serialized { try JSONEncoder().encode(TopazClient.launchPair()) }
        }
        guard SD200Plan.acceptsCache(args), let role=TopazClient(rawValue:args[1]) else { throw SD200Plan.changed }
        return try serialized {
            let encoder=JSONEncoder()
            switch args[0] {
            case BurstReport.cache: return try encoder.encode(role.burstCache())
            case ManualReport.cache: return try encoder.encode(role.manualCache())
            case InputReport.cache: return try encoder.encode(role.inputCache())
            case TickReport.cache: return try encoder.encode(role.tickReport())
            case ComparatorStart.cache: return try encoder.encode(role.comparatorStart())
            case SenseReport.cache: return try encoder.encode(role.senseReport())
            case TomicTrimReport.cache: return try encoder.encode(role.adcTrim())
            case "calibration-cache": return try encoder.encode(role.calibration())
            case CalibrationHistory.cache: return try encoder.encode(role.calibrationHistory())
            case AnalogCapture.cache: return try encoder.encode(role.edgeRecording())
            default:
                guard let test=AnalogTest.allCases.first(where:{ $0.cacheCommand==args[0] }) else {
                    throw SD200Plan.changed
                }
                return try encoder.encode(role.analogTest(test))
            }
        }
    }

    /// Saving a failed first diagnostic is useful after the extension
    /// has latched a failure. No automatic repeat or secondary acquisition.
    static func diagnostic<T:Encodable>(_ value:T, valid:Bool, in folder:URL) throws -> Data {
        let bytes=try JSONEncoder().encode(value)
        if !valid {
            let file=folder.appendingPathComponent("failed.json")
            try bytes.write(to:file,options:.withoutOverwriting)
            throw ScopeError(L("The diagnostic stopped. First report saved in {0}",file.path))
        }
        return bytes
    }
}

extension SD200Plan {
    /// Keep the actual typed call testable without opening a user client.
    func dispatchInput<T>(_ send:(TopazClient,[String],SenseChoice,InputDepth,InputOrigin,InputWait) throws -> T) throws -> T {
        guard case .input(let name)=action,let role=TopazClient(rawValue:name),let sense,
              let wait=InputWait(inputArm,holdoff:inputHoldoff,series:inputSeries,deadline:inputDeadline,version:target.version),
              InputReport.accepts(target.cards.map(\.probe),name:name,choice:sense,
                                  depth:inputDepth,origin:inputOrigin,arm:inputArm,holdoff:inputHoldoff,series:inputSeries,deadline:inputDeadline) else {throw Self.changed}
        return try send(role,target.cards.map(\.identity),sense,inputDepth,inputOrigin,wait)
    }

    /// Caller has already rechecked the UI state and allocated a private
    /// session directory. Re-select a typed request from the current pair.
    func nativeReply(folder:URL,stop:StreamStop,monitor:SD200StreamMonitor?=nil,finite:FullReadMonitor?=nil,
                     memory:StreamMemory?=nil,previousPair:StreamMemory?=nil) throws -> Data {
        try SD200Native.serialized {
            let chassis=try Chassis.scan()
            #if os(iOS)
            try chassis.verifyTunnelMembers()
            #endif
            let encoder=JSONEncoder()
            let current=try InstrumentStatus.scan(run:{ args in
                guard args == ["status"] else { throw Self.changed }
                return try encoder.encode(chassis)
            })
            _=try arguments(before:current,folder:folder)
            guard !stop.requested else { throw Self.changed }
            let ids=["A":target.cards[0].identity,"B":target.cards[1].identity]
            let preview:@Sendable (ScopeUpdate)->Void = { item in
                monitor?.push(.init(name:item.card,index:item.index,target:item.target,
                                    divisor:item.divisor,bytes:item.data,previewClock:item.previewClock,
                                    hostBytesPerSecond:item.hostBytesPerSecond))
            }
            switch action {
            case .prepare:
                let request=try NativePrepare.selected(chassis)
                guard ids==request.ids else { throw Self.changed }
                return Data(try request.run(directory:folder).path.utf8)
            case .burst(let name):
                guard let role=TopazClient(rawValue:name) else {throw Self.changed}
                return try encoder.encode(role.receiveBurst(ids:target.cards.map(\.identity),folder:folder,trigger:trigger,depth:burstDepth,preview:finite))
            case .manual(let name),.returnStep(let name):
                guard let role=TopazClient(rawValue:name) else {throw Self.changed}
                return try encoder.encode(role.receiveManual(ids:target.cards.map(\.identity),folder:folder,change:action == .returnStep(name),position:position,round:localRound,depth:localDepth,preview:finite))
            case .input:
                return try dispatchInput { role,ids,choice,depth,origin,wait in
                    try encoder.encode(role.receiveInput(ids:ids,choice:choice,folder:folder,depth:depth,
                                                         origin:origin,arm:wait.number,holdoff:wait.holdoff,series:wait.series,deadline:wait.deadline,preview:finite))
                }
            case .gate:
                guard let trigger else {throw Self.changed}
                return try encoder.encode(TopazClient.jointGate(ids:target.cards.map(\.identity),choice:trigger))
            case .launch:
                return try encoder.encode(TopazClient.launchPair(ids:target.cards.map(\.identity)))
            case .tick(let name,let receiver):
                guard let role=TopazClient(rawValue:name) else {throw Self.changed}
                return try encoder.encode(role.tickReport(ids:target.cards.map(\.identity),receiver:receiver))
            case .startEdge(let name):
                guard let role=TopazClient(rawValue:name),let trigger else {throw Self.changed}
                return try encoder.encode(role.comparatorStart(ids:target.cards.map(\.identity),choice:trigger))
            case .sense(let name):
                guard let role=TopazClient(rawValue:name),let sense else {throw Self.changed}
                return try encoder.encode(role.senseReport(ids:target.cards.map(\.identity),choice:sense))
            case .trim(let name):
                guard let role=TopazClient(rawValue:name), let id=ids[name] else { throw Self.changed }
                let r=try role.adcTrim(confirmation:id)
                return try SD200Native.diagnostic(r,valid:r.passed,in:folder)
            case .calibration(let name):
                guard let role=TopazClient(rawValue:name), let id=ids[name] else { throw Self.changed }
                let r=try role.calibration(confirmation:id)
                return try SD200Native.diagnostic(r,valid:r.verified,in:folder)
            case .analog(let test,let name):
                guard let role=TopazClient(rawValue:name), let id=ids[name] else { throw Self.changed }
                let r=try role.analogTest(test,confirmation:id,rangeMV:rangeMV,bandMHz:bandMHz,secondPreset:secondPreset)
                return try SD200Native.diagnostic(r,valid:r.passed,in:folder)
            case .duo:
                let prior:DuoRecording?
                if let previousPair {
                    let pair=try DuoRecording.fromMemory(previousPair)
                    guard previousPair.ready,duoRound>1,let match=DeskDuoMatch(current),
                          match.round+1==duoRound,match.accepts(pair.index,[pair.a.report,pair.b.report]),
                          !match.conditioned || (try? StreamLevels.Evidence.pair(pair)) != nil
                    else {throw Self.changed}
                    prior=pair
                } else {
                    prior=try duoRound==1 ? nil:DeskDuoSession.previous(duoRound,status:current,in:Self.root())
                }
                let recordings=try TopazClient.pairedStream(ids:target.cards.map(\.identity),folder:folder,stop:stop,conditioned:conditionedDuo,seconds:duoSeconds,positions:duoPaths,sharedStart:duoStart,gateKey:duoKey,
                                                            pass:duoRound,previous:prior,memory:memory,previewScale:monitor?.useScales,preview:preview)
                switch recordings {
                case .waveform(let record): return try encoder.encode(record.index)
                case .quiet(let proof): return try encoder.encode(proof)
                }
            case .jointInput:
                guard let sense else {throw Self.changed}
                return try encoder.encode(TopazClient.jointInput(ids:target.cards.map(\.identity),folder:folder,choice:sense,listener:position,origin:inputOrigin,holdoff:inputHoldoff,depth:inputDepth,deadline:inputDeadline))
            case .joint:
                let ids=target.cards.map(\.identity)
                let reports=try jointBurst ? TopazClient.pairedBurst(ids:ids,folder:folder,trigger:trigger ?? .standard("A"),stepDepth:burstDepth,pass:jointPass,clockSeries:clockSeries,pulse:pulseClock):
                    TopazClient.pairedEdge(ids:ids,folder:folder,trigger:trigger ?? .standard("A"))
                return try JSONEncoder().encode(reports)
            case .fullEdge(let name):
                guard let role=TopazClient(rawValue:name) else { throw Self.changed }
                guard let round=fullRound else { throw Self.changed }
                let receipt=try role.fullEdge(ids:target.cards.map(\.identity),folder:folder,
                                               trigger:trigger ?? .standard(name),round:round,preview:finite)
                return try JSONEncoder().encode(receipt)
            case .edgeRecord(let name):
                guard let role=TopazClient(rawValue:name), let id=ids[name] else { throw Self.changed }
                let r=try role.edgeRecording(confirmation:id,trigger:trigger)
                return try SD200Native.diagnostic(r,valid:(try? r.verified()) != nil,in:folder)
            case .shared,.independent:
                let index:Int
                if case .independent(let n)=action { index=n } else { index=1 }
                guard let pass=FinitePass(rawValue:index) else { throw Self.changed }
                let shared=action == .shared
                let request=try DirectRequest.selected(chassis,mode:.finite,pass:pass,cached:false,shared:shared)
                guard ids==request.ids else { throw Self.changed }
                let url=try request.run(directory:folder)
                return try encoder.encode(["manifest":url.path,"mode":shared ? "shared":"finite",
                                           "round":String(index),"source":"directDMA"])
            case .depth(let label):
                let request=try DepthRequest.selected(chassis)
                guard ids==request.ids, request.label==label else { throw Self.changed }
                let url=folder.appendingPathComponent("v\(target.version)-session.json")
                let file=try request.run(manifest:url,directory:folder.appendingPathComponent("depth"))
                return try encoder.encode(file.report)
            case .stream(let name,let seconds,let round,let prior):
                let request=try RingRequest.selected(chassis,card:name,seconds:seconds,
                                                     stepKey:prior=="step" ? trigger?.key:nil,
                                                     waitKey:prior=="wait" ? sense?.key:nil,doubleWindow:prior=="wide",bulk:prior.flatMap(BulkRate.init(token:)))
                guard ids==request.ids, request.round==round, request.priorArgument==prior,
                      !stop.requested else { throw Self.changed }
                return try encoder.encode(request.capture(directory:folder,stop:stop,position:position,memory:memory,
                                                      pfi1:pfi1,lastPreviewOnly:true,previewScale:monitor?.useScales,preview:preview).report)
            }
        }
    }
}


/// One internal start on A with both cards listening. No external signal
/// or user-specified route, timing, pulse count or output path.
struct SD200LaunchRequest {
    static func validate(_ args:[String],target:SD200Target) throws {
        guard args==["desk-start-pair-disconnected"]+target.cards.map(\.identity),
              target.actions(seconds:0).contains(.launch) else {throw SD200Plan.changed}
    }
    static func run(_ args:[String]) throws -> LaunchPair {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        try validate(args,target:target)
        let result=try SD200Plan(target:target,action:.launch).run(previous:nil,stop:SD200Stop())
        guard let pair=result.startCheck,pair.verified(),result.recording==nil,result.report==nil
        else {throw SD200Plan.changed}
        return pair
    }
}

struct SD200TickRequest {
    let name:String
    let receiver:TickReceiver
    init(_ args:[String],target:SD200Target) throws {
        guard args.count==4,let source=TickReceiver.allCases.first(where:{"desk-"+$0.command==args[0]}),
              Array(args[2...3])==target.cards.map(\.identity),
              TickReport.next(target.cards.map(\.probe),receiver:source)==args[1] else {throw SD200Plan.changed}
        name=args[1]
        receiver=source
    }

    static func run(_ args:[String]) throws -> TickReport {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let r=try Self(args,target:target)
        let result=try SD200Plan(target:target,action:.tick(r.name,r.receiver)).run(previous:nil,stop:SD200Stop())
        guard let report=result.tickChecks.last,report.card==r.name,report.receiver==r.receiver,
              result.recording==nil,result.report==nil else {throw SD200Plan.changed}
        return report
    }
}

struct SD200GateRequest {
    let choice:FullTriggerChoice
    init(_ args:[String],target:SD200Target) throws {
        guard args.count==6,args[0]=="desk-"+JointGate.command,
              Array(args[1...2])==target.cards.map(\.identity),target.actions(seconds:0).contains(.gate),
              let t=FullTriggerChoice(arguments:Array(args[3...5])) else {throw SD200Plan.changed}
        choice=t
    }

    static func run(_ args:[String]) throws -> JointGate {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let request=try Self(args,target:target)
        let plan=SD200Plan(target:target,action:.gate,trigger:request.choice)
        let result=try plan.run(previous:nil,stop:SD200Stop())
        guard let pair=result.gateCheck,pair.key==request.choice.key,result.recording==nil,
              result.report==nil,pair.waveformBytes==0,!pair.phaseVerified else {throw SD200Plan.changed}
        return pair
    }
}

struct SD200ComparatorRequest {
    let name:String
    let choice:FullTriggerChoice
    init(_ args:[String],target:SD200Target) throws {
        guard args.count==7,args[0]=="desk-"+ComparatorStart.command,
              Array(args[2...3])==target.cards.map(\.identity),
              target.actions(seconds:0).contains(.startEdge(args[1])),
              let t=FullTriggerChoice(arguments:Array(args[4...6]))
        else {throw SD200Plan.changed}
        name=args[1]
        choice=t
    }
    static func run(_ args:[String]) throws -> ComparatorStart {
        try SD200Plan.checkedHost()
        let t=try SD200Target(InstrumentStatus.scan())
        let request=try Self(args,target:t)
        let plan=SD200Plan(target:t,action:.startEdge(request.name),trigger:request.choice)
        let result=try plan.run(previous:nil,stop:SD200Stop())
        guard let r=result.comparatorChecks.last,r.card==request.name,r.key==request.choice.key,
              result.recording==nil,result.report==nil else {throw SD200Plan.changed}
        return r
    }
}

struct SD200SenseRequest {
    let name:String
    let choice:SenseChoice
    init(_ args:[String],target:SD200Target) throws {
        guard args.count==7,args[0]=="desk-sense-disconnected",
              Array(args[2...3])==target.cards.map(\.identity),
              SenseReport.next(target.cards.map(\.probe))==args[1],
              let range=target.cards[args[1]=="A" ? 0:1].probe["AnalogRangeMV"],
              let selected=SenseChoice.decode(Array(args[4...6]),rangeMV:range) else {throw SD200Plan.changed}
        name=args[1]
        choice=selected
    }

    static func run(_ args:[String]) throws -> SenseReport {
        try SD200Plan.checkedHost()
        let t=try SD200Target(InstrumentStatus.scan())
        let r=try Self(args,target:t)
        let plan=SD200Plan(target:t,action:.sense(r.name),sense:r.choice)
        let result=try plan.run(previous:nil,stop:SD200Stop())
        guard let report=result.centerChecks.last,report.card==r.name,
              result.recording==nil,result.report==nil else {throw SD200Plan.changed}
        return report
    }
}

/// Run the exact same conditioned stream action as the local workbench.
/// A creates a private session, B can only use the previous session's UUID.
/// Two consecutive single-card runs, using ScopeDesk's exact RAM receiver.
/// File publication, when requested, starts only after both cards have closed.
/// The report distinguishes PCI/DMA, delivery to the process and wall times.
struct SD200RAMStream {
    static let command="desk-ram-stream-disconnected"
    static let probeCommand="desk-pfi1-burst"
    struct ProbeRequest {
        let cards,wiring:String
        var factor:Int {wiring.hasPrefix("p6139b-") ? 10:1}
        init(_ args:[String]) throws {
            guard (5...6).contains(args.count),args[0]==SD200RAMStream.probeCommand,
                  ["A","B","AB"].contains(args[3]),
                  ["open","coax-ch0","coax-ch1","p6139b-open","p6139b-ch0","p6139b-ch1"].contains(args[4]),
                  args.count==5 || args[5]=="--save" else {throw SD200Plan.changed}
            cards=args[3]
            wiring=args[4]
        }
    }

    struct Member:Encodable {
        let budget:RingBudget
        let clock:RingClock
        let preview:SD200StreamMonitor.Receipt
        let hostBytesPerSecond:Int?
        let elapsedUS:Int
        let status:RingReport
        let pfi1:StreamProbe.Burst?
    }

    struct Result:Encodable {
        let storage="memory"
        let simultaneous:Bool
        let records:[Member]
        let storedBytes:Int
        let archiveID:String?
        let archiveUS:Int?
        let archiveTiming:StreamSaveTiming?
        let pair:DuoRecording.Index?
        let outputCards,wiring:String?
    }

    struct Mode {
        let seconds:Int
        let layout:RingLayout
        let both,shared:Bool
        let token:String

        init(_ token:String) throws {
            self.token=token
            if token=="1s-wide" || BulkRate(token:token) != nil {
                let rate=BulkRate(token:token)
                seconds=rate?.seconds ?? 1
                layout=rate.map(RingLayout.init(bulk:)) ?? .wide
                both=false
                shared=false
                return
            }
            let paired=token.hasPrefix("duo-")
            let pulse=paired && token.hasSuffix("-pxi0")
            let value=token.dropFirst(paired ? 4:0).dropLast(pulse ? 5:0)
            guard let duration=Int(value),String(duration)==value,
                  paired ? RingReport.duoSelector(duration,version:SD200Target.versionNumber,sharedStart:pulse) != nil :
                           RingReport.durations.contains(duration)
            else {throw SD200Plan.changed}
            seconds=duration
            layout = .ordinary
            both=paired
            shared=pulse
        }

        func plan(for target:SD200Target,card:String,session:UUID,probe:ProbeRequest?=nil) throws -> SD200Plan {
            if let probe {
                guard seconds==1,!both,!shared,layout == .ordinary,target.version>=291,
                      PFI1Burst.ready(target.cards.map(\.probe))==probe.factor
                else {throw SD200Plan.changed}
            } else {
                guard target.cards.allSatisfy({RingFront.settings($0.probe)==1000}) else {throw SD200Plan.changed}
            }
            if both {
                guard card=="A",target.nextDuoRound==nil,target.actions(seconds:0).contains(.duo),
                      RingReport.duoSelector(seconds,version:target.version,sharedStart:shared) != nil else {
                    throw SD200Plan.changed
                }
                let p=SD200Plan(target:target,action:.duo,duoSeconds:seconds,duoStart:shared)
                guard p.conditionedDuo else {throw SD200Plan.changed}
                return p
            }
            let cmd=layout.hasFrontClock(seconds,version:target.version)
                ? "desk-monitor-disconnected":"desk-front-stream-disconnected"
            let ids=target.cards.map(\.identity)
            let words=[cmd,card]+ids+[token]+(card=="A" ? []:[session.uuidString])
            let request=try SD200FrontStreamRequest(words,target:target)
            guard request.position == .zero,request.trigger==nil,request.sense==nil,request.action.seconds==seconds,
                  request.action.bulkRate==layout.bulk else {throw SD200Plan.changed}
            var plan=SD200Plan(target:target,action:request.action)
            plan.pfi1=probe?.cards.contains(card)==true
            return plan
        }
    }

    private static func member(_ view:SD200StreamMonitor.Display,file:RingFile,elapsed:Int) throws -> Member {
        let r=file.report
        let p=SD200StreamMonitor.Receipt(view)
        guard let front=r.front,front.loadMask==0,front.acMask==0,r.stimulus==nil,
              p.card==r.card,p.index==r.logicalWindows-1,p.target==r.layout.logicalLimit(r.seconds),
              p.divisor==r.divisor,file.matchesLastPreview(view.window.bytes) else {throw SD200Plan.changed}
        if r.normalInputClock {
            guard p.matches(r) else {throw SD200Plan.changed}
        } else {
            guard p.clock==nil,p.codes.count==4,p.bins.count==4,p.bins.allSatisfy({$0.count==128}),
                  p.estimates==nil ? p.binding==nil && p.tableSHA256==nil :
                      p.estimates?.count==4 && p.binding==front.binding && p.tableSHA256==front.tableSHA256
            else {throw SD200Plan.changed}
        }
        guard view.window.hostBytesPerSecond==r.hostBytesPerSecond else {throw SD200Plan.changed}
        return Member(budget:file.budget,clock:file.clock,preview:p,hostBytesPerSecond:r.hostBytesPerSecond,elapsedUS:elapsed,
                      status:r,pfi1:r.front?.pfi1==nil ? nil:try StreamProbe.Burst.measure(file))
    }

    static func run(_ args:[String],stop:SD200Stop) throws -> Result {
        let probe=args.first==probeCommand ? try ProbeRequest(args):nil
        guard probe != nil || ((4...5).contains(args.count) && args[0]==command &&
              (args.count==4 || args[4]=="--save")) else {throw SD200Plan.changed}
        let mode=try Mode(probe==nil ? args[3]:"1"),ids=Array(args[1...2]),save=args.last=="--save"
        try SD200Plan.checkedHost()
        try StreamMemory.require(RingWriter.requiredMemory(seconds:mode.seconds,both:true,layout:mode.layout))
        var memory=StreamMemory()
        var records=[Member]()
        var pair:DuoRecording.Index?
        let initial=try SD200Target(InstrumentStatus.scan())
        func now()->UInt64 {DispatchTime.now().uptimeNanoseconds}
        for (i,name) in (mode.both ? ["A"]:["A","B"]).enumerated() {
            guard !stop.requested else {break}
            let t=try SD200Target(InstrumentStatus.scan())
            guard t.cards.map(\.attachment)==initial.cards.map(\.attachment),t.cards.map(\.identity)==ids
            else {throw SD200Plan.changed}
            if i==1 {memory=try memory.continuingOnB()}
            let plan=try mode.plan(for:t,card:name,session:memory.id,probe:probe)
            guard let monitor=SD200StreamMonitor(plan.action,duoSeconds:plan.duoSeconds,conditionedDuo:plan.conditionedDuo)
            else {throw SD200Plan.changed}
            let start=now()
            let result=try plan.run(previous:i==0 ? nil:memory.folder,stop:stop,monitor:monitor,memory:memory)
            let elapsed=Int((now()-start)/1000)
            let views=monitor.display()
            guard memory.ready,result.folder==memory.folder else {throw SD200Plan.changed}
            if mode.both {
                guard case .duo(let joined,_,_,_,_)?=result.recording,views.count==2,
                      joined.index.duration==mode.seconds,joined.index.timing.triggerShared==mode.shared,
                      try DuoRecording.fromMemory(memory).index==joined.index else {throw SD200Plan.changed}
                pair=joined.index
                for (view,file) in zip(views,[joined.a,joined.b]) {
                    records.append(try member(view,file:file,elapsed:elapsed))
                }
            } else {
                guard views.count==1,case .stream(let file,_,_,_)?=result.recording,
                      let stored=memory.wave(name),stored.report==file.report,file.report.layout==mode.layout
                else {throw SD200Plan.changed}
                records.append(try member(views[0],file:file,elapsed:elapsed))
                if file.report.stoppedEarly {break}
            }
        }
        guard !records.isEmpty else {throw SD200Plan.changed}
        var saved:Int?
        var timing:StreamSaveTiming?
        if save {
            let start=now()
            let progress=StreamSaveProgress()
            try memory.saveVerified(to:SD200Plan.root().appendingPathComponent(memory.id.uuidString,isDirectory:true),progress:progress)
            timing=progress.timing
            saved=Int((now()-start)/1000)
        }
        return Result(simultaneous:mode.both,records:records,storedBytes:memory.byteCount,
                      archiveID:save ? memory.id.uuidString:nil,archiveUS:saved,archiveTiming:timing,pair:pair,
                      outputCards:probe?.cards,wiring:probe?.wiring)
    }
}

/// A second frontend may use the signed host over two anonymous pipes.
/// Only canonical arguments generated by a fresh, eligible stream plan
/// are accepted. No path, selector, credit or DMA address comes from stdin.
enum SD200MemoryHost {
    static func plan(_ args:[String],target:SD200Target) throws -> SD200Plan {
        if (7...12).contains(args.count),args[0]=="stream-disconnected",
           ["A","B"].contains(args[1]),let seconds=Int(args[2]),let round=Int(args[6]),
           args[3]==target.cards[0].identity,args[4]==target.cards[1].identity {
            let key=args.count>7 ? args[7]:nil
            let action=SD200Action.stream(args[1],seconds,round,key)
            guard target.actions(seconds:seconds).contains(action) else {throw SD200Plan.changed}
            if key=="wait" {
                let board=target.cards[args[1]=="A" ? 0:1].probe
                guard let sense=RingStep.inputChoice(Array(args.dropFirst(8)),board:board)
                else {throw SD200Plan.changed}
                return SD200Plan(target:target,action:action,sense:sense)
            }
            if key=="step" {
                guard args.count==9,let n=RingStep.tokenKey(args[8]),let t=FullTriggerChoice(key:n)
                else {throw SD200Plan.changed}
                return SD200Plan(target:target,action:action,trigger:t)
            }
            guard let p=TomicPosition(arguments:Array(args.dropFirst(8))) else {throw SD200Plan.changed}
            return SD200Plan(target:target,action:action,position:p)
        }
        guard (4...19).contains(args.count),Array(args[1...2])==target.cards.map(\.identity),
              target.actions(seconds:0).contains(.duo) else {throw SD200Plan.changed}
        if args[0]==DuoRecording.nextCommand {
            guard args.count==5,let round=Int(args[4]),round>1,target.nextDuoRound==round
            else {throw SD200Plan.changed}
            return SD200Plan(target:target,action:.duo,duoSeconds:20,duoRound:round)
        }
        guard args[0]==DuoRecording.command || args[0]==DuoRecording.frontCommand,
              let (seconds,paths,start,edge,level,step)=DuoPositions.capture(
                  Array(args.dropFirst(4)),conditioned:args[0]==DuoRecording.frontCommand)
        else {throw SD200Plan.changed}
        return SD200Plan(target:target,action:.duo,trigger:edge,duoPaths:paths,
                         duoSeconds:seconds,duoStart:start,duoLevel:level,duoStep:step)
    }

    static func run(_ request:[String],stop:SD200Stop) throws {
        let input=FileHandle.standardInput,output=FileHandle.standardOutput
        func pipe(_ handle:FileHandle)->Bool {
            var info=stat()
            return fstat(handle.fileDescriptor,&info)==0 && info.st_mode&S_IFMT==S_IFIFO
        }
        let forward=request.first==SD200PreviewPipe.forwardCommand
        let live=forward || request.first==SD200PreviewPipe.command
        guard (7...22).contains(request.count),live || request[0]==StreamMemory.pipeCommand,
              let id=UUID(uuidString:request[1]),id.uuidString==request[1],
              pipe(input),pipe(output),fcntl(output.fileDescriptor,F_SETNOSIGPIPE,1) != -1
        else {throw SD200Plan.changed}
        try SD200Plan.checkedHost()
        let status=try InstrumentStatus.scan(),args=Array(request.dropFirst(3))
        let plan=try plan(args,target:SD200Target(status))
        var memory=StreamMemory(id:id)
        guard try plan.arguments(before:status,folder:memory.folder)==args else {throw SD200Plan.changed}
        var prior:StreamMemory?
        let part:StreamMemory.Part
        func receive(_ source:StreamMemory,_ kind:StreamMemory.Part) throws {
            _=try source.receive(kind,reply:false) {try StreamMemory.exactRead(input,count:$0)}
            try source.seal()
        }
        switch plan.action {
        case .stream("A",_,_,_):
            guard request[2]=="-" else {throw SD200Plan.changed}
            part = .a
        case .stream("B",_,_,_):
            guard request[2]=="-" else {throw SD200Plan.changed}
            part = .b
            try receive(memory,.a)
            memory=try memory.continuingOnB()
        case .duo:
            part = .pair
            if request[2] != "-" {
                guard plan.duoRound>1,let token=UUID(uuidString:request[2]),token.uuidString==request[2],token != id
                else {throw SD200Plan.changed}
                let source=StreamMemory(id:token)
                try receive(source,.pair)
                prior=source
            }
        default:throw SD200Plan.changed
        }
        try SD200PreviewPipe.finishRequest(input,live:live,forward:forward)
        guard !stop.requested else {throw SD200Plan.changed}
        let monitor=live ? plan.streamPreview(forward:forward):nil
        guard !live || monitor != nil else {throw SD200Plan.changed}
        let frames=forward ? RingForwarder(output,stop:{stop.request()}):nil
        if let frames {try memory.forward(to:frames)}
        try output.write(contentsOf:SD200PreviewPipe.ready(live:live,forward:forward))
        let reply=try SD200PreviewPipe.whileCapturing(output,id:id,monitor:monitor,stop:stop,frames:frames) {
            try plan.nativeReply(folder:memory.folder,stop:stop,monitor:monitor,memory:memory,previousPair:prior)
        }
        try memory.seal()
        try memory.send(part,result:reply,forwarded:frames?.finish()) {try output.write(contentsOf:$0)}
    }
}

struct SD200FrontStreamRequest {
    let action:SD200Action
    let monitored:Bool
    let name:String
    let previous:UUID?
    let position:TomicPosition
    let trigger:FullTriggerChoice?
    let sense:SenseChoice?
    init(_ args:[String],target:SD200Target) throws {
        monitored=args.first=="desk-monitor-disconnected"
        guard (5...10).contains(args.count),monitored || args[0]=="desk-front-stream-disconnected",
              Array(args[2...3])==target.cards.map(\.identity) else {throw SD200Plan.changed}
        let wide=args[4]=="1s-wide",bulk=BulkRate(token:args[4])
        let key=RingStep.tokenKey(args[4])
        let seconds:Int
        if wide || bulk != nil {
            guard target.version>=(bulk?.minimumVersion ?? 268),args.count==(args[1]=="A" ? 5:6),key==nil else {throw SD200Plan.changed}
            trigger=nil
            sense=nil
            seconds=bulk?.seconds ?? 1
        } else if args[4]=="40s-edge" || args[4]=="20s-edge" {
            let first=args[1]=="A" ? 5:6
            seconds=args[4]=="20s-edge" ? 20:40
            guard RingStep.waitSelector(seconds,version:target.version) != nil,
                  let choice=RingStep.inputChoice(Array(args.dropFirst(first)),board:target.cards[args[1]=="A" ? 0:1].probe)
            else {throw SD200Plan.changed}
            sense=choice
            trigger=nil
        } else if let key {
            sense=nil
            guard args.count==(args[1]=="A" ? 5:6),let choice=FullTriggerChoice(key:key) else {throw SD200Plan.changed}
            trigger=choice
            seconds=40
        } else {
            guard let n=Int(args[4]),String(n)==args[4],RingReport.clockCheck(n) || RingReport.durations.contains(n)
            else {throw SD200Plan.changed}
            trigger=nil
            sense=nil
            seconds=n
        }
        if monitored {
            guard target.version>=237,key==nil,sense==nil,
                  bulk != nil || RingReport.frontClock(seconds,version:target.version) else {throw SD200Plan.changed}
        }
        guard let round=RingReport.nextRound(target.cards.map(\.probe),card:args[1],seconds:seconds,stepKey:key,waitKey:sense?.key,doubleWindow:wide,bulk:bulk)
        else {throw SD200Plan.changed}
        name=args[1]
        if name=="A" {previous=nil}
        else {
            guard name=="B",args.count>=6,let id=UUID(uuidString:args[5]),id.uuidString==args[5]
            else {throw SD200Plan.changed}
            previous=id
        }
        guard let held=TomicPosition(arguments:Array(args.dropFirst(sense != nil ? args.count:previous==nil ? 5:6))),
              held == .zero || target.version>=125,held.acMask==0 || target.version>=138 else {throw SD200Plan.changed}
        if held.loadMask != 0 {
            guard target.version>=141,
                  let preset=TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe),
                  held.key(preset:preset.field,version:target.version) != nil else {throw SD200Plan.changed}
        }
        position=held
        if RingReport.clockCheck(seconds) {
            guard let preset=TomicFrontPreset(snapshot:target.cards[name=="A" ? 0:1].probe),
                  RingReport.clockPoint(round,key:held.ringKey(preset:preset.field,version:target.version),seconds:seconds)
            else {throw SD200Plan.changed}
        }
        action = .stream(name,seconds,round,bulk?.token ?? (wide ? "wide":sense != nil ? "wait":trigger==nil ? "front":"step"))
        guard target.actions(seconds:seconds).contains(action) else {throw SD200Plan.changed}
    }
    struct Response:Encodable {
        let sessionID:String
        let report:RingReport
        let preview:SD200StreamMonitor.Receipt?
    }
    static func run(_ args:[String]) throws -> Response {
        try SD200Plan.checkedHost()
        let t=try SD200Target(InstrumentStatus.scan())
        let request=try Self(args,target:t)
        let root=try SD200Plan.root()
        let prior=request.previous.map {root.appendingPathComponent($0.uuidString,isDirectory:true)}
        let plan=SD200Plan(target:t,action:request.action,trigger:request.trigger,sense:request.sense,position:request.position)
        let monitor=request.monitored ? SD200StreamMonitor(request.action):nil
        guard !request.monitored || monitor != nil else {throw SD200Plan.changed}
        let result=try plan.run(previous:prior,stop:SD200Stop(),monitor:monitor)
        let report:RingReport
        if case .stream(let file,_,_,_)?=result.recording {
            guard result.noStart==nil,file.url.deletingLastPathComponent().standardizedFileURL.path==result.folder.path
            else {throw SD200Plan.changed}
            report=file.report
        } else {
            guard result.recording==nil,request.sense != nil,let r=result.noStart,r.validNoStart else {throw SD200Plan.changed}
            report=r
        }
        guard report.stimulus?.internalKey==request.trigger?.key,report.stimulus?.waitKey==request.sense?.key,
              report.card==request.name,
              report.front?.steps(version:t.version)==[request.position.first,request.position.second],
              report.front?.acMask==request.position.acMask,report.front?.loadMask==request.position.loadMask,
              result.folder.deletingLastPathComponent().standardizedFileURL.path==root.path,
              let id=UUID(uuidString:result.folder.lastPathComponent),
              request.previous==nil || request.previous==id else {throw SD200Plan.changed}
        var preview:SD200StreamMonitor.Receipt?
        if let monitor {
            let views=monitor.display()
            guard views.count==1 else {throw SD200Plan.changed}
            let receipt=SD200StreamMonitor.Receipt(views[0])
            guard receipt.matches(report) else {throw SD200Plan.changed}
            preview=receipt
        }
        return Response(sessionID:id.uuidString,report:report,preview:preview)
    }
}

struct SD200BurstRequest {
    let name:String
    let trigger:FullTriggerChoice?
    let depth:InputDepth
    init(_ args:[String],target:SD200Target) throws {
        guard args.count>=4,args[0]=="desk-burst-disconnected",
              Array(args[2...3])==target.cards.map(\.identity),
              BurstReport.next(target.cards.map(\.probe))==args[1],
              target.actions(seconds:0).contains(.burst(args[1])) else {throw SD200Plan.changed}
        name=args[1]
        (trigger,depth)=try BurstReport.arguments(Array(args.dropFirst(4)),version:target.version)
        guard let preset=BurstSource.localPreset(target.cards[name=="A" ? 0:1].probe),
              (trigger ?? .standard(name)).allowed(rangeMV:preset.rangeMV)
        else {throw SD200Plan.changed}
    }
    struct Response:Encodable {
        let sessionID:String
        let result:BurstResult
    }
    static func run(_ args:[String]) throws -> Response {
        try SD200Plan.checkedHost()
        let t=try SD200Target(InstrumentStatus.scan())
        let r=try Self(args,target:t)
        let plan=SD200Plan(target:t,action:.burst(r.name),trigger:r.trigger,burstDepth:r.depth)
        let result=try plan.run(previous:nil,stop:SD200Stop())
        guard let last=result.bursts.last,last.card==r.name,
              case .burst(let file,0)?=result.recording,file.source.card==r.name,file.records.count==r.depth.rawValue,
              file.source.trigger==(r.trigger ?? .standard(r.name)),last.fields["InputKey"]==file.source.trigger.key
        else {throw SD200Plan.changed}
        return Response(sessionID:result.folder.lastPathComponent,
                        result:BurstResult(report:last,recording:file.report))
    }
}

/// Dedicated receive-only mode for one 10x P6139B on A/CH0. The wiring
/// declaration is made by the operator; the instrument cannot sense it.
/// Both inputs of B stay open. B's independent pair is the negative control.
/// Use the fixed local reference hardware path, never the PFI pulse/stream path.
struct SD200PassiveProbeRequest {
    static let command="desk-p6139b-buffer"
    let ids:[String]
    let round:Int
    let wiring:String

    init(_ args:[String],target:SD200Target) throws {
        guard args.count==5,args[0]==Self.command,
              Array(args[1...2])==target.cards.map(\.identity),
              let n=Int(args[3]),String(n)==args[3],(1...4).contains(n),
              args[4]==(n==1 ? "open":"only-a0-10x")
        else {throw SD200Plan.changed}
        ids=Array(args[1...2])
        round=n
        wiring=args[4]
        _=try plan(target,card:"A")
    }

    func plan(_ target:SD200Target,card:String) throws -> SD200Plan {
        let rows=target.cards.map(\.probe)
        guard (292...309).contains(target.version),!target.cold,!target.hasLiveHistory,target.otherTunnelFunctions==0,
              target.tables==2,target.adjusted==2,target.frontTests==2,target.edgeTests==0,
              target.cards.map(\.identity)==ids,["A","B"].contains(card),
              let preset=TomicFrontPreset(rangeMV:1000,bandMHz:300,version:target.version),
              let key=TomicPosition.zero.localKey(preset:preset.field,version:target.version),
              ManualReport.largeBuffer(version:target.version,key:key,depth:.two),
              rows.allSatisfy({ row in
                  TomicFrontPreset(snapshot:row)==preset && row["PCICommand"]==0 &&
                  !row.keys.contains { $0.hasPrefix("PFI1") || $0.hasPrefix("Ring") } &&
                  (row["InputKey"]==nil || (row["InputKey"]==key && row["InputRecords"]==2 &&
                    row["InputRestored"]==1 && row["ManualReceiver"]==0x3c076))
              }),
              ManualReport.next(rows,round:round)==card,
              target.actions(seconds:4).contains(.manual(card))
        else {throw SD200Plan.changed}
        let fixed=SD200Plan(target:target,action:.manual(card),position:.zero,localDepth:.two)
        guard !fixed.pfi1,fixed.localRound==round,fixed.position == .zero,
              fixed.trigger==nil,fixed.sense==nil else {throw SD200Plan.changed}
        return fixed
    }

    struct Receipt:Encodable {
        let version,round:Int
        let registryIDs:[String]
        let declaredWiring,card,file:String
        let probeFactor:Int?
        let inputOhms=1000000, rangeMVpp=1000, bandwidthMHz=300
        let coupling="DC", offsetMV=0, pfiOutputRequested=false, wiringVerified=false
        let result:ManualResult
    }

    static func run(_ args:[String]) throws -> [Receipt] {
        try SD200Plan.checkedHost()
        var target=try SD200Target(InstrumentStatus.scan())
        let request=try Self(args,target:target)
        let fronts=try SD200Native.captureFronts(target,stream:false)
        guard fronts.count==2 else {throw SD200Plan.changed}
        var receipts=[Receipt]()
        for (index,name) in ["A","B"].enumerated() {
            let fixed=try request.plan(target,card:name)
            let capture=try fixed.run(previous:nil,stop:SD200Stop())
            let after=try SD200Target(capture.status)
            guard after.otherTunnelFunctions==0,after.cards.map(\.identity)==request.ids,
                  let report=capture.manuals.first(where:{$0.card==name}),
                  report.round==request.round,report.depth == .two,report.position == .zero,
                  report.change==nil,report.rangeMV==1000,report.bandMHz==300,
                  report.tableSHA256==fronts[index].table.sha256,
                  report.fields["InputRestored"]==1,report.fields["ManualReceiver"]==0x3c076,
                  case .manual(let recording,0)?=capture.recording,
                  try SD200Native.captureFronts(after,stream:false)==fronts
            else {throw SD200Plan.changed}
            let file=capture.folder.appendingPathComponent(name+".pxmanual")
            let receipt=Receipt(version:target.version,round:request.round,registryIDs:request.ids,
                declaredWiring:request.wiring,card:name,file:file.path,
                probeFactor:index==0 && request.round>1 ? 10:nil,
                result:ManualResult(report:report,recording:recording.report))
            try JSONEncoder().encode(receipt).write(to:capture.folder.appendingPathComponent("probe-input.json"),
                                                     options:.withoutOverwriting)
            receipts.append(receipt)
            target=after
        }
        return receipts
    }
}

/// Two P6139Bs on distinct cards. A1 is left open for the internal bias
/// stimulus. No front-panel signal is generated. PXI_Trig0 is driven only
/// by A in the verified joint series. The external inputs are A0 and B1.
/// The v292 series path requires the 20 MHz filter, including on the probes.
/// A same-node observation is required before a relative phase experiment.
struct SD200DualProbeRequest {
    static let command="desk-p6139b-pair"
    static let declarations=["open","same-a0-b1-10x","split-a0-b1-10x","swap-a0-b1-10x"]
    static let sidecar="paired-probes.json"
    static let edge=FullTriggerChoice(input:1,rising:true,levelMV:0)!
    let round:Int
    let ids:[String]
    let previous:UUID?

    init(_ args:[String],target:SD200Target) throws {
        guard (5...6).contains(args.count),args[0]==Self.command,
              let n=Int(args[3]),(1...4).contains(n),args[3]==String(n),
              args[4]==Self.declarations[n-1],args.count==(n==1 ? 5:6)
        else {throw SD200Plan.changed}
        round=n
        ids=Array(args[1...2])
        previous=n==1 ? nil:UUID(uuidString:args[5])
        guard n==1 || previous?.uuidString==args[5] else {throw SD200Plan.changed}
        _=try plan(target)
    }

    func plan(_ target:SD200Target) throws -> SD200Plan {
        let rows=target.cards.map(\.probe)
        guard (292...309).contains(target.version),!target.cold,!target.hasLiveHistory,target.otherTunnelFunctions==0,
              target.tables==2,target.adjusted==2,target.frontTests==2,target.edgeTests==0,
              target.cards.map(\.identity)==ids,Set(ids).count==2,
              let fixed=TomicFrontPreset(rangeMV:1000,bandMHz:20,version:target.version),
              rows.allSatisfy({ row in
                  TomicFrontPreset(snapshot:row)==fixed && row["PCICommand"]==0 &&
                  !row.keys.contains { $0.hasPrefix("Osc") || $0.hasPrefix("PFI1") || $0.hasPrefix("Ring") || $0.hasPrefix("Input") }
              }),
              JointSeriesPass.next(rows)==round,
              round==1 || PairedAnalogTrial.committed(rows,expected:Self.edge,burst:true),
              target.actions(seconds:0).contains(.joint) else {throw SD200Plan.changed}
        let plan=SD200Plan(target:target,action:.joint,trigger:Self.edge,burstDepth:.four,
                           jointBurst:true,jointPass:round)
        guard !plan.pfi1,plan.sense==nil,plan.position == .zero else {throw SD200Plan.changed}
        return plan
    }

    struct Receipt:Codable,Equatable {
        let command:String
        let version,round:Int
        let registryIDs,bindings:[String]
        let file,declaredWiring:String
        let previousSession:String?
        let externalInputs:[String]
        let inputOhms,rangeMVpp,bandwidthMHz:Int
        let coupling,internalStep,backplane:String
        let pfiOutputRequested,wiringVerified,relativeDelayVerified:Bool
        let referenceTicks:[[UInt64]]
        let dataSHA256:[[String]]
    }

    static func receipt(_ file:PairedAnalogFile,url:URL,round:Int,prior:String?,ids:[String]) throws -> Receipt {
        let source=file.header.source
        let series=try JointSeriesPass.metadata(source,file.checks)
        guard source.source=="directDMA",source.sharedBurst,source.stepLayout?.depth == .four,
              file.checks.burstTrigger==edge,file.checks.spacings.count==6,
              (1...4).contains(round),series.count==2,series.allSatisfy({$0.number==round}),
              let bindings=source.bindings,bindings.count==2,Set(bindings).count==2,
              [source.a.table.registryID,source.b.table.registryID]==ids,
              [source.a.front,source.b.front].allSatisfy({ $0.rangeMV==1000 && $0.bandMHz==20 }),
              (round==1)==(prior==nil),url.lastPathComponent==PairedAnalogTrial.filename
        else {throw SD200Plan.changed}
        return Receipt(command:command,version:source.a.table.version,round:round,registryIDs:ids,bindings:bindings,
                       file:url.path,declaredWiring:declarations[round-1],previousSession:prior,
                       externalInputs:round==1 ? []:["A0:10x","B1:10x"],inputOhms:1_000_000,
                       rangeMVpp:1000,bandwidthMHz:20,coupling:"DC",internalStep:"A1 rising 0 mV",
                       backplane:"PXI_Trig0",pfiOutputRequested:false,wiringVerified:false,
                       relativeDelayVerified:false,
                       referenceTicks:[file.checks.recordsA,file.checks.recordsB].map{$0.map(\.reference)},
                       dataSHA256:file.header.summaries.map(\.dataSHA256))
    }

    func checkPrior(_ target:SD200Target) throws {
        guard let previous else {return}
        let folder=try SD200Plan.root().appendingPathComponent(previous.uuidString)
        let url=folder.appendingPathComponent(PairedAnalogTrial.filename)
        let doc=try JSONDecoder().decode(Receipt.self,from:Data(contentsOf:folder.appendingPathComponent(Self.sidecar)))
        let live=try target.cards.map { "0x"+String(try Chassis.driverBinding($0.registryID),radix:16) }
        guard doc.bindings==live,
              case .joint(let file,0)=try SD200Recording.open(url),
              doc == (try Self.receipt(file,url:url,round:round-1,prior:doc.previousSession,ids:ids)),
              try JointSeriesPass.metadata(file.header.source,file.checks)==JointSeriesPass.confirmed(target.cards.map(\.probe))
        else {throw SD200Plan.changed}
    }

    static func run(_ args:[String]) throws -> Receipt {
        try SD200Plan.checkedHost()
        let before=try SD200Target(InstrumentStatus.scan())
        let r=try Self(args,target:before)
        try r.checkPrior(before)
        let capture=try r.plan(before).run(previous:nil,stop:SD200Stop())
        let after=try SD200Target(capture.status)
        let rows=after.cards.map(\.probe)
        guard after.otherTunnelFunctions==0,after.cards.map(\.identity)==r.ids,
              rows.allSatisfy({$0["PCICommand"]==0 && $0["JointRestored"]==1 && $0["JointArchived"]==1}),
              PairedAnalogTrial.committed(rows,expected:edge,burst:true),
              case .joint(let file,0)?=capture.recording,
              try JointSeriesPass.metadata(file.header.source,file.checks)==JointSeriesPass.confirmed(rows)
        else {throw SD200Plan.changed}
        let url=capture.folder.appendingPathComponent(PairedAnalogTrial.filename)
        let report=try receipt(file,url:url,round:r.round,prior:r.previous?.uuidString,ids:r.ids)
        try JSONEncoder().encode(report).write(to:capture.folder.appendingPathComponent(sidecar),options:.withoutOverwriting)
        return report
    }
}

struct SD200ManualRequest {
    let position:TomicPosition
    let name:String
    let change:Bool
    let round:Int
    let depth:InputDepth
    init(_ args:[String],target:SD200Target) throws {
        change=args.first=="desk-return-disconnected"
        let more=args.first=="desk-manual-repeat-disconnected"
        let multi=args.first=="desk-manual-slots-disconnected"
        let prefix=more || multi ? 5:4
        guard args.count==prefix || ((prefix+2...prefix+4).contains(args.count) && !change && target.version>=123),
              change || more || multi || args.first=="desk-manual-disconnected",
              let offsets=TomicPosition(arguments:Array(args.dropFirst(prefix))),offsets.acMask==0 || target.version>=138,
              Array(args[2...3])==target.cards.map(\.identity) else {throw SD200Plan.changed}
        if multi {
            guard let slots=ManualReport.slotCount(args[4]),slots.localAllowed(target.version) else {throw SD200Plan.changed}
            depth=slots
        } else {depth = .two}
        if more {
            guard let n=Int(args[4]),String(n)==args[4],(2...PXIeFullPasses).contains(n) else {throw SD200Plan.changed}
            round=n
        } else {round=1}
        guard ManualReport.next(target.cards.map(\.probe),change:change,round:round)==args[1] else {throw SD200Plan.changed}
        if offsets.loadMask != 0 {
            guard let preset=TomicFrontPreset(snapshot:target.cards[args[1]=="A" ? 0:1].probe),
                  offsets.key(preset:preset.field,version:target.version) != nil
            else {throw SD200Plan.changed}
        }
        position=offsets
        name=args[1]
    }
    struct Response:Encodable {
        let sessionID:String
        let result:ManualResult
    }
    static func run(_ args:[String]) throws -> Response {
        try SD200Plan.checkedHost()
        let t=try SD200Target(InstrumentStatus.scan())
        let r=try Self(args,target:t)
        let plan=SD200Plan(target:t,action:r.change ? .returnStep(r.name):.manual(r.name),position:r.position,localDepth:r.depth)
        let result=try plan.run(previous:nil,stop:SD200Stop())
        guard let last=result.manuals.first(where:{$0.card==r.name}),last.round==r.round,last.depth==r.depth,
              (last.change != nil)==r.change,r.change || last.position==r.position
        else {throw SD200Plan.changed}
        let summary:FullAnalogAudit.Summary
        switch result.recording {
        case .manual(let file,0)? where !r.change: summary=file.report
        case .returnStep(let file,0)? where r.change: summary=file.report
        default: throw SD200Plan.changed
        }
        return Response(sessionID:result.folder.lastPathComponent,
                        result:ManualResult(report:last,recording:summary))
    }
}

struct SD200JointInputRequest {
    let depth:InputDepth
    let choice:SenseChoice
    let listener:TomicPosition
    let origin:InputOrigin
    let holdoff:InputHoldoff
    let deadline:InputDeadline
    init(_ args:[String],target:SD200Target) throws {
        guard (6...20).contains(args.count),args[0]=="desk-joint-input-disconnected",
              Array(args[1...2])==target.cards.map(\.identity),
              target.actions(seconds:0).contains(.jointInput),
              let preset=TomicFrontPreset(snapshot:target.cards[0].probe),
              let (c,b,d,at,h,limit)=PairedAnalogTrial.inputPlan(Array(args.dropFirst(3)),preset:preset,version:target.version),
              let right=TomicFrontPreset(snapshot:target.cards[1].probe),
              b.listenerKey(preset:right.field,version:target.version) != nil,
              SenseChoice(key:c.key,preset:preset,version:target.version)==c,
              c.held.localKey(preset:preset.field,version:target.version) != nil else {throw SD200Plan.changed}
        choice=c
        listener=b
        depth=d
        origin=at
        holdoff=h
        deadline=limit
    }
    struct Response:Encodable {
        let sessionID:String
        let result:PairedAnalogTrial.InputResult
    }
    static func run(_ args:[String]) throws -> Response {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let r=try Self(args,target:target)
        let plan=SD200Plan(target:target,action:.jointInput,sense:r.choice,position:r.listener,inputDepth:r.depth,inputOrigin:r.origin,inputHoldoff:r.holdoff,inputDeadline:r.deadline)
        let result=try plan.run(previous:nil,stop:SD200Stop())
        guard result.inputs.count==1,let report=result.inputs.first,
              report.card=="A",report.depth==r.depth,report.origin==r.origin,report.holdoff==r.holdoff,report.key==r.choice.key,report.rangeMV==r.choice.rangeMV else {throw SD200Plan.changed}
        let summaries:[FullAnalogAudit.Summary]
        if case .joint(let file,0)?=result.recording,file.checks.input==report {summaries=file.header.summaries}
        else if result.recording==nil {summaries=[]}
        else {throw SD200Plan.changed}
        guard summaries.count==(report.expired ? 0:2) else {throw SD200Plan.changed}
        return .init(sessionID:result.folder.lastPathComponent,result:.init(report:report,summaries:summaries))
    }
}

struct SD200InputRequest {
    let arm:Int
    let holdoff:InputHoldoff
    let series:Bool
    let deadline:InputDeadline
    let depth:InputDepth
    let origin:InputOrigin
    let name:String
    let choice:SenseChoice
    init(_ args:[String],target:SD200Target) throws {
        guard (7...16).contains(args.count),args[0]=="desk-input-disconnected",
              Array(args[2...3])==target.cards.map(\.identity),
              target.cards.count==2,["A","B"].contains(args[1]),
              let preset=TomicFrontPreset(snapshot:target.cards[args[1]=="A" ? 0:1].probe),
              let (selected,requested,position,n,hold,multi,timeout)=InputDepth.parse(Array(args.dropFirst(4)),preset:preset,version:target.version),
              InputReport.accepts(target.cards.map(\.probe),name:args[1],choice:selected,depth:requested,origin:position,arm:n,holdoff:hold,series:multi,deadline:timeout)
        else {throw SD200Plan.changed}
        arm=n
        holdoff=hold
        series=multi
        deadline=timeout
        depth=requested
        origin=position
        name=args[1]
        choice=selected
    }
    struct Response:Encodable {
        let sessionID:String
        let result:InputResult
    }
    static func run(_ args:[String]) throws -> Response {
        try SD200Plan.checkedHost()
        let t=try SD200Target(InstrumentStatus.scan())
        let r=try Self(args,target:t)
        let plan=SD200Plan(target:t,action:.input(r.name),sense:r.choice,inputDepth:r.depth,inputOrigin:r.origin,inputArm:r.arm,inputHoldoff:r.holdoff,inputSeries:r.series,inputDeadline:r.deadline)
        let result=try plan.run(previous:nil,stop:SD200Stop())
        guard let last=result.inputs.last,last.card==r.name,last.depth==r.depth,last.origin==r.origin,last.arm==r.arm,last.holdoff==r.holdoff,last.series==r.series,last.deadline==r.deadline,last.key==r.choice.key,last.rangeMV==r.choice.rangeMV else {throw SD200Plan.changed}
        let summary:FullAnalogAudit.Summary?
        if case .input(let file,0)?=result.recording,file.source.choice==r.choice { summary=file.report }
        else if result.recording==nil { summary=nil }
        else { throw SD200Plan.changed }
        guard last.expired==(summary==nil) else {throw SD200Plan.changed}
        return Response(sessionID:result.folder.lastPathComponent,
                        result:InputResult(report:last,recording:summary))
    }
}

struct SD200DeskCheck: Encodable {
    struct EndpointInfo: Encodable {
        let registryID:String
        let port, version:Int?
    }
    let transport="inProcess"
    let applicationVersion=SD200Target.versionNumber
    let endpoints:[EndpointInfo]
    let installedHost, ready:Bool
    var tables=0, reports=0, edgeWindows=0, adjusted=0
    var tickChecks:[TickReport]?
    var startCheck:LaunchPair?
    var gateCheck:JointGate?
    var comparatorChecks:[ComparatorStart]?
    var centerChecks:[SenseReport]?
    var manualChecks:[ManualReport]?
    var burstChecks:[BurstReport]?
    var inputChecks:[InputReport]?
    var screening=[TomicScreening]()
    var frontResponses=[AnalogReport.Response]()

    init(includeCache:Bool) throws {
        let inventory=try InstrumentStatus.scan()
        endpoints=inventory.cards.map { .init(registryID:$0.identity,port:$0.port,version:$0.probe["ProbeVersion"]) }
        let target=try? SD200Target(inventory)
        ready=target != nil
        installedHost=(try? SD200Plan.checkedHost()) != nil
        guard includeCache else { return }
        guard installedHost, let target, target.tables>0 else { throw SD200Plan.changed }
        let profiles=try SD200Plan.profiles(in:target)
        tables=profiles.count
        adjusted=try SD200Plan.trims(in:target,profiles:profiles).count
        startCheck=try SD200Plan.launch(in:target)
        gateCheck=try SD200Plan.gate(in:target,profiles:profiles)
        let starts=try SD200Plan.starts(in:target,profiles:profiles)
        if !starts.isEmpty {comparatorChecks=starts}
        let timer=try SD200Plan.ticks(in:target)
        if !timer.isEmpty {tickChecks=timer}
        let quiet=try SD200Plan.senses(in:target,profiles:profiles)
        if !quiet.isEmpty {centerChecks=quiet}
        let bursts=try SD200Plan.bursts(in:target,profiles:profiles)
        if !bursts.isEmpty {burstChecks=bursts}
        let local=try SD200Plan.manuals(in:target,profiles:profiles)
        if !local.isEmpty {manualChecks=local}
        let input=try SD200Plan.inputs(in:target,profiles:profiles)
        if !input.isEmpty {inputChecks=input}
        screening=profiles.map(TomicScreening.init)
        let verified=try SD200Plan.reports(in:target,profiles:profiles)
        reports=verified.count
        for report in verified where report.test == .front {
            guard let profile=profiles.first(where:{$0.card==report.card}),
                  let rows=report.frontResponse(profile) else { throw SD200Plan.changed }
            frontResponses.append(contentsOf:rows)
        }
        for name in SD200EdgeCache.cards(target) {
            let args=try SD200EdgeCache.arguments(name,target:target,before:InstrumentStatus.scan())
            let data=try SD200Plan.cacheReply(args)
            let table=try SD200Plan.cachedTable(name,in:target)
            let capture=try SD200EdgeCache.validate(data,card:name,target:target,table:table)
            edgeWindows += try capture.verified().count
        }
        guard try InstrumentStatus.scan().cards==target.cards else { throw SD200Plan.changed }
    }
}


/// Exercise the same acquisition, private storage and replay checks as
/// the instrument pane. Accept the exact ordered pair and, for B's full
/// capture, a local session UUID. No device path or destination is parsed.
struct SD200DeskAcquisition {
    let action: SD200Action
    let previous: UUID?
    let trigger: FullTriggerChoice?
    let round:Int?
    let card: String
    let duoPaths:DuoPositions
    let duoSeconds:Int
    let duoRound:Int
    let duoStart:Bool
    let duoLevel:DuoLevel?
    let duoStep:DuoStep?
    var duoKey:Int? {duoStep?.key ?? duoLevel?.key ?? trigger?.key}
    let jointBurst:Bool
    let jointPass:Int
    let stepDepth:InputDepth

    init(_ args: [String], expected: [String]) throws {
        guard (4...19).contains(args.count), args[0]=="desk-acquire-disconnected",
              expected.count==2, expected[0] != expected[1], Array(args[2...3])==expected
        else { throw SD200Plan.changed }
        var operation=args[1]
        var comparator:FullTriggerChoice?
        if operation=="duo-next" {
            guard args.count==5,let n=Int(args[4]),String(n)==args[4],(2...Int(PXIeDuoRepeatLimit)).contains(n)
            else {throw SD200Plan.changed}
            duoRound=n
            duoPaths = .zero;duoSeconds=20;duoStart=false;duoLevel=nil;duoStep=nil
        } else if operation=="duo-front" || operation=="duo" {
            duoRound=1
            guard let (seconds,paths,start,edge,level,step)=DuoPositions.capture(Array(args.dropFirst(4)),conditioned:operation=="duo-front")
            else {throw SD200Plan.changed}
            comparator=edge
            duoLevel=level
            duoStep=step
            duoPaths=paths
            duoSeconds=seconds
            duoStart=start
        } else {duoRound=1;duoPaths = .zero;duoSeconds=DuoRecording.seconds;duoStart=false;duoLevel=nil;duoStep=nil}
        var sequence:Int?
        // Legacy full-a/full-b can only ever request the first pair.
        for digitizer in ["full-a","full-b"] {
            for pass in 1...PXIeFullPasses where operation==digitizer+(pass==1 ? "":"-"+String(pass)) {
                operation=digitizer
                sequence=pass
            }
        }
        round=sequence
        jointBurst=operation=="joint-burst" || operation=="joint-series"
        if operation=="joint-series" {
            guard args.count==8,let pass=PairedAnalogTrial.seriesArgument(args[4]),
                  let edge=FullTriggerChoice(arguments:Array(args.suffix(3))),
                  edge.sharedSteps(version:TomicFrontPreset.current)
            else {throw SD200Plan.changed}
            action = .joint;card="AB";previous=nil
            jointPass=pass;stepDepth = .four;trigger=edge
            return
        }
        jointPass=0
        if jointBurst {
            let (edge,depth)=try PairedAnalogTrial.stepArguments(Array(args.dropFirst(4)),version:TomicFrontPreset.current)
            action = .joint; card="AB"; previous=nil
            trigger=edge
            stepDepth=depth
            return
        }
        stepDepth = .four
        switch (operation,args.count) {
        case ("duo",4...5), ("duo-front",4...19), ("duo-next",5): action = .duo; card="AB"; previous=nil
        case ("joint",4), ("joint",7): action = .joint; card="AB"; previous=nil
        case ("edge-a",4), ("edge-a",7): action = .edgeRecord("A"); card="A"; previous=nil
        case ("edge-b",4), ("edge-b",7): action = .edgeRecord("B"); card="B"; previous=nil
        case ("full-a",4), ("full-a",7): action = .fullEdge("A"); card="A"; previous=nil
        case ("full-b",5), ("full-b",8):
            guard let id=UUID(uuidString:args[4]), id.uuidString==args[4] else { throw SD200Plan.changed }
            action = .fullEdge("B"); card="B"; previous=id
        default: throw SD200Plan.changed
        }
        if action == .duo {
            trigger=comparator
        } else if sequence != nil || action == .joint || operation=="edge-a" || operation=="edge-b" {
            if args.count>=7 {
                guard let picked=FullTriggerChoice(arguments:Array(args.suffix(3))) else { throw SD200Plan.changed }
                trigger=picked
            } else {
                trigger = .standard(card=="AB" ? "A":card)
            }
        } else {
            trigger=nil
        }
    }

    struct Receipt: Encodable {
        let applicationVersion: Int
        let transport: String
        let action: String
        let card: String
        let sessionID: String
        let file: String
        let sections: [String]
        let pagesPerSection: Int
        let referencePage: Int
        let groupsPerSection: Int
        let tableSHA256: String
        let triggerChoice: Int?
        var receiverTableSHA256: String?
        var intervalDeltaTicks: Int64?
        var intervals:[PairedAnalogSource.Check.Spacing]?
        var jointPass:Int?
    }

    struct DuoReceipt:Encodable {
        let applicationVersion:Int
        let transport="inProcess"
        let action:String
        let card="AB"
        let sessionID,file:String
        let sections:[String]
        let pagesPerSection:Int
        let index:DuoRecording.Index?
        var noStart:DuoNoStart?=nil
    }

    // Match the saved direct stream to all four controls. A zero or
    // common range must never stand in for an independent second input.
    static func matchesDuo(_ f:RingFront,held:TomicPosition,version:Int,details:[String:String])->Bool {
        guard let steps=f.steps(version:version),steps==[held.first,held.second],
              f.acMask==held.acMask,f.loadMask==held.loadMask else {return false}
        let bands=(0...1).map {held.bandwidthMHz(f.bandsMHz[$0])[$0]}
        guard bands==f.bandwidthMHz,details["requestedRangeMV"]==(f.split ? nil:String(f.rangeMV)),
              details["requestedBandwidthMHz"]==(bands[0]==bands[1] ? String(bands[0]):nil),
              details["tableSHA256"]==f.tableSHA256,details["frontRestored"]=="true" else {return false}
        for j in 0...1 {
            let n=String(j)
            guard details["requestedRangeMV"+n]==String(f.rangesMV[j]),
                  details["preflightBandwidthMHz"+n]==String(f.bandsMHz[j]),
                  details["requestedBandwidthMHz"+n]==String(bands[j]),
                  details["coupling"+n]==held.coupling[j],
                  details["requestedImpedanceOhms"+n]==String(held.impedanceOhms[j]),
                  details["requestedOffsetMV"+n]==String(held.offsetMV(j,rangeMV:f.rangesMV[j]))
            else {return false}
        }
        return true
    }
    static func runDuo(_ args:[String],stop:StreamStop) throws -> DuoReceipt {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let request=try Self(args,expected:target.cards.map(\.identity))
        guard request.action == .duo,request.previous==nil else {throw SD200Plan.changed}
        let parent=try SD200Plan.root()
        let plan=SD200Plan(target:target,action:.duo,trigger:request.trigger,duoPaths:request.duoPaths,duoSeconds:request.duoSeconds,duoRound:request.duoRound,duoStart:request.duoStart,duoLevel:request.duoLevel,duoStep:request.duoStep)
        guard (args[1]=="duo-front" || args[1]=="duo-next")==plan.conditionedDuo else {throw SD200Plan.changed}
        let result=try plan.run(previous:nil,stop:stop)
        let folder=result.folder
        if let proof=result.duoNoStart {
            guard request.duoStart,plan.conditionedDuo,request.duoKey==proof.comparatorKey,
                  result.recording==nil,try DuoNoStart.published(folder,key:proof.comparatorKey)==proof,
                  folder.deletingLastPathComponent().standardizedFileURL.path==parent.path,
                  let uuid=UUID(uuidString:folder.lastPathComponent),uuid.uuidString==folder.lastPathComponent
            else {throw SD200Plan.changed}
            return DuoReceipt(applicationVersion:target.version,action:args[1],sessionID:uuid.uuidString,
                              file:folder.appendingPathComponent(DuoNoStart.filename).path,sections:[],pagesPerSection:0,
                              index:nil,noStart:proof)
        }
        guard let item=result.recording,case .duo(let pair,0,_,_,_)=item,
              pair.index.timing.triggerShared==request.duoStart,pair.index.timing.start?.comparatorKey==request.duoKey,
              item.sections==["A","B"],pair.index.duration==request.duoSeconds,pair.index.round==request.duoRound,pair.index.origin=="directDMA",(pair.index.fronts != nil)==plan.conditionedDuo,
              item.file.deletingLastPathComponent().standardizedFileURL.path==folder.path,
              folder.deletingLastPathComponent().standardizedFileURL.path==parent.path,
              let uuid=UUID(uuidString:folder.lastPathComponent),uuid.uuidString==folder.lastPathComponent
        else {throw SD200Plan.changed}
        for key in item.sections {
            let member=try item.selecting(key)
            let frame=try member.frame(page:1)
            guard frame.metadata.totalSamples==pair.index.groupsPerCard,frame.unit=="code",
                  frame.metadata.details["card"]==key,frame.metadata.details["sharedTrigger"]==String(request.duoStart),
                  frame.metadata.details["startRoute"]==(request.duoStart ? "PXI_Trig0":nil),
                  frame.metadata.details["startComparatorKey"]==request.duoKey.map(String.init),
                  frame.metadata.details["phaseVerified"]=="false",
                  frame.metadata.details["requestedSeconds"]==String(request.duoSeconds),
                  frame.metadata.details["divisor"]==String(pair.index.divisor),frame.channels==ScopeFrame.laneNames,
                  member.pages==item.pages else {throw SD200Plan.changed}
            if let fronts=pair.index.fronts {
                let i=key=="A" ? 0:1
                let f=fronts[i],held=plan.duoPaths[i],details=frame.metadata.details
                let validScale:Bool
                if let step=request.duoStep {
                    validScale = !member.hasScale && member.streamStart?.matches(pair.a.report)==true &&
                        details["streamInputLayout"]=="unknown" && details["levelEstimate"]==nil &&
                        details["tableInputL0"]==nil && details["startMode"]=="internalAnalogStep" &&
                        details["startInternalSteps"]=="2" && details["startPulses"]=="0" &&
                        details["startChannel"]==String(step.edge.input) &&
                        details["startDirection"]==(step.edge.rising ? "rising":"falling") &&
                        details["startLevelMV"]==SenseChoice.millivolts(step.edge.levelMV*1000)
                } else if StreamLevels.hasTwoInputs(pair.index.divisor) {
                    validScale=item.streamLevels != nil && member.streamLevels?.card==key
                } else {
                    validScale = !member.hasScale && details["streamInputLayout"]=="unknown" &&
                        details["levelEstimate"]==nil && details["tableInputL0"]==nil
                }
                guard validScale,matchesDuo(f,held:held,version:pair.index.probeVersion,details:details)
                else {throw SD200Plan.changed}
            }
        }
        return DuoReceipt(applicationVersion:target.version,action:args[1],sessionID:uuid.uuidString,file:item.file.path,
                          sections:item.sections,pagesPerSection:item.pages,index:pair.index)
    }

    static func run(_ args: [String]) throws -> Receipt {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let request=try Self(args,expected:target.cards.map(\.identity))
        let parent=try SD200Plan.root()
        guard request.action != .duo else {throw SD200Plan.changed}
        let prior=request.previous.map { parent.appendingPathComponent($0.uuidString,isDirectory:true) }
        let plan=SD200Plan(target:target,action:request.action,trigger:request.trigger,burstDepth:request.stepDepth,jointBurst:request.jointBurst,jointPass:request.jointPass)
        guard request.round==plan.fullRound else { throw SD200Plan.changed }
        let result=try plan.run(previous:prior,stop:SD200Stop())
        let folder=result.folder
        let name=request.card
        let count=request.jointBurst ? request.stepDepth.rawValue:2
        guard let item=result.recording,item.sections==(1...count).map({name+String($0)}),
              item.file.deletingLastPathComponent().standardizedFileURL.path==folder.path,
              folder.deletingLastPathComponent().standardizedFileURL.path==parent.path,
              let id=UUID(uuidString:folder.lastPathComponent),
              request.previous==nil || request.previous==id else { throw SD200Plan.changed }
        let groups:Int,table:String
        var receiverTable:String?,delta:Int64?,intervals:[PairedAnalogSource.Check.Spacing]?
        let report=result.report
        if !request.jointBurst {
            guard let report,report.test == .edge,report.card==(request.action == .joint ? "A":name)
            else {throw SD200Plan.changed}
            table=report.tableSHA256
        } else {
            guard report==nil,case .joint(let file,0)=item,file.header.source.sharedBurst,
                  file.header.source.stepLayout?.depth==request.stepDepth,
                  file.checks.spacings.count==count*(count-1)/2,file.checks.burstTrigger==request.trigger else {throw SD200Plan.changed}
            table=file.header.source.a.front.tableSHA256
            intervals=file.checks.spacings
        }
        switch (request.action,item) {
        case (.joint,.joint(let file,_)):
            guard let trigger=request.trigger,file.header.source.sharedBurst==request.jointBurst,
                  request.jointBurst || (file.checks.source?.edge==report && report?.fullChoice==trigger)
            else {throw SD200Plan.changed}
            groups=FullAnalogRecord.groups
            receiverTable=file.header.source.b.front.tableSHA256
            delta=file.checks.deltaTicks
        case (.edgeRecord,.edge(let file,_)):
            guard let choice=request.trigger,file.capture.trigger==choice,report?.shortChoice==choice,
                  report==file.capture.edge else {throw SD200Plan.changed}
            groups=2048
        case (.fullEdge,.fast(let file,_)):
            guard let choice=request.trigger, file.source.trigger==choice, file.source.round?.number==request.round, report?.fullChoice==choice
            else { throw SD200Plan.changed }
            groups=FullAnalogRecord.groups
        default: throw SD200Plan.changed
        }
        for label in item.sections {
            let section=try item.selecting(label)
            let frame=try section.frame(page:section.focus)
            guard frame.metadata.totalSamples==groups,frame.unit=="code",
                  frame.metadata.details[request.action == .joint ? "tableSHA256A":"tableSHA256"]==table,
                  frame.metadata.details["tableSHA256B"]==receiverTable,
                  request.action != .joint || (frame.channels==ScopeFrame.jointLanes &&
                    frame.metadata.details["sharedTrigger"]=="true" && frame.metadata.details["relativeDelayVerified"]=="false" &&
                    frame.metadata.details["triggerInput"]==request.trigger.map { "A"+String($0.input) } &&
                    frame.metadata.details["analogEdge"]==request.trigger.map { $0.rising ? "rising":"falling" } &&
                    frame.metadata.details["triggerLevelMV"]==request.trigger.map { String($0.levelMV) }),
                  frame.metadata.details["calibrated"]=="false" else { throw SD200Plan.changed }
        }
        return Receipt(applicationVersion:target.version,transport:"inProcess",action:args[1],card:name,
                       sessionID:id.uuidString,file:item.file.path,sections:item.sections,
                       pagesPerSection:item.pages,referencePage:item.focus,groupsPerSection:groups,
                       tableSHA256:table,triggerChoice:request.trigger?.key,
                       receiverTableSHA256:receiverTable,intervalDeltaTicks:delta,intervals:intervals,
                       jointPass:request.jointPass==0 ? nil:request.jointPass)
    }
}

/// Exactly four (mVpp, MHz) pairs in A0 A1 B0 B1 order. A repeated
/// pair has the legacy scalar encoding. No folder, selector or arm input.
struct SD200PrepareAnalogRequest {
    static let command="desk-analog-prepare-disconnected"
    let start:SD200AnalogSetup

    init(_ args:[String],target:SD200Target) throws {
        guard args.count==11,args[0]==Self.command,target.version>=154,
              Array(args[1...2])==target.cards.map(\.identity)
        else {throw SD200Plan.changed}
        func value(_ i:Int) throws -> Int {
            guard let n=Int(args[i]),String(n)==args[i],n>0 else {throw SD200Plan.changed}
            return n
        }
        func selection(_ i:Int) throws -> SD200FrontSelection {
            try SD200FrontSelection(rangeMV:value(i),bandMHz:value(i+1),independent:true,
                                    secondMV:value(i+2),secondMHz:value(i+3))
        }
        start=try SD200AnalogSetup(target:target,first:selection(3),second:selection(7))
    }

    struct Receipt:Encodable {
        let version:Int
        let registryIDs,tableSHA256,folders:[String]
        let rangesMV,bandsMHz:[Int]
        let readbacks:[TomicTrimReport]
        let response:[AnalogReport.Response]
        let armed=false
    }

    static func run(_ args:[String]) throws -> Receipt {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        let request=try Self(args,target:target)
        var state=try SD200Preparation(request.start)
        for _ in SD200AnalogSetup.actions { _=try state.step() }
        let now=state.setup.current
        guard state.setup.completed==6,state.trims.count==2,state.reports.count==2,
              state.profiles.count==2,state.folders.count==6,Set(state.folders).count==6,
              try InstrumentStatus.scan().cards==now.cards,
              try SD200Plan.trims(in:now,profiles:state.profiles)==state.trims,
              try SD200Plan.reports(in:now,profiles:state.profiles)==state.reports
        else {throw SD200Plan.changed}
        let response=try zip(state.reports,state.profiles).flatMap { pair -> [AnalogReport.Response] in
            guard let rows=pair.0.frontResponse(pair.1),rows.count==2 else {throw SD200Plan.changed}
            return rows
        }
        return Receipt(version:target.version,registryIDs:target.cards.map(\.identity),
                       tableSHA256:state.profiles.map(\.sha256),folders:state.folders.map(\.path),
                       rangesMV:state.setup.presets.flatMap {[$0.rangeMV,$0.range1MV]},
                       bandsMHz:state.setup.presets.flatMap {[$0.bandMHz,$0.band1MHz]},
                       readbacks:state.trims,response:response)
    }
}

/// Live owns no folder. The only filesystem path is a separately selected
/// destination for saving the final retained interval after successful STOP.
enum SD200Live {
    static let command="desk-live"
    struct Result:Encodable {
        let receipt:RollingReceipt
        let second:RollingReceipt?
        let export:SD200LiveRecording.Manifest?
    }

    // A peer can reject before it offers its first launch barrier. The
    // resulting host timeout alone does not identify the failing endpoint.
    // Only report the new round from the same two DriverKit services.
    static func failureDetails(_ before:Chassis,_ after:Chassis,card:String,rate:RollingRate)->[String] {
        guard before.cards.count==2,after.cards.count==2,
              ["A","B","AB"].contains(card),
              let method=card=="AB" ? rate.pairSelector:rate.selector else {return []}
        var reports=[String]()
        for (i,name) in ["A","B"].enumerated() {
            let old=before.cards[i],new=after.cards[i],p=new.probe
            guard old.registryID==new.registryID,old.port==i+2,new.port==old.port,
                  old.serviceID != nil,old.serviceID==new.serviceID,
                  old.probe["ProbeVersion"]==TomicFrontPreset.current,
                  p["ProbeVersion"]==TomicFrontPreset.current else {return []}
            if card != "AB" && name != card {continue}
            guard let prior=old.probe["RollingRound"] ?? (old.probe["RollingMethod"]==nil ? 0:nil),
                  (0..<65535).contains(prior),p["RollingRound"]==prior+1,
                  p["RollingMethod"]==Int(method),p["RollingReady"]==0,
                  let stage=p["RollingStage"],let failure=p["RollingFailure"],let issue=p["RollingIssue"],
                  let address=p["RollingErrorAt"],let value=p["RollingErrorValue"],
                  let frames=p["RollingFrames"] else {continue}
            let linkFailure=stage==12 && failure==1 && issue==3
            let paceTimeout=stage==5 && failure==7 && issue==0
            let phase:String
            if paceTimeout {
                phase=L("Live DMA timed out waiting for the next transfer.")
            } else if linkFailure {
                phase=L("DMA link verification failed. Capture stopped.")
            } else {
                phase=stage==1 && frames==0 ? L("Live stopped during setup"):L("Live driver report")
            }
            var report="\(name) · "+phase+" · "+L("Stage / failure / issue")+" \(stage)/\(failure)/\(issue)"
            if paceTimeout {
                // During pacing the last BAR access may be from the previous
                // successful cursor latch. It does not identify the timeout.
                if let peak=p["RollingHighWater"],(0...PXIeBulkSlots).contains(peak) {
                    report+=" · "+L("Peak occupied DMA slots: {0}/{1}",peak,PXIeBulkSlots)
                }
            } else if address>0 && address<0x40000 && value>=0 && value<=0xffffffff {
                report+=String(format:" · BAR0+0x%x = 0x%x",address,value)
            }
            let released=p["PCICommand"]==0 && p["RollingRetained"]==0 && p["RollingRestored"]==1
            let recovery=linkFailure || paceTimeout ? L("Reset both cards, then reinitialize before capturing again."):L("Rebind before another capture.")
            reports.append(report+" · "+(released ? recovery:L("Check PCI and DMA status before continuing.")))
        }
        return reports
    }

    static func capture(_ target:SD200Target,card:String,memory:RollingMemory,
                        durationUS:UInt64?=nil,stop:StreamStop?=nil) throws -> SD200LiveRecording {
        try SD200Plan.checkedHost()
        return try SD200Native.serialized {
            let chassis=try Chassis.scan()
            #if os(iOS)
            // Repeat the strict tunnel inventory even for a single-card
            // request. The UI's connection check may predate a hot-plug.
            try chassis.verifyTunnelMembers()
            #endif
            let now=try SD200Target(DeskDiscovery.decode(chassis))
            guard target.cards==now.cards,now.liveAvailable(card:card,rate:memory.rate),
                  (card=="AB")==((memory.companion) != nil),!memory.stopRequested else {throw SD200Plan.changed}
            let roles:[TopazClient]=card=="AB" ? [.a,.b]:[card=="A" ? .a:.b]
            let buffers=[memory,memory.companion].compactMap {$0}
            let bindings=try chassis.cards.map {try Chassis.driverBinding($0.registryID)}
            guard Set(bindings).count==2,chassis.adcAlignmentOK else {throw SD200Plan.changed}
            let both=try [TopazClient.a,.b].enumerated().map {i,role in
                try role.rollingScale(role.target(chassis,cold:false),binding:bindings[i])
            }
            guard try Chassis.scan()==chassis,
                  try chassis.cards.map({try Chassis.driverBinding($0.registryID)})==bindings else {throw SD200Plan.changed}
            let scales=roles.map {both[$0 == .a ? 0:1]}
            do {
                let result=try TopazClient.rolling(chassis,roles:roles,plans:scales,
                                                   memories:buffers,durationUS:durationUS,stop:stop)
                try SD200Plan.checkedHost()
                for (buffer,r) in zip(buffers,result) {try buffer.seal(r)}
                let other=roles.count==2 ? try SD200LiveRecording(memory:buffers[1],scale:scales[1]):nil
                return try SD200LiveRecording(memory:memory,scale:scales[0],companion:other)
            } catch {
                buffers.forEach {$0.discard()}
                if let end=try? Chassis.scan() {
                    let notes=failureDetails(chassis,end,card:card,rate:memory.rate)
                    if !notes.isEmpty {throw ScopeError(([error.scopeDescription]+notes).joined(separator:"\n"))}
                }
                throw error
            }
        }
    }

    static func run(_ args:[String],stop:StreamStop) throws -> Result {
        try SD200Plan.checkedHost()
        let target=try SD200Target(InstrumentStatus.scan())
        guard (7...8).contains(args.count),args[0]==command,Array(args[1...2])==target.cards.map(\.identity),
              let token=Int(args[4]),String(token)==args[4],let rate=RollingRate(rawValue:token),
              let size=Int(args[5]),String(size)==args[5],rate.windowSizes.contains(size),
              let ms=UInt64(args[6]),String(ms)==args[6],ms<=86_400_000,
              target.liveAvailable(card:args[3],rate:rate) else {throw SD200Plan.changed}
        var url:URL?
        if args.count==8 {
            let path=URL(fileURLWithPath:args[7])
            guard path.pathExtension=="pxlive",!FileManager.default.fileExists(atPath:path.path),
                  FileManager.default.isWritableFile(atPath:path.deletingLastPathComponent().path)
            else {throw SD200Plan.changed}
            url=path
        }
        let buffer=try RollingMemory(rate:rate,capacityMiB:size,paired:args[3]=="AB")
        let capture=try self.capture(target,card:args[3],memory:buffer,durationUS:ms==0 ? nil:ms*1000,stop:stop)
        return Result(receipt:capture.receipt,second:capture.companion?.receipt,export:try url.map(capture.export))
    }
}
