import Foundation

extension LogicDecode {
    static func management(_ data: LogicSignal, clock: LogicSignal, options: LogicOptions,
                           offset: Int, limit: Int, consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard [.i2creg, .smbus, .pmbus].contains(options.bus),
              (0...Waveform.maxSamples).contains(offset), (0...4096).contains(limit) else {
            throw ScopeError(L("Select I²C registers, SMBus, or PMBus and check the event page settings."))
        }
        if options.bus == .i2creg && !(1...4).contains(options.registerBytes) {
            throw ScopeError(L("Register addresses must be 1 to 4 bytes long."))
        }
        if options.bus == .pmbus, let n = options.pmbusVoutExponent, !(-16...15).contains(n) {
            throw ScopeError(L("The PMBus LINEAR16 exponent must be between −16 and 15."))
        }
        let decoder = ManagementDecoder(options, output: LogicOutput(offset: offset, limit: limit, consumer: consumer))
        var raw = options
        raw.bus = .i2c
        let physical = try synchronous(data, clock: clock, secondary: nil, select: nil, options: raw,
                                       offset: 0, limit: 0, consumer: decoder)
        return decoder.finish(data.count, physical)
    }

    static func managementExample(_ bus: LogicBus) -> [String: [UInt8]] {
        var data = [UInt8](), clock = [UInt8]()
        func hold(_ bit: UInt8, _ level: UInt8, _ count: Int) {
            data.append(contentsOf: repeatElement(bit, count: count))
            clock.append(contentsOf: repeatElement(level, count: count))
        }
        func transfer(_ first: [Int], _ second: [Int] = []) {
            for (i, bytes) in [first, second].enumerated() where !bytes.isEmpty {
                if i > 0 { hold(1, 0, 13); hold(1, 1, 10) }
                hold(0, 1, 10)
                for (j, byte) in bytes.enumerated() {
                    let nack = j > 0 && j == bytes.count - 1 && bytes[0] & 1 != 0
                    for k in (0...8).reversed() {
                        let bit: UInt8 = k == 0 ? (nack ? 1 : 0) : UInt8((byte >> (k - 1)) & 1)
                        hold(bit, 0, 13)
                        hold(bit, 1, 12)
                    }
                }
            }
            hold(0, 0, 13)
            hold(0, 1, 10)
            hold(1, 1, 40)
        }
        hold(1, 1, 40)
        // Addresses include the direction bit. PEC bytes are fixed test vectors.
        switch bus {
        case .i2creg:
            transfer([0xA0, 0x10, 0x12, 0x34])
            transfer([0xA0, 0x10], [0xA1, 0x12, 0x34])
            transfer([0xA0, 0x11])
            transfer([0xA1, 0x34])
            transfer([0x90, 0x05], [0x91, 0xFE, 0x80])
        case .smbus:
            transfer([0x16])
            transfer([0x16, 0xC8, 0x5F])
            transfer([0x17, 0x24, 0xC0])
            transfer([0x16, 0x0E], [0x17, 0x8C, 0x86, 0xD8])
            transfer([0x16, 0x10, 0x77, 0xCA])
            transfer([0x16, 0x45, 0xCD, 0xAB], [0x17, 0x34, 0x12, 0x5D])
            transfer([0x16, 0x50, 0x03, 0x40, 0x41, 0x42, 0xA9])
            transfer([0x16, 0x51], [0x17, 0x04, 0x01, 0x02, 0x03, 0x04, 0x39])
            transfer([0x16, 0x52, 0x02, 0x33, 0x44], [0x17, 0x03, 0x55, 0x66, 0x77, 0x64])
        case .pmbus:
            transfer([0x80, 0x00, 0x00, 0x0B])
            transfer([0x80, 0x20], [0x81, 0x17, 0xB4])
            transfer([0x80, 0x8B], [0x81, 0x80, 0x02, 0xF4])
            transfer([0x80, 0x1A, 0x01, 0x8C], [0x81, 0x01, 0xA0, 0xAE])
            transfer([0x80, 0x8C], [0x81, 0x0D, 0xF0, 0x19])
            transfer([0x80, 0x1A, 0x01, 0x8D], [0x81, 0x01, 0xA0, 0xB8])
            transfer([0x80, 0x8D], [0x81, 0x33, 0xF8, 0x18])
            transfer([0x80, 0x1A, 0x01, 0x88], [0x81, 0x01, 0xA0, 0xF6])
            transfer([0x80, 0x88], [0x81, 0x18, 0xF8, 0x6F])
            transfer([0x80, 0x79], [0x81, 0x04, 0x80, 0xBE])
            transfer([0x80, 0x99], [0x81, 0x03, 0x4C, 0x41, 0x42, 0xAA])
        default: return [:]
        }
        return ["A0": data, "A1": clock]
    }
}

