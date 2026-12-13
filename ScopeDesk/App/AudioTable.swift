import SwiftUI

struct AudioTable: View {
    @ObservedObject var desk: DeskModel
    private var audio: AudioReport? { desk.current?.audio }

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "chart.bar.xaxis").foregroundStyle(DeskColor.muted)
                Text("谐波分量").font(.headline)
                if let a = audio, a.fundamentalHz != nil {
                    Text("H1–H\(a.harmonics.count + 1)  ·  选择行标记频谱").font(.system(size: 11.5))
                        .foregroundStyle(DeskColor.muted).lineLimit(1)
                }
                Spacer()
                if audio?.fundamentalHz != nil {
                    Button { desk.export(.harmonics) } label: { Label("CSV", systemImage: "square.and.arrow.up") }
                        .buttonStyle(.plain).disabled(desk.locked).help("导出基波及所有已拟合的谐波")
                    DeskDivider(vertical: true).frame(height: 14)
                }
                Picker("测量范围", selection: Binding(get: { desk.gate }, set: desk.setGate)) {
                    Text("记录").tag(DeskGate.record)
                    Text("时域视窗").tag(DeskGate.visible)
                    Text("游标间").tag(DeskGate.cursors)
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
                                .buttonStyle(.plain).help("在频谱中标记 H\(item.order)，再次点击清除")
                        }
                    }
                }
            } else {
                Spacer()
                Text(audio?.warnings.last ?? (desk.analysisError == nil ? "正在分析…" : "请检查音频参数或扩大时域选区"))
                    .foregroundStyle(DeskColor.muted)
                Spacer()
            }
        }.padding(.horizontal, 14).padding(.vertical, 10).frame(height: 187)
            .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private var titles: some View {
        HStack(spacing: 14) {
            Text("阶次").frame(width: 48, alignment: .leading)
            Text("频率").frame(width: 117, alignment: .trailing)
            Text("有效值").frame(width: 128, alignment: .trailing)
            Text("相对基波").frame(width: 108, alignment: .trailing)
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
