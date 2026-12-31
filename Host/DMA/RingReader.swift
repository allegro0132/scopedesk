import Foundation
import IOKit

/// A held hardware trigger has one CPU-only cancellation word. Attach,
/// signal and detach under the same lock so a late request cannot touch
/// the mapping after unmap. Stream and waveform pages are never written here.
final class StreamStop: @unchecked Sendable {
    private let lock=NSLock()
    private var value=false
    private var hardware:UnsafeMutablePointer<PXIeLiveRefControl>?
    func request() {
        lock.lock()
        value=true
        if let hardware {PXIeLiveRefCancel(hardware)}
        lock.unlock()
    }
    func attach(_ ptr:UnsafeMutablePointer<PXIeLiveRefControl>) throws {
        lock.lock(); defer {lock.unlock()}
        guard hardware==nil,PXIeLiveRefCancelled(ptr)==0 else {throw StreamMemory.invalid}
        hardware=ptr
        if value {PXIeLiveRefCancel(ptr)}
    }
    func detach() {lock.lock(); hardware=nil; lock.unlock()}
    var requested:Bool {lock.lock(); defer {lock.unlock()}; return value}
}

final class RingMapping {
    private let connection:io_connect_t
    private let kind:UInt32
    let address:mach_vm_address_t
    private var releaseStatus:kern_return_t?

    init(_ conn:io_connect_t,payload:Bool,depth:Bool=false,full:Bool=false,large:Bool=false,eight:Bool=false,pairBuffer:Bool=false,refControl:Bool=false,refData:Bool=false,records:Bool=false) throws {
        guard !records || (payload && !depth && !full && !large && !eight && !pairBuffer && !refControl && !refData) else {throw StreamMemory.invalid}
        guard !refData || (payload && depth && full && !pairBuffer && !large && !eight && !refControl) else {throw StreamMemory.invalid}
        guard !refControl || (!payload && !depth && !full && !large && !eight && !pairBuffer) else {throw StreamMemory.invalid}
        guard !pairBuffer || full,!eight || large,!large || (payload && !depth && !full) else {throw StreamMemory.invalid}
        guard !full || depth else { throw ScopeError("Full-rate analog mapping requires the read-only deep record region") }
        guard !depth || payload else {throw ScopeError("The deep record data region can only be mapped read-only")}
        let type=records ? UInt32(PXIeRecordRingMemory):refData ? UInt32(PXIeLiveRefDataMemory):refControl ? UInt32(PXIeLiveRefControlMemory) :
            full ? UInt32(pairBuffer ? PXIePairBufferMemory:PXIeFullMemory):depth ? UInt32(PXIeDepthMemory):UInt32(eight ? PXIeEightMemory:large ? PXIeLargeMemory:payload ? PXIeRingMemory : PXIeRingControlMemory)
        var address:mach_vm_address_t=0, count:mach_vm_size_t=0
        let flags=IOOptionBits(payload ? kIOMapAnywhere|kIOMapReadOnly : kIOMapAnywhere)
        let r=IOConnectMapMemory64(conn,type,mach_task_self_,&address,&count,flags)
        guard r==KERN_SUCCESS else {throw ScopeError("Capture memory mapping failed (\(r))")}
        let expected=records ? UInt64(PXIeRecordRingBytes):refData ? UInt64(PXIeLiveRefDataBytes):
            depth ? UInt64(pairBuffer ? PXIeEightBufferBytes:PXIeDepthMemoryBytes):
            UInt64(eight ? PXIeEightBytes:large ? PXIeLargeBytes:payload ? PXIeRingBytes:PXIeRingPage)
        guard address>0,address%8==0,count==expected,
              address<=UInt64(Int.max)-count else {
            IOConnectUnmapMemory64(conn,type,mach_task_self_,address)
            throw ScopeError("Invalid capture mapping address or length")
        }
        self.address=address; connection=conn; kind=type
    }

