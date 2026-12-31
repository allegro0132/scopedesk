import SwiftUI
import os

struct PadAcquisition: View {
    @ObservedObject var owner: DeskModel
    let exporting: Bool
    let exportBinding: () -> Void
    @State private var setup: DeskSetupPlan?
    @State private var reset: DeskObservation?
    @State private var replacement: DeskObservation?
    @State private var count=65536
    @State private var finite=false
    @Environment(\.scenePhase) private var phase

    private var paired: Bool {owner.liveCard=="AB"}
    private var cards: [String] {paired ? ["A","B"]:[owner.liveCard]}
    private var rates: [RollingRate] {
        RollingRate.choices(paired:paired,version:owner.liveTarget?.version)
    }
    private var canStart: Bool {
        phase == .active && PadBinding.captureBuild && owner.pointCaptureReady &&
        owner.devices.observation.binding?.otherTunnelFunctions == 0 &&
        owner.devices.observation.status?.cards.allSatisfy({$0.probe["iPadClientPolicy"] == 1}) == true
    }
    private var sizing: String {
        let duration=Double(finite ? count:owner.liveCapacity<<18)/owner.liveRate.samplesPerSecond
        let rate=owner.liveRate.bytesPerSecond * Double(cards.count)/1e6
        return L("{0} per input · {1} MB/s total",compact(duration,"s"),String(format:"%.2f",rate))
    }

    var body: some View {
        PadPanel {
            Label(L("Acquisition"),systemImage:"waveform").font(.title2.weight(.semibold))
            Group {
                VStack(alignment:.leading,spacing:8) {
                    Text(L("Digitizers")).font(.subheadline).foregroundStyle(DeskColor.muted)
                    Picker(L("Digitizers"),selection:Binding(get:{owner.liveCard},set:{owner.liveCard=$0})) {
                        Text(verbatim:"A").tag("A")
                        Text(verbatim:"B").tag("B")
                        Text(verbatim:"A + B").tag("AB")
                    }.pickerStyle(.segmented).frame(minHeight:40).accessibilityIdentifier("pad.card")
                }
                VStack(spacing:8) {
                    ForEach(cards,id:\.self) { card in
                        ForEach(0..<2,id:\.self) { input in connection(card,input) }
                    }
                    Text(L("Levels refer to the card input. A 10× probe requires 1 MΩ."))
                        .font(.caption).foregroundStyle(DeskColor.muted)
                        .fixedSize(horizontal:false,vertical:true).frame(maxWidth:.infinity,alignment:.leading)
                }
                DeskDivider()
                VStack(alignment:.leading,spacing:10) {
                    Picker(L("Acquisition"),selection:$finite) {
                        Text(L("Live")).tag(false)
                        Text(L("Single capture")).tag(true)
                    }.pickerStyle(.segmented).frame(minHeight:40)
                    HStack {
                        Text(L("Sample rate"))
                        Spacer()
                        Picker(L("Sample rate"),selection:$owner.liveRate) {
                            ForEach(rates,id:\.self) { rate in
                                Text(compact(rate.samplesPerSecond,"S/s",digits:5)).tag(rate)
                                    .disabled(owner.liveTarget?.liveAvailable(card:owner.liveCard,rate:rate)==false)
                            }
                        }.labelsHidden().frame(minHeight:44)
                    }
                    HStack {
                        Text(finite ? L("Samples per input"):L("Live history cache"))
                        Spacer()
                        if finite {
                            Picker(L("Samples per input"),selection:$count) {
                                ForEach(DeskBufferRequest.lengths,id:\.self) {n in Text(n,format:.number).tag(n)}
                            }.labelsHidden().frame(minHeight:44)
                        } else {
                            Picker(L("Live history cache"),selection:$owner.liveCapacity) {
                                ForEach(owner.liveRate.windowSizes.filter {$0<=128},id:\.self) {n in Text(verbatim:"\(n) MiB").tag(n)}
                            }.labelsHidden().frame(minHeight:44)
                        }
                    }
                    Text(sizing).font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
                    if paired {Text(L("Common start · channel phase unverified")).font(.caption).foregroundStyle(DeskColor.amber)}
                }.font(.subheadline)
            }.disabled(owner.locked || owner.readingTables || exporting)
            actions
            if let message=owner.liveError ?? owner.recordWarning {
                Text(message).font(.caption).foregroundStyle(DeskColor.amber).textSelection(.enabled)
            }
        }
        .alert(L("Prepare both cards?"),isPresented:provided($setup),presenting:setup) { plan in
            Button(L("Confirm disconnected · Prepare cards")) {
                if phase == .active && owner.recoveryAllowed {owner.reinitialize(plan)}
            }
            Button(L("Cancel"),role:.cancel) {}
        } message:{ plan in
            Text(L("Disconnect all signal, probe, trigger and external clock cables. Keep Thunderbolt connected. Setup will run {0} checks and configure both cards.",plan.count))
        }
        .alert(L("Reset both cards?"),isPresented:provided($reset),presenting:reset) { snapshot in
            Button(L("Reset both cards"),role:.destructive) {
                if phase == .active {owner.resetPair(snapshot)}
            }
            Button(L("Cancel"),role:.cancel) {}
        } message:{ _ in Text(L("Disconnect external signals, probes, triggers and clocks. Both driver connections will close.")) }
        .alert(L("Replace unsaved history?"),isPresented:provided($replacement),presenting:replacement) { snapshot in
            Button(L("Replace and start"),role:.destructive) {
                if snapshot==owner.devices.observation {start(replacing:true)}
            }
            Button(L("Cancel"),role:.cancel) {}
        } message:{ _ in Text(L("The previous Live history will be released from RAM.")) }
        .onChange(of:phase) { _, next in
            if next != .active {setup=nil;reset=nil;replacement=nil}
        }
    }

