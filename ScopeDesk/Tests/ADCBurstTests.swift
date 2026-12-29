import Foundation

extension LiveReferenceTests {
    static func burstChecks(_ setup:ADCTone.Setup,_ screen:ADCTone)throws -> ADCBurst {
        let path=CommandLine.arguments[4]
        let file=try Data(contentsOf:URL(fileURLWithPath:path))
        let start=PXIeACBurstWords*8+PXIeToneBytes
        let stride=PXIeACPageWords*8+PXIeToneBytes
        precondition(file.count==start+PXIeACBurstPages*stride)
        func data(_ address:Int)->[UInt32] {
            file.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                (0..<(PXIeToneBytes/4)).map {raw.loadUnaligned(fromByteOffset:address+$0*4,as:UInt32.self)}
            }
        }
        let h=FullAnalogAudit.words(file,0,PXIeACBurstWords)
        let body=data(PXIeACBurstWords*8)
        let pages=(0..<PXIeACBurstPages).map {index -> ([UInt64],[UInt32]) in
            let offset=start+index*stride
            return (FullAnalogAudit.words(file,offset,PXIeACPageWords),data(offset+PXIeACPageWords*8))
        }
        let burst=try ADCBurst(h,payload:body,setup:setup,screen:screen) {pages[$0-1]}
        precondition(ADCBurst.request(after:burst.envelope)==nil)
        precondition(burst.envelope.allSlotsCandidate && burst.envelope.round==2 &&
                     burst.pages.count==128 && burst.published["Frames"]==1032 &&
                     burst.published["Writes"]==5232)
        var probe=["ACBurstProtocol":1,"PCICommand":0,"LiveRefInFlight":0,"LiveRefOrdinal":5]
        for (key,value) in burst.published {probe["Tone"+key]=value}
        precondition(burst.matches(probe) && !burst.envelope.matches(probe))
        for key in probe.keys {var p=probe;p[key]!+=1;precondition(!burst.matches(p))}
        try JSONEncoder().encode(ADCSurvey(screen:screen,burst:burst)).write(to:URL(fileURLWithPath:path+".json"))
        for k in 0..<(h.count*2) {
            var x=h;x[k/2] |= UInt64(0xffffffff)<<(32*(k%2))
            reject {_=try ADCBurst(x,payload:body,setup:setup,screen:screen){pages[$0-1]}}
        }
        for k in 0..<PXIeACBurstPages {
            reject {_=try ADCBurst(h,payload:body,setup:setup,screen:screen) {j in
                j==k+1 ? pages[(k+1)%pages.count]:pages[j-1]
            }}
            reject {_=try ADCBurst(h,payload:body,setup:setup,screen:screen) {j in
                var q=pages[j-1]
                if j==k+1 {q.1[(k*53)%q.1.count]^=1}
                return q
            }}
        }
        for k in 0..<PXIeACPageWords {
            reject {_=try ADCBurst(h,payload:body,setup:setup,screen:screen) {j in
                var q=pages[j-1]
                if j==1 {q.0[k]^=1}
                return q
            }}
        }
        reject {_=try ADCBurst(h,payload:body,setup:setup,screen:screen){_ in ([],[])}}
        reject {_=try ADCBurst(h,payload:body,setup:setup,screen:burst.envelope){_ in
            preconditionFailure("accepted the wrong screening round")
        }}
        print("ADC burst: 1024 FIFO snapshots, 128 page swaps, 128 payload changes, release and stale rounds passed")
        return burst
    }
}
