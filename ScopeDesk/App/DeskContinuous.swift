import Foundation
import Darwin
import CryptoKit

/// Reads only acknowledged, absolute sample ranges. Disk I/O and unpacking
/// happen after the ring lock is released. Memory use is independent of duration.
final class DeskContinuous: @unchecked Sendable {
    struct Index:Codable,Sendable {
        let format:String
        let cards:[String]
        let firstGroup,groups:UInt64
        let rate:RollingRate
        let nominalSamplesPerSecond:Double
        let complete:Bool
        let unit:String
        let columns:[String]
        let phaseVerified:Bool
        // Transport roles A/B do not identify an arbitrary chassis slot.
        var physicalPorts:[Int]?
        var sampledInput:Int?
        var samplesPerGroup:Int {sampledInput==nil ? 2:4}
        var displayCards:[String] {physicalPorts?.map {"P"+String($0)} ?? cards}
        static func valid(_ ports:[Int]?,for cards:[String])->Bool {
            guard let ports else {return true}
            return ports.count==cards.count && Set(ports).count==ports.count &&
                ports.allSatisfy {(0...255).contains($0) && $0 != 4} &&
                (ports.count==1 || ports==[2,3])
        }
    }
    let url:URL
    let memory:RollingMemory
    let cards:[String]
    let peer:RollingMemory?
    let physicalPorts:[Int]?
    let first:UInt64
    let limit:UInt64?
    private let lock=NSLock()
    private var end:UInt64?
    private var written:UInt64=0
    var groups:UInt64 {lock.withLock {written}}
    var finishing:Bool {lock.withLock {end != nil}}

    private static func upper(_ memory:RollingMemory,_ peer:RollingMemory?)->UInt64 {
        let a=memory.progress.groups.upperBound
        guard let b=peer else {return a}
        return min(a,b.progress.groups.upperBound)
    }

    init(memory:RollingMemory,card:String,url:URL,seconds:Double=0,samples:Int?=nil,
         sharedPeer:RollingMemory?=nil,physicalPorts:[Int]?=nil) throws {
        let peer=sharedPeer ?? memory.companion
        let cards=peer==nil ? [card]:["A","B"]
        guard ["A","B"].contains(card),peer==nil || card=="A",
              Index.valid(physicalPorts,for:cards),
              peer==nil || (memory.sampledInput==nil && peer?.sampledInput==nil),
              sharedPeer==nil || (memory.companion==nil && sharedPeer !== memory && physicalPorts==[2,3] &&
                  sharedPeer?.companion==nil && sharedPeer?.rate==memory.rate && sharedPeer?.capacity==memory.capacity),
              seconds.isFinite,(0...86400).contains(seconds),url.isFileURL,
              url.pathExtension.lowercased()=="scope" else {throw RollingMemory.invalid}
        self.memory=memory
        self.peer=peer
        self.cards=cards
        self.physicalPorts=physicalPorts
        self.url=url
        let start=Self.upper(memory,peer)
        first=start
        if let samples {
            // Never round a point request across a wire group.
            guard seconds==0,samples%memory.samplesPerGroup==0,DeskBufferRequest.lengths.contains(samples) else {throw RollingMemory.invalid}
            limit=start+UInt64(samples/memory.samplesPerGroup)
        } else {
            limit=seconds==0 ? nil:start+UInt64(max(1,(seconds*memory.rate.samplesPerSecond/Double(memory.samplesPerGroup)).rounded()))
        }
    }

    func finish() {
        let boundary=Self.upper(memory,peer)
        lock.withLock {if end==nil {end=boundary}}
    }

    init(recording:SD200LiveRecording,url:URL) {
        self.url=url
        physicalPorts=nil
        memory=recording.memory
        peer=recording.companion?.memory
        cards=recording.companion==nil ? [recording.receipt.card]:["A","B"]
        first=recording.receipt.firstGroup
        limit=first+UInt64(recording.groups)
    }

