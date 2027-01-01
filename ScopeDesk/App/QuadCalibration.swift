import Foundation

/// A single converter mode and one qualified front end on this binding.
/// A preview of an older record must never pick up newer coefficients.
struct QuadCalibration:Codable,Equatable,Sendable {
    let binding:FleetBinding
    let key:UInt32
    let digest:String
    let ordinal:Int
    let zeroCode:Double
    let result:QuadInterleave.Result
    var order:[Int] {result.fit.order}

    func matches(_ s:LiveRefSettings,digest hash:String?,ordinal next:Int,
                 scales:[CenteredLevels.Scale])->Bool {
        guard let channel=s.io.oneChannel?.input,s.id.valid,binding==s.id,key==s.io.key,key != .max,
              ordinal>0,ordinal<=next,digest==hash,digest.utf8.count==64,
              digest.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}),
              scales.count==2,scales[channel].input==channel,scales[channel].mvPerCode>0,
              zeroCode == -scales[channel].zeroMV/scales[channel].mvPerCode,abs(zeroCode)<128
        else {return false}
        return result.valid
    }

    /// Use only an explicitly selected reference record. Bound the training
    /// memory even when the reference is a full 2 GiB hardware slot.
    init(reference frame:LiveRefFrame,near hz:Double)throws {
        guard frame.hit,let one=frame.settings.io.oneChannel,let hash=frame.tableSHA256,
              frame.scales.count==2,frame.deepWindow==nil,frame.bytes.count==frame.settings.points*4,
              frame.bytes.count%8==0,frame.bytes.count>=QuadInterleave.minimumGroups*8
        else {throw QuadInterleave.Failure.geometry}
        let scale=frame.scales[one.input]
        binding=frame.settings.id
        ordinal=frame.ordinal
        key=frame.settings.io.key
        digest=hash
        zeroCode = -scale.zeroMV/scale.mvPerCode
        let total=frame.bytes.count/8,n=min(65536,total),first=(total-n)/2
        let lanes=Self.columns(frame.bytes,groups:first..<(first+n))
        result=try QuadInterleave.calibrate(lanes,near:hz,zero:zeroCode)
        guard matches(frame.settings,digest:hash,ordinal:ordinal,scales:frame.scales) else {
            throw QuadInterleave.Failure.mismatch
        }
    }

    static func columns(_ bytes:Data,groups:Range<Int>)->[[Double]] {
        bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            (0..<4).map {column in
                groups.map {g in
                    Double(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:g*8+column*2,as:Int16.self))>>6)
                }
            }
        }
    }

    /// Filter in raw column coordinates. A view can start in the middle
    /// of a transfer. Do not rotate the FIR with the on-screen selection.
    func corrected(_ frame:LiveRefFrame,raw:[Double])throws->ArraySlice<Double> {
        guard let channel=frame.settings.io.oneChannel?.input,raw.count==frame.points,
              matches(frame.settings,digest:frame.tableSHA256,ordinal:frame.ordinal,scales:frame.scales)
        else {throw QuadInterleave.Failure.geometry}
        let scale=frame.scales[channel]
        let lanes=Self.columns(frame.bytes,groups:0..<(frame.bytes.count/8))
        let (range,values)=try result.fit.apply(lanes,zero:zeroCode)
        let first=max(0,range.lowerBound*4-frame.firstPhase)
        let end=min(raw.count,range.upperBound*4-frame.firstPhase)
        guard first<end else {throw QuadInterleave.Failure.geometry}
        var out=raw
        let sequence=order
        for i in first..<end {
            let t=i+frame.firstPhase
            let code=values[sequence[t%4]][t/4-range.lowerBound]
            out[i]=code*scale.mvPerCode+scale.zeroMV
        }
        return out[first..<end]
    }
}

/// A card reset or unplug changes the DriverKit service identity. Only
/// newly opened sessions read this cache. Replays carry their own copy.
final class QuadCalibrationCache:@unchecked Sendable {
    static let shared=QuadCalibrationCache()
    private let lock=NSLock()
    private var items=[FleetBinding:[UInt32:QuadCalibration]]()
    func install(_ value:QuadCalibration) {
        lock.lock();defer {lock.unlock()}
        items[value.binding,default:[:]][value.key]=value
    }
    func remove(_ id:FleetBinding,key:UInt32) {
        lock.lock();defer {lock.unlock()}
        items[id]?[key]=nil
    }
    func current(_ settings:LiveRefSettings)->QuadCalibration? {
        guard settings.io.oneChannel != nil else {return nil}
        lock.lock();defer {lock.unlock()}
        return items[settings.id]?[settings.io.key]
    }
    func snapshot(_ live:LiveRefDecoder,ordinal:Int)->QuadCalibration? {
        guard let value=current(live.settings),ordinal>value.ordinal,
              value.matches(live.settings,digest:live.tableSHA256,ordinal:ordinal,scales:live.scales) else {return nil}
        return value
    }
}
