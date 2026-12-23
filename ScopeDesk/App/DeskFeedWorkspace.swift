import SwiftUI

/// The acquisition model owns the driver and stop controls. A separate
/// analysis model keeps the inspector usable while that hardware is busy.
struct DeskFeedWorkspace:View {
    @ObservedObject var analysis:DeskModel
    @ObservedObject var language:DeskLanguage
    let source:DeskFeed
    let name:String
    let actions:AnyView
    let controls:AnyView
    @Binding var held:Bool
    @Binding var estimate:Bool
    @State private var samples=8192
    @State private var canEstimate=false
    @State private var failure:String?

    private struct Query:Equatable {
        let identity:ObjectIdentifier
        let card:String
        let offset:Int
        let samples:Int
        let estimate,held:Bool
    }
    private var query:Query {
        switch source {
        case let .rolling(memory,card):
            return Query(identity:ObjectIdentifier(memory),card:card,offset:0,samples:samples,estimate:estimate,held:held)
        case let .saved(recording,offset):
            return Query(identity:ObjectIdentifier(recording),card:recording.cards,offset:offset,samples:samples,estimate:estimate,held:false)
        case let .stream(monitor,card):
            return Query(identity:ObjectIdentifier(monitor),card:card,offset:0,samples:samples,estimate:estimate,held:held)
        }
    }
    private var receiving:Bool {
        if case .saved=source {return false}
        return !held && analysis.pcmBus==nil
    }

    private var isStream:Bool {
        if case .stream=source {return true}
        return false
    }

    private var acquisition:some View {
        VStack(alignment:.leading,spacing:14) {
            controls
            if !isStream {
                Picker(L("Samples per input"),selection:$samples) {
                    ForEach([1024,4096,8192,16384,32768],id:\.self) {Text(String($0)).tag($0)}
                }.disabled(held)
            }
            if canEstimate {
                Picker(L("Display unit"),selection:$estimate) {
                    Text(verbatim:"ADC").tag(false)
                    Text(verbatim:"≈ mV").tag(true)
                }.pickerStyle(.segmented).disabled(held)
            }
        }
    }

    var body:some View {
        let workspace=DeskWorkspace(desk:analysis,language:language)
        VStack(spacing:0) {
            if analysis.serial>1 {
                GeometryReader { size in
                    workspace.toolbar(dense:size.size.width<1350,feedActions:actions,feedName:name)
                }.frame(height:60)
                DeskDivider()
                HStack(spacing:0) {
                    workspace.signalWorkspace(receiving:receiving,hold:receiving ? $held:nil)
                    DeskDivider(vertical:true)
                    DeskInspector(desk:analysis,language:language,feedControls:AnyView(acquisition))
                        .frame(width:322).background(DeskColor.panel)
                }
            } else {
                HStack {
                    PulseMark().frame(width:32,height:24)
                    Text(name).font(.headline)
                    Spacer()
                    actions
                }.padding(.horizontal,18).frame(height:60).background(DeskColor.panel)
                DeskDivider()
                HStack(spacing:0) {
                    ProgressView(L("Waiting for samples…")).frame(maxWidth:.infinity,maxHeight:.infinity)
                    DeskDivider(vertical:true)
                    ScrollView {acquisition.padding(17)}.frame(width:322).background(DeskColor.panel)
                }
            }
            if let warning=failure ?? analysis.analysisError {
                Text(warning).font(.callout).foregroundStyle(DeskColor.amber).lineLimit(2).padding(6)
            }
        }
        .task(id:query) {await follow(query)}
        .task(id:analysis.key) {
            if analysis.serial>1 {await analysis.refreshForView()}
        }
        .alert("ScopeDesk",isPresented:Binding(get:{analysis.error != nil},set:{if !$0 {analysis.error=nil}})) {
            Button(L("OK")) {analysis.error=nil}
        } message:{Text(analysis.error ?? "")}
    }

    /// Backpressure is limited to the preview. Never queue a second analysis
    /// while the previous one is running or read hardware from this view.
    @MainActor private func follow(_ request:Query) async {
        var position:UInt64?
        while !Task.isCancelled {
            if request.held && analysis.serial>1 {return}
            do {
                if let next=try await analysis.updateFeed(source,samples:request.samples,
                                                         estimate:request.estimate,after:position) {
                    guard !Task.isCancelled else {return}
                    failure=nil
                    position=next.position
                    canEstimate=next.canEstimate
                    if case .saved=source {return}
                }
            } catch {
                guard !Task.isCancelled else {return}
                failure=error.scopeDescription
                if case .saved=source {return}
            }
            do {try await Task.sleep(nanoseconds:80_000_000)} catch {return}
        }
    }
}

struct DeskStreamWorkspace:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var language:DeskLanguage
    let monitor:SD200StreamMonitor
    let run:DeskTransfer
    @StateObject private var analysis=DeskModel()
    @State private var held=false
    @State private var estimate=false
    @State private var card="A"
    @State private var overview=false

    private var actions:some View {
        HStack {
            Button {overview.toggle()} label:{
                Label(overview ? L("Analyze"):L("Overview"),systemImage:overview ? "chart.xyaxis.line":"waveform")
            }
            if !overview {
                Button {held.toggle()} label:{
                    Label(held ? L("Resume display"):L("Hold display"),systemImage:held ? "play":"pause")
                }.disabled(analysis.serial==1)
            }
            Button(role:.destructive) {desk.stop()} label:{
                Label(L("Stop"),systemImage:"stop.fill")
            }.disabled(desk.sdStopping || monitor.handoff?.receiving==true).keyboardShortcut("r")
        }
    }

    private var controls:some View {
        VStack(alignment:.leading,spacing:12) {
            Text(run.label).font(.headline)
            if run.action == .duo {
                Picker(L("Input module"),selection:$card) {
                    Text("A").tag("A")
                    Text("B").tag("B")
                }.pickerStyle(.segmented).disabled(held)
                Text(run.timing == .sharedStart ? L("Shared start requested on PXI_Trig0. Sample phase is unverified."):
                    L("Independent starts. Matching window or record numbers do not align the sample clocks."))
                    .font(.caption).foregroundStyle(DeskColor.amber)
            }
            TimelineView(.periodic(from:.now,by:0.25)) { _ in
                if let volume=monitor.volume {
                    ProgressView(value:volume.fraction)
                    Text(DeskStreamPlan.storage(volume.bytes)+" / "+DeskStreamPlan.storage(volume.target))
                        .monospacedDigit()
                }
            }
        }
    }

    var body:some View {
        VStack(spacing:0) {
            if overview {
                HStack {Text(run.label);Spacer();actions}.padding(16)
                DeskTransferWorkspace(run:run,stream:monitor,full:nil,stopping:desk.sdStopping)
            } else {
                DeskFeedWorkspace(analysis:analysis,language:language,
                    source:.stream(monitor,run.action.singleCard ?? card),name:"Stream",
                    actions:AnyView(actions),controls:AnyView(controls),held:$held,estimate:$estimate)
            }
            DeskDivider()
            TimelineView(.periodic(from:.now,by:0.25)) { _ in
                if let handoff=monitor.handoff {SD200MemoryProgress(handoff:handoff)}
                else {
                    HStack {
                        Text(held ? L("Display held · still recording"):desk.status)
                        Spacer()
                        Text(L("Keep external cables disconnected."))
                        Text(run.began,style:.timer).monospacedDigit().frame(width:70)
                    }.font(.caption).padding(.horizontal,16).frame(height:32)
                }
            }
        }
    }
}
