import Foundation

/// Exercises the same model as the iPad workspace, without linking a user
/// client or registering an IOKit notification. Only virtual PCI nodes exist.
@main @MainActor
enum PadOfflineTests {
    typealias Bus=DeskBusFixture
    static func main() async throws {
        let access=PadDriverAccess()
        precondition((try? access.requireNewClient()) == nil)
        access.setForeground(true)
        try access.perform {
            try access.requireNewClient()
            access.setForeground(false)
            access.setForeground(true)
            precondition((try? access.requireNewClient()) == nil)
        }
        try access.perform {try access.requireNewClient()}
        let survey = ["ProbeVersion":4,"iPadSurvey":1,"IDStatus":0,"ChipSignature":0,
                      "ConfigStatus":0,"FPGAProbe":0,"CoreDescriptor":0,"IOPortDescriptor":0,"DMABase":0]
        let a=Bus.card(2,fields:survey),b=Bus.card(3,fields:survey)
        let controller=Bus.bridge()
        var status=Bus.status([b,controller,a])
        precondition(PadBinding.canExport(status))
        let report=PadConnectionReport(last:.init(.incompatible,status),status:status,services:2,endpoint:true)
        precondition(report.surveyCandidate && report.ports.count==3 && report.matchesLastScan && report.result == .survey)
        precondition(report.digitizer(4)==nil && report.digitizer(2)?.link=="Gen1 ×4")
        precondition(report.digitizer(3)?.driverOK(capture:false)==true && report.digitizer(2)?.driverOK(capture:true)==false)
        func diagnose(_ edit:(inout InstrumentStatus.Card)->Void) -> PadConnectionReport {
            var cards=status.cards
            edit(&cards[1])
            let sample=InstrumentStatus(cards:cards,errors:[],probeOK:false,capabilitiesOK:false,
                                        adcAlignmentOK:false,controllers:status.controllers)
            return PadConnectionReport(last:.init(.resources,sample),status:sample,services:2)
        }
        let narrow=diagnose {$0.lanes=1}
        precondition(narrow.result == .resources && narrow.digitizer(3)?.link=="Gen1 ×1" && narrow.digitizer(2)?.linkOK==true)
        precondition(diagnose {$0.resourced=false}.result == .resources)
        precondition(diagnose {$0.barBytes=0}.result == .resources)
        precondition(diagnose {$0.switchID=nil}.result == .route)
        precondition(diagnose {$0.channels=4}.result == .unsupported)
        precondition(diagnose {$0.serviceID=nil}.result == .service)
        let output=String(decoding:try JSONEncoder().encode(report),as:UTF8.self).lowercased()
        for excluded in ["registryid","serviceid","switchid","bdf","sha256","signature","guid","samples"] {
            precondition(!output.contains(excluded))
        }
        let hidden=PadConnectionReport(last:.init(.empty),status:nil,services:2)
        precondition(hidden.probeServices==2 && !hidden.inventoryReadable && hidden.ports.isEmpty && hidden.result == .unavailable)
        let empty=Bus.status([])
        precondition(PadConnectionReport(last:.init(.empty),status:empty,services:0).result == .noDevices)
        precondition(PadConnectionReport(last:.init(.empty),status:empty,services:2).result == .route)
        precondition(PadConnectionReport(last:.init(.empty),status:empty,services:0,controllers:1).result == .route)
        precondition(PadConnectionReport(last:.init(.empty),status:status,services:2).result == .changed)
        precondition(PadConnectionReport(last:.init(.incompatible,status),status:status,services:2,endpoint:false).result == .identity)
        let nodes=Chassis([controller,b,a])
        let endpoint=Data(1...8)
        let addresses=try PadBinding.map(nodes) {_ in endpoint}
        precondition(addresses.port2 == 7<<8 && addresses.port3 == 6<<8 && addresses.port4 == 5<<8)
        let fingerprint=addresses.tunnelSHA256
        precondition(fingerprint.count==64 && fingerprint==fingerprint.lowercased())
        precondition((try? PadBinding.map(nodes) {$0.port==3 ? Data(2...9):endpoint}) == nil)
        precondition((try? PadBinding.map(nodes) {_ in Data(repeating:0,count:8)}) == nil)
        precondition(!PadBinding.canExport(Bus.status([controller,a])))
        precondition(!PadBinding.canExport(Bus.status([controller,a,Bus.card(3,service:a.serviceID,fields:survey)])))
        precondition(!PadBinding.canExport(Bus.status([controller,a,Bus.card(3,bus:7,fields:survey)])))
        precondition(!PadBinding.canExport(Bus.status([controller,a,Bus.card(3,fields:["ProbeVersion":4])])))
        for key in ["IDStatus","FPGAProbe","iPadClientPolicy"] {
            var mixed=survey
            mixed[key]=1
            precondition(!PadBinding.canExport(Bus.status([controller,a,Bus.card(3,fields:mixed)])))
        }
        status.otherTunnelFunctions=1
        precondition(!PadBinding.canExport(status))
        precondition(PadConnectionReport(last:.init(.incompatible,status),status:status,services:2).result == .conflict)

        let cold=Bus.status([controller]+[2,3].map {Bus.card($0,fields:["iPadClientPolicy":1])})
        let full=PadConnectionReport(last:.init(.cold,cold),status:cold,services:2)
        precondition(full.digitizer(2)?.driverOK(capture:true)==true && full.digitizer(3)?.driverOK(capture:false)==false)
        let desk=DeskModel(discovery:Bus.feed(cold),streamLibrary:nil)
        desk.beginDeviceWorkspace(live:true)
        desk.presentLive()
        await desk.refreshDevices()
        precondition(desk.devices.state == .cold && desk.liveSetup != nil && !desk.pointCaptureReady)
        let plan=desk.liveSetup!
        let ready=Bus.status(Bus.prepared(front:true))
        await desk.refreshDevices(force:true,using:Bus.feed(ready))
        precondition(!plan.accepts(desk.devices.observation,a:desk.devices.a,b:desk.devices.b))
        for command in ["A","B","AB"] {
            desk.liveCard=command
            precondition(desk.liveCard==command && desk.pointCaptureReady)
            precondition(desk.liveActive==nil && desk.bufferCapture==nil)
        }
        #if os(iOS) && targetEnvironment(simulator)
        try await checkNativeStop(desk)
        #endif
        desk.watchToken=UUID()
        desk.suspendDevices()
        precondition(!desk.pointCaptureReady && desk.hardware==nil)
        desk.watchToken=nil
        print("iPad survey, refusal cases, cold pair, A/B/AB selection and background invalidation passed")
        await DeskDeviceTests.checkPendingBinding()
        try await DeskDeviceTests.checkGuidedSetup()
        try await DeskDeviceTests.checkFeed()
        try await checkReader()
    }

