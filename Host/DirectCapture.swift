import Foundation
import CryptoKit

/// Persist only verified buffers. The manifest appears last, after a complete,
/// read-back-checked pair. No device handles or DMA addresses are stored here.
struct DirectOutput {
    struct Board: Encodable {
        let registryID: String
        var record: FiniteRecord?
        var recordEvents: DMAEvents?
        var wave: DMAWave?
        var secondWave: DMAWave?
        var streamBlocks: StreamBlocks?
    }
    struct Manifest: Encodable {
        let probeVersion: Int
        let mode: AcquisitionMode
        let round: Int
        let createdUTC: String
        let source: String
        let referenceSource: String
        let synchronized = false
        let calibrated = false
        let timebaseVerified = false
        let cards: [String:Board]
        let sharedReference: ReferenceTrial?
    }
    let directory: URL
    let version: Int
    let mode: AcquisitionMode
    let pass: FinitePass
    private let ids: [String:String]
    private var cards = [String:Board]()
    private var next = 0
    private var published = false
    private var shared: ReferenceTrial?

    init(directory: URL, version: Int, mode: AcquisitionMode, pass: FinitePass, ids: [String:String]) throws {
        guard directory.isFileURL, version>=69, version<=9999, ids.count==2, let a=ids["A"], let b=ids["B"],
              a != b, [a,b].allSatisfy({ id in
                  guard id.hasPrefix("0x"), let n=UInt64(id.dropFirst(2),radix:16) else { return false }
                  return n>0 && id=="0x"+String(n,radix:16)
              }), mode == .finite || pass == .first else { throw ScopeError("Invalid acquisition mode, round or dual-board IDs") }
        self.directory=directory
        self.version=version
        self.mode=mode
        self.pass=pass
        self.ids=ids
        // mkdir is exclusive even when two independent host instances start together.
        let fresh=directory.withUnsafeFileSystemRepresentation { p in p.map { mkdir($0,0o700)==0 } ?? false }
        guard fresh else { throw ScopeError("Choose a new writable capture directory. Existing files will be preserved") }
    }

    private static func sha(_ bytes:Data) -> String {
        SHA256.hash(data:bytes).map { String(format:"%02x",$0) }.joined()
    }
    private func write(_ data:Data, _ key:String) throws {
        let path=directory.appendingPathComponent("v\(version)-\(key).raw")
        try data.write(to:path,options:.withoutOverwriting)
        guard try Data(contentsOf:path)==data else { throw ScopeError("Capture file readback failed. Acquisition stopped") }
    }

    mutating func add(_ stream:StreamBlocks) throws {
        let role=stream.card
        guard mode == .continuous, role==(next==0 ? "A":"B"), next<2,
              ids[role]==stream.registryID, stream.verified, stream.driverVerified, stream.normalADC,
              let last=stream.windows.last, stream.windows.count==PXIeStreamBlocks else {
            throw ScopeError("Stream window verification failed or board order did not match")
        }
        var raw=Data(capacity:stream.retainedBytes)
        var entries=[StreamBlocks.Window]()
        entries.reserveCapacity(stream.windows.count)
        for (i,block) in stream.windows.enumerated() {
            let w=block.wave
            guard w.card==role, w.registryID==stream.registryID, block.index==i, w.payloadQualified else {
                throw ScopeError("Window does not match the physical board recording")
            }
            let data=try w.data()
            guard data.count==PXIeStreamWindowBytes else { throw ScopeError("Invalid stream window length") }
            raw.append(data.prefix(PXIeStreamBlockBytes))
            entries.append(.init(index:i,beginUS:block.beginUS,endUS:block.endUS,before:block.before,
                                 after:block.after,wave:w.metadata(sha256:Self.sha(data))))
        }
        let tail=try last.wave.data().suffix(PXIeStreamOverlap)
        guard raw.count==stream.retainedBytes else { throw ScopeError("Invalid deduplicated stream length") }
        try write(raw,role+"-blocks")
        try write(Data(tail),role+"-tail")
        let compact=stream.metadata(windows:entries,sha256:Self.sha(raw),tailSHA256:Self.sha(tail))
        cards[role]=Board(registryID:stream.registryID,streamBlocks:compact)
        next+=1
    }

