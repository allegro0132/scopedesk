import Foundation

/// Read-only interpretation of published failure counters. This is deliberately
/// not a Decodable receipt and cannot be used to admit another capture.
struct SD200StopReport: Encodable, Equatable {
    enum Kind: String, Encodable { case stream, comparator, analogStart, buffer }
    let card: String
    let identity: String
    let version: Int
    let kind: Kind
    let counters: [String:Int]

    private static let common=["PCICommand"]
    private static let streamKeys="""
        StreamReady StreamFailure StreamEntered StreamCompleted StreamMatches StreamDivisor
        StreamFlags StreamIdle StreamStable StreamStopped StreamRetained StreamRestored
        StreamReads StreamWrites StreamStep StreamStage StreamElapsedUS StreamOpenWindow
        StreamIssue StreamWindow StreamCursor StreamBeforeUS StreamAfterUS StreamBeginUS StreamEndUS
        StreamWaveFlags StreamSizeBefore StreamSizeAfter StreamWords StreamBytes StreamFirstSeek
        StreamController StreamControllerEnd StreamBusFlags StreamMasterUS StreamBusCode
        StreamBusFault StreamBusStage RingFrontReturned RingFrontFailure RingFrontPhase RingFrontReady
        RingHighWater RingAck RingWindowBytes RingLimit RingRound RingClosed RingDuo RingTickets
        """
    private static let burstKeys="""
        InputReady InputPhase InputFailure InputReadFailure InputControl InputStage InputStimulus
        InputKey InputRangeMV InputRecords InputTarget InputPolls InputObservedUS InputEventBytes
        InputMaster InputRestored InputRetained InputPages InputFrames InputTransfers
        InputFrontReturned InputMasterUS InputEventError InputEventFlags InputSerialAtArm InputSerialWrites
        InputCommands InputLatchedStatus InputStatus InputState InputIssue InputIssueIndex
        InputMeasured InputLimit InputIndexIssue InputPlanIssue InputLeadTicks InputTrailTicks
        InputPhaseLead InputPhaseLag InputWaitUS InputElapsedUS InputBusUS InputReads InputReadyPolls
        InputCheckpoints InputOutputChecks InputTags InputWords InputCredit InputClockReturned
        """
    private static let bufferKeys="""
        InputEpoch RollingRound InputBeforeRX InputActiveRX InputAfterRX InputActiveTX InputActiveMux
        InputPulses InputStates InputFinal InputEventAt InputControlAt InputObserved InputFlags
        InputIdleIssues InputIdleWave InputIdleStamp InputIdleStopped
        InputExpectedStatus InputHeldStatus InputReleasedStatus InputRaw InputAfterRaw InputEndCount
        InputDraining InputLastPhase InputLastFault InputLastAttempt InputArm InputOrigin InputDeadlineUS
        """
    private static let bufferFields=burstFields.union(bufferKeys.split(whereSeparator:\.isWhitespace).map(String.init))
    private static let startKeys="""
        ComparatorReady ComparatorFailure ComparatorStage ComparatorKey ComparatorAt ComparatorObserved
        ComparatorBefore ComparatorSelected ComparatorReleased ComparatorSamples ComparatorClock
        ComparatorReturned ComparatorFinal ComparatorFlags ComparatorPins ComparatorElapsed
        ComparatorWrites ComparatorReads ComparatorCommands ComparatorMoved ComparatorSeen ComparatorRaw
        """
    private static let startFields=Set(common+startKeys.split(whereSeparator:\.isWhitespace).map(String.init))
    private static let streamFields=Set(common+streamKeys.split(whereSeparator:\.isWhitespace).map(String.init))
    private static let burstFields=Set(common+burstKeys.split(whereSeparator:\.isWhitespace).map(String.init))

