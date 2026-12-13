import Foundation

/// Keep CSV payloads streaming. Indices refer to the full input page even
/// for a nonzero measurement gate. Fractional symbol positions are retained.
enum DeskRadioCSV {
    static func write(_ type: DeskOutput, analysis data: DeskPage.Analysis, frame: ScopeFrame, to url: URL) throws {
        let origin = try RFOrigin(frame)
        let center = frame.metadata.details["centerHz"].flatMap(Double.init).flatMap { $0.isFinite ? $0 : nil }
        let num = DeskCSV.number
        func rows(_ header: String, _ count: Int, _ row: (Int) -> String) throws {
            try DeskCSV.write(header: header, expected: count, to: url) { csv in
                for i in 0..<count {
                    if i.isMultiple(of: 8192) { try Task.checkCancellation() }
                    csv.append { row($0) }
                }
                return count
            }
        }
        func source(_ sample: Int) -> Int { origin.sourceFirst + sample * origin.sourceStride }
        switch type {
        case .rfTrace:
            guard let r = data.rf else { throw ScopeError(L("Calculate the spectrum first.")) }
            let held = data.rfPreview?.hold?.traces
            let header = "bin,frequency_Hz,tuned_Hz,unit,meanPower,minPower,maxPower,psd,binRMS,toneRMS,bin_dBm,tone_dBm" +
                (held == nil ? "" : ",holdFrames,holdSegments,holdMeanPower,holdMinPower,holdMaxPower,holdPSD")
            let unit = DeskCSV.quoted(r.unit)
            try rows(header, r.binCount) { i in
                let f = r.frequencyHz(i), p = r.meanPower[i], tone = p * r.enbwBins
                let first = "\(i),\(f),\(num(center.map { $0 + f })),\(unit),\(p),\(r.minPower[i]),\(r.maxPower[i])"
                let line = "\(first),\(p / r.binHz),\(sqrt(p)),\(sqrt(tone)),\(num(r.dBm(p))),\(num(r.dBm(tone)))"
                guard let held else { return line }
                let mean = held.meanPower[i]
                return line + ",\(held.frames),\(held.segments),\(mean),\(held.minPower[i]),\(held.maxPower[i]),\(mean / r.binHz)"
            }
        case .rfTrend:
            guard let r = data.rf, let t0 = frame.time(data.key.range.lowerBound) else {
                throw ScopeError(L("Calculate band power first."))
            }
            let header = "segment,first,count,sourceFirst,sourceStride,time_s,relative_s,low_Hz,high_Hz," +
                "center_Hz,unit,power,rms,dBm"
            let label = "\(r.band.lowHz),\(r.band.highHz),\(num(center)),\(DeskCSV.quoted(r.unit))"
            try rows(header, r.trend.count) { i in
                let span = r.trend.sampleRange(i)
                let first = data.key.range.lowerBound + span.lowerBound
                let t = r.trend.timeS(i), p = r.trend.power[i]
                let a = "\(i),\(first),\(span.count),\(source(first)),\(origin.sourceStride)"
                return "\(a),\(t0 + t),\(t),\(label),\(p),\(sqrt(p)),\(num(r.dBm(p)))"
            }
        case .waterfall:
            guard let r = data.rf, r.waterfall.rows > 0 else { throw ScopeError(L("Enable the waterfall first.")) }
            let grid = r.waterfall, start = data.key.range.lowerBound
            let header = "row,column,firstSegment,segments,first,count,sourceFirst,sourceStride,time_s," +
                "firstBin,bins,low_Hz,high_Hz,center_Hz,unit,maxPower,max_dBm"
            let unit = DeskCSV.quoted(r.unit)
            let t0 = frame.time(start) ?? 0
            try rows(header, grid.power.count) { i in
                let row = i / grid.columns, column = i % grid.columns
                let bins = grid.binRange(column), samples = grid.sampleRange(row), segments = grid.segmentRange(row)
                let first = start + samples.lowerBound, value = grid.power[i]
                let a = "\(row),\(column),\(segments.lowerBound),\(segments.count),\(first),\(samples.count)"
                let b = "\(source(first)),\(origin.sourceStride),\(t0 + grid.timeS(row)),\(bins.lowerBound),\(bins.count)"
                let c = "\(r.frequencyHz(bins.lowerBound)),\(r.frequencyHz(bins.upperBound - 1)),\(num(center))"
                return "\(a),\(b),\(c),\(unit),\(value),\(num(r.dBm(value)))"
            }
        case .iq:
            guard let r = data.iq else { throw ScopeError(L("Calculate I/Q first.")) }
            let header = "sample,sourceSample,time_s,unit,i,q,magnitude,phase_deg,cyclesPerSample,frequency_Hz"
            let unit = DeskCSV.quoted(r.unit)
            try rows(header, r.samplesUsed) { n in
                let p = r.point(r.firstSample + n)
                let a = "\(p.sample),\(source(p.sample)),\(num(frame.time(p.sample))),\(unit),\(p.i),\(p.q)"
                return "\(a),\(p.magnitude),\(num(p.phaseDeg)),\(num(p.cyclesPerSample)),\(num(p.frequencyHz))"
            }
        case .symbols:
            guard let r = data.vsa, r.symbolCount > 0, let t0 = frame.startS, let dt = frame.intervalS else {
                throw ScopeError(L("No VSA symbols to export in the selected range."))
            }
            let header = "index,sample,sourceSample,time_s,decision,i,q,idealI,idealQ,evm_percent," +
                "magnitudeError_percent,phaseError_deg,reliable"
            try rows(header, r.symbolCount) { i in
                let s = r.symbols[i]
                let a = "\(s.index),\(s.sample),\(origin.sourceSample(s.sample)),\(t0 + dt * s.sample),\(s.decision)"
                let b = "\(s.i),\(s.q),\(s.idealI),\(s.idealQ),\(s.evmPercent)"
                return "\(a),\(b),\(s.magnitudeErrorPercent),\(num(s.phaseErrorDeg)),\(r.reliable)"
            }
        default: throw ScopeError(L("Unknown RF export format."))
        }
    }
}
