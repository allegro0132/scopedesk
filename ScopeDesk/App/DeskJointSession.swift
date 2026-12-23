import Darwin
import Foundation

/// A refusal is never a live connection. The only purpose of old reference
/// times here is to locate a *previous*, fully verified recording on disk.
struct DeskJointHalt:Equatable,Sendable {
    let group,version:Int
    let snapshotCard:String?
    let previous:[UInt64]
    let issues:Int?
    let idleWave,idleStamp,stoppedMask:Int?
    let preArm:Bool
    let source:[String:Int]
    let listener:[String:Int]

    /// DMA pages hold thirteen logical frames. A page can require one
    /// extra transfer per memory wrap. A completed source still lacks
    /// the two archive acknowledgements when its listener fails.
    struct Readback:Equatable,Sendable {
        static let frames=4*FullAnalogRecord.windows
        static let pages=frames/13
        let completed:Int
        let slot:Int
        let address:Int
        let stage:Int
        let failure:Int
        let observed,seek,state,polls,waited,masterUS:Int?

        init?(_ a:[String:Int],_ b:[String:Int]) {
            guard let first=JointSeriesPass(a),let second=JointSeriesPass(b),
                  JointSeriesPass.paired([first,second]) else {return nil}
            for row in [a,b] {
                guard row["PCICommand"]==0,row["JointRetained"]==0,
                      row["JointEventFailure"]==0,row["JointControl"]==0 else {return nil}
            }
            guard a["JointPhase"]==4,a["JointReady"]==1,a["JointRestored"]==1,
                  a["JointFailure"]==0,a["JointReadFailure"]==0,a["JointStage"]==10,
                  a["JointPages"]==Self.pages,a["JointFrames"]==Self.frames,
                  let full=a["JointTransfers"],(Self.frames...Self.frames+4).contains(full),
                  a["JointEventBytes"]==160,a["JointTags"]==188,
                  b["JointPhase"]==5,b["JointReady"]==0,b["JointRestored"]==0,
                  b["JointFailure"]==4,b["JointReadFailure"]==2,b["JointStage"]==9,
                  b["JointEventBytes"]==128,b["JointTags"]==156,
                  b["JointPoints"]==4,b["JointRecords"]==4,b["JointFrontFailure"]==0,
                  b["JointFrontChecks"]==3,b["JointFrontPhase"]==5,
                  let frames=b["JointFrames"],(0..<Self.frames).contains(frames),
                  let pages=b["JointPages"],pages==frames/13,
                  let reads=b["JointTransfers"],(frames+1...frames+5).contains(reads),
                  let index=b["JointWaveSlot"],index==frames/FullAnalogRecord.windows,
                  let at=b["JointLinkAt"],(0..<0x40000).contains(at),
                  let phase=b["JointLinkStage"],(1...255).contains(phase),
                  let reason=b["JointLinkFailure"],(1...255).contains(reason) else {return nil}
            completed=pages
            slot=index+1
            address=at
            stage=phase
            failure=reason
            let details=(b["ProbeVersion"] ?? 0)>=Int(PXIeJointSeekAPI)-0x51600000+5
            observed=details ? b["JointLinkObserved"]:nil
            seek=details ? b["JointWaveSeek"]:nil
            state=details ? b["JointSeekState"]:nil
            polls=details ? b["JointSeekPolls"]:nil
            waited=details ? b["JointSeekWait"]:nil
            masterUS=details ? b["JointLinkMasterUS"]:nil
        }
    }
    let readback:Readback?


