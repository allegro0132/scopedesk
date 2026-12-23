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
        precondition(DeskHostIdentity.executable.path == DeskHostIdentity.bundle.path + "/Contents/MacOS/PXIeHost")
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
        let build=DeskHostBuild(info)!
        let disk=DeskLauncher.Image(build:build,codeID:Data(repeating:17,count:20))!
        precondition(DeskLauncher.Image(build:build,codeID:Data())==nil)
        try disk.check(disk)
        do {
            try disk.check(DeskLauncher.Image(build:build,codeID:Data(repeating:19,count:20))!)
            preconditionFailure("A different binary with the same version was accepted")
        } catch DeskLauncher.Failure.running {}
        var newInfo=info
        newInfo["CFBundleVersion"]="292"
        newInfo["SD200DeskLinkVersion"]=292
        let installed=DeskLauncher.Image(build:DeskHostBuild(newInfo)!,codeID:Data(repeating:22,count:20))!
        do {
            try installed.check(disk)
            preconditionFailure("An older process would have been activated")
        } catch DeskLauncher.Failure.stale(280,292) {}
        print("Verified the running code identity, including changed binaries and stale installations")
        print("Checked fixed host path and rejected 16 invalid or incomplete host descriptions")
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--resources" {
            let root = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
            var seen = Set<String>()
            for locale in ["en", "zh-Hans"] {
                guard let bundle = Bundle(url: root.appendingPathComponent(locale + ".lproj")) else {
                    throw DeskLauncher.Failure.installation
                }
                for key in ["host.installation", "host.running", "host.opening", "host.stale"] {
                    let line = bundle.localizedString(forKey: key, value: nil, table: nil)
                    precondition(!line.isEmpty && line != key && seen.insert(line).inserted)
                    if key=="host.stale" {
                        let warning=String(format:line,280,292)
                        precondition(warning.contains("280") && warning.contains("292"))
                    }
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
