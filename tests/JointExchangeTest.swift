import Foundation

@main struct JointExchangeTest {
    enum Fault:CaseIterable {
        case none, stale, swapped, earlyA, earlyB, premature, cancelA, missingB, changed,
             wrongStart, badClock, badBoot, invalidTrace, overlap, abortBeforeA, abortAtB, failA, failB, inactive, wrongHold, earlyFinish, badPreview,
             wrongPreview, noPark, cancelTail, changedFinal, changedEpoch, sourceDuringSetup
    }

    enum Peer { case sender,listener }
    enum CountError:CaseIterable { case stale, changed, mismatch, extra, preview, echo, grantA, grantB }
    static func run(_ fault:Fault,slots:UInt64?=nil,broken:CountError?=nil,origin:Int=0,noticeFault:Int=0,holdoff:Int=0,inputCount:Int=2,slow:Peer?=nil,deadline:Int=0,delayed:Bool=false) {
        let spacing=slots==nil ? 4:6
        let target=UInt64(inputCount)
        let words=inputCount==16 ? 248:inputCount==8 ? 192:inputCount==4 ? 160:144
        let base=inputCount==16 ? 0x5160b480:inputCount==8 ? 0x5160b470:inputCount==4 ? 0x5160b410:0x5160f108
        let maxHold=deadline>0 ? (inputCount==16 ? 1+deadline:inputCount==8 ? 2+deadline:4):
            (inputCount==16 ? 0:inputCount==8 ? 2:inputCount==4 ? 3:4)
        let explicit=inputCount != 2 || origin != 0 || holdoff != 0 || deadline != 0
        let position=(UInt64(base+(origin<<8)+(holdoff<<16)+(deadline<<25))<<32)|UInt64(PXIeStampAPI)
        let tickets=UnsafeMutablePointer<PXIeBarrier>.allocate(capacity:spacing*2)
        tickets.initialize(repeating:PXIeBarrier(),count:spacing*2)
        defer { tickets.deinitialize(count:spacing*2); tickets.deallocate() }
        let a=tickets,b=tickets+spacing
        var sourceDMA=false,sinkDMA=false
        // Each probe belongs to one simulator worker. Read them only once
        // both workers have joined. Keep the actual timeouts in JointExchange.
        var sourceCount:UInt64=0,sourceReleased:UInt64=0
        var observed:UInt64=0,returned:UInt64=0
        if noticeFault==1 {PXIeAnnounceTest(b+5,position)}
        if broken == .stale { PXIeAnnounceTest(b+4,1) }
        let error=ScopeError("test")
        if fault == .stale { PXIeCancel(b) }
        func wait(_ p:JointExchange.Ticket,_ token:UInt64) throws {
            let stop=DispatchTime.now() + .milliseconds(500)
            while DispatchTime.now()<stop {
                let value=PXIeReleased(p)
                if value==token { return }
                if value != 0 { throw error }
                Thread.sleep(forTimeInterval:0.00005)
            }
            throw error
        }
        var sent=false,received=false,approved=false
        var preview=[UInt64]()
        let send:JointExchange.Call={
            sent=true
            if explicit && noticeFault != 2 {PXIeAnnounceTest(a+5,noticeFault==3 ? position^1:noticeFault==9 ? position^(1<<48):noticeFault==11 ? position^(1<<57):position)}
            if !explicit && noticeFault==9 {PXIeAnnounceTest(a+5,position|(1<<48))}
            if fault == .earlyA { throw error }
            let first=JointExchange.now()
            if fault == .cancelA { PXIeCancel(a) }
            PXIeAnnounceTest(a,first)
            try wait(a,first)
            var x=[UInt64](repeating:0,count:words)
            x[17]=first
            x[18]=JointExchange.now()
            // Cross the old listener limit on both the count and the full-set path.
            let delay=deadline==1 ? 0.100:0.200
            Thread.sleep(forTimeInterval:delayed ? (slots==target ? delay-0.020:delay):0.003)
            if let slots,slots<target {
                x[52]=JointExchange.now()
                sourceCount=x[52]
                PXIeAnnounceTest(a+4,broken == .extra ? target+2:slots+1)
                try wait(a+4,slots+1)
                sourceReleased=JointExchange.now()
                if slow == .sender { Thread.sleep(forTimeInterval:0.012) }
                x[60]=JointExchange.now()
                x[61]=2
            }
            x[20]=JointExchange.now()
            let last=JointExchange.now()
            x[21]=last
            if let slots {
                x[11]=slots
                x[53]=first
                x[54]=last
                if slots==target { PXIeAnnounceTest(a+4,broken == .extra ? target+2:slots+1) }
            }
            if noticeFault==7 {PXIeCancel(a+5)}
            PXIeAnnounceTest(a+1,last)
            try wait(a+1,last)
            x[22]=fault == .overlap ? first:JointExchange.now()
            x[23]=JointExchange.now()
            if (slots ?? target)==target || broken == .grantA {
                sourceDMA=true
                x[24]=JointExchange.now()
                x[25]=JointExchange.now()
            }
            if broken == .echo {x[54]=first}
            if fault == .failA { throw error }
            return x
        }
        let listen:JointExchange.Call={
            received=true
            if explicit && noticeFault != 4 {PXIeAnnounceTest(b+5,noticeFault==5 ? position^1:noticeFault==10 ? position^(1<<48):noticeFault==12 ? position^(1<<58):position)}
            if !explicit && noticeFault==10 {PXIeAnnounceTest(b+5,position|(1<<48))}
            if fault == .earlyB { throw error }
            let prepared=JointExchange.now()
            if fault == .inactive { PXIeCancel(b+2) }
            if fault == .sourceDuringSetup { PXIeCancel(a+2) }
            if fault == .noPark { PXIeAnnounceTest(b+3,prepared) }
            PXIeAnnounceTest(b+2,prepared)
            try wait(b+2,prepared)
            if noticeFault==6 {PXIeCancel(b+5)}
            let warm=JointExchange.now()
            let armed=JointExchange.now()
            if fault == .premature { PXIeAnnounceTest(b+1,armed) }
            PXIeAnnounceTest(b,fault == .wrongStart ? 1:armed)
            try wait(a,PXIeWaiting(a))
            if fault == .missingB { return [] }
            var y=[UInt64](repeating:0,count:words)
            y[24]=JointExchange.now()
            y[64]=fault == .invalidTrace ? armed+1:armed
            y[71]=JointExchange.now()
            if let slots {
                try wait(b,armed)
                observed=JointExchange.now()
                if slow == .listener { Thread.sleep(forTimeInterval:0.012) }
                y[11]=broken == .preview ? slots+1:slots
                y[66]=JointExchange.now()
                y[67]=JointExchange.now()
                if slots<target {
                    guard PXIeWaiting(a+1)==0 && PXIeReleased(a+4)==0 else {throw error}
                    y[62]=JointExchange.now()
                    y[63]=JointExchange.now()
                }
                y[77]=JointExchange.now()
                returned=y[77]
                if broken == .changed { PXIeAnnounceTest(a+4,slots+2) }
                PXIeAnnounceTest(b+4,broken == .mismatch ? (slots+1)%(target+1)+1:slots+1)
            }
            PXIeAnnounceTest(b+1,fault == .changed ? armed+1:armed)
            try wait(b+1,armed)
            if fault == .failB { throw error }
            y[78]=fault == .badClock ? 0:JointExchange.now()
            if (slots ?? target)==target || broken == .grantB {
                sinkDMA=true
                y[75]=JointExchange.now()
                Thread.sleep(forTimeInterval:0.0003)
                y[76]=JointExchange.now()
            }
            y[28]=JointExchange.now()
            if fault == .earlyFinish { return y }
            if fault == .badPreview { y[91]=1 }
            preview=fault == .badBoot ? Array(y.prefix(80)):y
            let closed=JointExchange.now()
            if fault == .cancelTail { PXIeCancel(b+3) }
            PXIeAnnounceTest(b+3,fault == .wrongHold ? 2:closed)
            try wait(b+3,closed)
            y[89]=prepared
            y[90]=warm
            y[91]=fault == .changedEpoch ? 0:closed
            y[92]=JointExchange.now()
            y[93]=JointExchange.now()
            if fault == .changedFinal { y[123]=4 }
            return y
        }
        do {
            if fault == .abortBeforeA { PXIeAnnounceTest(a+1,123) }
            let result=try JointExchange.run(a:a,b:fault == .swapped ? a+1:b,fixed:slots != nil,inputCount:inputCount,originCode:origin,holdoffCode:holdoff,deadlineCode:deadline,send:send,listen:listen,preview:{
                if fault == .wrongPreview { throw error }
                return preview
            }) { _ in
                if fault == .abortAtB { throw error }
                approved=true
            }
            precondition(slow==nil && noticeFault==0 && fault == .none && broken==nil && approved && sent && received && result.count==2)
            precondition(PXIeReleased(b)==(slots==nil ? 0:PXIeWaiting(b)) && PXIeReleased(b+1)==PXIeWaiting(b))
            if let slots {precondition(PXIeReleased(a+4)==(slots<target ? slots+1:0))}
            precondition(sourceDMA==sinkDMA && sourceDMA==((slots ?? target)==target))
        } catch {
            if let slow {
                precondition(sourceCount>0 && observed>=sourceCount && !approved && !sourceDMA && !sinkDMA)
                let paused=slow == .listener ? observed:sourceReleased
                precondition(paused>0 && JointExchange.now()>=paused+8000)
                precondition(PXIeReleased(a+1)==UInt64.max && PXIeReleased(b+1)==UInt64.max)
                return
            }
            if noticeFault>0 {
                precondition(!sourceDMA && !sinkDMA && !approved)
                if noticeFault==1 || origin>3 || deadline>2 || holdoff>maxHold || slots==nil {precondition(!sent && !received)}
                if noticeFault==4 || noticeFault==5 || noticeFault==10 || noticeFault==12 {precondition(!sent && received)}
                return
            }
            if let broken {
                if [.stale,.changed,.mismatch,.extra].contains(broken) {
                    precondition(!approved && !sinkDMA && !sourceDMA)
                }
                if broken == .preview || broken == .grantB {precondition(!sourceDMA)}
                return
            }
            if fault == .none {
                let observations=(0..<(spacing*2)).map{PXIeWaiting(tickets+$0)}
                let message="Unexpected exchange failure \(error) slots=\(String(describing:slots)) origin=\(origin) holdoff=\(holdoff) target=\(target) sent=\(sent) received=\(received) approved=\(approved) DMA=\(sourceDMA)/\(sinkDMA) count/seen/return/release/end (us)=\([sourceCount,observed,returned,sourceReleased,JointExchange.now()]) tickets=\(observations)\n"
                FileHandle.standardError.write(Data(message.utf8))
                preconditionFailure("Rejected an expected handoff")
            }
            if [.stale,.swapped,.abortBeforeA].contains(fault) { precondition(!sent && !received) }
            else {
                precondition(received)
                if [.inactive,.noPark,.earlyB,.sourceDuringSetup].contains(fault) { precondition(!sent) }
                else { precondition(sent) }
                if !approved { precondition(PXIeReleased(a+1)==UInt64.max) }
            }
        }
    }

