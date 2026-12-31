import Foundation

/// Bytes are raw little-endian words from one board slot. A successful
/// transfer does not establish the ADC format or the physical channel.
struct DMAWave: Encodable {
    let card: String
    let registryID: String
    let record: Int
    let slotStartBytes: Int
    let dma: DMALink
    let verified: Bool
    let transferVerified: Bool
    let internalPatternVerified: Bool
    let normalADC: Bool
    let signed10Aligned: Bool
    let calibrated = false
    let timebaseVerified = false
    let channelMappingVerified = false
    let transferLimit: Int
    let descriptorBytes,inputBufferBytes:Int
    let slotOffsetBytes: Int
    let flags: Int
    let route: [String]
    let packet: [Int]
    let credits: [Int]
    let primePolls: Int
    let firstSeekState: String
    let seekPolls: Int
    /// Present only for a marked active ring window. No register value
    /// is substituted for either of the two successful confirmations.
    let deferredSeek: Bool?
    let transferPolls: Int
    let resetPolls: Int
    let firstCount: Int
    let observedBytes: Int
    let changedWords64: Int
    let streamState: [String]
    let memoryState: [String]
    let gate: [String]
    let engineState: String
    private(set) var rawWords16: [UInt16]
    private(set) var sha256: String?

    /// Keep the evidence in the manifest and the samples in their binary file.
    func metadata(sha256:String) -> Self {
        var copy=self
        copy.rawWords16=[]
        copy.sha256=sha256
        return copy
    }
    let distinctWords: Int
    let shortestPeriodWords: Int?
    let testEncoding: String?

    /// Single policy shared by the command exit code and the next-slot check.
    /// The generic decoder also accepts other pattern encodings for offline tests.
    var payloadQualified: Bool {
        guard verified && transferVerified else { return false }
        if normalADC { return signed10Aligned && distinctWords>=2 && !internalPatternVerified }
        // Four 11-group lanes always repeat after 44 words. When their
        // phases interleave, the flattened sequence can repeat earlier.
        // pattern() checks every word against its own lane, including tails.
        return internalPatternVerified && testEncoding=="signed10Left" &&
            [11,22,44].contains(shortestPeriodWords ?? 0)
    }

    static func published(_ p: [String:Int], record: Int = 1) -> Bool {
        guard (1...PXIeRecordSegments).contains(record) else { return false }
        func key(_ name: String) -> String { record==1 ? name : "Second"+name }
        return p[key("WaveReady")]==1 && p[key("WaveFailure")]==0 && p[key("WaveRestored")]==1 &&
            p[key("WavePrepared")]==3 && p[key("WaveCompleted")]==3 && p[key("WaveDMA")]==0xeff &&
            p[key("WaveStopped")]==65535 && p[key("WaveFlags")]==4095 && p[key("WaveRoute")]==1 &&
            p[key("WaveChanged")]==PXIeWaveBytes/8 && p[key("WaveBytes")]==PXIeWaveBytes && (p[key("WaveReads")] ?? 0)>=200 &&
            [79,81].contains(p[key("WaveWrites")] ?? 0) && DMALink.proof(p[key("WaveEvidence")] ?? 0,wide:true)
    }

    static func canRead(_ boards:[[String:Int]], card:String, record:Int) -> Bool {
        guard boards.count==2, let board=["A","B"].firstIndex(of:card),
              (1...PXIeRecordSegments).contains(record) else { return false }
        let next=board*PXIeRecordSegments+record-1
        for (i,p) in boards.enumerated() {
            for slot in 1...PXIeRecordSegments {
                if i*PXIeRecordSegments+slot-1<next {
                    guard published(p,record:slot) else { return false }
                } else {
                    let prefix=slot==1 ? "Wave" : "SecondWave"
                    guard !p.keys.contains(where:{$0.hasPrefix(prefix)}) else { return false }
                }
            }
        }
        return true
    }

    static func period(_ words: [UInt16]) -> Int? {
        guard words.count>=4 else { return nil }
        for n in 1...min(128,words.count/3) {
            if (n..<words.count).allSatisfy({words[$0]==words[$0-n]}) { return n }
        }
        return nil
    }

