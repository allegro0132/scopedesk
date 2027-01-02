import Foundation
#if os(macOS)
import IOKit
import Security

/// Display only. Registration and host builds can differ from the extension
/// attached to a port. Match the service's code directory hash instead.
actor DeskDriverBuild {
    static let shared = DeskDriverBuild()
    private var builds = [String:String]()

    func lookup(_ serviceID: UInt64) -> String? {
        guard serviceID != 0 else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(serviceID))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        let identifier = "com.allegro.pxiehost.probe"
        guard let match = IORegistryEntryCreateCFProperty(service, "IOMatchedPersonality" as CFString,
                                                          kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String:Any],
              match["IOUserServerName"] as? String == identifier,
              let hash = match["IOUserServerCDHash"] as? String else { return nil }
        let root = URL(fileURLWithPath:"/Library/SystemExtensions", isDirectory:true)
        if let build = builds[hash] { return build }
        guard let folders = try? FileManager.default.contentsOfDirectory(at:root, includingPropertiesForKeys:nil)
        else { return nil }
        for folder in folders where UUID(uuidString:folder.lastPathComponent) != nil {
            let url = folder.appendingPathComponent(identifier + ".dext")
            var code: SecStaticCode?
            var info: CFDictionary?
            guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess, let code,
                  SecCodeCopySigningInformation(code, SecCSFlags(rawValue:kSecCSSigningInformation), &info) == errSecSuccess,
                  let fields = info as? [String:Any],
                  let digest = fields[kSecCodeInfoUnique as String] as? Data,
                  digest.map({String(format:"%02x",$0)}).joined() == hash,
                  let data = try? Data(contentsOf:url.appendingPathComponent("Contents/Info.plist")),
                  let plist = try? PropertyListSerialization.propertyList(from:data,format:nil) as? [String:Any],
                  plist["CFBundleIdentifier"] as? String == identifier,
                  let build = plist["CFBundleVersion"] as? String else { continue }
            builds[hash] = build
            return build
        }
        return nil
    }
}
#endif

// Product-facing contract names are independent of the numeric wire ABI.
// Leave unfamiliar interfaces identifiable during a mixed-version upgrade.
func deskContract(_ api: Int) -> String {
    api == 309 ? "v1" : "ABI " + String(api)
}

/// Only for troubleshooting an unmatched installation. Package build numbers
/// and macOS registration flags are never proof of a PCI binding or ABI.
struct DeskDriverEntry:Equatable,Sendable {
    enum State:Equatable,Sendable {
        case enabled,approval,removing,disabled,reboot,unknown
    }
    let build:Int
    let state:State

    /// Keep only our team's exact bundle and product. Ignore the localized
    /// heading. Do not keep raw output, unrelated teams or unrecognized text.
    static func parse(_ data:Data) -> [Self]? {
        guard data.count<=1_048_576,let text=String(data:data,encoding:.utf8) else {return nil}
        let bundle="com.allegro.pxiehost.probe"
        var entries=[Self]()
        for line in text.split(whereSeparator:\.isNewline) where line.contains(bundle) {
            let fields=line.split(separator:"\t",omittingEmptySubsequences:false)
                .map {String($0.trimmingCharacters(in:.whitespaces))}
            guard fields.count==6,fields[2]=="XMK4M33WP7",fields[4]=="PXIeProbe",
                  fields[3].hasPrefix(bundle+" ("),fields[3].hasSuffix(")"),
                  let slash=fields[3].lastIndex(of:"/"),
                  ["","*"].contains(fields[0]),["","*"].contains(fields[1]) else {continue}
            let version=fields[3].dropFirst(bundle.count+2).prefix(while:{$0 != "/"})
            let raw=String(fields[3][fields[3].index(after:slash)...].dropLast())
            guard !version.isEmpty,version.utf8.allSatisfy({$0==46 || (48...57).contains($0)}),
                  fields[3]==bundle+" ("+String(version)+"/"+raw+")",
                  let build=Int(raw),(1...999999999).contains(build),raw==String(build) else {continue}
            let state:State
            switch fields[5] {
            case "[activated enabled]" where fields[0]=="*" && fields[1]=="*":state = .enabled
            case "[activated waiting for user]", "[activated waiting for user approval]":state = .approval
            case "[activated disabled]":state = .disabled
            case "[terminating for upgrade via delegate]", "[terminating via delegate]",
                 "[terminating for upgrade]", "[terminating]":state = .removing
            case "[terminated waiting to uninstall on reboot]", "[activated waiting for reboot]",
                 "[terminated waiting for reboot]":state = .reboot
            default:state = .unknown
            }
            entries.append(.init(build:build,state:state))
        }
        guard !entries.isEmpty,entries.count<=8,Set(entries.map(\.build)).count==entries.count else {return nil}
        return entries.sorted{$0.build>$1.build}
    }
}

enum DeskDriverCheck:Equatable,Sendable {
    case idle,checking,unavailable,observed([DeskDriverEntry])
}

