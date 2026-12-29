#include "link_bus.hpp"
#include "../Driver/Tomic/TomicClockInput.hpp"
#include <utility>
namespace ck=topaz::clockInput;
using ck::Mode;
using ck::Outcome;
using Writes=std::vector<std::pair<uint32_t,uint32_t>>;
struct SimAlign {
    template<class PCI,class Timer>
    bool run(PCI *pci,uint8_t b,Timer &timer,uint32_t *online,ck::Alignment &r) {
        assert(online && *online && !pci->cmd && b==7 && timer.clockControl()==pci->selected);
        assert(r.initial==0x10805);
        timer.delayUS(pci->issue>=18 ? 862000:710000);
        if (pci->selected!=ck::baseline) {
            if (pci->issue==18) pci->rate=0;
            if (pci->issue==19) pci->reg(0x20e2c)+=1563;
            if (pci->issue==20) pci->reg(ck::reset)=8;
        }
        r.stage=4;r.writes=227;r.pattern=4;r.trim=254;r.verified=15;
        if (pci->issue==14) r.verified=7;
        if (pci->issue==15) r.writes=226;
        pci->reg(0x20100)=0x8e0;
        return pci->issue!=16;
    }
};
static ck::Request request(Mode mode,uint32_t hz=10000000) {
    return {uint64_t(PXIeClockInputTag|uint32_t(mode))<<32|hz};
}
struct Board:LinkBus {
    uint32_t onlineFlag=1,rate=ck::nominal,selected=ck::baseline;
    unsigned measures=0,signals=0,ack=0,slept=0,issue=0;
    Writes ops;
    uint32_t overrideAt=0,overrideCount=0,otherAt=0,otherCount=0;
    Board() {
        for (unsigned i=0;i<16;++i) reg(0x2058+i*256)=2;
        reg(0x2160)=1;reg(0x2260)=2;reg(0x24800)=reg(0x26800)=stampOff;
        reg(ck::ready)=1;
        reg(0x20e2c)=reg(0x20e30)=ck::nominal;
    }
    void MemoryRead32(uint8_t b,uint32_t at,uint32_t *v) {
        assert(onlineFlag && cmd==2);
        LinkBus::MemoryRead32(b,at,v);
        if (at==ck::reset && selected==ck::externalRef && issue==1) *v|=8;
        if (at==ck::reset && selected==ck::baseline && ack && issue==2) *v|=8;
        if (at==ck::mux && issue==3 && selected!=ck::baseline) *v=ck::baseline;
        if (at==ck::reset && issue==4 && selected!=ck::baseline) *v=0;
        if (at==ck::meter && issue==5 && selected!=ck::baseline) *v=0x80000000;
        if (at==ck::ready && issue==6 && selected!=ck::baseline) *v=0;
        if (at==ck::meter && issue==7 && signals==2 && selected!=ck::baseline) *v=ck::nominal+1000;
        if (at==ck::meter && issue==8 && !signals) *v=0;
        if (at==ck::reset && issue==9 && ack) *v=0xffffffff;
    }
    void MemoryWrite32(uint8_t b,uint32_t at,uint32_t v) {
        assert(onlineFlag && b==7 && cmd==2 && ops.size()<32);
        ops.emplace_back(at,v);
        time+=2;
        switch(at) {
        case ck::mux:
            assert(v==ck::externalRef || v==ck::externalSample || v==ck::baseline);
            reg(at)=selected=v;
            break;
        case ck::meter:
            assert(v==1);
            ++measures;
            if (selected==ck::baseline) reg(at)=ck::nominal;
            else {
                ++signals;
                reg(at)=signals==overrideAt ? overrideCount:signals==otherAt ? otherCount:rate;
            }
            break;
        case ck::reset:
            assert(v==1 || v==2 || v==4);
            if (v==1) reg(0x20100)=issue==17 ? 0x10804:0x10805;
            if (v==4) ++ack;
            reg(at)=v==1 ? 13:0;
            break;
        case ck::data:
            assert(v==ck::disable || v==0x5b0012 || v==0x100004 || v==0xf29);
            reg(at)=v;
            break;
        case ck::serial:
            assert(v==ck::pll && ops.size()>1 && ops[ops.size()-2].first==ck::data);
            break;
        default:assert(false);
        }
    }
    void delayUS(unsigned us) {
        ++slept;
        if (issue==10) onlineFlag=0;
        if (issue==11 && slept==1) time+=1400001;
        if (issue==12 && slept==1) time+=us-1;
        else time+=us;
        if (issue==13 && slept==1) reg(0x2058)=1;
    }
    ck::Report run(ck::Request q,bool clean=true) {
        ck::Report r;
        r.q=q;
        ck::Probe<Board,Board,SimAlign> probe{this,7,*this,&onlineFlag,r,{}};
        const bool passed=probe.run();
        if (passed!=clean) fprintf(stderr,"issue=%u mode=%u fault=%u at=%x last=%x stage=%u initial=%x elapsed=%llu\n",
            issue,unsigned(q.mode()),unsigned(r.fault),r.at,r.last,r.backplaneADC.stage,r.backplaneADC.initial,
            (unsigned long long)r.elapsed);
        assert(passed==clean);
        assert(r.clean()==clean);
        if (clean) assert(!cmd && r.restored && r.idleBefore && r.idleAfter &&
                          r.before==ck::nominal && r.after==r.before && r.selected==q.target() &&
                          r.back==ck::baseline && selected==ck::baseline);
        for (auto v:config) assert(v==0 || v==2);
        uint64_t words[16]{};
        r.encode(words,17);
        assert(words[0]==PXIeStampAPI && words[1]==17 && words[2]==q.token &&
               words[14]==pair(r.clean(),r.good()) && words[15]==0x434c4b31);
        return r;
    }
};