    static func pattern(_ words: [UInt16]) -> String? {
        // Require all four subsequences and all complete and partial
        // cycles to agree. No searching for a short matching subwindow.
        guard [PXIeWaveBytes/2,PXIeStreamWindowBytes/2,PXIeDoubleWindowBytes/2,PXIeBulkWindowBytes/2,PXIeLargeWindowBytes/2,PXIeEightWindowBytes/2,PXIePairBufferWindow/2].contains(words.count) else { return nil }
        let symbols = Set(words)
        guard symbols.count==2 else { return nil }
        for (name,shift,xor) in [("offset10",0,0),("offset10Left",6,0),
                                 ("signed10",0,512),("signed10Left",6,512)] {
            let excursion=UInt16((341 ^ xor)<<shift)
            let base=UInt16((1023 ^ xor)<<shift)
            guard symbols==[excursion,base] else { continue }
            for lane in 0..<4 {
                let indices = (0..<11).filter({words[$0*4+lane]==excursion})
                guard indices.count==1 else { return nil }
                for i in stride(from: lane,to: words.count,by: 4) {
                    guard (words[i]==excursion)==(i/4%11==indices[0]) else { return nil }
                }
            }
            return name
        }
        return nil
    }

    init(card: String, id: String, link: [UInt64], details v: [UInt64], record: Int = 1,
         normal: Bool = PXIeRecordNormalADC==1, split: Bool=false, stream: Bool=false, routedSeek:Int?=nil,
         ring:Bool=false, depth:Bool=false, records:Int=2, read: (Int) throws -> [UInt64]) throws {
        try self.init(card:card,id:id,link:link,details:v,record:record,normal:normal,split:split,
                      stream:stream,routedSeek:routedSeek,ring:ring,depth:depth,records:records,unpack:{ limit in
            var raw=[UInt16]()
            raw.reserveCapacity(limit/2)
            for selector in PXIeWaveFirst...(stream ? PXIeStreamLast : PXIeWaveLast) {
                let words = try read(selector+(record-1)*PXIeWaveSelectorStride)
                guard words.count==PXIeWaveScalars else { throw ScopeError("Incomplete buffer block") }
                for value in words {
                    guard value != Self.canary(at:raw.count*2) else { throw ScopeError("Transfer buffer still contains a full-word canary") }
                    raw.append(UInt16(truncatingIfNeeded:value))
                    raw.append(UInt16(truncatingIfNeeded:value>>16))
                    raw.append(UInt16(truncatingIfNeeded:value>>32))
                    raw.append(UInt16(truncatingIfNeeded:value>>48))
                }
            }
            return raw
        })
    }

    /// A complete frame already belongs to the host. No new IOKit calls
    /// or fabricated selectors are necessary to verify its payload.
    init(archive bytes:Data, card:String, id:String, link:[UInt64], details:[UInt64],
         record:Int=1, stream:Bool, routedSeek:Int?=nil, ring:Bool=false,
         depth:Bool=false, records:Int=2, doubleWindow:Bool=false, bulkWindow:Bool=false, pairWindow:Bool=false, jointWindow:Bool=false,fleetWindow:Bool=false) throws {
        let completed = bulkWindow && !ring && stream && depth && [2,4,8,16].contains(records) &&
                        routedSeek != nil && !jointWindow
        guard !pairWindow || (completed && records==2),
              !(bulkWindow && doubleWindow), (!(doubleWindow || bulkWindow) || completed ||
              (ring && stream && !depth && records==2 && routedSeek==nil && record==1)),
              bytes.count==(pairWindow ? PXIePairBufferWindow:bulkWindow ? PXIeBulkWindowBytes:doubleWindow ? PXIeDoubleWindowBytes:stream ? PXIeStreamWindowBytes:PXIeWaveBytes) else {
            throw ScopeError("Incomplete buffer block")
        }
        try self.init(card:card,id:id,link:link,details:details,record:record,normal:true,split:false,
                      stream:stream,routedSeek:routedSeek,ring:ring,depth:depth,records:records,doubleWindow:doubleWindow,bulkWindow:bulkWindow,
                      pairWindow:pairWindow,jointWindow:jointWindow,fleetWindow:fleetWindow,unpack:{ limit in
            try Self.unpackFrame(bytes,limit:limit)
        })
    }

