import Foundation

extension LiveRefHistory {
    /// Only earlier hits in this in-memory run. A missed arm, a change
    /// of source or a gap in the receipt chain invalidates the pair.
    func training(for current:LiveRefFrame)->[LiveRefFrame] {
        let stride=current.settings.dual ? 2:1
        guard let end=frames.firstIndex(where:{$0.id==current.id}),
              end>=2*stride,frames[end].reference==current.reference else {return []}
        return [frames[end-2*stride],frames[end-stride]]
    }
}

/// A derived view of a single hardware receipt. Keep the input data,
/// comparator setting and timing immutable. CH0 and CH1 qualify separately.
struct LiveRefDisplay:Sendable {
    struct Track:Sendable {
        let raw:[Double]
        let mv:ArraySlice<Double>     // retains original sample indices
        var fit:LiveInterleave.Fit?
        var dc:LiveRefDC.Fit?
        var reason:LiveInterleave.Failure?

        var usedPrevious=false
        var usedQuad=false

        private static func lanes(_ frame:LiveRefFrame,_ input:Int)->([Double],[Double]) {
            frame.bytes.withUnsafeBytes { (data:UnsafeRawBufferPointer)->([Double],[Double]) in
                var a=[Double](),b=[Double]()
                a.reserveCapacity(frame.points/2);b.reserveCapacity(frame.points/2)
                for i in stride(from:input*4,to:data.count,by:8) {
                    a.append(Double(Int16(littleEndian:data.loadUnaligned(fromByteOffset:i,as:Int16.self))>>6))
                    b.append(Double(Int16(littleEndian:data.loadUnaligned(fromByteOffset:i+2,as:Int16.self))>>6))
                }
                return (a,b)
            }
        }

        init(_ frame:LiveRefFrame,_ input:Int,enabled:Bool,calibration:LiveRefDC.Fit?,
             prior:[LiveRefFrame])throws {
            try Task.checkCancellation()
            raw=frame.millivolts(input)
            guard enabled,frame.settings.io.divider==1,!raw.isEmpty else {mv=raw[...];return}
            if frame.settings.io.oneChannel != nil {
                guard let model=frame.quad,frame.bytes.count/8>2*InterleaveDSP.radius else {
                    mv=raw[...];return
                }
                mv=try model.corrected(frame,raw:raw)
                usedQuad=true
                return
            }
            let scale=frame.scales[input]
            let (x,y)=Self.lanes(frame,input)
            do {
                let (result,used)=try LiveInterleave.forDisplay(even:x,odd:y,center:-scale.zeroMV/scale.mvPerCode,
                    sampleHz:frame.settings.io.clockInput?.rate ?? 2_500_000_000,
                    previous:prior.count==2 ? {prior.map {Self.lanes($0,input)}}:nil)
                usedPrevious=used
                let range=result.range
                var values=raw
                for (j,k) in range.enumerated() {values[k]=result.codes[j]*scale.mvPerCode+scale.zeroMV}
                mv=values[range]
                fit=result.fit
            } catch let error as LiveInterleave.Failure {
                reason=error
                // A slow or static signal need not excite the timing fit.
                // The separate DC self-check supplies NO phase correction.
                // Never extrapolate the measured span or double-apply gain.
                if let cal=calibration,cal.input==input,cal.apply,error != .clipped,
                   error != .geometry,raw.allSatisfy({abs($0)<=125}) {
                    mv=raw.enumerated().map {cal.corrected($0.element,odd:$0.offset%2==1)}[...]
                    dc=cal
                } else {mv=raw[...]}
            }
        }
        func value(_ index:Int)->Double? {mv.indices.contains(index) ? mv[index]:nil}
    }
    let frame:LiveRefFrame
    let tracks:[Track]

