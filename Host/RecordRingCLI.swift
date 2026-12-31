#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// Measures the hardware-rearmed Live path on one module. Nothing is saved.
/// The report separates triggers seen by the FPGA, records that arrived, and
/// records that were overwritten on the card, and gives the shortest interval
/// between two consecutive triggers as evidence of the rearm time.
enum RecordRingCLI {
    struct Report:Encodable {
        let seconds:Double
        let points:Int
        let triggers,received,overwritten,discarded,arms,restarts:Int
        let armedPercent,recordsPerSecond,megabytesPerSecond:Double
        // Between two records whose trigger numbers are adjacent.
        let shortestIntervalUS,longestIntervalUS:Double?
        let medianLatencyUS,longestLatencyUS,longestDMAUS,largestBacklog:Int?
        // Present if the FPGA's own rearm was refused or gave up.
        let softwareRearm:String?
        let softwareArms:Int
    }
    static func run(_ args:[String],stop:StreamStop) throws -> Report {
        guard (9...13).contains(args.count),args[0]=="live-ref-stream",let seconds=Int(args[8]),
              (1...600).contains(seconds) else {throw LiveRefFrame.invalid}
        let options=["live-ref-fast"]+Array(args[1...7])+["1"]+(args.count>9 ? Array(args[9...]):["pre50"])
        let (settings,_)=try LiveRefCLI.settings(options,id:LiveRefCLI.pin(args))
        guard RecordRing.supports(settings) else {throw LiveRefFrame.invalid}
        var counters=RecordRing.Counters(),last:LiveRefFrame?
        var shortest:Double?,longest:Double?,latency=[Int](),dma:Int?,backlog:Int?
        var software:String?,arms=0
        let began=ProcessInfo.processInfo.systemUptime
        let timer=DispatchSource.makeTimerSource(queue:.global(qos:.userInitiated))
        timer.schedule(deadline:.now()+Double(seconds))
        timer.setEventHandler {stop.request()}
        timer.resume()
        defer {timer.cancel()}
        try LiveRefRun.stream(settings,stop:stop,generation:FleetNative.coordinator.generation) {update in
            switch update {
            case .records(let frames,let next):
                counters=next
                for frame in frames {
                    guard let event=frame.event else {throw RecordRing.invalid}
                    if let old=last,old.event?.number==event.number-1,old.event?.run==event.run,
                       let interval=frame.timing.flatMap({t in old.timing.flatMap {t.interval(since:$0)}}) {
                        let us=interval.nominalNS*0.001
                        shortest=min(shortest ?? us,us);longest=max(longest ?? us,us)
                    }
                    if latency.count<200_000 {latency.append(Int(event.latencyUS))}
                    dma=max(dma ?? 0,event.dmaUS);backlog=max(backlog ?? 0,event.backlog)
                    last=frame
                }
            case .softwareRearm(let code):software=code
            case .frame:
                arms+=1
                if software==nil {software="not offered by this driver"}
            }
            return !stop.requested
        }
        let time=ProcessInfo.processInfo.systemUptime-began
        latency.sort()
        let rate=Double(counters.received)/time
        return Report(seconds:time,points:settings.points,triggers:counters.triggers,received:counters.received,
                      overwritten:counters.overwritten,discarded:counters.discarded,arms:counters.arms,
                      restarts:counters.restarts,armedPercent:100*(counters.armedRatio ?? 0),recordsPerSecond:rate,
                      megabytesPerSecond:rate*Double(settings.points)*4e-6,shortestIntervalUS:shortest,
                      longestIntervalUS:longest,medianLatencyUS:latency.isEmpty ? nil:latency[latency.count/2],
                      longestLatencyUS:latency.last,longestDMAUS:dma,largestBacklog:backlog,
                      softwareRearm:software,softwareArms:arms)
    }
}
#endif
