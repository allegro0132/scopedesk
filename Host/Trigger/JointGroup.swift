import Foundation

extension JointExchange {
    /// Fixed-input capture, source first. Every listener parks before the
    /// exporter enters its driver call. Once all modules have latched the
    /// same count we serialize event DMA, then release the source last.
    /// The driver deadlines remain fixed regardless of group size.
    static func runFixedGroup(_ tickets:[Ticket], slots:Int, calls:[Call],
                              preview:(Int) throws -> [UInt64],
                              validateReceiver:(Int,[UInt64]) throws -> Void,
                              cancelled:() -> Bool) throws -> [[UInt64]] {
        let invalid=ScopeError("Shared input handoff, event counts or timing mismatch")
        let words:Int, marker:Int
        switch slots {
        case 2: (words,marker)=(PXIeJointWords,PXIeJointInputMarker)
        case 4: (words,marker)=(PXIeJointFourWords,PXIeJointFourMarker)
        case 8: (words,marker)=(PXIeJointInputEightWords,PXIeJointInputEightMarker)
        case 16: (words,marker)=(PXIeJointInputSixteenWords,PXIeJointInputSixteenMarker)
        default: throw invalid
        }
        let target=UInt64(slots)
        let position=slots==2 ? 0:(UInt64(marker)<<32)|UInt64(PXIeStampAPI)
        let count=tickets.count
        let addresses=tickets.map {UInt(bitPattern:$0)}.sorted()
        guard (2...255).contains(count),calls.count==count,now()>0,!cancelled(),
              zip(addresses,addresses.dropFirst()).allSatisfy({$1-$0>=UInt(6*MemoryLayout<PXIeBarrier>.stride)}),
              tickets.allSatisfy({fresh($0,fixed:true)}) else {throw invalid}
        let a=tickets[0], listeners=1..<count
        var completed=false
        let workers=calls.map(Worker.init)
        defer {
            if !completed {for t in tickets {for offset in 0..<6 {PXIeCancel(t+offset)}}}
            for worker in workers {worker.finish()}
        }
        guard workers.allSatisfy({$0.prepare()}),tickets.allSatisfy({fresh($0,fixed:true)}),!cancelled()
        else {throw invalid}
        func recent(_ time:UInt64) -> Bool {
            let t=now()
            return time>0 && t>=time && t-time<30000
        }
        func active(_ range:Range<Int>) throws {
            if cancelled() {throw ScopeError("Shared input capture cancelled")}
            for i in range where workers[i].ended {
                _=try workers[i].value()
                throw invalid
            }
        }
        func wait(_ ms:Int, _ range:Range<Int>, _ condition:() -> Bool) throws {
            let deadline=DispatchTime.now() + .milliseconds(ms)
            while DispatchTime.now()<deadline {
                try active(range)
                if condition() {return}
                Thread.sleep(forTimeInterval:0.0001)
            }
            throw ScopeError("Shared input handoff timed out. Outstanding calls cancelled")
        }
        func agrees(_ t:Ticket) -> Bool {
            PXIeWaiting(t+5)==position && PXIeReleased(t+5)==0
        }
        func eq(_ t:Ticket,_ wait:UInt64=0,_ release:UInt64=0) -> Bool {
            PXIeWaiting(t)==wait && PXIeReleased(t)==release
        }
        var prepared=[UInt64](repeating:0,count:count),armed=prepared,closed=prepared
        let all=0..<count
        for i in listeners {workers[i].begin()}
        try wait(300,listeners) {listeners.allSatisfy {PXIeWaiting(tickets[$0]+2)>0}}
        func parked(_ i:Int) -> Bool {
            let b=tickets[i]
            return agrees(b) && eq(b+2,prepared[i]) && eq(b) && eq(b+1) && eq(b+3) && eq(b+4)
        }
        for i in listeners {
            prepared[i]=PXIeWaiting(tickets[i]+2)
            guard recent(prepared[i]),parked(i) else {throw invalid}
        }
        guard fresh(a,fixed:true) else {throw invalid}
        workers[0].begin()
        try wait(430,all) {PXIeWaiting(a)>0}
        let opened=PXIeWaiting(a)
        guard agrees(a),recent(opened),eq(a,opened),eq(a+1),eq(a+2),eq(a+3),eq(a+4),
              listeners.allSatisfy({parked($0) && prepared[$0]<=opened && opened-prepared[$0]<430000})
        else {throw invalid}
        for i in listeners {
            guard PXIeAnswer(tickets[i]+2,prepared[i])==1 else {throw invalid}
        }
        try wait(32,all) {listeners.allSatisfy {PXIeWaiting(tickets[$0])>0}}
        for i in listeners {
            let b=tickets[i]
            armed[i]=PXIeWaiting(b)
            guard recent(armed[i]),armed[i]>=opened,agrees(b),eq(b,armed[i]),eq(b+1),
                  eq(b+2,prepared[i],prepared[i]),eq(b+3),eq(b+4) else {throw invalid}
        }
        guard !cancelled(),agrees(a),recent(opened),eq(a+1),eq(a+4),PXIeAnswer(a,opened)==1 else {throw invalid}
        let listenerUS=UInt64(PXIeInputDefaultUS+60000)
        try wait(Int(listenerUS/1000),all) {
            PXIeWaiting(a+1)>0 || (1...target).contains(PXIeWaiting(a+4))
        }
        let ticket=PXIeWaiting(a+1),disposition=PXIeWaiting(a+4),at=now()
        let partial=(1...target).contains(disposition)
        guard (1...(target+1)).contains(disposition),eq(a+4,disposition),eq(a+1,ticket),
              eq(a,opened,opened),tickets.allSatisfy(agrees),partial ? ticket==0 : recent(ticket)
        else {throw invalid}
        for i in listeners {
            let b=tickets[i]
            guard at>=armed[i],at-armed[i]<listenerUS,partial || ticket>armed[i],
                  eq(b,armed[i]),eq(b+1),eq(b+3),eq(b+4),PXIeAnswer(b,armed[i])==1 else {throw invalid}
        }
        try wait(partial ? 8:32,all) {listeners.allSatisfy {PXIeWaiting(tickets[$0]+1)>0}}
        func stopped(_ i:Int) -> Bool {
            let b=tickets[i]
            return agrees(b) && eq(b,armed[i],armed[i]) && eq(b+2,prepared[i],prepared[i]) && eq(b+4,disposition)
        }
        guard agrees(a),eq(a,opened,opened),eq(a+1,ticket),eq(a+4,disposition),
              listeners.allSatisfy({stopped($0) && eq(tickets[$0]+1,armed[$0]) && eq(tickets[$0]+3)})
        else {throw invalid}
        if partial {
            // TX stays on until every listener has stopped at the same count.
            guard PXIeAnswer(a+4,disposition)==1 else {throw invalid}
            try wait(8,all) {PXIeWaiting(a+1)>0}
        }
        let off=PXIeWaiting(a+1),events=disposition-1
        guard !partial || off>=at, listeners.allSatisfy({off>armed[$0] && off-armed[$0]<listenerUS})
        else {throw invalid}
        var result=[[UInt64]](repeating:[],count:count)
        func intact(_ index:Int, granted:Bool=false) -> Bool {
            guard agrees(a),eq(a,opened,opened),eq(a+1,off,granted ? off:0),eq(a+2),eq(a+3),
                  eq(a+4,disposition,partial ? disposition:0) else {return false}
            return listeners.allSatisfy {i in
                stopped(i) && eq(tickets[i]+1,armed[i],i<index ? armed[i]:0) && eq(tickets[i]+3,closed[i])
            }
        }
        var previous=off
        for i in listeners {
            let b=tickets[i]
            try active(all)
            guard intact(i),recent(off),PXIeAnswer(b+1,armed[i])==1 else {throw invalid}
            try wait(32,all) {PXIeWaiting(b+3)>0}
            closed[i]=PXIeWaiting(b+3)
            guard recent(closed[i]),closed[i]>=previous,intact(i+1) else {throw invalid}
            let y=try preview(i)
            guard y.count==words,y[11]==events,y[64]==armed[i],y[66]<=y[67],y[67]<=y[77],
                  y[77]<=y[78],y[78]>=previous,y[78]<=y[28],y[28]<=closed[i],y[80..<96].allSatisfy({$0==0})
            else {throw invalid}
            if partial {
                guard armed[i]<=y[66],y[67]<=y[62],y[62]<=y[63],y[63]<=y[77],y[77]<=off,
                      y[75]==0,y[76]==0 else {throw invalid}
            } else {
                guard off<=y[66],y[62]==0,y[63]==0,y[78]<=y[75],y[75]<=y[76],y[76]<=y[28]
                else {throw invalid}
            }
            try validateReceiver(i,y)
            result[i]=y
            previous=closed[i]
        }
        try active(all)
        guard intact(count),recent(off),PXIeAnswer(a+1,off)==1 else {throw invalid}
        try wait(400,listeners) {workers[0].ended}
        let x=try workers[0].value()
        guard x.count==words,x[11]==events,x[53]==opened,x[54]==off,x[17]>=opened,
              x[20]<=off,x[21]>=off,x[22]>=previous,x[23]>=x[22],x[25]>=x[24],x[25]<=now(),
              partial ? (x[24]==0 && x[25]==0) : x[24]>=x[22],intact(count,granted:true)
        else {throw invalid}
        result[0]=x
        for i in listeners {
            let y=result[i]
            guard x[17]<=armed[i],x[18]>=armed[i],x[21]<=y[78] else {throw invalid}
            if partial {
                guard x[52]>=armed[i],x[52]<=y[66],y[77]<=x[60],x[60]<=x[20],
                      x[60]-x[52]<8000,(1...80).contains(x[61]) else {throw invalid}
            }
        }
        for i in listeners {
            guard PXIeAnswer(tickets[i]+3,closed[i])==1 else {throw invalid}
        }
        try wait(240,0..<0) {workers.allSatisfy(\.ended)}
        for i in listeners {
            let final=try workers[i].value(),y=result[i]
            guard final.count==words,final[..<80]==y[..<80],final[96...]==y[96...],
                  final[89]==prepared[i],final[90]>=opened,final[90]<=final[24],
                  final[91]==closed[i],final[92]>=x[25],final[92]>=x[23],
                  final[92]<=final[93],final[93]<=now(),stopped(i),eq(tickets[i]+3,closed[i],closed[i]),
                  eq(tickets[i]+1,armed[i],armed[i]) else {throw invalid}
            result[i]=final
        }
        completed=true
        return result
    }
}
