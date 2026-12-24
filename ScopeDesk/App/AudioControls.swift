import SwiftUI

/// Selection order is also WAV channel order. A custom rate changes the
/// clock associated with the extracted samples, never the original capture.
struct PCMControls: View {
    @ObservedObject var desk: DeskModel
    let slots: Int
    let rate: Double
    @State private var selection: [Int]?
    @State private var nominal: Double?
    @State private var editing = false

    private var indices: [Int] { selection ?? (slots <= 8 ? Array(0..<slots) : []) }
    private var selected: Int? { desk.selectedLogicEvent?.fields["slot"].flatMap(Int.init) }
    private var summary: String {
        if indices.isEmpty { return L("Select slots") }
        if indices == Array(0..<slots) { return L("All {0} channels", slots) }
        if indices.count == 1 { return L("Slot {0}", indices[0]) }
        return L("Selected channels · {0}", indices.count)
    }

    var body: some View {
        HStack {
            Button {
                if indices.isEmpty { editing = true } else { extract() }
            } label: { Label(L("Extract PCM → Audio"), systemImage: "waveform") }
                .controlSize(.regular).help(L("Extract continuous samples across the measurement range using the current decoder settings."))
            Spacer()
            Button { editing.toggle() } label: {
                Label(summary, systemImage: "slider.horizontal.3").lineLimit(1)
                    .foregroundStyle(DeskColor.accent)
            }.buttonStyle(.plain).popover(isPresented: $editing, arrowEdge: .leading) { editor }
        }.disabled(desk.locked)
        if let nominal {
            HStack {
                Text(L("Nominal ") + compact(nominal, "Hz", digits: 8)).font(mono(11))
                Spacer()
                Button(L("Use measured rate")) { self.nominal = nil }.disabled(desk.locked)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text(L("PCM slots")).font(.headline)
                Spacer()
                if let selected {
                    Button(L("Only current #{0}", selected)) { selection = [selected] }
                }
                if slots <= 8 { Button(L("Select all")) { selection = nil } }
                Button(L("Clear all")) { selection = [] }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: min(slots, 8)), spacing: 5) {
                ForEach(0..<slots, id: \.self) { index in
                    let chosen = indices.contains(index)
                    Button {
                        selection = chosen ? indices.filter { $0 != index } : indices + [index]
                    } label: {
                        Text(slots == 2 && desk.logic.bus != .tdm ? (index == 0 ? L("Left · 0") : L("Right · 1")) : "\(index)")
                            .font(mono(12, .medium)).frame(maxWidth: .infinity).frame(height: 26)
                            .background(chosen ? DeskColor.accent.opacity(0.15) : DeskColor.raised,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(chosen ? DeskColor.accent : DeskColor.muted)
                    }.buttonStyle(.plain).disabled(!chosen && indices.count >= 8)
                }
            }
            let order = indices.map { String($0) }.joined(separator: " → ")
            DeskHint(indices.isEmpty ? L("Select 1 to 8 slots. Selection order sets WAV channel order.") : L("Output order   ") + order)
            DeskDivider()
            Toggle(L("Use nominal sample rate"), isOn: Binding(get: { nominal != nil },
                                                set: { nominal = $0 ? rate.rounded() : nil }))
            if nominal != nil {
                number(L("Nominal rate"), Binding(get: { nominal ?? rate }, set: { nominal = $0 }), "Hz")
            }
            DeskHint(L("Frame sync measured {0}. The nominal rate must be within ±5%. WAV requires an integer rate. Setting a nominal rate does not resample the data.", compact(rate, "Hz", digits: 8)))
            HStack {
                Button(L("Done")) { editing = false }
                Spacer()
                Button(L("Extract and analyze")) { extract() }.disabled(indices.isEmpty || desk.locked)
                    .buttonStyle(.borderedProminent)
            }.controlSize(.regular)
        }.padding(17).frame(width: 336).tint(DeskColor.accent).preferredColorScheme(.dark)
    }

    private func extract() {
        editing = false
        desk.extractPCM(slotIndices: indices, nominalRateHz: nominal)
    }
}

struct AudioControls: View {
    @ObservedObject var desk: DeskModel
    private var report: AudioReport? { desk.current?.audio }
    private var unit: String { desk.page.unit(desk.primary) }
    private var high: Double { min(20_000, 0.5 / (desk.frame.intervalS ?? 1)) }