    /// The start of each DMA word is a multiple of eight. For j in
    /// 0...7, i+j == i^j and (i+j)>>8 == i>>8. Broadcast the first
    /// byte then XOR the lane numbers to reproduce all eight guards.
    static func canary(at i:Int) -> UInt64 {
        let low=UInt64(UInt8(truncatingIfNeeded:0x79 ^ i ^ (i>>8)))
        return low * 0x0101010101010101 ^ 0x0706050403020100
    }

    static func unpackFrame(_ bytes:Data,limit:Int) throws -> [UInt16] {
        guard bytes.count==limit,limit==PXIePairBufferWindow || limit==PXIeEightWindowBytes || limit==PXIeLargeWindowBytes || limit==PXIeBulkWindowBytes || limit==PXIeDoubleWindowBytes || limit==PXIeStreamWindowBytes || limit==PXIeWaveBytes else {
            throw ScopeError("Incomplete buffer block")
        }
        return try bytes.withUnsafeBytes { (source:UnsafeRawBufferPointer) in
            for i in stride(from:0,to:limit,by:8) {
                let word=UInt64(littleEndian:source.loadUnaligned(fromByteOffset:i,as:UInt64.self))
                guard word != canary(at:i) else { throw ScopeError("Transfer buffer still contains a full-word canary") }
            }
            var result=[UInt16](repeating:0,count:limit/2)
            result.withUnsafeMutableBytes { $0.copyMemory(from:source) }
            #if _endian(big)
            for i in result.indices {result[i]=UInt16(littleEndian:result[i])}
            #endif
            return result
        }
    }

    /// The raw words remain bit-exact. An aligned 10-bit stream needs
    /// only 1024 bits of scratch space to count distinct symbols.
    static func properties(_ words:[UInt16]) -> (aligned:Bool,distinct:Int) {
        var present=[UInt64](repeating:0,count:16)
        for word in words {
            guard word&63==0 else {return (false,Set(words).count)}
            present[Int(word>>12)] |= UInt64(1) << ((word>>6)&63)
        }
        return (true,present.reduce(0) {$0+$1.nonzeroBitCount})
    }

    // One validator for transfer evidence. The stream reader also checks
    // the on-wire words directly, without building a second array of codes.
    private struct Transfer {
        let dma:DMALink
        let ready:Bool
        let descriptorBytes,limit,slot,offset:Int
    }

