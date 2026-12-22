import AppKit
import SwiftUI

/// Only file reads and a synthetic bus. Never cache an old table as live.
@MainActor
enum DeskCalibrationChecks {
    typealias Map=DeskCalibrationMap
    typealias Bus=DeskBusFixture

    static func compare(_ m:Map,_ p:TomicProfile) {
        let expected=TomicScreening(p)
        precondition(m.card==expected.card && m.hash==p.sha256 && m.sections.count==4)
        precondition(m.usable==expected.usable && m.total==expected.checked && m.total==408)
        for (axis,ref) in zip(m.sections,expected.directions) {
            precondition(axis.input==ref.input && axis.rising==ref.rising && axis.usable==ref.usable)
            precondition(axis.total==102 && axis.rows.count==12)
            var seen=Set<String>()
            for line in axis.rows {
                var selection=TomicProfile.Choice(input:axis.input,ohm:line.ohm,ac:line.ac,
                                                 bandMHz:line.bandMHz,rising:axis.rising)
                precondition(Set(line.cells.keys)==Set(selection.ranges))
                for range in Map.ranges {
                    selection.rangeMV=range
                    guard let point=line.cells[range] else {
                        precondition(!selection.ranges.contains(range))
                        continue
                    }
                    precondition(seen.insert("\(line.ohm)-\(line.ac)-\(line.bandMHz)-\(range)").inserted)
                    let plan=selection.plan(p)
                    precondition(point.issues==selection.issues(p))
                    guard let values=point.values else {
                        precondition(point.issues != 0 || plan.status != PXIeTomicOK)
                        continue
                    }
                    precondition(point.issues==0 && plan.status==PXIeTomicOK)
                    precondition(values.centerDAC==Int(plan.offsetDAC))
                    precondition(values.spanMV==plan.actualRange*1000 && values.centerMV==plan.actualOffset*1000)
                    precondition(values.stepUV==plan.actualRange/1024*1e6)
                    precondition(values.triggerMV==(axis.rising ? plan.highV:plan.lowV)*1000)
                    precondition(values.rearmMV==(axis.rising ? plan.lowV:plan.highV)*1000)
                    precondition(values.triggerDAC==Int(axis.rising ? plan.highDAC:plan.lowDAC))
                    precondition(values.rearmDAC==Int(axis.rising ? plan.lowDAC:plan.highDAC))
                }
            }
            precondition(seen.count==102)
        }
    }