private func managementHex(_ n: Int, _ count: Int = 1) -> String {
    String(format: "0x%0*llX", Int32(2 * count), UInt64(n))
}

private func unsigned(_ bytes: [Int], little: Bool) -> UInt64 {
    var result: UInt64 = 0
    for i in bytes.indices { result = (result << 8) | UInt64(bytes[little ? bytes.count - 1 - i : i]) }
    return result
}

private struct ManagementSegment {
    var first = -1, end = 0
    var address: String?, bits = "7", reading = false, stop = false
    var transaction = "", headers = [Int](), data = [Int](), dataCount = 0
    var acks = [UInt8](), addressAck = "", finalAck = ""
    var errors = [String]()

    mutating func error(_ reason: String) {
        if !errors.contains(reason) { errors.append(reason) }
    }

    mutating func receive(_ event: LogicEvent) {
        for reason in event.errors { error(reason) }
        guard let byte = event.bytes.first, event.kind == "address" || event.kind == "data" else { return }
        let fields = event.fields
        finalAck = fields["ack"] ?? ""
        if acks.count < 1030 { acks.append(finalAck == "ACK" ? 65 : 78) }
        if fields["ackBy"] == "target" && finalAck == "NACK" { error("targetNACK") }
        if event.kind == "address" {
            headers.append(byte)
            reading = fields["direction"] == "read"
            bits = fields["addressBits"] ?? "7"
            address = fields["address"]
            addressAck = finalAck
        } else {
            dataCount += 1
            if data.count < 1024 { data.append(byte) }
            else { error("dataClipped") }
        }
    }
}

private struct ManagementRecord {
    let show: Bool
    var event: LogicEvent

    init(_ segment: ManagementSegment, previous: ManagementSegment?, show: Bool) {
        self.show = show
        let start = previous?.first ?? segment.first
        event = LogicEvent(first: start, count: max(1, segment.end - start), kind: "unknown", value: "",
                           errors: previous?.errors ?? [])
        for error in segment.errors { fail(error) }
        guard show else { return }
        field("transaction", segment.transaction)
        field("direction", segment.reading ? "read" : "write")
        field("addressBits", segment.bits)
        if let address = segment.address { field("address", address) }
        field("addressAck", segment.addressAck)
        field("finalAck", segment.finalAck)
        field("stop", String(segment.stop))
        let last = String(decoding: segment.acks, as: UTF8.self)
        if let previous {
            field("link", previous.stop ? "separateStop" : "repeatedStart")
            field("firstTransaction", previous.transaction)
            field("acks", String(decoding: previous.acks, as: UTF8.self) + "|" + last)
        } else {
            field("acks", last)
        }
        if segment.dataCount > segment.data.count { field("wireDataCount", String(segment.dataCount)) }
    }

    mutating func field(_ key: String, _ value: @autoclosure () -> String) {
        if show { event.fields[key] = value() }
    }

    mutating func fail(_ error: String) {
        if !event.errors.contains(error) { event.errors.append(error) }
    }

    mutating func number(_ bytes: [Int], little: Bool, prefix: String = "") {
        guard show, (1...8).contains(bytes.count) else { return }
        let n = unsigned(bytes, little: little)
        field(prefix.isEmpty ? "number" : prefix + "Number", String(n))
        field(prefix.isEmpty ? "raw" : prefix + "Raw", String(format: "0x%0*llX", Int32(bytes.count * 2), n))
    }

    mutating func ambiguity(_ reason: String) {
        guard show else { return }
        let old = event.fields["ambiguity"].map { $0 + "," } ?? ""
        field("ambiguity", old + reason)
    }
}

