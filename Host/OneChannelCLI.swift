#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// One 5 GS/s record of one input, written to a new CSV file. The module is
/// back in the ordinary two-input mode when this returns, or it is closed.
enum OneChannelCLI {
    static let command="live-ref-5gs"
    static let stepCommand="module-5gs-step-disconnected"
    static let stepHelp="\nPXIeHost module-5gs-step-disconnected <port> <0xentryID> <serviceID> ch0|ch1 rising|falling    Disconnect all cables. One 5 GS/s comparator capture on the manually prepared 1 Vpp, 20 MHz, high-Z input. Moves the internal bias once back to center. No panel output. Returns diagnostic raw data."
    static func step(_ args:[String],stop:StreamStop)throws->Report {
        guard args.count==6,args[0]==stepCommand,let input=["ch0":0,"ch1":1][args[4]],
              let one=OneChannel(input),["rising","falling"].contains(args[5]) else {
            throw ScopeError("Usage:"+stepHelp)
        }
        let id=try LiveRefCLI.pin(args),rising=args[5]=="rising"
        let s=LiveRefSettings(id:id,input:input,rising:rising,steps:rising ? -16:16,
                              points:65536,diagnostic:true,quarter:2,io:LiveRefIO(oneChannel:one))
        guard s.choice != nil,!stop.requested,try Chassis.scan().fleetDevices().contains(where:{
            $0.id==id && $0.supportsOneChannel && $0.liveRefAvailable && $0.front==s.io.frontPreset
        }) else {throw OneChannel.Failure.unsupported}
        var record:LiveRefFrame?
        try LiveRefRun.run(s,stop:stop,generation:FleetNative.coordinator.generation) {frame in
            record=frame
            return false
        }
        guard let frame=record,frame.settings==s,frame.hit,frame.points==s.samples else {throw LiveRefFrame.invalid}
        return Report(module:id,input:input,samples:frame.points,bandwidthMHz:s.io.bandwidth,
                      triggered:true,file:nil,receipt:.init(frame),cores:try OneChannel.Cores(frame,toneHz:nil),
                      worstCorePS:nil,relativeCalibration:nil)
    }
    static let referenceCommand=QuadReference.command
    static let referenceHelp="\nPXIeHost module-5gs-reference-disconnected <port> <0xentryID> <serviceID> ch0|ch1 band20|band175|band300 [--rearm] [--save <directory>]    Disconnect this module completely. Capture two internal reference records on one 1 Vpp high-Z input. Report DMA order, relative gain and skew if independently verified. Use --rearm to check two more records after a new ADC alignment if the first pair passes. Only --save writes raw reference records. No persistent device changes."
    static func reference(_ args:[String],stop:StreamStop)throws->QuadReference.Survey {
        guard let request=QuadReference.Request(args) else {throw ScopeError("Usage"+referenceHelp)}
        let id=try LiveRefCLI.pin(args)
        let s=QuadReference.settings(id,one:request.one,band:request.band)
        guard !stop.requested,try Chassis.scan().fleetDevices().contains(where:{
            $0.id==id && $0.supportsQuadReference && $0.liveRefAvailable && $0.outputNotice==nil && $0.adcCheckNotice==nil
        }) else {throw OneChannel.Failure.unsupported}
        let result=try LiveRefRun.quadReference(s,stop:stop,generation:FleetNative.coordinator.generation,
                                               confirmReentry:request.confirmReentry)
        var report=result.survey
        if let directory=request.destination,result.count>0,!stop.requested {
            report.archive=try result.save(in:directory).path
        }
        return report
    }
    static let help="\nPXIeHost live-ref-5gs <port> <0xentryID> <serviceID> ch0|ch1 <trigger 0|1> rising|falling <mV> 8192|32768|131072 pre25|pre50|pre75 band20|band175|band300 <new.csv> [tone MHz]    One record with all four ADC cores on one input, 200 ps per sample. The other input is not sampled. Prepare the module at 1 Vpp and the same bandwidth first. With a known sine on the input, the tone frequency checks the order of the cores."
    struct Report:Encodable {
        let module:FleetBinding
        let input,samples:Int
        let sampleRateHz=OneChannel.hz
        let bandwidthMHz:Int
        let triggered:Bool
        let file:String?
        let receipt:LiveRefCLI.Receipt
        let cores:OneChannel.Cores?
        let worstCorePS:Double?
        // Letters A-D in the diagnostic CSV are column aliases. Its
        // ordering is fixed for compatibility, even if a new fit differs.
        let provisionalCSVOrder=OneChannel.order
        let physicalCoreIdentityVerified=false
        let relativeCalibration:QuadCalibration?
        let restoredTwoInput=true
        // NI does not specify this rate for the 5160.
        let voltageVerified=false,timebaseVerified=false
    }
    static func run(_ args:[String],stop:StreamStop)throws->Report {
        guard let q=OneChannel.Request(args,id:try LiveRefCLI.pin(args)) else {throw ScopeError("Usage:"+help)}
        var s=q.settings
        if s.io.analogCorrection,s.io.oneChannel?.input==s.input,(-16...16).contains(s.steps) {
            s.correction=LiveRefAlignmentCache.load(s.id,source:s.source,steps:s.steps,quadInput:s.input)
        }
        guard !FileManager.default.fileExists(atPath:q.file.path) else {
            throw ScopeError("The file already exists: "+q.file.path)
        }
        guard !stop.requested,try Chassis.scan().fleetDevices().contains(where:{
            $0.id==s.id && $0.supportsOneChannel && $0.liveRefAvailable
        }) else {throw OneChannel.Failure.unsupported}
        var captured:LiveRefFrame?
        try LiveRefRun.run(s,stop:stop,generation:FleetNative.coordinator.generation) {frame in
            captured=frame
            return false
        }
        guard let frame=captured,let one=s.io.oneChannel else {throw SD200Plan.changed}
        // The record is safe on disk before any analysis can refuse it.
        if frame.hit {try Data(one.csv(frame).utf8).write(to:q.file,options:.withoutOverwriting)}
        let cores=frame.hit ? try? OneChannel.Cores(frame,toneHz:q.toneHz):nil
        // This one-record diagnostic can cross-validate two halves, but
        // cannot independently verify the next arm or populate the cache.
        let relative=q.toneHz.flatMap {try? QuadCalibration(reference:frame,near:$0)}
        return Report(module:s.id,input:one.input,samples:frame.points,bandwidthMHz:s.io.bandwidth,
                      triggered:frame.hit,file:frame.hit ? q.file.path:nil,receipt:.init(frame),
                      cores:cores,worstCorePS:cores?.worstPS,relativeCalibration:relative)
    }
}
#endif
