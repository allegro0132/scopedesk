import Foundation

/// Hardware multi-record Live. The FPGA rearms its own trigger and fills
/// the next onboard slot while closed records leave by DMA. Every record
/// that reaches the host has its own receipt, and a gap in the trigger
/// numbers must be explained exactly by the count of overwritten records.
/// The buffer policy only decides what happens once every slot is used.
enum RecordRing {
    static var invalid:ScopeError {ScopeError("Multi-record receipt, timing or counter mismatch")}

    /// The same limits as the driver's plan. Anything else keeps the
    /// original path, which arms once per record or pair.
    static func passive(_ s:LiveRefSettings)->Bool {
        s.batch && s.hold && !s.diagnostic && !s.traverse && !s.incompleteTest &&
            (s.grouped || (!s.dual && s.holdoff == .off && s.io.bus==nil)) &&
            s.quarter>0 && s.io.clockInput==nil &&
            s.io.dcSlot==nil && !s.io.drives && !s.io.clockPilot && !s.io.stepPilot &&
            (s.io.oneChannel != nil ? s.io.divider==1 && s.io.key != .max:(s.io.bandwidth==20 || s.loadMask != 0 || s.io.bus != nil || s.compactGroup))
    }
    static func supports(_ s:LiveRefSettings)->Bool {
        !s.grouped && passive(s) && PXIeRecordRingCapacity(UInt32(clamping:s.points)) != 0 && s.choice != nil
    }

    /// A manually prepared front can advertise the four-core ring while
    /// ordinary short captures still require the compact Live receiver.
    /// Choose that receiver before the first arm only, never after a failure
    /// or in the middle of draining a record list.
    static func usesPreparedReceiver(_ s:LiveRefSettings,on row:FleetDevice)->Bool {
        guard s.io.oneChannel==nil,!s.paged,LiveRefSettings.sizes.contains(s.points),
              supports(s),row.id==s.id,row.state == .ready,row.referenceLocked,
              row.liveRefAvailable,!row.passiveTrigger,!row.recordRing,
              row.front==s.io.frontPreset,row.front != nil else {return false}
        return s.io.divider==1 || row.passiveRate
    }

    /// Onboard memory that the driver divides into record slots.
    enum Memory:Int,CaseIterable,Sendable {
        /// Driver build 407. It does not publish the size.
        case mib512=512
        /// Both banks of the card.
        case mib2048=2048
        /// Nil if this card or driver has a size that is not known here.
        init?(_ p:[String:Int]) {
            guard let size=p["MultiRecordMemoryMiB"] else {self = .mib512;return}
            guard size==Self.mib2048.rawValue,p["Bank0MiB"]==1024,p["Bank1MiB"]==1024 else {return nil}
            self = .mib2048
        }
        /// Records that it holds, each with its own slot.
        func slots(_ points:Int)->Int {
            UInt32(exactly:points).map {Int(PXIeRecordRingSlotsOf($0,UInt32(rawValue)))} ?? 0
        }
        /// Records of one circular ARM.
        var run:Int {Int(PXIeRecordRingRunOf(UInt32(rawValue)))}
    }

    /// What happens when the record buffer is full.
    enum Policy:UInt32,CaseIterable,Codable,Sendable {
        /// Keep acquiring. The oldest record is overwritten.
        case circular=0
        /// Stop by itself. No record is ever overwritten.
        case fill=1
    }

    /// The policy, and for `fill` an optional record count below the number
    /// of slots. A single shot is a buffer that is full after one record.
    struct Buffer:Equatable,Sendable {
        let policy:Policy
        var limit=0
        var memory=Memory.mib2048
        static let circular=Buffer(policy:.circular)
        static let full=Buffer(policy:.fill)
        static let single=Buffer(policy:.fill,limit:1)

        /// Records requested per ARM, by the same rule as in the driver.
        func total(_ points:Int)->Int? {
            guard let points=UInt32(exactly:points),let limit=UInt32(exactly:limit) else {return nil}
            let n=PXIeRecordRingTotalOf(points,UInt32(memory.rawValue),policy.rawValue,limit)
            return n==0 ? nil:Int(n)
        }
        /// Records that stay available after the acquisition.
        func capacity(_ points:Int)->Int {
            let slots=memory.slots(points)
            return policy == .fill && limit>0 ? min(limit,slots):slots
        }
        /// The same request again after a fault, without what already arrived.
        func remaining(_ received:Int,points:Int)->Buffer? {
            guard policy == .fill else {return self}
            let left=capacity(points)-received
            return left>0 ? Buffer(policy:.fill,limit:left,memory:memory):nil
        }
    }

