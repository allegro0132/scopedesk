import SwiftUI

/// Show filter selector settings. The effective analog bandwidth can
/// depend on the impedance applied during acquisition.
struct DeskRecordedStrip:View {
    let values:DeskRecordedInputs

    var body:some View {
        HStack(spacing:6) {
            ForEach(0..<4,id:\.self) { i in
                let code=(i<2 ? "A":"B")+String(i%2)
                let ink=DeskColor.trace(code)
                VStack(alignment:.leading,spacing:4) {
                    Text(verbatim:code).font(mono(11,.semibold)).foregroundStyle(ink)
                    Text(verbatim:values.summary(i)).font(mono(11)).foregroundStyle(DeskColor.ink)
                        .lineLimit(1).minimumScaleFactor(0.76)
                }
                .padding(.horizontal,9).frame(maxWidth:.infinity,alignment:.leading).frame(height:48)
                .background(ink.opacity(0.07),in:RoundedRectangle(cornerRadius:7))
                .accessibilityElement(children:.combine)
            }
        }
    }
}

/// Display the saved values, including the other port. A combined action
/// is available only while both rows are editable in this binding.
struct DeskPresetBar:View {
    @ObservedObject var desk:DeskModel
    let memory:DeskPresetSelection
    var preferences:UserDefaults = DeskInputPreset.preferences

    var body:some View {
        VStack(alignment:.leading,spacing:7) {
            HStack(spacing:9) {
                Label(L("Presets on this Mac"),systemImage:"bookmark").fontWeight(.medium)
                Spacer(minLength:6)
                if memory.rows.count==2 {
                    Button(L("Recall both cards")) {change(.recall,memory)}
                        .disabled(!memory.complete || memory.current)
                        .help(L("Copy both saved input presets to the drafts for A and B."))
                    Button(memory.saved.isEmpty ? L("Save both cards"):L("Update both presets")) {change(.save,memory)}
                        .disabled(memory.current)
                        .help(L("Save the range, bandwidth and link setting for each card on this Mac."))
                }
            }
            if memory.saved.isEmpty && memory.rows.count==2 {
                HStack {
                    Text(L("No presets yet. Save both cards or just one."))
                        .foregroundStyle(DeskColor.muted)
                    Spacer(minLength:6)
                    ForEach(memory.rows) { row in
                        if let part=memory.only(row) {
                            Button(L("Save {0}",row.id)) {change(.save,part)}
                        }
                    }
                }.font(.caption)
            } else {
                ForEach(memory.rows) { row in
                    if let part=memory.only(row) {
                        stored(row,part)
                    }
                }
            }
        }
        .controlSize(.small)
        .disabled(desk.locked || desk.waitingForDevice)
    }

    private func stored(_ row:DeskFrontRow,_ part:DeskPresetSelection) -> some View {
        HStack(alignment:.center,spacing:9) {
            let saved=part.saved[row.preset.port]
            Image(systemName:part.current ? "checkmark.circle.fill":saved == nil ? "circle":"arrow.down.circle")
                .foregroundStyle(part.current ? DeskColor.accent:DeskColor.muted)
                .accessibilityLabel(part.current ? L("Saved on this Mac"):saved == nil ? L("Card {0} · no preset",row.id):L("Draft differs from preset"))
            Text(verbatim:saved?.description ?? L("Card {0} · no preset",row.id))
                .font(mono(11)).foregroundStyle(DeskColor.muted).textSelection(.enabled)
                .fixedSize(horizontal:false,vertical:true)
            Spacer(minLength:6)
            if saved != nil {
                Button(L("Recall {0}",row.id)) {change(.recall,part)}.disabled(part.current)
            }
            Button(saved == nil ? L("Save {0}",row.id):L("Update {0}",row.id)) {change(.save,part)}
                .disabled(part.current)
            if saved != nil {
                Button {change(.forget,part)} label:{
                    Label(L("Forget preset for card {0}",row.id),systemImage:"bookmark.slash").labelStyle(.iconOnly)
                }.help(L("Forget preset for card {0}",row.id))
            }
        }
    }

    private func change(_ action:DeskPresetSelection.Change,_ part:DeskPresetSelection) {
        desk.changePreset(action,part,preferences:preferences)
    }
}

/// One row per physical input. The two selectors can share a draft, but
/// every selection is validated again at the time of the front-end check.
struct DeskFrontGrid:View {
    @ObservedObject var desk:DeskModel

