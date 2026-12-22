import Foundation

/// Derived from the retained groups of a checked full or short record. Coordinates
/// are ADC groups. Neither the TDC nor the nominal clock shifts a sample.
struct FullEdgeReadout {
    struct Lane {
        let column: Int
        let before, after: Double
        let halfGroups, levelGroups, transitionGroups: Double?
        // Relative group positions in chronological order. On a falling
        // step these correspond to the 90% and 10% levels respectively.
        let startGroups, finishGroups: Double?
        var delta: Double { after - before }
    }

    let scale: TomicStepScale
    var expectedCodes: Double { scale.predictedCodes }
    var activeCode: Double { scale.activeCode }
    let lanes: [Lane]
    static let width = 16
    static let plateau = 4096
    // Four contiguous page lengths around the reference, retained in
    // full resolution. This does not issue a new card or DMA request.
    static var stepWindow: Range<Int> { (PXIeDepthPre-240_000)..<(PXIeDepthPre+240_000) }

    // Average adjacent blocks, require a fresh low plateau and reject a
    // second excursion beyond the guard band. Missing measurements leave
    // the original ADC values and the hardware reference intact.
    private struct Crossing {
        let level: Double
        let band: Double
        var reached = false
        var armed = false
        var invalid = false
        var last: Double?
        var candidate: Double?

        mutating func add(_ sample: Double, index: Int, block: Int) {
            guard !invalid else { return }
            if sample <= level - band {
                if reached { invalid = true }
                armed = true
                candidate = nil
            } else if !reached && armed {
                if let previous = last, previous < level, sample >= level {
                    let f = (level - previous) / (sample - previous)
                    candidate = Double(index - block) + Double(block - 1) / 2 + f * Double(block)
                }
                if sample >= level + band { reached = true }
            } else if !armed && sample >= level + band {
                invalid = true
            }
            last = sample
        }

        func position(_ reference: Int) -> Double? {
            guard reached, !invalid, let candidate else { return nil }
            return candidate - Double(reference)
        }
    }

    // Polarity-normalized 10% to 90% (90% to 10% on the falling edge).
    // This measures the internal stimulus in ADC groups. It can never
    // replace the hardware reference, or establish the input bandwidth.
    private struct Transition {
        var start, finish: Crossing
        let block:Int

        init(a:Double,b:Double,block:Int) {
            let delta=b-a
            let band=max(3.0,delta/20)
            start=Crossing(level:a+0.1*delta,band:band)
            finish=Crossing(level:a+0.9*delta,band:band)
            self.block=block
        }

        mutating func add(_ sample:Double,index:Int) {
            start.add(sample,index:index,block:block)
            finish.add(sample,index:index,block:block)
        }

        var span:Double? {
            guard let lo=start.position(0),let hi=finish.position(0),
                  hi-lo>=2*Double(block) else { return nil }
            return hi-lo
        }
    }

    static let shortBlock=4
    static func shortTransition(_ x:[Int16],rising:Bool) -> Double? {
        shortLane(x,column:0,rising:rising,levelCode:0)?.transitionGroups
    }

    // Keep the divided path's integer half-step estimator. The calibrated
    // threshold uses block means and a separate sustained crossing test.
    static func shortLane(_ x:[Int16],column:Int,rising:Bool,levelCode:Double) -> Lane? {
        guard (0..<4).contains(column), x.count==2048, x.allSatisfy({ (-511...510).contains($0) }),
              levelCode.isFinite,(-512...511).contains(levelCode) else {return nil}
        let sign=rising ? 1.0 : -1.0
        func mean(_ first:Int,_ length:Int) -> Double {
            let sum=x[first..<(first+length)].reduce(0) { $0+Int($1) }
            return sign*Double(sum)/Double(length)
        }
        let a=mean(128,256),b=mean(1664,256)
        guard b-a>=64 else { return nil }
        let band=max(3,(b-a)/20)
        let target=sign*levelCode
        var level=Crossing(level:target,band:band)
        var t=Transition(a:a,b:b,block:shortBlock)
        for j in stride(from:0,to:x.count,by:shortBlock) {
            let value=mean(j,shortBlock)
            t.add(value,index:j)
            level.add(value,index:j,block:shortBlock)
        }
        // Use a threshold only if both measured plateaus clear its
        // guard band and the crossing lies in the central step interval.
        let at=level.position(1024).flatMap { d -> Double? in
            a<=target-band && b>=target+band && (-320...320).contains(d) ? d:nil
        }
        let span=t.span
        return Lane(column:column,before:sign*a,after:sign*b,
                    halfGroups:AnalogCapture.halfStep(x).map(Double.init),levelGroups:at,
                    transitionGroups:span,startGroups:span == nil ? nil:t.start.position(1024),
                    finishGroups:span == nil ? nil:t.finish.position(1024))
    }

