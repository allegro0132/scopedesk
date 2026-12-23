import Foundation
import CryptoKit

/// An immutable selection. Opening another page revalidates the whole file
/// and checks its identity, so an export cannot mix different captures.
struct CapturePage {
    let url: URL
    let codes: CaptureCodes
    let waveform: Waveform?
    let record: Int
    let capacity: Int
    var summary: CaptureSummary { codes.summary }
    var first: UInt64 { codes.first }
    var count: Int { codes.samples.values.first?.count ?? 0 }
    var samples: UInt64 {
        summary.header.settings.mode == .finite ?
            UInt64(summary.header.settings.samples) : summary.samplesPerChannel
    }
    var number: UInt64 { first/UInt64(capacity)+1 }
    var pages: UInt64 { (samples-1)/UInt64(capacity)+1 }

    init(url: URL, record: Int=1, page: UInt64=1, capacity: Int=Waveform.maxSamples,
         matching expectedDigest: String?=nil) throws {
        guard page>0, (1...Waveform.maxSamples).contains(capacity) else {
            throw ScopeError("Invalid page number or window size")
        }
        let (offset,overflow)=(page-1).multipliedReportingOverflow(by:UInt64(capacity))
        guard !overflow else { throw ScopeError("Page number out of range") }
        let next=try CaptureArchive.raw(url,record:record,first:offset,limit:capacity)
        let summary=next.summary
        guard let selected=summary.selectedTrigger, selected.record==record,
              expectedDigest == nil || expectedDigest==summary.sha256 else {
            throw ScopeError("Recording file changed. Reopen it")
        }
        let size=summary.header.settings.mode == .finite ?
            UInt64(summary.header.settings.samples) : summary.samplesPerChannel
        guard offset<size, !next.samples.isEmpty,
              next.samples.values.allSatisfy({ UInt64($0.count)==min(size-offset,UInt64(capacity)) }) else {
            throw ScopeError("Incomplete record window")
        }
        self.url=url
        self.codes=next
        self.record=record
        self.capacity=capacity
        self.waveform=summary.header.scales == nil ? nil : try next.calibrated()
    }

    func selecting(record: Int, page: UInt64) throws -> Self {
        guard (1...summary.records).contains(record), page>0, page<=pages else {
            throw ScopeError("Record or page number out of range")
        }
        return try Self(url:url,record:record,page:page,capacity:capacity,matching:summary.sha256)
    }
}
/// Four parallel 16-bit positions per group. The NI timing model gives a
/// coarse index and an optional TDC phase. This estimate is not calibrated.
struct RecordPosition {
    let firstGroup: Int
    let coarseGroup: Int
    let hasTDC: Bool
    let seekBytes: Int
    let divisor: Int
    let groups = 2048
    var referenceGroup: Int { firstGroup+1024 }
    var discardBefore: Int { firstGroup-seekBytes/8 }

    fileprivate init(checked w:CrossWindow,layout:ReferenceLayout) {
        firstGroup=w.firstGroup; coarseGroup=w.firstGroup
        hasTDC=false; divisor=layout.divisor; seekBytes=w.seekBytes
    }

    init(start: UInt64, reference: UInt64, sync: UInt64, tdc: UInt64?, stop: UInt64, divisor: Int, waiting: Bool=false) throws {
        let error=ScopeError("Segment timestamp, stop count or divisor disagrees with the DMA window")
        guard divisor==1 || divisor==125, start>0, reference>start, sync==reference,
              reference<UInt64(1)<<61, stop<=4096 else { throw error }
        if let tdc {
            guard (tdc>>12)>=reference, (tdc>>12)-reference<UInt64(128*divisor),
                  tdc < UInt64(1)<<61 else { throw error }
        } else if !waiting { throw error }
        hasTDC=tdc != nil
        if waiting {
            guard UInt64(128*divisor)...UInt64(4096*divisor) ~= reference-start else { throw error }
        } else {
            guard reference-start==UInt64(128*divisor+31), stop==(divisor==1 ? 298 : 265)
            else { throw error }
        }
        self.divisor=divisor
        let clocks=Int(reference-start)
        coarseGroup=clocks*8/divisor-1024
        if let tdc { firstGroup=(clocks*16+Int((tdc>>8)&15))/(divisor*2)-1024 }
        else { firstGroup=coarseGroup }
        seekBytes=firstGroup/16*128
        guard coarseGroup/16*128==seekBytes, seekBytes+16640<=Int(stop)*64,
              discardBefore>=0, discardBefore+groups<=2080 else { throw error }
    }
}

