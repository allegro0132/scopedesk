import SwiftUI

struct TraceArea: View {
    @ObservedObject var model: ScopeModel
    @Binding var zoom: Double
    @Binding var pan: Double
    @State private var cursor: Int?

    var body: some View {
        VStack(spacing: 8) {
            if let wave = model.wave, let window = model.window {
                let count = max(1, min(window.range.count, Int(ceil(Double(window.range.count) / zoom))))
                let start = window.range.lowerBound + Int(Double(window.range.count - count) * pan)
                let visible = start..<(start + count)
                let channels = window.channels.filter { !model.hidden.contains($0) }
                let peak = channels.compactMap { model.stats[$0] }
                    .map { max(abs($0.maximumV), abs($0.minimumV)) }.max() ?? 1
                let scale = max(peak * 1.1, 1e-12)
                HStack {
                    Text(metric(scale / 4, "V/div"))
                    Text("·").foregroundStyle(.secondary)
                    Text(metric(Double(max(1, count - 1)) * wave.intervalS / 10, "s/div"))
                    Spacer()
                    Text(model.triggerRelative ? "Trigger-relative Time" : "File Time")
                }.font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                GeometryReader { geo in
                    ZStack {
                        graticule
                        Canvas { context, size in
                            for name in channels {
                                if let values = wave.volts[name] {
                                    let trace = Self.path(values, visible: visible, peak: scale, size: size)
                                    context.stroke(trace, with: .color(traceColor(name)), lineWidth: 1.2)
                                }
                            }
                            if model.triggerRelative && visible.contains(window.reference) {
                                marker(window.reference, visible, .orange, size, &context)
                            }
                            if let cursor, visible.contains(cursor) {
                                marker(cursor, visible, .white, size, &context)
                            }
                        }
                        if channels.isEmpty { Text("Select a channel above to show its waveform").foregroundStyle(.secondary) }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 7))
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let p) = phase, geo.size.width > 0 {
                            let fraction = max(0, min(1, p.x / geo.size.width))
                            cursor = start + Int((fraction * Double(count - 1)).rounded())
                        } else { cursor = nil }
                    }
                }
                HStack(spacing: 12) {
                    if let cursor, visible.contains(cursor) {
                        Text(metric(time(cursor, wave, window), "s"))
                        ForEach(channels, id: \.self) { name in
                            if let v = wave.volts[name]?[cursor] {
                                Text(name + " " + metric(v, "V")).foregroundStyle(traceColor(name))
                            }
                        }
                    } else {
                        Text(metric(time(start, wave, window), "s"))
                        Spacer()
                        Text("Move the pointer to read sample values").foregroundStyle(.secondary)
                        Spacer()
                        Text(metric(time(visible.upperBound - 1, wave, window), "s"))
                    }
                }.font(.system(.caption, design: .monospaced)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                HStack {
                    Label("Zoom", systemImage: "magnifyingglass")
                    Slider(value: $zoom, in: 1...max(1.01, min(Double(window.range.count) / 8, 100)))
                        .disabled(window.range.count < 10)
                    Text("Position")
                    Slider(value: $pan, in: 0...1).disabled(count == window.range.count)
                    Button("Reset") { zoom = 1; pan = 0 }
                }.controlSize(.small)
            } else {
                ZStack {
                    graticule
                    VStack(spacing: 10) {
                        Image(systemName: "waveform").font(.system(size: 28)).foregroundStyle(.cyan)
                        Text("Open a file to view its waveform").font(.title3.bold())
                        Text("Voltage CSV   /   Binary16 JSON   /   PXCAP   /   DMA Record").foregroundStyle(.secondary)
                        Button("Choose File…") { model.open(settingsFile: false) }
                            .disabled(model.busy).padding(.top, 4)
                    }.padding(22).background(Color(white: 0.065).opacity(0.9), in: RoundedRectangle(cornerRadius: 12))
                }.clipShape(RoundedRectangle(cornerRadius: 7))
            }
        }
    }

    private func time(_ i: Int, _ wave: Waveform, _ window: Waveform.Window) -> Double {
        model.triggerRelative ? Double(i - window.reference) * wave.intervalS : wave.time(at:i)
    }

    private var graticule: some View {
        Canvas { context, size in
            for i in 0...10 {
                let x = size.width * CGFloat(i) / 10
                var path = Path()
                path.move(to: CGPoint(x: x, y: 0))
                path.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(path, with: .color(.white.opacity(i == 5 ? 0.26 : 0.11)), lineWidth: 1)
            }
            for i in 0...8 {
                let y = size.height * CGFloat(i) / 8
                var path = Path()
                path.move(to: CGPoint(x: 0, y: y))
                path.addLine(to: CGPoint(x: size.width, y: y))
                context.stroke(path, with: .color(.white.opacity(i == 4 ? 0.26 : 0.11)), lineWidth: 1)
            }
        }.background(Color(red: 0.038, green: 0.061, blue: 0.08))
    }

    private func marker(_ index: Int, _ visible: Range<Int>, _ color: Color,
                        _ size: CGSize, _ context: inout GraphicsContext) {
        let x = CGFloat(index - visible.lowerBound) / CGFloat(max(1, visible.count - 1)) * size.width
        var p = Path()
        p.move(to: CGPoint(x: x, y: 0))
        p.addLine(to: CGPoint(x: x, y: size.height))
        context.stroke(p, with: .color(color), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
    }

    // Preserve the extrema in each pixel bucket instead of subsampling.
    static func path(_ samples: [Double], visible: Range<Int>, peak: Double, size: CGSize) -> Path {
        let pixels = max(1, Int(size.width))
        var path = Path()
        func point(_ i: Int) -> CGPoint {
            let x = CGFloat(i - visible.lowerBound) / CGFloat(max(1, visible.count - 1))
            return CGPoint(x: x * size.width, y: (1 - samples[i] / peak) * size.height / 2)
        }
        path.move(to: point(visible.lowerBound))
        if visible.count == 1 {
            path.addLine(to: CGPoint(x: size.width, y: point(visible.lowerBound).y))
        } else if visible.count <= pixels * 2 {
            for i in visible.dropFirst() { path.addLine(to: point(i)) }
        } else {
            for column in 0..<pixels {
                let a = visible.lowerBound + column * visible.count / pixels
                let b = visible.lowerBound + (column + 1) * visible.count / pixels
                var low = a, high = a
                for i in a..<b {
                    if samples[i] < samples[low] { low = i }
                    if samples[i] > samples[high] { high = i }
                }
                path.addLine(to: point(min(low, high)))
                path.addLine(to: point(max(low, high)))
            }
            path.addLine(to: point(visible.upperBound - 1))
        }
        return path
    }
}
