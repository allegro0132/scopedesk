import Foundation
import Darwin

/// Every entry is an owned copy. No IOKit mapping, file descriptor, URL
/// supplied by a device, or pointer to a reusable driver slot is retained.
struct RingImage {
    let header: Data
    let frames: [Data]
    let front: Data?

    var count: Int { frames.reduce(header.count) { $0 + $1.count } }
}

/// Measured on the Mac only, from an explicit save through publication.
/// Only waveform files (including headers, trailers and overlap) contribute
/// to the write rate. FileHandle.synchronize is included. The independent
/// readback also checks the pair manifest and can use the OS file cache.
struct StreamSaveTiming:Encodable,Equatable,Sendable {
    let waveforms,waveformBytes,metadataBytes:Int
    let writeUS,verifyUS,elapsedUS:Int
    var waveformBytesPerSecond:Int? {
        guard waveformBytes>0,writeUS>0 else {return nil}
        let (n,overflow)=waveformBytes.multipliedReportingOverflow(by:1_000_000)
        return overflow ? nil:n/writeUS
    }
}

/// One control per explicit save. The writer and the reader of the new
/// copy share it. Cancellation cannot reach DMA, other copies or playback.
final class StreamSaveProgress: @unchecked Sendable {
    enum Stage: Sendable, Equatable {
        case preparing
        case writing(String,Int,Int)
        case checking(String,Int,Int)
        case publishing
    }

    struct Snapshot: Sendable, Equatable {
        var stage:Stage = .preparing
        var stopping=false
    }

    private let lock=NSLock()
    private var state=Snapshot()
    private var started=false
    private var completed:StreamSaveTiming?
    var snapshot:Snapshot {lock.withLock {state}}
    var timing:StreamSaveTiming? {lock.withLock {completed}}

    func begin() throws {
        try lock.withLock {
            guard !started else {throw StreamMemory.invalid}
            started=true
            if state.stopping {throw CancellationError()}
        }
    }

    fileprivate func published(_ value:StreamSaveTiming) {
        lock.withLock {completed=value}
    }

    @discardableResult
    func requestStop() -> Bool {
        lock.withLock {
            guard state.stage != .publishing else {return false}
            state.stopping=true
            return true
        }
    }

    /// The last checkpoint atomically closes the cancellation window
    /// before the no-replace rename. No errors are thrown after publication.
    func update(_ stage:Stage) throws {
        try lock.withLock {
            guard !state.stopping else {throw CancellationError()}
            guard state.stage != .publishing else {throw StreamMemory.invalid}
            state.stage=stage
        }
    }
}

/// One capture, possibly with two members. A worker builds this object
/// privately. A sealed capture is immutable, including during an export.
/// A subsequent B capture uses an independent copy-on-write snapshot of A.
final class StreamMemory: @unchecked Sendable {
    private var sink:RingForwarder?
    var forwarder:RingForwarder? { lock.withLock {sink} }

    func forward(to output:RingForwarder) throws {
        try lock.withLock {
            guard !sealed,sink==nil else {throw Self.invalid}
            sink=output
        }
    }

    let id: UUID
    var folder: URL { URL(string: "sd200-ram:/\(id.uuidString)/")! }
    private let lock = NSLock()
    private var sealed = false
    private var notes: [String: Data] = [:]
    private var waves: [String: RingFile] = [:]

    init(id: UUID = UUID()) { self.id = id }

    static var invalid: ScopeError { ScopeError("In-memory stream recording is incomplete or does not match this session") }
    var ready: Bool { lock.withLock { sealed } }
    var empty: Bool { lock.withLock { !sealed && notes.isEmpty && waves.isEmpty } }
    var byteCount: Int {
        lock.withLock {
            notes.values.reduce(0) { $0 + $1.count } +
            waves.values.reduce(0) { $0 + ($1.image?.count ?? 0) }
        }
    }

    /// Extra memory needed if a separate helper must import this session.
    var importBudget: Int {
        lock.withLock {
            let bytes=notes.values.reduce(0) { $0 + $1.count }
            return waves.values.reduce(bytes) {
                $0 + RingWriter.requiredMemory(frames:$1.report.frames,layout:$1.report.layout)
            }
        }
    }