/// One verified raw window. Decoding never opens a device or follows file
/// names supplied by JSON. The companion files have canonical names.
struct DMAWindow {
    private struct Report: Decodable {
        struct Board: Decodable {
            let registryID:String?
            let wave: Entry?
            let secondWave: Entry?
            let record: Timing?
            let recordEvents: Events?
            let activeWindow: Active?
            let repeatWindow: Active?
            let streamBlocks: Stream?
        }
        struct Stream: Decodable {
            struct Point: Decodable,Equatable {
                let state,beforeUS,afterUS,rawBytes,completedRecords,status:Int
                func valid(_ end:Int,_ span:Int) -> Bool {
                    state==5 && completedRecords==0 && (0...0xffff_ffff).contains(status) && status&256==0 &&
                        beforeUS>=0 && beforeUS<=afterUS && afterUS<end && (64..<(span-4096)).contains(rawBytes)
                }
            }
            struct Window:Decodable {
                let index,beginUS,endUS:Int
                let before,after:Point
                let wave:Entry
            }
            let verified,driverVerified,normalADC,calibrated,synchronized,timebaseVerified:Bool
            let card,sha256,tailSHA256:String
            let entered,completed,matched,divisor,stoppedPosition,stablePosition,retainedBytes,groups,overlapBytes:Int
            let biasChannel:Int?
            let biasMidpointCommanded:Bool?
            let fresh:Point
            let windows:[Window]
            let startupPolls, cursorPolls: Int?

            func decode(_ version:Int,card name:String,raw:URL,tail:URL) throws -> ([Int16],[Int]) {
                let bad=ScopeError("Stream write pointer, data window or file verification mismatch")
                guard (62...306).contains(version) else { throw bad }
                let step=version==62 ? 16384 : 30720
                let end=version>=66 ? 1300000 : version>=64 ? 95000 : version==62 ? 20000 : 25000
                let n=version>=66 ? 264 : version>=64 ? 16 : 4
                let span=version>=66 ? 16777216 : version>=64 ? 1048576 : 262144
                if version>=67 {
                    guard let startupPolls,(1...128).contains(startupPolls),cursorPolls==n+1 else { throw bad }
                }
                if (64...65).contains(version) { guard biasChannel==version-64,biasMidpointCommanded==true else { throw bad } }
                else if biasChannel != nil || version>=66 && biasMidpointCommanded != false { throw bad }
                guard name==card,verified,driverVerified,normalADC==(version>62),!calibrated,!synchronized,!timebaseVerified,
                      entered==n,completed==n,matched==n-1,windows.count==n,divisor==1250,
                      overlapBytes==256,retainedBytes==step*n,groups==retainedBytes/8,
                      stoppedPosition==stablePosition,stablePosition<span,fresh.valid(end,span),fresh.rawBytes<step+4416 else { throw bad }
                func hash(_ payload:Data) -> String {
                    SHA256.hash(data:payload).map { String(format:"%02x",$0) }.joined()
                }
                var bytes=try boundedFile(raw,maxMiB:version>=66 ? 8 : 1)
                let suffix=try boundedFile(tail,maxMiB:1)
                guard bytes.count==retainedBytes, suffix.count==256, hash(bytes)==sha256,
                      hash(suffix)==tailSHA256 else { throw bad }
                bytes.append(suffix)
                var positions=[Int]()
                var last=fresh
                for (i,w) in windows.enumerated() {
                    let b=w.before,a=w.after,e=w.wave
                    guard w.index==i,b.valid(end,span),a.valid(end,span),
                          (i==0 ? b.rawBytes>last.rawBytes && b.beforeUS>=last.afterUS : b==last),
                          b.rawBytes>=(i+1)*step+4416,b.rawBytes<a.rawBytes,
                          b.afterUS<=w.beginUS,w.beginUS<w.endUS,w.endUS<=a.beforeUS,
                          e.card==name,e.record==1,e.verified==true,e.transferVerified==true,
                          e.normalADC==normalADC,e.internalPatternVerified == !normalADC,e.signed10Aligned==true,
                          e.slotStartBytes==0,e.slotOffsetBytes==i*step,e.inputBufferBytes==65536,
                          e.observedBytes==step+256,e.sha256==hash(bytes[(i*step)..<((i+1)*step+256)])
                    else { throw bad }
                    positions.append(b.rawBytes)
                    last=a
                }
                guard stablePosition>=last.rawBytes else { throw bad }
                positions.append(last.rawBytes)
                let codes=try DMAWindow.decodeCodes(bytes)
                guard Set(codes).count>1, DMAWindow.matchesPattern(codes) != normalADC else { throw bad }
                return (Array(codes.prefix(retainedBytes/2)),positions)
            }
        }
        struct Active: Decodable {
            struct Position: Decodable {
                let state, beforeUS, afterUS, rawBytes, completedRecords: Int
            }
            struct Grant: Decodable {
                let amount, cumulative, remaining, beginUS, endUS, polls: Int
            }
            let grants:[Grant]?
            let pass:Int?
            let freshVerified:Bool?
            let freshBytes, freshStartUS, freshEndUS, stoppedPosition, stablePosition, previousStopped:Int?
            let baseline:[UInt64]?
            let creditVerified:Bool?
            let completedGrants:Int?
            let verified, revalidatedOffline, driverVerified, progressVerified: Bool?
            let continuousVerified, synchronized: Bool?
            let triggerMask, ratio, beforeTransferUS, afterTransferUS: Int?
            let writeProgress: [Position]?
            let wave: Entry?

