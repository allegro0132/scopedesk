import SwiftUI

/// Diagnostic text comes only from the PCI inventory already on display.
struct DeskJointStopPanel:View {
    let stop:DeskJointHalt
    @State private var expanded=false

    private func hex(_ value:Int?)->String {
        guard let value,value>=0,value<Int(UInt32.max) else {return "—"}
        return "0x"+String(value,radix:16,uppercase:true)
    }
    private func progress(_ card:String,_ pages:Int) -> some View {
        let count=DeskJointHalt.Readback.pages
        return HStack(spacing:8) {
            Text(verbatim:card).font(mono(11))
            ProgressView(value:Double(pages),total:Double(count)).tint(pages==count ? DeskColor.muted:DeskColor.amber)
            Text(L("{0}/{1} pages",pages,count)).font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
        }.accessibilityElement(children:.combine)
    }
    @ViewBuilder private func linkDetails(_ read:DeskJointHalt.Readback) -> some View {
        Text(verbatim:"B   DMA "+hex(read.stage)+" / "+hex(read.failure)+"   BAR0 "+hex(read.address))
            .font(mono(11))
        if let polls=read.polls,let master=read.masterUS {
            Text(verbatim:"Seek "+hex(read.seek)+"   Status "+hex(read.state)+"   Read "+hex(read.observed))
                .font(mono(11))
            Text(L("{0} polls · bus master active for {1} µs",polls,master))
            if read.waited==1 { Text(L("A transient memory status was observed once.")) }
        } else {
            Text(L("This driver did not record the register value."))
        }
    }
    private var detail:String {
        guard let bits=stop.issues,bits>0 else {
            return L("The driver did not identify a specific idle check.")
        }
        let names:[(Int,String)]=[
            (1,L("Register read count")),(2,L("DMA address mode")),
            (4,L("Waveform stream")),(8,L("Timestamp stream")),
            (0xf0,L("Onboard memory")),(0x300,L("DMA channel state")),
            (0xc00,L("Active DMA engines")),(0x1000,L("DMA end status"))
        ]
        return names.compactMap {bits & $0.0 != 0 ? $0.1:nil}.joined(separator:" · ")
    }
    var body:some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(spacing:10) {
                Image(systemName:"exclamationmark.shield.fill").foregroundStyle(DeskColor.amber)
                Text(L("Group {0} stopped",stop.group)).font(.headline)
                if let read=stop.readback {
                    Text(L("Card B · waveform transfer · segment {0}",read.slot)).font(.callout.weight(.medium))
                        .foregroundStyle(DeskColor.amber)
                } else if let card=stop.snapshotCard {
                    Text(L("Card {0} · DMA idle check",card)).font(.callout.weight(.medium))
                        .foregroundStyle(DeskColor.amber)
                }
                Spacer(minLength:0)
                Text(L("Read only")).font(.caption.weight(.medium)).foregroundStyle(DeskColor.muted)
            }
            Text(DeskClockEvidence.pilotStop([stop.source,stop.listener],group:stop.group) ??
                 (stop.preArm ? L("The cards stopped before arming. This group has no new samples.") :
                  L("Acquisition stopped. This group has no verified record.")))
                .font(.callout).fixedSize(horizontal:false,vertical:true)
            if let read=stop.readback {
                progress("A",DeskJointHalt.Readback.pages)
                progress("B",read.completed)
            } else if stop.snapshotCard != nil,let mask=stop.issues,mask>0 {
                Text(detail).font(.callout).foregroundStyle(DeskColor.amber)
                    .fixedSize(horizontal:false,vertical:true)
            }
            DisclosureGroup(isExpanded:$expanded) {
                VStack(alignment:.leading,spacing:6) {
                    if stop.snapshotCard != nil {
                        if stop.issues==nil || stop.issues==0 {
                            Text(detail).fixedSize(horizontal:false,vertical:true)
                        } else {
                            Text(verbatim:"Wave "+hex(stop.idleWave)+"    Timestamp "+hex(stop.idleStamp) +
                                 "    Stop "+hex(stop.stoppedMask)+"    Mask "+hex(stop.issues))
                                .font(mono(11))
                        }
                    }
                    if let read=stop.readback {
                        linkDetails(read)
                    } else {
                        ForEach([0,1],id:\.self) { i in
                        let p=i==0 ? stop.source:stop.listener
                        let error=hex(p["JointEventFailure"])
                        let stage=hex(p["JointEventStage"])
                        let at=hex(p["JointEventAt"])
                        let front=hex(p["JointFrontPhase"])
                        let flags=hex(p["JointEventFlags"])
                        Text(verbatim:(i==0 ? "A":"B")+"   DMA "+stage+" / "+error +
                             "   BAR0 "+at+"   Flags "+flags+"   AFE "+front).font(mono(11))
                        }
                    }
                    Text(L("BAR0 shows the last read. Recover the driver before acquiring again."))
                        .fixedSize(horizontal:false,vertical:true)
                }.textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading).padding(.top,5)
            } label:{
                Text(L("Driver details · v{0}",stop.version))
            }
            .font(.caption).foregroundStyle(DeskColor.muted)
        }
        .padding(14).frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.amber.opacity(0.07),in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(DeskColor.amber.opacity(0.28)))
        .accessibilityIdentifier("desk.joint.stopped")
    }
}