    @discardableResult
    func close()->Bool {
        if let releaseStatus {return releaseStatus==KERN_SUCCESS}
        let r=IOConnectUnmapMemory64(connection,kind,mach_task_self_,address)
        releaseStatus=r
        return r==KERN_SUCCESS
    }
    func finishDepth(_ phase:String) throws {
        guard close() else {
            let code=String(format:"0x%08X",UInt32(bitPattern:releaseStatus ?? KERN_FAILURE))
            throw ScopeError("Could not unmap the read-only deep record ("+phase+", "+code+")")
        }
    }
    deinit {close()}
}

final class RingReader: @unchecked Sendable {
    private let payload,commands:RingMapping?
    private let header:UnsafePointer<PXIeRingHeader>
    private let control:UnsafeMutablePointer<PXIeRingControl>
    private let id:UInt64, card:String, limit:Int, periodNS:Int
    private let writer:RingWriter, stop:StreamStop
    private let lastPreviewOnly:Bool
    private let group=DispatchGroup()
    private let entered=DispatchSemaphore(value:0)
    private let returned=DispatchSemaphore(value:0)
    private var errorOnWorker:Error?
    private var used=false

    init(_ conn:io_connect_t,registry:UInt64,card:String,seconds:Int,writer:RingWriter,stop:StreamStop,lastPreviewOnly:Bool=false) throws {
        let a=try RingMapping(conn,payload:true,large:writer.layout.large,eight:writer.layout.eight), b=try RingMapping(conn,payload:false)
        guard seconds==writer.seconds,a.address+UInt64(writer.layout.storage)<=b.address || b.address+UInt64(PXIeRingPage)<=a.address,
              let h=UnsafePointer<PXIeRingHeader>(bitPattern:UInt(a.address)),
              let c=UnsafeMutablePointer<PXIeRingControl>(bitPattern:UInt(b.address)) else {
            throw ScopeError("Invalid stream data or control pages")
        }
        payload=a; commands=b; header=h; control=c
        id=registry; self.card=card; limit=writer.layout.limit(seconds); periodNS=writer.layout.periodNS(seconds)
        self.writer=writer; self.stop=stop
        self.lastPreviewOnly=lastPreviewOnly
    }
    #if PXIE_TEST_PREVIEW
    init(testing h:UnsafePointer<PXIeRingHeader>,control:UnsafeMutablePointer<PXIeRingControl>,
         writer:RingWriter,stop:StreamStop,registry:UInt64=0x123,lastPreviewOnly:Bool=false) {
        payload=nil; commands=nil; header=h; self.control=control
        id=registry; card="A"; limit=writer.layout.limit(writer.seconds); periodNS=writer.layout.periodNS(writer.seconds); self.writer=writer; self.stop=stop
        self.lastPreviewOnly=lastPreviewOnly
    }
    #endif

