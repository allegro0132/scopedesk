import Foundation

/// Virtual bus only. These fixtures never execute a host or read IOKit.
enum DeskBusFixture {
    static let version = SD200Target.versionNumber

    static func bridge(_ id: UInt64 = 14) -> Endpoint {
        Endpoint(registryID: id, switchID: 99, port: 4, bdf: "5:0:0", revision: 1,
                 channels: 0, barBytes: 524288, resourced: true, generation: 1, lanes: 1, probe: [:])
    }

    static func card(_ slot: Int, entry: UInt64? = nil, service: UInt64? = nil, inputs: Int = 2,
                     bus: Int? = nil, fields: [String:Int] = [:], active: Bool = true) -> Endpoint {
        let bus = bus ?? (9 - slot)
        var p = ["ProbeVersion":version, "Channels":inputs, "BDF":bus<<8, "Revision":0,
                 "IDStatus":1, "ChipSignature":0xc0107ad0, "ChipSubsystem":0x76d01093,
                 "Subsystem":0x76d01093, "ChassisPort":slot, "ConfigStatus":1, "FPGAProbe":1,
                 "FPGASignature":0, "PCICommand":0, "DeviceControl":10271, "BAR0Bytes":262144,
                 "BAR0Type":0, "LinkStatus":0x1041, "CoreDescriptor":0x50489030,
                 "IOPortDescriptor":0x02090004, "DMABase":0x2000]
        p.merge(fields) { _, new in new }
        return Endpoint(registryID: entry ?? UInt64(10 + slot), switchID: 99, port: slot,
                        bdf:"\(bus):0:0", revision:0, channels:inputs, barBytes:262144, resourced:true,
                        generation:1, lanes:4, probe:active ? p : [:],
                        serviceID:active ? (service ?? UInt64(100 + slot)) : nil)
    }

    // Emulate the published DEXT state after preparation and optionally
    // after the separate per-input front-end checks.
    static func prepared(front:Bool = false) -> [Endpoint] {
        var fields = [
            "ConfigStatus": 32, "ADCIdentifier": 0x41c, "AlignADC": 0x8e0, "PatternMatched": 1,
            "PatternRestored": 1, "PatternCount": 96, "PatternFailure": 0, "Recheck": 2,
            "RecheckRestored": 1, "MapFailure": 0, "MapRestored": 1, "MapReady": 1, "MapPrepared": 4,
            "MapCompleted": 4, "MapReads": 42, "LinkFailure": 0, "LinkReady": 1, "LinkRestored": 1,
            "LinkPrepared": 3, "LinkCompleted": 3, "LinkStopped": 65535, "LinkFlags": 0xeff, "LinkWrites": 57,
            "LinkEvidence": 562, "StampFailure": 0, "StampReady": 1, "StampRestored": 1, "StampPrepared": 3,
            "StampCompleted": 3, "StampStopped": 65535, "StampFlags": 30687, "StampReads": 338,
            "StampWrites": 81, "StampBytes": 16, "StampRoute": 1, "StampDMA": 0xeff, "StampEvidence": 562
        ]
        if front {
            fields.merge([
                "CalFailure":0, "CalReady":1, "CalCount":28672, "CalMatched":63, "CalChanges":8,
                "CalBase":8192, "CalRestored":1, "CalUniform":0,
                "TrimStage":6, "TrimFailure":0, "TrimFlags":0x6003, "TrimAfter":15,
                "TrimBefore":15, "TrimApplied":15, "TrimReady":1, "TrimRestored":1,
                "TrimStatus":14, "TrimWrites":254,
                "AnalogReady":1, "AnalogFailure":0, "AnalogFlags":0x4003, "AnalogReturned":1,
                "AnalogStage":6, "AnalogFrames":7, "AnalogMask0":3, "AnalogMask1":12,
                "AnalogRangeMV":1000, "AnalogBandwidthMHz":20
            ]) { _,value in value }
        }
        return [bridge(),card(2,fields:fields),card(3,fields:fields)]
    }

    static func beforeTrim() -> [Endpoint] {
        let rows=prepared(front:true)
        return [bridge()]+[2,3].map { port in
            card(port,fields:rows[port-1].probe.filter {
                !$0.key.hasPrefix("Trim") && !$0.key.hasPrefix("Analog")
            })
        }
    }

    static func status(_ devices:[Endpoint]) -> InstrumentStatus {
        let s = try! DeskDiscovery.decode(Chassis(devices))
        if s.cards.count == 2 && s.cards.allSatisfy(\.patternReported) {
            return .init(cards:s.cards,errors:s.errors,probeOK:s.probeOK,capabilitiesOK:s.capabilitiesOK,
                         adcAlignmentOK:true,controllers:s.controllers)
        }
        return s
    }
    static func proof(_ status: InstrumentStatus) -> DeskLink {
        DeskLink(version:version, entries:status.cards.map(\.identity),
                 services:status.cards.compactMap(\.serviceID), consumed:status.cards.map { $0.probe["ConfigStatus"] == 32 })
    }
    static func feed(_ status: InstrumentStatus, link: DeskLink? = nil) -> DeskDiscovery {
        .init(inventory:{ status }, stamp:{ [40] }, check:{}, connect:{ link ?? proof(status) })
    }
}

private final class DeskBusCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        n += 1
        return n
    }
}

private final class DeskHandshakePause:@unchecked Sendable {
    private let entered=DispatchSemaphore(value:0)
    private let resume=DispatchSemaphore(value:0)
    func block() {
        entered.signal()
        precondition(resume.wait(timeout:.now()+10) == .success)
    }
    func wait() async {
        let started=await withCheckedContinuation { c in
            DispatchQueue.global().async { c.resume(returning:self.entered.wait(timeout:.now()+10) == .success) }
        }
        precondition(started)
    }
    func finish() {resume.signal()}
}

@MainActor
enum DeskDeviceTests {
    /// Hold each step of the first scan while an IOKit notification is
    /// delivered. Keep the old registry snapshot visible even after removal.
    static func checkPendingBinding() async {
        enum Stage:CaseIterable {case inventory,signature,query,postcheck,manual,arrival,unrelated,staleWatcher}
        typealias F=DeskBusFixture
        let first=F.status([F.bridge(),F.card(2),F.card(3)])
        let next=F.status([F.bridge(),F.card(2,service:502),F.card(3)])
        for stage in Stage.allCases {
            let pause=DeskHandshakePause()
            let inventories=DeskBusCounter(),queries=DeskBusCounter()
            let remove=stage != .arrival && stage != .unrelated && stage != .staleWatcher
            let manual=stage == .manual
            let final=remove || stage == .arrival ? next:first
            let model=DeskModel(discovery:F.feed(final),streamLibrary:nil)
            let watch=UUID()
            model.watchToken=watch
            model.devices.followStartup=false
            model.devices.automatic = !manual
            let reader=DeskDiscovery(inventory:{
                let n=inventories.next()
                if (stage == .inventory && n==1) || (stage == .postcheck && n==3) {pause.block()}
                return first
            },stamp:{[40]},check:{
                if stage == .signature || stage == .manual {pause.block()}
            },connect:{
                _=queries.next()
                if [.query,.arrival,.unrelated,.staleWatcher].contains(stage) {pause.block()}
                return F.proof(first)
            })
            let pending=Task {await model.refreshDevices(force:manual,using:reader)}
            await pause.wait()
            let id=stage == .staleWatcher ? UUID():watch
            let removed:Set<UInt64>=stage == .arrival ? []:stage == .unrelated ? [0,501]:[102]
            model.inventoryChanged(removed:removed,watch:id)
            if stage == .arrival {
                await model.deviceDebounce?.value
                precondition(model.checkAfterDeviceRead && model.deviceRead != nil)
            }
            pause.finish()
            await pending.value
            let queryExpected = ![Stage.inventory,.signature,.manual].contains(stage)
            precondition(queries.next()==(queryExpected ? 2:1))
            precondition(model.deviceReadToken==nil && !model.checkAfterDeviceRead)
            if remove {
                precondition(model.retiredDeviceEntries==[102] && model.hardware==nil)
                precondition(model.devices.state==(manual ? .paused:.interrupted))
            } else {
                precondition(model.retiredDeviceEntries.isEmpty && model.hardware==first)
            }
            if manual || stage == .staleWatcher {precondition(model.deviceDebounce==nil)}
            await model.deviceDebounce?.value
            precondition(model.hardware==(manual ? nil:final))
            precondition(manual || model.retiredDeviceEntries.isEmpty)
            precondition(!model.devices.displaying && !model.sdDisconnected && model.sdTransfer==nil)
            model.watchToken=nil
        }
        print("Initial handshake: 8 hotplug cases including pre/post-query removals and a deferred arrival")
    }

    static func checkGuidedSetup() async throws {
        typealias F=DeskBusFixture
        let boot=F.status([F.bridge(),F.card(2),F.card(3)])
        let prepared=F.status(F.prepared())
        let after=F.feed(prepared).read(previous:nil,force:true)
        let target=try SD200Target(boot)
        let model=DeskModel(streamLibrary:nil)
        await model.refreshDevices(using:F.feed(boot))
        model.devices.a=SD200FrontSelection(rangeMV:200,bandMHz:175,independent:true,secondMV:500,secondMHz:300)
        model.devices.b=SD200FrontSelection(rangeMV:5000,bandMHz:20)
        guard let plan=model.setupPlan(target),plan.startsCold,plan.count==7 else {throw ScopeError("No guided setup")}
        precondition(!model.sdDisconnected && model.sdTransfer==nil && !model.armed)
        precondition((try? plan.analog(after:plan.origin))==nil)
        let next=try plan.analog(after:after)
        precondition(next.completed==0 && next.initial.cards==prepared.cards)
        precondition(next.presets.map(\.rangeMV)==[200,5000] && next.presets[0].range(1)==500 &&
                     next.presets[0].band(0)==175 && next.presets[0].band(1)==300)
        let start=try next.plan()
        precondition(start.action == .calibration("A"))
        let actions:[SD200Action]=[.prepare,.calibration("A"),.calibration("B"),.trim("A"),.trim("B"),
                                    .analog(.front,"A"),.analog(.front,"B")]
        for (i,action) in actions.enumerated() {
            let step=DeskTransfer(SD200Plan(target:target,action:action),step:i,startsCold:true)
            precondition(step.preparationActions==actions && step.canStopAfterStep==(i<6))
        }
        let running=F.prepared()
        let replacement=F.status([running[0],running[1],F.card(3,service:500,fields:running[2].probe)])
        let other=F.feed(replacement).read(previous:nil,force:true)
        precondition(other.state == .ready && other.binding != after.binding)
        let completed=F.feed(F.status(F.prepared(front:true))).read(previous:nil,force:true)
        let forged=DeskObservation(.ready,replacement,after.binding,other.proof)
        let changed=DeskDiscovery(inventory:{prepared},stamp:{[41]},check:{},connect:{F.proof(prepared)})
        for rejected in [other,forged,completed,changed.read(previous:nil,force:true),DeskObservation(.interrupted)] {
            precondition((try? plan.analog(after:rejected))==nil)
        }
        model.devices.a.bandMHz=20
        precondition(!plan.accepts(model.devices.observation,a:model.devices.a,b:model.devices.b))
        model.devices.a.bandMHz=40
        precondition(model.setupPlan(target)==nil)
        model.devices.a.bandMHz=20
        await model.refreshDevices(using:F.feed(prepared))
        let warm=try SD200Target(prepared)
        guard let six=model.setupPlan(warm),!six.startsCold,six.count==6 else {throw ScopeError("No warm setup")}
        let sequence=try six.analog(after:after)
        precondition(sequence.completed==0 && model.setupPlan(target)==nil)
        model.disconnectDevices()
        precondition(model.setupPlan(warm)==nil && !model.armed && model.sdTransfer==nil)
        print("Guided prep: cold + warm, 7/6 operations, fresh handshake, split spans, rebind and stale actions rejected")
    }

    static func checkBandwidthGuide() throws {
        typealias F=DeskBusFixture
        typealias B=DeskBandwidthInput
        var comparisons=0
        for mv in [50,100,200,500,1000,2000,5000,10000,20000,50000] {
            for filter in [20,175,300] {
                for centered in [false,true] {
                    let input=B(id:"A1",rangeMV:mv,filter:filter,centered:centered)
                    let low=input.rating(fifty:true),high=input.rating(fifty:false)!
                    precondition((low != nil)==(mv<5000 || (centered && mv==5000)))
                    if filter==300 {
                        if let low {precondition(low.mhz==500 && low.kind == .typical && low.warranted==475)}
                        precondition(high.mhz==300 && high.kind==(mv<=1000 ? .warranted:.nominal))
                        precondition(high.warranted==(mv<=1000 ? 300:mv<=10000 ? 250:nil))
                    } else {
                        for test in [low,high].compactMap({$0}) {
                            precondition(test.kind == .filter && test.mhz==filter && test.warranted==nil)
                        }
                    }
                    for spec in [low,high].compactMap({$0}) {
                        precondition(spec.probeIsLower(spec.mhz*1000-1))
                        precondition(!spec.probeIsLower(spec.mhz*1000) && !spec.probeIsLower(nil))
                    }
                    comparisons+=1
                }
            }
        }
        for (text,value) in ["0.001":1,".25":250,"100":100000," 14.75 ":14750,"500.000":500000] {
            precondition(B.probeKHz(text)==value)
        }
        for bad in ["","0","0.000","1.","-10","1,1","7.0001","1e4","inf","NaN","1..1",String(repeating:"9",count:80)] {
            precondition(B.probeKHz(bad)==nil)
        }
        var devices=DeskDevices()
        let state=F.status(F.prepared(front:true))
        let live=F.feed(state).read(previous:nil,force:true)
        devices.observation=live
        let key=live.binding
        devices.setProbeRating("100",input:"A1",for:key)
        devices.setProbeRating("300",input:"A3",for:key)
        devices.observation=live
        precondition(devices.probeRatings==["A1":"100"])
        devices.observation=DeskObservation(.paused)
        devices.setProbeRating("300",input:"A1",for:key)
        precondition(devices.probeRatings.isEmpty)
        print("5160 bandwidth guide:",comparisons,"range/filter/offset combinations, probe limits, stale input and disconnect passed")
    }

    static func checkFrontGrid() async throws {
        typealias F=DeskBusFixture
        let model=DeskModel()
        let pair=[F.bridge(),F.card(2),F.card(3)]
        let legacy=F.status([pair[0],F.card(2,fields:["ProbeVersion":240]),
                                      F.card(3,fields:["ProbeVersion":240])])
        await model.refreshDevices(using:F.feed(legacy))
        guard model.frontRows.map(\.id)==["A","B"] else {throw ScopeError("No offline front grid")}
        let old=model.frontRows[0]
        guard let planning=model.frontTriggerDraft else {throw ScopeError("No threshold planner")}
        precondition(planning.profile==nil && planning.source=="A0" && planning.stepUV==500)
        precondition(planning.match("0.249") == .nearby(0) && planning.match("-0.25") == .nearby(-1))
        precondition(planning.match("0.25") == .nearby(1) && planning.match("-0.249") == .nearby(0))
        precondition(planning.match("250.000") == .exact(500) && planning.match("-250") == .exact(-500))
        precondition(planning.match("250.001") == .outside && planning.match("-250.001") == .outside)
        precondition(planning.spans("40")==[200,500,1000,2000,5000,10000,20000])
        precondition(planning.spans("0.025")==[50] && planning.spans("0.001").isEmpty)
        precondition(planning.level(501)==nil && planning.level(Int.min)==nil && planning.estimate("0",rising:true)==nil)
        for invalid in ["-","+",".","1e2","1,0","NaN","0.0001","12500.001","１２","010 5"] {
            precondition(planning.match(invalid) == .invalid && planning.spans(invalid).isEmpty)
        }
        model.editFront(old,input:1,.range(500))
        precondition(model.devices.a.rangeMV==500 && model.devices.a.secondMV==500)
        model.editFront(old,input:1,.range(100))
        precondition(model.devices.a.rangeMV==500)
        model.editFront(model.frontRows[0],input:1,.separate(true))
        model.editFront(model.frontRows[0],input:1,.range(5000))
        model.editFront(model.frontRows[0],input:1,.band(300))
        let split=model.frontRows[0]
        precondition(split.range(1)==5000 && split.range(0)==500 && split.band(0)==20 && split.band(1)==300)
        precondition(split.applying(.band(0),input:0)==nil && split.applying(.range(Int.max),input:1)==nil)
        precondition(split.applying(.separate(true),input:2)==nil)
        let saved=model.devices.saved
        model.sdDisconnected=true
        model.confirmSingle=true
        model.copyFront(split,to:model.frontRows[1])
        let b=model.frontRows[1]
        precondition(!model.sdDisconnected && !model.confirmSingle && model.devices.saved==saved)
        precondition(b.id=="B" && b.range(1)==5000 && b.band(1)==300 && b.preset.separate)
        model.editFront(b,input:1,.separate(false))
        precondition(model.devices.selectedCard=="B" && model.devices.input==1)
        precondition(model.frontRows[1].range(1)==500 && model.frontRows[1].band(1)==20 && model.frontRows[0]==split)
        model.copyFront(split,to:b)
        precondition(!model.devices.b.independent)
        var n=0
        for r in TomicProfile.testRanges {
            for mhz in TomicFrontPreset.bands {
                for side in 0...1 {
                    model.editFront(model.frontRows[0],input:side,.range(r))
                    model.editFront(model.frontRows[0],input:side,.band(mhz))
                    let row=model.frontRows[0]
                    guard let plan=model.frontTriggerDraft else {throw SD200Plan.changed}
                    precondition(plan.profile==nil && plan.input==side && plan.span==r && plan.band==mhz)
                    for step in -500...500 {
                        let text=plan.level(step)!
                        precondition(plan.match(text) == .exact(step))
                        precondition(SenseChoice.microvolts(text)==step*r/2)
                    }
                    precondition(row.range(side)==r && row.band(side)==mhz && row.preset.separate)
                    precondition(!model.devices.b.independent && model.devices.b.rangeMV==500)
                    n+=1
                }
            }
        }
        await model.refreshDevices(using:F.feed(F.status(pair)))
        guard model.frontRows.count==2,model.devices.state == .cold else {throw ScopeError("No cold front grid")}
        let previous=model.frontRows
        model.sdDisconnected=true
        model.confirmSingle=true
        model.applyFrontStart(.buffer,rows:previous)
        let full=model.frontRows
        precondition(DeskFrontStart.buffer.matches(full) && !DeskFrontStart.stream.matches(full))
        precondition(!model.sdDisconnected && !model.confirmSingle && !model.armed && model.sdTransfer==nil)
        for row in full {
            precondition(!row.preset.separate)
            for i in 0...1 {
                precondition(row.range(i)==1000 && row.band(i)==300)
                precondition(TomicPosition.zero.bandwidthMHz(row.band(i))[i]==300)
                precondition(TomicPosition(0,0,loadMask:1<<i)!.bandwidthMHz(row.band(i))[i]==500)
            }
        }
        model.applyFrontStart(.stream,rows:previous)
        precondition(model.frontRows==full)
        model.applyFrontStart(.stream,rows:full)
        precondition(DeskFrontStart.stream.matches(model.frontRows) && model.devices.saved==saved)
        precondition(model.devices.pathA.position == .zero && model.devices.pathB.position == .zero)
        let current=F.status(pair).cards[0]
        let warm=F.status(F.prepared()).cards[0]
        precondition(current.attachment==warm.attachment && current != warm)
        var changed=current
        changed.serviceID=999
        precondition(changed.attachment != current.attachment)
        changed=current
        changed.revision=2
        precondition(changed.attachment != current.attachment)
        changed=current
        changed.lanes=1
        precondition(changed.attachment != current.attachment)
        changed=current
        changed.resourced=false
        precondition(changed.attachment != current.attachment)
        let cold=model.frontRows
        model.editFront(split,input:1,.range(100))
        precondition(model.frontRows==cold)
        model.focusDevice(2,trigger:true)
        precondition(model.frontRows.isEmpty)
        model.focusDevice(2,input:1)
        let post=F.prepared(front:true)
        let pending=post[2].probe.filter {!$0.key.hasPrefix("Analog")}
        let partial=F.status([post[0],post[1],F.card(3,fields:pending)])
        await model.refreshDevices(using:F.feed(partial))
        model.focusDevice(2,input:1)
        guard model.frontRows.map(\.verified)==[true,false] else {throw ScopeError("No partial front grid")}
        let partialRows=model.frontRows
        model.applyFrontStart(.buffer,rows:partialRows)
        precondition(model.frontRows==partialRows)
        let completed=model.frontRows[0]
        precondition(completed.range(0)==1000 && completed.band(0)==20)
        precondition(completed.applying(.range(100),input:0)==nil)
        model.editFront(model.frontRows[1],input:0,.range(200))
        model.copyFront(model.frontRows[1],to:completed)
        precondition(model.frontRows[0]==completed && model.frontRows[1].range(0)==200)
        model.copyFront(completed,to:model.frontRows[1])
        precondition(model.frontRows[1].range(0)==1000)
        await model.refreshDevices(using:F.feed(F.status(post)))
        precondition(model.frontRows.isEmpty)
        await model.refreshDevices(using:F.feed(F.status([F.bridge(),F.card(3)])))
        model.focusDevice(1,input:0)
        precondition(model.frontRows.map(\.id)==["B"])
        await model.refreshDevices(using:F.feed(F.status([F.bridge(),F.card(3,inputs:4)])))
        precondition(model.frontRows.isEmpty && !model.armed && !model.sdDisconnected)
        print("Front setup:",n,"range/band edits, port copies, stale drafts, locked A, single B and model checks")
    }

