#if PXIE_NATIVE_DESK
import SwiftUI

struct DeskClockButton:View {
    @ObservedObject var desk:DeskModel
    var compact=false
    var body:some View {
        Button(action:desk.presentClock) {
            Label(compact ? L("Clock sync"):L("A + B · clock sync"),systemImage:"clock.arrow.2.circlepath")
                .font(.system(size:12,weight:.medium))
                .padding(.horizontal,10).frame(maxWidth:compact ? nil:.infinity,minHeight:29)
                .foregroundStyle(DeskColor.accent)
                .background(DeskColor.accent.opacity(0.09),in:RoundedRectangle(cornerRadius:6))
        }.buttonStyle(.plain).disabled(desk.locked || desk.readingTables)
            .accessibilityIdentifier("desk.openClock")
    }
}

/// The displayed phase is the measured pilot skew before software
/// interpolation. A verified phase never implies an absolute cable delay.
struct DeskClockPanel:View {
    @ObservedObject var desk:DeskModel
    @State private var declaration="measure"
    @State private var selectPulse=false
    @State private var submittedPulse=false
    @State private var submitted:Int?
    @State private var submittedMHz:Int?
    private var bandwidth:Int? {
        if desk.locked {return submittedMHz ?? note?.bandwidthMHz}
        return desk.hardware.flatMap { JointSeriesPass.clockFront($0.cards.map(\.probe))?.bandMHz } ?? note?.bandwidthMHz
    }
    private var note:DeskProbeChain.Note? {desk.clockNote}
    private var proof:DeskClockEvidence? {note?.oscillator}
    private var next:Int? {desk.clockPending}
    private var step:Int {desk.locked ? submitted ?? 0:next ?? 0}
    private var pulseHistory:Bool {
        note?.pfiOutputRequested==true || rows.first?.hz==PulsePilot.hz
    }
    private var allowPulse:Bool {bandwidth==300 && (desk.clockTarget?.version ?? 0)>=304}
    private func label(_ n:Int)->String? {
        if n>=5 {return declaration}
        let selected=n==1 ? selectPulse && allowPulse:note?.pfiOutputRequested==true
        return selected ? DeskClockEvidence.pulses[n-1]:nil
    }
    private var gate:Bool {
        if desk.locked {return submittedPulse}
        return next.flatMap(label).map(DeskClockEvidence.isPulse) ?? false
    }
    private var showsProbes:Bool {step>1 || (step==0 && (note?.round ?? 0)>1)}
    private var rows:[ClockDeskew.Measurement] {proof?.observations ?? []}
    private var steps:[String] {
        [L("Open inputs"),L("Common point"),L("Check response"),L("Verify phase"),L("Measure")]
    }
    private var instruction:String {
        if gate {
            switch step {
            case 1:return L("Leave all cables disconnected, including PFI 1. Check for pickup with the output gated and load both phase zeros.")
            case 2:return L("Two 10× probes on A0 and B1. Connect grounds to the same A PFI 1 shield, then both tips to its signal using a probe adapter. Leave all other ports open. B gets a 100 ps test step.")
            case 5...7:return L("Keep both tips and grounds on A PFI 1. The check uses the saved correction.")
            default:break
            }
        } else if pulseHistory && step>=5 {
            return L("PFI 1 will stay off. Keep A1 and B0 open. After changing the probe connections you cannot resume PFI 1 on this binding.")
        }
        switch step {
        case 1:return L("Disconnect all external leads. Both modules will capture a baseline and load their own phase zero.")
        case 2:return L("Use two 10× probes on the same 100 MHz reference point. Connect them to A0 and B1. Keep A1 and B0 open. B will receive a 100 ps test step.")
        case 3:return L("Keep both probes in place. Measure the direction of the test step and compensate the fractional sample delay on B.")
        case 4:return L("Keep the same connections. Four independent segments check the residual phase before software alignment. No new phase command.")
        case 5...7:
            switch declaration {
            case DeskClockEvidence.split:
                return L("Place the tips at the two test points for a reversal check. Keep both grounds fixed. Leave A1 and B0 open.")
            case DeskClockEvidence.swap:
                return L("Swap only the two tips from the previous group. Keep the grounds, channels and probes fixed. Leave A1 and B0 open.")
            case DeskClockEvidence.again:
                return L("Put both tips back on the original reference point to check for drift. Leave A1 and B0 open.")
            default:return L("Measure with the same probes, input channels and grounds. Leave A1 and B0 open.")
            }
        default:return proof?.verifiedAgainstPilot==true ? L("Reference session complete. Open Align to inspect corrected records."):
            L("No next step on this binding. Check the device page and the last recording.")
        }
    }
    @ViewBuilder private var wiringSelector:some View {
        if next==1 && allowPulse {
            Picker(L("Reference source"),selection:$selectPulse) {
                Text(L("External · 100 MHz")).tag(false)
                Text(L("A PFI 1 · 1 kHz")).tag(true)
            }.pickerStyle(.segmented).disabled(desk.locked || desk.clockLoading)
                .accessibilityIdentifier("desk.clockReference")
        } else if let n=next,(5...7).contains(n),let note,note.round==n-1,pulseHistory {
            if note.pfiOutputRequested {
                Picker(L("Reference source"),selection:$declaration) {
                    Text(L("DUT · PFI off")).tag("measure")
                    Text(L("Repeat A PFI 1")).tag(DeskClockEvidence.pulses[n-1])
                }.pickerStyle(.segmented).disabled(desk.locked || desk.clockLoading)
                    .accessibilityIdentifier("desk.clockRepeat")
            }
        } else if let n=next,(5...7).contains(n),let note,note.round==n-1,note.version>=299 {
            Picker(L("Tip positions"),selection:$declaration) {
                Text(L("Measurement")).tag("measure")
                if n<7 {Text(L("Two points")).tag(DeskClockEvidence.split)}
                if note.declaredWiring==DeskClockEvidence.split {
                    Text(L("Tips reversed")).tag(DeskClockEvidence.swap)
                }
                Text(L("Repeat reference")).tag(DeskClockEvidence.again)
            }.disabled(desk.locked || desk.clockLoading).accessibilityIdentifier("desk.clockWiring")
        }
    }
    private var actionTitle:String {
        switch step {
        case 1:return L("Capture open inputs")
        case 2:return L("Measure and shift B")
        case 3:return L("Measure and compensate")
        case 4:return L("Verify on four segments")
        case 5...7:return L("Capture group {0} of 3",step-4)
        default:return L("Waiting for card")
        }
    }
    private func channel(_ name:String,_ text:String,_ selected:Bool) -> some View {
        HStack(spacing:9) {
            Circle().stroke(selected ? DeskColor.trace(name):DeskColor.muted,lineWidth:2)
                .frame(width:13,height:13)
                .overlay(Circle().fill(selected ? DeskColor.trace(name):.clear).frame(width:5,height:5))
            Text(verbatim:name).font(.system(.body,design:.monospaced).bold())
            Spacer()
            Text(text).foregroundStyle(selected ? DeskColor.ink:DeskColor.muted)
        }
    }
    private func value(_ x:Double) -> Text {
        Text(verbatim:String(format:"%+.2f ps",x)).monospacedDigit()
    }
    private func residual(_ name:String,_ row:ClockDeskew.Measurement?) -> some View {
        HStack(spacing:14) {
            Text(name).frame(width:94,alignment:.leading)
            GeometryReader { frame in
                let w=frame.size.width
                ZStack(alignment:.leading) {
                    Rectangle().fill(DeskColor.line).frame(height:2)
                    Rectangle().fill(DeskColor.accent.opacity(0.2)).frame(width:w*0.06,height:20)
                        .offset(x:w*0.47)
                    Rectangle().fill(DeskColor.muted).frame(width:1,height:20).offset(x:w/2)
                    if let row {
                        ForEach(0..<row.segmentsPS.count,id:\.self) { i in
                            let phase=ClockDeskew.wrap(row.segmentsPS[i])
                            Circle().fill(DeskColor.blue.opacity(0.6)).frame(width:6,height:6)
                                .offset(x:w*CGFloat(0.5+phase/400)-3,y:i%2==0 ? -4:4)
                        }
                        Circle().stroke(DeskColor.accent,lineWidth:2).frame(width:12,height:12)
                            .offset(x:w*CGFloat(0.5+row.residualPS/400)-6)
                    }
                }.frame(height:22)
            }.frame(height:22)
            Group {
                if let row {value(row.residualPS)}
                else {Text(verbatim:"—").foregroundStyle(DeskColor.muted)}
            }.frame(width:92,alignment:.trailing)
        }
    }
    private var panel:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Text(L("B1 relative to A0")).font(.headline)
                Spacer()
                Text(L("Before digital alignment")).foregroundStyle(DeskColor.muted)
            }
            Text(L("Fractional sample delay · ±200 ps")).font(.callout).foregroundStyle(DeskColor.muted)
            ForEach(0..<3,id:\.self) { i in
                residual([L("Initial"),L("Test step"),L("Compensated")][i],rows.indices.contains(i) ? rows[i]:nil)
            }
            Divider()
            HStack(spacing:22) {
                VStack(alignment:.leading,spacing:4) {
                    Text(L("Test response")).foregroundStyle(DeskColor.muted)
                    if let check=proof?.correction {value(check.responsePS)} else {Text(verbatim:"—")}
                }
                VStack(alignment:.leading,spacing:4) {
                    Text(L("Max deviation")).foregroundStyle(DeskColor.muted)
                    if let row=rows.last {Text(verbatim:String(format:"%.2f ps",row.maxScatterPS)).monospacedDigit()}
                    else {Text(verbatim:"—")}
                }
                Spacer()
                if pulseHistory || gate {Text(L("A PFI 1 · 1 kHz"))}
                else if let row=rows.last {
                    Text(verbatim:String(format:"%.6f MHz",row.hz/1e6)).monospacedDigit()
                }
            }
            Text(pulseHistory || gate ?
                L("The ±12 ps band applies to the mean fractional delay. Edges include probe and input delays. Absolute timing is unverified."):
                L("The green band is ±12 ps. Results include the two probes and front ends. A single tone cannot identify absolute delay."))
                .font(.callout).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
        }.padding(20).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
    }

    var body:some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Label(L("Clock sync"),systemImage:"clock.arrow.2.circlepath").font(.title2.bold())
                Text(verbatim:"PXIe-5160  ·  A + B  ·  2.5 GS/s").foregroundStyle(DeskColor.muted)
                Spacer()
                if proof?.verifiedAgainstPilot==true {
                    Label(L("Pilot verified"),systemImage:"checkmark.seal.fill").foregroundStyle(DeskColor.accent)
                }
                Button(L("Done")) {desk.showingClock=false}.disabled(desk.locked).keyboardShortcut(.cancelAction)
            }
            HStack(spacing:12) {
                ForEach(1...5,id:\.self) { i in
                    let active=i==min(step,5)
                    let checked=i<min(step,5) || (step==0 && (note?.round ?? 0)>=i)
                    HStack(spacing:7) {
                        Image(systemName:checked ? "checkmark.circle.fill":"\(i).circle")
                        Text(steps[i-1]).fontWeight(active ? .semibold:.regular)
                    }.foregroundStyle(active || checked ? DeskColor.accent:DeskColor.muted)
                    if i<5 {Rectangle().fill(DeskColor.line).frame(height:1)}
                }
            }
            HStack(alignment:.top,spacing:20) {
                VStack(alignment:.leading,spacing:14) {
                    Text(L("Wiring")).font(.headline)
                    channel("A0",showsProbes ? L("Probe 1 · 10×"):L("Open input"),showsProbes)
                    channel("A1",L("Internal step · open"),false)
                    channel("B0",L("Open input"),false)
                    channel("B1",showsProbes ? L("Probe 2 · 10×"):L("Open input"),showsProbes)
                    Divider()
                    Text(verbatim:"1 MΩ  ·  DC  ·  1 Vpp  ·  \(bandwidth.map(String.init) ?? "—") MHz")
                    Text(verbatim:"PXI_Clk10  ·  PXI_Trig0")
                    if proof?.verifiedAgainstPilot==true {
                        Button(action:desk.reviewClock) {
                            Label(L("View aligned group {0}",note?.round ?? 0),systemImage:"waveform")
                                .frame(maxWidth:.infinity)
                        }.disabled(desk.locked || desk.clockLoading || desk.liveUnsaved)
                            .accessibilityIdentifier("desk.clockReview")
                            .help(L("Use group 4 to correct interleave errors and residual delay. No new capture."))
                    }
                    Text(gate ? L("Only A drives PFI 1 in four short windows. The output is off between groups."):
                         L("No PFI output. Each group is saved as a full-rate recording."))
                        .font(.callout).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
                }.padding(20).frame(width:305).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
                panel
            }
            wiringSelector
            HStack(spacing:16) {
                if desk.locked || desk.clockLoading {ProgressView().controlSize(.small)}
                VStack(alignment:.leading,spacing:5) {
                    Text(desk.clockLoading ? L("Checking saved clock measurements…") :
                            desk.locked ? desk.status:instruction).fixedSize(horizontal:false,vertical:true)
                    if let warning=desk.clockMessage {
                        Text(warning).foregroundStyle(DeskColor.amber).lineLimit(3).textSelection(.enabled)
                    }
                }
                Spacer()
                if desk.locked {
                    Button(L("Stop")) {desk.stop()}.disabled(desk.sdStopping)
                } else if let n=next,!desk.clockLoading,n==1 || note?.round==n-1 {
                    Button {
                        submittedMHz=bandwidth;submitted=n;submittedPulse=gate
                        desk.runClock(n,wiring:label(n))
                    } label:{
                        Text(actionTitle).font(.body.weight(.semibold)).fixedSize()
                            .foregroundStyle(DeskColor.background)
                            .padding(.horizontal,16).padding(.vertical,10)
                            .background(DeskColor.accent,in:RoundedRectangle(cornerRadius:7))
                    }.buttonStyle(.plain).accessibilityIdentifier("desk.clockStep")
                }
            }.frame(minHeight:68)
        }.padding(24).frame(width:964).foregroundStyle(DeskColor.ink)
            .background(DeskColor.background).preferredColorScheme(.dark)
            .onChange(of:next) {_ in declaration="measure";selectPulse=false}
            .interactiveDismissDisabled(desk.locked)
    }
}
#endif
