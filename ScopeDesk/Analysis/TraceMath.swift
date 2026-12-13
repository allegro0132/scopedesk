import Foundation

enum TraceMath: String, Codable, CaseIterable, Sendable {
    case add, subtract, multiply, divide, absolute, invert, removeDC
    case movingAverage, lowPass, highPass, derivative, integral

    var needsSecond: Bool {
        switch self {
        case .add, .subtract, .multiply, .divide: return true
        default: return false
        }
    }

    func unit(_ input: String) -> String {
        switch self {
        case .multiply:
            if input == "1" { return input }
            return input.contains(where: { "/·²".contains($0) }) ? "(" + input + ")²" : input + "²"
        case .divide: return "1"
        case .derivative: return input + "/s"
        case .integral: return input == "1" ? "s" : input + "·s"
        default: return input
        }
    }
}

extension ScopeDSP {
    static func math(_ op: TraceMath, _ x: ArraySlice<Double>, _ y: ArraySlice<Double>? = nil,
                     intervalS: Double, width: Int = 5, cutoffHz: Double? = nil) throws -> [Double] {
        let bounds = try Bounds(x, intervalS: intervalS)
        var result = [Double]()
        result.reserveCapacity(x.count)
        switch op {
        case .add, .subtract, .multiply, .divide:
            guard let y, x.count == y.count else {
                throw ScopeError(L("Two-channel math requires equal-length selections."))
            }
            _ = try Bounds(y, intervalS: intervalS)
            for (a, b) in zip(x, y) {
                switch op {
                case .add: result.append(a + b)
                case .subtract: result.append(a - b)
                case .multiply: result.append(a * b)
                default:
                    guard b != 0 else {
                        throw ScopeError(L("Division by zero at sample {0} in the selection.", result.count + 1))
                    }
                    result.append(a / b)
                }
            }
        case .absolute:
            for v in x { result.append(abs(v)) }
        case .invert:
            for v in x { result.append(-v) }
        case .removeDC:
            let center = Center(x, bounds)
            for v in x { result.append(center.residual(v)) }
        case .movingAverage:
            guard (1...x.count).contains(width) else {
                throw ScopeError(L("Choose a moving average width from 1 to the number of selected samples."))
            }
            // A centered boxcar, clipped at both ends; even lengths have
            // one more sample on the right. No wraparound or zero padding.
            let left = (width - 1) / 2
            var lo = x.startIndex, hi = x.startIndex
            var sum = Sum()
            for i in x.indices {
                while hi < min(x.endIndex, i + width / 2 + 1) {
                    sum.add(x[hi])
                    hi += 1
                }
                while lo < i - left {
                    sum.add(-x[lo])
                    lo += 1
                }
                result.append(sum.value / Double(hi - lo))
            }
        case .lowPass, .highPass:
            guard let cutoffHz, cutoffHz > 0, cutoffHz < 0.5 / intervalS,
                  cutoffHz * intervalS > 0 else {
                throw ScopeError(L("The first-order filter cutoff must be positive and below Nyquist."))
            }
            // Bilinear transform with prewarped -3 dB frequency. Start at
            // the steady state of the first sample to suppress a DC step.
            let k = tan(.pi * (cutoffHz * intervalS))
            let low = k / (1 + k), high = 1 / (1 + k)
            var previous = x[x.startIndex]
            var filtered = op == .lowPass ? previous : 0.0
            result.append(filtered)
            for sample in x.dropFirst() {
                if op == .lowPass {
                    filtered += low * ((sample - filtered) + (previous - filtered))
                } else {
                    filtered = high * (sample - previous) + (high - low) * filtered
                }
                result.append(filtered)
                previous = sample
            }
        case .derivative:
            guard x.count >= 2 else { throw ScopeError(L("Differentiation requires at least two samples.")) }
            for i in x.indices {
                let l = max(x.startIndex, i - 1), r = min(x.endIndex - 1, i + 1)
                result.append((x[r] - x[l]) / (Double(r - l) * intervalS))
            }
        case .integral:
            result.append(0)
            var sum = Sum()
            for i in x.indices.dropFirst() {
                // Keep the two contributions separate: forming each pair's
                // sum first can permanently lose a small intermediate value.
                sum.add(x[i - 1] * 0.5)
                sum.add(x[i] * 0.5)
                result.append(sum.value * intervalS)
            }
        }
        let limit = magnitudeLimit(result.count)
        guard result.allSatisfy({ abs($0) <= limit }) else {
            throw ScopeError(L("Math channel values exceed the analysis range."))
        }
        return result
    }
}
