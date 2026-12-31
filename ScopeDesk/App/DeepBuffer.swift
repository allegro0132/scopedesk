import Foundation
import CryptoKit

/// One sealed record, two signed, left-aligned 10-bit ADC samples per input
/// per group. Keep raw codes in RAM and decode only the visible detail window.
enum DeepBuffer {
    static let bytes=PXIeDeepGroups*8,points=PXIeDeepGroups*2,detail=65536
    static let pages=PXIeDeepPages,window=PXIeBulkWindowBytes
    static let bins=points/detail
    static let sizes=(18...29).map {1 << $0}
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
    // STOP counts 64-byte ticks. DRAM commits a whole 128-byte line even
    // when the last tick is odd. The oldest sample follows the final line.
    static func lineRemainder(_ at:Int)->Int {(128-at%128)%128}
    static var invalid:ScopeError {ScopeError("Deep Buffer record, DMA sequence or checksum mismatch")}
    enum Progress:Sendable,Equatable {
        case armed,reading(Int),checking(Int)
    }
    struct Manifest:Codable,Sendable {
        let format:String
        let created:Date
        let binding:FleetBinding
        let sampleRateHz,pointsPerChannel,rawBytes:Int
        let layout:String
        let input:Int,rising:Bool,levelSteps:Int,hysteresis:Int
        let ordinal:Int
        let pretriggerPercent:Int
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
        var triggerStart:Int {max(0,min(points-detail,Int(triggerSample)/2*2-detail/2))}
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
        func frame(first:Int)throws->LiveRefFrame {
            guard first>=0,first<=points-detail,first%2==0,let timing=arm.timing else {throw invalid}
            // A file can be replaced after verification. Check just the
            // one or two aligned bins needed to display an arbitrary slice.
            let width=detail*4,bin=first/detail,offset=first*4%width
            let length=offset==0 ? width:width*2
            guard envelope.count==points/detail else {throw invalid}
            let region:Data
            switch storage {
            case .memory(let samples,_,_,_):
                region=samples.subdata(in:bin*width..<(bin*width+length))
            case .archive(let dir):
                let file=try FileHandle(forReadingFrom:dir.appendingPathComponent("samples.i16le"))
                defer {try? file.close()}
                guard try file.seekToEnd()==UInt64(bytes) else {throw invalid}
                region=try readCircular(file,at:bin*width+receipt.leadingBytes,count:length,bytes:bytes)
            }
            for i in 0..<(length/width) {
                let start=i*width
                guard SHA256.hash(data:region[start..<(start+width)])==envelope[bin+i].digest else {throw invalid}
            }
            let data=region.subdata(in:offset..<(offset+width))
            let s=arm.settings
            var setup=LiveRefSettings(id:s.id,input:s.input,rising:s.rising,steps:s.steps,points:detail,
                hold:true,batch:true,correction:s.correction,quarter:2,hysteresis:s.hysteresis)
            setup.residentPoints=points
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

    private static func readCircular(_ file:FileHandle,at:Int,count:Int,bytes:Int)throws->Data {
        guard (0..<bytes).contains(at),(1...bytes).contains(count) else {throw invalid}
        let n=min(count,bytes-at)
        try file.seek(toOffset:UInt64(at))
        guard var data=try file.read(upToCount:n),data.count==n else {throw invalid}
        if n<count {
            try file.seek(toOffset:0)
            guard let rest=try file.read(upToCount:count-n),rest.count==count-n else {throw invalid}
            data.append(rest)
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
            guard abs(reported-Double(points/2))<=132 else {throw invalid}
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
    static func envelope(_ data:Data,into bins:inout [Bin])throws {
        guard data.count%(detail*4)==0 else {throw invalid}
        try data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            let samples=raw.bindMemory(to:Int16.self)
            var lowBits:Int16=0
            for start in stride(from:0,to:samples.count,by:detail*2) {
                var lo0=Int16.max,hi0=Int16.min,lo1=Int16.max,hi1=Int16.min
                for k in stride(from:start,to:start+detail*2,by:4) {
                    let a=samples[k],b=samples[k+1],c=samples[k+2],d=samples[k+3]
                    lowBits |= a | b | c | d
                    lo0=min(lo0,min(a,b));hi0=max(hi0,max(a,b))
                    lo1=min(lo1,min(c,d));hi1=max(hi1,max(c,d))
                }
                let a=data.startIndex+start*2
                let digest=SHA256.hash(data:data[a..<(a+detail*4)])
                bins.append(Bin(lo0:lo0>>6,hi0:hi0>>6,lo1:lo1>>6,hi1:hi1>>6,digest:digest))
            }
            guard lowBits&63==0 else {throw invalid}
        }
    }
    static func verify(bytes:Int,read:(Int,Int)throws->Data,rotation:Int,expected:(SHA256.Digest,SHA256.Digest),leadingBytes:Int=0,
                       cancelled:()->Bool,progress:(Progress)->Void)throws->(String,[String],[Bin]) {
        guard [0,64].contains(leadingBytes) else {throw invalid}
        var full=SHA256(),early=SHA256(),late=SHA256(),part=SHA256()
        var hashes=[String](),result=[Bin]()
        let bins=bytes/(detail*4)
        result.reserveCapacity(bins)
        let chunk=min(bytes/8,4*1024*1024)
        var prefix=Data(),tail=Data()
        for at in stride(from:0,to:bytes,by:chunk) {
            if cancelled() {throw CancellationError()}
            let data=try read(at,chunk)
            guard data.count==chunk else {throw invalid}
            if leadingBytes==0 {
                if chunk<detail*4 {
                    tail.append(data)
                    if tail.count==detail*4 {try envelope(tail,into:&result);tail=Data()}
                } else {try envelope(data,into:&result)}
            } else {
                // Hash the original file below. Join partial preview bins
                // across chunk boundaries and wrap the first tick to EOF.
                if at==0 {prefix=data.prefix(leadingBytes)}
                else {
                    tail.append(data.prefix(leadingBytes))
                    try envelope(tail,into:&result)
                }
                let end=chunk-detail*4+leadingBytes
                try envelope(data[leadingBytes..<end],into:&result)
                tail=Data(data[end...])
                if at+chunk==bytes {tail.append(prefix);try envelope(tail,into:&result)}
            }
            full.update(data:data)
            part.update(data:data)
            let split=min(chunk,max(0,bytes-rotation-at))
            if split>0 {early.update(data:data.prefix(split))}
            if split<chunk {late.update(data:data.dropFirst(split))}
            if (at+chunk)%(bytes/8)==0 {hashes.append(hex(part.finalize()));part=SHA256()}
            if (at+chunk)%(chunk*8)==0 {progress(.checking(at+chunk))}
        }
        // Reject mirrored banks and shorter repeating apertures even if
        // every individual page was a well-formed, correctly aligned DMA.
        guard early.finalize()==expected.0,late.finalize()==expected.1,
              result.count==bins,Set(hashes).count==8 else {throw invalid}
        return (hex(full.finalize()),hashes,result)
    }

    static let layout="chronological int16 LE, signed 10-bit << 6, CH0[n,n+1] CH1[n,n+1]"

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
        let legacy=m.format==legacyFormat
        guard (legacy && m.rolling==nil) || m.format==format,m.binding.valid,m.arm.count==34,
              m.rawBytes==bytes,m.layout==layout,m.sampleRateHz==2500000000,(!legacy || geometry.points==points),
              m.pretriggerPercent==50,m.pageCount==pages,m.overlapChecks==pages-1,
              (1..<Int(UInt32.max)).contains(m.ordinal),(0...1).contains(m.input),
              (-100...100).contains(m.levelSteps),let width=InputHysteresis(rawValue:m.hysteresis),
              info.correction?.valid != false,info.correction?.exactStep==nil,
              let base=TomicProfile(info.table,card:info.table.card,
                registryID:"0x"+String(m.binding.registryID,radix:16),use:.fastArchive(fixture:false)),
              let p=base.forTest(1000,bandMHz:20),p.sha256==m.calibrationSHA256 else {throw invalid}
        guard m.binding.port==port else {throw ScopeError("Select the original module port to view this Buffer record.")}
        var s=LiveRefSettings(id:m.binding,input:m.input,rising:m.rising,steps:m.levelSteps,
            points:16384,hold:true,batch:true,correction:info.correction,quarter:2,hysteresis:width)
        s.residentPoints=geometry.points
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
            if i%32==0 {progress(.checking(audit.covered/2))}
        }
        try audit.commit(info.commit)
        guard audit.maximumUS==m.maxMasterUS else {throw invalid}
        let expected=(first.finalize(),last.finalize())
        let (hash,blocks,overview)=try verify(bytes:bytes,read:{offset,n in
            try file.seek(toOffset:UInt64(offset))
            guard let data=try file.read(upToCount:n) else {throw invalid}
            return data
        },rotation:audit.rotation,expected:expected,leadingBytes:m.leadingBytes,
                                             cancelled:cancelled) {step in
            if case .checking(let n)=step {progress(.checking((bytes+n)/2))}
        }
        guard hash==m.sha256,blocks==m.blockSHA256 else {throw invalid}
        if cancelled() {throw CancellationError()}
        return Capture(storage:.archive(directory),receipt:m,envelope:overview,arm:arm)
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
            if i%32==0 || i==pages {progress(.reading(audit.covered))}
        }
        if cancelled() {throw CancellationError()}
        let proof=try commit(ticket(arm.ordinal,pages+1))
        try audit.commit(proof)
        let expected=try writer.finish()
        progress(.checking(0))
        let (hash,blocks,overview)=try verify(bytes:bytes,read:{at,n in
            writer.samples.subdata(in:at..<(at+n))
        },rotation:audit.rotation,expected:expected,
                                               cancelled:cancelled,progress:progress)
        let s=arm.settings
        let manifest=Manifest(format:format,created:Date(),binding:id,
            sampleRateHz:2500000000,pointsPerChannel:points,rawBytes:bytes,
            layout:layout,
            input:s.input,rising:s.rising,levelSteps:s.steps,hysteresis:s.hysteresis.rawValue,
            ordinal:arm.ordinal,pretriggerPercent:50,triggerSample:audit.trigger,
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
                       receipt:manifest,envelope:overview,arm:arm)
    }
}