    // Only the three-bit event types leave the driver. A complete, closed
    // transaction has one of each type per slot and two slots per property.
    private static let orderKeys=Set((0..<8).map {"InputOrder"+String($0)})
    private static func eventOrder(_ p:[String:Int],count:Int) -> [Int]? {
        guard [4,8,16].contains(count),p["InputWords"]==5*count,p["InputEventBytes"]==40*count,
              p["InputTags"]==0xbc,p["InputCredit"]==8,p["InputRecords"]==count,
              p["InputEventError"]==0,p["InputIssue"]==19,
              let failure=p["InputIndexIssue"],(3...6).contains(failure),
              let index=p["InputIssueIndex"],(0..<(failure<=4 ? 5*count:count)).contains(index)
        else {return nil}
        var tags=[Int](),seen=[Int](repeating:0,count:8)
        for group in 0..<(count/2) {
            guard let word=p["InputOrder"+String(group)],(0..<(1<<30)).contains(word) else {return nil}
            for n in 0..<10 {
                let tag=word>>(3*n)&7
                guard [2,3,4,5,7].contains(tag),seen[tag]<count else {return nil}
                seen[tag]+=1
                tags.append(tag)
            }
        }
        return tags
    }
    var eventTags:[Int]? {
        guard version>=240,kind == .comparator,let count=counters["InputTarget"] else {return nil}
        return Self.eventOrder(counters,count:count)
    }

    init?(_ source: InstrumentStatus.Card) {
        let p=source.probe
        guard let port=source.port, (2...3).contains(port), source.registryID != 0,
              let v=p["ProbeVersion"], (183...SD200Target.versionNumber).contains(v) else { return nil }
        let streaming=(p["StreamFailure"] ?? 0)>0 && p["StreamReady"]==0
        let comparator=(p["InputFailure"] ?? 0)>0 && p["InputReady"]==0 && p["InputStimulus"]==1
        let start=(p["ComparatorFailure"] ?? 0)>0 && p["ComparatorReady"]==0
        let buffer=v>=305 && p["InputPhase"]==6 && p["InputReady"]==0 &&
            (p["InputFailure"] ?? 0)>0 && p["InputStimulus"]==nil && p["ManualSource"]==nil &&
            p["InputIssue"]==nil && p["InputEpoch"]==(p["RollingRound"] ?? 0)
        guard [streaming,comparator,start,buffer].filter({$0}).count==1 else {return nil}
        card=port==2 ? "A":"B"
        identity=source.identity
        version=v
        kind=buffer ? .buffer:start ? .analogStart:streaming ? .stream:.comparator
        let keys=buffer ? Self.bufferFields:start ? Self.startFields:streaming ? Self.streamFields:Self.burstFields.union(Self.orderKeys)
        counters=p.filter { keys.contains($0.key) }
        guard counters.values.allSatisfy({ UInt32(exactly:$0) != nil }),
              let pci=p["PCICommand"], pci<=Int(UInt16.max) else { return nil }
        if buffer {
            guard p["InputStage"] != nil,p["InputControl"] != nil,p["InputReadFailure"] != nil,
                  p["InputControlAt"] != nil,p["InputObserved"] != nil else {return nil}
        } else if start {
            guard v>=205,counters.count==Self.startFields.count,
                  let key=p["ComparatorKey"],FullTriggerChoice(key:key) != nil,
                  let stage=p["ComparatorStage"],stage<=10,
                  let count=p["ComparatorSamples"],count<=PXIeComparatorSamples,
                  stage>=5 || count==0,
                  let returned=p["ComparatorReturned"],returned<=1,
                  let moved=p["ComparatorMoved"],moved<=1,moved==0 || count==9
            else {return nil}
        } else if streaming {
            guard let begun=p["StreamEntered"], let complete=p["StreamCompleted"], complete<=begun,
                  begun-complete<=1, begun<=PXIeLongFlowLimit, let div=p["StreamDivisor"],
                  let retained=p["StreamRetained"], [0,1].contains(retained),
                  let restored=p["StreamRestored"], [0,1].contains(restored), div<=65535 else {return nil}
            if v>=189 {
                guard p["StreamStep"] != nil, p["StreamOpenWindow"]==begun-complete else {return nil}
                if begun==complete {
                    guard p["StreamWindow"]==nil,p["StreamIssue"]==nil else {return nil}
                } else {
                    guard p["StreamWindow"]==complete,p["StreamIssue"] != nil else {return nil}
                }
            }
        } else {
            guard let depth=InputDepth(rawValue:p["InputTarget",default:0]),
                  let layout=BurstLayout(depth,version:v),let key=p["InputKey"],
                  BurstSource.choice(key:key,card:card,version:v) != nil,
                  let n=p["InputRecords"],n<=layout.count,let bytes=p["InputEventBytes"],bytes<=depth.eventCapacity*8,
                  let retained=p["InputRetained"],[0,1].contains(retained),
                  let restored=p["InputRestored"],[0,1].contains(restored),
                  v<189 || p["InputIssue"] != nil else {return nil}
            let groups=Set(p.keys.filter {$0.hasPrefix("InputOrder")})
            if v>=240 && p["InputIssue"]==19 {
                guard groups.count==layout.count/2, Self.eventOrder(counters,count:layout.count) != nil
                else {return nil}
            } else if !groups.isEmpty {return nil}
        }
    }