            func positions(_ version: Int, card: String, pass expected: Int) throws -> [Int] {
                let error=ScopeError("Slot, time or progress disagrees with the read during capture")
                guard version>=51, (version<54 ? expected==1 : pass==expected), driverVerified==true, progressVerified==true,
                      revalidatedOffline==true, continuousVerified==false, synchronized==false,
                      verified==(version != 51 || card != "A"), ratio==250, triggerMask==0,
                      let p=writeProgress,p.count==3,let begin=beforeTransferUS,let end=afterTransferUS,
                      p[1].afterUS<=begin, begin<=end, end<=p[2].beforeUS else { throw error }
                for (i,s) in p.enumerated() {
                    guard s.state==5, s.completedRecords==0, (20800..<258048).contains(s.rawBytes),
                          s.beforeUS>=0, s.beforeUS<=s.afterUS, s.afterUS<5000,
                          i==0 || p[i-1].rawBytes<s.rawBytes && p[i-1].afterUS<=s.beforeUS
                    else { throw error }
                }
                if version>=55 {
                    guard freshVerified==true, let fresh=freshBytes, (64..<20800).contains(fresh),
                          let a=freshStartUS, let b=freshEndUS, a>=0,a<=b,b<=p[0].beforeUS,
                          let previous=previousStopped,(expected==1 ? previous==0 : (20800..<262144).contains(previous)),
                          baseline==[0,0] || baseline==[UInt64(previous),0],
                          let stable=stablePosition, stable==stoppedPosition,
                          stable>=p[2].rawBytes, stable<262144 else { throw error }
                }
                if version>=53 {
                    let amounts=version==53 ? [8192,8192,256] : [8192,8448]
                    guard let chunks=grants, creditVerified==true, completedGrants==amounts.count,
                          chunks.map(\.amount)==amounts else { throw error }
                    var bytes=0, last=begin, polls=0
                    for chunk in chunks {
                        bytes+=chunk.amount
                        guard chunk.cumulative==bytes, chunk.remaining==0,
                              chunk.beginUS>=last, chunk.endUS>=chunk.beginUS, chunk.endUS<=end,
                              chunk.polls>polls, chunk.polls<=1024 else { throw error }
                        last=chunk.endUS; polls=chunk.polls
                    }
                    guard bytes==wave?.observedBytes, polls==wave?.transferPolls else { throw error }
                }
                return p.map(\.rawBytes)
            }
        }
        struct Events: Decodable {
            let verified: Bool?
            let segments: [Segment]?
        }
        struct Segment: Decodable {
            let record: Int
            let start, reference, sync, stopCount: String
            let tdc: String?
            func position(_ divisor: Int, waiting: Bool) throws -> RecordPosition {
                guard let a=UInt64(start),let b=UInt64(reference),let c=UInt64(sync),
                      let e=UInt64(stopCount), waiting == (tdc == nil) else { throw ScopeError("Invalid event count format") }
                let phase=tdc.flatMap { UInt64($0) }
                guard tdc==nil || phase != nil else { throw ScopeError("Invalid fine timestamp word format") }
                return try RecordPosition(start:a,reference:b,sync:c,tdc:phase,stop:e,divisor:divisor,waiting:waiting)
            }
        }
        struct Timing: Decodable {
            let source: String?
            let recordStrideBytes: Int?
            let divisor: Int?
            let verified: Bool?
            let biasChannel: Int?
            let biasApplied: Bool?
            let softwareReference: Bool?
            let referencePulseCount: Int?
            let referenceRouteCommands: Int?
        }
        struct Entry: Decodable {
            let registryID:String?
            let card: String?
            let record: Int?
            let slotStartBytes: Int?
            let slotOffsetBytes: Int?
            let inputBufferBytes: Int?
            let sha256: String?
            let verified: Bool?
            let transferVerified: Bool?
            let internalPatternVerified: Bool?
            let observedBytes: Int?
            let transferPolls: Int?
            let testEncoding: String?
            let normalADC: Bool?
            let signed10Aligned: Bool?
        }
        let probeVersion: Int
        let cards: [String:Board]
        let sharedReference:SharedPlayback?
        let mode,referenceSource:String?
        let round:Int?
        let synchronized,timebaseVerified,calibrated:Bool?
    }

    let manifest: URL
    let digest: Data
    let card: String
    let record: Int
    let available: [String]
    let values: [Int16]
    let transferBytes: Int
    let sha256: String
    let position: RecordPosition?
    let version: Int
    let pattern: Bool
    let biasChannel: Int?
    let activeProgress: [Int]?
    let activePass: Int?
    private(set) var sharedIntervalDelta:Int64? = nil
    var streamBlockCount: Int? { activeProgress.flatMap { $0.count>3 ? $0.count-1 : nil } }
    var inputBiasGroups: [[Int]]? {
        guard !pattern else { return nil }
        if sharedIntervalDelta != nil && position?.divisor==1250 {return [[0,2],[1,3]]}
        if streamBlockCount != nil && (63...306).contains(version) { return [[0,2],[1,3]] }
        return ((58...61).contains(version) || version>=69 && position?.divisor==1) ? [[0,1],[2,3]] : nil
    }
    var label: String { card + (streamBlockCount != nil ? "S" : (activePass==nil ? String(record) : (activePass==1 ? "L" : "R"))) }

    private static func decodeCodes(_ data:Data) throws -> [Int16] {
        try data.withUnsafeBytes { bytes in
            try (0..<(data.count/2)).map { i in
                let v=Int16(littleEndian:bytes.loadUnaligned(fromByteOffset:i*2,as:Int16.self))
                guard v & 63 == 0 else { throw ScopeError("Expected a left-aligned 10-bit code") }
                return v >> 6
            }
        }
    }

