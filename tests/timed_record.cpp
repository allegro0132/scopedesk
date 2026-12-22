#include "record_bus.hpp"
#include "events_bus.hpp"
#include "../Driver/DMA/FiniteSeries.hpp"
#include "wave_bus.hpp"

// Two views of a single PCI device. The DMA fixture owns the PCI command
// and stream counters. Every capture operation independently checks them.
struct Board: EventsBus {
    unsigned triggerWrites=0, progressDelays=0;
    bool early=false,quiet=false,earlySet=false;
    Board() {
        deferData=true;
        num=PXIeEventWordCount;
        reg(0x20184)=0;
    }
    void delayUS(unsigned us) {
        if (cmd==2) { assert(us==500 || (rec::bias && us==30000)); time+=us; return; }
        if (cmd==6 && (us==200 || us==400)) {
            assert(triggerWrites==1 && progressDelays<4 && us==(progressDelays<2 ? 200u : 400u));
            ++progressDelays;
            time+=us;
            return;
        }
        EventsBus::delayUS(us);
        if (early && !earlySet) { receive(1); earlySet=true; }
    }
};
struct Controller : RecordBus {
    Board &dma;
    unsigned observed=0,progressFault=0,oldRecords=0,oldBytes=0;
    explicit Controller(Board &device):dma(device) {
        cmd=2; reg(0x2024c)=2; reg(0x20184)=0;
        injected=20;
        reg(0x201f8)=0xc03;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (dma.cmd==6) {
            assert(dma.enabled && dma.grants==1 && dma.starts==1 && dma.waits>=2);
            switch (a) {
            case 0x20420: case 0x21098: case 0x202a0: case 0x202a4:
            case 0x20184: case 0x20a58: case 0x20a54: case 0x20a50: break;
            default: assert(false);
            }
            if (a==0x20184 && v==1) {
                assert(!dma.reg(0x22a0) && dma.reg(0x26810)==RecordEvents::limit && !dma.triggerWrites++);
            }
        } else {
            assert(dma.cmd==2);
            assert(a!=0x20184 || (v!=1 && v!=8 && v!=0x28));
        }
        RecordBus::MemoryWrite32(b,a,v);
        if (a==0x21098 && v==1 && !armed) {
            if (oldRecords) reg(0x210a4)=oldRecords;
            if (oldBytes) reg(0x2109c)=oldBytes;
        }
        if (a==0x21098 && v==1 && arm && reg(0x201a0)==5 && !latched) {
            const unsigned i=observed++;
            assert(i<PXIeProgressCount && dma.cmd==6);
            reg(0x2109c)=64+8192+(i%3)*(i<3?16000:32000);
            reg(0x210a4)=i/3;
            if (progressFault==1 && i==2) reg(0x2109c)=64;
            if (progressFault==2 && i==1) reg(0x210a4)=1;
            if (progressFault==3 && i==0) reg(0x2109c)=0;
            if (progressFault==4 && i==4) reg(0x2109c)=262144+1;
            if (progressFault==5 && i==4) dma.time+=13000;
        }
        if (a==0x20184 || a==0x2024c) dma.reg(a)=reg(a);
        if (a==0x20184 && v==0x28 && reg(0x201a0)==10 && !dma.quiet && dma.fault!=1) dma.receive(dma.num);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(dma.cmd==2 || dma.cmd==6);
        if (dma.cmd==6) {
            switch (a) {
            case 0x20420: case 0x2109c: case 0x210a0: case 0x210a4: case 0x210a8:
            case 0x201a0: case 0x201f8: break;
            default: assert(false);
            }
        }
        RecordBus::MemoryRead32(b,a,v);
        if (injected==2 && a==0x201a0 && arm) dma.time+=13000;
    }
};
static unsigned trials=0;
static bool probe(Board &b,Controller &c) {
    ++trials;
    rec::Result r;
    rec::TimedRecord<Controller,Board> f(&c,7,b,r,&c.available);
    assert(r.begin() && f.begin());
    Test test(&b,7,b,b,f.bus,&f);
    test.run(true); f.finishRecord();
    const auto count=b.io+b.writes+c.io+c.writes;
    test.run(true); f.finishRecord();
    assert(count==b.io+b.writes+c.io+c.writes);
    assert(c.captures<=1 && c.armed<=1 && c.adc<=2 && b.triggerWrites<=1 && b.grants<=1);
    assert(f.bus.reads==b.io && f.bus.writes==b.writes && r.reads==c.io && r.writes==c.writes);
    if (trials==1) printf("Timed record: capture %u/%u, DMA %u/%u, elapsed %u, error %u/%u, flags %#x/%#x\n",
        c.io,c.writes,b.io,b.writes,r.elapsed,unsigned(r.error),unsigned(f.bus.fault),r.flags,f.flags);
    if (c.injected==25) {
        assert(!r.ok() && r.error==rec::Error::count && r.records==1 && r.afterRecords==1 &&
               r.raw==64 && r.afterRaw==64 && !f.recordReady() && f.ok() && f.changed==9);
        assert(!b.cmd && !c.testMode && c.captures==1 && b.stoppedOnce && b.completed==3);
    }
    uint64_t points[16]{};
    r.snapshot(points);
    assert(points[0]==r.observations && points[1]==r.progressing());
    if (r.progressing()) {
        assert(points[0]==6 && c.observed==6 && b.progressDelays==4);
        for (unsigned i=0;i<6;++i) {
            assert(uint32_t(points[3+i*2])==64+8192+(i%3)*(i<3?16000:32000));
            assert((points[3+i*2]>>32)==i/3);
        }
    }
    if (!f.recordReady() || !r.ok() || !f.pairPresent()) return false;
    uint64_t window[PXIeStampScalars]{};
    f.trace(window);
    assert(window[13]>0 && window[14]>=window[13] && window[14]-window[13]<50000 && window[15]==0);
    assert(c.testMode==false && c.captures==1 && b.stoppedOnce && !b.cmd && b.prepared==3 && b.completed==3);
    assert(c.reg(0x2024c)==2 && c.reg(0x20184)==0 && f.changed==PXIeEventWordCount && b.grants==1);
    assert(r.raw==0 && r.records==2 && r.finalState==1);
    return true;
}
// Model streams left idle by a completed wave read. A record count of
// two can be carried over only when the preceding event pair is known.
static void nextSet() {
    for (uint64_t s=0; s<2*PXIeShotStride+1; ++s) {
        auto local=s;
        unsigned index=99;
        const bool accepted=rec::selectShot(local,index);
        if (s<PXIeShotStride) { assert(accepted && !index && local==s);continue; }
        const unsigned inner=s-PXIeShotStride, op=inner%PXIeWaveSelectorStride;
        const bool expected=(inner==32 || inner==33 || (inner>=46 && inner<=50) ||
                             (op>=34 && op<=36) || (op>=64 && op<=193));
        assert(accepted==expected);
        if (accepted) assert(index==1 && local==inner);
    }
    uint64_t bad=UINT64_MAX; unsigned index=0;
    assert(!rec::selectShot(bad,index));
    for (unsigned prior:{0,11,17,99}) for (unsigned count:{0,1,2,3})
    for (unsigned bytes:{0,64}) for (bool empty:{false,true}) {
        Board b; Controller c(b);
        c.oldRecords=count; c.oldBytes=bytes;
        b.reg(0x2160)=c.reg(0x2160)=0x1000c001;
        b.reg(0x2260)=c.reg(0x2260)=0x1000c002;
        b.expectedIdle=b.reg(0x24800)=c.reg(0x24800)=empty ? 0x40402 : 0x402;
        rec::Shot set{};
        auto &r=set.record;
        rec::TimedRecord<Controller,Board> f(&c,7,b,r,&c.available);
        assert(r.begin() && f.begin());
        f.previousReference=prior;
        Test t(&b,7,b,b,f.bus,&f);
        t.run(true); f.finishRecord(); set.events=f;
        const bool expected=(empty || prior) && (!count || (prior && count==2)) && !bytes && prior<17;
        if ((r.ok() && f.recordReady())!=expected)
            fprintf(stderr,"prior=%u count=%u bytes=%u empty=%d r=%d err=%u ready=%d fault=%u stage=%u\n",
                prior,count,bytes,int(empty),int(r.ok()),unsigned(r.error),int(f.recordReady()),unsigned(f.bus.fault),unsigned(f.bus.failedAt));
        assert((r.ok() && f.recordReady())==expected);
        assert(!set.completion() && !b.cmd && b.grants<=1);
        if (!expected) continue;
        assert(r.initialRecords==count && r.rearmed==bool(prior));
        uint64_t trace[16]{};
        f.trace(trace);
        assert(trace[15]==prior && f.eventValue(3,true)==unsigned(22+PXIeEventHasTDC));
        if constexpr (PXIeRecordNormalADC && !PXIeRecordWaitReference) {
            for (unsigned j=0;j<2;++j) {
                const auto start=uint64_t(500+100000*j);
                const auto ref=start+128*PXIeRecordDivisor+31;
                uint64_t *words=set.events.events+j*5;
                const uint64_t values[]={start,ref,ref,(ref<<12),PXIeRecordDivisor==1?298u:265u};
                for (unsigned i=0;i<5;++i) words[i]=(words[i]&(~uint64_t(0)<<61))|values[i];
                WaveBus w; w.slot=j;
                auto &wave=set.wave[j];
                wave=w.run();
                wave.resuming=bool(prior);
                for (unsigned k=0;k<Wave::words;++k) wave.payload[k]=(k%2)*64;
                assert(wave.qualified() && wave.ok());
            }
            assert(set.completion()==set.events.eventValue(3,true));
            rec::Shot history[PXIeShotCount]{};
            uint32_t rounds=99;
            assert(rec::beforeStream(history,rounds) && rounds==0);
            history[1]=set;
            assert(!rec::beforeStream(history,rounds));
            history[1]={};
            history[0]=set;
            if (prior) assert(!rec::beforeStream(history,rounds));
            else {
                assert(rec::beforeStream(history,rounds) && rounds==1);
                history[1].wave[1].bus.attempted=true;
                assert(!rec::beforeStream(history,rounds));
                history[1]=set;
                assert(!rec::beforeStream(history,rounds));
                auto &second=history[1];
                second.record.rearmed=true;
                second.events.previousReference=set.completion();
                for (auto &w:second.wave) w.resuming=true;
                assert(!rec::beforeStream(history,rounds)); // stale events
                for (unsigned i=0;i<PXIeEventWordCount;++i) {
                    auto &v=second.events.events[i];
                    if ((v>>61)!=4) v+=uint64_t(300000)<<((v>>61)==5?12:0);
                }
                assert(rec::beforeStream(history,rounds) && rounds==2);
                --second.events.previousReference;
                assert(!rec::beforeStream(history,rounds));
                ++second.events.previousReference;
                history[0].wave[0].bus.completed=2;
                assert(!rec::beforeStream(history,rounds));
            }
            set.wave[0].payload[3]^=1;
            assert(!set.completion()); set.wave[0].payload[3]^=1;
            set.wave[1].bus.completed=2;
            assert(!set.completion()); set.wave[1].bus.completed=3;
            set.wave[0].activeWindow=true;
            assert(!set.completion()); set.wave[0].activeWindow=false;
            set.events.previousReference=500;
            assert(!set.completion());
        }
    }
}

