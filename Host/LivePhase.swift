#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// A stopped, verified shared arm is the unit of admission. Never infer a
/// pair from matching port numbers or from absolute clock counter values.
struct LivePhaseIntent:Sendable {
    enum Action:Int,Sendable {case center=1,pilot,correct,check,home}
    let id:FleetBinding
    let role,ordinal,sequence,previous,fs,preset,route,listener,previousStep:Int
    let readyUS,reference,token,sessionUS:UInt64
    let action:Action
    let diagnostic:Bool
    static var invalid:ScopeError {ScopeError("Shared clock adjustment requires a fresh, matching, stopped trigger pair")}
    init(_ p:[String:Int],id:FleetBinding,source:Bool,action:Action,correctionFS:Int?=nil)throws {
        let role=source ? 1:2
        let step=action.rawValue
        let last=p["LivePhaseStep"] ?? 0
        let sequence=p["LivePhaseSequence"] ?? 0
        let old=p["LivePhaseCode"] ?? 0
        let active=(1...4).contains(last)
        guard id.valid,p["LivePhaseProtocol"]==PXIeLivePhaseVersion,p["LiveBusProtocol"]==PXIeLiveBusProtocol,
              p["PCICommand"]==0,p["LiveRefReady"]==1,p["LiveRefRestored"]==1,p["LiveRefFailure"]==0,
              p["LiveRefRetained"]==0,p["LiveRefInFlight"]==0,p["LiveRefAbandoned"]==0,
              p["LiveRefFrontReleased"]==1,p["LiveRefPinsReleased"]==1,
              let n=p["LiveRefOrdinal"],let count=UInt32(exactly:n),n>0,p["LiveRefVerifiedThrough"]==n,
              let ticks=p["LiveRefReference"],(1..<(1<<61)).contains(ticks),
              let route=p["LiveBusHit"],let code=UInt32(exactly:route),
              let listener=p["LiveBusListener"],let ready=p["LiveBusReadyUS"],ready>=0,
              let band=p["LiveRefBand"],[20,175,300].contains(band),
              let front=TomicFrontPreset(rangeMV:1000,bandMHz:band),
              (0...5).contains(last),(0..<Int(UInt32.max)).contains(sequence),
              (p["LivePhaseActive"] ?? 0)==(active ? 1:0),(p["LivePhaseFailure"] ?? 0)==0,
              sequence==0 ? (last==0 && old==0):
                (last>0 && (1..<65535).contains(old) && p["LivePhaseRestored"]==1),
              active ? (p["LivePhaseRole"]==role && (action == .home || step==last+1)):action == .center,
              (action == .correct)==(correctionFS != nil),(-200000...200000).contains(correctionFS ?? 0) else {
            throw Self.invalid
        }
        let session=action == .center ? ready:p["LivePhaseSessionUS"] ?? 0
        guard session>0 else {throw Self.invalid}
        let test=p["LiveRefTest"]==1
        if action != .home {
            guard route==p["LiveRefIO"],pxieLiveBusRole(code)==role,listener>0,ready>0,
                  pxieLiveIOPreset(code)==front.field,source || (!test && listener==n),
                  p["LiveRefRecordOK"]==1,p["LiveRefSlotOK"]==1,
                  n>(p["LivePhaseOrdinal"] ?? 0),ticks>(p["LivePhaseReference"] ?? 0)
            else {throw Self.invalid}
        }
        let fs=source ? 0:action == .pilot ? 100000:correctionFS ?? 0
        let token=pxieLivePhaseToken(count,UInt32(role),UInt32(step),Int32(fs))
        guard token != 0 else {throw Self.invalid}
        sessionUS=UInt64(session)
        self.id=id;self.role=role;ordinal=n;self.sequence=sequence+1;self.action=action
        self.fs=fs;self.token=token;reference=UInt64(ticks);preset=front.field;previous=old
        previousStep=last;self.route=route;self.listener=listener;readyUS=UInt64(ready);diagnostic=test
    }
    func paired(with b:Self)throws {
        guard role==1,b.role==2,action==b.action,
              id.switchID==b.id.switchID,id.controller==b.id.controller,id.port != b.id.port,
              id.registryID != b.id.registryID,id.serviceID != b.id.serviceID,id.bdf != b.id.bdf,
              preset==b.preset,sessionUS==b.sessionUS,action == .home ||
                 (listener==b.ordinal && readyUS==b.readyUS && !b.diagnostic)
        else {throw Self.invalid}
    }
    func validate(_ p:[String:Int])throws {
        let q=try Self(p,id:id,source:role==1,action:action,correctionFS:action == .correct ? fs:nil)
        guard q.token==token,q.sequence==sequence,q.previous==previous,q.reference==reference,
              q.sessionUS==sessionUS,q.readyUS==readyUS,q.listener==listener,q.route==route,q.preset==preset,
              q.diagnostic==diagnostic,q.previousStep==previousStep else {throw Self.invalid}
    }
}