    enum FourError:CaseIterable {
        case valid, slow, stale, early, priorArm, future, reservedA, reservedB, count, completion, chronology, late, ack,
             previewSpare, previewChanged, wrongOff, wrongOpen, badSlot, shortTail, missingSlot, fixed, ordering,
             rejectedReceiver, earlyReceiver, cancelled, busy, badHoldoff, badOrigin, badMaster, badFinal, wrongNoticeA, wrongNoticeB, changedNotice, wrongMarkerA, wrongMarkerB
    }

    static func runSteps(_ fault:FourError,_ n:Int) {
        let offset=2*(n-4)
        let words=n==4 ? PXIeJointBurstWords:n==8 ? PXIeJointEightWords:PXIeJointSixteenWords
        let tag=n==4 ? PXIeJointBurstMarker:n==8 ? PXIeJointEightMarker:PXIeJointSixteenMarker
        let stamp=UInt64(tag)<<32 | UInt64(PXIeStampAPI)
        let notice=n==4 ? 0:stamp
        let tickets=UnsafeMutablePointer<PXIeBarrier>.allocate(capacity:12)
        tickets.initialize(repeating:PXIeBarrier(),count:12)
        defer {tickets.deinitialize(count:12);tickets.deallocate()}
        let a=tickets,b=tickets+6
        let error=ScopeError("test")
        var sent=false,received=false,aDMA=false,bDMA=false,approved=false
        // Model the last transition explicitly. Independent sleep calls
        // can wake in reverse order even when both devices are correct.
        let finalTransition=DispatchSemaphore(value:0)
        var preview=[UInt64]()
        if fault == .stale {PXIeAnnounceTest(a+5,1)}
        if fault == .early {PXIeCancel(b+4)}
        func wait(_ p:JointExchange.Ticket,_ token:UInt64) throws {
            let stop=DispatchTime.now() + .milliseconds(950)
            while DispatchTime.now()<stop {
                let value=PXIeReleased(p)
                if value==token && value != 0 {return}
                if value != 0 {throw error}
                Thread.sleep(forTimeInterval:0.00005)
            }
            throw error
        }
        let send:JointExchange.Call={
            sent=true
            PXIeAnnounceTest(a+5,fault == .wrongNoticeA ? notice^1:notice)
            let first=JointExchange.now()
            PXIeAnnounceTest(a,first)
            try wait(a,first)
            var x=[UInt64](repeating:0,count:words)
            x[0]=fault == .wrongMarkerA ? stamp^1:stamp
            x[17]=first
            x[18]=JointExchange.now()
            guard finalTransition.wait(timeout:.now() + .milliseconds(850)) == .success else {throw error}
            x[20]=JointExchange.now()
            let last=JointExchange.now()
            x[21]=last
            x[11]=fault == .badSlot ? 2:UInt64(n)
            x[14]=fault == .wrongOpen ? last:first
            x[15]=fault == .wrongOff ? first:last
            if fault == .reservedA {PXIeCancel(a+3)}
            PXIeAnnounceTest(a+1,last)
            try wait(a+1,last)
            x[22]=JointExchange.now()
            x[23]=JointExchange.now()
            aDMA=true
            x[24]=JointExchange.now()
            x[25]=JointExchange.now()
            return x
        }
        let listen:JointExchange.Call={
            received=true
            PXIeAnnounceTest(b+5,fault == .wrongNoticeB ? notice^1:notice)
            let prepared=JointExchange.now()
            PXIeAnnounceTest(b+2,prepared)
            try wait(b+2,prepared)
            let warm=JointExchange.now()
            var y=[UInt64](repeating:0,count:words)
            y[0]=fault == .wrongMarkerB ? stamp^1:stamp
            y[24]=JointExchange.now()
            let armed=JointExchange.now()
            y[64]=armed
            if fault == .cancelled { PXIeCancel(b) }
            PXIeAnnounceTest(b,armed)
            try wait(a,PXIeWaiting(a))
            y[11]=fault == .count ? 2:UInt64(n)
            Thread.sleep(forTimeInterval:fault == .slow ? 0.34:0.006)
            y[70+offset]=fault == .ordering ? UInt64.max:JointExchange.now()
            y[71+offset]=123456
            Thread.sleep(forTimeInterval:0.0002)
            y[72+offset]=fault == .chronology ? armed:JointExchange.now()
            finalTransition.signal()
            var completed=JointExchange.now()
            if fault == .priorArm {completed=armed}
            if fault == .future {completed=UInt64.max-1}
            if fault == .late {completed=armed-1}
            y[73+offset]=fault == .completion ? armed:completed
            y[74+offset]=fault == .missingSlot ? 3:UInt64(n)
            y[77+offset]=JointExchange.now()
            if fault == .changedNotice {PXIeCancel(a+5)}
            if fault == .reservedB {PXIeAnnounceTest(b+4,1)}
            if fault == .busy {PXIeAnnounceTest(b+3,completed)}
            PXIeAnnounceTest(b+1,completed)
            try wait(b+1,completed)
            if fault == .ack {PXIeAnnounceTest(b+1,armed)}
            y[78+offset]=JointExchange.now()
            bDMA=true
            y[75+offset]=fault == .badMaster ? armed:JointExchange.now()
            y[76+offset]=JointExchange.now()
            y[28]=JointExchange.now()
            if fault == .earlyReceiver {y[91+offset]=1}
            preview=y
            let closed=JointExchange.now()
            PXIeAnnounceTest(b+3,closed)
            try wait(b+3,closed)
            y[89+offset]=prepared
            y[90+offset]=warm
            y[91+offset]=closed
            y[92+offset]=JointExchange.now()
            y[93+offset]=JointExchange.now()
            if fault == .badFinal {y[words-2]=42}
            return fault == .shortTail ? Array(y.prefix(PXIeJointWords)):y
        }
        do {
            let result=try JointExchange.run(a:a,b:b,fixed:fault == .fixed,burst:true,stepCount:n,
                            originCode:fault == .badOrigin ? 1:0,holdoffCode:fault == .badHoldoff ? 2:0,
                            send:send,listen:listen,preview:{preview}) { y in
                guard y==preview,fault != .rejectedReceiver else {throw error}
                if fault == .previewSpare {PXIeCancel(a+2)}
                if fault == .previewChanged {PXIeAnnounceTest(b+1,1)}
                approved=true
            }
            precondition([.valid,.slow].contains(fault) && approved && aDMA && bDMA)
            precondition(result.count==2 && result[0][24]>=result[1][76+offset] && result[1][73+offset]>result[1][64])
        } catch {
            precondition(![.valid,.slow].contains(fault),"Unexpected failure \(error)")
            if [.stale,.early,.fixed,.badOrigin,.badHoldoff].contains(fault) {precondition(!sent && !received)}
            if fault == .wrongNoticeB {precondition(!sent && received)}
            if fault == .wrongNoticeA {precondition(!aDMA && !bDMA && PXIeReleased(a) != PXIeWaiting(a))}
            if [.priorArm,.future,.reservedA,.reservedB,.late,.busy,.cancelled].contains(fault) {
                precondition(!bDMA && !approved)
            }
            if ![.wrongOff,.wrongOpen,.badSlot,.shortTail,.badFinal,.wrongMarkerA].contains(fault) {precondition(!aDMA)}
        }
    }