    // SDSCOPE2 uses a fixed header and independently checked blocks of
    // little-endian Int16 ADC rows. An incomplete last block is allowed
    // only at EOF. Seeking never needs an in-memory list of block offsets.
    static let magic=Data("SDSCOPE2".utf8)
    static let headerSize=4096
    static let chunk=131072

    static func publish<T>(_ url:URL,body:(FileHandle)throws->T)throws -> T {
        let tmp=url.deletingLastPathComponent().appendingPathComponent("."+UUID().uuidString+".partial")
        let fd=Darwin.open(tmp.path,O_WRONLY|O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW,0o600)
        guard fd>=0 else {throw ScopeError(L("Use a new recording name on a writable disk."))}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer {try? file.close();try? FileManager.default.removeItem(at:tmp)}
        let result=try body(file)
        try file.synchronize()
        try file.close()
        try Task.checkCancellation()
        guard renamex_np(tmp.path,url.path,UInt32(RENAME_EXCL))==0 else {
            throw ScopeError(L("Use a new recording name on a writable disk."))
        }
        return result
    }

    func run() throws -> Index {
        try Self.publish(url) {file in
            try file.write(contentsOf:Data(count:Self.headerSize))
            var cursor=first,complete=true,output=Data(),checkSpaceAt=first
            let rings=[memory]+(peer.map {[$0]} ?? [])
            // A 1 MiB ring wraps on the third 480 KiB transfer, before
            // a complete 1 MiB file block can be read in one operation.
            let stage=memory.capacity==Self.chunk*8
            var pending=rings.map {_ in Data()}
            while true {
                try Task.checkCancellation()
                let available=Self.upper(memory,peer)
                let stop=lock.withLock {end}
                let target=min(limit ?? UInt64.max,stop ?? UInt64.max)
                if cursor>=target {break}
                let next=min(target,cursor+UInt64(Self.chunk))
                if stage {
                    let copied=cursor+UInt64(pending[0].count/8)
                    // Save the rest of this transfer too, before hashing
                    // and writing the completed block to disk.
                    let upper=min(available,target)
                    if upper>copied {
                        do {
                            for (i,ring) in rings.enumerated() {
                                pending[i].append(try ring.read(copied..<upper))
                            }
                        } catch {complete=false;break}
                    }
                }
                if available<next {
                    Thread.sleep(forTimeInterval:0.001)
                    continue
                }
                if cursor>=checkSpaceAt {
                    if let space=try? url.deletingLastPathComponent().resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
                       space<128<<20 {complete=false;break}
                    checkSpaceAt=cursor+UInt64((32<<20)/8/cards.count)
                }
                do {
                    let blocks:[Data]
                    if stage {
                        let bytes=Int(next-cursor)*8
                        blocks=pending.map {$0.prefix(bytes)}
                        pending=pending.map {Data($0.dropFirst(bytes))}
                    } else {blocks=try rings.map {try $0.read(cursor..<next)}}
                    if blocks.count==1 {
                        try SD200StreamArrays.unpack(blocks[0],into:&output)
                    } else {
                        output=Data(count:blocks[0].count*2)
                        output.withUnsafeMutableBytes { (out:UnsafeMutableRawBufferPointer) in
                            for (i,bytes) in blocks.enumerated() {
                                bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                                    for j in 0..<raw.count/4 {
                                        let pair=raw.loadUnaligned(fromByteOffset:4*j,as:SIMD2<Int16>.self)
                                        out.storeBytes(of:pair &>> 6,toByteOffset:j*8+4*i,as:SIMD2<Int16>.self)
                                    }
                                }
                            }
                        }
                    }
                    try file.write(contentsOf:Data(SHA256.hash(data:output)))
                    try file.write(contentsOf:output)
                } catch {
                    complete=false
                    break
                }
                cursor=next
                lock.withLock {written=cursor-first}
            }
            let count=cursor-first
            if let limit,cursor<limit {complete=false}
            guard count>0 else {throw ScopeError(L("No complete samples were recorded. Check available disk space and the Live window."))}
            let index=Index(format:"SDSCOPE2",cards:cards,firstGroup:first,groups:count,
                rate:memory.rate,nominalSamplesPerSecond:memory.rate.samplesPerSecond,complete:complete,
                unit:"code",columns:cards.count==2 ? ScopeFrame.jointStreamLabels(memory.rate.divisor):
                    ScopeFrame.streamInputLabels(memory.rate.divisor,sampledInput:memory.sampledInput),phaseVerified:false,
                physicalPorts:physicalPorts,sampledInput:memory.sampledInput)
            var header=Self.magic
            header.append(try JSONEncoder().encode(index))
            guard header.count<=Self.headerSize-32 else {throw RollingMemory.invalid}
            header.append(Data(repeating:32,count:Self.headerSize-32-header.count))
            header.append(Data(SHA256.hash(data:header)))
            try file.truncate(atOffset:Self.length(count,cards.count))
            try file.seek(toOffset:0)
            try file.write(contentsOf:header)
            return index
        }
    }

    static func length(_ count:UInt64,_ cards:Int)->UInt64 {
        UInt64(headerSize)+count*UInt64(8*cards)+((count+UInt64(chunk)-1)/UInt64(chunk))*32
    }
}

