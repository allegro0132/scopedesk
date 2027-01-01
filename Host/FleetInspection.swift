#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// Passive inspection for commissioning and for reviewing saved captures.
/// No user client, device lock, BAR access or acquisition is needed here.
enum FleetInspection {
    struct Status:Encodable {
        struct Module:Encodable {
            let port:Int
            let entryID:String
            let serviceID:UInt64
            let liveHardwareTrigger:Bool
            // Several triggered records per software arm, read while armed.
            let liveHardwareRearm:Bool
            let liveStopWhenFull:Bool
            // Trigger position in steps of 0.1% for short and deep records.
            let liveFreePosition:Bool
            // Onboard memory for multi-record Live.
            let liveBufferMiB:Int?
            let liveAllRecordDepths,liveRecordGroups,passiveSquare:Bool
            // Last terminal receipt and in-progress request are distinct.
            // A nil ordinal means the bound driver did not publish it.
            let liveReferenceHandoffPending:Bool
            let liveReferenceInFlight:Int?
            let lastLiveReferenceOrdinal:Int?
            let pendingSharedTrigger:LiveBusActivity?
            let liveRefIncident:LiveRefIncident?
            let pci:String
            let state:String
            let publishedClockLocked:Bool
            let publishedResetAvailable:Bool
            let driverProtocolVersion:Int
            let pinnedModuleCount:Int
            let cableSense:CableSenseEvidence?
            let supportsInternalCal:Bool
            let supportsTemperature:Bool
            let supportsADCBalance:Bool
            let adcCheckNotice:ADCCheckNotice?
            let supportsPanelOutput:Bool
            let outputNotice:PanelOutputNotice?
            let panelOutputInFlight,lastPanelOutputRound,lastPanelOutputEnd,lastPanelOutputReleased:Int?
            let supportsLiveIO2:Bool
            let supportsLiveBus,supportsLivePhase,supportsLivePilot,supportsStepPilot,supportsClockDetector:Bool
            let livePhaseStep,livePhaseRole:Int
            let liveBandwidthMHz:Int?
            let lastTemperatureRound:Int?
            let lastTemperatureC:Int?
            let supportsClockCheck:Bool
            let supportsLiveClock:Bool
            let supportsOneChannel,supportsOneRecord,supportsQuadReference,supportsQuadComparator:Bool
            let supportsSingleLive:Bool
            let detail:String
            init(_ d:FleetDevice,probe:[String:Int]?) {
                port=d.id.port
                entryID="0x"+String(d.id.registryID,radix:16)
                serviceID=d.id.serviceID
                liveHardwareTrigger=d.liveRefAvailable
                liveHardwareRearm=d.recordRing
                liveStopWhenFull=d.recordPolicy
                liveFreePosition=d.freePosition
                liveBufferMiB=(d.recordRing || d.supportsOneRecord) ? d.recordMemory.rawValue:nil
                liveAllRecordDepths=d.recordDepths
                liveRecordGroups=d.recordGroups
                passiveSquare=d.passiveSquare
                liveReferenceHandoffPending=d.liveRefPending
                liveReferenceInFlight=probe?["LiveRefInFlight"]
                pendingSharedTrigger=probe.flatMap(LiveBusActivity.init)
                liveRefIncident=d.liveRefIncident
                lastLiveReferenceOrdinal=probe?["LiveRefVerifiedThrough"] ?? probe?["LiveRefOrdinal"]
                pci=d.id.bdf
                state=d.state.rawValue
                publishedClockLocked=d.referenceLocked
                publishedResetAvailable=d.canReset && (liveReferenceInFlight ?? 0)==0
                driverProtocolVersion=d.version
                pinnedModuleCount=d.routeCapacity
                cableSense=d.cableSense
                supportsInternalCal=d.supportsInternalCal
                supportsTemperature=d.supportsTemperature
                supportsADCBalance=d.supportsADCBalance && d.liveRefAvailable
                adcCheckNotice=d.adcCheckNotice
                supportsPanelOutput=d.supportsPanelOutput
                outputNotice=d.outputNotice
                panelOutputInFlight=probe?["PanelOutputInFlight"]
                lastPanelOutputRound=probe?["PanelOutputRound"]
                lastPanelOutputEnd=probe?["PanelOutputEnd"]
                lastPanelOutputReleased=probe?["PanelOutputReleased"]
                supportsLiveIO2=d.supportsLiveIO2
                supportsLiveBus=d.supportsLiveBus
                supportsLivePhase=d.supportsLivePhase
                supportsLivePilot=d.supportsLivePilot
                supportsStepPilot=d.supportsStepPilot
                supportsClockDetector=d.supportsClockDetector
                livePhaseStep=d.livePhaseStep
                livePhaseRole=d.livePhaseStep==0 ? 0:d.livePhaseRole
                liveBandwidthMHz=d.liveRefAvailable ? d.front?.bandMHz:nil
                lastTemperatureRound=probe?["TemperatureRound"]
                if let p=probe,d.supportsTemperature,p["TemperatureFailure"]==0,
                   p["TemperatureAvailable"]==1,p["TemperatureResult"]==1,p["TemperatureRestored"]==1,
                   let c=p["TemperatureC"],(1...125).contains(c),(lastTemperatureRound ?? 0)>0 {
                    lastTemperatureC=c
                } else {lastTemperatureC=nil}
                supportsClockCheck=d.supportsClockCheck
                supportsLiveClock=d.supportsLiveClock
                supportsOneChannel=d.supportsOneChannel
                supportsOneRecord=d.supportsOneRecord
                supportsQuadReference=d.supportsQuadReference
                supportsQuadComparator=d.supportsQuadComparator
                supportsSingleLive=d.supportsSingleLive
                detail=d.detail
            }
        }
        let source="IORegistry"
        let controllerCount:Int
        let otherTunnelFunctions:Int
        let modules:[Module]
        init(_ chassis:Chassis,other:Int) {
            controllerCount=chassis.controllers.count
            otherTunnelFunctions=other
            modules=FleetDevice.inventory(chassis.fleetDevices()).map {device in
                let bound=try? chassis.fleetEndpoint(device.id)
                return Module(device,probe:bound?.probe)
            }
        }
    }
    struct Request:Encodable {
        struct ChannelPlan:Encodable {
            let port:Int
            let samplesPerSecondPerInput:Double
            let payloadBytesPerSecond:Double?
            let windowMiB:Int?
            let front:FleetPlan.Setup?
            let edge:FleetPlan.Edge?
        }
        let name:String
        let timing:FleetPlan.Timing
        let sourcePort:Int?
        let reference="PXI_Clk10"
        let line:String?
        let mode:String
        let segments:Int?
        let analog:Bool?
        let nominalPayloadBytesPerSecond:Double?
        let reservedBytes:Int
        let modules:[ChannelPlan]
        init(_ plan:FleetPlan) {
            name=plan.name
            timing=plan.timing
            sourcePort=plan.source?.port
            line=plan.timing == .independent ? nil:"PXI_Trig0"
            mode=plan.buffer==nil ? "Live":"Buffer"
            segments=plan.buffer?.segments
            analog=plan.buffer?.analog
            nominalPayloadBytesPerSecond=plan.liveBytesPerSecond
            reservedBytes=plan.reservedBytes
            modules=plan.ordered.map {m in
                let live=plan.buffer==nil
                let sense=plan.buffer?.analog==true && (plan.source==nil || plan.source==m.id)
                return ChannelPlan(port:m.id.port,
                    samplesPerSecondPerInput:live ? m.rate.samplesPerSecond:2.5e9,
                    payloadBytesPerSecond:live ? m.rate.bytesPerSecond:nil,
                    windowMiB:live ? m.windowMiB:nil,front:m.setup,edge:sense ? (m.edge ?? .zero):nil)
            }
        }
    }
    struct Check:Encodable {
        let source="IORegistry"
        let request:Request
        let publishedStateEligible:Bool
        let blockedBy:String?
        let resourcesReserved=false
    }

