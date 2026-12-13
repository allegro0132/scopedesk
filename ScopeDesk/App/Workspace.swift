import SwiftUI

struct DeskWorkspace: View {
    @ObservedObject var desk: DeskModel

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            DeskDivider()
            HStack(spacing: 0) {
                VStack(spacing: 12) {
                    HStack(spacing: 10) {
                        sourceInfo
                        Spacer(minLength: 8)
                        if desk.pcmBus != nil, desk.frame.channels.contains(desk.primary) {
                            wordMenu
                        }
                        if desk.hasDDC { inputMenu }
                        historyMenu
                    }.frame(height: 25)
                    VStack(spacing: 0) {
                        channelBar
                        DeskDivider()
                        switch desk.plot {
                        case .time: TimePlot(desk: desk)
                        case .logic: LogicPlot(desk: desk)
                        default: AnalysisPlot(desk: desk)
                        }
                    }
                    .background(DeskColor.well)
                    .clipShape(RoundedRectangle(cornerRadius: 9))
                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
                    if desk.plot == .logic { LogicEvents(desk: desk) }
                    else if desk.plot == .audio { AudioTable(desk: desk) }
                    else if desk.plot.radio { RadioTable(desk: desk) }
                    else if desk.plot.signal { SignalReadouts(desk: desk) }
                    else if desk.plot.meter { MeterTable(desk: desk) }
                    else { MeasurementsTable(desk: desk) }
                }.padding(.horizontal, 17).padding(.vertical, 14)
                DeskDivider(vertical: true)
                DeskInspector(desk: desk).frame(width: 322).background(DeskColor.panel)
            }
            DeskDivider()
            footer
        }
        .foregroundStyle(DeskColor.ink).background(DeskColor.background)
        .tint(DeskColor.accent)
        .frame(minWidth: 1130, minHeight: 735)
        .preferredColorScheme(.dark)
        .task(id: desk.key) { await desk.refreshForView() }
        .onChange(of: desk.running) { running in
            if !running, desk.current == nil { Task { await desk.refreshAnalysis() } }
        }
        .onOpenURL { url in if url.isFileURL { desk.open(url) } }
        .onDisappear { desk.stop() }
        .alert("ScopeDesk", isPresented: Binding(get: { desk.error != nil }, set: { if !$0 { desk.error = nil } })) {
            Button("好") { desk.error = nil }
        } message: { Text(desk.error ?? "") }
        .alert("采集 \(desk.request.card) 卡下一帧？", isPresented: $desk.confirmSingle) {
            Button("取消", role: .cancel) {}
            Button("已断开，采集一次") { desk.scan(single: true) }
        } message: {
            Text("请确认两卡的 BNC、探头、外部时钟和触发线均已断开。宿主将武装一次 FIFO，必要时发送完成脉冲，并替换目标卡的正常记录缓存。")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 14) {
            PulseMark().frame(width: 32, height: 24)
            Text("ScopeDesk").font(.system(size: 19, weight: .semibold))
            Text("PXIe-5160").font(mono(11)).foregroundStyle(DeskColor.muted)
            Spacer()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 3) { plotChoices() }.fixedSize()
                HStack(spacing: 3) { plotChoices() }.labelStyle(.titleOnly).fixedSize()
                HStack(spacing: 2) { plotChoices(inset: 6) }.labelStyle(.titleOnly).fixedSize()
                HStack(spacing: 1) { plotChoices(inset: 4) }.labelStyle(.titleOnly).fixedSize()
                Menu {
                    plotChoices()
                } label: {
                    Label(desk.plot.label, systemImage: desk.plot.icon)
                }.fixedSize()
            }
            .padding(3).background(DeskColor.background, in: RoundedRectangle(cornerRadius: 8))
            Spacer()
            Button { desk.choose() } label: { Label("打开", systemImage: "folder") }
                .buttonStyle(.plain).keyboardShortcut("o").disabled(desk.locked)
            Menu {
                Button("导出测量区 CSV…") { desk.export(.csv) }.keyboardShortcut("e")
                if desk.frame.unit == "FS", !desk.exportMath, desk.frame.intervalS != nil {
                    Button("导出测量区 WAV…") { desk.export(.wav) }
                }
                if desk.frame.peakWidth != nil {
                    Button("导出主通道峰值 CSV…") { desk.export(.peaks) }
                }
                if desk.match != nil && desk.frame.intervalS != nil {
                    Button("导出触发相对时间 CSV…") { desk.export(.relativeCSV) }
                }
                Button("另存测量区快照…") { desk.export(.snapshot) }
                if desk.plot.radio, desk.usesQuadrature, desk.radioPair, !desk.exportMath, desk.frame.intervalS != nil {
                    Button("导出原始 I/Q · SigMF 文件对…") { desk.export(.sigmf) }
                }
                if desk.page.math != nil {
                    Divider()
                    Toggle("波形仅导出数学通道", isOn: $desk.exportMath)
                }
                Divider()
                Button("导出测量报告 JSON…") { desk.export(.report) }.disabled(desk.current == nil)
                if desk.plot.meter, desk.displayedMeter != nil {
                    Button("导出全部仪表读数 CSV…") { desk.export(.meter) }
                }
                if desk.logicReport != nil {
                    Button("导出选区全部协议事件 CSV…") { desk.export(.decoded) }
                }
                if let report = desk.current?.pwm {
                    Button(report.settings.issuesOnly ? "导出全部异常周期 CSV…" : "导出全部 PWM 周期 CSV…") { desk.export(.cycles) }
                }
                if desk.current?.integrity?.eye != nil {
                    Button("导出眼图掩模越界区间 CSV…") { desk.export(.mask) }
                    Button("导出逐边沿 TIE CSV…") { desk.export(.timing) }
                }
                if desk.current?.audio?.fundamentalHz != nil {
                    Button("导出基波与谐波 CSV…") { desk.export(.harmonics) }
                }
                if desk.current?.spectrum != nil || desk.current?.audio != nil {
                    Button("导出频谱 CSV…") { desk.export(.spectrum) }
                }
                if let rf = desk.current?.rf {
                    Button("导出全频带迹线 CSV…") { desk.export(.rfTrace) }
                    Button("导出零扫宽逐帧功率 CSV…") { desk.export(.rfTrend) }
                    if rf.waterfall.rows > 0 {
                        Button("导出瀑布图矩阵 CSV…") { desk.export(.waterfall) }
                    }
                }
                if desk.current?.iq != nil { Button("导出逐点 I/Q 与包络 CSV…") { desk.export(.iq) } }
                if let vsa = desk.current?.vsa, vsa.symbolCount > 0 {
                    Button("导出全部符号与误差 CSV…") { desk.export(.symbols) }
                }
            } label: { Label("导出", systemImage: "square.and.arrow.up") }
                .menuStyle(.borderlessButton).fixedSize().disabled(desk.locked)
            DeskDivider(vertical: true).frame(height: 21)
            Button {
                desk.acquire()
            } label: {
                Label(desk.request.source == .device ? "读缓存" : "单次", systemImage: "forward.end.fill")
                    .font(.system(size: 12, weight: .medium)).padding(.horizontal, 10).frame(height: 30)
                    .background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 6))
            }.buttonStyle(.plain).disabled(desk.locked).keyboardShortcut("r", modifiers: [.command, .shift])
                .help("Single · 取得一次采集结果，实卡读取当前缓存")
            Button { if desk.running { desk.stop() } else { desk.acquire(loop: true) } } label: {
                Label(runLabel,
                      systemImage: desk.running ? "stop.fill" : "play.fill")
                    .font(.system(size: 12.5, weight: .semibold)).foregroundStyle(DeskColor.well)
                    .frame(width: 84, height: 31)
                    .background(desk.running ? DeskColor.amber : DeskColor.accent, in: RoundedRectangle(cornerRadius: 6))
            }
            .buttonStyle(.plain).keyboardShortcut("r")
            .disabled(desk.busy || desk.detecting || !canRun)
            .opacity(canRun ? 1 : 0.36)
            .help(desk.running ? "Stop · 冻结当前帧" : canRun ? "Run · 连续更新" : "请先在采集面板启用只读缓存监看")
        }
        .padding(.horizontal, 18).frame(height: 60).background(DeskColor.panel)
    }

    private func plotChoices(inset: CGFloat = 10) -> some View {
        ForEach(DeskPlot.allCases, id: \.self) { plot in
            Button {
                if plot == .logic, desk.pcmBus != nil {
                    desk.returnToLogic()
                } else if plot.signal || plot.meter || plot.radio, desk.plot == .time, let previous = desk.signalReturn, previous.plot == plot,
                   previous.id == desk.page.id, previous.channel == desk.primary, previous.viewport.bounds == desk.recordRange {
                    desk.restoreSignalView()
                } else {
                    desk.plot = plot
                    if plot == .logic { desk.inspector = 4 }
                    else if plot != .time { desk.inspector = 2 }
                }
            } label: { Label(plot.label, systemImage: plot.icon) }
            .buttonStyle(Chip(color: DeskColor.accent, active: desk.plot == plot, inset: inset))
            .help(plot == .integrity ? "信号完整性 · 眼图、抖动与边沿测量" : plot.rawValue)
            .disabled((plot.needsClock && desk.frame.intervalS == nil) ||
                      (plot.needsPair && desk.channels.count < 2) ||
                      (plot == .logic && desk.pcmBus != nil && desk.locked))
        }
    }

    private var canRun: Bool { desk.request.source != .device || desk.request.monitorCache }

    private var runLabel: String {
        if desk.running { return "停止" }
        switch desk.request.source {
        case .file: return desk.request.followLatest ? "跟随" : "回放"
        case .device: return "监看"
        case .simulation: return "运行"
        }
    }

    @ViewBuilder private var sourceInfo: some View {
        let frame = desk.frame
        let origin = frame.metadata.origin
        HStack(spacing: 9) {
            Circle().fill(desk.running ? DeskColor.accent : DeskColor.muted).frame(width: 7, height: 7)
            Text(desk.running ? "运行中" : "已冻结").font(.system(size: 12, weight: .semibold))
            Text(frame.source).lineLimit(1).truncationMode(.middle).foregroundStyle(DeskColor.muted)
            if origin == "fixture" || origin == "simulation" {
                Text(origin == "fixture" ? "合成档案" : "SIM").font(mono(10, .semibold))
                    .padding(.horizontal, 6).padding(.vertical, 2).foregroundStyle(DeskColor.blue)
                    .background(DeskColor.blue.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
            }
            if frame.metadata.format == "ddc", let stride = frame.metadata.details["sourceStride"] {
                Text("DDC ÷" + stride).font(mono(10.5, .semibold)).foregroundStyle(DeskColor.accent)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(DeskColor.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 4))
                    .help(desk.followsDDC ? "单次与运行将把同样的下变频设置应用到后续输入页" : "已下变频的 I/Q 数据")
            }
            if frame.metadata.format == "pxcap" || frame.metadata.format == "sigmf" && frame.metadata.records > 1 {
                Text("段 \(frame.metadata.record)/\(frame.metadata.records)").font(mono(11))
            }
            if frame.metadata.format == "dma", let card = frame.metadata.details["card"],
               let slot = frame.metadata.details["dmaRecord"] {
                let info = frame.metadata.details
                let kind = ["normalADC": "正常 ADC", "internalFlash11": "内部图样"][info["source"] ?? ""] ?? "DMA"
                Text("\(card) 卡 · 槽 \(slot) · \(kind)").font(mono(11, .medium)).foregroundStyle(DeskColor.blue)
                if let start = info["windowStartBytes"], let offset = info["slotOffsetBytes"] {
                    Text("窗口起点 \(start) B").font(mono(11))
                        .help("硬件槽 \(slot) 内偏移 \(offset) 字节。文件段号为 1，点号从本次传输的首点算起。")
                }
            }
            DeskDivider(vertical: true).frame(height: 13)
            Text("\(frame.count) 点").font(mono())
            Text(frame.intervalS.map { compact(1 / $0, "S/s") } ?? "时基未知").font(mono())
            if let width = frame.peakWidth {
                Text("峰值 · \(width) 点").foregroundStyle(DeskColor.accent)
            } else if frame.metadata.details["acquisition"] == "average", let n = frame.metadata.details["averages"] {
                Text("平均 ×\(n)").foregroundStyle(DeskColor.accent)
            } else if frame.metadata.details["acquisition"] == "roll" {
                Text("Roll").font(mono(12, .medium)).foregroundStyle(DeskColor.accent)
            }
            if desk.match != nil {
                Text("触发 \(desk.matchIndex + 1)/\(desk.matches.count)").foregroundStyle(DeskColor.amber)
            }
        }.lineLimit(1).fixedSize(horizontal: false, vertical: true)
    }

    private var inputMenu: some View {
        HStack(spacing: 7) {
            Button { desk.returnToInput() } label: {
                Label("返回 DDC 输入", systemImage: "arrow.uturn.backward")
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            Menu {
                if let sample = desk.selectedVectorSample {
                    Button("定位当前\(desk.plot == .vsa ? "符号" : "样点")") { desk.returnToInput(at: sample) }
                }
                if desk.cursors {
                    Button("游标 A · 样点 \(desk.a)") { desk.returnToInput(at: Double(desk.a)) }
                    Button("游标 B · 样点 \(desk.b)") { desk.returnToInput(at: Double(desk.b)) }
                }
                Button("选区起点") { desk.returnToInput(at: Double(desk.gateRange.lowerBound)) }
                Button("选区末点") { desk.returnToInput(at: Double(desk.gateRange.upperBound - 1)) }
            } label: { Text("源点") }.menuStyle(.borderlessButton)
        }.fixedSize().disabled(desk.locked).help("返回第 \(desk.ddcDepth) 级下变频前的波形和选区")
    }

    private var wordMenu: some View {
        Menu {
            if desk.cursors {
                Button("游标 A · 样点 \(desk.a)") { desk.revealPCMWord(at: desk.a) }
                Button("游标 B · 样点 \(desk.b)") { desk.revealPCMWord(at: desk.b) }
                Divider()
            }
            Button("选区起点 · 样点 \(desk.gateRange.lowerBound)") {
                desk.revealPCMWord(at: desk.gateRange.lowerBound)
            }
            Button("选区末点 · 样点 \(desk.gateRange.upperBound - 1)") {
                desk.revealPCMWord(at: desk.gateRange.upperBound - 1)
            }
        } label: { Label("原始字", systemImage: "arrow.turn.up.left") }
            .fixedSize().menuStyle(.borderlessButton).disabled(desk.locked || desk.heldMeter != nil)
            .help("回到总线并定位 \(desk.primary) 样点对应的原始数据字")
    }

    private var historyMenu: some View {
        Menu {
            ForEach(desk.history) { saved in
                let frame = saved.frame
                Button("#\(saved.serial)   \(frame.source)   ·   \(frame.count) 点   ·   起点 \(frame.first)") {
                    desk.restore(saved)
                }
            }
        } label: { Label("历史 \(desk.history.count)", systemImage: "clock.arrow.circlepath") }
            .fixedSize().menuStyle(.borderlessButton).disabled(desk.locked)
    }

    @ViewBuilder private var channelBar: some View {
        if desk.plot == .logic {
            HStack(spacing: 14) {
                Button { desk.inspector = 4 } label: {
                    Label(desk.logic.bus.title, systemImage: "waveform.path")
                        .font(.system(size: 13, weight: .semibold)).foregroundStyle(DeskColor.accent)
                }
                ForEach(Array(desk.logic.names.enumerated()), id: \.offset) { _, name in
                    if !name.isEmpty {
                        Text(name + " · " + desk.logic.bus.pin(name, desk.logic)).font(mono(11))
                            .foregroundStyle(DeskColor.trace(name))
                    }
                }
                Spacer(minLength: 0)
                Button { desk.busView.magnify(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(desk.busView.travel == 0)
                Text(compact(desk.busView.zoom, digits: 3) + "×").font(mono(11))
                Button { desk.busView.magnify(2) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(desk.busView.range.count == 1)
                Button { desk.busView = ScopeViewport(desk.gateRange); desk.selectedLogicIndex = nil } label: {
                    Image(systemName: "arrow.counterclockwise")
                }.help("显示完整解码范围").keyboardShortcut("0")
            }.buttonStyle(.plain).padding(.horizontal, 14).frame(height: 46).background(DeskColor.panel)
        } else if desk.plot.radio { RadioBar(desk: desk) }
        else { analogBar }
    }

    private var channelButtons: some View {
        HStack(spacing: 10) {
            ForEach(desk.channels, id: \.self) { name in
                let color = DeskColor.trace(name)
                let visible = !desk.hidden.contains(name)
                HStack(spacing: 5) {
                    Button { desk.toggle(name) } label: {
                        Image(systemName: visible ? "eye" : "eye.slash").font(.system(size: 11))
                    }
                    .help("显示或隐藏 \(name)")
                    Button { desk.select(name) } label: { Text(name).font(mono(12, .semibold)) }
                        .help("将 \(name) 设为测量主通道")
                }
                .buttonStyle(.plain).foregroundStyle(color).opacity(visible ? 1 : 0.46)
                .padding(.horizontal, 9).frame(height: 26)
                .background(color.opacity(desk.primary == name ? 0.13 : 0.04), in: RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(color.opacity(desk.primary == name ? 0.41 : 0.10)))
            }
        }.fixedSize()
    }

    private var analogBar: some View {
        HStack(spacing: 10) {
            ViewThatFits(in: .horizontal) {
                channelButtons
                HStack {
                    Picker("主通道", selection: Binding(get: { desk.primary }, set: desk.select)) {
                        ForEach(desk.channels, id: \.self) { name in Text(name).tag(name) }
                    }.fixedSize()
                    Menu("显示 \(desk.visible.count) / \(desk.channels.count)") {
                        ForEach(desk.channels, id: \.self) { name in
                            Button { desk.toggle(name) } label: {
                                Label(name, systemImage: desk.hidden.contains(name) ? "eye.slash" : "eye")
                            }
                        }
                    }.fixedSize()
                }
            }
            Spacer(minLength: 0)
            if desk.plot == .time {
                Button { desk.autoScale() } label: {
                    ViewThatFits(in: .horizontal) {
                        Label("AutoScale", systemImage: "scope").fixedSize()
                        Image(systemName: "scope")
                    }
                }.foregroundStyle(DeskColor.accent).help("按主通道自动设置时基、垂直刻度与触发电平")
                    .keyboardShortcut("u")
                Button { desk.stacked.toggle() } label: {
                    Label(desk.stacked ? "分轨" : "叠加", systemImage: desk.stacked ? "square.stack.3d.up" : "square.on.square")
                }.buttonStyle(.plain).help("切换分轨和叠加")
                DeskDivider(vertical: true).frame(height: 16)
                Button { desk.toggleCursor() } label: { Label("游标", systemImage: "arrow.left.and.right") }
                    .buttonStyle(Chip(color: DeskColor.blue, active: desk.cursors)).keyboardShortcut("k")
                Button { desk.viewport.magnify(0.5) } label: { Image(systemName: "minus.magnifyingglass") }
                    .disabled(desk.viewport.travel == 0)
                Text(compact(desk.viewport.zoom, digits: 3) + "×").font(mono(11)).frame(minWidth: 31)
                Button { desk.viewport.magnify(2) } label: { Image(systemName: "plus.magnifyingglass") }
                    .disabled(desk.viewport.range.count == 1)
                Button {
                    desk.viewport = ScopeViewport(desk.recordRange)
                    desk.placeCursors()
                } label: { Image(systemName: "arrow.counterclockwise") }.help("复位水平视窗").keyboardShortcut("0")
            } else {
                Text(desk.plot.rawValue + "  /  " + desk.primary).foregroundStyle(DeskColor.trace(desk.primary))
                Text("·  \(desk.gateRange.count) 点").foregroundStyle(DeskColor.muted)
            }
        }.buttonStyle(.plain).font(.system(size: 12)).padding(.horizontal, 14).frame(height: 46)
            .background(DeskColor.panel)
    }

    private var footer: some View {
        HStack(spacing: 9) {
            if desk.busy || desk.detecting { ProgressView().controlSize(.mini) }
            else { Image(systemName: "waveform.path").foregroundStyle(DeskColor.accent) }
            Text(desk.status).lineLimit(1)
            Spacer()
            if desk.frame.intervalS == nil {
                Text("未确认时基与 BNC 映射 · 仅按点号分析").foregroundStyle(DeskColor.amber)
            } else {
                Text("源起点 \(desk.frame.first)   ·   " + desk.duration(desk.frame.count - 1))
            }
            DeskDivider(vertical: true).frame(height: 13)
            Button { desk.inspector = 3 } label: {
                Label(desk.shared ? "MCP 已发布" : "MCP 未共享", systemImage: "point.3.connected.trianglepath.dotted")
                    .foregroundStyle(desk.shared ? DeskColor.accent : DeskColor.muted)
            }.buttonStyle(.plain)
        }.foregroundStyle(DeskColor.muted).font(.system(size: 11.5)).padding(.horizontal, 18).frame(height: 32)
    }
}

private struct MeasurementsTable: View {
    @ObservedObject var desk: DeskModel
    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "ruler").foregroundStyle(DeskColor.muted)
                Text("自动测量").font(.headline)
                Text("\(desk.gateRange.count) 点").font(mono(11)).foregroundStyle(DeskColor.muted)
                Spacer()
                Text("测量与导出范围").foregroundStyle(DeskColor.muted).font(.caption)
                Picker("测量与导出范围", selection: Binding(get: { desk.gate }, set: desk.setGate)) {
                    ForEach(DeskGate.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 174)
            }.frame(height: 26)
            Grid(horizontalSpacing: 6, verticalSpacing: 6) {
                GridRow {
                    ForEach(["通道", "最小值", "最大值", "峰峰值", "均值", "有效值", "频率", "占空比"], id: \.self) { title in
                        Text(title).foregroundStyle(DeskColor.muted).font(.system(size: 11))
                            .frame(maxWidth: title == "通道" ? 52 : .infinity, alignment: .leading)
                    }
                }
                DeskDivider()
                ForEach(desk.channels, id: \.self) { name in
                    let m = desk.stats[name]
                    let unit = desk.page.unit(name)
                    let timed = desk.frame.intervalS != nil
                    GridRow {
                        Button { desk.select(name) } label: {
                            Text(name).foregroundStyle(DeskColor.trace(name)).font(mono(12, .semibold))
                        }.buttonStyle(.plain).gridColumnAlignment(.leading)
                        cell(m?.minimum, unit)
                        cell(m?.maximum, unit)
                        cell(m?.peakToPeak, unit)
                        cell(m?.mean, unit)
                        cell(m?.rms, unit)
                        cell(timed ? m?.frequencyHz : nil, "Hz")
                        cell(timed ? m?.dutyCycle.map { $0 * 100 } : nil, "%")
                    }
                }
            }
            .lineLimit(1).minimumScaleFactor(0.72)
        }.padding(.horizontal, 15).padding(.vertical, 11)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private func cell(_ value: Double?, _ unit: String) -> some View {
        Text(compact(value, unit)).font(mono(11.8)).gridColumnAlignment(.leading)
            .help(compact(value, unit, digits: 10))
    }
}
