#if PXIE_TOPAZ_CLIENT
import Foundation
import IOKit

struct TopazResult: Encodable {
    let card: String
    let statusBeforeRestore: String
    let doneBeforeRestore: Bool
    let registryID: String
    let stage: String
    let failure: String?
    let words: UInt64
    let drains: UInt64
    let lastCommand: String
    let before: String
    let after: String
    let configStatus: String
    let signature: String
    let info14: String
    let info18: String
    let pciRestored: Bool
    let elapsedUS: UInt64
    let verified: Bool
    let acquisitionSupported = false

    init(_ role: TopazClient, _ endpoint: Endpoint, _ result: [UInt64]) throws {
        guard result.count == PXIeTopazCount, endpoint.port == role.port,
              result.enumerated().allSatisfy({ $0.offset == PXIeTopazElapsedUS || $0.element <= UInt32.max })
        else { throw ScopeError("Invalid target, width or length in driver response") }
        let stages = ["preflight", "handshakeBefore", "waitReady", "transfer", "waitDone",
                      "handshakeAfter", "verify", "readInfo", "complete"]
        let failures = ["none", "image", "wrongCard", "busy", "decode", "identity", "notCold",
                        "readFailed", "commandTimeout", "handshakeTimeout", "readyTimeout",
                        "transferTimeout", "doneTimeout", "wrongSignature", "restore"]
        func value(_ index: Int) -> UInt64 { result[index] }
        func hex(_ index: Int) -> String { String(format: "0x%08llX", value(index)) }
        guard value(PXIeTopazStage) < stages.count, value(PXIeTopazFailure) < failures.count else {
            throw ScopeError("Driver returned an unknown phase or error code")
        }
        registryID = TopazClient.id(endpoint)
        card = role.name
        statusBeforeRestore = hex(PXIeTopazFinalStatus)
        doneBeforeRestore = value(PXIeTopazFinalStatus) < 0xffffffff && value(PXIeTopazFinalStatus) & 0x20 != 0
        stage = stages[Int(value(PXIeTopazStage))]
        failure = value(PXIeTopazFailure) == 0 ? nil : failures[Int(value(PXIeTopazFailure))]
        words = value(PXIeTopazWords)
        drains = value(PXIeTopazDrains)
        lastCommand = hex(PXIeTopazCommand)
        before = hex(PXIeTopazBefore)
        after = hex(PXIeTopazAfter)
        configStatus = hex(PXIeTopazStatus)
        signature = hex(PXIeTopazOhio)
        info14 = hex(PXIeTopazInfo14)
        info18 = hex(PXIeTopazInfo18)
        pciRestored = value(PXIeTopazRestored) == 1
        elapsedUS = value(PXIeTopazElapsedUS)
        verified = failure == nil && stage == "complete" && pciRestored && words == 1_481_666
            && value(PXIeTopazFinalStatus) < 0xffffffff && drains == 185_209 && value(PXIeTopazOhio) == UInt64(PXIeTopazSignature)
            && value(PXIeTopazStatus) < 0xffffffff && value(PXIeTopazStatus) & 0x20 != 0
            && value(PXIeTopazBefore) & 0xd1 == 1 && value(PXIeTopazAfter) & 0xf1 == 0xf0
            && value(PXIeTopazInfo14) < 0xffffffff && value(PXIeTopazInfo18) < 0xffffffff
    }
}

struct TopazCheck: Encodable {
    let card: String
    let registryID: String
    let sequence: UInt64
    let configStatus: String
    let signature: String?
    let pciRestored: Bool
    let done: Bool
    let verified: Bool
    let acquisitionSupported = false

    init(_ role: TopazClient, _ endpoint: Endpoint, _ values: [UInt64]) throws {
        guard role.port == endpoint.port, values.count == PXIeCheckCount,
              values.allSatisfy({ $0 <= UInt32.max }), values[PXIeCheckSequence] > 0,
              (1...4).contains(values[PXIeCheckVerdict]), values[PXIeCheckRestored] <= 1
        else { throw ScopeError("Invalid recheck result") }
        card = role.name
        registryID = TopazClient.id(endpoint)
        sequence = values[PXIeCheckSequence]
        let status = values[PXIeCheckStatus], ohio = values[PXIeCheckSignature]
        done = status < 0xffffffff && status & 0x20 != 0
        configStatus = String(format: "0x%08llX", status)
        signature = done ? String(format: "0x%08llX", ohio) : nil
        pciRestored = values[PXIeCheckRestored] == 1
        verified = pciRestored && done && values[PXIeCheckVerdict] == 2 && ohio == PXIeTopazSignature
    }
}