    /// Facts about one received record that a single-record arm does not have.
    struct Event:Equatable,Codable,Sendable {
        let number,missed:Int
        let run,record:Int
        let armedUS,observedUS,readUS,publishedUS:UInt64
        let dmaUS,transfers,backlog:Int
        var latencyUS:UInt64 {publishedUS-observedUS}
    }

    /// Display only. Never used to decide when a record is complete.
    enum Progress:Equatable,Sendable,Codable {
        case filling(Double),waiting,recording(Double),reading(Double),checking(Double)
    }

    /// Totals of a session. Every hardware trigger is in one of the groups.
    struct Counters:Equatable,Codable,Sendable {
        var triggers=0,received=0,overwritten=0,discarded=0
        var armedUS:UInt64=0,gapUS:UInt64=0
        var arms=0,backlog=0,restarts=0
        var progress:Progress?
        /// Share of the time in which the FPGA could accept a trigger.
        var armedRatio:Double? {
            let total=armedUS+gapUS
            return armedUS>0 ? Double(armedUS)/Double(total):nil
        }
        fileprivate func adding(_ s:PXIeRecordRingStatus)->Counters? {
            guard let a=Int(exactly:s.triggers),let b=Int(exactly:s.published),let c=Int(exactly:s.overwritten),
                  let d=Int(exactly:s.discarded),a<Int(UInt32.max)*2,b<=a,c<=a,d<=a else {return nil}
            var next=self
            next.triggers+=a;next.received+=b;next.overwritten+=c;next.discarded+=d
            next.armedUS+=s.armedUS;next.gapUS+=s.gapUS
            next.arms+=Int(s.runs);next.backlog=Int(s.backlog)
            return next
        }
        fileprivate func adding(_ s:Summary)->Counters {
            var next=self
            next.triggers+=s.triggers;next.received+=s.published;next.overwritten+=s.overwritten
            next.discarded+=s.discarded;next.armedUS+=s.armedUS;next.gapUS+=s.gapUS
            next.arms+=s.arms;next.backlog=0
            return next
        }
    }

    struct Summary:Equatable,Sendable {
        enum End:Int,Sendable {case none,cancelled,abandoned,exhausted,failed,full}
        let fault,step,at,value,arms:Int
        let end:End
        let triggers,published,overwritten,discarded:Int
        let armedUS,gapUS,lastReference:UInt64
        // The driver only answers after a verified return to idle. The
        // second flag says whether this ordinal is now used.
        let committed:Bool
        var stoppedBeforeArm:Bool {end == .cancelled && arms==0}
        let transfers,witnesses,maximumDMAUS,maximumBacklog:Int
        var code:String {String(format:"R%d.%d @%05X %08X",fault,step,at,value)}

