#include "joint_burst_bus.hpp"
#include "listener_bus.hpp"
#include "passive_bus.hpp"
#include "band_fixture.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicJointBurstSession.hpp"
#include <fstream>
#include <cstring>
#include <cassert>
#include <memory>

namespace fast=topaz::analog::fullRate;
template<unsigned N> struct Peer:ListenerBus {
    PXIeBarrier gates[6]{};
    explicit Peer(const TrainSender<N> &sender, const quad::TrainEmitter<N> &order, const void *memory,uint64_t shift=0) {
        entrance=&gates[2]; exitGate=&gates[3]; preview=memory;
        scenario=6;board.expectedSlots=N;extent=topaz::dma::EventBatch<N>::extent;num=4*N;
        time=board.time=1270000+shift;
        board.reg(0x201f8)=0xc03;
        canEnter=order.armed.opened+200;
        canRelease=order.doneTicket+200;
        canRestore=order.masterOff+135000;
        serial.spanMV=1000;
        serial.bandMHz=20;
        for(unsigned i=0;i<N;++i) board.incoming[i]=sender.edge[i];
    }
    void delayUS(unsigned us) {
        if (cmd==2 && us==quad::TrainReceiver<N>::intervalUS) {time+=us;return;}
        if (cmd==2 && us==200) {
            assert(!installed && !grants && confirmations==2 && !startedOnce && !reg(0x26810));
            time+=us;
            if (time>=canRelease) assert(PXIeAnswer(gates+1,PXIeWaiting(gates+1)));
            return;
        }
        ListenerBus::delayUS(us);
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a!=0x26810) {ListenerBus::MemoryWrite32(b,a,v);return;}
        assert(cmd==6 && prepared==3 && board.arm && board.latched && board.received==N &&
               time>=canRelease && confirmations==2 && !reg(a) && enabled && v==40*N+8 && ++grants==1);
        uint64_t edges[N]{};
        for (unsigned i=0;i<N;++i) edges[i]=board.incoming[i];
        quadEvents(data[0],987654321,board.epoch,edges,false);
        reg(a)=v-4*N*8;
        reg(0x22a0)=4*N*8;
    }
};
struct RecordWave: WaveBus {
    bool excite=false, rising=true;
    unsigned channel=0;
    uint32_t trigger=0;
    unsigned transient=0;
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        WaveBus::MemoryRead32(bar,a,v);
        if (transient && a==0x21030 && seeks==3 && !stops && readyReads==transient) {
            assert(!grants && !issues && !starts && cmd==2);
            *v=0x53;
        }
    }
    void MemoryWrite32(unsigned bar,unsigned a,uint32_t v) {
        WaveBus::MemoryWrite32(bar,a,v);
        if (a!=0x21088 || v!=16 || fault) return;
        unsigned span=stride/8;
        for (unsigned j=0;j<initial/8;++j) {
            unsigned index=j+seek/8;
            bool after=((index-trigger)&(span-1))<span/2;
            for (unsigned k=0;k<4;++k) {
                const int value=int((index+5*k)%13)-6+(excite && k/2==channel ? (after==rising ? 120:-120):0);
                uint16_t word=uint16_t(unsigned(value)<<6);
                data[0][j*8+k*2]=uint8_t(word);
                data[0][j*8+k*2+1]=uint8_t(word>>8);
            }
        }
    }
};
template<class T> static void save(std::ofstream *file,const T &data) {
    if (file) { file->write(reinterpret_cast<const char *>(&data),sizeof data);assert(*file); }
}
static void tables(std::ofstream *file,const AnalogCal &c,const analog::Sweep &s,unsigned id) {
    uint64_t meta[16]{};
    c.encode(meta,id);save(file,meta);save(file,c.image);
    auto chip=std::make_unique<Chip>();
    auto trim=exercise(*chip,c,true);
    trim.encode(meta,id);save(file,meta);
    s.encode(meta,id);save(file,meta);
    for (const auto &f:s.frame) save(file,f.raw);
}
template<unsigned N,class Layout> static bool record(quad::TrainController<N> &c,fast::Phase &phase,const Layout &index,
                                          std::ofstream *file,unsigned fault=0,unsigned damaged=0) {
    const auto id=c.entry;
    auto p=std::make_unique<fast::Page>();
    uint64_t v[16]{},head[quad::TrainEndpoint<N>::words]{};
    constexpr unsigned pages=53*N;
    static_assert(quad::TrainController<N>::pageCount==pages);
    assert(c.bootstrap(phase,*p,v));
    std::memcpy(head,p.get(),sizeof head);
    assert(!std::memcmp(head,v,sizeof v) && head[2]==(c.endpoint.sender?2:3));
    const auto choice=c.endpoint.report();
    assert(head[13]==choice.selection && head[11]==N && head[9]==pages &&
        head[0]==topaz::dma::pair(PXIeStampAPI,quad::TrainEndpoint<N>::marker) &&
        head[3]==quad::TrainEndpoint<N>::words && head[4]==536870912/N && head[head[3]-2] && head[head[3]-1]==c.endpoint.passTicket);
    if (!c.endpoint.sender) {
        for (unsigned j=quad::TrainEndpoint<N>::visitBase+N;j<head[3]-2;++j) assert(!head[j]);
    }
    if (c.endpoint.sender) {
        assert((head[34]&0xffffffffu)==choice.selection && (head[34]>>32)==1000);
        assert((head[47]>>56)==uint8_t(c.endpoint.source.requestedMV));
    }
    save(file,head);
    unsigned n=0;
    auto read=[&](auto &w) {
        assert(w.slot<N && w.resuming==bool(n || c.endpoint.priorReference()));
        if (++n==fault) return false;
        RecordWave wave;
        wave.excite=c.endpoint.sender!=(damaged==w.slot+1);
        wave.channel=c.endpoint.sender ? choice.channel:0;
        wave.rising=choice.rising;
        wave.initial=wave.payloadBytes=w.limit;
        wave.stride=w.slotSpan;
        wave.slot=w.slot;
        wave.seek=w.seek;
        wave.trigger=(index.at(w.slot)->first+fast::pre)%(wave.stride/8);
        assert(w.jointWindow==(N==4 && w.limit==PXIeStreamWindowBytes));
        // Exercise real page packing and both validators, at the same
        // physical read number as the B-side refusal in group two.
        const unsigned group=unsigned(c.endpoint.passTicket>>61);
        if (group==2 && n==2461 && !c.endpoint.sender) wave.transient=1;
        if (group==3 && n==6 && c.endpoint.sender) wave.transient=2;
        if (w.resuming) wave.reg(0x24800)=0x402;
        assert(w.begin());
        Test probe(&wave,7,wave,wave,w.bus,&w);
        probe.run(true);
        assert(!wave.cmd && wave.completed==3 && w.qualified());
        assert(w.deferred53==bool(wave.transient) && wave.seeks==3);
        if (wave.transient) assert(w.seekPolls==2 && wave.grants==1 && wave.issues==1);
        return true;
    };
    for (unsigned i=1;i<=c.pageCount;++i) {
        assert(!c.advance(phase,*p,id+1,i,v,read) && !c.advance(phase,*p,id,i+1,v,read) &&
            !c.advance(phase,*p,id,i-1,v,read) && !c.commit(phase,*p,id,pages+1,v));
        if (!c.advance(phase,*p,id,i,v,read)) {
            const uint8_t *bytes=reinterpret_cast<const uint8_t *>(p.get());
            assert((fault || damaged) && phase==fast::Phase::fault);
            if (fault) assert(n==fault && c.last.number==n);
            if (damaged) assert(c.endpoint.fault()==fast::Fault::response);
            for (unsigned j=0;j<sizeof(*p);++j) assert(!bytes[j]);
            return false;
        }
        assert(!std::memcmp(v,p->receipt,sizeof v) && v[0]==head[0] && v[1]==id && v[2]==i &&
            v[5]==n && v[9]==(i==pages) && v[10]==choice.channel && v[11]==choice.rising && v[12]==head[13]);
        save(file,*p);
    }
    assert(!c.commit(phase,*p,id,pages,v) && !c.commit(phase,*p,id+1,pages+1,v) && c.commit(phase,*p,id,pages+1,v));
    assert(!c.commit(phase,*p,id,pages+1,v) && phase==fast::Phase::committed && v[9]==2);
    save(file,v);
    return true;
}
// Preserve the actual previous completion (or a cleared counter), including
// the receive path, on the next invocation. A fresh PCI model hides rearm bugs.
struct Carry {
    uint32_t receiver=0,records=0,bytes=0;
    template<class Endpoint> void closed(const Endpoint &e) {
        assert(e.ready() && e.control().afterRecords==4 && !e.control().afterRaw);
        receiver=e.sender ? e.source.edge.after.input:e.sink.state.after.input;
        records=uint32_t(e.control().afterRecords);
        bytes=e.timing().observed;
        assert(receiver==0x3c076 && bytes==(e.sender ? 160:128));
    }
};
template<class T,bool Sender> struct FromPrior:T {
    using T::T;
    Carry carry{};
    unsigned partial=0,residualMux=0;
    void resume(Carry c,unsigned n) {
        if (n<=1) return;
        carry=c;
        if (n==3) carry.records=0;
        if (n==4) carry.bytes=0;
        this->expectedIdle=this->reg(0x24800)=n==3 ? 0x40402:0x402;
        this->reg(0x2160)=0x1000c001;
        this->reg(0x2260)=0x1000c002;
    }
    void corrupt(unsigned bad) {
        switch (bad) {
        case 1: break; // v275: no propagation of the previous ticket
        case 2: carry.bytes=Sender ? 128:160; break;
        case 3: carry.records=3; break;
        case 4: partial=64; break;
        case 5: carry.receiver=0x3c077; break;
        case 6: carry.receiver=2; break;
        case 7: this->expectedIdle=this->reg(0x24800)=0x403; break;
        case 8: residualMux=0x6000f; break;
        case 9: this->board.reg(trig::tx)=0x2322; break;
        case 10: this->reg(0x2058)=1; break;
        }
    }
    template<class Endpoint> void refused(const Endpoint &e,unsigned bad) {
        const auto &d=e.timing().bus;
        using namespace topaz::dma::link;
        assert(!e.ready() && !this->cmd && !this->board.armed && !this->grants &&
               !this->startedOnce && !this->installed && !(d.flags&(enabled|started|retained)));
        if (bad==1 || bad==7 || bad==10) {
            if (!Sender) {
                // B's front-end gate has its own snapshot before opening
                // either barrier or creating the event DMA transaction.
                assert(e.front.failure==unsigned(topaz::record::Error::unsafe) &&
                       !e.front.writes && !d.reads && !e.front.before.confirmed);
                return;
            }
            assert(d.fault==topaz::dma::link::Fault::snapshot && d.errorAt==0x21070);
            assert(d.snapshotIssues==(bad==10 ? 2048:4) && d.idleWave==(bad==7 ? 0x403:0x402));
        }
    }
    void MemoryRead32(unsigned bar,unsigned a,uint32_t *v) {
        T::MemoryRead32(bar,a,v);
        if (!carry.receiver || *v==UINT32_MAX) return;
        if (a==trig::rx) {
            if constexpr (Sender) { if (!this->board.selected) *v=carry.receiver; }
            else if (!this->board.muxWrites) *v=carry.receiver;
        }
        if (a==trig::mux && residualMux) *v=residualMux;
        if (a==0x22a0 && !this->startedOnce) *v=carry.bytes;
        if (!this->board.armed) {
            if (a==0x210a4) *v=carry.records;
            if (a==0x2109c) *v=partial;
        }
    }
};
struct PairSeries {
    Carry source{},sink{};
    quad::Series a,b;
    fast::Phase left=fast::Phase::fresh,right=fast::Phase::fresh;
    unsigned number=1;
};
static void seriesValidation() {
    using namespace quad;
    auto allow=[](const Series &s,uint64_t selector,unsigned n=4) {
        return fast::permits(fast::Phase::committed,selector,true,n,0,s.admitsCommitted(selector));
    };
    assert(!PassRequest{2}.valid() && !PassRequest{3}.valid() && !PassRequest{UINT64_MAX}.valid());
    for (unsigned i=0;i<256;++i) {
        auto high=uint64_t(PXIeJointSeriesTag+i)<<32;
        assert(PassRequest{high|2}.valid()==(i>0 && i<=4));
        assert(!PassRequest{high|0x10003}.valid());
        if (!i || i>4) continue;
        for (unsigned j=0;j<65536;++j) {
            const PassRequest pass{high|j};
            assert(pass.pass()==i && pass.valid() && pass.base()==j);
            assert(Request{pass.base()}.accepts(true)==Request{j}.accepts(true));
            assert(Request{pass.base()}.accepts(false)==Request{j}.accepts(false));
        }
        for (unsigned j=16;j<64;++j) {
            const PassRequest altered{(high|3)^(uint64_t(1)<<j)};
            assert(!altered.valid() || altered.pass()!=i);
        }
    }
    Series s{};
    assert(s.fresh() && !s.ticket() && !s.acknowledge(0) && !s.next());
    for (unsigned i=1;i<=4;++i) {
        const auto last=s.last;
        const auto old=s.ticket();
        assert(!s.open(0) && !s.open(i+1) && !s.open(i-1));
        assert(s.open(i) && !s.open(i) && !s.open(i+1) && !s.next());
        assert(s.previous==last && !s.first && !s.last && !s.archived);
        assert(!allow(s,PXIeJointBurstBegin) && !allow(s,PXIeJointBurstCommit));
        assert(!s.observed(old,last+1,last+2,last+3) && !s.acknowledge(s.ticket()));
        assert(!s.observed(s.ticket(),last+1,last+1,last+3));
        assert(!s.observed(s.ticket(),last+1,last+2,last+2));
        assert(!s.observed(s.ticket(),last+1,last+2,uint64_t(1)<<61));
        if (last) assert(!s.observed(s.ticket(),last,last+1,last+2));
        assert(s.observed(s.ticket(),last+1,last+2,last+3) && s.complete());
        assert(!s.observed(s.ticket(),last+1,last+2,last+3) && !s.next());
        assert(!allow(s,PXIeJointBurstBegin) && allow(s,PXIeJointBurstCommit));
        assert(!allow(s,PXIeJointBurstCommit,8) && !allow(s,PXIeJointBurstCommit,16));
        assert(!s.acknowledge(old) && s.acknowledge(s.ticket()) && !s.acknowledge(s.ticket()));
        assert(!allow(s,PXIeJointBurstCommit) && allow(s,PXIeJointBurstBegin)==(i<4));
        assert(!allow(s,PXIeJointBurstBegin,8) && !allow(s,PXIeJointEightBegin,8));
        assert(!allow(s,PXIeJointBegin,0) && !allow(s,PXIeFullBegin));
        assert(s.next()==(i<4));
    }
    assert(!s.open(5) && !s.next());
}
template<unsigned N=4> static void acquire(std::ofstream *file,unsigned fail=0,unsigned shape=0,unsigned issue=0,unsigned key=33,PairSeries *passes=nullptr,unsigned bad=0) {
    auto cal=withBands(fixture()),otherCal=withBands(fixture(500));
    cal.elapsed=7011;otherCal.elapsed=7023;
    auto s=frontCheck(cal,1000,20),t=frontCheck(otherCal,1000,20);
    auto left=std::make_unique<quad::TrainController<N>>();
    auto right=std::make_unique<quad::TrainController<N>>();
    auto preview=std::make_unique<fast::Page>();
    auto phase=passes ? passes->left:fast::Phase::fresh;
    auto other=passes ? passes->right:fast::Phase::fresh;
    const auto shift=passes ? 1000000ull*(passes->number-1):0ull;
    if (file) {tables(file,cal,s,456);tables(file,otherCal,t,457);}
    unsigned released=0;
    auto cleanup=[&](auto *p,const auto &){assert(!p->cmd);++released;};
    PXIeTomicEdgeChoice edge{};
    assert(pxieTomicEdgeChoice(key,&edge));
    FromPrior<TrainSender<N>,true> a(edge.input);
    a.board.rising=edge.rising;
    quad::Request request{key==33 ? 2u:(key<<8)|2u};
    a.mixedTriplets=true;
    a.time=a.board.time=1300000+shift;
    auto &x=left->endpoint;
    if (passes) {
        const auto n=passes->number;
        a.resume(passes->source,n);
        assert(N==4 && n>=1 && n<=4 && !fail && !shape && !issue);
        if (n>1) assert(!left->begin(phase,456) && !right->begin(other,457));
        assert(left->begin(phase,456,n>1 ? &passes->a:nullptr));
        assert(right->begin(other,457,n>1 ? &passes->b:nullptr));
        assert(passes->a.open(n) && passes->b.open(n));
        x.passTicket=passes->a.ticket();
        right->endpoint.passTicket=passes->b.ticket();
        if (bad && bad<=10) {
            a.corrupt(bad);
            if (bad==1) x.passTicket=0;
        }
    } else assert(left->begin(phase,456) && !left->begin(phase,456));
    const bool sent=x.acquire(&a,7,a,&a.board.available,true,&cal,&s,a.gates,a,cleanup,*preview,456,request);
    if (bad && bad<=10) { assert(!sent && released==1); a.refused(x,bad); return; }
    if (!sent) std::fprintf(stderr,"Pass %u sender front %u control %u DMA %u mask %x at %x\n",
        passes ? passes->number:0,x.front.phase,unsigned(x.control().error),
        unsigned(x.timing().bus.fault),x.timing().bus.snapshotIssues,x.timing().bus.errorAt);
    assert(sent);
    assert(released==1 && x.ready() && !a.cmd && !a.board.pulses);
    assert(x.report().channel==edge.input && x.report().rising==edge.rising && x.report().selection==key);
    const auto &h=x.order;
    FromPrior<Peer<N>,false> b(a,h,preview.get(),shift);
    if (passes) b.resume(passes->sink,passes->number);
    if (bad>10) b.corrupt(bad-10);
    b.issue=issue;
    auto &y=right->endpoint;
    if (!passes) assert(right->begin(other,457));
    const bool ok=y.acquire(&b,7,b,&b.board.available,false,&otherCal,&t,b.gates,b,cleanup,*preview,457,quad::Request{3});
    assert(released==2 && !b.cmd && !b.board.txWrites && !b.board.arm);
    if (bad>10) {assert(!ok); b.refused(y,bad-10);return;}
    if (issue) {assert(!ok);return;}
    const auto &receiver=y.sink;
    const auto &e=receiver.state;
    if (!ok)
        std::fprintf(stderr,"Front %u fault %u at %x, visits %u, ready %u, state %u, error %u, confirmed %llu, epoch %llu, control %u, listener %u\n",
            y.front.phase,y.front.failure,y.front.at,receiver.visits,e.ready,e.stage,unsigned(e.control.error),
            (unsigned long long)y.front.before.confirmed,(unsigned long long)e.epoch,e.control.flags,
            unsigned(receiver.timing.bus.fault));
    assert(ok && y.ready() && h.masterOn>e.masterReleased && h.released<=e.masterStart &&
        e.armed<=h.requested && h.armed.confirmed>=receiver.seen[0] && e.finishedAt<=h.returned.confirmed);
    assert(y.front.before.opened<=h.startTicket && h.startTicket<=y.front.before.confirmed && h.masterOff<=y.front.after.confirmed);
    quad::fast::CoupledTrain<N> index{};
    assert(index.template parse<true>(x.timing().events,5*N,x.source.edge.bounds,y.timing().events,4*N));
    assert((x.timing().events[6]>>61)==5 && (y.timing().events[5]>>61)==3);
    if (passes) {
        passes->source.closed(x);
        passes->sink.closed(y);
        assert(passes->a.observed(x.passTicket,x.firstStart,x.firstReference,x.lastReference));
        assert(passes->b.observed(y.passTicket,y.firstStart,y.firstReference,y.lastReference));
        assert(!passes->a.next() && !passes->b.next());
    }
    assert(record<N>(*left,phase,*index.sender(),file,fail,shape)==!(fail||shape));
    assert(record<N>(*right,other,*index.receiver(),file,fail,shape)==!(fail||shape));
    if (passes) {
        assert(left->pages.accepted() && right->pages.accepted());
        assert(passes->a.acknowledge(x.passTicket) && !passes->b.next());
        assert(passes->b.acknowledge(y.passTicket));
        passes->left=phase;
        passes->right=other;
        ++passes->number;
    }
}
int main(int argc,char **argv) {
    if (argc==1 || (argc==3 && std::strcmp(argv[2],"--series")==0)) {
        seriesValidation();
        PairSeries passes;
        for (unsigned i=1;i<=4;++i) {
            std::ofstream file;
            if (argc==3) {
                file.open(std::string(argv[1])+"-"+std::to_string(i)+".bin",std::ios::binary);
                assert(file);
            }
            acquire(argc==3 ? &file:nullptr,0,0,0,i==1 ? 33:i==2 ? 4:i==3 ? 65:66,&passes);
            if (argc==3) {file.close();assert(file);}
            if (i==1) for (unsigned fault=1;fault<=20;++fault) {
                if (fault==11) continue;
                auto prior=passes;
                acquire(nullptr,0,0,0,4,&prior,fault);
                assert(prior.number==2 && !prior.a.next() && !prior.b.next());
            }
        }
        assert(passes.number==5 && !passes.a.next() && !passes.b.next());
        std::puts("Shared series: four passes, 1696 pages, 19 dirty starts, stale tickets and fifth pass rejected");
        if (argc==3) return 0;
    }
    const bool alternate=argc==3 && std::strcmp(argv[2],"--alternate")==0;
    const bool eight=argc==3 && std::strcmp(argv[2],"--eight")==0;
    const bool sixteen=argc==3 && std::strcmp(argv[2],"--sixteen")==0;
    assert(argc==1 || argc==2 || alternate || eight || sixteen);
    if (argc>1) {
        std::ofstream file(argv[1],std::ios::binary);
        assert(file);
        if (eight) acquire<8>(&file,0,0,0,4);
        else if (sixteen) acquire<16>(&file,0,0,0,65);
        else acquire(&file,0,0,0,alternate ? 4:33);
        file.close();
        assert(file);
    } else {
        acquire<8>(nullptr,0,0,0,4);
        acquire<16>(nullptr,0,0,0,65);
        acquire(nullptr);
        for (unsigned key:{3,4,66}) acquire(nullptr,0,0,0,key);
        for (unsigned f:{1,13,689,690,1378,1379,2067,2756}) acquire(nullptr,f);
        for (unsigned k=1;k<=4;++k) acquire(nullptr,0,k);
        for (unsigned issue:{1,2,3,4,5,6,7,8,9,11}) acquire(nullptr,0,0,issue);
        for (unsigned f:{2757,5512}) acquire<8>(nullptr,f);
        for (unsigned f:{5513,11024}) acquire<16>(nullptr,f);
        acquire<8>(nullptr,0,8);
        acquire<16>(nullptr,0,16);
        for (unsigned issue:{1,2,3,4,5,6,7,8,9,11}) {
            acquire<8>(nullptr,0,0,issue);
            acquire<16>(nullptr,0,0,issue);
        }
    }
    if (argc==1) std::puts("Shared comparator transport: 4, 8 and 16 analog edges with 424, 848 and 1696 ordered pages");
}
