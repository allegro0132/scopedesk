import Foundation

@main enum JointGateTests {
    static func main() throws {
        let args=CommandLine.arguments
        let file=try Data(contentsOf:URL(fileURLWithPath:args[1]))
        var offset=0
        func take(_ n:Int) -> [UInt64] {
            defer {offset+=n*8}
            return file.withUnsafeBytes { (b:UnsafeRawBufferPointer) in
                (0..<n).map {b.loadUnaligned(fromByteOffset:offset+8*$0,as:UInt64.self)}
            }
        }
        var tables=[CalibrationReport](),profiles=[TomicProfile]()
        for i in 0...1 {
            let meta=take(16),id=UInt64(456+i),name=i==0 ? "A":"B"
            let t=try CalibrationReport(card:name,entry:id,meta:meta) {_,n in take(n/8)}
            tables.append(t)
            profiles.append(TomicProfile(t,card:name,registryID:t.registryID)!.forTest(1000,bandMHz:20)!)
        }
        var reports=[JointGate](),rejected=0,sessions=0
        while offset<file.count {
            let raw=[take(64),take(64)]
            let choice=FullTriggerChoice(key:reports.count/4+1)!
            let r=try JointGate.checked(raw,profiles:profiles,choice:choice)
            let rows=r.cards.map(\.published)
            let waiting=raw.map{v in (0..<5).map{v[48+2*$0]}}
            let replies=raw.map{Array($0.prefix(16))}
            precondition(r.verified(profiles,rows:rows) && rows.allSatisfy{$0.count==27})
            precondition(r.started==(reports.count%4>=2) && r.waveformBytes==0 && !r.phaseVerified)
            precondition(r.matches(offered:waiting,replies:replies))
            precondition(!r.matches(offered:waiting.reversed(),replies:replies))
            precondition(!r.matches(offered:waiting,replies:replies.reversed()))
            let copy=try JSONDecoder().decode(JointGate.self,from:JSONEncoder().encode(r))
            precondition(copy==r)
            func reject(_ wire:[[UInt64]],_ p:[TomicProfile],_ t:FullTriggerChoice) {
                guard (try? JointGate.checked(wire,profiles:p,choice:t))==nil
                else {fatalError("Bad paired comparator receipt accepted \(reports.count) \(wire)")}
                rejected+=1
            }
            reject(raw,profiles.reversed(),choice)
            reject(raw.reversed(),profiles,choice)
            reject(raw,profiles,FullTriggerChoice(key:choice.key%68+1)!)
            for i in 0...1 {
                var altered=profiles
                altered[i]=TomicProfile(tables[i],card:r.cards[i].card,registryID:r.cards[i].registryID)!.forTest(1000,bandMHz:175)!
                reject(raw,altered,choice)
                for key in rows[i].keys {
                    var bad=rows
                    bad[i].removeValue(forKey:key)
                    precondition(!r.verified(profiles,rows:bad))
                    rejected+=1
                }
                for j in raw[i].indices {
                    var bad=raw
                    bad[i][j]=UInt64.max
                    reject(bad,profiles,choice)
                }
                for delta in [UInt64(120_001),UInt64(1_000_000)] {
                    var bad=raw
                    for j in 48..<64 where bad[i][j]>0 {bad[i][j]+=delta}
                    let side=try JointGateReport.decode(bad[i],profile:profiles[i],choice:choice)
                    precondition(side.started==r.started)
                    reject(bad,profiles,choice)
                }
            }
            if reports.count%4>=2 {
                let quiet=reports[reports.count-2]
                reject([quiet.cards[0].words,raw[1]],profiles,choice)
                reject([raw[0],quiet.cards[1].words],profiles,choice)
            }
            if [0,3,130,271].contains(reports.count) {
                sessions+=try StartTransferTest.exercise(raw,analog:true,matches:r.matches)
            }
            reports.append(r)
        }
        precondition(reports.count==272 && Set(reports.map(\.key)).count==68)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        try encoder.encode(reports).write(to:URL(fileURLWithPath:args[2]))
        try encoder.encode(tables).write(to:URL(fileURLWithPath:args[3]))
        print("Shared comparator START: \(reports.count) pairs, \(rejected) rejected changes, \(sessions) ticket trials, 68 calibrated choices")
    }
}
