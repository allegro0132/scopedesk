import SwiftUI
import AppKit

@main @MainActor
enum DeskSignalActions {
    // No CG events or accessibility APIs. Operate the transparent test
    // window's own buttons and segmented controls only.
    static func main() async throws {
        _=NSApplication.shared
        let domain="ScopeDesk.Paths."+UUID().uuidString
        let defaults=UserDefaults(suiteName:domain)!
        defer {defaults.removePersistentDomain(forName:domain)}
        let lang=DeskLanguage(defaults:defaults,preferredLanguages:{["zh-Hans"]})
        for l in [ScopeLanguage.simplifiedChinese,.english] {
            lang.choose(l)
            try await checkJack(l)
            try await checkRanges(l)
            try await checkPlan(l)
            try await checkBus(l)
            for shared in [false,true] {
                try await check(l,shared:shared)
            }
            print("Signal paths ·",l,"· six tabs, both cards, three clock views, both timer sources and two source changes")
        }
    }

    static func clickWindow(_ point:NSPoint,window:NSWindow,host:NSView) async throws {
        for kind:NSEvent.EventType in [.leftMouseDown,.leftMouseUp] {
            guard window.isVisible,window.contentView===host,window.alphaValue==0,window.ignoresMouseEvents,
                  let ev=NSEvent.mouseEvent(with:kind,location:point,modifierFlags:[],
                    timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                    context:nil,eventNumber:1,clickCount:1,pressure:kind == .leftMouseDown ? 1:0),
                  ev.window===window else {throw ScopeError("Unexpected test window")}
            NSApp.sendEvent(ev)
            try await Task.sleep(nanoseconds:60_000_000)
        }
    }

    @MainActor final class JackEntry:ObservableObject {
        @Published var draft=DeskJackThreshold()
    }

    struct JackView:View {
        @ObservedObject var entry:JackEntry
        var body:some View {
            DeskJackComparator(card:"A",table:nil,draft:$entry.draft)
                .frame(width:690,height:294,alignment:.top)
        }
    }

    static func checkJack(_ language:ScopeLanguage) async throws {
        let entry=JackEntry()
        let host=NSHostingView(rootView:JackView(entry:entry))
        let bounds=NSRect(origin:.zero,size:host.fittingSize)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.isOpaque=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        window.orderBack(nil)
        func tap(_ x:CGFloat,_ y:CGFloat) async throws {
            try await Task.sleep(nanoseconds:100_000_000)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let p=NSPoint(x:x,y:bounds.height-y)
            guard bounds.contains(p) else {throw ScopeError("Outside TRIG test window")}
            try await clickWindow(p,window:window,host:host)
        }
        try await tap(115,10)
        guard entry.draft.fifty else {throw ScopeError("TRIG impedance")}
        try await tap(271,10)
        guard entry.draft.ac else {throw ScopeError("TRIG coupling")}
        try await tap(461,10)
        guard !entry.draft.rising else {throw ScopeError("TRIG edge")}
        try await tap(228,67)
        guard let p=entry.draft.selected,p>500,p<2400 else {throw ScopeError("TRIG positive")}
        try await tap(235,144)
        guard let n=entry.draft.selected,n < -500,n > -2400 else {throw ScopeError("TRIG negative")}
        entry.draft.automatic=false
        entry.draft.width="1000"
        try await tap(232,42)
        guard entry.draft.selected==1500,entry.draft.requestedReturn==2500 else {throw ScopeError("TRIG limit")}
        try await tap(648,10)
        guard entry.draft==DeskJackThreshold() else {throw ScopeError("TRIG reset")}
        print("TRIG buttons ·",language,"· both polarities, 50 ohms, AC, falling, rearm bound and reset")
    }

