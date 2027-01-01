import AppKit
import SwiftUI

/// The analysis window, the History page, the record selector and the record
/// file of the hardware trigger. No driver. Files go to a temporary folder.
@MainActor enum RecordWindowTests {
    nonisolated static func settings(_ points:Int,divider:Int=1,at:Int=500,dual:Bool=false)->LiveRefSettings {
        let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        var s=LiveRefSettings(id:id,input:0,rising:true,steps:16,points:points,hold:true,batch:true,dual:dual)
        s.position=at
        s.io.divider=divider
        return s
    }
    /// CH 0 rises at the trigger. CH 1 has the record number and a ramp.
    nonisolated static func code(_ channel:Int,_ n:Int,_ number:Int,_ place:Int)->Int {
        channel==0 ? (((n-place)%512+512)%512<256 ? 300:-300):(n+7*number)%997-498
    }
    static func frame(_ s:LiveRefSettings,_ number:Int,prior:LiveRefFrame?,event:Bool=true)->LiveRefFrame {
        var words=[Int16](repeating:0,count:s.points*2)
        if let one=s.io.oneChannel {
            for i in 0..<s.samples {
                let t=Double(i-s.sampleBefore)*0.2
                let value=30+220*sin(2*Double.pi*0.07*t)+18*sin(2*Double.pi*0.21*t)
                words[i/4*4+[0,2,1,3][i%4]]=Int16(value.rounded())<<6
            }
            precondition(s.inputs==[one.input])
        } else {for n in 0..<s.points {
            for ch in 0...1 {
                let at=n/2*4+(s.io.divider==1 ? ch*2+n%2:n%2*2+ch)
                words[at]=Int16(code(ch,n,number,s.visibleBefore)<<6)
            }
        }}
        var header=[UInt64](repeating:0,count:s.headerWords)
        header[14]=prior?.reference ?? 0
        header[15]=UInt64(number)*100_000+1000
        let scales=(0...1).map {CenteredLevels.Scale(input:$0,columns:[],offsetDAC:0,mvPerCode:0.5,zeroMV:Double($0)*3)}
        var frame=LiveRefFrame(settings:s,ordinal:event ? 1:number,scales:scales,activeMV:s.levelMV,rearmMV:s.levelMV-25,
            timing:AnalogTiming(digitalStart:UInt64(number)*100_000,reference:header[15],divisor:s.io.divider),header:header,
            bytes:words.withUnsafeBytes {Data($0)},tableSHA256:String(repeating:"0",count:64))
        if s.paged {
            frame.slotZero=Double(s.sampleBefore)
            frame.slotIdentity=UUID()
        }
        if event {
            let t=UInt64(number)*1000
            frame.event=RecordRing.Event(number:number,missed:0,run:0,record:number,armedUS:t,observedUS:t+1,readUS:t+2,
                                         publishedUS:t+3,dmaUS:1,transfers:1,backlog:0)
        }
        return frame
    }
    static func run(_ s:LiveRefSettings,_ numbers:ClosedRange<Int>,capacity:Int)throws->LiveRefHistory {
        var list=LiveRefHistory(capacity:capacity),counters=RecordRing.Counters()
        for n in numbers {
            counters.triggers=n;counters.received=n;counters.arms=1
            try list.append([frame(s,n,prior:list.latest)],counters,seconds:Double(n))
        }
        return list
    }
    static func settle(_ text:String,_ done:()->Bool) async throws {
        for _ in 0..<400 where !done() {try await Task.sleep(nanoseconds:5_000_000)}
        precondition(done(),text)
    }