    mutating func add(_ timed:TimedReport) throws {
        let role=timed.card
        guard mode == .finite, next<2, role==(next==0 ? "A":"B"), ids[role]==timed.registryID,
              timed.verified, timed.record.rearmed==pass.rearmed,
              timed.events.segments.count==PXIeRecordSegments else {
            throw ScopeError("Onboard recording or trigger events failed dual-board verification")
        }
        cards[role]=Board(registryID:timed.registryID,record:timed.record,recordEvents:timed.events)
        next+=1
    }

    mutating func add(_ trial:ReferenceTrial) throws {
        guard mode == .finite,pass == .first,version>=80,next==0,shared==nil,
              trial.verified,let timing=trial.timing,timing.verified,
              trial.pair?.a.layout == .forVersion(version),trial.pair?.b.layout == .forVersion(version),
              let a=trial.sourceEvents,let b=trial.receiverEvents,
              ids["A"]==a.registryID,ids["B"]==b.registryID else {
            throw ScopeError("Shared reference, board timestamps or device identities do not match")
        }
        shared=trial
        cards["A"]=Board(registryID:a.registryID,recordEvents:a)
        cards["B"]=Board(registryID:b.registryID,recordEvents:b)
        next=2
    }

    mutating func add(_ wave:DMAWave) throws {
        let role=wave.card
        guard mode == .finite, (2...5).contains(next), role==(next<4 ? "A":"B"),
              wave.record==1+next%2, ids[role]==wave.registryID, let card=cards[role],
              let segments=card.recordEvents?.segments, wave.payloadQualified,
              wave.normalADC else { throw ScopeError("Invalid segment order or waveform verification failed") }
        let segment=segments[wave.record-1]
        guard segment.record==wave.record, let start=UInt64(segment.start),let ref=UInt64(segment.reference),
              let sync=UInt64(segment.sync),let stop=UInt64(segment.stopCount) else { throw ScopeError("Invalid segment event count") }
        if let timing=card.record {
            let location=try RecordPosition(start:start,reference:ref,sync:sync,tdc:segment.tdc.flatMap { UInt64($0) },
                                            stop:stop,divisor:timing.divisor,waiting:timing.softwareReference)
            guard shared==nil,wave.slotStartBytes==(wave.record-1)*PXIeRecordStride,
                  location.seekBytes==wave.slotOffsetBytes else { throw ScopeError("Trigger events do not match waveform positions") }
        } else {
            guard let timing=shared?.timing,timing.verified,segment.tdc==nil else {
                throw ScopeError("Missing common reference for both boards")
            }
            let location=(role=="A" ? timing.windowsA : timing.windowsB)[wave.record-1]
            guard wave.slotStartBytes==(wave.record-1)*ReferenceLayout.forVersion(version).stride,
                  location.seekBytes==wave.slotOffsetBytes,
                  location.record==wave.record,wave.transferLimit==PXIeWaveBytes else {
                throw ScopeError("Shared trigger position does not match the waveform")
            }
        }
        let raw=try wave.data()
        let entry=wave.metadata(sha256:Self.sha(raw))
        try write(raw,role+(wave.record==1 ? "-wave":"-wave2"))
        if wave.record==1 { cards[role]?.wave=entry } else { cards[role]?.secondWave=entry }
        next+=1
    }

    mutating func finish(cached: Bool) throws -> URL {
        guard !published, cards.count==2, next==(mode == .finite ? 6 : 2) else {
            throw ScopeError("Dual-board data is incomplete or has already been saved")
        }
        // The paired report already contains both complete event packets.
        // Do not create a second, independently mutable copy in each board.
        var visible=cards
        if shared != nil {
            visible["A"]?.recordEvents=nil
            visible["B"]?.recordEvents=nil
        }
        let manifest=Manifest(probeVersion:version,mode:mode,round:pass.rawValue,
                              createdUTC:ISO8601DateFormatter().string(from:Date()),
                              source:cached ? "driverCache":"directDMA",referenceSource:"PXI_Clk10",cards:visible,sharedReference:shared)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        let report=try encoder.encode(manifest)
        guard report.count<=4*1024*1024 else { throw ScopeError("Capture index exceeds playback limits") }
        let name="v\(version)-session.json"
        let file=directory.appendingPathComponent(name)
        let staging=directory.appendingPathComponent(".session.pending")
        try report.write(to:staging,options:.withoutOverwriting)
        guard try Data(contentsOf:staging)==report else { throw ScopeError("Capture index readback failed") }
        try FileManager.default.moveItem(at:staging,to:file)
        published=true
        return file
    }
}

