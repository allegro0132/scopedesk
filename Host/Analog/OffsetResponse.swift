import Foundation

/// One immutable set of seven snapshots. Compare each ADC lane with itself.
/// A DAC association is not proof of a physical connector or a voltage scale.
struct OffsetResponse: Encodable {
    struct Association: Encodable {
        let lane: Int
        let baseline: Double
        let baselineSpread: Double
        let delta0: Double
        let delta1: Double
        let candidate: Int?
    }
    static let commands = [0x8000, 0x8200, 0x7e00, 0x8000, 0x8200, 0x7e00, 0x8000]
    static let channels: [Int?] = [nil, 0, 0, nil, 1, 1, nil]
    let card: String
    let registryID: String
    let failure: String?
    let frame: Int
    let validFrames: Int
    let serialWrites: Int
    let serialFrames: Int
    let serialPolls: Int
    let elapsedUS: Int
    let midpointCommandComplete: Bool
    let pciRestored: Bool
    let present: Bool
    let serialStatus: Int
    let lastOffset: Int
    let lastValue: Int
    let fifoError: Int
    let fifoWrites: Int
    let fifoWords: Int
    let records: [FifoSnapshot]
    let lanes: [Association]
    let verified: Bool
    let bothOffsetsDetected: Bool
    let acquisitionSupported = false

    static func published(_ p: [String:Int]) -> Bool {
        p["ResponseReady"] == 1 && p["ResponseRestored"] == 1 && p["ResponseFailure"] == 0 &&
        p["ResponseCenter"] == 1 && p["ResponseWrites"] == 56 && p["ResponseFrame"] == 7 &&
        p["ResponseCount"] == 7
    }

    static func analyze(_ means: [[Double]]) throws -> [Association] {
        guard means.count == 7, means.allSatisfy({ $0.count == 4 &&
              $0.allSatisfy { $0.isFinite && (1...1022).contains($0) } }) else {
            throw ScopeError("Invalid offset response matrix")
        }
        var result: [Association] = []
        for i in 0..<4 {
            let b = [means[0][i], means[3][i], means[6][i]]
            let drift = (b.max() ?? 0) - (b.min() ?? 0)
            let zero = b.reduce(0, +) / 3
            let a = means[1][i] - means[2][i], c = means[4][i] - means[5][i]
            var candidate: Int?
            for d in 0..<2 {
                let k = 1 + 3*d, local = (b[d] + b[d+1]) / 2
                let pos = means[k][i] - local, neg = means[k+1][i] - local
                let span = abs(pos - neg), cross = abs(d == 0 ? c : a)
                if drift <= 4, pos * neg < 0, min(abs(pos), abs(neg)) >= 3,
                   span >= max(8, 4 * cross), abs(pos + neg) <= max(4, span * 0.15) {
                    candidate = d
                }
            }
            result.append(Association(lane: i, baseline: zero, baselineSpread: drift,
                                      delta0: a, delta1: c, candidate: candidate))
        }
        return result
    }

    init(card: String, id: String, meta: [UInt64], fetch: (Int) throws -> FifoSnapshot) throws {
        let errors = ["none","context","busy","decode","identity","lost","serial","timeout",
                      "fifoFault","baseline","pciRestore","incomplete","clipping"]
        guard ["A","B"].contains(card), meta.count == PXIeResponseScalars,
              meta.allSatisfy({ $0 <= UInt32.max }) else { throw ScopeError("Invalid offset response report length or target") }
        let values = meta.map { Int($0) }
        let code = values[PXIeResponseFailure]
        guard errors.indices.contains(code), values[PXIeResponseFrame] <= 7,
              values[PXIeResponseValid] <= values[PXIeResponseFrame],
              values[PXIeResponseWrites] <= 56, values[PXIeResponseSerial] <= 24,
              values[PXIeResponsePolls] <= 50000, values[PXIeResponseFifoError] <= 15,
              values[PXIeResponseFifoWords] <= 672, values[PXIeResponseFifoWrites] <= 35,
              (PXIeResponseBaseline...PXIeResponsePresent).allSatisfy({ values[$0] <= 1 })
        else { throw ScopeError("Offset response report is out of bounds") }
        self.card = card
        registryID = id
        failure = code == 0 ? nil : errors[code]
        frame = values[PXIeResponseFrame]
        validFrames = values[PXIeResponseValid]
        serialWrites = values[PXIeResponseWrites]
        serialFrames = values[PXIeResponseSerial]
        serialPolls = values[PXIeResponsePolls]
        elapsedUS = values[PXIeResponseElapsed]
        midpointCommandComplete = values[PXIeResponseBaseline] == 1
        pciRestored = values[PXIeResponseRestored] == 1
        present = values[PXIeResponsePresent] == 1
        serialStatus = values[PXIeResponseSerialStatus]
        lastOffset = values[PXIeResponseOffset]
        lastValue = values[PXIeResponseLastValue]
        fifoError = values[PXIeResponseFifoError]
        fifoWrites = values[PXIeResponseFifoWrites]
        fifoWords = values[PXIeResponseFifoWords]
        var snapshots = [FifoSnapshot]()
        var means = [[Double]]()
        if failure == nil, frame == 7, validFrames == 7, serialWrites == 56, serialFrames == 24,
           serialPolls >= 48, (240000..<2000000).contains(elapsedUS), midpointCommandComplete,
           pciRestored, present, serialStatus != 0xffffffff, serialStatus & 1 == 1,
           lastOffset == 0x2016c, lastValue == 0, fifoError == 0, fifoWords == 672, fifoWrites >= 28 {
            for i in 1...PXIeResponseFrames {
                let item = try fetch(i)
                guard item.card == card, item.registryID == id, item.source == "offsetResponse",
                      item.sequence == i, item.verified, item.codes.allSatisfy({ (1...1022).contains($0) }),
                      item.registers["before"] == "0x60202004", item.registers["final"] == "0x60202004",
                      item.registers["previous"] == "0x00000000", item.registers["0x20100"] == "0x000008E0",
                      item.registers["0x20e14"] == "0x00000000" else { throw ScopeError("Invalid offset response frame \(i)") }
                snapshots.append(item)
                means.append((0..<4).map { lane in
                    let sum = item.indices(lane: lane).reduce(0) { $0 + item.codes[$1] }
                    return Double(sum) / 24
                })
            }
        }
        records = snapshots
        lanes = means.isEmpty ? [] : try Self.analyze(means)
        verified = records.count == 7 && fifoWrites == records.reduce(0) { $0 + $1.writes } &&
            lanes.allSatisfy { abs(means[3][$0.lane] - means[0][$0.lane]) <= 4 && abs(means[6][$0.lane] - means[0][$0.lane]) <= 4 }
        bothOffsetsDetected = verified && Set(lanes.compactMap(\.candidate)) == [0,1]
    }
}
