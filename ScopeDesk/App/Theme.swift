import SwiftUI

enum DeskColor {
    static let background = Color(red: 0.052, green: 0.063, blue: 0.082)
    static let panel = Color(red: 0.084, green: 0.098, blue: 0.125)
    static let well = Color(red: 0.035, green: 0.046, blue: 0.061)
    static let raised = Color.white.opacity(0.06)
    static let line = Color.white.opacity(0.105)
    static let ink = Color(red: 0.91, green: 0.935, blue: 0.975)
    static let muted = Color(red: 0.61, green: 0.66, blue: 0.73)
    static let accent = Color(red: 0.31, green: 0.87, blue: 0.76)
    static let blue = Color(red: 0.43, green: 0.70, blue: 1)
    static let amber = Color(red: 1, green: 0.66, blue: 0.32)
    static let holdMean = Color(red: 0.80, green: 0.65, blue: 1)
    static func trace(_ name: String) -> Color {
        if ScopeFrame.jointStreamDivisor(for:[name]) != nil {
            return trace(String(name.prefix(1))+(name.contains("Pair02D") ? "0":"1"))
        }
        let streamPair = name.hasPrefix("Pair02D") || name.hasPrefix("Pair13D")
        let key = streamPair && ScopeFrame.streamPairDivisor(for:[name]) != nil
            ? (name.hasPrefix("Pair02D") ? "A0":"A1"):name
        switch key {
        case "A0", "L0", "AL0", "Pair01", "APair01", "PCM0": return Color(red: 1, green: 0.82, blue: 0.30)
        case "A1", "L1", "AL1", "Pair23", "APair23", "PCM1": return Color(red: 0.23, green: 0.79, blue: 1)
        case "B0", "L2", "AL2", "BPair01", "PCM2": return Color(red: 0.96, green: 0.54, blue: 0.83)
        case "B1", "L3", "AL3", "BPair23", "PCM3": return Color(red: 0.45, green: 0.87, blue: 0.53)
        case "BL0", "PCM4": return Color(red: 1, green: 0.52, blue: 0.35)
        case "BL1", "PCM5": return Color(red: 0.86, green: 0.68, blue: 0.98)
        case "PCM6": return accent
        case "BL2": return Color(red: 1, green: 0.87, blue: 0.74)
        case "BL3", "PCM7": return Color(red: 0.60, green: 0.66, blue: 1)
        case "M": return Color(red: 0.70, green: 0.60, blue: 1)
        case "I": return accent
        case "Q": return blue
        default:
            if name.hasPrefix("PCM"), let slot = Int(name.dropFirst(3)), (8...31).contains(slot) {
                // Spread adjacent TDM slots around the hue wheel. Nonconsecutive
                // groups such as [0, 8, 16, 24] also need distinct traces.
                return Color(hue: (Double(slot) * 0.61803399).truncatingRemainder(dividingBy: 1),
                             saturation: 0.52, brightness: 0.98)
            }
            return accent
        }
    }
}

extension FFTWindow {
    var windowTitle: String {
        switch self {
        case .rectangular: return L("Rectangular")
        case .hann: return L("Hann")
        case .hamming: return L("Hamming")
        case .blackman: return L("Blackman")
        }
    }
}

func mono(_ size: CGFloat = 12, _ weight: Font.Weight = .regular) -> Font {
    .system(size: size, weight: weight, design: .monospaced)
}

extension TriggerScale {
    func axisText(_ value:Double,_ preference:Unit)->String {
        let unit=resolved(preference)
        let number=conversion(unit).display(value)
        guard number.isFinite else {return "—"}
        let magnitude=abs(number)
        let text=String(format:magnitude>=999.5 && magnitude<100000 ? "%.0f":"%.3g",number==0 ? 0:number)
        switch unit {
        case .millivolts:return "≈"+text+"mV"
        case .volts:return "≈"+text+"V"
        case .percent,.fullScale:return text+unit.rawValue
        }
    }

    func text(_ value: Double, _ preference: Unit, width: Bool = false, digits: Int = 4) -> String {
        let unit = resolved(preference)
        return compact(conversion(unit,width:width).display(value),unit.rawValue,digits:digits)
    }
}

// Fallback for analysis views without a channel-specific calibration.
func displayUnit(_ unit:String, preference:TriggerScale.Unit = .preferred) -> (label:String, gain:Double) {
    switch unit {
    case "code": return preference == .fullScale ? ("FS",1/512.0) : ("%FS",100/512.0)
    case ScopeFrame.estimatedMV: return preference == .volts ? ("≈ V",0.001) : ("≈ mV",1)
    case "V": return preference == .millivolts ? ("mV",1000) : ("V",1)
    default: return (unit,1)
    }
}

func compact(_ value: Double?, _ unit: String = "", digits: Int = 4) -> String {
    guard let value, value.isFinite else { return "—" }
    if unit == "code" || unit == ScopeFrame.estimatedMV || unit == "V" {
        let format=displayUnit(unit)
        return String(format:"%.*g",digits,value * format.gain) + " " + format.label
    }
    let choices: [(Double, String)] = [(1e12,"T"), (1e9,"G"), (1e6,"M"), (1e3,"k"), (1,""),
                                        (1e-3,"m"), (1e-6,"µ"), (1e-9,"n"), (1e-12,"p"), (1e-15,"f")]
    if unit == "word", let n = Int(exactly: value) { return String(n) + " " + unit }
    // A prefix on the V of V² is itself squared. Keep products in V².
    let physical = ["V", "A", "Ω", "s", "Hz", "S/s", "V/s", "V·s", "bit/s"].contains(unit)
    let (factor, prefix) = physical ? choices.first { abs(value) >= $0.0 } ?? (1, "") : (1, "")
    let formatted = String(format: "%.*g", digits, value == 0 ? 0.0 : value / factor)
    return unit.isEmpty || unit == "1" ? formatted : formatted + " " + prefix + unit
}