/// Signed and software-checked oscillator command. The DAC shadow is not
/// the measured sample delay. Both values have independent provenance.
struct LivePhaseReceipt:Sendable,Encodable {
    let id:FleetBinding
    let tableSHA256:String
    let role,ordinal,sequence,step,fs,previous,code,zero,stepAS:Int
    let reads,writes,readyPolls,elapsedUS:Int
    let reference,sessionUS:UInt64
    let words:[UInt64]
    let physicalPhaseMeasured=false
    init(_ v:[UInt64],intent q:LivePhaseIntent,phase scale:TomicClockPhase,hash:String)throws {
        let err=OscillatorReceipt.invalid
        let k=q.action == .home ? 1:q.action.rawValue
        let prior=k==1 ? 0:q.previous
        let wire=try OscillatorReceipt.wire(card:q.role==1 ? "A":"B",step:k,requestedFS:q.fs)
        let next=try OscillatorReceipt.target(scale,current:prior,fs:q.fs)
        let pilot=try OscillatorReceipt.target(scale,current:scale.zero,fs:100000)
        guard hash.utf8.count==64,hash.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}),
              k==1 || (q.role==1 || k==2 ? prior==scale.zero:k==4 || prior==pilot),
              v.count==16,v[0]==UInt64(PXIeStampAPI),v[1]==q.id.registryID,v[2]==wire,v[3]==q.reference,
              v[4]==UInt64(scale.zero)|(UInt64(scale.stepAS)<<32),v[5]==UInt64(prior)|(UInt64(next)<<32),
              v[7]>>32==2,v[8]<1500000,v[9]==0x100000001,v[10]==0,v[11]==0,v[12]==q.token,
              v[13]==UInt64(q.previous)|(UInt64(q.sequence)<<32),
              v[14]==UInt64(q.route),v[15]==UInt64(q.preset) else {throw err}
        let polls=Int(v[7]&0xffffffff),set=prior != next
        let reads=84+polls+(set ? 3:0),writes=set ? 5:0
        guard set ? (2...4000).contains(polls) && v[8]>=572000:polls==0,
              v[6]==UInt64(reads)|(UInt64(writes)<<32) else {throw err}
        words=v;id=q.id;tableSHA256=hash;role=q.role;ordinal=q.ordinal;sequence=q.sequence;step=q.action.rawValue
        sessionUS=q.sessionUS
        fs=q.fs;reference=q.reference;previous=q.previous;code=next;zero=scale.zero;stepAS=scale.stepAS
        self.reads=reads;self.writes=writes;readyPolls=polls;elapsedUS=Int(v[8])
    }
    var fields:[String:Int] {
        ["Step":step,"Role":role,"Sequence":sequence,"Active":step==5 ? 0:1,"Ordinal":ordinal,
         "SessionUS":Int(sessionUS),"Reference":Int(reference),"Previous":previous,"Amount":fs+200000,"Zero":zero,"StepAS":stepAS,
         "Code":code,"Reads":reads,"Writes":writes,"Ready":readyPolls,"Checks":2,"Elapsed":elapsedUS,
         "Restored":1,"Failure":0,"At":0,"Last":0]
    }
    func matches(_ p:[String:Int])->Bool {
        fields.allSatisfy {p["LivePhase"+$0.key]==$0.value}
    }
}

