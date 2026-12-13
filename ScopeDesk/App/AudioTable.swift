import SwiftUI

struct AudioTable: View {
    @ObservedObject var desk: DeskModel
    private var audio: AudioReport? { desk.current?.audio }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "chart.bar.xaxis").foregroundStyle(DeskColor.muted)
                Text(L("Harmonics")).font(.headline)
                if let a = audio, a.fundamentalHz != nil {
                    Text(L("H1–H{0}  ·  select a row to mark the spectrum", a.harmonics.count + 1)).font(.system(size: 11.5))
                        .foregroundStyle(DeskColor.muted).lineLimit(1)
                }
                Spacer()
                if audio?.fundamentalHz != nil {
                    Button { desk.export(.harmonics) } label: { Label("CSV", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.plain).disabled(desk.locked).help(L("Export the fundamental and all fitted harmonics"))
                    DeskDivider(vertical: true).frame(height: 14)
                }
                Picker(L("Measurement range"), selection: Binding(get: { desk.gate }, set: desk.setGate)) {
                    Text(L("Record")).tag(DeskGate.record)
                    Text(L("Time view")).tag(DeskGate.visible)
                    Text(L("Cursors")).tag(DeskGate.cursors)
                }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 193)
            }.frame(height: 26).font(.system(size: 11.5))
            if let a = audio, a.fundamentalHz != nil {
                titles
                DeskDivider()
                ScrollView {
                    LazyVStack(spacing: 1) {
                        ForEach(a.lines, id: \.order) { item in
                            Button {
                                desk.audioHarmonic = desk.audioHarmonic == item.order ? nil : item.order
                                if let zoom = desk.audioZoom, !zoom.contains(item.frequencyHz) { desk.audioZoom = nil }
                            } label: { row(item, unit: a.unit) }
                                .buttonStyle(.plain).help(L("Mark H{0} in the spectrum. Click again to clear.", item.order))
                        }
                    }
                }
            } else {
                Spacer()
                Text(audio?.warnings.last ?? (desk.analysisError == nil ? L("Analyzing…") : L("Check the audio settings or widen the time selection.")))
                    .foregroundStyle(DeskColor.muted)
                Spacer()
            }
        }.padding(.horizontal, 14).padding(.vertical, 10).frame(height: 187)
            .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private var titles: some View {
        HStack(spacing: 14) {
            Text(L("Order")).frame(width: 48, alignment: .leading)
            Text(L("Frequency")).frame(width: 117, alignment: .trailing)
            Text(L("RMS")).frame(width: 128, alignment: .trailing)
            Text(L("Relative to H1")).frame(width: 108, alignment: .trailing)
            HStack { Text("−140"); Spacer(); Text("−70"); Spacer(); Text("0 dBc") }
        }.font(.system(size: 11)).foregroundStyle(DeskColor.muted).padding(.horizontal, 10)
    }

    private func row(_ h: AudioHarmonic, unit: String) -> some View {
        let active = desk.audioHarmonic == h.order
        let color = active ? DeskColor.amber : h.order == 1 ? DeskColor.trace(desk.primary) : DeskColor.blue
        let fraction = min(1, max(0, 1 + (h.dBc ?? -140) / 140))
        return HStack(spacing: 14) {
            Text("H\(h.order)").foregroundStyle(color).frame(width: 48, alignment: .leading)
            Text(compact(h.frequencyHz, "Hz", digits: 7)).frame(width: 117, alignment: .trailing)
            Text(compact(h.rms, unit, digits: 6)).frame(width: 128, alignment: .trailing)
            Text(compact(h.dBc, "dBc", digits: 5)).foregroundStyle(color).frame(width: 108, alignment: .trailing)
            GeometryReader { g in
                Capsule().fill(DeskColor.raised)
                Capsule().fill(color.opacity(0.85)).frame(width: fraction * g.size.width)
            }.frame(height: 5)
        }.font(mono(11.5, .medium)).lineLimit(1).minimumScaleFactor(0.75)
            .padding(.horizontal, 10).frame(height: 26)
            .background(active ? color.opacity(0.09) : h.order.isMultiple(of: 2) ? Color.white.opacity(0.025) : .clear)
            .contentShape(Rectangle())
    }
}
