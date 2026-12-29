import Foundation

@main
struct FleetTests {
    static func mustFail<T>(_ work: () throws -> T, line: UInt = #line) {
        do { _ = try work(); fatalError("Unexpected success at \(line)") } catch {}
    }
    static func module(_ port:Int, _ state:FleetDevice.State = .ready, change:UInt64 = 0,
                       locked:Bool = true) -> FleetDevice {
        let id = FleetBinding(switchID:11, controller:22, port:port, registryID:1000+UInt64(port),
                              serviceID:2000+UInt64(port)+change, bdf:"\(port<4 ? port+1:port):0:0")
        return FleetDevice(id:id,state:state,referenceLocked:locked,canReset:true,detail:"",version:309,routeCapacity:255)
    }
    static func plan(_ ports:[Int], source:Int? = nil) -> FleetPlan {
        FleetPlan(id:UUID(), name:"Group", members:ports.map {FleetPlan.Member(id:module($0).id)},
                  timing:source == nil ? .independent : .sharedStart,source:source.map {module($0).id})
    }
    static func csvChecks(_ folder:URL) throws {
        func read(_ header:String,_ rows:String,raw:Bool=false) throws -> ScopeFrame {
            let file=folder.appendingPathComponent("channels.csv")
            try Data((header+"\n"+rows+"\n").utf8).write(to:file)
            return try ScopeFrame.exportedCSV(file,header:ScopeFrame.csvHeader(file),first:0,limit:10,raw:raw)
        }
        for mode in ScopeFrame.BufferView.allCases {
            let name=mode.rawValue
            let header="nominal_time_s,Pair01_\(name),Pair23_\(name)"
            let a=mode.applied("Pair01") ? "0.375":"-512"
            let b=mode.applied("Pair23") ? "-1.75":"511"
            let values="-4e-10,\(a),\(b)\n0,1,2\n4e-10,3,4"
            let loaded=try read(header,values)
            precondition(loaded.nominalClock && loaded.metadata.details["bufferInterleaveView"]==name)
            precondition(String(decoding:loaded.csv(),as:UTF8.self).hasPrefix(header+"\n"))
            mustFail {try read(header,values,raw:true)}
            mustFail {try read(header,values.replacingOccurrences(of:"4e-10",with:"8e-10"))}
            mustFail {try read(header.replacingOccurrences(of:"Pair01",with:"Pair13"),values)}
            mustFail {try read(header.replacingOccurrences(of:"nominal_",with:""),values)}
            mustFail {try read(header,values.replacingOccurrences(of:"3,4",with:"5000,5000"))}
            if mode != .both {mustFail {try read(header,values.replacingOccurrences(of:"3,4",with:"0.3,0.4"))}}
        }
        let label="nominal_time_s,P0Pair23_group-signed10,P255Pair01_group-signed10"
        let rows="-4e-10,0,-512\n0,1,511\n4e-10,-1,0"
        let replay=try read(label,rows,raw:true)
        precondition(replay.channels==["P0Pair23","P255Pair01"] && replay.nominalClock)
        for damaged in ["P0Pair01","P4Pair01","P-1Pair01","P256Pair01","P07Pair01","P1Pair13D125","P2Pair12"] {
            mustFail {try read(label.replacingOccurrences(of:"P255Pair01",with:damaged),rows)}
        }
        mustFail {try read(label.replacingOccurrences(of:"nominal_time_s",with:"time_s"),rows)}
        mustFail {try read(label,"0,0,0\n4e-10,0.25,1")}
        mustFail {try read(label,"0,0,0\n4e-10,0,512")}
        let adjusted=label.replacingOccurrences(of:"group-signed10",with:"group-deskew")
        let tone=label.replacingOccurrences(of:"group-signed10",with:"group-tone")
        let phase=try read(tone,"0,0.25,0\n4e-10,0.125,2.25")
        precondition(phase.metadata.details["wholeCyclesResolved"]=="false")
        mustFail {try read(tone,rows,raw:true)}
        mustFail {try read(tone,"0,0,0\n4e-10,4097,42")}
        mustFail {try read(adjusted,rows,raw:true)}
        mustFail {try read(adjusted,"0,0,0\n4e-10,8192,3")}
        let fast="nominal_time_s,P7Pair02D40_group-deskew,P1Pair13D40_group-deskew"
        let valid="0,3.25,0.0125\n1.6e-8,4,0.25"
        let frame=try read(fast,valid)
        mustFail {try read(fast.replacingOccurrences(of:"group-deskew",with:"group-tone"),valid)}
        precondition(frame.intervalS==1.6e-8 && frame.metadata.details["hardwarePhaseVerified"]=="false")
        mustFail {try read(fast.replacingOccurrences(of:"13D40",with:"13D38"),valid)}
        mustFail {try read(fast,rows)}
        mustFail {try read(fast,"0,0,0\n3.2e-8,1,2")}
        mustFail {try read(fast,"-1.6e-8,0,0\n0,1,2")}
        print("Group CSV: physical port, layout, matching timebase, signed boundaries and fractional-only views passed")
    }
    static func clockChecks() throws {
        let ports=[7,2,9]
        let pulses=[1,2].map {DuoStart(route:"PXI_Trig0",source:"A",pulses:1,pulseWritesUS:16,waitAfterBArmUS:50*$0)}
        let live=try FleetClock(ports:ports,pulses:pulses)
        precondition(live.members.map(\.armedBeforePulseUS)==[nil,50,100])
        precondition(!live.samplePhaseVerified && live.nominalTickPS==nil && live.sourcePort==7)
        mustFail {try FleetClock(ports:ports,pulses:[pulses[0]])}
        let t=UInt64(1)<<55
        let base:[UInt64]=[10,1010,2010,3010]
        let large=base.map {t+$0}
        let early:[UInt64]=[3000,3999,5000,5999]
        let late:[UInt64]=[4000,5001,6000,7001]
        for peer in [early,late] {
            let result=try FleetClock(ports:ports,events:[base,large,peer])
            precondition(result.members[1].elapsedTicks==[0,1000,2000,3000])
            precondition(result.members[1].elapsedMinusSourceTicks==[0,0,0,0])
            precondition(result.intervalCount==6 && result.maxIntervalSpreadTicks==1 && result.nominalTickPS==6400)
        }
        // Individually both satisfy the source. The two listeners differ.
        mustFail {try FleetClock(ports:ports,events:[base,early,late])}
        mustFail {try FleetClock(ports:ports,events:[base,large,[3000,3999,5001,6000]])}
        mustFail {try FleetClock(ports:ports,events:[base,large,[100,100,300,400]])}
        mustFail {try FleetClock(ports:ports,events:[base,large,[10,1010,2010,UInt64.max]])}
        mustFail {try FleetClock(ports:ports,events:[base,large,[10,1010]])}
        let full=Array(0...255).filter {$0 != 4}
        let train=full.map {p in (1...16).map {UInt64($0*1024+p)}}
        let complete=try FleetClock(ports:full,events:train)
        precondition(complete.intervalCount==120 && complete.members.count==255 && complete.maxIntervalSpreadTicks==0)
    }
    static func removalChecks() throws {
        let manager=FleetCoordinator(limit:8<<30)
        let boards=[0,1,7,9,12,16].map {module($0)}
        let a=try manager.begin(.capture(plan([0,9])),inventory:boards)
        let b=try manager.begin(.capture(plan([1,7,16],source:7)),inventory:boards)
        let reset=try manager.begin(.reset,on:boards[4].id,inventory:boards)
        let stopped=DispatchSemaphore(value:0)
        a.onStop(boards[0].id) {
            // This nested call must not deadlock on the coordinator lock.
            _=manager.reconcile(boards)
            stopped.signal()
        }
        manager.retire([0,987654321],known:boards.map(\.id))
        precondition(!a.devices.contains(where:a.cancelled) && !b.devices.contains(where:b.cancelled))
        manager.retire([boards[0].id.serviceID],known:[])
        precondition(stopped.wait(timeout:.now()) == .success)
        precondition(!a.cancelled(boards[3].id) && !b.devices.contains(where:b.cancelled))
        precondition(manager.reconcile(boards).first?.state == .unavailable)
        manager.releaseMember(boards[0].id,of:a)
        mustFail {try manager.begin(.capture(plan([0])),inventory:boards)}
        let replacement=module(0,change:100)
        let fresh=try manager.begin(.reset,on:replacement.id,inventory:[replacement])
        manager.retire([boards[0].id.serviceID,boards[5].id.registryID],known:boards.map(\.id))
        precondition(b.devices.allSatisfy(b.cancelled) && !fresh.cancelled(replacement.id))
        precondition(!a.cancelled(boards[3].id) && !reset.cancelled(boards[4].id))
        let pending=manager.generation
        manager.suspend()
        precondition(a.devices.allSatisfy(a.cancelled) && reset.devices.allSatisfy(reset.cancelled))
        for item in [a,b,reset,fresh] {manager.finish(item)}
        mustFail {try manager.begin(.reset,on:replacement.id,inventory:[replacement],generation:pending)}
        let awake=try manager.begin(.reset,on:replacement.id,inventory:[replacement],generation:manager.generation)
        manager.finish(awake)
        manager.retire([replacement.id.controller],known:[replacement.id])
        mustFail {try manager.begin(.capture(plan([9])),inventory:boards)}
    }
    /// Protocol boundary only. The synthetic chassis does not allocate
    /// buffers or assert that a controller has this many physical slots.
    static func fullPortRange() throws {
        let ports=Array(0...255).filter {$0 != 4}
        let inventory=ports.map {module($0)}
        let controller=FleetCoordinator(limit:64<<30)
        for tx in [0,255] {
            let all=plan(ports,source:tx)
            let job=try controller.begin(.capture(all),inventory:inventory.reversed())
            precondition(job.devices.count==255 && job.devices.first?.port==tx)
            precondition(job.trigger==inventory[0].id.switchID)
            mustFail {try controller.begin(.reset,on:module(255).id,inventory:inventory)}
            controller.finish(job)
            let recipe=try FleetProfile(all) {_ in TomicFrontPreset(rangeMV:1000,bandMHz:20)!}
            let copy=try recipe.draft(inventory)
            precondition(copy.ordered.map(\.id)==job.devices)
        }
        mustFail {try plan([4]).validate()}
        mustFail {try plan([256]).validate()}
    }
    static func main() throws {
        try FleetPhaseTests.run()
        try clockChecks()
        try removalChecks()
        try fullPortRange()
        let fleet = FleetCoordinator(limit:8<<30)
        let ports = [0,1,2,3,7,9,15,28,46]
        let inventory = ports.map {module($0)}
        precondition(fleet.reconcile([]).isEmpty)
        let single = module(15,.cold)
        let preparation = try fleet.begin(.initialize,on:single.id,inventory:[single])
        mustFail {try fleet.begin(.reset,on:single.id,inventory:[single])}
        mustFail {try fleet.withLegacy {}}
        fleet.finish(preparation)
        let solo = try fleet.begin(.capture(plan([15])),inventory:[module(15)])
        fleet.finish(solo)
        try fleet.withLegacy {
            mustFail {try fleet.begin(.capture(plan([15])),inventory:inventory)}
        }
        let reset = try fleet.begin(.reset,on:module(15).id,inventory:inventory)
        let peer = try fleet.begin(.capture(plan([3])),inventory:inventory)
        fleet.finish(reset,failures:[module(15).id:"fault",module(3).id:"stray"])
        let rows = fleet.reconcile(inventory)
        precondition(rows.filter {$0.state == .fault}.map(\.id.port) == [15])
        let recovery=try fleet.begin(.reset,on:module(15).id,inventory:rows)
        _=fleet.reconcile(inventory)
        precondition(!recovery.cancelled(module(15).id))
        fleet.finish(recovery)
        precondition(!peer.cancelled(module(3).id))
        fleet.finish(peer)
        mustFail {try fleet.begin(.capture(plan([15])),inventory:inventory)}
        let replacement = module(15,change:10000)
        _ = fleet.reconcile([replacement])
        mustFail {try fleet.begin(.capture(plan([15])),inventory:[replacement])}
        let overlap = FleetDevice.inventory(inventory+[replacement])
        precondition(overlap.filter {$0.state == .unavailable}.count == 2)
        mustFail {try fleet.begin(.capture(plan([15])),inventory:overlap)}

        let group = plan([46,1,3,9],source:9)
        let lease = try fleet.begin(.capture(group),inventory:inventory.reversed())
        precondition(lease.devices.map(\.port) == [9,46,1,3])
        mustFail {try fleet.begin(.capture(plan([7,2],source:7)),inventory:inventory)}
        mustFail {try fleet.begin(.capture(plan([1,7])),inventory:inventory)}
        var split = plan([7,2])
        split.members[0].rate = .mb667
        split.members[1].rate = .mb4
        let independent = try fleet.begin(.capture(split),inventory:inventory)
        let fault=ScopeError("DMA read failed")
        precondition(independent.failure(fault,for:module(7).id)==nil)
        try independent.beginTransfer(module(7).id)
        try independent.beginTransfer(module(2).id)
        mustFail {try independent.beginTransfer(module(7).id)}
        mustFail {try independent.beginTransfer(module(3).id)}
        precondition(independent.failure(fault,for:module(7).id) != nil)
        let called = DispatchSemaphore(value:0)
        independent.onStop(module(2).id) {_ = called.signal()}
        _ = fleet.reconcile(inventory.filter {![2,9].contains($0.id.port)})
        precondition(called.wait(timeout:.now()) == .success)
        precondition(!independent.cancelled(module(7).id) && independent.cancelled(module(2).id))
        precondition(independent.failure(fault,for:module(2).id)==nil)
        precondition(lease.devices.allSatisfy {lease.cancelled($0)})
        lease.onStop(module(1).id) {_ = called.signal()}
        precondition(called.wait(timeout:.now()) == .success)
        mustFail {try fleet.begin(.capture(plan([7])),inventory:inventory)}
        fleet.releaseMember(module(1).id,of:lease)
        mustFail {try fleet.begin(.reset,on:module(1).id,inventory:inventory)}
        fleet.releaseMember(module(2).id,of:independent,failure:"test failure")
        mustFail {try fleet.begin(.capture(plan([2])),inventory:inventory)}
        let repair=try fleet.begin(.reset,on:module(2).id,inventory:inventory)
        let fresh=inventory.map {$0.id.port==2 ? module(2,change:15000):$0}
        _=fleet.reconcile(fresh)
        fleet.finish(repair)
        precondition(!independent.cancelled(module(7).id))
        fleet.finish(lease)
        fleet.finish(independent)
        let encore = try fleet.begin(.capture(group),inventory:inventory)
        fleet.finish(lease,failures:[module(1).id:"stale"])
        mustFail {try fleet.begin(.capture(plan([1])),inventory:inventory)}
        fleet.finish(encore)
        precondition(fleet.reconcile(inventory).allSatisfy {$0.state == .ready})
        mustFail {try plan([]).validate()}
        mustFail {try plan([2,2]).validate()}
        mustFail {try plan([4]).validate()}
        let original=[module(2),module(3)].map {var d=$0;d.routeCapacity=0;return d}
        precondition(plan([3,2],source:2).routeAvailable(in:original))
        mustFail {try fleet.begin(.capture(plan([3,2],source:3)),inventory:original)}
        mustFail {try plan([2],source:2).validate()}
        mustFail {try plan([2,3],source:15).validate()}
        mustFail {try plan([1,256]).validate()}
        var bad = group
        bad.members[1].rate = .mb4
        mustFail {try bad.validate()}
        bad = group
        bad.members[0].windowMiB = 64
        mustFail {try bad.validate()}
        mustFail {try fleet.begin(.capture(group),inventory:inventory.map {$0.id.port == 1 ? module(1,locked:false) : $0})}
        mustFail {try FleetCoordinator(limit:128).begin(.capture(group),inventory:inventory)}
        let smaller=FleetCoordinator(limit:group.reservedBytes+split.reservedBytes-1)
        let other=try smaller.begin(.capture(split),inventory:inventory)
        mustFail {try smaller.begin(.capture(group),inventory:inventory)}
        smaller.finish(other)
        smaller.finish(try smaller.begin(.capture(group),inventory:inventory))
        var full=group
        full.buffer = .init(segments:2,analog:true)
        full.members[0].rate = .mb4
        let ready=inventory.map {d -> FleetDevice in
            var r=d
            r.manualRound=1
            r.edgeAvailable=true
            r.front=TomicFrontPreset(rangeMV:1000,bandMHz:300)
            return r
        }
        for n in [2,4,8,16] {
            full.buffer?.segments=n
            let synced=try fleet.begin(.capture(full),inventory:ready)
            mustFail {try fleet.begin(.capture(plan([7,2],source:7)),inventory:ready)}
            fleet.finish(synced)
        }
        full.buffer?.segments=1
        mustFail {try full.validate()}
        full.buffer?.segments=4
        full.members[0].edge = .zero
        mustFail {try full.validate()}
        full.members[0].edge=nil
        full.buffer?.analog=false
        mustFail {try full.validate()}
        full.buffer?.analog=true
        let used=ready.map {d -> FleetDevice in var r=d;if d.id==full.source {r.manualRound=2};return r}
        mustFail {try fleet.begin(.capture(full),inventory:used)}
        var badBus=group
        let m=badBus.members[0],pin=m.id
        badBus.members[0] = .init(id:.init(switchID:pin.switchID,controller:pin.controller,port:pin.port,
                                            registryID:pin.registryID,serviceID:pin.serviceID,bdf:"3:1:0"))
        mustFail {try badBus.validate()}
        let all = try fleet.begin(.capture(plan(ports,source:46)),inventory:inventory)
        fleet.finish(all)
        let encoded = try JSONEncoder().encode(group)
        let restored = try JSONDecoder().decode(FleetPlan.self,from:encoded)
        precondition(restored == group)
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:folder)}
        try csvChecks(folder)
        for recipe in [split,group,full] {
            let config=try FleetProfile(recipe) { _ in TomicFrontPreset(rangeMV:200,bandMHz:175)! }
            let file=folder.appendingPathComponent(recipe.name+".json")
            let bytes=try config.encoded()
            let text=String(decoding:bytes,as:UTF8.self)
            for field in ["registryID","serviceID","bdf","switchID","controller",recipe.id.uuidString] {
                precondition(!text.contains(field))
            }
            try bytes.write(to:file)
            let loaded=try FleetProfile.load(file)
            let changed=try loaded.draft(inventory.map { module($0.id.port,change:5000) })
            precondition(changed.id != recipe.id && changed.source?.port==recipe.source?.port)
            precondition(changed.ordered.map(\.id.port)==recipe.ordered.map(\.id.port))
            precondition(changed.ordered.map(\.rate)==recipe.ordered.map(\.rate))
            precondition(changed.members.allSatisfy {$0.id.serviceID>5000 && $0.setup?.rangeMV==(recipe.buffer==nil ? 1000:200)})
            mustFail {try loaded.draft(inventory.filter {$0.id != recipe.members[0].id})}
            mustFail {try loaded.draft(inventory+[module(recipe.members[0].id.port,change:10)])}
            try (bytes+Data([10])).write(to:file)
            mustFail {try FleetProfile.load(file)}
        }
        DispatchQueue.concurrentPerform(iterations:64) { i in
            let one = plan([ports[i % ports.count]])
            if let l = try? fleet.begin(.capture(one),inventory:inventory) {
                mustFail {try fleet.begin(.capture(one),inventory:inventory)}
                fleet.finish(l)
            }
        }
        let after = try fleet.begin(.capture(plan(ports)),inventory:inventory)
        fleet.finish(after)
        print("Fleet: single module, arbitrary leader, 9 modules, isolated reset/fault, clock, hotplug, races and limits passed")
    }
}