    /// Only the common valid samples are suitable for cross-channel math.
    var common:Range<Int> {
        if let input=frame.settings.io.oneChannel?.input {return tracks[input].mv.indices}
        let first=max(tracks[0].mv.startIndex,tracks[1].mv.startIndex)
        return first..<max(first,min(tracks[0].mv.endIndex,tracks[1].mv.endIndex))
    }
    static func canvasSource(_ frame:LiveRefFrame)->String {
        "PXIe-5160 · "+frame.settings.id.label
    }
    static func canvasChannels(_ frame:LiveRefFrame)->[String] {
        let d=frame.settings.io.divider
        return d==1 ? frame.inputs.map {ScopeFrame.pairNames[$0]}:ScopeFrame.streamPairLabels(d)
    }
    static func canvasDetails(_ frame:LiveRefFrame,trigger:Double)->[String:String] {
        let id=frame.settings.id,d=frame.settings.io.divider
        var details=["card":id.port==2 ? "A":id.port==3 ? "B":id.label,"triggerSample":String(trigger),
                "triggerRecord":frame.label,
                "timebaseVerified":"false","voltageVerified":"false",
                "physicalChannelsVerified":"false","calibrated":"false"]
        if let one=frame.settings.io.oneChannel {
            details["sampledInput"]=String(one.input)
            details["adcMode"]=String(one.mode)
            details["adcOrder"]=frame.columnOrder.map(String.init).joined(separator:",")
            details["adcOrderVerified"]=String(frame.fourCoreOrderMeasured)
            if frame.internalQuadReference {details["analogPath"]="internalQuadReference"}
            details["timingMode"]="nominal"
        }
        if d != 1 {
            ScopeFrame.describeStreamPairs(d,in:&details)
            details["timingMode"]="nominal"
        }
        return details
    }

    /// Preserve the fractional hardware reference after trimming the FIR edges.
    func canvasFrame(_ selection:Range<Int>?=nil) throws -> ScopeFrame {
        let range=selection ?? common
        guard !range.isEmpty,range.clamped(to:common)==range else {throw LiveRefFrame.invalid}
        let first=range.lowerBound,end=range.upperBound
        let channels=Self.canvasChannels(frame)
        let values=Dictionary(uniqueKeysWithValues:zip(channels,frame.inputs.map {Array(tracks[$0].mv[first..<end])}))
        // Index a slice of an onboard record from the start of that record.
        let base=frame.deepWindow.map {$0.first+first} ?? 0
        var details=Self.canvasDetails(frame,trigger:frame.zero-Double(first)+Double(base))
        if frame.settings.io.oneChannel != nil {details["quadCorrection"]=String(tracks.contains {$0.usedQuad})}
        if let window=frame.deepWindow {
            details["onboardSamplesPerInput"]=String(frame.settings.residentPoints)
            details["onboardFirstSample"]=String(window.first+first)
        }
        return try ScopeFrame(channels:channels,values:values,unit:ScopeFrame.estimatedMV,
            startS:frame.timeNS(first)*1e-9,intervalS:frame.settings.io.sampleNS*1e-9,
            source:Self.canvasSource(frame),first:base,
            metadata:.init(format:"buffer",origin:"SD200",
                totalSamples:frame.deepWindow==nil ? end-first:frame.settings.residentPoints,details:details))
    }
    let enabled:Bool

