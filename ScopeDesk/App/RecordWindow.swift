import Foundation

/// The large-record renderer consumes ranges. A verified old archive and
/// a record in the ordinary trigger history can both supply these.
protocol RecordSamples:Sendable {
    var identity:UUID {get}
    var arm:LiveRefFrame {get}
    var points:Int {get}
    var triggerSample:Double {get}
    func frame(first:Int,count:Int)throws->LiveRefFrame
    func summary(_ range:Range<Int>,width:Int)throws->[PXIeRollingTile]
}
extension RecordSamples {
    var place:Int {arm.settings.paged ? arm.settings.sampleBefore:arm.settings.residentBefore}
    func frame(first:Int)throws->LiveRefFrame {try frame(first:first,count:RecordStorage.detail)}
}
extension DeepBuffer.Capture:RecordSamples {}

/// A view onto one immutable history entry. Do not expand both inputs
/// to Double arrays just to draw the overview (up to 8 GiB).
struct MemoryRecord:RecordSamples {
    let identity:UUID
    let arm:LiveRefFrame
    var points:Int {arm.points}
    var triggerSample:Double {arm.zero}
    init?(_ frame:LiveRefFrame) {
        guard frame.settings.paged,frame.settings.samples==frame.points,frame.slotZero != nil,
              let key=frame.slotIdentity,frame.hit else {return nil}
        identity=key
        arm=frame
    }
    func frame(first:Int,count:Int)throws->LiveRefFrame {
        guard first>=0,(arm.settings.density==2 || first%2==0),count>0,count%2==0,
              count<=points,first<=points-count else {throw RecordRing.invalid}
        let s=arm.settings
        let stride=2*s.density
        let bytes=(first/stride*8)..<((first+count+stride-1)/stride*8)
        var view=LiveRefSettings(id:s.id,input:s.input,rising:s.rising,steps:s.steps,points:count/s.density,
            hold:true,batch:true,correction:s.correction,quarter:s.quarter,permille:s.permille,hysteresis:s.hysteresis,io:s.io)
        view.residentPoints=points
        return LiveRefFrame(settings:view,ordinal:arm.ordinal,scales:arm.scales,activeMV:arm.activeMV,rearmMV:arm.rearmMV,
            timing:arm.timing,header:arm.header,bytes:arm.bytes.subdata(in:bytes),
            tableSHA256:arm.tableSHA256,event:arm.event,quad:arm.quad,deepWindow:(first,triggerSample-Double(first)))
    }
    func summary(_ range:Range<Int>,width:Int)throws->[PXIeRollingTile] {
        guard width>=2,width.nonzeroBitCount==1,range.lowerBound>=0,range.upperBound<=points,
              range.lowerBound%width==0,!range.isEmpty,range.count%2==0,
              range.count%width==0 || range.upperBound==points else {throw RecordRing.invalid}
        // At most 4096 squared 10-bit codes fit in a tile. Wider columns
        // are overview extrema only. Keep each job a multiple of a tile.
        let step=min(4096,width),n=range.count/step,block=(1<<20)/step,divided=arm.settings.io.divider>1
        // The final slot leaves 288 points for hardware guard samples.
        // A partial last column must never read beyond the actual data.
        let tail=range.count%step
        var tiles=[PXIeRollingTile](repeating:.init(),count:n+(tail>0 ? 1:0))
        arm.bytes.withUnsafeBytes {raw in
            let src=raw.baseAddress!.assumingMemoryBound(to:Int16.self)
            let input=arm.settings.io.oneChannel?.input,order=arm.packedOrder
            tiles.withUnsafeMutableBufferPointer {list in
                let dst=list.baseAddress!
                func scan(_ at:Int,_ count:Int,_ width:Int) {
                    let first=range.lowerBound+at*step
                    if let input {
                        PXIeQuadEnvelope(src,dst+at,UInt32(first),UInt32(count),UInt32(width),UInt32(input),order)
                    } else {
                        _=PXIeDeepEnvelope(src+first*2,dst+at,UInt32(count),UInt32(width),divided)
                    }
                }
                DispatchQueue.concurrentPerform(iterations:(n+block-1)/block) {i in
                    let at=i*block
                    scan(at,min(block,n-at),step)
                }
                if tail>0 {scan(n,1,tail)}
            }
        }
        guard width>step else {return tiles}
        let stride=width/step
        return (0..<((tiles.count+stride-1)/stride)).map {i in
            var tile=tiles[i*stride]
            tile.sum0=0;tile.sum1=0;tile.squares0=0;tile.squares1=0
            for j in 1..<min(stride,tiles.count-i*stride) {tile.include(tiles[i*stride+j])}
            return tile
        }
    }
}

