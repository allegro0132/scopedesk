import CryptoKit
import Darwin
import Foundation

/// A conforming single-stream SigMF pair. The companion file is selected
/// from the metadata basename only. A capture boundary ends a timed record.
enum SigMF {
    private struct Header: Decodable {
        let global: Global
        let captures: [Capture]
    }

    private struct Global: Decodable {
        let datatype: String
        let sampleRate: Double?
        let numChannels, offset, trailing: Int?
        let dataset, hash, unit: String?
        let metadataOnly: Bool?
        let start: Double?

        enum CodingKeys: String, CodingKey {
            case datatype = "core:datatype", sampleRate = "core:sample_rate"
            case numChannels = "core:num_channels", offset = "core:offset"
            case dataset = "core:dataset", hash = "core:sha512", metadataOnly = "core:metadata_only"
            case trailing = "core:trailing_bytes", unit = "scopedesk:unit", start = "scopedesk:start_s"
        }
    }

    private struct Capture: Decodable {
        let at: Int
        var center: Double?
        var headerBytes: Int?
        enum CodingKeys: String, CodingKey {
            case at = "core:sample_start", center = "core:frequency", headerBytes = "core:header_bytes"
        }
    }

    private struct Encoding {
        let width: Int
        let unsigned, floating, little, complex: Bool

        init(_ name: String) throws {
            let fields = name.split(separator: "_", omittingEmptySubsequences: false)
            guard let spec = fields.first, let prefix = spec.first, prefix == "c" || prefix == "r",
                  let kind = spec.dropFirst().first, "fiu".contains(kind),
                  let bits = Int(spec.dropFirst(2)), String(bits) == spec.dropFirst(2),
                  (kind == "f" ? [32, 64] : [8, 16, 32]).contains(bits),
                  bits == 8 ? fields.count == 1 : fields.count == 2 && ["le", "be"].contains(fields[1]) else {
                throw ScopeError("不支持的 SigMF 数据类型，请检查分量位宽和字节序")
            }
            complex = prefix == "c"
            floating = kind == "f"
            unsigned = kind == "u"
            little = bits == 8 || fields[1] == "le"
            width = bits / 8
        }

        var stride: Int { width * (complex ? 2 : 1) }

