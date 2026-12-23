import Foundation
import CryptoKit
import Darwin

/// ScopeDesk's untimed, signed DMA columns. No sample clock, voltage scale,
/// BNC name, or interpolation is inferred from the hardware configuration.
enum LaneExport {
    struct Part:Codable,Equatable {
        let file:String
        let label:String
        let firstGroup,groups:Int
        let referenceGroup:Int?
        let internalPattern:Bool
        let csvSHA256:String
    }

    struct Trigger:Codable,Equatable {
        let input:Int
        let levelMV:Double
        let divisor:Int
        let rising:Bool
        let requestedBandwidthMHz:Int
        let requestedRangeMV:Int?
    }

    struct Step:Codable,Equatable {
        let label:String
        let column:Int
        let deltaCodes:Double
        let halfStepMinusReference,thresholdMinusReference,transitionGroups:Double?
        let transitionBlockGroups:Int
        var equivalentMV:Double? = nil
        var residualCodes:Double? = nil
    }

    /// Rows are aligned to each segment's reference group. The two counters
    /// have separate origins. A shared edge alone cannot measure channel skew.
    struct ListenerSettings:Codable,Equatable {
        let rangeMV,bandMHz:Int
        let offsetDAC,compensation:[Int]
        let checks,commands,writes,setupUS,releaseUS:Int
        let listenerKey,latchProof:Int?
        let rangesMV,bandsMHz:[Int]?
        let relayWords:[UInt64]?
        let restored:Bool
        init(_ b:PairedAnalogSource.Card) throws {
            let y=b.words
            let steps=y.first.flatMap(JointStepLayout.init(word:)),front=steps?.front ?? 80
            guard b.table.version>=127,let preset=b.front.preset,
                  y.count==(steps?.words ?? y.first.flatMap(InputOrigin.shared)?.depth.jointLayout?.words ?? PXIeJointWords),
                  let caps=b.front.compensationCodes else {throw PairedAnalogFile.invalid}
            rangeMV=preset.rangeMV
            bandMHz=preset.bandMHz
            offsetDAC=[Int(y[front+1]&0xffffffff),Int(y[front+1]>>32)]
            let key=Int(y[front]&0xffffffff)
            guard let listener=TomicPosition.listener(UInt64(key),preset:preset.field,version:b.table.version)
            else {throw PairedAnalogFile.invalid}
            let changed=listener != .zero || preset.split
            rangesMV=preset.split ? [preset.rangeMV,preset.range1MV]:nil
            bandsMHz=preset.split ? [preset.bandMHz,preset.band1MHz]:nil
            listenerKey=changed ? key:nil
            latchProof=changed ? Int((y[front+4]>>16)&65535):nil
            relayWords=changed ? Array(y[73...74]):nil
            compensation=changed ? [Int(y[front+2]&0xffffffff),Int(y[front+2]>>32)]:caps
            checks=Int(y[front+6]>>32)
            commands=Int(y[front+3]&0xffffffff)
            writes=Int(y[front+3]>>32)
            setupUS=Int(y[front+5]&0xffffffff)
            releaseUS=Int(y[front+5]>>32)
            restored=true
        }
    }

    struct PairIndex:Codable,Equatable {
        let cards:[String]
        let firstGroups:[[Int]]
        let referenceTicks:[[UInt64]]
        let intervalDeltaTicks:Int64
        let equalSpacing:Bool
        let tableSHA256:[String]
        let retainedSHA256:[[String]]
        let triggerCard:String
        let rowOrigin:String
        let skewVerified:Bool
        let listenerFront:ListenerSettings?
        var fixedLevels:[CenteredLevels]? = nil
        var holdoffTicks:Int? = nil
        var edgeWaitLimitUS:Int? = nil
        var edgePollIntervalUS:Int? = nil
        var intervals:[PairedAnalogSource.Check.Spacing]? = nil
    }

    struct Index:Codable,Equatable {
        let version:Int
        let source:String
        let sourceKind:String
        let sourceSHA256:String
        let encoding:String
        let calibrated,timebaseVerified,physicalChannelsVerified:Bool
        let parts:[Part]
        var analogTrigger:Trigger? = nil
        var internalSteps:[Step]? = nil
        var offsetStepScale:TomicStepScale? = nil
        var captureRound:FullRound? = nil
        var paired:PairIndex? = nil
        var duo:DuoRecording.Index? = nil
        var centered:CenteredLevels? = nil
        var streamFront:RingFront? = nil
        var returnResponse:ReturnResponse? = nil
    }

