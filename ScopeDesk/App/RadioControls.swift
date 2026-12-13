import SwiftUI

struct RadioBar: View {
    @ObservedObject var desk: DeskModel

    var body: some View {
        HStack(spacing: 11) {
            if desk.plot == .rf && desk.channels.count > 1 {
                Picker("输入形式", selection: Binding(get: { desk.radio.complex }, set: { value in
                    desk.radio.setComplex(value, rate: desk.frame.intervalS.map { 1 / $0 })
                })) {
                    Text("实数").tag(false)
                    Text("I/Q").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 88)
                DeskDivider(vertical: true).frame(height: 16)
            }
            channel(false)
            if desk.usesQuadrature { channel(true) }
            Text("\(desk.gateRange.count) 点").foregroundStyle(DeskColor.muted).font(mono(11)).lineLimit(1)
            Spacer(minLength: 0)
            switch desk.plot {
            case .rf:
                traceOptions
            case .iq:
                Toggle("轨迹", isOn: $desk.radio.showTrajectory)
                    .help("连接所选样点附近的连续 I/Q 样本")
                Picker("趋势", selection: $desk.radio.iqTrace) {
                    ForEach(IQTrace.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 194)
            case .vsa:
                Picker("矢量图", selection: $desk.radio.errorPlane) {
                    Text("星座").tag(false)
                    Text("误差").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 100)
                if let v = desk.current?.vsa {
                    Label(v.reliable ? "同步正常" : "请复核同步", systemImage: v.reliable ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(v.reliable ? DeskColor.accent : DeskColor.amber)
                        .help(v.warnings.joined(separator: "\n"))
                }
                Picker("误差趋势", selection: $desk.radio.vsaTrace) {
                    ForEach(VSATrace.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 208)
            default: EmptyView()
            }
        }
        .font(.system(size: 12, weight: .medium)).controlSize(.small)
        .padding(.horizontal, 14).frame(height: 46).background(DeskColor.panel)
    }

    private func channel(_ q: Bool) -> some View {
        let selected = q ? desk.secondary : desk.primary
        let color = q ? DeskColor.blue : desk.usesQuadrature ? DeskColor.accent : DeskColor.trace(selected)
        return Menu {
            ForEach(desk.channels, id: \.self) { name in
                Button {
                    if q {
                        if name == desk.primary { desk.select(desk.secondary) }
                        else { desk.secondary = name }
                    } else { desk.select(name) }
                } label: {
                    if selected == name { Label(name, systemImage: "checkmark") }
                    else { Text(name) }
                }
            }
        } label: {
            let pin = q ? "Q" : desk.usesQuadrature ? "I" : "IN"
            Text(selected == pin ? pin : "\(pin) · \(selected)").font(mono(12, .semibold)).foregroundStyle(color)
        }
        .menuStyle(.borderlessButton).tint(color).fixedSize()
        .padding(.horizontal, 8).frame(height: 25)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
        .help(q ? "选择正交分量 Q" : "选择输入或同相分量 I")
    }

    @ViewBuilder private var traceOptions: some View {
        let zero = desk.radio.display == .zero
        if zero {
            Picker("读数", selection: $desk.radio.trendLinear) {
                Text("dB").tag(false)
                Text("RMS").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 88)
        } else if desk.radio.display != .waterfall {
            HStack(spacing: 2) {
                Text("AVG").font(mono(11, .semibold)).foregroundStyle(DeskColor.accent).padding(.trailing, 3)
                Button("MAX") { desk.radio.showMax.toggle() }
                    .buttonStyle(Chip(color: DeskColor.amber, active: desk.radio.showMax, inset: 6))
                Button("MIN") { desk.radio.showMin.toggle() }
                    .buttonStyle(Chip(color: DeskColor.blue, active: desk.radio.showMin, inset: 6))
                Button("HOLD") { desk.radio.setHold(desk.radio.holdID == nil) }
                    .buttonStyle(Chip(color: DeskColor.amber, active: desk.radio.holdID != nil, inset: 6))
                    .help("连续保留各页的 MAX 和 MIN。AVG 仍代表当前页，右侧可叠加跨页平均。")
            }
        }
        Picker("图表", selection: Binding(get: { desk.radio.display }, set: { desk.radio.switchDisplay($0) })) {
            ForEach(RFDisplay.allCases, id: \.self) { Text($0.rawValue).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).frame(width: 204)
        Button {
            if zero { desk.radio.trendZoom = nil } else { desk.radio.zoom = nil }
        } label: { Image(systemName: "arrow.counterclockwise") }
            .buttonStyle(.plain).disabled(zero ? desk.radio.trendZoom == nil : desk.radio.zoom == nil)
            .keyboardShortcut("0").help(zero ? "恢复全部 FFT 段" : "恢复全频带")
    }
}

struct RadioControls: View {
    @ObservedObject var desk: DeskModel
    @State private var ddcExpanded = false
    @State private var manual = false
    @State private var waterfallOptions = false
    private var rate: Double? { desk.frame.intervalS.map { 1 / $0 } }
    private var unit: String { desk.page.unit(desk.primary) }

    @ViewBuilder var body: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(RFDemo.allCases, id: \.self) { demo in
                    Button(demo.title) { desk.showRadioDemo(demo) }
                }
            } label: { Label("射频示例", systemImage: "antenna.radiowaves.left.and.right") }
                .fixedSize().controlSize(.regular).disabled(desk.locked)
            Spacer()
            Button("重置分析") {
                desk.prepareRadio(previous: desk.frame, reset: true)
                if desk.plot.needsPair { desk.radio.setComplex(true, rate: rate) }
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
                .help("恢复当前示例或输入的默认分析参数")
        }
        if desk.plot == .rf {
            if desk.radio.holdID != nil {
                held
                DeskDivider()
            }
            if desk.radio.display == .zero {
                zeroSpan
                DeskDivider()
            } else if let report = desk.current?.rf {
                axis(report)
                DeskDivider()
            }
            ddc
            DeskDivider()
            analyzer
            DeskDivider()
            bands
        } else {
            if desk.plot == .iq { envelope }
            else { demodulation }
            if rate != nil { DeskDivider(); ddc }
        }
        if desk.frame.metadata.format == "ddc" {
            DeskDivider()
            conversion
        }
    }

    private var held: some View {
        DeskSection("跨页保持", "square.stack.3d.up") {
            if let data = desk.current, let report = data.rf, let hold = data.rfPreview?.hold {
                let values = hold.traces
                read("已累计", "\(values.frames) 页 · \(values.segments) 段")
                if let peak = hold.peakBin {
                    read("带内保持峰值", radioDB(report.level(values.maxPower[peak], scale: desk.radio.scale),
                                             desk.radio.levelUnit(report)), color: DeskColor.amber)
                    read("峰值位置", compact(report.frequencyHz(peak) + desk.radioCenter, "Hz", digits: 10))
                }
                Toggle("叠加跨页平均", isOn: $desk.radio.showHeldMean)
                    .foregroundStyle(DeskColor.holdMean)
                HStack {
                    Button("标记保持峰值") {
                        if let peak = hold.peakBin {
                            desk.radio.markerA = report.frequencyHz(peak)
                            if !desk.radio.range(report).contains(peak) { desk.radio.zoom = nil }
                            desk.radio.switchDisplay(.trace)
                        }
                    }.disabled(hold.peakBin == nil)
                    Button("重新累计") { desk.radio.setHold(true) }
                    Button("关闭") { desk.radio.setHold(false) }
                }
                DeskHint("MAX、MIN 跨页保持，紫线按完整 FFT 段数平均。绿线、标记电平、瀑布和零扫宽仍取当前页。")
            } else {
                Button("关闭跨页保持") { desk.radio.setHold(false) }
            }
        }
    }

    private func axis(_ report: RFReport) -> some View {
        let view = RFViewport(report, zoom: desk.radio.zoom)
        return DisclosureGroup(isExpanded: $desk.radio.editAxis) {
            VStack(spacing: 10) {
                number("视图中心", Binding(get: { view.center }, set: { hz in
                    if hz.isFinite { desk.radio.zoom = view.changed(center: hz) }
                }), "Hz")
                number("扫宽", Binding(get: { view.span }, set: { width in
                    if width.isFinite && width > 0 { desk.radio.zoom = view.changed(span: width) }
                }), "Hz")
                HStack {
                    Button("缩小") { desk.radio.zoom = view.changed(span: view.span * 2) }
                        .disabled(desk.radio.zoom == nil)
                    Button("放大") { desk.radio.zoom = view.changed(span: view.span / 2) }
                        .disabled(view.span <= 2 * report.binHz)
                    Button("全带") { desk.radio.zoom = nil }.disabled(desk.radio.zoom == nil)
                    Spacer()
                    Button("显示 A–B") { desk.radio.zoom = desk.radio.selection(report) }
                        .disabled(desk.radio.selection(report) == nil)
                }
                ForEach(RFMarker.allCases, id: \.self) { marker in
                    number("标记 " + marker.rawValue, Binding(get: {
                        desk.radio.bin(marker, report).map(report.frequencyHz) ?? view.center
                    }, set: { hz in
                        guard hz.isFinite else { return }
                        desk.radio.marker = marker
                        desk.radio.mark(report.nearestBin(hz), report)
                    }), "Hz")
                }
                HStack {
                    Button("A 移至中心") {
                        if let index = desk.radio.bin(.a, report) {
                            desk.radio.zoom = view.changed(center: report.frequencyHz(index))
                        }
                    }.disabled(desk.radio.bin(.a, report) == nil)
                    Button("自动寻峰") { desk.radio.markerA = nil; desk.radio.markerB = nil }
                    Spacer()
                }
                DeskHint("按基带偏移输入。标记吸附到最近频点，视图中心和扫宽只改变显示。")
            }.padding(.top, 10)
        } label: {
            HStack {
                Text("中心与扫宽").font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(compact(view.center, "Hz") + " · " + compact(view.span, "Hz"))
                    .font(mono(11)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(DeskColor.muted)
            }
        }
    }

    private var zeroSpan: some View {
        DeskSection("固定频带 · 零扫宽", "timeline.selection") {
            field("起始频率", $desk.radio.rf.lowHz, desk.radio.complex ? -(rate ?? 1) / 2 : 0, "Hz")
            field("终止频率", $desk.radio.rf.highHz, (rate ?? 1) / 2, "Hz")
            HStack {
                Button("全带") { desk.radio.rf.lowHz = nil; desk.radio.rf.highHz = nil }
                if let report = desk.current?.rf {
                    Button("仅标记 A") {
                        if let bin = desk.radio.bin(.a, report) {
                            let hz = report.frequencyHz(bin)
                            desk.radio.markerA = hz
                            desk.radio.rf.lowHz = hz
                            desk.radio.rf.highHz = hz
                        }
                    }.disabled(desk.radio.bin(.a, report) == nil)
                    Button("区间 A–B") {
                        if let range = desk.radio.selection(report) {
                            desk.radio.rf.lowHz = range.lowerBound; desk.radio.rf.highHz = range.upperBound
                        }
                    }.disabled(desk.radio.selection(report) == nil)
                }
            }
            DeskHint("按每段 FFT 积分固定频带。起止频率为相对中心的偏移，缩小 FFT 长度可提高时间分辨率。")
        }
    }

    private func field(_ label: String, _ value: Binding<Double?>, _ fallback: Double,
                       _ suffix: String, off: String = "自动") -> some View {
        HStack(spacing: 7) {
            Toggle(label, isOn: Binding(get: { value.wrappedValue != nil }, set: { value.wrappedValue = $0 ? fallback : nil }))
            Spacer(minLength: 0)
            if value.wrappedValue != nil {
                TextField(label, value: Binding(get: { value.wrappedValue ?? fallback }, set: { value.wrappedValue = $0 }),
                          format: .number.grouping(.never).precision(.significantDigits(1...12)))
                    .labelsHidden().multilineTextAlignment(.trailing).font(mono()).frame(width: 109)
                Text(suffix).font(mono(11)).foregroundStyle(DeskColor.muted).frame(width: 37, alignment: .leading)
            } else { Text(off).foregroundStyle(DeskColor.muted).font(.caption) }
        }.frame(minHeight: 20)
    }

    private func read(_ label: String, _ value: String, color: Color = DeskColor.ink) -> some View {
        HStack {
            Text(label).foregroundStyle(DeskColor.muted)
            Spacer(minLength: 4)
            Text(value).font(mono(12, .medium)).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.82).textSelection(.enabled)
        }
    }

    private var ddc: some View {
        let preview = desk.ddcPreview
        let allowed = (try? preview.get()) != nil
        return DeskSection("数字下变频 · DDC", "arrow.down.right.and.arrow.up.left") {
            HStack(spacing: 8) {
                Button("DDC → I/Q") { desk.downconvert(to: .iq) }
                Button { desk.downconvert(to: .vsa) } label: {
                    Text("DDC → VSA").font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 11).frame(height: 24)
                        .foregroundStyle(DeskColor.well)
                        .background(DeskColor.accent, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).opacity(allowed && !desk.locked ? 1 : 0.45)
                Button { desk.downconvert(to: .rf) } label: { Image(systemName: "chart.xyaxis.line") }
                    .help("查看下变频后的双边频谱")
            }.controlSize(.regular).disabled(desk.locked || !allowed)
            switch preview {
            case .success(let plan):
                read("输入 → 输出", compact(plan.inputRateHz, "S/s") + " → " + compact(plan.outputRateHz, "S/s"),
                     color: DeskColor.accent)
                read("双边通带 · FIR", compact(plan.bandwidthHz, "Hz") + " · \(plan.filterTaps) 抽头")
                read("有效输出", "\(plan.outputCount) 对 I/Q")
                    .help("按抽取网格对齐，左端去除 \(plan.trimLeft) 点，右端去除 \(plan.trimRight) 点。")
            case .failure(let problem):
                Label(problem.localizedDescription, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
            }
            if desk.plot == .rf {
                ddcFields
            } else {
                DisclosureGroup("本振、抽取与滤波", isExpanded: $ddcExpanded) {
                    VStack(spacing: 11) { ddcFields }.padding(.top, 8)
                }
            }
        }
    }

    @ViewBuilder private var ddcFields: some View {
        number("本振偏移", $desk.radio.ddc.centerHz, "Hz")
        integer("抽取倍数", $desk.radio.ddc.decimation, "×")
        field("双边带宽", $desk.radio.ddc.bandwidthHz, (rate ?? 1) / Double(max(1, desk.radio.ddc.decimation)) * 0.5, "Hz")
        number("本振初相", $desk.radio.ddc.phaseDegrees, "°")
        if let report = desk.current?.rf {
            HStack {
                Button("用标记 \(desk.radio.marker.rawValue) 作本振") {
                    if let bin = desk.radio.bin(desk.radio.marker, report) { desk.radio.ddc.centerHz = report.frequencyHz(bin) }
                }.disabled(desk.radio.bin(desk.radio.marker, report) == nil)
                Spacer()
                Button("取 A–B 频带") {
                    if let range = desk.radio.selection(report) {
                        desk.radio.ddc.centerHz = (range.lowerBound + range.upperBound) / 2
                        desk.radio.ddc.bandwidthHz = range.upperBound - range.lowerBound
                    }
                }.disabled(desk.radio.selection(report) == nil)
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        DeskHint(desk.usesQuadrature ? "本振相对于输入中心，负值表示下边带。滤波和混频使用原始 I/Q。"
                 : "实输入请选非零中频。带宽小于输出采样率，给滤波器留出过渡带。")
    }

    private var analyzer: some View {
        DeskSection("频谱仪", "chart.xyaxis.line") {
            Picker("刻度", selection: $desk.radio.scale) {
                ForEach(RFScale.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented)
            if let f = desk.centerHz {
                Toggle("显示调谐频率 · " + compact(f, "Hz", digits: 9), isOn: $desk.radio.tuned)
            }
            if unit == "V" { field("负载阻抗", $desk.radio.rf.impedanceOhms, 50, "Ω", off: "未指定 · dBV") }
            field("目标 RBW", $desk.radio.rf.rbwHz, desk.current?.rf?.rbwHz ?? 1000, "Hz", off: "由 FFT 决定")
            if desk.radio.rf.rbwHz == nil {
                Picker("FFT 长度", selection: $desk.radio.rf.fftSize) {
                    ForEach(4...18, id: \.self) { n in Text("\(1 << n) 点").tag(1 << n) }
                }
            }
            Picker("窗函数", selection: $desk.radio.rf.window) {
                ForEach(FFTWindow.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
            }
            Picker("分段重叠", selection: $desk.radio.rf.overlap) {
                ForEach(Array(Set([0.0, 0.25, 0.5, 0.75, 0.875, desk.radio.rf.overlap])).sorted(), id: \.self) { v in
                    Text(compact(v * 100) + "%").tag(v)
                }
            }
            Toggle("每段去直流", isOn: $desk.radio.rf.removeDC)
            field("参考电平", $desk.radio.referenceDB, 0, "dB")
            Picker("纵轴跨度", selection: $desk.radio.spanDB) {
                ForEach([20, 40, 60, 80, 100, 120, 160], id: \.self) { n in Text("\(n) dB").tag(Double(n)) }
            }
            integer("峰值数", $desk.radio.rf.peakCount, "个")
            field("过载门限", $desk.radio.rf.fullScale, 1, unit, off: "未设置")
            if let r = desk.current?.rf {
                read("实际 FFT · ENBW", "\(r.fftSize) 点 · " + compact(r.enbwBins) + " bins")
                if let count = r.clippedSamples {
                    read("达到门限", "\(count) 点", color: count == 0 ? DeskColor.ink : DeskColor.amber)
                }
            }
            DisclosureGroup("瀑布图分辨率", isExpanded: $waterfallOptions) {
                VStack(spacing: 11) {
                    integer("时间行", $desk.radio.rf.waterfallRows, "行")
                    integer("频率列", $desk.radio.rf.waterfallColumns, "列")
                    DeskHint("最多 512 行、2048 列。每格保留原始频点功率的最大值，最早帧在上方。")
                }.padding(.top, 8)
            }
            if let r = desk.current?.rf { notices(r.warnings) }
        }
    }

    private var bands: some View {
        let hz = rate ?? 1
        let center = desk.radio.complex ? 0.0 : hz / 4
        return DeskSection("带内功率与邻道", "slider.horizontal.3") {
            DeskHint("以下频率均为基带偏移。缩放只改变视图，分析频带单独设置。")
            field("起始频率", $desk.radio.rf.lowHz, desk.radio.complex ? -hz / 2 : 0, "Hz")
            field("终止频率", $desk.radio.rf.highHz, hz / 2, "Hz")
            HStack {
                Button("测量可视频带") {
                    if let range = desk.radio.zoom {
                        desk.radio.rf.lowHz = range.lowerBound
                        desk.radio.rf.highHz = range.upperBound
                    }
                }.disabled(desk.radio.zoom == nil)
                Button("全带") { desk.radio.rf.lowHz = nil; desk.radio.rf.highHz = nil }
                Spacer()
            }
            number("占用功率比例", $desk.radio.rf.occupiedPercent, "%")
            Toggle("信道功率与 ACPR", isOn: Binding(get: { desk.radio.rf.channelWidthHz != nil }, set: { on in
                desk.radio.rf.channelCenterHz = on ? center : nil
                desk.radio.rf.channelWidthHz = on ? hz / 10 : nil
                desk.radio.rf.channelSpacingHz = nil
            }))
            if desk.radio.rf.channelWidthHz != nil {
                number("中心", Binding(get: { desk.radio.rf.channelCenterHz ?? center },
                                     set: { desk.radio.rf.channelCenterHz = $0 }), "Hz")
                number("带宽", Binding(get: { desk.radio.rf.channelWidthHz ?? hz / 10 },
                                     set: { desk.radio.rf.channelWidthHz = $0 }), "Hz")
                field("中心间距", $desk.radio.rf.channelSpacingHz, desk.radio.rf.channelWidthHz ?? hz / 10, "Hz",
                      off: "等于带宽")
            }
            if let r = desk.current?.rf {
                read("带内 RMS", compact(r.band.rms, r.unit, digits: 6))
                read("占用带宽", compact(r.occupied?.widthHz, "Hz"))
                if let c = r.channel {
                    read("主信道", compact(r.level(c.main.power), r.levelUnit))
                    read("下邻道 / 主信道", compact(c.lowerDBc, "dBc"))
                    read("上邻道 / 主信道", compact(c.upperDBc, "dBc"))
                }
            }
        }
    }

    private var envelope: some View {
        DeskSection("I/Q 分析", "waveform.path") {
            Toggle("去除 I、Q 直流", isOn: $desk.radio.iq.removeDC)
            Toggle("共轭 · 反转 Q", isOn: $desk.radio.iq.conjugate)
            number("相位有效门限", $desk.radio.iq.phaseFloorDB, "dB")
            DeskHint("门限相对峰值包络。低于门限的相位与跨越这些样点的瞬时频率留空。")
            if let r = desk.current?.iq {
                read("相位有效", "\(r.validPhaseCount) / \(r.samplesUsed)")
                read("瞬时频率有效", "\(r.validFrequencyCount) / \(r.samplesUsed - 1)")
                if r.sampleRateHz != nil {
                    read("频率最小值", compact(r.minimumFrequencyHz, "Hz"))
                    read("频率最大值", compact(r.maximumFrequencyHz, "Hz"))
                    read("频率标准差", compact(r.frequencyStdHz, "Hz"))
                }
                DeskDivider()
                read("I 直流", compact(r.iDC, r.unit, digits: 5))
                read("Q 直流", compact(r.qDC, r.unit, digits: 5))
                read("I 交流 RMS", compact(r.iACRMS, r.unit))
                read("Q 交流 RMS", compact(r.qACRMS, r.unit))
                read("相关系数", compact(r.correlation))
                read("镜像抑制估计", compact(r.imageRejectionDB, "dB"))
                DeskHint("失衡估计基于原始输入，假定理想 I、Q 等功率且不相关。处理选项仅影响本视图及逐点 CSV。")
                notices(r.warnings)
            }
        }
    }

    @ViewBuilder private var demodulation: some View {
        DeskSection("矢量信号分析 · VSA", "circle.grid.3x3") {
            Picker("调制方式", selection: $desk.radio.vsa.modulation) {
                ForEach(VSAModulation.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            number("符号率", $desk.radio.vsa.symbolRateHz, "Bd")
            if let rate, desk.radio.vsa.symbolRateHz > 0 {
                read("每符号样点", compact(rate / desk.radio.vsa.symbolRateHz, "SPS", digits: 6))
            }
            field("RRC 滚降", $desk.radio.vsa.rrcRollOff, 0.35, "α", off: "不滤波")
            if desk.radio.vsa.rrcRollOff != nil { integer("滤波跨度", $desk.radio.vsa.rrcSpan, "符号") }
            integer("符号上限", $desk.radio.vsa.maxSymbols, "个")
            DisclosureGroup("手动同步与增益", isExpanded: $manual) {
                VStack(spacing: 11) {
                    field("定时偏移", $desk.radio.vsa.timingOffsetSamples, desk.current?.vsa?.timingOffsetSamples ?? 0, "点")
                    field("载波频偏", $desk.radio.vsa.frequencyOffsetHz, desk.current?.vsa?.frequencyOffsetHz ?? 0, "Hz")
                    field("相位", $desk.radio.vsa.phaseOffsetDeg, desk.current?.vsa?.phaseOffsetDeg ?? 0, "°")
                    field("增益", $desk.radio.vsa.gain, desk.current?.vsa?.gain ?? 1, "×")
                    Button("恢复自动同步") {
                        desk.radio.vsa.timingOffsetSamples = nil
                        desk.radio.vsa.frequencyOffsetHz = nil
                        desk.radio.vsa.phaseOffsetDeg = nil
                        desk.radio.vsa.gain = nil
                    }
                }.padding(.top, 8)
            }
        }
        if let v = desk.current?.vsa {
            DeskDivider()
            DeskSection("解调结果", "scope") {
                if !v.reliable { notices(v.warnings) }
                read("实际判决", "\(v.symbolCount) 符号")
                read("星座覆盖", "\(v.uniqueDecisions) / \(v.settings.modulation.constellation.count)")
                read("定时偏移", compact(v.timingOffsetSamples, "点", digits: 6))
                read("载波频偏", compact(v.frequencyOffsetHz, "Hz", digits: 7))
                read("相位", compact(v.phaseOffsetDeg, "°"))
                read("增益", compact(v.gain))
                read("幅度误差 RMS", compact(v.magnitudeErrorRMSPercent, "%"))
                read("相位误差 RMS", compact(v.phaseErrorRMSDeg, "°"))
                read("参考 RMS", compact(v.referenceRMS, digits: 6))
                if v.matchedFilterTaps > 0 { read("RRC 抽头", String(v.matchedFilterTaps)) }
                DeskHint("EVM 以判决星座 RMS 归一化。自动相位存在旋转歧义，判决编号仅表示几何位置。")
                if v.reliable { notices(v.warnings) }
            }
        }
    }

    private var conversion: some View {
        let fields = desk.frame.metadata.details
        return DeskSection("下变频记录", "arrow.triangle.branch") {
            read("中心频率", compact(desk.centerHz, "Hz", digits: 9))
            read("有效双边带宽", compact(fields["bandwidthHz"].flatMap(Double.init), "Hz"))
            read("抽取倍数", "×" + (fields["decimation"] ?? "—"))
            read("FIR 抽头", fields["filterTaps"] ?? "—")
            if let origin = try? RFOrigin(desk.frame) {
                read("原始起点", "\(origin.sourceFirst)")
                read("原始步长", "\(origin.sourceStride) 点")
            }
            if desk.hasDDC {
                Button("返回 DDC 输入") { desk.returnToInput() }.disabled(desk.locked)
                if desk.followsDDC {
                    DeskHint("单次与运行会逐页重复当前下变频。历史与录制保留输入，MCP 共享输出。")
                }
            }
        }
    }

    @ViewBuilder private func notices(_ values: [String]) -> some View {
        ForEach(values, id: \.self) { text in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "info.circle").foregroundStyle(DeskColor.amber)
                DeskHint(text)
            }
        }
    }
}
