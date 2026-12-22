import Foundation

@main enum ComparatorTests {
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
            offset=0
            var meta=take(16)
            let id=UInt64(456+i),name=i==0 ? "A":"B"
            meta[1]=id
            let t=try CalibrationReport(card:name,entry:id,meta:meta) {_,n in take(n/8)}
            tables.append(t)
            profiles.append(TomicProfile(t,card:name,registryID:t.registryID)!.forTest(1000,bandMHz:20)!)
        }
        var reports=[ComparatorStart](),rejected=0
        while offset<file.count {
            let raw=take(48),board=Int(raw[1])-456
            let profile=profiles[board],choice=FullTriggerChoice(key:Int(raw[2]&0xffff))!
            let r=try ComparatorStart.decode(raw,profile:profile,choice:choice)
            reports.append(r)
            let row=r.published
            precondition(r.verified(profile,probe:row) && row.count==22 && r.input==board)
            precondition(r.started==(raw[0]>>32==PXIeComparatorMoved))
            precondition(r.cursorBytes.prefix(6).allSatisfy{$0==0})
            let copy=try JSONDecoder().decode(ComparatorStart.self,from:JSONEncoder().encode(r))
            precondition(copy==r)
            for key in row.keys {
                var bad=row
                bad.removeValue(forKey:key)
                precondition(!r.verified(profile,probe:bad))
                rejected+=1
            }
            func reject(_ wire:[UInt64],_ p:TomicProfile,_ t:FullTriggerChoice) {
                guard (try? ComparatorStart.decode(wire,profile:p,choice:t))==nil
                else {fatalError("Bad comparator receipt accepted \(reports.count) \(wire)")}
                rejected+=1
            }
            reject(raw,profiles[1-board],choice)
            reject(raw,TomicProfile(tables[board],card:r.card,registryID:r.registryID)!.forTest(1000,bandMHz:175)!,choice)
            reject(raw,profile,FullTriggerChoice(key:r.key%68+1)!)
            reject(Array(raw.dropLast()),profile,choice)
            precondition(raw[11]==0x2014800020000 && raw[12]==0x400000020048)
            let active=Int(raw[9]&0xffff_ffff)
            let expected=(0..<9).map{i in i<6 || active==0x20148 ? active:active^1}
            precondition(r.selectorStatus==expected)
            for j in 25..<34 {
                for mask in [UInt64(1)<<24, UInt64(1)<<6] {
                    var broken=raw
                    broken[j]^=mask
                    reject(broken,profile,choice)
                }
            }
            var legacy=raw
            legacy[11]=0x1014800010000
            legacy[12]=0x400000010048
            reject(legacy,profile,choice)
            for previous in [0x10148,0x148] {
                var other=raw
                other[9]=(raw[9]&0xffff_ffff_0000_0000)|UInt64(previous)
                reject(other,profile,choice)
            }
            for i in raw.indices {
                var changed=raw
                changed[i] = .max
                reject(changed,profile,choice)
            }
            for i in 16...21 {
                var early=raw
                early[i]|=64<<32
                early[i+9]=early[i+9]-2+5
                reject(early,profile,choice)
            }
            if raw[9]&0xffff_ffff==0x47 {
                for (i,x) in [(8,0),(8,0x4000),(9,0x45),(9,0x48),(10,2),(10,0x4000),(10,0x47)] {
                    var invalid=raw
                    invalid[i]=invalid[i]&0xffffffff00000000 | UInt64(x)
                    reject(invalid,profile,choice)
                }
            }
            var bad=raw
            bad[35]=(raw[35]&0xffff_ffff)*0x100000001
            reject(bad,profile,choice)
            bad=raw
            bad[3]=raw[3]<<32|raw[3]>>32
            reject(bad,profile,choice)
        }
        precondition(reports.count==282 && reports.filter({$0.words[9]&0xffff_ffff==0x47}).count==8 && Set(reports.map(\.key)).count==68)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        try encoder.encode(reports).write(to:URL(fileURLWithPath:args[2]))
        try encoder.encode(tables).write(to:URL(fileURLWithPath:args[3]))
        print("Comparator start: \(reports.count) receipts, \(rejected) rejected changes, 68 calibrated levels and polarities")
    }
}
