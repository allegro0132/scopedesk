import Foundation
import IOKit

/// CPU-only single-use ticket. Opened before B starts, and unmapped
/// after joining both driver calls. It is never a capture buffer.
final class TriggerBarrier {
    private let page:UnsafeMutablePointer<PXIeBarrier>
    private let conn:io_connect_t
    private let address:mach_vm_address_t
    private var closed=false
    init(_ channel:io_connect_t) throws {
        var addr:mach_vm_address_t=0,size:mach_vm_size_t=0
        let result=IOConnectMapMemory64(channel,UInt32(PXIeBarrierMemory),mach_task_self_,
                                        &addr,&size,IOOptionBits(kIOMapAnywhere))
        guard result==KERN_SUCCESS else { throw ScopeError("Could not create the dual-board handoff page, status \(result)") }
        guard size==PXIeBarrierBytes,addr>0,addr<=UInt64(Int.max),addr%8==0,
              let data=UnsafeMutablePointer<PXIeBarrier>(bitPattern:UInt(addr)),
              PXIeWaiting(data)==0,PXIeReleased(data)==0 else {
            IOConnectUnmapMemory64(channel,UInt32(PXIeBarrierMemory),mach_task_self_,addr)
            throw ScopeError("Invalid dual-board handoff page state")
        }
        conn=channel
        page=data
        address=addr
    }
    func cancel() {
        if !closed { PXIeCancel(page) }
    }
    func confirm(_ ticket:UInt64) throws {
        guard !closed,ticket>0,ticket<UInt64.max else { throw ScopeError("Invalid receiving board wait time") }
        let deadline=DispatchTime.now() + .milliseconds(55)
        while DispatchTime.now()<deadline {
            let waiting=PXIeWaiting(page)
            if waiting>0 {
                guard waiting==ticket,PXIeAnswer(page,ticket)==1 else { break }
                return
            }
            Thread.sleep(forTimeInterval:0.0002)
        }
        throw ScopeError("Receiver has not completed both segments or the handoff expired")
    }
    @discardableResult func close() -> Bool {
        if closed {return true}
        cancel()
        closed=true
        return IOConnectUnmapMemory64(conn,UInt32(PXIeBarrierMemory),mach_task_self_,address)==KERN_SUCCESS
    }
    deinit { close() }
}
