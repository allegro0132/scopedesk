import Foundation

/// What the canvas shows of one onboard record at the current zoom. Close
/// views hold every sample. Wider ones hold one sample per interval with
/// exact extrema and moments, exactly like a wide view of Live history.
struct DeepBufferView:Sendable {
    /// Place of a record on the time axis of the canvas. All samples count
    /// from the start of the selected window, and the trigger can be outside.
    struct Origin:Equatable,Sendable {
        let identity:UUID
        /// First sample of the window in the record, and its length.
        let first,points:Int
        let trigger:Double
        /// Sample that the trigger was requested at.
        let place:Int
        init(_ record:any RecordSamples,_ window:RecordWindow = .whole) {
            let total=record.points,n=window.count(total),place=record.place
            // A window starts on a column of its overview. A short one also
            // leaves out the samples at both ends that have no correction.
            let step=n<total ? max(2,n/4096):1
            let edge=n<total && n<=DeepBufferView.detailLimit ? DeepBufferView.margin(record.arm.settings):0
            func first(_ trigger:Int)->Int {
                window.range(total,place:place,trigger:trigger,within:edge..<(total-edge),step:step).lowerBound
            }
            identity=record.identity
            points=n
            self.first=n<total ? first(Int(record.triggerSample.rounded())):0
            trigger=record.triggerSample-Double(self.first)
            self.place=place-(n<total ? first(place):0)
        }
        // The card stops on a whole DRAM line, so the trigger is up to 148
        // samples away from the requested place. Show it at the same place in
        // every record. A close view then stays on the edge as the card rearms.
        private var shift:Int {anchor-place}
        /// Sample next to the captured edge.
        var anchor:Int {Int(trigger.rounded())}
        func samples(_ view:ScopeViewport)->Range<Int> {
            let n=min(points,view.range.count)
            // Both ends of the record stay within reach.
            var first=view.range.lowerBound+shift
            if view.range.lowerBound==0 {first=0}
            else if view.range.upperBound>=points {first=points-n}
            first=min(points-n,max(0,first))
            return first..<(first+n)
        }
        /// The part of a wide view to read at the full rate: around the
        /// trigger if that is in view, otherwise around the center.
        func detail(_ view:ScopeViewport)->ScopeViewport {
            let count=DeepBufferView.detailLimit
            guard view.range.count>count else {return view}
            let center=view.range.contains(place) ? place:view.range.lowerBound+view.range.count/2
            var next=view
            next.set(first:min(view.range.upperBound-count,max(view.range.lowerBound,center-count/2)),count:count)
            return next
        }
        /// Keep the zoom and the distance to the trigger in another record.
        func carry(_ old:Shown?)->ScopeViewport {
            var next=ScopeViewport(0..<points)
            guard let old,old.view.travel>0 else {return next}
            next.set(first:old.view.range.lowerBound-old.place+place,count:old.view.range.count)
            return next
        }
        func shown(_ view:ScopeViewport?)->Shown? {view.map {Shown(view:$0,place:place)}}
    }
    /// A view of a record, and the place of the trigger in that record.
    struct Shown:Sendable {
        let view:ScopeViewport
        let place:Int
    }
    /// The interleaving fit needs a fixed length of context. It is reused
    /// for every view inside, so close pans neither read nor fit again.
    struct Detail:Sendable {
        let identity:UUID
        let first:Int
        let display:LiveRefDisplay
        func matches(_ record:any RecordSamples,_ first:Int,_ corrected:Bool)->Bool {
            identity==record.identity && self.first==first && display.enabled==corrected
        }
    }
    private static let grid=8192
    static func margin(_ settings:LiveRefSettings)->Int {
        settings.io.oneChannel==nil ? 2*LiveInterleave.radius:4*InterleaveDSP.radius
    }
    // Preserve the dual-input zoom limit. Four-core correction uses more
    // context on each side, so place its cached detail on a finer grid.
    static let detailLimit=RecordStorage.detail-grid-4*LiveInterleave.radius
    static let budget=1<<18
    static func width(_ samples:Int)->Int {
        var width=1
        while samples>budget*width {width*=2}
        return width
    }

    let window:DeskFeed.Window
    let guide:SD200Recording.HardwareGuide
    let detail:Detail?

