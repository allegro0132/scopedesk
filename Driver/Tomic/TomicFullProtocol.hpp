#pragma once
#include "TomicFullBatch.hpp"

// All transitions run with the card's existing operation lock held.
// Phase, completed-pair count and last reference are service-wide. Only
// a successful commit allows the next explicit bounded request.
namespace topaz::analog::fullRate {
enum class Phase:uint32_t { fresh=0, arming, reading, received, committed, fault };
enum class Failure:uint32_t { none=0, context, allocation, timing, transfer, offline, publish };

// A terminated reader can leave a stopped group uncommitted. The ticket
// is only for retiring the entire PCI service, never resuming a read or
// acknowledging a record. Entry requires a completed trigger/route teardown.
enum class ReadbackExit:uint32_t { none, stopped, beforeMaster };
template<class Last>
constexpr ReadbackExit readbackExit(bool grouped,bool retained,bool ok,Phase phase,Failure reason,
                                    ReadbackExit prior,const Last &last) {
    if (!grouped || retained) return ReadbackExit::none;
    if (ok && reason==Failure::none && (phase==Phase::reading || phase==Phase::received))
        return ReadbackExit::stopped;
    if (!ok && prior==ReadbackExit::stopped && phase==Phase::fault && reason==Failure::transfer &&
        last.at==0x21030 && last.phase==uint32_t(dma::link::Phase::configure) &&
        last.fault==uint32_t(dma::link::Fault::prerequisite) && !last.masterUS &&
        last.busFlags==(dma::link::restored|dma::link::intact) &&
        last.flags==(dma::Wave::prepared|dma::Wave::drained|dma::Wave::restored))
        return ReadbackExit::beforeMaster;
    return ReadbackExit::none;
}
constexpr bool mayDropReadback(bool grouped,Phase phase,ReadbackExit proof,bool ownsPage) {
    if (!grouped || ownsPage) return false;
    return phase==Phase::committed ||
        ((phase==Phase::reading || phase==Phase::received) && proof==ReadbackExit::stopped) ||
        (phase==Phase::fault && proof==ReadbackExit::beforeMaster);
}
static_assert(Page::total==PXIeFullBatches && sizeof(Page)==PXIeFullBytes &&
              PXIeFullCommit<PXIeJointBegin && PXIeJointBurstBegin==PXIeJointCommit+1 &&
              PXIeJointFourBegin==PXIeJointBurstCommit+1 && PXIeJointEightBegin==PXIeJointFourCommit+1 &&
              PXIeJointSixteenBegin==PXIeJointEightCommit+1 && PXIeJointSixteenCommit<PXIeInputBegin &&
              PXIeGateTimes<PXIeJointInputEightBegin &&
              PXIeJointInputEightCommit+1==PXIeJointInputSixteenBegin &&
              PXIeJointInputSixteenCommit<PXIeRingFour && PXIeFullBegin>PXIeDepthReceipt &&
              PXIeFullInitial==16+PXIeEdgeTraceWords+3*16+3);

constexpr uint64_t stepBegin(unsigned n) {
    return n==4 ? PXIeJointBurstBegin:n==8 ? PXIeJointEightBegin:n==16 ? PXIeJointSixteenBegin:0;
}
constexpr uint64_t fixedBegin(unsigned slots) {
    return slots==4 ? PXIeJointFourBegin:slots==8 ? PXIeJointInputEightBegin:slots==16 ? PXIeJointInputSixteenBegin:0;
}
inline bool permits(Phase phase,uint64_t selector,bool joint=false,unsigned steps=0,unsigned fixed=0,
                    bool seriesAdmission=false) {
    if ((steps && (!stepBegin(steps) || fixed)) || (fixed && !fixedBegin(fixed)) ||
        ((fixed || steps) && !joint)) return false;
    if (phase==Phase::fresh)
        return !joint && selector!=PXIeClockAlign && selector!=PXIeFullPage && selector!=PXIeFullCommit &&
               selector!=PXIeJointPage && selector!=PXIeJointCommit &&
               selector!=PXIeJointBurstPage && selector!=PXIeJointBurstCommit &&
               selector!=PXIeJointFourPage && selector!=PXIeJointFourCommit &&
               selector!=PXIeJointEightPage && selector!=PXIeJointEightCommit &&
               selector!=PXIeJointSixteenPage && selector!=PXIeJointSixteenCommit &&
               selector!=PXIeJointInputEightPage && selector!=PXIeJointInputEightCommit &&
               selector!=PXIeJointInputSixteenPage && selector!=PXIeJointInputSixteenCommit;
    if (selector==PXIeTopazQuery || selector==PXIeAnalogQuery || selector==PXIeAnalogPage ||
        selector==PXIeTrimQuery || selector==PXIeCalibrationQuery || (selector>=PXIeCalibrationFirst &&
        selector<PXIeCalibrationFirst+PXIeCalibrationPages)) return true;
    if (phase==Phase::committed)
        return selector==PXIeTopazRecheck || (!joint && selector==PXIeFullBegin) ||
            (joint && steps==4 && !fixed && seriesAdmission &&
                (selector==PXIeJointBurstBegin || selector==PXIeJointBurstCommit || selector==PXIeClockAlign));
    if (fixed) return (phase==Phase::reading && selector==fixedBegin(fixed)+1) ||
                      (phase==Phase::received && selector==fixedBegin(fixed)+2);
    if (steps) return (phase==Phase::reading && selector==stepBegin(steps)+1) ||
                      (phase==Phase::received && selector==stepBegin(steps)+2);
    if (joint) return (phase==Phase::reading && selector==PXIeJointPage) ||
                      (phase==Phase::received && selector==PXIeJointCommit);
    return (phase==Phase::reading && selector==PXIeFullPage) ||
           (phase==Phase::received && selector==PXIeFullCommit);
}

// A new connection gets no ability to replay an earlier request. The
// only rearm input is the next ordinal and one of the 68 trigger choices.
// The prior event, slots and DMA counts are never supplied by the host.
struct Series {
    uint32_t completed=0;
    uint64_t reference=0;
    uint32_t receiver=0;
    bool available(Phase phase) const {
        if (receiver && receiver!=analogIdleRX) return false;
        return completed==0 ? phase==Phase::fresh && !reference && !receiver :
            completed<PXIeFullPasses && phase==Phase::committed &&
            reference && reference<(uint64_t(1)<<61);
    }
    bool accepts(Phase phase,uint64_t token) const {
        PXIeTomicEdgeChoice choice{};
        return available(phase) && token>>16==completed &&
            pxieTomicEdgeChoice(token&65535,&choice);
    }
    bool matches(unsigned round,uint64_t prior) const {
        return completed<PXIeFullPasses && round==completed+1 && prior==reference;
    }
};

struct Controller {
    uint32_t round=0;
    uint64_t prior=0;
    uint32_t previousReceiver=0;
    Session session{};
    Batch batch{};
    Failure error=Failure::none;
    uint64_t entry=0;
    // Keep counters and status from the last physical attempt. The wave
    // and its private DMA storage can disappear before reporting a failure.
    struct LastRead {
        uint32_t number=0,slot=0,seek=0,flags=0,busFlags=0,phase=0,fault=0,at=0,masterUS=0;
        uint32_t value=0,seekPolls=0,firstSeek=0,seekStatus=0,seekWait=0;
        void requested(unsigned segment,unsigned offset) {
            const uint32_t next=number+1;
            *this={};
            number=next;
            slot=segment;
            seek=offset;
        }
        template<class W> void remember(const W &w) {
            const auto &b=w.bus;
            flags=w.flags;
            busFlags=b.flags;
            phase=uint32_t(b.fault==dma::link::Fault::none ? b.phase : b.failedAt);
            fault=uint32_t(b.fault);
            at=b.errorAt;
            value=b.errorValue;
            seekPolls=w.seekPolls;
            firstSeek=w.firstSeek;
            seekStatus=w.controller;
            seekWait=w.deferred53;
            masterUS=b.masterUS;
        }
    } last{};
    bool begin(Phase &phase,uint64_t id,const Series &series={}) {
        if (!id || entry || !series.available(phase)) return false;
        round=series.completed+1;
        prior=series.reference;
        previousReceiver=series.receiver;
        phase=Phase::arming;
        entry=id;
        return true;
    }
    bool abort(Phase &phase,Page &page,Failure reason) {
        page.clear();
        phase=Phase::fault;
        if (error==Failure::none) error=reason;
        return false;
    }
    bool bootstrap(Phase &phase,Page &page,uint64_t *out) {
        if (!entry || phase!=Phase::arming || !out || prior!=session.events().previousReference ||
            session.report().previousReceiver!=previousReceiver || !batch.bind(session,entry))
            return abort(phase,page,Failure::timing);
        uint64_t words[PXIeFullInitial]{};
        session.report().meta(words,entry);
        session.report().trace(words+16);
        auto *events=words+16+PXIeEdgeTraceWords;
        session.events().meta(events);
        session.events().details(events+16);
        session.events().trace(events+32);
        evidence(events+48);
        page.clear();
        __builtin_memcpy(static_cast<void *>(&page),words,sizeof words);
        __builtin_memcpy(out,words,16*sizeof(uint64_t));
        phase=Phase::reading;
        return true;
    }