    #if os(iOS) && targetEnvironment(simulator)
    /// The native start/stop implementation takes a typed worker. Inject
    /// only that worker so no simulator fixture can open a user client.
    static func checkNativeStop(_ desk:DeskModel) async throws {
        precondition((try? SD200Native.checkIdentity()) == nil)
        let access=PadDriverAccess.shared
        access.setForeground(true)
        desk.liveCapacity=16
        desk.devices.liveConnections["B",1]=true
        desk.startLive { _,card,memory in
            try SD200Native.serialized {
                try access.requireNewClient()
                precondition(card=="AB" && memory.companion != nil)
                let bytes=Data(count:65536)
                try memory.append(bytes,tail:Data(),at:0,frames:1,highWater:1,us:100) {true}
                for _ in 0..<1000 {
                    if memory.stopRequested {break}
                    Thread.sleep(forTimeInterval:0.005)
                }
                precondition(memory.stopRequested)
                precondition((try? access.requireNewClient()) == nil)
                throw SD200Plan.changed
            }
        }
        guard let active=desk.liveActive else {preconditionFailure("Native worker did not start")}
        for _ in 0..<500 {
            if active.progress.bytes>0 {break}
            try await Task.sleep(nanoseconds:5_000_000)
        }
        precondition(active.progress.bytes>0 && desk.busy)
        desk.devices.liveConnections["B",1]=false
        precondition(desk.liveWiring?["B",1]==true)
        desk.suspendDevices()
        access.setForeground(true)
        for _ in 0..<500 {
            if !desk.busy {break}
            try await Task.sleep(nanoseconds:5_000_000)
        }
        precondition(active.stopRequested && desk.liveActive==nil && desk.liveRecording==nil && !desk.busy)
        try access.perform {try access.requireNewClient()}
        print("Native iPad client: interruption stops the virtual writer and rapid foreground cannot restart it")
    }
    #endif

