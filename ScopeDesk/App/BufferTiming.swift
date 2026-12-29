import Foundation

/// Archives contain the validated waveform pages. Only the explicit
/// disconnected benchmark exports the independent hardware counter samples.
struct BufferTiming:Sendable,Equatable,Encodable {
    let transfers:[Int]
    let observed:[Int]
    let intermediate:[Int]
    let waitedSeeks:[Int]
    let blockTransfers:[Int]
    let bytes:[UInt64]
    let maximumMasterUS:[Int]
    let pageCount:Int
    let elapsedUS:UInt64
    let overlappingPairs:Int
    let overlapUS:UInt64
    let maximumOverlapUS:UInt64
    let aggregateMBs:Double

    struct Window {
        let start,end:UInt64
    }
    static let size=32+48*PXIeBufferTraceSlots
    static var invalid:ScopeError {ScopeError("Invalid Buffer DMA progress or timing")}
    // Exactly one writer per collector until the two page readers join.
    final class Trace {
        let id:FleetBinding
        let blocks:Bool
        var blockTransfers=0
        var pages=0,transfers=0,maximum=0,intermediate=0,waitedSeeks=0
        var bytes:UInt64=0,first:UInt64=0,done:UInt64=0,total:UInt64=0
        var windows=[Window]()
        let collect:Bool
        private(set) var counters=[[UInt64]]()
        init(_ id:FleetBinding,blocks:Bool=false,collect:Bool=false) {
            self.id=id
            self.blocks=blocks
            self.collect=collect
        }
        func append(_ data:Data,trace:Data,page:Int)throws {
            guard data.count==PXIeFullBytes,trace.count==size,
                  (1...PXIeFullBatches*8).contains(page),page==pages+1,
                  PXIeFullBytes+size<=PXIeDepthMemoryBytes else {throw invalid}
            let v=FullAnalogAudit.words(data,0,16)
            let h=FullAnalogAudit.words(trace,0,size/8)
            guard h[0]==UInt64(PXIeBufferTraceTag)<<32|UInt64(PXIeStampAPI),h[1]==id.registryID,
                  h[2]==page,(blocks ? (1...4).contains(h[3]):(13...16).contains(h[3])),
                  v[15]==(blocks ? UInt64(PXIeJointBlocksTag):0),v[1...3].elementsEqual(h[1...3]),
                  v[5]==UInt64(transfers)+h[3],h.dropFirst(4+Int(h[3])*6).allSatisfy({$0==0}) else {throw invalid}
            for i in 0..<Int(h[3]) {
                let j=4+i*6
                let w=FullAnalogAudit.words(data,128+i*PXIeDepthFrameBytes,31)
                if w[30]&0x8000 != 0 {waitedSeeks+=1}
                let width=w[5]>>32,master=w[8+PXIeLinkTiming]>>32
                let count=h[j+4],small=UInt32(truncatingIfNeeded:count),large=UInt32(count>>32)
                var t=PXIeRollingDMA(issuedUS:h[j],firstUS:h[j+1],lastUS:h[j+2],doneUS:h[j+3],
                    firstBytes:small,lastBytes:large,index:UInt32(truncatingIfNeeded:h[j+5]),bytes:UInt32(h[j+5]>>32))
                let end=t.doneUS
                let bulk=width==PXIeBulkWindowBytes
                guard width==PXIeWaveBytes || width==PXIeStreamWindowBytes || (bulk && blocks && h[3]==1),
                      (w[7]>>32)==transfers,w[1]==id.registryID,(w[2]&0xffffffff)==page,
                      PXIeRollingDMAValid(&t,UInt32(i),UInt32(width),done,end,master)==1
                else {throw invalid}
                if collect {
                    counters.append([UInt64(page),w[2]>>32,w[3]&0xffffffff,w[3]>>32,
                        width,master,t.issuedUS,t.firstUS,t.lastUS,t.doneUS,
                        UInt64(small),UInt64(large),(w[30]>>15)&1])
                }
                if first==0 {first=t.issuedUS}
                done=end
                transfers+=1
                if bulk {blockTransfers+=1}
                maximum=max(maximum,Int(master))
                total+=master
                bytes+=width
                // Require two increasing, interior counts over a
                // non-empty interval, never just BEGIN and END.
                if small>0 {intermediate+=1}
                // nowUS truncates both ends. Round the lower bound up so
                // a fraction of one microsecond never becomes evidence.
                if small>0 && large>small && t.lastUS>t.firstUS && t.lastUS-t.firstUS>1 {
                    windows.append(Window(start:t.firstUS+1,end:t.lastUS))
                }
            }
            guard v[7]==maximum,v[8]==total else {throw invalid}
            pages+=1
        }
    }

