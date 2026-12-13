import Foundation

enum ScopeCaptureMode: String, CaseIterable, Sendable {
    case sample, peak, average, roll
}

struct ScopeCaptureSettings: Equatable, Sendable {
    var mode = ScopeCaptureMode.sample
    var peakWidth = 16
    var averages = 8
    var rollDepth = 32_768

    func validate() throws {
        switch mode {
        case .peak:
            guard (2...Waveform.maxSamples).contains(peakWidth) else { throw ScopeError(L("The peak detection window must span 2 to 2,000,000 samples.")) }
        case .average:
            guard (2...256).contains(averages) else { throw ScopeError(L("Averaging requires 2 to 256 acquisitions.")) }
        case .roll:
            guard (16...Waveform.maxSamples).contains(rollDepth) else { throw ScopeError(L("The rolling window must span 16 to 2,000,000 samples.")) }
        case .sample: break
        }
    }
}

extension ScopeFrame {
    /// Frequency settings are independent of capture position. Averages may
    /// align different records by page index, while Roll must also check
    /// continuity of the source, parent coordinates and absolute clock.
    struct RadioProfile: Equatable, Sendable {
        let centerHz: Double?
        let format: String?
        let sourceStride, delay, inputStride: Int?
        let settings: [String?]

        init?(_ frame: ScopeFrame, mapping: DDCMapping?) {
            let values = frame.metadata.details
            centerHz = values["centerHz"].flatMap(Double.init)
            guard values["centerHz"] == nil || centerHz?.isFinite == true else { return nil }
            let sigmf = frame.metadata.format == "sigmf" || values["datatype"] != nil
            format = sigmf || mapping != nil ? frame.metadata.format : nil
            sourceStride = mapping?.sourceStride
            delay = mapping?.sourceDelaySamples
            inputStride = mapping?.inputStride
            var keys = sigmf ? ["datatype"] : []
            if mapping != nil {
                keys += ["inputFormat", "inputChannel", "inputType", "quadrature", "loHz", "phaseDegrees",
                         "totalPhaseDegrees", "phaseReference", "bandwidthHz", "stopbandHz", "filterTaps",
                         "filter", "mixerGain", "ddcProjection"]
            }
            if format == "math" { keys += ["operation", "channel", "other", "width", "cutoffHz"] }
            settings = keys.map { values[$0] }
        }
    }

    fileprivate func matchesRadio(of other: ScopeFrame, mapping: DDCMapping?, incoming: DDCMapping?) -> Bool {
        guard let profile = RadioProfile(self, mapping: mapping) else { return false }
        return profile == RadioProfile(other, mapping: incoming)
    }

    func sameStream(as other: ScopeFrame) -> Bool {
        source == other.source && metadata.format == other.metadata.format &&
        metadata.origin == other.metadata.origin && metadata.record == other.metadata.record &&
        ["registryID", "card", "source", "layout", "encoding", "bus", "operation",
         "dmaRecord", "slotStartBytes", "slotOffsetBytes", "testEncoding", "bytes"].allSatisfy {
            metadata.details[$0] == other.metadata.details[$0]
        }
    }

    var peakWidth: Int? {
        guard metadata.details["acquisition"] == "peak", let width = Int(metadata.details["peakWidth"] ?? ""),
              (2...Waveform.maxSamples).contains(width) else { return nil }
        return width
    }

    func peakDetected(width: Int) throws -> ScopeFrame {
        guard (2...Waveform.maxSamples).contains(width) else { throw ScopeError(L("Invalid peak detection window.")) }
        var info = metadata
        info.details["acquisition"] = "peak"
        info.details["peakWidth"] = String(width)
        return try ScopeFrame(channels: channels, values: values, unit: unit, startS: startS, intervalS: intervalS,
                              source: source, first: first, metadata: info)
    }
}

extension PeakIndex {
    /// Fixed sample-count buckets with a possibly shorter final group. Keep
    /// both extrema at their actual indices so brief glitches survive a zoom.
    func peakWindows(_ range: Range<Int>, width: Int, limit: Int) throws -> [Pair] {
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= samples.count,
              (2...Waveform.maxSamples).contains(width), (1...Waveform.maxSamples).contains(limit) else {
            throw ScopeError(L("Invalid peak detection range, window size, or page settings."))
        }
        return stride(from: range.lowerBound, to: range.upperBound, by: width).lazy.prefix(limit).map {
            extrema($0..<min(range.upperBound, $0 + width))
        }
    }
}

/// Average corresponding points, never adjacent samples in one trace. The
/// first input supplies the axis. Do not retain all constituent frames.
struct ScopeAverage: Sendable {
    private var template: ScopeFrame?
    private var means = [String: [Double]]()
    private(set) var count = 0
    private var lastFirst = 0
    private var lastRecord = 0