    /// Do not bridge a long wait, even if the next ordinal is contiguous.
    /// Paired arms use the same slot on each arm. The one-second lifetime
    /// is computed on the driver clock, never against the display clock.
    static func compatible(_ prior:[LiveRefFrame],_ current:LiveRefFrame)->Bool {
        let s=current.settings
        if let event=current.event {
            // One software arm covers all of these records. The front end
            // was not touched between them, even if some were overwritten.
            guard prior.count==2,current.hit,let first=prior[0].event,event.observedUS>=first.observedUS,
                  event.observedUS-first.observedUS<=1_000_000,current.tableSHA256 != nil else {return false}
            return zip(prior,prior.dropFirst()+[current]).allSatisfy {a,b in
                a.hit && a.settings==s && a.ordinal==current.ordinal && a.event?.run==event.run && a.scales==current.scales &&
                a.tableSHA256==current.tableSHA256 && a.bytes.count==current.bytes.count &&
                a.reference<b.reference && (a.event?.number ?? .max)<(b.event?.number ?? 0)
            }
        }
        guard prior.count==2,s.id.valid,s.batch,s.hold,!s.diagnostic,s.io.clockInput==nil,
              (0..<s.segments).contains(current.segment),[4096,16384,65536].contains(s.points),
              let hash=current.tableSHA256,hash.utf8.count==64,
              hash.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}),
              let start=prior.first?.cycle?.beganUS,let finish=current.cycle?.observedUS,
              finish>=start,finish-start<=1_000_000 else {return false}
        let trio=prior+[current]
        guard trio.allSatisfy({ frame in
            frame.hit && frame.settings==s && frame.segment==current.segment &&
            frame.scales==current.scales && frame.tableSHA256==hash && frame.header.count==s.headerWords &&
            frame.activeMV==current.activeMV && frame.rearmMV==current.rearmMV &&
            frame.reference>0 && frame.bytes.count==4*s.points &&
            frame.cycle?.ordinal==frame.ordinal && !frame.cancelled
        }) else {return false}
        for (a,b) in zip(trio,trio.dropFirst()) {
            guard let c=a.cycle,let d=b.cycle,c.firstOrdinal==d.firstOrdinal,
                  c.leaseFirst==d.leaseFirst,d.gap(after:c) != nil,
                  b.follows(a),b.reference>a.reference else {return false}
        }
        return true
    }

    init(_ frame:LiveRefFrame,enabled:Bool,calibration:LiveRefDC.Checked?=nil,prior:[LiveRefFrame]=[])throws {
        let s=frame.settings
        let groups=(frame.firstPhase+s.samples+3)/4
        let bytes=s.io.oneChannel==nil ? 4*s.points:groups*8
        guard frame.hit,frame.bytes.count==bytes,s.points>0,(!s.paged || frame.deepWindow != nil),
              frame.bytes.count%8==0,frame.scales.count==2,
              frame.quad?.matches(s,digest:frame.tableSHA256,ordinal:frame.ordinal,scales:frame.scales) ?? true
        else {throw LiveRefFrame.invalid}
        self.frame=frame
        self.enabled=enabled
        let active=calibration.flatMap { c in
            c.id==frame.settings.id && frame.settings.io.clockInput==nil && frame.settings.io.bandwidth==c.bandwidthMHz &&
                !frame.settings.diagnostic && c.tableSHA256==frame.tableSHA256 &&
                c.lastOrdinal<frame.ordinal && c.fits.count==2 ? c.fits:nil
        }
        let recent=enabled && Self.compatible(prior,frame) ? prior:[]
        tracks=try (0...1).map {try Track(frame,$0,enabled:enabled,calibration:active?[$0],prior:recent)}
    }
    var measuredAtRef:Double? {
        guard frame.settings.io.localComparator || frame.settings.io.oneChannel?.input==frame.settings.input
        else {return nil}
        let x=tracks[frame.settings.input],i=Int(frame.zero)
        guard let a=x.value(i),let b=x.value(i+1) else {return nil}
        return a+(b-a)*(frame.zero-Double(i))
    }

    /// Every raw word is exported. Corrected fields are blank where the
    /// filter lacks support. Never fill a missing result with the raw trace.
    func csv()->String {
        if let one=frame.settings.io.oneChannel {
            let input=one.input,x=tracks[input]
            var text="time_ns,CH\(input)_mV,code,dma_column,order_verified"
            if x.usedQuad {text+=",CH\(input)_quad_mV"}
            text+="\n"
            let scale=frame.scales[input],columns=frame.columnOrder
            for k in x.raw.indices {
                let code=Int(((x.raw[k]-scale.zeroMV)/scale.mvPerCode).rounded())
                let column=columns[(frame.firstPhase+k)%4]
                text+="\(frame.timeNS(k)),\(x.raw[k]),\(code),\(column),\(frame.fourCoreOrderMeasured)"
                if x.usedQuad {text+=","+(x.value(k).map {String($0)} ?? "")}
                text+="\n"
            }
            return text
        }
        let used=tracks.indices.filter {tracks[$0].fit != nil || tracks[$0].dc != nil}
        var text="time_ns,CH0_mV,CH1_mV"
        for i in used {
            let method=tracks[i].dc != nil ? "selfcal":(tracks[i].usedPrevious ? "interleave_prior2":"interleave")
            text+=",CH\(i)_\(method)_mV"
        }
        text+="\n"
        for k in 0..<frame.points {
            text+="\(frame.timeNS(k)),\(tracks[0].raw[k]),\(tracks[1].raw[k])"
            for i in used {
                text+=","
                if let mv=tracks[i].value(k) {text+=String(mv)}
            }
            text+="\n"
        }
        return text
    }
}

