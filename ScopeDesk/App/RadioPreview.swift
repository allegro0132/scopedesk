import CoreGraphics
import Foundation

/// Only analyzed pages from one input and one hold session contribute.
/// A refresh of the same page (e.g. comparison or gate control) never
/// adds a second copy. Rolling records may grow with partial first pages.
struct DeskRFHold: Sendable {
    private struct Input: Equatable, Sendable {
        let session: UUID
        let channel: String
        let quadrature: String?
        let source: String
        let format, origin: String
        let fields: [String?]
        let gate: DeskGate?
        let fixed: Range<Int>?
    }
    private let input: Input
    private let pageID: UUID
    let traces: RFHold
    let peakBin: Int?

    init(_ session: UUID, report: RFReport, frame: ScopeFrame, key: DeskPage.Key, prior: DeskRFHold?) throws {
        let tags = ["card", "registryID", "layout", "encoding", "source", "operation", "channel", "other",
                    "width", "cutoffHz", "acquisition", "averages", "rfDemo", "bus"]
        input = Input(session: session, channel: key.channel, quadrature: key.complexRF ? key.other : nil,
                      source: frame.source, format: frame.metadata.format, origin: frame.metadata.origin,
                      fields: tags.map { frame.metadata.details[$0] }, gate: key.rfHoldGate,
                      fixed: key.rfHoldGate == .record && key.range == 0..<frame.count ? nil : key.range)
        pageID = key.id
        if let prior, input == prior.input, prior.traces.matches(report, frame: frame) {
            var next = prior.traces
            if pageID != prior.pageID { try next.include(report, frame: frame) }
            traces = next
        } else {
            traces = try RFHold(report, frame: frame)
        }
        peakBin = traces.peakBin
    }
}

/// Indices and image are prepared on the analysis queue. Dragging a marker
/// or changing the visible frequency span never reruns the FFT.
struct RFPreview {
    let mean, high, low, powerTrend: PeakIndex
    let hold: DeskRFHold?
    let heldMean: PeakIndex?
    let image: CGImage?
    let peak: Double
    static let depth = 90.0