    private static let header=Data("sample,L0_signed10,L1_signed10,L2_signed10,L3_signed10\n".utf8)
    private static let pairedHeader=Data("sample,AL0_signed10,AL1_signed10,AL2_signed10,AL3_signed10,BL0_signed10,BL1_signed10,BL2_signed10,BL3_signed10\n".utf8)
    private static func hex<C:Sequence>(_ bytes:C) -> String where C.Element==UInt8 {
        bytes.map {String(format:"%02x",$0)}.joined()
    }
    private static let pagesPerPart=8

    // Files with the same complete-record layout share a CSV writer.
    // Each concrete validator checks the file before and after a batch.
    struct Slots {
        let simulated:Bool
        let records:[FullAnalogRecord]
        let digest:String
        let levels:CenteredLevels?
        let response:ReturnResponse?
        let localRound:FullRound?
        typealias Read=(Int,Int)throws->(first:Int,columns:[[Int16]])
        let withPages:(_ visit:(_ read:Read)throws->Void)throws->Void

        init<S>(_ file:FullCaptureFile<S>) {
            records=file.records
            digest=hex(file.sourceDigest)
            simulated=file.source.provenance.simulated
            levels=file.levels
            response=file.returnResponse
            localRound=(file.source as? ManualSource)?.captureRound
            withPages=file.withVerifiedPages
        }

        static func centered(_ url:URL) throws -> Slots {
            guard url.isFileURL else {throw CenteredLevels.invalid}
            switch url.pathExtension.lowercased() {
            case "pxmanual":return try Slots(ManualFile.open(url))
            case "pxinput":return try Slots(InputFile.open(url))
            case "pxpassive":return try Slots(PassiveFile.open(url))
            default:throw CenteredLevels.invalid
            }
        }
    }

    /// Separate timing export keeps the lane CSV and its strict manifests
    /// unchanged. Bind every result to the validated bytes of one recording.
    struct ReferenceTimeline:Encodable {
        let source,sourceSHA256,triggerCard:String
        let version,pretriggerGroups:Int
        let simulated:Bool
        let timebaseVerified=false, delayCorrected=false
        let nominalTickPS=6400
        let readings:[AnalogTiming.Reading]
    }

    static func timing(_ url:URL) throws -> ReferenceTimeline {
        let digest,card:String, version:Int, fixture:Bool
        let raw:[AnalogTiming?]
        var before=PXIeDepthPre
        guard url.isFileURL else {throw AnalogCapture.invalid}
        switch url.pathExtension.lowercased() {
        case "pxinput","pxpassive":
            let file=try Slots.centered(url)
            guard let levels=file.levels, levels.comparator != nil else {throw AnalogCapture.invalid}
            digest=file.digest
            card=levels.card
            version=levels.version
            guard let event=file.records.first else {throw AnalogCapture.invalid}
            before=event.origin.before
            fixture=file.simulated
            raw=file.records.map(\.timing)
        case "pxedge","pxfast","pxburst","pxjoint":
            let checked=try analog(url)
            digest=checked.index.sourceSHA256
            version=checked.index.version
            card=checked.joint != nil ? "A":checked.card
            if let file=checked.joint {
                // B has a coarse sync timestamp, no local comparator.
                guard file.checks.recordsB.allSatisfy({ $0.timing==nil }) else {throw AnalogCapture.invalid}
                guard let first=file.checks.recordsA.first else {throw AnalogCapture.invalid}
                before=first.origin.before
                raw=file.checks.recordsA.map(\.timing)
                fixture=file.header.source.provenance.simulated
            } else if let file=checked.fast {
                raw=file.records.map(\.timing)
                fixture=file.source.provenance.simulated
            } else if let file=checked.burst {
                raw=file.records.map(\.timing)
                fixture=file.source.provenance.simulated
            } else if let windows=checked.short {
                raw=windows.map(\.timing)
                fixture=checked.index.sourceKind=="edgeFixture"
            } else {throw AnalogCapture.invalid}
        default:throw ScopeError("Timing report requires a complete recording with analog trigger timestamps")
        }
        guard let readings=AnalogTiming.readings(raw), let first=readings.first else {throw AnalogCapture.invalid}
        return ReferenceTimeline(source:url.lastPathComponent,sourceSHA256:digest,triggerCard:card,
                                 version:version,pretriggerGroups:first.point.divisor==1 ? before:1024,
                                 simulated:fixture,readings:readings)
    }

    static func levels(_ url:URL) throws -> CenteredLevels {
        guard let result=try Slots.centered(url).levels else {throw CenteredLevels.invalid}
        return result
    }