    static func checkRanges(_ language:ScopeLanguage) async throws {
        typealias F=DeskBusFixture
        let desk=DeskModel(streamLibrary:nil)
        let status=F.status([F.bridge(),F.card(2),F.card(3)])
        await desk.refreshDevices(using:F.feed(status))
        desk.focusDevice(2,input:1)
        let plan=DeskRangePlan(primary:.init(low:"-160",high:"430"),other:.init(low:"-900",high:"150"))
        guard let s=desk.rangeSelection,s.linked,s.name=="B1",s.currentMV==1000,
              plan.fit(linked:s.linked)?.smallest==2000 else {throw SD200Plan.changed}
        let host=NSHostingView(rootView:DeskRangePanel(desk:desk,selection:s,plan:plan))
        let bounds=NSRect(origin:.zero,size:host.fittingSize)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.isOpaque=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        window.orderBack(nil)
        func tap(_ x:CGFloat,_ y:CGFloat) async throws {
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            try await Task.sleep(nanoseconds:120_000_000)
            let p=NSPoint(x:x,y:y)
            guard bounds.contains(p) else {throw ScopeError("Range estimate is outside the test window")}
            try await clickWindow(p,window:window,host:host)
        }
        desk.sdDisconnected=true
        try await tap(263,157) // 0.5 Vpp cannot cover -900 mV.
        try await tap(652,35)
        guard desk.devices.b.rangeMV==1000,desk.sdDisconnected else {throw ScopeError("Insufficient headroom accepted")}
        try await tap(471,157) // 5 Vpp fits both. A preview alone must leave the ranges untouched.
        guard desk.devices.b.rangeMV==1000,desk.sdDisconnected else {throw ScopeError("Range preview changed the draft")}
        try await tap(652,35)
        guard desk.devices.b.rangeMV==5000,desk.devices.b.secondMV==5000,desk.devices.a.rangeMV==1000,
              !desk.sdDisconnected,desk.devices.selectedCard=="B",desk.devices.input==1,
              desk.hardware==status,!desk.armed,desk.sdTransfer==nil else {throw ScopeError("Range selection failed")}
        print("Range buttons ·",language,"· rejected 0.5 Vpp, previewed and selected 5 Vpp on B0 and B1")
    }

