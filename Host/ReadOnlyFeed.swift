import Foundation
import IOKit

/// The client receives immutable copies, never DMA pages or a BAR. The
/// polling worker only reads shared memory and makes no user-client calls.
struct ScopeUpdate: Sendable {
    let card:String
    let index:Int
    let atUS:Int
    let progress:Int
    let data:Data
    var target:Int=PXIeStreamBlocks
    var divisor:Int=PXIeStreamDivisor
    var previewClock:StreamPreviewClock?=nil
    var hostBytesPerSecond:Int?=nil
}

final class ReadOnlyFeed: @unchecked Sendable {
    private let conn:io_connect_t
    private let address:mach_vm_address_t
    private let base:UnsafePointer<PXIeFeedHeader>
    private let registry:UInt64
    private let card:String
    private let end=DispatchSemaphore(value:0)
    private let group=DispatchGroup()
    private let started=DispatchSemaphore(value:0)
    // Written by poll() only. The acquirer waits for its worker before
    // exposing the immutable payloads or releasing the mapping.
    private var windows=[ScopeUpdate]()
    private var failed=false
    private var closed=false,used=false
    private var receivedUS=[UInt64]()
    private var availableAtReceipt=[Int]()
    private(set) var initialBlockCount=0
    private(set) var liveBlocks=0

    init(_ conn:io_connect_t,registry:UInt64,card:String) throws {
        var address=mach_vm_address_t(0),size=mach_vm_size_t(0)
        let result=IOConnectMapMemory64(conn,UInt32(PXIeFeedMemory),mach_task_self_,&address,&size,
                                        IOOptionBits(kIOMapAnywhere|kIOMapReadOnly))
        guard result==KERN_SUCCESS else { throw ScopeError("Could not create a read-only preview buffer (\(result))") }
        guard address>0, address<=UInt64(Int.max),address%8==0, size==PXIeFeedBytes,
              let p=UnsafePointer<PXIeFeedHeader>(bitPattern:UInt(address)),
              PXIeFeedState(p)==0, PXIeFeedCount(p)==0 else {
            IOConnectUnmapMemory64(conn,UInt32(PXIeFeedMemory),mach_task_self_,address)
            throw ScopeError("Invalid preview buffer length or state")
        }
        self.conn=conn
        self.card=card
        self.registry=registry
        self.address=address
        base=p
    }
    #if PXIE_TEST_PREVIEW
    init(testing base:UnsafePointer<PXIeFeedHeader>,registry:UInt64) {
        conn=0; address=0; self.registry=registry; card="A"; self.base=base
    }
    #endif
    @discardableResult
    func close() -> Bool {
        if closed {return true}
        closed=true
        if address==0 {return true}
        return IOConnectUnmapMemory64(conn,UInt32(PXIeFeedMemory),mach_task_self_,address)==KERN_SUCCESS
    }
    deinit { close() }
    private func poll(_ receive:@Sendable (ScopeUpdate)->Void) {
        let origin=DispatchTime.now()
        let deadline=origin + .seconds(4)
        windows.reserveCapacity(PXIeStreamBlocks)
        var leaving=false
        started.signal()
        while DispatchTime.now()<deadline {
            let state=Int(PXIeFeedState(base))
            if state==PXIeFeedRejected { failed=true;return }
            let count=Int(PXIeFeedCount(base))
            if count>windows.count && state != 0 {
                guard count<=PXIeStreamBlocks else { failed=true;return }
                while windows.count<count {
                    let i=windows.count
                    guard let b=PXIeFeedRead(base,registry,UInt32(i)),
                          let offset=MemoryLayout<PXIeFeedBlock>.offset(of: \.data) else { failed=true;return }
                    let data=Data(bytes:UnsafeRawPointer(b).advanced(by:offset),count:PXIeStreamWindowBytes)
                    let time=Int(b.pointee.atUS),progress=Int(b.pointee.rawBytes)
                    if let prev=windows.last {
                        guard time>prev.atUS,progress>prev.progress,
                              prev.data.suffix(PXIeStreamOverlap)==data.prefix(PXIeStreamOverlap) else {
                            failed=true;return
                        }
                    }
                    let entry=ScopeUpdate(card:card,index:i,atUS:time,progress:progress,data:data)
                    windows.append(entry)
                    receivedUS.append((DispatchTime.now().uptimeNanoseconds-origin.uptimeNanoseconds)/1000)
                    // Count a live window only if the producer had not
                    // published its last block when the copy completed.
                    let observed=Int(PXIeFeedCount(base))
                    availableAtReceipt.append(observed)
                    if observed<PXIeStreamBlocks {
                        liveBlocks+=1
                        if liveBlocks==1 { initialBlockCount=observed }
                    }
                    receive(entry)
                }
            }
            if state==PXIeFeedComplete || leaving {
                failed=(state != PXIeFeedComplete || windows.count != PXIeStreamBlocks)
                return
            }
            leaving=end.wait(timeout:.now() + .microseconds(500)) == .success
        }
        failed=true
    }

