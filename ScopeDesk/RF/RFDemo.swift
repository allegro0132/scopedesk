import Foundation

/// Reproducible, randomly addressable RF records. Symbol data, oscillator
/// phase and noise are functions of the absolute sample number, so reading
/// two adjacent pages yields the same values as a single longer acquisition.
enum RFDemo: String, CaseIterable, Codable, Sendable {
    case multitone, iq, qamIF, bpsk, qpsk, psk8, qam16, qam64, qam256

    var title: String { L(titleKey) }

    // The source identifier is serialized into snapshots and reused by derived frames.
    private var sourceName: String { "RF demo (\(rawValue))" }

    // Older snapshots saved the Chinese display name. Derived records
    // may inherit just the source string without the original demo ID.
    fileprivate static let bySource: [String: RFDemo] = {
        var names = [String: RFDemo]()
        for demo in allCases {
            names[demo.sourceName] = demo
            if let format = ScopeStrings.chinese["{0} demo"] {
                let oldTitle = ScopeStrings.chinese[demo.titleKey] ?? demo.titleKey
                names[ScopeStrings.format(format, [oldTitle])] = demo
            }
        }
        return names
    }()

    private var titleKey: String {
        switch self {
        case .multitone: return "Three carriers and a sweep"
        case .iq: return "I/Q · AM and FM"
        case .qamIF: return "16-QAM · 1 MHz IF"
        case .bpsk: return "BPSK"
        case .qpsk: return "QPSK"
        case .psk8: return "8-PSK"
        case .qam16: return "16-QAM"
        case .qam64: return "64-QAM"
        case .qam256: return "256-QAM"
        }
    }
    var real: Bool { self == .qamIF || self == .multitone }
    var rate: Double { real ? 4e6 : 1e6 }
    var length: Int { real ? 163_840 : 40_960 }
    var noise: Double { self == .multitone ? 0.00005 : self == .iq ? 0 : 0.009 }
    var modulation: VSAModulation? { self == .qamIF ? .qam16 : VSAModulation(rawValue: rawValue) }

    var rfSettings: RFSettings {
        if self == .multitone {
            return .init(impedanceOhms: 50, channelCenterHz: 1e6, channelWidthHz: 80e3, channelSpacingHz: 125e3)
        }
        if self == .qamIF {
            return .init(impedanceOhms: 50, channelCenterHz: 1e6, channelWidthHz: 150e3, channelSpacingHz: 175e3)
        }
        return .init()
    }
    var vsaSettings: VSASettings {
        VSASettings(modulation: modulation ?? .qpsk, symbolRateHz: 100_000,
                    rrcRollOff: self == .qamIF ? 0.35 : nil, rrcSpan: 12)
    }
    var ddcSettings: DDCSettings {
        .init(centerHz: real ? 1e6 : 0, bandwidthHz: self == .multitone ? 100_000 : 300_000, decimation: real ? 4 : 1)
    }

    private static func hash(_ n: UInt64) -> UInt64 {
        var x = n &+ 0x9e37_79b9_7f4a_7c15
        x = (x ^ (x >> 30)) &* 0xbf58_476d_1ce4_e5b9
        x = (x ^ (x >> 27)) &* 0x94d0_49bb_1331_11eb
        return x ^ (x >> 31)
    }

    /// Pulse at normalized symbol time t. Limit values avoid 0/0 in a
    /// Nyquist pulse. The transmitter spans twelve symbols at 40 samples/UI.
    private static func rrc(_ t: Double) -> Double {
        let a = 0.35, u = 4 * a * t
        if t == 0 { return 1 + a * (4 / .pi - 1) }
        if abs(abs(u) - 1) < 1e-12 {
            let p = Double.pi / (4 * a)
            return a / sqrt(2) * ((1 + 2 / .pi) * sin(p) + (1 - 2 / .pi) * cos(p))
        }
        return (sin(.pi * t * (1 - a)) + u * cos(.pi * t * (1 + a))) / (.pi * t * (1 - u * u))
    }

