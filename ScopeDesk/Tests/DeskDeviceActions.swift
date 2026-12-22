import SwiftUI
import AppKit

private struct DeskPresetTestEditor:View {
    @ObservedObject var desk:DeskModel
    let preferences:UserDefaults
    var body:some View {
        VStack(spacing:0) {
            DeskFrontGrid(desk:desk).frame(height:desk.draftOffer==nil ? 235:350,alignment:.top)
            if desk.draftOffer==nil,let memory=desk.presetSelection {
                DeskPresetBar(desk:desk,memory:memory,preferences:preferences)
            }
        }
    }
}

/// Exercise SwiftUI's real hit targets, without global input monitoring or
/// posting any system events. Only our transparent test window receives them.
@main @MainActor
enum DeskDeviceActions {
    static func main() async throws {
        _=NSApplication.shared
        for width:CGFloat in [725,945] {
            try await setup(width)
        }
    }

    static func setup(_ w:CGFloat) async throws {
        typealias F=DeskBusFixture
        let model=DeskModel(streamLibrary:nil)
        let state=F.status([F.bridge(),F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        await model.refreshDevices(using:F.feed(state))
        guard model.hardware==nil,model.frontRows.map(\.id)==["A","B"] else {throw SD200Plan.changed}
        let unique="ScopeDesk.actions."+UUID().uuidString
        let isolated=UserDefaults(suiteName:unique)!
        defer {isolated.removePersistentDomain(forName:unique)}
        let h:CGFloat=355
        let bounds=NSRect(x:0,y:0,width:w,height:h)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.isOpaque=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        let view=DeskPresetTestEditor(desk:model,preferences:isolated)
            .font(.system(size:12)).frame(width:w,height:h,alignment:.top)
            .background(DeskColor.panel).environment(\.colorScheme,.dark)
        let host=NSHostingView(rootView:view)
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        window.orderBack(nil)
        window.displayIfNeeded()
        try await Task.sleep(nanoseconds:180_000_000)
        host.layoutSubtreeIfNeeded()
        var events=0
        func tap(_ x:CGFloat,_ y:CGFloat) async throws {
            let point=NSPoint(x:x,y:h-y)
            guard window.contentView===host,window.alphaValue==0,window.isVisible,
                  NSApp.windows.contains(where:{$0===window}),bounds.contains(point) else {throw ScopeError("Test view unavailable")}
            for kind:NSEvent.EventType in [.leftMouseDown,.leftMouseUp] {
                events+=1
                guard let ev=NSEvent.mouseEvent(with:kind,location:point,modifierFlags:[],
                      timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                      context:nil,eventNumber:events,clickCount:1,pressure:kind == .leftMouseDown ? 1:0),
                      ev.window===window else {throw ScopeError("Test event left its owner")}
                NSApp.sendEvent(ev)
                try await Task.sleep(nanoseconds:26_000_000)
            }
            host.layoutSubtreeIfNeeded()
        }
        func check(_ pass:Bool,_ action:String) throws {
            guard pass else {throw ScopeError("Grid \(w) \(action) failed after \(events) events. \(model.frontRows.map{$0.preset.description})")}
        }
        func x(_ index:Int) -> CGFloat {
            let pitch=(w-296)/10
            return 47+(CGFloat(index)+0.5)*pitch-1.5
        }
        try await tap(x(3),34)
        try check(model.devices.a.rangeMV==500 && model.frontRows[0].range(1)==500,"linked")
        try await tap(w-42,50)
        try check(model.devices.a.independent,"unlock")
        try await tap(x(6),65)
        try check(model.devices.a.secondMV==5000 && model.devices.a.rangeMV==500,"CH1 range")
        try await tap(w-168,65)
        try check(model.devices.a.secondMHz==175 && model.devices.a.bandMHz==20,"CH1 bandwidth")
        try await tap(w-119,100)
        try check(model.devices.b.bandMHz==300 && model.frontRows[1].band(1)==300,"B0 bandwidth")
        try await tap(x(0),131)
        try check(model.devices.b.rangeMV==50 && model.devices.selectedCard=="B" && model.devices.input==1,"B1 low limit")
        try await tap(x(9),100)
        try check(model.devices.b.rangeMV==50000 && model.devices.input==0,"B0 high limit")
        try await tap(w-42,50)
        try check(!model.devices.a.independent && model.frontRows[0].range(1)==500 && model.frontRows[0].band(1)==20,"link")
        // Both pairs are linked. Sweep every target after unlinking them,
        // including the two ends of the scale on the compact window.
        try await tap(w-42,50)
        try await tap(w-42,116)
        try check(model.frontRows.allSatisfy(\.preset.separate),"independent channels")
        for (i,y) in [34.0,65.0,100.0,131.0].enumerated() {
            let expected=i<2 ? "A":"B",side=i%2
            for (j,mv) in TomicProfile.testRanges.enumerated() {
                let other=model.frontRows[1-i/2]
                try await tap(x(j),CGFloat(y))
                try check(model.devices.selectedCard==expected && model.devices.input==side &&
                          model.frontRows[i/2].range(side)==mv &&
                          model.frontRows[1-i/2]==other,"range \(expected)\(side) \(mv)")
            }
            for (j,mhz) in TomicFrontPreset.bands.enumerated() {
                let other=model.frontRows[1-i/2]
                try await tap(w-217+49*CGFloat(j),CGFloat(y))
                try check(model.frontRows[i/2].band(side)==mhz &&
                          model.frontRows[1-i/2]==other,"band \(expected)\(side) \(mhz)")
            }
        }
        let original=model.frontRows
        try check(model.devices.saved.isEmpty,"new preset store")
        try await tap(w-40,245)
        try check(model.presetSelection?.current==true && model.devices.saved.count==2,"save A and B")
        model.editFront(model.frontRows[0],input:0,.range(50))
        model.editFront(model.frontRows[1],input:1,.band(20))
        try check(model.presetSelection?.current==false && model.frontRows != original,"new drafts")
        try await Task.sleep(nanoseconds:130_000_000)
        host.layoutSubtreeIfNeeded()
        model.sdDisconnected=true
        // Derive the horizontal position from the localized title. Both
        // controls remain right-aligned in the narrow and wide test windows.
        let caption=L("Update both presets") as NSString
        let extent=caption.size(withAttributes:[.font:NSFont.systemFont(ofSize:11)]).width
        try await tap(w-extent-48,245)
        try check(model.presetSelection?.current==true && model.frontRows==original,"recall A and B")
        try check(!model.sdDisconnected && model.hardware==nil && !model.armed,"no capture")
        // Replace the virtual service without changing the PCI nodes.
        // Buttons must remain clickable after the auto-connect update.
        let previous=model.frontRows.map(\.preset)
        let active=F.status([F.bridge(),F.card(2,service:500),F.card(3,service:501)])
        await model.refreshDevices(using:F.feed(active))
        try check(model.draftOffer?.previous.presets==previous,"recoverable pair")
        try await Task.sleep(nanoseconds:160_000_000)
        host.layoutSubtreeIfNeeded()
        try await tap(w-40,20)
        try check(model.draftOffer==nil && model.frontRows.map(\.preset)==previous &&
                  !model.armed && !model.sdDisconnected && model.hardware==active,"restore draft")
        await model.refreshDevices(using:F.feed(state))
        try check(model.draftOffer != nil,"discardable pair")
        try await Task.sleep(nanoseconds:160_000_000)
        host.layoutSubtreeIfNeeded()
        let restore=L("Restore draft") as NSString
        let button=restore.size(withAttributes:[.font:NSFont.systemFont(ofSize:11)]).width
        try await tap(w-button-52,20)
        try check(model.draftOffer==nil && model.frontRows.map(\.preset.rangeMV)==[1000,1000] &&
                  model.devices.saved.count==2 && !model.sdDisconnected && model.hardware==nil,"discard draft")
        print("Front grid:",Int(w),"pt,",events/2,"in-process clicks, both cards linked and separate")
    }
}
