#pragma once
#include "wave_bus.hpp"
#include <memory>

// The host mapping, engine and controller share one PCI configuration
// space. Handoff is only legal after full release of the prior mapping.
struct PairBus : EdgeBus {
    using EdgeBus::EdgeBus;
    unsigned slots=0,freed=0,problem=0,badSlot=0,signalFault=0;
    std::unique_ptr<WaveBus> reader;
    WaveBus *next() {
        assert(slots<2 && freed==slots+1 && !cmd && !reader && !board.arm);
        if (problem==25 && badSlot==slots) return nullptr;
        reader=std::make_unique<WaveBus>();
        reader->seek=slots ? 252928 : 247680;
        reader->slot=slots;
        reader->stride=PXIeRingStride;
        if (slots) reader->reg(0x24800)=0x402;
        if (badSlot==slots) reader->fault=problem;
        ++slots;
        return reader.get();
    }
    void ConfigurationRead16(unsigned a,uint16_t *v) {
        if (reader) reader->ConfigurationRead16(a,v);
        else EdgeBus::ConfigurationRead16(a,v);
    }
    void ConfigurationWrite16(unsigned a,uint16_t value) {
        if (reader) reader->ConfigurationWrite16(a,value);
        else EdgeBus::ConfigurationWrite16(a,value);
    }
    void MemoryWrite64(unsigned b,unsigned a,uint64_t v) {
        if (reader) reader->MemoryWrite64(b,a,v);
        else EdgeBus::MemoryWrite64(b,a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        if (reader) reader->MemoryRead32(b,a,v);
        else EdgeBus::MemoryRead32(b,a,v);
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (!reader) return EdgeBus::MemoryWrite32(b,a,v);
        reader->MemoryWrite32(b,a,v);
        if (a!=0x21088 || v!=16 || reader->fault) return;
        int fault=badSlot==reader->slot?int(signalFault):0;
        unsigned input=board.channel^(fault==1);
        for (unsigned i=0;i<CrossWave::words;++i) {
            const unsigned ref=1024+(reader->slot?2:15);
            unsigned transition=ref+(fault==2 ? 400:0);
            const bool correct=board.rising!=(fault==3);
            const int sign=correct?1:-1;
            uint64_t word=0;
            for (unsigned k=0;k<4;++k) {
                bool target=k%2==input || fault==4;
                int x=target && i<transition ? -124 : 126;
                if (fault==5 && k==input) x=120;
                if (fault==6 && k==input+2 && i>=transition) x=75;
                if (fault==7 && target) x/=5;
                if (fault==8 && target) x*=3;
                x=x*sign+int((i+k+reader->slot)%7)-3;
                if (fault==9 && i==1400) x=511;
                if (fault==10 && i==128) x=-512;
                word|=uint64_t(uint32_t(x)&1023)<<(16*k+6);
            }
            pxie::putLE64(reader->data[0]+8*i,word|(fault==11?1u:0u));
        }
    }
};

static bool pairFixture(const AnalogCal &cal,const analog::Sweep &s,bool second,
                        unsigned scenario,unsigned badSlot,unsigned problem,unsigned signalFault,
                        std::ofstream *file=nullptr,unsigned key=0) {
    const auto request=key ? analog::FullTrigger(key):analog::FullTrigger::standard(second);
    PXIeTomicEdgeChoice choice{};
    assert(request.decode(choice));
    auto m=std::make_unique<PairBus>(second);
    auto &d=*m;
    d.board.channel=choice.input;
    d.board.rising=choice.rising;
    d.board.spanMV=s.profile.rangeMV;
    d.board.bandMHz=s.profile.bandMHz;
    d.scenario=scenario;
    d.problem=problem;
    d.badSlot=badSlot;
    d.signalFault=signalFault;
    auto output=std::make_unique<analog::EdgeRecords>();
    auto &out=*output;
    analog::Edge e;
    using Runner=analog::EdgeTransfer<PairBus,PairBus>;
    Runner::Observer b(&d,7,d,e,&d.board.available);
    auto get=[&] { return d.next(); };
    auto release=[&](auto *backend,const Result &r) {
        assert(!backend->cmd && (r.flags&retained || backend->prepared==backend->completed));
        if (d.reader) assert(backend->startedOnce ? backend->stoppedOnce || r.flags&retained : true);
        d.reader.reset();
        ++d.freed;
    };
    out.acquire(b,&cal,&s,request,d,get,release);
    assert(d.slots<=2 && d.freed==d.slots+1 && d.board.armed<=1 && d.grants<=1 && !d.cmd);
    auto n=d.io+d.writes+d.board.access+d.freed;
    out.acquire(b,&cal,&s,request,d,get,release);
    assert(n==d.io+d.writes+d.board.access+d.freed);
    if (scenario) assert(!d.slots);
    if (problem || signalFault) assert(d.slots==badSlot+(problem==25 ? 0 : 1) && out.closed==badSlot);
    bool ok=out.passed(e,request);
    if (ok) {
        assert(e.selection==request.key && e.channel==choice.input && e.rising==choice.rising);
        assert(!out.passed(e,analog::FullTrigger(request.key==1 ? 2:1)));
        assert(!out.passed(e,analog::FullTrigger(request.key+(1ULL<<32))));
        PXIeTomicPlan plan{};
        assert(pxieTomicEdgePlanForRange(cal.image,sizeof cal.image,request.key,
                    s.profile.filterMHz(),s.profile.rangeMV,&plan));
        unsigned writes=0;
        const unsigned expected[]={0x180000u+(plan.highDAC<<4),0x190000u+(plan.lowDAC<<4),0x180000u,0x190000u};
        for (const auto &v:d.board.serial) if (v.first==0x06561701)
            assert(writes<4 && v.second==expected[writes++]);
        assert(writes==4 && !d.board.pulses);
    }
    if (!ok && file) std::fprintf(stderr,"board %u slots %u closed %u error %u bus %u tdc %d stats %u / %u\n",
            second,d.slots,out.closed,unsigned(e.control.error),unsigned(out.timing.bus.fault),out.timing.recordReady(),
            out.wave[0].flags,out.wave[1].flags);
    if (file && ok) {
        uint64_t words[PXIeEdgeTraceWords]{};
        auto write=[&](unsigned count=16){ file->write(reinterpret_cast<char*>(words),8*count); };
        e.meta(words,456+second); write();
        e.trace(words); write(PXIeEdgeTraceWords);
        out.timing.meta(words); write();
        out.timing.details(words); write();
        out.timing.trace(words); write();
        for (auto &wave:out.wave) {
            wave.meta(words); write();
            wave.details(words); write();
            file->write(reinterpret_cast<const char *>(wave.payload),sizeof wave.payload);
        }
        out.wave[0].seek+=128; assert(!out.passed(e,request));
    }
    return ok;
}