    private func poll(_ receive:@Sendable (ScopeUpdate)->Void) throws {
        let start=DispatchTime.now()
        let deadline=start + .milliseconds(writer.layout.deadline(writer.seconds)/1000+8000)
        let layout=writer.layout
        let method=layout.method(writer.seconds)
        let target=layout.logicalLimit(writer.seconds)
        var preview=RingPreviewJoiner(limit:layout.units>1 ? target:limit,turns:layout.turns)
        var turnPreview=BulkTurnPreview(layout:layout)
        var previewClock:StreamPreviewClock?
        var leaving=false
        entered.signal()
        while DispatchTime.now()<deadline {
            let copiedAtEntry=writer.frames
            let state=Int(PXIeRingState(header))
            if state==PXIeRingNoStart {
                guard header.pointee.api==PXIeStampAPI,header.pointee.registry==id,
                      header.pointee.limit==limit,header.pointee.divisor==periodNS*5/4,
                      RingStep.waitSelector(writer.seconds,version:writer.version) != nil,
                      header.pointee.duo==0,PXIeDuoOffer(header)==0,PXIeRingCount(header)==0,
                      writer.frames==0,PXIeRingCopied(control)==0,PXIeRingStopping(control)==0
                else {throw ScopeError("Invalid device or sample count in the no-trigger report")}
                return
            }
            if state==PXIeRingRunning || state==PXIeRingDone {
                let n=Int(PXIeRingCount(header))
                guard header.pointee.api==PXIeStampAPI,header.pointee.registry==id,
                      header.pointee.limit==limit,header.pointee.divisor==periodNS*5/4,
                      n>=writer.frames,n<=limit,n-writer.frames<=layout.slots else {
                    throw ScopeError("Invalid stream device ID or window count")
                }
                if stop.requested {PXIeRingStop(control)}
                while writer.frames<n {
                    try autoreleasepool {
                        let i=writer.frames
                        let address:UnsafeRawPointer?
                        if let bulk=layout.bulk {
                            address=PXIeBulkSlot(header,control,id,UInt32(bulk.selector),UInt32(i),UInt64(layout.storage))
                                .map {UnsafeRawPointer($0)}
                        } else if layout.doubleWindow {
                            address=PXIeDoubleRead(header,control,id,UInt32(i)).map {UnsafeRawPointer($0)}
                        } else {
                            address=PXIeRingRead(header,control,id,UInt32(limit),UInt32(i)).map {UnsafeRawPointer($0)}
                        }
                        guard let f=address else {
                            throw ScopeError("Could not safely read stream window \(i+1)")
                        }
                        if i==0 && writer.version>=231 && layout.hasFrontClock(writer.seconds,version:writer.version) {
                            var live=PXIeRingLiveClock()
                            if PXIeReadLiveClock(header,id,UInt32(method),&live) != 0 {
                                previewClock=StreamPreviewClock(live)
                            }
                        }
                        if layout.units>1 && previewClock==nil {
                            throw ScopeError("Wide window is missing front-end and clock readback")
                        }
                        var copy=writer.copySlot(f)
                        let time=(DispatchTime.now().uptimeNanoseconds-start.uptimeNanoseconds)/1000
                        let published=PXIeRingCount(header)
                        try writer.appendOwned(&copy,receivedUS:time,published:published)
                        guard PXIeRingAcknowledge(control,UInt32(i)) != 0 else {
                            throw ScopeError("Stream window \(i+1) acknowledgement failed")
                        }
                        writer.acknowledged(copy,index:i)
                        // The producer may reuse this slot immediately after ACK.
                        // Use the private copy for both the plot and the counters.
                        let (end,progress)=copy.withUnsafeBytes { raw in
                            (Int(raw.loadUnaligned(fromByteOffset:12,as:UInt32.self)),
                             Int(raw.loadUnaligned(fromByteOffset:24,as:UInt32.self)))
                        }
                        // One wide read has one hardware cursor and end time.
                        // All logical views share them, with a 256-byte look-ahead each.
                        // ScopeDesk draws the newest logical block. Avoid
                        // copying transient previews that would immediately
                        // be replaced. The complete frame is already owned
                        // and acknowledged. Circular joins always see every
                        // physical read, including all four boundary pieces.
                        let offset=lastPreviewOnly && layout.units>1 ? layout.units-1:0
                        let base:Int,views:Data
                        if layout.turns {
                            guard let joined=try turnPreview.accept(i,copy) else {
                                if stop.requested {PXIeRingStop(control)}
                                return
                            }
                            (base,views)=joined
                        } else {
                            base=i*layout.units
                            views=copy
                        }
                        if offset>0 {try preview.skipToLast(base/layout.units,units:layout.units)}
                        let rate=writer.hostBytesPerSecond
                        for part in offset..<layout.units {
                            let start=PXIeRingWords*8+part*PXIeStreamBlockBytes
                            let samples=views.subdata(in:start..<(start+PXIeStreamWindowBytes))
                            if let next=try preview.accept(base+part,samples) {
                                receive(ScopeUpdate(card:card,index:next.0,atUS:end,progress:progress,data:next.1,
                                                    target:target,divisor:periodNS*5/4,previewClock:previewClock,
                                                    hostBytesPerSecond:rate))
                            }
                        }
                        if stop.requested {PXIeRingStop(control)}
                    }
                }
                if state==PXIeRingDone {
                    guard preview.finished,turnPreview.finished else {throw ScopeError("Incomplete stream wraparound preview")}
                    return
                }
            } else if state != 0 {
                throw ScopeError("The driver rejected the stream after \(writer.frames) windows were copied. No recording was published")
            }
            if leaving {throw ScopeError("The driver did not provide a complete stop report")}
            // A CPU slot can be reused as soon as its private copy has
            // passed the inline audit. Drain any backlog immediately. In
            // large-window captures recheck once after 60 µs, then at
            // 1/16 of the block interval. Idle and older layouts retain
            // the normal 500 µs wait.
            var interval=500
            if layout.bulk != nil && state==PXIeRingRunning && writer.frames>0 && writer.frames<limit {
                if PXIeRingCount(header)>writer.frames {interval=0}
                else if writer.frames>copiedAtEntry {interval=60}
                else {interval=max(60,min(interval,periodNS*(layout.block/8)/16_000))}
            }
            leaving=returned.wait(timeout:.now() + .microseconds(interval)) == .success
        }
        throw ScopeError("Stream timed out. Stop requested")
    }

