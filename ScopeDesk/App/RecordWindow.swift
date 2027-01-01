import Foundation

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
        let place=display.frame.settings.visibleBefore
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
        let points=frame.points,width=max(2,points/columns)
        guard frame.hit,points>0,points%width==0 else {return []}
        var list=[PXIeRollingTile](repeating:.init(),count:points/width)
        frame.bytes.withUnsafeBytes {raw in
            _=PXIeDeepEnvelope(raw.baseAddress!.assumingMemoryBound(to:Int16.self),&list,
                               UInt32(list.count),UInt32(width),frame.settings.io.divider>1)
        }
        return list
    }
    static func tiles(_ record:DeepBuffer.Capture)throws->[PXIeRollingTile] {
        try record.summary(0..<record.points,width:max(2,record.points/columns))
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
    init(_ s:LiveRefSettings) {
        points=s.points;place=s.visibleBefore;trigger=Double(place);sampleNS=s.io.sampleNS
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