    static func checkBus(_ language:ScopeLanguage) async throws {
        typealias F=DeskBusFixture
        let desk=DeskModel(streamLibrary:nil)
        let status=F.status([F.bridge(),F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        await desk.refreshDevices(using:F.feed(status))
        desk.focusDevice(0)
        guard let map=DeskBusMap(desk.devices),map.linked,!map.connected else {throw SD200Plan.changed}
        let width:CGFloat=language == .english ? 698:928
        let host=NSHostingView(rootView:DeskBackplane(desk:desk,map:map).frame(width:width))
        let bounds=NSRect(origin:.zero,size:host.fittingSize)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.isOpaque=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        window.orderBack(nil)
        for i in 1...2 {
            for n in 0...2 {
                desk.focusDevice(0)
                try await Task.sleep(nanoseconds:125_000_000)
                host.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
                let p=NSPoint(x:width-51-CGFloat(2-n)*52,y:bounds.height-78-CGFloat(i)*72)
                try await clickWindow(p,window:window,host:host)
                guard desk.devices.selected==i,desk.devices.trigger==(n==2),desk.devices.input==(n==1 ? 1:0),
                      desk.devices.jump?.place == .module,desk.devices.edgeA.input==0,desk.devices.edgeB.input==1,
                      !desk.armed,!desk.sdDisconnected,desk.sdTransfer==nil,desk.hardware==nil else {
                    throw ScopeError("Incorrect connector on port \(i+1), item \(n)")
                }
            }
        }
        print("8379 buttons ·",language,"· all six connectors navigated without a handshake or trigger change")
    }

    struct EstimateButtons:View {
        @ObservedObject var desk:DeskModel
        let size:DeskRecordingSize
        let both:Bool
        let summary:Bool
        var body:some View {
            Group {
                if summary,let offer=desk.planOffer {
                    DeskHeldPlanView(desk:desk,offer:offer)
                } else if !summary,let editor=desk.planEditor("A") {
                    DeskKeepEstimate(editor:editor,both:both,size:size)
                } else {
                    Text(verbatim:"—")
                }
            }
            .frame(width:705,height:128)
        }
    }

    static func checkPlan(_ language:ScopeLanguage) async throws {
        typealias F=DeskBusFixture
        let desk=DeskModel(streamLibrary:nil)
        let legacy=F.status([F.bridge(),F.card(2,fields:["ProbeVersion":240]),
                             F.card(3,fields:["ProbeVersion":240])])
        let ready=F.status(F.prepared(front:true))
        let records=DeskRecordingSize.segments(.sixteen,.threeQuarters)
        let stream=DeskRecordingSize.stream(150)
        func view(_ size:DeskRecordingSize,_ summary:Bool)->EstimateButtons {
            .init(desk:desk,size:size,both:size==stream,summary:summary)
        }
        let host=NSHostingView(rootView:view(records,false))
        let bounds=NSRect(origin:.zero,size:host.fittingSize)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.isOpaque=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        window.orderBack(nil)
        func click(_ size:DeskRecordingSize,summary:Bool=false,apply:Bool=false) async throws {
            host.rootView=view(size,summary)
            try await Task.sleep(nanoseconds:140_000_000)
            host.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            let inset:CGFloat=apply ? (language == .english ? 145:110):38
            let point=NSPoint(x:bounds.width-inset,y:bounds.midY)
            try await clickWindow(point,window:window,host:host)
            guard !desk.armed,!desk.sdDisconnected,desk.sdTransfer==nil,
                  !desk.devices.pair.shared else {throw ScopeError("Plan performed an action")}
        }
        await desk.refreshDevices(using:F.feed(legacy))
        try await click(records)
        guard let pending=desk.planOffer,pending.plan.size==records,!pending.ready
        else {throw ScopeError("Keep plan failed")}
        try await click(records)
        guard desk.devices.jump?.place == .held else {throw ScopeError("Plan did not scroll")}
        try await click(stream)
        guard desk.planOffer?.plan.size==stream,!desk.usePlan(pending,discard:true)
        else {throw ScopeError("Replace plan failed")}
        try await click(stream,summary:true)
        guard desk.planOffer==nil else {throw ScopeError("Discard plan failed")}
        for size in [stream,records] {
            await desk.refreshDevices(using:F.feed(legacy))
            try await click(size)
            await desk.refreshDevices(using:F.feed(ready))
            guard let offer=desk.planOffer,offer.ready,offer.plan.size==size else {throw ScopeError("Not available")}
            try await click(size,summary:true,apply:true)
            guard desk.planOffer==nil,desk.hardware==ready,desk.devices.preferred==offer.plan.mode,
                  desk.devices.jump?.place == .module,desk.devices.selectedCard=="A",
                  desk.sdProfiles.isEmpty else {throw ScopeError("Plan not transferred")}
            if size==stream {
                guard desk.devices.pair.seconds==150 else {throw ScopeError("Duration was lost")}
            } else {
                guard desk.devices.segmentsA==DeskSegmentDraft(depth:.sixteen,origin:.threeQuarters)
                else {throw ScopeError("Segment settings were lost")}
            }
        }
        print("Plan buttons ·",language,"· keep, show, replace, discard, 150 s pair and 16 records on A")
    }

    static func check(_ language:ScopeLanguage,shared:Bool) async throws {
        typealias F=DeskBusFixture
        let desk=DeskModel(streamLibrary:nil)
        let state=F.status(F.prepared(front:true))
        await desk.refreshDevices(using:F.feed(state))
        guard let map=DeskSignalMap(desk.devices) else {throw SD200Plan.changed}
        let panel=DeskSignalPanel(desk:desk,map:map).environment(\.colorScheme,.dark)
        let host=NSHostingView(rootView:panel)
        let bounds=NSRect(origin:.zero,size:host.fittingSize)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.isOpaque=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        window.orderBack(nil)
        window.displayIfNeeded()
        try await Task.sleep(nanoseconds:180_000_000)
        host.layoutSubtreeIfNeeded()

        func controls()->[NSSegmentedControl] {
            var result:[NSSegmentedControl]=[]
            func walk(_ node:NSView) {
                if let c=node as? NSSegmentedControl,!c.isHidden {result.append(c)}
                for child in node.subviews {walk(child)}
            }
            walk(host)
            return result.sorted {
                let a=$0.convert($0.bounds,to:nil),b=$1.convert($1.bounds,to:nil)
                return a.midY==b.midY ? a.midX<b.midX:a.midY>b.midY
            }
        }
        // Every segment is as wide as the longest label. A row that needs more
        // than the sheet is squeezed here, but overflows and clips when presented.
        func checkFit() throws {
            for control in controls() {
                let area=control.convert(control.bounds,to:nil),needed=control.intrinsicContentSize.width
                guard area.width>=needed-0.5,area.minX>=21.5,area.maxX<=bounds.width-21.5 else {
                    throw ScopeError("\(language) signal picker needs \(needed) pt, has \(area.minX)...\(area.maxX) in a \(bounds.width) pt sheet")
                }
            }
        }
        try checkFit()
        func pick(_ index:Int,_ value:Int,count:Int) async throws {
            let items=controls()
            guard items.indices.contains(index),items[index].segmentCount==count,
                  items[index].window===window,window.alphaValue==0,
                  let target=items[index].target,let action=items[index].action else {
                throw ScopeError("Unexpected signal picker at \(index) with \(count) items")
            }
            let control=items[index]
            control.selectedSegment=value
            guard control.sendAction(action,to:target) else {throw ScopeError("Segment rejected")}
            try await Task.sleep(nanoseconds:80_000_000)
            host.layoutSubtreeIfNeeded()
            try checkFit()
            let now=controls()
            guard now.indices.contains(index),now[index].selectedSegment==value,
                  !desk.armed,!desk.sdDisconnected,desk.sdTransfer==nil,
                  desk.devices.edgeA.input==0,desk.devices.edgeB.input==1,desk.devices.sharedEdge.input==0
            else {throw ScopeError("Preview changed the model")}
        }
        let original=desk.devices.preferred
        try await pick(1,1,count:2)
        try await pick(2,0,count:2)
        try await pick(0,1,count:6)
        try await pick(1,1,count:2)
        try await pick(0,2,count:6)
        try await pick(0,3,count:6)
        try await pick(2,1,count:2)
        try await pick(2,0,count:2)
        try await pick(0,4,count:6)
        try await pick(0,5,count:6)
        try await pick(2,1,count:3)
        try await pick(2,2,count:3)
        try await pick(0,0,count:6)
        guard controls().count==3,controls()[1].selectedSegment==1,controls()[2].selectedSegment==0
        else {throw ScopeError("B input was forgotten")}
        try await pick(1,0,count:2)
        try await pick(2,1,count:2)
        if shared {try await pick(0,1,count:6)}
        guard desk.devices.preferred==original,!desk.devices.pair.shared else {throw SD200Plan.changed}
        let point=NSPoint(x:bounds.width-56,y:34)
        try await clickWindow(point,window:window,host:host)
        guard desk.devices.preferred==(shared ? .sharedInput:.hardware),
              desk.devices.sharedEdge.input==(shared ? 1:0),desk.devices.edgeA.input==(shared ? 0:1),
              desk.devices.input==1,desk.devices.selectedCard=="A",desk.devices.jump?.place == .module,
              !desk.armed,!desk.sdDisconnected,desk.sdTransfer==nil,!desk.devices.pair.shared,
              desk.hardware==state else {throw ScopeError("Signal map did not focus A1")}
    }
}
