import SwiftUI
import UniformTypeIdentifiers

/// Access must outlive the document picker. Long recordings read pages on demand.
private final class PadDocument: Identifiable {
    let id = UUID()
    let url: URL
    private let scoped: Bool
    init(_ url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }
    deinit {if scoped {url.stopAccessingSecurityScopedResource()}}
}

struct PadShare: Identifiable {
    let id = UUID()
    let url: URL
}

struct PadLabelStyle: LabelStyle {
    let iconOnly: Bool
    func makeBody(configuration:Configuration) -> some View {
        if iconOnly {Label(configuration).labelStyle(.iconOnly)}
        else {Label(configuration).labelStyle(.titleAndIcon).lineLimit(1)}
    }
}

enum PadNavigation {
    #if PXIE_PAD_MINI
    static var home: String {L("Library")}
    static var back: String {L("Back to library")}
    #else
    static var home: String {L("Devices")}
    static var back: String {L("Back to devices")}
    #endif
}

struct PadShareView: UIViewControllerRepresentable {
    let item: PadShare
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems:[item.url],applicationActivities:nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

enum PadExample: String, CaseIterable {
    case analog, logic, audio, radio
    var title: String {
        switch self {
        case .analog: return L("Four analog channels")
        case .logic: return "CAN FD"
        case .audio: return L("Audio test tone")
        case .radio: return "16-QAM"
        }
    }
    var symbol: String {
        switch self {
        case .analog: return "waveform.path"
        case .logic: return "point.3.connected.trianglepath.dotted"
        case .audio: return "hifispeaker"
        case .radio: return "antenna.radiowaves.left.and.right"
        }
    }
    @MainActor func load(_ desk: DeskModel) {
        switch self {
        case .analog: desk.showAnalogDemo()
        case .logic: desk.showLogicDemo(.canfd)
        case .audio: desk.showAudioDemo()
        case .radio: desk.showRadioDemo(.qam16)
        }
    }
}

@MainActor
struct PadWorkspace: View {
    @ObservedObject var owner: DeskModel
    @ObservedObject var language: DeskLanguage
    @Environment(\.scenePhase) private var phase
    @State private var section = Section.devices
    @State private var sharing: PadShare?
    private enum Section {
        case devices, example(PadExample), document(PadDocument)
        #if !PXIE_PAD_MINI
        case live, clip
        #endif
    }

    private var working: Bool {owner.busy || owner.continuous != nil}
    #if !PXIE_PAD_MINI
    @State private var drain: UIBackgroundTaskIdentifier = .invalid
    private func finishBackgroundWork() {
        if drain != .invalid {
            UIApplication.shared.endBackgroundTask(drain)
            drain = .invalid
        }
    }
    private func stopInBackground() {
        PadDriverAccess.shared.setForeground(false)
        if working && drain == .invalid {
            drain = UIApplication.shared.beginBackgroundTask(withName:"ScopeDesk.DMA.stop") {
                owner.stop()
                finishBackgroundWork()
            }
        }
        owner.continuous?.finish()
        owner.stop()
        owner.suspendDevices()
    }
    #endif

