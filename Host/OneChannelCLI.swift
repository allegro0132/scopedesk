#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// One 5 GS/s record of one input, written to a new CSV file. The module is
/// back in the ordinary two-input mode when this returns, or it is closed.
enum OneChannelCLI {
    static let command="live-ref-5gs"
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
        let restoredTwoInput=true
        // NI does not specify this rate for the 5160.
        let voltageVerified=false,timebaseVerified=false
    }
    static func run(_ args:[String],stop:StreamStop)throws->Report {
        guard let q=OneChannel.Request(args,id:try LiveRefCLI.pin(args)) else {throw ScopeError("Usage:"+help)}
        let s=q.settings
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
        return Report(module:s.id,input:one.input,samples:frame.points,bandwidthMHz:s.io.bandwidth,
                      triggered:frame.hit,file:frame.hit ? q.file.path:nil,receipt:.init(frame),
                      cores:cores,worstCorePS:cores?.worstPS)
    }
}
#endif
