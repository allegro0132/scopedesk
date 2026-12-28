import Foundation
import CryptoKit

/// Measured on the retained data only. Never put a profile into preferences,
/// program a clock or transfer a correction to another capture or input.
struct FleetDeskew:Sendable {
    struct Lane:Encodable,Identifiable,Sendable {
        let id:FleetBinding
        let input:Int
        let fit:FleetPhase.Fit?
        let tone:FleetTone?
        let pair:String
        var delay:Double {fit?.samples ?? (tone?.delayPS ?? 0)/InterleaveDSP.samplePS}
        var name:String {id.label+"."+pair}
    }
    struct Rejected:Error {
        let id:FleetBinding
        let reason:FleetPhase.Failure
    }
    enum Source:Sendable {
        case live(FleetRecording)
        case buffer(FleetBuffer,Int,module:FleetBinding?=nil)
        var module:FleetBinding? {
            if case .buffer(_,_,let id)=self {return id}
            return nil
        }
        func selectedTracks(_ data:FleetBuffer) -> [FleetBuffer.Track] {
            guard let module else {return data.tracks}
            return data.tracks.filter {$0.id==module}
        }
        var ids:[FleetBinding] {
            switch self {
            case .live(let x):return x.tracks.map(\.id)
            case .buffer(let x,_,_):return selectedTracks(x).map(\.id)
            }
        }
        var plan:FleetPlan {
            switch self {case .live(let x):return x.plan;case .buffer(let x,_,_):return x.plan}
        }
        var segment:Int? {if case .buffer(_,let i,_)=self {return i};return nil}
        var pairs:[String] {segment==nil ? ["02","13"]:["01","23"]}
        var rate:Double {
            switch self {
            case .live(let x):return x.tracks[0].recording.receipt.rate.samplesPerSecond
            case .buffer:return 2.5e9
            }
        }
        var starts:[DuoStart] {if case .live(let x)=self {return x.starts};return []}
        func extent() throws -> Int {
            let ids=ids
            if let module {
                guard ids==[module] else {throw FleetPhase.Failure.extent}
            } else {
                guard ids.first==plan.source,plan.timing == .sharedStart,
                      ids.count>=2,ids==plan.ordered.map(\.id) else {throw FleetPhase.Failure.extent}
            }
            switch self {
            case .live(let x):
                guard x.starts.count==ids.count-1 else {throw FleetPhase.Failure.extent}
                return x.tracks[0].recording.groups*2
            case .buffer(let x,let segment,_):
                guard selectedTracks(x).allSatisfy({$0.events.indices.contains(segment)}) else {throw FleetPhase.Failure.extent}
                return FullAnalogRecord.groups*2
            }
        }
        func samples(_ i:Int,input:Int,start:Int,count:Int) throws -> [Double] {
            switch self {
            case .live(let x):
                return try FleetDeskew.samples(x.tracks[i],input,start:start,count:count)
            case .buffer(let x,let segment,_):
                return try selectedTracks(x)[i].samples(segment:segment,input:input,start:start,count:count)
            }
        }
    }
    private let capture:Source
    private let positions:[Int]
    let lanes:[Lane]
    let centers:[Int]
    let count:Int
    let margin:Int
    private(set) var series:[FleetTone.Series]?
    var segmentCount:Int {capture.plan.buffer?.segments ?? 0}
    var periodic:Bool {lanes[0].tone != nil}
    var periodPS:Double {1e12/capture.rate}

    /// A sheet can be reopened for the same retained segment. A plan UUID
    /// or slot list alone would also match the next acquisition.
    func matchesBuffer(_ other:Source) -> Bool {
        guard case .buffer(let x,let i,let a)=capture,case .buffer(let y,let j,let b)=other,
              i==j,a==b,x.plan==y.plan,x.tracks.count==y.tracks.count else {return false}
        return zip(x.tracks,y.tracks).allSatisfy {a,b in
            a.witness==b.witness && a.report.dataSHA256==b.report.dataSHA256
        }
    }

