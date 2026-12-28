import Foundation
#if !PXIE_PAD_MINI
import IOKit
#endif

/// A snapshot of one PCI function. Registry IDs and BDFs expire on disconnect.
struct Endpoint: Encodable, Equatable {
    let registryID: UInt64
    let switchID: UInt64?
    let port: Int?
    let bdf: String
    let revision: Int
    let channels: Int  // zero for the 8379
    let barBytes: Int
    let resourced: Bool
    let generation: Int
    let lanes: Int
    let probe: [String: Int]
    // A DEXT can be replaced without changing the parent PCI registry ID.
    // Keep it separate from firmware-reported properties.
    var serviceID: UInt64? = nil

    var address: Int? {
        let parts = bdf.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count <= 3, parts[1].count <= 2, parts[2].count == 1,
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let bus = UInt8(parts[0]), let device = UInt8(parts[1]),
              device < 32, let function = UInt8(parts[2]), function < 8 else { return nil }
        return Int(bus) << 8 | Int(device) << 3 | Int(function)
    }

    var probeOK: Bool {
        guard let address, channels == 2, revision >= 0, resourced, barBytes == 0x40000,
              probe["ChassisPort"] == nil || (probe["ChassisPort"] == port &&
                  (port == 2 || port == 3 || (probe["FleetProtocol"] == 1 &&
                       port != 4 && (0...255).contains(port ?? -1)))),
              (2...309).contains(probe["ProbeVersion", default: 0]),
              [0, 4, 8, 12].contains(probe["BAR0Type", default: -1]),
              (0..<0xffff).contains(probe["PCICommand", default: -1]),
              (0..<0xffff).contains(probe["DeviceControl", default: -1]),
              probe["BDF"] == address, probe["BAR0Bytes"] == barBytes,
              probe["Revision"] == revision, probe["Channels"] == channels,
              probe["Subsystem"] == 0x76d01093, let status = probe["LinkStatus"],
              (1..<0xffff).contains(status), status & 15 == generation, (status >> 4) & 63 == lanes,
              status & 0x800 == 0, (0..<8).contains(probe["IDStatus", default: -1]),
              [1, 2, 4, 8, 12, 16, 32].contains(lanes), (1...6).contains(generation) else { return false }
        return true
    }

    var chipOK: Bool {
        probeOK && probe["IDStatus"] == 1 && probe["BAR0Type"] == 0 && revision == 0
            && probe["PCICommand", default: 4] & 4 == 0 && generation == 1 && lanes == 4
            && probe["ChipSignature"] == 0xc0107ad0
            && probe["ChipSubsystem"] == 0x76d01093
    }

    var fpgaSignatureOK: Bool {
        guard chipOK, (4...309).contains(probe["ProbeVersion", default: 0]), probe["FPGAProbe"] == 2,
              let status = probe["ConfigStatus"], (0..<0xffffffff).contains(status),
              status & 0x20 != 0, probe["FPGASignature"] == 0x4f68696f,
              probe["CoreDescriptor"] == 0x50489030, probe["IOPortDescriptor"] == 0x02090004,
              probe["DMABase"] == 0x2000,
              probe["TopazStage"] == nil || verifiedAtLoad,
              probe["Recheck"] == nil || probe["RecheckRestored"] == 1 else { return false }
        return true
    }

    // Keep completed transfers separate from the last observation of DONE.
    // Rechecking or rebinding can change what the driver currently observes.
    var verifiedAtLoad: Bool {
        guard chipOK, let version = probe["ProbeVersion"], (5...309).contains(version),
              probe["TopazStage"] == 8, probe["TopazRestored"] == 1, probe["TopazFailure"] == 0,
              probe["TopazWords"] == 1_481_666, probe["TopazDrains"] == 185_209,
              let current = probe["Info14"], (0..<0xffffffff).contains(current),
              let oldest = probe["Info18"], (0..<0xffffffff).contains(oldest),
              let done = probe[version >= 7 ? "TopazDoneStatus" : "ConfigStatus"],
              (0..<0xffffffff).contains(done), done & 0x20 != 0,
              probe[version >= 7 ? "TopazSignature" : "FPGASignature"] == 0x4f68696f
        else { return false }
        return true
    }