    var headline: String {
        let p=counters
        if kind == .buffer {
            return L("Buffer stopped on {0} · stage {1} · failure {2}",card,p["InputStage"] ?? 0,p["InputFailure"] ?? 0)
        }
        if kind == .analogStart {
            return L("Analog start on {0} stopped at step {1} · code {2}",card,
                     p["ComparatorStage"] ?? 0,p["ComparatorFailure"] ?? 0)
        }
        if kind == .stream {
            return L("Stream {0} stopped · {1} windows published · code {2}",card,
                     p["StreamCompleted"] ?? 0,p["StreamFailure"] ?? 0)
        }
        let edge:String
        if version>=232,let key=p["InputKey"],let choice=FullTriggerChoice(key:key) {
            edge=choice.description(card)
        } else {
            edge=card=="A" ? L("A0 rising"):L("B1 falling")
        }
        return L("{0} · comparator stopped · {1}/{3} counted · {2} event bytes",edge,
                 p["InputRecords"] ?? 0,p["InputEventBytes"] ?? 0,p["InputTarget"] ?? 0)
    }

    var details: [String] {
        let p=counters
        if kind == .analogStart {
            func hex(_ key:String) -> String {
                guard let v=p["Comparator"+key],v != Int(UInt32.max) else {return "—"}
                return "0x"+String(v,radix:16)
            }
            var lines=[L("Register {0} · observed {1}",hex("At"),hex("Observed")),
                       L("Start selector · initial {0} · selected {1} · released {2}",
                         hex("Before"),hex("Selected"),hex("Released")),
                       L("Cursor observations {0}/9 · front end returned {1} · PCI command {2}",
                         p["ComparatorSamples"] ?? 0,p["ComparatorReturned"] ?? 0,p["PCICommand"] ?? 0)]
            if let stage=p["ComparatorStage"],stage<4 {
                lines.append(L("Stopped before arming. No trigger result."))
            }
            return lines
        }
        if kind == .buffer {
            func hex(_ key:String) -> String {
                guard let value=p[key],value != Int(UInt32.max) else {return "—"}
                return "0x"+String(value,radix:16)
            }
            if p["InputStage"]==0,p["InputEventError"]==8 {
                var lines=[L("DMA state check failed before arming. No trigger result.")]
                if let issues=p["InputIdleIssues"],issues != 0 {
                    lines.append(L("Check mask {0} · waveform {1} · timestamp {2}",
                                   hex("InputIdleIssues"),hex("InputIdleWave"),hex("InputIdleStamp")))
                }
                return lines
            }
            return [L("Control {0} · register {1} · observed {2} · read error {3}",
                      p["InputControl"] ?? 0,hex("InputControlAt"),hex("InputObserved"),p["InputReadFailure"] ?? 0)]
        }
        let family=kind == .stream ? "Stream":"Input"
        var notes=[String]()
        if kind == .stream {
            if version>=189,let step=p["StreamStep"] {
                notes.append(L("Step {0} · {1}",step,Self.stepName(step)))
                if let k=p["StreamWindow"],let issue=p["StreamIssue"] {
                    notes.append(L("Unpublished window {0} · {1}",k,Self.blockName(issue)))
                    if let bytes=p["StreamBytes"],let us=p["StreamMasterUS"] {
                        notes.append(L("DMA {0} bytes · bus master {1} µs",bytes,us))
                    }
                }
            } else {
                notes.append(L("This driver did not identify the failing stream check."))
            }
        } else {
            if version>=189, let issue=p["InputIssue"], issue>0 {
                notes.append(L("Check {0} · {1}",issue,Self.burstName(issue)))
                if issue==19,let index=p["InputIssueIndex"],let plan=p["InputPlanIssue"],
                   let cause=p["InputIndexIssue"] {
                    if cause==6 {
                        notes.append(L("Record index {0} · {1}",index,Self.planName(plan)))
                    } else {
                        notes.append(L("Event index check {0} · position {1}",cause,index))
                    }
                } else if (20...22).contains(issue),let index=p["InputIssueIndex"],
                          let n=p["InputMeasured"],let threshold=p["InputLimit"] {
                    notes.append(L("Index {0} · observed {1} · limit {2}",index,n,threshold))
                }
            } else if let stage=p["InputStage"],let code=p["InputControl"] {
                notes.append(L("Controller stage {0} · code {1}",stage,code))
            }
            if let tags=eventTags {
                notes.append(L("Event tags in arrival order · {0}",tags.map(String.init).joined(separator:" ")))
            }
            if let frames=p["InputFrames"],let pages=p["InputPages"] {
                notes.append(L("{0} waveform reads · {1} pages",frames,pages))
            }
        }
        if let pci=p["PCICommand"],let retained=p[family+"Retained"],let restored=p[family+"Restored"] {
            notes.append(L("PCI command {0} · retained {1} · restored {2}",pci,retained,restored))
        }
        return notes
    }

