import CryptoKit
import Darwin
import Foundation

/// One reader per serialized playback run. CaptureArchive remains the authority
/// for the complete file, its DMA queue, clock, trigger order and final digest.
/// The first page also supplies a verified layout for subsequent segments.
final class ArchiveReplay {
    private let url: URL
    private var verified: (stamp: Stamp, summary: CaptureSummary)?
    private var segments: Segments?

    init(_ url: URL) { self.url = url }

    func page(record: Int, first: Int, limit: Int, raw: Bool) throws -> ScopeFrame {
        guard url.isFileURL, url.pathExtension.lowercased() == "pxcap", record > 0,
              first >= 0, (1...Waveform.maxSamples).contains(limit) else {
            throw ScopeError(L("Invalid PXCAP playback record, starting sample, or page size."))
        }
        let stamp = try Stamp(url)
        if let verified, verified.stamp != stamp { throw ScopeError(L("The playback file has changed. Reopen it to continue.")) }
        let frame: ScopeFrame
        if let verified, verified.summary.records > 1 {
            let summary = verified.summary
            guard record <= summary.records, first < summary.header.settings.samples else {
                throw ScopeError(L("The requested record or starting sample is outside the file."))
            }
            // Do not pay the index cost if playback stops after the first page.
            let index = try segments ?? Segments(url, size: stamp.size, summary: summary)
            segments = index
            frame = try index.page(url, summary: summary, record: record, first: first, limit: limit, raw: raw)
        } else {
            let codes = try autoreleasepool {
                try CaptureArchive.raw(url, record: record, first: UInt64(first), limit: limit)
            }
            guard verified == nil || verified?.summary.sha256 == codes.summary.sha256 else {
                throw ScopeError(L("The playback file digest has changed."))
            }
            frame = try ScopeFrame.archivePage(url, record: record, selected: codes,
                                               ticks: codes.summary.selectedTrigger?.ticks ?? [:], raw: raw)
            verified = (stamp, codes.summary)
        }
        guard try Stamp(url) == stamp else { throw ScopeError(L("The playback file changed while it was being read.")) }
        return frame
    }

    private struct Stamp: Equatable {
        let device: dev_t
        let inode: ino_t
        let size: Int
        let seconds, nanos: Int

        init(_ url: URL) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else {
                throw ScopeError(L("The playback file is missing or is no longer a regular file."))
            }
            device = info.st_dev
            inode = info.st_ino
            size = Int(info.st_size)
            seconds = info.st_ctimespec.tv_sec
            nanos = info.st_ctimespec.tv_nsec
        }
    }
}

/// Finite PXCAP v1 records have the same number and sizes of DMA blocks,
/// enforced by CaptureQueue.correctSize. Only the seven-word block prefix
/// and the planar sample layout are needed for seeking within verified data.
private final class Segments {
    private static let prefix = 7 * 8
    private let bytes: VerifiedBytes
    private let bodyStart: Int
    private let recordSize: Int
    private let chunk: Int
    private let boards, channels: [String]