enum LivePhaseRun {
    static func apply(_ a:FleetBinding,_ b:FleetBinding,action:LivePhaseIntent.Action,
                      diagnostic:Bool,correctionFS:Int?=nil,expected:LiveBusFrame?=nil,
                      generation:UUID,reservation:LiveBusReservation?=nil)throws->[LivePhaseReceipt] {
        try SD200Plan.checkedHost()
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.sharedReference(a,b),inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let lock=try reservation ?? LiveBusReservation([a,b])
        try lock.require([a,b])
        defer {withExtendedLifetime(lock) {}}
        let scan=try Chassis.scan()
        let tx=try LivePhaseIntent(scan.fleetEndpoint(a).probe,id:a,source:true,action:action,correctionFS:correctionFS)
        let rx=try LivePhaseIntent(scan.fleetEndpoint(b).probe,id:b,source:false,action:action,correctionFS:correctionFS)
        try tx.paired(with:rx)
        if action != .home {
            guard diagnostic==tx.diagnostic else {throw LivePhaseIntent.invalid}
            let step=pxieLiveStepPilot(UInt32(tx.route)) != 0
            if diagnostic && !step {
                guard expected==nil,action == .center || action == .pilot else {throw LivePhaseIntent.invalid}
            } else {
                guard step==diagnostic,let f=expected,f.hit,!f.partial,!f.cancelled,
                      f.source.settings.io.stepPilot==step,Int(f.tx.code)==tx.route,
                      f.source.settings.id==a,f.listener.settings.id==b,tx.readyUS==f.rx.readyUS,
                      tx.ordinal==f.tx.ordinal,rx.ordinal==f.rx.ordinal,
                      tx.reference==f.source.reference,rx.reference==f.listener.reference else {
                    throw LivePhaseIntent.invalid
                }
            }
        }
        let clients=[TopazClient(module:a),TopazClient(module:b)]
        let fronts=try zip(clients,[a,b]).map { client,id in
            try client.captureFront(scan.fleetEndpoint(id),binding:id.serviceID)
        }
        var receipts=[LivePhaseReceipt]()
        for (i,q) in [tx,rx].enumerated() {
            do {
                receipts.append(try clients[i].applyLivePhase(q,front:fronts[i],lease:lease))
            } catch {
                if let reason=lease.failure(error,for:q.id) {failures[q.id]=reason}
                throw error
            }
        }
        try SD200Plan.checkedHost()
        return receipts
    }
    // An unplugged or failed peer must not strand a healthy module at
    // the pilot code. Never repeat a failed hardware operation.
    static func restoreOne(_ id:FleetBinding,generation:UUID)throws->LivePhaseReceipt {
        try SD200Plan.checkedHost()
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.liveReference,on:id,inventory:Chassis.scan().fleetDevices(),generation:generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let gate=try FleetReservation([id],shared:false)
        defer {withExtendedLifetime(gate) {}}
        let card=try Chassis.scan().fleetEndpoint(id)
        let q=try LivePhaseIntent(card.probe,id:id,source:card.probe["LivePhaseRole"]==1,action:.home)
        let client=TopazClient(module:id)
        let front=try client.captureFront(card,binding:id.serviceID)
        do {return try client.applyLivePhase(q,front:front,lease:lease)}
        catch {
            if let why=lease.failure(error,for:id) {failures[id]=why}
            throw error
        }
    }
    static func cli(_ args:[String])throws->[LivePhaseReceipt] {
        guard args.count==8,
              let action=["center":LivePhaseIntent.Action.center,"pilot":.pilot,"home":.home][args[7]]
        else {throw LivePhaseIntent.invalid}
        let a=try LiveRefCLI.pin(args)
        let b=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        return try apply(a,b,action:action,diagnostic:true,generation:FleetNative.coordinator.generation)
    }
}
#endif
