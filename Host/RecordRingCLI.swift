#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// Uses the same bounded record history as ScopeDesk. Only --save writes
/// a folder, after the last DMA has stopped and the lease has been returned.
/// The report separates triggers seen by the FPGA, records that arrived, and
/// records that were overwritten on the card, and gives the shortest interval
/// between two consecutive triggers as evidence of the rearm time. With
/// `fill` the run ends by itself once every requested record has arrived.
enum RecordRingCLI {
    // Explicitly opt in on disconnected inputs. Always leave the defaults high-Z.
    static func loads(_ args:inout [String],pair:Bool=false)throws->(Int,Int) {
        guard let last=args.last,last.hasPrefix("disconnected-50r:") else {return (0,0)}
        let bits=last.split(separator:":",omittingEmptySubsequences:false)
        let options=["none":0,"0":1,"1":2,"01":3]
        guard bits.count==(pair ? 3:2),let a=options[String(bits[1])],
              let b=options[pair ? String(bits[2]):"none"],a+b>0 else {throw RecordRing.invalid}
        args.removeLast()
        return (a,b)
    }
    struct Report:Encodable {
        let recordsPerGroup,recordsPerArm,holdoffUS:Int
        let comparatorTicks:UInt64
        let splitPair:Bool
        let seconds:Double
        let points,divider:Int
        let sampledInput:Int?
        let triggerInput:Int
        let nominalRateHz:Double
        let dmaOrderVerified:Bool?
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
        let (load,_)=try loads(&args)
        guard (9...17).contains(args.count),args[0]=="live-ref-stream",let seconds=Int(args[8]),
              (1...600).contains(seconds) else {throw LiveRefFrame.invalid}
        let extra=Array(args[9...]),placed=extra.first.map {$0.hasPrefix("pre")} ?? false
        let options=["live-ref-fast"]+Array(args[1...7])+["1"]+(placed ? extra:["pre50"]+extra)
        let id=try LiveRefCLI.pin(args)
        let settings=try LiveRefCLI.recordSettings(options,id:id,load:load)
        let sampled=settings.io.oneChannel?.input
        buffer.memory=try RecordRing.Memory(Chassis.scan().fleetEndpoint(id).probe) ?? .mib512
        let plan=settings.grouped ? try RecordGroupPlan(settings,buffer:buffer):nil
        guard plan != nil || (RecordRing.supports(settings) && buffer.total(settings.points) != nil) else {throw LiveRefFrame.invalid}
        let capacity=plan?.capacity ?? buffer.capacity(settings.points)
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
        func accept(_ update:RecordRing.Update,group:RecordGroupUpdate?=nil)throws->Bool {
            let elapsed=ProcessInfo.processInfo.systemUptime-began
            if let group {
                try history.appendGroup(group.source,partial:group.partial,seconds:elapsed)
            } else {try history.append(update,seconds:elapsed)}
            if let totals=history.stream {counters=totals}
            switch update {
            case .records(let frames,_):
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
                        func mean(_ first:Int)->Double {(first..<first+64).reduce(0) {$0+frame.value($1,input:sampled ?? settings.input)}/64}
                        if let level=frame.measuredAtRef {reference.append(level)}
                        start.append(mean(0));end.append(mean(frame.points-64))
                    }
                    dma=max(dma ?? 0,event.dmaUS);backlog=max(backlog ?? 0,event.backlog)
                    last=frame
                }
            case .softwareRearm(let code):
                software=code
            case .frame(let frame):
                arms+=1
                if frame.hit {received+=1}
                if software==nil {software="this buffer policy or rearm is not offered by the driver"}
            }
            return !stop.requested
        }
        if let plan {
            try RecordGroupRun.run(plan,stop:stop,generation:FleetNative.coordinator.generation) {group in
                try accept(.records(group.source.frames,group.source.counters),group:group)
            }
        } else {
            try LiveRefRun.stream(settings,buffer:buffer,stop:stop,generation:FleetNative.coordinator.generation,receive:{try accept($0)})
        }
        let time=ProcessInfo.processInfo.systemUptime-began
        latency.sort()
        func spread(_ values:[Double])->[Double]? {
            let v=values.sorted()
            return v.isEmpty ? nil:[v[0],v[v.count/2],v[v.count-1]]
        }
        let rate=Double(received)/time
        let saved=try destination.flatMap {history.frames.isEmpty ? nil:try RecordFile.save(history,in:$0).path}
        return Report(recordsPerGroup:settings.segments,recordsPerArm:plan==nil ? 0:settings.armRecords,
                      holdoffUS:settings.holdoff.us,comparatorTicks:settings.comparatorTicks,splitPair:settings.splitPair,
                      seconds:time,points:settings.samples,divider:settings.io.divider,
                      sampledInput:sampled,triggerInput:settings.input,nominalRateHz:1e9/settings.io.sampleNS,
                      dmaOrderVerified:sampled==nil ? nil:(last?.fourCoreOrderMeasured ?? false),
                      policy:buffer.policy == .fill ? "fill":"circular",capacity:capacity,
                      retained:history.frames.count,replaced:history.hits-history.frames.count,
                      firstRetainedTrigger:history.frames.first?.id,lastRetainedTrigger:history.frames.last?.id,
                      savedFolder:saved,armedUS:counters.armedUS,gapUS:counters.gapUS,
                      full:buffer.policy == .fill ? history.full:nil,
                      triggers:history.stream?.triggers ?? (received+history.discardedAtStop),received:received,
                      overwritten:counters.overwritten,discarded:history.discarded,
                      arms:history.stream?.arms ?? arms,
                      restarts:counters.restarts,armedPercent:100*(counters.armedRatio ?? 0),recordsPerSecond:rate,
                      megabytesPerSecond:rate*Double(settings.points)*4e-6,shortestIntervalUS:shortest,
                      longestIntervalUS:longest,medianLatencyUS:latency.isEmpty ? nil:latency[latency.count/2],
                      longestLatencyUS:latency.last,longestDMAUS:dma,largestBacklog:backlog,
                      softwareRearm:software,softwareArms:arms,
                      referenceMV:spread(reference),startMV:spread(start),endMV:spread(end),triggerSample:spread(positions))
    }
}
/// A plain live-bus request never drives a front-panel connector. Only
/// the explicitly named, bounded fixture can enable a bounded 1 kHz
/// reference on P3 for the P3 PFI 1 -> 10x -> P2 CH 0 loopback.
enum RecordGroupCLI {
    struct Record:Encodable {
        let id,segment,ordinal:Int
        let ref,begin,written:UInt64
        let zero:Double
        let measuredMV:Double?
        let beforeMV,afterMV:Double
        let event:RecordRing.Event
        init(_ f:LiveRefFrame)throws {
            guard let e=f.event else {throw RecordRing.invalid}
            id=f.id;segment=f.segment;ordinal=f.ordinal
            ref=f.reference;begin=f.header[16]&((1<<61)-1);written=f.header[22]
            zero=f.zero;measuredMV=f.measuredAtRef;event=e
            // Keep the 16-sample means on opposite sides of the
            // crossing even when 160 ns spans fewer than eight samples.
            let dt=max(16,400/f.settings.io.divider)
            func mean(_ at:Int)->Double {
                let first=min(f.points-16,max(0,at-8))
                return (first..<first+16).reduce(0.0){$0+f.value($1,input:f.settings.input)}/16
            }
            beforeMV=mean(Int(f.zero)-dt)
            afterMV=mean(Int(f.zero)+dt)
        }
    }
    struct Member:Encodable {
        let arms:[RecordArm]
        let records:[Record]
        let counters:RecordRing.Counters
        init(_ m:RecordGroupUpdate.Member)throws {
            arms=m.arms;records=try m.frames.map(Record.init);counters=m.counters
        }
    }
    struct Group:Encodable {
        let source,listener:Member
        let complete,partial:Bool
        let intervalErrorTicks:[Int64]
    }
    struct Report:Encodable {
        let source,listener:FleetBinding
        let input:String
        let rising,fixture,splitPair:Bool
        let points,divider,position,holdoffUS,recordsPerArm,recordsPerGroup:Int
        let requested,completed,capacity,retained,replaced:Int
        let stopped:Bool
        let savedFolder:String?
        let seconds:Double
        let groups:[Group]
    }
    static func parse(_ args:[String],lead:FleetBinding,peer:FleetBinding)throws->(RecordGroupPlan,Int) {
        var args=args
        let loads=try RecordRingCLI.loads(&args,pair:true)
        guard loads==(0,0) || args.first=="live-bus-records" else {throw RecordRing.invalid}
        guard (13...19).contains(args.count),["live-bus","live-bus-records","live-bus-pfi1-10x"].contains(args[0]),
              ["0","1","trig"].contains(args[7]) else {throw RecordRing.invalid}
        var input=["live-ref-fast"]+Array(args[1...3])+Array(args.dropFirst(7))
        if input[7]==String(2*PXIeDeepGroups) {input[7]=String(LiveRefSettings.largestRecord)}
        let (setup,n)=try LiveRefCLI.settings(input,id:lead,records:true,load:loads.0)
        var s=setup
        if !s.paged {s.compactGroup=true}
        guard let p=LiveRefSettings.position(args[12]),p==s.position else {throw RecordRing.invalid}
        let bus=try LiveBusPlan(s,listener:peer,listenerLoad:loads.1)
        let wanted=n*s.segments
        let buffer:RecordRing.Buffer=wanted<=RecordGroupPlan.capacity(bus.source) ? .init(policy:.fill,limit:wanted):.circular
        return (try RecordGroupPlan(bus.source,bus:bus,buffer:buffer),n)
    }
    static func run(_ args:[String],stop:StreamStop)throws->Report {
        var args=args,destination:URL?
        if args.count>=15,args[args.count-2]=="--save" {
            guard let path=args.last,!path.isEmpty else {throw RecordRing.invalid}
            destination=URL(fileURLWithPath:path,isDirectory:true)
            args.removeLast(2)
        }
        let a=try LiveRefCLI.pin(args),b=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        let (plan,n)=try parse(args,lead:a,peer:b)
        let fixture=args[0]=="live-bus-pfi1-10x",s=plan.source
        var tx=LiveRefHistory(capacity:plan.capacity,policy:plan.buffer.policy),rx=tx
        var list=[Group](),completed=0,prior:(UInt64,UInt64)?
        let began=ProcessInfo.processInfo.systemUptime
        let timer=DispatchSource.makeTimerSource(queue:.global(qos:.userInitiated))
        // A disconnected or misplaced probe must end the test without
        // a manual interrupt. Normal live-bus waits until hit or SIGINT.
        if fixture {
            let seconds=Double(s.leadTicks+s.trailTicks)*6.4e-9
            timer.schedule(deadline:.now()+Double(plan.calls*n)*(8+seconds*Double(s.armRecords+1)+Double(s.points)/40e6))
            timer.setEventHandler {stop.request()}
        }
        timer.resume()
        defer {timer.cancel()}
        try RecordGroupRun.run(plan,stop:stop,generation:FleetNative.coordinator.generation,loopbackGroups:fixture ? n:0) {u in
            guard let peer=u.listener else {throw RecordRing.invalid}
            let elapsed=ProcessInfo.processInfo.systemUptime-began
            try tx.appendGroup(u.source,partial:u.partial,seconds:elapsed)
            try rx.appendGroup(peer,partial:u.partial,seconds:elapsed)
            var errors=[Int64]()
            for (a,b) in zip(u.source.frames,peer.frames) {
                if let old=prior {errors.append(Int64(a.reference-old.0)-Int64(b.reference-old.1))}
                prior=(a.reference,b.reference)
            }
            list.append(Group(source:try Member(u.source),listener:try Member(peer),
                              complete:u.complete,partial:u.partial,intervalErrorTicks:errors))
            if u.complete {completed+=1}
            return completed<n && !stop.requested
        }
        let time=ProcessInfo.processInfo.systemUptime-began
        let path=try destination.flatMap {tx.frames.isEmpty ? nil:try RecordFile.save(tx,listener:rx,in:$0).path}
        return Report(source:a,listener:b,input:s.io.label(s.input),rising:s.rising,fixture:fixture,splitPair:s.splitPair,
            points:s.points,divider:s.io.divider,position:s.position,holdoffUS:s.holdoff.us,recordsPerArm:s.armRecords,
            recordsPerGroup:s.segments,requested:n,completed:completed,capacity:plan.capacity,retained:tx.frames.count,
            replaced:tx.hits-tx.frames.count,stopped:stop.requested,savedFolder:path,seconds:time,groups:list)
    }
}
#endif
