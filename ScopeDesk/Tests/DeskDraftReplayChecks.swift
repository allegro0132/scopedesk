import AppKit
import SwiftUI

/// Replay an explicitly selected joint file. No IOKit watcher, active host or capture.
@main @MainActor
enum DeskDraftReplayChecks {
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
        let file=URL(fileURLWithPath:CommandLine.arguments[2])
        _=NSApplication.shared
        let suite="ScopeDesk.DraftReplayTests."+UUID().uuidString
        let store=UserDefaults(suiteName:suite)!
        defer {store.removePersistentDomain(forName:suite)}
        let language=DeskLanguage(defaults:store,preferredLanguages:{["zh-Hans"]})
        let feed=DeskDiscovery(inventory:{preconditionFailure("Bus query during offline replay")},
            stamp:{[1]},check:{},connect:{preconditionFailure("No live device")})
        let model=DeskModel(discovery:feed,streamLibrary:nil)
        func wait() async throws {
            for _ in 0..<4000 where model.busy {try await Task.sleep(nanoseconds:30_000_000)}
            guard !model.busy,model.error==nil,model.sdTransfer==nil,!model.armed,model.hardware==nil else {
                throw ScopeError(model.error ?? "Unexpected acquisition or busy replay")
            }
        }
        language.choose(.simplifiedChinese)
        model.hardwareCanvas=true
        model.openAcquisitionRecordings([file])
        try await wait()
        guard !model.hardwareCanvas,!model.showingLive,model.sdRecording?.file==file else {
            throw ScopeError("Opening the selected file did not reveal playback")
        }
        model.openSD200(section:"AB3")
        try await wait()
        guard model.sdRecording?.section=="AB3" else {throw ScopeError("Wrong segmentation selection")}
        try await image(DeskWorkspace(desk:model,language:language),output,"joint-view",1350,842)
        try await drafts(model,language,output)
    }
}