    struct SegmentRejected:Error {
        let segment:Int
        let id:FleetBinding
    }
    /// Fit every segment independently. Use only segment-to-segment tick
    /// changes and validated fine positions when comparing those fits.
    /// No aggregate parameter changes any segment's local correction.
    func checkingSegments(progress:@Sendable (Int)->Void={_ in}) throws -> Self {
        guard case .buffer(let data,let chosen,let module)=capture,segmentCount>=2,
              let hz=lanes.first?.tone?.requestedHz else {throw FleetPhase.Failure.extent}
        let inputs=Dictionary(uniqueKeysWithValues:lanes.map {($0.id,$0.input)})
        var rows=Array(repeating:[FleetTone.Observation](),count:lanes.count)
        let tracks=capture.selectedTracks(data)
        let sender=tracks[positions[0]]
        for segment in 0..<segmentCount {
            try Task.checkCancellation()
            let fit:Self
            do {
                fit=segment==chosen ? self:try Self(.buffer(data,segment,module:module),inputs:inputs,
                                                    including:Set(inputs.keys),toneHz:hz)
            } catch let rejection as Rejected {
                throw SegmentRejected(segment:segment+1,id:rejection.id)
            }
            for i in lanes.indices {
                let track=tracks[positions[i]]
                guard let tone=fit.lanes[i].tone,fit.lanes[i].id==track.id else {throw FleetPhase.Failure.extent}
                rows[i].append(try .init(segment:segment,tone:tone,source:sender.events,
                                         listener:i==0 ? nil:track.events,digest:track.report.dataSHA256[segment]))
            }
            progress(segment+1)
        }
        var checked=self
        checked.series=try lanes.indices.map {i in
            try .init(port:lanes[i].id.port,input:lanes[i].input,observations:rows[i])
        }
        return checked
    }

    private static func samples(_ track:FleetRecording.Track,_ input:Int,start:Int,count:Int) throws -> [Double] {
        let r=track.recording
        guard (0...1).contains(input),start>=0,count>0,count<=2*r.groups-start,
              start%2==0,count%2==0,r.memory.receipt==r.receipt else {throw FleetPhase.Failure.extent}
        let first=r.receipt.firstGroup+UInt64(start/2)
        let data=try r.memory.read(first..<(first+UInt64(count/2)))
        return data.withUnsafeBytes { (buffer:UnsafeRawBufferPointer) in
            (0..<count).map {i in
                let word=buffer.loadUnaligned(fromByteOffset:4*i+2*input,as:Int16.self)
                return Double(Int16(littleEndian:word)>>6)
            }
        }
    }

