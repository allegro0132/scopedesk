import Foundation

/// Independent transmitter model for offline tests. CRCs use polynomial
/// long division, not the decoder's two running shift registers.
private struct FDVector {
    static let sizes = [0,1,2,3,4,5,6,7,8,12,16,20,24,32,48,64]
    var wire = [UInt8]()
    var dynamic = [Int](), fixed = [Int]()
    let brs: Bool
    var switchIndex = 0, delimiter = 0

    init(_ id: Int, extended: Bool = false, brs: Bool = true, esi: Bool = false, bytes: [Int] = [],
         rrs: UInt8 = 0, srr: UInt8 = 1, reserved: UInt8 = 0, sbcMask: Int = 0, crcMask: Int = 0) {
        self.brs = brs
        func bits(_ value: Int, _ count: Int) -> [UInt8] {
            (0..<count).reversed().map { UInt8((value >> $0) & 1) }
        }
        var body: [UInt8] = [0]
        if extended { body += bits(id >> 18, 11) + [srr,1] + bits(id,18) + [rrs] }
        else { body += bits(id,11) + [rrs,0] }
        body += [1, reserved]
        let brsIndex = body.count
        body += [brs ? 1 : 0, esi ? 1 : 0] + bits(Self.sizes.firstIndex(of: bytes.count)!, 4)
        for v in bytes { body += bits(v, 8) }
        for (i, bit) in body.enumerated() {
            if wire.count >= 5 && Set(wire.suffix(5)).count == 1 {
                dynamic.append(wire.count)
                wire.append(1 - wire.last!)
            }
            if i == brsIndex { switchIndex = wire.count }
            wire.append(bit)
        }
        let sbc = [0,3,6,5,12,15,10,9][dynamic.count % 8] ^ sbcMask
        let powers = bytes.count <= 16 ? [17,16,14,13,11,6,4,3,1,0] : [21,20,13,11,7,4,3,0]
        let n = powers[0]
        var work = wire + bits(sbc,4) + [UInt8](repeating: 0, count: n)
        // Adding the initial remainder 100...0 shifted left by the message
        // length toggles the leading coefficient of the dividend.
        work[0] ^= 1
        for i in 0..<(work.count - n) where work[i] != 0 {
            for power in powers { work[i + n - power] ^= 1 }
        }
        let crc = zip(work.suffix(n), bits(crcMask, n)).map(^)
        for (i, bit) in (bits(sbc,4) + crc).enumerated() {
            if i % 4 == 0 {
                fixed.append(wire.count)
                wire.append(1 - wire.last!)
            }
            wire.append(bit)
        }
        delimiter = wire.count
        wire += [1,0,1] + [UInt8](repeating: 1, count: 7)
    }

    func samples(_ nominal: Double = 20, _ fast: Double = 5,
                 samplePoint: Double = 0.8, dataPoint: Double = 0.6) -> [UInt8] {
        var output = [UInt8]()
        var time = 0.0
        for (i, bit) in wire.enumerated() {
            if !brs || i < switchIndex || i > delimiter { time += nominal }
            else if i == switchIndex { time += nominal * samplePoint + fast * (1 - dataPoint) }
            else if i == delimiter { time += fast * dataPoint + nominal * (1 - samplePoint) }
            else { time += fast }
            output += repeatElement(bit, count: Int(time.rounded()) - output.count)
        }
        return output
    }
}

@main
private enum CANFDTests {
    static func check(_ value: @autoclosure () throws -> Bool, _ info: String = "", line: Int = #line) throws {
        if try !value() { throw ScopeError("CANFDTests.swift:\(line) failed \(info)") }
    }

    static func rejects<T>(_ action: @autoclosure () throws -> T, line: Int = #line) throws {
        do { _ = try action() } catch { return }
        throw ScopeError("CANFDTests.swift:\(line) invalid input accepted")
    }

    static let idle = [UInt8](repeating: 1, count: 320)
    static let normal = FDVector(0x123, brs: false, bytes: Array(0..<12))
    static let fast = FDVector(0x18daf110, extended: true, esi: true, bytes: Array(0..<20))