/// Lookup is scoped to a completed driver binding. It is never scheduled
/// for unrelated USB devices, partial setups or the waveform view.
struct DeskJointShelf:View {
    @ObservedObject var desk:DeskModel
    let match:DeskJointMatch
    @State private var offers:[DeskJointSession]?
    @State private var reload=0
    @State private var selected=0

    private struct Request:Equatable {
        let match:DeskJointMatch
        let pass:Int
    }

    var body:some View {
        Group {
            if let offers,let groups=DeskJointSession.ordered(offers,for:match),let latest=groups.last {
                let record=groups.first(where:{$0.group==selected}) ?? latest
                VStack(alignment:.leading,spacing:8) {
                    if latest.group>0 {
                        HStack(spacing:12) {
                            Text(L("Saved groups")).font(.callout.weight(.medium))
                            Picker(L("Saved groups"),selection:Binding(get:{record.group},set:{selected=$0})) {
                                ForEach(groups,id:\.group) { item in
                                    Text(L("Group {0}",item.group)).tag(item.group)
                                }
                            }
                            .pickerStyle(.segmented).labelsHidden()
                            .frame(maxWidth:CGFloat(95*groups.count))
                            .accessibilityIdentifier("desk.series.picker")
                            if groups.count<latest.group {
                                Text(L("Only linked groups are shown. Open other files manually."))
                                    .font(.caption).foregroundStyle(DeskColor.amber)
                                    .fixedSize(horizontal:false,vertical:true)
                            }
                            Spacer(minLength:1)
                        }
                    }
                    DeskJointTile(desk:desk,record:record,refresh:{reload += 1}).id(record.url)
                }
            } else {
                HStack(spacing:12) {
                    if let offers {
                        Image(systemName:"folder")
                        Text(DeskJointSession.ordered(offers,for:match) != nil ?
                            L("No matching dual-card record here. You can open a moved file.") :
                            L("More than one record matches this pair. Choose a file to open."))
                            .fixedSize(horizontal:false,vertical:true)
                        Spacer()
                        Button {reload += 1} label:{Image(systemName:"arrow.clockwise")}
                            .help(L("Search this session again"))
                        Button(L("Open SD200…")) {desk.chooseSD200()}
                    } else {
                        ProgressView().controlSize(.small)
                        Text(L("Looking for this pair’s recording…"))
                        Spacer()
                    }
                }
                .font(.callout).foregroundStyle(DeskColor.muted)
                .padding(15).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
            }
        }
        .disabled(desk.locked || desk.waitingForDevice)
        .task(id:Request(match:match,pass:reload)) {
            offers=nil
            selected=0
            guard let root=desk.streamLibrary else {return}
            let worker=Task.detached(priority:.utility) {
                DeskJointSession.candidates(in:root,for:match)
            }
            let options=await withTaskCancellationHandler(operation:{await worker.value},onCancel:{worker.cancel()})
            if !Task.isCancelled,desk.jointMatch==match {offers=options}
        }
    }
}