#if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
extension StreamFrontPlan {
    static func read(_ chassis:Chassis) throws -> [Self] {
        guard RingReport.predecessor(chassis.cards.map(\.probe))==PXIeRingAfterFront else {throw invalid}
        let plans=try TopazClient.captureFronts(chassis)
        for plan in plans {_=try plan.qualified()}
        return plans
    }
}

/// Long captures always drain a single board at a time. The second uses the
/// same directory so that the first file can be re-verified before opening B.
struct RingRequest {
    let role:TopazClient
    let seconds,round,finiteSource:Int
    var stepKey:Int?=nil
    var waitKey:Int?=nil
    var doubleWindow:Bool=false
    var bulk:BulkRate?=nil
    var layout:RingLayout {bulk.map(RingLayout.init(bulk:)) ?? RingLayout(doubleWindow:doubleWindow)}
    var priorArgument:String? {
        if let bulk {return bulk.token}
        if doubleWindow {return "wide"}
        if waitKey != nil {return "wait"}
        if stepKey != nil {return "step"}
        switch finiteSource {
        case PXIeRingAfterFront: return "front"
        case PXIeRingAfterDepth: return "depth"
        case 1,2: return "finite\(finiteSource)"
        default: return nil
        }
    }
    var priorDescription:String {
        if finiteSource==PXIeRingAfterFront {return "Both boards have completed ADC trim and high-impedance DC front-end verification"}
        if finiteSource==PXIeRingAfterDepth {return "Four dual-board deep records saved"}
        if finiteSource>0 {return "Both boards completed \(finiteSource) independent segmented capture rounds"}
        return "Both boards are ready"
    }
    let ids:[String:String]

    static func selected(_ chassis:Chassis,card:String,seconds:Int,stepKey:Int?=nil,waitKey:Int?=nil,doubleWindow:Bool=false,bulk:BulkRate?=nil) throws -> Self {
        let ids=try DirectRequest.checkedIDs(chassis)
        guard RingReport.limit(seconds)>0,let role=TopazClient(rawValue:card),
              let source=RingReport.predecessor(chassis.cards.map(\.probe)),
              let next=RingReport.nextRound(chassis.cards.map(\.probe),card:card,seconds:seconds,stepKey:stepKey,waitKey:waitKey,doubleWindow:doubleWindow,bulk:bulk) else {
            throw ScopeError("This round cannot be recorded. Capture A before B and confirm each board's data and stop state")
        }
        return Self(role:role,seconds:seconds,round:next,finiteSource:source,stepKey:stepKey,waitKey:waitKey,doubleWindow:doubleWindow,bulk:bulk,ids:ids)
    }