/// Used synchronously during one invocation of the I²C decoder. Keep at most
/// the active segment and one candidate prefix, including when paging/exporting.
private final class ManagementDecoder: LogicEventConsumer, @unchecked Sendable {
    let options: LogicOptions
    var output: LogicOutput
    var current = ManagementSegment()
    var pending: ManagementSegment?
    var devices = [String: PowerDevice]()
    var paired = 0, strong = 0, matches = 0, known = 0, conversions = 0

    init(_ options: LogicOptions, output: LogicOutput) {
        self.options = options
        self.output = output
    }

    func consume(_ event: LogicEvent) {
        switch event.kind {
        case "start", "restart":
            // I²C attaches errors from the previous segment to its closing Sr.
            if current.first >= 0 { close(event.first, stop: false, errors: event.errors) }
            current.first = event.first
            current.transaction = event.fields["transaction"] ?? ""
        case "stop":
            if current.first < 0 { current.first = event.first }
            close(event.first + event.count, stop: true, errors: event.errors)
        default:
            current.receive(event)
        }
    }

    func close(_ end: Int, stop: Bool, errors: [String]) {
        current.end = end
        current.stop = stop
        for error in errors { current.error(error) }
        if current.headers.isEmpty { current.error("missingAddress") }
        let segment = current
        current = ManagementSegment()
        let register = options.bus == .i2creg
        if let prefix = pending {
            pending = nil
            if segment.reading && segment.address != nil && segment.address == prefix.address &&
                segment.bits == prefix.bits {
                emit(segment, previous: prefix)
                return
            }
            emit(prefix)
        }
        // A ten-bit read starts with the complete write-form address even
        // when there is no register pointer on the bus.
        let tenHeader = segment.bits == "10" && segment.dataCount == 0 && !stop
        let candidate = register ? (segment.dataCount == options.registerBytes || tenHeader) : !stop
        if candidate && !segment.reading && segment.address != nil && segment.errors.isEmpty {
            pending = segment
        } else {
            emit(segment)
        }
    }

    func emit(_ segment: ManagementSegment, previous: ManagementSegment? = nil) {
        var record = ManagementRecord(segment, previous: previous, show: output.wantsEvent)
        if options.bus == .i2creg {
            register(segment, previous: previous, record: &record)
        } else {
            message(segment, previous: previous, record: &record)
        }
        if record.show {
            let f = record.event.fields
            var parts = [segment.address ?? "?", f["commandName"] ?? record.event.kind]
            if let pointer = f["register"] { parts.append(pointer) }
            if let command = f["command"], f["commandName"] == nil { parts.append(command) }
            if let quantity = f["engineeringValue"], let unit = f["unit"] {
                parts.append(quantity + " " + unit)
            } else if let value = f["raw"] {
                parts.append(value)
            } else if !record.event.bytes.isEmpty {
                parts.append("\(record.event.bytes.count) B")
            }
            record.event.value = parts.joined(separator: " ")
        }
        output.append(record.event)
    }

    func register(_ segment: ManagementSegment, previous: ManagementSegment?, record r: inout ManagementRecord) {
        var bytes = segment.data
        let width = options.registerBytes
        var pointer: [Int]?
        if segment.reading {
            r.event.kind = "read"
            if let previous, !previous.data.isEmpty {
                pointer = previous.data
                if previous.stop { r.ambiguity("separatePointer") }
                if r.event.errors.isEmpty && !bytes.isEmpty {
                    paired += 1
                    if !previous.stop { strong += 1 }
                }
            } else {
                r.ambiguity("registerUnknown")
            }
            if bytes.isEmpty && segment.addressAck == "ACK" { r.fail("missingReadData") }
        } else if bytes.isEmpty {
            r.event.kind = "probe"
            r.ambiguity("noRegister")
        } else if bytes.count < width {
            r.event.kind = "write"
            r.fail("shortRegister")
        } else {
            pointer = Array(bytes.prefix(width))
            bytes.removeFirst(width)
            r.event.kind = bytes.isEmpty ? "pointer" : "write"
            if bytes.isEmpty { r.ambiguity("pointerOnly") }
        }
        if r.show {
            if let pointer {
                let n = Int(unsigned(pointer, little: options.registerLittleEndian))
                r.field("register", managementHex(n, width))
                r.field("registerNumber", String(n))
            }
            r.field("dataBytes", String(bytes.count))
            r.event.bytes = bytes
            if r.event.errors.isEmpty { r.number(bytes, little: options.dataLittleEndian) }
        }
    }

