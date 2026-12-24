import Foundation

enum RFDisplay: String, CaseIterable {
    case both = "Both", trace = "Spectrum", waterfall = "Waterfall", zero = "Zero span"
}
enum RFScale: String, CaseIterable {
    case tone = "Tone", bin = "Bin", psd = "Density"
}
enum RFMarker: String, CaseIterable { case a = "A", b = "B" }
enum IQTrace: String, CaseIterable { case envelope = "Envelope", frequency = "Instantaneous frequency", phase = "Phase" }
enum VSATrace: String, CaseIterable { case evm = "EVM", magnitude = "Magnitude error", phase = "Phase error" }

/// Work in relative frequency so a narrow span remains well defined for
/// SigMF captures with a large center. Only the rendered labels are tuned.
struct RFViewport {
    let bounds: ClosedRange<Double>
    let center, span: Double
    private let step: Double

    init(_ report: RFReport, zoom: ClosedRange<Double>?) {
        let band = report.minHz...(report.sampleRateHz / 2)
        bounds = band
        step = report.binHz
        let visible: ClosedRange<Double>
        if let zoom, zoom.overlaps(band),
           report.nearestBin(zoom.upperBound) > report.nearestBin(zoom.lowerBound) {
            visible = zoom.clamped(to: band)
        } else {
            visible = band
        }
        span = visible.upperBound - visible.lowerBound
        center = visible.lowerBound + span / 2
    }

    /// Editing center keeps the current span where possible. Editing span
    /// can move the center at the edges. Reserve two distinct plotted bins.
    func changed(center newCenter: Double? = nil, span newSpan: Double? = nil) -> ClosedRange<Double>? {
        let requested = newCenter ?? center, width = newSpan ?? span
        let lo = bounds.lowerBound, hi = bounds.upperBound
        guard requested.isFinite, width.isFinite, width > 0 else { return nil }
        let hz = min(hi - step, max(lo + step, requested))
        var half = min((hi - lo) * 0.5, max(step, width * 0.5))
        if newCenter != nil { half = min(half, hz - lo, hi - hz) }
        guard half < (hi - lo) * 0.5 else { return nil }
        let c = max(lo + half, min(hi - half, hz))
        return max(lo, c - half)...min(hi, c + half)
    }
}

/// Major tick locations for a linear frequency or time axis. Generate
/// each by index rather than repeated addition to avoid accumulated drift.
struct RadioTick {
    let fraction, value: Double
    let digits: Int

    static func ticks(start: Double, span: Double, width: Double) -> [Self] {
        guard span > 0, start.isFinite, span.isFinite, width.isFinite else { return [] }
        let magnitude = max(abs(start), abs(start + span)) / span
        let digits = magnitude > 1e10 ? 15 : magnitude > 1e5 ? 12 : magnitude > 10 ? 9 : 6
        let slots = min(16, max(2, (width / Double(48 + 6 * digits)).rounded(.down)))
        let raw = span / slots
        let decade = pow(10, floor(log10(raw)))
        let step = ([1.0, 2, 2.5, 5, 10].first { $0 * decade >= raw * (1 - 1e-12) } ?? 10) * decade
        guard step.isNormal, (start / step).isFinite else { return [] }
        let initial = floor(start / step)
        var ticks = [RadioTick]()
        for k in 0...(Int(slots) + 2) {
            let value = (initial + Double(k)) * step
            let position = (value - start) / span
            guard position >= -1e-9, position <= 1 + 1e-9, ticks.last?.value != value else { continue }
            ticks.append(.init(fraction: min(1, max(0, position)), value: value, digits: digits))
        }
        return ticks
    }
}

extension VSAModulation {
    var title: String { RFDemo(rawValue: rawValue)?.title ?? rawValue.uppercased() }
}

extension RFReport {
    var levelUnit: String {
        if settings.impedanceOhms != nil { return "dBm" }
        if unit == "V" { return "dBV" }
        if unit == "FS" { return "dBFS" }
        return "dB re " + amplitudeReference(unit)
    }

