import Foundation

/// The sealed readback stores evidence for replay, not register values to
/// apply to the device. Only the driver computes the actual seek address.
struct AnalogCapture: Codable {
    let format, source: String
    let table: CalibrationReport
    let front: AnalogReport
    let edge: AnalogReport
    let events: [UInt64]
    let waves: [Packet]
    var trim: TomicTrimReport? = nil

    struct Packet: Codable {
        let link: [UInt64]
        let details: [UInt64]
        let payload: Data
        let sha256: String

        func page(_ key: Int, index: Int) throws -> [UInt64] {
            let pos = key - PXIeWaveFirst - index*PXIeWaveSelectorStride
            guard payload.count == PXIeWaveBytes, (0..<(PXIeWaveBytes/128)).contains(pos)
            else { throw AnalogCapture.invalid }
            return payload.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                (0..<16).map { p.loadUnaligned(fromByteOffset:pos*128+$0*8,as:UInt64.self) }
            }
        }
    }

    struct Window {
        let first, seek: Int
        let reference: UInt64
        let columns: [[Int16]]
        let steps: [Double]
        let tdcBounds: ClosedRange<Int>
        let timing: AnalogTiming
        var tdcCode: Int { timing.rawCode }
        var tdcClamped: Int { timing.clampedCode }
        var phase: Int { timing.phase }
        let scale: TomicStepScale
        var expectedStep: Double { scale.predictedCodes }
        let halfStepGroups: [Int?]
    }

    /// Diagnostic only. Find a unique stable crossing of the *measured*
    /// midpoint around the FPGA reference, independently for each column.
    static func halfStep(_ x: [Int16]) -> Int? {
        guard x.count == 2048 else { return nil }
        let before=x[128..<384].reduce(0) { $0+Int($1) }
        let after=x[1664..<1920].reduce(0) { $0+Int($1) }
        guard before != after else { return nil }
        let sign=before<after ? 1 : -1
        func above(_ n: Int) -> Bool {
            (512*Int(x[n])-before-after)*sign >= 0
        }
        var result: Int?
        for i in 704...1344 where !above(i-1) && above(i) {
            guard ((i-4)..<i).allSatisfy({ !above($0) }),
                  (i..<(i+4)).allSatisfy(above) else { continue }
            if result != nil { return nil }
            result=i-1024
        }
        return result
    }

    static let fields: [String:Int] = [
        "EdgeDMAReady":1,"EdgeDMAFailure":0,"EdgeDMARetained":0,"EdgeEventBytes":80,
        "EdgeEventTags":0xbc,"EdgeEventFailure":0,"EdgeEventRestored":1,
        "EdgeClosed":2,"EdgeWaveAttempts":2,"EdgeWaveFailure":0,"EdgeSecondWaveFailure":0,
        "EdgeWaveRestored":1,"EdgeSecondWaveRestored":1
    ]
    static func published(_ p: [String:Int]) -> Bool {
        guard fields.allSatisfy({ p[$0.key] == $0.value }) else { return false }
        if p["ProbeVersion",default:0]<249 { return p["EdgeChoice"]==nil }
        guard let key=p["EdgeChoice"],let choice=FullTriggerChoice(key:key) else {return false}
        return AnalogTest.edge.qualified(p,index:choice.input,choice:choice)
    }
    static func command(_ card: String) -> String { "edge-record-" + card.lowercased() + "-once" }
    static let cache = "edge-record-cache"
    static let invalid = ScopeError("Invalid SD200 analog capture.")
    static let marker = "SD200E01"

    var card: String { table.card }
    var trigger: FullTriggerChoice { edge.shortChoice ?? .standard(card) }
    var input: Int { trigger.input }
    var registryID: String { table.registryID }

    func decodeEvents() throws -> DMAEvents {
        guard events.count == 48 else { throw Self.invalid }
        let value = try DMAEvents(card:card,id:registryID,link:Array(events[..<16]),
                                  details:Array(events[16..<32]),trace:Array(events[32...]),analog:true)
        guard value.verified, value.deferred == true, value.tagMask == 0xbc,
              value.changedWords == 10, value.observedBytes == 80,
              value.segments.count == 2, value.statusAtCompletion == 0xc03,
              value.hostWindowUS[1] - value.hostWindowUS[0] >= 124000 else { throw Self.invalid }
        return value
    }

    /// Validate the plateau and the sign on each DMA column independently.
    /// A response on only the other input cannot establish a good trigger.
    private func shape(_ x: [[Int16]]) throws -> [Double] {
        let direction = trigger.rising ? 1 : -1
        var delta = [Int]()
        for (k,column) in x.enumerated() {
            guard column.count == 2048 && column.allSatisfy({ (-511...510).contains($0) })
            else { throw Self.invalid }
            func sum(_ r: Range<Int>) -> Int { column[r].reduce(0) { $0 + Int($1) } }
            let diff = sum(1664..<1920) - sum(128..<384)
            if k%2 == input {
                let middle = sum(1280..<1344) - sum(704..<768)
                guard (64*256...576*256).contains(direction*diff), direction*8*middle >= direction*diff
                else { throw Self.invalid }
            } else if abs(diff)>12*256 { throw Self.invalid }
            delta.append(diff)
        }
        guard delta.count==4, abs(delta[input]-delta[input+2])<=32*256 else { throw Self.invalid }
        return delta.map { Double($0)/256 }
    }

    func verified() throws -> [Window] { try verify(for:.live) }

    func verifiedArchive() throws -> [Window] { try verify(for:.edgeArchive) }

    private func verify(for use:CalibrationReport.Use) throws -> [Window] {
        guard format == Self.marker, ["driverCache","fixture"].contains(source), waves.count == 2,
              front.preset==edge.preset,
              let profile = TomicProfile(table,card:card,registryID:registryID,use:use)?.qualified(front.preset),
              trim?.verified(against:profile) ?? true,
              let bounds=profile.tdc, front.test == .front, edge.test == .edge, front.verified(against:profile),
              edge.verified(against:profile) else { throw Self.invalid }
        guard (profile.api>=PXIeShortChoiceAPI)==(edge.shortChoice != nil),
              let model=TomicStepScale(profile,choice:trigger,fullRate:false) else { throw Self.invalid }
        let sequence = try decodeEvents()
        let trace = edge.trace
        var result = [Window]()
        for (idx,segment) in sequence.segments.enumerated() {
            let packet = waves[idx]
            guard packet.payload.count == PXIeWaveBytes, CalibrationReport.digest(packet.payload)==packet.sha256,
                  let start = UInt64(segment.start), let ref = UInt64(segment.reference), ref>start,
                  let stop = UInt64(segment.stopCount), (1...UInt64(PXIeRingStride/64)).contains(stop),
                  let fine = segment.tdc.flatMap({ UInt64($0) }), pxieTomicReferenceOK(fine,ref,1250) != 0,
                  (160000...UInt64(PXIeRingStride/8)*1250/8).contains(ref-start)
            else { throw Self.invalid }
            guard let timing=AnalogTiming(start:start,reference:ref,fine:fine,bounds:bounds,divisor:1250)
            else { throw Self.invalid }
            let first=timing.referenceGroup-1024
            guard first>=0 else { throw Self.invalid }
            let seek = first/16*128
            let cursor = trace[idx == 0 ? 10 : 4*(edge.checkpointCount-2)+2]
            guard cursor>=64, cursor%64==0, cursor<stop*64,
                  cursor-64 <= UInt64(first+1024)*8, seek+PXIeWaveBytes<=Int(stop)*64,
                  packet.link.count == 16, packet.details.count == 16 else { throw Self.invalid }
            let w = try DMAWave(card:card,id:registryID,link:packet.link,details:packet.details,record:idx+1,
                                normal:true,routedSeek:seek) { try packet.page($0,index:idx) }
            let skip = first-seek/8
            guard w.payloadQualified, w.slotOffsetBytes==seek, w.slotStartBytes==idx*PXIeRingStride,
                  (0..<16).contains(skip), w.rawWords16.count==8320 else { throw Self.invalid }
            let columns = (0..<4).map { k in
                (skip..<(skip+2048)).map { Int16(bitPattern:w.rawWords16[4*$0+k]) >> 6 }
            }
            let steps = try shape(columns)
            let half=[input,input+2].map { Self.halfStep(columns[$0]) }
            result.append(Window(first:first,seek:seek,reference:ref,columns:columns,steps:steps,
                                 tdcBounds:bounds,timing:timing,
                                 scale:model,halfStepGroups:half))
        }
        return result
    }
}
