import Foundation

/// A single converter mode and one qualified front end on this binding.
/// A preview of an older record must never pick up newer coefficients.
struct QuadCalibration:Codable,Equatable,Sendable {
    let binding:FleetBinding
    let key:UInt32
    let digest:String
    let ordinal:Int
    // A table digest identifies the board data. The programmed centre
    // and the selected row also determine the voltage in each sample.
    let scale:CenteredLevels.Scale
    let zeroCode:Double
    let result:QuadInterleave.Result
    var order:[Int] {result.fit.order}

    // Each ordinary session enters four-core mode afresh. A second hit
    // on the training arm alone cannot qualify the next alignment.
    struct Confirmation:Codable,Equatable,Sendable {
        let ordinal:Int
        // Second frame on the initial arm, then both frames after the
        // converter has returned to dual input and aligned once again.
        let checks:[QuadInterleave.Result]
    }
    fileprivate(set) var confirmation:Confirmation?
    var qualified:Bool {
        guard let proof=confirmation,ordinal>0,ordinal<Int(UInt32.max)-2,
              proof.ordinal==ordinal+1,proof.checks.count==3,
              result.valid,result.groupsPerSet==16384 else {return false}
        return ([result.trainingHz,result.validationHz]+proof.checks.map(\.validationHz))
                .allSatisfy {abs($0-QuadReference.nominalHz)<=3_000_000} &&
               proof.checks.allSatisfy {$0.valid && $0.groupsPerSet==32768 &&
                    $0.trainingHz==result.trainingHz && $0.fit==result.fit}
    }
    var checks:[QuadInterleave.Result] {[result]+(confirmation?.checks ?? [])}
    var maximumSkewPS:Double {checks.map(\.maxSkewPS).max() ?? result.maxSkewPS}

