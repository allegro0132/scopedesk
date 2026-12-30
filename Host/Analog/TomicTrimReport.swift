import Foundation

/// Signed-host evidence from the retained UserClient response. A resolved
/// table alone cannot produce a successful hardware adjustment report.
struct TomicTrimReport: Codable, Equatable {
    let card, registryID, tableSHA256: String
    let meta: [UInt64]

    static let cache = "adc-trim-cache"
    static func command(_ name: String) -> String { "adc-trim-" + name.lowercased() + "-once" }
    static var invalid: ScopeError { ScopeError("ADC trim readback disagrees with the board, calibration table or driver state") }

    init(profile: TomicProfile, meta: [UInt64]) throws {
        guard meta.count == 16, meta[0] == UInt64(PXIeStampAPI), meta[0] == profile.api,
              meta[1] != 0, "0x"+String(meta[1],radix:16) == profile.registryID else { throw Self.invalid }
        card=profile.card
        registryID=profile.registryID
        tableSHA256=profile.sha256
        self.meta=meta
    }
    private func lo(_ index:Int) -> Int { Int(UInt32(truncatingIfNeeded:meta[index])) }
    private func hi(_ index:Int) -> Int { Int(meta[index] >> 32) }
    var stage:Int { meta.count == 16 ? hi(2) : -1 }
    var failure:Int { meta.count == 16 ? lo(2) : -1 }
    var passed:Bool { failure == 0 && hi(5) & 0x200000 != 0 }
    var published:[String:Int] {
        guard meta.count==16 else { return [:] }
        return ["TrimFailure":failure, "TrimStage":stage, "TrimFlags":lo(5),
                "TrimBefore":(hi(5)>>8)&15, "TrimAfter":(hi(5)>>16)&15, "TrimApplied":(hi(5)>>12)&15,
                "TrimStatus":hi(6), "TrimWrites":lo(3), "TrimRestored":(hi(5)>>20)&1,
                "TrimReady":(hi(5)>>21)&1]
    }

    enum Bank { case before, requested, active }
    func value(_ bank: Bank, _ i:Int) -> TomicConverterTrim? {
        guard meta.count==16, (0..<4).contains(i) else { return nil }
        let code:Int
        switch bank {
        case .before: code=lo(8+i)
        case .active: code=hi(8+i)
        case .requested: code=lo(12+i)
        }
        guard code < 1<<30 else { return nil }
        return .init(adc:i,offset:code&1023,gain:(code>>10)&1023,phase:code>>20)
    }
    func verified(against profile:TomicProfile) -> Bool {
        guard passed, stage==6, card==profile.card, registryID==profile.registryID, tableSHA256==profile.sha256,
              meta[0]==profile.api, profile.api>=0x51600057, meta[1] != 0,
              "0x"+String(meta[1],radix:16)==registryID, lo(5)==0x6003,
              hi(5)&0xffffff00==0x3fff00, hi(5)&255<=4, lo(6)==28, hi(7)==1024,
              (8...516).contains(hi(6)), lo(7)==46+hi(6), lo(3)==212+3*hi(6),
              (500..<100000).contains(lo(4)), (258+4*hi(6)...2600).contains(hi(4)),
              hi(3)==hi(4)+92+lo(7), hi(3)<=3072 else { return false }
        for i in 0..<4 {
            guard let expected=profile.converter(i), value(.requested,i)==expected, value(.active,i)==expected,
                  value(.before,i) != nil, hi(12+i)>>4==0xa87 else { return false }
        }
        return !(0..<4).allSatisfy { lo(12+$0)==0 } && !(0..<4).allSatisfy { lo(12+$0)==0x3fffffff }
    }
    static func published(_ p:[String:Int]) -> Bool {
        guard p["ProbeVersion",default:0]>=92,
                  p["TrimFailure"]==0, p["TrimStage"]==6, p["TrimReady"]==1,
                  p["TrimFlags"]==0x6003, p["TrimRestored"]==1, p["TrimBefore"]==15,
                  p["TrimAfter"]==15, p["TrimApplied"]==15, let n=p["TrimStatus"],
                  (8...516).contains(n), p["TrimWrites"]==212+3*n else { return false }
        return true
    }

    /// Supports the optional baseline path only before the first trim.
    /// Never allow a partial pair or a failed attempt to silently fall back.
    static func count(_ pair:[[String:Int]]) -> Int? {
        guard pair.count==2 else { return nil }
        var accepted=0
        for (i,p) in pair.enumerated() where p.keys.contains(where: { $0.hasPrefix("Trim") }) {
            guard accepted==i, published(p) else {return nil}
            accepted+=1
        }
        if accepted>0 {
            for p in pair {
                guard p["CalReady"]==1, p["CalMatched"]==63, p["CalRestored"]==1,
                      p["ProbeVersion"]==pair[0]["ProbeVersion"], p["PCICommand"]==0,
                      !p.keys.contains(where:{ key in
                        p.hasLiveActivity(key) || ["Record","Events","Listen","Cross","Depth","Preview","Response","Ring","Stream","Tick"].contains(where:key.hasPrefix)
                      }) else { return nil }
                if accepted<2 && p.keys.contains(where:{ $0.hasPrefix("Analog") || $0.hasPrefix("Edge") || $0.hasPrefix("Fast") }) {
                    return nil
                }
            }
        }
        return accepted
    }
    static func usable(_ profile:TomicProfile) -> Bool {
        let lanes=(0..<4).compactMap { profile.converter($0) }
        guard lanes.count==4 else { return false }
        let codes=lanes.flatMap { [$0.offset,$0.gain,$0.phase] }
        return codes.contains { $0 != 0 } && codes.contains { $0 != 1023 }
    }
    static func next(_ pair:[[String:Int]]) -> String? {
        guard let n=count(pair), n<2, pair.allSatisfy({ p in
            p["ProbeVersion",default:0]>=92 && p["ProbeVersion"]==pair[0]["ProbeVersion"] &&
            p["ADCIdentifier"]==0x41c && p["AlignADC"]==0x8e0
        }), let first=AnalogTest.next(pair), first.0 == .front && first.1=="A" else { return nil }
        return n==0 ? "A" : "B"
    }
}
