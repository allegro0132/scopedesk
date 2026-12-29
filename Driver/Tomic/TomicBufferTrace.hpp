#pragma once
#include "TomicFullBatch.hpp"

namespace topaz::analog::fullRate {
// Lives entirely in the reserved gap after a read-only waveform page.
// Only CPU metadata. No new DMA mapping, no change to saved waveforms.
// Written by the driver, consumed after its synchronous call returns.
struct BufferTrace {
    uint64_t format,entry,page,count;
    PXIeRollingDMA slots[PXIeBufferTraceSlots];
    void clear() {__builtin_memset(static_cast<void*>(this),0,sizeof *this);}
    template<class Wave> bool append(const Wave &w) {
        if (!w.traceBuffer || count>=PXIeBufferTraceSlots) return false;
        auto t=w.progress;
        t.index=unsigned(count);
        t.bytes=w.limit;
        const uint64_t begin=count ? slots[count-1].doneUS:0;
        if (!PXIeRollingDMAValid(&t,t.index,t.bytes,begin,t.doneUS,w.bus.masterUS)) return false;
        slots[count++]=t;
        return true;
    }
    bool publish(const Page &p,uint64_t id,uint64_t sequence) {
        if (format || !id || p.receipt[1]!=id || !sequence || p.receipt[2]!=sequence ||
            (p.receipt[15]==PXIeJointBlocksTag ? !count:(p.receipt[15] || count<Page::logical)) ||
            count>Page::capacity || p.receipt[3]!=count) return false;
        for (unsigned i=0;i<count;++i) {
            const auto &record=p.transfers[i];
            if ((record.header[5]>>32)!=slots[i].bytes ||
                (record.bus.link[PXIeLinkTiming]>>32)<slots[i].doneUS-slots[i].issuedUS) return false;
        }
        entry=id;
        page=sequence;
        format=dma::pair(PXIeStampAPI,PXIeBufferTraceTag);
        return true;
    }
};
static_assert(sizeof(PXIeRollingDMA)==48 && Page::capacity==PXIeBufferTraceSlots);
static_assert(sizeof(BufferTrace)==32+48*PXIeBufferTraceSlots &&
              sizeof(Page)+sizeof(BufferTrace)<=PXIeDepthMemoryBytes && sizeof(Page)%alignof(BufferTrace)==0);
} // namespace topaz::analog::fullRate
