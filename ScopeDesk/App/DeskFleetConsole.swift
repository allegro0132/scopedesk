#if os(macOS)
import Foundation
import Combine
import os

enum DeskFleetPage:Identifiable {
    case devices,recordings
    var id:Self {self}
}

protocol FleetPreview: AnyObject, Sendable {
    var plan:FleetPlan {get}
    var memories:[FleetBinding:RollingMemory] {get}
    var finished:Set<FleetBinding> {get}
    var failures:[FleetBinding:String] {get}
    var fractions:[FleetBinding:Double] {get}
    func acquire() throws -> FleetArchive
    func stop(_ member:FleetBinding?)
    func resize(_ member:FleetBinding,size:Int) throws
}
extension FleetPreview {
    func resize(_ member:FleetBinding,size:Int) throws {throw RollingMemory.invalid}
}
#if PXIE_NATIVE_DESK
// Each independent input owns a real single-card run. A synchronized set
// remains one native run, with the original source and backplane reservation.
// Never reinterpret a running ring: clock, sample order, calibration and
// timestamps are immutable for the lifetime of a recording.
final class DeskRateRun:FleetPreview,@unchecked Sendable {
    @MainActor var focusTask:Task<Void,Never>?
    @MainActor var opening:(memory:RollingMemory,model:DeskModel)?

    typealias Make = @Sendable (FleetPlan)throws->any FleetPreview
    private let make:Make
    private let lock=NSLock()
    private var current:FleetPlan
    private var jobs=[FleetBinding:any FleetPreview]()
    private var pending=[FleetBinding:FleetPlan]()
    private var cancelled=Set<FleetBinding>()
    private var done=Set<FleetBinding>()
    private var errors=[FleetBinding:String]()
    private var tracks=[FleetBinding:FleetRecording.Track]()
    private var entered=false
    private var resizing=false

    init(_ plan:FleetPlan,make:@escaping Make = {try FleetRun($0)})throws {
        try plan.validate()
        guard plan.buffer==nil else {throw RollingMemory.invalid}
        self.make=make
        current=plan
        if let source=plan.source {jobs[source]=try make(plan)}
        else {
            for m in plan.members {
                let single=FleetPlan(id:UUID(),name:plan.name,members:[m])
                jobs[m.id]=try make(single)
            }
        }
    }
    var plan:FleetPlan {lock.withLock {current}}
    var memories:[FleetBinding:RollingMemory] {
        let runs=lock.withLock {Array(jobs.values)}
        return runs.reduce(into:[:]) {$0.merge($1.memories) {old,_ in old}}
    }
    var finished:Set<FleetBinding> {lock.withLock {done}}
    var failures:[FleetBinding:String] {lock.withLock {errors}}
    var fractions:[FleetBinding:Double] {[:]}

    func resize(_ member:FleetBinding,size:Int)throws {
        let job=try lock.withLock {() throws -> any FleetPreview in
            guard !resizing,pending.isEmpty,let job=jobs[current.source ?? member],
                  !done.contains(member) else {throw RollingMemory.invalid}
            resizing=true
            return job
        }
        defer {lock.withLock {resizing=false}}
        try job.resize(member,size:size)
        lock.withLock {merge(job.plan)}
    }
    private func merge(_ update:FleetPlan) {
        for m in update.members {
            if let i=current.members.firstIndex(where:{$0.id==m.id}) {current.members[i]=m}
        }
    }
    // Validate every affected engine before sending the first STOP. Independent
    // cards rearm concurrently. A shared run owns one job under the source pin.
    func change(_ draft:FleetPlan,pins:Set<FleetBinding>)throws {
        try draft.validate()
        let targets=try lock.withLock {() throws -> [any FleetPreview] in
            guard entered,!resizing,pending.isEmpty,!pins.isEmpty,
                  draft.members.count==current.members.count,
                  current.source==nil || pins==Set(current.members.map(\.id)) else {throw SD200Plan.changed}
            // A rate request cannot silently switch CH 0/CH 1, change a
            // stopped peer, or shrink history. Check before the first STOP.
            var expected=current
            for i in current.members.indices where pins.contains(current.members[i].id) {
                let rate=draft.members[i].rate
                expected.members[i].rate=rate
                expected.members[i].windowMiB=max(current.members[i].windowMiB,rate.minimumWindowMiB)
            }
            guard draft==expected else {throw SD200Plan.changed}
            let ids=current.source.map {Set([$0])} ?? pins
            var plans=[FleetBinding:FleetPlan]()
            for id in ids {
                guard let job=jobs[id],!cancelled.contains(id),!done.contains(id),
                      job.memories.values.allSatisfy({!$0.stopRequested && $0.progress.retained>0})
                else {throw SD200Plan.changed}
                var next=job.plan
                next.members=draft.members.filter {current.source != nil || $0.id==id}
                try next.validate()
                guard next != job.plan else {throw SD200Plan.changed}
                plans[id]=next
            }
            pending=plans
            return ids.compactMap {jobs[$0]}
        }
        for job in targets {job.stop(nil)}
    }
    func stop(_ member:FleetBinding?) {
        let targets=lock.withLock {() -> [any FleetPreview] in
            let ids=member.map {[current.source ?? $0]} ?? Array(jobs.keys)
            cancelled.formUnion(ids)
            return ids.compactMap {jobs[$0]}
        }
        for job in targets {job.stop(nil)}
    }
    func acquire()throws->FleetArchive {
        let ids=try lock.withLock {() throws -> [FleetBinding] in
            guard !entered else {throw SD200Plan.changed}
            entered=true
            return Array(jobs.keys)
        }
        let joined=DispatchGroup()
        for id in ids {
            joined.enter()
            DispatchQueue.global(qos:.userInitiated).async { [self] in
                defer {joined.leave()}
                run(id)
            }
        }
        joined.wait()
        let final=plan
        let results=final.ordered.compactMap {tracks[$0.id]}
        guard !results.isEmpty else {throw ScopeError(errors.values.sorted().joined(separator:"\n"))}
        return .live(try FleetRecording(plan:final,tracks:results))
    }
    private func run(_ id:FleetBinding) {
        defer {lock.withLock {
            pending[id]=nil
            done.formUnion(jobs[id]!.plan.members.map(\.id))
        }}
        do {
            while true {
                let job=lock.withLock {jobs[id]!}
                guard case .live(let result)=try job.acquire(),result.plan==job.plan,
                      result.missing.isEmpty,job.failures.isEmpty else {throw SD200Plan.changed}
                // The old client has sealed its receipt and released DMA.
                let draft=lock.withLock {() -> FleetPlan? in
                    guard let next=pending[id],!cancelled.contains(id) else {
                        for track in result.tracks {tracks[track.id]=track}
                        done.insert(id)
                        return nil
                    }
                    return next
                }
                guard let draft else {return}
                let next=try make(draft)
                guard next.plan==draft else {throw SD200Plan.changed}
                let resume=lock.withLock {() -> Bool in
                    guard !cancelled.contains(id) else {
                        for track in result.tracks {tracks[track.id]=track}
                        return false
                    }
                    jobs[id]=next
                    merge(draft)
                    pending[id]=nil
                    return true
                }
                if !resume {return}
            }
        } catch {
            // FleetRun's aggregate error includes the module name already.
            // The per-module issues view supplies the label itself.
            let job=lock.withLock {jobs[id]}
            let detail=job?.failures[id] ?? error.scopeDescription
            lock.withLock {errors[id]=detail}
        }
    }
}

