import AppKit

/// An ordinary run has no file or device dependencies. --running is the
/// separate integration test for an already open native ScopeDesk window.
@main @MainActor
enum DeskLauncherChecks {
    static func main() async throws {
        let info: [String: Any] = [
            "CFBundleIdentifier": "com.allegro.pxiehost", "CFBundleExecutable": "PXIeHost",
            "CFBundleVersion": "280", "SD200DeskLinkVersion": 280, "SD200NativeDesk": true
        ]
        precondition(DeskHostIdentity.executable.path == "/Applications/PXIeHost.app/Contents/MacOS/PXIeHost")
        precondition(DeskHostBuild(info)?.linkVersion == 280)
        for (key, value) in [
            ("CFBundleIdentifier", "com.example"), ("CFBundleExecutable", "Other"),
            ("CFBundleVersion", "01"), ("CFBundleVersion", "0"), ("CFBundleVersion", "1000000000"),
            ("SD200NativeDesk", false), ("SD200DeskLinkVersion", 17), ("SD200DeskLinkVersion", 65536)
        ] as [(String, Any)] {
            var draft = info
            draft[key] = value
            precondition(DeskHostBuild(draft)?.linkVersion == nil)
            draft.removeValue(forKey: key)
            precondition(DeskHostBuild(draft)?.linkVersion == nil)
        }
        print("Checked fixed host path and rejected 16 invalid or incomplete host descriptions")
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--resources" {
            let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            var seen = Set<String>()
            for locale in ["en", "zh-Hans"] {
                guard let bundle = Bundle(url: root.appendingPathComponent(locale + ".lproj")) else {
                    throw DeskLauncher.Failure.installation
                }
                for key in ["host.installation", "host.running", "host.opening"] {
                    let line = bundle.localizedString(forKey: key, value: nil, table: nil)
                    precondition(!line.isEmpty && line != key && seen.insert(line).inserted)
                }
            }
            print("Verified English and Simplified Chinese launcher messages")
            return
        }
        guard Array(CommandLine.arguments.dropFirst()) == ["--running"] else { return }
        let id = DeskHostIdentity.identifier
        let current = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        guard current.count == 1, let original = current.first, original.isFinishedLaunching else {
            throw DeskLauncher.Failure.running
        }
        let opened = try await DeskLauncher.open(activate: false)
        let next = NSRunningApplication.runningApplications(withBundleIdentifier: id)
        guard next.count == 1, original.processIdentifier == opened.processIdentifier,
              next.first?.processIdentifier == opened.processIdentifier else {
            throw DeskLauncher.Failure.running
        }
        print("Reused the verified PXIeHost application", opened.processIdentifier)
    }
}