/// A/B are retained as *wire roles* for the original ABI and archives.
/// Native module commands always carry the complete physical binding as well.
struct TopazClient: RawRepresentable, CaseIterable, Hashable, Sendable {
    let rawValue: String
    #if PXIE_NATIVE_DESK && os(macOS)
    let module: FleetBinding?
    var moduleBound: Bool {module != nil}
    // RawRepresentable's default equality would collapse all exporters into
    // the legacy A endpoint and every listener into the legacy B endpoint.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue == rhs.rawValue && lhs.module == rhs.module
    }
    func hash(into hasher: inout Hasher) {
        hasher.combine(rawValue)
        hasher.combine(module)
    }
    init(module: FleetBinding, listener: Bool = false) {
        self.module=module
        rawValue=listener ? "B":"A"
    }
    #else
    var moduleBound: Bool {false}
    #endif
    private init(legacy: String) {
        rawValue=legacy
        #if PXIE_NATIVE_DESK && os(macOS)
        module=nil
        #endif
    }
    #if PXIE_TOPAZ_A
    static let a=Self(legacy:"A")
    #endif
    #if PXIE_TOPAZ_B
    static let b=Self(legacy:"B")
    #endif
    static var allCases:[Self] {
        var roles=[Self]()
        #if PXIE_TOPAZ_A
        roles.append(.a)
        #endif
        #if PXIE_TOPAZ_B
        roles.append(.b)
        #endif
        return roles
    }
    init?(rawValue: String) {
        guard let role=Self.allCases.first(where:{$0.rawValue==rawValue}) else {return nil}
        self=role
    }
    var name: String {rawValue}
    var port: Int {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let module {return module.port}
        #endif
        return name == "A" ? 2 : 3
    }
    private func qualified(_ chassis:Chassis,_ card:Endpoint) -> Bool {
        moduleBound ? BoardStartup(card)?.adcAligned == true : chassis.adcAlignmentOK
    }
    private func operationScope(_ chassis:Chassis,_ card:Endpoint) -> [Endpoint] {
        moduleBound ? [card]:chassis.cards
    }
    var command: String { "configure-\(name.lowercased())-once" }
    #if PXIE_SURVEY
    #if PXIE_TOMIC
    #if PXIE_FIFO
    #if PXIE_RESPONSE
    #if PXIE_DMA_MAP
    #if PXIE_DMA_LINK
    #if PXIE_DMA_STAMP
    static let version = 309
    static let api = UInt64(PXIeStampAPI)
    var streamCommand: String { "stream-blocks-\(name.lowercased())-once" }
    var repeatCommand: String { "live-repeat-\(name.lowercased())-once" }
    var liveCommand: String { "live-window-\(name.lowercased())-once" }
    var waveSecondCommand: String { "dma-repeat-\(name.lowercased())-once" }
    var recordSecondCommand: String { "timed-repeat-\(name.lowercased())-once" }
    var waveCommand: String { "dma-wave-\(name.lowercased())-once" }
    var recordCommand: String { "timed-record-\(name.lowercased())-once" }
    var calibrationCommand: String { "calibration-\(name.lowercased())-once" }
    var stampCommand: String { "dma-stamp-\(name.lowercased())-once" }
    #elseif PXIE_DMA_WIDE
    static let version = 17
    static let api = UInt64(PXIeWideAPI)
    #else
    static let version = 16
    static let api = UInt64(PXIeLinkAPI)
    #endif
    var linkCommand: String { "dma-link-\(name.lowercased())-once" }
    #else
    static let version = 15
    static let api = UInt64(PXIeMapAPI)
    #endif
    var mapCommand: String { "dma-map-\(name.lowercased())-once" }
    #else
    static let version = 14
    static let api = UInt64(PXIeResponseAPI)
    #endif
    var responseCommand: String { "response-\(name.lowercased())-once" }
    #else
    static let version = 13
    static let api = UInt64(PXIeFifoAPI)
    #endif
    var previewCommand: String { "single-\(name.lowercased())" }
    var alignCommand: String { "align-pattern-\(name.lowercased())-once" }
    #else
    static let version = 11
    static let api = UInt64(PXIeTomicAPI)
    var alignCommand: String { "align-\(name.lowercased())-once" }
    #endif
    var startCommand: String { "startup-\(name.lowercased())-once" }
    #else
    static let version = 9
    static let api = UInt64(PXIeSurveyAPI)
    #endif
    var surveyCommand: String { "inventory-\(name.lowercased())-once" }
    #else
    static let version = 7
    static let api = UInt64(PXIeTopazAPI)
    #endif

    struct Access: Encodable {
        let registryID: String
        let authorized: Bool
        let consumed: Bool
    }

    static func id(_ card: Endpoint) -> String { "0x" + String(card.registryID, radix: 16) }

    func target(_ chassis: Chassis, cold: Bool = true) throws -> Endpoint {
        let candidate:Endpoint
        #if PXIE_NATIVE_DESK && os(macOS)
        if let module {candidate=try chassis.fleetEndpoint(module)}
        else {candidate=try legacyTarget(chassis)}
        #else
        candidate=try legacyTarget(chassis)
        #endif
        let p = candidate.probe
        guard p["CoreDescriptor"] == 0x50489030, p["IOPortDescriptor"] == 0x02090004,
              p["DMABase"] == 0x2000 else { throw ScopeError("Board \(name) interface capability mismatch") }
        if cold {
            guard p["ConfigStatus"] == 1, p["FPGAProbe"] == 1, p["FPGASignature"] == 0,
                  p["TopazStage"] == nil else {
                throw ScopeError("Board \(name) (port \(port)) has an unverified cold-start state or a prior configuration attempt")
            }
        }
        return candidate
    }

    private func legacyTarget(_ chassis:Chassis) throws -> Endpoint {
        guard !moduleBound,chassis.capabilitiesOK,chassis.cards.map(\.port)==[2,3],
              chassis.cards.allSatisfy({$0.probe["ProbeVersion"]==Self.version && $0.probe["PCICommand"]==0}),
              let card=chassis.cards.first(where:{$0.port==port}) else {
            throw ScopeError("The legacy A/B command requires both identified boards on one chassis")
        }
        return card
    }

    private func connection(_ card: Endpoint) throws -> io_connect_t {
        #if PXIE_NATIVE_DESK && os(macOS)
        if !moduleBound {try FleetNative.legacy.reserve()}
        #endif
        #if os(iOS)
        try SD200Native.checkIdentity()
        try PadDriverAccess.shared.requireNewClient()
        guard card.serviceID != nil, card.probe["iPadClientPolicy"] == 1,
              card.probe["ChassisPort"] == card.port, card.port == port else {
            throw SD200Plan.changed
        }
        #endif
        let parent = IOServiceGetMatchingService(kIOMainPortDefault, IORegistryEntryIDMatching(card.registryID))
        guard parent != 0 else { throw ScopeError("Board \(name) disconnected") }
        defer { IOObjectRelease(parent) }
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(parent, kIOServicePlane, &children) == KERN_SUCCESS else {
            throw ScopeError("Could not read the service for board \(name)")
        }
        defer { IOObjectRelease(children) }
        guard let bundle = Bundle.main.bundleIdentifier else { throw ScopeError("Run the signed host") }
        while case let service = IOIteratorNext(children), service != 0 {
            defer { IOObjectRelease(service) }
            func property(_ key: String) -> String? {
                IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?
                    .takeRetainedValue() as? String
            }
            guard property("IOUserClass") == "PXIeProbe", property("IOUserServerName") == bundle + ".probe"
            else { continue }
            if let expected = card.serviceID {
                var live: UInt64 = 0
                guard expected != 0, IORegistryEntryGetRegistryEntryID(service,&live) == KERN_SUCCESS,
                      live == expected else { throw ScopeError("Device driver instance changed") }
            }
            var client: io_connect_t = 0
            #if os(iOS)
            try PadDriverAccess.shared.requireNewClient()
            #endif
            let code = IOServiceOpen(service, mach_task_self_, 0, &client)
            guard code == KERN_SUCCESS else { throw error("Connection refused", code) }
            return client
        }
        throw ScopeError("Could not find the driver for board \(name) bound to this host")
    }

    #if PXIE_NATIVE_DESK
    /// The panel (or the commissioning CLI) renews this lease. Detach under the same
    /// lock before unmapping, including on a failed scalar method.
    final class SquareLease: @unchecked Sendable {
        let card:String
        private let lock=NSLock()
        private var page:UnsafeMutablePointer<PXIeRingControl>?
        private var stopped=false
        private var acknowledged=false
        init(_ card:String) {self.card=card}
        func stop() {
            lock.lock();defer {lock.unlock()}
            stopped=true
            if let page {PXIeRingStop(page)}
        }
        func renew(onFirstActive:(()->Void)?=nil) -> Bool {
            lock.lock()
            guard let page,!stopped else {lock.unlock();return false}
            PXIePFI1Heartbeat(page)
            let active=PXIePFI1Active(page)==1
            let first=active && !acknowledged
            if active {acknowledged=true}
            lock.unlock()
            if first {onFirstActive?()}
            return active
        }
        fileprivate func attach(_ mapping:RingMapping) throws {
            lock.lock();defer {lock.unlock()}
            guard !stopped,page==nil,let ptr=UnsafeMutablePointer<PXIeRingControl>(bitPattern:UInt(mapping.address)),
                  PXIeRingCopied(ptr)==0,PXIePFI1Active(ptr)==0,PXIeRingStopping(ptr)==0 else {throw SD200Plan.changed}
            page=ptr
            PXIePFI1Heartbeat(ptr)
        }
        fileprivate func detach() {
            lock.lock();page=nil;lock.unlock()
        }
    }

    #if os(macOS)
    struct BoardStatus:Sendable {
        let sensor:BoardTemperature
        let readAt:Date
        let history:CalibrationHistory?
        let selfCalibrated:Bool
        var drift:Double? {
            guard let c=sensor.celsius,let baseline=history?.selfCalibration.storedTemperatureC else {return nil}
            return Double(c)-Double(baseline)
        }
    }

    // Read once while both cards are idle. Return only after matching the
    // sensor reply and the complete property delta for each pinned service.
    static func boardStatus(_ expected:InstrumentStatus) throws -> (InstrumentStatus,[BoardStatus]) {
        try SD200Plan.checkedHost()
        return try SD200Native.serialized {
            let scan=try Chassis.scanForDesk()
            let chassis=scan.chassis
            guard scan.other==0,try DeskDiscovery.decode(chassis)==expected,
                  try SD200Target(expected).canReadSensors else {throw SD200Plan.changed}
            try chassis.verifyTunnelMembers()
            var reports=[BoardStatus]()
            for role in [Self.a,.b] {
                let card=try role.target(chassis,cold:false)
                let id=chassis.fleetID(card),p=card.probe
                let round=(p["TemperatureRound"] ?? 0)+1
                guard id.valid,try Chassis.driverBinding(card.registryID)==id.serviceID,
                      let token=BoardTemperature.token(round) else {throw SD200Plan.changed}
                let history=try? role.calibrationHistory()
                let conn=try role.connection(card)
                defer {IOServiceClose(conn)}
                guard try role.query(conn,card).consumed,try role.target(Chassis.scan(),cold:false)==card else {
                    throw SD200Plan.changed
                }
                let words=try role.call(conn,card,PXIeBoardTemperature,count:12,sequence:token)
                let sensor=try BoardTemperature(words,id:id,round:round,afterOrdinal:p["LiveRefOrdinal"] ?? 0)
                let full=NativeBoardCalibration.load(id,hash:history?.tableSHA256,full:true)
                reports.append(BoardStatus(sensor:sensor,readAt:Date(),history:history,selfCalibrated:full != nil))
            }
            let after=try Chassis.scanForDesk()
            guard after.other==0,after.chassis.cards.count==2 else {throw SD200Plan.changed}
            for (i,report) in reports.enumerated() {
                let card=after.chassis.cards[i]
                var row=chassis.cards[i].probe
                for (key,value) in report.sensor.published {row["Temperature"+key]=value}
                guard after.chassis.fleetID(card)==report.sensor.id,card.probe==row,
                      report.sensor.matches(row) else {throw BoardTemperature.invalid}
            }
            return (try DeskDiscovery.decode(after.chassis),reports)
        }
    }
    #endif

    static func square(_ lease:SquareLease,expected:InstrumentStatus) throws {
        try SD200Plan.checkedHost()
        try SD200Native.serialized {
            let chassis=try Chassis.scan()
            let status=try DeskDiscovery.decode(chassis)
            let target=try SD200Target(status)
            guard status.cards==expected.cards,target.canDrivePFI(lease.card) else {throw SD200Plan.changed}
            try chassis.verifyTunnelMembers()
            let role:TopazClient=lease.card=="A" ? .a:.b
            let card=try role.target(chassis,cold:false)
            let conn=try role.connection(card)
            defer {IOServiceClose(conn)}
            let control=try RingMapping(conn,payload:false)
            defer {lease.detach();control.close()}
            guard try Chassis.scan()==chassis else {throw SD200Plan.changed}
            try lease.attach(control)
            let response=try role.call(conn,card,PXIePFI1Continuous,count:1)
            guard response==[card.registryID] else {throw SD200Plan.changed}
        }
    }

    /// Reserve both exact instances before asking either one to exit.
    /// Reset is same-version only and never grants acquisition privileges.
    static func retirePair(_ previous: InstrumentStatus, reset:Bool=false,selfTest:Bool=false) throws {
        try SD200Plan.checkedHost()
        try SD200Native.serialized {
            let scan = try Chassis.scanForDesk()
            let cards = scan.chassis.cards
            guard scan.other == 0, cards.count == 2, cards.map(\.port) == [2,3],
                  cards.map(\.serviceID) == previous.cards.map(\.serviceID),
                  cards.map(\.registryID) == previous.cards.map(\.registryID),
                  let old = cards.first?.probe["ProbeVersion"], old >= 306, (reset ? old == version : old < version),
                  cards.allSatisfy({ $0.probe["ProbeVersion"] == old && $0.probe["UpgradeProtocol"] == 1 &&
                      $0.probe["IDStatus"] == 1 && $0.probe["ChassisPort"] == $0.port &&
                      $0.serviceID != nil && $0.probe["PCICommand"] == 0 }) else { throw SD200Plan.changed }
            if reset {
                let fresh=try DeskDiscovery.decode(scan.chassis)
                guard fresh==previous else {throw SD200Plan.changed}
                if selfTest {
                    guard DeskDiscovery.eligible(fresh)==nil,
                          try SD200Target(fresh).canRestartForTest else {throw SD200Plan.changed}
                } else if DeskDiscovery.eligible(fresh) != .fault {throw SD200Plan.changed}
            }
            try scan.chassis.verifyTunnelMembers()
            let a = try TopazClient.a.connection(cards[0])
            defer { IOServiceClose(a) }
            let b = try TopazClient.b.connection(cards[1])
            defer { IOServiceClose(b) }
            func send(_ selector: Int, _ client: io_connect_t, _ card: Endpoint) throws {
                let input = [UInt64(0x51600000 + old - 5), card.registryID]
                var receipt: UInt64 = 0
                var count: UInt32 = 1
                guard IOConnectCallScalarMethod(client, UInt32(selector), input, 2, &receipt, &count) == KERN_SUCCESS,
                      count == 1, receipt == card.registryID else { throw SD200Plan.changed }
            }
            try send(reset ? PXIeReserveReset : PXIeReserveUpgrade, a, cards[0])
            try send(reset ? PXIeReserveReset : PXIeReserveUpgrade, b, cards[1])
            guard try Chassis.scan() == scan.chassis else { throw SD200Plan.changed }
            try send(reset ? PXIeReleaseReset : PXIeReleaseUpgrade, a, cards[0])
            try send(reset ? PXIeReleaseReset : PXIeReleaseUpgrade, b, cards[1])
        }
    }
    #endif

    private func error(_ action: String, _ code: kern_return_t) -> ScopeError {
        ScopeError("\(action) (IOKit " + String(format: "0x%08X", code) + ")")
    }

    private func call(_ connection: io_connect_t, _ card: Endpoint,
                      _ selector: Int, count: Int, sequence: UInt64? = nil,
                      route: UInt64? = nil, recordPoints:Int? = nil, quadReference:Bool=false) throws -> [UInt64] {
        var input = [Self.api, card.registryID]
        if let sequence { input.append(sequence) }
        if quadReference {
            guard selector==PXIeMultiRecord,sequence != nil,let route,route != 0,recordPoints==nil
            else {throw RecordRing.invalid}
            input.append(route)
            input.append(UInt64(PXIeQuadReferenceTag))
        } else if let recordPoints {
            guard selector==PXIeMultiRecord,sequence != nil,let points=UInt32(exactly:recordPoints),
                  PXIeRecordRingPaged(points) != 0 else {throw RecordRing.invalid}
            input.append(route ?? 0)
            input.append(UInt64(points))
        } else if let route {
            guard sequence != nil,route != 0 else {throw ScopeError("Missing trigger group request")}
            input.append(route)
        }
        var output = [UInt64](repeating: 0, count: count)
        var n = UInt32(count)
        let code = IOConnectCallScalarMethod(connection, UInt32(selector), input, UInt32(input.count),
                                             &output, &n)
        let label=moduleBound ? "P\(port)":name
        guard code == KERN_SUCCESS else { throw error("Driver call failed on board \(label), method 0x"+String(selector,radix:16), code) }
        guard Int(n) == count else { throw ScopeError("Driver response length mismatch") }
        return output
    }

    private func query(_ connection: io_connect_t, _ card: Endpoint) throws -> Access {
        let info = try call(connection, card, PXIeTopazQuery, count: 3)
        guard info[0] == Self.api, info[1] == card.registryID, info[2] <= 1 else {
            throw ScopeError("Driver version or target device mismatch")
        }
        return Access(registryID: Self.id(card), authorized: true, consumed: info[2] == 1)
    }

    func recheck() throws -> TopazCheck {
        let card = try target(Chassis.scan(), cold: false)
        guard card.verifiedAtLoad || (Self.version >= 8 && card.probe["TopazStage"] == nil &&
                card.fpgaSignatureOK) else { throw ScopeError("Recheck is limited to boards that passed FPGA verification") }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        guard try query(conn, card).consumed else { throw ScopeError("This driver has not run configuration yet") }
        return try TopazCheck(self, card, call(conn, card, PXIeTopazRecheck, count: PXIeCheckCount))
    }

    #if PXIE_NATIVE_DESK
    /// Read only the DEXT's in-memory API, current PCI entry and loader state.
    /// No page checks, PCI open, BAR traffic, firmware loading or DMA.
    func linkState(_ chassis: Chassis) throws -> Access {
        let card = try target(chassis, cold: false)
        guard let expected = card.serviceID,
              try Chassis.driverBinding(card.registryID) == expected else { throw SD200Plan.changed }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        return try query(conn, card)
    }
    #endif

    func queryTarget() throws -> Access {
        let card = try target(Chassis.scan(), cold: false)
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        let status=try query(conn,card)
        #if PXIE_DMA_STAMP
        try checkPages(conn,card)
        #endif
        return status
    }

    #if PXIE_DMA_STAMP
    private func readPage(_ conn:io_connect_t,_ card:Endpoint,_ key:Int,_ bytes:Int) throws -> [UInt64] {
        let calibration = (PXIeCalibrationFirst..<(PXIeCalibrationFirst+PXIeCalibrationPages)).contains(key)
        let testing = AnalogTest.allCases.first { $0.page == key }
        guard testing.map({ bytes == $0.byteCount }) ??
                (calibration ? bytes == PXIeCalibrationBytes : (bytes == PXIeStreamPageBytes || bytes == PXIeStreamOverlap))
        else { throw ScopeError("Invalid cache page length") }
        let input=[Self.api,card.registryID]
        var header=[UInt64](repeating:0,count:PXIeStreamPageScalars)
        var n=UInt32(header.count), count=bytes
        var data=[UInt64](repeating:0,count:bytes/8)
        let rc=data.withUnsafeMutableBytes { raw in
            IOConnectCallMethod(conn,UInt32(key),input,UInt32(input.count),nil,0,
                                &header,&n,raw.baseAddress,&count)
        }
        guard rc==KERN_SUCCESS else { throw error("Could not read driver cache page",rc) }
        guard Int(n)==header.count && header==[Self.api,card.registryID,UInt64(key),UInt64(bytes)],
              count==bytes else { throw ScopeError("Cache page device, page number or length mismatch") }
        return data
    }

    private func checkPages(_ conn:io_connect_t,_ card:Endpoint) throws {
        for (key,size) in [(PXIeStreamPageCheck,PXIeStreamPageBytes),(PXIeStreamTailCheck,PXIeStreamOverlap)] {
            let data=try readPage(conn,card,key,size)
            let seed=card.registryID ^ (UInt64(key)<<32)
            guard data.indices.allSatisfy({ data[$0] == seed ^ UInt64($0) }) else {
                throw ScopeError("Driver cache transfer self-test failed")
            }
        }
    }
    #endif

    #if PXIE_SURVEY
    func surveyOnce(_ confirmation: String) throws -> BoardSurvey {
        let card = try target(Chassis.scan(), cold: false)
        guard confirmation == Self.id(card), card.fpgaSignatureOK, card.probe["SurveyFailure"] == nil
        else { throw ScopeError("Provide the current registry ID for board \(name) after FPGA verification and before reading its capability table") }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        guard try query(conn, card).consumed else { throw ScopeError("The load entry point is not locked yet") }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        try Self.reserveBinding(directory: support.appendingPathComponent("PXIeHost/Inventory"),
                         cardID: Self.id(card))
        return try BoardSurvey(self, card, call(conn, card, PXIeTopazSurvey, count: PXIeSurveyCount))
    }
    #endif

    #if PXIE_TOMIC
    static let alignFrames = version >= 56 ? PXIeAlignFrames : 7
    static let alignFixed = version >= 56 ? PXIeAlignFixedWrites : 22

    func prepareOnce(_ confirmation: String, align: Bool) throws -> TomicReport {
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold: false)
        let p = card.probe
        guard confirmation == Self.id(card), card.verifiedAtLoad,
              let info = BoardInventory(card), info.versionRangesOverlap == true,
              info.crc16 == 0x625f, info.bytesRead == 148, info.bankMiB == [1024,1024],
              p["ConfigStatus"] == 32, p["TopazFinalStatus"] == 32,
              p["Recheck", default: 0] > 0, p["RecheckRestored"] == 1,
              p["FPGAOptions"] == 0x728, p["ADCStatus"] == 0x10805,
              p["ClockStatus"] == 0x800004c0, p["PLLStatus"] == 13,
              p["AlignStage"] == nil, align ? BoardStartup(card) != nil : p["StartStage"] == nil
        else { throw ScopeError("Require a matching physical board, current registry ID, firmware recheck and verified previous stage") }
        guard moduleBound || name != "B" || chassis.startupByCard["A"]?.adcAligned == true
        else { throw ScopeError("Board A must complete ADC alignment before board B can start") }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        guard try query(conn, card).consumed else { throw ScopeError("The load entry point is not locked yet") }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        try Self.reserveBinding(directory: support.appendingPathComponent(align ? "PXIeHost/Align" : "PXIeHost/Startup"),
                         cardID: Self.id(card))
        let data = try call(conn, card, align ? PXIeTomicAlign : PXIeTomicStart, count: PXIeTomicCount)
        #if PXIE_FIFO
        var report = try TomicReport(self, card, data, align: align)
        if align {
            do { report.includePattern(try fifo(conn, card, normal: false, capture: false)) }
            catch { report.includePattern(nil, readError: error.localizedDescription) }
        }
        return report
        #else
        return try TomicReport(self, card, data, align: align)
        #endif
    }
    #endif

    #if PXIE_FIFO
    private func fifo(_ conn: io_connect_t, _ card: Endpoint, normal: Bool,
                      capture: Bool) throws -> FifoSnapshot {
        guard normal || !capture else { throw ScopeError("Internal pattern capture is available only during alignment") }
        let meta = capture ? PXIePreviewCapture : (normal ? PXIePreviewMeta : PXIePatternMeta)
        let first = normal ? PXIePreviewFirst : PXIePatternFirst
        let next = capture ? UInt64(card.probe["PreviewSequence", default: 0] + 1) : nil
        let values = try call(conn, card, meta, count: PXIeFifoScalars, sequence: next)
        if let next, values[PXIeFifoResult] >> 16 != next { throw ScopeError("Capture frame number mismatch") }
        return try FifoSnapshot(card: name, id: Self.id(card), normal: normal, meta: values) { offset in
            try call(conn, card, first + offset, count: PXIeFifoScalars,
                     sequence: normal ? values[PXIeFifoResult] >> 16 : nil)
        }
    }

    func cached(normal: Bool) throws -> FifoSnapshot {
        let card = try target(Chassis.scan(), cold: false)
        try SD200Diagnostics.requireEarly(card.probe)
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        return try fifo(conn, card, normal: normal, capture: false)
    }

    #if PXIE_RESPONSE
    func response(confirmation: String? = nil) throws -> OffsetResponse {
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold: false)
        try SD200Diagnostics.requireEarly(card.probe)
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        if let confirmation {
            guard confirmation == Self.id(card), chassis.adcAlignmentOK, card.probe["ResponseFailure"] == nil,
                  chassis.cards.allSatisfy({ c in
                      let p = c.probe
                      return p["PatternMatched"] == 1 && p["PatternRestored"] == 1 && p["PatternFailure"] == 0 &&
                             p["ADCIdentifier"] == 0x41c && p["AlignCycles"] == 100 && p["AlignADC"] == 0x8e0 &&
                             p["Recheck", default: 0] >= 2 && p["RecheckRestored"] == 1 &&
                             p["PreviewFailure"] == nil &&
                             (p["ResponseFailure"] == nil || OffsetResponse.published(p))
                  }), name == "A" || OffsetResponse.published(chassis.cards[0].probe)
            else { throw ScopeError("Align both boards and disconnect inputs before running one offset test each, A then B") }
            let pattern = try fifo(conn, card, normal: false, capture: false)
            guard pattern.verified, Set(pattern.codes) == [341, 1023] else { throw ScopeError("Invalid ADC pattern") }
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            try Self.reserveBinding(directory: support.appendingPathComponent("PXIeHost/Response"), cardID: Self.id(card))
        }
        let selector = confirmation == nil ? PXIeResponseQuery : PXIeResponseStart
        let result = try call(conn, card, selector, count: PXIeResponseScalars)
        return try OffsetResponse(card: name, id: Self.id(card), meta: result) { index in
            let meta = try call(conn, card, PXIeResponseMeta, count: PXIeFifoScalars, sequence: UInt64(index))
            return try FifoSnapshot(card: name, id: Self.id(card), normal: true, meta: meta, diagnostic: true) { part in
                try call(conn, card, PXIeResponseFirst + part, count: PXIeFifoScalars, sequence: UInt64(index))
            }
        }
    }
    #endif

    #if PXIE_DMA_MAP
    #if PXIE_DMA_LINK
    #if PXIE_DMA_STAMP
    private func readEvents(_ conn:io_connect_t, _ card:Endpoint, pass:FinitePass) throws -> DMAEvents {
        var previous:UInt64=0
        if pass.rearmed {
            let prior=try readEvents(conn,card,pass:.first)
            guard prior.verified, let last=prior.segments.last, let tick=UInt64(last.reference), tick>0
            else { throw ScopeError("The previous round has no complete reference event") }
            previous=tick
        }
        let v=try call(conn,card,pass.offset+PXIeEventsQuery,count:PXIeLinkScalars)
        let details=try call(conn,card,pass.offset+PXIeEventsDetails,count:PXIeStampScalars)
        let trace=try call(conn,card,pass.offset+PXIeEventsTrace,count:PXIeStampScalars)
        return try DMAEvents(card:name,id:Self.id(card),link:v,details:details,trace:trace,previousReference:previous)
    }
    func recordEvents(pass:FinitePass = .first) throws -> DMAEvents {
        let card=try target(Chassis.scan(),cold:false)
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        return try readEvents(conn,card,pass:pass)
    }
    func wave(confirmation: String? = nil, record:Int=1, pass:FinitePass = .first) throws -> DMAWave {
        guard (1...PXIeRecordSegments).contains(record) else { throw ScopeError("Segment number must be 1 or 2") }
        let offset=pass.offset+(record-1)*PXIeWaveSelectorStride
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold: false)
        guard card.probe["LiveFailure"]==nil else { throw ScopeError("Use a window report saved from a read during capture") }
        try SD200Diagnostics.requireEarly(card.probe)
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        if let confirmation {
            guard confirmation == Self.id(card), chassis.adcAlignmentOK,
                  DMAWave.canRead(chassis.cards.map { pass.fields($0.probe) },card:name,record:record),
                  chassis.cards.allSatisfy({ c in
                      let p = c.probe, fields=pass.fields(p)
                      return DMAMapping.published(p) && DMALink.published(p,wide:true) && DMAStamp.published(p) &&
                          FiniteRecord.published(fields,rearmed:pass.rearmed) && DMAEvents.published(fields) && p["PatternMatched"]==1 && p["RecheckRestored"]==1 &&
                          p["PreviewFailure"]==nil && p["ResponseFailure"]==nil
                  })
            else { throw ScopeError("Finish onboard recording on both boards with cables disconnected, then transfer each segment once in A1, A2, B1, B2 order") }
            for role in Self.allCases {
                guard try role.finite(pass:pass).verified, try role.recordEvents(pass:pass).verified else {
                    throw ScopeError("Onboard count or events failed recheck")
                }
            }
            for role in Self.allCases {
                let last=role.port<port ? PXIeRecordSegments : (role==self ? record-1 : 0)
                for index in 0..<last {
                    let previous=try role.wave(record:index+1,pass:pass)
                    guard previous.payloadQualified else { throw ScopeError("Previous segment transfer failed verification") }
                }
            }
            let support = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                      appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/\(pass.directory)Wave/\(record)"),cardID:Self.id(card))
        }
        let v = try call(conn,card,offset+(confirmation == nil ? PXIeWaveQuery : PXIeWaveStart),count:PXIeLinkScalars)
        let details = try call(conn,card,offset+PXIeWaveDetails,count:PXIeWaveScalars)
        return try DMAWave(card:name,id:Self.id(card),link:v,details:details,record:record) { selector in
            try call(conn,card,pass.offset+selector,count:PXIeWaveScalars)
        }
    }
    func finite(pass:FinitePass = .first) throws -> FiniteRecord {
        let card=try target(Chassis.scan(),cold:false)
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        let v=try call(conn,card,pass.offset+PXIeRecordQuery,count:PXIeRecordScalars)
        let trace=try call(conn,card,pass.offset+PXIeRecordTrace,count:PXIeRecordScalars)
        let progress=try call(conn,card,pass.offset+PXIeRecordProgress,count:PXIeRecordScalars)
        return try FiniteRecord(card:name,id:Self.id(card),meta:v,trace:trace,progress:progress,rearmed:pass.rearmed)
    }
    func listen(confirmation:String) throws -> TriggerWait {
        let chassis=try Chassis.scan()
        let card=try target(chassis,cold:false)
        guard confirmation==Self.id(card), chassis.adcAlignmentOK,card.probe["ListenReady"]==nil,
              chassis.cards.allSatisfy({ e in
                  let p=e.probe
                  guard p["StreamFailure"]==nil, p["LiveFailure"]==nil, p["CrossArmed"]==nil,
                        StreamBlocks.priorRounds(p)==0, p["PatternMatched"]==1,p["PatternRestored"]==1,
                        p["RecheckRestored"]==1,p["Recheck"]==2,DMAMapping.published(p),
                        DMALink.published(p,wide:true),DMAStamp.published(p) else { return false }
                  return (e.port ?? 0)<port ? TriggerWait.prior(p) : p["ListenReady"]==nil
              }), try stamp().verified else { throw ScopeError("Prepare both boards, then verify receive state on A followed by B") }
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                 appropriateFor:nil,create:true)
        try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/Listen"),cardID:confirmation)
        let path=try call(conn,card,PXIeListenStart,count:16)
        let meta=try call(conn,card,PXIeListenMeta,count:16)
        let trace=try call(conn,card,PXIeListenTrace,count:16)
        return try TriggerWait(card:name,id:confirmation,path:path,control:meta,trace:trace)
    }
    #if PXIE_TOPAZ_A && PXIE_TOPAZ_B
    func depth(_ writer:DepthWriter,ids:[String:String],
               beforePublish:(DepthReport)throws->Void) throws -> DepthFile {
        let source=writer.audit.source
        let chassis=try Chassis.scan()
        let card=try target(chassis,cold:false)
        let current=try DepthRequest.selected(chassis)
        guard current.ids==ids,current.label==source.label,current.role==self,
              source.card==name,source.registryID==Self.id(card),source.registry==card.registryID,
              source.version==Self.version,source.api==Self.api else {
            throw ScopeError("Deep record board, segment or binding changed")
        }
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        // Map and release the zeroed CPU-only buffer before consuming the
        // slot or issuing a DMA request. Unmap needs the same descriptor.
        let probe=try RingMapping(conn,payload:true,depth:true)
        try probe.finishDepth("Before transfer")
        let map=try RingMapping(conn,payload:true,depth:true)
        defer {map.close()}
        let size=PXIeDepthFrameBytes*PXIeDepthPerBatch
        guard size>0,size<=PXIeDepthMemoryBytes,let address=UnsafeRawPointer(bitPattern:UInt(map.address))
        else {throw ScopeError("Invalid deep record mapping")}
        let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                 appropriateFor:nil,create:true)
        try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/Depth/\(source.slot+1)"),
                                cardID:source.registryID)
        for batch in 0..<PXIeDepthBatches {
            let report=try call(conn,card,PXIeDepthBatch,count:16,sequence:UInt64(source.sequence(batch)))
            // A synchronous RPC fills only a read-only CPU buffer. No
            // subsequent call is sent until all 16 copies pass validation.
            try writer.append(Data(bytes:address,count:size),summary:report)
        }
        try map.finishDepth("After receive")
        let file=try writer.finish(origin:"directDMA",beforePublish:beforePublish)
        let receipt=try call(conn,card,PXIeDepthReceipt,count:16,sequence:UInt64(source.slot+1))
        try writer.audit.verify(receipt,committed:true)
        return file
    }

    #if PXIE_NATIVE_DESK
    func adjustClock(_ snapshot:Chassis,table:CalibrationReport,step:Int,fs:Int) throws -> OscillatorReceipt {
        let card=try target(snapshot,cold:false)
        let row=card.probe
        guard Self.api>=PXIeApertureAPI,table.verified,table.card==name,table.registryID==Self.id(card),
              step==(row["OscStep"] ?? 0)+1,row["JointPass"]==step,row["JointArchived"]==1,
              row["JointReady"]==1,row["JointRestored"]==1,row["PCICommand"]==0,
              let reference=row["JointLast"],reference>0,
              try Chassis.driverBinding(card.registryID)==card.serviceID,
              try Chassis.scan()==snapshot else {throw OscillatorReceipt.invalid}
        let wire=try OscillatorReceipt.wire(card:name,step:step,requestedFS:fs)
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        let v=try call(conn,card,PXIeClockAlign,count:16,sequence:wire)
        let result=try OscillatorReceipt(v,table:table,reference:UInt64(reference),step:step,
                                         previous:row["OscCode"] ?? 0,fs:fs)
        let final=try Chassis.scan()
        let end=try target(final,cold:false)
        let expected=row.filter{!$0.key.hasPrefix("Osc")}.merging(result.fields){_,value in value}
        guard end.registryID==card.registryID,end.serviceID==card.serviceID,end.probe==expected,
              try Chassis.driverBinding(card.registryID)==card.serviceID,
              final.cards.filter({$0.port != port})==snapshot.cards.filter({$0.port != port})
        else {throw OscillatorReceipt.invalid}
        return result
    }

    /// Use one client per binding. A legacy operation must observe the whole
    /// original pair. A fleet operation pins its participating slots only.
    func rollingScale(_ card:Endpoint,binding:UInt64,load:Int=0) throws -> StreamPreviewScale {
        let invalid=StreamFrontPlan.invalid
        guard card.port==port,card.serviceID==binding,binding>0,
              let position=TomicPosition(0,0,loadMask:load),load==0 || card.probe["LiveLoadProtocol"]==1,
              try Chassis.driverBinding(card.registryID)==binding else {throw invalid}
        let id=Self.id(card)
        if !SD200Target.passiveReady(card.probe) {
            let plan=try captureFront(card,binding:binding)
            guard let scale=StreamPreviewScale(plan,position,card:name,registryID:id,binding:binding)
                else {throw invalid}
            return scale
        }
        let (table,trim)=try passiveCalibration(card,binding:binding)
        guard let scale=StreamPreviewScale(passive:table,trim:trim,binding:binding,row:card.probe,position:position),
              try Chassis.driverBinding(card.registryID)==binding else {throw invalid}
        return scale
    }


    private func passiveCalibration(_ card:Endpoint,binding:UInt64) throws -> (CalibrationReport,TomicTrimReport) {
        let invalid=StreamFrontPlan.invalid
        guard card.port==port,card.serviceID==binding,binding>0,SD200Target.passiveReady(card.probe),
              try Chassis.driverBinding(card.registryID)==binding else {throw invalid}
        let id=Self.id(card)
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw invalid}
        let table=try calibrationReport(conn,card,start:false)
        guard let profile=TomicProfile(table,card:name,registryID:id) else {throw invalid}
        let trim=try TomicTrimReport(profile:profile,meta:call(conn,card,PXIeTrimQuery,count:16))
        guard try Chassis.driverBinding(card.registryID)==binding else {throw invalid}
        return (table,trim)
    }


    static func rolling(_ snapshot:Chassis,roles:[Self],plans:[StreamPreviewScale],memories:[RollingMemory],
                        durationUS:UInt64?,stop:StreamStop?,lease:FleetCoordinator.Lease?=nil) throws -> [RollingReceipt] {
        let paired=roles.count>1,scoped=lease != nil
        guard !roles.isEmpty,roles.allSatisfy({$0.moduleBound==scoped}),
              memories.count==roles.count,plans.count==roles.count else {throw RollingMemory.invalid}
        if let lease {
            #if os(macOS)
            let ids=roles.compactMap(\.module)
            guard ids.count==roles.count,case .capture(let group)=lease.operation,group.buffer==nil,
                  roles[0].name=="A",roles.dropFirst().allSatisfy({$0.name=="B"}),
                  paired ? group.timing == .sharedStart && ids==lease.devices :
                    group.timing == .independent && lease.devices.contains(ids[0]),
                  ids.indices.allSatisfy({i in
                      let m=memories[i]
                      return !lease.cancelled(ids[i]) && group.members.contains(where:{
                          $0.id==ids[i] && $0.matchesLive(m)
                      })
                  }) else {throw RollingMemory.invalid}
            if paired {try snapshot.verifyGroup(ids)}
            #else
            throw RollingMemory.invalid
            #endif
        } else {
            guard roles.count==1 || (roles==[.a,.b] && Self.api>=PXIeRollingPairAPI) else {
                throw RollingMemory.invalid
            }
        }
        func unchanged() throws -> Bool {
            let current=try Chassis.scan()
            if !scoped {return current==snapshot}
            return try roles.allSatisfy {role in
                try role.target(current,cold:false)==role.target(snapshot,cold:false)
            }
        }
        func nextRound(_ role:Self,_ chassis:Chassis) throws -> Int? {
            if scoped {
                let card=try role.target(chassis,cold:false)
                return SD200Target.nextRollingRound(card.probe,version:Self.version)
            }
            return try SD200Target(DeskDiscovery.decode(chassis)).liveRound(card:role.name)
        }
        guard try unchanged() else {throw RollingMemory.invalid}
        var connections=[io_connect_t](),readers=[RollingReader]()
        var calls=[JointExchange.Call](),methods=[UInt64](),offsetsByCard=[[Int]]()
        defer {for c in connections {IOServiceClose(c)}}
        for (i,role) in roles.enumerated() {
            let memory=memories[i],preset=plans[i],name=role.name
            guard let round=try nextRound(role,snapshot),
                  let method=paired ? memory.rate.pairSelector:memory.selector else {throw RollingMemory.invalid}
            let card=try role.target(snapshot,cold:false)
            guard memory.rate != .mb370 || card.probe["RateD27"]==1,
                  memory.sampledInput==nil || (!paired && card.probe["SingleLiveProtocol"]==Int(PXIeSingleLiveProtocol))
            else {throw RollingMemory.invalid}
            let load=preset.frontKey>>26
            guard (0...3).contains(load),load==0 || (scoped && !paired && card.probe["LiveLoadProtocol"]==1)
                else {throw RollingMemory.invalid}
            let previous=UInt64(card.probe["RollingStop"] ?? 0)
            let id=Self.id(card)
            guard !memory.stopRequested,stop?.requested != true,Self.api>=PXIeRollingAPI,
                  (1...65535).contains(round),round==(card.probe["RollingRound"] ?? 0)+1,
                  (round==1)==(previous==0),card.serviceID==preset.binding,
                  id==preset.registryID,name==preset.card,preset.frontKey==(PXIeRollingFront|(load<<26)),
                  preset.scales.count==2,preset.scales.map(\.input)==[0,1],
                  try unchanged() else {throw StreamFrontPlan.invalid}
            let expected=preset
            let centers=expected.scales.map(\.offsetDAC)
            guard centers.allSatisfy({(0...65535).contains($0)}) else {throw StreamFrontPlan.invalid}
            let offsets=UInt32(centers[0])|(UInt32(centers[1])<<16)
            try memory.installPreview(.init(card:name,registryID:id,version:expected.version,
                                             round:round,scales:expected.scales))
            let conn=try role.connection(card)
            connections.append(conn)
            try role.checkPages(conn,card)
            readers.append(try RollingReader(conn,id:card.registryID,card:name,round:round,
                                             previous:previous,centers:offsets,memory:memory,load:load))
            methods.append(method)
            offsetsByCard.append(centers)
            let ticket:UInt64
            if scoped && paired && card.probe["FleetProtocol"]==1 {
                ticket=PXIeFleetRollingRequest(UInt32(round),UInt32(role.port),UInt32(roles[0].port),UInt32(roles.count))
            } else {
                let base=paired ? PXIeRollingPairRequest(UInt32(round)):PXIeRollingRequest(UInt32(round))
                ticket=load==0 ? base:base|(UInt64(0x5040+load)<<16)
            }
            guard ticket != 0 else {throw RollingMemory.invalid}
            calls.append {
                #if os(macOS)
                if let lease,let id=role.module {try lease.beginTransfer(id)}
                #endif
                return try role.call(conn,card,Int(method),count:PXIeWaveScalars,sequence:ticket)
            }
        }
        guard try unchanged(),stop?.requested != true else {throw RollingMemory.invalid}
        #if os(macOS)
        if let lease,paired {try Chassis.scan().verifyGroup(lease.devices)}
        #endif
        let receipts:[RollingReceipt]
        if paired {
            receipts=try RollingReader.runGroup(readers,durationUS:durationUS,stop:stop,perform:calls)
        } else {
            receipts=[try readers[0].run(durationUS:durationUS,stop:stop,perform:calls[0])]
        }
        let after=try Chassis.scan()
        for (i,role) in roles.enumerated() {
            let card=try role.target(snapshot,cold:false)
            let preset=plans[i],receipt=receipts[i],centers=offsetsByCard[i]
            let check=try role.target(after,cold:false)
            let row=check.probe
            guard try Chassis.driverBinding(card.registryID)==preset.binding,check.serviceID==card.serviceID,
                  check.registryID==card.registryID,scoped || snapshot.cards.count==after.cards.count,
                  (scoped || paired || snapshot.cards.filter({$0.port != role.port})==after.cards.filter({$0.port != role.port})),
                  row.filter({!$0.key.hasPrefix("Rolling")})==card.probe.filter({
                      !$0.key.hasPrefix("Rolling") && !$0.key.hasPrefix("Input")
                  }),
                  row["RollingFront"]==plans[i].frontKey,row["RollingFrames"]==receipt.frames,row["RollingPrevious"]==Int(receipt.previousStop),
                  row["RollingRound"]==receipt.round,row["RollingOffset0"]==centers[0],row["RollingOffset1"]==centers[1],
                  row["RollingHighWater"]==receipt.peakOutstanding,row["RollingMethod"]==Int(methods[i]),
                  row["RollingRaw"]==Int(receipt.finalCursor),row["RollingStop"]==Int(receipt.stopCursor),
                  row["RollingStage"]==PXIeRollingComplete,row["RollingBytes"]==Int(receipt.acquiredBytes),
                  try nextRound(role,after)==receipt.round+1
            else {throw RollingMemory.invalid}
        }
        return receipts
    }
    #endif

    func longStream(confirmation:String,seconds:Int,round:Int,finiteSource:Int,preset:StreamFrontPlan?,position:TomicPosition = .zero,stepKey:Int?=nil,waitKey:Int?=nil,writer:RingWriter,stop:StreamStop,
                    pfi1:Bool=false,lastPreviewOnly:Bool=false,preview:@escaping @Sendable (ScopeUpdate)->Void) throws -> RingOutcome {
        let chassis=try Chassis.scan()
        let card=try target(chassis,cold:false)
        let marker:Int
        if let waitKey {
            guard stepKey==nil,round==1,position == .zero,finiteSource==PXIeRingAfterFront,
                  let preset,let tag=RingStep.waitMarker(waitKey,preset:try preset.checkedKey(position),version:Self.version,seconds:seconds),
                  try preset.qualified().sensePlan(key:waitKey,receiver:true) != nil else {throw StreamFrontPlan.invalid}
            marker=tag
        } else if let stepKey {
            guard let tag=RingStep.marker(stepKey),seconds==40,round==1,position == .zero,
                  finiteSource==PXIeRingAfterFront,let preset,try preset.checkedKey(position)==1000,
                  let choice=FullTriggerChoice(key:stepKey),try preset.qualified().fullTrigger(choice) != nil
            else {throw StreamFrontPlan.invalid}
            marker=tag
        } else {marker=0}
        let wide=writer.layout.doubleWindow,bulk=writer.layout.bulk
        if wide || bulk != nil {
            guard marker==0,position == .zero,finiteSource==PXIeRingAfterFront,let preset,
                  writer.layout.acceptsWindow(seconds:seconds,version:Self.version,round:round,
                                              frontKey:try preset.checkedKey(position))
            else {throw StreamFrontPlan.invalid}
        }
        let factor=PFI1Burst.ready(chassis.cards.map(\.probe))
        if pfi1 {
            guard Self.version>=291,Self.api>=UInt64(PXIePFI1API),seconds==1,marker==0,
                  writer.layout == .ordinary,position == .zero,finiteSource==PXIeRingAfterFront,
                  let factor,let preset,try preset.checkedKey(position)==RingFront.settings(card.probe),
                  factor==1 || (factor==10 && Self.api>=UInt64(PXIePFI1PassiveAPI))
            else {throw StreamFrontPlan.invalid}
        }
        let selector=marker==0 ? writer.layout.method(seconds):
            waitKey != nil ? RingStep.waitSelector(seconds,version:Self.version) ?? 0:PXIeRingStepForty
        guard selector>0, RingReport.accepts(seconds,version:card.probe["ProbeVersion"] ?? 0),
              confirmation==Self.id(card),chassis.adcAlignmentOK,
              RingReport.nextRound(chassis.cards.map(\.probe),card:name,seconds:seconds,stepKey:stepKey,waitKey:waitKey,doubleWindow:wide,bulk:bulk)==round,
              RingReport.predecessor(chassis.cards.map(\.probe))==finiteSource,
              chassis.cards.allSatisfy({ e in
                  let p=e.probe
                  return DMAMapping.published(p) && DMALink.published(p,wide:true) && DMAStamp.published(p) &&
                      p["PatternMatched"]==1 && p["PatternRestored"]==1 && p["RecheckRestored"]==1
              }),!stop.requested,(preset != nil)==(finiteSource==PXIeRingAfterFront)
        else {throw ScopeError("Stream start requirements are unmet or start was cancelled")}
        if RingReport.clockCheck(seconds) {
            guard let preset,RingReport.clockPoint(round,key:try preset.checkedKey(position),seconds:seconds)
            else {throw StreamFrontPlan.invalid}
        }
        if let preset {
            guard try Chassis.driverBinding(card.registryID)==preset.binding,preset.table.registryID==confirmation,
                  preset.table.card==name,try preset.qualified().testPresetField==RingFront.settings(card.probe)
            else {throw StreamFrontPlan.invalid}
        } else {
            guard try stamp().verified else {throw ScopeError("Stream timestamp preflight failed")}
        }
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        try checkPages(conn,card)
        let reader=try RingReader(conn,registry:card.registryID,card:name,seconds:seconds,writer:writer,stop:stop,
                                  lastPreviewOnly:lastPreviewOnly)
        let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                 appropriateFor:nil,create:true)
        let dir=round==1 ? "PXIeHost/Stream":"PXIeHost/Stream-R\(round)"
        try Self.reserveBinding(directory:support.appendingPathComponent(dir),cardID:confirmation)
        let tag:UInt64
        if let preset {tag=UInt64(try preset.checkedKey(position))>>16}
        else {
            guard position == .zero else {throw StreamFrontPlan.invalid}
            tag=0
        }
        let sequence=UInt64(round | (finiteSource << PXIeRingSourceShift)) | (tag<<16) | (UInt64(marker)<<32)
        let file=try reader.runOutcome(preview,front:{
            guard let preset else {return nil}
            let after=try Chassis.scan()
            guard let active=after.cards.first(where:{$0.registryID==card.registryID}),
                  try Chassis.driverBinding(active.registryID)==preset.binding else {throw StreamFrontPlan.invalid}
            let receipt=try preset.receipt(active.probe,position:position)
            let gate=receipt.stimulus(preset.table.version)
            guard gate?.internalKey==stepKey,gate?.waitKey==waitKey else {throw StreamFrontPlan.invalid}
            return receipt
        }) {
            if pfi1 {
                guard selector==PXIeRingOne,sequence>>16==0 else {throw StreamFrontPlan.invalid}
                let sel=factor==10 ? PXIePFI1Passive:PXIePFI1One
                let token=factor==10 ? PXIePFI1PassiveTag:PXIePFI1Tag
                return try call(conn,card,sel,count:PXIeWaveScalars,
                                sequence:sequence | (UInt64(token)<<32))
            }
            return try call(conn,card,selector,count:PXIeWaveScalars,sequence:sequence)
        }
        let r=file.report
        guard (r.front?.pfi1 != nil)==pfi1,!pfi1 || r.front?.pfi1?.probeX==factor
        else {throw StreamFrontPlan.invalid}
        guard r.layout==writer.layout,r.stimulus?.internalKey==stepKey,r.stimulus?.waitKey==waitKey,r.round==round,r.finiteSource==finiteSource,r.registryID==confirmation,r.card==name,r.seconds==seconds else {
            throw ScopeError("Stream device or round mismatch")
        }
        let receipt=try call(conn,card,PXIeRingCommit,count:5,sequence:sequence)
        guard receipt==[Self.api,card.registryID,UInt64(round),UInt64(r.frames),r.summary[2]&0xffffffff] else {
            throw ScopeError("Driver did not acknowledge this round's windows and stop position")
        }
        return file
    }
    #endif

    func streamBlocks(confirmation:String?=nil,preview:(@Sendable (ScopeUpdate)->Void)?=nil) throws -> StreamBlocks {
        let chassis=try Chassis.scan()
        let card=try target(chassis,cold:false)
        if let confirmation {
            guard confirmation==Self.id(card), chassis.adcAlignmentOK,
                  StreamBlocks.canStart(chassis.cards.map(\.probe),card:name),
                  chassis.cards.allSatisfy({ c in
                      let p=c.probe
                      return DMAMapping.published(p) && DMALink.published(p,wide:true) && DMAStamp.published(p) &&
                          p["PatternMatched"]==1 && p["PatternRestored"]==1 && p["ADCIdentifier"]==0x41c &&
                          p["AlignADC"]==0x8e0 && p["Recheck",default:0]>=2 && p["RecheckRestored"]==1
                  }), try stamp().verified
            else { throw ScopeError("Disconnect external signals and complete preparation and timestamp tests on both boards, then read A followed by B") }
            if name=="B" {
                guard let peer=Self(rawValue:"A"), try peer.streamBlocks().verified else {
                    throw ScopeError("Board A stream window verification failed")
                }
            }
        }
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        if confirmation != nil {
            let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                      appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/Stream"),cardID:Self.id(card))
        }
        try checkPages(conn,card)
        let start=confirmation == nil ? PXIeStreamQuery : PXIeStreamRun
        let feed=(confirmation != nil && preview != nil) ?
            try ReadOnlyFeed(conn,registry:card.registryID,card:name) : nil
        defer {feed?.close()}
        let summary:[UInt64]
        if let feed,let preview {
            summary=try feed.capture(preview) {try call(conn,card,start,count:PXIeWaveScalars)}
        } else { summary=try call(conn,card,start,count:PXIeWaveScalars) }
        var cache=StreamCache()
        var report=try StreamBlocks(card:name,id:Self.id(card),summary:summary) { selector in
            try cache.fetch(selector,scalar:{ try call(conn,card,$0,count:PXIeWaveScalars) },
                            page:{ try readPage(conn,card,$0,$1) })
        }
        guard !report.verified || (cache.pagesRead==PXIeStreamBlocks*PXIeStreamPageCount &&
              StreamBlocks.priorRounds(card.probe)==report.priorFiniteRounds) else {
            throw ScopeError("Incomplete stream window page count")
        }
        if let feed {
            if report.verified {report.preview=try feed.proof(report)}
            guard feed.close() else {throw ScopeError("Could not unmap the preview")}
        }
        return report
    }

    func liveWindow(confirmation:String,pass:Int=1) throws -> LiveWindow {
        let chassis=try Chassis.scan()
        let card=try target(chassis,cold:false)
        guard confirmation==Self.id(card), chassis.adcAlignmentOK,
              chassis.cards.allSatisfy({ $0.probe["StreamFailure"]==nil && $0.probe["ListenReady"]==nil && $0.probe["CrossArmed"]==nil }),
              LiveWindow.canRead(chassis.cards.map(\.probe),card:name,pass:pass),
              chassis.cards.allSatisfy({ c in
                  let p=c.probe
                  return DMAMapping.published(p) && DMALink.published(p,wide:true) && DMAStamp.published(p) &&
                      p["PatternMatched"]==1 && p["PatternRestored"]==1 && p["ADCIdentifier"]==0x41c &&
                      p["AlignADC"]==0x8e0 && p["Recheck",default:0]>=2 && p["RecheckRestored"]==1 &&
                      p["PreviewFailure"]==nil && p["ResponseFailure"]==nil && p["WaveFailure"]==nil &&
                      p["RecordFailure"]==nil && p["EventsFailure"]==nil
              })
        else { throw ScopeError("Prepare both boards and verify timestamps. Keep inputs disconnected and read once during capture, A then B") }
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                  appropriateFor:nil,create:true)
        let offset=(pass-1)*PXIeWaveSelectorStride
        try Self.reserveBinding(directory:support.appendingPathComponent(pass==1 ? "PXIeHost/Live" : "PXIeHost/Repeat"),cardID:Self.id(card))
        let link=try call(conn,card,offset+PXIeLiveStart,count:PXIeLinkScalars)
        let meta=try call(conn,card,offset+PXIeLiveTrace,count:PXIeRecordScalars)
        let timing=try call(conn,card,offset+PXIeLiveTiming,count:PXIeRecordScalars)
        let progress=try call(conn,card,offset+PXIeLiveProgress,count:PXIeRecordScalars)
        let credits=try call(conn,card,offset+PXIeLiveCredits,count:PXIeRecordScalars)
        let cursor=try call(conn,card,offset+PXIeLiveCursor,count:PXIeRecordScalars)
        let details=try call(conn,card,offset+PXIeWaveDetails,count:PXIeWaveScalars)
        let wave=try DMAWave(card:name,id:Self.id(card),link:link,details:details,normal:PXIeLiveNormalADC==1,split:true) { selector in
            try call(conn,card,offset+selector,count:PXIeWaveScalars)
        }
        return try LiveWindow(wave:wave,meta:meta,timing:timing,progress:progress,credits:credits,cursor:cursor,pass:pass,
                              previous:pass==1 ? 0 : card.probe["LiveStable",default:0])
    }

    func timed(confirmation:String,pass:FinitePass = .first,deferred:Bool=false) throws -> TimedReport {
        guard !deferred || !pass.rearmed else {throw ScopeError("Deferred transfer is available only in the first round")}
        let chassis=try Chassis.scan()
        let card=try target(chassis,cold:false)
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        guard confirmation==Self.id(card), chassis.adcAlignmentOK,
              chassis.cards.allSatisfy({ $0.probe["StreamFailure"]==nil && $0.probe["ListenReady"]==nil && $0.probe["CrossArmed"]==nil }),
              pass.canArm(chassis.cards.map(\.probe),card:name),
              chassis.cards.allSatisfy({ c in
                  let p=c.probe
                  return DMAMapping.published(p) && DMALink.published(p,wide:true) && DMAStamp.published(p) &&
                      p["PatternMatched"]==1 && p["PatternRestored"]==1 && p["ADCIdentifier"]==0x41c &&
                      p["AlignADC"]==0x8e0 && p["Recheck",default:0]>=2 && p["RecheckRestored"]==1 &&
                      p["PreviewFailure"]==nil && p["ResponseFailure"]==nil && p["LiveFailure"]==nil
              })
        else { throw ScopeError("Verify timestamp DMA on both boards and keep inputs disconnected. Capture two records with trigger events on A followed by B") }
        if pass.rearmed {
            for role in Self.allCases {
                guard try role.finite().verified, try role.recordEvents().verified else {
                    throw ScopeError("Hardware recording and timestamps from the previous round are incomplete")
                }
                for index in 1...PXIeRecordSegments {
                    guard try role.wave(record:index).payloadQualified else {
                        throw ScopeError("The previous round still has unverified segments")
                    }
                }
            }
        }
        if name=="B", let peer=Self(rawValue:"A") {
            let prior=try peer.recordEvents(pass:pass)
            guard try peer.finite(pass:pass).verified, prior.verified,(prior.deferred==true)==deferred else {
                throw ScopeError("Board A count or events failed verification this round")
            }
        }
        guard try stamp().verified else { throw ScopeError("Data-path trigger is unverified") }
        let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                  appropriateFor:nil,create:true)
        try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/\(pass.directory)Timed"),cardID:Self.id(card))
        let v=try call(conn,card,deferred ? PXIeDeferredStart : pass.offset+PXIeTimedStart,count:PXIeRecordScalars)
        let trace=try call(conn,card,pass.offset+PXIeRecordTrace,count:PXIeRecordScalars)
        let progress=try call(conn,card,pass.offset+PXIeRecordProgress,count:PXIeRecordScalars)
        let record=try FiniteRecord(card:name,id:Self.id(card),meta:v,trace:trace,progress:progress,rearmed:pass.rearmed)
        let events=try readEvents(conn,card,pass:pass)
        guard (events.deferred==true)==deferred else {throw ScopeError("Driver returned a different timestamp read mode")}
        return try TimedReport(record:record,events:events)
    }
    func adcTrim(confirmation: String? = nil) throws -> TomicTrimReport {
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let table=try calibration()
        let invalid=TomicTrimReport.invalid
        guard let profile=TomicProfile(table,card:name,registryID:Self.id(card)) else { throw invalid }
        func bindings() throws -> [UInt64] {
            try initial.cards.map { try Chassis.driverBinding($0.registryID) }
        }
        let tokens=try bindings()
        guard Set(tokens).count==2, !tokens.contains(0) else { throw invalid }
        if let confirmation {
            guard confirmation==Self.id(card), initial.adcAlignmentOK, Self.allCases.count==2,
                  name==TomicTrimReport.next(initial.cards.map(\.probe)),
                  initial.cards.allSatisfy({ c in
                      let p=c.probe
                      return DMAMapping.published(p) && DMALink.published(p,wide:true) && DMAStamp.published(p) &&
                         p["PatternMatched"]==1 && p["PatternCount"]==96 && p["PatternRestored"]==1 &&
                         p["PatternFailure"]==0
                  }) else { throw invalid }
            for role in Self.allCases {
                let target=try role.target(initial,cold:false)
                let cached=role==self ? table : try role.calibration()
                guard let checked=TomicProfile(cached,card:role.name,registryID:Self.id(target)),
                      TomicTrimReport.usable(checked) else { throw invalid }
                if role.port < port {
                    guard try role.adcTrim().verified(against:checked) else { throw invalid }
                }
            }
        }
        let check=try Chassis.scan()
        guard initial.cards.map(\.registryID)==check.cards.map(\.registryID),
              initial.cards.map(\.probe)==check.cards.map(\.probe), try bindings()==tokens else { throw invalid }
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        guard try query(conn,card).consumed, try bindings()==tokens else { throw invalid }
        let key=confirmation == nil ? PXIeTrimQuery : PXIeTrimStart
        let meta=try call(conn,card,key,count:16)
        let result=try TomicTrimReport(profile:profile,meta:meta)
        var expected=initial.cards.map(\.probe)
        if confirmation != nil { expected[port-2].merge(result.published) { _,new in new } }
        let current=try Chassis.scan()
        guard expected==current.cards.map(\.probe), current.cards.map(\.registryID)==initial.cards.map(\.registryID),
              result.published.allSatisfy({ expected[port-2][$0.key]==$0.value }),
              result.failure != 0 || result.verified(against:profile), try bindings()==tokens else { throw invalid }
        return result
    }
    /// A capture uses a new connection to each card. Read the three
    /// immutable reports on that connection, without issuing a start
    /// command or retaining a cache across calls. A route, service or
    /// published field changing anywhere in the pair invalidates it.
    static func captureFronts(_ initial:Chassis) throws -> [StreamFrontPlan] {
        let invalid=StreamFrontPlan.invalid
        let roles=Self.allCases
        guard roles.map(\.name)==["A","B"],initial.adcAlignmentOK,initial.cards.count==2,
              TomicTrimReport.count(RingReport.trimContext(initial.cards.map(\.probe)))==2 else {throw invalid}
        let bindings=try initial.cards.map {try Chassis.driverBinding($0.registryID)}
        guard Set(bindings).count==2,!bindings.contains(0) else {throw invalid}
        let plans=try roles.enumerated().map { i,role -> StreamFrontPlan in
            let card=try role.target(initial,cold:false)
            guard card.serviceID==bindings[i],card.registryID==initial.cards[i].registryID else {throw invalid}
            return try role.captureFront(card,binding:bindings[i])
        }
        guard try Chassis.scan()==initial,
              try initial.cards.map({try Chassis.driverBinding($0.registryID)})==bindings else {throw invalid}
        return plans
    }

    func captureFront(_ card:Endpoint,binding:UInt64) throws -> StreamFrontPlan {
        let invalid=StreamFrontPlan.invalid
        guard card.port==port,card.serviceID==binding,binding>0 else {throw invalid}
        let conn=try self.connection(card)
        defer {IOServiceClose(conn)}
        guard try self.query(conn,card).consumed else {throw invalid}
        let table=try self.calibrationReport(conn,card,start:false)
        guard let profile=TomicProfile(table,card:self.name,registryID:Self.id(card)) else {throw invalid}
        let trim=try TomicTrimReport(profile:profile,meta:self.call(conn,card,PXIeTrimQuery,count:16))
        let test=AnalogTest.front
        let reply=try self.call(conn,card,test.selector(start:false),count:16)
        let words=try self.readPage(conn,card,test.page,test.byteCount)
        let front=try AnalogReport(test:test,profile:profile,meta:reply,words:words)
        let plan=StreamFrontPlan(binding:binding,table:table,trim:trim,front:front)
        _=try plan.captureProfile(self.name,Self.id(card),binding:binding,row:card.probe)
        return plan
    }

    static func validateTrims(_ chassis:Chassis) throws {
        guard let n=TomicTrimReport.count(RingReport.trimContext(chassis.cards.map(\.probe))), n==0 || n==2 else {
            throw TomicTrimReport.invalid
        }
        if n==2 {
            for role in allCases {
                let card=try role.target(chassis,cold:false)
                guard let p=TomicProfile(try role.calibration(),card:role.name,registryID:id(card)),
                      try role.adcTrim().verified(against:p) else { throw TomicTrimReport.invalid }
            }
        }
    }
    /// Rendezvous after calibration. The extension derives the sending card
    /// from the pinned PCI identity and always keeps both DMA engines idle.
    static func launchPair(ids:[String]?=nil) throws -> LaunchPair {
        let error=LaunchReport.invalid
        let first=try Chassis.scan()
        // Enforce exclusive use of PXI_Trig0 for both the CLI and panel.
        // Reading a completed report never enables an output.
        if ids != nil {try first.verifyTriggerTopology()}
        guard first.adcAlignmentOK,let a=Self(rawValue:"A"),let b=Self(rawValue:"B") else {throw error}
        let roles=[a,b]
        let cards=try roles.map{try $0.target(first,cold:false)}
        let names=cards.map(Self.id),rows=cards.map(\.probe)
        let binding=try cards.map{try Chassis.driverBinding($0.registryID)}
        guard Set(names).count==2,Set(binding).count==2,!binding.contains(0),
              ids==nil ? LaunchPair.hasData(rows) && LaunchPair.validState(rows) :
                ids==names && LaunchPair.eligible(rows) else {throw error}
        for i in roles.indices {
            guard try TomicProfile(roles[i].calibration(),card:roles[i].name,registryID:names[i]) != nil,
                  DMAMapping.published(rows[i]),DMALink.published(rows[i],wide:true),DMAStamp.published(rows[i])
            else {throw error}
        }
        func unchanged(_ expected:[[String:Int]]) throws {
            let current=try Chassis.scan()
            if ids != nil {try current.verifyTriggerTopology()}
            guard current.cards.map(Self.id)==names,current.cards.map(\.probe)==expected,
                  try current.cards.map({try Chassis.driverBinding($0.registryID)})==binding else {throw error}
        }
        let ca=try a.connection(cards[0])
        defer {IOServiceClose(ca)}
        let cb=try b.connection(cards[1])
        defer {IOServiceClose(cb)}
        let connections=[ca,cb]
        for i in roles.indices {
            guard try roles[i].query(connections[i],cards[i]).consumed else {throw error}
        }
        func page(_ i:Int,_ selector:Int) throws -> [UInt64] {
            try roles[i].call(connections[i],cards[i],selector,count:PXIeStampScalars)
        }
        var exchange:LaunchExchange.Completed?
        if ids != nil {
            let left=try JointBarrier(ca,launch:true)
            defer {left.close()}
            let right=try JointBarrier(cb,launch:true)
            defer {right.close()}
            try unchanged(rows)
            let dir=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                               appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:dir.appendingPathComponent("PXIeHost/StartPair"),
                                    cardID:names.joined(separator:"-"))
            exchange=try LaunchExchange.run([left.page,right.page],perform:[
                {try page(0,PXIeLaunchBegin)}, {try page(1,PXIeLaunchBegin)}
            ])
            guard left.close(),right.close() else {throw error}
        }
        var expected=rows,reports=[LaunchReport]()
        for i in roles.indices {
            let first=try page(i,PXIeLaunchQuery)
            let words=try first+page(i,PXIeLaunchTimes)+page(i,PXIeLaunchStop)
            let report=try LaunchReport.decode(words,card:roles[i].name,entry:cards[i].registryID)
            guard try page(i,PXIeLaunchQuery)==first else {throw error}
            if ids != nil {expected[i].merge(report.published){_,v in v}}
            guard expected[i].filter({$0.key.hasPrefix("Launch")})==report.published else {throw error}
            reports.append(report)
        }
        let pair=try LaunchPair.checked(reports)
        guard LaunchPair.validState(expected),ids==nil || exchange.map({pair.matches(offered:$0.offered,replies:$0.replies)})==true else {throw error}
        try unchanged(expected)
        return pair
    }

    /// Only the four-argument signed command starts the private timer.
    /// A detached cache reader is limited to the immutable 16-word pages.
    func tickReport(ids:[String]?=nil,receiver:TickReceiver = .frequency) throws -> TickReport {
        let invalid=TickReport.invalid
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let rows=initial.cards.map(\.probe),names=initial.cards.map(Self.id)
        let i=port-2
        guard initial.adcAlignmentOK,Set(names).count==2,(0...1).contains(i),
              let n=TickReport.count(rows) else {throw invalid}
        if let ids {
            guard ids==names,TickReport.next(rows,receiver:receiver)==name else {throw invalid}
        } else if n<=i {throw invalid}
        func tokens() throws -> [UInt64] {
            try initial.cards.map {try Chassis.driverBinding($0.registryID)}
        }
        let bound=try tokens()
        guard !bound.contains(0),Set(bound).count==2 else {throw invalid}
        for (index,id) in names.enumerated() {
            guard let peer=Self(rawValue:index==0 ? "A":"B"),
                  try TomicProfile(peer.calibration(),card:peer.name,registryID:id) != nil,
                  DMAMapping.published(rows[index]),DMALink.published(rows[index],wide:true),
                  DMAStamp.published(rows[index]) else {throw invalid}
        }
        if ids != nil && i==1 {
            guard let a=Self(rawValue:"A") else {throw invalid}
            let first=try a.tickReport()
            guard first.registryID==names[0],first.receiver==receiver else {throw invalid}
        }
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        let latest=try Chassis.scan()
        guard try query(conn,card).consumed,latest.cards.map(Self.id)==names,
              latest.cards.map(\.probe)==rows,try tokens()==bound else {throw invalid}
        if ids != nil {
            let dir=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                               appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:dir.appendingPathComponent("PXIeHost/Tick"),cardID:names[i])
        }
        let first=try call(conn,card,ids==nil ? PXIeTickQuery:receiver.start,count:PXIeStampScalars)
        var words=first
        if first[0]>>32==PXIeTickMarker || first[0]>>32==PXIeToneMarker {
            for op in PXIeTickDMA...PXIeTickEvents {
                words+=try call(conn,card,op,count:PXIeStampScalars)
            }
        }
        let report=try TickReport.decode(words,card:name,entry:card.registryID)
        guard ids==nil || report.receiver==receiver,
              try call(conn,card,PXIeTickQuery,count:PXIeStampScalars)==first else {throw invalid}
        let current=try Chassis.scan()
        let probes=current.cards.map(\.probe)
        var expected=rows
        if ids != nil {expected[i].merge(report.published) { _,new in new }}
        guard current.cards.map(Self.id)==names,try tokens()==bound,expected==probes,
              TickReport.count(probes)==(ids==nil ? n:n+1),
              probes[i].filter({$0.key.hasPrefix("Tick")})==report.published else {throw invalid}
        return report
    }

    /// One centered, unloaded receiver check on this binding. Re-open
    /// only cached reports from both devices to bind the selection to
    /// the installed calibration and most recently qualified range.
    func senseReport(ids:[String]?=nil,choice:SenseChoice?=nil) throws -> SenseReport {
        let invalid=SenseReport.invalid
        guard (ids==nil)==(choice==nil) else {throw invalid}
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let cards=initial.cards
        let names=cards.map(Self.id)
        let pair=cards.map(\.probe)
        let i=port-2
        guard initial.adcAlignmentOK,Set(names).count==2,let n=SenseReport.count(pair),
              let span=pair[i]["AnalogRangeMV"] else {throw invalid}
        let selected:SenseChoice
        if let choice,let ids {
            guard ids==names,choice.rangeMV==span,SenseReport.next(pair)==name else {throw invalid}
            selected=choice
        } else {
            guard n>i,let key=pair[i]["SenseKey"],let cached=SenseChoice(key:key,rangeMV:span) else {throw invalid}
            selected=cached
        }
        func tokens() throws -> [UInt64] {
            try cards.map { try Chassis.driverBinding($0.registryID) }
        }
        let bound=try tokens()
        guard !bound.contains(0),Set(bound).count==2 else {throw invalid}
        let profiles=try Self.checkedFronts(initial,invalid:invalid)
        if choice != nil && i==1 {
            guard let a=Self(rawValue:"A"),let request=pair[0]["SenseKey"] else {throw invalid}
            let previous=try a.senseReport()
            guard previous.key==request,previous.registryID==names[0],
                  previous.tableSHA256==profiles[0].sha256 else {throw invalid}
        }
        let profile=profiles[i]
        guard profile.sensePlan(key:selected.key) != nil else {throw invalid}
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        let latest=try Chassis.scan()
        guard try query(conn,card).consumed,latest.cards.map(Self.id)==names,
              latest.cards.map(\.probe)==pair,try tokens()==bound else {throw invalid}
        if choice != nil {
            let dir=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                               appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:dir.appendingPathComponent("PXIeHost/Sense"),cardID:names[i])
        }
        let raw=try call(conn,card,choice==nil ? PXIeSenseQuery:PXIeSenseStart,
                         count:PXIeSenseWords,sequence:choice.map { UInt64($0.key) })
        let result=try SenseReport.decode(raw,profile:profile,choice:selected)
        let after=try Chassis.scan()
        let probes=after.cards.map(\.probe)
        guard after.cards.map(Self.id)==names,try tokens()==bound,
              SenseReport.count(probes)==(choice==nil ? n:n+1),
              probes[1-i]==pair[1-i],
              probes[i].filter({!$0.key.hasPrefix("Sense")})==pair[i].filter({!$0.key.hasPrefix("Sense")}),
              result.verified(profile,choice:selected,probe:probes[i]) else {throw invalid}
        return result
    }

    private static func checkedFronts(_ initial:Chassis,invalid:ScopeError) throws -> [TomicProfile] {
        let names=initial.cards.map(Self.id),pair=initial.cards.map(\.probe)
        guard names.count==2 else {throw invalid}
        try Self.validateTrims(initial)
        var profiles=[TomicProfile]()
        for (idx,id) in names.enumerated() {
            guard let peer=Self(rawValue:idx==0 ? "A":"B"),
                  let profile=try TomicProfile(peer.calibration(),card:peer.name,registryID:id),
                  DMAMapping.published(pair[idx]),DMALink.published(pair[idx],wide:true),
                  DMAStamp.published(pair[idx]) else {throw invalid}
            let front=try peer.analogTest(.front)
            guard front.card==peer.name,front.test == .front,front.verified(against:profile),
                  front.preset==TomicFrontPreset(snapshot:pair[idx]),
                  front.published.allSatisfy({pair[idx][$0.key]==$0.value}),
                  let active=profile.qualified(front.preset) else {throw invalid}
            profiles.append(active)
        }
        return profiles
    }

    /// Only the explicit disconnected command can start both controllers.
    /// Loading a saved result never maps a ticket or changes the hardware.
    static func jointGate(ids:[String]?=nil,choice:FullTriggerChoice?=nil) throws -> JointGate {
        let error=JointGateReport.invalid
        let first=try Chassis.scan()
        guard (ids==nil)==(choice==nil),first.adcAlignmentOK,
              let a=Self(rawValue:"A"),let b=Self(rawValue:"B") else {throw error}
        let roles=[a,b],cards=try [a,b].map{try $0.target(first,cold:false)}
        let names=cards.map(Self.id),rows=cards.map(\.probe)
        let binding=try cards.map{try Chassis.driverBinding($0.registryID)}
        guard Set(names).count==2,Set(binding).count==2,!binding.contains(0),
              ids==nil ? JointGate.hasData(rows) && JointGate.validState(rows) :
                ids==names && JointGate.eligible(rows),
              let trigger=choice ?? FullTriggerChoice(key:rows[0]["GateKey"] ?? 0) else {throw error}
        let profiles=try checkedFronts(first,invalid:error)
        guard profiles[0].fullTrigger(trigger) != nil,
              profiles.allSatisfy({ $0.testPresetField==1000 && $0.testBandMHz==20 && !$0.split })
        else {throw error}
        func unchanged(_ expected:[[String:Int]]) throws {
            let current=try Chassis.scan()
            guard current.cards.map(Self.id)==names,current.cards.map(\.probe)==expected,
                  try current.cards.map({try Chassis.driverBinding($0.registryID)})==binding else {throw error}
        }
        let ca=try a.connection(cards[0])
        defer {IOServiceClose(ca)}
        let cb=try b.connection(cards[1])
        defer {IOServiceClose(cb)}
        let connections=[ca,cb]
        for i in roles.indices {
            guard try roles[i].query(connections[i],cards[i]).consumed else {throw error}
        }
        func page(_ i:Int,_ selector:Int) throws -> [UInt64] {
            try roles[i].call(connections[i],cards[i],selector,count:PXIeStampScalars,
                              sequence:selector==PXIeGateBegin ? UInt64(trigger.key):nil)
        }
        var exchange:LaunchExchange.Completed?
        if ids != nil {
            let left=try JointBarrier(ca,gate:true)
            defer {left.close()}
            let right=try JointBarrier(cb,gate:true)
            defer {right.close()}
            try unchanged(rows)
            let dir=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                               appropriateFor:nil,create:true)
            try reserveBinding(directory:dir.appendingPathComponent("PXIeHost/JointGate"),
                               cardID:names.joined(separator:"-"))
            exchange=try LaunchExchange.run([left.page,right.page],perform:[
                {try page(0,PXIeGateBegin)}, {try page(1,PXIeGateBegin)}
            ],analog:true)
            guard left.close(),right.close() else {throw error}
        }
        var expected=rows,words=[[UInt64]]()
        for i in roles.indices {
            let first=try page(i,PXIeGateQuery)
            words.append(try first+page(i,PXIeGateSamples)+page(i,PXIeGateStop)+page(i,PXIeGateTimes))
            guard try page(i,PXIeGateQuery)==first else {throw error}
        }
        let pair=try JointGate.checked(words,profiles:profiles,choice:trigger)
        if let exchange {
            guard pair.matches(offered:exchange.offered,replies:exchange.replies) else {throw error}
            for i in roles.indices {expected[i].merge(pair.cards[i].published){_,v in v}}
        }
        guard JointGate.validState(expected),pair.verified(profiles,rows:expected) else {throw error}
        try unchanged(expected)
        return pair
    }

    func comparatorStart(ids:[String]?=nil,choice:FullTriggerChoice?=nil) throws -> ComparatorStart {
        let invalid=ComparatorStart.invalid
        guard (ids==nil)==(choice==nil) else {throw invalid}
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let cards=initial.cards
        let names=cards.map(Self.id)
        let pair=cards.map(\.probe)
        let i=port-2
        guard initial.adcAlignmentOK,Set(names).count==2,let n=ComparatorStart.count(pair) else {throw invalid}
        let selected:FullTriggerChoice
        if let choice,let ids {
            guard ids==names,ComparatorStart.next(pair)==name else {throw invalid}
            selected=choice
        } else {
            guard n>i,let key=pair[i]["ComparatorKey"],let cached=FullTriggerChoice(key:key) else {throw invalid}
            selected=cached
        }
        func tokens() throws -> [UInt64] {
            try cards.map { try Chassis.driverBinding($0.registryID) }
        }
        let bound=try tokens()
        guard !bound.contains(0),Set(bound).count==2 else {throw invalid}
        let profiles=try Self.checkedFronts(initial,invalid:invalid)
        if choice != nil && i==1 {
            guard let a=Self(rawValue:"A"),let request=pair[0]["ComparatorKey"] else {throw invalid}
            let previous=try a.comparatorStart()
            guard previous.key==request,previous.registryID==names[0],
                  previous.tableSHA256==profiles[0].sha256 else {throw invalid}
        }
        let profile=profiles[i]
        guard profile.fullTrigger(selected) != nil else {throw invalid}
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        let latest=try Chassis.scan()
        guard try query(conn,card).consumed,latest.cards.map(Self.id)==names,
              latest.cards.map(\.probe)==pair,try tokens()==bound else {throw invalid}
        if choice != nil {
            let dir=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                               appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:dir.appendingPathComponent("PXIeHost/Comparator"),cardID:names[i])
        }
        func page(_ selector:Int) throws -> [UInt64] {
            try call(conn,card,selector,count:PXIeStampScalars,
                     sequence:selector==PXIeComparatorBegin ? UInt64(selected.key):nil)
        }
        let first=try page(choice==nil ? PXIeComparatorQuery:PXIeComparatorBegin)
        let raw=try first+page(PXIeComparatorTimes)+page(PXIeComparatorStop)
        let result=try ComparatorStart.decode(raw,profile:profile,choice:selected)
        guard try page(PXIeComparatorQuery)==first else {throw invalid}
        let after=try Chassis.scan()
        let probes=after.cards.map(\.probe)
        guard after.cards.map(Self.id)==names,try tokens()==bound,
              ComparatorStart.count(probes)==(choice==nil ? n:n+1),
              probes[1-i]==pair[1-i],
              probes[i].filter({!$0.key.hasPrefix("Comparator")})==pair[i].filter({!$0.key.hasPrefix("Comparator")}),
              result.verified(profile,probe:probes[i]) else {throw invalid}
        return result
    }

    // A report query is never an ARM operation. In particular, reading a
    // timeout on another client can neither start a wave nor reopen a slot.
    func inputCache() throws -> InputReport {
        let invalid=InputReport.invalid
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let pair=initial.cards.map(\.probe),index=port-2
        guard initial.adcAlignmentOK,(0...1).contains(index),
              let n=InputReport.count(pair),n>index,let preset=TomicFrontPreset(snapshot:card.probe),
              let key=card.probe["InputKey"],let transfers=card.probe["InputTransfers"],
              let choice=SenseChoice(key:key,preset:preset),
              let profile=try TomicProfile(calibration(),card:name,registryID:Self.id(card))?.qualified(TomicFrontPreset(snapshot:card.probe))
        else {throw invalid}
        let binding=try Chassis.driverBinding(card.registryID)
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        let raw=try call(conn,card,PXIeInputQuery,count:16)
        let report=try InputReport.decode(raw,profile:profile,choice:choice,transfers:transfers)
        let final=try Chassis.scan()
        guard report.verified(profile:profile,choice:choice,row:pair[index]),
              binding>0,try Chassis.driverBinding(card.registryID)==binding,
              final.cards.map(Self.id)==initial.cards.map(Self.id),
              final.cards.map(\.probe)==pair else {throw invalid}
        return report
    }

    func burstCache() throws -> BurstReport {
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let pair=initial.cards.map(\.probe),index=port-2
        guard initial.adcAlignmentOK,(0...1).contains(index),
              let n=BurstReport.count(pair),n>index,let transfers=card.probe["InputTransfers"],
              let profile=try TomicProfile(calibration(),card:name,registryID:Self.id(card))?
                .qualified(TomicFrontPreset(snapshot:card.probe)) else {throw BurstSource.invalid}
        let binding=try Chassis.driverBinding(card.registryID)
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        let raw=try call(conn,card,PXIeManualQuery,count:16)
        let report=try BurstReport.decode(raw,profile:profile,transfers:transfers)
        let final=try Chassis.scan()
        guard report.verified(profile:profile,row:pair[index]),binding>0,
              try Chassis.driverBinding(card.registryID)==binding,
              final.cards.map(Self.id)==initial.cards.map(Self.id),
              final.cards.map(\.probe)==pair else {throw BurstSource.invalid}
        return report
    }

    func manualCache() throws -> ManualReport {
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let pair=initial.cards.map(\.probe),index=port-2
        guard initial.adcAlignmentOK,(0...1).contains(index),
              let n=ManualReport.count(pair),n>index,let transfers=card.probe["InputTransfers"],
              let profile=try TomicProfile(calibration(),card:name,registryID:Self.id(card))?
                .qualified(TomicFrontPreset(snapshot:card.probe)) else {throw ManualReport.invalid}
        let binding=try Chassis.driverBinding(card.registryID)
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        let raw=try call(conn,card,PXIeManualQuery,count:16)
        let report=try ManualReport.decode(raw,profile:profile,transfers:transfers)
        let final=try Chassis.scan()
        guard report.verified(profile:profile,row:pair[index]),binding>0,
              try Chassis.driverBinding(card.registryID)==binding,
              final.cards.map(Self.id)==initial.cards.map(Self.id),
              final.cards.map(\.probe)==pair else {throw ManualReport.invalid}
        return report
    }

    func receiveInput(ids:[String],choice:SenseChoice,folder:URL,depth:InputDepth,origin:InputOrigin,arm:Int,holdoff:InputHoldoff = .off,series:Bool=false,deadline:InputDeadline = .standard,preview:FullReadMonitor?=nil) throws -> InputResult {
        guard case let .edges(r)=try captureCentered(ids:ids,choice:choice,folder:folder,depth:depth,origin:origin,arm:arm,holdoff:holdoff,series:series,deadline:deadline,preview:preview)
        else {throw InputReport.invalid}
        return r
    }
    func receiveManual(ids:[String],folder:URL,change:Bool=false,position:TomicPosition = .zero,round:Int=1,depth:InputDepth = .two,preview:FullReadMonitor?=nil) throws -> ManualResult {
        guard case let .local(r)=try captureCentered(ids:ids,choice:nil,folder:folder,depth:depth,change:change,position:position,round:round,preview:preview)
        else {throw ManualReport.invalid}
        return r
    }
    func receiveBurst(ids:[String],folder:URL,trigger:FullTriggerChoice?=nil,depth:InputDepth = .four,preview:FullReadMonitor?=nil) throws -> BurstResult {
        guard case let .burst(r)=try captureCentered(ids:ids,choice:nil,folder:folder,depth:depth,burst:true,burstTrigger:trigger,preview:preview)
        else {throw BurstSource.invalid}
        return r
    }

    // The driver retires an input receipt when this card seals a new
    // rolling round. The other card's progress cannot renew this attempt.
    static func inputAttemptSuffix(_ row:[String:Int]) throws -> String {
        guard row.keys.contains(where:{$0.hasPrefix("Rolling")}) else {return ""}
        guard let n=row["RollingRound"],(1...65535).contains(n),
              row["RollingReady"]==1,row["RollingRestored"]==1,row["RollingReturned"]==1,
              row["RollingFailure"]==0,row["RollingRetained"]==0,row["RollingIssue"]==0
        else {throw InputReport.invalid}
        return "-L\(n)"
    }

    // DMA transport is common. Each source validates a distinct command,
    // success tag, archive type, sealed receipt and registry publication.
    private enum CenteredResult {
        case burst(BurstResult)
        case edges(InputResult)
        case local(ManualResult)
    }

    private func captureCentered(ids:[String],choice:SenseChoice?,folder:URL,depth:InputDepth = .two,origin:InputOrigin = .standard,arm:Int=0,holdoff:InputHoldoff = .off,series:Bool=false,deadline:InputDeadline = .standard,change:Bool=false,position:TomicPosition = .zero,round:Int=1,burst:Bool=false,burstTrigger:FullTriggerChoice?=nil,preview:FullReadMonitor?=nil) throws -> CenteredResult {
        let manual=choice==nil
        let invalid=burst ? BurstSource.invalid:manual ? ManualReport.invalid:InputReport.invalid
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let index=port-2
        let pair=initial.cards.map(\.probe)
        let steps=burst ? BurstLayout(depth,version:Self.version):nil
        let path=folder.appendingPathComponent(name+(burst ? ".pxburst":change ? ".pxreturn":manual ? ".pxmanual":".pxinput"))
        let manager=FileManager.default
        guard (0...1).contains(index),ids.count==2,Set(ids).count==2,ids==initial.cards.map(Self.id),
              initial.adcAlignmentOK,manual || !change,
              burst || burstTrigger==nil,
              !burst || (manual && !change && Self.version>=185 && position == .zero &&
                         steps != nil && round==1 && origin == .standard),
              origin == .standard || (!manual && Self.version>=158),
              manual ? (depth == .two || (!change && round==1 && depth.localAllowed(Self.version))) :
                  (depth == .two || Self.version>=depth.minimumVersion),
              position == .zero || (manual && !change),
              (1...PXIeFullPasses).contains(round),manual || round==1,
              let wait=InputWait(arm,holdoff:holdoff,series:series,deadline:deadline,version:Self.version),
              manual ? (arm==0 && !series && deadline == .standard && holdoff == .off &&
                        (burst ? BurstReport.next(pair):ManualReport.next(pair,change:change,round:round))==name) :
                  choice.map({ InputReport.accepts(pair,name:name,choice:$0,depth:depth,origin:origin,arm:arm,holdoff:holdoff,series:series,deadline:deadline) })==true,
              let selectedPreset=TomicFrontPreset(snapshot:card.probe),
              (manual || choice==SenseChoice(key:choice?.key ?? 0,preset:selectedPreset)),
              folder.isFileURL,!manager.fileExists(atPath:path.path),
              try folder.resourceValues(forKeys:[.isDirectoryKey]).isDirectory==true,
              let capacity=try folder.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              PXIeInputWords==64,PXIeFullBytes==FullAnalogAudit.size,
              PXIeFullBatches==FullAnalogAudit.pages else {throw invalid}
        func bindings() throws -> [String] {
            try initial.cards.map { "0x"+String(try Chassis.driverBinding($0.registryID),radix:16) }
        }
        let bound=try bindings()
        guard Set(bound).count==2,!bound.contains("0x0") else {throw invalid}
        let plans=try Self.captureFronts(initial)
        let tables=plans.map(\.table),fronts=plans.map(\.front),trims=plans.map(\.trim)
        for (i,id) in ids.enumerated() {
            guard DMAMapping.published(pair[i]),DMALink.published(pair[i],wide:true),
                  DMAStamp.published(pair[i]),bound[i]=="0x"+String(plans[i].binding,radix:16),
                  tables[i].registryID==id else {throw invalid}
            if !manual || burst {
                let calibrated=try plans[i].qualified()
                guard let tdc=calibrated.tdc,tdc.lowerBound>=60,tdc.upperBound<=200,tdc.lowerBound<tdc.upperBound
                else {throw invalid}
            }
        }
        if index==1 {
            guard let prior=Self(rawValue:"A") else {throw invalid}
            let priorID=try burst ? prior.burstCache().registryID:manual ? prior.manualCache().registryID:prior.inputCache().registryID
            guard priorID==ids[0] else {throw invalid}
        }
        guard let profile=TomicProfile(tables[index],card:name,registryID:ids[index])?.qualified(fronts[index].preset),
              manual || choice.flatMap({profile.sensePlan(key:$0.key,receiver:true)}) != nil else {throw invalid}
        let request:Int
        if let choice {
            if arm>1 {
                let prior=try inputCache()
                guard prior.arm+1==arm,prior.series==series,prior.key==choice.key,
                      series ? (prior.canPair && !prior.expired && prior.records==depth.rawValue) :
                               (prior.canWait && prior.expired && prior.records==0),
                      prior.depth==depth,prior.origin==origin,prior.holdoff==holdoff,prior.registryID==ids[index],
                      prior.verified(profile:profile,choice:choice,row:pair[index]) else {throw invalid}
            }
            request=choice.key
        } else if burst {
            let t=burstTrigger ?? .standard(name)
            guard BurstSource.choice(key:t.key,card:name,version:Self.version)==t,
                  !profile.split,Self.version>=254 || profile.testPresetField==1000,
                  t.allowed(rangeMV:profile.testRangeMV),profile.fullTrigger(t) != nil else {throw invalid}
            request=t.key
        } else if change {
            _=try ReturnChange(profile,latency:1)
            request=ReturnChange.key(name)
        } else {
            guard let key=position.localKey(preset:profile.testPresetField,version:profile.version) else {throw invalid}
            _=try SenseReport.budget(profile,position:position)
            request=key
        }
        let layout=manual && !change && !burst
            ? FullReadLayout(api:UInt64(PXIeStampAPI),depth:depth,key:UInt64(request)):.regular
        let expectedPages=layout.pages(depth)
        guard layout.allows(depth),capacity>=InputFile.headerSize+layout.bodyBytes(depth)+8*1024*1024 else {throw invalid}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw invalid}
        let test=try RingMapping(conn,payload:true,depth:true,full:true,pairBuffer:layout == .pair)
        try test.finishDepth("Before fixed-offset capture")
        let map=try RingMapping(conn,payload:true,depth:true,full:true,pairBuffer:layout == .pair)
        defer {map.close()}
        let latest=try Chassis.scan()
        guard let address=UnsafeRawPointer(bitPattern:UInt(map.address)),try bindings()==bound,
              latest.cards.map(Self.id)==ids,latest.cards.map(\.probe)==pair else {throw invalid}
        let support=try manager.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                    appropriateFor:nil,create:true)
        let epoch=manual ? "" : try Self.inputAttemptSuffix(pair[index])
        let suffix=epoch+(series ? "-S"+String(arm):arm>1 ? "-W"+String(arm):round==1 ? "":"-R"+String(round))
        try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/Input"+suffix),cardID:ids[index])
        let command:UInt64
        if let steps {
            command=UInt64(steps.request)<<32
        } else if manual {
            guard let local=depth.localRequest(round:round,version:Self.version) else {throw invalid}
            command=local
        } else {
            command=depth.prefix|origin.prefix|wait.prefix
        }
        let result=try call(conn,card,manual ? PXIeManualBegin:PXIeInputBegin,count:16,
                            sequence:command|UInt64(request))
        let first=Data(bytes:address,count:PXIeFullBytes)
        let wordCount=steps?.words ?? (manual ? depth.localWords:depth.receiptWords)
        let header=FullAnalogAudit.words(first,0,wordCount)
        guard header.prefix(16).elementsEqual(result),try bindings()==bound,
              first.dropFirst(wordCount*8).allSatisfy({$0==0}),
              manual || (InputDepth(marker:header[0])==depth && InputOrigin(marker:header[0])==origin && InputWait(marker:header[0])?.number==arm && InputWait(marker:header[0])?.holdoff==holdoff && InputWait(marker:header[0])?.series==series && InputWait(marker:header[0])?.deadline==deadline),
              !burst || (header.count==wordCount && BurstLayout(word:header[0])?.depth==depth && header[2]&0xffff_ffff==UInt64(request)),
              !manual || burst || (header.count==depth.localWords && InputDepth(local:header[0])==depth &&
                          header[2]&0xffff_ffff==UInt64(request) &&
                          (depth == .two ? header[10]>>40==round-1:header[10]>>32==UInt64(((1<<depth.rawValue)-1)<<2)))
        else {throw invalid}
        func readAll<S:FullCaptureSource>(_ source:S) throws -> FullAnalogAudit.Summary {
            var receipt=[UInt64]()
            let complete=try FullCaptureFile<S>.write(to:path,source:source,preview:preview,read:{ page in
                let next=manual ? PXIeManualPage:PXIeInputPage
                let ack=try call(conn,card,next,count:16,sequence:UInt64(page))
                let data=Data(bytes:address,count:layout.pageBytes(at:page-1))
                guard FullAnalogAudit.words(data,0,16)==ack else {throw invalid}
                receipt=ack
                return data
            },commit:{
                try map.finishDepth("After fixed-offset record readout")
                guard receipt.count==16,receipt[9]==1,try bindings()==bound else {throw invalid}
                receipt[9]=2
                let finish=manual ? PXIeManualCommit:PXIeInputCommit
                guard receipt[2]==expectedPages else {throw invalid}
                let accepted=try call(conn,card,finish,count:16,sequence:UInt64(expectedPages+1))
                guard accepted==receipt else {throw invalid}
            })
            guard try FullCaptureFile<S>.open(path).report==complete else {throw invalid}
            return complete
        }
        func checkPublished(_ fields:[String:Int]) throws {
            var expected=pair
            expected[index].merge(fields) { _,new in new }
            let completed=try Chassis.scan()
            guard completed.cards.map(Self.id)==ids,completed.cards.map(\.probe)==expected,
                  try bindings()==bound else {throw invalid}
        }
        if burst {
            let source=BurstSource(source:"directDMA",table:tables[index],front:fronts[index],
                                   trim:trims[index],bindings:bound,receipt:header)
            let complete=try readAll(source)
            let report=try BurstReport.decode(result,profile:profile,transfers:complete.physicalReads)
            try checkPublished(report.fields)
            guard source.trigger.key==request,report.fields["InputKey"]==request,try burstCache()==report else {throw invalid}
            return .burst(BurstResult(report:report,recording:complete))
        }
        guard let choice else {
            let source=ManualSource(source:"directDMA",table:tables[index],front:fronts[index],
                                    trim:trims[index],bindings:bound,receipt:header)
            let complete=try change ? readAll(ReturnSource(local:source)):readAll(source)
            let report=try ManualReport.decode(result,profile:profile,transfers:complete.physicalReads)
            try checkPublished(report.fields)
            guard report.round==round,report.depth==depth,(report.change != nil)==change,change || report.position==position,try manualCache()==report else {throw invalid}
            return .local(ManualResult(report:report,recording:complete))
        }
        let report:InputReport
        var summary:FullAnalogAudit.Summary?
        guard let observed=InputWait(marker:header[0]) else {throw invalid}
        if header[0]>>32==observed.tag(origin.marker(depth.expiry)) {
            guard header.dropFirst(16).allSatisfy({ $0==0 }) else {throw invalid}
            try map.finishDepth("After fixed-offset wait")
            report=try InputReport.decode(result,profile:profile,choice:choice,transfers:0)
        } else {
            let source=InputSource(source:"directDMA",table:tables[index],front:fronts[index],
                                   trim:trims[index],bindings:bound,receipt:header)
            guard source.choice==choice else {throw invalid}
            let complete=try readAll(source)
            report=try InputReport.decode(result,profile:profile,choice:choice,transfers:complete.physicalReads)
            summary=complete
        }
        try checkPublished(report.fields)
        guard report.arm==arm,report.holdoff==holdoff,report.series==series,report.deadline==deadline,report.depth==depth,report.origin==origin,report.expired==(summary==nil),try inputCache()==report else {throw invalid}
        return .edges(InputResult(report:report,recording:summary))
    }

    func analogTest(_ test: AnalogTest, confirmation: String? = nil, recordEdge: Bool=false,edgeChoice:FullTriggerChoice?=nil,
                    rangeMV:Int?=nil,bandMHz:Int?=nil,secondPreset:TomicFrontPreset?=nil) throws -> AnalogReport {
        let frontStart=test == .front && confirmation != nil
        guard (!recordEdge || test == .edge), (edgeChoice != nil)==(recordEdge && confirmation != nil),
              rangeMV==nil || frontStart,
              bandMHz==nil || rangeMV != nil,secondPreset==nil || (frontStart && bandMHz != nil),
              let request=TomicFrontPreset(rangeMV:rangeMV ?? 1000,bandMHz:bandMHz ?? 20,second:secondPreset)
        else {throw AnalogCapture.invalid}
        let chassis = try Chassis.scan()
        let card = try target(chassis,cold:false)
        let table = try calibration()
        guard let profile = TomicProfile(table,card:name,registryID:Self.id(card)) else {
            throw ScopeError("Could not match this board's calibration cache")
        }
        if let confirmation {
            try Self.validateTrims(chassis)
            if let edgeChoice {
                guard let preset=TomicFrontPreset(snapshot:card.probe),!preset.split,
                      profile.qualified(preset)?.fullTrigger(edgeChoice) != nil else { throw AnalogCapture.invalid }
            }
            if recordEdge && profile.tdc == nil { throw ScopeError("Invalid board TDC calibration limits. Analog-edge DMA was not started") }
            guard confirmation == Self.id(card), chassis.adcAlignmentOK,
                  let next = AnalogTest.next(chassis.cards.map(\.probe)), next.0 == test, next.1 == name,
                  chassis.cards.allSatisfy({ c in
                      let p = c.probe
                      return DMAMapping.published(p) && DMALink.published(p,wide:true) &&
                          DMAStamp.published(p) && p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                          p["PatternCount"] == 96 && p["PatternFailure"] == 0
                  }) else { throw ScopeError("Read each board's calibration table once. Verify front ends in A then B order before testing edges in A then B order") }
            if test == .edge, port==3 {
                let prior=chassis.cards[0].probe
                if recordEdge {
                    guard AnalogCapture.published(prior), let a=Self(rawValue:"A") else { throw AnalogCapture.invalid }
                    _ = try a.edgeRecording().verified()
                } else if prior["EdgeDMAReady"] != nil { throw AnalogCapture.invalid }
            }
            // Re-validate the peer and the preceding signed evidence before
            // any new physical action. Only cache reads use this branch.
            for peer in Self.allCases {
                let which = try peer.target(chassis,cold:false)
                let previous = peer == self ? table : try peer.calibration()
                guard let p = TomicProfile(previous,card:peer.name,registryID:Self.id(which)) else {
                    throw ScopeError("Dual-board calibration tables do not match their targets")
                }
                for prior in AnalogTest.allCases where prior.qualified(which.probe,index:peer.port-2) {
                    guard try peer.analogTest(prior).verified(against:p) else { throw ScopeError("Prior test evidence is inconsistent") }
                }
            }
            let current = try Chassis.scan()
            guard current.cards.map(\.probe) == chassis.cards.map(\.probe),
                  current.cards.map(\.registryID) == chassis.cards.map(\.registryID)
            else { throw ScopeError("Driver state changed during preparation") }
        }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        guard try query(conn,card).consumed else { throw ScopeError("Driver is not ready") }
        let selector = recordEdge && confirmation != nil ? PXIeEdgeDMABegin : test.selector(start:confirmation != nil)
        let reply = try call(conn,card,selector,count:16,sequence:frontStart ? UInt64(request.field):edgeChoice.map {UInt64($0.key)})
        let words = try readPage(conn,card,test.page,test.byteCount)
        let report = try AnalogReport(test:test,profile:profile,meta:reply,words:words)
        let current = try target(Chassis.scan(),cold:false)
        guard current.registryID == card.registryID,
              report.published.allSatisfy({ current.probe[$0.key] == $0.value }),
              let applied=report.preset,TomicFrontPreset(snapshot:current.probe)==applied,
              !frontStart || request==applied,
              report.shortChoice?.key==current.probe["EdgeChoice"] || test == .front || !report.passed,
              edgeChoice==nil || !report.passed || report.shortChoice==edgeChoice,
              !report.passed || report.verified(against:profile)
        else { throw ScopeError("Analog test report, raw words, state or calibration coefficients disagree") }
        return report
    }

    /// Disconnected diagnostic only. No acquisition parameters or seek
    /// addresses are accepted. Map and release the read-only CPU page before
    /// arming, then keep one connection throughout both slot readouts.
    func fullEdge(ids:[String],folder:URL,trigger:FullTriggerChoice,round:Int,preview:FullReadMonitor?=nil) throws -> FullAnalogAudit.Summary {
        let initial=try Chassis.scan()
        let card=try target(initial,cold:false)
        let index=port-2
        let path=folder.appendingPathComponent(name+".pxfast")
        let manager=FileManager.default
        let invalid=FullAnalogSource.invalid
        guard ids==initial.cards.map(Self.id),Self.allCases.count==2,
              initial.adcAlignmentOK, (0...1).contains(index), ids[index]==Self.id(card),
              FullAnalogTrial.nextRound(initial.cards.map(\.probe),card:name)==round,
              initial.cards.allSatisfy({ c in
                  let p=c.probe
                  return DMAMapping.published(p) && DMALink.published(p,wide:true) && DMAStamp.published(p) &&
                         p["PatternMatched"]==1 && p["PatternCount"]==96 && p["PatternRestored"]==1 &&
                         p["PatternFailure"]==0
              }),folder.isFileURL, !manager.fileExists(atPath:path.path),
              try folder.resourceValues(forKeys:[.isDirectoryKey]).isDirectory==true,
              let capacity=try folder.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              capacity>=FullAnalogFile.size+8*1024*1024 else { throw invalid }
        func bindings() throws -> [String] {
            try initial.cards.map { "0x"+String(try Chassis.driverBinding($0.registryID),radix:16) }
        }
        let tokens=try bindings()
        guard Set(tokens).count==2,!tokens.contains("0x0") else { throw invalid }
        try Self.validateTrims(initial)
        var tables=[CalibrationReport](), fronts=[AnalogReport](), trims=[TomicTrimReport?]()
        for (i,id) in ids.enumerated() {
            guard let role=Self(rawValue:i==0 ? "A":"B") else { throw invalid }
            let table=try role.calibration(), front=try role.analogTest(.front)
            guard let profile=TomicProfile(table,card:role.name,registryID:id),
                  let bounds=profile.tdc, bounds.lowerBound>=60,bounds.upperBound<=200,
                  front.test == .front, front.verified(against:profile) else { throw invalid }
            tables.append(table)
            fronts.append(front)
            trims.append(initial.cards[i].probe["TrimReady"]==1 ? try role.adcTrim() : nil)
        }
        if index==1 {
            let first=try FullAnalogFile.open(folder.appendingPathComponent("A.pxfast"))
            guard first.source.source=="directDMA",first.source.card=="A",first.source.bindings==tokens,
                  first.source.table==tables[0],first.source.front==fronts[0],first.source.trim==trims[0],
                  first.source.round?.number==round,
                  first.records.last?.reference==FullAnalogTrial.last(initial.cards[0].probe),
                  first.report.physicalReads==initial.cards[0].probe["FastTransfers"],
                  first.source.trigger.key==initial.cards[0].probe["FastChoice"] else { throw invalid }
        }
        guard let profile=TomicProfile(tables[index],card:name,registryID:ids[index])?.qualified(fronts[index].preset),
              profile.fullTrigger(trigger) != nil,
              FullAnalogAudit.size==PXIeFullBytes, FullAnalogAudit.pages==PXIeFullBatches else { throw invalid }
        let conn=try connection(card)
        defer { IOServiceClose(conn) }
        guard try query(conn,card).consumed else { throw invalid }
        let test=try RingMapping(conn,payload:true,depth:true,full:true)
        try test.finishDepth("Before full-rate analog trigger")
        let map=try RingMapping(conn,payload:true,depth:true,full:true)
        defer { map.close() }
        let latest=try Chassis.scan()
        guard let addr=UnsafeRawPointer(bitPattern:UInt(map.address)),
              latest.cards.map(Self.id)==ids, latest.cards.map(\.probe)==initial.cards.map(\.probe),
              try bindings()==tokens else { throw invalid }
        let support=try manager.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        let prior=FullAnalogTrial.last(initial.cards[index].probe) ?? 0
        guard (round==1)==(prior==0) else { throw invalid }
        let directory=round==1 ? "PXIeHost/FullEdge":"PXIeHost/FullEdge/Round-"+String(round)
        try Self.reserveBinding(directory:support.appendingPathComponent(directory),cardID:ids[index])
        let token=UInt64(round-1)<<16 | UInt64(trigger.key)
        let start=try call(conn,card,PXIeFullBegin,count:16,sequence:token)
        let buffer=Data(bytes:addr,count:PXIeFullInitial*8)
        let words=FullAnalogAudit.words(buffer,0,PXIeFullInitial)
        guard start==Array(words[..<16]) else { throw invalid }
        let edge=try AnalogReport(test:.edge,profile:profile,meta:start,words:Array(words[16..<(16+PXIeEdgeTraceWords)]))
        guard edge.fullChoice==trigger,edge.rangeMV==fronts[index].rangeMV,
              let cycle=FullRound(words:Array(words.suffix(3))),
              cycle.number==round,cycle.previousReference==prior else { throw invalid }
        let source=FullAnalogSource(source:"directDMA",table:tables[index],front:fronts[index],edge:edge,
                                    events:Array(words[(16+PXIeEdgeTraceWords)..<(words.count-3)]),
                                    bindings:tokens,trim:trims[index],round:cycle)
        var receipt=[UInt64]()
        let summary=try FullAnalogFile.write(to:path,source:source,preview:preview,read:{ page in
            let ack=try call(conn,card,PXIeFullPage,count:16,sequence:UInt64(page))
            let data=Data(bytes:addr,count:PXIeFullBytes)
            guard FullAnalogAudit.words(data,0,16)==ack else { throw invalid }
            receipt=ack
            return data
        },commit:{
            try map.finishDepth("After full-rate analog readout")
            guard receipt.count==16,receipt[9]==1,try bindings()==tokens else { throw invalid }
            receipt[9]=2
            let result=try call(conn,card,PXIeFullCommit,count:16,sequence:UInt64(PXIeFullBatches+1))
            guard result==receipt else { throw invalid }
        })
        var expected=initial.cards.map(\.probe)
        guard summary.triggerChoice==trigger.key,
              let last=try source.records().last?.reference else { throw invalid }
        expected[index].merge(FullAnalogTrial.fields(index,transfers:summary.physicalReads,choice:trigger,
                                                      round:round,last:last)) { _,new in new }
        let completed=try Chassis.scan()
        guard completed.cards.map(Self.id)==ids, completed.cards.map(\.probe)==expected,
              try bindings()==tokens,try FullAnalogFile.open(path).report==summary else { throw invalid }
        return summary
    }

    /// Only the one-shot command can pass an ID. Every follow-up query
    /// goes through the read-only driver cache, including after a fault.
    func edgeRecording(confirmation: String? = nil,trigger:FullTriggerChoice?=nil) throws -> AnalogCapture {
        guard trigger==nil || confirmation != nil else {throw AnalogCapture.invalid}
        let table = try calibration()
        let front = try analogTest(.front)
        guard let p=TomicProfile(table,card:name,registryID:front.registryID),front.verified(against:p)
        else { throw AnalogCapture.invalid }
        let before=try target(Chassis.scan(),cold:false)
        let trim=before.probe["TrimReady"]==1 ? try adcTrim() : nil
        let edge = try analogTest(.edge,confirmation:confirmation,recordEdge:true,
                                  edgeChoice:confirmation==nil ? nil:(trigger ?? .standard(name)))
        let card = try target(Chassis.scan(),cold:false)
        guard Self.id(card)==p.registryID, let n=card.probe["EdgeWaveAttempts"], (0...2).contains(n)
        else { throw AnalogCapture.invalid }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        var events=[UInt64]()
        var waves=[AnalogCapture.Packet]()
        for key in [PXIeEdgeEventLink,PXIeEdgeEventDetails,PXIeEdgeEventTrace] {
            events += try call(conn,card,key,count:16)
        }
        for i in 0..<n {
            let base = PXIeEdgeWaveBank + i*PXIeWaveSelectorStride
            let link = try call(conn,card,base+PXIeWaveQuery,count:16)
            let details = try call(conn,card,base+PXIeWaveDetails,count:16)
            var payload=Data()
            if (details[0]>>32)&255 == 1 {
                for key in PXIeWaveFirst...PXIeWaveLast {
                    let page = try call(conn,card,key+base,count:PXIeWaveScalars)
                    page.withUnsafeBytes { payload.append(contentsOf:$0) }
                }
            }
            waves.append(.init(link:link,details:details,payload:payload,sha256:CalibrationReport.digest(payload)))
        }
        let capture=AnalogCapture(format:AnalogCapture.marker,source:"driverCache",table:table,front:front,edge:edge,events:events,waves:waves,trim:trim)
        let current=try target(Chassis.scan(),cold:false)
        guard current.registryID==card.registryID, current.probe==card.probe,
              (trim != nil)==(card.probe["TrimReady"]==1),
              (card.probe["EdgeDMAReady"]==0 || AnalogCapture.published(card.probe))
        else { throw AnalogCapture.invalid }
        return capture
    }

    func calibration(confirmation: String? = nil) throws -> CalibrationReport {
        try readCalibration(confirmation:confirmation,includeHistory:false).0
    }

    func calibrationHistory() throws -> CalibrationHistory {
        guard let result = try readCalibration(confirmation:nil,includeHistory:true).1
        else { throw CalibrationHistory.invalid }
        return result
    }

    private func calibrationReport(_ conn:io_connect_t,_ card:Endpoint,start:Bool) throws -> CalibrationReport {
        let key=start ? PXIeCalibrationStart:PXIeCalibrationQuery
        let reply=try call(conn,card,key,count:PXIeCalibrationScalars)
        return try CalibrationReport(card:name,entry:card.registryID,meta:reply) {
            try readPage(conn,card,$0,$1)
        }
    }

    private func readCalibration(confirmation:String?,includeHistory:Bool) throws -> (CalibrationReport,CalibrationHistory?) {
        // The summary has no start path. Read both replies on one connection.
        guard !includeHistory || confirmation == nil else { throw CalibrationHistory.invalid }
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold:false)
        if let confirmation {
            guard confirmation == Self.id(card), qualified(chassis,card),
                  operationScope(chassis,card).allSatisfy({ c in
                      let p = c.probe
                      return DMAMapping.published(p) && DMALink.published(p,wide:true) &&
                          DMAStamp.published(p) && p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                          p["PatternFailure"] == 0 && p["PatternCount"] == 96 && p["Recheck"] == 2 &&
                          p["RecheckRestored"] == 1 && p["PreviewFailure"] == nil &&
                          p["ResponseFailure"] == nil && p["RecordFailure"] == nil &&
                          p["CrossFailure"] == nil && p["StreamFailure"] == nil
                  }), card.probe["CalFailure"] == nil,
                  moduleBound || (chassis.cards[1].probe["CalFailure"] == nil &&
                    (name == "A" || chassis.cards[0].probe["CalReady"] == 1))
            else { throw ScopeError("Calibration read requires both boards prepared and inputs disconnected. Read each board once, A then B") }
            if !moduleBound && name == "B" {
                guard let peer = Self(rawValue:"A"), try peer.calibration().verified else { throw ScopeError("Board A calibration cache verification failed") }
            }
        }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        guard try query(conn,card).consumed else { throw ScopeError("Driver is not ready") }
        let r = try calibrationReport(conn,card,start:confirmation != nil)
        var history: CalibrationHistory?
        if includeHistory {
            guard r.verified, r.published.allSatisfy({card.probe[$0.key] == $0.value})
            else { throw CalibrationHistory.invalid }
            let words = try call(conn,card,PXIeCalibrationHistory,count:PXIeCalibrationHistoryScalars)
            history = try CalibrationHistory(r,words:words)
        }
        let current = try target(Chassis.scan(), cold:false)
        guard current.registryID == card.registryID, r.published.allSatisfy({current.probe[$0.key] == $0.value}),
              !includeHistory || card.probe == current.probe
        else { throw ScopeError("Calibration report disagrees with driver state") }
        return (r,history)
    }
    func stamp(confirmation: String? = nil) throws -> DMAStamp {
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold: false)
        try SD200Diagnostics.requireEarly(card.probe)
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        if let confirmation {
            guard confirmation == Self.id(card), qualified(chassis,card),
                  card.probe["StampFailure"] == nil,
                  operationScope(chassis,card).allSatisfy({ c in
                      let p = c.probe
                      return DMAMapping.published(p) && DMALink.published(p,wide:true) &&
                          p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                          p["PatternFailure"] == 0 && p["PatternCount"] == 96 &&
                          p["ADCIdentifier"] == 0x41c && p["AlignCycles"] == 100 &&
                          p["AlignADC"] == 0x8e0 && p["Recheck",default:0] >= 2 &&
                          p["RecheckRestored"] == 1 && p["PreviewFailure"] == nil &&
                          p["ResponseFailure"] == nil && (p["StampFailure"] == nil || DMAStamp.published(p))
                  }), moduleBound || name == "A" || DMAStamp.published(chassis.cards[0].probe)
            else { throw ScopeError("Complete both descriptor chain checks on both boards before testing timestamps. Keep inputs disconnected and test each board once, A then B") }
            let fetched = try DMALink(card:name,id:Self.id(card),
                values:call(conn,card,PXIeLinkQuery,count:PXIeLinkScalars),wide:true)
            guard fetched.verified else { throw ScopeError("Descriptor fetch evidence is unverified for this board") }
            let support = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                      appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/Stamp"),cardID:Self.id(card))
        }
        let v = try call(conn,card,confirmation == nil ? PXIeStampQuery : PXIeStampStart,count:PXIeLinkScalars)
        let details = try call(conn,card,PXIeStampDetails,count:PXIeStampScalars)
        let trace = try call(conn,card,PXIeStampTrace,count:PXIeStampScalars)
        return try DMAStamp(card:name,id:Self.id(card),link:v,details:details,trace:trace)
    }
    #endif
    func link(confirmation: String? = nil) throws -> DMALink {
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold: false)
        try SD200Diagnostics.requireEarly(card.probe)
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        if let confirmation {
            guard confirmation == Self.id(card), qualified(chassis,card), card.probe["LinkFailure"] == nil,
                  operationScope(chassis,card).allSatisfy({ c in
                      let p = c.probe
                      return DMAMapping.published(p) && p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                          p["PatternFailure"] == 0 && p["PatternCount"] == 96 &&
                          p["ADCIdentifier"] == 0x41c && p["AlignCycles"] == 100 &&
                          p["AlignADC"] == 0x8e0 && p["Recheck", default: 0] >= 2 &&
                          p["RecheckRestored"] == 1 && p["PreviewFailure"] == nil &&
                          p["ResponseFailure"] == nil && (p["LinkFailure"] == nil || DMALink.published(p, wide: Self.version >= 17))
                  }), moduleBound || name == "A" || DMALink.published(chassis.cards[0].probe, wide: Self.version >= 17)
            else { throw ScopeError("Verify the pattern, recheck and DMA mapping on both boards first. Keep inputs disconnected and test each board once, A then B") }
            let map = try DMAMapping(card: name, id: Self.id(card),
                                     values: call(conn, card, PXIeMapQuery, count: PXIeMapScalars))
            guard map.verified, map.directionFlags == [1,2,1,2], map.segments == [1,1],
                  !map.requires64Bit.contains(true), map.registers["0xA4"] == "0x19990010",
                  map.registers["0x24800"] == "0x00040402", ["0x00000402","0x00040402"].contains(map.registers["0x26800"] ?? "")
            else { throw ScopeError("Measured mapping or stream state does not meet the restricted descriptor fetch conditions") }
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            try Self.reserveBinding(directory: support.appendingPathComponent("PXIeHost/Link"), cardID: Self.id(card))
        }
        let v = try call(conn, card, confirmation == nil ? PXIeLinkQuery : PXIeLinkStart, count: PXIeLinkScalars)
        return try DMALink(card: name, id: Self.id(card), values: v, wide: Self.version >= 17)
    }
    #endif
    func mapping(confirmation: String? = nil) throws -> DMAMapping {
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold: false)
        try SD200Diagnostics.requireEarly(card.probe)
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        if let confirmation {
            guard confirmation == Self.id(card), qualified(chassis,card), card.probe["MapFailure"] == nil,
                  operationScope(chassis,card).allSatisfy({ c in
                      let p = c.probe
                      return p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                          p["PatternFailure"] == 0 && p["PatternCount"] == 96 &&
                          p["ADCIdentifier"] == 0x41c && p["AlignCycles"] == 100 &&
                          p["AlignADC"] == 0x8e0 && p["Recheck", default: 0] >= 2 &&
                          p["RecheckRestored"] == 1 && p["PreviewFailure"] == nil &&
                          (p["ResponseFailure"] == nil || OffsetResponse.published(p)) &&
                          (p["MapFailure"] == nil || DMAMapping.published(p))
                  }), moduleBound || name == "A" || DMAMapping.published(chassis.cards[0].probe)
            else { throw ScopeError("Verify both internal patterns and rechecks before testing mapping. Keep inputs disconnected and test each board once, A then B") }
            let pattern = try fifo(conn, card, normal: false, capture: false)
            guard pattern.verified, Set(pattern.codes) == [341, 1023] else { throw ScopeError("Invalid ADC pattern") }
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            try Self.reserveBinding(directory: support.appendingPathComponent("PXIeHost/Map"), cardID: Self.id(card))
        }
        let values = try call(conn, card, confirmation == nil ? PXIeMapQuery : PXIeMapStart, count: PXIeMapScalars)
        return try DMAMapping(card: name, id: Self.id(card), values: values)
    }
    #endif

    func canCapture(_ chassis: Chassis, fromPanel: Bool = false) -> Bool {
        guard let card = try? target(chassis, cold: false), chassis.adcAlignmentOK,
              (0..<PXIeFifoLimit).contains(card.probe["PreviewSequence", default: 0]) else { return false }
        return chassis.cards.allSatisfy { other in
            let p = other.probe
            guard p["ADCIdentifier"] == 0x41c, p["AlignCycles"] == 100,
                  p["PatternMatched"] == 1, p["PatternRestored"] == 1, p["PatternCount"] == 96,
                  p["PatternFailure"] == 0, p["Recheck", default: 0] >= 2,
                  p["RecheckRestored"] == 1, p["PreviewFailure", default: 0] == 0 else { return false }
            #if PXIE_RESPONSE
            guard OffsetResponse.published(p) else { return false }
            #endif
            if let n = p["PreviewSequence"] {
                return (1...PXIeFifoLimit).contains(n) && p["PreviewReady"] == 1 &&
                       p["PreviewRestored"] == 1 && p["PreviewCount"] == 96 && p["PreviewFailure"] == 0
            }
            return !fromPanel && p["PreviewFailure"] == nil && (name == "A" || other.port == port)
        }
    }

    func single(_ confirmation: String) throws -> FifoSnapshot {
        let chassis = try Chassis.scan()
        let card = try target(chassis, cold: false)
        guard confirmation == Self.id(card), canCapture(chassis) else {
            throw ScopeError("Verify both patterns, ensure the last record is valid and stay within the frame limit. Verify A first on the initial run")
        }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        let pattern = try fifo(conn, card, normal: false, capture: false)
        guard pattern.verified, Set(pattern.codes) == [341, 1023] else {
            throw ScopeError("Internal pattern mismatch")
        }
        return try fifo(conn, card, normal: true, capture: true)
    }
    #endif

    static func reserveBinding(directory:URL,cardID:String) throws {
        #if PXIE_DMA_STAMP
        let tokens=try cardID.split(separator:"-",omittingEmptySubsequences:false).map { text -> String in
            guard text.hasPrefix("0x"),let id=UInt64(text.dropFirst(2),radix:16),
                  text=="0x"+String(id,radix:16) else {throw ScopeError("Incorrect registry ID")}
            return String(try Chassis.driverBinding(id),radix:16)
        }
        let scoped=cardID+"-binding-"+tokens.joined(separator:"-")
        try reserve(directory:directory,cardID:scoped)
        #else
        try reserve(directory:directory,cardID:cardID)
        #endif
    }

    static func reserve(directory: URL, cardID: String) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let marker = directory.appendingPathComponent("topaz-v\(version)-\(cardID).attempt")
        do {
            try Data(Date().description.utf8).write(to: marker, options: .withoutOverwriting)
        } catch {
            throw ScopeError("A prior attempt exists or the one-time marker could not be created. Stopped. \(marker.path)")
        }
    }

    func configureOnce(_ confirmation: String) throws -> TopazResult {
        let chassis = try Chassis.scan()
        let card = try target(chassis)
        #if PXIE_FIFO
        if !moduleBound && name == "B" {
            guard chassis.startupByCard["A"]?.adcAligned == true,
                  chassis.cards.first?.probe["PatternMatched"] == 1,
                  chassis.cards.first?.probe["PatternRestored"] == 1 else {
                throw ScopeError("Board A must pass the internal pattern test before configuring board B")
            }
        }
        #endif
        guard confirmation == Self.id(card) else { throw ScopeError("Explicitly specify the current registry ID for board \(name)") }
        let conn = try connection(card)
        defer { IOServiceClose(conn) }
        guard try !query(conn, card).consumed else { throw ScopeError("This binding has already been configured") }
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        try Self.reserveBinding(directory: support.appendingPathComponent("PXIeHost"), cardID: Self.id(card))
        return try TopazResult(self, card, call(conn, card, PXIeTopazConfigure, count: PXIeTopazCount))
    }
}
#endif

