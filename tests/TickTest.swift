import Foundation

@main enum TickTest {
    static func main() throws {
        precondition(CommandLine.arguments.count==2 || CommandLine.arguments.count==3)
        let fixture=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        precondition(fixture.count==3072)
        var rejected=0
        var results=[TickReport]()
        for j in 0..<6 {
            let i=j%3
            let source:TickReceiver=j<3 ? .frequency:.tone
            let v=FullAnalogAudit.words(fixture,j*512,i<2 ? 16:64)
            let r=try TickReport.decode(v,card:"A",entry:456)
            precondition(r.records==i && r.verified() && r.expired==(i<2))
            precondition(r.quietBytes.count==3 && r.segments.count==(i<2 ? 0:2))
            precondition(r.spacingTicks==(i<2 ? nil:468750) && (r.masterUS==0)==r.expired)
            precondition(r.published["TickRouteChecks"]==2 && r.published["TickActive"]==3)
            precondition(r.receiver==source && r.selected==source && r.published["TickReceiver"]==source.node)
            results.append(r)
            func reject(_ w:[UInt64],_ card:String="A",_ id:UInt64=456) {
                if (try? TickReport.decode(w,card:card,entry:id)) != nil {fatalError("accepted bad tick \(i) case \(rejected)")}
                rejected+=1
            }
            for status:UInt64 in [0,1,2,0x10130,0x10133,0x3c076,0x3c077] {
                var bad=v
                bad[2]=(status<<32)|2
                reject(bad)
            }
            var old=v
            old[0]=old[0]&0xffffffff00000000 | 0x5160006e
            old[2]=(UInt64(0x3c077)<<32)|2
            old[15]=(UInt64(1)<<32)|4
            reject(old)
            if source == .tone {
                precondition((try? TickReport.decode(old,card:"A",entry:456,replay:true))==nil)
            } else {
                let prior=try TickReport.decode(old,card:"A",entry:456,replay:true)
                precondition(prior.records==i && prior.receiver==nil && prior.selected == .frequency)
            }
            var crossed=v
            crossed[15]=FullAnalogAudit.words(fixture,((j+3)%6)*512,16)[15]
            reject(crossed)
            crossed[0]=0x516000c4 | (v[0]&0xffffffff00000000)
            crossed[15]=(1<<32)|0x20004
            if source == .tone {
                precondition((try? TickReport.decode(crossed,card:"A",entry:456,replay:true))==nil)
            } else {
                let prior=try TickReport.decode(crossed,card:"A",entry:456,replay:true)
                precondition(prior.receiver==nil && prior.verified() && prior.published.count==34)
            }
            old[2]=v[2]
            precondition((try? TickReport.decode(old,card:"A",entry:456,replay:true))==nil)
            reject(v,"Z"); reject(v,"A",457)
            reject(v+[0]); reject(Array(v.dropLast()))
            for field in v.indices {
                var w=v
                w[field] = .max
                reject(w)
            }
            let fixed=i<2 ? [0,1,2,3,12,15]:[0,1,2,3,10,11,12,15,48,49,50,52,53,54,63]
            for n in fixed {
                for bit in 0..<(n==12 ? 16:64) {
                    // A second legal selector status or count is not a corrupted status.
                    var w=v
                    w[n] ^= 1<<bit
                    if n==3 && bit==32 {continue}
                    if n==3 && bit==0 { continue }
                    if [48,52].contains(n) && bit<61 {continue}
                    reject(w)
                }
            }
            if i==2 {
                for (idx,x) in [(51,512),(55,1),(52,610001),(53,20000000),(48,580000)] {
                    var w=v
                    w[idx]=(w[idx]&0xe000_0000_0000_0000)|UInt64(x)
                    if idx==53 {w[54]=(w[54]&0xe000_0000_0000_0000)|UInt64(x)}
                    reject(w)
                }
            } else {reject(v+Array(repeating:0,count:48))}
        }
        let base=["ProbeVersion":Int(PXIeStampAPI)-0x51600000+5,"PCICommand":0,
                  "CalReady":1,"CalRestored":1,"CalMatched":63,"Recheck":2,"RecheckRestored":1,
                  "ADCIdentifier":0x41c,"AlignADC":0x8e0]
        var pair=[base,base]
        precondition(TickReport.next(pair)=="A")
        for r in results {
            precondition(r.published.count==35)
            let other:TickReceiver=r.selected == .tone ? .frequency:.tone
            pair[0]=base.merging(r.published){_,v in v}
            precondition(TickReport.next(pair,receiver:r.selected)=="B")
            precondition(TickReport.next(pair,receiver:other)==nil)
            precondition(TickReport.next(pair.reversed())==nil)
            precondition(TomicTrimReport.next(pair)==nil)
            for key in r.published.keys {
                var bad=pair
                bad[0].removeValue(forKey:key)
                precondition(TickReport.next(bad)==nil)
            }
            pair[1]=pair[0]
            precondition(TickReport.count(pair)==2 && TickReport.next(pair)==nil)
            var mismatch=pair
            mismatch[1]["TickReceiver"]=other.node
            precondition(TickReport.count(mismatch)==nil)
            for badNode in [0,1,13,48,69,Int.max] {
                mismatch[0]["TickReceiver"]=badNode
                mismatch[1]["TickReceiver"]=badNode
                precondition(TickReport.count(mismatch)==nil)
            }
            pair[0]["Recheck"]=3
            precondition(TickReport.count(pair)==2)
            pair[0]["TrimReady"]=1
            precondition(TickReport.count(pair)==nil)
            pair=[base,base]
        }
        if CommandLine.arguments.count==3 {
            let coder=JSONEncoder()
            coder.outputFormatting=[.sortedKeys]
            try coder.encode(results).write(to:URL(fileURLWithPath:CommandLine.arguments[2]))
        }
        print("Tick receipt: 0/1/2 internal references, 3 quiet counters, \(rejected) rejection checks")
    }
}
