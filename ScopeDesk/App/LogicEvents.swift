import SwiftUI

struct LogicEvents: View {
    @ObservedObject var desk: DeskModel
    private var report: LogicReport? { desk.logicReport }
    private var offset: Int { report?.offset ?? 0 }

    var body: some View {
        VStack(spacing: 6) {
            heading
            labels
            DeskDivider()
            if let report, !report.events.isEmpty {
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(Array(report.events.enumerated()), id: \.offset) { k, event in
                                row(event, index: report.offset + k).id(report.offset + k)
                            }
                        }
                    }.onChange(of: desk.selectedLogicIndex) { index in
                        if let index { reader.scrollTo(index, anchor: .center) }
                    }.onChange(of: report.offset) { index in
                        reader.scrollTo(desk.selectedLogicIndex ?? index, anchor: .center)
                    }.onAppear {
                        let index = desk.selectedLogicIndex ?? report.offset
                        reader.scrollTo(index, anchor: .top)
                        if desk.selectedLogicIndex != nil { desk.focusLogicEvent(index) }
                    }
                }
            } else {
                Spacer()
                if desk.current?.logic != nil {
                    Text(L("No events. Check protocol, mapping and sample rate.")).foregroundStyle(DeskColor.muted)
                }
                Spacer()
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10).frame(height: 224)
        .background(DeskColor.panel, in: RoundedRectangle(cornerRadius: 9))
        .overlay(RoundedRectangle(cornerRadius: 9).stroke(DeskColor.line))
    }

    private var heading: some View {
        HStack(spacing: 10) {
            Image(systemName: "list.bullet.rectangle").foregroundStyle(DeskColor.muted)
            Text(L("Protocol events")).font(.headline)
            if let report {
                Text(report.total == 1 ? L("1 event") : L("{0} events", report.total)).font(mono(11.5)).foregroundStyle(DeskColor.muted)
                if report.errorCount > 0 {
                    Button { desk.jumpLogicError() } label: {
                        Label(L("{0} flagged", report.errorCount), systemImage: "exclamationmark.triangle")
                    }.foregroundStyle(DeskColor.amber).help(L("Go to first flagged event"))
                } else if report.total > 0 {
                    Label(L("No issues"), systemImage: "checkmark.circle").foregroundStyle(DeskColor.accent)
                }
            }
            Spacer(minLength: 8)
            if let report, report.total > report.events.count {
                Button { desk.turnLogicPage(max(0, offset - 96)) } label: { Image(systemName: "chevron.left") }
                    .disabled(offset == 0 || desk.locked).help(L("Previous page"))
                Text("\(offset + 1)–\(offset + report.events.count)").font(mono(11))
                Button { if let next = report.next { desk.turnLogicPage(next) } } label: { Image(systemName: "chevron.right") }
                    .disabled(report.next == nil || desk.locked).help(L("Next page"))
            }
            DeskDivider(vertical: true).frame(height: 13)
            Picker(L("Decode range"), selection: Binding(get: { desk.decodeGate }, set: desk.setDecodeGate)) {
                Text(L("Record")).tag(DeskGate.record)
                Text(L("Time view")).tag(DeskGate.visible)
                Text(L("Cursors")).tag(DeskGate.cursors)
            }.labelsHidden().pickerStyle(.segmented).controlSize(.small).frame(width: 193)
        }.frame(height: 26).font(.system(size: 11.5)).buttonStyle(.plain)
    }

    private var labels: some View {
        HStack(spacing: 12) {
            Text("#").frame(width: 42, alignment: .trailing)
            Text(desk.frame.intervalS == nil ? L("Source index") : L("Start time")).frame(width: 101, alignment: .leading)
            Text(L("Length")).frame(width: 81, alignment: .leading)
            Text(L("Event")).frame(width: 94, alignment: .leading)
            Text(L("Decoded data")).frame(maxWidth: .infinity, alignment: .leading)
            Text(L("Status")).frame(width: 114, alignment: .leading)
        }.font(.system(size: 11)).padding(.horizontal, 6).foregroundStyle(DeskColor.muted)
    }

    private func row(_ event: LogicEvent, index: Int) -> some View {
        let selected = desk.selectedLogicIndex == index
        let color = event.errors.isEmpty ? DeskColor.accent : DeskColor.amber
        return Button { desk.focusLogicEvent(index) } label: {
            HStack(spacing: 12) {
                Text(String(index + 1)).frame(width: 42, alignment: .trailing).foregroundStyle(DeskColor.muted)
                Text(desk.xValue(event.first)).frame(width: 101, alignment: .leading)
                Text(compact(Double(event.count) / (report?.rateHz ?? 1), "s", digits: 4))
                    .frame(width: 81, alignment: .leading).foregroundStyle(DeskColor.muted)
                Text(event.displayKind).help(event.kind).foregroundStyle(color).frame(width: 94, alignment: .leading)
                HStack(spacing: 6) {
                    if event.kind == "pixel" && event.bytes.count == 3 {
                        let rgb = event.bytes.map { Double($0) / 255 }
                        Circle().fill(Color(red: rgb[1], green: rgb[0], blue: rgb[2])).frame(width: 9, height: 9)
                    }
                    Text(event.displayValue)
                    if let ascii = event.fields["ascii"] {
                        Text(ascii).foregroundStyle(DeskColor.blue)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
                Text(event.errors.isEmpty ? "OK" : event.displayErrors.joined(separator: " · "))
                    .foregroundStyle(event.errors.isEmpty ? DeskColor.muted : color).frame(width: 114, alignment: .leading)
            }
            .font(mono(11.5)).lineLimit(1).truncationMode(.tail)
            .padding(.horizontal, 6).frame(height: 25)
            .background(selected ? DeskColor.blue.opacity(0.17) : index.isMultiple(of: 2) ?
                        Color.white.opacity(0.025) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(([event.kind, event.displayValue] + event.errors).joined(separator: " · ") + L("  ·  click to locate"))
        .contextMenu {
            Button(L("Locate in time")) { desk.focusLogicEvent(index); desk.showLogicInTime() }
            Button(L("Copy decoded data")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(event.displayValue, forType: .string)
            }
        }
    }
}
