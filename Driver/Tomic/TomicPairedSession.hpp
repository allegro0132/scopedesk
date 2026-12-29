#pragma once
#include "TomicCoupled.hpp"
#include "TomicFullProtocol.hpp"
#include "TomicListenerFront.hpp"
#include "TomicJointInput.hpp"
#include "TomicJointSeries.hpp"
#include "TomicBuffer.hpp"

namespace topaz::analog::coupled {
namespace fast=fullRate;
using fast::Page;
using fast::Phase;
using fast::Failure;
using fast::Reader;
constexpr unsigned words=PXIeJointWords;
constexpr uint32_t marker=0x5160f102;
static_assert(words==144 && 4*sizeof(PXIeBarrier)<=PXIeBarrierBytes && words*8<=sizeof(Page) && PXIeEdgeTraceWords==45 && marker!=Page::marker);

// The low byte must match the port assigned by the provider. Only A has
// a comparator. B has its own versioned front-end selector.
struct Request {
    uint64_t wire;
    unsigned slots=2;
    jointInput::Request settings() const { return {wire,slots}; }
    bool fixed(bool sender) const { return settings().accepts(sender); }
    bool accepts(bool sender) const {
        if (fixed(sender)) return true;
        if (slots!=2) return false;
        PXIeTomicEdgeChoice check{};
        return sender ? (wire&255)==2 && pxieTomicEdgeChoice(wire>>8,&check) : wire==3;
    }
    FullTrigger choice() const { return FullTrigger(wire>>8); }
};

// One instance belongs to one connection on a single device. Both endpoints
// retain their own unwrapped counters; the host may validate but cannot
// prescribe any seek, duration, register, table code or trigger source.
template<unsigned slots> class JointEndpoint {
    static_assert(slots==2 || slots==4 || slots==8 || slots==16);
    static constexpr unsigned length=slots==16 ? unsigned(PXIeJointInputSixteenWords):
        slots==8 ? unsigned(PXIeJointInputEightWords):slots==4 ? unsigned(PXIeJointFourWords):words;
    static constexpr unsigned extraStart=128+dma::EventBatch<slots>::traceWords;
    static_assert(extraStart+2*slots-4<=length);
    static_assert(length>=128+dma::EventBatch<slots>::traceWords && length*8<=sizeof(Page));
    using Scan=fast::SlotReader<slots>;
    Scan reader{};
    fast::BufferSlots<slots,true> blocks{};
    fast::Response response[2]{};
    bool attempted=false,valid=false,bad=false;
    bool shape(unsigned i) const {
        return sender ? response[i].valid(edge.channel,edge.rising) : response[i].quiet();
    }
public:
    bool sender=false,natural=false,expired=false;
    record::Origin origin{};
    record::Holdoff holdoff{};
    unsigned window=0;
    jointInput::Forward<slots> exporter{};
    jointInput::Observation observation{};
    uint64_t fixedReceipt[16]{};
    uint32_t records() const {return uint32_t(sender ? edge.control.records:sink.control.records);}
    FullEdge edge{};
    Handoff order{};
    cross::Evidence sink{};
    ListenerFront front{};
    uint32_t preset() const { return sender ? edge.profile.key():front.preset; }
    dma::EventBatch<slots> timing{};
    struct Selection { unsigned channel,rising,selection; };
    Selection report() const { return sender ? Selection{edge.channel,unsigned(edge.rising),edge.selection}:Selection{2,1,0}; }
    bool blocked=false;
    bool useBlocks() {
        if (blocked || expired || !ready() || origin.code || holdoff.code || window ||
            !blocks.beginJoint(reader,natural ? nullptr:response)) return false;
        blocked=true;
        return true;
    }
    template<class Get> bool nextBlock(unsigned number,Page &page,Get get) {
        if (!blocked || !ready() || !blocks.next(number,page,get)) return false;
        if (!natural && (number+1)%Page::perSlot==0 && !shape(number/Page::perSlot)) bad=true;
        return !bad;
    }
    bool ready() const { return valid && !bad && (blocked ? blocks.active:reader.active) && fault()==fast::Fault::none; }
    fast::Fault fault() const { return bad ? fast::Fault::response : blocked ? blocks.fault:reader.fault; }
    unsigned framesRead() const { return blocked ? blocks.accepted:reader.accepted; }
    unsigned transfers() const { return blocked ? blocks.transfers:reader.transfers; }
    bool complete() const { return valid && !bad && !expired && (blocked ? blocks.complete():reader.complete()) &&
        (natural || (shape(0) && shape(1))); }

    template<class PCI,class Timer,class Backend,class Release>
    bool acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,bool isSource,
                 const calibration::Result *cal,const Sweep *sweep,
                 PXIeBarrier *first,PXIeBarrier *last,Backend &pool,Release release,Request input,
                 PXIeBarrier *prepare,PXIeBarrier *retire,Page *preview,uint64_t id) {
        if (attempted) return false;
        attempted=true;
        sender=isSource;
        cross::Barrier opening{first},finish{last};
        if (input.slots!=slots || !input.accepts(sender) || !pci || !online || !__atomic_load_n(online,__ATOMIC_ACQUIRE) ||
            !cal || !cal->ok() || !sweep || !sweep->ok() ||
            !sweep->profile.word(0) || !sweep->profile.word(1) ||
            (sweep->profile.split() && !input.fixed(sender)) ||
            !id || !preview || !prepare || !retire || prepare==retire || prepare==first || prepare==last ||
            retire==first || retire==last || !cross::Barrier{prepare}.fresh() || !cross::Barrier{retire}.fresh() ||
            first==last || !opening.fresh() || !finish.fresh()) {
            release(&pool,timing.bus);
            return false;
        }
        if (input.fixed(sender)) {
            natural=true;
            origin=input.settings().origin();
            holdoff=input.settings().holdoff();
            window=input.settings().window();
            if (last!=first+1 || prepare!=first+2 || retire!=first+3 || !jointInput::fresh(first,origin,holdoff,slots,window) ||
                ((slots>2 || origin.code || holdoff.code || window) && !jointInput::notice(first+jointInput::tickets,jointInput::expected(origin,holdoff,slots,window)))) {
                release(&pool,timing.bus);
                return false;
            }
            return fixedInput(pci,bar,timer,online,cal,sweep,first,pool,release,
                              sender ? input.settings().key():input.settings().listenerKey(),
                              *preview,id);
        }
        if constexpr (slots>2) { return false; } else if (sender) {
            using Run=Source<PCI,Timer>;
            typename Run::Observer detector(pci,bar,timer,edge,online);
            Run run(detector);
            run.reference.armed=opening;
            run.reference.returned=finish;
            const auto request=input.choice();
            run.run(cal,sweep,request,pool);
            order=run.reference;
            timing=run;
            release(&pool,timing.bus);
            if (!order.valid() || order.masterOn<order.end || order.masterOff<order.masterOn ||
                order.masterOff-order.masterOn<timing.bus.masterUS ||
                !fast::timingOK(edge,timing,request) || !detector.c.available() ||
                !detector.serial.command(0)) return false;
            valid=reader.begin(timing.events,timing.changed,edge.bounds);
        } else {
            stream::Front<PCI,Timer> held(pci,bar,timer,online);
            if (!held.resolve(cal,sweep) || !front.start(held)) {
                release(&pool,timing.bus);
                return false;
            }
            if (!front.before.wait(prepare,held) || !opening.fresh() || !finish.fresh() ||
                !cross::Barrier{retire}.fresh()) {
                release(&pool,timing.bus);
                front.finish(held,true);
                return false;
            }
            auto notify=[&]() {
                const auto t=sink.slots[0].first;
                uint64_t zero=0;
                return t && t!=UINT64_MAX && opening.fresh() && finish.fresh() &&
                    __atomic_compare_exchange_n(&first->waiting,&zero,t,0,__ATOMIC_RELEASE,__ATOMIC_RELAXED);
            };
            cross::Burst<false,PCI,Timer> detector(pci,bar,timer,sink,online);
            Sink<PCI,Timer,decltype(notify)> run(detector,notify);
            run.barrier=&finish;
            run.run(true,pool);
            timing=run;
            release(&pool,timing.bus);
            fast::Receiver receiver{};
            const bool idle=!detector.c.lost && !detector.c.pending &&
                (sink.control.flags&record::idle) && (timing.bus.flags&dma::link::restored) &&
                !(timing.bus.flags&dma::link::retained) && detector.command(0);
            const bool captured=idle && validateReceiver(sink,timing,receiver) && detector.c.available() &&
                PXIeWaiting(first)==sink.slots[0].first && !PXIeReleased(first) &&
                PXIeWaiting(prepare)==front.before.opened && PXIeReleased(prepare)==front.before.opened &&
                front.before.confirmed<=sink.epoch;
            // Let the host validate the complete event journal while A is
            // waiting. The read-only preview is not a committed acquisition.
            uint64_t tmp[16]{};
            if (captured) writeHeader(*preview,id,tmp);
            const bool admitted=captured && front.after.wait(retire,held) &&
                sink.finishedAt<=front.after.opened && PXIeWaiting(prepare)==front.before.opened &&
                PXIeReleased(prepare)==front.before.opened && PXIeWaiting(first)==sink.slots[0].first &&
                !PXIeReleased(first) && PXIeReleased(last)==sink.slots[0].first;
            const bool released=front.finish(held,idle);
            if (!admitted || !released) return false;
            valid=reader.beginReceiver(timing.events,timing.changed);
        }
        return valid;
    }

