import SwiftUI

/// Preview the board-specific DAC calculations without access to a driver
/// connection. The parent obtains one immutable profile per ready digitizer.
struct SD200AnalogControls: View {
    let profiles: [TomicProfile]
    @State private var pathIndex = 0
    @State private var drafts = TomicDrafts()
    @State private var expanded = false

    private var slot: Int { pathIndex / 2 }
    private var input: Int { pathIndex % 2 }
    private var selected: Binding<TomicProfile.Choice> {
        guard profiles.indices.contains(slot) else { return .constant(.init(input:input)) }
        // Capture both coordinates so an edit finishing on focus change
        // cannot leak into another board's controls.
        let profile = profiles[slot], channel = input
        return Binding(get: { drafts[profile,channel] }, set: { drafts[profile,channel]=$0 })
    }
    private var choice: TomicProfile.Choice { selected.wrappedValue }

    private func routing(_ profile:TomicProfile) -> Binding<TomicRouting> {
        Binding(get:{ drafts[route:profile] },set:{ drafts[route:profile]=$0 })
    }

    private func trigger(_ profile:TomicProfile) -> Binding<TomicProfile.Choice> {
        let channel=drafts[route:profile].source
        return Binding(get:{ drafts[profile,channel] },set:{ drafts[profile,channel]=$0 })
    }

