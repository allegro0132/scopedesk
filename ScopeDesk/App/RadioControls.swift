import SwiftUI

struct RadioBar: View {
    @ObservedObject var desk: DeskModel

    var body: some View {
        HStack(spacing: 8) {
            if desk.plot == .rf && desk.channels.count > 1 {
                Picker(L("Input type"), selection: Binding(get: { desk.radio.complex }, set: { value in
                    desk.radio.setComplex(value, rate: desk.frame.intervalS.map { 1 / $0 })
                })) {
                    Text(L("Real")).tag(false)
                    Text("I/Q").tag(true)
                }.labelsHidden().pickerStyle(.segmented).frame(width: 88)
                DeskDivider(vertical: true).frame(height: 16)
            }
            channel(false)
            if desk.usesQuadrature { channel(true) }
            ViewThatFits(in: .horizontal) {
                Text(sampleCountText(desk.gateRange.count)).fixedSize()
                Text(String(desk.gateRange.count)).fixedSize().help(sampleCountText(desk.gateRange.count))
                Color.clear.frame(width: 0)
            }.foregroundStyle(DeskColor.muted).font(mono(11))
            Spacer(minLength: 0)
            switch desk.plot {
            case .rf:
                traceOptions
            case .iq:
                Toggle(L("Trace"), isOn: $desk.radio.showTrajectory)
                    .help(L("Connect adjacent I/Q samples around the selection"))
                Picker(L("Trend"), selection: $desk.radio.iqTrace) {
                    ForEach(IQTrace.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            case .vsa:
                Picker(L("Vector view"), selection: $desk.radio.errorPlane) {
                    Text(L("Constellation")).tag(false)
                    Text(L("Error")).tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                if let v = desk.current?.vsa {
                    Label(v.reliable ? L("Locked") : L("Check sync"), systemImage: v.reliable ? "checkmark.circle" : "exclamationmark.triangle")
                        .foregroundStyle(v.reliable ? DeskColor.accent : DeskColor.amber)
                        .help(v.warnings.joined(separator: "\n"))
                }
                Picker(L("Error trend"), selection: $desk.radio.vsaTrace) {
                    ForEach(VSATrace.allCases, id: \.self) { trace in
                        Text(trace == .magnitude ? L("Mag. error") : L(trace.rawValue)).tag(trace)
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
            default: EmptyView()
            }
        }
        .font(.system(size: 12, weight: .medium)).controlSize(.small)
        .padding(.horizontal, 14).frame(height: 46).background(DeskColor.panel)
    }

    private func channel(_ q: Bool) -> some View {
        let selected = q ? desk.secondary : desk.primary
        let color = q ? DeskColor.blue : desk.usesQuadrature ? DeskColor.accent : DeskColor.trace(selected)
        return Menu {
            ForEach(desk.channels, id: \.self) { name in
                Button {
                    if q {
                        if name == desk.primary { desk.select(desk.secondary) }
                        else { desk.secondary = name }
                    } else { desk.select(name) }
                } label: {
                    if selected == name { Label(desk.inputLabel(name,detailed:true), systemImage: "checkmark") }
                    else { Text(desk.inputLabel(name,detailed:true)) }
                }
            }
        } label: {
            let pin = q ? "Q" : desk.usesQuadrature ? "I" : "IN"
            Text(selected == pin ? pin : "\(pin) · \(desk.inputLabel(selected))").font(mono(12, .semibold)).foregroundStyle(color)
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        #endif
        .tint(color).fixedSize()
        .padding(.horizontal, 8).frame(height: 25)
        .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 5))
        .help(q ? L("Choose quadrature channel Q") : L("Choose the input or in-phase channel I"))
    }

    @ViewBuilder private var traceOptions: some View {
        let zero = desk.radio.display == .zero
        if zero {
            Picker(L("Reading"), selection: $desk.radio.trendLinear) {
                Text("dB").tag(false)
                Text("RMS").tag(true)
            }.labelsHidden().pickerStyle(.segmented).frame(width: 88)
        } else if desk.radio.display != .waterfall {
            HStack(spacing: 2) {
                Text("AVG").font(mono(11, .semibold)).foregroundStyle(DeskColor.accent).padding(.trailing, 3)
                Button("MAX") { desk.radio.showMax.toggle() }
                    .buttonStyle(Chip(color: DeskColor.amber, active: desk.radio.showMax, inset: 6))
                Button("MIN") { desk.radio.showMin.toggle() }
                    .buttonStyle(Chip(color: DeskColor.blue, active: desk.radio.showMin, inset: 6))
                Button("HOLD") { desk.radio.setHold(desk.radio.holdID == nil) }
                    .buttonStyle(Chip(color: DeskColor.amber, active: desk.radio.holdID != nil, inset: 6))
                    .help(L("Hold MAX and MIN across pages. AVG is for this page. Enable the multi-page mean in the sidebar."))
            }.fixedSize()
        }
        Picker(L("Chart"), selection: Binding(get: { desk.radio.display }, set: { desk.radio.switchDisplay($0) })) {
            ForEach(RFDisplay.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
        }.labelsHidden().pickerStyle(.segmented).frame(width: 268)
        Button {
            if zero { desk.radio.trendZoom = nil } else { desk.radio.zoom = nil }
        } label: { Image(systemName: "arrow.counterclockwise") }
            .buttonStyle(.plain).disabled(zero ? desk.radio.trendZoom == nil : desk.radio.zoom == nil)
            .keyboardShortcut("0").help(zero ? L("Restore all FFT segments") : L("Restore full spectrum"))
    }
}

struct RadioControls: View {
    @ObservedObject var desk: DeskModel
    @State private var ddcExpanded = false
    @State private var manual = false
    @State private var waterfallOptions = false
    private var rate: Double? { desk.frame.intervalS.map { 1 / $0 } }
    private var unit: String { desk.page.unit(desk.primary) }

    @ViewBuilder var body: some View {
        HStack(spacing: 8) {
            Menu {
                ForEach(RFDemo.allCases, id: \.self) { demo in
                    Button(demo.title) { desk.showRadioDemo(demo) }
                }
            } label: { Label(L("RF examples"), systemImage: "antenna.radiowaves.left.and.right") }
                .fixedSize().controlSize(.regular).disabled(desk.locked)
            Spacer()
            Button(L("Reset analysis")) {
                desk.prepareRadio(previous: desk.frame, reset: true)
                if desk.plot.needsPair { desk.radio.setComplex(true, rate: rate) }
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
                .help(L("Restore default analysis settings for this example or input"))
        }
        if desk.plot == .rf {
            if desk.radio.holdID != nil {
                held
                DeskDivider()
            }
            if desk.radio.display == .zero {
                zeroSpan
                DeskDivider()
            } else if let report = desk.current?.rf {
                axis(report)
                DeskDivider()
            }
            ddc
            DeskDivider()
            analyzer
            DeskDivider()
            bands
        } else {
            if desk.plot == .iq { envelope }
            else { demodulation }
            if rate != nil { DeskDivider(); ddc }
        }
        if desk.frame.metadata.format == "ddc" {
            DeskDivider()
            conversion
        }
    }

    private var held: some View {
        DeskSection(L("Multi-page hold"), "square.stack.3d.up") {
            if let data = desk.current, let report = data.rf, let hold = data.rfPreview?.hold {
                let values = hold.traces
                read(L("Accumulated"), L("{0} pages · {1} segments", values.frames, values.segments))
                if let peak = hold.peakBin {
                    read(L("Held in-band peak"), radioDB(report.level(values.maxPower[peak], scale: desk.radio.scale),
                                             desk.radio.levelUnit(report)), color: DeskColor.amber)
                    read(L("Peak position"), compact(report.frequencyHz(peak) + desk.radioCenter, "Hz", digits: 10))
                }
                Toggle(L("Overlay multi-page mean"), isOn: $desk.radio.showHeldMean)
                    .foregroundStyle(DeskColor.holdMean)
                HStack {
                    Button(L("Mark held peak")) {
                        if let peak = hold.peakBin {
                            desk.radio.markerA = report.frequencyHz(peak)
                            if !desk.radio.range(report).contains(peak) { desk.radio.zoom = nil }
                            desk.radio.switchDisplay(.trace)
                        }
                    }.disabled(hold.peakBin == nil)
                    Button(L("Restart hold")) { desk.radio.setHold(true) }
                    Button(L("Off")) { desk.radio.setHold(false) }
                }
                DeskHint(L("MAX and MIN span pages. Purple averages all complete FFT segments. Green, markers, waterfall and zero span show the current page."))
            } else {
                Button(L("Disable multi-page hold")) { desk.radio.setHold(false) }
            }
        }
    }

    private func axis(_ report: RFReport) -> some View {
        let view = RFViewport(report, zoom: desk.radio.zoom)
        return DisclosureGroup(isExpanded: $desk.radio.editAxis) {
            VStack(spacing: 10) {
                number(L("View center"), Binding(get: { view.center }, set: { hz in
                    if hz.isFinite { desk.radio.zoom = view.changed(center: hz) }
                }), "Hz")
                number(L("Span"), Binding(get: { view.span }, set: { width in
                    if width.isFinite && width > 0 { desk.radio.zoom = view.changed(span: width) }
                }), "Hz")
                HStack {
                    Button(L("Zoom out")) { desk.radio.zoom = view.changed(span: view.span * 2) }
                        .disabled(desk.radio.zoom == nil)
                    Button(L("Zoom in")) { desk.radio.zoom = view.changed(span: view.span / 2) }
                        .disabled(view.span <= 2 * report.binHz)
                    Button(L("Full band")) { desk.radio.zoom = nil }.disabled(desk.radio.zoom == nil)
                    Spacer()
                    Button(L("Show A–B")) { desk.radio.zoom = desk.radio.selection(report) }
                        .disabled(desk.radio.selection(report) == nil)
                }
                ForEach(RFMarker.allCases, id: \.self) { marker in
                    number(L("Marker ") + marker.rawValue, Binding(get: {
                        desk.radio.bin(marker, report).map(report.frequencyHz) ?? view.center
                    }, set: { hz in
                        guard hz.isFinite else { return }
                        desk.radio.marker = marker
                        desk.radio.mark(report.nearestBin(hz), report)
                    }), "Hz")
                }
                HStack {
                    Button(L("Center A")) {
                        if let index = desk.radio.bin(.a, report) {
                            desk.radio.zoom = view.changed(center: report.frequencyHz(index))
                        }
                    }.disabled(desk.radio.bin(.a, report) == nil)
                    Button(L("Auto peaks")) { desk.radio.markerA = nil; desk.radio.markerB = nil }
                    Spacer()
                }
                DeskHint(L("Enter baseband offsets. Markers snap to the nearest bin. Center and span affect the display only."))
            }.padding(.top, 10)
        } label: {
            HStack {
                Text(L("Center and span")).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text(compact(view.center, "Hz") + " · " + compact(view.span, "Hz"))
                    .font(mono(11)).lineLimit(1).minimumScaleFactor(0.8).foregroundStyle(DeskColor.muted)
            }
        }
    }

    private var zeroSpan: some View {
        DeskSection(L("Fixed band · Zero span"), "timeline.selection") {
            field(L("Start frequency"), $desk.radio.rf.lowHz, desk.radio.complex ? -(rate ?? 1) / 2 : 0, "Hz")
            field(L("End frequency"), $desk.radio.rf.highHz, (rate ?? 1) / 2, "Hz")
            HStack {
                Button(L("Full band")) { desk.radio.rf.lowHz = nil; desk.radio.rf.highHz = nil }
                if let report = desk.current?.rf {
                    Button(L("Marker A only")) {
                        if let bin = desk.radio.bin(.a, report) {
                            let hz = report.frequencyHz(bin)
                            desk.radio.markerA = hz
                            desk.radio.rf.lowHz = hz
                            desk.radio.rf.highHz = hz
                        }
                    }.disabled(desk.radio.bin(.a, report) == nil)
                    Button(L("A–B range")) {
                        if let range = desk.radio.selection(report) {
                            desk.radio.rf.lowHz = range.lowerBound; desk.radio.rf.highHz = range.upperBound
                        }
                    }.disabled(desk.radio.selection(report) == nil)
                }
            }
            DeskHint(L("Integrates this band in each FFT segment. Limits are offsets from center. A shorter FFT improves time resolution."))
        }
    }

    private func field(_ label: String, _ value: Binding<Double?>, _ fallback: Double,
                       _ suffix: String, off: String = L("Auto")) -> some View {
        HStack(spacing: 7) {
            Toggle(label, isOn: Binding(get: { value.wrappedValue != nil }, set: { value.wrappedValue = $0 ? fallback : nil }))
            Spacer(minLength: 0)
            if value.wrappedValue != nil {
                let display=displayUnit(suffix)
                TextField(label, value: Binding(get: { (value.wrappedValue ?? fallback) * display.gain }, set: { value.wrappedValue = $0 / display.gain }),
                          format: .number.grouping(.never).precision(.significantDigits(1...12)))
                    .labelsHidden().multilineTextAlignment(.trailing).font(mono()).frame(width: 109)
                Text(display.label).font(mono(11)).foregroundStyle(DeskColor.muted).lineLimit(1).minimumScaleFactor(0.8).frame(width: 50, alignment: .leading)
            } else { Text(off).foregroundStyle(DeskColor.muted).font(.caption) }
        }.frame(minHeight: 20)
    }

    private func read(_ label: String, _ value: String, color: Color = DeskColor.ink) -> some View {
        HStack {
            Text(label).foregroundStyle(DeskColor.muted)
            Spacer(minLength: 4)
            Text(value).font(mono(12, .medium)).foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.82).textSelection(.enabled)
        }
    }

    private var ddc: some View {
        let preview = desk.ddcPreview
        let allowed = (try? preview.get()) != nil
        return DeskSection(L("Digital downconversion · DDC"), "arrow.down.right.and.arrow.up.left") {
            HStack(spacing: 8) {
                Button("DDC → I/Q") { desk.downconvert(to: .iq) }
                Button { desk.downconvert(to: .vsa) } label: {
                    Text("DDC → VSA").font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 11).frame(height: 24)
                        .foregroundStyle(DeskColor.well)
                        .background(DeskColor.accent, in: RoundedRectangle(cornerRadius: 6))
                }.buttonStyle(.plain).opacity(allowed && !desk.locked ? 1 : 0.45)
                Button { desk.downconvert(to: .rf) } label: { Image(systemName: "chart.xyaxis.line") }
                    .help(L("View the downconverted two-sided spectrum"))
            }.controlSize(.regular).disabled(desk.locked || !allowed)
            switch preview {
            case .success(let plan):
                read(L("Input → output"), compact(plan.inputRateHz, "S/s") + " → " + compact(plan.outputRateHz, "S/s"),
                     color: DeskColor.accent)
                read(L("Passband · FIR"), compact(plan.bandwidthHz, "Hz") + L(" · {0} taps", plan.filterTaps))
                read(L("Valid output"), L("{0} I/Q pairs", plan.outputCount))
                    .help(L("Aligned to the decimation grid. Discarded {0} samples on the left and {1} on the right.", plan.trimLeft, plan.trimRight))
            case .failure(let problem):
                Label(problem.scopeDescription, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
            }
            if desk.plot == .rf {
                ddcFields
            } else {
                DisclosureGroup(L("LO, decimation and filtering"), isExpanded: $ddcExpanded) {
                    VStack(spacing: 11) { ddcFields }.padding(.top, 8)
                }
            }
        }
    }

    @ViewBuilder private var ddcFields: some View {
        number(L("LO offset"), $desk.radio.ddc.centerHz, "Hz")
        integer(L("Decimation"), $desk.radio.ddc.decimation, "×")
        field(L("Two-sided bandwidth"), $desk.radio.ddc.bandwidthHz, (rate ?? 1) / Double(max(1, desk.radio.ddc.decimation)) * 0.5, "Hz")
        number(L("LO phase"), $desk.radio.ddc.phaseDegrees, "°")
        if let report = desk.current?.rf {
            HStack {
                Button(L("Use {0} as LO", desk.radio.marker.rawValue)) {
                    if let bin = desk.radio.bin(desk.radio.marker, report) { desk.radio.ddc.centerHz = report.frequencyHz(bin) }
                }.disabled(desk.radio.bin(desk.radio.marker, report) == nil)
                Spacer()
                Button(L("Use A–B band")) {
                    if let range = desk.radio.selection(report) {
                        desk.radio.ddc.centerHz = (range.lowerBound + range.upperBound) / 2
                        desk.radio.ddc.bandwidthHz = range.upperBound - range.lowerBound
                    }
                }.disabled(desk.radio.selection(report) == nil)
            }.buttonStyle(.plain).foregroundStyle(DeskColor.accent)
        }
        DeskHint(desk.usesQuadrature ? L("The LO is relative to the input center. Negative offsets select the lower sideband. Mixing and filtering use raw I/Q.")
                 : L("Choose a nonzero IF for real input. Keep bandwidth below the output sample rate to allow a filter transition band."))
    }

    private var analyzer: some View {
        DeskSection(L("Analyzer"), "chart.xyaxis.line") {
            Picker(L("Scale"), selection: $desk.radio.scale) {
                ForEach(RFScale.allCases, id: \.self) { Text(L($0.rawValue)).tag($0) }
            }.pickerStyle(.segmented)
            if let f = desk.centerHz {
                Toggle(L("Tuned frequency · ") + compact(f, "Hz", digits: 9), isOn: $desk.radio.tuned)
            }
            if unit == "V" { field(L("Load impedance"), $desk.radio.rf.impedanceOhms, 50, "Ω", off: L("Unspecified · dBV")) }
            field(L("Target RBW"), $desk.radio.rf.rbwHz, desk.current?.rf?.rbwHz ?? 1000, "Hz", off: L("From FFT"))
            if desk.radio.rf.rbwHz == nil {
                Picker(L("FFT length"), selection: $desk.radio.rf.fftSize) {
                    ForEach(4...18, id: \.self) { n in Text(L("{0} samples", 1 << n)).tag(1 << n) }
                }
            }
            Picker(L("Window"), selection: $desk.radio.rf.window) {
                ForEach(FFTWindow.allCases, id: \.self) { Text($0.windowTitle).tag($0) }
            }
            Picker(L("Overlap"), selection: $desk.radio.rf.overlap) {
                ForEach(Array(Set([0.0, 0.25, 0.5, 0.75, 0.875, desk.radio.rf.overlap])).sorted(), id: \.self) { v in
                    Text(compact(v * 100) + "%").tag(v)
                }
            }
            Toggle(L("Remove DC per segment"), isOn: $desk.radio.rf.removeDC)
            field(L("Reference level"), $desk.radio.referenceDB, 0, "dB")
            Picker(L("Vertical span"), selection: $desk.radio.spanDB) {
                ForEach([20, 40, 60, 80, 100, 120, 160], id: \.self) { n in Text("\(n) dB").tag(Double(n)) }
            }
            integer(L("Peak count"), $desk.radio.rf.peakCount, L("count"))
            field(L("Overload level"), $desk.radio.rf.fullScale, 1, unit, off: L("Unset"))
            if let r = desk.current?.rf {
                read(L("FFT · ENBW"), L("{0} samples · ", r.fftSize) + compact(r.enbwBins) + " bins")
                if let count = r.clippedSamples {
                    read(L("At threshold"), sampleCountText(count), color: count == 0 ? DeskColor.ink : DeskColor.amber)
                }
            }
            DisclosureGroup(L("Waterfall resolution"), isExpanded: $waterfallOptions) {
                VStack(spacing: 11) {
                    integer(L("Time rows"), $desk.radio.rf.waterfallRows, L("rows"))
                    integer(L("Frequency columns"), $desk.radio.rf.waterfallColumns, L("columns"))
                    DeskHint(L("Up to 512 rows by 2,048 columns. Each cell holds the highest bin power. Oldest frames appear at the top."))
                }.padding(.top, 8)
            }
            if let r = desk.current?.rf { notices(r.warnings) }
        }
    }

    private var bands: some View {
        let hz = rate ?? 1
        let center = desk.radio.complex ? 0.0 : hz / 4
        return DeskSection(L("Band power and adjacent channels"), "slider.horizontal.3") {
            DeskHint(L("Frequencies are baseband offsets. Zoom changes the display. Set the measurement band separately."))
            field(L("Start frequency"), $desk.radio.rf.lowHz, desk.radio.complex ? -hz / 2 : 0, "Hz")
            field(L("End frequency"), $desk.radio.rf.highHz, hz / 2, "Hz")
            HStack {
                Button(L("Measure visible band")) {
                    if let range = desk.radio.zoom {
                        desk.radio.rf.lowHz = range.lowerBound
                        desk.radio.rf.highHz = range.upperBound
                    }
                }.disabled(desk.radio.zoom == nil)
                Button(L("Full band")) { desk.radio.rf.lowHz = nil; desk.radio.rf.highHz = nil }
                Spacer()
            }
            number(L("Occupied fraction"), $desk.radio.rf.occupiedPercent, "%")
            Toggle(L("Channel power and ACPR"), isOn: Binding(get: { desk.radio.rf.channelWidthHz != nil }, set: { on in
                desk.radio.rf.channelCenterHz = on ? center : nil
                desk.radio.rf.channelWidthHz = on ? hz / 10 : nil
                desk.radio.rf.channelSpacingHz = nil
            }))
            if desk.radio.rf.channelWidthHz != nil {
                number(L("Center"), Binding(get: { desk.radio.rf.channelCenterHz ?? center },
                                     set: { desk.radio.rf.channelCenterHz = $0 }), "Hz")
                number(L("Bandwidth"), Binding(get: { desk.radio.rf.channelWidthHz ?? hz / 10 },
                                     set: { desk.radio.rf.channelWidthHz = $0 }), "Hz")
                field(L("Center spacing"), $desk.radio.rf.channelSpacingHz, desk.radio.rf.channelWidthHz ?? hz / 10, "Hz",
                      off: L("Same as bandwidth"))
            }
            if let r = desk.current?.rf {
                read(L("In-band RMS"), compact(r.band.rms, r.unit, digits: 6))
                read(L("Occupied bandwidth"), compact(r.occupied?.widthHz, "Hz"))
                if let c = r.channel {
                    read(L("Main channel"), compact(r.level(c.main.power), r.levelUnit))
                    read(L("Lower / main"), compact(c.lowerDBc, "dBc"))
                    read(L("Upper / main"), compact(c.upperDBc, "dBc"))
                }
            }
        }
    }

    private var envelope: some View {
        DeskSection(L("I/Q analysis"), "waveform.path") {
            Toggle(L("Remove I and Q DC"), isOn: $desk.radio.iq.removeDC)
            Toggle(L("Conjugate · invert Q"), isOn: $desk.radio.iq.conjugate)
            number(L("Phase floor"), $desk.radio.iq.phaseFloorDB, "dB")
            DeskHint(L("Relative to the peak envelope. Phase is blank below the floor. Frequency is blank across those samples."))
            if let r = desk.current?.iq {
                read(L("Valid phase"), "\(r.validPhaseCount) / \(r.samplesUsed)")
                read(L("Valid frequency"), "\(r.validFrequencyCount) / \(r.samplesUsed - 1)")
                if r.sampleRateHz != nil {
                    read(L("Min frequency"), compact(r.minimumFrequencyHz, "Hz"))
                    read(L("Max frequency"), compact(r.maximumFrequencyHz, "Hz"))
                    read(L("Frequency σ"), compact(r.frequencyStdHz, "Hz"))
                }
                DeskDivider()
                read(L("I DC"), compact(r.iDC, r.unit, digits: 5))
                read(L("Q DC"), compact(r.qDC, r.unit, digits: 5))
                read(L("I AC RMS"), compact(r.iACRMS, r.unit))
                read(L("Q AC RMS"), compact(r.qACRMS, r.unit))
                read(L("Correlation"), compact(r.correlation))
                read(L("Image rejection estimate"), compact(r.imageRejectionDB, "dB"))
                DeskHint(L("Imbalance uses raw samples and assumes uncorrelated I and Q of equal power. Processing affects this view and sample CSV only."))
                notices(r.warnings)
            }
        }
    }

    @ViewBuilder private var demodulation: some View {
        DeskSection(L("Vector signal analysis · VSA"), "circle.grid.3x3") {
            Picker(L("Modulation"), selection: $desk.radio.vsa.modulation) {
                ForEach(VSAModulation.allCases, id: \.self) { Text($0.title).tag($0) }
            }
            number(L("Symbol rate"), $desk.radio.vsa.symbolRateHz, "Bd")
            if let rate, desk.radio.vsa.symbolRateHz > 0 {
                read(L("Samples per symbol"), compact(rate / desk.radio.vsa.symbolRateHz, "SPS", digits: 6))
            }
            field(L("RRC roll-off"), $desk.radio.vsa.rrcRollOff, 0.35, "α", off: L("No filter"))
            if desk.radio.vsa.rrcRollOff != nil { integer(L("Filter span"), $desk.radio.vsa.rrcSpan, L("symbols")) }
            integer(L("Symbol limit"), $desk.radio.vsa.maxSymbols, L("count"))
            DisclosureGroup(L("Manual sync and gain"), isExpanded: $manual) {
                VStack(spacing: 11) {
                    field(L("Timing offset"), $desk.radio.vsa.timingOffsetSamples, desk.current?.vsa?.timingOffsetSamples ?? 0, L("samples"))
                    field(L("Carrier offset"), $desk.radio.vsa.frequencyOffsetHz, desk.current?.vsa?.frequencyOffsetHz ?? 0, "Hz")
                    field(L("Phase"), $desk.radio.vsa.phaseOffsetDeg, desk.current?.vsa?.phaseOffsetDeg ?? 0, "°")
                    field(L("Gain"), $desk.radio.vsa.gain, desk.current?.vsa?.gain ?? 1, "×")
                    Button(L("Restore auto sync")) {
                        desk.radio.vsa.timingOffsetSamples = nil
                        desk.radio.vsa.frequencyOffsetHz = nil
                        desk.radio.vsa.phaseOffsetDeg = nil
                        desk.radio.vsa.gain = nil
                    }
                }.padding(.top, 8)
            }
        }
        if let v = desk.current?.vsa {
            DeskDivider()
            DeskSection(L("Demodulation"), "scope") {
                if !v.reliable { notices(v.warnings) }
                read(L("Decisions"), L("{0} symbols", v.symbolCount))
                read(L("Coverage"), "\(v.uniqueDecisions) / \(v.settings.modulation.constellation.count)")
                read(L("Timing offset"), compact(v.timingOffsetSamples, L("samples"), digits: 6))
                read(L("Carrier offset"), compact(v.frequencyOffsetHz, "Hz", digits: 7))
                read(L("Phase"), compact(v.phaseOffsetDeg, "°"))
                read(L("Gain"), compact(v.gain))
                read(L("Magnitude error RMS"), compact(v.magnitudeErrorRMSPercent, "%"))
                read(L("Phase error RMS"), compact(v.phaseErrorRMSDeg, "°"))
                read(L("Reference RMS"), compact(v.referenceRMS, digits: 6))
                if v.matchedFilterTaps > 0 { read(L("RRC taps"), String(v.matchedFilterTaps)) }
                DeskHint(L("EVM is normalized to the RMS of the decided symbols. Automatic phase has rotational ambiguity. Decision IDs identify geometric positions only."))
                if v.reliable { notices(v.warnings) }
            }
        }
    }

    private var conversion: some View {
        let fields = desk.frame.metadata.details
        return DeskSection(L("DDC history"), "arrow.triangle.branch") {
            read(L("Center frequency"), compact(desk.centerHz, "Hz", digits: 9))
            read(L("Usable bandwidth"), compact(fields["bandwidthHz"].flatMap(Double.init), "Hz"))
            read(L("Decimation"), "×" + (fields["decimation"] ?? "—"))
            read(L("FIR taps"), fields["filterTaps"] ?? "—")
            if let origin = try? RFOrigin(desk.frame) {
                read(L("Original start"), "\(origin.sourceFirst)")
                read(L("Original stride"), sampleCountText(origin.sourceStride))
            }
            if desk.hasDDC {
                Button(L("Back to DDC input")) { desk.returnToInput() }.disabled(desk.locked)
                if desk.followsDDC {
                    DeskHint(L("Single and Run repeat DDC on each page. History and recordings keep the input. MCP shares the output."))
                }
            }
        }
    }

    @ViewBuilder private func notices(_ values: [String]) -> some View {
        ForEach(values, id: \.self) { text in
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: "info.circle").foregroundStyle(DeskColor.amber)
                DeskHint(text)
            }
        }
    }
}
