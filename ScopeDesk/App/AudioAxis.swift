import Foundation

extension AudioReport {
    var lines: [AudioHarmonic] {
        guard let f = fundamentalHz, let v = fundamentalRMS else { return [] }
        return [AudioHarmonic(order: 1, frequencyHz: f, rms: v, dBc: 0)] + harmonics
    }
}

/// Frequencies and bins are separate. Zoom is display-only, so the THD
/// denominator and noise bandwidth do not change when inspecting a line.
struct AudioAxis {
    let low, high, step: Double
    let logarithmic: Bool
    let bins: ClosedRange<Int>
    let referenceDB: Double
    let unit: String
    let top: Double
    let span = 160.0
    let peaks: PeakIndex

    init(_ audio: AudioReport, peaks: PeakIndex, zoom: ClosedRange<Double>?, logarithmic: Bool) {
        let step = audio.spectrum.binHz
        let start = max(audio.lowHz, logarithmic ? step / 2 : 0)
        let end = audio.highHz
        let lo = max(start, zoom?.lowerBound ?? start)
        let hi = min(end, zoom?.upperBound ?? end)
        let useZoom = hi - lo >= step
        low = useZoom ? lo : start
        high = useZoom ? hi : end
        self.logarithmic = logarithmic && low > 0 && log(high) - log(low) > 1e-9
        self.step = step
        self.peaks = peaks
        let a = low / step, b = high / step
        let first = max(1, Int(ceil(a - 4 * a.ulp)))
        let last = min(peaks.samples.count - 1, Int(floor(b + 4 * b.ulp)))
        bins = min(first, last)...last
        if let scale = audio.fullScale {
            referenceDB = 20 * log10(scale)
            unit = "dBFS"
        } else if audio.unit == "V" {
            referenceDB = 20 * log10(sqrt(2.0))
            unit = "dBV"
        } else {
            referenceDB = 0
            unit = "dB re \(amplitudeReference(audio.unit)) pk"
        }
        let peak = peaks.samples[peaks.extrema(bins.lowerBound..<(last + 1)).high]
        let level = peak > 0 ? 20 * log10(peak) - referenceDB : -20
        top = ceil((level + 8) / 20) * 20
    }

    func fraction(_ hz: Double) -> Double {
        let f = min(high, max(low, hz))
        return logarithmic ? (log(f) - log(low)) / (log(high) - log(low)) : (f - low) / (high - low)
    }

    func frequency(_ u: Double) -> Double {
        let v = min(1, max(0, u))
        if v == 0 { return low }
        if v == 1 { return high }
        return logarithmic ? exp(log(low) + v * (log(high) - log(low))) : low + v * (high - low)
    }

    func db(_ peak: Double) -> Double? { peak > 0 ? 20 * log10(peak) - referenceDB : nil }

    func height(_ peak: Double) -> Double {
        guard let value = db(peak) else { return 1 }
        return min(1, max(0, (top - value) / span))
    }

    /// Include every in-band bin exactly once, including the last endpoint.
    /// Querying the indexed maximum retains narrow spikes at any plot size.
    func peak(at column: Int, columns: Int) -> Int? {
        let start = column == 0 ? bins.lowerBound : Int(ceil(frequency(Double(column) / Double(columns)) / step))
        let end = column == columns - 1 ? bins.upperBound + 1 :
            Int(ceil(frequency(Double(column + 1) / Double(columns)) / step))
        let lo = max(bins.lowerBound, start)
        let hi = min(bins.upperBound + 1, end)
        guard lo < hi else { return nil }
        return peaks.extrema(lo..<hi).high
    }

    func nearest(_ u: Double, columns: Int) -> Int {
        let column = max(0, min(columns - 1, Int(u * Double(columns))))
        return peak(at: column, columns: columns) ??
            min(bins.upperBound, max(bins.lowerBound, Int((frequency(u) / step).rounded())))
    }

    var ticks: [Double] {
        if logarithmic && high / low >= 10 {
            let base = floor(log10(low))
            let decades = Int(ceil(log10(high) - base))
            let skip = max(1, (decades + 8) / 9)
            let multiples = decades > 4 ? [1.0] : [1.0, 2.0, 5.0]
            return stride(from: 0, through: decades, by: skip).flatMap { i -> [Double] in
                let decade = pow(10.0, base + Double(i))
                return multiples.map { $0 * decade }.filter { (low...high).contains($0) }
            }
        }
        return (0...6).map { frequency(Double($0) / 6) }
    }
}