    init?(_ observation:DeskObservation) {
        guard observation.state == .fault || observation.state == .incompatible,
              observation.proof==nil,let status=observation.status,
              status.errors.isEmpty,status.probeOK,
              status.capabilitiesOK,status.adcAlignmentOK,
              let binding=observation.binding,binding.otherTunnelFunctions==0,
              binding==DeskBinding(status,host:binding.host),
              DeskDiscovery.eligible(status)==observation.state,
              status.cards.map(\.port)==[2,3] else {return nil}
        let p=status.cards.map(\.probe)
        guard let v=p[0]["ProbeVersion"],(JointSeriesPass.firstVersion...SD200Target.versionNumber).contains(v),
              let n=p[0]["JointPass"],(1...JointSeriesPass.clockLimit).contains(n),
              let preset=p[0]["JointPreset"] else {return nil}
        // Only the clock path can publish a fifth group or a 300 MHz
        // pilot. This diagnostic never enables a retry or a live action.
        if n>JointSeriesPass.limit || preset != 1000 {
            guard let front=JointSeriesPass.clockFront(p),front.field==preset,
                  p[0]["JointChoice"]==34,p[1]["JointChoice"]==0,
                  n<=JointSeriesPass.limit || p.allSatisfy(JointSeriesPass.extended),
                  n==1 || p.allSatisfy({row in
                      row["OscStep"]==min(n-1,JointSeriesPass.limit) && row["OscChecks"]==2 &&
                      row["OscReady"]==1 && row["OscRestored"]==1 && row["OscFailure"]==0 &&
                      row["OscAt"]==0 && row["OscLast"]==0 && (row["OscReference"] ?? 0)>0 &&
                      (row["OscReference"] ?? 0)<=(row["JointPrevious"] ?? 0)
                  }) else {return nil}
        }
        for i in 0..<2 {
            let row=p[i]
            guard row["ProbeVersion"]==v,row["ChassisPort"]==i+2,row["IDStatus"]==1,
                  row["JointPass"]==n,row["JointSource"]==1-i,row["JointBurstCount"]==4,
                  row["JointPreset"]==preset,
                  row["JointArchived"]==0,let old=row["JointPrevious"],old>=0,UInt64(old)<=JointSeriesPass.mask,
                  (n==1)==(old==0) else {return nil}
        }
        readback=Readback(p[0],p[1])
        guard readback != nil || p.allSatisfy({ $0["JointPhase"]==5 && $0["JointReady"]==0 }) else {return nil}
        let stopped=p.indices.filter {p[$0]["JointEventStage"]==2 && p[$0]["JointEventFailure"]==8}
        let problem=stopped.count==1 ? p[stopped[0]]:nil
        snapshotCard=stopped.count==1 ? (stopped[0]==0 ? "A":"B"):nil
        issues=problem?["JointIdleIssues"]
        idleWave=problem?["JointIdleWave"]
        idleStamp=problem?["JointIdleStamp"]
        stoppedMask=problem?["JointIdleStopped"]
        preArm=problem != nil && p.allSatisfy { row in
            row["PCICommand"]==0 && row["JointRetained"]==0 && row["JointArmedPolls"]==0 &&
            row["JointPoints"]==0 && row["JointFrames"]==0 && row["JointTransfers"]==0 &&
            row["JointPages"]==0 && row["JointEventBytes"]==0 && row["JointTags"]==0 &&
            row["JointFirst"]==0 && row["JointLast"]==0 && [0,192].contains(row["JointEventFlags"])
        }
        group=n
        version=v
        previous=p.compactMap {$0["JointPrevious"].flatMap(UInt64.init(exactly:))}
        source=p[0]
        listener=p[1]
    }
}

/// Evidence for locating a completed recording, never for opening a user
/// client. The service identifiers are specific to this driver instance.
struct DeskJointMatch:Equatable,Sendable {
    let status:InstrumentStatus
    let tables:[String]
    let services:[String]
    let version:Int
    let latest:[JointSeriesPass]
    private let interrupted:DeskJointHalt?
    var groups:Int {interrupted.map {$0.group-1} ?? latest.first?.number ?? 1}
    var historyOnly:Bool {interrupted != nil}

    init?(afterStop observation:DeskObservation) {
        guard let halt=DeskJointHalt(observation),halt.group>1,let status=observation.status,
              halt.previous.count==2,status.cards.allSatisfy({card in
                  let p=card.probe
                  return p["PCICommand"]==0 && p["JointRetained"]==0 &&
                      p["CalMatched"]==63 && p["CalReady"]==1 && p["CalCount"]==CalibrationReport.bytes &&
                      p["CalRestored"]==1 && p["CalFailure"]==0 && p["TrimReady"]==1 && p["TrimFailure"]==0
              }) else {return nil}
        let ids=status.cards.compactMap(\.serviceID)
        guard ids.count==2,Set(ids).count==2,!ids.contains(0) else {return nil}
        self.status=status
        version=halt.version
        services=ids.map {"0x"+String($0,radix:16)}
        interrupted=halt
        tables=[]
        latest=[]
    }

