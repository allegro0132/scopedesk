import CryptoKit
import Darwin
import Foundation

/// A conforming single-stream SigMF pair. The companion file is selected
/// from the metadata basename only. A capture boundary ends a timed record.
enum SigMF {
    private static let frequencyLimit = 1e12
    private static let extensionVersion = "1.0.0"

    private struct ExtensionDeclaration: Decodable {
        let scopeDesk: Bool

        private enum Field: String, CodingKey {
            case name, version, optional, unknown
            init?(stringValue: String) { self = Field(rawValue: stringValue) ?? .unknown }
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            let name = try fields.decode(String.self, forKey: .name)
            let version = try fields.decode(String.self, forKey: .version)
            let optional = try fields.decode(Bool.self, forKey: .optional)
            guard !fields.allKeys.contains(.unknown), !name.isEmpty, !version.isEmpty else {
                throw ScopeError("SigMF 扩展声明只能包含 name、version 和 optional")
            }
            scopeDesk = name == "scopedesk" && version == extensionVersion
            guard optional || scopeDesk else { throw ScopeError("该 SigMF 文件依赖尚不支持的必需扩展") }
        }
    }

    private struct ScopeDeskFields: Decodable {
        let unit: String?
        let start, residual: Double?
        enum CodingKeys: String, CodingKey {
            case unit = "scopedesk:unit", start = "scopedesk:start_s"
            case residual = "scopedesk:start_residual_s"
        }
    }

    private struct Header: Decodable {
        let global: Global
        let captures: [Capture]
        let extra: ScopeDeskFields?

