import AudioToolbox
import Foundation

/// Little-endian fixtures constructed independently of WaveAudio.write.
private enum Fixture {
    static func le(_ x: Int, _ count: Int) -> [UInt8] {
        (0..<count).map { UInt8(truncatingIfNeeded: x >> ($0 * 8)) }
    }

    static func value(_ bytes: Data, _ offset: Int, _ n: Int) -> Int {
        bytes[offset..<(offset+n)].reversed().reduce(0) { ($0 << 8) | Int($1) }
    }

    static func fmt(_ bits: Int, channels: Int = 1, tag: Int = 1, valid: Int? = nil,
                    mask: Int = 0, rate: Int = 48_000) -> [UInt8] {
        let block = bits / 8 * channels
        var b = le(valid == nil ? tag : 65534, 2) + le(channels, 2) + le(rate, 4)
        b += le(block * rate, 4) + le(block, 2) + le(bits, 2)
        if let valid {
            b += le(22, 2) + le(valid, 2) + le(mask, 4) + le(tag, 4)
            b += [0,0,0x10,0,0x80,0,0,0xaa,0,0x38,0x9b,0x71]
        }
        return b
    }

    static func chunk(_ id: String, _ bytes: [UInt8]) -> [UInt8] {
        Array(id.utf8) + le(bytes.count, 4) + bytes + (bytes.count % 2 == 0 ? [] : [0])
    }

    static func riff(_ chunks: [UInt8]) -> Data {
        Data(Array("RIFF".utf8) + le(chunks.count + 4, 4) + Array("WAVE".utf8) + chunks)
    }

    static func wave(_ format: [UInt8], samples: [UInt8]) -> Data {
        riff(chunk("JUNK", [4,5,6]) + chunk("fmt ", format) + chunk("data", samples) + chunk("LIST", [1,2]))
    }
}

@main enum WaveAudioTests {
    static func check(_ test: @autoclosure () throws -> Bool, line: UInt = #line) throws {
        if try !test() { throw ScopeError("WaveAudioTests.swift:\(line)") }
    }

    private static func reject(_ work: () throws -> Void, line: UInt = #line) {
        do {
            try work()
            fatalError("invalid WAV accepted on line \(line)")
        } catch is ScopeError {} catch { fatalError("unexpected error: \(error)") }
    }

    private static func pcm(_ url: URL) throws {
        for bits in [8,16,24,32] {
            let edge = 1 << (bits - 1), add = bits == 8 ? 128 : 0
            let signed = [-edge, -1, 0, 1, edge - 1]
            let bytes = signed.flatMap { Fixture.le($0 + add, bits / 8) }
            try Fixture.wave(Fixture.fmt(bits), samples: bytes).write(to: url)
            let f = try WaveAudio.read(url)
            try check(f.count == 5 && f.metadata.totalSamples == 5 && f.unit == "FS" && f.first == 0)
            try check(f.source == url.lastPathComponent && f.channels == ["PCM0"] && f.metadata.format == "wav")
            try check(f.intervalS == 1.0 / 48_000 && f.startS == 0 && f.metadata.details["encoding"] == "pcm")
            try check(f.values["PCM0"] == signed.map { Double($0) / Double(edge) })
            let last = try WaveAudio.read(url, first: 3, count: 999)
            try check(last.count == 2 && last.startS == 3.0 / 48_000 && last.first == 3)
            try check(last.values["PCM0"] == Array(f.values["PCM0"]!.suffix(2)))
        }
        let body = Fixture.chunk("fmt ", Fixture.fmt(8)) + Fixture.chunk("data", [0,128,255])
        try Fixture.riff(Array(body.dropLast())).write(to: url)
        try check(try WaveAudio.read(url).values["PCM0"] == [-1,0,127.0/128])
    }

    private static func extensible(_ url: URL) throws {
        // 20 valid bits, left aligned in 24-bit containers. The requested
        // window crosses a 256 KiB read boundary and reverses channel order.
        let fmt = Fixture.fmt(24, channels: 6, valid: 20, mask: 63)
        let frames = 18_137
        var samples = [UInt8]()
        for i in 0..<(frames * 6) { samples += Fixture.le((i - 60_000) << 4, 3) }
        try Fixture.wave(fmt, samples: samples).write(to: url)
        let f = try WaveAudio.read(url, first: 123, count: 16_000, channels: ["PCM5", "PCM2"])
        try check(f.channels == ["PCM5","PCM2"] && f.count == 16_000 && f.first == 123)
        try check(f.metadata.details["channelMask"] == "0x0000003F" && f.metadata.details["extensible"] == "true")
        try check(f.metadata.details["validBitsPerSample"] == "20" && f.metadata.details["bitsPerSample"] == "24")
        try check(f.metadata.details["sourceChannels"] == "6" && f.metadata.totalSamples == frames)
        for c in [5,2] {
            let column = f.values["PCM\(c)"]!
            for i in column.indices {
                try check(column[i] == Double((123 + i) * 6 + c - 60_000) / 524_288)
            }
        }
        samples[0] |= 1
        try Fixture.wave(fmt, samples: samples).write(to: url)
        reject { _ = try WaveAudio.read(url) }
        try check(try WaveAudio.read(url, first: 1, channels: ["PCM0"]).first == 1)
        try check(try WaveAudio.read(url, count: 2, channels: ["PCM5"]).count == 2)
    }

