import AppKit
import CryptoKit
import SwiftUI

/// The canvas must show the codes of an onboard record at every zoom, and
/// keep the trigger marker on the captured edge. No driver, no files.
@MainActor enum DeepViewTests {
    nonisolated static let points=1<<20,period=1000
    nonisolated static func code(_ channel:Int,_ n:Int,_ trigger:Int)->Int {
        let k=n-trigger
        // CH 0 rises at the trigger. CH 1 tells neighbouring samples apart.
        if channel==0 {return (k % period+period)%period<period/2 ? 200:-200}
        return n%997-498
    }
    nonisolated static func record(_ trigger:Int,ordinal:Int,divider:Int=1,at:Int=500)throws->DeepBuffer.Capture {
        let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        var s=LiveRefSettings(id:id,input:0,rising:true,steps:16,points:16384,hold:true,batch:true)
        s.position=at
        s.residentPoints=points
        s.io.divider=divider
        // Below 2.5 GS/s the two inputs alternate.
        func place(_ n:Int,_ ch:Int)->Int {n/2*4+(divider==1 ? ch*2+n%2:n%2*2+ch)}
        var words=[Int16](repeating:0,count:points*2)
        for n in 0..<points {
            for ch in 0...1 {words[place(n,ch)]=Int16(code(ch,n,trigger)<<6)}
        }
        let samples=words.withUnsafeBytes {Data($0)}
        var bins=[DeepBuffer.Bin](),tiles=[PXIeRollingTile]()
        try DeepBuffer.envelope(samples,into:&bins,&tiles,width:DeepBuffer.tileWidth(points),divider:divider)
        let scales=(0...1).map {CenteredLevels.Scale(input:$0,columns:[],offsetDAC:0,mvPerCode:0.5,zeroMV:Double($0)*3)}
        let arm=LiveRefFrame(settings:s,ordinal:ordinal,scales:scales,activeMV:40,rearmMV:15,
            timing:AnalogTiming(digitalStart:100,reference:200_000),header:[UInt64](repeating:0,count:34),
            bytes:Data(),tableSHA256:String(repeating:"0",count:64))
        let manifest=DeepBuffer.Manifest(format:"ScopeDesk.DeepBuffer."+(at != 500 ? "4":divider==1 ? "2":"3"),created:Date(timeIntervalSince1970:0),binding:id,
            sampleRateHz:RecordStorage.sampleRate(divider),pointsPerChannel:points,rawBytes:points*4,
            divider:divider==1 ? nil:divider,layout:RecordStorage.layout(divider),
            input:0,rising:true,levelSteps:16,hysteresis:s.hysteresis.rawValue,ordinal:ordinal,pretriggerPercent:Double(at)/10,
            triggerSample:Double(trigger),activeMV:40,rearmMV:15,calibrationSHA256:"",scales:scales,arm:arm.header,
            rolling:nil,physicalStartByte:0,pageCount:0,overlapChecks:0,witnessByte:0,maxMasterUS:0,sha256:"",blockSHA256:[])
        return .init(storage:.memory(samples:samples,log:Data(),manifest:Data(),evidence:Data()),
                     receipt:manifest,envelope:bins,tiles:tiles,arm:arm)
    }
    static func check(_ desk:DeskModel,_ trigger:Int,divider:Int=1,place:Int=points/2) {
        let frame=desk.frame,window=desk.historyTrace!
        let step=window.span/frame.count,first=points-window.behind-window.span
        let names=divider==1 ? ScopeFrame.pairNames:ScopeFrame.streamPairLabels(divider)
        precondition(frame.first*step==first && desk.viewport==ScopeViewport(0..<frame.count) && frame.channels==names)
        precondition(abs(desk.acquiredIntervalS!*2.5e9/Double(divider)-1)<1e-9 &&
                     abs(frame.intervalS!/desk.acquiredIntervalS!-Double(step))<1e-6)
        for ch in 0...1 {
            let values=frame.values[names[ch]]!,zero=Double(ch)*3
            for i in Swift.stride(from:0,to:frame.count,by:max(1,frame.count/5000)) {
                precondition(values[i]==Double(code(ch,first+i*step,trigger))*0.5+zero)
            }
            let codes=(first..<(first+window.span)).map {code(ch,$0,trigger)}
            let stats=desk.page.metrics[names[ch]]!
            precondition(stats.minimum==Double(codes.min()!)*0.5+zero && stats.maximum==Double(codes.max()!)*0.5+zero)
            precondition(abs(stats.mean-Double(codes.reduce(0,+))/Double(codes.count)*0.5-zero)<1e-6)
        }
        // Zero on the time axis, the captured edge and the marker agree.
        let zero=(0-frame.startS!)/frame.intervalS!
        precondition(abs(zero-desk.liveReferenceGuide!.edge)<0.01)
        precondition(abs(desk.hardwareTriggerFraction(Double(place)/Double(points))-zero/Double(frame.count-1))<1e-6)
    }
    static func run() async throws {
        let trigger=points/2+101
        let first=try record(trigger,ordinal:1)
        for width in [2,8,16,256,512,4096] {
            let range=(3*width)..<(points-5*width)
            let tiles=try first.summary(range,width:width)
            precondition(tiles.count==range.count/width)
            for i in Swift.stride(from:0,to:tiles.count,by:max(1,tiles.count/300)) {
                let start=range.lowerBound+i*width,tile=tiles[i]
                let a=(start..<(start+width)).map {code(0,$0,trigger)},b=(start..<(start+width)).map {code(1,$0,trigger)}
                precondition(Int(tile.lo0)==a.min()! && Int(tile.hi0)==a.max()! && Int(tile.lo1)==b.min()! && Int(tile.hi1)==b.max()!)
                precondition(Int(tile.first0)==a[0] && Int(tile.first1)==b[0])
                precondition(Int(tile.sum0)==a.reduce(0,+) && Int(tile.sum1)==b.reduce(0,+))
                precondition(Int(tile.squares0)==a.reduce(0) {$0+$1*$1} && Int(tile.squares1)==b.reduce(0) {$0+$1*$1})
            }
        }
        let desk=DeskModel()
        func load(_ record:DeepBuffer.Capture,corrected:Bool=false,line:UInt=#line) async throws {
            let changed=try await desk.refreshDeep(record,corrected:corrected)
            precondition(changed,"View did not load",line:line)
            let again=try await desk.refreshDeep(record,corrected:corrected)
            precondition(!again,"View loaded twice",line:line)
        }
        // The first view covers the complete record.
        try await load(first)
        precondition(desk.serial==2 && desk.retainedSamples==points && desk.horizontalView==ScopeViewport(0..<points))
        precondition(desk.frame.metadata.details["liveStride"]=="4" && desk.memoryOverview?.span==points)
        check(desk,trigger)
        // Zoom and pan like the trackpad, the toolbar and the overview.
        // Before each part arrives the marker is already where it will be.
        func settle(_ record:DeepBuffer.Capture,_ trigger:Int) async throws {
            let before=desk.hardwareTriggerFraction(0.5),wanted=desk.horizontalView
            try await load(record)
            precondition(desk.horizontalView==wanted && desk.pendingTimeScale==1 && desk.displayOffset==0)
            precondition(abs(before-desk.hardwareTriggerFraction(0.5))<0.002*max(1,abs(before)))
            check(desk,trigger)
        }
        var widths=Set<Int>()
        for (factor,anchor) in [(1.7,0.3),(2.0,0.5),(3.0,0.55),(4.0,0.5),(5.0,0.45),(30.0,0.5),(0.2,0.5),(0.05,0.1)] {
            desk.zoomTime(factor,anchor:anchor)
            try await settle(first,trigger)
            widths.insert(desk.historyTrace!.span/desk.frame.count)
            var moved=desk.horizontalView
            moved.set(first:moved.range.lowerBound+moved.range.count/3,count:moved.range.count)
            if moved != desk.horizontalView {
                desk.moveHorizontal(moved)
                try await settle(first,trigger)
            }
        }
        precondition(widths.contains(1) && widths.count>1)
        // Both ends stay within reach at full detail.
        for start in [0,points] {
            var view=desk.horizontalView
            view.set(first:start,count:40)
            desk.moveHorizontal(view)
            try await load(first)
            check(desk,trigger)
            let window=desk.historyTrace!
            precondition(start==0 ? window.behind+window.span==points:window.behind==0)
        }
        desk.showDeepTrigger()
        try await load(first)
        precondition(desk.frame.count==40 && abs(desk.hardwareTriggerFraction(0.5)-0.5)<0.03)
        desk.resetTime()
        try await load(first)
        desk.showDeepTrigger()
        try await load(first)
        precondition(desk.frame.count==DeepBufferView.detailLimit && desk.deepFit != nil)

        // Dragging the marker is the inverse of drawing it.
        for position in [0.25,0.5,0.75] {
            precondition(abs(desk.hardwareTriggerPosition(at:desk.hardwareTriggerFraction(position))-position)<1e-9)
        }
        // The cursors stay on their samples while those are out of view.
        desk.toggleCursor()
        let a=desk.a,b=desk.b,base=desk.horizontalView
        var away=base
        away.set(first:base.range.lowerBound+3*base.range.count,count:base.range.count)
        desk.moveHorizontal(away)
        try await load(first)
        desk.moveHorizontal(base)
        try await load(first)
        precondition(desk.a==a && desk.b==b)
        desk.zoomCursors()
        try await load(first)
        precondition(desk.frame.count==b-a+1 && desk.a==0 && desk.b==desk.frame.count-1)
        desk.toggleCursor()

        // A capture that rearms keeps the zoom, though the card stops at a
        // different distance from the trigger.
        var close=desk.horizontalView
        close.set(first:points/2-300,count:900)
        desk.moveHorizontal(close,panning:false)
        try await load(first)
        let place=desk.hardwareTriggerFraction(0.5),levels=desk.liveLevels
        let next=try record(points/2-37,ordinal:2)
        try await load(next)
        precondition(desk.horizontalView==close && abs(desk.hardwareTriggerFraction(0.5)-place)<1e-9)
        precondition(desk.liveLevels==levels && desk.history.count==2 && desk.serial==3)
        check(desk,points/2-37)
        // The recent frames keep the samples around the trigger.
        precondition(desk.history.allSatisfy {$0.frame.count==DeepBufferView.detailLimit && $0.frame.metadata.details["liveStride"]==nil})
        precondition(!desk.frame.source.contains("#") && !desk.frame.source.contains("REF") &&
                     desk.frame.metadata.details["triggerRecord"]=="2")

        // Correction needs a close view. A decoder and a spectrum always
        // get consecutive samples, whatever the zoom of the time plot.
        try await load(next,corrected:true)
        precondition(desk.deepFit?.enabled==true)
        desk.resetTime()
        try await load(next,corrected:true)
        precondition(desk.deepFit==nil && desk.frame.metadata.details["liveStride"]=="4")
        desk.plot = .spectrum
        try await load(next,corrected:true)
        precondition(desk.frame.count==DeepBufferView.detailLimit && desk.frame.metadata.details["liveStride"]==nil)
        precondition(desk.horizontalView.travel==0)
        desk.plot = .time
        try await load(next,corrected:true)
        precondition(desk.historyTrace?.span==points)
        // A math trace follows the view.
        desk.apply(DeskMath(primary:"Pair01",secondary:"Pair23"))
        while desk.locked {try await Task.sleep(nanoseconds:5_000_000)}
        try await load(next,corrected:true)
        desk.showDeepTrigger()
        try await load(next,corrected:true)
        precondition(desk.page.math?.frame.count==desk.frame.count && desk.liveReferenceGuide != nil)
        desk.apply(nil)
        while desk.locked {try await Task.sleep(nanoseconds:5_000_000)}
        try await load(next,corrected:true)
        // AutoScale measures real samples, not a wide view.
        desk.resetTime()
        try await load(next)
        desk.autoScale()
        var loads=0
        while try await desk.refreshDeep(next,corrected:false) {loads+=1}
        precondition(loads==2 && desk.horizontalView.range.count<=20*period)
        check(desk,points/2-37)

        // A frame from the history stays until the user returns.
        let view=desk.horizontalView
        desk.restore(desk.history.last!)
        while desk.locked {try await Task.sleep(nanoseconds:5_000_000)}
        let covered=try await desk.refreshDeep(next,corrected:false)
        precondition(!covered && desk.canShowDeepTrigger && desk.retainedSamples==0 && desk.liveReferenceGuide==nil)
        desk.showDeepTrigger()
        try await load(next)
        precondition(desk.horizontalView==view)

        // Report damage once. Do not retry it on every poll.
        guard case .memory(var samples,_,_,_)=next.storage else {fatalError()}
        samples[points*2+10] ^= 64
        let damaged=DeepBuffer.Capture(storage:.memory(samples:samples,log:Data(),manifest:Data(),evidence:Data()),
            receipt:next.receipt,envelope:next.envelope,tiles:next.tiles,arm:next.arm)
        do {
            _=try await desk.refreshDeep(damaged,corrected:false)
            fatalError("Accepted damaged samples")
        } catch {}
        let retried=try await desk.refreshDeep(damaged,corrected:false)
        precondition(!retried)

        // The next record has another rate and the same number of points.
        // Zoom and trigger position count samples, so both stay in place.
        for divider in [50,2500,17] {
            let slow=try record(trigger,ordinal:3,divider:divider),keep=desk.horizontalView
            for width in [2,256,4096] {
                let tiles=try slow.summary(0..<(width*8),width:width),full=try first.summary(0..<(width*8),width:width)
                precondition(zip(tiles,full).allSatisfy {a,b in
                    a.lo0==b.lo0 && a.hi0==b.hi0 && a.lo1==b.lo1 && a.hi1==b.hi1 && a.first0==b.first0 && a.first1==b.first1 &&
                    a.sum0==b.sum0 && a.sum1==b.sum1 && a.squares0==b.squares0 && a.squares1==b.squares1
                })
            }
            try await load(slow,corrected:true)
            precondition(desk.horizontalView==keep && desk.deepFit?.enabled != true)
            check(desk,trigger,divider:divider)
            desk.resetTime()
            try await load(slow,corrected:true)
            precondition(desk.memoryOverview?.levels(ScopeFrame.streamPairLabels(divider)[1]) != nil)
            check(desk,trigger,divider:divider)
            desk.showDeepTrigger()
            try await load(slow,corrected:true)
            check(desk,trigger,divider:divider)
        }
        // The trigger away from the middle, up to the last place at both
        // ends. The zoom and the distance to the trigger stay.
        for divider in [1,50] {
            for at in [100,0,999,1000,333] {
                let place=16*min(points/16-256,max(256,(points/16*at+500)/1000)),edge=place+(at<900 ? 57:-37)
                let item=try record(edge,ordinal:4,divider:divider,at:at)
                var wanted=desk.horizontalView
                precondition(wanted.travel>0)
                wanted.set(first:wanted.range.lowerBound-desk.deepOrigin!.place+place,count:wanted.range.count)
                try await load(item)
                precondition(desk.horizontalView==wanted && desk.deepOrigin!.place==place)
                check(desk,edge,divider:divider,place:place)
                for position in [0.0,0.1,0.5,1.0] {
                    precondition(abs(desk.hardwareTriggerPosition(at:desk.hardwareTriggerFraction(position))-position)<1e-9)
                }
                desk.resetTime()
                try await load(item)
                precondition(desk.horizontalView==ScopeViewport(0..<points))
                check(desk,edge,divider:divider,place:place)
                desk.autoScale()
                while try await desk.refreshDeep(item,corrected:false) {}
                precondition(desk.horizontalView.range.count<=20*period)
                check(desk,edge,divider:divider,place:place)
                desk.resetTime()
                try await load(item)
                desk.showDeepTrigger()
                try await load(item)
                precondition(desk.frame.count==DeepBufferView.detailLimit && desk.horizontalView.range.contains(place))
                check(desk,edge,divider:divider,place:place)
                desk.toggleCursor()
                let span=abs(desk.b-desk.a)+1
                desk.zoomCursors()
                try await load(item)
                precondition(desk.frame.count==span)
                check(desk,edge,divider:divider,place:place)
                desk.toggleCursor()
                // An edge that is close to the start of the record.
                desk.zoomTime(4,anchor:0.5)
                desk.showDeepTrigger()
                try await load(item)
                precondition(abs(desk.hardwareTriggerFraction(Double(place)/Double(points))-0.5)<0.03)
                check(desk,edge,divider:divider,place:place)
            }
        }
        try await load(first)
        check(desk,trigger)

        // A short record: the next position is relative to the captured edge.
        let short=DeskModel()
        let page=try LiveRefDisplay(first.frame(first:0),enabled:false).canvasFrame()
        precondition(short.hardwareTriggerFraction(0.25)==0.25 && page.count==RecordStorage.detail)
        print("Deep canvas: 6 tile widths, 8 zooms, both ends, marker, cursors, rearm, three divided rates, math, correction, spectrum, AutoScale, five trigger positions, restore and damage passed")
    }
    static func render(_ folder:URL) async throws {
        let desk=DeskModel(),trigger=points/2+101
        let item=try record(trigger,ordinal:56)
        _=try await desk.refreshDeep(item,corrected:true)
        desk.inspector=0
        let axes=HardwareTriggerAxes(channel:"Pair01",steps:16,limits:-160...160,position:500,place:{Double($0)/1000},
                                     setSteps:{_ in},setPosition:{_ in})
        func save(_ name:String) throws {
            let size=NSSize(width:1000,height:520)
            let plot=TimePlot(desk:desk,hardware:axes).frame(width:size.width,height:size.height)
                .background(DeskColor.well).environment(\.colorScheme,.dark)
            let renderer=ImageRenderer(content:plot)
            renderer.scale=2
            guard let image=renderer.cgImage,
                  let png=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]) else {throw SD200Plan.changed}
            try png.write(to:folder.appendingPathComponent(name+".png"),options:.withoutOverwriting)
        }
        try save("deep-canvas-full")
        desk.zoomTime(300,anchor:0.5)
        try save("deep-canvas-zooming")
        _=try await desk.refreshDeep(item,corrected:true)
        try save("deep-canvas-close")
        var view=desk.horizontalView
        view.set(first:view.range.lowerBound+view.range.count/4,count:view.range.count)
        desk.moveHorizontal(view)
        try save("deep-canvas-panning")
        _=try await desk.refreshDeep(item,corrected:true)
        try save("deep-canvas-panned")
    }
}
