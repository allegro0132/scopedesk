import AppKit
import SwiftUI

/// No hardware or driver. Each receiver blocks until its own stop. Failed
/// runs deliberately produce no archive so the editor must isolate errors.
private final class TestGroupRunner:FleetPreview,@unchecked Sendable {
    let plan:FleetPlan
    let memories=[FleetBinding:RollingMemory]()
    let fractions=[FleetBinding:Double]()
    let failures=[FleetBinding:String]()
    private let gate=NSCondition()
    private var done=Set<FleetBinding>()
    private var began=false
    init(_ plan:FleetPlan) {self.plan=plan}
    var entered:Bool {gate.withLock {began}}
    var finished:Set<FleetBinding> {gate.withLock {done}}
    func acquire() throws -> FleetArchive {
        gate.lock()
        defer {gate.unlock()}
        began=true
        let limit=Date().addingTimeInterval(15)
        while done.count<plan.members.count {
            precondition(gate.wait(until:limit),"Missing stop at \(plan.name)")
        }
        throw ScopeError("Controlled stop \(plan.name)")
    }
    func stop(_ member:FleetBinding?) {
        gate.withLock {
            if let member,plan.timing == .independent {done.insert(member)}
            else {done=Set(plan.members.map(\.id))}
            gate.broadcast()
        }
    }
}

/// A virtual registry and dependency-injected scanner. Never start the
/// application watcher, the real scanner or a hardware operation here.
@main @MainActor
enum FleetDesktopTests {
    typealias F=DeskBusFixture
    static func device(_ port:Int,cold:Bool=false,service:UInt64?=nil,
                       fields:[String:Int]=[:]) -> Endpoint {
        var p=cold ? [:]:F.prepared(front:true)[1].probe
        if !cold {
            let ready:[String:Int]=[
                "FPGAProbe":2,"FPGASignature":0x4f68696f,"TopazStage":8,"TopazFailure":0,
                "TopazRestored":1,"TopazWords":1481666,"TopazDrains":185209,"TopazDoneStatus":32,
                "TopazSignature":0x4f68696f,"Info14":0,"Info18":0,"SurveyFailure":0,"TableFailure":0,
                "SurveyRestored":1,"TableNodes":2,"TableReads":148,"TableRevision":1,"TableCRC":0x625f,
                "HardwareWord":1,"OldestHW":0,"BankTypes":0x1212,"Bank0MiB":1024,"Bank1MiB":1024,
                "ADCStatus":0x10805,"ClockStatus":0x800004c0,"PLLStatus":13,"FPGAOptions":0x728,
                "StartStage":14,"StartFailure":0,"StartRestored":1,"StartWrites":76,"StartFrames":27,
                "StartFirst":4,"StartSecond":0,"StartControl":0x10df,"StartRouting":0x10211,
                "StartMemory":0xd3,"StartADC":0x8e0,"StartClock":0x80000440,"StartPLL":0,
                "AlignStage":22,"AlignFailure":0,"AlignRestored":1,"AlignFrames":9,"AlignCycles":100,
                "AlignWrites":227,"AlignFirst":0,"AlignSecond":0,"AlignClock":0x80000440,"AlignPLL":0,
                "AlignMemory":0xd3
            ]
            p.merge(ready) {_,v in v}
        }
        let bus=port+30
        p["ChassisPort"]=port
        p["BDF"]=bus<<8
        p["FleetProtocol"]=1
        p["FleetSlots"]=8
        p["UpgradeProtocol"]=1
        p.merge(fields) {_,v in v}
        return F.card(port,entry:UInt64(300+port),service:service,bus:bus,fields:p)
    }
    static func requireFailure<T>(file:StaticString=#fileID,line:UInt=#line,_ action:()throws->T) {
        do {_=try action();fatalError("Unexpected device eligibility",file:file,line:line)} catch {}
    }

    static func awaitState(file:StaticString=#fileID,line:UInt=#line,_ predicate:()->Bool) async throws {
        for _ in 0..<500 {
            if predicate() {return}
            try await Task.sleep(nanoseconds:10_000_000)
        }
        fatalError("Group editor did not settle",file:file,line:line)
    }

    // Archive replay validates and decodes every sample. The unoptimized
    // test build can take longer than a normal UI state change. Bound each
    // import independently and require a newly selected, saved entry.
    static func openFixture(_ path:String,in controller:DeskFleetConsole) async throws {
        let archive=URL(fileURLWithPath:path).standardizedFileURL
        let before=controller.records.count,unsaved=controller.unsaved
        let began=ProcessInfo.processInfo.systemUptime
        precondition(!controller.opening)
        controller.open(archive)
        while controller.opening {
            guard ProcessInfo.processInfo.systemUptime-began<90 else {
                throw ScopeError("Timed out reading "+archive.lastPathComponent)
            }
            try await Task.sleep(nanoseconds:10_000_000)
        }
        guard let item=controller.recording,item.saved==archive,
              item.id==controller.records.last?.id,controller.records.count==before+1,
              controller.unsaved==unsaved else {
            throw ScopeError("Failed to open "+archive.lastPathComponent+" · "+(controller.message ?? "unexpected selection"))
        }
        print("Replay",archive.lastPathComponent,item.sizeMiB,"MiB",
              String(format:"%.2f s",ProcessInfo.processInfo.systemUptime-began))
    }

    static func concurrent(_ rows:[FleetDevice]) async throws {
        let ids=rows.prefix(3).map(\.id)
        let manager=FleetCoordinator()
        let replacement=Chassis([F.bridge(),device(ids[0].port,service:9900)]).fleetDevices()[0]
        let refreshed=[replacement]+Array(rows.dropFirst())
        let editor=DeskFleetConsole(inventory:{_ in
            let last=manager.reconcile(rows)
            return last[0].state == .unavailable ? manager.reconcile(refreshed):last
        },prepare:{TestGroupRunner($0)})
        await editor.refresh()
        editor.edit {plan in
            plan.members=ids.prefix(2).map {FleetPlan.Member(id:$0)}
            plan.name="North"
        }
        editor.change(ids[0],rate:.mb4)
        editor.change(ids[1],rate:.mb200)
        let north=editor.selected
        editor.start()
        editor.remove()
        editor.toggle(ids[2])
        precondition(editor.selected==north && editor.reserved==Set(ids.prefix(2)))
        editor.create()
        editor.toggle(ids[0])
        precondition(editor.reason(editor.selected) != nil)
        editor.start()
        precondition(!editor.inUse(editor.selected.id))
        editor.selectAvailable()
        editor.toggle(rows[4].id)
        editor.edit {$0.name="South";$0.buffer = .init(segments:4,analog:false)}
        let south=editor.selected
        precondition(south.members.map(\.id)==[ids[2]] && editor.reason(south)==nil)
        editor.start()
        try await awaitState {editor.running.count==2 && editor.running.values.allSatisfy {
            ($0 as? TestGroupRunner)?.entered==true
        }}
        precondition(editor.reserved==Set(ids) && editor.usingHardware && editor.busy)
        let load=editor.usage(measure:true)
        precondition(load.owners[ids[0]]==north && load.owners[ids[2]]==south && load.trigger==nil)
        precondition(load.ramBytes==north.reservedBytes+south.reservedBytes && load.measuredMBps==nil)
        precondition(abs(load.nominalMBps-204)<0.0001)
        editor.disconnected([987654321],coordinator:manager)
        precondition(editor.reserved==Set(ids))
        editor.disconnected([ids[0].serviceID],coordinator:manager)
        precondition(editor.rows[0].state == .unavailable && editor.rows[1].state == .ready)
        precondition(editor.reserved==Set(ids.dropFirst()))
        let remaining=editor.usage()
        precondition(remaining.owners[ids[0]]==nil && remaining.nominalMBps==200 && remaining.ramBytes==load.ramBytes)
        editor.stop(north.id)
        try await awaitState {!editor.inUse(north.id)}
        precondition(editor.inUse(south.id) && editor.reserved==[ids[2]])
        precondition(editor.selected==south && editor.groupIssues[north.id] != nil && editor.notice==nil)
        editor.select(north.id)
        precondition(editor.notice?.contains("North")==true)
        editor.dismissNotice()
        precondition(editor.notice==nil)
        try await awaitState {editor.rows[0].id==replacement.id}
        precondition(editor.reason(editor.selected) != nil)
        editor.toggle(replacement.id)
        precondition(editor.selected.members.map(\.id)==[replacement.id,ids[1]])
        precondition(editor.selected.members.map(\.rate)==[.mb4,.mb200])
        // A new run on slots 0 and 7 must not block, steal or stop slot 9.
        editor.edit {$0.timing = .sharedStart;$0.source=ids[1]}
        editor.start()
        try await awaitState {(editor.running[north.id] as? TestGroupRunner)?.entered==true}
        editor.disconnected([ids[0].serviceID],coordinator:manager)
        precondition(editor.reserved.contains(replacement.id))
        precondition(editor.usage().trigger==ids[1])
        editor.disconnected([replacement.id.registryID],coordinator:manager)
        try await awaitState {!editor.inUse(north.id)}
        precondition(editor.reserved==[ids[2]] && editor.inUse(south.id))
        editor.stopAll()
        try await awaitState {!editor.busy}
        precondition(editor.records.isEmpty && editor.reserved.isEmpty)

        // Cancellation during allocation must never enter the acquisition.
        let plan=FleetPlan(id:UUID(),name:"Early stop",members:[.init(id:ids[0])])
        let runner=TestGroupRunner(plan)
        let waiting=DeskFleetConsole(inventory:{_ in rows},prepare:{_ in runner})
        await waiting.refresh()
        waiting.edit {$0=plan}
        waiting.start()
        precondition(waiting.inUse(plan.id))
        waiting.stopAll()
        try await awaitState {!waiting.busy}
        precondition(!runner.entered && waiting.groupIssues.isEmpty && waiting.reserved.isEmpty)
        print("Desktop concurrency: two groups, mixed rates, finite capture, per-card stop, fault notice and early cancellation passed")
    }