        init(_ v:[UInt64],registry:UInt64,ticket:UInt64) throws {
            func lo(_ i:Int)->Int {Int(v[i]&0xffffffff)}
            func hi(_ i:Int)->Int {Int(v[i]>>32)}
            guard v.count==PXIeRecordRingWords,lo(0)==PXIeRecordRingSignature,hi(0)==PXIeRecordRingProtocol,
                  v[1]==registry,v[2]==ticket,let end=End(rawValue:lo(5)),end != .none,
                  (6...9).allSatisfy({v[$0]<1<<40}),v[12]<1<<61,hi(13)&1==1,hi(13)<4 else {throw RecordRing.invalid}
            fault=lo(3);step=hi(3);at=lo(4);value=hi(4)
            self.end=end;arms=hi(5)
            triggers=Int(v[6]);published=Int(v[7]);overwritten=Int(v[8]);discarded=Int(v[9])
            armedUS=v[10];gapUS=v[11];lastReference=v[12]
            committed=hi(13)&2 != 0
            transfers=lo(14);witnesses=hi(14);maximumDMAUS=lo(15);maximumBacklog=hi(15)
            // A failed run may stop between two counters. A normal one may not.
            guard (end == .failed)==(fault != 0) else {throw RecordRing.invalid}
            if stoppedBeforeArm {
                // Before decode was enabled the previous STOP survives.
                // Cancelling during front setup seals a fresh neutral STOP.
                guard lo(13)==PXIeRecordRingIdleProof,v[3]==0,v[4]==0,
                      (6...11).allSatisfy({v[$0]==0}),v[14]==0,v[15]==0 else {throw RecordRing.invalid}
            } else if end != .failed {
                guard committed,arms>0,triggers==published+overwritten+discarded else {throw RecordRing.invalid}
            }
        }
        /// The registry must show the same closed request after the call.
        func verified(_ p:[String:Int],ordinal:Int,buffer:Buffer = .circular)->Bool {
            if stoppedBeforeArm {
                guard p["MultiRecordArms"]==0,p["MultiRecordEnd"]==end.rawValue,
                      p["MultiRecordProof"]==PXIeRecordRingIdleProof else {return false}
                if !committed {
                    guard (p["LiveRefOrdinal"] ?? 0)==ordinal-1,
                          (p["LiveRefVerifiedThrough"] ?? 0)==ordinal-1,
                          (p["LiveRefReference"] ?? 0)==Int(lastReference) else {return false}
                }
            }
            return p["MultiRecordInFlight"]==0 && p["MultiRecordOrdinal"]==ordinal && p["MultiRecordRestored"]==1 &&
                p["MultiRecordFault"]==fault && (p["MultiRecordPolicy"] ?? 0)==Int(buffer.policy.rawValue) &&
                p["MultiRecordPublished"]==published && p["MultiRecordTriggers"]==triggers &&
                p["MultiRecordCommitted"]==(committed ? 1:0) && p["LiveRefInFlight"]==0 && (p["LiveRefRetained"] ?? 0)==0 &&
                p["PCICommand"]==0 && (!committed || (p["LiveRefOrdinal"]==ordinal && p["LiveRefVerifiedThrough"]==ordinal &&
                    p["LiveRefReady"]==1 && p["LiveRefRestored"]==1 && p["LiveRefReference"]==Int(lastReference)))
        }
    }

    /// Limits software restarts after a stopped, fully restored request.
    /// Without any record in between, give up after the second attempt.
    struct Restarts {
        private var recent=[TimeInterval](),empty=0
        mutating func permits(received:Int,at now:TimeInterval)->Bool {
            recent.removeAll {now-$0>60}
            recent.append(now)
            empty=received==0 ? empty+1:0
            return empty<2 && recent.count<=3
        }
    }

    enum Update {
        case records([LiveRefFrame],Counters)
        // The original path, one software arm per event or pair.
        case frame(LiveRefFrame)
        case softwareRearm(String)
    }

    /// Checks one request. It recomputes the slot plan from the timestamps
    /// and the locked settings instead of trusting the driver's geometry.
    struct Decoder {
        let live:LiveRefDecoder
        private let quad:QuadCalibration?
        private let reference:Bool
        let ordinal:Int
        let ticket:UInt64
        let buffer:Buffer
        let capacity,slots,span,total:Int
        let base:Counters
        private let prior:UInt64
        private var priorTrailTicks:UInt64=0
        private(set) var sequence=0,packets=0
        private var assembling:Assembly?
        private(set) var lastReference:UInt64
        private var overwritten=0,run = -1,opened=false,publishedUS:UInt64=0

        init(_ decoder:LiveRefDecoder,ordinal:Int,prior:UInt64,buffer:Buffer = .circular,base:Counters=Counters(),reference:Bool=false) throws {
            let points=UInt32(clamping:decoder.settings.points)
            let s=decoder.settings
            guard RecordRing.supports(s) || (s.grouped && s.choice != nil &&
                    buffer==Buffer(policy:.fill,limit:s.armRecords)),ordinal>0,prior<1<<61,
                  let total=buffer.total(decoder.settings.points) else {throw RecordRing.invalid}
            guard !reference || (QuadReference.accepts(s) && buffer==QuadReference.buffer && base==Counters())
            else {throw RecordRing.invalid}
            live=decoder
            self.reference=reference
            quad=reference || decoder.settings.loadMask != 0 ? nil:QuadCalibrationCache.shared.snapshot(decoder,ordinal:ordinal)
            self.ordinal=ordinal
            self.prior=prior
            self.base=base
            self.buffer=buffer
            self.total=total
            ticket=try decoder.settings.request(ordinal,multiRecord:true)
            capacity=Int(PXIeRecordRingCapacity(points))
            span=Int(PXIeRecordRingSpan(points))
            slots=buffer.memory.slots(decoder.settings.points)
            lastReference=prior
        }

