import Foundation

enum DMMMode: String, CaseIterable, Codable, Sendable {
    case dc, ac, rms, peakToPeak
    case currentDC, currentAC, currentRMS
    case resistance, continuity, diode, dBV, dBm

    var current: Bool { self == .currentDC || self == .currentAC || self == .currentRMS }
    var resistive: Bool { self == .resistance || self == .continuity }
    var excitation: Bool { resistive || self == .diode }
    var decibels: Bool { self == .dBV || self == .dBm }
    var needsVolts: Bool { current || excitation || decibels }
}

struct DMMSettings: Equatable, Codable, Sendable {
    var mode = DMMMode.dc
    var gate = MeterGate()
    var shuntOhms: Double?
    var testCurrentA: Double?
    var leadOhms: Double?
    var continuityOhms: Double?
    var loadOhms: Double?
    var relative: Double?
    var fullScale: Double?
    var lowerLimit: Double?
    var upperLimit: Double?

    func validate(unit: String) throws {
        guard !mode.needsVolts || unit == "V" else { throw ScopeError("换算电流、电阻、压降或分贝需要以 V 为单位的输入") }
        func positive(_ number: Double?) -> Bool { number.map { $0.isFinite && $0 > 0 } == true }
        guard mode.current ? positive(shuntOhms) : shuntOhms == nil else {
            throw ScopeError("电流模式须指定正的分流电阻，其他模式请省略分流电阻")
        }
        guard mode.excitation ? positive(testCurrentA) : testCurrentA == nil else {
            throw ScopeError("电阻、通断及二极管模式须指定已知的外部测试电流，其他模式请省略")
        }
        if let leadOhms {
            guard mode.resistive, leadOhms >= 0, leadOhms.isFinite else {
                throw ScopeError("引线电阻仅适用于电阻与通断测量，且不能为负数")
            }
        }
        guard continuityOhms == nil || (mode == .continuity && positive(continuityOhms)) else {
            throw ScopeError("通断阈值须为正数且仅用于通断测量")
        }
        guard mode == .dBm ? positive(loadOhms) : loadOhms == nil else {
            throw ScopeError("dBm 模式须指定正的负载阻抗，其他模式请省略")
        }
        guard [relative, fullScale, lowerLimit, upperLimit].compactMap({ $0 }).allSatisfy(\.isFinite),
              fullScale == nil || positive(fullScale),
              (lowerLimit ?? -.infinity) <= (upperLimit ?? .infinity) else {
            throw ScopeError("请检查相对基准、显示量程和上下限")
        }
    }

    func outputUnit(input: String) -> String {
        if mode.current { return "A" }
        if mode.resistive { return "Ω" }
        if mode.decibels { return relative == nil ? mode.rawValue : "dB" }
        return input
    }
}

struct DMMReading: MeterReading {
    let index, first, count: Int
    let value, absolute: Double?
    let status: MeterStatus
    let continuous: Bool?
    /// Always in the input unit, including for shunt and resistance readings.
    let dc, acRMS, rms, minimum, maximum, peakToPeak: Double
    let crestFactor: Double?

    init(_ x: ArraySlice<Double>, index: Int, settings: DMMSettings) throws {
        self.index = index; first = x.startIndex; count = x.count
        let bounds = try ScopeDSP.Bounds(x)
        minimum = bounds.low; maximum = bounds.high; peakToPeak = bounds.span
        let center = ScopeDSP.Center(x, bounds)
        var squares = ScopeDSP.Sum()
        if bounds.span > 0 {
            for v in x {
                let normalized = center.residual(v) / bounds.span
                squares.add(normalized * normalized)
            }
        }
        dc = center.mean
        acRMS = sqrt(squares.value / Double(x.count)) * bounds.span
        rms = hypot(dc, acRMS)
        crestFactor = rms > 0 ? bounds.peak / rms : nil
        var calculated: Double?
        var state = MeterStatus.ok
        var continuity: Bool?
        switch settings.mode {
        case .dc: calculated = dc
        case .ac: calculated = acRMS
        case .rms: calculated = rms
        case .peakToPeak: calculated = peakToPeak
        case .currentDC, .currentAC, .currentRMS:
            let drop = settings.mode == .currentDC ? dc : settings.mode == .currentAC ? acRMS : rms
            calculated = drop / (settings.shuntOhms ?? 0)
        case .resistance, .continuity:
            let ohms = dc / (settings.testCurrentA ?? 0) - (settings.leadOhms ?? 0)
            if ohms < 0 { state = .negativeDrop }
            else {
                calculated = ohms
                if settings.mode == .continuity && ohms.isFinite {
                    continuity = ohms <= (settings.continuityOhms ?? 50)
                }
            }
        case .diode:
            if dc < 0 { state = .negativeDrop } else { calculated = dc }
        case .dBV, .dBm:
            if acRMS > 0 {
                let adjustment = settings.loadOhms.map { 30 - 10 * log10($0) } ?? 0
                calculated = 20 * log10(acRMS) + adjustment
            } else { state = .zeroAC }
        }
        continuous = continuity
        absolute = calculated.flatMap { $0.isFinite ? $0 : nil }
        let relative = (absolute ?? .nan) - (settings.relative ?? 0)
        value = relative.isFinite ? relative : nil
        if let value {
            if let scale = settings.fullScale, abs(value) > scale { state = .overload }
            else if let lo = settings.lowerLimit, value < lo { state = .below }
            else if let hi = settings.upperLimit, value > hi { state = .above }
        } else if state == .ok { state = .outOfRange }
        status = state
    }
}

/// The only electrical input is a recorded voltage. Conversion modes carry
/// their external assumptions in every report and never control a source.
struct DMMReport: Encodable, Sendable {
    let settings: DMMSettings
    let inputUnit, unit: String
    let series: MeterSeries<DMMReading>
    let warnings: [String]

    init(_ samples: ArraySlice<Double>, unit: String, intervalS: Double?, settings: DMMSettings = .init(),
         offset: Int = 0, limit: Int = 0, bins: Int = 0, consumer: ((DMMReading) -> Void)? = nil) throws {
        try settings.validate(unit: unit)
        let plan = try settings.gate.plan(samples.indices, intervalS: intervalS, counter: false)
        self.settings = settings; inputUnit = unit; self.unit = settings.outputUnit(input: unit)
        series = try MeterSeries(plan, offset: offset, limit: limit, bins: bins, consumer: consumer) { i, range in
            try DMMReading(samples[range], index: i, settings: settings)
        }
        var messages = plan.warnings
        if unit != "V" { messages.append("保留输入单位 \(unit)，没有换算成电压") }
        if settings.mode.current { messages.append("按已知分流电阻上的压降换算电流") }
        if settings.mode.excitation { messages.append("按外部恒流条件计算，工作台不提供测试电流") }
        if settings.mode.decibels { messages.append("分贝读数采用去直流后的交流有效值") }
        if series.unavailable > 0 { messages.append("\(series.unavailable) 个窗口没有有效读数，统计已排除") }
        warnings = messages
    }
}
