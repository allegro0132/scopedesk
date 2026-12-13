import SwiftUI

@main
struct ScopeDeskApp: App {
    @StateObject private var desk = DeskModel()
    @StateObject private var guide = GuideLibrary()
    var body: some Scene {
        Window("ScopeDesk", id: "scope") {
            DeskWorkspace(desk: desk)
        }
        .defaultSize(width: 1350, height: 842)
        .windowResizability(.contentMinSize)
        .commands { DeskCommands(desk: desk, guide: guide) }
        Window("ScopeDesk 使用指南", id: "guide") {
            GuideView(library: guide)
        }
        .defaultSize(width: 1080, height: 760)
        .windowResizability(.contentMinSize)
    }
}