    static func read(_ bits: [UInt8], rate: Double = 10e6, baud: Double? = nil, data: Double? = nil,
                     offset: Int = 0, limit: Int = 256) throws -> LogicOutput {
        let options = LogicOptions(bus: .canfd, baud: baud, dataBaud: data)
        let output = try LogicDecode.canFD(LogicSignal(bits: bits, rateHz: rate), options: options,
                                          offset: offset, limit: limit)
        try check(output.confidence >= 0 && output.confidence <= 1)
        try check(output.errorCount <= output.total && output.events.count <= limit)
        for item in output.events {
            try check(item.first >= 0 && item.count > 0 && item.first + item.count <= bits.count)
        }
        return output
    }

    static func one(_ v: FDVector) throws -> LogicEvent {
        let output = try read(idle + v.samples() + idle, baud: 500e3, data: 2e6)
        try check(output.total == 1, String(describing: output))
        return output.events[0]
    }

    static func example() throws {
        guard let bits = LogicDecode.canFDExample()["A0"] else { throw ScopeError("Missing CAN FD example") }
        try check(bits.count == 6265 && bits == idle + normal.samples() + idle + fast.samples() + idle)
        let output = try read(bits)
        try check(output.total == 2 && output.errorCount == 0 && output.confidence >= 0.95, "\(output)")
        try check(output.baud == 500_000 && output.details["dataBaud"] == "2000000", "\(output)")
        try check(output.details["baudSource"] == "crc" && output.details["dataBaudSource"] == "crc")
        let a = output.events[0], b = output.events[1]
        try check(a.first == 320 && a.count == 3320 && a.fields["id"] == "0x123")
        try check(a.fields["brs"] == "0" && a.fields["esi"] == "0" && a.fields["dlc"] == "9")
        try check(a.fields["crc"] == "0x17058" && a.fields["crcBits"] == "17" && a.bytes == Array(0..<12))
        try check(a.fields["dataBaud"] == "500000" && a.fields["fixedStuffBits"] == "6")
        try check(b.first == 3960 && b.count == 1985 && b.fields["id"] == "0x18DAF110")
        try check(b.fields["brs"] == "1" && b.fields["esi"] == "1" && b.fields["dlc"] == "11")
        try check(b.fields["crc"] == "0x024649" && b.fields["crcBits"] == "21" && b.bytes == Array(0..<20))
        try check(b.fields["dataBaud"] == "2000000" && b.fields["fixedStuffBits"] == "7")
        try check(b.fields["brsSamples"] == "18.0" && b.fields["ack"] == "true")
        try check(try read(bits, baud: 500e3, data: 2e6).events == output.events)
        try check(try read(bits, baud: 500e3).events == output.events)
        try check(try read(bits, data: 2e6).events == output.events)
        let page = try read(bits, offset: 1, limit: 1)
        try check(page.events == [b] && page.total == 2 && page.confidence == output.confidence)
        let onlyStats = try read(bits, limit: 0)
        try check(onlyStats.events.isEmpty && onlyStats.total == 2 && onlyStats.details == output.details)
        let single = try read(normal.samples())
        try check(single.total == 1 && single.events[0].first == 0 && single.events[0].count == 3320)
        try check(single.baud == 500e3 && single.details["dataBaudSource"] == "nominal")
    }

    static func independentVectors() throws {
        // The two published Digilent WaveForms examples linked in CANFD.md
        // specify both the stuff-count code and the resulting checksum.
        let a = FDVector(0x0fb << 18, extended: true, bytes: Array(1...11) + [0])
        let b = FDVector(0x0fb, esi: true, bytes: Array(1...17) + [0,0,0])
        for (vector, crc, sbc) in [(a,"0x060C8","0xA"), (b,"0x0FE16D","0x6")] {
            let result = try read(idle + vector.samples(20,10) + idle)
            try check(result.total == 1 && result.errorCount == 0 && result.baud == 500e3, "\(result)")
            let e = result.events[0]
            try check(result.details["dataBaud"] == "1000000")
            try check(e.fields["crc"] == crc && e.fields["expectedCRC"] == crc && e.fields["sbc"] == sbc)
        }
    }