    init?(_ status:InstrumentStatus,profiles:[TomicProfile]) {
        guard status.cards.count==2,status.cards.allSatisfy({$0.probe["JointReady"]==1}),
              let target=try? SD200Target(status),target.frontTests==2,target.adjusted==2,
              target.otherTunnelFunctions==0,profiles.map(\.card)==["A","B"],
              profiles.map(\.registryID)==target.cards.map(\.identity),
              profiles.allSatisfy({$0.version==target.version}) else {return nil}
        let ids=target.cards.compactMap(\.serviceID)
        guard ids.count==2,ids[0] != ids[1],!ids.contains(0) else {return nil}
        self.status=status
        interrupted=nil
        tables=profiles.map(\.sha256)
        services=ids.map {"0x"+String($0,radix:16)}
        version=target.version
        latest=JointSeriesPass.confirmed(status.cards.map(\.probe)) ?? []
    }

    /// Reading a saved file after a stop never creates a link proof. Check
    /// both raw inventories and the installation stamp around file validation.
    func verifyPlayback(_ observed:DeskObservation,using feed:DeskDiscovery) throws {
        guard historyOnly else {return try observed.verifySnapshot(using:feed)}
        try Task.checkCancellation()
        guard Self(afterStop:observed)==self,let binding=observed.binding,
              try feed.inventory()==status,DeskBinding(status,host:feed.stamp())==binding
        else {throw SD200Plan.changed}
    }

    func anchors(_ evidence:[JointSeriesPass]) -> Bool {
        guard let stopped=interrupted,evidence.count==2,evidence[0].number==groups,
              evidence[1].number==groups else {return false}
        return evidence.map(\.last)==stopped.previous
    }

    func accepts(_ header:PairedAnalogFile.Header) -> Bool {
        let pair=header.source
        let items=[pair.a,pair.b],cards=status.cards
        guard pair.source=="directDMA",!pair.provenance.simulated,pair.bindings==services,
              header.summaries.count==2 else {return false}
        if historyOnly {
            guard pair.sharedBurst,pair.slots==4,items.allSatisfy({ item in
                let number=Int((item.words.last ?? 0)>>61)
                return (1...groups).contains(number) && item.table.valid(for:.fastArchive(fixture:false))
            }) else {return false}
        }
        let earlier = !latest.isEmpty && pair.sharedBurst &&
            Int((pair.a.words.last ?? 0)>>61)<latest[0].number
        for (i,item) in items.enumerated() {
            let p=cards[i].probe
            if historyOnly {
                guard let trim=item.trim,!trim.published.isEmpty,!item.front.published.isEmpty,
                      trim.published.allSatisfy({p[$0.key]==$0.value}),
                      item.front.published.allSatisfy({p[$0.key]==$0.value}) else {return false}
            }
            guard item.table.registryID==cards[i].identity,item.table.card==(i==0 ? "A":"B"),
                  item.table.version==version,
                  historyOnly ? (item.table.offset==p["CalBase"] && item.table.changes==p["CalChanges"] &&
                      item.table.uniform==p["CalUniform"]) : item.table.sha256==tables[i],
                  item.front.preset==TomicFrontPreset(snapshot:p),
                  historyOnly || earlier || p["JointTransfers"]==header.summaries[i].physicalReads else {return false}
        }
        return true
    }
}

/// Only the 128 KiB header is read by automatic discovery. No sample page
/// is trusted or shown until PairedAnalogFile verifies the complete file.
struct DeskJointSession:Equatable,Sendable {
    struct Interval:Equatable,Sendable {
        let first,last:Int
        let a,b:UInt64
        var delta:Int {a>b ? Int(a-b):Int(b-a)}
    }
    let match:DeskJointMatch
    let url:URL
    let file:FullRecordInput.Identity
    let count,input:Int
    let series:[JointSeriesPass]
    var group:Int {series.first?.number ?? 0}
    let rising,internalSteps:Bool
    let levelMV:Double
    let intervals:[Interval]
    let tableDigests:[String]

    var maximumDelta:Int {intervals.map(\.delta).max() ?? 0}
    var folderLabel:String {String(url.deletingLastPathComponent().lastPathComponent.prefix(8))}

