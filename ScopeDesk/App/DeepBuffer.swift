import Foundation
import CryptoKit

/// Read-only support for ScopeDesk.DeepBuffer.1 through .4 folders made
/// before the multi-record depth extension. No request or driver connection
/// is available here. The same window renderer serves old files and new runs.
enum DeepBuffer {
    static let bytes=PXIeDeepGroups*8,points=PXIeDeepGroups*2,detail=RecordStorage.detail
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
    static let legacyFormat="ScopeDesk.DeepBuffer.1",format="ScopeDesk.DeepBuffer.2"
    // Records below 2.5 GS/s. Their two inputs are interleaved in another
    // order, so an application that only knows version 2 must refuse them.
    static let dividedFormat="ScopeDesk.DeepBuffer.3"
    // Any rate, with the trigger away from the middle. An application that
    // expects it there must refuse these records as well.
    static let placedFormat="ScopeDesk.DeepBuffer.4"
    // STOP counts 64-byte ticks. DRAM commits a whole 128-byte line even
    // when the last tick is odd. The oldest sample follows the final line.
    static func lineRemainder(_ at:Int)->Int {(128-at%128)%128}
    static var invalid:ScopeError {ScopeError("Deep Buffer record, DMA sequence or checksum mismatch")}
    enum Progress:Sendable,Equatable {case reading(Double),checking(Double)}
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
    struct Evidence:Codable {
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
            if (at+chunk)%(bytes/8)==0 {hashes.append(RecordStorage.hex(part.finalize()));part=SHA256()}
            if (at+chunk)%(chunk*8)==0 {progress(.checking(Double(at+chunk)/Double(bytes)))}
        }
        // Reject mirrored banks and shorter repeating apertures even if
        // every individual page was a well-formed, correctly aligned DMA.
        guard early.finalize()==expected.0,late.finalize()==expected.1,
              result.count==bins,tiles.count*width==bytes/4,Set(hashes).count==8 else {throw invalid}
        return (RecordStorage.hex(full.finalize()),hashes,result,tiles)
    }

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
        guard log.count==size,RecordStorage.hex(SHA256.hash(data:log))==info.logSHA256,
              RecordStorage.hex(SHA256.hash(data:metadata))==info.manifestSHA256 else {throw invalid}
        let legacy=m.format==legacyFormat,divider=m.divider ?? 1
        guard let position=m.position,m.binding.valid,m.arm.count==34,
              m.rawBytes==bytes,m.layout==RecordStorage.layout(divider),m.sampleRateHz==RecordStorage.sampleRate(divider),(!legacy || geometry.points==points),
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