        mutating func open(_ h:PXIeRecordRingHeader) throws {
            let s=live.settings,io=s.io
            guard !opened,h.signature==PXIeRecordRingSignature,h.version==PXIeRecordRingProtocol,
                  h.registry==s.id.registryID,h.ticket==ticket,h.points==s.points,h.capacity==capacity,
                  !s.grouped || (h.group.version==PXIeRecordGroupProtocol && Int(h.group.ordinal)==ordinal &&
                    h.group.role==(io.bus?.rawValue ?? 0) && h.group.io==io.key && UInt64(h.group.holdoffTicks)==s.comparatorTicks),
                  h.converterKey==(io.oneChannel==nil ? 0:io.key),
                  h.referenceTag==(reference ? UInt32(PXIeQuadReferenceTag):UInt32(s.loadMask)),
                  h.boardSlots==slots,h.boardSpan==span,h.divider==io.divider,
                  h.depthProtocol==(s.paged ? UInt32(PXIeRecordRingDepthProtocol):0),
                  UInt64(h.leadHigh)<<32 | UInt64(h.leadTicks)==UInt64(s.leadTicks),
                  UInt64(h.trailHigh)<<32 | UInt64(h.trailTicks)==UInt64(s.trailTicks),h.eventWords==(reference || io.coarse ? 4:5),
                  h.lowDAC==live.lowDAC,h.highDAC==live.highDAC,h.offsetDAC.0==live.scales[0].offsetDAC,
                  h.offsetDAC.1==live.scales[1].offsetDAC,h.minCode==live.tdc.lowerBound,h.maxCode==live.tdc.upperBound,
                  h.priorReference==prior,h.policy==buffer.policy.rawValue,
                  (prior>0 || h.priorTrailTicks==0),h.priorTrailTicks<=UInt64(1<<25)*2500,
                  // Build 407 always circulates and reports no total.
                  buffer.memory == .mib512 ? (h.total==0 && buffer.policy == .circular):h.total==total
            else {throw RecordRing.invalid}
            priorTrailTicks=h.priorTrailTicks
            opened=true
        }

        private func parts(_ begin:Int,_ size:Int,_ written:Int)->Int? {
            guard begin>=0,size>0,size<span,begin%128==0,size%128==0,begin+size<=written,written-begin<=span else {return nil}
            let at=begin%span,head=span-at
            if size<=head {return 1}
            // Both physical reads must stay inside the retained interval.
            guard begin>=size-head,written-begin+(size-head)<=span,written-begin-head>=size else {return nil}
            return 2
        }

