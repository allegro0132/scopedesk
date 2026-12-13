import Foundation

enum RFDisplay: String, CaseIterable {
    case both = "双图", trace = "频谱", waterfall = "瀑布", zero = "零扫宽"
}
enum RFScale: String, CaseIterable {
    case tone = "谱线", bin = "每点", psd = "密度"
}
enum RFMarker: String, CaseIterable { case a = "A", b = "B" }
enum IQTrace: String, CaseIterable { case envelope = "包络", frequency = "瞬时频率", phase = "相位" }
enum VSATrace: String, CaseIterable { case evm = "EVM", magnitude = "幅度误差", phase = "相位误差" }

extension VSAModulation {
    var title: String { RFDemo(rawValue: rawValue)?.title ?? rawValue.uppercased() }
}

extension RFReport {
    var levelUnit: String {
        if settings.impedanceOhms != nil { return "dBm" }
        if unit == "V" { return "dBV" }
        if unit == "FS" { return "dBFS" }
        return "dB re 1 " + unit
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
    var tuned = false
    var referenceDB: Double?
    var spanDB = 100.0
    var zoom: ClosedRange<Double>?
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
                throw ScopeError("DDC 需要原始通道。复输入还需选择不同的 I、Q 两路。")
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
        let demo = fields["rfDemo"].flatMap(RFDemo.init(rawValue:))
        guard reset || previous.channels != frame.channels || previous.intervalS != frame.intervalS
                || previous.unit != frame.unit || previous.metadata.details["rfDemo"] != fields["rfDemo"] else { return }
        let named = frame.channels.contains("I") && frame.channels.contains("Q")
        if named { primary = "I"; secondary = "Q"; hidden.subtract(["I", "Q"]) }
        var state = DeskRadio()
        let rate = frame.intervalS.map { 1 / $0 }
        state.complex = named
        state.ddc = demo?.ddcSettings ?? DDCSettings(centerHz: named ? 0 : (rate ?? 0) / 4, decimation: named ? 1 : 4)
        state.vsa = demo?.vsaSettings ?? VSASettings(symbolRateHz: (rate ?? 1e6) / 10)
        state.rf = demo?.rfSettings ?? .init()
        if frame.unit != "V" { state.rf.impedanceOhms = nil }
        if frame.unit == "FS" { state.rf.fullScale = 1 }
        state.tuned = centerHz != nil
        state.iqTrace = demo == .iq ? .envelope : .frequency
        radio = state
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