    var body: some View {
        DisclosureGroup(L("View calibration and preview settings"), isExpanded:$expanded) {
            VStack(alignment:.leading, spacing:8) {
                DeskHint(L("Preview controls only. Select the acquisition method below to apply settings."))
                Picker(L("Input path"), selection:$pathIndex) {
                    ForEach(0..<(profiles.count*2), id:\.self) { n in
                        Text(profiles[n/2].card + String(n%2)).tag(n)
                    }
                }.pickerStyle(.segmented)
                if profiles.indices.contains(slot) {
                    let profile = profiles[slot]
                    let route=drafts[route:profile]
                    front.id(pathIndex)
                    edge(profile).id(profile.registryID+String(route.source))
                    DeskDivider()
                    if choice.sharedACRow {
                        DeskHint(L("High-impedance AC shares the DC calibration row. AC response is unverified."))
                    }
                    SD200TableScreening(profile:profile).id(profile.card+profile.registryID+profile.sha256)
                    joint(profile)
                    if let plan=drafts.routed(profile) {
                        let path=input==0 ? plan.path.0:plan.path.1
                        health(Int(path.issues),isSource:input==route.source)
                        results(path.numeric,isSource:input==route.source)
                        if input != route.source {
                            let source=route.source==0 ? plan.path.0:plan.path.1
                            Text(L("Comparator · {0}",profile.card+String(route.source))).font(.caption.bold())
                            if source.numeric.status==PXIeTomicOK { thresholds(source.numeric) }
                            else { DeskHint(L("Review the edge source range and level.")) }
                        }
                    }
                    if let cap = choice.compensation(profile) {
                        LabeledContent(L("Compensation · preview"), value:L("{0} V key · DAC {1}",
                            number(Double(cap.keyMV)/1000), String(cap.code)))
                            .font(.caption.monospacedDigit())
                    } else {
                        DeskHint(L("Compensation data unavailable."))
                    }
                    if let tdc=profile.tdc {
                        LabeledContent(L("TDC calibration"),value:L("{0}…{1} codes",tdc.lowerBound,tdc.upperBound))
                            .font(.caption.monospacedDigit())
                    } else {
                        DeskHint(L("Invalid TDC limits. Edge DMA is unavailable for this card."))
                    }
                    SD200ClockTable(profiles:profiles,saved:false)
                    trims(profile)
                    banks(profile)
                    Text(L("Table · {0}", String(profile.sha256.prefix(12))))
                        .font(mono(10)).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }.padding(.vertical,6)
        }
    }

    @ViewBuilder private func joint(_ profile: TomicProfile) -> some View {
        let peer = drafts[profile,1-input]
        let peerName = profile.card + String(peer.input)
        let route=drafts[route:profile]
        let settings=drafts.routed(profile)
        let term = peer.ohm==50 ? "50 Ω":"1 MΩ"
        let coupling = peer.ac ? L("AC · DC blocked"):L("DC")
        let span = number(Double(peer.rangeMV)/1000)
        VStack(alignment:.leading, spacing:4) {
            if route.triggerOnly {
                DeskHint(L("{0} remains active as the trigger source even when its waveform is excluded.",
                           profile.card+String(route.source)))
            }
            if !route.dualPath {
                DeskHint(L("This selection uses one analog path. The two-input calibration preview requires both paths."))
            }
            LabeledContent(peerName, value:L("{0} · {1} · {2} Vpp",term,coupling,span))
            if let settings, settings.ready==1 {
                LabeledContent(L("Relay waits · two inputs"),
                               value:L("{0} ms",number(Double(settings.relayTimeUS)/1000)))
                DeskHint(L("Both paths pass the preview checks. The wait excludes ADC adjustment and trigger setup."))
                comparison(profile)
            } else if let settings {
                let other = input==0 ? settings.path.1:settings.path.0
                if other.issues != 0 || other.numeric.status != PXIeTomicOK {
                    DeskHint(L("Review {0} before combining these settings.",peerName))
                } else {
                    DeskHint(L("Review the selected input or edge before combining these settings."))
                }
            }
        }.font(.caption.monospacedDigit())
    }

    @ViewBuilder private func comparison(_ profile:TomicProfile) -> some View {
        if let change=drafts.comparison(profile) {
            VStack(alignment:.leading,spacing:5) {
                Text(L("Compared with pinned preview · {0}",profile.card)).font(.caption.bold())
                Text(L("{0} serial commands · {1} ms wait",
                       String(change.serialCount),number(Double(change.delayUS)/1000)))
                if change.deferredMask != 0 {
                    let paths=(0...1).compactMap { i in
                        change.deferredMask & (1<<i) != 0 ? profile.card+String(i):nil
                    }.joined(separator:" / ")
                    Text(L("Filter pending · {0}",paths)).foregroundStyle(DeskColor.amber)
                    DeskHint(L("The simulation changed the filter setting without sending it to the relay."))
                }
                if change.source != 0 || change.direction != 0 || change.levels != 0 {
                    Text(L("The comparator would be reprogrammed."))
                }
                DeskHint(L("Simulated changes between drafts. No settings were sent."))
                HStack {
                    Button(L("Replace pin")) { _=drafts.pin(profile) }
                    Button(L("Clear pin")) { drafts.unpin(profile) }
                }.buttonStyle(.bordered).controlSize(.small)
            }
        } else {
            Button(L("Pin preview to compare edits")) { _=drafts.pin(profile) }
                .buttonStyle(.bordered).controlSize(.small)
        }
    }

    static func issues(_ mask: Int) -> [String] {
        var messages=[String]()
        if mask & Int(PXIeHealthSelection) != 0 { messages.append(L("This input setting has no calibration key.")) }
        if mask & Int(PXIeHealthRange) != 0 { messages.append(L("The stored span falls outside 100–150% of the selected range.")) }
        if mask & Int(PXIeHealthResidual) != 0 { messages.append(L("The residual offset is invalid or exceeds 10% of the stored span.")) }
        if mask & Int(PXIeHealthFrontGuard) != 0 { messages.append(L("The front-end values exceed the preview limits.")) }
        if mask & Int(PXIeHealthCenter) != 0 { messages.append(L("The offset DAC cannot represent a zero center.")) }
        if mask & Int(PXIeHealthLowSlope) != 0 { messages.append(L("Low comparator slope outside 1…2640.")) }
        if mask & Int(PXIeHealthLowMid) != 0 { messages.append(L("Low comparator midpoint outside the corrected range.")) }
        if mask & Int(PXIeHealthLowGuard) != 0 { messages.append(L("Low comparator exceeds the preview limits.")) }
        if mask & Int(PXIeHealthHighSlope) != 0 { messages.append(L("High comparator slope outside 1…2640.")) }
        if mask & Int(PXIeHealthHighMid) != 0 { messages.append(L("High comparator midpoint outside the corrected range.")) }
        if mask & Int(PXIeHealthHighGuard) != 0 { messages.append(L("High comparator exceeds the preview limits.")) }
        if mask & Int(PXIeHealthTDC) != 0 { messages.append(L("The fine timing interval is missing or invalid.")) }
        if mask & Int(PXIeHealthEndpoints) != 0 { messages.append(L("The TDC interval extends outside 60…200.")) }
        if mask & Int(PXIeHealthTrim) != 0 { messages.append(L("One or both ADCs have invalid trim data.")) }
        if mask & Int(PXIeHealthCaps) != 0 { messages.append(L("Invalid compensation word for this range.")) }
        if mask & Int(PXIeHealthDelay) != 0 { messages.append(L("The selected edge has a non-finite delay.")) }
        return messages
    }

    @ViewBuilder private func health(_ mask: Int, isSource:Bool) -> some View {
        if mask==0 {
            DeskHint(L("Selected calibration values are within the screening limits."))
        } else {
            let alerts=Self.issues(mask)
            Label(L("Review calibration values · {0}", alerts.count),systemImage:"exclamationmark.triangle")
                .font(.caption.bold()).foregroundStyle(.orange)
            ForEach(alerts,id:\.self) { text in
                Text(text).font(.caption).fixedSize(horizontal:false,vertical:true)
            }
        }
        if isSource { DeskHint(L("Checks cover this input, range and edge. Measurement accuracy is unverified.")) }
        else { DeskHint(L("These checks cover the selected front end. The trigger uses the other input.")) }
    }

    private func trims(_ profile: TomicProfile) -> some View {
        DisclosureGroup(L("ADC calibration words")) {
            VStack(alignment:.leading, spacing:5) {
                Text(L("Mode 4 · offset · gain · phase")).font(.caption).foregroundStyle(.secondary)
                ForEach(0..<2,id:\.self) { j in
                    let adc=choice.input*2+j
                    if let word=profile.converter(adc) {
                        LabeledContent(L("ADC {0}",adc), value:L("{0} · {1} · {2}",
                            String(word.offset),String(word.gain),String(word.phase)))
                            .font(.caption.monospacedDigit())
                    } else {
                        Text(L("ADC {0} · invalid code",adc)).font(.caption)
                    }
                }
                DeskHint(L("ADC numbers do not identify DMA columns."))
            }.textSelection(.enabled)
        }
    }

    @ViewBuilder private func banks(_ profile: TomicProfile) -> some View {
        DisclosureGroup(L("Compare ADC calibration tables")) {
            VStack(alignment:.leading, spacing:5) {
                DeskHint(L("Selected input and range at zero offset. Mode 4 is used for acquisition. Mode 0 is read-only."))
                if let rows = TomicBankComparison(profile,choice) {
                    Grid(alignment:.trailing, horizontalSpacing:10, verticalSpacing:5) {
                        GridRow {
                            Text(verbatim:profile.card+String(choice.input))
                            Text(L("Mode 4"))
                            Text(L("Mode 0"))
                        }.fontWeight(.semibold)
                        GridRow {
                            Text(L("Zero DAC"))
                            Text(verbatim:String(rows.paired.centerDAC))
                            Text(verbatim:String(rows.single.centerDAC))
                        }
                        GridRow {
                            Text(L("Span · mV"))
                            Text(verbatim:number(rows.paired.spanV*1000))
                            Text(verbatim:number(rows.single.spanV*1000))
                        }
                        GridRow {
                            Text(L("Baseline · mV"))
                            Text(verbatim:number(rows.paired.baselineV*1000))
                            Text(verbatim:number(rows.single.baselineV*1000))
                        }
                    }.font(.caption.monospacedDigit())
                    let adc=rows.single.primary
                    LabeledContent(L("Mode 0 · ADC {0}",adc.adc),
                                   value:L("{0} · {1} · {2}",String(adc.offset),String(adc.gain),String(adc.phase)))
                        .font(.caption.monospacedDigit())
                    DeskHint(L("Mode 0 minus mode 4 at zero offset · {0} DAC codes",String(rows.centerDelta)))
                } else {
                    DeskHint(L("Calibration comparison unavailable for this input and range."))
                }
            }.textSelection(.enabled)
        }
    }

    private func number(_ value: Double) -> String {
        value.formatted(.number.grouping(.never).precision(.significantDigits(1...7)))
    }

    @ViewBuilder private var front: some View {
        Picker(L("Termination"), selection: Binding(get: { choice.ohm }, set: { selected.wrappedValue.selectImpedance($0) })) {
            Text(verbatim:"1 MΩ").tag(1_000_000)
            Text(verbatim:"50 Ω").tag(50)
        }.pickerStyle(.segmented)
        Picker(L("Input coupling"), selection:selected.ac) {
            Text(L("DC")).tag(false)
            Text(L("AC · DC blocked")).tag(true)
        }.pickerStyle(.segmented)
        Picker(L("Full input span"), selection:selected.rangeMV) {
            ForEach(choice.ranges, id:\.self) { mv in
                Text(L("{0} Vpp",number(Double(mv)/1000))).tag(mv)
            }
        }
        Picker(L("Bandwidth"), selection:selected.bandMHz) {
            Text(L("Full · {0} MHz",choice.ohm == 50 ? 500 : 300)).tag(0)
            Text(verbatim:"20 MHz").tag(20)
            Text(verbatim:"175 MHz").tag(175)
        }
        field(L("Offset · V"),selected.offsetV)
    }

    @ViewBuilder private func edge(_ profile:TomicProfile) -> some View {
        let setting=routing(profile), source=trigger(profile)
        Picker(L("Record waveforms · preview"),selection:setting.recorded) {
            Text(profile.card+"0").tag(1)
            Text(profile.card+"1").tag(2)
            Text(L("Both inputs")).tag(3)
        }.pickerStyle(.segmented)
        Picker(L("Edge source · preview"),selection:setting.source) {
            Text(profile.card+"0").tag(0)
            Text(profile.card+"1").tag(1)
        }.pickerStyle(.segmented)
        Picker(L("Analog edge"), selection:source.rising) {
            Text(L("Rising")).tag(true)
            Text(L("Falling")).tag(false)
        }.pickerStyle(.segmented)
        field(L("Level · V"),source.levelV)
        let edge=source.wrappedValue
        SD200FilterComparison(input:edge,profile:profile)
        SD200DelayHint(value:profile.timing(input:edge.input,rising:edge.rising,divisor:1),divisor:1)
    }

    private func field(_ label: String, _ value: Binding<Double>) -> some View {
        LabeledContent(label) {
            TextField(label, value:value, format:.number.grouping(.never).precision(.significantDigits(1...10)))
                .labelsHidden().multilineTextAlignment(.trailing).frame(width:100)
        }
    }

    @ViewBuilder private func thresholds(_ result: PXIeTomicPlan) -> some View {
        Group {
            LabeledContent(L("Low threshold"),value:L("{0} V · DAC {1}",number(result.lowV),String(result.lowDAC)))
            LabeledContent(L("High threshold"),value:L("{0} V · DAC {1}",number(result.highV),String(result.highDAC)))
        }.font(.caption.monospacedDigit())
    }

    @ViewBuilder private func results(_ result: PXIeTomicPlan, isSource:Bool) -> some View {
        switch Int(result.status) {
        case PXIeTomicOK:
            Group {
                LabeledContent(L("Estimated span"),value:L("{0} Vpp",number(result.actualRange)))
                LabeledContent(L("Estimated center"),value:number(result.actualOffset) + " V")
                if let scale = TomicPreviewScale(result),
                   let low = scale.volts(code:-512), let high = scale.volts(code:511) {
                    LabeledContent(L("Estimated step"), value:L("{0} mV/code",number(1000*scale.voltsPerCode)))
                    LabeledContent(L("Codes −512 … 511"), value:L("{0} … {1} V",number(low),number(high)))
                }
                LabeledContent(L("Offset DAC"),value:String(result.offsetDAC))
                if isSource { thresholds(result) }
            }.font(.caption.monospacedDigit())
        case PXIeTomicOffsetLimit:
            DeskHint(L("Keep the offset within ±{0} V and within the DAC limits.",number(choice.maxOffsetV)))
        case PXIeTomicLevelLimit:
            DeskHint(L("The edge level must be inside the selected span."))
        default:
            DeskHint(L("No usable calibration coefficients for this combination."))
        }
    }
}

/// Table-derived delay is never applied to the hardware or to a frame.
struct SD200DelayHint: View {
    let value: PXIeTomicTiming?
    let divisor: Int
    var body: some View {
        if let value {
            let ns=(value.seconds*1e9).formatted(.number.precision(.significantDigits(1...6)))
            VStack(alignment:.leading,spacing:3) {
                Text(L("Edge delay · {0} ns in table",ns))
                Text(L("Nominal ÷{0} · {1} clocks · {2} samples",divisor,
                       String(value.clocks),String(value.samples)))
                DeskHint(L("Shown for reference. The time axis is unchanged."))
            }.font(.caption.monospacedDigit())
        } else {
            DeskHint(L("No usable delay for this edge."))
        }
    }
}

/// Build one summary per selected card, independent of the editable draft.
private struct SD200TableScreening: View {
    let profile: TomicProfile
    @State private var scan: TomicScreening?

