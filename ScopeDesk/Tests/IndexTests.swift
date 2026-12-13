import Foundation

@main
enum IndexTests {
    static func main() throws {
        var view = ScopeViewport(20..<120)
        view.magnify(4, anchor: 1)
        precondition(view.range == 95..<120 && view.index(at: 1) == 119)
        view.pan(to: -1)
        precondition(view.range == 20..<45)
        view.pan(to: 1)
        precondition(view.range == 95..<120)
        view.set(first: .min, count: 1)
        precondition(view.index(at: 0.9) == 20)
        view.magnify(Double.leastNonzeroMagnitude)
        precondition(view.range == view.bounds)

        for n in [1, 2, 31, 32, 33, 64, 71, 99, 200, 1024, 4097] {
            let input = (0..<n).map { Double(($0 * 173) % 23) }
            let index = PeakIndex(input)
            for start in stride(from: 0, to: n, by: max(1, n / 37)) {
                for end in stride(from: n, to: start, by: max(1, n / 51)) {
                    let pair = index.extrema(start..<end)
                    let s = input[start..<end]
                    precondition(pair.low == s.firstIndex(of: s.min()!)!)
                    precondition(pair.high == s.firstIndex(of: s.max()!)!)
                }
            }
        }
        var x = [Double](repeating: 0, count: Waveform.maxSamples)
        x[1_234_567] = 12
        x[1_234_568] = -12
        let index = PeakIndex(x)
        let spikes = index.envelope(0..<x.count, bins: 800)
        precondition(spikes.count == 800 && spikes.contains(.init(low: 1_234_568, high: 1_234_567)))

        let samples: [Double] = [-1, -1, 1, 1, -1, -1, 1, -1, -1, 1, 1, 1, -1, -1, 1]
        var spec = TriggerSearch()
        var result = try spec.find(samples[...], offset: 1, limit: 2)
        precondition(result.total == 4 && result.matches.map(\.index) == [6, 9])
        spec.mode = .positivePulse
        spec.minimumWidth = 2
        spec.maximumWidth = 3
        result = try spec.find(samples[...])
        precondition(result.matches.map(\.index) == [2, 9] && result.matches.map(\.width) == [2, 3])
        spec.mode = .negativePulse
        result = try spec.find(samples[2...])
        precondition(result.matches.map(\.index) == [4, 7, 12])
        spec.mode = .falling
        spec.pretrigger = 2
        spec.length = 5
        spec.holdoff = 7
        result = try spec.find(samples[...])
        precondition(result.matches.map(\.range) == [2..<7, 10..<15])
        spec.delay = 4
        result = try spec.find(samples[...])
        precondition(result.matches.map(\.range) == [6..<11])
        let ringing: [Double] = [-1, 1, -0.01, 0.01, -1, 1]
        result = try TriggerSearch(hysteresis: 0.1).find(ringing[...])
        precondition(result.matches.map(\.index) == [1, 5])
        do {
            _ = try TriggerSearch(length: .max).find(samples[...])
            fatalError("oversized record")
        } catch is ScopeError {}
        print("Viewport, 2M-sample extrema, pulse, edge, holdoff and trigger paging passed")
    }
}