    init(_ traces:[Trace],pages:Int,counts:[Int])throws {
        guard traces.count==2,traces[0].id != traces[1].id,pages>0,
              traces.allSatisfy({$0.pages==pages && $0.done>$0.first && $0.first>0}),
              traces[0].blocks==traces[1].blocks,
              !traces[0].blocks || (pages%PXIeJointBlockPages==0 &&
                traces.allSatisfy({$0.blockTransfers==42*(pages/PXIeJointBlockPages)})),
              traces.map(\.transfers)==counts else {throw Self.invalid}
        let a=traces[0],b=traces[1]
        var i=0,j=0,n=0
        var sum:UInt64=0,peak:UInt64=0
        // Unequal split counts or a faster endpoint can move the two
        // readers pages apart. Intersect ordered intervals, not indexes.
        while i<a.windows.count && j<b.windows.count {
            let x=a.windows[i],y=b.windows[j]
            let s=max(x.start,y.start),e=min(x.end,y.end)
            if e>s {n+=1;sum+=e-s;peak=max(peak,e-s)}
            if x.end<=y.end {i+=1}
            if y.end<=x.end {j+=1}
        }
        transfers=counts
        observed=traces.map {$0.windows.count}
        intermediate=traces.map(\.intermediate)
        waitedSeeks=traces.map(\.waitedSeeks)
        blockTransfers=traces.map(\.blockTransfers)
        bytes=traces.map(\.bytes)
        maximumMasterUS=traces.map(\.maximum)
        pageCount=pages
        elapsedUS=max(a.done,b.done)-min(a.first,b.first)
        guard sum<=elapsedUS else {throw Self.invalid}
        overlappingPairs=n
        overlapUS=sum
        maximumOverlapUS=peak
        aggregateMBs=Double(bytes.reduce(0,+))/Double(elapsedUS)
    }
}

/// This is an internal-step commissioning test, never an external
/// measurement. Use the same validated page reader and progress packets
/// as normal groups, with the separate step and quiet-lane checks.
struct BufferProof:Encodable {
    let ports:[Int]
    let segments:Int
    let intervalDifferenceTicks:Int64
    let retainedBytes:[Int]
    let splitWindows:[Int]
    let transfers:BufferTiming
    let restored=true
    let archivedWaveform=false
    let counterFields=["page","window","part","parts","bytes","masterUS","issuedUS",
                       "firstUS","lastUS","doneUS","firstBytes","lastBytes","deferredSeek"]
    let counters:[[[UInt64]]]
}

extension FleetJoint {
    func stepHeader(_ i:Int,_ reply:[UInt64],_ v:[UInt64],preview:Bool=false)throws {
        guard ids.count==2,ids.indices.contains(i),depth == .two,words==PXIeJointWords,
              v.count==words,reply==Array(v.prefix(16)),v[0]==PairedAnalogSource.marker|UInt64(PXIeStampAPI),
              v[1]==ids[i].registryID,v[2]==i+2,v[3]==words,
              Array(v[4..<16])==[UInt64(PXIeCrossStride),UInt64(PXIeCrossPreTicks),UInt64(PXIeCrossPostTicks),
                  UInt64(PXIeDepthPre),UInt64(PXIeDepthPost),UInt64(PXIeFullBatches),1,0,0,0,0,0],
              !preview || i==1 else {throw PairedAnalogSource.invalid}
        if preview {_=try PairedAnalogSource.checkReceiver(v,id:fronts[i].table.registryID)}
    }

