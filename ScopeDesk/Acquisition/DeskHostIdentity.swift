import Foundation
import Security

/// A single, fixed destination for the CLI client, native workspace and
/// Finder launcher. This file contains no driver imports or process control.
enum DeskHostIdentity {
    static let identifier = "com.allegro.pxiehost"
    #if os(macOS)
    static let installed = URL(fileURLWithPath: "/Applications/ScopeDesk.app", isDirectory: true)
    static let legacy = URL(fileURLWithPath: "/Applications/PXIeHost.app", isDirectory: true)
    static let bundle = FileManager.default.fileExists(atPath: installed.appendingPathComponent("Contents/MacOS/PXIeHost").path) ? installed : legacy
    static let executable = bundle.appendingPathComponent("Contents/MacOS/PXIeHost")
    static func verifiedRule() -> SecRequirement? {
        let requirement = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"XMK4M33WP7\""
        var signed: SecStaticCode?, rule: SecRequirement?
        guard executable.resolvingSymlinksInPath().path == executable.path,
              SecStaticCodeCreateWithPath(bundle as CFURL, [], &signed) == errSecSuccess,
              SecRequirementCreateWithString(requirement as CFString, [], &rule) == errSecSuccess,
              let signed, let rule,
              SecStaticCodeCheckValidity(signed, SecCSFlags(rawValue: kSecCSStrictValidate), rule) == errSecSuccess
        else { return nil }
        return rule
    }
    #else
    static let bundle = Bundle.main.bundleURL
    static let executable = Bundle.main.executableURL ?? bundle.appendingPathComponent("PXIeHost")
    #endif
}

/// Package information for troubleshooting only. The build number and
/// active DEXT ABI can differ during an upgrade. Neither authenticates a
/// host or allows opening a driver. A proof still requires checkedHost().
struct DeskHostBuild: Equatable, Sendable {
    let number: Int
    let linkVersion: Int?
    let streamPreview: Bool
    let streamForward: Bool
    let fleetDriver:Bool

    init?(_ info:[String:Any]) {
        guard info["CFBundleIdentifier"] as? String == DeskHostIdentity.identifier,
              info["CFBundleExecutable"] as? String == "PXIeHost",
              let raw = info["CFBundleVersion"] as? String, let build = Int(raw),
              (1...999999999).contains(build), String(build) == raw else { return nil }
        number = build
        if info["SD200NativeDesk"] as? Bool == true,
           let api = info["SD200DeskLinkVersion"] as? Int, (18..<65536).contains(api) {
            linkVersion = api
            streamPreview = info["SD200RAMPreview"] as? String == "windows-1"
            streamForward = streamPreview && info["SD200RAMForward"] as? String == "frames-1"
            fleetDriver = api==309 && build>=310 && info["PXIeFleetProtocol"] as? Int==1
        } else {
            linkVersion = nil
            streamPreview = false
            streamForward = false
            fleetDriver = false
        }
    }

    static var plist: URL {
        #if os(macOS)
        DeskHostIdentity.bundle.appendingPathComponent("Contents/Info.plist")
        #else
        DeskHostIdentity.bundle.appendingPathComponent("Info.plist")
        #endif
    }

    static func read() -> DeskHostBuild? {
        let url = plist
        guard url.resolvingSymlinksInPath().path == url.path,
              let attributes = try? FileManager.default.attributesOfItem(atPath:url.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, (1...65536).contains(size.intValue),
              let file = try? FileHandle(forReadingFrom:url) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount:65537), data.count == size.intValue,
              let info = try? PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any]
        else { return nil }
        return DeskHostBuild(info)
    }
}
