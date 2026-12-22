import CryptoKit
import Darwin
import Foundation

/// Host cursor observations from a verified PXI_Trig0 pulse. Times on
/// both lanes use A's arm call as zero. They cannot measure ADC skew.
struct DeskStartTrace:Equatable,Sendable {
    struct Lane:Equatable,Sendable {
        let card:String
        let quietUS,advancedUS,progressBytes:[Int]
        let stoppedBytes:Int?
    }
    let lanes:[Lane]
    let pulseUS,waitUS,endUS:Int

    init?(_ pair:LaunchPair,target:SD200Target) {
        guard pair.matchesLaunch(target) else {return nil}
        self.init(verified:pair.cards.map(\.words),wait:pair.waitAfterBArmUS,
                  stopped:pair.cards.map(\.stoppedBytes))
    }

    init?(start:DuoStart,receipts:[RingStart],ids:[UInt64],seconds:Int) {
        guard start.pulses==1,start.comparatorKey==nil,
              (try? DuoStart.check(receipts,ids:ids,seconds:seconds))==start else {return nil}
        self.init(verified:receipts.map(\.words),wait:start.waitAfterBArmUS,stopped:[])
    }

    private init?(verified words:[[UInt64]],wait:Int,stopped:[Int]) {
        let origin=words[0][12]
        guard words[0][15]>=origin,let offset=Int(exactly:words[0][15]-origin) else {return nil}
        var rows=[Lane]()
        for (i,w) in words.enumerated() {
            guard w[12]>=origin,let arm=Int(exactly:w[12]-origin),arm<Int(PXIeDuoMaxArmGapUS) else {return nil}
            let time=(18...23).map{arm+Int(w[$0]&0xffff_ffff)}
            guard time[2]<=offset,offset<=time[3] else {return nil}
            rows.append(Lane(card:i==0 ? "A":"B",quietUS:Array(time.prefix(3)),advancedUS:Array(time.suffix(3)),
                             progressBytes:(21...23).map{Int(w[$0]>>32)},
                             stoppedBytes:stopped.isEmpty ? nil:stopped[i]))
        }
        lanes=rows
        pulseUS=offset
        waitUS=wait
        endUS=max(rows[0].advancedUS[2],rows[1].advancedUS[2])
    }
}

/// This is a hint about an existing, committed pair. It cannot start,
/// resume, or acknowledge a recording. Never recover a link from disk.
struct DeskDuoMatch:Equatable,Sendable {
    let status:InstrumentStatus
    let services:[UInt64]
    let version:Int
    let duration:Int
    let round:Int
    let frames:Int
    let divider:Int
    let conditioned:Bool

    init?(_ status:InstrumentStatus) {
        let cards=status.cards,ids=cards.compactMap(\.serviceID)
        let rows=cards.map(\.probe)
        guard status.probeOK,status.adcAlignmentOK,status.capabilitiesOK,status.errors.isEmpty,
              (status.otherTunnelFunctions ?? 0)==0,cards.map(\.port)==[2,3],
              cards.allSatisfy({ $0.channels==2 && $0.probe["PCICommand"]==0 && $0.probe["IDStatus"]==1 }),
              ids.count==2,ids[0] != ids[1],!ids.contains(0),cards[0].identity != cards[1].identity,
              let v=rows[0]["ProbeVersion"],(108...SD200Target.versionNumber).contains(v),
              let count=rows[0]["StreamCompleted"],let limit=rows[0]["RingLimit"],
              let pass=rows[0]["RingClosed"],(1...Int(PXIeDuoRepeatLimit)).contains(pass),
              let divisor=rows[0]["StreamDivisor"],let seconds=RingReport.duration(limit:limit,divider:divisor),
              RingReport.duoSelector(seconds,version:v) != nil,count>0,count<=limit,
              let source=rows[0]["RingSource"],source==0 || source==PXIeRingAfterFront else {return nil}
        // This constructor also supports read-only tests of archived pairs.
        // The device page additionally requires a live, committed target.
        for row in rows {
            guard row["ProbeVersion"]==v,row["RingSource"]==source,
                  row["RingDuo"]==1,row["RingClosed"]==pass,row["RingLimit"]==limit,
                  pass==1 || RingReport.closedRound(row,source:source)==pass,
                  row["StreamDivisor"]==divisor,row["StreamCompleted"]==count,
                  row["RingAck"]==count-1,row["RingTickets"]==count+1,row["RingHighWater"]==1,
                  row["StreamReady"]==1,row["StreamRestored"]==1,row["StreamRetained"]==0,
                  row["StreamFailure"]==0 else {return nil}
        }
        self.status=status
        services=ids
        version=v
        duration=seconds
        round=pass
        frames=count
        divider=divisor
        conditioned=source==PXIeRingAfterFront
    }

