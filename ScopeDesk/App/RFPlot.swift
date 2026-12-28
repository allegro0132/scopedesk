import SwiftUI

struct RadioMetric: View {
    let name, value: String
    let color: Color

    init(_ name: String, _ value: String, _ color: Color = DeskColor.ink) {
        self.name = name
        self.value = value
        self.color = color
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(DeskColor.muted)
            Text(value).font(mono(16, .semibold)).foregroundStyle(color)
                .minimumScaleFactor(0.64).textSelection(.enabled)
        }.lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
    }
}

func radioDB(_ value: Double?, _ unit: String = "dB") -> String {
    guard let value, value.isFinite else { return "—" }
    return String(format: "%.2f", value) + (unit.isEmpty ? "" : " " + unit)
}

private struct RFLayout {
    let grid: PlotGeometry
    let bins: Range<Int>
    let top: Double
    let depth: Double
    let trace, water: CGRect
    let rows: Int
    let ticks: [RadioTick]
    let relativeAxis: Bool
    let report: RFReport
    let scale: RFScale
    let markerA, markerB: Int?
    let maxHold, minHold: Bool

    init(_ size: CGSize, _ report: RFReport, _ preview: RFPreview, _ options: DeskRadio, _ center: Double) {
        self.report = report
        let g = PlotGeometry(size), range = options.range(report)
        grid = g
        bins = range
        scale = options.scale
        markerA = options.bin(.a, report)
        markerB = options.bin(.b, report)
        maxHold = options.showMax
        minHold = options.showMin
        let index = maxHold ? preview.high : preview.mean
        var maximum = index.samples[index.extrema(range).high]
        if !maxHold, options.showHeldMean, let mean = preview.heldMean {
            maximum = max(maximum, mean.samples[mean.extrema(range).high])
        }
        let high = report.level(maximum, scale: options.scale) ?? -20
        let auto = ceil((high + 0.08 * options.spanDB) / 5) * 5
        top = options.referenceDB.flatMap { $0.isFinite ? min(1e5, max(-1e5, $0)) : nil } ?? auto
        depth = options.spanDB
        let mode = preview.image == nil ? RFDisplay.trace : options.display
        switch mode {
        case .both:
            let height = max(1, (g.height - 9) * 0.66)
            trace = CGRect(x: g.left, y: g.top, width: g.width, height: height)
            water = CGRect(x: g.left, y: g.top + height + 9, width: g.width, height: max(1, g.height - height - 9))
        case .trace, .zero: trace = g.rect; water = .zero
        case .waterfall: trace = .zero; water = g.rect
        }
        let span = report.binHz * Double(range.count - 1)
        let first = report.frequencyHz(range.lowerBound)
        // At a very narrow zoom, show offsets so two different ticks
        // cannot have the same rounded absolute frequency.
        relativeAxis = abs(center) / span > 1e5 || !(center + first).isFinite
        ticks = RadioTick.ticks(start: relativeAxis ? first : center + first, span: span, width: g.width)
        rows = trace.height < 178 ? 4 : (trace.height < 255 ? 5 : 8)
    }

    func x(_ bin: Int) -> CGFloat { grid.x(Double(bin - bins.lowerBound) / Double(bins.count - 1)) }
    func y(_ power: Double) -> CGFloat {
        let v = report.level(power, scale: scale) ?? top - depth
        return trace.minY + trace.height * min(1, max(0, (top - v) / depth))
    }
    func bin(_ point: CGPoint) -> Int {
        bins.lowerBound + Int((grid.fraction(point) * Double(bins.count - 1)).rounded())
    }
    func row(_ point: CGPoint) -> Int? {
        guard water.height > 0, water.contains(point), report.waterfall.rows > 0 else { return nil }
        let u = (point.y - water.minY) / water.height
        return min(report.waterfall.rows - 1, Int(u * Double(report.waterfall.rows)))
    }
    func axes(_ c: inout GraphicsContext) {
        var lines = Path()
        for tick in ticks {
            let p = grid.x(tick.fraction)
            if trace.height > 0 {
                lines.move(to: CGPoint(x: p, y: trace.minY))
                lines.addLine(to: CGPoint(x: p, y: trace.maxY))
            }
            let label = (relativeAxis ? "Δ " : "") + compact(tick.value, "Hz", digits: tick.digits)
            let half = CGFloat(label.count) * 3.15
            grid.label(label, min(grid.rect.maxX - half, max(grid.left + half, p)), grid.rect.maxY + 14, &c)
        }
        guard trace.height > 0 else { return }
        lines.addRect(trace)
        for k in 0...rows {
            let u = Double(k) / Double(rows), p = trace.minY + trace.height * u
            lines.move(to: CGPoint(x: trace.minX, y: p))
            lines.addLine(to: CGPoint(x: trace.maxX, y: p))
            grid.label(compact(top - depth * u, digits: 5), trace.minX - 8, p, &c, anchor: .trailing)
        }
        c.stroke(lines, with: .color(.white.opacity(0.11)), lineWidth: 0.8)
    }

