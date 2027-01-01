import Foundation
import CryptoKit
import Darwin

/// Local replay of the explicit Save NPY result. The archive carries no
/// privilege to resume, calibrate or control the device that created it.
extension SD200LiveRecording {
    private struct Stored:Decodable {
        let receipt:RollingReceipt
        let estimatedScale:[CenteredLevels.Scale]?
        let tableSHA256:String?
        let arraySHA256:String
        let paired:[Stored]?
    }

    private static func hashString(_ value:String) -> Bool {
        value.utf8.count==64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private static func restoreCodes(_ data:Data) throws -> Data {
        guard !data.isEmpty,data.count%16==0 else {throw RollingMemory.invalid}
        var packed=Data(count:data.count)
        try data.withUnsafeBytes { (a:UnsafeRawBufferPointer) in
            try packed.withUnsafeMutableBytes { (b:UnsafeMutableRawBufferPointer) in
                #if _endian(little)
                for i in stride(from:0,to:a.count,by:16) {
                    let row=a.loadUnaligned(fromByteOffset:i,as:SIMD8<Int16>.self)
                    guard row.min() >= -512,row.max() <= 511 else {throw RollingMemory.invalid}
                    b.storeBytes(of:row &<< 6,toByteOffset:i,as:SIMD8<Int16>.self)
                }
                #else
                for i in stride(from:0,to:a.count,by:2) {
                    let sample=Int16(littleEndian:a.loadUnaligned(fromByteOffset:i,as:Int16.self))
                    guard (-512...511).contains(sample) else {throw RollingMemory.invalid}
                    b.storeBytes(of:(sample << 6).littleEndian,toByteOffset:i,as:Int16.self)
                }
                #endif
            }
        }
        return packed
    }

    private enum Payload {
        case live(SD200LiveRecording)
        case group(FleetRecording)
    }
    private struct GroupIndex:Decodable {
        let plan:FleetPlan
        let boards:[Stored]
    }
    static func open(_ folder:URL) throws -> SD200LiveRecording {
        guard case .live(let value)=try loadArchive(folder,group:false) else {throw RollingMemory.invalid}
        return value
    }
    static func openGroup(_ folder:URL) throws -> FleetRecording {
        guard case .group(let value)=try loadArchive(folder,group:true) else {throw RollingMemory.invalid}
        return value
    }
    private static func loadArchive(_ folder:URL,group:Bool) throws -> Payload {
        let fm=FileManager.default
        let path=folder.standardizedFileURL
        guard folder.isFileURL,path.pathExtension.lowercased()==(group ? "pxgroup":"pxlive"),path.path==folder.path,
              path.resolvingSymlinksInPath().path==path.path else {throw RollingMemory.invalid}
        let dir=Darwin.open(path.path,O_DIRECTORY|O_RDONLY|O_NOFOLLOW|O_CLOEXEC)
        guard dir>=0 else {throw RollingMemory.invalid}
        defer {Darwin.close(dir)}

        func member(_ name:String,_ length:ClosedRange<Int>) throws -> (FileHandle,Int) {
            let fd=openat(dir,name,O_RDONLY|O_NOFOLLOW|O_NONBLOCK|O_CLOEXEC)
            guard fd>=0 else {throw RollingMemory.invalid}
            let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
            var record=stat()
            guard fstat(fd,&record)==0,(record.st_mode&S_IFMT)==S_IFREG,
                  let size=Int(exactly:record.st_size),length.contains(size) else {throw RollingMemory.invalid}
            return (file,size)
        }
        func take(_ file:FileHandle,_ n:Int) throws -> Data {
            guard let bytes=try file.read(upToCount:n),bytes.count==n else {throw RollingMemory.invalid}
            return bytes
        }
        let (index,size)=try member("index.json",1...(group ? 4<<20:64*1024))
        defer {try? index.close()}
        let json=try take(index,size)
        func check(_ stored:Stored,port:FleetBinding?=nil) throws -> (Manifest,Levels?) {
            let r=stored.receipt
            try r.validateForReplay()
            let name=(port?.label ?? r.card)+".npy"
            guard Self.hashString(stored.arraySHA256),
                  (stored.estimatedScale==nil)==(stored.tableSHA256==nil)
            else {throw RollingMemory.invalid}
            var level:Levels?
            if let scales=stored.estimatedScale,let table=stored.tableSHA256 {
                guard Self.hashString(table),scales.count==2,scales.enumerated().allSatisfy({ i,s in
                    s.input==i && s.columns==[i,i+2] && s.offsetDAC==r.centers[i] &&
                    s.mvPerCode.isFinite && s.mvPerCode>0 && s.mvPerCode<10 &&
                    s.zeroMV.isFinite && abs(s.zeroMV)<1000
                }) else {throw RollingMemory.invalid}
                level=Levels(scales:scales,tableSHA256:table)
            }
            // Recreate our exact manifest to reject alternate shapes, units,
            // columns, duplicate JSON keys and unrecognized voltage claims.
            let manifest=Manifest(file:name,receipt:r,estimatedScale:stored.estimatedScale,
                                  tableSHA256:stored.tableSHA256,shape:[r.retainedSamples,r.sampledInput==nil ? 2:1],
                                  channels:ScopeFrame.streamInputLabels(r.rate.divisor,sampledInput:r.sampledInput),
                                  arraySHA256:stored.arraySHA256)
            return (manifest,level)
        }
        func restore(_ manifest:Manifest,_ level:Levels?,_ companion:SD200LiveRecording?) throws -> SD200LiveRecording {
            let r=manifest.receipt,name=manifest.file
            let length=128+r.retainedBytes
            let (file,_)=try member(name,length...length)
            defer {try? file.close()}
            let header=try take(file,128)
            guard header==(try SD200StreamArrays.header(groups:r.retainedBytes/8,sampledInput:r.sampledInput)) else {throw RollingMemory.invalid}
            var digest=SHA256()
            digest.update(data:header)
            let history=try RollingMemory.restore(r,scales:level?.scales) { append in
                for base in stride(from:0,to:r.retainedBytes,by:2<<20) {
                    try Task.checkCancellation()
                    let bytes=try take(file,min(2<<20,r.retainedBytes-base))
                    digest.update(data:bytes)
                    try append(restoreCodes(bytes))
                }
                guard try file.seekToEnd()==length,try index.seekToEnd()==size,
                      digest.finalize().map({String(format:"%02x",$0)}).joined()==manifest.arraySHA256
                else {throw RollingMemory.invalid}
            }
            return SD200LiveRecording(replay:history,receipt:r,scale:level,companion:companion)
        }
        let entries=try fm.contentsOfDirectory(atPath:path.path)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        if group {
            let saved=try JSONDecoder().decode(GroupIndex.self,from:json)
            let plan=saved.plan
            guard saved.boards.allSatisfy({$0.paired==nil}) else {throw RollingMemory.invalid}
            let events=try FleetRecording.validate(plan,saved.boards.map(\.receipt))
            let ids=Set(saved.boards.map(\.receipt.registryID))
            let pins=plan.ordered.map(\.id).filter {ids.contains("0x"+String($0.registryID,radix:16))}
            let decoded=try zip(saved.boards,pins).map {try check($0,port:$1)}
            let manifest=FleetRecording.Index(plan:plan,boards:decoded.map {$0.0},starts:events)
            guard Set(entries)==Set(["index.json"]+manifest.boards.map(\.file)),
                  try encoder.encode(manifest)==json else {throw RollingMemory.invalid}
            try StreamMemory.require(manifest.boards.reduce(0) {$0+$1.receipt.capacityBytes})
            let tracks=try zip(decoded,pins).map { pair,id in
                FleetRecording.Track(id:id,recording:try restore(pair.0,pair.1,nil))
            }
            return .group(try FleetRecording(plan:plan,tracks:tracks))
        }
        let stored=try JSONDecoder().decode(Stored.self,from:json)
        guard stored.paired==nil || (stored.paired?.count==1 && stored.paired?.first?.paired==nil) else {
            throw RollingMemory.invalid
        }
        let (a,scaleA)=try check(stored)
        let b=try stored.paired?.first.map {try check($0)}
        let manifest=try a.withPeer(b?.0)
        let expected=Set(["index.json",a.file]+(b.map {[$0.0.file]} ?? []))
        guard Set(entries)==expected else {throw RollingMemory.invalid}
        guard try encoder.encode(manifest)==json else {throw RollingMemory.invalid}
        let other=try b.map {try restore($0.0,$0.1,nil)}
        return .live(try restore(a,scaleA,other))
    }
}
