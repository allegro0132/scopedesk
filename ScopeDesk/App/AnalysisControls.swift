import SwiftUI

struct DeskAnalysisControls: View {
    @ObservedObject var desk: DeskModel

    var body: some View {
        Group {
            if desk.plot.radio {
                RadioControls(desk: desk)
                DeskDivider()
            } else if desk.plot == .audio {
                AudioControls(desk: desk)
                DeskDivider()
            } else if desk.plot.meter {
                MeterControls(desk: desk)
                DeskDivider()
            } else if desk.plot.signal {
                DeskSignalControls(desk: desk)
                DeskDivider()
            } else if desk.plot == .time, let previous = desk.signalReturn, previous.id == desk.page.id,
                      previous.channel == desk.primary, previous.viewport.bounds == desk.recordRange {
                Button { desk.restoreSignalView() } label: {
                    Label("返回" + previous.plot.rawValue + "分析", systemImage: "arrow.uturn.backward")
                }.controlSize(.regular)
                DeskDivider()
            }
            DeskSection("分析选区", "scope") {
                Picker("主通道", selection: Binding(get: { desk.primary }, set: desk.select)) {
                    ForEach(desk.channels, id: \.self) { Text($0).tag($0) }
                }
                if desk.channels.count > 1 {
                    Picker("第二通道", selection: $desk.secondary) {
                        ForEach(desk.channels.filter { $0 != desk.primary }, id: \.self) { Text($0).tag($0) }
                    }
                }
                if desk.plot == .xy {
                    Toggle("李萨如密度图", isOn: Binding(get: { desk.xyDensity || desk.gateRange.count > 32_768 },
                                                       set: { desk.xyDensity = $0 }))
                        .disabled(desk.gateRange.count > 32_768)
                    if let xy = desk.current?.phase {
                        row("同步相关系数", compact(xy.correlation))
                        row("Y 相对 X 相位", compact(xy.phaseDegrees, "°", digits: 5))
                        if let quality = xy.phaseFitR2 { row("正弦拟合 R²", compact(quality, digits: 6)) }
                        row("最大格内点数", String(xy.maxDensity))
                    }
                    DeskHint("主通道为 X，第二通道为 Y。正相位表示 Y 超前，仅对可靠的同频正弦波显示。超过 32768 点自动使用全选区密度图。")
                } else if desk.plot == .spectrum {
                    Picker("窗函数", selection: $desk.window) {
                        ForEach(FFTWindow.allCases, id: \.self) { Text($0.rawValue.capitalized).tag($0) }
                    }
                    Picker("FFT 上限", selection: $desk.fftLimit) {
                        ForEach([1024, 4096, 16384, 65536, 262144, 1048576], id: \.self) { Text(String($0)).tag($0) }
                    }
                    Toggle("去直流", isOn: $desk.removeDC)
                    Toggle("对数幅度（dB）", isOn: $desk.logarithmic)
                    if let spec = desk.current?.spectrum {
                        row("等效噪声带宽", compact(spec.binHz * spec.noiseBandwidthBins, "Hz"))
                        if let band = desk.current?.band {
                            row("频带有效值", compact(band.rms, desk.page.unit(desk.primary)))
                            row("最强频点", compact(band.peak?.frequencyHz, "Hz", digits: 6))
                        } else if desk.frequencyRange != nil {
                            DeskHint("当前分辨率下选区没有频点，已显示完整视图。")
                        }
                    }
                    DeskHint("在频谱上横向拖动可放大并测量频带。")
                } else if desk.plot == .histogram {
                    Picker("分箱数", selection: $desk.bins) {
                        ForEach([16, 32, 64, 128, 256, 512], id: \.self) { Text(String($0)).tag($0) }
                    }
                }
                if desk.channels.count > 1 {
                    Toggle("通道相关与延迟", isOn: $desk.compare)
                    if desk.compare {
                        if desk.page.unit(desk.primary) != desk.page.unit(desk.secondary) {
                            DeskHint("请选两个同单位通道进行比较。")
                        } else {
                            integer("最大时移", $desk.maxLag)
                            if let item = desk.current?.comparison {
                                row("相关系数", compact(item.correlation))
                                row("最佳相关", compact(item.bestCorrelation))
                                row("时移", item.lagSamples.map { desk.duration($0) } ?? "—")
                                row("差值有效值", compact(item.rmsDifference, desk.page.unit(desk.primary)))
                                DeskHint("正时移表示第二通道滞后。")
                            }
                        }
                    }
                }
            }
            DeskDivider()
            reference
            DeskDivider()
            if !desk.frame.channels.contains("M") {
                math
                DeskDivider()
            }
            if !desk.plot.signal && !desk.plot.meter && !desk.plot.radio && desk.plot != .audio, let m = desk.stats[desk.primary] {
                DeskSection("测量详情 · " + desk.primary, "ruler") {
                    row("交流有效值", compact(m.acRMS, desk.page.unit(desk.primary)))
                    row("峰值因数", compact(m.crestFactor))
                    row("上升沿 / 下降沿", "\(m.risingEdges) / \(m.fallingEdges)")
                    if desk.frame.intervalS != nil {
                        row("周期", compact(m.periodS, "s"))
                        row("周期抖动 RMS", compact(m.jitterRmsS, "s"))
                        row("上升时间 10–90%", compact(m.riseTimeS, "s"))
                        row("下降时间 90–10%", compact(m.fallTimeS, "s"))
                        row("正脉宽", compact(m.positiveWidthS, "s"))
                        row("负脉宽", compact(m.negativeWidthS, "s"))
                        row("面积", compact(m.area, desk.page.unit(desk.primary) + "·s"))
                    }
                }
            }
            if let error = desk.analysisError {
                Text(error).foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(DeskColor.muted)
            Spacer()
            Text(value).font(mono(11))
        }
    }

    private var reference: some View {
        DeskSection("参考波形", "pin") {
            HStack {
                Button("固定 \(desk.primary) 整页") { desk.pinReference() }.disabled(desk.locked)
                if desk.reference != nil {
                    Button("清除") { desk.clearReference() }.disabled(desk.busy)
                }
            }.controlSize(.regular)
            if let ref = desk.reference {
                Text("REF  " + ref.name + "  ·  " + ref.frame.source).lineLimit(2)
                    .font(mono(11)).truncationMode(.middle)
                Toggle("时域叠加并比较", isOn: $desk.showReference)
                if desk.activeReference != nil {
                    integer("最大时移", $desk.referenceLag)
                    if let item = desk.current?.referenceComparison {
                        row("差值有效值", compact(item.rmsDifference, ref.frame.unit))
                        row("相关系数", compact(item.correlation))
                        if desk.referenceLag > 0 {
                            row("最佳相关", compact(item.bestCorrelation))
                            row("参考滞后", item.lagSamples.map { desk.duration($0) } ?? "—")
                        }
                    }
                    if !desk.frame.channels.contains("M") && desk.primary != "M" {
                        Button("本页差值 M = \(desk.primary) − REF") { desk.subtractReference() }.disabled(desk.locked)
                    }
                    DeskHint("虚线与当前主通道按页内点号对齐。比较跟随测量选区，差值通道按整页计算。")
                } else if desk.showReference {
                    DeskHint("参考已保留。请选择点数、单位和采样间隔相同的主通道。")
                }
            } else {
                DeskHint("固定后可切换文件或重新采集，与主通道对照。")
            }
        }
    }

    private var math: some View {
        DeskSection("数学通道 M", "function") {
            Picker("运算", selection: $desk.formula.operation) {
                ForEach(TraceMath.allCases, id: \.self) { op in
                    Text(op.label).tag(op).disabled(op.needsClock && desk.frame.intervalS == nil)
                }
            }
            Picker("输入 X", selection: $desk.formula.primary) {
                ForEach(desk.frame.channels, id: \.self) { Text($0).tag($0) }
            }
            if desk.formula.operation.needsSecond {
                Picker("输入 Y", selection: $desk.formula.secondary) {
                    ForEach(desk.frame.channels, id: \.self) { Text($0).tag($0) }
                }
            }
            if desk.formula.operation == .movingAverage { integer("窗宽", $desk.formula.width) }
            if [.lowPass, .highPass].contains(desk.formula.operation) {
                number("截止频率", $desk.formula.cutoffHz, "Hz")
            }
            HStack {
                Button(desk.appliedMath == nil ? "添加通道" : "更新通道") { desk.apply(desk.formula) }
                    .disabled(desk.formula.operation.needsClock && desk.frame.intervalS == nil)
                Button("移除") { desk.apply(nil) }.disabled(desk.appliedMath == nil)
            }.controlSize(.regular)
            if let active = desk.appliedMath {
                Text("M  ·  " + active.operation.label + "   " + active.primary +
                     (active.operation.needsSecond ? (active.reference == nil ? " / " : " / REF ") + active.secondary : ""))
                    .foregroundStyle(DeskColor.trace("M"))
            }
            DeskHint("对整页逐点计算，再按选区测量。滤波器和积分器在每页起点初始化。")
        }.disabled(desk.locked)
    }
}
