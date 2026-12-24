#pragma once
#include "TomicProbePulse.hpp"

namespace topaz::stream {
// Exclusive idle session. No capture, bus mastering, or host-supplied
// routing values. Only the app's heartbeat can renew the output lease.
struct ContinuousPFI {
    static constexpr uint64_t leaseUS=1000000;
    template<class IO> static bool run(IO &io,PXIeRingControl *page) {
        if (!page || PXIeDuoCancelled(page) ||
            PXIePFI1Active(page) || !PXIeRingCopied(page)) return false;
        if (PXIeRingStopping(page)) return PXIeRingStopping(page)==1;
        auto beat=PXIeRingCopied(page);
        auto last=io.timer.nowUS();
        ProbePulse pulse{};
        auto check=[&](uint32_t reg,uint32_t expected) {
            uint32_t value=0;
            return io.get(reg,value) && value==expected;
        };
        if (!ProbePulse::decoded(io) || !check(0,0xc0107ad0) || !check(0x448,32) ||
            !check(0x20000,0x4f68696f) || !check(0x20010,0x728) ||
            !pulse.pins(io,false) || !ProbePulse::decoded(io)) return false;
        if (PXIeRingStopping(page)) return PXIeRingStopping(page)==1;

        // A failed write can still have reached the card. Always unwind
        // attempted writes, even if the following readback fails.
        pulse.routed=true;
        bool good=io.put(ProbePulse::pin,ProbePulse::drive) && pulse.pins(io,true) &&
                  ProbePulse::decoded(io);
        if (good) {
            pulse.started=true;
            good=io.put(ProbePulse::counter,2) && pulse.pins(io,true);
        }
        if (good) __atomic_store_n(&page->released,1u,__ATOMIC_RELEASE);
        bool expired=false;
        while (good && !PXIeRingStopping(page)) {
            io.timer.delayUS(20000);
            const auto now=io.timer.nowUS();
            const auto next=PXIeRingCopied(page);
            good=now>=last && !PXIeDuoCancelled(page) &&
                 PXIePFI1Active(page)==1 && pulse.pins(io,true);
            // Expiry is a normal stop only after verified cleanup. Never
            // accept a late heartbeat to restart an expired session.
            if (now-last>=leaseUS) {expired=true;break;}
            if (beat!=next) {last=now;beat=next;}
        }
        const bool clean=pulse.release(io,last);
        __atomic_store_n(&page->released,0u,__ATOMIC_RELEASE);
        return good && clean && (expired || PXIeRingStopping(page)==1);
    }
};
}
