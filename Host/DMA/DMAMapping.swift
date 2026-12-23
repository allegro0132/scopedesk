import Foundation

/// Only derived sizes and status words cross the user-client boundary.
struct DMAMapping: Encodable {
    let card: String
    let registryID: String
    let verified: Bool
    let error: String?
    let driverStatus: String
    let stage: Int
    let prepared: Int
    let completed: Int
    let buffersIntact: Bool
    let pciRestored: Bool
    let elapsedUS: Int
    let registerReads: Int
    let lastOffset: String
    let lastValue: String
    let segments: [Int]
    let firstLinkBytes: [Int]
    let directionFlags: [Int]
    let requires64Bit: [Bool]
    let enginesWithStartBit: [Int]
    let enginesWithStopBit: [Int]
    let registers: [String: String]
    let busMasterRequested = false
    let dmaTransferVerified = false
    let pageBytes = 16_384

    static func published(_ p: [String: Int]) -> Bool {
        p["MapFailure"] == 0 && p["MapRestored"] == 1 && p["MapReady"] == 1 &&
        p["MapPrepared"] == 4 && p["MapCompleted"] == 4 && p["MapReads"] == 42
    }

    init(card: String, id: String, values v: [UInt64]) throws {
        guard v.count == PXIeMapScalars, ["A","B"].contains(card) else {
            throw ScopeError("Invalid DMA mapping report length or channel")
        }
        func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded: v[i])) }
        func hi(_ i: Int) -> Int { Int(v[i] >> 32) }
        func both(_ i: Int) -> [Int] { [lo(i),hi(i)] }
        func hex(_ n: Int) -> String { String(format: "0x%08X", UInt32(n)) }
        let names = ["none", "context", "command", "decode", "identity", "disconnected",
                     "timeout", "allocate", "prepare", "direction", "segments", "overlap",
                     "encode", "corrupt", "complete", "restore", "state"]
        let result = lo(PXIeMapResult)
        guard names.indices.contains(result), v[PXIeMapCode] <= UInt32.max,
              v[PXIeMapAddressMode] <= UInt32.max, v[PXIeMapReady] <= 7,
              lo(PXIeMapFlags) <= 255, hi(PXIeMapFlags) <= 15,
              both(PXIeMapEngines).allSatisfy({ $0 <= 0xffff }),
              hi(PXIeMapResult) <= 4, lo(PXIeMapState) <= 4, hi(PXIeMapState) <= lo(PXIeMapState)
        else { throw ScopeError("DMA mapping report fields are out of bounds") }
        self.card = card
        registryID = id
        driverStatus = hex(lo(PXIeMapCode))
        error = result == 0 ? nil : names[result]
        stage = hi(PXIeMapResult)
        prepared = lo(PXIeMapState)
        completed = hi(PXIeMapState)
        elapsedUS = lo(PXIeMapTiming)
        registerReads = hi(PXIeMapTiming)
        lastOffset = hex(lo(PXIeMapAccess))
        lastValue = hex(hi(PXIeMapAccess))
        segments = both(PXIeMapCounts)
        firstLinkBytes = both(PXIeMapSizes)
        directionFlags = (0..<4).map { (lo(PXIeMapFlags) >> (2 * $0)) & 3 }
        requires64Bit = (0..<4).map { hi(PXIeMapFlags) & (1 << $0) != 0 }
        enginesWithStartBit = (0..<16).filter { lo(PXIeMapEngines) & (1 << $0) != 0 }
        enginesWithStopBit = (0..<16).filter { hi(PXIeMapEngines) & (1 << $0) != 0 }
        pciRestored = lo(PXIeMapReady) & 2 != 0
        buffersIntact = lo(PXIeMapReady) & 4 != 0
        var words = ["0xA4": hex(lo(PXIeMapAddressMode))]
        for (i,a,b) in [(PXIeMapWave,"0x2154","0x2160"),(PXIeMapStamp,"0x2254","0x2260"),
                        (PXIeMapStreams,"0x24800","0x26800"),(PXIeMapScarab,"0x21060","0x2103C"),
                        (PXIeMapMemory,"0x2108C","0x21070")] {
            words[a] = hex(lo(i))
            words[b] = hex(hi(i))
        }
        registers = words
        let layout = zip(segments,firstLinkBytes).allSatisfy { count, bytes in
            (1...31).contains(count) && bytes == 16 * (count + 1)
        }
        verified = v[PXIeMapReady] == 7 && result == 0 && v[PXIeMapCode] == 0 &&
            stage == 4 && prepared == 4 && completed == 4 && registerReads == 42 &&
            lo(PXIeMapAccess) == 0x21070 && hi(PXIeMapAccess) == hi(PXIeMapMemory) &&
            !words.values.contains("0xFFFFFFFF") && lo(PXIeMapFlags) & 0x99 == 0x99 && layout
    }
}
