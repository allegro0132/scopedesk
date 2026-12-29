import Foundation

extension LiveReferenceTests {
    static func coreMapChecks(_ id:FleetBinding)throws -> ADCMap {
        let file=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[3]))
        precondition(file.count==28800+PXIeADCMapBytes*16)
        let header=FullAnalogAudit.words(file,0,16)
        let table=try CalibrationReport(card:"A",entry:456,meta:header) {key,n in
            FullAnalogAudit.words(file,128+n*(key-PXIeCalibrationFirst),n/8)
        }
        let setup=try ADCMap.Setup(table,id:id)
        var receipts=[ADCMap.Receipt]()
        for step in 1...16 {
            let q=ADCMap.request(id,step)!
            precondition(q.choice != nil && q.input==1-(step-1)/8 && q.rising && q.steps == -16 &&
                q.points==65536 && q.diagnostic && q.io.key==0 && !q.batch && !q.dual && !q.hold)
            let data=FullAnalogAudit.words(file,28800+PXIeADCMapBytes*(step-1),PXIeADCMapBytes/8)
            func parse(_ d:[UInt64])throws->ADCMap.Receipt {
                try ADCMap.Receipt(d,setup:setup,step:step,ordinal:13+step)
            }
            let h=try parse(data)
            precondition(h.fifo.count==4 && h.step==step && h.fifoWrites==(step%2==1 ? 16:20))
            var p=["PCICommand":0,"LiveRefInFlight":0,"LiveRefOrdinal":step+13,"LiveRefVerifiedThrough":step+13]
            for (k,v) in h.published {p["ADCMap"+k]=v}
            precondition(h.matches(p))
            for k in p.keys {var f=p;f[k]!+=1;precondition(!h.matches(f))}
            receipts.append(h)
            if step==2 {
                reject {_=try parse(Array(data.dropLast()))}
                reject {_=try ADCMap.Receipt(data,setup:setup,step:step,ordinal:step+14)}
                reject {_=try ADCMap.Receipt(data,setup:setup,step:3,ordinal:step+13)}
                for k in 0..<(data.count*2) {
                    var f=data;f[k/2] |= UInt64(0xffffffff)<<(32*(k%2))
                    reject {_=try parse(f)}
                }
            }
        }
        for step in [Int.min,-1,0,17,Int.max] {
            precondition(ADCMap.token(step)==nil && ADCMap.request(id,step)==nil)
        }
        func sample(_ i:Int,_ lane:Int,shift:Int=16,rail:Bool=false,drift:Int=0,leak:Int=0)throws->ADCMap.Measurement {
            let mode=i%4,mul=[0,1,-1,0][mode]
            var word:UInt64=0
            for j in 0..<4 {
                var code=j*9-40+(mode==3 ? drift:0)
                if rail && j==lane {code=511}
                else {code+=mul*(j==lane ? shift:leak)}
                word |= UInt64(UInt16(truncatingIfNeeded:code<<6))<<(16*j)
            }
            let d=[UInt64](repeating:word,count:32768).withUnsafeBytes {Data($0)}
            return try ADCMap.Measurement(receipts[i],reference:UInt64(i+120),samples:d)
        }
        let dma=[1,0,2,3]
        let good=try (0..<16).map {try sample($0,dma[$0/4])}
        let evidence=try ADCMap(good,setup:setup)
        precondition(evidence.identified && !evidence.trimsApplied)
        precondition(evidence.positions.compactMap {$0.dma?.position}==dma)
        precondition(evidence.positions.compactMap {$0.fifo?.position}==[2,1,3,0])
        try JSONEncoder().encode(evidence).write(to:URL(fileURLWithPath:CommandLine.arguments[3]+".json"))
        reject {_=try ADCMap(Array(good.dropFirst()),setup:setup)}
        reject {var rows=good;rows.swapAt(2,5);_=try ADCMap(rows,setup:setup)}
        reject {_=try ADCMap.Measurement(receipts[1],reference:2,samples:Data(count:16))}
        reject {_=try ADCMap.Measurement(receipts[1],reference:2,samples:Data(repeating:1,count:262144))}
        for issue in 0...8 {
            var rows=good
            for k in 0..<4 {
                switch issue {
                case 0:rows[k]=try sample(k,0) // not a permutation
                case 1:rows[k]=try sample(k,2) // other input
                case 2:rows[k]=try sample(k,1,shift:-16)
                case 3:rows[k]=try sample(k,1,shift:1)
                case 4:rows[k]=try sample(k,1,shift:26)
                case 5:rows[k]=try sample(k,1,rail:true)
                case 6:rows[k]=try sample(k,1,drift:12)
                case 7:rows[k]=try sample(k,1,leak:9)
                default:rows[k]=try sample(k,1,shift:k==1 ? 0:16)
                }
            }
            let result=try ADCMap(rows,setup:setup)
            precondition(!result.identified && !result.trimsApplied)
        }
        print("Physical core assignment: 16 factory restores, distinct FIFO and DMA permutations, 464 field faults and 9 rejected mappings passed")
        return evidence
    }
}