    static func checkReconnectDraft() async throws {
        typealias F=DeskBusFixture
        let first=F.status([F.bridge(),F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        let inactive=F.status([F.bridge(),F.card(2,active:false),F.card(3,active:false)])
        let online=F.status([F.bridge(),F.card(2,service:400),F.card(3,service:401)])
        let again=F.status([F.bridge(),F.card(2,service:500),F.card(3,service:501)])
        let a=SD200FrontSelection(rangeMV:50,bandMHz:175,independent:true,secondMV:2000,secondMHz:300)
        let b=SD200FrontSelection(rangeMV:500,bandMHz:300)
        let presets=[DeskInputPreset(a,port:2)!,DeskInputPreset(b,port:3)!]
        func drafts(_ desk:DeskModel) {
            desk.devices.a=a
            desk.devices.b=b
            desk.sdDisconnected=true
            desk.confirmSingle=true
            desk.devices.edgeA=DeskEdgePick(input:1,rising:false)
        }
        func reset(_ desk:DeskModel) -> Bool {
            desk.frontRows.count==2 && desk.frontRows.allSatisfy {
                $0.preset==DeskInputPreset(.init(),port:$0.preset.port)
            } && !desk.sdDisconnected && !desk.confirmSingle
        }

        let desk=DeskModel()
        await desk.refreshDevices(using:F.feed(first))
        drafts(desk)
        let saved=desk.devices.saved
        // A DEXT exit can hide the inventory before both replacement
        // services appear. No action is offered across that gap.
        for _ in 0..<3 {desk.applyDeviceRead(.init(.interrupted),explicit:false)}
        precondition(desk.draftOffer==nil && desk.hardware==nil)
        await desk.refreshDevices(using:F.feed(inactive))
        guard let old=desk.draftOffer else {throw ScopeError("Missing input draft after detachment")}
        precondition(reset(desk) && old.previous.presets==presets)
        await desk.refreshDevices(using:F.feed(online))
        guard let offer=desk.draftOffer else {throw ScopeError("Missing input draft after discovery")}
        precondition(old.previous==offer.previous && old != offer && desk.hardware==online)
        precondition(reset(desk) && desk.devices.edgeA.input==0 && desk.devices.edgeA.rising)
        precondition(!desk.resolveDraft(old,restore:true) && !desk.resolveDraft(old,restore:false))
        desk.devices.scanning=true
        precondition(!desk.resolveDraft(offer,restore:true))
        desk.devices.scanning=false
        desk.verifyAfterWake=true
        precondition(!desk.resolveDraft(offer,restore:true))
        desk.verifyAfterWake=false
        desk.focusDevice(2,input:1)
        await desk.refreshDevices(using:F.feed(online))
        desk.sdDisconnected=true
        desk.confirmSingle=true
        precondition(desk.resolveDraft(offer,restore:true))
        precondition(desk.frontRows.map(\.preset)==presets && desk.devices.saved==saved &&
                     desk.devices.selectedCard=="B" && desk.devices.input==1)
        precondition(!desk.sdDisconnected && !desk.confirmSingle && !desk.armed && !desk.busy &&
                     !desk.running && desk.draftOffer==nil && !desk.resolveDraft(offer,restore:true))

        await desk.refreshDevices(using:F.feed(again))
        guard let another=desk.draftOffer else {throw ScopeError("Missing replacement draft")}
        precondition(reset(desk) && !desk.resolveDraft(offer,restore:true))
        precondition(desk.resolveDraft(another,restore:false) && reset(desk))
        await desk.refreshDevices(using:F.feed(online))
        precondition(desk.draftOffer==nil)
        drafts(desk)
        await desk.refreshDevices(using:F.feed(again))
        let beforeEdit=desk.draftOffer!
        desk.editFront(desk.frontRows[0],input:0,.band(175))
        precondition(!desk.resolveDraft(beforeEdit,restore:true) && desk.draftOffer==nil)
        precondition(desk.devices.a.bandMHz==175 && desk.devices.a.rangeMV==1000)
        // A host-only change must also drop permissions and offer review.
        let replaced=DeskDiscovery(inventory:{again},stamp:{[80]},check:{},connect:{F.proof(again)})
        await desk.refreshDevices(using:replaced)
        precondition(reset(desk) && desk.draftOffer?.previous.presets[0].bandMHz==175)
        desk.disconnectDevices()
        precondition(desk.devices.buffered==nil)

        let others=[
            F.status([F.bridge(101),F.card(2),F.card(3)]),
            F.status([F.bridge(),F.card(2,entry:404),F.card(3)]),
            F.status([F.bridge(),F.card(2),F.card(3,entry:405)]),
            F.status([F.bridge(),F.card(2),F.card(3,bus:1)]),
            F.status([F.bridge(),F.card(2,inputs:4),F.card(3)]),
            F.status([F.bridge(),F.card(2),F.card(3,inputs:4)]),
            F.status([F.bridge(),F.card(2)]),
            F.status([F.bridge(),F.card(3)]),
            F.status([F.card(2),F.card(3)]),F.status([]),
            F.status(F.prepared(front:true))
        ]
        for status in others {
            await desk.refreshDevices(using:F.feed(first))
            drafts(desk)
            await desk.refreshDevices(using:F.feed(inactive))
            guard let stale=desk.draftOffer else {throw ScopeError("Missing stale offer fixture")}
            await desk.refreshDevices(using:F.feed(status))
            precondition(desk.devices.buffered==nil && !desk.resolveDraft(stale,restore:true))
            await desk.refreshDevices(using:F.feed(online))
            precondition(desk.draftOffer==nil && reset(desk))
        }
        drafts(desk)
        desk.devices.b.rangeMV=777
        await desk.refreshDevices(using:F.feed(again))
        precondition(desk.devices.buffered==nil && reset(desk))
        print("Reconnect drafts: late services, host change, explicit review, stale clicks and",others.count,"incompatible inventories passed")
    }

    static func checkPresets(_ store:UserDefaults,online:DeskDiscovery) async throws {
        typealias F = DeskBusFixture
        let legacy = F.status([F.bridge(),F.card(2,fields:["ProbeVersion":240]),
                               F.card(3,fields:["ProbeVersion":240])])
        let desk = DeskModel()
        await desk.refreshDevices(using:F.feed(legacy))
        precondition(desk.hardware == nil && desk.devices.state == .incompatible && desk.canDraftInput("A"))
        let draft = SD200FrontSelection(rangeMV:2000,bandMHz:175,independent:true,secondMV:5000,secondMHz:300)
        desk.devices.a = draft
        guard let pair=desk.presetSelection,pair.rows.count==2,
              let a=pair.only(pair.rows[0]),desk.changePreset(.save,a,preferences:store)
        else {throw ScopeError("No editable 5160 pair")}
        precondition(!desk.changePreset(.save,pair,preferences:store))
        let saved = DeskInputPreset(draft,port:2)!
        precondition(desk.devices.saved == [2:saved] && saved.checked(3)==nil)
        let bytes = store.data(forKey:DeskInputPreset.key(2))!
        store.set(bytes,forKey:DeskInputPreset.key(3))
        desk.readInputPresets(preferences:store)
        precondition(desk.devices.saved == [2:saved])
        var fields = try JSONSerialization.jsonObject(with:bytes) as! [String:Any]
        for (key,value) in [("model","PXIe-5160/4" as Any),("port",3),("rangeMV",Int.max),
                            ("bandMHz",500),("secondMV",-1),("secondMHz",43),("separate",false)] {
            let old = fields[key]!
            fields[key] = value
            store.set(try JSONSerialization.data(withJSONObject:fields),forKey:DeskInputPreset.key(2))
            precondition(DeskInputPreset.read(2,preferences:store)==nil)
            fields[key] = old
        }
        for malformed in [Data(),Data(repeating:1,count:513),Data("{}".utf8)] {
            store.set(malformed,forKey:DeskInputPreset.key(2))
            precondition(DeskInputPreset.read(2,preferences:store)==nil)
        }
        store.set(bytes,forKey:DeskInputPreset.key(2))
        let restored = DeskModel()
        restored.readInputPresets(preferences:store)
        await restored.refreshDevices(using:online)
        precondition(restored.devices.a.rangeMV==1000 && restored.devices.saved[2]==saved)
        restored.sdDisconnected = true
        restored.confirmSingle = true
        guard let live=restored.presetSelection,let first=live.only(live.rows[0]) else {throw ScopeError("No preset")}
        precondition(!restored.changePreset(.recall,live,preferences:store))
        precondition(restored.sdDisconnected && restored.confirmSingle)
        precondition(restored.changePreset(.recall,first,preferences:store))
        precondition(DeskInputPreset(restored.devices.a,port:2)==saved)
        precondition(!restored.sdDisconnected && !restored.confirmSingle && !restored.armed)
        restored.focusDevice(2,input:1)
        restored.devices.b.rangeMV = 200
        guard let edited=restored.presetSelection,let second=edited.only(edited.rows[1]) else {throw ScopeError("No B")}
        precondition(restored.changePreset(.save,second,preferences:store))
        precondition(restored.devices.saved[3]?.rangeMV==200 && restored.devices.saved[3]?.secondMV==200)
        guard let both=restored.presetSelection,let b=both.only(both.rows[1]) else {throw ScopeError("No presets")}
        precondition(both.complete && both.current && !restored.changePreset(.forget,both,preferences:store))
        precondition(restored.changePreset(.forget,b,preferences:store))
        precondition(restored.devices.saved == [2:saved] && restored.devices.b.rangeMV==200)
        // Two independent settings, one explicit recall. A stale control,
        // a simultaneous overwrite in the other app or one bad card cannot
        // leave a partial change or carry a permission across the edit.
        guard let now=restored.presetSelection else {throw ScopeError("Lost preset selection")}
        precondition(restored.changePreset(.save,now,preferences:store))
        let dataB=store.data(forKey:DeskInputPreset.key(3))!
        let old=restored.presetSelection!
        restored.devices.a.rangeMV=500
        restored.devices.b.rangeMV=1000
        let pending=restored.presetSelection!
        precondition(!pending.current && pending.complete)
        precondition(!restored.changePreset(.recall,old,preferences:store))
        restored.sdDisconnected=true
        restored.confirmSingle=true
        store.set(bytes,forKey:DeskInputPreset.key(3))
        precondition(!restored.changePreset(.recall,pending,preferences:store))
        precondition(restored.devices.a.rangeMV==500 && restored.devices.b.rangeMV==1000)
        precondition(restored.sdDisconnected && restored.confirmSingle && !restored.presetSelection!.complete)
        store.set(dataB,forKey:DeskInputPreset.key(3))
        restored.readInputPresets(preferences:store)
        restored.devicesSleeping=true
        precondition(!restored.changePreset(.recall,pending,preferences:store))
        restored.devicesSleeping=false
        precondition(restored.changePreset(.recall,pending,preferences:store))
        precondition(!restored.sdDisconnected && !restored.confirmSingle && !restored.armed)
        precondition(restored.devices.a.rangeMV==2000 && restored.devices.a.secondMV==5000 &&
                     restored.devices.b.rangeMV==200 && !restored.devices.b.independent &&
                     restored.devices.selectedCard=="B" && restored.devices.input==1)
        precondition(restored.presetSelection!.current)
        precondition(!restored.changePreset(.save,pending,preferences:store))
        await restored.refreshDevices(using:F.feed(F.status(F.prepared(front:true))))
        precondition(restored.presetSelection==nil && !restored.changePreset(.recall,pending,preferences:store))
        precondition(!restored.canDraftInput("A") && !restored.canDraftInput("B"))
        await restored.refreshDevices(using:F.feed(F.status([F.bridge(),F.card(2,inputs:4)])))
        precondition(restored.devices.selectedCard==nil && !restored.canDraftInput("A"))
        print("5160 presets: paired save and recall, stale and concurrent edits, port binding, corrupt data and model limits passed")
    }

    static func checkTriggerAxis() {
        precondition(DeskTriggerAxis(-5) == nil && DeskTriggerAxis(5) == nil)
        for offset in -4...4 {
            let axis = DeskTriggerAxis(offset)!
            precondition(axis.steps(at:.nan) == nil && axis.steps(at:.infinity) == nil)
            precondition(axis.steps(at:-1) == axis.limits.upperBound)
            precondition(axis.steps(at:2) == axis.limits.lowerBound)
            for n in -500...500 {
                let legal = abs(2*n - offset*125) <= 1000
                precondition(axis.limits.contains(n) == legal)
                if legal {
                    precondition(axis.steps(at:axis.fraction(Double(n))) == n)
                }
            }
        }
        var draft = DeskEdgePick(input:0,rising:true)
        precondition(draft.steps(50)==320 && draft.steps(1000)==300)
        for n in [-500,-1,0,1,500,Int.min,Int.max] {
            let old=draft
            draft.setSteps(n)
            if (-500...500).contains(n) {
                precondition(draft.steps(50)==n && draft.steps(1000)==n)
            } else { precondition(draft==old) }
        }
        draft.inMillivolts=true
        precondition(draft.steps(1000)==nil)
        print("Trigger ruler: nine centers, 9009 positions, invalid values and mV mode passed")
    }

    static func checkTriggerLevels(_ profile:TomicProfile) {
        let preset=profile.split ? TomicFrontPreset(encoded:UInt64(profile.testPresetField),api:profile.api) : nil
        var count=0
        for input in 0...1 {
            let span=profile.range(input)
            for rising in [false,true] {
                for width in InputHysteresis.allCases {
                    var pick=DeskEdgePick(input:input,rising:rising,hysteresis:width)
                    for n in [-500,-366,-250,-1,0,1,250,366,500] {
                        pick.setSteps(n)
                        let result=DeskEdgeEstimate(pick,profile:profile)
                        let request=SenseChoice.recordRequest(rangeMV:span,input:input,rising:rising,
                                  steps:n,hysteresis:width,preset:preset,version:profile.version)
                        guard let c=request, let p=profile.sensePlan(key:c.key,receiver:true),
                              let budget=try? SenseReport.budget(profile),
                              budget.centers[input]==Int(p.offsetDAC) else {
                            precondition(result==nil)
                            continue
                        }
                        guard let r=result else { preconditionFailure("Valid calibrated setpoint lost") }
                        precondition(r.choice==c && c.levelUV==n*(span/2))
                        precondition(r.triggerMV==(rising ? p.highV:p.lowV)*1000)
                        precondition(r.rearmMV==(rising ? p.lowV:p.highV)*1000)
                        precondition(r.triggerDAC==Int(rising ? p.highDAC:p.lowDAC))
                        precondition(r.rearmDAC==Int(rising ? p.lowDAC:p.highDAC))
                        precondition(DeskEdgeEstimate(c,profile:profile,path:.zero,input:input,
                                                        rising:!rising,receiver:true)==nil)
                        for direction in [-1,1] {
                            if let next=pick.nextLevel(direction,profile:profile) {
                                var neighbor=pick
                                neighbor.setSteps(next)
                                guard let q=DeskEdgeEstimate(neighbor,profile:profile) else {
                                    preconditionFailure("Missing DAC step")
                                }
                                precondition(r.triggerDAC != q.triggerDAC && (next-n)*direction > 0)
                            }
                        }
                        precondition(pick.nextLevel(0,profile:profile)==nil)
                        count += 1
                    }
                }
            }
            var bad=DeskEdgePick(input:input,rising:false)
            bad.offset0=5
            precondition(DeskEdgeEstimate(bad,profile:profile)==nil)
            bad.resetPath()
            bad.inMillivolts=true
            precondition(DeskEdgeEstimate(bad,profile:profile)==nil)
            bad.setSteps(0)
            bad.load0=true
            bad.offset0=1
            if profile.range(0)>=5000 {
                precondition(DeskEdgeEstimate(bad,profile:profile)==nil)
            }
        }
        precondition(count>0)
        print("Trigger graph and record key",profile.card,profile.testRangeMV,"mV",count,"valid of 144 requests")
    }

    // Tiny nonuniform numeric rows. They exercise the production page
    // decoder and checksums, not analog conversion or the operating system.
    nonisolated static func table(_ name:String, _ id:UInt64, offset:Int = 8192) throws -> CalibrationReport {
        var bytes=Data(count:CalibrationReport.bytes)
        bytes[CalibrationReport.external.lowerBound]=1
        bytes[CalibrationReport.internalTable.lowerBound]=2
        let meta:[UInt64]=[UInt64(PXIeStampAPI),id,0,UInt64(offset),UInt64(bytes.count),8,100,7,63,0,
                           0,0,0,65537,0,131074]
        return try CalibrationReport(card:name,entry:id,meta:meta) { page,n in
            let start=(page-PXIeCalibrationFirst)*n
            var output=[UInt64](repeating:0,count:n/8)
            _=output.withUnsafeMutableBytes {bytes[start..<(start+n)].copyBytes(to:$0)}
            return output
        }
    }

    static func checkContinuous() async throws {
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:dir)}
        let memory=try RollingMemory(rate:.mb200,capacityMiB:16,paired:true)
        let peer=memory.companion!
        func writer(_ name:String,_ seconds:Double=0)throws -> DeskContinuous {
            try DeskContinuous(memory:memory,card:"A",url:dir.appendingPathComponent(name+".scope"),seconds:seconds)
        }
        let bytes=1<<20,groups=bytes/8
        func append(_ i:Int)throws {
            for (j,ring) in [memory,peer].enumerated() {
                let block=Data(repeating:UInt8(i+j),count:bytes)
                try ring.append(block,tail:Data(),at:UInt64(i*bytes),frames:i+1,highWater:1,us:UInt64(1000+i)) {true}
            }
        }
        try append(0)
        let stream=try writer("wrap")
        let job=Task.detached {try stream.run()}
        for i in 1...21 {
            try append(i)
            for _ in 0..<2000 where stream.groups<UInt64(i*groups) {
                try await Task.sleep(nanoseconds:1_000_000)
            }
            guard stream.groups==UInt64(i*groups) else {throw RollingMemory.invalid}
        }
        stream.finish()
        try append(22)
        let saved=try await job.value
        precondition(saved.complete && saved.groups==21*groups && saved.firstGroup==groups)
        let file=try DeskContinuousFile(stream.url)
        for i in 1..<21 {
            let frame=try file.snapshot(offset:i*groups-1,samples:4).frame
            precondition(frame.first==2*((i+1)*groups-1) && frame.channels.count==4)
            for (j,name) in frame.channels.enumerated() {
                let value=Double((i+j/2)*257 >> 6)
                precondition(frame.values[name]==[value,value,value+4,value+4])
            }
        }
        let timed=try writer("timer",0.001)
        func points(_ n:Int)throws -> DeskContinuous {
            try DeskContinuous(memory:memory,card:"A",url:dir.appendingPathComponent("points-\(n).scope"),samples:n)
        }
        precondition((try? points(8193))==nil)
        let exact=try points(65536),interrupted=try points(524288)
        try append(23)
        interrupted.finish()
        let partial=try interrupted.run()
        precondition(!partial.complete && partial.groups==groups)
        let batch=try exact.run()
        precondition(batch.complete && batch.groups==32768 && batch.cards==["A","B"])
        let clip=try DeskContinuousFile(exact.url).snapshot(offset:0,samples:65536).frame
        precondition(clip.count==65536 && clip.channels.count==4)
        let t=try timed.run()
        precondition(t.groups==25000 && t.complete && !memory.stopRequested && !peer.stopRequested)
        let player=DeskModel()
        player.beginDeviceWorkspace(live:true)
        player.open(timed.url)
        guard let replay=player.playback else {throw RollingMemory.invalid}
        let npy=dir.appendingPathComponent("test.npy"),csv=dir.appendingPathComponent("test.csv")
        try replay.export(to:npy,numpy:true)
        try replay.export(to:csv,numpy:false)
        let rows=try String(contentsOf:csv,encoding:.utf8).split(separator:"\n")
        let array=try Data(contentsOf:npy)
        precondition(rows.count==50001 && array.count==128+50000*8)
        let damaged=dir.appendingPathComponent("damaged.scope")
        var corrupted=try Data(contentsOf:timed.url)
        corrupted[corrupted.count-1] ^= 1
        try corrupted.write(to:damaged)
        let invalid=try? DeskContinuousFile(damaged).snapshot(offset:0,samples:128)
        precondition(invalid==nil)
        let gap=try writer("gap")
        for i in 24...41 {try append(i)}
        gap.finish()
        let missing=try? gap.run()
        precondition(missing==nil && !FileManager.default.fileExists(atPath:gap.url.path))
        let small=try RollingMemory(rate:.mb80,capacityMiB:1,paired:true)
        let recorder=try DeskContinuous(memory:small,card:"A",url:dir.appendingPathComponent("small.scope"))
        let recording=Task.detached {try recorder.run()}
        let block=small.rate.block
        for i in 0..<7 {
            for ring in [small,small.companion!] {
                try ring.append(Data(repeating:UInt8(i),count:block),tail:Data(),at:UInt64(i*block),
                                frames:i+1,highWater:1,us:UInt64(i+1)) {true}
            }
            let flushed=UInt64((i+1)*block/(1<<20)*DeskContinuous.chunk)
            for _ in 0..<2000 where recorder.groups<flushed {
                try await Task.sleep(nanoseconds:1_000_000)
            }
            precondition(recorder.groups==flushed)
            try await Task.sleep(nanoseconds:10_000_000)
        }
        recorder.finish()
        let index=try await recording.value
        precondition(index.complete && index.groups==7*block/8)
        let smallFile=try DeskContinuousFile(recorder.url)
        let boundary=try smallFile.snapshot(offset:block/8-1,samples:4).frame
        precondition(boundary.channels.allSatisfy {boundary.values[$0]==[0,0,4,4]})
        print("Paired 1 MiB recording: seven 480 KiB transfers, wrap and replay passed")
        print("Continuous Live: 21 MiB per 16 MiB ring, all paired boundaries, independent stop, exact timer and overrun rejection passed")
    }