    var fpgaDescription: String {
        if fpgaSignatureOK { return probe["Recheck"] == nil ? "Ohio signature matches" : "Ohio recheck passed" }
        guard chipOK, (4...309).contains(probe["ProbeVersion", default: 0]) else { return "Not checked" }
        switch probe["FPGAProbe"] {
        case 0: return "Not checked"
        case 1: return verifiedAtLoad ? "Previously verified; done bit is now zero" : "Done bit is zero; signature was not read"
        case 3: return "Read failed"
        case 4: return "Signature mismatch"
        case 5: return "Interface capability mismatch"
        default: return "Inconsistent data"
        }
    }

    var diagnostic: String? {
        if probe.isEmpty { return "No registered PXIeProbe service detected" }
        if probe["IDStatus"] == 8 { return "PCI command restore verification failed. Stop using the device and check its state" }
        if !probeOK { return "Probe data conflicts with current PCI resources or uses an incompatible version" }
        switch probe["IDStatus"] {
        case 0: return "This version reads PCI configuration only"
        case 2: return "Device is ineligible for restricted identification. Its registry ID may have changed after reconnection"
        case 3: return "Device busy; identification skipped"
        case 4: return "Could not confirm memory decode state"
        case 5: return "No valid interface chip signature"
        case 6: return "Unknown interface chip signature"
        case 7: return "Interface chip subsystem does not match the 5160"
        default:
            if !chipOK { return "Interface chip signature verification failed" }
            if probe["ProbeVersion"] == 2 { return "Probe version v2 has no transport capability descriptor" }
            if Transport(self) == nil { return "Capability descriptor is incomplete or exceeds BAR0 bounds" }
            return nil
        }
    }
}

struct FPGAStatus: Encodable, Equatable {
    let observation: String
    let verifiedAtLoad: Bool
    let lastSignatureOK: Bool
    let rechecks: Int
    let currentFWVersion: Int?
    let oldestCompatibleFWVersion: Int?

    init(_ card: Endpoint) {
        let p = card.probe
        verifiedAtLoad = card.verifiedAtLoad
        lastSignatureOK = card.fpgaSignatureOK
        rechecks = p["Recheck", default: 0]
        observation = rechecks > 0 ? "recheck" : p["TopazStage"] != nil ? "transfer" :
            p["FPGAProbe", default: 0] > 0 ? "bind" : "unavailable"
        currentFWVersion = verifiedAtLoad ? p["Info14"] : nil
        oldestCompatibleFWVersion = verifiedAtLoad ? p["Info18"] : nil
    }
}

/// Only accept a complete, restored inventory for the same FPGA. The
/// capacity is a declaration, not a memory test or a packing guarantee.
struct BoardInventory: Encodable, Equatable {
    let hardwareVersion: Int
    let oldestCompatibleHWVersion: Int
    let versionRangesOverlap: Bool?
    let bankMiB: [Int]
    let declaredBytes: Int
    let crc16: Int
    let tableRevision: Int
    let bytesRead: Int
    let adcStatus: Int
    let clockStatus: Int
    let pllStatus: Int
    let adcClockFlag: Bool

