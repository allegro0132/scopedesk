import Foundation

/// Replays the host's own saved inventories. Only missing devices, opening
/// proofs during the cold scan, and replacement services are simulated.
/// No driver service, command process, preferences or shared files are used.
private final class DeskReplayStats: @unchecked Sendable {
    private let lock = NSLock()
    private var counts=[0,0,0]
    func step(_ i:Int) {lock.lock();counts[i]+=1;lock.unlock()}
    var values:[Int] {lock.lock();defer {lock.unlock()};return counts}
}

@main @MainActor
enum DeskLifecycle {
    static func main() async throws {
        guard CommandLine.arguments.count==2 else {throw ScopeError("Expected one session directory")}
        let root=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        func json<T:Decodable>(_ key:String) throws -> T {
            try JSONDecoder().decode(T.self,from:Data(contentsOf:root.appendingPathComponent(key+".json")))
        }
        let cold:InstrumentStatus=try json("host-before-capabilities")
        let ready:InstrumentStatus=try json("host-independently-prepared")
        let front:InstrumentStatus=try json("host-analog-complete")
        let first:InstrumentStatus=try json("host-joint-1")
        let link:DeskLink=try json("link-prepared")
        let after:DeskLink=try json("link-after-analog")
        let complete:DeskLink=try json("link-after-joint-1")
        let tables:[CalibrationReport]=try [json("A-calibration"),json("B-calibration")]
        let stats=DeskReplayStats()
        let version=link.version
        let build=SD200Target.versionNumber
        guard version==after.version,version==complete.version,link==after,after==complete,
              let bridges=cold.controllers, bridges.count==1,cold.cards.map(\.port)==[2,3],
              cold.cards.map(\.identity)==link.entries,cold.cards.compactMap(\.serviceID)==link.services,
              Set(link.services).count==2,link.consumed==[true,true] else {throw SD200Plan.changed}
        let unconsumed=DeskLink(version:version,entries:link.entries,services:link.services,consumed:[false,false])
        func fixture(_ status:InstrumentStatus,_ proof:DeskLink?=nil, stamp:UInt64=1,
                     cache:[CalibrationReport]=[]) -> DeskDiscovery {
            let host=DeskHostBuild(["CFBundleIdentifier":"com.allegro.pxiehost","CFBundleExecutable":"PXIeHost",
                "CFBundleVersion":String(version),"SD200NativeDesk":true,"SD200DeskLinkVersion":version])
            return DeskDiscovery(inventory:{status},stamp:{[stamp]},check:{ stats.step(0) },connect:{
                guard let proof else {preconditionFailure("unexpected handshake")}
                stats.step(1)
                return proof
            },hostBuild:{host},cachedCalibration:{name,_ in
                stats.step(2)
                guard let t=cache.first(where:{$0.card==name}) else {throw SD200Plan.changed}
                return t
            })
        }
        var steps=["A-access","B-access"]
        for card in ["A","B"] {
            for phase in ["load","checkImage","inventory","startup","align","checkPattern"] {
                steps.append(card+"-"+phase)
            }
        }
        for phase in ["map","link","stamp"] {
            for card in ["A","B"] {steps.append(card+"-"+phase)}
        }
        let history=try steps.map {key -> InstrumentStatus in try json("prepare/"+key+"-status")}
        precondition(history.count==20 && history.last==ready)
        let partial:[InstrumentStatus]=[0,1,2,3].map { index in
            InstrumentStatus(cards:index>1 ? [cold.cards[index-2]]:[],errors:[],probeOK:false,
                capabilitiesOK:false,adcAlignmentOK:false,controllers:index==0 ? []:bridges)
        }
        let model=DeskModel(discovery:fixture(partial[0]),streamLibrary:nil)
        model.devices.automatic=true
        let expected:[DeskDeviceState]=[.empty,.controller,.single,.single]
        for (i,sample) in partial.enumerated() {
            await model.refreshDevices(using:fixture(sample))
            precondition(model.devices.state==expected[i] && model.hardware==nil && !model.sdDisconnected)
        }
        precondition(model.devices.displaying && model.request.source == .device && stats.values==[0,0,0])
        if build != version {
            let observations=[cold]+history+[ready,front,first]
            for sample in observations {
                await model.refreshDevices(using:fixture(sample))
                precondition(model.hardware==nil && model.devices.state == .incompatible && model.sdProfiles.isEmpty)
                precondition(model.devices.list.count==3 && !model.confirmSingle && !model.sdDisconnected)
            }
            precondition(stats.values==[0,0,0])
            print("Offline v\(version) to v\(build) · \(observations.count) incompatible snapshots displayed, zero authentication, cache or link requests")
            return
        }
        let initial=fixture(cold,unconsumed)
        await model.refreshDevices(using:initial)
        precondition(model.devices.state == .cold && model.hardware==cold && model.devices.selectedCard != nil)
        model.focusDevice(2,input:1)
        precondition(model.devices.selectedCard=="B" && model.devices.input==1)
        for _ in 0..<25 {await model.refreshDevices(using:initial)}
        precondition(stats.values==[1,1,0])
        var rejected=0
        for (i,sample) in history.enumerated() {
            let end=i==history.count-1
            let start=i<2
            let source=fixture(sample,start ? unconsumed:(end ? link:nil))
            await model.refreshDevices(using:source)
            if start || end {
                precondition(model.hardware==sample && model.devices.state==(start ? .cold:.ready))
            } else {
                precondition(!model.devices.state.linked && model.hardware==nil && model.sdProfiles.isEmpty)
                rejected+=1
            }
        }
        precondition(rejected==17)
        let analog=fixture(front,after,cache:tables)
        await model.refreshDevices(using:analog)
        precondition(model.devices.state == .ready && model.sdProfiles.count==2 && model.hardware==front)
        model.focusDevice(2,input:1)
        model.sdDisconnected=true
        model.confirmSingle=true
        let counts=stats.values
        for _ in 0..<25 {await model.refreshDevices(using:analog)}
        precondition(model.devices.selectedCard=="B" && model.devices.input==1 && stats.values==counts && model.sdDisconnected)
        let watch=UUID()
        model.watchToken=watch
        model.suspendDevices()
        precondition(!model.sdDisconnected && !model.confirmSingle && model.sdProfiles.isEmpty && model.hardware==nil)
        model.devicesSleeping=false
        await model.refreshDevices(using:analog)
        precondition(model.hardware==front && model.devices.input==1 && model.devices.selectedCard=="B")
        precondition(model.sdProfiles.count==2 && !model.sdDisconnected && !model.confirmSingle)
        let captured=fixture(first,complete,cache:tables)
        await model.refreshDevices(using:captured)
        precondition(model.hardware==first && model.sdProfiles.count==2)
        var current=front
        var opening=after
        for (i,service) in link.services.enumerated() {
            model.sdDisconnected=true
            model.confirmSingle=true
            model.inventoryChanged(removed:[service],watch:watch)
            model.deviceDebounce?.cancel()
            precondition(model.hardware==nil && model.sdProfiles.isEmpty && !model.sdDisconnected && !model.confirmSingle)
            precondition(model.retiredDeviceEntries.contains(service))
            let entry=stats.values
            await model.refreshDevices(using:i==0 ? captured:fixture(current,opening,cache:tables))
            precondition(model.devices.state == .interrupted && model.hardware==nil && entry==stats.values)
            var cards=current.cards
            let alternate=link.services.max()!+UInt64(i+1)
            cards[i].serviceID=alternate
            var replacement=InstrumentStatus(cards:cards,errors:front.errors,probeOK:true,capabilitiesOK:true,
                adcAlignmentOK:true,controllers:front.controllers)
            replacement.inventoryByCard=front.inventoryByCard
            replacement.transportByCard=front.transportByCard
            let stale=fixture(replacement,opening,cache:tables)
            await model.refreshDevices(using:stale)
            precondition(model.devices.state == .accessDenied && model.hardware==nil && model.sdProfiles.isEmpty)
            let blocked=stats.values
            for _ in 0..<10 {await model.refreshDevices(using:stale)}
            precondition(stats.values==blocked)
            let fresh=DeskLink(version:version,entries:after.entries,services:cards.compactMap(\.serviceID),consumed:after.consumed)
            await model.refreshDevices(force:true,using:fixture(replacement,fresh,cache:tables))
            precondition(model.hardware==replacement && !model.sdDisconnected && !model.confirmSingle && model.sdProfiles.count==2)
            current=replacement
            opening=fresh
        }
        model.watchToken=nil
        model.disconnectDevices()
        precondition(model.hardware==nil && model.devices.state == .paused && model.sdProfiles.isEmpty)
        print("Offline v\(version) · cold to ready, \(rejected) intermediate states, four front inputs, 70 passive polls, sleep, both stale proofs and DEXT replacements passed")
    }
}
