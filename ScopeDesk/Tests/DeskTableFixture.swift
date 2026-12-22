import Foundation

/// Offline transport only. Preserve the original numeric rows, verify the
/// archived digest and rebuild the page metadata for an imaginary service.
/// The resulting report must never enter a live driver's connection.
enum DeskTableFixture {
    static func emulate(_ url:URL,card:String,entry:UInt64) throws -> CalibrationReport {
        let error=ScopeError("Invalid calibration archive or checksum")
        let source = try JSONDecoder().decode(CalibrationReport.self,from:Data(contentsOf:url))
        guard source.card == card, source.valid(for:.edgeArchive), let bytes = source.numeric else { throw error }
        let sums = source.actual.map { UInt64($0)*65537 }
        var meta:[UInt64] = [UInt64(PXIeStampAPI),entry,0,UInt64(source.offset),UInt64(bytes.count),
                              UInt64(source.changes),12500,7,63,UInt64(source.uniform)]
        meta += sums
        let table = try CalibrationReport(card:card,entry:entry,meta:meta) { page,n in
            let start = (page-PXIeCalibrationFirst)*n
            var words = [UInt64](repeating:0,count:n/8)
            _ = words.withUnsafeMutableBytes { bytes[start..<(start+n)].copyBytes(to:$0) }
            return words
        }
        guard table.sha256==source.sha256 else { throw error }
        return table
    }
}