    func accepts(_ index:DuoRecording.Index,_ reports:[RingReport]) -> Bool {
        guard reports.count==2,index.origin=="directDMA",index.probeVersion==version,
              index.duration==duration,index.divisor==divider,index.round==round,
              reports.allSatisfy({$0.round==round}),
              index.continuation==(round==1 ? nil:.init(round:round,previousStops:reports.map(\.previousStop))),
              index.timing.windowsPerCard==frames,index.timing.arms.count==2,
              index.referenceSource=="PXI_Clk10",!index.timebaseVerified,!index.calibrated,
              !index.physicalChannelsVerified,!index.timing.phaseVerified,
              index.registryIDs==status.cards.map(\.identity),index.frameSHA256==reports.map(\.sha256),
              conditioned == (index.fronts != nil),
              index.fronts == (conditioned ? reports.compactMap(\.front):nil) else {return false}
        let shared=index.timing.triggerShared
        let marker=shared ? (index.timing.start?.comparatorKey==nil ? DuoRecording.startMarker:DuoRecording.gateMarker):DuoRecording.marker
        guard index.format==marker,shared==(index.timing.start != nil) else {return false}
        if let start=index.timing.start {
            let pair=reports.compactMap(\.sharedStart)
            guard pair.count==2,pair.map(\.arm)==index.timing.arms,
                  (try? DuoStart.check(pair,ids:status.cards.map(\.registryID),seconds:duration))==start else {return false}
        }
        var digests=[String]()
        for (i,r) in reports.enumerated() {
            guard r.card==(i==0 ? "A":"B"),r.registryID==index.registryIDs[i],r.probeVersion==version,
                  r.origin=="directDMA",r.frames==frames,r.seconds==duration,r.divisor==divider,
                  r.pairedArm==index.timing.arms[i],(r.sharedStart != nil)==shared,
                  r.stoppedEarly==index.stoppedEarly,r.groups==index.groupsPerCard,
                  (r.front != nil)==conditioned,r.checkRegistry(status.cards[i].probe),
                  let bytes=try? DuoRecording.bytes(r) else {return false}
            digests.append(SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined())
        }
        return digests==index.reportSHA256
    }
}

struct DeskDuoSession:Equatable,Sendable {
    let match:DeskDuoMatch
    let url:URL
    let index:DuoRecording.Index
    let pages:Int
    let pulse:DeskStartTrace?
    private let files:[String:FullRecordInput.Identity]
    let previousReceipt:DuoRecording.Predecessor?
    let previousStatus:InstrumentStatus?
    // Kept only in memory. On opening an older run, check its connection
    // against the latest live pair, never against a packet read from disk.
    fileprivate var live:DeskDuoMatch?=nil
    var liveMatch:DeskDuoMatch {live ?? match}
    var manifestSHA256:String? {
        guard let data=try? DuoRecording.bytes(index) else {return nil}
        return SHA256.hash(data:data).map{String(format:"%02x",$0)}.joined()
    }
    var shortName:String {String(url.deletingLastPathComponent().lastPathComponent.prefix(8))}
    var modified:Date {Date(timeIntervalSince1970:Double(files[DuoRecording.filename]?.seconds ?? 0))}