    func matches(_ s:LiveRefSettings,digest hash:String?,ordinal next:Int,
                 scales:[CenteredLevels.Scale])->Bool {
        guard let channel=s.io.oneChannel?.input,s.id.valid,binding==s.id,key==s.io.key,key != .max,
              ordinal>0,ordinal<=next,digest==hash,digest.utf8.count==64,
              digest.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}),
              scales.count==2,scale==scales[channel],scale.input==channel,scale.mvPerCode>0,
              zeroCode == -scale.zeroMV/scale.mvPerCode,abs(zeroCode)<128
        else {return false}
        return confirmation.map {qualified && $0.ordinal<next} ?? result.valid
    }

    /// Use only an explicitly selected reference record. Bound the training
    /// memory even when the reference is a full 2 GiB hardware slot.
    init(reference frame:LiveRefFrame,near hz:Double)throws {
        guard frame.hit,let one=frame.settings.io.oneChannel,let hash=frame.tableSHA256,
              frame.scales.count==2,frame.deepWindow==nil,frame.bytes.count==frame.settings.points*4,
              frame.bytes.count%8==0,frame.bytes.count>=QuadInterleave.minimumGroups*8
        else {throw QuadInterleave.Failure.geometry}
        scale=frame.scales[one.input]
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
        guard value.qualified else {return}
        lock.lock();defer {lock.unlock()}
        items[value.binding,default:[:]][value.key]=value
    }
    func invalidate(_ id:FleetBinding) {
        lock.lock();defer {lock.unlock()}
        items[id]=nil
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

/// Explicit reference requests have exactly one recipe per qualified
/// physical input and bandwidth. The ring, dext and caller all check it.
enum QuadReference {
    static let command="module-5gs-reference-disconnected"

    /// Pure syntax check. Resolving the binding and checking that a card
    /// can use its internal reference are separate host operations.
    struct Request {
        let one:OneChannel
        let band:UInt32?
        let destination:URL?
        let confirmReentry:Bool
        init?(_ args:[String]) {
            let repeatArm=args.count>6 && args[6]=="--rearm"
            let i=repeatArm ? 7:6
            guard args.count==i || (args.count==i+2 && args[i]=="--save" && !args[i+1].isEmpty),
                  args[0]==command,Int(args[1]) != nil,args[2].hasPrefix("0x"),
                  UInt64(args[2].dropFirst(2),radix:16) != nil,UInt64(args[3]) != nil,
                  let channel=["ch0":0,"ch1":1][args[4]].flatMap(OneChannel.init),
                  let width=["band20":20,"band175":175,"band300":300][args[5]]
            else {return nil}
            one=channel
            band=width==20 ? nil:UInt32(width)
            confirmReentry=repeatArm
            destination=args.count==i ? nil:URL(fileURLWithPath:args[i+1],isDirectory:true)
        }
    }

    static let nominalHz=193_700_000.0
    static let buffer=RecordRing.Buffer(policy:.fill,limit:Int(PXIeQuadReferenceRecords))

    static func settings(_ id:FleetBinding,one:OneChannel,band:UInt32?)->LiveRefSettings {
        LiveRefSettings(id:id,input:one.input,rising:true,steps:50,points:65536,
                        hold:true,batch:true,quarter:2,io:LiveRefIO(oneChannel:one,bandMHz:band))
    }
    static func accepts(_ s:LiveRefSettings)->Bool {
        guard let one=s.io.oneChannel,s.choice != nil,LiveRefIO.calibrationBand(s.io.bandMHz) else {return false}
        return s==settings(s.id,one:one,band:s.io.bandMHz)
    }

    struct Survey:Encodable,Sendable {
        let binding:FleetBinding
        let input,bandwidthMHz,records:Int
        private(set) var candidate:QuadCalibration?
        let independent:QuadInterleave.Result?
        private(set) var rejection:String?
        private(set) var rearmRecords:Int?
        let lastReferenceTicks:UInt64
        let hardwareTrimsWritten=false
        let absoluteTimebaseVerified=false
        var archive:String?

        private static func check(_ s:LiveRefSettings,_ frames:[LiveRefFrame])throws {
            guard accepts(s),frames.count<=buffer.limit else {throw RecordRing.invalid}
            for (i,f) in frames.enumerated() {
                guard f.settings==s,f.internalQuadReference,f.quad==nil,f.hit,f.reference>0,f.ordinal==frames[0].ordinal,
                      f.event?.number==i+1,f.event?.record==i,f.event?.run==0,f.event?.missed==0,
                      f.header[15]==f.reference,f.header[14]<f.reference,
                      i==0 || f.header[14]==frames[i-1].reference,
                      f.bytes.count==s.points*4,f.deepWindow==nil,
                      f.scales==frames[0].scales,f.tableSHA256==frames[0].tableSHA256 else {throw RecordRing.invalid}
            }
        }

        init(_ s:LiveRefSettings,frames:[LiveRefFrame])throws {
            try Self.check(s,frames)
            binding=s.id
            input=s.input
            bandwidthMHz=s.io.bandwidth
            records=frames.count
            lastReferenceTicks=frames.last?.reference ?? 0
            guard frames.count==buffer.limit else {
                candidate=nil;independent=nil;rejection="missingReference"
                return
            }
            do {
                let first=try QuadCalibration(reference:frames[0],near:nominalHz)
                let bytes=frames[1].bytes
                let lanes=QuadCalibration.columns(bytes,groups:0..<(bytes.count/8))
                let test=try QuadInterleave.verify(first.result.fit,trainingHz:first.result.trainingHz,
                    columns:lanes,near:nominalHz,zero:first.zeroCode)
                guard [first.result.trainingHz,first.result.validationHz,test.validationHz].allSatisfy({
                    abs($0-nominalHz)<=3_000_000
                }) else {throw QuadInterleave.Failure.weak}
                candidate=first
                independent=test
                rejection=nil
            } catch let error as QuadInterleave.Failure {
                candidate=nil;independent=nil;rejection=String(describing:error)
            }
        }

        /// Never refit to a later alignment. Reusing the first arm,
        /// skipping an ordinal, or substituting a different card is a
        /// malformed receipt. Weak or unstable data is a clean rejection.
        mutating func confirm(_ s:LiveRefSettings,frames:[LiveRefFrame])throws {
            guard var model=candidate,let independent,rearmRecords==nil,
                  s.id==binding,s.io.oneChannel?.input==input,s.io.key==model.key
            else {throw RecordRing.invalid}
            try Self.check(s,frames)
            if let first=frames.first {
                guard first.ordinal==model.ordinal+1,first.header[14]==lastReferenceTicks,
                      model.matches(s,digest:first.tableSHA256,ordinal:first.ordinal,scales:first.scales)
                else {throw RecordRing.invalid}
            }
            rearmRecords=frames.count
            candidate=nil
            guard frames.count==buffer.limit else {rejection="missingRearm";return}
            do {
                var checks=[independent]
                for frame in frames {
                    let columns=QuadCalibration.columns(frame.bytes,groups:0..<(frame.bytes.count/8))
                    checks.append(try QuadInterleave.verify(model.result.fit,trainingHz:model.result.trainingHz,
                        columns:columns,near:nominalHz,zero:model.zeroCode))
                }
                model.confirmation = .init(ordinal:frames[0].ordinal,checks:checks)
                guard model.qualified else {throw QuadInterleave.Failure.unstable}
                candidate=model
            } catch let error as QuadInterleave.Failure {
                rejection=String(describing:error)
            }
        }
    }
}
