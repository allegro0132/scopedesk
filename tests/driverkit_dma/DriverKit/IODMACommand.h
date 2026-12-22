#pragma once
#include "IOBufferMemoryDescriptor.h"

struct IODMACommandSpecification { unsigned maxAddressBits; };
struct IODMACommand {
    unsigned i;
    static uint32_t Create(IOService *,unsigned options,IODMACommandSpecification *spec,IODMACommand **out) {
        assert(!options && !*out && !mock.turn && mock.commands<3 && spec->maxAddressBits==64);
        if (mock.stop()) return kIOReturnNoMemory;
        *out=new IODMACommand{mock.commands++};
        return 0;
    }
    uint32_t PrepareForDMA(unsigned options,IOBufferMemoryDescriptor *buffer,unsigned offset,
                           unsigned size,uint64_t *flags,uint32_t *count,IOAddressSegment *segments) {
        assert(!options && !offset && i==buffer->i && buffer->bytes==size);
        assert(!*flags && *count==maxSegments && !(mock.active&(1u<<i)));
        assert(!mock.bus->cmd && mock.bus->prepared==i && !mock.bus->completed);
        if (mock.stop()) return kIOReturnBadArgument;
        Mapping m{};
        m.capacity=size;
        m.bytes=mock.bus->data[i];
        assert(!mock.bus->prepare(i,m));
        ++mock.prepares;
        mock.active|=1u<<i;
        *flags=m.flags;
        *count=mock.segmentFault==i+1 ? maxSegments+1:m.count;
        segments[0]={m.parts[0].address+(mock.bus->overlap==4 && i==2 ? 1u:0u),size+(mock.shortSegment==i+1 ? 128u:0u)};
        return 0;
    }
    uint32_t CompleteDMA(unsigned options) {
        assert(!options && (mock.active&(1u<<i)));
        assert(!mock.bus->complete(i));
        if (mock.stop()) return kIOReturnBadArgument;
        ++mock.completes;
        mock.active&=~(1u<<i);
        return 0;
    }
    void release() {
        assert(!(mock.active&(1u<<i)) || mock.detached);
        ++mock.freed;
        delete this;
    }
};