    /// Reference is 1 mW into an explicit load, 1 V RMS, a full-scale
    /// sinusoid for FS, or one RMS unit for arbitrary sample codes.
    func level(_ power: Double, scale: RFScale = .bin) -> Double? {
        guard power.isFinite, power > 0 else { return nil }
        let base = dBm(power) ?? (10 * log10(power) + (unit == "FS" ? 10 * log10(2.0) : 0))
        switch scale {
        case .tone: return base + 10 * log10(enbwBins)
        case .psd: return base - 10 * log10(binHz)
        case .bin: return base
        }
    }
}

/// Settings included in DeskPage.Key define the numeric result. Display
/// choices and selection state are intentionally independent of that key.
struct DeskRadio {
    var rf = RFSettings() {
        didSet {
            if oldValue != rf {
                trendZoom = nil
                trendIndex = nil
                waterfallRow = nil
                if rf.waterfallRows == 0 && display != .zero { display = .trace }
            }
        }
    }
    var complex = false
    var iq = IQSettings()
    var vsa = VSASettings()
    var ddc = DDCSettings()

    var display = RFDisplay.both
    var scale = RFScale.tone
    var showMax = true, showMin = false
    var holdID: UUID?
    var showHeldMean = false
    var tuned = false
    var referenceDB: Double?
    var spanDB = 100.0
    var zoom: ClosedRange<Double>?
    var editAxis = false
    var marker = RFMarker.a
    var markerA, markerB: Double?
    var waterfallRow: Int?
    var trendIndex: Int?
    var trendZoom: Range<Int>?
    var trendLinear = false
    var iqTrace = IQTrace.frequency
    var vsaTrace = VSATrace.evm
    var showCCDF = false
    var iqIndex, symbolIndex: Int?
    var showTrajectory = false
    var errorPlane = false

    mutating func setHold(_ active: Bool) {
        holdID = active ? UUID() : nil
        if active { showMax = true }
    }

    mutating func switchDisplay(_ next: RFDisplay) {
        if rf.waterfallRows == 0 && (next == .both || next == .waterfall) {
            rf.waterfallRows = RFSettings().waterfallRows
        }
        display = next
    }

    func view(for plot: DeskPlot) -> AnalysisHint.RadioView? {
        switch plot {
        case .rf:
            switch display {
            case .both: return nil
            case .trace: return .trace
            case .waterfall: return .waterfall
            case .zero: return trendLinear ? .zeroSpanRMS : .zeroSpan
            }
        case .iq:
            switch iqTrace {
            case .envelope: return .envelope
            case .frequency: return .frequency
            case .phase: return .phase
            }
        case .vsa: return errorPlane ? .errorVector : nil
        default: return nil
        }
    }

    mutating func resetBand() {
        zoom = nil
        markerA = nil
        markerB = nil
        waterfallRow = nil
        rf.lowHz = nil
        rf.highHz = nil
        rf.channelCenterHz = nil
        rf.channelWidthHz = nil
        rf.channelSpacingHz = nil
    }

    mutating func setComplex(_ value: Bool, rate: Double?) {
        guard complex != value else { return }
        complex = value
        resetBand()
        ddc = DDCSettings(centerHz: value ? 0 : (rate ?? 0) / 4, decimation: value ? 1 : 4)
    }

    func range(_ report: RFReport) -> Range<Int> {
        if let zoom {
            let start = report.nearestBin(zoom.lowerBound), end = report.nearestBin(zoom.upperBound)
            if end > start { return start..<(end + 1) }
        }
        return 0..<report.binCount
    }

    func segment(_ trend: RFTrend) -> Int {
        min(trend.count - 1, max(0, trendIndex ?? trend.highIndex))
    }

    func segments(_ trend: RFTrend) -> Range<Int> {
        if let r = trendZoom, r.count > 1, r.lowerBound >= 0, r.upperBound <= trend.count { return r }
        return 0..<trend.count
    }

