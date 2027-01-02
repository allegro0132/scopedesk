import Foundation

/// Trigger search stays in sample units. Only absolute levels include the DC offset.
struct TriggerScale {
    enum Unit: String, CaseIterable {
        case millivolts = "mV", volts = "V", percent = "%FS", fullScale = "FS"
        static let key:String = {
            let key="ScopeDesk.triggerUnit"
            if let prior=UserDefaults.standard.string(forKey:key),["≈ V","≈ mV"].contains(prior) {
                UserDefaults.standard.set(String(prior.dropFirst(2)),forKey:key)
            }
            return key
        }()
        static var preferred: Self {
            UserDefaults.standard.string(forKey:key).flatMap(Self.init(rawValue:)) ?? .millivolts
        }
    }
    let calibration: CenteredLevels.Scale?
    let estimated: Bool
    var probeFactor=1.0

    var units: [Unit] {
        if calibration != nil { return Unit.allCases }
        return estimated ? [.millivolts, .volts] : [.percent, .fullScale]
    }

    var range: ClosedRange<Double>? {
        guard estimated else { return -512...511 }
        guard let low = calibration?.mv(-512), let high = calibration?.mv(511),
              low.isFinite, high.isFinite, low < high else { return nil }
        return low...high
    }

    struct Conversion {
        let gain, offset: Double
        func display(_ value: Double) -> Double { value * gain + offset }
        func native(_ value: Double) -> Double { (value - offset) / gain }
        func rms(_ value: Double, mean: Double) -> Double {
            hypot(gain * sqrt(max(0, value * value - mean * mean)), display(mean))
        }
    }

    func resolved(_ preference: Unit) -> Unit {
        units.contains(preference) ? preference : units[0]
    }

    func conversion(_ unit: Unit, width: Bool = false) -> Conversion {
        let gain = calibration?.mvPerCode ?? 1
        let zero = width ? 0 : calibration?.zeroMV ?? 0
        switch unit {
        case .millivolts, .volts:
            let divisor = unit == .volts ? 1000.0 : 1
            return Conversion(gain: (estimated ? 1 : gain) * probeFactor / divisor,
                              offset: (estimated ? 0 : zero) * probeFactor / divisor)
        case .percent, .fullScale:
            let factor = (unit == .percent ? 100.0 : 1) / 512
            return Conversion(gain: factor / (estimated ? gain : 1), offset: estimated ? -zero * factor / gain : 0)
        }
    }
}

// Logarithmic plots retain their original numerical reference.
func amplitudeReference(_ unit:String) -> String {
    unit == "code" ? "1/512 FS" : "1 " + (unit == ScopeFrame.estimatedMV ? "mV" : unit)
}

/// A bounded, read-only source for the normal DeskPage analysis pipeline.
/// The transport owns capture and validation. No preview is a saved record.
enum DeskFeed: Sendable {
    case rolling(RollingMemory,String)
    case saved(SD200LiveRecording,Int)
    case stream(SD200StreamMonitor,String)
    case clip(Clip)
    case playback(DeskContinuousFile,Int)

    /// Retain the selected data independently of ring wrap and further captures.
    final class Clip:Sendable {
        let frame:ScopeFrame
        let scales:[CenteredLevels.Scale]?
        let reference:SD200Recording.HardwareGuide?
        init(_ frame:ScopeFrame,scales:[CenteredLevels.Scale]?=nil) {
            self.frame=frame
            self.scales=scales?.count==frame.channels.count ? scales:nil
            reference=nil
        }

        // Only a decoded hardware record may supply the overlay. A file
        // imported with similar metadata cannot turn a software marker into REF.
        init(reference display:LiveRefDisplay,window:RecordWindow = .whole)throws {
            let raw=display.frame,s=raw.settings,range=window.range(display)
            let frame=try display.canvasFrame(range)
            let first=range.lowerBound
            guard raw.hit,raw.zero.isFinite else {throw LiveRefFrame.invalid}
            let band=try raw.guideBand(frame.channels)
            self.frame=frame
            scales=raw.inputs.map {raw.scales[$0]}
            reference = .init(input:s.io.label(s.input),rising:s.rising,edge:raw.zero-Double(first),band:band,
                              pretrigger:.init(fraction:Double(s.sampleBefore)/Double(s.samples),length:Double(s.samples)))
        }
        init(deep view:DeepBufferView,scales:[CenteredLevels.Scale]) {
            frame=view.window.frame
            if let text=frame.metadata.details["sampledInput"],let ch=Int(text),scales.indices.contains(ch) {
                self.scales=[scales[ch]]
            } else {self.scales=scales}
            reference=view.guide
        }
    }

