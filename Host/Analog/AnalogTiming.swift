import Foundation

/// Derived only from a validated analog packet and the calibration table in
/// that recording. k1212 and k1213 retain the fractional time after flooring
/// the DMA address. The synchronized reference supplies the coarse tick, even
/// for the observed -19 tick offset in the TDC word. No cable delay or sample
/// phase is inferred. One coarse tick spans 16 phases, a group spans 2*D.
struct AnalogTiming: Equatable, Encodable {
    let referenceTicks: UInt64
    let referenceGroup, divisor, phase, rawCode, clampedCode, minCode, maxCode: Int
    let groupNumerator, groupDenominator: Int

    // A four-tag PFI packet carries no TDC word. It can share the
    // waveform coordinates but cannot take part in a fine interval.
    init?(digitalStart start:UInt64,reference:UInt64,divisor:Int=1,
          limit:UInt64=UInt64(PXIeLiveRefHoldUS)*157+512) {
        guard let d=UInt32(exactly:divisor),pxieTriggerDivider(d) != 0,start>0,reference>start,reference<1<<61,
              limit<=1<<49,reference-start<=limit else {return nil}
        referenceTicks=reference
        let groups=Int(reference-start)*8
        referenceGroup=groups/divisor
        self.divisor=divisor
        minCode=0
        maxCode=0
        phase=0
        rawCode=0
        clampedCode=0
        groupNumerator=groups%divisor
        groupDenominator=divisor
    }
    var hasFineTime:Bool {minCode<maxCode}

    init?(start:UInt64, reference:UInt64, fine:UInt64, bounds:ClosedRange<Int>, divisor:Int, triggered:Bool=false) {
        guard let d=UInt32(exactly:divisor),start>0, reference>start,
              fine<1<<61, (triggered ? pxieTriggeredReferenceOK(fine,reference,d):pxieTomicReferenceOK(fine,reference,d)) != 0,
              bounds.lowerBound>=0, bounds.upperBound<=255, bounds.lowerBound<bounds.upperBound
        else { return nil }
        self.divisor=divisor
        referenceTicks=reference
        minCode=bounds.lowerBound
        maxCode=bounds.upperBound
        rawCode=Int(fine&255)
        clampedCode=min(max(rawCode,minCode),maxCode)
        phase=Int((fine>>8)&15)
        let width=maxCode-minCode
        // The 49-bit coarse TDC payload and the reference check above
        // bound this product to less than 2^62, including a borrowed tick.
        let elapsed=(Int(reference-start)*16+phase)*width-(clampedCode-minCode)
        groupDenominator=2*divisor*width
        referenceGroup=elapsed/groupDenominator
        groupNumerator=elapsed%groupDenominator
    }

    var groupFraction: Double { Double(groupNumerator)/Double(groupDenominator) }
    var nominalOffsetPS: Double { 800*Double(divisor)*groupFraction }

    // Compare consecutive events on one input card, never across devices.
    // Keep the sub-tick difference separate until after the integer subtraction.
    struct Interval: Encodable, Equatable {
        let wholeTicks: UInt64
        let numerator, denominator: Int
        var nominalNS: Double { (Double(wholeTicks)+Double(numerator)/Double(denominator))*6.4 }
    }

    func interval(since prior:Self) -> Interval? {
        guard referenceTicks>prior.referenceTicks, divisor==prior.divisor,
              minCode==prior.minCode, maxCode==prior.maxCode else { return nil }
        let width=maxCode-minCode
        let d=16*width
        if !hasFineTime {return Interval(wholeTicks:referenceTicks-prior.referenceTicks,numerator:0,denominator:1)}
        let delta=(phase-prior.phase)*width+prior.clampedCode-clampedCode
        let ticks=referenceTicks-prior.referenceTicks
        // Opposite endpoints can differ by exactly one whole tick in
        // either direction. Normalize both the carry and the borrow.
        let whole=delta<0 ? ticks-1 : delta==d ? ticks+1 : ticks
        let remainder=delta<0 ? delta+d : delta%d
        guard whole>0 || remainder>0 else { return nil }
        return Interval(wholeTicks:whole,numerator:remainder,denominator:d)
    }
}

// A reading is tied to a physical record index, never to the current UI
// page. Fail if a slot drops its timestamp or the calibration changes.
extension AnalogTiming {
    /// This index uses the candidate 01/23 order. It never changes the DMA
    /// bounds. Count from the same hardware start as referenceGroup.
    struct PairEstimate: Encodable, Equatable {
        let sampleFromStart,withinGroup,numerator,denominator:Int
        let nominalResidualPS:Double
        let orderVerified=false

        func sampleInRecord(pretriggerGroups:Int)->Int? {
            guard pretriggerGroups>=0, pretriggerGroups<=sampleFromStart/2 else {return nil}
            return 2*pretriggerGroups+withinGroup
        }
    }

    var pairEstimate:PairEstimate? {
        guard divisor==1 else {return nil}
        let width=groupDenominator/2
        let (position,n)=groupNumerator.quotientAndRemainder(dividingBy:width)
        return PairEstimate(sampleFromStart:referenceGroup*2+position,withinGroup:position,
                            numerator:n,denominator:width,nominalResidualPS:400*Double(n)/Double(width))
    }

    struct Reading: Encodable, Equatable {
        let pairEstimate:PairEstimate?
        let slot: Int
        let point: AnalogTiming
        let sincePrevious: Interval?
        let nominalOffsetPS: Double
        let nominalIntervalNS: Double?
    }

    static func readings(_ events:[Self?]) -> [Reading]? {
        guard [1,2,4,8,16].contains(events.count) else { return nil }
        var rows=[Reading]()
        for (i, candidate) in events.enumerated() {
            guard let t=candidate else { return nil }
            let gap=rows.last.flatMap { t.interval(since:$0.point) }
            guard i==0 || gap != nil else { return nil }
            rows.append(Reading(pairEstimate:t.pairEstimate,slot:i+1,point:t,sincePrevious:gap,
                                nominalOffsetPS:t.nominalOffsetPS,nominalIntervalNS:gap?.nominalNS))
        }
        return rows
    }
}
