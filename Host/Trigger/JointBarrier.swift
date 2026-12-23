import Foundation
import IOKit

/// Four CPU tickets per device plus a count for the fixed-input mode.
/// The shared multiple-record path reserves all six, leaving A[2...5] and B[4...5] empty.
/// Slot six binds either the pre-trigger position and hardware holdoff
/// or the marker of an 8- or 16-slot stepped acquisition.
/// A default request must leave it empty throughout the exchange.
/// Only B uses the extra two waits, outside trigger and DMA handoffs.
final class JointBarrier {
    let page:UnsafeMutablePointer<PXIeBarrier>
    let address:mach_vm_address_t
    private let conn:io_connect_t
    private let kind:UInt32
    private var released:Bool?

    init(_ client:io_connect_t,launch:Bool=false,gate:Bool=false) throws {
        guard !launch || !gate else {throw ScopeError("Dual-board startup and analog gating cannot share a handoff page")}
        kind=UInt32(gate ? PXIeGateMemory:launch ? PXIeLaunchMemory:PXIeJointControlMemory)
        var ptr:mach_vm_address_t=0,size:mach_vm_size_t=0
        let result=IOConnectMapMemory64(client,kind,mach_task_self_,
                                        &ptr,&size,IOOptionBits(kIOMapAnywhere))
        guard result==KERN_SUCCESS else { throw ScopeError("Dual-board analog handoff mapping failed (\(result))") }
        guard size==PXIeBarrierBytes,ptr>0,ptr<=UInt64(Int.max)-size,ptr%8==0,
              let base=UnsafeMutablePointer<PXIeBarrier>(bitPattern:UInt(ptr)),
              JointExchange.fresh(base,fixed:true) else {
            IOConnectUnmapMemory64(client,kind,mach_task_self_,ptr)
            throw ScopeError("Invalid dual-board analog handoff page state")
        }
        page=base
        address=ptr
        conn=client
    }

    /// The coordinator joins both calls before returning, even on timeout.
    @discardableResult func close() -> Bool {
        if let released { return released }
        let ok=IOConnectUnmapMemory64(conn,kind,mach_task_self_,address)==KERN_SUCCESS
        released=ok
        return ok
    }
    deinit { close() }
}

enum JointExchange {
    typealias Ticket=UnsafeMutablePointer<PXIeBarrier>
    typealias Call=() throws -> [UInt64]
    static func fresh(_ page:Ticket,fixed:Bool=false,request:Int=0) -> Bool {
        (0..<(fixed || request>0 ? 6:4)).allSatisfy { PXIeWaiting(page+$0)==0 && PXIeReleased(page+$0)==0 }
    }

    /// Both workers are allocated before either device is touched. Only the
    /// owner of the coordinator thread can open a worker's one-shot gate.
    final class Worker: @unchecked Sendable {
        private let work:Call
        private let gate=DispatchSemaphore(value:0)
        private let started=DispatchSemaphore(value:0)
        private let done=DispatchGroup()
        private let lock=NSLock()
        private var allowed=false
        private var result:Result<[UInt64],Error>?

        init(_ call:@escaping Call) {
            work=call
            done.enter()
            Thread.detachNewThread { [self] in
                defer { done.leave() }
                Thread.current.qualityOfService = .userInitiated
                started.signal()
                gate.wait()
                lock.lock()
                let run=allowed
                lock.unlock()
                if run { result=Result { try work() } }
            }
        }
        func prepare() -> Bool { started.wait(timeout:.now() + .seconds(1)) == .success }
        func begin() {
            lock.lock()
            allowed=true
            lock.unlock()
            gate.signal()
        }
        var ended:Bool { done.wait(timeout:.now()) == .success }
        func finish() {
            gate.signal() // wake a worker which never received permission
            done.wait()
        }
        func value() throws -> [UInt64] {
            guard ended,let result else { throw ScopeError("Dual-board capture call is still running") }
            return try result.get()
        }
    }

