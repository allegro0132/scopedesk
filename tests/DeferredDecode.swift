import Foundation

@main struct DeferredDecode {
    static func main() throws {
        var rows=[[UInt64]]()
        for _ in 0..<6 {
            guard let line=readLine() else {fatalError("missing delayed capture report")}
            rows.append(line.split(separator:" ").map { UInt64($0)! })
        }
        func read() throws -> TimedReport {
            let record=try FiniteRecord(card:"A",id:"0x123",meta:rows[3],trace:rows[4],progress:rows[5])
            let events=try DMAEvents(card:"A",id:"0x123",link:rows[0],details:rows[1],trace:rows[2])
            return try TimedReport(record:record,events:events)
        }
        let original=try read()
        precondition(original.verified && original.events.deferred==true && original.events.zeroCreditChecks==4 && original.events.statusAtCompletion==0xc03 && original.events.preArmCount==40)
        precondition(original.events.segments[1].referenceSpacing=="578" && original.events.preArmCredit==0)
        for (row,i,bit) in [(2,11,16),(2,11,17),(2,11,19),(2,11,31),(2,11,32),(2,11,0),(2,12,6),(2,12,0),(2,15,8),(2,15,44),(1,8,32),
                            (1,7,0),(1,7,55),(3,10,6),(3,11,0),(3,9,0),(4,15,0)] {
            rows[row][i]^=1<<bit
            let altered=try? read()
            precondition(altered?.verified != true,"accepted modified \(row)/\(i)")
            rows[row][i]^=1<<bit
        }
        print(String(decoding:try JSONEncoder().encode(original),as:UTF8.self))
    }
}

