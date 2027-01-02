#if PXIE_NATIVE_DESK && os(macOS)
import Foundation
import Darwin

/// The per-port key limits preference growth. It is not the identity
/// check: a different service, boot, EEPROM image or device cannot reuse it.
enum LiveRefAlignmentCache {
    static let boot:String = {
        var buffer=[CChar](repeating:0,count:64),n=buffer.count
        guard sysctlbyname("kern.bootsessionuuid",&buffer,&n,nil,0)==0,n==37,
              let uuid=UUID(uuidString:String(cString:buffer)) else {return ""}
        return uuid.uuidString
    }()
    static func key(_ id:FleetBinding,_ source:LiveRefComparator,_ band:UInt32?,exactStep:Int?=nil,quadInput:Int?=nil)->String {
        "LiveRef.v3.\(id.port).CH\(source.input).\(source.rising ? "rise":"fall")"+(band.map{".MHz\($0)"} ?? "") +
            (exactStep.map{".step\($0)"} ?? "") + (quadInput.map{".quad\($0)"} ?? "")
    }
    static func load(_ id:FleetBinding,source:LiveRefComparator,hash:String?=nil,bandMHz:UInt32?=nil,
                     steps:Int?=nil,quadInput:Int?=nil)->LiveRefCorrection? {
        guard source.valid,LiveRefIO.calibrationBand(bandMHz),
              quadInput==nil || (source.input==quadInput && bandMHz==nil) else {return nil}
        let board=quadInput==nil ? NativeBoardCalibration.load(id,hash:hash,full:true,bandMHz:bandMHz):nil
        return resolve(id,source:source,hash:hash,bandMHz:bandMHz,steps:steps,board:board,quadInput:quadInput) {
            UserDefaults.standard.data(forKey:$0)
        }
    }
    /// Prefer the most recent complete measurement for this level. A
    /// mismatched or damaged single-level entry cannot mask a full sweep.
    static func resolve(_ id:FleetBinding,source:LiveRefComparator,hash:String?,bandMHz:UInt32?,
                        steps:Int?,board:NativeBoardCalibration.Report?,quadInput:Int?=nil,
                        read:(String)->Data?)->LiveRefCorrection? {
        var chosen=board?.comparators.first(where:{$0.source==source && $0.quadInput==quadInput})
        var through=quadInput==nil ? (board?.through ?? 0):0
        var keys:[Int?]=[nil]
        if let steps,LiveRefAlignment.canCheck(steps,source,bandMHz) {keys.append(steps)}
        for exact in keys {
            guard let data=read(key(id,source,bandMHz,exactStep:exact,quadInput:quadInput)),data.count<=32768,
                  let entry=try? JSONDecoder().decode(LiveRefAlignment.self,from:data),
                  entry.source==source,entry.exactStep==exact,let n=entry.points.last?.ordinal,n>through,
                  let fit=try? entry.checked(for:id,boot:boot,hash:hash ?? entry.tableSHA256,bandMHz:bandMHz,quadInput:quadInput)
            else {continue}
            through=n;chosen=fit
        }
        return chosen
    }
    static func save(_ entry:LiveRefAlignment)throws->LiveRefCorrection {
        let correction=try entry.checked(for:entry.id,boot:boot,hash:entry.tableSHA256,bandMHz:entry.bandMHz,quadInput:entry.quadInput)
        let data=try JSONEncoder().encode(entry)
        guard data.count<=32768 else {throw LiveRefAlignment.invalid}
        UserDefaults.standard.set(data,forKey:key(entry.id,entry.source,entry.bandMHz,exactStep:entry.exactStep,quadInput:entry.quadInput))
        guard load(entry.id,source:entry.source,hash:entry.tableSHA256,bandMHz:entry.bandMHz,steps:entry.exactStep,quadInput:entry.quadInput)==correction else {throw LiveRefAlignment.invalid}
        return correction
    }
}

/// One exclusive device lease, one immutable table. Each transition is
/// independently stopped, unmapped from DMA and verified by the host.
final class LiveRefCalibrationRun {
    let id:FleetBinding
    let source:LiveRefComparator
    private var rows=[LiveRefAlignment.Point]()
    private var hash:String?
    private(set) var result:LiveRefAlignment?
    let bandMHz:UInt32?
    let oneChannel:OneChannel?
    private let resolveTiming:Bool
    private let exactStep:Int?
    private var timing:LiveRefAlignment.Timing?
    private var training=[LiveRefAlignment.Window]()
    private var commands:[Int] {LiveRefAlignment.Timing.controlSteps+LiveRefAlignment.fit}
    init(_ id:FleetBinding,source:LiveRefComparator,bandMHz:UInt32?=nil,fitOnly:Bool=false,exactStep:Int?=nil,oneChannel:OneChannel?=nil) {
        self.oneChannel=oneChannel
        self.exactStep=exactStep
        self.id=id;self.source=source;self.bandMHz=bandMHz
        resolveTiming = !fitOnly && LiveRefAlignment.Timing.applies(source,bandMHz)
    }
    func request(_ steps:Int)->LiveRefSettings {
        LiveRefSettings(id:id,input:source.input,rising:source.rising,steps:steps,points:65536,
                        diagnostic:true,traverse:true,quarter:oneChannel==nil ? 0:2,
                        io:LiveRefIO(oneChannel:oneChannel,bandMHz:bandMHz))
    }
    func rejection(_ sample:Int,cause:LiveRefAlignment.Rejected)->LiveRefAlignment.Rejected {
        let diagnostic=rows.count==LiveRefAlignment.fit.count ? try? LiveRefAlignment.FitCheck(rows):nil
        return .init(sample:sample,source:source,fit:diagnostic,
                     total:exactStep==nil ? LiveRefAlignment.count(source,bandMHz):LiveRefAlignment.exactCount,
                     validation:cause.validation,timingIssue:cause.timingIssue)
    }
    var first:LiveRefSettings {request(resolveTiming ? commands[0]:LiveRefAlignment.fit[0])}
    func next(_ frame:LiveRefFrame,hash:String)throws->LiveRefSettings? {
        guard result==nil,hash.utf8.count==64,self.hash==nil || self.hash==hash
        else {throw LiveRefAlignment.invalid}
        self.hash=hash
        if resolveTiming && timing==nil {
            guard training.count<commands.count,frame.settings==request(commands[training.count])
            else {throw LiveRefAlignment.invalid}
            training.append(try LiveRefAlignment.Window(frame))
            if training.count<commands.count {return request(commands[training.count])}
            defer {training.removeAll(keepingCapacity:false)}
            let (fit,points)=try LiveRefAlignment.Timing.estimate(training)
            timing=fit
            rows=points
        } else {
            guard let expected=try LiveRefAlignment.nextStep(rows,anchor:timing?.anchorMV,exactStep:exactStep),
                  frame.settings==request(expected) else {throw LiveRefAlignment.invalid}
            if let timing {
                let point=try LiveRefAlignment.Window(frame).pick(timing.leadPS)
                guard point.valid else {
                    throw LiveRefAlignment.timingRejected(.measurement(rows.count+timing.controls.count+1))
                }
                rows.append(point)
            } else {
                rows.append(try LiveRefAlignment.Point.measure(frame))
            }
        }
        if let next=try LiveRefAlignment.nextStep(rows,anchor:timing?.anchorMV,exactStep:exactStep) {return request(next)}
        result=LiveRefAlignment(id:id,tableSHA256:hash,boot:LiveRefAlignmentCache.boot,
                                points:rows,timing:timing,source:source,exactStep:exactStep)
        return nil
    }
}