    var body:some View {
        let rows=desk.frontRows
        VStack(alignment:.leading,spacing:8) {
            if let offer=desk.draftOffer {
                recovery(offer)
            }
            if let offer=desk.recordedOffer {
                VStack(alignment:.leading,spacing:7) {
                    HStack {
                        Label(L("Ranges and filters from the open recording"),systemImage:"waveform")
                            .fontWeight(.medium)
                        Spacer()
                        if offer.same {
                            Label(L("Draft matches"),systemImage:"checkmark.circle").foregroundStyle(DeskColor.accent)
                        } else {
                            Button(L("Copy to input drafts")) {desk.useRecordedInputs(offer)}
                                .accessibilityIdentifier("desk.inputs.fromRecording")
                        }
                    }
                    DeskRecordedStrip(values:offer.inputs)
                    Text(L("Only ranges and filters are copied. Check both inputs on each card before setup."))
                        .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                }
                .font(.callout).padding(.bottom,5)
            }
            if rows.count==2,rows.allSatisfy({!$0.verified}) {
                HStack(spacing:9) {
                    Label(L("All four inputs · 1 Vpp"),systemImage:"slider.horizontal.3")
                        .fontWeight(.medium)
                    Spacer(minLength:4)
                    ForEach(DeskFrontStart.allCases,id:\.self) { start in
                        Button {
                            desk.applyFrontStart(start,rows:rows)
                        } label:{
                            Label(start == .buffer ? L("Buffer · full bandwidth"):L("Stream · 20 MHz"),
                                  systemImage:start.matches(rows) ? "checkmark.circle.fill":"circle")
                        }
                        .disabled(start.matches(rows))
                        .accessibilityIdentifier(start == .buffer ? "desk.inputs.buffer":"desk.inputs.stream")
                    }
                }.controlSize(.small)
            }
            HStack(spacing:12) {
                Text(L("Input")).frame(width:35,alignment:.leading)
                Text(L("Input range")+" · Vpp").frame(maxWidth:.infinity,alignment:.leading)
                Text(L("Analog bandwidth")+" · MHz").frame(width:144,alignment:.leading)
                Text(L("Input settings")).frame(width:84)
            }
            .lineLimit(1).minimumScaleFactor(0.84)
            .font(.system(size:11,weight:.medium)).foregroundStyle(DeskColor.muted)
            ForEach(rows) { row in
                HStack(spacing:12) {
                    VStack(spacing:4) {
                        ForEach(0...1,id:\.self) { i in
                            DeskFrontLine(desk:desk,row:row,input:i)
                        }
                    }
                    mode(row)
                }
            }
            if rows.contains(where:{$0.band(0)==300 || $0.band(1)==300}) {
                Text(L("Full bypasses the low-pass filter. After preparation, select 50 Ω for up to 500 MHz or 1 MΩ for up to 300 MHz. Probe bandwidth may be lower."))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
            if !rows.isEmpty,rows.contains(where:{!$0.verified}) {
                DeskBandwidthGuide(desk:desk,inputs:rows.flatMap {row in (0...1).map {DeskBandwidthInput(row,input:$0)}})
            }
            HStack(spacing:10) {
                Text(L("Linking copies CH0 to CH1 on the same card."))
                    .fixedSize(horizontal:false,vertical:true)
                    .foregroundStyle(DeskColor.muted)
                Spacer(minLength:0)
                DeskRangeButton(desk:desk)
                if rows.count==2 {
                    duplicate(rows[0],rows[1])
                    duplicate(rows[1],rows[0])
                }
            }.font(.caption)
        }.disabled(desk.locked || desk.waitingForDevice)
    }

    private func recovery(_ offer:DeskDraftOffer) -> some View {
        VStack(alignment:.leading,spacing:6) {
            HStack(spacing:8) {
                Label(L("Input draft before reconnection"),systemImage:"arrow.uturn.backward.circle")
                    .fontWeight(.medium).foregroundStyle(DeskColor.accent)
                Spacer(minLength:0)
                Button(L("Discard draft")) { desk.resolveDraft(offer,restore:false) }
                Button(L("Restore draft")) { desk.resolveDraft(offer,restore:true) }
                    .help(L("Restore both cards’ input ranges, bandwidths and channel links for review. Hardware stays unchanged."))
            }
            ForEach(offer.previous.presets,id:\.port) { preset in
                Text(verbatim:preset.description).font(mono(11))
                    .fixedSize(horizontal:false,vertical:true)
            }
            Text(L("Only input ranges, bandwidths and channel links will be restored."))
                .font(.caption).foregroundStyle(DeskColor.muted)
                .fixedSize(horizontal:false,vertical:true)
        }
        .controlSize(.small)
        .padding(10).background(DeskColor.accent.opacity(0.08),in:RoundedRectangle(cornerRadius:8))
    }

    private func duplicate(_ from:DeskFrontRow,_ to:DeskFrontRow) -> some View {
        let matches=from.preset.separate==to.preset.separate &&
            (0...1).allSatisfy { from.range($0)==to.range($0) && from.band($0)==to.band($0) }
        let title=L("Copy {0} → {1}",from.id,to.id)
        return Button(title) { desk.copyFront(from,to:to) }
            .controlSize(.small).disabled(to.verified || matches)
            .help(L("Copy both ranges and bandwidths. Saved presets stay unchanged."))
    }

    private func mode(_ row:DeskFrontRow) -> some View {
        let active=row.preset.separate
        let selected=desk.devices.selectedCard==row.id
        let title=row.verified ? L("Verified"):active ? L("Separate"):L("Linked")
        let symbol=row.verified ? "lock.fill":active ? "slider.horizontal.3":"link"
        return Button {
            desk.editFront(row,input:selected ? desk.devices.input:0,.separate(!active))
        } label:{
            HStack(spacing:4) {
                Image(systemName:symbol)
                Text(title).lineLimit(1).minimumScaleFactor(0.84)
            }
            .font(.system(size:11,weight:.medium))
            .frame(width:84,height:28)
            .background(DeskColor.muted.opacity(0.09),in:RoundedRectangle(cornerRadius:6))
        }
        .buttonStyle(.plain)
        .foregroundStyle(active ? DeskColor.ink:DeskColor.accent)
        .disabled(row.verified)
        .accessibilityLabel(row.id+" · "+title)
        .help(active ? L("Link both inputs and use CH0 settings."):L("Set each input separately"))
    }
}

private struct DeskFrontLine:View {
    @ObservedObject var desk:DeskModel
    let row:DeskFrontRow
    let input:Int
    private var path:String {row.id+String(input)}
    private var tint:Color {DeskColor.trace(path)}
    private var selected:Bool {desk.devices.selectedCard==row.id && desk.devices.input==input}

