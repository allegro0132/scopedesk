import Foundation

/// An unscaled Topaz event. The fields are not Mac time or calibrated seconds.
struct TopazEvent: Codable, Equatable {
    let raw: String
    let tag: Int
    let kind: String
    let value61: String
    init(_ word: UInt64) {
        let index = Int(word >> 61)
        tag = index
        raw = String(format: "0x%016llX", word)
        value61 = String(word & 0x1fffffffffffffff)
        kind = ["DataPathTrig","DataPathTrig","StartOrAdvTrig","RefTrig",
                "StopCount","TDC","DataPathTrig","SyncTrig"][index]
    }
}

struct DMAStamp: Encodable {
    let card: String
    let registryID: String
    let dma: DMALink
    let verified: Bool
    let waveformDMAVerified = false
    let synchronizationVerified = false
    let fineTimingVerified = false
    let dataPathTick: String?
    let hostWindowUS: [UInt64]
    let tdcWordPresent: Bool
    let limitBytes = 40
    let primePolls: Int
    let primedStatus: String
    let beforeGrant: Int?
    let afterGrant: Int?
    let firstAfterPulse: Int?
    let lastAfterPulse: Int?
    let gateStatus: [String]
    let routeStatus: [String]
    let pulseEngine: String
    let pulseEvidence: Int
    let flags: Int
    let originalTiming: String
    let originalEvent: String
    let originalPacket: String
    let packetReadback: String
    let descriptorBytes = 64
    let sourceRead: String
    let streamStatus: [String]
    let fifoStatus: [String]
    let remainingBytes: Int?
    let observedBytes: Int
    let changedWords: Int
    let fifoReads: Int
    let fifoWrites: Int
    let forcedFIFO: Bool
    let prefixBytes: Int
    let committedBeforeTrigger: Int
    let transferPolls: Int
    let resetPolls: Int
    let events: [TopazEvent]

    static func published(_ p: [String: Int]) -> Bool {
        p["StampFailure"] == 0 && p["StampReady"] == 1 && p["StampRestored"] == 1 &&
        [30687,30719,32735,32767].contains(p["StampFlags"] ?? 0) && p["StampDMA"] == 0xeff && p["StampRoute"] == 1 &&
        p["StampPrepared"] == 3 && p["StampCompleted"] == 3 && p["StampStopped"] == 65535 &&
        (p["StampReads"] ?? 0) >= 300 && (79...84).contains(p["StampWrites"] ?? 0) &&
        [8,16,24,32,40].contains(p["StampBytes"] ?? 0) && DMALink.proof(p["StampEvidence"] ?? 0, wide:true)
    }