    func finish(_ n: Int, _ raw: LogicOutput) -> LogicOutput {
        if current.first >= 0 { close(n, stop: false, errors: ["missingSTOP"]) }
        if let pending { emit(pending) }
        output.baud = raw.baud
        output.details = raw.details
        let valid = output.total - output.errorCount
        output.details["valid"] = String(valid)
        let evidence: Double
        switch options.bus {
        case .i2creg:
            output.details["protocol"] = "I²C register"
            output.details["registerBytes"] = String(options.registerBytes)
            output.details["registerOrder"] = options.registerLittleEndian ? "little" : "big"
            output.details["dataOrder"] = options.dataLittleEndian ? "little" : "big"
            output.details["pairedReads"] = String(paired)
            output.details["repeatedReads"] = String(strong)
            output.details["ambiguity"] = "deviceRegisterMap"
            evidence = strong >= 2 ? 0.89 : strong == 1 ? 0.78 : paired > 0 ? 0.60 : 0.40
        default:
            output.details["protocol"] = options.bus == .smbus ? "SMBus" : "PMBus"
            output.details["pec"] = options.pec.rawValue
            output.details["crcMatched"] = String(matches)
            if options.bus == .pmbus {
                output.details["knownCommands"] = String(known)
                output.details["engineeringValues"] = String(conversions)
                evidence = known >= 2 ? (matches >= 1 ? 0.995 : 0.88) : known == 1 ? 0.66 : 0.20
            } else {
                evidence = matches >= 2 ? 0.98 : matches == 1 ? 0.90 : 0.58
            }
        }
        let quality = Double(valid) / Double(max(1, output.total))
        output.confidence = min(raw.confidence, evidence * quality)
        return output
    }
}

// MARK: - SMBus 3.3.1

private enum SMBKind: String {
    case quick, hostNotify, sendByte, receiveByte
    case readByte, writeByte, readWord, writeWord, read32, write32, read64, write64
    case processCall, blockRead, blockWrite, blockProcessCall
}

private struct SMBFrame {
    var write: [Int], read: [Int]
    let address: String
    let combined: Bool, reading: Bool, power: Bool

    init(_ segment: ManagementSegment, _ previous: ManagementSegment?, power: Bool) {
        address = segment.address ?? "?"
        combined = previous != nil
        reading = segment.reading
        write = previous?.data ?? (segment.reading ? [] : segment.data)
        read = segment.reading ? segment.data : []
        self.power = power
    }

    var command: Int? { write.first }
    var definition: PMCommand? { power ? command.flatMap { PMCommand.table[$0] } : nil }
    var quick: Bool { !combined && write.isEmpty && read.isEmpty }
    var notify: Bool { !power && !combined && !reading && address == "0x08" && write.count == 3 }

    // Distinguish frame shapes from their interpretation. A one-byte block
    // can look exactly like a word, and a valid PEC may also be user data.
    func candidates() -> [SMBKind] {
        if quick { return [.quick] }
        if notify { return [.hostNotify] }
        if reading && !combined { return read.count == 1 ? [.receiveByte] : [] }
        guard !write.isEmpty else { return [] }
        var kinds = [SMBKind]()
        if !combined || write.count == 1 {
            let n = reading ? read.count : write.count - 1
            switch n {
            case 0 where !reading: kinds.append(.sendByte)
            case 1: kinds.append(reading ? .readByte : .writeByte)
            case 2: kinds.append(reading ? .readWord : .writeWord)
            case 4: kinds.append(reading ? .read32 : .write32)
            case 8: kinds.append(reading ? .read64 : .write64)
            default: break
            }
            if n >= 1 && (reading ? read[0] : write[1]) == n - 1 {
                let block: SMBKind = reading ? .blockRead : .blockWrite
                if n >= 4 { kinds.insert(block, at: 0) }
                else { kinds.append(block) }
            }
        } else {
            if write.count == 3 && read.count == 2 { kinds.append(.processCall) }
            if !read.isEmpty && write[1] == write.count - 2 && read[0] == read.count - 1 &&
                write[1] + read[0] <= 255 { kinds.append(.blockProcessCall) }
        }
        if let definition { kinds.removeAll { !definition.kinds.contains($0) } }
        return kinds
    }

