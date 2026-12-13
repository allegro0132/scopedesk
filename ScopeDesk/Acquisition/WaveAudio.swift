import Darwin
import Foundation

/// A WAV sample index always denotes a simultaneous set of channel values.
/// Scan only chunk headers and the requested page of interleaved audio.
enum WaveAudio {
    private static let bufferSize = 256 * 1024
    private static let guidTail: [UInt8] = [0,0,0x10,0,0x80,0,0,0xaa,0,0x38,0x9b,0x71]

    static func read(_ url: URL, first: Int = 0, count: Int? = nil,
                     channels: [String]? = nil) throws -> ScopeFrame {
        let limit = count ?? Waveform.maxSamples
        guard url.isFileURL, first >= 0, (1...Waveform.maxSamples).contains(limit) else {
            throw ScopeError(L("Choose a local WAV file, a nonnegative starting sample, and 1 to 2,000,000 samples per channel."))
        }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw ScopeError(L("Could not open the WAV file.")) }
        defer { Darwin.close(fd) }
        var statBefore = stat()
        guard fstat(fd, &statBefore) == 0, statBefore.st_mode & S_IFMT == S_IFREG,
              (12...(Int64(UInt32.max) + 8)).contains(statBefore.st_size) else {
            throw ScopeError(L("The WAV file must be a regular file whose size fits the RIFF format."))
        }
        let file = Source(fd: fd, size: Int(statBefore.st_size))
        let track = try file.track()
        let format = track.format
        let total = track.data.count / format.block
        guard first < total else { throw ScopeError(L("The starting sample is beyond the end of the WAV file.")) }
        let available = (0..<format.channels).map { "PCM\($0)" }
        let names = channels ?? available
        guard (1...available.count).contains(names.count), Set(names).count == names.count,
              Set(names).isSubset(of: available) else {
            throw ScopeError(L("Select distinct WAV channels from PCM0 through PCM{0}.", format.channels - 1))
        }
        let n = min(limit, total - first)
        let offsets = names.compactMap { available.firstIndex(of: $0) }.map { $0 * format.width }
        var columns = names.map { _ in [Double](repeating: 0, count: n) }
        let step = bufferSize / format.block
        for base in stride(from: 0, to: n, by: step) {
            try Task.checkCancellation()
            let amount = min(step, n - base)
            let start = track.data.lowerBound + (first + base) * format.block
            let bytes = try file.read(start, amount * format.block)
            try bytes.withUnsafeBytes { block in
                for c in offsets.indices {
                    try columns[c].withUnsafeMutableBufferPointer { dest in
                        for j in 0..<amount {
                            dest[base + j] = try format.sample(block, at: j * format.block + offsets[c])
                        }
                    }
                }
            }
        }
        var after = stat()
        guard lstat(url.path, &after) == 0, after.st_dev == statBefore.st_dev, after.st_ino == statBefore.st_ino,
              after.st_size == statBefore.st_size, after.st_ctimespec.tv_sec == statBefore.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == statBefore.st_ctimespec.tv_nsec else {
            throw ScopeError(L("The WAV file changed while it was being read."))
        }
        let meta = ScopeFrame.Metadata(format: "wav", origin: "file", totalSamples: total, details: format.details)
        return try ScopeFrame(channels: names, values: Dictionary(uniqueKeysWithValues: zip(names, columns)),
                              unit: "FS", startS: Double(first) / Double(format.rate),
                              intervalS: 1 / Double(format.rate), source: url.lastPathComponent, first: first,
                              metadata: meta)
    }

    private struct Source {
        let fd: Int32
        let size: Int

        /// Bound every read, including malformed chunk lengths. A regular
        /// file can still be truncated between stat and pread.
        func read(_ start: Int, _ count: Int) throws -> Data {
            guard (1...bufferSize).contains(count), start >= 0, start <= size - count else {
                throw ScopeError(L("A WAV chunk is truncated."))
            }
            var result = Data(count: count)
            try result.withUnsafeMutableBytes { raw in
                var copied = 0
                while copied < count {
                    let n = pread(fd, raw.baseAddress!.advanced(by: copied), count - copied, off_t(start + copied))
                    if n < 0 && errno == EINTR { continue }
                    guard n > 0 else { throw ScopeError(L("The WAV data is incomplete.")) }
                    copied += n
                }
            }
            return result
        }

        func track() throws -> (format: Format, data: Range<Int>) {
            let riff = try read(0, 12)
            guard riff.prefix(4).elementsEqual("RIFF".utf8), riff.suffix(4).elementsEqual("WAVE".utf8) else {
                throw ScopeError(L("Only little-endian RIFF/WAVE audio is supported."))
            }
            guard riff.wav32(4) == size - 8 else { throw ScopeError(L("The WAV file size does not match the RIFF header.")) }
            var format: Format?, data: Range<Int>?, fact: Int?
            var start = 12, chunks = 0
            while start < size {
                try Task.checkCancellation()
                chunks += 1
                guard chunks <= 65_536 else { throw ScopeError(L("The WAV file contains too many top-level chunks.")) }
                let header = try read(start, 8)
                let id = String(decoding: header.prefix(4), as: UTF8.self)
                let length = header.wav32(4)
                start += 8
                guard length <= size - start else { throw ScopeError(L("A WAV chunk is truncated or extends beyond the file.")) }
                switch id {
                case "fmt ":
                    guard format == nil, length >= 16 else { throw ScopeError(L("The WAV format chunk is incomplete or appears more than once.")) }
                    format = try Format(read(start, min(length, 40)), length: length)
                case "fact":
                    guard fact == nil, length >= 4 else { throw ScopeError(L("The WAV fact chunk is incomplete or appears more than once.")) }
                    fact = try read(start, 4).wav32(0)
                case "data":
                    guard let format, data == nil, length > 0, length.isMultiple(of: format.block) else {
                        throw ScopeError(L("WAV requires a format chunk and a single nonempty data chunk aligned to complete audio frames."))
                    }
                    data = start..<(start + length)
                default: break
                }
                start += length
                // Some PCM writers omit only the last odd data pad byte and
                // exclude it from RIFF length. Never waive actual sample data.
                if length % 2 != 0 && !(id == "data" && start == size) {
                    guard start < size else { throw ScopeError(L("An odd-sized WAV chunk is missing its padding byte.")) }
                    start += 1
                }
            }
            guard let format, let data else { throw ScopeError(L("The WAV file is missing its format or data chunk.")) }
            // Uncompressed length is unambiguous. Some writers put the
            // total number of scalar samples, others the frame count in fact.
            if let fact, fact != data.count / format.block && fact != data.count / format.width {
                throw ScopeError(L("The sample count in the WAV fact chunk does not match the audio data."))
            }
            return (format, data)
        }
    }

    private struct Format {
        let rate, channels, block, width, validBits: Int
        let floating: Bool
        let channelMask: Int?
        let padding: Int
        let scale: Double

        init(_ data: Data, length: Int) throws {
            var tag = data.wav16(0)
            channels = data.wav16(2)
            rate = data.wav32(4)
            block = data.wav16(12)
            let bits = data.wav16(14)
            guard (1...8).contains(channels), rate > 0,
                  length == 16 || (length >= 18 && data.wav16(16) == length - 18) else {
                throw ScopeError(L("Invalid WAV channel count, sample rate, or format extension length."))
            }
            if tag == 0xfffe {
                guard length >= 40, data[28..<40].elementsEqual(guidTail) else {
                    throw ScopeError(L("Invalid WAVE_FORMAT_EXTENSIBLE descriptor or subformat GUID."))
                }
                tag = data.wav32(24)
                validBits = data.wav16(18)
                channelMask = data.wav32(20)
            } else {
                validBits = bits
                channelMask = nil
            }
            guard (tag == 1 && [8,16,24,32].contains(bits)) || (tag == 3 && [32,64].contains(bits)) else {
                throw ScopeError(L("WAV supports 8-, 16-, 24-, and 32-bit integer PCM and 32- or 64-bit IEEE floating-point samples."))
            }
            width = bits / 8
            guard (1...bits).contains(validBits), block == channels * width, data.wav32(8) == block * rate else {
                throw ScopeError(L("The WAV bit depth, block alignment, or byte rate is invalid."))
            }
            floating = tag == 3
            padding = floating ? 0 : (1 << (bits - validBits)) - 1
            scale = floating ? 1 : 1 / Double(1 << (bits - 1))
        }

        var details: [String: String] {
            var values = ["encoding": floating ? "float" : "pcm", "sampleRateHz": String(rate),
                          "bitsPerSample": String(width * 8), "validBitsPerSample": String(validBits),
                          "sourceChannels": String(channels), "blockAlign": String(block),
                          "extensible": String(channelMask != nil)]
            if let channelMask { values["channelMask"] = String(format: "0x%08X", UInt32(channelMask)) }
            return values
        }

        func sample(_ bytes: UnsafeRawBufferPointer, at i: Int) throws -> Double {
            if floating {
                if width == 4 {
                    let raw = bytes.loadUnaligned(fromByteOffset: i, as: UInt32.self)
                    return Double(Float(bitPattern: UInt32(littleEndian: raw)))
                }
                let raw = bytes.loadUnaligned(fromByteOffset: i, as: UInt64.self)
                return Double(bitPattern: UInt64(littleEndian: raw))
            }
            let integer: Int
            switch width {
            case 1: integer = Int(bytes[i]) - 128
            case 2: integer = Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int16.self)))
            case 3:
                let high = Int(Int8(bitPattern: bytes[i + 2]))
                integer = (high << 16) | (Int(bytes[i + 1]) << 8) | Int(bytes[i])
            default: integer = Int(Int32(littleEndian: bytes.loadUnaligned(fromByteOffset: i, as: Int32.self)))
            }
            guard integer & padding == 0 else { throw ScopeError(L("The unused low bits in extensible WAV PCM must be zero.")) }
            return Double(integer) * scale
        }
    }

    /// Float64 preserves the exact ScopeFrame bit patterns, including signed
    /// zero and amplitudes outside ±1 FS. A new file starts at sample zero.
    static func write(_ frame: ScopeFrame, to url: URL) throws {
        let channels = frame.channels.count
        guard url.isFileURL, frame.unit == "FS", (1...8).contains(channels), let dt = frame.intervalS else {
            throw ScopeError(L("WAV export requires a local destination and 1 to 8 full-scale (FS) channels with a known sample rate."))
        }
        let block = 8 * channels
        let hz = 1 / dt, rounded = hz.rounded()
        guard rounded >= 1, rounded <= Double(Int(UInt32.max) / block), abs(hz - rounded) <= 8 * hz.ulp else {
            throw ScopeError(L("WAV requires an integer sample rate in Hz and a byte rate that fits in 32 bits."))
        }
        let rate = Int(rounded), size = frame.count * block
        let extended = channels > 2
        let fmtLength = extended ? 40 : 18
        var header = Data()
        func text(_ id: String) { header.append(contentsOf: id.utf8) }
        func u16(_ n: Int) { withUnsafeBytes(of: UInt16(n).littleEndian) { header.append(contentsOf: $0) } }
        func u32(_ n: Int) { withUnsafeBytes(of: UInt32(n).littleEndian) { header.append(contentsOf: $0) } }
        text("RIFF"); u32(4 + 8 + fmtLength + 12 + 8 + size); text("WAVE")
        text("fmt "); u32(fmtLength); u16(extended ? 0xfffe : 3); u16(channels)
        u32(rate); u32(rate * block); u16(block); u16(64); u16(extended ? 22 : 0)
        if extended {
            // The selection may have changed channel order. Preserve stream
            // order without assigning speakers to arbitrary measurement inputs.
            u16(64); u32(0); u32(3); header.append(contentsOf: guidTail)
        }
        text("fact"); u32(4); u32(frame.count)
        text("data"); u32(size)

        let temp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).partial")
        let fd = Darwin.open(temp.path, O_WRONLY | O_CLOEXEC | O_NOFOLLOW | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw ScopeError(L("Could not create the WAV file in the destination folder.")) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close(); Darwin.unlink(temp.path) }
        try file.write(contentsOf: header)
        let step = bufferSize / block
        let columns = frame.channels.map { frame.values[$0]! }
        for start in stride(from: 0, to: frame.count, by: step) {
            try Task.checkCancellation()
            try autoreleasepool {
                let count = min(step, frame.count - start)
                var chunk = Data(count: count * block)
                chunk.withUnsafeMutableBytes { raw in
                    for (i, values) in columns.enumerated() {
                        for j in 0..<count {
                            let sample = values[start + j].bitPattern.littleEndian
                            raw.storeBytes(of: sample, toByteOffset: j * block + i * 8, as: UInt64.self)
                        }
                    }
                }
                try file.write(contentsOf: chunk)
            }
        }
        try file.synchronize()
        try file.close()
        try Task.checkCancellation()
        guard Darwin.rename(temp.path, url.path) == 0 else { throw ScopeError(L("Could not save the WAV file.")) }
    }
}

private extension Data {
    func wav16(_ i: Int) -> Int {
        withUnsafeBytes { Int(UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt16.self))) }
    }

    func wav32(_ i: Int) -> Int {
        withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: i, as: UInt32.self))) }
    }
}