    mutating func selectSegment(_ index: Int, in trend: RFTrend) {
        trendIndex = min(max(0, index), trend.count - 1)
        if !segments(trend).contains(index) { trendZoom = nil }
    }

    func bin(_ m: RFMarker, _ report: RFReport) -> Int? {
        let hz = m == .a ? markerA : markerB
        if let hz { return report.nearestBin(hz) }
        if m == .a { return report.peak?.bin }
        return report.peaks.dropFirst().first?.bin
    }

    mutating func mark(_ bin: Int, _ report: RFReport) {
        guard report.meanPower.indices.contains(bin) else { return }
        if marker == .a { markerA = report.frequencyHz(bin) }
        else { markerB = report.frequencyHz(bin) }
    }

    func selection(_ report: RFReport) -> ClosedRange<Double>? {
        guard let x = bin(.a, report), let y = bin(.b, report), x != y else { return nil }
        return report.frequencyHz(min(x, y))...report.frequencyHz(max(x, y))
    }

    func levelUnit(_ report: RFReport) -> String {
        report.levelUnit + (scale == .psd ? "/Hz" : "")
    }

    func index(_ data: DeskPage.Analysis) -> Int? {
        if let iq = data.iq { return min(max(0, iqIndex ?? (iq.peakSample - iq.firstSample)), iq.samplesUsed - 1) }
        if let vsa = data.vsa, vsa.symbolCount > 0 {
            return min(max(0, symbolIndex ?? data.vectors?.first.peakIndex ?? 0), vsa.symbolCount - 1)
        }
        return nil
    }

    func trace(_ preview: VectorPreview, vsa: Bool) -> VectorTrace {
        if vsa {
            switch vsaTrace {
            case .evm: return preview.first
            case .magnitude: return preview.second
            case .phase: return preview.third
            }
        }
        switch iqTrace {
        case .envelope: return preview.first
        case .frequency: return preview.second
        case .phase: return preview.third
        }
    }
}

extension DeskModel {
    var centerHz: Double? {
        guard let f = frame.metadata.details["centerHz"].flatMap(Double.init), f.isFinite else { return nil }
        return f
    }
    var radioCenter: Double { radio.tuned ? centerHz ?? 0 : 0 }
    var usesQuadrature: Bool { plot == .iq || plot == .vsa || radio.complex }
    var radioPair: Bool {
        primary != secondary && frame.channels.contains(primary) && frame.channels.contains(secondary)
    }
    var ddcPreview: Result<DDCPlan, Error> {
        Result {
            guard frame.channels.contains(primary), !usesQuadrature || radioPair else {
                throw ScopeError(L("DDC requires a source channel. Choose distinct I and Q channels for complex input."))
            }
            return try DDCPlan(frame: frame, range: gateRange, channel: primary,
                               quadrature: usesQuadrature ? secondary : nil, settings: radio.ddc)
        }
    }
    var selectedVectorSample: Double? {
        guard let data = current, let index = radio.index(data) else { return nil }
        if let iq = data.iq { return Double(iq.firstSample + index) }
        return data.vsa?.symbols[index].sample
    }

    func showRadioDemo(_ demo: RFDemo) {
        guard !locked else { return }
        var setup = DeskRequest()
        setup.demoRadio = demo
        setup.simulation.samples = demo.length
        setup.simulation.rateHz = demo.rate
        loadExample(setup, view: demo.real ? .rf : demo == .iq ? .iq : .vsa, panel: 2)
    }