    private func collect(_ receive:@escaping @Sendable (ScopeUpdate)->Void,
                         perform:() throws -> [UInt64]) throws -> [UInt64] {
        DispatchQueue.global(qos:.userInitiated).async(group:group) {
            do {try self.poll(receive)}
            catch {
                self.errorOnWorker=error
                PXIeRingStop(self.control)
            }
        }
        entered.wait()
        defer {returned.signal(); group.wait()}
        return try perform()
    }

    func run(_ receive:@escaping @Sendable (ScopeUpdate)->Void,
             front:() throws -> RingFront?={nil},
             perform:() throws -> [UInt64]) throws -> RingFile {
        return try runOutcome(receive,front:front,perform:perform).waveform()
    }

    func runOutcome(_ receive:@escaping @Sendable (ScopeUpdate)->Void,
                    front:() throws -> RingFront?={nil},
                    perform:() throws -> [UInt64]) throws -> RingOutcome {
        guard !used,limit>0,id>0,writer.frames==0,!stop.requested,
              MemoryLayout<PXIeRingFrame>.size==RingWriter.frameBytes,
              MemoryLayout<PXIeDoubleFrame>.size==RingLayout.wide.incoming,
              MemoryLayout<PXIeBulkFrame>.size==RingLayout(bulk:.mb80).incoming,
              MemoryLayout<PXIeLargeFrame>.size==RingLayout(bulk:.large400).incoming,
              MemoryLayout<PXIeEightFrame>.size==RingLayout(bulk:.eight500).incoming,
              MemoryLayout<PXIeRingHeader>.size==424,header.pointee.duo==0,
              PXIeDuoOffer(header)==0,PXIeDuoReleased(control)==0,PXIeDuoCancelled(control)==0,
              PXIeRingState(header)==0,PXIeRingCount(header)==0,
              PXIeRingCopied(control)==0,PXIeRingStopping(control)==0 else {
            throw ScopeError("Start was cancelled or the stream connection was already in use")
        }
        used=true
        let result=try collect(receive,perform:perform)
        if let errorOnWorker {throw errorOnWorker}
        let quiet=PXIeRingState(header)==PXIeRingNoStart
        guard PXIeRingCount(header)==writer.frames,PXIeRingCopied(control)==writer.frames,
              header.pointee.duo==0,PXIeDuoOffer(header)==0,PXIeDuoReleased(control)==0,PXIeDuoCancelled(control)==0,
              quiet ? (writer.frames==0 && !stop.requested && PXIeRingStopping(control)==0) :
                (PXIeRingState(header)==PXIeRingDone && writer.frames>0 &&
                 (writer.frames==limit || (stop.requested && PXIeRingStopping(control)==1))) else {
            throw ScopeError("Stream ended prematurely or with an incomplete stop state")
        }
        func words(_ vector:Int)->[UInt64] {
            (0..<16).map {UnsafeRawPointer(header).load(fromByteOffset:32+128*vector+8*$0,as:UInt64.self)}
        }
        let summary=words(0),last=words(1),trace=words(2)
        guard result==summary else {throw ScopeError("Shared stream memory disagrees with the driver result")}
        let closedCommands=commands?.close() ?? true, closedPayload=payload?.close() ?? true
        guard closedCommands && closedPayload else {throw ScopeError("Stream mappings were not fully released")}
        let origin=payload==nil ? "fixture":"directDMA"
        if quiet {
            return .quiet(try writer.finishNoStart(summary:summary,control:last,trace:trace,origin:origin,front:try front()))
        }
        return .file(try writer.finish(summary:summary,control:last,trace:trace,origin:origin,front:try front()))
    }
}

