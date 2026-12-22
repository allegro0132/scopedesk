import Darwin
import Foundation

/// The library owns complete, immutable sessions. The displayed page and
/// the driver lifetime are independent from ownership of the original data.
struct DeskRAMRecord:Identifiable {
    let memory:StreamMemory
    let closed:InstrumentStatus
    let captured=Date()
    let bytes:Int
    let cards:[String]
    let reports:[RingReport]
    var id:UUID {memory.id}
    var paired:Bool {memory.note(DuoRecording.filename) != nil || memory.note(DuoNoStart.filename) != nil}
    var saved:URL?
    // A standalone save of A can finish while B is being captured. It
    // never counts as a saved copy of the combined A+B recording.
    var savedA:URL?
    var saveTiming:StreamSaveTiming?
    var saveTimingA:StreamSaveTiming?
    var progress:StreamSaveProgress?
    // Derived arrays omit the raw headers and receipts. They must never
    // satisfy the archive or change which A recording continues on B.
    var arrayProgress:StreamSaveProgress?
    var arrayURL:URL?
    var arrayCards:String?
    var arrayError:String?
    var saving:Bool {progress != nil || arrayProgress != nil}
    var failure:String?

    init(_ memory:StreamMemory,status:InstrumentStatus) throws {
        guard memory.ready else {throw StreamMemory.invalid}
        self.memory=memory
        closed=status
        bytes=memory.byteCount
        cards=["A","B"].filter {memory.wave($0) != nil || memory.note($0+"-no-start.json") != nil}
        reports=try cards.map {try memory.outcome($0,noStart:memory.wave($0)==nil).report}
        guard !reports.isEmpty else {throw StreamMemory.invalid}
    }

    /// Count only additional allocations. RAM already held by this process
    /// has reduced the free-space reading. A separate host imports it once.
    /// A previous file needs loading here as well. Use the closed receipt
    /// and upper bounds for its small sidecars without doing I/O in a view.
    static func importEstimate(status:InstrumentStatus,previous:URL?,entries:[Self]) -> Int {
        guard status.cards.count==2 else {return 0}
        let copies=SD200StreamCost.copies
        if status.cards[0].probe["RingDuo"]==1 {
            guard copies>1,DuoRecording.nextIndependent(status.cards.map(\.probe)) != nil,
                  let entry=entries.first(where:{$0.paired && $0.closed==status}) else {return 0}
            return (copies-1)*entry.memory.importBudget
        }
        guard let previous,let (first,_,seconds)=DeskStreamSession.pendingA(status) else {return 0}
        if !previous.isFileURL {
            guard copies>1,let entry=entries.first(where:{$0.memory.folder==previous && $0.closed==status})
            else {return 0}
            return (copies-1)*entry.memory.importBudget
        }
        let note=DeskStreamSession.noteLimit
        if first.probe["RingNoStart"]==1 {return copies*7*note}
        guard let frames=first.probe["StreamCompleted"],let limit=first.probe["RingLimit"],
              frames>0,frames<=limit else {return 0}
        let layout=RingLayout(limit:limit)
        guard layout.limit(seconds)==limit else {return 0}
        return copies*(RingWriter.requiredMemory(frames:frames,layout:layout)+6*note)
    }

    /// Once a stream is chosen its target is RAM. Only explicit save/export
    /// commands create a waveform file. Original file sessions are read-only.
    static func prepare(for plan:SD200Plan,status:InstrumentStatus,previous:URL?,
                        entries:[Self],library:URL?) throws -> (StreamMemory?,StreamMemory?) {
        guard plan.action.seconds>0 else {return (nil,nil)}
        if DeskStreamSession.needsA(plan.action) {
            guard let previous else {throw StreamMemory.invalid}
            let first:StreamMemory
            if previous.isFileURL {
                guard let library,let session=DeskStreamSession.find(previous,in:library,for:status)
                else {throw StreamMemory.invalid}
                first=try session.importA()
            } else {
                guard let entry=entries.first(where:{$0.memory.folder==previous && $0.closed==status})
                else {throw StreamMemory.invalid}
                first=entry.memory
            }
            return (try first.continuingOnB(),nil)
        }
        if plan.action == .duo,plan.duoRound>1 {
            let matches=entries.filter {$0.paired && $0.closed==status}
            guard matches.count<=1 else {throw StreamMemory.invalid}
            return (StreamMemory(),matches.first?.memory)
        }
        return (StreamMemory(),nil)
    }

    mutating func inheritSave(from first:Self) throws {
        guard first.id==id,first.cards==["A"],cards==["A","B"],!first.paired,!paired,
              reports.first==first.reports.first else {throw StreamMemory.invalid}
        progress=first.progress
        arrayProgress=first.arrayProgress
        arrayURL=first.arrayURL
        arrayCards=first.arrayCards
        arrayError=first.arrayError
        savedA=first.saved
        saveTimingA=first.saveTiming
        failure=first.failure
    }

