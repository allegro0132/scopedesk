import Foundation
import CryptoKit
import Darwin

/// An interchange format for the receive queue. Blocks contain planar
/// signed little-endian samples. No scaling is inferred from the range.
struct CaptureHeader: Codable, Equatable {
    enum Origin: String, Codable { case digitizer, fixture }
    struct Scale: Codable, Equatable {
        let gain: Double
        let offset: Double
    }
    let origin: Origin
    let settings: ScopeSettings
    let epoch: CaptureEpoch
    let rateHz: Double
    let scales: [String:Scale]?

    func validate() throws -> AcquisitionPlan {
        let plan = try settings.plan()
        guard rateHz.isFinite, rateHz > 0, rateHz == plan.candidateRateHz else {
            throw ScopeError("The sample clock does not match the record settings.")
        }
        if let scales {
            guard Set(scales.keys)==Set(settings.enabled),
                  scales.values.allSatisfy({$0.gain.isFinite && $0.gain != 0 && $0.offset.isFinite}) else {
                throw ScopeError("Invalid capture calibration factors.")
            }
        }
        return plan
    }
}

/// Raw ticks are preserved for both boards. No conversion using host time.
struct CaptureTrigger: Encodable {
    let record: Int
    let ticks: [String:UInt64]
    let correctedSkewTicks: UInt64?

    fileprivate init(_ block: CaptureBlock, epoch: CaptureEpoch) {
        record=block.record+1
        ticks=block.events
        if let a=ticks["A"], let b=ticks["B"], let x=epoch.correctedTick(a,board:"A"),
           let y=epoch.correctedTick(b,board:"B") {
            correctedSkewTicks=max(x,y)-min(x,y)
        } else {
            correctedSkewTicks=nil
        }
    }
}

struct CaptureSummary: Encodable {
    let header: CaptureHeader
    let blocks: UInt64
    let payloadBytes: UInt64
    let samplesPerChannel: UInt64
    let records: Int
    let sha256: String
    let selectedTrigger: CaptureTrigger?

    fileprivate init(_ header: CaptureHeader, queue: CaptureQueue, digest: SHA256.Digest, trigger: CaptureTrigger? = nil) {
        selectedTrigger=trigger
        self.header = header
        blocks = queue.consumed
        payloadBytes = queue.payloadBytes
        samplesPerChannel = queue.payloadBytes / UInt64(2 * header.settings.enabled.count)
        records = queue.recordsCompleted
        sha256 = digest.map { String(format:"%02x",$0) }.joined()
    }
}

private enum CaptureFormat {
    static let magic = Data([0x50,0x58,0x49,0x45,0x35,0x31,0x36,1])
    static let maxHeader = 65536
    // sequence / record / offset / points / last / A tick / B tick
    static let fields = 7
    static func bytes(_ value: UInt64) -> Data {
        var x=value.littleEndian
        return withUnsafeBytes(of:&x) { Data($0) }
    }
    static func number(_ data: Data, _ i: Int = 0) -> UInt64 {
        data.withUnsafeBytes { UInt64(littleEndian:$0.loadUnaligned(fromByteOffset:i*8,as:UInt64.self)) }
    }
    static func metadata(_ block: CaptureBlock) -> Data {
        let numbers: [UInt64] = [block.sequence,UInt64(block.record),block.offset,UInt64(block.points),
                                block.end ? 1 : 0,block.events["A"] ?? 0,block.events["B"] ?? 0]
        var out = Data()
        for n in numbers { out.append(bytes(n)) }
        return out
    }
}

/// The owner serializes delivery and commits a slot only after all its board
/// payloads have been written. A complete archive becomes visible atomically.
final class CaptureWriter {
    private let destination: URL
    let partial: URL
    private var output: FileHandle?
    private let header: CaptureHeader
    private let boards: [String]
    private var hash = SHA256()
    private(set) var queue: CaptureQueue

    init(_ to: URL, header: CaptureHeader) throws {
        let plan=try header.validate()
        self.header=header
        queue=try CaptureQueue(plan:plan,epoch:header.epoch)
        boards=plan.synchronization.armOrder.sorted()
        let metadata=try json(header)
        guard to.isFileURL, !FileManager.default.fileExists(atPath:to.path),
              metadata.count <= CaptureFormat.maxHeader else {
            throw ScopeError("The recording already exists or its path or header is invalid.")
        }
        destination=to
        partial=to.appendingPathExtension(UUID().uuidString + ".partial")
        let fd=Darwin.open(partial.path, O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC, 0o600)
        guard fd>=0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        output=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        do {
            try append(CaptureFormat.magic)
            try append(CaptureFormat.bytes(UInt64(metadata.count)))
            try append(metadata)
        } catch {
            closePartial()
            throw error
        }
    }
    private func append(_ data: Data) throws {
        guard let output else { throw ScopeError("The recording file is closed.") }
        try output.write(contentsOf:data)
        hash.update(data:data)
    }
    private func closePartial() {
        try? output?.close()
        output=nil
    }

