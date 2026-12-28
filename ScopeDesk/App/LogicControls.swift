import SwiftUI

extension LogicBus {
    var dataPin: String {
        switch self {
        case .spi, .spiflash: return "MOSI"
        case .i2c, .i2creg, .smbus, .pmbus: return "SDA"
        case .jtag: return "TDI"
        case .swd: return "SWDIO"
        case .swo: return "SWO"
        case .i2s, .lj, .rj, .tdm: return "SD"
        case .can, .canfd, .uart, .lin, .modbus, .dmx512, .flexray: return "RXD"
        case .arinc429, .mil1553: return L("Positive / 3-level")
        case .rs232: return "RS-232"
        case .onewire: return "DQ"
        case .nec: return "IR"
        case .ws2812: return "DIN"
        case .usbls, .usbfs: return "D+"
        case .usbpd: return "CC"
        }
    }

    var hint: String {
        switch self {
        case .uart: return L("Logic RXD idles high. For short messages or repeated bytes, specify the bit rate.")
        case .rs232: return L("RS-232 idles negative. The decoder inverts the line. Choose UART on the logic side of a transceiver.")
        case .lin: return L("Frames start at the break and sync byte. Without an LDF the decoder infers data length from the message.")
        case .can: return L("Classical CAN on recessive-high RXD. Supports 11/29-bit IDs, remote frames and CRC-15.")
        case .canfd: return L("ISO CAN FD on RXD with rate switching and CRC-17/21. Both phases require at least 4 samples per bit.")
        case .i2c: return L("SDA and SCL must share a timebase. Supports repeated starts, 7/10-bit addresses and ACK/NACK.")
        case .spi: return L("Without chip select, alignment begins at the first sampling edge. Check mode, word size and bit order.")
        case .i2s: return L("I²S delays data by one bit after WS changes. Auto word size follows slot width. Set it manually for padded words.")
        case .lj: return L("Left justified. Read the MSB at the WS transition. Left defaults high. Word size excludes trailing padding.")
        case .rj: return L("Right justified. The LSB occupies the last clock in the slot. Left defaults high. Check word and slot sizes.")
        case .tdm: return L("TDM starts a frame at the FS edge and reads slots 0…N−1 after the delay. Match slot count, width and delay to the device.")
        case .modbus: return L("Modbus RTU logic input at the receiver. Groups frames by silent intervals and verifies CRC-16.")
        case .dmx512: return L("250 kbit/s · 8N2. A break precedes the start code and up to 512 slots.")
        case .onewire: return L("Single-wire digital input. Decodes reset, presence pulses and time slots at standard and overdrive speeds.")
        case .nec: return L("Select active-low demodulated output. Supports standard, extended and repeat codes.")
        case .ws2812: return L("MSB first, GRB order. Colors are shown in RGB. Use at least 20 MS/s.")
        case .usbls: return L("USB low speed · 1.5 Mbit/s. Capture D+ and D− together at 6 MS/s or higher.")
        case .usbfs: return L("USB full speed · 12 Mbit/s. Capture D+ and D− together at 48 MS/s or higher.")
        case .usbpd: return L("USB-C Power Delivery. Select the active CC line to decode BMC, headers, data objects and CRC-32.")
        case .swd: return L("Read requests, ACK and data parity on rising SWCLK. Match turnaround cycles to the target.")
        case .swo: return L("Decode ITM stimulus ports, hardware packets and timestamps. Use at least 4 samples per bit for NRZ or 8 for Manchester.")
        case .jtag: return L("Track TAP states and IR/DR scans. With no reset in the selection, decoding starts in Idle.")
        case .spiflash: return L("Single-bit SPI NOR requires CS. Without MISO, only commands, addresses and writes are decoded.")
        case .i2creg: return L("Pair address pointer writes with subsequent reads. Match pointer length and byte order to the device.")
        case .smbus: return L("Check common transactions by length and PEC. Select Required if the device specifies PEC.")
        case .pmbus: return L("Interpret readings using PAGE, QUERY and VOUT_MODE. Override only for a known device format.")
        case .flexray: return L("One RXD at 2.5, 5 or 10 Mbit/s. Full-frame CRC identifies channel A/B. The cluster schedule remains unknown.")
        case .mil1553: return L("1 Mbit/s Manchester. Group by sync, data words and response timing. Command and status may be ambiguous without message context.")
        case .arinc429: return L("Bipolar return-to-zero. Labels use three octal digits. Interpret SDI, data and SSM using the device definition.")
        }
    }