    func payload(_ kind: SMBKind) -> (write: [Int], read: [Int]) {
        switch kind {
        case .blockRead: return ([], Array(read.dropFirst()))
        case .blockWrite: return (Array(write.dropFirst(2)), [])
        case .blockProcessCall: return (Array(write.dropFirst(2)), Array(read.dropFirst()))
        case .sendByte: return (power ? [] : write, [])
        default: return (Array(write.dropFirst()), read)
        }
    }

    private static func crc(_ bytes: ArraySlice<Int>) -> Int {
        var checksum = 0
        for byte in bytes {
            checksum ^= byte
            for _ in 0..<8 {
                checksum = ((checksum << 1) & 255) ^ (checksum & 128 == 0 ? 0 : 7)
            }
        }
        return checksum
    }

    mutating func classify(_ segment: ManagementSegment, previous: ManagementSegment?, policy: LogicPEC,
                           record r: inout ManagementRecord) -> SMBKind? {
        var kinds = candidates()
        if quick || notify {
            r.field("pec", "notApplicable")
            if power { r.fail("unsupportedPMBus") }
            return kinds.first
        }
        let canStrip = segment.data.count > 1 && policy != .off
        var trimmed = self
        if canStrip {
            if reading { trimmed.read.removeLast() }
            else { trimmed.write.removeLast() }
        }
        let withoutLast = canStrip && !trimmed.notify ? trimmed.candidates() : []
        if !withoutLast.isEmpty, let received = segment.data.last {
            let prefix = previous.map { $0.headers + $0.data } ?? []
            let expected = Self.crc((prefix + segment.headers + segment.data).dropLast())
            if policy == .required || kinds.isEmpty || received == expected {
                if policy == .auto, let other = kinds.first { r.ambiguity(other.rawValue + "WithoutPEC") }
                self = trimmed
                kinds = withoutLast
                r.field("pec", managementHex(received))
                r.field("expectedPEC", managementHex(expected))
                r.field("pecOK", String(received == expected))
                if received != expected { r.fail("pec") }
            } else {
                r.field("pec", "notInferred")
                r.ambiguity("possibleBadPEC")
            }
        } else if policy == .required {
            r.fail("missingPEC")
        } else {
            r.field("pec", policy == .off ? "off" : "notInferred")
        }
        if kinds.count > 1 { r.ambiguity(kinds[1].rawValue) }
        return kinds.first
    }
}

private extension ManagementDecoder {
    func message(_ segment: ManagementSegment, previous: ManagementSegment?, record r: inout ManagementRecord) {
        let power = options.bus == .pmbus
        var frame = SMBFrame(segment, previous, power: power)
        if segment.bits != "7" { r.fail("addressWidth") }
        if !segment.stop && !r.event.errors.contains("missingSTOP") { r.fail("unsupportedRestart") }
        if r.event.errors.contains("dataClipped") || r.event.errors.contains("missingSTOP") ||
            r.event.errors.contains("partialByte") || r.event.errors.contains("missingACK") ||
            r.event.errors.contains("missingAddress") || r.event.errors.contains("addressWidth") {
            if r.show { r.event.bytes = frame.write + frame.read }
            r.field("rawData", "true")
            if power { devices[frame.address] = nil }
            return
        }
        guard let kind = frame.classify(segment, previous: previous, policy: options.pec, record: &r) else {
            r.fail(frame.definition == nil ? "protocolLength" : "commandShape")
            if r.show { r.event.bytes = frame.write + frame.read }
            r.field("rawData", "true")
            if let command = frame.command { r.field("command", managementHex(command)) }
            if let definition = frame.definition { r.field("commandName", definition.name) }
            if power { devices[frame.address] = nil }
            return
        }
        r.event.kind = kind.rawValue
        let payload = frame.payload(kind)
        let command = frame.command
        if kind == .hostNotify {
            r.field("sourceAddress", managementHex(frame.write[0] >> 1))
        } else if let command, kind != .sendByte || power {
            r.field("command", managementHex(command))
        }
        if r.show {
            r.event.bytes = payload.write + payload.read
            r.field("writeCount", String(payload.write.count))
            r.field("readCount", String(payload.read.count))
            if kind == .processCall || kind == .blockProcessCall {
                r.field("direction", "writeRead")
                if kind == .processCall { r.number(payload.write, little: true, prefix: "write") }
            }
            if ![.blockRead, .blockWrite, .blockProcessCall].contains(kind) {
                r.number(frame.reading ? payload.read : payload.write, little: true)
            }
        }
        if power {
            if kind == .receiveByte { r.fail("unsupportedPMBus") }
            if let command, let definition = frame.definition {
                r.field("commandName", definition.name)
                if r.event.errors.isEmpty {
                    let device = devices[frame.address] ?? PowerDevice()
                    devices[frame.address] = device
                    device.apply(command, kind: kind, write: payload.write, read: payload.read,
                                 options: options, record: &r, conversions: &conversions)
                    if r.event.errors.isEmpty { known += 1 }
                } else {
                    devices[frame.address] = nil
                }
            } else {
                r.ambiguity("unknownCommand")
            }
        }
        if r.event.errors.isEmpty && !frame.quick && !frame.notify &&
            (frame.reading ? frame.read.count : frame.write.count) < segment.data.count { matches += 1 }
    }
}