    mutating func include(_ frame: ScopeFrame, requireSameStream: Bool = false) throws {
        guard count < 256 else { throw ScopeError(L("Up to 256 frames can be averaged at a time.")) }
        let incoming = try frame.ddcMapping()
        if let initial = template {
            guard !requireSameStream || initial.sameStream(as: frame) else {
                throw ScopeError(L("Averaging stopped because the waveform source changed while following the file."))
            }
            guard initial.channels == frame.channels, initial.count == frame.count,
                  initial.matchesGrid(of: frame) else {
                throw ScopeError(L("Averaging requires frames with the same length, channels, units, and sample interval."))
            }
            guard initial.matchesRadio(of: frame, mapping: try initial.ddcMapping(), incoming: incoming) else {
                throw ScopeError(L("Averaging requires matching center frequencies, SigMF data formats, and DDC settings."))
            }
            let divisor = Double(count + 1)
            for name in frame.channels {
                guard var column = means.removeValue(forKey: name), let values = frame.values[name] else {
                    throw ScopeError(L("A channel is missing from the frames being averaged."))
                }
                for i in values.indices { column[i] += (values[i] - column[i]) / divisor }
                means[name] = column
            }
        } else {
            template = frame
            means = frame.values
        }
        count += 1
        lastFirst = frame.first
        lastRecord = frame.metadata.record
    }

    func result() throws -> ScopeFrame {
        guard count >= 2, let initial = template else { throw ScopeError(L("Averaging requires at least two frames.")) }
        var info = initial.metadata
        info.details["acquisition"] = "average"
        info.details["averages"] = String(count)
        info.details["alignment"] = "pageIndex"
        info.details["lastRecord"] = String(lastRecord)
        info.details["lastSourceFirst"] = String(lastFirst)
        info.details["peakWidth"] = nil
        return try ScopeFrame(channels: initial.channels, values: means, unit: initial.unit,
                              startS: initial.startS, intervalS: initial.intervalS,
                              source: initial.source, first: initial.first, metadata: info)
    }
}

/// A sliding, full-resolution record. Only join adjacent pages. Never fill
/// gaps, append repeated observations, or bridge unrelated record segments.
struct ScopeRoll: Sendable {
    private var tail: ScopeFrame?
    private(set) var resets = 0
    let capacity: Int

    init(capacity: Int) throws {
        guard (16...Waveform.maxSamples).contains(capacity) else { throw ScopeError(L("The rolling window must span 16 to 2,000,000 samples.")) }
        self.capacity = capacity
    }

    private func continues(_ next: ScopeFrame, after previous: ScopeFrame,
                           mapping: ScopeFrame.DDCMapping?) throws -> Bool {
        guard previous.matchesGrid(of: next), previous.channels == next.channels,
              previous.sameStream(as: next) else { return false }
        let old = try previous.ddcMapping()
        guard previous.matchesRadio(of: next, mapping: old, incoming: mapping) else { return false }
        if let old, let mapping,
           old.inputSourceFirst - old.inputFirst != mapping.inputSourceFirst - mapping.inputFirst { return false }
        let a = previous.metadata.details, b = next.metadata.details
        if next.metadata.format == "math" {
            guard ["channel", "other", "otherSource", "otherRecord", "width", "cutoffHz"].allSatisfy({
                a[$0] == b[$0]
            }) else { return false }
        }
        if next.metadata.format == "sigmf" {
            guard ["captureFirst", "datasetOffset"].allSatisfy({ a[$0] == b[$0] }) else { return false }
        }
        let contiguous = previous.first + previous.count == next.first
        if let dt = next.intervalS, let now = next.startS {
            var info = previous.metadata
            guard let expected = previous.shiftedStart(previous.count, into: &info) else { return false }
            let residual = (next.metadata.startCorrection?.residualS ?? 0) - (info.startCorrection?.residualS ?? 0)
            let error = (now - expected) + residual
            if mapping != nil || next.metadata.format == "sigmf" || b["inputFormat"] == "sigmf" {
                // At a large epoch two independently rounded high parts can
                // differ by nearly a whole sample even for adjacent pages.
                return contiguous && dt == previous.intervalS && abs(error) <= dt * 1e-6
            }
            // An atomically replaced time-column CSV starts its row count at
            // zero even when its time axis continues the preceding window.
            let numbered = contiguous || (next.first == 0 && next.metadata.format == "csv")
            let tolerance = min(dt / 4, max(dt * 1e-6, 4 * max(now.ulp, expected.ulp)))
            return numbered && abs(error) <= tolerance
        }
        return contiguous
    }