enum LiveRefDrain {
    static func run(decoder:LiveRefDecoder,control:UnsafeMutablePointer<PXIeLiveRefControl>,
                    address:UnsafeRawPointer,first:Int,prior:UInt64,stop:StreamStop,
                    bus:LiveBusExchange?=nil,call:@escaping ()throws->[UInt64],
                    receive:(LiveRefFrame)throws->Bool)throws->(LiveRefFrame,Bool) {
        let t=address.advanced(by:PXIeLiveRefTrailerOffset).assumingMemoryBound(to:PXIeLiveRefTrailer.self)
        let bad=LiveRefFrame.invalid
        let stamp=address.advanced(by:PXIeLiveBusOffset).assumingMemoryBound(to:PXIeLiveBusStamp.self)
        guard (decoder.settings.io.bus != nil)==(bus != nil) else {throw bad}
        var seen=PXIeLiveRefPublished(t)
        guard first>0,seen==0 || Int(seen)==first-1,PXIeLiveRefConsumed(control)==seen else {throw bad}
        var last:LiveRefFrame?,again=true
        let trace=address.advanced(by:PXIeLiveDMAOffset).assumingMemoryBound(to:PXIeLiveDMATrace.self)
        if bus?.passiveGate==true {PXIeLivePairPassiveReads(control)}
        else if bus?.gated==true {PXIeLivePairReads(control)}
        let job=LiveRefCall(call)
        // Do not call outward while the driver is waiting on an ACK
        // unless a full CPU copy and all receipt checks have succeeded.
        do {
            while true {
                let number=PXIeLiveRefPublished(t)
                if number==seen {
                    try bus?.poll(decoder.settings,stamp,ordinal:(last?.ordinal ?? (first-1))+1,previous:seen,control:control)
                    if let bus,bus.gated {
                        try bus.parked(decoder.settings,trace,ordinal:(last?.ordinal ?? (first-1))+1,
                                       previous:seen,control:control)
                    }
                    // Bound the handoff latency. A final release/acquire
                    // pair covers the race between completion and this poll.
                    if job.joined(waitUS:350) && PXIeLiveRefPublished(t)==seen {break}
                    continue
                }
                let ordinal=(last?.ordinal ?? (first-1))+1
                guard again,ordinal==number,PXIeLiveRefConsumed(control)==seen else {throw bad}
                let cycle=try LiveRefCycle(t.pointee,first:first,ordinal:ordinal)
                if let old=last?.cycle,cycle.gap(after:old)==nil {throw bad}
                let reply=FullAnalogAudit.words(Data(bytes:address,count:128),0,16)
                let groups=Int(reply[3]&0xffffffff)
                guard groups==0 || groups==decoder.settings.points/2 else {throw bad}
                let bytes=(decoder.settings.headerWords+groups*decoder.settings.segments)*8
                guard bytes<=PXIeLiveBusOffset else {throw bad}
                var frame=try decoder.decode(reply,Data(bytes:address,count:bytes),ordinal:ordinal,
                                             prior:last?.lastReference ?? prior,
                                             stopRequested:stop.requested,cycle:cycle)
                if let bus,bus.traceDMA {
                    guard bytes<=PXIeLiveDMAOffset else {throw bad}
                    if bus.gated {
                        guard PXIeLiveParked(trace)==PXIeLiveReadPermit(control) else {throw bad}
                    }
                    frame.transfer=try LiveBusTransfer(trace,frame,gated:bus.gated,passive:bus.passiveGate)
                }
                guard PXIeLiveRefPublished(t)==number,last.map({frame.follows($0)}) != false else {throw bad}
                last=frame
                if let bus {
                    again=try bus.accept(frame,stamp.pointee) && !frame.cancelled && !stop.requested
                } else {
                    again=try receive(frame) && !frame.cancelled && !stop.requested
                }
                // Renew only a normal passive receiver, after a verified
                // ordinal and a fresh lookup of this exact driver instance.
                // The driver sees this grant before the release-store ACK.
                if again && cycle.renewalOffered {
                    let s=decoder.settings
                    guard s.batch,s.hold,!s.diagnostic,
                          try Chassis.driverBinding(s.id.registryID)==s.id.serviceID else {throw SD200Plan.changed}
                    again = !stop.requested
                }
                let early=again && bus?.overlap==true && decoder.settings.io.bus == .source
                if again,let bus,decoder.settings.io.bus == .source {
                    if early {try bus.prepare(ordinal+1,control)}
                    else {again=try bus.permit(ordinal+1,control)}
                }
                PXIeLiveRefRenew(control,again && cycle.renewalOffered ? number:0)
                if !again {PXIeLiveRefCancel(control)}
                seen=number
                PXIeLiveRefAcknowledge(control,number)
                if early,let bus,try !bus.permit(ordinal+1,control) {throw bad}
            }
            let reply=try job.finish()
            guard let frame=last,frame.header.prefix(16).elementsEqual(reply),
                  PXIeLiveRefPublished(t)==seen,PXIeLiveRefConsumed(control)==seen else {throw bad}
            return (frame,again)
        } catch {
            bus?.abort(decoder.settings.id,error)
            // A missing ACK has a finite driver timeout. Never acknowledge
            // a rejected frame. STOP alone cannot authorize another arm.
            PXIeLiveRefCancel(control)
            _=try? job.finish()
            throw error
        }
    }
}