#if PXIE_TOPAZ_CLIENT && PXIE_SURVEY
struct BoardSurvey: Encodable {
    let card: String
    let registryID: String
    let verified: Bool
    let pciRestored: Bool
    let spiRestored: Bool
    let failure: String?
    let tableError: String?
    let bytesRead: Int
    let directoryNodes: Int
    let checksum: String?
    let registers: [String: String]
    let fields: [String: Int]
    let currentHWVersion: Int?
    let oldestCompatibleHWVersion: Int?
    let bank0MiB: Int?
    let bank1MiB: Int?
    let acquisitionSupported = false

    init(_ role: TopazClient, _ endpoint: Endpoint, _ output: [UInt64]) throws {
        guard output.count == PXIeSurveyCount, endpoint.port == role.port,
              output[PXIeSurveyStatus...PXIeSurveyPLL].allSatisfy({ $0 <= UInt32.max }) else {
            throw ScopeError("Invalid capability table report target or length")
        }
        let problems = ["none", "busy", "decode", "identity", "fpga", "unavailable",
                        "geometry", "mode", "setup", "table", "restoreSPI", "restorePCI"]
        let tableProblems = ["none", "io", "bounds", "selection", "directory", "loop", "depth",
                             "missing", "size", "version", "duplicate", "checksum", "incomplete"]
        let result = output[PXIeSurveyResult], valid = output[PXIeSurveyValid]
        let code = Int(result & 255), tableCode = Int((result >> 8) & 255)
        bytesRead = Int(result >> 24)
        directoryNodes = Int(valid >> 48)
        guard code < problems.count, tableCode < tableProblems.count,
              result & 0xfc0000 == 0, valid & 0x0000fffff0000000 == 0,
              bytesRead <= 216, directoryNodes <= 16 else {
            throw ScopeError("Invalid capability table report count or state")
        }
        failure = code == 0 ? nil : problems[code]
        tableError = tableCode == 0 ? nil : tableProblems[tableCode]
        pciRestored = result & 0x10000 != 0
        spiRestored = result & 0x20000 != 0
        card = role.name
        registryID = TopazClient.id(endpoint)
        let names = ["0x448", "0x20000", "0xc0", "0xe0", "0x100", "0x584", "0x58c",
                     "0x20010", "0x20100", "0x20e08", "0x20e14"]
        registers = Dictionary(uniqueKeysWithValues: zip(names, output[PXIeSurveyStatus...PXIeSurveyPLL])
            .map { ($0.0, String(format: "0x%08llX", $0.1)) })
        let tags = [1, 0x100, 0x101, 0x104, 0x105, 0x106, 0x107, 0x108, 0x109, 0x10a, 0x10e, 0x10f]
        var values: [Int: Int] = [:]
        for (i, tag) in tags.enumerated() {
            let slot = output[PXIeSurveyVersions + i / 4] >> (16 * (i % 4)) & 0xffff
            if valid & (1 << (16 + i)) != 0 {
                values[tag] = Int(slot)
            } else if slot != 0 {
                throw ScopeError("Capability table returned unmarked fields")
            }
        }
        let accepted = code == 0 && tableCode == 0 && spiRestored && pciRestored
        guard accepted || (values.isEmpty && valid & 0xffff == 0) else {
            throw ScopeError("Capability table contains valid fields without complete verification")
        }
        if accepted {
            let body = bytesRead - (12 + 4 * directoryNodes + 4 + 4)
            guard output[PXIeSurveyStatus] & 0x20 != 0,
                  output[PXIeSurveyOhio] == UInt64(PXIeTopazSignature),
                  !output[PXIeSurveyStatus...PXIeSurveyPLL].contains(UInt64(UInt32.max)),
                  output[PXIeSurveyWindow] == 0x508c, output[PXIeSurveyPage] == 0,
                  output[PXIeSurveyRouting] == 0x20091, output[PXIeSurveySPI] == 0x80100808,
                  output[PXIeSurveyCommand] == 0x30006,
                  directoryNodes > 0, (8...132).contains(body), body % 4 == 0,
                  values.count <= body / 4 - 1, values[1] != nil else {
                throw ScopeError("Capability table disagrees with FPGA state or byte count")
            }
        }
        verified = accepted
        checksum = accepted ? String(format: "0x%04llX", valid & 0xffff) : nil
        fields = Dictionary(uniqueKeysWithValues: values.map { ("0x" + String($0.key, radix: 16), $0.value) })
        currentHWVersion = values[0x100].map { $0 & 0xff }
        oldestCompatibleHWVersion = values[0x101]
        bank0MiB = values[0x106]
        bank1MiB = values[0x107]
    }
}
#endif

