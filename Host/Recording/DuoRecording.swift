import Foundation
import CryptoKit

/// Validate concurrency and exclusive DMA in the host's monotonic time
/// domain. The board counters and first ADC samples have independent origins.
struct DuoTiming:Codable,Equatable {
    let arms:[RingArmTime]
    let overlapUS,minIdleUS,maxTurnUS:UInt64
    let windowsPerCard:Int
    let triggerShared,phaseVerified:Bool
    var start:DuoStart?=nil

    init(arms:[RingArmTime],turns:[[RingTurn]],first:[Int],last:[Int],seconds:Int=8,shared:DuoStart?=nil) throws {
        let deadline=RingReport.deadline(seconds)
        guard RingReport.duoDurations.contains(seconds),arms.count==2,arms.allSatisfy(\.valid),first.count==2,last.count==2,turns.count==2,
              (1...RingReport.limit(seconds)).contains(turns[0].count),turns[0].count==turns[1].count,
              PXIeDuoBoundary(UInt32(RingReport.limit(seconds)),UInt32(turns[0].count))==1
        else {throw DuoRecording.invalid}
        let t0=min(arms[0].beginUS,arms[1].beginUS)
        let t1=max(arms[0].endUS,arms[1].endUS)
        guard t1-t0<UInt64(PXIeDuoMaxArmGapUS) else {throw DuoRecording.invalid}
        var start:UInt64=0,finish=UInt64.max
        for c in 0...1 {
            guard first[c]>=0,first[c]<last[c],last[c]<deadline,
                  UInt64(first[c])>=arms[c].endUS-arms[c].beginUS else {throw DuoRecording.invalid}
            start=max(start,arms[c].beginUS+UInt64(first[c]))
            finish=min(finish,arms[c].beginUS+UInt64(last[c]))
        }
        guard start<finish else {throw DuoRecording.invalid}
        var gap=UInt64.max,peak:UInt64=0,prior:UInt64=0
        for j in turns[0].indices {
            for c in 0...1 {
                let t=turns[c][j]
                guard t.beginUS>=start,t.beginUS>=prior,t.beginUS<t.endUS,
                      t.endUS<=arms[c].beginUS+UInt64(last[c]) else {throw DuoRecording.invalid}
                if prior>0 {gap=min(gap,t.beginUS-prior)}
                peak=max(peak,t.endUS-t.beginUS)
                prior=t.endUS
            }
        }
        self.arms=arms
        overlapUS=finish-start
        minIdleUS=gap
        maxTurnUS=peak
        windowsPerCard=turns[0].count
        self.start=shared
        triggerShared=shared != nil
        phaseVerified=false
    }
}

extension StreamMemory {
    func saveVerified(to folder:URL,progress:StreamSaveProgress?=nil) throws {
        try export(to:folder,progress:progress) { stage,checked in
            if note(DuoRecording.filename) != nil {
                let pair=try DuoRecording.fromMemory(self)
                let saved=try DuoRecording.inspect(stage.appendingPathComponent(DuoRecording.filename),copies:checked)
                guard saved.index==pair.index else {throw Self.invalid}
            } else if note(DuoNoStart.filename) != nil {
                guard try DuoNoStart.published(stage)==DuoNoStart.fromMemory(self) else {throw Self.invalid}
            } else {
                for name in ["A","B"] where note(name+"-no-start.json") != nil {
                    guard try RingReport.reopen(stage,card:name,noStart:true)==outcome(name,noStart:true).report
                    else {throw Self.invalid}
                }
            }
        }
    }
}

/// The only entry point to a saved pair is its manifest. Member names are
/// fixed, never paths supplied by a recording. Rebuild all timing bounds
/// from the retained frames and compare the two canonical report digests.
struct DuoRecording {
    struct Continuation:Codable,Equatable {
        let round:Int
        let previousStops:[Int]
    }
    struct Index:Codable,Equatable {
        let format,origin:String
        let probeVersion,divisor,groupsPerCard:Int
        let registryIDs,frameSHA256,reportSHA256:[String]
        let timing:DuoTiming
        let stoppedEarly:Bool
        let referenceSource:String
        let calibrated,timebaseVerified,physicalChannelsVerified:Bool
        var fronts:[RingFront]?=nil
        // Omit the legacy 8 s default to preserve canonical v108+ files.
        var requestedSeconds:Int?=nil
        var continuation:Continuation?=nil
        var round:Int { continuation?.round ?? 1 }
        var duration:Int { requestedSeconds ?? DuoRecording.seconds }
    }
    struct CodeReport:Encodable,Equatable {
        let index:Index
        let manifestSHA256:String
        let cards:[RingCodeLevels]
        let codeCount:Int
    }

