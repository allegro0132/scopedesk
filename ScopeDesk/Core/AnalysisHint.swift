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
}