#if PXIE_TOPAZ_CLIENT && PXIE_TOMIC
struct TomicReport: Encodable {
    let card: String
    let registryID: String
    let operation: String
    let stage: String
    let failure: String?
    let pciRestored: Bool
    let writes: Int
    let frames: Int
    let polls: Int
    let elapsedUS: Int
    let cycles: Int
    let registers: [String: String]
    private(set) var verified: Bool
    private(set) var pattern: FifoSnapshot?
    let acquisitionSupported = false

    private(set) var patternReadError: String?

    mutating func includePattern(_ data: FifoSnapshot?, readError: String? = nil) {
        pattern = data
        patternReadError = readError
        verified = verified && data?.verified == true && data?.patternMatched == true &&
            data?.card == card && data?.registryID == registryID
    }

    init(_ role: TopazClient, _ endpoint: Endpoint, _ data: [UInt64], align: Bool) throws {
        let stages = ["initial", "identify", "reference", "pll", "assertReset", "releaseReset",
                      "timing", "channel0", "channel1", "channel2", "adc", "memory", "trigger",
                      "finish", "complete", "lock", "adcReady", "adcIdentity", "testPattern",
                      "pulses", "deskew", "normal", "aligned"]
        let problems = ["none", "incompatible", "busy", "decode", "identity", "image",
                        "initialState", "badRead", "serial", "reset", "memory", "timeout",
                        "inconsistent", "restore", "unlock", "adcNotReady", "unknownADC",
                        "adcHandshake", "deskew", "flags"]
        guard data.count == PXIeTomicCount, role.port == endpoint.port,
              data.dropLast().allSatisfy({ $0 <= UInt32.max }) else {
            throw ScopeError("Invalid startup report target or length")
        }
        func val(_ i: Int) -> Int { Int(data[i] & 0xffffffff) }
        let result = val(PXIeTomicResult), index = result & 255, code = result >> 8 & 255
        guard result >> 17 == (align ? 1 : 0), index < stages.count, code < problems.count,
              index <= 1 || (align ? index >= 15 : index <= 14) else {
            throw ScopeError("Startup report phase or error code is out of range")
        }
        card = role.name
        registryID = TopazClient.id(endpoint)
        operation = align ? "align" : "startup"
        stage = stages[index]
        failure = code == 0 ? nil : problems[code]
        pciRestored = result & 0x10000 != 0
        writes = val(PXIeTomicWrites)
        frames = val(PXIeTomicFrames)
        polls = val(PXIeTomicPolls)
        elapsedUS = val(PXIeTomicElapsedUS)
        cycles = Int(data[PXIeTomicSerialCycles] >> 32)
        let startupCount = TopazClient.version>=68 ? 76 : 75
        guard writes <= (align ? 2001 + TopazClient.alignFixed : startupCount), frames <= (align ? TopazClient.alignFrames : 27),
              cycles <= (align ? 1000 : 0), polls <= 200001 else {
            throw ScopeError("Invalid startup report count")
        }
        let names = ["lastOffset", "lastValue", "0x21030", "0x20100", "0x20e08", "0x20e14",
                     align ? "lock1" : "assert", align ? "lock2" : "release",
                     align ? "adcID" : "0x20e00", align ? "0x20108" : "0x20e04", "0x20e58"]
        let values = [PXIeTomicOffset, PXIeTomicLast] + Array(PXIeTomicMemory...PXIeTomicSerialCycles)
        registers = Dictionary(uniqueKeysWithValues: zip(names,values).compactMap { name, i in
            val(i) == 0xffffffff ? nil : (name, String(format: "0x%08X", val(i)))
        })
        let first = val(PXIeTomicFirst), second = val(PXIeTomicSecond)
        let common = code == 0 && pciRestored && registers.count == names.count &&
            val(PXIeTomicMemory) & 3 == 3 && val(PXIeTomicPLL) & 4 == 0 &&
            val(PXIeTomicSerialCycles) & 1 == 1 && val(PXIeTomicLast) != 0xffffffff
        if align {
            let id = val(PXIeTomicControlOrID)
            let consistent = (id == 0x418 && cycles == 1000) || (id == 0x41c && cycles == 100)
            verified = common && index == 22 && consistent && frames == TopazClient.alignFrames &&
                (0...1).contains(writes - cycles * 2 - TopazClient.alignFixed) && (first | second | val(PXIeTomicPLL)) & 12 == 0 &&
                val(PXIeTomicClock) & 0x80000000 != 0 && val(PXIeTomicADC) & 0x10018 == 0
        } else {
            verified = common && index == 14 && writes == startupCount && frames == 27 &&
                first & 4 == 4 && second & 4 == 0 && val(PXIeTomicControlOrID) == (TopazClient.version>=68 ? 0x10df : 255) &&
                val(PXIeTomicRoutingOrDeskew) == 0x10211
        }
    }
}
#endif