    /// Statistics inherit the verified order of the two streams.
    /// A verified common start never establishes a sample origin or scale.
    func codeReport() throws -> CodeReport {
        let cards=[a.levels,b.levels]
        guard cards.map(\.card)==["A","B"],cards.map(\.registryID)==index.registryIDs,
              cards.map(\.frameSHA256)==index.frameSHA256,
              cards.allSatisfy({$0.groups==index.groupsPerCard && $0.probeVersion==index.probeVersion &&
                                $0.origin==index.origin && $0.divisor==index.divisor && $0.lanes.count==4 &&
                                $0.stoppedEarly==index.stoppedEarly}) else {throw Self.invalid}
        let hash=try SHA256.hash(data:Self.bytes(index)).map{String(format:"%02x",$0)}.joined()
        return CodeReport(index:index,manifestSHA256:hash,cards:cards,codeCount:8*index.groupsPerCard)
    }

    static let marker="SD200U01",startMarker="SD200U02",gateMarker="SD200U03"
    static let command="duo-stream-disconnected",frontCommand="duo-front-disconnected"
    static let nextCommand="duo-next-disconnected"
    static let filename="AB.pxduo"
    static let seconds=8
    static var invalid:ScopeError { ScopeError("Dual-board stream windows, arm times or alternating transfer order do not match") }
    let url:URL
    let index:Index
    let a,b:RingFile

    static func mayArm(_ boards:[[String:Int]],conditioned:Bool=false) -> Bool {
        let source=conditioned ? PXIeRingAfterFront:0
        guard RingReport.predecessor(boards)==source,RingReport.nextRound(boards,card:"A")==1 else {return false}
        let bypass=conditioned ? []:["Cal","Analog","Trim"]
        let exclude=bypass+["Edge","Fast","Joint","Response","Ring","Stream","Cross","Sense","Input","Manual","Tick","Launch",
                     "Depth","Preview","Record","Events","Wave","Listen","Repeat","Second"]
        return boards.allSatisfy { p in
            p["ProbeVersion"]==Int(PXIeStampAPI)-0x51600000+5 &&
            (!conditioned || p["ProbeVersion",default:0]>=121) && p["Recheck"]==2 && p["RecheckRestored"]==1 &&
            p["PatternMatched"]==1 && p["PatternRestored"]==1 && p["ADCIdentifier"]==0x41c &&
            p["AlignADC"]==0x8e0 && p["ConfigStatus"]==32 && p["StampReady"]==1 &&
            !p.keys.contains { p.hasLiveActivity($0) || exclude.contains(where:$0.hasPrefix) }
        }
    }

    static func completedWait(_ p:[[String:Int]],key:Int?=nil,seconds:Int?=nil) -> Bool {
        guard p.count==2,let version=p[0]["ProbeVersion"],version>=213,
              let marker=p[0]["RingFrontGate"],let raw=UInt32(exactly:marker) else {return false}
        let actual=PXIeDuoGateChoice(UInt64(raw))
        guard actual != 0,key==nil || key==Int(actual),let count=p[0]["RingLimit"],
              let duration=RingReport.duration(limit:count,divider:6250),seconds==nil || duration==seconds else {return false}
        for (i,row) in p.enumerated() {
            guard row["ProbeVersion"]==version,row["RingNoStart"]==1,row["RingDuo"]==1,
                  row["StreamDivisor"]==6250,row["RingLimit"]==count,
                  [2,3].contains(row["Recheck"] ?? -1),
                  RingReport.closedRound(row,source:PXIeRingAfterFront)==1,
                  let tag=row["RingFrontGate"],let peer=UInt32(exactly:tag),
                  PXIeDuoGateChoice(UInt64(peer))==actual,(PXIeDuoSource(peer) != 0)==(i==0)
            else {return false}
        }
        return mayArm(RingReport.trimContext(p).map {row in
            var base=row
            base["Recheck"]=2
            return base
        },conditioned:true)
    }

