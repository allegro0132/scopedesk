import SwiftUI

struct SignalPlot: View {
    @ObservedObject var desk: DeskModel
    let data: DeskPage.Analysis
    @State private var hover: CGPoint?
    @State private var metric = PulseMetric.duty

    private var range: Range<Int> { data.key.range }
    private var unit: String { desk.page.unit(data.key.channel) }
    private var color: Color { DeskColor.trace(data.key.channel) }

    var body: some View {
        VStack(spacing: 0) {
            if let report = data.pwm { pulse(report) }
            if let report = data.integrity { integrity(report) }
        }
    }

    private func chart(_ render: @escaping (inout GraphicsContext, PlotGeometry) -> Void) -> some View {
        GeometryReader { view in
            let g = PlotGeometry(view.size)
            Canvas { context, _ in render(&context, g) }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let p) = phase, g.rect.contains(p) {
                        hover = CGPoint(x: g.fraction(p), y: (p.y - g.top) / g.height)
                    } else { hover = nil }
                }
        }
    }

    private func pulse(_ r: PWMReport) -> some View {
        let timed = desk.frame.intervalS != nil
        let selected = timed || metric != .frequency ? metric : .period
        let scale = selected.scale(r, dt: desk.frame.intervalS)
        let point = hover.flatMap { h in
            let i = range.lowerBound + Int(h.x * CGFloat(range.count - 1))
            return r.trend.min { abs($0.first - i) < abs($1.first - i) }
        }
        return VStack(spacing: 0) {
            HStack(spacing: 15) {
                Picker(L("Trend"), selection: $metric) {
                    ForEach(PulseMetric.allCases, id: \.self) { item in
                        Text(L(item.rawValue)).tag(item).disabled(item == .frequency && !timed)
                    }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 292)
                Spacer()
                Text(L("Mean duty ") + compact(r.dutyPercent?.mean, "%")).foregroundStyle(color)
                Text(L("Frequency ") + compact(r.frequencyHz?.mean, "Hz"))
            }.font(mono(11.5)).lineLimit(1).padding(.horizontal, 15).frame(height: 39)
            if r.total == 0 {
                message(L("No complete cycles"), r.warnings.first ?? L("Check the primary channel and threshold."))
            } else {
                chart { context, g in
                    drawPulse(&context, g, report: r, selected: selected, scale: scale, point: point)
                }
            }
            HStack(spacing: 16) {
                if let point {
                    let stat = selected.stat(point, dt: desk.frame.intervalS)
                    Text(desk.xValue(point.first))
                    Text(L("{0} cycles", point.cycles))
                    Text(L("Mean ") + compact(stat.mean, scale.unit, digits: 6)).foregroundStyle(color)
                    Text(L("Range ") + compact(stat.minimum, scale.unit) + " – " + compact(stat.maximum, scale.unit))
                    if point.issues > 0 { Text(L("{0} flagged", point.issues)).foregroundStyle(DeskColor.amber) }
                } else {
                    Text(L("{0} range", L(selected.rawValue)))
                    Text(compact(scale.low, scale.unit) + " – " + compact(scale.high, scale.unit)).foregroundStyle(color)
                    Text(L("Period σ ") + timeValue(r.periodS?.sigma, r.periodSamples?.sigma))
                    if r.issueCount > 0 { Label(L("Out-of-limit cycles"), systemImage: "circle.fill").foregroundStyle(DeskColor.amber) }
                }
                Spacer(minLength: 0)
            }.font(mono(11.5)).lineLimit(1).minimumScaleFactor(0.76).padding(.horizontal, 16).frame(height: 35)
                .background(DeskColor.raised)
        }
    }

    private func drawPulse(_ c: inout GraphicsContext, _ g: PlotGeometry, report: PWMReport,
                           selected: PulseMetric, scale: PulseScale, point: PWMTrend?) {
        let dt = desk.frame.intervalS
        func x(_ item: PWMTrend) -> CGFloat {
            g.x((Double(item.first - range.lowerBound) + 0.5 * Double(item.count)) / Double(range.count))
        }
        func y(_ v: Double) -> CGFloat { g.y(1 - (v - scale.bottom) / (scale.top - scale.bottom)) }
        g.grid(&c, rows: 4)
        for k in 0...4 {
            let v = Double(k) / 4
            g.label(compact(scale.bottom + (scale.top - scale.bottom) * v, scale.unit, digits: 3),
                    g.left - 6, g.y(1 - v), &c, anchor: .trailing, size: 9)
        }
        for k in 0...5 {
            let i = range.lowerBound + k * (range.count - 1) / 5
            g.label(desk.xValue(i), g.x(Double(k) / 5), g.y(1) + 14, &c,
                    anchor: k == 0 ? .leading : k == 5 ? .trailing : .center)
        }
        for limit in selected.limits(report.settings, dt: dt) where limit > scale.bottom && limit < scale.top {
            guide(y(limit), g, &c, DeskColor.amber.opacity(0.8))
        }
        var line = Path(), bounds = Path(), flagged = Path(), dots = Path()
        for (k, item) in report.trend.enumerated() {
            let value = selected.stat(item, dt: dt)
            let u = x(item), v = y(value.mean)
            let p = CGPoint(x: u, y: v)
            if k == 0 { line.move(to: p) } else { line.addLine(to: p) }
            bounds.move(to: CGPoint(x: u, y: y(value.minimum)))
            bounds.addLine(to: CGPoint(x: u, y: y(value.maximum)))
            if item.issues > 0 {
                flagged.addEllipse(in: CGRect(x: u - 3.1, y: v - 3.1, width: 6.2, height: 6.2))
            } else if report.trend.count < 160 {
                dots.addEllipse(in: CGRect(x: u - 1.8, y: v - 1.8, width: 3.6, height: 3.6))
            }
        }
        c.stroke(bounds, with: .color(color.opacity(0.7)), lineWidth: 1.15)
        c.stroke(line, with: .color(color), lineWidth: 1.65)
        c.fill(dots, with: .color(color))
        c.fill(flagged, with: .color(DeskColor.amber))
        if let point {
            let u = x(point), v = y(selected.stat(point, dt: dt).mean)
            g.rule(u, color: .white.opacity(0.6), &c, dashed: true)
            c.stroke(Path(ellipseIn: CGRect(x: u - 5, y: v - 5, width: 10, height: 10)), with: .color(.white), lineWidth: 1.6)
        }
    }

    private func integrity(_ r: IntegrityReport) -> some View {
        let edge = desk.integrityView == .edges || r.eye == nil
        let timing = desk.integrityView == .timing ? r.timing : nil
        return VStack(spacing: 0) {
            HStack(spacing: 16) {
                if r.eye != nil {
                    Picker(L("Display"), selection: $desk.integrityView) {
                        ForEach(IntegrityView.allCases, id: \.self) { view in Text(L(view.rawValue)).tag(view) }
                    }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 225)
                } else { Text(L("Edge overlay")).foregroundStyle(DeskColor.accent) }
                if let timing {
                    Text(L("↑ mean ") + compact(timing.risingUI.mean, "UI")).foregroundStyle(DeskColor.accent)
                    Text(L("↓ mean ") + compact(timing.fallingUI.mean, "UI")).foregroundStyle(DeskColor.blue)
                    Spacer(minLength: 0)
                    Button(L("Locate worst error")) { desk.showTimingInTime(timing.worst) }
                        .buttonStyle(.plain).foregroundStyle(DeskColor.amber).disabled(desk.locked)
                } else if edge {
                    Label(L("Rising edge"), systemImage: "arrow.up.right").foregroundStyle(DeskColor.accent)
                    Label(L("Falling edge"), systemImage: "arrow.down.right").foregroundStyle(DeskColor.blue)
                    Spacer()
                    Text(L("{0} edges aligned", data.edges?.count ?? 0))
                } else if let eye = r.eye {
                    Text(eye.automatic ? L("Auto clock") : L("Manual clock")).foregroundStyle(DeskColor.muted)
                    Text(eye.bitRateHz.map { compact($0, "bit/s", digits: 6) } ?? compact(eye.uiSamples, L("pts/UI")))
                    Spacer()
                    Text(L("Mask ") + compact(r.settings.maskWidthUI, "UI") + " × " + compact(100 * r.settings.maskHeight, "%"))
                        .foregroundStyle(eye.maskHits == 0 ? DeskColor.blue : DeskColor.amber)
                }
            }.font(mono(11.5)).lineLimit(1).minimumScaleFactor(0.78).padding(.horizontal, 16).frame(height: 38)
            if let timing {
                TimingPlot(desk: desk, range: range, trace: timing)
            } else {
                waveform(r, edge: edge)
            }
        }
    }

    private func waveform(_ r: IntegrityReport, edge: Bool) -> some View {
        VStack(spacing: 0) {
            if edge, let profile = data.edges, profile.count > 0 {
                chart { context, g in drawEdges(&context, g, r, profile) }
            } else if !edge, let eye = r.eye, let image = data.eyeImage, let bounds = data.eyeRange {
                chart { context, g in drawEye(&context, g, r, eye, image, bounds) }
            } else {
                message(L("Too few edges"), r.warnings.last ?? L("Expand the selection or check the channel."))
            }
            HStack(spacing: 16) {
                if let hover {
                    let scale = edge ? edgeRange(r) : data.eyeRange ?? edgeRange(r)
                    let u = 2 * hover.x - 1
                    let t = u * (data.edges?.radius ?? 1)
                    Text(edge ? timeValue(desk.frame.intervalS.map { $0 * t }, t) : compact(u, "UI"))
                    Text(compact(scale.upperBound - (scale.upperBound - scale.lowerBound) * hover.y, unit, digits: 6))
                        .foregroundStyle(DeskColor.accent)
                    Spacer()
                } else if !edge, let eye = r.eye {
                    Text(L("Eye height ") + compact(eye.eyeHeight, unit)).foregroundStyle(DeskColor.accent)
                    Text(L("Eye width ") + compact(eye.eyeWidthUI, "UI"))
                    Text(L("RMS jitter ") + (eye.jitterRmsS.map { compact($0, "s") } ?? compact(eye.jitterRmsUI, "UI")))
                    Spacer()
                    Text(eye.maskWindowSamples == 0 ? L("No samples in mask window") : L("{0} samples in mask", eye.maskHits))
                        .foregroundStyle(eye.maskHits == 0 && eye.maskWindowSamples > 0 ? DeskColor.accent : DeskColor.amber)
                } else {
                    Text(L("Aligned at 50% crossings · mean and extrema envelope"))
                    Spacer()
                    Text(L("10% / 90% reference lines")).foregroundStyle(DeskColor.muted)
                }
            }.font(mono(11.5)).lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 16).frame(height: 35)
                .background(DeskColor.raised)
        }
    }

    private func edgeRange(_ r: IntegrityReport) -> ClosedRange<Double> {
        (min(r.levels.minimum, r.levels.low) - 0.09 * r.swing)...(max(r.levels.maximum, r.levels.high) + 0.09 * r.swing)
    }

    private func amplitudeAxes(_ c: inout GraphicsContext, _ g: PlotGeometry, _ bounds: ClosedRange<Double>,
                               label: (Double) -> String) {
        g.grid(&c, rows: 4, columns: 8)
        for k in 0...4 {
            let u = Double(k) / 4
            g.label(compact(bounds.lowerBound + (bounds.upperBound - bounds.lowerBound) * u, unit, digits: 3),
                    g.left - 6, g.y(1 - u), &c, anchor: .trailing, size: 9)
        }
        for k in 0...8 {
            let u = Double(k) / 8
            g.label(label(2 * u - 1), g.x(u), g.y(1) + 14, &c, anchor: k == 0 ? .leading : k == 8 ? .trailing : .center)
        }
    }

    private func guide(_ v: CGFloat, _ g: PlotGeometry, _ c: inout GraphicsContext, _ color: Color) {
        var path = Path()
        path.move(to: CGPoint(x: g.left, y: v))
        path.addLine(to: CGPoint(x: g.x(1), y: v))
        c.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 0.9, dash: [4, 4]))
    }

    private func crosshair(_ c: inout GraphicsContext, _ g: PlotGeometry) {
        guard let hover else { return }
        let color = Color.white.opacity(0.56)
        guide(g.y(hover.y), g, &c, color)
        g.rule(g.x(hover.x), color: color, &c, dashed: true)
    }

    private func drawEye(_ c: inout GraphicsContext, _ g: PlotGeometry, _ r: IntegrityReport, _ e: EyeReport,
                         _ image: CGImage, _ bounds: ClosedRange<Double>) {
        func y(_ value: Double) -> CGFloat {
            g.y((bounds.upperBound - value) / (bounds.upperBound - bounds.lowerBound))
        }
        amplitudeAxes(&c, g, bounds) { compact($0, "UI") }
        for v in [r.levels.low, r.levels.middle, r.levels.high] { guide(y(v), g, &c, DeskColor.muted.opacity(0.45)) }
        g.rule(g.x(0.5), color: DeskColor.ink.opacity(0.3), &c, dashed: true)
        c.draw(Image(decorative: image, scale: 1).interpolation(.none), in: g.rect)
        let width = g.width * r.settings.maskWidthUI / 2
        let rect = CGRect(x: g.x(0.5) - width / 2, y: y(e.maskMaximum), width: width,
                          height: y(e.maskMinimum) - y(e.maskMaximum))
        let color = e.maskHits == 0 ? DeskColor.blue : DeskColor.amber
        c.fill(Path(rect), with: .color(color.opacity(0.09)))
        c.stroke(Path(rect), with: .color(color.opacity(0.95)), style: StrokeStyle(lineWidth: 1.3, dash: [5, 3]))
        if rect.width > 92 && rect.height > 26 {
            g.label("MASK", rect.midX, rect.midY, &c, color: color, size: 10.5, weight: .semibold)
        }
        crosshair(&c, g)
    }

    private func drawEdges(_ c: inout GraphicsContext, _ g: PlotGeometry, _ r: IntegrityReport, _ p: EdgeProfile) {
        let bounds = edgeRange(r)
        func y(_ v: Double) -> CGFloat { g.y((bounds.upperBound - v) / (bounds.upperBound - bounds.lowerBound)) }
        amplitudeAxes(&c, g, bounds) { u in
            let samples = u * p.radius
            return timeValue(desk.frame.intervalS.map { $0 * samples }, samples, digits: 3)
        }
        for v in [0.1, 0.9] { guide(y(r.levels.low + v * r.swing), g, &c, DeskColor.muted.opacity(0.65)) }
        g.rule(g.x(0.5), color: DeskColor.ink.opacity(0.3), &c, dashed: true)
        for (points, color) in [(p.rising, DeskColor.accent), (p.falling, DeskColor.blue)] where points.count > 1 {
            var line = Path(), area = Path()
            for i in points.indices {
                let u = g.x(Double(i) / Double(points.count - 1))
                let center = CGPoint(x: u, y: y(points[i].mean))
                let hi = CGPoint(x: u, y: y(points[i].maximum))
                if i == 0 { line.move(to: center); area.move(to: hi) }
                else { line.addLine(to: center); area.addLine(to: hi) }
            }
            for i in points.indices.reversed() {
                area.addLine(to: CGPoint(x: g.x(Double(i) / Double(points.count - 1)), y: y(points[i].minimum)))
            }
            area.closeSubpath()
            c.fill(area, with: .color(color.opacity(0.22)))
            c.stroke(line, with: .color(color), lineWidth: 1.65)
        }
        crosshair(&c, g)
    }

    private func message(_ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Label(title, systemImage: "waveform").font(.headline)
            Text(detail).font(.callout).foregroundStyle(DeskColor.muted)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

func timeValue(_ seconds: Double?, _ samples: Double?, digits: Int = 4) -> String {
    if let seconds { return compact(seconds, "s", digits: digits) }
    return compact(samples, L("samples"), digits: digits)
}

private struct PulseScale {
    let low, high, bottom, top: Double
    let unit: String
}

private enum PulseMetric: String, CaseIterable {
    case duty = "Duty cycle"
    case frequency = "Frequency"
    case period = "Period"
    case high = "High width"
    case low = "Low width"

    func limits(_ settings: PWMSettings, dt: Double?) -> [Double] {
        switch self {
        case .duty: return [settings.minDutyPercent, settings.maxDutyPercent]
        case .frequency:
            guard let target = settings.nominalHz else { return [] }
            let delta = target * settings.tolerancePercent / 100
            return [target - delta, target + delta]
        case .high: return [settings.minHighSamples * (dt ?? 1)]
        case .low: return [settings.minLowSamples * (dt ?? 1)]
        case .period: return []
        }
    }

    func stat(_ point: PWMTrend, dt: Double?) -> SignalStatistic {
        let s: SignalStatistic
        switch self {
        case .duty: return point.dutyPercent
        case .frequency: return point.frequencyHz ?? point.periodSamples
        case .period: s = point.periodSamples
        case .high: s = point.highSamples
        case .low: s = point.lowSamples
        }
        guard let dt else { return s }
        return .init(count: s.count, minimum: s.minimum * dt, maximum: s.maximum * dt,
                     mean: s.mean * dt, sigma: s.sigma * dt)
    }

    func scale(_ report: PWMReport, dt: Double?) -> PulseScale {
        let limits: SignalStatistic?
        switch self {
        case .duty:
            return PulseScale(low: report.dutyPercent?.minimum ?? 0, high: report.dutyPercent?.maximum ?? 100,
                              bottom: 0, top: 100, unit: "%")
        case .frequency: limits = report.frequencyHz
        case .period: limits = report.periodS ?? report.periodSamples
        case .high: limits = report.highS ?? report.highSamples
        case .low: limits = report.lowS ?? report.lowSamples
        }
        let lo = limits?.minimum ?? 0, hi = limits?.maximum ?? 1
        let pad = max(1e-300, max(abs(hi) * 0.005, (hi - lo) * 0.12))
        let bottom = max(0, lo - pad), top = (hi + pad).isFinite ? hi + pad : hi
        return PulseScale(low: lo, high: hi, bottom: bottom, top: top,
                          unit: self == .frequency ? "Hz" : dt == nil ? L("samples") : "s")
    }
}