    static func lockChecks(_ ids:[FleetBinding],competitor:URL?=nil) throws {
        let fm=FileManager.default
        let folder=competitor ?? fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("group-"+UUID().uuidString,isDirectory:true)
        defer {if competitor==nil {try? fm.removeItem(at:folder)}}
        func hold(_ indexes:[Int],_ shared:Bool=false)throws->FleetReservation {
            try FleetReservation(indexes.map {ids[$0]},shared:shared,directory:folder)
        }
        let paired=FleetLegacyAccess {try FleetReservation([],shared:false,directory:folder,legacy:true)}
        if competitor != nil {
            requireFailure {try hold([1])}
            requireFailure {try hold([0,4],true)}
            paired.scope {requireFailure {try paired.reserve()}}
            _=try hold([0])
            return
        }
        requireFailure {try paired.reserve()}
        requireFailure {try hold([1,1])}
        requireFailure {try hold([0],true)}
        try withExtendedLifetime(hold([1,2],true)) {
            requireFailure {try hold([1])}
            // Failure after taking slot zero must release it immediately.
            requireFailure {try hold([0,1])}
            requireFailure {try hold([0,4],true)}
            _=try hold([0])
            paired.scope {requireFailure {try paired.reserve()}}
            let child=Process()
            child.executableURL=Bundle.main.executableURL
            child.arguments=["--competing-lock",folder.path]
            try child.run()
            child.waitUntilExit()
            precondition(child.terminationStatus==0)
        }
        try paired.scope {
            // Inspection does not take the interprocess gate.
            _=try hold([1])
            try paired.reserve()
            try paired.scope {try paired.reserve()}
            requireFailure {try hold([0])}
        }
        _=try hold([0,1,2],true)
        let lockFile=folder.appendingPathComponent("slot-\(ids[0].switchID)-\(ids[0].port)")
        try fm.removeItem(at:lockFile)
        try fm.createSymbolicLink(at:lockFile,withDestinationURL:folder.appendingPathComponent("paired-access"))
        requireFailure {try hold([0])}
        _=try hold([1])
        print("Group locks: peer process, stale requests, partial acquisition, legacy and symlink checks passed")
    }

