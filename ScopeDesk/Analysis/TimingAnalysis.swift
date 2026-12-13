import Foundation

/// Time interval error against the exact clock used by the eye. first/count
/// bracket the real crossing in the input, never a synthetic reference edge.
struct TimingEvent: Codable, Equatable, Sendable {
    let index: Int
    let first: Int
    let count: Int
    let rising: Bool
    let crossingSample, referenceSample: Double
    let tieUI, tieSamples: Double
    let tieS: Double?

    static func errorUI(_ edge: Double, origin: Double, width: Double) -> Double {
        let phase = (edge - origin) / width
        return phase - phase.rounded()
    }
}

struct TimingBin: Encodable, Sendable {
    let first, count: Int
    let tieUI: SignalStatistic
    let worst: TimingEvent
}

struct TimingRequest {
    var bins = 0
    var offset = 0
    var limit = 0
    var consumer: ((TimingEvent) -> Void)?
}

/// The optional view and callback are independent. Retain only aggregate
/// moments, one representative per occupied bin and the requested event page.
struct TimingAnalysis: Encodable, Sendable {
    let total, offset: Int
    let next: Int?
    let risingUI, fallingUI: SignalStatistic
    let worst: TimingEvent
    let trend: [TimingBin]
    let events: [TimingEvent]

    init(edges: [Double], firstRising: Bool, range: Range<Int>, eye: EyeReport, request: TimingRequest) throws {
        guard (0...2048).contains(request.bins), (0...Waveform.maxSamples).contains(request.offset),
              (0...128).contains(request.limit), range.count >= 2 else {
            throw ScopeError(L("Invalid TIE trend bins or crossing page."))
        }
        let n = min(request.bins, range.count)
        var stats = [SignalMoments](repeating: .init(), count: n)
        var peaks = [TimingEvent?](repeating: nil, count: n)
        var up = SignalMoments(), down = SignalMoments()
        var largest: TimingEvent?
        var page = [TimingEvent]()
        for (index, edge) in edges.enumerated() {
            let tie = TimingEvent.errorUI(edge, origin: eye.crossingSample, width: eye.uiSamples)
            let rising = index.isMultiple(of: 2) == firstRising
            if rising { up.add(tie) } else { down.add(tie) }
            let first = min(range.upperBound - 2, max(range.lowerBound, Int(ceil(edge)) - 1))
            let samples = tie * eye.uiSamples
            let item = TimingEvent(index: index, first: first, count: 2, rising: rising,
                                   crossingSample: edge, referenceSample: edge - samples,
                                   tieUI: tie, tieSamples: samples, tieS: eye.uiS.map { tie * $0 })
            if abs(tie) > abs(largest?.tieUI ?? 0) || largest == nil { largest = item }
            if n > 0 {
                let k = (first - range.lowerBound) * n / range.count
                stats[k].add(tie)
                if abs(tie) > abs(peaks[k]?.tieUI ?? 0) || peaks[k] == nil { peaks[k] = item }
            }
            if index >= request.offset && page.count < request.limit { page.append(item) }
            request.consumer?(item)
        }
        guard let largest, let rising = up.summary(), let falling = down.summary() else {
            throw ScopeError(L("Too few crossings to compare timing errors on rising and falling edges."))
        }
        total = edges.count
        offset = request.offset
        next = request.limit > 0 && request.offset + page.count < edges.count ? request.offset + page.count : nil
        worst = largest
        risingUI = rising
        fallingUI = falling
        events = page
        trend = (0..<n).compactMap { k in
            guard let value = stats[k].summary(), let peak = peaks[k] else { return nil }
            let first = (k * range.count + n - 1) / n
            let end = ((k + 1) * range.count + n - 1) / n
            return TimingBin(first: range.lowerBound + first, count: end - first, tieUI: value, worst: peak)
        }
    }
}