    init(card: String, id: String, link: [UInt64], details v: [UInt64], trace t: [UInt64]) throws {
        let d = try DMALink(card: card,id: id,values: link,wide: true,stamp: true)
        guard v.count == PXIeStampScalars, t.count == PXIeStampScalars,
              t.dropFirst(10).allSatisfy({$0==0}), UInt32(truncatingIfNeeded:t[1])<=512,
              t[5]>>32<=1023 else { throw ScopeError("Invalid timestamp report length") }
        hostWindowUS=[t[8],t[9]]
        func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded:v[i])) }
        func hi(_ i: Int) -> Int { Int(v[i]>>32) }
        func hex(_ i: Int) -> String { String(format:"0x%08X",UInt32(i)) }
        guard hi(PXIeStampStatus) <= 1, lo(PXIeStampStatus) < 32768,
              lo(PXIeStampPolls) <= 1024, [0,8,0x808].contains(hi(PXIeStampPolls)), hi(PXIeStampReset) <= 512, lo(PXIeStampFIFO) <= 96,
              hi(PXIeStampFIFO) <= 5, lo(PXIeStampCount) <= 40, hi(PXIeStampCount) <= 5,
              v[PXIeStampLast] == link[PXIeLinkFault]
        else { throw ScopeError("Timestamp report is out of bounds or disagrees with the stop record") }
        self.card=card
        registryID=id
        dma=d
        flags=lo(PXIeStampStatus)
        forcedFIFO=flags&32 != 0
        originalTiming=hex(lo(PXIeStampModes))
        originalEvent=hex(hi(PXIeStampModes))
        originalPacket=hex(lo(PXIeStampLimits))
        sourceRead=hex(lo(PXIeStampSource))
        packetReadback=hex(hi(PXIeStampSource))
        streamStatus=[lo(PXIeStampActive),hi(PXIeStampActive),lo(PXIeStampReset)].map(hex)
        fifoStatus=[lo(PXIeStampArm),hi(PXIeStampArm),lo(PXIeStampDone),hi(PXIeStampDone)].map(hex)
        let left = hi(PXIeStampLimits)
        remainingBytes=left==Int(UInt32.max) ? nil : left
        observedBytes=lo(PXIeStampCount)
        changedWords=hi(PXIeStampCount)
        fifoReads=lo(PXIeStampFIFO)
        fifoWrites=hi(PXIeStampFIFO)
        prefixBytes=hi(PXIeStampPolls)&255
        committedBeforeTrigger=hi(PXIeStampPolls)>>8
        transferPolls=lo(PXIeStampPolls)
        resetPolls=hi(PXIeStampReset)
        func a(_ i:Int) -> Int { Int(UInt32(truncatingIfNeeded:t[i])) }
        func b(_ i:Int) -> Int { Int(t[i]>>32) }
        func known(_ v:Int) -> Int? { v==Int(UInt32.max) ? nil : v }
        primePolls=a(1)
        primedStatus=hex(b(1))
        beforeGrant=known(a(2))
        afterGrant=known(b(2))
        firstAfterPulse=known(a(3))
        lastAfterPulse=known(b(3))
        gateStatus=[hex(a(4)),hex(b(4))]
        routeStatus=[a(6),b(6),a(7),b(7)].map(hex)
        pulseEngine=hex(a(5))
        pulseEvidence=b(5)
        let words = Array(v[PXIeStampWord0...PXIeStampWord3]) + [t[0]]
        let num = flags&1024 == 0 ? 0 : changedWords
        guard words.dropFirst(num).allSatisfy({$0==0}) else {
            throw ScopeError("Data found outside the valid timestamp range")
        }
        events=words.prefix(num).map(TopazEvent.init)
        let fresh=events.dropFirst(prefixBytes/8)
        let path=fresh.filter { $0.tag==1 }
        let tdc=fresh.filter { $0.tag==5 }
        tdcWordPresent=tdc.count==1
        let prior=prefixBytes==0 ? UInt64(0) : (events.first?.tag==1 ? UInt64(events.first?.value61 ?? "") : nil)
        let tick=UInt64(path.first?.value61 ?? "") ?? 0
        let ordered=(prefixBytes==0 || (prior ?? 0)>0) && tick > (prior ?? UInt64.max)
        let eventOK=path.count==1 && tdc.count<=1 && fresh.count==path.count+tdc.count &&
            ordered && tdcWordPresent == (flags&2048 != 0)
        dataPathTick=eventOK ? String(tick) : nil
        let counterOK = [8,16,24,32,40].contains(observedBytes) && left == limitBytes-observedBytes &&
            d.transferredBytes == UInt64(observedBytes) && num*8 == observedBytes
        let sourceOK = [0,4].contains(lo(PXIeStampModes)) && [0,2].contains(hi(PXIeStampModes)) &&
            [0,16].contains(lo(PXIeStampLimits)) && lo(PXIeStampSource) == 2 &&
            (hi(PXIeStampSource)==16 || hi(PXIeStampSource)==0 && lo(PXIeStampLimits)==0) &&
            (lo(PXIeStampActive)&0x470f)==0x101 && (hi(PXIeStampActive)&0x470f)==0x101 &&
            (lo(PXIeStampReset) & ~0x40000) == 0x402 && lo(PXIeStampArm) == 0x60202004 &&
            hi(PXIeStampArm) == 0x60202005 && [0x60202006,0x60202007].contains(lo(PXIeStampDone)) &&
            hi(PXIeStampDone) == 0x60202004 && fifoReads == 96 && fifoWrites == (forcedFIFO ? 5 : 4)
        let traceOK = t[8]>0 && t[9]>=t[8] && t[9]-t[8]<50000 && primePolls>0 && b(1) & ~0x40000 == 0x401 && a(2)==0 &&
            [32,40].contains(b(2)) && b(2)>=limitBytes-prefixBytes &&
            a(3)<=limitBytes-prefixBytes && a(3)>=b(3) && a(3)%8==0 && b(3)==left &&
            a(4)==0x9999c010 && b(4)==a(4) && a(5)&0x0c008fff==2
        let routeOK = [0,0x2000].contains(a(6)) && b(6)==0x2000 && a(7)==0x2000 && b(7)==a(6)
        let expectedWrites = 79 + (a(6) == 0 ? 2 : 0) + (forcedFIFO ? 1 : 0) + (lo(PXIeStampModes) == 4 ? 2 : 0)
        verified = d.verified && routeOK && traceOK && counterOK && sourceOK && d.registerWrites == expectedWrites &&
            hi(PXIeStampStatus) == 1 && [30687,30719,32735,32767].contains(flags) && transferPolls > 0 && resetPolls > 0 &&
            streamStatus.last == d.streamStates.last && !words.contains(UInt64.max) &&
            eventOK
    }
}

