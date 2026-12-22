import Foundation

@main enum SenseTest {
    static func main() throws {
        let bytes=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        var cursor=0
        func take(_ n:Int) -> [UInt64] {
            defer {cursor+=8*n}
            return bytes.withUnsafeBytes { (b:UnsafeRawBufferPointer) -> [UInt64] in
                (0..<n).map{ b.loadUnaligned(fromByteOffset:cursor+8*$0,as:UInt64.self) }
            }
        }
        let header=take(16)
        let table=try CalibrationReport(card:"A",entry:456,meta:header) { _,n in take(n/8) }
        let base=TomicProfile(table,card:"A",registryID:"0x1c8")!
        var examples=[SenseReport]()
        var failures=0
        let cases=TomicFrontPreset.bands.flatMap { band in TomicProfile.testRanges.map { ($0,band) } }
        for (span,band) in cases {
            let profile=base.forTest(span,bandMHz:band)!
            let wait=span==50000 ? 194900:195100
            let idle=span==50000 ? 34900:span==20000 ? 35100:59100
            precondition(SenseReport.validBudget(span,29,wait) && SenseReport.validBudget(span,21,idle))
            precondition(!SenseReport.validBudget(span,27,wait) && !SenseReport.validBudget(span,21,idle-1))
            let choices=SenseChoice.choices(rangeMV:span)
            precondition(choices.count==(span==50 ? 64:[100,500].contains(span) ? 128:248) &&
                         Set(choices.map(\.arguments)).count==choices.count)
            precondition(SenseChoice.choices(rangeMV:span,version:123)==(span<1000 || span>=20000 ? []:Array(choices.prefix(32))))
            if span>=20000 {
                precondition(SenseChoice.choices(rangeMV:span,version:134).isEmpty)
                precondition(SenseChoice.choices(rangeMV:span,version:135)==choices)
            }
            if span<1000 {precondition(SenseChoice.choices(rangeMV:span,version:125).isEmpty)}
            let step=SenseChoice.gridStep(span)
            precondition(choices.count==8*(1+30/step))
            if span==50 {
                precondition(SenseChoice.choices(rangeMV:span,version:129).isEmpty)
                precondition(Set(choices.map{abs($0.levelMV)})==Set((5...12).map(Double.init)))
                precondition(SenseChoice.standard("A",rangeMV:span)?.levelMV==8 &&
                             SenseChoice.standard("B",rangeMV:span)?.key==355)
            }
            for (index,c) in choices.enumerated() {
                let raw=take(PXIeSenseWords)
                precondition(SenseChoice.decode(c.arguments,rangeMV:span)==c)
                precondition(SenseChoice.decode(c.arguments+["1"],rangeMV:span)==nil)
                let r=try SenseReport.decode(raw,profile:profile,choice:c)
                examples.append(r)
                let copy=try JSONDecoder().decode(SenseReport.self,from:JSONEncoder().encode(r))
                var p=r.fields
                p.merge(["AnalogRangeMV":span,"AnalogBandwidthMHz":band,"SenseRXBefore":2,"SenseRXActive":0x3c076,
                         "SenseRXAfter":0x3c076,"SenseReads":263,"SenseWrites":185]) { _,n in n }
                precondition(r==copy && r.verified(profile,choice:c,probe:p))
                precondition(r.fields["SenseRangeMV"]==span)
                if profile.testPresetField != span {
                    var encoded=p
                    encoded["SenseRangeMV"]=profile.testPresetField
                    precondition(!r.verified(profile,choice:c,probe:encoded))
                }
                precondition(r.points.count==6 && r.points.last!.us>=10000 && r.offsetDAC.count==2)
                precondition(abs((r.rising ? r.highMV:r.lowMV)-Double(c.levelMV))<=Double(span)*0.0007)
                precondition(!r.verified(profile,choice:choices[(index+1)%choices.count],probe:p))
                for key in p.keys {
                    var bad=p
                    bad.removeValue(forKey:key)
                    precondition(!r.verified(profile,choice:c,probe:bad))
                    failures+=1
                }
                var invalid=[[UInt64]]()
                for i in raw.indices {
                    var bad=raw
                    bad[i] = .max
                    invalid.append(bad)
                }
                invalid+=[Array(raw.dropLast()),Array(raw.dropFirst()),raw+[0]]
                for i in 8...13 {
                    var bad=raw
                    bad[i]&=0xffffffff00000000
                    invalid.append(bad)
                    bad=raw
                    bad[14+(i-8)/3]|=UInt64(0x100)<<(16*((i-8)%3))
                    invalid.append(bad)
                }
                for bad in invalid {
                    precondition((try? SenseReport.decode(bad,profile:profile,choice:c))==nil)
                    failures+=1
                }
            }
        }
        precondition(cursor==bytes.count && SenseChoice.choices(rangeMV:0).isEmpty)
        if CommandLine.arguments.count==3 {
            struct Fixture:Encodable {
                let table:CalibrationReport
                let examples:[SenseReport]
                let origin="fixture"
            }
            let output=try JSONEncoder().encode(Fixture(table:table,examples:examples))
            try output.write(to:URL(fileURLWithPath:CommandLine.arguments[2]),options:.withoutOverwriting)
        }
        print("Centered comparator: 6168 C++ to Swift records and",failures,"invalid report cases passed")
    }
}
