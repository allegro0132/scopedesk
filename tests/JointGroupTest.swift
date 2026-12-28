import Foundation

@main struct JointGroupTest {
    enum Fault:CaseIterable {
        case none,alias,stale,notice,park,early,cancel,arm,changed,count,partialDMA,
             overlap,preview,corrupt,close,earlySource,final
    }
    final class Journal {
        let lock=NSLock()
        var rows=[[UInt64]]()
        var grants=[Int]()
        init(_ n:Int) {rows=Array(repeating:[],count:n)}
        func post(_ i:Int,_ y:[UInt64]) {lock.withLock {rows[i]=y}}
        func read(_ i:Int)->[UInt64] {lock.withLock {rows[i]}}
        func grant(_ i:Int) {lock.withLock {grants.append(i)}}
    }
    static func simulate(_ count:Int,_ slots:Int,_ events:Int,_ fault:Fault = .none) {
        let words=slots==16 ? 248:slots==8 ? 192:slots==4 ? 160:144
        let marker=slots==16 ? 0x5160b480:slots==8 ? 0x5160b470:0x5160b410
        let position=slots==2 ? 0:UInt64(marker)<<32|UInt64(PXIeStampAPI)
        let memory=JointExchange.Ticket.allocate(capacity:6*count)
        memory.initialize(repeating:PXIeBarrier(),count:6*count)
        defer {memory.deinitialize(count:6*count);memory.deallocate()}
        var tickets=(0..<count).map {memory+6*$0}
        let a=tickets[0],last=count-1,disposition=UInt64(events+1),partial=events<slots
        if fault == .alias {tickets[last]=a+5}
        if fault == .stale {PXIeCancel(tickets[last]+3)}
        let err=ScopeError("simulated fault")
        let journal=Journal(count)
        let now=JointExchange.now
        func wait(_ t:JointExchange.Ticket,_ tag:UInt64) throws {
            let until=DispatchTime.now()+DispatchTimeInterval.milliseconds(500)
            while DispatchTime.now()<until {
                let answer=PXIeReleased(t)
                if answer==tag {return}
                if answer != 0 {throw err}
                Thread.sleep(forTimeInterval:0.00005)
            }
            throw err
        }
        let source:JointExchange.Call={
            var x=[UInt64](repeating:0,count:words)
            PXIeAnnounceTest(a+5,position)
            let opened=now()
            PXIeAnnounceTest(a,opened)
            try wait(a,opened)
            x[11]=UInt64(events)
            x[17]=opened
            x[18]=now()
            Thread.sleep(forTimeInterval:0.001)
            if partial {
                x[52]=now()
                PXIeAnnounceTest(a+4,disposition)
                try wait(a+4,disposition)
                x[60]=now()
                x[61]=1
            }
            x[20]=now()
            let off=now()
            x[21]=off
            x[53]=opened
            x[54]=off
            if !partial {PXIeAnnounceTest(a+4,disposition)}
            PXIeAnnounceTest(a+1,off)
            try wait(a+1,off)
            x[22]=fault == .earlySource ? opened:now()
            x[23]=now()
            if !partial {journal.grant(0);x[24]=now();x[25]=now()}
            return x
        }
        let receivers:[JointExchange.Call]=(1..<count).map {i in
            let b=tickets[i],bad=i==last
            return {
                var y=[UInt64](repeating:0,count:words)
                if bad && fault == .early {throw err}
                PXIeAnnounceTest(b+5,bad && fault == .notice ? position^1:position)
                if bad && fault == .park {PXIeAnnounceTest(b+3,now())}
                let prep=now()
                PXIeAnnounceTest(b+2,prep)
                try wait(b+2,prep)
                let warm=now(),armed=now()
                if bad && fault == .arm {PXIeCancel(b)}
                PXIeAnnounceTest(b,armed)
                try wait(b,armed)
                y[11]=UInt64(events)
                y[24]=now()
                y[64]=armed
                y[66]=now()
                y[67]=now()
                if partial {
                    guard PXIeWaiting(a+1)==0 else {throw err}
                    y[62]=now()
                    y[63]=now()
                }
                y[77]=now()
                PXIeAnnounceTest(b+4,bad && fault == .count ? disposition+1:disposition)
                PXIeAnnounceTest(b+1,bad && fault == .changed ? armed+1:armed)
                try wait(b+1,armed)
                y[78]=bad && fault == .overlap ? PXIeWaiting(a+1):now()
                if !partial || (bad && fault == .partialDMA) {
                    journal.grant(i)
                    y[75]=now()
                    Thread.sleep(forTimeInterval:0.0001)
                    y[76]=now()
                }
                y[28]=now()
                journal.post(i,bad && fault == .corrupt ? Array(y.prefix(9)):y)
                let closed=now()
                if bad && fault == .close {PXIeCancel(b+3)}
                PXIeAnnounceTest(b+3,closed)
                try wait(b+3,closed)
                y[89]=prep
                y[90]=warm
                y[91]=closed
                y[92]=now()
                y[93]=now()
                if bad && fault == .final {y[72]=1}
                return y
            }
        }
        do {
            let rows=try JointExchange.runFixedGroup(tickets,slots:slots,calls:[source]+receivers,
                preview:journal.read,validateReceiver:{i,y in
                    guard y==journal.read(i),i != last || fault != .preview else {throw err}
                },cancelled:{fault == .cancel && PXIeWaiting(a)>0})
            precondition(fault == .none && rows.count==count && rows.allSatisfy {$0[11]==events})
            precondition(journal.grants==(partial ? [] : Array(1..<count)+[0]))
        } catch {
            precondition(fault != .none,"\(error) at \(count) devices \(slots) slots \(events) events")
            if fault != .earlySource && fault != .final {precondition(!journal.grants.contains(0))}
            if [.alias,.stale,.notice,.park,.early,.cancel,.arm,.changed,.count].contains(fault) {
                precondition(journal.grants.isEmpty)
            }
        }
    }
    static func main() {
        for n in [2,3,5,9] {
            for depth in [2,4,8,16] {
                for count in [0,depth-1,depth] {simulate(n,depth,count)}
            }
        }
        for fault in Fault.allCases where fault != .none {
            simulate(4,4,fault == .partialDMA ? 3:4,fault)
        }
        print("Shared Buffer: 2/3/5/9 modules, 48 handoffs, \(Fault.allCases.count-1) faults and ordered DMA passed")
    }
}
