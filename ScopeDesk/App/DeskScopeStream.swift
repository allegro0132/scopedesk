#if PXIE_NATIVE_DESK && os(macOS)
import SwiftUI

/// Rolling capture and the multi-listener finite route reuse the same
/// selected plan, channel presentation and time viewport as hardware Live.
struct DeskScopeStream:View {
    @ObservedObject var desk:DeskModel
    @ObservedObject var console:DeskFleetConsole
    @ObservedObject var scope:DeskScopeGroup
    var hardware=false
    @State private var segment=0
    @State private var switching=false

    private var plan:FleetPlan {console.selected}
    private var running:Bool {console.inUse(plan.id)}
    private var busy:Bool {console.usingHardware || desk.locked || desk.readingTables ||
        desk.devicesSleeping || desk.replacingDriver || console.scanning || switching}
    private var shared:Bool {plan.timing == .sharedStart}
    private var capture:DeskFleetConsole.Item? {console.displayedRecording}
    private var session:Session {
        .init(id:plan.id,active:console.running[plan.id].map(ObjectIdentifier.init),saved:capture?.id,
              members:plan.members.map(\.id),source:plan.source,segment:segment)
    }
    private struct Session:Hashable {
        let id:UUID
        let active:ObjectIdentifier?
        let saved:UUID?
        let members:[FleetBinding]
        let source:FleetBinding?
        let segment:Int
    }

    private func scene()->ScopeScene? {
        let plan=console.selected
        if let item=capture,case .buffer(let data)=item.capture {
            let traces=data.tracks.compactMap {ScopeTrace.segment($0,segment,key:item.id)}
            return ScopeScene(traces:traces,timing:L("Shared event · sample phase unverified"))
        }
        let memories:[FleetBinding:RollingMemory]
        if let run=console.running[plan.id] {memories=run.memories}
        else if let item=capture,case .live(let data)=item.capture {
            memories=Dictionary(uniqueKeysWithValues:data.tracks.map {($0.id,$0.recording.memory)})
        } else {memories=[:]}
        if memories.isEmpty {
            let blanks=plan.members.map {member -> ScopeTrace in
                let n=hardware ? FullAnalogRecord.groups*2:member.windowMiB<<18
                let step=hardware ? 0.4:1e9/member.rate.samplesPerSecond
                return .init(card:member.id,clock:.init(samples:n,stepNS:step,zero:Double(hardware ? n/2:n-1),latest:!hardware),lanes:[])
            }
            return .init(traces:blanks,timing:hardware ? L("Hardware REF"):L("Rolling memory"))
        }
        let progress=memories.mapValues(\.progress)
        var common:RollingMemory.Progress?
        if shared {
            guard plan.members.count==progress.count else {return nil}
            for p in progress.values {
                if let old=common {
                    guard let both=old.intersection(p),both.retained>0 else {return nil}
                    common=both
                } else {common=p}
            }
        }
        let traces=plan.members.compactMap {member -> ScopeTrace? in
            guard let memory=memories[member.id],let p=common ?? progress[member.id],p.retained>0 else {return nil}
            return .stream(member,memory,p)
        }
        guard !shared || traces.count==plan.members.count else {return nil}
        let text=shared ? L("Shared start · common retained interval"):
            plan.members.count>1 ? L("Independent · newest sample per module"):L("Rolling memory")
        return ScopeScene(traces:traces,timing:text)
    }

    private func configure() {
        scope.reconcile(console)
        guard !running else {return}
        if hardware,plan.members.count>2,shared,plan.buffer?.analog != true {
            console.edit {$0.buffer = .init(segments:2,analog:true)}
        }
    }
    private var blocked:String? {
        if hardware && (plan.buffer?.analog != true || !shared || plan.members.count<3) {
            return L("Select an analog source and two or more listeners.")
        }
        if !hardware && plan.buffer != nil {return L("Choose a rolling group or switch to hardware trigger.")}
        return console.reason(plan)
    }
    private func switchTrigger() {
        guard !switching else {return}
        if running {console.stop(plan.id)}
        switching=true
    }

    var body:some View {
        VStack(spacing:0) {
            if !hardware {DeskRecoveryBar(desk:desk)}
            toolbar
            DeskScopeStrip(desk:desk,console:console,scope:scope,rolling:!hardware,changeMode:{mode in
                scope.choose(mode,console:console,rolling:!hardware)
                if !hardware,mode == .phase {switchTrigger()}
            })
            DeskDivider()
            HStack(spacing:0) {
                DeskScopePlot(scope:scope,members:plan.members.map(\.id),scene:scene,
                              running:running,rolling:!hardware).id(session)
                DeskDivider(vertical:true)
                sidebar.frame(width:322).background(DeskColor.panel)
            }
        }
        .onAppear {configure()}
        .onChange(of:console.rows) {_ in configure()}
        .onChange(of:plan) {_ in segment=0;configure()}
        .onChange(of:capture?.id) {_ in segment=0}
        .task {
            guard !hardware else {return}
            while !Task.isCancelled {
                if !desk.devicesSleeping,!desk.replacingDriver,!running,!scope.configuring {
                    if await scope.discover(console,desk:desk) {configure()}
                }
                do {try await Task.sleep(nanoseconds:2_000_000_000)} catch {return}
            }
        }
        .task(id:switching) {
            guard switching else {return}
            while running || console.scanning {
                do {try await Task.sleep(nanoseconds:30_000_000)} catch {return}
            }
            guard !Task.isCancelled else {return}
            switching=false
            if hardware {desk.openGroupStream()}
            else {desk.enterHardwareCanvas()}
        }
    }

