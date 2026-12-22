import AppKit
import SwiftUI

/// Explicit local library test. No IOKit watcher, active host or capture.
@main @MainActor
enum DeskLibraryChecks {
    static func image<V:View>(_ view:V,_ folder:URL,_ name:String,_ width:Int,_ height:Int) async throws {
        let bounds=NSRect(x:0,y:0,width:width,height:height)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        defer {window.contentView=nil;window.close()}
        let root=view.frame(width:bounds.width,height:bounds.height)
            .background(DeskColor.background).environment(\.colorScheme,.dark).tint(DeskColor.accent)
        let host=NSHostingView(rootView:root)
        window.contentView=host
        host.frame=bounds
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds:230_000_000)
        host.layoutSubtreeIfNeeded()
        guard let rep=host.bitmapImageRepForCachingDisplay(in:bounds) else {throw SD200Recording.invalid}
        host.cacheDisplay(in:bounds,to:rep)
        guard let png=rep.representation(using:.png,properties:[:]),png.count>5000 else {throw SD200Recording.invalid}
        try png.write(to:folder.appendingPathComponent(name+".png"),options:.withoutOverwriting)
    }

    /// Copy only reviewed settings into a virtual pair. All operations
    /// here use a synthetic status, even when replaying a real file.
    static func drafts(_ model:DeskModel,_ language:DeskLanguage,_ output:URL) async throws {
        typealias Bus=DeskBusFixture
        let chassis=Bus.status([Bus.bridge(),Bus.card(2),Bus.card(3)])
        await model.refreshDevices(using:Bus.feed(chassis))
        model.showDevices()
        guard model.devices.state == .cold,let before=model.recordedOffer,before.same,
              before.inputs.inputs.count==2 else {throw ScopeError("Missing front-end comparison")}
        let saved=model.devices.saved
        model.editFront(before.rows[0],input:0,.range(5000))
        guard let changed=model.recordedOffer,!changed.same,
              !model.useRecordedInputs(before),model.devices.a.rangeMV==5000 else {throw SD200Plan.changed}
        model.editFront(changed.rows[1],input:1,.band(175))
        guard let offer=model.recordedOffer,!model.useRecordedInputs(changed),model.devices.b.bandMHz==175 else {
            throw SD200Plan.changed
        }
        try await image(DeskWorkspace(desk:model,language:language),output,"draft-test",1130,735)
        model.sdDisconnected=true
        model.confirmSingle=true
        model.verifyAfterWake=true
        precondition(!model.useRecordedInputs(offer))
        model.verifyAfterWake=false
        guard model.useRecordedInputs(offer),model.recordedOffer?.same==true,
              !model.sdDisconnected,!model.confirmSingle,!model.armed,model.sdTransfer==nil,
              model.devices.saved==saved,model.hardware==chassis,model.sdProfiles.isEmpty else {
            throw ScopeError("Draft recall changed a preset, authorization or device status")
        }
        guard let same=model.recordedOffer,!model.useRecordedInputs(same) else {throw SD200Plan.changed}
        let next=Bus.status([Bus.bridge(),Bus.card(2,service:202),Bus.card(3,service:203)])
        await model.refreshDevices(force:true,using:Bus.feed(next))
        precondition(!model.useRecordedInputs(offer))
        model.returnFromDevices()
        guard model.sdRecording?.section=="AB3" else {throw ScopeError("Draft edit replaced replay")}
        print("Recalled four settings on simulated PCI, rejected stale drafts and cleared both confirmations")
    }

    static func main() async throws {
        guard CommandLine.arguments.count==3 else {exit(2)}
        let output=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let root=URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true).resolvingSymlinksInPath()
        _=NSApplication.shared
        let started=Date()
        let entries=await Task.detached(priority:.userInitiated) {DeskLocalPair.library(root)}.value
        print("Read-only library",entries.count,"groups in",Date().timeIntervalSince(started),"s")
        for row in entries {print("v\(row.version)",row.streaming ? "stream":"joint",row.count)}
        guard let stream=entries.first(where:{$0.streaming && $0.count==4}),
              let joint=entries.first(where:{!$0.streaming && $0.count==4}),
              Set(entries.map(\.id)).count==entries.count,
              zip(entries,entries.dropFirst()).allSatisfy({$0.date >= $1.date}) else {
            throw ScopeError("Expected one four-run stream and one four-run segmented session")
        }
        let suite="ScopeDesk.LibraryTests."+UUID().uuidString
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        let language=DeskLanguage(defaults:store,preferredLanguages:{["zh-Hans"]})
        let feed=DeskDiscovery(inventory:{preconditionFailure("Bus query during offline replay")},
            stamp:{[1]},check:{},connect:{preconditionFailure("No live device")})
        let model=DeskModel(discovery:feed,streamLibrary:root)
        func wait() async throws {
            for _ in 0..<4000 where model.busy {try await Task.sleep(nanoseconds:30_000_000)}
            guard !model.busy,model.error==nil,model.sdTransfer==nil,!model.armed,model.hardware==nil else {
                throw ScopeError(model.error ?? "Unexpected acquisition or busy replay")
            }
        }
        for lang:ScopeLanguage in [.simplifiedChinese,.english] {
            language.choose(lang)
            for (tag,data) in [("stream",entries.filter(\.streaming)+entries.filter{!$0.streaming}),
                               ("joint",[joint]+entries.filter{$0.id != joint.id}),("none",[])] {
                let view=DeskRecordBrowser(items:data,reload:{},browse:{},close:{}) {_ in preconditionFailure()}
                    .environment(\.locale,language.locale)
                try await image(view,output,tag+"-"+lang.rawValue,930,588)
            }
        }
        guard stream.stream(4,card:"X",page:1)==nil,stream.stream(4,card:"A",page:34)==nil,
              stream.stream(0,card:"A",page:1)==nil,stream.segment(1,slot:0)==nil,
              joint.segment(1,slot:4)==nil,joint.segment(1,slot:-1)==nil,joint.segment(5,slot:1)==nil,
              joint.stream(1,card:"A",page:1)==nil,
              let a=stream.stream(2,card:"B",page:33),let b=joint.segment(3,slot:2),
              (try? a.open(in:output))==nil,(try? b.open(in:output))==nil else {throw SD200Recording.invalid}
        language.choose(.simplifiedChinese)
        model.openLocalPair(a)
        try await wait()
        guard model.sdDuoHistory?.current(model.sdRecording)==2,model.sdRecording?.section=="B",model.sdPage==33 else {
            throw ScopeError("Wrong stream page")
        }
        model.openSD200(duoRound:4)
        try await wait()
        guard model.sdDuoHistory?.current(model.sdRecording)==4,model.sdRecording?.section=="B",model.sdPage==33 else {
            throw ScopeError("Wrong stream switch")
        }
        try await image(DeskWorkspace(desk:model,language:language),output,"stream-view",1350,842)
        model.openLocalPair(b)
        try await wait()
        guard model.sdJointHistory?.current(model.sdRecording)==3,model.sdDuoHistory==nil,
              model.sdRecording?.section=="AB3" else {throw ScopeError("Wrong segmentation selection")}
        model.openSD200(jointGroup:1)
        try await wait()
        guard model.sdJointHistory?.current(model.sdRecording)==1,model.sdRecording?.section=="AB3" else {
            throw ScopeError("Wrong segment switch")
        }
        try await image(DeskWorkspace(desk:model,language:language),output,"joint-view",1350,842)
        print("Stream 2 → 4 on B page 33. Segmented group 3 → 1 on AB3. No hardware calls.")
        try await drafts(model,language,output)
    }
}
