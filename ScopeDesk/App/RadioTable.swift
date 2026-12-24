import SwiftUI

struct RadioTable: View {
    @ObservedObject var desk: DeskModel
    private var data: DeskPage.Analysis? { desk.current }
    private var zero: Bool { desk.plot == .rf && desk.radio.display == .zero }
    private var title: String {
        if zero { return L("Power by frame") }
        if desk.plot == .rf { return L("Peaks") }
        if desk.plot == .iq { return desk.radio.showCCDF ? L("Power CCDF") : L("I/Q samples") }
        return L("Symbols")
    }
    private var gate: some View {
        Picker(L("Measurement range"), selection: Binding(get: { desk.gate }, set: desk.setGate)) {
            Text(L("Record")).tag(DeskGate.record)
            Text(L("Time view")).tag(DeskGate.visible)
            Text(L("Cursors")).tag(DeskGate.cursors)
        }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 193)
    }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "tablecells").foregroundStyle(DeskColor.muted)
                Text(title).font(.headline).minimumScaleFactor(0.88)
                if zero, let trend = data?.rf?.trend {
                    pager(index: desk.radio.segment(trend), count: trend.count, peak: trend.highIndex) {
                        desk.radio.selectSegment($0, in: trend)
                    }
                } else if let r = data?.rf {
                    Text("Δf " + compact(r.binHz, "Hz", digits: 5) + "   ·   " + r.settings.window.windowTitle)
                        .font(mono(11)).foregroundStyle(DeskColor.muted)
                    Button(L("Measure A–B")) {
                        if let band = desk.radio.selection(r) {
                            desk.radio.rf.lowHz = band.lowerBound
                            desk.radio.rf.highHz = band.upperBound
                        }
                    }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
                        .disabled(desk.radio.selection(r) == nil).help(L("Set the band between A and B as the measurement range"))
                }
                if desk.plot == .iq {
                    Button(desk.radio.showCCDF ? L("sample") : "CCDF") { desk.radio.showCCDF.toggle() }
                        .controlSize(.small)
                }
                if let data, let index = desk.radio.index(data), let vectors = data.vectors,
                   desk.plot == .vsa || !desk.radio.showCCDF {
                    let trace = desk.radio.trace(vectors, vsa: desk.plot == .vsa)
                    pager(index: index, count: trace.count, peak: trace.peakIndex, select: desk.selectVector)
                }
                Spacer(minLength: 0)
                if let data {
                    let output: DeskOutput = zero ? .rfTrend : desk.plot == .rf ? .rfTrace : desk.plot == .iq ? .iq : .symbols
                    Button { desk.export(output) } label: { Label("CSV", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.plain).disabled(desk.locked || data.vsa?.symbolCount == 0)
                        .help(zero ? L("Export band power for each segment") : desk.plot == .rf ? L("Export all bins across the spectrum") : desk.plot == .iq ? L("Export all I/Q samples") : L("Export all symbols"))
                    DeskDivider(vertical: true).frame(height: 14)
                }
                gate
            }.frame(height: 26).font(.system(size: 11.5)).lineLimit(1)
            if let data, let rf = data.rf {
                if zero { segments(rf) } else { peaks(rf) }
            } else if let data, let iq = data.iq, desk.radio.showCCDF {
                exceedances(iq)
            } else if let data, let index = desk.radio.index(data), let vectors = data.vectors {
                vectorRows(data, count: vectors.first.count, index: index)
            } else {
                Spacer()
                Text(desk.analysisError == nil && data == nil ? L("Calculating…") : L("Check the input settings and selection."))
                    .font(.caption).foregroundStyle(DeskColor.muted)
                Spacer()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(height: 187)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private func pager(index: Int, count: Int, peak: Int?, select: @escaping (Int) -> Void) -> some View {
        HStack(spacing: 7) {
            Button { select(0) } label: { Image(systemName: "backward.end.fill") }.disabled(index == 0)
            Button { select(max(0, index / 4 * 4 - 4)) } label: { Image(systemName: "chevron.left") }
                .disabled(index < 4)
            TextField(L("Index"), value: Binding(get: { index }, set: { value in
                select(min(count - 1, max(0, value)))
            }), format: .number.grouping(.never))
            .font(mono(11)).frame(width: 67).multilineTextAlignment(.trailing)
            .help(L("Enter a zero-based index within the selection"))
            Text("/ " + String(count)).font(mono(11)).foregroundStyle(DeskColor.muted).fixedSize()
            Button { select(min(count - 1, index / 4 * 4 + 4)) } label: { Image(systemName: "chevron.right") }
                .disabled(index / 4 * 4 + 4 >= count)
            Button { select(count - 1) } label: { Image(systemName: "forward.end.fill") }
                .disabled(index == count - 1)
            Button(L("Peak")) { if let peak { select(peak) } }
                .foregroundStyle(DeskColor.accent).disabled(peak == nil)
                .help(L("Go to the largest absolute value in the current trend"))
        }.buttonStyle(.plain).controlSize(.small).fixedSize()
    }

    private func cells(_ fields: [String], header: Bool = false, active: Bool = false,
                       alternate: Bool = false, tint: Color = DeskColor.accent) -> some View {
        HStack(spacing: 8) {
            ForEach(fields.indices, id: \.self) { k in
                Text(fields[k]).frame(maxWidth: .infinity, alignment: k == 0 ? .leading : .trailing)
                    .foregroundStyle(header ? DeskColor.muted : active ? tint : DeskColor.ink)
            }
        }.padding(.horizontal, 9).lineLimit(1).minimumScaleFactor(0.69)
        .font(header ? .system(size: 11) : mono(11.5, active ? .semibold : .regular))
        .frame(height: header ? 18 : 25)
        .background(active ? tint.opacity(0.09) : alternate ? Color.white.opacity(0.024) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 4))
        .contentShape(Rectangle())
    }

    @ViewBuilder private func segments(_ r: RFReport) -> some View {
        let trend = r.trend, selected = desk.radio.segment(trend)
        let start = selected / 4 * 4
        cells(["FFT #", L("Center time"), L("Page start"), L("Samples"), L("In-band RMS"), r.levelUnit, L("To mean")], header: true)
        DeskDivider()
        VStack(spacing: 1) {
            ForEach(start..<min(start + 4, trend.count), id: \.self) { k in
                let power = trend.power[k], level = r.level(power)
                let relative = r.level(trend.mean).flatMap { mean in level.map { $0 - mean } }
                let range = trend.sampleRange(k)
                Button { desk.radio.selectSegment(k, in: trend) } label: {
                    cells([String(k), compact(trend.timeS(k), "s", digits: 6),
                           String(desk.gateRange.lowerBound + range.lowerBound), String(range.count),
                           compact(sqrt(power), r.unit, digits: 6), radioDB(level, ""), radioDB(relative)],
                          active: selected == k, alternate: k % 2 == 1, tint: DeskColor.amber)
                }.buttonStyle(.plain)
            }
        }
        Spacer(minLength: 0)
    }

    @ViewBuilder private func peaks(_ r: RFReport) -> some View {
        let u = r.levelUnit
        let held = data?.rfPreview?.hold?.traces
        let column = (held == nil ? L("Max hold ") : L("Held max ")) + u
        cells([L("Rank"), L("Frequency"), L("Tone ") + u, L("To peak"), L("Bin RMS"), L("Density ") + u + "/Hz", column], header: true)
        DeskDivider()
        if r.peaks.isEmpty {
            Spacer()
            Text(r.peak == nil ? L("No peaks in this band") : L("Peak table disabled")).foregroundStyle(DeskColor.muted)
            Spacer()
        } else {
            ScrollView {
                LazyVStack(spacing: 1) {
                    ForEach(Array(r.peaks.enumerated()), id: \.element.bin) { k, p in
                        let a = desk.radio.bin(.a, r) == p.bin, b = desk.radio.bin(.b, r) == p.bin
                        let badge = a && b ? "A·B" : a ? "A" : b ? "B" : ""
                        let level = r.level(p.power, scale: .tone)
                        let difference = r.peak.flatMap { r.level($0.power, scale: .tone) }.flatMap { top in level.map { $0 - top } }
                        Button {
                            desk.radio.mark(p.bin, r)
                            if let zoom = desk.radio.zoom, !zoom.contains(p.frequencyHz) { desk.radio.zoom = nil }
                        } label: {
                            cells(["\(k + 1)  " + badge, compact(p.frequencyHz + desk.radioCenter, "Hz", digits: 8),
                                   radioDB(level, ""), radioDB(difference, "dBc"), compact(p.rms, r.unit, digits: 5),
                                   radioDB(r.level(p.power, scale: .psd), ""),
                                   radioDB(r.level((held?.maxPower ?? r.maxPower)[p.bin], scale: .tone), "")],
                                  active: a || b, alternate: k % 2 == 1, tint: a ? DeskColor.amber : DeskColor.blue)
                        }.buttonStyle(.plain)
                    }
                }
            }
        }
    }

    @ViewBuilder private func vectorRows(_ data: DeskPage.Analysis, count: Int, index: Int) -> some View {
        let start = index / 4 * 4
        if let v = data.vsa {
            cells([L("Symbol #"), L("Page sample"), L("Decision"), "I", "Q", "EVM %", L("Mag. error %"), L("Phase error °")], header: true)
            DeskDivider()
            VStack(spacing: 1) {
                ForEach(start..<min(start + 4, count), id: \.self) { k in
                    let p = v.symbols[k]
                    Button { desk.selectVector(k) } label: {
                        cells([String(k), compact(p.sample, digits: 10), String(p.decision), compact(p.i, digits: 6),
                               compact(p.q, digits: 6), compact(p.evmPercent, digits: 5), compact(p.magnitudeErrorPercent, digits: 5),
                               compact(p.phaseErrorDeg, digits: 5)], active: index == k, alternate: k % 2 == 1, tint: DeskColor.amber)
                    }.buttonStyle(.plain).help(L("Ideal I {0}  ·  Q {1}", compact(p.idealI, digits: 6), compact(p.idealQ, digits: 6)))
                }
            }
        } else if let iq = data.iq {
            let display=displayUnit(iq.unit)
            cells([L("Range #"), L("Page sample"), "I · " + display.label, "Q · " + display.label, L("Envelope · ") + display.label, L("Phase °"),
                   iq.sampleRateHz == nil ? L("Cycles/sample") : L("Inst. freq.")], header: true)
            DeskDivider()
            VStack(spacing: 1) {
                ForEach(start..<min(start + 4, count), id: \.self) { k in
                    let p = iq.point(iq.firstSample + k)
                    let f = iq.sampleRateHz == nil ? compact(p.cyclesPerSample, digits: 6) : compact(p.frequencyHz, "Hz", digits: 6)
                    Button { desk.selectVector(k) } label: {
                        cells([String(k), String(p.sample), compact(p.i * display.gain, digits: 6), compact(p.q * display.gain, digits: 6),
                               compact(p.magnitude * display.gain, digits: 6), compact(p.phaseDeg, digits: 6), f],
                              active: index == k, alternate: k % 2 == 1, tint: DeskColor.amber)
                    }.buttonStyle(.plain)
                }
            }
        }
        Spacer(minLength: 0)
    }

    @ViewBuilder private func exceedances(_ iq: IQReport) -> some View {
        if iq.ccdf.isEmpty {
            Spacer()
            Text(L("Zero-power input has no exceedance probability.")).foregroundStyle(DeskColor.muted)
            Spacer()
        } else {
            HStack(alignment: .bottom, spacing: 7) {
                ForEach(iq.ccdf, id: \.aboveMeanDB) { p in
                    VStack(spacing: 6) {
                        Text(compact(p.percent, digits: 3) + "%").font(mono(10)).foregroundStyle(DeskColor.ink)
                        GeometryReader { proxy in
                            RoundedRectangle(cornerRadius: 3).fill(DeskColor.raised)
                            RoundedRectangle(cornerRadius: 3).fill(DeskColor.accent)
                                .frame(height: proxy.size.height * p.percent / 100)
                                .offset(y: proxy.size.height * (1 - p.percent / 100))
                        }
                        Text("+\(p.aboveMeanDB) dB").font(mono(10)).foregroundStyle(DeskColor.muted)
                    }.lineLimit(1).minimumScaleFactor(0.7).help(L("{1} samples exceed the mean by {0} dB", p.aboveMeanDB, p.count))
                }
            }.padding(.vertical, 5)
        }
    }
}
