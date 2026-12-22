import AppKit
import SwiftUI

/// Offline, off-screen SwiftUI regression. These panels use the same model
/// and controls as the installed host and never start the discovery watcher.
@main @MainActor
enum DeskDevicePanels {
    static func main() async throws {
        guard [2,4].contains(CommandLine.arguments.count) else { throw ScopeError("Expected a new output folder") }
        let folder = URL(fileURLWithPath:CommandLine.arguments[1], isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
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
            let model=DeskModel(streamLibrary:resume ? archive:nil)
            let library=key.hasPrefix("ram-library-")
            let w = library ? 720:wide ? 1350 : 1130
            let savedLibrary=key.hasPrefix("ram-library-saved-")
            let h = library ? (savedLibrary ? 760:480):key.hasPrefix("paths-") || key.hasPrefix("rates-") ? 1320:key.hasPrefix("front-grid-memory") || key.hasPrefix("reconnect-") ? 1060:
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
            if key.hasPrefix("bandwidth-") {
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
                content=AnyView(DeskTransferWorkspace(run:run,stream:stream,full:full,stopping:false)
                    .foregroundStyle(DeskColor.ink).background(DeskColor.background).tint(DeskColor.accent))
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
            try await Task.sleep(nanoseconds:180_000_000)
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in:bounds) else { throw ScopeError(key) }
            host.cacheDisplay(in:bounds,to:rep)
            guard let png = rep.representation(using:.png,properties:[:]), png.count > 13000 else {
                throw ScopeError("Empty device panel: " + key)
            }
            try png.write(to:folder.appendingPathComponent(key+".png"),options:.withoutOverwriting)
            window.contentView = nil
            window.close()
            print(key,rep.pixelsWide,rep.pixelsHigh,png.count)
            return png
        }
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
        let loopback=[controller]+[2,3].map { port in
            F.card(port,fields:ready[port-1].probe.merging(["AnalogRangeMV":10000]) {_,v in v})
        }
        func paths(_ language:String) async throws {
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