    /// One validated source for the lightweight report and CSV export.
    /// Never consult a live calibration cache for a saved waveform.
    private static func analog(_ source:URL) throws -> (index:Index,card:String,short:[AnalogCapture.Window]?,fast:FullAnalogFile?,joint:PairedAnalogFile?,burst:BurstFile?) {
        guard source.isFileURL else { throw ScopeError("Select a local .pxedge, .pxfast, .pxburst or .pxjoint file") }
        let version:Int, kind:String, name:String, hash:String
        var short:[AnalogCapture.Window]?
        var fast:FullAnalogFile?
        var burst:BurstFile?
        var joint:PairedAnalogFile?
        var paired:PairIndex?
        var card=""
        var trigger:Trigger?
        var steps=[Step]()
        var scale:TomicStepScale?
        if source.pathExtension.lowercased()=="pxedge" {
            let raw=try boundedFile(source,maxMiB:1)
            let capture=try JSONDecoder().decode(AnalogCapture.self,from:raw)
            short=try capture.verifiedArchive()
            scale=short?.first?.scale
            version=capture.table.version
            kind=capture.source=="fixture" ? "edgeFixture":"edge"
            card=capture.card
            for (n,window) in (short ?? []).enumerated() {
                guard let reading=FullEdgeReadout(short:window,trigger:capture.trigger) else {throw AnalogCapture.invalid}
                for lane in reading.lanes {
                    steps.append(Step(label:card+String(n+1),column:lane.column,deltaCodes:lane.delta,
                                      halfStepMinusReference:lane.halfGroups,thresholdMinusReference:lane.levelGroups,
                                      transitionGroups:lane.transitionGroups,transitionBlockGroups:FullEdgeReadout.shortBlock))
                }
            }
            name=source.lastPathComponent
            hash=hex(SHA256.hash(data:raw))
            guard let requestedBand=capture.front.bandMHz else {throw AnalogCapture.invalid}
            trigger=Trigger(input:capture.input,levelMV:Double(capture.trigger.levelMV),divisor:1250,rising:capture.trigger.rising,
                            requestedBandwidthMHz:requestedBand,
                            requestedRangeMV:version>=100 ? capture.front.rangeMV:nil)
        } else if ["pxfast","pxburst","pxjoint"].contains(source.pathExtension.lowercased()) {
            let edges:[FullEdgeReadout?]
            if source.pathExtension.lowercased()=="pxjoint" {
                let file=try PairedAnalogFile.open(source)
                let checks=file.checks,records=[checks.recordsA,checks.recordsB]
                let tables=[file.header.source.a,file.header.source.b].compactMap { $0.table.sha256 }
                guard tables.count==2 else { throw PairedAnalogFile.invalid }
                joint=file
                let boot=file.header.source,fixture=boot.source=="fixture"
                version=boot.a.table.version
                guard let selected=checks.trigger,let preset=boot.a.front.preset else {throw PairedAnalogFile.invalid}
                let band=preset.band(selected.input)
                if let fixed=checks.choice {
                    guard file.pairedLevels != nil else {throw PairedAnalogFile.invalid}
                    kind=fixture ? "jointInputFixture":"jointInput"
                    trigger=Trigger(input:fixed.input,levelMV:fixed.levelMV,divisor:1,rising:fixed.rising,
                                    requestedBandwidthMHz:fixed.held.bandwidthMHz(band)[fixed.input],
                                    requestedRangeMV:fixed.rangeMV)
                } else {
                    kind=boot.sharedBurst ? (fixture ? "jointBurstFixture":"jointBurst"):(fixture ? "jointFixture":"joint")
                    trigger=Trigger(input:selected.input,levelMV:selected.levelMV,divisor:1,rising:selected.rising,
                                    requestedBandwidthMHz:band,requestedRangeMV:boot.a.front.rangeMV)
                }
                edges=file.edges
                card="AB"
                hash=file.fileSHA256
                paired=PairIndex(cards:["A","B"],firstGroups:records.map { $0.map(\.first) },
                                 referenceTicks:records.map { $0.map(\.reference) },
                                 intervalDeltaTicks:checks.deltaTicks,equalSpacing:checks.sameSpacing,
                                 tableSHA256:tables,retainedSHA256:file.header.summaries.map(\.dataSHA256),
                                 triggerCard:"A",rowOrigin:"segment",skewVerified:false,
                                 listenerFront:version>=127 ? try ListenerSettings(boot.b):nil,
                                 fixedLevels:file.pairedLevels,holdoffTicks:checks.input?.fields["InputHoldoffTicks"],
                                 edgeWaitLimitUS:checks.input?.fields["InputDeadlineUS"],
                                 edgePollIntervalUS:checks.input?.fields["InputDeadlineUS"].map{$0/80},
                                 intervals:boot.slots>=4 ? checks.spacings:nil)
            } else if source.pathExtension.lowercased()=="pxburst" {
                let file=try BurstFile.open(source)
                burst=file
                edges=file.edges
                kind="comparatorBurst"
                card=file.source.card
                hash=hex(file.sourceDigest)
                version=file.source.table.version
                let choice=file.source.trigger
                guard let band=file.source.front.bandMHz, let span=file.source.front.rangeMV else {throw AnalogCapture.invalid}
                trigger=Trigger(input:choice.input,levelMV:Double(choice.levelMV),divisor:1,rising:choice.rising,
                                requestedBandwidthMHz:band,requestedRangeMV:span)
            } else {
                let file=try FullAnalogFile.open(source)
                fast=file
                let sender=file.source
                edges=file.edges
                kind=sender.source=="fixture" ? "fastFixture":"fast"
                card=sender.card
                hash=hex(file.sourceDigest)
                version=sender.table.version
                let choice=sender.trigger
                guard let requestedBand=sender.front.bandMHz else {throw AnalogCapture.invalid}
                trigger=Trigger(input:choice.input,levelMV:Double(choice.levelMV),divisor:1,rising:choice.rising,
                                requestedBandwidthMHz:requestedBand,
                                requestedRangeMV:version>=100 ? sender.front.rangeMV:nil)
            }
            scale=edges.compactMap { $0?.scale }.first
            for (n,reading) in edges.enumerated() {
                for lane in reading?.lanes ?? [] {
                    steps.append(Step(label:card+String(n+1),column:lane.column,deltaCodes:lane.delta,
                                      halfStepMinusReference:lane.halfGroups,thresholdMinusReference:lane.levelGroups,
                                      transitionGroups:lane.transitionGroups,transitionBlockGroups:FullEdgeReadout.width))
                }
            }
            name=source.lastPathComponent
        } else { throw ScopeError("Select a local .pxedge, .pxfast, .pxburst or .pxjoint file") }
        if let scale {
            for i in steps.indices {
                let delta=steps[i].deltaCodes
                steps[i].equivalentMV=scale.equivalentMV(deltaCodes:delta)
                steps[i].residualCodes=delta-scale.predictedCodes
            }
        }
        let index=Index(version:version,source:name,sourceKind:kind,sourceSHA256:hash,
                        encoding:"signed10",calibrated:false,timebaseVerified:false,
                        physicalChannelsVerified:false,parts:[],analogTrigger:trigger,
                        internalSteps:steps.isEmpty ? nil:steps,offsetStepScale:scale,
                        captureRound:fast?.source.round,paired:paired)
        return (index,card,short,fast,joint,burst)
    }

