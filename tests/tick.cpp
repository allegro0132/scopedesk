#include "cross_event_bus.hpp"
#include "../Driver/Tomic/TomicTick.hpp"
#include <cstdio>
#include <cstring>
#include <memory>

namespace tick=topaz::tick;
namespace link=topaz::dma::link;
static bool emitTrace=false;
struct ClockBus final:CrossBus<false> {
    unsigned observedRoutes=0,streams=2,starts=0,stops=0,routes=0,idles=0,issue=0,selects=0;
    bool running=false;
    uint32_t expected=0;
    ClockBus() {
        board.incoming[0]=board.incoming[1]=UINT64_MAX;
    }
    void delayUS(unsigned n) {
        if (cmd==2 && n==PXIeTickPollUS) {
            time+=issue==9 && running ? 30000u : issue==10 && running ? n-1:n;
            return;
        }
        CrossBus::delayUS(n);
    }
    void ConfigurationWrite16(unsigned addr,uint16_t value) {
        if (emitTrace) std::printf("C %u %u\n",addr,unsigned(value));
        if (value==6) {
            assert(streams==2 && !running && stops==1 && starts==1 && idles==3);
            assert(board.received==2 && board.latched && confirmations==2);
        }
        CrossBus::ConfigurationWrite16(addr,value);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (a==tick::firstPFI || a==tick::secondPFI) {
            assert(cmd==2 && b==7 && !running);
            if (a==tick::firstPFI) ++idles;
            *v=issue==idles && issue>=1 && issue<=4 ? 0x130u:0u;
            return;
        }
        CrossBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==0x2109c && board.armed && board.received<2) {
            *v=issue==6 ? 64u : uint32_t(time-board.epoch)*10000u;
            *v&=~63u;
        }
        if (a==0x210a4 && board.armed && issue==7 && !starts) *v=1;
        if (a==0x201a0 && board.arm && issue==8 && running) *v=32;
        if (a==0x201f8 && board.armed && issue==11) *v|=0x100;
        if (selects==2 && routes==1 && !starts) {
            if (a==trig::rx) {
                ++observedRoutes;
                *v=issue==5 ? 0x10108:3;
                if (issue==17) *v=2;
                if (issue==18) *v=expected;
                if (issue==19) *v=0x3c077;
                if (issue==20 && observedRoutes==2) *v=2;
            }
            if (a==trig::mux) *v=(issue==21 && observedRoutes==2) ? trig::activeMux:0;
            if (a==trig::tx && issue==22 && observedRoutes==1) *v=1;
        }
        if (a==trig::rx && starts && selects==4 && issue==12) *v=0x10130;
    }
    void MemoryWrite64(unsigned b,unsigned a,uint64_t v) {
        if (emitTrace) std::printf("Q %u %llu\n",a,static_cast<unsigned long long>(v));
        CrossBus::MemoryWrite64(b,a,v);
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (emitTrace) std::printf("W %u %u\n",a,v);
        assert(a!=tick::firstPFI && a!=tick::secondPFI && a!=trig::tx && a!=0x24800);
        if (a==tick::commandPort) {
            assert(b==7 && cmd==2 && board.arm && !grants && !installed);
            if (v==2) {
                assert(!starts && !stops && !running && idles==2 && routes==1 && selects==2 && observedRoutes==2);
                assert(board.armed==1 && board.latches>=4 && !board.received);
                running=true;
                ++starts;
                if (streams) board.incoming[0]=time+750;
                if (streams==2) board.incoming[1]=time+3750;
            } else {
                assert(v==1 && starts==1 && !stops && running);
                ++stops;
                running=false;
            }
            return;
        }
        if (a==trig::mux) {
            assert(cmd==2 && !running && !board.arm);
            if (v==15 && !selects) selects=1;
            else if (v==trig::activeMux) {assert(selects==1 && routes==1); selects=2;}
            else if (v==15 && selects==2) selects=3;
            else {assert(!v && selects>=1); selects=4;}
            board.muxWrites=selects;
            return;
        }
        if (a==trig::rx && v==expected) {
            assert(!board.arm && !routes && board.select==4 && selects==1);
            ++routes;return;
        }
        if (a==trig::rx && v==0x10000 && routes) {
            assert(!running && !board.arm && selects==2);
            ++routes;
            return;
        }
        CrossBus::MemoryWrite32(b,a,v);
        if (a==0x26810 && !fault && !scenario) {
            assert(stops==1 && v==88 && !running && idles==3);
            constexpr uint64_t fields[]={10000,610000,610000,770001,800000,1078750,1078750,448751};
            constexpr unsigned tags[]={2,3,7,4};
            for (unsigned i=0;i<8;++i) {
                uint64_t value=fields[i];
                if (issue==13 && i==7) value=280000;
                if (issue==14 && i==4) value=660000;
                if (issue==15 && i==2) value++;
                if (issue==16 && (i==5 || i==6)) value+=1500000;
                pxie::putLE64(data[0]+i*8,(uint64_t(tags[i%4])<<61)|value);
            }
        }
    }
};

