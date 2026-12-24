import Foundation

/// PCI, chain and shutdown evidence. A payload also requires independent stream checks.
struct DMALink: Encodable {
    let card: String
    let registryID: String
    let error: String?
    let stage: String
    let verified: Bool
    let driverStatus: String
    let faultOffset: String
    let faultValue: String
    let prepared: Int
    let completed: Int
    let busMasterRequested: Bool
    let busMasterEnabled: Bool
    let busMasterDisabled: Bool
    let engineStarted: Bool
    let linkFetched: Bool
    let engineStopped: Bool
    let linkCleared: Bool
    let pciRestored: Bool
    let buffersIntact: Bool
    let buffersRetained: Bool
    let elapsedUS: Int
    let busMasterWindowUS: Int
    let registerReads: Int
    let registerWrites: Int
    let fetchPolls: Int
    let stopPolls: Int
    let beforeStopMask: Int
    let afterStopMask: Int
    let evidence: Int
    let transferredBytes: UInt64?
    let engineStates: [String]
    let operations: [String]
    let streamStates: [String]
    let addressMode64: Bool
    let addressModeRestored: Bool
    let nextLinkBytes: Int
    let inputAddressMatched: Bool
    let successorMatched: Bool
    let dmaTransferVerified: Bool
    let engine: Int
    let linkBytes = 32
    let mappedPageBytes = 16_384

    static func proof(_ evidence: Int, wide: Bool) -> Bool {
        if !wide { return (1...15).contains(evidence) }
        guard (1...1023).contains(evidence), evidence & 0x202 != 2, evidence & 0x41 != 1,
              (evidence & 0x94).nonzeroBitCount <= 1, (evidence & 0x128).nonzeroBitCount <= 1
        else { return false }
        return evidence & 2 != 0 || evidence & 48 == 48 || evidence & 0x4d == 0x4d
    }
    static func published(_ p: [String: Int], wide: Bool = false) -> Bool {
        p["LinkFailure"] == 0 && p["LinkReady"] == 1 && p["LinkRestored"] == 1 &&
        p["LinkPrepared"] == (wide ? 3 : 2) && p["LinkCompleted"] == (wide ? 3 : 2) &&
        p["LinkStopped"] == 65535 && p["LinkFlags"] == (wide ? 0xeff : 0x2ff) &&
        p["LinkWrites"] == (wide ? 57 : 54) && proof(p["LinkEvidence"] ?? 0, wide: wide)
    }