extension FleetRun:FleetPreview {
    var fractions:[FleetBinding:Double] {[:]}
    func acquire() throws -> FleetArchive {.live(try run())}
}
extension FleetBufferRun:FleetPreview {
    func acquire() throws -> FleetArchive {.buffer(try run())}
}
#endif

/// The device editor outlives the view, so navigating from one group to
/// another cannot cancel a capture, replace a binding or discard history.
@MainActor
final class DeskFleetConsole: ObservableObject {
    struct Item: Identifiable {
        let id=UUID()
        let number:Int
        let capture:FleetArchive
        var title:String {"#"+String(number)+" · "+capture.plan.name}
        var sizeMiB:String {String(format:"%.1f",Double(capture.bytes)/1048576)}
        var saved:URL?
        var saving=false
    }
    enum Maintenance:String,Identifiable {
        case initialize,reset
        var id:Self {self}
    }

    @Published private(set) var rows=[FleetDevice]()
    @Published private(set) var groups=[FleetPlan(id:UUID(),name:L("Acquisition group {0}",1),members:[])]
    @Published private(set) var selection:UUID?
    @Published private(set) var running=[UUID:any FleetPreview]()
    @Published private(set) var starting=[UUID:FleetPlan]()
    @Published private(set) var operations=[FleetBinding:String]()
    @Published private(set) var groupIssues=[UUID:String]()
    @Published private(set) var records=[Item]()
    @Published var shown:UUID?
    @Published private(set) var opening=false
    @Published var processing=false
    @Published private(set) var presets=[FleetBinding:TomicFrontPreset]()
    @Published private var hardwareBands=[FleetBinding:Int]()
    // Checkbox edits remove membership, not the group's per-card Live
    // settings. Never carry a choice across bindings, profiles or groups.
    private var detachedStreams=[UUID:[FleetBinding:FleetPlan.Member]]()
    @Published var message:String?
    private var stopPending=Set<UUID>()
    private var discovered=false
    private var request=0
    private var serial=1
    private var recordingNumber=0

    var usingHardware:Bool {!operations.isEmpty || !running.isEmpty || !starting.isEmpty}
    var busy:Bool {processing || usingHardware || opening || records.contains {$0.saving}}
    var unsaved:Int {records.filter {$0.saved==nil}.count}
    var totalRecordBytes:UInt64 {records.reduce(0) {$0+$1.capture.bytes}}
    var recordingSummary:String {
        L("Group recordings · {0} total · {1} MiB · {2} unsaved",
          records.count,String(format:"%.1f",Double(totalRecordBytes)/1048576),unsaved)
    }
    var selected:FleetPlan {groups.first {$0.id==selection} ?? groups[0]}
    var recording:Item? {records.first {$0.id==shown}}
    // Only an exact plan match can be overlaid on the current setup. An
    // unrelated library selection must never carry samples across bindings.
    var displayedRecording:Item? {
        let plan=selected
        guard !inUse(plan.id) else {return nil}
        #if PXIE_NATIVE_DESK
        if frozen != nil {return nil}
        #endif
        if let item=recording,item.capture.plan==plan {return item}
        return records.last {$0.capture.plan==plan}
    }
    var notice:String? {message ?? (recording==nil ? groupIssues[selected.id]:nil)}
    func dismissNotice(devices:Bool=false) {
        if message != nil {message=nil}
        else if devices || recording==nil {groupIssues[selected.id]=nil}
    }
    var plans:[FleetPlan] {Array(starting.values)+running.values.map(\.plan)}
    struct Usage {
        var owners=[FleetBinding:FleetPlan]()
        var ramBytes=0
        var nominalMBps=0.0
        var measuredMBps:Double?
        var trigger:FleetBinding?
    }
    // Independent members release their slot on completion. The complete
    // reservation still counts against the RAM budget until the run ends.
    func usage(measure:Bool=false,replacing:UUID?=nil) -> Usage {
        var load=Usage()
        #if PXIE_NATIVE_DESK
        for (id,page) in stoppedPages where id != replacing && running[id]==nil {
            load.ramBytes+=page.live.tracks.reduce(0) {$0+$1.recording.memory.capacity}
        }
        #endif
        var observed=0.0,complete=true
        for plan in plans {
            let run=running[plan.id]
            let finished=plan.timing == .independent ? run?.finished ?? []:[]
            load.ramBytes+=plan.reservedBytes
            if let source=plan.source {load.trigger=source}
            for m in plan.members where !finished.contains(m.id) {
                load.owners[m.id]=plan
                guard plan.buffer==nil else {continue}
                load.nominalMBps+=m.bytesPerSecond/1e6
                if measure {
                    guard let progress=run?.memories[m.id]?.progress,progress.elapsedUS>0 else {
                        complete=false
                        continue
                    }
                    observed+=progress.throughput
                }
            }
        }
        if measure,complete,load.nominalMBps>0 {load.measuredMBps=observed}
        return load
    }
    @Published private(set) var squareModules=Set<FleetBinding>()
    func claimSquare(_ id:FleetBinding)->Bool {
        guard !reserved.contains(id),rows.contains(where:{$0.id==id && $0.state == .ready && $0.passiveSquare}) else {return false}
        squareModules.insert(id)
        return true
    }
    func releaseSquare(_ id:FleetBinding) {squareModules.remove(id)}
    func rollingOutput(_ id:FleetBinding)->RollingMemory? {
        guard let plan=usage().owners[id],plan.buffer==nil,let run=running[plan.id],
              !run.finished.contains(id),let memory=run.memories[id],!memory.stopRequested else {return nil}
        return memory
    }
    var reserved:Set<FleetBinding> {
        var ids=Set(operations.keys).union(usage().owners.keys)
        ids.formUnion(squareModules)
        return ids
    }
    func inUse(_ id:UUID) -> Bool {starting[id] != nil || running[id] != nil}