    func highlight(_ band: RFBand, color: Color, _ c: inout GraphicsContext) {
        let first = max(bins.lowerBound, band.firstBin)
        let last = min(bins.upperBound - 1, band.lastBin)
        guard first <= last, !trace.isEmpty else { return }
        let area = CGRect(x: x(first), y: trace.minY, width: max(1, x(last) - x(first)), height: trace.height)
        c.fill(Path(area), with: .color(color.opacity(0.065)))
        var bounds = Path()
        for p in [area.minX, area.maxX] {
            bounds.move(to: CGPoint(x: p, y: area.minY))
            bounds.addLine(to: CGPoint(x: p, y: area.maxY))
        }
        c.stroke(bounds, with: .color(color.opacity(0.34)), style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
    }

    func curve(_ index: PeakIndex, color: Color, primary: Bool, _ c: inout GraphicsContext) {
        var path = Path()
        for pair in index.envelope(bins, bins: Int(grid.width * 1.25)) {
            let p = CGPoint(x: x(pair.first), y: y(index.samples[pair.first]))
            if path.isEmpty { path.move(to: p) } else { path.addLine(to: p) }
            if pair.last != pair.first { path.addLine(to: CGPoint(x: x(pair.last), y: y(index.samples[pair.last]))) }
        }
        if primary {
            var fill = path
            fill.addLine(to: CGPoint(x: trace.maxX, y: trace.maxY))
            fill.addLine(to: CGPoint(x: trace.minX, y: trace.maxY))
            fill.closeSubpath()
            c.fill(fill, with: .linearGradient(Gradient(colors: [color.opacity(0.22), color.opacity(0.02)]),
                startPoint: CGPoint(x: 0, y: trace.minY), endPoint: CGPoint(x: 0, y: trace.maxY)))
        }
        c.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: primary ? 1.35 : 0.95, lineJoin: .round))
    }

    func marker(_ bin: Int?, name: String, color: Color, _ c: inout GraphicsContext) {
        guard let bin, bins.contains(bin) else { return }
        let p = x(bin)
        grid.rule(p, color: color.opacity(0.54), &c, dashed: true)
        let y0 = trace.height > 0 ? y(report.meanPower[bin]) : water.minY + 15
        if trace.height > 0 {
            let dot = Path(ellipseIn: CGRect(x: p - 3.3, y: y0 - 3.3, width: 6.6, height: 6.6))
            c.fill(dot, with: .color(color))
        }
        let adjacent = name == "B" && markerA.map { abs(x($0) - p) < 20 } == true
        let yText = y0 < grid.top + 15 || adjacent ? y0 + 13 : y0 - 13
        grid.label(name, p, min(grid.rect.maxY - 6, yText), &c, color: color, size: 12, weight: .bold)
    }
}

struct RFPlot: View {
    @ObservedObject var desk: DeskModel
    let report: RFReport
    let preview: RFPreview
    @State private var cursor: Int?
    @State private var row: Int?
    @State private var drag: ClosedRange<Int>?

    private var hz: Double { desk.radioCenter }
    private var unit: String { desk.radio.levelUnit(report) }
    private var grid: RFWaterfall { report.waterfall }
    private var a: Int? { desk.radio.bin(.a, report) }
    private var b: Int? { desk.radio.bin(.b, report) }

