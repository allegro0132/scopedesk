import SwiftUI

private struct VectorLayout {
    let box: CGRect
    let trend: CGRect
    let split: CGFloat
    let span: Double
    let lower, upper: Double
    let count: Int

    init(_ size: CGSize, span: Double, trace: VectorTrace, nonnegative: Bool, phase: Bool) {
        self.span = span
        count = trace.count
        let panel = min(size.width * 0.435, size.height + 52)
        let side = max(1, min(panel - 50, size.height - 52))
        box = CGRect(x: (panel - side) / 2, y: 28 + (size.height - 51 - side) / 2, width: side, height: side)
        split = panel
        trend = CGRect(x: panel + 64, y: 36, width: max(1, size.width - panel - 86), height: max(1, size.height - 68))
        let maxY = trace.maximum ?? 1, minY = trace.minimum ?? 0
        if phase { lower = -180; upper = 180 }
        else if nonnegative { lower = 0; upper = maxY > 0 ? maxY * 1.08 : 1 }
        else {
            let delta = maxY - minY
            let border = max(abs(maxY), abs(minY)) * 0.01
            let margin = delta > 0 ? max(delta * 0.08, border) : (border > 0 ? border : 1)
            lower = minY - margin; upper = maxY + margin
        }
    }

    func position(_ i: Double, _ q: Double) -> CGPoint {
        CGPoint(x: box.midX + i / span * box.width * 0.5, y: box.midY - q / span * box.width * 0.5)
    }
    func sample(_ index: Int, _ value: Double) -> CGPoint {
        let x = trend.minX + trend.width * CGFloat(index) / CGFloat(max(1, count - 1))
        let y = trend.maxY - trend.height * ((value - lower) / (upper - lower))
        return CGPoint(x: x, y: y)
    }
    func hit(_ point: CGPoint, map: VectorPreview) -> Int? {
        guard count > 0 else { return nil }
        if trend.contains(point) {
            let u = (point.x - trend.minX) / trend.width
            return Int((u * CGFloat(count - 1)).rounded())
        }
        guard box.contains(point) else { return nil }
        return map.nearest(i: (point.x - box.midX) / box.width * 2 * span,
                           q: (box.midY - point.y) / box.height * 2 * span,
                           radius: max(12, Int(4800 / box.width)))
    }

    func axes(_ c: inout GraphicsContext, _ g: PlotGeometry, title: String, unit: String, factor: Double,
              countLabel: String, time: (Int) -> String) {
        let ink = DeskColor.ink, muted = DeskColor.muted
        g.label(title, 15, 15, &c, anchor: .leading, color: ink, size: 11, weight: .semibold)
        g.label("±" + compact(span, digits: 3), split - 14, 15, &c, anchor: .trailing)
        g.label(unit, split + 15, 15, &c, anchor: .leading, color: ink, size: 11, weight: .semibold)
        g.label(countLabel, trend.maxX, 15, &c, anchor: .trailing, color: muted, size: 11)
        var grid = Path(), axes = Path()
        grid.move(to: CGPoint(x: split, y: 0)); grid.addLine(to: CGPoint(x: split, y: g.height + 44))
        for i in 0...8 {
            let u = CGFloat(i) / 8, px = box.minX + u * box.width, py = box.minY + u * box.height
            grid.move(to: CGPoint(x: px, y: box.minY)); grid.addLine(to: CGPoint(x: px, y: box.maxY))
            grid.move(to: CGPoint(x: box.minX, y: py)); grid.addLine(to: CGPoint(x: box.maxX, y: py))
        }
        axes.move(to: CGPoint(x: box.minX, y: box.midY)); axes.addLine(to: CGPoint(x: box.maxX, y: box.midY))
        axes.move(to: CGPoint(x: box.midX, y: box.minY)); axes.addLine(to: CGPoint(x: box.midX, y: box.maxY))
        g.label("I", box.maxX + 10, box.midY, &c, color: DeskColor.accent, size: 11, weight: .semibold)
        g.label("Q", box.midX + 9, box.minY + 9, &c, color: DeskColor.blue, size: 11, weight: .semibold)
        for k in 0...4 {
            let u = CGFloat(k) / 4, px = trend.minX + u * trend.width, py = trend.minY + u * trend.height
            grid.move(to: CGPoint(x: px, y: trend.minY)); grid.addLine(to: CGPoint(x: px, y: trend.maxY))
            grid.move(to: CGPoint(x: trend.minX, y: py)); grid.addLine(to: CGPoint(x: trend.maxX, y: py))
            let value = upper - (upper - lower) * Double(u)
            let digits = max(abs(upper), abs(lower)) / (upper - lower) > 10 ? 6 : 4
            g.label(compact(value / factor, digits: digits), trend.minX - 7, py, &c, anchor: .trailing, size: 9.5)
            g.label(time(Int((u * CGFloat(max(0, count - 1))).rounded())), px, trend.maxY + 15, &c,
                    anchor: k == 0 ? .leading : k == 4 ? .trailing : .center)
        }
        c.stroke(grid, with: .color(.white.opacity(0.11)), lineWidth: 0.8)
        c.stroke(axes, with: .color(.white.opacity(0.28)), lineWidth: 1)
    }