    init?(_ card: Endpoint) {
        let p = card.probe
        guard card.fpgaSignatureOK, (9...309).contains(p["ProbeVersion", default: 0]), p["SurveyFailure"] == 0,
              p["TableFailure"] == 0, p["SurveyRestored"] == 1,
              let nodes = p["TableNodes"], (1...16).contains(nodes),
              let n = p["TableReads"], (52...216).contains(n), n.isMultiple(of: 4),
              (28...132).contains(n - 20 - 4 * nodes),
              let revision = p["TableRevision"], let crc = p["TableCRC"],
              let hw = p["HardwareWord"], let oldest = p["OldestHW"],
              let types = p["BankTypes"], let first = p["Bank0MiB"], let second = p["Bank1MiB"],
              [revision, crc, hw, oldest, types, first, second].allSatisfy({ (0...65535).contains($0) }),
              let adc = p["ADCStatus"], let clock = p["ClockStatus"], let pll = p["PLLStatus"],
              let options = p["FPGAOptions"],
              [adc, clock, pll, options].allSatisfy({ (0..<0xffffffff).contains($0) }) else { return nil }
        // The driver computes two independent quantities for each bank. A
        // physical size code is one byte of 0x105. Tags 0x106/107 are in MiB.
        let physical = [0: 0, 1: 512, 2: 512, 0x12: 1024]
        guard let limit0 = physical[types >> 8], let limit1 = physical[types & 255],
              first <= limit0, second <= limit1, first + second > 0 else { return nil }
        bankMiB = [first, second]
        declaredBytes = (first + second) * 1_048_576
        hardwareVersion = hw & 0xff
        oldestCompatibleHWVersion = oldest
        if card.verifiedAtLoad, let fw = p["Info14"], let oldFW = p["Info18"] {
            // Pinned 5160 2CH data dictionary: HW [0,1], FW [0,0].
            versionRangesOverlap = oldest <= hardwareVersion && oldest <= 1 && oldFW <= fw && oldFW == 0
        } else { versionRangesOverlap = nil }
        tableRevision = revision
        crc16 = crc
        bytesRead = n
        adcStatus = adc
        clockStatus = clock
        pllStatus = pll
        adcClockFlag = adc & 0x10000 != 0
    }
}

/// The survey is an immutable pre-start snapshot. Use the latest consistent
/// startup report for live indicators without changing the original evidence.
struct BoardStartup: Encodable, Equatable {
    let memoryStatus: Int
    let adcStatus: Int
    let clockStatus: Int
    let pllStatus: Int
    let adcAligned: Bool
    let referenceSource: String?
    let adcIdentifier: Int?
    let cycles: Int?

    init?(_ card: Endpoint) {
        let p = card.probe
        guard (11...309).contains(p["ProbeVersion", default: 0]), card.verifiedAtLoad, card.fpgaSignatureOK,
              let inventory = BoardInventory(card), inventory.crc16 == 0x625f,
              p["StartStage"] == 14, p["StartFailure"] == 0, p["StartRestored"] == 1,
              p["StartWrites"] == (p["ProbeVersion",default:0]>=68 ? 76 : 75), p["StartFrames"] == 27,
              let first = p["StartFirst"], let second = p["StartSecond"],
              (0..<0xffffffff).contains(first), (0..<0xffffffff).contains(second),
              first & 4 == 4, second & 4 == 0,
              p["StartControl"] == (p["ProbeVersion",default:0]>=68 ? 0x10df : 0xff), p["StartRouting"] == 0x10211,
              let initial = Self.values(p, "Start") else { return nil }
        referenceSource=p["ProbeVersion",default:0]>=68 ? "PXI_Clk10" : nil
        let aligned = p["AlignStage"] != nil
        if aligned {
            let pairedInputs = p["ProbeVersion", default: 0] >= 56
            let fixed = pairedInputs ? 26 : 22
            guard p["AlignStage"] == 22, p["AlignFailure"] == 0, p["AlignRestored"] == 1,
                  p["AlignFrames"] == (pairedInputs ? 9 : 7), let id = p["ADCIdentifier"],
                  let n = p["AlignCycles"], (id == 0x418 && n == 1000 || id == 0x41c && n == 100),
                  let writes = p["AlignWrites"], ((2 * n + fixed)...(2 * n + fixed + 1)).contains(writes),
                  let lock1 = p["AlignFirst"], let lock2 = p["AlignSecond"],
                  (0..<0xffffffff).contains(lock1), (0..<0xffffffff).contains(lock2),
                  (lock1 | lock2) & 12 == 0,
                  let final = Self.values(p, "Align"),
                  final.adc & 0x10018 == 0, final.clock & 0x80000000 != 0, final.pll & 8 == 0
            else { return nil }
            (memoryStatus, adcStatus, clockStatus, pllStatus) = final
            adcIdentifier = id
            cycles = n
        } else {
            (memoryStatus, adcStatus, clockStatus, pllStatus) = initial
            adcIdentifier = nil
            cycles = nil
        }
        adcAligned = aligned
    }