    // DriverKit timestamps and tickets use mach_continuous_time in µs.
    static func now() -> UInt64 {
        var scale=mach_timebase_info_data_t()
        guard mach_timebase_info(&scale)==KERN_SUCCESS,scale.numer>0,scale.denom>0 else { return 0 }
        let tick=mach_continuous_time(), n=UInt64(scale.numer),d=UInt64(scale.denom)
        return (tick/d*n+tick%d*n/d)/1000
    }

    /// At most one device is allowed to enable its PCI bus master. The
    /// host observes B armed, A transmitter off, B finished, in that order.
    /// No registry scan, file operation or app event loop runs in the waits.
    static func run(a:Ticket,b:Ticket,fixed:Bool=false,burst:Bool=false,inputCount:Int=2,stepCount:Int=4,originCode:Int=0,holdoffCode:Int=0,deadlineCode:Int=0,send:@escaping Call,listen:@escaping Call,preview:Call,
                    validateReceiver:([UInt64]) throws -> Void) throws -> [[UInt64]] {
        let invalid=ScopeError("Dual-board analog handoff state or timing mismatch. No further transfer allowance issued")
        let first=UInt(bitPattern:a),second=UInt(bitPattern:b)
        guard originCode==0 || (fixed && (1...3).contains(originCode) && PXIeStampAPI>=0x516000a0) else {throw invalid}
        guard holdoffCode==0 || (fixed && (1...4).contains(holdoffCode) && PXIeStampAPI>=0x516000ad) else {throw invalid}
        guard !burst || (!fixed && PXIeStampAPI>=0x516000c3) else {throw invalid}
        guard deadlineCode==0 || (fixed && !burst && (1...2).contains(deadlineCode) &&
              PXIeStampAPI>=PXIeJointWindowAPI) else {throw invalid}
        let deadlineUS=deadlineCode==0 ? PXIeInputDefaultUS:deadlineCode==1 ? PXIeInputMediumUS:PXIeInputLongUS
        let listenerUS=UInt64(deadlineUS+60000)
        let inputWords:Int,inputMarker:Int
        switch inputCount {
        case 2:(inputWords,inputMarker)=(PXIeJointWords,PXIeJointInputMarker)
        case 4 where fixed && !burst && PXIeStampAPI>=0x516000c4:
            (inputWords,inputMarker)=(PXIeJointFourWords,PXIeJointFourMarker)
        case 8 where fixed && !burst && PXIeStampAPI>=0x51600104:
            (inputWords,inputMarker)=(PXIeJointInputEightWords,PXIeJointInputEightMarker)
        case 16 where fixed && !burst && PXIeStampAPI>=0x51600104:
            (inputWords,inputMarker)=(PXIeJointInputSixteenWords,PXIeJointInputSixteenMarker)
        default:throw invalid
        }
        guard stepCount==4 || (burst && (stepCount==8 || stepCount==16) && PXIeStampAPI>=0x51600103) else {throw invalid}
        if holdoffCode != 0 {
            let ticks=(2500<<(holdoffCode-1))*625/4
            guard (inputCount != 16 || deadlineCode != 0),
                  PXIeCrossPreTicks+PXIeCrossPostTicks+(inputCount-1)*ticks<deadlineUS*625/4 else {throw invalid}
        }
        let target=UInt64(inputCount)
        let offset=2*(stepCount-4)
        let jointWords=stepCount==4 ? PXIeJointBurstWords:stepCount==8 ? PXIeJointEightWords:PXIeJointSixteenWords
        let frameMarker=stepCount==4 ? PXIeJointBurstMarker:stepCount==8 ? PXIeJointEightMarker:PXIeJointSixteenMarker
        let stepWord=UInt64(frameMarker)<<32 | UInt64(PXIeStampAPI)
        let notice=stepCount==4 ? 0:stepWord
        let count=fixed || burst ? 6:4
        let words=burst ? jointWords:inputWords
        let armLimit:UInt64=burst ? UInt64(PXIeBurstArmLimitUS+32000+PXIeBurstExtraUS*(stepCount-4)):260000
        func spare()->Bool {
            !burst || ((2...4).allSatisfy { PXIeWaiting(a+$0)==0 && PXIeReleased(a+$0)==0 } &&
                       PXIeWaiting(b+4)==0 && PXIeReleased(b+4)==0 && agrees(a) && agrees(b))
        }
        guard max(first,second)-min(first,second)>=UInt(MemoryLayout<PXIeBarrier>.stride*count),
              fresh(a,fixed:fixed || burst,request:originCode),fresh(b,fixed:fixed || burst,request:originCode),now()>0 else { throw invalid }
        let tag=inputMarker+(originCode<<8)+(holdoffCode<<16)+deadlineCode*PXIeInputWindowTag
        let position:UInt64=(inputCount==2 && originCode==0 && holdoffCode==0 && deadlineCode==0) ? 0:(UInt64(tag)<<32)|UInt64(PXIeStampAPI)
        func agrees(_ page:Ticket)->Bool {
            if burst {return PXIeWaiting(page+5)==notice && PXIeReleased(page+5)==0}
            return !fixed || (PXIeWaiting(page+5)==position && PXIeReleased(page+5)==0)
        }
        func matched()->Bool {spare() && agrees(a) && agrees(b)}
        let left=Worker(send),right=Worker(listen)
        var completed=false
        defer {
            if !completed {
                for i in 0..<count { PXIeCancel(a+i); PXIeCancel(b+i) }
            }
            left.finish()
            right.finish()
        }
        guard left.prepare(),right.prepare(),fresh(a,fixed:fixed || burst,request:originCode),fresh(b,fixed:fixed || burst,request:originCode) else { throw invalid }
        func until(_ ms:Int,_ predicate:() throws -> Bool) throws {
            let deadline=DispatchTime.now()+DispatchTimeInterval.milliseconds(ms)
            while DispatchTime.now()<deadline {
                if try predicate() { return }
                Thread.sleep(forTimeInterval:0.0001)
            }
            throw ScopeError("Dual-board analog handoff timed out. Unfinished steps cancelled")
        }
        func active(_ worker:Worker) throws {
            if worker.ended { _=try worker.value(); throw invalid }
        }
        func recent(_ value:UInt64) -> Bool {
            let t=now()
            return value>0 && t>=value && t-value<30000
        }

        // Prepare B with both trigger outputs idle. Only then start A.
        // No register I/O on B during the two new waits.
        right.begin()
        try until(300) {
            try active(right)
            return PXIeWaiting(b+2)>0
        }
        let prepared=PXIeWaiting(b+2)
        func parked() -> Bool {
            agrees(b) && PXIeWaiting(b+2)==prepared && PXIeReleased(b+2)==0 &&
            PXIeWaiting(b)==0 && PXIeReleased(b)==0 && PXIeWaiting(b+1)==0 && PXIeReleased(b+1)==0 &&
            PXIeWaiting(b+3)==0 && PXIeReleased(b+3)==0 &&
            (!fixed || (PXIeWaiting(b+4)==0 && PXIeReleased(b+4)==0))
        }
        guard recent(prepared),parked(),fresh(a,fixed:fixed || burst,request:originCode) else { throw invalid }
        left.begin()
        try until(430) {
            try active(left)
            try active(right)
            return PXIeWaiting(a)>0
        }
        let opened=PXIeWaiting(a)
        guard matched(),recent(opened),prepared<=opened,opened-prepared<430000,
              PXIeReleased(a)==0,PXIeWaiting(a+1)==0,parked(),PXIeAnswer(b+2,prepared)==1 else { throw invalid }
        try until(32) {
            try active(left)
            try active(right)
            return PXIeWaiting(b)>0
        }
        let armed=PXIeWaiting(b)
        guard matched(),recent(opened),recent(armed),armed>=opened,PXIeReleased(b)==0,
              PXIeWaiting(b+1)==0,PXIeWaiting(a+1)==0,PXIeAnswer(a,opened)==1 else { throw invalid }

        var slots:UInt64=0
        if fixed {
            // For an expiry, A holds TX while B latches its count and
            // stops. When all slots are full, A still turns TX off first.
            // No transfer can start until both counts agree and TX is off.
            try until(Int(listenerUS/1000)) {
                try active(left)
                try active(right)
                return PXIeWaiting(a+1)>0 || (1...target).contains(PXIeWaiting(a+4))
            }
            let ticket=PXIeWaiting(a+1)
            let disposition=PXIeWaiting(a+4)
            let partial=(1...target).contains(disposition)
            let at=now()
            guard matched(),at>=armed,at-armed<listenerUS,
                  (partial ? ticket==0 : (ticket>armed && recent(ticket) && ticket-armed<listenerUS)),
                  (1...(target+1)).contains(disposition),PXIeReleased(a+4)==0,PXIeReleased(a+1)==0,
                  PXIeWaiting(a)==opened,PXIeReleased(a)==opened,
                  PXIeWaiting(b+1)==0,PXIeReleased(b+1)==0,
                  PXIeWaiting(b+4)==0,PXIeReleased(b+4)==0,PXIeAnswer(b,armed)==1 else {throw invalid}
            slots=disposition-1
            try until(partial ? 8:32) {
                try active(left)
                try active(right)
                return PXIeWaiting(b+1)>0
            }
            guard matched(),ticket==PXIeWaiting(a+1),PXIeWaiting(a+4)==disposition,
                  PXIeWaiting(b+4)==disposition,PXIeReleased(a+4)==0,PXIeReleased(b+4)==0,
                  PXIeWaiting(b+1)==armed,PXIeReleased(b+1)==0 else { throw invalid }
            if partial {
                // Only B's verified stop can release A's count ticket.
                guard PXIeWaiting(a)==opened,PXIeReleased(a)==opened,PXIeReleased(a+1)==0,
                      PXIeWaiting(b)==armed,PXIeReleased(b)==armed,
                      PXIeAnswer(a+4,disposition)==1 else {throw invalid}
                try until(8) {
                    try active(left)
                    try active(right)
                    return PXIeWaiting(a+1)>0
                }
                let removed=PXIeWaiting(a+1)
                guard removed>=at,removed-armed<listenerUS else {throw invalid}
            }
        } else {
            try until(Int(armLimit/1000)) {
                try active(left)
                try active(right)
                return PXIeWaiting(a+1)>0 && PXIeWaiting(b+1)>0
            }
        }
        func countsIntact()->Bool {
            spare() && (!fixed || (matched() && PXIeWaiting(a+4)==slots+1 && PXIeWaiting(b+4)==slots+1 &&
                PXIeReleased(a+4)==(slots<target ? slots+1:0) && PXIeReleased(b+4)==0))
        }
        let off=PXIeWaiting(a+1)
        // The transitions take longer than one handoff. B creates
        // a new completion ticket after the last event. Never answer the
        // old arm timestamp or an expired completion, even if A is ready.
        let finished=PXIeWaiting(b+1),at=now()
        guard off>armed,recent(off),off-armed<armLimit,
              burst ? (finished>armed && finished-armed<armLimit && finished<=at &&
                       at-finished<PXIeBarrierLimitUS) : finished==armed,
              PXIeReleased(b+1)==0,PXIeWaiting(b+2)==prepared,PXIeReleased(b+2)==prepared,
              PXIeWaiting(b+3)==0,PXIeReleased(b+3)==0,
              PXIeWaiting(a)==opened,PXIeReleased(a)==opened,PXIeReleased(a+1)==0,
              PXIeWaiting(b)==armed,PXIeReleased(b)==(fixed ? armed:0),countsIntact(),PXIeAnswer(b+1,finished)==1 else { throw invalid }
        try until(32) {
            try active(left)
            try active(right)
            return PXIeWaiting(b+3)>0
        }
        // B has closed its event DMA and published the event journal to its
        // read-only data page. Do not release A on a ticket alone.
        let closed=PXIeWaiting(b+3)
        guard recent(closed),closed>=off,PXIeReleased(b+3)==0,
              PXIeWaiting(b+2)==prepared,PXIeReleased(b+2)==prepared else { throw invalid }
        let y=try preview()
        guard y.count==words,y[64]==armed,
              y[78+offset]>=off,y[28]<=closed,y[(80+offset)..<(96+offset)].allSatisfy({$0==0}),countsIntact(),
              PXIeWaiting(b)==armed,PXIeReleased(b)==(fixed ? armed:0),
              PXIeWaiting(b+1)==finished,PXIeReleased(b+1)==finished else { throw invalid }
        if fixed {
            guard y[11]==slots,y[66]<=y[67],y[67]<=y[77+offset],y[77+offset]<=y[78+offset],y[78+offset]<=y[28] else { throw invalid }
            if slots<target {
                guard armed<=y[66],y[67]<=y[62],y[62]<=y[63],y[63]<=y[77+offset],y[77+offset]<=off else {throw invalid}
            } else {
                guard off<=y[66],y[62]==0,y[63]==0 else {throw invalid}
            }
        } else if burst {
            guard y[0]==stepWord,y[11]==stepCount,armed<y[70+offset],y[70+offset]<=off,y[70+offset]<y[72+offset],y[72+offset]<=finished,
                  y[73+offset]==finished,y[74+offset]==stepCount,finished<=y[77+offset],y[77+offset]<=y[78+offset] else {throw invalid}
        } else {
            guard armed<=y[71+offset],y[71+offset]<=off else { throw invalid }
        }
        if fixed && slots<target {
            guard y[75+offset]==0,y[76+offset]==0 else {throw invalid}
        } else {
            guard y[78+offset]<=y[75+offset],y[75+offset]<=y[76+offset],y[76+offset]<=y[28] else {throw invalid}
        }
        try validateReceiver(y)
        try active(left)
        func intact() -> Bool {
            countsIntact() && PXIeWaiting(a)==opened && PXIeReleased(a)==opened &&
            PXIeWaiting(a+1)==off && PXIeWaiting(b)==armed && PXIeReleased(b)==(fixed ? armed:0) &&
            PXIeWaiting(b+1)==finished && PXIeReleased(b+1)==finished &&
            PXIeWaiting(b+2)==prepared && PXIeReleased(b+2)==prepared && PXIeWaiting(b+3)==closed
        }
        try active(right)
        guard intact(),recent(off),PXIeReleased(b+3)==0,PXIeAnswer(a+1,off)==1 else { throw invalid }
        try until(400) {
            try active(right)
            return left.ended
        }
        let x=try left.value()
        if fixed && slots<target {
            guard x.count==words,x[52]>=armed,x[52]<=y[66],
                  y[77+offset]<=x[60],x[60]<=x[20],x[60]-x[52]<8000,(1...80).contains(x[61]) else {throw invalid}
        }
        guard x.count==words,intact(),
              !burst || (x[0]==stepWord && x[11]==stepCount && x[14]==opened && x[15]==off && y[70+offset]<=x[20]),
              x[17]>=opened,x[17]<=armed,x[18]>=armed,
              x[20]<=off,x[21]>=off,x[21]<=y[78+offset],x[22]>=closed,
              x[25]>=x[24],x[25]<=now(),PXIeReleased(a+1)==off,countsIntact(),
              !fixed || (x[11]==slots && x[53]==opened && x[54]==off && x[23]>=x[22]),
              (fixed && slots<target) ? (x[24]==0 && x[25]==0):x[24]>=x[22],
              PXIeWaiting(b+3)==closed,PXIeAnswer(b+3,closed)==1 else { throw invalid }
        try until(240) { right.ended }
        let final=try right.value()
        guard final.count==words,intact(),PXIeReleased(a+1)==off,final[..<(80+offset)]==y[..<(80+offset)],final[(96+offset)...]==y[(96+offset)...],
              final[89+offset]==prepared,final[90+offset]>=opened,final[90+offset]<=final[24],
              final[91+offset]==closed,final[92+offset]>=x[25],(!fixed || final[92+offset]>=x[23]),countsIntact(),final[92+offset]<=final[93+offset],final[93+offset]<=now(),
              PXIeWaiting(b+2)==prepared,PXIeReleased(b+2)==prepared,
              PXIeWaiting(b+3)==closed,PXIeReleased(b+3)==closed else { throw invalid }
        completed=true
        return [x,final]
    }
}
