import SwiftUI

struct DeskSignalControls: View {
    @ObservedObject var desk: DeskModel
    private var pwm: Bool { desk.plot == .pwm }
    private var unit: String { desk.page.unit(desk.primary) }
    private var stats: TraceMetrics? { desk.stats[desk.primary] ?? desk.page.metrics[desk.primary] }

    var body: some View {
        DeskSection(pwm ? L("PWM analysis") : L("Signal integrity"), desk.plot.icon) {
            HStack(spacing: 12) {
                Button { desk.showSignalDemo(desk.plot) } label: {
                    Label(pwm ? L("Load PWM example") : L("Load PRBS7 example"), systemImage: "waveform")
                }.controlSize(.regular).disabled(desk.locked)
                Spacer()
                Button(L("Reset settings")) {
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
        Picker(L("Active level"), selection: $desk.pwm.activeLow) {
            Text(L("High")).tag(false)
            Text(L("Low")).tag(true)
        }.pickerStyle(.segmented)
        Toggle(L("Auto threshold and hysteresis"), isOn: Binding(get: { desk.pwm.threshold == nil }, set: { auto in
            desk.pwm.threshold = auto ? nil : mid
            desk.pwm.hysteresis = auto ? nil : band
        }))
        if desk.pwm.threshold != nil {
            number(L("Crossing level"), optional($desk.pwm.threshold, mid), unit)
            number(L("Hysteresis ±"), optional($desk.pwm.hysteresis, band), unit)
        } else if report != nil {
            row(L("Level / hysteresis"), compact(mid, unit) + "  ± " + compact(band, unit))
        }
        DeskDivider()
        HStack {
            Text(L("Cycle limits")).font(.system(size: 12.5, weight: .semibold))
            Spacer()
            Button(L("Set 25%–75%")) {
                desk.pwm.minDutyPercent = 25
                desk.pwm.maxDutyPercent = 75
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        number(L("Min duty"), $desk.pwm.minDutyPercent, "%")
        number(L("Max duty"), $desk.pwm.maxDutyPercent, "%")
        number(L("Min high time"), $desk.pwm.minHighSamples, L("samples"))
        number(L("Min low time"), $desk.pwm.minLowSamples, L("samples"))
        if desk.frame.intervalS != nil {
            Toggle(L("Check frequency error"), isOn: Binding(get: { desk.pwm.nominalHz != nil }, set: { enabled in
                desk.pwm.nominalHz = enabled ? report?.frequencyHz?.mean ?? stats?.frequencyHz ?? 1000 : nil
            }))
            if desk.pwm.nominalHz != nil {
                number(L("Nominal frequency"), optional($desk.pwm.nominalHz, 1000), "Hz")
                number(L("Tolerance ±"), $desk.pwm.tolerancePercent, "%")
            }
        }
        if let report {
            let drift = report.maxCycleToCycleS.map { compact($0, "s") } ?? compact(report.maxCycleToCycleSamples, L("samples"))
            row(L("Max cycle-to-cycle change"), drift)
            row(L("Duty cycle σ"), compact(report.dutyPercent?.sigma, "%"))
        }
        DeskHint(L("Counts complete cycles between consecutive active edges. Click a row below to inspect the waveform."))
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
        Picker(L("Clock"), selection: clockMode) {
            Text(L("Auto")).tag(0)
            if desk.frame.intervalS != nil { Text(L("Bit rate")).tag(1) }
            Text(L("Samples / UI")).tag(2)
        }.pickerStyle(.segmented)
        if desk.integrity.bitRateHz != nil {
            number(L("Bit rate"), optional($desk.integrity.bitRateHz, 25000), "bit/s")
        }
        if desk.integrity.uiSamples != nil {
            number(L("Samples per bit"), optional($desk.integrity.uiSamples, 40), L("samples"))
        }
        if let eye = info?.eye {
            row(L("Samples per bit"), compact(eye.uiSamples, L("samples"), digits: 6))
            row(L("Phase concentration"), compact(eye.phaseConcentration * 100, "%"))
        }
        Toggle(L("Auto high / low levels"), isOn: Binding(get: { desk.integrity.low == nil }, set: { automatic in
            var settings = desk.integrity
            settings.low = automatic ? nil : low
            settings.high = automatic ? nil : high
            desk.integrity = settings
        }))
        if desk.integrity.low != nil {
            number(L("Low"), optional($desk.integrity.low, low), unit)
            number(L("High"), optional($desk.integrity.high, high), unit)
        } else if info != nil {
            row(L("Low / high levels"), compact(low, unit) + " / " + compact(high, unit))
        }
        DeskDivider()
        HStack {
            Text(L("Eye mask")).font(.system(size: 12.5, weight: .semibold))
            Spacer()
            Button(L("Restore 40%")) {
                desk.integrity.maskWidthUI = 0.4
                desk.integrity.maskHeight = 0.4
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        maskSlider(L("Width"), $desk.integrity.maskWidthUI, "UI")
        maskSlider(L("Height"), $desk.integrity.maskHeight, "%")
        if let eye = info?.eye {
            row(L("In mask / measured in window"), "\(eye.maskHits) / \(eye.maskWindowSamples)")
        }
        DeskHint(L("For two-level NRZ. Eye height and width use 3σ estimates. The mask checks measured samples only. Automatic rates may lock to harmonics. For diagnostics only."))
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