    // A fixed receiver has no injected step on either board. Validate
    // all frame coordinates without imposing any shape on an input signal.
    template<class Get>
    bool next(unsigned number,fast::Frame &out,Get get) {
        if (!ready() || !reader.next(number,out,get)) return false;
        const unsigned local=number%Scan::frames;
        if (!natural && (slots>2 || out.segment>=2)) return false;
        if (!natural && local && (!response[out.segment].add(out) || (local==fast::count && !shape(out.segment)))) {
            bad=true;
            return false;
        }
        return true;
    }
    bool acceptedExpiry() const {
        return natural && expired && valid && !bad && !reader.active && records()<slots;
    }
    bool bootstrap(Page &page,uint64_t id,uint64_t *out) const {
        const bool quiet=acceptedExpiry();
        if ((!quiet && !ready()) || reader.accepted || !id || !out || (!sender && !front.complete)) return false;
        return writeHeader(page,id,out);
    }
private:
    template<class PCI,class Timer,class Backend,class Release>
    bool fixedInput(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,
                    const calibration::Result *cal,const Sweep *sweep,PXIeBarrier *gates,
                    Backend &pool,Release release,uint32_t key,Page &preview,uint64_t id) {
        if (sender) {
            passive::SlotOutcome<slots> result{};
            result.origin=origin;
            result.wait.holdoff=holdoff;
            result.wait.window=window;
            jointInput::Source<PCI,Timer,slots> run(pci,bar,timer,online,result);
            run.reference.armed.page=gates;
            run.reference.returned.page=gates+1;
            run.reference.count=gates+4;
            run.run(cal,sweep,key,pool);
            exporter=run.reference;
            order=exporter;
            timing=result.timing;
            edge=result.frontend.edge;
            release(&pool,timing.bus);
            expired=result.status==passive::Status::expired;
            uint64_t receipt[passive::SlotOutcome<slots>::wordCount]{};
            if (!jointInput::agrees(gates,origin,holdoff,slots,window) || !order.valid() || (!expired && result.status!=passive::Status::recorded) ||
                !result.encode(receipt,id) || !run.b.c.available() || !run.b.serial.command(0) ||
                PXIeWaiting(gates+4)!=1+records() || PXIeReleased(gates+4)!=(expired ? 1+records():0) ||
                !cross::Barrier{gates+2}.fresh() || !cross::Barrier{gates+3}.fresh()) return false;
            __builtin_memcpy(fixedReceipt,receipt,sizeof fixedReceipt);
            if (expired) valid=!order.masterOn && !order.masterOff;
            else {
                const bool allowed=order.masterOn>=order.end && order.masterOff>=order.masterOn &&
                    order.masterOff-order.masterOn>=timing.bus.masterUS;
                if (slots>2 || origin.code || window) {
                    fast::Segmented<slots,true> layout;
                    valid=allowed && layout.parse(timing.events,timing.changed,edge.bounds,origin,nullptr,window) &&
                        reader.beginSegments(layout);
                } else if constexpr (slots==2) valid=allowed && reader.begin(timing.events,timing.changed,edge.bounds);
            }
            return valid;
        }
        stream::Front<PCI,Timer> held(pci,bar,timer,online);
        if ((key && (key&0xffffu)!=sweep->profile.key()) ||
            !held.resolve(cal,sweep,key>>16) || (key && held.key()!=key) || !front.start(held)) {
            release(&pool,timing.bus);
            return false;
        }
        if (!front.before.wait(gates+2,held) || !cross::Barrier{gates+3}.fresh()) {
            release(&pool,timing.bus);
            front.finish(held,true);
            return false;
        }
        observation.origin=origin;
        observation.holdoff=holdoff;
        observation.window=window;
        observation.load=held.profile.loadMask;
        jointInput::Listen<PCI,Timer,slots> run(pci,bar,timer,online,sink,observation,gates);
        run.run(pool);
        timing=run;
        release(&pool,timing.bus);
        expired=observation.timeout;
        const bool idle=!run.b.c.lost && !run.b.c.pending && (sink.control.flags&record::idle) &&
            (timing.bus.flags&dma::link::restored) && !(timing.bus.flags&dma::link::retained) &&
            run.b.command(0);
        auto gatesIntact=[&] {
            return jointInput::agrees(gates,origin,holdoff,slots,window) && PXIeWaiting(gates)==observation.waiting && PXIeReleased(gates)==observation.waiting &&
                PXIeWaiting(gates+1)==observation.waiting && PXIeReleased(gates+1)==observation.waiting &&
                PXIeWaiting(gates+2)==front.before.opened && PXIeReleased(gates+2)==front.before.opened &&
                PXIeWaiting(gates+4)==1+records() && !PXIeReleased(gates+4);
        };
        const bool checked=idle && sink.ready && observation.valid(sink,timing) &&
            run.b.c.available() && front.before.confirmed<=sink.epoch && gatesIntact();
        uint64_t receipt[16]{};
        if (checked) writeHeader(preview,id,receipt);
        const bool admitted=checked && front.after.wait(gates+3,held) &&
            sink.finishedAt<=front.after.opened && gatesIntact();
        const bool released=front.finish(held,idle);
        if (!admitted || !released || !jointInput::agrees(gates,origin,holdoff,slots,window) ||
            observation.load!=(front.preset>>26)) return false;
        if (expired) valid=true;
        else {
            fast::Segmented<slots,false> index{};
            valid=index.template parse<true,false,false,true>(timing.events,timing.changed,{},origin,nullptr,window) && reader.beginSegments(index);
        }
        return valid;
    }