    static func main() {
        // Reject contradictory mapping roles before any IOKit call.
        do {
            _ = try JointBarrier(0,launch:true,gate:true)
            preconditionFailure("conflicting mapping roles")
        } catch let error as ScopeError {
            precondition(error.message=="Dual-board startup and analog gating cannot share a handoff page")
        } catch { preconditionFailure("unexpected mapping error") }
        for deadline in [1,2] {
            var plans=0
            for count in [2,4,8,16] {
                let high=count==16 ? 1+deadline:count==8 ? 2+deadline:4
                for h in 0...high {
                    for origin in 0...3 {
                        run(.none,slots:UInt64(count),origin:origin,holdoff:h,inputCount:count,deadline:deadline)
                        plans+=1
                    }
                }
                run(.none,slots:0,noticeFault:8,holdoff:high+1,inputCount:count,deadline:deadline)
                run(.none,slots:0,noticeFault:8,inputCount:count,deadline:3)
                for fault in [11,12] {
                    run(.none,slots:0,noticeFault:fault,holdoff:high,inputCount:count,deadline:deadline)
                }
                for partial in 0..<count {
                    run(.none,slots:UInt64(partial),holdoff:high,inputCount:count,deadline:deadline)
                }
                if count==16 {
                    for recorded:UInt64 in [0,15,16] {
                        run(.none,slots:recorded,origin:2,holdoff:high,inputCount:count,deadline:deadline,delayed:true)
                    }
                }
            }
            precondition(plans==(deadline==1 ? 68:76))
            print("Shared wait",100*deadline,"ms",plans,"plans, 30 incomplete sets, delayed counts and malformed tickets")
        }
        run(.none,noticeFault:8,deadline:1)
        run(.none,slots:4,noticeFault:8,holdoff:4,inputCount:4)
        run(.none,noticeFault:8,inputCount:4)
        for n in UInt64(0)...3 {
            for peer:Peer in [.listener,.sender] { run(.none,slots:n,inputCount:4,slow:peer) }
        }
        print("Shared four input coordinator: 8 late partial handoffs cancelled before either DMA")
        for slots in UInt64(0)...4 {
            for fault in Fault.allCases {run(fault,slots:slots,inputCount:4)}
            for fault in CountError.allCases where slots<4 || (fault != .grantA && fault != .grantB) {
                run(.none,slots:slots,broken:fault,inputCount:4)
            }
            for origin in 0...3 {
                for hold in 0...3 {
                    run(.none,slots:slots,origin:origin,holdoff:hold,inputCount:4)
                }
            }
            for fault in [1,2,3,4,5,6,7,9,10] {run(.none,slots:slots,noticeFault:fault,inputCount:4)}
        }
        print("Shared four input coordinator: 0 to 4 events, 80 origin/holdoff agreements, count faults and cancellation")
        for count in [8,16] {
            let maxHold=count==16 ? 0:2
            run(.none,slots:0,noticeFault:8,holdoff:maxHold+1,inputCount:count)
            run(.none,noticeFault:8,inputCount:count)
            for n in UInt64(0)...UInt64(count) {
                for origin in 0...3 {
                    for hold in 0...maxHold {run(.none,slots:n,origin:origin,holdoff:hold,inputCount:count)}
                }
                for fault in CountError.allCases where n<count || (fault != .grantA && fault != .grantB) {
                    run(.none,slots:n,broken:fault,inputCount:count)
                }
                for fault in [1,2,3,4,5,6,7,9,10] {run(.none,slots:n,noticeFault:fault,inputCount:count)}
                if n<count {
                    for peer:Peer in [.listener,.sender] {run(.none,slots:n,inputCount:count,slow:peer)}
                }
            }
            print("Shared input coordinator",count,"references, all dispositions and delays, stale tickets rejected")
        }
        for n in [4,8,16] {
            for fault in FourError.allCases {runSteps(fault,n)}
            print("Shared \(n) edges, independent completion tickets, 340 ms arm and \(FourError.allCases.count-2) rejected handoffs")
        }
        run(.none,slots:2,noticeFault:8,holdoff:5)
        run(.none,noticeFault:8,holdoff:1)
        for n:UInt64 in 0...2 {
            for origin in 0...3 {
                for hold in 0...4 {
                    for fault in [9,10] {run(.none,slots:n,origin:origin,noticeFault:fault,holdoff:hold)}
                    if hold>0 {
                        for fault in [0,1,2,4,6,7] {run(.none,slots:n,origin:origin,noticeFault:fault,holdoff:hold)}
                    }
                }
            }
        }
        print("Shared holdoff: 48 agreements and 362 wrong, absent, stale or cancelled tickets")
        run(.none,slots:2,origin:4,noticeFault:8)
        run(.none,origin:1,noticeFault:8)
        for origin in 1...3 {
            for n in UInt64(0)...2 {
                for fault in 0...7 {run(.none,slots:n,origin:origin,noticeFault:fault)}
            }
        }
        print("Joint pre-trigger: 9 matched captures and 65 rejected origin handoffs")
        for fault in Fault.allCases { run(fault) }
        for _ in 1...20 { run(.none) }
        for slots in UInt64(0)...2 {
            for fault in Fault.allCases {run(fault,slots:slots)}
            for fault in CountError.allCases where slots<2 || (fault != .grantA && fault != .grantB) {
                run(.none,slots:slots,broken:fault)
            }
        }
        print("Shared input coordinator: 0, 1, 2 events with 103 handoff and count faults passed")
        print("Paired host tickets: 21 ordered handoffs, \(Fault.allCases.count-1) faults and cancellation paths")
    }
}
