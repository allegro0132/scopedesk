import Foundation

/// Independent Welch windows can be combined without constructing a
/// fictitious continuous signal across captures. Only three traces and
/// scalar context are retained. The caller chooses the channel pair.
struct RFHold: Sendable {
    private struct Grid: Equatable, Sendable {
        let profile: ScopeFrame.RadioProfile
        let intervalS: Double
        let unit: String
        let complex: Bool
        let fftSize, hop: Int
        let settings: RFSettings

        init(_ report: RFReport, frame: ScopeFrame) throws {
            guard let profile = ScopeFrame.RadioProfile(frame, mapping: try frame.ddcMapping()),
                  report.unit == frame.unit, report.intervalS == frame.intervalS else {
                throw ScopeError("保持频谱所需的时基、单位或调谐中心无效")
            }
            self.profile = profile
            intervalS = report.intervalS
            unit = report.unit
            complex = report.isComplex
            fftSize = report.fftSize
            hop = report.hopSamples
            var numeric = report.settings
            // Waterfall resolution has no influence on linear powers.
            numeric.waterfallRows = 0
            numeric.waterfallColumns = 1
            settings = numeric
        }
    }

    private let grid: Grid
    private let band: ClosedRange<Int>
    private(set) var meanPower, maxPower, minPower: [Double]
    private(set) var frames: Int
    private(set) var segments: Int

    init(_ report: RFReport, frame: ScopeFrame) throws {
        grid = try Grid(report, frame: frame)
        band = report.band.firstBin...report.band.lastBin
        meanPower = report.meanPower
        maxPower = report.maxPower
        minPower = report.minPower
        frames = 1
        segments = report.segmentCount
    }

    func matches(_ report: RFReport, frame: ScopeFrame) -> Bool {
        guard let other = try? Grid(report, frame: frame) else { return false }
        return grid == other && meanPower.count == report.binCount &&
            band == report.band.firstBin...report.band.lastBin
    }

    mutating func include(_ report: RFReport, frame: ScopeFrame) throws {
        guard matches(report, frame: frame) else {
            throw ScopeError("保持频谱须有相同的时基、单位、调谐中心、DDC 参数、FFT 网格和测量设置")
        }
        guard segments <= Int.max - report.segmentCount else { throw ScopeError("保持段数超出计数范围") }
        segments += report.segmentCount
        frames += 1
        // Weight by the number of *complete* windows, not raw page length.
        let weight = Double(report.segmentCount) / Double(segments)
        for k in meanPower.indices {
            meanPower[k] += (report.meanPower[k] - meanPower[k]) * weight
            maxPower[k] = max(maxPower[k], report.maxPower[k])
            minPower[k] = min(minPower[k], report.minPower[k])
        }
    }

    var peakBin: Int? {
        guard let peak = maxPower[band].max(), peak > 0 else { return nil }
        return maxPower[band].firstIndex(of: peak)
    }
}
