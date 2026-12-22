#include "record_bus.hpp"

static unsigned scenarios=0;
static rec::Result run(RecordBus &b,bool expected=false,bool valid=true) {
    ++scenarios;
    rec::Result r;
    assert(r.begin() && !r.begin());
    rec::Capture<RecordBus,RecordBus> c{&b,7,b,r,&b.available};
    c.run(valid);
    const auto io=b.io;
    c.run(true);
    if (r.ok()!=expected) fprintf(stderr,"unexpected case %u error=%u at %x io=%u writes=%u flags=%x\n",
        scenarios,unsigned(r.error),r.errorAt,b.io,b.writes,r.flags);
    assert(r.ok()==expected && r.finished && r.reads==io && b.io==io && b.writes==r.writes);
    assert((r.error==rec::Error::none)==expected && r.writes<=rec::maxWrites && r.reads<=rec::maxReads);
    assert(b.armed<=1 && b.captures<=1 && b.stopCommands<=128 && b.adc<=2);
    assert(b.latches<=3 && b.resets<=1);
    for (auto cmd:b.config) assert(cmd==0 || cmd==2);
    if (b.badCfg!=2 && b.config.size()) assert(!b.cmd);
    uint64_t meta[16]{},trace[16]{};
    r.meta(meta); r.trace(trace);
    assert((meta[1]>>32)==expected && trace[6]==pair(2048,262144) && trace[7]==pair(rec::divisor,4160) && meta[8]==r.raw);
    if (expected) {
        assert(b.biasWrites==(rec::bias ? 6 : 0) && r.biasTrace==rec::biasEvidence);
        assert(b.streamReset==3 && !b.arm && !b.testMode && b.adc==2 && b.captures==1 && b.latches==3);
        assert(r.raw==(b.injected==20 ? 0u : 4160u) && r.records==2 && r.flags==rec::success);
        assert(r.polls==(b.waits.empty()?(b.triggerNeeded?4:b.n+1):b.waits.size()) && r.finalState==1 && r.state==b.response);
        assert(b.reg(0x2024c)==r.oldEvent && b.reg(0x20184)==r.oldControl);
    }
    return r;
}
int main() {
    if constexpr (PXIeRecordWaitReference) {
        RecordBus dual;
        dual.waits={3,5,5,5,6,6,3,5,5,6,10};
        auto waited=run(dual,true);
        assert(waited.routeTrace==15 && dual.routeChanges==2);
        assert(waited.pairedReference() && waited.emitted==12 && waited.pulses()==2 && dual.pulses==2);
        RecordBus stuck;
        stuck.waits={3,5,5,5};
        auto timeout=run(stuck);
        assert(timeout.routeTrace==15 && stuck.routeChanges==2);
        assert(timeout.error==rec::Error::timeout && !timeout.pairedReference() && stuck.pulses==1);
        RecordBus extra;
        extra.waits={3,5,3,5,3,5,10};
        assert(run(extra).error==rec::Error::state && extra.pulses==2);
    }
    RecordBus a;
    auto good=run(a,true);
    for (unsigned i=0;i<8;++i) {
        RecordBus b;
        b.n=3+i;
        b.reg(0x20184)=i&4;
        b.reg(0x2024c)=i&2;
        b.response=(i&1)?1:10;
        auto r=run(b,true);
        assert(r.writes==good.writes+b.n*2);
    }
    for (unsigned i=1;i<=good.reads;++i) {
        RecordBus b; b.gone=i;
        run(b);
        assert(b.io==i);
        RecordBus c; c.unplug=i;
        run(c);
    }
    for (unsigned i=1;i<=19;++i) {
        RecordBus b; b.injected=i;
        run(b);
    }
    for (auto state:{0u,7u,17u,UINT32_MAX}) { RecordBus b; b.response=state; run(b); }
    for (unsigned i=1;i<=2;++i) { RecordBus b; b.badCfg=i; run(b); }
    for (auto addr:{0x20168,0x20184,0x2024c,0x20100,0x24800,0x26800,0x2058,0x21060}) {
        RecordBus b; b.reg(addr)=3; run(b); assert(!b.writes);
    }
    RecordBus d; d.cmd=6; run(d); assert(!d.io && d.config.empty());
    RecordBus wrong; wrong.injected=26; assert(run(wrong).error==rec::Error::decimation && !wrong.armed);
    RecordBus e; run(e,false,false); assert(!e.io && !e.writes);
    RecordBus f; f.n=127; run(f,true);
    RecordBus g; g.triggerNeeded=g.slowIdle=true; g.reg(0x201f8)=8;
    auto trial=run(g,true);
    assert(trial.idlePolls==4 && trial.emitted==7 && trial.pulses()==3 && trial.changes==4);
    assert(trial.history[0]==258 && trial.history[1]==516 && trial.history[2]==773 && trial.history[3]==1034);
    assert(g.stopCommands==2 && !g.latched);
    RecordBus h; h.response=2; auto timeout=run(h);
    assert(timeout.emitted==1 && timeout.polls==128 && timeout.finalState==1 && !h.latched);
    RecordBus j; j.response=2; j.injected=1; auto stuck=run(j);
    assert(stuck.emitted==1 && stuck.finalState==10 && stuck.idlePolls==130 && !j.latched);
    assert(!(stuck.flags&rec::modes) && (stuck.flags&rec::restored) && (stuck.flags&rec::normal));
    RecordBus k; k.injected=20; k.reg(0x201f8)=0xc03; run(k,true);
    RecordBus m; m.injected=20; run(m);
    RecordBus o; o.injected=20; o.reg(0x201f8)=0xc03; o.response=1; run(o);
    RecordBus p; p.injected=21; run(p); assert(!p.armed);
    printf("finite internal record: %u bus cases, %u reads, %u writes on immediate completion\n",
           scenarios,good.reads,good.writes);
}
