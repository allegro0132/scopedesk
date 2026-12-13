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
        guard !mode.needsVolts || unit == "V" else {
            throw ScopeError(L("Current, resistance, voltage drop and decibel measurements require input in volts."))
        }
        func positive(_ number: Double?) -> Bool { number.map { $0.isFinite && $0 > 0 } == true }
        guard mode.current ? positive(shuntOhms) : shuntOhms == nil else {
            throw ScopeError(L("Specify a positive shunt resistance only in current mode."))
        }
        guard mode.excitation ? positive(testCurrentA) : testCurrentA == nil else {
            throw ScopeError(L("Specify the external test current only for resistance, continuity or diode measurements."))
        }
        if let leadOhms {
            guard mode.resistive, leadOhms >= 0, leadOhms.isFinite else {
                throw ScopeError(L("Lead resistance must be nonnegative and applies only to resistance and continuity measurements."))
            }
        }
        guard continuityOhms == nil || (mode == .continuity && positive(continuityOhms)) else {
            throw ScopeError(L("Set a positive continuity threshold only in continuity mode."))
        }
        guard mode == .dBm ? positive(loadOhms) : loadOhms == nil else {
            throw ScopeError(L("Specify a positive load impedance only in dBm mode."))
        }
        guard [relative, fullScale, lowerLimit, upperLimit].compactMap({ $0 }).allSatisfy(\.isFinite),
              fullScale == nil || positive(fullScale),
              (lowerLimit ?? -.infinity) <= (upperLimit ?? .infinity) else {
            throw ScopeError(L("Check the relative reference, display range and limits."))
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
        if unit != "V" { messages.append(L("Input remains in {0} without conversion to volts.", unit)) }
        if settings.mode.current { messages.append(L("Current is calculated from the voltage drop across the specified shunt.")) }
        if settings.mode.excitation {
            messages.append(L("The calculation assumes an external constant current. ScopeDesk supplies no test current."))
        }
        if settings.mode.decibels { messages.append(L("Decibel readings use AC RMS with the DC component removed.")) }
        if series.unavailable > 0 {
            messages.append(L("Windows without valid readings ({0}) are excluded from statistics.", series.unavailable))
        }
        warnings = messages
    }
}