    static func inspectSteps(_ source:URL) throws -> Index {
        try analog(source).index
    }

    /// Each part has at most 983040 groups, below the workbench's row limit.
    /// Validate the entire source before writing a new directory. Verify
    /// batch or page hashes before publishing the index as the last file.
    static func write(_ source:URL,to directory:URL) throws -> Index {
        guard source.isFileURL,directory.isFileURL else {throw ScopeError("Use a local data file and a new directory")}
        let version:Int, kind:String, name:String, hash:String
        var selected=[DMAWindow]()
        let stream:RingFile?
        var duo:DuoRecording?
        var depth:DepthFile?
        var short:[AnalogCapture.Window]?
        var slots:Slots?
        var joint:PairedAnalogFile?
        var card=""
        var preview:Index?
        if ["pxedge","pxfast","pxburst","pxjoint"].contains(source.pathExtension.lowercased()) {
            let checked=try analog(source)
            preview=checked.index
            card=checked.card
            short=checked.short
            slots=checked.fast.map(Slots.init) ?? checked.burst.map(Slots.init)
            joint=checked.joint
            version=checked.index.version
            kind=checked.index.sourceKind
            name=checked.index.source
            hash=checked.index.sourceSHA256
            stream=nil
        } else if source.pathExtension.lowercased()=="pxreturn" {
            let file=try ReturnFile.open(source)
            guard file.returnResponse != nil,file.levels==nil else {throw ManualReport.invalid}
            kind="biasReturn"
            card=file.source.card
            hash=hex(file.sourceDigest)
            version=file.source.local.table.version
            name=source.lastPathComponent
            stream=nil
            slots=Slots(file)
        } else if ["pxinput","pxpassive","pxmanual"].contains(source.pathExtension.lowercased()) {
            let file=try Slots.centered(source)
            guard let levels=file.levels else {throw CenteredLevels.invalid}
            version=levels.version
            kind=levels.origin=="fixture" ? "passiveFixture":levels.comparator == nil ? "manual":"input"
            card=levels.card
            hash=file.digest
            name=source.lastPathComponent
            stream=nil
            slots=file
        } else if source.pathExtension.lowercased()=="pxdepth" {
            let file=try DepthFile.open(source)
            stream=nil
            depth=file
            version=file.report.probeVersion
            kind=file.report.origin=="fixture" ? "depthFixture":"depth"
            name=source.lastPathComponent
            hash=file.report.retainedSHA256
        } else if source.pathExtension.lowercased()=="pxduo" {
            let file=try DuoRecording.open(source)
            stream=nil
            duo=file
            version=file.index.probeVersion
            kind=file.index.origin=="fixture" ? "duoFixture":"duo"
            name=source.lastPathComponent
            hash=hex(SHA256.hash(data:try DuoRecording.bytes(file.index)))
        } else if source.pathExtension.lowercased()=="pxstream" {
            let file=try RingFile.open(source)
            stream=file
            version=file.report.probeVersion
            kind=file.report.origin
            name=source.lastPathComponent
            hash=file.report.sha256
        } else {
            stream=nil
            let w=try DMAWindow.open(source)
            version=w.version;kind="session";name=w.manifest.lastPathComponent
            hash=hex(w.digest)
            for key in w.available {
                let entry=try key==w.label ? w:DMAWindow.open(w.manifest,selection:key,expectedDigest:w.digest)
                guard entry.label==key,entry.values.count>0,entry.values.count%4==0 else {
                    throw ScopeError("Word count does not match the four-lane DMA order")
                }
                selected.append(entry)
            }
        }
        guard Darwin.mkdir(directory.path,0o700)==0 else {throw ScopeError("Export requires a new directory that does not exist yet")}
        var parts=[Part]()
        func part(_ label:String,number:Int,start:Int,reference:Int?,pattern:Bool,
                  pageCount:Int,load:(Int)throws->(Int,[[Int16]])) throws {
            let title="v\(version)-\(label)-"+String(format:"%03d",number)+".csv"
            let path=directory.appendingPathComponent(title)
            let fd=Darwin.open(path.path,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
            guard fd>=0 else {throw ScopeError("Could not create \(title)")}
            let handle=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer {try? handle.close()}
            var digest=SHA256()
            var groups=0
            func append(_ data:Data) throws {
                try handle.write(contentsOf:data)
                digest.update(data:data)
            }
            let paired=joint != nil
            try append(paired ? pairedHeader:header)
            for j in 0..<pageCount {
                try autoreleasepool {
                    let (first,columns)=try load(j)
                    guard first==start+groups,columns.count==(paired ? 8:4),let n=columns.first?.count,n>0,
                          n<=Waveform.maxSamples-groups,columns.allSatisfy({$0.count==n}) else {
                        throw ScopeError("Missing export pages or mismatched channel lengths")
                    }
                    var text=""
                    text.reserveCapacity(120000)
                    for i in 0..<n {
                        text+="\(first+i),\(columns[0][i]),\(columns[1][i]),\(columns[2][i]),\(columns[3][i])"
                        if paired {
                            text+=",\(columns[4][i]),\(columns[5][i]),\(columns[6][i]),\(columns[7][i])"
                        }
                        text+="\n"
                        if i%4096==4095 {
                            try append(Data(text.utf8))
                            text.removeAll(keepingCapacity:true)
                        }
                    }
                    if !text.isEmpty {try append(Data(text.utf8))}
                    groups+=n
                }
            }
            try handle.synchronize()
            try handle.close()
            parts.append(Part(file:title,label:label,firstGroup:start,groups:groups,referenceGroup:reference,
                              internalPattern:pattern,csvSHA256:hex(digest.finalize())))
        }
        do {
            if let windows=short {
                for (i,window) in windows.enumerated() {
                    try part(card+String(i+1),number:1,start:window.first,
                             reference:window.first+PXIeRecordPoints/2,pattern:false,pageCount:1) { _ in
                        (window.first,window.columns)
                    }
                }
                guard parts.count==2,parts.allSatisfy({ $0.groups==PXIeRecordPoints }),
                      hex(SHA256.hash(data:try boundedFile(source,maxMiB:1)))==hash else { throw AnalogCapture.invalid }
            } else if let file=joint {
                try file.withVerifiedPages { readPage in
                    for slot in file.checks.recordsA.indices {
                        var position=0
                        for page in stride(from:1,through:FullAnalogFile.pages,by:pagesPerPart) {
                            let pages=min(pagesPerPart,FullAnalogFile.pages-page+1)
                            try part(card+String(slot+1),number:1+(page-1)/pagesPerPart,start:position,
                                     reference:file.checks.recordsA[slot].origin.before,pattern:false,pageCount:pages) { j in
                                let p=try readPage(page+j,slot)
                                return (p.first,p.columns)
                            }
                            position+=parts.last?.groups ?? 0
                        }
                        guard position==FullAnalogRecord.groups else { throw PairedAnalogFile.invalid }
                    }
                }
            } else if let file=slots {
                try file.withPages { readPage in
                    for (slot,record) in file.records.enumerated() {
                        var position=record.first
                        for page in stride(from:1,through:FullAnalogFile.pages,by:pagesPerPart) {
                            let pages=min(pagesPerPart,FullAnalogFile.pages-page+1)
                            try part(card+String(slot+1),number:1+(page-1)/pagesPerPart,start:position,
                                     reference:record.first+record.origin.before,pattern:false,pageCount:pages) { j in
                                let p=try readPage(page+j,slot)
                                return (record.first+p.first,p.columns)
                            }
                            position+=parts.last?.groups ?? 0
                        }
                        guard position==record.first+FullAnalogRecord.groups else { throw FullAnalogFile.invalid }
                    }
                }
                guard let d=file.records.first?.depth,file.records.count==d.rawValue,
                      file.records.allSatisfy({$0.depth==d}),
                      d == .two || (kind=="comparatorBurst" && BurstLayout(d,version:version) != nil && file.levels==nil) ||
                      (file.levels?.slots.count==d.rawValue &&
                        ((kind=="input" && version>=d.minimumVersion) ||
                         (kind=="manual" && d.localAllowed(version) && file.localRound==nil)))
                else { throw FullAnalogFile.invalid }
            } else if let file=depth {
                var position=file.report.firstGroup
                for page in stride(from:1,through:file.pages,by:pagesPerPart) {
                    let pages=min(pagesPerPart,file.pages-page+1)
                    try part(file.report.label,number:parts.count+1,start:position,reference:file.report.referenceGroup,
                             pattern:false,pageCount:pages) { j in
                        let p=try file.page(page+j)
                        return (p.firstGroup,p.columns)
                    }
                    position+=parts.last?.groups ?? 0
                }
                guard position==file.report.firstGroup+file.report.groups else {throw ScopeError("Deep record export group count mismatch")}
            } else if stream != nil || duo != nil {
                let members=duo.map{[$0.a,$0.b]} ?? [stream].compactMap{$0}
                for file in members {
                    var position=0
                    for page in stride(from:1,through:file.pages,by:pagesPerPart) {
                        let pages=min(pagesPerPart,file.pages-page+1)
                        try part(file.report.card+"S",number:1+(page-1)/pagesPerPart,start:position,reference:nil,
                                 pattern:false,pageCount:pages) { j in
                            let p=try file.page(page+j)
                            return (p.firstGroup,p.columns)
                        }
                        position+=parts.last?.groups ?? 0
                    }
                    guard position==file.report.groups else {throw ScopeError("Stream export group count mismatch")}
                }
                if let duo {
                    guard try DuoRecording.open(source).index==duo.index else { throw DuoRecording.invalid }
                }
            } else {
                for w in selected {
                    let first=w.position?.firstGroup ?? 0
                    try part(w.label,number:1,start:first,reference:w.position?.referenceGroup,
                             pattern:w.pattern,pageCount:1) { _ in
                        (first,Playback.dma(w).codeTraces.map(\.data))
                    }
                }
            }
            guard !parts.isEmpty else {throw ScopeError("No raw codes available to export")}
            let centeredTrigger=slots?.levels.flatMap { value in
                value.comparator.map { c in
                    Trigger(input:c.input,levelMV:c.requestedMV,
                            divisor:1,rising:c.rising,requestedBandwidthMHz:value.bandwidthMHz?[c.input] ?? value.bandMHz,
                            requestedRangeMV:value.rangesMV?[c.input] ?? value.rangeMV)
                }
            }
            let index=Index(version:version,source:name,sourceKind:kind,sourceSHA256:hash,
                            encoding:"signed10",calibrated:false,timebaseVerified:false,
                            physicalChannelsVerified:false,parts:parts,analogTrigger:preview?.analogTrigger ?? centeredTrigger,
                            internalSteps:preview?.internalSteps,offsetStepScale:preview?.offsetStepScale,
                            captureRound:preview?.captureRound ?? slots?.localRound,paired:preview?.paired,duo:duo?.index,centered:slots?.levels,
                            streamFront:stream?.report.front,returnResponse:slots?.response)
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys,.prettyPrinted]
            try encoder.encode(index).write(to:directory.appendingPathComponent("index.json"),options:.withoutOverwriting)
            return index
        } catch {
            try? Data(error.localizedDescription.utf8).write(to:directory.appendingPathComponent("INCOMPLETE.txt"),
                                                        options:.withoutOverwriting)
            throw error
        }
    }
}