#if PXIE_TOPAZ_CLIENT && PXIE_DMA_STAMP && PXIE_TOPAZ_A && PXIE_TOPAZ_B
private final class ReceiverResult: @unchecked Sendable {
    private let lock=NSLock()
    private var value:Result<ReferenceBurst,Error>?
    func finish(_ result:Result<ReferenceBurst,Error>) {
        lock.lock();defer {lock.unlock()}
        value=result
    }
    func read() -> Result<ReferenceBurst,Error>? {
        lock.lock();defer {lock.unlock()}
        return value
    }
}

extension TopazClient {
    /// Both boards write from PXI_Clk10. Traffic is granted one complete
    /// window at a time. Both front ends must qualify before either reservation.
    static func pairedStream(ids:[String],folder:URL,stop:StreamStop,conditioned:Bool=false,
                             seconds:Int=DuoRecording.seconds,positions:DuoPositions = .zero,sharedStart:Bool=false,gateKey:Int?=nil,
                             pass:Int=1,previous:DuoRecording?=nil,memory:StreamMemory?=nil,
                             previewScale:(([StreamPreviewScale])->Void)?=nil,
                             preview:@escaping @Sendable (ScopeUpdate)->Void={_ in}) throws -> DuoOutcome {
        #if os(macOS)
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                          reason:"PXIe-5160 dual-board continuous capture and alternating readout")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        #endif
        let roles:[Self]=[.a,.b],initial=try Chassis.scan()
        let cards=try roles.map {try $0.target(initial,cold:false)}
        let invalid=DuoRecording.invalid
        let fm=FileManager.default
        guard let method=RingReport.duoSelector(seconds,version:Self.version,sharedStart:sharedStart,gateKey:gateKey) else {throw invalid}
        let space=RingWriter.requiredSpace(seconds:seconds,both:true)
        guard !stop.requested, ids==cards.map(Self.id),Set(ids).count==2,
              initial.adcAlignmentOK,initial.cards==cards,
              pass==1 ? previous==nil && DuoRecording.mayArm(cards.map(\.probe),conditioned:conditioned) :
                previous != nil && method==PXIeRingDuoTwenty && seconds==20 && conditioned &&
                !sharedStart && gateKey==nil && positions == .zero && DuoRecording.nextIndependent(cards.map(\.probe))==pass,
              roles.allSatisfy({initial.startupByCard[$0.name]?.referenceSource=="PXI_Clk10"}),
              cards.allSatisfy({DMAMapping.published($0.probe) && DMALink.published($0.probe,wide:true)
                    && DMAStamp.published($0.probe)}) else {throw invalid}
        try StreamMemory.require(RingWriter.requiredMemory(seconds:seconds,both:true))
        if let memory {
            guard memory.folder==folder,memory.empty else {throw invalid}
        } else {
            guard folder.isFileURL,try folder.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey]).isDirectory==true,
                  try folder.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink != true,
                  try fm.contentsOfDirectory(atPath:folder.path).isEmpty,
                  let capacity=try folder.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
                  capacity>=space else {throw invalid}
        }
        try initial.verifyTriggerTopology()
        func bindings() throws -> [UInt64] {try cards.map {try Chassis.driverBinding($0.registryID)}}
        let tokens=try bindings()
        guard Set(tokens).count==2,!tokens.contains(0) else {throw invalid}
        let prior=try previous?.predecessor(for:pass,ids:ids,bindings:tokens,boards:cards.map(\.probe))
        let plans=try conditioned ? StreamFrontPlan.read(initial):[]
        var gateTags=[UInt32]()
        var gatePositions=[0,0]
        if let gateKey {
            guard conditioned,plans.count==2,
                  let tags=JointGate.streamTags(cards.map(\.probe),key:gateKey,positions:positions) else {throw invalid}
            gatePositions=try plans.indices.map {try plans[$0].checkedKey(positions[$0])>>16}
            guard try plans[0].qualified().sharedPlan(gateKey,held:gatePositions[0]) != nil else {throw invalid}
            gateTags=tags
        }
        let profile=UInt64(PXIeDuoProfileBits(UInt32(method)))<<32
        let sequences:[UInt64]
        if conditioned {
            // Trim seals the stamp selector. The two preparation reports and
            // each locked service still have to confirm the original stamp.
            guard plans.map(\.binding)==tokens,plans.map({$0.table.registryID})==ids,
                  positions.valid(cards.map(\.probe),version:Self.version) else {throw invalid}
            sequences=try plans.indices.map { i in
                let key=try plans[i].checkedKey(positions[i])
                let sequence=UInt64(pass | (PXIeRingAfterFront << PXIeRingSourceShift)) | ((UInt64(key)>>16)<<16)
                if let prior {
                    guard key==1000,gateTags.isEmpty,profile==0,
                          try plans[i].receipt(cards[i].probe,position:.zero)==previous?.index.fronts?[i] else {throw invalid}
                    return sequence | (UInt64(prior.stops[i])<<32)
                }
                guard gateTags.isEmpty || (gatePositions[i]==key>>16 &&
                    PXIeDuoGatePreset(UInt64(gateTags[i]),UInt64(PXIeStampAPI))==key&65535) else {throw invalid}
                let gate=gateTags.isEmpty ? 0:PXIeDuoGateRequest(UInt64(gateTags[i]))
                return sequence | profile | (UInt64(gate)<<32)
            }
        } else {
            guard positions == .zero,try Self.a.stamp().verified,try Self.b.stamp().verified else {throw invalid}
            sequences=[1|profile,1|profile]
        }
        if conditioned,method != PXIeRingDuoStepTwenty,let previewScale {
            let values=plans.indices.compactMap { i in
                StreamPreviewScale(plans[i],positions[i],card:roles[i].name,registryID:ids[i],binding:tokens[i])
            }
            if values.count==2 {previewScale(values)}
        }
        let left=try Self.a.connection(cards[0])
        defer {IOServiceClose(left)}
        let right=try Self.b.connection(cards[1])
        defer {IOServiceClose(right)}
        guard left != right else {throw invalid}
        let conn=[left,right]
        func save<T:Encodable>(_ value:T,_ stem:String) throws {
            let bytes=try DuoRecording.bytes(value)
            if let memory {try memory.put(bytes,stem+".json")}
            else {try bytes.write(to:folder.appendingPathComponent(stem+".json"),options:.withoutOverwriting)}
        }
        func verify(_ reports:[RingReport]?,closed:Int=0) throws -> Chassis {
            let now=try Chassis.scan()
            guard now.cards.map(Self.id)==ids,now.controllers==initial.controllers,now.adcAlignmentOK,
                  try bindings()==tokens else {throw invalid}
            try now.verifyTriggerTopology()
            for i in 0...1 {
                let p=now.cards[i].probe
                if let reports {
                    let r=reports[i]
                    let base:([String:Int])->[String:Int]={$0.filter{!$0.key.hasPrefix("Stream") && !$0.key.hasPrefix("Ring")}}
                    guard base(p)==base(cards[i].probe),r.round==pass,r.previousStop==(prior?.stops[i] ?? 0),
                          r.probeVersion==Self.version,r.card==roles[i].name,r.registryID==ids[i],
                          r.pairedArm != nil,r.seconds==seconds,r.sharedStart?.edgeKey==gateKey,
                          (r.sharedStart != nil)==sharedStart,try r.front==(conditioned ? plans[i].receipt(p,position:positions[i]):nil),
                          r.checkRegistry(p,closed:i<closed) else {throw invalid}
                } else if now.cards[i] != cards[i] {throw invalid}
            }
            return now
        }
        let readers=try (0...1).map { i -> DuoReader in
            try roles[i].checkPages(conn[i],cards[i])
            let writer=try RingWriter(folder:folder,card:roles[i].name,id:ids[i],
                                      seconds:seconds,version:Self.version,memory:memory)
            return try DuoReader(connection:conn[i],id:cards[i].registryID,name:roles[i].name,writer:writer)
        }
        try save(tokens,"bindings")
        if let prior {try save(prior,"predecessor")}
        for i in plans.indices {try save(plans[i],roles[i].name+"-front")}
        try save(verify(nil),"before")
        let support=try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        guard !stop.requested else {throw invalid}
        // A single-card request competes for the same one-shot reservation.
        for id in ids {
            let scope=pass==1 ? "PXIeHost/Stream":"PXIeHost/Stream/duo-\(pass)"
            try reserveBinding(directory:support.appendingPathComponent(scope),cardID:id)
        }
        _=try verify(nil)
        let calls:[JointExchange.Call]=(0...1).map { i in
            { try roles[i].call(conn[i],cards[i],method,count:PXIeWaveScalars,sequence:sequences[i]) }
        }
        do {
            var waiting:DuoNoStart?
            func expired(_ proof:DuoNoStart) throws {
                guard proof.comparatorKey==gateKey,waiting==nil else {throw invalid}
                waiting=proof
            }
            let files=try DuoReader.run(readers[0],readers[1],stop:stop,preview:preview,fronts:{
                guard conditioned else {return []}
                let closed=try Chassis.scan()
                guard closed.cards.map(Self.id)==ids,try bindings()==tokens else {throw invalid}
                return try plans.indices.map { try plans[$0].receipt(closed.cards[$0].probe,position:positions[$0]) }
            },sharedStart:sharedStart,gateKey:gateKey,gateTags:gateTags,gatePositions:gatePositions,quiet:gateKey==nil ? nil:expired,perform:calls)
            let reports:[RingReport],index:DuoRecording.Index?
            if let waiting {
                guard let gateKey,files.isEmpty else {throw invalid}
                let receipt=try memory.map{try DuoNoStart.fromMemory($0,key:gateKey,published:false)} ?? DuoNoStart.open(folder,key:gateKey)
                guard receipt==waiting else {throw invalid}
                reports=waiting.cards
                index=nil
            } else {
                guard files.count==2 else {throw invalid}
                let result=try DuoRecording.build(files[0],files[1])
                guard result.timing.triggerShared==sharedStart,result.timing.start?.comparatorKey==gateKey else {throw invalid}
                reports=files.map(\.report)
                index=result
            }
            try save(verify(reports),"after")
            for i in 0...1 {
                let r=reports[i]
                let receipt=try roles[i].call(conn[i],cards[i],PXIeRingCommit,count:5,sequence:sequences[i])
                guard receipt==[Self.api,cards[i].registryID,UInt64(pass),UInt64(r.frames),r.summary[2]&0xffffffff]
                else {throw invalid}
                try save(receipt,roles[i].name+"-commit")
                try save(verify(reports,closed:i+1),i==0 ? "first-closed":"closed")
            }
            if let waiting {
                try save(waiting,"AB-no-start")
                let proof=try memory.map{try DuoNoStart.fromMemory($0,key:waiting.comparatorKey)} ?? DuoNoStart.published(folder,key:waiting.comparatorKey)
                guard proof==waiting else {throw invalid}
                return .quiet(waiting)
            }
            guard let index else {throw invalid}
            if let memory {return .waveform(try DuoRecording.fromMemory(memory,publishing:index))}
            return .waveform(try DuoRecording.publish(folder,expected:index))
        } catch {
            if let status=try? Chassis.scan() {try? save(status,"failed")}
            throw error
        }
    }

    /// One disconnected A-card analog reference is routed to B over the
    /// existing PXI backplane. A and B never submit concurrent DMA reads.
    static func pairedEdge(ids:[String],folder:URL,trigger:FullTriggerChoice) throws -> [FullAnalogAudit.Summary] {
        try paired(ids:ids,folder:folder,trigger:trigger,fixed:nil).summaries
    }

    /// One hardware arm, one train of A comparator events, B receives PXI_Trig0.
    static func pairedBurst(ids:[String],folder:URL,trigger:FullTriggerChoice,stepDepth:InputDepth = .four,pass:Int=0,clockSeries:Bool=false,pulse:Bool=false) throws -> [FullAnalogAudit.Summary] {
        try paired(ids:ids,folder:folder,trigger:trigger,fixed:nil,burst:true,stepDepth:stepDepth,pass:pass,clockSeries:clockSeries,pulse:pulse).summaries
    }

    static func jointInput(ids:[String],folder:URL,choice:SenseChoice,listener:TomicPosition = .zero,origin:InputOrigin = .standard,holdoff:InputHoldoff = .off,depth:InputDepth = .two,deadline:InputDeadline = .standard) throws -> PairedAnalogTrial.InputResult {
        let outcome=try paired(ids:ids,folder:folder,trigger:nil,fixed:choice,listener:listener,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline)
        guard let report=outcome.input else {throw PairedAnalogSource.invalid}
        return .init(report:report,summaries:outcome.summaries)
    }

    private static func paired(ids:[String],folder:URL,trigger:FullTriggerChoice?,fixed:SenseChoice?,burst:Bool=false,stepDepth:InputDepth = .four,pass:Int=0,clockSeries:Bool=false,pulse:Bool=false,listener:TomicPosition = .zero,origin:InputOrigin = .standard,holdoff:InputHoldoff = .off,depth:InputDepth = .two,deadline:InputDeadline = .standard) throws
        -> (input:InputReport?,summaries:[FullAnalogAudit.Summary]) {
        guard let layout=depth.jointLayout else {throw PairedAnalogSource.invalid}
        let steps=burst ? JointStepLayout(stepDepth,version:Self.version):nil
        guard burst ? steps != nil:stepDepth == .four else {throw PairedAnalogSource.invalid}
        let wordCount=steps?.words ?? layout.words
        let slots=steps?.count ?? depth.rawValue
        let batchCount=PXIeFullBatches*(slots/2)
        let begin=steps?.begin ?? layout.begin
        guard depth == .two || (fixed != nil && !burst && depth.permitsSharedInput(version:Self.version) && holdoff.fits(depth,deadline:deadline))
        else {throw PairedAnalogSource.invalid}
        guard !burst || (trigger?.sharedSteps(version:Self.version)==true && fixed==nil),
              (trigger==nil) != (fixed==nil),origin.sharedAvailable(Self.api),holdoff.sharedAvailable(Self.version),
              deadline.sharedAvailable(Self.version),
              fixed != nil || (listener == .zero && origin == .standard && holdoff == .off && deadline == .standard) else {throw PairedAnalogSource.invalid}
        let initial=try Chassis.scan()
        let roles:[Self]=[.a,.b]
        let invalid=PairedAnalogSource.invalid
        let cards=try roles.map { try $0.target(initial,cold:false) }
        let fm=FileManager.default
        let path=folder.appendingPathComponent(PairedAnalogTrial.filename)
        let expiry=folder.appendingPathComponent(PairedAnalogTrial.expiration)
        guard !pulse || (Self.api>=PXIePulseClockAPI && burst && clockSeries && stepDepth == .four && pass>0 &&
                            trigger?.key==34 && JointSeriesPass.clockFront(cards.map(\.probe))?.field==PXIeWidePilotFront),
              JointSeriesPass.workflow(cards.map(\.probe),clock:clockSeries,burst:burst,
                                      depth:stepDepth,pass:pass,trigger:trigger),
              !fm.fileExists(atPath:expiry.path),ids.count==2,ids==cards.map(Self.id),ids==initial.cards.map(Self.id),initial.adcAlignmentOK,
              fixed != nil ? (pass==0 && PairedAnalogTrial.mayArm(cards.map(\.probe),fixed:true,depth:depth)):
                  JointSeriesPass.admits(cards.map(\.probe),burst:burst,depth:stepDepth,pass:pass),
              FullAnalogAudit.size==PXIeFullBytes,
              FullAnalogAudit.pages==PXIeFullBatches,
              cards.allSatisfy({ DMAMapping.published($0.probe) && DMALink.published($0.probe,wide:true)
                  && DMAStamp.published($0.probe) }),
              folder.isFileURL,!fm.fileExists(atPath:path.path),
              try folder.resourceValues(forKeys:[.isDirectoryKey]).isDirectory==true,
              let capacity=try folder.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity,
              capacity>=PairedAnalogFile.headerSize+slots*PairedAnalogFile.cardSize+8*1024*1024 else { throw invalid }
        try initial.verifyTriggerTopology()
        func bindings() throws -> [String] {
            try cards.map { "0x"+String(try Chassis.driverBinding($0.registryID),radix:16) }
        }
        let tokens=try bindings()
        guard Set(tokens).count==2,!tokens.contains("0x0") else { throw invalid }
        try validateTrims(initial)
        let inputs=try roles.enumerated().map { i,role -> (CalibrationReport,AnalogReport,TomicTrimReport) in
            let table=try role.calibration(),front=try role.analogTest(.front),trim=try role.adcTrim()
            guard let preset=front.preset,let profile=TomicProfile(table,card:role.name,registryID:ids[i])?.qualified(preset),
                  TomicFrontPreset(snapshot:cards[i].probe)?.field==profile.testPresetField,
                  let bounds=profile.tdc,bounds.lowerBound>=60,bounds.upperBound<=200,
                  front.test == .front,front.verified(against:profile),
                  i==1 || trigger.flatMap({profile.fullTrigger($0)}) != nil ||
                    (fixed != nil && fixed==SenseChoice(key:fixed?.key ?? 0,preset:preset,version:profile.version) &&
                     fixed.flatMap({profile.sensePlan(key:$0.key,receiver:true)}) != nil &&
                     fixed?.held.localKey(preset:profile.testPresetField,version:profile.version) != nil),
                  trim.verified(against:profile) else { throw invalid }
            if let fixed {
                let settings=i==0 ? fixed.held:listener
                guard i==0 || settings.listenerKey(preset:profile.testPresetField,version:profile.version) != nil
                else {throw invalid}
                _=try SenseReport.budget(profile,position:settings)
            }
            // Trim seals the timestamp query selectors. The registry guard
            // above checks the published proof. canArmJoint also checks the
            // original service-owned stamp under the driver's method lock.
            return (table,front,trim)
        }

        let left=try Self.a.connection(cards[0])
        defer { IOServiceClose(left) }
        let right=try Self.b.connection(cards[1])
        defer { IOServiceClose(right) }
        let channels=[left,right]
        guard left != right, try Self.a.query(left,cards[0]).consumed,
              try Self.b.query(right,cards[1]).consumed else { throw invalid }
        func open(_ i:Int) throws -> (RingMapping,JointBarrier) {
            let map=try RingMapping(channels[i],payload:true,depth:true,full:true)
            return (map,try JointBarrier(channels[i]))
        }
        for i in 0...1 {
            let (map,control)=try open(i)
            guard control.close() else { throw invalid }
            try map.finishDepth("Before dual-board analog trigger")
        }
        let maps=try [open(0),open(1)]
        defer { for (map,control) in maps { control.close(); map.close() } }
        var ranges=[Range<UInt64>]()
        for (map,control) in maps {
            ranges.append(map.address..<(map.address+UInt64(PXIeDepthMemoryBytes)))
            ranges.append(control.address..<(control.address+UInt64(PXIeBarrierBytes)))
        }
        for i in ranges.indices {
            guard !ranges[..<i].contains(where:{ $0.overlaps(ranges[i]) }) else { throw invalid }
        }
        let addresses=try maps.map { pair -> UnsafeRawPointer in
            guard let ptr=UnsafeRawPointer(bitPattern:UInt(pair.0.address)) else { throw invalid }
            return ptr
        }
        func verifyState(_ fields:[[String:Int]],topology:Bool=false) throws {
            let current=try Chassis.scan()
            guard current.cards.map(Self.id)==ids,current.cards.map(\.probe)==fields,try bindings()==tokens
            else { throw invalid }
            if topology { try current.verifyTriggerTopology() }
        }
        var expected=cards.map(\.probe)
        try verifyState(expected,topology:true)
        let support=try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        // The first pass shares the one-shot exclusion. Every continuation
        // has a separate create-once marker scoped to the same service pair.
        let group=support.appendingPathComponent("PXIeHost/PairedEdge")
        let ledger=pass>1 ? group.appendingPathComponent("group-"+String(pass)):group
        try reserveBinding(directory:ledger,cardID:ids.joined(separator:"-"))
        try verifyState(expected,topology:true)
        var presets=try cards.map { card -> Int in
            guard let p=TomicFrontPreset(snapshot:card.probe) else {throw invalid}
            return p.field
        }
        var listen:UInt64=3
        if listener != .zero {
            guard fixed != nil,
                  let packed=listener.listenerKey(preset:presets[1],version:TomicFrontPreset.current)
            else {throw invalid}
            presets[1]=packed
            listen|=(UInt64(packed)|0x80000000)<<8
        }
        let listenRequest=listen
        let key=fixed?.key ?? trigger?.key ?? -1
        guard key>0 else { throw invalid }
        let tag=fixed==nil ? UInt64(0):origin.jointTag(holdoff,depth:depth,deadline:deadline)
        func acquire(_ i:Int) throws -> [UInt64] {
            let sequence:UInt64
            if burst {
                guard let trigger else {throw invalid}
                let token=trigger.sharedStepToken(sender:i==0)
                sequence=pass==0 ? token:try JointSeriesPass.token(token,pass:pass,clock:JointSeriesPass.extended(cards[i].probe),pulse:pulse)
            } else {sequence=tag | (i==0 ? (UInt64(key)<<8)|2:listenRequest)}
            let head=try roles[i].call(channels[i],cards[i],begin,
                                       count:16,sequence:sequence)
            let data=Data(bytes:addresses[i],count:wordCount*8)
            let words=FullAnalogAudit.words(data,0,wordCount)
            let prefix=steps?.word(0) ?? (fixed==nil ? PairedAnalogSource.marker:
                origin.jointWord(0,closed:words[11]==depth.rawValue,holdoff:holdoff,depth:depth,deadline:deadline))
            guard head==Array(words.prefix(16)),words[0]==prefix|Self.api,
                  words[1]==cards[i].registryID,words[2]==2+i,words[3]==wordCount,
                  words[4]==(steps?.depth.span ?? depth.span),words[5]==origin.lead,words[6]==origin.trail,
                  words[7]==origin.before,words[8]==origin.after,words[9]==batchCount,words[10]==1 else {throw invalid}
            if burst {
                guard words[11]==slots,words[12]==presets[i],words[13]==(i==0 ? UInt64(key):0),
                      i==0 ? (words[14]>0 && words[15]>words[14]):(words[14]==0 && words[15]==(pulse ? UInt64(PXIePulseClosed):0)) else {throw invalid}
                return words
            }
            guard words[11]<=depth.rawValue,words[14]==0,words[15]==0 else {throw invalid}
            if fixed != nil {
                guard words[12]==presets[i],words[13]==(i==0 ? key:0) else {throw invalid}
            } else if !words[11...13].allSatisfy({$0==0}) {throw invalid}
            return words
        }
        let result=try JointExchange.run(a:maps[0].1.page,b:maps[1].1.page,fixed:fixed != nil,burst:burst,inputCount:depth.rawValue,stepCount:stepDepth.rawValue,originCode:origin.rawValue,holdoffCode:holdoff.rawValue,deadlineCode:deadline.rawValue,
                      send:{try acquire(0)},listen:{try acquire(1)},preview:{
            FullAnalogAudit.words(Data(bytes:addresses[1],count:wordCount*8),0,wordCount)
        }) { words in
            if burst {
                guard words.count==wordCount,words[12]==presets[1],
                      words[15]==(pulse ? UInt64(PXIePulseClosed):0) else {throw invalid}
                _=try PairedAnalogSource.burstReceiver(words,id:ids[1],api:Self.api,preview:true)
                return
            }
            if fixed != nil {
                _=try PairedAnalogSource.fixedReceiver(words,id:ids[1],api:Self.api,preset:presets[1],preview:true,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline)
                return
            }
            guard words[0]==PairedAnalogSource.marker|Self.api,words[1]==cards[1].registryID,
                  Array(words[4..<16])==[UInt64(PXIeCrossStride),UInt64(PXIeCrossPreTicks),
                      UInt64(PXIeCrossPostTicks),UInt64(PXIeDepthPre),UInt64(PXIeDepthPost),
                      UInt64(PXIeFullBatches),1,0,0,0,0,0] else {throw invalid}
            _=try PairedAnalogSource.checkReceiver(words,id:ids[1])
        }
        func endpoint(_ i:Int) -> PairedAnalogSource.Card {
            .init(table:inputs[i].0,front:inputs[i].1,trim:inputs[i].2,words:result[i])
        }
        let source=PairedAnalogSource(source:"directDMA",bindings:tokens,a:endpoint(0),b:endpoint(1))
        return try JointInspection.inspect(in:folder,source:source,choice:fixed,listener:presets[1],
                                           origin:origin,holdoff:holdoff,deadline:deadline,expectedSteps:burst ? trigger:nil) { stage in
            for i in 0...1 {guard maps[i].1.close() else {throw invalid}}
            stage = .decode
            let check=try source.check(allowExpiry:fixed != nil)
            stage = .request
            guard source.pulseClock==pulse,source.sharedBurst==burst,source.inputDepth==depth,(burst ? (check.burstTrigger==trigger && check.recordsA.count==slots && source.stepLayout?.depth==stepDepth):check.source?.trigger==trigger),
                  check.choice==fixed,(check.input?.origin ?? .standard)==origin,
                  (check.input?.holdoff ?? .off)==holdoff,(check.input?.deadline ?? .standard)==deadline else {throw invalid}
            let series=try JointSeriesPass.metadata(source,check)
            try JointSeriesPass.check(series,pass:pass,prior:cards.map(\.probe))
            let expired=check.input?.expired ?? false
            func fields(_ i:Int,done:Bool,transfers:Int=0) throws -> [String:Int] {
                let pages=done && !expired ? batchCount:0,phase=done ? 4:2
                if let trigger {
                    var published=PairedAnalogTrial.fields(i,phase:phase,pages:pages,transfers:transfers,preset:presets[i],trigger:trigger,burst:burst,stepDepth:stepDepth)
                    if !series.isEmpty {published.merge(series[i].fields(archived:false)) {_,v in v}}
                    return published
                }
                guard let fixed,let input=check.input else {throw invalid}
                let polls=i==0 ? input.fields["InputPolls",default:0]:Int(result[1][39]&0xffffffff)
                return PairedAnalogTrial.inputFields(i,phase:phase,pages:pages,transfers:transfers,preset:presets[i],
                                                     choice:fixed,count:input.records,polls:polls,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline)
            }
            stage = .counters
            for i in 0...1 { expected[i].merge(try fields(i,done:expired)) { _,new in new } }
            try verifyState(expected,topology:fixed != nil || burst)
            if expired {
                stage = .unmap
                for i in 0...1 {try maps[i].0.finishDepth("Dual-board input timeout")}
                stage = .expiry
                guard PairedAnalogTrial.finishedInput(expected,expected:fixed,records:check.input?.records,listener:listener,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline) else {throw invalid}
                stage = .save
                let encoder=JSONEncoder()
                encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
                try encoder.encode(source).write(to:expiry,options:.withoutOverwriting)
                stage = .reopen
                let saved=try PairedAnalogTrial.expiry(expiry)
                guard saved.bindings==tokens,saved.a.words==result[0],saved.b.words==result[1] else {throw invalid}
                return (check.input,[])
            }
            stage = .pages
            var receipt=[UInt64]()
            let reports=try PairedAnalogFile.write(to:path,source:source,read:{ i,page in
                let ack=try roles[i].call(channels[i],cards[i],begin+1,count:16,sequence:UInt64(page))
                let data=Data(bytes:addresses[i],count:PXIeFullBytes)
                guard ack==FullAnalogAudit.words(data,0,16) else { throw invalid }
                receipt=ack
                return data
            },commit:{ i in
                try maps[i].0.finishDepth("After dual-board analog readout")
                guard try bindings()==tokens else {throw invalid}
                receipt=try PairedAnalogTrial.commitReceipt(receipt,id:cards[i].registryID,fixed:fixed != nil,burst:burst,stepDepth:stepDepth,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline)
                let ack=try roles[i].call(channels[i],cards[i],begin+2,count:16,sequence:UInt64(batchCount+1))
                guard ack==receipt else { throw ScopeError("Board \(roles[i].name) dual-board recording commit acknowledgement mismatch") }
                expected[i].merge(try fields(i,done:true,transfers:Int(receipt[5]))) { _,new in new }
                try verifyState(expected)
            })
            stage = .commit
            guard reports.count==2,reports[0].triggerChoice==key,reports[1].triggerChoice==nil else {throw invalid}
            let saved=try PairedAnalogFile.open(path)
            guard saved.header.summaries==reports,saved.header.source.bindings==tokens,
                  saved.header.source.a.words==result[0],saved.header.source.b.words==result[1] else {throw invalid}
            if !series.isEmpty {
                guard try JointSeriesPass.metadata(saved.header.source,saved.checks)==series else {throw invalid}
                for i in 0...1 {
                    try verifyState(expected,topology:true)
                    let ack=try roles[i].call(channels[i],cards[i],begin+2,count:16,sequence:UInt64(batchCount+2))
                    guard ack==series[i].ack(id:cards[i].registryID,transfers:reports[i].physicalReads)
                    else {throw invalid}
                    expected[i]["JointArchived"]=1
                    try verifyState(expected,topology:true)
                }
            }
            guard
                  fixed != nil ? PairedAnalogTrial.finishedInput(expected,expected:fixed,records:depth.rawValue,listener:listener,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline):
                                 PairedAnalogTrial.committed(expected,expected:trigger,burst:burst,stepDepth:stepDepth) else { throw invalid }
            return (check.input,reports)
        }
    }

    private func cross(_ conn:io_connect_t,_ card:Endpoint,_ peerWait:UInt64?,events:Bool=false,joint:Bool=false) throws -> ReferenceBurst {
        guard (self == .a)==(peerWait != nil) else { throw ScopeError("Trigger slope mismatch") }
        let method=self == .a ? (events ? PXIeCrossTimedExport : PXIeCrossExport) :
            (joint ? PXIeCrossWaitReceive : (events ? PXIeCrossTimedReceive : PXIeCrossReceive))
        let path=try call(conn,card,method,count:16,sequence:peerWait)
        let meta=try call(conn,card,PXIeCrossMeta,count:16)
        let trace=try call(conn,card,PXIeCrossTrace,count:16)
        let times=try call(conn,card,PXIeCrossTimes,count:16)
        let burst=try ReferenceBurst(card:name,id:Self.id(card),path:path,control:meta,trace:trace,times:times,eventDMA:events)
        guard burst.layout == .forVersion(Self.version) else { throw ScopeError("Driver backplane capture divisor mismatch") }
        return burst
    }

    private func crossEvents(_ conn:io_connect_t,_ card:Endpoint) throws -> DMAEvents {
        let link=try call(conn,card,PXIeCrossEventLink,count:16)
        let details=try call(conn,card,PXIeCrossEventDetails,count:16)
        let trace=try call(conn,card,PXIeCrossEventTrace,count:16)
        return try DMAEvents(card:name,id:Self.id(card),link:link,details:details,trace:trace,routed:true)
    }


    /// On a completed pair these selectors return the immutable event cache.
    /// No active selector is reachable on this path.
    static func recallPair(_ ids:[String:String]) throws -> ReferenceTrial {
        let c=try Chassis.scan()
        try c.verifyTriggerTopology()
        guard SharedCapture.completed(c.cards.map(\.probe)), let announced=c.cards[1].probe["CrossWaitUS"],
              announced>0 else {throw ScopeError("Complete dual-board shared triggering before reading records")}
        func recall(_ role:Self) throws -> (ReferenceBurst,DMAEvents) {
            let card=try role.target(c,cold:false)
            guard id(card)==ids[role.name] else { throw ScopeError("Physical board identity does not match the shared trigger") }
            let conn=try role.connection(card)
            defer {IOServiceClose(conn)}
            let path=try role.call(conn,card,PXIeCrossPath,count:16)
            let meta=try role.call(conn,card,PXIeCrossMeta,count:16)
            let trace=try role.call(conn,card,PXIeCrossTrace,count:16)
            let times=try role.call(conn,card,PXIeCrossTimes,count:16)
            let cardResult=try ReferenceBurst(card:role.name,id:id(card),path:path,control:meta,trace:trace,times:times,eventDMA:true)
            guard cardResult.layout == .forVersion(Self.version) else { throw ScopeError("Cached backplane capture divisor mismatch") }
            return try (cardResult,role.crossEvents(conn,card))
        }
        let (a,ea)=try recall(.a)
        let (b,eb)=try recall(.b)
        let trial=ReferenceTrial(a,b,UInt64(announced),[],eb,ea,joint:true)
        guard trial.verified else {throw ScopeError("Dual-board event cache, bus master handoff or timing interval mismatch")}
        return trial
    }

    func sharedWave(_ trial:ReferenceTrial,ids:[String:String],record:Int,cached:Bool) throws -> DMAWave {
        guard trial.verified,let timing=trial.timing,timing.verified,
              (1...PXIeRecordSegments).contains(record) else {throw ScopeError("Shared-trigger segment number or event mismatch")}
        let c=try Chassis.scan()
        try c.verifyTriggerTopology()
        let card=try target(c,cold:false)
        let probes=c.cards.map(\.probe)
        guard Self.id(card)==ids[name],SharedCapture.completed(probes),
              c.cards.map(Self.id)==[ids["A"],ids["B"]].compactMap({$0}),
              let wait=trial.announcedUS,UInt64(exactly:probes[1]["CrossWaitUS"] ?? -1)==wait,
              probes.allSatisfy({ DMAMapping.published($0) && DMALink.published($0,wide:true) &&
                  DMAStamp.published($0) && $0["PatternMatched"]==1 && $0["RecheckRestored"]==1 }) else {
            throw ScopeError("Shared trigger or device binding changed")
        }
        let fields=probes.map(SharedCapture.waveFields)
        if cached {
            guard fields.allSatisfy({ DMAWave.published($0) && DMAWave.published($0,record:2) }) else {
                throw ScopeError("Incomplete shared-trigger waveform cache")
            }
        } else {
            guard DMAWave.canRead(fields,card:name,record:record) else {
                throw ScopeError("Transfer each segment once, in A1, A2, B1, B2 order")
            }
        }
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        if !cached {
            let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                      appropriateFor:nil,create:true)
            try Self.reserveBinding(directory:support.appendingPathComponent("PXIeHost/CrossWave/\(record)"),cardID:Self.id(card))
        }
        let bank=PXIeCrossWaveBank
        let offset=bank+(record-1)*PXIeWaveSelectorStride
        let meta=try call(conn,card,offset+(cached ? PXIeWaveQuery : PXIeWaveStart),count:PXIeLinkScalars)
        let details=try call(conn,card,offset+PXIeWaveDetails,count:PXIeWaveScalars)
        let location=(self == .a ? timing.windowsA : timing.windowsB)[record-1]
        return try DMAWave(card:name,id:Self.id(card),link:meta,details:details,record:record,
                           routedSeek:location.seekBytes) { selector in
            try call(conn,card,bank+selector,count:PXIeWaveScalars)
        }
    }

    static func referenceTrial(_ idA:String,_ idB:String,events:Bool=false,joint:Bool=false) throws -> ReferenceTrial {
        let c=try Chassis.scan()
        try c.verifyTriggerTopology()
        let x=try Self.a.target(c,cold:false),y=try Self.b.target(c,cold:false)
        let probes=c.cards.map(\.probe)
        guard id(x)==idA,id(y)==idB,idA != idB,StreamBlocks.canStart(probes,card:"A"),
              probes.allSatisfy({p in
                  StreamBlocks.priorRounds(p)==0 && p["PatternMatched"]==1 && p["PatternRestored"]==1 &&
                  p["RecheckRestored"]==1 && p["Recheck"]==2 && DMAMapping.published(p) &&
                  DMALink.published(p,wide:true) && DMAStamp.published(p)
              }), try Self.a.stamp().verified,try Self.b.stamp().verified else {
            throw ScopeError("Dual-board identity or pre-trigger check mismatch")
        }
        let sender=try Self.a.connection(x)
        defer {IOServiceClose(sender)}
        let receiver=try Self.b.connection(y)
        defer {IOServiceClose(receiver)}
        let support=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                                 appropriateFor:nil,create:true)
        try reserveBinding(directory:support.appendingPathComponent("PXIeHost/Cross"),cardID:idA+"-"+idB)
        let ticket=joint ? try TriggerBarrier(receiver) : nil
        defer { ticket?.close() }
        var dataA:DMAEvents?
        var handed=false
        let pending=ReceiverResult()
        let group=DispatchGroup()
        DispatchQueue.global(qos:.userInitiated).async(group:group) {
            pending.finish(Result{try Self.b.cross(receiver,y,nil,events:events || joint,joint:joint)})
        }
        var notes=[String](), a:ReferenceBurst?, b:ReferenceBurst?, wait:UInt64?
        let deadline=DispatchTime.now() + .milliseconds(180)
        do {
            while DispatchTime.now()<deadline && pending.read()==nil {
                if let t=Chassis.pendingTriggerWait(y.registryID) {
                    // Recheck the complete link after B has armed. The
                    // driver independently rejects stale monotonic times.
                    let now=try Chassis.scan()
                    try now.verifyTriggerTopology()
                    guard now.cards.map(\.registryID)==[x.registryID,y.registryID],
                          now.cards[0].probe["CrossArmed"]==nil,
                          now.cards[1].probe["CrossArmed"]==1,
                          Chassis.pendingTriggerWait(y.registryID)==t,pending.read()==nil else {
                        throw ScopeError("Receive window expired or device changed. No pulse sent")
                    }
                    wait=t
                    a=try Self.a.cross(sender,x,t,events:joint)
                    if let ticket {
                        dataA=try Self.a.crossEvents(sender,x)
                        guard let a,let dataA,ReferenceTrial.locations(a,dataA)?.count==2,
                              a.times[10]==t,dataA.dma.busMasterDisabled,dataA.dma.engineStopped,
                              dataA.dma.linkCleared,dataA.dma.pciRestored,!dataA.dma.buffersRetained,
                              dataA.dma.afterStopMask==0xffff,dataA.dma.completed==3,
                              pending.read()==nil else {
                            throw ScopeError("Sender event and bus master release verification failed. Receiver transfer cancelled")
                        }
                        try ticket.confirm(t)
                        handed=true
                    }
                    break
                }
                Thread.sleep(forTimeInterval:0.0005)
            }
            if wait==nil { notes.append("Board B did not confirm reference wait. Output was not enabled") }
        } catch { notes.append(error.localizedDescription) }
        if !handed { ticket?.cancel() }
        // Join even on failure. Never close B's connection while it is
        // executing its bounded hardware cleanup.
        group.wait()
        do { b=try pending.read()?.get() } catch { notes.append(error.localizedDescription) }
        var data:DMAEvents?
        if (events || joint) && b != nil {
            do { data=try Self.b.crossEvents(receiver,y) } catch { notes.append(error.localizedDescription) }
        }
        if ticket?.close()==false {notes.append("Dual-board handoff page was not released cleanly")}
        return ReferenceTrial(a,b,wait,notes,data,dataA,joint:joint)
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
extension TopazClient {
    /// No legacy role lookup in this path. The signed service validates
    /// ownership again on each method and reserves only this PCI function.
    func retireModule(_ lease:FleetCoordinator.Lease) throws {
        guard let module,lease.operation == .reset,lease.devices==[module],!lease.cancelled(module) else {
            throw SD200Plan.changed
        }
        let card=try target(Chassis.scan(),cold:false)
        guard FleetNative.resetPermitted(card.probe),
              try Chassis.driverBinding(card.registryID)==module.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try call(conn,card,PXIeReserveReset,count:1)==[module.registryID],
              try target(Chassis.scan(),cold:false)==card,!lease.cancelled(module),
              try call(conn,card,PXIeReleaseReset,count:1)==[module.registryID] else {throw SD200Plan.changed}
    }

