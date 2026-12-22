import SwiftUI

/// Read-only by design. The toolbar sheet has no reference to a live
/// plan. Hardware requests remain on the instrument configuration page.
struct DeskRecordLibrary:View {
    @ObservedObject var desk:DeskModel
    @Environment(\.dismiss) private var dismiss
    @State private var refresh=0
    @State private var items:[DeskLocalPair]?

    var body:some View {
        DeskRecordBrowser(items:items,reload:{refresh+=1},browse:{
            desk.chooseAfterLibrary=true
            dismiss()
        },close:{dismiss()}) { selection in
            guard !desk.locked else {return}
            dismiss()
            desk.openLocalPair(selection)
        }
        .disabled(desk.locked)
        .task(id:refresh) {
            items=nil
            guard let root=desk.streamLibrary else {items=[];return}
            let worker=Task.detached(priority:.utility) {DeskLocalPair.library(root)}
            let rows=await withTaskCancellationHandler(operation:{await worker.value},onCancel:{worker.cancel()})
            if !Task.isCancelled {items=rows}
        }
    }
}

struct DeskRecordBrowser:View {
    let items:[DeskLocalPair]?
    let reload,browse,close:()->Void
    let open:(DeskLocalPair.Selection)->Void
    @State private var filter=0
    @State private var chosen:URL?
    private var visible:[DeskLocalPair] {
        (items ?? []).filter{filter==0 || $0.streaming==(filter==1)}
    }
    private var selected:DeskLocalPair? {visible.first{$0.id==chosen} ?? visible.first}

    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:12) {
                Image(systemName:"tray.full").font(.title2).foregroundStyle(DeskColor.accent)
                Text(L("Dual-card recordings")).font(.title3.weight(.semibold))
                Text(L("On this Mac")).font(.callout).foregroundStyle(DeskColor.muted)
                Spacer()
                Button(action:reload){Image(systemName:"arrow.clockwise")}
                    .disabled(items==nil).accessibilityLabel(L("Reload recordings")).help(L("Reload recordings"))
                Button(L("Open SD200…"),action:browse)
                Button(L("Close"),action:close).keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal,20).frame(height:62).background(DeskColor.panel)
            DeskDivider()
            HStack(spacing:0) {
                VStack(spacing:8) {
                    Picker(L("Recording type"),selection:$filter) {
                        Text(L("All")).tag(0)
                        Text(L("Streams")).tag(1)
                        Text(L("Segmented")).tag(2)
                    }.labelsHidden().pickerStyle(.segmented).padding(.horizontal,12).padding(.top,14)
                    ScrollView {
                        LazyVStack(spacing:5) {
                            ForEach(visible) { row in
                                entry(row,active:selected?.id==row.id)
                            }
                        }.padding(.horizontal,10).padding(.vertical,4)
                    }.id(filter)
                }
                .frame(width:254).background(DeskColor.panel)
                DeskDivider(vertical:true)
                if let selected {
                    ScrollView {
                        DeskPairDetail(pair:selected,open:open).padding(21)
                            .frame(maxWidth:.infinity,alignment:.leading)
                    }.id(selected.id)
                } else {
                    VStack(spacing:12) {
                        if items==nil {
                            ProgressView().controlSize(.small)
                            Text(L("Checking recording headers…"))
                        } else {
                            Image(systemName:"tray").font(.largeTitle).foregroundStyle(DeskColor.accent)
                            Text(L("No matching recordings on this Mac")).font(.headline)
                            Text(L("Open a moved file or an exported series with Open SD200."))
                                .font(.callout).foregroundStyle(DeskColor.muted)
                        }
                    }.frame(maxWidth:.infinity,maxHeight:.infinity)
                }
            }
            DeskDivider()
            HStack(spacing:9) {
                Image(systemName:"lock").foregroundStyle(DeskColor.accent)
                Text(L("Playback only. Opening a recording checks both cards’ data and keeps hardware settings unchanged."))
                Spacer()
            }.font(.callout).foregroundStyle(DeskColor.muted)
                .padding(.horizontal,20).frame(height:43).background(DeskColor.panel)
        }
        .frame(width:930,height:588).background(DeskColor.background)
        .foregroundStyle(DeskColor.ink).environment(\.colorScheme,.dark)
        .accessibilityIdentifier("desk.localPairs")
    }

    private func entry(_ row:DeskLocalPair,active:Bool)->some View {
        Button {
            chosen=row.id
        } label:{
            VStack(alignment:.leading,spacing:7) {
                HStack(spacing:7) {
                    Image(systemName:row.streaming ? "waveform":"square.stack")
                        .foregroundStyle(active ? DeskColor.accent:DeskColor.muted)
                    Text(row.streaming ? L("Dual-card stream"):L("Segmented capture")).font(.headline)
                    Spacer(minLength:1)
                    if row.count>1 {
                        Text(verbatim:"×"+String(row.count)).font(mono(12,.semibold))
                            .foregroundStyle(DeskColor.accent)
                    }
                }
                HStack {
                    Text(row.date,format:.dateTime.month(.twoDigits).day(.twoDigits).hour().minute())
                    Spacer(minLength:3)
                    Text(verbatim:"v"+String(row.version))
                }.font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
            }
            .padding(.horizontal,11).frame(height:62)
            .background(active ? DeskColor.accent.opacity(0.095):DeskColor.well,in:RoundedRectangle(cornerRadius:8))
            .overlay(RoundedRectangle(cornerRadius:8).stroke(active ? DeskColor.accent.opacity(0.7):Color.clear))
            .contentShape(Rectangle())
        }.buttonStyle(.plain).help(row.id.path)
            .accessibilityAddTraits(active ? .isSelected:[])
    }
}