    /// A uniform, fully released pair is required before offering a new
    /// manual recording. A closed short file remains playable but is final.
    static func nextIndependent(_ p:[[String:Int]]) -> Int? {
        guard committed(p),let n=p[0]["RingClosed"],n>0,n<Int(PXIeDuoRepeatLimit),
              p.allSatisfy({ row in
                  row["Recheck"]==2 && row["RingFrontKey"]==1000 && RingFront.settings(row)==1000 &&
                  row["RingDuoReady"] != 0 &&
                  row["RingSource"]==PXIeRingAfterFront && row["StreamDivisor"]==6250 &&
                  row["RingLimit"]==PXIeRingFourCount && row["StreamCompleted"]==PXIeRingFourCount &&
                  row["RingEarly"]==0 && row["RingFrontGate"]==nil && row["RingNoStart"]==nil &&
                  !row.keys.contains(where:{$0.hasPrefix("RingStart")}) &&
                  RingReport.duoContinuation(version:row["ProbeVersion"] ?? 0,seconds:20,round:n+1,
                                             previous:row["StreamStable"] ?? -1)
              }) else {return nil}
        return n+1
    }

    static func committed(_ p:[[String:Int]]) -> Bool {
        guard p.count==2,let source=RingReport.predecessor(p),[0,PXIeRingAfterFront].contains(source),
              let limit=p[0]["RingLimit"],let divisor=p[0]["StreamDivisor"],
              let duration=RingReport.duration(limit:limit,divider:divisor),
              let version=p[0]["ProbeVersion"],RingReport.duoSelector(duration,version:version) != nil,
              let n=p[0]["StreamCompleted"],(1...limit).contains(n),
              let round=p[0]["RingClosed"],(1...Int(PXIeDuoRepeatLimit)).contains(round),
              p.allSatisfy({f in
                f["ProbeVersion"]==version && f["RingDuo"]==1 && f["RingTickets"]==n+1 && f["StreamCompleted"]==n &&
                f["RingHighWater"]==1 && f["RingLimit"]==limit &&
                f["RingAck"]==n-1 && f["StreamDivisor"]==divisor && RingReport.closedRound(f,source:source)==round &&
                [2,3].contains(f["Recheck"] ?? -1)
              }) else {return false}
        let fields=p.map {$0.filter{$0.key.hasPrefix("RingStart")}}
        if fields.contains(where:{!$0.isEmpty}) {
            guard RingReport.duoSelector(duration,version:version,sharedStart:true) != nil else {return false}
            for i in 0...1 {
                let f=fields[i]
                let tag=p[i]["RingFrontGate"]
                if let tag {
                    guard version>=213,source==PXIeRingAfterFront,
                          let value=UInt32(exactly:tag),PXIeDuoGateChoice(UInt64(value)) != 0,
                          (PXIeDuoSource(value) != 0)==(i==0),let other=p[1-i]["RingFrontGate"],
                          let peer=UInt32(exactly:other),
                          PXIeDuoGateChoice(UInt64(value))==PXIeDuoGateChoice(UInt64(peer))
                    else {return false}
                }
                guard f.count==6,f["RingStart"]==(tag ?? (i==0 ? PXIeLaunchSource:PXIeLaunchListener)),
                      f["RingStartPins"]==127,f["RingStartPulse"]==(tag==nil ? 1-i:0),
                      f["RingStartReady"]==1,f["RingStartClosed"]==1,
                      let polls=f["RingStartPolls"],(3...Int(PXIeLaunchMaxPolls)).contains(polls) else {return false}
            }
        }
        if fields.allSatisfy({$0.isEmpty}) && p.contains(where:{$0["RingFrontGate"] != nil}) {return false}
        return mayArm(p.map { row -> [String:Int] in
            var before=row.filter{!$0.key.hasPrefix("Ring") && !$0.key.hasPrefix("Stream")}
            before["Recheck"]=2
            return before
        },conditioned:source==PXIeRingAfterFront)
    }

