import SwiftUI
import AppKit

/// Exercise the same slot resolution, offline worker and panel used by
/// the four SMB buttons. No watcher is started and no I/O client is opened.
@main @MainActor
enum DeskJackChecks {
    static func main() async throws {
        let args=CommandLine.arguments
        if args.count==5,args[1]=="--tables" {
            try await DeskCalibrationChecks.run(Array(args.dropFirst(2)))
            return
        }
        guard args.count==4 else {throw ScopeError("Expected an output folder, A+B stream index and single B stream.")}
        let output=URL(fileURLWithPath:args[1],isDirectory:true)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:false)
        let duo=URL(fileURLWithPath:args[2]),single=URL(fileURLWithPath:args[3])
        _=NSApplication.shared
        let domain="ScopeDesk.JackTests."+UUID().uuidString
        let store=UserDefaults(suiteName:domain)!
        defer {store.removePersistentDomain(forName:domain)}
        let language=DeskLanguage(defaults:store,preferredLanguages:{["zh-Hans"]})
        typealias F=DeskBusFixture
        let cards=[F.bridge(),F.card(2),F.card(3)]
        let fake=F.feed(F.status(cards))
        let desk=DeskModel(discovery:fake,streamLibrary:nil)
        await desk.refreshDevices(using:fake)
        guard desk.devices.displaying else {throw SD200Plan.changed}
        let before=desk.request,frame=desk.page.id
        try await clocks(output,language:language)
        func pin(_ jack:DeskSMBJack,_ index:Int)->DeskSMBSelection? {
            .init(jack,in:desk.devices,index:index)
        }
        for jack in DeskSMBJack.allCases {
            precondition(pin(jack,-1)==nil && pin(jack,0)==nil && pin(jack,3)==nil)
            guard let a=pin(jack,1),let b=pin(jack,2) else {throw SD200Plan.changed}
            precondition(a.slot=="A" && b.slot=="B" && a.current(in:desk.devices) && b.current(in:desk.devices))
            try await image(DeskJackPanel(desk:desk,selection:b),output,jack.id,820,540)
        }
        try await image(DeskWorkspace(desk:desk,language:language),output,"buttons",1130,735)
        precondition(desk.request==before && desk.page.id==frame && !desk.armed && desk.sdTransfer==nil)
        guard let old=pin(.pfi1,1) else {throw SD200Plan.changed}
        let four=F.feed(F.status([F.bridge(),F.card(2,inputs:4),F.card(3)]))
        await desk.refreshDevices(force:true,using:four)
        guard let fourChannel=pin(.pfi1,1) else {throw SD200Plan.changed}
        precondition(!old.current(in:desk.devices) && fourChannel.slot==nil)
        try await image(DeskJackPanel(desk:desk,selection:fourChannel),output,"four",820,520)
        let ambiguous=F.feed(F.status([F.bridge(),F.card(2),F.card(2,entry:95,bus:8)]))
        await desk.refreshDevices(force:true,using:ambiguous)
        precondition(pin(.pfi1,1)?.slot==nil && pin(.pfi1,2)?.slot==nil)
        precondition(!desk.busy && !desk.armed && !desk.sdDisconnected)
        guard let a=DeskProbeSource(duo,card:"A"),let b=DeskProbeSource(duo,card:"B"),
              let one=DeskProbeSource(single,card:"B") else {throw StreamProbe.invalid}
        precondition(DeskProbeSource(single,card:"C")==nil && DeskProbeSource(output,card:"B")==nil)
        guard let wrong=DeskProbeSource(single,card:"A"),
              let half=DeskProbeSource(duo.deletingLastPathComponent().appendingPathComponent("B.pxstream"),card:"B")
        else {throw StreamProbe.invalid}
        for invalid in [wrong,half] {
            do {_=try await Task.detached {try DeskProbeJob(invalid).read()}.value;preconditionFailure("Accepted wrong slot")}
            catch is CancellationError {throw StreamProbe.invalid} catch {}
        }
        let stopped=DeskProbeJob(one)
        stopped.stop()
        do {_=try stopped.read();preconditionFailure("Cancelled scan completed")}
        catch is CancellationError {}
        let pair=try SD200Recording.open(duo)
        let file=try SD200Recording.open(single)
        precondition(DeskProbeSource(file,card:"A")==nil && DeskProbeSource(file,card:"B") != nil)
        guard let cached=DeskProbeSource(pair,card:"B") else {throw StreamProbe.invalid}
        var expected:StreamProbe?
        for (name,source) in [("duo-A",a),("duo-B",b),("single-B",one),("retained-B",cached)] {
            let job=DeskProbeJob(source)
            let result=try await Task.detached {try job.read()}.value
            precondition(job.groups?.0==result.probe.groups && job.groups?.1==result.probe.groups)
            precondition(job.check.snapshot.stage == .measurements && result.probe.lanes.count==4)
            let raw=try DuoRecording.bytes(result.probe)
            try raw.write(to:output.appendingPathComponent(name+".json"),options:.withoutOverwriting)
            if name=="duo-B" {expected=result.probe}
            if name=="retained-B" {precondition(expected==result.probe)}
            if name=="single-B" {try await resultView(result,output,"quiet")}
            print(name,result.probe.groups,"groups",result.probe.candidateLanes,"candidate lanes")
        }
        // Focus the opposite card in a RAM pair and analyze the selected
        // jack. A result must release the payload and retain only identity.
        let memory=try RAMStreamInput.snapshot(pair)
        guard let fromRAM=DeskProbeSource(try memory.selecting("A"),card:"B"),
              !fromRAM.url.isFileURL,DeskProbeSource(fromRAM.url,card:"B")==nil
        else {throw StreamProbe.invalid}
        let result=try await Task.detached {try DeskProbeJob(fromRAM).read()}.value
        precondition(result.probe==expected && result.source==fromRAM)
        do {_=try result.source.open();preconditionFailure("Retained a RAM payload")}
        catch is CancellationError {throw StreamProbe.invalid} catch {}
        let cancel=DeskProbeJob(fromRAM)
        cancel.stop()
        do {_=try cancel.read();preconditionFailure("Cancelled RAM scan completed")}
        catch is CancellationError {}
        let inMemory=try RAMStreamInput.snapshot(file)
        guard let retained=DeskProbeSource(inMemory,card:"B"),
              DeskProbeSource(inMemory,card:"A")==nil else {throw StreamProbe.invalid}
        let singleScan=try await Task.detached {try DeskProbeJob(retained).read()}.value
        guard let current=try file.streamFile.map({try StreamProbe.measure($0)}),
              singleScan.probe==current else {throw StreamProbe.invalid}
        try await resultView(result,output,"ram-duo-B")
        print("RAM probe matched disk for single B and paired B from A view, cancelled safely and released images")
        try await positive(output)
        print("SMB selection, model restrictions, data integrity, cancellation and 1 kHz checks passed")
    }

    static func clocks(_ output:URL,language:DeskLanguage) async throws {
        struct Evidence:Decodable {
            struct Route:Decodable {let source,destination:Int}
            let selectors:[Route]
            let hardwareAccess:Bool
        }
        let url=URL(fileURLWithPath:"docs/routing-clocks-ni.json")
        let trace=try JSONDecoder().decode(Evidence.self,from:Data(contentsOf:url))
        let available=Set(trace.selectors.map {[$0.source,$0.destination]})
        precondition(!trace.hardwareAccess && available.count==13)
        var choices=Set<[[Int]]>(),conflicts=0,normal=0
        for reference in DeskClockLayout.Reference.allCases {
            for sample in DeskClockLayout.Sample.allCases {
                for export in [false,true] {
                    let draft=DeskClockLayout(reference:reference,sample:sample,export:export)
                    precondition(draft.routes.allSatisfy(available.contains))
                    precondition(draft.routes.count==(export ? 3:2))
                    precondition(draft.routes[0][1]==46 && draft.routes[1][1]==45)
                    if export {precondition(draft.routes[2]==[46,11])}
                    precondition(draft.conflict==(reference == .backplane && export ||
                        reference == .jack && sample == .jack))
                    precondition((draft.result == .testedSetup)==(draft==DeskClockLayout()))
                    if draft.conflict {conflicts+=1}
                    if draft.result == .testedSetup {normal+=1}
                    precondition(choices.insert(draft.routes).inserted)
                }
            }
        }
        precondition(choices.count==12 && conflicts==4 && normal==1)
        for (i,draft) in [DeskClockLayout(export:true),DeskClockLayout(reference:.jack,sample:.jack),
                          DeskClockLayout(reference:.board,export:true)].enumerated() {
            language.choose(i==1 ? .english:.simplifiedChinese)
            let panel=DeskClockPreview(draft:.constant(draft)).frame(width:660)
                .foregroundStyle(DeskColor.ink).tint(DeskColor.accent)
            try await image(panel,output,"clock-"+String(i),738,232)
        }
        language.choose(.simplifiedChinese)
        print("5160 clock preview · 12 plans · 4 conflicts · 13 archived NI selectors · no driver actions")
    }

    static func positive(_ output:URL)async throws {
        var builder=try StreamProbe.Builder(groups:60_000,periodNS:1000)
        for start in stride(from:0,to:60_000,by:3000) {
            var bytes=Data()
            for i in start..<(start+3000) {
                let swing=i%1000<500 ? 120:-120
                let slow=i%2000<1000 ? 210:-210
                for v in [swing,17,-swing,slow] {
                    var word=Int16(v*64).littleEndian
                    withUnsafeBytes(of:&word) {bytes.append(contentsOf:$0)}
                }
            }
            try builder.append(bytes)
        }
        guard let result=builder.finish() else {throw StreamProbe.invalid}
        precondition(result.candidateLanes==[0,2] && result.lanes[0].nominalHz==1000 &&
                     result.lanes[2].dutyFraction==0.5 && result.lanes[3].deskReason == .period)
        guard let source=DeskProbeSource(output.appendingPathComponent("test.pxstream"),card:"B") else {
            throw StreamProbe.invalid
        }
        try await resultView(.init(source:source,fixture:true,probe:result),output,"signal")
        print("Synthetic stream · two opposite 1 kHz columns accepted, DC and 500 Hz excluded")
    }
    static func resultView(_ result:DeskProbeResult,_ output:URL,_ key:String)async throws {
        try await image(DeskProbeTable(result:result).frame(width:686).padding(22)
                         .foregroundStyle(DeskColor.ink).background(DeskColor.panel),output,key,790,265)
    }
    static func image<V:View>(_ view:V,_ folder:URL,_ name:String,_ width:Int,_ height:Int,stamp:String="OFFLINE  ·  SIMULATED PCI") async throws {
        let bounds=NSRect(x:0,y:0,width:width,height:height)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        let content=view.frame(width:bounds.width,height:bounds.height)
            .background(DeskColor.background).environment(\.colorScheme,.dark)
            .overlay(alignment:.bottomTrailing){
                Text(verbatim:stamp).font(.caption.monospaced())
                    .padding(4).background(.black).foregroundStyle(.orange)
            }
        let host=NSHostingView(rootView:content)
        window.contentView=host
        host.frame=bounds
        defer {window.contentView=nil;window.close()}
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds:200_000_000)
        host.layoutSubtreeIfNeeded()
        guard let rep=host.bitmapImageRepForCachingDisplay(in:bounds) else {throw SD200Plan.changed}
        host.cacheDisplay(in:bounds,to:rep)
        guard let png=rep.representation(using:.png,properties:[:]),png.count>8000 else {throw SD200Plan.changed}
        try png.write(to:folder.appendingPathComponent(name+".png"),options:.withoutOverwriting)
    }
}
