import AppKit
import SwiftUI

/// Run with one four-record acquisition or an ordered series and its
/// published snapshots. Only local disk copies and the test window are used.
@main @MainActor
enum DeskJointChecks {
    static func render(_ model:DeskModel, to dest:URL) async throws {
        let key = "ScopeDesk dual group replay"
        guard dest.pathExtension == "png", !FileManager.default.fileExists(atPath:dest.path)
        else { throw ScopeError("Choose a new .png file.") }
        let suite = "ScopeDesk.JointChecks." + UUID().uuidString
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
            throw ScopeError("Empty group panel " + key)
        }
        try png.write(to:dest,options:.withoutOverwriting)
        window.contentView = nil
        window.close()
    }


    static func clockHistory(_ paths:[String]) throws {
        precondition(paths.count==JointSeriesPass.clockLimit)
        // Use only the reserved simulation endpoints. The fixture files
        // intentionally have no binding. Test the bound archive format
        // using private copies, still classified as simulations everywhere.
        let manager=FileManager.default
        let folder=manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at:folder,withIntermediateDirectories:false)
        defer {try? manager.removeItem(at:folder)}
        var files=[URL]()
        for (i,path) in paths.enumerated() {
            try autoreleasepool {
                let src=URL(fileURLWithPath:path)
                let raw=try PairedAnalogFile.open(src)
                let p=raw.header.source
                guard p.source=="fixture",p.bindings==nil,p.a.table.registryID=="0x1c8",
                      p.b.table.registryID=="0x1c9" else {throw DeskJointHistory.mismatch}
                let pair=PairedAnalogSource(source:"directDMA",bindings:["0x111","0x112"],a:p.a,b:p.b)
                guard pair.provenance.simulated else {throw DeskJointHistory.mismatch}
                let dst=folder.appendingPathComponent("virtual-\(i+1).pxjoint")
                try manager.copyItem(at:src,to:dst)
                let handle=try FileHandle(forWritingTo:dst)
                defer {try? handle.close()}
                try handle.write(contentsOf:PairedAnalogFile.Header(source:pair,summaries:raw.header.summaries).bytes())
                files.append(dst)
            }
        }
        let progress=DeskRecordingOpen(files.last!,files:files.count)
        var (history,recording)=try DeskJointHistory.open(Array(files.reversed()),progress:progress)
        precondition(recording.provenance?.simulated==true)
        let expected=Array(1...files.count)
        precondition(history.entries.map(\.id)==expected && history.current(recording)==1)
        precondition(progress.snapshot.fileNumber==files.count)
        let entries=history.entries
        precondition(entries.allSatisfy{$0.trigger.key==34 && $0.digest != nil})
        for n in expected {
            guard let partial=try? DeskJointHistory(Array(entries.prefix(n))),
                  partial.entries.count==n else {fatalError("missing group history")}
        }
        let duplicate=[entries[0]]+entries
        let gap=Array(entries.prefix(3))+Array(entries.suffix(3))
        for rows in [duplicate,gap,[entries[0],entries[0]],[]] {
            precondition((try? DeskJointHistory(rows))==nil)
        }
        precondition((try? DeskJointHistory.open(files+[files[0]]))==nil)
        recording=try recording.selecting("AB4")
        for n in [7,4,5,1] {
            recording=try history.select(n,from:recording)
            precondition(history.current(recording)==n && recording.section=="AB4")
        }
        print("Seven clock groups checked in reverse order, consecutive prefixes, preserved segment, gaps and duplicates")
    }

    static func main() async throws {
        if CommandLine.arguments.dropFirst().first=="--clock-history" {
            try clockHistory(Array(CommandLine.arguments.dropFirst(2)))
            return
        }
        let modelOnly=CommandLine.arguments.last=="--model"
        let command=CommandLine.arguments.dropLast(modelOnly ? 1:0)
        let halted=command.last=="--stopped"
        let args=Array(command.dropLast(halted ? 1:0))
        guard (4...7).contains(args.count) else {throw ScopeError("Expected a test folder, setup receipts and one to four AB.pxjoint files.")}
        _=NSApplication.shared
        let folder=URL(fileURLWithPath:args[1],isDirectory:true).resolvingSymlinksInPath()
        let setup=URL(fileURLWithPath:args[2],isDirectory:true)
        let sources=args.dropFirst(3).map{URL(fileURLWithPath:$0)}
        let source=sources.last!
        let multiple="host-joint-"+String(sources.count)
        let numbered=FileManager.default.fileExists(atPath:setup.appendingPathComponent(multiple+".json").path)
        let stage=halted ? "host-joint-"+String(sources.count+1):(numbered ? multiple:"host-joint")
        guard numbered || sources.count==1 else {throw SD200Plan.changed}
        let root=folder.appendingPathComponent("Sessions",isDirectory:true)
        let files=FileManager.default
        func privateDirectory(_ url:URL) throws {
            guard !files.fileExists(atPath:url.path) else {throw SD200Plan.changed}
            try files.createDirectory(at:url,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        }
        try privateDirectory(root)
        defer {try? files.removeItem(at:root)}
        let first=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let second=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
        let file=first.appendingPathComponent("AB.pxjoint")
        let copy=second.appendingPathComponent("AB.pxjoint")
        try privateDirectory(first)
        try privateDirectory(second)
        func json<T:Decodable>(_ name:String) throws -> T {
            try JSONDecoder().decode(T.self,from:Data(contentsOf:setup.appendingPathComponent(name+".json")))
        }
        let status:InstrumentStatus=try json(stage)
        if halted {
            guard numbered,sources.count<4 else {throw ScopeError("Invalid stopped group")}
        }
        let prepared:InstrumentStatus=try json("host-analog-complete")
        let tables:[CalibrationReport]=try [json("A-calibration"),json("B-calibration")]
        var feed=DeskBusFixture.feed(status)
        feed.cachedCalibration={name,_ in
            guard let found=tables.first(where:{$0.card==name}) else {throw SD200Plan.changed}
            return found
        }
        if halted {
            feed=DeskDiscovery(inventory:feed.inventory,stamp:feed.stamp,check:{},
                connect:{preconditionFailure("opened a user client after protective stop")})
            feed.cachedCalibration={_,_ in preconditionFailure("read live tables after protective stop")}
        }
        let model=DeskModel(discovery:feed,streamLibrary:root)
        await model.refreshDevices(using:feed)
        guard let match=model.jointMatch else {throw ScopeError("Missing recorded match " + String(describing:model.devices.state))}
        let start=model.page.id
        func results()->[DeskJointSession] {DeskJointSession.candidates(in:root,for:match)}
        let next=JointSeriesPass.next(status.cards.map(\.probe))
        precondition(results().isEmpty && !model.canReadCache)
        if halted {
            guard let stop=DeskJointHalt(model.devices.observation),stop.group==sources.count+1,
                  match.groups==sources.count,match.historyOnly,match.latest.isEmpty,
                  model.devices.observation.trusted==nil,model.hardware==nil,!model.armed,
                  model.sdProfiles.isEmpty,next==nil else {throw ScopeError("Stopped pair appeared ready")}
            if let read=stop.readback {
                precondition(!stop.preArm && stop.snapshotCard==nil && read.slot==(stop.listener["JointWaveSlot"] ?? -2)+1)
                precondition(read.completed==stop.listener["JointPages"] && DeskJointHalt.Readback.pages==212)
                if stop.version==276 {
                    precondition(read.completed==189 && read.slot==4 && read.stage==13 && read.address==0x21030)
                    precondition(read.failure==28 && read.observed==nil && read.state==nil && read.polls==nil)
                }
                print("Waveform transfer halted · B",read.completed,"of",DeskJointHalt.Readback.pages,"pages")
            } else {
                precondition(stop.preArm && stop.snapshotCard=="A")
            }
        } else {
            precondition(model.devices.state==(next==nil ? .finished:.ready))
            if numbered {precondition(match.latest.count==2 && match.latest.allSatisfy{$0.number==sources.count})}
        }
        precondition(DeskJointMatch(prepared,profiles:model.sdProfiles)==nil)
        precondition(DeskJointMatch(status,profiles:model.sdProfiles.reversed())==nil)
        precondition(DeskJointMatch(status,profiles:Array(model.sdProfiles.prefix(1)))==nil)
        try files.createSymbolicLink(at:copy,withDestinationURL:source)
        precondition(results().isEmpty)
        try files.removeItem(at:copy)
        try files.copyItem(at:source,to:file)
        try files.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        try files.linkItem(at:file,to:copy)
        precondition(results().isEmpty)
        try files.removeItem(at:copy)
        try files.setAttributes([.posixPermissions:0o644],ofItemAtPath:file.path)
        precondition(results().isEmpty)
        try files.setAttributes([.posixPermissions:0o600],ofItemAtPath:file.path)
        guard let hint=results().first else {throw ScopeError("Could not find the matching paired record")}
        precondition(hint.count==4 && hint.intervals.count==6 && abs(hint.maximumDelta)<=1 && hint.internalSteps)
        if !numbered {precondition(hint.rising && hint.input==0 && hint.levelMV==0 && hint.maximumDelta==0)}
        else if halted {precondition(hint.group==sources.count && match.anchors(hint.series))}
        else {precondition(hint.group==sources.count && hint.series==match.latest)}
        var encoded=try JSONSerialization.jsonObject(with:Data(contentsOf:setup.appendingPathComponent(stage+".json"))) as! [String:Any]
        var cards=encoded["cards"] as! [[String:Any]]
        if halted {
            let observed=model.devices.observation
            try match.verifyPlayback(observed,using:feed)
            var changed=DeskBusFixture.feed(prepared)
            do {
                try match.verifyPlayback(observed,using:changed)
                preconditionFailure("accepted a different session during playback")
            } catch {}
            changed=DeskDiscovery(inventory:feed.inventory,stamp:{[77]},check:{},
                connect:{preconditionFailure("playback attempted a connection")})
            do {
                try match.verifyPlayback(observed,using:changed)
                preconditionFailure("accepted a replaced host during playback")
            } catch {}
            do {
                try observed.verifySnapshot(using:feed)
                preconditionFailure("promoted a history-only match to a trusted user client")
            } catch {}
            for extras in [0,1] {
                encoded["otherTunnelFunctions"]=extras
                let probe=try JSONDecoder().decode(InstrumentStatus.self,from:JSONSerialization.data(withJSONObject:encoded))
                let obs=DeskBusFixture.feed(probe).read(previous:nil,force:false)
                precondition((DeskJointMatch(afterStop:obs) != nil)==(extras==0))
            }
            encoded["otherTunnelFunctions"]=nil
            if DeskJointHalt(observed)?.readback != nil {
                var cases=0
                for i in 0...1 {
                    let shared=["JointPages","JointFrames","JointTransfers","JointFirst","JointLast","JointPhase",
                                "JointArchived","JointEventBytes","JointTags","JointEventFailure","JointFailure",
                                "JointReadFailure","JointStage","JointRestored","JointControl"]
                    for field in shared+(i==0 ? []:["JointWaveSlot","JointRecords","JointLinkAt","JointPoints",
                        "JointFrontFailure","JointFrontPhase","JointFrontChecks","JointLinkStage","JointLinkFailure"]) {
                        for badValue:Int? in [nil,-1,Int.max] {
                            var faulty=cards
                            var p=faulty[i]["probe"] as! [String:Any]
                            p[field]=badValue
                            faulty[i]["probe"]=p
                            var changed=encoded
                            changed["cards"]=faulty
                            let bad=try JSONDecoder().decode(InstrumentStatus.self,from:JSONSerialization.data(withJSONObject:changed))
                            let obs=DeskBusFixture.feed(bad).read(previous:nil,force:false)
                            precondition(DeskJointMatch(afterStop:obs)==nil && obs.trusted==nil,field)
                            cases+=1
                        }
                    }
                }
                print("Rejected",cases,"damaged readback receipts")
            }
            for i in 0..<2 {
                for field in ["JointPrevious","JointRetained","JointPass","JointSource","PCICommand","CalBase","JointReady"] {
                    var corrupt=cards
                    var p=corrupt[i]["probe"] as! [String:Any]
                    p[field]=(p[field] as! Int)+1
                    corrupt[i]["probe"]=p
                    var changed=encoded
                    changed["cards"]=corrupt
                    let bad=try JSONDecoder().decode(InstrumentStatus.self,from:JSONSerialization.data(withJSONObject:changed))
                    let obs=DeskBusFixture.feed(bad).read(previous:nil,force:false)
                    if let other=DeskJointMatch(afterStop:obs) {
                        precondition(DeskJointSession.candidates(in:root,for:other).isEmpty)
                    }
                }
            }
            print("Guarded stop · no user client or live cache, both prior clocks required")
        }
        for i in 0..<2 {
            let old=cards[i]["serviceID"]
            cards[i]["serviceID"]=9911+i
            encoded["cards"]=cards
            let updated=try JSONDecoder().decode(InstrumentStatus.self,from:JSONSerialization.data(withJSONObject:encoded))
            let other=halted ? DeskJointMatch(afterStop:DeskBusFixture.feed(updated).read(previous:nil,force:false))! :
                DeskJointMatch(updated,profiles:model.sdProfiles)!
            precondition(DeskJointSession.candidates(in:root,for:other).isEmpty)
            cards[i]["serviceID"]=old
        }
        for n in [0,5] {model.openJoint(hint,segment:n);precondition(!model.busy)}
        func wait() async throws {
            // Debug builds check one pair of 212-page files per group.
            // Apply the same deadline per selected group as per single read.
            let files=max(1,model.sdOpening?.files ?? 1)
            let began=ProcessInfo.processInfo.systemUptime
            defer {
                if files>1 {print("Selected",files,"files in",ProcessInfo.processInfo.systemUptime-began,"s")}
            }
            for _ in 0..<(2000*files) {
                if !model.busy {return}
                try await Task.sleep(nanoseconds:30_000_000)
            }
            throw ScopeError("Timed out reading the paired session")
        }
        func reject(_ original:DeskJointSession) async throws {
            model.error=nil
            model.openJoint(original,segment:3)
            try await wait()
            precondition(model.error != nil && start==model.page.id && !model.armed && model.sdRecording==nil)
        }
        try files.copyItem(at:file,to:copy)
        precondition(results().count==2)
        try await reject(hint)
        try files.removeItem(at:file)
        try files.moveItem(at:copy,to:file)
        precondition(results().count==1 && results()[0].file != hint.file)
        try await reject(hint)
        // A consistent header alone must not open a damaged payload.
        let handle=try FileHandle(forUpdating:file)
        let offset=UInt64(PairedAnalogFile.headerSize+19)
        try handle.seek(toOffset:offset)
        let byte=try handle.read(upToCount:1)!.first!
        try handle.seek(toOffset:offset)
        try handle.write(contentsOf:Data([byte^1]))
        try await reject(results()[0])
        try handle.seek(toOffset:offset)
        try handle.write(contentsOf:Data([byte]))
        try handle.close()
        model.error=nil
        let latest=results()[0]
        var record=latest
        if sources.count>1 {
            func linked()->[DeskJointSession] {DeskJointSession.ordered(results(),for:match) ?? []}
            precondition(linked()==[latest])
            for (i,old) in sources.dropLast().enumerated() {
                let f=root.appendingPathComponent(UUID().uuidString,isDirectory:true)
                try privateDirectory(f)
                let older=f.appendingPathComponent("AB.pxjoint")
                try files.copyItem(at:old,to:older)
                try files.setAttributes([.posixPermissions:0o600],ofItemAtPath:older.path)
                if i+2<sources.count {precondition(linked()==[latest])}
            }
            let all=linked()
            guard all.map(\.group)==Array(1...sources.count),all.last==latest,
                  let earliest=all.first else {throw ScopeError("Missing interval chain")}
            try files.copyItem(at:earliest.url,to:copy)
            precondition(DeskJointSession.ordered(results(),for:match)==nil)
            try await reject(earliest)
            try files.removeItem(at:copy)
            precondition(linked()==all)
            model.error=nil
            record=earliest
            print("Rebuilt",all.count,"linked groups and rejected duplicate predecessors")
        }
        print("Rejected stale services, private-file violations, duplicates, replacement and payload mutation")
        if modelOnly {
            model.openJoint(record,segment:3)
        } else {
            let box=NSHostingView(rootView:DeskJointTile(desk:model,record:record,refresh:{})
                    .frame(width:656,height:238).environment(\.colorScheme,.dark))
            let bounds=NSRect(x:0,y:0,width:656,height:238)
            let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            window.alphaValue=0
            window.ignoresMouseEvents=true
            window.contentView=box
            window.orderBack(nil)
            defer {window.contentView=nil;window.close()}
            box.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:350_000_000)
            for kind:NSEvent.EventType in [.leftMouseDown,.leftMouseUp] {
                guard window.isVisible,window.alphaValue==0,window.ignoresMouseEvents,
                      let ev=NSEvent.mouseEvent(with:kind,location:NSPoint(x:408,y:110),modifierFlags:[],
                         timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:window.windowNumber,
                         context:nil,eventNumber:1,clickCount:1,pressure:kind == .leftMouseDown ? 1:0),
                      ev.window===window else {throw ScopeError("Test window not visible")}
                NSApp.sendEvent(ev)
                try await Task.sleep(nanoseconds:80_000_000)
            }
        }
        try await wait()
        guard let opened=model.sdRecording,record.accepts(opened),
              case .joint(_,2)=opened,model.sdPage==opened.focus,model.sdPage==11,
              !model.armed,!model.sdDisconnected,model.page.id != start,
              !model.devices.displaying,model.error==nil else {
            throw ScopeError("Paired record did not open at AB3. "+(model.error ?? ""))
        }
        print(modelOnly ? "AB3 action":"AB3 click","opened both cards at page 11 with the original service IDs and checked payload")
        if sources.count>1 {
            guard let groups=model.sdJointHistory,groups.current(model.sdRecording)==1,
                  groups.entries.map(\.id)==Array(1...sources.count),groups.entries.first?.digest != nil,
                  groups.entries.dropFirst().allSatisfy({$0.digest==nil}),
                  let raw=model.recordingDisplay,raw.modes.contains(.inputs)
            else {throw ScopeError("Shelf did not link the headers independently of payloads")}
            let urls=groups.entries.map(\.url)
            let oldObservation=model.devices.observation
            model.displayRecord(raw,.inputs)
            try await wait()
            guard let view=model.recordingDisplay,view.mode == .inputs else {throw SD200Plan.changed}
            model.viewport.set(first:155904,count:8192)
            model.cursors=true
            model.a=157234
            model.b=161456
            let zoom=model.viewport
            for bad in [1,0,sources.count+1] {
                model.selectJointGroup(bad,from:view)
                precondition(!model.busy)
            }
            model.selectJointGroup(sources.count,from:raw)
            precondition(!model.busy)
            model.selectJointGroup(sources.count,from:view)
            try await wait()
            guard let switched=model.recordingDisplay,switched.section=="AB3",switched.number==11,
                  switched.mode == .inputs,switched.pageID != view.pageID,
                  model.sdJointHistory?.current(model.sdRecording)==sources.count,
                  latest.accepts(model.sdRecording!),model.viewport==zoom,model.cursors,
                  model.a==157234,model.b==161456,model.devices.observation==oldObservation,model.error==nil
            else {throw ScopeError("Group switch changed page, display, clock source or cursors. "+(model.error ?? ""))}
            if !modelOnly {try await render(model,to:folder.appendingPathComponent("group.png"))}
            model.openSD200(series:urls.reversed())
            guard let opening=model.sdOpening,opening.files==sources.count else {throw SD200Plan.changed}
            for _ in 0..<2000 {
                if !model.busy {break}
                if opening.snapshot.fileNumber != nil,let count=opening.snapshot.count,count.done>0 {break}
                try await Task.sleep(nanoseconds:3_000_000)
            }
            guard opening.snapshot.fileNumber != nil else {throw ScopeError("No file progress")}
            opening.requestStop()
            try await wait()
            precondition(model.error==nil && model.recordingDisplay==switched && model.viewport==zoom &&
                         model.sdJointHistory?.current(model.sdRecording)==sources.count)
            func refuse(_ files:[URL]) async throws {
                model.error=nil
                let before=model.recordingDisplay
                let old=model.sdJointHistory?.entries.map(\.digest)
                model.openSD200(series:files)
                try await wait()
                guard model.error != nil,model.recordingDisplay==before,model.sdJointHistory?.entries.map(\.digest)==old,
                      !model.armed,model.sdTransfer==nil else {throw ScopeError("Accepted a bad group selection")}
                model.error=nil
            }
            try await refuse([urls[0],urls[0]])
            try await refuse([urls[0],urls[1].deletingPathExtension().appendingPathExtension("pxfast")])
            try await refuse(urls+[urls[0]])
            if sources.count>=3 {try await refuse([urls.first!,urls.last!])}
            try files.copyItem(at:urls[0],to:copy)
            try await refuse([urls[0],copy])
            try files.removeItem(at:copy)
            model.openSD200(series:Array(urls.reversed()))
            try await wait()
            guard let manual=model.sdJointHistory,manual.current(model.sdRecording)==1,
                  manual.entries.map(\.url)==urls,manual.entries.allSatisfy({$0.digest != nil}),
                  let firstView=model.recordingDisplay,firstView.section=="AB1",firstView.number==11,model.error==nil
            else {throw ScopeError("Unordered file selection failed. "+(model.error ?? ""))}
            model.selectRecord("AB4",from:firstView)
            try await wait()
            guard let fourth=model.recordingDisplay,fourth.section=="AB4" else {throw SD200Plan.changed}
            model.seekRecord(page:7,from:fourth)
            try await wait()
            guard let seventh=model.recordingDisplay,seventh.number==7 else {throw SD200Plan.changed}
            model.selectJointGroup(2,from:seventh)
            try await wait()
            guard let next=model.recordingDisplay,next.section=="AB4",next.number==7,next.mode == .raw,
                  model.sdJointHistory?.current(model.sdRecording)==2 else {throw SD200Plan.changed}
            // All edits are confined to the private copy tree above.
            let victim=urls[0]
            try files.moveItem(at:victim,to:copy)
            try files.copyItem(at:copy,to:victim)
            model.selectJointGroup(1,from:next)
            try await wait()
            precondition(model.error != nil && model.recordingDisplay==next && model.sdJointHistory?.current(model.sdRecording)==2)
            let changed=try FileHandle(forUpdating:victim)
            try changed.seek(toOffset:offset)
            let value=try changed.read(upToCount:1)!.first!
            try changed.seek(toOffset:offset)
            try changed.write(contentsOf:Data([value^1]))
            try changed.close()
            try await refuse([victim,urls[1]])
            model.openSD200(urls[1])
            try await wait()
            precondition(model.sdJointHistory==nil && model.error==nil && model.sdRecording?.section=="AB1")
            print("Checked lazy shelf, zoom, mode, cursors, manual ordering, cancellation, payload, replacement and single-file reset")
        }
    }
}