    private static func matchesPattern(_ codes:[Int16]) -> Bool {
        guard codes.count>=44 else { return false }
        return (0..<4).allSatisfy { lane in
            let column=Swift.stride(from:lane,to:codes.count,by:4).map { codes[$0] }
            let phases=(0..<11).filter { column[$0] == -171 }
            return phases.count==1 && column.indices.allSatisfy { column[$0]==($0%11==phases[0] ? -171 : 511) }
        }
    }

    private static func checkedShared(_ shared:SharedPlayback,_ report:Report,_ choices:[String],
                                      _ key:String,_ manifest:URL,_ digest:Data,
                                      raw:(String)throws->Data) throws -> Self {
        let version=report.probeVersion
        let bad=ScopeError("Shared-trigger waveforms, positions or board IDs do not match")
        guard version>=80, report.mode=="finite",report.round==1,
              report.synchronized==false,report.timebaseVerified==false,report.calibrated==false,
              report.referenceSource=="PXI_Clk10",report.cards.count==2,choices==["A1","A2","B1","B2"]
        else {throw bad}
        let t=try shared.checked()
        let layout=ReferenceLayout.forVersion(version)
        guard shared.pair.a.layout==layout,shared.pair.b.layout==layout else {throw bad}
        var result:Self?
        // Four small windows form a unit. Reject the set even when it is
        // a different board or record whose payload no longer matches.
        for k in choices {
            let n=String(k.prefix(1)),i=k.hasSuffix("2") ? 1 : 0
            let coordinate=(n=="A" ? t.windowsA : t.windowsB)[i]
            let id=(n=="A" ? shared.pair.a : shared.pair.b).registryID
            guard let b=report.cards[n],b.registryID==id,b.record==nil,b.recordEvents==nil,
                  b.activeWindow==nil,b.repeatWindow==nil,b.streamBlocks==nil,
                  let w=i==0 ? b.wave : b.secondWave,w.registryID==id,w.card==n,w.record==i+1,
                  w.slotStartBytes==i*layout.stride,w.slotOffsetBytes==coordinate.seekBytes,
                  w.inputBufferBytes==65536,w.observedBytes==16640,w.verified==true,w.transferVerified==true,
                  w.normalADC==true,w.signed10Aligned==true,w.internalPatternVerified==false,
                  let sha=w.sha256 else {throw bad}
            let bytes=try raw(k)
            guard bytes.count==16640,SHA256.hash(data:bytes).map({String(format:"%02x",$0)}).joined()==sha
            else {throw ScopeError("Shared-trigger data for \(k) disagrees with the report")}
            let codes=try decodeCodes(bytes)
            guard !matchesPattern(codes),Set(codes).count>1 else {throw bad}
            if k==key {
                let position=RecordPosition(checked:coordinate,layout:layout)
                let start=coordinate.discardBefore*4
                result=Self(manifest:manifest,digest:digest,card:n,record:i+1,available:choices,
                            values:Array(codes[start..<(start+8192)]),transferBytes:bytes.count,sha256:sha,
                            position:position,version:version,pattern:false,biasChannel:nil,
                            activeProgress:nil,activePass:nil,sharedIntervalDelta:t.intervalDifferenceBMinusA)
            }
        }
        guard let result else {throw bad}
        return result
    }

    /// A deep file carries the same complete set of short windows as a shared
    /// session. Use the same verifier even if the original directory is gone.
    static func depthAnchor(_ path:URL,_ content:Data,_ raw:[String:Data],_ label:String)
        throws -> (window:Self,registryID:String,stopBytes:Int) {
        let r=try JSONDecoder().decode(Report.self,from:content)
        let names=["A1","A2","B1","B2"]
        let bad=ScopeError("Deep record lacks full-rate dual-board reference data")
        guard raw.keys.sorted()==names,names.contains(label),(82...9999).contains(r.probeVersion),
              let shared=r.sharedReference else {throw bad}
        let w=try checkedShared(shared,r,names,label,path,Data(SHA256.hash(data:content))) { key in
            guard let d=raw[key] else {throw bad}
            return d
        }
        let packet=w.card=="A" ? shared.sourceEvents:shared.receiverEvents
        guard packet.segments.count==2,let id=r.cards[w.card]?.registryID,
              let stop=Int(packet.segments[w.record-1].stopCount),(1...PXIeCrossStride/64).contains(stop)
        else {throw bad}
        return (w,id,stop*64)
    }

