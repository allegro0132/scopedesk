#pragma once
#include "TomicJointBurst.hpp"
#include "TomicJointSeries.hpp"
#include "TomicPairedSession.hpp"

namespace topaz::analog::jointBurst {
using fast::Page;
constexpr unsigned words=PXIeJointBurstWords;
constexpr uint32_t marker=PXIeJointBurstMarker;
static_assert(sizeof(Page)>=8*words && words==160 && burst::Report::wordCount==126 &&
              Events::traceWords==26 && 6*sizeof(PXIeBarrier)<=PXIeBarrierBytes);
inline bool fresh(PXIeBarrier *p,unsigned start=0) {
    if (!p || start>4) return false;
    for (unsigned i=start;i<6;++i) if (!cross::Barrier{p+i}.fresh()) return false;
    return true;
}

// Sender header ends after its local burst report and the verified
// waiting cursor. On B the variable portion starts at word 64. Reserve
// enough space for both formats and require zero padding on the host.
template<unsigned N> class TrainEndpoint {
public:
    static_assert(burst::validCount(N));
    static constexpr unsigned slots=N;
    static constexpr uint32_t marker=Profile<N>::marker;
    using Sender=burst::TrainReport<N>;
    using Layout=typename Sender::Layout;
    using Emitter=TrainEmitter<N>;
    using Receiver=TrainReceiver<N>;
    using Events=dma::EventBatch<N>;
    static constexpr unsigned words=34+Sender::wordCount;
    static constexpr unsigned finishBase=64+2*N,frontBase=finishBase+8,metaBase=frontBase+16;
    static constexpr unsigned traceBase=metaBase+32,visitBase=traceBase+Events::traceWords;
    static_assert(visitBase+N<=words-2 && words*8<=sizeof(Page));
    static_assert(words==(N==4 ? PXIeJointBurstWords:N==8 ? PXIeJointEightWords:PXIeJointSixteenWords));
private:
    static bool untouched(PXIeBarrier *gates,unsigned start) {
        if constexpr (N==4) return fresh(gates,start);
        if (!gates || start>4 || !Profile<N>::intact(gates+5)) return false;
        for (unsigned i=start;i<5;++i) if (!cross::Barrier{gates+i}.fresh()) return false;
        return true;
    }
    fast::SlotReader<slots> reader{};
    fast::Response response[slots]{};
    bool attempted=false,valid=false,bad=false;
    bool shape(unsigned i) const {
        return sender ? response[i].valid(source.edge.channel,source.edge.rising):response[i].quiet();
    }
    bool writeHeader(Page &page,uint64_t id,uint64_t *out) const {
        uint64_t v[words]{};
        v[0]=pair(PXIeStampAPI,marker); v[1]=id; v[2]=sender ? 2:3; v[3]=words;
        v[4]=Layout::span; v[5]=PXIeCrossPreTicks; v[6]=PXIeCrossPostTicks;
        v[7]=fast::pre; v[8]=fast::post; v[9]=slots*Page::perSlot;
        v[10]=1; v[11]=slots; v[12]=sender ? source.edge.profile.key():front.preset;
        v[13]=sender ? source.request():0;
        if (sender) {
            if (!order.sealed(source) || !source.encode(v+32,id)) return false;
            v[14]=order.startTicket; v[15]=order.doneTicket;
            v[16]=order.start; v[17]=order.armed.opened; v[18]=order.armed.confirmed;
            v[19]=order.requested; v[20]=order.released; v[21]=order.returned.opened;
            v[22]=order.returned.confirmed; v[23]=order.end;
            v[24]=order.masterOn; v[25]=order.masterOff;
            v[26]=order.armed.polls; v[27]=order.returned.polls;
            v[28]=order.enableRead; v[29]=order.offRead;
            v[30]=coupled::routedRX;
            if (pulse!=order.pulse.requested) return false;
            if (pulse) {
                for (unsigned j=0;j<4;++j) v[26+j]|=uint64_t(order.pulse.gates[j])<<32;
                v[30]|=uint64_t(PXIePulseClosed)<<32;
            }
            // A's local report has no initial-count field. Use only the
            // reserved high half for v276 series. B already has word 63.
            v[31]=pair(1,uint32_t(source.edge.control.initialRecords));
            v[words-2]=order.confirmedRaw;
        } else {
            const auto &s=sink.state;
            if (!s.ready || !sink.valid()) return false;
            if (pulse) v[15]=PXIePulseClosed;
            s.path(v+16);
            s.control.meta(v+32); v[33]=pair(s.control.flags,s.ready);
            s.control.trace(v+48);
            v[54]=pair(PXIeRecordPoints,Layout::span);
            v[55]=pair(PXIeCrossDivisor,0);
            for (unsigned j=0;j<slots;++j) {
                v[64+2*j]=sink.seen[j];
                v[65+2*j]=sink.raw[j];
                v[visitBase+j]=sink.at[j];
            }
            v[words-2]=sink.waitingPolls;
            v[finishBase]=sink.completed; v[finishBase+1]=sink.ticket; v[finishBase+2]=sink.visits;
            v[finishBase+3]=s.masterStart; v[finishBase+4]=s.masterReleased;
            v[finishBase+5]=s.barrierOpen; v[finishBase+6]=s.barrierConfirmed; v[finishBase+7]=s.barrierPolls;
            if (front.complete) __builtin_memcpy(v+frontBase,front.words,sizeof front.words);
            sink.timing.meta(v+metaBase); sink.timing.details(v+metaBase+16); sink.timing.trace(v+traceBase);
        }
        v[words-1]=passTicket;
        page.clear();
        __builtin_memcpy(static_cast<void *>(&page),v,sizeof v);
        __builtin_memcpy(out,v,16*sizeof(uint64_t));
        return true;
    }
public:
    bool sender=false,pulse=false;
    uint64_t passTicket=0;
    uint64_t firstStart=0,firstReference=0,lastReference=0;
    uint64_t priorReference() const {return passTicket&PassRequest::mask;}
    bool restoredForSeries() const {
        return sender ? source.edge.after.jointIdle():sink.state.after.jointIdle();
    }
    template<bool analog> bool indexed(const fast::Segmented<slots,analog> &index) {
        const auto *a=index.at(0);
        const auto *b=index.at(slots-1);
        if (!a || !b || analog!=sender || timing().previousReference!=priorReference()) return false;
        if constexpr (slots==4) {
            if (!reader.template beginSegments<analog,false,true>(index,priorReference())) return false;
        } else if (priorReference() || !reader.beginSegments(index)) return false;
        firstStart=a->start;
        firstReference=a->reference;
        lastReference=b->reference;
        return true;
    }
    Emitter order{};
    Sender source{};
    Receiver sink{};
    coupled::ListenerFront front{};
    struct Selection { unsigned channel,rising,selection; };
    Selection report() const {
        const auto &e=source.edge;
        return sender ? Selection{e.channel,unsigned(e.rising),e.selection}:Selection{2,1,0};
    }
    const Events &timing() const {return sender ? source.timing:sink.timing;}
    const record::Result &control() const {return sender ? source.edge.control:sink.state.control;}
    bool ready() const {return valid && !bad && reader.active && reader.fault==fast::Fault::none;}
    fast::Fault fault() const {return bad ? fast::Fault::response:reader.fault;}
    unsigned framesRead() const {return reader.accepted;}
    unsigned transfers() const {return reader.transfers;}
    bool complete() const {
        if (!valid || bad || !reader.complete()) return false;
        for (unsigned j=0;j<slots;++j) if (!shape(j)) return false;
        return true;
    }
    template<class Get> bool next(unsigned number,fast::Frame &out,Get get) {
        if (!ready() || !reader.next(number,out,get)) return false;
        const unsigned local=number%fast::Reader::frames;
        if (local && (!response[out.segment].add(out,pulse ? (sender ? 0:1):2) || (local==fast::count && !shape(out.segment)))) {
            bad=true;
            return false;
        }
        return true;
    }
    bool bootstrap(Page &page,uint64_t id,uint64_t *out) const {
        return ready() && !framesRead() && id && out && (sender || front.complete) && writeHeader(page,id,out);
    }

    template<class PCI,class Timer,class Backend,class Release>
    bool acquire(PCI *pci,uint8_t bar,Timer &timer,uint32_t *online,bool isSource,const calibration::Result *cal,
                 const Sweep *sweep,PXIeBarrier *gates,Backend &pool,Release release,Page &preview,uint64_t id,Request request) {
        if (attempted) return false;
        attempted=true;
        sender=isSource;
        // The ticket was just installed by the probe's Series::open, never
        // by a user page. The receiver retains 4 words per event, A retains 5.
        const auto prior=priorReference();
        if ((passTicket && (N!=4 || passTicket!=PassRequest::receipt(unsigned(passTicket>>61),prior))) ||
            (pulse && (!passTicket || N!=4 || !sweep || sweep->profile.key()!=PXIeWidePilotFront ||
                       (sender && request.key()!=34))) ||
            !request.accepts(sender) || !id || !pci || !online || !__atomic_load_n(online,__ATOMIC_ACQUIRE) ||
            !cal || !cal->ok() || !sweep || !sweep->ok() ||
            !Profile<N>::front(sweep->profile.key(),passTicket!=0,sender,request) ||
            sweep->profile.split() || !sweep->profile.word() || !fresh(gates)) {
            release(&pool,timing().bus);
            return false;
        }
        if constexpr (N>4) {
            if (!jointInput::notice(gates+5,Profile<N>::value()) || !untouched(gates,0)) {
                release(&pool,timing().bus);
                return false;
            }
        }
        if (sender) {
            Source<PCI,Timer,N> run(pci,bar,timer,online,source);
            if (prior) {
                run.previousReference=prior;
                run.repeatedAnalog=true;
                source.edge.previousReceiver=analogIdleRX;
                source.edge.control.rearmed=source.edge.control.resumedJointSteps=true;
            }
            run.reference.notice=gates+5;
            run.reference.armed.page=gates;
            run.reference.returned.page=gates+1;
            run.reference.expectedKey=request.key();
            run.reference.expectedFront=sweep->profile.key();
            run.reference.pulse.requested=pulse;
            run.run(cal,sweep,request.key(),pool);
            order=run.reference;
            release(&pool,source.timing.bus);
            Layout index;
            valid=order.sealed(source) && run.b.c.available() && run.b.serial.command(0) &&
                PXIeWaiting(gates)==order.startTicket && PXIeReleased(gates)==order.startTicket &&
                PXIeWaiting(gates+1)==order.doneTicket && PXIeReleased(gates+1)==order.doneTicket && untouched(gates,2) &&
                index.template parse<false,(N>4),true>(source.timing.events,source.timing.changed,source.edge.bounds) && indexed(index);
            return valid;
        }
        stream::Front<PCI,Timer> held(pci,bar,timer,online);
        if (!held.resolve(cal,sweep) || held.key()!=sweep->profile.key() || !front.start(held)) {
            release(&pool,sink.timing.bus);
            return false;
        }
        if (!front.before.wait(gates+2,held) || !untouched(gates,3) || !cross::Barrier{gates}.fresh() ||
            !cross::Barrier{gates+1}.fresh()) {
            release(&pool,sink.timing.bus);
            front.finish(held,true);
            return false;
        }
        Listen<PCI,Timer,N> run(pci,bar,timer,online,sink,gates,gates+1,gates+5);
        if (prior) {
            run.previousReference=prior;
            run.repeatedListener=true;
            sink.state.control.rearmed=sink.state.control.resumedJointSteps=true;
        }
        run.run(pool);
        release(&pool,sink.timing.bus);
        const bool idle=!run.b.c.lost && !run.b.c.pending && (control().flags&record::idle) &&
            (timing().bus.flags&link::restored) && !(timing().bus.flags&link::retained) && run.b.command(0);
        auto intact=[&] {
            return run.intact() && PXIeWaiting(gates+1)==sink.ticket && PXIeReleased(gates+1)==sink.ticket &&
                PXIeWaiting(gates+2)==front.before.opened && PXIeReleased(gates+2)==front.before.opened && untouched(gates,4);
        };
        uint64_t tmp[16]{};
        const bool admitted=idle && sink.state.ready && run.b.c.available() && front.before.confirmed<=sink.state.epoch &&
            intact() && writeHeader(preview,id,tmp) && front.after.wait(gates+3,held) &&
            sink.state.finishedAt<=front.after.opened && intact();
        const bool released=front.finish(held,idle);
        typename Receiver::Layout index;
        valid=admitted && released && index.template parse<(N>4)>(sink.timing.events,sink.timing.changed) && indexed(index);
        return valid;
    }
};
template<unsigned N> using TrainController=coupled::PairController<TrainEndpoint<N>,TrainEndpoint<N>::marker,N>;
using Endpoint=TrainEndpoint<4>;
using Controller=TrainController<4>;
static_assert(TrainController<8>::pageCount==424 && TrainController<16>::pageCount==848);
static_assert(TrainEndpoint<4>::visitBase==154 && TrainEndpoint<4>::words==words && TrainEndpoint<4>::marker==marker);
static_assert(Controller::pageCount==212 && 2*slots*fast::bytes==168955904);
} // namespace topaz::analog::jointBurst