struct DeskJointTile:View {
    @ObservedObject var desk:DeskModel
    let record:DeskJointSession
    var refresh:(()->Void)?=nil
    @State private var hover:Int?
    private var input:String {"A"+String(record.input)}
    private var edgeLabel:String {
        input + (record.rising ? " ↑  ":" ↓  ") + String(format:"%.5g mV",record.levelMV)
    }
    private var agreement:String {
        record.maximumDelta==0 ? L("All {0} interval comparisons agree",record.intervals.count) :
            L("{0} comparisons · largest difference 1 tick",record.intervals.count)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack(spacing:12) {
                Image(systemName:"waveform.path.ecg").foregroundStyle(DeskColor.accent)
                Text(record.match.historyOnly ? L("Saved group {0} · {1} records",record.group,record.count) :
                    L("This session · {0} shared records",record.count)).font(.headline)
                Text(verbatim:edgeLabel).font(mono(13,.semibold)).foregroundStyle(DeskColor.trace(input))
                Spacer(minLength:2)
                Text(verbatim:"AB.pxjoint  ·  "+record.folderLabel)
                    .font(mono(11)).foregroundStyle(DeskColor.muted).lineLimit(1)
                    .help(record.url.path)
                if let refresh {
                    Button(action:refresh) {Image(systemName:"arrow.clockwise")}
                        .controlSize(.small)
                        .help(L("Search this session again"))
                        .accessibilityLabel(L("Search this session again"))
                }
                Button(L("Open SD200…")) {desk.chooseSD200()}.controlSize(.small)
            }
            HStack(spacing:8) {
                Text(record.internalSteps ? L("Internal step") : L("Fixed input bias"))
                Text(verbatim:"·")
                Text(agreement)
                Spacer(minLength:2)
                Text(L("Ticks since previous record")).foregroundStyle(DeskColor.muted)
            }.font(.caption)
            LazyVGrid(columns:Array(repeating:GridItem(.flexible(minimum:102),spacing:9),
                                    count:min(4,record.count)),spacing:9) {
                ForEach(1...record.count,id:\.self) { section in
                    cell(section)
                }
            }
            Text(L("Select a record to verify the file and open both cards at the trigger. Clock phase is unverified."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }
        .foregroundStyle(DeskColor.ink)
        .padding(17)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .disabled(desk.locked || record.match != desk.jointMatch)
    }

    private func cell(_ slot:Int) ->some View {
        let previous=record.intervals.first {$0.first==slot-1 && $0.last==slot}
        let highlight=hover==slot
        return Button {
            desk.openJoint(record,segment:slot)
        } label:{
            VStack(alignment:.leading,spacing:7) {
                HStack {
                    Text(verbatim:"AB"+String(slot)).font(mono(13,.bold))
                    Spacer()
                    if previous?.delta==1 {Text(verbatim:"Δ 1").foregroundStyle(DeskColor.amber)}
                    Image(systemName:"arrow.up.right").foregroundStyle(DeskColor.accent)
                }
                HStack {
                    VStack(alignment:.leading,spacing:5) {
                        ticks("A",value:previous?.a)
                        ticks("B",value:previous?.b)
                    }
                    Spacer(minLength:2)
                }
            }.font(mono(11)).padding(12)
            .background(highlight ? DeskColor.accent.opacity(0.10):DeskColor.well,in:RoundedRectangle(cornerRadius:8))
            .overlay(RoundedRectangle(cornerRadius:8).stroke(highlight ? DeskColor.accent:DeskColor.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).onHover { inside in
            if inside {hover=slot} else if hover==slot {hover=nil}
        }
        .help(L("Open record {0} on both cards",slot))
        .accessibilityIdentifier("desk.joint.record."+String(slot))
        .accessibilityHint(L("Open record {0} on both cards",slot))
    }

    private func ticks(_ card:String,value:UInt64?) ->some View {
        HStack(spacing:10) {
            Text(verbatim:card).foregroundStyle(DeskColor.trace(card+"0"))
            if let value {Text(verbatim:String(value))}
            else {Text(L("First reference")).font(.caption).foregroundStyle(DeskColor.muted)}
        }
    }
}
