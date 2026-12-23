import Foundation

enum AcquisitionMode: String, Codable, CaseIterable {
    case finite, continuous
}

/// The budget is a planning assumption for the complete path to the consumer,
/// including both boards, the shared uplink and the destination. A measured
/// transfer rate must be established separately before enabling a live stream.
struct StreamSettings: Codable, Equatable {
    var sharedBudgetBytesPerSecond = 125_000_000
    var ringDepth = 8
    static let maxRingBytes = 256 * 1_048_576
    static let utilizationPercent = 80

    func validate() throws {
        guard (1_000_000...2_000_000_000).contains(sharedBudgetBytesPerSecond),
              (3...64).contains(ringDepth) else {
            throw ScopeError("Set the shared bandwidth budget to 1…2000 MB/s and the ring buffer to 3…64 blocks.")
        }
    }
}

struct StreamPlan: Encodable {
    let payloadLimitBytesPerSecond: Int
    // v50 verified four raw Int16 positions on every active 5160. File
    // playback and the receiver queue retain only selected channel payloads.
    static let rawGroupBytesPerBoard = 8
    let rawBytesPerSecond: Double
    let rawBytesPerBlock: Int
    let rawRingBytes: Int
    let rawRingBytesByCard: [String:Int]
    let rawBudgetBytesPerSecond: Int
    let rawRateFits: Bool
    let rawRingFits: Bool
    let maxRateWithBudgetHz: Double
    let maxPayloadRateHz: Double
    let bytesPerBlock: Int
    let ringBytes: Int
    let blockDurationS: Double
    let bufferTimeS: Double
    let throughputVerified = false
    let overflowAction = "stopAndReport"

    init(_ settings: ScopeSettings, rate: Double) throws {
        guard settings.records == 1, settings.pretrigger == 0,
              settings.trigger.mode == .immediate, settings.trigger.holdoffS == 0,
              settings.trigger.delayS == 0 else {
            throw ScopeError("Continuous streaming needs one immediate start, one record and zero pretrigger, delay and holdoff.")
        }
        guard (1024...1_048_576).contains(settings.samples), settings.samples.isMultiple(of: 64) else {
            throw ScopeError("The stream block length must be a multiple of 64 between 1,024 and 1,048,576 samples.")
        }
        let channels = settings.enabled.count
        let busiest = max(settings.channelCount("A"), settings.channelCount("B"))
        let use = StreamSettings.utilizationPercent
        // Bound the two independent endpoint links AND their common sink.
        // This does not assert that the upstream link negotiates any given speed.
        let busLimit = settings.stream.sharedBudgetBytesPerSecond * use / 100
        let endpointLimit = 1_000_000_000 * use / 100
        payloadLimitBytesPerSecond = min(busLimit, endpointLimit * channels / busiest)
        let base = ScopeSettings.baseClockHz
        let divisor = ceil(base * Double(2 * channels) / Double(payloadLimitBytesPerSecond))
        maxPayloadRateHz = base / divisor
        let boards = ["A","B"].filter { settings.channelCount($0)>0 }
        let group = Self.rawGroupBytesPerBoard * boards.count
        rawBudgetBytesPerSecond = min(busLimit,endpointLimit * boards.count)
        maxRateWithBudgetHz = base / ceil(base * Double(group) / Double(rawBudgetBytesPerSecond))
        rawBytesPerSecond = rate * Double(group)
        rawRateFits = rate <= maxRateWithBudgetHz
        rawBytesPerBlock = settings.samples * group
        let each = settings.samples * Self.rawGroupBytesPerBoard * settings.stream.ringDepth
        rawRingBytesByCard = Dictionary(uniqueKeysWithValues:boards.map { ($0,each) })
        rawRingBytes = each * boards.count
        rawRingFits = rawRingBytes <= StreamSettings.maxRingBytes
        // Preserve import of existing captures with the former logical
        // payload budget. Hardware preflight also enforces the raw budget.
        guard rate <= maxPayloadRateHz else {
            let limit = Int(floor(maxPayloadRateHz))
            throw ScopeError("Streaming exceeds the bandwidth budget with a 20% reserve. Use up to \(limit) S/s per active channel or select a finite capture.")
        }
        bytesPerBlock = settings.samples * 2 * channels
        ringBytes = bytesPerBlock * settings.stream.ringDepth
        guard ringBytes <= StreamSettings.maxRingBytes else {
            throw ScopeError("The combined host buffers exceed 256 MiB. Reduce the block length or block count.")
        }
        blockDurationS = Double(settings.samples) / rate
        // Keep one slot with the producer and another with the consumer.
        bufferTimeS = Double(settings.stream.ringDepth - 2) * blockDurationS
    }
}