    /// This gate runs before any front-end or trim writes. An advertised
    /// MultiRecord capability must not look like a prior Record receipt.
    static func untouchedModuleFront(_ fields:[String:Int])->Bool {
        !fields.keys.contains {key in
            ["Trim","Analog","Edge","Record","Ring","Rolling","Cross","Stream","Input","Launch",
             "Tick","Sense","Manual","Joint","Depth","Listen","Gate","Comparator"].contains(where:key.hasPrefix)
        }
    }

    /// A one-time apply and readback of the board's own EEPROM coefficients
    /// and Live preset. Never reuse the table or DAC words of a peer.
    func initializeModuleFront(_ lease:FleetCoordinator.Lease,preset:TomicFrontPreset,passive:Bool,progress:(String)->Void) throws {
        guard let module,lease.operation == .initialize,lease.devices==[module],
              !lease.cancelled(module) else {throw SD200Plan.changed}
        let card=try target(Chassis.scan(),cold:false)
        let p=card.probe
        guard FleetNative.prepared(card),p["CalReady"]==1,p["CalMatched"]==63,p["CalRestored"]==1,
              Self.untouchedModuleFront(p),try Chassis.driverBinding(card.registryID)==module.serviceID,
              !preset.split,TomicFrontPreset(rangeMV:preset.rangeMV,bandMHz:preset.bandMHz,version:Self.version)==preset else {
            throw StreamFrontPlan.invalid
        }
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw SD200Plan.changed}
        let table=try calibrationReport(conn,card,start:false)
        guard let profile=TomicProfile(table,card:name,registryID:Self.id(card)),
              table.published.allSatisfy({p[$0.key]==$0.value}),TomicTrimReport.usable(profile),
              try target(Chassis.scan(),cold:false)==card,!lease.cancelled(module) else {
            throw StreamFrontPlan.invalid
        }
        let trim=try TomicTrimReport(profile:profile,meta:call(conn,card,PXIeTrimStart,count:16))
        let adjusted=try target(Chassis.scan(),cold:false)
        guard trim.verified(against:profile),TomicTrimReport.published(adjusted.probe),
              adjusted.probe==p.merging(trim.published,uniquingKeysWith:{_,new in new}),
              try TomicTrimReport(profile:profile,meta:call(conn,card,PXIeTrimQuery,count:16))==trim,
              !lease.cancelled(module) else {throw TomicTrimReport.invalid}
        if passive {
            guard SD200Target.passiveReady(adjusted.probe),preset.field==PXIeRollingFront else {throw SD200Plan.changed}
            return
        }
        progress("\(preset.rangeMV) mVpp · \(preset.bandMHz) MHz · DC · 1 MΩ")
        let test=AnalogTest.front
        let reply=try call(conn,card,test.selector(start:true),count:16,sequence:UInt64(preset.field))
        let words=try readPage(conn,card,test.page,test.byteCount)
        let front=try AnalogReport(test:test,profile:profile,meta:reply,words:words)
        let after=try target(Chassis.scan(),cold:false)
        let plan=StreamFrontPlan(binding:module.serviceID,table:table,trim:trim,front:front)
        _=try plan.captureProfile(name,Self.id(card),binding:after.serviceID,row:after.probe)
        guard front.preset==preset,try plan.checkedKey(.zero)==preset.field,
              try Chassis.driverBinding(card.registryID)==module.serviceID else {throw StreamFrontPlan.invalid}
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
extension TopazClient {
    /// One local instrument. Avoid all global A-first / B-next preflights.
    /// Once the begin method has accepted an arm it must be drained and
    /// closed, including when the UI requests stop in the meantime.
    func moduleBuffer(_ lease:FleetCoordinator.Lease,progress:(Int,Int)->Void,
                      began:()->Void) throws -> FleetBuffer.Track? {
        guard let module,name=="A",case .capture(let plan)=lease.operation,
              plan.timing == .independent,let spec=plan.buffer,
              let member=plan.members.first(where:{$0.id==module}),lease.devices.contains(module),
              !lease.cancelled(module) else {throw SD200Plan.changed}
        let scan=try Chassis.scan()
        let card=try target(scan,cold:false)
        guard let row=scan.fleetDevices().first(where:{$0.id==module}),row.state == .ready,
              row.supports(plan,member),let ordinal=spec.analog ? 1:row.manualRound,
              try Chassis.driverBinding(card.registryID)==module.serviceID else {throw SD200Plan.changed}
        let front=try captureFront(card,binding:module.serviceID)
        let session=try ModuleCapture(plan,id:module,config:front,round:ordinal)
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw SD200Plan.changed}
        if ordinal>1 {
            let profile=try front.qualified()
            let cache=try call(conn,card,PXIeManualQuery,count:16)
            guard let n=card.probe["InputTransfers"] else {throw ManualReport.invalid}
            let prior=try ManualReport.decode(cache,profile:profile,transfers:n)
            guard prior.round==ordinal-1,prior.depth == .two,prior.change==nil,
                  prior.verified(profile:profile,row:card.probe) else {throw ManualReport.invalid}
        }
        func mapped() throws -> RingMapping {
            try RingMapping(conn,payload:true,depth:true,full:true,pairBuffer:session.layout == .pair)
        }
        let trial=try mapped()
        try trial.finishDepth("Before module readout")
        let map=try mapped()
        defer {map.close()}
        func checkBinding() throws {
            guard try Chassis.driverBinding(card.registryID)==module.serviceID else {throw SD200Plan.changed}
        }
        try checkBinding()
        guard try target(Chassis.scan(),cold:false)==card,!lease.cancelled(module),
              let address=UnsafeRawPointer(bitPattern:UInt(map.address)) else {throw SD200Plan.changed}
        let folder=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
                                               appropriateFor:nil,create:true)
        let suffix=try Self.inputAttemptSuffix(card.probe)+(ordinal>1 ? "-R\(ordinal)":"")
        try Self.reserveBinding(directory:folder.appendingPathComponent("PXIeHost/Input"+suffix),cardID:Self.id(card))
        var closed=false
        let outcome=try session.receive(transfer:{method,key,n in
            if method==PXIeManualBegin || method==PXIeInputBegin {
                try checkBinding()
                guard !lease.cancelled(module) else {throw SD200Plan.changed}
                began()
            }
            guard n>=0,(n==0)==closed,n<=(session.layout == .pair ? PXIeEightBufferBytes:PXIeDepthMemoryBytes) else {throw FleetBuffer.Witness.invalid}
            let values=try call(conn,card,method,count:16,sequence:key)
            return (values,n==0 ? Data():Data(bytes:address,count:n))
        },unmap:{
            try map.finishDepth("After module readout")
            closed=true
            try checkBinding()
        },progress:progress)
        try checkBinding()
        let after=try target(Chassis.scan(),cold:false)
        guard closed,after.probe==card.probe.merging(outcome.fields,uniquingKeysWith:{_,new in new}),
              after.probe.filter({$0.key.hasPrefix("Manual") || $0.key.hasPrefix("Input")})==outcome.fields
        else {throw FleetBuffer.Witness.invalid}
        return outcome.track
    }
}
#endif

