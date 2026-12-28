import SwiftUI

/// A chart never owns a hardware handle. The stop button stays visible while
/// a page is loading, even before the first DMA block arrives.
struct PadFeedScreen: View {
    @ObservedObject var owner: DeskModel
    let source: DeskFeed
    let title: String
    let back: () -> Void
    @StateObject private var analysis=DeskModel()
    @State private var held=false
    @State private var position=1.0
    @State private var offset=0
    @State private var samples=8192
    @State private var failure:String?
    @State private var loaded:DeskFeedReader.Query?
    @State private var playing=false
    @State private var release=false
    @State private var share:PadShare?
    @Environment(\.scenePhase) private var phase

    private var reader: DeskFeedReader {
        let page: DeskFeed
        switch source {
        case let .saved(rec,_):
            page = .saved(rec,Int((Double(max(0,rec.groups-1))*position).rounded()))
        case let .playback(file,_):page = .playback(file,offset)
        default:page = source
        }
        return DeskFeedReader(source:page,samples:samples,estimate:true,held:held)
    }

    var body: some View {
        VStack(spacing:0) {
            if analysis.serial>1 {
                // Keep the inspector alive across seeks. Never label or
                // export the previous page as a failed or pending new page.
                let pending=reader.fixed && loaded != reader.query
                PadScope(desk:analysis,title:title,back:reader.fixed ? back:nil)
                    .disabled(pending).opacity(pending ? 0:1).accessibilityHidden(pending)
                    .overlay {
                        if pending {
                            VStack(spacing:12) {
                                if failure==nil {ProgressView(L("Waiting for samples…"))}
                                Button(PadNavigation.back,action:back)
                            }
                        }
                    }
            } else {
                VStack(spacing:18) {
                    if failure == nil {ProgressView(L("Waiting for samples…"))}
                    if reader.fixed {Button(PadNavigation.back,action:back)}
                }.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            if let message = failure ?? owner.recordWarning ?? owner.liveError {
                Text(message).font(.footnote).foregroundStyle(DeskColor.amber)
                    .lineLimit(3).padding(8).textSelection(.enabled)
            }
            switch source {
            #if !PXIE_PAD_MINI
            case .rolling(let memory,_): live(memory)
            #endif
            case .saved(let rec,_): stored(rec)
            case .playback(let file,_): playback(file)
            default:EmptyView()
            }
        }
        .task(id:reader.query) {
            let current=reader
            await current.follow(analysis,wiring:owner.liveWiring) {failure=$0}
            if !Task.isCancelled && current.fixed && failure == nil {loaded=current.query}
        }
        .onChange(of:phase) { _, next in if next == .background {playing=false} }
        .sheet(item:$share) {PadShareView(item:$0)}
    }

    #if !PXIE_PAD_MINI
    private func live(_ memory:RollingMemory) -> some View {
        VStack(spacing:0) {
            DeskDivider()
            ViewThatFits(in:.horizontal) {
                HStack {rate(memory);Spacer();transport}
                VStack(spacing:6) {rate(memory);transport}
            }.padding(.horizontal,14).padding(.vertical,8)
        }.background(DeskColor.panel)
    }

    private func rate(_ memory:RollingMemory) -> some View {
        TimelineView(.periodic(from:.now,by:0.33)) { _ in
            let first=memory.progress
            let peer=memory.companion?.progress
            let throughput=first.throughput+(peer?.throughput ?? 0)
            let progress=peer == nil ? first:peer.flatMap {first.intersection($0)}
            HStack(spacing:12) {
                Circle().fill(held ? DeskColor.amber:DeskColor.accent).frame(width:8,height:8)
                VStack(alignment:.leading,spacing:3) {
                    Text(held ? L("Display held · still acquiring"):L("Receiving")+" · "+owner.liveCard)
                        .font(.caption.weight(.semibold))
                    Text(verbatim:String(format:"%.1f MB/s  ·  %.1f / %d MiB",throughput,
                        Double(progress?.retained ?? 0)/1048576,first.capacity>>20)).font(mono(12))
                }
            }.fixedSize()
        }
    }

    private var transport: some View {
        HStack(spacing:14) {
            if let writer=owner.continuous {
                Button {writer.finish()} label:{
                    Image(systemName:"record.circle.fill").foregroundStyle(.red).imageScale(.large).frame(width:44,height:44)
                }.disabled(writer.finishing).accessibilityLabel(L("Stop recording"))
            } else {
                Menu {
                    Button(L("Start recording")) {owner.recordLive()}
                    Menu(L("Record by sample count")) {
                        ForEach(DeskBufferRequest.lengths,id:\.self) {n in
                            Button(L("{0} samples per input",n)) {owner.recordLive(samples:n)}
                        }
                    }
                } label:{
                    Image(systemName:"record.circle").imageScale(.large).frame(width:44,height:44)
                }.disabled(owner.sdStopping).accessibilityLabel(L("Start recording"))
            }
            Button {held.toggle()} label:{
                Image(systemName:held ? "play.fill":"pause.fill").frame(width:44,height:44)
            }.disabled(owner.sdStopping || analysis.serial == 1)
                .accessibilityLabel(held ? L("Resume display"):L("Hold display"))
            Button {
                owner.continuous?.finish()
                owner.stop()
            } label:{
                Label(owner.sdStopping ? L("Stopping…"):L("Stop Live"),systemImage:"stop.fill")
                    .font(.headline).foregroundStyle(DeskColor.well).frame(minHeight:30)
            }.buttonStyle(.borderedProminent).tint(DeskColor.amber)
                .disabled(owner.sdStopping).keyboardShortcut(.space,modifiers:[])
                .accessibilityIdentifier("pad.stop")
        }.fixedSize()
    }

    #endif

    private func stored(_ recording:SD200LiveRecording) -> some View {
        VStack(spacing:4) {
            DeskDivider()
            HStack {
                Text(L("History")).font(.caption)
                Slider(value:$position,in:0...1).accessibilityLabel(L("History"))
                Text(verbatim:"\(Int((Double(max(0,recording.groups-1))*position).rounded())*2+1) / \(recording.groups*2)")
                    .font(mono(12)).lineLimit(1).minimumScaleFactor(0.7)
            }
            if owner.liveRecording === recording {
                HStack {
                    Button(L("Release from RAM"),role:.destructive) {
                        if owner.liveUnsaved {release=true} else {owner.releaseLive();back()}
                    }.frame(minHeight:44)
                    Spacer()
                    if let url=owner.liveSaved {
                        Button {share=PadShare(url:url)} label:{Label(L("Share recording"),systemImage:"square.and.arrow.up")}
                    } else {
                        Button(owner.liveSaving ? L("Saving…"):L("Save .scope…")) {owner.exportLive()}
                            .buttonStyle(.bordered)
                    }
                }.disabled(owner.locked)
            }
        }.padding(.horizontal,16).padding(.bottom,6)
        .alert(L("Release from RAM"),isPresented:$release) {
            Button(L("Release from RAM"),role:.destructive) {owner.releaseLive();back()}
            Button(L("Cancel"),role:.cancel) {}
        } message:{Text(L("The previous Live history will be released from RAM."))}
    }

    private func playback(_ file:DeskContinuousFile) -> some View {
        let count=Int(file.index.groups)
        let step=samples/2
        let last=max(0,count-step)
        return VStack(spacing:2) {
            DeskDivider()
            if !file.index.complete {
                Text(L("Recording interrupted. Only the contiguous prefix was saved.")).font(.caption).foregroundStyle(DeskColor.amber)
            }
            HStack {
                Slider(value:Binding(get:{Double(offset)},set:{offset=min(last,Int($0));playing=false}),in:0...Double(max(1,last)))
                    .disabled(last==0).accessibilityLabel(L("Playback position"))
                Text(verbatim:"\(offset*2+1) / \(count*2)").font(mono(12)).lineLimit(1).minimumScaleFactor(0.65)
            }
            HStack {
                Button {offset=max(0,offset-step);playing=false} label:{Image(systemName:"backward.end.fill").frame(width:44,height:44)}
                    .disabled(offset==0).accessibilityLabel(L("Previous"))
                Button {
                    if offset>=last {offset=0}
                    playing.toggle()
                } label:{Image(systemName:playing ? "pause.fill":"play.fill").frame(width:44,height:44)}
                    .disabled(last==0).accessibilityLabel(playing ? L("Pause"):L("Play"))
                Button {offset=min(last,offset+step);playing=false} label:{Image(systemName:"forward.end.fill").frame(width:44,height:44)}
                    .disabled(offset>=last).accessibilityLabel(L("Next"))
                Spacer()
                Picker(L("Samples per input"),selection:$samples) {
                    ForEach(DeskFeed.pageSizes,id:\.self) {n in Text(n,format:.number).tag(n)}
                }.labelsHidden().onChange(of:samples) { _, n in offset=min(offset,max(0,count-n/2));playing=false }
            }
        }.padding(.horizontal,16)
        .task(id:playing) {
            while playing && !Task.isCancelled {
                do {try await Task.sleep(for:.milliseconds(200))} catch {return}
                guard offset<last,failure == nil else {playing=false;return}
                if analysis.serial>1, analysis.frame.first/2==Int(file.index.firstGroup)+offset {
                    offset=min(last,offset+step)
                }
            }
        }
    }
}