// MARK: - PMBus 1.3.1, Part II

private struct PMCommand {
    let name: String
    let kinds: [SMBKind]

    /// Fixed widths also disambiguate PEC from an additional byte of data.
    static let table: [Int: PMCommand] = {
        var result = [Int: PMCommand]()
        func add(_ codes: [Int: String], _ kinds: [SMBKind]) {
            for (code, name) in codes { result[code] = PMCommand(name: name, kinds: kinds) }
        }
        add([0x03: "CLEAR_FAULTS", 0x11: "STORE_DEFAULT_ALL", 0x12: "RESTORE_DEFAULT_ALL",
             0x15: "STORE_USER_ALL", 0x16: "RESTORE_USER_ALL"], [.sendByte])
        add([0x00: "PAGE", 0x01: "OPERATION", 0x02: "ON_OFF_CONFIG", 0x04: "PHASE",
             0x10: "WRITE_PROTECT", 0x20: "VOUT_MODE", 0x34: "POWER_MODE", 0x78: "STATUS_BYTE",
             0x7A: "STATUS_VOUT", 0x7B: "STATUS_IOUT", 0x7C: "STATUS_INPUT", 0x7D: "STATUS_TEMPERATURE",
             0x7E: "STATUS_CML", 0x7F: "STATUS_OTHER", 0x80: "STATUS_MFR_SPECIFIC",
             0x81: "STATUS_FANS_1_2", 0x82: "STATUS_FANS_3_4"], [.writeByte, .readByte])
        add([0x13: "STORE_DEFAULT_CODE", 0x14: "RESTORE_DEFAULT_CODE",
             0x17: "STORE_USER_CODE", 0x18: "RESTORE_USER_CODE"], [.writeByte])
        add([0x19: "CAPABILITY", 0x98: "PMBUS_REVISION"], [.readByte])
        add([0x1A: "QUERY", 0x30: "COEFFICIENTS", 0x06: "PAGE_PLUS_READ"], [.blockProcessCall])
        add([0x05: "PAGE_PLUS_WRITE"], [.blockWrite])
        add([0x21: "VOUT_COMMAND", 0x22: "VOUT_TRIM", 0x23: "VOUT_CAL_OFFSET", 0x24: "VOUT_MAX",
             0x25: "VOUT_MARGIN_HIGH", 0x26: "VOUT_MARGIN_LOW", 0x27: "VOUT_TRANSITION_RATE",
             0x28: "VOUT_DROOP", 0x29: "VOUT_SCALE_LOOP", 0x2A: "VOUT_SCALE_MONITOR", 0x2B: "VOUT_MIN",
             0x31: "POUT_MAX", 0x32: "MAX_DUTY", 0x33: "FREQUENCY_SWITCH", 0x35: "VIN_ON", 0x36: "VIN_OFF",
             0x40: "VOUT_OV_FAULT_LIMIT", 0x42: "VOUT_OV_WARN_LIMIT", 0x43: "VOUT_UV_WARN_LIMIT",
             0x44: "VOUT_UV_FAULT_LIMIT", 0x46: "IOUT_OC_FAULT_LIMIT", 0x4A: "IOUT_OC_WARN_LIMIT",
             0x4F: "OT_FAULT_LIMIT", 0x51: "OT_WARN_LIMIT", 0x52: "UT_WARN_LIMIT", 0x53: "UT_FAULT_LIMIT",
             0x55: "VIN_OV_FAULT_LIMIT", 0x57: "VIN_OV_WARN_LIMIT", 0x58: "VIN_UV_WARN_LIMIT",
             0x59: "VIN_UV_FAULT_LIMIT", 0x5B: "IIN_OC_FAULT_LIMIT", 0x5D: "IIN_OC_WARN_LIMIT",
             0x79: "STATUS_WORD"], [.writeWord, .readWord])
        add([0x83: "READ_KWH_IN", 0x84: "READ_KWH_OUT"], [.read32])
        add([0x88: "READ_VIN", 0x89: "READ_IIN", 0x8A: "READ_VCAP", 0x8B: "READ_VOUT",
             0x8C: "READ_IOUT", 0x8D: "READ_TEMPERATURE_1", 0x8E: "READ_TEMPERATURE_2",
             0x8F: "READ_TEMPERATURE_3", 0x90: "READ_FAN_SPEED_1", 0x91: "READ_FAN_SPEED_2",
             0x92: "READ_FAN_SPEED_3", 0x93: "READ_FAN_SPEED_4", 0x94: "READ_DUTY_CYCLE",
             0x95: "READ_FREQUENCY", 0x96: "READ_POUT", 0x97: "READ_PIN"], [.readWord])
        add([0x99: "MFR_ID", 0x9A: "MFR_MODEL", 0x9B: "MFR_REVISION", 0x9C: "MFR_LOCATION",
             0x9D: "MFR_DATE", 0x9E: "MFR_SERIAL"], [.blockRead, .blockWrite])
        return result
    }()

