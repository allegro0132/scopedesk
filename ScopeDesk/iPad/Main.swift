import SwiftUI

// Xcode can still offer both iOS destinations for a single-SDK project.
#if targetEnvironment(simulator) && PXIE_PAD_DEVICE
#error("Use the simulator project to run ScopeDesk without DriverKit.")
#elseif !targetEnvironment(simulator) && PXIE_PAD_SIMULATOR
#error("Use a device project to install ScopeDesk on an iPad.")
#endif

@main @MainActor
struct ScopeDeskPadApp: App {
    @StateObject private var language = DeskLanguage()
    @StateObject private var hardware: DeskModel

    init() {
        let owner = DeskModel()
        #if !PXIE_PAD_MINI
        owner.beginDeviceWorkspace(live:true)
        #endif
        _hardware = StateObject(wrappedValue:owner)
    }

    var body: some Scene {
        WindowGroup {
            PadWorkspace(owner:hardware, language:language)
                .preferredColorScheme(.dark)
                .environment(\.locale, language.locale)
        }
    }
}