        private enum Field: String, CodingKey { case global, captures, annotations }
        private enum Annotation: String, CodingKey { case at = "core:sample_start", count = "core:sample_count" }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Field.self)
            global = try fields.decode(Global.self, forKey: .global)
            let parts = global.version.split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }) else {
                throw ScopeError("SigMF 的 core:version 应为 X.Y.Z 格式")
            }
            // Never interpret an unknown extension version as voltage or time.
            extra = global.extensions?.contains(where: \.scopeDesk) == true
                ? try fields.decode(ScopeDeskFields.self, forKey: .global) : nil
            captures = try fields.decode([Capture].self, forKey: .captures)
            // Validate the required annotation array without retaining it.
            var annotations = try fields.nestedUnkeyedContainer(forKey: .annotations)
            var previous = 0
            while !annotations.isAtEnd {
                let item = try annotations.nestedContainer(keyedBy: Annotation.self)
                let start = try item.decode(Int.self, forKey: .at)
                let count = try item.decodeIfPresent(Int.self, forKey: .count) ?? 0
                guard start >= previous, count >= 0 else {
                    throw ScopeError("SigMF 标注须按起点升序排列，起点和长度不能为负")
                }
                previous = start
            }
        }
    }

    private struct Global: Decodable {
        let datatype, version: String
        let sampleRate: Double?
        let numChannels, offset, trailing: Int?
        let dataset, hash: String?
        let metadataOnly: Bool?
        let extensions: [ExtensionDeclaration]?

        enum CodingKeys: String, CodingKey {
            case datatype = "core:datatype", sampleRate = "core:sample_rate"
            case numChannels = "core:num_channels", offset = "core:offset"
            case dataset = "core:dataset", hash = "core:sha512", metadataOnly = "core:metadata_only"
            case trailing = "core:trailing_bytes", version = "core:version", extensions = "core:extensions"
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
            let fields = name.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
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
        guard meta.isFileURL, meta.pathExtension.lowercased() == "sigmf-meta",
              record > 0, first >= 0, (1...Waveform.maxSamples).contains(limit) else {
            throw ScopeError("SigMF 记录或选区无效")
        }
        let (file, size) = try handle(meta)
        defer { try? file.close() }
        guard size <= 8 * 1_048_576, let data = try file.read(upToCount: size), data.count == size,
              !data.contains(0), String(data: data, encoding: .utf8) != nil else {
            throw ScopeError("SigMF 元数据格式不正确或超过 8 MiB")
        }
        let header: Header
        do { header = try JSONDecoder().decode(Header.self, from: data) }
        catch let error as ScopeError { throw error }
        catch { throw ScopeError("SigMF 元数据缺少必填项或字段格式不正确") }
        let g = header.global
        guard (g.numChannels ?? 1) == 1, g.metadataOnly != true, g.dataset == nil,
              (g.trailing ?? 0) == 0, header.captures.allSatisfy({ ($0.headerBytes ?? 0) == 0 }) else {
            throw ScopeError("仅支持单路连续的标准 SigMF 数据文件，不能指定外部路径、帧头或额外尾部")
        }
        guard header.captures.allSatisfy({ abs($0.center ?? 0) <= frequencyLimit }) else {
            throw ScopeError("SigMF 各采集段的中心频率须在 ±10¹² Hz 以内")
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
        if let center = selected.center { details["centerHz"] = String(center) }
        var info = ScopeFrame.Metadata(format: "sigmf", origin: "file", record: record, records: captures.count,
                                       totalSamples: stop, details: details)
        var start: Double?, dt: Double?
        if header.extra?.residual != nil && (g.sampleRate == nil || header.extra?.start == nil) {
            throw ScopeError("SigMF 首点时间残差需要采样率与首点时间")
        }
        if let rate = g.sampleRate {
            guard rate > 0, rate <= frequencyLimit, (1 / rate).isFinite else { throw ScopeError("SigMF 采样率超出范围") }
            let interval = 1 / rate
            dt = interval
            if let epoch = header.extra?.start {
                // The custom anchor belongs to the first stored sample.
                // Page offsets include shifts across capture boundaries.
                let shift = origin - base
                let tail = header.extra?.residual ?? 0
                guard epoch.isFinite, tail.isFinite, abs(tail) <= ScopeFrame.correctionLimit(epoch, interval) else {
                    throw ScopeError("SigMF 首点时间残差超出精度范围")
                }
                guard Double(exactly: shift) != nil else { throw ScopeError("SigMF 分页偏移超出时间轴精度") }
                start = ScopeFrame.shiftedStart(shift, startS: epoch, intervalS: interval,
                                                residualS: tail, into: &info)
            } else {
                // Preserve the original absolute index / rate convention.
                // FMA keeps its division remainder for subsequent mixers.
                guard let sample = Double(exactly: origin), (sample / rate).isFinite else {
                    throw ScopeError("SigMF 源样点号过大，无法建立准确时间轴")
                }
                let time = sample / rate
                let tail = sample.addingProduct(-time, rate) / rate
                start = time
                if tail != 0 { info.startCorrection = .init(anchorS: time, residualS: tail) }
            }
        }
        let unit = header.extra?.unit ?? "FS"
        guard ["V", "FS", "code", "word"].contains(unit), unit == "FS" || encoding.floating else {
            throw ScopeError("SigMF 整数分量按满量程读取，其他单位需要浮点格式")
        }
        if let expected = g.hash {
            guard expected.utf8.count == 128, expected.allSatisfy({ $0.isASCII && $0.isHexDigit }) else {
                throw ScopeError("SigMF SHA-512 须为 128 位十六进制字符")
            }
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
            info.details["sha512"] = hash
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
                              metadata: info)
    }

    /// Publish data before metadata. Exclusive links prevent a name collision
    /// from replacing either half of somebody else's recording.
    static func write(_ frame: ScopeFrame, i: String, q: String, to url: URL) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "sigmf-meta",
              let dt = frame.intervalS, let start = frame.startS,
              i != q, let x = frame.values[i], let y = frame.values[q],
              ["V", "FS", "code", "word"].contains(frame.unit) else {
            throw ScopeError("SigMF 导出需要同一页的 I、Q 两路、已知时基和 .sigmf-meta 文件名")
        }
        let rate = 1 / dt
        guard rate > 0, rate <= frequencyLimit, (1 / rate).isFinite else {
            throw ScopeError("导出 SigMF 的采样率超出范围")
        }
        var capture: [String: Any] = ["core:sample_start": frame.first]
        if let raw = frame.metadata.details["centerHz"] {
            guard let hz = Double(raw), abs(hz) <= frequencyLimit else {
                throw ScopeError("导出 SigMF 的中心频率须在 ±10¹² Hz 以内")
            }
            capture["core:frequency"] = hz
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
        var global: [String: Any] = [
            "core:version": "1.2.6", "core:datatype": "cf64_le", "core:sample_rate": rate,
            "core:offset": frame.first, "core:sha512": hash, "core:recorder": "ScopeDesk",
            "core:extensions": [["name": "scopedesk", "version": extensionVersion, "optional": true]],
            "scopedesk:unit": frame.unit, "scopedesk:start_s": start
        ]
        if let tail = frame.metadata.startCorrection?.residualS, tail != 0 {
            global["scopedesk:start_residual_s"] = tail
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