    func run(directory:URL,stop:StreamStop,position:TomicPosition = .zero,
             previewScale:(([StreamPreviewScale])->Void)?=nil,
             preview:@escaping @Sendable (ScopeUpdate)->Void={_ in}) throws -> RingFile {
        guard waitKey==nil else {throw StreamFrontPlan.invalid}
        return try capture(directory:directory,stop:stop,position:position,previewScale:previewScale,preview:preview).waveform()
    }
    func capture(directory:URL,stop:StreamStop,position:TomicPosition = .zero,memory:StreamMemory?=nil,
                 pfi1:Bool=false,lastPreviewOnly:Bool=false,previewScale:(([StreamPreviewScale])->Void)?=nil,
                 preview:@escaping @Sendable (ScopeUpdate)->Void={_ in}) throws -> RingOutcome {
        #if os(macOS)
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                           reason:"PXIe-5160 streaming receive and stop verification")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        #endif
        let before=try Chassis.scan(), name=role.name, manager=FileManager.default
        if pfi1 {
            guard memory != nil,seconds==1,layout == .ordinary,position == .zero,
                  stepKey==nil,waitKey==nil,finiteSource==PXIeRingAfterFront,
                  PFI1Burst.ready(before.cards.map(\.probe)) != nil
            else {throw StreamFrontPlan.invalid}
        }
        let current=try Self.selected(before,card:name,seconds:seconds,stepKey:stepKey,waitKey:waitKey,doubleWindow:doubleWindow,bulk:bulk)
        guard current.round==round,current.finiteSource==finiteSource,ids==current.ids,let id=ids[name],!stop.requested else {throw ScopeError("Cancelled or board identities changed")}
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        func path(_ file:String)->URL {directory.appendingPathComponent(file)}
        guard memory.map({$0.folder==directory && !$0.ready}) ?? directory.isFileURL else {throw StreamMemory.invalid}
        func save<T:Encodable>(_ x:T,_ part:String) throws {
            let bytes=try encoder.encode(x),key=name+"-"+part+".json"
            if let memory {try memory.put(bytes,key)}
            else {try bytes.write(to:path(key),options:.withoutOverwriting)}
        }
        func saved(_ key:String) throws -> Data {
            if let memory {return try memory.data(key)}
            return try Data(contentsOf:path(key))
        }
        func bindings() throws -> [UInt64] {try before.cards.map {try Chassis.driverBinding($0.registryID)}}
        let tokens=try bindings()
        let index=name=="A" ? 0:1
        let plans=try finiteSource==PXIeRingAfterFront ? StreamFrontPlan.read(before):[]
        if !plans.isEmpty {
            guard plans.map(\.binding)==tokens else {throw StreamFrontPlan.invalid}
        }
        let preset=plans.isEmpty ? nil:plans[index]
        if doubleWindow || bulk != nil {
            guard position == .zero,seconds==(bulk?.seconds ?? 1),!doubleWindow || round==1,stepKey==nil,waitKey==nil,
                  let preset,try preset.checkedKey(position)==1000 else {throw StreamFrontPlan.invalid}
        }
        if let preset {
            _=try preset.checkedKey(position)
            if let waitKey {
                guard stepKey==nil,position == .zero,try preset.qualified().sensePlan(key:waitKey,receiver:true) != nil
                else {throw StreamFrontPlan.invalid}
            } else if let stepKey {
                guard position == .zero,let choice=FullTriggerChoice(key:stepKey),
                      try preset.qualified().fullTrigger(choice) != nil else {throw StreamFrontPlan.invalid}
            } else if let previewScale,let scale=StreamPreviewScale(preset,position,card:name,registryID:id,binding:tokens[index]) {
                previewScale([scale])
            }
        } else if position != .zero {throw StreamFrontPlan.invalid}
        if name=="A" {
            if let memory {
                guard memory.empty else {throw StreamMemory.invalid}
                try memory.put(encoder.encode(tokens),"bindings.json")
            } else {
                try manager.createDirectory(at:directory,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
                try encoder.encode(tokens).write(to:path("bindings.json"),options:.withoutOverwriting)
            }
        } else {
            let quiet=before.cards[0].probe["RingNoStart"]==1
            let first=try memory?.outcome("A",noStart:quiet).report ?? RingReport.reopen(directory,card:"A",noStart:quiet)
            if !plans.isEmpty {
                try plans[0].checkPrevious(first,board:before.cards[0].probe)
                guard try encoder.encode(plans[0])==saved("A-front.json") else {
                    throw StreamFrontPlan.invalid
                }
            }
            guard first.layout==layout,stepKey==nil && waitKey==nil || first.seconds==seconds,
                  (first.stimulus?.internalKey != nil)==(stepKey != nil),
                  (first.stimulus?.waitKey != nil)==(waitKey != nil),first.card=="A",first.round==round,first.finiteSource==finiteSource,first.probeVersion==TopazClient.version,first.registryID==ids["A"],
                  first.checkRegistry(before.cards[0].probe),
                  try encoder.encode(first)==saved("A-report.json"),
                  try encoder.encode(before)==saved("A-closed.json"),
                  try encoder.encode(tokens)==saved("bindings.json"),
                  memory != nil || !manager.fileExists(atPath:path("A-INCOMPLETE.txt").path)
            else {throw ScopeError("Select the board A recording directory from this binding and complete readback verification")}
        }
        guard !stop.requested,try tokens==bindings(),try before==Chassis.scan() else {
            throw ScopeError("Cancelled or chassis state changed during capture preparation")
        }
        if memory==nil {
            let reserve=Int64(RingWriter.requiredSpace(seconds:seconds,both:false,layout:layout))
            try StreamMemory.require(RingWriter.requiredMemory(seconds:seconds,both:false,layout:layout))
            let values=try directory.resourceValues(forKeys:[.volumeAvailableCapacityKey])
            guard let capacity=values.volumeAvailableCapacity,Int64(capacity)>=reserve else {
                throw ScopeError("Disk space is insufficient or unavailable. Reserve at least \(reserve/1048576+1) MiB")
            }
        }
        try save(before,"before")
        do {
            if let preset {try save(preset,"front")}
            let writer=try RingWriter(folder:directory,card:name,id:id,seconds:seconds,version:TopazClient.version,layout:layout,memory:memory)
            let prior=before.cards[index].probe["StreamStable",default:0]
            func unchanged(_ current:Chassis)->Bool {
                func settings(_ e:Endpoint)->[String:Int] {
                    e.probe.filter {!$0.key.hasPrefix("Stream") && !$0.key.hasPrefix("Ring") &&
                        !(pfi1 && $0.key.hasPrefix("PFI1"))}
                }
                return current.cards.count==2 && before.controllers==current.controllers &&
                    current.cards[1-index]==before.cards[1-index] &&
                    settings(current.cards[index])==settings(before.cards[index])
            }
            writer.beforePublish={ report in
                let after=try Chassis.scan()
                try save(after,"after")
                guard try DirectRequest.checkedIDs(after)==ids,try tokens==bindings(),
                      try preset?.receipt(after.cards[index].probe,position:position)==report.front,
                      unchanged(after),(report.front?.pfi1 != nil)==pfi1,report.stimulus?.internalKey==stepKey,report.stimulus?.waitKey==waitKey,
                      report.layout==layout,report.round==round,report.finiteSource==finiteSource,report.previousStop==prior,
                      report.checkRegistry(after.cards[index].probe,closed:false) else {
                    throw ScopeError("Post-capture board state disagrees with the stream report")
                }
                try save(report,"report")
            }
            let file=try role.longStream(confirmation:id,seconds:seconds,round:round,finiteSource:finiteSource,preset:preset,position:position,stepKey:stepKey,waitKey:waitKey,writer:writer,stop:stop,
                                           pfi1:pfi1,lastPreviewOnly:lastPreviewOnly,preview:preview)
            let closed=try Chassis.scan()
            guard try DirectRequest.checkedIDs(closed)==ids,try tokens==bindings(),unchanged(closed),
                  file.report.checkRegistry(closed.cards[index].probe),
                  RingReport.predecessor(closed.cards.map(\.probe))==finiteSource,
                  RingReport.closedRound(closed.cards[index].probe,source:finiteSource)==round else {
                throw ScopeError("Driver acknowledgement for this recording round failed verification")
            }
            try save(closed,"closed")
            return file
        } catch {
            if let snapshot=try? Chassis.scan() {try? save(snapshot,"failed")}
            if memory==nil {try? Data((error.localizedDescription+"\n").utf8).write(to:path(name+"-INCOMPLETE.txt"),options:.withoutOverwriting)}
            throw error
        }
    }
}