extension DeskDeviceState {
    var awaitingDriverPair:Bool {
        switch self {
        case .empty,.controller,.single,.interrupted: return true
        default: return false
        }
    }

    var needsDriverInfo:Bool {
        switch self {
        case .noService,.incompatible,.changed,.hostMissing,.hostInvalid,.accessDenied,.fault:return true
        default:return false
        }
    }
}

@MainActor
extension DeskModel {
    func clearDriverInfo() {
        driverLookup?.cancel()
        driverLookup=nil
        driverLookupToken=nil
        if driverCheck != .idle {driverCheck = .idle}
    }

    /// Run outside the link and calibration paths and never on a healthy
    /// connection. Idle inventory ticks must not launch any processes.
    func updateDriverInfo(_ origin:DeskObservation,using source:DeskDiscovery,refresh:Bool) {
        var inspect = origin.state.needsDriverInfo && !origin.endpoints.isEmpty
        var visible=devices.displaying || showingLive
        #if PXIE_NATIVE_DESK && os(macOS)
        visible = visible || showingFleet
        // Keep the in-progress upgrade visible while the legacy driver unloads.
        if continuingDriverUpdate && origin.state.awaitingDriverPair { inspect = true }
        if pendingFleetUpgrade {inspect=true}
        #endif
        guard inspect else {
            clearDriverInfo()
            return
        }
        guard !devicesSleeping,visible,!locked,let query=source.driverListing,
              driverLookup==nil,driverCheck == .idle || refresh else {return}
        let token=UUID()
        driverLookupToken=token
        driverCheck = .checking
        driverLookup=Task { [weak self] in
            let worker=Task.detached(priority:.utility) { ()->[DeskDriverEntry]? in
                guard !Task.isCancelled,let data=try? query(),!Task.isCancelled else {return nil}
                return DeskDriverEntry.parse(data)
            }
            let result=await withTaskCancellationHandler(operation:{await worker.value},onCancel:{worker.cancel()})
            guard let self,self.driverLookupToken==token else {return}
            self.driverLookupToken=nil
            self.driverLookup=nil
            guard !Task.isCancelled,self.devices.observation.binding==origin.binding,
                  self.devices.observation.state==origin.state,!self.devicesSleeping else {
                self.driverCheck = .idle
                return
            }
            if let result {
                self.driverCheck = .observed(result)
                #if PXIE_NATIVE_DESK && os(macOS)
                self.resumeDriverUpgrade(result)
                #endif
            }
            else {self.driverCheck = .unavailable}
        }
    }
}

/// Registration and card attachments can change independently during replacement.
enum DeskDriverStep: Equatable {
    case previousUpdate(Int, Int), attach, removingDriver, confirmRemoval, reactivate, waitingForRemoval
    case checking, install, update, approval, verifying, reconnect, restart, newerApp

    // A disabled registration still exists. Only offer a fresh activation
    // after the system no longer lists an enabled or pending target.
    func recovering(_ repairing:Bool) -> Self {
        if repairing && (self == .install || self == .update) {return .reactivate}
        return self
    }

    static func resolve(_ check: DeskDriverCheck, target: Int, versions: [Int?],
                        incompatible: Bool) -> Self {
        if versions.compactMap({ $0 }).contains(where: { $0 > target }) { return .newerApp }
        switch check {
        case .idle, .checking: return .checking
        case .observed(let entries):
            if entries.contains(where: { $0.build > target && [.enabled,.approval,.disabled].contains($0.state) }) {
                return .newerApp
            }
            switch entries.first(where: { $0.build == target })?.state {
            case .approval, .disabled: return .approval
            case .reboot: return .restart
            case .removing: return .waitingForRemoval
            case .enabled: return versions.compactMap({$0}).isEmpty ? .attach : .reconnect
            default: break
            }
            if let enabled = entries.first(where: { $0.build < target && $0.state == .enabled }) {
                // sysextd rejects a third activation until the previous upgrade finishes.
                if let old = entries.first(where: { $0.state == .removing && $0.build < enabled.build }) {
                    return .previousUpdate(old.build, enabled.build)
                }
                return .update
            }
        case .unavailable: break
        }
        return incompatible ? .update : .install
    }
}

extension DeskDriverEntry {
    static func canRemove(_ check:DeskDriverCheck,target:Int) -> Bool {
        guard case .observed(let entries)=check,
              !entries.contains(where:{$0.build>target || $0.state == .reboot || $0.state == .approval}) else {return false}
        return entries.filter { $0.state == .enabled || $0.state == .disabled }.count == 1
    }

    static func canRetire(_ entries: [Self], target: Int, cards: [InstrumentStatus.Card]) -> Bool {
        guard cards.map(\.port) == [2,3], let old = cards.first?.probe["ProbeVersion"],
              old >= 306, old < target, entries.filter({ $0.state == .enabled }).map(\.build) == [target],
              entries.contains(.init(build: old, state: .removing)),
              Set(cards.compactMap(\.serviceID)).count == 2 else { return false }
        return cards.allSatisfy { $0.probe["ProbeVersion"] == old && $0.probe["UpgradeProtocol"] == 1 }
    }
}