    private var toolbar:some View {
        HStack(spacing:14) {
            DeskNavigation(desk:desk,hardware:{
                if desk.devices.observation.status?.cards.map(\.port)==[2,3] {
                    desk.hardwareCanvas=false;desk.openHardwareSettings()
                } else {scope.configuring=true}
            },live:{},navigationLocked:busy)
            Spacer()
            if !hardware,desk.canUseSoftwareScope(plan) {
                Button {desk.openSoftwareScope(plan)} label:{
                    Label(L("Software trigger"),systemImage:"waveform.path")
                }.disabled(busy).help(L("Software trigger and analysis for the selected inputs"))
                    .accessibilityIdentifier("scope.software")
            }
            Picker(L("Acquisition"),selection:Binding(get:{hardware},set:{if $0 != hardware {switchTrigger()}})) {
                Text(L("Rolling memory")).tag(false)
                Text(L("Hardware trigger")).tag(true)
            }.labelsHidden().pickerStyle(.segmented).fixedSize().accessibilityIdentifier("scope.acquisition")
                .disabled(switching || (console.usingHardware && !running))
            if running {
                Button {console.stop(plan.id)} label:{Label(L("Stop group"),systemImage:"stop.fill")}
                    .keyboardShortcut(.space,modifiers:[]).buttonStyle(.borderedProminent)
                    .tint(.red).accessibilityIdentifier("scope.stream.stop")
            } else {
                Button {if blocked==nil {console.start()}} label:{
                    Label(hardware ? L("Single"):L("Start"),systemImage:"play.fill")
                }.keyboardShortcut(.space,modifiers:[]).buttonStyle(.borderedProminent)
                    .disabled(blocked != nil || desk.locked || desk.readingTables || desk.devicesSleeping ||
                              desk.replacingDriver || switching || scope.anyRunning || desk.squareSource != nil)
                    .accessibilityIdentifier("scope.stream.start")
            }
        }.padding(.horizontal,16).frame(height:60)
    }

