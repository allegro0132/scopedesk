import SwiftUI

struct DeskSignalControls: View {
    @ObservedObject var desk: DeskModel
    private var pwm: Bool { desk.plot == .pwm }
    private var unit: String { desk.page.unit(desk.primary) }
    private var stats: TraceMetrics? { desk.stats[desk.primary] ?? desk.page.metrics[desk.primary] }

    var body: some View {
        DeskSection(pwm ? "PWM 分析" : "信号完整性", desk.plot.icon) {
            HStack(spacing: 12) {
                Button { desk.showSignalDemo(desk.plot) } label: {
                    Label(pwm ? "载入 PWM 示例" : "载入 PRBS7 示例", systemImage: "waveform")
                }.controlSize(.regular).disabled(desk.locked)
                Spacer()
                Button("重置参数") {
                    if pwm { desk.pwm = .init() } else { desk.integrity = .init() }
                }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            }
            if pwm { pulseControls } else { integrityControls }
            if let warnings = desk.current?.pwm?.warnings ?? desk.current?.integrity?.warnings, !warnings.isEmpty {
                ForEach(warnings, id: \.self) { message in
                    Label(message, systemImage: "info.circle").foregroundStyle(DeskColor.amber)
                        .font(.system(size: 11.5)).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func optional(_ value: Binding<Double?>, _ fallback: Double) -> Binding<Double> {
        Binding(get: { value.wrappedValue ?? fallback }, set: { value.wrappedValue = $0 })
    }

    @ViewBuilder private var pulseControls: some View {
        let report = desk.current?.pwm
        let mid = report?.threshold ?? stats?.midLevel ?? 0
        let band = report?.hysteresis ?? (stats?.peakToPeak ?? 0) * 0.05
        Picker("有效电平", selection: $desk.pwm.activeLow) {
            Text("高电平").tag(false)
            Text("低电平").tag(true)
        }.pickerStyle(.segmented)
        Toggle("自动阈值与迟滞", isOn: Binding(get: { desk.pwm.threshold == nil }, set: { auto in
            desk.pwm.threshold = auto ? nil : mid
            desk.pwm.hysteresis = auto ? nil : band
        }))
        if desk.pwm.threshold != nil {
            number("交越阈值", optional($desk.pwm.threshold, mid), unit)
            number("迟滞 ±", optional($desk.pwm.hysteresis, band), unit)
        } else if report != nil {
            row("阈值 / 迟滞", compact(mid, unit) + "  ± " + compact(band, unit))
        }
        DeskDivider()
        HStack {
            Text("周期限值").font(.system(size: 12.5, weight: .semibold))
            Spacer()
            Button("设置 25%–75%") {
                desk.pwm.minDutyPercent = 25
                desk.pwm.maxDutyPercent = 75
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        number("占空比下限", $desk.pwm.minDutyPercent, "%")
        number("占空比上限", $desk.pwm.maxDutyPercent, "%")
        number("最短高电平", $desk.pwm.minHighSamples, "点")
        number("最短低电平", $desk.pwm.minLowSamples, "点")
        if desk.frame.intervalS != nil {
            Toggle("检查频率偏差", isOn: Binding(get: { desk.pwm.nominalHz != nil }, set: { enabled in
                desk.pwm.nominalHz = enabled ? report?.frequencyHz?.mean ?? stats?.frequencyHz ?? 1000 : nil
            }))
            if desk.pwm.nominalHz != nil {
                number("标称频率", optional($desk.pwm.nominalHz, 1000), "Hz")
                number("允许偏差 ±", $desk.pwm.tolerancePercent, "%")
            }
        }
        if let report {
            let drift = report.maxCycleToCycleS.map { compact($0, "s") } ?? compact(report.maxCycleToCycleSamples, "点")
            row("相邻周期最大变化", drift)
            row("占空比 σ", compact(report.dutyPercent?.sigma, "%"))
        }
        DeskHint("统计相邻两个有效沿之间的完整周期。点击下方表格可回到时域查看波形。")
    }

    private var clockMode: Binding<Int> {
        Binding(get: {
            desk.integrity.bitRateHz != nil ? 1 : desk.integrity.uiSamples != nil ? 2 : 0
        }, set: { mode in
            let eye = desk.current?.integrity?.eye
            var settings = desk.integrity
            settings.bitRateHz = mode == 1 ? (eye?.bitRateHz ?? 1 / (desk.frame.intervalS ?? 1) / 40) : nil
            settings.uiSamples = mode == 2 ? (eye?.uiSamples ?? 40) : nil
            desk.integrity = settings
        })
    }

    @ViewBuilder private var integrityControls: some View {
        let info = desk.current?.integrity
        let low = info?.levels.low ?? stats?.minimum ?? 0
        let high = info?.levels.high ?? stats?.maximum ?? 1
        Picker("时钟", selection: clockMode) {
            Text("自动").tag(0)
            if desk.frame.intervalS != nil { Text("码率").tag(1) }
            Text("点 / UI").tag(2)
        }.pickerStyle(.segmented)
        if desk.integrity.bitRateHz != nil {
            number("码率", optional($desk.integrity.bitRateHz, 25000), "bit/s")
        }
        if desk.integrity.uiSamples != nil {
            number("每位点数", optional($desk.integrity.uiSamples, 40), "点")
        }
        if let eye = info?.eye {
            row("每位点数", compact(eye.uiSamples, "点", digits: 6))
            row("相位集中度", compact(eye.phaseConcentration * 100, "%"))
        }
        Toggle("自动估计高低电平", isOn: Binding(get: { desk.integrity.low == nil }, set: { automatic in
            var settings = desk.integrity
            settings.low = automatic ? nil : low
            settings.high = automatic ? nil : high
            desk.integrity = settings
        }))
        if desk.integrity.low != nil {
            number("低电平", optional($desk.integrity.low, low), unit)
            number("高电平", optional($desk.integrity.high, high), unit)
        } else if info != nil {
            row("低 / 高电平", compact(low, unit) + " / " + compact(high, unit))
        }
        DeskDivider()
        HStack {
            Text("眼图掩模").font(.system(size: 12.5, weight: .semibold))
            Spacer()
            Button("恢复 40%") {
                desk.integrity.maskWidthUI = 0.4
                desk.integrity.maskHeight = 0.4
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        maskSlider("宽度", $desk.integrity.maskWidthUI, "UI")
        maskSlider("高度", $desk.integrity.maskHeight, "%")
        if let eye = info?.eye {
            row("掩模内 / 窗口实测点", "\(eye.maskHits) / \(eye.maskWindowSamples)")
        }
        DeskHint("适用于双电平 NRZ。眼高与眼宽按 3σ 估计，掩模只检查实测点。自动码率可能存在倍频歧义，结果仅供诊断。")
    }

    private func maskSlider(_ name: String, _ value: Binding<Double>, _ unit: String) -> some View {
        HStack(spacing: 12) {
            Text(name)
            Slider(value: value, in: 0.01...1, step: 0.01)
            Text(unit == "%" ? String(format: "%.0f %%", value.wrappedValue * 100) :
                String(format: "%.2f UI", value.wrappedValue)).font(mono(11.5)).frame(width: 60, alignment: .trailing)
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(DeskColor.muted)
            Spacer(minLength: 4)
            Text(value).font(mono(11.5)).textSelection(.enabled)
        }.lineLimit(1).minimumScaleFactor(0.8)
    }
}