    private static func floating(_ url: URL) throws {
        let values: [Float] = [-1.375, -0.0, 0.25, 1.5]
        for format in [Fixture.fmt(32, tag: 3), Fixture.fmt(32, tag: 3) + [0,0],
                       Fixture.fmt(32, tag: 3, valid: 32)] {
            let samples = values.flatMap { Fixture.le(Int($0.bitPattern), 4) }
            try Fixture.wave(format, samples: samples).write(to: url)
            let f = try WaveAudio.read(url)
            try check(f.metadata.details["encoding"] == "float")
            try check(f.values["PCM0"]?.map(\.bitPattern) == values.map { Double($0).bitPattern })
        }
        let double = [Double.pi, -2.25, -.leastNonzeroMagnitude]
        let samples = double.flatMap { Fixture.le(Int(truncatingIfNeeded: $0.bitPattern), 8) }
        try Fixture.wave(Fixture.fmt(64, tag: 3, valid: 64), samples: samples).write(to: url)
        try check(try WaveAudio.read(url).values["PCM0"]?.map(\.bitPattern) == double.map(\.bitPattern))
    }

    private static func trace(channels: Int, rate: Double? = 44_100, unit: String = "FS") throws -> ScopeFrame {
        let names = (0..<channels).reversed().map { "CH\($0)" }
        var columns = [String: [Double]]()
        for (i, key) in names.enumerated() {
            columns[key] = [Double(i), -0.0, Double.leastNonzeroMagnitude, 1.0.nextUp, -1.25, 2.5, -Double.pi]
        }
        return try ScopeFrame(channels: names, values: columns, unit: unit, startS: rate == nil ? nil : 1.25,
                              intervalS: rate.map { 1 / $0 }, source: "test", first: 8,
                              metadata: .init(format: "wav", origin: "test", totalSamples: 15))
    }

    private static func roundtrip(_ url: URL) throws {
        for n in 1...8 {
            let f = try trace(channels: n)
            try WaveAudio.write(f, to: url)
            try systemFormat(url, channels: n)
            let data = try Data(contentsOf: url)
            let fmt = n > 2 ? 40 : 18
            try check(Fixture.value(data, 4, 4) == data.count - 8 && data.count == 40 + fmt + f.count * 8 * n)
            try check(Fixture.value(data, 16, 4) == fmt && Fixture.value(data, 20, 2) == (n > 2 ? 65534 : 3))
            try check(Fixture.value(data, 24, 4) == 44_100 && Fixture.value(data, 28, 4) == 44_100 * 8 * n)
            try check(Fixture.value(data, 32, 2) == n * 8 && Fixture.value(data, 34, 2) == 64)
            try check(data[(20 + fmt)..<(24 + fmt)].elementsEqual("fact".utf8))
            try check(Fixture.value(data, 28 + fmt, 4) == f.count)
            try check(Fixture.value(data, 36 + fmt, 4) == f.count * 8 * n)
            let decoded = try WaveAudio.read(url)
            try check(decoded.channels.count == n && decoded.startS == 0 && decoded.first == 0)
            try check(decoded.intervalS == f.intervalS && decoded.metadata.details["bitsPerSample"] == "64")
            for (i, key) in f.channels.enumerated() {
                let original = f.values[key]!.map(\.bitPattern)
                try check(decoded.values["PCM\(i)"]!.map(\.bitPattern) == original)
                for j in original.indices {
                    let offset = 40 + fmt + (i + j * n) * 8
                    try check(UInt64(truncatingIfNeeded: Fixture.value(data, offset, 8)) == original[j])
                }
            }
        }
        let old = try Data(contentsOf: url)
        for f in try [trace(channels: 9), trace(channels: 2, rate: nil), trace(channels: 1, rate: 44_100.25),
                      trace(channels: 1, unit: "V"), trace(channels: 8, rate: 100e6)] {
            reject { try WaveAudio.write(f, to: url) }
        }
        try check(try Data(contentsOf: url) == old)
        for first in [-1,7,Int.max] { reject { _ = try WaveAudio.read(url, first: first) } }
        for count in [0,-1,2_000_001,Int.max] { reject { _ = try WaveAudio.read(url, count: count) } }
        for channels in [[], ["PCM9"], ["pcm1"], ["PCM0","PCM0"], ["PCM00"]] {
            reject { _ = try WaveAudio.read(url, channels: channels) }
        }
    }

