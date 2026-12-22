import AppKit
import SwiftUI
import IOKit

/// Explicit, read-only, off-screen integration check. Do not include it in
/// the offline suite. Only desk-link, published calibration-cache replies
/// and macOS registration listings are read. Simulate sleep and wake to
/// check immediate invalidation, renewed proof and selection retention.
@main @MainActor
enum DeskLiveScan {
    /// All IDs that can invalidate a session must be covered by one of
    /// the actual IOKit notification classes, including the PLX bridge.
    static func checkNotificationClasses(_ binding:DeskBinding) throws {
        let ids=Set(binding.nodes.flatMap { [$0.registryID,$0.switchID,$0.serviceID].compactMap { $0 } })
        guard ids.count>=4 else {throw ScopeError("Incomplete chassis identity")}
        for id in ids {
            let entry=IOServiceGetMatchingService(kIOMainPortDefault,IORegistryEntryIDMatching(id))
            guard entry != 0 else { throw ScopeError("Chassis changed while checking hot plug coverage") }
            defer { IOObjectRelease(entry) }
            guard DeskHotplug.classes.contains(where:{IOObjectConformsTo(entry,$0) != 0}) else {
                throw ScopeError("A chassis member is outside the IOKit notification classes")
            }
        }
        print("Hot plug classes cover",ids.count,"registry entries")
    }

    static func render(_ model:DeskModel, to dest:URL) async throws {
        let key = "ScopeDesk live device panel"
        guard dest.pathExtension == "png", !FileManager.default.fileExists(atPath:dest.path)
        else { throw ScopeError("Choose a new .png file.") }
        let suite = "ScopeDesk.LiveScan." + UUID().uuidString
        let store = UserDefaults(suiteName:suite)!
        defer { store.removePersistentDomain(forName:suite) }
        let language = DeskLanguage(defaults:store,preferredLanguages:{["zh-Hans"]})
        let w=1350, h=842
        let view = DeskWorkspace(desk:model,language:language)
            .frame(width:CGFloat(w),height:CGFloat(h))
            .environment(\.colorScheme,.dark)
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
        try png.write(to:dest,options:.withoutOverwriting)
        window.contentView = nil
        window.close()
    }