    static let status: [Int: [String]] = {
        let low = ["NONE_OF_THE_ABOVE", "CML", "TEMPERATURE", "VIN_UV_FAULT", "IOUT_OC_FAULT",
                   "VOUT_OV_FAULT", "OFF", "BUSY"]
        return [
            0x78: low,
            0x79: low + ["UNKNOWN", "OTHER", "FANS", "PG_STATUS#", "MFRSPECIFIC", "INPUT", "IOUT/POUT", "VOUT"],
            0x7A: ["TRACKING_ERROR", "TOFF_MAX_WARNING", "TON_MAX_FAULT", "VOUT_MAX_MIN", "VOUT_UV_FAULT",
                   "VOUT_UV_WARNING", "VOUT_OV_WARNING", "VOUT_OV_FAULT"],
            0x7B: ["POUT_OP_WARNING", "POUT_OP_FAULT", "POWER_LIMITING", "CURRENT_SHARE_FAULT",
                   "IOUT_UC_FAULT", "IOUT_OC_WARNING", "IOUT_OC_LV_FAULT", "IOUT_OC_FAULT"],
            0x7C: ["PIN_OP_WARNING", "IIN_OC_WARNING", "IIN_OC_FAULT", "INPUT_OFF", "VIN_UV_FAULT",
                   "VIN_UV_WARNING", "VIN_OV_WARNING", "VIN_OV_FAULT"],
            0x7D: ["bit0", "bit1", "bit2", "bit3", "UT_FAULT", "UT_WARNING", "OT_WARNING", "OT_FAULT"],
            0x7E: ["OTHER_MEMORY_LOGIC", "OTHER_COMMUNICATION", "bit2", "PROCESSOR_FAULT",
                   "MEMORY_FAULT", "PEC_FAILED", "INVALID_DATA", "INVALID_COMMAND"]
        ]
    }()

    static let units = [0x88: "V", 0x89: "A", 0x8A: "V", 0x8B: "V", 0x8C: "A",
                        0x8D: "°C", 0x8E: "°C", 0x8F: "°C", 0x90: "RPM", 0x91: "RPM",
                        0x92: "RPM", 0x93: "RPM", 0x94: "%", 0x95: "kHz", 0x96: "W", 0x97: "W"]
}

private final class PowerDevice {
    // The unknown initial page is kept distinct from every explicit PAGE.
    var page = 256
    var modes = [Int: Int](), queries = [Int: Int]()
    private static let queryNames = ["linear", "signed16", "IEEE754", "DIRECT", "unsigned8", "VID",
                                     "manufacturer", "nonNumeric"]
    private static let modeNames = ["LINEAR16", "VID", "DIRECT", "IEEE754"]

    private func signed(_ n: Int, bits: Int) -> Int {
        n >= 1 << (bits - 1) ? n - (1 << bits) : n
    }

