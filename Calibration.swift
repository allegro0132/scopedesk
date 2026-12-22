import Foundation
import CryptoKit

/// Coordinates refer to the reconstructed logical image. Factory metadata,
/// the two identification blocks and checksum words are always redacted.
struct CalibrationReport: Codable, Equatable {
    static let bytes = 0x7000

    // One observed directory starts in the already selected page. Only
    // transitions across boundaries and the final restore count as writes.
    static func validLocation(_ start:Int, changes:Int) -> Bool {
        guard start == 0x500 || ((0x1000...0x9000).contains(start) && start.isMultiple(of:4))
        else { return false }
        let crossed = (start + bytes - 1) / 4096 - start / 4096
        return changes == crossed + (start >= 4096 ? 2 : 1)
    }

    static let external = 388..<7816
    static let internalTable = 8040..<bytes
    static let names = ["none", "context", "offset", "busy", "decode", "identity",
                        "aperture", "command", "timeout", "select", "restorePage",
                        "restorePCI", "checksum", "uniform"]

    let card: String
    let registryID: String
    let version: Int
    let failure: String
    let offset: Int
    let count: Int
    let changes: Int
    let elapsedUS: UInt64
    let pageRestored: Bool
    let pciRestored: Bool
    let matched: Int
    let uniform: Int
    let expected: [UInt16]
    let actual: [UInt16]
    let numeric: Data?
    let sha256: String?

    // Live cache use is pinned to this exact extension. Replay paths
    // additionally check all report and wire stamps against this table.
    enum Use {
        case live, edgeArchive, fastArchive(fixture:Bool)

        func accepts(_ version:Int) -> Bool {
            let current=Int(PXIeStampAPI)-0x51600000+5
            guard version<=current else { return false }
            switch self {
            case .live: return version==current
            case .edgeArchive: return version>=90
            case .fastArchive(let fixture): return version >= (fixture ? 90:91)
            }
        }
    }

    var verified: Bool { valid(for:.live) }

    func valid(for use:Use) -> Bool {
        guard pageRestored, pciRestored, failure == "none", count == Self.bytes,
              use.accepts(version),
              ["A","B"].contains(card), registryID.hasPrefix("0x"),
              let id = UInt64(registryID.dropFirst(2), radix:16), id != 0,
              registryID == "0x" + String(id, radix:16),
              Self.validLocation(offset, changes:changes), (1..<5_000_000).contains(elapsedUS),
              matched == 63, (0...63).contains(uniform), uniform & 40 == 0,
              expected.count == 6, actual == expected,
              let numeric, numeric.count == Self.bytes,
              Self.digest(numeric) == sha256 else { return false }
        return numeric.withUnsafeBytes { (raw:UnsafeRawBufferPointer) -> Bool in
            guard raw[0..<Self.external.lowerBound].allSatisfy({$0 == 0}),
                  raw[Self.external.upperBound..<Self.internalTable.lowerBound].allSatisfy({$0 == 0})
            else { return false }
            for (index,range) in [(3,Self.external), (5,Self.internalTable)] {
                let section = raw[range]
                guard section.contains(where: { $0 != raw[range.lowerBound] }),
                      section.reduce(UInt16(0), { $0 &+ UInt16($1) }) == actual[index]
                else { return false }
            }
            return true
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data:data).map { String(format:"%02x", $0) }.joined()
    }

    var published: [String:Int] {
        ["CalFailure":Self.names.firstIndex(of:failure) ?? -1, "CalBase":offset,
         "CalCount":count, "CalChanges":changes, "CalRestored":pageRestored && pciRestored ? 1 : 0,
         "CalMatched":matched, "CalUniform":uniform, "CalReady":verified ? 1 : 0]
    }

    init(card:String, entry:UInt64, meta:[UInt64], page:(Int,Int) throws -> [UInt64]) throws {
        let invalid = ScopeError("Calibration metadata, card identity or numeric checksum mismatch.")
        guard meta.count == PXIeCalibrationScalars, meta[0] == UInt64(PXIeStampAPI),
              entry != 0, meta[1] == entry, ["A","B"].contains(card),
              meta[2] < Self.names.count, meta[3] <= UInt32.max,
              meta[4] <= Self.bytes, meta[5] <= 9, meta[7] <= 7, meta[8] <= 63, meta[9] <= 63,
              meta[10...].allSatisfy({ $0 <= UInt32.max }) else { throw invalid }
        self.card = card
        registryID = "0x" + String(entry, radix:16)
        version = Int(meta[0]) - 0x51600000 + 5
        failure = Self.names[Int(meta[2])]
        offset = Int(meta[3])
        count = Int(meta[4])
        changes = Int(meta[5])
        elapsedUS = meta[6]
        pageRestored = meta[7] & 1 != 0
        pciRestored = meta[7] & 2 != 0
        matched = Int(meta[8])
        uniform = Int(meta[9])
        expected = meta[10...].map { UInt16(truncatingIfNeeded:$0) }
        actual = meta[10...].map { UInt16($0 >> 16) }
        if meta[2] != 0 {
            guard meta[7] & 4 == 0 else { throw invalid }
            numeric = nil
            sha256 = nil
            return
        }
        guard meta[7] == 7, meta[8] == 63, meta[9] & 40 == 0, actual == expected,
              count == Self.bytes else { throw invalid }
        var data = Data(capacity:Self.bytes)
        for i in 0..<PXIeCalibrationPages {
            let words = try page(PXIeCalibrationFirst+i,PXIeCalibrationBytes)
            guard words.count == PXIeCalibrationBytes/8 else { throw invalid }
            words.withUnsafeBytes { data.append(contentsOf:$0) }
        }
        numeric = data
        sha256 = Self.digest(data)
        guard verified else { throw invalid }
    }
}