func sampleCountText(_ count: Int) -> String {
    count == 1 ? L("1 sample") : L("{0} samples", count)
}

extension DeskPlot {
    var icon: String {
        switch self {
        case .time: return "waveform.path"
        case .spectrum: return "waveform"
        case .rf: return "chart.xyaxis.line"
        case .iq: return "waveform.path"
        case .vsa: return "circle.grid.3x3"
        case .audio: return "hifispeaker"
        case .xy: return "circle.dotted"
        case .histogram: return "chart.bar.fill"
        case .logic: return "square.stack.3d.down.right"
        case .pwm: return "waveform.path.ecg"
        case .integrity: return "eye"
        case .dmm: return "gauge"
        case .counter: return "timer"
        }
    }
}

extension ScopeSimulation.Shape {
    var label: String {
        switch self {
        case .sine: return L("Sine")
        case .square: return L("Square")
        case .triangle: return L("Triangle")
        case .sawtooth: return L("Sawtooth")
        case .pulse: return L("Pulse")
        case .pwm: return L("PWM Modulation")
        case .nrz: return "NRZ · PRBS7"
        case .audio: return L("Audio test tone")
        case .sweep: return L("Linear sweep")
        case .noise: return L("Uniform noise")
        case .dc: return L("DC")
        }
    }
}

extension TraceMath {
    var label: String {
        switch self {
        case .add: return L("Add  +")
        case .subtract: return L("Subtract  −")
        case .multiply: return L("Multiply  ×")
        case .divide: return L("Divide  ÷")
        case .absolute: return L("Absolute value")
        case .invert: return L("Invert")
        case .removeDC: return L("Remove DC")
        case .movingAverage: return L("Moving average")
        case .lowPass: return L("Low-pass filter")
        case .highPass: return L("High-pass filter")
        case .derivative: return L("Differentiate")
        case .integral: return L("Integrate")
        }
    }
}

struct DeskDivider: View {
    var vertical = false
    var body: some View {
        Rectangle().fill(DeskColor.line).frame(width: vertical ? 1 : nil, height: vertical ? nil : 1)
    }
}

struct PulseMark: View {
    var body: some View {
        Canvas { context, s in
            let area = CGRect(origin: .zero, size: s).insetBy(dx: 2, dy: 0)
            let path = Path(ScopePulse.path(in: area))
            context.stroke(path, with: .color(DeskColor.accent),
                           style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
        }
    }
}

struct Chip: ButtonStyle {
    var color = DeskColor.ink
    var active = false
    var inset: CGFloat = 10
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .medium))
            .foregroundStyle(active ? color : DeskColor.muted)
            .padding(.horizontal, inset).frame(height: 27)
            .background(active ? color.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(active ? color.opacity(0.20) : .clear))
            .contentShape(Rectangle()).opacity(!enabled ? 0.36 : configuration.isPressed ? 0.6 : 1)
    }
}

struct DeskSection<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder var content: Content
    init(_ title: String, _ symbol: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.symbol = symbol
        self.content = content()
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: symbol)
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(DeskColor.ink)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DeskHint: View {
    var text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 11.5)).foregroundStyle(DeskColor.muted)
            .lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    }
}

func number(_ label: String, _ value: Binding<Double>, _ suffix: String) -> some View {
    let format=displayUnit(suffix)
    let shown=Binding<Double>(get:{value.wrappedValue * format.gain},set:{value.wrappedValue=$0 / format.gain})
    return HStack(spacing: 7) {
        Text(label)
        Spacer(minLength: 5)
        TextField(label, value: shown, format: .number.grouping(.never).precision(.significantDigits(1...12)))
            .labelsHidden().multilineTextAlignment(.trailing).font(mono(12)).frame(width: 108)
        Text(format.label).font(mono(11)).foregroundStyle(DeskColor.muted).lineLimit(1).minimumScaleFactor(0.82)
            .frame(width: 51, alignment: .leading)
    }
}

func integer(_ label: String, _ value: Binding<Int>, _ suffix: String = L("samples")) -> some View {
    HStack(spacing: 7) {
        Text(label)
        Spacer(minLength: 5)
        TextField(label, value: value, format: .number.grouping(.never))
            .labelsHidden().multilineTextAlignment(.trailing).font(mono(12)).frame(width: 108)
        Text(suffix).font(.caption).foregroundStyle(DeskColor.muted).lineLimit(1).minimumScaleFactor(0.82)
            .frame(width: 51, alignment: .leading)
    }
}

@MainActor func copyDeskText(_ text:String) {
    #if os(macOS)
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType:.string)
    #else
    UIPasteboard.general.string=text
    #endif
}

extension View {
    @ViewBuilder func deskOnChange<Value:Equatable>(of value:Value, _ change:@escaping (Value)->Void) -> some View {
        if #available(macOS 14, iOS 17, *) {
            onChange(of:value) { _,new in change(new) }
        } else {
            onChange(of:value,perform:change)
        }
    }
}
