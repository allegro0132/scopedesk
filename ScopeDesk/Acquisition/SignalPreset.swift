import Foundation

extension ScopeSimulation {
    /// Keep enough periods in the default 8192-point record for a useful
    /// first view. The user can override every parameter of either preset.
    static func signalPreset(_ shape: Shape, rateHz: Double) -> Signal {
        switch shape {
        case .audio:
            return Signal(shape: shape, frequencyHz: min(1000, rateHz / 48), noiseV: 0.0001)
        case .pwm:
            return Signal(shape: shape, frequencyHz: rateHz / 100, amplitudeV: 3.3, duty: 0.5)
        case .nrz:
            return Signal(shape: shape, frequencyHz: rateHz / 40, amplitudeV: 1.65, offsetV: 1.65, noiseV: 0.04)
        default:
            return Signal(shape: shape)
        }
    }
}