/// Read-only service records, deliberately separate from CalibrationReport.
/// Existing recordings only contain the redacted numeric table. Nothing
/// about the service history is reconstructed from an archived checksum.
struct CalibrationHistory: Codable, Equatable, Sendable {
    static let cache = "desk-calibration-history"
    static var invalid: ScopeError { ScopeError("The calibration history does not match this card's verified table.") }

    struct Civil: Codable, Equatable, Sendable {
        let year, month, day, hour, minute, second: Int

        var valid: Bool {
            guard (1...9999).contains(year), (1...12).contains(month),
                  (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
            else { return false }
            let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
            let days = [31,leap ? 29:28,31,30,31,30,31,31,30,31,30,31]
            return (1...days[month-1]).contains(day)
        }

        init(_ word: UInt64) throws {
            func part(_ n: Int) -> Int { Int(word >> (8*n) & 255) }
            year = Int(word >> 40)
            month = part(4)
            day = part(3)
            hour = part(2)
            minute = part(1)
            second = part(0)
            guard valid else { throw CalibrationHistory.invalid }
        }

        // Do not localize, apply a zone or normalize an out-of-range field.
        var stamp: String {
            guard valid else { return "" }
            return String(format:"%04d-%02d-%02d %02d:%02d:%02d",year,month,day,hour,minute,second)
        }
    }

    struct Record: Codable, Equatable, Sendable {
        let storedTime: Civil?
        let count: UInt16?
        let storedTemperatureC: Float?
        var empty: Bool { storedTime == nil && count == nil && storedTemperatureC == nil }
        var valid: Bool {
            if let storedTime, !storedTime.valid { return false }
            if let count, count == 0 || count == .max { return false }
            guard let t = storedTemperatureC else { return true }
            return (storedTime != nil || count != nil) && (t.isZero || t.isNormal) && abs(t) <= 200
        }

        init(_ clock: UInt64, _ info: UInt64) throws {
            storedTime = clock == 0 ? nil : try Civil(clock)
            let counter = UInt16(truncatingIfNeeded:info >> 32)
            count = counter == 0 ? nil : counter
            let bits = UInt32(truncatingIfNeeded:info)
            let present = (info >> 48) == 1
            storedTemperatureC = present ? Float(bitPattern:bits) : nil
            guard info >> 49 == 0, present || bits == 0, valid else { throw CalibrationHistory.invalid }
        }

        fileprivate var checkString: String {
            let code = storedTemperatureC.map { String($0.isZero ? 0 : $0.bitPattern) } ?? "-"
            return [storedTime?.stamp ?? "-", String(count ?? 0), code].joined(separator:"/")
        }
    }

    let card, registryID, tableSHA256: String
    let version: Int
    let externalCalibration, selfCalibration: Record
    let receiptSHA256: String

    // Detect mixed or damaged replies between the signed UI and the host.
    // Authentication remains the UserClient's team and host check.
    private static func digest(_ r: CalibrationReport, _ a: Record, _ b: Record) -> String {
        let checks = r.actual.map(String.init).joined(separator:",")
        let names = ["SD200.Cal1",r.card,r.registryID,r.sha256 ?? "",String(r.version)]
        let fields = [String(r.offset),String(r.elapsedUS),String(r.uniform),checks,a.checkString,b.checkString]
        return CalibrationReport.digest(Data((names+fields).joined(separator:"|").utf8))
    }

    func matches(_ report: CalibrationReport) -> Bool {
        report.verified && report.card == card && report.registryID == registryID &&
        version == report.version && tableSHA256 == report.sha256 &&
        externalCalibration.valid && selfCalibration.valid &&
        (report.uniform & 4 == 0 || externalCalibration.empty) &&
        (report.uniform & 16 == 0 || selfCalibration.empty) &&
        receiptSHA256 == Self.digest(report,externalCalibration,selfCalibration)
    }

    init(_ report: CalibrationReport, words: [UInt64]) throws {
        guard report.verified, let hash = report.sha256, words.count == PXIeCalibrationHistoryScalars,
              words[0] == UInt64(PXIeStampAPI), "0x"+String(words[1],radix:16) == report.registryID,
              words[2] == UInt64(PXIeCalibrationHistory), words[3] == UInt64(report.offset),
              words[4] == report.elapsedUS, words[5] == UInt64(report.uniform),
              Array(words[6..<12]) == report.actual.map(UInt64.init)
        else { throw Self.invalid }
        card = report.card
        registryID = report.registryID
        version = report.version
        tableSHA256 = hash
        externalCalibration = try Record(words[12],words[13])
        selfCalibration = try Record(words[14],words[15])
        receiptSHA256 = Self.digest(report,externalCalibration,selfCalibration)
        guard matches(report) else { throw Self.invalid }
    }
}
