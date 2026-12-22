import AppKit
import SwiftUI

/// Only reads the supplied recording. Older snapshots predate serviceID.
/// Fill that single field from each original bindings.json in a private
/// scratch copy. No operational link is manufactured from an old file.
@main @MainActor
enum DeskDuoChecks {
    static func main() async {
        let render=CommandLine.arguments.last=="--render"
        let args=Array(CommandLine.arguments.dropFirst().dropLast(render ? 1:0))
        guard args.count>=2 else {exit(2)}
        let workspace=URL(fileURLWithPath:args[0],isDirectory:true).resolvingSymlinksInPath()
        var failed=false
        for name in args.dropFirst() {
            do {
                let source=URL(fileURLWithPath:name,isDirectory:true).resolvingSymlinksInPath()
                if FileManager.default.fileExists(atPath:source.appendingPathComponent(DeskDuoHistory.filename).path) {
                    try await series(workspace,source)
                } else {
                    try await check(workspace,source,screenshot:render)
                }
            }
            catch {failed=true;print("Rejected sample",name,error)}
        }
        if failed {exit(1)}
    }

    /// Read an exported folder without touching any live IOService. Only
    /// mutate private test copies, including when the checks abort early.
    static func series(_ workspace:URL,_ source:URL) async throws {
        let fm=FileManager.default
        let scratch=workspace.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:scratch,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? fm.removeItem(at:scratch)}
        let root=scratch.appendingPathComponent("Series",isDirectory:true)
        let name=DeskDuoHistory.filename
        let original=try DeskDuoHistory.archive(source.appendingPathComponent(name))
        guard original.entries.count==4,original.entries.allSatisfy({$0.pages==33}) else {
            throw ScopeError("Expected the four exported 20 s runs")
        }
        // Copy just the checked members. Do not copy arbitrary adjacent files.
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        func file(_ path:String)->URL {root.appendingPathComponent(path)}
        func copy(_ part:String) throws {
            let src=source.appendingPathComponent(part)
            let info=try src.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard info.isRegularFile==true,info.isSymbolicLink != true,
                  let bytes=info.fileSize,bytes>0,bytes<40_000_000 else {throw DeskDuoHistory.mismatch}
            try fm.copyItem(at:src,to:file(part))
            try fm.setAttributes([.posixPermissions:0o644],ofItemAtPath:file(part).path)
        }
        try copy(name)
        for i in 1...4 {
            let dir="Run-"+String(i)
            try fm.createDirectory(at:file(dir),withIntermediateDirectories:false,attributes:[.posixPermissions:0o755])
            for part in ["A.pxstream","B.pxstream","A-commit.json","B-commit.json","bindings.json",
                         "closed.json","A-front.json","B-front.json","AB.pxduo","before.json","predecessor.json"] {
                if i==1 && (part=="before.json" || part=="predecessor.json") {continue}
                try copy(dir+"/"+part)
            }
        }
        let url=file(name)
        func open() throws ->DeskDuoHistory {try DeskDuoHistory.archive(url)}
        let runs=try open()
        precondition(runs.entries.map(\.index)==original.entries.map(\.index))
        let feed=DeskDiscovery(inventory:{preconditionFailure("Replay queried the bus")},
            stamp:{[91]},check:{},connect:{preconditionFailure("Replay opened hardware")})
        let model=DeskModel(discovery:feed,streamLibrary:nil)
        func wait(_ round:Int,_ card:String,_ page:Int) async throws {
            for _ in 0..<3000 where model.busy {try await Task.sleep(nanoseconds:30_000_000)}
            guard !model.busy,model.hardware==nil,model.sdDuoHistory==runs,
                  model.sdDuoHistory?.current(model.sdRecording)==round,
                  model.sdRecording?.section==card,model.sdPage==page else {
                throw ScopeError(model.error ?? "Series navigator lost the card, run or page")
            }
        }
        model.open(url)
        try await wait(1,"A",1)
        model.openSD200(section:"B",page:33)
        try await wait(1,"B",33)
        model.viewport.set(first:1000,count:4096)
        model.cursors=true
        model.a=1234
        model.b=4567
        let view=model.viewport
        for i in [4,2,3,1] {
            model.openSD200(duoRound:i)
            model.openSD200(duoRound:i==1 ? 2:1)
            try await wait(i,"B",33)
            precondition(model.viewport==view && model.cursors && model.a==1234 && model.b==4567)
        }
        for i in [0,1,5,Int.max] {
            model.openSD200(duoRound:i)
            precondition(!model.busy)
        }
        model.openSD200(section:"A",duoRound:2)
        precondition(!model.busy)
        try await wait(1,"B",33)
        print("Four archived pairs replayed on B page 33 with the same zoom and cursors, no live access")
        var refused=0
        func reject() throws {
            guard (try? open())==nil else {throw ScopeError("Invalid series accepted at check \(refused+1)")}
            refused+=1
        }
        func replace(_ path:String,_ data:Data) throws {
            let url=file(path),saved=try Data(contentsOf:url)
            try data.write(to:url,options:.atomic)
            try reject()
            try saved.write(to:url,options:.atomic)
        }
        let manifest=try Data(contentsOf:url)
        let text=String(decoding:manifest,as:UTF8.self)
        let hashes=original.entries.compactMap(\.manifestSHA256)
        try replace(name,manifest+Data([10]))
        try replace(name,Data(text.replacingOccurrences(of:"SD200DS01",with:"SD200DS00").utf8))
        try replace(name,Data(text.replacingOccurrences(of:hashes[3],with:hashes[2]).utf8))
        try replace(name,Data(text.replacingOccurrences(of:hashes[2],with:String(repeating:"a",count:64)).utf8))
        try replace("Run-3/predecessor.json",Data(contentsOf:file("Run-2/predecessor.json")))
        try replace("Run-4/before.json",Data(contentsOf:file("Run-2/before.json")))
        try replace("Run-3/A-commit.json",Data(contentsOf:file("Run-2/A-commit.json")))
        try replace("Run-2/AB.pxduo",Data(contentsOf:file("Run-4/AB.pxduo")))
        for path in [name,"Run-2","Run-4/AB.pxduo","Run-1/A.pxstream","Run-2/before.json"] {
            let item=file(path),moved=scratch.appendingPathComponent("saved")
            try fm.moveItem(at:item,to:moved)
            try reject()
            try fm.createSymbolicLink(at:item,withDestinationURL:moved)
            try reject()
            try fm.removeItem(at:item)
            try fm.moveItem(at:moved,to:item)
            if path != "Run-2" {
                try fm.linkItem(at:item,to:moved)
                try reject()
                try fm.removeItem(at:moved)
            }
            try fm.setAttributes([.posixPermissions:0o777],ofItemAtPath:item.path)
            try reject()
            try fm.setAttributes([.posixPermissions:path=="Run-2" ? 0o755:0o644],ofItemAtPath:item.path)
        }
        let fresh=try open()
        precondition((try? runs.checkIdentities())==nil)
        let payload=try FileHandle(forUpdating:file("Run-2/B.pxstream"))
        let end=try payload.seekToEnd()
        try payload.seek(toOffset:end-47)
        let old=try payload.read(upToCount:1)!.first!
        try payload.seek(toOffset:end-47)
        try payload.write(contentsOf:Data([old ^ 1]))
        try payload.close()
        precondition((try? fresh.checkIdentities())==nil)
        let headers=try open()
        guard (try? headers.select(2,section:"A"))==nil else {throw ScopeError("Accepted a damaged partner stream")}
        model.openSD200(duoRound:2)
        try await wait(1,"B",33)
        precondition(model.error != nil && model.viewport==view && model.a==1234 && model.b==4567)
        try original.checkIdentities()
        print(refused,"damaged or replaced series members rejected. A damaged peer leaves the previous waveform visible.")
    }

    /// The older read-only examples never qualify as a local device.
    /// For a current complete capture, exercise the actual selection path
    /// against recorded observations. No real IOService is contacted.
    static func playback(_ record:DeskDuoSession,root:URL,legacy:Bool) async throws {
        let match=record.match,status=match.status
        let ready = !legacy && match.version==SD200Target.versionNumber
        let proof=DeskLink(version:match.version,entries:status.cards.map(\.identity),services:match.services,consumed:[true,true])
        let feed=DeskDiscovery(inventory:{status},stamp:{[91]},check:{},
            connect:{if !ready {preconditionFailure("old pair requested a user client")};return proof},
            cachedCalibration:{name,_ in
                if !ready {preconditionFailure("old pair requested live tables")}
                return try JSONDecoder().decode(StreamFrontPlan.self,from:Data(contentsOf:record.url
                    .deletingLastPathComponent().appendingPathComponent(name+"-front.json"))).table
            })
        let model=DeskModel(discovery:feed,streamLibrary:root)
        await model.refreshDevices(using:feed)
        for args in [("A",0),("A",record.pages+1),("C",1)] {
            model.openDuo(record,card:args.0,page:args.1)
            precondition(!model.busy && model.sdRecording==nil)
        }
        if !ready {
            model.openDuo(record,card:"A",page:1)
            precondition(model.hardware==nil && model.duoMatch==nil && model.sdRecording==nil && !model.busy)
            return
        }
        guard model.duoMatch==match,model.hardware==status else {throw ScopeError("Missing active dual stream")}
        let stale=DeskDiscovery(inventory:{status},stamp:{[92]},check:{},connect:{preconditionFailure()})
        do {
            try record.verify(model.devices.observation,using:stale,in:root)
            preconditionFailure("Replaced host accepted")
        } catch {}
        model.openDuo(record,card:"B",page:record.pages)
        for _ in 0..<3000 where model.busy {try await Task.sleep(nanoseconds:30_000_000)}
        guard !model.busy,let item=model.sdRecording,item.section=="B",record.accepts(item),model.sdPage==record.pages
        else {throw ScopeError(model.error ?? "Could not open B from the device page")}
        model.openSD200(section:"A")
        for _ in 0..<1000 where model.busy {try await Task.sleep(nanoseconds:30_000_000)}
        guard !model.busy,model.sdRecording?.section=="A",model.sdPage==record.pages else {
            throw ScopeError(model.error ?? "Switching cards changed the playback position")
        }
        print("Device page matched both services, rejected a replaced host and switched from B to A on the last page")
    }

    static func render(_ item:DeskDuoSession,_ workspace:URL) async throws {
        _=NSApplication.shared
        let existing=ScopeStrings.shared.language
        defer {ScopeStrings.shared.language=existing}
        for lang:ScopeLanguage in [.simplifiedChinese,.english] {
            ScopeStrings.shared.language=lang
            let bounds=NSRect(x:0,y:0,width:616,height:198)
            let box=NSHostingView(rootView:DeskDuoTimeline(record:item) {_,_ in
                preconditionFailure("render started a transfer")
            }.padding(15).frame(width:bounds.width,height:bounds.height)
              .background(DeskColor.panel).environment(\.colorScheme,.dark))
            let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            window.appearance=NSAppearance(named:.darkAqua)
            window.contentView=box
            defer {window.contentView=nil;window.close()}
            box.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:200_000_000)
            box.layoutSubtreeIfNeeded()
            guard let rep=box.bitmapImageRepForCachingDisplay(in:bounds) else {throw SD200Recording.invalid}
            box.cacheDisplay(in:bounds,to:rep)
            guard let bytes=rep.representation(using:.png,properties:[:]),bytes.count>5000 else {throw SD200Recording.invalid}
            let name="timeline-\(item.match.version)-\(lang.rawValue).png"
            try bytes.write(to:workspace.appendingPathComponent(name),options:.withoutOverwriting)
        }
    }

    /// Exercise the current state machine on a private copy of status
    /// only. These rows are never passed to an inventory or an IOService.
    static func rounds(_ status:[String:Any],folder:URL) throws {
        var cards=status["cards"] as! [[String:Any]]
        let source=cards.map{$0["probe"] as! [String:Int]}
        guard source.allSatisfy({$0["RingDuo"]==1 && $0["RingStart"]==nil &&
              $0["RingLimit"]==1042 && $0["StreamCompleted"]==1042 &&
              $0["StreamDivisor"]==6250 && $0["RingFrontKey"]==1000 && $0["Recheck"]==2})
        else {return}
        var count=0
        for turn in 1...Int(PXIeDuoRepeatLimit) {
            for i in cards.indices {
                var p=source[i]
                p["ProbeVersion"]=SD200Target.versionNumber
                p["RingRound"]=turn
                p["RingClosed"]=turn
                p["RingPrevious"]=turn==1 ? 0:p["StreamStable"]
                p["RingDuoReady"]=turn<Int(PXIeDuoRepeatLimit) ? 1:0
                cards[i]["probe"]=p
            }
            var cloned=status
            cloned["cards"]=cards
            let state=try JSONDecoder().decode(InstrumentStatus.self,from:JSONSerialization.data(withJSONObject:cloned))
            let target=try SD200Target(state)
            let rows=state.cards.map(\.probe)
            precondition(!DuoRecording.mayArm(rows,conditioned:true) && DuoRecording.committed(rows))
            precondition(RingReport.nextRound(rows,card:"A")==nil && RingReport.nextRound(rows,card:"B")==nil)
            precondition(DeskDuoMatch(state)?.round==turn)
            let invalid=[
                SD200Plan(target:target,action:.duo,duoSeconds:20),
                SD200Plan(target:target,action:.duo,duoSeconds:20,duoRound:turn),
                SD200Plan(target:target,action:.duo,duoSeconds:20,duoRound:turn+2),
                SD200Plan(target:target,action:.duo,duoSeconds:150,duoRound:turn+1),
                SD200Plan(target:target,action:.duo,duoSeconds:20,duoRound:turn+1,duoStart:true)
            ]
            for bad in invalid {
                precondition((try? bad.arguments(before:state,folder:folder))==nil)
                count+=1
            }
            for card in rows.indices {
                var veto=rows
                veto[card]["RingDuoReady"]=0
                precondition(DuoRecording.committed(veto) && DuoRecording.nextIndependent(veto)==nil)
                veto[card]["RingDuoReady"]=nil
                precondition(!DuoRecording.committed(veto) && DuoRecording.nextIndependent(veto)==nil)
                count+=2
                for (key,wrong) in [("RingDuoReady",2),("RingClosed",0),("RingRound",turn+1),("RingPrevious",65),
                                    ("RingStart",1),("RingFrontKey",2000),("RingEarly",1),("StreamStable",128),
                                    ("Recheck",3),("PCICommand",4),("StreamRestored",0),("RingTickets",0)] {
                    var corrupt=rows
                    corrupt[card][key]=wrong
                    precondition(DuoRecording.nextIndependent(corrupt)==nil)
                    count+=1
                }
            }
            let plan=SD200Plan(target:target,action:.duo,duoSeconds:20,duoRound:turn+1)
            if turn==Int(PXIeDuoRepeatLimit) {
                precondition(target.nextDuoRound==nil && target.actions(seconds:4).isEmpty)
                precondition((try? plan.arguments(before:state,folder:folder))==nil)
                continue
            }
            precondition(target.actions(seconds:4)==[.duo] && target.nextDuoRound==turn+1)
            var stale=DeskDuoChoice()
            stale.seconds=900
            stale.route = .pulse
            guard let preview=DeskStreamPlan(target,preferred:.dual,single:8,duo:stale),
                  preview.seconds==20,preview.both,!preview.sharedAvailable,preview.presets.count==1,
                  let options=DeskDuoRoutes(preview,choice:stale,target:target),
                  options.route == .independent,options.allowed==[.independent] else {throw SD200Plan.changed}
            let args=try plan.arguments(before:state,folder:folder)
            precondition(args==[DuoRecording.nextCommand]+state.cards.map(\.identity)+[folder.path,String(turn+1)])
        }
        print("Independent pair options and explicit passes 2–4,",count,"invalid plans or states refused")
    }

    static func check(_ workspace:URL,_ source:URL,screenshot:Bool) async throws {
        let fm=FileManager.default
        let root=workspace.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? fm.removeItem(at:root)}
        let folder=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let duplicate=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let linked=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:folder,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        func file(_ name:String)->URL {folder.appendingPathComponent(name)}
        for part in ["A.pxstream","B.pxstream","A-commit.json","B-commit.json","bindings.json",
                     "closed.json","A-front.json","B-front.json","AB.pxduo","predecessor.json"] {
            let actual=source.appendingPathComponent(part)
            if !fm.fileExists(atPath:actual.path) && (part.hasSuffix("-front.json") || part=="predecessor.json") {continue}
            let meta=try actual.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard meta.isRegularFile==true,meta.isSymbolicLink != true,let bytes=meta.fileSize,bytes>0,bytes<150_000_000 else {
                throw ScopeError("Expected short regular recording members")
            }
            try fm.copyItem(at:actual,to:file(part))
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:file(part).path)
        }
        func read(_ n:String) throws -> Data {try Data(contentsOf:file(n))}
        var status=try JSONSerialization.jsonObject(with:read("closed.json")) as! [String:Any]
        var cards=status["cards"] as! [[String:Any]]
        let ids=try JSONDecoder().decode([UInt64].self,from:read("bindings.json"))
        let legacy=cards.allSatisfy({$0["serviceID"]==nil})
        if legacy {
            for i in 0...1 {cards[i]["serviceID"]=ids[i]}
            status["cards"]=cards
            try JSONSerialization.data(withJSONObject:status,options:.sortedKeys).write(to:file("closed.json"))
        }
        try rounds(status,folder:folder)
        let closed=try JSONDecoder().decode(InstrumentStatus.self,from:read("closed.json"))
        guard let match=DeskDuoMatch(closed) else {throw ScopeError("Missing committed pair "+source.lastPathComponent)}
        func suggestions() -> [DeskDuoSession] {DeskDuoSession.candidates(in:root,for:match)}
        guard let saved=suggestions().first,saved.pages>1 else {throw ScopeError("Did not locate pair "+source.lastPathComponent)}
        precondition(suggestions()==[saved])
        if let pass=DuoRecording.nextIndependent(closed.cards.map(\.probe)) {
            let prior=try DeskDuoSession.previous(pass,status:closed,in:root)
            let link=try prior.predecessor(for:pass,ids:closed.cards.map(\.identity),
                                           bindings:ids,boards:closed.cards.map(\.probe))
            precondition(link.round==pass-1 && link.bindings==ids && link.stops==closed.cards.map{$0.probe["StreamStable"]!})
        }
        precondition(saved.nominalRange(0)==nil && saved.nominalRange(saved.pages+1)==nil)
        var end=0.0
        for page in 1...saved.pages {
            let span=saved.nominalRange(page)!
            precondition(span.lowerBound==end && span.upperBound>end)
            end=span.upperBound
        }
        precondition(abs(end-Double(saved.index.groupsPerCard)*Double(match.divider)*0.8e-9)<1e-9)
        try await playback(saved,root:root,legacy:legacy)
        if screenshot {try await render(saved,workspace)}
        let pair=try SD200Recording.open(saved.url)
        precondition(saved.accepts(pair) && pair.sections==["A","B"])
        for card in pair.sections {
            let item=try pair.selecting(card)
            precondition(saved.accepts(item) && item.section==card && item.pages==saved.pages)
            for page in [1,(item.pages+1)/2,item.pages] {
                let frame=try item.frame(page:page)
                precondition(frame.count>0)
            }
        }
        try fm.createSymbolicLink(at:linked,withDestinationURL:folder)
        precondition(suggestions()==[saved] && DeskDuoSession.find(linked,in:root,for:match)==nil)
        try fm.removeItem(at:linked)
        try fm.copyItem(at:folder,to:duplicate)
        precondition(suggestions().count==2)
        try fm.removeItem(at:duplicate)
        var refused=0
        func requireRefusal(_ label:String) {
            precondition(suggestions().isEmpty,"Incorrectly offered "+label)
            refused+=1
        }
        for n in ["failed.json","AB-no-start.json","A.incomplete","B.incomplete","B-failed.json","A-INCOMPLETE.txt"] {
            try Data().write(to:file(n),options:.withoutOverwriting)
            requireRefusal(n)
            try fm.removeItem(at:file(n))
        }
        for n in ["AB.pxduo","bindings.json","closed.json","A-commit.json","B-commit.json","A.pxstream","B.pxstream"]+(match.round>1 ? ["predecessor.json"]:[]) {
            let path=file(n),other=file("moved")
            try fm.moveItem(at:path,to:other)
            requireRefusal("missing "+n)
            try fm.createSymbolicLink(at:path,withDestinationURL:other)
            requireRefusal("symlink "+n)
            try fm.removeItem(at:path)
            try fm.moveItem(at:other,to:path)
            try fm.linkItem(at:path,to:other)
            requireRefusal("hard link "+n)
            try fm.removeItem(at:other)
            try fm.setAttributes([.posixPermissions:0o666],ofItemAtPath:path.path)
            requireRefusal("writable "+n)
            try fm.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
            let handle=try FileHandle(forUpdating:path)
            let first=try handle.read(upToCount:1)!
            try handle.seek(toOffset:0)
            try handle.write(contentsOf:Data([first[0]^1]))
            requireRefusal("damaged "+n)
            try handle.seek(toOffset:0)
            try handle.write(contentsOf:first)
            try handle.close()
        }
        precondition(suggestions().count==1 && suggestions() != [saved])
        let original=try read("bindings.json")
        try JSONEncoder().encode(Array(ids.reversed())).write(to:file("bindings.json"))
        requireRefusal("exchanged services")
        try original.write(to:file("bindings.json"))
        let meta=try read("AB.pxduo")
        for field in ["reportSHA256","frameSHA256","registryIDs","groupsPerCard","probeVersion","origin","divisor"] {
            var dict=try JSONSerialization.jsonObject(with:meta) as! [String:Any]
            if let list=dict[field] as? [String] {dict[field]=Array(list.reversed())}
            else if field=="origin" {dict[field]="fixture"}
            else {dict[field]=0}
            try JSONSerialization.data(withJSONObject:dict,options:.sortedKeys).write(to:file("AB.pxduo"))
            requireRefusal("index "+field)
        }
        try meta.write(to:file("AB.pxduo"))
        for name in ["A.pxstream","B.pxstream"] {
            let handle=try FileHandle(forUpdating:file(name))
            let offset:UInt64=16384+2020
            try handle.seek(toOffset:offset)
            let first=try handle.read(upToCount:1)!
            try handle.seek(toOffset:offset)
            try handle.write(contentsOf:Data([first[0]^1]))
            // Changing data outside the header must not force a full read
            // for discovery. Replacing either member must invalidate playback.
            precondition(suggestions().count==1)
            do {
                _=try SD200Recording.open(saved.url)
                preconditionFailure("accepted corrupted payload")
            } catch {refused+=1}
            try handle.seek(toOffset:offset)
            try handle.write(contentsOf:first)
            try handle.close()
        }
        print("Dual recording v\(match.version) · \(saved.pages) pages per card, first/middle/last, \(refused) refusals, both payloads verified; legacy identities \(legacy)")
    }
}
