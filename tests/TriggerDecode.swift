import Foundation
@main struct TriggerDecode {
    static func main() throws {
        var rows=[[UInt64]]()
        for _ in 0..<3 {
            guard let line=readLine() else { fatalError("missing trigger report") }
            rows.append(line.split(separator:" ").map { UInt64($0)! })
        }
        func read() throws -> TriggerWait {
            try TriggerWait(card:"A",id:"0x123",path:rows[0],control:rows[1],trace:rows[2])
        }
        let result=try read()
        precondition(result.verified && result.positions.count==4 && result.readbackConfirmed)
        precondition(!result.sharedTriggerVerified && !result.busMasterRequested)
        var trials=0
        for (row,index,mask) in [(0,0,1 as UInt64),(0,1,1),(0,2,1<<32),(0,3,0x800),
                (0,3,1<<32),(0,4,1),(0,5,1<<32),(0,6,256),(0,7,1),(0,8,1<<31),
                (0,9,1<<60),(0,12,1),(1,0,1),(1,1,1),(1,2,1),(1,4,1),(1,7,1),(1,9,1),
                (1,11,1),(1,14,1),(1,15,8),(2,0,1),(2,3,1),(2,5,1<<32),(2,8,1),
                (2,10,1),(2,13,1),(2,14,1),(2,15,1)] {
            rows[row][index]^=mask
            let bad=try read()
            precondition(!bad.verified,"accepted modified \(row)/\(index)")
            rows[row][index]^=mask
            trials+=1
        }
        for i in 1...5 { rows[0][i]=i==5 ? 4<<32 : 0 }
        let unconfirmed=try read()
        precondition(unconfirmed.verified && !unconfirmed.readbackConfirmed)
        for (before,during,after,ok) in [(2,2,2,true),(0,2,0,false),(2,0,2,false),
                                          (2,0x10108,0x4000,true),(2,2,0,false),(3,3,3,false),
                                          (2,0x3c077,0x3c076,true),(0,0x3c077,0x3c076,false),
                                          (2,0x3c075,0x3c076,false),(2,0x3c076,0x3c07e,false)] {
            rows[0][1]=UInt64(before)<<32
            rows[0][3]=UInt64(during)
            rows[0][4]=UInt64(after)<<32
            let e=try read()
            precondition(e.verified==ok && !e.readbackConfirmed)
        }
        print("Swift trigger: \(trials) altered reports rejected, silent readback marked unconfirmed")
    }
}