/// Shared by the desktop and the signed commissioning CLI. Run on a worker.
/// A lease and a process lock cover the same device, including final unmap.
enum LiveRefRun {
    static func checkClock(_ id:FleetBinding,_ q:ClockCheck.Request,generation:UUID)throws->ClockCheck {
        try inspect(id,generation:generation) {client,lease in try client.clockInput(q,lease:lease)}
    }
    static func testSquare(_ id:FleetBinding,stop:StreamStop,generation:UUID,panel:Bool=true)throws {
        try inspect(id,generation:generation) {client,lease in
            try client.moduleSquare(stop:stop,lease:lease,panel:panel)
        }
    }
    static func continuousSquare(_ id:FleetBinding,beat:TopazClient.SquareLease,
                                 generation:UUID)throws {
        try inspect(id,generation:generation) {client,lease in
            try client.moduleSquare(stop:StreamStop(),lease:lease,continuous:beat)
        }
    }
    static func output(_ id:FleetBinding,_ source:PanelOutput.Source,stop:StreamStop,generation:UUID,panel:Bool=false)throws->PanelOutput {
        try inspect(id,generation:generation) {client,lease in
            try client.panelOutput(source,stop:stop,lease:lease,panel:panel)
        }
    }
    static func adcBalance(_ id:FleetBinding,stop:StreamStop,generation:UUID,
                           progress:(Int)->Void)throws->ADCBalance? {
        try inspect(id,generation:generation) {client,lease in
            try client.adcBalance(lease:lease,stop:stop,progress:progress)
        }
    }
    static func adcMap(_ id:FleetBinding,stop:StreamStop,generation:UUID)throws->ADCMap {
        try inspect(id,generation:generation) {client,lease in try client.adcMap(lease:lease,stop:stop)}
    }
    static func adcTone(_ id:FleetBinding,extend:Bool,generation:UUID)throws->ADCSurvey {
        try inspect(id,generation:generation) {client,lease in try client.adcTone(lease:lease,extend:extend)}
    }
    static func temperature(_ id:FleetBinding,generation:UUID)throws->BoardTemperature {
        try inspect(id,generation:generation) {client,lease in
            var first=true
            return try client.temperature(lease:lease,first:&first)
        }
    }
    /// Stop after the three-level fit, before a correction could be
    /// selected, saved, or sent. Still require the normal release checks.
    static func training(_ id:FleetBinding,source:LiveRefComparator,band:UInt32?,
                         stop:StreamStop,generation:UUID)throws->[LiveRefAlignment.Point] {
        guard source.valid,LiveRefIO.calibrationBand(band) else {throw LiveRefAlignment.invalid}
        return try inspect(id,generation:generation) {client,lease in
            guard !stop.requested,!lease.cancelled(id),
                  let row=try Chassis.scan().fleetDevices().first(where:{$0.id==id}),
                  row.supportsInternalCal,row.liveRefAvailable,row.livePhaseStep==0,
                  row.front==LiveRefIO(bandMHz:band).frontPreset else {throw SD200Plan.changed}
            let run=LiveRefCalibrationRun(id,source:source,bandMHz:band,fitOnly:true)
            var points=[LiveRefAlignment.Point]()
            var hash:String?
            try client.liveReference(run.first,lease:lease,stop:stop,calibration:run) {f in
                guard let digest=f.tableSHA256,digest.utf8.count==64,hash==nil || hash==digest,
                      points.count<LiveRefAlignment.fit.count,
                      f.settings==run.request(LiveRefAlignment.fit[points.count]) else {throw SD200Plan.changed}
                hash=digest
                points.append(try LiveRefAlignment.Point.measure(f))
                return points.count<LiveRefAlignment.fit.count && !stop.requested
            }
            guard !stop.requested,!lease.cancelled(id),run.result==nil,points.count==LiveRefAlignment.fit.count,
                  try Chassis.driverBinding(id.registryID)==id.serviceID else {throw LiveRefAlignment.invalid}
            return points
        }
    }
    private static func inspect<T>(_ id:FleetBinding,generation:UUID,
                                    operation:(TopazClient,FleetCoordinator.Lease)throws->T)throws->T {
        try SD200Plan.checkedHost()
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.liveReference,on:id,inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let lock=try FleetReservation([id],shared:false)
        defer {withExtendedLifetime(lock) {}}
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                           reason:"ScopeDesk module check")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        do {
            let receipt=try operation(TopazClient(module:id),lease)
            try SD200Plan.checkedHost()
            return receipt
        } catch {
            if (error as? OneChannel.Failure)?.restored != true,
               let reason=lease.failure(error,for:id) {failures[id]=reason}
            throw error
        }
    }

    /// The CLI reads one diagnostic arm. To install coefficients, ScopeDesk
    /// also checks them across an exit and re-entry under the same exclusive
    /// lease. Never retry a missing trigger or a failed qualification.
    static func quadReference(_ s:LiveRefSettings,stop:StreamStop,generation:UUID,
                              confirmReentry:Bool=false)throws->QuadReference.Measurement {
        guard QuadReference.accepts(s) else {throw RecordRing.invalid}
        typealias Arm=QuadReference.Measurement.Arm
        let capture:QuadReference.Measurement?=try inspect(s.id,generation:generation) {client,lease in
            var first=true
            func arm()throws->Arm? {
                guard !stop.requested,!lease.cancelled(s.id) else {return nil}
                var frames=[LiveRefFrame]()
                // On return, liveRecords has checked the STOP proof,
                // ordinary mode, reference release and driver identity.
                let result=try client.liveRecords(s,buffer:QuadReference.buffer,lease:lease,stop:stop,
                    first:&first,base:.init(),quadReference:true) {batch,_ in
                    guard frames.count+batch.count<=QuadReference.buffer.limit else {throw RecordRing.invalid}
                    frames.append(contentsOf:batch)
                    return !stop.requested && !lease.cancelled(s.id)
                }
                guard !stop.requested,!lease.cancelled(s.id) else {return nil}
                guard let counters=result?.counters,let end=result?.summary,end.committed,end.arms==1,end.discarded==0,
                      end.published==frames.count,end.triggers==frames.count,
                      end.end==(frames.count==QuadReference.buffer.limit ? .full:.cancelled) else {throw RecordRing.invalid}
                return (frames,counters)
            }
            do {
                guard let initial=try arm() else {return nil}
                var result=try QuadReference.Measurement(s,initial)
                if confirmReentry,result.survey.candidate != nil {
                    guard let next=try arm() else {return nil}
                    try result.confirm(s,next)
                }
                return result
            } catch is CancellationError where stop.requested || lease.cancelled(s.id) {
                // A pre-arm cancellation must not flag a clean lease as
                // faulty. A failed restore is always a driver error.
                return nil
            }
        }
        guard let capture,!stop.requested else {throw CancellationError()}
        return capture
    }

    /// Hardware trigger into a record buffer, with the FPGA's own rearm if
    /// possible. The policy decides whether a full buffer ends the session.
    static func stream(_ settings:LiveRefSettings,buffer:RecordRing.Buffer = .circular,stop:StreamStop,generation:UUID,
                       receive:(RecordRing.Update)throws->Bool) throws {
        try inspect(settings.id,generation:generation) {client,lease in
            guard !stop.requested,!lease.cancelled(settings.id) else {return}
            do {try client.liveStream(settings,buffer:buffer,lease:lease,stop:stop,receive:receive)}
            catch is CancellationError where stop.requested || lease.cancelled(settings.id) {}
        }
    }
    static func run(_ settings:LiveRefSettings,stop:StreamStop,generation:UUID,
                    calibration:LiveRefCalibrationRun?=nil,
                    board:NativeBoardCalibration?=nil,
                    receive:(LiveRefFrame)throws->Bool) throws {
        try SD200Plan.checkedHost()
        let id=settings.id
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.liveReference,on:id,inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let lock=try FleetReservation([id],shared:false)
        defer {withExtendedLifetime(lock) {}}
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                           reason:"ScopeDesk hardware trigger")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        guard !stop.requested,!lease.cancelled(id) else {return}
        do {
            try TopazClient(module:id).liveReference(settings,lease:lease,stop:stop,
                                                      calibration:calibration,board:board,receive:receive)
            try SD200Plan.checkedHost()
        } catch {
            if !(error is LiveRefAlignment.Rejected),!(error is LiveRefDC.Rejected),!(error is ClockCheck.Rejected),
               (error as? OneChannel.Failure)?.restored != true,
               let reason=lease.failure(error,for:id) {failures[id]=reason}
            throw error
        }
        if let calibration {
            guard !stop.requested,!lease.cancelled(id),let entry=calibration.result,
                  try Chassis.driverBinding(id.registryID)==id.serviceID else {throw LiveRefAlignment.invalid}
            _=try LiveRefAlignmentCache.save(entry)
        }
        if let board {
            guard !stop.requested,!lease.cancelled(id),try Chassis.driverBinding(id.registryID)==id.serviceID
            else {throw LiveRefAlignment.invalid}
            try board.commit()
        }
    }
    static func selfCalibrate(_ id:FleetBinding,full:Bool,stop:StreamStop,generation:UUID,
                              bandMHz:UInt32?=nil,progress:(Int)->Void)throws->NativeBoardCalibration.Report {
        guard !LiveRefAlignmentCache.boot.isEmpty,LiveRefIO.calibrationBand(bandMHz) else {throw LiveRefAlignment.invalid}
        let board=NativeBoardCalibration(id,full:full,bandMHz:bandMHz)
        var n=0
        try run(board.first,stop:stop,generation:generation,board:board) {_ in
            n+=1
            progress(n)
            return !stop.requested
        }
        guard let report=board.report,n==(full ? NativeBoardCalibration.count(bandMHz):LiveRefDC.count)
        else {throw LiveRefAlignment.invalid}
        return report
    }
    static func calibrate(_ id:FleetBinding,source:LiveRefComparator,stop:StreamStop,generation:UUID,
                          bandMHz:UInt32?=nil,exactStep:Int?=nil,oneChannel:OneChannel?=nil,
                          receive:(LiveRefFrame)->Void)throws->LiveRefAlignment {
        if let oneChannel {
            guard oneChannel.input==source.input,bandMHz==nil,exactStep==nil else {throw LiveRefAlignment.invalid}
        }
        if let exactStep,!LiveRefAlignment.canCheck(exactStep,source,bandMHz) {throw LiveRefAlignment.invalid}
        let run=LiveRefCalibrationRun(id,source:source,bandMHz:bandMHz,exactStep:exactStep,oneChannel:oneChannel)
        guard source.valid,LiveRefIO.calibrationBand(bandMHz),!LiveRefAlignmentCache.boot.isEmpty else {throw LiveRefAlignment.invalid}
        try self.run(run.first,stop:stop,generation:generation,calibration:run) {frame in
            receive(frame)
            return true
        }
        guard let result=run.result else {throw LiveRefAlignment.invalid}
        return result
    }
}