    static func open(_ url: URL, selection: String?=nil, expectedDigest: Data?=nil) throws -> Self {
        let name=url.lastPathComponent
        guard url.isFileURL else { throw ScopeError("Open a local data file") }
        let parts=name.split(separator:"-",omittingEmptySubsequences:false)
        let bad=ScopeError("Select a vNN-session.json containing DMA data or the corresponding raw waveform from the same directory")
        guard let token=parts.first, token.first=="v", let version=Int(token.dropFirst()),
              (28...9999).contains(version), token=="v\(version)" else { throw bad }
        let base=url.deletingLastPathComponent()
        let file="v\(version)-session.json"
        let manifest=base.appendingPathComponent(file)
        let content=try boundedFile(manifest,maxMiB:4)
        let digest=Data(SHA256.hash(data:content))
        if let expectedDigest, digest != expectedDigest { throw ScopeError("Diagnostic report changed. Reopen it") }
        let report=try JSONDecoder().decode(Report.self,from:content)
        guard report.probeVersion==version else { throw bad }
        func rawName(_ key: String) -> String {
            if key.hasSuffix("S") { return "v\(version)-\(key.prefix(1))-blocks.raw" }
            if key.hasSuffix("R") { return "v\(version)-\(key.prefix(1))-repeat.raw" }
            if key.hasSuffix("L") { return "v\(version)-\(key.prefix(1))-stream.raw" }
            return "v\(version)-\(key.prefix(1))-wave\(key.hasSuffix("2") ? "2" : "").raw"
        }
        var choices=[String]()
        for (key,device) in report.cards where key=="A" || key=="B" {
            if device.streamBlocks?.verified==true { choices.append(key+"S") }
            if device.activeWindow?.wave?.verified==true { choices.append(key+"L") }
            if device.activeWindow?.wave?.verified==true && device.repeatWindow?.wave?.verified==true {
                choices.append(key+"R")
            }
            if device.wave?.verified==true { choices.append(key+"1") }
            if device.secondWave?.verified==true { choices.append(key+"2") }
        }
        choices.sort()
        let candidate=name==file ? (selection ?? choices.first) : choices.first { rawName($0)==name }
        guard let key=candidate, choices.contains(key), selection==nil || selection==key, let board=report.cards[String(key.prefix(1))] else { throw bad }
        if let shared=report.sharedReference {
            return try checkedShared(shared,report,choices,key,manifest,digest) { k in
                try boundedFile(base.appendingPathComponent(rawName(k)),maxMiB:1)
            }
        }
        if key.hasSuffix("S"),let stream=board.streamBlocks {
            let name=String(key.prefix(1))
            let (values,positions)=try stream.decode(version,card:name,raw:base.appendingPathComponent(rawName(key)),
                tail:base.appendingPathComponent("v\(version)-\(name)-tail.raw"))
            return Self(manifest:manifest,digest:digest,card:name,record:1,available:choices,values:values,
                        transferBytes:stream.retainedBytes,sha256:stream.sha256,position:nil,
                        version:version,pattern:!stream.normalADC,biasChannel:stream.biasChannel,activeProgress:positions,activePass:1)
        }
        let active=key.hasSuffix("L") ? board.activeWindow : (key.hasSuffix("R") ? board.repeatWindow : nil)
        let control=board.record
        guard active != nil || control?.verified==true else { throw bad }
        let card=String(key.prefix(1))
        let record=key.hasSuffix("2") ? 2 : 1
        let pass=key.hasSuffix("R") ? 2 : 1
        if pass==2 {
            guard board.activeWindow?.stablePosition==active?.previousStopped else { throw bad }
            guard try board.activeWindow?.positions(version,card:card,pass:1) != nil else { throw bad }
        }
        let positions=try active?.positions(version,card:card,pass:pass)
        guard let entry=active?.wave ?? (record==1 ? board.wave : board.secondWave),
              entry.card==card, entry.verified==true, entry.transferVerified==true,
              let size=entry.observedBytes, size==(version>=43 ? 16640 : version>=31 ? 4096 : 1024),
              let stride=(active != nil ? 262144 : control?.recordStrideBytes), (16384...1048576).contains(stride),
              (version<32 && record==1 || entry.record==record && entry.slotStartBytes==(record-1)*stride)
        else { throw bad }
        var position: RecordPosition?
        if active != nil {
            guard entry.record==1, entry.slotOffsetBytes==0, entry.inputBufferBytes==65536 else { throw bad }
        } else if version>=43 {
            guard let control, let div=control.divisor, stride==262144, board.recordEvents?.verified==true,
                  let segments=board.recordEvents?.segments,segments.count==2,
                  segments[record-1].record==record,entry.inputBufferBytes==65536 else { throw bad }
            let waiting=control.softwareReference==true
            guard !waiting || control.referencePulseCount==2 && control.referenceRouteCommands==15 else { throw bad }
            let p=try segments[record-1].position(div,waiting:waiting)
            guard entry.slotOffsetBytes==p.seekBytes else { throw bad }
            position=p
        }
        let payload=try boundedFile(base.appendingPathComponent(rawName(key)),maxMiB:1)
        guard payload.count==size,
              let sha=entry.sha256, sha==SHA256.hash(data:payload).map({String(format:"%02x",$0)}).joined()
        else { throw ScopeError("Raw DMA waveform does not match the SHA-256 digest in the report") }
        let codes=try decodeCodes(payload)
        let isPattern=entry.internalPatternVerified==true
        if isPattern {
            guard entry.testEncoding=="signed10Left", (active != nil ? [51,53].contains(version) : control?.source=="ADC internal test pattern")
            else { throw bad }
        } else {
            guard entry.normalADC==true, entry.signed10Aligned==true, (active != nil ? ![51,53].contains(version) : control?.source=="ADC normal")
            else { throw bad }
        }
        if active != nil {
            let validPattern=matchesPattern(codes)
            guard isPattern==validPattern, Set(codes).count>1 else { throw bad }
        }
        let selected: [Int16]
        if let p=position {
            selected=Array(codes[(4*p.discardBefore)..<(4*(p.discardBefore+p.groups))])
        } else if active != nil {
            // Display only the requested 2048 groups. The 256 bytes of
            // positioning allowance remain covered by the raw digest.
            selected=Array(codes.prefix(4*2048))
        } else { selected=codes }
        return Self(manifest:manifest,digest:digest,card:card,record:record,available:choices,values:selected,
                    transferBytes:size,sha256:sha,position:position,
                    version:version,pattern:isPattern,biasChannel:control?.biasApplied==true ? control?.biasChannel : nil,activeProgress:positions,activePass:active==nil ? nil : pass)
    }