    init(_ report: RFReport, hold: DeskRFHold? = nil) {
        self.hold = hold
        heldMean = hold.map { PeakIndex($0.traces.meanPower) }
        mean = PeakIndex(report.meanPower)
        high = PeakIndex(hold?.traces.maxPower ?? report.maxPower)
        low = PeakIndex(hold?.traces.minPower ?? report.minPower)
        powerTrend = PeakIndex(report.trend.power)
        let grid = report.waterfall
        peak = grid.power.max() ?? 0
        guard grid.rows > 0, grid.columns > 0 else { image = nil; return }
        let ramp = [(6, 14, 27), (15, 38, 82), (25, 90, 159), (0, 176, 190),
                    (106, 228, 159), (255, 217, 92), (255, 114, 59), (255, 245, 201)]
        var palette = [UInt8]()
        for index in 0...255 {
            let t = Double(index) * Double(ramp.count - 1) / 255
            let k = min(ramp.count - 2, Int(t))
            let a = ramp[k], b = ramp[k + 1]
            func blend(_ x: Int, _ y: Int) -> UInt8 {
                UInt8(Double(x) + Double(y - x) * (t - Double(k)))
            }
            palette.append(contentsOf: [blend(a.0, b.0), blend(a.1, b.1), blend(a.2, b.2), 255])
        }
        var rgba = [UInt8](repeating: 0, count: grid.power.count * 4)
        let reference = peak > 0 ? 10 * log10(peak) : 0
        for (i, power) in grid.power.enumerated() {
            let db = power > 0 ? 10 * log10(power) - reference : -Self.depth
            let j = 4 * Int(min(255, max(0, (1 + db / Self.depth) * 255)))
            for c in 0...3 { rgba[i * 4 + c] = palette[j + c] }
        }
        guard let data = CGDataProvider(data: Data(rgba) as CFData) else { image = nil; return }
        image = CGImage(width: grid.columns, height: grid.rows, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: grid.columns * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                        provider: data, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}

/// Store each temporal column's extrema with their original indices. An
/// invalid phase marks a break, including when it falls inside a wide column.
struct VectorTrace {
    struct Bucket {
        var low = Double.infinity, high = -Double.infinity
        var first = -1, last = -1, lowAt = -1, highAt = -1
        var gap = false
    }
    let count: Int
    private(set) var buckets: [Bucket]
    private(set) var minimum: Double?
    private(set) var maximum: Double?
    private(set) var peakIndex: Int?
    private var peak = -1.0

    init(count: Int) {
        self.count = count
        buckets = Array(repeating: .init(), count: min(count, 1536))
    }

    mutating func append(_ value: Double?, at index: Int) {
        let column = index * buckets.count / count
        guard let value, value.isFinite else { buckets[column].gap = true; return }
        if buckets[column].first < 0 { buckets[column].first = index }
        buckets[column].last = index
        if value < buckets[column].low {
            buckets[column].low = value
            buckets[column].lowAt = index
            minimum = min(value, minimum ?? value)
        }
        if value > buckets[column].high {
            buckets[column].high = value
            buckets[column].highAt = index
            maximum = max(value, maximum ?? value)
        }
        if abs(value) > peak { peak = abs(value); peakIndex = index }
    }
}

struct VectorPreview {
    static let side = 512
    let span: Double
    let density: CGImage?
    let first, second, third: VectorTrace
    private let hits: [Int32]

    init(iq: IQReport) throws {
        try self.init(count: iq.samplesUsed, extent: iq.envelopePeak) { index in
            let point = iq.point(iq.firstSample + index)
            return (point.i, point.q, point.magnitude, point.frequencyHz ?? point.cyclesPerSample, point.phaseDeg)
        }
    }

    init(vsa: VSAReport) throws {
        let book = vsa.settings.modulation.constellation
        let limit = book.reduce(1.0) { max($0, abs($1.i), abs($1.q)) }
        let measured = vsa.symbols.reduce(limit) { max($0, abs($1.i), abs($1.q)) }
        try self.init(count: vsa.symbolCount, extent: measured) { index in
            let s = vsa.symbols[index]
            return (s.i, s.q, s.evmPercent, s.magnitudeErrorPercent, s.phaseErrorDeg)
        }
    }

    init(errors vsa: VSAReport) throws {
        let factor = 100 / (vsa.referenceRMS ?? 1)
        try self.init(count: vsa.symbolCount, extent: vsa.evmPeakPercent ?? 0) { index in
            let s = vsa.symbols[index]
            return ((s.i - s.idealI) * factor, (s.q - s.idealQ) * factor, s.evmPercent,
                    s.magnitudeErrorPercent, s.phaseErrorDeg)
        }
    }

    private init(count: Int, extent: Double,
                 point: (Int) -> (Double, Double, Double, Double?, Double?)) throws {
        let side = Self.side
        span = extent > 0 && extent.isFinite ? min(Double.greatestFiniteMagnitude, extent * 1.12) : 1
        var grid = [UInt32](repeating: 0, count: side * side)
        var map = [Int32](repeating: -1, count: grid.count)
        var high: UInt32 = 0
        var a = VectorTrace(count: count), b = a, c = a
        for index in 0..<count {
            if index.isMultiple(of: 65_536) { try Task.checkCancellation() }
            let (i, q, v1, v2, v3) = point(index)
            let x = min(side - 1, max(0, Int((0.5 + 0.5 * min(1, max(-1, i / span))) * Double(side))))
            let y = min(side - 1, max(0, Int((0.5 + 0.5 * min(1, max(-1, q / span))) * Double(side))))
            let k = y * side + x
            grid[k] += 1
            high = max(high, grid[k])
            if map[k] < 0 { map[k] = Int32(index) }
            a.append(v1, at: index)
            b.append(v2, at: index)
            c.append(v3, at: index)
        }
        first = a; second = b; third = c
        // A single density cell can shrink below one display pixel. Give
        // sparse samples a small halo without changing hit tests or counts.
        var display = grid
        for cell in grid.indices where grid[cell] > 0 {
            let x = cell % side, y = cell / side
            guard x > 0, y > 0, x < side - 1, y < side - 1 else { continue }
            let value = grid[cell]
            for delta in [-side - 1, -side, 1 - side, -1, 1, side - 1, side, side + 1] {
                display[cell + delta] = max(display[cell + delta], value)
            }
        }
        density = DeskPage.bitmap(display, width: side, height: side, peak: high)
        hits = map
    }

    /// The first sample in the nearest occupied cell. Resolve clicks locally
    /// even on two million samples, without searching the record in a gesture.
    func nearest(i: Double, q: Double, radius: Int = 16) -> Int? {
        guard i.isFinite, q.isFinite, abs(i) <= span, abs(q) <= span else { return nil }
        let n = Self.side
        let x = Int((0.5 + 0.5 * i / span) * Double(n))
        let y = Int((0.5 + 0.5 * q / span) * Double(n))
        let r = min(n, max(1, radius))
        var best = r * r + 1, result: Int?
        for row in max(0, y - r)...min(n - 1, y + r) {
            for column in max(0, x - r)...min(n - 1, x + r) {
                let hit = hits[row * n + column]
                if hit < 0 { continue }
                let d = (column - x) * (column - x) + (row - y) * (row - y)
                if d < best { best = d; result = Int(hit) }
            }
        }
        return result
    }
}
