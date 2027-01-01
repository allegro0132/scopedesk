import Foundation

extension RecordRing {
    /// The position of a full record, from the hardware timing. STOP counts
    /// 64-byte ticks. The memory controller closes a whole 128-byte line.
    struct Slot {
        let bytes,pages,rotation,witness:Int
        let trigger:Double
        static let size=Int(PXIeBulkWindowBytes)
        static let check=Int(PXIeWaveBytes)

        init(_ s:LiveRefSettings,_ t:AnalogTiming,written:Int)throws {
            guard s.paged,written%64==0,written<1<<56,
                  t.divisor==s.io.divider,t.groupDenominator>0,(0..<t.groupDenominator).contains(t.groupNumerator),
                  (0..<(written/8)).contains(t.referenceGroup) else {throw invalid}
            bytes=Int(PXIeRecordRingSpan(UInt32(s.points)))
            pages=(bytes-Int(PXIeStreamOverlap)+Int(PXIeBulkBlockBytes)-1)/Int(PXIeBulkBlockBytes)
            let earliest=(written+127)/128*128-bytes
            let first=(t.referenceGroup-s.visibleBefore/2)*8
            guard bytes==s.points*4+Int(PXIeRecordGuard)*4,written>=bytes,first>=earliest,
                  first+s.points*4+256<=written else {throw invalid}
            rotation=first%bytes
            witness=t.referenceGroup*8%bytes/128*128
            trigger=Double(s.visibleBefore)+2*t.groupFraction
            guard trigger>=0,trigger<Double(s.points) else {throw invalid}
        }
        /// The witness is shorter than a data window, including when
        /// it ends on the last line. Data windows never cross a slot.
        func seek(_ index:Int)->Int {
            if index==0 {return min(bytes-Self.check,max(0,witness-Self.check/2))}
            return (index-1)*((bytes-Self.size)/128)/(pages-1)*128
        }
    }

    /// At most one incomplete record per decoder. No partial copy can
    /// escape to history, including on cancellation, loss or an invalid
    /// receipt. Chronological storage is filled directly, with one split
    /// at the end, so even a 2 GiB record needs no second rotation buffer.
    final class Assembly {
        let plan:Slot
        let trigger:UInt64
        let words:[UInt64]
        let armed,observed:UInt64
        private var check=Data()
        private var last:UInt64
        private(set) var next=0,covered=0,busy=0
        private(set) var data:Data
        init(_ x:PXIeRecordRingReceipt,_ plan:Slot,_ words:[UInt64]) {
            self.plan=plan
            self.words=words
            trigger=x.trigger
            armed=x.armedUS
            observed=x.observedUS
            last=observed
            data=Data(count:plan.bytes)
        }
        /// Compare or copy a contiguous physical range in chronological RAM.
        private func move(_ src:UnsafeRawPointer,at:Int,count:Int,compare:Bool)throws {
            let bytes=plan.bytes,offset=(at+bytes-plan.rotation)%bytes,n=min(count,bytes-offset)
            guard count>0,at>=0,at<=bytes-count else {throw invalid}
            try data.withUnsafeMutableBytes {(raw:UnsafeMutableRawBufferPointer) in
                let start=raw.baseAddress!
                if compare {
                    guard memcmp(start+offset,src,n)==0,n==count || memcmp(start,src+n,count-n)==0 else {throw invalid}
                } else {
                    (start+offset).copyMemory(from:src,byteCount:n)
                    if n<count {start.copyMemory(from:src+n,byteCount:count-n)}
                }
            }
        }

        /// Return true only when a complete slot and its independent
        /// witness agree. Recompute every seek, including all overlaps.
        func append(_ x:PXIeRecordRingReceipt,_ words:[UInt64],source:UnsafePointer<UInt8>)throws->Bool {
            let at=plan.seek(next),size=next==0 ? Slot.check:Slot.size
            let shared=next==0 ? 0:covered-at,final=next==plan.pages
            let dma=x.dma.0
            guard x.trigger==trigger,self.words==words,x.armedUS==armed,x.observedUS==observed,
                  x.page==next,x.pages==plan.pages,x.seek==at,x.skipGroups==plan.rotation/8,
                  x.bytes==size,x.overlap==shared,at%128==0,at>=0,at<=plan.bytes-size,
                  x.transfers==next+1,(x.flags&UInt32(PXIeRecordRingWrapped))==0,
                  (x.flags&UInt32(PXIeRecordRingWitnessed) != 0)==final,
                  dma.index==next,dma.bytes==size,dma.issuedUS>=last,dma.doneUS>=dma.issuedUS,
                  dma.doneUS<=x.readUS,dma.doneUS-dma.issuedUS==UInt64(x.dmaUS),x.dmaUS<30000,
                  x.dma.1.bytes==0,x.dma.1.issuedUS==0,x.dma.1.doneUS==0,
                  PXIeRecordRingCodes(source,x.bytes) != 0 else {throw invalid}
            if next==0 {
                check=Data(bytes:source,count:size)
            } else {
                guard next==1 ? shared==0:shared>=PXIeStreamOverlap && shared<size else {throw invalid}
                if shared>0 {try move(source,at:at,count:shared,compare:true)}
                try move(source+shared,at:covered,count:size-shared,compare:false)
                covered=at+size
                if final {
                    guard covered==plan.bytes,check.count==Slot.check else {throw invalid}
                    try check.withUnsafeBytes {try move($0.baseAddress!,at:plan.seek(0),count:Slot.check,compare:true)}
                    // The rotation puts all guard bytes after the requested
                    // samples. Never expose padded DRAM words, even to save.
                    data.removeLast(Int(PXIeRecordGuard)*4)
                }
            }
            last=x.publishedUS
            busy+=Int(x.dmaUS)
            next+=1
            return final
        }
    }
}