    /// A stop can be reported for one card of a pair. No report may be
    /// attributed to a different slot, app version, or previous recording.
    static func fresh(_ kind: Kind, card: String, before: InstrumentStatus,
                      after: InstrumentStatus) -> SD200StopReport? {
        guard before.cards.map(\.port)==[2,3],after.cards.map(\.port)==[2,3],
              Set(before.cards.map(\.registryID)).count==2,
              zip(before.cards,after.cards).allSatisfy({ pair in
                  let (old,current)=pair
                  return old.registryID != 0 && old.attachment==current.attachment &&
                    old.probe["ProbeVersion"]==SD200Target.versionNumber &&
                    old.probe["PCICommand"]==0 &&
                    !old.probe.contains(where:{ ($0.key.hasSuffix("Failure") || $0.key.hasSuffix("Retained")) && $0.value != 0 })
              }), let changed=after.card(card), let report=SD200StopReport(changed),report.kind==kind
        else { return nil }
        if kind == .analogStart {
            guard let old=before.card(card),!old.probe.keys.contains(where:{$0.hasPrefix("Comparator")}),
                  before.card(card=="A" ? "B":"A")==after.card(card=="A" ? "B":"A") else {return nil}
        }
        return report
    }

    private struct Envelope: Encodable {
        let format="SD200DriverStop1"
        let sessionID:String
        let rejected:SD200StopReport
    }

