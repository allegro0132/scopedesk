import AppKit
import SwiftUI

/// The hardware sample is replayed only against a synthetic discovery feed.
/// The simulated status and receipt use the current API and virtual entries.
@main @MainActor
enum DeskLaunchChecks {
    typealias Bus=DeskBusFixture

    private final class Reads:@unchecked Sendable {
        private let lock=NSLock()
        private var count=0
        func add()->Int {
            lock.lock()
            defer {lock.unlock()}
            count+=1
            return count
        }
        var total:Int {
            lock.lock()
            defer {lock.unlock()}
            return count
        }
    }

    static func emulate(_ sample:LaunchPair,first:UInt64=12) throws -> LaunchPair {
        guard sample.verified() else {throw LaunchReport.invalid}
        return try LaunchPair.checked(sample.cards.enumerated().map { i,r in
            var words=r.words
            words[0]=words[0]&0xffff_ffff_0000_0000|UInt64(PXIeStampAPI)
            words[32]=words[0]
            let entry=first+UInt64(i)
            words[1]=entry
            words[33]=entry
            return try LaunchReport.decode(words,card:r.card,entry:entry)
        })
    }

    static func render(_ model:DeskModel, to dest:URL,lang:String) async throws {
        let key = "ScopeDesk dual-card start"
        guard dest.pathExtension == "png", !FileManager.default.fileExists(atPath:dest.path)
        else { throw ScopeError("Choose a new .png file.") }
        let suite = "ScopeDesk.LaunchChecks." + UUID().uuidString
        let store = UserDefaults(suiteName:suite)!
        defer { store.removePersistentDomain(forName:suite) }
        let language = DeskLanguage(defaults:store,preferredLanguages:{[lang]})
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
            throw ScopeError("Empty start panel " + key)
        }
        try png.write(to:dest,options:.withoutOverwriting)
        window.contentView = nil
        window.close()
    }


    static func main() async throws {
        _=NSApplication.shared
        let args=CommandLine.arguments
        precondition(args.count==3)
        let folder=URL(fileURLWithPath:args[1],isDirectory:true)
        let sample=try JSONDecoder().decode(LaunchPair.self,from:Data(contentsOf:URL(fileURLWithPath:args[2])))
        let pair=try emulate(sample)
        let foreign=try emulate(sample,first:14)
        func state(_ receipt:LaunchPair,first:UInt64=102)->InstrumentStatus {
            let base=Bus.beforeTrim()
            return Bus.status([Bus.bridge()]+(0...1).map { i in
                var fields=base[i+1].probe
                fields.merge(receipt.cards[i].published) { _,b in b }
                return Bus.card(2+i,service:first+UInt64(i),fields:fields)
            })
        }
        let status=state(pair),replacement=state(pair,first:302)
        let target=try SD200Target(status)
        precondition(DeskDiscovery.verifiedState(target) == .finished)
        guard let trace=DeskStartTrace(pair,target:target) else {throw SD200Plan.changed}
        precondition(trace.waitUS==1694 && trace.pulseUS==3432 && trace.endUS==9960)
        precondition(trace.lanes[0].quietUS==[89,763,1438] && trace.lanes[1].quietUS==[1800,2447,3116])
        precondition(trace.lanes[0].advancedUS==[8646,9239,9881] && trace.lanes[1].advancedUS==[8709,9318,9960])
        precondition(trace.lanes[0].stoppedBytes==11648 && trace.lanes[1].stoppedBytes==11712)
        precondition(DeskStartTrace(foreign,target:target)==nil && DeskStartTrace(sample,target:target)==nil)
        let tables=try [DeskDeviceTests.table("A",12),DeskDeviceTests.table("B",13)]
        let reads=Reads(),launches=Reads(),connections=Reads()
        var feed=DeskDiscovery(inventory:{status},stamp:{[40]},check:{},connect:{
            _=connections.add()
            return Bus.proof(status)
        })
        feed.cachedCalibration={name,_ in
            _=reads.add()
            return tables[name=="A" ? 0:1]
        }
        feed.cachedLaunch={_ in
            _=launches.add()
            return pair
        }
        let model=DeskModel(discovery:feed)
        await model.refreshDevices()
        precondition(model.devices.displaying && model.devices.state == .finished && model.sdStartCheck==pair)
        precondition(model.sdProfiles.count==2 && model.tablePreview == .loaded && !model.sdDisconnected)
        for _ in 0..<16 {await model.refreshDevices()}
        precondition(reads.total==2 && launches.total==1 && connections.total==1)
        for lang in ["zh-Hans","en"] {
            try await render(model,to:folder.appendingPathComponent("start-\(lang).png"),lang:lang)
        }
        let origin=model.devices.observation
        let stages=Reads()
        var changing=DeskDiscovery(inventory:{stages.add()<=3 ? status:replacement},stamp:{[40]},
                                   check:{},connect:{preconditionFailure("unexpected client")})
        changing.cachedCalibration=feed.cachedCalibration
        changing.cachedLaunch=feed.cachedLaunch
        do { _=try origin.preview(using:changing);preconditionFailure("accepted a rebind") }
        catch {precondition(stages.total==4 && launches.total==2)}
        for value in [nil,foreign,sample] {
            var invalid=feed
            invalid.cachedLaunch={ _ in value }
            let copy=DeskModel(discovery:invalid)
            await copy.refreshDevices()
            precondition(copy.sdProfiles.count==2 && copy.sdStartCheck==nil)
        }
        model.disconnectDevices()
        precondition(model.sdStartCheck==nil && model.hardware==nil && model.sdProfiles.isEmpty)
        var before=Bus.feed(Bus.status(Bus.beforeTrim()))
        before.cachedCalibration=feed.cachedCalibration
        before.cachedLaunch={_ in preconditionFailure("requested a nonexistent receipt")}
        await model.refreshDevices(force:true,using:before)
        precondition(model.sdStartCheck==nil && model.sdProfiles.count==2)
        print("Start graph: 2 languages, 12 observations, single fetch across 16 polls, stale, missing and replaced services rejected")
    }
}
