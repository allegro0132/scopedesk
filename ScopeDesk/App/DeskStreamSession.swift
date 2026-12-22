import Darwin
import Foundation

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

    static func find(_ url:URL, in root:URL, for status:InstrumentStatus) -> Self? {
        let uuid=url.lastPathComponent
        // Foundation can enumerate /var as /private/var. Compare standard
        // forms but only open the direct child we construct from the root.
        let child=root.appendingPathComponent(uuid,isDirectory:true)
        guard url.isFileURL,root.isFileURL,UUID(uuidString:uuid)?.uuidString==uuid.uppercased(),
              !url.pathComponents.contains(".."),url.standardizedFileURL.path==child.standardizedFileURL.path,
              root.resolvingSymlinksInPath().path==root.path,
              status.cards.count==2,status.cards.map(\.port)==[2,3],
              let first=status.cards.first,let n=first.probe["RingClosed"],n>0,
              let limit=first.probe["RingLimit"],let div=first.probe["StreamDivisor"],
              let duration=RingReport.duration(limit:limit,divider:div),
              first.probe["RingDuo"]==nil,first.probe["RingRound"]==n,
              (status.cards.last?.probe["RingClosed"] ?? 0)==n-1 else {return nil}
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
