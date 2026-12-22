import SwiftUI
import AppKit

/// Inspect only our own transparent test window. A virtual bus and saved
/// numeric rows keep these tests separate from any installed DEXT.
@main @MainActor
enum DeskJumpChecks {
    typealias Place=DeskDeviceJump.Place
    static func main() async throws {
        let args=CommandLine.arguments
        guard args.count==4 || args.count==8 else {throw ScopeError("Expected output folder and two calibration files")}
        let folder=URL(fileURLWithPath:args[1],isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        _=NSApplication.shared
        let domain="Desk.JumpTest."+UUID().uuidString
        let store=UserDefaults(suiteName:domain)!
        defer {store.removePersistentDomain(forName:domain)}
        let lang=DeskLanguage(defaults:store,preferredLanguages:{["zh-Hans"]})
        typealias F=DeskBusFixture
        let ready=F.prepared(front:true)
        let tables=try ["A","B"].enumerated().map { i,card in
            try DeskTableFixture.emulate(URL(fileURLWithPath:args[i+2]),card:card,entry:ready[i+1].registryID)
        }
        let endpoints=[F.bridge()]+tables.enumerated().map { i,table in
            F.card(i+2,fields:ready[i+1].probe.merging(table.published){_,v in v})
        }
        let status=F.status(endpoints)
        var feed=F.feed(status)
        feed.cachedCalibration={name,_ in
            guard let table=tables.first(where:{$0.card==name}) else {throw SD200Plan.changed}
            return table
        }
        let desk=DeskModel(discovery:feed,streamLibrary:nil)
        await desk.refreshDevices(using:feed)
        desk.focusDevice(2,input:1)
        desk.devices.preferred = .dual
        let target=try SD200Target(status)
        guard let initial=desk.streamPlan(target) else {throw SD200Plan.changed}
        desk.selectStreamDuration(20,for:target,plan:initial)
        guard let plan=desk.streamPlan(target),let available=desk.duoRoutes(target,plan:plan) else {throw SD200Plan.changed}
        desk.selectDuoRoute(.analog,from:available,for:target,plan:plan)
        let snapshot=desk.devices.pair,request=desk.request
        precondition(snapshot.route == .analog && request.card=="B")
        let width=CGFloat(1130),height=CGFloat(735)
        let bounds=NSRect(x:0,y:0,width:width,height:height)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.isOpaque=false
        window.ignoresMouseEvents=true
        window.alphaValue=0
        window.appearance=NSAppearance(named:.darkAqua)
        let view=DeskWorkspace(desk:desk,language:lang)
            .frame(width:width,height:height).environment(\.colorScheme,.dark)
            .overlay(alignment:.bottomTrailing) {
                Text(verbatim:"OFFLINE  ·  SIMULATED PCI  ·  ARCHIVED TABLES")
                    .font(.caption.monospaced()).padding(4).background(.black).foregroundStyle(.orange)
            }
        let host=NSHostingView(rootView:view)
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        window.orderBack(nil)
        window.displayIfNeeded()
        func settle()async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:350_000_000)
            host.layoutSubtreeIfNeeded()
        }
        func snap(_ name:String)throws {
            guard let bitmap=host.bitmapImageRepForCachingDisplay(in:bounds) else {throw SD200Plan.changed}
            host.cacheDisplay(in:bounds,to:bitmap)
            guard let png=bitmap.representation(using:.png,properties:[:]),png.count>12000 else {throw SD200Plan.changed}
            try png.write(to:folder.appendingPathComponent(name+".png"),options:.withoutOverwriting)
        }
        func views(_ v:NSView)->[NSScrollView] {
            var all=v.subviews.flatMap{views($0)}
            if let sc=v as? NSScrollView,sc.bounds.height>500 {all.append(sc)}
            return all
        }
        func offsets()throws->(CGFloat,CGFloat) {
            let found=views(host).sorted{$0.bounds.width>$1.bounds.width}
            guard found.count>=2,found[0].bounds.width>700,(290...335).contains(found[1].bounds.width)
            else {throw ScopeError("Unexpected scroll views "+String(describing:found.map{$0.bounds}))}
            return (found[0].documentVisibleRect.minY,found[1].documentVisibleRect.minY)
        }
        var events=0
        func go(_ point:Place,_ n:Int,_ name:String)async throws -> (CGFloat,CGFloat) {
            let last=desk.devices.jump
            if args.count==8 {
                let fields=args[n+4].split(separator:",").compactMap{Double($0)}
                guard fields.count==2 else {throw ScopeError("Expected a local x,y point")}
                let click=NSPoint(x:fields[0],y:height-fields[1])
                guard bounds.contains(click),window.contentView===host,window.alphaValue==0,window.isVisible,
                      NSApp.windows.contains(where:{$0===window}) else {throw ScopeError("Test window unavailable")}
                for event:NSEvent.EventType in [.leftMouseDown,.leftMouseUp] {
                    events+=1
                    guard let mouse=NSEvent.mouseEvent(with:event,location:click,modifierFlags:[],
                          timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                          context:nil,eventNumber:events,clickCount:1,pressure:event == .leftMouseDown ? 1:0),
                          mouse.window===window else {throw ScopeError("Test event left the test window")}
                    NSApp.sendEvent(mouse)
                    try await Task.sleep(nanoseconds:26_000_000)
                }
            } else {desk.devices.jump=DeskDeviceJump(place:point)}
            try await settle()
            try snap(name)
            guard desk.devices.jump?.place==point,last != desk.devices.jump else {throw ScopeError("Missed "+name)}
            guard !desk.armed,!desk.sdDisconnected,desk.sdTransfer==nil,desk.request==request,desk.hardware==status,
                  desk.devices.selectedCard=="B",desk.devices.input==1,desk.devices.pair==snapshot
            else {throw ScopeError("Jump changed acquisition")}
            let current=try offsets()
            print(name,current)
            return current
        }
        try await settle()
        try snap("top")
        let original=try offsets()
        print("initial",original)
        let module=try await go(.module,0,"module")
        let controls=try await go(.controls,1,"actions")
        let threshold=try await go(.threshold,2,"threshold")
        let top=try await go(.overview,3,"overview")
        guard abs(module.0-original.0)>140, abs(module.1-original.1)<2,
              abs(controls.1-original.1)>40, abs(controls.0-module.0)<2,
              abs(threshold.1-controls.1)>140,abs(threshold.0-module.0)<2,
              abs(top.0-original.0)<1,abs(top.1-original.1)<1 else {throw ScopeError("Unexpected positions")}
        print("Navigation, trigger jump and unchanged input choices passed",events/2,"local clicks")
    }
}
