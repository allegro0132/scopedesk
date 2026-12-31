import Foundation
import CryptoKit

/// One sealed record, two signed, left-aligned 10-bit ADC samples per input
/// per group. Keep raw codes in RAM and decode only what the view needs.
enum DeepBuffer {
    static let bytes=PXIeDeepGroups*8,points=PXIeDeepGroups*2,detail=65536
    static let pages=PXIeDeepPages,window=PXIeBulkWindowBytes
    static let bins=points/detail
    static let sizes=(18...29).map {1 << $0}
    // Extrema and moments of every short interval stay in memory. A wide
    // view never has to read the whole record again. At full depth they
    // add 29 MB to the 2 GiB of codes.
    static func tileWidth(_ points:Int)->Int {min(512,points/4096)}
    struct Geometry:Sendable {
        let points:Int,bytes:Int,pages:Int
        init(_ points:Int)throws {
            guard sizes.contains(points) else {throw invalid}
            self.points=points
            bytes=points*4
            pages=(bytes-PXIeStreamOverlap+PXIeBulkBlockBytes-1)/PXIeBulkBlockBytes
        }
        func seek(_ index:Int,witness:Int)->Int {
            if index==0 {return min(bytes-window,max(0,witness-window/2))}
            return ((index-1)*((bytes-window)/128)/(pages-1))*128
        }
    }
    private static let legacyFormat="ScopeDesk.DeepBuffer.1",format="ScopeDesk.DeepBuffer.2"
    // Records below 2.5 GS/s. Their two inputs are interleaved in another
    // order, so an application that only knows version 2 must refuse them.
    private static let dividedFormat="ScopeDesk.DeepBuffer.3"
    // Any rate, with the trigger away from the middle. An application that
    // expects it there must refuse these records as well.
    private static let placedFormat="ScopeDesk.DeepBuffer.4"
    // STOP counts 64-byte ticks. DRAM commits a whole 128-byte line even
    // when the last tick is odd. The oldest sample follows the final line.
    static func lineRemainder(_ at:Int)->Int {(128-at%128)%128}
    static var invalid:ScopeError {ScopeError("Deep Buffer record, DMA sequence or checksum mismatch")}
    enum Progress:Sendable,Equatable {
        // Reading and checking carry the completed fraction of this record.
        // Its size can differ from the one selected for the next capture.
        case armed,timing(Timing),reading(Double),checking(Double)
    }
    /// Where a divided record is while its one arm runs. Filling and
    /// recording can take minutes. For display only, never a result.
    struct Timing:Sendable,Equatable {
        enum Phase:Sendable {case filling,waiting,recording}
        let phase:Phase
        let seconds,duration:Double
        init?(_ word:UInt64,_ s:LiveRefSettings) {
            let elapsed=Double(word&0xffffffff)*1e-6,since=Double(word>>32&0xfffffff)*1e-3
            switch word>>60 {
            case 3:phase = .filling
            case 5:phase = .waiting
            case 6:phase = .recording
            default:return nil
            }
            switch phase {
            case .filling:duration=Double(s.deepFillUS)*1e-6
            case .waiting:duration=Double(s.deepDeadlineUS-s.deepFillUS)*1e-6
            case .recording:duration=Double(s.deepTailUS)*1e-6
            }
            seconds=min(duration,max(0,elapsed-since))
        }
    }
    struct Manifest:Codable,Sendable {
        let format:String
        let created:Date
        let binding:FleetBinding
        let sampleRateHz,pointsPerChannel,rawBytes:Int
        // Only below 2.5 GS/s, which is divided by this integer.
        let divider:Int?
        let layout:String
        let input:Int,rising:Bool,levelSteps:Int,hysteresis:Int
        let ordinal:Int
        // As requested, in steps of 0.1. The sample below is measured.
        let pretriggerPercent:Double
        let triggerSample:Double
        let activeMV,rearmMV:Double
        let calibrationSHA256:String
        let scales:[CenteredLevels.Scale]
        let arm:[UInt64]
        let rolling:LiveRefRollingStop?
        let physicalStartByte,pageCount,overlapChecks,witnessByte,maxMasterUS:Int
        let sha256:String
        let blockSHA256:[String]
        // Version 1 files start at the reported tick. Preserve their bytes
        // and original checksums, mapping just the time view on replay.
        var leadingBytes:Int {format==legacyFormat ? lineRemainder(physicalStartByte):0}
        /// Trigger position in 1/1000 of the record. Nil unless the format,
        /// the rate and the position belong together.
        var position:Int? {
            guard (0...100).contains(pretriggerPercent) else {return nil}
            let n=Int((pretriggerPercent*10).rounded())
            guard Double(n)/10==pretriggerPercent,
                  divider.map({$0>1 && pxieTriggerDivider(UInt32(clamping:$0)) != 0}) ?? true else {return nil}
            switch format {
            case legacyFormat:return n==500 && divider==nil && rolling==nil ? n:nil
            case DeepBuffer.format:return n==500 && divider==nil ? n:nil
            case dividedFormat:return n==500 && divider != nil ? n:nil
            case placedFormat:return n != 500 ? n:nil
            default:return nil
            }
        }
    }
    // Keep the redacted numeric table with the data, independently of
    // the current board and the installed Live calibration cache.
    private struct Evidence:Codable {
        let manifestSHA256,logSHA256:String
        let table:CalibrationReport
        let correction:LiveRefCorrection?
        let commit:[UInt64]
    }
    struct Bin:Sendable {
        let lo0,hi0,lo1,hi1:Int16
        let digest:SHA256.Digest
        func bounds(_ channel:Int)->(Int16,Int16) {channel==0 ? (lo0,hi0):(lo1,hi1)}
    }
    struct Capture:Sendable {
        enum Storage:Sendable {
            case memory(samples:Data,log:Data,manifest:Data,evidence:Data)
            case archive(URL)
        }
        let storage:Storage
        let identity=UUID()
        let receipt:Manifest
        let envelope:[Bin]
        let tiles:[PXIeRollingTile]
        let arm:LiveRefFrame
        var points:Int {receipt.pointsPerChannel}
        var bytes:Int {receipt.rawBytes}
        var directory:URL? {
            if case .archive(let url)=storage {return url}
            return nil
        }
        /// Only explicit exports create files. Publish the complete folder atomically.
        func save(in root:URL)throws->URL {
            guard case let .memory(samples,log,manifest,evidence)=storage else {throw invalid}
            try DeepBuffer.prepare(at:root,bytes:bytes)
            let tag=UUID().uuidString
            let tmp=root.appendingPathComponent(".partial-\(tag)",isDirectory:true)
            let target=root.appendingPathComponent("Buffer-\(arm.settings.id.label)-\(arm.ordinal)-\(tag.prefix(8))",isDirectory:true)
            let fs=FileManager.default
            try fs.createDirectory(at:tmp,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            do {
                let raw=tmp.appendingPathComponent("samples.i16le")
                guard fs.createFile(atPath:raw.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw invalid}
                let file=try FileHandle(forWritingTo:raw)
                defer {try? file.close()}
                let chunk=4*1024*1024
                for at in stride(from:0,to:bytes,by:chunk) {
                    try Task.checkCancellation()
                    try file.write(contentsOf:samples[at..<min(bytes,at+chunk)])
                }
                try file.synchronize()
                try file.close()
                try log.write(to:tmp.appendingPathComponent("dma.u64le"),options:.withoutOverwriting)
                try manifest.write(to:tmp.appendingPathComponent("capture.json"),options:.withoutOverwriting)
                try evidence.write(to:tmp.appendingPathComponent("evidence.json"),options:.withoutOverwriting)
                try fs.moveItem(at:tmp,to:target)
                return target
            } catch {try? fs.removeItem(at:tmp);throw error}
        }
        var triggerSample:Double {receipt.triggerSample-Double(receipt.leadingBytes/4)}
        // Each bin covers every raw word in its range. This measurement
        // applies to the complete capture, independent of the detail slice.
        func inputSpanMV(_ channel:Int)->Double {
            var lo=Int16.max,hi=Int16.min
            for bin in envelope {
                let (a,b)=bin.bounds(channel)
                lo=min(lo,a)
                hi=max(hi,b)
            }
            return Double(hi-lo)*arm.scales[channel].mvPerCode
        }
        /// One aligned bin at a time. A file can be replaced after it was
        /// verified, so check the digest of everything that gets displayed.
        /// The returned function can be called from several threads.
        private func reader()throws->(Int)throws->Data {
            let width=detail*4,envelope=envelope
            guard envelope.count==points/detail else {throw invalid}
            func checked(_ data:Data,_ bin:Int)throws->Data {
                guard SHA256.hash(data:data)==envelope[bin].digest else {throw invalid}
                return data
            }
            switch storage {
            case .memory(let samples,_,_,_):
                return {bin in try checked(samples.subdata(in:bin*width..<((bin+1)*width)),bin)}
            case .archive(let dir):
                let file=try FileHandle(forReadingFrom:dir.appendingPathComponent("samples.i16le"))
                let bytes=bytes,lead=receipt.leadingBytes
                guard try file.seekToEnd()==UInt64(bytes) else {throw invalid}
                return {bin in try checked(readCircular(file,at:bin*width+lead,count:width,bytes:bytes),bin)}
            }
        }
        private func codes(_ range:Range<Int>)throws->Data {
            guard range.lowerBound>=0,range.upperBound<=points,!range.isEmpty,
                  range.lowerBound%2==0,range.count%2==0 else {throw invalid}
            let load=try reader()
            var data=Data(capacity:range.count*4)
            for bin in range.lowerBound/detail...(range.upperBound-1)/detail {
                let start=max(range.lowerBound,bin*detail)-bin*detail
                let end=min(range.upperBound,(bin+1)*detail)-bin*detail
                data.append(try load(bin)[(start*4)..<(end*4)])
            }
            return data
        }
        /// Exact extrema and moments, with one real ADC sample per tile.
        /// Combine stored tiles where possible. Narrower ones are computed
        /// from the codes, on all cores since they can cover 256 MiB.
        func summary(_ range:Range<Int>,width:Int)throws->[PXIeRollingTile] {
            guard width>=2,width.nonzeroBitCount==1,range.lowerBound>=0,range.upperBound<=points,!range.isEmpty,
                  range.lowerBound%width==0,range.count%width==0 else {throw invalid}
            let count=range.count/width,step=tileWidth(points)
            if width>=step {
                // The squares of 4,096 ten-bit codes fit in a tile. Wider
                // columns carry extrema only, for the overview.
                let n=width/step,base=range.lowerBound/step,exact=width<=4096
                guard tiles.count==points/step else {throw invalid}
                return tiles.withUnsafeBufferPointer {source in
                    (0..<count).map {i in
                        var sum=source[base+i*n]
                        if !exact {sum.sum0=0;sum.sum1=0;sum.squares0=0;sum.squares1=0}
                        for j in 1..<max(1,n) {
                            let next=source[base+i*n+j]
                            if exact {sum.merge(next)} else {sum.include(next)}
                        }
                        return sum
                    }
                }
            }
            guard width<=detail,detail%width==0 else {throw invalid}
            let load=try reader(),lock=NSLock(),divided=arm.settings.io.divider>1
            let first=range.lowerBound/detail,last=(range.upperBound-1)/detail
            var output=[PXIeRollingTile](repeating:.init(),count:count)
            var failure:Error?
            output.withUnsafeMutableBufferPointer {target in
                let target=target.baseAddress!
                DispatchQueue.concurrentPerform(iterations:last-first+1) {k in
                    let base=(first+k)*detail
                    let start=max(range.lowerBound,base),end=min(range.upperBound,base+detail)
                    do {
                        try autoreleasepool {
                            try load(first+k).withUnsafeBytes {raw in
                                let source=raw.baseAddress!.advanced(by:(start-base)*4).assumingMemoryBound(to:Int16.self)
                                _=PXIeDeepEnvelope(source,target+(start-range.lowerBound)/width,
                                                   UInt32((end-start)/width),UInt32(width),divided)
                            }
                        }
                    } catch {lock.lock();failure=error;lock.unlock()}
                }
            }
            if let failure {throw failure}
            return output
        }
        /// A contiguous slice at the full rate. No interpolated samples.
        func frame(first:Int,count:Int=DeepBuffer.detail)throws->LiveRefFrame {
            guard first>=0,count>0,first<=points-count,let timing=arm.timing else {throw invalid}
            let data=try codes(first..<(first+count))
            let s=arm.settings
            var setup=LiveRefSettings(id:s.id,input:s.input,rising:s.rising,steps:s.steps,points:count,
                hold:true,batch:true,correction:s.correction,quarter:s.quarter,permille:s.permille,hysteresis:s.hysteresis)
            setup.residentPoints=points
            setup.io=s.io
            return LiveRefFrame(settings:setup,ordinal:arm.ordinal,scales:arm.scales,activeMV:arm.activeMV,
                rearmMV:arm.rearmMV,timing:timing,header:arm.header,bytes:data,
                tableSHA256:arm.tableSHA256,deepWindow:(first,triggerSample-Double(first)))
        }
    }

