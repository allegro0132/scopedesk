import AppKit
import SwiftUI

/// No driver access. Exercise the same model that the main toolbar uses,
/// with exact service identities and verified pairs, including non-AB ports.
@MainActor enum ScopeGroupTests {
    static func rows(_ ports:[Int])->[FleetDevice] {
        ports.map {port in
            let id=FleetBinding(switchID:77,controller:78,port:port,registryID:UInt64(300+port),
                                serviceID:UInt64(800+port),bdf:"\(30+port):0:0")
            return device(id)
        }
    }
    static func device(_ id:FleetBinding)->FleetDevice {
        var row=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,
                            detail:"PXI_Clk10",version:TomicFrontPreset.current)
        row.front=TomicFrontPreset(rangeMV:1000,bandMHz:20)
        row.supportsLiveBus=true;row.liveRefAvailable=true;row.supportsLiveIO2=true
        row.supportsLivePilot=true;row.supportsClockDetector=true
        row.recordMemory = .mib2048;row.passiveRate=true;row.freePosition=true
        row.recordDepths=true;row.recordGroups=true;row.recordRing=true
        row.routeCapacity=8;row.manualRound=1;row.edgeAvailable=true
        return row
    }
    static func console(_ rows:[FleetDevice])async->DeskFleetConsole {
        let result=DeskFleetConsole(inventory:{_ in rows},prepare:{_ in fatalError("Unexpected acquisition")})
        await result.refresh()
        return result
    }
    static func run()async throws {
        let list=rows([9,2,12,7]),a=list[0].id,b=list[1].id,c=list[2].id,d=list[3].id
        let solo=await console([list[0]]),scope=DeskScopeGroup()
        scope.reconcile(solo)
        precondition(solo.selected.members.map(\.id)==[a] && scope.focus(solo.selected)==a)
        precondition(scope.reason(solo)==nil && scope.armers(solo.selected).count==1)
        scope.choose(.phase,console:solo)
        precondition(scope.mode(solo.selected) == .independent)
        scope.toggle(a,console:solo)
        await solo.refresh()
        precondition(solo.selected.members.isEmpty && scope.reason(solo) != nil)
        scope.toggle(a,console:solo)
        precondition(scope.reason(solo)==nil)
        let many=await console(list)
        scope.reconcile(many)
        precondition(scope.armers(many.selected).count==4)
        scope.toggle(c,console:many)
        scope.toggle(b,console:many)
        scope.select(d,console:many)
        many.change(a,rate:.mb4,window:16)
        many.change(d,rate:.mb200,window:32)
        let rx=scope.receivers[d]!,peer=scope.receivers[a]!
        rx.selectPoints(65536);rx.input=1;rx.rising=false;rx.steps=16
        rx.dual=true;rx.pairHoldoff=InputHoldoff.allCases.last!
        peer.io.divider=RollingRate.mb80.divisor
        let x=rx.settings,y=peer.settings
        precondition(scope.focus(many.selected)==d && scope.reason(many)==nil)
        scope.choose(.shared,console:many)
        precondition(many.selected.ordered.map(\.id)==[d,a])
        precondition(scope.armers(many.selected).map(\.id)==[d])
        precondition(rx.listenerID==a && rx.busPlan?.listener.dual==true && scope.reason(many)==nil)
        for n in LiveRefSettings.recordSizes {
            rx.selectPoints(n)
            precondition(rx.busPlan?.listener.points==n && scope.reason(many)==nil)
        }
        rx.selectPoints(x.points)
        scope.choose(.phase,console:many)
        precondition(scope.mode(many.selected) == .phase && scope.heldSession(many)==nil)
        precondition(scope.reason(many) != nil && !scope.start(many,once:true) && !scope.anyRunning)
        precondition(scope.supportsAlignment(many) && rx.phaseRecordSupported)
        for n in LiveRefSettings.recordSizes {
            rx.selectPoints(n)
            precondition(rx.phaseRecordSupported == LiveRefSettings.sizes.contains(n))
            if !rx.phaseRecordSupported {
                precondition(scope.reason(many)?.contains("2.5 GS/s")==true && rx.normalAfterAlignment(many)==nil)
            }
        }
        rx.selectPoints(x.points)
        rx.io.divider=RollingRate.mb80.divisor
        precondition(!rx.phaseRecordSupported && scope.reason(many)?.contains("2.5 GS/s")==true)
        rx.io.divider=1
        scope.select(a,console:many)
        precondition(scope.mode(many.selected) == .phase && scope.heldSession(many)==nil)
        precondition(peer.listenerID==d && rx.listenerID==nil)
        precondition(peer.points==x.points && peer.dual && peer.pairHoldoff==x.holdoff)
        precondition(peer.io.divider==x.io.divider && peer.input==y.input && peer.steps==y.steps)
        peer.selectPoints(1048576)
        peer.pretrigger=275
        scope.choose(.independent,console:many)
        precondition(many.selected.members.map(\.rate)==[.mb4,.mb200])
        precondition(rx.settings==x && peer.settings==y && peer.listenerID==nil)
        scope.choose(.shared,console:many)
        precondition(peer.points==1048576 && peer.pretrigger==275 && peer.dual)
        scope.select(d,console:many)
        precondition(rx.points==1048576 && rx.pretrigger==275 && rx.input==x.input && rx.steps==x.steps)
        scope.choose(.independent,console:many)
        precondition(rx.settings==x && peer.settings==y)
        scope.select(a,console:many)
        scope.toggle(b,console:many)
        scope.choose(.shared,console:many)
        precondition(many.selected.buffer?.analog==true && many.selected.members.count==3)
        precondition(scope.armers(many.selected).isEmpty && scope.reason(many)==nil)
        scope.choose(.phase,console:many)
        precondition(scope.mode(many.selected) == .shared)
        scope.toggle(b,console:many)
        precondition(scope.mode(many.selected) == .shared && peer.listenerID==d)
        scope.toggle(d,console:many)
        precondition(scope.mode(many.selected) == .independent && peer.listenerID==nil)
        var wired=Array(list.prefix(2))
        for i in wired.indices {wired[i].passiveTrigger=true}
        let passive=await console(wired)
        let pair=DeskScopeGroup()
        pair.reconcile(passive)
        pair.choose(.phase,console:passive)
        precondition(!pair.supportsAlignment(passive) && !pair.start(passive,once:true))
        precondition(passive.selected.members.count==2 && !pair.anyRunning)
        pair.choose(.shared,console:passive)
        precondition(pair.reason(passive)==nil)
        try await discovery(Array(list.prefix(2)))
        try await replacement(list)
        try await geometry(list)
        await streamSelection(list)
        try await recordingSelection()
        cursorBoundaries(a)
        if let fixture=ProcessInfo.processInfo.environment["SCOPEDESK_TEST_GROUP_RECEIPTS"] {
            try await groupReceipts(fixture)
        }
        print("Scope group: single, arbitrary ports, 16 lengths, independent rates, shared source reversal, phase guard, hot replacement, common timeline")
    }

    private static func streamSelection(_ rows:[FleetDevice])async {
        let panel=await console(Array(rows.prefix(2))),scope=DeskScopeGroup()
        let a=rows[0].id,b=rows[1].id
        scope.reconcile(panel)
        scope.changeStream(a,console:panel,rate:.mb4,window:16)
        scope.changeStream(b,console:panel,rate:.mb250,window:64)
        let original=panel.selected
        precondition(scope.focus(original)==b)
        scope.choose(.shared,console:panel,rolling:true)
        let linked=panel.selected
        precondition(linked.source==b && linked.members.allSatisfy {$0.rate == .mb250 && $0.windowMiB==64})
        scope.changeStream(a,console:panel,rate:.mb20,window:1)
        precondition(panel.selected==linked)
        scope.select(a,console:panel)
        precondition(panel.selected.source==a && panel.selected.members==linked.members)
        scope.changeStream(a,console:panel,rate:.mb80,window:32)
        precondition(panel.selected.members.allSatisfy {$0.rate == .mb80 && $0.windowMiB==32})
        scope.choose(.independent,console:panel,rolling:true)
        precondition(panel.selected==original)
        scope.changeStream(b,console:panel,rate:.mb667)
        scope.choose(.shared,console:panel,rolling:true)
        precondition(panel.selected.source==b && panel.selected.members.allSatisfy {$0.rate == .mb80 && $0.windowMiB==64})
        scope.toggle(a,console:panel,rolling:true)
        precondition(panel.selected.timing == .independent && panel.selected.members.first?.rate == .mb667)
        print("Rolling selection: second source, common window, listener edit refusal, rate fallback and independent restore passed")
    }

    /// A complete block on each independent input, with distinct physical
    /// identities but exactly the same plan name and byte count on every run.
    private final class Burst:FleetPreview {
        let plan:FleetPlan
        let memories=[FleetBinding:RollingMemory]()
        let failures=[FleetBinding:String]()
        let fractions=[FleetBinding:Double]()
        let finished=Set<FleetBinding>()
        init(_ plan:FleetPlan) {self.plan=plan}
        func stop(_ member:FleetBinding?) {}
        func acquire()throws->FleetArchive {
            let tracks=try plan.members.map { member in
                let rate=member.rate,n=rate.block,lag=RollingBacklog(2304)
                let memory=try RollingMemory(rate:rate,capacityMiB:member.windowMiB)
                var data=Data(count:n)
                data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                    let v=raw.bindMemory(to:Int16.self)
                    for i in 0..<n/4 {
                        let code=Int16(i%8192/16-256)<<6
                        v[2*i]=code;v[2*i+1] = -code
                    }
                }
                try memory.append(data,tail:Data(),at:0,frames:1,highWater:1,us:40000,backlog:lag) {true}
                let r=RollingReceipt(card:"A",registryID:"0x"+String(member.id.registryID,radix:16),
                    version:TomicFrontPreset.current,round:1,rate:rate,capacityBytes:memory.capacity,
                    retainedBytes:n,acquiredBytes:UInt64(n),firstGroup:0,droppedFromHistory:0,
                    frames:1,laps:0,peakOutstanding:1,maximumMasterUS:350,startCursor:128,previousStop:0,
                    finalCursor:UInt64(n+8192),stopCursor:UInt64(n+16384),elapsedUS:40000,elapsedHostUS:40200,
                    nominalBytesPerSecond:rate.bytesPerSecond,measuredBytesPerSecond:Double(n)*25,
                    sampleIntervalNS:rate.period*0.5,centers:[32000,33000],restored:true,backlog:lag)
                memory.requestStop()
                try memory.seal(r)
                return FleetRecording.Track(id:member.id,recording:try SD200LiveRecording(memory:memory,scale:nil))
            }
            return .live(try FleetRecording(plan:plan,tracks:tracks))
        }
    }
    private static func recordedPanel()async throws->DeskFleetConsole {
        let devices=rows([2,3])
        let panel=DeskFleetConsole(inventory:{_ in devices},prepare:{Burst($0)})
        await panel.refresh()
        for number in 1...2 {
            panel.start()
            precondition(panel.usingHardware && panel.displayedRecording==nil)
            try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
            precondition(panel.records.count==number && panel.displayedRecording?.number==number,
                         panel.notice ?? "Missing recording")
        }
        return panel
    }
    private static func recordingSelection()async throws {
        let panel=try await recordedPanel()
        let a=panel.records[0],b=panel.records[1]
        precondition(a.capture.plan==b.capture.plan && a.capture.bytes==b.capture.bytes)
        precondition(a.id != b.id && a.title != b.title && panel.unsaved==2)
        let total=UInt64(4*RollingRate.mb80.block)
        precondition(panel.totalRecordBytes==total && panel.totalRecordBytes==2*a.capture.bytes)
        precondition(panel.recordingSummary.contains(String(format:"%.1f MiB",Double(total)/1048576)))
        panel.shown=a.id
        precondition(panel.displayedRecording?.id==a.id)
        let member=panel.selected.members[0].id
        panel.toggle(member)
        precondition(panel.displayedRecording==nil && panel.unsaved==2)
        panel.edit {$0=a.capture.plan}
        precondition(panel.displayedRecording?.id==a.id)
        let target=FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString+".pxgroup",isDirectory:true)
        defer {try? FileManager.default.removeItem(at:target)}
        panel.save(a,to:target)
        panel.release(a)
        precondition(panel.records.count==2 && panel.unsaved==2)
        try await FleetDesktopTests.awaitState {!panel.busy}
        precondition(panel.unsaved==1 && panel.displayedRecording?.saved==target,panel.notice ?? "Save failed")
        panel.release(a)
        precondition(panel.displayedRecording?.number==2 && panel.totalRecordBytes==b.capture.bytes)
        panel.open(target)
        try await FleetDesktopTests.awaitState {!panel.busy}
        precondition(panel.displayedRecording?.number==3 && panel.recording?.saved==target,panel.notice ?? "Reopen failed")
        precondition(panel.unsaved==1 && panel.totalRecordBytes==2*b.capture.bytes)
        panel.release(b)
        precondition(panel.unsaved==0 && panel.records.first?.number==3)
        print("Group recordings: equal-size duplicates, selection, exact setup, save, release and reopen passed")
    }

    private static func cursorBoundaries(_ id:FleetBinding) {
        let rates=(1...2500).filter {pxieTriggerDivider(UInt32($0)) != 0}
        let key=ScopeInput(card:id,channel:0)
        var count=0
        for n in LiveRefSettings.recordSizes {
            let cut=n>65536 ? 512:32
            let bins=[ScopeBand(first:0,last:cut-1,low:1,high:1),ScopeBand(first:cut,last:n-1,low:2,high:2)]
            for divisor in rates {
                for fraction in [0.0,0.05,0.125,0.251,0.6,1.53] {
                    for shift in [0.0,113571.0,-170.5] {
                        let clock=ScopeClock(samples:n,stepNS:0.4*Double(divisor),zero:Double(n/2)+fraction,shiftPS:shift)
                        let line=ScopeLine(input:key,clock:clock,bands:bins,millivolts:true,corrected:false,lanes:"")
                        let detail=ScopeLine(input:key,clock:clock,bands:[.init(first:0,last:0,low:1,high:1)],
                                             millivolts:true,corrected:false,lanes:"")
                        let first=clock.time(0),at=clock.time(cut),end=clock.time(n)
                        precondition(line.read(first)?.low==1 && line.read(first.nextDown)==nil)
                        precondition(line.read(at.nextDown)?.low==1 && line.read(at)?.low==2)
                        precondition(detail.read(first)?.low==1 && detail.read(first.nextDown)==nil)
                        precondition(line.read(end.nextDown)?.low==2 && line.read(end)==nil)
                        count+=1
                    }
                }
            }
        }
        let stream=ScopeClock(samples:2,stepNS:50,zero:1,latest:true)
        let right=ScopeLine(input:key,clock:stream,bands:[.init(first:1,last:1,low:2,high:2)],
                            millivolts:false,corrected:false,lanes:"")
        precondition(right.read(0)?.low==2 && right.read(Double.zero.nextUp)==nil && right.read(.nan)==nil)
        let full=ScopeSpan(lower:-10000,upper:10000)
        var camera=ScopeCamera()
        camera.zoom(1e6,full:full,anchor:0.5,minimum:3.2)
        let slower=camera.visible(full,minimum:8000)
        precondition(slower.width==8000 && slower.time(0.5)==0)
        camera.pan(5000,full:full,minimum:8000)
        precondition(camera.visible(full,minimum:8000).time(0.5)==5000)
        precondition(rates.count==17 && count==4896)
        print("Cursor: \(count) clocks, exact envelope boundaries, rolling endpoint and zoom after a rate change passed")
    }

    static func discovery(_ rows:[FleetDevice])async throws {
        let desk=DeskModel(),group=desk.scopeGroup,count=Counter()
        let console=DeskFleetConsole(inventory:{_ in _=count.next();return rows})
        // Retain an unfinished legacy handshake on the main actor. Neither
        // the idle poll nor the explicit launch may open a competing lease.
        desk.deviceRead=Task {DeskObservation(.idle)}
        let idle=await group.discover(console,desk:desk)
        precondition(!idle && console.rows.isEmpty && count.value==0)
        let launch=Task {await group.discover(console,desk:desk,force:true,launch:true)}
        try await FleetDesktopTests.awaitState {group.resolvingLaunch}
        precondition(!console.scanning && count.value==0)
        let second=await group.discover(console,desk:desk,force:true,launch:true)
        precondition(!second)
        desk.deviceRead=nil
        let denied=DeskDiscovery(inventory:{fatalError("Concurrent legacy query")},stamp:{[]},
                                 check:{fatalError()},connect:{fatalError()})
        await desk.refreshDevices(force:true,using:denied)
        let complete=await launch.value
        precondition(complete && !group.resolvingLaunch && count.value==1)
        precondition(console.selected.members.map(\.id)==rows.map(\.id))
        let first=group.selected(console.selected)!
        let plan=try LiveBusPlan(first.settings,listener:rows[1].id)
        try group.adopt(plan,aligned:false,console:console)
        precondition(group.mode(console.selected) == .shared && first.busPlan==plan)
        desk.deviceRead=Task {DeskObservation(.idle)}
        let cancelled=Task {await group.discover(console,desk:desk,force:true,launch:true)}
        try await FleetDesktopTests.awaitState {group.resolvingLaunch}
        cancelled.cancel()
        let done=await cancelled.value
        precondition(!done && !group.resolvingLaunch && count.value==1 && !group.anyRunning)
        desk.deviceRead=nil
        desk.devicesSleeping=true
        let sleeping=await group.discover(console,desk:desk,force:true,launch:true)
        precondition(!sleeping && count.value==1)
        print("Inventory handoff: legacy first, group first, duplicate, cancellation, sleep and pinned launch passed")
    }

    static func replacement(_ rows:[FleetDevice])async throws {
        let a=rows[0].id,scope=DeskScopeGroup()
        let b=FleetBinding(switchID:a.switchID,controller:a.controller,port:a.port,registryID:a.registryID,
                           serviceID:a.serviceID+1,bdf:a.bdf)
        var fresh=FleetDevice(id:b,state:.ready,referenceLocked:true,canReset:true,detail:"",version:rows[0].version)
        fresh.front=rows[0].front;fresh.liveRefAvailable=true
        let next=fresh,step=Counter()
        let console=DeskFleetConsole(inventory:{_ in step.next()==1 ? [rows[0]]:[next]})
        await console.refresh()
        scope.reconcile(console)
        precondition(scope.focus(console.selected)==a)
        let receiver=scope.receivers[a]!
        receiver.steps=5
        await console.refresh(force:true)
        scope.reconcile(console)
        precondition(scope.focus(console.selected)==a && scope.reason(console) != nil)
        scope.toggle(b,console:console)
        precondition(scope.focus(console.selected)==b && scope.receivers[b]?.steps != 5)
        precondition(scope.reason(console)==nil)
    }

    /// A real ring header, terminal counters and a pair of analog REF
    /// receipts from the virtual card. No hand-built sample geometry.
    private static func groupReceipts(_ path:String)async throws {
        let lead=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        let shots=try RecordRingTests.load(path,lead)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        precondition(shots.count==6)
        for points in [65536,262144,1048576] {
            let pair=shots.filter {$0.decoder.settings.points==points}
            precondition(pair.count==2)
            let source=try RecordRingTests.collect(pair.first {$0.decoder.settings.io.bus == .source}!)
            let listener=try RecordRingTests.collect(pair.first {$0.decoder.settings.io.bus == .listener}!)
            var setup=source.frames[0].settings
            setup.io.bus=nil
            let bus=try LiveBusPlan(setup,listener:listener.frames[0].settings.id)
            let plan=try RecordGroupPlan(bus.source,bus:bus,buffer:.init(policy:.fill,limit:2))
            var update=RecordGroupUpdate(source:source,listener:listener),cursor=RecordGroupCursor()
            try update.finish(plan,cancelled:false,cursor:&cursor)
            func retained(_ member:RecordGroupUpdate.Member)throws->LiveRefHistory {
                var h=LiveRefHistory(capacity:2,policy:.fill)
                try h.appendGroup(member,partial:false,seconds:0.2)
                return h
            }
            let url=try RecordFile.save(retained(update.source),listener:retained(update.listener!),in:root)
            let panel=await console(bus.devices.map(device)),scope=DeskScopeGroup()
            scope.reconcile(panel)
            try scope.adopt(bus,aligned:false,console:panel)
            let rx=scope.receivers[lead]!
            rx.compensateADC=false
            rx.openRecords(url)
            try await FleetDesktopTests.awaitState {!rx.openingRecords}
            precondition(rx.replayingRecords && rx.canSelectRecord && rx.groupListener?.hits==2)
            precondition(rx.dual && rx.pairHoldoff == .us5000 && rx.busPlan==bus)
            let rate=points==1048576 ? 2500:100
            precondition(rx.io.divider==2500/rate && rx.steps==(rate==2500 ? 60:0))
            let sampler=ScopeSampler()
            for i in [1,0,1] {
                rx.selectRecord(i)
                let scene=scope.scene(panel.selected)
                precondition(scene.traces.map(\.card)==bus.devices)
                let all=try await sampler.read(scene,window:scene.full)
                precondition(all.count==4)
                for (j,frame) in [source.frames[i],listener.frames[i]].enumerated() {
                    let trace=scene.traces[j]
                    precondition(trace.frame?.reference==frame.reference && trace.frame?.segment==i)
                    precondition(trace.clock.samples==frame.points && trace.clock.zero==frame.zero)
                    precondition(trace.clock.stepNS==1000/Double(rate) && trace.clock.shiftPS==0)
                    for sample in [0,1,Int(frame.zero),frame.points-2,frame.points-1] {
                        let at=frame.timeNS(sample)
                        let detail=try await sampler.read(scene,window:.init(lower:at-32,upper:at+32))
                        for ch in 0...1 {
                            let key=ScopeInput(card:trace.card,channel:ch)
                            let v=frame.value(sample,input:ch)
                            let exact=detail[key]!.read(at)!
                            precondition(exact.first==sample && exact.low==v && exact.high==v)
                            let band=all[key]!.read(at)!
                            precondition(band.first<=sample && sample<=band.last && band.low<=v && band.high>=v)
                        }
                    }
                }
            }
            scope.select(bus.listener.id,console:panel)
            precondition(scope.scene(panel.selected).traces.allSatisfy {$0.frame==nil})
            scope.choose(.independent,console:panel)
            precondition(scope.scene(panel.selected).traces.allSatisfy {$0.frame==nil})
            print("Group timeline: \(points) points, \(rate) MS/s, dual 5 ms, both REF records, four channels, exact ends and source replacement passed")
        }
    }

    static func geometry(_ rows:[FleetDevice])async throws {
        let scope=DeskScopeGroup()
        let group=await console(Array(rows.prefix(2)))
        let a=rows[0].id,b=rows[1].id
        scope.reconcile(group)
        let rx=scope.receivers[a]!,peer=scope.receivers[b]!
        rx.selectPoints(4096)
        peer.io.divider=RollingRate.mb80.divisor
        peer.selectPoints(16384)
        peer.pretrigger=250
        rx.history=try RecordWindowTests.run(rx.settings,1...2,capacity:8)
        peer.history=try RecordWindowTests.run(peer.settings,1...1,capacity:8)
        try await FleetDesktopTests.awaitState {rx.preview != nil && peer.preview != nil}
        let scene=scope.scene(group.selected),sampler=ScopeSampler()
        precondition(scene.traces.count==2 && scene.traces[0].clock.stepNS==0.4)
        precondition(scene.traces[1].clock.stepNS==Double(peer.io.divider)*0.4)
        let full=scene.full,mid=ScopeSpan(lower:-12,upper:12)
        let keys=ScopeInput.list([a,b])
        var layout=ScopeLayout()
        layout.solo(keys[1],among:keys)
        layout.toggle(keys[1],among:keys)
        precondition(layout.shown(keys)==[keys[1]])
        layout.hidden.removeAll()
        precondition(layout.shown(keys)==keys && Set(keys.map(\.name)).count==4)
        let far=ScopeSpan(lower:214748350.4,upper:214748353.6)
        let labels=(0...5).map {far.label(far.time(Double($0)/5))}
        precondition(Set(labels).count==6)
        let anchor=full.position(0)
        layout.camera.zoom(128,full:full,anchor:anchor,minimum:scene.minimum)
        precondition(abs(layout.camera.visible(full).time(anchor))<0.00001)
        layout.camera.pan(-1e9,full:full)
        precondition(layout.camera.visible(full).lower==full.lower)
        layout.camera.pan(1e9,full:full)
        precondition(abs(layout.camera.visible(full).upper-full.upper)<0.00001)
        var lines=try await sampler.read(scene,window:mid)
        precondition(lines.count==4)
        for key in keys.filter({$0.channel==0}) {
            let line=lines[key]!
            precondition(line.read(0)?.low==150 && line.read(-line.clock.stepNS)?.low == -150)
            precondition(line.read(line.clock.span.upper)==nil)
        }
        let remote=ScopeSpan(lower:scene.traces[0].clock.span.upper+10,upper:scene.traces[0].clock.span.upper+110)
        lines=try await sampler.read(scene,window:remote)
        precondition(lines.count==2 && lines.values.allSatisfy {$0.input.card==b})
        let deep=try DeepViewTests.record(419432,ordinal:8)
        let trace=ScopeTrace.capture(deep.arm.settings,frame:nil,archive:deep,shift:1275)
        let deepScene=ScopeScene(traces:[trace],timing:"")
        let overview=try await sampler.read(deepScene,window:deepScene.full)
        let key=ScopeInput(card:a,channel:0)
        let deepKey=ScopeInput(card:deep.arm.settings.id,channel:0)
        precondition(overview[deepKey]!.bands.count<=4096)
        let one=try await sampler.read(deepScene,window:mid)[deepKey]!
        precondition(one.read(1.275)?.low==100 && one.read(0.875)?.low == -100)
        precondition(one.read(one.clock.span.lower-1)==nil)
        let memory=try RollingMemory(rate:.mb80,capacityMiB:16)
        let values=(0..<16384).flatMap {i -> [Int16] in [Int16((i%511)<<6),Int16(-(i%511)<<6)]}
        try memory.append(values.withUnsafeBytes {Data($0)},tail:Data(),at:0,frames:1,highWater:1,us:10) {true}
        let m=FleetPlan.Member(id:a,rate:.mb80,windowMiB:16)
        let stream=ScopeTrace.stream(m,memory,memory.progress)
        let last=ScopeScene(traces:[stream],timing:"")
        precondition(last.full.upper==0 && last.full.width==Double(16383)*1e9/m.rate.samplesPerSecond)
        let tail=try await sampler.read(last,window:.init(lower:-4000,upper:0))
        precondition(tail[key]?.read(0)?.high==Double(16383%511))
        precondition(tail[key]?.read(-stream.clock.stepNS)?.high==Double(16382%511))
        scope.choose(.shared,console:group)
        let pending=scope.scene(group.selected)
        precondition(pending.traces.allSatisfy {$0.frame==nil})
        let plan=rx.busPlan!
        let event=try BusMock.pair(plan,1,after:nil)
        let origin=LiveBusTiming.Origin(event.source,event.listener)!
        let reference=LiveBusTiming.ClockReference(
            source:a,listener:b,sourceOrdinal:0,listenerOrdinal:1,
            sourceTable:event.source.tableSHA256!,listenerTable:event.listener.tableSHA256!,
            preset:plan.source.io.frontPreset!,
            alignment:LiveBusTiming.Backplane(firstTick:origin.epoch-18,fractionalPS:1729,triggerTick:origin.epoch)!,
            residualPS:5)
        var paired=LiveBusHistory(plan,calibration:nil,clock:reference)
        try paired.append(event,seconds:1)
        rx.publish(paired)
        try await FleetDesktopTests.awaitState {rx.presentation?.listener != nil}
        let shared=scope.scene(group.selected)
        precondition(shared.traces.map(\.card)==[a,b] && shared.traces.allSatisfy {$0.frame != nil})
        let bands=try await sampler.read(shared,window:shared.full)
        precondition(bands.count==4 && bands[key]!.clock==shared.traces[0].clock)
        precondition(shared.traces[1].clock.shiftPS==0)
        rx.timeAxis = .backplane
        let corrected=scope.scene(group.selected)
        let remoteInput=ScopeInput(card:b,channel:0)
        let midpoint=event.listener.points/2
        precondition(!corrected.warning && corrected.traces[1].clock.shiftPS==113571)
        let point=try await sampler.read(corrected,window:.init(lower:110,upper:115))[remoteInput]!
        precondition(abs(point.clock.time(midpoint)-113.571)<1e-9)
        precondition(point.read(113.571)?.first==midpoint)
        for shift in [-113571.0,-170.5,177.25,113571] {
            let trace=ScopeTrace.capture(plan.listener,frame:event.listener,shift:shift)
            let clock=trace.clock
            let expected=LiveRefAxis(plan.listener,frame:event.listener,zoom:64,offsetPS:shift)
            for index in [0,midpoint-2,midpoint,midpoint+1,event.listener.points-1] {
                precondition(abs(clock.time(index)-expected.tickNS(index))<1e-9)
                precondition(abs(clock.index(clock.time(index))-Double(index))<1e-8)
            }
        }
        scope.choose(.independent,console:group)
        let solo=scope.scene(group.selected)
        precondition(solo.traces.first {$0.card==a}?.frame==nil)
        precondition(solo.traces.first {$0.card==b}?.frame?.settings.id==b)
        precondition(solo.traces.allSatisfy {$0.clock.shiftPS==0})
    }

    private final class Counter:@unchecked Sendable {
        private let lock=NSLock()
        private var count=0
        var value:Int {lock.withLock {count}}
        func next()->Int {lock.withLock {count+=1;return count}}
    }
    static func render(_ folder:URL)async throws {
        for (name,ports) in [("scope-pair",[2,3]),("scope-independent",[2,3]),("scope-phase",[2,3]),
                             ("scope-solo",[9]),("scope-stream",[2,3,7]),("scope-joint",[2,3,7]),
                             ("scope-recordings",[2,3]),("scope-many",[0,1,2,3,5,6,7,8,9])] {
            let desk=DeskModel(),scope=desk.scopeGroup
            let panel:DeskFleetConsole
            if name=="scope-recordings" {
                panel=try await recordedPanel()
                try await FleetDesktopTests.render(panel,name:"scope-library",size:NSSize(width:1130,height:735),folder:folder)
            } else {panel=await console(rows(ports))}
            scope.reconcile(panel)
            desk.hardwareCanvas = !["scope-stream","scope-recordings","scope-many"].contains(name)
            desk.groupStream=true
            desk.showingLive=true
            desk.triggerTab=1
            if name=="scope-pair" || name=="scope-phase" || name=="scope-joint" {
                scope.choose(name=="scope-phase" ? .phase:.shared,console:panel)
                if name=="scope-pair",let rx=scope.selected(panel.selected),let bus=rx.busPlan {
                    var history=LiveBusHistory(bus)
                    try history.append(BusMock.pair(bus,1,after:nil),seconds:1)
                    rx.publish(history)
                    try await FleetDesktopTests.awaitState {rx.presentation?.listener != nil}
                }
            } else if name=="scope-independent" || name=="scope-solo" {
                for (i,rx) in scope.cards(panel.selected).enumerated() {
                    rx.selectPoints(i==0 ? 262144:65536)
                    rx.io.divider=i==0 ? 1:RollingRate.mb250.divisor
                    rx.history=try RecordWindowTests.run(rx.settings,1...2,capacity:8)
                }
            }
            let content:AnyView
            if !desk.hardwareCanvas {content=AnyView(DeskScopeStream(desk:desk,console:panel,scope:scope))}
            else {content=AnyView(DeskLiveReference(desk:desk,console:panel))}
            let bounds=NSRect(x:0,y:0,width:1130,height:735)
            let display=content.frame(width:bounds.width,height:bounds.height)
                .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink)
                .background(DeskColor.background).tint(DeskColor.accent)
            let host=NSHostingView(rootView:display)
            let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            window.appearance=NSAppearance(named:.darkAqua)
            host.frame=bounds;window.contentView=host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:520_000_000)
            host.layoutSubtreeIfNeeded()
            func receivers(_ item:NSView)->[PlotTrackpad.Receiver] {
                if let plot=item as? PlotTrackpad.Receiver {return [plot]}
                return item.subviews.flatMap(receivers)
            }
            let plots=receivers(host)
            guard plots.count==1,let plot=plots.first else {fatalError("Expected one group time axis for \(name)")}
            let graph=plot.convert(plot.bounds,to:host)
            precondition(graph.minX >= -1 && graph.maxX<=bounds.width && graph.width>620 && graph.height>280,
                         "Group canvas clipped \(name) \(graph)")
            try FleetDesktopTests.save(host,name,folder)
            if name=="scope-many" {
                let inputs=ScopeInput.list(panel.selected.members.map(\.id))
                precondition(inputs.count==18 && scope.layout.shown(inputs)==inputs)
                scope.layout.overlay=true
                try await Task.sleep(nanoseconds:180_000_000)
                try FleetDesktopTests.save(host,name+"-overlay",folder)
                let last=panel.rows.last!.id
                scope.select(last,console:panel)
                precondition(scope.focus(panel.selected)==last)
                scope.toggle(last,console:panel,rolling:true)
                precondition(!panel.selected.members.contains {$0.id==last})
                scope.toggle(last,console:panel,rolling:true)
                precondition(ScopeInput.list(panel.selected.members.map(\.id))==inputs)
            }
            if name=="scope-pair" {
                scope.layout.overlay=true
                scope.layout.solo(.init(card:panel.rows[0].id,channel:0),among:ScopeInput.list(panel.rows.map(\.id)))
                scope.layout.toggle(.init(card:panel.rows[1].id,channel:1),among:ScopeInput.list(panel.rows.map(\.id)))
                try await Task.sleep(nanoseconds:180_000_000)
                try FleetDesktopTests.save(host,name+"-overlay",folder)
            }
            window.contentView=nil;window.close()
        }
        print("Single timeline rendered at 1130×735: solo, mixed rates, shared, overlay, phase, rolling, joint, recording selection, 18 inputs")
    }
}