    var body: some View {
        DeskSection(L("Audio analysis"), "hifispeaker") {
            if let bus = desk.pcmBus {
                Button { desk.returnToLogic() } label: {
                    Label(L("Back to the {0} bus", bus.title), systemImage: "arrow.uturn.backward")
                }.controlSize(.regular).disabled(desk.locked)
                let info = desk.frame.metadata.details
                let rateType = info["rateSource"] == "nominal" ? L("Nominal rate") : L("Measured frame sync")
                let skipped = info["skippedBoundaryFrames"] ?? "0"
                DeskHint(L("{0} bit · {1} · skipped {2} incomplete boundary frames. The next acquisition reads the original input.", info["wordBits"] ?? "—", rateType, skipped))
            }
            HStack {
                Button { desk.showAudioDemo() } label: {
                    Label(L("1 kHz test tone"), systemImage: "waveform")
                }.controlSize(.regular).disabled(desk.locked)
                Spacer()
                Button(L("Reset settings")) {
                    desk.audio = .init()
                    desk.audioZoom = nil
                    desk.audioHarmonic = nil
                    desk.audioLogarithmic = true
                }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            }
            filters
            if let report {
                ForEach(report.warnings, id: \.self) { text in
                    Label(text, systemImage: "info.circle").font(.system(size: 11.5))
                        .foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
            DeskHint(L("Use a stable tone with at least 64 samples over six cycles. Drag horizontally to zoom and double-click to reset."))
        }
        if let report {
            DeskDivider()
            DeskSection(L("Level and noise · ") + desk.inputLabel(desk.primary), "slider.horizontal.3") {
                levels(report)
                DeskHint(L("THD references the fundamental. THD+N references total in-band RMS. Noise is the in-band residual after removing the fundamental and selected harmonics."))
            }
        }
    }

    @ViewBuilder private var filters: some View {
        Toggle(L("Set fundamental"), isOn: enabled($desk.audio.fundamentalHz, default: report?.fundamentalHz ?? min(high / 2, 1000)))
        if desk.audio.fundamentalHz != nil {
            number(L("Nominal frequency"), value($desk.audio.fundamentalHz), "Hz")
        }
        Toggle(L("Custom analysis band"), isOn: Binding(get: { desk.audio.lowHz != nil || desk.audio.highHz != nil }, set: { custom in
            var settings = desk.audio
            settings.lowHz = custom ? min(20, high / 2) : nil
            settings.highHz = custom ? high : nil
            desk.audio = settings
        }))
        if desk.audio.lowHz != nil || desk.audio.highHz != nil {
            number(L("Lower limit"), value($desk.audio.lowHz), "Hz")
            number(L("Upper limit"), value($desk.audio.highHz), "Hz")
        }
        integer(L("Highest harmonic"), $desk.audio.harmonics, L("order"))
        Picker(L("FFT limit"), selection: $desk.audio.maxFFT) {
            ForEach([1024, 4096, 16384, 65536, 262144, 1048576], id: \.self) { Text(L("{0} samples", $0)).tag($0) }
        }
        Toggle(unit == "FS" ? L("Set peak full scale (default 1 FS)") : L("Set peak full scale · dBFS"),
               isOn: enabled($desk.audio.fullScale, default: 1))
        if desk.audio.fullScale != nil { number(L("Full scale"), value($desk.audio.fullScale), unit) }
    }

    @ViewBuilder private func levels(_ a: AudioReport) -> some View {
        Group {
            row(L("Fundamental RMS"), a.fundamentalRMS, unit)
            if a.unit == "V" { row(L("Fundamental level"), a.dBV, "dBV") }
            if a.fullScale != nil {
                row(L("Relative to full scale"), a.dBFS, "dBFS")
                row(L("At full scale"), a.clippedSamples.map(Double.init), L("samples"))
            }
            row(L("DC"), a.dc, unit)
            row(L("Peak"), a.peak, unit)
            row(L("Total RMS"), a.rms, unit)
            row(L("Crest factor"), a.crestFactor)
        }
        Group {
            row(L("In-band RMS"), a.bandRMS, unit)
            row(L("Harmonics RMS"), a.harmonicRMS, unit)
            row(L("Noise RMS"), a.noiseRMS, unit)
            row(L("Residual RMS"), a.residualRMS, unit)
            row("THD", a.thdDB, "dB")
            row("THD+N", a.thdnDB, "dB")
        }
    }

    private func row(_ title: String, _ n: Double?, _ suffix: String = "") -> some View {
        HStack {
            Text(title).foregroundStyle(DeskColor.muted)
            Spacer()
            Text(compact(n, suffix, digits: 6)).font(mono(11.5)).textSelection(.enabled)
        }
    }

    private func enabled(_ bound: Binding<Double?>, default initial: Double) -> Binding<Bool> {
        Binding(get: { bound.wrappedValue != nil }, set: { bound.wrappedValue = $0 ? initial : nil })
    }

    private func value(_ bound: Binding<Double?>) -> Binding<Double> {
        Binding(get: { bound.wrappedValue ?? 0 }, set: { bound.wrappedValue = $0 })
    }
}
