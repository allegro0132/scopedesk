import Foundation

/// ScopeDesk leaves ownership of the user client to the installed host.
/// MCP never links the single-shot path, which needs local UI confirmation.
struct InstrumentStatus: Decodable, Sendable, Equatable {
    struct Card: Decodable, Sendable, Equatable {
        let registryID: UInt64
        let port: Int?
        let bdf: String
        let probe: [String: Int]
        // Older recordings and protocol fixtures predate bus inventory.
        // A missing field is never sufficient to authorize a new connection.
        var serviceID: UInt64?
        var switchID: UInt64?
        var channels: Int?
        var revision: Int?
        var barBytes: Int?
        var resourced: Bool?
        var generation: Int?
        var lanes: Int?

        /// A registry entry can outlive a driver instance. Compare the entire
        /// attachment independently of changing capture and calibration fields.
        /// Equality is for continuity only. A live connection also needs both
        /// nonzero service IDs and the signed host's current handshake.
        struct Attachment:Equatable,Sendable {
            let registryID:UInt64
            let serviceID, switchID:UInt64?
            let bdf:String
            let port,channels,revision,barBytes,generation,lanes:Int?
            let resourced:Bool?
            let version,chassisPort:Int?
        }
        var attachment:Attachment {
            Attachment(registryID:registryID,serviceID:serviceID,switchID:switchID,bdf:bdf,
                       port:port,channels:channels,revision:revision,barBytes:barBytes,
                       generation:generation,lanes:lanes,resourced:resourced,
                       version:probe["ProbeVersion"],chassisPort:probe["ChassisPort"])
        }

        var identity: String { "0x" + String(registryID, radix: 16) }
        var sequence: Int { probe["PreviewSequence"] ?? 0 }
        var patternReported: Bool {
            let p = probe
            return p["PatternMatched"] == 1 && p["PatternRestored"] == 1 &&
                p["PatternCount"] == 96 && p["PatternFailure"] == 0
        }
        var responseReported: Bool {
            let p = probe
            return p["ResponseReady"] == 1 && p["ResponseRestored"] == 1 &&
                p["ResponseFailure"] == 0 && p["ResponseCenter"] == 1 &&
                p["ResponseWrites"] == 56 && p["ResponseFrame"] == 7 && p["ResponseCount"] == 7
        }
        var normalReported: Bool {
            let p = probe
            return (1...64).contains(sequence) && p["PreviewReady"] == 1 &&
                p["PreviewRestored"] == 1 && p["PreviewCount"] == 96 && p["PreviewFailure"] == 0
        }
        var dmaBytes: Int? {
            guard probe["WaveReady"] == 1, probe["WaveRestored"] == 1, probe["WaveFailure"] == 0,
                  let bytes = probe["WaveBytes"], ScopeFrame.dmaByteCounts.contains(bytes) else { return nil }
            return bytes
        }
        var earlyCachesClosed: Bool { SD200Diagnostics.closed(probe) }
        var reportedCaches: [String] {
            guard !earlyCachesClosed else {return []}
            var names = [String]()
            if normalReported { names.append("normal") }
            if patternReported { names.append("pattern") }
            if dmaBytes != nil { names.append("dma") }
            return names
        }
        var previewReady: Bool {
            let p = probe
            return !earlyCachesClosed && registryID != 0 && (p["ChassisPort"] == nil || p["ChassisPort"] == port) &&
                p["PCICommand"] == 0 &&
                p["ADCIdentifier"] == 0x41c && p["AlignCycles"] == 100 &&
                p["Recheck", default: 0] >= 2 && p["RecheckRestored"] == 1 &&
                patternReported && responseReported && normalReported
        }
    }

    let cards: [Card]
    let errors: [String]
    let probeOK: Bool
    let capabilitiesOK: Bool
    let adcAlignmentOK: Bool
    var controllers: [Card]?

    // Derived by Chassis only after the complete capability or transport
    // checks pass. Never substitute a nominal model capacity for a failed read.
    struct Memory: Decodable, Equatable, Sendable {
        let bankMiB: [Int]
        let declaredBytes: Int
        let hardwareVersion: Int
        var capacityMiB: Int? {
            guard bankMiB.count == 2, bankMiB.allSatisfy({ (1...1_048_576).contains($0) }),
                  declaredBytes == bankMiB.reduce(0,+) * 1_048_576 else { return nil }
            return bankMiB.reduce(0,+)
        }
    }
    struct Link: Decodable, Equatable, Sendable {
        let dmaChannels: Int
        let addressBits: Int
    }
    // Populated by the in-process PCI survey. No extra device identifiers
    // are exported, and a count never grants hardware access.
    var otherTunnelFunctions:Int?
    var inventoryByCard: [String:Memory]?
    var transportByCard: [String:Link]?

    func card(_ name: String) -> Card? {
        guard name == "A" || name == "B" else { return nil }
        return cards.first { $0.port == (name == "A" ? 2 : 3) }
    }

    func target(_ name: String) throws -> Card {
        guard probeOK, capabilitiesOK, adcAlignmentOK, errors.isEmpty, cards.map(\.port) == [2, 3],
              Set(cards.map(\.registryID)).count == 2, cards.allSatisfy(\.previewReady),
              let current = card(name), current.sequence < 64 else {
            throw ScopeError(L("Both cards must pass alignment, pattern, offset, and short-record checks. The selected card must also have frames available."))
        }
        return current
    }

    static func scan(run: ([String]) throws -> Data = ScopeHost.run) throws -> InstrumentStatus {
        try JSONDecoder().decode(InstrumentStatus.self, from: run(["status"]))
    }
}