    private static func values(_ p: [String: Int], _ prefix: String)
        -> (memory: Int, adc: Int, clock: Int, pll: Int)? {
        guard let memory = p[prefix + "Memory"], let adc = p[prefix + "ADC"],
              let clock = p[prefix + "Clock"], let pll = p[prefix + "PLL"],
              [memory, adc, clock, pll].allSatisfy({ (0..<0xffffffff).contains($0) }),
              memory & 3 == 3, pll & 4 == 0 else { return nil }
        return (memory, adc, clock, pll)
    }
}

struct Chassis: Encodable, Equatable {
    let controllers: [Endpoint]
    let cards: [Endpoint]
    let errors: [String]
    let probeOK: Bool
    let identityOK: Bool
    let transportByCard: [String: Transport]
    let capabilitiesOK: Bool
    let fpgaSignaturesOK: Bool
    let fpgaByCard: [String: FPGAStatus]
    let inventoryByCard: [String: BoardInventory]
    let inventoryOK: Bool
    let startupByCard: [String: BoardStartup]
    let adcAlignmentOK: Bool
    let acquisitionSupported = false
    let channelPorts: [String: Int]

    init(_ devices: [Endpoint]) {
        let controllers = devices.filter { $0.channels == 0 }
        let cards = devices.filter { $0.channels != 0 }.sorted { ($0.port ?? 256) < ($1.port ?? 256) }
        var errors = [String]()
        if controllers.map(\.port) != [4] { errors.append("A directly connected Thunderbolt PXIe-8379 on P4 is required") }
        if cards.isEmpty {errors.append("No PXIe-5160 modules found")}
        if cards.contains(where: { $0.channels != 2 }) {errors.append("Unsupported PXIe-5160 channel count")}
        if Set(devices.compactMap(\.port)).count != devices.count ||
            devices.contains(where: { $0.switchID == nil }) || Set(devices.map(\.switchID)).count != 1 {
            errors.append("Could not verify distinct ports on the same switch")
        }
        if devices.contains(where: { $0.registryID == 0 }) ||
            Set(devices.map(\.registryID)).count != devices.count ||
            Set(devices.compactMap(\.address)).count != devices.count {
            errors.append("Missing or duplicate PCI address")
        }
        for card in cards where !card.resourced || card.barBytes != 0x40000 ||
            card.generation == 0 || card.lanes == 0 {
            errors.append("Invalid PCIe resources or link for \(card.bdf)")
        }
        self.cards = cards
        self.controllers = controllers
        self.errors = errors
        probeOK = errors.isEmpty && cards.allSatisfy(\.probeOK)
        identityOK = probeOK && cards.allSatisfy(\.chipOK)
        var ports = [String: Int]()
        var transports = [String: Transport]()
        var firmware = [String: FPGAStatus]()
        var inventory = [String: BoardInventory]()
        var startup = [String: BoardStartup]()
        let legacy=cards.map(\.port)==[2,3]
        // Never publish an aggregate channel map for an ambiguous chassis.
        // Individual group operations validate only their own bindings.
        for card in cards where errors.isEmpty && card.channels == 2 {
            guard let port=card.port else {continue}
            let name=legacy ? (port==2 ? "A":"B") : "P"+String(port)
            for channel in 0..<card.channels {
                ports[name + (legacy ? "":".CH") + String(channel)] = port
            }
            transports[name] = Transport(card)
            firmware[name] = FPGAStatus(card)
            inventory[name] = BoardInventory(card)
            startup[name] = BoardStartup(card)
        }
        channelPorts = ports
        transportByCard = transports
        fpgaByCard = firmware
        inventoryByCard = inventory
        capabilitiesOK = identityOK && transports.count == cards.count
        fpgaSignaturesOK = capabilitiesOK && cards.allSatisfy(\.fpgaSignatureOK)
        inventoryOK = fpgaSignaturesOK && inventory.count == cards.count
        startupByCard = startup
        adcAlignmentOK = inventoryOK && startup.count == cards.count && startup.values.allSatisfy(\.adcAligned)
    }

