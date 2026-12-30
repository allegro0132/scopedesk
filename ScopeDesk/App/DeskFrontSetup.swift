import Foundation

/// Unsaved input choices may outlive a driver replacement, never a change
/// of PCI devices. This snapshot cannot establish a link or authorize I/O.
struct DeskDraftBuffer:Equatable {
    struct Member:Equatable {
        let id,root:UInt64
        let bdf:String
        let port,channels,revision,barBytes,generation,lanes:Int

        init?(_ card:InstrumentStatus.Card) {
            guard let root=card.switchID,root != card.registryID,let port=card.port,
                  let channels=card.channels,let revision=card.revision,let bar=card.barBytes,
                  let generation=card.generation,let lanes=card.lanes else {return nil}
            self.id=card.registryID
            self.root=root
            self.bdf=card.bdf
            self.port=port
            self.channels=channels
            self.revision=revision
            self.barBytes=bar
            self.generation=generation
            self.lanes=lanes
        }
    }

    private let members:[Member]
    let presets:[DeskInputPreset]
    let token=UUID()

    static func inventory(_ observation:DeskObservation,beforeFront:Bool=true) -> [Member]? {
        guard let status=observation.status,let binding=observation.binding,
              binding.otherTunnelFunctions==0,
              DeskBinding(status,host:binding.host)==binding else {return nil}
        switch DeskDiscovery.eligible(status) {
        case .none,.noService,.incompatible,.changed:break
        default:return nil
        }
        switch observation.state {
        case .cold,.ready:
            guard observation.trusted==status,let target=try? SD200Target(status),
                  !beforeFront || target.frontTests==0 else {return nil}
        case .noService,.incompatible,.changed,.hostMissing,.hostInvalid,.accessDenied:break
        default:return nil
        }
        let nodes=observation.endpoints.compactMap(Member.init)
        return nodes.map(\.port)==[4,2,3] ? nodes:nil
    }

    init?(_ devices:DeskDevices) {
        guard let nodes=Self.inventory(devices.observation),
              let a=DeskInputPreset(devices.a,port:2),let b=DeskInputPreset(devices.b,port:3),
              a != DeskInputPreset(.init(),port:2) || b != DeskInputPreset(.init(),port:3)
        else {return nil}
        members=nodes
        presets=[a,b]
    }

    func matches(_ observation:DeskObservation) -> Bool {
        Self.inventory(observation)==members
    }
}

struct DeskDraftOffer:Equatable {
    let previous:DeskDraftBuffer
    let rows:[DeskFrontRow]
}

extension DeskDevices {
    mutating func updateDraftBuffer(for next:DeskObservation,changed:Bool) {
        let pending=buffered ?? (changed ? DeskDraftBuffer(self):nil)
        if let held=heldPlan,next.state != .interrupted,!held.matches(next) {heldPlan=nil}
        if changed {clearSetup()}
        // A terminating DEXT can leave one or more stale inventories. No
        // restoration is possible until the entire PCI topology matches.
        if let pending,next.state == .interrupted || pending.matches(next) {
            buffered=pending
        } else if buffered != nil {
            buffered=nil
        }
    }
}

@MainActor
extension DeskModel {
    var draftOffer:DeskDraftOffer? {
        guard let buffer=devices.buffered,buffer.matches(devices.observation),
              !waitingForDevice,!devices.scanning else {return nil}
        let rows=frontRows
        guard rows.map(\.preset.port)==[2,3],rows.allSatisfy({!$0.verified}),
              rows.map(\.preset) != buffer.presets else {return nil}
        return DeskDraftOffer(previous:buffer,rows:rows)
    }

    @discardableResult
    func resolveDraft(_ offer:DeskDraftOffer,restore:Bool) -> Bool {
        guard !locked,draftOffer==offer else {return false}
        if restore {
            let presets=offer.previous.presets
            guard presets.count==2,let a=presets[0].checked(2),let b=presets[1].checked(3)
            else {return false}
            sdDisconnected=false
            confirmSingle=false
            devices.a=a
            devices.b=b
        }
        devices.buffered=nil
        return true
    }
}

/// Two starting points for the four inputs. "Full" is the hardware
/// low-pass bypass, encoded as 300 during high-impedance qualification.
/// Neither preset selects a relay, starts a capture or saves preferences.
enum DeskFrontStart:CaseIterable {
    case buffer,stream