    private init?(_ header:PairedAnalogFile.Header,file:FullRecordInput.Identity,url:URL,match:DeskJointMatch) {
        let pair=header.source
        guard match.accepts(header),
              file.size == PairedAnalogFile.headerSize+pair.slots*PairedAnalogFile.cardSize,
              let checked=try? pair.check(replay:true),let trigger=checked.trigger,
              trigger.input==0 || trigger.input==1, trigger.levelMV.isFinite,
              checked.recordsA.count==pair.slots,checked.recordsB.count==pair.slots else {return nil}
        let states=match.status.cards.map(\.probe)
        guard let evidence=try? JointSeriesPass.metadata(pair,checked) else {return nil}
        series=evidence
        tableDigests=[pair.a,pair.b].compactMap { $0.table.sha256 }
        if match.historyOnly {
            guard evidence.count==2,tableDigests.count==2,
                  evidence[0].number<match.groups || match.anchors(evidence) else {return nil}
        } else if !evidence.isEmpty {
            guard let latest=match.latest.first,evidence[0].number<=latest.number else {return nil}
            if evidence[0].number==latest.number {
                guard evidence==match.latest,let selected=checked.burstTrigger,
                      PairedAnalogTrial.committed(states,expected:selected,burst:true) else {return nil}
            }
        } else if !match.latest.isEmpty {return nil}
        else if pair.fixedInput {
            guard let choice=checked.choice,let listener=pair.listenerPosition,
                  let origin=pair.sharedOrigin,let holdoff=pair.sharedHoldoff,
                  PairedAnalogTrial.finishedInput(states,expected:choice,records:pair.slots,
                       listener:listener,origin:origin,holdoff:holdoff,depth:pair.inputDepth,
                       deadline:pair.sharedDeadline) else {return nil}
        } else {
            guard let selected=checked.burstTrigger ?? checked.source?.trigger,
                  PairedAnalogTrial.committed(states,expected:selected,burst:pair.sharedBurst,
                                              stepDepth:pair.stepLayout?.depth ?? .four) else {return nil}
        }
        let spans=checked.spacings
        guard spans.count==pair.slots*(pair.slots-1)/2,
              spans.allSatisfy({(-1...1).contains($0.deltaTicks)}) else {return nil}
        self.match=match
        self.url=url
        self.file=file
        count=pair.slots
        input=trigger.input
        rising=trigger.rising
        internalSteps = !pair.fixedInput
        levelMV=trigger.levelMV
        intervals=spans.map {Interval(first:$0.first,last:$0.last,a:$0.ticksA,b:$0.ticksB)}
    }

    static func find(_ folder:URL,in root:URL,for match:DeskJointMatch) -> Self? {
        guard let (header,file,url)=readHeader(folder,in:root) else {return nil}
        return Self(header,file:file,url:url,match:match)
    }

    static func readHeader(_ folder:URL,in root:URL) -> (PairedAnalogFile.Header,FullRecordInput.Identity,URL)? {
        let token=folder.lastPathComponent
        let child=root.appendingPathComponent(token,isDirectory:true)
        guard folder.isFileURL,root.isFileURL,UUID(uuidString:token)?.uuidString==token,
              !folder.pathComponents.contains(".."),folder.standardizedFileURL.path==child.standardizedFileURL.path,
              root.resolvingSymlinksInPath().path==root.path else {return nil}
        let parent=open(root.path,O_RDONLY|O_CLOEXEC|O_DIRECTORY|O_NOFOLLOW)
        guard parent>=0 else {return nil}
        defer {close(parent)}
        let dir=openat(parent,token,O_RDONLY|O_CLOEXEC|O_DIRECTORY|O_NOFOLLOW)
        guard dir>=0 else {return nil}
        defer {close(dir)}
        var st=stat()
        guard fstat(dir,&st)==0,st.st_uid==geteuid(),st.st_mode&0o077==0 else {return nil}
        let directory=FullRecordInput.Identity(st)
        let name=PairedAnalogTrial.filename
        let fd=openat(dir,name,O_RDONLY|O_NONBLOCK|O_CLOEXEC|O_NOFOLLOW)
        guard fd>=0 else {return nil}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close()}
        guard fstat(fd,&st)==0,st.st_mode&S_IFMT==S_IFREG,st.st_uid==geteuid(),st.st_nlink==1,
              st.st_mode&0o077==0, [2,4,8,16].contains(where:{
                  st.st_size==PairedAnalogFile.headerSize+$0*PairedAnalogFile.cardSize
              }) else {return nil}
        let id=FullRecordInput.Identity(st)
        guard let bytes=try? file.read(upToCount:PairedAnalogFile.headerSize),
              let header=try? PairedAnalogFile.Header.decode(bytes),
              fstatat(dir,name,&st,AT_SYMLINK_NOFOLLOW)==0,FullRecordInput.Identity(st)==id,
              fstatat(parent,token,&st,AT_SYMLINK_NOFOLLOW)==0,
              FullRecordInput.Identity(st)==directory else {return nil}
        return (header,id,child.appendingPathComponent(name))
    }

    static func candidates(in root:URL,for match:DeskJointMatch) -> [Self] {
        var hits=[Self]()
        for folder in DeskStreamSession.recent(in:root) {
            if Task.isCancelled {return []}
            if let record=autoreleasepool(invoking:{find(folder,in:root,for:match)}) {
                hits.append(record)
                if hits.count>match.groups {break}
            }
        }
        return hits
    }

    /// Start at the latest pair of published receipts. Earlier groups
    /// are offered only through an unbroken chain of both hardware clocks.
    /// A missing older group does not invalidate a verified newer one.
    static func ordered(_ hits:[Self],for match:DeskJointMatch) -> [Self]? {
        guard hits.allSatisfy({$0.match==match}) else {return nil}
        var anchor=match.latest
        if match.historyOnly {
            let saved=hits.filter {match.anchors($0.series)}
            guard let first=saved.first else {return []}
            guard saved.count==1,hits.allSatisfy({$0.tableDigests==first.tableDigests}) else {return nil}
            anchor=first.series
        }
        guard let order=JointSeriesPass.chain(hits.map(\.series),endingAt:anchor) else {return nil}
        return order.map { hits[$0] }
    }

    func current(in root:URL) -> Bool {
        Self.ordered(Self.candidates(in:root,for:match),for:match)?.contains(self)==true
    }

    func accepts(_ item:SD200Recording) -> Bool {
        guard case .joint(let opened,_)=item else {return false}
        return opened.url==url && opened.hasIdentity(file) && match.accepts(opened.header) &&
            (try? JointSeriesPass.metadata(opened.header.source,opened.checks))==series
    }
}