/// The two arrays are advanced atomically. Each can start at a different
/// ordinal and their clocks need not share an epoch. Array position only
/// becomes a valid correspondence after the bus receipts matched.
struct LiveBusHistory:Sendable {
    let plan:LiveBusPlan
    private(set) var source,listener:LiveRefHistory
    private(set) var last:LiveBusFrame?
    private(set) var comparisons=0
    private(set) var readouts=0,overlapping=0
    private(set) var releaseSkewUS:UInt64?
    var passiveGate:Bool {last?.source.transfer?.passiveGate==true}
    /// Use complete events as the unit, so a two-segment group counts once.
    /// These intervals are all in the monotonic host clock domain.
    struct Durations:Sendable {
        private(set) var samples=[UInt64]()
        mutating func add(_ microseconds:UInt64) {
            if samples.count==32 {samples.removeFirst()}
            samples.append(microseconds)
        }
        var stats:(count:Int,last:UInt64,median:Double,p95:UInt64)? {
            guard let last=samples.last else {return nil}
            let sorted=samples.sorted(),n=sorted.count
            let median=(Double(sorted[(n-1)/2])+Double(sorted[n/2]))*0.5
            return (n,last,median,sorted[(19*n-1)/20])
        }
    }
    private(set) var deliveredUS=Durations()
    private(set) var rearmUS=Durations()
    private(set) var idleUS=Durations()
    // The listener leaves the armed state first. Measuring only from
    // source expiry omits the handoff that protects the shared line.
    private(set) var listenerIdleUS=Durations()
    private(set) var closeUS=Durations()
    private(set) var first:LiveBusTiming.Origin?
    private(set) var tickChanges=0
    private(set) var alignedSegments=0
    let calibration:LiveBusTiming.Calibration?
    private(set) var maximumError=0
    let clock:LiveBusTiming.ClockReference?
    init(_ plan:LiveBusPlan) {self.init(plan,calibration:nil)}
    init(_ plan:LiveBusPlan,calibration:LiveBusTiming.Calibration?,clock:LiveBusTiming.ClockReference?=nil,
         policy:RecordRing.Policy = .circular) {
        self.plan=plan;self.calibration=calibration;self.clock=clock
        source=LiveRefHistory(policy:policy)
        listener=LiveRefHistory(policy:policy)
    }

    mutating func append(_ frame:LiveBusFrame,seconds:Double)throws {
        guard frame.source.settings==plan.source,frame.listener.settings==plan.listener,
              frame.sequence==(last?.sequence ?? 0)+(frame.hit ? 1:0) else {throw LiveRefFrame.invalid}
        var a=source,b=listener
        try a.append(frame.source,seconds:seconds,discardUnpaired:frame.discardedAtStop)
        try b.append(frame.listener,seconds:seconds,discardUnpaired:frame.discardedAtStop)
        guard a.frames.count==b.frames.count,a.hits==b.hits,a.partials==b.partials,
              a.waits==b.waits,a.attempts==b.attempts else {throw LiveRefFrame.invalid}
        if source.hits==0,frame.hit {
            first=LiveBusTiming.Origin(frame.source.firstFrame ?? frame.source,frame.listener.firstFrame ?? frame.listener)
        }
        if frame.hit,let clock {
            func qualified(_ tx:LiveRefFrame,_ rx:LiveRefFrame)->Int {
                guard let origin=LiveBusTiming.Origin(tx,rx) else {return 0}
                return clock.offset(origin,tx,rx)==nil ? 0:1
            }
            if let x=frame.source.firstFrame,let y=frame.listener.firstFrame {
                alignedSegments+=qualified(x,y)
            }
            alignedSegments+=qualified(frame.source,frame.listener)
        }
        if let a=frame.source.transfer,let b=frame.listener.transfer,
           a.releasedUS>0,b.releasedUS>0 {
            releaseSkewUS=max(a.releasedUS,b.releasedUS)-min(a.releasedUS,b.releasedUS)
        }
        if let overlap=frame.dmaOverlapUS {
            readouts+=1
            if overlap>0 {overlapping+=1}
        }
        if let next=frame.source.cycle {
            if frame.hit,let rx=frame.listener.cycle {
                let published=max(next.publishedUS,rx.publishedUS)
                if published>=next.observedUS {deliveredUS.add(published-next.observedUS)}
            }
            if let prior=last,let previous=prior.source.cycle,next.armedUS>=previous.observedUS {
                let us=next.armedUS-previous.observedUS
                if prior.hit {rearmUS.add(us)}
                else if !prior.cancelled && !prior.partial && !prior.discardedAtStop {
                    idleUS.add(us)
                    if let rx=prior.listener.cycle,rx.publishedUS<=previous.observedUS {
                        listenerIdleUS.add(next.armedUS-rx.observedUS)
                        closeUS.add(previous.observedUS-rx.publishedUS)
                    }
                }
            }
        }
        source=a;listener=b;last=frame
        tickChanges+=frame.intervalErrors.filter{$0 != 0}.count
        comparisons+=frame.intervalErrors.count
        maximumError=max(maximumError,frame.intervalErrors.map(abs).max() ?? 0)
    }
    func other(_ f:LiveRefFrame)->LiveRefFrame? {
        guard f.settings==plan.source,let index=source.frames.firstIndex(where:{$0.id==f.id}),
              source.frames[index].reference==f.reference,listener.frames.indices.contains(index),
              listener.frames[index].segment==f.segment else {return nil}
        return listener.frames[index]
    }
}

