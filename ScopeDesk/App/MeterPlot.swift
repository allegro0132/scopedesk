import SwiftUI

/// The big digits always represent the last complete gate. The lower chart can
/// instead track that same reading across different acquired pages.
struct MeterPlot: View {
    @ObservedObject var desk: DeskModel
    let data: DeskPage.Analysis
    @State private var hover: Double?

    private var dmm: DMMReport? { data.dmm }
    private var counter: CounterReport? { data.counter }
    private var held: Bool { desk.heldMeter != nil }
    private var log: DeskModel.MeterLog { desk.displayedLog }
    private var unit: String { dmm?.unit ?? counter?.unit ?? "" }
    private var value: Double? { dmm?.series.latest?.value ?? counter?.series.latest?.value }
    private var status: MeterStatus? { dmm?.series.latest?.status ?? counter?.series.latest?.status }
    private var tint: Color { dmm != nil ? DeskColor.accent : DeskColor.blue }
    private var color: Color { status == .ok ? tint : DeskColor.amber }
    private var plan: MeterPlan? { dmm?.series.plan ?? counter?.series.plan }
    private var history: Bool { desk.showMeterHistory || (plan?.total == 1 && log.frames > 1) }
    private var stats: SignalStatistic? {
        if history { return log.moments.result }
        return dmm?.series.statistics ?? counter?.series.statistics
    }
    private var trend: [MeterBin] {
        if !history { return dmm?.series.trend ?? counter?.series.trend ?? [] }
        return log.points.map { p in
            let values = p.value.map { SignalStatistic(count: 1, minimum: $0, maximum: $0, mean: $0, sigma: 0) }
            return MeterBin(index: p.serial, count: 1, alerts: p.alert ? 1 : 0, values: values)
        }
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 10) {
                Text(desk.inputLabel(data.key.channel)).font(mono(13, .bold)).foregroundStyle(DeskColor.trace(data.key.channel))
                Text(dmm?.settings.mode.label ?? counter?.settings.mode.label ?? "").font(.headline)
                if let interval = plan?.durationS {
                    Text(compact(interval, "s") + L(" / window")).font(mono(11)).foregroundStyle(DeskColor.muted)
                }
                if let hold = desk.heldMeter {
                    Text(L("Held #{0}", hold.serial)).font(mono(11, .semibold)).foregroundStyle(DeskColor.amber)
                }
                Spacer(minLength: 0)
                if let dmm {
                    Button("REL") { desk.zeroMeter() }
                        .buttonStyle(Chip(color: DeskColor.blue, active: dmm.settings.relative != nil))
                        .disabled(held || (dmm.settings.relative == nil && dmm.series.latest?.absolute == nil))
                        .help(L("Use the last absolute reading as reference. Press again to clear."))
                }
                Button { desk.holdReading() } label: {
                    Label(held ? L("Release HOLD") : "HOLD", systemImage: held ? "play.fill" : "pause.fill")
                }.buttonStyle(Chip(color: DeskColor.amber, active: held)).disabled(!held && status == nil)
                    .help(L("Freeze readings and manual exports while acquisition continues."))
            }
            HStack(spacing: 20) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(compact(value, unit, digits: 8))
                        .font(mono(52, .medium)).minimumScaleFactor(0.44).foregroundStyle(color)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let dmm { rangeBar(dmm) }
                    HStack(spacing: 8) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(status?.label ?? L("No complete window")).foregroundStyle(color)
                        if let closed = dmm?.series.latest?.continuous {
                            Text(closed ? L("Closed") : L("Open circuit")).foregroundStyle(closed ? DeskColor.accent : DeskColor.amber)
                        }
                        if let dmm, let rel = dmm.settings.relative {
                            Text(L("Reference ") + compact(rel, dmm.settings.mode.decibels ?
                                                  dmm.settings.mode.rawValue : unit, digits: 6))
                        } else if let dmm {
                            if let fs = dmm.settings.fullScale { Text(L("Range ±") + compact(fs, unit)) }
                            else { Text(L("Auto display range")) }
                        } else if let counter {
                            Text(counter.settings.method == .direct ? L("Direct count") : L("Interpolated edges"))
                            Text(L("{0} edges counted", counter.totalEdges))
                        }
                    }.font(.system(size: 11.5)).foregroundStyle(DeskColor.muted)
                }
                DeskDivider(vertical: true).frame(height: 72)
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) { secondary }
                    .frame(width: 270, alignment: .leading)
            }.padding(.bottom, 5)
            DeskDivider()
            let series = trend
            HStack(spacing: 10) {
                Picker(L("Trend"), selection: Binding(get: { history }, set: { desk.showMeterHistory = $0 })) {
                    Text(L("By window")).tag(false)
                    Text(L("By frame")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 160)
                    .disabled(plan?.total == 1 && log.frames > 1)
                if let hover, let bin = selected(hover, series) {
                    Text(name(bin) + "   " + compact(bin.values?.mean, unit, digits: 7)).font(mono(11.5, .medium))
                        .foregroundStyle(bin.alerts > 0 ? DeskColor.amber : tint)
                } else {
                    Text(history ? L("Last {0} frames · final window of each", series.count) : L("{0} windows · {1}", plan?.total ?? 0, displayUnit(unit).label))
                        .foregroundStyle(DeskColor.muted)
                }
                Spacer(minLength: 0)
                if history {
                    Button(L("Clear stats")) { desk.resetMeterLog() }.buttonStyle(.plain)
                        .foregroundStyle(DeskColor.muted).disabled(held)
                } else if !held && !desk.locked && !series.isEmpty {
                    Label(L("Click the trend to locate the waveform"), systemImage: "cursorarrow").foregroundStyle(DeskColor.muted)
                }
            }.font(.system(size: 11.5))
            trace(series)
            HStack(spacing: 10) {
                Text(history ? L("Total frames · {0}", log.frames) : L("Valid windows · {0}", stats?.count ?? 0)).foregroundStyle(DeskColor.muted)
                Spacer(minLength: 0)
                field(L("Minimum"), stats?.minimum)
                field(L("Mean"), stats?.mean)
                field(L("Maximum"), stats?.maximum)
                field("σ", stats?.sigma)
            }.font(mono(11)).minimumScaleFactor(0.78)
        }
        .lineLimit(1).padding(.horizontal, 19).padding(.vertical, 12)
    }

    private func rangeBar(_ report: DMMReport) -> some View {
        let absolute = abs(report.series.latest?.value ?? 0)
        let base = pow(10, floor(log10(max(absolute, 1e-300))))
        let auto = [1.0, 2, 5, 10].map { $0 * base }.first { $0 >= absolute && $0.isFinite }
        let full = report.settings.fullScale ?? auto ?? absolute
        let fraction = min(1, absolute / max(full, Double.leastNonzeroMagnitude))
        return Canvas { ctx, size in
            let step = size.width / 60
            for i in 0..<60 {
                let r = CGRect(x: CGFloat(i) * step, y: 0, width: max(1, step - 2), height: size.height)
                ctx.fill(Path(r), with: .color(Double(i) < 60 * fraction ? color : DeskColor.line))
            }
        }.frame(height: 5).help(L("Reading magnitude as a fraction of display range · ") + compact(full,
                                                                      report.unit))
    }

    @ViewBuilder private var secondary: some View {
        if let dmm {
            let r = dmm.series.latest
            GridRow {
                reading(L("Input DC"), r?.dc, dmm.inputUnit)
                reading(L("AC input RMS"), r?.acRMS, dmm.inputUnit)
            }
            GridRow {
                reading("AC + DC", r?.rms, dmm.inputUnit)
                reading(L("Input pk-pk"), r?.peakToPeak, dmm.inputUnit)
            }
        } else if let counter {
            let r = counter.series.latest
            let timed = counter.directStepHz != nil
            GridRow {
                reading(L("Period"), timed ? r?.periodS : r?.periodSamples, timed ? "s" : "sample")
                reading(L("Duty cycle"), r?.dutyPercent, "%")
            }
            GridRow {
                reading(L("Period jitter σ"), timed ? r?.jitterS : r?.jitterSamples, timed ? "s" : "sample")
                if counter.settings.mode.paired { reading(L("Reference edge"), r?.otherEdges.map(Double.init), "") }
                else if counter.settings.nominalHz != nil { reading(L("Freq. offset"), r?.deviationPPM, "ppm") }
                else { reading(L("Window edges"), r.map { Double($0.edges) }, "") }
            }
        }
    }

    private func reading(_ title: String, _ x: Double?, _ u: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 11)).foregroundStyle(DeskColor.muted)
            Text(compact(x, u, digits: 6)).font(mono(14, .medium)).minimumScaleFactor(0.7)
        }.frame(width: 125, alignment: .leading)
    }

    private func field(_ title: String, _ x: Double?) -> some View {
        HStack(spacing: 4) {
            Text(title).foregroundStyle(DeskColor.muted)
            Text(compact(x, unit, digits: 5)).foregroundStyle(DeskColor.ink)
        }
    }

    private func name(_ bin: MeterBin) -> String {
        if history { return L("Frame #{0}", bin.index) }
        if bin.count == 1 { return "#\(bin.index + 1)" }
        return L("Mean #{0}–{1}", bin.index + 1, bin.index + bin.count)
    }

    private func selected(_ u: Double, _ series: [MeterBin]) -> MeterBin? {
        guard !series.isEmpty else { return nil }
        return series[Int((u * Double(series.count - 1)).rounded())]
    }

    private func trace(_ series: [MeterBin]) -> some View {
        GeometryReader { proxy in
            let g = PlotGeometry(proxy.size)
            Canvas { ctx, _ in
                g.grid(&ctx, rows: 2, columns: 8)
                let values = series.compactMap(\.values)
                guard let lo = values.map(\.minimum).min(), let hi = values.map(\.maximum).max() else {
                    g.label(L("No readings available"), g.x(0.5), g.y(0.5), &ctx, size: 12)
                    return
                }
                let scale = max(max(abs(lo), abs(hi)), Double.leastNonzeroMagnitude)
                let span = hi / scale - lo / scale
                func y(_ value: Double) -> CGFloat {
                    g.y(span == 0 ? 0.5 : 0.9 - 0.8 * ((value / scale - lo / scale) / span))
                }
                func x(_ i: Int) -> CGFloat {
                    g.x(series.count == 1 ? 0.5 : Double(i) / Double(series.count - 1))
                }
                if lo < hi {
                    for v in [lo, hi] { g.label(compact(v, digits: 5), g.left - 6, y(v), &ctx, anchor: .trailing) }
                } else { g.label(compact(lo, digits: 5), g.left - 6, y(lo), &ctx, anchor: .trailing) }
                let ticks = min(5, series.count - 1)
                for j in 0...ticks {
                    let i = j * (series.count - 1) / max(1, ticks)
                    let index = series[i].index + (history ? 0 : 1)
                    g.label("#\(index)", x(i), g.y(1) + 15, &ctx,
                            anchor: ticks == 0 ? .center : j == 0 ? .leading : j == ticks ? .trailing : .center)
                }
                var prev: CGPoint?
                let selectedIndex = hover.flatMap { selected($0, series) }?.index
                for (i, bin) in series.enumerated() {
                    let cx = x(i)
                    let active = bin.index == selectedIndex
                    let ink = bin.alerts == 0 ? tint : DeskColor.amber
                    if active { g.rule(cx, color: DeskColor.ink.opacity(0.68), &ctx, dashed: true) }
                    guard let m = bin.values else {
                        prev = nil
                        ctx.fill(Path(CGRect(x: cx - 1, y: g.y(1) - 4, width: 2, height: 4)), with: .color(ink))
                        continue
                    }
                    let p = CGPoint(x: cx, y: y(m.mean))
                    var stroke = Path()
                    if let prev { stroke.move(to: prev); stroke.addLine(to: p) }
                    if m.minimum != m.maximum {
                        stroke.move(to: CGPoint(x: cx, y: y(m.minimum)))
                        stroke.addLine(to: CGPoint(x: cx, y: y(m.maximum)))
                    }
                    ctx.stroke(stroke, with: .color(ink), lineWidth: 1.4)
                    if active || prev == nil || i + 1 == series.count || bin.alerts > 0 || series.count < 48 {
                        let r: CGFloat = active ? 4 : 2.4
                        ctx.fill(Path(ellipseIn: CGRect(x: p.x - r, y: p.y - r, width: 2*r, height: 2*r)),
                                 with: .color(ink))
                    }
                    prev = p
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase, g.rect.contains(p) { hover = g.fraction(p) }
                else { hover = nil }
            }
            .onTapGesture { point in
                guard !history, !desk.locked, !held, g.rect.contains(point), let plan,
                      let bin = selected(g.fraction(point), series) else { return }
                let start = plan.range(bin.index).lowerBound
                let end = plan.range(bin.index + bin.count - 1).upperBound
                desk.showSignalInTime(start, end - start)
            }
        }
    }
}