/// The part of a hardware-triggered record on the canvas. All analysis uses
/// only this part, as with the analysis window of Live history. The place is
/// relative to the trigger, so it stays on the signal as the card rearms.
struct RecordWindow:Equatable,Sendable {
    static let standard=65536,smallest=1024
    static let whole=RecordWindow(samples:.max)
    /// Per input. The standard length, or the whole of a shorter record, if nil.
    var samples:Int?=nil
    /// First sample, counted from the trigger. If nil, the trigger has the
    /// same relative place in the window as in the record.
    var start:Int?=nil

    /// Powers of two, up to the complete record.
    static func choices(_ points:Int)->[Int] {
        var list=[Int](),n=smallest
        while n<points {list.append(n);n*=2}
        return list+[points]
    }
    func count(_ points:Int)->Int {min(points,max(Self.smallest,samples ?? Self.standard))}

    /// `place` is the requested trigger sample and `trigger` the captured one.
    /// A window that would leave `limits` stops at that end.
    func range(_ points:Int,place:Int,trigger:Int,within limits:Range<Int>?=nil,step:Int=1)->Range<Int> {
        let n=count(points),limits=limits ?? 0..<points
        guard n<points,n<=limits.count else {return limits}
        let lead=start ?? -Int((Double(place)/Double(points)*Double(n)).rounded())
        let first=min(limits.upperBound-n,max(limits.lowerBound,trigger+lead))/step*step
        return first..<(first+n)
    }
    /// The same length around another sample of the record.
    func centered(on sample:Int,_ points:Int,place:Int,trigger:Int)->RecordWindow {
        let n=count(points)
        guard n<points else {return self}
        return RecordWindow(samples:samples,start:min(points-n,max(0,sample-n/2))-trigger)
    }
    /// Corrected samples end before the edge of a record.
    func range(_ display:LiveRefDisplay)->Range<Int> {
        let place=display.frame.settings.sampleBefore
        return range(display.frame.points,place:place,trigger:place,within:display.common)
    }
}

extension LiveRefRecords {
    /// Trigger numbers and ordinals only increase within a list.
    func index(of id:Int)->Int? {
        var low=0,high=count
        while low<high {
            let middle=(low+high)/2
            if self[middle].id<id {low=middle+1} else {high=middle}
        }
        return low<count && self[low].id==id ? low:nil
    }
}

/// Every sample of a record as one row of extrema, for the History page.
enum RecordEnvelope {
    static let columns=2048

    static func tiles(_ frame:LiveRefFrame)->[PXIeRollingTile] {
        if let record=MemoryRecord(frame) {return (try? tiles(record)) ?? []}
        let points=frame.points,width=max(2,points/columns)
        guard frame.hit,points>0,points%width==0 else {return []}
        if let one=frame.settings.io.oneChannel {return quad(frame,one,0..<points,width)}
        var list=[PXIeRollingTile](repeating:.init(),count:points/width)
        frame.bytes.withUnsafeBytes {raw in
            _=PXIeDeepEnvelope(raw.baseAddress!.assumingMemoryBound(to:Int16.self),&list,
                               UInt32(list.count),UInt32(width),frame.settings.io.divider>1)
        }
        return list
    }
    static func quad(_ frame:LiveRefFrame,_ input:OneChannel,_ range:Range<Int>,_ width:Int)->[PXIeRollingTile] {
        let count=range.count/width
        var list=[PXIeRollingTile](repeating:.init(),count:count)
        frame.bytes.withUnsafeBytes {raw in
            PXIeQuadEnvelope(raw.baseAddress!.assumingMemoryBound(to:Int16.self),&list,
                             UInt32(range.lowerBound+frame.firstPhase),UInt32(count),UInt32(width),
                             UInt32(input.input),frame.packedOrder)
        }
        return list
    }
    static func columnWidth(_ points:Int,columns:Int)->Int {
        var width=2
        while width*columns<points {width*=2}
        return width
    }
    static func tiles(_ record:any RecordSamples)throws->[PXIeRollingTile] {
        try record.summary(0..<record.points,width:columnWidth(record.points,columns:columns))
    }
    static func view(_ tiles:[PXIeRollingTile],points:Int,trigger:Double,other:[PXIeRollingTile]?=nil)->RollingMemory.View {
        let progress=RollingMemory.Progress(bytes:UInt64(points*4),retained:points*4,capacity:points*4,frames:1,
                                            highWater:0,backlog:nil,elapsedUS:0,stopping:false)
        return RollingMemory.View(progress:progress,firstSample:0,endSample:UInt64(points),columns:tiles,detail:nil,
                                  crossing:trigger/Double(points)*Double(max(1,tiles.count-1)),other:other)
    }
}

/// Length and trigger of a record, without its samples.
struct RecordShape:Equatable,Sendable {
    let points,place:Int
    let trigger,sampleNS:Double
    init(_ s:LiveRefSettings,trigger captured:Double?=nil) {
        points=s.samples;place=s.sampleBefore;trigger=captured ?? Double(place);sampleNS=s.io.sampleNS
    }
    init(deep s:LiveRefSettings,trigger captured:Double?=nil) {
        points=s.residentPoints;place=s.residentBefore;trigger=captured ?? Double(place);sampleNS=s.io.sampleNS
    }
    /// Of `samples`, in seconds.
    func seconds(_ samples:Double)->Double {samples*sampleNS*1e-9}
    func range(_ window:RecordWindow)->Range<Int> {
        window.range(points,place:place,trigger:Int(trigger.rounded()))
    }
}