/// This is a routing request. Do not infer phase alignment from a common
/// frequency, matching sample counts, or two host-side software calls.
struct SynchronizationPlan: Encodable {
    let referenceClock: String
    let leader: String
    let armOrder: [String]
    let proposedTriggerLine: String?
    let drivesTriggerLine: Bool
    let event: String
    let referenceLockVerified = false
    let samplePhaseVerified = false
    let routeVerified = false

    init(_ settings: ScopeSettings, boards: [String]) {
        let trigger = settings.trigger
        let local = trigger.mode == .immediate || trigger.mode == .software
        let externalBus = trigger.mode == .digital && trigger.source.hasPrefix("PXI_TRIG")
        let preferred = local || externalBus ? nil : boards.first { trigger.source.hasPrefix($0) }
        let master = preferred ?? boards[0]
        leader = master
        armOrder = boards.filter { $0 != master } + [master]
        let dual = boards.count == 2
        referenceClock = dual ? "PXI_CLK10" : "onboard"
        proposedTriggerLine = externalBus ? trigger.source : (dual ? "PXI_TRIG0" : nil)
        drivesTriggerLine = dual && !externalBus
        event = settings.mode == .continuous ? "commonStart" : "referencePerRecord"
    }
}

struct DMATransferPlan: Encodable {
    let strategy: String
    let bytesPerSample = 2
    let aggregateSourceBytesPerSecond: Double
    let samplesPerChunk: Int
    let chunksPerRecord: Int?
    let lastChunkSamples: Int?
    let buffersPerCard: Int
    let hostPayloadBytesByCard: [String: Int]
    let recordsToArm: Int?
    let nominalRetriggerDeadTimeS: Double?
    let verifiedOnHardware = false

    init(_ settings: ScopeSettings, boards: [String], rate: Double) {
        let finite = settings.mode == .finite
        strategy = finite ? "captureThenFetch" : "decimateThenStream"
        aggregateSourceBytesPerSecond = rate * Double(settings.enabled.count * bytesPerSample)
        // One chunk has the same number of ticks on both cards. Keep record
        // padding on the device. A last partial block never borrows the next
        // record's samples. Sizes are logical payload sizes before DMA alignment.
        let chunk = finite ? min(settings.samples, 262_144) : settings.samples
        samplesPerChunk = chunk
        chunksPerRecord = finite ? (settings.samples - 1) / chunk + 1 : nil
        lastChunkSamples = finite ? (settings.samples - 1) % chunk + 1 : nil
        recordsToArm = finite ? settings.records : nil
        nominalRetriggerDeadTimeS = finite && settings.records > 1 ? 710e-9 : nil
        let slots = finite ? 2 : settings.stream.ringDepth
        buffersPerCard = slots
        var sizes = [String: Int]()
        for board in boards {
            sizes[board] = settings.channelCount(board) * 2 * chunk * slots
        }
        hostPayloadBytesByCard = sizes
    }
}

extension ScopeSettings {
    static let baseClockHz = 1_250_000_000.0
    func channelCount(_ board: String) -> Int { enabled.filter { $0.hasPrefix(board) }.count }

    static func preset(_ mode: AcquisitionMode) -> ScopeSettings {
        var result = ScopeSettings()
        result.mode = mode
        switch mode {
        case .finite:
            result.minimumRateHz = 2_500_000_000
            result.records = 8
            result.samples = 1_000_000
            result.pretrigger = 250_000
        case .continuous:
            result.minimumRateHz = 5_000_000
            result.samples = 65_536
            result.pretrigger = 0
            result.trigger.mode = .immediate
        }
        return result
    }
}
