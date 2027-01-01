import Foundation

/// Each physical module owns its own retention interval, calibration and
/// rate. Shared start adds pairwise timing evidence against the same source.
/// No independent tracks are put on a common time axis.
struct FleetRecording: Sendable {
    struct Track: Identifiable, Sendable {
        let id: FleetBinding
        let recording: SD200LiveRecording
    }
    let plan: FleetPlan
    let tracks: [Track]
    let starts: [DuoStart]
    let clock:FleetClock?
    var backlogStops:[FleetBinding] {
        tracks.compactMap { $0.recording.receipt.backlog?.tripped==true ? $0.id:nil }
    }
    var missing: [FleetBinding] {
        let ids=Set(tracks.map(\.id))
        return plan.ordered.map(\.id).filter {!ids.contains($0)}
    }
    static func validate(_ plan:FleetPlan, _ receipts:[RollingReceipt]) throws -> [DuoStart] {
        try plan.validate()
        guard plan.buffer==nil,let first=receipts.first,receipts.count<=plan.members.count,
              Set(receipts.map(\.registryID)).count==receipts.count else {throw RollingMemory.invalid}
        let ids=Set(receipts.map(\.registryID))
        let members=plan.ordered.filter {ids.contains("0x"+String($0.id.registryID,radix:16))}
        let shared=plan.timing == .sharedStart
        guard receipts.count==members.count,!shared || members.count==plan.members.count else {
            throw RollingMemory.invalid
        }
        var events=[DuoStart]()
        for (i,item) in receipts.enumerated() {
            try item.validateForReplay()
            let member=members[i]
            guard item.registryID=="0x"+String(member.id.registryID,radix:16),
                  item.rate==member.rate,item.sampledInput==member.liveInput,item.capacityBytes==member.windowMiB<<20,
                  item.parallelDMA==nil || (shared && members.count==2),
                  (item.launch != nil)==shared,item.card==(shared && i>0 ? "B":"A") else {
                throw RollingMemory.invalid
            }
            if shared && i>0 {events.append(try first.validatePair(item))}
        }
        return events
    }

    init(plan:FleetPlan, tracks:[Track]) throws {
        let evidence=try Self.validate(plan,tracks.map { $0.recording.receipt })
        guard tracks.allSatisfy({track in
            plan.members.contains(where:{$0.id==track.id}) &&
              track.recording.receipt.registryID=="0x"+String(track.id.registryID,radix:16) &&
              track.recording.memory.receipt==track.recording.receipt && track.recording.companion==nil
        }) else {throw RollingMemory.invalid}
        self.plan=plan
        self.tracks=tracks
        starts=evidence
        clock=plan.timing == .sharedStart ? try FleetClock(ports:tracks.map(\.id.port),pulses:evidence):nil
    }

    func frame(_ id:FleetBinding,start:Int,count:Int=SD200LiveRecording.pageGroups,
               estimate:Bool=false) throws -> ScopeFrame {
        guard let track=tracks.first(where:{$0.id==id}) else {throw RollingMemory.invalid}
        let page=try track.recording.frame(start:start,count:count,estimate:estimate)
        var metadata=page.metadata
        metadata.details["card"]=id.label
        metadata.details["physicalPort"]=String(id.port)
        metadata.details["acquisitionGroup"]=plan.id.uuidString
        metadata.details["commonStart"]=starts.isEmpty ? "none":"PXI_Trig0"
        metadata.details["triggerSource"]=plan.source?.label
        metadata.details["relativeDelayVerified"]="false"
        metadata.details["hardwarePhaseVerified"]="false"
        return try ScopeFrame(channels:page.channels,values:page.values,unit:page.unit,
            startS:page.startS,intervalS:page.intervalS,source:"PXIe-5160 · "+id.label+" · "+plan.name,
            first:page.first,metadata:metadata)
    }
}

extension FleetRecording {
    struct Index:Encodable {
        let format="PXIe-5160 acquisition group 1"
        let plan:FleetPlan
        let boards:[SD200LiveRecording.Manifest]
        let starts:[DuoStart]
        let hardwarePhaseVerified=false
        let reference="PXI_Clk10"
    }
    @discardableResult func export(_ url:URL) throws -> Index {
        try SD200ArrayIO.publish(url,suffix:"pxgroup",error:RollingMemory.invalid) {folder in
            let boards=try tracks.map {try $0.recording.writeBoard(folder,member:$0.id)}
            return Index(plan:plan,boards:boards,starts:starts)
        }
    }
}