    var draft:SD200FrontSelection {
        let mhz=self == .buffer ? 300:20
        return SD200FrontSelection(rangeMV:1000,bandMHz:mhz,secondMV:1000,secondMHz:mhz)
    }

    func matches(_ rows:[DeskFrontRow]) -> Bool {
        rows.count==2 && rows.allSatisfy { row in
            row.preset==DeskInputPreset(draft,port:row.preset.port)
        }
    }
}

/// One front-end draft per two-channel board. Completed rows describe the
/// driver's actual front-end check and cannot be modified in this binding.
struct DeskFrontRow:Identifiable,Equatable {
    enum Edit {
        case range(Int), band(Int), separate(Bool)
    }

    let preset:DeskInputPreset
    let binding:DeskBinding
    let state:DeskDeviceState
    let verified:Bool

    var id:String { preset.port==2 ? "A":"B" }
    func range(_ input:Int) -> Int {input==0 ? preset.rangeMV:preset.secondMV}
    func band(_ input:Int) -> Int {input==0 ? preset.bandMHz:preset.secondMHz}

    func applying(_ edit:Edit,input:Int) -> SD200FrontSelection? {
        guard !verified,(0...1).contains(input),var value=preset.checked(preset.port) else {return nil}
        let second=input==1 && value.independent
        switch edit {
        case .range(let mv):
            if second {value.secondMV=mv} else {value.rangeMV=mv}
        case .band(let mhz):
            if second {value.secondMHz=mhz} else {value.bandMHz=mhz}
        case .separate(let active):
            if active != value.independent {value.copyFirst()}
            value.independent=active
        }
        if !value.independent {value.copyFirst()}
        return DeskInputPreset(value,port:preset.port)?.checked(preset.port)
    }
}

@MainActor
extension DeskModel {
    var frontRows:[DeskFrontRow] {
        guard devices.displaying,request.source == .device,
              let name=devices.selectedCard,canDraftInput(name),
              let status=devices.observation.status,let binding=devices.observation.binding else {return []}
        let prepared:Int
        if let hardware {
            guard devices.observation.trusted==hardware, let target=try? SD200Target(hardware),
                  target.version==SD200Target.versionNumber else {return []}
            prepared=target.frontTests
        } else {prepared=0}
        var rows=[DeskFrontRow]()
        for port in [2,3] {
            let items=devices.list.filter { $0.port==port }
            guard items.count==1,let item=items.first,item.channels==2,
                  item==devices.current || devices.offlinePair else {continue}
            let fixed=prepared>port-2
            let draft:SD200FrontSelection
            if fixed {
                guard let verified=TomicFrontPreset(snapshot:item.probe) else {return []}
                draft=SD200FrontSelection(rangeMV:verified.range(0),bandMHz:verified.band(0),
                    independent:verified.split,secondMV:verified.range(1),secondMHz:verified.band(1))
            } else {draft=port==2 ? devices.a:devices.b}
            guard status.cards.contains(item),
                  let preset=DeskInputPreset(draft,port:port) else {return []}
            rows.append(DeskFrontRow(preset:preset,binding:binding,state:devices.state,verified:fixed))
        }
        return rows
    }

    func applyFrontStart(_ choice:DeskFrontStart,rows:[DeskFrontRow]) {
        guard !locked,!waitingForDevice,!devices.rechecking,frontRows==rows,
              rows.map(\.id)==["A","B"],rows.allSatisfy({!$0.verified}),
              let a=DeskInputPreset(choice.draft,port:2)?.checked(2),
              let b=DeskInputPreset(choice.draft,port:3)?.checked(3) else {return}
        sdDisconnected=false
        confirmSingle=false
        devices.resetInputPaths()
        devices.a=a
        devices.b=b
    }

    func editFront(_ row:DeskFrontRow,input:Int,_ edit:DeskFrontRow.Edit) {
        guard !locked,!waitingForDevice,frontRows.contains(row),
              let index=devices.list.firstIndex(where:{$0.port==row.preset.port}),
              let value=row.applying(edit,input:input) else {return}
        sdDisconnected=false
        confirmSingle=false
        focusDevice(index,input:input)
        if row.id=="A" {devices.a=value} else {devices.b=value}
    }