    // Each private DMA object must survive until the reader has copied its
    // evidence and payload. Only the verified CPU bytes enter the page.
    template<unsigned slots,class WindowReader=SlotReader<slots>> struct WaveBuffers {
        using Long=typename WindowReader::Deep;
        using Short=typename WindowReader::Witness;
        WaveBuffers()=default;
        WaveBuffers(const WaveBuffers &)=delete;
        WaveBuffers &operator=(const WaveBuffers &)=delete;
        Long *longWave=nullptr;
        Short *shortWave=nullptr;
        // The multi-slot Buffer uses the original routed 30 KiB transfer
        // near a wrap. Keep this object separate from its 480 KiB peer.
        typename SlotReader<slots>::Deep *compactWave=nullptr;
        ~WaveBuffers() { delete longWave; delete shortWave; delete compactWave; }
        template<class W> static W *&select(WaveBuffers &s,const W *) { return s.compactWave; }
        static Long *&select(WaveBuffers &s,const Long *) { return s.longWave; }
        static Short *&select(WaveBuffers &s,const Short *) { return s.shortWave; }
        template<class W,class Run>
        const W *read(const W *tag,unsigned segment,unsigned seek,bool resume,Run &run) {
            auto &wave=select(*this,tag);
            delete wave;
            wave=new W{};
            if (!wave) return nullptr;
            wave->slot=segment;
            wave->seek=seek;
            wave->resuming=resume;
            return wave->validSeek() && run(*wave) ? wave:nullptr;
        }
    };
    using Scratch=WaveBuffers<2>;

