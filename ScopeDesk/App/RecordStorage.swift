import Foundation
import CryptoKit

/// Chronological two-input ADC codes. Shared with pre-413 replay.
enum RecordStorage {
    static let detail=65_536
    static func prepare(at root:URL,bytes:Int) throws {
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        let space=try root.resourceValues(forKeys:[.volumeAvailableCapacityKey]).volumeAvailableCapacity
        if let space,space<bytes+256*1024*1024 {throw ScopeError("Insufficient disk space for the selected Buffer depth.")}
    }
    static func hex(_ digest:SHA256.Digest)->String {digest.map {String(format:"%02x",$0)}.joined()}

    /// The order of the two inputs inside each eight-byte group.
    static func layout(_ divider:Int)->String {
        "chronological int16 LE, signed 10-bit << 6, "+(divider==1 ? "CH0[n,n+1] CH1[n,n+1]":"CH0[n] CH1[n] CH0[n+1] CH1[n+1]")
    }
    /// Nominal rate, rounded to a whole hertz.
    static func sampleRate(_ divider:Int)->Int {(5_000_000_000+divider)/(2*divider)}
}
