import Foundation

/// A derived view of a single hardware receipt. Keep the input data,
/// comparator setting and timing immutable. CH0 and CH1 qualify separately.
struct LiveRefDisplay:Sendable {
    struct Track:Sendable {
        let raw:[Double]
        let mv:ArraySlice<Double>     // retains original sample indices
        var fit:LiveInterleave.Fit?
        var dc:LiveRefDC.Fit?
        var reason:LiveInterleave.Failure?

        init(_ frame:LiveRefFrame,_ input:Int,enabled:Bool,calibration:LiveRefDC.Fit?) throws {
            try Task.checkCancellation()
            raw=frame.millivolts(input)
            guard enabled else {mv=raw[...];return}
            let scale=frame.scales[input]
            let (x,y)=frame.bytes.withUnsafeBytes { (data:UnsafeRawBufferPointer)->([Double],[Double]) in
                var a=[Double](),b=[Double]()
                a.reserveCapacity(frame.points/2);b.reserveCapacity(frame.points/2)
                for i in stride(from:input*4,to:data.count,by:8) {
                    a.append(Double(Int16(littleEndian:data.loadUnaligned(fromByteOffset:i,as:Int16.self))>>6))
                    b.append(Double(Int16(littleEndian:data.loadUnaligned(fromByteOffset:i+2,as:Int16.self))>>6))
                }
                return (a,b)
            }
            do {
                let result=try LiveInterleave.calibrate(even:x,odd:y,center:-scale.zeroMV/scale.mvPerCode,
                    sampleHz:frame.settings.io.clockInput?.rate ?? 2_500_000_000)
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

    init(_ frame:LiveRefFrame,enabled:Bool,calibration:LiveRefDC.Checked?=nil)throws {
        guard frame.hit,frame.bytes.count==4*frame.settings.points,frame.settings.points>0,
              frame.bytes.count%8==0,frame.scales.count==2 else {throw LiveRefFrame.invalid}
        self.frame=frame
        self.enabled=enabled
        let active=calibration.flatMap { c in
            c.id==frame.settings.id && frame.settings.io.clockInput==nil && frame.settings.io.bandwidth==c.bandwidthMHz &&
                !frame.settings.diagnostic && c.tableSHA256==frame.tableSHA256 &&
                c.lastOrdinal<frame.ordinal && c.fits.count==2 ? c.fits:nil
        }
        tracks=try (0...1).map {try Track(frame,$0,enabled:enabled,calibration:active?[$0])}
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
        for i in used {text+=tracks[i].dc != nil ? ",CH\(i)_selfcal_mV":",CH\(i)_interleave_mV"}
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
