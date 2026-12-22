import Foundation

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
        guard origin.state.needsDriverInfo, !origin.endpoints.isEmpty else {
            clearDriverInfo()
            return
        }
        guard !devicesSleeping,devices.displaying,!locked,let query=source.driverListing,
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
            if let result {self.driverCheck = .observed(result)}
            else {self.driverCheck = .unavailable}
        }
    }
}
