import Foundation

/// All tick counts are on the same hardware timebase after calibration.
/// An epoch is scoped to one run. Host arrival times are never used.
struct CaptureEpoch: Codable, Equatable {
    let id: UInt64
    let lockedBoards: Set<String>
    let triggerLine: String
    let ticksPerSecond: UInt64
    let phaseCorrection: [String:Int64]
    let maxSkewTicks: UInt64

    func correctedTick(_ tick: UInt64, board: String) -> UInt64? {
        guard let delta = phaseCorrection[board] else { return nil }
        let result = delta < 0 ? tick.subtractingReportingOverflow(delta.magnitude)
                               : tick.addingReportingOverflow(delta.magnitude)
        return result.overflow ? nil : result.partialValue
    }
}

/// A completed mapping, before voltage scaling. Payload layout is one
/// signed 16-bit little-endian column per enabled channel on the card.
struct CapturePart {
    let board: String
    let epochID: UInt64
    let sequence: UInt64
    let record: Int
    let offset: UInt64
    let points: Int
    let triggerTick: UInt64
    let referenceLocked: Bool
    let end: Bool
    let bytes: Data
}

struct CaptureBlock {
    let sequence: UInt64
    let record: Int
    let offset: UInt64
    let points: Int
    let events: [String:UInt64]
    let end: Bool
    let parts: [String:Data]
}

/// Serialized by the acquisition owner. DMA callbacks supply completed
/// parts, the file writer takes paired blocks and then acknowledges them.
/// A slot stays occupied until the writer confirms the entire block.
struct CaptureQueue {
    enum State: Equatable {
        case receiving, draining, complete, failed(String)
    }
    private struct Slot {
        var parts: [String:CapturePart] = [:]
        var issued = false
    }
    let epoch: CaptureEpoch
    private let settings: ScopeSettings
    private let boards: [String]
    private let size: Int
    private let perRecord: Int?
    private var slots: [Slot]
    private var next: [String:UInt64] = [:]
    private var ended: Set<String> = []
    private var last: [String:(record:Int,tick:UInt64)] = [:]
    private(set) var state = State.receiving
    private(set) var consumed: UInt64 = 0
    private(set) var payloadBytes: UInt64 = 0
    private(set) var peakSlots = 0
    private(set) var recordsCompleted = 0

    init(plan: AcquisitionPlan, epoch: CaptureEpoch) throws {
        let boards = plan.synchronization.armOrder
        guard !boards.isEmpty, epoch.id != 0, epoch.ticksPerSecond > 0,
              epoch.lockedBoards==Set(boards), Set(epoch.phaseCorrection.keys)==Set(boards) else {
            throw ScopeError("This capture has no hardware clock information.")
        }
        if plan.requiresBoardSync {
            guard let line = plan.synchronization.proposedTriggerLine, epoch.triggerLine == line,
                  Double(epoch.maxSkewTicks)*plan.candidateRateHz < Double(epoch.ticksPerSecond) else {
                throw ScopeError("Dual-board capture requires a shared trigger line and a synchronization tolerance below one sample period.")
            }
        }
        self.epoch = epoch
        settings = plan.settings
        self.boards = boards
        size = plan.dma.samplesPerChunk
        perRecord = plan.dma.chunksPerRecord
        slots = Array(repeating:Slot(),count:plan.dma.buffersPerCard)
        for name in boards { next[name] = 0 }
    }

    private mutating func fail(_ reason: String) -> ScopeError {
        if case .failed(let saved) = state { return ScopeError(saved) }
        state = .failed(reason)
        return ScopeError(reason)
    }

    private func slot(_ sequence: UInt64) -> Int {
        Int(sequence % UInt64(slots.count))
    }

    private func corrected(_ p: CapturePart) -> UInt64? {
        epoch.correctedTick(p.triggerTick,board:p.board)
    }

    private func correctSize(_ p: CapturePart) -> Bool {
        if let n = perRecord {
            guard p.sequence < UInt64(settings.records*n) else { return false }
            let record = Int(p.sequence)/n
            let start = (Int(p.sequence)%n)*size
            let count = min(size,settings.samples-start)
            return p.record==record && p.offset==UInt64(start) && p.points==count &&
                p.end == (record==settings.records-1 && start+count==settings.samples)
        }
        let start = p.sequence.multipliedReportingOverflow(by:UInt64(size))
        return !start.overflow && p.offset==start.partialValue && p.record==0 &&
            (p.points==size || (p.end && (1..<size).contains(p.points)))
    }

    mutating func accept(_ part: CapturePart) throws {
        let id = part.board
        guard state == .receiving, !ended.contains(id), let seq = next[id],
              part.epochID == epoch.id else { throw fail("Data arrived from an unknown board, a previous task or a stopped capture.") }
        guard part.referenceLocked else { throw fail("Board \(id) lost clock lock during capture.") }
        guard part.sequence==seq, seq>=consumed, seq<UInt64.max else {
            throw fail("Board \(id) expected block \(seq) and received \(part.sequence).")
        }
        guard seq-consumed < UInt64(slots.count) else { throw fail("Buffer overrun on board \(id) at block \(seq).") }
        guard correctSize(part), part.bytes.count == 2*part.points*settings.channelCount(id),
              let tick = corrected(part) else { throw fail("Invalid block length, record position or timestamp on board \(id).") }
        if let prior=last[id] {
            let validTime = prior.record == part.record ? tick == prior.tick : tick > prior.tick
            guard validTime else { throw fail("The trigger timestamp and record number disagree on board \(id).") }
        }
        let index = slot(seq)
        if let peer = slots[index].parts.values.first, let other = corrected(peer) {
            let skew = max(tick,other)-min(tick,other)
            guard peer.sequence == seq, peer.points==part.points, peer.end==part.end,
                  skew <= epoch.maxSkewTicks else { throw fail("The board block boundaries or trigger times do not match.") }
        }
        slots[index].parts[id] = part
        last[id] = (part.record,tick)
        next[id] = seq+1
        peakSlots = max(peakSlots, Int(seq-consumed)+1)
        if part.end {
            ended.insert(id)
            if ended.count==boards.count { state = .draining }
        }
    }

    mutating func take() throws -> CaptureBlock? {
        if case .failed(let reason) = state { throw ScopeError(reason) }
        let index = slot(consumed)
        let row = slots[index]
        guard !row.issued, row.parts.count==boards.count, let first=row.parts.values.first else { return nil }
        slots[index].issued = true
        return CaptureBlock(sequence:consumed,record:first.record,offset:first.offset,points:first.points,
                            events:row.parts.mapValues(\.triggerTick),end:first.end,
                            parts:row.parts.mapValues(\.bytes))
    }

    mutating func commit(_ sequence: UInt64) throws {
        let i = slot(consumed)
        guard state == .receiving || state == .draining, sequence==consumed, slots[i].issued,
              let current=slots[i].parts.values.first else { throw fail("The write acknowledgement is out of sequence.") }
        let size = UInt64(current.points * 2 * settings.enabled.count)
        let total = payloadBytes.addingReportingOverflow(size)
        guard !total.overflow else { throw fail("The cumulative transfer size overflowed.") }
        payloadBytes = total.partialValue
        if current.end || (perRecord != nil && current.offset + UInt64(current.points) == UInt64(settings.samples)) {
            recordsCompleted += 1
        }
        slots[i] = Slot()
        consumed += 1
        if current.end { state = .complete }
    }

    mutating func abort(_ message: String) {
        if state != .complete { _ = fail(message) }
    }
    mutating func finish() throws {
        guard state == .complete else { throw fail("Transfer stopped before the recording or final block was complete.") }
    }
}