    mutating func append(_ next: ScopeFrame) throws -> ScopeFrame {
        let take = min(next.count, capacity)
        let incoming = try next.ddcMapping(in: (next.count - take)..<next.count)
        var previous = tail
        if let old = previous, try !continues(next, after: old, mapping: incoming) { previous = nil; resets += 1 }
        let keep = min(previous?.count ?? 0, capacity - take)
        let end: Int
        if let old = previous {
            let last = old.first + old.count
            guard last <= Int.max - next.count else { throw ScopeError(L("The rolling sample index exceeds the supported range.")) }
            end = last + next.count
        } else { end = next.first + next.count }
        let start = end - take - keep
        var values = [String: [Double]]()
        for name in next.channels {
            guard let column = next.values[name] else { throw ScopeError(L("A channel is missing from the rolling capture.")) }
            if let last = previous?.values[name], keep > 0 {
                var buffer = [Double]()
                buffer.reserveCapacity(keep + take)
                buffer.append(contentsOf: last.suffix(keep))
                buffer.append(contentsOf: column.suffix(take))
                values[name] = buffer
            } else { values[name] = take == next.count ? column : Array(column.suffix(take)) }
        }
        var info = next.metadata
        info.totalSamples = max(info.totalSamples, end)
        info.details["acquisition"] = "roll"
        info.details["rollDepth"] = String(capacity)
        info.details["rollResets"] = String(resets)
        info.details["latestSourceFirst"] = String(next.first)
        info.details["peakWidth"] = nil
        var dt = next.intervalS
        let t: Double?
        if keep > 0, let old = previous {
            t = old.shiftedStart(old.count - keep, into: &info)
            if let incoming, let first = try old.ddcMapping(in: (old.count - keep)..<old.count) {
                // The left trim belongs to the oldest retained center and
                // the right trim to the newest one. Do not add overlapping
                // filter support twice at an interior page boundary.
                first.store(in: &info)
                info.details["trimLeft"] = old.metadata.details["trimLeft"]
                info.details["rangeCount"] = String(incoming.rangeFirst + incoming.rangeCount - first.rangeFirst)
            }
            if next.metadata.format == "csv", let origin = t, let last = next.startS, let interval = next.intervalS {
                dt = (last + Double(next.count - 1) * interval - origin) / Double(keep + take - 1)
            }
        } else {
            t = next.shiftedStart(next.count - take, into: &info)
            incoming?.store(in: &info)
        }
        let record = try ScopeFrame(channels: next.channels, values: values, unit: next.unit, startS: t,
                                    intervalS: dt, source: next.source, first: start, metadata: info)
        tail = record
        return record
    }
}

/// Compute a stable primary-channel horizontal view and trigger level. DSP
/// returns periods in points for untimed frames, never fabricate a clock.
struct ScopeAutoScale {
    let range: Range<Int>
    let level: Double
    let hysteresis: Double

    init(index: PeakIndex, metrics: TraceMetrics, intervalS: Double?, bounds: Range<Int>) {
        let pair = index.extrema(bounds)
        let low = index.samples[pair.low], high = index.samples[pair.high]
        level = low * 0.5 + high * 0.5
        hysteresis = (high - low) * 0.02
        let measured = (metrics.periodS ?? 0) / (intervalS ?? 1)
        let unstable = (metrics.jitterRmsS ?? 0) > (metrics.periodS ?? 0) * 0.15
        let period = unstable || bounds.count != index.samples.count
            ? Self.stablePeriod(index.samples, bounds, low: low, high: high) ?? 0
            : measured
        guard period.isFinite, period >= 3, 3 * period < Double(bounds.count) else {
            range = bounds
            return
        }
        let n = Int(ceil(3 * period))
        let center = bounds.lowerBound + bounds.count / 2
        let radius = Int(ceil(period))
        let lo = max(bounds.lowerBound + 1, center - radius)
        let hi = min(bounds.upperBound, center + radius + 1)
        let threshold = level
        let crossing = (lo..<hi).first { index.samples[$0 - 1] < threshold && index.samples[$0] >= threshold }
        // A burst can be entirely off-center. Keep the rarer excursion
        // inside the view instead of centering on a long idle section.
        let anchor = crossing ?? (metrics.mean < level ? pair.high : pair.low)
        let start = min(bounds.upperBound - n, max(bounds.lowerBound, anchor - n / 2))
        range = start..<(start + n)
    }

    /// Wide hysteresis for *view selection* when the normal 45/55% timing
    /// measurement reports high jitter. Random crossings should not zoom a
    /// long noisy trace down to a few samples.
    private static func stablePeriod(_ x: [Double], _ range: Range<Int>, low: Double, high: Double) -> Double? {
        guard high > low else { return nil }
        let arm = low + (high - low) * 0.3, accept = low + (high - low) * 0.7
        var armed = false, last: Int?
        var n = 0.0, mean = 0.0, deviation = 0.0
        for i in range {
            if x[i] <= arm { armed = true }
            if armed, x[i] >= accept {
                if let last {
                    n += 1
                    let delta = Double(i - last) - mean
                    mean += delta / n
                    deviation += delta * (Double(i - last) - mean)
                }
                last = i
                armed = false
            }
        }
        return n >= 2 && deviation <= n * pow(mean * 0.15, 2) ? mean : nil
    }
}
