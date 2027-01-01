import Foundation
import CryptoKit

/// Test data only. Rebuild old archive folders from the frozen build 412
/// receipts and a deterministic sample generator. No instrument is involved.
extension DeepBuffer {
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
            sampleRateHz:RecordStorage.sampleRate(divider),pointsPerChannel:points,rawBytes:bytes,
            divider:divider==1 ? nil:divider,layout:RecordStorage.layout(divider),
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
        let evidence=Evidence(manifestSHA256:RecordStorage.hex(SHA256.hash(data:metadata)),logSHA256:RecordStorage.hex(SHA256.hash(data:log)),
                              table:table,correction:s.correction,commit:proof)
        if cancelled() {throw CancellationError()}
        return Capture(storage:.memory(samples:writer.samples,log:log,manifest:metadata,evidence:try json.encode(evidence)),
                       receipt:manifest,envelope:overview,tiles:tiles,arm:arm)
    }
}

extension DeepBuffer.Capture {
    /// Only explicit exports create files. Publish the complete folder atomically.
    func save(in root:URL)throws->URL {
        guard case let .memory(samples,log,manifest,evidence)=storage else {throw DeepBuffer.invalid}
        try RecordStorage.prepare(at:root,bytes:bytes)
        let tag=UUID().uuidString
        let tmp=root.appendingPathComponent(".partial-\(tag)",isDirectory:true)
        let target=root.appendingPathComponent("Buffer-\(arm.settings.id.label)-\(arm.ordinal)-\(tag.prefix(8))",isDirectory:true)
        let fs=FileManager.default
        try fs.createDirectory(at:tmp,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        do {
            let raw=tmp.appendingPathComponent("samples.i16le")
            guard fs.createFile(atPath:raw.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw DeepBuffer.invalid}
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
}