    bool writeHeader(Page &page,uint64_t id,uint64_t *out) const {
        uint64_t v[length]{};
        const uint32_t format=natural ? record::timedMarker(holdoff.tag(origin.marker(expired ? jointInput::failure(slots):jointInput::success(slots))),window):marker;
        v[0]=dma::pair(PXIeStampAPI,format); v[1]=id; v[2]=sender ? 2:3;
        v[3]=length; v[4]=Scan::span; v[5]=origin.lead(); v[6]=origin.trail();
        v[7]=origin.before(); v[8]=record::Origin::groups-origin.before(); v[9]=Page::perSlot*slots;
        v[10]=1; v[12]=sender ? edge.control.initialRecords:sink.control.initialRecords;
        if (natural) {
            v[11]=records(); v[12]=preset(); v[13]=sender ? edge.selection:0;
        }
        if (sender) {
            v[16]=order.start; v[17]=order.armed.opened; v[18]=order.armed.confirmed;
            v[19]=order.requested; v[20]=order.released; v[21]=order.returned.opened;
            v[22]=order.returned.confirmed; v[23]=order.end;
            v[24]=order.masterOn; v[25]=order.masterOff;
            v[26]=order.armed.polls; v[27]=order.returned.polls;
            v[28]=order.enableRead; v[29]=order.offRead;
            v[30]=routedRX; v[31]=order.valid();
            if (natural) {
                __builtin_memcpy(v+32,fixedReceipt,sizeof fixedReceipt);
                v[48]=exporter.firstRaw; v[49]=exporter.atWait;
                v[50]=exporter.armOrigin; v[51]=exporter.firstWait;
                v[52]=exporter.observed; v[53]=exporter.startTicket; v[54]=exporter.finishTicket;
                v[55]=dma::pair(edge.before.input,edge.after.input);
                v[56]=dma::pair(edge.active.input,edge.active.route);
                v[57]=dma::pair(edge.clockBefore,edge.clockActive);
                v[58]=dma::pair(edge.control.reads,edge.control.writes);
                v[59]=dma::pair(edge.control.first,edge.control.seen);
                v[60]=exporter.stopAck; v[61]=exporter.stopPolls;
                if (!edge.fixedRoute()) return false;
                v[62]=dma::pair(edge.before.route,edge.after.route);
                v[63]=dma::pair(edge.issuedRX,edge.issuedMux);
            } else {
                edge.meta(v+32,id);
                edge.trace(v+48);
            }
        } else {
            sink.path(v+16);
            sink.control.meta(v+32);
            v[33]=dma::pair(sink.control.flags,sink.ready);
            sink.control.trace(v+48);
            v[54]=dma::pair(PXIeRecordPoints,Scan::span);
            v[55]=dma::pair(PXIeCrossDivisor,0);
            sink.timestamps(v+64);
            if (natural) {
                v[62]=observation.stopIssued; v[63]=observation.stopChecked;
                v[64]=observation.waiting; v[65]=observation.firstRaw;
                v[66]=observation.noticed; v[67]=observation.latched;
                v[68]=dma::pair(observation.atWait,observation.atDone);
                v[69]=dma::pair(observation.status,timing.zeroCreditChecks);
                v[70]=dma::pair(timing.flags,timing.bus.flags);
                v[71]=dma::pair(timing.resetPolls,timing.streamEnd);
                v[72]=dma::pair(uint32_t(timing.preArmCount),timing.baselineChecks);
                v[73]=front.heldWords[0]; v[74]=front.heldWords[1];
                if constexpr (slots>2) {
                    if (observation.extraCount>4*slots-8) return false;
                    v[57]+=observation.extraCount;
                    for (unsigned i=0;i<2*slots-4;++i)
                        v[extraStart+i]=dma::pair(observation.extra[2*i],observation.extra[2*i+1]);
                }
            }
            if (front.complete) __builtin_memcpy(v+80,front.words,sizeof front.words);
        }
        if (!expired) {
            timing.meta(v+96);
            timing.details(v+112);
            timing.trace(v+128);
        }
        page.clear();
        __builtin_memcpy(static_cast<void *>(&page),v,sizeof v);
        __builtin_memcpy(out,v,16*sizeof(uint64_t));
        return true;
    }
};