/// Offline lag check for verified SD200 archives. Central groups run from
/// 2 through count - 3 on each page, so every lag has the same support.
/// Independent page means prevent a common DC shift from dominating a
/// long recording. No filtering or DC correction is applied to the file.
enum LaneAudit {
    static let lags = [-2,-1,0,1,2]

    struct Pair: Codable {
        let x, y, usablePages, adjacentPages: Int
        let rho, minimum, maximum: [Double?]
    }
    struct Report: Codable {
        let source, origin, digest, digestScope, card: String
        let version, record, divisor, groups, pages, centerGroups: Int
        let lags: [Int]
        let pairs: [Pair]
        let orderVerified, timebaseVerified, physicalChannelsVerified: Bool
    }

    private struct Covariance {
        var xx = 0.0, yy = 0.0, xy = 0.0

        mutating func add(_ p: Self) {
            xx += p.xx
            yy += p.yy
            xy += p.xy
        }
        var correlation: Double? {
            guard xx > 0, yy > 0 else { return nil }
            return min(1,max(-1,xy / sqrt(xx * yy)))
        }
        // Inputs are signed 10-bit codes. At most 122880 per column
        // enter one calculation, so centered products fit in Int64.
        init() {}
        init(_ x: [Int16], _ y: [Int16], _ lag: Int) {
            var sx: Int64=0, sy: Int64=0, x2: Int64=0, y2: Int64=0, product: Int64=0
            let n=Int64(x.count-4)
            for i in 2..<(x.count-2) {
                let a=Int64(x[i]), b=Int64(y[i+lag])
                sx+=a
                sy+=b
                x2+=a*a
                y2+=b*b
                product+=a*b
            }
            xx=Double(n*x2-sx*sx)/Double(n)
            yy=Double(n*y2-sy*sy)/Double(n)
            xy=Double(n*product-sx*sy)/Double(n)
        }
    }

