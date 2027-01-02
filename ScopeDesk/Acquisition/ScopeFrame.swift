import Foundation

/// A page in one record. Index 0 means source sample 'first', at 'startS'.
/// Never attach a fictitious sampling rate to a register or a DMA dump.
struct ScopeFrame: Sendable {
    /// An explicit estimate stays distinct from a calibrated volt input in
    /// meters, exports and reopened CSV files, including nominal-clock views.
    /// A corrected CSV carries the reference of the vertical axis even
    /// after exporting just one channel. The voltage views are estimates.
    enum FIRBand:String,CaseIterable,Sendable {
        case fundamental="interleaveFIR",third="interleaveFIR3",fifth="interleaveFIR5"
        var prefix:String {
            switch self {
            case .fundamental:return "fir-"
            case .third:return "fir3-"
            case .fifth:return "fir5-"
            }
        }
        static func parse(_ text:String)->Self? {allCases.first{text.hasPrefix($0.prefix)}}
    }

    enum FIRDisplay:String,CaseIterable,Sendable {
        case codes="code",input="mv-est",relative="delta-mv-est",tip10="delta-mv-est-10x"
        var fromOpen:Bool {self == .relative || self == .tip10}
        var unit:String {self == .codes ? "code":ScopeFrame.estimatedMV}
        var factor:Int {self == .tip10 ? 10:1}

        func accepts(_ channels:[String],simulated:Bool)->Bool {
            guard !channels.isEmpty,channels.count<=2,Set(channels).count==channels.count else {return false}
            if fromOpen {return !simulated && Set(channels).isSubset(of:["A0","B1"])}
            return (self == .codes || channels.count==1) && Set(channels).isSubset(of:["A0","A1","B0","B1"])
        }
        func suffix(band:FIRBand,simulated:Bool)->String {
            band.prefix+rawValue+(simulated ? "-sim":"")
        }
        static func parse(_ suffix:String)->Self? {
            let base=suffix.hasSuffix("-sim") ? String(suffix.dropLast(4)):suffix
            guard let band=FIRBand.parse(base) else {return nil}
            return Self(rawValue:String(base.dropFirst(band.prefix.count)))
        }
        func describe(_ info:inout [String:String],band:FIRBand) {
            info["softwareCorrection"]=band.rawValue
            info["encoding"]="fractionalCode"
            info["firDisplay"]=rawValue
            info["relativeDelayVerified"]="false"
            info["voltageVerified"]="false"
            info["timebaseVerified"]="false"
            info["physicalChannelsVerified"]="false"
            info["calibrated"]="false"
            if self != .codes {
                info["levelEstimate"]=fromOpen ? "openReference":"fixedOffsetTable"
                info["unit"]=unit
                info["probeFactor"]=String(factor)
                if fromOpen {info["perCardScale"]="true"}
            }
        }
    }

    static let estimatedMV = "mV-est"
    static let modelMV = "mV-est-sim"
    static let estimatedABMV = "mV-est-ab"
    static let modelABMV = "mV-est-ab-sim"
    static let laneNames = ["L0", "L1", "L2", "L3"]
    static let pairNames = ["Pair01","Pair23"]
    // Each label preserves both original lane numbers and the number of
    // retained groups in a bin, including when a single trace is exported.
    static let streamMeanWidths = [1, 2, 4, 5, 10]
    static let streamDivisors = [15, 20, 25, 30, 40, 50, 80, 100, 125, 500, 750, 1250, 2500, 5000, 6250, 12500]

