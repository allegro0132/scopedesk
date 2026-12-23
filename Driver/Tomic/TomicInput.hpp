#pragma once
#include "TomicPassive.hpp"
#include "TomicManual.hpp"
#include "TomicBuffer.hpp"
#include "TomicEdgeBurst.hpp"
#include "TomicFullProtocol.hpp"

namespace topaz::analog::passive {
using Page=fast::Page;
using Failure=fast::Failure;
enum class Phase:uint32_t { fresh, arming, reading, received, committed, expired, fault };
static_assert(PXIeJointCommit<PXIeInputBegin && PXIeInputQuery<PXIeTickStart &&
              PXIeTickEvents<PXIeManualBegin && PXIeManualQuery<PXIeRingFour &&
              PXIeManualWords==PXIeInputWords && PXIeManualQuery==PXIeManualBegin+3);
static_assert(words==64 && Page::total==106 && sizeof(Page)==PXIeFullBytes);

// The request identifies only approved input settings and the desired
// one-based wait. Existing single-use tokens carry zero in the high word.
inline bool requestedSeries(uint64_t token) {
    const unsigned value=unsigned(token>>48);
    return PXIeStampAPI>=0x516000a3u && value>PXIeInputSeriesBase && value<=PXIeInputSeriesBase+PXIeInputArmLimit;
}
inline unsigned requestedWindow(uint64_t token) {
    const unsigned value=unsigned(token>>48);
    return PXIeStampAPI>=PXIeInputWindowAPI && value>PXIeInputWindowBase && value<=PXIeInputWindowBase+2 ?
        value-PXIeInputWindowBase:0u;
}
inline unsigned requestedWait(uint64_t token) {
    const unsigned arm=unsigned(token>>48);
    if (!arm || requestedWindow(token)) return 0;
    if (requestedSeries(token)) return arm-PXIeInputSeriesBase;
    if (arm>PXIeInputArmBase && arm<=PXIeInputArmBase+PXIeInputArmLimit) return arm-PXIeInputArmBase;
    return PXIeInputArmLimit+1;
}
inline record::Origin requestedOrigin(uint64_t token) {return {unsigned(token>>40)&255u};}
inline record::Holdoff requestedHoldoff(uint64_t token) {return {unsigned(token>>36)&15u};}
inline unsigned requestedSlots(uint64_t token) {
    const auto origin=requestedOrigin(token);
    if (requestedWait(token)>PXIeInputArmLimit) return 0;
    const unsigned upper=uint32_t(token>>32)&15u;
    if ((requestedSeries(token) && upper && PXIeStampAPI<PXIeInputSeriesDepthAPI) || !requestedHoldoff(token).valid(upper==PXIeSixteenRequest ? 16:upper ? upper:2,requestedWindow(token))) return 0;
    if (!origin.valid() || !pxieInputKeyValid(uint32_t(token),PXIeStampAPI)) return 0;
    if (upper==PXIeSixteenRequest)
        return PXIeStampAPI>=0x516000bfu &&
            (!requestedWait(token) || PXIeStampAPI>=0x516000e0u) ? 16u:0u;
    if (!upper) return 2;
    if (upper==1 && PXIeStampAPI>=0x51600098u) return 1;
    return PXIeStampAPI>=0x51600096u && (upper==4 || upper==8) ? upper:0;
}

// Under the probe lock, across all opens. The initiating connection owns
// the only reader. Closing it never turns an abandoned attempt into a
// fresh one. The 16-word cache carries no DMA address or waveform bytes.
struct Lease {
    Phase phase=Phase::fresh;
    bool internal=false,stimulus=false;
    // Independently pin the committed comparator selection and front.
    // Never return a stale receipt from a different bandwidth or span.
    uint64_t stimulusSetting=0;
    unsigned target=2;
    record::Origin origin{};
    manual::Prior history{};
    Wait wait{};
    uint32_t nextCursor=0;
    uint64_t nextReference=0;
    unsigned inputLoad() const {return uint32_t(receipt[2])>>26;}
    // Keep the existing PXIeInputCanPair property. Only the same depth
    // and settings are eligible for a new, individually requested arm.
    bool nextPair() const {
        const uint32_t completedTag=target==1 ? PXIeSingleMarker:target==2 ? PXIeInputMarker:
            target==4 ? PXIeFourMarker:target==8 ? PXIeEightMarker:PXIeSixteenMarker;
        return !internal && !stimulus && wait.series && wait.valid(target) &&
            wait.number<PXIeInputArmLimit && phase==Phase::committed && !nextCursor &&
            origin.valid() && nextReference>PXIeCrossPreTicks && nextReference>wait.previous &&
            nextReference<(uint64_t(1)<<61) && receipt[1] && receipt[11]==pair(target,target) &&
            receipt[5]==pair(record::success,sealedStatus(inputLoad())) && receipt[10]==pair(10,1) &&
            (receipt[13]==pair(wait.previous ? analogIdleRX:2,analogIdleRX) ||
             (PXIeStampAPI>=PXIeHandoffAPI && receipt[13]==pair(analogIdleRX,analogIdleRX))) &&
            pxieInputKeyValid(uint32_t(receipt[2]),PXIeStampAPI) &&
            receipt[0]==pair(PXIeStampAPI,wait.tag(origin.marker(completedTag)));
    }
    bool resumable() const {return nextPair() || renewable();}
    bool renewable() const {
        if (nextReference || wait.series || !wait.number || wait.number>=PXIeInputArmLimit || !wait.valid(target) || internal ||
            phase!=Phase::expired || !origin.valid() || !receipt[1] || receipt[10] ||
            nextCursor<64 || nextCursor>=counterLimit || nextCursor%8 || nextCursor!=uint32_t(receipt[9]>>32) ||
            receipt[11]!=pair(5,1) || !record::inputMatches(uint32_t(receipt[12]),inputLoad()) || (receipt[12]>>32)&~0x28ull ||
            receipt[5]!=pair(sense::quietFlags,sealedStatus(inputLoad())) || receipt[13]!=pair(0x281,0xc0) ||
            !pxieInputKeyValid(uint32_t(receipt[2]),PXIeStampAPI)) return false;
        const uint32_t tag=target==1 ? PXIeSingleExpired:target==2 ? PXIeInputExpired:
                           target==4 ? PXIeFourExpired:target==8 ? PXIeEightExpired:PXIeSixteenExpired;
        return (target==1 || target==2 || target==4 || target==8 || target==16) &&
            receipt[0]==pair(PXIeStampAPI,wait.tag(origin.marker(tag))|PXIeInputRenewable);
    }
    bool accepts(uint64_t id,uint64_t token) const {
        const unsigned count=requestedSlots(token),n=requestedWait(token);
        if (!id || !count) return false;
        if (fresh()) return n<=1 && !nextReference && !wait.number && !wait.holdoff.code && !wait.window && !nextCursor;
        return resumable() && requestedSeries(token)==wait.series && receipt[1]==id && count==target && requestedOrigin(token)==origin &&
               requestedHoldoff(token).code==wait.holdoff.code && uint32_t(receipt[2])==uint32_t(token) && n==wait.number+1;
    }
    bool repeatable() const {
        return internal && !stimulus && phase==Phase::committed && history.completed && history.valid() &&
            receipt[0]==pair(PXIeStampAPI,PXIeManualMarker) && receipt[1] &&
            !manual::returnKey(uint32_t(receipt[2])) && uint32_t(receipt[9])==history.receiver &&
            receipt[10]>>32==(12u|((history.completed-1)<<8));
    }
    uint64_t receipt[16]{};
    bool fresh() const {return phase==Phase::fresh;}
    bool closed() const {return phase==Phase::committed || (!internal && phase==Phase::expired);}
    bool permits(uint64_t op) const {
        if (fresh()) return op!=PXIeInputPage && op!=PXIeInputCommit && op!=PXIeInputQuery &&
            op!=PXIeManualPage && op!=PXIeManualCommit && op!=PXIeManualQuery;
        if (op==PXIeTopazQuery) return true;
        if (phase==Phase::reading) return op==(internal?PXIeManualPage:PXIeInputPage);
        if (phase==Phase::received) return op==(internal?PXIeManualCommit:PXIeInputCommit);
        if (op==PXIeManualBegin) return repeatable();
        if (op==PXIeInputBegin) return resumable();
        if (!closed()) return false;
        return op==PXIeTopazRecheck || op==(internal?PXIeManualQuery:PXIeInputQuery) ||
            op==PXIeAnalogQuery || op==PXIeAnalogPage || op==PXIeTrimQuery ||
            op==PXIeCalibrationQuery || (op>=PXIeCalibrationFirst &&
            op<PXIeCalibrationFirst+PXIeCalibrationPages);
    }
    bool query(uint64_t entry,uint64_t *out) const {
        if (!closed() || !out || !entry || receipt[1]!=entry ||
            (target!=2 && target!=4 && target!=8 && target!=16 && (internal || target!=1))) return false;
        const bool expired=phase==Phase::expired;
        if (stimulus && (!internal || expired || !burst::validCount(target) || !burst::approved(uint32_t(receipt[2])) ||
                         !stimulusSetting || receipt[2]!=stimulusSetting || history.completed)) return false;
        if (!stimulus && stimulusSetting) return false;
        const uint32_t tag=stimulus ? burst::format(target):internal ? manual::format(target) :
            target==1 ? (expired ? PXIeSingleExpired:PXIeSingleMarker) :
            target==4 ? (expired ? PXIeFourExpired:PXIeFourMarker) :
            target==8 ? (expired ? PXIeEightExpired:PXIeEightMarker) :
            target==16 ? (expired ? PXIeSixteenExpired:PXIeSixteenMarker) :
            (expired ? PXIeInputExpired:PXIeInputMarker);
        if (!origin.valid() || !wait.valid(target) || (internal && (origin.code || wait.number || wait.window || wait.holdoff.code || wait.series ||
                (target!=2 && (history.completed || !history.valid() || manual::returnKey(uint32_t(receipt[2])))))) ||
            (nextCursor && !renewable()) || (nextReference && !nextPair())) return false;
        const unsigned flag=nextCursor ? unsigned(PXIeInputRenewable):0u;
        if (receipt[0]!=pair(PXIeStampAPI,wait.tag(origin.marker(tag))|flag)) return false;
        if (!internal) {
            const auto polls=unsigned(receipt[8]>>32);
            if (polls!=wait.pollWord(polls&0xffffu)) return false;
        }
        __builtin_memcpy(out,receipt,sizeof receipt);
        return true;
    }
};

// One service lease for both centered modes. A connection can only advance
// the exact stream whose event proof it received.
template<class Source,bool local,unsigned slots=2,bool train=false,
         class Packets=fast::PacketStream<Source,train ? burst::format(slots):local ? manual::format(slots):SlotOutcome<slots>::successMarker,slots>>
struct ReaderController {
    static_assert(!train || (local && burst::validCount(slots)));
    static constexpr bool stimulus=train;
    static_assert(!local || slots==2 || slots==4 || slots==8 || slots==16);
    static constexpr unsigned target=slots, perSlot=Packets::perSlot, pages=perSlot*slots;
    static constexpr bool pairBuffer=perSlot==PXIePairBufferPerSlot;
    using Page=typename fast::PageFor<pairBuffer>::type;
    static constexpr unsigned headerWords=train ? burst::Limits<train ? slots:4>::words:local ? 50+7*slots : SlotOutcome<slots>::wordCount;
    static_assert(sizeof(Page)>=headerWords*8);
    Source session{};
    Packets batch{};
    fast::Controller::LastRead last{};
    Failure error=Failure::none;
    uint64_t entry=0;
    uint32_t key=0;
    record::Origin origin{};
    manual::Prior prior{};
    Wait wait{};
    bool owns(const Lease &l) const {
        return entry && wait==l.wait && l.target==slots && l.origin==origin && l.internal==local && l.stimulus==train && prior.completed==l.history.completed &&
            prior.reference==l.history.reference && prior.receiver==l.history.receiver;
    }
    bool begin(Lease &l,uint64_t id,uint64_t request) {
        if (!id || entry || !request) return false;
        if constexpr (pairBuffer || perSlot==PXIeSegmentBufferPerSlot) {
            static_assert(local && !train && ((slots==2)==(pairBuffer)));
            if (!pxieTomicBufferLayout(PXIeStampAPI,slots,uint32_t(request))) return false;
        }
        if constexpr (train) {
            if (!l.fresh() || l.internal || l.stimulus || l.history.completed || !l.history.valid() ||
                l.nextCursor || l.nextReference || !burst::accepts(request,slots)) return false;
        } else if constexpr (local) {
            if (l.fresh() ? l.history.completed!=0 : (!l.repeatable() || l.receipt[1]!=id)) return false;
            if (!manual::SlotReport<slots>::accepts(request,l.history)) return false;
            prior=l.history;
        } else {
            if (!l.accepts(id,request) || requestedSlots(request)!=slots) return false;
            origin=requestedOrigin(request);
            wait={requestedWait(request),l.nextCursor,requestedHoldoff(request),requestedSeries(request),l.nextReference,requestedWindow(request)};
            if (!session.chooseOrigin(origin,wait)) return false;
        }
        l.wait=wait;
        l.nextCursor=0;
        l.nextReference=0;
        l.target=slots;
        l.origin=origin;
        l.internal=local;
        l.stimulus=train;
        l.phase=Phase::arming;
        __builtin_memset(l.receipt,0,sizeof l.receipt);
        entry=id;
        key=uint32_t(request);
        return true;
    }
    bool abort(Lease &l,Page &page,Failure reason) {
        if (error==Failure::none) error=reason;
        l.nextCursor=0;
        l.nextReference=0;
        l.phase=Phase::fault;
        __builtin_memset(l.receipt,0,sizeof l.receipt);
        page.clear();
        return false;
    }
    bool bootstrap(Lease &l,Page &page,uint64_t *out) {
        if (!owns(l) || !out || l.phase!=Phase::arming) return false;
        uint64_t header[headerWords]{};
        const auto &capture=session.outcome();
        bool expired=false;
        if constexpr (train) {
            if (capture.request()!=key || !burst::approved(key)) return abort(l,page,Failure::timing);
        } else if constexpr (local) {
            if (capture.request()!=key || capture.prior.completed!=prior.completed ||
                capture.prior.receiver!=prior.receiver || capture.prior.reference!=prior.reference)
                return abort(l,page,Failure::timing);
        } else {
            if (!(capture.origin==origin) || !(capture.wait==wait) || session.report().selection!=key)
                return abort(l,page,Failure::timing);
            expired=capture.status==Status::expired;
        }
        if (!capture.encode(header,entry)) return abort(l,page,Failure::timing);
        if (expired) {
            if (session.ready() || session.framesRead() || session.transfers()) return abort(l,page,Failure::timing);
            l.phase=Phase::expired;
        } else {
            if (!batch.bind(session,entry)) return abort(l,page,Failure::timing);
            l.phase=Phase::reading;
        }
        page.clear();
        __builtin_memcpy(static_cast<void *>(&page),header,sizeof header);
        __builtin_memcpy(out,header,sizeof l.receipt);
        __builtin_memcpy(l.receipt,header,sizeof l.receipt);
        if constexpr (!local) {
            if (expired && capture.renewable()) {
                l.nextCursor=uint32_t(capture.frontend.edge.control.afterRaw);
                if (!l.renewable()) return abort(l,page,Failure::timing);
            }
        }
        return true;
    }
    template<class Run>
    bool advance(Lease &l,Page &page,uint64_t id,uint64_t sequence,uint64_t *out,Run run) {
        if (!owns(l) || id!=entry || !out || l.phase!=Phase::reading || !batch.mayRead(id,sequence)) return false;
        fast::Controller::WaveBuffers<slots,typename Packets::WindowReader> buffers;
        auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) {
            last.requested(slot,seek);
            auto read=[&](auto &w) {
                const bool ok=run(w);
                last.remember(w);
                return ok;
            };
            return buffers.read(tag,slot,seek,resume,read);
        };
        if (!batch.next(id,sequence,page,get)) return abort(l,page,Failure::transfer);
        if constexpr (local) {
            // Even when two rounds use the same seek addresses, the host
            // cannot splice a previous round into this acquisition.
            if (prior.completed) {
                page.receipt[13]=pair(prior.completed+1,key);
                page.receipt[14]=prior.reference;
                page.receipt[15]=pair(prior.receiver,uint32_t(session.report().control.initialRecords));
            }
        } else if (wait.previous) {
            page.receipt[13]=pair(wait.number,key);
            page.receipt[14]=wait.previous;
            page.receipt[15]=pair(analogIdleRX,uint32_t(session.report().control.initialRecords));
        }
        __builtin_memcpy(out,page.receipt,sizeof page.receipt);
        if (batch.delivered()==pages) l.phase=Phase::received;
        return true;
    }
    bool commit(Lease &l,Page &page,uint64_t id,uint64_t sequence,uint64_t *out) {
        if (!owns(l) || entry!=id || l.phase!=Phase::received || !session.complete() ||
            !out || !batch.commit(id,sequence)) return false;
        if constexpr (local) {
            const auto &r=session.outcome();
            if (!r.ok() || r.request()!=key) return abort(l,page,Failure::timing);
            if constexpr (train) {
                const auto setting=pair(key,r.edge.profile.key());
                if (l.stimulusSetting || l.receipt[2]!=setting || !burst::matches(r.edge.profile,key))
                    return abort(l,page,Failure::timing);
                l.stimulusSetting=setting;
            }
            if constexpr (slots==2) if (!r.change.key) l.history={prior.completed+1,r.edge.after.input,r.timing.eventValue(3,true)};
        } else if (wait.series) {
            const auto &r=session.outcome();
            if (!r.received() || !(r.wait==wait) || l.nextReference) return abort(l,page,Failure::timing);
            if (wait.number<PXIeInputArmLimit && idleReceiver(r.frontend.edge.after))
                l.nextReference=r.timing.eventValue(3,true);
        }
        l.phase=Phase::committed;
        if (l.nextReference && !l.nextPair()) return abort(l,page,Failure::timing);
        page.acknowledgeCommit(out);
        return true;
    }
};
template<unsigned slots> using InputController=ReaderController<SlotSession<slots>,false,slots>;
using Controller=InputController<2>;
static_assert(PXIeSixteenRequest<16 && InputController<16>::pages==848 &&
              InputController<16>::headerWords==134 && dma::EventBatch<16>::limit==648 &&
              dma::EventBatch<16>::extent==2048 && fast::Segmented<16,true>::span==33554432);
template<unsigned slots> using LocalSlots=ReaderController<manual::SlotSession<slots>,true,slots>;
using LocalController=LocalSlots<2>;
template<unsigned N> using BufferedSession=manual::SlotSession<N,fast::BufferSlots<N>>;
template<unsigned N> using BufferedSlots=ReaderController<BufferedSession<N>,true,N,false,fast::BufferBatch<BufferedSession<N>,N>>;
using BufferController=BufferedSlots<2>;
static_assert(BufferedSlots<4>::pages==180 && BufferedSlots<8>::pages==360 && BufferedSlots<16>::pages==720);
static_assert(BufferController::pages==PXIePairBufferPages && BufferController::headerWords==PXIeManualWords);
static_assert(LocalSlots<16>::pages==848 && LocalSlots<16>::headerWords==162 &&
              fast::Segmented<16,false>::timeBytes==512);
template<unsigned N> using TrainController=ReaderController<burst::TrainSession<N>,true,N,true>;
using BurstController=TrainController<4>;
static_assert(TrainController<8>::pages==424 && TrainController<16>::pages==848);
} // namespace topaz::analog::passive