    init(_ recording:FleetRecording,inputs:[FleetBinding:Int]) throws {
        try self.init(.live(recording),inputs:inputs)
    }
    init(_ recording:Source,inputs:[FleetBinding:Int],including chosen:Set<FleetBinding>?=nil,
         toneHz:Double?=nil) throws {
        let all=recording.ids,n=try recording.extent()
        let selected=chosen ?? Set(all)
        let positions=all.indices.filter {selected.contains(all[$0])}
        let ids=positions.map {all[$0]}
        guard positions.first==0,positions.count==selected.count,
              recording.module==nil ? positions.count>=2 : (positions.count==1 && toneHz != nil)
        else {throw FleetPhase.Failure.extent}
        if let toneHz {
            guard recording.segment != nil,FleetTone.frequencies.contains(toneHz) else {throw FleetPhase.Failure.extent}
        }
        let width=toneHz==nil ? FleetPhase.width:FleetTone.width+2*FleetTone.guardSamples
        guard inputs.count==ids.count,ids.allSatisfy({(0...1).contains(inputs[$0] ?? -1)}),
              n>=4*width else {throw FleetPhase.Failure.extent}
        let offsets=[1,3,5,7].map {($0*n/8)/2*2}
        func windows(_ i:Int) throws -> [[Double]] {
            try offsets.map {
                try Task.checkCancellation()
                return try recording.samples(positions[i],input:inputs[ids[i]]!,start:$0-width/2,count:width)
            }
        }
        func lane(_ i:Int,fit:FleetPhase.Fit?=nil,tone:FleetTone?=nil) -> Lane {
            let input=inputs[ids[i]]!
            return Lane(id:ids[i],input:input,fit:fit,tone:tone,pair:recording.pairs[input])
        }
        var values=[Lane]()
        if let toneHz {
            var reference:(FleetTone.Windows,FleetTone)?
            for i in ids.indices {
                do {
                    let data=try FleetTone.Windows(windows(i))
                    let tone=try FleetTone.fit(data,near:toneHz,reference:reference)
                    if i==0 {reference=(data,tone)}
                    values.append(lane(i,tone:tone))
                } catch let error as FleetPhase.Failure {throw Rejected(id:ids[i],reason:error)}
            }
        } else {
            let reference=try windows(0)
            values.append(lane(0))
            for i in ids.indices.dropFirst() {
                do {
                    let pairs=zip(reference,try windows(i)).map {FleetPhase.Window(reference:$0.0,peer:$0.1)}
                    values.append(lane(i,fit:try FleetPhase.fit(pairs)))
                } catch let error as FleetPhase.Failure {throw Rejected(id:ids[i],reason:error)}
            }
        }
        lanes=values
        self.positions=positions
        capture=recording
        centers=offsets
        margin=toneHz==nil ? FleetPhase.guardSamples:FleetTone.guardSamples
        count=n-2*margin
    }

    /// Every block includes its own source context so a page boundary or
    /// RAM wrap cannot create a step. Never pad the beginning or end.
    func page(_ lane:Int,start:Int,count n:Int,align:Bool=true) throws -> [Double] {
        guard lanes.indices.contains(lane),start>=0,start%2==0,n>=2,n<=262144,n%2==0,start<=count-n
        else {throw FleetPhase.Failure.extent}
        if !align {return try capture.samples(positions[lane],input:lanes[lane].input,start:start+margin,count:n)}
        let values=try capture.samples(positions[lane],input:lanes[lane].input,start:start,count:n+2*margin)
        if let tone=lanes[lane].tone {return try tone.corrected(values)}
        return try FleetPhase.corrected(values,delay:lanes[lane].delay)
    }

