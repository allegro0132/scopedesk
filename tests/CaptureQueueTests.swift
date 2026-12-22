import Foundation

@main
struct QueueTests {
    static func rejected<T>(_ f: () throws -> T) {
        do { _ = try f(); fatalError("unexpected success") } catch is ScopeError {} catch { fatalError("\(error)") }
    }
    static func epoch(_ skew: UInt64 = 1, line: String = "PXI_TRIG0") -> CaptureEpoch {
        CaptureEpoch(id:17,lockedBoards:["A","B"],triggerLine:line,ticksPerSecond:10_000_000_000,
                     phaseCorrection:["A":0,"B":-3],maxSkewTicks:skew)
    }
    static func main() throws {
        var settings = ScopeSettings.preset(.finite)
        settings.samples = 262_177
        settings.records = 11
        settings.channels["B1"]!.enabled = false
        let plan = try settings.plan()
        var q = try CaptureQueue(plan:plan,epoch:epoch())
        rejected {try CaptureQueue(plan:plan,epoch:epoch(4))}
        rejected {try CaptureQueue(plan:plan,epoch:epoch(line:"PXI_TRIG3"))}
        var partial = false
        for seq in 0..<22 {
            let i=seq/2, n=seq%2==0 ? 262144 : 33
            for card in (seq%2==0 ? ["A","B"] : ["B","A"]) {
                let p = CapturePart(board:card,epochID:17,sequence:UInt64(seq),record:i,
                                    offset:n==33 ? 262144 : 0, points:n,
                                    triggerTick:UInt64(1000000*i+(card=="A" ? 10:14)),
                                    referenceLocked:true,end:seq==21,
                                    bytes:Data(repeating:UInt8(i),count:n*(card=="A" ? 4:2)))
                try q.accept(p)
                if let block = try q.take() {
                    precondition(partial && block.points==n && block.sequence==UInt64(seq) && block.record==i)
                    let twice=try q.take()
                    precondition(twice==nil)
                    try q.commit(block.sequence)
                }
                partial.toggle()
            }
        }
        try q.finish()
        precondition(q.state == .complete && q.recordsCompleted==11 && q.payloadBytes==plan.payloadBytes)
        var stream = ScopeSettings.preset(.continuous)
        stream.samples=1024
        stream.stream.ringDepth=4
        let streamPlan=try stream.plan()
        func part(_ board:String, _ seq:UInt64=0, _ n:Int=1024, _ end:Bool=false, epoch:UInt64=17,
                  locked:Bool=true, tick:UInt64?=nil, trim:Int=0, offset:UInt64?=nil) -> CapturePart {
            CapturePart(board:board,epochID:epoch,sequence:seq,record:0,offset:offset ?? seq*1024,points:n,
                        triggerTick:tick ?? (board=="A" ? 100:103), referenceLocked:locked,end:end,
                        bytes:Data(repeating:7,count:n*4-trim))
        }
        func receiver() throws -> CaptureQueue {try CaptureQueue(plan:streamPlan,epoch:epoch())}
        var data=try receiver()
        for k in 0..<2000 {
            let n=UInt64(4*k)
            for j in 0...3 {try data.accept(part("B",n+UInt64(j)))}
            for j in 0...3 {try data.accept(part("A",n+UInt64(j)))}
            for _ in 0...3 {
                guard let block=try data.take() else { fatalError("missing block") }
                try data.commit(block.sequence)
            }
        }
        try data.accept(part("A",8000,5,true))
        try data.accept(part("B",8000,5,true))
        precondition(data.state == .draining)
        let tail=try data.take()!
        try data.commit(tail.sequence)
        try data.finish()
        precondition(data.payloadBytes==(8000*1024+5)*8 && data.peakSlots==4 && data.recordsCompleted==1)
        for invalid in [part("B",1),part("A"),part("B",0,1023),part("B",0,1023,true),
                        part("B",epoch:18),part("B",locked:false),part("B",tick:107),
                        part("B",tick:0),part("B",trim:1),part("Z"),part("B",offset:5)] {
            var bad=try receiver()
            try bad.accept(part("A"))
            rejected {try bad.accept(invalid)}
            rejected {try bad.accept(part("B"))}
            rejected {try bad.take()}
            rejected {try bad.finish()}
        }
        var stalled=try receiver()
        try stalled.accept(part("A"))
        try stalled.accept(part("B"))
        let pending=try stalled.take()!
        for i in 1...3 {try stalled.accept(part("A",UInt64(i)))}
        rejected {try stalled.accept(part("A",4))}
        rejected {try stalled.commit(pending.sequence)}
        precondition(stalled.payloadBytes==0)
        var empty=try receiver()
        rejected {try empty.finish()}
        var fail=try receiver()
        try fail.accept(part("A"))
        try fail.accept(part("B"))
        _ = try fail.take()
        fail.abort("write error")
        rejected {try fail.commit(0)}
        precondition(fail.state == .failed("write error"))
        print("Receive queue: 11 finite records, 8,001 stream blocks, tail, skew, overflow, stop and stale data checks passed")
    }
}