/// A group has two hardware references, one on each card. Names, dates
/// and a single matching clock cannot establish a series. Keep headers and
/// identities only. The displayed group owns the sole retained sample set.
struct DeskJointHistory {
    struct Entry:Identifiable {
        let url:URL
        let identity:FullRecordInput.Identity
        let header:PairedAnalogFile.Header
        let series:[JointSeriesPass]
        let trigger:FullTriggerChoice
        fileprivate(set) var digest:String?
        var id:Int {series[0].number}
        var edgeLabel:String {
            "A"+String(trigger.input)+(trigger.rising ? " ↑  ":" ↓  ") +
                (trigger.levelMV>0 ? "+":"")+String(trigger.levelMV)+" mV"
        }

        init(_ url:URL,identity:FullRecordInput.Identity,header:PairedAnalogFile.Header,
             checks:PairedAnalogSource.Check) throws {
            let pair=header.source
            let info=try JointSeriesPass.metadata(pair,checks)
            guard pair.source=="directDMA",pair.bindings != nil,pair.slots==4,
                  JointSeriesPass.paired(info),let trigger=checks.burstTrigger,
                  identity.size==PairedAnalogFile.burstSize else {throw mismatch}
            self.url=url
            self.identity=identity
            self.header=header
            self.series=info
            self.trigger=trigger
        }

        init(_ url:URL) throws {
            try SD200ReadStage.observer?(.header)
            let file=try FullRecordInput(url)
            guard file.count==PairedAnalogFile.burstSize else {throw mismatch}
            let header=try PairedAnalogFile.Header.decode(file.read(PairedAnalogFile.headerSize))
            try self.init(url,identity:file.identity,header:header,checks:header.source.check(replay:true))
        }

        func sameSession(as anchor:Entry) -> Bool {
            let pair=header.source,other=anchor.header.source
            return pair.bindings==other.bindings &&
                pair.a.table==other.a.table && pair.b.table==other.b.table &&
                pair.a.front==other.a.front && pair.b.front==other.b.front &&
                pair.a.trim==other.a.trim && pair.b.trim==other.b.trim
        }

        func matches(_ file:PairedAnalogFile) -> Bool {
            file.url==url && file.hasIdentity(identity) && (digest==nil || file.fileSHA256==digest)
        }

        mutating func verified(_ file:PairedAnalogFile) throws {
            guard matches(file),try header.bytes()==file.header.bytes() else {throw changed}
            digest=file.fileSHA256
        }

        mutating func read() throws -> PairedAnalogFile {
            try SD200ReadStage.observer?(.header)
            let file=try PairedAnalogFile.open(url)
            try verified(file)
            return file
        }
    }

