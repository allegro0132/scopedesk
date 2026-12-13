import Foundation

@main enum IQTests {
    static func near(_ x: Double?, _ y: Double, _ accuracy: Double = 1e-9, line: Int = #line) {
        guard let x, abs(x - y) < accuracy else { fatalError("IQ line \(line): \(String(describing: x)) vs \(y)") }
    }
    static func reject(_ check: @autoclosure () throws -> IQReport) {
        do { _ = try check(); fatalError("Expected IQ error") } catch {}
    }

    static func main() throws {
        let n = 4096
        let t = (0..<n + 13).map { Double($0) * 2 * .pi / 16 + 0.2 }
        let x = t.map { 2.5 + 3 * cos($0) }, y = t.map { 0.2 + 3 * sin($0) }
        let r = 13..<(n + 13)
        let settings = IQSettings(removeDC: true)
        let a = try IQReport(x[r], y[r], unit: "V", intervalS: 1 / 160000, settings: settings)
        near(a.envelopeRMS, 3); near(a.envelopePeak, 3); near(a.paprDB, 0)
        near(a.iDC, 2.5); near(a.qDC, 0.2); near(a.qOverIDB, 0); near(a.correlation, 0)
        near(a.meanCyclesPerSample, 1 / 16); near(a.meanFrequencyHz, 10000)
        let theta = (0..<1024).map { 2 * Double.pi * 100 * Double($0) / 1024 }
        let flat = try IQReport(theta.map(cos)[...], theta.map(sin)[...], unit: "FS", intervalS: 1 / 1024)
        precondition(flat.ccdf.count == 13 && flat.ccdf.allSatisfy { $0.count == 0 })
        let change = [1.0, 1 + 1e-12, 1 - 1e-12]
        let perturbed = try IQReport(change[...], [0, 0, 0][...], unit: "V", intervalS: 1)
        precondition(perturbed.ccdf[0].count == 1)
        precondition(a.point(13).frequencyHz == nil && a.validFrequencyCount == n - 1 && a.validPhaseCount == n)
        precondition(a.firstSample == 13 && a.samplesUsed == n && a.imageRejectionDB == nil)
        for k in r.dropFirst() {
            let sample = a.point(k)
            near(sample.magnitude, 3)
            near(sample.frequencyHz, 10000, 1e-7)
        }
        let rev = try IQReport(x[r], y[r], unit: "FS", intervalS: nil,
                               settings: .init(removeDC: true, conjugate: true))
        near(rev.meanCyclesPerSample, -1 / 16)
        near(rev.point(50).phaseDeg, -a.point(50).phaseDeg!)
        precondition(rev.meanFrequencyHz == nil && rev.point(60).frequencyHz == nil && !rev.warnings.isEmpty)
        let bad = t.map { -1 + 6 * sin($0 + .pi / 6) }
        let estimate = try IQReport(x[r], bad[r], unit: "code", intervalS: 1)
        near(estimate.quadratureErrorDeg, 30)
        near(estimate.qOverIDB, 20 * log10(2.0))
        near(estimate.imageRejectionDB, 10 * log10((5 + sqrt(12.0)) / (5 - sqrt(12.0))))
        let g: [Double] = [0, 0.001, 2, 2, 0, 2], zeros = [Double](repeating: 0, count: g.count)
        let gaps = try IQReport(zeros[...], g[...], unit: "V", intervalS: 0.001)
        precondition(gaps.validFrequencyCount == 1 && gaps.validPhaseCount == 3 && gaps.point(1).phaseDeg == nil)
        precondition(gaps.point(2).frequencyHz == nil && gaps.point(5).frequencyHz == nil && gaps.point(3).frequencyHz == 0)
        near(gaps.point(2).phaseDeg, 90)
        near(gaps.ccdf.first?.percent, 50)
        precondition(gaps.ccdf[4].count == 0 && gaps.peakSample == 2 && gaps.correlation == nil)
        let silent = try IQReport(zeros[...], zeros[...], unit: "FS", intervalS: nil)
        precondition(silent.paprDB == nil && silent.validPhaseCount == 0 && silent.ccdf.isEmpty)
        let tiny = [1e-210, -1e-210, 1e-210, -1e-210]
        let extremes = try IQReport(tiny[...], tiny[...], unit: "V", intervalS: 1)
        near(extremes.paprDB, 0)
        for test in [a, rev, gaps, silent, estimate, extremes] {
            let data = try JSONEncoder().encode(test)
            precondition(data.count < 4000)
        }
        reject(try IQReport(x[r], y[0..<n], unit: "V", intervalS: 1))
        reject(try IQReport(x[r], y[r], unit: "V", intervalS: 1, settings: .init(phaseFloorDB: 10)))
        reject(try IQReport(x[r], y[r], unit: "V", intervalS: 0))
        if CommandLine.arguments.contains("--large") {
            let i = (0..<2_000_000).map { x[$0 % 16] }
            let q = (0..<2_000_000).map { y[$0 % 16] }
            let full = try IQReport(i[...], q[...], unit: "V", intervalS: 1 / 160000, settings: settings)
            near(full.meanFrequencyHz, 10000)
            near(full.point(1_999_999).frequencyHz, 10000)
        }
        print("I/Q: signed frequency, phase gaps, DC, RMS, PAPR, CCDF and amplitude/phase imbalance passed")
    }
}