    static func checkAutoSetup() async throws {
        precondition(ScopeAutoSetup.measure(Array(repeating:0.1,count:4096)) == nil)
        var seed: UInt64 = 42
        let noise = (0..<8192).map { _ -> Double in
            seed = seed &* 6364136223846793005 &+ 1
            return Double(seed >> 48) / 65536
        }
        precondition(ScopeAutoSetup.measure(noise) == nil)
        for mode in TriggerSearch.Mode.allCases {
            var x = (0..<8192).map { i -> Double in
                let phase = i % 128
                switch mode {
                case .rising: return sin(Double(phase) * Double.pi / 64)
                case .falling: return Double(phase) / 64 - 1
                case .positivePulse: return phase < 9 ? 1 : -1
                case .negativePulse: return phase < 9 ? -1 : 1
                }
            }
            for i in x.indices { x[i] += noise[i] * 0.01 }
            x[121] = 1000
            guard let plan = ScopeAutoSetup.measure(x) else { throw RollingMemory.invalid }
            let settings = plan.settings(limit:4096)
            let hits = try settings.find(x[...])
            precondition(settings.mode == mode && abs(plan.period - 128) < 1 && !hits.matches.isEmpty,
                         "Expected \(mode), measured \(plan), hits \(hits.total)")
            precondition(abs(settings.level) < 0.02 && plan.span < 2.1)
        }
        // Channel 0 is quiet. Channel 1 has a 1 kHz square wave, first at
        // 50 MS/s and then at the hardware rate selected by the setup.
        let desk = DeskModel()
        for rate in [RollingRate.mb200, .mb4] {
            let memory = try RollingMemory(rate:rate,capacityMiB:16)
            let period = Int(rate.samplesPerSecond / 1000)
            var data = Data()
            for i in 0..<327680 {
                data.append(contentsOf:[0,0,0,i%period < period/2 ? 64:0])
            }
            try memory.append(data,tail:Data(),at:0,frames:1,highWater:1,us:1000) {true}
            let feed = DeskFeed.rolling(memory,"A")
            _ = try await desk.updateFeed(feed,samples:8192,estimate:false,after:nil)
            if rate == .mb200 {
                desk.stacked=false
                desk.trigger.position=0.37
            }
            // Slow input needs history; the faster relative input fits this
            // page. Neither may resize the page or undo a pinch and pan.
            desk.viewport.set(first:1729,count:3072)
            desk.cursors=true
            desk.placeCursors()
            let view=desk.viewport, a=desk.a, b=desk.b, before=desk.trigger
            guard let setup = await desk.setupOnce(memory:memory,rates:RollingRate.choices(paired:false,version:308))
                else {throw RollingMemory.invalid}
            precondition(setup.nextRate == .mb4 && setup.frequency == 1000)
            precondition(desk.trigger.level == 128 && desk.trigger.length == before.length && desk.trigger.position == before.position)
            precondition(!desk.stacked && desk.vertical[desk.primary]?.baseDivision == 40)
            precondition(desk.viewport==view && desk.a==a && desk.b==b && desk.frame.count==8192)
            _ = try await desk.updateFeed(feed,samples:8192,estimate:false,after:nil)
            precondition(desk.viewport==view && desk.a==a && desk.b==b && desk.armed)
            precondition(!desk.stacked && desk.match?.index==Int((desk.trigger.position*8191).rounded()))
            precondition(desk.triggerChannel == desk.frame.channels[1] && desk.primary == desk.triggerChannel)
            desk.trigger.level = 111
            _ = try await desk.updateFeed(feed,samples:8192,estimate:false,after:nil)
            precondition(desk.trigger.level == 111)
            await desk.refreshHistory(memory)
            desk.plot = .histogram
            await desk.refreshHistory(memory)
            precondition(desk.current?.histogram != nil && desk.frame.count==327680 && desk.historyView==nil)
            desk.plot = .time
            _ = try await desk.updateFeed(feed,samples:8192,estimate:false,after:nil)
            precondition(desk.viewport==view && desk.a==a && desk.b==b && desk.historyTrace==nil)
            desk.zoomTime(0.001)
            await desk.refreshHistory(memory)
            precondition(desk.historyView?.range.count==327680 && desk.historyTrace?.span==327680)
            let trace=desk.memoryOverview?.traces[desk.triggerChannel]?.samples
            precondition(trace?.max()==256 && trace?.min()==0)
            precondition(desk.frame.count==327680 && desk.stats[desk.primary]?.count==327680)
            desk.zoomTime(4)
            desk.historyView?.pan(to:0)
            await desk.refreshHistory(memory)
            precondition(desk.horizontalView.range==0..<81920 && desk.historyTrace?.span==81920 && desk.match != nil)
            desk.zoomTime(10)
            await desk.refreshHistory(memory)
            precondition(desk.horizontalView.range.lowerBound==36864 && desk.viewport.range.count==8192)
            precondition(desk.alignedTriggerSample==Int((desk.trigger.position*8191).rounded()))
            desk.resetHistory()
        }
        print("One-shot setup: noise rejection, four modes, outliers, source, scale and Live rate transition passed")
        precondition(RollingMemory.sizes.map {DeskFeed.initialSpan(capacityBytes:$0<<20)} ==
                     [8192,8192,8192,8192,8192,16384,32768,65536,131072,262144,262144,262144])
        for size in [16,32] {
            let memory=try RollingMemory(rate:.mb200,capacityMiB:size)
            let block=Data(repeating:0,count:1<<20)
            var pulse=block
            pulse[1]=64
            for i in 0...size {
                try memory.append(i==1 ? pulse:block,tail:Data(),at:UInt64(i*block.count),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
            }
            let desk=DeskModel()
            let source=DeskFeed.rolling(memory,"A")
            _=try await desk.updateFeed(source,samples:source.liveInitialSpan!,estimate:false,after:nil)
            precondition(desk.frame.count==size*512)
            await desk.refreshHistory(memory)
            desk.zoomTime(0.00001)
            await desk.refreshHistory(memory)
            precondition(desk.historyTrace?.span==memory.capacity/4 && desk.historyView?.travel==0)
            let metrics=desk.stats[desk.primary]!
            precondition(metrics.count==memory.capacity/4 && metrics.maximum==256 && metrics.minimum==0)
            precondition(metrics.mean==256/Double(metrics.count) && abs(metrics.rms-256/sqrt(Double(metrics.count)))<1e-10)
            precondition(desk.frame.values[desk.primary]?.first==256)
            precondition(desk.frame.metadata.details["liveStride"]==String(size/2))
            desk.zoomTime(1024,anchor:0)
            await desk.refreshHistory(memory)
            precondition(desk.frame.first==block.count/4 && desk.frame.values[desk.primary]?.first==256)
            precondition(desk.stats[desk.primary]?.count==memory.capacity/4096)
            var moved=desk.horizontalView
            moved.pan(to:1)
            desk.moveHorizontal(moved)
            await desk.refreshHistory(memory)
            precondition(desk.stats[desk.primary]?.maximum==0 && desk.horizontalView.position==1)
            let timeView=desk.historyView
            desk.plot = .histogram
            precondition(desk.previewDelay==250_000_000)
            await desk.refreshHistory(memory)
            precondition(desk.historyView==timeView && desk.historyTrace?.span==memory.capacity/4)
            precondition(desk.current?.histogram?.maximum==256 && desk.stats[desk.primary]?.maximum==256)
            precondition(desk.frame.values[desk.secondary]?.first==0)
            desk.plot = .spectrum
            try memory.append(block,tail:Data(),at:UInt64((size+1)*block.count),frames:size+2,highWater:1,us:UInt64(size+2)) {true}
            await desk.refreshHistory(memory)
            precondition(desk.current?.spectrum != nil && desk.gateRange==0..<desk.frame.count)
            desk.plot = .time
            await desk.refreshHistory(memory)
            precondition(desk.historyView==timeView && desk.historyTrace?.span==memory.capacity/4096)
        }
        print("Live time axis: retained history, pan, peaks and wrapped 16/32 MiB limits passed")
    }

    static func checkSquareTrigger() async throws {
        let memory=try RollingMemory(rate:.mb200,capacityMiB:16)
        let live=DeskFeed.rolling(memory,"A")
        // 1 kHz at 50 MS/s. The newest 8192 samples all lie on the high plateau.
        let count=65536
        var data=Data()
        for i in 0..<count {
            let code = (i % 50000 < 25000 ? 310 : 0) + (i % 3 - 1)
            let raw=UInt16(bitPattern:Int16(code << 6))
            data.append(contentsOf:[UInt8(truncatingIfNeeded:raw),UInt8(raw>>8),0,0])
        }
        try memory.append(data,tail:Data(),at:0,frames:1,highWater:1,us:1300) {true}
        let desk=DeskModel()
        _=try await desk.updateFeed(live,samples:8192,estimate:false,after:nil)
        precondition(desk.page.metrics[desk.triggerChannel]?.minimum==309)
        desk.trigger.level=155
        desk.trigger.hysteresis=6
        desk.armed=true
        for mode in [TriggerSearch.Mode.rising,.falling] {
            desk.trigger.mode=mode
            let snapshot=try await desk.updateFeed(live,samples:8192,estimate:false,after:nil)
            guard let event=desk.match else {throw RollingMemory.invalid}
            precondition(desk.trigger.level==155 && desk.frame.count==8192)
            precondition(event.index+desk.frame.first == (mode == .rising ? 50000:25000))
            precondition(event.index-event.first==desk.trigger.pretrigger)
            precondition(desk.viewport.range==0..<8192 && desk.recordRange.count==desk.trigger.length)
            precondition(abs(Double(event.index)-8191*desk.trigger.position)<=1.5)
            precondition(snapshot?.position==UInt64(count/2))
        }
        desk.viewport.magnify(4,anchor:0.72)
        desk.viewport.pan(to:0.63)
        let zoom=desk.viewport
        desk.cursors=true
        desk.placeCursors()
        let offset=desk.a-zoom.range.lowerBound
        for gate in [DeskGate.visible,.cursors,.record] {
            desk.setGate(gate)
            for level in [155.0,400,400,155] {
                desk.trigger.level=level
                _=try await desk.updateFeed(live,samples:8192,estimate:false,after:nil)
                precondition((desk.match != nil) == (level==155))
                precondition(desk.viewport==zoom && desk.viewport.bounds==desk.timeBounds)
                if gate == .record {precondition(desk.gateRange==desk.recordRange)}
                precondition(desk.a-desk.viewport.range.lowerBound==offset && desk.current?.key.range==desk.gateRange)
                if level==155 {precondition(desk.viewport==zoom)}
            }
        }
        desk.viewport=ScopeViewport(desk.timeBounds)
        desk.placeCursors()
        print("Live horizontal zoom, pan, cursors and gates survived trigger loss and reacquisition")
        desk.trigger.level=400
        _=try await desk.updateFeed(live,samples:8192,estimate:false,after:nil)
        precondition(desk.match==nil && desk.trigger.level==400 && desk.frame.first==count-8192)
        print("Live 1 kHz: plateau-only preview, rising/falling alignment and manual threshold passed")
        // Each append changes the phase at the end of the ring. The requested
        // edge must stay on exactly the same sample, including odd DMA starts.
        let rolling=try RollingMemory(rate:.mb200,capacityMiB:16)
        let source=DeskFeed.rolling(rolling,"A")
        let period=10001
        desk.trigger=TriggerSearch(level:155,hysteresis:6,pretrigger:12500,length:25000)
        for k in 0..<8 {
            var block=Data(count:65536*4)
            block.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for j in 0..<65536 {words[2*j]=(65536*k+j)%period<5000 ? 310<<6 : 0}
            }
            try rolling.append(block,tail:Data(),at:UInt64(k*block.count),frames:k+1,highWater:1,us:UInt64(k+1)) {true}
            for position in [0.0,0.27,0.5,1.0] {
                desk.trigger.position=position
                _=try await desk.updateFeed(source,samples:32768,estimate:false,after:nil)
                let target=Int((desk.trigger.position*32767).rounded())
                precondition(desk.match?.index==target && (desk.frame.first+target)%period==0)
                precondition(desk.frame.values[desk.triggerChannel]?[target]==310)
            }
        }
        print("Live trigger: 32 phase/position checks locked to the exact sample")
    }

    static func checkRollingResizeAndTriggers() async throws {
        let memory=try RollingMemory(rate:.mb200,capacityMiB:16,paired:true)
        let peer=memory.companion!
        let chunk=1<<19
        let edge=7*chunk/4+511
        func append(_ i:Int,_ board:RollingMemory) throws {
            var data=Data(count:chunk)
            data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for j in 0..<(chunk/4) {words[j*2]=Int16(i)<<6}
                if board===peer && i==7 {
                    for j in 511...513 {words[j*2+1]=300<<6}
                }
            }
            try board.append(data,tail:Data(),at:UInt64(i*chunk),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
        }
        for i in 0..<35 {
            try append(i,memory)
            try append(i,peer)
        }
        let source=DeskFeed.rolling(memory,"A")
        let desk=DeskModel()
        desk.prepareHistory(source)
        _=try await desk.updateFeed(source,samples:8192,estimate:false,after:nil)
        desk.triggerChannel=desk.frame.channels[3]
        desk.trigger=TriggerSearch(mode:.positivePulse,level:150,hysteresis:5,minimumWidth:3,maximumWidth:3,
                                   pretrigger:1000,length:2000)
        desk.armed=true
        _=try await desk.updateFeed(source,samples:8192,estimate:false,after:nil)
        precondition(desk.match?.width==3 && desk.frame.first+desk.match!.index==edge)
        await desk.refreshHistory(memory)
        desk.zoomTime(0.00001)
        await desk.refreshHistory(memory)
        precondition(desk.historyView?.travel==0 && desk.rawHistoryHit?.width==3)
        precondition(desk.memoryStart+desk.rawHistoryHit!.index==edge && desk.totalMatches==1)
        let plotted=Double(edge-desk.memoryStart)/Double(desk.historyTrace!.span-desk.historyTrace!.span/desk.frame.count)
        precondition(abs(plotted+desk.fullTriggerOffset-desk.trigger.position)<1e-10)
        var pinch=desk.timeZoomMotion(anchor:0.9)
        pinch.target(4,at:1)
        let middle=pinch.presentation(at:1.03)
        precondition(middle.zoom>1 && middle.zoom<4)
        pinch.target(16,at:1.03)
        precondition(pinch.presentation(at:1.03)==middle)
        var lastZoom=1.0
        for tick in 0...6 {
            let view=pinch.presentation(at:1.03+Double(tick)/60)
            precondition(view.zoom>=lastZoom)
            lastZoom=view.zoom
            desk.moveHorizontal(view,panning:false)
            precondition(abs(plotted*desk.pendingTimeScale+desk.displayOffset-desk.plotTriggerPosition)<1e-8)
        }
        precondition(lastZoom==16 && desk.pendingTimeScale>16)
        desk.moveHorizontal(pinch.origin,panning:false)
        desk.zoomTime(16,anchor:desk.trigger.position)
        await desk.refreshHistory(memory)
        precondition(desk.pendingTimeScale==1)
        var reverse=desk.timeZoomMotion(anchor:0.1)
        reverse.target(0.0625,at:2)
        desk.moveHorizontal(reverse.presentation(at:2.05),panning:false)
        precondition(desk.pendingTimeScale<1 && desk.displayOffset>0 && desk.displayOffset+desk.pendingTimeScale<1)
        desk.moveHorizontal(reverse.origin,panning:false)
        print("Time pinch: continuous retarget, 16× trigger lock, both zoom-out edges and exact frame handoff")
        for fraction in [0.2,0.8,0.5] {
            desk.setTriggerPosition(fraction)
            await desk.refreshHistory(memory)
            precondition(abs(desk.bufferTriggerPosition-fraction)<0.001)
            precondition(desk.rawHistoryHit?.index==edge-desk.memoryStart)
        }
        desk.zoomTime(0.001)
        await desk.refreshHistory(memory)
        precondition(desk.frame.values[desk.triggerChannel]!.max()==300)
        desk.trigger.minimumWidth=4
        desk.trigger.maximumWidth=4
        await desk.refreshHistory(memory)
        precondition(desk.match==nil && desk.totalMatches==0)
        desk.trigger.minimumWidth=3
        desk.trigger.maximumWidth=3
        await desk.refreshHistory(memory)
        precondition(desk.rawHistoryHit?.width==3)
        let before=memory.progress.groups
        try memory.resize(capacityMiB:32)
        precondition(memory.progress.groups==before && peer.progress.groups==before)
        precondition(memory.capacity==32<<20 && memory.capacity==peer.capacity)
        func check(_ board:RollingMemory,_ range:Range<Int>) throws {
            for i in range {
                let start=UInt64(i*chunk/8)
                let data=try board.read(start..<(start+UInt64(chunk/8)))
                let first=data.withUnsafeBytes {$0.loadUnaligned(as:Int16.self)}
                let last=data.withUnsafeBytes {$0.loadUnaligned(fromByteOffset:chunk-4,as:Int16.self)}
                precondition(Int(first>>6)==i && last==first)
            }
        }
        try check(memory,3..<35)
        for i in 35..<69 {
            try append(i,memory)
            try append(i,peer)
        }
        try check(peer,5..<69)
        await desk.refreshHistory(memory)
        precondition(desk.rawHistoryHit?.width==3 && desk.historyTrace?.span==32<<18)
        try memory.resize(capacityMiB:16)
        try check(memory,37..<69)
        try check(peer,37..<69)
        await desk.refreshHistory(memory)
        precondition(desk.match==nil && desk.totalMatches==0 && desk.historyTrace?.span==16<<18)
        precondition(memory.view(columns:100)?.columns.first?.lo0==37)
        precondition((try? memory.resize(capacityMiB:8))==nil && peer.capacity==16<<20)
        desk.liveRate = .mb125
        desk.liveCapacity=1
        desk.liveRate = .mb200
        precondition(desk.liveCapacity==16)
        let slow=try RollingMemory(rate:.mb125,capacityMiB:16)
        try slow.resize(capacityMiB:1)
        precondition(slow.capacity==1<<20)
        memory.requestStop()
        precondition((try? memory.resize(capacityMiB:32))==nil && peer.capacity==16<<20)
        print("Live paired resize, wrapped history, B CH1 raw three-sample trigger and overwrite passed")
    }

    static func checkLivePlateau() async throws {
        let memory=try RollingMemory(rate:.mb125,capacityMiB:1)
        let source=DeskFeed.rolling(memory,"A"),desk=DeskModel()
        desk.prepareHistory(source)
        let period=31250
        for i in 0..<8 {
            let start=Int(memory.progress.bytes)
            var block=Data(count:memory.rate.block)
            block.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for j in 0..<(words.count/2) {
                    let rail=(start/4+j)%period<period/2 ? 300:0
                    words[2*j]=Int16(rail+j%(7+2*i)-3-i)<<6
                }
            }
            try memory.append(block,tail:Data(),at:UInt64(start),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
            _=try await desk.updateFeed(source,samples:8192,estimate:false,after:nil)
            await desk.refreshHistory(memory)
            let levels=desk.liveLevels[desk.triggerChannel]!
            precondition(levels == -3.0...303.0)
            if i==0 {
                precondition(desk.page.metrics[desk.triggerChannel]!.maximum==3)
                precondition(desk.trigger.level==150)
                desk.trigger.level=450
                desk.centerTriggerLevel()
                precondition(desk.trigger.level==150)
                desk.armed=true
            } else {
                precondition(desk.trigger.level==(i>3 ? 123:150))
                precondition((desk.match!.index+desk.frame.first)%period==0)
                if i==3 {desk.trigger.level=123}
            }
        }
        print("31.25 MS/s Live: 8192-point plateau, noisy rails, stable vertical bounds, 50% and manual threshold passed")
    }

