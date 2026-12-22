import Foundation
import Darwin

/// Replay recordings through the same bounded frame pipe and terminal
/// envelope as ScopeDesk. The fixture worker has no driver connection.
/// The reader reopens the source and compares every delivered byte.
@main struct RelayReplay {
    private static let invalid=StreamMemory.invalid
    private static let reply=Data("relay-replay".utf8)
    private static let fm=FileManager.default

    private static func readOnly<T>(_ path:URL,_ work:(FileHandle,Int)throws->T) throws -> T {
        guard path.isFileURL,path.resolvingSymlinksInPath().path==path.path else {throw invalid}
        let fd=open(path.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)
        guard fd>=0 else {throw invalid}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close()}
        var before=stat(),after=stat()
        guard fstat(fd,&before)==0,before.st_mode&S_IFMT==S_IFREG,before.st_uid==geteuid(),
              before.st_size>0,before.st_size<=RingWriter.maximumFileBytes else {throw invalid}
        let value=try work(file,Int(before.st_size))
        guard try file.read(upToCount:1)?.isEmpty != false,lstat(path.path,&after)==0,
              before.st_dev==after.st_dev,before.st_ino==after.st_ino,before.st_size==after.st_size,
              before.st_mtimespec.tv_sec==after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec==after.st_mtimespec.tv_nsec else {throw invalid}
        return value
    }

    private static func send(_ dir:URL,_ part:StreamMemory.Part,_ id:UUID) throws {
        let output=FileHandle.standardOutput
        var info=stat()
        guard fstat(output.fileDescriptor,&info)==0,info.st_mode&S_IFMT==S_IFIFO,
              fcntl(output.fileDescriptor,F_SETNOSIGPIPE,1) != -1 else {throw invalid}
        let memory=StreamMemory(id:id)
        let sink=RingForwarder(output) {}
        func note(_ name:String) throws {
            let path=dir.appendingPathComponent(name)
            guard fm.fileExists(atPath:path.path) else {return}
            try readOnly(path) { file,n in
                guard n<=1_048_576,let data=try file.read(upToCount:n),data.count==n else {throw invalid}
                try memory.put(data,name)
            }
        }
        if part != .b {try note("bindings.json")}
        if part == .pair {try note("AB.pxduo")}
        var images=[String:RingImage]()
        for card in part.cards {
            for suffix in ["front","closed","report"] {try note(card+"-"+suffix+".json")}
            try readOnly(dir.appendingPathComponent(card+".pxstream")) { file,n in
                try RingFile.readImage(card:card,into:memory,bytes:n) {size in
                    guard let data=try file.read(upToCount:size),data.count==size else {throw invalid}
                    return data
                }
            }
            guard let image=memory.wave(card)?.image else {throw invalid}
            images[card]=image
        }
        if part == .pair {_=try DuoRecording.fromMemory(memory)}
        try memory.seal()
        guard let count=images.values.first?.frames.count,count>0,
              images.values.allSatisfy({$0.frames.count==count}) else {throw invalid}
        for index in 0..<count {
            for card in part.cards {sink.enqueue(images[card]!.frames[index],card:card,index:index)}
        }
        let counts=try sink.finish()
        try output.write(contentsOf:Data(count:8))
        try memory.send(part,result:reply,forwarded:counts){try output.write(contentsOf:$0)}
    }

    private struct Stats {
        var count=0,pairs=0,frames=0,bytes=0,ends=0
        var versions=Set<Int>()
        var seconds=Set<Int>()
        mutating func inspect(_ file:RingFile,in dir:URL) throws {
            let r=file.report
            guard let image=file.image else {throw invalid}
            try readOnly(dir.appendingPathComponent(r.card+".pxstream")) { handle,n in
                guard image.count==n,try handle.read(upToCount:image.header.count)==image.header else {throw invalid}
                for data in image.frames {
                    guard try handle.read(upToCount:data.count)==data else {throw invalid}
                }
                bytes+=n
            }
            for n in Set([1,file.pages]+file.overview.boundaryPages) {_=try file.page(n)}
            count+=1
            frames+=r.frames
            versions.insert(r.probeVersion)
            seconds.insert(r.seconds)
            if r.stoppedEarly {ends+=1}
        }
    }

    private static func relay(_ dir:URL,_ part:StreamMemory.Part,_ memory:StreamMemory,
                              _ stats:inout Stats) throws {
        var reports=[String:RingReport]()
        for name in part.cards {
            let url=dir.appendingPathComponent(name+".pxstream")
            guard url.resolvingSymlinksInPath().path==url.path else {throw invalid}
            let report=try RingFile.open(url,pairedMember:part == .pair).report
            guard report.card==name else {throw invalid}
            reports[name]=report
        }
        guard let first=reports.values.first else {throw invalid}
        let inbox=try RingInbox(id:memory.id,part:part,identities:reports.mapValues(\.registryID),
                                seconds:first.seconds,version:first.probeVersion,layout:first.layout)
        let worker=Process(),pipe=Pipe(),input=pipe.fileHandleForReading
        worker.executableURL=URL(fileURLWithPath:CommandLine.arguments[0])
        worker.arguments=["--emit",dir.path,part.rawValue,memory.id.uuidString]
        worker.standardOutput=pipe
        worker.standardInput=FileHandle.nullDevice
        try worker.run()
        defer {try? input.close();worker.waitUntilExit()}
        func read(_ n:Int) throws -> Data {try StreamMemory.exactRead(input,count:n)}
        while true {
            let tag=try read(8).withUnsafeBytes {UInt64(littleEndian:$0.loadUnaligned(as:UInt64.self))}
            if tag==0 {break}
            try autoreleasepool {try inbox.accept(tag,read:read)}
        }
        try inbox.closeFrames()
        guard try memory.receive(part,reply:true,staged:inbox,read:read)==reply else {throw invalid}
        try StreamMemory.checkEOF(input)
        worker.waitUntilExit()
        guard worker.terminationReason == .exit,worker.terminationStatus==0 else {throw invalid}
        try memory.seal()
        if part == .pair {_=try DuoRecording.fromMemory(memory);stats.pairs+=1}
        for card in part.cards {
            guard let file=memory.wave(card),file.report==reports[card] else {throw invalid}
            try stats.inspect(file,in:dir)
        }
    }

    private static func run() throws {
        let args=CommandLine.arguments
        if args.count==5,args[1]=="--emit",let part=StreamMemory.Part(rawValue:args[3]),
           let id=UUID(uuidString:args[4]) {
            return try send(URL(fileURLWithPath:args[2],isDirectory:true),part,id)
        }
        guard args.count==2 else {throw invalid}
        let root=URL(fileURLWithPath:args[1],isDirectory:true).resolvingSymlinksInPath()
        var stats=Stats()
        let dirs=try fm.contentsOfDirectory(at:root,includingPropertiesForKeys:nil,options:.skipsHiddenFiles)
        for dir in dirs.sorted(by:{$0.lastPathComponent<$1.lastPathComponent}) {
            guard dir.hasDirectoryPath,dir.resolvingSymlinksInPath().path==dir.path,
                  fm.fileExists(atPath:dir.appendingPathComponent("A.pxstream").path) else {continue}
            try autoreleasepool {
                let first=StreamMemory()
                if fm.fileExists(atPath:dir.appendingPathComponent("AB.pxduo").path) {
                    try relay(dir,.pair,first,&stats)
                } else {
                    try relay(dir,.a,first,&stats)
                    if fm.fileExists(atPath:dir.appendingPathComponent("B.pxstream").path) {
                        let second=try first.continuingOnB()
                        try relay(dir,.b,second,&stats)
                        guard first.wave("B")==nil,second.wave("A")?.report==first.wave("A")?.report else {throw invalid}
                    }
                }
            }
            if stats.count%20<2 {print("Verified",stats.count,"streams",stats.frames,"frames")}
        }
        guard stats.count>0 else {throw invalid}
        print("Relay replay passed",stats.count,"streams",stats.pairs,"pairs",stats.ends,"early stops",
              stats.frames,"frames",stats.bytes,"bytes",stats.versions.count,"versions")
        print("Seconds",stats.seconds.sorted(),"versions",stats.versions.sorted())
    }

    static func main() {
        do {try run()}
        catch {
            FileHandle.standardError.write(Data(("Replay failed. "+error.localizedDescription+"\n").utf8))
            exit(1)
        }
    }
}