    /// A Stream clip uses the existing acquisition. Read small, individually
    /// checked chunks so DMA can advance between copies. If the writer laps
    /// us, fail the whole request rather than mixing samples from two laps.
    func capture(samples:Int,historyPosition:Double=1,port:Int?=nil,shared:[RollingMemory]=[]) throws -> Clip {
        guard (0...1).contains(historyPosition),(2...Waveform.maxSamples).contains(samples),samples%2==0 else {throw RollingMemory.invalid}
        let memory:RollingMemory,peer:RollingMemory?,card:String,range:Range<UInt64>
        switch self {
        case let .rolling(buffer,name):
            memory=buffer
            peer=buffer.companion
            card=name
            let count=UInt64((samples+memory.samplesPerGroup-1)/memory.samplesPerGroup)
            guard let common=buffer.retained(with:shared),common.groups.count>=Int(count) else {throw RollingMemory.invalid}
            let room=common.groups.count-Int(count)
            let start=common.groups.lowerBound+UInt64((Double(room)*historyPosition).rounded())
            range=start..<(start+count)
        case let .saved(recording,offset):
            memory=recording.memory
            peer=recording.companion?.memory
            card=recording.receipt.card
            let count=UInt64((samples+memory.samplesPerGroup-1)/memory.samplesPerGroup)
            guard recording.groups>=Int(count) else {throw RollingMemory.invalid}
            let start=recording.receipt.firstGroup+UInt64(max(0,min(recording.groups-Int(count),offset-Int(count)/2)))
            range=start..<(start+count)
        default: throw RollingMemory.invalid
        }
        var blocks=Array(repeating:Data(),count:peer==nil ? 1:2)
        var cursor=range.lowerBound
        while cursor<range.upperBound {
            try Task.checkCancellation()
            let end=min(cursor+16384,range.upperBound)
            blocks[0].append(try memory.read(cursor..<end))
            if let peer {blocks[1].append(try peer.read(cursor..<end))}
            cursor=end
        }
        let snapshot=try Self.decode(blocks,card:peer==nil ? card:"AB",first:range.lowerBound,
            divisor:memory.rate.divisor,paired:true,scales:nil,estimate:false,position:range.upperBound,live:true,
            physicalPorts:peer==nil ? port.map {[$0]}:nil,sampledInput:memory.sampledInput,
            trimStart:historyPosition==1 ? range.count*memory.samplesPerGroup-samples:0,requested:samples)
        return Clip(snapshot.frame)
    }

    /// A shared-start reader binds the entire set of rings for one run.
    /// A rate switch replaces the set, even if the focus did not change.
    struct Group:Sendable {
        let memories:[RollingMemory]
        #if PXIE_NATIVE_DESK && os(macOS)
        let members:[FleetPlan.Member]
        let focus:FleetBinding
        let sampler=ScopeSampler()
        #endif
    }

    struct Snapshot:Sendable {
        let frame:ScopeFrame
        let canEstimate:Bool
        let position:UInt64
        var scales:[CenteredLevels.Scale]?
        var alignedTrigger: TriggerSearch?
        var alignedHits: TriggerSearch.Result?
        var common:RollingMemory.Progress?
    }

    struct LiveTrigger {
        let channel: String
        var settings: TriggerSearch
        let unit: String
        var hits: TriggerSearch.Result?
        var skip = 0
    }

    // Each tile has exact extrema for 512 dual or 1024 single samples. A tile
    // strictly on one side can only cross at its first sample. Its far
    // extreme also tells the detector whether it rearmed. For ambiguous
    // tiles always read the original words, never the displayed averages.
    static func scan(_ memory:RollingMemory,available:Range<UInt64>,input:Int,
                     scale:CenteredLevels.Scale?,settings:TriggerSearch,target:Int,
                     snapshot:Window?=nil,fitting:ClosedRange<Int>?=nil,subtileDelay:Int=0) throws -> TriggerSearch.Scanner? {
        let groups=RollingMemory.tile/8
        let first=available.lowerBound/UInt64(groups)
        let end=available.upperBound/UInt64(groups)
        let count=available.count*memory.samplesPerGroup
        let tileSamples=groups*memory.samplesPerGroup
        try settings.validate(count:count)
        guard first*UInt64(groups)==available.lowerBound,end*UInt64(groups)==available.upperBound,
              (0...3).contains(input),memory.sampledInput==nil || input==0 else {throw RollingMemory.invalid}
        let lane=memory.sampledInput ?? input%2
        let gain=scale?.mvPerCode ?? 1,zero=scale?.zeroMV ?? 0
        var detector=TriggerSearch.Scanner(settings,bounds:0..<count,target:target)
        detector.fitting=fitting
        if let snapshot,snapshot.span==count,snapshot.bins.isEmpty,snapshot.frame.channels.indices.contains(input) {
            if let samples=snapshot.frame.values[snapshot.frame.channels[input]] {
                for i in samples.indices {detector.push(samples[i],at:i)}
                return detector
            }
        }
        // An aligned overview can start between two hardware tiles. Read
        // its two partial tiles exactly; no edge outside the window counts.
        guard subtileDelay>=0,subtileDelay<tileSamples,subtileDelay==0 || first>0 else {return nil}
        var cursor=subtileDelay==0 ? first:first-1
        while cursor<end {
            try Task.checkCancellation()
            let stop=min(end,cursor+4096)
            guard let tiles=memory.historyTiles(cursor..<stop) else {return nil}
            var raw=Data(),base = -1
            for (i,t) in tiles.enumerated() {
                let index=(Int(cursor)-Int(first)+i)*tileSamples+subtileDelay
                let low=Double(lane==0 ? t.lo0:t.lo1)*gain+zero
                let high=Double(lane==0 ? t.hi0:t.hi1)*gain+zero
                let whole=index>=0 && index+tileSamples<=count
                if whole && (high<settings.level || low==high) {
                    detector.push(low,at:index)
                } else if whole && low>settings.level {
                    detector.push(high,at:index)
                } else {
                    if base<0 || (i-base)*RollingMemory.tile>=raw.count {
                        let start=(cursor+UInt64(i))*UInt64(groups)
                        let last=min(available.upperBound,start+16384)
                        guard let (bytes,_)=memory.analysisCopy(start..<last,waitForWriter:true) else {return nil}
                        raw=bytes
                        base=i
                    }
                    raw.withUnsafeBytes { bytes in
                        let offset=(i-base)*RollingMemory.tile+(memory.sampledInput==nil ? 2*lane:0)
                        for j in max(0,-index)..<min(tileSamples,count-index) {
                            let word=bytes.loadUnaligned(fromByteOffset:offset+memory.bytesPerSample*j,as:Int16.self)
                            detector.push(Double(Int16(littleEndian:word)>>6)*gain+zero,at:index+j)
                        }
                    }
                }
            }
            cursor=stop
        }
        return detector
    }

