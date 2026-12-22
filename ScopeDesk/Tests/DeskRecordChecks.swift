import SwiftUI
import AppKit

/// Offline integration. Reopen actual saved recordings without starting
/// a device watcher and check layout changes all the way to plot samples.
@main @MainActor
enum DeskRecordChecks {
    static func main() async throws {
        let args=CommandLine.arguments
        guard args.count>=3 else {throw ScopeError("Use a new preview directory and one or more saved records.")}
        let output=URL(fileURLWithPath:args[1],isDirectory:true)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:false)
        _=NSApplication.shared
        let domain="ScopeDesk.RecordChecks."+UUID().uuidString
        let store=UserDefaults(suiteName:domain)!
        defer {store.removePersistentDomain(forName:domain)}
        let language=DeskLanguage(defaults:store,preferredLanguages:{["zh-Hans"]})
        try timing()
        for (index,path) in args.dropFirst(2).enumerated() {
            let url=URL(fileURLWithPath:path).standardizedFileURL
            if DeskStartReport.accepts(url.lastPathComponent) {
                try await checkReport(url,output:output,index:index,language:language)
            } else {
                try await check(url,output:output,index:index,language:language)
            }
        }
    }

    static func checkReport(_ url:URL,output:URL,index:Int,language:DeskLanguage) async throws {
        let desk=DeskModel(streamLibrary:nil)
        desk.devices.automatic=false
        let original=desk.frame.values,request=desk.request,id=desk.page.id
        let report=try DeskStartReport.read(url)
        let pair=url.lastPathComponent==DuoNoStart.filename
        precondition(report.fromFile && report.paired==pair && report.levels.expired)
        precondition(report.levels.frameSHA256==nil && report.filename==url.lastPathComponent)
        func open(_ file:URL,valid:Bool=true)async throws {
            desk.open(file)
            for _ in 0..<1500 where desk.busy {try await Task.sleep(nanoseconds:10_000_000)}
            if valid,let e=desk.error {throw ScopeError(e)}
            precondition(!desk.busy && !desk.running && !desk.armed && desk.hardware==nil)
            precondition(desk.page.id==id && desk.frame.values==original && desk.sdRecording==nil)
            precondition(desk.sdStartReport==(valid ? report:nil))
            precondition((desk.error==nil)==valid)
            desk.error=nil
        }
        // A window that opened for hardware, and a file opened before the
        // first passive inventory, must both show the receipt immediately.
        desk.showDevices()
        precondition(desk.devices.displaying)
        desk.sdDisconnected=true
        desk.confirmSingle=true
        try await open(url)
        precondition(!desk.sdDisconnected && !desk.confirmSingle && !desk.devices.followStartup)
        let prefix=String(index)+"-"+url.lastPathComponent
        try await image(desk,language:language,width:1130,url:output.appendingPathComponent(prefix+".png"))
        desk.configureAfterReport()
        precondition(desk.devices.displaying && desk.sdStartReport==nil && !desk.sdDisconnected)
        try await open(url)
        desk.revealPreviousRecording()
        precondition(!desk.devices.displaying && desk.sdStartReport==nil && desk.request==request)
        try await open(url)
        desk.configureAfterReport()
        precondition(desk.devices.displaying && desk.sdStartReport==nil)
        desk.returnFromDevices()
        let fresh=DeskModel(streamLibrary:nil)
        fresh.open(url)
        for _ in 0..<1500 where fresh.busy {try await Task.sleep(nanoseconds:10_000_000)}
        precondition(!fresh.busy && fresh.sdStartReport==report && !fresh.devices.followStartup)
        // The individual half of a paired run is not an independent receipt.
        if pair {
            for card in ["A","B"] {
                try await open(url.deletingLastPathComponent().appendingPathComponent(card+"-no-start.json"),valid:false)
            }
        }
        // A copied JSON on its own cannot establish an estimated level.
        let isolated=output.appendingPathComponent(prefix+"-missing",isDirectory:true)
        try FileManager.default.createDirectory(at:isolated,withIntermediateDirectories:false)
        let leaf=isolated.appendingPathComponent(report.filename)
        try FileManager.default.copyItem(at:url,to:leaf)
        try await open(leaf,valid:false)
        precondition(!desk.devices.displaying && desk.request==request)
        print(prefix,"verified no-start report; previous trace, equipment view and rejection cases passed")
    }

    static func timing() throws {
        func pulse(_ widths:[Int]) throws -> TraceMetrics {
            var samples=[0.0]
            for n in widths {
                samples.append(contentsOf:repeatElement(1.0,count:n/2))
                samples.append(contentsOf:repeatElement(0.0,count:n-n/2))
            }
            samples.append(1.0)
            return try ScopeDSP.measure(samples[...],intervalS:0.001)
        }
        let steady=try pulse([10,10,10])
        let short=try pulse([10,10])
        let irregular=try pulse([10,26,5,8,32,12])
        let dc=try ScopeDSP.measure([1,1,1,1,1][...],intervalS:0.001)
        precondition(steady.frequencyHz != nil && DeskPeriodNotice.warning(steady,timed:true)==nil)
        precondition(DeskPeriodNotice.warning(short,timed:true) == .fewCycles)
        precondition(DeskPeriodNotice.warning(irregular,timed:true) == .scattered)
        precondition(DeskPeriodNotice.warning(irregular,timed:false)==nil)
        precondition(DeskPeriodNotice.warning(dc,timed:true)==nil)
        precondition(DeskPeriodNotice.warning(nil,timed:true)==nil)
    }

    static func settle(_ desk:DeskModel) async throws -> DeskRecordDisplay {
        for _ in 0..<9000 where desk.busy {try await Task.sleep(nanoseconds:10_000_000)}
        if let e=desk.error {throw ScopeError(e)}
        guard !desk.busy,let view=desk.recordingDisplay,!desk.armed,desk.hardware==nil,
              !desk.sdDisconnected,desk.sdTransfer==nil else {throw ScopeError("No data-only replay")}
        return view
    }

    static func checkFocus(_ desk:DeskModel,first:DeskRecordDisplay,output:URL,prefix:String,
                           language:DeskLanguage) async throws {
        guard first.fullPairs else {
            desk.focusBuffer(.ns20,from:first)
            precondition(!desk.busy && desk.recordingDisplay==first && desk.bufferSpan==nil)
            return
        }
        desk.seekRecord(page:first.reference==1 ? 2:1,from:first)
        let offReference=try await settle(desk)
        precondition(offReference.number != first.reference && desk.bufferReferenceIndex==nil)
        desk.focusBuffer(.ns20,from:offReference)
        precondition(desk.busy)
        desk.focusBuffer(.ns4,from:offReference)
        var view=try await settle(desk)
        guard view.mode == .inputs,view.reference==view.number,desk.bufferSpan == .ns20,
              let index=desk.bufferReferenceIndex,desk.frame.time(index).map({abs($0)<1e-15})==true,
              desk.sdRecording?.file.path != nil else {throw SD200Plan.changed}
        let frame=desk.frame
        for span in FullRateSpan.allCases {
            desk.focusBuffer(span,from:view)
            precondition(!desk.busy && desk.recordingDisplay==view && desk.bufferSpan==span)
            let range=desk.viewport.range
            precondition(range.count==span.samples && range.contains(index))
            let seconds=desk.frame.time(range.upperBound-1)!-desk.frame.time(range.lowerBound)!
            precondition(abs(seconds-Double(span.rawValue)*1e-9)<1e-15)
            precondition(range.contains(desk.a) && range.contains(desk.b) && desk.frame.values==frame.values)
        }
        desk.resetBufferWindow(from:offReference)
        desk.focusBuffer(.ns4,from:offReference)
        precondition(!desk.busy && desk.bufferSpan == .ns500)
        desk.focusBuffer(.ns20,from:view)
        precondition(desk.viewport.range.count==51)
        try await image(desk,language:language,width:1130,url:output.appendingPathComponent(prefix+"-20ns.png"))
        if view.scale {
            desk.displayRecord(view,.millivolts)
            view=try await settle(desk)
            precondition(view.mode == .millivolts && desk.bufferSpan == .ns20)
        }
        if let other=view.sections.last,other != view.section {
            desk.selectRecord(other,from:view)
            view=try await settle(desk)
            precondition(view.section==other && desk.bufferSpan == .ns20)
            if desk.replayNavigation?.allows(-1)==true {
                desk.stepReplay(-1)
                view=try await settle(desk)
                precondition(view.section != other && desk.bufferSpan == .ns20)
                desk.stepReplay(1)
                view=try await settle(desk)
                precondition(view.section==other && desk.bufferSpan == .ns20)
            }
        }
        let originalMessage=desk.localizedStatus
        language.choose(.english)
        precondition(desk.localizedStatus != originalMessage && desk.localizedStatus.contains("page"))
        try await image(desk,language:language,width:1130,url:output.appendingPathComponent(prefix+"-20ns-en.png"))
        language.choose(.simplifiedChinese)
        precondition(desk.localizedStatus==originalMessage)
        desk.resetBufferWindow(from:view)
        precondition(!desk.busy && desk.bufferSpan==nil && desk.viewport.range==desk.recordRange)
        desk.displayRecord(view,.raw)
        var restored=try await settle(desk)
        if restored.section != first.section {
            desk.selectRecord(first.section,from:restored)
            restored=try await settle(desk)
        }
        precondition(restored.mode == .raw && restored.section==first.section && restored.number==first.reference)
        print(prefix,"6 nominal spans, 51 points, mode and segment changes, stale controls and return passed")
    }

    /// Render the empty measurement sheet and both outcomes with no PCI
    /// service. The displayed response is synthetic, independent of the file.
    static func toneScreens(_ recording:SD200Recording,output:URL,language:DeskLanguage) async throws {
        let sheet=DeskBufferTonePanel(recording:recording)
        let initial=NSRect(x:0,y:0,width:746,height:510)
        try await render(sheet.frame(width:initial.width,height:initial.height).background(DeskColor.panel),
                         bounds:initial,url:output.appendingPathComponent("tone-selection.png"))
        typealias T=DeskBufferTones
        func signal(_ hz:Double,_ peak:Double,_ clipped:Bool=false) throws -> T.Segment {
            var x=(0..<16384).map { (peak*sin(Double($0)*(2*Double.pi*hz/2.5e9))).rounded() }
            if clipped {x[5]=511}
            return try T.Segment([T.Fit.analyze(x)])
        }
        let reference=try signal(10e6,300)
        let a=T.Channel(index:0,impedance:50,bandMHz:500,mVPerCode:0.98,reference:reference,
                        comparison:try signal(500e6,212))
        let b=T.Channel(index:1,impedance:1_000_000,bandMHz:300,mVPerCode:0.97,reference:reference,
                        comparison:try signal(300e6,185,true))
        precondition(a.changeDB != nil && b.changeDB==nil)
        let report=T.Report(card:"A",reference:0,comparison:1,channels:[a,b])
        let size=NSRect(x:0,y:0,width:746,height:378)
        for english in [false,true] {
            language.choose(english ? .english:.simplifiedChinese)
            let ui=VStack(spacing:10) {
                Text(verbatim:"SIMULATED  ·  BUFFER").font(mono(13)).foregroundStyle(DeskColor.amber)
                DeskToneResultView(report:report)
            }.padding(22).frame(width:size.width,height:size.height)
                .background(DeskColor.panel).foregroundStyle(DeskColor.ink).environment(\.colorScheme,.dark)
            try await render(ui,bounds:size,url:output.appendingPathComponent(english ? "tones-en.png":"tones-zh.png"))
        }
        language.choose(.simplifiedChinese)
        print("Tone selection and stable/clipped bilingual comparison panels passed")
    }

    static func check(_ url:URL,output:URL,index:Int,language:DeskLanguage) async throws {
        let desk=DeskModel(streamLibrary:nil)
        desk.openSD200(url)
        guard let ticket=desk.sdOpening,ticket.name==url.lastPathComponent,ticket.files==1 else {
            throw ScopeError("Missing recording check view")
        }
        let first=try await settle(desk)
        if index==0,let item=desk.sdRecording,DeskBufferTones.supports(item) {
            try await toneScreens(item,output:output,language:language)
            precondition(desk.recordingDisplay==first && desk.hardware==nil)
        }
        let stored=desk.sdRecording?.clockProfiles ?? []
        for p in stored {
            let map=DeskCalibrationMap.recorded(p)
            precondition(map.archived && map.hash==p.sha256 && map.version==p.version && map.card==p.card)
            precondition(map.total==408 && map.usable==TomicScreening(p).usable)
        }
        precondition(desk.hardware==nil && desk.sdProfiles.isEmpty)
        print("Calibration maps from recording:",stored.map(\.card))
        precondition(desk.sdOpening==nil && ticket.snapshot.stage == .measurements && !ticket.snapshot.cancelled)
        let reference=desk.frame
        precondition(first.mode == .raw && first.number==first.reference)
        let prefix=String(index)+"-"+url.lastPathComponent
        precondition((first.timing != nil)==first.streaming)
        if let timing=first.timing {
            precondition(timing.rows.map(\.id)==first.sections)
            for row in timing.rows {
                let v=row.value
                precondition(row.nominal==8_000_000_000/RingReport.periodNS(v.seconds))
                precondition(row.total==v.lastEndUS && v.remainingUS==v.deadlineUS-row.total)
                precondition(row.nonMaster+row.master==v.fetch.totalUS && row.nonMaster>=0)
                precondition(row.preRead==v.lastEndUS-v.fetch.totalUS && timing.maximum>=row.nominal)
                if let d=v.blockInterval {
                    let block=v.retainedBytes/(d.count+1)
                    precondition(d.totalUS==row.span && d.count>0 && row.span>0)
                    precondition(row.retained==d.count*block*1_000_000/row.span)
                    precondition(timing.maximum>=row.retained!)
                } else {precondition(row.retained==nil && row.span==0)}
            }
            let encoded=try JSONEncoder().encode(timing.rows.map(\.value))
            try encoded.write(to:output.appendingPathComponent(prefix+"-timing.json"),options:.withoutOverwriting)
            let bounds=NSRect(x:0,y:0,width:484,height:timing.rows.count==2 ? 535:342)
            let content=DeskTimingPanel(timing:timing)
                .frame(width:bounds.width,height:bounds.height)
                .background(DeskColor.background).environment(\.colorScheme,.dark)
            try await render(content,bounds:bounds,url:output.appendingPathComponent(prefix+"-timing.png"))
        }
        if first.segmentCard != nil {
            precondition(Set(first.sections.map(first.label)).count==first.sections.count)
            precondition(first.label(first.section) != first.section)
            let title="SD200 · "+first.section+" · ADC"
            precondition(first.sourceLabel(title)=="SD200 · "+first.label(first.section)+" · ADC")
        }
        if first.paired {
            desk.displayRecord(first,.inputs)
            var pair=try await settle(desk)
            guard pair.mode == .inputs,desk.sdNominalClock==first.clock,
                  desk.frame.count==reference.count*2,
                  desk.frame.channels.count*2==reference.channels.count else {
                throw ScopeError("Wrong view for "+prefix)
            }
            let cols=reference.channels.map {reference.values[$0]!}
            for (i,name) in desk.frame.channels.enumerated() {
                let left=cols[first.streamPairs ? i:2*i]
                let right=cols[first.streamPairs ? i+2:2*i+1]
                let trace=desk.frame.values[name]!
                for n in left.indices {
                    precondition(trace[n*2]==left[n] && trace[n*2+1]==right[n])
                }
            }
            desk.displayRecord(first,.raw)
            precondition(!desk.busy && desk.page.id==pair.pageID)
            if first.scale {
                desk.displayRecord(pair,.millivolts)
                pair=try await settle(desk)
                precondition(pair.mode == .millivolts && desk.sdEstimatedMV && desk.sdNominalClock)
                precondition(desk.frame.values.values.allSatisfy { $0.allSatisfy(\.isFinite) })
            } else {
                desk.displayRecord(pair,.millivolts)
                precondition(!desk.busy && desk.page.id==pair.pageID && !desk.sdEstimatedMV)
            }
            let notices=desk.frame.channels.compactMap { DeskPeriodNotice.warning(desk.stats[$0],timed:desk.frame.intervalS != nil) }
            print(prefix,"timing warnings",notices.filter { $0 == .scattered }.count,"irregular,",
                  notices.filter { $0 == .fewCycles }.count,"too few cycles")
            try await image(desk,language:language,width:index%2==0 ? 1130:1350,
                            url:output.appendingPathComponent(prefix+"-inputs.png"))
            desk.displayRecord(pair,.raw)
            let raw=try await settle(desk)
            precondition(raw.mode == .raw && raw.number==first.number && !desk.sdNominalClock)
            precondition(desk.frame.values==reference.values && desk.frame.channels==reference.channels)
        }
        try await checkFocus(desk,first:try await settle(desk),output:output,prefix:prefix,language:language)
        var current=try await settle(desk)
        desk.seekRecord(page:0,from:current)
        desk.seekRecord(page:current.total+1,from:current)
        desk.selectRecord("missing",from:current)
        precondition(!desk.busy && desk.page.id==current.pageID)
        if current.total>1 {
            let n=current.number==1 ? 2:current.number-1
            desk.seekRecord(page:n,from:current)
            current=try await settle(desk)
            precondition(current.number==n && first.section==current.section)
        }
        if let last=current.sections.last,last != current.section {
            let offset=current.number
            desk.selectRecord(last,from:current)
            current=try await settle(desk)
            precondition(current.section==last)
            if current.streaming {precondition(current.number==offset)}
        }
        precondition(current.timing==first.timing)
        if current.number != current.reference {
            desk.seekRecord(page:current.reference,from:current)
            current=try await settle(desk)
            precondition(current.reference==current.number)
        }
        if !first.paired || index==0 {
            try await image(desk,language:language,width:1130,url:output.appendingPathComponent(prefix+"-raw.png"))
        }
        if index==0 || current.streaming || url.pathExtension=="pxjoint" {
            try await cancelCheck(desk,url:url,screen:output.appendingPathComponent(prefix+"-opening.png"))
        }
        print(prefix,first.sections.count,"sections",first.total,"pages",reference.count*reference.channels.count,"words",first.modes.count,"layouts")
    }

    static func cancelCheck(_ desk:DeskModel,url:URL,screen:URL) async throws {
        guard desk.frame.count>260,let prior=desk.recordingDisplay else {return}
        desk.cursors=true
        desk.a=49
        desk.b=143
        desk.viewport.set(first:11,count:202)
        let visible=desk.viewport.range
        let count=desk.history.count
        let folder=desk.sdFolder
        let original=desk.frame.values
        desk.openSD200(url)
        guard let active=desk.sdOpening,desk.busy else {throw SD200Plan.changed}
        var measured=false
        for _ in 0..<5000 {
            if !desk.busy {break}
            if let pass=active.snapshot.count,pass.done>0,pass.done<pass.total {
                measured=true
                break
            }
            try await Task.sleep(nanoseconds:2_000_000)
        }
        if measured {
            let domain="ScopeDesk.CancelTest."+UUID().uuidString
            let isolated=UserDefaults(suiteName:domain)!
            defer {isolated.removePersistentDomain(forName:domain)}
            let lang=DeskLanguage(defaults:isolated,preferredLanguages:{["zh-Hans"]})
            try await image(desk,language:lang,width:1130,url:screen)
        }
        // Small records may finish before this test gets a display frame.
        guard desk.sdOpening === active else { _=try await settle(desk);return }
        let began=ProcessInfo.processInfo.systemUptime
        desk.stop()
        precondition(active.snapshot.cancelled)
        let latest=try await settle(desk)
        precondition(desk.sdOpening==nil && latest==prior && desk.sdFolder==folder)
        precondition(desk.history.count==count && desk.a==49 && desk.b==143 && desk.cursors)
        precondition(desk.viewport.range==visible && desk.frame.values==original)
        print(url.pathExtension,"cancelled",measured,"visible pass",String(format:"%.3f",ProcessInfo.processInfo.systemUptime-began),"s")
    }

    static func image(_ desk:DeskModel,language:DeskLanguage,width:CGFloat,url:URL) async throws {
        let bounds=NSRect(x:0,y:0,width:width,height:width<1200 ? 735:842)
        let content=DeskWorkspace(desk:desk,language:language)
            .frame(width:width,height:bounds.height).environment(\.colorScheme,.dark)
        try await render(content,bounds:bounds,url:url)
    }

    static func render<V:View>(_ content:V,bounds:NSRect,url:URL) async throws {
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        let host=NSHostingView(rootView:content)
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds:230_000_000)
        host.layoutSubtreeIfNeeded()
        guard let rep=host.bitmapImageRepForCachingDisplay(in:bounds) else {throw SD200Plan.changed}
        host.cacheDisplay(in:bounds,to:rep)
        guard let png=rep.representation(using:.png,properties:[:]),png.count>15000 else {throw SD200Plan.changed}
        try png.write(to:url,options:.withoutOverwriting)
    }
}
