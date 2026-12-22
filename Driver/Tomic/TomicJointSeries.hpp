#pragma once
#include <stdint.h>
#include "../../Shared/Headers/TopazAPI.h"

namespace topaz::analog::jointBurst {

// Optional four-record series. The original scalar remains in the low
// 16 bits. A zero high half still requests the original one-shot path.
// No value here is a register, duration, slot index or DMA address.
struct PassRequest {
    uint64_t wire;
    static constexpr unsigned limit=PXIeJointSeriesLimit;
    static constexpr uint64_t mask=(uint64_t(1)<<61)-1;
    static_assert(limit==4 && !(PXIeJointSeriesTag&255u));
    constexpr unsigned pass() const {return unsigned(wire>>32)&255u;}
    constexpr uint64_t base() const {return wire&0xffff;}
    constexpr bool valid() const {
        return pass() && pass()<=limit && wire==(uint64_t(PXIeJointSeriesTag+pass())<<32 | base());
    }
    static constexpr uint64_t receipt(unsigned n,uint64_t previous) {
        return n && n<=limit && previous<=mask && (n==1)==(previous==0) ?
               uint64_t(n)<<61 | previous : 0;
    }
};

// This is service-owned and is accessed under the same lock as fullPhase.
// Only this card's parsed event words advance the reference, and only the
// client that committed the last page can acknowledge the archived file.
struct Series {
    unsigned pass=0;
    uint64_t previous=0,first=0,last=0;
    bool archived=false;

    constexpr uint64_t ticket() const {return PassRequest::receipt(pass,previous);}
    constexpr bool complete() const {
        return ticket() && previous<first && first<last && last<=PassRequest::mask;
    }
    constexpr bool fresh() const {return !pass && !previous && !first && !last && !archived;}
    constexpr bool next() const {return complete() && archived && pass<PassRequest::limit;}
    constexpr bool allows(unsigned n) const {return n==pass+1 && (fresh() || next());}
    bool open(unsigned n) {
        if (!allows(n)) return false;
        previous=last;
        first=last=0;
        pass=n;
        archived=false;
        return true;
    }
    bool observed(uint64_t claim,uint64_t start,uint64_t begin,uint64_t end) {
        if (!claim || claim!=ticket() || first || last || archived || (previous && start<=previous) ||
            start>=begin || begin>=end || end>PassRequest::mask) return false;
        first=begin;
        last=end;
        return true;
    }
    bool acknowledge(uint64_t claim) {
        if (!complete() || archived || claim!=ticket()) return false;
        archived=true;
        return true;
    }
    constexpr bool admitsCommitted(uint64_t selector) const {
        if (!complete()) return false;
        return selector==PXIeJointBurstCommit ? !archived :
               selector==PXIeJointBurstBegin && next();
    }
};
}