    /// Leave space for the OS, live display, validation and metadata. A RAM
    /// plan is never silently redirected to a file when under pressure.
    static func allowance(physical: UInt64, available: UInt64) -> Int {
        let reserve = max(512 * 1024 * 1024, physical / 16)
        let limit = min(physical / 3, available > reserve ? available - reserve : 0)
        return Int(clamping: limit - limit / 10)
    }

    static func availableBytes() -> Int? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout.size(ofValue: stats) / MemoryLayout<integer_t>.size)
        let host = mach_host_self()
        defer { mach_port_deallocate(mach_task_self_, host) }
        let rc = withUnsafeMutablePointer(to: &stats) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard rc == KERN_SUCCESS else { return nil }
        let pages = UInt64(stats.free_count) + UInt64(stats.inactive_count)
        return allowance(physical: ProcessInfo.processInfo.physicalMemory, available: pages * UInt64(vm_page_size))
    }

    static func require(_ bytes: Int) throws {
        guard bytes > 0, let space = availableBytes(), space >= bytes else {
            throw ScopeError("Could not reserve \(bytes / 1048576 + 1) MiB of memory. Shorten the recording or release an existing recording.")
        }
    }

    private static func validName(_ name: String) -> Bool {
        let constants = ["bindings", "predecessor", "before", "after", "first-closed", "closed", "failed", "AB-no-start"]
        if name == "AB.pxduo" || constants.contains(where: { name == $0 + ".json" }) { return true }
        guard name.hasPrefix("A-") || name.hasPrefix("B-") else { return false }
        return ["front", "before", "after", "closed", "no-start", "report", "commit", "failed"]
            .contains { name.dropFirst(2) == $0 + ".json" }
    }

    func put(_ data: Data, _ name: String) throws {
        try lock.withLock {
            guard !sealed, Self.validName(name), notes[name] == nil, (1...1048576).contains(data.count)
            else { throw Self.invalid }
            notes[name] = data
        }
    }

    func note(_ name: String) -> Data? { lock.withLock { notes[name] } }

    func data(_ name: String) throws -> Data {
        guard let bytes = note(name) else { throw Self.invalid }
        return bytes
    }

    func put(_ wave: RingFile) throws {
        try lock.withLock {
            let card = wave.report.card
            guard !sealed, wave.image != nil, waves[card] == nil,
                  wave.url == folder.appendingPathComponent(card + ".pxstream"),
                  notes[card + "-no-start.json"] == nil,
                  notes[card + "-front.json"] == wave.image?.front else { throw Self.invalid }
            waves[card] = wave
        }
    }

    func wave(_ card: String) -> RingFile? { lock.withLock { waves[card] } }

    func outcome(_ card: String, noStart: Bool) throws -> RingOutcome {
        guard card == "A" || card == "B" else { throw Self.invalid }
        let quiet = note(card + "-no-start.json")
        if noStart {
            guard wave(card) == nil, let quiet, quiet.count <= 65536 else { throw Self.invalid }
            let r = try JSONDecoder().decode(RingReport.self, from: quiet)
            guard r.card == card, try r.noStartData() == quiet else { throw Self.invalid }
            return .quiet(r)
        }
        guard let file = wave(card), quiet == nil, file.report.card == card else { throw Self.invalid }
        return .file(file)
    }

    func seal() throws {
        try lock.withLock {
            guard !sealed, notes["failed.json"] == nil, !notes.keys.contains(where: { $0.hasSuffix("-failed.json") }),
                  !waves.isEmpty || notes["A-no-start.json"] != nil || notes["B-no-start.json"] != nil
            else { throw Self.invalid }
            sealed = true
        }
    }

    func continuingOnB() throws -> StreamMemory {
        try lock.withLock {
            guard sealed, notes["A-closed.json"] != nil, notes["A-report.json"] != nil,
                  notes["bindings.json"] != nil, waves["B"] == nil,
                  !notes.keys.contains(where: { $0.hasPrefix("B-") || $0.hasPrefix("AB") }),
                  (waves["A"] != nil) != (notes["A-no-start.json"] != nil) else { throw Self.invalid }
            let result = StreamMemory(id: id)
            result.notes = notes
            result.waves = waves
            return result
        }
    }

    /// Save only on explicit request. Publish the complete, independently
    /// re-opened directory on the target volume with a no-replace rename.
    /// Any error leaves the original RAM capture available for another save.
    func export(to destination: URL, progress:StreamSaveProgress?=nil,
                validate: (URL,[String:RingFile]) throws -> Void = { _,_ in }) throws {
        try progress?.begin()
        func now()->UInt64 {DispatchTime.now().uptimeNanoseconds}
        let begin=now()
        let parent = destination.deletingLastPathComponent()
        guard ready, destination.isFileURL, !destination.lastPathComponent.isEmpty,
              destination.standardizedFileURL.path == destination.path,
              parent.resolvingSymlinksInPath().standardizedFileURL.path == parent.path,
              let free = try parent.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              free >= byteCount + 4 * 1024 * 1024 else { throw ScopeError("Directory unavailable or insufficient disk space. Recording remains in memory") }
        var st = stat()
        guard lstat(destination.path, &st) != 0, errno == ENOENT else { throw ScopeError("The destination already exists. Choose a new directory") }
        let stage = parent.appendingPathComponent(".sd200-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var published = false
        defer { if !published { try? manager.removeItem(at: stage) } }
        let (metadata, files) = lock.withLock { (notes, waves) }
        for (name, bytes) in metadata {
            try progress?.update(.preparing)
            let url = stage.appendingPathComponent(name)
            try bytes.write(to: url, options: .withoutOverwriting)
            guard try Data(contentsOf: url) == bytes else { throw Self.invalid }
        }
        let writing=now()
        var waveformBytes=0
        for card in files.keys.sorted() {
            guard let image = files[card]?.image else { throw Self.invalid }
            let count=image.frames.count
            try progress?.update(.writing(card,0,count))
            let url = stage.appendingPathComponent(card + ".pxstream")
            let fd = Darwin.open(url.path, O_CREAT|O_EXCL|O_CLOEXEC|O_NOFOLLOW|O_WRONLY, 0o600)
            guard fd >= 0 else { throw Self.invalid }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            try file.write(contentsOf: image.header)
            waveformBytes+=image.header.count
            for (index,frame) in image.frames.enumerated() {
                try file.write(contentsOf: frame)
                waveformBytes+=frame.count
                try progress?.update(.writing(card,index+1,count))
            }
            try file.synchronize()
            try file.close()
        }
        let checking=now()
        // Inspect each staged member once. The manifest check uses the
        // validated copies, with their new per-frame hashes and timings.
        var checked=[String:RingFile]()
        let outer=SD200ReadStage.observer
        try SD200ReadStage.$observer.withValue({ step in
            if case .frames(let card,let n,let total)=step {
                try progress?.update(.checking(card,n,total))
            }
            try outer?(step)
        }) {
            for card in files.keys.sorted() {
                guard let wave=files[card] else {throw Self.invalid}
                let url=stage.appendingPathComponent(card+".pxstream")
                let saved=try RingFile.open(url,pairedMember:wave.report.pairedArm != nil)
                guard saved.report==wave.report else {throw Self.invalid}
                checked[card]=saved
            }
        }
        try validate(stage,checked)
        let verified=now()
        try progress?.update(.publishing)
        guard renamex_np(stage.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw Self.invalid }
        published = true
        let end=now()
        progress?.published(StreamSaveTiming(waveforms:files.count,waveformBytes:waveformBytes,
            metadataBytes:metadata.values.reduce(0){$0+$1.count},
            writeUS:files.isEmpty ? 0:Int((checking-writing)/1000),verifyUS:Int((verified-checking)/1000),
            elapsedUS:Int((end-begin)/1000)))
    }
}

