import SwiftUI

/// Inline under the estimate. The two views share one explicit slot so
/// replacing or discarding it is visible before any live setting changes.
struct DeskKeepEstimate:View {
    let editor:DeskPlanEditor
    let both:Bool
    let size:DeskRecordingSize

    var body:some View {
        let same=editor.same(both,size)
        HStack(spacing:14) {
            Text(L("Keep one plan in this window. Trigger and wiring choices stay separate."))
                .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            Spacer()
            if same {
                Label(L("Plan kept"),systemImage:"checkmark").foregroundStyle(DeskColor.blue)
                Button(L("View plan"),action:editor.reveal)
            } else {
                Button {
                    editor.store(both,size)
                } label:{
                    Label(editor.held==nil ? L("Keep plan"):L("Replace plan"),systemImage:"pin")
                }
            }
        }.controlSize(.small)
    }
}

struct DeskHeldPlanView:View {
    @ObservedObject var desk:DeskModel
    let offer:DeskPlanOffer
    private var held:DeskHeldPlan {offer.plan}

    private var title:String {
        let cards=held.both ? "A + B":held.cards
        switch held.size {
        case .segments(let count,let origin):
            let point=origin == .standard ? L("Default"):String(origin.rawValue*25)+"%"
            return L("{0} · {1} records · pre-trigger {2}",cards,count.rawValue,point)
        case .stream(let seconds):
            return L("{0} · {1} s stream · divider {2}",cards,seconds,RingReport.divider(seconds))
        }
    }

    private var note:String {
        switch offer.state {
        case .ready:
            switch held.size {
            case .segments:
                return L("Review the trigger source and level after applying. This clears the cable check and pending input paths.")
            case .stream:
                return L("Applies the duration only. Shared start, input paths and the cable check will reset.")
            }
        case .offline:return L("Retained for this chassis. Connect the driver to check availability.")
        case .busy:return L("Plan kept. Waiting for the current device operation to finish.")
        case .cold:return L("Initialize both digitizers from the device page first.")
        case .setup(let step):return L("Plan kept. Next setup step · {0}",step.title)
        case .finishA:return L("This plan is for B. The driver currently offers A first.")
        case .unavailable:return L("Available when this session offers {0}.",held.mode.label)
        }
    }

    var body:some View {
        HStack(spacing:14) {
            Image(systemName:"pin.fill").foregroundStyle(DeskColor.blue)
                .frame(width:30,height:30).background(DeskColor.blue.opacity(0.1),in:Circle())
            VStack(alignment:.leading,spacing:5) {
                Text(title).font(.system(size:13,weight:.semibold)).foregroundStyle(DeskColor.ink)
                Text(note).font(.caption).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true)
            }
            Spacer(minLength:6)
            if offer.ready {
                Button(L("Apply to settings")) {_=desk.usePlan(offer)}.buttonStyle(.borderedProminent)
            }
            Button(L("Discard plan")) {_=desk.usePlan(offer,discard:true)}
        }
        .controlSize(.small).padding(14)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(DeskColor.blue.opacity(0.35)))
        .disabled(offer.state == .busy)
    }
}
