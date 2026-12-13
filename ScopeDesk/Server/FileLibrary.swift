import Foundation
import Darwin

/// An operator-selected directory, never a client-supplied path. Pin the
/// directory and source file descriptors to avoid following a replaced path.
final class FileLibrary {
    private let fd: Int32

    init(_ directory: URL) throws {
        fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw ScopeError("无法打开指定的数据目录") }
    }

    deinit { Darwin.close(fd) }

    private func supported(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.contains("/") && !name.contains("\\") &&
            name.utf8.count <= 255 && !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) &&
            ScopeFrame.supported.contains((name as NSString).pathExtension.lowercased())
    }

    func files() throws -> [String] {
        // Use a new file description per listing, with its own directory offset.
        let listFD = openat(fd, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard listFD >= 0 else { throw ScopeError("无法列出数据目录") }
        guard let stream = fdopendir(listFD) else {
            Darwin.close(listFD)
            throw ScopeError("无法列出数据目录")
        }
        defer { closedir(stream) }
        var names = [String]()
        while let entry = readdir(stream) {
            let n = Int(entry.pointee.d_namlen)
            let name = withUnsafeBytes(of: entry.pointee.d_name) { String(decoding: $0.prefix(n), as: UTF8.self) }
            var st = stat()
            guard supported(name), fstatat(fd, name, &st, AT_SYMLINK_NOFOLLOW) == 0,
                  st.st_mode & S_IFMT == S_IFREG else { continue }
            names.append(name)
            if names.count > 10_000 { throw ScopeError("文件数超过 10000，请指定更小的采集目录") }
        }
        return names.sorted()
    }

    func load(_ name: String, record: Int, first: Int, limit: Int, raw: Bool) throws -> ScopeFrame {
        guard supported(name) else { throw ScopeError("请选择目录中的波形文件名，不能包含路径") }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent(name)
        try snapshot(name, to: file)
        if file.pathExtension.lowercased() == "sigmf-meta" {
            // Derive the sibling from the validated basename only. Never
            // follow a core:dataset path or let a symlink escape the root.
            let pair = SigMF.companion(file)
            try snapshot(pair.lastPathComponent, to: pair)
        }
        return try ScopeFrame.open(file, record: record, first: first, limit: limit, raw: raw)
    }

    private func snapshot(_ name: String, to file: URL) throws {
        let descriptor = openat(fd, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw ScopeError("无法读取文件，请用 scope_list 检查文件名") }
        let source = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? source.close() }
        var st = stat()
        guard fstat(descriptor, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0 else {
            throw ScopeError("需要非空普通文件")
        }
        // Take a copy-on-write snapshot on APFS. A bounded fallback supports
        // smaller captures on other volumes, without reopening the given name.
        if fclonefileat(descriptor, AT_FDCWD, file.path, 0) != 0 {
            guard st.st_size <= 512 * 1_048_576 else {
                throw ScopeError("跨卷文件大于 512 MiB，请放入本机支持克隆的 APFS 采集目录")
            }
            let dst = Darwin.open(file.path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL, 0o600)
            guard dst >= 0 else { throw ScopeError("无法建立只读文件快照") }
            let target = FileHandle(fileDescriptor: dst, closeOnDealloc: true)
            defer { try? target.close() }
            var remaining = Int(st.st_size)
            while remaining > 0 {
                guard let data = try source.read(upToCount: min(remaining, 1_048_576)), !data.isEmpty else {
                    throw ScopeError("读取期间文件长度发生变化")
                }
                try target.write(contentsOf: data)
                remaining -= data.count
            }
            var current = stat()
            guard fstat(descriptor, &current) == 0, current.st_size == st.st_size,
                  current.st_mtimespec.tv_nsec == st.st_mtimespec.tv_nsec,
                  current.st_mtimespec.tv_sec == st.st_mtimespec.tv_sec else {
                throw ScopeError("读取期间文件发生变化")
            }
        }
    }
}
