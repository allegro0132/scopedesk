import AppKit
import Security

/// A Finder entry point for the native workbench. No driver, document,
/// Apple event, command line or caller-supplied destination is forwarded.
@MainActor
enum DeskLauncher {
    enum Failure: Error {
        case installation, running, opening

        var message: String {
            switch self {
            case .installation: return NSLocalizedString("host.installation", comment: "ScopeDesk launcher error")
            case .running: return NSLocalizedString("host.running", comment: "ScopeDesk launcher error")
            case .opening: return NSLocalizedString("host.opening", comment: "ScopeDesk launcher error")
            }
        }
    }

    static func matches(_ app: NSRunningApplication, rule: SecRequirement) -> Bool {
        let attributes = [kSecGuestAttributePid as String: NSNumber(value: app.processIdentifier)]
        var code: SecCode?
        return !app.isTerminated && app.bundleIdentifier == DeskHostIdentity.identifier &&
            app.bundleURL?.standardizedFileURL.path == DeskHostIdentity.bundle.path &&
            app.executableURL?.standardizedFileURL.path == DeskHostIdentity.executable.path &&
            SecCodeCopyGuestWithAttributes(nil, attributes as CFDictionary, [], &code) == errSecSuccess &&
            code.map { SecCodeCheckValidity($0, [], rule) == errSecSuccess } == true
    }

    static func check() throws -> DeskHostBuild {
        guard let build = DeskHostBuild.read(), build.linkVersion != nil,
              let rule = DeskHostIdentity.verifiedRule(), DeskHostBuild.read() == build else {
            throw Failure.installation
        }
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: DeskHostIdentity.identifier)
        guard running.count <= 1, running.allSatisfy({ matches($0, rule: rule) }) else { throw Failure.running }
        return build
    }

    static func open(activate: Bool) async throws -> NSRunningApplication {
        let build = try check()
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activate
        config.createsNewApplicationInstance = false
        let app: NSRunningApplication
        do {
            app = try await NSWorkspace.shared.openApplication(at: DeskHostIdentity.bundle, configuration: config)
        } catch { throw Failure.opening }
        guard try check() == build, let rule = DeskHostIdentity.verifiedRule(), matches(app, rule: rule)
        else { throw Failure.running }
        return app
    }
}
