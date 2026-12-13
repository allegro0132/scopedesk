import CryptoKit
import Darwin
import Foundation

/// Lossless exchange of one explicitly published page, including raw codes.
/// This format is local to ScopeDesk, independent of the .pxcap hardware log.
enum ScopeSnapshot {
    static var sharedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ScopeDesk", isDirectory: true).appendingPathComponent("latest.scope")
    }
    private static let magic = Data("SDSCOPE1".utf8)
    private static let maxHeader = 65_536
    // Publication replaces the inode. This opaque change token is only a
    // polling hint. Opening any new frame still verifies the entire SHA-256.
    private static func revision(_ info: stat) -> String {
        let state = [String(info.st_dev), String(info.st_ino), String(info.st_size),
                     String(info.st_ctimespec.tv_sec), String(info.st_ctimespec.tv_nsec)].joined(separator: "-")
        return SHA256.hash(data: Data(state.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func revision(of url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        if url.pathExtension.lowercased() == "sigmf-meta" {
            guard let data = revision(of: SigMF.companion(url)) else { return nil }
            return revision(info) + "-" + data
        }
        return revision(info)
    }
    private struct Header: Codable {
        let channels: [String]
        let count: Int
        let first: Int
        let unit: String
        let startS: Double?
        let intervalS: Double?
        let source: String
        let metadata: ScopeFrame.Metadata
        let publishedAt: Double
        let analysisHint: Data?
    }

    /// A temp file in the destination directory makes the snapshot visible
    /// all at once. The server never sees a partially copied channel.
    static func write(_ frame: ScopeFrame, to url: URL = sharedURL, replace: Bool = true) throws {
        let dir = url.deletingLastPathComponent()
        if url == sharedURL {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                     attributes: [.posixPermissions: 0o700])
        }
        let header = Header(channels: frame.channels, count: frame.count, first: frame.first, unit: frame.unit,
                            startS: frame.startS, intervalS: frame.intervalS, source: frame.source,
                            metadata: frame.metadata, publishedAt: Date().timeIntervalSince1970,
                            analysisHint: frame.analysisHint)
        let bytes = try JSONEncoder().encode(header)
        guard bytes.count <= maxHeader, (1...8).contains(header.channels.count) else {
            throw ScopeError(L("The snapshot header is too large or contains too many channels."))
        }
        let temp = dir.appendingPathComponent("." + UUID().uuidString + ".partial")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw ScopeError(L("Could not create a snapshot in the destination folder.")) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temp)
        }
        var digest = SHA256()
        func append(_ data: Data) throws {
            try handle.write(contentsOf: data)
            digest.update(data: data)
        }
        try append(magic)
        var length = UInt64(bytes.count).littleEndian
        try withUnsafeBytes(of: &length) { try append(Data($0)) }
        try append(bytes)
        // Apple Silicon stores IEEE 754 doubles in little endian.
        for name in frame.channels {
            guard let values = frame.values[name] else { throw ScopeError(L("Invalid snapshot channel.")) }
            try values.withUnsafeBytes { try append(Data($0)) }
        }
        try handle.write(contentsOf: Data(digest.finalize()))
        try handle.synchronize()
        try handle.close()
        let status = replace ? Darwin.rename(temp.path, url.path)
                             : renamex_np(temp.path, url.path, UInt32(RENAME_EXCL))
        guard status == 0 else { throw ScopeError(L("Could not publish the snapshot. Check the path and look for an existing file with the same name.")) }
    }

    static func read(_ url: URL = sharedURL) throws -> ScopeFrame {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ScopeError(L("Snapshot not found. Publish a snapshot from the workbench first.")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw ScopeError(L("Select a regular snapshot file."))
        }
        var digest = SHA256()
        func exact(_ n: Int) throws -> Data {
            guard let data = try file.read(upToCount: n), data.count == n else {
                throw ScopeError(L("The snapshot is incomplete."))
            }
            digest.update(data: data)
            return data
        }
        guard try exact(8) == magic else { throw ScopeError(L("Unsupported snapshot version.")) }
        let n = try exact(8).withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(as: UInt64.self)) }
        guard (1...UInt64(maxHeader)).contains(n) else { throw ScopeError(L("Invalid snapshot header.")) }
        let header = try JSONDecoder().decode(Header.self, from: exact(Int(n)))
        guard (1...8).contains(header.channels.count), (1...Waveform.maxSamples).contains(header.count),
              info.st_size == 16 + Int(n) + header.channels.count * 8 * header.count + 32 else {
            throw ScopeError(L("Invalid snapshot size."))
        }
        var values = [String: [Double]]()
        for name in header.channels {
            let bytes = try exact(8 * header.count)
            var channel = [Double](repeating: 0, count: header.count)
            _ = channel.withUnsafeMutableBytes { bytes.copyBytes(to: $0) }
            values[name] = channel
        }
        let hash = Data(digest.finalize())
        guard try file.read(upToCount: 33) == hash else { throw ScopeError(L("The snapshot failed SHA-256 verification.")) }
        var metadata = header.metadata
        metadata.details["revision"] = revision(info)
        metadata.details["publishedAt"] = String(header.publishedAt)
        metadata.details["snapshotCount"] = String(header.count)
        metadata.details["snapshotSHA256"] = hash.map { String(format: "%02x", $0) }.joined()
        var result = try ScopeFrame(channels: header.channels, values: values, unit: header.unit, startS: header.startS,
                                    intervalS: header.intervalS, source: header.source, first: header.first, metadata: metadata)
        result.analysisHint = header.analysisHint
        return result
    }
}

extension ScopeFrame {
    static let supported = ["csv", "json", "pxcap", "raw", "scope", "wav", "sigmf-meta"]

    static func open(_ url: URL, record: Int = 1, first: Int = 0,
                     limit: Int = Waveform.maxSamples, raw: Bool = false) throws -> ScopeFrame {
        if url.pathExtension.lowercased() != "scope" {
            return try load(url, record: record, first: first, limit: limit, raw: raw)
        }
        let frame = try ScopeSnapshot.read(url)
        guard !raw, record == 1, first >= 0, first < frame.count, (1...Waveform.maxSamples).contains(limit) else {
            throw ScopeError(L("A snapshot contains one page with fixed units. Check the starting sample and sample count."))
        }
        return try frame.slice(first..<min(frame.count, first + limit))
    }

    func time(_ index: Int) -> Double? {
        guard let startS, let intervalS else { return nil }
        return startS + Double(index) * intervalS
    }
}