/// Keep only the verified end of the slot while the two heads arrive.
/// A joined buffer is private to the display. All four DMA images remain
/// intact in the recording and the live rate excludes duplicate bytes.
private struct BulkTurnPreview {
    private var tail:Data?
    private var next=0
    let layout:RingLayout
    init(layout:RingLayout) {self.layout=layout}
    var finished:Bool {tail==nil && (next==0 || PXIeSweepComplete(UInt32(next),layout.largeFlag) != 0)}
    mutating func accept(_ i:Int,_ frame:Data) throws -> (Int,Data)? {
        let error=ScopeError("Invalid high-speed stream wraparound preview order")
        guard i==next,layout.turns,i<(layout.bulk?.count ?? 0),frame.count==layout.frame else {throw error}
        let w=PXIeSweepAt(UInt32(i),layout.largeFlag)
        next+=1
        let base=layout.logicalPrefix(next,circular:true)-layout.units
        switch w.part {
        case 0:
            guard tail==nil else {throw error}
            return nil
        case 1:
            let start=PXIeRingWords*8+Int(w.skip)
            guard tail==nil,start+Int(w.keep)==layout.incoming else {throw error}
            var part=Data(capacity:layout.incoming)
            part.append(frame.prefix(PXIeRingWords*8))
            part.append(frame[start..<layout.incoming])
            tail=part
            return nil
        case 2:
            guard tail != nil else {throw error}
            return nil
        case 3:
            guard var part=tail,base>=0,part.count+Int(w.keep)+PXIeStreamOverlap==layout.incoming else {throw error}
            tail=nil
            let start=PXIeRingWords*8
            part.append(frame[start..<(start+Int(w.keep)+PXIeStreamOverlap)])
            return (base,part)
        case 4:
            guard base>=0,tail==nil else {throw error}
            return (base,frame)
        default:throw error
        }
    }
}

/// DMA copies for the same interval remain in the archive. The live display
/// receives one update per logical block, including its trailing overlap.
struct RingPreviewJoiner {
    let limit:Int
    var circular:Bool { limit==PXIeFlowLimit || limit==PXIeLongFlowLimit }
    private var next=0
    private var prefix:Data?
    private let turns:Bool
    private var validLimit:Bool {
        turns ? BulkRate.allCases.contains {$0.turns && RingLayout(bulk:$0).logicalLimit($0.seconds)==limit} :
            limit<=PXIeRingMaxCount
    }
    init(limit:Int,turns:Bool=false) {self.limit=limit;self.turns=turns}
    var finished:Bool { !circular || (prefix==nil && PXIeFlowComplete(UInt32(next)) != 0) }
    mutating func skipToLast(_ frame:Int,units:Int) throws {
        guard !circular,units==2 || units==PXIeBulkUnits || (turns && (units==PXIeLargeUnits || units==PXIeEightUnits)),next%units==0,
              frame==next/units,validLimit,next<=limit-units else {
            throw ScopeError("Invalid wide-window preview order")
        }
        next+=units-1
    }
    mutating func accept(_ index:Int,_ samples:Data) throws -> (Int,Data)? {
        guard index==next, index<limit,(circular || validLimit),
              samples.count==PXIeStreamWindowBytes else {throw ScopeError("Incomplete stream wraparound preview")}
        next+=1
        if !circular {return (index,samples)}
        let position=UInt32(index),blockIndex=Int(PXIeFlowLogical(UInt32(next)))-1
        switch PXIeFlowPart(position) {
        case 0,2: return nil
        case 1:
            prefix=Data(samples.suffix(Int(PXIeFlowKeep(position))))
            return nil
        case 3:
            guard var block=prefix,block.count+Int(PXIeFlowKeep(position))==PXIeStreamBlockBytes
            else {throw ScopeError("Incomplete stream wraparound preview")}
            block.append(samples.prefix(PXIeStreamWindowBytes-block.count))
            prefix=nil
            return (blockIndex,block)
        default:
            return (blockIndex,samples)
        }
    }
}
