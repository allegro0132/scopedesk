import Foundation

@main enum SplitSweepTest {
    static func words(_ d:Data)->[UInt64] {
        d.withUnsafeBytes { b in (0..<d.count/8).map { b.loadUnaligned(fromByteOffset:8*$0,as:UInt64.self) } }
    }
    static func main() throws {
        let url=URL(fileURLWithPath:CommandLine.arguments[1])
        let input=try Data(contentsOf:url),numeric=Data(input.prefix(CalibrationReport.bytes))
        let version=Int(PXIeStampAPI)-0x51600000+5
        var meta=[UInt64](repeating:0,count:16)
        meta[0]=UInt64(PXIeStampAPI)
        meta[1]=456
        meta[3]=16384;meta[4]=UInt64(numeric.count);meta[5]=8
        meta[6]=56000;meta[7]=7;meta[8]=63;meta[9]=23
        for (i,area) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
            let sum=numeric[area].reduce(UInt16(0),{ $0 &+ UInt16($1) })
            meta[i+10]=UInt64(sum)*65537
        }
        let cal=try CalibrationReport(card:"A",entry:456,meta:meta) { n,bytes in
            let offset=(n-PXIeCalibrationFirst)*bytes
            return words(numeric[offset..<(offset+bytes)])
        }
        guard let base=TomicProfile(cal,card:"A",registryID:"0x1c8") else {fatalError()}
        let stride=128+PXIeAnalogBytes
        precondition(input.count==numeric.count+900*stride)
        let ranges=[50,100,200,500,1000,2000,5000,10000,20000,50000],bands=[20,175,300]
        var checked=0,rejected=0,keys=Set<Int>()
        for n in 0..<900 {
            let i=n/30,j=n%30,offset=numeric.count+stride*n
            let m=words(input.subdata(in:offset..<(offset+128)))
            let v=words(input.subdata(in:(offset+128)..<(offset+stride)))
            let r=try AnalogReport(test:.front,profile:base,meta:m,words:v)
            let choice=TomicFrontPreset(rangeMV:ranges[j%10],bandMHz:bands[j/10])!
            guard let pair=TomicFrontPreset(rangeMV:ranges[i%10],bandMHz:bands[i/10],second:i==j ? nil:choice),
                  let p=base.qualified(pair),r.preset==pair,r.verified(against:p),
                  let responses=r.frontResponse(base),responses.count==2 else {fatalError("pair \(n)")}
            precondition(keys.insert(pair.field).inserted && pair.split==(i != j))
            precondition(p.range(0)==ranges[i%10] && p.band(0)==bands[i/10])
            precondition(p.range(1)==ranges[j%10] && p.band(1)==bands[j/10])
            precondition(r.preset?.field==Int(m[5]>>48))
            precondition(TomicFrontPreset(rangeMV:ranges[i%10],bandMHz:bands[i/10],second:choice)==(i==j ? nil:pair))
            let registry=r.published.merging(["ProbeVersion":version]){$1}
            precondition(TomicFrontPreset(snapshot:registry)==pair && AnalogTest.front.qualified(registry,index:0))
            if i != j {
                precondition(registry["AnalogRangeMV"]==nil && registry["AnalogBandwidthMHz"]==nil)
                precondition(TomicFrontPreset(encoded:UInt64(pair.field),api:UInt64(PXIeDualPresetAPI)-1)==nil)
                precondition(!r.verified(against:base.qualified(choice)!))
                for key in TomicFrontPreset.splitFields+["AnalogRangeMV","AnalogBandwidthMHz"] {
                    var bad=registry
                    bad[key]=(bad[key] ?? 0)+1
                    precondition(!AnalogTest.front.qualified(bad,index:0))
                    rejected+=1
                    if registry[key] != nil {
                        bad[key]=nil
                        precondition(!AnalogTest.front.qualified(bad,index:0))
                        rejected+=1
                    }
                }
            }
            for k in [5,7,12,13,14,15] {
                var damaged=m
                damaged[k]^=1
                let bad=try AnalogReport(test:.front,profile:base,meta:damaged,words:v)
                precondition(!bad.verified(against:base))
                rejected+=1
            }
            checked+=1
        }
        for key in 0...65535 {
            let setting=TomicFrontPreset(encoded:UInt64(key),api:meta[0])
            precondition((setting != nil)==keys.contains(key))
        }
        print("Split front-end Swift:",checked,"pairs, 65536 selectors,",rejected,"rejections")
    }
}