    func receive(_ part: CapturePart) throws {
        guard output != nil else { throw ScopeError("This recording has stopped.") }
        do {
            try queue.accept(part)
            while let block=try queue.take() {
                try append(CaptureFormat.metadata(block))
                for board in boards {
                    guard let data=block.parts[board] else { throw ScopeError("Board data is missing from the write.") }
                    try append(data)
                }
                try queue.commit(block.sequence)
            }
        } catch {
            queue.abort(error.localizedDescription)
            closePartial()
            throw error
        }
    }

    func finish() throws -> CaptureSummary {
        guard let handle=output else { throw ScopeError("The recording file is closed.") }
        do {
            try queue.finish()
            let digest=hash.finalize()
            try handle.write(contentsOf:Data(digest))
            try handle.synchronize()
            try handle.close()
            output=nil
            // On macOS RENAME_EXCL handles a competing creator, even a symlink.
            if renamex_np(partial.path,destination.path,UInt32(RENAME_EXCL)) != 0 {
                throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
            }
            return CaptureSummary(header,queue:queue,digest:digest)
        } catch {
            queue.abort(error.localizedDescription)
            closePartial()
            throw error
        }
    }
}

struct CaptureCodes {
    let summary: CaptureSummary
    let first: UInt64
    let samples: [String:[Int16]]

    func calibrated() throws -> Waveform {
        guard let scales=summary.header.scales else {
            throw ScopeError("This recording has no voltage calibration. Export raw codes instead.")
        }
        var columns=[String:[Double]]()
        for (name,input) in samples {
            guard let scale=scales[name] else { throw ScopeError("Missing channel calibration.") }
            columns[name]=input.map { Double($0)*scale.gain+scale.offset }
        }
        let rate=summary.header.rateHz
        let settings=summary.header.settings
        _=try settings.plan()
        return try Waveform(anchorS:settings.trigger.delayS,firstTick:Double(first)-Double(settings.pretrigger),
                            intervalS:1/rate,volts:columns)
    }

    func csv() -> Data {
        let channels=samples.keys.sorted()
        let columns=channels.compactMap {samples[$0]}
        var data=Data((["sample"]+channels.map { $0+"_code" }).joined(separator:",").utf8)
        data.append(10)
        for i in columns[0].indices {
            var line=String(first+UInt64(i))
            for column in columns { line += ","+String(column[i]) }
            line += "\n"
            data.append(contentsOf:line.utf8)
        }
        return data
    }
}