    private func provided<T>(_ binding:Binding<T?>) -> Binding<Bool> {
        Binding(get:{binding.wrappedValue != nil},set:{if !$0 {binding.wrappedValue=nil}})
    }

    private func connection(_ card:String,_ number:Int) -> some View {
        let name=card+String(number)
        return HStack(spacing:14) {
            Text(verbatim:name).font(mono(15,.semibold)).foregroundStyle(DeskColor.trace(name)).frame(width:35)
            Picker(name,selection:Binding(get:{owner.devices.liveConnections[card,number]},
                                          set:{owner.devices.liveConnections[card,number]=$0})) {
                Text(verbatim:"BNC · 1 MΩ").tag(false)
                Text(L("10× probe")).tag(true)
            }.pickerStyle(.segmented).frame(minHeight:40).accessibilityIdentifier("pad.wiring."+name)
        }
    }

    @ViewBuilder private var actions: some View {
        if owner.locked || owner.continuous != nil {
            VStack(alignment:.leading,spacing:10) {
                if let transfer=owner.sdTransfer,let index=transfer.preparationStep {
                    ProgressView(value:Double(index),total:Double(transfer.preparationActions.count))
                } else {ProgressView()}
                Text(owner.status).font(.subheadline)
                if owner.sdTransfer?.canStopAfterStep==true || owner.bufferCapture != nil {
                    action(L("Stop"),"stop.fill",tint:DeskColor.amber,run:owner.stop)
                        .disabled(owner.sdStopping)
                }
            }
        } else if !PadBinding.captureBuild {
            #if targetEnvironment(simulator)
            Label(L("Live acquisition requires a physical iPad Pro."),systemImage:"ipad")
                .font(.footnote).foregroundStyle(DeskColor.muted)
            #else
            action(exporting ? L("Checking…"):L("Export port map"),"square.and.arrow.up",run:exportBinding)
                .disabled(exporting || !PadBinding.canExport(owner.devices.observation.status))
            #endif
        } else if owner.devices.observation.resetPair != nil {
            action(L("Reset both cards"),"arrow.triangle.2.circlepath",tint:DeskColor.amber) {
                reset=owner.devices.observation
            }.disabled(!owner.recoveryAllowed)
        } else if let plan=owner.liveSetup {
            action(L("Prepare cards"),"cpu") {setup=plan}
                .disabled(!owner.recoveryAllowed || owner.devices.observation.binding?.otherTunnelFunctions != 0)
                .accessibilityIdentifier("pad.prepare")
        } else {
            action(finite ? L("Single capture"):L("Start Live"),finite ? "waveform.badge.plus":"play.fill") {
                if !finite && owner.liveUnsaved {replacement=owner.devices.observation}
                else {start(replacing:owner.liveRecording != nil)}
            }.disabled(!canStart).accessibilityIdentifier("pad.start")
        }
    }

    private func action(_ title:String,_ icon:String,tint:Color=DeskColor.accent,run:@escaping ()->Void) -> some View {
        Button(action:run) {Label(title,systemImage:icon).font(.headline).frame(maxWidth:.infinity,minHeight:34)}
            .buttonStyle(.borderedProminent).tint(tint).foregroundStyle(DeskColor.well)
    }

    private func start(replacing:Bool) {
        guard canStart else {return}
        // Reserve headroom for a live page, its analysis and the DMA mappings.
        let required=(cards.count * (finite ? 32:owner.liveCapacity) + 128) << 20
        guard os_proc_available_memory() > required else {
            owner.error=L("Not enough memory for this capture. Choose a smaller window or close other apps.")
            return
        }
        if finite {owner.captureLivePoints(count)}
        else {owner.startLive(replacing:replacing)}
    }
}
