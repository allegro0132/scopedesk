import Foundation

/// Fixed 96-word comparator capture. Index is FIFO order, never a calibrated
/// time or external input. Preserve all 32 bits for checking firmware formats.
struct FifoSnapshot: Encodable {
    let card: String
    let registryID: String
    let source: String
    let error: String?
    let released: Bool
    let comparatorRestored: Bool
    let pciRestored: Bool
    let sequence: Int
    let completionPulse: Bool
    let wordsRead: Int
    let writes: Int
    let polls: Int
    let elapsedUS: Int
    let registers: [String: String]
    let rawWords: [UInt32]
    let codes: [Int]
    let patternMatched: Bool?
    let verified: Bool
    let acquisitionSupported = false

    static func isFlash(_ codes: [Int]) -> Bool {
        guard codes.count == 96, codes.allSatisfy({ (0...1023).contains($0) }) else { return false }
        let bins = Dictionary(grouping: codes, by: { $0 })
        guard bins.count == 2, let active = bins.min(by: { $0.value.count < $1.value.count })?.key else {
            return false
        }
        for lane in 0..<4 {
            let line = stride(from: lane, to: 96, by: 4).map { codes[$0] }
            guard line.prefix(11).filter({ $0 == active }).count == 1,
                  line.dropFirst(11).elementsEqual(line.prefix(13)) else { return false }
        }
        return true
    }

    init(card: String, id: String, normal: Bool, meta: [UInt64], diagnostic: Bool = false,
         block: (Int) throws -> [UInt64]) throws {
        let failures = ["none", "context", "busy", "decode", "board", "clock", "stale", "read",
                        "configMismatch", "notArmed", "noEdge", "timeout", "release", "restore",
                        "pciRestore", "incomplete"]
        guard meta.count == PXIeFifoScalars, meta.allSatisfy({ $0 <= UInt32.max }),
              card == "A" || card == "B" else { throw ScopeError("Invalid FIFO report length or target") }
        let v = meta.map { Int($0) }
        let result = v[PXIeFifoResult], e = result & 255
        sequence = result >> 16
        completionPulse = result & 8192 != 0
        guard e < failures.count, result & 0xc000 == (diagnostic ? 0x4000 : 0), result & 0x200 != 0,
              !diagnostic || (normal && (1...PXIeResponseFrames).contains(sequence)),
              normal ? (1...PXIeFifoLimit).contains(sequence) : (sequence == 0 && !completionPulse),
              (result & 256 != 0) == normal, v[PXIeFifoConfig] == 0x02000301,
              v[PXIeFifoCount] <= 96, v[PXIeFifoWrites] <= 5, v[PXIeFifoPolls] <= 8192
        else { throw ScopeError("Invalid FIFO source, settings or count") }
        self.card = card
        registryID = id
        source = diagnostic ? "offsetResponse" : (normal ? "normal" : "internalFlash11")
        error = e == 0 ? nil : failures[e]
        released = result & 1024 != 0
        comparatorRestored = result & 2048 != 0
        pciRestored = result & 4096 != 0
        wordsRead = v[PXIeFifoCount]
        writes = v[PXIeFifoWrites]
        polls = v[PXIeFifoPolls]
        elapsedUS = v[PXIeFifoElapsedUS]
        var fields: [String: String] = [:]
        for (index, name) in [(PXIeFifoBefore, "before"), (PXIeFifoConfig, "config"),
                (PXIeFifoPrevious, "previous"), (PXIeFifoObserved, "observed"),
                (PXIeFifoArmed, "armed"), (PXIeFifoDone, "done"), (PXIeFifoFinal, "final"),
                (PXIeFifoOffset, "lastOffset"), (PXIeFifoLast, "lastValue"),
                (PXIeFifoADC, "0x20100"), (PXIeFifoPLL, "0x20e14")] {
            if v[index] != 0xffffffff { fields[name] = String(format: "0x%08X", v[index]) }
        }
        registers = fields
        let complete = e == 0 && released && comparatorRestored && pciRestored &&
            wordsRead == 96 && writes == (completionPulse ? 5 : 4) && polls >= 2 && fields.count == 11 &&
            v[PXIeFifoBefore] & 3 == 0 && v[PXIeFifoObserved] == v[PXIeFifoConfig] &&
            v[PXIeFifoArmed] & 3 != 0 && (!completionPulse || v[PXIeFifoArmed] & 3 == 1) &&
            v[PXIeFifoDone] & 2 != 0 && v[PXIeFifoFinal] & 3 == 0 &&
            v[PXIeFifoPrevious] & ~0x03ff030f == 0 && v[PXIeFifoOffset] == 0x2016c &&
            v[PXIeFifoLast] == v[PXIeFifoPrevious] && v[PXIeFifoPLL] & 12 == 0 &&
            v[PXIeFifoADC] & 0x1007d == 0x60
        var raw: [UInt32] = []
        if complete {
            for index in 0..<3 {
                let pair = try block(index)
                guard pair.count == PXIeFifoScalars else { throw ScopeError("Invalid FIFO data block length") }
                for item in pair {
                    raw.append(UInt32(truncatingIfNeeded: item))
                    raw.append(UInt32(item >> 32))
                }
            }
            guard raw.count == PXIeFifoSamples, !raw.contains(.max) else {
                throw ScopeError("FIFO contains invalid readings")
            }
        }
        rawWords = raw
        codes = raw.map { Int($0 & 1023) ^ 512 }
        patternMatched = normal ? nil : Self.isFlash(codes)
        verified = complete && (normal || patternMatched == true)
    }

    /// Four interleaved ADC lanes. No assumption about their BNC mapping.
    func indices(lane: Int) -> [Int] {
        if lane == -1 { return Array(codes.indices) }
        guard (0..<4).contains(lane) else { return [] }
        return Array(stride(from: lane, to: codes.count, by: 4))
    }

    func csv() throws -> Data {
        guard rawWords.count == 96 && codes.count == 96 else { throw ScopeError("No complete FIFO recording") }
        var text = "card,source,sequence,index,word,code10\n"
        for (index, word) in rawWords.enumerated() {
            text += "\(card),\(source),\(sequence),\(index),\(word),\(codes[index])\n"
        }
        return Data(text.utf8)
    }
}