    static var mismatch:ScopeError {
        ScopeError(L("Choose consecutive .pxjoint groups from one dual-card session."))
    }
    static var changed:ScopeError {
        ScopeError(L("A linked recording changed. Reopen the group files to check them again."))
    }

    private(set) var entries:[Entry]
    init(_ rows:[Entry]) throws {
        guard (1...JointSeriesPass.clockLimit).contains(rows.count),
              let last=rows.max(by:{$0.id<$1.id}),rows.allSatisfy({$0.sameSession(as:last)}),
              last.id<=JointSeriesPass.limit || rows.allSatisfy({
                  $0.trigger.key==34 && $0.header.source.a.table.version>=Int(PXIeApertureAPI)-0x51600000+5
              }),
              let order=JointSeriesPass.chain(rows.map(\.series),endingAt:last.series),
              order.count==rows.count else {throw Self.mismatch}
        entries=order.map {rows[$0]}
    }

    /// Recheck every member at the boundary, including a previously
    /// validated file that may have been moved during another long read.
    func checkIdentities() throws {
        for entry in entries {
            guard (try? FullRecordInput(entry.url).identity)==entry.identity else {throw Self.changed}
        }
    }

    /// Keep the selected group on screen. Siblings are decoded on demand.
    mutating func localSelection(_ url:URL,slot:Int) throws ->SD200Recording {
        guard (0..<4).contains(slot),let i=entries.firstIndex(where:{$0.url==url}) else {throw Self.mismatch}
        try checkIdentities()
        let file=try entries[i].read()
        try checkIdentities()
        return .joint(file,slot)
    }

    /// Manual selections are explicit. Never infer additional files from
    /// the parent directory. Fully check each selected payload, ending on
    /// the first group so it can be displayed without a second decode.
    static func open(_ urls:[URL],progress:DeskRecordingOpen?=nil) throws -> (Self,SD200Recording) {
        guard (2...JointSeriesPass.clockLimit).contains(urls.count),Set(urls).count==urls.count,
              urls.allSatisfy({$0.isFileURL && $0.pathExtension.lowercased()=="pxjoint"})
        else {throw mismatch}
        var history=try Self(urls.map {try Entry($0)})
        try history.checkIdentities()
        for (offset,i) in history.entries.indices.reversed().enumerated() {
            try progress?.checking(history.entries[i].url,number:offset+1)
            let file=try autoreleasepool {try history.entries[i].read()}
            if i==0 {
                try history.checkIdentities()
                return (history,.joint(file,0))
            }
        }
        throw mismatch
    }

    /// The device shelf has already matched each header against the live
    /// receipts. Validate a sibling's full payload only when it is chosen.
    static func shelf(_ rows:[DeskJointSession],selected:DeskJointSession,
                      opened:SD200Recording) throws -> Self? {
        guard rows.count>1 else {return nil}
        guard case .joint(let file,_)=opened,rows.contains(selected) else {throw changed}
        var history=try Self(rows.map {row in
            let entry=try Entry(row.url)
            guard entry.identity==row.file,entry.series==row.series,
                  entry.header.source.bindings==file.header.source.bindings else {throw changed}
            return entry
        })
        guard let i=history.entries.firstIndex(where:{$0.url==file.url}) else {throw changed}
        try history.entries[i].verified(file)
        try history.checkIdentities()
        return history
    }

    /// In-process successive captures are already fully decoded. Do not
    /// access the filesystem or the hardware from the main actor.
    static func captured(_ recording:SD200Recording,after previous:Self?) -> Self? {
        guard case .joint(let file,_)=recording,
              var row=try? Entry(file.url,identity:file.fileIdentity,header:file.header,checks:file.checks)
        else {return nil}
        row.digest=file.fileSHA256
        return (try? Self((previous?.entries ?? [])+[row])) ?? (try? Self([row]))
    }

    func current(_ recording:SD200Recording?) -> Int? {
        guard case .joint(let file,_)=recording else {return nil}
        return entries.first(where:{$0.digest != nil && $0.matches(file)})?.id
    }

    mutating func select(_ group:Int,from recording:SD200Recording?) throws -> SD200Recording {
        guard let current=current(recording),current != group,case .joint(_,let slot)=recording,
              let i=entries.firstIndex(where:{$0.id==group}),(0..<4).contains(slot) else {throw Self.mismatch}
        try checkIdentities()
        let file=try entries[i].read()
        try checkIdentities()
        return .joint(file,slot)
    }
}