    mutating func didSave(_ url:URL,source:StreamMemory) {
        if memory===source {
            saved=url
            saveTiming=progress?.timing
        } else {
            savedA=url
            saveTimingA=progress?.timing
        }
        progress=nil
    }

    /// Independent A and B captures can be exported separately. A pair
    /// has one entry point, including when playback is focused on B.
    func arrayName(_ card:String) -> String? {
        guard cards.contains(card) else {return nil}
        let members=paired ? ["A","B"]:[card]
        for member in members {
            guard memory.wave(member)?.supportsArrayExport==true else {return nil}
        }
        guard let first=memory.wave(members[0])?.report else {return nil}
        let tag=first.origin=="fixture" ? "SD200-fixture-":"SD200-"
        return tag+members.joined()+"-"+String(first.sha256.prefix(12))+".pxadc"
    }

    var arrayKeys:[String] {
        (paired ? ["A"]:cards).filter {arrayName($0) != nil}
    }

    func recording(_ name:String) throws -> SD200Recording {
        guard cards.contains(name),let wave=memory.wave(name) else {throw StreamMemory.invalid}
        if paired {
            let item=try SD200Recording.pairedRecording(DuoRecording.fromMemory(memory))
            return try item.selecting(name)
        }
        return try SD200Recording.streamRecording(wave)
    }
}

/// A hint for continuing on B. File names and a small part of the receipt
/// can locate A. Only the existing capture path verifies its whole payload,
/// the front end and the live pair again before it can use this directory.
struct DeskStreamSession: Equatable, Sendable {
    let folder:URL
    let seconds, round:Int
    let quiet:Bool
    let closed:InstrumentStatus
    var shortName:String { String(folder.lastPathComponent.prefix(8)) }

    static var library:URL? {
        FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first?
            .appendingPathComponent("ScopeDesk/SD200",isDirectory:true)
            .resolvingSymlinksInPath().standardizedFileURL
    }

    static func needsA(_ action:SD200Action) -> Bool {
        if case .stream("B",_,_,_)=action {return true}
        return false
    }

    private struct Header: Decodable {
        let card,origin,registryID:String
        let seconds,probeVersion:Int
    }

    // The lookup is unprivileged. Reject links, devices, hard links and
    // non-user files. Never follow a folder name read from a receipt.
    private static func read<T:Decodable>(_ name:String,at fd:Int32,max:Int=131072) -> T? {
        let f=openat(fd,name,O_RDONLY|O_NONBLOCK|O_CLOEXEC|O_NOFOLLOW)
        guard f>=0 else {return nil}
        let file=FileHandle(fileDescriptor:f,closeOnDealloc:true)
        defer {try? file.close()}
        var st=stat()
        guard fstat(f,&st)==0,st.st_mode&S_IFMT==S_IFREG,st.st_uid==geteuid(),
              st.st_nlink==1,st.st_size>0,st.st_size<=max,
              let data=try? file.read(upToCount:Int(st.st_size)+1),data.count==st.st_size
        else {return nil}
        return try? JSONDecoder().decode(T.self,from:data)
    }

    fileprivate static let noteLimit=1_048_576
    fileprivate static func pendingA(_ status:InstrumentStatus) -> (InstrumentStatus.Card,Int,Int)? {
        guard status.cards.count==2,status.cards.map(\.port)==[2,3],
              let first=status.cards.first,let n=first.probe["RingClosed"],n>0,
              let limit=first.probe["RingLimit"],let div=first.probe["StreamDivisor"],
              let duration=RingReport.duration(limit:limit,divider:div),
              first.probe["RingDuo"]==nil,first.probe["RingRound"]==n,
              (status.cards.last?.probe["RingClosed"] ?? 0)==n-1 else {return nil}
        return (first,n,duration)
    }