    static func prepare(at root:URL,bytes:Int=DeepBuffer.bytes) throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let space=try root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space,space<bytes+256*1024*1024 {throw ScopeError("Insufficient disk space for the selected Buffer depth.")}
    }
    static func hex(_ digest:SHA256.Digest)->String {digest.map {String(format:"%02x",$0)}.joined()}

    // Independent of the file position, for concurrent readers.
    private static func readCircular(_ file:FileHandle,at:Int,count:Int,bytes:Int)throws->Data {
        guard (0..<bytes).contains(at),(1...bytes).contains(count) else {throw invalid}
        var data=Data(count:count)
        try data.withUnsafeMutableBytes {buffer in
            var done=0
            while done<count {
                let offset=(at+done)%bytes
                let n=pread(file.fileDescriptor,buffer.baseAddress!+done,min(count-done,bytes-offset),off_t(offset))
                if n<0 && errno==EINTR {continue}
                guard n>0 else {throw invalid}
                done+=n
            }
        }
        return data
    }

    // Addresses are derived independently of the driver. Index zero is
    // a second view of the trigger block, never part of the stored length.
    static func ticket(_ ordinal:Int,_ index:Int)->UInt64 {UInt64(ordinal)<<32 | UInt64(index)}

    struct Audit {
        let arm:LiveRefFrame
        let size:Geometry
        var pages:Int {size.pages}
        var bytes:Int {size.bytes}
        let epoch:Int,witness:Int,rotation:Int
        let trigger:Double
        var next=0,covered=0,maximumUS=0
        var matched=false
        private var witnessData=Data(),tail=Data()
        init(_ arm:LiveRefFrame,epoch:Int,legacy:Bool=false)throws {
            let points=arm.settings.residentPoints,bytes=points*4
            size=try Geometry(points)
            guard let t=arm.timing,arm.settings.isDeepArm,arm.header.count==34,
                  arm.header[0]==UInt64(PXIeDeepVersion)<<32 | UInt64(PXIeDeepSignature),
                  arm.header[3]==UInt64(points/2),arm.header[32]>=UInt64(bytes),
                  arm.header[32]%64==0,let written=Int(exactly:arm.header[32]),
                  arm.header[33]==UInt64(t.referenceGroup),arm.bytes.isEmpty,
                  arm.scales.count==2,arm.tableSHA256?.utf8.count==64,epoch>=0,
                  arm.rolling==nil || arm.rolling?.epoch==epoch else {throw invalid}
            self.arm=arm
            self.epoch=epoch
            let extra=legacy ? 0:lineRemainder(written)
            rotation=(written%bytes+extra)%bytes
            witness=(t.referenceGroup%(points/2))/16*128
            let reported=Double((t.referenceGroup-(written-bytes)/8)*2)+2*t.groupFraction
            guard abs(reported-Double(arm.settings.residentBefore))<=132 else {throw invalid}
            trigger=reported-Double(extra/4)
        }
        private func check(_ h:[UInt64],index:Int,at:Int,skip:Int)throws {
            func pair(_ a:Int,_ b:Int)->UInt64 {UInt64(a) | UInt64(b)<<32}
            guard h.count==16,h[0]==arm.header[0],h[1]==arm.settings.id.registryID,
                  h[2]==ticket(arm.ordinal,index),h[3]==pair(at,skip),h[4]==arm.header[32],
                  h[5]==arm.header[33],h[6]==arm.reference,h[7]==pair(covered,next),
                  h[8]==pair(witness,matched ? 1:0),h[9]==pair(maximumUS,epoch),
                  h[10]==pair(bytes,pages),h[11]==pair(window,PXIeDeepHeaderWords),
                  h[12...15].allSatisfy({$0==0}) else {throw invalid}
        }
        mutating func append(_ reply:[UInt64],page:Data)throws->Data {
            let index=next,head=PXIeDeepHeaderWords*8
            guard index<=pages,page.count==head+window else {throw invalid}
            let words=FullAnalogAudit.words(page,0,PXIeDeepHeaderWords)
            let at=size.seek(index,witness:witness),skip=index==0 ? 0:covered-at
            guard words.prefix(16).elementsEqual(reply),at%128==0,at>=0,at<=bytes-window,
                  index<=1 ? skip==0:(PXIeStreamOverlap..<window).contains(skip) else {throw invalid}
            let data=page.subdata(in:head..<page.count)
            let us=try DMAWave.checkDeep(data,card:"A",id:"0x"+String(arm.settings.id.registryID,radix:16),
                link:Array(words[32..<48]),details:Array(words[16..<32]),offset:at)
            maximumUS=max(maximumUS,us)
            if index==0 {
                guard witness>=at,witness+128<=at+window else {throw invalid}
                witnessData=data.subdata(in:(witness-at)..<(witness-at+128))
            } else {
                guard tail.suffix(skip).elementsEqual(data.prefix(skip)) else {throw invalid}
                if witness>=covered && witness<at+window {
                    guard !matched,witness+128<=at+window,
                        data[(witness-at)..<(witness-at+128)].elementsEqual(witnessData) else {throw invalid}
                    matched=true
                }
                tail=data
                covered=at+window
            }
            next+=1
            try check(reply,index:index,at:at,skip:skip)
            return index==0 ? Data():data.dropFirst(skip)
        }
        func commit(_ reply:[UInt64])throws {
            guard next==pages+1,covered==bytes,matched,maximumUS>0 else {throw invalid}
            try check(reply,index:next,at:0,skip:0)
        }
    }
    /// Compare two independent hashes for the regions on opposite sides of
    /// the wrap. A normal file read then sees time increasing from byte zero.
    struct Writer {
        private(set) var samples:Data
        let rotation:Int,bytes:Int
        private var count=0
        private var early=SHA256(),late=SHA256()
        init(rotation:Int,bytes:Int) throws {
            guard rotation>=0,rotation<bytes,rotation%128==0 else {throw invalid}
            self.bytes=bytes
            self.rotation=rotation
            samples=Data(count:bytes)
        }
        mutating func write(_ data:Data)throws {
            guard data.count<=bytes-count,data.count%8==0 else {throw invalid}
            let first=min(data.count,max(0,rotation-count))
            if first>0 {
                let end=data.prefix(first)
                late.update(data:end)
                let offset=bytes-rotation+count
                samples.replaceSubrange(offset..<(offset+first),with:end)
            }
            if first<data.count {
                let start=data.dropFirst(first)
                early.update(data:start)
                let offset=count+first-rotation
                samples.replaceSubrange(offset..<(offset+start.count),with:start)
            }
            count+=data.count
        }
        mutating func finish()throws -> (SHA256.Digest,SHA256.Digest) {
            guard count==bytes else {throw invalid}
            return (early.finalize(),late.finalize())
        }
    }
    static func envelope(_ data:Data,into bins:inout [Bin],_ tiles:inout [PXIeRollingTile],width:Int,divider:Int=1)throws {
        let size=detail*4
        guard data.count%size==0,width>0,detail%width==0 else {throw invalid}
        var row=[PXIeRollingTile](repeating:.init(),count:detail/width)
        for at in stride(from:data.startIndex,to:data.endIndex,by:size) {
            let part=data[at..<(at+size)]
            let bits=part.withUnsafeBytes {raw in
                PXIeDeepEnvelope(raw.baseAddress!.assumingMemoryBound(to:Int16.self),&row,
                                 UInt32(detail/width),UInt32(width),divider>1)
            }
            guard bits&63==0 else {throw invalid}
            var all=row[0]
            for tile in row {all.include(tile)}
            bins.append(Bin(lo0:all.lo0,hi0:all.hi0,lo1:all.lo1,hi1:all.hi1,digest:SHA256.hash(data:part)))
            tiles.append(contentsOf:row)
        }
    }
    static func verify(bytes:Int,read:(Int,Int)throws->Data,rotation:Int,expected:(SHA256.Digest,SHA256.Digest),leadingBytes:Int=0,divider:Int=1,
                       cancelled:()->Bool,progress:(Progress)->Void)throws->(String,[String],[Bin],[PXIeRollingTile]) {
        guard [0,64].contains(leadingBytes) else {throw invalid}
        var full=SHA256(),early=SHA256(),late=SHA256(),part=SHA256()
        var hashes=[String](),result=[Bin](),tiles=[PXIeRollingTile]()
        let bins=bytes/(detail*4),width=tileWidth(bytes/4)
        result.reserveCapacity(bins)
        tiles.reserveCapacity(bytes/4/width)
        let chunk=min(bytes/8,4*1024*1024)
        var prefix=Data(),tail=Data()
        for at in stride(from:0,to:bytes,by:chunk) {
            if cancelled() {throw CancellationError()}
            let data=try read(at,chunk)
            guard data.count==chunk else {throw invalid}
            if leadingBytes==0 {
                if chunk<detail*4 {
                    tail.append(data)
                    if tail.count==detail*4 {try envelope(tail,into:&result,&tiles,width:width,divider:divider);tail=Data()}
                } else {try envelope(data,into:&result,&tiles,width:width,divider:divider)}
            } else {
                // Hash the original file below. Join partial preview bins
                // across chunk boundaries and wrap the first tick to EOF.
                if at==0 {prefix=data.prefix(leadingBytes)}
                else {
                    tail.append(data.prefix(leadingBytes))
                    try envelope(tail,into:&result,&tiles,width:width)
                }
                let end=chunk-detail*4+leadingBytes
                try envelope(data[leadingBytes..<end],into:&result,&tiles,width:width)
                tail=Data(data[end...])
                if at+chunk==bytes {tail.append(prefix);try envelope(tail,into:&result,&tiles,width:width)}
            }
            full.update(data:data)
            part.update(data:data)
            let split=min(chunk,max(0,bytes-rotation-at))
            if split>0 {early.update(data:data.prefix(split))}
            if split<chunk {late.update(data:data.dropFirst(split))}
            if (at+chunk)%(bytes/8)==0 {hashes.append(hex(part.finalize()));part=SHA256()}
            if (at+chunk)%(chunk*8)==0 {progress(.checking(Double(at+chunk)/Double(bytes)))}
        }
        // Reject mirrored banks and shorter repeating apertures even if
        // every individual page was a well-formed, correctly aligned DMA.
        guard early.finalize()==expected.0,late.finalize()==expected.1,
              result.count==bins,tiles.count*width==bytes/4,Set(hashes).count==8 else {throw invalid}
        return (hex(full.finalize()),hashes,result,tiles)
    }