    /// Copy only the two ranges, filters and linkage of the two selectors.
    /// Calibration data, consent and the saved presets stay with their ports.
    func copyFront(_ from:DeskFrontRow,to dest:DeskFrontRow) {
        guard !locked,!waitingForDevice,from.id != dest.id,!dest.verified else {return}
        let rows=frontRows
        guard rows.contains(from),rows.contains(dest),
              let draft=from.preset.checked(from.preset.port),
              let copied=DeskInputPreset(draft,port:dest.preset.port)?.checked(dest.preset.port)
        else {return}
        sdDisconnected=false
        confirmSingle=false
        if dest.id=="A" {devices.a=copied} else {devices.b=copied}
    }
}

/// Plan a centered 1 MΩ DC comparator request before committing the
/// front-end check. The preview never retains a trigger or requests a table.
/// The actual capture still rechecks the qualified front end and its path.
struct DeskDraftTrigger {
    enum Match:Equatable {
        case invalid, outside
        case nearby(Int),exact(Int)
        var marker:Int? {
            switch self {
            case .invalid,.outside:return nil
            case .nearby(let n),.exact(let n):return n
            }
        }
    }

    let card:String
    let input:Int
    let span:Int
    let band:Int
    let profile:TomicProfile?
    var source:String {card+String(input)}
    var stepUV:Int {span/2}
    var limitUV:Int {500*stepUV}

    init?(_ row:DeskFrontRow,input:Int,table:TomicProfile?) {
        guard !row.verified,(0...1).contains(input),
              let draft=row.preset.checked(row.preset.port),
              let preset=try? TomicFrontPreset(rangeMV:draft.rangeMV,bandMHz:draft.bandMHz,
                  second:draft.second(version:TomicFrontPreset.current)) else {return nil}
        card=row.id
        self.input=input
        span=preset.range(input)
        band=preset.band(input)
        if let table {
            guard table.version==TomicFrontPreset.current,table.card==row.id,
                  let qualified=table.qualified(preset) else {return nil}
            profile=qualified
        } else {profile=nil}
    }

    func level(_ step:Int)->String? {
        guard (-500...500).contains(step) else {return nil}
        return SenseChoice.millivolts(step*stepUV)
    }

    func match(_ text:String) -> Match {
        guard let uv=SenseChoice.microvolts(text) else {return .invalid}
        guard abs(uv)<=limitUV else {return .outside}
        let n=uv/stepUV
        guard !uv.isMultiple(of:stepUV) else {return .exact(n)}
        let close=(abs(uv)+stepUV/2)/stepUV
        return .nearby(uv<0 ? -close:close)
    }

    /// Matching the requested grid alone does not imply that a calibration
    /// table and both DAC codes will permit the setting.
    func spans(_ text:String) -> [Int] {
        guard let uv=SenseChoice.microvolts(text) else {return []}
        return TomicProfile.testRanges.filter { mv in
            abs(uv)<=500*(mv/2) && uv.isMultiple(of:mv/2)
        }
    }

    func estimate(_ text:String,rising:Bool) -> DeskEdgeEstimate? {
        guard let profile,case .exact(let value)=match(text) else {return nil}
        var pick=DeskEdgePick(input:input,rising:rising)
        pick.setSteps(value)
        return DeskEdgeEstimate(pick,profile:profile)
    }
}

@MainActor
extension DeskModel {
    var frontTriggerDraft:DeskDraftTrigger? {
        guard let name=devices.selectedCard,let card=devices.current,
              let row=frontRows.first(where:{$0.id==name && !$0.verified}) else {return nil}
        var table:TomicProfile?
        if let hardware,!waitingForDevice,hardware==devices.observation.trusted,
           hardware.card(name)==card,let target=try? SD200Target(hardware),
           target.tables>row.preset.port-2,sdProfiles.count==target.tables {
            table=sdProfiles.first(where:{$0.card==name && $0.registryID==card.identity})
        }
        return DeskDraftTrigger(row,input:devices.input,table:table)
    }
}

/// What the operator saw when pressing a preset button. Single-board and
/// paired recall use the same port records. No profile, driver identity,
/// trigger, relay choice or permission to prepare a board is persisted.
struct DeskPresetSelection:Equatable {
    enum Change { case save,recall,forget }

    let rows:[DeskFrontRow]
    let saved:[Int:DeskInputPreset]

