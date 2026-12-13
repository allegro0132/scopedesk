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
        case .arinc429, .mil1553: return "正脉冲 / 三电平"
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
        case .uart: return "逻辑侧 RXD 空闲为高。短报文或重复字节建议手动指定速率。"
        case .rs232: return "线路侧空闲为负电平，解码时已反相。收发器逻辑侧请选 UART。"
        case .lin: return "按 Break 和同步字定位。未提供 LDF，数据长度取自观测到的报文。"
        case .can: return "经典 CAN · 使用高电平隐性的 RXD。支持 11 / 29 位标识符、远程帧和 CRC-15。"
        case .canfd: return "ISO CAN FD · 使用 RXD。支持速率切换和 CRC-17/21。两段都需要每位至少 4 个样点。"
        case .i2c: return "SDA 与 SCL 需要同一时基。支持重复起始、7 / 10 位地址和 ACK / NACK。"
        case .spi: return "未接片选时从第一个采样沿开始对齐，请核对模式、字长和位序。"
        case .i2s: return "标准 I²S · WS 跳变后延迟一位。自动字长按时隙估计，补零的短字可手动设置。"
        case .lj: return "左对齐 · WS 切换时读取最高位。默认左高。有效字长不含槽尾填充。"
        case .rj: return "右对齐 · 最低位在当前时隙末拍。默认左高。请核对有效字长和槽宽。"
        case .tdm: return "时分复用 · FS 边沿开始一帧，延迟后依次读取时隙 0…N−1。请根据设备设置确认时隙数、槽宽与延迟。"
        case .modbus: return "Modbus RTU · 接收端逻辑信号。按帧间隔分组并验证 CRC-16。"
        case .dmx512: return "250 kbit/s · 8N2。按 Break 定位起始码和最多 512 个槽。"
        case .onewire: return "单总线数字信号。按复位、存在脉冲和时隙解析，支持标准与高速模式。"
        case .nec: return "选择低有效的解调输出，支持标准、扩展地址及重复码。"
        case .ws2812: return "高位在前，按 GRB 顺序解码。颜色以 RGB 显示，建议采样率至少 20 MS/s。"
        case .usbls: return "USB 低速 · 1.5 Mbit/s。同步采集 D+ 和 D−，至少 6 MS/s。"
        case .usbfs: return "USB 全速 · 12 Mbit/s。同步采集 D+ 和 D−，至少 48 MS/s。"
        case .usbpd: return "USB-C 供电协商 · 选择有通信的 CC 线。解码 BMC、消息头、数据对象与 CRC-32。"
        case .swd: return "在 SWCLK 上升沿读取请求、ACK 和数据校验。换向设置需与目标一致。"
        case .swo: return "解析 ITM 刺激端口、硬件包和时间戳。NRZ 每位至少 4 点，Manchester 每位至少 8 点。"
        case .jtag: return "跟踪 TAP 状态与 IR、DR 扫描。选区内无复位时假设从 Idle 开始。"
        case .spiflash: return "单线 SPI NOR · 必须选择 CS。MISO 可选，未接时仅解析命令、地址和写入数据。"
        case .i2creg: return "将写入的地址指针与后续读操作配对。请按器件手册选择指针字节数和字节序。"
        case .smbus: return "按操作长度和 PEC 检查常见事务。已知器件需要校验时请选择必需。"
        case .pmbus: return "结合 PAGE、QUERY 和 VOUT_MODE 解释测量值。仅在器件确认格式时手工设置。"
        case .flexray: return "单路 RXD，可选 2.5 / 5 / 10 Mbit/s。通道 A / B 根据整帧 CRC 匹配，无法确定集群调度。"
        case .mil1553: return "1 Mbit/s 双相编码。按同步、数据字和应答时序分组。缺少消息上下文时保留命令 / 状态歧义。"
        case .arinc429: return "双极归零。标签使用三位八进制，SDI、数据和 SSM 请按对应设备定义解释。"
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
    private var bus: LogicBus { desk.logic.bus }
    private var names: [String] { desk.frame.channels }

    var body: some View {
        Group {
            DeskSection("协议分析", "point.3.connected.trianglepath.dotted") {
                Picker("协议", selection: Binding(get: { desk.logic.bus }, set: desk.changeBus)) {
                    ForEach(LogicBus.allCases, id: \.self) { Text($0.title).tag($0) }
                }.controlSize(.regular)
                HStack {
                    Button { desk.identifyBus() } label: {
                        Label(desk.detecting ? "识别中…" : "自动识别", systemImage: "scope")
                    }.controlSize(.regular).disabled(desk.locked)
                    Menu {
                        ForEach(LogicBus.allCases, id: \.self) { item in
                            Button(item.title + " 示例") { desk.showLogicDemo(item) }
                        }
                    } label: { Label("载入示例", systemImage: "waveform") }
                        .menuStyle(.borderlessButton).fixedSize().disabled(desk.locked)
                }
                if desk.plot != .logic {
                    Button("返回数字波形") { desk.plot = .logic }
                }
                if desk.frame.intervalS == nil {
                    number("采样率", supplied($desk.logic.rateHz, default: 0), "S/s")
                    DeskHint("输入记录没有时基。仅当采样率已确认时填写，数值仅用于协议分析。")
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
            DeskSection("信号分配", "arrow.left.arrow.right") {
                pin(bus.dataPin, $desk.logic.data)
                if bus.clocked { pin(bus.clockPin, $desk.logic.clock) }
                if bus.usbPair { optionalPin("D−", $desk.logic.secondary) }
                if bus.bipolar {
                    optionalPin("负脉冲", $desk.logic.secondary)
                    if desk.logic.secondary == nil {
                        DeskHint("单路三电平输入。零位两侧分别提取正脉冲、负脉冲。")
                    }
                    if bus == .arinc429 {
                        DeskHint("正负互换仍可通过奇校验，请用已知标签核对极性。")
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
                            Label("互换 MOSI / MISO", systemImage: "arrow.left.arrow.right")
                        }.disabled(desk.locked)
                        if bus == .spi, desk.recentDetection?.identified?.options.bus == .spi {
                            DeskHint("时序无法区分收发方向，请核对引脚或已知命令。")
                        }
                    }
                    if desk.logic.select != nil { Toggle("片选高有效", isOn: $desk.logic.activeHigh) }
                }
                if bus.audio { optionalPin(bus.syncPin, $desk.logic.select) }
                Toggle(bus.bipolar ? "互换正负极性" : "反相主数据线", isOn: $desk.logic.inverted)
                let mid = desk.page.metrics[desk.logic.data]?.midLevel ?? 0
                Toggle("各路自动阈值", isOn: automatic($desk.logic.threshold, default: mid))
                if desk.logic.threshold != nil {
                    number(bus.bipolar && desk.logic.secondary == nil ? "三电平零位" : "逻辑阈值",
                           supplied($desk.logic.threshold, default: mid), desk.frame.unit)
                }
                number("迟滞 ±", $desk.logic.hysteresis, desk.frame.unit)
                if let report = desk.logicReport, desk.logic.threshold == nil {
                    let levels = desk.logic.names.compactMap { pin in
                        report.levels[pin].map { pin + " " + compact($0, desk.frame.unit) }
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
            if !names.contains(name.wrappedValue) { Text("请选择").tag(name.wrappedValue) }
            ForEach(names, id: \.self) { Text($0).tag($0) }
        }
    }

    private func optionalPin(_ title: String, _ name: Binding<String?>) -> some View {
        Picker(title, selection: name) {
            Text(bus.bipolar ? "单路三电平" :
                 bus.audio || bus == .jtag || (bus == .spiflash && title == "CS") ? "请选择" : "未接").tag(String?.none)
            ForEach(names, id: \.self) { Text($0).tag(String?.some($0)) }
        }
    }

    private func candidates(_ scan: LogicDetection) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(scan.identified == nil ? "证据不足或结果接近，请核对" : "候选协议 · 识别评分")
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
                DeskHint("识别取 \(scan.range.count) 点，解码覆盖全部选区。")
            }
        }.padding(10).background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 6))
    }

    private var parameters: some View {
        DeskSection("解码参数", "slider.horizontal.3") {
            extendedFormat
            if bus.configurableBaud {
                let nominal = desk.logicReport?.baud ?? defaultRate
                Toggle(bus == .canfd ? "自动仲裁速率" : "自动估计速率",
                       isOn: automatic($desk.logic.baud, default: nominal))
                if desk.logic.baud != nil {
                    number(bus == .canfd ? "仲裁速率" : "速率", supplied($desk.logic.baud, default: nominal), "bit/s")
                }
                if bus == .canfd {
                    let fast = desk.logicReport?.dataBaud ?? 2_000_000
                    Toggle("自动数据速率", isOn: automatic($desk.logic.dataBaud, default: fast))
                    if desk.logic.dataBaud != nil {
                        number("数据速率", supplied($desk.logic.dataBaud, default: fast), "bit/s")
                    }
                }
            }
            if bus.serialFormat {
                if bus != .modbus {
                    Picker("数据位", selection: $desk.logic.dataBits) {
                        ForEach(5...8, id: \.self) { Text(String($0)).tag($0) }
                    }.pickerStyle(.segmented)
                }
                Picker("校验", selection: $desk.logic.parity) {
                    Text("无").tag(LogicParity.none)
                    Text("偶").tag(LogicParity.even)
                    Text("奇").tag(LogicParity.odd)
                }.pickerStyle(.segmented)
                Picker("停止位", selection: $desk.logic.stopBits) {
                    Text("1").tag(1)
                    Text("2").tag(2)
                }.pickerStyle(.segmented)
            }
            if bus == .spi {
                Picker("SPI 模式", selection: $desk.logic.spiMode) {
                    ForEach(0...3, id: \.self) { Text(String($0)).tag($0) }
                }.pickerStyle(.segmented)
                integer("字长", $desk.logic.wordBits, "bit")
                Toggle("低位在前", isOn: $desk.logic.lsbFirst)
            }
            if bus.audio { audioFormat }
            DeskHint(bus.hint)
            if let report = desk.logicReport {
                ForEach(report.details.keys.sorted(), id: \.self) { key in
                    property(key, report.details[key] ?? "")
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
                    Text("\(n) 路 · \(bits) bit").foregroundStyle(DeskColor.muted)
                }
            }.font(mono(12, .medium))
            if let slots = fields["slots"].flatMap(Int.init) {
                PCMControls(desk: desk, slots: slots, rate: rate)
                    .id(desk.page.id.uuidString + bus.rawValue + String(slots))
            }
        }
        let evidence = desk.recentDetection?.candidates.first { $0.options == desk.logic }?.evidence
        if evidence != nil {
            let edge = desk.logic.fallingClock == true ? "下降沿" : "上升沿"
            let pole = desk.logic.frameActiveLow == true ? "低" : "高"
            let sync = bus == .tdm ? "FS \(pole)有效 · 延迟 \(desk.logic.bitDelay ?? 1) 拍" : "请核对 WS 左右声道"
            DeskHint("识别建议 · \(edge) · \(sync)")
        }
        if let choices = fields["possibleLayouts"] ?? evidence?["possibleLayouts"] {
            DeskHint("时隙数 × 槽宽有多种可能，请核对 " + choices.replacingOccurrences(of: ",", with: "、"))
        } else if fields["ambiguity"] == "lj,rj" {
            DeskHint("字长等于槽宽时，LJ 和 RJ 的时序相同。")
        } else if fields["reason"] != nil {
            DeskHint("缺少完整同步或时隙参数不匹配，请核对采样沿、时隙数、槽宽与字长。")
        }
        if evidence?["widthSource"] == "paddingCandidate" {
            DeskHint("字长按填充位推荐，低电平也可能属于样本。请核对设备格式。")
        }
    }

    @ViewBuilder private var audioFormat: some View {
        Picker("有效字长", selection: $desk.logic.wordBits) {
            Text("按槽宽").tag(0)
            ForEach([8, 16, 20, 24, 32], id: \.self) { Text("\($0) bit").tag($0) }
        }
        Toggle("自动估计槽宽", isOn: Binding(get: { desk.logic.slotBits == nil }, set: { automatic in
            let width = desk.logicReport?.details["slotBits"].flatMap(Int.init) ?? max(16, desk.logic.wordBits)
            desk.logic.slotBits = automatic ? nil : width
        }))
        if desk.logic.slotBits != nil {
            integer("时隙宽度", Binding(get: { desk.logic.slotBits ?? 16 }, set: { desk.logic.slotBits = $0 }), "bit")
        }
        if bus == .tdm {
            Picker("每帧时隙数", selection: $desk.logic.slots) {
                Text("由帧长与槽宽推导").tag(Int?.none)
                ForEach(2...32, id: \.self) { Text(String($0)).tag(Int?.some($0)) }
            }
            integer("同步延迟", Binding(get: { desk.logic.bitDelay ?? 1 }, set: { desk.logic.bitDelay = $0 }), "BCLK")
        }
        Picker("采样沿", selection: Binding(get: { desk.logic.fallingClock ?? false },
                                             set: { desk.logic.fallingClock = $0 })) {
            Text("上升").tag(false)
            Text("下降").tag(true)
        }.pickerStyle(.segmented)
        Picker(bus == .tdm ? "FS 有效" : "左声道 WS", selection: Binding(
            get: { desk.logic.frameActiveLow ?? (bus == .i2s) }, set: { desk.logic.frameActiveLow = $0 })) {
            Text("高").tag(false)
            Text("低").tag(true)
        }.pickerStyle(.segmented)
    }

    @ViewBuilder private var extendedFormat: some View {
        if bus == .swo {
            Picker("编码", selection: $desk.logic.swoEncoding) {
                Text("NRZ").tag(SWOEncoding.nrz)
                Text("Manchester").tag(SWOEncoding.manchester)
            }.pickerStyle(.segmented)
        }
        if bus == .swd {
            Picker("换向周期", selection: $desk.logic.turnaround) {
                ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.segmented)
        }
        if bus == .spiflash {
            Picker("SPI 模式", selection: $desk.logic.spiMode) {
                Text("0").tag(0)
                Text("3").tag(3)
            }.pickerStyle(.segmented)
            Picker("初始地址", selection: $desk.logic.addressBytes) {
                Text("3 字节").tag(3)
                Text("4 字节").tag(4)
            }.pickerStyle(.segmented)
        }
        if bus == .i2creg {
            Picker("指针字节", selection: $desk.logic.registerBytes) {
                ForEach(1...4, id: \.self) { Text(String($0)).tag($0) }
            }.pickerStyle(.segmented)
            if desk.logic.registerBytes > 1 { Toggle("地址小端序", isOn: $desk.logic.registerLittleEndian) }
            Toggle("数据小端序", isOn: $desk.logic.dataLittleEndian)
        }
        if bus == .smbus || bus == .pmbus {
            Picker("PEC", selection: $desk.logic.pec) {
                Text("自动").tag(LogicPEC.auto)
                Text("必需").tag(LogicPEC.required)
                Text("关闭").tag(LogicPEC.off)
            }.pickerStyle(.segmented)
        }
        if bus == .pmbus {
            Toggle("确认测量字采用 LINEAR11", isOn: $desk.logic.pmbusLinear)
            Picker("VOUT 指数", selection: $desk.logic.pmbusVoutExponent) {
                Text("从报文读取").tag(Int?.none)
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
        DeskSection("所选事件 · " + event.kind, "text.viewfinder") {
            Text(event.value).font(mono(13, .medium)).textSelection(.enabled)
                .foregroundStyle(event.errors.isEmpty ? DeskColor.accent : DeskColor.amber)
            if !event.errors.isEmpty {
                Text(event.errors.joined(separator: " · ")).foregroundStyle(DeskColor.amber)
            }
            HStack {
                Button("定位到时域") { desk.showLogicInTime() }
                if !event.bytes.isEmpty {
                    Button("复制字节") {
                        let hex = event.bytes.map { String(format: "%02X", $0) }.joined(separator: " ")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(hex, forType: .string)
                        desk.status = "已复制 \(event.bytes.count) 字节"
                    }
                }
            }
            property("源起点", String(desk.frame.first + event.first))
            property("点数", String(event.count))
            if !event.bytes.isEmpty {
                let hex = event.bytes.prefix(64).map { String(format: "%02X", $0) }.joined(separator: " ")
                Text(hex + (event.bytes.count > 64 ? " …" : "")).font(mono(11))
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(event.fields.keys.sorted(), id: \.self) { key in
                property(key, event.fields[key] ?? "")
            }
        }
    }
}
