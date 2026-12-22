import SwiftUI

struct ScopeInspector: View {
    @ObservedObject var model: ScopeModel
    @Binding var tab: Int

    var body: some View {
        VStack(spacing: 16) {
            Picker("面板", selection: $tab) {
                Text("输入").tag(0)
                Text("时基与触发").tag(1)
                Text("接口诊断").tag(2)
                #if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
                Text("采集").tag(3)
                #endif
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == 3 {
                        #if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
                        if let stop=model.depthStop {
                            HStack {
                                ProgressView().controlSize(.small)
                                Button(stop.requested ? "等待本段完成":"本段完成后停止") {model.stopDepth()}
                                    .disabled(stop.requested)
                            }
                            if let note=model.note { Text(note).font(.callout) }
                        }
                        DirectControls(model:model)
                        if model.depthStop==nil,let note=model.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                        #endif
                    } else if tab == 2 {
                        diagnostics
                    } else {
                        if tab == 0 { inputs } else { timing }
                        Divider()
                        preview
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 2)
            }
            if tab < 2 {
                HStack {
                    Button("载入设置…") { model.open(settingsFile: true) }
                    Spacer()
                    Button("保存设置…") { model.save(settingsFile: true) }
                }
            }
        }.padding(16)
    }

    private var inputs: some View {
        let name = ScopeSettings.names[model.selection]
        let input = Binding(get: { model.settings.channels[name] ?? Channel() },
                            set: { model.settings.channels[name] = $0 })
        let channel = input.wrappedValue
        let ranges = Channel.offsets[channel.impedanceOhm]?.keys.sorted() ?? []
        return Group {
            HStack {
                Text("模拟输入").font(.headline)
                Spacer()
                Text("10 bit").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Picker("通道", selection: $model.selection) {
                ForEach(ScopeSettings.names.indices, id: \.self) { index in
                    Text(ScopeSettings.names[index]).tag(index)
                }
            }.labelsHidden().pickerStyle(.segmented)
            HStack {
                Circle().fill(traceColor(name)).frame(width: 8)
                if let port = model.chassis?.channelPorts[name] {
                    Text("端口 \(port)   /   CH \(model.selection % 2)").monospacedDigit()
                } else {
                    Text(name + "  ·  端口未确认")
                }
                Spacer()
                Toggle("启用", isOn: input.enabled).toggleStyle(.switch).controlSize(.small)
            }
            Group {
                Picker("输入阻抗", selection: Binding(get: { channel.impedanceOhm }, set: { newValue in
                    var next = input.wrappedValue
                    next.impedanceOhm = newValue
                    if Channel.offsets[newValue]?[next.rangeVpp] == nil { next.rangeVpp = 5 }
                    input.wrappedValue = next
                })) {
                    Text("1 MΩ").tag(1_000_000)
                    Text("50 Ω").tag(50)
                }.pickerStyle(.segmented)
                Picker("输入耦合", selection: input.coupling) {
                    ForEach(Coupling.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                Picker("满量程", selection: input.rangeVpp) {
                    ForEach(ranges, id: \.self) { v in Text(metric(v, "Vpp")).tag(v) }
                }
                LabeledContent("垂直偏置 (V)") { number(input.offsetV) }
                Picker("带宽限制", selection: input.bandwidthMHz) {
                    Text("全带宽").tag(0)
                    Text("20 MHz").tag(20)
                    Text("175 MHz").tag(175)
                }
                if let limit = Channel.offsets[channel.impedanceOhm]?[channel.rangeVpp] {
                    if let preview = try? FrontEndPlan.Preset(channel, name: name) {
                        LabeledContent("5160 预检", value: "量程 \(preview.rangeID)  ·  带宽 \(preview.bandwidthID)  ·  \(channel.coupling.rawValue)")
                            .font(.callout).monospacedDigit()
                    }
                    Text("偏置上限 ±" + metric(limit, "V") + "。这些设置仅用于预检，未下发至板卡。")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var timing: some View {
        Group {
            Text("采集模式").font(.headline)
            Picker("采集模式", selection: Binding(get: { model.settings.mode }, set: model.selectMode)) {
                Text("有限记录").tag(AcquisitionMode.finite)
                Text("连续流式").tag(AcquisitionMode.continuous)
            }.pickerStyle(.segmented).labelsHidden()
            LabeledContent("最低采样率 (S/s)") { number($model.settings.minimumRateHz) }
            if model.settings.mode == .finite {
                Button("设为全速 2.5 GS/s") { model.settings.minimumRateHz = 2_500_000_000 }
                LabeledContent("每段点数") { integer($model.settings.samples) }
                LabeledContent("每段预触发") { integer($model.settings.pretrigger) }
                LabeledContent("触发段数") { integer($model.settings.records) }
                Text("每段独立触发，先存入板载内存，完成后分块 DMA 回传。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                triggerControls
            } else {
                LabeledContent("每块点数") { integer($model.settings.samples) }
                LabeledContent("每卡缓冲块数") { integer($model.settings.stream.ringDepth) }
                LabeledContent("总预算 (B/s)") { integer($model.settings.stream.sharedBudgetBytesPerSecond) }
                Text("一次启动，板上降采样后连续回传。预算含全部通道，保留 20% 余量，溢出即停。文件分块保留原始时间轴。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var triggerControls: some View {
        let trigger = $model.settings.trigger
        let mode = trigger.wrappedValue.mode
        let analog = mode == .edge || mode == .hysteresis
        return Group {
            Text("参考触发").font(.headline)
            Picker("方式", selection: Binding(get: { mode }, set: { newValue in
                var next = trigger.wrappedValue
                next.mode = newValue
                next.hysteresisV = newValue == .hysteresis ? 0.05 : 0
                if newValue == .digital {
                    next.source = String(model.settings.enabled.first?.prefix(1) ?? "A") + ".PFI0"
                } else if Trigger.digital.contains(next.source) {
                    next.source = model.settings.enabled.first ?? "A0"
                }
                trigger.wrappedValue = next
            })) {
                Text("立即").tag(TriggerMode.immediate)
                Text("边沿").tag(TriggerMode.edge)
                Text("迟滞").tag(TriggerMode.hysteresis)
                Text("数字").tag(TriggerMode.digital)
                Text("软件").tag(TriggerMode.software)
            }
            if analog || mode == .digital {
                Picker("来源", selection: trigger.source) {
                    ForEach(analog ? ScopeSettings.names + Trigger.external : Trigger.digital, id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Picker("方向", selection: trigger.slope) {
                    Text("上升").tag(Slope.rising)
                    Text("下降").tag(Slope.falling)
                }.pickerStyle(.segmented)
            }
            if analog {
                if Trigger.external.contains(model.settings.trigger.source) {
                    Picker("TRIG 阻抗", selection: trigger.externalImpedanceOhm) {
                        Text("1 MΩ").tag(1_000_000)
                        Text("50 Ω").tag(50)
                    }
                    Picker("TRIG 耦合", selection: trigger.externalCoupling) {
                        ForEach(Coupling.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                }
                LabeledContent("触发电平 (V)") { number(trigger.levelV) }
                if mode == .hysteresis {
                    LabeledContent("迟滞电压 (V)") { number(trigger.hysteresisV) }
                }
            }
            LabeledContent("释抑时间 (s)") { number(trigger.holdoffS) }
            LabeledContent("触发延迟 (s)") { number(trigger.delayS) }
            Text("文件回放只使用记录和模拟通道触发设置。采样率由文件决定。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var preview: some View {
        let result = Result { try model.settings.plan() }
        switch result {
        case .success(let plan):
            Text("采集预检").font(.headline)
            LabeledContent("候选采样率", value: metric(plan.candidateRateHz, "S/s"))
            if let stream = plan.streaming {
                LabeledContent("降采样", value: "1.25 GS/s ÷ \(plan.decimationFrom1250MHz ?? 1)")
                LabeledContent("通道净数据率", value: metric(plan.dma.aggregateSourceBytesPerSecond, "B/s"))
                LabeledContent("板卡原始数据率", value: metric(stream.rawBytesPerSecond, "B/s"))
                if !stream.rawRateFits { Text("原始传输超过带宽预算，请降低采样率").foregroundStyle(.orange) }
                if !stream.rawRingFits { Text("原始缓冲超过 256 MiB").foregroundStyle(.orange) }
                LabeledContent("预算内最高档", value: metric(stream.maxRateWithBudgetHz, "S/s"))
                LabeledContent("每块时长", value: metric(stream.blockDurationS, "s"))
                LabeledContent("原始缓冲", value: ByteCountFormatter.string(fromByteCount: Int64(stream.rawRingBytes), countStyle: .memory))
                LabeledContent("可缓冲时间", value: metric(stream.bufferTimeS, "s"))
                Text("带宽使用规划值，尚未实测持续吞吐。").foregroundStyle(.secondary).font(.callout)
            } else {
                LabeledContent("每段时长", value: metric(plan.recordDurationS, "s"))
                LabeledContent("每段传输块数", value: String(plan.dma.chunksPerRecord ?? 0))
                LabeledContent("合计回传量", value: ByteCountFormatter.string(fromByteCount: Int64(plan.payloadBytes), countStyle: .memory))
            }
            ForEach(["A", "B"], id: \.self) { name in
                if let bytes = plan.onboardBytesByCard[name] {
                    LabeledContent("板卡 " + name + (plan.streaming == nil ? " 所需" : " 单块预算"), value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory))
                }
            }
            if plan.requiresBoardSync {
                let sync = plan.synchronization
                LabeledContent("共用参考", value: sync.referenceClock)
                LabeledContent("武装顺序", value: sync.armOrder.joined(separator: " → "))
                LabeledContent(sync.drivesTriggerLine ? "候选触发线" : "触发输入", value: sync.proposedTriggerLine ?? "—")
            }
            Text(plan.requiresBoardSync ? "已实测两段有限 DMA，双卡同步待验证。" : "已实测两段有限 DMA，当前配置为预检。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let chassis = model.chassis {
                let budgets = Preflight(chassis, plan).boards
                ForEach(["A", "B"], id: \.self) { name in
                    if let board = budgets[name] {
                        if let capacity = board.declaredOnboardBytes {
                            LabeledContent(name + " 声明容量", value: "\(capacity / 1_048_576) MiB")
                            if board.withinDeclaredCapacity == false {
                                Text("所需记录空间超过板卡容量").foregroundStyle(.orange)
                            }
                        } else {
                            Text(name + " 板载容量待确认").foregroundStyle(.secondary)
                        }
                        if board.adcClockFlag == true {
                            Label(name + " 采样时钟待初始化", systemImage: "clock.badge.exclamationmark")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        LabeledContent(name + (plan.streaming == nil ? " 采样数据率" : " 连续数据率"), value: metric(board.continuousBytesPerSecond, "B/s"))
                        if plan.streaming != nil && board.continuousAtOrAboveEndpointLimit {
                            Label("达到或超过单卡 PCIe 理论上限 " +
                                  metric(board.endpointLimitBytesPerSecond, "B/s"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var diagnostics: some View {
        if let error = model.scanError { Text(error).foregroundStyle(.orange) }
        if let chassis = model.chassis {
            HStack {
                Text("雷雳直连").font(.headline)
                Spacer()
                Button("保存报告…") { model.saveStatus() }
                Button("刷新") { model.scan() }
            }
            ForEach(chassis.errors, id: \.self) { error in
                Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let controller = chassis.controllers.first {
                LabeledContent("PXIe-8379", value: controller.bdf)
            }
            ForEach(chassis.cards.indices, id: \.self) { i in
                let card = chassis.cards[i]
                let name = i == 0 ? "A" : "B"
                Divider()
                HStack {
                    Text(chassis.errors.isEmpty ? name + "  /  PXIe-5160" : "PXIe-5160").bold()
                    Spacer()
                    Text(card.diagnostic == nil ? "探测通过" : card.probeOK ? "仅 PCI 绑定" : "请检查")
                        .foregroundStyle(card.diagnostic == nil ? .green : .orange)
                }
                LabeledContent("交换端口   /   PCI", value: "\(card.port.map(String.init) ?? "—")   /   \(card.bdf)")
                LabeledContent("链路   /   BAR0", value: "Gen\(card.generation) ×\(card.lanes)   /   \(card.barBytes / 1024) KiB")
                if let version = card.probe["ProbeVersion"] {
                    LabeledContent("探测协议", value: "v\(version)")
                }
                if card.chipOK, let signature = card.probe["ChipSignature"] {
                    LabeledContent("CHInCh", value: String(format: "0x%08X", signature))
                }
                if let reason = card.diagnostic {
                    Text(reason).foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let detail = Transport(card) {
                    LabeledContent("DMA 能力", value: "\(detail.addressBits) bit   /   \(detail.dmaChannels) 通道")
                    LabeledContent("链表块上限", value: "\(detail.maxLinkBytes) B")
                    LabeledContent("PCIe 负载   /   读请求", value: "\(detail.configuredPayloadBytes)   /   \(detail.configuredReadRequestBytes) B")
                }
                LabeledContent("FPGA", value: card.fpgaDescription)
                if let code = card.probe["FPGAProbe"], (1...4).contains(code),
                   let value = card.probe["ConfigStatus"] {
                    LabeledContent("配置状态", value: String(format: "0x%08X", value))
                }
                if let state = chassis.fpgaByCard[name] {
                    if let current = state.currentFWVersion, let oldest = state.oldestCompatibleFWVersion {
                        LabeledContent("本次传输", value: "Ohio 通过 · PCI 已恢复")
                        LabeledContent("固件版本   /   最旧兼容", value: "\(current)   /   \(oldest)")
                    } else if let failure = card.probe["TopazFailure"] {
                        Text("配置报告未通过校验，错误码 \(failure)").foregroundStyle(.orange)
                    }
                    if state.rechecks > 0 {
                        LabeledContent("配置后复核", value: "\(state.rechecks) 次")
                    }
                    if state.verifiedAtLoad && !state.lastSignatureOK {
                        Text("最近一次检查未能确认 FPGA 状态。").foregroundStyle(.orange).font(.callout)
                    }
                }
                if let info = chassis.inventoryByCard[name] {
                    LabeledContent("能力表", value: String(format: "%d B   /   CRC %04X", info.bytesRead, info.crc16))
                    LabeledContent("硬件版本   /   最旧兼容", value: "\(info.hardwareVersion)   /   \(info.oldestCompatibleHWVersion)")
                    LabeledContent("板载存储", value: "\(info.bankMiB[0]) + \(info.bankMiB[1]) MiB")
                    if let boot = chassis.startupByCard[name] {
                        LabeledContent("存储控制器", value: "双就绪位通过")
                        LabeledContent("ADC 状态", value: String(format: "0x%08X", boot.adcStatus))
                        LabeledContent("参考源", value: boot.referenceSource ?? "板载 10 MHz")
                            .help("此处只表示参考源选择。两卡是否共用触发和校准时差需单独验证。")
                        LabeledContent("PLL 状态", value: String(format: "0x%08X", boot.pllStatus))
                        if let id = boot.adcIdentifier, let n = boot.cycles {
                            LabeledContent("ADC 标识", value: String(format: "0x%04X", id))
                            Label("内部对齐通过 · \(n) 周期", systemImage: "checkmark.circle")
                                .font(.callout).foregroundStyle(.green)
                        } else {
                            Text("ADC 待对齐").font(.callout).foregroundStyle(.orange)
                        }
                    } else if card.probe["StartStage"] != nil {
                        let part = card.probe["AlignStage"] != nil ? "Align" : "Start"
                        let failure = card.probe[part + "Failure", default: -1]
                        Text("启动或对齐未通过 · \(part) \(failure)").foregroundStyle(.orange)
                    } else if info.adcClockFlag {
                        LabeledContent("初始化前 ADC", value: String(format: "0x%08X", info.adcStatus))
                        Label("采样时钟待初始化", systemImage: "clock.badge.exclamationmark")
                            .foregroundStyle(.orange).font(.callout)
                    }
                    #if PXIE_FIFO
                    if card.probe["PatternFailure"] != nil {
                        CachedFifoControl(model: model, name: name, card: card)
                            .id(card.registryID)
                    }
                    #endif
                    Text("容量来自板卡能力表，尚未进行存储读写测试。")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if card.probe["SurveyFailure"] != nil {
                    Text("能力表或状态校验未通过，已忽略相关字段。").foregroundStyle(.orange).font(.callout)
                }
            }
            Divider()
            Button("校验本地 FPGA 映像…") { model.checkFirmware() }
            if let firmware = model.firmware {
                Text("\(firmware.mainFPGAPath) 校验通过，\(firmware.payloadBytes) 字节负载。仅检查文件，未写入设备。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("刷新只查看驱动已发布的状态。采集必须手动启动。")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !chassis.probeOK && chassis.errors.isEmpty {
                Button("请求启用驱动扩展") { model.activate() }.disabled(!model.readyForRequest || model.busy)
            }
            if let note = model.note { Text(note).font(.callout).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func number(_ value: Binding<Double>) -> some View {
        TextField("", value: value, format: .number.grouping(.never).precision(.fractionLength(0...12)))
            .multilineTextAlignment(.trailing).frame(width: 130)
    }

    private func integer(_ value: Binding<Int>) -> some View {
        TextField("", value: value, format: .number.grouping(.never))
            .multilineTextAlignment(.trailing).frame(width: 130)
    }
}

#if PXIE_FIFO
private struct CachedFifoControl: View {
    @ObservedObject var model: ScopeModel
    let name: String
    let card: Endpoint
    @State private var snapshot: FifoSnapshot?
    @State private var confirm = false
    @State private var reading = false

    private var available: Bool {
        guard let client = TopazClient(rawValue: name), let chassis = model.chassis,
              !reading, !model.busy else { return false }
        return client.canCapture(chassis, fromPanel: true)
    }

    private func read(_ normal: Bool, single: Bool = false) {
        guard !reading, !single || available else { return }
        reading = true
        defer {
            reading = false
            if single { model.scan() }
        }
        do {
            guard let client = TopazClient(rawValue: name) else { throw ScopeError("未知卡") }
            let next = single ? try client.single(TopazClient.id(card)) : try client.cached(normal: normal)
            guard next.registryID == TopazClient.id(card), next.codes.count == 96, next.verified else {
                throw ScopeError("没有通过验证的完整记录，驱动状态 \(next.error ?? "unknown")")
            }
            snapshot = next
        } catch {
            model.message = error.localizedDescription
        }
    }

    var body: some View {
        let matched = card.probe["PatternMatched"] == 1
        let normal = card.probe["PreviewReady"] == 1
        let n = card.probe["PreviewSequence", default: 0]
        VStack(alignment: .leading, spacing: 7) {
            Label(matched ? "内部图样通过 · 96 字" : "内部图样未通过",
                  systemImage: matched ? "waveform" : "exclamationmark.triangle")
                .foregroundStyle(matched ? Color.green : Color.orange)
            if let failure = card.probe["PreviewFailure"], !normal {
                Text(failure == 10 ? "无触发沿，已停止" : "短记录故障 \(failure)，已停止")
                    .foregroundStyle(.orange)
            } else {
                LabeledContent("正常模式", value: n == 0 ? "未验证" : "第 \(n) / \(PXIeFifoLimit) 帧")
            }
            HStack {
                Button("查看测试图样") { read(false) }.disabled(!matched)
                Button("查看原始记录") { read(true) }.disabled(!normal)
            }
            HStack {
                Button("单次采集…") { confirm = true }
                    .buttonStyle(.borderedProminent).disabled(!available)
                Text(n >= PXIeFifoLimit ? "已到帧数上限" : "96 字 · 输入保持断开")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .alert("采集 \(name) 卡的下一帧？", isPresented: $confirm) {
            Button("取消", role: .cancel) {}
            Button("已断开，采集一次") { read(true, single: true) }
        } message: {
            Text("请确认两卡的 BNC、探头、外部时钟与触发线均已断开。将武装一次 FIFO，必要时发送完成脉冲，并替换该卡上次的正常模式缓存。")
        }
        .sheet(item: $snapshot) { frame in RawFifoView(frame: frame) }
    }
}

extension FifoSnapshot: Identifiable {
    var id: String { "\(registryID)-\(source)-\(sequence)" }
}

private struct RawFifoView: View {
    let frame: FifoSnapshot
    @State private var position = 0
    @State private var lane = -1
    @State private var fit = false
    @State private var saveError: String?
    @Environment(\.dismiss) private var dismiss

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "5160-\(frame.card)-\(frame.source)-\(frame.sequence).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try frame.csv().write(to: url, options: .atomic) }
        catch { saveError = error.localizedDescription }
    }

    var body: some View {
        let title = frame.source == "normal" ? "正常模式 · 第 \(frame.sequence) 帧" : "ADC 内部测试图样"
        let tint: Color = frame.card == "A" ? .cyan : .green
        let indices = frame.indices(lane: lane)
        let selected = min(position, indices.count - 1)
        let rawIndex = indices[selected]
        let codes = indices.map { frame.codes[$0] }
        let lo = codes.min() ?? 0, hi = codes.max() ?? 1023
        let pad = max(2, (hi - lo) / 12)
        let bottom = fit ? max(0, lo - pad) : 0, top = fit ? min(1023, hi + pad) : 1023
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("\(frame.card) 卡 · \(title)").font(.title2.bold())
                Spacer()
                Button("导出全部 CSV…", action: save)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack {
                Text("96 字缓存   /   10 位码值   /   \(frame.completionPulse ? "已发送完成脉冲" : "未发送完成脉冲")")
                Spacer()
                Text("读出耗时 \(frame.elapsedUS) µs").monospacedDigit()
            }.font(.callout).foregroundStyle(.secondary)
            HStack {
                Picker("读出顺序", selection: $lane) {
                    Text("全部").tag(-1)
                    ForEach(0..<4, id: \.self) { index in Text("支路 \(index)").tag(index) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 408)
                .onChange(of: lane) { _ in position = 0 }
                Spacer()
                Toggle("纵轴自适应", isOn: $fit).toggleStyle(.switch).controlSize(.small)
            }
            HStack(spacing: 8) {
                VStack(alignment: .trailing) {
                    Text("\(top)")
                    Spacer()
                    Text("\(bottom)")
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 36)
                FifoPlot(codes: codes, tint: tint, bottom: bottom, top: top, position: $position)
            }.frame(height: 268)
            HStack(spacing: 18) {
                Text("FIFO [\(rawIndex)]")
                Text("码值 \(frame.codes[rawIndex])")
                Text(String(format: "原始字 0x%08X", frame.rawWords[rawIndex]))
                Spacer()
                Text("范围 \(lo)…\(hi)   Δ \(hi-lo)")
            }.font(.system(.body, design: .monospaced))
            HStack {
                Text("拖动光标逐字查看。每条支路取每隔 4 字的 24 点，BNC 映射、时间与电压未标定。")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Stepper("光标", value: $position, in: 0...indices.count-1).labelsHidden()
            }
            if let saveError { Text(saveError).foregroundStyle(.orange) }
        }.padding(24).frame(width: 784)
    }
}

private struct FifoPlot: View {
    let codes: [Int]
    let tint: Color
    let bottom: Int
    let top: Int
    @Binding var position: Int

    var body: some View {
        let last = codes.count - 1
        let selected = min(position, last)
        GeometryReader { g in
            Canvas { context, size in
                let dx = (size.width - 16) / CGFloat(last), dy = (size.height - 16) / CGFloat(top - bottom)
                var grid = Path()
                for i in 0...8 {
                    let x = 8 + CGFloat(i) * (size.width - 16) / 8
                    let y = 8 + CGFloat(i) * (size.height - 16) / 8
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(0.17)), lineWidth: 0.6)
                var trace = Path()
                for (i, code) in codes.enumerated() {
                    let p = CGPoint(x: 8 + CGFloat(i) * dx, y: size.height - 8 - CGFloat(code - bottom) * dy)
                    if i == 0 { trace.move(to: p) } else { trace.addLine(to: p) }
                    let radius: CGFloat = i == selected ? 4.5 : 1.8
                    let dot = CGRect(x: p.x - radius, y: p.y - radius, width: 2*radius, height: 2*radius)
                    context.fill(Path(ellipseIn: dot), with: .color(i == selected ? .white : tint))
                }
                context.stroke(trace, with: .color(tint.opacity(0.8)), lineWidth: 1.2)
                let x = 8 + CGFloat(selected) * dx
                var cursor = Path()
                cursor.move(to: CGPoint(x: x, y: 0))
                cursor.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(cursor, with: .color(.white.opacity(0.8)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
            }
            .background(Color(red: 0.04, green: 0.07, blue: 0.10))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged {
                let fraction = ($0.location.x - 8) / max(g.size.width - 16, 1)
                position = min(last, max(0, Int((fraction * CGFloat(last)).rounded())))
            })
        }
    }
}
#endif

#if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
private struct DirectControls: View {
    @ObservedObject var model: ScopeModel
    @State private var mode = AcquisitionMode.finite
    @State private var pass = FinitePass.first
    @State private var didSelect = false
    @State private var shared = false
    // Zero selects the fixed, non-recording preview. One second is also
    // available as a distinct ÷500 file-writing profile.
    @State private var seconds=0
    private var recording:Bool {mode == .continuous && seconds>0}
    private var ring:RingRequest? {
        guard recording,let chassis=model.chassis else {return nil}
        let next=RingReport.canStart(chassis.cards.map(\.probe),card:"A") ? "A":"B"
        return try? RingRequest.selected(chassis,card:next,seconds:seconds)
    }
    private var useShared:Bool { mode == .finite && shared }
    private var selectedPass:FinitePass { mode == .finite && !shared ? pass : .first }
    private func request(_ cached:Bool) -> DirectRequest? {
        guard !recording,let chassis=model.chassis else { return nil }
        return try? DirectRequest.selected(chassis,mode:mode,pass:selectedPass,cached:cached,shared:useShared)
    }

    private func selectExisting() {
        guard !didSelect, let cards=model.chassis?.cards, cards.count==2 else { return }
        if let limit=cards.first?.probe["RingLimit"] {
            mode = .continuous
            seconds=RingReport.duration(limit:limit,divider:cards.first?.probe["StreamDivisor"] ?? 0) ?? 4
        } else if cards.allSatisfy({ StreamBlocks.published($0.probe) }) { mode = .continuous }
        else if cards.allSatisfy({ $0.probe["CrossSecondWaveReady"]==1 }) { shared=true }
        else if cards.allSatisfy({ $0.probe["AgainSecondWaveReady"]==1 }) { pass = .second }
        didSelect=true
    }

    var body: some View {
        let extended=ring
        let depth=useShared ? model.chassis.flatMap {try? DepthRequest.selected($0)}:nil
        let saved=request(true)
        let start=request(false)
        let cold=model.chassis.flatMap { try? NativePrepare.selected($0) }
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Label("双卡 DMA",systemImage:"waveform").font(.headline)
                Spacer()
                Text(saved != nil ? "缓存就绪" : start != nil || extended != nil ? "可采集" : cold != nil ? "等待准备" : "未就绪")
                    .foregroundStyle(saved != nil || start != nil || extended != nil ? Color.green : Color.secondary)
            }
            Picker("实卡模式",selection:$mode) {
                Text("有限记录").tag(AcquisitionMode.finite)
                Text("降采样连续流").tag(AcquisitionMode.continuous)
            }.pickerStyle(.segmented).labelsHidden()
            if mode == .finite {
                Picker("触发",selection:$shared) {
                    Text("全速独立").tag(false)
                    Text("全速共用").tag(true)
                }.pickerStyle(.segmented)
                if shared {
                    Text("A 经 PXI_Trig0 触发两卡，未分频。每卡一次武装，完成两段后分别回传参考点附近的 2048 组。")
                } else {
                    Picker("轮次",selection:$pass) {
                        Text("第一轮").tag(FinitePass.first)
                        Text("第二轮").tag(FinitePass.second)
                    }.pickerStyle(.segmented)
                    Text("每卡 2 段 × 2048 组，未分频，完成后 DMA 回传。按 A1、A2、B1、B2 查看。")
                }
            } else {
                Picker("录制档位",selection:$seconds) {
                    Text("约 1 秒 · ÷1250 · 短缓存").tag(0)
                    ForEach(RingReport.durations,id:\.self) { n in
                        Text("\(n) 秒 · ÷\(String(RingReport.divider(n)))").tag(n)
                    }
                }.pickerStyle(.menu)
                if recording {
                    let size=(RingReport.limit(seconds)*(RingWriter.frameBytes+16)+16384+999999)/1000000
                    let period=RingReport.periodNS(seconds)
                    Text("标称每组 \(period) ns，时基待核实。每卡约 \(size) MB，按窗写盘，可提前停止。")
                    if RingReport.wraps(seconds) {
                        Text("跨界录制仅限一轮，先 A 后 B，两卡时长须相同。提前停止时会先完成已开始的跨界校验。")
                    } else {
                        Text("每轮先 A 后 B，分别启动。最多 16 轮。")
                    }
                } else {
                    Text("每卡一次武装，板上分频 1250。实时预览并读出 264 窗，合并后约 1.01 秒。采集后本次绑定只可读取缓存。")
                }
            }
            Text(useShared ? "同一背板 10 MHz 参考，采样相位尚未标定。共用触发后保存四段长记录，才可切换到连续写盘。" : "固定配置，按 A、B 先后采集。共用 10 MHz 参考，触发独立。输入与时基页的预检设置不会写入板卡。")
                .font(.callout).foregroundStyle(.secondary)
            if let cold {
                Text("仅限信号、探头、触发和时钟线均已断开。将配置两卡的易失性 FPGA、切换内部输入路径并短时启用总线主控。")
                    .font(.callout).foregroundStyle(.orange)
                Button { model.prepare(cold) } label: {
                    Label("断线状态下准备双卡",systemImage:"power")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            } else if let extended {
                if extended.finiteSource != 0 && extended.round==1 {
                    Text("\(extended.priorDescription)。录制将复用本卡板载内存，已保存的文件保留。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("仅限两卡所有外部线缆断开。采集期间短时启用 PCI 总线主控，结束后自动校验。")
                    .font(.callout).foregroundStyle(.orange)
                Button {model.capture(extended)} label: {
                    Label("第 \(extended.round) 轮 · 录制 \(extended.role.name) 卡 · 约 \(seconds) 秒",systemImage:"record.circle")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            } else if recording {
                Text("请检查准备状态、上轮文件和轮次上限。可打开 .pxstream 文件回放。")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let saved {
                Button { model.capture(saved) } label: {
                    Label("保存缓存并回放",systemImage:"tray.and.arrow.down")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
                Text("只读缓存，新建本地目录并验证原始码。").font(.caption).foregroundStyle(.secondary)
            } else if let start {
                Text("仅限两卡外部线缆均已断开。启动会临时启用 PCI 总线主控，占用本轮采集。")
                    .font(.callout).foregroundStyle(.orange)
                Button { model.capture(start) } label: {
                    Label("断线状态下采集一次",systemImage:"record.circle")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            } else {
                Text(useShared ? "共用触发需要一次全新的双卡准备。已使用的绑定只可读取完整缓存。" : mode == .finite && selectedPass == .second ?
                    "需先完成两卡第一轮的四段回传。" : "需要两卡完成准备。有限记录可采两轮，随后可切换到一次连续流。")
                    .foregroundStyle(.secondary).font(.caption)
            }
            if let depth {
                Divider()
                Text("保持外部线缆断开。分批回传板上已完成的数据，每段约 21.1 MB。将临时启用主控，不会再次触发。")
                    .font(.callout).foregroundStyle(.orange)
                if depth.label != "B2" {
                    Button {model.capture(depth,all:true)} label: {
                        Label("从 \(depth.label) 读到 B2",systemImage:"square.and.arrow.down.on.square")
                            .frame(maxWidth:.infinity)
                    }
                    .help("按 A1、A2、B1、B2 的顺序逐段核对和保存，可在段间停止")
                }
                Button {model.capture(depth)} label: {
                    Label("读取 \(depth.label) 长记录 · 2639936 组",systemImage:"arrow.down.doc")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            }
            if let folder=model.lastPreparation {
                Button("在访达中显示准备报告") { NSWorkspace.shared.open(folder) }.buttonStyle(.link)
            }
            if let folder=model.lastCaptureFolder {
                Button("在访达中显示数据") { NSWorkspace.shared.open(folder) }.buttonStyle(.link)
            }
        }.disabled(model.busy || !model.readyForRequest)
         .onAppear { selectExisting() }
         .onChange(of:model.chassis) { _ in selectExisting() }
    }
}
#endif