static bool tone=false;
static unsigned n=0,boardOps=0,engineOps=0;
static void test(unsigned edges,unsigned issue=0,unsigned fault=0,unsigned scenario=0,FILE *fp=nullptr,unsigned lost=0,unsigned linkLost=0) {
    ++n;
    auto bus=std::make_unique<ClockBus>();
    auto &d=*bus;
    d.board.gone=lost; d.gone=linkLost;
    d.issue=issue; d.streams=edges; d.fault=fault; d.scenario=scenario;
    const unsigned op=tone?PXIeToneStart:PXIeTickStart;
    const unsigned other=tone?PXIeTickStart:PXIeToneStart;
    d.expected=tone?0x10133u:0x10130u;
    tick::Report e(tone?tick::Receiver::tone:tick::Receiver::frequency);
    tick::Trial<ClockBus,ClockBus> f(&d,7,d,&d.board.available,e);
    uint64_t v[64]{},saved[16]{};
    static_assert(uint32_t(link::Fault::prerequisite)==28 && uint32_t(link::Phase::configure)==13 &&
                  (link::restored|link::intact)==192 && sizeof(f)<8192);
    assert(!e.page(PXIeTickQuery,456,v) && tick::permits(nullptr,op));
    assert(!tick::permits(nullptr,PXIeTickQuery));
    f.run(true,d);
    const auto &r=e.control;
    const auto before=d.io+d.writes+d.board.io+d.board.writes;
    f.run(true,d);
    assert(before==d.io+d.writes+d.board.io+d.board.writes && d.starts<=1 && d.stops<=d.starts);
    assert((!d.running && d.starts==d.stops) || (lost && e.outcome==tick::Outcome::fault));
    assert(!d.cmd && d.board.armed<=1 && !d.board.pulses && !d.board.txWrites);
    assert(!tick::permits(&e,op) && !tick::permits(&e,other) && !tick::permits(&e,PXIeFullBegin) &&
           !tick::permits(&e,PXIeTrimStart) && !tick::permits(&e,PXIeInputBegin) && !tick::permits(&e,PXIeManualBegin) &&
           !tick::permits(&e,PXIeRingDuoEight) && !tick::permits(&e,PXIeCalibrationFirst+PXIeCalibrationPages) &&
           tick::permits(&e,PXIeTopazQuery));
    assert(d.grants<=1 && (!d.startedOnce || d.stoppedOnce || f.bus.flags&link::retained));
    if (issue || fault || scenario || lost || linkLost) {
        if (issue==5 || issue>=17) {
            assert(!d.starts && !d.grants && !d.board.armed);
            assert(e.routeChecks==(issue>=20?1:0));
        }
        if (e.outcome!=tick::Outcome::fault) std::fprintf(stderr,"unhandled failure %u %u %u\n",issue,fault,scenario);
        assert(e.outcome==tick::Outcome::fault && !e.page(PXIeTickQuery,456,v));
        assert(!tick::permits(&e,PXIeTickQuery) && !tick::permits(&e,PXIeTopazRecheck));
        return;
    }
    if (e.outcome==tick::Outcome::fault) {
        std::fprintf(stderr,"edges=%u stage=%u flags=%x seen=%x r=%u off=%x status=%x t=%u,%u "
            "polls=%u clk=%u checks=%u active=%x final=%x dma=%u phase=%u flags=%x got=%u full=%u\n",
            edges,e.stage,r.flags,r.seen,unsigned(r.error),r.errorAt,r.status,e.startedUS,e.stoppedUS,
            r.polls,e.sampled,e.checks,e.active.input,e.after.input,unsigned(f.bus.fault),
            unsigned(f.bus.failedAt),f.flags,f.observed,e.restored());
    }
    assert(e.outcome==(edges==2?tick::Outcome::received:tick::Outcome::expired));
    assert(tick::permits(&e,PXIeTickQuery) && tick::permits(&e,PXIeCalibrationFirst) &&
           tick::permits(&e,PXIeTopazRecheck) && tick::permits(&e,PXIeCalibrationQuery));
    for (unsigned k=PXIeTickDMA;k<=PXIeTickEvents;++k) assert(tick::permits(&e,k)==(edges==2));
    if (edges==2) assert(e.timing.bus.fault==link::Fault::none &&
        uint32_t(e.timing.bus.failedAt)==0 && e.timing.bus.flags==0xeff);
    assert(!e.page(op,0,v) && !e.page(op,456,nullptr));
    assert(!e.page(PXIeTickStart-1,456,v) && !e.page(PXIeToneStart+1,456,v) && !e.page(other,456,v));
    assert(e.page(op,456,v) && e.page(PXIeTickQuery,456,saved));
    assert((v[0]>>32)==(tone?(edges==2?0x5160b430u:0x5160b431u):(edges==2?0x5160f105u:0x5160f106u)));
    assert(v[15]==((1ull<<32)|(tone ? 0x33020004u:0x24020004u)));
    assert(!std::memcmp(v,saved,sizeof saved) && d.stops==1 && d.routes==2);
    for (unsigned i=1;i<=3;++i) assert(e.page(PXIeTickQuery+i,456,v+16*i)==(edges==2));
    assert(e.delta()==(edges==2?468750u:0u));
    assert(r.records==edges && d.grants==(edges==2));
    if (edges==2) {
        boardOps=d.board.io;
        engineOps=d.io;
    }
    if (fp) assert(std::fwrite(v,sizeof v,1,fp)==1);
}

