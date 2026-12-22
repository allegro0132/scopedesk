import Foundation

enum StartTransferTest {
    enum Fault:Error {case interrupted}
    enum Damage {case exit,abandon,future,expired,jump,cancel,short,wrong}
    static func exercise(_ words:[[UInt64]],analog:Bool,
                         matches:([[UInt64]],[[UInt64]]) -> Bool) throws -> Int {
        let base=analog ? 48:2
        let size=Int(PXIeBarrierBytes)/MemoryLayout<PXIeBarrier>.stride
        let region=JointExchange.Ticket.allocate(capacity:2*size)
        region.initialize(repeating:PXIeBarrier(),count:2*size)
        defer {
            region.deinitialize(count:2*size)
            region.deallocate()
        }
        let pages=[region,region+size]
        func clean() {region.update(repeating:PXIeBarrier(),count:2*size)}
        let steps=[Int(PXIeLaunchSteps),Int(analog ? PXIeGateListenSteps:PXIeLaunchListenSteps)]
        let time=words.map{$0[analog ? 63:31]}.max()!
        func now() -> UInt64 {
            if !analog {return time}
            // First setup on B may precede the last gate by >320 ms.
            // Only announced, valid tickets advance this virtual clock.
            var active=words[0][58]
            for i in 0...1 {
                for j in 0..<steps[i] {
                    let stamp=words[i][base+2*j]
                    if PXIeWaiting(pages[i]+j)==stamp {active=max(active,stamp)}
                }
            }
            return active
        }
        let stop=UInt64.max
        var trials=0
        func calls(_ who:Int,_ when:Int,_ fault:Damage?) -> [JointExchange.Call] {
            (0...1).map { i in
                {
                    let w=words[i],own=pages[i],other=pages[1-i]
                    for s in 0..<steps[i] {
                        let damage=who==i && when==s ? fault:nil
                        if damage == .exit { throw Fault.interrupted }
                        if damage == .abandon {return Array(w.prefix(16))}
                        var ticket=w[base+s*2]
                        if damage == .future {ticket=time+1}
                        if damage == .expired {ticket=1}
                        if damage == .jump {PXIeAnnounceTest(own+s+1,ticket)}
                        if damage == .cancel {PXIeCancel(own+s)}
                        PXIeAnnounceTest(own+s,ticket)
                        let deadline=DispatchTime.now()+DispatchTimeInterval.milliseconds(600)
                        var release:UInt64=0
                        repeat {
                            release=PXIeReleased(own+s)
                            if release != 0 {break}
                            Thread.sleep(forTimeInterval:0.00003)
                        } while DispatchTime.now()<deadline
                        guard release==ticket && release != stop else {throw Fault.interrupted}
                        // A starts driving after B has selected. B then arms
                        // after A has waited. A releases the line last.
                        let dependency=(analog ? [[0,1,2,3,3],[1,2,3,4]]:[[0,1,1,2,2],[1,2,4]])[i][s]
                        guard PXIeWaiting(other+dependency)==words[1-i][base+2*dependency] else {
                            throw Fault.interrupted
                        }
                    }
                    var reply=Array(w.prefix(16))
                    if who==i && fault == .short {reply.removeLast()}
                    if who==i && fault == .wrong {reply[1]^=1}
                    return reply
                }
            }
        }
        func run(_ who:Int = -1,_ when:Int = -1,_ what:Damage?=nil) throws -> LaunchExchange.Completed {
            clean()
            trials+=1
            return try LaunchExchange.run(pages,perform:calls(who,when,what),analog:analog,now:now)
        }
        let start=try run()
        precondition(matches(start.offered,start.replies))
        for i in 0...1 {
            for j in 0..<steps[i] {
                precondition(PXIeWaiting(pages[i]+j)==words[i][base+j*2])
                precondition(PXIeReleased(pages[i]+j)==words[i][base+j*2])
            }
        }
        for i in 0...1 {
            for j in 0..<steps[i] {
                for damage:Damage in [.exit,.abandon,.future,.expired,.jump,.cancel] {
                    precondition((try? run(i,j,damage))==nil,"accepted \(i) gate \(j) \(damage)")
                    precondition(PXIeReleased(pages[i]+j)==stop)
                }
            }
            precondition((try? run(i,0,.short))==nil)
            let mismatch=try run(i,0,.wrong)
            precondition(!matches(mismatch.offered,mismatch.replies))
        }
        let unexpected:[JointExchange.Call]=[{fatalError("unsafe A")},{fatalError("unsafe B")}]
        clean()
        for x in [[],[region],[region,region],[region,region+size-1],pages+[region]] {
            precondition((try? LaunchExchange.run(x,perform:unexpected,analog:analog))==nil)
            trials+=1
        }
        precondition((try? LaunchExchange.run(pages,perform:[unexpected[0]],analog:analog))==nil)
        for p in pages {
            for i in 0...PXIeLaunchSteps {
                clean()
                PXIeAnnounceTest(p+i,123)
                precondition((try? LaunchExchange.run(pages,perform:unexpected,analog:analog))==nil)
                clean()
                PXIeCancel(p+i)
                precondition((try? LaunchExchange.run(pages,perform:unexpected,analog:analog))==nil)
                trials+=2
            }
        }
        let later=try run()
        precondition(matches(later.offered,later.replies))
        return trials+1
    }
}