    #if PXIE_NATIVE_DESK
    private var referenceStops=[FleetBinding:StreamStop]()
    private(set) var liveSources=[FleetBinding:FleetBinding]()
    var referenceCount:Int {referenceStops.count}
    func availableForBus(_ plan:LiveBusPlan)->Bool {
        let ids=plan.devices
        return reserved.isDisjoint(with:ids) && !liveSources.keys.contains {$0.switchID==ids[0].switchID}
            && ids.allSatisfy {id in rows.contains {
                $0.id==id && $0.liveRefAvailable && $0.supportsLiveBus && $0.state == .ready &&
                $0.referenceLocked && $0.front==plan.source.io.frontPreset &&
                (pxieExtendedTriggerDivider(UInt32(clamping:plan.source.io.divider))==0 || $0.extendedTriggerRates) &&
                (!plan.source.grouped || (($0.recordGroups || ($0.supportsRecordLoad && (plan.source.loadMask != 0 || plan.listener.loadMask != 0))) && $0.recordMemory == .mib2048 &&
                    ($0.passiveRate || plan.source.io.divider==1) && $0.accepts(position:plan.source.position,deep:true))) &&
                $0.adcCheckNotice==nil && $0.outputNotice==nil
            }}
    }
    func ownReference(_ id:FleetBinding,stop:StreamStop,label:String?=nil,bus:LiveBusPlan?=nil) async throws {
        guard !reserved.contains(id),rows.contains(where:{$0.id==id && $0.liveRefAvailable}) else {
            throw SD200Plan.changed
        }
        let members=bus?.devices ?? [id]
        // Claim both cards in one MainActor turn, before the first await.
        if let bus {
            guard id==bus.source.id,availableForBus(bus) else {throw SD200Plan.changed}
            liveSources[bus.listener.id]=id
        }
        request+=1
        for member in members {
            referenceStops[member]=stop
            operations[member]=label ?? (bus==nil ? L("Live hardware trigger"):L("Shared analog trigger"))
        }
        lastIdle.removeAll {members.contains($0.id)}
        _=await scanState.task?.result
    }
    func endReference(_ id:FleetBinding,stop:StreamStop) async {
        guard referenceStops[id]===stop else {return}
        request+=1
        let members=referenceStops.compactMap {$0.value===stop ? $0.key:nil}
        for member in members {
            liveSources[member]=nil
            referenceStops[member]=nil
            operations[member]=nil
        }
        await refresh(force:true)
    }
    private let inventory:@Sendable (Set<FleetBinding>,[FleetDevice]) throws -> [FleetDevice]
    private var lastIdle=[FleetDevice]()
    // A passive poll must still exclude competing reads and be joined
    // before acquisition. Only an explicit inventory check blocks editing.
    // Silent polls must not invalidate the waveform or the trigger toolbar.
    final class ScanState:ObservableObject {
        @Published fileprivate var task:Task<[FleetDevice],Error>?
        var active:Bool {task != nil}
    }
    let scanState=ScanState()
    var scanning:Bool {scanState.active}
    @Published private(set) var showingScan=false
    private let prepare:@Sendable (FleetPlan) throws -> any FleetPreview
    init(inventory:(@Sendable (Set<FleetBinding>) throws -> [FleetDevice])?=nil,
         prepare:@escaping @Sendable (FleetPlan) throws -> any FleetPreview = {plan in
        if plan.buffer != nil {return try FleetBufferRun(plan)}
        return try DeskRateRun(plan)
    }) {
        if let inventory {self.inventory={busy,_ in try inventory(busy)}}
        else {self.inventory={try FleetNative.connected(skipping:$0,previous:$1)}}
        self.prepare=prepare
    }

    func forgetIdle() {
        lastIdle=[]
        request+=1
    }

    func refresh(force:Bool=false) async {
        guard !scanning else {return}
        let generation=request,occupied=reserved,scan=inventory
        let previous=force ? []:lastIdle
        do {
            let task=Task.detached(priority:.utility) {try scan(occupied,previous)}
            scanState.task=task
            if force {showingScan=true}
            defer {
                scanState.task=nil
                if force {showingScan=false}
            }
            let devices=try await task.value
            guard generation==request else {return}
            lastIdle=devices.filter {$0.state != .unavailable && !occupied.contains($0.id)}
            if devices != rows {
                rows=devices
                let online=Set(devices.map(\.id))
                detachedStreams=detachedStreams.mapValues {$0.filter {online.contains($0.key)}}
            }
            let cold=Set(devices.filter {$0.state == .cold}.map(\.id))
            if !presets.keys.allSatisfy(cold.contains) {presets=presets.filter {cold.contains($0.key)}}
            if !hardwareBands.isEmpty {
                let eligible=Set(devices.filter {$0.state == .cold && $0.canChooseHardwareBand}.map(\.id))
                if !hardwareBands.keys.allSatisfy(eligible.contains) {hardwareBands=hardwareBands.filter {eligible.contains($0.key)}}
            }
            let found=devices.filter {$0.state == .ready || $0.state == .cold}
            if !discovered,!found.isEmpty,groups.count==1,groups[0].members.isEmpty {
                var initial=groups[0]
                initial.members=found.map {FleetPlan.Member(id:$0.id)}
                fitStream(&initial)
                groups[0]=initial
                discovered=true
            }
        } catch {
            guard generation==request else {return}
            lastIdle=[]
            if !rows.isEmpty {rows=[]}
            let notice=error.scopeDescription
            if message != notice {message=notice}
        }
    }

