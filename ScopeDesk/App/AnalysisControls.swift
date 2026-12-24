import SwiftUI

struct DeskAnalysisControls: View {
    @ObservedObject var desk: DeskModel

    var body: some View {
        Group {
            if desk.plot.radio {
                RadioControls(desk: desk)
                DeskDivider()
            } else if desk.plot == .audio {
                AudioControls(desk: desk)
                DeskDivider()
            } else if desk.plot.meter {
                MeterControls(desk: desk)
                DeskDivider()
            } else if desk.plot.signal {
                DeskSignalControls(desk: desk)
                DeskDivider()
            } else if desk.plot == .time, let previous = desk.signalReturn, previous.id == desk.page.id,
                       previous.channel == desk.primary, previous.viewport.bounds == desk.timeBounds {
                Button { desk.restoreSignalView() } label: {
                    Label(L("Back to {0}", previous.plot.label), systemImage: "arrow.uturn.backward")
                }.controlSize(.regular)
                DeskDivider()
            }
            DeskSection(L("Analysis range"), "scope") {
                Picker(L("Primary"), selection: Binding(get: { desk.primary }, set: desk.select)) {
                    ForEach(desk.channels, id: \.self) { Text(desk.inputLabel($0,detailed:true)).tag($0) }
                }
                if desk.channels.count > 1 {
                    Picker(L("Secondary"), selection: $desk.secondary) {
                        ForEach(desk.channels.filter { $0 != desk.primary }, id: \.self) { Text(desk.inputLabel($0,detailed:true)).tag($0) }
                    }
                }
                if desk.plot == .xy {
                    Toggle(L("Lissajous density"), isOn: Binding(get: { desk.xyDensity || desk.gateRange.count > 32_768 },
                                                       set: { desk.xyDensity = $0 }))
                        .disabled(desk.gateRange.count > 32_768)
                    if let xy = desk.current?.phase {
                        row(L("Zero-lag correlation"), compact(xy.correlation))
                        row(L("Y phase relative to X"), compact(xy.phaseDegrees, "°", digits: 5))
                        if let quality = xy.phaseFitR2 { row(L("Sine fit R²"), compact(quality, digits: 6)) }
                        row(L("Peak bin count"), String(xy.maxDensity))
                    }
                    DeskHint(L("X uses the primary channel and Y the secondary. Positive phase means Y leads. Phase requires a reliable same-frequency sine fit. Above 32,768 samples the entire range is shown as a density plot."))
                } else if desk.plot == .spectrum {
                    Picker(L("Window"), selection: $desk.window) {
                        ForEach(FFTWindow.allCases, id: \.self) { Text($0.windowTitle).tag($0) }
                    }
                    if desk.analysisSamples==nil {
                        Picker(L("FFT limit"), selection: $desk.fftLimit) {
                            ForEach([1024, 4096, 16384, 65536, 262144, 1048576], id: \.self) { Text(String($0)).tag($0) }
                        }
                    } else if let spectrum=desk.current?.spectrum {
                        row("FFT",sampleCountText(spectrum.sampleCount))
                    }
                    Toggle(L("Remove DC"), isOn: $desk.removeDC)
                    Toggle(L("Log amplitude (dB)"), isOn: $desk.logarithmic)
                    if let spec = desk.current?.spectrum {
                        row(L("Noise bandwidth"), compact(spec.binHz * spec.noiseBandwidthBins, "Hz"))
                        if let band = desk.current?.band {
                            row(L("Band RMS"), compact(band.rms, desk.page.unit(desk.primary)))
                            row(L("Strongest bin"), compact(band.peak?.frequencyHz, "Hz", digits: 6))
                        } else if desk.frequencyRange != nil {
                            DeskHint(L("No bins in the selection at this resolution. Showing the full spectrum."))
                        }
                    }
                    DeskHint(L("Drag horizontally on the spectrum to zoom and measure a band."))
                } else if desk.plot == .histogram {
                    Picker(L("Bins"), selection: $desk.bins) {
                        ForEach([16, 32, 64, 128, 256, 512], id: \.self) { Text(String($0)).tag($0) }
                    }
                }
                if desk.channels.count > 1 {
                    Toggle(L("Correlation and delay"), isOn: $desk.compare)
                    if desk.compare {
                        if desk.page.unit(desk.primary) != desk.page.unit(desk.secondary) {
                            DeskHint(L("Choose two channels with matching units."))
                        } else {
                            integer(L("Max lag"), $desk.maxLag)
                            if let item = desk.current?.comparison {
                                row(L("Correlation"), compact(item.correlation))
                                row(L("Best correlation"), compact(item.bestCorrelation))
                                row(L("Lag"), item.lagSamples.map { desk.duration($0) } ?? "—")
                                row(L("Difference RMS"), compact(item.rmsDifference, desk.page.unit(desk.primary)))
                                DeskHint(L("Positive lag means the secondary channel trails the primary."))
                            }
                        }
                    }
                }
            }
            DeskDivider()
            reference
            DeskDivider()
            if !desk.frame.channels.contains("M") {
                math
                DeskDivider()
            }
            if !desk.plot.signal && !desk.plot.meter && !desk.plot.radio && desk.plot != .audio, let m = desk.stats[desk.primary] {
                DeskSection(L("Details · ") + desk.inputLabel(desk.primary), "ruler") {
                    row(L("AC RMS"), compact(m.acRMS, desk.page.unit(desk.primary)))
                    row(L("Crest factor"), compact(m.crestFactor))
                    row(L("Rising / falling edges"), "\(m.risingEdges) / \(m.fallingEdges)")
                    if desk.frame.intervalS != nil {
                        row(L("Period"), compact(m.periodS, "s"))
                        row(L("RMS period jitter"), compact(m.jitterRmsS, "s"))
                        row(L("Rise time 10–90%"), compact(m.riseTimeS, "s"))
                        row(L("Fall time 90–10%"), compact(m.fallTimeS, "s"))
                        row(L("Positive width"), compact(m.positiveWidthS, "s"))
                        row(L("Negative width"), compact(m.negativeWidthS, "s"))
                        row(L("Area"), compact(m.area, desk.page.unit(desk.primary) + "·s"))
                    }
                }
            }
            if let error = desk.analysisError {
                Text(error).foregroundStyle(DeskColor.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(DeskColor.muted)
            Spacer()
            Text(value).font(mono(11))
        }
    }

    private var reference: some View {
        DeskSection(L("Reference waveform"), "pin") {
            HStack {
                Button(L("Pin full page of {0}", desk.inputLabel(desk.primary))) { desk.pinReference() }.disabled(desk.locked)
                if desk.reference != nil {
                    Button(L("Clear")) { desk.clearReference() }.disabled(desk.busy)
                }
            }.controlSize(.regular)
            if let ref = desk.reference {
                Text("REF  " + desk.inputLabel(ref.name,source:ref.frame) + "  ·  " + ref.frame.displaySource).lineLimit(2)
                    .font(mono(11)).truncationMode(.middle)
                Toggle(L("Overlay and compare in Time"), isOn: $desk.showReference)
                if desk.activeReference != nil {
                    integer(L("Max lag"), $desk.referenceLag)
                    if let item = desk.current?.referenceComparison {
                        row(L("Difference RMS"), compact(item.rmsDifference, ref.frame.unit))
                        row(L("Correlation"), compact(item.correlation))
                        if desk.referenceLag > 0 {
                            row(L("Best correlation"), compact(item.bestCorrelation))
                            row(L("Reference lag"), item.lagSamples.map { desk.duration($0) } ?? "—")
                        }
                    }
                    if !desk.frame.channels.contains("M") && desk.primary != "M" {
                        Button(L("Page difference M = {0} − REF", desk.inputLabel(desk.primary))) { desk.subtractReference() }.disabled(desk.locked)
                    }
                    DeskHint(L("The dashed trace aligns with the primary by page index. Comparison uses the measurement range. The difference channel covers the full page."))
                } else if desk.showReference {
                    DeskHint(L("Reference retained. Select a primary with matching length, units and sample interval."))
                }
            } else {
                DeskHint(L("Pin a reference to compare against another file or a new capture."))
            }
        }
    }

    private var math: some View {
        DeskSection(L("Math channel M"), "function") {
            Picker(L("Operation"), selection: $desk.formula.operation) {
                ForEach(TraceMath.allCases, id: \.self) { op in
                    Text(op.label).tag(op).disabled(op.needsClock && desk.frame.intervalS == nil)
                }
            }
            Picker(L("Input X"), selection: $desk.formula.primary) {
                ForEach(desk.frame.channels, id: \.self) { Text(desk.inputLabel($0,detailed:true)).tag($0) }
            }
            if desk.formula.operation.needsSecond {
                Picker(L("Input Y"), selection: $desk.formula.secondary) {
                    ForEach(desk.frame.channels, id: \.self) { Text(desk.inputLabel($0,detailed:true)).tag($0) }
                }
            }
            if desk.formula.operation == .movingAverage { integer(L("Window width"), $desk.formula.width) }
            if [.lowPass, .highPass].contains(desk.formula.operation) {
                number(L("Cutoff"), $desk.formula.cutoffHz, "Hz")
            }
            HStack {
                Button(desk.appliedMath == nil ? L("Add channel") : L("Update channel")) { desk.apply(desk.formula) }
                    .disabled(desk.formula.operation.needsClock && desk.frame.intervalS == nil)
                Button(L("Remove")) { desk.apply(nil) }.disabled(desk.appliedMath == nil)
            }.controlSize(.regular)
            if let active = desk.appliedMath {
                Text("M  ·  " + active.operation.label + "   " + active.primary +
                     (active.operation.needsSecond ? (active.reference == nil ? " / " : " / REF ") + active.secondary : ""))
                    .foregroundStyle(DeskColor.trace("M"))
            }
            DeskHint(L("Compute the whole page, then measure the selected range. Filters and integrators restart on each page."))
        }.disabled(desk.locked)
    }
}
