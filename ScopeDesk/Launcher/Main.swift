import AppKit

@main @MainActor
final class ScopeDeskEntry: NSObject, NSApplicationDelegate {
    static func main() {
        if Array(CommandLine.arguments.dropFirst()) == ["--check"] {
            guard let build = try? DeskLauncher.check(), let version = build.linkVersion else { exit(1) }
            print("PXIeHost", build.number, "ScopeDesk", version)
            return
        }
        let app = NSApplication.shared
        let delegate = ScopeDeskEntry()
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            do {
                _ = try await DeskLauncher.open(activate: true)
            } catch {
                let alert = NSAlert()
                alert.messageText = "ScopeDesk"
                alert.informativeText = ((error as? DeskLauncher.Failure) ?? .opening).message
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
            NSApp.terminate(nil)
        }
    }
}