    var body:some View {
        HStack(spacing:12) {
            Button {
                if let index=desk.devices.list.firstIndex(where:{$0.port==row.preset.port}) {
                    desk.focusDevice(index,input:input)
                }
            } label:{
                Text(verbatim:path).font(mono(13,.bold)).foregroundStyle(tint)
                    .frame(width:35,height:27)
                    .background(tint.opacity(selected ? 0.17:0.05),in:RoundedRectangle(cornerRadius:5))
                    .overlay(RoundedRectangle(cornerRadius:5).stroke(tint.opacity(selected ? 0.75:0)))
            }.buttonStyle(.plain)
            HStack(spacing:3) {
                ForEach(TomicProfile.testRanges,id:\.self) { mv in
                    cell(TomicProfile.spanV(mv),unit:"Vpp",on:row.range(input)==mv,edit:.range(mv))
                }
            }
            HStack(spacing:3) {
                ForEach(TomicFrontPreset.bands,id:\.self) { mhz in
                    cell(mhz==300 ? L("Full"):String(mhz),unit:mhz==300 ? "":"MHz",
                         on:row.band(input)==mhz,edit:.band(mhz))
                }
            }.frame(width:144)
        }
    }

    private func cell(_ label:String,unit:String,on:Bool,edit:DeskFrontRow.Edit) -> some View {
        let help=path+" · "+(unit.isEmpty ? L("Full bandwidth"):label+" "+unit)
        return Button {desk.editFront(row,input:input,edit)} label:{
            Text(verbatim:label)
                .font(mono(12,on ? .bold:.medium)).lineLimit(1).minimumScaleFactor(0.8)
                .frame(maxWidth:.infinity,minHeight:27)
                .foregroundStyle(on ? DeskColor.background:DeskColor.ink)
                .background(on ? tint:DeskColor.muted.opacity(0.09),in:RoundedRectangle(cornerRadius:5))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(row.verified)
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(on ? .isSelected:[])
    }
}