    init?(_ rows:[DeskFrontRow],saved:[Int:DeskInputPreset]) {
        let writable=rows.filter { !$0.verified }
        guard let first=writable.first,writable.count<=2,
              writable.allSatisfy({$0.binding==first.binding && $0.state==first.state}),
              writable.count==1 || writable.map({$0.preset.port})==[2,3] else {return nil}
        self.rows=writable
        self.saved=saved.filter { pair in writable.contains(where:{$0.preset.port==pair.key}) }
    }

    var complete:Bool {rows.allSatisfy {saved[$0.preset.port]?.checked($0.preset.port) != nil}}
    var current:Bool {rows.allSatisfy {saved[$0.preset.port]==$0.preset}}

    func only(_ row:DeskFrontRow) -> Self? {
        guard rows.contains(row) else {return nil}
        return Self([row],saved:saved)
    }
}

@MainActor
extension DeskModel {
    var presetSelection:DeskPresetSelection? {
        DeskPresetSelection(frontRows,saved:devices.saved)
    }

    /// Recheck the entire displayed set and the shared preferences before
    /// changing either draft. The other app can have edited a preset while
    /// this control was waiting for its action on the main queue.
    @discardableResult
    func changePreset(_ change:DeskPresetSelection.Change,_ selection:DeskPresetSelection,
                      preferences:UserDefaults = DeskInputPreset.preferences) -> Bool {
        guard !locked,!waitingForDevice,let current=presetSelection,
              selection.rows.allSatisfy({current.rows.contains($0)}),
              DeskPresetSelection(selection.rows,saved:devices.saved)==selection else {return false}
        for row in selection.rows {
            let port=row.preset.port
            guard DeskInputPreset.read(port,preferences:preferences)==selection.saved[port] else {
                readInputPresets(preferences:preferences)
                return false
            }
        }
        switch change {
        case .recall:
            guard selection.complete,!selection.current else {return false}
            var a=devices.a,b=devices.b
            for row in selection.rows {
                let port=row.preset.port
                guard let draft=selection.saved[port]?.checked(port) else {return false}
                if port==2 {a=draft} else {b=draft}
            }
            sdDisconnected=false
            confirmSingle=false
            devices.a=a
            devices.b=b
        case .save:
            guard !selection.current else {return false}
            var writes=[Int:Data]()
            for row in selection.rows {
                let port=row.preset.port
                guard row.preset.checked(port) != nil,let data=try? JSONEncoder().encode(row.preset)
                else {return false}
                if selection.saved[port] != row.preset {writes[port]=data}
            }
            for (port,data) in writes {preferences.set(data,forKey:DeskInputPreset.key(port))}
            readInputPresets(preferences:preferences)
            return selection.rows.allSatisfy {devices.saved[$0.preset.port]==$0.preset}
        case .forget:
            guard selection.rows.count==1,let row=selection.rows.first,selection.complete else {return false}
            preferences.removeObject(forKey:DeskInputPreset.key(row.preset.port))
            readInputPresets(preferences:preferences)
            return devices.saved[row.preset.port]==nil
        }
        return true
    }
}

/// One explicit preparation request. A cold pair starts with the existing
/// chassis procedure. The typed six-step analog procedure is constructed
/// only for a newly verified warm pair, before the first table read.
struct DeskSetupPlan {
    let initial:SD200Target
    let origin:DeskObservation
    let first,second:DeskInputPreset

    init?(_ target:SD200Target,connection:DeskObservation,
          a:SD200FrontSelection,b:SD200FrontSelection,resumeLive:Bool=false) {
        guard let live=connection.trusted, live.cards==target.cards,
              let binding=connection.binding, !binding.host.isEmpty,
              DeskBinding(live,host:binding.host)==binding,
              target.version==TomicFrontPreset.current,
              let first=DeskInputPreset(a,port:2),let second=DeskInputPreset(b,port:3) else {return nil}
        if target.cold {
            guard connection.state == .cold,target.actions(seconds:0)==[.prepare] else {return nil}
        } else {
            guard (try? SD200AnalogSetup(target:target,first:a,second:b,resumeLive:resumeLive)) != nil else {return nil}
        }
        self.initial=target
        self.origin=connection
        self.first=first
        self.second=second
    }

    var supportsPassive:Bool {
        initial.frontTests==0 && initial.otherTunnelFunctions==0 &&
        initial.cards.allSatisfy {SD200Target.supportsPassive($0.probe)}
    }
    var startsCold:Bool {initial.cold}
    var count:Int {SD200AnalogSetup.actions.count + (startsCold ? 1:0)}