/// Both fits belong to exactly one received event. Replacing this value
/// replaces all four traces in a single render, including during replay.
struct LiveRefPresentation:Sendable {
    var group:(source:LiveRefFrame,listener:LiveRefFrame)?
    let revision=UUID()
    let source:LiveRefDisplay
    let listener:LiveRefDisplay?
    let timing:LiveBusTiming?
    init(_ frame:LiveRefFrame,enabled:Bool,calibration:LiveRefDC.Checked?,
         prior:[LiveRefFrame],pair:LiveBusHistory?,peerCal:LiveRefDC.Checked?,train:Bool,
         groupMember:Bool=false)throws {
        if groupMember {
            // A divided short record follows the Multi-Record pair protocol.
            // It has no legacy LiveBusHistory. Its peer was verified at seal.
            guard frame.settings.grouped,frame.settings.io.bus != nil,frame.recordArm != nil,
                  pair==nil else {throw LiveRefFrame.invalid}
        } else {
            guard (frame.settings.io.bus == .source)==(pair != nil),
                  frame.settings.io.bus != .listener else {throw LiveRefFrame.invalid}
        }
        source=try LiveRefDisplay(frame,enabled:enabled,calibration:calibration,prior:prior)
        if let pair {
            guard let second=pair.other(frame) else {throw LiveRefFrame.invalid}
            timing=LiveBusTiming(frame,second,baseline:pair.first,calibration:pair.calibration,clock:pair.clock)
            listener=try LiveRefDisplay(second,enabled:enabled,calibration:peerCal,
                                    prior:train ? pair.listener.training(for:second):[])
        } else {listener=nil;timing=nil}
    }
    func csv()throws->String {
        guard let listener else {return source.csv()}
        // Keep both original local timestamps. Additional columns are
        // references for this event, never resampled or shifted ADC data.
        let a=source.csv().split(separator:"\n"),b=listener.csv().split(separator:"\n")
        guard a.count==b.count,a.count==source.frame.points+1 else {throw LiveRefFrame.invalid}
        func names(_ line:Substring,_ prefix:String)->String {
            line.split(separator:",").map{prefix+"_"+$0}.joined(separator:",")
        }
        let tx=source.frame.settings.id.label,rx=listener.frame.settings.id.label
        var text=names(a[0],tx)+","+names(b[0],rx)+",\(tx)_REF_ticks,\(rx)_REF_ticks"
        var fields=",\(source.frame.reference),\(listener.frame.reference)"
        if let timing {
            text+=",\(rx)_delta_ticks_since_first,\(rx)_relative_change_ps"
            fields+=",\(timing.deltaTicks),"+(timing.relativePS.map {String($0)} ?? "")
            if let ps=timing.backplanePS {
                text+=",\(rx)_internal_REF_offset_ps,\(rx)_backplane_ns"
                fields+=",\(ps)"
            } else if let ref=timing.reference,let ps=timing.commonPS {
                text+=",pilot_Hz,\(rx)_CH1_to_\(tx)_CH0_offset_ps,\(rx)_pilot_branch0_ns"
                fields+=",\(ref.hz),\(ps)"
            }
        }
        text+="\n"
        for i in 1..<a.count {
            text+=String(a[i])+","+String(b[i])+fields
            if let ps=timing?.backplanePS ?? timing?.commonPS {text+=","+String(listener.frame.timeNS(i-1)+ps/1000)}
            text+="\n"
        }
        return text
    }
}
