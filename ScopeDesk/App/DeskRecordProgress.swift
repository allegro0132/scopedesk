#if PXIE_NATIVE_DESK && os(macOS)
import AppKit
import SwiftUI

extension RecordRing {
    static func capacity(_ samples:Int)->String {
        let mib=(samples+(1<<18)-1)/(1<<18)
        return mib>=1024 ? String(mib/1024)+" GiB":String(mib)+" MiB"
    }
}

extension RecordRing.Progress {
    enum Stage:Sendable {case waiting,filling,recording,reading,checking}
    var stage:Stage {
        switch self {
        case .waiting:return .waiting
        case .filling:return .filling
        case .recording:return .recording
        case .reading:return .reading
        case .checking:return .checking
        }
    }
    /// Stop and REF use ticks of the 156.25 MHz time base. During
    /// transfer only verified pages contribute to the completion bar.
    func fraction(_ s:LiveRefSettings)->Double? {
        let value:Double
        switch self {
        case .waiting:return nil
        case .filling(let elapsed):value=elapsed/(Double(s.leadTicks)*6.4e-9)
        case .recording(let elapsed):value=elapsed/(Double(s.trailTicks)*6.4e-9)
        case .reading(let done),.checking(let done):value=done
        }
        return min(1,max(0,value))
    }
    func remaining(_ s:LiveRefSettings)->String {
        let duration:Double
        switch self {
        case .filling:duration=Double(s.leadTicks)*6.4e-9
        case .recording:duration=Double(s.trailTicks)*6.4e-9
        default:return fraction(s).map {"\(Int($0*100))%"} ?? ""
        }
        let left=duration*(1-(fraction(s) ?? 0))
        return String(format:left<10 ? "%.1f s":"%.0f s",left)
    }
}

extension RecordRing.Progress.Stage {
    var caption:String {
        switch self {
        case .waiting:return L("Waiting for a hardware edge")
        case .filling:return L("Recording the pretrigger")
        case .recording:return L("Triggered. Recording the rest.")
        case .reading:return L("Reading onboard memory")
        case .checking:return L("Verifying saved data")
        }
    }
}

/// The stage of a long record with its bar. The Acquire tab shows it, and
/// so does the row above the waveform, for every inspector tab and plot.
struct DeskRecordProgress:View {
    /// A short record passes a stage in milliseconds. Keep the last one that
    /// lasted, so that a fast rearm does not flicker.
    static let hold:UInt64=150_000_000
    let step:RecordRing.Progress
    let settings:LiveRefSettings
    var stopping=false
    var compact=false
    @State private var held:RecordRing.Progress.Stage?

    var body:some View {
        let stage=held ?? step.stage,live=stage==step.stage
        let draining=stopping && live && stage == .reading
        let caption=draining ? L("Finishing readout"):stopping ? L("Stopping…"):stage.caption
        let fraction=(stopping && !draining) || stage == .waiting ? nil:live ? step.fraction(settings):1
        let value=fraction==nil ? "":live ? step.remaining(settings):""
        Group {
            if compact {
                ViewThatFits(in:.horizontal) {
                    row(caption,fraction,value,titled:true)
                    row(caption,fraction,value,titled:false)
                }
            } else {row(caption,fraction,value,titled:true)}
        }
        .lineLimit(1).monospacedDigit().help(caption)
        .accessibilityElement(children:.ignore)
        .accessibilityLabel(Text(verbatim:caption)).accessibilityValue(Text(verbatim:value))
        .accessibilityIdentifier("desk.buffer.progress")
        .task(id:step.stage) {
            if held != nil {
                do {try await Task.sleep(nanoseconds:Self.hold)} catch {return}
            }
            held=step.stage
        }
    }
    private func row(_ caption:String,_ fraction:Double?,_ value:String,titled:Bool)->some View {
        HStack(spacing:6) {
            if titled {Text(verbatim:caption).minimumScaleFactor(0.8).layoutPriority(1)}
            Group {
                if let fraction {ProgressView(value:fraction)} else {ProgressView()}
            }
            .progressViewStyle(.linear).controlSize(.small)
            .frame(minWidth:42,idealWidth:120,maxWidth:compact ? 240:.infinity)
            Text(verbatim:value).frame(width:42,alignment:.trailing)
        }
    }
}
#endif
