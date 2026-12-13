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
        if indices.isEmpty { return "选取时隙" }
        if indices == Array(0..<slots) { return "全部 \(slots) 路" }
        if indices.count == 1 { return "时隙 \(indices[0])" }
        return "已选 \(indices.count) 路"
    }

    var body: some View {
        HStack {
            Button {
                if indices.isEmpty { editing = true } else { extract() }
            } label: { Label("提取 PCM → 音频", systemImage: "waveform") }
                .controlSize(.regular).help("按当前解码参数提取整个测量范围内的连续样本")
            Spacer()
            Button { editing.toggle() } label: {
                Label(summary, systemImage: "slider.horizontal.3").lineLimit(1)
                    .foregroundStyle(DeskColor.accent)
            }.buttonStyle(.plain).popover(isPresented: $editing, arrowEdge: .leading) { editor }
        }.disabled(desk.locked)
        if let nominal {
            HStack {
                Text("标称值 " + compact(nominal, "Hz", digits: 8)).font(mono(11))
                Spacer()
                Button("恢复实测") { self.nominal = nil }.disabled(desk.locked)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("PCM 时隙").font(.headline)
                Spacer()
                if let selected {
                    Button("仅当前 #\(selected)") { selection = [selected] }
                }
                if slots <= 8 { Button("全选") { selection = nil } }
                Button("清空") { selection = [] }
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 5), count: min(slots, 8)), spacing: 5) {
                ForEach(0..<slots, id: \.self) { index in
                    let chosen = indices.contains(index)
                    Button {
                        selection = chosen ? indices.filter { $0 != index } : indices + [index]
                    } label: {
                        Text(slots == 2 && desk.logic.bus != .tdm ? (index == 0 ? "左 · 0" : "右 · 1") : "\(index)")
                            .font(mono(12, .medium)).frame(maxWidth: .infinity).frame(height: 26)
                            .background(chosen ? DeskColor.accent.opacity(0.15) : DeskColor.raised,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .foregroundStyle(chosen ? DeskColor.accent : DeskColor.muted)
                    }.buttonStyle(.plain).disabled(!chosen && indices.count >= 8)
                }
            }
            let order = indices.map { String($0) }.joined(separator: " → ")
            DeskHint(indices.isEmpty ? "选择 1 至 8 个时隙，点击顺序即 WAV 输出顺序。" : "输出顺序  " + order)
            DeskDivider()
            Toggle("指定标称采样率", isOn: Binding(get: { nominal != nil },
                                                set: { nominal = $0 ? rate.rounded() : nil }))
            if nominal != nil {
                number("标称采样率", Binding(get: { nominal ?? rate }, set: { nominal = $0 }), "Hz")
            }
            DeskHint("帧同步测得 \(compact(rate, "Hz", digits: 8))。标称值须在 ±5% 内。WAV 需要整数采样率，设置标称值不会重采样。")
            HStack {
                Button("完成") { editing = false }
                Spacer()
                Button("提取并分析") { extract() }.disabled(indices.isEmpty || desk.locked)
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
        DeskSection("音频分析", "hifispeaker") {
            if let bus = desk.pcmBus {
                Button { desk.returnToLogic() } label: {
                    Label("返回 " + bus.title + " 原始总线", systemImage: "arrow.uturn.backward")
                }.controlSize(.regular).disabled(desk.locked)
                let info = desk.frame.metadata.details
                let rateType = info["rateSource"] == "nominal" ? "标称采样率" : "帧同步实测"
                let skipped = info["skippedBoundaryFrames"] ?? "0"
                DeskHint("\(info["wordBits"] ?? "—") bit · \(rateType) · 略过 \(skipped) 个不完整边界帧。再次采集会读取原始输入。")
            }
            HStack {
                Button { desk.showAudioDemo() } label: {
                    Label("1 kHz 测试音", systemImage: "waveform")
                }.controlSize(.regular).disabled(desk.locked)
                Spacer()
                Button("重置参数") {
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
            DeskHint("请使用稳定单音，至少 64 点且覆盖 6 个周期。横向拖动可放大频谱，双击复位。")
        }
        if let report {
            DeskDivider()
            DeskSection("电平与噪声 · " + desk.primary, "slider.horizontal.3") {
                levels(report)
                DeskHint("THD 以基波为参考，THD+N 以带内总有效值为参考。噪声为去除基波及所选谐波后的带内残余。")
            }
        }
    }

    @ViewBuilder private var filters: some View {
        Toggle("指定基波", isOn: enabled($desk.audio.fundamentalHz, default: report?.fundamentalHz ?? min(high / 2, 1000)))
        if desk.audio.fundamentalHz != nil {
            number("标称频率", value($desk.audio.fundamentalHz), "Hz")
        }
        Toggle("自定分析频带", isOn: Binding(get: { desk.audio.lowHz != nil || desk.audio.highHz != nil }, set: { custom in
            var settings = desk.audio
            settings.lowHz = custom ? min(20, high / 2) : nil
            settings.highHz = custom ? high : nil
            desk.audio = settings
        }))
        if desk.audio.lowHz != nil || desk.audio.highHz != nil {
            number("下限", value($desk.audio.lowHz), "Hz")
            number("上限", value($desk.audio.highHz), "Hz")
        }
        integer("最高谐波", $desk.audio.harmonics, "次")
        Picker("FFT 上限", selection: $desk.audio.maxFFT) {
            ForEach([1024, 4096, 16384, 65536, 262144, 1048576], id: \.self) { Text("\($0) 点").tag($0) }
        }
        Toggle(unit == "FS" ? "自定满量程峰值（默认 1 FS）" : "指定满量程峰值 · dBFS",
               isOn: enabled($desk.audio.fullScale, default: 1))
        if desk.audio.fullScale != nil { number("满量程", value($desk.audio.fullScale), unit) }
    }

    @ViewBuilder private func levels(_ a: AudioReport) -> some View {
        Group {
            row("基波 RMS", a.fundamentalRMS, unit)
            if a.unit == "V" { row("基波电平", a.dBV, "dBV") }
            if a.fullScale != nil {
                row("相对满量程", a.dBFS, "dBFS")
                row("达到满量程", a.clippedSamples.map(Double.init), "点")
            }
            row("直流", a.dc, unit)
            row("峰值", a.peak, unit)
            row("总 RMS", a.rms, unit)
            row("峰值因数", a.crestFactor)
        }
        Group {
            row("带内 RMS", a.bandRMS, unit)
            row("谐波 RMS", a.harmonicRMS, unit)
            row("噪声 RMS", a.noiseRMS, unit)
            row("残余 RMS", a.residualRMS, unit)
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