    private static func transfer(card:String,id:String,link:[UInt64],details v:[UInt64],record:Int,
                                 normal:Bool,split:Bool,stream:Bool,routedSeek:Int?,ring:Bool,depth:Bool,
                                 records:Int,doubleWindow:Bool,bulkWindow:Bool,pairWindow:Bool=false,jointWindow:Bool,fleetWindow:Bool=false,largeWindow:Bool=false,eightWindow:Bool=false,turn:UInt32?=nil,resident:Bool=false) throws -> Transfer {
        guard !resident || (records==1 && depth && bulkWindow && !pairWindow && !jointWindow &&
              !fleetWindow && !largeWindow && routedSeek != nil && turn==nil),
              !pairWindow || (bulkWindow && !largeWindow && !eightWindow && depth && !jointWindow && !ring && records==2 && turn==nil),
              !eightWindow || largeWindow,!largeWindow || (bulkWindow && ring && turn != nil && !jointWindow && !depth),
              !(bulkWindow && doubleWindow),!(bulkWindow || doubleWindow) ||
              (ring && records==2) ||
              (bulkWindow && depth && !jointWindow && (resident || [2,4,8,16].contains(records)))
        else { throw ScopeError("Incomplete buffer block") }
        guard records==2 || ([1,4,8,16].contains(records) && routedSeek != nil && !ring && normal && !split)
        else {throw ScopeError("Invalid waveform segment count")}
        let large=ring || routedSeek != nil
        let slotSpan=resident ? PXIeDeepGroups*8:ring ? PXIeRingStride : routedSeek != nil ? 2*PXIeCrossStride/records : (stream ? PXIeStreamStride : PXIeRecordStride)
        let seekShift=large ? PXIeCrossSeekShift+records.trailingZeroBitCount-1 : 16
        let slotMask=large ? records-1 : 255
        let descriptorBytes=pairWindow || eightWindow ? PXIeEightBufferBytes:largeWindow ? PXIeLargeBufferBytes:bulkWindow ? PXIeBulkBufferBytes:PXIeWaveBufferBytes
        let transferLimit=pairWindow ? PXIePairBufferWindow:eightWindow ? PXIeEightWindowBytes:largeWindow ? PXIeLargeWindowBytes:bulkWindow ? PXIeBulkWindowBytes:doubleWindow ? PXIeDoubleWindowBytes:stream ? PXIeStreamWindowBytes : PXIeWaveBytes
        let d=try DMALink(card:card,id:id,values:link,wide:true,wave:true,split:split,stream:stream,doubleWindow:doubleWindow,bulkWindow:bulkWindow,largeWindow:largeWindow,eightWindow:eightWindow,pairWindow:pairWindow)
        func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded:v[i])) }
        func hi(_ i: Int) -> Int { Int(v[i]>>32) }
        guard v.count==PXIeWaveScalars, (1...records).contains(record), lo(0)<=4095,
              !ring || (stream && !split && normal && routedSeek==nil && record==1),
              !depth || (stream && !ring && routedSeek != nil),
              routedSeek==nil || (stream==depth && !split && normal && routedSeek==(hi(0)>>seekShift)*128),
              (hi(0)>>8)&slotMask==record-1, (hi(0)>>seekShift)*128<=slotSpan-transferLimit, hi(0)&255<=1, lo(5)<=512,
              !jointWindow || (depth && records==4 && !doubleWindow && !split && normal),
              !fleetWindow || (depth && [2,4,8,16].contains(records) && !jointWindow && !pairWindow &&
                               !doubleWindow && !split && normal &&
                               transferLimit==(bulkWindow ? PXIeBulkWindowBytes:PXIeStreamWindowBytes)),
              lo(6)&0x7fff<=256, lo(6)&0x8000==0 || ((ring || jointWindow || fleetWindow || resident) && lo(6)&0x7fff>=2),
              lo(11)<=1024, hi(11)<=transferLimit/8, hi(12)<=512,
              lo(15)==transferLimit, hi(15)==descriptorBytes
        else { throw ScopeError("Waveform DMA report length or count mismatch") }
        let slotOffsetBytes=(hi(0)>>seekShift)*128
        if let turn {
            let mode=Int32(eightWindow ? PXIeSweep8M:largeWindow ? PXIeSweep2M:PXIeSweep512K)
            guard bulkWindow,ring,turn<PXIeSweepCount(mode),
                  slotOffsetBytes==PXIeSweepAt(turn,mode).seek else {
                throw ScopeError("High-speed DMA wrap address disagrees with capture progress")
            }
        } else if bulkWindow && ring && (slotOffsetBytes%PXIeBulkBlockBytes != 0 ||
                          slotOffsetBytes/PXIeBulkBlockBytes>=PXIeBulkMaxCount) {
            throw ScopeError("Invalid high-speed DMA read position")
        }
        if doubleWindow && (slotOffsetBytes%PXIeDoubleBlockBytes != 0 ||
                            slotOffsetBytes/PXIeDoubleBlockBytes>=PXIeDoubleCount) {
            throw ScopeError("Invalid wide-window DMA read position")
        }
        let routeOK = [0,4096].contains(lo(1)) && hi(1)==4096 && lo(2)==4096 && hi(2)==lo(1) &&
            d.registerWrites==(lo(1)==0 ? 81 : 79)+(split ? PXIeLiveGrants-1 : 0)
        let packetOK = [0,512].contains(lo(3)) && lo(3)==lo(4) && (hi(3)==512 || hi(3)==0 && lo(3)==0)
        let creditOK = lo(7)==0 && hi(7)==transferLimit && lo(9)+hi(9)<=transferLimit &&
            lo(10)==0 && hi(4)==0 && hi(10)==transferLimit && hi(11)==transferLimit/8
        let streamOK = (hi(5) & ~0x40000)==0x401 && (lo(8)&0x470f)==0x101 &&
            (hi(8)&0x470f)==0x101 && (lo(12) & ~0x40000)==0x402 && (hi(14)&0x0c008fff)==1
        let seekStates = split ? [0x13,0xd3] : [0x13,0x93,0xd3]
        let stateOK = lo(5)>0 && lo(6)&0x7fff>0 && lo(11)>0 && hi(12)>0 &&
            seekStates.contains(lo(6)>>16) && seekStates.contains(hi(6)) && [0x13,0xd3].contains(lo(14)) && lo(13)==0x9999c010 && hi(13)==lo(13)
        let ready = d.verified && lo(0)==4095 && hi(0)&255==1 && routeOK && packetOK && creditOK && streamOK && stateOK
        return Transfer(dma:d,ready:ready,descriptorBytes:descriptorBytes,limit:transferLimit,
                        slot:(record-1)*slotSpan,offset:slotOffsetBytes)
    }

    /// Every 64-bit canary has different low six bits in its four lanes.
    /// Thus a complete alignment check also excludes every intact canary.
    /// Three different codes rule out the two-symbol test pattern. Streams
    /// with fewer codes still undergo the full pattern check, including tails.
    static func normalRingCodes(_ bytes:Data) throws -> Bool {
        let size=bytes.count
        guard size==PXIeStreamWindowBytes || size==PXIeDoubleWindowBytes || size==PXIeBulkWindowBytes || size==PXIeLargeWindowBytes || size==PXIeEightWindowBytes
        else {return false}
        return try bytes.withUnsafeBytes { (src:UnsafeRawBufferPointer) in
            var bits:UInt64=0
            for i in stride(from:0,to:size,by:8) {
                bits |= src.loadUnaligned(fromByteOffset:i,as:UInt64.self)
            }
            guard UInt64(littleEndian:bits)&0x003f003f003f003f==0 else {return false}
            let a=src.loadUnaligned(as:UInt16.self)
            var b=a
            for i in stride(from:2,to:size,by:2) {
                let v=src.loadUnaligned(fromByteOffset:i,as:UInt16.self)
                if a != v {
                    if b==a {b=v}
                    else if b != v {return true}
                }
            }
            guard a != b else {return false}
            return try Self.pattern(Self.unpackFrame(bytes,limit:size))==nil
        }
    }

    static func checkDeep(_ bytes:Data,card:String,id:String,link:[UInt64],details:[UInt64],offset:Int) throws -> Int {
        let t=try transfer(card:card,id:id,link:link,details:details,record:1,normal:true,split:false,
                           stream:true,routedSeek:offset,ring:false,depth:true,records:1,
                           doubleWindow:false,bulkWindow:true,jointWindow:false,resident:true)
        guard t.ready,t.slot==0,t.offset==offset,bytes.count==t.limit,try normalRingCodes(bytes)
        else {throw ScopeError("Deep Buffer DMA state or sample code verification failed")}
        return t.dma.busMasterWindowUS
    }

    static func checkRing(_ bytes:Data,card:String,id:String,link:[UInt64],details:[UInt64],
                          offset:Int,doubleWindow:Bool,bulkWindow:Bool,largeWindow:Bool=false,eightWindow:Bool=false,turn:UInt32?=nil) throws -> (masterUS:Int,wait:Int?) {
        let t=try transfer(card:card,id:id,link:link,details:details,record:1,normal:true,split:false,
                           stream:true,routedSeek:nil,ring:true,depth:false,records:2,
                           doubleWindow:doubleWindow,bulkWindow:bulkWindow,jointWindow:false,largeWindow:largeWindow,eightWindow:eightWindow,turn:turn)
        guard t.ready,t.slot==0,t.offset==offset,bytes.count==t.limit,try normalRingCodes(bytes)
        else {throw ScopeError("Stream window DMA state or sample code verification failed")}
        let seeks=Int(details[6]&0xffff)
        return (t.dma.busMasterWindowUS,seeks&0x8000==0 ? nil:seeks&0x7fff)
    }

    private init(card:String,id:String,link:[UInt64],details v:[UInt64],record:Int,
                 normal:Bool,split:Bool,stream:Bool,routedSeek:Int?,ring:Bool,depth:Bool,
                 records:Int,doubleWindow:Bool=false,bulkWindow:Bool=false,pairWindow:Bool=false,jointWindow:Bool=false,fleetWindow:Bool=false,unpack:(Int) throws -> [UInt16]) throws {
        let t=try Self.transfer(card:card,id:id,link:link,details:v,record:record,normal:normal,split:split,
                                stream:stream,routedSeek:routedSeek,ring:ring,depth:depth,records:records,
                                doubleWindow:doubleWindow,bulkWindow:bulkWindow,pairWindow:pairWindow,jointWindow:jointWindow,fleetWindow:fleetWindow)
        let d=t.dma,ready=t.ready
        descriptorBytes=t.descriptorBytes
        inputBufferBytes=t.descriptorBytes
        transferLimit=t.limit
        slotStartBytes=t.slot
        slotOffsetBytes=t.offset
        func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded:v[i])) }
        func hi(_ i: Int) -> Int { Int(v[i]>>32) }
        func hex(_ i: Int) -> String { String(format:"0x%08X",UInt32(i)) }
        self.card=card
        self.record=record
        registryID=id
        dma=d
        flags=lo(0)
        route=[lo(1),hi(1),lo(2),hi(2)].map(hex)
        packet=[lo(3),hi(3),lo(4)]
        credits=[lo(7),hi(7),lo(9),lo(10),hi(4)]
        primePolls=lo(5)
        seekPolls=lo(6)&0x7fff
        deferredSeek=lo(6)&0x8000==0 ? nil:true
        firstSeekState=hex(lo(6)>>16)
        transferPolls=lo(11)
        resetPolls=hi(12)
        firstCount=hi(9)
        observedBytes=hi(10)
        changedWords64=hi(11)
        streamState=[hi(5),lo(8),hi(8),lo(12)].map(hex)
        memoryState=[hi(6),lo(14)].map(hex)
        gate=[lo(13),hi(13)].map(hex)
        engineState=hex(hi(14))
        let raw=ready ? try unpack(transferLimit):[]
        rawWords16=raw
        let proof=Self.properties(raw)
        distinctWords=proof.distinct
        shortestPeriodWords=Self.period(raw)
        testEncoding=distinctWords==2 ? Self.pattern(raw):nil
        transferVerified=ready && raw.count==transferLimit/2
        internalPatternVerified=testEncoding != nil
        normalADC=normal
        signed10Aligned=transferVerified && proof.aligned
        verified=transferVerified && (normal ?
            signed10Aligned && distinctWords>=2 && !internalPatternVerified : internalPatternVerified)
    }

    func data() throws -> Data {
        guard transferVerified, rawWords16.count==transferLimit/2 else {
            throw ScopeError("Waveform transfer failed verification or retained no raw data")
        }
        #if _endian(little)
        return rawWords16.withUnsafeBytes { Data($0) }
        #else
        return rawWords16.map(\.littleEndian).withUnsafeBytes { Data($0) }
        #endif
    }
}