#if PXIE_NATIVE_DESK && os(macOS)
extension TopazClient {
    /// Own one signed connection, waveform mapping and control page per
    /// participant. The coordinator never scans the registry during the
    /// bounded hardware handoff. All calls join before any mapping closes.
    static func moduleJointBuffer(_ lease:FleetCoordinator.Lease,diagnostic:((BufferProof)->Void)?=nil,
                                  progress:(FleetBinding,Int,Int)->Void,
                                  began:()->Void) throws -> FleetBuffer? {
        let ids=lease.devices
        let invalid=PairedAnalogSource.invalid
        guard case .capture(let plan)=lease.operation,plan.timing == .sharedStart,
              plan.ordered.map(\.id)==ids,plan.buffer?.analog==true,ids.count>1 else {throw invalid}
        let initial=try Chassis.scan()
        try initial.verifyGroup(ids)
        let rows=initial.fleetDevices(),members=plan.ordered
        let roles=ids.indices.map {Self(module:ids[$0],listener:$0 != 0)}
        let cards=try ids.indices.map {i -> Endpoint in
            guard let row=rows.first(where:{$0.id==ids[i]}),row.state == .ready,row.referenceLocked,
                  row.supports(plan,members[i]),!lease.cancelled(ids[i]),
                  try Chassis.driverBinding(ids[i].registryID)==ids[i].serviceID else {throw SD200Plan.changed}
            return try roles[i].target(initial,cold:false)
        }
        let fronts=try ids.indices.map {i in try roles[i].captureFront(cards[i],binding:ids[i].serviceID)}
        let blocks=cards.allSatisfy {$0.probe["BufferBlockProtocol"]==1}
        let request=try FleetJoint(plan,fronts,blocks:blocks)
        let parallel=ids.count==2 && cards.allSatisfy {$0.probe["ParallelBuffer"]==1}
        let test=diagnostic != nil
        if test {
            guard parallel,request.depth == .two,request.begin==PXIeJointBegin,
                  request.presets==[1000,1000],(members[0].edge ?? .zero) == .zero,
                  members[1].edge==nil else {throw invalid}
        }
        var connections=[io_connect_t]()
        defer {for c in connections {IOServiceClose(c)}}
        for i in ids.indices {
            let c=try roles[i].connection(cards[i])
            guard !connections.contains(c) else {IOServiceClose(c);throw invalid}
            connections.append(c)
            guard try roles[i].query(c,cards[i]).consumed else {throw invalid}
        }
        let channels=connections
        func open(_ i:Int) throws -> (RingMapping,JointBarrier) {
            let map=try RingMapping(channels[i],payload:true,depth:true,full:true)
            return (map,try JointBarrier(channels[i]))
        }
        for i in ids.indices {
            let (map,control)=try open(i)
            guard control.close() else {throw invalid}
            try map.finishDepth("Before group input")
        }
        let maps=try ids.indices.map(open)
        defer {for (map,control) in maps {control.close();map.close()}}
        var ranges=[Range<UInt64>]()
        let addresses=try maps.map {map,control -> UnsafeRawPointer in
            ranges.append(map.address..<(map.address+UInt64(PXIeDepthMemoryBytes)))
            ranges.append(control.address..<(control.address+UInt64(PXIeBarrierBytes)))
            guard let p=UnsafeRawPointer(bitPattern:UInt(map.address)) else {throw invalid}
            return p
        }
        let sorted=ranges.sorted {$0.lowerBound<$1.lowerBound}
        guard !zip(sorted,sorted.dropFirst()).contains(where:{$0.overlaps($1)}) else {throw invalid}
        func verify(_ fields:[[String:Int]]) throws {
            let current=try Chassis.scan()
            try current.verifyGroup(ids)
            guard fields.count==ids.count else {throw invalid}
            for i in ids.indices {
                let fresh=try roles[i].target(current,cold:false)
                var expected=cards[i].probe.merging(fields[i],uniquingKeysWith:{_,v in v})
                if !fields[i].isEmpty {
                    expected["FleetJoint"]=1
                    if expected["FleetReadbackExit"] != nil {
                        expected["FleetReadbackExit"]=fields[i]["JointPhase"]==4 ? 0:1
                    }
                }
                guard fresh.probe==expected,
                      fresh.probe.filter({$0.key.hasPrefix("Joint")})==fields[i],
                      try Chassis.driverBinding(ids[i].registryID)==ids[i].serviceID else {throw invalid}
            }
        }
        let before=ids.map {_ in [String:Int]()}
        try verify(before)
        let directory=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,
            appropriateFor:nil,create:true).appendingPathComponent("PXIeHost/GroupEdge")
        for card in cards {try reserveBinding(directory:directory,cardID:Self.id(card))}
        try verify(before)
        func journal(_ i:Int) -> [UInt64] {
            FullAnalogAudit.words(Data(bytes:addresses[i],count:request.words*8),0,request.words)
        }
        let calls:[JointExchange.Call]=ids.indices.map {i in
            return {
                let arm=request.requests[i]
                let base=test ? PXIeBufferTestRequest(UInt32(ids[i].port),UInt32(ids[0].port)):arm.route
                let route=blocks ? PXIeJointBlockRequest(base):base
                guard route != 0 else {throw invalid}
                let key:UInt64=test ? (i==0 ? 0x2102:3):arm.key
                let ack=try roles[i].call(channels[i],cards[i],request.begin,count:16,
                                          sequence:key,route:route)
                let row=journal(i)
                if test {try request.stepHeader(i,ack,row)}
                else {try request.header(i,ack,row)}
                return row
            }
        }
        guard !lease.cancelled(ids[0]) else {throw SD200Plan.changed}
        began()
        let journals:[[UInt64]]
        if test {
            journals=try JointExchange.run(a:maps[0].1.page,b:maps[1].1.page,
                send:calls[0],listen:calls[1],preview:{journal(1)}) {v in
                try request.stepHeader(1,Array(v.prefix(16)),v,preview:true)
            }
        } else {
            journals=try JointExchange.runFixedGroup(maps.map {$0.1.page},slots:request.depth.rawValue,
                calls:calls,preview:journal,validateReceiver:request.preview,cancelled:{lease.cancelled(ids[0])})
        }
        for (_,control) in maps {guard control.close() else {throw invalid}}
        let traces=parallel ? ids.map {BufferTiming.Trace($0,blocks:blocks,collect:test)}:nil
        func transfer(_ i:Int,_ method:Int,_ sequence:UInt64,_ n:Int)throws->([UInt64],Data) {
            guard n==0 || n==PXIeFullBytes else {throw invalid}
            let reply=try roles[i].call(channels[i],cards[i],method,count:16,sequence:sequence)
            if n==0 {return (reply,Data())}
            let bytes=Data(bytes:addresses[i],count:n)
            if let traces {
                guard sequence<=request.pages,BufferTiming.size<=PXIeDepthMemoryBytes-n else {throw invalid}
                let proof=Data(bytes:addresses[i].advanced(by:n),count:BufferTiming.size)
                try traces[i].append(bytes,trace:proof,page:Int(sequence))
            }
            return (reply,bytes)
        }
        func unmap(_ i:Int)throws {
            try maps[i].0.finishDepth("After group input")
            guard try Chassis.driverBinding(ids[i].registryID)==ids[i].serviceID else {throw invalid}
        }
        if let diagnostic,let traces {
            diagnostic(try request.measure(journals,traces:traces,verify:verify,transfer:transfer,unmap:unmap))
            return nil
        }
        return try request.receive(journals,parallel:parallel,traces:traces,verify:verify,
            transfer:transfer,unmap:unmap,progress:{i,page,total in progress(ids[i],page,total)})
    }

    /// Both timed tests and continuous output reserve only the emitting card.
    /// Continuous output uses the Live owner's existing heartbeat and stop path.
    func moduleSquare(stop:StreamStop,lease:FleetCoordinator.Lease,
                      continuous:SquareLease?=nil,panel:Bool=true)throws {
        guard let module,lease.operation == .liveReference,lease.devices==[module],
              !stop.requested,!lease.cancelled(module) else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false)
        guard scan.fleetDevices().contains(where:{$0.id==module && $0.passiveSquare}),
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        let control=try RingMapping(conn,payload:false)
        let beat=continuous ?? SquareLease(module.label)
        defer {beat.detach();control.close()}
        try beat.attach(control)
        try lease.beginTransfer(module)
        guard !stop.requested,!lease.cancelled(module) else {return}
        lease.onStop(module) {beat.stop()}
        var timer:DispatchSourceTimer?
        if continuous==nil {
            let deadline=DispatchTime.now() + .seconds(4)
            // The signed CLI blocks the main queue. Keep the GUI watchdog on
            // that queue so a stalled window stops renewing its heartbeat.
            let pulse=DispatchSource.makeTimerSource(queue:panel ? .main:.global(qos:.userInitiated))
            pulse.schedule(deadline:.now(),repeating:.milliseconds(40))
            pulse.setEventHandler {
                if stop.requested || lease.cancelled(module) || DispatchTime.now() >= deadline {beat.stop()}
                else {
                    _=beat.renew {
                        // Only acknowledge the driver lease. Actual output
                        // voltage still needs a separate input measurement.
                        if !panel {FileHandle.standardError.write(Data("PFI1_ACTIVE \(module.label)\n".utf8))}
                    }
                }
            }
            pulse.resume()
            timer=pulse
            DispatchQueue.global(qos:.userInitiated).asyncAfter(deadline:deadline) {beat.stop()}
        }
        defer {timer?.cancel()}
        let result=try call(conn,card,PXIePFI1Continuous,count:1)
        beat.detach()
        guard result==[module.registryID],control.close(),
              try Chassis.driverBinding(module.registryID)==module.serviceID,
              try Chassis.scan().fleetDevices().contains(where:{$0.id==module && $0.passiveSquare})
        else {throw SD200Plan.changed}
    }

    func panelOutput(_ source:PanelOutput.Source,stop:StreamStop,lease:FleetCoordinator.Lease,
                     panel:Bool)throws->PanelOutput {
        guard let module,lease.operation == .liveReference,lease.devices==[module],!lease.cancelled(module)
        else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false),p=card.probe
        let previous=p["PanelOutputRound"] ?? 0,ordinal=p["LiveRefOrdinal"] ?? 0
        guard scan.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && $0.supportsPanelOutput}),
              (0..<Int(UInt32.max)).contains(previous),let token=PanelOutput.token(source,previous+1),
              p["PCICommand"]==0,(p["PanelOutputInFlight"] ?? 0)==0,
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed,!lease.cancelled(module) else {throw SD200Plan.changed}
        let words:[UInt64]
        do {
            let control=try RingMapping(conn,payload:false)
            let beat=SquareLease(module.label)
            defer {beat.detach();control.close()}
            try beat.attach(control)
            try lease.beginTransfer(module)
            // A stalled GUI must not leave the pin driven. The CLI blocks its
            // main queue in the synchronous method, so it has a separate timer.
            let timer=DispatchSource.makeTimerSource(queue:panel ? .main:.global(qos:.userInitiated))
            timer.schedule(deadline:.now(),repeating:.milliseconds(40),leeway:.milliseconds(5))
            timer.setEventHandler {
                if stop.requested || lease.cancelled(module) {beat.stop()}
                else {_=beat.renew()}
            }
            timer.resume()
            defer {timer.cancel()}
            if stop.requested || lease.cancelled(module) {beat.stop()}
            words=try call(conn,card,PXIePanelOutput,count:Int(PXIePanelWords),sequence:token)
            beat.detach()
            guard control.close() else {throw PanelOutput.invalid}
        }
        let receipt=try PanelOutput(words,id:module,source:source,round:previous+1,afterOrdinal:ordinal)
        let updated=try Chassis.scan(),next=try updated.fleetEndpoint(module).probe
        guard try Chassis.driverBinding(module.registryID)==module.serviceID,
              updated.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable}),
              ["RollingRound","LiveRefOrdinal","LiveRefReference","LiveRefVerifiedThrough","LiveRefInFlight",
               "TemperatureRound","ClockInputRound"].allSatisfy({p[$0]==next[$0]}),
              receipt.matches(next) else {throw PanelOutput.invalid}
        return receipt
    }

    func adcTone(lease:FleetCoordinator.Lease,extend:Bool,stop:StreamStop?=nil)throws->ADCSurvey {
        guard let module,lease.operation == .liveReference,lease.devices==[module],!lease.cancelled(module)
        else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false),p=card.probe
        let previous=p["ToneRound"] ?? 0,ordinal=p["LiveRefOrdinal"] ?? 0
        guard scan.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable &&
                  !$0.liveRefPending && $0.supportsInternalACFront}),
              p["ToneProtocol"]==PXIeToneVersion,(p["ToneInFlight"] ?? 0)==0,
              !extend || (p["ACBurstProtocol"]==PXIeACBurstVersion && previous<Int(UInt32.max)-1),
              previous==0 || p["ToneOK"]==1 && p["ToneRestored"]==1,
              (0..<Int(UInt32.max)).contains(previous),let token=ADCTone.token(previous+1),
              p["PCICommand"]==0,(p["LiveRefInFlight"] ?? 0)==0,
              (p["LiveRefVerifiedThrough"] ?? 0)==ordinal,
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw SD200Plan.changed}
        let table=try calibrationReport(conn,card,start:false)
        let setup=try ADCTone.Setup(table,id:module)
        guard !lease.cancelled(module),table.card==name,stop?.requested != true else {throw SD200Plan.changed}
        try lease.beginTransfer(module)
        func read(_ selector:Int,_ ticket:UInt64,_ count:Int,_ page:Int?=nil)throws->([UInt64],[UInt32]) {
            guard !lease.cancelled(module) else {throw SD200Plan.changed}
            var input=[Self.api,card.registryID,ticket]
            if let page {input.append(UInt64(page))}
            var words=[UInt64](repeating:0,count:count)
            var n=UInt32(count),bytes=Int(PXIeToneBytes)
            var data=[UInt32](repeating:0,count:bytes/4)
            let rc=data.withUnsafeMutableBytes { raw in
                IOConnectCallMethod(conn,UInt32(selector),input,UInt32(input.count),nil,0,
                                    &words,&n,raw.baseAddress,&bytes)
            }
            guard rc==KERN_SUCCESS else {throw error("ADC tone inspection failed. Check module recovery before use",rc)}
            guard n==count,bytes==PXIeToneBytes else {throw ADCTone.invalid}
            return (words,data)
        }
        func verify(_ matches:([String:Int])->Bool)throws {
            let updated=try Chassis.scan(),next=try updated.fleetEndpoint(module).probe
            guard !lease.cancelled(module),try Chassis.driverBinding(module.registryID)==module.serviceID,
                  updated.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && !$0.liveRefPending}),
                  ["RollingRound","LiveRefOrdinal","LiveRefReference","LiveRefVerifiedThrough","LiveRefInFlight",
                   "TemperatureRound","ClockInputRound","PanelOutputRound","ADCMapOrdinal"].allSatisfy({p[$0]==next[$0]}),
                  matches(next) else {throw SD200Plan.changed}
        }
        let (words,data)=try read(PXIeADCTone,token,PXIeToneWords)
        let screen=try ADCTone(words,payload:data,setup:setup,round:previous+1,afterOrdinal:ordinal)
        try verify(screen.matches)
        guard extend,screen.allSlotsCandidate,stop?.requested != true else {return ADCSurvey(screen:screen,burst:nil)}
        guard let ticket=ADCBurst.request(after:screen) else {throw ADCBurst.invalid}
        let (header,body)=try read(PXIeADCToneBurst,ticket,PXIeACBurstWords)
        let receipt=try ADCBurst(header,payload:body,setup:setup,screen:screen) {page in
            try read(PXIeADCTonePage,ticket,PXIeACPageWords,page)
        }
        try verify(receipt.matches)
        return ADCSurvey(screen:screen,burst:receipt)
    }

    func openClockBridge(_ q:SyncPulseIntent,index:Int,scan:Chassis,front:StreamFrontPlan,
                         lease:FleetCoordinator.Lease)throws->ClockBridgeConnection {
        guard q.paired,module==q.id,case .sharedReference(let a,let b)=lease.operation,
              lease.devices==[a,b],q.id==(q.role==1 ? a:b),!lease.cancelled(a),!lease.cancelled(b)
        else {throw SD200Plan.changed}
        let card=try target(scan,cold:false)
        try q.matches(card.probe,after:index-1)
        let profile=try front.captureProfile(name,Self.id(card),binding:q.id.serviceID,row:card.probe)
        guard let scale=profile.clockPhase,let bounds=profile.tdc,let hash=front.table.sha256,
              hash.utf8.count==64,card.probe["LivePhaseZero"]==scale.zero,
              card.probe["LivePhaseStepAS"]==scale.stepAS,
              try Chassis.driverBinding(q.id.registryID)==q.id.serviceID else {throw SD200Plan.changed}
        let pilot=try OscillatorReceipt.target(scale,current:scale.zero,fs:q.role==2 ? 100000:0)
        if q.step==4 {
            guard card.probe["LivePhasePrevious"]==q.code,card.probe["LivePhaseWrites"]==0,
                  card.probe["LivePhaseAmount"]==200000,q.role==2 || q.code==scale.zero
            else {throw SD200Plan.changed}
        } else if q.step==6 {
            guard let prior=card.probe["LivePhasePrevious"],let word=card.probe["LivePhaseAmount"],
                  (184000...216000).contains(word),q.role==2 ? word != 200000:word==200000 && prior==scale.zero,
                  q.code==(try OscillatorReceipt.target(scale,current:prior,fs:word-200000)),
                  abs((q.code-prior)*scale.stepAS-(word-200000)*1000)<=scale.stepAS
            else {throw SD200Plan.changed}
        } else if q.step==3 {
            guard card.probe["LivePhasePrevious"]==pilot,let word=card.probe["LivePhaseAmount"],
                  (0...400000).contains(word),q.role==2 || word==200000,
                  q.code==(try OscillatorReceipt.target(scale,current:pilot,fs:word-200000))
            else {throw SD200Plan.changed}
        } else if q.code != (q.step==2 ? pilot:scale.zero) {throw SD200Plan.changed}
        let token=try q.token(index)
        let conn=try connection(card)
        do {
            guard try query(conn,card).consumed else {throw SD200Plan.changed}
            return try ClockBridgeConnection(conn,hash:hash,bounds:bounds) {
                try self.call(conn,card,PXIeSyncPulse,count:16,sequence:token)
            }
        } catch {
            IOServiceClose(conn)
            throw error
        }
    }
    func measureSyncPulse(_ q:SyncPulseIntent,peer:SyncPulseIntent,count:Int,
                          front:StreamFrontPlan,lease:FleetCoordinator.Lease)throws->SyncPulseReport {
        guard let module,module==q.id,case .sharedReference(let tx,let rx)=lease.operation,
              lease.devices==[tx,rx],module==(q.role==1 ? tx:rx),peer.id==(q.role==1 ? rx:tx),
              q.role != peer.role,q.sessionUS==peer.sessionUS,q.readyUS==peer.readyUS,q.step==peer.step,
              (1...64).contains(count),q.cursor<=64-count else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false)
        try q.matches(card.probe,after:q.cursor)
        try peer.matches(scan.fleetEndpoint(peer.id).probe,after:peer.cursor)
        let frontProfile=try front.captureProfile(name,Self.id(card),binding:module.serviceID,row:card.probe)
        guard let scale=frontProfile.clockPhase,let bounds=frontProfile.tdc,let hash=front.table.sha256,
              hash.utf8.count==64,card.probe["LivePhaseZero"]==scale.zero,
              card.probe["LivePhaseStepAS"]==scale.stepAS,
              q.code==(try OscillatorReceipt.target(scale,current:scale.zero,fs:q.step==2 && q.role==2 ? 100000:0)),
              try Chassis.driverBinding(module.registryID)==module.serviceID,
              try Chassis.driverBinding(peer.id.registryID)==peer.id.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw SD200Plan.changed}
        try lease.beginTransfer(module)
        var samples=[SyncPulseReading]()
        for index in (q.cursor+1)...(q.cursor+count) {
            guard !lease.cancelled(tx),!lease.cancelled(rx) else {throw SD200Plan.changed}
            let words=try call(conn,card,PXIeSyncPulse,count:16,sequence:q.token(index))
            let r=try SyncPulseReading(words,intent:q,index:index,bounds:bounds,
                                       after:samples.last?.reference ?? q.reference)
            let after=try Chassis.scan(),p=try after.fleetEndpoint(module).probe
            try q.matches(p,after:index)
            try peer.matches(after.fleetEndpoint(peer.id).probe,after:peer.cursor)
            guard r.matches(p,q),samples.isEmpty || samples.last?.armEcho==r.armEcho else {
                throw SyncPulseIntent.invalid
            }
            samples.append(r)
        }
        return SyncPulseReport(id:module,tableSHA256:hash,phaseStep:q.step,phaseSequence:q.sequence,
            dacCode:q.code,role:q.role,lower:bounds.lowerBound,upper:bounds.upperBound,samples:samples)
    }
    func applyLivePhase(_ q:LivePhaseIntent,front:StreamFrontPlan,
                        lease:FleetCoordinator.Lease)throws->LivePhaseReceipt {
        guard let module,module==q.id,!lease.cancelled(module) else {throw SD200Plan.changed}
        switch lease.operation {
        case .sharedReference(let tx,let rx):
            guard lease.devices==[tx,rx],module==(q.role==1 ? tx:rx),!lease.cancelled(tx),!lease.cancelled(rx)
            else {throw SD200Plan.changed}
        case .liveReference where q.action == .home && lease.devices==[module]:
            break
        default:throw SD200Plan.changed
        }
        let scan=try Chassis.scan(),card=try target(scan,cold:false),p=card.probe
        try q.validate(p)
        let profile=try front.captureProfile(name,Self.id(card),binding:module.serviceID,row:p)
        guard let scale=profile.clockPhase,let hash=front.table.sha256,
              scan.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && $0.supportsLivePhase}),
              p["LivePhaseCode"].map({$0==q.previous}) != false,
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed,!lease.cancelled(module) else {throw SD200Plan.changed}
        try lease.beginTransfer(module)
        let words=try call(conn,card,PXIeLivePhase,count:16,sequence:q.token)
        let report=try LivePhaseReceipt(words,intent:q,phase:scale,hash:hash)
        let after=try Chassis.scan(),next=try after.fleetEndpoint(module).probe
        guard try Chassis.driverBinding(module.registryID)==module.serviceID,next["PCICommand"]==0,
              after.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && $0.supportsLivePhase}),
              ["LiveRefOrdinal","LiveRefReference","LiveRefVerifiedThrough","LiveRefInFlight","LiveBusHit",
               "LiveBusReadyUS","LiveBusListener","RollingRound"].allSatisfy({p[$0]==next[$0]}),
              report.matches(next) else {throw OscillatorReceipt.invalid}
        return report
    }
    func temperature(lease:FleetCoordinator.Lease,first:inout Bool)throws->BoardTemperature {
        guard let module,lease.operation == .liveReference,lease.devices==[module],!lease.cancelled(module)
        else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false),p=card.probe
        let previous=p["TemperatureRound"] ?? 0,ordinal=p["LiveRefOrdinal"] ?? 0
        guard scan.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && $0.supportsTemperature}),
              (0..<Int(UInt32.max)).contains(previous),let token=BoardTemperature.token(previous+1),
              p["PCICommand"]==0,(p["LiveRefInFlight"] ?? 0)==0,
              (p["LiveRefVerifiedThrough"] ?? 0)==ordinal,
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed,!lease.cancelled(module) else {throw SD200Plan.changed}
        if first {try lease.beginTransfer(module);first=false}
        let words=try call(conn,card,PXIeBoardTemperature,count:12,sequence:token)
        let receipt=try BoardTemperature(words,id:module,round:previous+1,afterOrdinal:ordinal)
        let updated=try Chassis.scan(),next=try updated.fleetEndpoint(module).probe
        guard try Chassis.driverBinding(module.registryID)==module.serviceID,
              updated.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable}),
              ["RollingRound","LiveRefOrdinal","LiveRefReference","LiveRefVerifiedThrough","LiveRefInFlight"]
                .allSatisfy({p[$0]==next[$0]}),
              receipt.matches(next) else {throw SD200Plan.changed}
        return receipt
    }

    func clockInput(_ q:ClockCheck.Request,lease:FleetCoordinator.Lease)throws->ClockCheck {
        guard let module,lease.operation == .liveReference,lease.devices==[module] else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false)
        guard scan.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && $0.supportsClockCheck}),
              card.probe["PCICommand"]==0,(card.probe["LiveRefInFlight"] ?? 0)==0,
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw SD200Plan.changed}
        try lease.beginTransfer(module)
        let words=try call(conn,card,PXIeClockInput,count:16,sequence:q.token)
        let receipt=try ClockCheck(words,id:module,request:q)
        let updated=try Chassis.scan(),p=try updated.fleetEndpoint(module).probe
        guard try Chassis.driverBinding(module.registryID)==module.serviceID,
              updated.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && $0.supportsClockCheck}),
              ["RollingRound","LiveRefOrdinal","LiveRefReference","LiveRefInFlight"].allSatisfy({card.probe[$0]==p[$0]}),
              receipt.matches(p) else {throw SD200Plan.changed}
        return receipt
    }

    /// A single MR connection at every supported depth. Keep the legacy
    /// compact receiver only for older drivers and special trigger modes.
    func liveStream(_ settings:LiveRefSettings,buffer:RecordRing.Buffer = .circular,lease:FleetCoordinator.Lease,
                    stop:StreamStop,receive:(RecordRing.Update)throws->Bool) throws {
        guard buffer.total(settings.points) != nil,!settings.paged || RecordRing.supports(settings) else {throw SD200Plan.changed}
        var first=true,totals=RecordRing.Counters(),restarts=RecordRing.Restarts()
        while RecordRing.supports(settings),!stop.requested,!lease.cancelled(settings.id) {
            let before=totals.received
            guard let rest=buffer.remaining(before,points:settings.points) else {return}
            guard let end=try liveRecords(settings,buffer:rest,lease:lease,stop:stop,first:&first,base:totals,
                                          receive:{try receive(.records($0,$1))}) else {break}
            totals=end.counters
            guard end.again,!stop.requested,!lease.cancelled(settings.id) else {return}
            totals.restarts+=1
            if !restarts.permits(received:totals.received-before,at:ProcessInfo.processInfo.systemUptime) {
                // Retain the short circular history through a change of
                // rearm method. A nonempty fill stays on its original arm.
                guard !settings.paged && settings.io.oneChannel==nil && (buffer.policy == .circular || totals.received==0) else {
                    throw ScopeError("The trigger engine stopped after \(totals.received) records and could not be restarted (\(end.summary.code)). The captured records were kept")
                }
                guard try receive(.softwareRearm(end.summary.code)) else {return}
                break
            }
        }
        guard !stop.requested,!lease.cancelled(settings.id) else {return}
        // A two-input Live session cannot take over a four-core ring.
        guard settings.io.oneChannel==nil else {throw SD200Plan.changed}
        guard !settings.paged else {throw ScopeError("Long records require a driver with multi-record depth support")}
        var held=0
        let capacity=buffer.capacity(settings.points)
        try liveRefSession(settings,lease:lease,stop:stop,first:&first,calibration:nil) {frame in
            if frame.hit {held+=settings.segments}
            return try receive(.frame(frame)) && (buffer.policy == .circular || held<capacity)
        }
    }

    /// One multi-record request on its own connection. Returns nil without
    /// contacting the card if this driver or module does not offer it.
    func liveRecords(_ settings:LiveRefSettings,buffer:RecordRing.Buffer,lease:FleetCoordinator.Lease,stop:StreamStop,
                             first:inout Bool,base:RecordRing.Counters,group:RecordGroupExchange?=nil,quadReference:Bool=false,
                             receive:([LiveRefFrame],RecordRing.Counters)throws->Bool) throws
        -> (summary:RecordRing.Summary,counters:RecordRing.Counters,again:Bool)? {
        guard let module,module==settings.id,name=="A",settings.grouped==(group != nil),
              group?.admits(settings,lease) ?? (lease.operation == .liveReference && lease.devices==[module])
        else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false)
        let p=card.probe
        guard p["MultiRecordProtocol"]==Int(PXIeRecordRingProtocol),p["PassiveTriggerProtocol"]==1,
              buffer.policy == .circular || p["MultiRecordPolicyProtocol"]==Int(PXIeRecordRingPolicyProtocol),
              let memory=RecordRing.Memory(p),
              !settings.paged || (memory == .mib2048 &&
                  p["MultiRecordDepthProtocol"]==Int(PXIeRecordRingDepthProtocol) &&
                  p["MultiRecordPolicyProtocol"]==Int(PXIeRecordRingPolicyProtocol)) else {return nil}
        let passive=SD200Target.passiveReady(p)
        guard !quadReference || (p["QuadReferenceProtocol"]==Int(PXIeQuadReferenceProtocol) &&
                  QuadReference.accepts(settings) && buffer==QuadReference.buffer && group==nil),
              settings.matchesFront(p),memory==buffer.memory,
              settings.io.divider==1 || p[passive ? "PassiveRateProtocol":"PreparedRateProtocol"]==1,
              !settings.freePosition || p["FreePositionProtocol"]==PXIeFreePositionProtocol,
              !settings.io.needsIO2 || p["LiveIOProtocol"]==2,
              (p["MultiRecordInFlight"] ?? 0)==0,(p["LiveRefInFlight"] ?? 0)==0,
              let device=scan.fleetDevices().first(where:{$0.id==module && $0.liveRefAvailable}),
              try Chassis.driverBinding(module.registryID)==module.serviceID,
              let prior=UInt64(exactly:p["LiveRefReference"] ?? 0) else {throw SD200Plan.changed}
        let ordinal=p["LiveRefOrdinal"] ?? 0
        guard (0..<Int(UInt32.max)-1).contains(ordinal),
              ordinal==0 ? prior==0:(p["LiveRefReady"]==1 && p["LiveRefRestored"]==1 && p["LiveRefRetained"]==0 &&
                p["LiveRefReference"] != nil) else {throw SD200Plan.changed}
        if !passive && settings.io.oneChannel==nil && !(p["RoutedLoadProtocol"]==1 && (settings.loadMask != 0 || settings.io.bus != nil)) {
            // The normal MR selector is passive-only. No connection has
            // been opened yet. liveRefSession rechecks the prepared front.
            guard first,base == .init(),group==nil,!quadReference,
                  RecordRing.usesPreparedReceiver(settings,on:device) else {throw SD200Plan.changed}
            return nil
        }
        let profile:TomicProfile
        if passive {
            let (table,trim)=try passiveCalibration(card,binding:module.serviceID)
            guard let resolved=StreamPreviewScale.passiveProfile(table,trim:trim,binding:module.serviceID,row:p)
            else {throw StreamFrontPlan.invalid}
            profile=resolved
        } else {
            profile=try captureFront(card,binding:module.serviceID).qualified()
        }
        if let correction=settings.correction {
            guard LiveRefAlignmentCache.load(module,source:settings.source,hash:profile.sha256,bandMHz:settings.io.bandMHz,
                                             steps:settings.steps,quadInput:settings.io.oneChannel?.input)==correction
            else {throw LiveRefAlignment.invalid}
        }
        let decoder=try RecordRing.Decoder(LiveRefDecoder(settings,profile:profile,binding:module.serviceID),
                                           ordinal:ordinal+1,prior:prior,buffer:buffer,base:base,reference:quadReference)
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw SD200Plan.changed}
        // The driver ties the ring to both mappings of a passive receiver.
        let data=try RingMapping(conn,payload:true,depth:true,full:true,refData:true)
        defer {data.close()}
        let control=try RingMapping(conn,payload:false,refControl:true)
        defer {control.close()}
        let ring=try RingMapping(conn,payload:true,records:true)
        defer {ring.close()}
        guard let memory=UnsafeRawPointer(bitPattern:UInt(ring.address)),
              let word=UnsafeMutablePointer<PXIeLiveRefControl>(bitPattern:UInt(control.address)),
              ring.address%64==0,try target(Chassis.scan(),cold:false)==card else {throw SD200Plan.changed}
        let cancellation=group?.parent ?? stop
        lease.onStop(module) {cancellation.request()}
        try stop.attach(word)
        defer {stop.detach()}
        guard !stop.requested,!cancellation.requested,!lease.cancelled(module) else {throw CancellationError()}
        try group?.prepare(settings,ordinal:ordinal+1,control:word)
        if first {try lease.beginTransfer(module);first=false}
        let end:(summary:RecordRing.Summary,counters:RecordRing.Counters,again:Bool)
        do {
            end=try RecordRing.drain(decoder,ring:memory,control:word,poll:group.map {g in
                {h,c in try g.poll(settings,h,c)}
            },call:{
                try self.call(conn,card,Int(PXIeMultiRecord),count:Int(PXIeRecordRingWords),sequence:decoder.ticket,
                              route:settings.recordRoute,recordPoints:settings.paged ? settings.points:nil,quadReference:quadReference)
            },receive:receive)
        } catch let unarmed as OneChannel.Unarmed {
            let updated=try Chassis.scan(),new=try updated.fleetEndpoint(module).probe
            guard let one=settings.io.oneChannel,group?.plan.bus==nil,settings.matchesFront(new),
                  FleetNative.failure(new)==nil,
                  updated.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable}),
                  try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
            let reason=try one.restoredRefusal(unarmed.words,id:module,key:settings.io.key,ordinal:ordinal+1,
                                                before:p,after:new)
            throw reason
        }
        let after=try Chassis.scan().fleetEndpoint(module).probe
        guard end.summary.verified(after,ordinal:ordinal+1,buffer:buffer),FleetNative.failure(after)==nil,
              (after["QuadReferenceTag"] ?? 0)==(quadReference ? Int(PXIeQuadReferenceTag):0),
              !quadReference || end.summary.stoppedBeforeArm ||
                  (after["QuadReferenceSelected"]==1 && after["QuadReferenceReleased"]==1),
              settings.io.oneChannel?.verifiedCapture(after,settings.io.key,streaming:true) ?? true,
              settings.io.oneChannel==nil || (settings.matchesFront(after) &&
                  after["MultiRecordProof"]==PXIeRecordRingIdleProof &&
                  after["MultiRecordEnd"]==end.summary.end.rawValue),
              !settings.paged || (after["MultiRecordPoints"]==settings.points &&
                  after["MultiRecordSlots"]==decoder.slots && after["MultiRecordRequested"]==decoder.total),
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        if settings.io.oneChannel != nil,end.summary.end == .failed || end.summary.end == .abandoned {
            // No automatic converter transition after a failed or abandoned
            // session. A new user request is needed even after clean release.
            throw OneChannel.Failure.stopped(end.summary.code)
        }
        if let group {
            try group.verify(settings,ordinal:ordinal+1,stamp:memory.assumingMemoryBound(to:PXIeRecordRingHeader.self).pointee.group,
                             end:end.summary)
            guard after["MultiRecordGroupRole"]==Int(settings.io.bus?.rawValue ?? 0),
                  after["MultiRecordGroupHoldoff"]==Int(settings.comparatorTicks) else {throw SD200Plan.changed}
        }
        return end
    }

    /// Keep ownership across STOP/rearm cycles. The selector is synchronous,
    /// so cancellation prevents a new arm without tearing down an active map.
    func liveReference(_ settings:LiveRefSettings,lease:FleetCoordinator.Lease,stop:StreamStop,
                       calibration:LiveRefCalibrationRun?=nil,
                       board:NativeBoardCalibration?=nil,bus:LiveBusExchange?=nil,
                       receive:(LiveRefFrame)throws->Bool) throws {
        // One lease, one beginTransfer, disjoint mappings per DC level.
        // The device must have released each parked front and control
        // page before the next point or comparator may begin.
        var first=true
        guard bus==nil || (board==nil && calibration==nil) else {throw SD200Plan.changed}
        guard let board else {
            try liveRefSession(settings,lease:lease,stop:stop,first:&first,
                               calibration:calibration,bus:bus,receive:receive)
            return
        }
        guard calibration==nil,settings==board.first,settings.id==module,
              let bound=try Chassis.scan().fleetDevices().first(where:{$0.id==module}),
              bound.supportsInternalCal,bound.front==settings.io.frontPreset,bound.liveRefAvailable else {throw SD200Plan.changed}
        let id=settings.id
        guard !stop.requested,!lease.cancelled(id) else {throw SD200Plan.changed}
        let before=bound.supportsTemperature ? try temperature(lease:lease,first:&first):nil
        for i in 0..<LiveRefDC.count {
            guard !stop.requested,!lease.cancelled(id),let request=LiveRefDC.request(id,i,bandMHz:board.bandMHz)
            else {throw LiveRefDC.Rejected(measurement:i+1)}
            var received:LiveRefFrame?
            try liveRefSession(request,lease:lease,stop:stop,first:&first,calibration:nil) {f in
                guard received==nil else {throw LiveRefFrame.invalid}
                received=f
                return false
            }
            guard let frame=received,!stop.requested,!lease.cancelled(id) else {
                throw LiveRefDC.Rejected(measurement:i+1)
            }
            try board.append(frame)
            guard try receive(frame) else {return}
        }
        try board.verifyADC()
        if board.full {
            for source in NativeBoardCalibration.sources {
                guard !stop.requested,!lease.cancelled(id) else {throw LiveRefAlignment.invalid}
                let test=LiveRefCalibrationRun(id,source:source,bandMHz:board.bandMHz)
                try liveRefSession(test.first,lease:lease,stop:stop,first:&first,
                                   calibration:test,receive:receive)
                guard let result=test.result,!stop.requested,!lease.cancelled(id) else {throw LiveRefAlignment.invalid}
                try board.append(result)
            }
        }
        if let before {
            guard !stop.requested,!lease.cancelled(id) else {throw SD200Plan.changed}
            let after=try temperature(lease:lease,first:&first)
            try board.bracket(before,after)
        }
    }

    private final class CoreTrial {
        let setup:ADCMap.Setup
        let step,ordinal:Int
        var receipt:ADCMap.Receipt?
        init(_ setup:ADCMap.Setup,step:Int,ordinal:Int) {
            self.setup=setup;self.step=step;self.ordinal=ordinal
        }
    }

    /// Both phases stay under one device lease. No map transfer follows
    /// an absent, clipped or unverified source. Before each new arm STOP
    /// can prevent the next step. A started restoration must always finish.
    func adcBalance(lease:FleetCoordinator.Lease,stop:StreamStop,
                    progress:(Int)->Void)throws->ADCBalance? {
        guard let module,!stop.requested,
              try Chassis.scan().fleetDevices().contains(where:{
                  $0.id==module && $0.liveRefAvailable && $0.supportsADCBalance
              }) else {throw SD200Plan.changed}
        let survey=try adcTone(lease:lease,extend:true,stop:stop)
        return try ADCBalance.inspect(survey,stopped:{stop.requested || lease.cancelled(module)}) {burst in
            progress(0)
            return try mapSteps(lease:lease,stop:stop,prior:burst,progress:progress)
        }
    }

    func adcMap(lease:FleetCoordinator.Lease,stop:StreamStop)throws->ADCMap {
        guard let answer=try mapSteps(lease:lease,stop:stop,prior:nil,progress:{_ in})
        else {throw ADCMap.invalid}
        return answer
    }

    private func mapSteps(lease:FleetCoordinator.Lease,stop:StreamStop,prior:ADCBurst?,
                          progress:(Int)->Void)throws->ADCMap? {
        guard let module,lease.operation == .liveReference,lease.devices==[module],
              !lease.cancelled(module),!stop.requested else {throw SD200Plan.changed}
        let scan=try Chassis.scan(),card=try target(scan,cold:false),p=card.probe
        let firstOrdinal=p["LiveRefOrdinal"] ?? 0
        guard scan.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable && $0.supportsInternalACFront}),
              (0...(Int(UInt32.max)-PXIeADCMapSteps)).contains(firstOrdinal),
              p["ADCMapProtocol"]==PXIeADCMapVersion,(p["ADCMapInFlight"] ?? 0)==0,
              p["PCICommand"]==0,(p["LiveRefInFlight"] ?? 0)==0,
              (p["LiveRefVerifiedThrough"] ?? 0)==firstOrdinal,
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        let front=try captureFront(card,binding:module.serviceID)
        let setup=try ADCMap.Setup(front.table,id:module)
        if let prior {
            guard prior.matches(p),prior.envelope.id==module,prior.envelope.tableSHA256==setup.digest,
                  prior.envelope.afterOrdinal==firstOrdinal,prior.envelope.allSlotsCandidate
            else {throw ADCMap.invalid}
        }
        // The short screen has already called beginTransfer on this lease.
        var first=prior==nil,rows=[ADCMap.Measurement]()
        for step in 1...PXIeADCMapSteps {
            if stop.requested {return nil}
            guard let q=ADCMap.request(module,step),!lease.cancelled(module)
            else {throw ADCMap.invalid}
            let trial=CoreTrial(setup,step:step,ordinal:firstOrdinal+step)
            try liveRefSession(q,lease:lease,stop:stop,first:&first,calibration:nil,core:trial) {frame in
                guard frame.settings==q,frame.hit,frame.ordinal==trial.ordinal,frame.segment==0,
                      frame.pair==nil,frame.tableSHA256==setup.digest,let r=trial.receipt
                else {throw ADCMap.invalid}
                rows.append(try ADCMap.Measurement(r,reference:frame.reference,samples:frame.bytes))
                return false
            }
            guard rows.count==step else {throw ADCMap.invalid}
            progress(step)
        }
        return try ADCMap(rows,setup:setup)
    }

    private func coreCapture(_ conn:io_connect_t,_ card:Endpoint,_ trial:CoreTrial,
                             ticket:UInt64)throws->[UInt64] {
        guard let tag=ADCMap.token(trial.step),trial.receipt==nil else {throw ADCMap.invalid}
        let input=[Self.api,card.registryID,ticket,tag]
        var reply=[UInt64](repeating:0,count:16)
        var n=UInt32(reply.count),bytes=Int(PXIeADCMapBytes)
        var output=[UInt64](repeating:0,count:bytes/8)
        let rc=output.withUnsafeMutableBytes { raw in
            IOConnectCallMethod(conn,UInt32(PXIeADCMap),input,UInt32(input.count),nil,0,
                                &reply,&n,raw.baseAddress,&bytes)
        }
        guard rc==KERN_SUCCESS else {throw error("ADC mapping stopped at step \(trial.step). Check module recovery before use",rc)}
        guard n==16,bytes==PXIeADCMapBytes else {throw ADCMap.invalid}
        trial.receipt=try ADCMap.Receipt(output,setup:trial.setup,step:trial.step,ordinal:trial.ordinal)
        return reply
    }

    private func liveRefSession(_ settings:LiveRefSettings,lease:FleetCoordinator.Lease,stop:StreamStop,
                       first:inout Bool,calibration:LiveRefCalibrationRun?,core:CoreTrial?=nil,bus:LiveBusExchange?=nil,
                       receive:(LiveRefFrame)throws->Bool) throws {
        guard let module,module==settings.id,name=="A",settings.choice != nil else {throw SD200Plan.changed}
        if let bus {
            let plan=bus.plan
            guard lease.operation == .sharedReference(plan.source.id,plan.listener.id),lease.devices==plan.devices,
                  core==nil,calibration==nil,settings.io.bus != nil,
                  settings==plan.source || settings==plan.listener else {throw SD200Plan.changed}
        } else {
            guard settings.io.bus==nil,lease.operation == .liveReference,lease.devices==[module]
            else {throw SD200Plan.changed}
        }
        let scan=try Chassis.scan(),card=try target(scan,cold:false)
        let p=card.probe,epoch=p["RollingRound"] ?? 0
        let automatic=p["PassiveTriggerProtocol"]==1 && SD200Target.passiveReady(p)
        guard pxieExtendedTriggerDivider(UInt32(clamping:settings.io.divider))==0 || p["ExtendedTriggerRateProtocol"]==1 else {throw LiveRefFrame.invalid}
        guard settings.io.divider==1 || p[automatic ? "PassiveRateProtocol":"PreparedRateProtocol"]==1,
              !settings.freePosition || p["FreePositionProtocol"]==PXIeFreePositionProtocol,
              settings.matchesFront(p),!automatic || (core==nil && calibration==nil &&
                  (bus==nil || LiveRefSettings.automaticBus(p))),
              settings.io.bandwidth==20 || (p["LiveBandProtocol"]==1 &&
                ((calibration==nil && settings.io.dcSlot==nil && settings.correction==nil) ||
                    (p["VolatileBandCalProtocol"]==1 && p["VolatileCalProtocol"]==1)))
        else {throw SD200Plan.changed}
        if settings.io.needsIO2,p["LiveIOProtocol"] != 2 {throw SD200Plan.changed}
        if bus != nil,p["LiveBusProtocol"] != Int(PXIeLiveBusProtocol) {throw SD200Plan.changed}
        if settings.io.clockPilot || settings.io.stepPilot {
            if settings.io.stepPilot && p["LiveStepPilotProtocol"] != PXIeLiveStepPilotProtocol {throw SD200Plan.changed}
            guard bus != nil,p["LivePilotProtocol"]==PXIeLivePilotProtocol,p["LivePhaseActive"]==1,
                  p["LivePhaseRole"]==1,(1...3).contains(p["LivePhaseStep"] ?? 0),
                  p["LivePhaseFailure"]==0,p["LivePhaseRestored"]==1 else {throw SD200Plan.changed}
        }
        if let q=settings.io.clockInput {
            guard q.qualified(p),calibration==nil else {throw ClockCheck.unqualified}
        }
        if let one=settings.io.oneChannel {
            guard OneChannel.supported(p),!settings.diagnostic ||
                    (!automatic && p["OneStepProtocol"]==Int(PXIeOneStepProtocol)),
                  bus==nil,core==nil,calibration==nil || (settings.diagnostic && settings.traverse &&
                    calibration?.oneChannel==one && settings.input==one.input)
            else {throw OneChannel.Failure.unsupported}
        }
        guard scan.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable}),
              let priorValue=UInt64(exactly:p["LiveRefReference"] ?? 0),
              try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        var prior=priorValue,ordinal=p["LiveRefOrdinal"] ?? 0
        guard (0..<Int(UInt32.max)).contains(ordinal),
              ordinal==0 ? prior==0 : (p["LiveRefReady"]==1 && p["LiveRefRestored"]==1 &&
                p["LiveRefRetained"]==0 && p["LiveRefReference"] != nil) else {throw SD200Plan.changed}
        let profile:TomicProfile
        if automatic {
            let (table,trim)=try passiveCalibration(card,binding:module.serviceID)
            guard let resolved=StreamPreviewScale.passiveProfile(table,trim:trim,binding:module.serviceID,row:p)
            else {throw StreamFrontPlan.invalid}
            profile=resolved
        } else {
            profile=try captureFront(card,binding:module.serviceID).qualified()
        }
        if let core {
            guard core.setup.id==module,core.setup.digest==profile.sha256,core.ordinal==ordinal+1,
                  settings==ADCMap.request(module,core.step),calibration==nil,
                  p["ADCMapProtocol"]==PXIeADCMapVersion,(p["ADCMapInFlight"] ?? 0)==0,
                  p["PCICommand"]==0,(p["LiveRefInFlight"] ?? 0)==0,
                  (p["LiveRefVerifiedThrough"] ?? 0)==ordinal,
                  core.step==1 || (p["ADCMapOrdinal"]==ordinal && p["ADCMapStep"]==core.step-1 &&
                                   p["ADCMapOK"]==1 && p["ADCMapRestored"]==1)
            else {throw ADCMap.invalid}
        }
        if let correction=settings.correction {
            guard LiveRefAlignmentCache.load(module,source:settings.source,hash:profile.sha256,bandMHz:settings.io.bandMHz,
                                             steps:settings.steps,quadInput:settings.io.oneChannel?.input)==correction
            else {throw LiveRefAlignment.invalid}
        }
        if let calibration {
            guard calibration.first==settings else {throw LiveRefAlignment.invalid}
        }
        var decoder=try LiveRefDecoder(settings,profile:profile,binding:module.serviceID,
            rolling:LiveRefRollingStop.preceding(p,version:Self.version))
        let conn=try connection(card)
        defer {IOServiceClose(conn)}
        guard try query(conn,card).consumed else {throw SD200Plan.changed}
        let trial=try RingMapping(conn,payload:true,depth:true,full:true,refData:true)
        try trial.finishDepth("Before Live REF")
        let map=try RingMapping(conn,payload:true,depth:true,full:true,refData:true)
        defer {map.close()}
        guard let address=UnsafeRawPointer(bitPattern:UInt(map.address)),
              try target(Chassis.scan(),cold:false)==card else {throw SD200Plan.changed}
        let selector=settings.diagnostic ? PXIeLiveRefSelfTest:PXIeLiveRef
        lease.onStop(module) {if let bus {bus.abort()} else {stop.request()}}
        let control=(settings.hold || settings.batch) ? try RingMapping(conn,payload:false,refControl:true):nil
        if let control {
            guard control.address+UInt64(PXIeRingPage)<=map.address ||
                  map.address+UInt64(PXIeLiveRefDataBytes)<=control.address,
                  let ptr=UnsafeMutablePointer<PXIeLiveRefControl>(bitPattern:UInt(control.address)) else {
                throw LiveRefFrame.invalid
            }
            try stop.attach(ptr)
        }
        var attached=control != nil
        func releaseControl() -> Bool {
            guard let control else {return true}
            if attached {stop.detach();attached=false}
            return control.close()
        }
        defer {_=releaseControl()}
        let initialOrdinal=ordinal
        // A later converter alignment can decline before ARM. Compare
        // against the last independently verified record in this sweep.
        var priorProbe=p
        var rejected:LiveRefAlignment.Rejected?
        while !stop.requested && !lease.cancelled(module) {
            let ticket=try decoder.settings.request(ordinal+1)
            guard try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
            if first {try lease.beginTransfer(module);first=false}
            if settings.batch {
                guard let control,let word=UnsafeMutablePointer<PXIeLiveRefControl>(bitPattern:UInt(control.address))
                    else {throw LiveRefFrame.invalid}
                if let bus {
                    guard ordinal==initialOrdinal else {throw LiveRefFrame.invalid}
                    if try !bus.join(settings) {break}
                    if settings.io.bus == .source,try !bus.permit(ordinal+1,word) {break}
                }
                let (frame,again)=try LiveRefDrain.run(decoder:decoder,control:word,address:address,
                    first:ordinal+1,prior:prior,stop:stop,bus:bus,call:{
                        try self.call(conn,card,selector,count:16,sequence:ticket,route:settings.route)
                    },receive:receive)
                let bound=try Chassis.scan().fleetEndpoint(module)
                guard frame.verified(bound.probe,epoch:epoch),FleetNative.failure(bound.probe)==nil,
                      try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
                prior=frame.lastReference
                ordinal=frame.ordinal
                if !again {break}
                continue
            }
            let reply:[UInt64]
            if let core {reply=try coreCapture(conn,card,core,ticket:ticket)}
            else {reply=try call(conn,card,selector,count:16,sequence:ticket,route:settings.route)}
            if let q=settings.io.clockInput,reply.count==16,reply[0]==UInt64(PXIeStampAPI),
               reply[2]==q.token,reply[15]==0x434c4b31 {
                let declined=try ClockCheck(reply,id:module,request:q,armReply:true)
                guard !declined.canArm,releaseControl() else {throw LiveRefFrame.invalid}
                try map.finishDepth("Before CLK IN arm")
                let updated=try Chassis.scan(),new=try updated.fleetEndpoint(module).probe
                guard declined.matches(new),new["LiveRefInFlight"]==0,
                      ["LiveRefReference","LiveRefOrdinal","RollingRound","LiveRefIO","LiveRefBatch"].allSatisfy({priorProbe[$0]==new[$0]}),
                      updated.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable}),
                      try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
                throw ClockCheck.Rejected(afterAlignment:declined.result == .armDrift)
            }
            if let one=settings.io.oneChannel,OneChannel.isRefusal(reply) {
                let cause=try one.refusal(reply,id:module,key:settings.io.key)
                guard releaseControl() else {throw LiveRefFrame.invalid}
                try map.finishDepth("Before one-channel arm")
                let updated=try Chassis.scan(),new=try updated.fleetEndpoint(module).probe
                guard new["LiveRefInFlight"]==0,new["OneChannelRestored"]==1,new["OneChannelVerified"]==0,
                      ["LiveRefReference","LiveRefOrdinal","RollingRound","LiveRefIO","LiveRefBatch"].allSatisfy({priorProbe[$0]==new[$0]}),
                      updated.fleetDevices().contains(where:{$0.id==module && $0.liveRefAvailable}),
                      try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
                throw cause
            }
            let groups=Int(reply[3]&0xffffffff)
            guard !settings.dual,groups==0 || groups==settings.points/2 else {throw LiveRefFrame.invalid}
            let bytes=(settings.headerWords+groups)*8
            guard bytes<=PXIeLiveRefTrailerOffset else {throw LiveRefFrame.invalid}
            let frame=try decoder.decode(reply,Data(bytes:address,count:bytes),ordinal:ordinal+1,
                                         prior:prior,stopRequested:stop.requested)
            let after=try Chassis.scan()
            let bound=try after.fleetEndpoint(module)
            if settings.io.oneChannel != nil,bound.probe["OneChannelVerified"]==1,
               let lanes=bound.probe["OneChannelLanes"],!OneChannel.aligned(lanes) {
                throw OneChannel.Failure.lanes(lanes)
            }
            guard frame.verified(bound.probe,epoch:epoch),FleetNative.failure(bound.probe)==nil,
                  try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
            if let core,core.receipt?.matches(bound.probe) != true {throw ADCMap.invalid}
            prior=frame.lastReference
            ordinal=frame.ordinal
            guard try receive(frame) else {break}
            if settings.io.clockInput != nil || (settings.io.oneChannel != nil && calibration==nil) {break}
            if let calibration {
                priorProbe=bound.probe
                let hash=profile.sha256
                do {
                    guard let next=try calibration.next(frame,hash:hash) else {break}
                    guard next.io==settings.io,next.input==settings.input,next.traverse,next.diagnostic,
                          next.route==settings.route else {throw LiveRefAlignment.invalid}
                    decoder=try LiveRefDecoder(next,profile:profile,binding:module.serviceID)
                } catch let cause as LiveRefAlignment.Rejected {
                    // Still demand a verified unmap and a valid binding.
                    rejected=calibration.rejection(ordinal-initialOrdinal,cause:cause)
                    break
                }
            } else if settings.diagnostic {break}
        }
        guard releaseControl() else {throw LiveRefFrame.invalid}
        try map.finishDepth("After Live REF")
        guard try Chassis.driverBinding(module.registryID)==module.serviceID else {throw SD200Plan.changed}
        if let rejected {throw rejected}
    }
}
#endif