        /// Reads the next unacknowledged receipt and copies its samples.
        mutating func next(_ ring:UnsafeRawPointer) throws -> LiveRefFrame? {
            let bad=RecordRing.invalid,s=live.settings,slot=UInt32(packets%capacity)
            let place=PXIeRecordRingReceiptAt(ring,slot)!
            let x=place.pointee
            let words=[x.event.0,x.event.1,x.event.2,x.event.3,x.event.4]
            let mask:UInt64=1<<61-1,d=UInt64(s.io.divider)
            guard opened,x.commit==packets+1,x.sequence==sequence,x.overwritten<1<<40,
                  x.trigger==UInt64(sequence)+x.overwritten,x.flags & ~UInt32(7)==0,
                  let lost=Int(exactly:x.overwritten),lost>=overwritten,x.record<total,
                  buffer.policy == .circular || (lost==0 && x.run==0),
                  x.trigger==UInt64(x.run)*UInt64(total)+UInt64(x.record),
                  Int(x.run)>=run,x.slot==x.record%UInt32(slots),x.backlog<UInt32(total)-x.record,
                  (x.flags&UInt32(PXIeRecordRingFirst) != 0)==(Int(x.run) != run),
                  words[0]>>61==2,words[1]>>61==3,words[2]>>61==7,words[4]>>61==4,
                  (reference || s.io.coarse) ? words[3]==0:words[3]>>61==5,
                  publishedUS<=x.publishedUS,x.armedUS<=x.observedUS,x.observedUS<=x.readUS,x.readUS<=x.publishedUS
            else {throw bad}
            let start=words[0]&mask,ref=words[1]&mask,stop=words[4]&mask
            // The first record can follow a different rate, depth,
            // trigger position or an interrupted post-trigger interval.
            let minimum=sequence==0 && x.trigger==0 ? priorTrailTicks:UInt64(s.trailTicks)
            guard start>0,ref==words[2]&mask,ref>start,ref-start<1<<49,ref-start>=UInt64(s.leadTicks),
                  lastReference==0 || (start>lastReference && start-lastReference>=minimum),
                  sequence==0 || !s.grouped || ref-lastReference>=s.comparatorTicks else {throw bad}
            let timing:AnalogTiming
            if reference || s.io.coarse {
                // A record can wait for its trigger much longer than one
                // bounded software arm. The counter itself has 61 bits.
                guard let t=AnalogTiming(digitalStart:start,reference:ref,divisor:s.io.divider,limit:1<<49) else {throw bad}
                timing=t
            } else {
                guard ref-start<1<<49,
                      let t=AnalogTiming(start:start,reference:ref,fine:words[3]&mask,bounds:live.tdc,
                                         divisor:s.io.divider,triggered:true) else {throw bad}
                timing=t
            }
            // The hardware counts written 64-byte blocks in 32 bits.
            let expected=(ref-start+UInt64(s.trailTicks))/d
            let late=stop<=UInt64(UInt32.max) ? UInt64(UInt32(truncatingIfNeeded:stop) &- UInt32(truncatingIfNeeded:expected)):
                (stop>=expected ? stop-expected:.max)
            guard late<=8 else {throw bad}
            let written=Int(expected+late)*64
            let source=PXIeRecordRingDataAt(ring,UInt32(s.points),slot)!
            let bytes:Data,transfers:Int,busyUS:Int
            var zero:Double?
            if s.paged {
                guard x.written==UInt64(written) else {throw bad}
                if x.page==0 {
                    // Only an explicitly counted overwrite may supersede a
                    // partial record. Drop its storage before allocating again.
                    if let old=assembling {
                        guard buffer.policy == .circular,x.trigger>old.trigger else {throw bad}
                    }
                    assembling=nil
                    assembling=try Assembly(x,Slot(s,timing,written:written),words)
                }
                guard let build=assembling else {throw bad}
                let complete=try build.append(x,words,source:source)
                guard place.pointee.commit==UInt32(packets+1) else {throw bad}
                packets+=1
                publishedUS=x.publishedUS
                guard complete else {return nil}
                zero=build.plan.trigger
                bytes=build.data
                transfers=build.next
                busyUS=build.busy
                assembling=nil
            } else {
                guard x.bytes==s.points*4,x.page==0,x.pages==0,x.seek==0,x.overlap==0,x.written==0,
                      timing.referenceGroup>=s.visibleBefore/2,
                      s.io.oneChannel==nil || PXIeRecordRingCodes(source,x.bytes) != 0 else {throw bad}
                let first=timing.referenceGroup-s.visibleBefore/2,begin=first/16*128,size=s.transferGroups*8
                guard let reads=parts(begin,size,written),x.skipGroups==first%16,
                      (x.flags&UInt32(PXIeRecordRingWrapped) != 0)==(reads==2) else {throw bad}
                var count=reads
                if x.flags&UInt32(PXIeRecordRingWitnessed) != 0 {
                    let offset=s.points==4096 ? 128:s.witnessGroups*8
                    guard let extra=parts(begin+offset,Int(PXIeWaveBytes),written) else {throw bad}
                    count+=extra
                } else if Int(x.run) != run || sequence%Int(PXIeRecordRingWitness)==0 {throw bad}
                guard x.transfers==count else {throw bad}
                var busy:UInt64=0
                for (i,dma) in [x.dma.0,x.dma.1].enumerated() {
                    if i>=reads {guard dma.issuedUS==0,dma.doneUS==0,dma.bytes==0 else {throw bad};continue}
                    guard dma.index==i,dma.bytes==size,dma.issuedUS>=x.armedUS,dma.doneUS>=dma.issuedUS,
                          dma.doneUS<=x.readUS else {throw bad}
                    busy+=dma.doneUS-dma.issuedUS
                }
                guard UInt64(x.dmaUS)==busy else {throw bad}
                transfers=count
                busyUS=Int(x.dmaUS)
                bytes=Data(bytes:source,count:s.points*4)
                guard place.pointee.commit==UInt32(packets+1) else {throw bad}
                packets+=1
            }
            var header=[UInt64](repeating:0,count:Int(PXIeLiveRefWords))
            header[0]=UInt64(PXIeRecordRingSignature)|UInt64(PXIeRecordRingProtocol)<<32
            header[1]=s.id.registryID
            header[2]=ticket
            header[3]=UInt64(s.points/2)|UInt64(transfers)<<32
            if s.io.oneChannel != nil {
                header[21]=UInt64(s.io.key)
                header[23]=reference ? UInt64(PXIeQuadReferenceTag):0
            }
            if s.paged || s.grouped || s.io.oneChannel != nil {header[22]=UInt64(written)}
            header[14]=lastReference
            header[15]=ref
            for i in 0..<5 {header[16+i]=words[i]}
            let event=Event(number:base.triggers+Int(x.trigger)+1,missed:lost-overwritten,run:Int(x.run),record:Int(x.record),
                            armedUS:x.armedUS,observedUS:x.observedUS,readUS:x.readUS,publishedUS:x.publishedUS,
                            dmaUS:busyUS,transfers:transfers,backlog:Int(x.backlog))
            sequence+=1
            overwritten=lost
            run=Int(x.run)
            lastReference=ref
            publishedUS=x.publishedUS
            var frame=LiveRefFrame(settings:s,ordinal:ordinal,scales:live.scales,activeMV:live.activeMV,rearmMV:live.rearmMV,
                                   timing:timing,header:header,bytes:bytes)
            frame.tableSHA256=live.tableSHA256
            frame.event=event
            frame.quad=quad
            frame.slotZero=zero.map {$0*Double(s.density)}
            if zero != nil {frame.slotIdentity=UUID()}
            return frame
        }