    private var sidebar:some View {
        ScrollViewReader {proxy in
            memberList.onChange(of:scope.focus(plan)) {id in
                if !hardware,let id {proxy.scrollTo(id)}
            }
        }
    }
    private var memberList:some View {
        ScrollView {
            VStack(alignment:.leading,spacing:15) {
                HStack {
                    Image(systemName:hardware ? "waveform.path.ecg":"memorychip").foregroundStyle(DeskColor.accent)
                    Text(hardware ? L("Shared trigger"):L("Rolling memory")).font(.headline)
                    Spacer()
                    if running {ProgressView().controlSize(.small)}
                }
                if !running,let last=console.records.last {
                    recordings(last)
                    Divider()
                }
                if let notice=console.notice ?? blocked {
                    Text(verbatim:notice).font(.callout).foregroundStyle(DeskColor.amber)
                        .fixedSize(horizontal:false,vertical:true).textSelection(.enabled)
                }
                if hardware {
                    joint
                } else {
                    if plan.buffer != nil {
                        Button(L("Use rolling memory")) {console.edit {$0.buffer=nil}}.disabled(running)
                    } else {
                        Text(shared ? L("PXI_Clk10 · One source, all listeners armed before the pulse. Phase needs a common signal."):
                            L("Independent rates. Each trace ends at its own newest sample."))
                            .foregroundStyle(DeskColor.muted).font(.callout).fixedSize(horizontal:false,vertical:true)
                        if shared {Text(L("Use Hardware trigger for a shared analog edge.")).font(.caption)}
                        ForEach(plan.ordered) {member in streamMember(member).id(member.id)}
                    }
                }
                if let other=console.plans.first(where:{$0.id != plan.id}) {
                    Divider()
                    Button(L("Stop {0}",other.name)) {console.stop(other.id)}
                }
            }.frame(maxWidth:.infinity,alignment:.leading).padding(17)
        }
    }
    private func recordings(_ last:DeskFleetConsole.Item)->some View {
        let current=capture
        return VStack(alignment:.leading,spacing:6) {
            if let item=current {
                let matching=console.records.reversed().filter {$0.capture.plan==plan}
                if matching.count>1 {
                    Picker(L("Current recording"),selection:Binding(get:{item.id},set:{console.shown=$0})) {
                        ForEach(matching) {entry in
                            Text(verbatim:"#\(entry.number) · \(entry.sizeMiB) MiB").tag(entry.id)
                        }
                    }.pickerStyle(.menu).accessibilityIdentifier("scope.recording")
                } else {
                    Label(L("Current #{0} · {1} MiB",item.number,item.sizeMiB),
                          systemImage:"memorychip").monospacedDigit()
                }
            }
            Text(verbatim:console.recordingSummary).font(.caption).monospacedDigit()
                .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            Button(L("View recordings…")) {
                console.shown=(current ?? last).id
                scope.configuring=true
            }.accessibilityIdentifier("scope.recordings")
        }
    }
    private func streamMember(_ member:FleetPlan.Member)->some View {
        let id=member.id
        let row=console.rows.first {$0.id==id}
        let focused=scope.focus(plan)==id && plan.members.count>1
        let choices=RollingRate.choices(paired:shared,version:row?.version)
        return VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(verbatim:id.label+"  ·  PXIe-5160").font(mono(12,.semibold))
                    .foregroundStyle(focused ? DeskColor.accent:DeskColor.ink)
                Spacer()
                if plan.source==id {Text(L("Source")).foregroundStyle(DeskColor.accent)}
            }
            if let run=console.running[plan.id],let memory=run.memories[id] {
                TimelineView(.periodic(from:.now,by:0.25)) {_ in
                    let p=memory.progress
                    ProgressView(value:Double(p.retained),total:Double(p.capacity))
                    HStack {
                        Text(verbatim:String(format:"%.1f MB/s",p.throughput)).font(mono(11))
                        Spacer()
                        if !shared && !run.finished.contains(id) {
                            Button(L("Stop module")) {run.stop(id)}
                        }
                    }
                    if let text=run.failures[id] {Text(verbatim:text).foregroundStyle(DeskColor.amber)}
                }
            }
            Picker(L("Sample rate"),selection:Binding(get:{member.rate},set:{scope.changeStream(id,console:console,rate:$0)})) {
                ForEach(choices,id:\.self) {r in Text(verbatim:compact(r.samplesPerSecond,"S/s",digits:5)).tag(r)}
            }.disabled(running || (shared && plan.source != id))
            Picker(L("RAM window"),selection:Binding(get:{member.windowMiB},set:{scope.changeStream(id,console:console,window:$0)})) {
                ForEach(member.rate.windowSizes,id:\.self) {n in Text(verbatim:"\(n) MiB").tag(n)}
            }.disabled(running || (shared && plan.source != id))
            Text(verbatim:compact(Double(member.windowMiB<<18)/member.rate.samplesPerSecond,"s")+"  ·  " +
                 String(format:"%.1f MB/s",member.rate.bytesPerSecond/1e6)).font(mono(11)).foregroundStyle(DeskColor.muted)
        }.padding(12).background(DeskColor.background,in:RoundedRectangle(cornerRadius:8))
            .overlay(RoundedRectangle(cornerRadius:8)
                .stroke(focused ? DeskColor.accent.opacity(0.48):Color.clear).allowsHitTesting(false))
    }

    private func edge<T>(_ member:FleetPlan.Member,_ key:WritableKeyPath<FleetPlan.Edge,T>)->Binding<T> {
        Binding(get:{(member.edge ?? .zero)[keyPath:key]},set:{value in
            console.editEdge(member.id) {$0[keyPath:key]=value}
        })
    }
    @ViewBuilder private var joint:some View {
        if let spec=plan.buffer,let source=plan.ordered.first {
            Text(verbatim:source.id.label+" → PXI_Trig0 → "+plan.ordered.dropFirst().map(\.id.label).joined(separator:", "))
                .font(mono(12,.semibold)).foregroundStyle(DeskColor.accent)
            Text(L("One analog source, all listeners armed first. Fixed full-rate segments."))
                .font(.caption).foregroundStyle(DeskColor.muted)
            if let run=console.running[plan.id] {DeskFleetBufferProgress(run:run)}
            VStack(alignment:.leading,spacing:10) {
                Picker(L("Trigger source"),selection:edge(source,\.input)) {
                    Text(verbatim:"CH 0").tag(0)
                    Text(verbatim:"CH 1").tag(1)
                }
                Picker(L("Edge"),selection:edge(source,\.rising)) {
                    Text(L("Rising")).tag(true)
                    Text(L("Falling")).tag(false)
                }.pickerStyle(.segmented).labelsHidden()
                let setting=source.edge ?? .zero
                let preset=console.rows.first {$0.id==source.id}?.front ?? console.preset(source.id)
                Stepper(L("Trigger level")+"  "+(setting.choice(preset)?.levelText ?? "—")+" mV",
                        value:edge(source,\.steps),in:-100...100)
                Picker(L("Record count"),selection:Binding(get:{spec.segments},set:{n in
                    console.edit {$0.buffer?.segments=n}
                })) {
                    ForEach([2,4,8,16],id:\.self) {n in Text(verbatim:String(n)).tag(n)}
                }
                Text(verbatim:"2.5 GS/s/ch  ·  "+sampleCountText(FullAnalogRecord.groups*2)).font(mono(11))
            }.disabled(running)
            if capture != nil {
                Picker(L("Segment"),selection:$segment) {
                    ForEach(0..<spec.segments,id:\.self) {index in Text(verbatim:String(index+1)).tag(index)}
                }
            }
        }
    }
}
#endif
