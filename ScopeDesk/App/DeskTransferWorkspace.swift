import SwiftUI

/// Read only the progress snapshots supplied by the signed host. Never
/// acquire a second user client or poll PCI registers while a run is active.
struct DeskTransferWorkspace: View {
    let run: DeskTransfer
    let stream: SD200StreamMonitor?
    let full: FullReadMonitor?
    let stopping: Bool

    private var group: SD200OperationGroup { SD200Operation(run.action).group }

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:17) {
                HStack(spacing:12) {
                    Image(systemName:group == .setup ? "slider.horizontal.3":"waveform.path")
                        .foregroundStyle(DeskColor.accent).font(.title2)
                    Text(run.label).font(.system(size:18,weight:.semibold))
                        .lineLimit(2).fixedSize(horizontal:false,vertical:true)
                    Spacer()
                    Text(group.label).foregroundStyle(DeskColor.accent)
                    Text(run.action.singleCard.map { L("Card {0}",$0) } ?? "A + B")
                        .font(mono(13,.semibold))
                        .padding(.horizontal,12).padding(.vertical,6)
                        .background(DeskColor.raised,in:Capsule())
                }
                HStack(spacing:9) {
                    ProgressView().controlSize(.small)
                    Text(stopping ? (run.preparationStep == nil ? L("Stop requested. Checking the last complete window.") :
                                     L("Finishing the current preparation step…")) : SD200Operation(run.action).label)
                    Spacer()
                    Text(L("Operation time"))
                    Text(run.began,style:.timer).monospacedDigit()
                        .multilineTextAlignment(.trailing).frame(width:78)
                }.font(.system(size:13)).foregroundStyle(DeskColor.muted)
                if let timing=run.timing {
                    Label(timingNote(timing),systemImage:"clock")
                        .font(.callout).foregroundStyle(DeskColor.muted)
                        .fixedSize(horizontal:false,vertical:true)
                }
                VStack(alignment:.leading,spacing:12) {
                    if let stream {
                        SD200WindowPreview(monitor:stream,expanded:true)
                    } else if let full {
                        SD200FullPreview(monitor:full,expanded:true)
                    } else if let index=run.preparationStep {
                        steps(index)
                    } else {
                        waiting
                    }
                }
                .frame(maxWidth:.infinity,alignment:.leading)
                .padding(20).background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
                .controlSize(.small)
            }
            .padding(.horizontal,28).padding(.vertical,20)
            .frame(maxWidth:1320,alignment:.leading).frame(maxWidth:.infinity)
        }.frame(maxWidth:.infinity,maxHeight:.infinity)
    }

    private func timingNote(_ timing:DeskTransfer.Timing) -> String {
        switch timing {
        case .independent:
            return L("Independent starts. Matching window or record numbers do not align the sample clocks.")
        case .sharedStart:
            return L("Shared start requested on PXI_Trig0. Sample phase is unverified.")
        case .sharedReference:
            return L("Shared reference trigger requested. Sample phase is unverified.")
        }
    }

    private func steps(_ index:Int) -> some View {
        VStack(alignment:.leading,spacing:16) {
            Text(run.startsCold ? L("Prepare both cards and all four inputs"):L("Prepare both analog front ends")).font(.headline)
            ForEach(run.preparationActions.indices,id:\.self) { i in
                let step=run.preparationActions[i]
                let tint=i<=index ? DeskColor.accent:DeskColor.muted
                HStack(spacing:12) {
                    Image(systemName:i<index ? "checkmark.circle.fill":i==index ? "circle.dotted":"circle")
                        .foregroundStyle(tint)
                    Text(verbatim:step.singleCard ?? "A+B").font(mono(12,.bold)).foregroundStyle(tint)
                    Text(SD200Operation(step).label)
                    Spacer()
                    if i==index { Text(L("In progress")).foregroundStyle(tint) }
                }.font(.system(size:13))
            }
            DeskHint(run.passive ? L("Live will start automatically. Leave the signal cables connected."):L("Preparation stops before arming the trigger."))
        }
    }

    private var waiting: some View {
        VStack(spacing:13) {
            Image(systemName:group == .setup ? "cpu":"externaldrive.connected.to.line.below")
                .font(.system(size:30)).foregroundStyle(DeskColor.accent)
            Text(L("Waiting for the signed host")).font(.headline)
            if group == .finite || group == .stream {
                Text(L("This operation has no live preview here. A recorded trace opens after verification."))
                    .font(.callout).foregroundStyle(DeskColor.muted)
            }
        }
        .multilineTextAlignment(.center).padding(16)
        .frame(maxWidth:.infinity,minHeight:235)
    }
}