/// A read-only plan derived from registry properties. Refreshing the UI never
/// opens a driver connection. The CLI and the panel run the same plan.
struct DirectRequest {
    let mode: AcquisitionMode
    let pass: FinitePass
    let cached: Bool
    let ids: [String:String]
    let shared,readPair:Bool

    static func selected(_ chassis:Chassis, mode:AcquisitionMode, pass:FinitePass, cached:Bool,
                         shared:Bool=false,readPair:Bool=false) throws -> Self {
        guard mode == .finite || pass == .first else {throw ScopeError("Continuous streaming does not use segmented rounds")}
        let ids=try checkedIDs(chassis)
        return try plan(chassis,mode:mode,pass:pass,cached:cached,shared:shared,readPair:readPair,ids:ids)
    }

    static func checkedIDs(_ chassis:Chassis) throws -> [String:String] {
        let roles=TopazClient.allCases
        guard roles.map(\.name)==["A","B"], chassis.adcAlignmentOK, chassis.cards.count==2 else {
            throw ScopeError("Complete startup, ADC alignment and DMA checks on both boards first")
        }
        var ids=[String:String]()
        for client in roles {
            let e=try client.target(chassis,cold:false)
            let p=e.probe
            guard chassis.startupByCard[client.name]?.referenceSource=="PXI_Clk10",
                  p["PatternMatched"]==1, p["PatternRestored"]==1, p["RecheckRestored"]==1,
                  p["ADCIdentifier"]==0x41c, p["AlignADC"]==0x8e0, p["Recheck",default:0]>=2,
                  DMAMapping.published(p),DMALink.published(p,wide:true),DMAStamp.published(p) else {
                throw ScopeError("Board \(client.name) has not passed the reference clock, pattern and trigger timestamp checks")
            }
            ids[client.name]=TopazClient.id(e)
        }
        return ids
    }