    struct Summary: Encodable {
        struct Column: Encodable {
            let remainder: Int
            let low, high: Int
            let mean, sd: Double
        }
        let probeVersion: Int
        let card: String
        let record: Int
        let available: [String]
        let internalPattern: Bool
        let biasChannel: Int?
        let transferBytes: Int
        let wordCount: Int
        let firstSlotWord: Int
        let tdcWordPresent: Bool?
        let referenceIndexEstimate: Int?
        let divisor: Int?
        let activeProgress: [Int]?
        let activePass: Int?
        let streamBlockCount:Int?
        let inputBiasGroups:[[Int]]?
        let sharedIntervalDelta:Int64?
        let sharedTriggerVerified:Bool?
        let chronologicalOrderVerified=false
        let columns: [Column]
        let sha256: String
        let timebaseVerified = false
        let calibrated = false
        let channelMappingVerified = false
        let synchronizationVerified = false
    }

    var summary: Summary {
        let columns = Playback.dma(self).codeTraces.enumerated().map { index,t in
            Summary.Column(remainder:index,low:t.low,high:t.high,mean:t.mean,sd:t.sd)
        }
        return Summary(probeVersion:version,card:card,record:record,available:available,
                       internalPattern:pattern,biasChannel:biasChannel,transferBytes:transferBytes,
                       wordCount:values.count,firstSlotWord:4*(position?.firstGroup ?? 0),
                       tdcWordPresent:position?.hasTDC,referenceIndexEstimate:position == nil ? nil : 1024,
                       divisor:streamBlockCount != nil ? 1250 : activeProgress != nil ? 250 : position?.divisor,
                       activeProgress:activeProgress,activePass:activePass,streamBlockCount:streamBlockCount,
                       inputBiasGroups:inputBiasGroups,sharedIntervalDelta:sharedIntervalDelta,
                       sharedTriggerVerified:sharedIntervalDelta.map { _ in true },columns:columns,sha256:sha256)
    }

    func csv() -> Data {
        var text="card,record,word,code\n"
        let base=4*(position?.firstGroup ?? 0)
        for (i,v) in values.enumerated() { text += "\(card),\(record),\(i+base),\(v)\n" }
        return Data(text.utf8)
    }
}
/// Coordinates always refer to the selected raw page. A and B are
/// already aligned by relative trigger position when compared.
struct RawMarkers: Equatable {
    var first: Int
    var second: Int
    enum Handle { case first, second }

    static func initial(in range:Range<Int>) -> Self? {
        guard range.lowerBound>=0,!range.isEmpty else {return nil}
        let a=range.lowerBound+range.count/4
        let b=range.lowerBound+range.count/2+range.count/4
        return Self(first:a,second:min(range.upperBound-1,max(a+1,b)))
    }

    var interval:Range<Int> {
        min(first,second)..<(max(first,second)+1)
    }
    var distance:Int {second-first}

    func fitted(to range:Range<Int>) -> Self? {
        guard let fallback=Self.initial(in:range) else {return nil}
        guard range.contains(first) || range.contains(second) else {return fallback}
        let bounded={ (i:Int) in max(range.lowerBound,min(range.upperBound-1,i)) }
        return Self(first:bounded(first),second:bounded(second))
    }

    func nearest(_ point:Int) -> Handle {
        if first==second {return point<first ? .first:.second}
        return abs(first-point)<abs(second-point) ? .first:.second
    }

    static func index(_ x:Double,width:Double,in range:Range<Int>) -> Int? {
        guard width.isFinite,width>0,x.isFinite,range.lowerBound>=0,!range.isEmpty else {return nil}
        let frac=min(1,max(0,x/width))
        return range.lowerBound+Int((frac*Double(range.count-1)).rounded())
    }
}

struct CodeReading:Equatable {
    let first,second,low,high,count:Int
    let mean,rms:Double
    var delta:Int {second-first}
    var peakToPeak:Int {high-low}
}

struct CodeTrace {
    let name: String
    let data: [Int16]
    let low: Int
    let high: Int
    let mean: Double
    let sd: Double
    private static let block = 128
    private let extrema: [(Int,Int,Int64,Int64)]