    init(card: String, id: String, values v: [UInt64], wide: Bool = false, stamp: Bool = false, wave: Bool = false,
         liveHandoff: Bool = false,
         eventReadout: Bool = false, split: Bool = false, rearmed: Bool = false, stream: Bool = false, doubleWindow:Bool=false, bulkWindow:Bool=false, largeWindow:Bool=false, eightWindow:Bool=false, pairWindow:Bool=false, completionLatch:Bool=false, repeatedAnalog:Bool=false,repeatedLocal:Bool=false,repeatedListener:Bool=false,eventRecords:Int=2) throws {
        let selected = stamp ? 2 : 1
        engine = selected
        guard !liveHandoff || (completionLatch && !rearmed),
              !repeatedListener || (card=="B" && eventRecords==4 && !repeatedLocal && !repeatedAnalog),
              eventRecords==2 || ([1,4,8,16].contains(eventRecords) && eventReadout && completionLatch && (!rearmed || repeatedAnalog || repeatedListener)),
              (!completionLatch || eventReadout), !(repeatedLocal && repeatedAnalog), (repeatedAnalog || repeatedLocal || repeatedListener)==(completionLatch && rearmed), (!doubleWindow || stream && !bulkWindow), (!bulkWindow || stream), (!largeWindow || bulkWindow), (!eightWindow || largeWindow), (!pairWindow || (bulkWindow && !largeWindow)), (!stream || wave && !split), (!rearmed || eventReadout), (!split || wave), (!eventReadout || stamp), (!stamp || !wave), (!(stamp || wave) || wide), v.count == PXIeLinkScalars, ["A","B"].contains(card) else {
            throw ScopeError("Invalid descriptor fetch report length or board")
        }
        func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded: v[i])) }
        func hi(_ i: Int) -> Int { Int(v[i] >> 32) }
        func hex(_ n: Int) -> String { String(format: "0x%08X", UInt32(n)) }
        func flag(_ bit: Int) -> Bool { lo(PXIeLinkFlags) & bit != 0 }
        let failures = ["none","context","command","allocation","prepare","layout","list","decode",
                        "snapshot","stream","channel","control","address","master","active","fetch",
                        "timeout","disconnect","stop","count","disable","erase","restore","complete",
                        "corrupt","offline","width","revert",
                        "prerequisite","transfer","drain","source","payload"]
        let phases = ["entry","buffers","identity","isolate","install","enable","fetch","halt",
                      "disable","clear","restore","unmap","finish","configure","transfer","reset","source","validate"]
        let fault = lo(PXIeLinkResult), step = hi(PXIeLinkResult)
        guard failures.indices.contains(fault), wide || fault < 26, phases.indices.contains(step),
              stamp || wave || (fault <= 27 && step <= 12),
              hi(PXIeLinkFlags) <= 1, lo(PXIeLinkFlags) <= (wide ? 4095 : 1023),
              lo(PXIeLinkMaps) <= (wide ? 3 : 2), hi(PXIeLinkMaps) <= lo(PXIeLinkMaps),
              hi(PXIeLinkStopped) <= 65535, lo(PXIeLinkStopped) <= 65535,
              v[PXIeLinkControls] <= UInt32.max, v[PXIeLinkStatus] <= UInt32.max,
              v[PXIeLinkEvidence] <= (wide ? 1023 : 15), lo(PXIeLinkPolls) <= 2048, hi(PXIeLinkPolls) <= 2048
        else { throw ScopeError("Descriptor fetch report fields are out of bounds") }
        self.card = card
        registryID = id
        error = fault == 0 ? nil : failures[fault]
        stage = phases[step]
        driverStatus = hex(lo(PXIeLinkStatus))
        faultOffset = hex(lo(PXIeLinkFault))
        faultValue = hex(hi(PXIeLinkFault))
        prepared = lo(PXIeLinkMaps)
        completed = hi(PXIeLinkMaps)
        busMasterRequested = flag(512)
        busMasterEnabled = flag(1)
        engineStarted = flag(2)
        linkFetched = flag(4)
        engineStopped = flag(8)
        busMasterDisabled = flag(16)
        linkCleared = flag(32)
        pciRestored = flag(64)
        buffersIntact = flag(128)
        buffersRetained = flag(256)
        addressMode64 = flag(1024)
        addressModeRestored = flag(2048)
        nextLinkBytes = wide ? 48 : 0
        inputAddressMatched = lo(PXIeLinkEvidence) & 2 != 0
        successorMatched = lo(PXIeLinkEvidence) & 48 == 48
        elapsedUS = lo(PXIeLinkTiming)
        busMasterWindowUS = hi(PXIeLinkTiming)
        registerReads = lo(PXIeLinkIO)
        registerWrites = hi(PXIeLinkIO)
        beforeStopMask = lo(PXIeLinkStopped)
        afterStopMask = hi(PXIeLinkStopped)
        evidence = lo(PXIeLinkEvidence)
        fetchPolls = lo(PXIeLinkPolls)
        stopPolls = hi(PXIeLinkPolls)
        transferredBytes = v[PXIeLinkCount] == UInt64.max ? nil : v[PXIeLinkCount]
        let ix = [PXIeLinkBefore,PXIeLinkActive,PXIeLinkFinal]
        let status = ix.map { hi($0) }
        engineStates = status.map(hex)
        operations = ix.map { hex(lo($0)) }
        streamStates = [hex(lo(PXIeLinkStreams)),hex(hi(PXIeLinkStreams))]
        let engineOK = ix.map { lo($0) & 3 } == [2,1,2] &&
            status.allSatisfy { $0 & 4095 == selected } && status[0] & 0x0c008000 == 0 &&
            status[1] & 0x0c008000 == 0 &&
            (wide && evidence & 64 == 0 || status[1] & 0x4000 == 0x4000) && status[2] & 0x08008000 == 0x8000 &&
            (evidence & 1 == 0 || status[0] & 0x4000 == 0)
        let ioOK = eventReadout ? ([72,74].contains(registerWrites-(completionLatch ? 1 : 0)) && registerReads >= 222 &&
            (8...UInt64((5*eventRecords+1)*8)).contains(v[PXIeLinkCount]) && v[PXIeLinkCount]%8==0 && busMasterWindowUS < 50000) : wave ? ([79,81].contains(registerWrites-(split ? PXIeLiveGrants-1 : 0)) && registerReads >= 200 &&
            transferredBytes == UInt64(pairWindow ? PXIePairBufferWindow:eightWindow ? PXIeEightWindowBytes:largeWindow ? PXIeLargeWindowBytes:bulkWindow ? PXIeBulkWindowBytes : doubleWindow ? PXIeDoubleWindowBytes : stream ? PXIeStreamWindowBytes : PXIeWaveBytes) && busMasterWindowUS < 50000) : stamp ? ((79...84).contains(registerWrites) && registerReads >= 300 &&
            [8,16,24,32,40].contains(v[PXIeLinkCount]) && busMasterWindowUS < 50000) :
            (registerWrites == (wide ? 57 : 54) && registerReads >= (wide ? 149 : 136) && transferredBytes == 0)
        verified = step == 12 && fault == 0 && v[PXIeLinkStatus] == 0 && v[PXIeLinkFault] == 0 &&
            lo(PXIeLinkFlags) == (wide ? 0xeff : 0x2ff) && hi(PXIeLinkFlags) == 1 &&
            prepared == (wide ? 3 : 2) && completed == prepared && beforeStopMask == 65535 &&
            afterStopMask == 65535 && Self.proof(evidence,wide: wide) && engineOK &&
            lo(PXIeLinkControls) & 0x0e008003 == 2 && fetchPolls > 0 && stopPolls > 0 &&
            ioOK &&
            busMasterWindowUS <= elapsedUS && (lo(PXIeLinkStreams) == 0x40402 || (wave || rearmed || liveHandoff) && lo(PXIeLinkStreams) == 0x402) &&
            (hi(PXIeLinkStreams) & ~0x40000) == 0x402
        dmaTransferVerified = (stamp || wave) && verified
    }
}