int main(int argc,char **argv) {
    assert(argc==1 || argc==2);
    if (argc==2 && !std::strcmp(argv[1],"--receiver-trace")) {
        emitTrace=true;
        for (unsigned route=0;route<=1;++route) {
            tone=route;
            for (unsigned edges=0;edges<=2;++edges) {
                std::printf("T %u %u\n",tone?51u:36u,edges);
                test(edges);
            }
        }
        return 0;
    }
    FILE *out=argc==2?std::fopen(argv[1],"wbx"):nullptr;
    assert(argc==1 || out);
    for (unsigned route=0;route<=1;++route) {
        tone=route;
        for (unsigned i=0;i<=2;++i) test(i,0,0,0,out);
        for (unsigned k=1;k<=22;++k) test(2,k);
        for (unsigned i=1;i<=5;++i) test(2,0,0,i);
        for (unsigned i=1;i<=17;++i) if (i!=8 && i!=14 && i!=15 && i!=17) test(2,0,i);
        for (unsigned i=1;i<=boardOps;++i) test(2,0,0,0,nullptr,i);
        for (unsigned i=1;i<=engineOps;++i) test(2,0,0,0,nullptr,0,i);
    }
    if (out) assert(!std::fclose(out));
    for (unsigned bad: {0u, 1u, 13u, 48u, 69u, ~0u}) {
        auto bus=std::make_unique<ClockBus>();
        auto &d=*bus;
        tick::Report invalid{tick::Receiver(bad)};
        tick::Trial<ClockBus,ClockBus> x(&d,7,d,&d.board.available,invalid);
        x.run(true,d);
        assert(!d.io && !d.writes && !d.board.io && !d.board.writes &&
               !d.board.armed && !invalid.control.attempted);
    }
    std::printf("Internal tick: %u cases on two receivers, 6 invalid routes, three quiet latches, bounded source, zero front-panel writes\n",n);
}
