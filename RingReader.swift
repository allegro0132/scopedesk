import Foundation
import IOKit

/// May be requested by the UI or by the CLI signal source. Only the reader
/// touches the mapping, so a late request cannot write into an unmapped page.
final class StreamStop: @unchecked Sendable {
    private let lock=NSLock()
    private var value=false
    func request() {lock.lock(); value=true; lock.unlock()}
    var requested:Bool {lock.lock(); defer {lock.unlock()}; return value}
}

final class RingMapping {
    private let connection:io_connect_t
    private let kind:UInt32
    let address:mach_vm_address_t
    private var releaseStatus:kern_return_t?

    init(_ conn:io_connect_t,payload:Bool,depth:Bool=false,full:Bool=false) throws {
        guard !full || depth else { throw ScopeError("全速模拟映射只允许使用只读长记录区") }
        guard !depth || payload else {throw ScopeError("长记录数据区仅允许只读映射")}
        let type=full ? UInt32(PXIeFullMemory):depth ? UInt32(PXIeDepthMemory):UInt32(payload ? PXIeRingMemory : PXIeRingControlMemory)
        var address:mach_vm_address_t=0, count:mach_vm_size_t=0
        let flags=IOOptionBits(payload ? kIOMapAnywhere|kIOMapReadOnly : kIOMapAnywhere)
        let r=IOConnectMapMemory64(conn,type,mach_task_self_,&address,&count,flags)
        guard r==KERN_SUCCESS else {throw ScopeError("采集内存映射失败（\(r)）")}
        guard address>0,address%8==0,count==(depth ? UInt64(PXIeDepthMemoryBytes):UInt64(payload ? PXIeRingBytes:PXIeRingPage)),
              address<=UInt64(Int.max)-count else {
            IOConnectUnmapMemory64(conn,type,mach_task_self_,address)
            throw ScopeError("采集映射的地址或长度异常")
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
            throw ScopeError("长记录只读映射解除失败（"+phase+"，"+code+"）")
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
    private let group=DispatchGroup()
    private let entered=DispatchSemaphore(value:0)
    private let returned=DispatchSemaphore(value:0)
    private var errorOnWorker:Error?
    private var used=false

    init(_ conn:io_connect_t,registry:UInt64,card:String,seconds:Int,writer:RingWriter,stop:StreamStop) throws {
        let a=try RingMapping(conn,payload:true), b=try RingMapping(conn,payload:false)
        guard seconds==writer.seconds,a.address+UInt64(PXIeRingBytes)<=b.address || b.address+UInt64(PXIeRingPage)<=a.address,
              let h=UnsafePointer<PXIeRingHeader>(bitPattern:UInt(a.address)),
              let c=UnsafeMutablePointer<PXIeRingControl>(bitPattern:UInt(b.address)) else {
            throw ScopeError("连续流的数据和控制页异常")
        }
        payload=a; commands=b; header=h; control=c
        id=registry; self.card=card; limit=writer.layout.limit(seconds); periodNS=RingReport.periodNS(seconds)
        self.writer=writer; self.stop=stop
    }
    #if PXIE_TEST_PREVIEW
    init(testing h:UnsafePointer<PXIeRingHeader>,control:UnsafeMutablePointer<PXIeRingControl>,
         writer:RingWriter,stop:StreamStop,registry:UInt64=0x123) {
        payload=nil; commands=nil; header=h; self.control=control
        id=registry; card="A"; limit=writer.layout.limit(writer.seconds); periodNS=RingReport.periodNS(writer.seconds); self.writer=writer; self.stop=stop
    }
    #endif

    private func poll(_ receive:@Sendable (ScopeUpdate)->Void) throws {
        let start=DispatchTime.now()
        let deadline=start + .milliseconds(RingReport.deadline(writer.seconds)/1000+8000)
        let layout=writer.layout
        let method=layout.doubleWindow ? PXIeRingDoubleOne:RingReport.selector(writer.seconds)
        let target=RingReport.logicalLimit(writer.seconds)
        var preview=RingPreviewJoiner(limit:layout.doubleWindow ? target:limit)
        var previewClock:StreamPreviewClock?
        var leaving=false
        entered.signal()
        while DispatchTime.now()<deadline {
            let state=Int(PXIeRingState(header))
            if state==PXIeRingNoStart {
                guard header.pointee.api==PXIeStampAPI,header.pointee.registry==id,
                      header.pointee.limit==limit,header.pointee.divisor==periodNS*5/4,
                      RingStep.waitSelector(writer.seconds,version:writer.version) != nil,
                      header.pointee.duo==0,PXIeDuoOffer(header)==0,PXIeRingCount(header)==0,
                      writer.frames==0,PXIeRingCopied(control)==0,PXIeRingStopping(control)==0
                else {throw ScopeError("未触发报告中的设备或数据计数异常")}
                return
            }
            if state==PXIeRingRunning || state==PXIeRingDone {
                let n=Int(PXIeRingCount(header))
                guard header.pointee.api==PXIeStampAPI,header.pointee.registry==id,
                      header.pointee.limit==limit,header.pointee.divisor==periodNS*5/4,
                      n>=writer.frames,n<=limit,n-writer.frames<=layout.slots else {
                    throw ScopeError("连续流设备标识或窗口计数异常")
                }
                if stop.requested {PXIeRingStop(control)}
                while writer.frames<n {
                    try autoreleasepool {
                        let i=writer.frames
                        let address:UnsafeRawPointer?
                        if layout.doubleWindow {
                            address=PXIeDoubleRead(header,control,id,UInt32(i)).map {UnsafeRawPointer($0)}
                        } else {
                            address=PXIeRingRead(header,control,id,UInt32(limit),UInt32(i)).map {UnsafeRawPointer($0)}
                        }
                        guard let f=address else {
                            throw ScopeError("连续流第 \(i+1) 窗无法安全读取")
                        }
                        if i==0 && writer.version>=231 && RingReport.frontClock(writer.seconds,version:writer.version) {
                            var live=PXIeRingLiveClock()
                            if PXIeReadLiveClock(header,id,UInt32(method),&live) != 0 {
                                previewClock=StreamPreviewClock(live)
                            }
                        }
                        if layout.doubleWindow && previewClock==nil {
                            throw ScopeError("大窗口缺少前端和时钟回读")
                        }
                        let copy=Data(bytes:f,count:layout.incoming)
                        let time=(DispatchTime.now().uptimeNanoseconds-start.uptimeNanoseconds)/1000
                        let published=PXIeRingCount(header)
                        try writer.append(copy,receivedUS:time,published:published)
                        guard PXIeRingAcknowledge(control,UInt32(i)) != 0 else {
                            throw ScopeError("连续流第 \(i+1) 窗确认失败")
                        }
                        // The producer may reuse this slot immediately after ACK.
                        // Use the private copy for both the plot and the counters.
                        let (end,progress)=copy.withUnsafeBytes { raw in
                            (Int(raw.loadUnaligned(fromByteOffset:12,as:UInt32.self)),
                             Int(raw.loadUnaligned(fromByteOffset:24,as:UInt32.self)))
                        }
                        // One wide read has one hardware cursor and end time.
                        // Both views use them, with a 256-byte look-ahead each.
                        for part in 0..<layout.units {
                            let start=PXIeRingWords*8+part*PXIeStreamBlockBytes
                            let samples=copy.subdata(in:start..<(start+PXIeStreamWindowBytes))
                            if let next=try preview.accept(i*layout.units+part,samples) {
                                receive(ScopeUpdate(card:card,index:next.0,atUS:end,progress:progress,data:next.1,
                                                    target:target,divisor:periodNS*5/4,previewClock:previewClock))
                            }
                        }
                        if stop.requested {PXIeRingStop(control)}
                    }
                }
                if state==PXIeRingDone {
                    guard preview.finished else {throw ScopeError("连续流跨界预览数据不完整")}
                    return
                }
            } else if state != 0 {
                throw ScopeError("驱动拒绝连续流，已复制 \(writer.frames) 窗，不发布记录")
            }
            if leaving {throw ScopeError("驱动未提交完整的停机报告")}
            leaving=returned.wait(timeout:.now() + .microseconds(500)) == .success
        }
        throw ScopeError("连续流超时，已请求停止")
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
              MemoryLayout<PXIeRingHeader>.size==424,header.pointee.duo==0,
              PXIeDuoOffer(header)==0,PXIeDuoReleased(control)==0,PXIeDuoCancelled(control)==0,
              PXIeRingState(header)==0,PXIeRingCount(header)==0,
              PXIeRingCopied(control)==0,PXIeRingStopping(control)==0 else {
            throw ScopeError("已取消启动或连续流连接并非初始状态")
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
            throw ScopeError("连续流结束状态不完整或意外提前结束")
        }
        func words(_ vector:Int)->[UInt64] {
            (0..<16).map {UnsafeRawPointer(header).load(fromByteOffset:32+128*vector+8*$0,as:UInt64.self)}
        }
        let summary=words(0),last=words(1),trace=words(2)
        guard result==summary else {throw ScopeError("连续流共享区与驱动返回值不符")}
        let closedCommands=commands?.close() ?? true, closedPayload=payload?.close() ?? true
        guard closedCommands && closedPayload else {throw ScopeError("连续流映射未完全释放")}
        let origin=payload==nil ? "fixture":"directDMA"
        if quiet {
            return .quiet(try writer.finishNoStart(summary:summary,control:last,trace:trace,origin:origin,front:try front()))
        }
        return .file(try writer.finish(summary:summary,control:last,trace:trace,origin:origin,front:try front()))
    }
}

/// DMA copies for the same interval remain in the archive. The live display
/// receives one update per logical block, including its trailing overlap.
struct RingPreviewJoiner {
    let limit:Int
    var circular:Bool { limit==PXIeFlowLimit || limit==PXIeLongFlowLimit }
    private var next=0
    private var prefix:Data?
    init(limit:Int) {self.limit=limit}
    var finished:Bool { !circular || (prefix==nil && PXIeFlowComplete(UInt32(next)) != 0) }
    mutating func accept(_ index:Int,_ samples:Data) throws -> (Int,Data)? {
        guard index==next, index<limit,(circular || limit<=PXIeRingMaxCount),
              samples.count==PXIeStreamWindowBytes else {throw ScopeError("连续流跨界预览数据不完整")}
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
            else {throw ScopeError("连续流跨界预览数据不完整")}
            block.append(samples.prefix(PXIeStreamWindowBytes-block.count))
            prefix=nil
            return (blockIndex,block)
        default:
            return (blockIndex,samples)
        }
    }
}