    // The decimated stream has a different layout from a full-rate record.
    // Keep the divisor even on the sample-index axis and on a single trace.
    static func streamPairLabels(_ divisor:Int) -> [String] {
        ["Pair02D\(divisor)", "Pair13D\(divisor)"]
    }
    static func streamInputLabels(_ divisor:Int,sampledInput:Int?) -> [String] {
        let labels=streamPairLabels(divisor)
        guard let sampledInput else {return labels}
        return labels.indices.contains(sampledInput) ? [labels[sampledInput]]:[]
    }
    static func jointStreamLabels(_ divisor:Int) -> [String] {
        ["A","B"].flatMap {card in streamPairLabels(divisor).map {card+$0}}
    }
    static let sharedDivisors=[2500,500,125,50,40,38,37,36]
    static func jointStreamDivisor(for names:[String]) -> Int? {
        guard (1...4).contains(names.count),Set(names).count==names.count else {return nil}
        let subset=Set(names)
        return sharedDivisors.first {subset.isSubset(of:jointStreamLabels($0))}
    }
    // Preserve port, ADC pair and decimation when selecting only one trace.
    // A CSV can carry these labels but cannot prove an actual trigger event.
    static func groupDivisor(_ names:[String]) -> Int? {
        guard (1...8).contains(names.count) else {return nil}
        var seen=Set<Int>()
        var divisor:Int?
        for name in names {
            guard name.hasPrefix("P"),let port=Int(name.dropFirst().prefix(while:{$0.isNumber})),
                  (0...255).contains(port),port != 4,seen.insert(port).inserted,
                  name.hasPrefix("P\(port)Pair") else {return nil}
            let label=String(name.dropFirst(1+String(port).count))
            let d=pairNames.contains(label) ? 1:sharedDivisors.first {streamPairLabels($0).contains(label)}
            guard let d,divisor==nil || d==divisor else {return nil}
            divisor=d
        }
        return divisor
    }
    // A Buffer view can correct either pair independently. Keeping the
    // mask on a sliced CSV prevents a raw fallback from looking filtered.
    enum BufferView:String,CaseIterable {
        case first="buffer-fir01",second="buffer-fir23",both="buffer-fir-both"
        init?(corrected:[Int]) {
            switch corrected {
            case [0]:self = .first
            case [1]:self = .second
            case [0,1]:self = .both
            default:return nil
            }
        }
        func applied(_ name:String)->Bool {
            switch self {
            case .first:return name==ScopeFrame.pairNames[0]
            case .second:return name==ScopeFrame.pairNames[1]
            case .both:return ScopeFrame.pairNames.contains(name)
            }
        }
        func accepts(_ names:[String])->Bool {
            !names.isEmpty && names.count<=2 && Set(names).isSubset(of:ScopeFrame.pairNames)
        }
        func describe(_ info:inout [String:String]) {
            info["bufferInterleaveView"]=rawValue
            info["layout"]="candidate01_23"
            info["encoding"]="fractionalCode"
            info["timingMode"]="nominal"
            info["softwareCorrection"]="segmentInterleave"
            info["samplesPerGroup"]="2"
            for key in ["orderVerified","timebaseVerified","voltageVerified","calibrated",
                        "relativeDelayVerified","hardwarePhaseVerified","physicalChannelsVerified"] {
                info[key]="false"
            }
        }
    }
    enum GroupView:String {
        case original="group-signed10", aligned="group-deskew", tone="group-tone"
        case interleave="module-interleave"
        func accepts(divisor:Int,count:Int) -> Bool {
            switch self {
            case .interleave:return divisor==1 && count==1
            case .tone:return divisor==1
            case .original,.aligned:return true
            }
        }
        func describe(_ info:inout [String:String],divisor:Int) {
            info["moduleGroupView"]=rawValue
            info["divisor"]=String(divisor)
            info["timingMode"]="nominal"
            info["layout"]=divisor==1 ? "group01_23":"group02_13"
            info["encoding"]=self == .original ? "signed10":"fractionalCode"
            switch self {
            case .original:info["softwareCorrection"]="none"
            case .aligned:info["softwareCorrection"]="groupDelay"
            case .tone:info["softwareCorrection"]="groupTone"
            case .interleave:info["softwareCorrection"]="moduleInterleave"
            }
            if self == .tone {info["wholeCyclesResolved"]="false"}
            for key in ["orderVerified","timebaseVerified","voltageVerified","calibrated",
                        "relativeDelayVerified","hardwarePhaseVerified","physicalChannelsVerified"] {
                info[key]="false"
            }
        }
    }
    static func streamPairDivisor(for names:[String]) -> Int? {
        if let paired=jointStreamDivisor(for:names) {return paired}
        guard (1...2).contains(names.count), Set(names).count==names.count else { return nil }
        let subset=Set(names)
        let additional=names.count==1 ? [8,9,10,12]:[]
        return (streamDivisors+[16,17,18,19,27,36,37,38]+additional).first { subset.isSubset(of:streamPairLabels($0)) }
    }
    static func describeStreamPairs(_ divisor:Int, in details:inout [String:String],sampledInput:Int?=nil) {
        details["divisor"]=String(divisor)
        details["nominalGroupsPerSecond"]=1_250_000_000%divisor==0 ?
            String(1_250_000_000/divisor):String(1.25e9/Double(divisor))
        details["layout"]="candidate02_13"
        details["streamInputLayout"]="02_13"
        details["samplesPerGroup"]="2"
        if let sampledInput {
            details["sampledInput"]=String(sampledInput)
            details["samplesPerGroup"]="4"
            details["layout"]="single"
            details["streamInputLayout"]="ch"+String(sampledInput)
            details["nominalGroupsPerSecond"]=String(625e6/Double(divisor))
        }
        details["softwareReduction"]="none"
        for field in ["sampleOrderVerified","orderVerified","physicalChannelsVerified","timebaseVerified",
                      "calibrated","voltageVerified"] { details[field]="false" }
    }
    static func meanBinUS(_ width:Int, divisor:Int) -> String {
        // At 1.25 GHz the shortest supported bin is 12 ns. Keep the
        // integer nanoseconds until display, including fractional µs.
        let ns=width*divisor*4/5
        var digits=String(1000+ns%1000).dropFirst()
        while digits.last=="0" {digits=digits.dropLast()}
        return String(ns/1000)+(digits.isEmpty ? "":"."+digits)
    }
    // Preserve v177 CSV labels. An explicit divisor distinguishes the
    // new layout even on a sample-index axis or with only one trace.
    static func streamMeanLabels(_ width: Int, divisor:Int) -> [String] {
        let rate = divisor==1250 ? "":"D"+String(divisor)
        return ["Mean02x\(width)"+rate, "Mean13x\(width)"+rate]
    }
    static func streamMeanSpec(for names: [String]) -> (width:Int,divisor:Int)? {
        guard !names.isEmpty, names.count <= 2, Set(names).count == names.count else { return nil }
        let selected=Set(names)
        for divisor in streamDivisors {
            for n in streamMeanWidths where selected.isSubset(of:streamMeanLabels(n,divisor:divisor)) {
                return (n,divisor)
            }
        }
        return nil
    }
    static func streamMeanWidth(for names: [String]) -> Int? { streamMeanSpec(for:names)?.width }
    static func describeStreamMean(_ width:Int, divisor:Int, in details: inout [String:String]) {
        details["divisor"]=String(divisor)
        details["nominalGroupsPerSecond"]=String(1_250_000_000/divisor)
        details["layout"] = "streamMean02_13"
        details["streamMeanGroups"] = String(width)
        details["codesPerMean"] = String(2 * width)
        details["softwareReduction"] = "nonOverlappingMean"
        details["streamInputLayout"] = "02_13"
        details["timebaseVerified"] = "false"
        details["physicalChannelsVerified"] = "false"
        details["calibrated"] = "false"
        details["voltageVerified"] = "false"
        details["sampleOrderVerified"] = "false"
    }
    static let jointLanes = ["AL0","AL1","AL2","AL3","BL0","BL1","BL2","BL3"]
    static let jointPairs = ["APair01","APair23","BPair01","BPair23"]
    var nominalClock: Bool { intervalS != nil && metadata.details["timingMode"]=="nominal" }
    struct Metadata: Codable, Equatable, Sendable {
        /// Bind the low part of a sample timestamp to its rounded high part.
        /// Reusing metadata with a different axis must not shift that axis.
        struct StartCorrection: Codable, Equatable, Sendable {
            let anchorS, residualS: Double
        }

