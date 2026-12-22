import SwiftUI

#if !PXIE_NATIVE_DESK
@main
#endif
@MainActor
struct ScopeDeskApp: App {
    @StateObject private var language: DeskLanguage
    @StateObject private var desk: DeskModel
    @StateObject private var guide: GuideLibrary

    init() {
        let preferences = DeskLanguage()
        _language = StateObject(wrappedValue: preferences)
        let model = DeskModel()
        model.devices.automatic = UserDefaults.standard.object(forKey: DeskModel.autoConnectKey) as? Bool ?? true
        if !model.devices.automatic { model.devices.observation = DeskObservation(.paused) }
        _desk = StateObject(wrappedValue: model)
        _guide = StateObject(wrappedValue: GuideLibrary(language: preferences))
    }

    var body: some Scene {
        Window("ScopeDesk", id: "scope") {
            DeskWorkspace(desk: desk, language: language)
                .task { await desk.watchDevices() }
        }
        .defaultSize(width: 1350, height: 842)
        .windowResizability(.contentMinSize)
        .commands { DeskCommands(desk: desk, guide: guide, language: language) }
        Window(L("ScopeDesk User Guide"), id: "guide") {
            GuideView(library: guide)
                .environment(\.locale, language.locale)
        }
        .defaultSize(width: 1080, height: 760)
        .windowResizability(.contentMinSize)
        Settings { DeskSettings(language: language) }
    }
}