    var body: some View {
        content
            .frame(maxWidth:.infinity,maxHeight:.infinity)
            .background(DeskColor.background.ignoresSafeArea())
            .foregroundStyle(DeskColor.ink)
            .tint(DeskColor.accent)
            #if !PXIE_PAD_MINI
            .task {
                owner.presentLive()
                #if !targetEnvironment(simulator)
                PadDriverAccess.shared.setForeground(phase != .background)
                await owner.watchDevices()
                #endif
            }
            .onChange(of:phase) { _, next in
                if next == .background { stopInBackground() }
                if next == .active {
                    PadDriverAccess.shared.setForeground(true)
                    owner.scheduleInventory()
                }
                UIApplication.shared.isIdleTimerDisabled = working && next == .active
            }
            .onChange(of:working) { _, active in
                UIApplication.shared.isIdleTimerDisabled = active && phase == .active
                if !active {finishBackgroundWork()}
                else if phase == .background {stopInBackground()}
            }
            .onChange(of:owner.locked) { _, locked in
                if !locked && !owner.showingLive && owner.devices.displaying {owner.showingLive=true}
            }
            .onChange(of:owner.liveActive != nil) { _, active in
                if active {section = .live}
                else if owner.liveRecording == nil {section = .devices}
            }
            .onChange(of:owner.streamClip.map(ObjectIdentifier.init)) { _, clip in
                if clip != nil {section = .clip}
            }
            .onChange(of:owner.liveSaved) { _, url in
                if let url, phase == .active {sharing = PadShare(url:url)}
            }
            #endif
            .fileImporter(isPresented:$owner.choosingFile,allowedContentTypes:[.data,.folder]) { result in
                do {open(try result.get())}
                catch {owner.error = error.localizedDescription}
            }
            .onOpenURL(perform:open)
            .sheet(item:$sharing) { PadShareView(item:$0) }
            .alert("ScopeDesk",isPresented:Binding(get:{owner.error != nil},set:{if !$0 {owner.error=nil}})) {
                Button(L("OK")) {owner.error=nil}
            } message:{ Text(owner.error ?? "") }
    }

    private func open(_ url: URL) {
        guard url.isFileURL,!working else {
            owner.error=L("Stop acquisition before opening a recording.")
            return
        }
        section = .document(PadDocument(url))
    }

    private func devices() {section = .devices}

    @ViewBuilder private var content: some View {
        switch section {
        #if PXIE_PAD_MINI
        case .devices:
            PadLibrary(language:language,choose:owner.choose,open:open,example:{section = .example($0)})
        #else
        case .devices:
            PadHardware(owner:owner,language:language,share:$sharing,
                        example:{section = .example($0)},history:{section = .live},
                        clip:{section = .clip},open:open)
        case .live:
            if let memory=owner.liveActive {
                PadFeedScreen(owner:owner,source:.rolling(memory,owner.liveCard == "AB" ? "A":owner.liveCard),
                              title:L("Live"),back:devices)
            } else if let rec=owner.liveRecording {
                PadFeedScreen(owner:owner,source:.saved(rec,0),title:L("Stopped · in RAM"),back:devices)
            } else {ProgressView().onAppear {devices()}}
        case .clip:
            if let clip=owner.streamClip {
                PadFeedScreen(owner:owner,source:.clip(clip),title:L("Single capture"),back:devices)
            } else {ProgressView().onAppear {devices()}}
        #endif
        case .example(let kind):
            PadOffline(owner:owner,example:kind,back:devices).id(kind)
        case .document(let document):
            PadOffline(owner:owner,file:document,back:devices).id(document.id)
        }
    }
}

private struct PadOffline: View {
    @ObservedObject var owner: DeskModel
    var example: PadExample?
    var file: PadDocument?
    let back: () -> Void
    @StateObject private var desk = DeskModel()
    @State private var started=false
    @Environment(\.scenePhase) private var phase

    var body: some View {
        Group {
            if let playback=desk.playback {
                PadFeedScreen(owner:owner,source:.playback(playback,0),title:playback.url.lastPathComponent,back:back)
            } else if let saved=desk.liveRecording {
                PadFeedScreen(owner:owner,source:.saved(saved,0),title:L("Playback"),back:back)
            } else if desk.serial>1 {
                PadScope(desk:desk,title:example.map {L("Example · {0}",$0.title)} ?? file?.url.lastPathComponent ?? L("Playback"),
                         example:example != nil,back:back)
            } else {
                VStack(spacing:20) {
                    if let error=desk.error ?? desk.liveError {
                        Text(error).foregroundStyle(DeskColor.amber)
                    } else if started && !desk.locked {
                        Text(desk.status).foregroundStyle(DeskColor.muted)
                    } else {ProgressView(L("Waiting for samples…"))}
                    Button(PadNavigation.back,action:back).buttonStyle(.bordered)
                }.padding()
            }
        }
        .task {
            guard !started else {return}
            started=true
            if let example {example.load(desk)}
            else if let file {desk.open(file.url)}
        }
        .onChange(of:phase) { _, value in if value == .background {desk.stop()} }
        .onDisappear {desk.stop()}
    }
}