    /// Exercise a second WAV reader without opening or rendering any audio device.
    private static func systemFormat(_ url: URL, channels: Int) throws {
        var id: AudioFileID?
        let status = AudioFileOpenURL(url as CFURL, .readPermission, 0, &id)
        guard status == noErr, let id else { throw ScopeError("AudioFileOpenURL \(status), \(channels) channels") }
        defer { AudioFileClose(id) }
        var format = AudioStreamBasicDescription()
        var length = UInt32(MemoryLayout.size(ofValue: format))
        try check(AudioFileGetProperty(id, kAudioFilePropertyDataFormat, &length, &format) == noErr)
        try check(format.mFormatID == kAudioFormatLinearPCM && format.mFormatFlags & kAudioFormatFlagIsFloat != 0)
        try check(format.mBitsPerChannel == 64 && format.mChannelsPerFrame == channels && format.mSampleRate == 44100)
    }

    private static func invalid(_ url: URL) throws {
        func bad(_ data: Data, line: UInt = #line) throws {
            try data.write(to: url)
            reject({ _ = try WaveAudio.read(url) }, line: line)
        }
        let p = Fixture.fmt(16)
        let fmt = Fixture.chunk("fmt ", p), payload = Fixture.chunk("data", [1,2])
        let typed = Fixture.fmt(24, channels: 1, valid: 20)
        let valid = Fixture.riff(fmt + payload)
        for count in 0..<valid.count { try bad(valid.prefix(count)) }
        for byte in [0,4,8,16,20,22,24,28,32,34,40] {
            var copy = valid
            copy[byte] ^= 0xff
            try bad(copy)
        }
        for extra in [fmt, payload, Fixture.chunk("fact", [2,0,0,0]), Fixture.chunk("fact", [0,0,0]),
                      Array("JUNK".utf8) + [255,255,255,255],
                      Array("junk".utf8) + [1,0,0,0,1], [1,2,3]] {
            try bad(Fixture.riff(fmt + payload + extra))
        }
        for b in [payload + fmt, fmt, payload, fmt + Fixture.chunk("data", []),
                  fmt + Fixture.chunk("data", [1]), fmt + Array("data".utf8) + [255,255,255,255]] {
            try bad(Fixture.riff(b))
        }
        for f in [Fixture.fmt(32, tag: 6), Fixture.fmt(8, channels: 9), Fixture.fmt(16, channels: 0),
                  Fixture.fmt(16, rate: 0), Fixture.fmt(64), Fixture.fmt(16, tag: 3), Array(p.dropLast()),
                  p + [0], p + [5,0], Fixture.fmt(24, valid: 0), Fixture.fmt(24, valid: 25),
                  Fixture.fmt(24, tag: 0x10001, valid: 24), Array(typed.prefix(38))] {
            try bad(Fixture.wave(f, samples: [UInt8](repeating: 0, count: 72)))
        }
        for byte in [16,17,24,25,26,28,31,35,39] {
            var copy = typed
            copy[byte] ^= 0xff
            try bad(Fixture.wave(copy, samples: [0,0,0]))
        }
        for x in [Double.nan, .infinity, -.infinity, .greatestFiniteMagnitude] {
            try bad(Fixture.wave(Fixture.fmt(64, tag: 3), samples: Fixture.le(Int(truncatingIfNeeded: x.bitPattern), 8)))
        }
        try bad(Fixture.wave(Fixture.fmt(32, tag: 3), samples: Fixture.le(Int(Float.nan.bitPattern), 4)))
    }

    /// A sparse, multi-page source. Even --large never holds a second page
    /// while re-reading the tail of the exported file.
    private static func paged(_ url: URL, large: Bool) throws {
        let total = 2_000_023, block = 64
        let format = Fixture.chunk("fmt ", Fixture.fmt(64, channels: 8, tag: 3, valid: 64))
        var header = Array("RIFF".utf8) + Fixture.le(4 + format.count + 8 + total * block, 4)
        header += Array("WAVE".utf8) + format + Array("data".utf8) + Fixture.le(total * block, 4)
        try Data(header).write(to: url)
        let file = try FileHandle(forWritingTo: url)
        try file.seek(toOffset: UInt64(header.count + total * block - 8))
        try file.write(contentsOf: Data(Fixture.le(Int(0.875.bitPattern), 8)))
        try file.close()
        let end = try WaveAudio.read(url, first: 2_000_000, channels: ["PCM7","PCM0"])
        try check(end.count == 23 && end.values["PCM7"]?.last == 0.875 && end.values["PCM0"]?.last == 0)
        try check(end.metadata.totalSamples == total && end.startS == 2_000_000.0 / 48_000)
        if large {
            let full = try WaveAudio.read(url, first: 23)
            try check(full.channels.count == 8 && full.count == 2_000_000)
            try WaveAudio.write(full, to: url)
            let last = try WaveAudio.read(url, first: 1_999_999)
            try check(last.values["PCM7"] == [0.875] && last.values["PCM6"] == [0])
        }
    }

    static func main() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("audio.wav")
        try pcm(url)
        try extensible(url)
        try floating(url)
        try roundtrip(url)
        try invalid(url)
        try paged(url, large: CommandLine.arguments.contains("--large"))
        try check(try fm.contentsOfDirectory(atPath: dir.path) == ["audio.wav"])
        print("WAV: PCM 8/16/24/32, float 32/64, extensible, multichannel paging, malformed streams and lossless export passed")
    }
}