    func curve(_ trace: VectorTrace, selected: Int, value: Double?, _ c: inout GraphicsContext) {
        var line = Path(), connected = false
        for bucket in trace.buckets {
            guard bucket.first >= 0 else { connected = false; continue }
            let low = sample(bucket.lowAt, bucket.low), high = sample(bucket.highAt, bucket.high)
            let a = bucket.lowAt <= bucket.highAt ? low : high
            let b = bucket.lowAt <= bucket.highAt ? high : low
            if connected && !bucket.gap { line.addLine(to: a) } else { line.move(to: a) }
            if bucket.lowAt != bucket.highAt { line.addLine(to: b) }
            connected = !bucket.gap
        }
        c.stroke(line, with: .color(DeskColor.accent.opacity(0.89)), style: StrokeStyle(lineWidth: 1.15, lineJoin: .round))
        let x = sample(selected, lower).x
        var cursor = Path()
        cursor.move(to: CGPoint(x: x, y: trend.minY)); cursor.addLine(to: CGPoint(x: x, y: trend.maxY))
        c.stroke(cursor, with: .color(DeskColor.amber.opacity(0.85)), style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
        if let value {
            let p = sample(selected, value)
            let dot = Path(ellipseIn: CGRect(x: p.x - 3.4, y: p.y - 3.4, width: 6.8, height: 6.8))
            c.fill(dot, with: .color(DeskColor.amber))
            c.stroke(dot, with: .color(DeskColor.well))
        }
    }
}

struct VectorPlot: View {
    @ObservedObject var desk: DeskModel
    let data: DeskPage.Analysis
    let preview: VectorPreview
    private var errors: Bool { data.vsa != nil && desk.radio.errorPlane }
    private var map: VectorPreview { errors ? data.errors ?? preview : preview }
    private var vsa: Bool { data.vsa != nil }
    private var trend: VectorTrace { desk.radio.trace(preview, vsa: vsa) }
    private var title: String {
        if let v = data.vsa { return errors ? L("Error vector · %") : v.settings.modulation.title + L(" · constellation") }
        return L("I/Q distribution · ") + (data.iq?.unit ?? "")
    }
    private var frequencyUnits: (factor: Double, unit: String) {
        guard data.iq?.sampleRateHz != nil, desk.radio.iqTrace == .frequency else { return (1, "Hz") }
        let extent = max(abs(trend.minimum ?? 0), abs(trend.maximum ?? 0))
        if extent >= 1e9 { return (1e9, "GHz") }
        if extent >= 1e6 { return (1e6, "MHz") }
        if extent >= 1e3 { return (1e3, "kHz") }
        return (1, "Hz")
    }
    private var yLabel: String {
        if vsa { return L(desk.radio.vsaTrace.rawValue) + (desk.radio.vsaTrace == .phase ? " · °" : " · %") }
        switch desk.radio.iqTrace {
        case .envelope: return L("Envelope · ") + (data.iq?.unit ?? "")
        case .frequency: return data.iq?.sampleRateHz == nil ? L("Normalized frequency · cycles/sample") : L("Instantaneous frequency · ") + frequencyUnits.unit
        case .phase: return L("Phase · °")
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            metrics
            DeskDivider()
            if let selected = desk.radio.index(data) {
                chart(selected)
                DeskDivider()
                detail(selected)
            } else {
                Spacer()
                Label(data.vsa?.warnings.first ?? L("No valid decisions"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(DeskColor.amber).padding(12)
                Text(L("Check symbol rate and modulation, select more samples or shorten the RRC span.")).foregroundStyle(DeskColor.muted)
                Spacer()
            }
        }
    }

    private var metrics: some View {
        HStack(spacing: 10) {
            if let iq = data.iq {
                RadioMetric(L("Envelope RMS"), compact(iq.envelopeRMS, iq.unit, digits: 5), DeskColor.accent)
                RadioMetric(L("Peak"), compact(iq.envelopePeak, iq.unit, digits: 5))
                RadioMetric("PAPR", radioDB(iq.paprDB))
                RadioMetric(L("Q / I gain"), radioDB(iq.qOverIDB))
                RadioMetric(L("Quadrature error"), compact(iq.quadratureErrorDeg, "°"))
                if iq.sampleRateHz == nil {
                    RadioMetric(L("Cycles/sample"), compact(iq.meanCyclesPerSample, digits: 5))
                } else { RadioMetric(L("Mean frequency"), compact(iq.meanFrequencyHz, "Hz", digits: 6), DeskColor.blue) }
            } else if let v = data.vsa {
                RadioMetric("EVM · RMS", compact(v.evmRMSPercent, "%", digits: 4), v.reliable ? DeskColor.accent : DeskColor.amber)
                RadioMetric(L("Peak EVM"), compact(v.evmPeakPercent, "%", digits: 4))
                RadioMetric("MER", radioDB(v.merDB))
                RadioMetric(L("Carrier offset"), compact(v.frequencyOffsetHz, "Hz", digits: 6), DeskColor.blue)
                RadioMetric(L("Phase error RMS"), compact(v.phaseErrorRMSDeg, "°"))
                RadioMetric(L("Magnitude error RMS"), compact(v.magnitudeErrorRMSPercent, "%"))
            }
        }.padding(.horizontal, 16).padding(.vertical, 9).background(DeskColor.panel.opacity(0.62))
    }

    private func chart(_ selected: Int) -> some View {
        GeometryReader { proxy in
            let axis = VectorLayout(proxy.size, span: map.span, trace: trend,
                                    nonnegative: vsa ? desk.radio.vsaTrace == .evm : desk.radio.iqTrace == .envelope,
                                    phase: !vsa && desk.radio.iqTrace == .phase)
            Canvas { c, size in
                let g = PlotGeometry(size)
                let count = "\(trend.count) " + (vsa ? L("symbols") : L("samples"))
                axis.axes(&c, g, title: title, unit: yLabel, factor: frequencyUnits.factor, countLabel: count, time: timeLabel)
                points(axis, selected, &c)
                axis.curve(trend, selected: selected, value: trendValue(selected), &c)
            }.contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onChanged { item in
                    if let hit = axis.hit(item.location, map: map) { desk.selectVector(hit) }
                })
                .accessibilityLabel(title + L(" and ") + yLabel + L(". Click the plot to select a sample."))
        }
    }

    private func timeLabel(_ index: Int) -> String {
        if vsa { return "#" + String(index) }
        if let rate = data.iq?.sampleRateHz { return compact(Double(index) / rate, "s", digits: 4) }
        return String(index + data.key.range.lowerBound)
    }

    private func trendValue(_ index: Int) -> Double? {
        if let v = data.vsa {
            let s = v.symbols[index]
            switch desk.radio.vsaTrace {
            case .evm: return s.evmPercent
            case .magnitude: return s.magnitudeErrorPercent
            case .phase: return s.phaseErrorDeg
            }
        }
        if let r = data.iq {
            let p = r.point(r.firstSample + index)
            switch desk.radio.iqTrace {
            case .envelope: return p.magnitude
            case .frequency: return p.frequencyHz ?? p.cyclesPerSample
            case .phase: return p.phaseDeg
            }
        }
        return nil
    }

    private func points(_ axis: VectorLayout, _ selected: Int, _ c: inout GraphicsContext) {
        var layer = c
        layer.clip(to: Path(axis.box))
        if let density = map.density {
            layer.draw(Image(decorative: density, scale: 1).interpolation(.high), in: axis.box)
        }
        func circle(_ p: CGPoint, _ radius: CGFloat) -> Path {
            Path(ellipseIn: CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
        }
        var picked: CGPoint
        if let v = data.vsa {
            let s = v.symbols[selected]
            if errors {
                let k = 100 / (v.referenceRMS ?? 1)
                picked = axis.position((s.i - s.idealI) * k, (s.q - s.idealQ) * k)
                if let rms = v.evmRMSPercent {
                    let p = CGPoint(x: axis.box.midX, y: axis.box.midY)
                    layer.stroke(circle(p, rms / axis.span * axis.box.width * 0.5),
                                 with: .color(DeskColor.accent.opacity(0.85)), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                }
            } else {
                var ideals = Path()
                for ideal in v.settings.modulation.constellation {
                    let p = axis.position(ideal.i, ideal.q)
                    let arm: CGFloat = v.settings.modulation == .qam256 ? 2.8 : 4.2
                    ideals.move(to: CGPoint(x: p.x - arm, y: p.y)); ideals.addLine(to: CGPoint(x: p.x + arm, y: p.y))
                    ideals.move(to: CGPoint(x: p.x, y: p.y - arm)); ideals.addLine(to: CGPoint(x: p.x, y: p.y + arm))
                }
                layer.stroke(ideals, with: .color(DeskColor.blue.opacity(0.85)), lineWidth: 0.95)
                var actual = Path()
                for n in stride(from: 0, to: v.symbolCount, by: max(1, v.symbolCount / 2048)) {
                    let dot = v.symbols[n]
                    actual.addPath(circle(axis.position(dot.i, dot.q), 1.35))
                }
                layer.fill(actual, with: .color(DeskColor.accent.opacity(0.86)))
                picked = axis.position(s.i, s.q)
                var vector = Path()
                vector.move(to: axis.position(s.idealI, s.idealQ))
                vector.addLine(to: picked)
                layer.stroke(vector, with: .color(DeskColor.amber), lineWidth: 1.5)
            }
        } else if let iq = data.iq {
            let index = selected + iq.firstSample
            let sample = iq.components(index)
            picked = axis.position(sample.i, sample.q)
            if desk.radio.showTrajectory {
                var path = Path()
                let end = min(index + 64, iq.firstSample + iq.samplesUsed - 1)
                for k in max(iq.firstSample, end - 128)...end {
                    let p = iq.components(k)
                    if path.isEmpty { path.move(to: axis.position(p.i, p.q)) }
                    else { path.addLine(to: axis.position(p.i, p.q)) }
                }
                layer.stroke(path, with: .color(DeskColor.accent.opacity(0.80)), lineWidth: 0.9)
            }
            var radius = Path()
            radius.move(to: axis.position(0, 0)); radius.addLine(to: picked)
            layer.stroke(radius, with: .color(DeskColor.amber.opacity(0.65)), lineWidth: 1)
        } else { return }
        layer.stroke(circle(picked, 6), with: .color(DeskColor.amber), lineWidth: 1.45)
        layer.fill(circle(picked, 1.85), with: .color(DeskColor.amber))
    }

    private func detail(_ selected: Int) -> some View {
        HStack(spacing: 12) {
            if let v = data.vsa {
                let s = v.symbols[selected]
                Text(errors ? L("Dashed · RMS") : L("+ Ideal")).foregroundStyle(errors ? DeskColor.accent : DeskColor.blue)
                Text("#\(selected)").foregroundStyle(DeskColor.amber)
                Text(L("Decision {0}", s.decision))
                Text("EVM " + compact(s.evmPercent, "%", digits: 5))
            } else if let iq = data.iq {
                let p = iq.point(iq.firstSample + selected)
                Text("#\(p.sample)").foregroundStyle(DeskColor.amber)
                Text("I " + compact(p.i, iq.unit))
                Text("Q " + compact(p.q, iq.unit))
                Text("φ " + compact(p.phaseDeg, "°"))
            }
            if let sample = desk.selectedVectorSample, let origin = try? RFOrigin(desk.frame) {
                Text(L("Source ") + compact(origin.sourceSample(sample), digits: 11))
                    .foregroundStyle(DeskColor.muted)
            }
            Spacer(minLength: 2)
            Button(L("Time")) { desk.locateVector() }.disabled(desk.locked)
            if desk.hasDDC {
                Button(L("Locate input")) { desk.returnToInput(at: desk.selectedVectorSample) }.disabled(desk.locked)
            }
        }.buttonStyle(.plain).lineLimit(1).font(mono(11, .medium)).minimumScaleFactor(0.77)
            .padding(.horizontal, 15).frame(height: 34)
    }
}
