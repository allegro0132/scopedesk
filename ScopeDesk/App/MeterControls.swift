import SwiftUI

extension DMMMode {
    var label: String {
        switch self {
        case .dc: return "直流均值"
        case .ac: return "交流真有效值"
        case .rms: return "AC+DC 真有效值"
        case .peakToPeak: return "峰峰值"
        case .currentDC: return "直流电流"
        case .currentAC: return "交流电流"
        case .currentRMS: return "AC+DC 电流"
        case .resistance: return "电阻"
        case .continuity: return "通断"
        case .diode: return "二极管压降"
        case .dBV: return "交流电平 dBV"
        case .dBm: return "交流功率 dBm"
        }
    }
}

extension CounterMode {
    var label: String {
        switch self {
        case .frequency: return "频率"
        case .period: return "周期"
        case .totalize: return "边沿计数"
        case .duty: return "正占空比"
        case .positiveWidth: return "正脉宽"
        case .negativeWidth: return "负脉宽"
        case .rpm: return "转速"
        case .deviation: return "频率偏差"
        case .ratio: return "频率比 A / B"
        case .interval: return "时间间隔 A → B"
        }
    }
}

extension MeterStatus {
    var label: String {
        switch self {
        case .ok: return "正常"
        case .overload: return "超量程"
        case .above: return "超过上限"
        case .below: return "低于下限"
        case .zeroAC: return "交流分量为零"
        case .negativeDrop: return "负压降或过度补偿"
        case .noSignal: return "无有效边沿"
        case .insufficient: return "周期不足"
        case .noReference: return "无参考边沿"
        case .outOfRange: return "数值越界"
        }
    }
}

struct MeterControls: View {
    @ObservedObject var desk: DeskModel
    private var meter: Bool { desk.plot == .dmm }
    private var sampleUnit: String { desk.page.unit(desk.primary) }
    private var options: Binding<MeterGate> { meter ? $desk.dmm.gate : $desk.counter.gate }
    private var plan: MeterPlan? { desk.displayedMeter?.dmm?.series.plan ?? desk.displayedMeter?.counter?.series.plan }
    private var held: Bool { desk.heldMeter != nil }