    static func geometry() {
        precondition(RecordWindow.choices(4096)==[1024,2048,4096] && RecordWindow.choices(1<<29).count==20)
        precondition(RecordWindow().count(16384)==16384 && RecordWindow().count(1<<20)==65536)
        precondition(RecordWindow.whole.range(1<<20,place:9,trigger:9)==0..<(1<<20))
        // The trigger keeps its relative place, at any position in the record.
        for place in [0,1000,16384,65000,65536] {
            let r=RecordWindow(samples:4096).range(65536,place:place,trigger:place)
            precondition(r.count==4096 && r.lowerBound>=0 && r.upperBound<=65536)
            precondition(place==65536 || r.contains(place))
            precondition(abs(Double(place-r.lowerBound)/4096-Double(place)/65536)<0.001)
        }
        // A moved window stops at both ends and stays with the trigger.
        let window=RecordWindow(samples:4096)
        let left=window.centered(on:-5,65536,place:32768,trigger:32768),right=window.centered(on:1<<30,65536,place:32768,trigger:32768)
        precondition(left.range(65536,place:32768,trigger:32768)==0..<4096 && right.range(65536,place:32768,trigger:32768)==61440..<65536)
        let moved=window.centered(on:40000,65536,place:32768,trigger:32768)
        precondition(moved.range(65536,place:32768,trigger:32768)==37952..<42048 && moved.range(65536,place:32768,trigger:32800)==37984..<42080)
    }

    /// Every window shows the codes of the record at that place.
    static func deep() async throws {
        let points=DeepViewTests.points,trigger=points/2+101
        for divider in [1,50] {
            let record=try DeepViewTests.record(trigger,ordinal:1,divider:divider),next=try DeepViewTests.record(points/2-37,ordinal:2,divider:divider)
            let names=divider==1 ? ScopeFrame.pairNames:ScopeFrame.streamPairLabels(divider)
            let desk=DeskModel()
            func check(_ window:RecordWindow,_ record:DeepBuffer.Capture,_ trigger:Int,line:UInt=#line) {
                let origin=DeepBufferView.Origin(record,window),shown=desk.historyTrace!
                let step=shown.span/desk.frame.count,first=origin.first+origin.points-shown.behind-shown.span
                precondition(desk.retainedSamples==origin.points && desk.memoryStart==origin.first && desk.memoryOverview?.span==origin.points,line:line)
                precondition(shown.behind>=0 && first>=origin.first && first+shown.span<=origin.first+origin.points,"Outside the window",line:line)
                precondition(desk.frame.first*step==first && desk.frame.metadata.details["onboardFirstSample"]==String(first),line:line)
                for ch in 0...1 {
                    let values=desk.frame.values[names[ch]]!
                    for i in Swift.stride(from:0,to:values.count,by:max(1,values.count/3000)) {
                        precondition(values[i]==Double(DeepViewTests.code(ch,first+i*step,trigger))*0.5+Double(ch)*3,line:line)
                    }
                }
                // Zero on the time axis stays on the captured edge.
                precondition(abs((0-desk.frame.startS!)/desk.frame.intervalS!-desk.liveReferenceGuide!.edge)<0.01,line:line)
                let place=Double(first)+desk.liveReferenceGuide!.edge*Double(step)
                precondition(abs(place-Double(trigger))<1e-6,line:line)
                // The overview has the extrema of this part only.
                let trace=desk.memoryOverview!.traces[names[1]]!.samples,width=2*origin.points/trace.count
                for i in Swift.stride(from:0,to:trace.count/2,by:max(1,trace.count/40)) {
                    let codes=(0..<width).map {DeepViewTests.code(1,origin.first+i*width+$0,trigger)}
                    precondition(trace[2*i]==Double(codes.min()!)*0.5+3 && trace[2*i+1]==Double(codes.max()!)*0.5+3,line:line)
                }
            }
            var samples=[1024,8192,32768,65536,1<<19]
            samples.append(.max)
            for n in samples {
                for start in [nil,-points,points,-200_001,70_001] {
                    let window=RecordWindow(samples:n,start:start)
                    let changed=try await desk.refreshDeep(record,window:window,corrected:false)
                    precondition(changed || n == .max)
                    precondition(desk.horizontalView==ScopeViewport(0..<min(n,points)) || n == .max)
                    check(window,record,trigger)
                    let again=try await desk.refreshDeep(record,window:window,corrected:false)
                    precondition(!again)
                    // Both ends and the middle at full detail.
                    for place in [0,window.count(points)/2,points] {
                        var view=desk.horizontalView
                        view.set(first:place,count:500)
                        desk.moveHorizontal(view)
                        _=try await desk.refreshDeep(record,window:window,corrected:false)
                        check(window,record,trigger)
                    }
                    desk.resetTime()
                    _=try await desk.refreshDeep(record,window:window,corrected:divider==1)
                    let shown=desk.historyTrace!
                    precondition(shown.behind>=0 && shown.behind+shown.span<=window.count(points))
                    _=try await desk.refreshDeep(record,window:window,corrected:false)
                }
            }
            // A window that moves keeps the zoom. Another length shows all of
            // it. Neither adds to the list of recent frames.
            let recent=desk.history.count
            _=try await desk.refreshDeep(record,window:RecordWindow(samples:65536),corrected:false)
            precondition(desk.horizontalView.travel==0)
            desk.zoomTime(8,anchor:0.5)
            _=try await desk.refreshDeep(record,window:RecordWindow(samples:65536),corrected:false)
            let zoomed=desk.horizontalView
            _=try await desk.refreshDeep(record,window:RecordWindow(samples:65536,start:100_000),corrected:false)
            precondition(desk.horizontalView==zoomed && desk.history.count==recent)
            // The trigger is outside. Its button asks for the window back.
            var asked=0
            desk.showTriggerWindow={asked+=1}
            desk.showDeepTrigger()
            precondition(asked==1 && desk.horizontalView==zoomed)
            _=try await desk.refreshDeep(record,window:RecordWindow(samples:65536),corrected:false)
            desk.showDeepTrigger()
            precondition(asked==1)
            // The next record keeps the zoom and the place of the edge.
            var close=desk.horizontalView
            close.set(first:32768-300,count:900)
            desk.moveHorizontal(close,panning:false)
            _=try await desk.refreshDeep(record,window:RecordWindow(samples:65536),corrected:false)
            let edge=desk.hardwareTriggerFraction(0.5)
            _=try await desk.refreshDeep(next,window:RecordWindow(samples:65536),corrected:false)
            precondition(desk.horizontalView==close && abs(desk.hardwareTriggerFraction(0.5)-edge)<0.002)
            check(RecordWindow(samples:65536),next,points/2-37)
            // Another window replaces a frame that covers the record.
            desk.restore(desk.history.last!)
            while desk.locked {try await Task.sleep(nanoseconds:5_000_000)}
            let covered=try await desk.refreshDeep(next,window:RecordWindow(samples:4096),corrected:false)
            desk.returnToDeep()
            let shown=try await desk.refreshDeep(next,window:RecordWindow(samples:4096),corrected:false)
            precondition(!covered && shown && desk.retainedSamples==4096)
            check(RecordWindow(samples:4096),next,points/2-37)
            // A clip of a wide view gets these samples of the record.
            desk.resetTime()
            _=try await desk.refreshDeep(next,window:.whole,corrected:false)
            precondition(desk.deepSelection==0..<points)
            _=try await desk.refreshDeep(next,window:RecordWindow(samples:1<<19,start:-1000),corrected:false)
            let origin=DeepBufferView.Origin(next,RecordWindow(samples:1<<19,start:-1000))
            precondition(desk.deepSelection==origin.first..<(origin.first+(1<<19)))
        }
    }