    /// The order of the two inputs inside each eight-byte group.
    static func layout(_ divider:Int)->String {
        "chronological int16 LE, signed 10-bit << 6, "+(divider==1 ? "CH0[n,n+1] CH1[n,n+1]":"CH0[n] CH1[n] CH0[n+1] CH1[n+1]")
    }
    /// Nominal rate, rounded to a whole hertz.
    static func sampleRate(_ divider:Int)->Int {(5_000_000_000+divider)/(2*divider)}

    /// Reopening never arms a device or substitutes today's calibration.
    /// Check the saved table, ordinal, timing and every receipt as at capture.
    static func reopen(_ directory:URL,port:Int,cancelled:()->Bool,
                       progress:(Progress)->Void)throws->Capture {
        func regular(_ name:String)throws->URL {
            let url=directory.appendingPathComponent(name)
            let info=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
            guard info.isRegularFile==true,info.isSymbolicLink != true else {throw invalid}
            return url
        }
        func read(_ name:String,limit:Int)throws->Data {
            let file=try FileHandle(forReadingFrom:regular(name))
            defer {try? file.close()}
            let count=try file.seekToEnd()
            guard count>0,count<=limit else {throw invalid}
            try file.seek(toOffset:0)
            guard let data=try file.read(upToCount:Int(count)),data.count==count else {throw invalid}
            return data
        }
        if cancelled() {throw CancellationError()}
        let json=JSONDecoder()
        json.dateDecodingStrategy = .iso8601
        let info=try json.decode(Evidence.self,from:read("evidence.json",limit:128*1024))
        let metadata=try read("capture.json",limit:32*1024)
        let m=try json.decode(Manifest.self,from:metadata)
        let geometry=try Geometry(m.pointsPerChannel)
        let pages=geometry.pages,bytes=geometry.bytes
        let head=PXIeDeepHeaderWords*8,size=(pages+1)*head
        let log=try read("dma.u64le",limit:size)
        guard log.count==size,hex(SHA256.hash(data:log))==info.logSHA256,
              hex(SHA256.hash(data:metadata))==info.manifestSHA256 else {throw invalid}
        let legacy=m.format==legacyFormat,divider=m.divider ?? 1
        guard let position=m.position,m.binding.valid,m.arm.count==34,
              m.rawBytes==bytes,m.layout==layout(divider),m.sampleRateHz==sampleRate(divider),(!legacy || geometry.points==points),
              m.pageCount==pages,m.overlapChecks==pages-1,
              (1..<Int(UInt32.max)).contains(m.ordinal),(0...1).contains(m.input),
              (-100...100).contains(m.levelSteps),let width=InputHysteresis(rawValue:m.hysteresis),
              info.correction?.valid != false,info.correction?.exactStep==nil,
              let base=TomicProfile(info.table,card:info.table.card,
                registryID:"0x"+String(m.binding.registryID,radix:16),use:.fastArchive(fixture:false)),
              let p=base.forTest(1000,bandMHz:20),p.sha256==m.calibrationSHA256 else {throw invalid}
        guard m.binding.port==port else {throw ScopeError("Select the original module port to view this Buffer record.")}
        var s=LiveRefSettings(id:m.binding,input:m.input,rising:m.rising,steps:m.levelSteps,
            points:16384,hold:true,batch:true,correction:info.correction,hysteresis:width)
        s.position=position
        s.residentPoints=geometry.points
        s.io.divider=divider
        guard s.isDeepArm else {throw invalid}
        let decoder=try LiveRefDecoder(s,profile:p,binding:m.binding.serviceID,rolling:m.rolling)
        let page=m.arm.withUnsafeBytes {Data($0)}
        let arm=try decoder.deepArm(Array(m.arm.prefix(16)),page,ordinal:m.ordinal,prior:m.arm[14],stopRequested:false)
        let epoch=Int(FullAnalogAudit.words(log,0,16)[9]>>32)
        var audit=try Audit(arm,epoch:epoch,legacy:legacy)
        guard arm.hit,arm.rolling==m.rolling,arm.activeMV==m.activeMV,arm.rearmMV==m.rearmMV,arm.scales==m.scales,
              audit.trigger==m.triggerSample,audit.rotation==m.physicalStartByte,audit.witness==m.witnessByte
        else {throw invalid}

        // Reconstruct each physical window from the chronological file.
        // This is a bounded second pass, including the split at byte zero.
        let raw=try regular("samples.i16le")
        let file=try FileHandle(forReadingFrom:raw)
        defer {try? file.close()}
        guard try file.seekToEnd()==UInt64(bytes) else {throw invalid}
        var first=SHA256(),last=SHA256()
        for i in 0...pages {
            if cancelled() {throw CancellationError()}
            try autoreleasepool {
                let at=(geometry.seek(i,witness:audit.witness)+bytes-audit.rotation)%bytes
                var block=log.subdata(in:(i*head)..<((i+1)*head))
                block.append(try readCircular(file,at:at,count:window,bytes:bytes))
                let offset=audit.covered
                let data=try audit.append(FullAnalogAudit.words(block,0,16),page:block)
                let split=min(data.count,max(0,audit.rotation-offset))
                if split>0 {last.update(data:data.prefix(split))}
                if split<data.count {first.update(data:data.dropFirst(split))}
            }
            if i%32==0 {progress(.checking(Double(audit.covered)/Double(bytes)/2))}
        }
        try audit.commit(info.commit)
        guard audit.maximumUS==m.maxMasterUS else {throw invalid}
        let expected=(first.finalize(),last.finalize())
        let (hash,blocks,overview,tiles)=try verify(bytes:bytes,read:{offset,n in
            try file.seek(toOffset:UInt64(offset))
            guard let data=try file.read(upToCount:n) else {throw invalid}
            return data
        },rotation:audit.rotation,expected:expected,leadingBytes:m.leadingBytes,divider:divider,
                                             cancelled:cancelled) {step in
            if case .checking(let n)=step {progress(.checking((1+n)/2))}
        }
        guard hash==m.sha256,blocks==m.blockSHA256 else {throw invalid}
        if cancelled() {throw CancellationError()}
        return Capture(storage:.archive(directory),receipt:m,envelope:overview,tiles:tiles,arm:arm)
    }