    static let pageSizes = [1024,4096,8192,16384,32768,65536,131072,262144]

    // Initial zoom only. Navigation and analysis can use the entire ring.
    static func initialSpan(capacityBytes:Int) -> Int {
        min(262144,max(8192,capacityBytes/4/512))
    }

    var liveInitialSpan:Int? {
        switch self {
        case .rolling(let memory,_): return Self.initialSpan(capacityBytes:memory.capacity)
        case .saved(let recording,_):
            return min(recording.groups*recording.memory.samplesPerGroup,Self.initialSpan(capacityBytes:recording.receipt.capacityBytes))
        default:return nil
        }
    }

    // Display data only. Never feed extrema into trigger, FFT or export.
    struct History:Sendable {
        let span:Int
        let traces:[String:PeakIndex]
        func levels(_ name:String)->ClosedRange<Double>? {
            guard let trace=traces[name],!trace.samples.isEmpty else {return nil}
            let pair=trace.extrema(trace.samples.indices)
            return trace.samples[pair.low]...trace.samples[pair.high]
        }
    }

    struct Window:Sendable {
        let frame:ScopeFrame
        let bins:[[PXIeRollingTile]]
        let span,behind:Int
        var events:TriggerSearch.Result?
        var selectedEvent:TriggerSearch.Match?
        // Only needed for a zoomed full-capacity ring, where the DMA
        // writer can overwrite the next overview's leading samples.
        var overviewFrame:ScopeFrame?
        var lookback=0
        var triggerTarget:Int?
        var plotPosition=0.0
        var aligned=false

        // Keep the raw index even when several events share one display bin.
        var visibleEvents=[TriggerSearch.Match]()

        func selecting(_ range:Range<Int>) throws -> Window {
            guard bins.isEmpty,frame.count==span,!range.isEmpty,range.lowerBound>=0,
                  range.upperBound<=span,let dt=frame.intervalS else {throw RollingMemory.invalid}
            let first=frame.first+range.lowerBound
            var info=frame.metadata
            info.totalSamples=first+range.count
            info.details["firstGroupSinceArm"]=String(first/(info.details["sampledInput"]==nil ? 2:4))
            let part=try ScopeFrame(channels:frame.channels,values:frame.values.mapValues {Array($0[range])},
                unit:frame.unit,startS:Double(first)*dt,intervalS:dt,source:frame.source,first:first,metadata:info)
            var window=Window(frame:part,bins:[],span:range.count,behind:span-range.upperBound)
            window.overviewFrame=frame
            return window
        }

