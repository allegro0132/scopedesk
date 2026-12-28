import SwiftUI

struct AudioPlot: View {
    @ObservedObject var desk: DeskModel
    let report: AudioReport
    let peaks: PeakIndex
    @State private var hover: Int?
    @State private var selection: ClosedRange<Double>?

    var body: some View {
        let axis = AudioAxis(report, peaks: peaks, zoom: desk.audioZoom, logarithmic: desk.audioLogarithmic)
        VStack(spacing: 0) {
            readouts
            DeskDivider()
            chart(axis)
            DeskDivider()
            HStack(spacing: 12) {
                Text(axis.unit).font(mono(11, .semibold)).foregroundStyle(DeskColor.accent)
                if let hover, axis.bins.contains(hover) {
                    Text(compact(Double(hover) * axis.step, "Hz", digits: 7))
                    Text(compact(axis.db(peaks.samples[hover]), axis.unit, digits: 5)).foregroundStyle(DeskColor.ink)
                    Text(compact(peaks.samples[hover], report.unit, digits: 5) + " pk")
                } else {
                    Text(L("Blackman · {0} samples", report.samplesUsed))
                    Text("Δf " + compact(report.resolutionHz, "Hz", digits: 4))
                    Text(compact(report.lowHz, "Hz") + " – " + compact(report.highHz, "Hz"))
                }
                Spacer(minLength: 2)
                if desk.audioZoom != nil {
                    Button(L("Reset")) { desk.audioZoom = nil }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
                }
                Picker(L("Frequency axis"), selection: $desk.audioLogarithmic) {
                    Text(L("Linear")).tag(false)
                    Text(L("Log")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 92)
            }.font(mono(11)).foregroundStyle(DeskColor.muted).lineLimit(1).minimumScaleFactor(0.8)
                .padding(.horizontal, 14).frame(height: 34)
        }.deskOnChange(of: desk.audioLogarithmic) { _ in hover = nil }
            .deskOnChange(of: desk.audioZoom) { _ in hover = nil }
    }

    private var readouts: some View {
        HStack(spacing: 10) {
            metric(L("Fundamental"), compact(report.fundamentalHz, "Hz", digits: 6), DeskColor.trace(desk.primary))
            if report.fullScale != nil {
                metric(L("Fundamental level"), compact(report.dBFS, "dBFS", digits: 5))
            } else if report.unit == "V" {
                metric(L("Fundamental level"), compact(report.dBV, "dBV", digits: 5))
            } else {
                metric(L("Fundamental RMS"), compact(report.fundamentalRMS, report.unit, digits: 5))
            }
            metric("THD", compact(report.thdPercent, "%", digits: 5), DeskColor.accent)
            metric("THD+N", compact(report.thdnPercent, "%", digits: 5), DeskColor.accent)
            metric("SNR", compact(report.snrDB, "dB", digits: 5))
            metric("SINAD", compact(report.sinadDB, "dB", digits: 5))
        }.padding(.horizontal, 17).padding(.vertical, 10).background(DeskColor.panel.opacity(0.62))
    }

    private func metric(_ name: String, _ value: String, _ color: Color = DeskColor.ink) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(DeskColor.muted)
            Text(value).font(mono(16, .semibold)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.67)
                .textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chart(_ axis: AudioAxis) -> some View {
        GeometryReader { geometry in
            let g = PlotGeometry(geometry.size)
            let columns = max(1, Int(g.width))
            Canvas { context, _ in
                grid(axis, g, &context)
                trace(axis, g, columns, &context)
                markers(axis, g, &context)
                if let selection {
                    let area = CGRect(x: g.x(selection.lowerBound), y: g.top,
                                      width: g.width * (selection.upperBound - selection.lowerBound), height: g.height)
                    context.fill(Path(area), with: .color(DeskColor.accent.opacity(0.18)))
                    context.stroke(Path(area), with: .color(DeskColor.accent.opacity(0.6)))
                } else if let hover, axis.bins.contains(hover) {
                    let x = g.x(axis.fraction(Double(hover) * axis.step))
                    let y = g.y(axis.height(peaks.samples[hover]))
                    g.rule(x, color: DeskColor.ink.opacity(0.65), &context, dashed: true)
                    context.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)), with: .color(DeskColor.ink))
                }
            }.contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let p) = phase, g.rect.contains(p) {
                        hover = axis.nearest(g.fraction(p), columns: columns)
                    } else { hover = nil }
                }
                .gesture(DragGesture(minimumDistance: 5).onChanged { drag in
                    guard g.rect.contains(drag.startLocation) else { return }
                    let a = g.fraction(drag.startLocation), b = g.fraction(drag.location)
                    selection = min(a, b)...max(a, b)
                }.onEnded { _ in
                    defer { selection = nil }
                    guard let selection else { return }
                    let lo = axis.frequency(selection.lowerBound), hi = axis.frequency(selection.upperBound)
                    if hi - lo >= axis.step { desk.audioZoom = lo...hi }
                })
                .onTapGesture(count: 2) { desk.audioZoom = nil }
                .accessibilityLabel(L("Audio spectrum, {0} to {1}, {2}", compact(axis.low, "Hz"), compact(axis.high, "Hz"), axis.unit))
        }
    }

    private func grid(_ axis: AudioAxis, _ g: PlotGeometry, _ context: inout GraphicsContext) {
        var horizontal = Path()
        let rows = g.height >= 225 ? 8 : 4
        for row in 0...rows {
            let v = Double(row) / Double(rows)
            horizontal.move(to: .init(x: g.left, y: g.y(v)))
            horizontal.addLine(to: .init(x: g.x(1), y: g.y(v)))
            let level = axis.top - v * axis.span
            g.label(level == 0 ? "0" : String(format: "%.0f", level), g.left - 9, g.y(v), &context, anchor: .trailing)
        }
        context.stroke(horizontal, with: .color(DeskColor.line), lineWidth: 0.8)
        var last = -100.0
        for hz in axis.ticks {
            let x = g.x(axis.fraction(hz))
            g.rule(x, color: DeskColor.line, &context)
            if x - last < 58 { continue }
            let anchor: UnitPoint = x > g.x(1) - 26 ? .trailing : x < g.left + 26 ? .leading : .center
            g.label(compact(hz, "Hz", digits: 6), x, g.y(1) + 14, &context, anchor: anchor)
            last = x
        }
    }

    private func trace(_ axis: AudioAxis, _ g: PlotGeometry, _ columns: Int, _ context: inout GraphicsContext) {
        var path = Path()
        var head: CGPoint?, tail: CGPoint?
        for column in 0..<columns {
            guard let bin = axis.peak(at: column, columns: columns) else { continue }
            let point = CGPoint(x: g.x(axis.fraction(Double(bin) * axis.step)), y: g.y(axis.height(peaks.samples[bin])))
            if head == nil { head = point; path.move(to: point) }
            else { path.addLine(to: point) }
            tail = point
        }
        guard let head, let tail else { return }
        if head == tail {
            context.fill(Path(ellipseIn: CGRect(x: head.x - 2, y: head.y - 2, width: 4, height: 4)), with: .color(DeskColor.accent))
            return
        }
        context.stroke(path, with: .color(DeskColor.accent),
                       style: StrokeStyle(lineWidth: 1.35, lineCap: .round, lineJoin: .round))
        path.addLine(to: .init(x: tail.x, y: g.y(1)))
        path.addLine(to: .init(x: head.x, y: g.y(1)))
        path.closeSubpath()
        let fill = Gradient(colors: [DeskColor.accent.opacity(0.32), DeskColor.accent.opacity(0.035)])
        context.fill(path, with: .linearGradient(fill, startPoint: .init(x: g.left, y: g.top),
                                                endPoint: .init(x: g.left, y: g.y(1))))
    }

    private func markers(_ axis: AudioAxis, _ g: PlotGeometry, _ context: inout GraphicsContext) {
        let active = desk.audioHarmonic
        var labels = [CGRect]()
        let lines = report.lines
        for item in lines.filter({ $0.order == active }) + lines.filter({ $0.order != active }) {
            guard (axis.low...axis.high).contains(item.frequencyHz) else { continue }
            let selected = active == item.order
            let color = selected ? DeskColor.amber : item.order == 1 ? DeskColor.trace(desk.primary) : DeskColor.blue
            let x = g.x(axis.fraction(item.frequencyHz))
            let y = g.y(axis.height(item.rms * sqrt(2)))
            if selected { g.rule(x, color: color.opacity(0.65), &context, dashed: true) }
            guard selected || (item.dBc ?? -.infinity) > -85 else { continue }
            let dot = Path(ellipseIn: .init(x: x - 3.5, y: y - 3.5, width: 7, height: 7))
            context.fill(dot, with: .color(color))
            context.stroke(dot, with: .color(DeskColor.well), lineWidth: 1)
            let name = selected ? "H\(item.order)  " + compact(item.dBc, "dBc", digits: 4) : "H\(item.order)"
            let width = CGFloat(name.count * 7 + 10)
            let rect = CGRect(x: min(max(g.left, x - width / 2), g.x(1) - width),
                              y: max(1, y - 23), width: width, height: 16)
            guard !labels.contains(where: { $0.intersects(rect) }) else { continue }
            labels.append(rect)
            context.fill(Path(roundedRect: rect, cornerRadius: 4), with: .color(DeskColor.well.opacity(0.85)))
            g.label(name, rect.midX, rect.midY, &context, color: color, size: 11, weight: .semibold)
        }
    }
}