int main() {
    assert(PXIeClockControl==ck::baseline);
    auto ref=request(Mode::reference),local=request(Mode::local);
    auto sample=request(Mode::sample,2500000000u);
    for (auto q:{request(Mode(0)),request(Mode(4)),request(Mode::reference,25000000),
                 request(Mode::sample,1249999999),request(Mode::sample,2500000001u),
                 ck::Request{sample.token^1ull<<55}}) {
        Board b;
        assert(!q.valid() && b.run(q,false).fault==ck::Fault::request && b.ops.empty() && !b.cfg);
    }
    {
        Board b;
        assert(b.run(local).good() && b.ops.size()==4 && b.measures==4 && !b.ack);
        for (auto w:b.ops) assert(w.first==ck::meter && w.second==1);
    }
    for (auto q:{ref,sample,request(Mode::sample,1250000000),request(Mode::sample,1875000000)}) {
        for (int delta:{-1563,-1562,0,1562,1563}) {
            Board b;
            b.rate=q.expected()+delta;
            b.reg(0x20e2c)=b.reg(0x20e30)=b.rate;
            auto r=b.run(q);
            assert(b.measures==5 && b.signals==2 && r.first==b.rate && r.second==r.first);
            assert(r.good()==(delta>=-1562 && delta<=1562));
            assert(r.result==(r.good() ? Outcome::verified:Outcome::wrongRate));
            std::vector<uint32_t> pll;
            for (auto w:b.ops) if (w.first==ck::data) pll.push_back(w.second);
            if (q.mode()==Mode::sample)
                assert((pll==std::vector<uint32_t>{0x5b007a,0x5b0012,0x100004,0xf29}));
            else assert(pll.empty());
            assert(!b.cmd && r.elapsed>=ck::waitUS);
        }
    }
    for (int d:{-1,0,1562,1563}) {
        Board b;
        b.reg(0x20e2c)=ck::nominal+d;
        auto r=b.run(sample);
        assert(r.good()==(d>=0 && d<=1562));
    }
    for (unsigned i=0;i<=17;++i) {
        Board b;
        b.issue=i;
        if (!i) b.rate=0;
        if (i==7) b.rate=ck::nominal-1000;
        const auto r=b.run(i==1 || i==3 || i==4 || i==9 || i==10 || i==11 || i==12 ?
                           ref:sample, i==0 || i==1 || i==4 || i==7);
        assert(!r.good());
        if (b.onlineFlag) assert(b.cmd==0);
        if (i==0) assert(r.result==Outcome::noSignal);
        if (i==1) assert(r.result==Outcome::noLock);
        if (i==2) assert(r.fault==ck::Fault::restore);
        if (i==3) assert(r.fault==ck::Fault::readback);
        if (i==4) assert(r.result==Outcome::resetTimeout);
        if (i==5) assert(r.fault==ck::Fault::countTimeout);
        if (i==6) assert(r.fault==ck::Fault::serialBusy);
        if (i==7) assert(r.result==Outcome::unstable);
        if (i==8) assert(r.fault==ck::Fault::baselineClock && b.ops.size()==1);
        if (i==9 || i==10) assert(r.fault==ck::Fault::offline);
        if (i==11 || i==12) assert(r.fault==ck::Fault::timeout && b.selected==ck::baseline);
        if (i==13) assert(r.fault==ck::Fault::busy);
        if (i>=14) assert(r.fault==ck::Fault::adc && !r.good());
    }
    {
        Board b;b.cmd=6;
        assert(b.run(sample,false).fault==ck::Fault::pci && !b.cfg && b.ops.empty());
    }
    {
        Board b;b.reg(0x2058)=1;
        assert(b.run(ref,false).fault==ck::Fault::busy && !b.cmd && b.ops.empty());
    }
    {
        Board b;b.badCfg=2;
        assert(b.run(ref,false).fault==ck::Fault::pci);
    }
    for (auto q:{ref,sample,request(Mode::sample,1250000000)}) {
        for (unsigned issue=0;issue<=7;++issue) {
            Board b;
            b.rate=q.expected();
            b.reg(0x20e2c)=b.reg(0x20e30)=b.rate;
            if (issue==1) b.rate=0;
            if (issue==2) b.rate+=17;
            ck::Report r;
            r.q=q;
            ck::Probe<Board,Board,SimAlign> trial{&b,7,b,&b.onlineFlag,r,{}};
            int calls=0;
            const bool ok=trial.acquire([&](uint32_t selected) {
                assert(!b.cmd && selected==q.target() && b.selected==selected);
                ++calls;
                b.time+=issue==3 ? ck::captureLimitUS:4000111u;
                if (issue==4) b.rate+=17;
                if (issue==5) b.reg(ck::reset)=8;
                if (issue==6) b.reg(0x2058)=1;
                return issue!=7;
            });
            assert(ok==(!issue) && ok==r.captured());
            assert(calls==(issue==1 || issue==2 ? 0:1));
            assert(!b.cmd && r.restored && r.elapsed<ck::limitUS);
            if (issue!=6) assert(b.selected==ck::baseline);
            if (issue<3) assert(r.idleAfter && r.backplaneADC.ok());
            else assert(!r.idleAfter && !r.backplaneADC.stage && !r.clean());
            assert(r.externalADC.ok()==(calls==1));
            if (!issue) assert(r.captureUS==4000111u && r.endFirst==r.first && r.endSecond==r.second);
        }
    }
    unsigned dropped=0,spread=0,boundary=0;
    for (auto q:{ref,sample,request(Mode::sample,1250000000),request(Mode::sample,1841110000)}) {
        for (unsigned issue=18;issue<=20;++issue) {
            if (issue==19 && q.mode()!=Mode::sample) continue;
            Board b;b.issue=issue;b.rate=q.expected();
            b.reg(0x20e2c)=b.reg(0x20e30)=b.rate;
            ck::Report r;r.q=q;
            ck::Probe<Board,Board,SimAlign> trial{&b,7,b,&b.onlineFlag,r,{}};
            int arms=0;
            // A source returning after the arm would previously pass both checks.
            assert(!trial.acquire([&](uint32_t) {
                ++arms;b.rate=q.expected();b.time+=1000;return true;
            }));
            assert(!arms && !r.entered && !r.captured() && !b.cmd && r.restored &&
                   b.selected==ck::baseline && r.externalADC.ok());
            if (issue==20) {
                assert(r.fault==ck::Fault::readback && !r.clean());
                continue;
            }
            assert(r.result==Outcome::armDrift && r.clean() && !r.good() && r.backplaneADC.ok());
            assert(b.signals==4 && r.writes==(q.mode()==Mode::sample ? 25u:20u));
            uint64_t words[16]={};
            r.encode(words,17);
            assert(words[3]==(7ull<<32) && words[14]==1 && words[15]==0x434c4b31);
            auto changed=r;
            changed.armFirst=changed.first;changed.armSecond=changed.second;
            changed.armLow=changed.low;changed.armHigh=changed.high;
            assert(!changed.clean());
            changed=r;--changed.writes;assert(!changed.clean());
            changed=r;changed.externalADC.verified=7;assert(!changed.clean());
            ++dropped;
        }
        for (unsigned a=1;a<=6;++a) for (unsigned b=a+1;b<=6;++b)
        for (unsigned step:{8u,9u}) {
            Board board;
            board.rate=q.expected();
            board.reg(0x20e2c)=board.reg(0x20e30)=board.rate;
            board.overrideAt=a;board.overrideCount=q.expected()-8;
            board.otherAt=b;board.otherCount=q.expected()+step;
            ck::Report r;r.q=q;
            ck::Probe<Board,Board,SimAlign> trial{&board,7,board,&board.onlineFlag,r,{}};
            int arms=0;
            bool pass=trial.acquire([&](uint32_t) {
                ++arms;assert(board.signals==4);board.time+=5000;return true;
            });
            assert(!board.cmd && board.selected==ck::baseline);
            if (step==8) {
                assert(pass && arms==1 && r.captured() && r.clean() && board.signals==6);
                assert(r.writes==(q.mode()==Mode::sample ? 27u:22u));
                ++boundary;
            } else {
                assert(!pass && !r.captured() && arms==int(b>=5));
                if (b<5) assert(r.clean() && r.backplaneADC.ok());
                if (b>=3 && b<5) assert(r.result==Outcome::armDrift);
                if (b>=5) assert(r.fault==ck::Fault::readback && !r.completed);
                ++spread;
            }
        }
    }
    printf("Clock guard: %u losses before arm, %u out-of-span pairs and %u boundary pairs passed\n",
           dropped,spread,boundary);
    puts("Clock inputs: counter, PLL limits, idle-only switching, loss and recovery OK");
}
