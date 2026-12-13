import SwiftUI

struct MeterTable: View {
    @ObservedObject var desk: DeskModel
    private var blocked: Bool { desk.locked || desk.heldMeter != nil }
    private var frame: ScopeFrame { desk.heldMeter?.selection.page.frame ?? desk.frame }

    var body: some View {
        VStack(spacing: 6) {
            if let dmm = desk.displayedMeter?.dmm {
                heading(dmm.series)
                rows(dmm.series, headers: [L("Reading"), L("Input DC"), L("AC input RMS"), L("Pk-pk")]) { r in
                    [compact(r.value, dmm.unit, digits: 7), compact(r.dc, dmm.inputUnit, digits: 6),
                     compact(r.acRMS, dmm.inputUnit, digits: 5), compact(r.peakToPeak, dmm.inputUnit, digits: 5)]
                }
            } else if let counter = desk.displayedMeter?.counter {
                heading(counter.series)
                rows(counter.series, headers: [L("Reading"), L("Period"), L("Duty cycle"), L("Edges")]) { r in
                    [compact(r.value, counter.unit, digits: 7),
                     r.periodS.map { compact($0, "s", digits: 6) } ?? compact(r.periodSamples, "sample"),
                     compact(r.dutyPercent, "%", digits: 5), String(r.edges)]
                }
            } else {
                HStack { Text(L("Reading")).font(.headline); Spacer(); rangePicker }
                Spacer()
                Text(desk.analysisError == nil ? L("Calculating…") : L("Check the meter settings or change the selection.")).foregroundStyle(DeskColor.muted)
                Spacer()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(height: 187)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private var rangePicker: some View {
        Picker(L("Measurement range"), selection: Binding(get: { desk.gate }, set: desk.setGate)) {
            Text(L("Record")).tag(DeskGate.record)
            Text(L("Time view")).tag(DeskGate.visible)
            Text(L("Cursors")).tag(DeskGate.cursors)
        }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 193)
            .disabled(desk.heldMeter != nil)
    }

    private func heading<R>(_ series: MeterSeries<R>) -> some View {
        let total = series.plan.total
        return HStack(spacing: 10) {
            Image(systemName: "list.bullet.rectangle").foregroundStyle(DeskColor.muted)
            Text(L("Window readings")).font(.headline)
            Text(L("Total {0}", total)).font(mono(11)).foregroundStyle(DeskColor.muted)
            if let index = series.firstAlert {
                Button(L("Flagged {0} · first #{1}", series.alerts, index + 1)) { desk.turnSignalPage(index / 96 * 96) }
                    .foregroundStyle(DeskColor.amber).disabled(blocked).help(L("Jump to the first page with an issue"))
            }
            Spacer(minLength: 4)
            if total > 96 || series.offset > 0 {
                HStack(spacing: 8) {
                    Button { desk.turnSignalPage(0) } label: { Image(systemName: "backward.end") }
                        .disabled(series.offset == 0)
                    Button { desk.turnSignalPage(max(0, series.offset - 96)) } label: { Image(systemName: "chevron.left") }
                        .disabled(series.offset == 0)
                    Text("\(series.offset + 1)–\(series.offset + series.readings.count)").font(mono(11))
                    Button { if let next = series.next { desk.turnSignalPage(next) } } label: { Image(systemName: "chevron.right") }
                        .disabled(series.next == nil)
                    Button { desk.turnSignalPage((total - 1) / 96 * 96) } label: { Image(systemName: "forward.end") }
                        .disabled(series.next == nil)
                }.disabled(blocked)
            }
            DeskDivider(vertical: true).frame(height: 13)
            rangePicker
        }.frame(height: 26).font(.system(size: 11.5)).buttonStyle(.plain).lineLimit(1)
    }

    private func rows<R>(_ series: MeterSeries<R>, headers: [String], values: @escaping (R) -> [String]) -> some View {
        VStack(spacing: 5) {
            columns(["#", frame.intervalS == nil ? L("Source index") : L("Start time")] + headers + [L("Check")], header: true)
            DeskDivider()
            if series.readings.isEmpty {
                Spacer()
                Text(L("No complete windows. Use a shorter window or a longer selection.")).foregroundStyle(DeskColor.muted)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(series.readings, id: \.index) { row in
                            let start = frame.startS.map { compact($0 + Double(row.first) * (frame.intervalS ?? 0),
                                                                     "s", digits: 7) } ?? String(frame.first + row.first)
                            Button { desk.showSignalInTime(row.first, row.count) } label: {
                                columns([String(row.index + 1), start] + values(row) + [row.status.label],
                                        alert: row.status != .ok)
                                    .frame(height: 24).contentShape(Rectangle())
                                    .background(row.index.isMultiple(of: 2) ? Color.white.opacity(0.025) : .clear)
                            }.buttonStyle(.plain).disabled(blocked)
                                .help(blocked ? L("Stop acquisition and release HOLD to inspect the waveform.") : L("Mark this window’s samples in the time view"))
                        }
                    }
                }.id(series.offset)
            }
        }
    }

    private func columns(_ labels: [String], header: Bool = false, alert: Bool = false) -> some View {
        HStack(spacing: 7) {
            ForEach(labels.indices, id: \.self) { i in
                Text(labels[i]).font(header ? .system(size: 11) : mono(11.5, i == 2 ? .semibold : .regular))
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .foregroundStyle(header || i < 2 ? DeskColor.muted : alert && (i == 2 || i == 6) ? DeskColor.amber :
                                     i == 2 ? (desk.plot == .dmm ? DeskColor.accent : DeskColor.blue) : DeskColor.ink)
                    .frame(maxWidth: i == 0 ? 52 : .infinity, alignment: i == 6 ? .center : .trailing)
            }
        }.padding(.trailing, 10)
    }
}