    func measure(_ journals:[[UInt64]],traces:[BufferTiming.Trace],
                 verify:([[String:Int]]) throws -> Void,
                 transfer:(Int,Int,UInt64,Int)throws->([UInt64],Data),unmap:(Int)throws->Void)throws->BufferProof {
        let bad=PairedAnalogSource.invalid
        guard ids.count==2,journals.count==2,depth == .two,presets==[1000,1000],
              traces.map(\.id)==ids,traces.allSatisfy({$0.blocks==blocks && $0.collect}),pages==PXIeFullBatches else {throw bad}
        func card(_ i:Int)->PairedAnalogSource.Card {
            .init(table:fronts[i].table,front:fronts[i].front,trim:fronts[i].trim,words:journals[i])
        }
        let origin=PairedAnalogSource(source:"directDMA",bindings:ids.map {"0x"+String($0.serviceID,radix:16)},
                                      a:card(0),b:card(1))
        let check=try origin.check()
        guard check.source?.trigger == .standard("A"),check.input==nil,check.recordsA.count==2,check.recordsB.count==2
        else {throw bad}
        func fields(_ i:Int,_ phase:Int,_ transfers:Int=0)->[String:Int] {
            var v=PairedAnalogTrial.fields(i,phase:phase,pages:phase==2 ? 0:pages,transfers:transfers,preset:presets[i])
            if blocks && phase != 2 {v["JointFrames"]=2*PXIeSegmentBufferFrames}
            return v
        }
        var expected=[fields(0,2),fields(1,2)]
        try verify(expected)
        let pair=Pair<(FullAnalogAudit.Summary,[UInt64])>()
        let checks=try ids.indices.map {try PairedAnalogFile.audit(origin,check,$0).forFleetReadout(blocks:blocks)}
        let results=try pair.run(unmap:unmap) {i in
            var audit=checks[i],last=[UInt64]()
            guard audit.totalPages==pages else {throw bad}
            for page in 1...pages {
                try autoreleasepool {
                    try pair.check()
                    let (ack,data)=try transfer(i,begin+1,UInt64(page),PXIeFullBytes)
                    guard data.count==PXIeFullBytes,ack==FullAnalogAudit.words(data,0,16) else {throw bad}
                    try audit.accept(data)
                    last=ack
                }
            }
            let report=try audit.result().0
            let ack=try PairedAnalogTrial.commitReceipt(last,id:ids[i].registryID,blocks:blocks)
            guard report.triggerChoice==(i==0 ? 33:nil),ack[5]==report.physicalReads else {throw bad}
            return (report,ack)
        }
        let counts=results.map {$0.0.physicalReads}
        let timing=try BufferTiming(traces,pages:pages,counts:counts)
        // Preserve counter ordering and the shared epoch, without publishing
        // absolute boot-relative time. Zero is reserved for missing samples.
        let base=min(traces[0].first,traces[1].first)-1
        let counters=traces.map { trace in
            trace.counters.map { row in
                var v=row
                for j in 6...9 where v[j] != 0 {v[j]-=base}
                return v
            }
        }
        guard counters.map(\.count)==counts else {throw bad}
        expected=ids.indices.map {fields($0,3,counts[$0])}
        try verify(expected)
        for i in ids.indices {
            let (ack,empty)=try transfer(i,begin+2,UInt64(pages+1),0)
            guard empty.isEmpty,ack==results[i].1 else {throw bad}
            expected[i]=fields(i,4,counts[i])
            try verify(expected)
        }
        return BufferProof(ports:ids.map(\.port),segments:2,intervalDifferenceTicks:check.deltaTicks,
            retainedBytes:results.map {$0.0.retainedBytes},splitWindows:results.map {$0.0.splitWindows},
            transfers:timing,counters:counters)
    }
}