    #if !PXIE_PAD_MINI
    static func scan() throws -> Chassis {
        try inventory(includeOtherFunctions:false).chassis
    }

    /// Read-only desktop survey. Count unrecognized functions in the same
    /// registry traversal. No identifiers for unrelated devices are saved.
    /// The ordinary capture path has no additional registry lookups.
    static func scanForDesk() throws -> (chassis:Chassis, other:Int) {
        try inventory(includeOtherFunctions:true)
    }

    private static func inventory(includeOtherFunctions:Bool) throws -> (chassis:Chassis, other:Int) {
        var iterator: io_iterator_t = 0
        let status = IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOPCIDevice"), &iterator)
        guard status == KERN_SUCCESS else { throw ScopeError("Could not enumerate IOPCIDevice (\(status))") }
        defer { IOObjectRelease(iterator) }
        var devices = [Endpoint]()
        var other=0
        while case let service = IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            if let device = Registry.endpoint(service) { devices.append(device) }
            else if includeOtherFunctions,Registry.inTunnel(service) { other+=1 }
        }
        guard IOIteratorIsValid(iterator) != 0 else { throw ScopeError("Chassis connection changed. Retry") }
        return (Chassis(devices),other)
    }
    #endif
}

#if !PXIE_PAD_MINI
private enum Registry {
    static func value(_ entry: io_registry_entry_t, _ key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func number(_ entry: io_registry_entry_t, _ key: String) -> Int? {
        let object = value(entry, key)
        if let data = object as? Data, data.count == 4 {
            return data.reversed().reduce(0) { ($0 << 8) | Int($1) }
        }
        return (object as? NSNumber)?.intValue
    }

    static func id(_ entry: io_registry_entry_t) -> UInt64? {
        var result: UInt64 = 0
        guard IORegistryEntryGetRegistryEntryID(entry, &result) == KERN_SUCCESS else { return nil }
        return result
    }

    // Follow IOService ancestry so identical bus numbers in a different
    // Thunderbolt domain cannot be mistaken for the other half of this chassis.
    static func route(_ entry: io_registry_entry_t) -> (UInt64?, Int?) {
        var bridge: io_registry_entry_t = 0, port: io_registry_entry_t = 0, parent: io_registry_entry_t = 0
        guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &bridge) == KERN_SUCCESS else { return (nil, nil) }
        defer { IOObjectRelease(bridge) }
        guard IORegistryEntryGetParentEntry(bridge, kIOServicePlane, &port) == KERN_SUCCESS else { return (nil, nil) }
        defer { IOObjectRelease(port) }
        guard number(port, "vendor-id") == 0x10b5, number(port, "device-id") == 0x8632,
              number(port, "class-code") == 0x060400,
              let caps = number(port, "IOPCIExpressLinkCapabilities"),
              IORegistryEntryGetParentEntry(port, kIOServicePlane, &parent) == KERN_SUCCESS else { return (nil, nil) }
        defer { IOObjectRelease(parent) }
        return (id(parent), (caps >> 24) & 255)
    }

    static func probe(_ entry: io_registry_entry_t) -> [String: Int] {
        var binding: UInt64?
        return probe(entry, binding: &binding)
    }

