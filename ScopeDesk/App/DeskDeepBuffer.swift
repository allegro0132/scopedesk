#if PXIE_NATIVE_DESK && os(macOS)
import AppKit
import SwiftUI

extension DeepBuffer {
    static func capacity(_ samples:Int)->String {
        let mib=samples/(1<<18)
        return mib>=1024 ? String(mib/1024)+" GiB":String(mib)+" MiB"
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
        if rx.stopping {
            Text(L("Stopping…"))
        } else if let step=rx.deepProgress {
            switch step {
            case .timing(let now) where now.phase == .filling:
                timing(L("Recording the pretrigger"),now)
            case .timing(let now) where now.phase == .recording:
                timing(L("Triggered. Recording the rest."),now)
            case .armed,.timing:
                Label(L("Waiting for one edge · 4 s"),systemImage:"waveform")
            case .reading(let n):
                progress(L("Reading onboard memory"),n)
            case .checking(let n):
                progress(L("Verifying saved data"),n)
            }
        } else if let notice=rx.deepNotice {
            Text(verbatim:notice).foregroundStyle(DeskColor.amber).help(notice)
        } else {
            let count=rx.deepPoints.formatted(.number.grouping(.automatic))
            Text(L("{0} samples per input · {1}",count,compact(rx.deepSeconds,"s")))
                .foregroundStyle(DeskColor.muted)
        }
    }
    private func progress(_ caption:String,_ value:Int)->some View {
        let total=rx.deepPoints*4
        return progress(caption,Double(value)/Double(total),"\(value*100/total)%")
    }
    /// Below 2.5 GS/s the record itself can take minutes.
    private func timing(_ caption:String,_ now:DeepBuffer.Timing)->some View {
        let left=max(0,now.duration-now.seconds)
        return progress(caption,now.duration>0 ? now.seconds/now.duration:0,String(format:left<10 ? "%.1f s":"%.0f s",left))
    }
    private func progress(_ caption:String,_ fraction:Double,_ value:String)->some View {
        HStack(spacing:6) {
            Text(verbatim:caption).layoutPriority(1)
            ProgressView(value:min(1,max(0,fraction)))
                .progressViewStyle(.linear).controlSize(.small)
                .frame(minWidth:42,maxWidth:.infinity)
                .accessibilityLabel(Text(verbatim:caption))
            Text(verbatim:value).frame(width:42,alignment:.trailing)
        }
    }
}
#endif
