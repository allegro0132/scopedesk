import Foundation

private typealias Pins = [String: [UInt8]]

/// Build offline traces from explicit wire cells. Requests and TAP routes
/// are literals and do not use either decoder's state machine.
private func cells(_ bits: String) -> [UInt8] { bits.utf8.map { $0 - 48 } }

private func serial(_ value: Int, _ count: Int) -> [UInt8] {
    (0..<count).map { UInt8((value >> $0) & 1) }
}

private func sample(_ bits: [UInt8], width: Int) -> [UInt8] {
    bits.flatMap { [UInt8](repeating: $0, count: width) }
}

private func swdBits(_ request: Int, _ value: Int? = nil, ack: String = "100",
                     trn: Int = 1, corrupt: Bool = false) -> [UInt8] {
    let turn = [UInt8](repeating: 1, count: trn)
    var result = serial(request, 8) + turn + cells(ack)
    if request & 4 == 0 || value == nil { result += turn }
    if let value {
        let data = serial(value, 32)
        result += data + [data.reduce(corrupt ? 1 : 0, ^)]
        if request & 4 != 0 { result += turn }
    }
    return result
}

private func swdTrace(_ bits: [UInt8], width: Int = 10) -> Pins {
    ["A0": sample(bits, width: width),
     "A1": (0..<(bits.count * width)).map { $0 % width < width / 2 ? 0 : 1 }]
}

private struct Chain {
    var mode = [UInt8](), input = [UInt8](), output = [UInt8]()

    mutating func controls(_ sequence: String) {
        mode += cells(sequence)
        input += repeatElement(0, count: sequence.count)
        output += repeatElement(0, count: sequence.count)
    }

    mutating func shift(_ length: Int, _ into: Int, _ out: Int, exit: Bool = true) {
        mode += repeatElement(0, count: length - 1)
        mode.append(exit ? 1 : 0)
        input += serial(into, length)
        output += serial(out, length)
    }

    func trace(_ width: Int = 10) -> Pins {
        var signals = swdTrace(input, width: width)
        signals["B0"] = sample(output, width: width)
        signals["B1"] = sample(mode, width: width)
        return signals
    }
}

@main
private enum DebugPortTests {
    private final class Stream: LogicEventConsumer, @unchecked Sendable {
        var events = [LogicEvent]()
        func consume(_ event: LogicEvent) { events.append(event) }
    }

    static func check(_ condition: @autoclosure () throws -> Bool, _ info: String = "", line: Int = #line) throws {
        if try !condition() { throw ScopeError("DebugPortTests.swift:\(line) failed \(info)") }
    }

    static func rejects<T>(_ body: @autoclosure () throws -> T, line: Int = #line) throws {
        do { _ = try body() } catch { return }
        throw ScopeError("DebugPortTests.swift:\(line) accepted invalid input")
    }

    static func decode(_ bus: LogicBus, _ pins: Pins, trn: Int = 1, offset: Int = 0, limit: Int = 100,
                       rate: Double = 10e6, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        func get(_ name: String) -> LogicSignal? {
            pins[name].map { LogicSignal(bits: $0, rateHz: rate) }
        }
        let data = get("A0")!, clock = get("A1")!
        let options = LogicOptions(bus: bus, turnaround: trn)
        let result = try LogicDecode.debugPort(data, clock: clock, secondary: get("B0"), select: get("B1"),
            options: options, offset: offset, limit: limit, consumer: consumer)
        try check(result.total >= result.errorCount && result.events.count <= limit)
        try check((0...1).contains(result.confidence))
        for e in result.events {
            try check(e.first >= 0 && e.count > 0 && e.first + e.count <= data.count)
        }
        return result
    }

    static func swd(_ bits: [UInt8], trn: Int = 1) throws -> LogicOutput {
        try decode(.swd, swdTrace(bits), trn: trn)
    }

    static let reset = [UInt8](repeating: 1, count: 56)
    static let start = reset + [0,0]
    static let dpidr = swdBits(0xa5, 0x2ba01477)
    static let select = swdBits(0xb1, 0x000000f0)
    static let apID = swdBits(0x9f, 0)
    static let buffer = swdBits(0xbd, 0x24770011)
    static let idle = [UInt8](repeating: 0, count: 8)