    static func find(_ url:URL, in root:URL, for status:InstrumentStatus) -> Self? {
        let uuid=url.lastPathComponent
        // Foundation can enumerate /var as /private/var. Compare standard
        // forms but only open the direct child we construct from the root.
        let child=root.appendingPathComponent(uuid,isDirectory:true)
        guard url.isFileURL,root.isFileURL,UUID(uuidString:uuid)?.uuidString==uuid.uppercased(),
              !url.pathComponents.contains(".."),url.standardizedFileURL.path==child.standardizedFileURL.path,
              root.resolvingSymlinksInPath().path==root.path,
              let (first,n,duration)=pendingA(status) else {return nil}
        let fd=open(child.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard fd>=0 else {return nil}
        defer {close(fd)}
        var info=stat()
        guard fstat(fd,&info)==0,info.st_uid==geteuid() else {return nil}
        func absent(_ name:String) -> Bool {
            fstatat(fd,name,&info,AT_SYMLINK_NOFOLLOW) != 0 && errno==ENOENT
        }
        let quiet=first.probe["RingNoStart"]==1
        let payload=quiet ? "A-no-start.json":"A.pxstream"
        guard absent("A-INCOMPLETE.txt"),absent("A.incomplete"),absent("A-failed.json"),
              absent(quiet ? "A.pxstream":"A-no-start.json"),
              ["B.incomplete","B.pxstream","B-INCOMPLETE.txt","B-failed.json","B-before.json","B-after.json",
               "B-closed.json","B-report.json","B-no-start.json","B-front.json","AB.pxduo"].allSatisfy(absent),
              fstatat(fd,payload,&info,AT_SYMLINK_NOFOLLOW)==0,info.st_mode&S_IFMT==S_IFREG,
              info.st_uid==geteuid(),info.st_size>0,info.st_nlink==1,
              let ids:[UInt64]=read("bindings.json",at:fd,max:128),ids.count==2,
              ids==status.cards.compactMap(\.serviceID),ids[0] != ids[1],!ids.contains(0),
              let header:Header=read("A-report.json",at:fd),
              header.card=="A",header.origin=="directDMA",header.registryID==first.identity,
              header.probeVersion==first.probe["ProbeVersion"],header.seconds==duration,
              let saved:InstrumentStatus=read("A-closed.json",at:fd,max:524288),saved==status
        else {return nil}
        return Self(folder:child.standardizedFileURL,seconds:duration,round:n,quiet:quiet,closed:status)
    }

    /// Import A for a RAM-only B continuation, without writing anything to
    /// the original directory. Driver status, bindings and front end are
    /// checked again by the signed host immediately before B can start.
    func importA() throws -> StreamMemory {
        guard let id=UUID(uuidString:folder.lastPathComponent) else {throw StreamMemory.invalid}
        let memory=StreamMemory(id:id)
        let fd=open(folder.path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC)
        guard fd>=0 else {throw StreamMemory.invalid}
        defer {close(fd)}
        func load(_ name:String,optional:Bool=false) throws {
            let f=openat(fd,name,O_RDONLY|O_NONBLOCK|O_CLOEXEC|O_NOFOLLOW)
            if f<0,optional,errno==ENOENT {return}
            guard f>=0 else {throw StreamMemory.invalid}
            let handle=FileHandle(fileDescriptor:f,closeOnDealloc:true)
            defer {try? handle.close()}
            var st=stat()
            guard fstat(f,&st)==0,st.st_mode&S_IFMT==S_IFREG,st.st_uid==geteuid(),
                  st.st_nlink==1,st.st_size>0 else {throw StreamMemory.invalid}
            if name=="A.pxstream" {
                try RingFile.readImage(card:"A",into:memory,bytes:Int(st.st_size)) { size in
                    guard let data=try handle.read(upToCount:size),data.count==size else {throw StreamMemory.invalid}
                    return data
                }
            } else {
                guard st.st_size<=Self.noteLimit,let data=try handle.read(upToCount:Int(st.st_size)),
                      data.count==st.st_size else {throw StreamMemory.invalid}
                try memory.put(data,name)
            }
            guard try handle.read(upToCount:1)?.isEmpty != false else {throw StreamMemory.invalid}
        }
        for key in ["bindings","A-before","A-after","A-closed","A-report"] {try load(key+".json")}
        try load("A-front.json",optional:true)
        try load(quiet ? "A-no-start.json":"A.pxstream")
        let r=try memory.outcome("A",noStart:quiet).report
        guard r.seconds==seconds,r.round==round,r.pairedArm==nil,
              r.checkRegistry(closed.cards[0].probe) else {throw StreamMemory.invalid}
        try memory.seal()
        return memory
    }

    /// List UUID directories by their own modification time. Do not
    /// resolve a link to learn about a file outside the recording library.
    static func recent(in root:URL) -> [URL] {
        guard root.isFileURL,root.resolvingSymlinksInPath().path==root.path,
              let names=try? FileManager.default.contentsOfDirectory(atPath:root.path) else {return []}
        var sessions=[(URL,Int,Int)]()
        for name in names where UUID(uuidString:name) != nil {
            if Task.isCancelled {return []}
            let child=root.appendingPathComponent(name,isDirectory:true)
            var st=stat()
            guard lstat(child.path,&st)==0,st.st_mode&S_IFMT==S_IFDIR,st.st_uid==geteuid() else {continue}
            sessions.append((child,st.st_mtimespec.tv_sec,st.st_mtimespec.tv_nsec))
        }
        return sessions.sorted {
            if $0.1 != $1.1 {return $0.1 > $1.1}
            if $0.2 != $1.2 {return $0.2 > $1.2}
            return $0.0.lastPathComponent < $1.0.lastPathComponent
        }.prefix(256).map { $0.0 }
    }

    /// A stopped stream has a report instead of a waveform. Duplicates
    /// always require an explicit folder.
    static func candidates(in root:URL, for status:InstrumentStatus) -> [Self] {
        var results=[Self]()
        for url in recent(in:root) {
            if Task.isCancelled {return []}
            if let item=find(url,in:root,for:status) {results.append(item)}
            if results.count==2 {break}
        }
        return results
    }
}