    init(name: String,data: [Int16]) {
        self.name=name
        self.data=data
        self.low=Int(data.min() ?? 0)
        self.high=Int(data.max() ?? 0)
        var sum=0.0, square=0.0
        var blocks=[(Int,Int,Int64,Int64)]()
        var blockSum:Int64=0,blockPower:Int64=0
        var lo=0, hi=0
        for (i,value) in data.enumerated() {
            if i%Self.block==0 { lo=i;hi=i }
            if value<data[lo] { lo=i }
            if value>data[hi] { hi=i }
            let code=Int64(value)
            blockSum+=code
            blockPower+=code*code
            if (i+1)%Self.block==0 {
                blocks.append((lo,hi,blockSum,blockPower))
                blockSum=0
                blockPower=0
            }
            let x=Double(value)
            sum+=x
            square+=x*x
        }
        extrema=blocks
        let n=Double(max(1,data.count))
        mean=sum/n
        sd=sqrt(max(0,square/n-mean*mean))
    }

    /// Accumulate exact original samples, including both cursor positions.
    /// Reuse the plot's 128-sample blocks instead of its downsampled path.
    func reading(_ cursors: RawMarkers) -> CodeReading? {
        guard data.indices.contains(cursors.first),data.indices.contains(cursors.second) else {return nil}
        let range=cursors.interval
        var i=range.lowerBound
        var sum:Int64=0, square:Int64=0
        var lo=data[i],hi=data[i]
        while i<range.upperBound {
            if i%Self.block==0 && i+Self.block<=range.upperBound {
                let block=extrema[i/Self.block]
                lo=min(lo,data[block.0])
                hi=max(hi,data[block.1])
                sum+=block.2
                square+=block.3
                i+=Self.block
            } else {
                let code=data[i],x=Int64(code)
                lo=min(lo,code)
                hi=max(hi,code)
                sum+=x
                square+=x*x
                i+=1
            }
        }
        let n=Double(range.count)
        return CodeReading(first:Int(data[cursors.first]),second:Int(data[cursors.second]),
                           low:Int(lo),high:Int(hi),count:range.count,mean:Double(sum)/n,rms:sqrt(Double(square)/n))
    }

    /// For large pages retain the order of the extrema within every bin.
    /// Include first and last explicitly, even for a constant waveform.
    func displayIndices(_ visible: Range<Int>, columns: Int) -> [Int] {
        guard !visible.isEmpty, visible.lowerBound>=0, visible.upperBound<=data.count,
              columns>0 else { return [] }
        let bins=min(columns,visible.count)
        if bins >= (visible.count+1)/2 { return Array(visible) }
        var points=[visible.lowerBound]
        points.reserveCapacity(2*bins+2)
        var first=visible.lowerBound
        for n in 1...bins {
            let end=visible.lowerBound+visible.count*n/bins
            var lo=first, hi=first, index=first
            while index<end {
                if index%Self.block==0 && index+Self.block<=end {
                    let pair=extrema[index/Self.block]
                    if data[pair.0]<data[lo] { lo=pair.0 }
                    if data[pair.1]>data[hi] { hi=pair.1 }
                    index+=Self.block
                } else {
                    if data[index]<data[lo] { lo=index }
                    if data[index]>data[hi] { hi=index }
                    index+=1
                }
            }
            if min(lo,hi)>points.last! { points.append(min(lo,hi)) }
            if max(lo,hi)>points.last! { points.append(max(lo,hi)) }
            first=end
        }
        if visible.upperBound-1>points.last! { points.append(visible.upperBound-1) }
        return points
    }
}

/// Two independently checked DMA records of the same routed edge.
/// The reference defines a relative group axis only, without resampling.
struct SharedWindow {
    let a, b: DMAWindow
    let firstA, firstB, divisor: Int
    let delta: Int64

    init(_ url: URL, record: Int, expectedDigest: Data? = nil) throws {
        let error=ScopeError("Select corresponding segments from both boards with a verified shared trigger")
        guard (1...2).contains(record) else { throw error }
        let a=try DMAWindow.open(url,selection:"A\(record)",expectedDigest:expectedDigest)
        guard a.card=="A",a.record==record,let delta=a.sharedIntervalDelta,
              let left=a.position else {throw error}
        let b=try DMAWindow.open(a.manifest,selection:"B\(record)",expectedDigest:a.digest)
        guard b.card=="B",b.record==record,b.version==a.version,
              b.sharedIntervalDelta==delta,let right=b.position,
              left.divisor==right.divisor,!left.hasTDC,!right.hasTDC,
              a.values.count==8192,b.values.count==8192,
              a.inputBiasGroups==b.inputBiasGroups else {throw error}
        self.a=a; self.b=b; self.delta=delta
        firstA=left.firstGroup; firstB=right.firstGroup
        divisor=left.divisor
    }

    /// First four columns are from A, the remaining four from B.
    var traces:[CodeTrace] {
        Playback.dma(a).codeTraces + Playback.dma(b).codeTraces
    }

    static let header="record,relative_group,A_group,B_group,A_word_0,A_word_1,A_word_2,A_word_3,B_word_0,B_word_1,B_word_2,B_word_3\n"
    func csv(header:Bool = true) -> Data {
        var text=header ? Self.header : ""
        for i in 0..<2048 {
            text+="\(a.record),\(i-1024),\(firstA+i),\(firstB+i)"
            for j in 0..<4 { text+=",\(a.values[i*4+j])" }
            for j in 0..<4 { text+=",\(b.values[i*4+j])" }
            text+="\n"
        }
        return Data(text.utf8)
    }