    private struct Accumulator {
        let x, y: Int
        var stats=Array(repeating:Covariance(),count:lags.count)
        var low=Array<Double?>(repeating:nil,count:lags.count)
        var high=Array<Double?>(repeating:nil,count:lags.count)
        var valid=0, adjacent=0

        mutating func ingest(_ columns: [[Int16]]) {
            var row=[Double]()
            for (k,lag) in lags.enumerated() {
                let c=Covariance(columns[x],columns[y],lag)
                stats[k].add(c)
                if let r=c.correlation {
                    row.append(r)
                    low[k]=min(low[k] ?? r,r)
                    high[k]=max(high[k] ?? r,r)
                }
            }
            guard row.count==lags.count else { return }
            valid+=1
            // Positive correlation of X[i] with both Y[i-1] and Y[i].
            // This is a descriptive ranking, never a wiring assertion.
            if min(row[1],row[2]) > max(abs(row[0]),abs(row[3]),abs(row[4])) {
                adjacent+=1
            }
        }
        var result: Pair {
            Pair(x:x,y:y,usablePages:valid,adjacentPages:adjacent,
                 rho:stats.map(\.correlation),minimum:low,maximum:high)
        }
    }

    static func measure(groups:Int,pages:Int,read:(Int)throws->(Int,[[Int16]])) throws -> [Pair] {
        var pairs=(0..<3).flatMap { x in ((x+1)..<4).map { y in Accumulator(x:x,y:y) } }
        guard (1...256).contains(pages), (5...32_000_000).contains(groups) else { throw invalid }
        var start=0
        for page in 1...pages {
            try autoreleasepool {
                let (first,columns)=try read(page)
                guard first==start,columns.count==4,let count=columns.first?.count,
                      (5...122880).contains(count),count<=groups-start,
                      columns.allSatisfy({ $0.count==count && $0.allSatisfy { (-512...511).contains($0) } })
                else { throw invalid }
                for k in pairs.indices { pairs[k].ingest(columns) }
                start+=count
            }
        }
        guard start==groups else { throw invalid }
        return pairs.map(\.result)
    }
    static var invalid: ScopeError { ScopeError("Four-lane timing verification requires a complete full-rate deep record or stream") }