    var body: some View {
        VStack(spacing: 0) {
            readouts
            DeskDivider()
            GeometryReader { geometry in
                let layout = RFLayout(geometry.size, report, preview, desk.radio, hz)
                Canvas { c, _ in
                    layout.axes(&c)
                    if !layout.trace.isEmpty {
                        if let channel = report.channel {
                            if let lower = channel.lower { layout.highlight(lower, color: DeskColor.blue, &c) }
                            if let upper = channel.upper { layout.highlight(upper, color: DeskColor.blue, &c) }
                            layout.highlight(channel.main, color: DeskColor.accent, &c)
                        }
                        if report.settings.lowHz != nil || report.settings.highHz != nil {
                            layout.highlight(report.band, color: DeskColor.amber, &c)
                        }
                        if layout.minHold { layout.curve(preview.low, color: DeskColor.blue.opacity(0.66), primary: false, &c) }
                        if layout.maxHold { layout.curve(preview.high, color: DeskColor.amber.opacity(0.78), primary: false, &c) }
                        if desk.radio.showHeldMean, let held = preview.heldMean {
                            layout.curve(held, color: DeskColor.holdMean, primary: false, &c)
                        }
                        layout.curve(preview.mean, color: DeskColor.accent, primary: true, &c)
                    }
                    if !layout.water.isEmpty, let image = preview.image { waterfall(image, layout, &c) }
                    layout.marker(layout.markerA, name: "A", color: DeskColor.amber, &c)
                    layout.marker(layout.markerB, name: "B", color: DeskColor.blue, &c)
                    if let cursor, layout.bins.contains(cursor) {
                        layout.grid.rule(layout.x(cursor), color: DeskColor.ink.opacity(0.55), &c)
                    }
                    if let drag {
                        let range = CGRect(x: layout.x(drag.lowerBound), y: layout.grid.top,
                                           width: layout.x(drag.upperBound) - layout.x(drag.lowerBound),
                                           height: layout.grid.height)
                        c.fill(Path(range), with: .color(DeskColor.accent.opacity(0.13)))
                        c.stroke(Path(range), with: .color(DeskColor.accent.opacity(0.8)))
                    }
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    if case .active(let point) = phase, layout.grid.rect.contains(point) {
                        cursor = layout.bin(point)
                        row = layout.row(point)
                    } else { cursor = nil; row = nil }
                }
                .onTapGesture(count: 2) { desk.radio.zoom = nil }
                .simultaneousGesture(DragGesture(minimumDistance: 0)
                    .onChanged { event in
                        guard layout.grid.rect.contains(event.startLocation) else { return }
                        let start = layout.bin(event.startLocation), end = layout.bin(event.location)
                        if abs(event.translation.width) >= 5 { drag = min(start, end)...max(start, end) }
                    }
                    .onEnded { event in
                        defer { drag = nil }
                        guard layout.grid.rect.contains(event.startLocation) else { return }
                        if let drag, layout.bins.contains(drag.lowerBound), layout.bins.contains(drag.upperBound),
                           drag.upperBound > drag.lowerBound, abs(event.translation.width) >= 5 {
                            desk.radio.zoom = report.frequencyHz(drag.lowerBound)...report.frequencyHz(drag.upperBound)
                        } else {
                            desk.radio.mark(layout.bin(event.location), report)
                            desk.radio.waterfallRow = layout.row(event.location)
                        }
                    })
                .accessibilityLabel(L("Spectrum and waterfall. Click to place a marker, drag to zoom, double-click to reset."))
            }
            DeskDivider()
            markers
        }
        .deskOnChange(of: report.fftSize) { _ in cursor = nil; row = nil; drag = nil }
    }

    private var readouts: some View {
        HStack(spacing: 10) {
            RadioMetric(L("RBW"), compact(report.rbwHz, "Hz", digits: 5))
            if let hold = preview.hold {
                RadioMetric(L("Multi-page hold"), hold.traces.frames == 1 ? L("1 page") : L("{0} pages", hold.traces.frames), DeskColor.amber)
            } else {
                RadioMetric(L("Segments"), report.segmentCount == 1 ? L("1 frame") : L("{0} frames", report.segmentCount))
            }
            if let channel = report.channel {
                RadioMetric(L("Channel power"), radioDB(report.level(channel.main.power), report.levelUnit), DeskColor.accent)
                RadioMetric(L("Lower adj."), radioDB(channel.lowerDBc, "dBc"))
                RadioMetric(L("Upper adj."), radioDB(channel.upperDBc, "dBc"))
            } else {
                RadioMetric(L("Band power"), radioDB(report.level(report.band.power), report.levelUnit), DeskColor.accent)
                RadioMetric(L("In-band RMS"), compact(report.band.rms, report.unit, digits: 5))
                RadioMetric(L("Main peak"), compact(report.peak.map { hz + $0.frequencyHz }, "Hz", digits: 7), DeskColor.amber)
            }
            RadioMetric("OBW · " + compact(report.settings.occupiedPercent) + "%",
                        compact(report.occupied?.widthHz, "Hz", digits: 5))
        }.padding(.horizontal, 16).padding(.vertical, 9).background(DeskColor.panel.opacity(0.62))
    }