    struct Index:Encodable {
        let format:String
        let plan:FleetPlan
        let starts:[DuoStart]
        let lanes:[Lane]
        let windowsSinceRetainedStart:[Int]
        let firstSampleSinceArm:UInt64?
        let segment:Int?
        let firstSampleFromReference:Int?
        let referenceTicks:[UInt64]?
        let sourceDataSHA256:[String]?
        let samples:Int
        let nominalSamplesPerSecond:Double
        let files:[String:String]
        let trainingWindows=[0,2],validationWindows=[1,3]
        let filter:String
        let guardSamplesPerEnd:Int
        let samplesPerWindow:Int
        let wholeCyclesResolved:Bool?
        let segmentCheck:[FleetTone.Series]?
        let layout:String
        let unit="code"
        let scope:String
        let hardwarePhaseVerified=false
        let timebaseVerified=false
        let physicalChannelsVerified=false
    }
    @discardableResult func export(_ url:URL) throws -> Index {
        try SD200ArrayIO.publish(url,suffix:"pxalign",error:RollingMemory.invalid) {folder in
            var hashes=[String:String]()
            for (i,lane) in lanes.enumerated() {
                let name=lane.name+".npy"
                let file=folder.appendingPathComponent(name)
                var hash=SHA256()
                try SD200ArrayIO.write(file) {handle in
                    let header=try SD200ArrayIO.floatVector(count)
                    try handle.write(contentsOf:header)
                    hash.update(data:header)
                    for at in stride(from:0,to:count,by:65536) {
                        try Task.checkCancellation()
                        let data=try page(i,start:at,count:min(count-at,65536)).map {Float($0).bitPattern.littleEndian}
                            .withUnsafeBytes {Data($0)}
                        try handle.write(contentsOf:data)
                        hash.update(data:data)
                    }
                    guard try handle.offset()==128+4*count else {throw RollingMemory.invalid}
                }
                let digest=hash.finalize()
                let read=try FileHandle(forReadingFrom:file)
                defer {try? read.close()}
                var check=SHA256()
                while let bytes=try read.read(upToCount:1<<20),!bytes.isEmpty {
                    try Task.checkCancellation()
                    check.update(data:bytes)
                }
                guard check.finalize()==digest else {throw RollingMemory.invalid}
                hashes[name]=digest.map {String(format:"%02x",$0)}.joined()
            }
            var arm:UInt64?,relative:Int?,ticks:[UInt64]?,sourceHashes:[String]?
            switch capture {
            case .live(let x):
                arm=2*x.tracks[0].recording.receipt.firstGroup+UInt64(margin)
            case .buffer(let x,let segment,_):
                let tracks=capture.selectedTracks(x)
                relative=margin-2*tracks[0].events[segment].origin.before
                ticks=positions.map {tracks[$0].events[segment].reference}
                sourceHashes=positions.map {tracks[$0].report.dataSHA256[segment]}
            }
            let starts=capture.starts.isEmpty ? []:positions.dropFirst().map {capture.starts[$0-1]}
            let solo=capture.module != nil
            let filter=periodic ? "81-tap Blackman sinc per ADC, symmetric gain and offset" +
                (solo ? "":", positive lag advances the listener"):"33-tap Blackman sinc, y[i] = input[i + delaySamples]"
            let format=solo ? "ScopeDesk module interleave 1":(periodic ? "ScopeDesk group tone 1":"ScopeDesk group deskew 1")
            return Index(format:format,
                         plan:capture.plan,starts:starts,lanes:lanes,windowsSinceRetainedStart:centers,
                         firstSampleSinceArm:arm,segment:capture.segment.map {$0+1},
                         firstSampleFromReference:relative,referenceTicks:ticks,sourceDataSHA256:sourceHashes,
                         samples:count,nominalSamplesPerSecond:capture.rate,files:hashes,
                         filter:filter,guardSamplesPerEnd:margin,samplesPerWindow:periodic ? FleetTone.width:FleetPhase.count,
                         wholeCyclesResolved:periodic ? false:nil,segmentCheck:series,
                         layout:capture.pairs.joined(separator:"_"),
                         scope:solo ? "one input, ADC interleaving only":"one selected input per module in this capture, source first")
        }
    }
}

/// The main scope, cursors and CSV viewer use a bounded selection from a
/// complete shared capture. Selecting fewer traces never changes the group.
/// Both views trim the same context, keeping sample zero fixed when switching.
extension FleetDeskew.Source {
    static let pageSize=65536
    var pages:Int {pageCount(periodic:false)}
    func pageCount(periodic:Bool) -> Int {
        let retained=((try? extent()) ?? 0)-2*(periodic ? FleetTone.guardSamples:FleetPhase.guardSamples)
        return max(0,(retained+Self.pageSize-1)/Self.pageSize)
    }
    var preferredPage:Int {referencePage(periodic:false)}
    func referencePage(periodic:Bool) -> Int {
        let pages=pageCount(periodic:periodic)
        switch self {
        case .live:return max(0,pages-1)
        case .buffer(let x,let segment,_):
            guard pages>0 else {return 0}
            let margin=periodic ? FleetTone.guardSamples:FleetPhase.guardSamples
            return min(pages-1,max(0,(2*selectedTracks(x)[0].events[segment].origin.before-margin)/Self.pageSize))
        }
    }
    func original(_ inputs:[FleetBinding:Int],page:Int,periodic:Bool=false) throws -> ScopeFrame {
        try comparison(inputs,page:page,profile:nil,periodic:periodic)
    }

