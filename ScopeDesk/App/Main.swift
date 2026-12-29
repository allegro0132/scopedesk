import SwiftUI

@MainActor
final class DeskTermination:NSObject,NSApplicationDelegate {
    weak var model:DeskModel?

    // AppKit can restore an empty session when the last window was closed
    // before Quit. Use the standard Window scene command on macOS 13+.
    // Only recover startup once. Closing a window later remains intentional.
    func applicationDidFinishLaunching(_ notification:Notification) {
        DispatchQueue.main.asyncAfter(deadline:.now()+0.25) { [weak self] in
            guard self?.model==nil,!NSApp.windows.contains(where:{$0.isVisible && $0.canBecomeMain}),
                  let menu=NSApp.windowsMenu,
                  let item=menu.items.firstIndex(where:{$0.title=="ScopeDesk" && $0.isEnabled}) else {return}
            menu.performActionForItem(at:item)
        }
    }

    func applicationShouldTerminate(_ sender:NSApplication)->NSApplication.TerminateReply {
        guard let model else {return .terminateNow}
        #if os(macOS)
        let groupsBusy=model.fleet.busy
        let groupCount=model.fleet.unsaved
        #else
        let groupsBusy=false
        let groupCount=0
        #endif
        if groupsBusy || model.liveActive != nil || model.continuous != nil || model.liveSaving || model.sdStop != nil || model.memoryRecords.contains(where:{$0.saving}) {
            let alert=NSAlert()
            alert.messageText=L("Wait for capture or saving to finish before quitting.")
            alert.addButton(withTitle:L("OK"))
            alert.runModal()
            return .terminateCancel
        }
        let unsaved=groupCount+model.memoryRecords.filter {$0.saved==nil}.count+(model.liveUnsaved ? 1:0)
        guard unsaved>0 else {return .terminateNow}
        let alert=NSAlert()
        alert.alertStyle = .warning
        alert.messageText=L("Quit with unsaved recordings?")
        alert.informativeText=L("Releasing {0} in-memory recordings will discard their original stream data.",unsaved)
        alert.addButton(withTitle:L("Keep ScopeDesk open"))
        alert.addButton(withTitle:L("Quit without saving"))
        return alert.runModal()==NSApplication.ModalResponse.alertSecondButtonReturn ? .terminateNow:.terminateCancel
    }
}

#if !PXIE_NATIVE_DESK
@main
#endif
@MainActor
struct ScopeDeskApp: App {
    @NSApplicationDelegateAdaptor(DeskTermination.self) private var termination
    @StateObject private var language: DeskLanguage
    @StateObject private var desk: DeskModel
    @StateObject private var guide: GuideLibrary

    init() {
        let preferences = DeskLanguage()
        _language = StateObject(wrappedValue: preferences)
        let model = DeskModel()
        model.devices.automatic = UserDefaults.standard.object(forKey: DeskModel.autoConnectKey) as? Bool ?? true
        if !model.devices.automatic { model.devices.observation = DeskObservation(.paused) }
        #if PXIE_NATIVE_DESK
        model.beginDeviceWorkspace(live:true)
        #else
        model.beginDeviceWorkspace(live:false)
        #endif
        _desk = StateObject(wrappedValue: model)
        _guide = StateObject(wrappedValue: GuideLibrary(language: preferences))
    }

    var body: some Scene {
        Window("ScopeDesk", id: "scope") {
            DeskWorkspace(desk: desk, language: language)
                .onAppear {termination.model=desk}
                .task { await desk.watchDevices() }
        }
        .defaultSize(width: 1350, height: 842)
        .windowResizability(.contentMinSize)
        .commands { DeskCommands(desk: desk, guide: guide, language: language) }
        #if PXIE_NATIVE_DESK && os(macOS)
        Window(L("Live hardware trigger"),id:"live-ref") {
            DeskLiveReference(desk:desk,console:desk.fleet)
                .onAppear {termination.model=desk}
                .environment(\.locale,language.locale)
        }
        .defaultSize(width:1140,height:720)
        .windowResizability(.contentMinSize)
        #endif
        Window(L("ScopeDesk User Guide"), id: "guide") {
            GuideView(library: guide)
                .environment(\.locale, language.locale)
        }
        .defaultSize(width: 1080, height: 760)
        .windowResizability(.contentMinSize)
        Settings { DeskSettings(language: language) }
    }
}
