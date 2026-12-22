import Foundation

@main struct RoutedReadout {
    struct Item:Encodable {
        let burst: ReferenceBurst
        let events:DMAEvents
        let windows:[CrossWindow]
    }
    static func main() throws {
        var pair=[Item]()
        for (card,id) in [("B","0x234"),("A","0x123"),("B","0x234")] {
            var rows=[[UInt64]]()
            for _ in 0..<7 {
                guard let row=readLine() else {fatalError("no routed data")}
                rows.append(row.split(separator:" ").map { UInt64($0)! })
            }
            func read() throws -> Item {
                let burst=try ReferenceBurst(card:card,id:id,path:rows[0],control:rows[1],trace:rows[2],times:rows[3],eventDMA:true)
                let events=try DMAEvents(card:card,id:id,link:rows[4],details:rows[5],trace:rows[6],routed:true)
                guard events.verified && burst.verified && burst.busMasterRequested &&
                    events.zeroCreditChecks==4 && events.statusAtCompletion==0xc03 else {throw ScopeError("invalid test result")}
                return try Item(burst:burst,events:events,windows:CrossTiming.positions(burst,events.segments))
            }
            let value=try read()
            precondition(value.windows[0].seekBytes==95991808 && value.windows[1].seekBytes==89591808)
            pair.append(value)
            for (i,j,bit) in [(0,7,32),(0,7,33),(1,2,32),(4,2,32),(4,0,1),(5,7,1),(5,14,1),
                              (6,0,61),(6,1,61),(6,2,1),(6,5,1),(6,7,30),(6,11,19),(6,15,8)] {
                rows[i][j]^=1<<bit
                precondition((try? read())==nil)
                rows[i][j]^=1<<bit
            }
        }
        let gated=pair[2], a=pair[1], wait=gated.burst.times[0]
        let joint=ReferenceTrial(a.burst,gated.burst,wait,[],gated.events,a.events,joint:true)
        precondition(joint.verified && joint.timing?.intervalDifferenceBMinusA==0)
        precondition(!ReferenceTrial(a.burst,pair[0].burst,wait,[],pair[0].events,a.events,joint:true).verified)
        precondition(!ReferenceTrial(a.burst,gated.burst,wait,[],gated.events,a.events).verified)
        precondition(!ReferenceTrial(a.burst,gated.burst,wait+1,[],gated.events,a.events,joint:true).verified)
        precondition(!ReferenceTrial(a.burst,gated.burst,wait,[],a.events,gated.events,joint:true).verified)
        for idx in 13...15 {
            var u=gated.burst.times
            u[idx]=0
            let b=try ReferenceBurst(card:"B",id:"0x234",path:gated.burst.path,control:gated.burst.control,
                                     trace:gated.burst.trace,times:u,eventDMA:true)
            precondition(!b.verified)
        }
        if CommandLine.arguments.contains("--joint") {
            print(String(decoding:try JSONEncoder().encode(joint),as:UTF8.self))
        } else {
            print(String(decoding:try JSONEncoder().encode(Array(pair.prefix(2))),as:UTF8.self))
        }
    }
}