    static func checkFullWindowLock() async throws {
        let memory=try RollingMemory(rate:.mb80,capacityMiB:1)
        let source=DeskFeed.rolling(memory,"A"),desk=DeskModel()
        desk.prepareHistory(source)
        let period=31334
        func append(_ i:Int) throws {
            let start=Int(memory.progress.bytes)
            var block=Data(count:memory.rate.block)
            block.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for j in 0..<(words.count/2) {
                    words[j*2]=(start/4+j)%period<period/2 ? 300<<6:0
                    words[j*2+1]=Int16(i)<<6
                }
            }
            try memory.append(block,tail:Data(),at:UInt64(start),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
        }
        var markers=Set<Int>(),measured=Set<Int>()
        for i in 0..<19 {
            try append(i)
            if i<2 {continue}
            if i==2 {
                _=try await desk.updateFeed(source,samples:8192,estimate:false,after:nil)
                await desk.refreshHistory(memory)
                desk.trigger.level=150
                desk.trigger.hysteresis=5
                desk.trigger.position=0.33
                desk.armed=true
                _=try await desk.updateFeed(source,samples:8192,estimate:false,after:nil)
                precondition(desk.match != nil)
                await desk.refreshHistory(memory)
            }
            if i<=6 {desk.zoomTime(0.5)}
            if i==10 {desk.trigger.mode = .falling}
            await desk.refreshHistory(memory)
            guard let hit=desk.rawHistoryHit else {throw RollingMemory.invalid}
            markers.insert(desk.bufferTriggerMarker!)
            measured.insert(hit.index)
            precondition(hit.index+desk.overviewShiftSamples==desk.bufferTriggerMarker)
            let trace=desk.memoryOverview!.traces[desk.triggerChannel]!.samples
            let width=desk.retainedSamples/(trace.count/2)
            let bin=hit.index/width
            // The displayed edge itself, including the extrema on either
            // side, stays within one overview column of the fixed line.
            precondition(width<=64 && trace[2*(bin-1)]==(i<10 ? 0:300))
            precondition(trace[2*(bin+1)]==(i<10 ? 300:0))
            precondition(abs(bin*width+desk.overviewShiftSamples-desk.bufferTriggerMarker!)<width)
            precondition(desk.frame.count==min(1<<18,8192<<(i-1)))
            precondition((desk.memoryStart+hit.index)%period==(i<10 ? 0:period/2))
            let local=desk.memoryStart+hit.index-desk.frame.first
            let actual=Double(local)/Double(desk.frame.count-1)
            precondition(abs(desk.fullTriggerOffset)<=Double(period/2+1)/Double(desk.frame.count-1))
            precondition(abs(actual+desk.fullTriggerOffset-desk.trigger.position)<1e-12)
        }
        precondition(markers.count==1 && measured.count>1)
        desk.zoomTime(64)
        await desk.refreshHistory(memory)
        let zoomed=desk.horizontalView,oldPage=desk.page.id,oldTrigger=desk.trigger
        let shift=desk.fullTriggerOffset,overviewShift=desk.overviewShiftSamples
        for fraction in [0.0,0.23,1.0,0.81] {
            desk.previewTriggerPosition(fraction,handle:zoomed)
            await desk.refreshHistory(memory)
            precondition(desk.plotTriggerPosition==fraction && desk.horizontalView==zoomed)
            precondition(desk.overviewShiftSamples==overviewShift)
            precondition(desk.page.id==oldPage && desk.trigger==oldTrigger && desk.fullTriggerOffset==shift)
            precondition(desk.bufferTriggerMarker==zoomed.index(at:fraction))
        }
        desk.finishTriggerPosition()
        precondition(abs(desk.plotTriggerPosition-0.81)<1e-9 && desk.fullTriggerOffset==shift)
        await desk.refreshHistory(memory)
        precondition(desk.alignedTriggerSample==Int((0.81*4095).rounded()) && desk.horizontalView==zoomed)
        let afterHandle=desk.page.id,afterSettings=desk.trigger,afterShift=desk.fullTriggerOffset
        for fraction in [0.05,0.95,0.6] {
            desk.previewTriggerPosition(fraction)
            await desk.refreshHistory(memory)
            precondition(desk.bufferTriggerPosition==fraction && desk.trigger==afterSettings)
            precondition(desk.page.id==afterHandle && desk.horizontalView==zoomed && desk.fullTriggerOffset==afterShift)
        }
        desk.finishTriggerPosition()
        await desk.refreshHistory(memory)
        precondition(desk.bufferTriggerPosition==0.6 && desk.page.id != afterHandle && desk.match != nil)
        desk.zoomTime(1.0/64)
        await desk.refreshHistory(memory)
        print("Live: 64× handle and buffer slider preview leave waveform fixed until release")
        desk.setTriggerPosition(0.68)
        await desk.refreshHistory(memory)
        let settings=desk.trigger,anchor=desk.overviewTriggerIndex
        precondition(anchor != nil)
        precondition(abs(desk.bufferTriggerPosition-0.68)<=Double(period)/Double(2*desk.retainedSamples))
        desk.zoomTime(4,anchor:settings.position)
        await desk.refreshHistory(memory)
        for position in [0.0,1.0,0.35,0.8] {
            var moved=desk.horizontalView
            moved.pan(to:position)
            desk.moveHorizontal(moved)
            await desk.refreshHistory(memory)
            precondition(desk.trigger==settings && desk.horizontalView==moved && desk.overviewTriggerIndex==anchor)
        }
        let absolute=desk.memoryStart+anchor!
        precondition(desk.panTrigger?.index==absolute)
        // The second input identifies each transfer, even when a locked
        // periodic waveform on the first input looks stationary.
        var previous=absolute
        desk.zoomTime(16,anchor:0.87)
        var requested=desk.horizontalView
        for i in 19..<51 {
            if i%8==0 {
                requested.pan(to:[0.0,1.0,0.35,0.8][i/8-3])
                desk.moveHorizontal(requested)
            }
            try append(i)
            await desk.refreshHistory(memory)
            precondition(desk.horizontalView==requested && desk.trigger==settings)
            guard let edge=desk.panTrigger?.index else {throw RollingMemory.invalid}
            precondition(edge-desk.memoryStart+desk.overviewShiftSamples==desk.bufferTriggerMarker)
            precondition(edge>previous && edge%period==period/2)
            previous=edge
            let delay=requested.range.lowerBound-desk.bufferTriggerMarker!
            let start=edge+delay
            precondition(desk.frame.count==4096 && desk.frame.first==start)
            precondition(desk.pannedTriggerLocal==edge-start)
            precondition(desk.memoryStart==Int(memory.progress.groups.lowerBound)*2)
            precondition(desk.frame.values[desk.frame.channels[1]]![0]==Double(start/(memory.rate.block/4)))
            for j in stride(from:0,to:4096,by:127) {
                precondition(desk.frame.values[desk.triggerChannel]![j]==((desk.frame.first+j)%period<period/2 ? 300:0))
            }
        }
        precondition(Int(memory.progress.groups.lowerBound)*2>absolute)
        try memory.resize(capacityMiB:2)
        await desk.refreshHistory(memory)
        precondition(desk.panTrigger != nil && desk.trigger==settings && desk.frame.count==4096)
        for i in 51..<55 {try append(i)}
        await desk.refreshHistory(memory)
        precondition(desk.retainedSamples==2<<18)
        desk.moveHorizontal(desk.horizontalView)
        precondition(desk.panTrigger != nil)
        try memory.resize(capacityMiB:1)
        await desk.refreshHistory(memory)
        precondition(desk.panTrigger != nil && desk.retainedSamples==1<<18 && desk.trigger==settings)
        print("Live: fixed buffer marker across changing edges, triggered resize 1→2→1 MiB passed")
        desk.followLatest()
        _=try await desk.updateFeed(source,samples:4096,estimate:false,after:nil)
        await desk.refreshHistory(memory)
        precondition(desk.panTrigger==nil && desk.frame.first>absolute && desk.match != nil)
        print("Live trigger: overview aligned across 17 DMA phases, four pans and 32 fresh transfers")
    }