    static func main() async throws {
        let args = CommandLine.arguments
        guard (2...3).contains(args.count), let expected = args.dropFirst().first,
              ["linked", "inventory"].contains(expected) else {
            throw ScopeError("Select linked or inventory for the connected SD200.")
        }
        _ = NSApplication.shared
        let model = DeskModel()
        let original = model.page.id
        let watch = Task { await model.watchDevices() }
        defer { watch.cancel() }
        func until(_ test: () -> Bool) async throws {
            for _ in 0..<640 {
                if test() { return }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
            throw ScopeError("Timed out in \(model.devices.state)")
        }
        try await until { model.devices.checkedAt != nil && model.deviceRead == nil && !model.waitingForDevice }
        let initial = model.devices.observation
        if initial.state.needsDriverInfo {
            try await until { model.driverLookup==nil }
            guard initial==model.devices.observation,model.driverCheck != .idle,model.driverCheck != .checking else {
                throw ScopeError("Extension state not settled")
            }
            if case .observed(let entries)=model.driverCheck {
                for row in entries {print("Registration",row.build,row.state)}
            } else {print("No verified registration info")}
        } else if model.driverCheck != .idle {throw ScopeError("Unneeded diagnostic on a linked pair")}
        if let status=initial.trusted,let target=try? SD200Target(status) {
            guard model.sdProfiles.count==target.tables else {throw ScopeError("Cached table validation failed")}
        }
        let nodes = initial.endpoints
        let version = nodes.compactMap { $0.probe["ProbeVersion"] }
        print("Observed \(nodes.count) endpoints, driver \(version), state \(initial.state)")
        guard model.watchToken != nil, nodes.count == 3, initial.status?.controllers?.count == 1,
              initial.status?.cards.map(\.port) == [2, 3], initial.status?.cards.map(\.channels) == [2, 2],
              model.devices.displaying, model.request.source == .device, model.devices.selectedCard != nil,
              model.hardware == initial.trusted, model.devices.state.linked == (expected == "linked"),
              (initial.trusted != nil) == (expected == "linked") else {
            throw ScopeError("Unexpected SD200 topology, source or trust state")
        }
        guard let binding=initial.binding else {throw ScopeError("Missing observed chassis")}
        try checkNotificationClasses(binding)
        if let installed = initial.installed {
            print("PXIeHost build",installed.number,"advertised interface",installed.linkVersion.map(String.init) ?? "none")
        }
        if args.count == 3 { try await render(model,to:URL(fileURLWithPath:args[2])) }
        model.focusDevice(0)
        guard let graph=DeskBusMap(model.devices),graph.linked,graph.switchKnown,graph.unplaced==0,
              graph.connected==(initial.trusted != nil),binding.otherTunnelFunctions==0 else {
            throw ScopeError("8379 switch or driver state inconsistent")
        }
        if args.count==3 {
            let file=URL(fileURLWithPath:args[2]).deletingPathExtension().appendingPathExtension("ports.png")
            try await render(model,to:file)
        }
        let originalEdges=[model.devices.edgeA,model.devices.edgeB,model.devices.sharedEdge]
        for port in [2,3] {
            guard model.showBusInput(graph,port:port,input:0,trigger:true),
                  let jack=DeskTriggerJack(model.devices),jack.card==(port==2 ? "A":"B"),
                  model.rangeSelection==nil,model.frontRows.isEmpty,
                  (model.currentJackTable(jack) != nil)==model.sdProfiles.contains(where:{$0.card==jack.card}),
                  !model.armed,!model.sdDisconnected,model.sdTransfer==nil else {throw ScopeError("Wrong TRIG jack")}
            if port==3,args.count==3 {
                let url=URL(fileURLWithPath:args[2]).deletingPathExtension().appendingPathExtension("trig.png")
                try await render(model,to:url)
            }
            model.showSampleInput(0,from:jack)
            guard model.devices.selectedCard==jack.card,!model.devices.trigger,
                  DeskTriggerJack(model.devices)==nil,model.devices.observation==initial,
                  [model.devices.edgeA,model.devices.edgeB,model.devices.sharedEdge]==originalEdges
            else {throw ScopeError("Preview changed the arm source")}
            model.focusDevice(0)
        }
        print("TRIG preview opened on both ports without changing trigger drafts or connection.")
        guard model.showBusInput(graph,port:3,input:1),model.devices.selectedCard=="B",
              model.devices.input==1,!model.armed,!model.sdDisconnected,model.sdTransfer==nil else {
            throw ScopeError("Controller did not select B1")
        }
        let bridge = model.devices.list[0], receiver = model.devices.list[2]
        guard model.showModule(0,binding:binding,endpoint:bridge),
              model.showBusInput(graph,port:3,input:0,trigger:true),
              model.showModule(0,binding:binding,endpoint:bridge),
              model.showModule(2,binding:binding,endpoint:receiver),
              model.devices.selectedCard=="B", model.devices.input==1, !model.devices.trigger,
              model.devices.observation==initial, !model.armed, !model.sdDisconnected,
              model.sdTransfer==nil, [model.devices.edgeA,model.devices.edgeB,model.devices.sharedEdge]==originalEdges
        else {throw ScopeError("B1 did not survive TRIG and controller navigation")}
        print("8379 switch matched. Compatible drivers",graph.services,"of 2. B1 retained through TRIG and bridge navigation.")
        let map=DeskSignalMap(model.devices)
        guard (map != nil)==model.devices.offlinePair else {throw ScopeError("Incorrect diagram availability")}
        if let map {
            for path in DeskSignalChoice.Path.allCases {
                for slot in DeskSignalChoice.Slot.allCases {
                    let choice=DeskSignalChoice(path:path,slot:slot)
                    guard model.signalIndex(map,choice:choice)==(choice.card=="A" ? 1:2),
                          initial.trusted != nil || model.signalMenu(map,choice:choice)==nil else {
                        throw ScopeError("Signal map followed a stale driver")
                    }
                }
            }
            print("Signal paths matched both ports with",initial.trusted == nil ? "inventory-only settings":"a verified host")
        }
        if let stopped=DeskJointHalt(initial),stopped.group>1,stopped.preArm || stopped.readback != nil {
            guard let match=model.jointMatch,match.historyOnly,match.groups==stopped.group-1,
                  let root=DeskStreamSession.library,model.hardware==nil,!model.armed,
                  !model.canReadCache,model.sdProfiles.isEmpty else {
                throw ScopeError("Stopped session was not read-only")
            }
            let hits=DeskJointSession.candidates(in:root,for:match)
            print("Stopped group",stopped.group,"prior verified headers",
                  DeskJointSession.ordered(hits,for:match)?.map(\.group) ?? [])
        }
        if initial.state == .incompatible || initial.state == .noService || initial.state == .cold {
            guard let editor=model.planEditor("B") else {throw ScopeError("No plan for the observed pair")}
            editor.store(false,.segments(.eight,.half))
            guard let held=model.planOffer,!held.ready,held.plan.cards=="B",!model.usePlan(held),
                  !model.armed,!model.sdDisconnected,model.sdTransfer==nil else {throw ScopeError("Unsafe plan")}
            guard let second=model.planEditor("B") else {throw ScopeError("Missing plan")}
            second.store(true,.stream(150))
            guard let active=model.planOffer,!active.ready,active.plan.both,!model.usePlan(held,discard:true),
                  model.usePlan(active,discard:true),model.planOffer==nil,!model.armed,!model.sdDisconnected,
                  model.sdTransfer==nil,model.devices.observation==initial else {throw ScopeError("Stale plan")}
            print("Matched real controller, A and B for two volatile plans. No hardware action.")
        }
        if let status=initial.trusted,let target=try? SD200Target(status) {
            if let match=model.jointMatch,let library=DeskStreamSession.library,!match.latest.isEmpty {
                let hits=DeskJointSession.candidates(in:library,for:match)
                guard let ordered=DeskJointSession.ordered(hits,for:match),
                      ordered.last?.series==match.latest,model.devices.observation==initial else {
                    throw ScopeError("No verified current group in the live library")
                }
                print("Linked group headers",ordered.map{$0.series[0].number})
            }
            if let n=target.nextDuoRound {
                model.selectMethod(.dual,for:target)
                guard target.actions(seconds:model.sdSeconds)==[.duo],
                      let plan=model.streamPlan(target),plan.both,plan.seconds==20,plan.presets.count==1,
                      !plan.sharedAvailable,let options=model.duoRoutes(target,plan:plan),
                      options.route == .independent,options.allowed == [.independent],!model.armed,
                      !model.sdDisconnected,model.duoMatch?.round==n-1
                else {throw ScopeError("Invalid drive options for a repeated pair")}
                model.selectDuoRoute(.pulse,from:options,for:target,plan:plan)
                guard model.duoRoutes(target,plan:plan)==options else {throw SD200Plan.changed}
                print("Independent pair prepared for manual pass",n)
            } else if target.frontTests==2,target.actions(seconds:model.sdSeconds).contains(.duo) {
                let preferred=model.devices.preferred,original=model.devices.pair
                model.selectMethod(.dual,for:target)
                guard let base=model.streamPlan(target),base.both,base.offers(20) else {throw SD200Plan.changed}
                model.selectStreamDuration(20,for:target,plan:base)
                guard let plan=model.streamPlan(target),plan.seconds==20,
                      let options=model.duoRoutes(target,plan:plan),options.tablesAvailable,
                      options.allowed.contains(.pulse) else {throw SD200Plan.changed}
                model.selectDuoRoute(.pulse,from:options,for:target,plan:plan)
                guard model.devices.pair.route == .pulse,!model.armed,!model.sdDisconnected,
                      model.sdTransfer==nil,model.devices.observation==initial else {throw SD200Plan.changed}
                if args.count==3 {
                    let file=URL(fileURLWithPath:args[2]).deletingPathExtension().appendingPathExtension("pulse.png")
                    try await render(model,to:file)
                }
                model.selectStreamDuration(base.seconds==20 ? 8:base.seconds,for:target,plan:plan)
                model.selectDuoRoute(.pulse,from:options,for:target,plan:plan)
                guard model.devices.pair.route == .independent,!model.armed,!model.sdDisconnected,
                      model.sdTransfer==nil,model.devices.observation==initial else {throw SD200Plan.changed}
                model.devices.preferred=preferred
                model.devices.pair=original
                print("Connected front ends, 20 s PXI_Trig0 draft, stale route rejected on duration change")
            }
            if target.actions(seconds:0).contains(.joint),let draft=model.sharedDraft(target) {
                let preferred=model.devices.preferred
                model.selectMethod(.sharedSteps,for:target)
                guard let current=model.groupEditor(target),current==draft,
                      model.triggerMarker?.source==draft.source,!model.armed,!model.sdDisconnected,
                      model.sdTransfer==nil,model.devices.observation==initial else {
                    throw ScopeError("Trigger selection changed connected hardware")
                }
                if args.count==3 {
                    let file=URL(fileURLWithPath:args[2]).deletingPathExtension().appendingPathExtension("setup.png")
                    try await render(model,to:file)
                }
                model.selectJack(2,input:1,trigger:false)
                guard model.groupEditor(target)==draft,model.devices.selectedCard=="B",
                      model.triggerMarker?.source==draft.source,model.devices.observation==initial else {
                    throw ScopeError("B1 altered the trigger source")
                }
                model.devices.preferred=preferred
                print("Shared trigger draft",draft.source,draft.number,"of",JointSeriesPass.limit)
            }
        }
        model.sdDisconnected = true
        model.confirmSingle = true
        NSWorkspace.shared.notificationCenter.post(name:NSWorkspace.willSleepNotification, object:nil)
        try await until { model.devicesSleeping }
        if let map,model.signalIndex(map,choice:map.initial) != nil {throw ScopeError("Signal map active during sleep")}
        guard !model.sdDisconnected,!model.confirmSingle,model.hardware==nil,!model.canReadCache,
              model.sdProfiles.isEmpty,model.deviceRead==nil,model.deviceDebounce==nil
        else {throw ScopeError("Active device state survived sleep")}
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object:nil)
        NotificationCenter.default.post(name:NSApplication.didBecomeActiveNotification, object:NSApp)
        try await until { !model.sdDisconnected && !model.confirmSingle }
        try await Task.sleep(nanoseconds: 420_000_000)
        try await until { model.deviceRead == nil && !model.waitingForDevice }
        guard model.devices.selectedCard == "B", model.devices.input == 1,
              model.devices.observation == initial, model.page.id == original,
              !model.locked, !model.armed, !model.sdDisconnected, !model.confirmSingle else {
            throw ScopeError("Wake/activation changed the session")
        }
        if let live=initial.trusted,DuoRecording.committed(live.cards.map(\.probe)) {
            guard let match=model.duoMatch,model.jointMatch==nil,let library=model.streamLibrary else {
                throw ScopeError("Completed pair did not offer stream playback")
            }
            let entries=await Task.detached { DeskDuoSession.candidates(in:library,for:match) }.value
            guard entries.count==1,let record=entries.first,record.nominalRange(1) != nil,
                  let span=record.nominalSpan(record.pages) else {
                throw ScopeError("No unique continuous capture for both connected services")
            }
            if let start=record.index.timing.start,start.pulses==1 {
                guard let trace=record.pulse,start.waitAfterBArmUS==trace.waitUS,
                      trace.lanes.map(\.card)==["A","B"],trace.lanes.allSatisfy({
                          $0.stoppedBytes==nil && $0.quietUS[2]<=trace.pulseUS && $0.advancedUS[0]>=trace.pulseUS
                      }) else {throw ScopeError("Missing shared pulse observations")}
                print("Verified host start in microseconds",trace.pulseUS,trace.waitUS,trace.endUS)
            } else if record.pulse != nil {throw ScopeError("Unexpected pulse on another start route")}
            model.openDuo(record,card:"B",page:record.pages)
            for _ in 0..<3000 where model.busy {try await Task.sleep(nanoseconds:30_000_000)}
            guard !model.busy,let item=model.sdRecording,record.accepts(item),item.section=="B",
                  model.sdPage==record.pages,model.devices.observation==initial,!model.armed else {
                throw ScopeError(model.error ?? "Last page of card B could not be opened")
            }
            model.openSD200(section:"A")
            try await until { !model.busy }
            guard model.sdRecording?.section=="A",model.sdPage==record.pages,!model.armed,
                  model.devices.observation==initial,model.sdTransfer==nil else {
                throw ScopeError("Could not keep the paired stream position")
            }
            print("Verified dual stream, B → A at page",record.pages,span)
            if match.round>1 {
                guard let history=model.sdDuoHistory,history.current(model.sdRecording)==match.round,
                      history.entries.map({$0.match.round})==Array(1...match.round) else {
                    throw ScopeError("Could not link previous closed pairs")
                }
                let before=model.viewport
                for n in [1,match.round] {
                    model.openSD200(duoRound:n)
                    try await until { !model.busy }
                    guard history.current(model.sdRecording)==n,model.sdDuoHistory==history,
                          model.sdRecording?.section=="A",model.sdPage==record.pages,
                          model.viewport.bounds==before.bounds,model.devices.observation==initial,
                          model.sdTransfer==nil,!model.armed else {throw ScopeError("Run switch changed live state")}
                }
                print("Verified live history",history.entries.count,"last → first → last, same A page")
            }
        }
        watch.cancel()
        await watch.value
        guard model.watchToken == nil, model.deviceReadToken == nil, model.deviceDebounce == nil,
              model.driverLookup == nil,model.driverCheck == .idle else {
            throw ScopeError("Discovery did not shut down")
        }
        print("Real PCI inventory, automatic device page, B1 selection, simulated sleep, wake + activation and shutdown passed")
    }
}