    template<class Run>
    bool advance(Phase &phase,Page &page,uint64_t id,uint64_t sequence,uint64_t *out,Run run) {
        if (phase!=Phase::reading || id!=entry || !out || !batch.mayRead(id,sequence)) return false;
        Scratch source;
        auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) {
            last.requested(slot,seek);
            auto capture=[&](auto &wave) {
                const bool ok=run(wave);
                last.remember(wave);
                return ok;
            };
            return source.read(tag,slot,seek,resume,capture);
        };
        if (!batch.next(id,sequence,page,get)) return abort(phase,page,Failure::transfer);
        evidence(page.receipt+13);
        __builtin_memcpy(out,page.receipt,sizeof page.receipt);
        if (batch.delivered()==Page::total) phase=Phase::received;
        return true;
    }
    void evidence(uint64_t *dest) const {
        dest[0]=round;
        dest[1]=prior;
        dest[2]=dma::pair(uint32_t(session.report().control.initialRecords),previousReceiver);
    }
    bool commit(Phase &phase,Page &page,uint64_t id,uint64_t sequence,uint64_t *out,Series &series) {
        if (!series.matches(round,prior) || series.receiver!=previousReceiver || session.events().eventValue(3,true)<=prior ||
            !session.complete()) return false;
        if (phase!=Phase::received || !out || id!=entry || !batch.commit(id,sequence)) return false;
        page.acknowledgeCommit(out);
        series.reference=session.events().eventValue(3,true);
        series.receiver=idleReceiver(session.report().after) ? analogIdleRX:0;
        series.completed=round;
        phase=Phase::committed;
        return true;
    }
};
} // namespace topaz::analog::fullRate

