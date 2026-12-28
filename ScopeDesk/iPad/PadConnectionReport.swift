import Foundation
import IOKit

/// An allowlist for support reports. Never serialize an Endpoint, a full
/// probe dictionary, registry identifiers, bus addresses or a tunnel digest.
/// Diagnostic observations confer no authority to open a user client.
struct PadConnectionReport: Encodable, Sendable {
    struct Port: Encodable, Sendable {
        let port, channels, revision, generation, lanes, barBytes: Int?
        let resourced: Bool?
        let routeVisible, serviceVisible: Bool
        let driver, clientPolicy, survey, boundPort, identityStatus: Int?

        init(_ node: InstrumentStatus.Card) {
            port=node.port
            channels=node.channels
            revision=node.revision
            generation=node.generation
            lanes=node.lanes
            barBytes=node.barBytes
            resourced=node.resourced
            routeVisible=(node.switchID ?? 0)>0 && node.port != nil
            serviceVisible=(node.serviceID ?? 0)>0
            driver=node.probe["ProbeVersion"]
            clientPolicy=node.probe["iPadClientPolicy"]
            survey=node.probe["iPadSurvey"]
            boundPort=node.probe["ChassisPort"]
            identityStatus=node.probe["IDStatus"]
        }

        var link: String? {
            guard let generation, let lanes, generation>0, lanes>0 else {return nil}
            return "Gen\(generation) ×\(lanes)"
        }
        var linkOK: Bool {generation==1 && lanes==4}
        var barOK: Bool {resourced==true && barBytes==0x40000}

        func driverOK(capture:Bool) -> Bool {
            guard serviceVisible,channels==2,revision==0 else {return false}
            return capture
                ? driver==SD200Target.versionNumber && clientPolicy==1 && boundPort==port && identityStatus==1
                : driver==4 && survey==1 && clientPolicy==nil && identityStatus==0
        }
    }

    let format="ScopeDesk iPad link 1"
    let build=Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String
    let captureBuild=PadBinding.captureBuild
    let expectedDriver=PadBinding.captureBuild ? SD200Target.versionNumber:4
    let os=ProcessInfo.processInfo.operatingSystemVersionString
    let lastState: String
    let visibleControllers, visibleDigitizers: Int?
    let probeServices, otherTunnelFunctions: Int?
    let inventoryReadable, matchesLastScan, surveyCandidate, commonSwitch: Bool
    let commonEndpointVisible: Bool?
    let ports: [Port]

    init(last:DeskObservation, status:InstrumentStatus?, services:Int?,
         controllers:Int?=nil, digitizers:Int?=nil, endpoint:Bool?=nil) {
        lastState=String(describing:last.state)
        visibleControllers=controllers
        visibleDigitizers=digitizers
        probeServices=services
        inventoryReadable=status != nil
        matchesLastScan=status != nil && last.status==status
        surveyCandidate=PadBinding.canExport(status)
        commonEndpointVisible=endpoint
        otherTunnelFunctions=status.map {$0.otherTunnelFunctions ?? 0}
        let nodes=(status?.controllers ?? []) + (status?.cards ?? [])
        let switches=Set(nodes.compactMap(\.switchID))
        commonSwitch=switches.count==1 && !switches.contains(0) && nodes.allSatisfy {$0.switchID != nil}
        ports=nodes.map(Port.init)
    }

    var routed: Int {
        guard commonSwitch else {return 0}
        return Set(ports.filter { $0.routeVisible }.compactMap(\.port)).intersection([2,3,4]).count
    }

    func digitizer(_ port:Int) -> Port? {
        guard port==2 || port==3 else {return nil}
        let matches=ports.filter {$0.port==port}
        guard matches.count==1,let node=matches.first,(node.channels ?? 0)>0 else {return nil}
        return node
    }

    enum Result: String, Encodable {
        case unavailable, noDevices, route, unsupported, resources, service, conflict, identity, changed, survey, inventory
    }
    var result: Result {
        guard inventoryReadable else {return .unavailable}
        if ports.isEmpty, (visibleControllers ?? 0)+(visibleDigitizers ?? 0)+(probeServices ?? 0)==0 {
            return .noDevices
        }
        if otherTunnelFunctions != 0 || ports.count>3 {return .conflict}
        guard routed==3,let a=digitizer(2),let b=digitizer(3) else {return .route}
        guard [a,b].allSatisfy({$0.channels==2 && $0.revision==0}) else {return .unsupported}
        guard [a,b].allSatisfy({$0.linkOK && $0.barOK}) else {return .resources}
        guard a.serviceVisible && b.serviceVisible else {return .service}
        guard matchesLastScan else {return .changed}
        if surveyCandidate {return commonEndpointVisible==true ? .survey:.identity}
        return .inventory
    }

    static func measure(_ last:DeskObservation) -> Self {
        #if os(iOS) && !targetEnvironment(simulator)
        let current=try? DeskDiscovery.live.inventory()
        return Self(last:last,status:current,services:count("IOUserService",properties:[
            "IOUserClass":"PXIeProbe","IOUserServerName":"com.allegro.pxiehost.probe"]),
            controllers:devices(0x727e,subsystem:0x7605),digitizers:devices(0xc4c4,subsystem:0x76d0),
            endpoint:PadBinding.canReadIdentity(current))
        #else
        return Self(last:last,status:nil,services:nil)
        #endif
    }

    #if os(iOS) && !targetEnvironment(simulator)
    // Count exact NI PCI identities without requiring the tunnel and switch
    // properties. These counts are never used as a substitute for a route.
    private static func devices(_ device:UInt32,subsystem:UInt32) -> Int? {
        func field(_ n:UInt32) -> Data {withUnsafeBytes(of:n.littleEndian) {Data($0)}}
        return count("IOPCIDevice",properties:["vendor-id":field(0x1093),"device-id":field(device),
            "subsystem-vendor-id":field(0x1093),"subsystem-id":field(subsystem)])
    }

    // Match the driver's own IOUserService separately from the PCI parents.
    // Missing access to PCI ancestry and absence of a driver look different
    // here, even when both leave the instrument list empty.
    private static func count(_ serviceClass:String,properties:[String:Any]) -> Int? {
        let filter: [String:Any] = ["IOProviderClass":serviceClass,"IOPropertyMatch":properties]
        var iterator:io_iterator_t=0
        guard IOServiceGetMatchingServices(kIOMainPortDefault,filter as CFDictionary,&iterator)==KERN_SUCCESS
            else {return nil}
        defer {IOObjectRelease(iterator)}
        var count=0
        while case let service=IOIteratorNext(iterator),service != 0 {
            IOObjectRelease(service)
            count+=1
        }
        return IOIteratorIsValid(iterator) != 0 ? count:nil
    }

    #endif

    #if os(iOS)
    func export() throws -> URL {
        let url=URL.temporaryDirectory.appendingPathComponent("ScopeDesk-link-\(UUID().uuidString.prefix(8)).json")
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        try encoder.encode(self).write(to:url,options:[.completeFileProtection,.withoutOverwriting])
        return url
    }
    #endif
}