    /// Same stages for all paged multi-record lengths.
    static func recordStages(_ arm:LiveRefSettings)->[(String,RecordRing.Progress)] {
        let steps:[(String,RecordRing.Progress)]=[("filling",.filling(0.25)),("waiting",.waiting),
            ("recording",.recording(0.25)),("reading",.reading(0.375)),("checking",.checking(1))]
        precondition(steps.map(\.1.stage)==[.filling,.waiting,.recording,.reading,.checking])
        for (step,ticks) in [(steps[0].1,arm.leadTicks),(steps[2].1,arm.trailTicks)] {
            let duration=Double(ticks)*6.4e-9
            precondition(duration>0.25 && step.fraction(arm)==0.25/duration)
            let left=duration-0.25
            precondition(step.remaining(arm)==String(format:left<10 ? "%.1f s":"%.0f s",left))
        }
        precondition(steps[1].1.fraction(arm)==nil && steps[1].1.remaining(arm).isEmpty)
        precondition(steps[3].1.fraction(arm)==0.375 && steps[3].1.remaining(arm)=="37%" && steps[4].1.remaining(arm)=="100%")
        precondition(RecordRing.Progress.reading(1.5).fraction(arm)==1 && RecordRing.Progress.checking(-1).fraction(arm)==0)
        return steps
    }
    /// Every stage in the space the inspector and the canvas row leave it.
    static func renderStages(_ folder:URL,_ arm:LiveRefSettings) async throws {
        let steps=recordStages(arm)
        let view=VStack(alignment:.leading,spacing:10) {
            ForEach(steps,id:\.0) {name,step in
                HStack(spacing:24) {
                    DeskRecordProgress(step:step,settings:arm).frame(width:260)
                    ForEach([420.0,250,120],id:\.self) {width in
                        DeskRecordProgress(step:step,settings:arm,compact:true).frame(width:width,alignment:.trailing)
                            .background(DeskColor.well)
                    }
                }
            }
            DeskRecordProgress(step:.waiting,settings:arm,stopping:true).frame(width:260)
        }.font(.system(size:12)).padding(20).background(DeskColor.background)
            .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink).tint(DeskColor.accent)
        let host=NSHostingView(rootView:view)
        host.frame=NSRect(origin:.zero,size:host.fittingSize)
        let window=NSWindow(contentRect:host.frame,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        window.contentView=host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds:300_000_000)
        host.layoutSubtreeIfNeeded()
        let bars=indicators(host)
        precondition(bars.count==steps.count*4+1 && bars.allSatisfy {$0.bounds.width>=42})
        precondition(bars.filter(\.isIndeterminate).count==4+1)
        try save(host,"deep-progress",folder)
        window.contentView=nil
        window.close()
    }
    /// Open the record again below its own waveform. The bar has to show in
    /// the row above the canvas, next to the settings of the record.
    static func progressRow(_ host:NSView,_ receiver:DeskLiveReceiver,_ folder:URL) async throws {
        func bars()->[NSProgressIndicator] {
            host.layoutSubtreeIfNeeded()
            return indicators(host).filter {
                let area=$0.convert($0.bounds,to:host)
                return area.minY>60 && area.maxY<110 && area.maxX<host.bounds.width-300
            }
        }
        precondition(bars().isEmpty)
        receiver.openRecords(URL(fileURLWithPath:ProcessInfo.processInfo.environment["SCOPEDESK_TEST_BUFFER_RECORD"]!))
        var last=0.0,seen=0,saved=false
        while receiver.openingRecords {
            try await Task.sleep(nanoseconds:50_000_000)
            guard let done=receiver.recordProgress?.fraction(receiver.settings) else {continue}
            precondition(done>=last)
            last=done
            guard done>0,let bar=bars().first,!bar.isIndeterminate else {continue}
            precondition(bars().count==1 && bar.bounds.width>=42)
            seen+=1
            if !saved,done>0.4 {
                saved=true
                try save(host,"deep-progress-\(Int(host.bounds.width))",folder)
            }
        }
        try await Task.sleep(nanoseconds:100_000_000)
        precondition(receiver.message==nil && seen>2 && saved && bars().isEmpty)
        print("Deep progress: one bar above the waveform until the record is open, at",Int(host.bounds.width),"pt")
    }
    static func indicators(_ view:NSView)->[NSProgressIndicator] {
        if let bar=view as? NSProgressIndicator {return bar.style == .bar ? [bar]:[]}
        return view.subviews.flatMap(indicators)
    }
    static func save(_ host:NSView,_ name:String,_ folder:URL)throws {
        guard let rep=host.bitmapImageRepForCachingDisplay(in:host.bounds) else {throw SD200Plan.changed}
        host.cacheDisplay(in:host.bounds,to:rep)
        guard let png=rep.representation(using:.png,properties:[:]),png.count>13000 else {throw SD200Plan.changed}
        try png.write(to:folder.appendingPathComponent(name+".png"),options:.withoutOverwriting)
    }
    static func render(_ console:DeskFleetConsole,name:String,size:NSSize,folder:URL) async throws {
        let desk=DeskModel()
        let content:AnyView
        var synced:(DeskLiveReceiver,RollingRate)?
        var replay:DeskLiveReceiver?
        if ["bus","bus-acquire","phase-open","phase-ready"].contains(name) {
            let receiver=DeskLiveReceiver(console.rows[0].id)
            receiver.listenerID=console.rows[1].id
            receiver.input=1
            receiver.rising=false
            receiver.steps=16
            receiver.points=4096
            let plan=try LiveBusPlan(receiver.settings,listener:console.rows[1].id)
            var paired=LiveBusHistory(plan)
            try paired.append(BusMock.pair(plan,1,after:nil),seconds:1)
            receiver.publish(paired)
            try await awaitState {receiver.canExport}
            precondition(receiver.presentation?.listener?.frame.settings.id==console.rows[1].id)
            if name=="bus-acquire" {desk.hardwareCanvas=true;desk.triggerTab=0}
            let details=DeskLiveRefDetails(rx:receiver,console:console,owner:name=="bus-acquire" ? desk:nil,
                                          softwareTrigger:name=="bus-acquire" ? {}:nil)
            content=name.hasPrefix("phase-") ? AnyView(details.hardwarePanel(.clock)):AnyView(details.background(DeskColor.background))
        } else if name.hasPrefix("section-"),let device=console.rows.first {
            let pane=DeskLiveReceiver.Pane(rawValue:String(name.dropFirst(8)))
            let receiver=DeskLiveReceiver(device.id)
            receiver.reflectFront(device)
            if name=="section-trigger" {
                receiver.selectConnector(2)
                receiver.steps=40
                receiver.io.reject = .high
                receiver.dual=true
            }
            if pane == .outputs {
                receiver.selectConnector(5)
                receiver.setEvent(.reference)
            }
            if pane == .clock {receiver.clockSource = .sample}
            let details=DeskLiveRefDetails(rx:receiver,console:console)
            content=pane.map {AnyView(details.hardwarePanel($0))} ?? AnyView(details)
        } else if ["deep-filled","deep-buffer","deep-replay","deep-acquire","deep-rates","acquire","fill","filled"].contains(name) {
            let port=name=="deep-replay" ? Int(ProcessInfo.processInfo.environment["SCOPEDESK_TEST_BUFFER_PORT"] ?? "9")!:9
            let device=console.rows.first(where:{$0.id.port==port})!
            let receiver=DeskLiveReceiver(device.id)
            // As on every refresh of the module list.
            receiver.reflectFront(device)
            precondition(receiver.bufferCapacity==device.recordMemory.slots(16384) && receiver.bufferCapacity==8192)
            desk.hardwareCanvas=true
            if name.hasPrefix("deep-") {receiver.selectPoints(LiveRefSettings.largestRecord)}
            if name=="deep-filled" {
                receiver.selectPoints(1<<18)
                receiver.bufferPolicy = .fill
                let setup=receiver.settings
                var h=LiveRefHistory(capacity:4,policy:.fill)
                for i in 1...4 {
                    let f=RecordWindowTests.frame(setup,i,prior:h.latest)
                    var c=RecordRing.Counters()
                    c.received=i;c.triggers=i;c.arms=1
                    try h.append([f],c,seconds:Double(i))
                }
                receiver.history=h
                receiver.selectRecord(1)
                precondition(receiver.recordIndex==1 && receiver.bufferFull && receiver.windowed)
            }
            if name.hasPrefix("fill") {receiver.bufferPolicy = .fill}
            // The slider, the caption and the marker away from the center.
            if name=="deep-rates" || name=="fill" {
                receiver.adjustAxes(position:name=="fill" ? 125:900)
                precondition(receiver.recordPosition==(name=="fill" ? 125:900))
            }
            if name=="filled" {
                // A square wave with its edge at the trigger, forty times.
                receiver.selectPoints(4096)
                let s=receiver.settings
                let scales=(0...1).map {CenteredLevels.Scale(input:$0,columns:[],offsetDAC:0,mvPerCode:0.5,zeroMV:0)}
                var list=LiveRefHistory(capacity:40,policy:.fill)
                for n in 1...40 {
                    precondition(!list.full)
                    var header=[UInt64](repeating:0,count:s.headerWords)
                    header[14]=list.latest?.reference ?? 0
                    header[15]=UInt64(n)*100_000+1000
                    let words=(0..<s.points/2).flatMap {group in
                        let level=Int16((group/256)%2==0 ? 350+n:-350-n)
                        return [level<<6,level<<6,Int16(n)<<6,Int16(-n)<<6]
                    }
                    let timing=AnalogTiming(digitalStart:UInt64(n)*100_000,reference:UInt64(n)*100_000+1000)
                    try list.append(LiveRefFrame(settings:s,ordinal:n,scales:scales,activeMV:s.levelMV,rearmMV:s.levelMV-25,
                        timing:timing,header:header,bytes:words.withUnsafeBytes {Data($0)},
                        tableSHA256:String(repeating:"0",count:64)),seconds:Double(n))
                }
                receiver.history=list
                precondition(receiver.bufferFull && receiver.status==L("Buffer full"))
                receiver.position=list.frames[7].id
                try await awaitState {receiver.canExport && receiver.preview?.frame.id==list.frames[7].id}
            }
            // The shared rate setting reaches an onboard record, too.
            if !["deep-rates","fill","filled"].contains(name) {desk.selectTriggerRate(nil)}
            if name=="deep-rates" {desk.liveRate = .mb4;synced=(receiver,.mb4)}
            // Changing the trigger mode keeps the tab.
            if name.hasSuffix("acquire") || name=="deep-filled" {desk.triggerTab=0}
            receiver.steps=60
            if name=="deep-replay" {
                let path=ProcessInfo.processInfo.environment["SCOPEDESK_TEST_BUFFER_RECORD"]!
                let original=receiver.settings
                receiver.openRecords(URL(fileURLWithPath:path))
                precondition(receiver.openingRecords && !receiver.running && console.referenceCount==0)
                for _ in 0..<6000 where receiver.openingRecords {try await Task.sleep(nanoseconds:100_000_000)}
                guard !receiver.openingRecords,let capture=receiver.archive else {
                    fatalError(receiver.message ?? "Deep Buffer replay did not finish")
                }
                precondition(receiver.replayingRecords && receiver.settings==original &&
                    capture.receipt.binding.port==port && receiver.history.frames.isEmpty && receiver.showing==nil)
                // Every part of the real record, straight from its file.
                let canvas=DeskModel()
                _=try await canvas.refreshDeep(capture,corrected:false)
                precondition(canvas.retainedSamples==capture.points && canvas.historyTrace?.span==capture.points)
                for start in [0,capture.points,capture.points/2] {
                    var view=canvas.horizontalView
                    view.set(first:start-1000,count:2000)
                    canvas.moveHorizontal(view)
                    let loaded=try await canvas.refreshDeep(capture,corrected:false)
                    guard loaded,let window=canvas.historyTrace,let guide=canvas.liveReferenceGuide else {
                        fatalError("missing part of the onboard record")
                    }
                    let first=capture.points-window.behind-window.span
                    let raw=try capture.frame(first:first/2*2,count:min(2002,capture.points-first/2*2))
                    for (i,name) in canvas.frame.channels.enumerated() {
                        precondition(canvas.frame.values[name]!.elementsEqual(raw.millivolts(i).dropFirst(first%2).prefix(2000)))
                    }
                    precondition(guide.band?.channels==[canvas.frame.channels[capture.arm.settings.input]] &&
                                 guide.rising==capture.arm.settings.rising && guide.band?.activeMV==capture.arm.activeMV)
                    precondition(abs(guide.edge+Double(first)-capture.triggerSample)<1e-6)
                }
                receiver.selectPoints(receiver.points)
                precondition(receiver.preview==nil && receiver.showing==nil && receiver.settings==original)
                receiver.selectPoints(LiveRefSettings.largestRecord)
                replay=receiver
                print("Deep replay: restored original reference, first, middle and last samples, independent Live state and zero hardware leases passed")
            }
            content=AnyView(DeskLiveRefDetails(rx:receiver,console:console,
                owner:desk,softwareTrigger:{}).background(DeskColor.background))
        } else if name=="live-ref" {
            content=AnyView(DeskLiveReference(desk:desk,console:console))
        } else if name=="interleave",case .buffer(let group)=console.recording?.capture {
            let module=group.tracks[2].id
            let source=FleetDeskew.Source.buffer(group,1,module:module)
            let fit=try FleetDeskew(source,inputs:[module:1],toneHz:100e6)
            let page=try fit.aligned([module],page:0)
            desk.inspectModule(group.plan,member:module) {page}
            try await awaitState {!desk.busy}
            precondition(desk.channels==["P7Pair23"] && desk.primary==desk.secondary)
            content=AnyView(DeskFleetPhase(desk:desk,console:console,capture:source,remembered:.constant(fit)))
        } else if ["tone","series"].contains(name),case .buffer(let group)=console.recording?.capture {
            let source=FleetDeskew.Source.buffer(group,1)
            let inputs=Dictionary(uniqueKeysWithValues:source.ids.map {($0,$0==source.plan.source ? 0:1)})
            let profile=try FleetDeskew(source,inputs:inputs,toneHz:100e6)
            precondition(profile.matchesBuffer(source) && !profile.matchesBuffer(.buffer(group,0)))
            let cross=["2","100000000","--all","P7.23","P9.01","P0.23"]
            if name=="series",let series=try FleetInspection.Phase(.buffer(group),arguments:cross).segmentCheck {
                precondition(series.map(\.port)==[9,0,7] && series.allSatisfy(\.consistent))
                content=AnyView(DeskFleetPhaseReport(series:series))
            } else {
                for bad in [["0","1e8","P9.01"],["1","nan","P0.23"],["2","1e8","P0.23","P7.23"],
                            ["2","1e8","P9.01","P9.23"],["2","1e8","P09.01"],["2","1e8","P9.02"],
                            ["2","broadband","P9.01"],["2","1e8","--all"]] {
                    requireFailure {_=try FleetInspection.Phase(.buffer(group),arguments:bad)}
                }
                content=AnyView(DeskFleetPhase(desk:desk,console:console,capture:source,remembered:.constant(profile)))
            }
        } else if name=="buffer-timing",case .buffer(let group)=console.recording?.capture,let clock=group.clock {
            content=AnyView(DeskFleetTimingReport(clock:clock))
        } else if name=="timing",case .live(let group)=console.recording?.capture,let clock=group.clock {
            content=AnyView(DeskFleetTimingReport(clock:clock))
        } else if name=="comparison",case .live(let group)=console.recording?.capture {
            content=AnyView(DeskFleetPhase(desk:desk,console:console,capture:.live(group)))
        } else {
            if name.hasPrefix("scope-module-") {
                desk.scopeGroup.reconcile(console)
                desk.hardwareCanvas=name=="scope-module-hardware"
            }
            content=AnyView(DeskFleetPanel(desk:desk,console:console,pageMode:["scope-library","history","partial","buffer-replay"].contains(name) ? .recordings:.devices))
        }
        func sized(_ size:NSSize)->some View {
            content.frame(width:size.width,height:size.height)
                .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink).tint(DeskColor.accent)
        }
        let bounds=NSRect(origin:.zero,size:size)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        let host=NSHostingView(rootView:sized(size))
        host.frame=bounds
        window.contentView=host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds:300_000_000)
        host.layoutSubtreeIfNeeded()
        if name=="deep-replay" {
            // The view itself has to put the whole record on its canvas.
            func canvas(_ view:NSView)->DeskModel? {
                if let plot=view as? PlotTrackpad.Receiver {return plot.desk}
                return view.subviews.lazy.compactMap(canvas).first
            }
            let began=ProcessInfo.processInfo.systemUptime
            while canvas(host)?.deepOrigin==nil {
                guard ProcessInfo.processInfo.systemUptime-began<20 else {fatalError("The onboard record never reached the canvas")}
                try await Task.sleep(nanoseconds:50_000_000)
                host.layoutSubtreeIfNeeded()
            }
            precondition(canvas(host)?.retainedSamples==DeepBuffer.points)
            print("Deep replay on the canvas after",String(format:"%.2f s",0.3+ProcessInfo.processInfo.systemUptime-began))
            try await Task.sleep(nanoseconds:300_000_000)
            host.layoutSubtreeIfNeeded()
        }
        if let synced {
            let (receiver,rate)=synced
            precondition(receiver.settings.io.divider==rate.divisor && RecordRing.supports(receiver.settings))
        }
        if name.hasPrefix("fill") || name.hasSuffix("acquire") || name.hasPrefix("deep-") {
            func controls(_ view:NSView)->[NSSegmentedControl] {
                (view as? NSSegmentedControl).map {[$0]} ?? view.subviews.flatMap(controls)
            }
            let bar=controls(host).filter { control in
                // A split Record menu also has two segments, with no persistent selection.
                control.segmentCount==2 && control.selectedSegment>=0 && control.convert(control.bounds,to:host).maxY<=60
            }
            guard bar.count==1,let mode=bar.first,mode.selectedSegment==1 else {fatalError("Trigger switch is not in the toolbar")}
            let area=mode.convert(mode.bounds,to:host)
            precondition(area.minX>300 && area.maxX<size.width-100)
        }
        try save(host,name,folder)
        if let replay {
            // The usual window, and the narrowest one.
            for size in [size,NSSize(width:1130,height:735)] {
                host.rootView=sized(size)
                host.setFrameSize(size)
                window.setContentSize(size)
                // The size selected for the next capture is not the one opened.
                if size.width==1130 {replay.selectPoints(DeepBuffer.points/2)}
                try await progressRow(host,replay,folder)
            }
        }
        window.contentView=nil
        window.close()
    }
    // The automatic 1 MΩ front has a separate shared-trigger
    // capability. An older automatic driver may advertise the original
    // bus protocol for its disconnected workflow only.
    static func automaticBusChecks()throws {
        let features=["PassiveLiveProtocol":1,"PassiveTriggerProtocol":1,
            "PassiveBusProtocol":Int(PXIePassiveBusProtocol),"LiveRefProtocol":Int(PXIeLiveRefVersion),
            "LiveRefInFlight":0,"LiveIOProtocol":2,"LiveBusProtocol":Int(PXIeLiveBusProtocol)]
        func module(_ n:Int,_ flags:[String:Int])->Endpoint {
            let fields=device(n,fields:flags).probe.filter {!$0.key.hasPrefix("Analog")}
            return F.card(n,bus:n+30,fields:fields)
        }
        let tx=module(2,features),rx=module(3,features)
        let rows=Chassis([F.bridge(),tx,rx]).fleetDevices()
        precondition(rows.count==2 && rows.allSatisfy {
            $0.state == .ready && $0.passiveTrigger && $0.supportsLiveBus && !$0.supportsLivePhase &&
                !$0.supportsLivePilot && !$0.supportsInternalCal && !$0.supportsPanelOutput
        })
        let arm=LiveRefSettings(id:rows[0].id,input:0,rising:true,steps:60,points:16384,hold:true,batch:true,quarter:2)
        let plan=try LiveBusPlan(arm,listener:rows[1].id)
        precondition(plan.source.matchesFront(tx.probe) && plan.listener.matchesFront(rx.probe))
        for key in ["PassiveBusProtocol","LiveBusProtocol","LiveIOProtocol","LiveRefProtocol","PassiveTriggerProtocol"] {
            var flags=features
            flags[key]=nil
            let old=module(2,flags)
            let row=Chassis([F.bridge(),old]).fleetDevices()[0]
            precondition(!row.supportsLiveBus && !plan.source.matchesFront(old.probe))
        }
        for mode in 0..<5 {
            var bad=plan.source
            switch mode {
            case 0:bad.io.clockOut=true
            case 1:bad.io.divider=25
            case 2:bad.io.bandMHz=175
            case 3:bad.diagnostic=true
            default:bad.io.stepPilot=true
            }
            precondition(!bad.matchesFront(tx.probe))
        }
        print("Automatic Live: shared high-Z inputs, 5 missing features and 5 unsupported routes passed")
    }

    static func main() async throws {
        try await ScopeGroupTests.run()
        if ProcessInfo.processInfo.environment["SCOPEDESK_TEST_GROUP_ONLY"]=="1" {
            if let path=CommandLine.arguments.dropFirst().first {
                _=NSApplication.shared
                try await ScopeGroupTests.render(URL(fileURLWithPath:path))
            }
            return
        }
        try automaticBusChecks()
        let testID=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        try await DeepViewTests.run()
        try await RecordWindowTests.run()
        try sharedBus(testID)
        try await desktopPairLaunch(testID)
        let sharedPanel=try await sharedConsole(testID)
        let command=["live-ref-clock","9","0x1c8","273","1","falling","40","4096","1","pre75","sample","1500000000"]
        let (preset,clockArms)=try LiveRefCLI.settings(command,id:testID)
        precondition(preset.io.clockInput?.hz==1500000000 && preset.hold && !preset.batch &&
                     preset.quarter==3 && preset.correction==nil && clockArms==1)
        for (k,arg) in [(4,"trig"),(4,"pfi1"),(8,"2"),(9,"clk-out"),(10,"pxi10"),
                        (10,"clk10"),(11,"1250000000.0"),(11,"2500000001"),(11,"0")] {
            var invalid=command;invalid[k]=arg
            requireFailure {try LiveRefCLI.settings(invalid,id:testID)}
        }
        var anywhere=command
        anywhere[9]="pre12.5"
        let (placed,_)=try LiveRefCLI.settings(anywhere,id:testID)
        precondition(placed.position==125 && placed.freePosition && placed.visibleBefore==512 && placed.io.clockInput != nil)
        for word in ["pre100.1","pre12.55","pre","pre050"] {
            anywhere[9]=word
            requireFailure {try LiveRefCLI.settings(anywhere,id:testID)}
        }
        for path in 0...2 {
            var word=PXIeLiveRefControl()
            try withUnsafeMutablePointer(to:&word) {ptr in
                let stop=StreamStop()
                if path==0 {stop.request()}
                try stop.attach(ptr)
                requireFailure {try stop.attach(ptr)}
                PXIeLiveRefRenew(ptr,17)
                PXIeLiveRefAcknowledge(ptr,17)
                if path==1 {stop.request()}
                stop.detach()
                if path==2 {stop.request()}
                precondition(stop.requested && (PXIeLiveRefCancelled(ptr) != 0)==(path != 2))
                precondition(PXIeLiveRefConsumed(ptr)==17 && PXIeLiveRefRenewal(ptr)==17)
                if path != 2 {requireFailure {try StreamStop().attach(ptr)}}
            }
        }
        let solo=Chassis([F.bridge(),device(9)])
        let descriptor:[String:Any]=["CFBundleIdentifier":DeskHostIdentity.identifier,
            "CFBundleExecutable":"PXIeHost","CFBundleVersion":"310","SD200NativeDesk":true,
            "SD200DeskLinkVersion":309,"PXIeFleetProtocol":1]
        precondition(deskContract(309) == "v1")
        precondition(deskContract(308) == "ABI 308" && deskContract(310) == "ABI 310")
        let package=DeskHostBuild(descriptor)!
        precondition(package.fleetDriver && package.linkVersion==309 && package.number==310)
        let detached=try DeskDiscovery.decode(Chassis([F.bridge(),F.card(9,bus:30,active:false)]))
        precondition(DeskDiscovery.eligible(detached) == .single)
        precondition(DeskDiscovery.eligible(detached,fleetDriver:true) == .noService)
        let triple=try DeskDiscovery.decode(Chassis([F.bridge()]+[2,8,12].map {F.card($0,bus:20+$0,active:false)}))
        precondition(DeskDiscovery.eligible(triple,fleetDriver:true) == .noService)
        let mixed=try DeskDiscovery.decode(Chassis([F.bridge(),F.card(7,bus:21,active:false),device(9)]))
        precondition(DeskDiscovery.eligible(mixed,fleetDriver:true) == .modules)
        let install=DeskModel()
        install.devices.observation = .init(.noService,triple,installed:package)
        install.driverCheck = .observed([.init(build:309,state:.enabled)])
        precondition(install.driverStep == .update && !install.replacingDriver)
        install.driverCheck = .observed([.init(build:310,state:.enabled)])
        precondition(install.driverStep == .attach)
        install.driverCheck = .observed([.init(build:310,state:.approval)])
        precondition(install.driverStep == .approval)
        install.driverCheck = .observed([.init(build:311,state:.enabled)])
        precondition(install.driverStep == .newerApp)
        install.devices.observation = .init(.modules,mixed,installed:package)
        precondition(install.fleetPreferred && install.driverStep==nil)
        let other=Chassis([F.bridge(),device(9,service:10001)])
        let first=solo.fleetID(solo.cards[0])
        let arms=Chassis([F.bridge(),device(9,fields:["LiveRefProtocol":PXIeLiveRefVersion]),
                                     device(5,fields:["LiveRefProtocol":PXIeLiveRefVersion])])
        let armRows=arms.fleetDevices().map { row in var copy=row;copy.passiveSquare=true;return copy }
        precondition(armRows.count==2 && armRows.allSatisfy {$0.liveRefAvailable && !$0.liveRefPending})
        for width:CGFloat in [154,320,1000] {
            let plot=PlotGeometry(CGSize(width:width+76,height:220))
            for fraction in [0.0,0.25,0.4999,0.5,0.5001,0.75,1.0] {
                let edge=plot.x(fraction)
                for handle in [edge,edge-58,edge+58,plot.x(0.5)] where (plot.left...plot.rect.maxX).contains(handle) {
                    let badge=plot.referenceBadge(at:edge,trigger:handle) { _ in false }
                    precondition(badge.minX>=plot.left && badge.maxX<=plot.rect.maxX)
                    precondition(!badge.intersects(CGRect(x:handle-20,y:0,width:40,height:21)))
                    if width>=320 && handle==edge {precondition(badge.minY==0)}
                }
                precondition(plot.referenceBadge(at:edge,trigger:edge) { _ in true }.minY>plot.top)
            }
        }
        // Any position, or the nearest one that an older driver has.
        for free in [false,true] {
            let axesRx=DeskLiveReceiver(armRows[0].id)
            var row=armRows[0]
            row.freePosition=free
            axesRx.reflectFront(row)
            precondition(axesRx.freePosition==free && axesRx.recordPosition==500)
            let axes=HardwareTriggerAxes(channel:"Pair01",steps:axesRx.steps,limits:axesRx.levelRange,
                position:axesRx.recordPosition,place:axesRx.triggerPlace,
                setSteps:{axesRx.adjustAxes(steps:$0)},setPosition:{axesRx.adjustAxes(position:$0)})
            precondition(axes.step(at:-999)==axes.limits.lowerBound && axes.step(at:999)==axes.limits.upperBound)
            precondition(axes.step(at:.nan)==axes.steps)
            axes.setSteps?(axes.step(at:-12.4))
            precondition(axesRx.settings.levelMV == -12.5)
            precondition(axes.position(at:-3)==0 && axes.position(at:9)==1000 && axes.position(at:.nan)==500)
            for (fraction,nearest) in [(0.333,250),(0.0,250),(0.374,250),(0.375,500),(0.624,500),(0.625,750),(1.0,750),(0.7504,750)] {
                axes.setPosition?(axes.position(at:fraction))
                let s=axesRx.settings,wanted=free ? Int((fraction*1000).rounded()):nearest
                precondition(axesRx.recordPosition==wanted && s.position==wanted && s.choice != nil && row.accepts(position:wanted,deep:false))
                precondition(s.visibleBefore==min(axesRx.points-16,(axesRx.points/16*wanted+500)/1000*16))
                precondition(axes.place(axes.position(at:fraction))==Double(s.visibleBefore)/Double(s.points))
            }
            axesRx.selectPoints(LiveRefSettings.largestRecord)
            axesRx.adjustAxes(position:123)
            let deep=axesRx.settings
            precondition(RecordRing.supports(deep) && deep.position==(free ? 123:500) && row.accepts(position:deep.position,deep:true))
            precondition(axes.place(axesRx.recordPosition)==Double(deep.visibleBefore)/Double(LiveRefSettings.largestRecord))
            axesRx.selectPoints(16384)
            precondition(axesRx.settings.position==(free ? 123:750))
            axesRx.adjustAxes(position:1001)
            axesRx.adjustAxes(position:-1)
            precondition(axesRx.settings.position==(free ? 123:750))
            axesRx.selectPoints(1<<18)
            axesRx.adjustAxes(position:0)
            precondition(axes.place(0)==(free ? 1.0/64:0.5) && axes.place(1000)==(free ? 63.0/64:0.5))
        }
        precondition(!armRows[0].accepts(position:333,deep:false) && !armRows[0].accepts(position:250,deep:true))
        // Paged records share the same settings, except edge pairs. Returning
        // to a short record must restore the pair setting.
        let chooser=DeskLiveReceiver(armRows[0].id)
        precondition(chooser.recordPoints==16384 && !chooser.fullSlot)
        for count in LiveRefSettings.recordSizes {
            chooser.selectPoints(count)
            precondition(chooser.recordPoints==count)
            if count>DeepBuffer.detail {
                precondition(chooser.fullSlot && RecordRing.supports(chooser.settings) &&
                             chooser.settings.points==count && chooser.settings.position==500)
            } else {precondition(!chooser.fullSlot && chooser.settings.points==count)}
        }
        chooser.selectPoints(131072)
        precondition(chooser.recordPoints==LiveRefSettings.largestRecord)
        chooser.selectPoints(65536)
        precondition(!chooser.fullSlot && chooser.settings.points==65536)
        let depthRx=DeskLiveReceiver(armRows[0].id)
        depthRx.io.divider=50
        depthRx.pretrigger=750
        depthRx.points=65536
        depthRx.dual=true
        depthRx.input=1
        depthRx.rising=false
        depthRx.steps=60
        let previousLive=depthRx.settings
        depthRx.selectPoints(LiveRefSettings.largestRecord)
        let singleDeep=depthRx.settings
        precondition(LiveRefScope.divisionLabel(1000)=="125.0 mV/div" &&
                     LiveRefScope.divisionLabel(50)=="6.25 mV/div")
        let viewport=LiveRefAxis(depthRx.settings,frame:nil,zoom:1)
        precondition(viewport.width==Double(LiveRefSettings.largestRecord) && viewport.sampleNS==20 && viewport.marker==0.5)
        precondition(viewport.zeroLabel=="0 s" && abs(viewport.division-1.073741248)<1e-9)
        precondition(viewport.cursorLabel(Int(viewport.zero)+1)=="+0.000000020000 s")
        precondition(LiveRefAxis(singleDeep,frame:nil,zoom:64).scale.unit=="ms")
        precondition(LiveRefAxis(previousLive,frame:nil,zoom:1).scale.unit=="µs")
        var shortAxis=previousLive
        shortAxis.io.divider=1
        let ns=LiveRefAxis(shortAxis,frame:nil,zoom:64)
        precondition(ns.scale.unit=="ns" && ns.cursorLabel(Int(ns.zero)+1)=="+0.400 ns")
        // The rate is shared with short records. It never changes the depth.
        precondition(singleDeep.splitPair && singleDeep.armRecords==1 && singleDeep.io.divider==50 && singleDeep.points==LiveRefSettings.largestRecord &&
                     depthRx.rateHz==5e7 && abs(depthRx.recordSeconds-10.73741248)<1e-9 && singleDeep.position==500 &&
                     singleDeep.input==1 && !singleDeep.rising && singleDeep.levelMV==150 &&
                     singleDeep.segments==2 && !singleDeep.io.drives)
        let legacyLive=DeskFleetConsole(inventory:{_ in armRows},prepare:{_ in fatalError("No hardware operation")})
        await legacyLive.refresh()
        let sources=armRows.map {DeskLiveReceiver($0.id)}
        let a=sources[0],b=sources[1]
        let options=HardwareTriggerSource.choices(sources,console:legacyLive,current:a)
        precondition(options.prefix(4).map(\.card)==[a.id,a.id,b.id,b.id])
        precondition(options.prefix(4).map(\.connector)==[0,1,0,1])
        precondition(options[3].select(in:sources,console:legacyLive,current:a)==b.id)
        precondition(b.input==1 && a.input==0)
        precondition(legacyLive.claimSquare(b.id))
        precondition(options[2].select(in:sources,console:legacyLive,current:a)==nil && b.input==1)
        legacyLive.releaseSquare(b.id)
        a.selectPoints(LiveRefSettings.largestRecord)
        b.selectPoints(LiveRefSettings.largestRecord)
        let local=HardwareTriggerSource.choices(sources,console:legacyLive,current:a)
        precondition(local==options)
        precondition(local[2].select(in:sources,console:legacyLive,current:a)==b.id)
        precondition(b.fullSlot && b.input==0)
        depthRx.start(legacyLive,once:true)
        precondition(!depthRx.running && depthRx.recordProgress==nil && !armRows[0].recordDepths)
        _=recordStages(depthRx.settings)
        depthRx.selectPoints(previousLive.points)
        precondition(depthRx.settings==previousLive)
        // The real driver advertises grouping even before the first trim.
        // That must leave the one-shot cold front gate intact.
        var capabilities=["MultiRecordGroupProtocol":Int(PXIeRecordGroupProtocol),
                          "MultiRecordDepthProtocol":Int(PXIeRecordRingDepthProtocol),
                          "MultiRecordProtocol":Int(PXIeRecordRingProtocol)]
        precondition(TopazClient.untouchedModuleFront(capabilities))
        for busy in ["RecordReady","TrimFailure","InputOrdinal","RingFront","GateReady","StreamPage"] {
            capabilities[busy]=0
            precondition(!TopazClient.untouchedModuleFront(capabilities))
            capabilities[busy]=nil
        }
        // One policy for all settings. The capacity follows the points.
        let policyRx=DeskLiveReceiver(armRows[0].id)
        precondition(policyRx.bufferPolicy == .circular && policyRx.recordMemory == .mib512)
        for memory in RecordRing.Memory.allCases.reversed() {
            var row=armRows[0]
            row.recordMemory=memory
            policyRx.reflectFront(row)
            for policy in RecordRing.Policy.allCases {
                policyRx.bufferPolicy=policy
                for (points,count) in [(4096,2048),(16384,2048),(65536,512)] {
                    policyRx.selectPoints(points)
                    precondition(policyRx.bufferCapacity==count*memory.rawValue/512 && policyRx.settings.points==points)
                }
            }
        }
        // Another card never changes this receiver.
        var otherRow=armRows[1]
        otherRow.recordMemory = .mib2048
        policyRx.reflectFront(otherRow)
        precondition(policyRx.recordMemory == .mib512)
        for policy in RecordRing.Policy.allCases {
            policyRx.bufferPolicy=policy
            policyRx.dual.toggle();policyRx.pretrigger=policy == .fill ? 250:750
            policyRx.selectPoints(LiveRefSettings.largestRecord)
            policyRx.selectPoints(16384)
            precondition(policyRx.bufferPolicy==policy && !policyRx.bufferFull)
        }
        policyRx.dual=false
        policyRx.history=LiveRefHistory(capacity:policyRx.bufferCapacity,policy:.fill)
        precondition(!policyRx.bufferFull && policyRx.history.capacity==2048)
        policyRx.listenerID=armRows[1].id
        precondition(policyRx.bufferCapacity==LiveRefHistory.paired)
        for pin in [2,3,4,5] {
            depthRx.selectConnector(pin)
            let live=depthRx.settings
            depthRx.selectPoints(LiveRefSettings.largestRecord)
            precondition(depthRx.settings.grouped && depthRx.settings.choice != nil && depthRx.settings.splitPair &&
                         depthRx.settings.io==live.io &&
                         depthRx.settings.levelMV==live.levelMV && depthRx.connector==pin)
            depthRx.selectPoints(live.points)
            precondition(depthRx.settings==live && depthRx.connector==pin)
        }
        print("Multi-record: shared settings, external triggers, driver gate and retained pair setting passed")
        func sampleOutput(_ fields:[String:Int]) -> FleetDevice {
            let core=["LiveRefProtocol":Int(PXIeLiveRefVersion),"PanelOutputProtocol":Int(PXIePanelVersion)]
            let test=Chassis([F.bridge(),device(9,fields:core.merging(fields){_,n in n})])
            let outputDevice=test.fleetDevices()[0]
            let row=FleetInspection.Status(test,other:0).modules[0]
            precondition(row.outputNotice==outputDevice.outputNotice && row.supportsPanelOutput==outputDevice.supportsPanelOutput)
            precondition(row.adcCheckNotice==outputDevice.adcCheckNotice)
            precondition(row.liveRefIncident==outputDevice.liveRefIncident)
            precondition(row.supportsADCBalance==(outputDevice.supportsADCBalance && outputDevice.liveRefAvailable))
            return outputDevice
        }
        try bandCalibration(testID,sampleOutput)
        let early:[String:Int]=[
            "LiveRefFailure":1,"LiveRefReady":0,"LiveRefInFlight":0,
            "LiveRefOrdinal":155,"LiveRefVerifiedThrough":154,"LiveRefStage":2,"LiveRefControl":10,
            "LiveRefState":10,"LiveRefSeen":0x420,"LiveRefAt":0x201a0,"LiveRefTest":1,
            "LiveRefTestUS":0,"LiveRefFrontReleased":1,"LiveRefPinsReleased":1,
            "LiveRefDCSet":1,"LiveRefDCReturned":0,"LiveRefPrebiased":1,
            "LiveRefTransfers":0,"LiveRefTimestampBytes":0]
        let failed=sampleOutput(early)
        guard let issue=failed.liveRefIncident else {fatalError("missing terminal failure")}
        precondition(issue.completedBeforeStep && issue.prebiased && issue.ordinal==155 &&
                     issue.verifiedThrough==154 && issue.frontReleased && issue.pinsReleased &&
                     issue.dcReturned==false && !failed.liveRefAvailable && failed.state == .fault)
        precondition(failed.blocked("busy",reset:true).liveRefIncident==issue)
        for (field,value) in [("LiveRefProtocol",15),("LiveRefInFlight",156),("LiveRefOrdinal",0),
                              ("LiveRefVerifiedThrough",156),("LiveRefFrontReleased",2),
                              ("LiveRefFailure",0),("LiveRefReady",1),("LiveRefTransfers",-1)] {
            var bad=early;bad[field]=value
            precondition(sampleOutput(bad).liveRefIncident==nil)
        }
        for field in ["LiveRefTestUS","LiveRefTransfers","LiveRefTimestampBytes","LiveRefAt",
                      "LiveRefControl","LiveRefSeen","LiveRefTest","LiveRefStage","LiveRefState"] {
            var changed=early;changed[field]=early[field]==0 ? 1:0
            precondition(sampleOutput(changed).liveRefIncident?.completedBeforeStep==false)
        }
        let adcProtocols=["VolatileCalProtocol":1,"ToneProtocol":1,"ADCMapProtocol":1,"ACBurstProtocol":1]
        let toneIdle=["ToneRound":1,"ToneInFlight":0,"ToneRestored":1,"ToneOK":1,"ToneStage":6,
                      "ToneFailure":0,"ToneFIFOFailure":0,"ToneFrames":8]
        let mapIdle=["ADCMapInFlight":0,"ADCMapOrdinal":1,"ADCMapStage":5,"ADCMapStep":1,
                     "ADCMapRestored":1,"ADCMapOK":1,"ADCMapFrames":PXIeADCMapFrames,
                     "ADCMapFIFOFailure":0,"ADCMapTrimFailure":0,"ADCMapFailedAt":0]
        let ok=adcProtocols.merging(toneIdle) {_,v in v}.merging(mapIdle) {_,v in v}
        precondition(sampleOutput(adcProtocols).supportsADCBalance && sampleOutput(ok).adcCheckNotice==nil)
        for (state,delta) in [(ADCCheckNotice.tone,["ToneInFlight":2,"ToneRestored":0]),
                              (.mapping,["ADCMapInFlight":3,"ADCMapRestored":0,"LiveRefInFlight":4]),
                              (.unconfirmed,["ToneInFlight":3]),
                              (.unconfirmed,["ADCMapInFlight":1,"ToneInFlight":1])] {
            let row=sampleOutput(ok.merging(delta) {_,v in v})
            precondition(row.adcCheckNotice==state && !row.canReset && !row.liveAvailable)
            precondition(!row.liveRefAvailable && !row.supportsADCBalance && !row.supportsPanelOutput)
            precondition(row.blocked("busy",reset:true).adcCheckNotice==state)
        }
        for key in Array(toneIdle.keys)+Array(mapIdle.keys) {
            var p=ok;p[key]=nil
            let row=sampleOutput(p)
            precondition(row.state == .fault && row.adcCheckNotice == .unconfirmed && !row.liveRefAvailable)
        }
        var recovered=ok
        recovered["ToneFrames"]=PXIeToneFrames*(PXIeACBurstPages+1)
        precondition(sampleOutput(recovered).supportsADCBalance)
        print("ADC restoration: 4 activity states, 18 missing terminal fields and both FIFO sizes passed")
        precondition(!armRows[0].supportsPanelOutput && sampleOutput([:]).supportsPanelOutput)
        precondition(!sampleOutput(["PanelOutputRound":Int(UInt32.max)]).supportsPanelOutput)
        for i in [1,2] {
            var p=["PanelOutputSource":i,"PanelOutputInFlight":2,"PanelOutputRound":1,
                   "PanelOutputReleased":1,"PanelOutputRestored":1,"PanelOutputFailure":0]
            let pending=sampleOutput(p)
            precondition(!pending.canReset && !pending.liveRefAvailable && pending.outputNotice?.state == .inUse)
            precondition(pending.outputNotice?.connectors==[i==1 ? "PFI 1":"CLK OUT"])
            p["PanelOutputInFlight"]=0
            p["PanelOutputRound"]=2
            let done=sampleOutput(p)
            precondition(done.liveRefAvailable && done.supportsPanelOutput && done.outputNotice==nil)
            for k in ["PanelOutputReleased","PanelOutputRestored","PanelOutputFailure","PanelOutputInFlight"] {
                var bad=p
                bad[k]=nil
                let row=sampleOutput(bad)
                precondition(row.state == .fault && row.outputNotice?.state == .unconfirmed && !row.supportsPanelOutput)
            }
        }
        for e in 0...10 {for pin in 0...1 where e>0 || pin==0 {for clk in 0...1 {
            let code=Int(pxieLiveIOKey(1,0,UInt32(pin),UInt32(e),UInt32(clk)))
            var p=["LiveRefIO":code,"LiveRefInFlight":9,"LiveRefPinsReleased":1,
                   "LiveRefClockAfter":0x10df,"LiveRefRestored":1,"LiveRefFrontReleased":1,
                   "LiveRefReady":1,"LiveRefFailure":0]
            let list=(e==0 ? []:["PFI \(pin)"])+(clk==0 ? []:["CLK OUT"])
            if list.isEmpty {precondition(PanelOutputNotice(p)==nil);continue}
            let pending=sampleOutput(p)
            precondition(pending.outputNotice?.connectors==list && pending.outputNotice?.state == .inUse)
            precondition(!pending.canReset && !pending.supportsPanelOutput)
            p["LiveRefInFlight"]=0
            precondition(PanelOutputNotice(p)==nil)
            for field in ["LiveRefClockAfter","LiveRefRestored","LiveRefPinsReleased","LiveRefFrontReleased",
                          "LiveRefReady","LiveRefFailure"] {
                var bad=p
                bad[field]! ^= 1
                precondition(PanelOutputNotice(bad)?.state == .unconfirmed)
            }
        }}}
        var pilot=["LiveRefIO":Int(PXIeLivePilotRoute),"LiveRefInFlight":4,"LiveRefPinsReleased":1,
                   "LiveRefClockAfter":0x10df,"LiveRefRestored":1,"LiveRefFrontReleased":1,
                   "LiveRefReady":1,"LiveRefFailure":0]
        precondition(PanelOutputNotice(pilot)?.connectors==["CLK OUT"] &&
                     PanelOutputNotice(pilot)?.state == .inUse && !sampleOutput(pilot).canReset)
        pilot["LiveRefInFlight"]=0
        precondition(PanelOutputNotice(pilot)==nil)
        for key in pilot.keys where key != "LiveRefIO" {
            var bad=pilot;bad[key]=nil
            precondition(PanelOutputNotice(bad)?.state == .unconfirmed &&
                         PanelOutputNotice(bad)?.connectors==["CLK OUT"])
        }
        pilot["LiveRefClockAfter"]=0x11db
        precondition(PanelOutputNotice(pilot)?.state == .unconfirmed)
        precondition(PanelOutputNotice(["LiveRefIO":0x8000017f,"LiveRefInFlight":1])==nil)
        print("Panel output warnings: old receipts, 41 Live routes, stuck clock and failed release passed")
        let primary=DeskLiveReceiver(armRows[0].id),secondary=DeskLiveReceiver(armRows[1].id)
        precondition(!primary.dual && !secondary.dual)
        primary.dual=true
        precondition(primary.settings.holdoff == .off)
        primary.pairHoldoff = .us10000
        precondition(primary.settings.holdoff == .us10000 && secondary.settings.holdoff == .off)
        precondition(primary.settings.segments==2 && primary.settings.choice != nil && secondary.settings.segments==1)
        primary.points=65536
        precondition(primary.settings.segments==2 && primary.settings.choice != nil && primary.settings.holdoff == .us10000)
        primary.dual=false
        precondition(primary.settings.holdoff == .off)
        precondition(primary.settings.choice != nil)
        primary.steps=100
        primary.selectWidth(.wide)
        precondition(primary.hysteresis == .wide && primary.levelRange == -70...100)
        primary.rising=false
        precondition(primary.steps==100 && primary.hysteresis == .automatic && primary.widthNotice != nil)
        primary.selectWidth(.medium)
        precondition(primary.steps==100 && primary.hysteresis == .automatic && primary.widthNotice != nil)
        primary.steps=70
        primary.selectWidth(.wide)
        precondition(primary.hysteresis == .wide && primary.levelRange == -100...70 && primary.widthNotice==nil)
        primary.input=1
        primary.pretrigger=750
        precondition(primary.settings.source == .ch1Falling && primary.settings.choice?.hysteresis == .wide)
        precondition(secondary.hysteresis == .automatic && secondary.rising && secondary.settings.quarter==2)
        precondition(!solo.fleetDevices()[0].liveRefAvailable)
        let holding=Chassis([F.bridge(),device(9,fields:["LiveRefProtocol":PXIeLiveRefVersion,"LiveRefOrdinal":2,
                                   "LiveRefEpoch":0,"LiveRefRestored":1,"LiveRefReady":1])]).fleetDevices()[0]
        precondition(holding.liveRefAvailable && holding.liveRefPending && holding.liveAvailable &&
                     !holding.edgeAvailable && holding.manualRound==nil)
        let active=Chassis([F.bridge(),device(9,fields:["LiveRefProtocol":PXIeLiveRefVersion,
            "LiveRefOrdinal":2,"LiveRefEpoch":0,"LiveRefReady":1,"LiveRefRestored":1,"LiveRefInFlight":3]),
            device(5,fields:["LiveRefProtocol":PXIeLiveRefVersion,"LiveRefInFlight":0])])
        let observations=FleetInspection.Status(active,other:0).modules
        let ongoing=observations.first {$0.port==9}!
        let fresh=observations.first {$0.port==5}!
        precondition(ongoing.liveReferenceHandoffPending && ongoing.lastLiveReferenceOrdinal==2 &&
                     ongoing.liveReferenceInFlight==3 && !ongoing.publishedResetAvailable)
        precondition(!fresh.liveReferenceHandoffPending && fresh.lastLiveReferenceOrdinal==nil &&
                     fresh.liveReferenceInFlight==0)
        precondition(FleetInspection.Status(arms,other:0).modules.allSatisfy {$0.liveReferenceInFlight==nil})
        let live=DeskFleetConsole(inventory:{_ in armRows},prepare:{_ in fatalError("No hardware operation")})
        await live.refresh()
        let s0=StreamStop(),s1=StreamStop()
        precondition(live.claimSquare(armRows[1].id))
        do {
            try await live.ownReference(armRows[1].id,stop:s1)
            fatalError("The PFI output card cannot also acquire")
        } catch {}
        try await live.ownReference(armRows[0].id,stop:s0)
        precondition(live.reserved==Set(armRows.map(\.id)) && live.referenceCount==1)
        live.releaseSquare(armRows[1].id)
        precondition(live.reserved==[armRows[0].id] && !s0.requested)
        try await live.ownReference(armRows[1].id,stop:s1)
        precondition(live.busy && live.referenceCount==2 && live.selectable.isEmpty)
        await live.endReference(armRows[0].id,stop:s1)
        precondition(live.referenceCount==2)
        live.stopAll()
        precondition(s0.requested && s1.requested)
        await live.endReference(armRows[0].id,stop:s0)
        await live.endReference(armRows[1].id,stop:s1)
        precondition(!live.busy && live.selectable.count==2)
        precondition(solo.errors.isEmpty && solo.capabilitiesOK && solo.adcAlignmentOK)
        precondition(solo.channelPorts==["P9.CH0":9,"P9.CH1":9] && solo.fleetDevices().first?.state == .ready)
        let role=TopazClient(module:first)
        let selected=try role.target(solo,cold:false)
        precondition(selected.port==9 && role.port==9 && role != .a)
        precondition(role != TopazClient(module:other.fleetID(other.cards[0])))
        precondition(Set([role,.a,.b,TopazClient(module:first,listener:true),
                          TopazClient(module:other.fleetID(other.cards[0]))]).count == 5)
        requireFailure {try role.target(other,cold:false)}
        requireFailure {try TopazClient.a.target(solo,cold:false)}
        requireFailure {try role.target(Chassis([F.bridge(),device(9),device(9,service:56)]),cold:false)}
        requireFailure {try role.target(Chassis([F.bridge(),device(9,fields:["FleetProtocol":3])]),cold:false)}
        let cold=Chassis([F.bridge(),device(9,cold:true)])
        let coldCard=try role.target(cold)
        precondition(coldCard.port==9 && cold.fleetDevices()[0].state == .cold)
        let cards=[device(7),device(0),device(9),device(13,fields:["StampFailure":4]),device(15,cold:true)]
        let bus=Chassis([F.bridge()]+cards)
        let rows=bus.fleetDevices()
        if CommandLine.arguments.count==3,CommandLine.arguments[1]=="--competing-lock" {
            try lockChecks(rows.map(\.id),competitor:URL(fileURLWithPath:CommandLine.arguments[2]))
            return
        }
        try lockChecks(rows.map(\.id))
        try await concurrent(rows)
        let published=FleetInspection.Status(bus,other:0)
        precondition(published.controllerCount==1 && published.modules.map(\.port)==[0,7,9,13,15])
        precondition(published.modules[3].state=="fault" && published.modules[4].state=="cold")
        precondition(rows.map(\.state)==[.ready,.ready,.ready,.fault,.cold])
        precondition(!FleetNative.needsConnection(rows[0],skipping:[],previous:rows))
        precondition(!FleetNative.needsConnection(rows[0],skipping:[rows[0].id],previous:[]))
        precondition(FleetNative.needsConnection(rows[0],skipping:[],previous:[]))
        precondition(FleetNative.needsConnection(other.fleetDevices()[0],skipping:[],previous:rows))
        precondition(FleetNative.needsConnection(cold.fleetDevices()[0],skipping:[],previous:rows))
        precondition(rows[3].canReset)
        let valid=try role.target(bus,cold:false)
        precondition(valid.registryID==first.registryID)
        let bad=Chassis([F.bridge(),device(9,fields:["AlignPLL":8])])
        precondition(!bad.fleetDevices()[0].referenceLocked && bad.fleetDevices()[0].state != .ready)
        let unsafe=Chassis([F.bridge(),device(9,fields:["RollingRetained":1])])
        precondition(unsafe.fleetDevices()[0].state == .fault && !unsafe.fleetDevices()[0].canReset)
        let committed=["FleetJoint":1,"JointPhase":4,"JointRetained":0,"JointRestored":1,"JointExpired":1]
        let released=Chassis([F.bridge(),device(9,fields:committed)]).fleetDevices()[0]
        precondition(released.state == .partial && released.canReset)
        let idle=["FleetJoint":1,"JointPhase":2,"JointRetained":0,"JointRestored":1,"JointControl":0,
                  "JointEventFailure":0,"JointFailure":0,"JointReadFailure":0,"FleetReadbackExit":1]
        let interrupted=idle.merging(["JointPhase":5,"JointRestored":0,"JointFailure":4,"JointReadFailure":2,
            "FleetReadbackExit":2,"JointLinkAt":0x21030,"JointLinkStage":13,"JointLinkFailure":28,
            "JointLinkMasterUS":0,"JointLinkFlags":0xc0,"JointWaveFlags":0x481]) {_,v in v}
        for fields in [idle,idle.merging(["JointPhase":3]) {_,v in v},interrupted] {
            let card=Chassis([F.bridge(),device(9,fields:fields)]).fleetDevices()[0]
            precondition(card.state != .ready && card.canReset)
            for key in fields.keys {
                var wrong=fields
                wrong[key]=99
                precondition(!Chassis([F.bridge(),device(9,fields:wrong)]).fleetDevices()[0].canReset)
            }
        }
        for change in [["JointPhase":2],["JointPhase":5],["JointRestored":0],["JointRetained":1],
                       ["FleetJoint":0],["PCICommand":4]] {
            let fields=committed.merging(change) {_,v in v}
            let current=Chassis([F.bridge(),device(9,fields:fields)]).fleetDevices()[0]
            precondition(!current.canReset)
        }
        let controller=DeskFleetConsole(inventory:{_ in rows})
        await controller.refresh()
        precondition(controller.selected.members.count==4)
        controller.toggle(rows[4].id)
        controller.change(rows[1].id,rate:.mb667)
        precondition(controller.selected.members.map(\.rate)==[.mb80,.mb278,.mb80])
        let dry=try FleetInspection.check(controller.profile(),on:bus)
        precondition(dry.publishedStateEligible && !dry.resourcesReserved && dry.blockedBy==nil)
        precondition(dry.request.line==nil && dry.request.modules[1].samplesPerSecondPerInput==2.5e9/36)
        precondition(abs(dry.request.nominalPayloadBytesPerSecond!-(16e7+1e10/36))<0.001)
        controller.edit {$0.timing = .sharedStart;$0.source=first}
        let group=controller.selected
        try group.validate()
        precondition(group.ordered.map(\.id.port)==[9,0,7] && group.members.allSatisfy {$0.rate == .mb80})
        let buffer=DeskFleetConsole(inventory:{_ in rows})
        await buffer.refresh()
        buffer.toggle(rows[4].id)
        buffer.edit {$0.buffer = .init(segments:4,analog:true)}
        buffer.editEdge(rows[1].id) {$0.input=1;$0.rising=false;$0.steps=27}
        buffer.editEdge(first) {$0.steps = -36}
        buffer.configure(rows[4].id,mv:10000,mhz:300)
        let slot=buffer.preset(rows[4].id)
        precondition(slot.rangeMV==10000 && slot.bandMHz==300)
        let previous=buffer.selected.id
        buffer.toggle(rows[4].id)
        precondition(buffer.preset(rows[4].id)==slot)
        buffer.create()
        buffer.toggle(rows[4].id)
        buffer.configure(rows[4].id,mv:500,mhz:175)
        precondition(buffer.preset(rows[4].id).field==PXIeRollingFront)
        buffer.edit {$0.buffer = .init()}
        buffer.configure(rows[4].id,mv:500,mhz:175)
        buffer.selectAvailable()
        precondition(buffer.preset(rows[4].id).rangeMV==500 && buffer.selected.members.count==4)
        precondition(!buffer.selected.members.contains(where:{$0.id==rows[3].id}))
        buffer.select(previous)
        precondition(buffer.preset(rows[4].id)==slot)
        buffer.toggle(rows[4].id)
        precondition(buffer.reason(buffer.selected)==nil && buffer.selected.members[1].edge?.input==1)
        precondition(buffer.selected.members[0].edge==nil && buffer.selected.members[2].edge?.steps == -36)
        let joint=DeskFleetConsole(inventory:{_ in rows})
        await joint.refresh()
        joint.toggle(rows[4].id)
        joint.edit {$0.buffer = .init(segments:8,analog:true)}
        joint.editEdge(rows[1].id) {$0.input=1;$0.steps=23}
        joint.edit {$0.timing = .sharedStart;$0.source=rows[1].id}
        precondition(joint.reason(joint.selected)==nil && joint.selected.ordered[0].edge?.steps==23)
        joint.editEdge(first) {$0.rising=false}
        precondition(joint.selected.ordered.dropFirst().allSatisfy {$0.edge==nil})
        joint.edit {$0.buffer?.segments=1}
        precondition(joint.selected.timing == .independent && joint.selected.source==nil)
        joint.edit {$0.buffer?.segments=4;$0.timing = .sharedStart;$0.source=rows[1].id}
        let recipe=try joint.profile()
        let old=joint.selected
        let details=FleetInspection.Request(old)
        precondition(details.modules.map(\.port)==[7,0,9] && details.line=="PXI_Trig0")
        precondition(details.modules[0].edge?.steps==23 && details.modules[1].edge==nil)
        precondition(details.nominalPayloadBytesPerSecond==nil && details.modules.allSatisfy {$0.windowMiB==nil})
        try joint.add(recipe)
        precondition(joint.groups.count==2 && joint.selected.id != old.id && joint.selected.source==old.source)
        precondition(joint.selected.ordered[0].edge==old.ordered[0].edge && joint.reason(joint.selected)==nil)
        precondition(!joint.busy && joint.reserved.isEmpty && joint.operations.isEmpty)
        joint.remove()
        controller.create()
        controller.toggle(rows[4].id)
        precondition(controller.reason(controller.selected) != nil)
        let blocked=try FleetInspection.check(controller.profile(),on:bus)
        precondition(!blocked.publishedStateEligible && blocked.blockedBy != nil)
        controller.select(group.id)
        precondition(controller.reason(controller.selected)==nil)
        print("Fleet client: solo readiness, cold start, identity, fault, clock, trigger settings, Buffer and group editor passed")
        if let path=CommandLine.arguments.dropFirst().first {
            _=NSApplication.shared
            let folder=URL(fileURLWithPath:path)
            try await ScopeGroupTests.render(folder)
            let single=DeskFleetConsole(inventory:{_ in solo.fleetDevices()})
            await single.refresh()
            try await render(single,name:"solo",size:NSSize(width:1130,height:735),folder:folder)
            try await render(live,name:"live-ref",size:NSSize(width:980,height:654),folder:folder)
            // An archived hardware run may come from another port. Supply
            // that port in the fixture, never a live IOKit connection.
            var ports=[9]
            if let value=ProcessInfo.processInfo.environment["SCOPEDESK_TEST_BUFFER_PORT"],
               let port=Int(value),port != 9,(0...15).contains(port),port != 4 {ports.append(port)}
            let replayDevices=Chassis([F.bridge()]+ports.map {device($0,fields:["LiveRefProtocol":PXIeLiveRefVersion])})
            let depthRows=replayDevices.fleetDevices().map {device in
                var d=device
                d.passiveTrigger=true
                d.passiveRate=true
                d.recordDepths=true
                d.freePosition=true
                d.recordRing=true
                d.recordPolicy=true
                d.recordMemory = .mib2048
                return d
            }
            let depth=DeskFleetConsole(inventory:{_ in depthRows},prepare:{_ in fatalError("No hardware operation")})
            await depth.refresh()
            try await DeepViewTests.render(folder)
            try await RecordWindowTests.render(folder)
            let slowReceiver=DeskLiveReceiver(depthRows[0].id)
            slowReceiver.selectPoints(LiveRefSettings.largestRecord)
            var slow=slowReceiver.settings
            slow.io.divider=RollingRate.mb4.divisor
            try await renderStages(folder,slow)
            for name in ["deep-filled","deep-buffer","deep-acquire","deep-rates","acquire","fill","filled"] {
                try await render(depth,name:name,size:NSSize(width:1100,height:name=="filled" ? 940:680),folder:folder)
            }
            if ProcessInfo.processInfo.environment["SCOPEDESK_TEST_BUFFER_RECORD"] != nil {
                try await render(depth,name:"deep-replay",size:NSSize(width:1440,height:900),folder:folder)
            }
            let extras=["LiveIOProtocol":2,"ClockInputProtocol":2,"LiveClockProtocol":2,"TemperatureProtocol":1]
            let complete=sampleOutput(adcProtocols.merging(extras) {_,v in v})
            precondition(complete.supportsADCBalance && complete.supportsClockCheck && complete.supportsLiveIO2)
            let controls=DeskFleetConsole(inventory:{_ in [complete]},prepare:{_ in fatalError("No hardware operation")})
            await controls.refresh()
            try await render(sharedPanel,name:"bus",size:NSSize(width:980,height:599),folder:folder)
            try await render(sharedPanel,name:"bus-acquire",size:NSSize(width:1100,height:692),folder:folder)
            let centered=try await sharedConsole(testID,centered:true)
            try await render(sharedPanel,name:"phase-open",size:NSSize(width:1060,height:716),folder:folder)
            try await render(centered,name:"phase-ready",size:NSSize(width:1060,height:716),folder:folder)
            try await render(controls,name:"section-trigger",size:NSSize(width:980,height:599),folder:folder)
            for pane in DeskLiveReceiver.Pane.allCases {
                try await render(controls,name:"section-"+pane.rawValue,size:NSSize(width:980,height:599),folder:folder)
            }
            if let path=ProcessInfo.processInfo.environment["SCOPEDESK_FLEET_TEST_PRESETS"] {
                // Match the two port names from the example recipes without
                // querying a registry, opening a client or starting a group.
                let entries=Chassis([F.bridge(),device(3),device(2)]).fleetDevices()
                let drafts=DeskFleetConsole(inventory:{_ in entries},prepare:{_ in
                    fatalError("Reading a preset must not allocate a receiver")
                })
                await drafts.refresh()
                let base=URL(fileURLWithPath:path)
                let examples=try FileManager.default.contentsOfDirectory(at:base,includingPropertiesForKeys:nil)
                    .filter {$0.pathExtension=="json"}.sorted {$0.path<$1.path}
                precondition(examples.count==10)
                for example in examples {
                    let recipe=try FleetProfile.load(example)
                    try drafts.add(recipe)
                    let selected=drafts.selected
                    try selected.validate()
                    let roundtrip=try drafts.profile()
                    precondition(recipe==roundtrip && !drafts.busy && drafts.reserved.isEmpty)
                    if recipe.name=="Live-independent" {
                        precondition(drafts.reason(selected)==nil && selected.liveBytesPerSecond==220e6)
                        try await render(drafts,name:"rates",size:NSSize(width:1130,height:735),folder:folder)
                    }
                }
                print("Profiles: ten offline drafts round-tripped without acquiring any modules")
            }
            try await render(controller,name:"fleet",size:NSSize(width:1280,height:820),folder:folder)
            try await render(buffer,name:"buffer",size:NSSize(width:1110,height:732),folder:folder)
            try await render(joint,name:"joint",size:NSSize(width:1110,height:732),folder:folder)
            let active=DeskFleetConsole(inventory:{_ in rows},prepare:{TestGroupRunner($0)})
            await active.refresh()
            active.edit {p in
                p.name="Live"
                p.members=Array(p.members.prefix(2))
            }
            active.change(rows[0].id,rate:.mb20)
            active.change(rows[1].id,rate:.mb200)
            active.start()
            active.create()
            active.toggle(rows[2].id)
            active.edit {$0.name="Buffer";$0.buffer = .init()}
            active.start()
            try await awaitState {active.running.count==2}
            active.create()
            try await render(active,name:"concurrent",size:NSSize(width:1150,height:825),folder:folder)
            active.stopAll()
            try await awaitState {!active.busy}
            if let path=ProcessInfo.processInfo.environment["SCOPEDESK_FLEET_TEST_REPLAY"] {
                try await openFixture(path,in:controller)
                try await render(controller,name:"history",size:NSSize(width:1160,height:765),folder:folder)
                try await render(controller,name:"comparison",size:NSSize(width:820,height:470),folder:folder)
                try await render(controller,name:"timing",size:NSSize(width:530,height:395),folder:folder)
                guard case .live(let recording)=controller.recording?.capture else {throw SD200Plan.changed}
                let ids=recording.tracks.map(\.id)
                let inputs=Dictionary(uniqueKeysWithValues:zip(ids,[0,1,0]))
                let analysis=try FleetDeskew(recording,inputs:inputs)
                let report=FleetInspection.Recording(.live(recording))
                let delay=try FleetInspection.Phase(.live(recording),arguments:["live","broadband","P7.02","P9.02"])
                precondition(delay.method=="broadband" && delay.sourcePort==9 && delay.lanes.map(\.id)==[ids[0],ids[2]])
                requireFailure {_=try FleetInspection.Phase(.live(recording),arguments:["live","1e8","P9.02"])}
                requireFailure {_=try FleetInspection.Phase(.live(recording),arguments:["live","broadband","P0.13","P7.02"])}
                precondition(report.tracks.count==3 && report.request.sourcePort==9 && report.missingPorts.isEmpty)
                precondition(report.timingEvidence?.members.count==3 && report.timingEvidence?.pulseWritesUS != nil)
                let selected=try analysis.aligned(Set(ids),page:1)
                let host=DeskModel()
                host.showingFleet=true
                host.inspectModule(recording.plan,member:ids[0]) {selected}
                while host.busy {try await Task.sleep(nanoseconds:10_000_000)}
                precondition(!host.showingFleet && host.channels==selected.channels)
                precondition(host.primary==selected.channels[0] && host.secondary==selected.channels[1])
            }
            if let path=ProcessInfo.processInfo.environment["SCOPEDESK_FLEET_TEST_BUFFER"] {
                try await openFixture(path,in:controller)
                guard case .buffer(let run)=controller.recording?.capture else {throw SD200Plan.changed}
                let report=FleetInspection.Recording(.buffer(run))
                precondition(report.tracks.count==2 && report.request.sourcePort==9 && report.missingPorts.isEmpty)
                precondition(report.timingEvidence?.nominalTickPS==6400 && report.timingEvidence?.intervalCount==1)
                try await render(controller,name:"buffer-replay",size:NSSize(width:1160,height:765),folder:folder)
                try await render(controller,name:"buffer-timing",size:NSSize(width:530,height:350),folder:folder)
            }
            if let path=ProcessInfo.processInfo.environment["SCOPEDESK_FLEET_TEST_TONE"] {
                try await openFixture(path,in:controller)
                try await render(controller,name:"tone",size:NSSize(width:820,height:680),folder:folder)
                try await render(controller,name:"series",size:NSSize(width:540,height:430),folder:folder)
                try await render(controller,name:"interleave",size:NSSize(width:820,height:566),folder:folder)
            }
            if let path=ProcessInfo.processInfo.environment["SCOPEDESK_FLEET_TEST_PARTIAL"] {
                try await openFixture(path,in:controller)
                guard case .live(let recording)=controller.recording?.capture else {throw SD200Plan.changed}
                let report=FleetInspection.Recording(.live(recording))
                precondition(report.missingPorts==[9] && report.timingEvidence==nil)
                precondition(report.tracks.map(\.port)==[0,7,15])
                requireFailure {
                    try FleetInspection.Phase(.live(recording),arguments:["live","broadband","P0.02","P7.02"])
                }
                try await render(controller,name:"partial",size:NSSize(width:1160,height:795),folder:folder)
                print("Partial replay: P9 fault, three independent time bases, phase comparison refused")
            }
        }
    }
}