/// An active-slot window has no completed record or timestamp packet.
/// The three bracketing samples use the same ARM-relative host clock.
struct LiveWindow: Encodable {
    struct Position: Encodable {
        let beforeUS, afterUS, rawBytes, completedRecords, state: Int
    }
    struct Grant: Encodable {
        let amount, cumulative, beginUS, endUS, remaining, polls: Int
    }
    let grants: [Grant]
    let pass:Int
    let completedGrants:Int
    let creditVerified:Bool
    let card, registryID: String
    let wave: DMAWave
    let error, stage, flags, elapsedUS, registerReads, registerWrites: Int
    let fault, states, streamStates, memory, masks, controls, eventRoute, counters: [Int]
    let ratio, stateMask, statePolls, idlePolls, serialPolls, configPolls, status: Int
    let adc, clock, referenceRouteCommands, triggerMask: Int
    let baseline: [UInt64]
    let previousStopped, stoppedPosition, stablePosition, freshBytes, freshStartUS, freshEndUS:Int
    let freshVerified:Bool
    let beforeTransferUS, afterTransferUS: Int
    let writeProgress: [Position]
    let progressVerified, driverVerified, verified: Bool
    let continuousVerified=false
    let synchronized=false
    let calibrated=false

    static func canRead(_ boards:[[String:Int]], card:String, pass:Int) -> Bool {
        guard boards.count==2, let target=["A","B"].firstIndex(of:card),
              (1...PXIeLivePasses).contains(pass) else { return false }
        for (index,board) in boards.enumerated() {
            for n in 1...PXIeLivePasses {
                let prefix=n==1 ? "Live" : "Repeat"
                if n<pass || n==pass && index<target {
                    guard published(board,prefix:prefix) else { return false }
                } else if board.keys.contains(where:{ $0.hasPrefix(prefix) }) { return false }
            }
        }
        return true
    }