/// Read only the visible portion of History. Serialize expensive reads so
/// successive pinch events never launch competing scans of a 2 GiB slot.
actor HistorySampler {
    // Two members may share a viewport. Keep each immutable overview
    // across pans without re-reading up to four GiB for every gesture.
    private var overviews=[UUID:[PXIeRollingTile]]()
    private var recent=[UUID]()

    private func columns(_ record:any RecordSamples,_ range:Range<Int>,_ width:Int)throws->[PXIeRollingTile] {
        if width<4096 {return try record.summary(range,width:width)}
        let key=record.identity
        if overviews[key]==nil {
            if recent.count==2 {overviews.removeValue(forKey:recent.removeFirst())}
            overviews[key]=try record.summary(0..<record.points,width:4096)
        }
        recent.removeAll {$0==key};recent.append(key)
        guard let base=overviews[key] else {throw RecordRing.invalid}
        return stride(from:range.lowerBound,to:range.upperBound,by:width).map {first in
            let i=first/4096
            var tile=base[i]
            for j in (i+1)..<min(base.count,i+width/4096) {tile.include(base[j])}
            return tile
        }
    }

    private func samples(_ frame:LiveRefFrame,_ range:Range<Int>,_ width:Int)->[PXIeRollingTile] {
        if let one=frame.settings.io.oneChannel {return RecordEnvelope.quad(frame,one,range,width)}
        let divided=frame.settings.io.divider>1
        return frame.bytes.withUnsafeBytes {raw in
            if width>1 {
                var tiles=[PXIeRollingTile](repeating:.init(),count:range.count/width)
                let first=(raw.baseAddress!+range.lowerBound*4).assumingMemoryBound(to:Int16.self)
                _=PXIeDeepEnvelope(first,&tiles,UInt32(tiles.count),UInt32(width),divided)
                return tiles
            }
            func code(_ n:Int,_ ch:Int)->Int16 {
                let index=n/2*4+(divided ? n%2*2+ch:ch*2+n%2)
                return Int16(littleEndian:raw.loadUnaligned(fromByteOffset:index*2,as:Int16.self))>>6
            }
            return range.map {n in
                let a=code(n,0),b=code(n,1)
                return PXIeRollingTile(lo0:a,hi0:a,lo1:b,hi1:b,sum0:0,sum1:0,squares0:0,squares1:0,first0:a,first1:b)
            }
        }
    }

    func read(_ frame:LiveRefFrame,deep:(any RecordSamples)?,other:LiveRefFrame?,
              range:Range<Int>)throws->RollingMemory.View {
        try Task.checkCancellation()
        let points=deep?.points ?? frame.points,trigger=deep?.triggerSample ?? frame.zero
        guard !range.isEmpty,range.lowerBound>=0,range.upperBound<=points,
              deep != nil || frame.hit,other.map({$0.points==points && $0.hit}) ?? true else {throw RecordRing.invalid}
        let width=range.count<=4096 ? 1:RecordEnvelope.columnWidth(range.count,columns:4096)
        let first=range.lowerBound/width*width,end=min(points,(range.upperBound+width-1)/width*width)
        let visible=first..<end
        func render(_ f:LiveRefFrame,_ record:(any RecordSamples)?)throws->[PXIeRollingTile] {
            guard let record else {return samples(f,visible,width)}
            if width==1 {
                let start=first/2*2
                let slice=try record.frame(first:start,count:(end+1)/2*2-start)
                return samples(slice,(first-start)..<(end-start),1)
            }
            return try columns(record,visible,width)
        }
        let tiles=try render(frame,deep)
        let peer=try other.map {other in
            if deep != nil {
                guard let member=MemoryRecord(other),frame.id==other.id,frame.segment==other.segment,
                      let tx=frame.recordArm,let rx=other.recordArm,tx.matches(rx) else {throw RecordRing.invalid}
                return try render(other,member)
            }
            return try render(other,nil)
        }
        let span=width==1 ? max(1,visible.count-1):visible.count
        let x=(trigger-Double(first))/Double(span)
        let bytes=points*4/frame.settings.density
        let progress=RollingMemory.Progress(bytes:UInt64(bytes),retained:bytes,capacity:bytes,frames:1,
                                            highWater:0,backlog:nil,elapsedUS:0,stopping:false)
        return RollingMemory.View(progress:progress,firstSample:UInt64(first),endSample:UInt64(end),columns:tiles,
                                  detail:width==1 ? RollingDetail(samples:tiles.count):nil,
                                  crossing:(0...1).contains(x) ? x*Double(tiles.count-1):nil,other:peer)
    }
}