    static func bytes<T:Encodable>(_ value:T) throws -> Data {
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    static func build(_ a:RingFile,_ b:RingFile) throws -> Index {
        let x=a.report,y=b.report
        let r=[x,y]
        guard x.identityOK,y.identityOK,x.card=="A",y.card=="B",x.registryID != y.registryID,
              x.frames==y.frames,x.round==y.round,x.seconds==y.seconds,x.probeVersion==y.probeVersion,x.origin==y.origin,
              let first=x.pairedArm,let second=y.pairedArm,
              a.turns.count==x.frames,b.turns.count==y.frames else { throw invalid }
        let fronts=r.compactMap(\.front)
        guard x.finiteSource==y.finiteSource,fronts.isEmpty ||
              (fronts.count==2 && fronts[0].binding != fronts[1].binding) else {throw invalid}
        let launches=r.compactMap(\.sharedStart)
        let launch=launches.isEmpty ? nil:try DuoStart.check(launches,ids:launches.map{$0.words[1]},seconds:x.seconds)
        let time=try DuoTiming(arms:[first,second],turns:[a.turns,b.turns],
                  first:r.map {StreamBlocks.Point($0.summary,6).afterUS},
                  last:r.map {StreamBlocks.Point($0.summary,13).beforeUS},seconds:x.seconds,shared:launch)
        let hashes=try r.map { try SHA256.hash(data:bytes($0)).map{String(format:"%02x",$0)}.joined() }
        return Index(format:launch==nil ? marker:launch?.comparatorKey==nil ? startMarker:gateMarker,origin:x.origin,probeVersion:x.probeVersion,
                     divisor:x.divisor,groupsPerCard:x.groups,registryIDs:r.map(\.registryID),
                     frameSHA256:r.map(\.sha256),reportSHA256:hashes,timing:time,stoppedEarly:x.stoppedEarly,
                     referenceSource:"PXI_Clk10",calibrated:false,timebaseVerified:false,physicalChannelsVerified:false,
                     fronts:fronts.isEmpty ? nil:fronts,requestedSeconds:x.seconds==seconds ? nil:x.seconds,
                     continuation:x.round==1 ? nil:Continuation(round:x.round,previousStops:r.map(\.previousStop)))
    }

    struct Predecessor:Codable,Equatable {
        let round:Int
        let manifestSHA256:String
        let bindings:[UInt64]
        let stops:[Int]
    }
    /// The receipt links separate records without storing a path, retaining
    /// the same service identities and both independently observed cursors.
    func predecessor(for pass:Int,ids:[String],bindings:[UInt64],boards:[[String:Int]]) throws -> Predecessor {
        guard Self.nextIndependent(boards)==pass,index.round==pass-1,index.registryIDs==ids,
              index.origin=="directDMA",index.duration==20,!index.stoppedEarly,
              !index.timing.triggerShared,index.format==Self.marker,bindings.count==2,
              Set(bindings).count==2,!bindings.contains(0),
              index.fronts?.map(\.binding)==bindings,
              a.report.checkRegistry(boards[0]),b.report.checkRegistry(boards[1]) else {throw Self.invalid}
        let digest=try SHA256.hash(data:Self.bytes(index)).map{String(format:"%02x",$0)}.joined()
        return Predecessor(round:index.round,manifestSHA256:digest,bindings:bindings,
                           stops:[a,b].map{Int($0.report.summary[2]&0xffffffff)})
    }

    static func fromMemory(_ memory:StreamMemory, publishing expected:Index?=nil) throws -> Self {
        guard let a=memory.wave("A"),let b=memory.wave("B"),
              memory.note(DuoNoStart.filename)==nil,
              memory.note("A-no-start.json")==nil,memory.note("B-no-start.json")==nil
        else {throw invalid}
        let index=try build(a,b)
        let canonical=try bytes(index)
        if let expected {
            guard expected==index else {throw invalid}
            try memory.put(canonical,filename)
        }
        guard try memory.data(filename)==canonical else {throw invalid}
        return Self(url:memory.folder.appendingPathComponent(filename),index:index,a:a,b:b)
    }

    private static func members(_ folder:URL,copies:[String:RingFile]?=nil) throws -> [RingFile] {
        var info=stat()
        for name in ["A-no-start.json","B-no-start.json",DuoNoStart.filename] {
            guard lstat(folder.appendingPathComponent(name).path,&info) != 0,errno==ENOENT else {throw invalid}
        }
        return try ["A","B"].map { card in
            let url=folder.appendingPathComponent(card+".pxstream")
            let v=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard v.isRegularFile==true,v.isSymbolicLink != true,let n=v.fileSize,n>0,n<=RingWriter.maximumFileBytes
            else {throw invalid}
            if let copies {
                guard copies.count==2,let file=copies[card],file.url==url,file.image==nil,
                      file.report.pairedArm != nil else {throw invalid}
                return file
            }
            return try RingFile.open(url,pairedMember:true)
        }
    }

    static func open(_ url:URL) throws -> Self {
        try inspect(url,copies:nil)
    }

    // Only the in-process saver may supply freshly verified staged files.
    // Every external open re-reads the complete members.
    fileprivate static func inspect(_ url:URL,copies:[String:RingFile]?) throws -> Self {
        guard url.isFileURL,url.lastPathComponent==filename,
              try url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true else {throw invalid}
        let raw=try boundedFile(url,maxMiB:1)
        guard raw.count<=4096 else {throw invalid}
        let files=try members(url.deletingLastPathComponent(),copies:copies)
        let index=try build(files[0],files[1])
        guard try bytes(index)==raw else {throw invalid}
        return Self(url:url,index:index,a:files[0],b:files[1])
    }

    static func publish(_ folder:URL,expected:Index) throws -> Self {
        let files=try members(folder)
        let index=try build(files[0],files[1])
        let target=folder.appendingPathComponent(filename)
        guard index==expected,folder.isFileURL else {throw invalid}
        let raw=try bytes(index)
        let pending=folder.appendingPathComponent(".pending-duo-"+UUID().uuidString)
        let fd=Darwin.open(pending.path,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw invalid}
        let stream=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? stream.close();try? FileManager.default.removeItem(at:pending)}
        try stream.write(contentsOf:raw)
        try stream.synchronize()
        try stream.close()
        guard Darwin.link(pending.path,target.path)==0 else {throw invalid}
        return Self(url:target,index:index,a:files[0],b:files[1])
    }
}