    static func check(_ profile:FleetProfile,on chassis:Chassis) throws -> Check {
        let rows=chassis.fleetDevices()
        let plan=try profile.draft(rows)
        let request=Request(plan)
        // Exercise the same validation as the real start on a fresh scheduler.
        // The result deliberately makes no claim about resource reservations
        // or authorization in the running host.
        let probe=FleetCoordinator()
        do {
            let lease=try probe.begin(.capture(plan),inventory:rows)
            defer {probe.finish(lease)}
            if plan.timing == .sharedStart {try chassis.verifyGroup(lease.devices)}
            return Check(request:request,publishedStateEligible:true,blockedBy:nil)
        } catch {
            return Check(request:request,publishedStateEligible:false,blockedBy:error.scopeDescription)
        }
    }
    struct Recording:Encodable {
        struct Track:Encodable {
            let port:Int
            let retainedBytes:Int
            let acquiredBytes:UInt64?
            let measuredBytesPerSecond:Double?
            let firstGroup:UInt64?
        }
        let request:Request
        let retainedBytes:UInt64
        let missingPorts:[Int]
        let timingEvidence:FleetClock?
        let hardwarePhaseVerified=false
        let tracks:[Track]
        init(_ capture:FleetArchive) {
            request=Request(capture.plan)
            retainedBytes=capture.bytes
            switch capture {
            case .live(let value):
                timingEvidence=value.clock
                missingPorts=value.missing.map(\.port)
                tracks=value.tracks.map {item in
                    let r=item.recording.receipt
                    return Track(port:item.id.port,retainedBytes:r.retainedBytes,acquiredBytes:r.acquiredBytes,
                                 measuredBytesPerSecond:r.measuredBytesPerSecond,firstGroup:r.firstGroup)
                }
            case .buffer(let value):
                timingEvidence=value.clock
                missingPorts=value.missing.map(\.port)
                tracks=value.tracks.map {
                    Track(port:$0.id.port,retainedBytes:$0.byteCount,acquiredBytes:nil,
                          measuredBytesPerSecond:nil,firstGroup:nil)
                }
            }
        }
    }