    func apply(_ command: Int, kind: SMBKind, write: [Int], read: [Int], options: LogicOptions,
               record r: inout ManagementRecord, conversions: inout Int) {
        let body = read.isEmpty ? write : read
        if command == 0x00, let selected = body.first { page = selected }
        if page != 256 { r.field("page", String(page)) }
        switch command {
        case 0x05, 0x12, 0x14, 0x16, 0x18:
            // A restore or nested page write may replace observed settings.
            modes.removeAll()
            queries.removeAll()
            page = 256
        case 0x1A:
            guard write.count == 1 && read.count == 1 else {
                r.fail("queryLength")
                queries.removeAll()
                return
            }
            let response = read[0]
            r.field("queriedCommand", managementHex(write[0]))
            r.field("supported", String(response & 128 != 0))
            if response & 128 != 0 {
                r.field("writeSupported", String(response & 64 != 0))
                r.field("readSupported", String(response & 32 != 0))
                r.field("queryFormat", Self.queryNames[(response >> 2) & 7])
            }
            if page != 255 { queries[page * 256 + write[0]] = response }
        case 0x20:
            let mode = body[0]
            r.field("format", Self.modeNames[(mode >> 5) & 3])
            r.field("relative", String(mode & 128 != 0))
            if mode & 0x60 == 0 { r.field("exponent", String(signed(mode & 31, bits: 5))) }
            if page == 255 { modes.removeAll() }
            else { modes[page] = mode }
        case 0x78...0x7E:
            guard r.show, let names = PMCommand.status[command] else { return }
            let bits = Int(unsigned(body, little: true))
            r.field("flags", names.indices.filter { bits & (1 << $0) != 0 }.map { names[$0] }.joined(separator: ","))
            r.field("statusAction", read.isEmpty ? "writeMask" : "reported")
        case 0x99...0x9E:
            if r.show && !body.isEmpty && body.allSatisfy({ (32...126).contains($0) }) {
                r.field("text", String(decoding: body.map(UInt8.init), as: UTF8.self))
            }
        default:
            guard kind == .readWord || kind == .writeWord else { return }
            let voltage = [0x21, 0x22, 0x23, 0x24, 0x25, 0x26, 0x2B, 0x40, 0x42, 0x43, 0x44, 0x8B].contains(command)
            guard let unit = voltage ? "V" : PMCommand.units[command] else { return }
            let word = body[0] | body[1] << 8
            let query = queries[page * 256 + command]
            if page == 255 { r.ambiguity("allPages"); return }
            if let query {
                if query & 128 == 0 || query & (read.isEmpty ? 64 : 32) == 0 {
                    r.ambiguity("queryUnsupported")
                    return
                }
                let code = (query >> 2) & 7
                if code != 0 {
                    r.field("format", Self.queryNames[code])
                    r.ambiguity("nonLinearFormat")
                    return
                }
            }
            let exponent: Int, mantissa: Int
            if voltage {
                if let mode = modes[page] {
                    r.field("formatSource", "VOUT_MODE")
                    if mode & 0xE0 != 0 {
                        r.field("format", Self.modeNames[(mode >> 5) & 3])
                        r.ambiguity(mode & 128 != 0 ? "relativeMode" : "nonLinearFormat")
                        return
                    }
                    exponent = signed(mode & 31, bits: 5)
                } else if let configured = options.pmbusVoutExponent {
                    exponent = configured
                    r.field("formatSource", "configured")
                } else {
                    r.ambiguity("needVoutMode")
                    return
                }
                let negative = command == 0x22 || command == 0x23
                mantissa = negative ? signed(word, bits: 16) : word
                r.field("format", negative ? "SLINEAR16" : "ULINEAR16")
            } else {
                guard query != nil || options.pmbusLinear else {
                    r.ambiguity("needNumericFormat")
                    return
                }
                r.field("format", "LINEAR11")
                r.field("formatSource", query == nil ? "configured" : "QUERY")
                exponent = signed(word >> 11, bits: 5)
                mantissa = signed(word & 0x7FF, bits: 11)
            }
            let value = Double(mantissa) * pow(2, Double(exponent))
            r.field("mantissa", String(mantissa))
            r.field("exponent", String(exponent))
            r.field("engineeringValue", String(value))
            r.field("unit", unit)
            conversions += 1
        }
    }
}