    func analog(after current:DeskObservation) throws -> SD200AnalogSetup {
        guard let status=current.trusted,let binding=current.binding,binding==origin.binding,
              DeskBinding(status,host:binding.host)==binding,current.installed==origin.installed,
              current.state == .ready,startsCold || current==origin,
              let a=first.checked(2),let b=second.checked(3) else {throw SD200Plan.changed}
        return try SD200AnalogSetup(target:SD200Target(status),first:a,second:b,resumeLive:initial.tables>0)
    }

    func accepts(_ now:DeskObservation,a:SD200FrontSelection,b:SD200FrontSelection) -> Bool {
        now==origin && DeskInputPreset(a,port:2)==first && DeskInputPreset(b,port:3)==second
    }
}

@MainActor
extension DeskModel {
    func setupPlan(_ target:SD200Target,resumeLive:Bool=false) -> DeskSetupPlan? {
        guard !locked, !waitingForDevice, request.source == .device,
              devices.observation.trusted==hardware, hardware?.cards==target.cards else {return nil}
        return DeskSetupPlan(target,connection:devices.observation,a:devices.a,b:devices.b,resumeLive:resumeLive)
    }
}

/// Only two selector values per input are portable. A recording never
/// supplies the destination's service, relay positions or calibration.
struct DeskRecordedInputs:Equatable {
    let inputs:[DeskInputPreset]

    private init?(_ drafts:[SD200FrontSelection]) {
        let rows=drafts.enumerated().compactMap{DeskInputPreset($0.element,port:$0.offset+2)}
        guard drafts.count==2,rows.count==2 else {return nil}
        inputs=rows
    }
    init?(_ pair:PairedAnalogSource) {
        guard pair.source=="directDMA",pair.bindings?.count==2 else {return nil}
        self.init([pair.a,pair.b].compactMap { c in
            guard let preset=c.front.preset else {return nil}
            return SD200FrontSelection(rangeMV:preset.range(0),bandMHz:preset.band(0),
                independent:preset.split,secondMV:preset.range(1),secondMHz:preset.band(1))
        })
    }
    init?(_ index:DuoRecording.Index) {
        guard index.origin=="directDMA",let fronts=index.fronts,fronts.count==2,
              fronts.allSatisfy({$0.valid(version:index.probeVersion)}) else {return nil}
        self.init(fronts.map { item in
            let mv=item.rangesMV,bands=item.bandsMHz
            return SD200FrontSelection(rangeMV:mv[0],bandMHz:bands[0],independent:item.split,
                                       secondMV:mv[1],secondMHz:bands[1])
        })
    }
    init?(_ recording:SD200Recording) {
        switch recording {
        case .duo(let pair,_,_,_,_):self.init(pair.index)
        case .joint(let file,_):self.init(file.header.source)
        default:return nil
        }
    }
    func summary(_ i:Int)->String {
        let input=inputs[i/2]
        let mv=i%2==0 ? input.rangeMV:input.secondMV
        let band=i%2==0 ? input.bandMHz:input.secondMHz
        return TomicProfile.spanV(mv)+" Vpp · "+String(band)+" MHz"
    }
}

struct DeskRecordedOffer:Equatable {
    let inputs:DeskRecordedInputs
    let rows:[DeskFrontRow]
    let page:UUID
    var same:Bool {rows.map(\.preset)==inputs.inputs}
}

@MainActor
extension DeskModel {
    var recordedOffer:DeskRecordedOffer? {
        guard !locked,!waitingForDevice,!devices.scanning,!devices.trigger,
              devices.back?.page==page.id,devices.back?.request.source == .device,
              let recording=sdRecording,let inputs=DeskRecordedInputs(recording),
              DeskDraftBuffer.inventory(devices.observation) != nil else {return nil}
        let rows=frontRows
        guard rows.map(\.preset.port)==[2,3],!rows.contains(where:\.verified) else {return nil}
        return DeskRecordedOffer(inputs:inputs,rows:rows,page:page.id)
    }

    @discardableResult
    func useRecordedInputs(_ offer:DeskRecordedOffer)->Bool {
        guard !offer.same,recordedOffer==offer,let a=offer.inputs.inputs[0].checked(2),
              let b=offer.inputs.inputs[1].checked(3) else {return false}
        sdDisconnected=false
        confirmSingle=false
        devices.resetInputPaths()
        devices.a=a
        devices.b=b
        return true
    }
}
