#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// Uses the same bounded record history as ScopeDesk. Only --save writes
/// a folder, after the last DMA has stopped and the lease has been returned.
/// The report separates triggers seen by the FPGA, records that arrived, and
/// records that were overwritten on the card, and gives the shortest interval
/// between two consecutive triggers as evidence of the rearm time. With
/// `fill` the run ends by itself once every requested record has arrived.
enum RecordRingCLI {
    struct Report:Encodable {
        let seconds:Double
        let points,divider:Int
        let policy:String
        // Records that fit the buffer, or the smaller requested count.
        let capacity,retained,replaced:Int
        let firstRetainedTrigger,lastRetainedTrigger:Int?
        let savedFolder:String?
        let armedUS,gapUS:UInt64
        // Only with `fill`: all requested records are here.
        let full:Bool?
        let triggers,received,overwritten,discarded,arms,restarts:Int
        let armedPercent,recordsPerSecond,megabytesPerSecond:Double
        // Between two records whose trigger numbers are adjacent.
        let shortestIntervalUS,longestIntervalUS:Double?
        let medianLatencyUS,longestLatencyUS,longestDMAUS,largestBacklog:Int?
        // Present if the FPGA's own rearm was refused or gave up.
        let softwareRearm:String?
        let softwareArms:Int
        // Minimum, median and maximum over the records, for the selected
        // input: at the reference, and the mean of the first and the last
        // 64 points. An old record in a slot shows up as a wrong slope.
        let referenceMV,startMV,endMV,triggerSample:[Double]?
    }
    static func run(_ args:[String],stop:StreamStop) throws -> Report {
        var args=args,buffer=RecordRing.Buffer.circular
        var destination:URL?
        if args.count>=11,args[args.count-2]=="--save" {
            guard let path=args.last,!path.isEmpty else {throw LiveRefFrame.invalid}
            destination=URL(fileURLWithPath:path,isDirectory:true)
            args.removeLast(2)
        }
        if let last=args.last,last=="circular" || last=="fill" || last.hasPrefix("fill:") {
            if last != "circular" {buffer = .full}
            if last.hasPrefix("fill:") {
                guard let n=Int(last.dropFirst(5)),n>0 else {throw LiveRefFrame.invalid}
                buffer.limit=n
            }
            args.removeLast()
        }
        guard (9...14).contains(args.count),args[0]=="live-ref-stream",let seconds=Int(args[8]),
              (1...600).contains(seconds) else {throw LiveRefFrame.invalid}
        // Accept the nominal 2 GiB depth too. The report and export
        // always give the number of valid points after guard removal.
        if args[7]==String(2*PXIeDeepGroups) {args[7]=String(LiveRefSettings.largestRecord)}
        let extra=Array(args[9...]),placed=extra.first.map {$0.hasPrefix("pre")} ?? false
        let options=["live-ref-fast"]+Array(args[1...7])+["1"]+(placed ? extra:["pre50"]+extra)
        let id=try LiveRefCLI.pin(args)
        let (settings,_)=try LiveRefCLI.settings(options,id:id,records:true)
        buffer.memory=try RecordRing.Memory(Chassis.scan().fleetEndpoint(id).probe) ?? .mib512
        guard RecordRing.supports(settings),buffer.total(settings.points) != nil else {throw LiveRefFrame.invalid}
        let capacity=buffer.capacity(settings.points)
        var history=LiveRefHistory(capacity:capacity,policy:buffer.policy)
        var counters=RecordRing.Counters(),last:LiveRefFrame?
        var shortest:Double?,longest:Double?,latency=[Int](),dma:Int?,backlog:Int?
        var software:String?,arms=0,received=0
        var reference=[Double](),start=[Double](),end=[Double](),positions=[Double]()
        let began=ProcessInfo.processInfo.systemUptime
        let timer=DispatchSource.makeTimerSource(queue:.global(qos:.userInitiated))
        timer.schedule(deadline:.now()+Double(seconds))
        timer.setEventHandler {stop.request()}
        timer.resume()
        defer {timer.cancel()}
        try LiveRefRun.stream(settings,buffer:buffer,stop:stop,generation:FleetNative.coordinator.generation) {update in
            let elapsed=ProcessInfo.processInfo.systemUptime-began
            switch update {
            case .records(let frames,let next):
                try history.append(frames,next,seconds:elapsed)
                counters=next
                received+=frames.count
                for frame in frames {
                    guard let event=frame.event else {throw RecordRing.invalid}
                    if let old=last,old.event?.number==event.number-1,old.event?.run==event.run,
                       let interval=frame.timing.flatMap({t in old.timing.flatMap {t.interval(since:$0)}}) {
                        let us=interval.nominalNS*0.001
                        shortest=min(shortest ?? us,us);longest=max(longest ?? us,us)
                    }
                    if latency.count<200_000 {
                        latency.append(Int(event.latencyUS))
                        positions.append(frame.zero)
                        func mean(_ first:Int)->Double {(first..<first+64).reduce(0) {$0+frame.value($1,input:settings.input)}/64}
                        if let level=frame.measuredAtRef {reference.append(level)}
                        start.append(mean(0));end.append(mean(frame.points-64))
                    }
                    dma=max(dma ?? 0,event.dmaUS);backlog=max(backlog ?? 0,event.backlog)
                    last=frame
                }
            case .softwareRearm(let code):
                history=LiveRefHistory(capacity:capacity,policy:buffer.policy)
                software=code
            case .frame(let frame):
                try history.append(frame,seconds:elapsed)
                arms+=1
                if frame.hit {received+=1}
                if software==nil {software="this buffer policy or rearm is not offered by the driver"}
            }
            return !stop.requested
        }
        let time=ProcessInfo.processInfo.systemUptime-began
        latency.sort()
        func spread(_ values:[Double])->[Double]? {
            let v=values.sorted()
            return v.isEmpty ? nil:[v[0],v[v.count/2],v[v.count-1]]
        }
        let rate=Double(received)/time
        let saved=try destination.flatMap {history.frames.isEmpty ? nil:try RecordFile.save(history,in:$0).path}
        return Report(seconds:time,points:settings.points,divider:settings.io.divider,policy:buffer.policy == .fill ? "fill":"circular",capacity:capacity,
                      retained:history.frames.count,replaced:history.hits-history.frames.count,
                      firstRetainedTrigger:history.frames.first?.id,lastRetainedTrigger:history.frames.last?.id,
                      savedFolder:saved,armedUS:counters.armedUS,gapUS:counters.gapUS,
                      full:buffer.policy == .fill ? history.full:nil,
                      triggers:software==nil ? counters.triggers:received+history.discardedAtStop,received:received,
                      overwritten:counters.overwritten,discarded:counters.discarded+history.discardedAtStop,
                      arms:software==nil ? counters.arms:arms,
                      restarts:counters.restarts,armedPercent:100*(counters.armedRatio ?? 0),recordsPerSecond:rate,
                      megabytesPerSecond:rate*Double(settings.points)*4e-6,shortestIntervalUS:shortest,
                      longestIntervalUS:longest,medianLatencyUS:latency.isEmpty ? nil:latency[latency.count/2],
                      longestLatencyUS:latency.last,longestDMAUS:dma,largestBacklog:backlog,
                      softwareRearm:software,softwareArms:arms,
                      referenceMV:spread(reference),startMV:spread(start),endMV:spread(end),triggerSample:spread(positions))
    }
}
#endif
