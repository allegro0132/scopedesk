#include "link_bus.hpp"
#include "../Driver/Tomic/TomicPanelOutput.hpp"
namespace sig=topaz::panelOutput;
using sig::Pin;
static constexpr uint64_t request(unsigned s,unsigned n=1) {return uint64_t(PXIePanelOutputTag|s)<<32|n;}
struct PanelBoard:LinkBus {
    uint32_t flag=1;
    PXIeRingControl c{};
    sig::Report r{};
    bool echo=true,heart=true,late=false;
    unsigned turn=0,stop=0,remove=0,mutate=0,missing=0;
    std::vector<std::pair<unsigned,unsigned>> seen;
    PanelBoard(unsigned source) {
        for (unsigned i=0;i<16;++i) reg(0x2058+i*256)=2;
        reg(0x2160)=1;reg(0x2260)=2;
        reg(0x24800)=reg(0x26800)=stampOff;reg(0x201f8)=0xc03;
        r.ordinal=3;r.token=request(source);
        PXIePFI1Heartbeat(&c);
    }
    void delayUS(unsigned us) {
        if (us==50) {time+=us;return;}
        assert(us==20000 && c.released==1);
        ++turn;
        time+=late ? 520000:us;
        if (turn==stop) PXIeRingStop(&c);
        if (heart && turn%4==0) PXIePFI1Heartbeat(&c);
        if (turn==1) {
            if (mutate==1) reg(0x201f8)=0xc02;
            if (mutate==2) reg(0x20a10)=1;
            if (mutate==3) reg(0x20a30)=0x110;
            if (mutate==4) reg(Pin::pin)^=0x130;
            if (mutate==5) reg(0x20e00)^=4;
            if (mutate==6) c.cancel=1;
            if (mutate==7) c.stop=9;
            if (mutate==8) c.released=0;
        }
    }
    void MemoryRead32(uint8_t b,uint32_t a,uint32_t *v) {
        assert(flag && cmd==2);
        LinkBus::MemoryRead32(b,a,v);
        if (!echo && a==Pin::pin && *v==0x130) *v=0;
        if (io==remove) flag=0;
    }
    void MemoryWrite32(uint8_t b,uint32_t a,uint32_t v) {
        assert(flag && cmd==2 && b==7);
        seen.emplace_back(a,v);
        ++writes;
        assert(r.square() ? a==0x20a34 || a==0x20e20:a==0x20e00);
        if (writes!=missing) reg(a)=v;
    }
    bool run() {
        sig::Probe<PanelBoard,PanelBoard> q{this,7,*this,&flag,r,&c};
        const bool ok=q.run();
        assert(!installed && !startedOnce && writes<=5 && r.writes==writes);
        for (auto x:config) assert(x==0 || x==2);
        if (flag) assert(cmd==0);
        if (ok) {
            assert(r.clean() && !c.released && r.reads==io && r.polls==turn && r.polls<=200);
            assert(!reg(0x20a30) && !reg(Pin::pin) && reg(0x20e00)==0x10df);
            std::vector<std::pair<unsigned,unsigned>> expected;
            if (r.armed) {
                if (r.square()) expected={{0x20a34,0x130},{0x20e20,2},{0x20e20,1},{0x20a34,0x30},{0x20a34,0}};
                else expected={{0x20e00,0x10db},{0x20e00,0x10df}};
            }
            assert(seen==expected);
            uint64_t result[PXIePanelWords]{};
            r.encode(result,472);
            assert(result[0]==PXIeStampAPI && result[1]==472 && result[2]==r.token);
            assert(result[3]==pair(0,uint32_t(r.end)) && result[4]==pair(3,turn));
            assert(result[5]==pair(io,writes) && result[6]==pair(r.armed,1) && result[7]==pair(1,1));
            assert(result[8]==r.elapsed && result[9]==pair(r.clock,r.echo) &&
                   result[10]==pair(1,1) && result[11]==0x4f555432u);
            assert(result[12]==r.began && result[13]==r.active && result[14]==r.off);
            if (r.armed) {
                assert(r.began && r.active>=r.began && r.off>=r.active && r.off-r.began==r.elapsed+30 &&
                       r.active-r.began==(r.square()?30u:15u));
                auto stale=r;stale.active=r.began-1;assert(!stale.clean());
                stale=r;stale.off=r.began-1;assert(!stale.clean());
                stale=r;stale.active=r.off+1;assert(!stale.clean());
                stale=r;stale.off=r.began+4500000;assert(!stale.clean());
            } else assert(!r.began && !r.active && !r.off);
        }
        return ok;
    }
};

int main() {
    for (unsigned i=0;i<256;++i) {
        assert(sig::next(request(i),0)==(i==1 || i==2));
        assert(!sig::next(request(i),1) && !sig::next(request(i,0),0xffffffffu));
        assert(!sig::next(request(i)^1ull<<58,0));
    }
    unsigned count=0;
    for (unsigned source:{1u,2u}) {
        auto a=std::make_unique<PanelBoard>(source);
        assert(a->run() && a->r.end==sig::End::finished && a->turn==200);
        const unsigned reads=a->io;
        auto fresh=[&] {a=std::make_unique<PanelBoard>(source);};
        fresh();a->heart=false;assert(a->run() && a->r.end==sig::End::heartbeat && a->turn==25);
        fresh();a->late=true;assert(a->run() && a->r.end==sig::End::heartbeat && a->turn==1);
        fresh();a->echo=false;assert(a->run() && !a->r.echo);
        fresh();a->c.stop=1;assert(a->run() && !a->writes && !a->r.armed);
        fresh();a->c.copied=0;assert(!a->run() && !a->writes);
        fresh();a->reg(0x201f8)=0xc01;assert(!a->run() && !a->writes);
        fresh();a->reg(0x20a34)=0x130;assert(!a->run() && !a->writes);
        fresh();a->reg(0x20e00)=0x10db;assert(!a->run() && !a->writes);
        fresh();a->reg(0x2158)=1;assert(!a->run() && !a->writes);
        if (source==2) for (unsigned i:{1u,2u}) {
            fresh();a->missing=i;assert(!a->run() && a->writes==2);
        }
        for (unsigned i=1;i<=8;++i) {
            fresh();a->mutate=i;assert(!a->run() && !a->c.released);
            assert(a->seen.back().first==(source==1 ? Pin::pin:0x20e00));
        }
        for (unsigned i=1;i<=200;++i) {
            fresh();a->stop=i;assert(a->run() && a->turn==i && a->r.end==sig::End::stop);
        }
        for (unsigned i=1;i<=reads;++i) {
            fresh();a->gone=i;assert(!a->run());
            if (a->writes) assert(!a->reg(Pin::pin) && a->reg(0x20e00)==0x10df);
            fresh();a->remove=i;assert(!a->run());
            count+=2;
        }
    }
    printf("Panel output: 400 STOP positions, duration, heartbeat, readback and %u read/disconnect failures passed\n",count);
}