    func disconnected(_ entries:Set<UInt64>,coordinator:FleetCoordinator=FleetNative.coordinator) {
        guard !entries.isEmpty else {return}
        let known=Set(rows.map(\.id)).union(reserved)
        coordinator.retire(entries,known:Array(known))
        guard known.contains(where:{$0.affected(by:entries)}) else {return}
        request+=1
        lastIdle.removeAll {$0.id.affected(by:entries)}
        rows=rows.map {row in
            row.id.affected(by:entries) ? row.blocked(L("Driver service disconnected.")):row
        }
        for run in running.values {
            for member in run.plan.members where member.id.affected(by:entries) && !run.finished.contains(member.id) {
                run.stop(member.id)
            }
        }
        // No receiver has entered the acquisition yet. A fresh draft is
        // required if the requested membership changed during allocation.
        for plan in starting.values where plan.members.contains(where:{$0.id.affected(by:entries)}) {
            stopPending.insert(plan.id)
            groupIssues[plan.id]=L("Driver service disconnected.")
        }
    }

    #endif
    func select(_ id:UUID) {
        guard groups.contains(where:{$0.id==id}) else {return}
        selection=id
        shown=nil
    }
    func showMode(buffer:Bool) {
        if let group=groups.first(where:{($0.buffer != nil)==buffer}) {
            select(group.id)
            return
        }
        let members=selected.members
        create()
        edit {$0.members=members;$0.buffer=buffer ? .init():nil}
    }
    func create() {
        serial+=1
        let group=FleetPlan(id:UUID(),name:L("Acquisition group {0}",serial),members:[])
        groups.append(group)
        discovered=true
        select(group.id)
    }
    func profile() throws -> FleetProfile {
        try FleetProfile(selected) {id in
            rows.first(where:{$0.id==id})?.front ?? preset(id)
        }
    }
    func add(_ profile:FleetProfile) throws {
        var draft=try profile.draft(rows)
        fitStream(&draft)
        groups.append(draft)
        discovered=true
        select(draft.id)
        message=nil
    }
    func remove() {
        guard groups.count>1,!inUse(selected.id) else {return}
        let id=selected.id
        #if PXIE_NATIVE_DESK
        stoppedPages[id]=nil
        liveWindows[id]=nil
        #endif
        detachedStreams[id]=nil
        groups.removeAll {$0.id==id}
        groupIssues[id]=nil
        select(groups[0].id)
    }
    // Sustained PXIe-8379 payload measured with two D36 dual-input
    // streams. Compare exact divisors, not the rounded MB/s selector keys.
    private static let linkBudget=RollingRate.mb556.bytesPerSecond
    private var pendingRates=[UUID:FleetPlan]()
    private func availablePayload(_ plan:FleetPlan)->Double {
        guard let controller=plan.members.first?.id.controller else {return 0}
        var free=Self.linkBudget
        for other in plans where other.id != plan.id && other.buffer==nil {
            let done=running[other.id]?.finished ?? []
            for member in other.members where member.id.controller==controller && !done.contains(member.id) {
                // Reserve an increase immediately. A decrease frees capacity
                // only after the old reader has actually stopped.
                let next=pendingRates[other.id]?.members.first {$0.id==member.id}
                free-=max(member.bytesPerSecond,next?.bytesPerSecond ?? 0)
            }
        }
        return free
    }
    func streamRates(_ plan:FleetPlan,on id:FleetBinding?=nil)->[RollingRate] {
        guard plan.buffer==nil else {return []}
        let done=running[plan.id]?.finished ?? []
        let live=plan.members.filter {!done.contains($0.id)}
        let targets=live.filter {id==nil || plan.source != nil || $0.id==id}
        guard !targets.isEmpty else {return []}
        let devices=targets.compactMap {m in rows.first {$0.id==m.id}}
        guard devices.count==targets.count else {return []}
        let single=targets.allSatisfy {$0.liveInput != nil} && devices.allSatisfy(\.supportsSingleLive)
        let rates=RollingRate.choices(paired:plan.source != nil,version:devices.map(\.version).min(),single:single,
                                      d27:devices.allSatisfy(\.supportsRollingD27))
        var free=availablePayload(plan)
        if let id,plan.source==nil {
            for peer in live where peer.id != id {free-=peer.bytesPerSecond}
        }
        let inputs=targets.reduce(0) {$0+($1.liveInput==nil ? 2:1)}
        return rates.filter {$0.samplesPerSecond*Double(inputs*2)<=free+0.001}
    }
    // A topology change can invalidate previously legal rates. Cap only
    // the faster members, preserving slower independent settings.
    private func fitStream(_ plan:inout FleetPlan) {
        guard let demand=plan.liveBytesPerSecond else {return}
        let free=availablePayload(plan)
        guard demand>free+0.001 else {return}
        let devices=rows.filter {row in plan.members.contains {$0.id==row.id}}
        let rates=RollingRate.choices(paired:plan.source != nil,version:devices.map(\.version).min(),
                                      single:plan.members.contains {$0.liveInput != nil},
                                      d27:devices.allSatisfy(\.supportsRollingD27))
        for cap in rates.reversed() {
            let total=plan.members.reduce(0.0) {sum,m in
                sum+min(m.bytesPerSecond,cap.samplesPerSecond*(m.liveInput==nil ? 4:2))
            }
            guard total<=free+0.001 else {continue}
            for i in plan.members.indices where plan.members[i].rate.samplesPerSecond>cap.samplesPerSecond {
                plan.members[i].rate=cap
                plan.members[i].windowMiB=max(plan.members[i].windowMiB,cap.minimumWindowMiB)
            }
            return
        }
    }
    func edit(_ body:(inout FleetPlan)->Void) {
        let id=selected.id
        guard !inUse(id),let i=groups.firstIndex(where:{$0.id==id}) else {return}
        var draft=groups[i]
        body(&draft)
        if draft.buffer==nil && draft.timing == .independent && groups[i].timing == .independent && groups[i].buffer==nil {
            let members=Set(draft.members.map(\.id))
            for old in groups[i].members where !members.contains(old.id) && rows.contains(where:{$0.id==old.id}) {
                detachedStreams[id,default:[:]][old.id]=old
                detachedStreams[id]?[old.id]?.loadMask=nil
            }
        }
        for member in draft.members {detachedStreams[id]?[member.id]=nil}
        if draft.buffer != nil || draft.timing == .sharedStart {
            for i in draft.members.indices {draft.members[i].liveInput=nil}
        }
        // Returning to two inputs cannot leave a mono-only clock in a draft.
        for i in draft.members.indices where draft.members[i].liveInput==nil && draft.members[i].rate.singleOnly {
            draft.members[i].rate = .mb667
        }
        if draft.buffer?.analog != true {
            for i in draft.members.indices {draft.members[i].edge=nil}
        }
        if draft.buffer==nil {
            for i in draft.members.indices where draft.members[i].setup != nil {
                draft.members[i].setup=FleetPlan.Setup(TomicFrontPreset(rangeMV:1000,bandMHz:20)!)
            }
        } else {
            // Freeze per-draft front ends. Editing a second group that
            // references the same slot must not modify the first one.
            for i in draft.members.indices where draft.members[i].setup==nil {
                let id=draft.members[i].id
                let actual=rows.first(where:{$0.id==id})?.front
                let preset=actual ?? presets[id] ?? TomicFrontPreset(rangeMV:1000,bandMHz:20)!
                draft.members[i].setup = .init(preset)
            }
        }
        if draft.members.count<2 || draft.buffer.map({!$0.analog || $0.segments==1})==true {
            draft.timing = .independent
        }
        if draft.timing == .independent {draft.source=nil}
        else {
            if !draft.members.contains(where:{$0.id==draft.source}) {draft.source=draft.members.first?.id}
            if draft.buffer != nil {
                for i in draft.members.indices where draft.members[i].id != draft.source {
                    draft.members[i].edge=nil
                }
            } else {
                // Membership order need not match the selected pulse source.
                let lead=draft.members.first {$0.id==draft.source} ?? draft.members[0]
                let rate=lead.rate.pairSelector==nil ? RollingRate.mb80:lead.rate
                let size=max(lead.windowMiB,rate.minimumWindowMiB)
                for i in draft.members.indices {draft.members[i].rate=rate;draft.members[i].windowMiB=size}
            }
        }
        fitStream(&draft)
        groups[i]=draft
        discovered=true
    }
    private func member(_ id:FleetBinding,for plan:FleetPlan)->FleetPlan.Member {
        if plan.timing == .independent,plan.buffer==nil,let saved=detachedStreams[plan.id]?[id] {return saved}
        return .init(id:id)
    }
    func rememberStreamInput(_ input:Int?,on id:FleetBinding) {
        let plan=selected
        guard !inUse(plan.id),plan.buffer==nil,plan.timing == .independent,
              !plan.members.contains(where:{$0.id==id}),rows.contains(where:{$0.id==id && $0.supportsSingleLive}),
              input.map({(0...1).contains($0)}) ?? true else {return}
        var saved=member(id,for:plan)
        saved.liveInput=input
        if input==nil && saved.rate.singleOnly {saved.rate = .mb667}
        detachedStreams[plan.id,default:[:]][id]=saved
    }
    func toggle(_ id:FleetBinding) {
        edit { plan in
            if plan.members.contains(where:{$0.id==id}) {plan.members.removeAll {$0.id==id}}
            else if let i=plan.members.firstIndex(where:{$0.id.port==id.port && $0.id.switchID==id.switchID}) {
                // Rebinding requires an explicit selection of the new row.
                let old=plan.members[i]
                plan.members[i] = .init(id:id,rate:old.rate,windowMiB:old.windowMiB,edge:old.edge,setup:old.setup,liveInput:old.liveInput)
                if plan.source==old.id {plan.source=id}
            }
            else {
                plan.members.append(member(id,for:plan))
            }
        }
    }
    var selectable:[FleetDevice] {
        let busy=reserved
        return rows.filter {($0.state == .ready || $0.state == .cold) && !busy.contains($0.id)}
    }
    func selectAvailable() {
        let items=selectable
        guard !items.isEmpty else {return}
        edit {plan in
            let current=Dictionary(uniqueKeysWithValues:plan.members.map {($0.id,$0)})
            plan.members=items.map {current[$0.id] ?? member($0.id,for:plan)}
        }
    }
    func change(_ id:FleetBinding,rate:RollingRate?=nil,window:Int?=nil) {
        edit {plan in
            for i in plan.members.indices where plan.timing == .sharedStart || plan.members[i].id==id {
                if let rate {plan.members[i].rate=rate}
                let r=plan.members[i].rate
                plan.members[i].windowMiB=max(window ?? plan.members[i].windowMiB,r.minimumWindowMiB)
            }
        }
    }
    func preset(_ id:FleetBinding) -> TomicFrontPreset {
        if selected.buffer==nil,selected.members.contains(where:{$0.id==id}) {
            return TomicFrontPreset(rangeMV:1000,bandMHz:20)!
        }
        return selected.members.first(where:{$0.id==id})?.setup?.preset ?? presets[id] ??
            TomicFrontPreset(rangeMV:1000,bandMHz:20)!
    }
    func configure(_ id:FleetBinding,mv:Int?=nil,mhz:Int?=nil) {
        let old=preset(id)
        if selected.buffer==nil,selected.members.contains(where:{$0.id==id}) {return}
        guard !reserved.contains(id),let row=rows.first(where:{$0.id==id}),row.state == .cold,
              row.routeCapacity>0,let next=TomicFrontPreset(rangeMV:mv ?? old.rangeMV,bandMHz:mhz ?? old.bandMHz)
        else {return}
        presets[id]=next
        if selected.members.contains(where:{$0.id==id}) {
            edit {plan in
                if let i=plan.members.firstIndex(where:{$0.id==id}) {plan.members[i].setup = .init(next)}
            }
        }
    }
    func editEdge(_ id:FleetBinding,_ body:(inout FleetPlan.Edge)->Void) {
        edit {plan in
            guard let i=plan.members.firstIndex(where:{$0.id==id}) else {return}
            var edge=plan.members[i].edge ?? .zero
            body(&edge)
            if edge.valid {plan.members[i].edge=edge}
        }
    }
    func reason(_ plan:FleetPlan) -> String? {
        if inUse(plan.id) {return nil}
        if plan.members.isEmpty {return L("Select one or more modules.")}
        if plan.members.contains(where:{$0.loadMask != nil && squareModules.contains($0.id)}) {
            return L("Turn off PFI 1 before selecting 50 Ω.")
        }
        do {try plan.validate()} catch {return error.scopeDescription}
        let load=usage(replacing:plan.id)
        if plan.timing == .sharedStart,load.trigger != nil {
            return L("PXI_Trig0 is in use.")
        }
        if plan.reservedBytes>FleetCoordinator.capacity-load.ramBytes {
            return L("Reduce the total RAM window for the active groups")
        }
        for m in plan.members {
            if let group=load.owners[m.id] {return L("{0} is in use by {1}.",m.id.label,group.name)}
            if operations[m.id] != nil {return L("{0} is busy.",m.id.label)}
            guard let row=rows.first(where:{$0.id==m.id}) else {return L("Reselect {0} after reconnection.",m.id.label)}
            if row.state != .ready || !row.referenceLocked {return L("Prepare {0} before starting.",m.id.label)}
            if let setup=m.setup,setup.preset != row.front {
                return L("Profile for {0} requires {1} mVpp, {2} MHz. Reset and initialize to apply.",m.id.label,setup.rangeMV,setup.bandMHz)
            }
            if !row.supports(plan,m) {
                if plan.buffer==nil {return L("{0} needs a fresh 1 Vpp, 20 MHz setup for Live.",m.id.label)}
                if row.liveRefPending {
                    return L("Run and stop rolling Live on {0} before switching to a local analog Buffer, or reset and prepare the module.",m.id.label)
                }
                if row.routeCapacity==0 {return L("Full-speed groups need the module-group driver.")}
                return L("Reset and prepare {0} for this trigger and segment count.",m.id.label)
            }
        }
        if let demand=plan.liveBytesPerSecond,demand>availablePayload(plan)+0.001 {
            return L("Reduce Live sample rates to fit the shared link.")
        }
        if !plan.routeAvailable(in:rows) {return L("This trigger route needs the module-group driver.")}
        return nil
    }

