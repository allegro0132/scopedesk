import Foundation

#if !PXIE_NATIVE_DESK
#error("Only the signed in-process instrument client may adjust the sample clock.")
#endif

/// One explicitly initiated stage. Pilot analysis, the closed PCI
/// transaction and event-chain validation are common to CLI and GUI.
struct SD200ClockSession {
    static let command=DeskClockEvidence.command
    static let labels=DeskClockEvidence.wiring
    static let edge=SD200DualProbeRequest.edge
    typealias Note=DeskProbeChain.Note
    let target:SD200Target
    let round:Int
    let previous:UUID?
    let wiring:String

    static func next(_ t:SD200Target) -> Int? {
        let rows=t.cards.map(\.probe)
        guard t.version==TomicFrontPreset.current,t.version>=OscillatorReceipt.firstVersion,
              !t.cold,!t.hasLiveHistory,t.otherTunnelFunctions==0,t.tables==2,t.adjusted==2,
              t.frontTests==2,t.edgeTests==0,let front=JointSeriesPass.clockFront(rows),
              rows.allSatisfy({ row in
                  TomicFrontPreset(snapshot:row)==front && row["PCICommand"]==0 &&
                  !row.keys.contains {$0.hasPrefix("PFI1") || $0.hasPrefix("Ring") || $0.hasPrefix("Input")}
              }),let n=JointSeriesPass.next(rows),labels.indices.contains(n-1),
              t.actions(seconds:0).contains(.joint),
              JointSeriesPass.workflow(rows,clock:true,burst:true,depth:.four,pass:n,trigger:edge)
        else {return nil}
        if n==1 {return rows.contains(where:{$0.keys.contains(where:{$0.hasPrefix("Osc")})}) ? nil:n}
        guard rows.allSatisfy({$0["OscStep"]==min(n-1,4)}),
              PairedAnalogTrial.committed(rows,expected:edge,burst:true) else {return nil}
        return n
    }

    init(_ t:SD200Target,round:Int,previous:UUID?,wiring:String?=nil) throws {
        guard Self.next(t)==round,(previous==nil)==(round==1) else {throw SD200Plan.changed}
        let declared=wiring ?? Self.labels[round-1]
        guard DeskClockEvidence.accepts(declared,stage:round,version:t.version) else {throw SD200Plan.changed}
        self.target=t;self.round=round;self.previous=previous;self.wiring=declared
    }

    static func run(_ args:[String]) throws -> Note {
        try SD200Plan.checkedHost()
        let t=try SD200Target(InstrumentStatus.scan())
        guard (5...6).contains(args.count),args[0]==command,Array(args[1...2])==t.cards.map(\.identity),
              let n=Int(args[3]),String(n)==args[3],labels.indices.contains(n-1),
              DeskClockEvidence.accepts(args[4],stage:n,version:t.version),args.count==(n==1 ? 5:6) else {throw SD200Plan.changed}
        let previous=n>1 ? UUID(uuidString:args[5]):nil
        guard n==1 || previous?.uuidString==args[5] else {throw SD200Plan.changed}
        return try Self(t,round:n,previous:previous,wiring:args[4]).capture(stop:SD200Stop()).note
    }

