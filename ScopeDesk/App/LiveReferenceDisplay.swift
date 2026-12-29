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
            guard enabled else {mv=raw[...];return}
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
    let enabled:Bool

    /// Do not bridge a long wait, even if the next ordinal is contiguous.
    /// Paired arms use the same slot on each arm. The one-second lifetime
    /// is computed on the driver clock, never against the display clock.
    static func compatible(_ prior:[LiveRefFrame],_ current:LiveRefFrame)->Bool {
        let s=current.settings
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
        guard frame.hit,frame.bytes.count==4*frame.settings.points,frame.settings.points>0,
              frame.bytes.count%8==0,frame.scales.count==2 else {throw LiveRefFrame.invalid}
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
        guard frame.settings.io.localComparator else {return nil}
        let x=tracks[frame.settings.input],i=Int(frame.zero)
        guard let a=x.value(i),let b=x.value(i+1) else {return nil}
        return a+(b-a)*(frame.zero-Double(i))
    }

    /// Every raw word is exported. Corrected fields are blank where the
    /// filter lacks support. Never fill a missing result with the raw trace.
    func csv()->String {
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