/// The standalone viewer and its signed local helper use anonymous pipes.
/// Always publish after STOP with a bounded directory. A negotiated live
/// receiver can stage physical frames ahead of the directory.
/// The integrated app never serializes its in-process recordings.
extension StreamMemory {
    static let pipeCommand = "desk-ram-pipe-disconnected"
    // This transport has no file representation. Keep its magic distinct
    // from the SD200M01 local-trigger recording and SD200Rxx stream files.
    private static let pipeMagic = Data("SD200W01".utf8)
    private static let forwardedMagic = Data("SD200W02".utf8)
    enum Part: String, Codable {
        case a, b, pair
        var cards: [String] { self == .pair ? ["A","B"] : [rawValue.uppercased()] }
        func accepts(_ key: String) -> Bool {
            switch self {
            case .a: return key == "bindings.json" || key.hasPrefix("A-")
            case .b: return key.hasPrefix("B-")
            case .pair: return true
            }
        }
    }

    private struct Envelope: Codable {
        let id: UUID
        let part: Part
        let notes, waves: [String:Int]
        let result: Int
        // Count the body only after the bounded lengths are validated.
        var bytes:Int {notes.values.reduce(result,+)+waves.values.reduce(0,+)}
        func valid(_ expected: Part, session: UUID, reply: Bool) -> Bool {
            guard id == session, part == expected,
                  (reply ? (1...1_048_576).contains(result) : result == 0),
                  notes.count <= 28, waves.count <= part.cards.count,
                  notes.allSatisfy({ k, n in
                      part.accepts(k) && StreamMemory.validName(k) && !k.hasSuffix("failed.json") &&
                      (1...1_048_576).contains(n)
                  }),
                  waves.allSatisfy({ k, n in
                      part.cards.contains(k) && n > 16384 && n <= RingWriter.maximumFileBytes
                  }),
                  part.cards.allSatisfy({ (waves[$0] != nil) != (notes[$0+"-no-start.json"] != nil) })
            else { return false }
            if part == .pair {
                return waves.count == 2 ? notes["AB.pxduo"] != nil && notes["AB-no-start.json"] == nil :
                    waves.isEmpty && notes["AB-no-start.json"] != nil && notes["AB.pxduo"] == nil
            }
            return true
        }
    }