        func value(_ bytes: UnsafeRawBufferPointer, _ offset: Int) -> Double {
            switch width {
            case 1:
                let x = bytes[offset]
                return (unsigned ? Double(x) - 128 : Double(Int8(bitPattern: x))) / 128
            case 2:
                let raw = bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self)
                let x = little ? UInt16(littleEndian: raw) : UInt16(bigEndian: raw)
                return (unsigned ? Double(x) - 32768 : Double(Int16(bitPattern: x))) / 32768
            case 4:
                let raw = bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self)
                let x = little ? UInt32(littleEndian: raw) : UInt32(bigEndian: raw)
                if floating { return Double(Float(bitPattern: x)) }
                return (unsigned ? Double(x) - 2147483648 : Double(Int32(bitPattern: x))) / 2147483648
            default:
                let raw = bytes.loadUnaligned(fromByteOffset: offset, as: UInt64.self)
                return Double(bitPattern: little ? UInt64(littleEndian: raw) : UInt64(bigEndian: raw))
            }
        }
    }

    static func companion(_ meta: URL) -> URL {
        meta.deletingPathExtension().appendingPathExtension("sigmf-data")
    }

    private static func handle(_ url: URL) throws -> (FileHandle, Int) {
        let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw ScopeError("请将同名 .sigmf-meta 和 .sigmf-data 普通文件放在同一目录") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG, st.st_size > 0,
              let count = Int(exactly: st.st_size) else { throw ScopeError("SigMF 需要非空普通文件") }
        return (file, count)
    }

    static func read(_ meta: URL, record: Int, first: Int, limit: Int) throws -> ScopeFrame {
        guard meta.isFileURL, record > 0, first >= 0, (1...Waveform.maxSamples).contains(limit) else {
            throw ScopeError("SigMF 记录或选区无效")
        }
        let (file, size) = try handle(meta)
        defer { try? file.close() }
        guard size <= 8 * 1_048_576, let data = try file.read(upToCount: size), data.count == size,
              let header = try? JSONDecoder().decode(Header.self, from: data) else {
            throw ScopeError("SigMF 元数据格式不正确或超过 8 MiB")
        }
        let g = header.global
        guard (g.numChannels ?? 1) == 1, g.metadataOnly != true, g.dataset == nil,
              (g.trailing ?? 0) == 0, header.captures.allSatisfy({ ($0.headerBytes ?? 0) == 0 }) else {
            throw ScopeError("仅支持单路连续的标准 SigMF 数据文件，不能指定外部路径、帧头或额外尾部")
        }
        let encoding = try Encoding(g.datatype)
        let (input, byteCount) = try handle(companion(meta))
        defer { try? input.close() }
        let length = byteCount / encoding.stride, base = g.offset ?? 0
        guard byteCount % encoding.stride == 0, base >= 0, base <= Int.max - length else {
            throw ScopeError("SigMF 样点不完整或序号超出范围")
        }
        let captures = header.captures.isEmpty ? [Capture(at: base)] : header.captures
        let end = base + length
        guard captures[0].at == base, record <= captures.count, captures.last!.at < end,
              zip(captures, captures.dropFirst()).allSatisfy({ $0.at < $1.at }) else {
            throw ScopeError("SigMF 采集分段须从首样点开始，按序排列且不超出数据文件")
        }
        let selected = captures[record - 1]
        let stop = record < captures.count ? captures[record].at : end
        guard first < stop - selected.at else { throw ScopeError("起点超出当前 SigMF 采集段") }
        let origin = selected.at + first
        let n = min(limit, stop - origin)
        var details = ["datatype": g.datatype, "captureFirst": String(selected.at),
                       "datasetOffset": String(base), "datasetSamples": String(length)]
        if let center = selected.center {
            guard center.isFinite, abs(center) <= 1e15 else { throw ScopeError("无效的 SigMF 中心频率") }
            details["centerHz"] = String(center)
        }
        var start: Double?, dt: Double?
        if let rate = g.sampleRate {
            guard rate > 0, rate <= 1e12 else { throw ScopeError("SigMF 采样率超出范围") }
            dt = 1 / rate
            start = g.start.map { $0 + Double(origin - base) / rate } ?? (Double(origin) / rate)
        }
        let unit = g.unit ?? "FS"
        guard ["V", "FS", "code", "word"].contains(unit), unit == "FS" || encoding.floating else {
            throw ScopeError("SigMF 整数分量按满量程读取，其他单位需要浮点格式")
        }
        if let expected = g.hash {
            guard expected.utf8.count == 128 else { throw ScopeError("SigMF SHA-512 长度无效") }
            var sha = SHA512(), remaining = byteCount
            while remaining > 0 {
                try Task.checkCancellation()
                guard let block = try input.read(upToCount: min(1_048_576, remaining)), !block.isEmpty else {
                    throw ScopeError("SigMF 校验期间文件长度发生变化")
                }
                sha.update(data: block)
                remaining -= block.count
            }
            let hash = sha.finalize().map { String(format: "%02x", $0) }.joined()
            guard hash == expected.lowercased() else { throw ScopeError("SigMF 数据的 SHA-512 校验不通过") }
            details["sha512"] = hash
        }
        try input.seek(toOffset: UInt64((origin - base) * encoding.stride))
        var i = [Double](), q = [Double]()
        i.reserveCapacity(n)
        if encoding.complex { q.reserveCapacity(n) }
        while i.count < n {
            try Task.checkCancellation()
            let bytes = min(n - i.count, 16384) * encoding.stride
            guard let block = try input.read(upToCount: bytes), block.count == bytes else {
                throw ScopeError("SigMF 样点读取不完整")
            }
            block.withUnsafeBytes { buf in
                for k in stride(from: 0, to: bytes, by: encoding.stride) {
                    i.append(encoding.value(buf, k))
                    if encoding.complex { q.append(encoding.value(buf, k + encoding.width)) }
                }
            }
        }
        return try ScopeFrame(channels: encoding.complex ? ["I", "Q"] : ["A0"],
                              values: encoding.complex ? ["I": i, "Q": q] : ["A0": i],
                              unit: unit, startS: start, intervalS: dt, source: meta.lastPathComponent, first: origin,
                              metadata: .init(format: "sigmf", origin: "file", record: record, records: captures.count,
                                              totalSamples: stop, details: details))
    }

    /// Publish data before metadata. Exclusive links prevent a name collision
    /// from replacing either half of somebody else's recording.
    static func write(_ frame: ScopeFrame, i: String, q: String, to url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "sigmf-meta",
              let dt = frame.intervalS, let start = frame.startS, 1 / dt <= 1e12,
              i != q, let x = frame.values[i], let y = frame.values[q],
              ["V", "FS", "code", "word"].contains(frame.unit) else {
            throw ScopeError("SigMF 导出需要同一页的 I、Q 两路、已知时基和 .sigmf-meta 文件名")
        }
        let fm = FileManager.default, dst = companion(url)
        let staging = url.deletingLastPathComponent().appendingPathComponent("." + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: staging) }
        let dataFile = staging.appendingPathComponent("data")
        let metaFile = staging.appendingPathComponent("meta")
        guard fm.createFile(atPath: dataFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw ScopeError("无法建立 SigMF 输出文件")
        }
        let output = try FileHandle(forWritingTo: dataFile)
        defer { try? output.close() }
        var sha = SHA512()
        for first in stride(from: 0, to: x.count, by: 8192) {
            try Task.checkCancellation()
            let stop = min(x.count, first + 8192)
            var data = Data(capacity: 16 * (stop - first))
            for k in first..<stop {
                withUnsafeBytes(of: x[k].bitPattern.littleEndian) { data.append(contentsOf: $0) }
                withUnsafeBytes(of: y[k].bitPattern.littleEndian) { data.append(contentsOf: $0) }
            }
            sha.update(data: data)
            try output.write(contentsOf: data)
        }
        try output.synchronize()
        let hash = sha.finalize().map { String(format: "%02x", $0) }.joined()
        let global: [String: Any] = [
            "core:version": "1.2.6", "core:datatype": "cf64_le", "core:sample_rate": 1 / dt,
            "core:offset": frame.first, "core:sha512": hash, "core:recorder": "ScopeDesk",
            "core:extensions": [["name": "scopedesk", "version": "1.0.0", "optional": true]],
            "scopedesk:unit": frame.unit, "scopedesk:start_s": start
        ]
        var capture: [String: Any] = ["core:sample_start": frame.first]
        if let raw = frame.metadata.details["centerHz"], let hz = Double(raw), hz.isFinite {
            capture["core:frequency"] = hz
        }
        let header: [String: Any] = ["global": global, "captures": [capture], "annotations": []]
        try JSONSerialization.data(withJSONObject: header, options: [.prettyPrinted, .sortedKeys]).write(to: metaFile)
        guard !fm.fileExists(atPath: url.path), Darwin.link(dataFile.path, dst.path) == 0 else {
            throw ScopeError("无法新建 SigMF 文件对，请使用未占用的文件名和支持硬链接的目录")
        }
        guard Darwin.link(metaFile.path, url.path) == 0 else {
            var a = stat(), b = stat()
            if lstat(dst.path, &a) == 0, lstat(dataFile.path, &b) == 0, a.st_ino == b.st_ino, a.st_dev == b.st_dev {
                _ = Darwin.unlink(dst.path)
            }
            throw ScopeError("无法发布 SigMF 元数据，请检查输出目录及重名文件")
        }
    }
}