    static func checkReader() async throws {
        let analysis=DeskModel(discovery:Bus.feed(Bus.status([])),streamLibrary:nil)
        let memory=try RollingMemory(rate:.mb200,capacityMiB:16,paired:true)
        let block=Data((0..<8192).flatMap {_ -> [UInt8] in [64,0,128,0,192,0,0,255]})
        try memory.append(block,tail:Data(),at:0,frames:1,highWater:1,us:100) {true}
        let feed=DeskFeed.rolling(memory,"A")
        var wiring=DeskConnections()
        wiring["B",1]=true
        let reader=DeskFeedReader(source:feed,samples:8192,estimate:true,held:false)
        let job=Task {
            await reader.follow(analysis,wiring:wiring) {error in precondition(error==nil)}
        }
        try await Task.sleep(nanoseconds:100_000_000)
        precondition(analysis.serial==1)
        try memory.companion!.append(block,tail:Data(),at:0,frames:1,highWater:1,us:100) {true}
        for _ in 0..<250 {
            if analysis.serial>1 {break}
            try await Task.sleep(nanoseconds:20_000_000)
        }
        job.cancel()
        await job.value
        precondition(analysis.serial>1 && analysis.frame.channels.count==4)
        precondition(analysis.liveProbeFactors == [1,1,1,10])
        let serial=analysis.serial
        await DeskFeedReader(source:feed,samples:8192,estimate:true,held:true).follow(analysis,wiring:wiring) {
            _ in preconditionFailure("A held display must not read a new page")
        }
        precondition(analysis.serial==serial && !memory.stopRequested)
        let clip=try feed.capture(samples:8192)
        await DeskFeedReader(source:.clip(clip),samples:8192,estimate:false,held:false).follow(analysis,wiring:nil) {
            error in precondition(error==nil)
        }
        precondition(analysis.frame.count==8192 && analysis.frame.channels.count==4)
        try await checkWiring(analysis,clip.frame,wiring,block)
        print("Shared iPad preview: no one-sided pair, 4 channels, 10x wiring, hold without stopping, and clip passed")
    }

    static func checkWiring(_ analysis:DeskModel,_ raw:ScopeFrame,_ wiring:DeskConnections,_ block:Data) async throws {
        var metadata=raw.metadata
        metadata.format="buffer"
        for input in ["A0","A1","B0","B1"] {metadata.details["probeFactor."+input]=input=="B1" ? "10":"1"}
        let frame=try ScopeFrame(channels:raw.channels,values:raw.values,unit:raw.unit,startS:0,
                                 intervalS:raw.intervalS,source:raw.source,first:0,metadata:metadata)
        let scales=(0..<4).map {i in
            CenteredLevels.Scale(input:i%2,columns:[i%2,i%2+2],offsetDAC:1,mvPerCode:2,zeroMV:10)
        }
        let clip=DeskFeed.Clip(frame,scales:scales)
        await DeskFeedReader(source:.clip(clip),samples:8192,estimate:true,held:false).follow(analysis,wiring:nil) {
            precondition($0==nil)
        }
        precondition(analysis.frame.values==raw.values && analysis.liveProbeFactors==[1,1,1,10])
        let ch=analysis.frame.channels[3]
        let scale=analysis.adcScale(ch)!
        precondition(scale.conversion(.millivolts).display(2)==140 && scale.conversion(.percent).display(2)==2*100.0/512)
        precondition(DeskFeed.Clip(frame,scales:Array(scales.prefix(2))).scales==nil)

        // Use a sealed B-only ring to exercise history retargeting. Replay
        // from an external file never borrows the current device settings.
        let memory=try RollingMemory(rate:.mb200,capacityMiB:16)
        try memory.append(block,tail:Data(),at:0,frames:1,highWater:1,us:100) {true}
        let receipt=RollingReceipt(card:"B",registryID:"0x10",version:SD200Target.versionNumber,round:1,
            rate:.mb200,capacityBytes:memory.capacity,retainedBytes:block.count,acquiredBytes:UInt64(block.count),
            firstGroup:0,droppedFromHistory:0,frames:1,laps:0,peakOutstanding:1,maximumMasterUS:10,
            startCursor:64,previousStop:0,finalCursor:0,stopCursor:0,elapsedUS:100,elapsedHostUS:100,
            nominalBytesPerSecond:2e8,measuredBytesPerSecond:2e8,sampleIntervalNS:20,centers:[1,1],restored:true)
        try memory.seal(receipt)
        let stopped=try SD200LiveRecording(memory:memory,scale:nil)
        for offset in [0,4000,8191] {
            await DeskFeedReader(source:.saved(stopped,offset),samples:8192,estimate:true,held:false)
                .follow(analysis,wiring:wiring) {precondition($0==nil)}
            precondition(analysis.liveProbeFactors==[1,10] && analysis.frame.channels.count==2)
        }
        let archive=SD200LiveRecording(replay:memory,receipt:receipt,scale:nil)
        analysis.prepareHistory(.saved(archive,0),wiring:wiring)
        precondition(analysis.liveProbeFactors.isEmpty)
        print("Input scales, unchanged raw samples, per-channel attenuation and saved history isolation passed")
    }
}