        // A full ring can overwrite the pre-trigger prefix between refreshes.
        // Only recover it from a contiguous, full-resolution previous page.
        func extendingBack(_ delay:Int,from previous:ScopeFrame) throws -> Window? {
            let start=frame.first-delay,offset=start-previous.first
            guard bins.isEmpty,span==frame.count,delay>0,delay<span,offset>=0,
                  offset+delay<=previous.count,previous.channels==frame.channels,
                  previous.unit==frame.unit,let dt=frame.intervalS,previous.intervalS==dt else {return nil}
            var values=[String:[Double]]()
            for name in frame.channels {
                guard let old=previous.values[name],let current=frame.values[name] else {return nil}
                values[name]=Array(old[offset..<(offset+delay)])+current.prefix(span-delay)
            }
            var info=frame.metadata
            info.totalSamples=start+span
            info.details["firstGroupSinceArm"]=String(start/(info.details["sampledInput"]==nil ? 2:4))
            let aligned=try ScopeFrame(channels:frame.channels,values:values,unit:frame.unit,
                startS:Double(start)*dt,intervalS:dt,source:frame.source,first:start,metadata:info)
            return Window(frame:aligned,bins:[],span:span,behind:0)
        }

        // The plot may skip samples. Keep raw event coordinates
        // separately so the inspector never reports a rounded pulse width.
        func projected(total:Int) -> TriggerSearch.Result {
            let start=total-behind-span,step=span/frame.count
            let hits=visibleEvents.map { hit -> TriggerSearch.Match in
                let first=max(0,(hit.first-start)/step)
                let end=min(frame.count,(hit.first+hit.count-start+step-1)/step)
                return .init(index:(hit.index-start)/step,width:hit.width,
                             first:min(first,frame.count-1),count:max(1,end-first))
            }
            return .init(total:events?.total ?? 0,matches:hits)
        }
    }

    static func window(_ memory:RollingMemory,progress p:RollingMemory.Progress,
                       view:ScopeViewport,template:ScopeFrame,scales:[CenteredLevels.Scale]?,
                       event:Int?=nil,subtileDelay:Int=0) throws -> Window? {
        let boards=[memory,memory.companion].compactMap {$0}
        guard template.channels.count==boards.count*memory.activeInputs.count,p.retained>0,
              p.sampledInput==memory.sampledInput,scales==nil || scales?.count==template.channels.count else {return nil}
        let d=UInt64(p.samplesPerGroup)
        var width=1
        if view.range.count>Waveform.maxSamples {
            width=p.samplesPerGroup
            while view.range.count>524288*width {width*=2}
        }
        let span=min(p.samples,((view.range.count+width-1)/width)*width)
        // Round toward the end unless that would exclude a left-edge trigger.
        var behind=min(p.samples-span,(view.bounds.upperBound-view.range.upperBound)/width*width)
        if let event,event<p.samples-span-behind {behind=min(p.samples-span,behind+width)}
        guard subtileDelay>=0,subtileDelay<p.tileSamples,width==1 || subtileDelay==0,
              UInt64(behind+subtileDelay+span)<=p.endSample else {return nil}
        let end=p.endSample-UInt64(behind+subtileDelay),start=end-UInt64(span)
        var bins=[[PXIeRollingTile]](),values=[String:[Double]]()
        for (k,board) in boards.enumerated() {
            if width==1 {
                guard let (data,_)=copy(board,(start/d)..<((end+d-1)/d)) else {return nil}
                for i in board.activeInputs.indices {
                    let index=k*2+i,scale=scales?[index]
                    let gain=scale?.mvPerCode ?? 1,zero=scale?.zeroMV ?? 0
                    values[template.channels[index]]=data.withUnsafeBytes { bytes in
                        var samples=[Double](repeating:0,count:span)
                        for j in samples.indices {
                            let offset=(j+Int(start%d))*p.bytesPerSample+2*i
                            let word=bytes.loadUnaligned(fromByteOffset:offset,as:Int16.self)
                            samples[j]=Double(Int16(littleEndian:word)>>6)*gain+zero
                        }
                        return samples
                    }
                }
            } else {
                let tiles:[PXIeRollingTile]
                if width>=p.tileSamples {
                    let q=UInt64(p.tileSamples)
                    guard width<=2048,let index=board.historyTiles((start/q)..<(end/q)) else {return nil}
                    if width==p.tileSamples {tiles=index}
                    else {
                        guard width==p.tileSamples*2,index.count%2==0 else {return nil}
                        tiles=stride(from:0,to:index.count,by:2).map {i in
                            var tile=index[i]
                            tile.merge(index[i+1])
                            return tile
                        }
                    }
                } else {
                    // Keep a real ADC sample at each stride. Compute extrema
                    // and moments on private chunks, outside the DMA lock.
                    var index=Array(repeating:PXIeRollingTile(),count:span/width)
                    var cursor=start/d
                    while cursor<end/d {
                        let next=min(end/d,cursor+16384)
                        guard let (data,_)=board.analysisCopy(cursor..<next,waitForWriter:true) else {return nil}
                        let offset=Int(cursor*d-start)/width
                        index.withUnsafeMutableBufferPointer { out in
                            data.withUnsafeBytes { raw in
                                let src=raw.baseAddress!.assumingMemoryBound(to:Int16.self)
                                let n=UInt32(data.count/p.bytesPerSample/width)
                                if let ch=p.sampledInput {
                                    PXIeSingleEnvelopeWidth(src,out.baseAddress!+offset,n,UInt32(width),UInt32(ch))
                                } else {
                                    PXIeRollingEnvelopeWidth(src,out.baseAddress!+offset,n,UInt32(width))
                                }
                            }
                        }
                        cursor=next
                    }
                    tiles=index
                }
                bins.append(tiles)
                for (i,physical) in board.activeInputs.enumerated() {
                    let index=k*2+i,scale=scales?[index]
                    let gain=scale?.mvPerCode ?? 1,zero=scale?.zeroMV ?? 0
                    values[template.channels[index]]=tiles.map {Double(physical==0 ? $0.first0:$0.first1)*gain+zero}
                }
            }
        }
        let dt=1/memory.rate.samplesPerSecond
        var info=template.metadata
        info.totalSamples=Int(end)/width
        info.details["firstGroupSinceArm"]=String(start/d)
        info.details["softwareReduction"]=width==1 ? "none":"liveStride"
        info.details["liveStride"]=width==1 ? nil:String(width)
        let frame=try ScopeFrame(channels:template.channels,values:values,unit:template.unit,
            startS:Double(start)*dt,intervalS:dt*Double(width),
            source:template.source,first:Int(start)/width,metadata:info)
        return Window(frame:frame,bins:bins,span:span,behind:behind)
    }

