import AppKit

@main @MainActor
final class ScopeDeskEntry: NSObject, NSApplicationDelegate {
    static func main() {
        if Array(CommandLine.arguments.dropFirst()) == ["--check"] {
            do {
                let build = try DeskLauncher.check().build
                guard let version=build.linkVersion else { throw DeskLauncher.Failure.installation }
                print("PXIeHost", build.number, "ScopeDesk", version)
            } catch {
                let message = ((error as? DeskLauncher.Failure) ?? .installation).message
                FileHandle.standardError.write(Data((message+"\n").utf8))
                exit(1)
            }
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
