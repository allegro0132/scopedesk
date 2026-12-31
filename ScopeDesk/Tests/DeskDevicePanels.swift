import AppKit
import SwiftUI

/// Offline, off-screen SwiftUI regression. These panels use the same model
/// and controls as the installed host and never start the discovery watcher.
@main @MainActor
enum DeskDevicePanels {
    #if PXIE_NATIVE_DESK
    /// Feed an in-memory burst through the actual model and its Stop button.
    /// This test path never opens a device and never creates a file.
    nonisolated private static func simulateLive(_ target:SD200Target,_ card:String,
                                                 _ memory:RollingMemory) throws -> (SD200LiveRecording,InstrumentStatus?) {
        let rate=memory.rate
        let n=rate.block
        var data=Data(count:n)
        data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
            let v=raw.bindMemory(to:Int16.self)
            for i in (n/4-RollingDetail.scanLimit)..<n/4 {
                let phase=Double(i%72)*Double.pi/36
                v[2*i]=Int16((343*sin(phase)+31*sin(2*phase)).rounded())<<6
                v[2*i+1]=Int16((276*sin(phase-1)+45*cos(3*phase)).rounded())<<6
            }
        }
        if let peer=memory.companion {
            for (k,board) in [memory,peer].enumerated() {
                let scales=[0,1].map { i in
                    CenteredLevels.Scale(input:i,columns:[i,i+2],offsetDAC:32000+i*1000,
                                         mvPerCode:0.96+Double(k*2+i)*0.01,zeroMV:Double(k*21+i*9-2))
                }
                try board.installPreview(.init(card:k==0 ? "A":"B",registryID:target.cards[k].identity,
                                               version:target.version,round:1,scales:scales))
            }
        }
        let backlog=target.version>=RollingBacklog.firstVersion ? RollingBacklog(2304):nil
        try memory.append(data,tail:Data(),at:0,frames:1,highWater:1,us:40000,backlog:backlog) {true}
        if let peer=memory.companion {
            guard target.livePairAvailable,card=="AB" else {throw RollingMemory.invalid}
            data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let v=raw.bindMemory(to:Int16.self)
                for i in (n/4-RollingDetail.scanLimit)..<n/4 {
                    let phase=Double(i%72)*Double.pi/36
                    v[2*i]=Int16((290*cos(phase)-49*sin(2*phase)).rounded())<<6
                    v[2*i+1]=Int16((250*sin(phase+1)+45*cos(3*phase)).rounded())<<6
                }
            }
            try peer.append(data,tail:Data(),at:0,frames:1,highWater:1,us:41200,backlog:backlog) {true}
        }
        let deadline=DispatchTime.now().uptimeNanoseconds+16_000_000_000
        while !memory.stopRequested {
            guard DispatchTime.now().uptimeNanoseconds<deadline else {throw RollingMemory.invalid}
            Thread.sleep(forTimeInterval:0.001)
        }
        // Verify that losing either board after Stop also removes the
        // other provisional window. No hardware proof exists for this feed.
        if let peer=memory.companion {
            memory.discard()
            peer.discard()
            throw RollingMemory.invalid
        }
        let r=RollingReceipt(card:card,registryID:target.cards[card=="B" ? 1:0].identity,version:target.version,round:1,rate:rate,
            capacityBytes:memory.capacity,retainedBytes:n,acquiredBytes:UInt64(n),firstGroup:0,droppedFromHistory:0,
            frames:1,laps:0,peakOutstanding:1,maximumMasterUS:350,startCursor:128,previousStop:0,
            finalCursor:UInt64(n+8192),stopCursor:UInt64(n+16384),elapsedUS:40000,elapsedHostUS:40200,
            nominalBytesPerSecond:rate.bytesPerSecond,measuredBytesPerSecond:Double(n)*25,
            sampleIntervalNS:Double(rate.period)*0.5,centers:[32000,33000],restored:true,backlog:backlog)
        try r.validateForReplay()
        try memory.seal(r)
        return (try SD200LiveRecording(memory:memory,scale:nil),nil)
    }
    private static func calibrated(_ n:Int,wide:Bool=false,pulse:Bool=false) throws -> ([Endpoint],DeskProbeChain.Note) {
        typealias F=DeskBusFixture
        let setup=F.prepared(front:true)
        let observed=try [1352.0,1451.0,1598.0].map { middle in
            try ClockDeskew.Measurement(epoch:3000000,hz:pulse ? PulsePilot.hz:99996700,delayPS:middle,
                                        segmentsPS:[-2.23,-0.65,1.72,1.16].map{middle+$0})
        }
        var nodes=[setup[0]], replies=[OscillatorReceipt](), references=[[UInt64]]()
        let edge=SD200ClockSession.edge
        for i in 0...1 {
            let r=i+1,shift=3000000*i
            var fields=setup[r].probe
            if wide {fields["AnalogBandwidthMHz"]=300}
            fields.merge(PairedAnalogTrial.fields(i,phase:4,pages:212,transfers:2756+i,
                                                   preset:wide ? Int(PXIeWidePilotFront):1000,trigger:edge,burst:true)) {_,v in v}
            let first=n*1_000_000_000+shift
            fields.merge(["JointPass":n,"JointPrevious":first-923_000_000,"JointArchived":1,
                          "JointFirst":first,"JointLast":first+77_000_000]) {_,v in v}
            references.append([0,15000000,42000000,77000000].map{UInt64(first+$0)})
            let id="0x"+String(setup[r].registryID,radix:16)
            // This fixture is displayed only. It has no valid raw wire
            // evidence and cannot pass the hardware session validator.
            let mock:[String:Any]=["card":i==0 ? "A":"B","registryID":id,"tableSHA256":"",
                "words":[UInt64](),"step":4,"requestedFS":0,"prior":22000,"code":22000,
                "zero":21000,"stepAS":17200,"reference":4_077_000_000+shift,
                "reads":84,"writes":0,"readyPolls":0,"elapsedUS":90]
            let reply=try JSONDecoder().decode(OscillatorReceipt.self,from:JSONSerialization.data(withJSONObject:mock))
            replies.append(reply)
            fields.merge(reply.fields){_,v in v}
            nodes.append(F.card(i+2,fields:fields))
        }
        let evidence=DeskClockEvidence(observations:observed,correction:try ClockDeskew.plan(observed).fit,
                                       receipts:replies,fileSHA256:"",previousSHA256:nil,verifiedAgainstPilot:true)
        let note=DeskProbeChain.Note(command:SD200ClockSession.command,version:F.version,round:n,
            registryIDs:["0xc","0xd"],bindings:["0x66","0x67"],file:"",declaredWiring:pulse ? DeskClockEvidence.pulses[n-1]:SD200ClockSession.labels[n-1],
            previousSession:nil,externalInputs:["A0:10x","B1:10x"],inputOhms:1000000,rangeMVpp:1000,
            bandwidthMHz:wide ? 300:20,coupling:"DC",internalStep:"A1 rising 0 mV",backplane:"PXI_Trig0",
            pfiOutputRequested:pulse,wiringVerified:false,relativeDelayVerified:false,referenceTicks:references,
            dataSHA256:[],oscillator:evidence)
        return (nodes,note)
    }
    #endif
    static func main() async throws {
        guard [2,4].contains(CommandLine.arguments.count) else { throw ScopeError("Expected a new output folder") }
        let output = URL(fileURLWithPath:CommandLine.arguments[1], isDirectory:true)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:false)
        // Session lookup only accepts a resolved library root. Foundation
        // shortens /private/tmp to /tmp once the folder exists.
        let folder = output.resolvingSymlinksInPath()
        _ = NSApplication.shared
        let suite = "ScopeDesk.PanelTests." + UUID().uuidString
        let store = UserDefaults(suiteName:suite)!
        defer { store.removePersistentDomain(forName:suite) }
        let language = DeskLanguage(defaults:store,preferredLanguages:{["zh-Hans"]})
        typealias F = DeskBusFixture
        let controller = F.bridge(), a = F.card(2), b = F.card(3)
        let pair = [controller,a,b]
        let legacy = [controller, F.card(2,fields:["ProbeVersion":240]), F.card(3,fields:["ProbeVersion":240])]
        func snapshot(_ key:String, _ nodes:[Endpoint], index:Int = 1, wide:Bool = false,
                      trigger:Bool = false, map:Bool = true, action:SD200Action?=nil, step:Int?=nil,
                      waiting:Bool=false, tables:[CalibrationReport]=[], signal:DeskSignalChoice?=nil) async throws -> Data {
            for port in [2,3] {store.removeObject(forKey:DeskInputPreset.key(port))}
            let resume=key.hasPrefix("resume-")
            let archive=folder.appendingPathComponent("sessions",isDirectory:true)
            let model=DeskModel(discovery:F.feed(F.status(nodes)),streamLibrary:resume ? archive:nil)
            let library=key.hasPrefix("ram-library-")
            let aperture=key.hasPrefix("aperture-")
            let w = key.contains("-narrow-") ? 1130:key.hasPrefix("cycle-clock-") ? 800:aperture ? 790:key.hasPrefix("live-rolling-") ? 1450:library ? 720:wide ? 1350 : 1130
            let savedLibrary=key.hasPrefix("ram-library-saved-")
            let h = key.contains("-narrow-") ? 735:key.hasPrefix("cycle-clock-") ? 702:aperture ? 760:key.hasPrefix("live-rolling-") ? 870:library ? (savedLibrary ? 760:480):key.hasPrefix("paths-") || key.hasPrefix("rates-") ? 1320:key.hasPrefix("front-grid-memory") || key.hasPrefix("reconnect-") ? 1060:
                ["tables-segments","shared-segments","resume-available","resume-selected"].contains(key) ? 1110:wide ? 842:735
            var deskStatus=F.status(nodes)
            if key.contains("extra-pci") {deskStatus.otherTunnelFunctions=1}
            var feed = F.feed(deskStatus)
            if nodes == legacy {
                feed.hostBuild = { DeskHostBuild(["CFBundleIdentifier":"com.allegro.pxiehost",
                    "CFBundleExecutable":"PXIeHost","CFBundleVersion":"241"]) }
            } else {
                feed.hostBuild = { DeskHostBuild(["CFBundleIdentifier":"com.allegro.pxiehost",
                    "CFBundleExecutable":"PXIeHost","CFBundleVersion":String(F.version),
                    "SD200NativeDesk":true,"SD200DeskLinkVersion":F.version]) }
            }
            if !tables.isEmpty {
                feed.cachedCalibration = { name,_ in
                    guard let table=tables.first(where:{$0.card==name}) else { throw SD200Plan.changed }
                    return table
                }
            }
            func editBothCards() throws {
                guard model.frontRows.map(\.id)==["A","B"] else {throw ScopeError("Missing both input selectors")}
                model.editFront(model.frontRows[0],input:0,.range(500))
                model.editFront(model.frontRows[0],input:1,.separate(true))
                model.editFront(model.frontRows[0],input:1,.range(5000))
                model.editFront(model.frontRows[0],input:1,.band(175))
                model.editFront(model.frontRows[1],input:1,.band(300))
                model.editFront(model.frontRows[1],input:1,.range(2000))
            }
            if key.hasPrefix("plan-") {
                await model.refreshDevices(using:F.feed(F.status(legacy)))
                if key.contains("-waitB-") {model.focusDevice(2)}
                guard let editor=model.planEditor(key.contains("-waitB-") ? "B":"A") else {throw ScopeError(key)}
                let stream=key.contains("stream")
                editor.store(stream || key.contains("-reference-"),
                             stream ? .stream(150):.segments(key.contains("-reference-") ? .eight:.sixteen,.threeQuarters))
            }
            if key.hasPrefix("reconnect-") {
                await model.refreshDevices(using:F.feed(F.status(legacy)))
                try editBothCards()
            }
            await model.refreshDevices(using:feed)
            if key.hasPrefix("reconnect-") {
                guard let offer=model.draftOffer,
                      offer.previous.presets.map(\.secondMV)==[5000,2000],
                      model.frontRows.map(\.preset.rangeMV)==[1000,1000],
                      model.hardware != nil,!model.armed,!model.sdDisconnected,!model.confirmSingle
                else {throw ScopeError("Missing reconnection draft")}
            }
            if resume,let status=model.hardware {
                guard model.devices.selectedCard=="B",let target=try? SD200Target(status) else {throw ScopeError(key)}
                if key=="resume-selected" {
                    guard let match=DeskStreamSession.candidates(in:archive,for:status).first else {throw ScopeError(key)}
                    model.useStreamSession(match)
                    guard model.streamDestination(target)==match.folder, !model.sdDisconnected else {throw ScopeError(key)}
                }
            }
            if !tables.isEmpty {
                guard model.tablePreview == .loaded, model.sdProfiles.map(\.sha256) == tables.compactMap(\.sha256),
                      model.devices.displaying, !model.armed, !model.sdDisconnected, model.sdTransfer==nil
                else { throw ScopeError("Automatic table preview failed") }
            }
            if map {
                if !model.devices.displaying { model.showDevices() }
                if nodes.indices.contains(index) {
                    if key=="four" {
                        precondition(model.selectJack(index,input:3,trigger:false))
                    } else {
                        model.focusDevice(index,input:index == 2 ? 1:0,trigger:trigger)
                    }
                }
                #if PXIE_NATIVE_DESK
                if key.hasPrefix("square-output-") {
                    guard model.squareCard=="A",model.squareLease==nil,!model.squareActive else {throw ScopeError(key+" initial "+String(describing:[model.squareCard,model.devices.selectedCard,model.liveCard]))}
                    model.focusDevice(2)
                    guard model.squareCard=="B" else {throw ScopeError(key+" B selected "+String(describing:[model.squareCard,model.devices.selectedCard,model.liveCard]))}
                    model.openBuffer()
                    guard model.squareCard=="B" else {throw ScopeError(key+" Buffer "+String(describing:[model.squareCard,model.devices.selectedCard,model.liveCard]))}
                    model.openHardwareSettings()
                    model.focusDevice(1)
                }
                #endif
                if key.hasPrefix("buffer-mode-") {
                    model.openBuffer()
                    if key.contains("-timeout-") {
                        model.focusDevice(1,input:1)
                        guard let timeout=model.bufferTimeout,timeout.card=="A",timeout.received==0,
                              timeout.requested==2,!timeout.retry,model.sdRecording==nil else {throw ScopeError(key)}
                    }
                    guard model.devices.bufferMode,model.devices.displaying,!model.showingLive,
                          model.devices.preferred?.group == .finite,!model.armed,model.sdTransfer==nil else {throw ScopeError(key)}
                }
                if key.hasPrefix("buffer-ready-") {
                    model.applyFrontStart(.buffer,rows:model.frontRows)
                    guard model.frontRows.map({$0.band(0)})==[300,300],!model.armed,!model.sdDisconnected
                    else {throw ScopeError(key)}
                }
                if key.hasPrefix("front-grid") {
                    try editBothCards()
                    guard model.frontRows.map({$0.band(1)})==[175,300],
                          model.frontRows.map({$0.range(0)})==[500,2000],
                          !model.armed,!model.sdDisconnected else {throw ScopeError("Incorrect linked selectors")}
                }
                if !trigger,let state = model.hardware, let target = try? SD200Target(state), target.frontTests == 2 {
                    model.chooseEdge(index==2 ? "B":"A",target:target)
                    if !tables.isEmpty && index==1 {
                        model.devices.edgeA.setSteps(80)
                        guard model.devices.preferred == .hardware,
                              let p=model.sdProfiles.first?.qualified(TomicFrontPreset(snapshot:state.cards[0].probe)),
                              DeskEdgeEstimate(model.devices.edgeA,profile:p) != nil
                        else {throw ScopeError("Cannot preview loaded edge")}
                    }
                }
                if key=="tables-segments" || key.hasPrefix("shared-segments") {
                    guard let status=model.hardware,let target=try? SD200Target(status) else {throw ScopeError(key)}
                    if key.hasPrefix("shared-segments") {
                        guard target.actions(seconds:model.sdSeconds).contains(.jointInput) else {throw ScopeError("Shared input not offered")}
                        model.devices.preferred = .sharedInput
                        model.devices.segmentsAB.select(.sixteen,version:target.version,joint:true)
                        model.devices.segmentsAB.origin = .threeQuarters
                        model.devices.sharedEdge.setSteps(80)
                    } else {
                        model.devices.segmentsA.select(.eight,version:target.version,joint:false)
                        model.devices.segmentsA.origin = .quarter
                    }
                    guard !model.armed && !model.sdDisconnected && model.sdTransfer == nil else {throw ScopeError(key)}
                }
                if key.hasPrefix("paths-"),let status=model.hardware {
                    let target=try SD200Target(status)
                    let shared=key=="paths-shared"
                    model.devices.preferred=shared ? .sharedInput:.dual
                    model.sdDisconnected=true
                    let paths=model.analogPaths(target)
                    guard paths.map(\.id)==["A","B"] else {throw ScopeError(key)}
                    for (i,row) in paths.enumerated() {
                        var d=row.draft
                        d.first=i==0 ? -2:3
                        d.second=i==0 ? 1:-1
                        d.ac1=true
                        if i==1 {d.term0=true}
                        model.editAnalogPath(d,row:row,target:target)
                    }
                    let edited=model.analogPaths(target)
                    guard edited[0].draft.first == -2, edited[1].draft.term0,edited[1].draft.ac1,
                          model.sdTransfer==nil,!model.armed else {throw ScopeError("Analog path mismatch")}
                }
                if key.hasPrefix("rates-"),let status=model.hardware {
                    let target=try SD200Target(status)
                    let both=key.hasPrefix("rates-dual")
                    model.devices.preferred=both ? .dual:.single
                    guard let initial=model.streamPlan(target) else {throw ScopeError(key)}
                    let seconds=key=="rates-dual-step" ? 20:key=="rates-dual-edge" ? 150:both ? 900:1
                    model.selectStreamDuration(seconds,for:target,plan:initial)
                    guard let plan=model.streamPlan(target),plan.seconds==seconds else {throw ScopeError(key)}
                    if key.hasPrefix("rates-bulk-") || key.hasPrefix("rates-turn-") || key.hasPrefix("rates-large-") || key.hasPrefix("rates-eight-") || key.hasPrefix("rates-fast-") {
                        let rate:BulkRate=key.hasPrefix("rates-fast-") ? .eight667:key.hasPrefix("rates-eight-") ? .eight500:key.hasPrefix("rates-large-") ? .large500:key.hasPrefix("rates-turn-") ? .turn200:.mb200
                        guard model.streamRates(target,plan:plan)?.available==BulkRate.allCases else {throw ScopeError(key+" · rates")}
                        model.selectStreamRate(rate,for:target,plan:plan)
                        guard let high=model.streamPlan(target),high.bulk==rate,high.seconds==rate.seconds,
                              !model.armed,!model.sdDisconnected,model.sdTransfer==nil else {throw ScopeError(key)}
                    }
                    if both {
                        guard let routes=model.duoRoutes(target,plan:plan),!routes.offline,
                              routes.tablesAvailable == !tables.isEmpty else {throw ScopeError(key+" · unavailable")}
                        let wanted:DeskDuoRoute = key=="rates-dual-step" ? .step:key=="rates-dual-edge" ? .analog:.pulse
                        guard routes.allowed.contains(wanted),routes.allowed.contains(.step) == (seconds==20),
                              routes.allowed.contains(.analog) == !tables.isEmpty else {
                            throw ScopeError(key+" · "+String(describing:routes.allowed))
                        }
                        model.selectDuoRoute(wanted,from:routes,for:target,plan:plan)
                        guard model.devices.pair.route==wanted,!model.sdDisconnected,!model.armed,model.sdTransfer==nil,
                              model.duoRoutes(target,plan:plan)?.route==wanted else {throw ScopeError(key+" · choice")}
                    }
                }
                if key == "preset" {
                    model.devices.a.rangeMV = 200
                    model.devices.a.independent = true
                    model.devices.a.secondMV = 20000
                    model.devices.a.secondMHz = 300
                    guard let pair=model.presetSelection,let first=pair.only(pair.rows[0]),
                          model.changePreset(.save,first,preferences:store) else {throw ScopeError(key)}
                }
                if key.hasPrefix("front-grid-memory") {
                    guard let saved=model.presetSelection,model.changePreset(.save,saved,preferences:store)
                        else {throw ScopeError(key)}
                    model.editFront(model.frontRows[0],input:0,.range(200))
                    model.editFront(model.frontRows[1],input:0,.band(175))
                    guard let now=model.presetSelection,now.complete,!now.current else {throw ScopeError(key)}
                }
                if index == 2 && nodes == pair && !key.hasPrefix("reconnect-") {
                    model.devices.b.independent = true
                    model.devices.b.secondMV = 2000
                    model.devices.b.secondMHz = 175
                }
            }
            if key.hasPrefix("reconnect-") && model.draftOffer==nil {
                throw ScopeError("Draft was cleared before rendering")
            }
            if key.hasPrefix("plan-") {
                guard let offer=model.planOffer,offer.ready==key.contains("-ready-"),
                      !model.armed,!model.sdDisconnected,model.sdTransfer==nil,
                      model.devices.segmentsA==DeskSegmentDraft(),!model.devices.pair.shared
                else {throw ScopeError(key)}
                if key.contains("-applied-") {
                    guard model.sdProfiles.isEmpty,model.usePlan(offer),!model.armed,!model.sdDisconnected,
                          model.sdTransfer==nil,model.planOffer==nil else {throw ScopeError(key)}
                }
                if key.contains("-waitB-") && offer.state != .finishA {throw ScopeError(key)}
            }
            if trigger {
                guard let jack=DeskTriggerJack(model.devices),model.frontRows.isEmpty,
                      (model.currentJackTable(jack)==nil)==tables.isEmpty,
                      !model.armed,!model.sdDisconnected,model.sdTransfer==nil else {throw ScopeError(key)}
            }
            let content:AnyView
            if key.hasPrefix("driver-guide-") {
                #if PXIE_NATIVE_DESK
                if key.contains("pending") {
                    let stuck = [DeskDriverEntry(build:F.version-1,state:.enabled), .init(build:F.version-2,state:.removing)]
                    model.driverCheck = .observed(stuck)
                    model.resumeDriverUpgrade(stuck)
                    model.enableDriver()
                    guard model.driverStep == .previousUpdate(F.version-2,F.version-1),
                          model.driverRequest == nil, model.continuingDriverUpdate, model.driverMessage == nil else {
                        throw ScopeError(key)
                    }
                    if key.contains("unplugged") {
                        model.applyDeviceRead(.init(.empty), explicit:true)
                        guard model.driverStep == .previousUpdate(F.version-2,F.version-1) else { throw ScopeError(key) }
                        model.driverCheck = .observed([stuck[0]])
                        guard model.driverStep == .update else { throw ScopeError(key) }
                        model.driverCheck = .observed([.init(build:F.version,state:.enabled)])
                        guard model.driverStep == .attach else { throw ScopeError(key) }
                    }
                } else {
                    let current = key.contains("reconnect")
                    model.driverCheck = .observed([.init(build:current ? F.version : F.version-1,state:.enabled)])
                    guard model.driverStep == (current ? .reconnect : .update), model.driverRequest == nil else {
                        throw ScopeError(key)
                    }
                }
                model.presentLive()
                content=AnyView(DeskWorkspace(desk:model,language:language))
                #else
                throw ScopeError(key)
                #endif
            } else if key.hasPrefix("clock-sync-") {
                #if PXIE_NATIVE_DESK
                if key.contains("verified") || key.contains("complete") {
                    let n=key.contains("verified") ? 4:7
                    let (_,note)=try calibrated(n,wide:key.contains("wide"),pulse:key.contains("pulse"))
                    let (_,wrong)=try calibrated(n==4 ? 7:4)
                    guard model.clockPending==(n==4 ? 5:nil) else {throw ScopeError(key)}
                    model.presentClock {_ in wrong}
                    while model.clockLoading {await Task.yield()}
                    guard model.clockNote==nil,model.clockMessage != nil else {throw ScopeError(key)}
                    model.presentClock {_ in note}
                    while model.clockLoading {await Task.yield()}
                    guard model.clockNote==note,model.clockMessage==nil else {throw ScopeError(key)}
                } else {
                    guard model.clockPending==1 else {throw ScopeError(key)}
                }
                content=AnyView(DeskClockPanel(desk:model))
                #else
                throw ScopeError(key)
                #endif
            } else if key.hasPrefix("cycle-clock-") {
                guard let path=ProcessInfo.processInfo.environment["SCOPE_TEST_PHASE"] else {throw ScopeError(key)}
                let r=try DeskPhaseArchive.open(URL(fileURLWithPath:path))
                let f=try r.frame(slot:1,page:r.focus,display:key.hasSuffix("-zh") ? .tip10:.codes)
                let mean=try DeskCycleMean.measure(f,near:r.nominalHz)
                guard mean.cycles>9000,abs(mean.phaseDeg ?? 999)<5,
                      mean.counts.reduce(0,+)==mean.samples.count else {throw ScopeError(key+" unstable")}
                content=AnyView(DeskCyclePanel(frame:f,hz:r.nominalHz,preview:mean))
            } else if key.hasPrefix("phase-export-") {
                guard let path=ProcessInfo.processInfo.environment["SCOPE_TEST_PHASE"] else {throw ScopeError(key)}
                let root=URL(fileURLWithPath:path)
                model.open(key.hasSuffix("-zh") ? root:root.appendingPathComponent("index.json"))
                while model.busy {try await Task.sleep(nanoseconds:10_000_000)}
                guard var view=model.phaseReplay,view.slot==0,view.page==view.archive.focus,
                      model.frame.metadata.format=="SD200-FIR-NPY",model.frame.channels==["A0","B1"],
                      model.sdRecording==nil,model.corrected==nil,model.error==nil,!model.armed
                else {throw ScopeError(key+" open")}
                let old=model.page.id
                view.slot=1
                model.showPhase(view,from:old)
                while model.busy {try await Task.sleep(nanoseconds:10_000_000)}
                guard model.page.id != old,model.phaseReplay?.slot==1 else {throw ScopeError(key+" segment")}
                let start=model.viewport
                let center=Int((-(model.frame.startS ?? 0)/4e-10).rounded())
                model.a=center-35;model.b=center+17;model.cursors=true
                view.display=key.hasSuffix("-zh") ? .tip10:.relative
                model.showPhase(view,from:old)
                guard !model.busy else {throw ScopeError(key+" stale viewer")}
                model.showPhase(view,from:model.page.id)
                while model.busy {try await Task.sleep(nanoseconds:10_000_000)}
                guard model.phaseReplay?.display==view.display,model.a==center-35,model.b==center+17,
                      model.viewport==start,model.cursors,model.frame.unit==ScopeFrame.estimatedMV,
                      model.frame.metadata.details["hardwareClockAdjusted"]=="false",model.error==nil
                else {throw ScopeError(key+" units")}
                guard model.frame.channels.allSatisfy({name in
                    DeskPeriodNotice.warning(model.page.metrics[name],timed:true) == .scattered
                }) else {throw ScopeError(key+" edge quality")}
                content=AnyView(DeskWorkspace(desk:model,language:language))
            } else if key.hasPrefix("aperture-pfi-") {
                guard let path=ProcessInfo.processInfo.environment["SCOPE_TEST_PULSE_RECORD"] else {throw ScopeError(key)}
                let item=try SD200Recording.open(URL(fileURLWithPath:path))
                let r=try DeskAperture.analyze(item)
                guard r.pulse,r.inputs==["A0","B1"],r.segments.count==4,
                      r.hardwareClockAdjusted,let fit=r.alignment,r.displays.contains(.tip10)
                else {throw ScopeError(key+" missing edge evidence")}
                for row in r.segments {
                    guard let a=row.pulseBefore,let b=row.pulseAfter,let origin=row.timing,let page=row.edgePage,
                          page>0,page<=item.pages,(999.8...1000.2).contains(b.frequencyHz),
                          (49.7...50.3).contains(b.dutyPercent),b.plateauSteps.count==2
                    else {throw ScopeError(key+" missing transition")}
                    let before=try a.delayPS(origin:origin,epoch:fit.clockEpoch)
                    guard abs(before+row.appliedDelayPS-fit.delayPS-a.relativePS)<1e-6
                    else {throw ScopeError(key+" timing")}
                }
                var selected=DeskCorrected(source:item,report:r,slot:2,page:r.segments[2].edgePage!,pilotURL:nil)
                selected.display = .tip10
                content=AnyView(DeskAperturePanel(desk:model,selection:selected))
            } else if key.hasPrefix("aperture-drift-") {
                guard let pilot=ProcessInfo.processInfo.environment["SCOPE_TEST_TRACE"] else {throw ScopeError(key)}
                let item=try SD200Recording.open(URL(fileURLWithPath:pilot))
                let r=try DeskAperture.analyze(item)
                guard r.inputs==["A0","B1"],r.segments.count==4,r.segments.allSatisfy({
                    ClockDeskew.steady($0.before?.phaseTrace) && $0.after?.phaseTrace?.deviationPS.count==16
                }) else {throw ScopeError(key+" drift")}
                let selected=DeskCorrected(source:item,report:r,slot:2,page:item.focus,pilotURL:nil)
                content=AnyView(DeskAperturePanel(desk:model,selection:selected,stability:true))
            } else if aperture {
                let reversed=key.hasPrefix("aperture-swap-")
                let env=ProcessInfo.processInfo.environment
                guard let path=env[reversed ? "SCOPE_TEST_SWAP":"SCOPE_TEST_APERTURE"] else {throw ScopeError(key)}
                let item=try SD200Recording.open(URL(fileURLWithPath:path))
                let source=reversed ? nil:env["SCOPE_TEST_PILOT"].map {URL(fileURLWithPath:$0)}
                let pilot=try source.map {try SD200Recording.open($0)}
                let fifth=pilot != nil && env["SCOPE_TEST_FIFTH"]=="1"
                let report=try DeskAperture.analyze(item,pilot:pilot,useThird:pilot != nil,useFifth:fifth)
                guard fifth==(report.thirdHarmonic?.fifth != nil) else {throw ScopeError(key+" fifth fit")}
                guard reversed==(report.reversal != nil) else {throw ScopeError(key)}
                var selected=DeskCorrected(source:item,report:report,slot:report.segments.count-1,page:item.focus,pilotURL:source)
                if report.levels != nil {
                    let unit:ScopeFrame.FIRDisplay=reversed ? .tip10:.input
                    guard report.displays.contains(unit) else {throw ScopeError(key+" units")}
                    if key.hasSuffix("-zh") {
                        model.openSD200(item.file,section:item.sections[selected.slot],page:item.focus)
                        while model.busy {try await Task.sleep(nanoseconds:10_000_000)}
                        guard model.sdRecording?.file==item.file else {throw ScopeError(key+" load")}
                        model.showCorrected(selected,from:model.page.id)
                        while model.busy {try await Task.sleep(nanoseconds:10_000_000)}
                        guard model.corrected?.display == .codes else {throw ScopeError(key+" raw")}
                        if fifth {
                            guard model.frame.metadata.details["softwareCorrection"]=="interleaveFIR5",
                                  report.segments.allSatisfy({$0.fifth?.spectrum != nil && $0.fifthShares?.count==2})
                            else {throw ScopeError(key+" fifth application")}
                        }
                        model.viewport.set(first:1164,count:235)
                        model.a=1200;model.b=1255;model.cursors=true
                        let range=model.viewport
                        let states:[ScopeFrame.FIRDisplay]=reversed ? [.relative,.tip10,.codes]:[.input,.codes]
                        for choice in states {
                            selected.display=choice
                            model.showCorrected(selected,from:model.page.id)
                            while model.busy {try await Task.sleep(nanoseconds:10_000_000)}
                            guard model.corrected?.display==choice,model.frame.unit==choice.unit,
                                  model.viewport==range,model.a==1200,model.b==1255,model.cursors
                            else {throw ScopeError(key+" unit switch")}
                        }
                        model.reopenOriginal()
                        while model.busy {try await Task.sleep(nanoseconds:10_000_000)}
                        guard model.sdRecording?.file==item.file,model.corrected==nil,
                              model.sdPage==item.focus,model.sdRecording?.section==item.sections[selected.slot]
                        else {throw ScopeError(key+" return")}
                    }
                    selected.display=unit
                }
                content=AnyView(DeskAperturePanel(desk:model,selection:selected))
            } else if key.hasPrefix("scope-playback-") {
                let url=folder.appendingPathComponent("Waveform.scope")
                let ring=try RollingMemory(rate:.mb200,capacityMiB:16)
                let writer=try DeskContinuous(memory:ring,card:"A",url:url)
                var data=Data(count:1<<20)
                data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                    let samples=raw.bindMemory(to:Int16.self)
                    for i in 0..<(raw.count/4) {
                        let phase=Double(i%1024)*Double.pi/512
                        samples[i*2]=Int16(330*sin(phase))<<6
                        samples[i*2+1]=Int16(240*cos(phase))<<6
                    }
                }
                try ring.append(data,tail:Data(),at:0,frames:1,highWater:1,us:200) {true}
                writer.finish()
                _=try writer.run()
                model.open(url)
                guard model.playback != nil else {throw ScopeError(key)}
                content=AnyView(DeskWorkspace(desk:model,language:language))
            } else if key.hasPrefix("live-rolling-") {
                model.presentLive()
                guard model.pointCaptureReady else {throw ScopeError(key+" Live sample count unavailable")}
                guard model.liveTarget?.liveRound(card:"A")==1,
                      model.liveTarget?.liveRound(card:"B")==1 else {throw ScopeError(key)}
                let single=RollingRate.choices(paired:false,version:nil)
                guard single.count==16, single.map({$0.rawValue})==single.map({$0.rawValue}).sorted(),
                      RollingRate.choices(paired:true,version:299).map({$0.rawValue})==[4,20,80,200],
                      RollingRate.choices(paired:true,version:300).map({$0.rawValue})==[4,20,80,200,250,278],
                      RollingRate.choices(paired:true,version:302).map({$0.rawValue})==[4,20,80,200,250,278],
                      RollingRate.choices(paired:true,version:303).map({$0.rawValue})==[4,20,80,200,250,263,270,278],
                      RollingRate.choices(paired:false,version:302).count==14,
                      RollingRate.choices(paired:false,version:295).count==8,
                      RollingRate.choices(paired:false,version:298).count==10,
                      model.liveTarget?.liveAvailable(card:"AB",rate:.mb278)==true,
                      model.liveTarget?.liveAvailable(card:"AB",rate:.mb526)==false else {throw ScopeError(key)}
                let pair=key.contains("-paired-")
                if pair {
                    model.liveRate = .mb667
                    model.liveCard="AB"
                    guard model.liveTarget?.livePairAvailable==true,model.liveRate == .mb200 else {throw ScopeError(key)}
                    if key.contains("-paired-config-") {
                        guard model.liveTarget?.liveAvailable(card:"AB",rate:.mb263)==true,
                              model.liveTarget?.liveAvailable(card:"AB",rate:.mb270)==true else {throw ScopeError(key)}
                        model.liveRate = .mb270
                    }
                }
                let variable=pair ? "SCOPE_TEST_LIVE_PAIR":"SCOPE_TEST_LIVE"
                if key.contains("-archive-"),let file=ProcessInfo.processInfo.environment[variable] {
                    let url=URL(fileURLWithPath:file,isDirectory:true)
                    model.open(url.appendingPathComponent("index.json"))
                    while model.busy {await Task.yield()}
                    guard model.liveRecording?.replay==true,model.showingLive,!model.liveUnsaved,
                          model.liveSaved==url,model.liveError==nil,model.liveActive==nil,
                          let rec=model.liveRecording,model.liveCard==rec.cards,(rec.companion != nil)==pair,
                          model.liveRate==rec.receipt.rate,model.liveCapacity==rec.receipt.capacityBytes>>20
                    else {throw ScopeError(key)}
                    if key.contains("-mv-") {
                        guard rec.allowsEstimate,rec.memory.view(columns:128)?.displayScales(card:rec.cards)==rec.scale?.scales
                        else {throw ScopeError(key+" scale")}
                    }
                }
                #if PXIE_NATIVE_DESK
                if key.contains("-active-") {
                    model.liveCapacity=16
                    model.liveRate = .mb200
                    model.liveCard=pair ? "AB":key.contains("-only-b-") ? "B":"A"
                    if key.contains("-square-") {
                        // Directly entering Live after front-end setup leaves
                        // discovery on the earlier snapshot until revalidated.
                        let before=F.feed(F.status(F.prepared(front:false))).read(previous:nil,force:true)
                        guard before.binding==model.devices.observation.binding, before.trusted != model.hardware
                        else {throw ScopeError(key+" stale fixture")}
                        model.devices.observation=before
                    }
                    model.startLive {try simulateLive($0,$1,$2)}
                    guard let memory=model.liveActive,model.locked,model.liveRecording==nil else {throw ScopeError(key)}
                    if key.contains("-only-b-") {
                        model.selectLiveGroup(.init(ports:[2]))
                        guard model.liveCard=="B",memory.companion==nil else {throw ScopeError(key+" B lock")}
                    }
                    while (memory.progress.bytes==0 || memory.companion?.progress.bytes==0) && model.busy {await Task.yield()}
                    guard model.liveError==nil,memory.detailView(.init(samples:256,edge:.up0))?.crossing != nil
                    else {throw ScopeError(key)}
                    model.releaseLive()
                    guard model.liveActive===memory else {throw ScopeError(key)}
                    if key.contains("-tab-test-") || key.contains("-square-") {
                        for card in pair ? ["B","A"]:["A"] {
                            model.startSquare(card)
                            var a=PXIeRingControl(),b=PXIeRingControl()
                            memory.updateCalibration(&a)
                            memory.companion?.updateCalibration(&b)
                            guard model.squareSource==card,model.squareLease==nil,
                                  (a.calibrationRequest != 0)==(card=="A"),
                                  (b.calibrationRequest != 0)==(card=="B"),
                                  model.squareCompatible("AB"),model.squareCompatible(card),
                                  !model.squareCompatible(card=="A" ? "B":"A") else {throw ScopeError(key+" calibration enable")}
                            model.stopSquare()
                            memory.updateCalibration(&a)
                            memory.companion?.updateCalibration(&b)
                            guard a.calibrationRequest==0,b.calibrationRequest==0,model.liveActive===memory,
                                  !memory.stopRequested else {throw ScopeError(key+" calibration stop")}
                        }
                        if pair {
                            model.startSquare("A")
                            model.startSquare("B")
                            var a=PXIeRingControl(),b=PXIeRingControl()
                            memory.updateCalibration(&a)
                            memory.companion?.updateCalibration(&b)
                            guard a.calibrationRequest != 0,b.calibrationRequest != 0,
                                  model.squareSources==["A","B"],model.squareCompatible("AB"),
                                  !model.squareCompatible("A"),!model.squareCompatible("B")
                            else {throw ScopeError(key+" both outputs")}
                            model.stopSquare("A")
                            memory.updateCalibration(&a)
                            memory.companion?.updateCalibration(&b)
                            guard a.calibrationRequest==0,b.calibrationRequest != 0,model.squareSource=="B"
                            else {throw ScopeError(key+" independent stop")}
                            model.stopSquare()
                        } else if model.canStartSquare("B") {throw ScopeError(key+" inactive board")}
                    }
                }
                #endif
                if key.contains("-clip-"),let memory=model.liveActive {
                    let clip=try DeskFeed.rolling(memory,"A").capture(samples:8192)
                    guard !memory.stopRequested else {throw ScopeError(key)}
                    content=AnyView(DeskClipWorkspace(desk:model,language:language,clip:clip,plot:.spectrum,showClip:.constant(true))
                        .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
                } else if key.contains("-analysis-") {
                    content=AnyView(DeskWorkspace(desk:model,language:language))
                } else {
                    content=AnyView(DeskLivePanel(desk:model,language:language,samples:key.contains("-samples-"),
                                               alignment:key.contains("-active-") ? .up0:.free))
                }
            } else if key.hasPrefix("bandwidth-") {
                let rows=[DeskBandwidthInput(id:"A0",rangeMV:1000,filter:300,ohms:50),
                          DeskBandwidthInput(id:"A1",rangeMV:2000,filter:300,ohms:1000000),
                          DeskBandwidthInput(id:"B0",rangeMV:10000,filter:175,ohms:1000000),
                          DeskBandwidthInput(id:"B1",rangeMV:500,filter:20,ohms:50)]
                let values=["A0":"500","A1":"100","B1":"25"]
                let binding=model.devices.observation.binding
                for (id,text) in values {model.devices.setProbeRating(text,input:id,for:binding)}
                precondition(model.devices.probeRatings==values)
                content=AnyView(VStack(alignment:.leading,spacing:15) {
                    Text(verbatim:"NI SD200  ·  PXIe-5160  ·  Buffer")
                        .font(.system(size:18,weight:.semibold))
                    DeskBandwidthGuide(desk:model,inputs:rows,expanded:true)
                }.padding(22).frame(width:wide ? 930:704)
                    .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
            } else if key.hasPrefix("pfi1-") {
                guard let a=DeskSMBSelection(.pfi1,in:model.devices,index:1),
                      let b=DeskSMBSelection(.pfi1,in:model.devices,index:2),!model.armed,
                      !model.sdDisconnected,model.sdTransfer==nil else {throw ScopeError(key)}
                #if PXIE_NATIVE_DESK
                let available=key.hasPrefix("pfi1-active-")
                let plan=model.probePlan(a)
                let passive=model.probePlan(a,factor:10)
                guard (passive != nil) == (!available && (model.hardware?.cards.first?.probe["ProbeVersion"] ?? 0)>=292),
                      passive?.pfi1 != false,model.probePlan(b,factor:10)==nil,model.probePlan(a,factor:2)==nil,
                      (plan != nil)==available,model.probePlan(b)==nil,
                      !available || (plan?.pfi1==true && plan?.action == .stream("A",1,1,"front"))
                else {throw ScopeError(key)}
                #endif
                var reading:DeskProbeResult?
                if key.hasPrefix("pfi1-replay-"),let path=ProcessInfo.processInfo.environment["SD200_PFI_FIXTURE"] {
                    let url=URL(fileURLWithPath:path)
                    guard let source=DeskProbeSource(url,card:"A") else {throw ScopeError(key)}
                    let answer=try await Task.detached {try DeskProbeJob(source).read()}.value
                    let item=try SD200Recording.open(url)
                    guard let trace=answer.trace,let gate=answer.burst,trace.matched==[0,2],
                          trace.levels[0] != nil,trace.levels[2] != nil,
                          trace.levels[1]==nil,trace.levels[3]==nil,
                          trace.columns.count==4,trace.columns.allSatisfy({$0.count==12500}),
                          trace.probeX==gate.trigger.probeX,item.focus>1,item.focus<=item.pages,
                          (item.focus-1)*RingOverview.pageGroups<=gate.startGroups[1]+62500,
                          gate.startGroups[1]+62500<item.focus*RingOverview.pageGroups
                    else {throw ScopeError(key)}
                    print("PFI1 replay",item.focus,trace.firstGroup,trace.levels.compactMap{$0})
                    reading=answer
                }
                let ratio=key.hasPrefix("pfi1-passive-") ? 10:1
                content=AnyView(DeskJackPanel(desk:model,selection:a,measured:reading,initialFactor:ratio)
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .background(DeskColor.background))
            } else if library,let path=ProcessInfo.processInfo.environment["SD200_RAM_FIXTURE"] {
                let url=URL(fileURLWithPath:path)
                let data=try Data(contentsOf:url)
                var offset=0
                let ram=StreamMemory()
                let sidecar=url.deletingLastPathComponent().appendingPathComponent("A-front.json")
                if FileManager.default.fileExists(atPath:sidecar.path) {
                    try ram.put(Data(contentsOf:sidecar),"A-front.json")
                }
                try RingFile.readImage(card:"A",into:ram,bytes:data.count) { count in
                    guard count<=data.count-offset else {throw StreamMemory.invalid}
                    defer {offset+=count}
                    return data.subdata(in:offset..<(offset+count))
                }
                try ram.seal()
                guard ram.wave("A")?.report.origin=="fixture",offset==data.count,
                      let status=model.hardware else {throw ScopeError(key)}
                try model.rememberMemory(ram,status:status)
                if savedLibrary {
                    let temporary=FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
                        .appendingPathComponent(UUID().uuidString,isDirectory:true)
                    try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:false)
                    defer {try? FileManager.default.removeItem(at:temporary)}
                    let entry=model.memoryRecords[0]
                    guard entry.saveTiming==nil,entry.arrayURL==nil else {throw ScopeError(key)}
                    let export=entry.arrayName("A").map {temporary.appendingPathComponent($0)}
                    let wave=ram.wave("A")!
                    let absent=wave.report.front != nil && wave.image?.front==nil
                    guard absent==(export==nil) else {throw ScopeError(key+" eligibility")}
                    model.saveMemory(entry,in:temporary)
                    if let export {
                        guard entry.arrayKeys==["A"],export.lastPathComponent.hasPrefix("SD200-fixture-A-")
                        else {throw ScopeError(key+" target")}
                        model.exportMemoryArrays(entry,card:"A",to:export)
                        guard model.memoryRecords[0].arrayProgress != nil,model.memoryRecords[0].progress != nil,
                              !model.locked else {throw ScopeError(key+" jobs")}
                    }
                    // The unoptimized app validates every code of a 285 MiB record
                    // while a second worker saves the archive on the same volume.
                    for _ in 0..<24000 {
                        if !model.memoryRecords[0].saving {break}
                        try await Task.sleep(nanoseconds:5_000_000)
                    }
                    guard !model.memoryRecords[0].saving else {throw ScopeError(key+" export timeout")}
                    if let export {
                        guard model.memoryRecords[0].arrayURL==export,model.memoryRecords[0].arrayCards=="A",
                              FileManager.default.fileExists(atPath:export.appendingPathComponent("A.npy").path)
                        else {throw ScopeError(key+" NPY "+(model.memoryRecords[0].arrayError ?? "missing"))}
                    }
                    guard let row=model.memoryRecords.first,row.saved != nil,row.arrayError==nil,row.failure==nil,
                          let timing=row.saveTiming,timing.waveformBytes==data.count,timing.waveforms==1
                    else {throw ScopeError(key)}
                }
                content=AnyView(DeskRAMLibrary(desk:model,timingExpanded:savedLibrary)
                    .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
            } else if key.hasPrefix("range-") {
                if key.contains("-one-") {
                    guard let row=model.frontRows.first(where:{$0.id==model.devices.selectedCard}) else {throw ScopeError(key)}
                    model.editFront(row,input:model.devices.input,.separate(true))
                }
                guard let s=model.rangeSelection,!model.sdDisconnected,!model.armed else {throw ScopeError(key)}
                var plan=DeskRangePlan()
                if !key.contains("-empty-") {plan.primary=DeskRangeEntry(low:"−160",high:"430")}
                if key.contains("-both-") {plan.other=DeskRangeEntry(low:"-900",high:"150")}
                if key.contains("-over-") {plan.primary=DeskRangeEntry(low:"25000",high:"25001")}
                if key.contains("-one-") {plan.primary=DeskRangeEntry(low:"0",high:"41.875")}
                content=AnyView(DeskRangePanel(desk:model,selection:s,plan:plan)
                    .frame(maxWidth:.infinity,maxHeight:.infinity).background(DeskColor.background))
            } else if let signal {
                guard let map=DeskSignalMap(model.devices),map.current(in:model.devices),
                      model.signalIndex(map,choice:signal)==(signal.card=="A" ? 1:2),
                      !model.armed,!model.sdDisconnected,model.sdTransfer==nil else {throw ScopeError(key)}
                content=AnyView(DeskSignalPanel(desk:model,map:map,preview:signal)
                    .frame(maxWidth:.infinity,maxHeight:.infinity).background(DeskColor.background))
            } else if key.hasPrefix("finder-") {
                guard let status=model.hardware,let target=try? SD200Target(status) else {throw ScopeError(key)}
                model.devices.preferred = .dual
                guard let plan=model.streamPlan(target),plan.both else {throw ScopeError(key)}
                let limit=SD200StreamCost.copies*RingWriter.requiredMemory(seconds:150,both:true)
                let desired=DeskStreamFinder.Filter(minimum:"125",priority:.rate,shared:true)
                let short=DeskStreamFinder.Filter(minimum:"901",priority:.space,shared:true)
                let offline=DeskStreamFinder.Filter(minimum:"14",priority:.space,shared:false)
                content=AnyView(VStack(alignment:.leading,spacing:12) {
                    Text(verbatim:"NI SD200  ·  PXIe-5160 A + B  ·  "+L("Find a duration")).font(.headline)
                    DeskStreamFinder(plan:plan,offline:false,free:.constant(limit),filter:desired) {_ in preconditionFailure()}
                    DeskStreamFinder(plan:plan,offline:false,free:.constant(limit-1),filter:desired) {_ in preconditionFailure()}
                    DeskStreamFinder(plan:plan,offline:false,free:.constant(limit),filter:short) {_ in preconditionFailure()}
                    DeskStreamFinder(plan:plan,offline:true,free:.constant(nil),filter:offline) {_ in preconditionFailure()}
                    DeskStreamFinder(plan:plan,offline:true,free:.constant(limit),filter:offline) {_ in preconditionFailure()}
                }.padding(15).frame(width:600)
                    .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
            } else if key.hasPrefix("threshold-") {
                let text=key.hasSuffix("-between") ? "-40.125":key.hasSuffix("-outside") ? "500":"40"
                guard let draft=model.frontTriggerDraft,(draft.profile==nil)==tables.isEmpty else {throw ScopeError(key)}
                if !tables.isEmpty {
                    guard draft.estimate(text,rising:true) != nil else {throw ScopeError("No preview for "+draft.source)}
                }
                content=AnyView(VStack(alignment:.leading,spacing:14) {
                    Text(verbatim:"NI SD200  ·  PXIe-5160  ·  "+draft.source).font(.system(size:19,weight:.semibold))
                    DeskFrontGrid(desk:model)
                    Divider()
                    DeskDraftTriggerView(draft:draft,text:text,rising:true,expanded:true)
                }.font(.system(size:12)).padding(20).frame(width:wide ? 940:740)
                    .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:10))
                    .frame(maxWidth:.infinity,maxHeight:.infinity)
                    .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
            } else if let action {
                guard let status=model.hardware, let target=try? SD200Target(status) else { throw ScopeError(key) }
                let plan=SD200Plan(target:target,action:action)
                let staged=key.hasPrefix("pipe-live")
                let stream=waiting ? SD200StreamMonitor(action,forward:staged):nil
                if key.hasPrefix("pipe-"),let stream {
                    let shape=RingLayout(bulk:.large500)
                    if staged || key.hasPrefix("pipe-receive") {
                        var raw=Data(capacity:PXIeStreamWindowBytes)
                        for i in 0..<(PXIeStreamWindowBytes/2) {
                            let x=Double(i/4)/3840.0,lane=Double(i%4)
                            let code=Int16(300*sin(2*Double.pi*(x*(4+lane)+lane/8)))
                            var sample=(code << 6).littleEndian
                            withUnsafeBytes(of:&sample) {raw.append(contentsOf:$0)}
                        }
                        let window=staged ? 640*shape.units:shape.logicalLimit(4)
                        stream.push(.init(name:"A",index:window-1,target:shape.logicalLimit(4),
                                          divisor:shape.divisor(4),bytes:raw,hostBytesPerSecond:498378144))
                        if staged {try stream.received(windows:window)}
                        else {stream.showHandoff(.init(receiving:true,done:1255516672,total:2043390269))}
                    } else {
                        stream.showHandoff(.init(receiving:false,done:795872512,total:2043388592))
                    }
                }
                let full=waiting ? plan.finitePreview():nil
                let run=DeskTransfer(plan,step:step,startsCold:key.hasPrefix("guided-"))
                if key.hasPrefix("pipe-live-analysis"),let stream {
                    model.status=run.label
                    content=AnyView(DeskStreamWorkspace(desk:model,language:language,monitor:stream,run:run)
                        .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
                } else {
                    content=AnyView(DeskTransferWorkspace(run:run,stream:stream,full:full,stopping:false)
                        .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
                }
            } else {
                content=AnyView(DeskWorkspace(desk:model,language:language))
            }
            let view=content.frame(width:CGFloat(w),height:CGFloat(h)).environment(\.colorScheme,.dark)
                .overlay(alignment:.bottomTrailing) {
                    if map {
                        Text(verbatim:tables.isEmpty ? "OFFLINE  ·  SIMULATED PCI":"OFFLINE  ·  SIMULATED PCI  ·  ARCHIVED TABLES")
                            .font(.caption.monospaced()).padding(6).background(.black).foregroundStyle(.orange)
                    }
                }
            let bounds = NSRect(x:0,y:0,width:w,height:h)
            let window = NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named:.darkAqua)
            let host = NSHostingView(rootView:view)
            host.frame = bounds
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:key.contains("-analysis-") ? 800_000_000:180_000_000)
            host.layoutSubtreeIfNeeded()
            #if PXIE_NATIVE_DESK && os(macOS)
            if key.contains("rolling-active-") && key.contains("-analysis-") && !key.contains("-clip-") {
                // The trigger switch is in the toolbar, and the buttons to
                // its right still fit in the window.
                func modes(_ view:NSView)->[NSRect] {
                    if let mode=view as? NSSegmentedControl {return [mode.convert(mode.bounds,to:host)]}
                    return view.subviews.flatMap(modes)
                }
                let bar=modes(host).filter {$0.maxY<=90 && $0.height<40}
                guard let area=bar.first,bar.count==1,model.liveRunWidth>100,
                      area.maxX+10+model.liveRunWidth+8<=CGFloat(w) else {
                    throw ScopeError(key+" toolbar \(bar) \(model.liveRunWidth)")
                }
            }
            #endif
            if key.contains("-tab-test-") {
                window.isOpaque=false
                window.ignoresMouseEvents=true
                window.alphaValue=0
                window.orderBack(nil)
                window.displayIfNeeded()
                try await Task.sleep(nanoseconds:150_000_000)
                func capture(_ name:String)throws {
                    host.layoutSubtreeIfNeeded()
                    guard let image=host.bitmapImageRepForCachingDisplay(in:bounds) else {throw ScopeError(key)}
                    host.cacheDisplay(in:bounds,to:image)
                    try image.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name+".png"))
                }
                func receiver(_ view: NSView) -> PlotTrackpad.Receiver? {
                    if let target = view as? PlotTrackpad.Receiver { return target }
                    for child in view.subviews {
                        if let target = receiver(child) { return target }
                    }
                    return nil
                }
                // In free run, the same short preview can contain a plateau,
                // too few crossings, irregular crossings, or a stable period.
                let free=DeskModel()
                let ring=try RollingMemory(rate:.mb125,capacityMiB:1)
                let feed=DeskFeed.rolling(ring,"A")
                let plot=DeskWorkspace(desk:free,language:language).signalWorkspace(receiving:true)
                    .frame(width:1127,height:775)
                let panel=NSHostingView(rootView:plot)
                panel.frame=NSRect(x:0,y:0,width:1127,height:775)
                let fixture=NSWindow(contentRect:panel.frame,styleMask:[.borderless],backing:.buffered,defer:false)
                fixture.contentView=panel
                var frames=[NSRect]()
                for (i,period) in [0,4096,256,0,256,4096].enumerated() {
                    var data=Data(count:8192*4)
                    data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                        let words=raw.bindMemory(to:Int16.self)
                        for j in 0..<8192 {
                            let value:Int16=period>0 && j%period<period/2 ? 300:0
                            words[2*j]=value<<6
                            words[2*j+1]=value<<5
                        }
                    }
                    try ring.append(data,tail:Data(),at:UInt64(i*data.count),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
                    _=try await free.updateFeed(feed,samples:8192,estimate:false,after:nil)
                    await free.refreshHistory(ring)
                    try await Task.sleep(nanoseconds:60_000_000)
                    panel.layoutSubtreeIfNeeded()
                    guard !free.armed,let receiver=receiver(panel) else {throw ScopeError("Missing free-run time plot")}
                    let rect=receiver.convert(receiver.bounds,to:panel)
                    frames.append(rect)
                    let warning=DeskPeriodNotice.warning(free.stats[free.primary],timed:true)
                    print("Free run",period,warning?.title ?? "—",rect)
                    guard (warning != nil)==(period==4096) else {throw ScopeError("Unexpected free-run measurements")}
                }
                fixture.contentView=nil
                guard Set(frames.map(\.height)).count==1,Set(frames.map(\.minY)).count==1 else {
                    throw ScopeError("Free-run plot moved: \(frames)")
                }
                guard let target = receiver(host), let analysis = target.desk,
                      let live = model.liveActive, analysis.plot == .time,
                      target.visibleRect.width > 100 else { throw ScopeError("Missing Live plot receiver") }
                for (code, expected) in [(124, DeskPlot.spectrum), (123, DeskPlot.time)] {
                    guard let arrow = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, characters: code == 124 ? "\u{f703}" : "\u{f702}",
                        charactersIgnoringModifiers: code == 124 ? "\u{f703}" : "\u{f702}",
                        isARepeat: false, keyCode: UInt16(code)) else { throw ScopeError(key) }
                    NSApp.sendEvent(arrow)
                    try await Task.sleep(nanoseconds: 250_000_000)
                    guard analysis.plot == expected, model.liveActive === live, !live.stopRequested else {
                        throw ScopeError("Live navigation failed at " + expected.rawValue)
                    }
                }
                try capture("tabs-before")
                var event=0
                // Fixed hit targets in the 1450 x 870 Chinese Live fixture.
                for (name,x) in [("Spectrum",414),("bus",838),("bus",838),("Spectrum",414),("Time",380)] {
                    let point=NSPoint(x:CGFloat(x),y:bounds.height-30)
                    guard window.isVisible,window.alphaValue==0,bounds.contains(point),window.contentView===host else {throw ScopeError(key)}
                    for kind:NSEvent.EventType in [.leftMouseDown,.leftMouseUp] {
                        event+=1
                        guard let mouse=NSEvent.mouseEvent(with:kind,location:point,modifierFlags:[],
                            timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                            context:nil,eventNumber:event,clickCount:1,pressure:kind == .leftMouseDown ? 1:0),
                            mouse.window===window else {throw ScopeError(key)}
                        NSApp.sendEvent(mouse)
                        try await Task.sleep(nanoseconds:30_000_000)
                    }
                    try await Task.sleep(nanoseconds:250_000_000)
                    guard analysis.plot == (name == "bus" ? .logic : DeskPlot(rawValue:name)),
                          model.liveActive === live, !live.stopRequested else { throw ScopeError("Wrong Live tab: " + name) }
                    try capture("tabs-"+String(event)+"-"+name)
                }
                analysis.inspector=1
                analysis.selectTriggerInput(analysis.frame.channels[1])
                guard let lane=Lane.make(analysis).first(where:{$0.name==analysis.triggerChannel}),
                      abs(lane.level(at:lane.y(7.5))-7.5)<1e-8,
                      analysis.inputLabel(lane.name)=="A·CH1" else {throw ScopeError("Live input axes")}
                try await Task.sleep(nanoseconds:250_000_000)
                try capture("trigger-axes")
                func dragAxis(_ start:NSPoint,_ end:NSPoint) async throws {
                    for (kind,p) in [(NSEvent.EventType.leftMouseDown,start),(.leftMouseDragged,end),(.leftMouseUp,end)] {
                        event+=1
                        guard let mouse=NSEvent.mouseEvent(with:kind,location:NSPoint(x:p.x,y:bounds.height-p.y),
                            modifierFlags:[],timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                            context:nil,eventNumber:event,clickCount:1,pressure:kind == .leftMouseUp ? 0:1)
                        else {throw ScopeError(key)}
                        NSApp.sendEvent(mouse)
                        try await Task.sleep(nanoseconds:40_000_000)
                    }
                    try await Task.sleep(nanoseconds:200_000_000)
                }
                let probePoint=NSPoint(x:120,y:135)
                let probeScale=TriggerScale(calibration:nil,estimated:true,probeFactor:10)
                guard probeScale.axisText(-125.4,.millivolts)=="-1254mV",
                      probeScale.axisText(125.4,.volts)=="1.25V" else {throw ScopeError("Live axis units")}
                let originalInput=analysis.primary
                for factor in [10,1] {
                    try await dragAxis(probePoint,probePoint)
                    guard analysis.liveProbeFactors==[factor,1],analysis.primary==originalInput,
                          analysis.adcScale(analysis.frame.channels[0])?.probeFactor==Double(factor)
                    else {throw ScopeError("Live probe button: \(analysis.liveProbeFactors)")}
                    try capture("live-probe-\(factor)x")
                }
                let oldLevel=analysis.trigger.level
                let beforeTrigger=analysis.viewport
                try await dragAxis(.init(x:1098,y:477),.init(x:1098,y:451))
                guard analysis.armed,analysis.trigger.level>oldLevel,analysis.viewport==beforeTrigger,
                      analysis.match != nil else {throw ScopeError("Live level drag")}
                func leftTime()->String {
                    analysis.xValue(-Int((analysis.fullTriggerOffset*Double(analysis.frame.count-1)).rounded()))
                }
                let origin=leftTime(),level=analysis.trigger.level
                analysis.trigger.level=10000
                for _ in 0..<40 where analysis.match != nil {try await Task.sleep(nanoseconds:50_000_000)}
                guard analysis.match==nil,leftTime()==origin else {
                    throw ScopeError("Live trigger loss: \(origin) → \(analysis.xValue(0)), match \(String(describing:analysis.match)), pinned \(String(describing:analysis.panTrigger))")
                }
                analysis.trigger.level=level
                for _ in 0..<40 where analysis.match==nil {try await Task.sleep(nanoseconds:50_000_000)}
                guard analysis.alignedTriggerSample != nil,leftTime()==origin else {throw ScopeError("Live reacquisition failed")}
                let marker=73+1018*analysis.trigger.position
                let originView=analysis.horizontalView
                let bufferTarget=Double(originView.index(at:(390.0-73)/1018))/Double(originView.bounds.count-1)
                try await dragAxis(.init(x:marker,y:167),.init(x:390,y:167))
                guard abs(analysis.trigger.position-bufferTarget)<0.03,model.liveActive===live,!live.stopRequested,
                      abs(analysis.plotTriggerPosition-(390.0-73)/1018)<0.02,analysis.triggerPreview==nil,
                      analysis.viewport==beforeTrigger,analysis.match != nil
                else {throw ScopeError("Live position drag")}
                try capture("trigger-dragged")
                let inputs=analysis.frame.channels,trigger=analysis.trigger
                let swap=LaneMotion(start:0,origins:[inputs[0]:0.25,inputs[1]:0.75])
                let middle=swap.position(inputs[0],to:0.75,at:LaneMotion.duration/2)
                let reverse=LaneMotion(start:LaneMotion.duration/2,origins:[inputs[0]:middle])
                guard middle==0.5,swap.position(inputs[1],to:0.25,at:LaneMotion.duration)==0.25,
                      reverse.position(inputs[0],to:0.25,at:reverse.start)==middle,
                      reverse.position(inputs[0],to:0.25,at:1)==0.25
                else {throw ScopeError("Lane animation continuity")}
                try await dragAxis(.init(x:43,y:275),.init(x:43,y:475))
                guard analysis.visible==[inputs[1],inputs[0]],analysis.vertical.isEmpty,
                      analysis.viewport==beforeTrigger,analysis.trigger==trigger,analysis.triggerChannel==inputs[1]
                else {throw ScopeError("Stacked lane order")}
                analysis.stacked=false
                analysis.select(inputs[0])
                analysis.inspector=2
                try await Task.sleep(nanoseconds:200_000_000)
                let boxes=Lane.overlayLabels(Lane.make(analysis),in:PlotGeometry(CGSize(width:1094,height:444)))
                guard let upper=boxes[inputs[1]],let lower=boxes[inputs[0]],upper.maxY<=lower.minY
                else {throw ScopeError("Overlapping channel labels")}
                try capture("overlay-labels")
                try await dragAxis(.init(x:43,y:356),.init(x:43,y:356))
                guard analysis.primary==inputs[1] else {throw ScopeError("Overlay label selection")}
                try await dragAxis(.init(x:43,y:394),.init(x:43,y:461))
                guard analysis.primary==inputs[0],analysis.vertical[inputs[1]]==nil,
                      (analysis.vertical[inputs[0]]?.shift ?? 1)<0,analysis.viewport==beforeTrigger,
                      analysis.trigger==trigger else {throw ScopeError("Overlay shift")}
                try capture("analysis-shifted")
                analysis.stacked=true
                guard analysis.visible==[inputs[1],inputs[0]],Lane.make(analysis).allSatisfy({$0.shift==0})
                else {throw ScopeError("Overlay offset leaked into stacked lanes")}
                analysis.zoomTime(0.001)
                for _ in 0..<100 where analysis.historyTrace?.span != 65536 {try await Task.sleep(nanoseconds:100_000_000)}
                guard analysis.historyTrace?.span==65536,analysis.analysisSamples==65536,live.capacity==16<<20,
                      analysis.historyView?.travel==0,analysis.trigger==trigger,
                      analysis.rawHistoryHit != nil,analysis.totalMatches>0
                else {throw ScopeError("Live memory time axis")}
                try capture("live-memory-axis")
                analysis.zoomTime(8)
                for _ in 0..<50 where analysis.historyTrace?.span != analysis.horizontalView.range.count {
                    try await Task.sleep(nanoseconds:100_000_000)
                }
                guard analysis.horizontalView.travel>0,analysis.stats[analysis.primary]?.count==analysis.horizontalView.range.count
                else {throw ScopeError("Live selection measurements")}
                try capture("live-memory-zoom")
                let beforePan=analysis.trigger
                let lineX=73+1018*beforePan.position
                try await dragAxis(.init(x:lineX,y:285),.init(x:lineX+80,y:285))
                guard analysis.trigger==beforePan else {throw ScopeError("Live pan moved the trigger axis")}
                try await dragAxis(.init(x:568,y:655),.init(x:1061,y:655))
                for _ in 0..<50 where analysis.horizontalView.position<0.95 || analysis.panTrigger==nil {
                    try await Task.sleep(nanoseconds:100_000_000)
                }
                guard analysis.horizontalView.position>0.95,analysis.trigger==beforePan,analysis.panTrigger != nil,
                      (analysis.stats[analysis.primary]?.peakToPeak ?? 0)>0
                else {throw ScopeError("Live overview drag")}
                try capture("live-memory-drag")
                analysis.followLatest()
            }
            guard let rep = host.bitmapImageRepForCachingDisplay(in:bounds) else { throw ScopeError(key) }
            host.cacheDisplay(in:bounds,to:rep)
            guard let png = rep.representation(using:.png,properties:[:]), png.count > 13000 else {
                throw ScopeError("Empty device panel: " + key)
            }
            try png.write(to:folder.appendingPathComponent(key+".png"),options:.withoutOverwriting)
            // Exercise navigation while the view is mounted. Removing
            // the content triggers the normal window-close stop handler.
            defer { window.contentView=nil;window.close() }
            #if PXIE_NATIVE_DESK
            if key.hasPrefix("clock-sync-"),model.clockNote != nil {
                // No file belongs to the virtual measurement. An attempt
                // to inspect it must not alter the card or end the session.
                let pending=model.clockPending,old=model.page.id
                model.reviewClock()
                while model.clockLoading {await Task.yield()}
                guard model.clockMessage != nil,model.showingClock,model.clockPending==pending,
                      model.page.id==old,!model.locked,model.corrected==nil else {throw ScopeError(key)}
            }
            if key.hasPrefix("live-rolling-paired-active-") {
                guard model.liveActive?.companion != nil else {throw ScopeError(key)}
                model.stop()
                while model.busy {await Task.yield()}
                guard model.liveActive==nil,!model.liveUnsaved,model.liveRecording==nil,
                      !model.sdStopping,model.liveError != nil else {throw ScopeError(key)}
            }
            if key.hasPrefix("live-rolling-paired-archive-") {
                guard let rec=model.liveRecording else {throw ScopeError(key)}
                model.inspectLive(start:rec.groups-128,count:128,estimate:false)
                while model.busy {await Task.yield()}
                guard model.frame.values.count==4,model.frame.nominalClock,model.liveError==nil,
                      model.frame.metadata.details["relativeDelayVerified"]=="false" else {throw ScopeError(key)}
            }
            if key.hasPrefix("live-rolling-active-") {
                guard !model.sdStopping else {throw ScopeError("Live stopped before switching")}
                model.stopForSettings(buffer:true)
                guard model.sdStopping else {throw ScopeError(key+" step 1")}
                while model.busy {await Task.yield()}
                guard model.liveActive==nil,model.liveUnsaved,model.liveRecording != nil,
                      !model.sdStopping,model.liveError==nil else {throw ScopeError(key+" step 2")}
                if key.contains("-only-b-") {
                    guard model.liveRecording?.receipt.card=="B",model.liveRecording?.companion==nil
                    else {throw ScopeError(key+" B receipt")}
                }
                guard model.devices.bufferMode,!model.showingLive,model.liveUnsaved else {throw ScopeError(key+" Buffer transition "+String(describing:[model.devices.bufferMode,model.showingLive,model.locked,model.devices.displaying]))}
                model.openHardwareSettings()
                guard !model.devices.bufferMode,!model.showingLive,model.devices.displaying,model.devices.jump?.place == .overview,model.liveUnsaved else {throw ScopeError(key+" step 4")}
                model.presentLive()
                guard model.showingLive,model.liveUnsaved else {throw ScopeError(key+" step 5")}
                model.openLive(folder)
                guard model.liveError != nil,model.liveUnsaved,!model.busy else {throw ScopeError(key+" step 6")}
                let j=model.liveRecording!.groups-128
                model.inspectLive(start:j,count:128,estimate:false)
                while model.busy {await Task.yield()}
                guard model.frame.first==2*j,model.frame.values.count==2,model.liveUnsaved,!model.showingLive,
                      model.liveError==nil,model.frame.values.values.allSatisfy({$0.count==256}) else {throw ScopeError(key+" step 7")}
                model.releaseLive()
                guard model.liveRecording==nil,!model.liveUnsaved else {throw ScopeError(key+" step 8")}
            }
            #endif
            print(key,rep.pixelsWide,rep.pixelsHigh,png.count)
            return png
        }
        #if PXIE_NATIVE_DESK
        if ProcessInfo.processInfo.environment["SCOPE_TEST_TABS"]=="1" {
            let cards=F.prepared(front:true),rate=RollingRate.mb200
            var path=PXIeRollingPath()
            guard PXIeRollingAt(rate.selector,0,&path)==1 else {throw ScopeError("Missing test path")}
            let end=Int(path.ready)+8192
            var row=cards[1].probe
            let closed:[String:Int]=["RollingRound":1,"RollingMethod":Int(rate.method),"RollingFrames":1,
                "RollingStop":end,"RollingRaw":end,"RollingPrevious":0,"RollingReady":1,"RollingRestored":1,
                "RollingReturned":1,"RollingFailure":0,"RollingRetained":0,"RollingIssue":0,"RollingClock":31,
                "RollingRatio":0x02000000|rate.divisor,"RollingFront":Int(PXIeRollingFront),
                "RollingHighWater":1,"RollingBytes":Int(path.end)]
            row.merge(closed){_,new in new}
            let attempts=folder.appendingPathComponent("input-attempts")
            defer {try? FileManager.default.removeItem(at:attempts)}
            func reserve(_ fields:[String:Int]) throws {
                let suffix=try TopazClient.inputAttemptSuffix(fields)
                try TopazClient.reserve(directory:attempts.appendingPathComponent("Input"+suffix),
                                        cardID:"0x123-binding-456")
            }
            try reserve([:])
            try reserve(row)
            var later=row
            later["RollingRound"]=14
            try reserve(later)
            for prior in [[:],row,later] {
                guard (try? reserve(prior))==nil else {throw ScopeError("Duplicate input reservation")}
            }
            for field in ["RollingReady","RollingRestored","RollingReturned","RollingFailure",
                          "RollingIssue","RollingRetained","RollingRound"] {
                var invalid=later
                invalid[field]=nil
                guard (try? TopazClient.inputAttemptSuffix(invalid))==nil else {throw ScopeError(field)}
            }
            func pair(_ fields:[String:Int])->[Endpoint] {[cards[0],F.card(2,fields:fields),cards[2]]}
            let target=try SD200Target(F.status(pair(row)))
            guard target.actions(seconds:4).contains(.input("A")),let preset=TomicFrontPreset(snapshot:row),
                  let key=(0..<1024).lazy.compactMap({SenseChoice(key:$0,preset:preset,version:F.version)}).first
            else {throw ScopeError("Missing Buffer after Live")}
            for receipt in [InputReport.publication(key,0,81,InputDeadline.standard.us,0),
                            InputReport.publication(key,2,13,6500,1378)] {
                let next=try SD200Target(F.status(pair(row.merging(receipt){_,new in new})))
                guard next.liveRound(card:"A")==2 else {throw ScopeError("Missing Live after Buffer")}
                let timeout=DeskBufferTimeout(next,card:"A")
                guard (timeout != nil)==(receipt["InputRecords"]==0),DeskBufferTimeout(next,card:"B")==nil
                else {throw ScopeError("Unexpected Buffer timeout")}
                if timeout != nil {
                    _=try await snapshot("buffer-mode-edge-timeout-zh",pair(row.merging(receipt){_,new in new}),wide:true)
                }
            }
            var bad=row
            bad["RollingReturned"]=0
            let invalid=try SD200Target(F.status(pair(bad)))
            guard invalid.actions(seconds:4).isEmpty,invalid.liveRound(card:"A")==nil else {throw ScopeError("Unsafe restart")}
            let previous=[F.bridge(),F.card(2,fields:["ProbeVersion":F.version-1]),F.card(3,fields:["ProbeVersion":F.version-1])]
            let pending=[F.bridge(),F.card(2,fields:["ProbeVersion":F.version-2]),F.card(3,fields:["ProbeVersion":F.version-2])]
            _=try await snapshot("driver-guide-pending-zh",pending)
            _=try await snapshot("driver-guide-pending-unplugged-zh",pending)
            _=try await snapshot("driver-guide-reconnect-zh",previous)
            _=try await snapshot("driver-guide-update-en",previous)
            _=try await snapshot("square-output-zh",pair(row),wide:true)
            _=try await snapshot("pfi1-passive-zh",cards)
            _=try await snapshot("live-rolling-zh",cards)
            _=try await snapshot("live-rolling-active-only-b-analysis-zh",cards)
            _=try await snapshot("buffer-mode-edge-zh",pair(row),wide:true)
            language.choose(.english)
            _=try await snapshot("square-output-en",cards)
            _=try await snapshot("buffer-mode-en",F.prepared(front:true))
            language.choose(.system)
            _=try await snapshot("live-rolling-paired-active-square-analysis-zh",cards)
            _=try await snapshot("live-rolling-active-tab-test-analysis-zh",F.prepared(front:true))
            return
        }
        _=try await snapshot("scope-playback-analysis-zh",F.prepared(front:true),wide:true)
        _=try await snapshot("live-rolling-active-narrow-analysis-zh",F.prepared(front:true))
        _=try await snapshot("live-rolling-active-clip-analysis-zh",F.prepared(front:true))
        _=try await snapshot("live-rolling-active-analysis-zh",F.prepared(front:true))
        _=try await snapshot("live-rolling-paired-active-analysis-zh",F.prepared(front:true))
        // The English labels in the toolbar are longer.
        language.choose(.english)
        _=try await snapshot("live-rolling-active-narrow-analysis-en",F.prepared(front:true))
        _=try await snapshot("live-rolling-active-analysis-en",F.prepared(front:true))
        language.choose(.system)
        _=try await snapshot("pipe-live-analysis-zh",F.prepared(front:true),wide:true,
                             action:.stream("A",4,1,BulkRate.large500.token),waiting:true)
        if ProcessInfo.processInfo.environment["SCOPE_TEST_FEED_ONLY"]=="1" {return}
        #endif
        _=try await snapshot("bandwidth-zh",F.prepared(front:true))
        let first = try await snapshot("dual-zh",pair)
        let second = try await snapshot("input-b",pair,index:2,wide:true)
        let third = try await snapshot("controller",pair,index:0)
        _=try await snapshot("controller-only",[controller],index:0)
        _=try await snapshot("controller-old",legacy,index:0,wide:true)
        _=try await snapshot("controller-extra-pci",pair,index:0)
        _=try await snapshot("controller-mixed",[controller,F.card(2,inputs:4),b],index:0)
        _=try await snapshot("card-extra-pci",pair,index:1)
        _ = try await snapshot("prepared",F.prepared())
        let ready=F.prepared(front:true)
        #if PXIE_NATIVE_DESK
        do {
            func state(_ method:Int,_ round:Int,_ service:UInt64?=nil,_ held:Int=0,link:Bool=false,timeout:Bool=false)->Chassis {
                var rows=[F.bridge()]
                for port in [2,3] {
                    var p=["RollingRound":round,"RollingMethod":method,"RollingReady":0,
                           "RollingRetained":held,"RollingStage":1,"RollingFailure":5,"RollingIssue":0,
                           "RollingErrorAt":0x20a50,"RollingErrorValue":0x3c076,"RollingRestored":1,
                           "RollingFrames":0]
                    if link {
                        p.merge(["RollingStage":12,"RollingFailure":1,"RollingIssue":3,"RollingFrames":72,
                                 "RollingErrorAt":0x201f8,"RollingErrorValue":0xc03]) {_,new in new}
                    }
                    if timeout {
                        p.merge(["RollingStage":5,"RollingFailure":7,"RollingFrames":24321,"RollingHighWater":4,
                                 "RollingErrorAt":0x210a8,"RollingErrorValue":0]) {_,new in new}
                    }
                    rows.append(F.card(port,service:port==3 ? service:nil,fields:p))
                }
                return Chassis(rows)
            }
            let prior=state(PXIeRolling4,1)
            func details(_ end:Chassis)->[String] {
                SD200Live.failureDetails(prior,end,card:"AB",rate:.mb4)
            }
            let stopped=details(state(PXIeRollingPair4,2))
            let link=SD200Live.failureDetails(prior,state(PXIeRolling4,2,link:true),card:"A",rate:.mb4)
            precondition(link.count==1 && link[0].contains("12/1/3") && link[0].contains(L("DMA link verification failed. Capture stopped.")))
            let timeout=SD200Live.failureDetails(prior,state(PXIeRolling200,2,timeout:true),card:"A",rate:.mb200)
            precondition(timeout.count==1 && timeout[0].contains("5/7/0") && timeout[0].contains("4/4") &&
                         timeout[0].contains(L("Live DMA timed out waiting for the next transfer.")) && !timeout[0].contains("BAR0"))
            precondition(stopped.count==2 && stopped[0].hasPrefix("A ·") && stopped[1].hasPrefix("B ·"))
            precondition(stopped.allSatisfy {$0.contains("BAR0+0x20a50 = 0x3c076") && $0.contains("1/5/0")})
            precondition(details(state(PXIeRollingPair4,1)).isEmpty)
            precondition(details(state(PXIeRollingPair4,3)).isEmpty)
            precondition(details(state(PXIeRollingPair4,2,555)).isEmpty)
            precondition(details(state(PXIeRollingPair20,2)).isEmpty)
            precondition(details(state(PXIeRollingPair4,2,nil,1)).allSatisfy {
                $0.contains(L("Check PCI and DMA status before continuing."))
            })
            print("Live failure · v300 START, fresh method and service, recovery state checked")
            if let path=ProcessInfo.processInfo.environment["SCOPE_TEST_PILOT_STOP"] {
                let sample=try JSONDecoder().decode(InstrumentStatus.self,
                    from:Data(contentsOf:URL(fileURLWithPath:path)))
                let actual=sample.cards.map(\.probe)
                precondition(DeskClockEvidence.pilotStop(actual,group:1)?.contains("19")==true)
                precondition(DeskClockEvidence.pilotStop(actual.reversed(),group:1)==nil)
                precondition(DeskClockEvidence.pilotStop(actual,group:2)==nil)
                for (i,k) in [(0,"JointControl"),(0,"JointRouteRestored"),(1,"JointRecords"),
                              (1,"JointState"),(1,"PCICommand"),(0,"JointEventBytes"),(1,"JointRetained")] {
                    var changed=actual
                    changed[i][k]! ^= 1
                    precondition(DeskClockEvidence.pilotStop(changed,group:1)==nil)
                }
                print("v302 checkpoint 19 and nine incorrect stop reports distinguished")
            }
        }
        #endif
        let loopback=[controller]+[2,3].map { port in
            F.card(port,fields:ready[port-1].probe.merging(["AnalogRangeMV":10000]) {_,v in v})
        }
        func paths(_ language:String) async throws {
            #if PXIE_NATIVE_DESK
            _=try await snapshot("clock-sync-"+language,ready)
            _=try await snapshot("clock-sync-verified-"+language,calibrated(4).0)
            _=try await snapshot("clock-sync-complete-"+language,calibrated(7).0)
            _=try await snapshot("clock-sync-wide-pulse-verified-"+language,calibrated(4,wide:true,pulse:true).0)
            _=try await snapshot("clock-sync-wide-verified-"+language,calibrated(4,wide:true).0)
            _=try await snapshot("live-rolling-active-samples-"+language,ready)
            _=try await snapshot("live-rolling-paired-active-samples-"+language,ready)
            #endif
            if ProcessInfo.processInfo.environment["SCOPE_TEST_PHASE"] != nil {
                _=try await snapshot("phase-export-"+language,ready)
                _=try await snapshot("cycle-clock-"+language,ready)
            }
            if ProcessInfo.processInfo.environment["SCOPE_TEST_APERTURE"] != nil {
                _=try await snapshot("aperture-history-"+language,ready)
            }
            if ProcessInfo.processInfo.environment["SCOPE_TEST_PULSE_RECORD"] != nil {
                _=try await snapshot("aperture-pfi-"+language,ready)
            }
            if ProcessInfo.processInfo.environment["SCOPE_TEST_TRACE"] != nil {
                _=try await snapshot("aperture-drift-"+language,ready)
            }
            if ProcessInfo.processInfo.environment["SCOPE_TEST_SWAP"] != nil {
                _=try await snapshot("aperture-swap-"+language,ready)
            }
            _=try await snapshot("live-rolling-"+language,ready)
            _=try await snapshot("live-rolling-paired-config-"+language,ready)
            if ProcessInfo.processInfo.environment["SCOPE_TEST_LIVE_PAIR"] != nil {
                _=try await snapshot("live-rolling-paired-archive-samples-"+language,ready)
            }
            if ProcessInfo.processInfo.environment["SCOPE_TEST_LIVE"] != nil {
                _=try await snapshot("live-rolling-archive-"+language,ready)
                _=try await snapshot("live-rolling-archive-samples-"+language,ready)
                if ProcessInfo.processInfo.environment["SCOPE_TEST_LIVE_MV"]=="1" {
                    _=try await snapshot("live-rolling-archive-mv-"+language,ready)
                }
            }
            _=try await snapshot("pfi1-active-"+language,loopback)
            _=try await snapshot("pfi1-unavailable-"+language,ready)
            _=try await snapshot("pfi1-passive-"+language,ready)
            if ProcessInfo.processInfo.environment["SD200_PFI_FIXTURE"] != nil {
                _=try await snapshot("pfi1-replay-"+language,ready,map:false)
            }
            let status:[(String,[Endpoint],DeskSignalChoice)]=[
                ("local",legacy,.init(path:.local,slot:.b)),
                ("edge",ready,.init(path:.local)),
                ("next",ready,.init(path:.local,slot:.b)),
                ("reference",ready,.init(path:.reference,slot:.b)),
                ("start",ready,.init(path:.start)),
                ("frequency",legacy,.init(path:.timer,slot:.b)),
                ("tone",F.beforeTrim(),.init(path:.timer,receiver:.tone)),
                ("change",ready,.init(path:.local,inputA:1)),
                ("change-shared",ready,.init(path:.reference,sharedInput:1)),
                ("probe",legacy,.init(path:.probe)),
                ("clock-in",legacy,.init(path:.clock,slot:.b)),
                ("clock-sample",ready,.init(path:.clock,clock:.sample)),
                ("clock-out",ready,.init(path:.clock,slot:.b,clock:.output))
            ]
            for (key,nodes,signal) in status {
                _=try await snapshot("signals-"+key+"-"+language,nodes,index:2,signal:signal)
            }
        }
        try await paths("zh")
        _=try await snapshot("plan-stream-ready-zh",ready)
        _=try await snapshot("plan-records-ready-zh",ready,wide:true)
        _=try await snapshot("plan-stream-offline-zh",legacy)
        _=try await snapshot("plan-records-cold-zh",pair)
        _=try await snapshot("plan-records-ready-applied-zh",ready,wide:true)
        _=try await snapshot("plan-records-waitB-zh",ready)
        _ = try await snapshot("ready",ready,wide:true)
        _ = try await snapshot("ready-b",ready,index:2)
        if CommandLine.arguments.count == 4 {
            let tables=try ["A","B"].enumerated().map { i,name in
                try DeskTableFixture.emulate(URL(fileURLWithPath:CommandLine.arguments[i+2]),
                                             card:name,entry:ready[i+1].registryID)
            }
            let calibrated=[controller]+tables.enumerated().map { i,table in
                F.card(i+2,fields:ready[i+1].probe.merging(table.published){_,v in v})
            }
            let warm=F.prepared()
            let planning=[controller]+tables.enumerated().map { i,table in
                F.card(i+2,fields:warm[i+1].probe.merging(table.published){_,v in v})
            }
            _=try await snapshot("trig-A",planning,wide:true,trigger:true,tables:tables)
            _=try await snapshot("trig-B",calibrated,index:2,trigger:true,tables:tables)
            _=try await snapshot("threshold-A",planning,tables:tables)
            _=try await snapshot("threshold-B",planning,index:2,wide:true,tables:tables)
            _=try await snapshot("rates-dual-step",calibrated,wide:true,tables:tables)
            _=try await snapshot("rates-dual-edge",calibrated,index:2,tables:tables)
            _=try await snapshot("paths-stream",calibrated,wide:true,tables:tables)
            _=try await snapshot("paths-compact",calibrated,index:2,tables:tables)
            _=try await snapshot("paths-shared",calibrated,index:2,wide:true,tables:tables)
            _=try await snapshot("tables-A",calibrated,wide:true,tables:tables)
            _=try await snapshot("tables-B",calibrated,index:2,wide:true,trigger:true,tables:tables)
            _=try await snapshot("tables-compact",calibrated,tables:tables)
            _=try await snapshot("tables-segments",calibrated,wide:true,tables:tables)
            _=try await snapshot("shared-segments",calibrated,wide:true,tables:tables)
            _=try await snapshot("shared-segments-B",calibrated,index:2,wide:true,tables:tables)
        }
        let pending=DeskDeviceTests.pendingNodes(180)
        let session=folder.appendingPathComponent("sessions",isDirectory:true)
            .appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:session,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:session)}
        try DeskDeviceTests.writeStreamStub(pending,status:F.status(pending),seconds:180,folder:session)
        _ = try await snapshot("resume-available",pending,index:2,wide:true)
        _ = try await snapshot("resume-selected",pending,index:2,wide:true)
        _ = try await snapshot("resume-native",DeskDeviceTests.pendingNodes(5),index:2,wide:true)
        _ = try await snapshot("reconnect-zh",pair,index:2,wide:true)
        _ = try await snapshot("finder-zh",ready)
        _ = try await snapshot("rates-single",ready)
        _ = try await snapshot("rates-bulk-zh",ready,wide:true)
        _ = try await snapshot("rates-turn-zh",ready,wide:true)
        _ = try await snapshot("rates-large-zh",ready,wide:true)
        _ = try await snapshot("rates-eight-zh",ready,wide:true)
        _ = try await snapshot("rates-fast-zh",ready,wide:true)
        _ = try await snapshot("buffer-ready-zh",pair,wide:true)
        if ProcessInfo.processInfo.environment["SD200_RAM_FIXTURE"] != nil {
            _ = try await snapshot("ram-library-zh",ready)
            _ = try await snapshot("ram-library-saved-zh",ready)
        }
        _ = try await snapshot("rates-dual",ready,wide:true)
        _ = try await snapshot("calibration",ready,action:.trim("B"),step:3)
        _ = try await snapshot("guided-cold",pair,action:.prepare,step:0)
        _ = try await snapshot("guided-trim",ready,action:.trim("B"),step:4)
        _ = try await snapshot("host-wait",ready,action:.duo)
        _ = try await snapshot("stream-wait",ready,action:.duo,waiting:true)
        _ = try await snapshot("pipe-live-zh",ready,action:.stream("A",4,1,BulkRate.large500.token),waiting:true)
        _ = try await snapshot("pipe-receive-zh",ready,wide:true,action:.stream("A",4,1,BulkRate.large500.token),waiting:true)
        _ = try await snapshot("pipe-send-zh",ready,action:.stream("B",4,1,BulkRate.large500.token),waiting:true)
        _ = try await snapshot("dma-wait",ready,action:.burst("A"),waiting:true)
        precondition(first != second && first != third)
        _ = try await snapshot("trig-old",legacy,index:2,trigger:true)
        _ = try await snapshot("trig-single",[controller,b],wide:true,trigger:true)
        _ = try await snapshot("incompatible",legacy)
        _ = try await snapshot("range-both-zh",legacy)
        _ = try await snapshot("range-one-zh",pair,index:2)
        _ = try await snapshot("range-empty-zh",legacy)
        _ = try await snapshot("front-grid",legacy,wide:true)
        _ = try await snapshot("front-grid-cold",pair)
        _ = try await snapshot("threshold-between",legacy)
        _ = try await snapshot("threshold-offline",pair)
        _ = try await snapshot("preset",legacy)
        _ = try await snapshot("front-grid-memory",legacy,wide:true)
        _ = try await snapshot("single",[controller,a])
        _ = try await snapshot("four",[controller,F.card(2,inputs:4)])
        _ = try await snapshot("empty",[])
        _ = try await snapshot("simulator",[],map:false)
        language.choose(.english)
        _=try await snapshot("bandwidth-en",ready,wide:true)
        try await paths("en")
        _=try await snapshot("controller-ready-en",ready,index:0)
        _=try await snapshot("controller-old-en",legacy,index:0)
        _=try await snapshot("controller-single-en",[controller,b],index:0)
        _=try await snapshot("controller-extra-pci-en",ready,index:0,wide:true)
        _=try await snapshot("plan-stream-ready-en",ready,wide:true)
        _=try await snapshot("plan-records-ready-en",ready)
        _=try await snapshot("plan-records-offline-en",legacy)
        _=try await snapshot("plan-reference-ready-applied-en",ready)
        _=try await snapshot("plan-records-waitB-en",ready,wide:true)
        _ = try await snapshot("dual-en",pair)
        _ = try await snapshot("reconnect-en",pair,index:2)
        _ = try await snapshot("finder-en",ready)
        _ = try await snapshot("rates-dual-en",ready)
        _ = try await snapshot("rates-bulk-en",ready)
        _ = try await snapshot("rates-turn-en",ready)
        _ = try await snapshot("rates-large-en",ready)
        _ = try await snapshot("rates-eight-en",ready)
        _ = try await snapshot("rates-fast-en",ready)
        _ = try await snapshot("buffer-ready-en",pair)
        if ProcessInfo.processInfo.environment["SD200_RAM_FIXTURE"] != nil {
            _ = try await snapshot("ram-library-en",ready)
            _ = try await snapshot("ram-library-saved-en",ready)
        }
        _ = try await snapshot("threshold-outside",legacy)
        _ = try await snapshot("range-both-en",pair,index:2)
        _ = try await snapshot("range-over-en",legacy)
        _ = try await snapshot("range-linked-en",pair)
        _ = try await snapshot("front-grid-en",legacy)
        _ = try await snapshot("front-grid-memory-en",pair)
        _ = try await snapshot("external",pair,trigger:true)
    }
}