    private static func plan(_ chassis:Chassis,mode:AcquisitionMode,pass:FinitePass,cached:Bool,
                             shared:Bool,readPair:Bool,ids:[String:String]) throws -> Self {
        let probes=chassis.cards.map(\.probe)
        if shared {
            guard mode == .finite,pass == .first else {throw ScopeError("Shared triggering supports only one finite recording round")}
            if cached || readPair {
                guard SharedCapture.completed(probes),
                      probes.allSatisfy({ p in
                          let fields=SharedCapture.waveFields(p)
                          return cached ? DMAWave.published(fields) && DMAWave.published(fields,record:2) :
                              fields.isEmpty && p["Recheck"]==2
                      }) else {throw ScopeError("Shared trigger events or cache are incomplete. No additional capture was run")}
            } else {
                guard StreamBlocks.canStart(probes,card:"A"),probes.allSatisfy({
                    StreamBlocks.priorRounds($0)==0 && $0["Recheck"]==2 && $0["CrossArmed"]==nil &&
                    $0["CrossReady"]==nil && SharedCapture.waveFields($0).isEmpty
                }) else {throw ScopeError("Shared triggering requires both boards to be unused since preparation")}
            }
        } else if readPair || !eligible(probes,mode:mode,pass:pass,cached:cached) {
            throw ScopeError(cached ? "No complete dual-board cache" : "The current binding has already been used or this round's capture requirements are unmet")
        }
        return Self(mode:mode,pass:pass,cached:cached,ids:ids,shared:shared,readPair:readPair)
    }

    static func eligible(_ probes:[[String:Int]],mode:AcquisitionMode,pass:FinitePass,cached:Bool) -> Bool {
        guard probes.count==2, probes.allSatisfy({ p in
            p["PCICommand"]==0 && p["PreviewFailure"]==nil && p["ResponseFailure"]==nil &&
            p["CrossReady"]==nil && p["CrossArmed"]==nil && p["ListenReady"]==nil && p["LiveFailure"]==nil && p["RepeatFailure"]==nil && !p.contains(where: {
                ($0.key.hasSuffix("Failure") || $0.key.hasSuffix("Retained")) && $0.value != 0
            })
        }) else { return false }
        switch mode {
        case .finite:
            if !cached {
                guard probes.allSatisfy({ $0["StreamFailure"]==nil }) else { return false }
                return pass.canArm(probes,card:"A")
            }
            return probes.allSatisfy { p in
                let q=pass.fields(p)
                return FiniteRecord.published(q,rearmed:pass.rearmed) && DMAEvents.published(q) &&
                    (1...PXIeRecordSegments).allSatisfy({ DMAWave.published(q,record:$0) })
            }
        case .continuous:
            guard pass == .first else { return false }
            if !cached { return StreamBlocks.canStart(probes,card:"A") }
            return probes.allSatisfy(StreamBlocks.published) && probes[0]["StreamPrior"]==probes[1]["StreamPrior"]
        }
    }