    static func examples() throws {
        let sw = LogicDecode.debugPortExample(.swd), jt = LogicDecode.debugPortExample(.jtag)
        let bits = reset + cells("0111100111100111") + start + dpidr + select + apID + buffer + idle
        try check(sw == swdTrace(bits) && sw["A0"]?.count == 3220)
        let r = try decode(.swd, sw)
        try check(r.total == 7 && r.errorCount == 0 && r.confidence > 0.95, "\(r)")
        try check(r.details["validFrames"] == "4" && r.details["resets"] == "2")
        let se = r.events
        try check(se.map(\.first) == [5,565,725,1305,1765,2225,2685])
        try check(se.map(\.count) == [551,151,551,451,451,451,451])
        try check(se.map(\.kind) == ["reset","mode","reset","read","write","read","read"])
        try check(se[1].fields["mode"] == "JTAG-to-SWD" && se[1].fields["code"] == "0xE79E")
        try check(se[3].fields["register"] == "DPIDR" && se[3].fields["data"] == "0x2BA01477")
        try check(se[3].bytes == [0x77,0x14,0xa0,0x2b] && se[3].fields["ack"] == "OK")
        try check(se[4].fields["register"] == "SELECT" && se[4].fields["apBank"] == "15")
        try check(se[5].fields["register"] == "IDR" && se[5].fields["dataFor"] == "unknown")
        try check(se[6].fields["register"] == "RDBUFF" && se[6].fields["dataFor"] == "AP[0]+0xFC")
        try check(se[6].fields["resultRegister"] == "IDR" && se[6].fields["data"] == "0x24770011")

        var chain = Chain()
        chain.controls("1111110100")
        chain.shift(32, 0, 0x03822093)
        chain.controls("101100")
        chain.shift(6, 63, 1)
        chain.controls("10100")
        chain.shift(1, 1, 0)
        chain.controls("10")
        try check(jt == chain.trace() && jt["A0"]?.count == 620)
        let j = try decode(.jtag, jt)
        try check(j.total == 4 && j.errorCount == 0 && j.confidence > 0.95, "\(j)")
        try check(j.details["idcodes"] == "1" && j.details["captureIRMatches"] == "1")
        let je = j.events
        try check(je.map(\.kind) == ["reset","dr","ir","dr"])
        try check(je.map(\.first) == [5,105,485,595] && je.map(\.count) == [51,311,51,1])
        try check(je[1].fields["idcode"] == "0x03822093" && je[1].fields["bits"] == "32")
        try check(je[1].fields["part"] == "0x3822" && je[1].fields["manufacturerCode"] == "0x049")
        try check(je[1].bytes == [0x93,0x20,0x82,3])
        try check(je[2].fields["tdi"] == "0x3F" && je[2].fields["tdo"] == "0x01")
        try check(je[3].fields["instruction"] == "0x3F" && je[3].fields["bits"] == "1")

        for (bus, pins, result) in [(LogicBus.swd,sw,r), (.jtag,jt,j)] {
            try check(result.baud == 1e6 && result.details["sampleEdge"] == "rising")
            let last = try decode(bus, pins, offset: result.total - 1, limit: 1)
            try check(last.events == [result.events.last!] && last.details == result.details)
            let stats = try decode(bus, pins, limit: 0)
            try check(stats.total == result.total && stats.events.isEmpty && stats.confidence == result.confidence)
            let stream = Stream()
            let all = try decode(bus, pins, offset: 1, limit: 0, consumer: stream)
            try check(all.events.isEmpty && stream.events == result.events)
        }
    }

    static func transfers() throws {
        for t in 1...4 {
            let read = swdBits(0xa5, 0x80000021, trn: t)
            let write = swdBits(0xb1, 0x03000020, trn: t)
            let wait = swdBits(0x87, ack: "010", trn: t)
            let fault = swdBits(0x87, ack: "001", trn: t)
            let out = try swd(read + write + wait + fault + read, trn: t)
            try check(out.total == 5 && out.errorCount == 1 && out.firstErrorOffset == 3, "\(out)")
            let e = out.events
            try check(e.map { $0.fields["ack"] } == ["OK","OK","WAIT","FAULT","OK"])
            try check(e[0].fields["data"] == "0x80000021" && e[1].fields["data"] == "0x03000020")
            try check(e[0].fields["cycles"] == String(44 + 2 * t))
            try check(e[2].fields["cycles"] == String(11 + 2 * t) && e[2].bytes.isEmpty)
            try check(e[3].errors == ["fault"] && e[4].errors.isEmpty)
        }
        // With overrun detection enabled the WAIT phase includes dummy data.
        let control = swdBits(0xb1, 0) + swdBits(0xa9, 1)
        let retry = swdBits(0x87, 0xffffffff, ack: "010")
        let overrun = try swd(control + retry + dpidr)
        try check(overrun.total == 4 && overrun.errorCount == 0 && overrun.events[2].fields["dummyData"] == "true")
        try check(overrun.events[2].bytes.isEmpty && overrun.events[3].fields["data"] == "0x2BA01477")

        let target = swdBits(0x99, 0x01002927, ack: "111")
        let selectTarget = try swd(start + target + dpidr)
        try check(selectTarget.total == 3 && selectTarget.errorCount == 0)
        try check(selectTarget.events[1].fields["ack"] == "ignored" && selectTarget.events[1].fields["afterReset"] == "true")
        let mode = try swd(reset + serial(0xe73c, 16) + idle + dpidr)
        try check(mode.total == 2 && mode.events[1].fields["mode"] == "SWD-to-JTAG")
        let alert = [0x6209f392,0x86852d95,0xe3ddafe9,0x19bc0ea2].flatMap { serial($0, 32) }
        let activation = cells("11111111") + alert + cells("000001011000")
        let dormant = try swd(reset + serial(0xe3bc, 16) + activation + start + dpidr)
        try check(dormant.events.map(\.kind) == ["reset","mode","mode","reset","read"], "\(dormant)")
        try check(dormant.events[2].fields["mode"] == "Dormant-to-SWD")

        // Shift target-line transitions to the preceding rising edge. The
        // decoder must see the old target value at a coincident change.
        var edge = swdTrace(dpidr)
        for i in 9...44 {
            for p in (i * 10 - 5)..<(i * 10) { edge["A0"]![p] = dpidr[i] }
        }
        let actual = try decode(.swd, edge)
        try check(actual.total == 1 && actual.errorCount == 0 && actual.events[0].fields["data"] == "0x2BA01477")
    }

