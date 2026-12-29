#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// Shared by the desktop and the signed commissioning CLI. Run on a worker.
/// A lease and a process lock cover the same device, including final unmap.
enum LiveRefRun {
    static func run(_ settings:LiveRefSettings,stop:StreamStop,generation:UUID,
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
            try TopazClient(module:id).liveReference(settings,lease:lease,stop:stop,receive:receive)
            try SD200Plan.checkedHost()
        } catch {
            if let reason=lease.failure(error,for:id) {failures[id]=reason}
            throw error
        }
    }
}

enum LiveRefCLI {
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
            guard args[0]=="module-prepare-disconnected",let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20)
            else {throw StreamFrontPlan.invalid}
            try FleetNative.initialize(id,preset:preset,generation:FleetNative.coordinator.generation) {stage in
                FileHandle.standardError.write(Data((id.label+" · "+stage+"\n").utf8))
            }
        }
        let scan=try Chassis.scanForDesk()
        return FleetInspection.Status(scan.chassis,other:scan.other)
    }
    // Exercise the same independent RAM transport as the group panel.
    // A peer that is cold, busy or faulted has no part in this request.
    static func rolling(_ args:[String],stop:StreamStop) throws -> RollingReceipt {
        guard args.count==7,args[0]=="module-live",let mb=Int(args[4]),let rate=RollingRate(rawValue:mb),
              let size=Int(args[5]),(32...512).contains(size),
              let duration=UInt64(args[6]),(500...60000).contains(duration) else {throw SD200Plan.changed}
        let id=try pin(args)
        let member=FleetPlan.Member(id:id,rate:rate,windowMiB:size)
        let plan=FleetPlan(id:UUID(),name:id.label,members:[member])
        let result=try FleetRun(plan).run(durationUS:duration*1000,stop:stop)
        guard result.missing.isEmpty,result.tracks.count==1,result.tracks[0].id==id else {
            throw RollingMemory.invalid
        }
        return result.tracks[0].recording.receipt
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
            let trigger=frame.activeMV,rising=frame.settings.rising
            var best:Double?
            for j in 1..<x.count {
                let a=x[j-1],b=x[j]
                if rising ? (a<trigger && b>=trigger):(a>trigger && b<=trigger) {
                    let time=frame.timeNS(j-1)+0.4*(trigger-a)/(b-a)
                    if abs(time)<abs(best ?? .infinity) {best=time}
                }
            }
            nearestCrossingNS=best
        }
    }
    struct Receipt:Encodable {
        let ordinal:Int,triggered:Bool,cancelled:Bool,waitUS:Int,elapsedUS:Int,pointsPerInput:Int,reads:Int
        let reference:UInt64?,tdcOffsetPS:Double?,diagnosticStepUS:Int
        let activeMV:Double,rearmMV:Double
        let signals:[Signal]
        let proof:[String]
        // A single explicitly requested, disconnected diagnostic can be
        // audited from stdout. Passive/Normal streams only keep data in RAM.
        let diagnosticSamples:Data?
        let diagnosticScales:[CenteredLevels.Scale]?
        init(_ f:LiveRefFrame) {
            ordinal=f.ordinal
            triggered=f.hit
            cancelled=f.cancelled
            waitUS=f.waitUS
            elapsedUS=f.elapsedUS
            pointsPerInput=f.points
            reads=f.transfers
            reference=f.timing?.referenceTicks
            tdcOffsetPS=f.timing?.nominalOffsetPS
            diagnosticStepUS=Int(f.header[22]&0xffffffff)
            activeMV=f.activeMV
            rearmMV=f.rearmMV
            signals=f.hit ? [Signal(f,0),Signal(f,1)]:[]
            proof=f.header.map {"0x"+String($0,radix:16)}
            diagnosticSamples=f.settings.diagnostic ? f.bytes:nil
            diagnosticScales=f.settings.diagnostic ? f.scales:nil
        }
    }
    struct Summary:Encodable {
        let module:FleetBinding
        let diagnostic:Bool,hold:Bool,input:Int,rising:Bool,levelMV:Double
        let seconds:Double
        let receipts:[Receipt]
        let hits:Int
        let verifiedUnmap:Bool
    }
    static func run(_ args:[String],stop:StreamStop) throws -> Summary {
        let id=try pin(args),diagnostic=args[0]=="live-ref-test-disconnected"
        guard args.count==9,["rising","falling"].contains(args[5]),let input=Int(args[4]),
              let uv=SenseChoice.microvolts(args[6]),uv%2500==0,
              let points=Int(args[7]),let cycles=Int(args[8]),(1...(diagnostic ? 1:1000)).contains(cycles)
        else {throw LiveRefFrame.invalid}
        let s=LiveRefSettings(id:id,input:input,rising:args[5]=="rising",steps:uv/2500,points:points,
                              diagnostic:diagnostic,hold:args[0]=="live-ref-hold")
        guard s.choice != nil else {throw LiveRefFrame.invalid}
        var reports=[Receipt]()
        let start=ProcessInfo.processInfo.systemUptime
        try LiveRefRun.run(s,stop:stop,generation:FleetNative.coordinator.generation) {frame in
            reports.append(Receipt(frame))
            return reports.count<cycles
        }
        guard !reports.isEmpty,reports.count==cycles || stop.requested else {throw SD200Plan.changed}
        return Summary(module:id,diagnostic:diagnostic,hold:s.hold,input:input,rising:s.rising,levelMV:s.levelMV,
                       seconds:ProcessInfo.processInfo.systemUptime-start,receipts:reports,
                       hits:reports.filter(\.triggered).count,verifiedUnmap:true)
    }
}
#endif
