import Foundation

/// Optional, data-only context for one immutable snapshot. The producer
/// cannot supply tool names, frame IDs, paths, or arbitrary JSON arguments.
/// Older readers skip the optional header field; sub-slices discard it.
struct AnalysisHint: Codable, Sendable {
    enum Action: Codable, Sendable {
        case measure(channel: String)
        case histogram(channel: String, bins: Int)
        case xy(channel: String, other: String)
        case spectrum(channel: String, window: FFTWindow, removeDC: Bool, maximum: Int,
                      lowHz: Double?, highHz: Double?)
        case decode(LogicOptions)
        case audio(channel: String, settings: AudioSettings)
        case rf(channel: String, quadrature: String?, settings: RFSettings)
        case ddc(channel: String, quadrature: String?, settings: DDCSettings)
        case iq(channel: String, quadrature: String, settings: IQSettings)
        case vsa(channel: String, quadrature: String, settings: VSASettings)
        case pwm(channel: String, settings: PWMSettings)
        case integrity(channel: String, settings: IntegritySettings, timing: Bool)
        case dmm(channel: String, settings: DMMSettings)
        case counter(channel: String, settings: CounterSettings)
    }

    let first, count: Int
    let action: Action

    /// Optional display context is independent from the numeric tool call.
    /// Old snapshots lack these fields. Nothing here can start an operation.
    enum RadioView: String, Codable, Sendable {
        case trace, waterfall, zeroSpan, zeroSpanRMS
        case envelope, frequency, phase, errorVector
    }
    var radioView: RadioView?
    var mixer: DDCSettings?

    static func read(_ frame: ScopeFrame) -> AnalysisHint? {
        guard let data = frame.analysisHint, data.count <= 4096,
              let hint = try? JSONDecoder().decode(AnalysisHint.self, from: data),
              hint.first >= 0, hint.count > 0, hint.count <= frame.count, hint.first <= frame.count - hint.count else {
            return nil
        }
        return hint
    }

    /// Only typed numeric settings and existing channels can be restored.
    /// Do the cheap FFT-grid and FIR feasibility checks without running
    /// either transform or touching another input.
    func radioInputs(in frame: ScopeFrame) throws -> (channel: String, quadrature: String?)? {
        guard first >= 0, count > 0, count <= frame.count, first <= frame.count - count else { return nil }
        let channel: String, quadrature: String?
        switch action {
        case .rf(let i, let q, let settings):
            _ = try RFMeasurementGrid(count: count, intervalS: frame.clock(), complex: q != nil,
                                      unit: frame.unit, settings: settings)
            (channel, quadrature) = (i, q)
        case .ddc(let i, let q, let settings):
            _ = try DDCPlan(frame: frame, range: first..<(first + count), channel: i, quadrature: q, settings: settings)
            (channel, quadrature) = (i, q)
        case .iq(let i, let q, let settings):
            try settings.validate()
            (channel, quadrature) = (i, q)
        case .vsa(let i, let q, let settings):
            try settings.validate(intervalS: frame.clock())
            (channel, quadrature) = (i, q)
        default: return nil
        }
        guard frame.channels.contains(channel), quadrature != channel,
              quadrature.map(frame.channels.contains) ?? true else { return nil }
        return (channel, quadrature)
    }
}