/// Two clean expiries are one outcome. A single no-start receipt never
/// authorizes a second call or establishes a shared trigger.
struct DuoNoStart: Codable, Equatable {
    let cards:[RingReport]
    static let filename="AB-no-start.json"
    let comparatorKey:Int
    let waveformBytes:Int
    let phaseVerified:Bool

    static func checked(_ r:[RingReport],key:Int) throws -> Self {
        guard r.count==2,r[0].card=="A",r[1].card=="B",r[0].origin==r[1].origin,
              r[0].seconds==r[1].seconds,r[0].probeVersion==r[1].probeVersion,r[0].front?.binding != r[1].front?.binding,
              r.allSatisfy({$0.validNoStart && $0.sharedStart?.edgeKey==key}),
              RingStart.gatePair(r.compactMap(\.sharedStart),
                 ids:r.compactMap{UInt64($0.registryID.dropFirst(2),radix:16)},expired:true,seconds:r[0].seconds)
        else {throw DuoRecording.invalid}
        return Self(cards:r,comparatorKey:key,waveformBytes:0,phaseVerified:false)
    }

    static func fromMemory(_ memory:StreamMemory,key:Int?=nil,published:Bool=true) throws -> Self {
        guard memory.note(DuoRecording.filename)==nil else {throw DuoRecording.invalid}
        let pair=try ["A","B"].map {try memory.outcome($0,noStart:true).report}
        guard let choice=key ?? pair[0].sharedStart?.edgeKey else {throw DuoRecording.invalid}
        let result=try checked(pair,key:choice)
        if published {
            guard try memory.data(filename)==DuoRecording.bytes(result) else {throw DuoRecording.invalid}
        }
        return result
    }

    static func published(_ folder:URL,key:Int?=nil) throws -> Self {
        let checked=try open(folder,key:key)
        let data=try DuoRecording.bytes(checked)
        let url=folder.appendingPathComponent(filename)
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
        guard fd>=0 else {throw DuoRecording.invalid}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close()}
        var info=stat()
        guard fstat(fd,&info)==0,info.st_mode&S_IFMT==S_IFREG,info.st_size==data.count,
              try file.read(upToCount:data.count+1)==data else {throw DuoRecording.invalid}
        return checked
    }

    static func open(_ folder:URL,key:Int?=nil) throws -> Self {
        var info=stat()
        guard folder.isFileURL,lstat(folder.appendingPathComponent(DuoRecording.filename).path,&info) != 0,errno==ENOENT
        else {throw DuoRecording.invalid}
        let pair=try ["A","B"].map{try RingReport.reopen(folder,card:$0,noStart:true)}
        guard let selected=key ?? pair[0].sharedStart?.edgeKey else {throw DuoRecording.invalid}
        return try checked(pair,key:selected)
    }
}

enum DuoOutcome {
    case waveform(DuoRecording)
    case quiet(DuoNoStart)
}