    func prepareRadio(previous: ScopeFrame, reset: Bool) {
        let fields = frame.metadata.details
        let demo = frame.metadata.format == "rfDemo" && frame.metadata.origin == "simulation"
            ? fields["rfDemo"].flatMap(RFDemo.init(rawValue:)) : nil
        guard reset || previous.channels != frame.channels || previous.intervalS != frame.intervalS
                || previous.unit != frame.unit || previous.metadata.details["rfDemo"] != fields["rfDemo"] else { return }
        let named = frame.channels.contains("I") && frame.channels.contains("Q")
        if named { primary = "I"; secondary = "Q"; hidden.subtract(["I", "Q"]) }
        var state = DeskRadio()
        let rate = frame.intervalS.map { 1 / $0 }
        state.complex = named
        state.ddc = demo?.ddcSettings ?? DDCSettings(centerHz: named ? 0 : (rate ?? 0) / 4, decimation: named ? 1 : 4)
        state.vsa = demo?.vsaSettings ?? parentVSA ?? VSASettings(symbolRateHz: (rate ?? 1e6) / 10)
        state.rf = demo?.rfSettings ?? .init()
        if frame.unit != "V" { state.rf.impedanceOhms = nil }
        if frame.unit == "FS" { state.rf.fullScale = 1 }
        state.tuned = centerHz != nil
        state.iqTrace = demo == .iq ? .envelope : .frequency
        radio = state
    }

    /// Only a complete, explicitly opened snapshot may select a workspace.
    /// Continuous acquisition, paging and history preserve the user's choices.
    func restoreRadioHint() {
        guard let hint = AnalysisHint.read(frame), let pair = try? hint.radioInputs(in: frame) else { return }
        let target: DeskPlot
        var state = radio
        state.setComplex(pair.quadrature != nil, rate: frame.intervalS.map { 1 / $0 })
        let range = hint.first..<(hint.first + hint.count)
        if let mixer = hint.mixer,
           (try? DDCPlan(frame: frame, range: range, channel: pair.channel,
                         quadrature: pair.quadrature, settings: mixer)) != nil {
            state.ddc = mixer
        }
        switch hint.action {
        case .rf(_, _, let settings):
            state.rf = settings
            switch hint.radioView {
            case .trace: state.display = .trace
            case .waterfall: state.display = .waterfall
            case .zeroSpan, .zeroSpanRMS:
                state.display = .zero
                state.trendLinear = hint.radioView == .zeroSpanRMS
            default: break
            }
            if settings.waterfallRows == 0 && state.display != .zero { state.display = .trace }
            target = .rf
        case .iq(_, _, let settings):
            state.iq = settings
            switch hint.radioView {
            case .phase: state.iqTrace = .phase
            case .envelope: state.iqTrace = .envelope
            case .frequency: state.iqTrace = .frequency
            default: break
            }
            target = .iq
        case .vsa(_, _, let settings):
            state.vsa = settings
            state.errorPlane = hint.radioView == .errorVector
            target = .vsa
        case .ddc(_, _, let settings):
            // Restore editor values only. Conversion requires an explicit click.
            state.ddc = settings
            target = .rf
        default: return
        }
        select(pair.channel)
        if let q = pair.quadrature { secondary = q; hidden.remove(q) }
        radio = state
        setGate(range == 0..<frame.count ? .record : .cursors)
        cursors = gate == .cursors
        if cursors { a = range.lowerBound; b = range.upperBound - 1 }
        plot = target
        inspector = 2
    }

    func selectVector(_ index: Int) {
        if plot == .vsa { radio.symbolIndex = index }
        else if plot == .iq { radio.iqIndex = index }
    }

    func locateVector() {
        guard let sample = selectedVectorSample else { return }
        let at = min(gateRange.upperBound - 1, max(gateRange.lowerBound, Int(sample.rounded())))
        showSignalInTime(at, 1)
    }

    func locateWaterfall() {
        guard let grid = current?.rf?.waterfall, let row = radio.waterfallRow, (0..<grid.rows).contains(row) else { return }
        let range = grid.sampleRange(row)
        showSignalInTime(gateRange.lowerBound + range.lowerBound, range.count)
    }

    func locateSegment() {
        guard let trend = current?.rf?.trend else { return }
        let range = trend.sampleRange(radio.segment(trend))
        showSignalInTime(gateRange.lowerBound + range.lowerBound, range.count)
    }
}
