import SwiftUI

struct AnalysisPlot: View {
    @ObservedObject var desk: DeskModel
    @State private var hover: Double?
    @State private var focus = true
    @State private var drag: ClosedRange<Double>?

    var body: some View {
        VStack(spacing: 0) {
            if desk.plot.meter, let data = desk.displayedMeter {
                MeterPlot(desk: desk, data: data)
            } else if let error = desk.analysisError {
                Spacer()
                Label(error, systemImage: "info.circle").foregroundStyle(DeskColor.muted)
                Spacer()
            } else if let data = desk.current {
                switch desk.plot {
                case .rf:
                    if let report = data.rf, let preview = data.rfPreview {
                        if desk.radio.display == .zero {
                            RFTimePlot(desk: desk, report: report, index: preview.powerTrend)
                        } else {
                            RFPlot(desk: desk, report: report, preview: preview)
                        }
                    }
                case .iq, .vsa:
                    if let preview = data.vectors { VectorPlot(desk: desk, data: data, preview: preview) }
                case .audio:
                    if let report = data.audio, let peaks = data.audioPeaks {
                        AudioPlot(desk: desk, report: report, peaks: peaks)
                    }
                case .spectrum:
                    if let spectrum = data.spectrum { spectrumView(spectrum, band: data.band) }
                case .histogram:
                    if let h = data.histogram { histogramView(h) }
                case .xy: phaseView(data)
                case .pwm, .integrity: SignalPlot(desk: desk, data: data)
                case .time, .logic, .dmm, .counter: EmptyView()
                }
            } else {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func plot(onSelect: ((Double, Double) -> Void)? = nil,
                      _ render: @escaping (inout GraphicsContext, PlotGeometry) -> Void) -> some View {
        GeometryReader { geometry in
            let g = PlotGeometry(geometry.size)
            Canvas { context, _ in
                g.grid(&context, rows: 4)
                render(&context, g)
                if let drag, onSelect != nil {
                    let selection = CGRect(x: g.x(drag.lowerBound), y: g.top,
                                           width: g.x(drag.upperBound) - g.x(drag.lowerBound), height: g.height)
                    context.fill(Path(selection), with: .color(DeskColor.accent.opacity(0.2)))
                    context.stroke(Path(selection), with: .color(DeskColor.accent.opacity(0.65)))
                }
                if let hover, desk.plot != .xy {
                    g.rule(g.x(hover), color: DeskColor.ink.opacity(0.62), &context, dashed: true)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase, g.rect.contains(p) { hover = g.fraction(p) } else { hover = nil }
            }
            .gesture(DragGesture(minimumDistance: 4).onChanged { value in
                guard onSelect != nil, g.rect.contains(value.startLocation) else { return }
                let a = g.fraction(value.startLocation), b = g.fraction(value.location)
                drag = min(a, b)...max(a, b)
            }.onEnded { _ in
                if let drag { onSelect?(drag.lowerBound, drag.upperBound) }
                drag = nil
            })
        }
    }

    private func axes(_ context: inout GraphicsContext, _ g: PlotGeometry, x: (Double) -> String, y: (Double) -> String) {
        for i in 0...5 {
            let u = Double(i) / 5
            g.label(x(u), g.x(u), g.y(1) + 14, &context, anchor: i == 5 ? .trailing : i == 0 ? .leading : .center)
        }
        for i in 0...4 {
            let u = Double(i) / 4
            g.label(y(u), g.left - 7, g.y(1 - u), &context, anchor: .trailing, size: 9)
        }
    }

    private func spectrumView(_ spec: TraceSpectrum, band: SpectralBand?) -> some View {
        let color = DeskColor.trace(desk.primary)
        let unit = desk.page.unit(desk.primary)
        let format = displayUnit(unit)
        let values = spec.amplitudes
        let autoEnd = focus && !spec.peaks.isEmpty && desk.frequencyRange == nil
            ? min(values.count - 1, max(32, (spec.peaks.first?.bin ?? 1) * 4)) : values.count - 1
        let start = min(band?.firstBin ?? 0, values.count - 2)
        let end = max(band?.lastBin ?? autoEnd, start + 1)
        let span = end - start
        let ceiling = max(values[start...end].max() ?? 0, 1e-260)
        let logarithmic = desk.logarithmic
        let top = logarithmic ? 20 * log10(ceiling) + 6 : ceiling * 1.13
        let bottom = logarithmic ? top - 120 : 0
        let selected = hover.map { start + Int(($0 * Double(span)).rounded()) }
        return VStack(spacing: 0) {
            plot(onSelect: { a, b in
                let left = start + Int((a * Double(span)).rounded())
                let right = start + Int((b * Double(span)).rounded())
                if right > left { desk.frequencyRange = (Double(left) * spec.binHz)...(Double(right) * spec.binHz) }
            }) { context, g in
                axes(&context, g, x: { compact((Double(start) + $0 * Double(span)) * spec.binHz, "Hz", digits: 6) },
                     y: { compact((bottom + $0 * (top - bottom)) * (logarithmic ? 1:format.gain), digits: 3) })
                var path = Path()
                let buckets = min(max(1, Int(g.width)), span + 1)
                for j in 0..<buckets {
                    let lo = start + (span + 1) * j / buckets
                    let hi = start + (span + 1) * (j + 1) / buckets
                    var peak = lo
                    for k in lo..<hi where values[k] > values[peak] { peak = k }
                    let magnitude = logarithmic ? 20 * log10(max(1e-300, values[peak])) : values[peak]
                    let y = g.y(min(1, max(0, (top - magnitude) / (top - bottom))))
                    let p = CGPoint(x: g.x(Double(peak - start) / Double(span)), y: y)
                    if j == 0 { path.move(to: p) } else { path.addLine(to: p) }
                }
                context.stroke(path, with: .color(color), lineWidth: 1.4)
                path.addLine(to: CGPoint(x: g.x(1), y: g.y(1)))
                path.addLine(to: CGPoint(x: g.left, y: g.y(1)))
                path.closeSubpath()
                context.fill(path, with: .color(color.opacity(0.12)))
                for (k, peak) in spec.peaks.prefix(3).enumerated() where (start...end).contains(peak.bin) {
                    let x = g.x(Double(peak.bin - start) / Double(span))
                    let v = logarithmic ? 20 * log10(max(1e-300, peak.amplitude)) : peak.amplitude
                    let y = g.y((top - v) / (top - bottom))
                    if y <= g.y(1) {
                        context.fill(Path(ellipseIn: CGRect(x: x - 3, y: y - 3, width: 6, height: 6)), with: .color(color))
                        g.label("#" + String(k + 1), x, max(9, y - 12), &context, color: color, weight: .bold)
                    }
                }
            }
            HStack(spacing: 16) {
                if let selected {
                    Text("k \(selected)")
                    Text(compact(Double(selected) * spec.binHz, "Hz", digits: 6))
                    Text(compact(values[selected], unit, digits: 6)).foregroundStyle(color)
                } else {
                    Text(L("{0} samples · FFT {1}", spec.sampleCount, spec.fftSize))
                        #if os(iOS)
                        .accessibilityIdentifier("pad.fft")
                        #endif
                    Text("Δf " + compact(spec.binHz, "Hz"))
                    Text(logarithmic ? "dB re " + amplitudeReference(unit) : L("Linear peak ") + format.label)
                }
                Spacer()
                if desk.frequencyRange != nil {
                    Button(L("Reset band")) { desk.frequencyRange = nil; focus = false }
                } else {
                    Button(focus ? L("Full span") : L("Zoom to peak")) { focus.toggle() }.disabled(spec.peaks.isEmpty)
                }
            }.font(mono(11)).controlSize(.small).padding(.horizontal, 16).frame(height: 37)
            HStack(spacing: 20) {
                if let band {
                    Text(compact(band.lowHz, "Hz", digits: 6) + " … " + compact(band.highHz, "Hz", digits: 6))
                    Text("RMS " + compact(band.rms, unit, digits: 6)).foregroundStyle(color)
                    if let peak = band.peak { Text(L("Strongest bin ") + compact(peak.frequencyHz, "Hz", digits: 6)) }
                } else {
                    if spec.peaks.isEmpty { Text(L("No spectral peak found")).foregroundStyle(DeskColor.muted) }
                    ForEach(Array(spec.peaks.prefix(3).enumerated()), id: \.offset) { k, peak in
                        Text("#\(k + 1)").foregroundStyle(color)
                        Text(compact(peak.frequencyHz, "Hz") + "  " + compact(peak.amplitude, unit))
                    }
                }
                Spacer(minLength: 0)
            }
            .font(mono(11)).minimumScaleFactor(0.78).lineLimit(1).frame(height: 32)
            .padding(.horizontal, 16).background(DeskColor.raised)
        }
    }

    private func histogramView(_ h: TraceHistogram) -> some View {
        let unit = desk.page.unit(desk.primary)
        let n = h.counts.count
        let maxCount = max(1, h.counts.max() ?? 1)
        let span = h.maximum - h.minimum
        let selected = hover.map { min(n - 1, Int($0 * Double(n))) }
        let color = DeskColor.trace(desk.primary)
        return VStack(spacing: 0) {
            plot { context, g in
                axes(&context, g, x: { compact(h.minimum + $0 * span, unit) },
                     y: { String(Int(($0 * Double(maxCount)).rounded())) })
                let width = g.width / CGFloat(n)
                for (i, count) in h.counts.enumerated() where count > 0 {
                    let height = g.height * CGFloat(count) / CGFloat(maxCount)
                    let bar = CGRect(x: g.left + CGFloat(i) * width, y: g.y(1) - height,
                                     width: max(0.7, width - 1), height: height)
                    context.fill(Path(bar), with: .color(selected == i ? .white : color.opacity(0.8)))
                }
            }
            HStack {
                Text(L("{0} bins   Δ ", n) + compact(span / Double(n), unit))
                Spacer()
                if let i = selected {
                    Text(compact(h.minimum + Double(i) * span / Double(n), unit) + " … " +
                         compact(h.minimum + Double(i + 1) * span / Double(n), unit))
                    Text(sampleCountText(h.counts[i])).foregroundStyle(color)
                } else {
                    Text(L("Peak count {0}", maxCount)).foregroundStyle(color)
                }
            }.font(mono(12)).padding(16)
        }
    }

    @ViewBuilder private func phaseView(_ data: DeskPage.Analysis) -> some View {
        let key = data.key
        if key.channel == key.other || desk.channels.count < 2 {
            Spacer()
            Text(L("Select two distinct channels in the analysis panel.")).foregroundStyle(DeskColor.muted)
            Spacer()
        } else if let x = desk.page.index(key.channel)?.samples, let y = desk.page.index(key.other)?.samples,
                  let mx = data.metrics[key.channel], let my = data.metrics[key.other] {
            let dx = max(mx.peakToPeak, 1e-280) * 1.18
            let dy = max(my.peakToPeak, 1e-280) * 1.18
            let points = key.range
            let density = desk.xyDensity || points.count > 32_768
            plot { context, g in
                axes(&context, g, x: { compact(mx.midLevel + ($0 - 0.5) * dx, desk.page.unit(key.channel)) },
                     y: { compact(my.midLevel + ($0 - 0.5) * dy,desk.page.unit(key.other), digits: 3) })
                if density, let image = data.phaseImage {
                    context.draw(Image(decorative: image, scale: 1).interpolation(.none), in: g.rect)
                    return
                }
                var path = Path()
                for i in points {
                    let p = CGPoint(x: g.x(0.5 + (x[i] - mx.midLevel) / dx),
                                    y: g.y(0.5 - (y[i] - my.midLevel) / dy))
                    if i == points.lowerBound { path.move(to: p) } else { path.addLine(to: p) }
                }
                if points.count == 1 || (mx.peakToPeak == 0 && my.peakToPeak == 0) {
                    context.fill(Path(ellipseIn: CGRect(x: g.x(0.5) - 3, y: g.y(0.5) - 3, width: 6, height: 6)),
                                 with: .color(DeskColor.accent))
                }
                context.stroke(path, with: .color(DeskColor.accent.opacity(0.85)), lineWidth: 1.25)
            }
            HStack(spacing: 24) {
                Text(density ? L("XY density") : L("Lissajous")).foregroundStyle(DeskColor.muted)
                Text("X  " + desk.inputLabel(key.channel) + " · " + displayUnit(desk.page.unit(key.channel)).label).foregroundStyle(DeskColor.trace(key.channel))
                Text("Y  " + desk.inputLabel(key.other) + " · " + displayUnit(desk.page.unit(key.other)).label).foregroundStyle(DeskColor.trace(key.other))
                if let phase = data.phase?.phaseDegrees {
                    Text(String(format: "Δφ  %+.2f°", phase)).foregroundStyle(DeskColor.accent)
                }
                Spacer()
                Text(L("{0} synchronous samples", points.count))
            }.font(mono(12)).padding(16)
        }
    }
}
