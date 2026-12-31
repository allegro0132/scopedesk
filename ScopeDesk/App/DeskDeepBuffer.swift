#if PXIE_NATIVE_DESK && os(macOS)
import AppKit
import SwiftUI

extension DeepBuffer {
    static func capacity(_ samples:Int)->String {
        let mib=samples/(1<<18)
        return mib>=1024 ? String(mib/1024)+" GiB":String(mib)+" MiB"
    }
}

extension DeepBuffer.Progress {
    enum Stage:Sendable {case waiting,filling,recording,reading,checking}
    var stage:Stage {
        switch self {
        case .armed:return .waiting
        case .timing(let now):
            switch now.phase {
            case .filling:return .filling
            case .waiting:return .waiting
            case .recording:return .recording
            }
        case .reading:return .reading
        case .checking:return .checking
        }
    }
    /// None while waiting: an edge can arrive at any moment.
    var fraction:Double? {
        switch self {
        case .armed:return nil
        case .timing(let now):
            return stage == .waiting ? nil:now.duration>0 ? min(1,max(0,now.seconds/now.duration)):0
        case .reading(let done),.checking(let done):return min(1,max(0,done))
        }
    }
    /// Below 2.5 GS/s the record itself can take minutes.
    var remaining:String {
        if case .timing(let now)=self,stage != .waiting {
            let left=max(0,now.duration-now.seconds)
            return String(format:left<10 ? "%.1f s":"%.0f s",left)
        }
        return fraction.map {"\(Int($0*100))%"} ?? ""
    }
}

extension DeepBuffer.Progress.Stage {
    var caption:String {
        switch self {
        case .waiting:return L("Waiting for one edge · 4 s")
        case .filling:return L("Recording the pretrigger")
        case .recording:return L("Triggered. Recording the rest.")
        case .reading:return L("Reading onboard memory")
        case .checking:return L("Verifying saved data")
        }
    }
}

/// The stage of a deep capture with its bar. The Acquire tab shows it, and
/// so does the row above the waveform, for every inspector tab and plot.
struct DeskDeepProgress:View {
    /// A short record passes a stage in milliseconds. Keep the last one that
    /// lasted, so that a fast rearm does not flicker.
    static let hold:UInt64=150_000_000
    let step:DeepBuffer.Progress
    var stopping=false
    var compact=false
    @State private var held:DeepBuffer.Progress.Stage?

    var body:some View {
        let stage=held ?? step.stage,live=stage==step.stage
        let caption=stopping ? L("Stopping…"):stage.caption
        let fraction=stopping || stage == .waiting ? nil:live ? step.fraction:1
        let value=fraction==nil ? "":live ? step.remaining:""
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

/// Capture progress and storage of an onboard record. The main canvas and
/// its overview show the samples.
struct DeskDeepBufferStatus:View {
    @ObservedObject var rx:DeskLiveReceiver
    @State private var saving=false
    @State private var saved:URL?
    @State private var saveError:String?
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(L("Onboard memory")).fontWeight(.semibold)
                Spacer()
                Text(verbatim:DeepBuffer.capacity(rx.deepPoints)+" · "+compact(rx.deepRateHz,"S/s")).monospacedDigit()
                Button {chooseRecord()} label:{Image(systemName:"folder")}
                    .buttonStyle(.plain).foregroundStyle(DeskColor.accent).disabled(rx.running)
                    .help(L("Open saved deep record…")).accessibilityLabel(L("Open saved deep record…"))
                    .accessibilityIdentifier("desk.buffer.open")
            }
            status
                .lineLimit(1).minimumScaleFactor(0.8).monospacedDigit()
                .frame(maxWidth:.infinity,alignment:.leading)
                .frame(height:16)
            if let capture=rx.deepCapture {
                HStack(spacing:5) {
                    let rate=compact(1e9/capture.arm.settings.io.sampleNS,"S/s")
                    Label((rx.replayingDeep ? L("Replay"):L("In memory"))+" · \(DeepBuffer.capacity(capture.points)) · \(rate)",
                          systemImage:"checkmark.circle.fill")
                        .foregroundStyle(DeskColor.accent)
                    Spacer(minLength:0)
                    if !rx.single && rx.deepHits>0 {
                        Text(verbatim:compact(rx.deepHz,"Hz")).foregroundStyle(DeskColor.muted)
                    }
                }
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.8).frame(height:16)
                let m=capture.receipt
                Text(verbatim:"CH \(m.input) \(m.rising ? "↑":"↓")  \(SenseChoice.text(mv:Double(m.levelSteps)*2.5)) mV · "+m.created.formatted(date:.numeric,time:.shortened))
                    .foregroundStyle(DeskColor.muted).lineLimit(1).minimumScaleFactor(0.8)
                HStack {
                    Spacer()
                    if let directory=capture.directory {
                        reveal(directory)
                    } else if saving {
                        ProgressView().controlSize(.small)
                    } else {
                        Button(L("Save full record…")) {save(capture)}
                            .accessibilityIdentifier("desk.buffer.save")
                    }
                }.controlSize(.small)
            }
            if let saved {
                HStack {Text(verbatim:saved.lastPathComponent).lineLimit(1);reveal(saved)}
            }
            if let saveError {Text(verbatim:saveError).foregroundStyle(DeskColor.amber)}
        }.font(.caption)
    }
    private func reveal(_ directory:URL)->some View {
        Button {NSWorkspace.shared.activateFileViewerSelecting([directory.appendingPathComponent("samples.i16le")])} label:{
            Image(systemName:"magnifyingglass")
        }.accessibilityLabel(L("Show raw data in Finder")).help(L("Show raw data in Finder"))
    }
    private func save(_ capture:DeepBuffer.Capture) {
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.canCreateDirectories=true
        panel.allowsMultipleSelection=false
        panel.message=L("Choose a folder for the full two-channel record.")
        guard panel.runModal() == .OK,let folder=panel.url else {return}
        saving=true
        saveError=nil
        saved=nil
        Task {
            defer {saving=false}
            do {saved=try await Task.detached(priority:.utility) {try capture.save(in:folder)}.value}
            catch {saveError=error.scopeDescription}
        }
    }
    private func chooseRecord() {
        guard !rx.running else {return}
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.allowsMultipleSelection=false
        panel.message=L("Choose the deep record folder containing capture.json and samples.i16le.")
        panel.directoryURL=try? SD200Plan.root().appendingPathComponent("Buffer",isDirectory:true)
        if panel.runModal() == .OK,let url=panel.url {rx.openDeep(url)}
    }
    @ViewBuilder private var status:some View {
        if let step=rx.deepProgress {
            DeskDeepProgress(step:step,stopping:rx.stopping)
        } else if let notice=rx.deepNotice {
            Text(verbatim:notice).foregroundStyle(DeskColor.amber).help(notice)
        } else {
            let count=rx.deepPoints.formatted(.number.grouping(.automatic))
            Text(L("{0} samples per input · {1}",count,compact(rx.deepSeconds,"s")))
                .foregroundStyle(DeskColor.muted)
        }
    }
}
#endif
