import AppKit
import SwiftUI

struct DeskInspector: View {
    @ObservedObject var desk: DeskModel
    @ObservedObject var language: DeskLanguage
    var feedControls:AnyView?=nil
    var setupAction: (() -> Void)? = nil
    var hardwareControls:AnyView?=nil
    // The trigger preview has its own axes. Until the analysis canvas
    // is visible its DeskModel may still contain a demo or an older trace.
    var previewSummary:AnyView?=nil
    var live:ScopePresentation?=nil
    @AppStorage(TriggerScale.Unit.key) private var triggerUnit = TriggerScale.Unit.millivolts

    var body: some View {
        VStack(spacing: 0) {
            if desk.plot == .logic && previewSummary==nil {
                HStack(spacing:4) {
                    Button(L("Bus")) {desk.busAcquisition=false}
                        .buttonStyle(Chip(color:DeskColor.accent,active:!desk.busAcquisition))
                    Button(L("Acquire")) {desk.showAcquisition()}
                        .buttonStyle(Chip(color:DeskColor.accent,active:desk.busAcquisition))
                    Spacer()
                    Text(desk.logic.bus.title).font(.headline).foregroundStyle(DeskColor.accent)
                }.padding(3).padding(15)
            } else {
                let active=desk.inspector
                HStack(spacing:4) {
                    ForEach(Array([L("Acquire"),L("Trigger"),L("Analyze"),"MCP"].enumerated()),id:\.offset) {k,label in
                        Button {desk.inspector=k} label:{
                            Text(label).lineLimit(1).minimumScaleFactor(0.8).frame(maxWidth:.infinity)
                        }.buttonStyle(Chip(color:DeskColor.accent,active:active==k,inset:2))
                    }
                }.id(active).padding(3).background(DeskColor.background,in:RoundedRectangle(cornerRadius:7)).padding(15)
            }
            DeskDivider()
            ScrollViewReader { reader in
              ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    if desk.plot == .logic && !desk.busAcquisition && previewSummary==nil {
                        DeskLogicControls(desk:desk,allowExamples:feedControls==nil)
                    } else {
                    switch desk.plot == .logic && previewSummary==nil ? 0:desk.inspector {
                    case 0:
                        if let feedControls {
                            feedControls
                            DeskDivider()
                            if let previewSummary {previewSummary}
                            else {vertical}
                        } else {sources}
                    case 1:
                        if let hardwareControls {hardwareControls}
                        else if previewSummary==nil || canPreselect {triggers}
                        else {previewSummary}
                    case 2:
                        if let previewSummary {previewSummary}
                        else {DeskAnalysisControls(desk: desk)}
                    default:sharing
                    }
                    }
                }.id(desk.plot == .logic ? (desk.busAcquisition ? "busAcquire":"bus"):String(desk.inspector)+(desk.inspector == 2 ? desk.plot.rawValue:""))
                    .padding(17).frame(maxWidth: .infinity, alignment: .leading)
                    .id(DeskDeviceJump.Place.overview)
              }
              .onChange(of:desk.devices.jump) { target in
                  if feedControls != nil && target?.place == .overview {
                      reader.scrollTo(DeskDeviceJump.Place.overview,anchor:.top)
                      return
                  }

              }
            }
        }
        .font(.system(size: 12.5)).controlSize(.small)
    }

    @ViewBuilder private var sources: some View {
        Group {
            DeskSection(L("Data source"), "square.stack.3d.up") {
                Picker(L("Source"), selection: Binding(get: { desk.request.source }, set: { value in
                    desk.selectSource(value)
                })) {
                    ForEach(DeskSource.allCases, id: \.self) {
                        Text($0 == .device && desk.replayedSD200 != nil ? L("Recording replay") : L($0.rawValue)).tag($0)
                    }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.regular)
            }
            if desk.request.source == .device {
                SD200Controls(desk: desk)
            }
            if desk.replayedSD200 == nil { acquisitionModes }
            switch desk.request.source {
            case .simulation:
                if let demo = desk.request.demoRadio {
                    DeskSection(L("RF simulator"), "antenna.radiowaves.left.and.right") {
                        Picker(L("Waveform"), selection: Binding(get: { demo }, set: desk.showRadioDemo)) {
                            ForEach(RFDemo.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        LabeledContent(L("Sample rate"), value: compact(demo.rate, "S/s"))
                        integer(L("Frame length"), $desk.request.simulation.samples)
                        number(L("Peak uniform noise"), Binding(get: { desk.request.radioNoise ?? demo.noise },
                                                   set: { desk.request.radioNoise = $0 }), "V")
                        speed
                        if let validation { DeskHint(validation) }
                        HStack {
                            Button(L("Reset example")) { desk.showRadioDemo(demo) }
                            Button(L("Back to signal generator")) { desk.showAnalogDemo() }
                        }
                    }
                } else if let bus = desk.request.demoBus {
                    DeskSection(L("Digital simulator"), "waveform.path") {
                        LabeledContent(L("Protocol"), value: bus.title)
                        LabeledContent(L("Sample rate"), value: compact(bus == .i2s ? LogicBus.lj.exampleRate : bus.exampleRate, "S/s"))
                        speed
                        Button(L("Back to signal generator")) { desk.showAnalogDemo() }
                        DeskHint(L("Single produces one sequence. Run repeats it. Roll reads it in chunks."))
                    }
                } else { generator }
            case .file: files
            case .device:
                if desk.replayedSD200 == nil { device }
            }
            if desk.request.source != .device {
                DeskDivider()
                recording
            }
        }.disabled(desk.locked)
        DeskDivider()
        vertical
    }

    private var acquisitionModes: some View {
        DeskSection(L("Acquisition mode"), "waveform.path.ecg") {
            Picker(L("Acquisition mode"), selection: $desk.capture.mode) {
                Text(L("Sample")).tag(ScopeCaptureMode.sample)
                Text(L("Peak")).tag(ScopeCaptureMode.peak)
                if desk.request.source != .device {
                    Text(L("Average")).tag(ScopeCaptureMode.average)
                    Text(L("Roll")).tag(ScopeCaptureMode.roll)
                }
            }.labelsHidden().pickerStyle(.segmented).controlSize(.regular)
                .onChange(of: desk.capture.mode) { if $0 == .roll { desk.armed = false } }
            switch desk.capture.mode {
            case .sample: EmptyView()
            case .peak:
                integer(L("Peak window"), $desk.capture.peakWidth, L("samples"))
                DeskHint(L("Mark the low and high in each window. All samples are retained. Export includes each extreme and its sample index."))
            case .average:
                integer(L("Averages"), $desk.capture.averages, L("frames"))
                if desk.request.source == .simulation {
                    DeskHint(L("Average 2–256 aligned frames with independent noise. Single returns one average."))
                } else {
                    DeskHint(desk.request.followLatest
                             ? L("Each new file version contributes one frame. Start Follow and keep triggers aligned.")
                             : L("Sample the same position in each record or consecutive equal pages in a single record. Set the page length to align the phases."))
                }
            case .roll:
                integer(L("Roll depth"), $desk.capture.rollDepth, L("samples"))
                DeskHint(L("Append on the right without a trigger. A time or sample gap starts a new window."))
                if let n = desk.frame.metadata.details["rollResets"] {
                    LabeledContent(L("Gap resets"), value: n)
                }
            }
            if let message = validationMessage {
                Text(message).font(.caption).foregroundStyle(DeskColor.amber)
            }
        }
    }

    private var validationMessage: String? {
        do { try desk.capture.validate(); return nil }
        catch { return error.scopeDescription }
    }

    private var generator: some View {
        let name = desk.editChannel
        let signal = Binding(get: { desk.request.simulation.channels[name] ?? ScopeSimulation.Signal() },
                             set: { desk.request.simulation.channels[name] = $0 })
        let enabled = Binding(get: { desk.request.simulation.channels[name] != nil }, set: { on in
            desk.request.simulation.channels[name] = on ? ScopeSimulation().channels[name] : nil
        })
        return Group {
            DeskSection(L("Sampling and playback"), "timer") {
                number(L("Sample rate"), $desk.request.simulation.rateHz, "S/s")
                integer(L("Frame length"), $desk.request.simulation.samples)
                speed
                HStack {
                    Text(L("Frame duration")).foregroundStyle(DeskColor.muted)
                    Spacer()
                    Text(compact(Double(desk.request.simulation.samples) / desk.request.simulation.rateHz, "s"))
                        .font(mono()).foregroundStyle(DeskColor.accent)
                }
            }
            DeskDivider()
            DeskSection(L("Simulated input"), "waveform.path") {
                Picker(L("Channel"), selection: $desk.editChannel) {
                    ForEach(ScopeSettings.names, id: \.self) { Text($0).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).controlSize(.regular)
                HStack {
                    Circle().fill(DeskColor.trace(name)).frame(width: 7, height: 7)
                    Text(name).font(mono(12, .semibold)).foregroundStyle(DeskColor.trace(name))
                    Spacer()
                    Toggle(L("Enabled"), isOn: enabled).toggleStyle(.switch)
                        .disabled(enabled.wrappedValue && desk.request.simulation.channels.count == 1)
                }
                if enabled.wrappedValue {
                    Picker(L("Waveform"), selection: signal.shape) {
                        ForEach(ScopeSimulation.Shape.allCases, id: \.self) { Text($0.label).tag($0) }
                    }
                    let shape = signal.wrappedValue.shape
                    if ![.noise, .dc].contains(shape) {
                        number(shape == .nrz ? L("Bit rate") : shape == .pwm ? L("Carrier frequency") : L("Frequency"),
                               signal.frequencyHz, shape == .nrz ? "bit/s" : "Hz")
                        if shape == .sweep {
                            number(L("End frequency"), signal.endHz, "Hz")
                            number(L("Sweep period"), signal.sweepS, "s")
                        }
                        number(L("Initial phase"), signal.phaseDeg, "°")
                    }
                    if shape == .pulse { number(L("Duty cycle"), signal.duty, "0–1") }
                    if shape == .pwm {
                        number(L("Center duty cycle"), signal.duty, "0–1")
                        DeskHint(L("Duty varies sinusoidally over 32 carrier cycles. A center of 0.5 spans 20% to 80%."))
                    }
                    if shape == .nrz {
                        DeskHint(L("Repeating 127-bit pattern with finite edges, ringing and deterministic jitter. Use at least 20 samples per bit."))
                    }
                    if shape == .audio {
                        DeskHint(L("A sine wave with 1% second and 0.5% third harmonic. Theoretical THD is about 1.118%."))
                    }
                    if shape != .dc { number(shape == .audio ? L("Fundamental peak") : L("Peak"), signal.amplitudeV, "V") }
                    number(L("Offset"), signal.offsetV, "V")
                    number(L("Peak noise"), signal.noiseV, "V")
                }
                if let message = validation {
                    Text(message).font(.caption).foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
                } else { DeskHint(L("Single or Run applies these settings. The simulator is independent of the cards.")) }
                Button(L("Restore default signals")) { desk.request.simulation = ScopeSimulation() }
                    .buttonStyle(.plain).foregroundStyle(DeskColor.accent)
            }
        }
    }

    private var validation: String? {
        if let demo = desk.request.demoRadio {
            guard (1...Waveform.maxSamples).contains(desk.request.simulation.samples),
                  (0...100).contains(desk.request.radioNoise ?? demo.noise) else {
                return L("Use 1 to 2 million samples per frame and 0 to 100 V peak noise.")
            }
            return nil
        }
        do { try desk.request.simulation.validate(); return nil }
        catch { return error.scopeDescription }
    }

    private var speed: some View {
        Picker(L("Refresh limit"), selection: $desk.fps) {
            ForEach([1, 5, 10, 20], id: \.self) { Text(L("{0} fps", $0)).tag($0) }
        }
    }

    private var files: some View {
        DeskSection(L("File playback"), "doc") {
            Button { desk.choose() } label: { Label(L("Open waveform…"), systemImage: "folder") }
            if let file = desk.request.file {
                Text(file.lastPathComponent).font(mono(11)).lineLimit(2).truncationMode(.middle).textSelection(.enabled)
                integer(L("Record no."), $desk.request.record, "")
                integer(L("Start in record"), $desk.request.offset)
                integer(L("Page limit"), $desk.request.limit)
                Toggle(L("Prefer raw samples or words"), isOn: $desk.request.raw)
                    .disabled(file.pathExtension.lowercased() == "scope")
                if desk.frame.canSplitLanes || desk.request.splitLanes {
                    lanes
                }
                speed
                Toggle(L("Follow the latest file version"), isOn: $desk.request.followLatest)
                Button(L("Read page")) { desk.acquire() }.controlSize(.regular)
                DeskHint(desk.request.followLatest
                         ? L("Replace the file atomically under the same name. Only the requested page is refreshed. Fast changes can skip versions.")
                         : L("Records start at 1 and samples at 0. Playback proceeds from the selected page through the end of the file."))
            } else {
                DeskHint(L("Open CSV, Binary16 or host waveform JSON, PXCAP, DMA RAW and ScopeDesk snapshots."))
            }
        }
    }

    @ViewBuilder private var lanes: some View {
        Toggle(L("Split FIFO or DMA by stride 4"), isOn: $desk.request.splitLanes)
            .onChange(of: desk.request.splitLanes) { _ in desk.armed = false }
        if desk.request.splitLanes {
            DeskHint(L("L0–L3 group words by order. BNC mapping is unknown. Start and length count words and must be multiples of four."))
        }
    }

    private var recording: some View {
        DeskSection(L("Continuous recording"), "record.circle") {
            integer(L("Frame limit"), $desk.recordLimit, L("frames"))
            if desk.request.source == .simulation, desk.request.demoBus == nil, validation == nil, (1...10_000).contains(desk.recordLimit) {
                let simulation = desk.request.simulation
                let count = desk.request.demoRadio.map { $0.real ? 1 : 2 } ?? simulation.channels.count
                let bytes = simulation.samples * count * 8 * desk.recordLimit
                LabeledContent(L("Sample storage"), value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
            }
            Button(L("Choose folder and record…")) { desk.record() }
                .disabled(desk.request.source == .file && desk.request.file == nil ||
                          desk.request.source == .simulation && validation != nil ||
                          !(1...10_000).contains(desk.recordLimit))
            if let folder = desk.recordingFolder {
                Text(L("Frames saved · {0}", desk.recorded)).font(.caption)
                Text(folder.path).font(mono(10)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            DeskHint(L("Each raw page is saved as a separate .scope snapshot. Stopping keeps completed files."))
        }
    }

    private var device: some View {
        DeskSection(L("PXIe-5160 diagnostics"), "cpu") {
            Picker(L("Card"), selection: $desk.request.card) {
                Text(L("A · port 2")).tag("A")
                Text(L("B · port 3")).tag("B")
            }.pickerStyle(.segmented).labelsHidden()
            Picker(L("Cache"), selection: $desk.request.cache) {
                Text(L("Normal FIFO")).tag(ScopeCacheKind.normal)
                Text(L("Internal pattern")).tag(ScopeCacheKind.pattern)
                Text(L("DMA waveform")).tag(ScopeCacheKind.dma)
            }
            if desk.request.cache != .dma {
                Toggle(L("Keep raw 32-bit words"), isOn: $desk.request.raw)
            } else {
                Toggle(L("Keep raw 16-bit words for normal ADC"), isOn: $desk.request.raw)
                DeskHint(L("Normal ADC reports support signed 10-bit samples. Internal patterns always show raw words."))
            }
            lanes
            HStack {
                Button(L("Read cache")) { desk.acquire() }.disabled(!desk.canReadCache)
                Button(L("Check both cards")) { desk.scan() }
            }
            Toggle(L("Enable read-only monitoring"), isOn: $desk.request.monitorCache)
                .disabled(!desk.canReadCache && !desk.request.monitorCache)
            if desk.request.monitorCache {
                DeskHint(L("Monitor checks the existing cache every 0.5 s and displays changes without starting a new capture."))
            }
            if let status = desk.hardware {
                if let card = status.card(desk.request.card) {
                    LabeledContent("PCI", value: card.bdf)
                    LabeledContent(L("Registry ID"), value: card.identity)
                    if card.earlyCachesClosed {
                        DeskHint(L("Early diagnostic buffers are closed. The ADC pattern is in the initialization report."))
                    }
                    LabeledContent(L("Internal pattern"), value: card.patternReported ?
                                   (card.earlyCachesClosed ? L("Verified during setup") : L("Reported")) : L("Not ready"))
                    LabeledContent(L("Offset response"), value: card.responseReported ? L("Reported") : L("Not ready"))
                    LabeledContent(L("Normal FIFO"), value: card.normalReported ? L("Frame {0} / 64", card.sequence) : L("Not ready"))
                    LabeledContent(L("DMA waveform cache"), value: card.dmaBytes.map { L("{0} bytes", $0) } ?? L("Not ready"))
                    DeskHint(L("Status shows the last check. Cache contents are verified again on read."))
                }
                ForEach(status.errors.indices, id: \.self) { i in
                    Text(status.errors[i]).foregroundStyle(DeskColor.amber)
                }
                if (try? status.target(desk.request.card)) != nil {
                    Button(L("Capture 96 words once…")) { desk.confirmSingle = true }
                        .controlSize(.regular)
                    DeskHint(L("Disconnect all inputs first. Each capture requires local confirmation."))
                } else {
                    DeskHint(L("Check card alignment, pattern, offset response, short records and remaining frame count before capturing."))
                }
            }
            DeskHint(L("Requires an installed PXIeHost. Reading the cache does not trigger acquisition. Raw words are indexed samples without BNC calibration."))
        }
    }

    private var vertical: some View {
        let name = desk.primary
        let style = Binding(get: { desk.vertical[name] ?? DeskModel.Vertical() },
                            set: { desk.vertical[name] = $0 })
        return DeskSection(L("Vertical · ") + desk.inputLabel(name), "arrow.up.and.down") {
            if let lane = Lane.make(desk).first(where: { $0.name == name }) {
                HStack {
                    Text(desk.divisionLabel(lane)).font(mono(12)).foregroundStyle(lane.color)
                    Spacer()
                    ForEach([-1, 1], id: \.self) { direction in
                        Button {
                            var next = style.wrappedValue
                            next.zoom(delta: Double(direction) * 120, division: lane.division)
                            style.wrappedValue = next
                        } label: { Image(systemName: direction > 0 ? "plus.magnifyingglass" : "minus.magnifyingglass") }
                    }
                }
            }
            HStack {
                Text(L("Gain"))
                Slider(value: style.gain, in: 0.25...8)
                Text(compact(style.wrappedValue.gain, digits: 3) + "×").font(mono(11)).frame(width: 50)
            }
            HStack {
                if !desk.stacked {
                    Text(L("Shift"))
                    Slider(value: style.shift, in: -1...1)
                }
                #if PXIE_NATIVE_DESK && os(macOS)
                if desk.stacked,let link=live?.link,let key=link.input {
                    let solo=link.soloTrack(desk)
                    Text(L("Position"))
                    Slider(value:Binding(get:{link.layout[offset:key,solo:solo] ?? 0},
                                         set:{link.scope.layout[offset:key,solo:solo]=$0}),in:-0.48...0.48)
                }
                #endif
                Button(L("Reset")) {
                    #if PXIE_NATIVE_DESK && os(macOS)
                    if let link=live?.link,let key=link.input {
                        link.scope.layout[offset:key,solo:link.soloTrack(desk)]=nil
                        link.scope.layout.gain[key]=nil
                        link.scope.channelStyles[key]=nil
                    }
                    #endif
                    desk.resetVertical(name)
                }
            }
            DeskHint(L("Scroll vertically with two fingers on the waveform to zoom the selected channel. The input range and samples stay unchanged."))
        }
    }

    private func converted(_ value: Binding<Double>, _ conversion: TriggerScale.Conversion) -> Binding<Double> {
        Binding(get: { conversion.display(value.wrappedValue) }, set: {
            let native = conversion.native($0)
            if native.isFinite { value.wrappedValue = native }
        })
    }

    private var triggerSummary: some View {
        let channel = desk.inputLabel(desk.triggerChannel)
        let setup = desk.armed && desk.lastSetup?.channel == desk.triggerChannel ? desk.lastSetup : nil
        let triggered = desk.panTrigger != nil || (desk.armed && desk.match != nil)
        let status = triggered ? L("Triggered") : L("Free run")
        let frequency = setup?.frequency.map { compact($0,"Hz") }
        let next = setup?.nextRate.map { compact($0.samplesPerSecond,"S/s") }
        let current = desk.frame.intervalS.map { compact(1 / $0,"S/s") } ?? L("Unknown clock")
        let limited = next != nil && setup?.limited == true
        let details = [
            status,
            frequency.map { L("Detected · {0} · {1}", channel, $0) } ?? channel,
            next.map { L("Next Live start · {0} per input", $0) } ?? current,
            limited ? L("Highest supported rate selected.") : nil
        ].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing:6) {
            Text(verbatim:status).foregroundStyle(triggered ? DeskColor.accent : DeskColor.muted)
            Text(verbatim:frequency.map { channel + " · " + $0 } ?? channel)
            Spacer(minLength:0)
            Text(verbatim:next.map { L("Next start {0}", $0) } ?? current)
                .foregroundStyle(limited ? DeskColor.amber : DeskColor.muted)
        }
        .font(.caption).monospacedDigit().foregroundStyle(DeskColor.muted)
        .lineLimit(1).minimumScaleFactor(0.8).frame(height:16)
        .help(details).accessibilityElement(children:.ignore).accessibilityLabel(Text(verbatim:details))
    }

    private var sourcePicker:some View {
        Picker(L("Trigger source"),selection:Binding(get:{desk.triggerChannel},set:desk.selectTriggerInput)) {
            ForEach(desk.frame.channels,id:\.self) {name in
                Text(desk.inputLabel(name,detailed:true)).tag(name)
            }
        }
    }

    private var canPreselect:Bool {
        #if PXIE_NATIVE_DESK && os(macOS)
        return live?.link.rolling==true && live?.link.input != nil
        #else
        return false
        #endif
    }
    private var inputScale:TriggerScale? {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let live,!live.ready,let key=live.link.input {
            let draft=live.link.scope.software[key]
            return TriggerScale(calibration:nil,estimated:draft?.millivolts==true,probeFactor:live.factor(key))
        }
        #endif
        return desk.triggerScale
    }
    @ViewBuilder private var triggers: some View {
        Group {
            VStack(alignment:.leading,spacing:12) {
                Label(L("Software trigger"),systemImage:"bolt")
                    .font(.system(size:13,weight:.semibold)).foregroundStyle(DeskColor.ink)
                Button {
                    if let setupAction { setupAction() }
                    else { Task { await desk.setupOnce() } }
                } label: {
                    Label(desk.settingUp ? L("Measuring signal…") : L("Auto setup once"), systemImage: "wand.and.stars")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.regular)
                .disabled(desk.capture.mode == .roll || previewSummary != nil)
                .help(L("Set trigger and vertical scale once. Keep the time axis unchanged. Live rate changes apply on the next start."))
                if previewSummary==nil {triggerSummary}
                else {Toggle(L("Enable software trigger"),isOn:$desk.armed)}
                #if PXIE_NATIVE_DESK && os(macOS)
                if let live,let selected=live.link.input {
                    Picker(L("Trigger source"),selection:Binding(get:{selected},set:{live.link.select($0,desk)})) {
                        ForEach(live.inputs) {item in Text(verbatim:item.name).tag(item)}
                    }
                } else {sourcePicker}
                #else
                sourcePicker
                #endif
                Picker(L("Mode"), selection: $desk.trigger.mode) {
                    Text(L("Rising edge")).tag(TriggerSearch.Mode.rising)
                    Text(L("Falling edge")).tag(TriggerSearch.Mode.falling)
                    Text(L("Positive pulse")).tag(TriggerSearch.Mode.positivePulse)
                    Text(L("Negative pulse")).tag(TriggerSearch.Mode.negativePulse)
                }
                HStack(spacing:4) {
                    if let scale = inputScale {
                        let unit = scale.resolved(triggerUnit)
                        number(L("Level"), converted($desk.trigger.level, scale.conversion(unit)), unit.rawValue)
                    } else {
                        number(L("Level"), $desk.trigger.level, desk.frame.unit)
                    }
                    if previewSummary==nil,desk.page.metrics[desk.triggerChannel] != nil {
                        Button("50%") {
                            desk.centerTriggerLevel()
                        }
                    }
                }
                if let scale = inputScale {
                    let unit = scale.resolved(triggerUnit)
                    number(L("Hysteresis"), converted($desk.trigger.hysteresis, scale.conversion(unit, width: true)), unit.rawValue)
                } else {
                    number(L("Hysteresis"), $desk.trigger.hysteresis, desk.frame.unit)
                }
                HStack {
                    Text(desk.analysisSamples != nil ? L("Analysis window trigger position"):L("Trigger position"))
                    Spacer()
                    Button(String(format: "%.1f%%", desk.bufferTriggerPosition * 100)) {
                        desk.setTriggerPosition(0.5)
                        if previewSummary==nil {desk.search(keepingView:desk.frame.metadata.format=="live")}
                    }.help(L("Center the trigger and clear delay"))
                }
                Slider(value:Binding(get:{desk.bufferTriggerPosition},set:{ value in
                    if desk.retainedSamples>0 {
                        desk.previewTriggerPosition(value)
                        if NSApp.currentEvent?.type == .keyDown {desk.finishTriggerPosition()}
                    } else {desk.setTriggerPosition(value)}
                }),in:0...1) { editing in
                    if !editing {
                        if desk.retainedSamples>0 {desk.finishTriggerPosition()}
                        else if previewSummary==nil {desk.search(keepingView:desk.frame.metadata.format=="live")}
                    }
                }.accessibilityLabel(L("Trigger position"))
                .onDisappear {desk.finishTriggerPosition(cancel:true)}
                if desk.trigger.pulse {
                    integer(L("Min pulse width"), $desk.trigger.minimumWidth)
                    integer(L("Max pulse width"), $desk.trigger.maximumWidth)
                }
                integer(L("Holdoff"), $desk.trigger.holdoff)
            }
            DeskDivider()
            DeskSection(L("Capture window"), "scissors") {
                integer(L("Length"), $desk.trigger.length)
                integer(L("Pre-trigger"), $desk.trigger.pretrigger)
                integer(L("Delay"), $desk.trigger.delay)
                if previewSummary==nil {HStack {
                    Button(L("Find triggers")) { desk.plot = .time; desk.armed = desk.capture.mode != .roll; desk.search() }.controlSize(.regular)
                    Button(L("Full waveform")) { desk.armed = false; desk.clearTrigger() }
                        .disabled(!desk.armed && desk.matches.isEmpty)
                }}
                if desk.panTrigger != nil {
                    Button(L("Follow latest samples")) {desk.followLatest()}
                } else if let hit = desk.match {
                    Stepper(L("Record {0} / {1}", desk.matchIndex + 1, desk.matches.count),
                            value: Binding(get: { desk.matchIndex }, set: desk.show), in: 0...max(0, desk.matches.count - 1))
                    if let width = hit.width {
                        let step=desk.historyTrace.map {$0.span/desk.frame.count} ?? 1
                        LabeledContent(L("Pulse width"), value: desk.duration(width,per:step))
                    }
                    if desk.historyTrace==nil,desk.totalMatches > desk.matches.count { DeskHint(L("{0} total. Showing the first 4,096.", desk.totalMatches)) }
                }
                if desk.panTrigger != nil {
                    DeskHint(L("Panning changes the time offset. Live continues updating at the selected trigger position."))
                } else if desk.historyView != nil {
                    LabeledContent(L("Analysis window"),value:L("Records found · {0}",desk.totalMatches))
                    DeskHint(L("Search the analysis window. Pulse width and holdoff use the original sample rate."))
                } else {
                    DeskHint(L("Length, width, holdoff and delay are in samples. Search the current page for complete records. Relative time starts at the trigger event."))
                }
            }
        }.disabled(desk.locked)
        DeskDivider()
        if previewSummary==nil {DeskSection(L("Dual cursors"), "arrow.left.and.right") {
            Toggle(L("Show cursors A / B"), isOn: Binding(get: { desk.cursors }, set: { _ in desk.toggleCursor() }))
            if desk.cursors {
                Stepper("A   " + desk.xValue(desk.a), value: $desk.a, in: ClosedRange(desk.timeBounds))
                Stepper("B   " + desk.xValue(desk.b), value: $desk.b, in: ClosedRange(desk.timeBounds))
                HStack {
                    Button(L("Zoom to selection")) { desk.zoomCursors() }
                    Button(L("Reset cursors")) { desk.placeCursors() }
                }
            }
        }}
    }

    @ViewBuilder private var sharing: some View {
        if previewSummary==nil {DeskSection(L("Share with agents"), "point.3.connected.trianglepath.dotted") {
            Text(desk.shared ? L("Local snapshot available") : L("Unpublished"))
                .font(.headline).foregroundStyle(desk.shared ? DeskColor.accent : DeskColor.muted)
            LabeledContent(L("Current range"), value: L(desk.gate.rawValue) + L(" · {0} samples", desk.gateRange.count))
            if desk.page.math != nil { Toggle(L("Share only the math channel"), isOn: $desk.exportMath) }
            HStack {
                Button(L("Publish range")) { desk.export(.snapshot, publish: true) }
                Button(L("Withdraw")) { desk.revoke() }.disabled(!desk.shared)
            }.disabled(desk.locked).controlSize(.regular)
            Toggle(L("Share the latest frame on next run"), isOn: $desk.shareRun)
                .disabled(desk.locked || desk.request.source == .device)
            DeskHint(L("Updates at most every 0.5 s. The last frame is published when the run stops, then sharing turns off. Includes averaging or Roll, excludes math and view cropping. The snapshot remains until replaced or withdrawn."))
        }
        DeskDivider()}
        DeskSection("MCP · stdio", "terminal") {
            DeskHint(L("Add the launch configuration to your client and use scope_open to read the latest snapshot. No network port is required."))
            Text("{\"source\":\"shared\"}").font(mono(11)).textSelection(.enabled)
                .foregroundStyle(DeskColor.accent)
            #if PXIE_NATIVE_DESK
            DeskHint(L("Copy the read-only MCP settings from the standalone ScopeDesk app."))
            #else
            HStack {
                Button(L("Copy Codex TOML")) { copyConfig(.codex) }
                Button(L("Copy JSON")) { copyConfig(.json) }
            }
            DeskHint(L("Shares only the snapshot. Copy again after moving the app."))
            #endif
            DeskHint(L("Once analysis is ready, the snapshot includes the current settings. Reuse the analysis call returned by scope_open and fetch details with scope_samples. The service cannot trigger hardware."))
        }
        DeskDivider()
        if let previewSummary {previewSummary}
        else {
            DeskSection(L("Current frame"), "doc.text") {
                LabeledContent(L("Format"), value: desk.frame.metadata.format)
                LabeledContent(L("Source"), value: desk.frame.metadata.origin)
                LabeledContent(L("Unit"), value: desk.adcScale(desk.primary)?.resolved(triggerUnit).rawValue ?? displayUnit(desk.frame.unit).label)
                ForEach(desk.frame.metadata.details.keys.sorted(), id: \.self) { k in
                    LabeledContent(k, value: desk.frame.metadata.details[k] ?? "").font(mono(10)).textSelection(.enabled)
                }
            }
        }
    }

    private func copyConfig(_ format: DeskLaunchConfig) {
        do {
            guard let server = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("scopedesk-mcp"),
                  FileManager.default.isExecutableFile(atPath: server.path) else {
                throw ScopeError(L("Bundled scopedesk-mcp is missing. Rebuild ScopeDesk."))
            }
            let config = try format.text(server: server)
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(config, forType: .string) else { throw ScopeError(L("Cannot copy to the clipboard.")) }
            desk.status = format == .codex ? L("Codex TOML copied") : L("MCP JSON copied")
        } catch { desk.error = error.scopeDescription }
    }
}