    static func probe(_ entry: io_registry_entry_t, binding: inout UInt64?) -> [String: Int] {
        binding = nil
        var found: UInt64?
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &children) == KERN_SUCCESS else { return [:] }
        defer { IOObjectRelease(children) }
        var match: [String: Int]?
        while case let child = IOIteratorNext(children), child != 0 {
            defer { IOObjectRelease(child) }
            guard value(child, "IOUserClass") as? String == "PXIeProbe",
                  value(child, "IOUserServerName") as? String == "com.allegro.pxiehost.probe",
                  let entryID = id(child), entryID != 0 else { continue }
            let active = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(entryID))
            guard active != 0 else { continue }
            defer { IOObjectRelease(active) }
            var fields: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(active, &fields, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = fields?.takeRetainedValue() as? [String: Any] else { continue }
            guard match == nil else { return [:] }
            var result = [String: Int]()
            for (key, field) in dict where key.hasPrefix("PXIe") {
                result[String(key.dropFirst(4))] = (field as? NSNumber)?.intValue
            }
            // Registry properties survive across transfers on a single
            // binding. Only a newer sealed Live round retires input fields.
            if (305...309).contains(result["ProbeVersion"] ?? 0),let epoch=result.removeValue(forKey:"InputEpoch") {
                let round=result["RollingRound"] ?? 0
                guard epoch>=0,epoch<=round else {return [:]}
                if epoch<round {
                    guard result["RollingReady"]==1,result["RollingRestored"]==1,
                          result["RollingReturned"]==1,result["RollingFailure"]==0,
                          result["RollingRetained"]==0,result["RollingIssue"]==0,
                          result["InputReady"]==1,result["InputRestored"]==1,result["InputRetained"]==0,
                          result["InputFailure"]==0,result["InputReadFailure"]==0 else {return [:]}
                    result=result.filter{!$0.key.hasPrefix("Input")}
                } else {
                    // Keep provenance for a failed passive capture only. Successful
                    // receipts must retain their canonical field set.
                    if result["InputPhase"]==6 {result["InputEpoch"]=epoch}
                    if result["InputTarget"]==2 {result["InputTarget"]=nil}
                    if result["InputArm"]==0 {result["InputArm"]=nil;result["InputCanWait"]=nil}
                    if result["InputSeries"]==0 {result["InputSeries"]=nil;result["InputCanPair"]=nil}
                    for name in ["InputOrigin","InputDeadlineUS","InputHoldoffTicks"] where result[name]==0 {
                        result[name]=nil
                    }
                }
            }
            match = result
            found = entryID
        }
        guard IOIteratorIsValid(children) != 0, let match else { return [:] }
        binding = found
        return match
    }

    static func inTunnel(_ entry:io_registry_entry_t) -> Bool {
        number(entry,"IOPCITunnelled")==1 &&
        number(entry,"IOPCITunnelRootDeviceVendorID")==0x39 &&
        number(entry,"IOPCITunnelRootDeviceModelID")==0x7605
    }

    static func endpoint(_ entry: io_registry_entry_t) -> Endpoint? {
        guard number(entry, "vendor-id") == 0x1093, number(entry, "subsystem-vendor-id") == 0x1093,
              inTunnel(entry), let registryID = id(entry) else { return nil }
        let count: Int
        switch (number(entry, "device-id"), number(entry, "subsystem-id"), number(entry, "class-code")) {
        case (0x727e, 0x7605, 0xff0000): count = 0
        case (0xc4c4, 0x76d0, 0x118000): count = 2
        case (0xc4c4, 0x76d1, 0x118000): count = 4
        default: return nil
        }
        let (switchID, port) = route(entry)
        let link = number(entry, "IOPCIExpressLinkStatus") ?? 0
        let memory = value(entry, "IODeviceMemory") as? [[[String: Any]]]
        var binding: UInt64?
        let properties = probe(entry, binding: &binding)
        return Endpoint(registryID: registryID, switchID: switchID, port: port,
                        bdf: value(entry, "pcidebug") as? String ?? "",
                        revision: number(entry, "revision-id") ?? -1, channels: count,
                        barBytes: (memory?.first?.first?["length"] as? NSNumber)?.intValue ?? 0,
                        resourced: number(entry, "IOPCIResourced") == 1,
                        generation: link & 15, lanes: (link >> 4) & 63, probe: properties, serviceID: binding)
    }
}

#endif