    static func published(_ p:[String:Int],prefix:String="Live") -> Bool {
        let values=["Ready":1,"Failure":0,"Flags":0x7c7f,"State":5,"Idle":1,
                    "Observed":PXIeLiveSamples,"Ratio":PXIeLiveDivisor,"Progress":1,
                    "Issued":PXIeLiveGrants,"CompletedGrants":PXIeLiveGrants,"Payload":1,"DMA":0xeff,"DMAFailure":0,"Stopped":65535,
                    "Completed":3,"Prepared":3,"Bytes":PXIeWaveBytes,"Restored":1]
        guard let initial=p[prefix+"Initial"], let fresh=p[prefix+"Fresh"], let stable=p[prefix+"Stable"],
              (64..<20800).contains(fresh), (20800..<262144).contains(stable),
              initial==0 || (prefix=="Repeat" && p["LiveStable"]==initial) else { return false }
        return values.allSatisfy { p[prefix+$0.key]==$0.value }
            && (100...2304).contains(p[prefix+"Reads"] ?? 0) && (60...1120).contains(p[prefix+"Writes"] ?? 0)
    }

    init(wave:DMAWave, meta v:[UInt64], timing t:[UInt64], progress p:[UInt64], credits c:[UInt64], cursor u:[UInt64], pass:Int=1, previous:Int=0) throws {
        func low(_ z:UInt64)->Int { Int(UInt32(truncatingIfNeeded:z)) }
        func high(_ z:UInt64)->Int { Int(z>>32) }
        func pair(_ z:UInt64)->[Int] { [low(z),high(z)] }
        guard v.count==16, t.count==16, p.count==16, c.count==16,
              u.count==16, u[1]<=UInt32.max, u[4...].allSatisfy({$0==0}),
              low(c[0])<=PXIeLiveGrants, high(c[0])<=low(c[0]), c[(1+3*PXIeLiveGrants)...].allSatisfy({$0==0}),
              low(v[0])<=20, high(v[0])<=10, high(v[1])<=1, low(v[1])<=32767,
              low(v[2])<=2304, high(v[2])<=1120, low(v[7])<=128,
              pair(t[6])==[PXIeRecordPoints,PXIeRecordStride], pair(t[7])==[PXIeLiveDivisor,4160],
              low(p[0])<=PXIeLiveSamples, high(p[0])<=1, low(p[12])<=1, high(p[12])==PXIeLiveNormalADC,
              pair(p[11])==[64+PXIeWaveBytes+4096,5000], (1...PXIeLivePasses).contains(pass), p[13]==UInt64(pass), p[14...].allSatisfy({$0==0})
        else { throw ScopeError("Report read during capture has an invalid length, version or boundary") }
        self.pass=pass
        self.wave=wave
        card=wave.card
        registryID=wave.registryID
        error=low(v[0]); stage=high(v[0]); flags=low(v[1]); driverVerified=high(v[1])==1
        registerReads=low(v[2]); registerWrites=high(v[2]); elapsedUS=low(v[3])
        fault=pair(v[4]); states=pair(v[5])+pair(v[6]); statePolls=low(v[7]); stateMask=high(v[7])
        counters=(8...11).map { low(v[$0]) }
        status=low(v[12]); ratio=high(v[12]); masks=pair(v[14]); streamStates=pair(v[15])
        controls=pair(t[0]); eventRoute=pair(t[1])+[low(t[2])]; memory=pair(v[13])+[high(t[2])]
        adc=low(t[3]); clock=high(t[3]); idlePolls=low(t[4]); serialPolls=high(t[4]); configPolls=low(t[5])
        referenceRouteCommands=low(t[8])>>12; triggerMask=high(t[8]); baseline=Array(t[14...15])
        beforeTransferUS=low(p[1]); afterTransferUS=high(p[1])
        let amounts=[8192,8448]
        var chunks=[Grant]()
        var total=0, previousUS=beforeTransferUS, previousPoll=0
        completedGrants=high(c[0])
        var allValid=completedGrants==amounts.count
        for i in 0..<low(c[0]) {
            let k=1+3*i
            let g=Grant(amount:low(c[k]),cumulative:high(c[k]),beginUS:low(c[k+1]),
                        endUS:high(c[k+1]),remaining:low(c[k+2]),polls:high(c[k+2]))
            total+=amounts[i]
            allValid = allValid && g.amount==amounts[i] && g.cumulative==total && g.remaining==0 &&
                previousUS<=g.beginUS && g.beginUS<=g.endUS && g.endUS<=afterTransferUS &&
                previousPoll<g.polls && g.polls<=1024
            chunks.append(g)
            previousUS=g.endUS; previousPoll=g.polls
        }
        grants=chunks
        creditVerified=allValid && total==wave.observedBytes && previousPoll==wave.transferPolls &&
            wave.firstCount+wave.credits[2]<=amounts[0]
        var observed=[Position]()
        var progress=low(p[0])==PXIeLiveSamples
        for i in 0..<low(p[0]) {
            let index=2+3*i
            guard p[index+2]<=16 else { throw ScopeError("Invalid capture state") }
            let s=Position(beforeUS:low(p[index]),afterUS:high(p[index]),rawBytes:low(p[index+1]),
                           completedRecords:high(p[index+1]),state:Int(p[index+2]))
            progress = progress && s.state==5 && s.completedRecords==0 && s.rawBytes>=low(p[11]) &&
                s.rawBytes<PXIeRecordStride-4096 && s.beforeUS<=s.afterUS && s.afterUS<5000
            if let last=observed.last {
                progress = progress && last.rawBytes<s.rawBytes && last.afterUS<=s.beforeUS
            }
            observed.append(s)
        }
        writeProgress=observed
        progressVerified = progress && observed[1].afterUS<=beforeTransferUS && beforeTransferUS<=afterTransferUS
            && afterTransferUS<=observed[2].beforeUS && high(p[0])==1
        previousStopped=low(u[0]); stoppedPosition=high(u[0]); stablePosition=low(u[1])
        freshStartUS=low(u[2]); freshEndUS=high(u[2]); freshBytes=low(u[3])
        let matchesPrevious=previous==previousStopped && (pass==1 ? previous==0 : (20800..<262144).contains(previous))
        let baselineOK=matchesPrevious && (baseline[0]==0 || baseline[0]==UInt64(previousStopped)) && baseline[1]==0
        freshVerified=progressVerified && baselineOK && freshStartUS<=freshEndUS && freshEndUS<=observed[0].beforeUS &&
            (64..<20800).contains(freshBytes) && high(u[3])==0 &&
            stablePosition==stoppedPosition && stablePosition>=observed[2].rawBytes && stablePosition<262144
        let countsOK=progressVerified && v[8]==UInt64(observed[1].rawBytes) && v[9]==0 &&
            v[10]==UInt64(observed[2].rawBytes) && v[11]==0 && freshVerified
        let totalReads=92+4*PXIeLiveSamples+statePolls+idlePolls+serialPolls+configPolls
        let totalWrites=48+PXIeLiveSamples+2*(statePolls+idlePolls)
        let ioOK=totalReads==registerReads && totalWrites==registerWrites && serialPolls>=4 && idlePolls>=3 &&
            statePolls>=PXIeLiveSamples && configPolls>=4 && elapsedUS>=afterTransferUS && high(v[3])==0
        let recovered=controls[0]==controls[1] && [0,4].contains(controls[0]) &&
            eventRoute[0]==eventRoute[2] && [0,2].contains(eventRoute[0]) && eventRoute[1]==16 &&
            masks==[65535,65535] && memory.prefix(2)==[0xd3,0] && [0x13,0xd3].contains(memory[2]) &&
            adc==0x8e0 && clock==0x80000440 && streamStates.allSatisfy { $0 & ~0x40000 == 0x402 }
        let timingOK=states[0]==1 && (states[1]==3 || states[1]==5) && states[2]==5 && states[3]==1 &&
            [32,40].contains(stateMask) && ratio==PXIeLiveDivisor && status&256==0 &&
            low(t[8])==0xf004 && triggerMask==0 && high(t[9])==0
        verified = driverVerified && error==0 && stage==10 && flags==0x7c7f && v[4]==0 &&
            countsOK && ioOK && recovered && timingOK && creditVerified && low(p[12])==1 &&
            wave.payloadQualified && wave.normalADC==(PXIeLiveNormalADC==1) && wave.record==1 && wave.slotOffsetBytes==0
    }
}