    static func export(_ url:URL, to destination:URL) throws {
        let one=try Self(url,record:1)
        let two=try Self(one.a.manifest,record:2,expectedDigest:one.a.digest)
        var both=one.csv()
        both.append(two.csv(header:false))
        try both.write(to:destination,options:.withoutOverwriting)
    }
}

extension RingPage {
    var traces:[CodeTrace] {
        let labels=file.report.hasPairedColumns ?
            ["4n · Offset 0","4n+1 · Offset 1","4n+2 · Offset 0","4n+3 · Offset 1"]:["4n","4n+1","4n+2","4n+3"]
        return columns.indices.map {CodeTrace(name:labels[$0],data:columns[$0])}
    }
}

enum Playback {
    case stream(RingPage)
    case depth(DepthPage)
    var pagedCodes:Bool {if case .depth = self {return true};return isStream}
    var isStream:Bool {
        if case .stream = self {return true}
        return false
    }
    case paired(SharedWindow)
    case capture(CapturePage)
    case dma(DMAWindow)

    var suggestedName: String {
        switch self {
        case .depth(let p): return "v\(p.file.report.probeVersion)-\(p.label)-depth-page-\(p.number)"
        case .stream(let p): return "v\(p.file.report.probeVersion)-\(p.file.report.card)-stream-page-\(p.number)"
        case .paired(let pair): return "v\(pair.a.version)-AB\(pair.a.record)-codes"
        case .capture(let p): return "record-\(p.record)-page-\(p.number)"
        case .dma(let w): return "v\(w.version)-\(w.label)-codes"
        }
    }
    var title: String {
        switch self {
        case .depth(let p):
            return "v\(p.file.report.probeVersion) · \(p.label) · Full-rate deep record · Page \(p.number)/\(p.file.pages)"
        case .stream(let p):
            let r=p.file.report
            return "v\(r.probeVersion) · Board \(r.card) · Stream \(r.round) ÷\(String(r.divisor)) · Page \(p.number)/\(p.file.pages)"
        case .paired(let pair): return "v\(pair.a.version) · Dual-board comparison · Segment \(pair.a.record)"
        case .capture(let p): return p.url.lastPathComponent+" · Segment \(p.record) · Page \(p.number)"
        case .dma(let w):
            if w.sharedIntervalDelta != nil {return "v\(w.version) · Shared backplane trigger · Board \(w.card) · Segment \(w.record)"}
            if let n=w.streamBlockCount { return "v\(w.version) · Board \(w.card) · \(n) stream windows" }
            if w.activeProgress != nil { return "v\(w.version) · Board \(w.card) · Read during capture \(w.activePass ?? 1)" }
            return "v\(w.version) · Board \(w.card) · Segment \(w.record)"
        }
    }
    var calibrated: Waveform? {
        if case .capture(let page)=self { return page.waveform }
        return nil
    }
    var first: UInt64 {
        switch self {
        case .depth(let p): return UInt64(p.firstGroup)
        case .stream(let p): return UInt64(p.firstGroup)
        case .paired: return 0
        case .capture(let page): return page.first
        case .dma(let data): return UInt64(data.position?.firstGroup ?? 0)
        }
    }
    var codeTraces: [CodeTrace] {
        switch self {
        case .depth(let p): return p.columns.indices.map {CodeTrace(name:"L\($0%4) · Offset \(($0%4)/2)",data:p.columns[$0])}
        case .stream(let p): return p.traces
        case .paired(let pair): return pair.traces
        case .capture(let page):
            return page.codes.samples.keys.sorted().map { CodeTrace(name:$0,data:page.codes.samples[$0]!) }
        case .dma(let window):
            // Labels describe modulo positions. Only the two observed offset
            // controls are identified, never assume 0/1 and 2/3 alternate.
            let groups=window.inputBiasGroups ?? ((37...39).contains(window.version) ? [[0],[2]] : [])
            let names=["4n","4n+1","4n+2","4n+3"].enumerated().map { i,name in
                guard let input=groups.firstIndex(where:{ $0.contains(i) }) else { return name }
                return name+" · Offset "+String(input)
            }
            return names.indices.map { offset in
                let column=stride(from:offset,to:window.values.count,by:4).map { window.values[$0] }
                return CodeTrace(name:names[offset],data:column)
            }
        }
    }

    func unscaledCSV() -> Data {
        switch self {
        case .depth(let p): return p.csv()
        case .stream(let p): return p.csv()
        case .paired(let pair): return pair.csv()
        case .capture(let p): return p.codes.csv()
        case .dma(let d): return d.csv()
        }
    }

    static func read(_ url: URL) throws -> Self? {
        if url.pathExtension.lowercased()=="pxdepth" {
            let file=try DepthFile.open(url)
            return .depth(try file.page(file.referencePage))
        }
        if url.pathExtension.lowercased()=="pxstream" {return .stream(try RingFile.open(url).page(1))}
        if url.pathExtension.lowercased()=="pxcap" { return .capture(try CapturePage(url:url)) }
        if url.pathExtension.lowercased()=="raw" || url.lastPathComponent.hasSuffix("-session.json") {
            return .dma(try DMAWindow.open(url))
        }
        return nil
    }
}
