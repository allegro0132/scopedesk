import SwiftUI

extension DMMMode {
    var label: String {
        switch self {
        case .dc: return L("DC mean")
        case .ac: return L("AC true RMS")
        case .rms: return L("AC+DC true RMS")
        case .peakToPeak: return L("Pk-pk")
        case .currentDC: return L("DC current")
        case .currentAC: return L("AC current")
        case .currentRMS: return L("AC+DC current")
        case .resistance: return L("Resistance")
        case .continuity: return L("Continuity")
        case .diode: return L("Diode drop")
        case .dBV: return L("AC level (dBV)")
        case .dBm: return L("AC power (dBm)")
        }
    }
}

extension CounterMode {
    var label: String {
        switch self {
        case .frequency: return L("Frequency")
        case .period: return L("Period")
        case .totalize: return L("Edge count")
        case .duty: return L("Positive duty")
        case .positiveWidth: return L("Positive width")
        case .negativeWidth: return L("Negative width")
        case .rpm: return L("Speed (RPM)")
        case .deviation: return L("Frequency deviation")
        case .ratio: return L("Frequency ratio A / B")
        case .interval: return L("Time interval A → B")
        }
    }
}

extension MeterStatus {
    var label: String {
        switch self {
        case .ok: return L("Normal")
        case .overload: return L("Overrange")
        case .above: return L("Above limit")
        case .below: return L("Below limit")
        case .zeroAC: return L("Zero AC component")
        case .negativeDrop: return L("Negative drop or excess compensation")
        case .noSignal: return L("No valid edges")
        case .insufficient: return L("Too few periods")
        case .noReference: return L("No reference edge")
        case .outOfRange: return L("Out of bounds")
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
        DeskSection(meter ? L("Digital multimeter") : L("Frequency counter"), desk.plot.icon) {
            HStack {
                Button { desk.showMeterDemo(desk.plot) } label: {
                    Label(meter ? L("Supply ripple demo") : L("Sweep demo"), systemImage: "waveform")
                }.controlSize(.regular).disabled(desk.locked)
                Spacer()
                Button(L("Reset settings")) {
                    if meter { desk.dmm = .init() } else { desk.counter = .init() }
                    desk.showMeterHistory = false
                    desk.resetMeterLog()
                }.buttonStyle(.plain).foregroundStyle(DeskColor.accent).disabled(held)
            }
            if let hold = desk.heldMeter {
                DeskHint(L("HOLD keeps the reading and manual export range from frame {0}. Run and live sharing continue.", hold.serial))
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
        Picker(meter ? L("Integration window") : L("Gate"), selection: select) {
            Text(L("Selection")).tag(0)
            Text(L("Samples")).tag(1)
            if desk.frame.intervalS != nil { Text(L("Duration")).tag(2) }
        }.pickerStyle(.segmented)
        if gate.samples != nil {
            integer(meter ? L("Samples per window") : L("Sample intervals"), optional(options.samples, 1), meter ? L("samples") : L("count"))
        } else if gate.seconds != nil {
            number(meter ? L("Integration time") : L("Gate time"), Binding(get: { (options.wrappedValue.seconds ?? 0) * 1000 },
                   set: { options.wrappedValue = .init(seconds: $0 / 1000) }), "ms")
            HStack(spacing: 12) {
                ForEach(meter ? [0.001, 1.0/60, 0.02, 0.1] : [0.001, 0.01, 0.1, 1], id: \.self) { seconds in
                    Button(compact(seconds, "s")) { options.wrappedValue = .init(seconds: seconds) }
                }
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        if let plan {
            let length = plan.durationS.map { " · " + compact($0, "s", digits: 6) } ?? ""
            LabeledContent(L("Per window"), value: "\(plan.width)\(meter ? L(" samples") : L(" intervals"))" + length)
                .font(.system(size: 11.5)).foregroundStyle(DeskColor.muted)
        }
        DeskHint(meter ? L("Each complete window is measured. The last window supplies the main reading.") : L("Adjacent gates share a boundary sample. A crossing on the right boundary counts in the current gate."))
    }

    @ViewBuilder private var multimeter: some View {
        let mode = desk.dmm.mode
        Picker(L("Measurement"), selection: Binding(get: { desk.dmm.mode }, set: desk.setDMMMode)) {
            ForEach(DMMMode.allCases, id: \.self) { item in
                Text(item.label).tag(item).disabled(item.needsVolts && sampleUnit != "V")
            }
        }
        if mode.current {
            number(L("Shunt resistance"), optional($desk.dmm.shuntOhms, 0), "Ω")
        } else if mode.excitation {
            number(L("External current"), optional($desk.dmm.testCurrentA, 0), "A")
            if mode.resistive { number(L("Lead resistance"), optional($desk.dmm.leadOhms, 0), "Ω") }
            if mode == .continuity { number(L("Continuity limit"), optional($desk.dmm.continuityOhms, 50), "Ω") }
        } else if mode == .dBm {
            number(L("Load impedance"), optional($desk.dmm.loadOhms, 0), "Ω")
        }
        if mode.needsVolts && !mode.decibels {
            DeskHint(L("Calculations use recorded voltages and the values above. The device supplies no test current."))
        }
    }

    @ViewBuilder private var limits: some View {
        let unit = desk.dmm.outputUnit(input: sampleUnit)
        let reading = desk.current?.dmm?.series.latest
        let reference = reading?.absolute ?? 0
        Toggle(L("Auto display range"), isOn: Binding(get: { desk.dmm.fullScale == nil }, set: {
            desk.dmm.fullScale = $0 ? nil : max(abs(reading?.value ?? 0), 1)
        }))
        if desk.dmm.fullScale != nil { number(L("Full scale ±"), optional($desk.dmm.fullScale, 1), unit) }
        Toggle(L("Relative (REL)"), isOn: enabled($desk.dmm.relative, reference))
        if desk.dmm.relative != nil {
            number(L("Reference"), optional($desk.dmm.relative, 0), desk.dmm.mode.decibels ? desk.dmm.mode.rawValue : unit)
        }
        HStack(spacing: 20) {
            Toggle(L("Check lower limit"), isOn: enabled($desk.dmm.lowerLimit, min(reading?.value ?? 0, desk.dmm.upperLimit ?? .infinity)))
            Toggle(L("Check upper limit"), isOn: enabled($desk.dmm.upperLimit, max(reading?.value ?? 0, desk.dmm.lowerLimit ?? -.infinity)))
        }
        if desk.dmm.lowerLimit != nil { number(L("Lower limit"), optional($desk.dmm.lowerLimit, 0), unit) }
        if desk.dmm.upperLimit != nil { number(L("Upper limit"), optional($desk.dmm.upperLimit, 1), unit) }
        DeskHint(L("Range affects only the displayed reading. REL subtracts the reference before range and limit checks."))
    }

    private func edge(_ title: String, _ binding: Binding<Bool>) -> some View {
        Picker(title, selection: binding) {
            Text(L("Rising edge")).tag(false)
            Text(L("Falling edge")).tag(true)
        }.pickerStyle(.segmented)
    }

    @ViewBuilder private func threshold(_ value: Binding<Double?>, _ band: Binding<Double?>,
                                        _ measured: CounterLevel?, _ unit: String) -> some View {
        let center = measured?.threshold ?? 0
        let width = measured?.hysteresis ?? 0
        Toggle(L("Auto threshold and hysteresis"), isOn: Binding(get: { value.wrappedValue == nil }, set: { auto in
            value.wrappedValue = auto ? nil : center
            band.wrappedValue = auto ? nil : width
        }))
        if value.wrappedValue != nil {
            number(L("Crossing level"), optional(value, center), unit)
            number(L("Hysteresis ±"), optional(band, width), unit)
        } else if measured != nil {
            LabeledContent(L("Level / hysteresis"), value: compact(center, unit) + " ± " + compact(width, unit))
                .foregroundStyle(DeskColor.muted).font(.system(size: 11.5))
        }
    }

    @ViewBuilder private var counter: some View {
        let mode = desk.counter.mode
        let report = desk.displayedMeter?.counter
        Picker(L("Measurement"), selection: Binding(get: { desk.counter.mode }, set: desk.setCounterMode)) {
            ForEach(CounterMode.allCases, id: \.self) { item in
                Text(item.label).tag(item)
                    .disabled(item.needsClock && desk.frame.intervalS == nil || item.paired && desk.channels.count < 2)
            }
        }
        if mode.usesRate {
            Picker(L("Method"), selection: $desk.counter.method) {
                Text(L("Reciprocal")).tag(CounterMethod.reciprocal)
                Text(L("Direct count")).tag(CounterMethod.direct)
            }.pickerStyle(.segmented)
        }
        edge("A · " + desk.inputLabel(desk.primary), $desk.counter.falling)
        threshold($desk.counter.threshold, $desk.counter.hysteresis, report?.level, sampleUnit)
        if mode.paired {
            Picker(L("Channel B"), selection: optional($desk.counter.other, desk.secondary)) {
                ForEach(desk.channels.filter { $0 != desk.primary }, id: \.self) { Text(desk.inputLabel($0,detailed:true)).tag($0) }
            }
            edge(L("B edge"), $desk.counter.otherFalling)
            threshold($desk.counter.otherThreshold, $desk.counter.otherHysteresis, report?.otherLevel,
                      desk.page.unit(desk.counter.other ?? desk.secondary))
        }
        if mode == .rpm { integer(L("Pulses per rev"), optional($desk.counter.pulsesPerRevolution, 1), L("count")) }
    }

    @ViewBuilder private var extraCounter: some View {
        number(L("Pulse filter"), $desk.counter.minimumPulseSamples, L("samples"))
        if desk.frame.intervalS != nil {
            if desk.counter.mode == .frequency {
                let rate = desk.displayedMeter?.counter?.series.latest?.frequencyHz ?? 1000
                Toggle(L("Use nominal frequency"), isOn: Binding(get: { desk.counter.nominalHz != nil }, set: { active in
                    desk.counter.nominalHz = active ? rate : nil
                    desk.counter.tolerancePPM = active ? 100 : nil
                }))
            }
            if desk.counter.mode == .deviation || desk.counter.nominalHz != nil {
                number(L("Nominal frequency"), optional($desk.counter.nominalHz, 0), "Hz")
                Toggle(L("Check deviation"), isOn: enabled($desk.counter.tolerancePPM, 100))
                if desk.counter.tolerancePPM != nil {
                    number(L("Tolerance ±"), optional($desk.counter.tolerancePPM, 100), "ppm")
                }
            }
        }
        if let report = desk.displayedMeter?.counter {
            if let step = report.directStepHz { LabeledContent(L("Direct count step"), value: compact(step, "Hz")) }
            if report.rejectedPulses > 0 { LabeledContent(L("Reject short pulses"), value: String(report.rejectedPulses)) }
        }
    }
}
