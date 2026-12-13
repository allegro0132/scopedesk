import SwiftUI

/// Position each bin at an actual crossing. A click always opens a measured
/// edge, including when many edges are summarized in a single screen pixel.
struct TimingPlot: View {
    @ObservedObject var desk: DeskModel
    let range: Range<Int>
    let trace: TimingAnalysis
    @State private var hover: Double?

    private func nearest(_ fraction: Double) -> TimingBin? {
        let sample = Double(range.lowerBound) + fraction * Double(range.count - 1)
        return trace.trend.min { abs($0.worst.crossingSample - sample) < abs($1.worst.crossingSample - sample) }
    }

    var body: some View {
        let selected = hover.flatMap(nearest)
        return VStack(spacing: 0) {
            GeometryReader { view in
                let g = PlotGeometry(view.size)
                Canvas { context, _ in draw(&context, g, selected: selected) }
                    .contentShape(Rectangle())
                    .onContinuousHover { phase in
                        if case .active(let p) = phase, g.rect.contains(p) { hover = g.fraction(p) }
                        else { hover = nil }
                    }
                    .gesture(SpatialTapGesture().onEnded { tap in
                        if g.rect.contains(tap.location), let hit = nearest(g.fraction(tap.location)) {
                            desk.showTimingInTime(hit.worst)
                        }
                    })
            }
            HStack(spacing: 14) {
                if let selected {
                    let hit = selected.worst
                    Text("#\(hit.index + 1) " + (hit.rising ? L("Rising edge") : L("Falling edge")))
                        .foregroundStyle(hit.rising ? DeskColor.accent : DeskColor.blue)
                    Text(desk.xValue(hit.first))
                    Text("TIE " + compact(hit.tieUI, "UI", digits: 6))
                    Text(timeValue(hit.tieS, hit.tieSamples)).foregroundStyle(DeskColor.amber)
                    Spacer(minLength: 0)
                    if selected.tieUI.count > 1 { Text(L("{0} crossings in this interval", selected.tieUI.count)) }
                } else {
                    Text(L("Largest absolute error")).foregroundStyle(DeskColor.amber)
                    Text(compact(trace.worst.tieUI, "UI", digits: 5))
                    Text(timeValue(trace.worst.tieS, trace.worst.tieSamples))
                    Spacer(minLength: 0)
                    Text(L("Click a marker to inspect a crossing · positive is late, negative is early")).foregroundStyle(DeskColor.muted)
                }
            }.font(mono(11.5)).lineLimit(1).minimumScaleFactor(0.75)
                .padding(.horizontal, 16).frame(height: 35).background(DeskColor.raised)
        }
    }

    private func draw(_ c: inout GraphicsContext, _ g: PlotGeometry, selected: TimingBin?) {
        let span = max(1e-4, 1.15 * abs(trace.worst.tieUI))
        func x(_ item: TimingEvent) -> CGFloat {
            g.x((item.crossingSample - Double(range.lowerBound)) / Double(range.count - 1))
        }
        func y(_ value: Double) -> CGFloat { g.y(0.5 - 0.5 * value / span) }
        g.grid(&c, rows: 4)
        for i in 0...4 {
            let v = 1 - Double(i) * 0.5
            g.label(compact(v * span, "UI", digits: 2), g.left - 5, y(v * span), &c, anchor: .trailing, size: 9)
        }
        for i in 0...5 {
            let index = range.lowerBound + i * (range.count - 1) / 5
            g.label(desk.xValue(index), g.x(Double(i) / 5), g.y(1) + 14, &c,
                    anchor: i == 0 ? .leading : i == 5 ? .trailing : .center)
        }
        var rising = Path(), falling = Path(), limits = Path(), means = Path()
        let radius = trace.trend.count > 240 ? 1.6 : 2.6
        for (i, bin) in trace.trend.enumerated() {
            let item = bin.worst
            let u = x(item), v = y(item.tieUI)
            let rect = CGRect(x: u - radius, y: v - radius, width: 2 * radius, height: 2 * radius)
            if item.rising { rising.addEllipse(in: rect) } else { falling.addEllipse(in: rect) }
            limits.move(to: CGPoint(x: u, y: y(bin.tieUI.minimum)))
            limits.addLine(to: CGPoint(x: u, y: y(bin.tieUI.maximum)))
            let point = CGPoint(x: u, y: y(bin.tieUI.mean))
            if i == 0 || u - x(trace.trend[i-1].worst) > g.width / 12 { means.move(to: point) }
            else { means.addLine(to: point) }
        }
        c.stroke(limits, with: .color(DeskColor.muted.opacity(0.65)), lineWidth: 1.0)
        c.stroke(means, with: .color(DeskColor.ink.opacity(0.5)), lineWidth: 1.1)
        c.fill(rising, with: .color(DeskColor.accent))
        c.fill(falling, with: .color(DeskColor.blue))
        let item = selected?.worst ?? trace.worst
        let color = selected == nil ? DeskColor.amber : Color.white
        g.rule(x(item), color: color.opacity(0.65), &c, dashed: true)
        let mark = CGRect(x: x(item) - 5.5, y: y(item.tieUI) - 5.5, width: 11, height: 11)
        c.stroke(Path(ellipseIn: mark), with: .color(color), lineWidth: 1.6)
    }
}
