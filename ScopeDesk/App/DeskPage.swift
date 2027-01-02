import Foundation
import CoreGraphics

enum DeskPlot: String, CaseIterable, Codable {
    case time = "Time"
    case spectrum = "Spectrum"
    case rf = "Analyzer"
    case iq = "I/Q"
    case vsa = "VSA"
    case audio = "Audio"
    case xy = "XY"
    case histogram = "Histogram"
    case pwm = "PWM"
    case integrity = "Integrity"
    case dmm = "DMM"
    case counter = "Counter"
    case logic = "Logic"

    var signal: Bool { self == .pwm || self == .integrity }
    var meter: Bool { self == .dmm || self == .counter }
    var radio: Bool { self == .rf || self == .iq || self == .vsa }
    var needsClock: Bool { self == .spectrum || self == .audio || self == .rf || self == .vsa }
    var needsPair: Bool { self == .xy || self == .iq || self == .vsa }
    var label: String { self == .logic ? L("Bus") : self == .spectrum ? "FFT" : L(rawValue) }
}

extension ScopeFrame {
    var displaySource: String { rfSourceTitle ?? acquisitionSourceTitle }
}

enum DeskSource: String, CaseIterable, Codable {
    case simulation = "Simulator"
    case file = "File"
    case device = "Device"
}

enum DeskGate: String, CaseIterable, Codable {
    case record = "Record"
    case visible = "View"
    case cursors = "Cursors"
}

/// A single immutable trace, retaining its index without copying or pinning
/// any of the other channels from the original page.
struct DeskReference: Equatable {
    let id = UUID()
    let frame: ScopeFrame
    let name: String
    let index: PeakIndex
    let metrics: TraceMetrics