    /// Coarse positions in the logical sample sequence, not transfer
    /// ordinals. Circular recordings can need two transfers for a window.
    func nominalRange(_ page:Int) -> Range<Double>? {
        guard (1...pages).contains(page) else {return nil}
        let perPage=RingFile.pageFrames*(PXIeStreamBlockBytes/8)
        let start=(page-1)*perPage,end=min(start+perPage,index.groupsPerCard)
        let seconds=Double(RingReport.periodNS(match.duration))/1e9
        guard start<end,seconds>0 else {return nil}
        return (Double(start)*seconds)..<(Double(end)*seconds)
    }
    func nominalSpan(_ page:Int) -> String? {
        guard let range=nominalRange(page) else {return nil}
        return String(format:"%.3f – %.3f s",range.lowerBound,range.upperBound)
    }

    /// Never follow paths from the manifest. The directory, manifest and
    /// both streams are private. Sidecars can be readable but never writable
    /// by another user. Only the stream headers are read during discovery.
    static func find(_ folder:URL,in root:URL,for match:DeskDuoMatch) -> Self? {
        read(folder,in:root,for:match,portableRound:nil)
    }

    fileprivate static func read(_ folder:URL,in root:URL,for requested:DeskDuoMatch?,portableRound:Int?) -> Self? {
        let portable=portableRound != nil
        let token=folder.lastPathComponent
        let child=root.appendingPathComponent(token,isDirectory:true)
        guard root.isFileURL,folder.isFileURL,
              portable ? token=="Run-"+String(portableRound ?? 0):UUID(uuidString:token)?.uuidString==token,
              !folder.pathComponents.contains(".."),folder.standardizedFileURL.path==child.standardizedFileURL.path,
              root.resolvingSymlinksInPath().path==root.path else {return nil}
        let parent=open(root.path,O_RDONLY|O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW)
        guard parent>=0 else {return nil}
        defer {close(parent)}
        let dir=openat(parent,token,O_RDONLY|O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW)
        guard dir>=0 else {return nil}
        defer {close(dir)}
        var info=stat()
        guard fstat(dir,&info)==0,info.st_uid==geteuid(),info.st_mode&(portable ? 0o022:0o077)==0 else {return nil}
        let directory=FullRecordInput.Identity(info)
        var files=[String:FullRecordInput.Identity]()
        func absent(_ name:String) -> Bool {
            var s=stat()
            return fstatat(dir,name,&s,AT_SYMLINK_NOFOLLOW) != 0 && errno==ENOENT
        }
        func member<T>(_ name:String,max:Int,confined:Bool=false,
                       _ check:(FileHandle,Int) throws -> T?) -> T? {
            let fd=openat(dir,name,O_RDONLY|O_NONBLOCK|O_CLOEXEC|O_NOFOLLOW)
            guard fd>=0 else {return nil}
            let f=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            defer {try? f.close()}
            var s=stat()
            guard fstat(fd,&s)==0,s.st_mode&S_IFMT==S_IFREG,s.st_uid==geteuid(),s.st_nlink==1,
                  s.st_mode&(confined && !portable ? 0o077:0o022)==0,s.st_size>0,s.st_size<=max else {return nil}
            files[name]=FullRecordInput.Identity(s)
            return try? check(f,Int(s.st_size))
        }
        func small<T:Decodable>(_ name:String,max:Int=512,confined:Bool=false,as:T.Type=T.self)->T? {
            member(name,max:max,confined:confined) { f,size in
                guard let data=try f.read(upToCount:size+1),data.count==size else {return nil}
                return try JSONDecoder().decode(T.self,from:data)
            }
        }
        guard !absent(DuoRecording.filename),
              let closed:InstrumentStatus=small("closed.json",max:524288),let match=DeskDuoMatch(closed),
              portable ? match.round==portableRound:(requested==nil || requested==match),
              let index:DuoRecording.Index=member(DuoRecording.filename,max:4096,confined:true,{f,size in
                  guard let raw=try f.read(upToCount:size+1),raw.count==size else {return nil}
                  let value=try JSONDecoder().decode(DuoRecording.Index.self,from:raw)
                  return try DuoRecording.bytes(value)==raw ? value:nil
              }),
              index.origin=="directDMA",index.probeVersion==match.version,
              index.registryIDs==match.status.cards.map(\.identity),
              let bindings:[UInt64]=small("bindings.json"),bindings==match.services,
              ["failed.json","INCOMPLETE.txt",DuoNoStart.filename].allSatisfy(absent)
        else {return nil}
        let api=UInt64(0x51600000+match.version-5)
        var reports=[RingReport]()
        for (i,card) in ["A","B"].enumerated() {
            guard !Task.isCancelled,
                  [".incomplete","-INCOMPLETE.txt","-failed.json","-no-start.json"].allSatisfy({absent(card+$0)}),
                  let commit:[UInt64]=small(card+"-commit.json"),
                  let report:RingReport=member(card+".pxstream",max:RingWriter.maximumFileBytes,confined:true,
                                              RingFile.pairedHeader),
                  commit==[api,closed.cards[i].registryID,UInt64(match.round),UInt64(report.frames),report.summary[2]&0xffffffff]
            else {return nil}
            if match.conditioned {
                guard let front:StreamFrontPlan=small(card+"-front.json",max:262144),
                      front.binding==bindings[i],front.table.registryID==index.registryIDs[i] else {return nil}
            } else if !absent(card+"-front.json") {return nil}
            reports.append(report)
        }
        let receipt:DuoRecording.Predecessor?
        let before:InstrumentStatus?
        if match.round>1 {
            guard let predecessor:DuoRecording.Predecessor=small("predecessor.json"),
                  predecessor.round==match.round-1,predecessor.bindings==bindings,
                  predecessor.stops==reports.map(\.previousStop),predecessor.manifestSHA256.utf8.count==64,
                  predecessor.manifestSHA256.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)})
            else {return nil}
            receipt=predecessor
            before=small("before.json",max:524288)
        } else {
            guard absent("predecessor.json") else {return nil}
            receipt=nil
            before=nil
        }
        guard match.accepts(index,reports),
              fstatat(parent,token,&info,AT_SYMLINK_NOFOLLOW)==0,FullRecordInput.Identity(info)==directory else {return nil}
        for (name,id) in files {
            guard fstatat(dir,name,&info,AT_SYMLINK_NOFOLLOW)==0,FullRecordInput.Identity(info)==id else {return nil}
        }
        let count=(reports[0].logicalWindows+RingFile.pageFrames-1)/RingFile.pageFrames
        let pulse=index.timing.start.flatMap {
            DeskStartTrace(start:$0,receipts:reports.compactMap(\.sharedStart),
                           ids:match.status.cards.map(\.registryID),seconds:match.duration)
        }
        guard index.timing.start?.pulses != 1 || pulse != nil else {return nil}
        return Self(match:match,url:child.appendingPathComponent(DuoRecording.filename),
                    index:index,pages:count,pulse:pulse,files:files,previousReceipt:receipt,previousStatus:before)
    }

    static func candidates(in root:URL,for match:DeskDuoMatch) -> [Self] {
        var result=[Self]()
        for folder in DeskStreamSession.recent(in:root) {
            if Task.isCancelled {return []}
            if let item=autoreleasepool(invoking:{find(folder,in:root,for:match)}) {
                result.append(item)
                if result.count>1 {break}
            }
        }
        return result
    }

    /// Reopen the complete pair on an explicit request. Discovery only
    /// reads the headers and never consumes a recording or a reservation.
    static func previous(_ pass:Int,status:InstrumentStatus,in root:URL) throws -> DuoRecording {
        guard let match=DeskDuoMatch(status),match.round+1==pass,
              DuoRecording.nextIndependent(status.cards.map(\.probe))==pass else {throw SD200Plan.changed}
        let hits=candidates(in:root,for:match)
        guard hits.count==1,let record=hits.first else {throw SD200Plan.changed}
        let item=try SD200Recording.open(record.url)
        guard record.accepts(item),case .duo(let pair,_,_,_,_)=item,
              Self.candidates(in:root,for:match)==hits else {throw SD200Plan.changed}
        return pair
    }

    func accepts(_ recording:SD200Recording) -> Bool {
        guard case .duo(let pair,_,_,_,let saved)=recording,pair.url==url,pair.index==index,
              pair.a.pages==pages,pair.b.pages==pages,
              match.accepts(index,[pair.a.report,pair.b.report]) else {return false}
        guard match.conditioned else {return saved==nil}
        guard let saved,StreamLevels.Evidence.matches(saved,pair:pair) else {return false}
        return saved.map{$0.plan.binding}==match.services
    }
}