    /// The identities shown when the operator pressed the button must also
    /// match at execution time. There is no fallback from cache to acquisition.
    func run(directory:URL,preview:@escaping @Sendable (ScopeUpdate)->Void={_ in}) throws -> URL {
        let plan=try Self.selected(Chassis.scan(),mode:mode,pass:pass,cached:cached,shared:shared,readPair:readPair)
        guard plan.ids==ids else { throw ScopeError("Board registry IDs changed. Recheck the chassis") }
        var output=try DirectOutput(directory:directory,version:TopazClient.version,
                                    mode:mode,pass:pass,ids:ids)
        func confirm(_ role:TopazClient) throws -> String {
            guard let id=ids[role.name] else { throw ScopeError("Missing physical board identity") }
            let current=try role.target(Chassis.scan(),cold:false)
            guard TopazClient.id(current)==id else { throw ScopeError("Physical board identity changed during capture") }
            return id
        }
        // Keep compact registry evidence around each action. A failed action
        // never falls through to the next slot or to another board.
        let evidence=directory.appendingPathComponent("checks",isDirectory:true)
        try FileManager.default.createDirectory(at:evidence,withIntermediateDirectories:false)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        func save<T:Encodable>(_ value:T,_ name:String) throws {
            try encoder.encode(value).write(to:evidence.appendingPathComponent(name+".json"),options:.withoutOverwriting)
        }
        func observe(_ phase:String) throws {
            let current=try Chassis.scan()
            guard current.adcAlignmentOK, current.cards.count==2 else { throw ScopeError("Incomplete dual-board state") }
            for role in TopazClient.allCases {
                let device=try role.target(current,cold:false)
                guard ids[role.name]==TopazClient.id(device) else { throw ScopeError("Board identities changed") }
            }
            try save(current,phase)
        }
        do {
            try observe("before")
            switch mode {
            case .continuous:
                for role in TopazClient.allCases {
                    let id=try confirm(role)
                    let stream=try role.streamBlocks(confirmation:cached ? nil : id,preview:cached ? nil : preview)
                    if !stream.verified { try save(stream,"rejected-"+role.name) }
                    try output.add(stream)
                    try observe("stream-"+role.name)
                }
            case .finite:
                var paired:ReferenceTrial?
                if shared {
                    let idA=try confirm(.a),idB=try confirm(.b)
                    if !cached && !readPair {
                        let fresh=try TopazClient.referenceTrial(idA,idB,joint:true)
                        try save(fresh,"pair-trigger")
                        guard fresh.verified else {throw ScopeError("Shared reference trigger events failed verification")}
                    }
                    let pair=try TopazClient.recallPair(ids)
                    try save(pair,"pair-events")
                    try output.add(pair)
                    try observe("pair")
                    paired=pair
                } else {
                    for role in TopazClient.allCases {
                        let id=try confirm(role)
                        let timed:TimedReport
                        if cached {
                            timed=try TimedReport(record:role.finite(pass:pass),events:role.recordEvents(pass:pass))
                        } else { timed=try role.timed(confirmation:id,pass:pass) }
                        try save(timed,"timed-"+role.name)
                        try output.add(timed)
                        try observe("record-"+role.name)
                    }
                }
                for role in TopazClient.allCases {
                    for record in 1...PXIeRecordSegments {
                        let id=try confirm(role)
                        let wave:DMAWave
                        if let paired {
                            wave=try role.sharedWave(paired,ids:ids,record:record,cached:cached)
                        } else {
                            wave=try role.wave(confirmation:cached ? nil : id,record:record,pass:pass)
                        }
                        if !wave.payloadQualified { try save(wave,"rejected-"+role.name+String(record)) }
                        try output.add(wave)
                        try observe("wave-"+role.name+String(record))
                    }
                }
            }
            let final=try Self.selected(Chassis.scan(),mode:mode,pass:pass,cached:true,shared:shared)
            guard final.ids==ids else { throw ScopeError("Physical board identity changed at the end of capture") }
            let url=try output.finish(cached:cached)
            return url
        } catch {
            try? save(Chassis.scan(),"stopped")
            let note="Dual-board verification did not complete. No playback index was created.\n"+error.localizedDescription+"\n"
            try? Data(note.utf8).write(to:directory.appendingPathComponent("INCOMPLETE.txt"),options:.withoutOverwriting)
            throw error
        }
    }
}
#endif