enum LiveRefCLI {
    static func testBuffer(_ args:[String])throws->BufferProof {
        try SD200Plan.checkedHost()
        guard args.count==7,args[0]=="group-buffer-test-disconnected" else {throw SD200Plan.changed}
        let source=try pin(args),target=try pin([args[0]]+args.suffix(3))
        let plan=FleetPlan(id:UUID(),name:"Buffer DMA",members:[.init(id:source,edge:.zero),.init(id:target)],
                           timing:.sharedStart,source:source,buffer:.init(segments:2,analog:true))
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.capture(plan),inventory:Chassis.scan().fleetDevices())
        var errors=[FleetBinding:String](),started=false,result:BufferProof?
        defer {owner.finish(lease,failures:errors)}
        let lock=try FleetReservation(lease.devices,shared:true)
        defer {withExtendedLifetime(lock) {}}
        let activity=ProcessInfo.processInfo.beginActivity(options:[.userInitiated,.idleSystemSleepDisabled],
                                                          reason:"ScopeDesk dual Buffer DMA check")
        defer {ProcessInfo.processInfo.endActivity(activity)}
        do {
            _=try TopazClient.moduleJointBuffer(lease,diagnostic:{result=$0},progress:{_,_,_ in},began:{started=true})
            guard let result else {throw SD200Plan.changed}
            try SD200Plan.checkedHost()
            return result
        } catch {
            if started {for id in lease.devices {errors[id]=error.scopeDescription}}
            throw error
        }
    }

    static func pin(_ args:[String]) throws -> FleetBinding {
        guard args.count>=4,let port=Int(args[1]),args[2].hasPrefix("0x"),
              let entry=UInt64(args[2].dropFirst(2),radix:16),let service=UInt64(args[3]),
              let row=try FleetNative.inventory().first(where:{$0.id.port==port &&
                $0.id.registryID==entry && $0.id.serviceID==service && $0.id.valid &&
                ($0.routeCapacity>0 || (args[0]=="module-reset" && $0.canReset && [2,3].contains(port)))})
        else {throw SD200Plan.changed}
        return row.id
    }
    static func prepare(_ args:[String]) throws -> FleetInspection.Status {
        let id=try pin(args)
        if args[0]=="module-reset" {
            _=try FleetNative.reset(id,generation:FleetNative.coordinator.generation)
        } else {
            let passive=args[0]=="module-prepare-live"
            guard passive ? args.count==4 : (args[0]=="module-prepare-disconnected" && (4...5).contains(args.count)),
                  let band=args.count==4 ? 20:["band175":175,"band300":300][args[4]],
                  let preset=TomicFrontPreset(rangeMV:1000,bandMHz:band)
            else {throw StreamFrontPlan.invalid}
            try FleetNative.initialize(id,preset:preset,generation:FleetNative.coordinator.generation,passive:passive) {stage in
                FileHandle.standardError.write(Data((id.label+" · "+stage+"\n").utf8))
            }
        }
        let scan=try Chassis.scanForDesk()
        return FleetInspection.Status(scan.chassis,other:scan.other)
    }
    // Exercise the same independent RAM transport as the group panel.
    // A peer that is cold, busy or faulted has no part in this request.
    static func rolling(_ args:[String],stop:StreamStop) throws -> SD200LiveRecording {
        guard (7...8).contains(args.count),args.count==7 || ["ch0","ch1"].contains(args[7]),
              args[0]=="module-live",let mb=Int(args[4]),let rate=RollingRate(rawValue:mb),
              let size=Int(args[5]),(32...512).contains(size),
              let duration=UInt64(args[6]),(500...60000).contains(duration) else {throw SD200Plan.changed}
        let id=try pin(args)
        let member=FleetPlan.Member(id:id,rate:rate,windowMiB:size,liveInput:args.count==7 ? nil:(args[7]=="ch0" ? 0:1))
        let plan=FleetPlan(id:UUID(),name:id.label,members:[member])
        let result=try FleetRun(plan).run(durationUS:duration*1000,stop:stop)
        guard result.missing.isEmpty,result.tracks.count==1,result.tracks[0].id==id else {
            throw RollingMemory.invalid
        }
        return result.tracks[0].recording
    }

    /// Check the stimulus independently of the comparator, using the same
    /// board-specific conversion and channel order as the Live canvas.
    struct LevelCheck:Encodable {
        struct Input:Encodable {
            let input:Int
            let minMV,maxMV,meanMV:Double
        }
        let receipt:RollingReceipt
        let pointsPerInput:Int
        let tableSHA256:String
        let inputs:[Input]
    }
    static func levels(_ record:SD200LiveRecording)throws->LevelCheck {
        guard let scale=record.scale,record.groups>0,record.companion==nil else {throw RollingMemory.invalid}
        let start=max(0,record.groups-SD200LiveRecording.pageGroups)
        let frame=try record.frame(start:start,estimate:true)
        let inputs=try frame.channels.enumerated().map {i,channel in
            guard let samples=frame.values[channel],let lo=samples.min(),let hi=samples.max()
            else {throw RollingMemory.invalid}
            return LevelCheck.Input(input:record.receipt.sampledInput ?? i,minMV:lo,maxMV:hi,meanMV:samples.reduce(0,+)/Double(samples.count))
        }
        return LevelCheck(receipt:record.receipt,pointsPerInput:frame.count,tableSHA256:scale.tableSHA256,inputs:inputs)
    }
    static func rollingPair(_ args:[String],stop:StreamStop) throws -> [RollingReceipt] {
        guard args.count==10,args[0]=="group-live",let mb=Int(args[7]),let rate=RollingRate(rawValue:mb),
              rate.pairSelector != nil,let size=Int(args[8]),(16...512).contains(size),
              let duration=UInt64(args[9]),(500...60000).contains(duration) else {throw SD200Plan.changed}
        let ids=try [pin(args),pin([args[0]]+Array(args[4...6]))]
        let members=ids.map {FleetPlan.Member(id:$0,rate:rate,windowMiB:size)}
        let plan=FleetPlan(id:UUID(),name:"Live DMA",members:members,timing:.sharedStart,source:ids[0])
        try plan.validate()
        let result=try FleetRun(plan).run(durationUS:duration*1000,stop:stop)
        guard result.missing.isEmpty,result.tracks.map(\.id)==ids,result.starts.count==1 else {
            throw RollingMemory.invalid
        }
        let reports=result.tracks.map {$0.recording.receipt}
        try reports[0].validatePair(reports[1])
        return reports
    }
    struct Signal:Encodable {
        let input:Int
        let minMV,maxMV,beforeMV,afterMV:Double
        let nearestCrossingNS:Double?
        init(_ frame:LiveRefFrame,_ i:Int) {
            input=i
            let x=frame.millivolts(i)
            minMV=x.min() ?? 0
            maxMV=x.max() ?? 0
            let count=x.count/8
            beforeMV=x.prefix(count).reduce(0,+)/Double(count)
            afterMV=x.suffix(count).reduce(0,+)/Double(count)
            guard frame.settings.io.localComparator || frame.settings.io.oneChannel?.input==frame.settings.input
            else {nearestCrossingNS=nil;return}
            let trigger=frame.activeMV,rising=frame.settings.rising
            var best:Double?
            for j in 1..<x.count {
                let a=x[j-1],b=x[j]
                if rising ? (a<trigger && b>=trigger):(a>trigger && b<=trigger) {
                    let time=frame.timeNS(j-1)+frame.settings.io.sampleNS*(trigger-a)/(b-a)
                    if abs(time)<abs(best ?? .infinity) {best=time}
                }
            }
            nearestCrossingNS=best
        }
    }
    struct Receipt:Encodable {
        let ordinal:Int,triggered:Bool,cancelled:Bool,waitUS:Int,elapsedUS:Int,pointsPerInput:Int,reads:Int
        let pretriggerPoints:Int,preTicks:Int,postTicks:Int
        let reference:UInt64?,tdcOffsetPS:Double?,diagnosticStepUS:Int
        let activeMV:Double?,rearmMV:Double?
        let cycle:LiveRefCycle?
        let signals:[Signal]
        let proof:[String]
        // A single explicitly requested, disconnected diagnostic can be
        // audited from stdout. Passive/Normal streams only keep data in RAM.
        let diagnosticSamples:Data?
        let diagnosticScales:[CenteredLevels.Scale]?
        let partial:Bool
        let discardedAtStop:Int
        let firstReference:UInt64?
        let firstTDCOffsetPS:Double?
        let firstSignals:[Signal]?
        let firstDiagnosticSamples:Data?
        let restartTicks,idleTicks:UInt64?
        let spacingNS:Double?
        init(_ f:LiveRefFrame) {
            ordinal=f.ordinal
            triggered=f.hit
            cancelled=f.cancelled
            waitUS=f.waitUS
            elapsedUS=f.elapsedUS
            pointsPerInput=f.points
            pretriggerPoints=f.settings.visibleBefore*f.settings.density
            preTicks=f.settings.leadTicks
            postTicks=f.settings.trailTicks
            reads=f.transfers
            reference=f.timing?.referenceTicks
            tdcOffsetPS=f.settings.io.coarse || f.settings.io.clockInput != nil ? nil:f.timing?.nominalOffsetPS
            diagnosticStepUS=f.settings.diagnostic ? Int(f.header[22]&0xffffffff):0
            activeMV=f.settings.io.digital ? nil:f.activeMV
            rearmMV=f.settings.io.digital ? nil:f.rearmMV
            cycle=f.cycle
            signals=f.hit ? f.inputs.map {Signal(f,$0)}:[]
            proof=f.header.map {"0x"+String($0,radix:16)}
            diagnosticSamples=f.settings.diagnostic && f.hit ? f.bytes:nil
            diagnosticScales=f.settings.diagnostic && f.hit ? f.scales:nil
            partial=f.partial
            discardedAtStop=f.discardedAtStop
            firstReference=f.pair?.timing.referenceTicks
            firstTDCOffsetPS=f.settings.io.coarse ? nil:f.pair?.timing.nominalOffsetPS
            firstSignals=f.firstFrame.map {[Signal($0,0),Signal($0,1)]}
            firstDiagnosticSamples=f.settings.diagnostic ? f.pair?.bytes:nil
            restartTicks=f.pair?.restartTicks
            idleTicks=f.pair?.idleTicks
            spacingNS=f.pair?.spacingNS
        }
    }
    struct Summary:Encodable {
        let module:FleetBinding
        let diagnostic:Bool,hold:Bool,batch:Bool,traverse:Bool,input:Int,rising:Bool,levelMV:Double
        let seconds:Double
        let receipts:[Receipt]
        let hits:Int
        let verifiedUnmap:Bool
        let programmedMV:Double
        let correction:LiveRefCorrection?
        let shortPretriggerPercent:Double?
        let hysteresisPercent:Int
        let holdoffUS:Int
        let segmentsPerArm,partialArms,records,discardedAtStop,divider:Int
        let incompleteTest:Bool
        let frontIO:LiveRefIO?
        let triggerSource:String
    }
    struct TrainingReport:Encodable {
        let module:FleetBinding
        let points:[LiveRefAlignment.Point]
        let fit:LiveRefAlignment.FitCheck
        let verifiedUnmap=true
        let savedCorrection=false
    }
    static func training(_ args:[String],stop:StreamStop)throws->TrainingReport {
        guard (6...7).contains(args.count),args[0]=="live-ref-fit-disconnected",
              ["0","1"].contains(args[4]),["rising","falling"].contains(args[5])
        else {throw LiveRefAlignment.invalid}
        let band=try calibrationBand(args,comparator:true)
        let id=try pin(args)
        let source=LiveRefComparator(input:args[4]=="1" ? 1:0,rising:args[5]=="rising")
        let points=try LiveRefRun.training(id,source:source,band:band,stop:stop,
                                          generation:FleetNative.coordinator.generation)
        return TrainingReport(module:id,points:points,fit:try LiveRefAlignment.FitCheck(points))
    }
    struct AlignmentReport:Encodable {
        let module:FleetBinding
        let correction:LiveRefCorrection
        let points:[LiveRefAlignment.Point]
        let timing:LiveRefAlignment.Timing?
        let receipts:[Receipt]
        let verifiedUnmap:Bool
    }
    static func calibrationBand(_ args:[String],comparator:Bool=false)throws->UInt32? {
        let base=comparator && args.count>=6 ? 6:4
        if args.count==base {return nil}
        guard args.count==base+1,let value=["band175":UInt32(175),"band300":UInt32(300)][args[base]]
        else {throw LiveRefAlignment.invalid}
        return value
    }
    static func exactTarget(_ token:String)throws->Int {
        guard let value=LiveRefAlignment.targets.first(where:{"at\($0*5/2)"==token}) else {
            throw LiveRefAlignment.invalid
        }
        return value
    }
    static func calibrate(_ args:[String],stop:StreamStop)throws->AlignmentReport {
        let exactStep=args.count==8 ? try exactTarget(args[7]):nil
        guard (4...8).contains(args.count),args[0]=="live-ref-calibrate-disconnected" else {throw LiveRefAlignment.invalid}
        let quad=args.count==7 && args[6]=="5gs"
        let band=quad ? nil:try calibrationBand(Array(args.prefix(7)),comparator:true)
        var source=LiveRefComparator.ch1Falling
        if args.count>=6 {
            guard let input=Int(args[4]),(0...1).contains(input),["rising","falling"].contains(args[5])
            else {throw LiveRefAlignment.invalid}
            source=LiveRefComparator(input:input,rising:args[5]=="rising")
        }
        let id=try pin(args)
        let one=quad ? OneChannel(source.input):nil
        var frames=[LiveRefFrame]()
        let entry=try LiveRefRun.calibrate(id,source:source,stop:stop,generation:FleetNative.coordinator.generation,
                                           bandMHz:band,exactStep:exactStep,oneChannel:one) {
            frames.append($0)
        }
        let correction=try entry.checked(for:id,boot:LiveRefAlignmentCache.boot,hash:entry.tableSHA256,bandMHz:band,quadInput:one?.input)
        return AlignmentReport(module:id,correction:correction,points:entry.points,timing:entry.timing,
                               receipts:frames.map(Receipt.init),verifiedUnmap:true)
    }
    static func parse(_ args:[String]) throws -> (LiveRefSettings,Int) {
        guard (9...17).contains(args.count) else {throw LiveRefFrame.invalid}
        return try settings(args,id:pin(args))
    }
    // The command line, like the scope, always takes actual samples
    // per selected input. Convert to the dual-input DMA length only here.
    static func recordSettings(_ options:[String],id:FleetBinding,load:Int=0)throws->LiveRefSettings {
        guard options.count>=9,options[0]=="live-ref-fast" else {throw LiveRefFrame.invalid}
        var args=options
        var one:OneChannel?
        if let label=args.last,let channel=["adc0":0,"adc1":1][label] {
            guard let count=Int(args[7]),count>0,count%2==0 else {throw LiveRefFrame.invalid}
            one=OneChannel(channel)
            args[7]=String(count/2)
            args.removeLast()
            if args.last=="band20" {args.removeLast()}
        }
        if args[7]==String(2*PXIeDeepGroups) {args[7]=String(LiveRefSettings.largestRecord)}
        var (s,_)=try settings(args,id:id,records:true,sampled:one,load:load)
        if s.dual && !s.paged && one==nil {s.compactGroup=true}
        guard s.choice != nil,s.grouped || RecordRing.supports(s) else {throw LiveRefFrame.invalid}
        return s
    }
    static func settings(_ args:[String],id:FleetBinding,records:Bool=false,sampled:OneChannel?=nil,load:Int=0)throws->(LiveRefSettings,Int) {
        guard (9...18).contains(args.count) else {throw LiveRefFrame.invalid}
        let diagnostic=args[0].hasSuffix("-disconnected")
        let bench=args[0]=="live-ref-bench-disconnected",fast=args[0]=="live-ref-fast"
        let span=args[0]=="live-ref-span-disconnected"
        let timed=args[0]=="live-ref-clock"
        guard sampled==nil || (records && fast) else {throw LiveRefFrame.invalid}
        var io=LiveRefIO(oneChannel:sampled)
        let input:Int
        switch args[4] {
        case "0","1":input=args[4]=="1" ? 1:0
        case "trig" where fast:input=0;io.source = .trig
        case "pfi0" where fast:input=0;io.source = .pfi0
        case "pfi0-tdc" where fast:input=0;io.source = .pfi0Fine
        case "pfi1" where fast:input=0;io.source = .pfi1
        default:throw LiveRefFrame.invalid
        }
        let step=2500*io.levelScale
        let level=io.digital ? (args[6]=="ttl" ? 0:nil):SenseChoice.microvolts(args[6])
        guard ["rising","falling"].contains(args[5]),let uv=level,uv%step==0,
              let points=Int(args[7]),(records ? LiveRefSettings.recordSizes:LiveRefSettings.sizes).contains(points),
              let cycles=Int(args[8]),(1...(bench ? 64:diagnostic ? 1:1000)).contains(cycles)
        else {throw LiveRefFrame.invalid}
        var s=LiveRefSettings(id:id,input:input,rising:args[5]=="rising",steps:uv/step,points:points,
                              diagnostic:diagnostic,hold:args[0]=="live-ref-hold" || fast || timed,
                              batch:bench || fast,traverse:span)
        var options=args.dropFirst(9)
        // 2.5 GS/s divided by one of the hardware's integer ratios.
        if let word=options.last,word.hasPrefix("div") {
            guard fast,let d=UInt32(word.dropFirst(3)),pxieTriggerDivider(d) != 0,word=="div\(d)" else {throw LiveRefFrame.invalid}
            io.divider=Int(d)
            options=options.dropLast()
        }
        if let last=options.last,let band=["band175":175,"band300":300][last] {
            guard fast || bench || (span && args.count==10 && points==65536 && cycles==1)
            else {throw LiveRefFrame.invalid}
            io.bandMHz=UInt32(band)
            options=options.dropLast()
        }
        if timed {
            guard args.count==12,args[8]=="1",LiveRefSettings.position(args[9]) != nil,
                  let source=ClockCheck.Source(rawValue:args[10]),source != .pxi10,
                  let hz=Int(args[11]),String(hz)==args[11],let q=ClockCheck.Request(source,hz)
            else {throw LiveRefFrame.invalid}
            io.clockInput=q
            options=options.dropLast(2)
        }
        if options.last=="clk-out" {
            io.clockOut=true
            options=options.dropLast()
        }
        if let word=options.last,word.hasPrefix("out0:") || word.hasPrefix("out1:") {
            guard let event=LiveRefIO.Event.allCases.first(where:{$0.argument==word.dropFirst(5)}),
                  event != .off else {throw LiveRefFrame.invalid}
            io.event=event
            io.pin=word.hasPrefix("out1:") ? 1:0
            options=options.dropLast()
        }
        if options.last=="reject-hf" || options.last=="reject-lf" {
            io.reject=options.last=="reject-hf" ? .high:.low
            options=options.dropLast()
        }
        s.io=io
        if options.last=="pair" || options.last=="incomplete" {
            s.dual=true
            s.incompleteTest=options.last=="incomplete"
            guard (fast || bench),!s.incompleteTest || (bench && cycles==1) else {throw LiveRefFrame.invalid}
            options=options.dropLast()
            if let word=options.last,let spacing=InputHoldoff.allCases.first(where:{$0.suffix.first==word}) {
                s.holdoff=spacing
                options=options.dropLast()
            }
        }
        if let place=options.first.flatMap(LiveRefSettings.position) {
            s.position=place
            options=options.dropFirst()
        }
        if let key=options.first {
            guard options.count==1,let width=InputHysteresis.allCases.first(where:{$0.argument==key})
            else {throw LiveRefFrame.invalid}
            s.hysteresis=width
        }
        guard load==0 || records else {throw LiveRefFrame.invalid}
        s.loadMask=load
        if load==0,!diagnostic,io.analogCorrection,(-16...16).contains(s.steps) {
            s.correction=LiveRefAlignmentCache.load(id,source:s.source,bandMHz:io.bandMHz,steps:s.steps,quadInput:io.oneChannel?.input)
        }
        guard s.choice != nil else {throw LiveRefFrame.invalid}
        return (s,cycles)
    }
    static func run(_ args:[String],stop:StreamStop) throws -> Summary {
        let (s,cycles)=try parse(args)
        if let q=s.io.clockInput {
            guard !stop.requested,try Chassis.scan().fleetDevices().contains(where:{
                $0.id==s.id && $0.supportsLiveClock && $0.liveRefAvailable
            }) else {throw SD200Plan.changed}
            let check=try LiveRefRun.checkClock(s.id,q,generation:FleetNative.coordinator.generation)
            guard check.canArm else {throw ClockCheck.unqualified}
        }
        let bench=s.diagnostic && s.batch,diagnostic=s.diagnostic,id=s.id,input=s.input
        var reports=[Receipt]()
        // Limit retained ADC data to the explicit bench (at most 16 MiB).
        // Do not scan voltages, interpolate crossings or encode a receipt
        // between a copied diagnostic and the driver acknowledgement.
        var steps=[LiveRefFrame]()
        if bench {steps.reserveCapacity(cycles)}
        let start=ProcessInfo.processInfo.systemUptime
        try LiveRefRun.run(s,stop:stop,generation:FleetNative.coordinator.generation) {frame in
            if bench {steps.append(frame);return steps.count<cycles}
            reports.append(Receipt(frame))
            return reports.count<cycles
        }
        let duration=ProcessInfo.processInfo.systemUptime-start
        if bench {reports=steps.map(Receipt.init)}
        guard !reports.isEmpty,reports.count==cycles || stop.requested else {throw SD200Plan.changed}
        return Summary(module:id,diagnostic:diagnostic,hold:s.hold,batch:s.batch,traverse:s.traverse,
                       input:input,rising:s.rising,levelMV:s.levelMV,
                       seconds:duration,receipts:reports,
                       hits:reports.filter(\.triggered).count,verifiedUnmap:true,
                       programmedMV:s.programmedMV,correction:s.correction,
                       shortPretriggerPercent:s.quarter>0 ? Double(s.position)/10:nil,hysteresisPercent:s.hysteresis.percent,
                       holdoffUS:s.holdoff.us,
                       segmentsPerArm:s.segments,partialArms:reports.filter {$0.partial && $0.discardedAtStop==0}.count,
                       records:reports.filter(\.triggered).count*s.segments,
                       discardedAtStop:reports.reduce(0) {$0+$1.discardedAtStop},divider:s.io.divider,
                       incompleteTest:s.incompleteTest,
                       frontIO:s.io.key==0 ? nil:s.io,triggerSource:s.io.label(input))
    }
}
#endif