    var body: some View {
        Group {
            if let scan {
                DisclosureGroup(L("Table · {0} of {1} choices passed",scan.usable,scan.checked)) {
                    VStack(alignment:.leading,spacing:5) {
                        DeskHint(L("Both inputs at zero offset and level. A shared calibration row may serve several choices."))
                        ForEach(scan.directions.indices,id:\.self) { index in
                            let row=scan.directions[index]
                            let name=scan.card+String(row.input)+(row.rising ? " ↑":" ↓")
                            LabeledContent(name,value:L("{0} of {1}",row.usable,row.checked))
                                .font(.caption.monospacedDigit())
                            if let item=row.firstWarning {
                                let z=item.ohm==50 ? "50 Ω":"1 MΩ"
                                let ac=item.ac ? L("AC · DC blocked"):L("DC")
                                let filter=item.bandMHz==0 ? L("Full bandwidth"):L("{0} MHz",item.bandMHz)
                                Text(L("First warning · {0} · {1} · {2} mVpp · {3}",z,ac,item.rangeMV,filter))
                                    .font(.caption).foregroundStyle(.orange)
                                    .fixedSize(horizontal:false,vertical:true)
                            }
                        }
                        DeskHint(L("These are table checks. No relay or trigger setting has been applied."))
                    }.padding(.vertical,4)
                }.font(.caption)
            } else {
                Text(L("Checking the calibration table…")).font(.caption)
            }
        }.task { scan=TomicScreening(profile) }
    }
}

struct SD200FIFOColumns: View {
    let detail:FrontDiagnostics
    let saved:Bool
    private func code(_ value:Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }
    var body:some View {
        DisclosureGroup(saved ? L("Recorded front end · {0}",detail.card) : L("Seven frames by FIFO column")) {
            VStack(alignment:.leading,spacing:6) {
                if saved {
                    Text(L("Calibration table · {0}",String(detail.tableSHA256.prefix(12))))
                    DeskHint(L("These seven frames precede the acquisition. The recording can use different offsets and termination."))
                }
                ForEach(detail.channels,id:\.input) { path in
                    Text(L("{0} · offset DAC {1} · threshold DAC {2} / {3}",
                           detail.card+String(path.input),path.offsetDAC.map(String.init).joined(separator:" → "),
                           String(path.lowDAC),String(path.highDAC)))
                }
                ForEach(detail.columns,id:\.column) { col in
                    Divider()
                    let label=col.input.map{detail.card+String($0)} ?? L("Unassigned")
                    Text(L("FIFO {0} · {1} · drift {2} codes",
                           String(col.column),label,code(col.driftCodes))).fontWeight(.medium)
                    Text(L("Center means · {0} → {1} → {2} codes",
                           code(col.frames[0].mean),code(col.frames[3].mean),code(col.frames[6].mean)))
                    Text(L("Largest center AC RMS · {0} codes",code(col.maxBaselineACRMS)))
                    if let residual=col.errorCodes,let other=col.otherPeakCodes,let input=col.input {
                        Text(L("Step {0} · measured minus table {1} codes",
                               code(col.responseCodes[input]),code(residual)))
                        Text(L("Other input switched · largest change {0} codes",code(other)))
                    }
                }
                DeskHint(L("24 samples per frame and column. FIFO order applies only to this check."))
            }.font(.caption).textSelection(.enabled)
        }
    }
}

struct SD200TrialSummary: View {
    let report: AnalogReport
    let profile: TomicProfile?
    private func code(_ value:Double) -> String {
        value.formatted(.number.precision(.fractionLength(2)))
    }
    var body: some View {
        VStack(alignment:.leading, spacing:4) {
            if report.test == .front {
                Text(L("Front end {0} · seven frames verified",report.card))
                    .foregroundStyle(DeskColor.accent)
                if let profile, let readings=report.frontResponse(profile) {
                    ForEach(readings,id:\.input) { row in
                        if let setting=report.preset,setting.split {
                            Text(L("{0} · 1 MΩ DC · {1} Vpp · {2} MHz",row.card+String(row.input),
                                   TomicProfile.spanV(setting.range(row.input)),setting.band(row.input)))
                        }
                        let list=row.columns.map(String.init).joined(separator:", ")
                        Text(L("{0} · FIFO {1} · Δ {2} codes",row.card+String(row.input),list,code(row.measuredStep)))
                        Text(L("Table Δ {0} · measured minus table {1} codes",
                               code(row.predictedStep),code(row.measuredStep-row.predictedStep)))
                        Text(L("Baseline {0} → {1} codes",code(row.initial),code(row.returned)))
                            .foregroundStyle(.secondary)
                    }
                    if let detail=FrontDiagnostics(report,profile:profile) {
                        SD200FIFOColumns(detail:detail,saved:false)
                    }
                    DeskHint(L("Open inputs. Baselines are uncorrected. The internal step checks the response in raw codes."))
                } else {
                    DeskHint(L("Preview this card’s table to compare the measured step with the prediction."))
                }
            } else {
                Text(report.fullChoice?.description(report.card) ??
                     (report.card == "A" ? L("A0 · rising edge verified internally") : L("B1 · falling edge verified internally")))
                    .foregroundStyle(DeskColor.accent)
                let t = report.trace
                if report.checkpointCount>0 && t.count == 4*report.checkpointCount+5 {
                    let sequence = (0..<report.checkpointCount).map { String(t[4*$0+3]) }.joined(separator:" → ")
                    Text(L("Completed records · {0}",sequence))
                    Text(L("No software reference pulse"))
                }
            }
            SD200Compensation(report:report)
            Text(L("Front-end reset commands completed")).foregroundStyle(.secondary)
        }.font(.caption.monospacedDigit()).textSelection(.enabled)
    }
}

struct SD200Compensation: View {
    let report:AnalogReport
    var body: some View {
        if let codes=report.compensationCodes, codes.count==2, let span=report.rangeMV {
            let title=report.preset?.split==true ? L("Input compensation · separate ranges") :
                L("Input compensation · 1 MΩ, {0} Vpp",TomicProfile.spanV(span))
            DisclosureGroup(title) {
                Text(L("Compensation DAC · CH0 {0} · CH1 {1}",codes[0],codes[1]))
                    .font(mono(11)).textSelection(.enabled)
                DeskHint(L("Requested codes from this card’s table. The DAC has no verified readback."))
            }
        }
    }
}

/// Read-only oscillator coefficients. These don't affect waveform timestamps.
struct SD200ClockTable: View {
    let profiles: [TomicProfile]
    let saved: Bool

    var body: some View {
        if !profiles.isEmpty {
            DisclosureGroup(saved ? L("Recorded clock phase tables"):L("Clock phase tables")) {
                VStack(alignment:.leading,spacing:6) {
                    ForEach(profiles.indices,id:\.self) { i in
                        let profile=profiles[i]
                        Text(L("{0} · table {1}",profile.card,String(profile.sha256.prefix(12))))
                            .font(.caption.monospaced().weight(.semibold))
                        if let phase=profile.clockPhase {
                            LabeledContent(L("VCXO phase DAC zero"),value:String(phase.zero))
                            LabeledContent(L("Table step per code"),
                                value:L("{0} fs",(Double(phase.stepAS)/1000).formatted(.number.precision(.fractionLength(3)))))
                        } else {
                            DeskHint(L("No usable phase calibration in this table."))
                        }
                    }
                    DeskHint(L("Table values only. No phase adjustment was applied. Timing accuracy and the offset between cards remain unverified."))
                }
                .font(.caption.monospacedDigit()).textSelection(.enabled)
            }
        }
    }
}