    init(_ page: DeskPage, channel: String) throws {
        let source = page.sourceFrame(channel)
        guard let index = page.index(channel), let metrics = page.metrics[channel] else {
            throw ScopeError(L("Reference channel unavailable"))
        }
        self.frame = try source.slice(0..<source.count, channels: [channel])
        self.name = channel
        self.index = index
        self.metrics = metrics
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

struct DeskMath: Equatable {
    var operation = TraceMath.subtract
    var primary = "A0"
    var secondary = "A1"
    var width = 21
    var cutoffHz = 5_000.0
    var reference: DeskReference?

    func apply(_ frame: ScopeFrame) throws -> ScopeFrame {
        let filter = operation == .lowPass || operation == .highPass
        guard !frame.channels.contains("M") else { throw ScopeError(L("Select the original waveform instead of the math channel.")) }
        return try frame.math(operation, on: primary, with: operation.needsSecond ? secondary : nil,
                              range: 0..<frame.count, width: width, cutoffHz: filter ? cutoffHz : nil,
                              reference: reference?.frame)
    }
}

/// The capture cursor always addresses source data. Plot pan, trigger and
/// measurement gates are separate, so changing them never drops input samples.
struct DeskRequest: Equatable {
    var source = DeskSource.simulation
    var simulation = ScopeSimulation()
    var demoBus: LogicBus?
    var demoRadio: RFDemo?
    var radioNoise: Double?
    var demoChunk: Int?
    var file: URL?
    var followLatest = false
    var record = 1
    var offset = 0
    var limit = Waveform.maxSamples
    var raw = false
    var splitLanes = false
    var card = "A"
    var cache = ScopeCacheKind.normal
    var monitorCache = false

    /// Trigger levels and expressions are tied to channel names and units.
    /// Editing timing, page size or amplitude alone keeps them applicable.
    func hasSameInputs(as previous: Self) -> Bool {
        guard source == previous.source else { return false }
        switch source {
        case .simulation:
            return demoBus == previous.demoBus && demoRadio == previous.demoRadio
                && Set(simulation.channels.keys) == Set(previous.simulation.channels.keys)
        case .file:
            return file == previous.file && raw == previous.raw && splitLanes == previous.splitLanes
        case .device:
            return cache == previous.cache && raw == previous.raw && splitLanes == previous.splitLanes
        }
    }

    func acquire() throws -> ScopeFrame {
        switch source {
        case .simulation:
            if let demoBus { return try .logicExample(demoBus, first: offset, count: demoChunk, tone: demoBus == .i2s) }
            if let demoRadio {
                return try demoRadio.frame(first: offset, count: demoChunk ?? simulation.samples,
                                           noiseV: radioNoise, seed: simulation.seed)
            }
            return try .simulate(simulation, first: offset)
        case .file:
            guard let file else { throw ScopeError(L("Open a waveform file first.")) }
            return try ScopeFrame.open(file, record: record, first: offset, limit: limit, raw: raw)
                .splittingLanes(splitLanes)
        case .device:
            return try ScopeFrame.cached(card: card, kind: cache, raw: raw).splittingLanes(splitLanes)
        }
    }

    func next(after frame: ScopeFrame) -> Self? {
        var next = self
        switch source {
        case .device: return nil
        case .simulation:
            next.offset = frame.first + frame.count
        case .file:
            if followLatest { return self }
            let step = frame.count * (splitLanes ? 4 : 1)
            if file?.pathExtension.lowercased() == "scope" {
                let key = splitLanes ? "word.snapshotCount" : "snapshotCount"
                guard let size = Int(frame.metadata.details[key] ?? ""), offset + step < size else { return nil }
                next.offset += step
                return next
            }
            if frame.first + frame.count < frame.metadata.totalSamples {
                next.offset += step
            } else if record < frame.metadata.records {
                next.offset = 0
                next.record += 1
            } else { return nil }
        }
        return next
    }
}

/// Decode once per record for regular file playback. Long archives are read
/// ahead in whole display pages and checked again at the next chunk boundary.
/// A new playback run always starts with a new reader. Follow mode bypasses it.
actor DeskReplay {
    private let file: URL
    private let archive: ArchiveReplay?
    private let limit: Int
    private let raw: Bool
    private let lanes: Bool
    private var buffer: (record: Int, offset: Int, samples: ScopeFrame)?
    private var revision: String?

    init?(_ request: DeskRequest) {
        guard request.source == .file, let url = request.file, !request.followLatest else { return nil }
        file = url
        archive = url.pathExtension.lowercased() == "pxcap" ? ArchiveReplay(url) : nil
        limit = request.limit
        raw = request.raw
        lanes = request.splitLanes
    }

    func page(record: Int, offset: Int) throws -> ScopeFrame {
        guard (1...Waveform.maxSamples).contains(limit), record > 0, offset >= 0 else {
            throw ScopeError(L("Invalid record, start position or page size for playback."))
        }
        if let buffer, buffer.record == record, offset >= buffer.offset {
            let i = offset - buffer.offset
            if i < buffer.samples.count {
                return try buffer.samples.slice(i..<min(i + limit, buffer.samples.count)).splittingLanes(lanes)
            }
        }
        let before = ScopeSnapshot.revision(of: file)
        guard let before, revision == nil || before == revision else {
            throw ScopeError(L("The file was removed or replaced. Reopen it or use Follow."))
        }
        let capacity = file.pathExtension.lowercased() == "pxcap"
            ? Waveform.maxSamples / limit * limit : Waveform.maxSamples
        buffer = nil
        let chunk = try archive?.page(record: record, first: offset, limit: capacity, raw: raw)
            ?? ScopeFrame.open(file, record: record, first: offset, limit: capacity, raw: raw)
        guard before == ScopeSnapshot.revision(of: file) else { throw ScopeError(L("The file changed during playback.")) }
        revision = before
        buffer = (record, offset, chunk)
        return try chunk.slice(0..<min(limit, chunk.count)).splittingLanes(lanes)
    }
}

/// Capture the actual input page before zoom, math or display resampling.
/// Each published page is independently verifiable if recording is stopped.
struct DeskRecording {
    let folder: URL
    let limit: Int

    init(parent: URL, limit: Int) throws {
        guard (1...10_000).contains(limit) else { throw ScopeError(L("Set a recording limit of 1 to 10,000 frames.")) }
        self.limit = limit
        folder = parent.appendingPathComponent("ScopeDesk-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
    }

    func append(_ frame: ScopeFrame, ordinal: Int) throws {
        guard (1...limit).contains(ordinal) else { throw ScopeError(L("Recording limit reached.")) }
        let space = try folder.resourceValues(forKeys: [.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space, space < frame.count * frame.channels.count * 8 + 128 * 1_048_576 {
            throw ScopeError(L("Recording stopped due to insufficient space. Complete frames were saved."))
        }
        let file = folder.appendingPathComponent(String(format: "%06d.scope", ordinal))
        try ScopeSnapshot.write(frame, to: file, replace: false)
    }
}

struct DeskPage {
    struct Moments {
        let tiles:[PXIeRollingTile]
        let stride:Int
        let second:Bool
        let gain,zero:Double

        func measure(_ range:Range<Int>,timing:TraceMetrics,dt:Double,sampleCount:Int?=nil) -> TraceMetrics {
            var sum:Int64=0,squares:Int64=0
            var lo:Int16=511,hi:Int16 = -512
            for t in tiles[range] {
                sum+=Int64(second ? t.sum1:t.sum0)
                squares+=Int64(second ? t.squares1:t.squares0)
                lo=min(lo,second ? t.lo1:t.lo0)
                hi=max(hi,second ? t.hi1:t.hi0)
            }
            let count=sampleCount ?? range.count*stride,n=Double(count),average=Double(sum)/n
            let low=Double(lo)*gain+zero,high=Double(hi)*gain+zero
            let mean=average*gain+zero
            let ac=sqrt(max(0,Double(squares)/n-average*average))*gain
            let rms=hypot(mean,ac)
            return TraceMetrics(count:count,minimum:low,maximum:high,peakToPeak:high-low,mean:mean,
                rms:rms,acRMS:ac,midLevel:(low+high)/2,risingEdges:timing.risingEdges,
                fallingEdges:timing.fallingEdges,periodS:timing.periodS,frequencyHz:timing.frequencyHz,
                positiveWidthS:timing.positiveWidthS,negativeWidthS:timing.negativeWidthS,
                dutyCycle:timing.dutyCycle,riseTimeS:timing.riseTimeS,fallTimeS:timing.fallTimeS,
                jitterRmsS:timing.jitterRmsS,crestFactor:rms>0 ? max(abs(low),abs(high))/rms:nil,
                area:mean*Double(count)*(dt/Double(stride)))
        }
    }
    let moments:[String:Moments]
    let id = UUID()
    #if PXIE_NATIVE_DESK && os(macOS)
    // Publish a shared Live window and its matching traces in one page change.
    var sharedPeers:ScopePeers?
    #endif
    let input: IndexedFrame
    let math: IndexedFrame?
    let metrics: [String: TraceMetrics]
    var frame: ScopeFrame { input.frame }
    var channels: [String] { frame.channels + (math == nil ? [] : ["M"]) }

    init(_ frame: ScopeFrame, math: DeskMath? = nil,bins:[[PXIeRollingTile]]=[],
         scales:[CenteredLevels.Scale]?=nil) throws {
        input = IndexedFrame(frame)
        self.math = try math.map { IndexedFrame(try $0.apply(frame)) }
        var stats = try frame.values.mapValues { try ScopeDSP.measure($0[...], intervalS: frame.intervalS ?? 1) }
        var summaries=[String:Moments]()
        if !bins.isEmpty {
            for (i,name) in frame.channels.enumerated() {
                // A single CH 1 trace is displayed at index zero, while
                // the extrema still describe physical input one.
                let physical=frame.channels.count==1 && frame.metadata.details["sampledInput"]=="1" ? 1:i
                let scale=scales?[scales?.count==frame.channels.count ? i:physical]
                let stride=Int(frame.metadata.details["liveStride"] ?? "") ?? 1
                let summary=Moments(tiles:bins[i/2],stride:stride,second:physical%2==1,gain:scale?.mvPerCode ?? 1,zero:scale?.zeroMV ?? 0)
                summaries[name]=summary
                if let timing=stats[name] {
                    stats[name]=summary.measure(0..<frame.count,timing:timing,dt:frame.intervalS ?? 1)
                }
            }
        }
        moments=summaries
        if let values = self.math?.frame.values["M"] {
            stats["M"] = try ScopeDSP.measure(values[...], intervalS: frame.intervalS ?? 1)
        }
        metrics = stats
    }

    func index(_ name: String) -> PeakIndex? { input.indices[name] ?? math?.indices[name] }

    func sourceFrame(_ name: String) -> ScopeFrame {
        if name == "M", let math { return math.frame }
        return frame
    }

    func unit(_ name: String) -> String {
        sourceFrame(name).unit
    }

    func values(_ name: String, _ range: Range<Int>) throws -> ArraySlice<Double> {
        if name == "M", let math { return try math.frame.samples(name, range) }
        return try frame.samples(name, range)
    }

    struct Key: Equatable {
        var id: UUID
        var range: Range<Int>
        let plot: DeskPlot
        let channel: String
        let other: String
        let window: FFTWindow
        let removeDC: Bool
        let fftLimit: Int
        let bins: Int
        let compare: Bool
        let lag: Int
        let reference: DeskReference?
        let referenceLag: Int
        let frequencyRange: ClosedRange<Double>?
        var logic: LogicOptions?
        var logicOffset = 0
        var pwm: PWMSettings?
        var integrity: IntegritySettings?
        var dmm: DMMSettings?
        var counter: CounterSettings?
        var audio: AudioSettings?
        var rf: RFSettings?
        var complexRF = false
        var rfHoldID: UUID?
        var rfHoldGate: DeskGate?
        var iq: IQSettings?
        var vsa: VSASettings?
        var signalOffset = 0
    }

    struct Analysis {
        let key: Key
        var metrics: [String: TraceMetrics]
        var spectrum: TraceSpectrum?
        var band: SpectralBand?
        var histogram: TraceHistogram?
        var phase: PhasePortrait?
        var phaseImage: CGImage?
        var logic: LogicAnalysis?
        var pwm: PWMReport?
        var integrity: IntegrityReport?
        var dmm: DMMReport?
        var counter: CounterReport?
        var audio: AudioReport?
        var audioPeaks: PeakIndex?
        var rf: RFReport?
        var rfPreview: RFPreview?
        var iq: IQReport?
        var vsa: VSAReport?
        var vectors: VectorPreview?
        var errors: VectorPreview?
        var edges: EdgeProfile?
        var eyeImage: CGImage?
        var eyeRange: ClosedRange<Double>?
        var comparison: TraceComparison?
        var referenceComparison: TraceComparison?
    }

    func analyze(_ key: Key, priorHold: DeskRFHold? = nil) throws -> Analysis {
        let range = key.range
        let dt = frame.intervalS ?? 1
        var result = Analysis(key: key, metrics: metrics)
        if range != 0..<frame.count {
            for name in channels {
                let timing=try ScopeDSP.measure(values(name, range), intervalS: dt)
                result.metrics[name] = moments[name]?.measure(range,timing:timing,dt:dt) ?? timing
            }
        }
        let x = try values(key.channel, range)
        func quadrature() throws -> ArraySlice<Double> {
            guard key.channel != key.other, channels.contains(key.other), unit(key.other) == unit(key.channel) else {
                throw ScopeError(L("Select two channels with matching units for I and Q, or downconvert a real IF signal first."))
            }
            return try values(key.other, range)
        }
        switch key.plot {
        case .histogram:
            result.histogram = try ScopeDSP.histogram(x, bins: key.bins)
        case .audio:
            let audio = try AudioReport(x, unit: unit(key.channel), intervalS: frame.clock(),
                                        settings: key.audio ?? .init())
            result.audio = audio
            result.audioPeaks = PeakIndex(audio.spectrum.amplitudes)
        case .rf:
            let report = try RFReport(x, quadrature: key.complexRF ? quadrature() : nil, unit: unit(key.channel),
                                      intervalS: frame.clock(), settings: key.rf ?? .init())
            result.rf = report
            let hold = try key.rfHoldID.map {
                try DeskRFHold($0, report: report, frame: sourceFrame(key.channel), key: key, prior: priorHold)
            }
            result.rfPreview = RFPreview(report, hold: hold)
        case .iq:
            let report = try IQReport(x, quadrature(), unit: unit(key.channel), intervalS: frame.intervalS,
                                      settings: key.iq ?? .init())
            result.iq = report
            result.vectors = try VectorPreview(iq: report)
        case .vsa:
            let report = try VSAReport(x, quadrature(), intervalS: frame.clock(), settings: key.vsa ?? .init())
            result.vsa = report
            result.vectors = try VectorPreview(vsa: report)
            result.errors = try VectorPreview(errors: report)
        case .spectrum:
            result.spectrum = try ScopeDSP.spectrum(x, intervalS: frame.clock(), window: key.window,
                                                    removeDC: key.removeDC, maxFFT: key.fftLimit)
            if let range = key.frequencyRange, let spectrum = result.spectrum {
                // A new time gate can leave too few bins in the saved band.
                // Keep the full plot available so the user can select again.
                result.band = try? spectrum.band(lowHz: range.lowerBound, highHz: range.upperBound)
            }
        case .xy:
            if key.channel != key.other && channels.contains(key.other) {
                let phase = try PhasePortrait(x: x, y: values(key.other, range))
                result.phase = phase
                result.phaseImage = Self.bitmap(phase.density, width: phase.side, height: phase.side, peak: phase.maxDensity)
            }
        case .logic:
            if let options = key.logic {
                result.logic = try LogicAnalysis(frame: frame, range: range, options: options, offset: key.logicOffset)
            }
        case .pwm:
            result.pwm = try PWMReport(x, intervalS: frame.intervalS, settings: key.pwm ?? .init(),
                                       offset: key.signalOffset, limit: 96, bins: 768)
        case .dmm:
            result.dmm = try DMMReport(x, unit: unit(key.channel), intervalS: frame.intervalS,
                                       settings: key.dmm ?? .init(), offset: key.signalOffset, limit: 96, bins: 512)
        case .counter:
            let options = key.counter ?? .init()
            guard options.other != key.channel else { throw ScopeError(L("Choose a different second channel.")) }
            let second = try options.other.map { try values($0, range) }
            result.counter = try CounterReport(x, other: second, intervalS: frame.intervalS, settings: options,
                                               offset: key.signalOffset, limit: 96, bins: 512)
        case .integrity:
            let analysis = try SignalIntegrity(x, intervalS: frame.intervalS, settings: key.integrity ?? .init(),
                                               offset: key.signalOffset, limit: 96, side: 320, interpolate: true,
                                               timing: .init(bins: 512))
            result.integrity = analysis.report
            result.edges = EdgeProfile(x, report: analysis.report)
            if let grid = analysis.grid {
                result.eyeRange = grid.minimum...grid.maximum
                result.eyeImage = Self.bitmap(grid.density, width: grid.width, height: grid.height, peak: grid.maxDensity)
            }
        case .time: break
        }
        if key.compare && key.channel != key.other && channels.contains(key.other) && unit(key.channel) == unit(key.other) {
            result.comparison = try ScopeDSP.compare(x, values(key.other, range), intervalS: dt, maxLag: key.lag)
        }
        if let ref = key.reference {
            let y = try ref.frame.pairedSamples(ref.name, first: range.lowerBound, length: range.count,
                                                with: sourceFrame(key.channel))
            result.referenceComparison = try ScopeDSP.compare(x, y, intervalS: dt, maxLag: key.referenceLag)
        }
        return result
    }
}

extension DeskPage {
    // Make the occupancy image off the UI actor. One translucent pixel per
    // occupied cell keeps isolated pairs visible among frequent samples.
    static func bitmap(_ density: [UInt32], width: Int, height: Int, peak: UInt32) -> CGImage? {
        guard peak > 0 && density.count == width * height else { return nil }
        var rgba = [UInt8](repeating: 0, count: density.count * 4)
        let denominator = log1p(Double(peak))
        for i in density.indices where density[i] > 0 {
            let t = log1p(Double(density[i])) / denominator
            let j = ((height - i / width - 1) * width + i % width) * 4
            let alpha = 0.52 + t * 0.48
            rgba[j] = UInt8((31 + 135 * t) * alpha)
            rgba[j + 1] = UInt8((139 + 113 * t) * alpha)
            rgba[j + 2] = UInt8((241 - 51 * t) * alpha)
            rgba[j + 3] = UInt8(255 * alpha)
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
}