    init?(short window:AnalogCapture.Window,trigger:FullTriggerChoice) {
        guard window.columns.count==4,window.steps.count==4 else {return nil}
        let pair=[trigger.input,trigger.input+2].compactMap {
            Self.shortLane(window.columns[$0],column:$0,rising:trigger.rising,
                           levelCode:window.scale.activeCode)
        }
        guard pair.count==2, pair.map({$0.delta})==pair.map({window.steps[$0.column]}) else {return nil}
        lanes=pair
        scale=window.scale
    }

    /// Lane order is established separately for this full-rate mode. The
    /// divided-rate short format has a different layout and never comes here.
    static func lane(_ data: Data, column: Int, reference: Int, rising: Bool,
                     levelCode: Double) -> Lane? {
        let n = data.count / 8
        guard data.count % 8 == 0, n >= 2 * plateau + width, n % width == 0,
              reference >= 0, reference < n, (0..<4).contains(column),
              levelCode.isFinite, (-512...511).contains(levelCode) else { return nil }
        return data.withUnsafeBytes { (p: UnsafeRawBufferPointer) -> Lane? in
            @inline(__always) func code(_ group: Int) -> Int {
                let value = p.loadUnaligned(fromByteOffset: 8 * group + column * 2, as: Int16.self)
                return Int(Int16(littleEndian: value) >> 6)
            }
            var left = 0, right = 0
            for j in 0..<plateau {
                left += code(j)
                right += code(n - plateau + j)
            }
            let a = Double(left) / Double(plateau)
            let b = Double(right) / Double(plateau)
            let sign = rising ? 1.0 : -1.0
            guard (b - a) * sign >= 64 else { return nil }
            let band = max(3.0, abs(b - a) / 20)
            var half = Crossing(level: sign * (a + b) / 2, band: band)
            var level = Crossing(level: sign * levelCode, band: band)
            var transition=Transition(a:sign*a,b:sign*b,block:width)
            for j in stride(from: 0, to: n, by: width) {
                var sum = 0
                for k in j..<(j + width) { sum += code(k) }
                let sample = sign * Double(sum) / Double(width)
                half.add(sample, index: j, block: width)
                level.add(sample, index: j, block: width)
                transition.add(sample,index:j)
            }
            let span=transition.span
            return Lane(column: column, before: a, after: b, halfGroups: half.position(reference),
                        levelGroups: level.position(reference), transitionGroups: span,
                        startGroups: span == nil ? nil:transition.start.position(reference),
                        finishGroups: span == nil ? nil:transition.finish.position(reference))
        }
    }

    init?(_ data: Data, source: FullAnalogSource) {
        guard source.edge.preset==source.front.preset else { return nil }
        self.init(data,table:source.table,front:source.front,trigger:source.trigger,fixture:source.source=="fixture")
    }

    init?(_ data:Data,table:CalibrationReport,front:AnalogReport,trigger:FullTriggerChoice,fixture:Bool=false) {
        let input=trigger.input, rising=trigger.rising
        guard data.count==FullAnalogRecord.groups*8, (0...1).contains(input),
              let profile=TomicProfile(table,card:table.card,registryID:table.registryID,
                                       use:.fastArchive(fixture:fixture))?.qualified(front.preset),
              let model=TomicStepScale(profile,choice:trigger,fullRate:true) else {return nil}
        let code=model.activeCode
        let pair = [2*input, 2*input+1].compactMap {
            Self.lane(data, column: $0, reference: PXIeDepthPre, rising: rising, levelCode: code)
        }
        guard pair.count == 2 else { return nil }
        lanes = pair
        scale=model
    }

    func publish(_ info: inout [String: String],divided:Bool=false) {
        scale.publish(&info,deltaCodes:(lanes[0].delta+lanes[1].delta)/2)
        info["expectedStepCodes"] = String(expectedCodes)
        info["activeThresholdCodes"] = String(activeCode)
        info["edgeAverageGroups"] = String(divided ? Self.shortBlock:Self.width)
        for lane in lanes {
            let suffix = "Column\(lane.column)"
            info["plateauBeforeCodes" + suffix] = String(lane.before)
            info["plateauAfterCodes" + suffix] = String(lane.after)
            if divided {
                info["stepCodes" + suffix] = String(lane.delta)
                if let value=lane.halfGroups { info["halfStepGroups" + suffix] = String(Int(value)) }
            } else if let value = lane.halfGroups { info["halfStepGroups" + suffix] = String(value) }
            if let value=lane.transitionGroups,let start=lane.startGroups,let end=lane.finishGroups {
                info["stepTransitionGroups"+suffix]=String(value)
                info["stepStartGroups"+suffix]=String(start)
                info["stepEndGroups"+suffix]=String(end)
            }
            if let value = lane.levelGroups { info["thresholdGroups" + suffix] = String(value) }
        }
    }
}