    /// Resolve by the two service IDs AND the complete archived
    /// counter chain. Never select a recording by date or file order.
    static func predecessor(_ target:SD200Target,round:Int) throws -> UUID? {
        if round==1 {return nil}
        let root=try SD200Plan.root()
        let ids=target.cards.map(\.identity)
        let rows=target.cards.map(\.probe)
        let bindings=try target.cards.map {"0x"+String(try Chassis.driverBinding($0.registryID),radix:16)}
        var found=[UUID]()
        for url in try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:nil) {
            guard let id=UUID(uuidString:url.lastPathComponent),id.uuidString==url.lastPathComponent else {continue}
            let tag=url.appendingPathComponent(DeskProbeChain.sidecar)
            guard tag.resolvingSymlinksInPath()==tag,
                  let size=try? tag.resourceValues(forKeys:[.fileSizeKey]).fileSize,size<=16384,
                  let n=try? JSONDecoder().decode(Note.self,from:Data(contentsOf:tag)),
                  n.command==command,n.registryIDs==ids,n.bindings==bindings,n.round==round-1,
                  n.referenceTicks.count==2,n.referenceTicks.enumerated().allSatisfy({ i,ticks in
                      ticks.count==4 && ticks.last==UInt64(exactly:rows[i]["JointLast"] ?? -1)
                  }),n.oscillator?.matches(rows)==true else {continue}
            found.append(id)
        }
        guard found.count==1 else {throw DeskClockEvidence.invalid}
        return found[0]
    }

    /// Reopen a completed stage after relaunch, including the last group,
    /// without creating a new capture request or changing device registers.
    static func restoredNote(_ target:SD200Target) throws -> Note {
        guard let order=JointSeriesPass.confirmed(target.cards.map(\.probe)),
              let n=order.first?.number,(1...labels.count).contains(n),
              let uid=try predecessor(target,round:n+1)
        else {throw DeskClockEvidence.invalid}
        return try checkedPrior(target,previous:uid,round:n+1).note
    }

    /// Offline only. Resolve the currently selected group within the
    /// verified library again and fit the two lanes of each input on
    /// group 4. Measurements in groups 5–7 never train the filters.
    static func review(_ note:Note) throws -> DeskCorrected {
        guard note.command==command,(4...7).contains(note.round),
              note.oscillator?.verifiedAgainstPilot==true,
              let uid=UUID(uuidString:URL(fileURLWithPath:note.file).deletingLastPathComponent().lastPathComponent)
        else {throw DeskClockEvidence.invalid}
        let file=try SD200Plan.root().appendingPathComponent(uid.uuidString)
            .appendingPathComponent(PairedAnalogTrial.filename)
        guard file.path==note.file else {throw DeskClockEvidence.invalid}
        let entry=try PairedAnalogFile.open(file)
        guard try DeskProbeChain(entry).note==note else {throw DeskClockEvidence.invalid}
        let source=SD200Recording.joint(entry,0)
        let report=try DeskAperture.analyze(source)
        guard !report.simulated,report.clockEvidence==note.oscillator,report.hardwareClockAdjusted,
              report.alignment != nil,report.referenceHoldout.count==2,
              report.segments.count==4,report.inputs==["A0","B1"] else {throw DeskClockEvidence.invalid}
        return DeskCorrected(source:source,report:report,slot:0,page:report.segments[0].edgePage ?? source.focus)
    }

    private static func checkedPrior(_ target:SD200Target,previous:UUID,round:Int) throws -> DeskProbeChain {
        let url=try SD200Plan.root().appendingPathComponent(previous.uuidString)
            .appendingPathComponent(PairedAnalogTrial.filename)
        let old=try DeskProbeChain(PairedAnalogFile.open(url))
        let bindings=try target.cards.map {"0x"+String(try Chassis.driverBinding($0.registryID),radix:16)}
        guard old.note.round==round-1,old.note.registryIDs==target.cards.map(\.identity),
              old.note.bindings==bindings,old.note.oscillator?.matches(target.cards.map(\.probe))==true,
              old.note.bandwidthMHz==JointSeriesPass.clockFront(target.cards.map(\.probe))?.bandMHz,
              old.order==JointSeriesPass.confirmed(target.cards.map(\.probe)) else {throw DeskClockEvidence.invalid}
        try old.validateClockHistory()
        return old
    }

    struct Output {
        let note:Note
        let recording:SD200Recording
        let status:InstrumentStatus
    }

    func capture(stop:SD200Stop) throws -> Output {
        try SD200Plan.checkedHost()
        let now=try SD200Target(InstrumentStatus.scan())
        guard target.cards==now.cards,Self.next(now)==round,
              let front=JointSeriesPass.clockFront(now.cards.map(\.probe)) else {throw SD200Plan.changed}
        let prior=try previous.map {try Self.checkedPrior(target,previous:$0,round:round)}
        let pulse=DeskClockEvidence.isPulse(wiring)
        guard !pulse || front.field==PXIeWidePilotFront,
              DeskClockEvidence.follows(wiring,prior:prior?.note.declaredWiring) else {throw SD200Plan.changed}
        let plan=SD200Plan(target:target,action:.joint,trigger:Self.edge,burstDepth:.four,
                           jointBurst:true,jointPass:round,clockSeries:true,pulseClock:pulse)
        guard !plan.pfi1,plan.position == .zero,plan.sense==nil,!stop.requested else {throw SD200Plan.changed}
        let captured:SD200Result
        do {
            captured=try plan.run(previous:nil,stop:stop)
        } catch {
            // A failed capture may leave no receipt. Inspect the original
            // pair's published status without issuing any client command.
            if let state=try? InstrumentStatus.scan(),
               state.cards.map(\.attachment)==target.cards.map(\.attachment),
               state.cards.allSatisfy({ ($0.serviceID ?? 0)>0 }),
               let reason=DeskClockEvidence.pilotStop(state.cards.map(\.probe),group:round) {
                throw ScopeError(reason+" · "+error.scopeDescription)
            }
            throw error
        }
        let after=try SD200Target(captured.status)
        let rows=after.cards.map(\.probe)
        guard after.otherTunnelFunctions==0,after.cards.map(\.registryID)==target.cards.map(\.registryID),
              rows.allSatisfy({$0["PCICommand"]==0 && $0["JointRestored"]==1 && $0["JointArchived"]==1}),
              PairedAnalogTrial.committed(rows,expected:Self.edge,burst:true),
              case .joint(let file,0)?=captured.recording else {throw SD200Plan.changed}
        let source=file.header.source
        let order=try JointSeriesPass.metadata(source,file.checks)
        let tables=[source.a.table,source.b.table]
        let ids=target.cards.map(\.identity)
        let live=try target.cards.map {"0x"+String(try Chassis.driverBinding($0.registryID),radix:16)}
        guard source.source=="directDMA",!source.provenance.simulated,source.sharedBurst,source.pulseClock==pulse,source.stepLayout?.depth == .four,
              source.bindings==live,order.count==2,order.allSatisfy({$0.number==round}),
              order==JointSeriesPass.confirmed(rows),tables.map(\.registryID)==ids,
              tables.allSatisfy({$0.verified}),file.checks.burstTrigger==Self.edge,
              JointSeriesPass.clockFront(rows)==front,
              [source.a.front,source.b.front].allSatisfy({$0.preset==front}),
              prior==nil || (prior?.tableDigests==tables.compactMap(\.sha256) &&
                            prior?.order.map(\.last)==order.map(\.previous)),
              file.url==captured.folder.appendingPathComponent("AB.pxjoint") else {throw SD200Plan.changed}
        var observations=prior?.note.oscillator?.observations ?? []
        var receipts=prior?.note.oscillator?.receipts ?? []
        if round<=4,let sample=try DeskAperture.clockPilot(file,open:round==1) {observations.append(sample)}
        let setting=try ClockDeskew.plan(observations)
        if round<=4 {
            guard !stop.requested else {throw SD200Plan.changed}
            receipts=try SD200Native.serialized {
                try SD200Plan.checkedHost()
                var out=[OscillatorReceipt]()
                var expected=rows
                for (i,name) in ["A","B"].enumerated() {
                    let current=try Chassis.scan()
                    let bound=try SD200Target(DeskDiscovery.decode(current))
                    guard let role=TopazClient(rawValue:name),bound.cards.map(\.probe)==expected,
                          bound.cards.map(\.identity)==ids,bound.otherTunnelFunctions==0,
                          try bound.cards.map({"0x"+String(try Chassis.driverBinding($0.registryID),radix:16)})==live
                    else {throw SD200Plan.changed}
                    let reply=try role.adjustClock(current,table:tables[i],step:round,fs:i==0 ? 0:setting.fs)
                    expected[i]=expected[i].filter{!$0.key.hasPrefix("Osc")}.merging(reply.fields){_,v in v}
                    out.append(reply)
                }
                return out
            }
        }
        let proof=DeskClockEvidence(observations:observations,correction:setting.fit,receipts:receipts,
                                    fileSHA256:file.fileSHA256,previousSHA256:prior?.file.fileSHA256,
                                    verifiedAgainstPilot:round>=4)
        try proof.check(file,round:round,order:order)
        let status=try InstrumentStatus.scan()
        let finish=try SD200Target(status)
        guard proof.matches(finish.cards.map(\.probe)),
              finish.cards.map(\.identity)==ids,finish.otherTunnelFunctions==0,
              finish.cards.enumerated().allSatisfy({i,c in
                  c.probe.filter{!$0.key.hasPrefix("Osc")}==rows[i].filter{!$0.key.hasPrefix("Osc")}
              }),Self.next(finish)==(round==Self.labels.count ? nil:round+1) else {throw SD200Plan.changed}
        let note=Note(command:Self.command,version:target.version,round:round,registryIDs:ids,bindings:live,
                      file:file.url.path,declaredWiring:wiring,previousSession:previous?.uuidString,
                      externalInputs:round==1 ? []:["A0:10x","B1:10x"],inputOhms:1_000_000,rangeMVpp:1000,
                      bandwidthMHz:front.bandMHz,coupling:"DC",internalStep:"A1 rising 0 mV",backplane:"PXI_Trig0",
                      pfiOutputRequested:pulse,wiringVerified:false,relativeDelayVerified:false,
                      referenceTicks:[file.checks.recordsA,file.checks.recordsB].map{$0.map(\.reference)},
                      dataSHA256:file.header.summaries.map(\.dataSHA256),oscillator:proof)
        let data=try JSONEncoder().encode(note)
        guard data.count<=16384 else {throw DeskClockEvidence.invalid}
        try data.write(to:captured.folder.appendingPathComponent(DeskProbeChain.sidecar),options:.withoutOverwriting)
        guard try DeskProbeChain(file).note==note else {throw DeskClockEvidence.invalid}
        return Output(note:note,recording:.joint(file,0),status:status)
    }
}