    static func overview(_ memory:RollingMemory,progress p:RollingMemory.Progress,names:[String],
                        scales:[CenteredLevels.Scale]?,subtileDelay:Int=0) -> History? {
        guard names.count==(memory.companion == nil ? memory.activeInputs.count:4),p.retained>0,
              p.sampledInput==memory.sampledInput,subtileDelay>=0,subtileDelay<p.tileSamples else {return nil}
        var traces=[String:PeakIndex]()
        for (board,source) in [memory,memory.companion].compactMap({$0}).enumerated() {
            var values=[[Double](),[Double]()]
            let columns:[PXIeRollingTile]
            let count=p.samples,delay=UInt64(subtileDelay)
            guard p.firstSample>=delay else {return nil}
            // Resolve the exact sample displaced by trigger alignment, even
            // when the first visible point is in the middle of a DMA group.
            if count<=Waveform.maxSamples {
                var width=1
                while count>4096*width {width*=2}
                guard let (bins,_)=envelope(source,first:p.firstSample-delay,count:count,width:width) else {return nil}
                columns=bins
            } else {
                guard subtileDelay==0,let bins=source.view(columns:2048,shared:p) else {return nil}
                columns=bins.columns
            }
            for (j,i) in source.activeInputs.enumerated() {
                let k=2*board+j
                values[i].reserveCapacity(columns.count*2)
                for bin in columns {
                    values[i].append(Double(i==0 ? bin.lo0:bin.lo1))
                    values[i].append(Double(i==0 ? bin.hi0:bin.hi1))
                }
                if let scales,scales.count==names.count {
                    let s=scales[k]
                    values[i]=values[i].map {$0*s.mvPerCode+s.zeroMV}
                }
                traces[names[k]]=PeakIndex(values[i])
            }
        }
        return History(span:p.samples,traces:traces)
    }

    /// Exact sample coordinates, including a view starting partway through
    /// a packed 64-bit group. Only the bytes covering this viewport are read.
    static func envelope(_ memory:RollingMemory,first:UInt64,count:Int,
                         width:Int,waitForWriter:Bool=false)->([PXIeRollingTile],RollingMemory.Preview?)? {
        let stride=UInt64(memory.samplesPerGroup)
        guard count>0,count<=Waveform.maxSamples+2,(1...1024).contains(width),
              first<=UInt64.max-UInt64(count)-stride else {return nil}
        let end=first+UInt64(count)
        guard let (data,preview)=copy(memory,(first/stride)..<((end+stride-1)/stride),waitForWriter:waitForWriter) else {return nil}
        let full=count/width,tail=count%width
        var bins=[PXIeRollingTile](repeating:.init(),count:full+(tail==0 ? 0:1))
        data.withUnsafeBytes {raw in
            let start=raw.baseAddress!.assumingMemoryBound(to:Int16.self)
            let offset=Int(first%stride)
            if let input=memory.sampledInput {
                PXIeSingleEnvelopeWidth(start+offset,&bins,UInt32(full),UInt32(width),UInt32(input))
                if tail>0 {PXIeSingleEnvelopeWidth(start+offset+full*width,&bins[full],1,UInt32(tail),UInt32(input))}
            } else {
                PXIeRollingEnvelopeWidth(start+2*offset,&bins,UInt32(full),UInt32(width))
                if tail>0 {PXIeRollingEnvelopeWidth(start+2*(offset+full*width),&bins[full],1,UInt32(tail))}
            }
        }
        return (bins,preview)
    }