    init(_ url: URL, size: Int, summary: CaptureSummary) throws {
        let settings = summary.header.settings
        let plan = try settings.plan()
        guard settings.mode == .finite, let blocks = plan.dma.chunksPerRecord,
              summary.blocks == UInt64(blocks * summary.records) else { throw ScopeError(L("Invalid segmented archive layout.")) }
        boards = plan.synchronization.armOrder.sorted()
        channels = boards.flatMap { board in settings.enabled.filter { $0.hasPrefix(board) } }
        chunk = plan.dma.samplesPerChunk
        recordSize = blocks * Self.prefix + settings.samples * 2 * channels.count
        bodyStart = size - SHA256.Digest.byteCount - summary.records * recordSize
        guard bodyStart >= 16 else { throw ScopeError(L("Invalid segmented archive length.")) }
        bytes = try VerifiedBytes(url, size: size, digest: summary.sha256)
        let length = try bytes.read(8, count: 8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard length == UInt64(bodyStart - 16) else { throw ScopeError(L("The segmented archive header length does not match the file.")) }
    }

    func page(_ url: URL, summary: CaptureSummary, record: Int, first: Int, limit: Int, raw: Bool) throws -> ScopeFrame {
        let total = summary.header.settings.samples
        let count = min(limit, total - first)
        let base = bodyStart + (record - 1) * recordSize
        var columns = [String: [Int16]]()
        var ticks = [String: UInt64]()
        for block in (first / chunk)...((first + count - 1) / chunk) {
            try Task.checkCancellation()
            let offset = base + block * (Self.prefix + chunk * 2 * channels.count)
            let begin = block * chunk, points = min(chunk, total - begin)
            let lo = max(first, begin), hi = min(first + count, begin + points)
            if ticks.isEmpty {
                // Queue validation guarantees equal trigger ticks throughout
                // one record, including pages starting after its first block.
                let fields = try bytes.read(offset, count: Self.prefix)
                func word(_ i: Int) -> UInt64 {
                    fields.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: i * 8, as: UInt64.self)) }
                }
                guard word(1) == UInt64(record - 1), word(2) == UInt64(begin), word(3) == UInt64(points) else {
                    throw ScopeError(L("The segment index does not match the data blocks."))
                }
                for board in boards { ticks[board] = word(board == "A" ? 5 : 6) }
            }
            for (i, name) in channels.enumerated() {
                let start = offset + Self.prefix + (i * points + lo - begin) * 2
                let part = try bytes.read(start, count: (hi - lo) * 2)
                var column = columns.removeValue(forKey: name) ?? [Int16](repeating: 0, count: count)
                column.withUnsafeMutableBytes { dest in
                    let range = (lo - first) * 2..<(hi - first) * 2
                    _ = part.copyBytes(to: UnsafeMutableRawBufferPointer(rebasing: dest[range]))
                }
                columns[name] = column
            }
        }
        // ScopeDesk targets little-endian Apple Silicon.
        let selected = CaptureCodes(summary: summary, first: UInt64(first), samples: columns)
        return try ScopeFrame.archivePage(url, record: record, selected: selected, ticks: ticks, raw: raw)
    }
}

/// Bind each read to the original SHA-256, even if the file changes while the
/// index is being constructed. One 32-byte digest per MiB and one cached MiB.
/// No mmap: truncation during playback must throw rather than fault the app.
private final class VerifiedBytes {
    private static let width = 1 << 20
    private let file: FileHandle
    private let size: Int
    private var hashes = [SHA256.Digest]()
    private var cached = Data()
    private var current = 0

    init(_ url: URL, size: Int, digest: String) throws {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw ScopeError(L("Could not read the segmented archive.")) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size == size else {
            throw ScopeError(L("The playback file has changed."))
        }
        self.size = size - SHA256.Digest.byteCount
        var whole = SHA256()
        for start in stride(from: 0, to: self.size, by: Self.width) {
            try Task.checkCancellation()
            let data = try chunk(at: start)
            if start == 0 { cached = data }
            whole.update(data: data)
            hashes.append(SHA256.hash(data: data))
        }
        let hash = whole.finalize()
        guard hash.map({ String(format: "%02x", $0) }).joined() == digest,
              try file.read(upToCount: SHA256.Digest.byteCount + 1) == Data(hash) else {
            throw ScopeError(L("The playback file changed and the segment index failed verification."))
        }
    }

    private func chunk(at offset: Int) throws -> Data {
        let length = min(Self.width, size - offset)
        // Foundation can retain autoreleased NSData until the next run-loop
        // iteration. Drain it on every chunk, even in a long synchronous scan.
        let part = try autoreleasepool { try file.read(upToCount: length) }
        guard let data = part, data.count == length else {
            throw ScopeError(L("The segmented archive is incomplete."))
        }
        return data
    }

    func read(_ offset: Int, count: Int) throws -> Data {
        guard offset >= 0, count > 0, count <= Self.width, offset <= size - count else {
            throw ScopeError(L("The playback window extends beyond the segment."))
        }
        let index = offset / Self.width, start = offset % Self.width
        if current != index {
            try file.seek(toOffset: UInt64(index * Self.width))
            let block = try chunk(at: index * Self.width)
            guard SHA256.hash(data: block) == hashes[index] else { throw ScopeError(L("Segment data failed verification during playback.")) }
            current = index
            cached = block
        }
        if start + count <= cached.count { return cached[start..<(start + count)] }
        // One planar channel in a DMA block is at most 512 KiB, so a read
        // crosses at most one integrity boundary.
        let part = cached[start...]
        let suffix = try read(offset + part.count, count: count - part.count)
        return part + suffix
    }
}