/// Links closed intervals only. The recording currently on screen owns the
/// samples. Each switch opens the selected pair and rechecks the headers.
struct DeskDuoHistory:Equatable,Sendable {
    static let filename="AB-series.json"
    private struct Manifest:Codable {
        let format:String
        let manifestSHA256:[String]
    }
    let entries:[DeskDuoSession]
    private let root:URL
    private let portable:FullRecordInput.Identity?

    static var mismatch:ScopeError {
        ScopeError(L("The recordings no longer match this series. Open one dual-card recording to view it separately."))
    }

    private static func adjacent(_ older:DeskDuoSession,_ newer:DeskDuoSession) -> Bool {
        let a=older.index,b=newer.index
        guard older.match.round+1==newer.match.round,older.match.status==newer.previousStatus,
              let link=newer.previousReceipt,link.round==older.match.round,
              link.bindings==older.match.services,link.bindings==newer.match.services,
              link.stops==older.match.status.cards.compactMap({$0.probe["StreamStable"]}),
              link.stops==b.continuation?.previousStops,link.manifestSHA256==older.manifestSHA256,
              a.registryIDs==b.registryIDs,a.probeVersion==b.probeVersion,a.origin=="directDMA",b.origin==a.origin,
              a.duration==20,b.duration==20,a.divisor==6250,b.divisor==6250,
              !a.timing.triggerShared,!b.timing.triggerShared,!a.stoppedEarly,
              a.timing.windowsPerCard==PXIeRingFourCount,
              let first=a.fronts,let second=b.fronts,first.count==2,second.count==2,
              first.map(\.tableSHA256)==second.map(\.tableSHA256),
              first.map(\.binding)==link.bindings,second.map(\.binding)==link.bindings,
              (first+second).allSatisfy({$0.fields["RingFrontKey"]==1000 && $0.gateTag==nil}),
              let end=a.timing.arms.map(\.endUS).max(),let begin=b.timing.arms.map(\.beginUS).min(),
              begin>end,begin-end>a.timing.overlapUS else {return false}
        return true
    }