    static func formats() throws {
        for code in 0...15 {
            let n = FDVector.sizes[code]
            for extended in [false,true] {
                for brs in [false,true] {
                    for esi in [false,true] {
                        let bytes = (0..<n).map { (code * 29 + $0 * 67) & 255 }
                        let frame = FDVector(extended ? 0x1fffffff : 0, extended: extended,
                                             brs: brs, esi: esi, bytes: bytes)
                        let event = try one(frame)
                        try check(event.kind == "data" && event.errors.isEmpty && event.bytes == bytes, "\(event)")
                        try check(event.fields["format"] == (extended ? "extended" : "standard"))
                        try check(event.fields["dlc"] == String(code) && event.fields["length"] == String(n))
                        try check(event.fields["crcBits"] == (n <= 16 ? "17" : "21"))
                        try check(event.fields["stuffBits"] == String(frame.dynamic.count))
                        try check(event.fields["stuffCount"] == String(frame.dynamic.count % 8))
                        try check(event.fields["wireBits"] == String(frame.wire.count))
                        try check(event.count == frame.samples().count)
                    }
                }
            }
        }
        let terminal = FDVector(1, bytes: [0x1f])
        let last = terminal.fixed[0]
        try check(terminal.wire[(last-5)..<last].allSatisfy { $0 == 1 } && terminal.wire[last] == 0)
        try check(try one(terminal).errors.isEmpty)
        let stuffed = FDVector(0, bytes: [Int](repeating: 0, count: 64))
        try check(try one(stuffed).errors.isEmpty && stuffed.dynamic.count >= 100)
        try check(try one(FDVector(0, extended: true, srr: 0)).errors.isEmpty)
    }

    static func timing() throws {
        let cases: [(Double, Double, Double)] = [(10e6,500e3,2e6), (10e6,250e3,2e6), (40e6,1e6,8e6),
            (12e6,1e6,3e6), (20e6,125e3,1e6), (10e6,400e3,1.6e6), (10e6,315e3,1.9e6),
            (10e6,500e3,500e3)]
        for (rate, slow, data) in cases {
            let n = rate / slow, d = rate / data
            for (sp, dp) in [(0.8,0.8),(0.8,0.6),(0.75,0.65),(1.0,1.0),(0.0,0.0)] {
                let input = fast.samples(n, d, samplePoint: sp, dataPoint: dp)
                let explicit = try read(idle + input + idle, rate: rate, baud: slow, data: data)
                try check(explicit.total == 1 && explicit.errorCount == 0, "manual \(n) \(d) \(sp) \(dp) \(explicit)")
                let auto = try read(idle + input + idle, rate: rate)
                let description = "auto \(n) \(d) \(sp) \(dp) \(auto)"
                try check(auto.total == 1 && auto.errorCount == 0 && auto.confidence > 0.9, description)
                try check(abs((auto.baud ?? 0) / slow - 1) < 0.02, description)
                try check(abs((Double(auto.details["dataBaud"] ?? "") ?? 0) / data - 1) < 0.02, description)
                try check(auto.events[0].bytes == Array(0..<20), description)
            }
        }
        let wrong = try read(idle + fast.samples() + idle, baud: 500e3, data: 1e6)
        try check(wrong.confidence < 0.5 && wrong.errorCount == 1)
        let other = try read(LogicDecode.canExample()["A0"]!, baud: 500e3, data: 2e6)
        try check(other.total == 0 && other.details["classicHeaders"] == "2")
        var delayed = fast
        delayed.wire.insert(1, at: delayed.delimiter + 1)
        try check(try one(delayed).fields["crcDelimiterBits"] == "2")
        var overlap = fast
        overlap.wire.insert(0, at: overlap.delimiter + 1)
        let e = try one(overlap)
        try check(e.fields["ackBits"] == "2" && e.errors.isEmpty, "\(e)")
    }

