#pragma once
#include <stdint.h>
#include <stddef.h>

// Private to one authenticated connection. A CPU-only notification used
// when B has finished both slots and A has already released its DMA link.
// No caller-provided length, address, selector or hardware data is read.
enum {
    PXIeBarrierMemory=0x5160b002u,
    PXIeBarrierBytes=16384,
    PXIeBarrierLimitUS=110000,
    PXIeBarrierMaxPolls=550
};
typedef struct PXIeBarrier {
    uint64_t waiting;
    uint64_t released;
} PXIeBarrier;
static inline uint64_t PXIeWaiting(const PXIeBarrier *p) {
    return p ? __atomic_load_n(&p->waiting,__ATOMIC_ACQUIRE) : 0;
}
static inline uint64_t PXIeReleased(const PXIeBarrier *p) {
    return p ? __atomic_load_n(&p->released,__ATOMIC_ACQUIRE) : 0;
}
static inline int PXIeOffer(PXIeBarrier *p,uint64_t ticket) {
    if (!ticket || !p || ticket==UINT64_MAX || PXIeReleased(p)) return 0;
    uint64_t zero=0;
    return __atomic_compare_exchange_n(&p->waiting,&zero,ticket,0,__ATOMIC_RELEASE,__ATOMIC_RELAXED);
}
static inline int PXIeAnswer(PXIeBarrier *p,uint64_t ticket) {
    if (!ticket || !p || ticket==UINT64_MAX || PXIeWaiting(p)!=ticket) return 0;
    uint64_t zero=0;
    return __atomic_compare_exchange_n(&p->released,&zero,ticket,0,__ATOMIC_RELEASE,__ATOMIC_RELAXED);
}
static inline void PXIeCancel(PXIeBarrier *p) {
    if (p) {
        uint64_t zero=0;
        __atomic_compare_exchange_n(&p->released,&zero,UINT64_MAX,0,__ATOMIC_RELEASE,__ATOMIC_RELAXED);
    }
}

#ifdef __cplusplus
namespace topaz::cross {
struct Barrier {
    PXIeBarrier *page;
    uint64_t opened=0,confirmed=0;
    unsigned polls=0;

    bool fresh() const {
        return page && !opened && !confirmed && !polls && !PXIeWaiting(page) && !PXIeReleased(page);
    }
    template<class Timer,class Check>
    bool wait(uint64_t ticket,Timer &timer,Check ready) {
        if (!fresh() || !ticket || ticket==UINT64_MAX || !ready()) return false;
        opened=timer.nowUS();
        if (opened<ticket || opened-ticket>=220000) return false;
        if (!PXIeOffer(page,ticket)) return false;
        for (;polls<PXIeBarrierMaxPolls;) {
            ++polls;
            if (!ready() || PXIeWaiting(page)!=ticket) return false;
            const auto response=PXIeReleased(page);
            const auto now=timer.nowUS();
            if (now<opened || now-opened>=PXIeBarrierLimitUS || now-ticket>=320000) return false;
            if (response) {
                if (response!=ticket) return false;
                confirmed=now;
                return true;
            }
            timer.delayUS(200);
        }
        return false;
    }
};
static_assert(sizeof(PXIeBarrier)==16 && __atomic_always_lock_free(sizeof(uint64_t),nullptr));
} // namespace topaz::cross
#endif