        func status(_ s:PXIeRecordRingStatus,progress:UInt64)->Counters? {
            // The host can be behind the driver, never ahead of it.
            guard s.published>=UInt64(sequence),var result=base.adding(s) else {return nil}
            if live.settings.paged {
                let seconds=Double(progress>>32)*1e-6
                if let build=assembling {result.progress = .reading(Double(build.covered)/Double(span))}
                else {
                    switch UInt32(truncatingIfNeeded:progress) {
                    case 3:result.progress = .filling(seconds)
                    case 6:result.progress = .recording(seconds)
                    default:result.progress = .waiting
                    }
                }
            }
            return result
        }
        func finish(_ reply:[UInt64],stopRequested:Bool=false) throws -> (Summary,Counters) {
            let end=try Summary(reply,registry:live.settings.id.registryID,ticket:ticket)
            if end.stoppedBeforeArm {
                guard stopRequested,opened,packets==0,end.lastReference==prior else {throw RecordRing.invalid}
            }
            guard end.published==sequence,end.overwritten>=overwritten,
                  assembling==nil || (end.end != .full && (end.end == .failed || end.overwritten>overwritten || end.discarded>0)),end.triggers>=sequence+overwritten,
                  end.lastReference>=lastReference,
                  // Only a buffer that holds every requested record is full,
                  // and nothing in it was replaced by a later trigger.
                  buffer.policy == .fill ? (end.overwritten==0 && end.arms<=1 && end.triggers<=total):end.end != .full,
                  end.end != .full || (sequence==total && end.discarded==0) else {throw RecordRing.invalid}
            return (end,base.adding(end))
        }
    }