    static func corrupted() throws {
        for (frame, cause) in [
            (FDVector(0x345, bytes: [0xff], crcMask: 1), "crc"),
            (FDVector(0x345, extended: true, bytes: Array(0..<32), crcMask: 1 << 20), "crc"),
            (FDVector(0x345, sbcMask: 3), "stuffCount"), (FDVector(0x345, sbcMask: 1), "parity"),
            (FDVector(0x345, rrs: 1), "rrs"), (FDVector(0x345, brs: false, reserved: 1), "reserved")] {
            let event = try one(frame)
            try check(event.errors == [cause], "\(cause) \(event)")
        }
        for index in fast.fixed {
            var v = fast
            v.wire[index] ^= 1
            let e = try one(v)
            try check(e.errors == ["fixedStuff"] && e.fields["crcOK"] == "true", "\(index) \(e)")
        }
        var dynamic = normal
        dynamic.wire[normal.dynamic[0]] ^= 1
        try check(try one(dynamic).errors == ["stuff"])
        for (i,error) in [(0,"crcDelimiter"), (1,"noAck"), (5,"eof")] {
            var t = fast
            t.wire[t.delimiter + i] ^= 1
            let e = try one(t)
            try check(e.errors == [error], "\(error) \(e)")
        }
        var badDelimiter = fast
        badDelimiter.wire.insert(contentsOf: [0,0], at: fast.delimiter + 1)
        try check(try one(badDelimiter).errors.contains("ackDelimiter"))
        let damaged = FDVector(42, bytes: [1,2,3], crcMask: 1)
        let both = try read(idle + damaged.samples() + idle + fast.samples() + idle, offset: 1, limit: 1)
        try check(both.total == 2 && both.errorCount == 1 && both.events[0].fields["id"] == "0x18DAF110")
        let short = try read(idle + normal.samples() + [UInt8](repeating: 1, count: 40) + fast.samples(),
                             baud: 500e3, data: 2e6)
        try check(short.total == 2 && short.events[1].errors == ["intermission"])
        for f in [normal, fast] {
            let full = idle + f.samples()
            for n in [321, 460, 900, 1100, full.count - 230, full.count - 20, full.count - 1] {
                let partial = try read(Array(full.prefix(n)), baud: 500e3, data: 2e6)
                try check(partial.total == 1 && partial.events[0].errors.contains("truncated"), "\(n) \(partial)")
                try check(partial.events[0].count == n - 320, "\(n) \(partial)")
            }
        }
        var missingCount = normal
        missingCount.wire.removeSubrange((normal.fixed[0] + 1)...normal.fixed[1])
        try check(try !one(missingCount).errors.isEmpty)
    }

    static func invalid() throws {
        try rejects(read([]))
        try rejects(read([1,2]))
        try rejects(read([1], limit: -1))
        try rejects(read([1], offset: -1))
        try rejects(read([1], rate: 0))
        try rejects(read([1], rate: .nan))
        for baud in [-1,0,1_000_001,Double.nan,.infinity] { try rejects(read([1], baud: baud)) }
        for data in [-1,0,499_000,2_500_001,Double.nan,.infinity] {
            try rejects(read([1], baud: 500e3, data: data))
        }
        try check(try read(idle).confidence == 0)
        let clock = (0..<4096).map { UInt8(($0 / 20) & 1) }
        try check(try read(clock).confidence < 0.3)
    }

    static func large() throws {
        var seed: UInt64 = 0x4d33e1
        func pick(_ n: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1
            return Int((seed >> 32) % UInt64(n))
        }
        for i in 0..<1200 {
            let slow = Double(120 + pick(700)) / 10
            let fast = Double(80 + pick(154)) / 20
            let ext = pick(2) > 0
            let payload = (0..<FDVector.sizes[pick(16)]).map { _ in pick(256) }
            let frame = FDVector(pick(ext ? 1 << 29 : 1 << 11), extended: ext, esi: pick(2) > 0, bytes: payload)
            let trace = idle + frame.samples(slow, fast, dataPoint: 0.70) + idle
            let r = try read(trace)
            let ok = r.total == 1 && r.errorCount == 0 && r.events[0].bytes == payload
            let n = abs((r.baud ?? 0) * slow / 10e6 - 1)
            let d = abs((Double(r.details["dataBaud"] ?? "") ?? 0) * fast / 10e6 - 1)
            try check(ok && n < 0.03 && d < 0.03, "case \(i), period=\(slow), fast=\(fast), \(r)")
        }
        let n = Waveform.maxSamples
        let alternating = (0..<n).map { UInt8($0 & 1) }
        try check(try read(alternating).confidence == 0)
        let glitches = (0..<n).map { UInt8($0 % 11 == 10 ? 0 : 1) }
        try check(try read(glitches).confidence == 0)
        let frame = LogicDecode.canFDExample()["A0"]!
        var input = [UInt8]()
        while input.count + frame.count <= n { input += frame }
        let result = try read(input, offset: 601, limit: 1)
        try check(result.total == 2 * (n / frame.count) && result.errorCount == 0)
        try check(result.events[0].first == 300 * frame.count + 3960 && result.events[0].bytes == Array(0..<20))
    }

    static func main() {
        do {
            try example()
            try independentVectors()
            try formats()
            try timing()
            try corrupted()
            try invalid()
            if CommandLine.arguments.contains("--large") { try large() }
            print("CANFDTests passed")
        } catch {
            fputs(error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