    func send(_ part: Part, result: Data? = nil, forwarded:[String:Int]?=nil, progress: ((Int,Int)->Void)?=nil,
              write: (Data) throws -> Void) throws {
        let (items, files) = lock.withLock {
            (notes.filter { part.accepts($0.key) }, waves.filter { part.cards.contains($0.key) })
        }
        let lengths = files.mapValues { $0.image?.count ?? 0 }
        let info = Envelope(id:id, part:part, notes:items.mapValues(\.count), waves:lengths,
                            result:result?.count ?? 0)
        guard info.valid(part, session:id, reply:result != nil) else { throw Self.invalid }
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        let header=try encoder.encode(info)
        guard header.count <= 8192 else { throw Self.invalid }
        var size=UInt64(header.count).littleEndian
        if let forwarded {
            guard result != nil,ready,forwarded==files.mapValues({$0.report.frames}) else {throw Self.invalid}
        }
        try write(forwarded==nil ? Self.pipeMagic:Self.forwardedMagic)
        try withUnsafeBytes(of:&size) { try write(Data($0)) }
        try write(header)
        let total=info.bytes
        var sent=forwarded==nil ? 0:files.values.reduce(0) {$0+$1.report.frames*$1.report.layout.frame}
        progress?(sent,total)
        func body(_ data:Data) throws {
            try write(data)
            sent+=data.count
            progress?(sent,total)
        }
        if let result { try body(result) }
        for key in items.keys.sorted() { try body(items[key]!) }
        for card in files.keys.sorted() {
            guard let image=files[card]?.image else { throw Self.invalid }
            try body(image.header)
            if forwarded==nil {for frame in image.frames { try body(frame) }}
        }
        guard sent==total else {throw Self.invalid}
    }