        var format: String
        var origin: String
        var record: Int = 1
        var records: Int = 1
        var totalSamples: Int
        var details: [String: String] = [:]
        var startCorrection: StartCorrection?
    }

    let channels: [String]
    let values: [String: [Double]]
    let unit: String
    let startS: Double?
    let intervalS: Double?
    let count: Int
    let source: String
    let first: Int
    let metadata: Metadata
    /// Bound to the exact selection. Slicing or deriving a new frame drops it.
    var analysisHint: Data?

    init(channels: [String], values: [String: [Double]], unit: String,
         startS: Double?, intervalS: Double?, source: String, first: Int = 0,
         metadata: Metadata) throws {
        guard let n = values.values.first?.count, (1...Waveform.maxSamples).contains(n),
              first >= 0, metadata.totalSamples >= n, first <= metadata.totalSamples - n,
              metadata.record >= 1, metadata.record <= metadata.records else {
            throw ScopeError(L("Invalid waveform record number, starting sample, or sample count."))
        }
        let set=Set(channels)
        if let key=metadata.details["moduleGroupView"],metadata.format != "math" {
            guard let mode=GroupView(rawValue:key),let d=Self.groupDivisor(channels),
                  mode.accepts(divisor:d,count:channels.count),unit=="code",
                  let dt=intervalS,abs(dt-Double(d)/2.5e9)<=Double(d)*4e-15 else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            var expected=[String:String]()
            mode.describe(&expected,divisor:d)
            guard expected.allSatisfy({metadata.details[$0.key]==$0.value}) else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
        }
        if let key=metadata.details["bufferInterleaveView"],metadata.format != "math" {
            guard let view=BufferView(rawValue:key),view.accepts(channels),unit=="code",
                  let dt=intervalS,abs(dt-4e-10)<=4e-15,
                  metadata.details["moduleGroupView"]==nil else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            var proof=[String:String]()
            view.describe(&proof)
            guard proof.allSatisfy({metadata.details[$0.key]==$0.value}),
                  values.allSatisfy({name,points in
                      if view.applied(name) {return points.allSatisfy {abs($0)<=4096}}
                      return points.allSatisfy {(-512...511).contains($0) && Int(exactly:$0) != nil}
                  }) else {throw ScopeError(L("Invalid CSV header, unit, or selection."))}
        }
        let independent = metadata.details["perCardScale"]=="true"
        let mean = Self.streamMeanSpec(for: channels)
        let interleaved = Self.streamPairDivisor(for: channels)
        if let divisor=interleaved {
            let info=metadata.details
            let joint=Self.jointStreamDivisor(for:channels) != nil
            let stride=Int(info["liveStride"] ?? "") ?? 1
            let single=info["layout"]=="single"
            if single {
                guard !joint,["live","csv"].contains(metadata.format),let text=info["sampledInput"],
                      let input=Int(text),(0...1).contains(input),text==String(input),
                      channels==Self.streamInputLabels(divisor,sampledInput:input),
                      info["streamInputLayout"]=="ch"+text,info["samplesPerGroup"]=="4",
                      info["nominalGroupsPerSecond"]==String(625e6/Double(divisor)) else {
                    throw ScopeError(L("Invalid CSV header, unit, or selection."))
                }
            } else {
                guard divisor>=15,info["layout"]=="candidate02_13",info["streamInputLayout"]=="02_13",
                      info["samplesPerGroup"]=="2",info["sampledInput"]==nil else {
                    throw ScopeError(L("Invalid CSV header, unit, or selection."))
                }
            }
            // A wide view of Live history, or of one onboard record.
            let onboard=metadata.format=="buffer" && info["onboardSamplesPerInput"] != nil
            let reduced=info["softwareReduction"]=="liveStride" && stride.nonzeroBitCount==1 &&
                (onboard ? (2...2048).contains(stride):metadata.format=="live" && info["preview"]=="true" && (2...(single ? 2048:512)).contains(stride))
            guard independent==(joint && unit==Self.estimatedMV),
                  !joint || info["relativeDelayVerified"]=="false",
                  info["divisor"]==String(divisor),
                  info["sampleOrderVerified"]=="false", info["orderVerified"]=="false",
                  info["timebaseVerified"]=="false", info["physicalChannelsVerified"]=="false",
                  info["calibrated"]=="false", info["voltageVerified"]=="false",
                  ((info["softwareReduction"]=="none" && info["liveStride"]==nil) || reduced), info["streamMeanGroups"]==nil,
                  info["averages"]==nil, info["acquisition"] != "average",
                  unit==Self.estimatedMV || (unit=="code" && info["encoding"]=="signed10"),
                  (intervalS != nil)==(info["timingMode"]=="nominal") else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            if let dt=intervalS {
                let expected=Double(divisor)/2.5e9*Double(stride)
                guard abs(dt-expected)<=expected*1e-5 else {
                    throw ScopeError(L("The CSV file has uneven time intervals or missing samples."))
                }
            }
        } else if ["candidate02_13","single"].contains(metadata.details["layout"] ?? "") && metadata.format != "math" {
            throw ScopeError(L("Invalid CSV header, unit, or selection."))
        }
        let namesOK = independent ?
            ((set.isSubset(of:Self.jointLanes) || set.isSubset(of:Self.jointPairs) ||
              Self.jointStreamDivisor(for:channels) != nil) &&
             metadata.details["relativeDelayVerified"]=="false" && metadata.details["timebaseVerified"]=="false") :
            (set.isSubset(of:Self.laneNames) || set.isSubset(of:Self.pairNames) || interleaved != nil ||
             (mean.map { String($0.width) } == metadata.details["streamMeanGroups"] &&
              mean.map { String($0.divisor) } == metadata.details["divisor"] &&
              metadata.details["streamMeanGroups"] != nil && metadata.details["layout"] == "streamMean02_13"))
        let firLevel:Bool
        if let value=metadata.details["firDisplay"] {
            let info=metadata.details
            guard let axis=FIRDisplay(rawValue:value),axis.accepts(channels,simulated:info["simulated"]=="true"),
                  unit==axis.unit,info["encoding"]=="fractionalCode",info["timingMode"]=="nominal",
                  info["relativeDelayVerified"]=="false",info["timebaseVerified"]=="false",
                  FIRBand(rawValue:info["softwareCorrection"] ?? "") != nil,
                  independent==axis.fromOpen,axis == .codes || info["probeFactor"]==String(axis.factor),
                  let dt=intervalS,abs(dt-4e-10)<=4e-15 else {
                throw ScopeError(L("Invalid CSV header, unit, or selection."))
            }
            firLevel=axis != .codes
        } else {firLevel=false}
        let estimate = unit == Self.estimatedMV && (namesOK || firLevel) && metadata.details["voltageVerified"] == "false" &&
            metadata.details["calibrated"] == "false" && metadata.details["physicalChannelsVerified"] == "false"
        let isMath = metadata.format == "math" && Self.mathUnit(unit)
        guard Set(channels) == Set(values.keys), channels.count == values.count,
              channels.allSatisfy(Self.identifier), isMath || estimate || ["V", "code", "word", "FS"].contains(unit) else {
            throw ScopeError(L("Invalid waveform channels, channel order, or unit."))
        }
        let limit = sqrt(Double.greatestFiniteMagnitude / Double(n) / 2)
        guard values.values.allSatisfy({ $0.count == n && $0.allSatisfy { $0.isFinite && abs($0) <= limit } }) else {
            throw ScopeError(L("The channels have different sample counts, missing data, or out-of-range values."))
        }
        if let startS, let intervalS {
            let last = startS + Double(n - 1) * intervalS
            guard startS.isFinite, intervalS > 0, intervalS.isFinite, (1 / intervalS).isFinite,
                  (startS + Double(n) * intervalS).isFinite, startS + intervalS > startS,
                  n < 2 || last > startS + Double(n - 2) * intervalS else {
                throw ScopeError(L("The waveform time axis is invalid or lacks sufficient precision."))
            }
        } else if startS != nil || intervalS != nil {
            throw ScopeError(L("Specify both the start time and the sample interval."))
        }
        self.channels = channels
        self.values = values
        self.unit = unit
        self.startS = startS
        self.intervalS = intervalS
        count = n
        self.source = source
        self.first = first
        var info = metadata
        if let correction = info.startCorrection {
            guard correction.anchorS.isFinite, correction.residualS.isFinite else {
                throw ScopeError(L("The start time correction exceeds the precision of the waveform clock."))
            }
            if let startS, let intervalS, correction.anchorS == startS {
                guard abs(correction.residualS) <= Self.correctionLimit(startS, intervalS) else {
                    throw ScopeError(L("The start time correction exceeds the precision of the waveform clock."))
                }
            } else {
                info.startCorrection = nil
            }
        }
        self.metadata = info
    }