    #if PXIE_NATIVE_DESK
    // Only the explicit, disconnected initialization dialog uses this
    // setting. A software-trigger auto-start always uses the passive front.
    private func selectsHardwareBand(_ id:FleetBinding)->Bool {
        selected.buffer==nil && selected.members.contains {$0.id==id} &&
            rows.contains {$0.id==id && $0.state == .cold && $0.canChooseHardwareBand}
    }
    func chooseHardwareBand(_ id:FleetBinding,_ mhz:Int) {
        guard !reserved.contains(id),selectsHardwareBand(id),TomicFrontPreset.bands.contains(mhz) else {return}
        hardwareBands[id]=mhz
    }
    func initializationPreset(_ id:FleetBinding)->TomicFrontPreset {
        if selectsHardwareBand(id),let band=hardwareBands[id],
           let settings=TomicFrontPreset(rangeMV:1000,bandMHz:band) {return settings}
        return preset(id)
    }
    func initializeLive() async {
        let plan=selected
        let pins=Set(plan.members.map(\.id))
        let targets=rows.filter {pins.contains($0.id)}
        guard !busy,plan.buffer==nil,targets.count==pins.count,let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20),
              targets.allSatisfy({$0.state == .cold || ($0.state == .ready && $0.liveAvailable)}) else {return}
        let cold=targets.filter {$0.state == .cold}.map(\.id)
        guard !cold.isEmpty else {return}
        let generation=FleetNative.coordinator.generation
        request+=1
        for id in cold {operations[id]=L("Initializing…")}
        for id in cold {
            guard !Task.isCancelled,selected==plan,FleetNative.coordinator.generation==generation else {break}
            do {
                try await Task.detached(priority:.userInitiated) {
                    try FleetNative.initialize(id,preset:preset,generation:generation,passive:true) {_ in}
                }.value
            } catch {message=id.label+" · "+error.scopeDescription;break}
        }
        for id in cold {operations[id]=nil}
        request+=1
        await refresh(force:true)
    }

    func maintain(_ action:Maintenance,_ id:FleetBinding) {
        guard !reserved.contains(id),let row=rows.first(where:{$0.id==id}),
              action == .reset ? row.canReset : row.state == .cold else {return}
        request+=1
        let setup=initializationPreset(id)
        let check=scanState.task
        let generation=FleetNative.coordinator.generation
        lastIdle.removeAll {$0.id==id}
        operations[id]=action == .reset ? L("Resetting…"):L("Initializing…")
        message=nil
        Task {
            _=await check?.result
            guard FleetNative.coordinator.generation==generation else {
                operations[id]=nil
                return
            }
            do {
                let report:@Sendable (String)->Void = { [weak self = self] stage in
                    Task { @MainActor in
                        guard let self,self.operations[id] != nil else {return}
                        self.operations[id]=stage
                    }
                }
                let renewed=try await Task.detached(priority:.userInitiated) { () -> FleetBinding? in
                    if action == .initialize {
                        try FleetNative.initialize(id,preset:setup,generation:generation,progress:report)
                        return nil
                    }
                    return try FleetNative.reset(id,generation:generation)
                }.value
                if renewed != nil {message=L("Reselect {0} after reconnection.",id.label)}
            } catch {message=id.label+" · "+error.scopeDescription}
            operations[id]=nil
            request+=1
            await refresh()
        }
    }

    // One transient sealed ring per group, replaced at the next start.
    // The held frame can predate the oldest sample still in that ring.
    struct Freeze:Sendable {
        let id=UUID()
        let plan:FleetPlan
        let clips:[FleetBinding:DeskFeed.Clip]
        let live:FleetRecording

        init(_ data:FleetRecording,display:(FleetBinding,ScopeFrame)?)throws {
            live=data
            plan=data.plan
            let shared=data.plan.timing == .sharedStart
            let memories=shared ? data.tracks.map { $0.recording.memory }:[]
            var result=[FleetBinding:DeskFeed.Clip]()
            let visible=display.flatMap {id,frame in
                data.tracks.contains(where:{$0.id==id}) ? frame:nil
            }
            for track in data.tracks {
                let rec=track.recording
                let scales=rec.scale.map {s in rec.memory.activeInputs.map {s.scales[$0]}}
                let frame:ScopeFrame
                if let visible,track.id==display?.0 {
                    frame=visible
                } else {
                    guard let p=rec.memory.retained(with:memories) else {throw RollingMemory.invalid}
                    let start=shared ? visible?.startS.map {Int(($0*rec.memory.rate.samplesPerSecond).rounded())}:nil
                    let lower=Int(p.firstSample),upper=Int(p.endSample),d=p.samplesPerGroup
                    let width=min(visible?.count ?? 65536,upper-lower)
                    let first=start ?? (upper-width)
                    // Never pair a held trigger with a newer sample if the
                    // shared ring has already overwritten that interval.
                    guard width>=2,first>=lower,first<=upper-width else {continue}
                    let at=first/d,skip=first%d
                    let raw=try rec.memory.read(UInt64(at)..<UInt64(at+(width+skip+d-1)/d))
                    frame=try DeskFeed.decode([raw],card:rec.receipt.card,first:UInt64(at),
                        divisor:rec.memory.rate.divisor,paired:true,scales:scales,estimate:true,
                        position:p.groups.upperBound,live:true,physicalPorts:[track.id.port],
                        sampledInput:p.sampledInput,trimStart:skip,requested:width).frame
                }
                result[track.id]=DeskFeed.Clip(frame,scales:scales)
            }
            clips=result
        }
    }
    private var lastPages=[UUID:(FleetBinding,ScopeFrame)]()
    // The user's analysis width belongs to the group, not a DMA page or a run.
    private(set) var liveWindows=[UUID:Int]()
    func rememberLiveWindow(_ samples:Int,group:UUID) {liveWindows[group]=samples}
    private var stoppedPages=[UUID:Freeze]()
    @Published private(set) var keeping=Set<UUID>()
    func keepOnStop(_ enabled:Bool,group:UUID) {
        guard changingRate[group]==nil,let run=running[group],run.plan.buffer==nil else {return}
        if enabled {keeping.insert(group)} else {keeping.remove(group)}
    }
    func displayed(_ frame:ScopeFrame,card:FleetBinding,memory:RollingMemory) {
        let plan=selected
        guard running[plan.id]?.memories[card]===memory,frame.channels.count==memory.activeInputs.count,
              frame.metadata.details["sampledInput"]==memory.sampledInput.map(String.init),
              frame.metadata.details["physicalPort"]==String(card.port),
              frame.metadata.details["liveStride"]==nil,(2...1048576).contains(frame.count),
              frame.count.isMultiple(of:2),let dt=frame.intervalS,
              abs(dt*memory.rate.samplesPerSecond-1)<1e-6 else {return}
        lastPages[plan.id]=(card,frame)
    }
    var frozen:Freeze? {
        let plan=selected
        guard !inUse(plan.id),let page=stoppedPages[plan.id] else {return nil}
        // A termination change affects the next run, not the retained samples.
        if page.plan != plan {
            var next=plan
            guard next.members.count==page.plan.members.count else {return nil}
            for i in next.members.indices {next.members[i].loadMask=page.plan.members[i].loadMask}
            guard next==page.plan else {return nil}
        }
        return page
    }

    @Published private(set) var changingRate=[UUID:Set<FleetBinding>]()
    private func publishRate(_ run:any FleetPreview,initial:FleetPlan) {
        let updated=run.plan
        guard running[initial.id]===run,let i=groups.firstIndex(where:{$0.id==initial.id}),
              updated.id==initial.id,updated.members.map(\.id)==initial.members.map(\.id),
              updated.timing==initial.timing,updated.source==initial.source,updated.buffer==nil else {return}
        if groups[i] != updated {groups[i]=updated}
    }
    func switchRate(_ rate:RollingRate,on id:FleetBinding?=nil,in plan:FleetPlan,desk:DeskModel) {
        guard selected==plan,plan.buffer==nil,let run=running[plan.id] as? DeskRateRun,
              streamRates(plan,on:id).contains(rate),run.plan==plan,changingRate[plan.id]==nil,!keeping.contains(plan.id),
              desk.continuous==nil,!desk.liveSaving,!desk.sdStopping,
              id==nil || plan.source==nil || id==plan.source else {return}
        let finished=run.finished
        let pins=Set(plan.members.filter { member in
            (id==nil || plan.source != nil || member.id==id) &&
                !finished.contains(member.id) && member.rate != rate
        }.map(\.id))
        guard !pins.isEmpty else {return}
        var draft=plan
        for i in draft.members.indices where pins.contains(draft.members[i].id) {
            draft.members[i].rate=rate
            draft.members[i].windowMiB=max(rate.minimumWindowMiB,draft.members[i].windowMiB)
            guard let row=rows.first(where:{$0.id==draft.members[i].id}),row.supports(draft,draft.members[i]) else {
                message=SD200Plan.changed.scopeDescription
                return
            }
        }
        guard draft.reservedBytes-plan.reservedBytes<=FleetCoordinator.capacity-usage().ramBytes else {
            message=L("Reduce the total RAM window for the active groups")
            return
        }
        let start=DispatchTime.now().uptimeNanoseconds
        let previous=run.memories
        let peers=previous.filter {!pins.contains($0.key)}.mapValues {$0.progress.bytes}
        do {try run.change(draft,pins:pins)} catch {message=error.scopeDescription;return}
        pendingRates[plan.id]=draft
        changingRate[plan.id]=pins
        Task {
            defer {if running[plan.id]===run {pendingRates[plan.id]=nil;changingRate[plan.id]=nil}}
            var published=Set<FleetBinding>()
            while running[plan.id]===run {
                let current=run.plan
                let changed=Set(current.members.filter {pins.contains($0.id) && $0.rate==rate}.map(\.id))
                let fresh=changed.subtracting(published)
                if !fresh.isEmpty {
                    if let old=lastPages[plan.id],fresh.contains(old.0) {lastPages[plan.id]=nil}
                    desk.moveRollingOutputs(fresh)
                    published.formUnion(fresh)
                }
                let finished=run.finished
                if pins.isSubset(of:published.union(finished)) {
                    publishRate(run,initial:plan)
                    let rings=run.memories
                    if pins.allSatisfy({finished.contains($0) || (rings[$0]?.progress.retained ?? 0)>0}) {
                        if let failure=run.failures.first(where:{pins.contains($0.key)}) {
                            groupIssues[plan.id]=failure.key.label+" · "+failure.value
                        }
                        let log=Logger(subsystem:"com.allegro.pxiehost",category:"LiveRate")
                        let continuing=peers.allSatisfy {key,bytes in
                            rings[key]===previous[key] && (rings[key]?.progress.bytes ?? 0)>=bytes
                        }
                        for pin in pins {
                            guard let first=rings[pin]?.ackTimes.first,let last=previous[pin]?.ackTimes.last,
                                  first>=start,first>=last,last>0 else {continue}
                            let gap=(first-last)/1000,latency=(first-start)/1000
                            log.notice("Live P\(pin.port) divisor=\(rate.divisor) ackGapUS=\(gap) requestUS=\(latency) peersRetained=\(continuing)")
                        }
                        return
                    }
                }
                try? await Task.sleep(nanoseconds:5_000_000)
            }
        }
    }

    func start(outputs:DeskModel?=nil,onReady:(()->Void)?=nil) {
        let plan=selected
        let pins=squareModules.intersection(plan.members.map(\.id))
        guard !inUse(plan.id),reason(plan)==nil,
              pins.isEmpty || (plan.buffer==nil && outputs?.fleet===self) else {return}
        message=nil
        groupIssues[plan.id]=nil
        shown=nil
        stoppedPages[plan.id]=nil
        starting[plan.id]=plan
        request+=1
        let selectedIDs=Set(plan.members.map(\.id))
        lastIdle.removeAll {selectedIDs.contains($0.id)}
        Task { [prepare,check=scanState.task] in
            defer {
                outputs?.finishRollingTransfer(pins,commit:false)
                starting[plan.id]=nil
                pendingRates[plan.id]=nil
                changingRate[plan.id]=nil
                running[plan.id]=nil
                lastPages[plan.id]=nil
                if keeping.contains(plan.id) {keeping.remove(plan.id)}
                stopPending.remove(plan.id)
                request+=1
                Task {await refresh()}
            }
            do {
                _=await check?.result
                guard !stopPending.contains(plan.id) else {return}
                if !pins.isEmpty {
                    try await outputs?.releaseToRolling(pins)
                    guard !stopPending.contains(plan.id) else {return}
                }
                let run=try await Task.detached(priority:.userInitiated) {try prepare(plan)}.value
                guard run.plan==plan else {throw SD200Plan.changed}
                guard !stopPending.contains(plan.id) else {return}
                running[plan.id]=run
                starting[plan.id]=nil
                outputs?.finishRollingTransfer(pins,commit:true)
                // Attach the writer to this run before the first DMA block.
                onReady?()
                let result=try await Task.detached(priority:.userInitiated) {try run.acquire()}.value
                guard result.plan==run.plan else {throw SD200Plan.changed}
                if run is DeskRateRun {publishRate(run,initial:plan)}
                else if !result.plan.sameAcquisition(as:plan) {throw SD200Plan.changed}
                publishGeometry(result.plan)
                if case .live(let live)=result,!keeping.contains(plan.id) {
                    let display=lastPages[plan.id].flatMap {id,frame -> (FleetBinding,ScopeFrame)? in
                        guard let rate=result.plan.members.first(where:{$0.id==id})?.rate,
                              let dt=frame.intervalS,abs(dt*rate.samplesPerSecond-1)<1e-6 else {return nil}
                        return (id,frame)
                    }
                    stoppedPages[plan.id]=try await Task.detached(priority:.userInitiated) {
                        try Freeze(live,display:display)
                    }.value
                } else {
                    let item=retain(result)
                    if selected.id==plan.id && shown==nil {shown=item.id}
                }
                if !run.failures.isEmpty {
                    groupIssues[plan.id]=run.failures.map {$0.key.label+" · "+$0.value}.sorted().joined(separator:"\n")
                }
            } catch {groupIssues[plan.id]=plan.name+" · "+error.scopeDescription}
        }
    }
    #endif
    private func publishGeometry(_ updated:FleetPlan) {
        guard let i=groups.firstIndex(where:{$0.id==updated.id}),groups[i] != updated,
              updated.sameAcquisition(as:groups[i]) else {return}
        groups[i]=updated
    }
    func resize(_ memory:RollingMemory,on member:FleetBinding,size:Int) async throws {
        let plan=selected
        guard let run=running[plan.id],run.plan==plan,plan.buffer==nil,
              run.memories[member]===memory,!run.finished.contains(member) else {throw RollingMemory.invalid}
        let target=plan.source ?? member
        try await Task.detached(priority:.userInitiated) {try run.resize(target,size:size)}.value
        if running[plan.id]===run {publishGeometry(run.plan)}
    }
    func stop(_ id:UUID) {
        if starting[id] != nil {stopPending.insert(id)}
        running[id]?.stop(nil)
    }
    func stopAll() {
        #if PXIE_NATIVE_DESK
        for stop in referenceStops.values {stop.request()}
        #endif
        for id in starting.keys {stopPending.insert(id)}
        for run in running.values {run.stop(nil)}
    }
    // Session numbers distinguish identical names and sizes. Never renumber
    // on release or change a capture's plan or on-disk identity.
    private func retain(_ capture:FleetArchive,saved:URL?=nil)->Item {
        recordingNumber+=1
        let item=Item(number:recordingNumber,capture:capture,saved:saved)
        records.append(item)
        return item
    }
    func save(_ item:Item,to url:URL) {
        guard let i=records.firstIndex(where:{$0.id==item.id}),!records[i].saving else {return}
        let capture=item.capture
        records[i].saving=true
        Task {
            defer {if let i=records.firstIndex(where:{$0.id==item.id}) {records[i].saving=false}}
            do {
                try await Task.detached(priority:.utility) {_=try capture.export(url)}.value
                if let i=records.firstIndex(where:{$0.id==item.id}) {records[i].saved=url}
            } catch {message=error.scopeDescription}
        }
    }
    func open(_ url:URL,completion:((String?)->Void)?=nil) {
        guard !opening else {return}
        opening=true
        Task {
            defer {opening=false}
            do {
                let value=try await Task.detached(priority:.userInitiated) {
                    try FleetArchive.open(url)
                }.value
                shown=retain(value,saved:url).id
                completion?(nil)
            } catch {
                if let completion {completion(error.scopeDescription)}
                else {message=error.scopeDescription}
            }
        }
    }
    func release(_ item:Item) {
        records.removeAll {$0.id==item.id && !$0.saving}
        if recording==nil {shown=nil}
    }
}
#endif
