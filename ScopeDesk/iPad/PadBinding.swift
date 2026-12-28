import CryptoKit
import Foundation
import IOKit

/// PCI bus numbers belong to the host. The developer Mac and iPad may
/// enumerate the same switch at different addresses. Only export the iPad's
/// addresses and a fingerprint of their common tunnel, never registry IDs.
struct PadBinding: Codable, Equatable {
    let version: Int
    let tunnelSHA256: String
    let port2, port3, port4: Int

    static var captureBuild: Bool {
        Bundle.main.object(forInfoDictionaryKey:"SD200AcquisitionDriver") as? Bool == true
    }

    static func canExport(_ status: InstrumentStatus?) -> Bool {
        guard !captureBuild, let status, status.otherTunnelFunctions ?? 0 == 0,
              DeskDiscovery.eligible(status) == .incompatible, status.probeOK,
              status.cards.allSatisfy({ $0.probe["ProbeVersion"] == 4 && $0.probe["PCICommand"] == 0 &&
                  $0.probe["IDStatus"] == 0 && $0.probe["FPGAProbe"] == 0 && $0.probe["iPadClientPolicy"] == nil &&
                  $0.probe["BAR0Type"] == 0 && $0.probe["iPadSurvey"] == 1 }) else {return false}
        return true
    }

    #if os(iOS) && !targetEnvironment(simulator)
    private static func tunnel(_ node: Endpoint) throws -> Data {
        let service = IOServiceGetMatchingService(kIOMainPortDefault,IORegistryEntryIDMatching(node.registryID))
        guard service != 0 else {throw SD200Plan.changed}
        defer {IOObjectRelease(service)}
        guard let data = IORegistryEntrySearchCFProperty(service, kIOServicePlane, "Tunnel Endpoint GUID" as CFString,
                kCFAllocatorDefault, IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)) as? Data,
              data.count == 8, Set(data).count > 1 else {
            throw ScopeError(L("iPadOS did not expose the Thunderbolt endpoint identity. The chassis cannot be bound."))
        }
        return data
    }

    private static func read(_ expected: InstrumentStatus) throws -> Self {
        let scan = try Chassis.scanForDesk()
        let chassis = scan.chassis
        guard scan.other == 0, try DeskDiscovery.decode(chassis) == expected, canExport(expected)
            else {throw SD200Plan.changed}
        try chassis.verifyTunnelMembers()
        return try map(chassis,tunnel:tunnel)
    }

    static func canReadIdentity(_ status:InstrumentStatus?) -> Bool? {
        guard let status,canExport(status) else {return nil}
        return (try? read(status)) != nil
    }
    #endif

    static func map(_ chassis: Chassis,tunnel:(Endpoint)throws->Data) throws -> Self {
        guard canExport(try DeskDiscovery.decode(chassis)) else {throw SD200Plan.changed}
        let nodes = chassis.cards + chassis.controllers
        let endpoints = try nodes.map(tunnel)
        let addresses = nodes.compactMap(\.address)
        guard Set(endpoints).count == 1, let guid = endpoints.first, guid.count==8, Set(guid).count>1,
              addresses.count == 3,
              Set(addresses).count == 3, nodes.allSatisfy({ node in
                  guard let address = node.address, address > 0, address & 0xff == 0 else {return false}
                  return node.bdf == "\(address >> 8):0:0"
              }) else {throw SD200Plan.changed}
        let fingerprint = SHA256.hash(data:guid).map {String(format:"%02x",$0)}.joined()
        return Self(version:1, tunnelSHA256:fingerprint, port2:addresses[0], port3:addresses[1], port4:addresses[2])
    }

    static func export(_ expected: InstrumentStatus) throws -> URL {
        #if !os(iOS) || targetEnvironment(simulator)
        throw SD200Plan.changed
        #else
        let first = try read(expected)
        guard try read(expected) == first else {throw SD200Plan.changed}
        let url = URL.temporaryDirectory.appendingPathComponent("ScopeDesk-iPad-\(UUID().uuidString.prefix(8)).json")
        try JSONEncoder().encode(first).write(to:url,options:[.withoutOverwriting, .completeFileProtection])
        return url
        #endif
    }
}
