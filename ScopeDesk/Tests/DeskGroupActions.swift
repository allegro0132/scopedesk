import SwiftUI
import AppKit

/// Use an in-memory PCI topology, validated archive tables and the real
/// SwiftUI controls. No device command, extension or global event is used.
@main @MainActor enum DeskGroupActions {
    typealias F=DeskBusFixture

    struct Preview:View {
        @ObservedObject var desk:DeskModel
        let target:SD200Target
        var body:some View {
            if let draft=desk.groupEditor(target),let profile=desk.sdProfiles.first {
                DeskGroupPanel(desk:desk,target:target,draft:draft,profile:profile)
            }
        }
    }

    static func render(_ model:DeskModel,_ language:DeskLanguage,_ key:String,_ folder:URL,_ w:Int) async throws {
        let dest=folder.appendingPathComponent(key+".png")
        let h=983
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
        _=NSApplication.shared
        let domain="ScopeDesk.Groups."+UUID().uuidString
        let defaults=UserDefaults(suiteName:domain)!
        defer {defaults.removePersistentDomain(forName:domain)}
        let lang=DeskLanguage(defaults:defaults,preferredLanguages:{["zh-Hans"]})
        let folder=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let ready=F.prepared(front:true)
        let tables=try ["A","B"].enumerated().map { i,name in
            try DeskTableFixture.emulate(URL(fileURLWithPath:CommandLine.arguments[i+2]),card:name,entry:ready[i+1].registryID)
        }
        for l in [ScopeLanguage.simplifiedChinese,.english] {
            lang.choose(l)
            try await check(folder,lang,l == .english ? "en":"zh",ready,tables)
            print("SD200 ·",l,"· module selection, both slopes, 4 depths, 4 receipts, 68 threshold settings, no acquisition")
        }
    }