enum CaptureArchive {
    /// Only validated results leave this function. Process at most a single
    /// paired block at once regardless of recording length.
    private static func scan(_ url: URL, record: Int,
                             visit: (CaptureHeader,CaptureBlock) throws -> Void) throws -> CaptureSummary {
        guard record > 0 else { throw ScopeError("Record numbers start at 1.") }
        guard url.isFileURL, url.pathExtension != "partial" else { throw ScopeError("Select a completed local recording.") }
        let fd = Darwin.open(url.path,O_RDONLY|O_CLOEXEC|O_NONBLOCK)
        guard fd>=0 else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
        let input=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? input.close() }
        var st=stat()
        guard fstat(fd,&st)==0, (st.st_mode & S_IFMT)==S_IFREG else { throw ScopeError("The recording must be a regular file.") }
        var hash=SHA256()
        func exact(_ size: Int, signed: Bool=true) throws -> Data {
            var data = Data()
            while data.count<size {
                guard let chunk=try input.read(upToCount:size-data.count), !chunk.isEmpty else {
                    throw ScopeError("The recording is truncated or its final block is incomplete.")
                }
                if data.isEmpty { data=chunk } else { data.append(chunk) }
            }
            if signed { hash.update(data:data) }
            return data
        }
        guard try exact(8)==CaptureFormat.magic else { throw ScopeError("Invalid capture file signature or version.") }
        let length=CaptureFormat.number(try exact(8))
        guard (1...UInt64(CaptureFormat.maxHeader)).contains(length) else { throw ScopeError("Invalid capture header length.") }
        let header=try JSONDecoder().decode(CaptureHeader.self,from:exact(Int(length)))
        let plan=try header.validate()
        guard record<=header.settings.records else { throw ScopeError("Record number out of range.") }
        var trigger: CaptureTrigger?
        var q=try CaptureQueue(plan:plan,epoch:header.epoch)
        let boards=plan.synchronization.armOrder.sorted()
        repeat {
            let fields=try exact(8*CaptureFormat.fields)
            func value(_ i: Int) -> UInt64 { CaptureFormat.number(fields,i) }
            guard value(1)<UInt64(header.settings.records), value(3)>0,
                  value(3)<=UInt64(plan.dma.samplesPerChunk), value(4)<2,
                  boards.contains("A") || value(5)==0, boards.contains("B") || value(6)==0 else {
                throw ScopeError("Invalid block number, sample count or board metadata.")
            }
            let n=Int(value(3))
            for id in boards {
                let data=try exact(n*2*header.settings.channelCount(id))
                try q.accept(CapturePart(board:id,epochID:header.epoch.id,sequence:value(0),record:Int(value(1)),
                                         offset:value(2),points:n,triggerTick:value(id=="A" ? 5 : 6),
                                         referenceLocked:true,end:value(4)==1,bytes:data))
            }
            guard let block=try q.take() else { throw ScopeError("Unpaired recording block.") }
            if block.record == record-1 && block.offset == 0 {
                trigger=CaptureTrigger(block,epoch:header.epoch)
            }
            try visit(header,block)
            try q.commit(block.sequence)
        } while q.state != .complete
        try q.finish()
        let digest=hash.finalize()
        guard try exact(32,signed:false)==Data(digest), try input.read(upToCount:1)?.isEmpty != false else {
            throw ScopeError("The capture failed SHA-256 verification or contains extra data at the end.")
        }
        return CaptureSummary(header,queue:q,digest:digest,trigger:trigger)
    }

    static func inspect(_ url: URL, record: Int = 1) throws -> CaptureSummary {
        try scan(url,record:record) { _,_ in }
    }

    /// One-based record selection for the UI and CLI, zero-based sample
    /// start in that record. Keep the event origin even if paging far into it.
    static func raw(_ url: URL, record: Int = 1, first: UInt64 = 0,
                    limit: Int = Waveform.maxSamples) throws -> CaptureCodes {
        let (end,overflow)=first.addingReportingOverflow(UInt64(max(0,limit)))
        guard record>0, (1...Waveform.maxSamples).contains(limit), !overflow else {
            throw ScopeError("Record numbers start at 1. Select a window of 1 to 2,000,000 samples.")
        }
        var columns=[String:[Int16]]()
        let summary=try scan(url,record:record) { header,block in
            guard block.record==record-1 else { return }
            let (stop,wrap)=block.offset.addingReportingOverflow(UInt64(block.points))
            guard !wrap else { throw ScopeError("Capture sample index overflow.") }
            let lo=max(block.offset,first), hi=min(end,stop)
            guard lo<hi else { return }
            for (id,part) in block.parts {
                let names=header.settings.enabled.filter { $0.hasPrefix(id) }
                for (i,channel) in names.enumerated() {
                    let start=i*block.points+Int(lo-block.offset)
                    let count=Int(hi-lo)
                    // Copy only selected points and avoid per-sample dictionary lookups.
                    var output=columns.removeValue(forKey:channel) ?? []
                    let base=output.count
                    output.append(contentsOf:repeatElement(0,count:count))
                    output.withUnsafeMutableBytes { dst in
                        _=part.copyBytes(to:UnsafeMutableRawBufferPointer(rebasing:dst[(base*2)...]),
                                         from:(part.startIndex+start*2)..<(part.startIndex+(start+count)*2))
                    }
                    #if _endian(big)
                    for j in base..<output.count { output[j]=Int16(littleEndian:output[j]) }
                    #endif
                    columns[channel]=output
                }
            }
        }
        guard !columns.isEmpty else { throw ScopeError("The selected record or starting sample is outside the file.") }
        return CaptureCodes(summary:summary,first:first,samples:columns)
    }

    static func window(_ url: URL, record: Int = 1, first: UInt64 = 0,
                       limit: Int = Waveform.maxSamples) throws -> (CaptureSummary,Waveform) {
        let selected=try raw(url,record:record,first:first,limit:limit)
        return (selected.summary,try selected.calibrated())
    }
}