    static func inspect(_ url: URL) throws -> [Report] {
        func analyze(_ origin:String,_ digest:String,_ scope:String,_ card:String,_ version:Int,
                     _ record:Int,_ divisor:Int,_ groups:Int,_ pages:Int,
                     _ load:(Int)throws->(Int,[[Int16]])) throws -> Report {
            let pairs=try measure(groups:groups,pages:pages,read:load)
            return Report(source:url.lastPathComponent,origin:origin,digest:digest,digestScope:scope,card:card,
                    version:version,record:record,divisor:divisor,groups:groups,pages:pages,
                    centerGroups:groups-4*pages,lags:lags,pairs:pairs,orderVerified:false,
                    timebaseVerified:false,physicalChannelsVerified:false)
        }
        switch url.pathExtension.lowercased() {
        case "pxdepth":
            let file=try DepthFile.open(url), r=file.report
            return [try analyze(r.origin,r.retainedSHA256,"retained",r.card,r.probeVersion,
                                r.record,1,r.groups,file.pages) { n in
                let p=try file.page(n)
                return (p.firstGroup-r.firstGroup,p.columns)
            }]
        case "pxreturn":
            let file=try ReturnFile.open(url)
            let s=file.source.local
            return try file.withVerifiedPages {readPage in
                try (0..<2).map { i in
                    try analyze(s.source,file.report.dataSHA256[i],"retained",s.card,s.table.version,
                                i+1,1,FullAnalogRecord.groups,FullAnalogFile.pages) { n in
                        let p=try readPage(n,i)
                        return (p.first,p.columns)
                    }
                }
            }
        case "pxpassive","pxinput","pxmanual":
            let file=try LaneExport.Slots.centered(url)
            guard let v=file.levels else {throw CenteredLevels.invalid}
            var output=[Report]()
            try file.withPages { readPage in
                output=try v.slots.map { slot in
                    try analyze(v.origin,slot.dataSHA256,"retained",v.card,v.version,slot.record,1,
                                v.groupsPerSlot,FullAnalogFile.pages) { n in
                        let p=try readPage(n,slot.record-1)
                        return (p.first,p.columns)
                    }
                }
            }
            return output
        case "pxburst":
            let file=try BurstFile.open(url), r=file.source
            return try file.withVerifiedPages {readPage in
                try file.records.indices.map { slot in
                    try analyze(r.source,file.report.dataSHA256[slot],"retained",r.card,r.table.version,
                                slot+1,1,FullAnalogRecord.groups,FullAnalogFile.pages) { n in
                        let p=try readPage(n,slot)
                        return (p.first,p.columns)
                    }
                }
            }
        case "pxfast":
            let file=try FullAnalogFile.open(url), r=file.source
            return try file.withVerifiedPages {readPage in
                try (0..<2).map { slot in
                    try analyze(r.source,file.report.dataSHA256[slot],"retained",r.card,r.table.version,
                                slot+1,1,FullAnalogRecord.groups,FullAnalogFile.pages) { n in
                        let p=try readPage(n,slot)
                        return (p.first,p.columns)
                    }
                }
            }
        case "pxjoint":
            let file=try PairedAnalogFile.open(url), s=file.header.source
            return try file.withVerifiedPages {readPage in
                return try (0...1).flatMap { i in
                    try (0..<s.slots).map { slot in
                        try analyze(s.source,file.header.summaries[i].dataSHA256[slot],"retained",
                                    i==0 ? "A":"B",s.a.table.version,slot+1,1,FullAnalogRecord.groups,
                                    FullAnalogFile.pages) { n in
                            let p=try readPage(n,slot)
                            return (p.first,Array(p.columns[4*i..<(4*i+4)]))
                        }
                    }
                }
            }
        case "pxstream","pxduo":
            let files:[RingFile]
            if url.pathExtension.lowercased()=="pxduo" {
                let pair=try DuoRecording.open(url)
                files=[pair.a,pair.b]
            } else {files=[try RingFile.open(url)]}
            return try files.map { file in
                let r=file.report
                return try analyze(r.origin,r.sha256,"frames",r.card,r.probeVersion,
                                   1,r.divisor,r.groups,file.pages) { n in
                    let p=try file.page(n)
                    return (p.firstGroup,p.columns)
                }
            }
        default: throw invalid
        }
    }
}