    static func recent(_ latest:DeskDuoSession,in root:URL)->Self {
        var found=[latest]
        var cursor=latest
        while !Task.isCancelled,let before=cursor.previousStatus,let match=DeskDuoMatch(before),
              match.round==cursor.match.round-1,found.count<Int(PXIeDuoRepeatLimit) {
            let candidates=DeskDuoSession.candidates(in:root,for:match)
            guard candidates.count==1,var previous=candidates.first,adjacent(previous,cursor) else {break}
            previous.live=latest.match
            found.insert(previous,at:0)
            cursor=previous
        }
        return Self(entries:found,root:root,portable:nil)
    }

    static func live(_ match:DeskDuoMatch,in root:URL) throws ->Self {
        let results=DeskDuoSession.candidates(in:root,for:match)
        guard results.count==1,let current=results.first else {throw mismatch}
        return recent(current,in:root)
    }

    /// Index the user's private folders once. An offline suggestion has
    /// no hardware authority. Duplicated rounds require an explicit file.
    static func local(in root:URL,folders:[URL])->[Self] {
        var sessions=[[UInt64]:[DeskDuoSession]]()
        for folder in folders {
            if Task.isCancelled {return []}
            if let item=autoreleasepool(invoking:{
                DeskDuoSession.read(folder,in:root,for:nil,portableRound:nil)
            }) {
                sessions[item.match.services,default:[]].append(item)
            }
        }
        var results=[Self]()
        for rows in sessions.values {
            guard Set(rows.map(\.match.round)).count==rows.count else {continue}
            let ordered=rows.sorted{$0.match.round<$1.match.round}
            var chain=[DeskDuoSession]()
            func finish() {
                guard let last=chain.last else {return}
                for i in chain.indices.dropLast() {chain[i].live=last.match}
                results.append(Self(entries:chain,root:root,portable:nil))
                chain=[]
            }
            for row in ordered {
                if let previous=chain.last,!adjacent(previous,row) {finish()}
                chain.append(row)
            }
            finish()
        }
        return results
    }