    fileprivate func comparison(_ inputs:[FleetBinding:Int],page:Int,profile:FleetDeskew?,periodic:Bool) throws -> ScopeFrame {
        let total=try extent()
        let ids=ids,selected=ids.indices.filter {inputs[ids[$0]] != nil}
        guard module==nil ? (2...8).contains(inputs.count):(inputs.count==1 && periodic),
              selected.count==inputs.count,selected.first==0,
              inputs.values.allSatisfy({(0...1).contains($0)}),!periodic || segment != nil,
              (0..<pageCount(periodic:periodic)).contains(page) else {
            throw FleetPhase.Failure.extent
        }
        let margin=periodic ? FleetTone.guardSamples:FleetPhase.guardSamples
        let first=page*Self.pageSize+margin
        let n=min(Self.pageSize,total-first-margin)
        let dt=1/rate
        let divisor:Int,origin:Int
        var details=["acquisitionGroup":plan.id.uuidString]
        if module==nil {
            details["commonStart"]="PXI_Trig0"
            details["triggerSource"]=ids[0].label
        }
        switch self {
        case .live(let r):
            divisor=r.tracks[0].recording.receipt.rate.divisor
            origin=0
            details["timeOrigin"]="firstRetainedGroup"
            details["firstSampleSinceArm"]=String(r.tracks[0].recording.receipt.firstGroup*2+UInt64(first))
        case .buffer(let r,let segment,_):
            divisor=1
            origin=2*selectedTracks(r)[0].events[segment].origin.before
            details["timeOrigin"]="segmentReference"
            details["referenceIndex"]=String(origin-first)
        }
        let view:ScopeFrame.GroupView=profile==nil ? .original:(module != nil ? .interleave:(periodic ? .tone:.aligned))
        if let tone=profile?.lanes.first?.tone {details["commonToneHz"]=String(tone.measuredHz)}
        view.describe(&details,divisor:divisor)
        var names=[String](),values=[String:[Double]]()
        for i in selected {
            try Task.checkCancellation()
            let id=ids[i],input=inputs[id]!
            let pair="Pair"+pairs[input]
            let label=id.label+pair+(divisor==1 ? "":"D\(divisor)")
            names.append(label)
            if let profile {
                guard let index=profile.lanes.firstIndex(where:{$0.id==id && $0.input==input})
                else {throw FleetPhase.Failure.extent}
                values[label]=try profile.page(index,start:first-margin,count:n)
                details[label+"DelaySamples"]=String(profile.lanes[index].delay)
                if let tone=profile.lanes[index].tone {
                    details[label+"PhaseLagDegrees"]=String(tone.phaseLagDegrees)
                    details[label+"OddOverEven"]=String(tone.pair.oddOverEven)
                    details[label+"SkewPS"]=String(tone.pair.skewPS)
                }
            } else {
                values[label]=try samples(i,input:input,start:first,count:n)
            }
        }
        return try ScopeFrame(channels:names,values:values,unit:"code",startS:Double(first-origin)*dt,
            intervalS:dt,source:"PXIe-5160 · "+plan.name+" · "+(module?.label ?? "PXI_Trig0"),first:first,
            metadata:.init(format:"SD200 group comparison 1",origin:"SD200",record:(segment ?? 0)+1,
                           records:plan.buffer?.segments ?? 1,totalSamples:total,details:details))
    }
}

extension FleetDeskew {
    func aligned(_ selected:Set<FleetBinding>,page:Int) throws -> ScopeFrame {
        let inputs=Dictionary(uniqueKeysWithValues:lanes.filter {selected.contains($0.id)}.map {($0.id,$0.input)})
        guard inputs.count==selected.count else {throw FleetPhase.Failure.extent}
        return try capture.comparison(inputs,page:page,profile:self,periodic:periodic)
    }
}