    /// Runs beside the blocking driver call. The driver releases a CPU slot
    /// only after the consumed count, and stops if the heartbeat ends.
    /// `receive` gets every record that the driver delivers, also those that
    /// follow a stop. Its first false requests STOP. Keep reading until
    /// the card has delivered the closed records that survived in DRAM.
    static func drain(_ decoder:Decoder,ring:UnsafeRawPointer,control:UnsafeMutablePointer<PXIeLiveRefControl>,
                      poll:((UnsafePointer<PXIeRecordRingHeader>,UnsafeMutablePointer<PXIeLiveRefControl>) throws->Void)?=nil,
                      call:@escaping ()throws->[UInt64],
                      receive:([LiveRefFrame],Counters)throws->Bool) throws -> (summary:Summary,counters:Counters,again:Bool) {
        var decoder=decoder
        let header=ring.assumingMemoryBound(to:PXIeRecordRingHeader.self)
        guard let host=PXIeRecordRingControlAt(control),PXIeRecordRingConsumed(host)==0,
              PXIeRecordRingPhase(header)==PXIeRecordRingIdle.rawValue else {throw invalid}
        var opened=false,again=true,quiet=0,counters=decoder.base
        var shown=ProcessInfo.processInfo.systemUptime
        PXIeRecordRingChoose(host,decoder.buffer.policy.rawValue,UInt32(decoder.buffer.limit))
        PXIeRecordRingOnStop(host,UInt32(PXIeRecordRingKeepClosed))
        PXIeRecordRingBeat(host)
        let job=LiveRefCall(call)
        do {
            while true {
                // At 4,096 points the CPU ring holds 256 records. Two
                // milliseconds stay far below the time to fill any ring.
                let joined=job.joined(waitUS:quiet<16 ? 350:2000)
                PXIeRecordRingBeat(host)
                if !opened,PXIeRecordRingPhase(header) != PXIeRecordRingIdle.rawValue {
                    try decoder.open(header.pointee)
                    opened=true
                }
                if opened {try poll?(header,control)}
                var fresh=[LiveRefFrame]()
                let ready=opened ? Int(PXIeRecordRingProduced(header)):0
                guard ready>=decoder.packets,ready-decoder.packets<=decoder.capacity else {throw invalid}
                quiet=ready==decoder.packets ? min(quiet+1,16):0
                while decoder.packets<ready {
                    if let frame=try decoder.next(ring) {fresh.append(frame)}
                    PXIeRecordRingAcknowledge(host,UInt32(decoder.packets))
                }
                let now=ProcessInfo.processInfo.systemUptime
                if !fresh.isEmpty || (again && now-shown>=0.1) {
                    var status=PXIeRecordRingStatus()
                    if PXIeRecordRingSnapshot(header,&status) != 0,opened,let next=decoder.status(status,progress:PXIeRecordRingProgress(header)) {counters=next}
                    shown=now
                    if try !receive(fresh,counters),again {
                        again=false
                        PXIeLiveRefCancel(control)
                    }
                }
                if joined,Int(PXIeRecordRingProduced(header))==decoder.packets {break}
            }
            let words=try job.finish()
            if let one=decoder.live.settings.io.oneChannel,OneChannel.isRefusal(words) {
                guard !opened,decoder.packets==0,PXIeRecordRingConsumed(host)==0,
                      PXIeRecordRingPhase(header)==PXIeRecordRingIdle.rawValue,
                      PXIeRecordRingProduced(header)==0 else {throw invalid}
                _=try one.refusal(words,id:decoder.live.settings.id,key:decoder.live.settings.io.key)
                throw OneChannel.Unarmed(words:words)
            }
            let (summary,final)=try decoder.finish(words,stopRequested:PXIeLiveRefCancelled(control) != 0)
            if try !receive([],final) {again=false}
            return (summary,final,again && summary.end != .cancelled && summary.end != .full)
        } catch {
            // Never release a slot after a rejected receipt. Wait for the
            // driver to stop the card before the mappings can go away.
            PXIeRecordRingOnStop(host,UInt32(PXIeRecordRingAbort))
            PXIeLiveRefCancel(control)
            _=try? job.finish()
            throw error
        }
    }
}

/// The blocking scalar method owns the front end. A second host thread
/// drains immutable copies. Always join the method before unmapping.
final class LiveRefCall:@unchecked Sendable {
    private let done=DispatchGroup()
    private var result:Result<[UInt64],Error>?
    init(_ call:@escaping ()throws->[UInt64]) {
        done.enter()
        let thread=Thread { [self] in
            result=Result {try call()}
            done.leave()
        }
        thread.name="ScopeDesk.Live.trigger"
        thread.qualityOfService = .userInitiated
        thread.start()
    }
    func joined(waitUS:Int=0)->Bool {
        done.wait(timeout:.now()+(.microseconds(waitUS))) == .success
    }
    func finish()throws->[UInt64] {
        done.wait()
        guard let result else {throw LiveRefFrame.invalid}
        return try result.get()
    }
}