    func save(in folder: URL) throws -> URL {
        let dir=folder.standardizedFileURL
        guard folder.isFileURL,folder.path==dir.path,dir.resolvingSymlinksInPath().path==dir.path,
              UUID(uuidString:dir.lastPathComponent) != nil,
              try dir.resourceValues(forKeys:[.isDirectoryKey]).isDirectory==true else {throw SD200Plan.changed}
        let url=dir.appendingPathComponent(card+"-driver-stop.json")
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys]
        try encoder.encode(Envelope(sessionID:dir.lastPathComponent,rejected:self))
            .write(to:url,options:.withoutOverwriting)
        return url
    }

    static func stepName(_ code: Int) -> String {
        switch code {
        case 0: return L("Check acquisition request")
        case 1: return L("Prepare controller and front end")
        case 2: return L("Arm recorder")
        case 3: return L("Verify first cursor")
        case 4: return L("Check ring capacity")
        case 5: return L("Wait for the next window")
        case 6: return L("Read write cursor")
        case 7: return L("Set up DMA window")
        case 8: return L("Transfer window")
        case 9: return L("Restore PCI memory decoding")
        case 10: return L("Check transfer time")
        case 11: return L("Check slot mode")
        case 12: return L("Verify window data")
        case 13: return L("Compare overlapping data")
        case 14: return L("Check cursor timing")
        case 15: return L("Publish to the host")
        case 16: return L("Check final cursor")
        case 17: return L("Restore hardware state")
        case 18: return L("Verify acquisition summary")
        default: return L("Unrecognized driver check {0}",code)
        }
    }

    static func blockName(_ code: Int) -> String {
        switch code {
        case 0: return L("No transfer error identified")
        case 1: return L("Window selection")
        case 2: return L("Window seek")
        case 3: return L("DMA link closure")
        case 4: return L("Bus master deadline")
        case 5: return L("Stream routing")
        case 6: return L("DMA byte or word count")
        case 7: return L("Size or credit mismatch")
        case 8: return L("DMA access gate")
        case 9: return L("Memory controller state")
        case 10: return L("Missing controller poll")
        case 11: return L("DMA transport flags")
        case 12: return L("ADC word alignment")
        case 13: return L("Constant ADC fill")
        case 14: return L("Unexpected ADC pattern")
        default: return L("Unrecognized driver check {0}",code)
        }
    }

    static func burstName(_ code: Int) -> String {
        switch code {
        case 0: return L("No terminal check failure")
        case 1: return L("Comparator selection")
        case 2: return L("Front-end command count")
        case 3: return L("Acquisition controller")
        case 4: return L("Comparator source")
        case 5: return L("Record count or slot state")
        case 6: return L("Control register restoration")
        case 7: return L("Trigger receiver state")
        case 8: return L("Clock state")
        case 9: return L("Initial acquisition state")
        case 10: return L("Polling budget")
        case 11: return L("Front-end settling time")
        case 12: return L("Event controller")
        case 13: return L("Event data consistency")
        case 14: return L("Event baseline")
        case 15: return L("Event transfer credit")
        case 16: return L("Host timing interval")
        case 17: return L("Event DMA time")
        case 18: return L("Cursor checkpoints")
        case 19: return L("Hardware event index")
        case 20: return L("Cursor passed the reference")
        case 21: return L("Event span exceeds elapsed time")
        case 22: return L("Reference spacing")
        default: return L("Unrecognized driver check {0}",code)
        }
    }

    static func planName(_ code: Int) -> String {
        switch code {
        case 0: return L("No record plan failure")
        case 1: return L("Start and reference counts")
        case 2: return L("TDC and coarse reference")
        case 3: return L("TDC calibration limits")
        case 4: return L("Pretrigger setting")
        case 5: return L("Insufficient pretrigger")
        case 6: return L("Slot rollover limit")
        case 7: return L("Posttrigger length")
        case 8: return L("Reference center")
        case 9: return L("Window containment")
        default: return L("Unrecognized driver check {0}",code)
        }
    }
}