    /// The bytes and receipts are consistent, but one numerical row is
    /// physically implausible. Do not show its DAC codes as usable.
    static func flagged(_ table:CalibrationReport) throws -> Map {
        var data=table.numeric!
        var keys=PXIeTomicKeys()
        precondition(pxieTomicKeys(0,1_000_000,0,20,1000,1,&keys)==PXIeTomicOK)
        let start=Int(keys.range)
        data.replaceSubrange(start..<start+4,with:[UInt8](repeating:0,count:4))
        var sums=table.actual
        for (j,part) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
            sums[j]=data[part].reduce(UInt16(0)){$0 &+ UInt16($1)}
        }
        let encoded=try JSONEncoder().encode(table)
        var json=try JSONSerialization.jsonObject(with:encoded) as! [String:Any]
        json["numeric"]=data.base64EncodedString()
        json["sha256"]=CalibrationReport.digest(data)
        json["expected"]=sums
        json["actual"]=sums
        let file=try JSONSerialization.data(withJSONObject:json)
        let fixture=try JSONDecoder().decode(CalibrationReport.self,from:file)
        guard let profile=TomicProfile(fixture,card:table.card,registryID:table.registryID,use:.edgeArchive),
              let review=Map.saved(file,card:table.card) else {throw SD200Plan.changed}
        compare(review,profile)
        let issue=review.sections[0].rows[0].cells[1000]!
        precondition(review.usable<408 && review.usable>0)
        precondition(issue.values==nil && issue.issues & Int(PXIeHealthRange) != 0)
        precondition(!SD200AnalogControls.issues(issue.issues).isEmpty)
        return review
    }

    static func run(_ args:[String]) async throws {
        let folder=URL(fileURLWithPath:args[0],isDirectory:true)
        let sources=args.dropFirst().map{URL(fileURLWithPath:$0)}
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        _=NSApplication.shared
        let suite="ScopeDesk.TableGrid."+UUID().uuidString
        let defaults=UserDefaults(suiteName:suite)!
        defer {defaults.removePersistentDomain(forName:suite)}
        let language=DeskLanguage(defaults:defaults,preferredLanguages:{["zh-Hans"]})
        let names=["A","B"]
        let endpoints=Bus.prepared(front:true)
        let tables=try names.enumerated().map { (i,card) in
            try DeskTableFixture.emulate(sources[i],card:card,entry:endpoints[i+1].registryID)
        }
        let ready=[Bus.bridge()]+tables.enumerated().map { i,table in
            Bus.card(i+2,fields:endpoints[i+1].probe.merging(table.published){_,new in new})
        }
        let state=Bus.status(ready)
        var feed=Bus.feed(state)
        feed.cachedCalibration={name,_ in tables[name=="A" ? 0:1]}
        let desk=DeskModel(discovery:feed,streamLibrary:nil)
        await desk.refreshDevices()
        let observation=desk.devices.observation
        guard observation.trusted==state,desk.sdProfiles.count==2 else {throw SD200Plan.changed}
        let before=desk.request,original=desk.page.id

        for (i,name) in names.enumerated() {
            let source=sources[i]
            let other=names[1-i]
            let data=try Data(contentsOf:source)
            let report=try JSONDecoder().decode(CalibrationReport.self,from:data)
            let p=desk.sdProfiles[i]
            guard let archived=Map.saved(source,card:name),
                  let historical=TomicProfile(report,card:name,registryID:report.registryID,use:.edgeArchive),
                  let live=Map.current(p,card:name,observation:observation) else {throw SD200Plan.changed}
            compare(archived,historical)
            compare(live,p)
            precondition(archived.archived && !live.archived && archived.hash==live.hash)
            precondition(Map.current(p,card:other,observation:observation)==nil)
            precondition(Map.current(p,card:name,observation:DeskObservation(.interrupted))==nil)
            let foreign=try DeskTableFixture.emulate(source,card:name,entry:123456)
            let moved=TomicProfile(foreign,card:name,registryID:foreign.registryID)!
            precondition(Map.current(moved,card:name,observation:observation)==nil)
            precondition(Map.saved(source,card:other)==nil && Map.saved(folder,card:name)==nil)
            let link=folder.appendingPathComponent(name+".json")
            try FileManager.default.createSymbolicLink(at:link,withDestinationURL:source)
            precondition(Map.saved(link,card:name)==nil)
            try FileManager.default.removeItem(at:link)
            precondition(Map.saved(data.dropLast(data.count/2),card:name)==nil)
            precondition(Map.saved(data+Data(count:131072),card:name)==nil)
            let fields=try JSONSerialization.jsonObject(with:data) as! [String:Any]
            for (key,value) in [("pageRestored",false as Any),("pciRestored",false),("sha256",""),
                                ("registryID","0x0"),("version",Int.max),("offset",-1),
                                ("changes",5000),("matched",0),("actual",[1]),("numeric","AA==")] {
                var mutated=fields
                mutated[key]=value
                let invalid=try JSONSerialization.data(withJSONObject:mutated)
                precondition(Map.saved(invalid,card:name)==nil,key)
            }
            let view=DeskCalibrationGrid(map:archived,input:i)
                .frame(width:886).padding(20).foregroundStyle(DeskColor.ink)
            try await DeskJackChecks.image(view,folder,name,926,640,stamp:"READ ONLY  ·  ARCHIVE")
            if i==0 {
                let review=try flagged(report)
                let attention=DeskCalibrationGrid(map:review,input:0)
                    .frame(width:886).padding(20).foregroundStyle(DeskColor.ink)
                try await DeskJackChecks.image(attention,folder,"warning",926,640,stamp:"SIMULATED TABLE FAULT")
                print("Invalid span flagged for",review.total-review.usable,"settings")
            } else {
                language.choose(.english)
                try await DeskJackChecks.image(view,folder,"english",926,640,stamp:"READ ONLY  ·  ARCHIVE")
                language.choose(.simplifiedChinese)
            }
            print(name,archived.usable,"of",archived.total,"archived settings verified and",live.total,"cache settings checked")
        }
        precondition(desk.request==before && desk.page.id==original && desk.devices.observation==observation)
        precondition(!desk.busy && !desk.armed && !desk.sdDisconnected && !desk.confirmSingle)
        try await DeskJackChecks.image(DeskWorkspace(desk:desk,language:language),folder,"device",1130,735)
        for i in 0...1 {
            let name=names[i]
            desk.focusDevice(i+1,trigger:true)
            guard let jack=DeskTriggerJack(desk.devices),let current=desk.currentJackTable(jack),
                  let saved=DeskCalibrationSource.saved(sources[i],card:name),
                  current.profile.sha256==saved.profile.sha256,!current.archived,saved.archived,
                  DeskCalibrationSource.saved(sources[1-i],card:name)==nil else {throw SD200Plan.changed}
            var count=0
            for fifty in [false,true] {
                for ac in [false,true] {
                    for rising in [false,true] {
                        for width in [0,500] {
                            let draft=DeskJackThreshold(fifty:fifty,ac:ac,rising:rising,level:"40",
                                automatic:width==0,width:String(width))
                            guard let r=draft.request(name),let p=TomicBNCPreview(r,profile:saved.profile),
                                  let q=TomicBNCPreview(r,profile:current.profile) else {throw SD200Plan.changed}
                            precondition(p.high==q.high && p.low==q.low && p.sameTripMV==q.sameTripMV &&
                                         p.estimatedRearmMV==q.estimatedRearmMV && p.estimatedTripMV==q.estimatedTripMV)
                            precondition(!p.applied && !p.captureAvailable && !q.applied && !q.captureAvailable)
                            precondition((draft.requestedReturn==nil)==(width==0))
                            count+=1
                        }
                    }
                }
            }
            precondition(count==16)
            language.choose(i==0 ? .simplifiedChinese:.english)
            let draft=DeskJackThreshold(fifty:i==1,ac:i==1,rising:i==0,level:"40",automatic:false,width:"500")
            let view=DeskJackComparator(card:name,table:saved,draft:.constant(draft))
                .frame(width:690).padding(20).background(DeskColor.panel).foregroundStyle(DeskColor.ink)
            try await DeskJackChecks.image(view,folder,"trig-"+name,786,410,stamp:"READ ONLY  ·  ARCHIVE")
            precondition(desk.currentJackTable(jack)?.archived==false && desk.devices.observation==observation)
            desk.showSampleInput(1,from:jack)
            precondition(desk.currentJackTable(jack)==nil && desk.devices.input==1 &&
                         !desk.armed && desk.sdTransfer==nil && desk.page.id==original)
            print(name,"TRIG",count,"archive and cache threshold pairs matched. No draft or hardware change.")
        }
        print("Saved and current tables isolated, missing pages, invalid checksums, wrong cards and stale connections rejected")
    }
}