#if PXIE_DMA_STAMP
extension Chassis {
    /// Unlike ordinary inventory, reject even unrecognized functions under
    /// this tunnel root before claiming the sole backplane transmitter.
    func verifyTriggerTopology() throws {
        guard adcAlignmentOK, cards.map(\.port)==[2,3], controllers.map(\.port)==[4],
              startupByCard["A"]?.referenceSource=="PXI_Clk10",
              startupByCard["B"]?.referenceSource=="PXI_Clk10" else {
            throw ScopeError("Shared triggering requires the specified boards on the same 8379 and a backplane reference")
        }
        try verifyTunnelMembers()
    }

    /// Repeat the membership check on the live bus. Cold preparation
    /// cannot verify ADC or clock state until after initialization.
    func verifyTunnelMembers() throws {
        guard cards.map(\.port)==[2,3], controllers.map(\.port)==[4],
              Set((cards+controllers).map(\.registryID)).count==3 else {
            throw ScopeError("Could not verify the ports for the 8379 and both 5160 boards")
        }
        try verifyBackplaneInventory()
    }

    func verifyBackplaneInventory() throws {
        let nodes=cards+controllers
        guard controllers.map(\.port)==[4], !cards.isEmpty,
              Set(nodes.compactMap(\.port)).count==nodes.count, Set(nodes.map(\.registryID)).count==nodes.count,
              !nodes.contains(where:{$0.switchID == nil || $0.registryID==0}),
              Set(nodes.map(\.switchID)).count==1 else {throw ScopeError("Invalid backplane membership")}
        var iterator:io_iterator_t=0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,IOServiceMatching("IOPCIDevice"),&iterator)==KERN_SUCCESS
        else { throw ScopeError("Could not verify the PXI bus inventory") }
        defer { IOObjectRelease(iterator) }
        var remaining=Set((cards+controllers).map(\.registryID))
        while case let service=IOIteratorNext(iterator), service != 0 {
            defer { IOObjectRelease(service) }
            guard Registry.inTunnel(service) else {continue}
            guard let id=Registry.id(service),remaining.remove(id) != nil else {
                throw ScopeError("Other PCI functions or duplicate devices found under the 8379. Shared trigger disabled")
            }
        }
        guard remaining.isEmpty,IOIteratorIsValid(iterator) != 0 else {throw ScopeError("Trigger bus inventory changed")}
    }

    static func pendingTriggerWait(_ id:UInt64) -> UInt64? {
        let service=IOServiceGetMatchingService(kIOMainPortDefault,IORegistryEntryIDMatching(id))
        guard service != 0 else {return nil}
        defer {IOObjectRelease(service)}
        let p=Registry.probe(service)
        guard p["CrossArmed"]==1, p["CrossReady"]==nil, let t=p["CrossWaitUS"],t>0 else {return nil}
        return UInt64(t)
    }
}
#endif


#if PXIE_DMA_STAMP
extension Chassis {
    static func driverBinding(_ id:UInt64) throws -> UInt64 {
        let parent=IOServiceGetMatchingService(kIOMainPortDefault,IORegistryEntryIDMatching(id))
        guard parent != 0 else {throw ScopeError("Could not determine the physical board binding")}
        defer {IOObjectRelease(parent)}
        var iterator:io_iterator_t=0
        guard IORegistryEntryGetChildIterator(parent,kIOServicePlane,&iterator)==KERN_SUCCESS else {
            throw ScopeError("Could not enumerate driver bindings")
        }
        defer {IOObjectRelease(iterator)}
        var ids=[UInt64]()
        while case let service=IOIteratorNext(iterator),service != 0 {
            defer {IOObjectRelease(service)}
            guard Registry.value(service,"IOUserClass") as? String=="PXIeProbe",
                  Registry.value(service,"IOUserServerName") as? String=="com.allegro.pxiehost.probe",
                  let binding=Registry.id(service) else {continue}
            let active=IOServiceGetMatchingService(kIOMainPortDefault,IORegistryEntryIDMatching(binding))
            guard active != 0 else {continue}
            IOObjectRelease(active)
            ids.append(binding)
        }
        guard ids.count==1,let result=ids.first,result>0,IOIteratorIsValid(iterator) != 0 else {
            throw ScopeError("The physical board driver binding is missing, duplicated or changing")
        }
        return result
    }
}
#endif