    func frame(first: Int = 0, count: Int? = nil, noiseV: Double? = nil, seed: UInt64 = 5160) throws -> ScopeFrame {
        let n = count ?? length, amplitude = noiseV ?? noise
        guard (1...Waveform.maxSamples).contains(n), first >= 0, first <= (1 << 52) - n,
              (0...100).contains(amplitude) else { throw ScopeError(L("Invalid start, length or noise level for the RF demo.")) }
        let fs = rate, tau = 2 * Double.pi
        var x = [Double](), y = [Double]()
        x.reserveCapacity(n)
        if !real { y.reserveCapacity(n) }
        let book = modulation?.constellation ?? []
        let taps = self == .qamIF ? (-240...240).map { Self.rrc(Double($0) / 40) } : []
        var symbols = [VSAPoint]()
        let sps = real ? 40 : 10, start = first / sps - 6
        if !book.isEmpty {
            for index in start...((first + n - 1) / sps + 6) {
                let id = Self.hash(UInt64(bitPattern: Int64(index)) &+ 71_345)
                symbols.append(book[Int(id % UInt64(book.count))])
            }
        }
        func noiseAt(_ k: Int) -> Double {
            let value = Self.hash(UInt64(k) ^ (seed &* 0x6a09_e667_f3bc_c909))
            return amplitude * (Double(value >> 11) / 4_503_599_627_370_496 - 1)
        }
        for k in first..<(first + n) {
            if k.isMultiple(of: 16_384) { try Task.checkCancellation() }
            switch self {
            case .multitone:
                let p = tau * Double(k % 32) / 32
                let t = Double(k % 81_920) / 81_920
                let chirp = tau * 0.02048 * (250_000 + 200_000 * t) * t
                let sweep = 0.10 * sin(chirp) * min(1, min(t, 1 - t) * 16)
                let side = 0.05 * cos(7 * p + 0.19) + (0.5 / sqrt(1000)) * cos(9 * p)
                x.append(0.5 * cos(8 * p) + side + sweep + noiseAt(2 * k))
            case .iq:
                let t = Double(k % 4000) / fs
                let phase = tau * 125_000 * t + 12 * sin(tau * 2000 * t)
                let amp = 0.64 * (1 + 0.42 * cos(tau * 1000 * t))
                x.append(0.035 + amp * cos(phase) + noiseAt(2 * k))
                y.append(-0.018 + amp * 0.86 * sin(phase + .pi / 30) + noiseAt(2 * k + 1))
            default:
                let index = k / sps - start
                var u = 0.0, v = 0.0
                if self == .qamIF {
                    for j in -6...6 {
                        let l = k % sps - j * sps + 240
                        if taps.indices.contains(l) {
                            u += symbols[index + j].i * taps[l]
                            v += symbols[index + j].q * taps[l]
                        }
                    }
                } else {
                    u = symbols[index].i; v = symbols[index].q
                }
                let angle = tau * 420 * Double(k % (Int(fs) / 20)) / fs + .pi / 15
                let p = real ? angle + .pi / 2 * Double(k % 4) : angle
                x.append(0.7 * (u * cos(p) - v * sin(p)) + noiseAt(2 * k))
                if !real { y.append(0.7 * (v * cos(p) + u * sin(p)) + noiseAt(2 * k + 1)) }
            }
        }
        var details = ["rfDemo": rawValue, "noisePeakV": String(amplitude)]
        if let modulation {
            details["modulation"] = modulation.rawValue
            details["symbolRateHz"] = "100000"
            details["frequencyOffsetHz"] = "420"
            details["phaseOffsetDeg"] = "12"
        }
        if self == .qamIF { details["carrierHz"] = "1000000"; details["rrcRollOff"] = "0.35" }
        return try ScopeFrame(channels: real ? ["A0"] : ["I", "Q"], values: real ? ["A0": x] : ["I": x, "Q": y],
                              unit: "V", startS: Double(first) / fs, intervalS: 1 / fs, source: sourceName,
                              first: first, metadata: .init(format: "rfDemo", origin: "simulation",
                                                           totalSamples: first + n, details: details))
    }
}

extension ScopeFrame {
    /// Resolve on display so that a language switch also updates existing pages.
    var rfSourceTitle: String? {
        guard metadata.origin == "simulation" else { return nil }
        let demo = metadata.details["rfDemo"].flatMap(RFDemo.init(rawValue:)) ?? RFDemo.bySource[source]
        return demo.map { L("{0} demo", $0.title) }
    }
}