    /// Keep CSV headers unambiguous even when constructed from an external session.
    private static func identifier(_ text: String) -> Bool {
        func letter(_ c: UInt8) -> Bool { (65...90).contains(c) || (97...122).contains(c) }
        guard let head = text.utf8.first, letter(head), text.utf8.count <= 32 else { return false }
        return text.utf8.allSatisfy { letter($0) || (48...57).contains($0) || $0 == 95 }
    }

    private static func mathUnit(_ text: String) -> Bool {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: " ²³·×*/^()-⁻"))
        return !text.isEmpty && text.utf8.count <= 64 &&
            text.unicodeScalars.allSatisfy(allowed.contains) &&
            text.unicodeScalars.contains(where: CharacterSet.alphanumerics.contains)
    }

    func shiftedStart(_ index: Int, into info: inout Metadata) -> Double? {
        guard let startS, let intervalS else { return nil }
        return Self.shiftedStart(index, startS: startS, intervalS: intervalS,
                                 residualS: metadata.startCorrection?.residualS ?? 0, into: &info)
    }

    // Near t=0 the rounded offset can be much larger than the resulting
    // time. Bound its product error by the largest possible page shift.
    static func correctionLimit(_ start: Double, _ interval: Double) -> Double {
        max(start.ulp, interval.ulp * Double(Waveform.maxSamples))
    }

    /// Keep the low bits from both n*dt and t0+n*dt for subsequent mixers.
    /// TwoSum works for either sign and size, including a crossing of t=0.
    static func shiftedStart(_ index: Int, startS: Double, intervalS: Double, residualS: Double,
                             into info: inout Metadata) -> Double {
        func sum(_ a: Double, _ b: Double) -> (Double, Double) {
            let s = a + b, v = s - a
            return (s, (a - (s - v)) + (b - v))
        }
        let n = Double(index), offset = n * intervalS
        let productError = (-offset).addingProduct(n, intervalS)
        let (high, low) = sum(startS, offset)
        // Preserve the conventional start + index*dt timestamp. Renormalize
        // only when successive slices have accumulated a larger correction.
        let error = low + productError + residualS
        let (time, tail) = abs(error) <= correctionLimit(high, intervalS) ? (high, error) : sum(high, error)
        info.startCorrection = tail == 0 ? nil : .init(anchorS: time, residualS: tail)
        return time
    }

    /// A real projection keeps the DDC sample grid even after another math
    /// operation. Older math snapshots copied the source fields verbatim.
    var hasDDCSource: Bool {
        let fields = metadata.details
        return metadata.format == "ddc" || (metadata.format == "math" &&
            (fields["ddcProjection"] != nil || fields["inputFormat"] == "ddc" ||
             fields["sourceStride"] != nil || fields["sourceDelaySamples"] != nil))
    }

    struct DDCMapping {
        let sourceFirst, sourceStride, sourceDelaySamples: Int
        let inputFirst, inputSourceFirst, inputStride: Int
        let rangeFirst, rangeCount: Int

        func store(in info: inout Metadata) {
            info.details["sourceFirst"] = String(sourceFirst)
            info.details["sourceStride"] = String(sourceStride)
            info.details["sourceDelaySamples"] = String(sourceDelaySamples)
            info.details["inputFirst"] = String(inputFirst)
            info.details["inputSourceFirst"] = String(inputSourceFirst)
            info.details["inputStride"] = String(inputStride)
            info.details["rangeFirst"] = String(rangeFirst)
            info.details["rangeCount"] = String(rangeCount)
        }
    }

    /// Rebase direct-parent and original-record coordinates together. Check
    /// persisted values before multiplication, including on unsliced frames.
    func ddcMapping(in selection: Range<Int>? = nil) throws -> DDCMapping? {
        guard hasDDCSource else { return nil }
        let range = selection ?? 0..<count
        let fields = metadata.details
        let invalid = ScopeError(L("Invalid DDC source sample mapping or parent selection."))
        func index(_ key: String) throws -> Int {
            guard let n = fields[key].flatMap(Int.init), n >= 0 else { throw invalid }
            return n
        }
        let stride = try index("sourceStride"), step = try index("inputStride")
        let radius = try index("sourceDelaySamples")
        let local = try index("inputFirst"), absolute = try index("inputSourceFirst")
        let left = try index("trimLeft"), right = try index("trimRight")
        guard range.lowerBound >= 0, !range.isEmpty, range.upperBound <= count,
              (1...65_536).contains(step), stride > 0, stride.isMultiple(of: step),
              first + count - 1 <= (Int.max - radius) / stride, first * stride >= radius,
              absolute <= first * step, absolute.isMultiple(of: step), local <= absolute,
              try index("sourceFirst") == (absolute / step) * stride,
              left <= Waveform.maxSamples, right <= Waveform.maxSamples,
              let intervalS, let sourceInterval = fields["sourceIntervalS"].flatMap(Double.init),
              sourceInterval.isFinite, sourceInterval > 0, intervalS / Double(stride) > 0,
              abs(intervalS / Double(stride) - sourceInterval) <= 8 * sourceInterval.ulp else { throw invalid }
        if let projection = fields["ddcProjection"] {
            guard metadata.format == "math", projection == "real", step == 1, left == 0, right == 0,
                  absolute == first, try index("rangeFirst") == local, try index("rangeCount") == count else {
                throw invalid
            }
        }
        // Older slices may still refer to their unsliced parent's first point.
        let grid = first + range.lowerBound
        let parent = grid * step - (absolute - local)
        let size = left + 1 + (range.count - 1) * step + right
        guard parent >= left, parent - left <= Waveform.maxSamples - size else { throw invalid }
        return DDCMapping(sourceFirst: grid * stride, sourceStride: stride, sourceDelaySamples: radius,
                          inputFirst: parent, inputSourceFirst: grid * step, inputStride: step,
                          rangeFirst: parent - left, rangeCount: size)
    }

    func slice(_ range: Range<Int>, channels selection: [String]? = nil) throws -> ScopeFrame {
        let names = selection ?? channels
        guard !range.isEmpty, range.lowerBound >= 0, range.upperBound <= count,
              !names.isEmpty, Set(names).count == names.count, Set(names).isSubset(of: channels) else {
            throw ScopeError(L("The selected channels or waveform window are outside the current page."))
        }
        let full = range == 0..<count
        if full && names == channels { return self }
        var columns = [String: [Double]]()
        for name in names {
            if let column = values[name] { columns[name] = full ? column : Array(column[range]) }
        }
        var info = metadata
        if !full { try ddcMapping(in: range)?.store(in: &info) }
        let time = shiftedStart(range.lowerBound, into: &info)
        return try ScopeFrame(channels: names, values: columns, unit: unit, startS: time,
                              intervalS: intervalS, source: source, first: first + range.lowerBound,
                              metadata: info)
    }

    /// Explicit nominal SD200 timing has its own CSV heading. Untimed
    /// samples keep their original indices, including after a page or slice.
    func csv() -> Data {
        let columns = channels.compactMap { values[$0] }
        let streamMean = Self.streamMeanWidth(for: channels) != nil
        let averaged = (metadata.details["averages"] != nil || streamMean) && ["code", "word"].contains(unit)
        let signedDMA = unit == "code" && (metadata.details["encoding"] == "signed10" || streamMean) &&
            (channels == ["DMA"] || streamMean || Self.streamPairDivisor(for:channels) != nil ||
             Set(channels).isSubset(of: Self.laneNames) ||
             Set(channels).isSubset(of: Self.pairNames) || Set(channels).isSubset(of: Self.jointLanes) ||
             Set(channels).isSubset(of: Self.jointPairs))
        let estimate = unit == Self.estimatedMV && metadata.format != "math"
        let model = estimate && metadata.details["simulated"]=="true"
        let displayUnit = estimate && metadata.details["perCardScale"]=="true" ?
            (model ? Self.modelABMV:Self.estimatedABMV) : (model ? Self.modelMV:unit)
        let rawUnit=metadata.details["simulated"]=="true" ? "signed10-sim":"signed10"
        let band=FIRBand(rawValue:metadata.details["softwareCorrection"] ?? "")
        let display=FIRDisplay(rawValue:metadata.details["firDisplay"] ?? "code") ?? .codes
        let corrected = unit==display.unit && metadata.details["encoding"]=="fractionalCode" &&
            band != nil && nominalClock &&
            display.accepts(channels,simulated:metadata.details["simulated"]=="true")
        let group = metadata.format=="math" ? nil:(metadata.details["moduleGroupView"] ?? metadata.details["bufferInterleaveView"])
        let suffix = group ?? (corrected ? display.suffix(band:band ?? .fundamental,simulated:metadata.details["simulated"]=="true") :
            (averaged ? "mean-" : "") + (signedDMA ? rawUnit : displayUnit))
        // A single exported trace can also be a slice of a two-input
        // record. Only packed Live data carries the four-sample marker.
        let layout = metadata.details["layout"]=="single" && (signedDMA || estimate) ? "-single":""
        let names = channels.map { unit == "V" ? $0 : "\($0)_\(suffix)\(layout)" }
        let clockColumn = nominalClock && (signedDMA || estimate || corrected || group != nil) ? "nominal_time_s" : "time_s"
        let header = [intervalS == nil ? "sample" : clockColumn] + names
        var out = Data((header.joined(separator: ",") + "\n").utf8)
        for i in 0..<count {
            var line: String
            if let startS, let intervalS { line = String(startS + Double(i) * intervalS) }
            else { line = String(first + i) }
            for column in columns {
                if unit != "V", let integer = Int(exactly: column[i]) { line += ",\(integer)" }
                else { line += "," + String(column[i]) }
            }
            line += "\n"
            out.append(contentsOf: line.utf8)
        }
        return out
    }
}