    private func waterfall(_ image: CGImage, _ layout: RFLayout, _ c: inout GraphicsContext) {
        let g = layout.grid, area = layout.water
        let pixel = area.width / CGFloat(layout.bins.count - 1)
        let origin = area.minX - pixel * (Double(layout.bins.lowerBound) + 0.5)
        let destination = CGRect(x: origin, y: area.minY, width: pixel * CGFloat(report.binCount), height: area.height)
        var clipped = c
        clipped.clip(to: Path(area))
        clipped.draw(Image(decorative: image, scale: 1).interpolation(.none), in: destination)
        let rows = grid.rows
        let dy = area.height / Double(rows)
        let count = min(rows, max(2, min(6, Int(area.height / 32))))
        for k in 0..<count {
            let r = k * (rows - 1) / max(1, count - 1)
            let y = min(area.maxY - 6, max(area.minY + 6, area.minY + (CGFloat(r) + 0.5) * dy))
            g.label(compact(grid.timeS(r), "s", digits: 3), area.minX - 7, y, &c, anchor: .trailing, size: 9)
        }
        if let r = row ?? desk.radio.waterfallRow, (0..<rows).contains(r) {
            let y = area.minY + (CGFloat(r) + 0.5) * dy
            clipped.fill(Path(CGRect(x: area.minX, y: y - 0.5, width: area.width, height: 1)), with: .color(.white))
        }
        let palette = [Color(red: 0.04, green: 0.1, blue: 0.21), Color(red: 0.10, green: 0.36, blue: 0.63),
                       Color(red: 0, green: 0.69, blue: 0.75), DeskColor.accent, .yellow, .orange, .white]
        let strip = CGRect(x: area.maxX + 6, y: area.minY, width: 4, height: area.height)
        c.fill(Path(strip), with: .linearGradient(Gradient(colors: palette),
            startPoint: CGPoint(x: strip.midX, y: strip.maxY), endPoint: CGPoint(x: strip.midX, y: strip.minY)))
    }

    private func markerLabel(_ name: String, _ bin: Int?, _ color: Color) -> some View {
        let value = bin.map { frequency($0) + "  " +
            radioDB(report.level(report.meanPower[$0], scale: desk.radio.scale), "") } ?? "—"
        return Text(name + "  " + value).foregroundStyle(color)
    }

    private func frequency(_ bin: Int) -> String {
        let f = report.frequencyHz(bin)
        if abs(hz) / report.binHz > 1e13 { return "Δ " + compact(f, "Hz", digits: 10) }
        let digits = abs(hz) / report.binHz > 1e7 ? 14 : 9
        return compact(hz + f, "Hz", digits: digits)
    }

    @ViewBuilder private var markers: some View {
        HStack(spacing: 12) {
            Picker(L("Place marker"), selection: $desk.radio.marker) {
                ForEach(RFMarker.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.labelsHidden().pickerStyle(.segmented).frame(width: 70).controlSize(.small)
            if let cursor, report.meanPower.indices.contains(cursor) {
                Text(frequency(cursor))
                if let row, (0..<grid.rows).contains(row), grid.columns > 0 {
                    let col = ((cursor + 1) * grid.columns - 1) / report.binCount
                    let p = grid.power[row * grid.columns + col]
                    Text("t + " + compact(grid.timeS(row), "s", digits: 5))
                    Text(L("Cell peak ") + radioDB(report.level(p, scale: desk.radio.scale), unit)).foregroundStyle(DeskColor.accent)
                    Text(L("Color 0…−90 dB")).foregroundStyle(DeskColor.muted)
                } else {
                    Text(radioDB(report.level(report.meanPower[cursor], scale: desk.radio.scale), unit))
                        .foregroundStyle(DeskColor.accent)
                    if let hold = preview.hold {
                        Text("MAX " + radioDB(report.level(hold.traces.maxPower[cursor], scale: desk.radio.scale), unit))
                            .foregroundStyle(DeskColor.amber)
                        Text(L("Held ") + radioDB(report.level(hold.traces.meanPower[cursor], scale: desk.radio.scale), unit))
                            .foregroundStyle(DeskColor.holdMean)
                    } else {
                        Text("Δf " + compact(report.binHz, "Hz")).foregroundStyle(DeskColor.muted)
                    }
                }
            } else {
                Text(unit).foregroundStyle(DeskColor.muted)
                markerLabel("A", a, DeskColor.amber)
                markerLabel("B", b, DeskColor.blue)
                if let a, let b {
                    let df = report.frequencyHz(b) - report.frequencyHz(a)
                    let delta = report.level(report.meanPower[b]).flatMap { y in report.level(report.meanPower[a]).map { y - $0 } }
                    Text("Δ " + compact(df, "Hz", digits: 6) + "  " + radioDB(delta))
                }
            }
            Spacer(minLength: 2)
            if let row = desk.radio.waterfallRow, (0..<grid.rows).contains(row) {
                Button(L("Show in time")) { desk.locateWaterfall() }.buttonStyle(.plain)
                    .foregroundStyle(DeskColor.accent).disabled(desk.locked)
            } else {
                Button(L("Find peaks")) { desk.radio.markerA = nil; desk.radio.markerB = nil; desk.radio.zoom = nil }
                    .buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            }
        }.lineLimit(1).font(mono(11, .medium)).minimumScaleFactor(0.76)
            .padding(.horizontal, 14).frame(height: 34)
    }
}