    static func posted() throws {
        let setup = swdBits(0xb1, 0x02000000)
        let first = swdBits(0x87, 0xffffffff)
        let second = swdBits(0xaf, 0x81234567)
        let wait = swdBits(0xaf, ack: "010")
        let resend = swdBits(0x95, 0x24770011)
        let result = try swd(setup + first + wait + dpidr + second + buffer + resend + buffer)
        let e = result.events
        try check(result.total == 8 && result.errorCount == 0, "\(result)")
        try check(e[1].fields["register"] == "CSW" && e[1].fields["dataFor"] == "unknown")
        try check(e[4].fields["register"] == "TAR" && e[4].fields["dataFor"] == "AP[2]+0x00")
        try check(e[4].fields["resultRegister"] == "CSW" && e[5].fields["resultRegister"] == "TAR")
        try check(e[6].fields["dataFor"] == "AP[2]+0x04" && e[7].fields["dataFor"] == "unknown")
        for interrupt in [swdBits(0x81, 0), swdBits(0xa3, 1), start] {
            let interrupted = try swd(setup + first + interrupt + buffer)
            try check(interrupted.events.last?.fields["dataFor"] == "unknown")
        }
        let lost = try swd(swdBits(0xb1, 0xf0, corrupt: true) + first)
        try check(lost.events.last?.fields["apBank"] == nil)
        for (n, name) in ["CTRL/STAT","DLCR","TARGETID","DLPIDR","EVENTSTAT"].enumerated() {
            let dp = try swd(swdBits(0xb1, n) + swdBits(0x8d, 0))
            try check(dp.events.last?.fields["register"] == name)
        }
    }

    static func damaged() throws {
        for (fault, name) in [(swdBits(0x85, 1), "requestParity"), (swdBits(0xa5, 3, corrupt: true), "dataParity"),
                              (swdBits(0xb1, 1, corrupt: true), "dataParity"), (swdBits(0xe5, 0), "stop"),
                              (swdBits(0x25, 1), "park"), (swdBits(0xa5, ack: "111"), "ack")] {
            let r = try swd(start + fault + idle + dpidr)
            try check(r.total == 3 && r.errorCount == 1, "\(name) \(r)")
            try check(r.events[1].errors == [name] && r.events[2].fields["data"] == "0x2BA01477")
        }
        for n in [1,5,8,9,11,14,36,44,45] {
            let v = try swd(start + dpidr.prefix(n))
            try check(v.total == 2 && v.events.last?.errors == ["truncated"], "\(n) \(v)")
            try check(v.events.last?.count == 10 * n - 9)
        }
        let idleOnly = try swd([UInt8](repeating: 1, count: 2000))
        try check(idleOnly.confidence < 0.4 && idleOnly.events.first?.kind == "reset")
    }