    static func short() throws {
        for points in LiveRefSettings.sizes {
            for divider in [1,50] {
                for at in [0,500,999] {
                    let s=settings(points,divider:divider,at:at),frame=frame(s,3,prior:nil)
                    let display=try LiveRefDisplay(frame,enabled:false),whole=try DeskFeed.Clip(reference:display)
                    precondition(whole.frame.count==points)
                    for n in [1024,points/2,points] {
                        for start in [nil,-points,points,57] {
                            let window=RecordWindow(samples:n,start:start),clip=try DeskFeed.Clip(reference:display,window:window)
                            let first=window.range(display).lowerBound
                            precondition(clip.frame.count==n && abs(clip.reference!.edge+Double(first)-frame.zero)<1e-9)
                            for name in whole.frame.channels {
                                precondition(clip.frame.values[name]!.elementsEqual(whole.frame.values[name]![first..<(first+n)]))
                            }
                            precondition(clip.reference!.pretrigger!.length==Double(points))
                            precondition(abs((0-clip.frame.startS!)/clip.frame.intervalS!-clip.reference!.edge)<1e-6)
                        }
                    }
                    // The History page has the extrema of every sample.
                    let tiles=RecordEnvelope.tiles(frame),width=points/tiles.count
                    precondition(tiles.count==RecordEnvelope.columns)
                    for i in Swift.stride(from:0,to:tiles.count,by:37) {
                        let codes=(i*width..<(i+1)*width).map {code(1,$0,3,s.visibleBefore)}
                        precondition(Int(tiles[i].lo1)==codes.min()! && Int(tiles[i].hi1)==codes.max()!)
                    }
                }
            }
        }
    }

