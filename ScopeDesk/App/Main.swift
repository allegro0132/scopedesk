import SwiftUI

@main
struct ScopeDeskApp: App {
    @StateObject private var desk = DeskModel()
    var body: some Scene {
        Window("ScopeDesk", id: "scope") {
            DeskWorkspace(desk: desk)
        }
        .defaultSize(width: 1350, height: 842)
        .windowResizability(.contentMinSize)
    }
}