private struct DeskPairDetail:View {
    let pair:DeskLocalPair
    let open:(DeskLocalPair.Selection)->Void
    @State private var current:Int?
    @State private var slot=0

    private var recorded:(Date,DeskRecordedInputs?) {
        switch pair.kind {
        case .stream(let history):
            if let row=history.entries.first(where:{$0.match.round==current}) ?? history.entries.last {
                return (row.modified,DeskRecordedInputs(row.index))
            }
        case .segments(let rows):
            if let row=rows.first(where:{$0.number==current}) ?? rows.last {
                return (row.modified,row.recorded)
            }
        }
        return (pair.date,nil)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:17) {
            let (time,settings)=recorded
            HStack(spacing:9) {
                Text(verbatim:"PXIe-5160").font(.system(size:19,weight:.semibold))
                Text(verbatim:"A + B").font(mono(12,.semibold)).foregroundStyle(DeskColor.accent)
                Spacer()
                Text(time,format:.dateTime.year().month().day().hour().minute().second())
                    .font(.callout.monospacedDigit()).foregroundStyle(DeskColor.muted)
            }
            switch pair.kind {
            case .stream(let history):
                if let record=history.entries.first(where:{$0.match.round==current}) ?? history.entries.last {
                    if history.entries.count>1 {
                        DeskDuoRunPicker(history:history,current:record.match.round) {current=$0}
                    }
                    HStack {
                        Text(L("Dual-card stream")).font(.headline)
                        Text(L("{0} pages per card",record.pages)).foregroundStyle(DeskColor.muted)
                        Spacer()
                        Text(verbatim:"AB.pxduo · "+record.shortName).font(mono(11))
                            .foregroundStyle(DeskColor.muted).help(record.url.path)
                    }
                    DeskDuoTimeline(record:record) { card,page in
                        if let action=pair.stream(record.match.round,card:card,page:page) {open(action)}
                    }.padding(14).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
                }
            case .segments(let rows):
                if let row=rows.first(where:{$0.number==current}) ?? rows.last {
                    if rows.count>1 {
                        HStack(spacing:7) {
                            Label(L("Saved runs"),systemImage:"rectangle.stack")
                                .font(.callout).foregroundStyle(DeskColor.muted)
                            ForEach(rows,id:\.url) { member in
                                let active=member.number==row.number
                                Button {current=member.number} label:{
                                    Text(L("Run {0}",member.number)).font(.callout.weight(.semibold))
                                        .padding(.horizontal,10).frame(height:26)
                                        .foregroundStyle(active ? DeskColor.well:DeskColor.ink)
                                        .background(active ? DeskColor.accent:DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
                                        .contentShape(Rectangle())
                                }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected:[])
                            }
                        }
                    }
                    segments(row)
                }
            }
            if let settings {
                VStack(alignment:.leading,spacing:7) {
                    Label(L("Recorded ranges and filter settings"),systemImage:"slider.horizontal.3")
                        .font(.callout).foregroundStyle(DeskColor.muted)
                    DeskRecordedStrip(values:settings)
                }
            }
        }
    }

    private func segments(_ row:DeskLocalPair.Segment)->some View {
        let name="A"+String(row.input)
        return VStack(alignment:.leading,spacing:16) {
            HStack {
                Text(L("Segmented capture")).font(.headline)
                Text(L("{0} segments per card",row.count)).foregroundStyle(DeskColor.muted)
                Spacer()
                let token=String(row.url.deletingLastPathComponent().lastPathComponent.prefix(8))
                Text(verbatim:"AB.pxjoint · "+token).font(mono(11)).foregroundStyle(DeskColor.muted).help(row.url.path)
            }
            VStack(alignment:.leading,spacing:18) {
                HStack(spacing:10) {
                    Text(verbatim:name).font(mono(14,.semibold)).foregroundStyle(DeskColor.trace(name))
                    Image(systemName:row.rising ? "arrow.up.right":"arrow.down.right")
                        .accessibilityLabel(row.rising ? L("Rising"):L("Falling"))
                    Text(verbatim:String(format:"%+.3g mV",row.level)).font(mono(13))
                    Text(verbatim:"→  PXI_Trig0  →  B").font(mono(12)).foregroundStyle(DeskColor.accent)
                    Spacer()
                    Text(row.internalSteps ? L("Internal step"):L("Input edge")).font(.callout).foregroundStyle(DeskColor.muted)
                }
                LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:6),count:min(row.count,8)),spacing:6) {
                    ForEach(0..<row.count,id:\.self) { i in
                        Button {slot=i} label:{
                            Text(verbatim:"AB"+String(i+1)).font(mono(12,.semibold))
                                .frame(maxWidth:.infinity).frame(height:35)
                                .foregroundStyle(slot==i ? DeskColor.well:DeskColor.ink)
                                .background(slot==i ? DeskColor.accent:DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(slot==i ? .isSelected:[])
                    }
                }
                Button {
                    if let action=pair.segment(row.number,slot:slot) {open(action)}
                } label:{
                    Label(L("Open segment {0} on both cards",slot+1),systemImage:"waveform")
                        .frame(maxWidth:.infinity).frame(height:24)
                }.buttonStyle(.borderedProminent)
            }.padding(16).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
        }
    }
}