    // Keep every lock acquisition at the existing 16K-group limit. Old
    // absolute indices are rejected if the producer laps us between chunks.
    static func copy(_ memory: RollingMemory, _ range: Range<UInt64>,waitForWriter:Bool=false) -> (Data, RollingMemory.Preview?)? {
        if range.count <= 16384 { return memory.analysisCopy(range,waitForWriter:waitForWriter) }
        var result = Data(capacity: range.count * 8)
        var preview: RollingMemory.Preview?
        var first = range.lowerBound
        while first < range.upperBound {
            let next = min(first + 16384, range.upperBound)
            guard let (bytes, scale) = memory.analysisCopy(first..<next,waitForWriter:waitForWriter) else { return nil }
            result.append(bytes)
            preview = scale
            first = next
        }
        return (result, preview)
    }

    static func setupSignal(_ memory: RollingMemory, index: Int, scale: CenteredLevels.Scale?,limit:Int?=nil,
                            shared:[RollingMemory]=[]) throws -> [Double]? {
        guard (0..<4).contains(index), let source = index < 2 ? memory : memory.companion else { return nil }
        guard let p=memory.retained(with:shared) else {return nil}
        let available = (limit.map {p.latest(samples:max(1,$0/p.tileSamples)*p.tileSamples)} ?? p).groups
        // Observe up to 16 ms, bounded to one million samples per input.
        let d=source.samplesPerGroup
        let count = min(available.count, 1_000_000/d, Int(ceil(source.rate.samplesPerSecond * 0.016/Double(d))))
        guard count > 0 else { return nil }
        return try signal(source, groups: (available.upperBound - UInt64(count))..<available.upperBound,
                          input: index % 2, scale: scale)
    }

