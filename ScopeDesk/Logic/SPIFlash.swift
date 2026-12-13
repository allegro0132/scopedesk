import Foundation

extension LogicDecode {
    static func spiFlash(_ data: LogicSignal, clock: LogicSignal, secondary: LogicSignal?,
                         select: LogicSignal?, options: LogicOptions, offset: Int, limit: Int,
                         consumer: LogicEventConsumer? = nil) throws -> LogicOutput {
        guard options.bus == .spiflash, let select, select.count > 0,
              [0, 3].contains(options.spiMode), options.wordBits == 8, !options.lsbFirst,
              (3...4).contains(options.addressBytes), (0...Waveform.maxSamples).contains(offset),
              (0...4096).contains(limit) else {
            throw ScopeError(L("SPI Flash requires CS, mode 0 or 3, 8-bit MSB-first words, 3- or 4-byte addresses, and a valid page range."))
        }
        var spi = options
        spi.bus = .spi
        let sink = FlashSink(options.addressBytes, miso: secondary != nil, clipped: select[0] == options.activeHigh,
                             output: LogicOutput(offset: offset, limit: limit, consumer: consumer))
        let wire = try synchronous(data, clock: clock, secondary: secondary, select: select, options: spi,
                                   offset: 0, limit: 0, consumer: sink)
        return sink.finish(wire, end: data.count)
    }
}

private func flashHex(_ value: Int, bytes: Int = 1) -> String {
    "0x" + String(format: "%0*llX", bytes * 2, UInt64(value))
}

/// Conventional single-lane SPI NOR profile. An observed opcode alone
/// cannot establish a vendor's multi-line protocol or configuration.
private struct FlashCommand {
    enum Flow: String { case read, write, control, unsupported }
    let name: String
    let flow: Flow
    let address: Int
    let dummy: Int

    init(_ name: String, _ flow: Flow = .control, _ address: Int = 0, dummy: Int = 0) {
        self.name = name
        self.flow = flow
        self.address = address
        self.dummy = dummy
    }

    static func decode(_ op: Int, _ width: Int) -> Self {
        switch op {
        case 0x03: return Self("READ", .read, width)
        case 0x13: return Self("READ4", .read, 4)
        case 0x0b: return Self("FAST_READ", .read, width, dummy: 1)
        case 0x0c: return Self("FAST_READ4", .read, 4, dummy: 1)
        case 0x02: return Self("PP", .write, width)
        case 0x12: return Self("PP4", .write, 4)
        case 0x20: return Self("SE", .control, width)
        case 0x21: return Self("SE4", .control, 4)
        case 0x52: return Self("BE32", .control, width)
        case 0x53: return Self("BE32_4", .control, 4)
        case 0xd8: return Self("BE64", .control, width)
        case 0xdc: return Self("BE64_4", .control, 4)
        case 0xc7, 0x60: return Self("CE")
        case 0x9f: return Self("RDID", .read)
        case 0x90: return Self("REMS", .read, 3)
        case 0x4b: return Self("RUID", .read, dummy: 4)
        case 0x5a: return Self("SFDP", .read, 3, dummy: 1)
        case 0x05: return Self("RDSR1", .read)
        case 0x35: return Self("RDSR2", .read)
        case 0x15: return Self("RDSR3", .read)
        case 0x01: return Self("WRSR1", .write)
        case 0x31: return Self("WRSR2", .write)
        case 0x11: return Self("WRSR3", .write)
        case 0x06: return Self("WREN")
        case 0x04: return Self("WRDI")
        case 0x50: return Self("VOLATILE_WREN")
        case 0xb7: return Self("EN4B")
        case 0xe9: return Self("EX4B")
        case 0x66: return Self("RSTEN")
        case 0x99: return Self("RST")
        case 0xb9: return Self("DP")
        case 0xab: return Self("RES", .read, dummy: 3)
        case 0x75: return Self("SUSPEND")
        case 0x7a: return Self("RESUME")
        case 0x3b, 0x3c, 0xbb, 0xbc, 0x92: return Self("DUAL", .unsupported)
        case 0x6b, 0x6c, 0xeb, 0xec, 0xed, 0xee, 0x32, 0x34, 0x94: return Self("QUAD", .unsupported)
        default: return Self("UNKNOWN", .unsupported)
        }
    }
}

private struct FlashTransaction {
    let number: Int
    let addressBytes: Int
    let miso: Bool
    let clipped: Bool
    var first: Int
    var errors = [String]()
    var words = 0
    var opcode: Int?
    var command: FlashCommand?
    var address = 0
    var payloadCount = 0
    var chunkCount = 0
    var payload = [Int]()
    var strongID = false
    var lastEnd = 0

    mutating func flag(_ problem: String) {
        if !errors.contains(problem) { errors.append(problem) }
    }