using Endpoint=JointEndpoint<2>;
using FourInput=JointEndpoint<4>;
template<class Acquisition,uint32_t format,unsigned depth> struct PairController {
    static constexpr bool stepped=(depth==4 && format==PXIeJointBurstMarker) ||
                                  (depth==8 && format==PXIeJointEightMarker) ||
                                  (depth==16 && format==PXIeJointSixteenMarker);
    static_assert(stepped || (depth==2 && format==marker) || (depth>2 && format==jointInput::success(depth)));
    static constexpr unsigned pageCount=depth*Page::perSlot;
    Acquisition endpoint{};
    fast::PacketStream<Acquisition,format,depth,!stepped> pages{};
    fast::Controller::LastRead last{};
    Failure failure=Failure::none;
    uint64_t entry=0;
    bool begin(Phase &phase,uint64_t id,const jointBurst::Series *prior=nullptr) {
        if (!id || entry) return false;
        if (prior) {
            if (!stepped || depth!=4 || phase!=Phase::committed || !prior->next()) return false;
        } else if (phase!=Phase::fresh) return false;
        entry=id;
        phase=Phase::arming;
        return true;
    }
    bool abort(Phase &phase,Page &page,Failure error) {
        page.clear();
        phase=Phase::fault;
        if (failure==Failure::none) failure=error;
        return false;
    }
    bool bootstrap(Phase &phase,Page &page,uint64_t *out,bool blocks=false) {
        if (phase!=Phase::arming || !entry) return abort(phase,page,Failure::timing);
        bool expiry=false;
        if constexpr (!stepped) {
            expiry=endpoint.expired;
            if (blocks && !expiry && !endpoint.useBlocks()) return abort(phase,page,Failure::timing);
            if (!expiry && !pages.bind(endpoint,entry,endpoint.natural,endpoint.origin,endpoint.holdoff,endpoint.window))
                return abort(phase,page,Failure::timing);
        } else if (blocks || !pages.bind(endpoint,entry)) return abort(phase,page,Failure::timing);
        if (!endpoint.bootstrap(page,entry,out)) return abort(phase,page,Failure::timing);
        phase=expiry ? Phase::committed:Phase::reading;
        return true;
    }
    template<class Run>
    bool advance(Phase &phase,Page &page,uint64_t id,uint64_t sequence,uint64_t *out,Run run) {
        if (phase!=Phase::reading || !out || entry!=id || !pages.mayRead(id,sequence)) return false;
        fast::Controller::WaveBuffers<depth,fast::BufferSlots<depth,true>> scratch;
        auto get=[&](auto tag,unsigned slot,unsigned seek,bool resume) {
            last.requested(slot,seek);
            auto capture=[&](auto &wave) {
                if constexpr (stepped && depth==4) {
                    wave.jointWindow=wave.limit==PXIeStreamWindowBytes;
                }
                const bool ok=run(wave);
                last.remember(wave);
                return ok;
            };
            return scratch.read(tag,slot,seek,resume,capture);
        };
        if (!pages.next(id,sequence,page,get)) return abort(phase,page,Failure::transfer);
        __builtin_memcpy(out,page.receipt,sizeof page.receipt);
        if (pages.delivered()==pageCount) phase=Phase::received;
        return true;
    }
    bool commit(Phase &phase,Page &page,uint64_t id,uint64_t sequence,uint64_t *out) {
        if (phase!=Phase::received || !out || entry!=id ||
            !pages.commit(id,sequence) || !endpoint.complete()) return false;
        page.acknowledgeCommit(out);
        phase=Phase::committed;
        return true;
    }
};
using Controller=PairController<Endpoint,marker,2>;
using FourController=PairController<FourInput,PXIeJointFourMarker,4>;
using EightInputController=PairController<JointEndpoint<8>,PXIeJointInputEightMarker,8>;
using SixteenInputController=PairController<JointEndpoint<16>,PXIeJointInputSixteenMarker,16>;
static_assert(FourController::pageCount==212 && EightInputController::pageCount==424 &&
              SixteenInputController::pageCount==848);
} // namespace topaz::analog::coupled
