import SwiftUI

struct ScopeInspector: View {
    @ObservedObject var model: ScopeModel
    @Binding var tab: Int

    var body: some View {
        VStack(spacing: 16) {
            Picker("Panel", selection: $tab) {
                Text("Inputs").tag(0)
                Text("Timebase and Trigger").tag(1)
                Text("Interface Diagnostics").tag(2)
                #if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
                Text("Capture").tag(3)
                #endif
            }.pickerStyle(.segmented).labelsHidden()
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if tab == 3 {
                        #if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
                        if let stop=model.depthStop {
                            HStack {
                                ProgressView().controlSize(.small)
                                Button(stop.requested ? "Waiting for Current Segment":"Stop After Current Segment") {model.stopDepth()}
                                    .disabled(stop.requested)
                            }
                            if let note=model.note { Text(note).font(.callout) }
                        }
                        DirectControls(model:model)
                        if model.depthStop==nil,let note=model.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                        #endif
                    } else if tab == 2 {
                        diagnostics
                    } else {
                        if tab == 0 { inputs } else { timing }
                        Divider()
                        preview
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 2)
            }
            if tab < 2 {
                HStack {
                    Button("Load Settings…") { model.open(settingsFile: true) }
                    Spacer()
                    Button("Save Settings…") { model.save(settingsFile: true) }
                }
            }
        }.padding(16)
    }

    private var inputs: some View {
        let name = ScopeSettings.names[model.selection]
        let input = Binding(get: { model.settings.channels[name] ?? Channel() },
                            set: { model.settings.channels[name] = $0 })
        let channel = input.wrappedValue
        let ranges = Channel.offsets[channel.impedanceOhm]?.keys.sorted() ?? []
        return Group {
            HStack {
                Text("Analog Inputs").font(.headline)
                Spacer()
                Text("10 bit").font(.caption.monospaced()).foregroundStyle(.secondary)
            }
            Picker("Channel", selection: $model.selection) {
                ForEach(ScopeSettings.names.indices, id: \.self) { index in
                    Text(ScopeSettings.names[index]).tag(index)
                }
            }.labelsHidden().pickerStyle(.segmented)
            HStack {
                Circle().fill(traceColor(name)).frame(width: 8)
                if let port = model.chassis?.channelPorts[name] {
                    Text("Port \(port)   /   CH \(model.selection % 2)").monospacedDigit()
                } else {
                    Text(name + "  ·  Port unverified")
                }
                Spacer()
                Toggle("Enabled", isOn: input.enabled).toggleStyle(.switch).controlSize(.small)
            }
            Group {
                Picker("Input Impedance", selection: Binding(get: { channel.impedanceOhm }, set: { newValue in
                    var next = input.wrappedValue
                    next.impedanceOhm = newValue
                    if Channel.offsets[newValue]?[next.rangeVpp] == nil { next.rangeVpp = 5 }
                    input.wrappedValue = next
                })) {
                    Text("1 MΩ").tag(1_000_000)
                    Text("50 Ω").tag(50)
                }.pickerStyle(.segmented)
                Picker("Input Coupling", selection: input.coupling) {
                    ForEach(Coupling.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                Picker("Full Scale", selection: input.rangeVpp) {
                    ForEach(ranges, id: \.self) { v in Text(metric(v, "Vpp")).tag(v) }
                }
                LabeledContent("Vertical Offset (V)") { number(input.offsetV) }
                Picker("Bandwidth Limit", selection: input.bandwidthMHz) {
                    Text("Full Bandwidth").tag(0)
                    Text("20 MHz").tag(20)
                    Text("175 MHz").tag(175)
                }
                if let limit = Channel.offsets[channel.impedanceOhm]?[channel.rangeVpp] {
                    if let preview = try? FrontEndPlan.Preset(channel, name: name) {
                        LabeledContent("5160 Preflight", value: "Range \(preview.rangeID)  ·  Bandwidth \(preview.bandwidthID)  ·  \(channel.coupling.rawValue)")
                            .font(.callout).monospacedDigit()
                    }
                    Text("Offset limit ±" + metric(limit, "V") + ". These preflight settings have not been sent to the board.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var timing: some View {
        Group {
            Text("Capture Mode").font(.headline)
            Picker("Capture Mode", selection: Binding(get: { model.settings.mode }, set: model.selectMode)) {
                Text("Finite Recording").tag(AcquisitionMode.finite)
                Text("Continuous Streaming").tag(AcquisitionMode.continuous)
            }.pickerStyle(.segmented).labelsHidden()
            LabeledContent("Minimum Sample Rate (S/s)") { number($model.settings.minimumRateHz) }
            if model.settings.mode == .finite {
                Button("Set Full Rate to 2.5 GS/s") { model.settings.minimumRateHz = 2_500_000_000 }
                LabeledContent("Samples per Segment") { integer($model.settings.samples) }
                LabeledContent("Pretrigger Samples per Segment") { integer($model.settings.pretrigger) }
                LabeledContent("Triggered Segments") { integer($model.settings.records) }
                Text("Trigger each segment independently, store it on the board and transfer it in DMA blocks after capture.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Divider()
                triggerControls
            } else {
                LabeledContent("Samples per Block") { integer($model.settings.samples) }
                LabeledContent("Buffer Blocks per Board") { integer($model.settings.stream.ringDepth) }
                LabeledContent("Total Budget (B/s)") { integer($model.settings.stream.sharedBudgetBytesPerSecond) }
                Text("Start once and stream decimated data. The budget covers all channels with a 20% reserve. Overflow stops capture. File blocks retain the original time axis.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var triggerControls: some View {
        let trigger = $model.settings.trigger
        let mode = trigger.wrappedValue.mode
        let analog = mode == .edge || mode == .hysteresis
        return Group {
            Text("Reference Trigger").font(.headline)
            Picker("Mode", selection: Binding(get: { mode }, set: { newValue in
                var next = trigger.wrappedValue
                next.mode = newValue
                next.hysteresisV = newValue == .hysteresis ? 0.05 : 0
                if newValue == .digital {
                    next.source = String(model.settings.enabled.first?.prefix(1) ?? "A") + ".PFI0"
                } else if Trigger.digital.contains(next.source) {
                    next.source = model.settings.enabled.first ?? "A0"
                }
                trigger.wrappedValue = next
            })) {
                Text("Immediate").tag(TriggerMode.immediate)
                Text("Edge").tag(TriggerMode.edge)
                Text("Hysteresis").tag(TriggerMode.hysteresis)
                Text("Digital").tag(TriggerMode.digital)
                Text("Software").tag(TriggerMode.software)
            }
            if analog || mode == .digital {
                Picker("Source", selection: trigger.source) {
                    ForEach(analog ? ScopeSettings.names + Trigger.external : Trigger.digital, id: \.self) {
                        Text($0).tag($0)
                    }
                }
                Picker("Slope", selection: trigger.slope) {
                    Text("Rising").tag(Slope.rising)
                    Text("Falling").tag(Slope.falling)
                }.pickerStyle(.segmented)
            }
            if analog {
                if Trigger.external.contains(model.settings.trigger.source) {
                    Picker("TRIG Impedance", selection: trigger.externalImpedanceOhm) {
                        Text("1 MΩ").tag(1_000_000)
                        Text("50 Ω").tag(50)
                    }
                    Picker("TRIG Coupling", selection: trigger.externalCoupling) {
                        ForEach(Coupling.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.pickerStyle(.segmented)
                }
                LabeledContent("Trigger Level (V)") { number(trigger.levelV) }
                if mode == .hysteresis {
                    LabeledContent("Hysteresis (V)") { number(trigger.hysteresisV) }
                }
            }
            LabeledContent("Holdoff (s)") { number(trigger.holdoffS) }
            LabeledContent("Trigger Delay (s)") { number(trigger.delayS) }
            Text("File playback uses record and analog channel trigger settings. The file determines the sample rate.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var preview: some View {
        let result = Result { try model.settings.plan() }
        switch result {
        case .success(let plan):
            Text("Capture Preflight").font(.headline)
            LabeledContent("Candidate Sample Rate", value: metric(plan.candidateRateHz, "S/s"))
            if let stream = plan.streaming {
                LabeledContent("Decimation", value: "1.25 GS/s ÷ \(plan.decimationFrom1250MHz ?? 1)")
                LabeledContent("Net Channel Data Rate", value: metric(plan.dma.aggregateSourceBytesPerSecond, "B/s"))
                LabeledContent("Raw Board Data Rate", value: metric(stream.rawBytesPerSecond, "B/s"))
                if !stream.rawRateFits { Text("Raw transfer exceeds the link budget. Lower the sample rate").foregroundStyle(.orange) }
                if !stream.rawRingFits { Text("Raw buffer exceeds 256 MiB").foregroundStyle(.orange) }
                LabeledContent("Highest Rate Within Budget", value: metric(stream.maxRateWithBudgetHz, "S/s"))
                LabeledContent("Block Duration", value: metric(stream.blockDurationS, "s"))
                LabeledContent("Raw Buffer", value: ByteCountFormatter.string(fromByteCount: Int64(stream.rawRingBytes), countStyle: .memory))
                LabeledContent("Buffered Duration", value: metric(stream.bufferTimeS, "s"))
                Text("Bandwidth is a planning estimate. Sustained throughput is unmeasured.").foregroundStyle(.secondary).font(.callout)
            } else {
                LabeledContent("Segment Duration", value: metric(plan.recordDurationS, "s"))
                LabeledContent("Transfer Blocks per Segment", value: String(plan.dma.chunksPerRecord ?? 0))
                LabeledContent("Total Transfer Size", value: ByteCountFormatter.string(fromByteCount: Int64(plan.payloadBytes), countStyle: .memory))
            }
            ForEach(["A", "B"], id: \.self) { name in
                if let bytes = plan.onboardBytesByCard[name] {
                    LabeledContent("Board " + name + (plan.streaming == nil ? " Required" : " Block Budget"), value: ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .memory))
                }
            }
            if plan.requiresBoardSync {
                let sync = plan.synchronization
                LabeledContent("Shared Reference", value: sync.referenceClock)
                LabeledContent("Arm Order", value: sync.armOrder.joined(separator: " → "))
                LabeledContent(sync.drivesTriggerLine ? "Candidate Trigger Line" : "Trigger Input", value: sync.proposedTriggerLine ?? "—")
            }
            Text(plan.requiresBoardSync ? "Two-segment finite DMA verified. Dual-board synchronization is pending." : "Two-segment finite DMA verified. Current configuration is preflight only.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let chassis = model.chassis {
                let budgets = Preflight(chassis, plan).boards
                ForEach(["A", "B"], id: \.self) { name in
                    if let board = budgets[name] {
                        if let capacity = board.declaredOnboardBytes {
                            LabeledContent(name + " Reported Capacity", value: "\(capacity / 1_048_576) MiB")
                            if board.withinDeclaredCapacity == false {
                                Text("Required record space exceeds board capacity").foregroundStyle(.orange)
                            }
                        } else {
                            Text(name + " Onboard Capacity Unverified").foregroundStyle(.secondary)
                        }
                        if board.adcClockFlag == true {
                            Label(name + " Sample Clock Needs Initialization", systemImage: "clock.badge.exclamationmark")
                                .font(.callout).foregroundStyle(.orange)
                        }
                        LabeledContent(name + (plan.streaming == nil ? " Sample Data Rate" : " Continuous Data Rate"), value: metric(board.continuousBytesPerSecond, "B/s"))
                        if plan.streaming != nil && board.continuousAtOrAboveEndpointLimit {
                            Label("At or above the theoretical PCIe limit for one board " +
                                  metric(board.endpointLimitBytesPerSecond, "B/s"), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        case .failure(let error):
            Label(error.localizedDescription, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private var diagnostics: some View {
        if let error = model.scanError { Text(error).foregroundStyle(.orange) }
        if let chassis = model.chassis {
            HStack {
                Text("Direct Thunderbolt").font(.headline)
                Spacer()
                Button("Save Report…") { model.saveStatus() }
                Button("Refresh") { model.scan() }
            }
            ForEach(chassis.errors, id: \.self) { error in
                Text(error).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let controller = chassis.controllers.first {
                LabeledContent("PXIe-8379", value: controller.bdf)
            }
            ForEach(chassis.cards.indices, id: \.self) { i in
                let card = chassis.cards[i]
                let name = i == 0 ? "A" : "B"
                Divider()
                HStack {
                    Text(chassis.errors.isEmpty ? name + "  /  PXIe-5160" : "PXIe-5160").bold()
                    Spacer()
                    Text(card.diagnostic == nil ? "Probe Passed" : card.probeOK ? "PCI Binding Only" : "Check Required")
                        .foregroundStyle(card.diagnostic == nil ? .green : .orange)
                }
                LabeledContent("Switch Port   /   PCI", value: "\(card.port.map(String.init) ?? "—")   /   \(card.bdf)")
                LabeledContent("Link   /   BAR0", value: "Gen\(card.generation) ×\(card.lanes)   /   \(card.barBytes / 1024) KiB")
                if let version = card.probe["ProbeVersion"] {
                    LabeledContent("Probe Protocol", value: "v\(version)")
                }
                if card.chipOK, let signature = card.probe["ChipSignature"] {
                    LabeledContent("CHInCh", value: String(format: "0x%08X", signature))
                }
                if let reason = card.diagnostic {
                    Text(reason).foregroundStyle(.orange).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if let detail = Transport(card) {
                    LabeledContent("DMA Capability", value: "\(detail.addressBits) bit   /   \(detail.dmaChannels) channels")
                    LabeledContent("Descriptor Chain Block Limit", value: "\(detail.maxLinkBytes) B")
                    LabeledContent("PCIe Payload   /   Read Request", value: "\(detail.configuredPayloadBytes)   /   \(detail.configuredReadRequestBytes) B")
                }
                LabeledContent("FPGA", value: card.fpgaDescription)
                if let code = card.probe["FPGAProbe"], (1...4).contains(code),
                   let value = card.probe["ConfigStatus"] {
                    LabeledContent("Configuration State", value: String(format: "0x%08X", value))
                }
                if let state = chassis.fpgaByCard[name] {
                    if let current = state.currentFWVersion, let oldest = state.oldestCompatibleFWVersion {
                        LabeledContent("Current Transfer", value: "Ohio verified · PCI restored")
                        LabeledContent("Firmware Version   /   Oldest Compatible", value: "\(current)   /   \(oldest)")
                    } else if let failure = card.probe["TopazFailure"] {
                        Text("Configuration report failed verification, error \(failure)").foregroundStyle(.orange)
                    }
                    if state.rechecks > 0 {
                        LabeledContent("Post-configuration Recheck", value: "\(state.rechecks) attempts")
                    }
                    if state.verifiedAtLoad && !state.lastSignatureOK {
                        Text("The last check could not verify FPGA state.").foregroundStyle(.orange).font(.callout)
                    }
                }
                if let info = chassis.inventoryByCard[name] {
                    LabeledContent("Capability table", value: String(format: "%d B   /   CRC %04X", info.bytesRead, info.crc16))
                    LabeledContent("Hardware Version   /   Oldest Compatible", value: "\(info.hardwareVersion)   /   \(info.oldestCompatibleHWVersion)")
                    LabeledContent("Onboard Memory", value: "\(info.bankMiB[0]) + \(info.bankMiB[1]) MiB")
                    if let boot = chassis.startupByCard[name] {
                        LabeledContent("Memory Controller", value: "Both ready bits verified")
                        LabeledContent("ADC State", value: String(format: "0x%08X", boot.adcStatus))
                        LabeledContent("Reference Source", value: boot.referenceSource ?? "Onboard 10 MHz")
                            .help("This indicates the selected reference source. Verify shared triggering and board timing separately.")
                        LabeledContent("PLL State", value: String(format: "0x%08X", boot.pllStatus))
                        if let id = boot.adcIdentifier, let n = boot.cycles {
                            LabeledContent("ADC ID", value: String(format: "0x%04X", id))
                            Label("Internal alignment passed · \(n) cycles", systemImage: "checkmark.circle")
                                .font(.callout).foregroundStyle(.green)
                        } else {
                            Text("ADC alignment pending").font(.callout).foregroundStyle(.orange)
                        }
                    } else if card.probe["StartStage"] != nil {
                        let part = card.probe["AlignStage"] != nil ? "Align" : "Start"
                        let failure = card.probe[part + "Failure", default: -1]
                        Text("Startup or alignment failed · \(part) \(failure)").foregroundStyle(.orange)
                    } else if info.adcClockFlag {
                        LabeledContent("ADC Before Initialization", value: String(format: "0x%08X", info.adcStatus))
                        Label("Sample clock needs initialization", systemImage: "clock.badge.exclamationmark")
                            .foregroundStyle(.orange).font(.callout)
                    }
                    #if PXIE_FIFO
                    if card.probe["PatternFailure"] != nil {
                        CachedFifoControl(model: model, name: name, card: card)
                            .id(card.registryID)
                    }
                    #endif
                    Text("Capacity comes from the board capability table. Memory reads and writes have yet to be tested.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                } else if card.probe["SurveyFailure"] != nil {
                    Text("Capability table or status verification failed. Related fields were skipped.").foregroundStyle(.orange).font(.callout)
                }
            }
            Divider()
            Button("Verify Local FPGA Image…") { model.checkFirmware() }
            if let firmware = model.firmware {
                Text("\(firmware.mainFPGAPath) verified with a \(firmware.payloadBytes)-byte payload. File check only. No device writes.")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("Refresh reads published driver state. Start capture manually.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !chassis.probeOK && chassis.errors.isEmpty {
                Button("Request Driver Extension Activation") { model.activate() }.disabled(!model.readyForRequest || model.busy)
            }
            if let note = model.note { Text(note).font(.callout).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func number(_ value: Binding<Double>) -> some View {
        TextField("", value: value, format: .number.grouping(.never).precision(.fractionLength(0...12)))
            .multilineTextAlignment(.trailing).frame(width: 130)
    }

    private func integer(_ value: Binding<Int>) -> some View {
        TextField("", value: value, format: .number.grouping(.never))
            .multilineTextAlignment(.trailing).frame(width: 130)
    }
}

#if PXIE_FIFO
private struct CachedFifoControl: View {
    @ObservedObject var model: ScopeModel
    let name: String
    let card: Endpoint
    @State private var snapshot: FifoSnapshot?
    @State private var confirm = false
    @State private var reading = false

    private var available: Bool {
        guard let client = TopazClient(rawValue: name), let chassis = model.chassis,
              !reading, !model.busy else { return false }
        return client.canCapture(chassis, fromPanel: true)
    }

    private func read(_ normal: Bool, single: Bool = false) {
        guard !reading, !single || available else { return }
        reading = true
        defer {
            reading = false
            if single { model.scan() }
        }
        do {
            guard let client = TopazClient(rawValue: name) else { throw ScopeError("Unknown Board") }
            let next = single ? try client.single(TopazClient.id(card)) : try client.cached(normal: normal)
            guard next.registryID == TopazClient.id(card), next.codes.count == 96, next.verified else {
                throw ScopeError("No complete verified record, driver state \(next.error ?? "unknown")")
            }
            snapshot = next
        } catch {
            model.message = error.localizedDescription
        }
    }

    var body: some View {
        let matched = card.probe["PatternMatched"] == 1
        let normal = card.probe["PreviewReady"] == 1
        let n = card.probe["PreviewSequence", default: 0]
        VStack(alignment: .leading, spacing: 7) {
            Label(matched ? "Internal pattern passed · 96 words" : "Internal pattern failed",
                  systemImage: matched ? "waveform" : "exclamationmark.triangle")
                .foregroundStyle(matched ? Color.green : Color.orange)
            if let failure = card.probe["PreviewFailure"], !normal {
                Text(failure == 10 ? "No trigger edge. Capture stopped" : "Short record fault \(failure). Capture stopped")
                    .foregroundStyle(.orange)
            } else {
                LabeledContent("Normal Mode", value: n == 0 ? "Unverified" : "Frame \(n) / \(PXIeFifoLimit)")
            }
            HStack {
                Button("View Test Pattern") { read(false) }.disabled(!matched)
                Button("View Raw Record") { read(true) }.disabled(!normal)
            }
            HStack {
                Button("Capture Once…") { confirm = true }
                    .buttonStyle(.borderedProminent).disabled(!available)
                Text(n >= PXIeFifoLimit ? "Frame limit reached" : "96 words · Keep inputs disconnected")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .font(.callout)
        .alert("Capture the next frame on board \(name)?", isPresented: $confirm) {
            Button("Cancel", role: .cancel) {}
            Button("Disconnected, Capture Once") { read(true, single: true) }
        } message: {
            Text("Confirm both boards have no BNC cables, probes, external clocks or trigger cables attached. This arms the FIFO once, sends a completion pulse if needed and replaces the last normal-mode cache on the board.")
        }
        .sheet(item: $snapshot) { frame in RawFifoView(frame: frame) }
    }
}

extension FifoSnapshot: Identifiable {
    var id: String { "\(registryID)-\(source)-\(sequence)" }
}

private struct RawFifoView: View {
    let frame: FifoSnapshot
    @State private var position = 0
    @State private var lane = -1
    @State private var fit = false
    @State private var saveError: String?
    @Environment(\.dismiss) private var dismiss

    private func save() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.commaSeparatedText]
        panel.nameFieldStringValue = "5160-\(frame.card)-\(frame.source)-\(frame.sequence).csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try frame.csv().write(to: url, options: .atomic) }
        catch { saveError = error.localizedDescription }
    }

    var body: some View {
        let title = frame.source == "normal" ? "Normal Mode · Frame \(frame.sequence)" : "ADC Internal Test Pattern"
        let tint: Color = frame.card == "A" ? .cyan : .green
        let indices = frame.indices(lane: lane)
        let selected = min(position, indices.count - 1)
        let rawIndex = indices[selected]
        let codes = indices.map { frame.codes[$0] }
        let lo = codes.min() ?? 0, hi = codes.max() ?? 1023
        let pad = max(2, (hi - lo) / 12)
        let bottom = fit ? max(0, lo - pad) : 0, top = fit ? min(1023, hi + pad) : 1023
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Board \(frame.card) · \(title)").font(.title2.bold())
                Spacer()
                Button("Export Full CSV…", action: save)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            HStack {
                Text("96 cached words   /   10-bit codes   /   \(frame.completionPulse ? "completion pulse sent" : "no completion pulse")")
                Spacer()
                Text("Readout took \(frame.elapsedUS) µs").monospacedDigit()
            }.font(.callout).foregroundStyle(.secondary)
            HStack {
                Picker("Readout Order", selection: $lane) {
                    Text("All").tag(-1)
                    ForEach(0..<4, id: \.self) { index in Text("Lane \(index)").tag(index) }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 408)
                .onChange(of: lane) { _ in position = 0 }
                Spacer()
                Toggle("Auto-scale Vertical Axis", isOn: $fit).toggleStyle(.switch).controlSize(.small)
            }
            HStack(spacing: 8) {
                VStack(alignment: .trailing) {
                    Text("\(top)")
                    Spacer()
                    Text("\(bottom)")
                }.font(.caption.monospacedDigit()).foregroundStyle(.secondary).frame(width: 36)
                FifoPlot(codes: codes, tint: tint, bottom: bottom, top: top, position: $position)
            }.frame(height: 268)
            HStack(spacing: 18) {
                Text("FIFO [\(rawIndex)]")
                Text("Code \(frame.codes[rawIndex])")
                Text(String(format: "Raw word 0x%08X", frame.rawWords[rawIndex]))
                Spacer()
                Text("Range \(lo)…\(hi)   Δ \(hi-lo)")
            }.font(.system(.body, design: .monospaced))
            HStack {
                Text("Drag the cursor to inspect each word. Each lane uses every fourth word for 24 samples. BNC mapping, time and voltage are uncalibrated.")
                    .font(.callout).foregroundStyle(.secondary)
                Spacer()
                Stepper("Cursor", value: $position, in: 0...indices.count-1).labelsHidden()
            }
            if let saveError { Text(saveError).foregroundStyle(.orange) }
        }.padding(24).frame(width: 784)
    }
}

private struct FifoPlot: View {
    let codes: [Int]
    let tint: Color
    let bottom: Int
    let top: Int
    @Binding var position: Int

    var body: some View {
        let last = codes.count - 1
        let selected = min(position, last)
        GeometryReader { g in
            Canvas { context, size in
                let dx = (size.width - 16) / CGFloat(last), dy = (size.height - 16) / CGFloat(top - bottom)
                var grid = Path()
                for i in 0...8 {
                    let x = 8 + CGFloat(i) * (size.width - 16) / 8
                    let y = 8 + CGFloat(i) * (size.height - 16) / 8
                    grid.move(to: CGPoint(x: x, y: 0))
                    grid.addLine(to: CGPoint(x: x, y: size.height))
                    grid.move(to: CGPoint(x: 0, y: y))
                    grid.addLine(to: CGPoint(x: size.width, y: y))
                }
                context.stroke(grid, with: .color(.white.opacity(0.17)), lineWidth: 0.6)
                var trace = Path()
                for (i, code) in codes.enumerated() {
                    let p = CGPoint(x: 8 + CGFloat(i) * dx, y: size.height - 8 - CGFloat(code - bottom) * dy)
                    if i == 0 { trace.move(to: p) } else { trace.addLine(to: p) }
                    let radius: CGFloat = i == selected ? 4.5 : 1.8
                    let dot = CGRect(x: p.x - radius, y: p.y - radius, width: 2*radius, height: 2*radius)
                    context.fill(Path(ellipseIn: dot), with: .color(i == selected ? .white : tint))
                }
                context.stroke(trace, with: .color(tint.opacity(0.8)), lineWidth: 1.2)
                let x = 8 + CGFloat(selected) * dx
                var cursor = Path()
                cursor.move(to: CGPoint(x: x, y: 0))
                cursor.addLine(to: CGPoint(x: x, y: size.height))
                context.stroke(cursor, with: .color(.white.opacity(0.8)),
                               style: StrokeStyle(lineWidth: 1, dash: [3, 4]))
            }
            .background(Color(red: 0.04, green: 0.07, blue: 0.10))
            .clipShape(RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged {
                let fraction = ($0.location.x - 8) / max(g.size.width - 16, 1)
                position = min(last, max(0, Int((fraction * CGFloat(last)).rounded())))
            })
        }
    }
}
#endif

#if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
private struct DirectControls: View {
    @ObservedObject var model: ScopeModel
    @State private var mode = AcquisitionMode.finite
    @State private var pass = FinitePass.first
    @State private var didSelect = false
    @State private var shared = false
    // Zero selects the fixed, non-recording preview. One second is also
    // available as a distinct ÷500 file-writing profile.
    @State private var seconds=0
    private var recording:Bool {mode == .continuous && seconds>0}
    private var ring:RingRequest? {
        guard recording,let chassis=model.chassis else {return nil}
        let next=RingReport.canStart(chassis.cards.map(\.probe),card:"A") ? "A":"B"
        return try? RingRequest.selected(chassis,card:next,seconds:seconds)
    }
    private var useShared:Bool { mode == .finite && shared }
    private var selectedPass:FinitePass { mode == .finite && !shared ? pass : .first }
    private func request(_ cached:Bool) -> DirectRequest? {
        guard !recording,let chassis=model.chassis else { return nil }
        return try? DirectRequest.selected(chassis,mode:mode,pass:selectedPass,cached:cached,shared:useShared)
    }

    private func selectExisting() {
        guard !didSelect, let cards=model.chassis?.cards, cards.count==2 else { return }
        if let limit=cards.first?.probe["RingLimit"] {
            mode = .continuous
            seconds=RingReport.duration(limit:limit,divider:cards.first?.probe["StreamDivisor"] ?? 0) ?? 4
        } else if cards.allSatisfy({ StreamBlocks.published($0.probe) }) { mode = .continuous }
        else if cards.allSatisfy({ $0.probe["CrossSecondWaveReady"]==1 }) { shared=true }
        else if cards.allSatisfy({ $0.probe["AgainSecondWaveReady"]==1 }) { pass = .second }
        didSelect=true
    }

    var body: some View {
        let extended=ring
        let depth=useShared ? model.chassis.flatMap {try? DepthRequest.selected($0)}:nil
        let saved=request(true)
        let start=request(false)
        let cold=model.chassis.flatMap { try? NativePrepare.selected($0) }
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Label("Dual-board DMA",systemImage:"waveform").font(.headline)
                Spacer()
                Text(saved != nil ? "Cache Ready" : start != nil || extended != nil ? "Ready to Capture" : cold != nil ? "Waiting for Preparation" : "Not Ready")
                    .foregroundStyle(saved != nil || start != nil || extended != nil ? Color.green : Color.secondary)
            }
            Picker("Hardware Mode",selection:$mode) {
                Text("Finite Recording").tag(AcquisitionMode.finite)
                Text("Decimated Stream").tag(AcquisitionMode.continuous)
            }.pickerStyle(.segmented).labelsHidden()
            if mode == .finite {
                Picker("Trigger",selection:$shared) {
                    Text("Full-rate Independent").tag(false)
                    Text("Full-rate Shared").tag(true)
                }.pickerStyle(.segmented)
                if shared {
                    Text("Board A triggers both boards over PXI_Trig0 at full rate. Each board arms once and transfers 2048 groups around the reference after both segments are complete.")
                } else {
                    Picker("Round",selection:$pass) {
                        Text("First Round").tag(FinitePass.first)
                        Text("Second Round").tag(FinitePass.second)
                    }.pickerStyle(.segmented)
                    Text("Each board captures 2 segments × 2048 groups at full rate, then transfers by DMA. View in A1, A2, B1, B2 order.")
                }
            } else {
                Picker("Recording Profile",selection:$seconds) {
                    Text("About 1 s · ÷1250 · Short Cache").tag(0)
                    ForEach(RingReport.durations,id:\.self) { n in
                        Text("\(n) s · ÷\(String(RingReport.divider(n)))").tag(n)
                    }
                }.pickerStyle(.menu)
                if recording {
                    let size=(RingReport.limit(seconds)*(RingWriter.frameBytes+16)+16384+999999)/1000000
                    let period=RingReport.periodNS(seconds)
                    Text("Nominally \(period) ns per group, timebase unverified. Approximately \(size) MB per board, written one window at a time. Can stop early.")
                    if RingReport.wraps(seconds) {
                        Text("Wrap recording is limited to one round, A then B, with matching durations. An early stop completes any wrap verification in progress.")
                    } else {
                        Text("Start A and B independently, in that order, for up to 16 rounds.")
                    }
                } else {
                    Text("Each board arms once at divisor 1250. Preview and read 264 windows for about 1.01 s combined. After capture this binding only supports cache reads.")
                }
            }
            Text(useShared ? "Both boards use the same backplane 10 MHz reference. Sample phase is uncalibrated. Save four deep records after a shared trigger before switching to disk streaming." : "Capture A then B using fixed settings and a common 10 MHz reference with independent triggers. Input and timebase preflight settings are not sent to the boards.")
                .font(.callout).foregroundStyle(.secondary)
            if let cold {
                Text("Disconnect all signal, probe, trigger and clock cables. This configures volatile FPGAs on both boards, switches internal inputs and briefly enables bus mastering.")
                    .font(.callout).foregroundStyle(.orange)
                Button { model.prepare(cold) } label: {
                    Label("Prepare Both Boards with Cables Disconnected",systemImage:"power")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            } else if let extended {
                if extended.finiteSource != 0 && extended.round==1 {
                    Text("\(extended.priorDescription). Recording reuses onboard memory and preserves saved files.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Text("Disconnect all external cables from both boards. Capture briefly enables PCI bus mastering and verifies results automatically.")
                    .font(.callout).foregroundStyle(.orange)
                Button {model.capture(extended)} label: {
                    Label("Round \(extended.round) · Record Board \(extended.role.name) · About \(seconds) s",systemImage:"record.circle")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            } else if recording {
                Text("Check preparation, the previous round's files and the round limit. Open .pxstream files for playback.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let saved {
                Button { model.capture(saved) } label: {
                    Label("Save Cache and Replay",systemImage:"tray.and.arrow.down")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
                Text("Read the cache, verify raw codes and save to a new local directory.").font(.caption).foregroundStyle(.secondary)
            } else if let start {
                Text("Disconnect all external cables from both boards. Starting temporarily enables PCI bus mastering and uses this capture round.")
                    .font(.callout).foregroundStyle(.orange)
                Button { model.capture(start) } label: {
                    Label("Capture Once with Cables Disconnected",systemImage:"record.circle")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            } else {
                Text(useShared ? "Shared triggering requires fresh preparation on both boards. A used binding can only read a complete cache." : mode == .finite && selectedPass == .second ?
                    "Transfer all four segments from the first round on both boards first." : "Both boards must finish preparation. Capture up to two finite rounds, then switch to one continuous stream.")
                    .foregroundStyle(.secondary).font(.caption)
            }
            if let depth {
                Divider()
                Text("Keep external cables disconnected. Transfer completed onboard records in batches of about 21.1 MB per segment. Bus mastering is temporary. Capture is not retriggered.")
                    .font(.callout).foregroundStyle(.orange)
                if depth.label != "B2" {
                    Button {model.capture(depth,all:true)} label: {
                        Label("Read \(depth.label) Through B2",systemImage:"square.and.arrow.down.on.square")
                            .frame(maxWidth:.infinity)
                    }
                    .help("Verify and save in A1, A2, B1, B2 order. Stop between segments")
                }
                Button {model.capture(depth)} label: {
                    Label("Read \(depth.label) Deep Record · 2,639,936 Groups",systemImage:"arrow.down.doc")
                        .frame(maxWidth:.infinity)
                }.buttonStyle(.borderedProminent)
            }
            if let folder=model.lastPreparation {
                Button("Show Preparation Report in Finder") { NSWorkspace.shared.open(folder) }.buttonStyle(.link)
            }
            if let folder=model.lastCaptureFolder {
                Button("Show Data in Finder") { NSWorkspace.shared.open(folder) }.buttonStyle(.link)
            }
        }.disabled(model.busy || !model.readyForRequest)
         .onAppear { selectExisting() }
         .onChange(of:model.chassis) { _ in selectExisting() }
    }
}
#endif