    static func checkLiveBoundaryAlignment() async throws {
        let memory=try RollingMemory(rate:.mb200,capacityMiB:16)
        let source=DeskFeed.rolling(memory,"A"),desk=DeskModel()
        desk.prepareHistory(source)
        let period=50000,span=117756
        var baseline=[Int:[Double]]()
        var overviewBaseline:[Double]?
        for i in 0..<26 {
            let start=Int(memory.progress.bytes)
            var block=Data(count:1<<20)
            block.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for j in 0..<(words.count/2) {
                    words[2*j]=(start/4+j)%period<period/2 ? 300<<6:0
                    words[2*j+1]=Int16(i)<<6
                }
            }
            try memory.append(block,tail:Data(),at:UInt64(start),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
            if i==0 {continue}
            if i==1 {
                _=try await desk.updateFeed(source,samples:8192,estimate:false,after:nil)
                desk.setAnalysisWindow(524288,memory:memory)
                desk.trigger.level=150
                desk.trigger.hysteresis=5
                desk.setTriggerPosition(0.527)
                await desk.refreshHistory(memory)
                continue
            }
            let side=i<14 ? 0:1
            if i==2 || i==14 {
                var view=desk.horizontalView
                view.set(first:side*(524288-span),count:span)
                desk.moveHorizontal(view)
            }
            await desk.refreshHistory(memory)
            guard let event=desk.panTrigger else {throw RollingMemory.invalid}
            let first=desk.horizontalView.range.lowerBound
            precondition(first==side*(524288-span) && desk.frame.count==span)
            precondition(desk.frame.first-event.index==first-desk.bufferTriggerMarker!)
            let lag=Int(memory.progress.bytes)/4-524288-desk.memoryStart
            precondition((0..<period).contains(lag) && desk.overviewShiftSamples==0)
            guard let overview=desk.memoryOverview?.traces[desk.triggerChannel]?.samples else {throw RollingMemory.invalid}
            if let overviewBaseline {precondition(overview==overviewBaseline)}
            else {overviewBaseline=overview}
            precondition(overview.first==((desk.memoryStart%period)<period/2 ? 300:0))
            precondition(overview.last==(((desk.memoryStart+524287)%period)<period/2 ? 300:0))
            precondition(desk.frame.first==desk.memoryStart+first && desk.historyEvents.contains {$0.index==desk.bufferTriggerMarker})
            let signal=desk.frame.values[desk.triggerChannel]!
            if let prior=baseline[side] {precondition(signal==prior)}
            else {baseline[side]=signal}
        }
        print("Live 50 MS/s: 24 DMA phases, both exposed overview edges stable, all 117756 visible samples aligned")
        let count=1<<20
        desk.setAnalysisWindow(count,memory:memory)
        desk.trigger.holdoff=37500
        desk.setTriggerPosition(0.25)
        var previous=0
        for i in 26..<38 {
            let start=Int(memory.progress.bytes)
            var block=Data(count:1<<20)
            block.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for j in 0..<(words.count/2) {
                    words[2*j]=(start/4+j)%period<period/2 ? 300<<6:0
                    words[2*j+1]=Int16(i)<<6
                }
            }
            try memory.append(block,tail:Data(),at:UInt64(start),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
            await desk.refreshHistory(memory)
            guard let marker=desk.bufferTriggerMarker,let hit=desk.rawHistoryHit else {throw RollingMemory.invalid}
            precondition(desk.frame.count==count && desk.horizontalView.travel==0)
            precondition(hit.index==marker && desk.overviewShiftSamples==0 && abs(desk.displayOffset)<1/Double(count))
            precondition(desk.frame.first==desk.memoryStart && desk.frame.first>previous)
            previous=desk.frame.first
            precondition((desk.frame.first+marker)%period==0)
            for j in [0,1,marker-1,marker,count-2,count-1] {
                let sample=desk.frame.first+j
                precondition(desk.frame.values[desk.triggerChannel]![j]==(sample%period<period/2 ? 300:0))
                precondition(desk.frame.values[desk.frame.channels[1]]![j]==Double(sample/(1<<18)))
            }
        }
        print("Live 1×: 1048576 contiguous samples at 25%, 37500 holdoff, both ends verified over 12 wraps/updates")
        let ring=try RollingMemory(rate:.mb80,capacityMiB:1)
        let stream=DeskFeed.rolling(ring,"B"),full=DeskModel()
        full.prepareHistory(stream)
        for i in 0..<10 {
            let start=Int(ring.progress.bytes)
            var data=Data(count:ring.rate.block)
            data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                let words=raw.bindMemory(to:Int16.self)
                for j in 0..<(words.count/2) {
                    words[j*2]=(start/4+j)%period<period/2 ? 300<<6:0
                    words[j*2+1]=Int16(i)<<6
                }
            }
            try ring.append(data,tail:Data(),at:UInt64(start),frames:i+1,highWater:1,us:UInt64(i+1)) {true}
            if i<2 {continue}
            if i==2 {
                _=try await full.updateFeed(stream,samples:8192,estimate:false,after:nil)
                full.setAnalysisWindow(262144,memory:ring)
                full.trigger.level=150
                full.trigger.hysteresis=5
                full.setTriggerPosition(0.25)
            }
            if i==6 {full.zoomTime(2)}
            await full.refreshHistory(ring)
            if i==2 {continue}
            precondition(full.overviewShiftSamples==0 && full.rawHistoryHit != nil && full.rawHistoryHit?.index==full.bufferTriggerMarker,
                         "DMA \(i), first \(full.frame.first), count \(full.frame.count), marker \(String(describing:full.bufferTriggerMarker)), hit \(String(describing:full.rawHistoryHit)), shift \(full.overviewShiftSamples)")
            let ids=full.frame.values[full.frame.channels[1]]!
            let overview=full.memoryOverview!.traces[full.frame.channels[1]]!.samples
            precondition(overview.first==Double(full.memoryStart*4/data.count))
            precondition(overview.last==Double((full.memoryStart+262143)*4/data.count))
            if i>=6 {precondition(ids.count==131072 && overview.count==262144)}
            for j in ids.indices {
                precondition(ids[j]==Double((full.frame.first+j)*4/data.count))
            }
        }
        print("Live 1×/2×: analysis equals 1 MiB ring, contiguous overview across seven overwrites")
    }

    static func checkAnalysisWindow() async throws {
        let memory=try RollingMemory(rate:.mb4,capacityMiB:1)
        let source=DeskFeed.rolling(memory,"A"),desk=DeskModel()
        desk.prepareHistory(source)
        var data=Data(count:1<<20)
        data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
            let words=raw.bindMemory(to:Int16.self)
            for j in 0..<3 {words[2*(200000+j)]=300<<6}
        }
        try memory.append(data,tail:Data(),at:0,frames:1,highWater:1,us:1) {true}
        _=try await desk.updateFeed(source,samples:8192,estimate:false,after:nil)
        desk.trigger=TriggerSearch(mode:.positivePulse,level:150,hysteresis:5,minimumWidth:3,maximumWidth:3,
                                   pretrigger:1000,length:2000)
        desk.armed=true
        for n in [8192,131072,262144,4096] {
            desk.setAnalysisWindow(n,memory:memory)
            await desk.refreshHistory(memory)
            precondition(desk.retainedSamples==n && desk.memoryStart==262144-n && memory.progress.retained==1<<20)
            precondition(desk.totalMatches==(n>=65536 ? 1:0))
            if n<65536 {precondition(desk.overviewShiftSamples==0)}
            desk.zoomTime(4)
            await desk.refreshHistory(memory)
            desk.plot = .spectrum
            await desk.refreshHistory(memory)
            precondition(desk.current?.spectrum?.sampleCount==n && desk.frame.count==n)
            precondition(desk.totalMatches==(n>=65536 ? 1:0))
            desk.plot = .time
            await desk.refreshHistory(memory)
            precondition(desk.frame.count==n/4)
        }
        try memory.resize(capacityMiB:2)
        desk.setAnalysisWindow(524288,memory:memory)
        await desk.refreshHistory(memory)
        precondition(desk.analysisSamples==524288 && desk.retainedSamples==262144)
        try memory.append(Data(count:1<<20),tail:Data(),at:1<<20,frames:2,highWater:1,us:2) {true}
        desk.trigger.level=10000
        desk.setTriggerPosition(0.527)
        await desk.refreshHistory(memory)
        var moved=desk.horizontalView
        moved.set(first:98000,count:117756)
        desk.moveHorizontal(moved)
        await desk.refreshHistory(memory)
        precondition(desk.match==nil && desk.plotTriggerPosition>1 && desk.pannedTriggerLocal!>117756)
        for first in [100000,140000,300000,350000] {
            moved.set(first:first,count:117756)
            desk.moveHorizontal(moved)
            precondition(desk.previewDelay<20_000_000 && desk.pendingPanOffset != 0)
            let expected=Double(desk.bufferTriggerMarker!-first)/117755
            precondition(abs(desk.plotTriggerPosition-expected)<0.00001)
        }
        await desk.refreshHistory(memory)
        precondition(desk.match==nil && desk.plotTriggerPosition<0 && desk.pannedTriggerLocal!<0)
        precondition(desk.pendingPanOffset==0 && desk.horizontalView==moved)
        desk.trigger.level=150
        await desk.refreshHistory(memory)
        precondition(desk.panTrigger != nil && desk.plotTriggerPosition<0)
        print("Live 524288 / 117756: immediate pan, offscreen T on both sides through loss and reacquisition passed")
        try memory.resize(capacityMiB:1)
        await desk.refreshHistory(memory)
        precondition(desk.analysisSamples==262144 && desk.retainedSamples==262144)
        print("Live analysis: bounded raw pulse search, FFT follows analysis window, resize clamp passed")
    }

    static func checkFeed() async throws {
        try await checkLiveBoundaryAlignment()
        try await checkAnalysisWindow()
        try await checkLivePlateau()
        try await checkFullWindowLock()
        try await checkRollingResizeAndTriggers()
        try await checkContinuous()
        try await checkAutoSetup()
        try await checkSquareTrigger()
        let calibration=CenteredLevels.Scale(input:0,columns:[0,2],offsetDAC:0,mvPerCode:2,zeroMV:10)
        let raw=TriggerScale(calibration:calibration,estimated:false)
        let mv=TriggerScale(calibration:calibration,estimated:true)
        for var scale in [raw,mv] {
            let sample=scale.estimated ? 320.0:155.0
            let percent=scale.conversion(.percent).display(sample)
            scale.probeFactor=10
            precondition(scale.conversion(.millivolts).display(sample)==3200)
            precondition(scale.conversion(.volts).native(3.2)==sample)
            precondition(scale.conversion(.millivolts,width:true).display(scale.estimated ? 10:5)==100)
            precondition(scale.conversion(.percent).display(sample)==percent)
        }
        precondition(TriggerScale.Unit.millivolts.rawValue=="mV" && TriggerScale.Unit.volts.rawValue=="V")
        precondition(amplitudeReference(ScopeFrame.estimatedMV)=="1 mV")
        precondition(raw.conversion(.millivolts).display(155)==320)
        precondition(raw.conversion(.volts).native(0.32)==155)
        precondition(raw.conversion(.millivolts,width:true).display(6.28)==12.56)
        precondition(mv.conversion(.percent).native(50)==522)
        precondition(mv.conversion(.fullScale,width:true).display(512)==0.5)
        precondition(mv.range == -1014...1032)
        precondition(raw.conversion(.millivolts).rms(5,mean:3) == hypot(8,16))
        precondition(TriggerScale(calibration:nil,estimated:false).resolved(.volts) == .percent)
        for unit in TriggerScale.Unit.allCases {
            precondition(raw.resolved(unit)==unit && mv.resolved(unit)==unit)
            precondition(abs(raw.conversion(unit).display(155)-mv.conversion(unit).display(320)) < 1e-10)
        }
        let data=Data((0..<8192).flatMap { _ -> [UInt8] in [64,0,128,0,192,0,0,255] })
        let memory=try RollingMemory(rate:.mb200,capacityMiB:16,paired:true)
        let live=DeskFeed.rolling(memory,"A")
        try memory.append(data,tail:Data(),at:0,frames:1,highWater:1,us:100) {true}
        let pending=try live.snapshot(samples:8192,estimate:false,after:nil)
        precondition(pending==nil)
        try memory.companion!.append(data,tail:Data(),at:0,frames:1,highWater:1,us:100) {true}
        let desk=DeskModel()
        guard let first=try await desk.updateFeed(live,samples:8192,estimate:true,after:nil) else {throw RollingMemory.invalid}
        let f=desk.frame
        precondition(f.count==8192 && f.first==8192 && f.nominalClock && f.unit=="code" && !first.canEstimate)
        precondition(f.channels.count==4 && f.metadata.details["relativeDelayVerified"]=="false")
        precondition(desk.history.count==1 && desk.history.first?.frame.metadata.origin=="SD200")
        precondition(f.values[f.channels[0]]?.prefix(2)==[1,3] && f.values[f.channels[3]]?.prefix(2)==[2,-4])
        precondition(desk.triggerLevelRange == -512...511)
        precondition(desk.triggerScale?.units == [.percent,.fullScale])
        precondition(f.channels.map {desk.inputLabel($0)} == ["A·CH0","A·CH1","B·CH0","B·CH1"])
        desk.selectTriggerInput(f.channels[0])
        desk.trigger.level=26
        desk.trigger.position=0.3
        let original=desk.trigger
        var probes=DeskConnections()
        probes["B",1]=true
        desk.prepareHistory(live,wiring:probes)
        precondition(desk.liveProbeFactors==[1,1,1,10])
        desk.setLiveProbe(10,channel:f.channels[0])
        desk.setLiveProbe(1,channel:f.channels[3])
        desk.prepareHistory(live,wiring:probes)
        precondition(desk.liveProbeFactors==[10,1,1,1] && desk.triggerScale?.probeFactor==10)
        precondition(desk.trigger==original && desk.frame.values==f.values)
        desk.setLiveProbe(1,channel:f.channels[0])
        print("Live probes: independent A/B inputs, 1×/10× voltage conversion, unchanged ADC and trigger")
        desk.selectTriggerInput(f.channels[3])
        desk.trigger.level=7
        desk.trigger.position=0.8
        let alternate=desk.trigger
        desk.selectTriggerInput(f.channels[0])
        precondition(desk.trigger==original && desk.primary==f.channels[0])
        desk.selectTriggerInput(f.channels[3])
        precondition(desk.trigger==alternate && desk.primary==f.channels[3])
        desk.selectTriggerInput(f.channels[0])
        desk.trigger.level=2
        let band=desk.trigger.hysteresis
        let same=try live.snapshot(samples:8192,estimate:false,after:first.position)
        precondition(same==nil)
        desk.plot = .spectrum
        desk.viewport.set(first:120,count:4096)
        desk.a=131;desk.b=300
        let wider=Data((0..<8192).flatMap { _ -> [UInt8] in [64,0,128,0,192,1,0,255] })
        try memory.append(wider,tail:Data(),at:65536,frames:2,highWater:1,us:200) {true}
        try memory.companion!.append(data,tail:Data(),at:65536,frames:2,highWater:1,us:200) {true}
        _=try await desk.updateFeed(live,samples:8192,estimate:false,after:first.position)
        precondition(desk.page.metrics[desk.triggerChannel]?.maximum==7)
        precondition(desk.triggerLevelRange == -512...511 && desk.trigger.level==2 && desk.trigger.hysteresis==band)
        precondition(desk.current?.spectrum != nil && desk.viewport.range.lowerBound==120 && desk.a==131 && desk.b==300)
        let auto=DeskModel()
        _=try await auto.updateFeed(live,samples:8192,estimate:false,after:nil)
        auto.trigger.level=4
        auto.armed=true
        auto.search()
        while auto.busy {await Task.yield()}
        precondition(auto.armed && auto.trigger.level==4 && auto.match != nil)
        for fraction in [0.0,0.25,0.5,1.0] {
            auto.trigger.delay=12
            auto.trigger.position=fraction
            _=try await auto.updateFeed(live,samples:8192,estimate:false,after:nil)
            guard let event=auto.match else {throw RollingMemory.invalid}
            precondition(event.index==Int((8191*auto.trigger.position).rounded()))
            precondition(auto.frame.values[auto.triggerChannel]?[event.index]==7)
            precondition(auto.trigger.delay==0 && event.index-event.first==Int((fraction*Double(event.count-1)).rounded()))
        }
        auto.trigger.level=400
        _=try await auto.updateFeed(live,samples:8192,estimate:false,after:nil)
        precondition(auto.armed && auto.match==nil && auto.viewport.range==0..<8192)
        auto.trigger.level=4
        _=try await auto.updateFeed(live,samples:1024,estimate:false,after:nil)
        precondition(auto.match != nil && auto.trigger.length==512 && auto.trigger.position==1)
        auto.armed=false
        auto.clearTrigger()
        precondition(!auto.armed && auto.viewport.range==0..<1024)
        desk.selectPlot(.spectrum)
        desk.setGate(.visible)
        let range=desk.gateRange
        precondition(desk.inspector==2 && desk.plot == .spectrum)
        desk.selectPlot(.logic)
        desk.selectPlot(.logic)
        precondition(desk.plot == .logic && desk.activeGate == .record)
        desk.changeBus(.spi)
        desk.setDecodeGate(.cursors)
        let pins=desk.logic
        precondition(desk.gateRange==131..<301 && desk.gate == .visible)
        desk.showAcquisition()
        precondition(desk.busAcquisition && desk.plot == .logic)
        desk.selectPlot(.spectrum)
        precondition(desk.inspector==2 && desk.gateRange==range)
        desk.selectPlot(.logic)
        precondition(!desk.busAcquisition && desk.logic==pins && desk.gateRange==131..<301)
        desk.selectPlot(.time)
        precondition(desk.inspector==0 && desk.gateRange==range)
        print("Independent Bus decode range, pin mapping, FFT and Time tabs passed")
        let stream=SD200StreamMonitor(.duo)!
        for name in ["A","B"] {
            stream.push(.init(name:name,index:2,target:1042,divisor:2500,bytes:data.prefix(PXIeStreamWindowBytes)))
        }
        guard let block=try DeskFeed.stream(stream,"B").snapshot(samples:8192,estimate:false,after:nil)
        else {throw RollingMemory.invalid}
        precondition(block.frame.metadata.details["card"]=="B" && block.frame.nominalClock)
        precondition(block.frame.count*block.frame.channels.count==PXIeStreamBlockBytes/2)
        precondition(block.frame.first==block.frame.count*2)
        // Exercise both transports with quadrature square waves, including
        // the secondary channel selection used by I/Q, VSA and XY.
        var pulse=Data()
        for i in 0..<16384 {
            pulse.append(contentsOf:[0,i%32<16 ? 32:224,0,(i+8)%32<16 ? 32:224])
        }
        try memory.append(pulse,tail:Data(),at:131072,frames:3,highWater:1,us:300) {true}
        try memory.companion!.append(pulse,tail:Data(),at:131072,frames:3,highWater:1,us:300) {true}
        for name in ["A","B"] {
            stream.push(.init(name:name,index:3,target:1042,divisor:2500,bytes:pulse.prefix(PXIeStreamWindowBytes)))
        }
        let oldest=try live.capture(samples:40960,historyPosition:0)
        precondition(oldest.frame.first==0)
        let clip=try live.capture(samples:40960)
        precondition(clip.frame.count==40960 && clip.frame.first==8192 && clip.frame.channels.count==4)
        precondition(!memory.stopRequested && memory.companion?.stopRequested==false)
        let tooLong=try? live.capture(samples:65536)
        precondition(tooLong==nil)
        let file=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString+".scope")
        defer {try? FileManager.default.removeItem(at:file)}
        try ScopeSnapshot.write(clip.frame,to:file)
        let reopened=try ScopeSnapshot.read(file)
        precondition(reopened.first==clip.frame.first && reopened.values==clip.frame.values)
        for feed in [live,DeskFeed.stream(stream,"B"),DeskFeed.clip(clip)] {
            let model=DeskModel()
            for mode in DeskPlot.allCases {
                model.plot=mode
                let result=try await model.updateFeed(feed,samples:8192,estimate:false,after:nil)
                guard result != nil,let report=model.current else {
                    throw ScopeError("Feed \(mode.rawValue) failed: " + (model.analysisError ?? "missing result"))
                }
                if mode == .xy {precondition(report.phase != nil)}
            }
            model.plot = .spectrum
            await model.refreshAnalysis()
            let old=model.serial
            let change=Task {try await model.updateFeed(feed,samples:8192,estimate:false,after:nil)}
            let deadline=Date().addingTimeInterval(10)
            while model.serial==old && Date()<deadline {await Task.yield()}
            precondition(model.serial != old)
            // Observe the very first actor turn after the page changes.
            // The old implementation showed a spinner for at least 35 ms.
            precondition(model.current?.spectrum != nil && model.current?.key.id==model.page.id)
            _=try await change.value
            print(model.frame.source,DeskPlot.allCases.count,"analysis modes and atomic FFT refresh passed")
        }
        print("Live and Stream analysis: paired time range, ADC lanes, overlap exclusion, FFT and cursor persistence passed")
    }

    static func checkPreview() async throws {
        try await checkFeed()
        typealias F=DeskBusFixture
        let devices=F.prepared(front:true), state=F.status(devices)
        let a=try table("A",12), b=try table("B",13)
        let startup=DeskModel()
        startup.beginDeviceWorkspace(live:true)
        var ready=F.feed(state)
        ready.cachedCalibration={ name,_ in name=="A" ? a:b }
        await startup.refreshDevices(using:ready)
        precondition(startup.showingLive && startup.tablePreview == .loaded)
        precondition(startup.liveTarget?.liveAvailable(card:startup.liveCard,rate:startup.liveRate)==true)
        let debug=DeskModel()
        debug.beginDeviceWorkspace(live:true)
        debug.returnFromDevices()
        await debug.refreshDevices(using:ready)
        precondition(!debug.devices.displaying && !debug.showingLive && debug.request.source == .simulation)
        let fetches=DeskBusCounter()
        var source=F.feed(state)
        source.cachedCalibration={ name,_ in
            let n=fetches.next()
            precondition(name == (n % 2 == 1 ? "A":"B"))
            return name == "A" ? a:b
        }
        let desk=DeskModel()
        let page=desk.page.id
        await desk.refreshDevices(using:source)
        precondition(desk.tablePreview == .loaded && !desk.readingTables && desk.sdProfiles.map(\.card)==["A","B"])
        precondition(desk.sdProfiles.map(\.registryID) == state.cards.map(\.identity))
        precondition(desk.page.id==page && !desk.armed && !desk.sdDisconnected && !desk.running)
        let linked=desk.devices.observation
        desk.focusDevice(2,input:1)
        await desk.refreshDevices(using:source)
        await desk.refreshDevices(force:true,using:source)
        precondition(desk.tablePreview == .loaded && desk.devices.selectedCard=="B" && fetches.next()==3)
        desk.disconnectDevices()
        precondition(desk.sdProfiles.isEmpty && desk.tablePreview == .idle)

        var bad=F.feed(state)
        let failures=DeskBusCounter()
        bad.cachedCalibration={ name,_ in
            _=failures.next()
            return name=="A" ? a:try table(name,14)
        }
        let wrong=DeskModel()
        await wrong.refreshDevices(using:bad)
        await wrong.refreshDevices(using:bad)
        precondition(wrong.sdProfiles.isEmpty && wrong.tablePreview == .unavailable && failures.next()==3)
        precondition(wrong.error==nil && !wrong.locked && wrong.devices.state == .ready)
        bad.cachedCalibration={ name,_ in name=="A" ? try table(name,12,offset:12288):b }
        do { _=try linked.calibrationPreview(using:bad); preconditionFailure("Different table publication") }
        catch {}

        // Reject changing services, a replaced signed host or a new
        // publication even under the original service. Do not fetch B.
        let newer=F.status([devices[0],devices[1],F.card(3,service:777,fields:devices[2].probe)])
        let old=F.status([devices[0],devices[1],F.card(3,fields:devices[2].probe.merging(["CalBase":12288]) {_,v in v})])
        for i in 0...3 {
            let scans=DeskBusCounter(), stamps=DeskBusCounter(), calls=DeskBusCounter()
            let feed=DeskDiscovery(inventory:{
                if scans.next()==1 { return state }
                return i==0 ? newer:i==1 ? old:state
            },stamp:{ stamps.next()==1 || i != 2 ? [40]:[41] },check:{
                if i==3 { throw SD200Plan.changed }
            },connect:{ preconditionFailure("No nested handshake") },cachedCalibration:{ name,_ in
                _=calls.next()
                return name=="A" ? a:b
            })
            do { _=try linked.calibrationPreview(using:feed); preconditionFailure("Stale binding") }
            catch {}
            precondition(calls.next() == (i==3 ? 1:2))
        }

        let sim=DeskModel()
        sim.selectSource(.simulation)
        var guarded=F.feed(state)
        guarded.cachedCalibration={ _,_ in preconditionFailure("Unexpected cache access") }
        await sim.refreshDevices(using:guarded)
        precondition(!sim.devices.displaying && sim.sdProfiles.isEmpty)
        var cold=F.feed(F.status([F.bridge(),F.card(2),F.card(3)]))
        cold.cachedCalibration=guarded.cachedCalibration
        await DeskModel().refreshDevices(using:cold)

        let paused=DeskModel(), unlock=DispatchSemaphore(value:0)
        var slow=F.feed(state)
        slow.cachedCalibration={ name,_ in
            precondition(name=="A")
            guard unlock.wait(timeout:.now()+4) == .success else { throw SD200Plan.changed }
            return a
        }
        let live=slow
        let attempt=Task {await paused.refreshDevices(using:live)}
        for _ in 0..<200 where !paused.readingTables {
            try await Task.sleep(nanoseconds:5_000_000)
        }
        precondition(paused.readingTables && paused.tablePreview == .reading)
        paused.scan(single:true)
        precondition(!paused.busy)
        paused.disconnectDevices()
        unlock.signal()
        await attempt.value
        precondition(!paused.readingTables && paused.tablePreview == .idle && paused.sdProfiles.isEmpty)
        precondition(paused.devices.state == .paused && paused.hardware==nil)
        print("Calibration preview: checked metadata, dual cache, idle reuse, driver and host changes, cancellation")
    }

    static func writeStreamStub(_ nodes:[Endpoint],status:InstrumentStatus,seconds:Int,folder:URL) throws {
        func path(_ name:String) -> URL {folder.appendingPathComponent(name)}
        var saved=try JSONSerialization.jsonObject(with:JSONEncoder().encode(Chassis(nodes))) as! [String:Any]
        saved["adcAlignmentOK"]=true
        saved["inventoryByCard"]=nil
        saved["transportByCard"]=nil
        let closed=try JSONSerialization.data(withJSONObject:saved)
        try closed.write(to:path("A-closed.json"))
        let ids=status.cards.compactMap(\.serviceID)
        let bindings=try JSONEncoder().encode(ids)
        try bindings.write(to:path("bindings.json"))
        let report=try JSONSerialization.data(withJSONObject:["card":"A","probeVersion":SD200Target.versionNumber,
            "registryID":status.cards[0].identity,"origin":"directDMA","seconds":seconds])
        try report.write(to:path("A-report.json"))
        // A small dummy file is sufficient. Only the host may qualify its contents.
        let wave=path("A.pxstream")
        try Data([0xa0]).write(to:wave)
    }

    static func pendingNodes(_ seconds:Int) -> [Endpoint] {
        typealias F=DeskBusFixture
        let wide=seconds==1, clock=RingReport.clockCheck(seconds)
        let mv=clock ? 10000:1000
        let prepared=F.prepared(front:true)
        var p=prepared[2].probe
        p["AnalogRangeMV"]=mv
        let divisor=RingReport.divider(seconds)
        var first=prepared[1].probe
        first["AnalogRangeMV"]=mv
        first.merge([
            "StreamReady":1,"StreamRestored":1,"StreamIdle":1,"StreamFlags":0x7c7f,
            "StreamStopped":65535,"StreamFailure":0,"StreamBias":0,"StreamRetained":0,
            "StreamPrior":0,"StreamCompleted":2,"StreamEntered":2,"StreamMatches":1,
            "StreamDivisor":divisor,"StreamStable":wide ? 143360:75008,"StreamReads":146,
            "StreamWrites":clock || wide ? 67:65,"RingSource":4,"RingEarly":1,
            "RingLimit":wide ? 326:RingReport.limit(seconds),"RingHighWater":1,"RingAck":1,
            "RingRound":1,"RingClosed":1,"RingPrevious":0,
            "RingFrontKey":Int(pxieTomicLivePreset(UInt64(mv),20)),"RingFrontPhase":5,
            "RingFrontReady":1,"RingFrontReturned":1,"RingFrontFailure":0,"RingFrontIdleChecks":3,
            "RingFrontReadyPolls":32,"RingFrontOffset0":32600,"RingFrontOffset1":32580,
            "RingFrontCap0":0,"RingFrontCap1":0,"RingFrontCommands":16,"RingFrontAtArm":20,
            "RingFrontWrites":36,"RingFrontWaitUS":153100,"RingFrontSetupUS":82000,
            "RingFrontReleaseUS":71560
        ]) {_,v in v}
        if wide { first["RingWindowBytes"]=61696 }
        if wide || clock {
            first["StreamClockSteps"]=31
            first["StreamClockRatio"]=0x02000000|divisor
        }
        let a=F.card(2,fields:first)
        let nodes=[F.bridge(),a,F.card(3,fields:p)]
        return nodes
    }

    static func checkSessionLookup(_ nodes:[Endpoint],status:InstrumentStatus,seconds:Int) async throws {
        let fm=FileManager.default
        let root=fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString,isDirectory:true)
        let folder=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        defer {try? fm.removeItem(at:root)}
        func path(_ name:String) -> URL {folder.appendingPathComponent(name)}
        try writeStreamStub(nodes,status:status,seconds:seconds,folder:folder)
        let ids=status.cards.compactMap(\.serviceID)
        let closed=try Data(contentsOf:path("A-closed.json"))
        let bindings=try Data(contentsOf:path("bindings.json"))
        let report=try Data(contentsOf:path("A-report.json"))
        let wave=path("A.pxstream")
        func locate()->DeskStreamSession? {DeskStreamSession.find(folder,in:root,for:status)}
        guard let item=locate() else {preconditionFailure("Session candidate \(seconds)")}
        precondition(!item.quiet && item.round==1 && item.seconds==seconds)
        let matches=DeskStreamSession.candidates(in:root,for:status)
        precondition(matches==[item],"Candidates \(matches.count), path \(matches.first?.folder.path==item.folder.path)")
        if !RingReport.clockCheck(seconds) {
            let desk=DeskModel(streamLibrary:root)
            desk.devices.automatic=true
            await desk.refreshDevices(using:DeskBusFixture.feed(status))
            let target=try SD200Target(status)
            precondition(desk.streamDestination(target)==nil)
            desk.sdDisconnected=true
            desk.confirmSingle=true
            let marker=path("B-before.json")
            try report.write(to:marker)
            desk.useStreamSession(item)
            precondition(desk.streamDestination(target)==nil && desk.error != nil)
            try fm.removeItem(at:marker)
            desk.useStreamSession(item)
            precondition(desk.streamDestination(target)==item.folder && desk.error==nil)
            desk.devices.preferred = .single
            let shape:RingLayout=seconds==1 ? .wide:.ordinary
            let extra=SD200StreamCost.copies*(6*1_048_576+RingWriter.requiredMemory(frames:2,layout:shape))
            guard let plan=desk.streamPlan(target) else {throw SD200Plan.changed}
            precondition(desk.streamImportBytes(target)==extra && plan.cost.importBytes==extra)
            precondition(plan.cost.requiredSpace==extra+SD200StreamCost.copies*RingWriter.requiredMemory(seconds:seconds,both:false,layout:shape))
            precondition(plan.advice(minimum:"1",priority:.space,shared:false,free:plan.cost.requiredSpace-1) == .shortBy(1))
            precondition(plan.hasRoom(plan.cost.requiredSpace) && !plan.hasRoom(plan.cost.requiredSpace-1))
            precondition(!desk.sdDisconnected && !desk.confirmSingle && desk.sdTransfer==nil && !desk.armed)
            desk.disconnectDevices()
            desk.useStreamSession(item)
            precondition(desk.hardware==nil && desk.devices.state == .paused)
        }
        let link=root.appendingPathComponent(UUID().uuidString)
        try fm.createSymbolicLink(at:link,withDestinationURL:folder)
        precondition(DeskStreamSession.find(link,in:root,for:status)==nil)
        let other=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.copyItem(at:folder,to:other)
        precondition(DeskStreamSession.candidates(in:root,for:status).count==2)
        try fm.removeItem(at:other)
        for name in ["A-no-start.json","B.incomplete","B-before.json","B-closed.json","B-front.json","B.pxstream","A-INCOMPLETE.txt"] {
            try Data([1]).write(to:path(name))
            precondition(locate()==nil)
            try fm.removeItem(at:path(name))
        }
        try JSONEncoder().encode(Array(ids.reversed())).write(to:path("bindings.json"))
        precondition(locate()==nil)
        try bindings.write(to:path("bindings.json"))
        try Data(repeating:1,count:131073).write(to:path("A-report.json"))
        precondition(locate()==nil)
        try report.write(to:path("A-report.json"))
        try fm.moveItem(at:path("A-closed.json"),to:path("other"))
        try fm.createSymbolicLink(at:path("A-closed.json"),withDestinationURL:path("other"))
        precondition(locate()==nil)
        try fm.removeItem(at:path("A-closed.json"))
        try closed.write(to:path("A-closed.json"))
        precondition(locate()==item)
        try fm.removeItem(at:wave)
        precondition(locate()==nil)
        var quiet=nodes
        var p=nodes[1].probe
        p["RingNoStart"]=1
        quiet[1]=DeskBusFixture.card(2,fields:p)
        let stopped=DeskBusFixture.status(quiet)
        var q=try JSONSerialization.jsonObject(with:JSONEncoder().encode(Chassis(quiet))) as! [String:Any]
        q["adcAlignmentOK"]=true
        q["inventoryByCard"]=nil
        q["transportByCard"]=nil
        try JSONSerialization.data(withJSONObject:q).write(to:path("A-closed.json"))
        try report.write(to:path("A-no-start.json"))
        precondition(locate()==nil)
        precondition(DeskStreamSession.find(folder,in:root,for:stopped)?.quiet==true)
        precondition(DeskRAMRecord.importEstimate(status:stopped,previous:folder,entries:[])==SD200StreamCost.copies*7*1_048_576)
    }

    // A valid first ring receipt on A forces the next card and, for
    // wrapping recordings and double windows, the exact duration as well.
    static func checkPendingStream() async throws {
        typealias F=DeskBusFixture
        for seconds in [1,5,6,45,180,900] {
            let wide=seconds==1, clock=RingReport.clockCheck(seconds)
            let nodes=pendingNodes(seconds)
            let first=nodes[1].probe,p=nodes[2].probe,a=nodes[1]
            let state=F.status(nodes)
            try await checkSessionLookup(nodes,status:state,seconds:seconds)
            guard let target=try? SD200Target(state) else {
                preconditionFailure("Pending stream failed at \(seconds), \(state.errors)")
            }
            precondition(target.actions(seconds:4).isEmpty)
            let model=DeskModel()
            model.devices.automatic=true
            await model.refreshDevices(using:F.feed(state))
            let slot=SD200SingleStreams(target,preferred:4)
            precondition(model.hardware==state && !model.armed && !model.sdDisconnected)
            precondition(model.devices.selectedCard=="B" && model.request.card=="B" && model.devices.displaying)
            if clock {
                #if PXIE_NATIVE_DESK
                precondition(slot.clock?.card=="B" && model.devices.state == .ready)
                #else
                precondition(slot.hostStep?.card=="B" && slot.hostStep?.action.seconds==seconds)
                precondition(slot.durations.isEmpty && slot.clock==nil && slot.seconds==0)
                precondition(model.devices.state == .hostContinuation)
                #endif
            } else {
                precondition(slot.seconds==seconds && slot.durations==[seconds] && slot.hostStep==nil)
                precondition(model.devices.state == .ready)
                model.devices.preferred = .single
                let plan=model.streamPlan(target)
                precondition(plan?.seconds==seconds && plan?.wideOnly==wide && plan?.offers(4)==false)
                let layout=SD200SingleStreams.RateChoices(slot.actions,preferred:nil).layout(for:seconds)
                precondition(layout.doubleWindow==wide && layout.bulk==nil)
                guard let planOnly=plan,planOnly.presets.count==1,planOnly.presets.first?.cost==planOnly.cost,
                      case .match(let only,true)=planOnly.advice(minimum:"1",priority:.rate,shared:false,free:.max)
                      else {throw SD200Plan.changed}
                precondition(only.seconds==seconds && only.cost.requiredSpace==SD200StreamCost.copies*RingWriter.requiredMemory(seconds:seconds,both:false,layout:wide ? .wide:.ordinary))
                precondition(planOnly.advice(minimum:"1",priority:.rate,shared:true,free:.max) == .unavailable)
                model.selectStreamDuration(4,for:target,plan:plan!)
                precondition(model.streamPlan(target)==plan)
                var second=first
                for key in ["BDF","ChassisPort"] { second[key]=p[key] }
                let end=F.status([F.bridge(),a,F.card(3,fields:second)])
                precondition(F.feed(end).read(previous:nil,force:false).state == .finished)
            }
            model.focusDevice(1,input:1)
            await model.refreshDevices(using:F.feed(state))
            precondition(model.devices.selectedCard=="A" && model.devices.input==1)
            var failed=first
            failed["StreamFailure"]=1
            let invalid=F.status([F.bridge(),F.card(2,fields:failed),F.card(3,fields:p)])
            await model.refreshDevices(using:F.feed(invalid))
            precondition(!model.devices.state.linked && model.hardware==nil)
        }
        print("Reconnection: pending B at 1/5/6/45/180/900 seconds, retained selection, closed and invalid receipts")
    }

    // Exercise the same stdout pipe, including a receiver which pauses
    // before reading the first pair. Never touch the installed host or PCI.
    static func checkPreviewPipe() throws {
        typealias F=DeskBusFixture
        let target=try SD200Target(F.status(F.prepared(front:true)))
        let session=UUID(),reader=Pipe()
        let out=reader.fileHandleForWriting,input=reader.fileHandleForReading
        defer {try? input.close()}
        let start=DispatchSemaphore(value:0),resume=DispatchSemaphore(value:0)
        let progress=DispatchSemaphore(value:0),stop=SD200Stop()
        let source=SD200StreamMonitor(.duo)!,received=SD200StreamMonitor(.duo)!
        let raw=Data(repeating:0,count:PXIeStreamWindowBytes)
        let marker=Data("SD200W01".utf8)
        @Sendable func publish(_ slot:Int,_ name:String) {
            source.push(.init(name:name,index:slot,target:1042,divisor:2500,bytes:raw,hostBytesPerSecond:4000000))
        }
        DispatchQueue.global(qos:.userInitiated).async {
            defer {try? out.close()}
            do {
                let result=try SD200PreviewPipe.whileCapturing(out,id:session,monitor:source,stop:stop) {
                    publish(0,"A")
                    precondition(source.snapshot().isEmpty)
                    publish(0,"B")
                    start.signal()
                    guard resume.wait(timeout:.now()+8) == .success else {throw StreamMemory.invalid}
                    for i in 1...800 {publish(i,"A");publish(i,"B")}
                    publish(801,"A")
                    progress.signal()
                    return marker
                }
                try out.write(contentsOf:result)
            } catch {preconditionFailure("Preview sender: \(error)")}
        }
        precondition(start.wait(timeout:.now()+4) == .success)
        var fd=pollfd(fd:input.fileDescriptor,events:Int16(POLLIN),revents:0)
        // Wait for a real envelope before simulating UI backpressure.
        precondition(poll(&fd,1,4000)>0 && fd.revents & Int16(POLLIN) != 0)
        resume.signal()
        precondition(progress.wait(timeout:.now()+4) == .success)
        var messages=[Data]()
        try SD200PreviewPipe.receive(id:session,target:target,monitor:received) { n in
            let data=try StreamMemory.exactRead(input,count:n)
            if n>8 {messages.append(data)}
            return data
        }
        let tail=try StreamMemory.exactRead(input,count:marker.count)
        try StreamMemory.checkEOF(input)
        precondition(!stop.requested && tail==marker && messages.count>=2)
        let pair=received.snapshot()
        precondition(pair.map(\.name)==["A","B"] && pair.allSatisfy{$0.index==800 && $0.bytes==raw && $0.hostBytesPerSecond==4_000_000})
        precondition(received.display().count==2)
        precondition(received.volume?.bytes==801*2*PXIeStreamBlockBytes && received.volume?.staged==false)
        let paired=SD200StreamMonitor(.duo,forward:true)!
        precondition(paired.volume==nil)
        try paired.received(windows:801)
        precondition(paired.volume?.bytes==received.volume?.bytes && paired.volume?.staged==true)
        for bad in [800,1043] {
            do {try paired.received(windows:bad);preconditionFailure("Bad staged volume accepted")} catch {}
        }
        try paired.received(windows:1042)
        precondition(paired.volume?.fraction==1)
        func pack(_ bytes:Data)->[Data] {
            var n=UInt64(bytes.count).littleEndian
            return [withUnsafeBytes(of:&n){Data($0)},bytes]
        }
        let end=Data(count:8)
        func decode(_ list:[Data],_ monitor:SD200StreamMonitor,_ key:UUID) throws {
            var items=list[...]
            try SD200PreviewPipe.receive(id:key,target:target,monitor:monitor) { n in
                guard let d=items.popFirst(),d.count==n else {throw StreamMemory.invalid}
                return d
            }
            precondition(items.isEmpty)
        }
        func reject(_ items:[Data],_ key:UUID?=nil) {
            do {
                try decode(items,SD200StreamMonitor(.duo)!,key ?? session)
                preconditionFailure("Invalid preview accepted")
            } catch {}
        }
        let first=pack(messages[0]),last=pack(messages.last!)
        reject(first+[end],UUID())
        reject(last+last+[end])
        reject(last+first+[end])
        reject([Data(repeating:255,count:8)])
        reject([first[0]])
        reject(pack(Data([0,1]))+[end])
        var frame=try JSONSerialization.jsonObject(with:messages[0]) as! [String:Any]
        let windows=frame["windows"] as! [[String:Any]]
        precondition(windows[0]["index"] as? Int==0)
        func corrupt(_ key:String,_ value:Any) throws {
            var changed=windows
            changed[1][key]=value
            frame["windows"]=changed
            reject(pack(try JSONSerialization.data(withJSONObject:frame))+[end])
        }
        try corrupt("name","A")
        try corrupt("target",1043)
        try corrupt("index",1)
        try corrupt("divisor",500)
        try corrupt("bytes",Data([1]).base64EncodedString())
        try corrupt("hostBytesPerSecond",-1)
        let idle=SD200StreamMonitor(.duo)!
        try decode([end],idle,session)
        precondition(idle.snapshot().isEmpty)
        let old=try SD200PreviewPipe.whileCapturing(.nullDevice,id:session,monitor:nil,stop:stop) {marker}
        precondition(old==marker && SD200PreviewPipe.ready(live:false)==Data("SD200OK1".utf8))
        // The new host must see the complete start marker and EOF, even
        // after the viewer has finished sending the predecessor.
        func accepts(_ bytes:Data,live:Bool,forward:Bool=false) throws -> Bool {
            let pipe=Pipe()
            defer {try? pipe.fileHandleForReading.close()}
            try pipe.fileHandleForWriting.write(contentsOf:bytes)
            try pipe.fileHandleForWriting.close()
            do {try SD200PreviewPipe.finishRequest(pipe.fileHandleForReading,live:live,forward:forward);return true}
            catch {return false}
        }
        let begin=SD200PreviewPipe.begin
        for n in 0...begin.count {
            let attempt=try accepts(Data(begin.prefix(n)),live:true)
            precondition(attempt==(n==begin.count))
        }
        let dirty=try accepts(begin+Data([0]),live:true),legacy=try accepts(Data(),live:false)
        let wrong=try accepts(Data("SD200GO2".utf8),live:true)
        precondition(legacy && !dirty && !wrong)
        let advanced=SD200PreviewPipe.forwardBegin
        for n in 0...advanced.count {
            let attempt=try accepts(Data(advanced.prefix(n)),live:true,forward:true)
            precondition(attempt==(n==advanced.count))
        }
        for bad in [begin,advanced+Data(count:1),advanced+advanced] {
            let accepted=try accepts(bad,live:true,forward:true)
            precondition(!accepted)
        }
        precondition(SD200PreviewPipe.ready(live:true,forward:true)==Data("SD200OK3".utf8))
        let unexpected=Pipe(),lost=SD200Stop()
        try unexpected.fileHandleForReading.close()
        let write=unexpected.fileHandleForWriting
        precondition(fcntl(write.fileDescriptor,F_SETNOSIGPIPE,1) != -1)
        let relay=RingForwarder(write){lost.request()}
        relay.enqueue(raw,card:"A",index:0)
        do {_=try relay.finish();preconditionFailure("Lost RAM viewer accepted")}
        catch {precondition(lost.requested)}
        try write.close()
        let broken=Pipe(),closed=SD200Stop()
        try broken.fileHandleForReading.close()
        precondition(fcntl(broken.fileHandleForWriting.fileDescriptor,F_SETNOSIGPIPE,1) != -1)
        do {
            _=try SD200PreviewPipe.whileCapturing(broken.fileHandleForWriting,id:session,monitor:source,stop:closed) {marker}
            preconditionFailure("Broken preview must fail")
        } catch {precondition(closed.requested)}
        try broken.fileHandleForWriting.close()

        // A 64-block preview needs the exact switched-clock and calibration
        // identity. Drop the estimate on stale clocks, reject stale bindings.
        let board=target.cards[0],rate=BulkRate.large500,shape=RingLayout(bulk:rate)
        let switched=SD200StreamMonitor(.stream("A",4,1,rate.token))!
        let scale:[[String:Any]]=(0...1).map { i in
            ["input":i,"columns":[i,i+2],"offsetDAC":32768,"mvPerCode":1.0,"zeroMV":2.0]
        }
        var plan:[String:Any]=["card":"A","registryID":board.identity,"tableSHA256":String(repeating:"a",count:64),
            "version":target.version,"frontKey":1000,"binding":board.serviceID!,"scales":scale]
        var clock:[String:Any]=["api":PXIeStampAPI,"registry":board.registryID,"method":shape.method(4),
            "limit":shape.limit(4),"divisor":rate.divisor,"round":1,"frontKey":1000,"centers":0x80008000,
            "source":PXIeRingAfterFront,"steps":15,"ratio":0x02000000|rate.divisor,"normalADC":PXIeStreamNormalADC]
        func scaleMessage(_ i:Int) throws -> [Data] {
            let w:[String:Any]=["name":"A","index":i,"target":shape.logicalLimit(4),"divisor":rate.divisor,
                "bytes":raw.base64EncodedString(),"previewClock":clock]
            let body:[String:Any]=["id":session.uuidString,"windows":[w],"scales":[plan]]
            return pack(try JSONSerialization.data(withJSONObject:body))+[end]
        }
        try decode(scaleMessage(63),switched,session)
        let live=switched.display()
        precondition(live.count==1 && live[0].estimates?.first?.mean==2 && live[0].binding==board.serviceID)
        clock["centers"]=0
        try decode(scaleMessage(127),switched,session)
        precondition(switched.display().first?.estimates==nil && switched.display().first?.inputs==nil)
        plan["binding"]=target.cards[1].serviceID!
        do {
            try decode(scaleMessage(191),switched,session)
            preconditionFailure("Rebound scale")
        } catch {precondition(switched.snapshot().first?.index==127)}
        print("RAM preview: explicit start marker and EOF, broken pipe, calibration identity, switched clock and stale scale passed")
        print("RAM preview: slow reader, 801 pairs, partial last pair, ordered framing, malformed data and old host passed")
    }

    static func checkStreamAdvice() throws {
        var checks=0
        for both in [false,true] {
            guard let plan=DeskStreamPlan(seconds:4,both:both) else {throw SD200Plan.changed}
            for invalid in ["","0","9000","901","1.5","-1"," 8","8 ","+8","２","9s","⁰","100000000000000000000"] {
                precondition(plan.advice(minimum:invalid,priority:.rate,shared:false,free:.max) == .invalid)
            }
            let menu=both ? RingReport.duoDurations:RingReport.durations
            let bytes=Dictionary(uniqueKeysWithValues:menu.map { ($0,SD200StreamCost.copies*RingWriter.requiredMemory(seconds:$0,both:both)) })
            let sizes=Array(Set(bytes.values.flatMap{[$0-1,$0]}+[Int.max,0]))
            for s in menu {
                guard let row=plan.presets.first(where:{$0.seconds==s}) else {throw SD200Plan.changed}
                precondition(row.cost.requiredSpace==bytes[s] && row.groupNS==RingReport.periodNS(s))
                precondition(row.sharedAvailable==(both && [20,150,900].contains(s)))
            }
            for shared in [true,false] {
                for priority in DeskStreamPlan.Priority.allCases {
                    let sorted=menu.filter { !shared || (both && [20,150,900].contains($0)) }.sorted { a,b in
                        let x=priority == .rate ? RingReport.divider(a):bytes[a]!
                        let y=priority == .rate ? RingReport.divider(b):bytes[b]!
                        return x==y ? a<b:x<y
                    }
                    for minimum in 1...900 {
                        let choices=sorted.filter{$0>=minimum}
                        for free in sizes {
                            let answer=plan.advice(minimum:String(minimum),priority:priority,shared:shared,free:free)
                            checks+=1
                            if let expected=choices.first(where:{bytes[$0]! <= free}) {
                                guard case .match(let row,true)=answer, row.seconds==expected,
                                      row.cost.requiredSpace==bytes[expected] else {throw SD200Plan.changed}
                            } else if let smallest=choices.map({bytes[$0]!}).min() {
                                precondition(answer == .shortBy(smallest-free))
                            } else {precondition(answer == .unavailable)}
                        }
                    }
                }
            }
            // Unknown measurements may be displayed but cannot be accepted.
            guard case .match(let pick,false)=plan.advice(minimum:"17",priority:.rate,shared:false,free:nil)
                else { throw SD200Plan.changed }
            for n in [Int.min,-1] {
                precondition(plan.advice(minimum:"17",priority:.rate,shared:false,free:n) == .match(pick,capacityKnown:false))
            }
            for n:Int? in [nil,0,pick.cost.requiredSpace-1] {
                precondition(plan.confirmed(pick,minimum:"17",priority:.rate,shared:false,free:n)==nil)
            }
            precondition(plan.confirmed(pick,minimum:"17",priority:.rate,shared:false,free:Int.max)==pick.seconds)
            precondition(plan.confirmed(pick,minimum:"900",priority:.rate,shared:false,free:Int.max)==nil)
            guard case .match(let slow,true)=plan.advice(minimum:"17",priority:.space,shared:false,free:.max)
                else {throw SD200Plan.changed}
            precondition(slow.seconds != pick.seconds)
            precondition(plan.confirmed(slow,minimum:"17",priority:.rate,shared:false,free:.max)==nil)
        }
        print("Stream advice:",checks,"duration, shared start and capacity checks")
    }

    /// The duration picker can reuse one pair of closed journals. Compare
    /// it with fresh decisions on every card, including unavailable choices.
    static func checkStreamMenu() throws {
        typealias F=DeskBusFixture
        let seconds=RingReport.durations+RingReport.clockDurations+[-1,0,59,901,Int.max]
        var checks=0
        for nodes in [[F.bridge(),F.card(2),F.card(3)],F.prepared(),F.beforeTrim(),F.prepared(front:true)] {
            for other in [0,1] {
                var status=F.status(nodes)
                status.otherTunnelFunctions=other
                let target=try SD200Target(status)
                let preview=SD200SingleStreams(target,preferred:4)
                precondition(preview.actions==target.actions(seconds:preview.seconds))
                let states=target.cards.map(\.probe)
                for duration in seconds {
                    let list=preview.actions(seconds:duration)
                    precondition(list==target.actions(seconds:duration))
                    if other != 0 {precondition(!list.contains(.duo) && !list.contains(.prepare))}
                    if target.frontTests==2 {
                        var expected=[SD200Action]()
                        if RingReport.durations.contains(duration) || RingReport.clockCheck(duration) {
                            for card in ["A","B"] {
                                if let n=RingReport.nextRound(states,card:card,seconds:duration) {
                                    expected.append(.stream(card,duration,n,"front"))
                                }
                                if duration==1 && RingReport.nextRound(states,card:card,seconds:1,doubleWindow:true)==1 {
                                    expected.append(.stream(card,1,1,"wide"))
                                }
                                if [1,4].contains(duration) && target.version>=281 {
                                    for rate in BulkRate.allCases {
                                        if let n=RingReport.nextRound(states,card:card,seconds:duration,bulk:rate) {
                                            expected.append(.stream(card,duration,n,rate.token))
                                        }
                                    }
                                }
                                if RingStep.waitSelector(duration,version:target.version) != nil,
                                   RingReport.nextRound(states,card:card,seconds:duration,waitKey:1)==1 {
                                    expected.append(.stream(card,duration,1,"wait"))
                                }
                                if duration==40, RingReport.nextRound(states,card:card,seconds:40,stepKey:1)==1 {
                                    expected.append(.stream(card,40,1,"step"))
                                }
                            }
                        }
                        let streams=list.filter { if case .stream=$0 {return true};return false }
                        precondition(streams==expected)
                    }
                    checks+=1
                }
            }
        }
        print("Stream menus:",checks,"independent choices, ordering and backplane restrictions passed")
    }

    static func checkStreamPlans() async throws {
        try checkStreamAdvice()
        try checkStreamMenu()
        typealias F=DeskBusFixture
        var count=0
        for both in [false,true] {
            let valid=both ? RingReport.duoDurations:RingReport.durations
            for s in valid {
                guard let plan=DeskStreamPlan(seconds:s,both:both) else {throw SD200Plan.changed}
                let n=both ? 2:1
                precondition(plan.both==both && plan.seconds==s && plan.offers(s))
                let options=plan.rows.flatMap(\.seconds)
                precondition(options.sorted()==valid.sorted() && plan.rows.map(\.id)==plan.rows.map(\.id).sorted())
                precondition(plan.selected.id==RingReport.divider(s) && plan.selected.seconds.contains(s))
                let payload=Double(n)*plan.groupsPerSecond*8.0/1e6
                precondition(abs(plan.cost.payloadMBps-payload)<1e-9 && plan.cost.payloadMBps==plan.selected.payloadMBps)
                let archive=n*(RingReport.limit(s)*(RingWriter.frameBytes+16)+16384+4*1024*1024)
                let required=SD200StreamCost.copies*n*(RingReport.limit(s)*(32768+1024)+16384+4*1024*1024)
                precondition(plan.cost.bytes+n*4194304==archive && RingWriter.requiredSpace(seconds:s,both:both)==archive)
                precondition(plan.cost.requiredSpace==required && required>archive)
                precondition(!plan.hasRoom(required-1) && plan.hasRoom(required))
                precondition(plan.sharedAvailable==(both && [20,150,900].contains(s)))
                count+=1
            }
            for invalid in [-1,0,5,6,9,15,59,901,Int.max] {
                precondition(DeskStreamPlan(seconds:invalid,both:both)==nil)
            }
        }
        precondition(DeskStreamPlan.storage(1)=="1 MB")
        precondition(DeskStreamPlan.storage(213000002,roundUp:false)=="213 MB")
        precondition(DeskStreamPlan.storage(213000002)=="214 MB")
        precondition(DeskStreamPlan.storage(12_000_000_000)=="12 GB")
        precondition(SD200StreamCost(seconds:1,both:false,importBytes:-1)==nil)
        precondition(SD200StreamCost(seconds:1,both:false,importBytes:Int.max)==nil)
        precondition(SD200StreamCost(seconds:1,both:true,layout:.wide)==nil)
        precondition(SD200StreamCost(seconds:2,both:false,layout:.wide)==nil)
        let device=DeskModel(), pair=F.status(F.prepared(front:true))
        await device.refreshDevices(using:F.feed(pair))
        let target=try SD200Target(pair)
        device.devices.preferred = .single
        guard let first=device.streamPlan(target), !first.both else { throw SD200Plan.changed }
        let edited=SD200PathDraft(TomicPosition(-2,1,acMask:2,loadMask:1)!)
        let baseline=SD200PathDraft()
        device.devices.pathA=edited
        device.devices.pathB=edited
        device.devices.scanning=true
        device.selectStreamDuration(1,for:target,plan:first)
        device.devices.scanning=false
        device.devices.trigger=true
        device.selectStreamDuration(1,for:target,plan:first)
        device.devices.trigger=false
        device.selectStreamDuration(0,for:target,plan:first)
        precondition(device.devices.pathA==edited && device.devices.pathB==edited)
        precondition(device.sdSeconds==4)
        device.selectStreamDuration(1,for:target,plan:first)
        guard let one=device.streamPlan(target),device.sdSeconds==1 else {throw SD200Plan.changed}
        precondition(device.devices.pathA==baseline && device.devices.pathB==baseline)
        let wide=target.actions(seconds:1).contains {if case .stream(_,_,_,"wide")=$0{return true};return false}
        precondition((one.wideCost != nil)==wide)
        precondition(first.presets.first(where:{$0.seconds==1})?.cost==one.cost)
        precondition(!device.sdDisconnected && !device.armed && device.sdTransfer==nil)
        if let info=one.wideCost {
            precondition(info.bytes==RingWriter.waveformBytes(seconds:1,layout:.wide))
            precondition(info.requiredSpace==SD200StreamCost.copies*(326*(65536+1024)+16384+4194304))
        }
        let faster=target.actions(seconds:1).compactMap(\.bulkRate)
        if target.version>=281 {
            let offered=BulkRate.allCases.filter {$0.minimumVersion<=target.version}
            precondition(faster==offered.filter {$0.seconds==1})
            precondition(faster.contains(.eight667)==(target.version>=289))
            var shown=one
            for rate in offered {
                precondition(device.streamRates(target,plan:shown)?.available==offered)
                device.devices.pathA=edited
                device.selectStreamRate(rate,for:target,plan:shown)
                guard let fast=device.streamPlan(target) else {throw SD200Plan.changed}
                precondition(fast.bulk==rate && fast.cost.bytes==RingWriter.waveformBytes(seconds:rate.seconds,layout:RingLayout(bulk:rate)))
                precondition(fast.selected.id==rate.divisor && fast.seconds==rate.seconds)
                let pages=rate.eight ? 481:rate.large ? 121:31
                let bytes=rate.count*(pages*16384+1024)+16384+(rate.eight ? 196:rate.large ? 52:28)*1024*1024
                if rate == .large333 {
                    precondition(rate.nominalRate=="333.33" && abs(fast.cost.payloadMBps-1000.0/3)<1e-8)
                }
                if rate == .eight667 {
                    let timing=DeskReadCadence(rate)!
                    precondition(rate.seconds==1 && rate.nominalRate=="666.67" && rate.rollovers==2)
                    precondition(fast.cost.bytes==715723376 && abs(fast.cost.payloadMBps-2000.0/3)<1e-8)
                    precondition(timing.retainedBytes==668_467_200 && timing.retainedSize=="668.47 MB")
                    precondition(timing.retainedBytes+timing.extraBytes==91*7_864_576)
                }
                if rate == .eight500 {
                    precondition(rate.count==276 && fast.cost.bytes==2170732096 && fast.cost.payloadMBps==500)
                    let timing=DeskReadCadence(rate)!
                    precondition(timing.retainedBytes==2_005_401_600 && timing.retainedSize=="2005.40 MB")
                    precondition(timing.retainedBytes+timing.extraBytes==276*7_864_576)
                    precondition(DeskReadCadence.alternative(for:.large500,among:offered) == .eight500)
                    precondition(DeskReadCadence.alternative(for:.large500,among:[.large500]) == nil)
                    precondition(DeskReadCadence.alternative(for:rate,among:offered) == nil)
                }
                if rate == .large500 {
                    precondition(rate.count==1039 && fast.cost.bytes==2043388592 && fast.cost.payloadMBps==500)
                }
                precondition(fast.cost.requiredSpace==SD200StreamCost.copies*bytes)
                let extra=bytes+1724
                guard let resume=DeskStreamPlan(target,preferred:.single,single:rate.seconds,duo:DeskDuoChoice(),bulk:rate,importBytes:extra)
                else {throw SD200Plan.changed}
                precondition(resume.cost.bytes==fast.cost.bytes && resume.cost.importBytes==extra)
                precondition(resume.cost.requiredSpace==fast.cost.requiredSpace+extra && resume.selected==fast.selected)
                precondition(resume.advice(minimum:"1",priority:.rate,shared:false,free:resume.cost.requiredSpace-1) == .shortBy(1))
                precondition(device.devices.pathA==baseline && device.analogPaths(target).isEmpty)
                device.selectStreamRate(nil,for:target,plan:shown)
                precondition(device.streamPlan(target)==fast)
                shown=fast
            }
            device.selectStreamRate(nil,for:target,plan:shown)
            precondition(device.streamPlan(target)==one)
        }
        device.selectStreamDuration(8,for:target,plan:first)
        precondition(device.sdSeconds==1)
        device.devices.preferred = .dual
        guard let dual=device.streamPlan(target), dual.both else {throw SD200Plan.changed}
        device.selectStreamDuration(20,for:target,plan:dual)
        guard let joint=device.streamPlan(target),joint.seconds==20,joint.sharedAvailable else {throw SD200Plan.changed}
        guard let live=device.duoRoutes(target,plan:joint), let preview=DeskDuoRoutes(joint,choice:device.devices.pair)
        else {throw SD200Plan.changed}
        precondition(live.allowed == [.independent,.pulse] && !live.tablesAvailable && !live.offline)
        precondition(preview.offline && preview.allowed == DeskDuoRoute.allCases)
        device.selectDuoRoute(.pulse,from:preview,for:target,plan:joint)
        device.selectDuoRoute(.analog,from:live,for:target,plan:joint)
        precondition(device.devices.pair.route == .independent)
        device.devices.pathA=edited
        device.selectDuoRoute(.pulse,from:live,for:target,plan:joint)
        precondition(device.devices.pair.route == .pulse && device.devices.pathA==baseline)
        precondition(!device.sdDisconnected && device.sdTransfer==nil && !device.armed)
        device.selectDuoRoute(.independent,from:live,for:target,plan:joint)
        precondition(device.devices.pair.route == .pulse)
        device.devices.pair.edge=true
        device.devices.pair.step=true
        device.devices.pathA=edited
        device.devices.pathB=edited
        device.selectStreamDuration(10,for:target,plan:joint)
        precondition(!device.devices.pair.shared && !device.devices.pair.edge && !device.devices.pair.step)
        precondition(device.devices.pathA==baseline && device.devices.pathB==baseline)
        device.sdDisconnected=true
        device.devices.pathA=edited
        device.devices.pathB=edited
        device.sdDisconnected=false
        precondition(device.devices.pathA==baseline && device.devices.pathB==baseline)
        precondition(device.devices.pair.seconds==10 && device.sdSeconds==1 && !device.sdDisconnected && !device.armed)
        device.selectDuoRoute(.pulse,from:live,for:target,plan:joint)
        precondition(!device.devices.pair.shared)
        for seconds in RingReport.duoDurations(version:F.version) {
            guard let plan=DeskStreamPlan(seconds:seconds,both:true) else {throw SD200Plan.changed}
            var sample=DeskDuoChoice()
            sample.seconds=seconds
            guard let start=DeskDuoRoutes(plan,choice:sample) else {throw SD200Plan.changed}
            let count=seconds==20 ? 4:[150,900].contains(seconds) ? 3:1
            precondition(start.allowed.count==count)
            for a in start.allowed {
                for b in start.allowed {
                    sample.route=a;sample.route=b
                    precondition(sample.route==b && sample.shared==b.shared && sample.edge==b.edge && sample.step==(b == .step))
                }
            }
        }
        device.devices.pair.shared=true
        device.devices.preferred = .hardware
        precondition(!device.devices.pair.shared && device.streamPlan(target)==nil)
        let single=device.devices.edgeA
        device.devices.preferred = .sharedInput
        device.focusDevice(1,input:1)
        device.chooseEdge("A",target:target)
        device.devices.sharedEdge.setSteps(-12)
        let shared=device.devices.sharedEdge
        precondition(shared.input==1 && device.devices.preferred == .sharedInput && device.devices.edgeA==single)
        device.focusDevice(2,input:0)
        precondition(!device.canConfigureEdge("B",target:target))
        device.chooseEdge("B",target:target)
        precondition(device.devices.sharedEdge==shared && device.devices.preferred == .sharedInput)
        device.focusSharedSource(target:target)
        precondition(device.devices.selectedCard=="A" && device.devices.input==1 && device.devices.preferred == .sharedInput)
        device.devices.sharedEdge.ac0=true
        device.devices.pathB=edited
        device.devices.preferred = .hardware
        precondition(device.devices.pathB==baseline)
        precondition(!device.devices.sharedEdge.ac0 && device.devices.edgeA==single)
        precondition(!device.sdDisconnected && !device.armed && device.sdTransfer==nil)
        device.disconnectDevices()
        device.selectStreamDuration(20,for:target,plan:dual)
        precondition(device.devices.pair == DeskDuoChoice())
        print("Stream plans:",count,"timings, sizes, routing resets, RAM limits and stale clicks")
    }

    static func checkSegmentPlans() {
        let version=SD200Target.versionNumber
        var cases=0
        for joint in [false,true] {
            let depths=DeskSegmentDraft.depths(version,joint:joint)
            precondition(depths.map(\.rawValue)==(joint ? [2,4,8,16]:[1,2,4,8,16]))
            for d in depths {
                for pos in InputOrigin.allCases {
                    var draft=DeskSegmentDraft()
                    draft.select(d,version:version,joint:joint)
                    draft.origin=pos
                    guard let plan=DeskSegmentBudget(draft,version:version,joint:joint) else {preconditionFailure()}
                    let n=d.rawValue*(joint ? 2:1)
                    precondition(plan.cards==(joint ? 2:1) && plan.count==d.rawValue)
                    precondition(plan.groups==2_639_936 && plan.codes==n*10_559_744)
                    precondition(abs(plan.ms-2.1119488)<1e-9 && plan.before==pos.before && plan.after==pos.after)
                    precondition(plan.pages==53*n)
                    precondition(plan.bytes==plan.pages*FullAnalogAudit.size+plan.cards*65_536)
                    precondition(plan.requiredSpace==plan.bytes+8_388_608)
                    for width in [100.0,641.0,1276.0] {
                        precondition(DeskSegmentBudget.nearest(width*plan.reference,width:width)==pos)
                    }
                    cases+=1
                }
            }
        }
        precondition(DeskSegmentBudget.nearest(-3,width:100) == .quarter)
        precondition(DeskSegmentBudget.nearest(200,width:100) == .threeQuarters)
        precondition(DeskSegmentBudget.nearest(.infinity,width:80)==nil)
        precondition(DeskSegmentBudget.nearest(8,width:.nan)==nil)
        precondition(DeskSegmentBudget.nearest(0,width:0)==nil)
        var draft=DeskSegmentDraft()
        draft.select(.one,version:version,joint:true)
        precondition(draft.depth == .two)
        draft.depth = .one
        precondition(DeskSegmentBudget(draft,version:version,joint:true)==nil)
        draft.depth = .sixteen
        precondition(DeskSegmentBudget(draft,version:264,joint:true)==nil)
        draft.depth = .two
        draft.origin = .half
        precondition(DeskSegmentBudget(draft,version:157,joint:false)==nil)
        precondition(DeskSegmentBudget(draft,version:164,joint:true)==nil)
        draft.holdoff = .us20000
        draft.select(.sixteen,version:version,joint:false)
        precondition(draft.holdoff == .off)
        draft.deadline = .long
        draft.renewal = .completed
        var setup=DeskDevices()
        setup.segmentsA=draft
        setup.segmentsAB=draft
        setup.preferred = .single
        precondition(setup.segmentsA.depth == .sixteen && setup.segmentsA.origin == .half)
        precondition(setup.segmentsA.renewal == .stop && setup.segmentsAB.deadline == .standard)
        setup.clearSetup()
        precondition(setup.segmentsA == DeskSegmentDraft() && setup.segmentsAB == DeskSegmentDraft())
        print("Segment plans:",cases,"independent and paired windows, reference positions, pages and budgets")
    }

    static func checkRegistration() async throws {
        typealias F=DeskBusFixture
        let prefix="XMK4M33WP7\tcom.allegro.pxiehost.probe "
        let good="*\t*\t"+prefix+"(1.3/241)\tPXIeProbe\t[activated enabled]"
        let old="\t\t"+prefix+"(1.239/240)\tPXIeProbe\t[terminating for upgrade via delegate]"
        let pending="\t*\t"+prefix+"(1.273/274)\tPXIeProbe\t[activated waiting for user]"
        let other=good.replacingOccurrences(of:"XMK4M33WP7",with:"OTHERTEAMX")
        let data=Data([other,old,good].joined(separator:"\n").utf8)
        let listed=[DeskDriverEntry(build:241,state:.enabled),.init(build:240,state:.removing)]
        precondition(DeskDriverEntry.parse(data)==listed)
        // Real upgrade topology: v308 enabled, both cards still running v306,
        // plus a much older registration that is being uninstalled.
        let active308="*\t*\t"+prefix+"(1.307/308)\tPXIeProbe\t[activated enabled]"
        let retiring="\t\t"+prefix+"(1.305/306)\tPXIeProbe\t[terminating for upgrade via delegate]"
        let obsolete="\t\t"+prefix+"(1.291/292)\tPXIeProbe\t[uninstalling]"
        let installed=DeskDriverEntry.parse(Data([retiring,obsolete,active308].joined(separator:"\n").utf8))!
        let check=DeskDriverCheck.observed(installed)
        precondition(DeskDriverStep.resolve(check,target:308,versions:[306,306],incompatible:true) == .reconnect)
        precondition(DeskDriverEntry.canRemove(check,target:308))
        precondition(!DeskDriverEntry.canRemove(check,target:307))
        precondition(!DeskDriverEntry.canRemove(.unavailable,target:308))
        precondition(!DeskDriverEntry.canRemove(.observed([.init(build:308,state:.approval)]),target:308))
        precondition(!DeskDriverEntry.canRemove(.observed([.init(build:308,state:.enabled),.init(build:306,state:.enabled)]),target:308))
        precondition(DeskDriverStep.resolve(check,target:308,versions:[nil,nil],incompatible:false) == .attach)
        let removed=DeskDriverCheck.observed(Array(installed.dropFirst()))
        for hasOldCards in [false,true] {
            let step=DeskDriverStep.resolve(removed,target:308,versions:hasOldCards ? [306,306]:[],incompatible:hasOldCards)
            precondition(step.recovering(true) == .reactivate && step.recovering(false)==step)
        }
        for step:DeskDriverStep in [.approval,.restart,.newerApp,.checking,.reconnect,.previousUpdate(306,307)] {
            precondition(step.recovering(true)==step)
        }
        precondition(DeskDeviceState.empty.awaitingDriverPair && DeskDeviceState.single.awaitingDriverPair &&
                     DeskDeviceState.controller.awaitingDriverPair && !DeskDeviceState.ready.awaitingDriverPair)
        print("Driver recovery: blocked update, manual removal, transient detach and explicit reactivation passed")

        func step(_ state: DeskDriverEntry.State, _ versions: [Int?] = [304,304]) -> DeskDriverStep {
            DeskDriverStep.resolve(.observed([.init(build:305,state:state),.init(build:304,state:.removing)]),
                                   target:305,versions:versions,incompatible:true)
        }
        let transition = [DeskDriverEntry(build:307,state:.enabled), .init(build:306,state:.removing)]
        func mayRelease(_ a:Int, _ b:Int, protocolVersion:Int = 1, active:Bool = true) -> Bool {
            let pair = F.status([F.bridge(),F.card(2,fields:["ProbeVersion":a,"UpgradeProtocol":protocolVersion]),
                                 F.card(3,fields:["ProbeVersion":b,"UpgradeProtocol":protocolVersion])])
            return DeskDriverEntry.canRetire(active ? transition : [.init(build:307,state:.approval)],
                                             target:307,cards:pair.cards)
        }
        precondition(mayRelease(306,306) && !mayRelease(306,306,active:false))
        precondition(!mayRelease(306,306,protocolVersion:0) && !mayRelease(305,305))
        precondition(!mayRelease(306,307) && !mayRelease(307,307))
        precondition(step(.removing).recovering(true) == .waitingForRemoval)
        precondition(step(.enabled) == .reconnect && step(.enabled,[305,304]) == .reconnect)
        precondition(step(.approval) == .approval && step(.disabled) == .approval)
        precondition(step(.reboot) == .restart && step(.enabled,[306,nil]) == .newerApp)
        precondition(DeskDriverStep.resolve(.observed(listed),target:305,versions:[241,241],incompatible:true) == .previousUpdate(240,241))
        let stuck = [DeskDriverEntry(build:305,state:.enabled), .init(build:304,state:.removing),
                     .init(build:292,state:.unknown)]
        precondition(DeskDriverStep.resolve(.observed(stuck),target:306,versions:[304,304],incompatible:true) == .previousUpdate(304,305))
        precondition(DeskDriverStep.resolve(.observed(stuck),target:306,versions:[],incompatible:false) == .previousUpdate(304,305))
        precondition(DeskDriverStep.resolve(.observed([stuck[0]]),target:306,versions:[],incompatible:false) == .update)
        precondition(DeskDriverStep.resolve(.observed([.init(build:306,state:.enabled)]),target:306,versions:[],incompatible:false) == .attach)
        precondition(DeskDriverStep.resolve(.unavailable,target:305,versions:[nil,nil],incompatible:false) == .install)
        precondition(DeskDriverStep.resolve(.checking,target:305,versions:[304,304],incompatible:true) == .checking)
        precondition(DeskDriverEntry.parse(Data(pending.utf8))==[.init(build:274,state:.approval)])
        for bad in [other,good+"\n"+good,"",good.replacingOccurrences(of:"probe ",with:"probe.other "),
                    good.replacingOccurrences(of:"/241",with:"/0"),good.replacingOccurrences(of:"/241",with:"/00241"),
                    good.replacingOccurrences(of:"/241",with:"/2147483648"),good.replacingOccurrences(of:"PXIeProbe\t",with:"x\t")] {
            precondition(DeskDriverEntry.parse(Data(bad.utf8))==nil)
        }
        let unknown=good.replacingOccurrences(of:"[activated enabled]",with:"[new system state]")
        precondition(DeskDriverEntry.parse(Data(unknown.utf8))==[.init(build:241,state:.unknown)])
        precondition(DeskDriverEntry.parse(Data([0xff]))==nil)
        let demo=DeskModel()
        demo.devices.automatic=true
        let oldState=F.status([F.bridge(),F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        var feed=F.feed(oldState)
        let calls=DeskBusCounter()
        feed.driverListing={ _=calls.next();return data }
        await demo.refreshDevices(using:feed)
        await demo.driverLookup?.value
        precondition(demo.driverCheck == .observed(listed) && demo.hardware==nil && !demo.devices.state.linked)
        for _ in 0..<3 {await demo.refreshDevices(using:feed)}
        precondition(calls.next()==2 && demo.driverLookup==nil)
        feed.driverListing={ throw SD200Plan.changed }
        await demo.refreshDevices(force:true,using:feed)
        await demo.driverLookup?.value
        precondition(demo.driverCheck == .unavailable && demo.devices.state == .incompatible)
        feed.driverListing={ Thread.sleep(forTimeInterval:0.03);return data }
        await demo.refreshDevices(force:true,using:feed)
        let late=demo.driverLookup
        var current=F.feed(F.status([F.bridge(),F.card(2),F.card(3)]))
        current.driverListing={ _=calls.next();return data }
        await demo.refreshDevices(using:current)
        await late?.value
        precondition(calls.next()==3 && demo.driverCheck == .idle && demo.hardware != nil && demo.driverLookup==nil)
        await demo.refreshDevices(using:feed)
        let stopped=demo.driverLookup
        demo.disconnectDevices()
        await stopped?.value
        precondition(demo.driverCheck == .idle && demo.driverLookup==nil && demo.hardware==nil)
        print("Driver registration: two builds, filtered metadata, stale, disabled, no authorization or idle subprocess")
    }

    static func run() async throws {
        await checkPendingBinding()
        try await checkRegistration()
        checkSegmentPlans()
        try await checkPendingStream()
        try checkPreviewPipe()
        try await checkStreamPlans()
        try await checkPreview()
        checkTriggerAxis()
        typealias F = DeskBusFixture
        let controller = F.bridge(), a = F.card(2), b = F.card(3)
        let status = F.status([b,controller,a])
        let four=DeskModel(streamLibrary:nil)
        let wide=F.status([controller,F.card(2,inputs:4),b])
        await four.refreshDevices(using:F.feed(wide))
        guard let oldWide=four.devices.observation.binding else {throw SD200Plan.changed}
        let base=four.request
        for j in 0...3 {
            precondition(four.selectJack(1,input:j,trigger:false,expected:oldWide))
            precondition(four.devices.current?.channels==4 && four.devices.input==j && !four.devices.trigger)
            precondition(!four.selectJack(1,input:j,trigger:true,expected:oldWide))
            precondition(four.request==base && !four.armed && four.devices.selectedCard==nil)
            precondition(four.hardware==nil && four.devices.groupDraft==nil && !four.canDraftInput("A"))
            precondition(DeskFourInputMode.selected.inputs(focused:j)==[j])
            precondition(DeskFourInputMode.pair.inputs(focused:j)==[0,2])
            precondition(DeskFourInputMode.all.inputs(focused:j)==[0,1,2,3])
        }
        // The controller card and module title are navigation, including
        // on a four-input inventory. A driver replacement retires both.
        precondition(four.showModule(0,binding:oldWide,endpoint:wide.controllers![0]))
        precondition(four.showModule(1,binding:oldWide,endpoint:wide.cards[0]))
        precondition(four.devices.input==3 && four.devices.current?.channels==4)
        precondition(DeskFourInputMode.pair.maximumHz==2_500_000_000)
        precondition(DeskFourInputMode.all.maximumHz==1_250_000_000)
        for invalid in [-1,4,Int.max] {
            precondition(DeskFourInputMode.all.inputs(focused:invalid).isEmpty)
            precondition(!four.selectJack(1,input:invalid,trigger:false))
        }
        precondition(!four.selectJack(0,input:0,trigger:false) && four.devices.input==3)
        await four.refreshDevices(using:F.feed(status))
        precondition(four.devices.input==0 && !four.devices.trigger && four.hardware==status)
        precondition(!four.showModule(1,binding:oldWide,endpoint:wide.cards[0]))
        precondition(!four.showModule(1,binding:four.devices.observation.binding,endpoint:wide.cards[0]))
        precondition(four.showModule(1,binding:four.devices.observation.binding,endpoint:status.cards[0]))
        precondition(four.devices.input==0)
        precondition(!four.selectJack(1,input:1,trigger:false,expected:oldWide))
        precondition(!four.selectJack(1,input:3,trigger:false) && !four.selectJack(1,input:1,trigger:true))
        precondition(four.selectJack(1,input:0,trigger:true) && four.devices.trigger)
        print("4-CH inventory · CH0 to CH3, CH0+2 pair, rate ceilings, stale button rejected on 2-CH replacement")
        let proof = F.proof(status)
        precondition(DeskDiscovery.eligible(status) == nil && proof.matches(status))
        let conditions: [([Endpoint],DeskDeviceState)] = [
            ([],.empty), ([controller],.controller), ([a,b],.missingController),
            ([controller,a],.single), ([controller,F.card(2,inputs:4),b],.unsupported),
            ([controller,a,b,F.card(5)],.ambiguous), ([controller,a,a],.ambiguous),
            ([controller,a,F.card(3,bus:7)],.ambiguous),
            ([controller,F.card(2,active:false),b],.noService),
            ([controller,a,F.card(3,service:102)],.noService),
            ([controller,a,F.card(3,fields:["ProbeVersion":240])],.incompatible),
            ([controller,a,F.card(3,fields:["IDStatus":2])],.changed),
            ([controller,a,F.card(3,fields:["ChassisPort":2])],.changed),
            ([controller,a,F.card(3,fields:["PCICommand":4])],.fault),
            ([controller,a,F.card(3,fields:["MapFailure":1])],.fault)
        ]
        for (inventory,reason) in conditions {
            let sample = F.status(inventory)
            let feed = DeskDiscovery(inventory:{ sample }, stamp:{ [40] },
                                     check:{ fatalError("host not expected") }, connect:{ fatalError("unexpected open") })
            let reading = feed.read(previous:nil,force:true)
            precondition(reading.state == reason && reading.trusted == nil && !proof.matches(sample),"\(reading.state) vs \(reason)")
        }
        let swapped = F.status([controller,F.card(2,service:202),b])
        let moved = F.status([controller,F.card(2,entry:22),b])
        for wrong in [swapped,moved] {
            let stale = F.feed(wrong,link:proof).read(previous:nil,force:false)
            precondition(stale.state == .accessDenied && stale.trusted == nil)
            precondition(F.feed(wrong).read(previous:nil,force:false).trusted == wrong)
        }
        let before = DeskBusCounter()
        let changed = DeskDiscovery(inventory:{ before.next() == 1 ? status : swapped },
                                    stamp:{ [40] },check:{},connect:{ proof })
        precondition(changed.read(previous:nil,force:false).state == .interrupted)
        let missing = DeskDiscovery(inventory:{ status },stamp:{ [] },check:{ fatalError() },connect:{ fatalError() })
        let bad = DeskDiscovery(inventory:{ status },stamp:{ [40] },
                                check:{ throw SD200Plan.changed },connect:{ fatalError() })
        precondition(missing.read(previous:nil,force:false).state == .hostMissing)
        precondition(bad.read(previous:nil,force:false).state == .hostInvalid)
        let counter = DeskBusCounter()
        let denied = DeskDiscovery(inventory:{ status }, stamp:{ [40] }, check:{},
                                   connect:{ _ = counter.next(); throw SD200Plan.changed })
        let refused = denied.read(previous:nil,force:false)
        precondition(denied.read(previous:refused,force:false).state == .accessDenied && counter.next() == 2)
        // Simulated IOKit terminations while the previous inventory is still
        // visible. Removing a DEXT alone is enough to retire the binding.
        let old=DeskBinding(status,host:[40])
        let known:Set<UInt64>=[12,13,14,99,102,103]
        precondition(old.removedMembers([0,1,2,3,40,44]).isEmpty)
        precondition(old.removedMembers(known.union([0,40,201]))==known)
        let hotplug = DeskModel(discovery:F.feed(swapped))
        let watch=UUID()
        await hotplug.refreshDevices(using:F.feed(status))
        hotplug.watchToken=watch
        hotplug.sdDisconnected=true
        hotplug.confirmSingle=true
        hotplug.devices.pathB.term0=true
        hotplug.devices.edgeA.load0=true
        hotplug.inventoryChanged(removed:known,watch:UUID())
        precondition(hotplug.deviceDebounce==nil)
        hotplug.inventoryChanged(removed:[201,202],watch:watch)
        precondition(hotplug.hardware==status && hotplug.sdDisconnected && hotplug.confirmSingle)
        precondition(hotplug.devices.pathB.term0 && hotplug.devices.edgeA.load0)
        hotplug.inventoryChanged(removed:[102,201,202],watch:watch)
        precondition(hotplug.retiredDeviceEntries==[102] && hotplug.hardware==nil)
        precondition(hotplug.devices.state == .verifying && hotplug.waitingForDevice)
        precondition(!hotplug.sdDisconnected && !hotplug.confirmSingle && !hotplug.canReadCache)
        precondition(!hotplug.devices.pathB.term0 && !hotplug.devices.edgeA.load0)
        hotplug.deviceDebounce?.cancel()
        hotplug.scan(single:true)
        precondition(!hotplug.busy)
        let staleFeed=DeskDiscovery(inventory:{status},stamp:{[40]},
                                    check:{fatalError("retired host")},connect:{fatalError("retired service")})
        for id in known {
            precondition(staleFeed.read(previous:nil,force:true,retired:[id]).state == .interrupted)
            precondition(staleFeed.read(previous:nil,force:false,automatic:false,retired:[id]).state == .paused)
        }
        await hotplug.refreshDevices(force:true,using:staleFeed)
        precondition(hotplug.devices.state == .interrupted && hotplug.hardware==nil)
        precondition(hotplug.retiredDeviceEntries==[102])
        hotplug.inventoryChanged(removed:[],watch:watch)
        await hotplug.deviceDebounce?.value
        precondition(hotplug.hardware==swapped && hotplug.retiredDeviceEntries.isEmpty)
        precondition(hotplug.devices.state == .cold && !hotplug.sdDisconnected)
        hotplug.devices.automatic=false
        hotplug.inventoryChanged(removed:[202],watch:watch)
        hotplug.deviceDebounce?.cancel()
        await hotplug.refreshDevices(using:F.feed(status))
        precondition(hotplug.devices.state == .paused && hotplug.hardware==nil)
        // Waking and foreground activation arrive in either order. A wave of
        // notifications must renew a successful handshake exactly once.
        let wakes = DeskBusCounter()
        let bus = DeskDiscovery(inventory:{status},stamp:{[40]},check:{},connect:{ _ = wakes.next(); return proof })
        let waking = DeskModel(discovery:bus)
        waking.watchToken = UUID() // No IOKit observers in the offline suite.
        await waking.refreshDevices()
        waking.sdDisconnected = true
        waking.confirmSingle = true
        waking.focusDevice(2,input:1)
        waking.devices.pair.shared=true
        waking.devices.segmentsAB.holdoff = .us2500
        waking.devices.edgeB.load0=true
        waking.devices.pathA.second=2
        waking.devices.pathB.term0=true
        waking.suspendDevices()
        precondition(waking.devices.pathA==SD200PathDraft() && waking.devices.pathB==SD200PathDraft())
        precondition(waking.devices.state == .verifying && waking.waitingForDevice && waking.hardware==nil)
        precondition(!waking.canReadCache && !waking.sdDisconnected && !waking.confirmSingle)
        precondition(!waking.devices.pair.shared && !waking.devices.edgeB.load0 && waking.devices.segmentsAB.holdoff == .off)
        await waking.refreshDevices(force:true,using:.init(inventory:{preconditionFailure("Read during sleep")},
            stamp:{[]},check:{},connect:{throw SD200Plan.changed}))
        waking.scheduleInventory()
        precondition(waking.deviceDebounce==nil && waking.deviceRead==nil)
        waking.scheduleInventory(woke:true)
        precondition(waking.devices.state == .verifying && waking.hardware==nil)
        waking.scan(single:true)
        precondition(!waking.busy)
        for _ in 0..<8 { waking.scheduleInventory() }
        await waking.deviceDebounce?.value
        precondition(!waking.sdDisconnected && !waking.confirmSingle && !waking.verifyAfterWake)
        precondition(wakes.next() == 3 && waking.hardware == status && waking.devices.selectedCard == "B")
        precondition(waking.devices.input == 1 && waking.deviceRead == nil)
        // A manual connection is pinned to its service even after sleep.
        waking.devices.automatic = false
        waking.scheduleInventory(woke:true)
        waking.deviceDebounce?.cancel()
        await waking.refreshDevices(using:F.feed(swapped))
        precondition(waking.devices.state == .paused && waking.hardware == nil)
        // A queued "Connect once" may not win over a later disconnect.
        waking.rescanDevices()
        let queued = waking.requestedScan
        waking.disconnectDevices()
        await queued?.value
        precondition(wakes.next() == 4 && waking.devices.state == .paused && waking.hardware == nil)
        precondition(waking.requestedScan == nil && waking.deviceDebounce == nil)
        var package:[String:Any] = ["CFBundleIdentifier":"com.allegro.pxiehost",
            "CFBundleExecutable":"PXIeHost","CFBundleVersion":"241"]
        let diagnostic = DeskHostBuild(package)!
        precondition(diagnostic.number==241 && diagnostic.linkVersion==nil)
        package["CFBundleVersion"]="9000"
        package["SD200NativeDesk"]=true
        package["SD200DeskLinkVersion"]=F.version
        let hostBuild = DeskHostBuild(package)!
        precondition(hostBuild.number==9000 && hostBuild.linkVersion==F.version && !hostBuild.streamPreview)
        package["SD200RAMPreview"]="windows-2"
        precondition(DeskHostBuild(package)?.streamPreview==false)
        package["SD200RAMPreview"]="windows-1"
        precondition(DeskHostBuild(package)?.streamPreview==true && DeskHostBuild(package)?.streamForward==false)
        package["SD200RAMForward"]="frames-1"
        precondition(DeskHostBuild(package)?.streamForward==true)
        package["SD200RAMPreview"]="unknown"
        precondition(DeskHostBuild(package)?.streamForward==false)
        package["SD200RAMPreview"]="windows-1"
        package["SD200RAMForward"]="frames-2"
        precondition(DeskHostBuild(package)?.streamForward==false)
        package["CFBundleIdentifier"]="unknown.app"
        precondition(DeskHostBuild(package)==nil)
        let oldCards = F.status([controller,F.card(2,fields:["ProbeVersion":240]),b])
        var oldDriver = F.feed(oldCards)
        oldDriver.hostBuild = { hostBuild }
        let mismatch = oldDriver.read(previous:nil,force:false)
        precondition(mismatch.installed==hostBuild && mismatch.state == .incompatible && mismatch.trusted==nil)
        var forged = denied
        forged.hostBuild = { hostBuild }
        let invalid = forged.read(previous:nil,force:true)
        precondition(invalid.state == .accessDenied && invalid.trusted==nil)
        precondition(!mismatch.hasNativeWorkspace && !invalid.hasNativeWorkspace)
        var native=F.feed(status)
        native.hostBuild={hostBuild}
        let expected=native.read(previous:nil,force:true)
        precondition(expected.hasNativeWorkspace)
        let url=try native.nativeWorkspace(matching:expected)
        precondition(url.path==DeskHostIdentity.bundle.path && url.isFileURL)
        var rejected=native
        rejected.hostBuild={diagnostic}
        precondition(!rejected.read(previous:nil,force:true).hasNativeWorkspace)
        precondition((try? rejected.nativeWorkspace(matching:expected))==nil)
        rejected=DeskDiscovery(inventory:native.inventory,stamp:{[99]},check:native.check,
                               connect:native.connect,hostBuild:native.hostBuild)
        precondition((try? rejected.nativeWorkspace(matching:expected))==nil)
        rejected=DeskDiscovery(inventory:native.inventory,stamp:native.stamp,check:{throw SD200Plan.changed},
                               connect:native.connect,hostBuild:native.hostBuild)
        precondition((try? rejected.nativeWorkspace(matching:expected))==nil)
        #if !PXIE_NATIVE_DESK
        let opening=DeskModel()
        opening.devices.automatic=true
        await opening.refreshDevices(using:native)
        opening.sdDisconnected=true
        opening.confirmSingle=true
        let activations=DeskBusCounter()
        await opening.openNativeWorkspace(using:native) { target in
            precondition(activations.next()==1 && target==url)
            precondition(opening.busy && !opening.sdDisconnected && !opening.confirmSingle)
        }
        precondition(activations.next()==2 && opening.error==nil && !opening.busy)
        await opening.openNativeWorkspace(using:rejected) {_ in preconditionFailure("Host changed")}
        precondition(opening.error != nil && !opening.busy)
        opening.disconnectDevices()
        await opening.openNativeWorkspace(using:native) {_ in preconditionFailure("Disconnected")}
        #endif
        let prepared = F.status(F.prepared())
        // External preparation on an unchanged service invalidates the old
        // "disconnected" consent and single-shot checkbox as well.
        await waking.refreshDevices(force:true,using:F.feed(status))
        waking.sdDisconnected = true
        waking.confirmSingle = true
        await waking.refreshDevices(using:F.feed(prepared))
        precondition(!waking.sdDisconnected && !waking.confirmSingle && waking.hardware == prepared)
        let warm = F.status(F.prepared(front:true))
        precondition(F.feed(prepared).read(previous:nil,force:false).state == .ready)
        let readyModel = DeskModel()
        await readyModel.refreshDevices(using:F.feed(warm))
        guard let ready = readyModel.hardware, let target = try? SD200Target(ready) else { throw SD200Plan.changed }
        precondition(target.tables == 2 && target.adjusted == 2 && target.frontTests == 2)
        readyModel.request.cache = .pattern
        precondition(!readyModel.canReadCache && ready.cards.allSatisfy(\.earlyCachesClosed))
        let early=DeskModel()
        await early.refreshDevices(using:F.feed(prepared))
        early.request.cache = .pattern
        precondition(early.canReadCache)
        readyModel.request.cache = .dma
        precondition(!readyModel.canReadCache)
        readyModel.request.monitorCache = true
        await readyModel.refreshDevices(using:F.feed(warm))
        precondition(!readyModel.request.monitorCache)
        let nav = DeskModel.ReplayNavigation(sections:[],index:2,count:3)
        precondition(nav.pages && nav.allows(-1) && nav.allows(1) && !nav.allows(0) && !nav.allows(2))
        var request = DeskRequest()
        request.source = .device
        request.cache = .pattern
        let flash = (0..<96).map { $0 / 4 % 11 == $0 % 4 ? 341 : 1023 }
        func frame(_ id:String) throws -> ScopeFrame {
            let report: [String: Any] = [
                "card":"A", "registryID":id, "verified":true, "released":true, "patternMatched":true,
                "comparatorRestored":true, "pciRestored":true, "wordsRead":96, "source":"internalFlash11",
                "sequence":0, "rawWords":flash.map { $0 ^ 512 }, "codes":flash
            ]
            return try ScopeFrame.decodeCache(JSONSerialization.data(withJSONObject:report),card:"A",kind:.pattern)
        }
        let session = early.devices.observation
        for origin in [session,readyModel.devices.observation] {
            do {
                _=try origin.readCache(request,using:F.feed(warm)) { _ in
                    preconditionFailure("requested early diagnostics after ADC trim")
                }
                preconditionFailure("early diagnostics offered after ADC trim")
            } catch {}
        }
        let stepped=DeskBusCounter()
        let closing=DeskDiscovery(inventory:{stepped.next()==1 ? prepared:warm},stamp:{[40]},
                                   check:{},connect:{fatalError("unexpected handshake")})
        do {
            _=try session.readCache(request,using:closing) { _ in try frame("0xc") }
            preconditionFailure("accepted diagnostic after ADC trim on same binding")
        } catch {}
        let valid = try session.readCache(request,using:F.feed(prepared)) { _ in try frame("0xc") }
        precondition(valid.metadata.details["registryID"] == "0xc")
        do {
            _ = try session.readCache(request,using:F.feed(prepared)) { _ in try frame("0xd") }
            preconditionFailure("wrong cached card")
        } catch {}
        let count = DeskBusCounter()
        let exchange = DeskDiscovery(inventory:{ count.next() == 1 ? prepared : swapped },stamp:{ [40] },
                                     check:{},connect:{ fatalError("passive read attempted a handshake") })
        do {
            _ = try session.readCache(request,using:exchange) { _ in try frame("0xc") }
            preconditionFailure("rebind during cache read")
        } catch {}
        precondition(InstrumentStatus.Memory(bankMiB:[1024,1024],declaredBytes:2_147_483_648,hardwareVersion:257).capacityMiB == 2048)
        precondition(InstrumentStatus.Memory(bankMiB:[1024,0],declaredBytes:2_147_483_648,hardwareVersion:257).capacityMiB == nil)
        readyModel.focusDevice(1,input:1)
        precondition(readyModel.canConfigureEdge("A",target:target))
        readyModel.chooseEdge("A",target:target)
        precondition(readyModel.devices.edgeA == .init(input:1,rising:true) && readyModel.devices.preferred == .hardware)
        precondition(!readyModel.sdDisconnected && !readyModel.busy && !readyModel.running)
        let one=SD200Operations([.input("A")],preferred:.hardware)
        let both=SD200Operations([.input("A"),.input("B")],preferred:.hardware)
        let joint=SD200Operations([.jointInput],preferred:.sharedInput)
        precondition(one.onlyCard=="A" && both.onlyCard==nil && joint.onlyCard==nil)
        precondition(SD200Operations([.depth("B2")],preferred:.readout).onlyCard=="B")
        precondition(SD200Action.prepare.singleCard==nil && SD200Action.duo.singleCard==nil)
        readyModel.focusDevice(2,input:1)
        readyModel.focusOperation(joint)
        readyModel.focusOperation(both)
        precondition(readyModel.devices.selectedCard=="B")
        readyModel.focusOperation(one)
        precondition(readyModel.devices.selectedCard=="A" && readyModel.devices.input==1)
        precondition(!readyModel.armed && !readyModel.sdDisconnected && readyModel.sdTransfer==nil)
        let previous=readyModel.devices.observation.binding
        let edgeBefore=readyModel.devices.edgeA
        guard let module=readyModel.hardware else {throw SD200Plan.changed}
        for (i,row) in module.cards.enumerated() {
            let inlet=i==0 ? 1:0
            readyModel.focusDevice(1+i,input:inlet)
            readyModel.focusDevice(1+i,trigger:true)
            precondition(readyModel.showModule(0,binding:previous,endpoint:module.controllers![0]))
            precondition(readyModel.showModule(1+i,binding:previous,endpoint:row))
            precondition(!readyModel.devices.trigger && readyModel.devices.input==inlet)
        }
        precondition(readyModel.showModule(1,binding:previous,endpoint:module.cards[0]))
        precondition(readyModel.devices.input==1 && readyModel.devices.edgeA==edgeBefore)
        precondition(!readyModel.showModule(2,binding:nil,endpoint:module.cards[1]))
        precondition(!readyModel.showModule(2,binding:previous,endpoint:module.cards[0]))
        precondition(!readyModel.showModule(99,binding:previous,endpoint:module.cards[0]))
        precondition(!readyModel.armed && !readyModel.sdDisconnected && readyModel.sdTransfer==nil)
        print("Module focus: per-card channel restored across TRIG and bridge, no stale 4-CH, port or binding")
        let launch=DeskTransfer(SD200Plan(target:target,action:.duo))
        precondition(launch.action == .duo && !launch.label.isEmpty && launch.preparationStep==nil)
        precondition(launch.timing == .independent)
        precondition(DeskTransfer(SD200Plan(target:target,action:.duo,duoSeconds:20,duoStart:true)).timing == .sharedStart)
        precondition(DeskTransfer(SD200Plan(target:target,action:.jointInput)).timing == .sharedReference)
        precondition(DeskTransfer(SD200Plan(target:target,action:.manual("A"))).timing == nil)
        readyModel.sdDisconnected = true
        readyModel.devices.edgeA.load0 = true
        readyModel.devices.edgeB.ac1 = true
        readyModel.devices.edgeB.offset1 = -3
        readyModel.sdDisconnected = false
        precondition(!readyModel.devices.edgeA.load0 && !readyModel.devices.edgeB.ac1 &&
                     readyModel.devices.edgeB.offset1 == 0)
        readyModel.devices.edgeA.load1 = true
        readyModel.devices.preferred = .single
        precondition(!readyModel.devices.edgeA.load1)
        readyModel.focusDevice(1,trigger:true)
        readyModel.chooseEdge("A",target:target)
        precondition(readyModel.devices.preferred == .single)
        let model = DeskModel()
        model.beginDeviceWorkspace(live:true)
        precondition(model.devices.displaying && model.request.source == .device)
        await model.refreshDevices(using:F.feed(F.status([])))
        precondition(model.devices.displaying && model.devices.followStartup && !model.showingLive)
        let seen = DeskBusCounter()
        let online = DeskDiscovery(inventory:{ status },stamp:{ [40] },check:{},
                                   connect:{ _ = seen.next(); return proof })
        let page = model.page.id
        for _ in 0..<4 { await model.refreshDevices(using:online) }
        precondition(model.showingLive && model.liveCard=="AB" && model.liveActive==nil)
        model.showingLive=false
        await model.refreshDevices(using:online)
        precondition(!model.showingLive)
        precondition(!model.devices.followStartup && model.liveSetup != nil && model.liveTarget == nil)
        precondition(seen.next() == 2 && model.devices.state == .cold && model.hardware == status)
        precondition(model.request.source == .device && model.devices.displaying && model.page.id == page)
        precondition(!model.sdDisconnected && !model.confirmSingle && !model.running && !model.busy)
        model.focusDevice(2,input:1)
        precondition(model.request.card == "B" && model.devices.input == 1)
        model.focusDevice(0)
        precondition(model.devices.selectedCard == nil && model.request.card == "B")
        model.focusDevice(2,trigger:true)
        precondition(model.devices.trigger && model.devices.selectedCard == "B")
        model.devices.a.rangeMV = 2000
        model.sdDisconnected = true
        model.confirmSingle = true
        model.request.monitorCache = true
        await model.refreshDevices(using:F.feed(swapped))
        precondition(model.hardware == swapped && !model.confirmSingle && !model.sdDisconnected)
        precondition(!model.request.monitorCache && model.devices.a.rangeMV == 1000)
        await model.refreshDevices(using:F.feed(F.status([])))
        precondition(model.hardware == nil && model.devices.state == .empty && model.page.id == page)
        model.selectSource(.simulation)
        await model.refreshDevices(using:online)
        precondition(model.request.source == .simulation && !model.devices.displaying && model.hardware == status)
        model.selectSource(.file)
        await model.refreshDevices(using:F.feed(moved))
        precondition(model.request.source == .file && model.page.id == page && !model.devices.displaying)
        model.request.file = URL(fileURLWithPath:"/not-opened/trace.csv")
        model.request.record = 7
        model.request.offset = 234
        model.capture.mode = .peak
        model.inspector = 2
        model.armed = true
        let playback = model.request
        model.showDevices()
        model.focusDevice(2,input:1)
        model.returnFromDevices()
        precondition(!model.devices.displaying && model.request == playback && model.page.id == page)
        precondition(model.armed && model.capture.mode == .peak && model.inspector == 2)
        let suite = "ScopeDesk.DeviceTests." + UUID().uuidString
        let store = UserDefaults(suiteName:suite)!
        defer { store.removePersistentDomain(forName:suite) }
        try await checkGuidedSetup()
        try checkBandwidthGuide()
        try await checkFrontGrid()
        try await checkReconnectDraft()
        try await checkPresets(store,online:online)
        // Recordings also present as .device. Preserve the playback card,
        // inspector and lane selection without reviving an invalid monitor.
        model.request.source = .device
        model.request.card = "B"
        model.request.monitorCache = true
        model.request.raw = true
        model.inspector = 3
        model.showDevices()
        model.focusDevice(1,input:0)
        await model.refreshDevices(using:F.feed(swapped))
        model.returnFromDevices()
        precondition(model.request.card=="B" && model.request.raw && model.inspector==3)
        precondition(!model.devices.displaying && !model.request.monitorCache && !model.armed)
        model.setAutomatic(false,preferences:store)
        await model.refreshDevices(using:online)
        precondition(model.hardware == nil && model.devices.state == .paused && !store.bool(forKey:DeskModel.autoConnectKey))
        await model.refreshDevices(force:true,using:online)
        precondition(model.hardware == status && !model.devices.automatic)
        await model.refreshDevices(using:F.feed(swapped))
        precondition(model.hardware == nil && model.devices.state == .paused)
        let delayed = DeskDiscovery(inventory:{ Thread.sleep(forTimeInterval:0.03); return status },
                                    stamp:{ [40] }, check:{}, connect:{ proof })
        let pending = Task { await model.refreshDevices(force:true,using:delayed) }
        while !model.devices.scanning { await Task.yield() }
        model.disconnectDevices()
        await pending.value
        precondition(model.devices.state == .paused && !model.devices.scanning && model.hardware == nil)
        print("ScopeDesk discovery: topology, access, cold pair, rebind, stale replies, pause and source preservation passed")
    }
}