    /// An explicit offline export uses fixed child names. Never interpret
    /// paths from JSON or pass an imported identity to the live controller.
    static func archive(_ url:URL) throws ->Self {
        guard url.isFileURL,url.lastPathComponent==filename,!url.pathComponents.contains(".."),
              url.standardizedFileURL.path==url.path,url.resolvingSymlinksInPath().path==url.path else {throw mismatch}
        let file=try FullRecordInput(url)
        func intact() -> Bool {
            var info=stat()
            return lstat(url.path,&info)==0 && info.st_uid==geteuid() && info.st_nlink==1 &&
                   info.st_mode&0o022==0 && FullRecordInput.Identity(info)==file.identity
        }
        guard file.count<=1024,intact() else {throw mismatch}
        let raw=try file.read(file.count)
        let index=try JSONDecoder().decode(Manifest.self,from:raw)
        let digests=index.manifestSHA256
        guard try DuoRecording.bytes(index)==raw,index.format=="SD200DS01",
              (2...Int(PXIeDuoRepeatLimit)).contains(digests.count),Set(digests).count==digests.count
        else {throw mismatch}
        let root=url.deletingLastPathComponent()
        var result=[DeskDuoSession]()
        for (i,hash) in digests.enumerated() {
            try Task.checkCancellation()
            let dir=root.appendingPathComponent("Run-"+String(i+1),isDirectory:true)
            guard let item=DeskDuoSession.read(dir,in:root,for:nil,portableRound:i+1),
                  item.manifestSHA256==hash,result.last.map({adjacent($0,item)}) ?? true
            else {throw mismatch}
            result.append(item)
        }
        guard intact() else {throw mismatch}
        return Self(entries:result,root:root,portable:file.identity)
    }

    func checkIdentities() throws {
        let checked:Self
        if portable != nil {
            checked=try Self.archive(root.appendingPathComponent(Self.filename))
        } else {
            guard let latest=entries.last else {throw Self.mismatch}
            checked=try Self.live(latest.match,in:root)
        }
        guard self==checked else {throw Self.mismatch}
    }

    func current(_ recording:SD200Recording?) ->Int? {
        guard case .duo(let pair,_,_,_,_)=recording,
              let row=entries.first(where:{$0.url==pair.url && $0.index==pair.index}) else {return nil}
        return row.match.round
    }

    func select(_ turn:Int,section:String) throws ->SD200Recording {
        guard ["A","B"].contains(section),
              let row=entries.first(where:{$0.match.round==turn}) else {throw Self.mismatch}
        try checkIdentities()
        let item=try SD200Recording.open(row.url).selecting(section)
        guard row.accepts(item) else {throw Self.mismatch}
        return item
    }
}