struct DMARecovery: Encodable {
    let card = "A"
    let registryID: String
    let error: String?
    let verified: Bool
    let initialMode: String
    let finalMode: String
    let engineState: String
    let beforeMask: Int
    let afterMask: Int
    let registerReads: Int
    let registerWrites: Int
    let pciRestored: Bool
    let lastOffset: String
    let lastValue: String
    let busMasterRequested = false

    init(id: String, _ v: [UInt64]) throws {
        let faults = ["none","target","busy","decode","identity","channel","mode",
                      "address","clear","revert","confirm","command"]
        func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded:v[i])) }
        func hi(_ i: Int) -> Int { Int(v[i]>>32) }
        func hex(_ a: Int) -> String { String(format:"0x%08X",UInt32(a)) }
        guard v.count == PXIeRecoveryScalars, faults.indices.contains(lo(0)), hi(0) <= 1,
              lo(1) <= 65535, hi(1) <= 65535, lo(3) <= 84, hi(3) <= 3, hi(4) == 0,
              v[6] <= 1 else { throw ScopeError("Invalid cold-state cleanup result") }
        registryID = id
        error = lo(0)==0 ? nil : faults[lo(0)]
        initialMode=hex(lo(2))
        finalMode=hex(hi(2))
        beforeMask=lo(1)
        afterMask=hi(1)
        registerReads=lo(3)
        registerWrites=hi(3)
        engineState=hex(lo(4))
        lastOffset=hex(lo(5))
        lastValue=hex(hi(5))
        pciRestored=v[6]==1
        let previous = (lo(2)==0x1999c010 && lo(4)&0x8000 != 0 && registerWrites==3 && registerReads==84)
        let cleared = (lo(2)==0x19990010 && lo(4)&0x8000 != 0 && registerWrites==2 && registerReads==83)
        let clean = (lo(2)==0x19990010 && registerWrites==0 && registerReads==80)
        verified = hi(0)==1 && lo(0)==0 && pciRestored && beforeMask==65535 && afterMask==65535 &&
            hi(2)==0x19990010 && (previous || cleared || clean) && (lo(4)&0x08000fff)==2 &&
            lo(5)==0x448 && hi(5)==1
    }
}