    var clockPin: String { audio ? "BCLK" : twoWire ? "SCL" : self == .jtag ? "TCK" : self == .swd ? "SWCLK" : "SCK" }
    var syncPin: String { self == .tdm ? "FS" : "WS" }

    func pin(_ name: String, _ options: LogicOptions) -> String {
        if name == options.data { return bipolar ? (options.inverted ? "−" : "+") : dataPin }
        if bipolar && name == options.secondary { return options.inverted ? "+" : "−" }
        if clocked && name == options.clock { return clockPin }
        if name == options.secondary { return usbPair ? "D−" : self == .jtag ? "TDO" : "MISO" }
        if name == options.select { return audio ? syncPin : self == .jtag ? "TMS" : "CS" }
        return ""
    }
}

struct DeskLogicControls: View {
    @ObservedObject var desk: DeskModel
    var allowExamples=true
    private var bus: LogicBus { desk.logic.bus }
    private var names: [String] { desk.frame.channels }

    var body: some View {
        Group {
            DeskSection(L("Protocol analysis"), "point.3.connected.trianglepath.dotted") {
                Picker(L("Protocol"), selection: Binding(get: { desk.logic.bus }, set: desk.changeBus)) {
                    ForEach(LogicBus.allCases, id: \.self) { Text($0.title).tag($0) }
                }.controlSize(.regular)
                HStack {
                    Button { desk.identifyBus() } label: {
                        Label(desk.detecting ? L("Detecting…") : L("Auto detect"), systemImage: "scope")
                    }.controlSize(.regular).disabled(desk.locked)
                    if allowExamples {
                        Menu {
                            ForEach(LogicBus.allCases, id: \.self) { item in
                                Button(item.exampleTitle) { desk.showLogicDemo(item) }
                            }
                        } label: { Label(L("Load example"), systemImage: "waveform") }
                            #if os(macOS)
                            .menuStyle(.borderlessButton)
                            #endif
                            .fixedSize().disabled(desk.locked)
                    }
                }
                if desk.frame.intervalS == nil {
                    number(L("Sample rate"), supplied($desk.logic.rateHz, default: 0), "S/s")
                    DeskHint(L("The input has no timebase. Enter a verified sample rate only. This setting applies to protocol analysis."))
                }
                if let scan = desk.recentDetection {
                    candidates(scan)
                }
                if bus.audio, let report = desk.logicReport {
                    audioStatus(report.details)
                }
            }
            if let event = desk.selectedLogicEvent {
                DeskDivider()
                details(event)
            }
            DeskDivider()
            DeskSection(L("Signal mapping"), "arrow.left.arrow.right") {
                pin(bus.dataPin, $desk.logic.data)
                if bus.clocked { pin(bus.clockPin, $desk.logic.clock) }
                if bus.usbPair { optionalPin("D−", $desk.logic.secondary) }
                if bus.bipolar {
                    optionalPin(L("Negative pulse"), $desk.logic.secondary)
                    if desk.logic.secondary == nil {
                        DeskHint(L("One three-level input. Positive and negative pulses are measured on either side of zero."))
                    }
                    if bus == .arinc429 {
                        DeskHint(L("Swapping polarity can still pass odd parity. Confirm polarity with a known label."))
                    }
                }
                if bus == .jtag {
                    optionalPin("TDO", $desk.logic.secondary)
                    optionalPin("TMS", $desk.logic.select)
                }
                if bus == .spi || bus == .spiflash {
                    optionalPin("MISO", $desk.logic.secondary)
                    optionalPin("CS", $desk.logic.select)
                    if desk.logic.swappedSPI != nil {
                        Button { desk.swapSPIData() } label: {
                            Label(L("Swap MOSI / MISO"), systemImage: "arrow.left.arrow.right")
                        }.disabled(desk.locked)
                        if bus == .spi, desk.recentDetection?.identified?.options.bus == .spi {
                            DeskHint(L("Timing alone cannot identify direction. Check the pins or a known command."))
                        }
                    }
                    if desk.logic.select != nil { Toggle(L("Active-high chip select"), isOn: $desk.logic.activeHigh) }
                }
                if bus.audio { optionalPin(bus.syncPin, $desk.logic.select) }
                Toggle(bus.bipolar ? L("Swap polarity") : L("Invert main data line"), isOn: $desk.logic.inverted)
                let mid = desk.page.metrics[desk.logic.data]?.midLevel ?? 0
                Toggle(L("Auto threshold per channel"), isOn: automatic($desk.logic.threshold, default: mid))
                if desk.logic.threshold != nil {
                    number(bus.bipolar && desk.logic.secondary == nil ? L("3-level zero") : L("Logic threshold"),
                           supplied($desk.logic.threshold, default: mid), desk.frame.unit)
                }
                number(L("Hysteresis ±"), $desk.logic.hysteresis, desk.frame.unit)
                if let report = desk.logicReport, desk.logic.threshold == nil {
                    let levels = desk.logic.names.compactMap { pin in
                        report.levels[pin].map { desk.inputLabel(pin) + " " + compact($0, desk.frame.unit) }
                    }
                    Text(levels.joined(separator: "  ")).font(mono(10.5)).foregroundStyle(DeskColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            DeskDivider()
            parameters
        }.disabled(desk.detecting)
    }

    private func automatic(_ value: Binding<Double?>, default initial: Double) -> Binding<Bool> {
        Binding(get: { value.wrappedValue == nil }, set: { value.wrappedValue = $0 ? nil : initial })
    }

    private func supplied(_ value: Binding<Double?>, default initial: Double) -> Binding<Double> {
        Binding(get: { value.wrappedValue ?? initial }, set: { value.wrappedValue = $0 })
    }

    private func pin(_ title: String, _ name: Binding<String>) -> some View {
        Picker(title, selection: name) {
            if !names.contains(name.wrappedValue) { Text(L("Select")).tag(name.wrappedValue) }
            ForEach(names, id: \.self) { Text(desk.inputLabel($0,detailed:true)).tag($0) }
        }
    }

    private func optionalPin(_ title: String, _ name: Binding<String?>) -> some View {
        Picker(title, selection: name) {
            Text(bus.bipolar ? L("One 3-level input") :
                 bus.audio || bus == .jtag || (bus == .spiflash && title == "CS") ? L("Select") : L("Unconnected")).tag(String?.none)
            ForEach(names, id: \.self) { Text(desk.inputLabel($0,detailed:true)).tag(String?.some($0)) }
        }
    }

    private func candidates(_ scan: LogicDetection) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(scan.identified == nil ? L("Weak or close matches. Check the settings.") : L("Protocol candidates · score"))
                .font(.caption).foregroundStyle(scan.identified == nil ? DeskColor.amber : DeskColor.muted)
            ForEach(Array(scan.candidates.prefix(3).enumerated()), id: \.offset) { _, item in
                Button { desk.useCandidate(item) } label: {
                    HStack {
                        Text(item.options.bus.title).foregroundStyle(DeskColor.accent)
                        Text(item.options.names.joined(separator: " ")).foregroundStyle(DeskColor.muted)
                        Spacer()
                        Text("\(Int((item.confidence * 100).rounded()))%")
                    }.font(mono(11)).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            if scan.range != desk.gateRange {
                DeskHint(L("Detection uses {0} samples. Decoding covers the full selection.", scan.range.count))
            }
        }.padding(10).background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 6))
    }

    private var parameters: some View {
        DeskSection(L("Decode settings"), "slider.horizontal.3") {
            extendedFormat
            if bus.configurableBaud {
                let nominal = desk.logicReport?.baud ?? defaultRate
                Toggle(bus == .canfd ? L("Auto arbitration rate") : L("Estimate bit rate"),
                       isOn: automatic($desk.logic.baud, default: nominal))
                if desk.logic.baud != nil {
                    number(bus == .canfd ? L("Arbitration rate") : L("Rate"), supplied($desk.logic.baud, default: nominal), "bit/s")
                }
                if bus == .canfd {
                    let fast = desk.logicReport?.dataBaud ?? 2_000_000
                    Toggle(L("Auto data rate"), isOn: automatic($desk.logic.dataBaud, default: fast))
                    if desk.logic.dataBaud != nil {
                        number(L("Data rate"), supplied($desk.logic.dataBaud, default: fast), "bit/s")
                    }
                }
            }
            if bus.serialFormat {
                if bus != .modbus {
                    Picker(L("Data bits"), selection: $desk.logic.dataBits) {
                        ForEach(5...8, id: \.self) { Text(String($0)).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Picker(L("Parity"), selection: $desk.logic.parity) {
                    Text(L("None")).tag(LogicParity.none)
                    Text(L("Even")).tag(LogicParity.even)
                    Text(L("Odd")).tag(LogicParity.odd)
                }.pickerStyle(.segmented)
                Picker(L("Stop bits"), selection: $desk.logic.stopBits) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                }.pickerStyle(.segmented)
            }
            if bus == .spi {
                Picker(L("SPI mode"), selection: $desk.logic.spiMode) {
                    ForEach(0...3, id: \.self) { Text(String($0)).tag($0) }
                }.pickerStyle(.segmented)
                integer(L("Word size"), $desk.logic.wordBits, "bit")
                Toggle(L("LSB first"), isOn: $desk.logic.lsbFirst)
            }
            if bus.audio { audioFormat }
            DeskHint(bus.hint)
            if let report = desk.logicReport {
                ForEach(report.details.keys.sorted(), id: \.self) { key in
                    property(LogicEvent.fieldTitle(key), report.details[key] ?? "").help(key)
                }
            }
        }
    }

    @ViewBuilder private func audioStatus(_ fields: [String: String]) -> some View {
        if let rate = fields["sampleRateHz"].flatMap(Double.init) {
            HStack {
                Text(compact(rate, "Hz", digits: 6)).foregroundStyle(DeskColor.accent)
                Spacer()
                if let bits = fields["wordBits"], let n = fields["slots"] {
                    Text(L("{0} channels · {1} bit", n, bits)).foregroundStyle(DeskColor.muted)
                }
            }.font(mono(12, .medium))
            if let slots = fields["slots"].flatMap(Int.init) {
                PCMControls(desk: desk, slots: slots, rate: rate)
                    .id(desk.page.id.uuidString + bus.rawValue + String(slots))
            }
        }
        let evidence = desk.recentDetection?.candidates.first { $0.options == desk.logic }?.evidence
        if evidence != nil {
            let edge = desk.logic.fallingClock == true ? L("Falling edge") : L("Rising edge")
            let pole = desk.logic.frameActiveLow == true ? L("low") : L("high")
            let sync = bus == .tdm ? L("FS active {0} · {1} clocks of delay", pole, desk.logic.bitDelay ?? 1) : L("Check left and right WS levels")
            DeskHint(L("Suggested · {0} · {1}", edge, sync))
        }
        if let choices = fields["possibleLayouts"] ?? evidence?["possibleLayouts"] {
            DeskHint(L("Several slot counts and widths fit. Check ") + choices.replacingOccurrences(of: ",", with: L(", ")))
        } else if fields["ambiguity"] == "lj,rj" {
            DeskHint(L("LJ and RJ timing is identical when word and slot widths match."))
        } else if fields["reason"] != nil {
            DeskHint(L("Incomplete sync or slot mismatch. Check edge, slot count, width and word size."))
        }
        if evidence?["widthSource"] == "paddingCandidate" {
            DeskHint(L("Suggested size relies on padding. Low bits could be part of a sample. Check the device format."))
        }
    }

    @ViewBuilder private var audioFormat: some View {
        Picker(L("Valid bits"), selection: $desk.logic.wordBits) {
            Text(L("Slot width")).tag(0)
            ForEach([8, 16, 20, 24, 32], id: \.self) { Text("\($0) bit").tag($0) }
        }
        Toggle(L("Estimate slot width"), isOn: Binding(get: { desk.logic.slotBits == nil }, set: { automatic in
            let width = desk.logicReport?.details["slotBits"].flatMap(Int.init) ?? max(16, desk.logic.wordBits)
            desk.logic.slotBits = automatic ? nil : width
        }))
        if desk.logic.slotBits != nil {
            integer(L("Slot size"), Binding(get: { desk.logic.slotBits ?? 16 }, set: { desk.logic.slotBits = $0 }), "bit")
        }
        if bus == .tdm {
            Picker(L("Slots per frame"), selection: $desk.logic.slots) {
                Text(L("Infer from frame and slot widths")).tag(Int?.none)
                ForEach(2...32, id: \.self) { Text(String($0)).tag(Int?.some($0)) }
            }
            integer(L("Sync delay"), Binding(get: { desk.logic.bitDelay ?? 1 }, set: { desk.logic.bitDelay = $0 }), "BCLK")
        }
        Picker(L("Sampling edge"), selection: Binding(get: { desk.logic.fallingClock ?? false },
                                             set: { desk.logic.fallingClock = $0 })) {
            Text(L("Rising")).tag(false)
            Text(L("Falling")).tag(true)
        }.pickerStyle(.segmented)
        Picker(bus == .tdm ? L("FS active") : L("Left WS"), selection: Binding(
            get: { desk.logic.frameActiveLow ?? (bus == .i2s) }, set: { desk.logic.frameActiveLow = $0 })) {
            Text(L("high")).tag(false)
            Text(L("low")).tag(true)
        }.pickerStyle(.segmented)
    }

    @ViewBuilder private var extendedFormat: some View {
        if bus == .swo {
            Picker(L("Encoding"), selection: $desk.logic.swoEncoding) {
                Text("NRZ").tag(SWOEncoding.nrz)
                Text(L("Manchester")).tag(SWOEncoding.manchester)
            }.pickerStyle(.segmented)
        }
        if bus == .swd {
            Picker(L("Turnaround cycles"), selection: $desk.logic.turnaround) {
                ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.segmented)
        }
        if bus == .spiflash {
            Picker(L("SPI mode"), selection: $desk.logic.spiMode) {
                Text("0").tag(0)
                Text("3").tag(3)
            }.pickerStyle(.segmented)
            Picker(L("Initial address"), selection: $desk.logic.addressBytes) {
                Text(L("3 bytes")).tag(3)
                Text(L("4 bytes")).tag(4)
            }.pickerStyle(.segmented)
        }
        if bus == .i2creg {
            Picker(L("Pointer bytes"), selection: $desk.logic.registerBytes) {
                ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.segmented)
            if desk.logic.registerBytes > 1 { Toggle(L("Little-endian address"), isOn: $desk.logic.registerLittleEndian) }
            Toggle(L("Little-endian data"), isOn: $desk.logic.dataLittleEndian)
        }
        if bus == .smbus || bus == .pmbus {
            Picker("PEC", selection: $desk.logic.pec) {
                Text(L("Auto")).tag(LogicPEC.auto)
                Text(L("Required")).tag(LogicPEC.required)
                Text(L("Off")).tag(LogicPEC.off)
            }.pickerStyle(.segmented)
        }
        if bus == .pmbus {
            Toggle(L("Confirm LINEAR11 measurement words"), isOn: $desk.logic.pmbusLinear)
            Picker(L("VOUT exponent"), selection: $desk.logic.pmbusVoutExponent) {
                Text(L("Read from message")).tag(Int?.none)
                ForEach(-16...15, id: \.self) { Text(String($0)).tag(Int?.some($0)) }
            }
        }
    }

    private var defaultRate: Double {
        switch bus {
        case .can, .canfd: return 500_000
        case .onewire: return 15_000
        case .usbpd: return 300_000
        case .swo, .mil1553: return 1_000_000
        case .flexray: return 10_000_000
        case .arinc429: return 100_000
        case .lin, .modbus: return 19_200
        default: return 115_200
        }
    }

    private func property(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).foregroundStyle(DeskColor.muted)
            Spacer(minLength: 3)
            Text(value).multilineTextAlignment(.trailing).textSelection(.enabled)
        }.font(mono(11)).fixedSize(horizontal: false, vertical: true)
    }

    private func details(_ event: LogicEvent) -> some View {
        DeskSection(L("Selected event · ") + event.displayKind, "text.viewfinder") {
            Text(event.displayValue).font(mono(13, .medium)).textSelection(.enabled)
                .foregroundStyle(event.errors.isEmpty ? DeskColor.accent : DeskColor.amber)
            if !event.errors.isEmpty {
                Text(event.displayErrors.joined(separator: " · ")).foregroundStyle(DeskColor.amber)
                    .help(event.errors.joined(separator: " · "))
            }
            HStack {
                Button(L("Locate in time")) { desk.showLogicInTime() }
                if !event.bytes.isEmpty {
                    Button(L("Copy bytes")) {
                        let hex = event.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                        copyDeskText(hex)
                        desk.status = L("Bytes copied · {0}", event.bytes.count)
                    }
                }
            }
            property(L("Source start"), String(desk.frame.first + event.first))
            property(L("Samples"), String(event.count))
            if !event.bytes.isEmpty {
                let hex = event.bytes.prefix(64).map { String(format: "%02X", $0) }.joined(separator: " ")
                Text(hex + (event.bytes.count > 64 ? " …" : "")).font(mono(11))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(event.fields.keys.sorted(), id: \.self) { key in
                property(LogicEvent.fieldTitle(key), event.fields[key] ?? "").help(key)
            }
        }
    }
}