    init(_ record:any RecordSamples,window part:RecordWindow = .whole,view:ScopeViewport,corrected:Bool,
         reusing prior:Detail?=nil)throws {
        let origin=Origin(record,part),points=record.points,n=view.range.count
        let end=origin.first+origin.points
        // Decimated modes have no raw converter phase information.
        let corrected=corrected && record.arm.settings.io.divider==1
        guard view.bounds==0..<origin.points else {throw LiveRefFrame.invalid}
        let place=origin.samples(view)
        // From here on, samples count from the start of the record.
        var range=(origin.first+place.lowerBound)..<(origin.first+place.upperBound)
        let width=Self.width(n)
        let frame:ScopeFrame
        var bins=[[PXIeRollingTile]]()
        if n<=Self.detailLimit {
            let half=RecordStorage.detail/2
            let grid=Self.grid/record.arm.settings.density
            let nearest=(range.lowerBound+n/2-half+grid/2)/grid*grid
            let first=min(points-RecordStorage.detail,max(0,nearest))
            let part:Detail
            if let prior,prior.matches(record,first,corrected) {part=prior}
            else {
                part=Detail(identity:record.identity,first:first,
                            display:try LiveRefDisplay(record.frame(first:first),enabled:corrected))
            }
            // Corrected samples end before the edge of the record. Never
            // fill the gap with raw ones.
            let valid=part.display.common
            let local=min(valid.upperBound-n,max(valid.lowerBound,range.lowerBound-first))
            range=(first+local)..<(first+local+n)
            frame=try part.display.canvasFrame(local..<(local+n))
            detail=part
        } else if width==1 {
            let first=range.lowerBound & ~1,end=min(points,(range.upperBound+1) & ~1)
            let raw=try LiveRefDisplay(record.frame(first:first,count:end-first),enabled:false)
            frame=try raw.canvasFrame((range.lowerBound-first)..<(range.upperBound-first))
            detail=nil
        } else {
            range=(range.lowerBound/width*width)..<min(end,(range.upperBound+width-1)/width*width)
            let tiles=try record.summary(range,width:width)
            bins=[tiles]
            frame=try Self.reduced(record,range,width,tiles)
            detail=nil
        }
        window=DeskFeed.Window(frame:frame,bins:bins,span:range.count,behind:end-range.upperBound)
        let s=record.arm.settings
        let band=try record.arm.guideBand(frame.channels)
        guide=SD200Recording.HardwareGuide(input:s.io.label(s.input),rising:s.rising,
            edge:(record.triggerSample-Double(range.lowerBound))/Double(width),band:band,
            pretrigger:.init(fraction:Double(record.place)/Double(points),length:Double(points)/Double(width)))
    }

    private static func reduced(_ record:any RecordSamples,_ range:Range<Int>,_ width:Int,
                                _ tiles:[PXIeRollingTile])throws->ScopeFrame {
        let arm=record.arm,names=LiveRefDisplay.canvasChannels(arm)
        guard arm.scales.count==2 else {throw LiveRefFrame.invalid}
        var values=[String:[Double]]()
        for (i,name) in zip(arm.inputs,names) {
            let gain=arm.scales[i].mvPerCode,zero=arm.scales[i].zeroMV
            values[name]=tiles.map {Double(i==0 ? $0.first0:$0.first1)*gain+zero}
        }
        var details=LiveRefDisplay.canvasDetails(arm,trigger:record.triggerSample/Double(width))
        details["onboardSamplesPerInput"]=String(record.points)
        details["onboardFirstSample"]=String(range.lowerBound)
        details["softwareReduction"]="liveStride"
        details["liveStride"]=String(width)
        let dt=arm.settings.io.sampleNS*1e-9
        return try ScopeFrame(channels:names,values:values,unit:ScopeFrame.estimatedMV,
            startS:(Double(range.lowerBound)-record.triggerSample)*dt,intervalS:dt*Double(width),
            source:LiveRefDisplay.canvasSource(arm),first:range.lowerBound/width,
            metadata:.init(format:"buffer",origin:"SD200",totalSamples:(record.points+width-1)/width,details:details))
    }

    /// Extrema of the complete window for the strip below the canvas.
    static func overview(_ record:any RecordSamples,_ window:RecordWindow = .whole)throws->DeskFeed.History {
        let origin=Origin(record,window),range=origin.first..<(origin.first+origin.points)
        let tiles=try record.summary(range,width:RecordEnvelope.columnWidth(origin.points,columns:4096))
        var traces=[String:PeakIndex]()
        for (i,name) in zip(record.arm.inputs,LiveRefDisplay.canvasChannels(record.arm)) {
            let gain=record.arm.scales[i].mvPerCode,zero=record.arm.scales[i].zeroMV
            traces[name]=PeakIndex(tiles.flatMap { tile in
                [i==0 ? tile.lo0:tile.lo1,i==0 ? tile.hi0:tile.hi1].map {Double($0)*gain+zero}
            })
        }
        return DeskFeed.History(span:origin.points,traces:traces)
    }
}

extension LiveRefFrame {
    func guideBand(_ channels:[String])throws->SD200Recording.HardwareGuide.Band? {
        let s=settings
        guard s.io.localComparator || s.io.oneChannel?.input==s.input else {return nil}
        guard let i=inputs.firstIndex(of:s.input),channels.indices.contains(i),
              let band=SD200Recording.HardwareGuide.Band(channel:channels[i],activeMV:activeMV,rearmMV:rearmMV,rising:s.rising)
        else {throw LiveRefFrame.invalid}
        return band
    }
}