    var body: some View {
        DeskSection(meter ? "数字万用表" : "频率计数器", desk.plot.icon) {
            HStack {
                Button { desk.showMeterDemo(desk.plot) } label: {
                    Label(meter ? "电源纹波示例" : "扫频示例", systemImage: "waveform")
                }.controlSize(.regular).disabled(desk.locked)
                Spacer()
                Button("重置参数") {
                    if meter { desk.dmm = .init() } else { desk.counter = .init() }
                    desk.showMeterHistory = false
                    desk.resetMeterLog()
                }.buttonStyle(.plain).foregroundStyle(DeskColor.accent).disabled(held)
            }
            if let hold = desk.heldMeter {
                DeskHint("HOLD 保持第 \(hold.serial) 帧的读数和手动导出范围。运行和实时共享仍可更新。")
            }
            Group {
                if meter { multimeter } else { counter }
                DeskDivider()
                aperture
                DeskDivider()
                if meter { limits } else { extraCounter }
            }.disabled(held)
            if let messages = desk.displayedMeter?.dmm?.warnings ?? desk.displayedMeter?.counter?.warnings {
                ForEach(messages, id: \.self) { msg in
                    Label(msg, systemImage: "info.circle").font(.system(size: 11.5))
                        .foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func optional<T>(_ binding: Binding<T?>, _ fallback: T) -> Binding<T> {
        Binding(get: { binding.wrappedValue ?? fallback }, set: { binding.wrappedValue = $0 })
    }

    private func enabled(_ binding: Binding<Double?>, _ fallback: Double) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue != nil }, set: { binding.wrappedValue = $0 ? fallback : nil })
    }

    @ViewBuilder private var aperture: some View {
        let gate = options.wrappedValue
        let select = Binding<Int>(get: { gate.samples != nil ? 1 : gate.seconds != nil ? 2 : 0 }, set: { choice in
            let maximum = max(1, desk.gateRange.count - (meter ? 0 : 1))
            let width = min(maximum, max(1, maximum / (meter ? 32 : 4)))
            if choice == 2, let dt = desk.frame.intervalS { options.wrappedValue = .init(seconds: dt * Double(width)) }
            else { options.wrappedValue = .init(samples: choice == 1 ? width : nil) }
        })
        Picker(meter ? "积分窗口" : "闸门", selection: select) {
            Text("选区").tag(0)
            Text("点数").tag(1)
            if desk.frame.intervalS != nil { Text("时间").tag(2) }
        }.pickerStyle(.segmented)
        if gate.samples != nil {
            integer(meter ? "每窗样点数" : "采样间隔数", optional(options.samples, 1), meter ? "点" : "个")
        } else if gate.seconds != nil {
            number(meter ? "积分时间" : "闸门时间", Binding(get: { (options.wrappedValue.seconds ?? 0) * 1000 },
                   set: { options.wrappedValue = .init(seconds: $0 / 1000) }), "ms")
            HStack(spacing: 12) {
                ForEach(meter ? [0.001, 1.0/60, 0.02, 0.1] : [0.001, 0.01, 0.1, 1], id: \.self) { seconds in
                    Button(compact(seconds, "s")) { options.wrappedValue = .init(seconds: seconds) }
                }
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        if let plan {
            let length = plan.durationS.map { " · " + compact($0, "s", digits: 6) } ?? ""
            LabeledContent("每窗", value: "\(plan.width)\(meter ? " 点" : " 个间隔")" + length)
                .font(.system(size: 11.5)).foregroundStyle(DeskColor.muted)
        }
        DeskHint(meter ? "对完整窗口逐个测量，主读数取最后一窗。" : "相邻闸门共享一个边界样点。交越落在右边界时计入当前闸门。")
    }

    @ViewBuilder private var multimeter: some View {
        let mode = desk.dmm.mode
        Picker("测量", selection: Binding(get: { desk.dmm.mode }, set: desk.setDMMMode)) {
            ForEach(DMMMode.allCases, id: \.self) { item in
                Text(item.label).tag(item).disabled(item.needsVolts && sampleUnit != "V")
            }
        }
        if mode.current {
            number("分流电阻", optional($desk.dmm.shuntOhms, 0), "Ω")
        } else if mode.excitation {
            number("外部恒流", optional($desk.dmm.testCurrentA, 0), "A")
            if mode.resistive { number("引线电阻", optional($desk.dmm.leadOhms, 0), "Ω") }
            if mode == .continuity { number("通断上限", optional($desk.dmm.continuityOhms, 50), "Ω") }
        } else if mode == .dBm {
            number("负载阻抗", optional($desk.dmm.loadOhms, 0), "Ω")
        }
        if mode.needsVolts && !mode.decibels {
            DeskHint("按已有电压记录和指定参数换算。设备不会施加测试电流。")
        }
    }

    @ViewBuilder private var limits: some View {
        let unit = desk.dmm.outputUnit(input: sampleUnit)
        let reading = desk.current?.dmm?.series.latest
        let reference = reading?.absolute ?? 0
        Toggle("自动显示量程", isOn: Binding(get: { desk.dmm.fullScale == nil }, set: {
            desk.dmm.fullScale = $0 ? nil : max(abs(reading?.value ?? 0), 1)
        }))
        if desk.dmm.fullScale != nil { number("显示满度 ±", optional($desk.dmm.fullScale, 1), unit) }
        Toggle("相对测量 REL", isOn: enabled($desk.dmm.relative, reference))
        if desk.dmm.relative != nil {
            number("相对基准", optional($desk.dmm.relative, 0), desk.dmm.mode.decibels ? desk.dmm.mode.rawValue : unit)
        }
        HStack(spacing: 20) {
            Toggle("检查下限", isOn: enabled($desk.dmm.lowerLimit, min(reading?.value ?? 0, desk.dmm.upperLimit ?? .infinity)))
            Toggle("检查上限", isOn: enabled($desk.dmm.upperLimit, max(reading?.value ?? 0, desk.dmm.lowerLimit ?? -.infinity)))
        }
        if desk.dmm.lowerLimit != nil { number("下限", optional($desk.dmm.lowerLimit, 0), unit) }
        if desk.dmm.upperLimit != nil { number("上限", optional($desk.dmm.upperLimit, 1), unit) }
        DeskHint("量程仅控制读数显示。REL 先减去基准，再判定量程与限值。")
    }

    private func edge(_ title: String, _ binding: Binding<Bool>) -> some View {
        Picker(title, selection: binding) {
            Text("上升沿").tag(false)
            Text("下降沿").tag(true)
        }.pickerStyle(.segmented)
    }

    @ViewBuilder private func threshold(_ value: Binding<Double?>, _ band: Binding<Double?>,
                                        _ measured: CounterLevel?, _ unit: String) -> some View {
        let center = measured?.threshold ?? 0
        let width = measured?.hysteresis ?? 0
        Toggle("自动阈值与迟滞", isOn: Binding(get: { value.wrappedValue == nil }, set: { auto in
            value.wrappedValue = auto ? nil : center
            band.wrappedValue = auto ? nil : width
        }))
        if value.wrappedValue != nil {
            number("交越阈值", optional(value, center), unit)
            number("迟滞 ±", optional(band, width), unit)
        } else if measured != nil {
            LabeledContent("阈值 / 迟滞", value: compact(center, unit) + " ± " + compact(width, unit))
                .foregroundStyle(DeskColor.muted).font(.system(size: 11.5))
        }
    }

    @ViewBuilder private var counter: some View {
        let mode = desk.counter.mode
        let report = desk.displayedMeter?.counter
        Picker("测量", selection: Binding(get: { desk.counter.mode }, set: desk.setCounterMode)) {
            ForEach(CounterMode.allCases, id: \.self) { item in
                Text(item.label).tag(item)
                    .disabled(item.needsClock && desk.frame.intervalS == nil || item.paired && desk.channels.count < 2)
            }
        }
        if mode.usesRate {
            Picker("方法", selection: $desk.counter.method) {
                Text("倒数测频").tag(CounterMethod.reciprocal)
                Text("直接计数").tag(CounterMethod.direct)
            }.pickerStyle(.segmented)
        }
        edge("A · " + desk.primary, $desk.counter.falling)
        threshold($desk.counter.threshold, $desk.counter.hysteresis, report?.level, sampleUnit)
        if mode.paired {
            Picker("B 通道", selection: optional($desk.counter.other, desk.secondary)) {
                ForEach(desk.channels.filter { $0 != desk.primary }, id: \.self) { Text($0).tag($0) }
            }
            edge("B 边沿", $desk.counter.otherFalling)
            threshold($desk.counter.otherThreshold, $desk.counter.otherHysteresis, report?.otherLevel,
                      desk.page.unit(desk.counter.other ?? desk.secondary))
        }
        if mode == .rpm { integer("每转脉冲数", optional($desk.counter.pulsesPerRevolution, 1), "个") }
    }

    @ViewBuilder private var extraCounter: some View {
        number("最小脉宽", $desk.counter.minimumPulseSamples, "点")
        if desk.frame.intervalS != nil {
            if desk.counter.mode == .frequency {
                let rate = desk.displayedMeter?.counter?.series.latest?.frequencyHz ?? 1000
                Toggle("检查标称频率", isOn: Binding(get: { desk.counter.nominalHz != nil }, set: { active in
                    desk.counter.nominalHz = active ? rate : nil
                    desk.counter.tolerancePPM = active ? 100 : nil
                }))
            }
            if desk.counter.mode == .deviation || desk.counter.nominalHz != nil {
                number("标称频率", optional($desk.counter.nominalHz, 0), "Hz")
                Toggle("检查频偏", isOn: enabled($desk.counter.tolerancePPM, 100))
                if desk.counter.tolerancePPM != nil {
                    number("允许偏差 ±", optional($desk.counter.tolerancePPM, 100), "ppm")
                }
            }
        }
        if let report = desk.displayedMeter?.counter {
            if let step = report.directStepHz { LabeledContent("直接计数步长", value: compact(step, "Hz")) }
            if report.rejectedPulses > 0 { LabeledContent("滤除短脉冲", value: String(report.rejectedPulses)) }
        }
    }
}