    mutating func word(_ event: LogicEvent, into output: inout LogicOutput) {
        guard let byte = event.bytes.first else { flag("partialWord"); return }
        defer { words += 1; lastEnd = event.first + event.count }
        guard !clipped else { return }
        if words == 0 {
            opcode = byte
            let spec = FlashCommand.decode(byte, addressBytes)
            command = spec
            if spec.flow == .unsupported {
                flag(spec.name == "QUAD" ? "unsupportedQuad" : spec.name == "DUAL" ? "unsupportedDual" : "unknownOpcode")
            }
        }
        guard let command else { return }
        let header = 1 + command.address + command.dummy
        let reading = words >= header && command.flow == .read
        // Wait for one more word before emitting. A final full chunk still
        // carries deselection, the total length and any trailing errors.
        if chunkCount == 64 {
            emit(end: lastEnd, final: false, into: &output)
            first = event.first
            chunkCount = 0
            payload.removeAll(keepingCapacity: true)
        }
        // Ignore don't-care inputs during opposite-direction transfers.
        for error in event.errors where error != (reading ? "mosiChangedOnSample" : "misoChangedOnSample") {
            flag(error)
        }
        if words == 0 || command.flow == .unsupported { return }
        if words <= command.address {
            address = (address << 8) | byte
            return
        }
        guard words >= header else { return }
        guard command.flow != .control else { flag("extraData"); return }
        if reading {
            if miso, let text = event.fields["miso"], let rx = Int(text.dropFirst(2), radix: 16) {
                payload.append(rx)
                if opcode == 0x9f && payloadCount == 2 { strongID = ![0x00, 0xff].contains(payload[0]) }
                if opcode == 0x5a && address == 0 && payloadCount == 3 {
                    strongID = payload == [0x53, 0x46, 0x44, 0x50]
                    if !strongID { flag("sfdpSignature") }
                }
            }
        } else { payload.append(byte) }
        payloadCount += 1
        chunkCount += 1
    }

    mutating func close(end: Int, into output: inout LogicOutput) {
        if let command {
            // RES can be just a wake-up opcode, without the optional ID.
            if !(opcode == 0xab && words == 1) {
                if words < 1 + command.address { flag("truncatedAddress") }
                else if words < 1 + command.address + command.dummy { flag("truncatedDummy") }
                else if (command.flow == .read || command.flow == .write) && payloadCount == 0 {
                    flag("missingData")
                } else if opcode == 0x9f && payloadCount < 3 { flag("shortID") }
            }
        } else if !clipped { flag("missingOpcode") }
        emit(end: end, final: true, into: &output)
    }

    private func emit(end: Int, final: Bool, into output: inout LogicOutput) {
        let skip = payloadCount - chunkCount
        let kind = command == nil ? "partial" : skip == 0 ? "command" : "data"
        var item = LogicEvent(first: first, count: end - first, kind: kind, value: "", errors: errors)
        if output.wantsEvent {
            item.fields["transaction"] = String(number)
            item.fields["more"] = String(!final)
            if final {
                item.fields["wireBytes"] = String(words)
                item.fields["totalDataBytes"] = String(payloadCount)
            }
            if let opcode, let command {
                let wake = opcode == 0xab && words == 1
                item.fields["opcode"] = flashHex(opcode)
                item.fields["command"] = command.name
                item.fields["direction"] = wake ? "control" : command.flow.rawValue
                item.value = command.name
                if command.address > 0 {
                    item.fields["addressBytes"] = String(command.address)
                    if words > command.address {
                        let text = flashHex(address, bytes: command.address)
                        item.fields["address"] = text
                        item.value += " " + text
                    }
                }
                if command.dummy > 0 && !wake {
                    item.fields["dummyBytes"] = String(min(command.dummy, max(0, words - 1 - command.address)))
                }
                if chunkCount > 0 {
                    item.fields["dataOffset"] = String(skip)
                    item.fields["dataBytes"] = String(chunkCount)
                    if !miso && command.flow == .read { item.fields["miso"] = "unavailable" }
                    item.bytes = payload
                    item.value += " · " + (skip > 0 ? "+\(skip) " : "") + "\(chunkCount) B"
                    if skip == 0 { describe(opcode, item: &item) }
                }
                if command.flow == .unsupported { item.value += " " + flashHex(opcode) }
            } else { item.value = "CS · Incomplete" }
        }
        output.append(item)
    }

    private func describe(_ opcode: Int, item: inout LogicEvent) {
        switch opcode {
        case 0x9f where payload.count >= 3:
            item.fields["manufacturer"] = flashHex(payload[0])
            item.fields["memoryType"] = flashHex(payload[1])
            item.fields["capacityCode"] = flashHex(payload[2])
            item.value = "RDID " + payload.prefix(3).map { String(format: "%02X", $0) }.joined(separator: " ")
        case 0x05 where !payload.isEmpty:
            item.fields["wip"] = String(payload[0] & 1)
            item.fields["wel"] = String((payload[0] >> 1) & 1)
            item.value = "RDSR1 " + flashHex(payload[0])
        case 0x5a where address == 0 && payload.count >= 4 && !errors.contains("sfdpSignature"):
            item.fields["signature"] = "SFDP"
            if payload.count >= 8 {
                let version = "\(payload[5]).\(payload[4])"
                item.fields["version"] = version
                item.fields["parameterHeaders"] = String(payload[6] + 1)
                item.value = "SFDP " + version
            }
            if payload.count >= 16 {
                item.fields["firstParameterID"] = flashHex(payload[8] | (payload[15] << 8), bytes: 2)
                item.fields["firstParameterDWords"] = String(payload[11])
                let pointer = payload[12] | (payload[13] << 8) | (payload[14] << 16)
                item.fields["firstParameterPointer"] = flashHex(pointer, bytes: 3)
            }
        default: break
        }
    }
}

