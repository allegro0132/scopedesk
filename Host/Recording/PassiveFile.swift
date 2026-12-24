import Foundation

/// A receiver with the normal input at calibrated zero offset. The only
/// producer enabled here is the deterministic PCI model. Hardware receipts
/// cannot be imported as this fixture type, or vice versa.
struct PassiveSource:FullCaptureSource {
    var provenance:FullRecordProvenance {FullRecordProvenance(source,[table],nil)}
    static var fileMarker:String { "SD200P01" }
    static var invalid:ScopeError {ScopeError("Passive analog capture failed verification.")}
    let source:String
    let table:CalibrationReport
    let front:AnalogReport
    let receipt:[UInt64]
    var card:String {table.card}
    var choice:SenseChoice? {
        guard let marker=receipt.first,let depth=InputDepth(marker:marker),receipt.count==depth.receiptWords else {return nil}
        guard let preset=front.preset,receipt[2]>>32==UInt64(preset.field) else {return nil}
        return SenseChoice(key:Int(receipt[2]&0xffff_ffff),preset:preset,version:table.version)
    }
    func edgePreview(_ retained:Data) -> FullEdgeReadout? { nil }
    func audit(replay:Bool) throws -> FullAnalogAudit {
        try checked(replay:replay,liveInput:false)
    }
    func checked(replay:Bool,liveInput:Bool,jointFixture:Bool=false,depth:InputDepth = .two) throws -> FullAnalogAudit {
        guard depth == .two || (liveInput && !jointFixture && table.version>=depth.minimumVersion) ||
              (jointFixture && liveInput && depth.permitsSharedInput(version:table.version)),
              receipt.count==depth.receiptWords,let origin=InputOrigin(marker:receipt[0]),
              let wait=InputWait(marker:receipt[0]),!wait.canWait,
              wait.supports(depth,version:table.version),wait.holdoff == .off || (liveInput && (!jointFixture || table.version>=178)),
              wait.number==0 || (liveInput && !jointFixture),
              wait.deadline == .standard || (liveInput && (!jointFixture || wait.deadline.sharedAvailable(table.version))),
              origin == .standard || (liveInput && (!jointFixture || table.version>=165)),
              (!jointFixture || (liveInput && table.version>=143)),source==(liveInput && !jointFixture ? "directDMA":"fixture"),let choice,liveInput || choice.held == .zero,card=="A" || card=="B",table.version>=112,
              let base=TomicProfile(table,card:card,registryID:table.registryID,
                        use:replay ? .fastArchive(fixture:!liveInput || jointFixture):.live),
              let profile=base.qualified(front.preset),
              let tdc=profile.tdc,tdc.lowerBound>=60,tdc.upperBound<=200,
              tdc.lowerBound<tdc.upperBound,
              let trigger=profile.sensePlan(key:choice.key,archive:replay,receiver:true),
              front.test == .front,profile.range(choice.input)==choice.rangeMV,liveInput || !profile.split,front.verified(against:profile)
        else {throw Self.invalid}
        let v=receipt
        func lo(_ i:Int)->Int { Int(v[i]&0xffff_ffff) }
        func hi(_ i:Int)->Int { Int(v[i]>>32) }
        func lane(_ i:Int)->Int {Int(v[3]>>(16*i)&65535)}
        guard lo(0)==profile.api,hi(0)==wait.tag(origin.marker(depth.success)),v[1]>0,
              table.registryID=="0x"+String(v[1],radix:16),
              lane(2)==trigger.lowDAC,lane(3)==trigger.highDAC,
              lane(choice.input)==trigger.offsetDAC,lo(5)==0x7fff,hi(5)==choice.statusProof(version:profile.version)
        else {throw Self.invalid}

        let (n,delay,centers)=try SenseReport.budget(profile,position:choice.held)
        guard centers==[lane(0),lane(1)] else {throw Self.invalid}
        let arm=lo(6),done=hi(6),seen=hi(9)
        guard let polls=wait.deadline.polls(hi(8)) else {throw Self.invalid}
        guard lo(4)==2*n+8+2*choice.held.loadCount,hi(4)==delay,lo(7)==n,hi(7)>=delay+done,
              hi(7)<=PXIeStreamDeadlineUS+200000,lo(8)==choice.armEvidence(commands:n),(1...81).contains(polls),
              arm<PXIeInputDefaultUS,done>0,done<wait.deadline.us,done>=arm+wait.deadline.period*(polls-1),
              [3,5,6,10].contains(lo(9)),seen & ~0x468==0,
              seen & (1<<lo(9)) != 0,seen&0x400 != 0,seen.nonzeroBitCount<=polls,
              lo(10)==10,hi(10)==1,lo(11)==depth.rawValue,hi(11)==depth.rawValue,
              (polls...PXIeStreamMaxReads).contains(lo(12)),(lo(4)...PXIeStreamMaxWrites).contains(hi(12)),
              liveInput || (lo(12)>=184+2*n+polls && hi(12)==60+lo(4)+polls*2),
              (liveInput ? wait.acceptsInitialRX(lo(13),version:profile.version):lo(13)==2), [2,0x3c076].contains(hi(13)),TomicInputRoute.valid(lo(14),hi(14),version:profile.version),
              lo(15)==0x10df,hi(15)==0x11df else {throw Self.invalid}

        var trace=Array(v.dropFirst(48))
        var previous:UInt64=0,initial:UInt64=0
        if wait.repeated {
            // The 5*N physical event words stay intact. Only one padding
            // word is used for the service's evidence of the previous set.
            let padding=depth.eventCapacity-1
            guard liveInput,!jointFixture,depth.canRepeatCompleted(table.version),
                  trace.count==padding+6 else {throw Self.invalid}
            previous=trace[padding]&((1<<61)-1)
            let code=trace[padding]>>61
            guard previous>PXIeCrossPreTicks,code==0 || code==depth.retainedCode else {throw Self.invalid}
            initial=code==0 ? 0:UInt64(depth.rawValue)
            trace[padding]=0
        }
        let load=choice.statusLoad(version:profile.version)
        let timing=try DMAEvents(card:card,id:table.registryID,link:Array(v[16..<32]),
                     details:Array(v[32..<48]),trace:trace,previousReference:previous,
                     analog:true,loadMask:load,depth:depth,origin:origin,holdoff:wait.holdoff,inputSeries:wait.series,inputDeadline:wait.deadline,
                     liveHandoff:liveInput && !jointFixture && profile.version>=305 && wait.number<=1 && lo(13)==0x3c076)
        let window=timing.hostWindowUS
        guard timing.verified,timing.deferred==true,timing.statusAtCompletion==(0xc03^load),
              timing.observedBytes==40*depth.rawValue,timing.changedWords==5*depth.rawValue,timing.tagMask==0xbc,
              timing.segments.count==depth.rawValue,window.count==2,window[1]>window[0],
              window[1]-window[0]>=UInt64(done+500),window[1]-window[0]<=UInt64(hi(7))
        else {throw Self.invalid}
        var records=[FullAnalogRecord]()
        for segment in timing.segments {
            let next=try FullAnalogRecord(segment,after:records.last?.reference,tdc:tdc,depth:depth,origin:origin,deadline:wait.deadline)
            records.append(next)
        }
        guard let first=records.first,let last=records.last,
              last.reference-first.start+UInt64(origin.trail)<=UInt64(done)*(depth == .sixteen || wait.deadline != .standard ? 157:200)+512
        else {throw Self.invalid}
        return try FullAnalogAudit(centered:v[1],card:card,api:profile.api,
                                   choice:choice,wait:wait,records:records,previous:previous,initial:initial)
    }
}

typealias PassiveFile=FullCaptureFile<PassiveSource>
