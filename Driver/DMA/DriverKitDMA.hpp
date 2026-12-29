#pragma once
#include <DriverKit/IOBufferMemoryDescriptor.h>
#include <DriverKit/IODMACommand.h>
#include "DMAMap.hpp"

namespace topaz::dma {
// Caller completes each prepared mapping before destroying its owner. The
// descriptor test retains ownership if the device cannot prove quiescence.
class MapBackend {
    IOService *device;
    const uint32_t *live;
    IOBufferMemoryDescriptor *buffers[4]{};
    IODMACommand *commands[4]{};
    uint32_t sizes[4]{};
public:
    explicit MapBackend(IOService *d,const uint32_t *up=nullptr) : device(d), live(up) {}
    bool online() const { return live && __atomic_load_n(live,__ATOMIC_ACQUIRE); }
    MapBackend(const MapBackend &) = delete;
    MapBackend &operator=(const MapBackend &) = delete;
    ~MapBackend() {
        for (int i = 3; i >= 0; --i) {
            if (commands[i]) commands[i]->release();
            if (buffers[i]) buffers[i]->release();
        }
    }
    uint32_t allocate(unsigned i, bool list, Mapping &m) {
        static_assert(kIOMemoryDirectionOut == 2 && kIOMemoryDirectionIn == 1);
        if (i >= 4 || buffers[i] || commands[i] || !m.capacityOK(list) || (i && m.capacity!=page)) return uint32_t(kIOReturnBadArgument);
        sizes[i] = m.capacity;
        auto rc = IOBufferMemoryDescriptor::Create(list ? kIOMemoryDirectionOut : kIOMemoryDirectionIn,
                                                    sizes[i],0,&buffers[i]);
        if (rc != kIOReturnSuccess) return uint32_t(rc);
        if (!buffers[i]) return uint32_t(kIOReturnNoMemory);
        rc = buffers[i]->SetLength(sizes[i]);
        if (rc != kIOReturnSuccess) return uint32_t(rc);
        IOAddressSegment cpu{};
        rc = buffers[i]->GetAddressRange(&cpu);
        if (rc != kIOReturnSuccess) return uint32_t(rc);
        if (!cpu.address || cpu.length != sizes[i]) return uint32_t(kIOReturnBadArgument);
        m.bytes = reinterpret_cast<uint8_t *>(cpu.address);
        IODMACommandSpecification spec{};
        spec.maxAddressBits = 64;
        rc = IODMACommand::Create(device,kIODMACommandCreateNoOptions,&spec,&commands[i]);
        if (rc != kIOReturnSuccess) return uint32_t(rc);
        return commands[i] ? 0 : uint32_t(kIOReturnNoMemory);
    }
    // WindowObjects calls this only after all three CompleteDMA calls
    // and the previous window's full link checks. No IOVA is cached.
    uint32_t refresh(unsigned i,bool list,Mapping &m) {
        if (i>=3 || !online() || !commands[i] || !buffers[i] || list!=(i!=0) ||
            m.prepared || m.bytes || sizes[i]!=m.capacity || !m.capacityOK(list) ||
            (list ? sizes[i]!=page:(sizes[i]!=page && sizes[i]!=PXIeWaveBufferBytes && sizes[i]!=PXIeBulkBufferBytes && sizes[i]!=PXIeLargeBufferBytes && sizes[i]!=PXIeEightBufferBytes))) return uint32_t(kIOReturnBadArgument);
        IOAddressSegment cpu{};
        const auto rc=buffers[i]->GetAddressRange(&cpu);
        if (rc!=kIOReturnSuccess) return uint32_t(rc);
        if (!cpu.address || cpu.length!=sizes[i]) return uint32_t(kIOReturnBadArgument);
        m.bytes=reinterpret_cast<uint8_t *>(cpu.address);
        return 0;
    }
    uint32_t prepare(unsigned i, Mapping &m) {
        if (i >= 4 || !commands[i] || !buffers[i] || !sizes[i] || m.capacity!=sizes[i] || m.prepared)
            return uint32_t(kIOReturnBadArgument);
        IOAddressSegment segments[maxSegments]{};
        m.count = maxSegments;
        auto rc = commands[i]->PrepareForDMA(kIODMACommandPrepareForDMANoOptions,buffers[i],
                                             0,sizes[i],&m.flags,&m.count,segments);
        if (rc != kIOReturnSuccess) return uint32_t(rc);
        m.prepared = true;
        if (m.count > maxSegments) return uint32_t(kIOReturnOverrun);
        for (uint32_t j = 0; j < m.count; ++j) {
            if (segments[j].length > sizes[i]) return uint32_t(kIOReturnOverrun);
            m.parts[j] = {segments[j].address, uint32_t(segments[j].length)};
        }
        return 0;
    }
    uint32_t complete(unsigned i) {
        return uint32_t(commands[i]->CompleteDMA(kIODMACommandCompleteDMANoOptions));
    }
};
} // namespace topaz::dma