    static func files() throws {
        let fs=FileManager.default,root=fs.temporaryDirectory.appendingPathComponent("record-window-\(UUID().uuidString)",isDirectory:true)
        try fs.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? fs.removeItem(at:root)}
        for (points,divider,at) in [(4096,1,500),(16384,50,123)] {
            // The ring has already dropped the first records of this run.
            let list=try run(settings(points,divider:divider,at:at),1...30,capacity:20)
            let folder=try RecordFile.save(list,in:root),copy=try RecordFile.open(folder)
            precondition(copy.frames.count==20 && copy.frames.first?.id==11 && copy.stream==list.stream && copy.full)
            for (a,b) in zip(list.frames,copy.frames) {
                precondition(a.bytes==b.bytes && a.settings==b.settings && a.scales==b.scales && a.timing==b.timing && a.header==b.header &&
                             a.event==b.event && a.id==b.id && a.label==b.label && a.zero==b.zero && a.tableSHA256==b.tableSHA256)
            }
            let names=try fs.contentsOfDirectory(atPath:root.path)
            precondition(names.allSatisfy {!$0.hasPrefix(".partial")})
            // One changed bit or a missing part is refused.
            let codes=folder.appendingPathComponent(RecordFile.codes),good=try Data(contentsOf:codes)
            var bad=good
            bad[bad.count/2]^=64
            for data in [bad,good.dropLast(points*4)] {
                try Data(data).write(to:codes)
                do {_=try RecordFile.open(folder);fatalError("Accepted damaged records")} catch {}
            }
        }
        // One arm per record: ordinals instead of trigger numbers.
        var arms=LiveRefHistory(capacity:8)
        for n in 5...9 {try arms.append(frame(settings(4096),n,prior:arms.latest,event:false),seconds:Double(n))}
        let copy=try RecordFile.open(RecordFile.save(arms,in:root))
        precondition(copy.frames.map(\.id)==[5,6,7,8,9] && copy.stream==nil && copy.hits==5)
        do {_=try RecordFile.save(LiveRefHistory(),in:root);fatalError("Saved nothing")} catch {}
    }

    static func guardedTail() throws {
        let n=LiveRefSettings.largestRecord,s=settings(n),f=frame(settings(4096),1,prior:nil)
        precondition(n==(1<<29)-288 && RecordWindow.choices(n).last==n)
        // A sparse allocation, touched only at the last sample. Both the
        // small bins and the reduced overview have a partial final bin.
        var data=Data(count:n*4)
        data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
            raw.storeBytes(of:Int16(320<<6),toByteOffset:n*4-6,as:Int16.self)
        }
        var frame=LiveRefFrame(settings:s,ordinal:1,scales:f.scales,activeMV:f.activeMV,rearmMV:f.rearmMV,
                               timing:f.timing,header:f.header,bytes:data)
        frame.slotZero=Double(s.visibleBefore);frame.slotIdentity=UUID()
        let record=MemoryRecord(frame)!
        for columns in [2048,4096,1<<18] {
            let width=RecordEnvelope.columnWidth(n,columns:columns)
            let tail=try record.summary(((columns-2)*width)..<n,width:width)
            precondition(tail.count==2 && tail[0].hi0==0 && tail[1].hi0==320)
        }
    }

    static func pagedSelection() async throws {
        for divider in [1,50,2500] {
            let s=settings(1<<18,divider:divider,at:917)
            let rx=DeskLiveReceiver(s.id),desk=DeskModel()
            rx.selectPoints(s.points)
            rx.history=try run(s,1...2,capacity:2)
            rx.selectRecord(0)
            let first=rx.windowedRecord!
            let original=first.identity
            precondition(rx.presentation==nil && rx.held && rx.canSaveRecords && !rx.canExport)
            var changed=try await desk.refreshDeep(first,window:rx.window,corrected:false)
            precondition(changed && desk.frame.metadata.details["triggerRecord"]=="1")
            // Neither a different depth selection nor a reuse of the slot
            // may change the current picture, its timebase or its identity.
            rx.selectPoints(4096)
            rx.history=try run(s,3...4,capacity:2)
            precondition(rx.held && rx.showing?.id==1 && rx.recordIndex==nil && !rx.fullSlot && rx.windowed)
            precondition(rx.windowedRecord?.identity==original && rx.recordShape.points==s.points &&
                         rx.recordShape.sampleNS==s.io.sampleNS && rx.recordShape.trigger==Double(s.visibleBefore))
            changed=try await desk.refreshDeep(rx.windowedRecord!,window:rx.window,corrected:false)
            precondition(!changed && desk.frame.metadata.details["triggerRecord"]=="1")
            rx.hold(false)
            precondition(rx.showing?.id==4 && rx.windowedRecord?.identity != original)
            let recent=rx.windowedRecord!
            changed=try await desk.refreshDeep(recent,window:.whole,corrected:false)
            precondition(changed && desk.frame.metadata.details["triggerRecord"]=="4")
            let width=desk.historyTrace!.span/desk.frame.count
            for ch in 0...1 {
                let row=desk.frame.values[desk.frame.channels[ch]]!
                for i in [0,1,row.count/2,row.count-1] {
                    let j=width*(desk.frame.first+i)
                    precondition(row[i]==Double(code(ch,j,4,s.visibleBefore))*0.5+Double(ch)*3)
                }
            }
            let full=try RecordEnvelope.tiles(recent)
            precondition(full.count==2048 && full[0].lo1==Int16(code(1,0,4,0)) &&
                         full[0].hi1==Int16(code(1,s.points/2048-1,4,0)))
            rx.history=try run(settings(4096),1...2,capacity:2)
            try await settle("compact after multi-record") {rx.preview?.frame.id==2}
            rx.selectPoints(s.points)
            precondition(rx.fullSlot && !rx.windowed && rx.canExport && rx.recordShape.points==4096)
        }
    }

    static func selection() async throws {
        let s=settings(4096),rx=DeskLiveReceiver(s.id)
        rx.selectPoints(4096)
        rx.history=try run(s,1...20,capacity:16)
        try await settle("latest") {rx.preview?.frame.id==20}
        precondition(rx.recordIndex==15 && rx.canSelectRecord && !rx.held && rx.canExport)
        for n in 1...20 {precondition(rx.history.frames.index(of:n)==(n<5 ? nil:n-5))}
        rx.selectRecord(-4)
        try await settle("first") {rx.preview?.frame.id==5 && rx.canExport}
        precondition(rx.held && rx.recordIndex==0)
        // The run goes on and overwrites the record on screen. It stays.
        rx.history=try run(s,1...60,capacity:16)
        try await Task.sleep(nanoseconds:60_000_000)
        precondition(rx.showing?.id==5 && rx.preview?.frame.id==5 && rx.recordIndex==nil)
        rx.selectRecord(3)
        try await settle("fourth") {rx.preview?.frame.id==48}
        rx.hold(false)
        try await settle("follow") {rx.preview?.frame.id==60}
        rx.hold(true)
        precondition(rx.position==60)
        rx.position=nil
        // Lengths keep the center of a moved window, and "whole" stays whole.
        precondition(rx.window==RecordWindow() && rx.recordShape.range(rx.window)==0..<4096)
        rx.selectWindow(1024)
        precondition(rx.recordShape.range(rx.window)==1536..<2560)
        rx.moveWindow(to:0.75)
        precondition(rx.recordShape.range(rx.window)==2560..<3584)
        rx.selectWindow(2048)
        precondition(rx.recordShape.range(rx.window)==2048..<4096)
        rx.selectWindow(4096)
        precondition(rx.window.count(1<<20)==1<<20)

        let root=FileManager.default.temporaryDirectory.appendingPathComponent("record-select-\(UUID().uuidString)",isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:root)}
        precondition(rx.canSaveRecords)
        rx.saveRecords(in:root)
        try await settle("save") {!rx.savingRecords}
        let folder=rx.savedRecords!,other=DeskLiveReceiver(s.id)
        other.selectPoints(LiveRefSettings.largestRecord)
        other.openRecords(folder)
        try await settle("open") {!other.openingRecords && other.preview?.frame.id==60}
        precondition(!other.windowed && other.message==nil && other.replayingRecords && !other.canSaveRecords)
        precondition(other.history.frames.count==16 && other.status==L("Replay"))
        other.openRecords(root)
        try await settle("refuse") {!other.openingRecords}
        precondition(other.message != nil && other.history.frames.count==16)
    }
    /// The pages as the user sees them: canvas, History and back.
    static func pages(_ folder:URL?=nil) async throws {
        _=NSApplication.shared
        let s=settings(16384),rx=DeskLiveReceiver(s.id),desk=DeskModel()
        let console=DeskFleetConsole(inventory:{_ in []},prepare:{_ in fatalError("No hardware operation")})
        rx.selectPoints(16384)
        rx.history=try run(s,1...30,capacity:30)
        let size=NSSize(width:1280,height:760),bounds=NSRect(origin:.zero,size:size)
        let view=DeskLiveRefDetails(rx:rx,console:console,owner:desk,softwareTrigger:{}).background(DeskColor.background)
            .frame(width:size.width,height:size.height)
            .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink).tint(DeskColor.accent)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        let host=NSHostingView(rootView:view)
        host.frame=bounds
        window.contentView=host
        defer {window.contentView=nil;window.close()}
        func canvas(_ view:NSView)->DeskModel? {
            (view as? PlotTrackpad.Receiver)?.desk ?? view.subviews.lazy.compactMap(canvas).first
        }
        func wait(_ text:String,_ done:()->Bool) async throws {
            for _ in 0..<400 {
                host.layoutSubtreeIfNeeded()
                if done() {return}
                try await Task.sleep(nanoseconds:10_000_000)
            }
            fatalError(text)
        }
        func save(_ name:String) throws {
            guard let folder,let rep=host.bitmapImageRepForCachingDisplay(in:bounds) else {return}
            host.cacheDisplay(in:bounds,to:rep)
            try rep.representation(using:.png,properties:[:])!.write(to:folder.appendingPathComponent(name+".png"),options:.withoutOverwriting)
        }
        try await wait("No canvas") {canvas(host)?.frame.count==16384}
        let model=canvas(host)!
        precondition(model.frame.metadata.details["triggerRecord"]=="30")
        // The window reaches the canvas, and so does another record.
        rx.selectWindow(4096)
        rx.moveWindow(to:0.2)
        try await wait("Window") {model.frame.count==4096 && abs(model.liveReferenceGuide!.edge-(8192-1228))<1}
        rx.selectRecord(11)
        try await wait("Record") {model.frame.metadata.details["triggerRecord"]=="12"}
        precondition(model.frame.count==4096)
        for (i,v) in model.frame.values[ScopeFrame.pairNames[1]]!.enumerated() where i%97==0 {
            precondition(v==Double(code(1,1228+i,12,8192))*0.5+3)
        }
        try save("record-canvas")
        model.zoomTime(4)
        let zoom=model.viewport
        rx.showsHistory=true
        try await wait("History") {canvas(host)==nil}
        try await Task.sleep(nanoseconds:200_000_000)
        try save("record-pages")
        // The canvas goes on behind the page.
        rx.selectRecord(20)
        try await wait("Record behind the page") {model.frame.metadata.details["triggerRecord"]=="21"}
        rx.position=nil
        rx.window.start=nil
        try await wait("Trigger") {model.frame.metadata.details["triggerRecord"]=="30" && abs(model.liveReferenceGuide!.edge-2048)<1}
        rx.showsHistory=false
        try await wait("Canvas") {canvas(host) != nil}
        precondition(canvas(host)===model && model.viewport==zoom)
    }
    static func historyZoom() async throws {
        let sampler=HistorySampler()
        for n in [16384,262144] {
            for divisor in [1,50] {
                let s=settings(n,divider:divisor),f=frame(s,3,prior:nil)
                let deep=MemoryRecord(f)
                for span in [0..<n,113..<8304,123..<342,(n-99)..<n,(n-1)..<n] {
                    let view=try await sampler.read(f,deep:deep,other:deep==nil ? f:nil,range:span)
                    if span.count==n {
                        var motion=HistoryMotion()
                        motion.zoom(n,anchor:0.25,delta:0.5,began:true,ended:false)
                        motion.zoom(n,anchor:0.8,delta:0.5,began:false,ended:true)
                        let zoom=motion.viewport(n)
                        precondition(zoom.range.count==n/2 && zoom.index(at:0.25)==n/4)
                        func scroll(_ x:Double,_ y:Double,_ began:Bool,_ inertia:Bool=false) {
                            motion.scroll(n,view:view,automatic:true,location:CGPoint(x:200,y:125),
                                          size:CGSize(width:800,height:400),dx:x,dy:y,began:began,momentum:inertia)
                        }
                        scroll(-200,2,true)
                        precondition(motion.viewport(n).range.lowerBound==zoom.range.lowerBound+n/8)
                        scroll(-800,0,false,true)
                        precondition(motion.viewport(n).range.upperBound==n)
                        scroll(0,120,true)
                        scroll(300,120,false,true)
                        precondition(motion.vertical[deep==nil ? 1:0]?.gain==2 && motion.vertical.count==1)
                        precondition(motion.viewport(n).range.upperBound==n)
                        motion.smartZoom(n,anchor:0.5)
                        precondition(motion.viewport(n).travel==0 && motion.vertical.isEmpty)
                    }
                    let first=Int(view.firstSample),end=Int(view.endSample)
                    precondition(first<=span.lowerBound && end>=span.upperBound && end<=n)
                    let width=(end-first)/view.columns.count
                    precondition((view.detail != nil)==(width==1))
                    precondition((view.crossing != nil)==span.contains(s.visibleBefore))
                    for j in stride(from:0,to:view.columns.count,by:17) {
                        let start=first+j*width
                        let codes=(start..<(start+width)).map {code(1,$0,3,s.visibleBefore)}
                        let t=view.columns[j]
                        precondition(Int(t.lo1)==codes.min() && Int(t.hi1)==codes.max())
                        if deep==nil {precondition(view.other?[j].lo1==t.lo1)}
                    }
                }
            }
        }
    }
    static func run() async throws {
        try await historyZoom()
        geometry()
        try await pages()
        try short()
        try files()
        try await selection()
        try guardedTail()
        try await pagedSelection()
        try await deep()
        print("Record window: placement, short and deep canvas, envelope, record files, selection, hold and pages passed")
    }

    /// The whole record with the analysis window marked on it.
    static func render(_ folder:URL) async throws {
        try await pages(folder)
        let s=settings(65536),rx=DeskLiveReceiver(s.id)
        rx.selectPoints(65536)
        rx.history=try run(s,1...12,capacity:12)
        rx.selectWindow(16384)
        rx.moveWindow(to:0.7)
        rx.selectRecord(7)
        try await settle("record") {rx.preview?.frame.id==8}
        let size=NSSize(width:1180,height:680)
        let page=DeskRecordHistory(rx:rx,navigation:AnyView(Text("Live")),recordMenu:AnyView(EmptyView()),actions:AnyView(EmptyView()),
                                   progress:nil,analyze:{})
            .frame(width:size.width,height:size.height).background(DeskColor.background)
            .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink).tint(DeskColor.accent)
        let bounds=NSRect(origin:.zero,size:size)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        let host=NSHostingView(rootView:page)
        host.frame=bounds
        window.contentView=host
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(nanoseconds:400_000_000)
        host.layoutSubtreeIfNeeded()
        guard let rep=host.bitmapImageRepForCachingDisplay(in:bounds) else {throw SD200Plan.changed}
        host.cacheDisplay(in:bounds,to:rep)
        guard let png=rep.representation(using:.png,properties:[:]),png.count>13000 else {throw SD200Plan.changed}
        try png.write(to:folder.appendingPathComponent("record-history.png"),options:.withoutOverwriting)
        window.contentView=nil
        window.close()
    }
}
