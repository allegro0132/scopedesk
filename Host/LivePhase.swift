#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// A stopped, verified shared arm is the unit of admission. Never infer a
/// pair from matching port numbers or from absolute clock counter values.
struct LivePhaseIntent:Sendable {
    enum Action:Int,Sendable {
        case center=1,pilot,correct,check,home,refine
        var changesPhase:Bool {self == .correct || self == .refine}
        func follows(_ step:Int)->Bool {
            switch self {
            case .refine:return step==3
            case .check:return step==3 || step==6
            case .home:return (1...4).contains(step) || step==6
            default:return step==rawValue-1
            }
        }
    }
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
        let active=(1...4).contains(last) || last==6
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
              (0...6).contains(last),(0..<Int(UInt32.max)).contains(sequence),
              (p["LivePhaseActive"] ?? 0)==(active ? 1:0),(p["LivePhaseFailure"] ?? 0)==0,
              sequence==0 ? (last==0 && old==0):
                (last>0 && (1..<65535).contains(old) && p["LivePhaseRestored"]==1),
              active ? (p["LivePhaseRole"]==role && action.follows(last)):action == .center,
              action.changesPhase==(correctionFS != nil),(-200000...200000).contains(correctionFS ?? 0) else {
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
        if action == .refine || (last==6 && action == .check) {
            guard p["SyncPulseProtocol"]==PXIeSyncPulseVersion,p["SyncPulseSequence"]==sequence,
                  p["SyncPulseCheckpoint"]==last,p["SyncPulseIndex"]==33,p["SyncPulseRoute"]==role,
                  p["SyncPulseRestored"]==1,p["SyncPulseFailure"]==0,p["SyncPulseRetained"]==0,
                  let previousOrdinal=p["LivePhaseOrdinal"],previousOrdinal>0,previousOrdinal<n,
                  n-previousOrdinal==(action == .refine ? 4:128),source==test,
                  pxieInternalClockRoute(UInt32(role),code) != 0 else {throw Self.invalid}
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
        let q=try Self(p,id:id,source:role==1,action:action,correctionFS:action.changesPhase ? fs:nil)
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
        let k=q.action == .home ? 1:q.action == .refine ? 3:q.action.rawValue
        let prior=k==1 ? 0:q.previous
        let wire=try OscillatorReceipt.wire(card:q.role==1 ? "A":"B",step:k,requestedFS:q.fs)
        let next=try OscillatorReceipt.target(scale,current:prior,fs:q.fs)
        let pilot=try OscillatorReceipt.target(scale,current:scale.zero,fs:100000)
        if q.action == .refine && q.role==2 {
            let motion=(next-prior)*scale.stepAS
            guard motion != 0,abs(motion-q.fs*1000)<=scale.stepAS,abs(q.fs)<=16000 else {throw err}
        }
        guard hash.utf8.count==64,hash.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}),
              k==1 || (q.role==1 || k==2 ? prior==scale.zero:k==4 || q.action == .refine || prior==pilot),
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
                      detector:ClockDetector.Next?=nil,generation:UUID,reservation:LiveBusReservation?=nil)throws->[LivePhaseReceipt] {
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
                guard expected==nil else {throw LivePhaseIntent.invalid}
                if let detector {
                    try detector.check(tx,rx,scan:scan,correctionFS:correctionFS)
                } else if action != .center && action != .pilot {throw LivePhaseIntent.invalid}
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
/// An internal calibration pulse is meaningful only while both stopped
/// modules still own the same diagnostic phase checkpoint. A pulse never
/// satisfies a user trigger or replaces an ADC aperture measurement.
struct SyncPulseIntent:Sendable {
    let id:FleetBinding
    let ordinal,role,step,sequence,code,cursor:Int
    let previousArmEcho,previousTxEcho:Int?
    let paired:Bool
    var lineInput:Bool {paired && role==2}
    var routing:Int {paired ? role:0}
    let reference,readyUS,sessionUS:UInt64
    static var invalid:ScopeError {ScopeError("Internal clock check requires a stopped, disconnected, single-record phase pair")}
    init(_ p:[String:Int],id:FleetBinding,source:Bool,paired:Bool=false)throws {
        let q=try LivePhaseIntent(p,id:id,source:source,action:.home)
        let seq=q.sequence-1,last=p["SyncPulseSequence"] ?? 0,index=p["SyncPulseIndex"] ?? 0
        let previous=p["SyncPulseRoute"] ?? 0
        let selected=previous==2 ? 8:2
        guard p["SyncPulseProtocol"]==PXIeSyncPulseVersion,(0...2).contains(previous),
              last != seq || previous==(paired ? q.role:0),p["LivePhaseActive"]==1,
              ((1...2).contains(q.previousStep) || (paired && (q.previousStep==3 || q.previousStep==6 || q.previousStep==4))),
              seq>0,p["LivePhaseOrdinal"]==q.ordinal,
              p["LivePhaseReference"]==Int(q.reference),p["LiveRefSlots"]==1,q.readyUS>0,
              (paired || p["LiveRefBand"]==20),p["LiveRefTest"]==(source ? 1:0),
              p["LiveRefRecordOK"]==1,p["LiveRefSlotOK"]==1,p["LiveRefIO"]==q.route,
              pxieInternalClockRoute(UInt32(q.role),UInt32(q.route)) != 0,
              pxieLiveIOPreset(UInt32(q.route))==q.preset,q.listener>0,
              (p["SyncPulseFailure"] ?? 0)==0,(p["SyncPulseRetained"] ?? 0)==0,
              last>=0,last<=seq,(0...64).contains(index),
              last==0 ? index==0 : (index>0 && p["SyncPulseRestored"]==1 &&
                   p["SyncPulseDividerWrites"]==0xfff && p["SyncPulseDividerAcks"]==0xfff &&
                   p["SyncPulseDivider"]==125 && p["SyncPulseCleared"]==1 &&
                   p["SyncPulseCountProof"]==15 && p["SyncPulseArmProof"]==0x7f && p["SyncPulseArmBefore"]==0 &&
                   (p["SyncPulseArmActive"]==0 || p["SyncPulseArmActive"]==selected) && p["SyncPulseArmAfter"]==0),
              last != seq || p["SyncPulseOrdinal"]==q.ordinal else {throw Self.invalid}
        if q.previousStep==4 {
            guard paired,previous==q.role,p["LivePhasePrevious"]==q.previous,p["LivePhaseWrites"]==0,
                  p["LivePhaseAmount"]==200000,p["LivePhaseRestored"]==1,
                  let n=p["SyncPulseOrdinal"],n>0,n<=q.ordinal else {throw Self.invalid}
            if last==seq {
                guard (1...33).contains(index),p["SyncPulseCheckpoint"]==(index==33 ? 4:0)
                else {throw Self.invalid}
            } else {
                guard last==seq-1,index==33,q.ordinal-n==128,
                      p["SyncPulseCheckpoint"]==3 || p["SyncPulseCheckpoint"]==6 else {throw Self.invalid}
            }
        }
        self.id=id;ordinal=q.ordinal;role=q.role;step=q.previousStep;sequence=seq
        code=q.previous;reference=q.reference;sessionUS=q.sessionUS;readyUS=q.readyUS
        self.paired=paired
        let line=paired && !source
        let echo=p[line ? "SyncPulseLineEcho":"SyncPulseLocalEcho"]
        let tx=p["SyncPulseDriveEcho"]
        previousArmEcho=last==0 ? nil:echo==Int(UInt32.max) ? nil:echo
        previousTxEcho=last==0 || tx==Int(UInt32.max) ? nil:tx
        guard last==0 || (echo != nil && tx != nil &&
            (previousArmEcho==nil || previousArmEcho==0 || previousArmEcho==(line ? 8:2)) &&
            (previousTxEcho==nil || previousTxEcho==0 || previousTxEcho==0x102) &&
            ((previous==2) != line || p["SyncPulseArmActive"]==previousArmEcho))
        else {throw Self.invalid}
        cursor=last==seq ? index:0
    }
    func token(_ index:Int)throws->UInt64 {
        guard (1...(step==4 ? 33:64)).contains(index),index>cursor else {throw Self.invalid}
        let tag=paired ? (role==1 ? PXIeSyncPulseTx:PXIeSyncPulseRx):PXIeSyncPulseTag
        return UInt64(sequence)<<32 | UInt64(tag) | UInt64(index)
    }
    func matches(_ p:[String:Int],after index:Int)throws {
        let v=try Self(p,id:id,source:role==1,paired:paired)
        guard v.ordinal==ordinal,v.step==step,v.sequence==sequence,v.code==code,
              v.reference==reference,v.readyUS==readyUS,v.sessionUS==sessionUS,v.cursor==index,
              previousArmEcho==nil || previousArmEcho==v.previousArmEcho,
              previousTxEcho==nil || previousTxEcho==v.previousTxEcho
        else {throw Self.invalid}
    }
}

struct SyncPulseReading:Sendable,Encodable {
    let index,elapsedUS,masterUS,polls,checks,armEcho,txEcho,latchAfter,latchUS:Int
    let start,reference,sync,fine,stop:UInt64
    let rawCode,phase,units,width:Int
    let clipped:Bool
    let internalDelayPS:Double
    let words:[UInt64]

    init(_ v:[UInt64],intent q:SyncPulseIntent,index n:Int,bounds:ClosedRange<Int>,after:UInt64)throws {
        let bad=SyncPulseIntent.invalid,lo=bounds.lowerBound,hi=bounds.upperBound
        let token=try q.token(n)
        guard lo>=60,hi<=200,hi>lo,v.count==16,v[0]==UInt64(PXIeStampAPI),
              v[1]==q.id.registryID,v[2]==token,v[3]==q.reference,
              v[4]==UInt64(q.ordinal)|(UInt64(q.code)<<32),v[5]==UInt64(lo)|(UInt64(hi)<<32),
              v[6]>>32==hi-lo,v[14]&0xffff==0x7fff,v[15]==q.sessionUS,
              (v[14]>>24)&255==UInt64(PXIeSyncPulseVersion) else {throw bad}
        let route=Int((v[14]>>16)&255)
        armEcho=route&15
        txEcho=route&64==0 ? 0:0x102
        guard armEcho==0 || armEcho==(q.lineInput ? 8:2),q.previousArmEcho==nil || q.previousArmEcho==armEcho,
              route & ~79 == q.routing<<4,q.routing==1 || txEcho==0,
              q.routing != 1 || q.previousTxEcho==nil || txEcho==q.previousTxEcho else {throw bad}
        let seen=v[14]>>32
        polls=Int(v[13]&65535);checks=Int(v[13]>>32)
        latchAfter=Int((v[13]>>16)&15);latchUS=Int((v[13]>>20)&4095)
        guard (latchAfter==0 && latchUS==0) || (q.lineInput && [5,6,10].contains(latchAfter) &&
            (5..<1000).contains(latchUS) && (seen & (1<<latchAfter)) != 0) else {throw bad}
        elapsedUS=Int(v[7]&0xffffffff);masterUS=Int(v[7]>>32)
        guard seen & ~0x468==0,seen&0x420==0x420,(3...128).contains(polls),
              (21...2688).contains(checks),(1..<50000).contains(masterUS),elapsedUS>=masterUS,
              elapsedUS<500000 else {throw bad}
        var t=[UInt64](repeating:0,count:8)
        for w in v[8...12] {
            let tag=Int(w>>61),tick=w&((1<<61)-1)
            guard [2,3,4,5,7].contains(tag),tick>0,t[tag]==0 else {throw bad}
            t[tag]=tick
        }
        start=t[2];reference=t[3];sync=t[7];fine=t[5];stop=t[4]
        guard start>max(q.reference,after),reference>start,sync>start,
              reference-start<=3125000,sync-start<=3125000,abs(Int64(sync)-Int64(reference))<=256,
              pxieTomicReferenceOK(fine,reference,1) != 0,
              stop>=sync-start+66,stop<=sync-start+74 else {throw bad}
        index=n;rawCode=Int(fine&255);phase=Int(fine>>8&15);width=hi-lo
        clipped=rawCode<=lo || rawCode>=hi
        let whole=(Int(sync)-Int(reference))*16-phase
        units=whole*width+(min(hi,max(lo,rawCode))-lo)
        guard Int32(truncatingIfNeeded:v[6])==units else {throw bad}
        internalDelayPS=400*Double(units)/Double(width)
        words=v
    }
    func matches(_ p:[String:Int],_ q:SyncPulseIntent)->Bool {
        let fields=["Sequence":q.sequence,"Index":index,"Ordinal":q.ordinal,"Stage":9,
                    "State":10,"Seen":Int(words[14]>>32),"FinalRX":0x3c076,"Issued":q.lineInput ? 0:1,
                    "Route":q.routing,"TxEcho":txEcho,"Gates":q.paired ? 5:0,"TxProof":q.paired ? 15:0,
                    "TxOn":q.routing==1 ? 1:0,"TxOff":q.routing==1 ? 1:0,"TxClear":q.paired ? 1:0,
                    "LatchAfter":latchAfter,"LatchUS":latchUS,
                    "Control":0,"Link":0,"Bytes":40,"Tags":0xbc,"Mask":0x7fff,"Polls":polls,
                    "Ack":checks,"MasterUS":masterUS,"Elapsed":elapsedUS,"Restored":1,
                    "CountProof":15,"ArmProof":0x7f,"ArmBefore":0,"ArmActive":armEcho,"ArmAfter":0,
                    "Divider":125,"DividerWrites":0xfff,"DividerAcks":0xfff,"Cleared":1,
                    "Failure":0,"Retained":0]
        let raw=Int(fine>>12)-Int(reference)
        let lead=Int(sync)-Int(reference)
        let trail=Int(stop)-Int(reference-start)
        return fields.allSatisfy{p["SyncPulse"+$0.key]==$0.value} &&
            p["SyncPulseCoarseDelta"]==32768+raw && p["SyncPulseSyncDelta"]==32768+lead &&
            p["SyncPulseTrailDelta"]==32768+trail && p["SyncPulseCaptureStatus"]==0xc03
    }
}

struct SyncPulseReport:Sendable,Encodable {
    let id:FleetBinding
    let tableSHA256:String
    let phaseStep,phaseSequence,dacCode,role,lower,upper:Int
    let samples:[SyncPulseReading]
    let divider=125
    var tdcArm:String="Clock10Pulse"
    let samplePhaseMeasured=false
    let externalSignalMeasured=false
    static func cli(_ args:[String])throws->Self {
        guard args.count==9,["source","listener"].contains(args[7]),let count=Int(args[8]),
              (1...64).contains(count) else {throw SyncPulseIntent.invalid}
        let a=try LiveRefCLI.pin(args),b=try LiveRefCLI.pin([args[0]]+Array(args[4...6]))
        let source=args[7]=="source",id=source ? a:b
        try SD200Plan.checkedHost()
        let owner=FleetNative.coordinator
        let lease=try owner.begin(.sharedReference(a,b),inventory:Chassis.scan().fleetDevices(),generation:owner.generation)
        var failures=[FleetBinding:String]()
        defer {owner.finish(lease,failures:failures)}
        let lock=try LiveBusReservation([a,b])
        defer {withExtendedLifetime(lock) {}}
        try lock.require([a,b])
        let scan=try Chassis.scan(),left=try scan.fleetEndpoint(a).probe,right=try scan.fleetEndpoint(b).probe
        let x=try LivePhaseIntent(left,id:a,source:true,action:.home)
        let y=try LivePhaseIntent(right,id:b,source:false,action:.home)
        try x.paired(with:y)
        let tx=try SyncPulseIntent(left,id:a,source:true),rx=try SyncPulseIntent(right,id:b,source:false)
        guard x.listener==rx.ordinal,y.listener==rx.ordinal,tx.readyUS==rx.readyUS,
              tx.step==rx.step,tx.sessionUS==rx.sessionUS else {throw SyncPulseIntent.invalid}
        let q=source ? tx:rx,peer=source ? rx:tx
        let client=TopazClient(module:id)
        let front=try client.captureFront(scan.fleetEndpoint(id),binding:id.serviceID)
        do {
            let report=try client.measureSyncPulse(q,peer:peer,count:count,front:front,lease:lease)
            try SD200Plan.checkedHost()
            return report
        } catch {
            if let reason=lease.failure(error,for:id) {failures[id]=reason}
            throw error
        }
    }
}
#endif
