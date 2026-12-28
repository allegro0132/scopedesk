import Foundation

/// Independent finite acquisitions start from a fixed setup and a verified module
/// table. Transfer is injected so the PCI simulator exercises the complete
/// page sequence, the final close and the read-only cache comparison.
struct ModuleCapture {
    struct Outcome {
        let track:FleetBuffer.Track?
        let fields:[String:Int]
    }
    typealias Transfer = (Int,UInt64?,Int)throws->([UInt64],Data)
    private let plan:FleetPlan
    private let id:FleetBinding
    private let config:StreamFrontPlan
    private let round:Int
    private let profile:TomicProfile
    private let depth:InputDepth
    private let trigger:SenseChoice?
    let request:UInt64
    let layout:FullReadLayout
    var isEdge:Bool {trigger != nil}
    var attemptedPages:Int {layout.pages(depth)}

    init(_ plan:FleetPlan,id:FleetBinding,config:StreamFrontPlan,round:Int) throws {
        try plan.validate()
        guard let spec=plan.buffer,let depth=spec.depth,let member=plan.members.first(where:{$0.id==id}),
              config.table.card=="A",config.table.registryID=="0x"+String(id.registryID,radix:16),
              config.binding==id.serviceID,let preset=config.front.preset,!preset.split,
              plan.timing == .independent else {throw FleetBuffer.Witness.invalid}
        let profile=try config.qualified()
        if spec.analog {
            guard round==1,let edge=(member.edge ?? .zero).choice(preset),
                  profile.sensePlan(key:edge.key,receiver:true) != nil,
                  InputWait.once.supports(depth,version:profile.version),
                  let tdc=profile.tdc,tdc.lowerBound>=60,tdc.upperBound<=200,tdc.lowerBound<tdc.upperBound
            else {throw InputReport.invalid}
            trigger=edge
            request=depth.prefix|UInt64(edge.key)
            layout = .regular
        } else {
            guard let key=TomicPosition.zero.localKey(preset:preset.field,version:profile.version),
                  let prefix=depth.localRequest(round:round,version:profile.version) else {throw ManualReport.invalid}
            _=try SenseReport.budget(profile,position:.zero)
            trigger=nil
            request=prefix|UInt64(key)
            layout=FullReadLayout(api:profile.api,depth:depth,key:UInt64(key))
        }
        guard layout.allows(depth) else {throw FleetBuffer.Witness.invalid}
        self.plan=plan
        self.id=id
        self.config=config
        self.round=round
        self.profile=profile
        self.depth=depth
    }

    func receive(transfer:Transfer,unmap:()throws->Void,
                 progress:(Int,Int)->Void={_,_ in}) throws -> Outcome {
        let invalid=FleetBuffer.Witness.invalid
        guard PXIeFullBytes==FullAnalogAudit.size,PXIeFullBatches==FullAnalogAudit.pages else {throw invalid}
        let (response,initial)=try transfer(isEdge ? PXIeInputBegin:PXIeManualBegin,request,PXIeFullBytes)
        let wordCount=isEdge ? depth.receiptWords:depth.localWords
        guard initial.count==PXIeFullBytes,response.count==16,wordCount>=16,wordCount<=initial.count/8,
              initial.dropFirst(wordCount*8).allSatisfy({$0==0}) else {throw invalid}
        let header=FullAnalogAudit.words(initial,0,wordCount)
        guard header.prefix(16).elementsEqual(response),header[1]==id.registryID,
              header[2]&0xffff_ffff==request&0xffff_ffff else {throw invalid}
        let track:FleetBuffer.Track?
        if isEdge && header[0]>>32==InputWait.once.tag(InputOrigin.standard.marker(depth.expiry)) {
            guard header.dropFirst(16).allSatisfy({$0==0}) else {throw invalid}
            try unmap()
            track=nil
        } else {
            let witness=FleetBuffer.Witness(id:id,planID:plan.id,front:config,receipt:header,round:round)
            var last=[UInt64]()
            let read=isEdge ? PXIeInputPage:PXIeManualPage
            track=try FleetBuffer.Track(plan:plan,witness:witness,replay:false,read:{n,size in
                guard n<=attemptedPages,size==layout.pageBytes(at:n-1) else {throw invalid}
                let (ack,bytes)=try transfer(read,UInt64(n),size)
                guard bytes.count==size,ack.count==16,FullAnalogAudit.words(bytes,0,16)==ack else {throw invalid}
                last=ack
                return bytes
            },progress:progress)
            try unmap()
            guard last.count==16,last[9]==1,last[2]==attemptedPages else {throw invalid}
            last[9]=2
            let finish=isEdge ? PXIeInputCommit:PXIeManualCommit
            guard try transfer(finish,UInt64(attemptedPages+1),0).0==last else {throw invalid}
        }
        let reads=track?.report.physicalReads ?? 0
        if let trigger {
            let r=try InputReport.decode(response,profile:profile,choice:trigger,transfers:reads)
            guard r.depth==depth,r.origin == .standard,r.expired==(track==nil),r.arm==0,
                  InputWait(marker:header[0]) == .once,
                  try transfer(PXIeInputQuery,nil,0).0==response else {throw invalid}
            return Outcome(track:track,fields:r.fields)
        }
        let r=try ManualReport.decode(response,profile:profile,transfers:reads)
        guard r.depth==depth,r.round==round,r.position == .zero,r.change==nil,
              try transfer(PXIeManualQuery,nil,0).0==response else {throw invalid}
        return Outcome(track:track,fields:r.fields)
    }
}