final class DeskContinuousFile:Sendable {
    let url:URL
    let index:DeskContinuous.Index
    private let file:FileHandle

    private static func reader(_ url:URL)throws -> FileHandle {
        let fd=Darwin.open(url.path,O_RDONLY|O_NOFOLLOW|O_CLOEXEC|O_NONBLOCK)
        guard fd>=0 else {throw RollingMemory.invalid}
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        var record=stat()
        guard fstat(fd,&record)==0,(record.st_mode&S_IFMT)==S_IFREG else {throw RollingMemory.invalid}
        return file
    }

    static func accepts(_ url:URL)->Bool {
        guard url.pathExtension.lowercased()=="scope",let f=try? reader(url) else {return false}
        defer {try? f.close()}
        return (try? f.read(upToCount:8))==DeskContinuous.magic
    }

    init(_ url:URL) throws {
        self.url=url
        let input=try Self.reader(url)
        guard let data=try input.read(upToCount:DeskContinuous.headerSize),data.count==DeskContinuous.headerSize,
              data.prefix(8)==DeskContinuous.magic,
              data.suffix(32)==Data(SHA256.hash(data:data.dropLast(32))) else {throw RollingMemory.invalid}
        let info=try JSONDecoder().decode(DeskContinuous.Index.self,from:data.dropFirst(8).dropLast(32))
        let columns=info.cards.count==2 ? ScopeFrame.jointStreamLabels(info.rate.divisor):
            ScopeFrame.streamInputLabels(info.rate.divisor,sampledInput:info.sampledInput)
        guard info.format=="SDSCOPE2",[["A"],["B"],["A","B"]].contains(info.cards),
              DeskContinuous.Index.valid(info.physicalPorts,for:info.cards),!columns.isEmpty,
              info.rate.selector(for:info.sampledInput) != nil,info.sampledInput==nil || info.cards.count==1,
              info.groups>0,info.groups<UInt64(Int.max/32),info.firstGroup<UInt64(Int.max/32),
              info.unit=="code",!info.phaseVerified,info.nominalSamplesPerSecond==info.rate.samplesPerSecond,
              info.columns==columns,try input.seekToEnd()==DeskContinuous.length(info.groups,info.cards.count)
        else {throw RollingMemory.invalid}
        index=info
        file=input
    }

    private func block(_ number:Int)throws -> Data {
        let size=DeskContinuous.chunk,bytes=8*index.cards.count
        let n=min(size,Int(index.groups)-number*size)*bytes
        let at=DeskContinuous.headerSize+number*(size*bytes+32)
        var data=Data(count:32+n)
        let read=data.withUnsafeMutableBytes {buf in
            pread(file.fileDescriptor,buf.baseAddress!,buf.count,off_t(at))
        }
        guard read==data.count,data.prefix(32)==Data(SHA256.hash(data:data.dropFirst(32))) else {
            throw ScopeError(L("The snapshot is incomplete."))
        }
        return Data(data.dropFirst(32))
    }

