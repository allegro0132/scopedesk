import AppKit
import Security

/// A Finder entry point for the native workbench. No driver, document,
/// Apple event, command line or caller-supplied destination is forwarded.
@MainActor
enum DeskLauncher {
    enum Failure: Error {
        case installation, running, opening
        case stale(Int,Int)

        var message: String {
            switch self {
            case .installation: return NSLocalizedString("host.installation", comment: "ScopeDesk launcher error")
            case .stale(let running,let installed):
                let text=NSLocalizedString("host.stale", comment: "Loaded and installed PXIeHost versions")
                return String(format:text,running,installed)
            case .running: return NSLocalizedString("host.running", comment: "ScopeDesk launcher error")
            case .opening: return NSLocalizedString("host.opening", comment: "ScopeDesk launcher error")
            }
        }
    }

    /// The host may have been exchanged on disk while a user keeps the
    /// previous workspace open. A valid team signature alone describes both.
    struct Image:Equatable {
        let build:DeskHostBuild
        let codeID:Data

        init?(build:DeskHostBuild,codeID:Data) {
            guard build.linkVersion != nil,!codeID.isEmpty else {return nil}
            self.build=build
            self.codeID=codeID
        }

        static func read(_ code:SecStaticCode) -> Self? {
            var details:CFDictionary?
            guard SecCodeCopySigningInformation(code,SecCSFlags(rawValue:kSecCSSigningInformation),
                                                &details)==errSecSuccess,
                  let keys=details as? [String:Any],
                  keys[kSecCodeInfoIdentifier as String] as? String==DeskHostIdentity.identifier,
                  let id=keys[kSecCodeInfoUnique as String] as? Data,
                  let plist=keys[kSecCodeInfoPList as String] as? [String:Any],
                  let build=DeskHostBuild(plist) else {return nil}
            return Self(build:build,codeID:id)
        }

        func check(_ loaded:Self) throws {
            if loaded.build.number != build.number {
                throw Failure.stale(loaded.build.number,build.number)
            }
            guard loaded==self else {throw Failure.running}
        }
    }

    private static func validate(_ app:NSRunningApplication,rule:SecRequirement,installed:Image) throws {
        let attributes=[kSecGuestAttributePid as String:NSNumber(value:app.processIdentifier)]
        var code:SecCode?,resident:SecStaticCode?
        guard !app.isTerminated,app.bundleIdentifier==DeskHostIdentity.identifier,
              app.bundleURL?.standardizedFileURL.path==DeskHostIdentity.bundle.path,
              app.executableURL?.standardizedFileURL.path==DeskHostIdentity.executable.path,
              SecCodeCopyGuestWithAttributes(nil,attributes as CFDictionary,[],&code)==errSecSuccess,
              let code,SecCodeCheckValidity(code,[],rule)==errSecSuccess,
              SecCodeCopyStaticCode(code,[],&resident)==errSecSuccess,let resident,
              let loaded=Image.read(resident),!app.isTerminated else {throw Failure.running}
        try installed.check(loaded)
    }

    static func check() throws -> Image {
        var signed:SecStaticCode?
        guard let rule=DeskHostIdentity.verifiedRule(),
              SecStaticCodeCreateWithPath(DeskHostIdentity.bundle as CFURL,[],&signed)==errSecSuccess,
              let signed,SecStaticCodeCheckValidity(signed,SecCSFlags(rawValue:kSecCSStrictValidate),rule)==errSecSuccess,
              let installed=Image.read(signed),installed.build==DeskHostBuild.read()
        else {throw Failure.installation}
        let running=NSRunningApplication.runningApplications(withBundleIdentifier:DeskHostIdentity.identifier)
        guard running.count<=1 else {throw Failure.running}
        if let app=running.first {try validate(app,rule:rule,installed:installed)}
        return installed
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
        guard try check() == build, let rule = DeskHostIdentity.verifiedRule() else {throw Failure.running}
        try validate(app,rule:rule,installed:build)
        return app
    }
}