int main() {
    nextSet();
    Board b; Controller c(b);
    assert(probe(b,c));
    for (unsigned i=1;i<=c.io;++i) {
        Board d; Controller port(d); port.gone=i; assert(!probe(d,port));
    }
    for (unsigned i=1;i<=b.io;++i) {
        Board d; Controller port(d); d.gone=i; assert(!probe(d,port));
    }
    for (unsigned i=1;i<=9;++i) {
        Board d; Controller port(d); d.fail=i; assert(!probe(d,port));
    }
    for (unsigned fault:{1,2,3,4,5,6,7,9,10,11,12,13,14,15,16,17}) {
        Board d; Controller port(d); d.fault=fault; assert(!probe(d,port));
    }
    for (unsigned fault:{1,2,3,4,5,6,8,9,10,11,12,13,14,15,16,17,18,21,22,23,24}) {
        Board d; Controller port(d); port.injected=fault; assert(!probe(d,port));
    }
    for (unsigned n=1;n<=11;++n) {
        if (n==PXIeEventWordCount) continue;
        Board d; Controller port(d); d.num=n; assert(!probe(d,port));
    }
    Board p; Controller partial(p); p.num=9; partial.injected=25; assert(!probe(p,partial));
    Board e; Controller early(e); e.early=true; assert(!probe(e,early) && !early.armed && !early.testMode);
    Board z; Controller silent(z); z.quiet=true; assert(!probe(z,silent) && silent.captures==1 && !silent.testMode);
    if constexpr (PXIeRecordWaitReference) {
        Board d; Controller dual(d);
        dual.waits={3,5,5,6,3,5,6,10};
        assert(probe(d,dual) && dual.pulses==2 && dual.captures==1);
        assert(dual.observed==6 && d.progressDelays==4);
        for (unsigned injection=1;injection<=5;++injection) {
            Board h; Controller x(h);
            x.waits=dual.waits; x.progressFault=injection;
            assert(!probe(h,x) && x.pulses==(injection>=4?1u:0u) && !h.cmd && h.completed==3);
        }
        for (unsigned i=1;i<=dual.io;++i) {
            Board h; Controller x(h);
            x.waits=dual.waits; x.gone=i;
            assert(!probe(h,x));
        }
        Board left; Controller waiting(left);
        waiting.waits={5,5,5};
        assert(!probe(left,waiting) && waiting.pulses==1 && waiting.captures==1 && !left.cmd);
    }
    Board a; Controller more(a); more.triggerNeeded=true; assert(probe(a,more) && more.pulses==3);
    printf("Timed record: %u combined tests, single arm, zero baseline, no analog writes during BME\n",trials);
}
