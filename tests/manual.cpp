#include "manual_bus.hpp"
#include <cstdio>
#include <memory>
#include "band_fixture.hpp"

static unsigned runs=0,ops=0,engine=0;
static void trial(unsigned issue=0,unsigned engineFault=0,unsigned scenario=0,unsigned lost=0,unsigned linkLost=0,
                  unsigned mv=10000,unsigned band=20,int first=0,int second=0,unsigned ac=0) {
    auto cal=withBands(tableFixture());
    auto sweep=frontCheck(cal,mv,band);
    auto d=std::make_unique<ManualBus>(mv,band);
    ++runs;
    d->issue=issue; d->fault=engineFault; d->scenario=scenario;
    d->board.gone=lost; d->gone=linkLost;
    const auto preset=sweep.profile.key();
    const auto key=pxieTomicCoupledKey(preset,first,second,ac);
    PXIeTomicPosition decoded{};
    assert(key && manual::matches(key,preset,true,false) && manual::matches(key,preset,false,true));
    assert(!manual::matches(key,preset,false,false) && !manual::matches(key,preset,true,true));
    assert(!manual::matches(key,preset^0x4000,true,false));
    assert(pxieTomicPosition(key,PXIeStampAPI,&decoded) && decoded.preset==preset &&
        decoded.first==first && decoded.second==second && decoded.acMask==ac);
    assert(pxieTomicPosition(key,PXIePositionAPI-1,&decoded)==(!ac && mv>=1000 && mv<=10000 && first==0 && second==0));
    assert(pxieTomicPosition(key,PXIeTomicSmallAPI-1,&decoded)==(!ac && mv>=1000 && mv<=10000));
    assert(!pxieTomicPosition(key|(1ull<<32),PXIeStampAPI,&decoded));
    manual::Report r{};
    manual::Transfer op(d.get(),7,*d,&d->board.available,r);
    op.run(&cal,&sweep,key,*d);
    const auto &e=r.edge;
    const auto &c=e.control;
    const auto &p=r.timing;
    uint64_t v[manual::words]{};
    const auto io=d->io+d->writes+d->board.io+d->board.writes+d->serial.sent;
    op.run(&cal,&sweep,key,*d);
    assert(io==d->io+d->writes+d->board.io+d->board.writes+d->serial.sent);
    assert(!d->cmd && d->board.armed<=1 && d->board.pulses<=2 && !d->board.txWrites && d->masters<=1);
    if (issue>=15) assert(!d->masters && !d->board.armed && !d->board.pulses && r.routeChecks<2);
    if (issue || engineFault || scenario || lost || linkLost) {
        if (r.ok()) std::fprintf(stderr,"unexpected pass %u %u %u %u %u\n",issue,engineFault,scenario,lost,linkLost);
        assert(!r.ok() && !r.encode(v,456));
        return;
    }
    if (!r.ok()) std::fprintf(stderr,"stage %u error %u flag %x state %u, samples %u outputs %u, link %u %u observed %u serial %u %u delay %u active %x final %x, timer %u\n",
        e.stage,unsigned(c.error),c.flags,c.state,r.sampled,r.outputs,unsigned(p.bus.fault),unsigned(p.bus.failedAt),unsigned(p.observed),e.commands,e.serialWrites,e.waitUS,e.active.input,e.after.input,r.doneUS);
    if (!r.ok()) {
        cross::Index loc{};
        std::fprintf(stderr,"check %d control %d routed %d pulse %u, init %u, before %u, held %llu master %llu, arm %u, elapsed %u total %u, seen %x after %u, times %llu, %llu, %llu, %llu\n",
            r.accounting(),c.pairedReference(),cross::routed(p,&loc),c.emitted,unsigned(c.initialRaw),c.before,
            (unsigned long long)(p.hostEndUS-p.hostBeginUS),(unsigned long long)p.bus.masterUS,r.serialAtArm,c.elapsed,c.polls,c.seen,c.finalState,
            (unsigned long long)r.quiet[0].raw/64,(unsigned long long)r.quiet[1].raw/64,(unsigned long long)r.quiet[2].raw/64,(unsigned long long)r.quiet[3].raw/64);
    }
    assert(r.ok() && r.encode(v,456) && !r.encode(nullptr,456) && !r.encode(v,0));
    assert(!d->serial.cap[0] && !d->serial.cap[1] && d->serial.codes[0]==32768 &&
           d->serial.codes[1]==32768 && d->serial.source==0x80 && d->serial.selectors==4 &&
           d->masters==1 && d->board.armed==1 && d->grants==1);
    assert(uint32_t(v[2])==key);
    for(unsigned i=0;i<2;++i) {
        double position=(i?second:first)*double(mv)/32000.0;
        const auto p=pxieTomicFront(cal.image,sizeof cal.image,i,1000000,0,band==300?0:band,mv,position,1,0);
        assert(p.status==PXIeTomicOK && d->held[i]==p.offsetDAC && ((v[2]>>(32+16*i))&65535)==p.offsetDAC);
        assert(sweep.profile.bias[i][analog::down]<=p.offsetDAC && p.offsetDAC<=sweep.profile.bias[i][analog::up]);
    }
    d->serial.checkHighZ(ac);
    assert((v[5]>>48)==pxieTomicLatchProof(ac));
    r.latchProof^=1;
    assert(!r.ok());
    r.latchProof^=1;
    assert(e.profile.acMask==ac && sweep.profile.acMask==0);
    if (ac) {
        r.positionKey^=1u<<24;
        assert(!r.accounting() && !r.ok());
    }
    ops=d->board.io;
    engine=d->io;
}
static void rearm(unsigned completed,unsigned error=0) {
    auto cal=withBands(tableFixture());
    auto sweep=frontCheck(cal,10000,20);
    auto d=std::make_unique<ManualBus>(10000,20);
    d->repeat(completed);
    uint64_t key=pxieTomicPositionKey(sweep.profile.key(),-2,3);
    manual::Prior p{completed,0x3c076,865000+2000000ull*(completed-1)};
    const uint64_t next=uint64_t(completed)<<32;
    assert(p.valid() && p.accepts(next|key) && !p.accepts(key) &&
           !p.accepts((next+(1ull<<32))|key) && !p.accepts(next|PXIeReturnA));
    switch (error) {
        case 1: d->oldBytes=16; break;
        case 2: d->oldBytes=80; break;
        case 3: d->oldReceiver=2; break;
        case 4: d->oldReceiver^=1; break;
        case 5: d->oldRecords=1; break;
        case 6: p.reference=d->epochOffset+10000; break;
        case 7: p.reference=d->epochOffset+10000-PXIeCrossPostTicks+1; break;
        case 8: p.receiver^=1; break;
        case 9: p.reference=0; break;
        case 10: p.reference=1ull<<61; break;
        case 11: p.completed=4; break;
        case 12: key=PXIeReturnB; break;
        case 13: key|=1ull<<32; break;
        case 14: d->reg(0x24800)=0x403; break;
        case 15: d->oldBytes=d->oldRecords=0; break;
        case 16: p.reference=d->epochOffset+10000-PXIeCrossPostTicks; break;
    }
    manual::Report r{};
    manual::Transfer op(d.get(),7,*d,&d->board.available,r);
    op.run(&cal,&sweep,key,*d,p);
    uint64_t v[manual::words]{};
    assert(!d->cmd && !d->board.txWrites && d->masters<=1);
    if (error && error<15) {
        if (r.ok()) std::fprintf(stderr,"unexpected warm pass %u\n",error);
        assert(!r.ok() && !r.encode(v,456));
        if (error!=6 && error!=7) assert(!d->masters && !d->board.armed);
        return;
    }
    if (!r.ok()) std::fprintf(stderr,"warm %u error %u stage %u rx %x->%x raw %llu records %llu clock %x link %u/%u at %x seen %x count %llu flag %x\n",
        error,unsigned(r.edge.control.error),r.edge.stage,r.edge.before.input,r.edge.after.input,
        (unsigned long long)r.edge.control.initialRaw,(unsigned long long)r.edge.control.initialRecords,
        r.edge.clockAfter,unsigned(r.timing.bus.fault),unsigned(r.timing.bus.failedAt),r.timing.bus.errorAt,
        r.edge.control.seen,(unsigned long long)r.timing.preArmCount,r.edge.control.flags);
    assert(r.ok() && r.encode(v,456) && (v[10]>>32)==(12|(completed<<8)));
    assert(v[56]==p.reference && v[57]==manual::pair(p.receiver,d->oldRecords) && !v[58]);
    assert(!cross::routed(r.timing) && !r.timing.recordReady() && r.timing.preArmCount==d->oldBytes);
    assert(d->board.armed==1 && d->board.pulses==2 && d->masters==1);
    assert(r.timing.eventValue(3,true)==d->epochOffset+865000);
    r.timing.repeatedAnalog=true;
    assert(!r.ok());
}
static void termination(unsigned term,unsigned ac,unsigned badRead,unsigned bits) {
    static_assert(!topaz::record::inputMatches(UINT32_MAX,4));
    auto cal=terminatedBands(withBands(tableFixture()));
    const auto s=frontCheck(cal,1000,20);
    const auto key=pxieTomicCoupledKey(s.profile.key(),0,0,ac)|(term<<26);
    auto d=std::make_unique<ManualBus>(1000,20);
    d->serial.loadMask=term;
    d->xorBits=bits;
    d->badRead=badRead;
    manual::Report r{};
    manual::Transfer op(d.get(),7,*d,&d->board.available,r);
    op.run(&cal,&s,key,*d);
    uint64_t words[manual::words]{};
    assert(!d->cmd && d->board.armed==1 && !d->board.txWrites && d->masters<=1);
    if (badRead) {
        assert(!r.ok() && !r.encode(words,456) && d->statusReads>=badRead);
        if (badRead<=6) assert(!d->masters);
        if (badRead<=4) assert(d->board.pulses==(badRead-1)/2);
        if (badRead==8) assert(!r.edge.returned && !r.restored());
        return;
    }
    constexpr unsigned expected[]={0xc03,0xc02,0xc01,0xc00};
    assert(d->statusReads==8 && d->masters==1 && r.ok() && r.encode(words,456));
    assert(r.latchedStatus==expected[term] && words[6]>>32==expected[term] &&
           uint32_t(words[63])==expected[term] && words[9]>>40==0xc03 && r.restored());
    r.releasedStatus^=term;
    assert(!r.ok() && !r.encode(words,456));
}
int main() {
    for (unsigned term:{1u,2u,3u}) for (unsigned ac=0;ac<=3;++ac) {
        termination(term,ac,0,0);
        for (unsigned i=1;i<=8;++i)
            for (unsigned bit:{1u,2u,3u,0x100u,0x400u,0x800u,0x80000000u})
                termination(term,ac,i,bit);
    }
    std::puts("50 ohm: twelve combinations, eight status gates, 672 injected faults");

    for (unsigned n=1;n<=3;++n) for (unsigned error=0;error<=16;++error) rearm(n,error);
    for (unsigned mhz:{20u,175u,300u}) for (unsigned span:{50u,100u,200u,500u,1000u,2000u,5000u,10000u,20000u,50000u})
        for(int i=-4;i<=4;++i) for(int j=-4;j<=4;++j)
            for(unsigned mask=0;mask<4;++mask) trial(0,0,0,0,0,span,mhz,i,j,mask);
    for (int i:{INT32_MIN,-5,5,INT32_MAX})
        assert(!pxieTomicPositionKey(1000,i,0) && !pxieTomicPositionKey(1000,0,i));
    for (unsigned code=0;code<=0xffff;++code) {
        PXIeTomicPosition check{};
        const uint32_t request=(code<<16)|1000;
        const auto row=code&255u;
        const bool valid=code<1024 && (!row || (row>=128 && row<=208 && row!=168));
        assert(bool(pxieTomicPosition(request,PXIeCouplingAPI-1,&check))==(valid && code<256));
        assert(bool(pxieTomicPosition(request,PXIeStampAPI,&check))==valid);
        assert(!pxieTomicPosition(request,PXIeStampAPI,nullptr));
        if (valid) assert(pxieTomicCoupledKey(check.preset,check.first,check.second,check.acMask)==request);
    }
    assert(!pxieTomicPositionKey(0x10000|1000,0,0));
    assert(!pxieTomicCoupledKey(1000,0,0,4) && !pxieTomicCoupledKey(1000,0,0,~0u));
    trial();
    for (unsigned i=1;i<=20;++i) trial(i);
    for (unsigned i=1;i<=5;++i) trial(0,0,i);
    for (unsigned i=1;i<=17;++i) if (i!=8 && i!=14 && i!=15 && i!=17) trial(0,i);
    for (unsigned i=1;i<=ops;++i) trial(0,0,0,i);
    for (unsigned i=1;i<=engine;++i) trial(0,0,0,0,i);
    std::printf("Manual: %u first pairs, 51 rearm checks, 30 profiles × 81 offset pairs × 4 coupling choices, 2 local pulses, no output writes\n",runs);
}
