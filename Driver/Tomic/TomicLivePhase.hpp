#pragma once
#include "TomicOscillator.hpp"
#include "../../Shared/Headers/TomicLiveIO.h"

// Live uses the same bounded oscillator command as a stopped four-record
// Buffer run. Only a sealed, local REF receipt can advance this journal.
// No trigger, PLL frequency, multiplexer, DMA or persistent table writes.
namespace topaz::oscillator::live {
struct Ticket {
    uint64_t wire=0;
    uint32_t ordinal() const {return uint32_t(wire>>32);}
    uint32_t role() const {return uint32_t(wire>>22)&3u;}
    uint32_t step() const {return uint32_t(wire>>19)&7u;}
    int32_t fs() const {return int32_t(wire&0x7ffffu)-200000;}
    bool source() const {return role()==PXIeLiveBusSource;}
    bool home() const {return step()==5;}
    bool refine() const {return step()==6;}
    bool valid() const {
        return wire && pxieLivePhaseToken(ordinal(),role(),step(),fs())==wire;
    }
    Request request() const {
        return {uint64_t(PXIeClockAlignTag|(home()?1u:refine()?3u:step()))<<32 | uint32_t(fs()+200000)};
    }
};
struct Session {
    uint32_t step=0,role=0,ordinal=0,current=0,sequence=0;
    uint64_t reference=0,sessionUS=0;
    uint64_t pending=0;
    int32_t correctionFS=0;
    bool active() const {return (step && step<5) || step==6;}
    unsigned checkpoint() const {return step==6 ? 4u:step;}
    template<class Journal>
    bool accepts(const Journal &book,Ticket q) const {
        if (!q.valid() || pending || sequence==UINT32_MAX || !book.pending || q.ordinal()!=book.ordinal ||
            !book.stopped.fromRef || !book.stopped.matches(book.stopped.raw,book.stopped.records) ||
            !q.request().valid(q.source())) return false;
        // A failed phase measurement or quiet wait may return home.
        // Always issue an absolute factory zero with fresh admission
        // checks. A modular -100 ps change can round to one sample later.
        if (q.home()) return active() && role==q.role() && current && book.ordinal>=ordinal;
        if (book.stopped.records!=(book.stopped.fromPair ? 2u:1u) || book.stopped.raw ||
            !book.acceptedBus || !book.busListener || !book.busReadyUS ||
            (!q.source() && book.busListener!=book.ordinal) || pxieLiveBusRole(book.acceptedBus)!=q.role() ||
            !book.lastReference || book.lastReference<=reference || book.ordinal<=ordinal) return false;
        if (q.step()==1) return !active();
        if (!active() || q.role()!=role || !current) return false;
        if (q.refine() || step==6) {
            if (book.stopped.fromPair || book.stopped.records!=1 || book.diagnosticBus!=q.source() ||
                !pxieInternalClockRoute(role,book.acceptedBus)) return false;
            return q.refine() ? step==3 && book.ordinal-ordinal==4 :
                   q.step()==4 && book.ordinal-ordinal==128;
        }
        return q.step()==step+1;
    }
    template<class Journal>
    bool begin(const Journal &book,Ticket q,Trial &r) {
        if (!accepts(book,q)) return false;
        pending=q.wire;
        r=Trial{};
        r.request=q.request();
        r.prior=r.request.step()==1 ? 0:current;
        r.refine=q.refine();
        r.correctionFS=q.refine() ? correctionFS:0;
        return true;
    }
    // A failed attempt invalidates this binding in the caller. Never
    // retry a mailbox operation with an uncertain command shadow.
    template<class Journal>
    bool finish(const Journal &book,Ticket q,const Trial &r) {
        if (pending!=q.wire || !q.valid() || q.ordinal()!=book.ordinal || q.request().wire!=r.request.wire ||
            r.refine!=q.refine() || (q.refine() && r.correctionFS!=correctionFS) ||
            !r.good() || (r.request.step()==1 ? r.prior!=0:r.prior!=current) ||
            (q.source() && r.code!=r.scale.zero)) return false;
        correctionFS=q.step()==3 ? q.fs():0;
        step=q.step();role=q.role();ordinal=q.ordinal();current=r.code;
        reference=book.lastReference;
        if (q.step()==1) sessionUS=book.busReadyUS;
        ++sequence;
        pending=0;
        return true;
    }
};
} // namespace topaz::oscillator::live
