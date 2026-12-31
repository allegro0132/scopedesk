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
                Text(verbatim:DeepBuffer.capacity(rx.deepPoints)+" · 2.5 GS/s").monospacedDigit()
                Button {chooseRecord()} label:{Image(systemName:"folder")}
                    .buttonStyle(.plain).foregroundStyle(DeskColor.accent).disabled(rx.running)
                    .help(L("Open saved deep record…")).accessibilityLabel(L("Open saved deep record…"))
                    .accessibilityIdentifier("desk.buffer.open")
            }
            // Only the contents of this slot change while the receiver rearms.
            Color.clear.frame(height:32)
                .overlay(alignment:.leading) {
                    if rx.stopping {Text(L("Stopping…"))}
                    else if let step=rx.deepProgress {
                        switch step {
                        case .armed:
                            Label(L("Waiting for one edge · 4 s"),systemImage:"waveform")
                        case .reading(let n):
                            progress(L("Reading onboard memory"),n)
                        case .checking(let n):
                            progress(L("Verifying saved data"),n)
                        }
                    } else if let notice=rx.deepNotice {
                        Text(verbatim:notice).foregroundStyle(DeskColor.amber)
                            .lineLimit(2).minimumScaleFactor(0.8).help(notice)
                    }
                }
            if let capture=rx.deepCapture {
                HStack(spacing:5) {
                    Label((rx.replayingDeep ? L("Replay"):L("In memory"))+" · "+DeepBuffer.capacity(capture.points),systemImage:"checkmark.circle.fill")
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
    private func progress(_ caption:String,_ value:Int)->some View {
        VStack(spacing:4) {
            HStack {Text(verbatim:caption);Spacer();Text(verbatim:"\(value*100/(rx.deepPoints*4))%").monospacedDigit().fixedSize()}
                .lineLimit(1)
            ProgressView(value:Double(value),total:Double((rx.deepPoints*4))).progressViewStyle(.linear)
        }
    }
}
#endif