    static func check(_ folder:URL,_ lang:DeskLanguage,_ suffix:String,_ ready:[Endpoint],_ tables:[CalibrationReport]) async throws {
        let desk=DeskModel(streamLibrary:nil)
        var states=tables.enumerated().map { i,table in ready[i+1].probe.merging(table.published){_,v in v} }
        func status()->InstrumentStatus {
            F.status([ready[0]]+states.enumerated().map { F.card($0.offset+2,fields:$0.element) })
        }
        func feed(_ s:InstrumentStatus)->DeskDiscovery {
            var f=F.feed(s)
            f.cachedCalibration={ name,_ in
                guard let table=tables.first(where:{$0.card==name}) else {throw SD200Plan.changed}
                return table
            }
            return f
        }
        let initial=status()
        await desk.refreshDevices(using:feed(initial))
        let target=try SD200Target(initial)
        guard desk.hardware==initial,desk.devices.displaying,desk.sdProfiles.count==2,
              let a=desk.devices.list.firstIndex(of:target.cards[0]),let b=desk.devices.list.firstIndex(of:target.cards[1])
        else {throw ScopeError("Virtual front end missing")}
        desk.selectJack(a,input:1,trigger:false)
        desk.selectMethod(.sharedSteps,for:target)
        guard let original=desk.groupEditor(target),original.input==1,original.series,original.pass==1 else {
            throw ScopeError("Missing source for the first group")
        }
        desk.selectJack(b,input:0,trigger:false)
        guard desk.devices.selectedCard=="B",desk.groupEditor(target)==original,desk.triggerMarker?.source=="A1"
        else {throw SD200Plan.changed}
        desk.selectJack(a,input:0,trigger:true)
        guard desk.devices.trigger,desk.groupEditor(target)==original else {throw SD200Plan.changed}
        desk.selectJack(a,input:0,trigger:false)
        guard let first=desk.groupEditor(target),first.input==0 else {throw SD200Plan.changed}
        let bounds=NSRect(x:0,y:0,width:740,height:418)
        let host=NSHostingView(rootView:Preview(desk:desk,target:target).frame(width:740))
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
            let now=controls()
            guard now.indices.contains(index),now[index].selectedSegment==value,
                  !desk.armed,!desk.sdDisconnected,desk.sdTransfer==nil,
                  desk.devices.edgeA.input==0,desk.devices.edgeB.input==1,desk.devices.sharedEdge.input==0
            else {throw ScopeError("Preview changed the model")}
        }
        try await pick(0,1,count:2)
        try await pick(1,1,count:2)
        for (index,depth) in first.depths.enumerated() {
            try await pick(2,index,count:4)
            guard let current=desk.groupEditor(target),current.depth==depth,current.source=="A1",!current.rising,
                  let plan=current.plan(target) else {throw ScopeError("Capture depth")}
            let args=try plan.arguments(before:initial,folder:folder)
            guard args.first==(depth == .two ? PairedAnalogTrial.command:
                depth == .four ? PairedAnalogTrial.seriesCommand:PairedAnalogTrial.burstCommand)
            else {throw ScopeError("Capture command")}
        }
        try await pick(2,1,count:4)
        guard let active=desk.groupEditor(target) else {throw SD200Plan.changed}
        desk.changeGroup(target,active) {$0.allowMore=false}
        guard let once=desk.groupEditor(target),let single=once.plan(target),
              try single.arguments(before:initial,folder:folder).first==PairedAnalogTrial.burstCommand
        else {throw ScopeError("Final group")}
        desk.changeGroup(target,once) {$0.allowMore=true}
        for input in 0...1 {
            for slope in [true,false] {
                for level in stride(from:-40,through:40,by:5) {
                    var d=active
                    d.input=input;d.rising=slope
                    d.choose(DeskGroupDraft.position(Double(level)))
                    guard d.mv==level,let choice=d.choice,let p=d.plan(target),
                          TomicStepScale(desk.sdProfiles[0],choice:choice,fullRate:true) != nil,
                          try p.arguments(before:initial,folder:folder).suffix(3).elementsEqual(choice.arguments)
                    else {throw ScopeError("Selector calibration")}
                }
            }
        }
        desk.changeGroup(target,active){$0.choose(DeskGroupDraft.position(15))}
        guard let edit=desk.groupEditor(target),edit.input==1,edit.mv==15,!edit.rising,
              desk.triggerMarker==DeskTriggerMarker(card:"A",input:1,rising:false),
              let map=DeskSignalMap(desk.devices),map.initial.path == .reference,map.initial.input(in:desk.devices)==1
        else {throw ScopeError("Sender path")}
        try await render(desk,lang,"group-1-"+suffix,folder,1130)
        var pickMap=map.initial
        pickMap.chooseInput(0)
        guard desk.signalMenu(map,choice:pickMap) == .sharedSteps,
              desk.showSignalSettings(map,choice:pickMap,mode:.sharedSteps),
              desk.groupEditor(target)?.input==0,desk.devices.input==0,desk.groupEditor(target)?.mv==15
        else {throw ScopeError("Map source selection")}
        desk.selectMethod(.sharedInput,for:target)
        guard desk.groupEditor(target)==nil,desk.devices.groupDraft==nil,desk.devices.preferred == .sharedInput,
              desk.signalMenu(map,choice:pickMap) == .sharedInput else {throw ScopeError("Mode selection")}
        desk.selectMethod(.sharedSteps,for:target)
        for n in 1...4 {
            let before=status(),now=try SD200Target(before)
            guard let d=desk.groupEditor(now),d.number==n,d.series,d.depth == .four,
                  d.depths.count==(n==1 ? 4:1),let plan=d.plan(now),
                  try plan.arguments(before:before,folder:folder).suffix(4).first==String(n)
            else {throw ScopeError("Invalid series slot")}
            if n>1 {
                desk.changeGroup(target,active) {$0.input=1}
                desk.changeGroup(now,d) {$0.depth = .eight}
                desk.selectMethod(.sharedInput,for:now)
                guard desk.groupEditor(now)==d else {throw ScopeError("Stale editor")}
                if n==2 {try await render(desk,lang,"group-2-"+suffix,folder,1350)}
            }
            let choice=FullTriggerChoice(key:[4,65,33,66][n-1])!
            for i in 0...1 {
                let data=PairedAnalogTrial.fields(i,phase:4,pages:212,transfers:2756+i,preset:1000,trigger:choice,burst:true)
                states[i].merge(data) {_,v in v}
                let start=n*1_000_000_000+i*997
                states[i]["JointPass"]=n
                states[i]["JointArchived"]=1
                states[i]["JointPrevious"]=states[i]["JointLast"] ?? 0
                states[i]["JointFirst"]=start
                states[i]["JointLast"]=start+77_033_009+i
            }
            let after=status()
            await desk.refreshDevices(using:feed(after))
            let next=try SD200Target(after)
            guard desk.devices.groupDraft==nil,desk.hardware==after,!desk.armed,!desk.sdDisconnected,
                  desk.triggerMarker?.source==(n<4 ? "A"+String(choice.input):nil),
                  desk.sdTransfer==nil,desk.groupEditor(next)?.choice==(n<4 ? choice:nil)
            else {throw ScopeError("Unexpected state after group "+String(n))}
        }
    }
}
