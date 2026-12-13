import AppKit
import SwiftUI

struct DeskInspector: View {
    @ObservedObject var desk: DeskModel

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(Array(["采集", "触发", "分析", "MCP", "总线"].enumerated()), id: \.offset) { k, label in
                    Button {
                        if k == 4, desk.pcmBus != nil {
                            desk.returnToLogic()
                            return
                        }
                        desk.inspector = k
                        if k == 4 { desk.plot = .logic }
                    } label: {
                        Text(label).frame(maxWidth: .infinity)
                    }.buttonStyle(Chip(color: DeskColor.accent, active: desk.inspector == k))
                        .disabled(k == 4 && desk.pcmBus != nil && desk.locked)
                }
            }.padding(3).background(DeskColor.background, in: RoundedRectangle(cornerRadius: 7)).padding(15)
            DeskDivider()
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    switch desk.inspector {
                    case 0: sources
                    case 1: triggers
                    case 2: DeskAnalysisControls(desk: desk)
                    case 4: DeskLogicControls(desk: desk)
                    default: sharing
                    }
                }.id(String(desk.inspector) + (desk.inspector == 2 ? desk.plot.rawValue : ""))
                    .padding(17).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 12.5)).controlSize(.small)
    }

    @ViewBuilder private var sources: some View {
        Group {
            DeskSection("数据来源", "square.stack.3d.up") {
                Picker("来源", selection: Binding(get: { desk.request.source }, set: { value in
                    desk.request.source = value
                    desk.request.offset = 0
                    desk.request.record = 1
                    desk.request.raw = false
                    desk.request.splitLanes = false
                    desk.request.monitorCache = false
                    desk.request.demoBus = nil
                    desk.request.demoRadio = nil
                    desk.request.radioNoise = nil
                    desk.capture.mode = .sample
                    desk.armed = false
                })) {
                    ForEach(DeskSource.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.regular)
            }
            acquisitionModes
            switch desk.request.source {
            case .simulation:
                if let demo = desk.request.demoRadio {
                    DeskSection("射频模拟源", "antenna.radiowaves.left.and.right") {
                        Picker("波形", selection: Binding(get: { demo }, set: desk.showRadioDemo)) {
                            ForEach(RFDemo.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        LabeledContent("采样率", value: compact(demo.rate, "S/s"))
                        integer("每帧点数", $desk.request.simulation.samples)
                        number("均匀噪声峰值", Binding(get: { desk.request.radioNoise ?? demo.noise },
                                                   set: { desk.request.radioNoise = $0 }), "V")
                        speed
                        if let validation { DeskHint(validation) }
                        HStack {
                            Button("重置示例") { desk.showRadioDemo(demo) }
                            Button("返回模拟信号发生器") { desk.showAnalogDemo() }
                        }
                    }
                } else if let bus = desk.request.demoBus {
                    DeskSection("数字模拟源", "waveform.path") {
                        LabeledContent("协议", value: bus.title)
                        LabeledContent("采样率", value: compact(bus == .i2s ? LogicBus.lj.exampleRate : bus.exampleRate, "S/s"))
                        speed
                        Button("返回模拟信号发生器") { desk.showAnalogDemo() }
                        DeskHint("单次生成一轮示例。运行时按固定序列重复，Roll 按窗口分段读取。")
                    }
                } else { generator }
            case .file: files
            case .device: device
            }
            if desk.request.source != .device {
                DeskDivider()
                recording
            }
        }.disabled(desk.locked)
        DeskDivider()
        vertical
    }

    private var acquisitionModes: some View {
        DeskSection("采集方式", "waveform.path.ecg") {
            Picker("采集方式", selection: $desk.capture.mode) {
                Text("采样").tag(ScopeCaptureMode.sample)
                Text("峰值").tag(ScopeCaptureMode.peak)
                if desk.request.source != .device {
                    Text("平均").tag(ScopeCaptureMode.average)
                    Text("Roll").tag(ScopeCaptureMode.roll)
                }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.regular)
                .onChange(of: desk.capture.mode) { if $0 == .roll { desk.armed = false } }
            switch desk.capture.mode {
            case .sample: EmptyView()
            case .peak:
                integer("峰值检测窗口", $desk.capture.peakWidth, "点")
                DeskHint("按固定点数标出最低与最高电平。保留所有样点，可导出极值和对应点号。")
            case .average:
                integer("平均次数", $desk.capture.averages, "帧")
                if desk.request.source == .simulation {
                    DeskHint("每组 2–256 帧，信号相位对齐，每次叠加独立噪声。按单次可取得一组平均结果。")
                } else {
                    DeskHint(desk.request.followLatest
                             ? "每个新文件版本贡献一帧。请用跟随启动并保证触发对齐。"
                             : "按段取相同位置，单段文件则取连续等长页。请设置页长，确保各页相位对齐。")
                }
            case .roll:
                integer("滚动深度", $desk.capture.rollDepth, "点")
                DeskHint("连续追加到右端，不等待触发。遇到时间或点号断续时另起窗口。")
                if let n = desk.frame.metadata.details["rollResets"] {
                    LabeledContent("断续重置", value: n)
                }
            }
            if let message = validationMessage {
                Text(message).font(.caption).foregroundStyle(DeskColor.amber)
            }
        }
    }

    private var validationMessage: String? {
        do { try desk.capture.validate(); return nil }
        catch { return error.localizedDescription }
    }

    private var generator: some View {
        let name = desk.editChannel
        let signal = Binding(get: { desk.request.simulation.channels[name] ?? ScopeSimulation.Signal() },
                             set: { desk.request.simulation.channels[name] = $0 })
        let enabled = Binding(get: { desk.request.simulation.channels[name] != nil }, set: { on in
            desk.request.simulation.channels[name] = on ? ScopeSimulation().channels[name] : nil
        })
        return Group {
            DeskSection("采样与回放", "timer") {
                number("采样率", $desk.request.simulation.rateHz, "S/s")
                integer("每帧点数", $desk.request.simulation.samples)
                speed
                HStack {
                    Text("单帧时长").foregroundStyle(DeskColor.muted)
                    Spacer()
                    Text(compact(Double(desk.request.simulation.samples) / desk.request.simulation.rateHz, "s"))
                        .font(mono()).foregroundStyle(DeskColor.accent)
                }
            }
            DeskDivider()
            DeskSection("模拟输入", "waveform.path") {
                Picker("通道", selection: $desk.editChannel) {
                    ForEach(ScopeSettings.names, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.regular)
                HStack {
                    Circle().fill(DeskColor.trace(name)).frame(width: 7, height: 7)
                    Text(name).font(mono(12, .semibold)).foregroundStyle(DeskColor.trace(name))
                    Spacer()
                    Toggle("启用", isOn: enabled).toggleStyle(.switch)
                        .disabled(enabled.wrappedValue && desk.request.simulation.channels.count == 1)
                }
                if enabled.wrappedValue {
                    Picker("波形", selection: signal.shape) {
                        ForEach(ScopeSimulation.Shape.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    let shape = signal.wrappedValue.shape
                    if ![.noise, .dc].contains(shape) {
                        number(shape == .nrz ? "码率" : shape == .pwm ? "载波频率" : "频率",
                               signal.frequencyHz, shape == .nrz ? "bit/s" : "Hz")
                        if shape == .sweep {
                            number("终止频率", signal.endHz, "Hz")
                            number("扫频周期", signal.sweepS, "s")
                        }
                        number("初相位", signal.phaseDeg, "°")
                    }
                    if shape == .pulse { number("占空比", signal.duty, "0–1") }
                    if shape == .pwm {
                        number("中心占空比", signal.duty, "0–1")
                        DeskHint("占空比每 32 个载波周期按正弦变化。中心设为 0.5 可覆盖 20% 到 80%。")
                    }
                    if shape == .nrz {
                        DeskHint("127 位周期码型，带有限边沿时间、振铃和确定性抖动。建议每位采集至少 20 点。")
                    }
                    if shape == .audio {
                        DeskHint("在正弦基波上叠加 1% 的二次谐波与 0.5% 的三次谐波，理论 THD 约为 1.118%。")
                    }
                    if shape != .dc { number(shape == .audio ? "基波峰值" : "峰值", signal.amplitudeV, "V") }
                    number("偏置", signal.offsetV, "V")
                    number("噪声峰值", signal.noiseV, "V")
                }
                if let message = validation {
                    Text(message).font(.caption).foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
                } else { DeskHint("单次或运行时应用参数。模拟源不连接板卡。") }
                Button("恢复默认模拟信号") { desk.request.simulation = ScopeSimulation() }
                    .buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            }
        }
    }

    private var validation: String? {
        if let demo = desk.request.demoRadio {
            guard (1...Waveform.maxSamples).contains(desk.request.simulation.samples),
                  (0...100).contains(desk.request.radioNoise ?? demo.noise) else {
                return "每帧 1 至 200 万点，噪声峰值 0 至 100 V。"
            }
            return nil
        }
        do { try desk.request.simulation.validate(); return nil }
        catch { return error.localizedDescription }
    }

    private var speed: some View {
        Picker("刷新上限", selection: $desk.fps) {
            ForEach([1, 5, 10, 20], id: \.self) { Text("\($0) 帧/s").tag($0) }
        }
    }

    private var files: some View {
        DeskSection("文件回放", "doc") {
            Button { desk.choose() } label: { Label("打开波形…", systemImage: "folder") }
            if let file = desk.request.file {
                Text(file.lastPathComponent).font(mono(11)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                integer("段号", $desk.request.record)
                integer("段内起点", $desk.request.offset)
                integer("每页上限", $desk.request.limit)
                Toggle("优先读取原始码或字", isOn: $desk.request.raw)
                    .disabled(file.pathExtension.lowercased() == "scope")
                if desk.frame.canSplitLanes || desk.request.splitLanes {
                    lanes
                }
                speed
                Toggle("跟随同名文件的最新版本", isOn: $desk.request.followLatest)
                Button("读取指定页") { desk.acquire() }.controlSize(.regular)
                DeskHint(desk.request.followLatest
                         ? "请让采集程序原子替换同名文件。只更新指定页，更新快于刷新时可能跳过中间版本。"
                         : "段号从 1 开始，点号从 0 开始。回放从指定页开始，逐页读取到文件结束。")
            } else {
                DeskHint("支持 CSV、Binary16 或宿主波形 JSON、PXCAP、DMA RAW 和工作台快照。")
            }
        }
    }

    @ViewBuilder private var lanes: some View {
        Toggle("按步长 4 拆分 FIFO 或 DMA", isOn: $desk.request.splitLanes)
            .onChange(of: desk.request.splitLanes) { _ in desk.armed = false }
        if desk.request.splitLanes {
            DeskHint("L0–L3 只表示字序分组，不能对应到 BNC。文件起点和页长仍以字为单位，须为 4 的倍数。")
        }
    }

    private var recording: some View {
        DeskSection("连续录制", "record.circle") {
            integer("最大帧数", $desk.recordLimit, "帧")
            if desk.request.source == .simulation, desk.request.demoBus == nil, validation == nil, (1...10_000).contains(desk.recordLimit) {
                let simulation = desk.request.simulation
                let count = desk.request.demoRadio.map { $0.real ? 1 : 2 } ?? simulation.channels.count
                let bytes = simulation.samples * count * 8 * desk.recordLimit
                LabeledContent("样点占用", value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
            }
            Button("选择目录并录制…") { desk.record() }
                .disabled(desk.request.source == .file && desk.request.file == nil ||
                          desk.request.source == .simulation && validation != nil ||
                          !(1...10_000).contains(desk.recordLimit))
            if let folder = desk.recordingFolder {
                Text("已写入 \(desk.recorded) 帧").font(.caption)
                Text(folder.path).font(mono(10)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            DeskHint("每帧保存原始输入页为独立 .scope 快照。点击停止后保留已完成的文件。")
        }
    }

    private var device: some View {
        DeskSection("PXIe-5160 诊断", "cpu") {
            Picker("板卡", selection: $desk.request.card) {
                Text("A · 端口 2").tag("A")
                Text("B · 端口 3").tag("B")
            }.pickerStyle(.segmented).labelsHidden()
            Picker("缓存", selection: $desk.request.cache) {
                Text("正常 FIFO").tag(ScopeCacheKind.normal)
                Text("内部图样").tag(ScopeCacheKind.pattern)
                Text("DMA 波形").tag(ScopeCacheKind.dma)
            }
            if desk.request.cache != .dma {
                Toggle("保留 32 位原始字", isOn: $desk.request.raw)
            } else {
                Toggle("正常 ADC 保留 16 位原始字", isOn: $desk.request.raw)
                DeskHint("有正常 ADC 标记的报告可查看 10 位有符号码。内部图样始终显示原始字。")
            }
            lanes
            HStack {
                Button("查看缓存") { desk.acquire() }
                Button("检查双卡状态") { desk.scan() }
            }
            Toggle("启用只读缓存监看", isOn: $desk.request.monitorCache)
            if desk.request.monitorCache {
                DeskHint("点击监看后每 0.5 秒检查已有缓存，只显示变更。不会发起新的硬件采集。")
            }
            if let status = desk.hardware {
                if let card = status.card(desk.request.card) {
                    LabeledContent("PCI", value: card.bdf)
                    LabeledContent("注册表 ID", value: card.identity)
                    LabeledContent("内部图样", value: card.patternReported ? "已报告" : "未就绪")
                    LabeledContent("偏置响应", value: card.responseReported ? "已报告" : "未就绪")
                    LabeledContent("正常 FIFO", value: card.normalReported ? "第 \(card.sequence) / 64 帧" : "未就绪")
                    LabeledContent("DMA 波形缓存", value: card.dmaBytes.map { "\($0) 字节" } ?? "未就绪")
                    DeskHint("状态取自上次检查。读取时会重新核验缓存内容。")
                }
                ForEach(status.errors.indices, id: \.self) { i in
                    Text(status.errors[i]).foregroundStyle(DeskColor.amber)
                }
                if (try? status.target(desk.request.card)) != nil {
                    Button("单次采集 96 字…") { desk.confirmSingle = true }
                        .controlSize(.regular)
                    DeskHint("仅限断开所有输入的实验。需在本机逐次确认。")
                } else {
                    DeskHint("双卡对齐、图样、偏置、短记录或剩余帧数未满足面板采集条件。")
                }
            }
            DeskHint("使用已安装的 PXIeHost。缓存读取不会触发采集。原始字只对应点号，不代表已标定的 BNC 信号。")
        }
    }

    private var vertical: some View {
        let name = desk.primary
        let style = Binding(get: { desk.vertical[name] ?? DeskModel.Vertical() },
                            set: { desk.vertical[name] = $0 })
        return DeskSection("垂直显示 · " + name, "arrow.up.and.down") {
            HStack {
                Text("增益")
                Slider(value: style.gain, in: 0.25...8)
                Text(compact(style.wrappedValue.gain, digits: 3) + "×").font(mono(11)).frame(width: 50)
            }
            HStack {
                Text("位移")
                Slider(value: style.shift, in: -1...1)
                Button("复位") { desk.vertical[name] = nil }
            }
            DeskHint("仅影响所选通道的显示，不改变源数据和测量结果。")
        }
    }

    @ViewBuilder private var triggers: some View {
        Group {
            DeskSection("软件触发", "bolt") {
                Picker("来源", selection: $desk.triggerChannel) {
                    ForEach(desk.frame.channels, id: \.self) { Text($0).tag($0) }
                }
                Picker("方式", selection: $desk.trigger.mode) {
                    Text("上升沿").tag(TriggerSearch.Mode.rising)
                    Text("下降沿").tag(TriggerSearch.Mode.falling)
                    Text("正脉冲").tag(TriggerSearch.Mode.positivePulse)
                    Text("负脉冲").tag(TriggerSearch.Mode.negativePulse)
                }
                number("电平", $desk.trigger.level, desk.frame.unit)
                number("迟滞", $desk.trigger.hysteresis, desk.frame.unit)
                if let stats = desk.page.metrics[desk.triggerChannel], stats.minimum < stats.maximum {
                    HStack {
                        Slider(value: $desk.trigger.level, in: stats.minimum...stats.maximum)
                        Button("50%") { desk.trigger.level = stats.midLevel }
                    }
                }
                if desk.trigger.pulse {
                    integer("最短脉宽", $desk.trigger.minimumWidth)
                    integer("最长脉宽", $desk.trigger.maximumWidth)
                }
                integer("释抑点数", $desk.trigger.holdoff)
            }
            DeskDivider()
            DeskSection("截取记录", "scissors") {
                integer("长度", $desk.trigger.length)
                integer("预触发", $desk.trigger.pretrigger)
                integer("延迟", $desk.trigger.delay)
                Toggle("每帧自动搜索", isOn: $desk.armed)
                    .disabled(desk.capture.mode == .roll)
                HStack {
                    Button("搜索触发") { desk.plot = .time; desk.search() }.controlSize(.regular)
                    Button("完整波形") { desk.clearTrigger() }.disabled(desk.matches.isEmpty)
                }
                if let hit = desk.match {
                    Stepper("第 \(desk.matchIndex + 1) / \(desk.matches.count) 条",
                            value: Binding(get: { desk.matchIndex }, set: desk.show), in: 0...max(0, desk.matches.count - 1))
                    LabeledContent("事件点号", value: String(hit.index + desk.frame.first))
                    if let width = hit.width { LabeledContent("脉宽", value: desk.duration(width)) }
                    if desk.totalMatches > desk.matches.count { DeskHint("共 \(desk.totalMatches) 条，面板显示前 4096 条。") }
                }
                DeskHint("长度、宽度、释抑和延迟均以点为单位。在当前页搜索完整记录，触发相对时间从事件点起算。")
            }
        }.disabled(desk.locked)
        DeskDivider()
        DeskSection("双游标", "arrow.left.and.right") {
            Toggle("显示游标 A / B", isOn: Binding(get: { desk.cursors }, set: { _ in desk.toggleCursor() }))
            if desk.cursors {
                Stepper("A   " + desk.xValue(desk.a), value: $desk.a, in: ClosedRange(desk.recordRange))
                Stepper("B   " + desk.xValue(desk.b), value: $desk.b, in: ClosedRange(desk.recordRange))
                HStack {
                    Button("放大选区") { desk.zoomCursors() }
                    Button("重置游标") { desk.placeCursors() }
                }
            }
        }
    }

    @ViewBuilder private var sharing: some View {
        DeskSection("共享给 Agent", "point.3.connected.trianglepath.dotted") {
            Text(desk.shared ? "已有本地快照" : "尚未发布")
                .font(.headline).foregroundStyle(desk.shared ? DeskColor.accent : DeskColor.muted)
            LabeledContent("当前范围", value: desk.gate.rawValue + " · \(desk.gateRange.count) 点")
            if desk.page.math != nil { Toggle("仅发布数学通道", isOn: $desk.exportMath) }
            HStack {
                Button("发布当前范围") { desk.export(.snapshot, publish: true) }
                Button("撤回") { desk.revoke() }.disabled(!desk.shared)
            }.disabled(desk.locked).controlSize(.regular)
            Toggle("下次运行时共享最新显示帧", isOn: $desk.shareRun)
                .disabled(desk.locked || desk.request.source == .device)
            DeskHint("运行期间每 0.5 秒至多更新一次，结束时补发末帧并关闭共享。包含平均或滚动处理，不含数学通道和视窗裁剪。快照保留至撤回或替换。")
        }
        DeskDivider()
        DeskSection("MCP · stdio", "terminal") {
            DeskHint("把启动配置添加到客户端，再用 scope_open 打开最近发布的快照。无需开放网络端口。")
            Text("{\"source\":\"shared\"}").font(mono(11)).textSelection(.enabled)
                .foregroundStyle(DeskColor.accent)
            HStack {
                Button("复制 Codex TOML") { copyConfig(.codex) }
                Button("复制 JSON") { copyConfig(.json) }
            }
            DeskHint("配置只开启共享快照。移动应用后请重新复制。")
            DeskHint("分析就绪后，快照会附带当前视图的参数。Agent 可复用 scope_open 返回的 analysis 调用，再用 scope_samples 回查局部数据。服务不会触发实卡。")
        }
        DeskDivider()
        DeskSection("当前帧", "doc.text") {
            LabeledContent("格式", value: desk.frame.metadata.format)
            LabeledContent("来源", value: desk.frame.metadata.origin)
            LabeledContent("单位", value: desk.frame.unit)
            ForEach(desk.frame.metadata.details.keys.sorted(), id: \.self) { k in
                LabeledContent(k, value: desk.frame.metadata.details[k] ?? "").font(mono(10)).textSelection(.enabled)
            }
        }
    }

    private func copyConfig(_ format: DeskLaunchConfig) {
        do {
            guard let server = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("scopedesk-mcp"),
                  FileManager.default.isExecutableFile(atPath: server.path) else {
                throw ScopeError("未找到应用内的 scopedesk-mcp，请重新构建工作台")
            }
            let config = try format.text(server: server)
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(config, forType: .string) else { throw ScopeError("无法复制到剪贴板") }
            desk.status = format == .codex ? "已复制 Codex TOML 配置" : "已复制 MCP JSON 配置"
        } catch { desk.error = error.localizedDescription }
    }
}

func number(_ label: String, _ value: Binding<Double>, _ suffix: String) -> some View {
    HStack(spacing: 7) {
        Text(label)
        Spacer(minLength: 5)
        TextField(label, value: value, format: .number.grouping(.never).precision(.significantDigits(1...12)))
            .labelsHidden().multilineTextAlignment(.trailing).font(mono(12)).frame(width: 115)
        Text(suffix).font(mono(11)).foregroundStyle(DeskColor.muted).frame(width: 37, alignment: .leading)
    }
}

func integer(_ label: String, _ value: Binding<Int>, _ suffix: String = "点") -> some View {
    HStack(spacing: 7) {
        Text(label)
        Spacer(minLength: 5)
        TextField(label, value: value, format: .number.grouping(.never))
            .labelsHidden().multilineTextAlignment(.trailing).font(mono(12)).frame(width: 115)
        Text(suffix).font(.caption).foregroundStyle(DeskColor.muted).frame(width: 37, alignment: .leading)
            .opacity(label == "段号" ? 0 : 1)
    }
}