    func capture(_ receive:@escaping @Sendable (ScopeUpdate)->Void,
                 perform:() throws -> [UInt64]) throws -> [UInt64] {
        guard !closed,!used else {throw ScopeError("Preview connection has closed or already been used")}
        used=true
        DispatchQueue.global(qos:.userInitiated).async(group:group) { self.poll(receive) }
        started.wait()
        defer { end.signal(); group.wait() }
        return try perform()
    }

    func proof(_ stream:StreamBlocks) throws -> StreamBlocks.Preview {
        guard stream.verified,stream.card==card,stream.windows.count==PXIeStreamBlocks,
              stream.registryID=="0x"+String(registry,radix:16),
              try matches({ i in
                 let b=stream.windows[i]
                 return (b.endUS,b.before.rawBytes,try b.wave.data())
              }) else {throw ScopeError("Preview differs from the sealed driver cache")}
        let proof=StreamBlocks.Preview(receivedUS:receivedUS,availableAtReceipt:availableAtReceipt,
            initialBatch:initialBlockCount,beforeLastWindow:liveBlocks,checkedBytes:windows.count*PXIeStreamWindowBytes)
        guard proof.valid else {throw ScopeError("Invalid preview progress or window count")}
        return proof
    }

    func matches(_ read: (Int) throws -> (Int,Int,Data)) rethrows -> Bool {
        guard !closed,used,!failed,windows.count==PXIeStreamBlocks,PXIeFeedState(base)==PXIeFeedComplete,
              Int(PXIeFeedCount(base))==PXIeStreamBlocks else { return false }
        for block in windows {
            let (time,progress,data)=try read(block.index)
            guard time==block.atUS,progress==block.progress,data==block.data else { return false }
        }
        return true
    }
}


extension ScopeUpdate {
    /// Ignore the 256-byte overlap when plotting this window.
    func columns()->[[Int16]] {
        guard data.count==PXIeStreamWindowBytes else {return []}
        return data.withUnsafeBytes { raw -> [[Int16]] in
            var result=[[Int16]]()
            for lane in 0..<4 {
                let column=stride(from:lane*2,to:PXIeStreamBlockBytes,by:8).map { i in
                    Int16(littleEndian:raw.loadUnaligned(fromByteOffset:i,as:Int16.self))>>6
                }
                result.append(column)
            }
            return result
        }
    }
}

/// A slow view must never queue an unbounded number of updates.
final class PreviewMailbox: @unchecked Sendable {
    private var value:ScopeUpdate?
    private let lock=NSLock()
    func accept(_ next:ScopeUpdate) {
        lock.lock()
        value=next
        lock.unlock()
    }
    func latest()->ScopeUpdate? {
        lock.lock()
        defer {lock.unlock()}
        return value
    }
}

