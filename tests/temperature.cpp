#include "link_bus.hpp"
#include "../Driver/Tomic/TomicTemperature.hpp"
namespace t=topaz::temperature;
struct Board:LinkBus {
    uint32_t flag=1,before=0,reply=37,second=37,remove=0,lag=0;
    unsigned pre=0,post=0,pollsBefore=0,pollsAfter=0;
    t::Report r{};
    Board() {
        for (unsigned i=0;i<16;++i) reg(0x2058+i*256)=2;
        reg(0x2160)=1;reg(0x2260)=2;
        reg(0x24800)=reg(0x26800)=stampOff;
        r.ordinal=19;
        r.token=uint64_t(PXIeTemperatureTag)<<32|11;
    }
    void delayUS(unsigned us) {assert(us==20 || us==50);time+=us;}
    void MemoryRead32(uint8_t b,uint32_t a,uint32_t *v) {
        assert(flag && cmd==2);
        if (a==t::port) {
            if (!writes) reg(a)=pollsBefore++<pre ? t::busy:before;
            else reg(a)=pollsAfter++<post ? t::busy:pollsAfter==post+1 ? reply:second;
        }
        LinkBus::MemoryRead32(b,a,v);
        if (io==remove) flag=0;
        if (io==lag) time+=t::budgetUS;
    }
    void MemoryWrite32(uint8_t b,uint32_t a,uint32_t v) {
        assert(flag && cmd==2 && b==7 && a==0x20ff0 && v==(0x012a0000u|before) && !writes);
        assert(pollsBefore==pre+1 && t::echo(before) && !pollsAfter);
        ++writes;
    }
    bool run() {
        t::Probe<Board,Board> test{this,7,*this,&flag,r};
        const bool ok=test.run();
        assert(ok==r.clean() && writes<=1 && !startedOnce && !installed);
        assert(writes==r.writes && r.reads==io);
        for (auto x:config) assert(x==0 || x==2);
        if (ok) {
            assert(config==std::vector<unsigned>({2,0}) && !cmd && pollsBefore==r.pre);
            assert(r.reads==84+pollsBefore+pollsAfter && pollsAfter==r.post+writes);
            assert(r.elapsed==time && r.elapsed<t::budgetUS);
            uint64_t w[12]{};
            r.encode(w,77);
            assert(w[0]==PXIeStampAPI && w[1]==77 && w[2]==r.token && !(uint32_t)w[3]);
            assert(w[3]>>32==uint32_t(r.result) && w[4]==pair(r.before,r.reply));
            assert(w[5]==pair(r.last,r.celsius()) && w[6]==pair(r.pre,r.post));
            assert(w[7]==pair(io,writes) && w[8]==time && w[9]==0x100000001);
            assert(w[10]==pair(1,r.valid()) && w[11]==pair(0x544d5031,19));
        } else assert(!r.valid() && !r.celsius());
        return ok;
    }
};
int main() {
    constexpr auto tag=uint64_t(PXIeTemperatureTag)<<32;
    assert(t::next(tag|1,0) && t::next(tag|0xffffffffu,0xfffffffeu));
    assert(!t::next(tag,0xffffffffu) && !t::next(tag|1,1) && !t::next(tag|3,1) && !t::next(2,1));
    for (unsigned raw=0;raw<256;++raw) for (uint32_t echo:{0u,t::local,0x812a0000u}) {
        Board b;
        b.before=echo;
        b.reply=b.second=raw|echo;
        b.pre=1;b.post=2;
        assert(b.run() && b.writes==1 && b.r.valid()==(raw && raw<=125));
        assert(b.r.celsius()==(raw<=125 ? raw:0));
        assert(!b.run() && b.writes==1);
    }
    {Board b;b.before=0x812a0026;b.reply=b.second=0x812a0027;assert(b.run() && b.r.celsius()==39);}
    {Board b;b.before=0x812a0026;b.reply=b.second=b.before;assert(b.run() && b.r.result==t::Result::unchanged);}
    {Board b;b.before=0x812b0000;assert(b.run() && !b.writes && b.r.result==t::Result::unknownPort);}
    {Board b;b.before=0x100;assert(b.run() && !b.writes && b.r.result==t::Result::unknownPort);}
    {Board b;b.before=37;assert(b.run() && !b.r.valid() && b.r.result==t::Result::unchanged);}
    {Board b;b.before=37;b.post=1;assert(b.run() && b.r.celsius()==37);}
    {Board b;b.pre=b.post=t::polls-1;assert(b.run() && b.r.celsius()==37);}
    {Board b;b.second++;assert(b.run() && !b.r.valid() && b.r.result==t::Result::unknownData);}
    {Board b;b.reply=b.second=0x80000026;assert(b.run() && b.r.result==t::Result::unknownData);}
    {Board b;b.second=t::busy;assert(!b.run() && b.writes && !b.cmd);}
    {Board b;b.cmd=6;assert(!b.run() && !b.io && !b.writes && b.config.empty());}
    {Board b;b.flag=0;assert(!b.run() && !b.io && !b.writes && b.config.empty());}
    {Board b;b.badCfg=1;assert(!b.run() && !b.writes && !b.cmd);}
    {Board b;b.badCfg=2;assert(!b.run() && b.writes && b.cmd==2);}
    {Board b;b.reg(0x20000)=0;assert(!b.run() && !b.writes && !b.cmd);}
    {Board b;b.reg(0x20100)=0x10805;assert(!b.run() && !b.writes && !b.cmd);}
    {Board b;b.reg(0x20e00)=0x10dd;assert(!b.run() && !b.writes && !b.cmd);}
    {Board b;b.reg(0x24800)=0x401;assert(!b.run() && !b.writes && !b.cmd);}
    for (unsigned i=0;i<16;++i) {
        Board b;b.reg(0x2058+i*256)=1;assert(!b.run() && !b.writes && !b.cmd);
    }
    {Board b;b.pre=t::polls;assert(!b.run() && !b.writes && !b.cmd && b.r.pre==t::polls);}
    {Board b;b.post=t::polls;assert(!b.run() && b.writes && !b.cmd && b.r.post==t::polls);}
    for (unsigned i=1;i<=87;++i) {
        Board b;b.gone=i;assert(!b.run() && !b.cmd && b.io==i && b.writes==(i>43));
    }
    for (unsigned i=1;i<=87;++i) {
        Board b;b.remove=i;assert(!b.run() && b.io==i && b.writes==(i>43) && b.config.size()==1);
    }
    for (unsigned i:{43u,44u,45u}) {
        Board c;c.lag=i;assert(!c.run() && !c.cmd && c.io==i && c.writes==(i>43));
    }
    puts("5160 local temperature validated with 768 bytes/echo cases, 87 failed reads, 87 disconnects and all idle gates");
}