    static func collect(_ arm:LiveRefFrame,table:CalibrationReport,epoch:Int,cancelled:()->Bool,
                     progress:(Progress)->Void,read:(UInt64)throws->([UInt64],Data),
                     commit:(UInt64)throws->[UInt64])throws->Capture {
        guard table.verified,table.sha256==arm.tableSHA256,
              table.registryID=="0x"+String(arm.settings.id.registryID,radix:16) else {throw invalid}
        var audit=try Audit(arm,epoch:epoch)
        let pages=audit.pages,bytes=audit.bytes,points=audit.size.points
        let id=arm.settings.id
        var writer=try Writer(rotation:audit.rotation,bytes:bytes)
        var log=Data()
        log.reserveCapacity((pages+1)*PXIeDeepHeaderWords*8)
        progress(.reading(0))
        for i in 0...pages {
            if cancelled() {throw CancellationError()}
            try autoreleasepool {
                let (reply,page)=try read(ticket(arm.ordinal,i))
                let data=try audit.append(reply,page:page)
                try writer.write(data)
                log.append(page.prefix(PXIeDeepHeaderWords*8))
            }
            if i%32==0 || i==pages {progress(.reading(Double(audit.covered)/Double(bytes)))}
        }
        if cancelled() {throw CancellationError()}
        let proof=try commit(ticket(arm.ordinal,pages+1))
        try audit.commit(proof)
        let expected=try writer.finish()
        progress(.checking(0))
        let (hash,blocks,overview,tiles)=try verify(bytes:bytes,read:{at,n in
            writer.samples.subdata(in:at..<(at+n))
        },rotation:audit.rotation,expected:expected,divider:arm.settings.io.divider,
                                               cancelled:cancelled,progress:progress)
        let s=arm.settings
        let divider=s.io.divider
        let kind=s.position != 500 ? placedFormat:divider==1 ? format:dividedFormat
        let manifest=Manifest(format:kind,created:Date(),binding:id,
            sampleRateHz:sampleRate(divider),pointsPerChannel:points,rawBytes:bytes,
            divider:divider==1 ? nil:divider,layout:layout(divider),
            input:s.input,rising:s.rising,levelSteps:s.steps,hysteresis:s.hysteresis.rawValue,
            ordinal:arm.ordinal,pretriggerPercent:Double(s.position)/10,triggerSample:audit.trigger,
            activeMV:arm.activeMV,rearmMV:arm.rearmMV,calibrationSHA256:arm.tableSHA256 ?? "",
            scales:arm.scales,arm:arm.header,rolling:arm.rolling,physicalStartByte:audit.rotation,
            pageCount:pages,overlapChecks:pages-1,witnessByte:audit.witness,
            maxMasterUS:audit.maximumUS,sha256:hash,blockSHA256:blocks)
        let json=JSONEncoder()
        json.outputFormatting=[.prettyPrinted,.sortedKeys]
        json.dateEncodingStrategy = .iso8601
        let metadata=try json.encode(manifest)
        let evidence=Evidence(manifestSHA256:hex(SHA256.hash(data:metadata)),logSHA256:hex(SHA256.hash(data:log)),
                              table:table,correction:s.correction,commit:proof)
        if cancelled() {throw CancellationError()}
        return Capture(storage:.memory(samples:writer.samples,log:log,manifest:metadata,evidence:try json.encode(evidence)),
                       receipt:manifest,envelope:overview,tiles:tiles,arm:arm)
    }
}

extension PXIeRollingTile {
    mutating func include(_ next:Self) {
        lo0=min(lo0,next.lo0);hi0=max(hi0,next.hi0)
        lo1=min(lo1,next.lo1);hi1=max(hi1,next.hi1)
    }
    /// Append the following interval. Keep the first sample of this one.
    mutating func merge(_ next:Self) {
        include(next)
        sum0+=next.sum0;sum1+=next.sum1
        squares0+=next.squares0;squares1+=next.squares1
    }
}
