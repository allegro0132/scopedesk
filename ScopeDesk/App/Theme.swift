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
    static func trace(_ name: String) -> Color {
        switch name {
        case "A0", "L0": return Color(red: 1, green: 0.82, blue: 0.30)
        case "A1", "L1": return Color(red: 0.23, green: 0.79, blue: 1)
        case "B0", "L2": return Color(red: 0.96, green: 0.54, blue: 0.83)
        case "B1", "L3": return Color(red: 0.45, green: 0.87, blue: 0.53)
        case "M": return Color(red: 0.70, green: 0.60, blue: 1)
        default: return accent
        }
    }
}

func mono(_ size: CGFloat = 12, _ weight: Font.Weight = .regular) -> Font {
    .system(size: size, weight: weight, design: .monospaced)
}

func compact(_ value: Double?, _ unit: String = "", digits: Int = 4) -> String {
    guard let value, value.isFinite else { return "—" }
    let choices: [(Double, String)] = [(1e12,"T"), (1e9,"G"), (1e6,"M"), (1e3,"k"), (1,""),
                                        (1e-3,"m"), (1e-6,"µ"), (1e-9,"n"), (1e-12,"p"), (1e-15,"f")]
    if ["word", "code"].contains(unit), let n = Int(exactly: value) { return String(n) + " " + unit }
    // A prefix on the V of V² is itself squared. Keep products in V².
    let physical = ["V", "s", "Hz", "S/s", "V/s", "V·s"].contains(unit)
    let (factor, prefix) = physical ? choices.first { abs(value) >= $0.0 } ?? (1, "") : (1, "")
    let formatted = String(format: "%.*g", digits, value == 0 ? 0.0 : value / factor)
    return unit.isEmpty || unit == "1" ? formatted : formatted + " " + prefix + unit
}

extension DeskPlot {
    var icon: String {
        switch self {
        case .time: return "waveform.path"
        case .spectrum: return "waveform"
        case .xy: return "circle.dotted"
        case .histogram: return "chart.bar.fill"
        }
    }
}

extension ScopeSimulation.Shape {
    var label: String {
        switch self {
        case .sine: return "正弦波"
        case .square: return "方波"
        case .triangle: return "三角波"
        case .sawtooth: return "锯齿波"
        case .pulse: return "脉冲"
        case .sweep: return "线性扫频"
        case .noise: return "均匀噪声"
        case .dc: return "直流"
        }
    }
}

extension TraceMath {
    var label: String {
        switch self {
        case .add: return "相加  +"
        case .subtract: return "相减  −"
        case .multiply: return "相乘  ×"
        case .divide: return "相除  ÷"
        case .absolute: return "绝对值"
        case .invert: return "反相"
        case .removeDC: return "去直流"
        case .movingAverage: return "滑动平均"
        case .lowPass: return "低通滤波"
        case .highPass: return "高通滤波"
        case .derivative: return "微分"
        case .integral: return "积分"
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
            var path = Path()
            for (i, p) in [CGPoint(x: 0, y: 0.54), CGPoint(x: 0.17, y: 0.54),
                           CGPoint(x: 0.33, y: 0.09), CGPoint(x: 0.52, y: 0.91),
                           CGPoint(x: 0.72, y: 0.28), CGPoint(x: 0.83, y: 0.54),
                           CGPoint(x: 1, y: 0.54)].enumerated() {
                let point = CGPoint(x: 2 + p.x * (s.width - 4), y: p.y * s.height)
                if i == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .color(DeskColor.accent),
                           style: StrokeStyle(lineWidth: 2.6, lineCap: .round, lineJoin: .round))
        }
    }
}

struct Chip: ButtonStyle {
    var color = DeskColor.ink
    var active = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 12, weight: .medium))
            .foregroundStyle(active ? color : DeskColor.muted)
            .padding(.horizontal, 10).frame(height: 27)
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
