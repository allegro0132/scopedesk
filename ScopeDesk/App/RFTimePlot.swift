import SwiftUI

/// Zero span uses the same FFT windows and integrated bin powers as the
/// analyzer. The display compresses time, never the exported measurements.
struct RFTimePlot: View {
    @ObservedObject var desk: DeskModel
    let report: RFReport
    let index: PeakIndex
    @State private var drag: ClosedRange<Int>?

    private var trend: RFTrend { report.trend }
    private var selected: Int { desk.radio.segment(trend) }
    private var range: Range<Int> { desk.radio.segments(trend) }
    private var linear: Bool { desk.radio.trendLinear }
    private var unit: String { linear ? report.unit : report.levelUnit }

    private func formatted(_ power: Double) -> String {
        linear ? compact(sqrt(power), unit, digits: 5) : radioDB(report.level(power), unit)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                RadioMetric(L("Band start"), compact(report.band.lowHz + desk.radioCenter, "Hz", digits: 7))
                RadioMetric(L("Band end"), compact(report.band.highHz + desk.radioCenter, "Hz", digits: 7))
                RadioMetric(linear ? L("In-band RMS") : L("Mean power"), formatted(trend.mean), DeskColor.accent)
                RadioMetric(L("Min"), formatted(trend.minimum))
                RadioMetric(L("Peak"), formatted(trend.maximum), DeskColor.amber)
                RadioMetric(L("Peak / mean"), radioDB(trend.paprDB))
            }.padding(.horizontal, 16).padding(.vertical, 9).background(DeskColor.panel.opacity(0.62))
            DeskDivider()
            chart
            DeskDivider()
            HStack(spacing: 12) {
                Text(displayUnit(unit).label).foregroundStyle(DeskColor.accent)
                Text("#" + String(selected)).foregroundStyle(DeskColor.amber)
                Text("t + " + compact(trend.timeS(selected), "s", digits: 6))
                Text(formatted(trend.power[selected])).foregroundStyle(DeskColor.amber)
                Text(L("Window ") + compact(Double(report.fftSize) * report.intervalS, "s"))
                Text(L("Step ") + compact(Double(report.hopSamples) * report.intervalS, "s"))
                Spacer(minLength: 2)
                Button(L("Time view →")) { desk.locateSegment() }.buttonStyle(.plain)
                    .foregroundStyle(DeskColor.accent).disabled(desk.locked)
            }.font(mono(11, .medium)).foregroundStyle(DeskColor.muted).minimumScaleFactor(0.7).lineLimit(1)
                .padding(.horizontal, 15).frame(height: 34)
        }
    }

    private var chart: some View {
        let view = ScopeViewport(range)
        return GeometryReader { proxy in
            let g = PlotGeometry(proxy.size)
            Canvas { c, _ in
                draw(g, &c)
            }
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { desk.radio.trendZoom = nil }
            .simultaneousGesture(DragGesture(minimumDistance: 0)
                .onChanged { event in
                    guard g.rect.contains(event.startLocation), abs(event.translation.width) > 5 else { return }
                    let a = view.index(at: g.fraction(event.startLocation)), b = view.index(at: g.fraction(event.location))
                    drag = min(a, b)...max(a, b)
                }
                .onEnded { event in
                    defer { drag = nil }
                    guard g.rect.contains(event.startLocation) else { return }
                    if let drag, drag.lowerBound < drag.upperBound,
                       range.contains(drag.lowerBound), range.contains(drag.upperBound) {
                        desk.radio.trendZoom = drag.lowerBound..<(drag.upperBound + 1)
                        if !drag.contains(selected) {
                            desk.radio.trendIndex = index.extrema(drag.lowerBound..<(drag.upperBound + 1)).high
                        }
                    } else { desk.radio.selectSegment(view.index(at: g.fraction(event.location)), in: trend) }
                })
        }
    }

    private func draw(_ g: PlotGeometry, _ c: inout GraphicsContext) {
        let bins = range, rms = linear
        let peak = index.samples[index.extrema(bins).high]
        let highest = report.level(peak) ?? -10
        let reference = desk.radio.referenceDB.map { min(1e5, max(-1e5, $0)) } ?? ceil((highest + 4) / 5) * 5
        let top = rms ? (peak > 0 ? sqrt(peak) * 1.08 : 1) : reference
        let height = rms ? top : desk.radio.spanDB
        func x(_ bin: Int) -> CGFloat {
            bins.count == 1 ? g.x(0.5) : g.x(Double(bin - bins.lowerBound) / Double(bins.count - 1))
        }
        func y(_ power: Double) -> CGFloat {
            let value = rms ? sqrt(power) : report.level(power) ?? top - height
            return g.y(min(1, max(0, (top - value) / height)))
        }
        var grid = Path()
        grid.addRect(g.rect)
        for k in 0...5 {
            let f = Double(k) / 5
            grid.move(to: CGPoint(x: g.left, y: g.y(f)))
            grid.addLine(to: CGPoint(x: g.x(1), y: g.y(f)))
            g.label(compact(top - f * height, digits: 4), g.left - 8, g.y(f), &c, anchor: .trailing)
        }
        if bins.count > 1 {
            let start = trend.timeS(bins.lowerBound)
            let duration = trend.timeS(bins.upperBound - 1) - start
            for tick in RadioTick.ticks(start: start, span: duration, width: g.width) {
                let p = g.x(tick.fraction), text = compact(tick.value, "s", digits: tick.digits)
                grid.move(to: CGPoint(x: p, y: g.top))
                grid.addLine(to: CGPoint(x: p, y: g.y(1)))
                let half = CGFloat(text.count) * 3.15
                g.label(text, min(g.rect.maxX - half, max(g.left + half, p)), g.rect.maxY + 14, &c)
            }
        } else {
            g.label(L("Only one complete FFT segment. Shorten the FFT to see power over time."), g.x(0.5), g.y(0.7), &c, size: 12)
        }
        c.stroke(grid, with: .color(.white.opacity(0.11)), lineWidth: 0.8)
        var line = Path()
        for pair in index.envelope(bins, bins: Int(g.width * 1.4)) {
            let first = CGPoint(x: x(pair.first), y: y(index.samples[pair.first]))
            if line.isEmpty { line.move(to: first) } else { line.addLine(to: first) }
            if pair.first != pair.last { line.addLine(to: CGPoint(x: x(pair.last), y: y(index.samples[pair.last]))) }
        }
        var fill = line
        fill.addLine(to: CGPoint(x: g.x(1), y: g.y(1))); fill.addLine(to: CGPoint(x: g.left, y: g.y(1)))
        fill.closeSubpath()
        c.fill(fill, with: .linearGradient(Gradient(colors: [DeskColor.accent.opacity(0.25), DeskColor.accent.opacity(0.02)]),
               startPoint: CGPoint(x: 0, y: g.top), endPoint: CGPoint(x: 0, y: g.y(1))))
        c.stroke(line, with: .color(DeskColor.accent), style: StrokeStyle(lineWidth: 1.45, lineJoin: .round))
        let mean = y(trend.mean)
        if mean > g.top + 1, mean < g.y(1) - 1 {
            var rule = Path()
            rule.move(to: CGPoint(x: g.left, y: mean)); rule.addLine(to: CGPoint(x: g.x(1), y: mean))
            c.stroke(rule, with: .color(DeskColor.blue.opacity(0.9)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
            g.label(rms ? "RMS" : "AVG", g.x(1) - 4, mean - 8, &c, anchor: .trailing,
                    color: DeskColor.blue, weight: .semibold)
        }
        if bins.contains(selected) {
            g.rule(x(selected), color: DeskColor.amber.opacity(0.75), &c, dashed: true)
            let p = CGPoint(x: x(selected), y: y(trend.power[selected]))
            c.fill(Path(ellipseIn: CGRect(x: p.x - 3.2, y: p.y - 3.2, width: 6.4, height: 6.4)),
                   with: .color(DeskColor.amber))
        }
        if let drag {
            let rect = CGRect(x: x(drag.lowerBound), y: g.top, width: x(drag.upperBound) - x(drag.lowerBound), height: g.height)
            c.fill(Path(rect), with: .color(DeskColor.accent.opacity(0.18)))
        }
    }
}