/// Called synchronously by decodeSPI, owned by one decode invocation.
private final class FlashSink: LogicEventConsumer, @unchecked Sendable {
    private let initialWidth: Int
    private let miso: Bool
    private var width: Int
    private var resetEnabled = false
    private var output: LogicOutput
    private var current: FlashTransaction?
    private var transactions = 0, complete = 0, dataBytes = 0
    private var strongID = false

    init(_ width: Int, miso: Bool, clipped: Bool, output: LogicOutput) {
        self.width = width
        initialWidth = width
        self.miso = miso
        self.output = output
        if clipped {
            current = FlashTransaction(number: 1, addressBytes: width, miso: miso, clipped: true,
                                       first: 0, errors: ["missingSelect"])
        }
    }

    func consume(_ event: LogicEvent) {
        switch event.kind {
        case "select":
            current = FlashTransaction(number: transactions + 1, addressBytes: width, miso: miso, clipped: false,
                                       first: event.first, errors: event.errors)
        case "word":
            current?.word(event, into: &output)
        case "partial":
            for issue in event.errors { current?.flag(issue) }
            current?.flag("truncated")
        case "deselect":
            for issue in event.errors { current?.flag(issue) }
            close(event.first + event.count)
        default: break
        }
    }

    private func close(_ end: Int) {
        guard var packet = current else { return }
        current = nil
        packet.close(end: end, into: &output)
        transactions += 1
        dataBytes += packet.payloadCount
        let valid = packet.errors.isEmpty
        if valid {
            complete += 1
            strongID = strongID || packet.strongID
            switch packet.opcode {
            case 0xb7: width = 4
            case 0xe9: width = 3
            case 0x99 where resetEnabled: width = initialWidth
            default: break
            }
        }
        resetEnabled = valid && packet.opcode == 0x66
    }

    func finish(_ wire: LogicOutput, end: Int) -> LogicOutput {
        if current != nil {
            current?.flag("missingDeselect")
            close(end)
        }
        output.baud = wire.baud
        output.details = wire.details
        output.details["protocol"] = "SPI Flash"
        output.details["transactions"] = String(transactions)
        output.details["validTransactions"] = String(complete)
        output.details["initialAddressBytes"] = String(initialWidth)
        output.details["finalAddressBytes"] = String(width)
        output.details["dataBytes"] = String(dataBytes)
        output.details["miso"] = miso ? "observed" : "unavailable"
        if transactions == 0 { output.details["reason"] = "noSelection" }
        let evidence = strongID || complete >= 2 ? 1.0 : 0.72
        output.confidence = min(1, wire.confidence / 0.99) * evidence * Double(complete) / Double(max(1, transactions))
        return output
    }
}

extension LogicDecode {
    /// Offline 1 MHz mode-0 capture. Only constructs sample arrays.
    static func spiFlashExample() -> [String: [UInt8]] {
        var tx = [UInt8](), rx = [UInt8](), clk = [UInt8](), cs = [UInt8]()
        func state(_ d: UInt8 = 0, _ q: UInt8 = 0, _ high: UInt8 = 0, _ idle: UInt8 = 0) {
            for _ in 0..<5 {
                tx.append(d)
                rx.append(q)
                clk.append(high)
                cs.append(idle)
            }
        }
        func transaction(_ command: [UInt8], response: [UInt8]) {
            state(0, 0, 0, 1)
            state()
            for i in 0..<(command.count + response.count) {
                let a = i < command.count ? command[i] : 0
                let b = i < command.count ? 0 : response[i - command.count]
                for bit in (0..<8).reversed() {
                    let d = (a >> bit) & 1, q = (b >> bit) & 1
                    state(d, q)
                    state(d, q, 1)
                }
            }
            state()
            state(0, 0, 0, 1)
        }
        transaction([0x9f], response: [0xef, 0x40, 0x18])
        transaction([0x05], response: [0x02])
        transaction([0x0b, 0x00, 0x12, 0x30, 0], response: Array("ScopeDesk".utf8))
        transaction([0x5a, 0, 0, 0, 0], response: [0x53, 0x46, 0x44, 0x50, 6, 1, 0, 0xff,
                                                  0, 6, 1, 16, 0x30, 0, 0, 0xff])
        return ["A0": tx, "A1": clk, "B0": rx, "B1": cs]
    }
}