    /// A read-only report. Reuse the same selector, fit and held-out
    /// checks as the sheet. Do not open a client or load a clock profile.
    struct Phase:Encodable {
        let acquisitionGroup:UUID
        let method:String
        let sourcePort:Int?
        let segment:Int?
        let nominalPeriodPS:Double
        let centers:[Int]
        let lanes:[FleetDeskew.Lane]
        let segmentCheck:[FleetTone.Series]?
        let softwareOnly=true
        let absoluteDelayVerified=false
        let hardwarePhaseVerified=false
        let positiveDelay="listener waveform arrives later"
        let wholeCyclesResolved:Bool?

        init(_ archive:FleetArchive,arguments:[String]) throws {
            let usage=ScopeError("Use live or a 1-based segment, broadband or a frequency in Hz, [--all] and distinct P<number>.<ADC pair> selections")
            guard (3...258).contains(arguments.count) else {throw usage}
            let all=arguments[2]=="--all"
            let labels=arguments.dropFirst(all ? 3:2)
            guard !labels.isEmpty,labels.count<=255 else {throw usage}
            let hz=Double(arguments[1])
            guard hz.map({FleetTone.frequencies.contains($0)}) ?? (arguments[1]=="broadband"),
                  !all || hz != nil else {throw usage}
            let capture:FleetDeskew.Source
            switch archive {
            case .live(let data):
                guard arguments[0]=="live",hz==nil else {throw usage}
                capture = .live(data)
            case .buffer(let data):
                guard let n=Int(arguments[0]),String(n)==arguments[0],n>=1,
                      let limit=data.plan.buffer?.segments,n<=limit,!all || limit>=2 else {throw usage}
                capture = .buffer(data,n-1)
            }
            let ids=capture.ids
            var inputs=[FleetBinding:Int]()
            for label in labels {
                let parts=label.split(separator:".",omittingEmptySubsequences:false)
                guard parts.count==2,let id=ids.first(where:{$0.label==parts[0]}),
                      let input=capture.pairs.firstIndex(of:String(parts[1])),inputs[id]==nil else {throw usage}
                inputs[id]=input
            }
            let source:FleetDeskew.Source
            if inputs.count==1 {
                guard case .buffer(let data,let n,_)=capture,hz != nil,let id=inputs.keys.first else {throw usage}
                source = .buffer(data,n,module:id)
            } else {
                guard capture.plan.timing == .sharedStart,let owner=capture.plan.source,inputs[owner] != nil else {
                    throw ScopeError("Cross-module measurements require shared triggering and the trigger source input")
                }
                source=capture
            }
            let result:FleetDeskew
            do {
                let fit=try FleetDeskew(source,inputs:inputs,including:Set(inputs.keys),toneHz:hz)
                result=all ? try fit.checkingSegments():fit
            } catch let failure as FleetDeskew.Rejected {
                throw ScopeError("\(failure.id.label) failed the signal check (\(failure.reason))")
            } catch let failure as FleetDeskew.SegmentRejected {
                throw ScopeError("\(failure.id.label) failed the signal check on segment \(failure.segment)")
            }
            acquisitionGroup=source.plan.id
            method=source.module != nil ? "interleave":(hz==nil ? "broadband":"tone")
            sourcePort=source.module==nil ? source.plan.source?.port:nil
            segment=source.segment.map {$0+1}
            nominalPeriodPS=result.periodPS
            centers=result.centers
            lanes=result.lanes
            segmentCheck=result.series
            wholeCyclesResolved=hz==nil || source.module != nil ? nil:false
        }
    }
}
#endif