    func snapshot(offset:Int,samples:Int)throws -> DeskFeed.Snapshot {
        guard (2...Waveform.maxSamples).contains(samples),offset>=0 else {throw RollingMemory.invalid}
        let d=index.samplesPerGroup
        let n=min(Int(index.groups),(samples+d-1)/d),size=DeskContinuous.chunk
        let start=min(Int(index.groups)-n,offset),bytesPerGroup=index.cards.count*8
        var raw=Data()
        for i in start/size...(start+n-1)/size {
            let bytes=try block(i)
            let a=max(0,start-i*size)*bytesPerGroup,b=min(size,start+n-i*size)*bytesPerGroup
            raw.append(bytes[a..<b])
        }
        var blocks=[raw]
        if index.cards.count==2 {
            blocks=raw.withUnsafeBytes { (source:UnsafeRawBufferPointer) -> [Data] in
                (0..<2).map {i in
                    var card=Data(count:n*8)
                    card.withUnsafeMutableBytes { (out:UnsafeMutableRawBufferPointer) in
                        for j in 0..<n*2 {
                            let row=source.loadUnaligned(fromByteOffset:8*j+4*i,as:UInt32.self)
                            out.storeBytes(of:row,toByteOffset:4*j,as:UInt32.self)
                        }
                    }
                    return card
                }
            }
        }
        return try DeskFeed.decode(blocks,card:index.cards.joined(),first:index.firstGroup+UInt64(start),
            divisor:index.rate.divisor,paired:true,scales:nil,estimate:false,position:UInt64(start),live:true,archive:true,
            physicalPorts:index.physicalPorts,sampledInput:index.sampledInput,requested:min(n*d,samples))
    }

    func export(to output:URL,numpy:Bool)throws {
        try DeskContinuous.publish(output) {dest in
            let width=index.columns.count
            if numpy {
                try dest.write(contentsOf:ScopeNumPy.header(rows:Int(index.groups)*index.samplesPerGroup,columns:width,codes:true))
            } else {
                try dest.write(contentsOf:Data((["nominal_time_s"]+index.columns).joined(separator:",").appending("\n").utf8))
            }
            for start in stride(from:0,to:Int(index.groups),by:DeskContinuous.chunk) {
                try Task.checkCancellation()
                let data=try block(start/DeskContinuous.chunk)
                if numpy {try dest.write(contentsOf:data);continue}
                var csv=Data()
                data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                    for row in 0..<(raw.count/2/width) {
                        let sample=(index.firstGroup+UInt64(start))*UInt64(index.samplesPerGroup)+UInt64(row)
                        var line=String(Double(sample)/index.nominalSamplesPerSecond)
                        for col in 0..<width {
                            let value=raw.loadUnaligned(fromByteOffset:(row*width+col)*2,as:Int16.self)
                            line+=","+String(Int16(littleEndian:value))
                        }
                        csv.append(contentsOf:line.utf8)
                        csv.append(10)
                    }
                }
                try dest.write(contentsOf:csv)
            }
        }
    }
}

enum ScopeNumPy {
    static func header(rows:Int,columns:Int,codes:Bool)throws -> Data {
        let dtype=codes ? "<i2":"<f8"
        let dict="{'descr': '\(dtype)', 'fortran_order': False, 'shape': (\(rows), \(columns)), }"
        guard rows>0,columns>0,dict.utf8.count<118 else {throw RollingMemory.invalid}
        var data=Data([0x93,78,85,77,80,89,1,0,118,0])
        data.append(contentsOf:dict.utf8)
        data.append(Data(repeating:32,count:127-data.count))
        data.append(10)
        return data
    }
    static func write(_ frame:ScopeFrame,to url:URL)throws {
        let arrays=frame.channels.compactMap {frame.values[$0]}
        var data=try header(rows:frame.count,columns:arrays.count,codes:false)
        for i in 0..<frame.count {
            for values in arrays {withUnsafeBytes(of:values[i].bitPattern.littleEndian) {data.append(contentsOf:$0)}}
        }
        try data.write(to:url,options:.atomic)
    }
}
