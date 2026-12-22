#pragma once
#if !defined(PXIE_TEST_BACKPLANE) || !defined(PXIE_FAKE_DMA_OBJECTS)
#error Test-only stand-in. Do not add this directory to the extension search path.
#endif

struct IOService {};
struct IOAddressSegment { uint64_t address,length; };
enum : uint32_t {
    kIOReturnSuccess=0, kIOReturnBadArgument=0xbad, kIOReturnNoMemory=0x100,
    kIOReturnOverrun=0x101, kIOMemoryDirectionIn=1,kIOMemoryDirectionOut=2,
    kIODMACommandCreateNoOptions=0, kIODMACommandPrepareForDMANoOptions=0,
    kIODMACommandCompleteDMANoOptions=0
};

struct MockDriver {
    ::Window *bus=nullptr;
    uint32_t online=1;
    unsigned buffers=0,commands=0,addresses=0,prepares=0,completes=0;
    unsigned freed=0,active=0,attempt=0,fail=0,segmentFault=0,turn=0;
    unsigned differentAddress=0,shortAddress=0,shortSegment=0;
    bool detached=false;
    bool stop() { return ++attempt==fail; }
};
inline MockDriver mock;

struct IOBufferMemoryDescriptor {
    unsigned i,bytes;
    static uint32_t Create(unsigned direction,unsigned size,unsigned alignment,IOBufferMemoryDescriptor **out) {
        const unsigned slot=mock.buffers;
        assert(slot<3 && !alignment && !*out && !mock.bus->cmd);
        assert(direction==(slot ? 2u:1u) && size==(slot ? page:unsigned(PXIeWaveBufferBytes)));
        if (mock.stop()) return kIOReturnNoMemory;
        *out=new IOBufferMemoryDescriptor{mock.buffers++,size};
        return 0;
    }
    uint32_t SetLength(unsigned n) {
        assert(n==bytes && !mock.turn);
        return mock.stop() ? kIOReturnBadArgument:0u;
    }
    uint32_t GetAddressRange(IOAddressSegment *range) {
        assert(!mock.bus->cmd && !(mock.active&(1u<<i)));
        ++mock.addresses;
        if (mock.stop()) return kIOReturnBadArgument;
        range->address=uintptr_t(mock.bus->data[i]) + (mock.differentAddress==i+1 ? 128:0);
        range->length=bytes-(mock.shortAddress==i+1 ? 128:0);
        return 0;
    }
    void release() {
        assert(!(mock.active&(1u<<i)) || mock.detached);
        ++mock.freed;
        delete this;
    }
};
