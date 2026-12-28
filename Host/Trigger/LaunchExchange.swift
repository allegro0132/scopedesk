import Foundation

/// Ordered host acknowledgements. Every gate is consumed exactly once and
/// all calls finish before either page can be unmapped, including on error.
enum LaunchExchange {
    typealias Page=JointExchange.Ticket
    struct Completed {
        let offered:[[UInt64]]
        let replies:[[UInt64]]

    }

    static func run(_ pages:[Page],perform:[JointExchange.Call],
                    analog:Bool=false,now:()->UInt64=JointExchange.now) throws -> Completed {
        let failure=StartProof.invalid
        guard pages.count==2,perform.count==2 else { throw failure }
        let p=UInt(bitPattern:pages[0]),q=UInt(bitPattern:pages[1])
        guard max(p,q)-min(p,q)>=UInt(PXIeBarrierBytes),
              pages.allSatisfy({JointExchange.fresh($0,fixed:true)}) else {throw failure}
        let jobs=perform.map{JointExchange.Worker($0)}
        var finished=false
        defer {
            if !finished {
                for p in pages {for i in 0..<PXIeLaunchSteps {PXIeCancel(p+i)}}
                for j in jobs {j.finish()}
            }
        }
        guard jobs.allSatisfy({$0.prepare()}) else {throw failure}
        for worker in jobs {worker.begin()}
        let offered=try drive(pages,jobs:jobs,analog:analog,now:now)
        for job in jobs {job.finish()}
        let replies=try jobs.map{try $0.value()}
        guard stable(pages,offered:offered,analog:analog),replies.allSatisfy({$0.count==16}) else {throw failure}
        finished=true
        return Completed(offered:offered,replies:replies)
    }

    // Keep the stream RPCs alive after the last gate. The caller
    // still owns cancellation, joining and unmapping on every path.
    static func drive(_ pages:[Page],jobs:[JointExchange.Worker],
                      analog:Bool=false,now:()->UInt64) throws -> [[UInt64]] {
        let failure=StartProof.invalid
        guard (2...256).contains(pages.count),jobs.count==pages.count else {throw failure}
        let listeners=pages.indices.dropFirst()
        var offered=Array(repeating:Array(repeating:UInt64(0),count:PXIeLaunchSteps),count:pages.count)
        var next=Array(repeating:0,count:pages.count)
        let count=[Int(PXIeLaunchSteps)]+Array(repeating:Int(analog ? PXIeGateListenSteps:PXIeLaunchListenSteps),
                                                count:listeners.count)
        let setup=analog ? PXIeGateSetupUS:PXIeLaunchSetupUS
        let active=analog ? PXIeGateDeadlineUS:PXIeLaunchDeadlineUS
        func inspect() throws {
            for i in pages.indices {
                if jobs[i].ended && next[i]<count[i] {
                    _=try jobs[i].value()
                    throw failure
                }
                let base=pages[i]
                for j in 0...PXIeLaunchSteps {
                    let a=PXIeWaiting(base+j),b=PXIeReleased(base+j)
                    if j<next[i] {
                        guard a==offered[i][j],b==a else {throw failure}
                    } else if j==next[i] && j<count[i] {
                        guard b==0,offered[i][j]==0 || a==offered[i][j] else {throw failure}
                        if a>0 {
                            let current=now()
                            guard current>=a,current-a<UInt64(j==0 ? setup:active),
                                  j==0 || a>=offered[i][j-1] else {throw failure}
                            offered[i][j]=a
                        }
                    } else if a != 0 || b != 0 {throw failure}
                }
            }
        }
        func wait(_ i:Int,_ j:Int) throws {
            let deadline=DispatchTime.now()+DispatchTimeInterval.microseconds(j==0 ? 500_000:active+5_000)
            while DispatchTime.now()<deadline {
                try inspect()
                if offered[i][j]>0 {return}
                Thread.sleep(forTimeInterval:0.00006)
            }
            throw ScopeError("Group start trigger timed out")
        }
        func release(_ i:Int,_ j:Int) throws {
            try inspect()
            guard next[i]==j,offered[i][j]>0,PXIeAnswer(pages[i]+j,offered[i][j])==1 else {throw failure}
            next[i]+=1
        }
        // Each barrier covers the entire fan-out. No pulse is allowed
        // until *every* listener has armed and observed the idle line.
        for i in pages.indices {try wait(i,0)}
        try release(0,0)
        try wait(0,1)
        for i in listeners {try release(i,0)}
        for i in listeners {try wait(i,1)}
        try release(0,1)
        try wait(0,2)
        for i in listeners {try release(i,1)}
        if analog {for i in listeners {try wait(i,2)}}
        try release(0,2)
        try wait(0,3)
        if analog {for i in listeners {try release(i,2)}}
        for i in listeners {try wait(i,count[i]-1)}
        try release(0,3)
        try wait(0,4)
        for i in listeners {try release(i,count[i]-1)}
        try release(0,4)
        try inspect()
        guard next==count,stable(pages,offered:offered,analog:analog) else {throw failure}
        return offered
    }

    static func stable(_ pages:[Page],offered:[[UInt64]],analog:Bool=false) -> Bool {
        guard (2...256).contains(pages.count),offered.count==pages.count else {return false}
        for i in pages.indices {
            guard offered[i].count==PXIeLaunchSteps else {return false}
            for j in 0...PXIeLaunchSteps {
                let value=j==PXIeLaunchSteps ? 0:offered[i][j]
                guard (value != 0)==(j<(i==0 ? PXIeLaunchSteps:analog ? PXIeGateListenSteps:PXIeLaunchListenSteps)),
                      PXIeWaiting(pages[i]+j)==value,PXIeReleased(pages[i]+j)==value else {return false}
            }
        }
        return true
    }
}