    /// A failed read poisons only the worker's unpublished copy. A failed
    /// continuation leaves the sealed A session owned by the viewer intact.
    func receive(_ part: Part, reply: Bool, staged:RingInbox?=nil, progress: ((Int,Int)->Void)?=nil,
                 read: (Int) throws -> Data) throws -> Data {
        var received=0,total=0
        func exact(_ count: Int) throws -> Data {
            let data=try read(count)
            guard data.count==count, data.startIndex==0 else { throw Self.invalid }
            if total>0 {
                received+=count
                guard received<=total else {throw Self.invalid}
                progress?(received,total)
            }
            return data
        }
        guard !ready, (part == .b ? !empty:empty),
              try exact(Self.pipeMagic.count)==(staged==nil ? Self.pipeMagic:Self.forwardedMagic)
        else { throw Self.invalid }
        let length=try exact(8).withUnsafeBytes { UInt64(littleEndian:$0.loadUnaligned(as:UInt64.self)) }
        guard (1...8192).contains(length) else { throw Self.invalid }
        let bytes=try exact(Int(length))
        let info=try JSONDecoder().decode(Envelope.self,from:bytes)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        guard info.valid(part,session:id,reply:reply), try encoder.encode(info)==bytes else { throw Self.invalid }
        total=info.bytes
        if let staged {
            guard reply,staged.completeFrames,staged.id==id,staged.part==part,staged.sizes==info.waves else {throw Self.invalid}
            received=staged.received
        }
        try Self.require(total-received)
        progress?(received,total)
        let result=info.result==0 ? Data():try exact(info.result)
        for name in info.notes.keys.sorted() { try put(exact(info.notes[name]!),name) }
        for card in info.waves.keys.sorted() {
            if let staged {
                try staged.complete(card:card,into:self,read:exact)
            } else {
                try RingFile.readImage(card:card,into:self,bytes:info.waves[card]!,read:exact)
            }
        }
        guard received==total else {throw Self.invalid}
        return result
    }

    static func exactRead(_ handle: FileHandle, count: Int) throws -> Data {
        // The envelope still caps every result and sidecar at 1 MiB.
        // Only R05 and R06 frames can be larger. The size is derived from
        // the decoded header, before this function touches the pipe.
        let largeFrame=PXIeRingWords*8+PXIeLargeWindowBytes+16
        let eightFrame=PXIeRingWords*8+PXIeEightWindowBytes+16
        guard (1...1_048_576).contains(count) || count==largeFrame || count==eightFrame else { throw invalid }
        var data=Data(count:count)
        try data.withUnsafeMutableBytes { (bytes:UnsafeMutableRawBufferPointer) in
            var offset=0
            while offset<count {
                let n=Darwin.read(handle.fileDescriptor,bytes.baseAddress!.advanced(by:offset),count-offset)
                if n<0 && errno==EINTR { continue }
                guard n>0 else { throw invalid }
                offset+=n
            }
        }
        return data
    }

    static func checkEOF(_ handle: FileHandle) throws {
        guard (try handle.read(upToCount:1))?.isEmpty != false else { throw invalid }
    }
}

/// Frames and small display packets share a single anonymous child pipe.
/// Only this queue may write packets. The DMA reader submits immutable
/// copies after ACK and never waits on the viewer. A stalled pipe retains
/// references into the admitted image, never an extra payload copy.
final class RingForwarder: @unchecked Sendable {
    let queue=DispatchQueue(label:"com.allegro.pxiehost.ram.frames",qos:.userInitiated,
                            autoreleaseFrequency:.workItem)
    private let output:FileHandle
    private let stop:@Sendable ()->Void
    private var counts=[String:Int]()
    private var failed=false,closed=false

    init(_ output:FileHandle,stop:@escaping @Sendable ()->Void) {
        self.output=output
        self.stop=stop
    }

    // The receiver derives the exact body length from its own capture
    // plan. Bits 32...63 tag the board, bits 0...31 give the physical read.
    static func tag(_ card:String) -> UInt64? {
        switch card {
        case "A":return 0xf201_0041_0000_0000
        case "B":return 0xf201_0042_0000_0000
        default:return nil
        }
    }

    func enqueue(_ bytes:Data,card:String,index:Int) {
        queue.async { [self] in
            guard !failed else {return}
            do {
                guard !closed,let tag=Self.tag(card),counts[card,default:0]==index,
                      let n=UInt32(exactly:index) else {throw StreamMemory.invalid}
                var prefix=(tag | UInt64(n)).littleEndian
                try withUnsafeBytes(of:&prefix) {try output.write(contentsOf:Data($0))}
                try output.write(contentsOf:bytes)
                counts[card]=index+1
            } catch {
                failed=true
                stop()
            }
        }
    }

    /// Called only after the capture has stopped and all writers have
    /// returned. The terminal envelope must cover precisely these reads.
    func finish() throws -> [String:Int] {
        try queue.sync {
            guard !failed,!closed else {throw StreamMemory.invalid}
            closed=true
            return counts
        }
    }
}
