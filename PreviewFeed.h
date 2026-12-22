#pragma once
#include "TopazAPI.h"
#include <stdint.h>
#include <stddef.h>

// A new read-only client view per connection. Neither this buffer nor
// any address in the view is ever submitted to a PCI DMA engine.
// All slots are immutable once published. There is no wrap or producer
// backpressure, even if the UI thread is suspended for the entire run.
enum {
    PXIeFeedMemory=0x5160f001u,
    PXIeFeedPage=16384,
    PXIeFeedRunning=1,
    PXIeFeedComplete=2,
    PXIeFeedRejected=3,
    PXIeFeedStride=32768,
    PXIeFeedBytes=PXIeFeedPage+PXIeFeedStride*PXIeStreamBlocks
};
typedef struct PXIeFeedHeader {
    uint64_t api,registry;
    uint32_t state,published;
} PXIeFeedHeader;
typedef struct PXIeFeedBlock {
    uint32_t sequence,offset,rawBytes,atUS;
    uint64_t data[PXIeStreamWindowBytes/8];
} PXIeFeedBlock;

static inline uint32_t PXIeFeedState(const PXIeFeedHeader *header) {
    return header ? __atomic_load_n(&header->state,__ATOMIC_ACQUIRE) : 0;
}
static inline uint32_t PXIeFeedCount(const PXIeFeedHeader *header) {
    return header ? __atomic_load_n(&header->published,__ATOMIC_ACQUIRE) : 0;
}
static inline const PXIeFeedBlock *PXIeFeedRead(const PXIeFeedHeader *header,uint64_t registry,uint32_t index) {
    if (!header || !registry || index>=PXIeStreamBlocks) return NULL;
    uint32_t status=PXIeFeedState(header);
    if ((status!=PXIeFeedRunning && status!=PXIeFeedComplete) ||
        header->api!=PXIeStampAPI || header->registry!=registry) return NULL;
    uint32_t count=PXIeFeedCount(header);
    if (index>=count || count>PXIeStreamBlocks ||
        (status==PXIeFeedComplete && count!=PXIeStreamBlocks)) return NULL;
    const PXIeFeedBlock *b=(const PXIeFeedBlock *)((const uint8_t*)header+PXIeFeedPage+index*PXIeFeedStride);
    if (b->sequence!=index+1 || b->offset!=index*PXIeStreamBlockBytes ||
        b->rawBytes<b->offset+PXIeStreamWindowBytes+PXIeStreamGuard+64 ||
        b->rawBytes>=PXIeStreamStride-PXIeStreamGuard || !b->atUS || b->atUS>=PXIeStreamDeadlineUS) return NULL;
    return b;
}
#ifdef __cplusplus
namespace topaz::preview {
struct Feed {
    PXIeFeedHeader *base;
    uint32_t next=0;
    static_assert(sizeof(PXIeFeedBlock)<=PXIeFeedStride && sizeof(PXIeFeedHeader)<=PXIeFeedPage);
    static_assert(__atomic_always_lock_free(sizeof(uint32_t),nullptr));
    bool begin(uint64_t registry) {
        if (!base || !registry || next || PXIeFeedState(base) || PXIeFeedCount(base)) return false;
        base->api=PXIeStampAPI;
        base->registry=registry;
        __atomic_store_n(&base->state,PXIeFeedRunning,__ATOMIC_RELEASE);
        return true;
    }
    bool append(unsigned index,uint32_t progress,uint32_t elapsed,const uint64_t *samples) {
        if (PXIeFeedState(base)!=PXIeFeedRunning || !samples || index!=next || next>=PXIeStreamBlocks ||
            progress<index*PXIeStreamBlockBytes+PXIeStreamWindowBytes+PXIeStreamGuard+64 ||
            progress>=PXIeStreamStride-PXIeStreamGuard || !elapsed || elapsed>=PXIeStreamDeadlineUS) return false;
        auto *p=reinterpret_cast<uint8_t*>(base)+PXIeFeedPage+index*PXIeFeedStride;
        auto *b=reinterpret_cast<PXIeFeedBlock*>(p);
        b->sequence=index+1;
        b->offset=index*PXIeStreamBlockBytes;
        b->rawBytes=progress;
        b->atUS=elapsed;
        for (unsigned i=0;i<PXIeStreamWindowBytes/8;++i) b->data[i]=samples[i];
        __atomic_store_n(&base->published,++next,__ATOMIC_RELEASE);
        return true;
    }
    void finish(bool success) {
        if (PXIeFeedState(base)!=PXIeFeedRunning) return;
        bool done=success && next==PXIeStreamBlocks;
        __atomic_store_n(&base->state,done?PXIeFeedComplete:PXIeFeedRejected,__ATOMIC_RELEASE);
    }
};
} // namespace topaz::preview
#endif