    static func tap() throws {
        var chain = Chain()
        chain.controls("1111101100")
        chain.shift(4, 0x3, 0x9)
        chain.controls("0010") // Exit1, Pause twice, Exit2, resume Shift
        chain.shift(3, 6, 1)
        chain.controls("10100")
        chain.shift(8, 0x35, 0xd2)
        chain.controls("10")
        let paused = try decode(.jtag, chain.trace())
        try check(paused.total == 3 && paused.errorCount == 0, "\(paused)")
        let ir = paused.events[1], dr = paused.events[2]
        try check(ir.fields["pauses"] == "1" && ir.fields["bits"] == "7" && ir.fields["cycles"] == "11")
        try check(ir.fields["tdi"] == "0x63" && ir.fields["tdo"] == "0x19" && ir.fields["capture01"] == "true")
        try check(dr.fields["instruction"] == "0x63" && dr.fields["tdo"] == "0xD2")
        var broken = Chain()
        broken.controls("111110100")
        broken.shift(9, 0x123, 0xff, exit: false)
        let partial = try decode(.jtag, broken.trace())
        try check(partial.total == 2 && partial.errorCount == 1 && partial.confidence < 0.5)
        try check(partial.events[1].fields["updated"] == "false" && partial.events[1].fields["bits"] == "9")
        var two = Chain()
        two.controls("111110100")
        two.shift(32, 0, 0x03822093, exit: false)
        two.shift(32, 0, 0x4ba00477)
        two.controls("10")
        let pair = try decode(.jtag, two.trace())
        try check(pair.details["idcodes"] == "2" && pair.events[1].fields["idcode"] == "0x03822093,0x4BA00477")
        var unknown = Chain()
        unknown.controls("0100")
        unknown.shift(32, 0, 0x03822093)
        unknown.controls("10")
        let tentative = try decode(.jtag, unknown.trace())
        try check(tentative.total == 1 && tentative.confidence < 0.7)
        try check(tentative.events[0].fields["idcode"] == nil && tentative.events[0].fields["idEvidence"] == "shapeOnly")
        var stuck = Chain()
        stuck.controls("111110100")
        stuck.shift(32, 0, 0xffffffff)
        stuck.controls("10")
        let missing = try decode(.jtag, stuck.trace())
        try check(missing.details["idcodes"] == "0" && missing.confidence < 0.7)
    }

    static func invalid() throws {
        let v = swdTrace(dpidr)
        try rejects(decode(.swd, v, trn: 0))
        try rejects(decode(.swd, v, trn: 5))
        try rejects(decode(.swd, v, limit: 4097))
        try rejects(decode(.swd, v, offset: -1))
        try rejects(decode(.swd, v, rate: .nan))
        try rejects(decode(.swd, ["A0":[0,1],"A1":[1]]))
        try rejects(decode(.swd, ["A0":[1,2],"A1":[0,1]]))
        try rejects(decode(.swd, ["A0":[],"A1":[]]))
        try rejects(decode(.jtag, v))
        try rejects(decode(.uart, v))
        try check(try decode(.swd, ["A0":[1,0],"A1":[0,0]]).confidence == 0)
        try check(try decode(.jtag, ["A0":[1],"A1":[1],"B0":[1],"B1":[0]]).confidence == 0)
    }

    static func large() throws {
        let n = Waveform.maxSamples / 2
        var full = Chain()
        full.controls("111110100")
        full.shift(n - 11, 0x1234, 0xfeed)
        full.controls("10")
        let r = try decode(.jtag, full.trace(2), offset: 1, limit: 1)
        try check(r.total == 2 && r.errorCount == 0)
        let e = r.events[0]
        try check(e.fields["bits"] == String(n - 11) && e.fields["previewLimited"] == "true")
        try check(e.bytes.count == 32 && e.bytes[0] == 0xed && e.bytes[1] == 0xfe)
        try check(e.fields["tdi"]?.count == 66 && e.fields["tdo"]?.count == 66)
        let total = n / dpidr.count
        let packet = Array(repeating: dpidr, count: total).flatMap { $0 }
        let page = try decode(.swd, swdTrace(packet, width: 2), offset: total - 1, limit: 1)
        try check(page.total == total && page.errorCount == 0 && page.events[0].first == (total - 1) * 92 + 1)
        var state: UInt64 = 17
        func noise() -> [UInt8] {
            (0..<(2 * n)).map { _ in
                state = state &* 6364136223846793005 &+ 1
                return UInt8(state >> 63)
            }
        }
        let random = ["A0":noise(), "A1":noise(), "B0":noise(), "B1":noise()]
        for bus in [LogicBus.swd, .jtag] {
            let out = try decode(bus, random, limit: 0)
            try check(out.events.isEmpty && out.confidence < 0.5, "\(out)")
        }
    }

    static func main() {
        do {
            try examples()
            try transfers()
            try posted()
            try damaged()
            try tap()
            try invalid()
            if CommandLine.arguments.contains("--large") { try large() }
            print("DebugPortTests passed")
        } catch {
            fputs(error.localizedDescription + "\n", stderr)
            exit(1)
        }
    }
}