    private static func signal(_ memory: RollingMemory, groups: Range<UInt64>, input: Int,
                               scale: CenteredLevels.Scale?) throws -> [Double]? {
        var values = [Double]()
        guard memory.sampledInput==nil || input==0 else {return nil}
        values.reserveCapacity(groups.count * memory.samplesPerGroup)
        var cursor = groups.lowerBound
        let gain = scale?.mvPerCode ?? 1, zero = scale?.zeroMV ?? 0
        while cursor < groups.upperBound {
            try Task.checkCancellation()
            let stop = min(groups.upperBound, cursor + 16384)
            guard let (data, _) = memory.analysisCopy(cursor..<stop) else { return nil }
            data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
                for i in stride(from: 2 * input, to: bytes.count, by: memory.bytesPerSample) {
                    let raw = bytes.loadUnaligned(fromByteOffset: i, as: Int16.self)
                    values.append(Double(Int16(littleEndian: raw) >> 6) * gain + zero)
                }
            }
            cursor = stop
        }
        return values
    }

    // At 50 MS/s the default 8192 points can lie entirely on one plateau
    // of the 1 kHz probe signal. Search more history without enlarging the
    // displayed page or holding the DMA lock while looking for an edge.
    private static func alignedEnd(_ memory: RollingMemory, available: Range<UInt64>,
                                   samples: Int, input: Int, scale: CenteredLevels.Scale?,
                                   trigger: inout LiveTrigger) throws -> UInt64? {
        let end = available.upperBound
        let d=memory.samplesPerGroup
        let extra = min(1_000_000/d,max(Int(ceil(memory.rate.samplesPerSecond * 0.00125 / Double(d))),
                                   trigger.settings.holdoff,trigger.settings.length))
        let count = min(available.count, (samples+d-1)/d + extra)
        let start = end - UInt64(count)
        guard let values = try signal(memory, groups:start..<end, input:input, scale:scale) else { return nil }
        var settings = trigger.settings
        let changedUnit = trigger.unit != (scale == nil ? "code" : ScopeFrame.estimatedMV)
        if changedUnit, let lo = values.min(), let hi = values.max() {
            settings.level = lo + (hi - lo) * 0.5
            settings.hysteresis = (hi - lo) * 0.02
            trigger.settings = settings
        }
        // Test the full display window *before* suppressing overlapping records.
        // An edge too early to align must not suppress the next eligible edge.
        if settings.length>samples {
            let position=settings.position
            settings.length=max(1,samples/2)
            settings.position=position
            trigger.settings=settings
        }
        try settings.validate(count:samples)
        let target=Int((settings.position * Double(samples-1)).rounded())
        let recordStart=target+settings.delay-settings.pretrigger
        var window=settings
        window.length=samples
        window.pretrigger=target
        window.delay=0
        trigger.hits = .init(total:0,matches:[])
        guard recordStart>=0,recordStart+settings.length<=samples else {return end}
        var origin=start
        var event=try window.find(values[...],limit:4096).matches.last
        if event==nil,start>available.lowerBound {
            guard let search=try scan(memory,available:available,input:input,scale:scale,
                                      settings:window,target:available.count*d) else {return nil}
            event=search.nearest
            origin=available.lowerBound
        }
        guard let hit=event else {return end}
        // DMA reads begin on a group boundary. Keep the exact word offset
        // of the trigger-aligned page, including all four single-input phases.
        trigger.skip = hit.first%d
        trigger.hits = .init(total:1,matches:[
            .init(index:target,width:hit.width,first:recordStart,count:settings.length)
        ])
        return origin + UInt64(hit.first/d+(samples+d-1)/d)
    }

    func snapshot(samples:Int,estimate:Bool,after last:UInt64?,trigger:LiveTrigger? = nil,port:Int?=nil,
                  shared:[RollingMemory]=[]) throws -> Snapshot? {
        let limit:Int
        if case .saved(let recording,_)=self {limit=recording.memory.samplesPerGroup*SD200LiveRecording.pageGroups} else {limit=262144}
        guard (2...limit).contains(samples),samples%2==0 else {throw RollingMemory.invalid}
        switch self {
        case let .playback(file,offset):
            guard last==nil else {return nil}
            return try file.snapshot(offset:offset,samples:samples)
        case let .clip(clip):
            guard last==nil else {return nil}
            return Snapshot(frame:clip.frame,canEstimate:clip.scales != nil,position:UInt64(clip.frame.first),
                            scales:clip.scales)
        case let .saved(recording,offset):
            guard last==nil else {return nil}
            let d=recording.memory.samplesPerGroup,length=(samples+d-1)/d
            let frame=try recording.frame(start:max(0,min(recording.groups-length,offset-length/2)),count:length,
                                          estimate:estimate && recording.allowsEstimate,port:port)
            let scales=recording.memory.activeInputs.compactMap {recording.scale?.scales[$0]}
                + (recording.companion?.scale?.scales ?? [])
            return Snapshot(frame:frame,canEstimate:recording.allowsEstimate,position:UInt64(offset),
                            scales:recording.allowsEstimate ? scales:nil)
        case let .rolling(memory,card):
            guard let progress=memory.retained(with:shared) else {return nil}
            let end=progress.groups.upperBound
            let d=progress.samplesPerGroup
            let samples=min(samples,progress.capacity/progress.bytesPerSample)
            let length=(samples+d-1)/d
            guard end != last,progress.samples>=samples else {return nil}
            let groups=(end-UInt64(length))..<end
            // Read just the scale metadata up front when looking back; copy
            // the full display window only once after choosing its position.
            let lookup = trigger != nil
            let probe = lookup ? (end-1)..<end : groups
            guard let (raw,preview)=Self.copy(memory,probe) else {return nil}
            var blocks=[raw]
            var scales=preview?.card==card ? preview?.scales:nil
            if let peer=memory.companion {
                guard card=="A",let (other,scale)=Self.copy(peer,probe) else {return nil}
                blocks.append(other)
                if let first=scales,let scale,scale.card=="B" {scales=first+scale.scales}
                else {scales=nil}
            }
            var first=groups.lowerBound
            var aligned:TriggerSearch?
            var alignedHits:TriggerSearch.Result?
            var skip=length*d-samples
            if var trigger, lookup {
                let names = blocks.count == 2 ? ScopeFrame.jointStreamLabels(memory.rate.divisor)
                    : ScopeFrame.streamInputLabels(memory.rate.divisor,sampledInput:memory.sampledInput)
                if let i = names.firstIndex(of: trigger.channel) {
                    guard let source = i < 2 ? memory : memory.companion else { return nil }
                    let scale = estimate ? scales?[memory.sampledInput ?? i] : nil
                    guard let stop = try Self.alignedEnd(source, available: progress.groups, samples: samples,
                                                         input: i % 2, scale: scale, trigger: &trigger) else { return nil }
                    aligned = trigger.settings
                    alignedHits = trigger.hits
                    if trigger.hits?.matches.isEmpty==false {skip=trigger.skip}
                    first = stop - UInt64(length)
                }
                let selection = first..<(first + UInt64((samples+skip+d-1)/d))
                guard let (a, _) = Self.copy(memory,selection) else { return nil }
                blocks[0] = a
                if let peer = memory.companion {
                    guard let (b, _) = Self.copy(peer,selection) else { return nil }
                    blocks[1] = b
                }
            }
            var snapshot = try Self.decode(blocks,card:blocks.count==2 ? "AB":card,first:first,
                                   divisor:memory.rate.divisor,paired:true,scales:scales,
                                   estimate:estimate,position:end,live:true,
                                   physicalPorts:blocks.count==1 ? port.map {[$0]}:nil,
                                   sampledInput:memory.sampledInput,trimStart:skip,requested:samples)
            snapshot.common = shared.isEmpty ? nil:progress
            snapshot.alignedTrigger = aligned
            snapshot.alignedHits = alignedHits
            return snapshot
        case let .stream(monitor,card):
            // Independent card clocks must never be merged into one time axis.
            guard let display=monitor.display().first(where:{$0.window.name==card}) else {return nil}
            let window=display.window,index=UInt64(window.index)
            guard last != index else {return nil}
            let groups=PXIeStreamBlockBytes/8
            // The trailing overlap belongs to the next block.
            return try Self.decode([window.bytes.prefix(PXIeStreamBlockBytes)],card:card,
                first:index*UInt64(groups),divisor:window.divisor,paired:display.inputs != nil,
                scales:display.inputs==nil ? nil:display.scales,estimate:estimate,position:index,live:false)
        }
    }

    static func decode(_ blocks:[Data],card:String,first:UInt64,divisor:Int,paired:Bool,
                               scales:[CenteredLevels.Scale]?,estimate:Bool,position:UInt64,live:Bool,archive:Bool=false,
                               skipSample:Bool=false,physicalPorts:[Int]?=nil,sampledInput:Int?=nil,
                               trimStart:Int=0,requested:Int?=nil) throws -> Snapshot {
        let joint=blocks.count==2
        guard blocks.count==1 || joint,blocks[0].count%8==0,blocks.allSatisfy({$0.count==blocks[0].count}),
              sampledInput.map({paired && !joint && (0...1).contains($0)}) ?? true else {throw RollingMemory.invalid}
        let names=joint ? ScopeFrame.jointStreamLabels(divisor) :
            paired ? ScopeFrame.streamPairLabels(divisor):ScopeFrame.laneNames
        let labels=sampledInput.map {[names[$0]]} ?? names
        let scales=sampledInput.flatMap {ch in scales.flatMap {$0.count==2 ? [$0[ch]]:nil}} ?? scales
        let stride=sampledInput != nil ? 2:(paired ? 4:8)
        let offset=skipSample ? 1:trimStart
        let total=blocks[0].count/stride
        let count=requested ?? (total-(skipSample ? 2:0))
        guard (0..<(8/stride)).contains(offset),count>0,count<=total-offset else {throw RollingMemory.invalid}
        let dt=Double(divisor)/(paired ? 2.5e9:1.25e9)
        let canEstimate=scales?.count==labels.count
        let scaled=estimate && canEstimate
        var values=[String:[Double]]()
        for (i,name) in labels.enumerated() {
            let scale=scaled ? scales?[i]:nil
            let gain=scale?.mvPerCode ?? 1,zero=scale?.zeroMV ?? 0
            let lane=paired ? i%2:i
            values[name]=try blocks[joint ? i/2:0].withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                var row=[Double](repeating:0,count:count)
                for j in row.indices {
                    let word=raw.loadUnaligned(fromByteOffset:(j+offset)*stride+lane*2,as:Int16.self)
                    let code=Int16(littleEndian:word) >> (archive ? 0:6)
                    if archive && !(-512...511).contains(code) {throw RollingMemory.invalid}
                    row[j]=Double(code)*gain+zero
                }
                return row
            }
        }
        var details=["card":card,"encoding":"signed10","timingMode":"nominal","preview":"true",
                     "divisor":String(divisor),"timebaseVerified":"false","physicalChannelsVerified":"false",
                     "firstGroupSinceArm":String(first),"voltageVerified":"false","calibrated":"false"]
        let displayed=physicalPorts?.map {"P"+String($0)}.joined(separator:"+") ?? card
        if let physicalPorts {
            details["physicalPorts"]=physicalPorts.map(String.init).joined(separator:",")
            if physicalPorts.count==1 {details["physicalPort"]=String(physicalPorts[0])}
            details["card"]=displayed
        }
        if archive {details["preview"]="false"}
        if paired {ScopeFrame.describeStreamPairs(divisor,in:&details,sampledInput:sampledInput)}
        if joint {
            details["relativeDelayVerified"]="false"
            details["hardwarePhaseVerified"]="false"
            if scaled {details["perCardScale"]="true"}
        }
        if scaled {details["levelEstimate"]="fixedOffsetTable"}
        let start=Int(first)*(8/stride)+offset
        let frame=try ScopeFrame(channels:labels,values:values,unit:scaled ? ScopeFrame.estimatedMV:"code",
            startS:Double(start)*dt,intervalS:dt,source:"PXIe-5160 · "+displayed+(live ? " · Live":" · Stream"),
            first:start,metadata:.init(format:live ? "live":"stream",origin:archive ? "archive":"SD200",totalSamples:start+count,details:details))
        return Snapshot(frame:frame,canEstimate:canEstimate,position:position,scales:canEstimate ? scales:nil)
    }
}

extension RollingMemory {
    /// The fastest writer can be a block ahead. A shared group must
    /// choose a common interval before trigger search, history or copying.
    func retained(with shared:[RollingMemory])->Progress? {
        var p=progress
        if let companion {
            guard let common=p.intersection(companion.progress) else {return nil}
            p=common
        }
        for memory in shared where memory !== self {
            guard memory.rate==rate,let common=p.intersection(memory.progress) else {return nil}
            p=common
        }
        return p
    }
}
