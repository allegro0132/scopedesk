#include "record_bus.hpp"
#include "wave_bus.hpp"
#include "../Driver/DMA/LiveStream.hpp"

struct ActiveBoard : WaveBus {
    ActiveBoard() { seek=0; initial=8192; }
    unsigned creditFault=0;
    bool corruptPattern=false, delayFault=false, constant=false, wrongInput=false;
    void delayUS(unsigned us) {
        assert(cmd==2 && (us==500 || us==800));
        time+=delayFault ? 1 : us;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        if (a==0x2158 && v==5) reg(0x21a0)=0;
        const bool append=(a==0x24810 && grants);
        const unsigned first=append ? reg(0x21a0) : 0;
        if (append) {
            assert(b==7 && cmd==6 && startedOnce && !stoppedOnce && starts==1 && issues==1 && grants<2);
            assert(!reg(0x24810) && first==8192*grants && v==8448);
            ++writes;
            ++grants;
            reg(0x21a0)+=v;
            if (creditFault==1 && grants==2) { reg(0x21a0)=first; reg(0x24810)=v; return; }
            if (creditFault==2 && grants==2) reg(0x21a0)=first-64;
            if (creditFault==3 && grants==2) reg(0x21a0)+=128;
            if (creditFault==4 && grants==2) reg(0x24810)=v;
            if (creditFault==5 && grants==2) reg(0x21a0)=first;
            if (creditFault==6 && grants==2) time+=5000;
            if (creditFault==7 && grants==2) reg(0x24810)=1;
        } else WaveBus::MemoryWrite32(b,a,v);
        if ((append || (a==0x21088 && v==16)) && fault!=18 && fault!=20) {
            const auto count=reg(0x21a0);
            for (unsigned i=first/2;i<count/2;++i) {
                auto word=(bool(PXIeLiveNormalADC)!=wrongInput) ? uint16_t((i%3)*64) :
                    uint16_t(i/4%11==i%4 ? 0xd540 : 0x7fc0);
                if (constant) word=64;
                data[0][2*i]=uint8_t(word);
                data[0][2*i+1]=uint8_t(word>>8);
            }
            if (corruptPattern && !append) data[0][78]^=1;
            if (creditFault==8 && grants==2) data[0][first]^=1;
            if (creditFault==9 && grants==2) data[0][count-2]^=1;
        }
    }
};

struct Controller: RecordBus {
    ActiveBoard &board;
    unsigned fault=0, prior=0, cursorFault=0;
    explicit Controller(ActiveBoard &d):board(d) {
        cmd=2; liveMode=true; waits={3,5}; reg(0x2024c)=2;
        // Capture preflight follows isolation of all DMA engines.
        reg(0x2160)=1; reg(0x2260)=2;
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        assert(board.cmd==2 || board.cmd==6);
        if (board.cmd==6) assert(a==0x201a0 || a==0x201f8 || (a>=0x2109c && a<=0x210a8));
        RecordBus::MemoryRead32(b,a,v);
        board.time+=3;
        if (*v==UINT32_MAX) return;
        if (fault==1 && a==0x201a0 && arm) *v=3;
        if (fault==2 && a==0x201a0 && arm && board.issues) *v=10;
        if (fault==3 && a==0x201a0 && arm && board.cmd==6) *v=6;
        if (fault==4 && a==0x201a0 && arm) board.time+=10000;
        if (a==0x2109c && arm) {
            if (fault==5) *v=PXIeWaveBytes;
            if (fault==6 && latches==4) *v=32768;
            if (fault==7 && latches==5) *v=262144;
            if (fault==8 && latches==5) *v=64;
            if (fault==9 && latches==4) board.time+=5000;
        }
        if (a==0x210a4 && fault==10 && board.issues) *v=1;
        if (a==0x210a0 && fault==11 && arm) *v=1;
        if (a==0x201f8 && fault==12) *v=256;
        if (a==0x24800 && adc==2) *v=board.reg(a);
        if (a==0x21030 && adc==2 && board.stops) *v=board.endStatus;
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(board.cmd==2 || board.cmd==6);
        if (board.cmd==6) assert((a==0x20184 && (v==8 || v==0x28)) || (a==0x21098 && v==1));
        assert(!arm || a!=0x20a58);
        if (a==0x20184 && v==1) assert(!board.grants && !board.installed && board.cmd==2);
        RecordBus::MemoryWrite32(b,a,v);
        if (a==0x21098 && v==1) {
            if (!armed) {
                reg(0x2109c)=prior;
                if (cursorFault==1) reg(0x2109c)+=64;
            } else if (arm) {
                assert(latches>=2 && latches<=5 && !latched);
                assert((board.cmd==2 && latches<=3 && !board.seeks) ||
                       (board.cmd==6 && latches==4 && !board.grants && board.startedOnce) ||
                       (board.cmd==6 && latches==5 && board.issues && !board.reg(0x24810)));
                reg(0x2109c)=latches==2 ? 9024 : 32768+(latches-3)*8192;
                reg(0x210a4)=0;
                if (cursorFault==2 && latches==2) reg(0x2109c)=prior;
                if (cursorFault==3 && latches==2) reg(0x2109c)=0;
                if (cursorFault==4 && latches==2) reg(0x2109c)=0x10000;
                if (cursorFault==5 && latches==2) reg(0x210a4)=1;
            } else {
                assert(board.cmd==2 && adc==2 && (latches==6 || latches==7));
                reg(0x2109c)=111552;
                reg(0x210a4)=0;
                if (cursorFault==6 && latches==7) reg(0x2109c)+=64;
                if (cursorFault==7) reg(0x2109c)=1024;
                if (cursorFault==8) reg(0x210a4)=1;
            }
        }
    }
};

static unsigned trials=0;
static unsigned exercise(unsigned control=0,unsigned stream=0,unsigned loss=0,unsigned drop=0,unsigned inject=0) {
    ++trials;
    ActiveBoard d;
    Controller c(d);
    d.fault=stream;
    if (control>=17) d.creditFault=control-16;
    d.corruptPattern=control==13;
    d.constant=control==15; d.wrongInput=control==16;
    d.gone=drop;
    if (control==14) { d.finalEmpty=false; d.seekStatus=0x13; d.endStatus=0x13; }
    c.fault=control;
    c.gone=loss;
    c.injected=inject;
    d.delayFault=inject==19;
    topaz::live::Evidence proof;
    topaz::live::Flow flow(&c,d,proof,&c.available);
    auto &r=proof.control;
    assert(flow.begin() && !flow.begin());
    Test test(&d,7,d,d,flow.bus,&flow);
    test.run(true);
    flow.finish();
    unsigned accesses=d.io+c.io;
    test.run(true);
    flow.finish();
    assert(accesses==d.io+c.io && !flow.begin() && r.finished && flow.bus.finished);
    assert(c.armed<=1 && c.captures<=1 && !c.pulses && d.grants<=2 && d.issues<=1 && d.stops<=1);
    assert(!d.cmd && (!d.startedOnce || d.stoppedOnce));
    assert((flow.bus.flags&retained) ? d.completed==0 : d.completed==d.prepared);
    const bool good=(control==0 || control==14) && !stream && !loss && !drop && !inject;
    if (proof.ok()!=good)
        fprintf(stderr,"trial %u c%u w%u loss%u drop%u inj%u: e%u %x reads%u writes%u polls%u idle%u cfg%u serial%u, bus%u %x %x\n",trials,control,stream,loss,drop,inject,unsigned(r.error),r.flags,r.reads,r.writes,r.polls,r.idlePolls,r.configPolls,r.readyPolls,unsigned(flow.bus.fault),flow.bus.flags,flow.flags);
    assert(proof.ok()==good);
    uint64_t out[16]{};
    proof.meta(out); assert((out[1]>>32)==good);
    proof.trace(out); assert(uint32_t(out[7])==250);
    proof.progress(out); assert(uint32_t(out[0])==r.observations);
    if (good) {
        assert(r.reads==c.io && r.writes==c.writes && d.io==flow.bus.reads && d.writes==flow.bus.writes);
        assert(d.grants==2 && d.issues==1 && d.stops==1 && d.stoppedOnce && d.completed==3);
        assert(proof.grants.ok(proof.issuedUS,proof.receivedUS) && flow.bus.writes==82);
        proof.grants.report(out);
        assert(out[0]==pair(2,2) && out[1]==pair(8192,8192) && out[4]==pair(8448,16640) && out[7]==0);
        for (auto &segment:proof.grants.blocks) {
            const auto saved=segment;
            segment.remaining=8; assert(!proof.ok()); segment=saved;
            ++segment.cumulative; assert(!proof.ok()); segment=saved;
            segment.end=5000; assert(!proof.ok()); segment=saved;
        }
        assert(flow.ok() && proof.progressing() && c.stopCommands==1 && !c.arm && !c.testMode);
        assert(!d.reg(0x24810) && !d.reg(0x24904) && r.observations==3 && r.progress[2].raw==49152);
        for (unsigned i=0;i<3;++i) {
            auto p=r.progress[i];
            r.progress[i].done=1; assert(!proof.ok());
            r.progress[i]=p; proof.states[i]=3; assert(!proof.ok()); proof.states[i]=5;
        }
        proof.receivedUS+=5000; assert(!proof.ok());
    }
    return c.io | d.io<<16;
}
static void rearm(unsigned fault) {
    using namespace topaz::live;
    ++trials;
    topaz::live::Evidence evidence[PXIeLivePasses];
    Wave windows[PXIeLivePasses];
    assert(canStart(0,evidence,windows) && !canStart(1,evidence,windows));
    assert(!canStart(2,evidence,windows) && !canStart(0,nullptr,windows));
    for (unsigned index=0;index<2;++index) {
        ActiveBoard d;
        Controller c(d);
        if (index) {
            d.reg(0x24800)=c.reg(0x24800)=0x402;
            c.prior=fault==15 ? 0 : evidence[0].cursor.stable;
            if (fault>6 && fault<=14) c.cursorFault=fault-6;
            d.reg(0x21a0)=16640; // TTC must be cleared by CHOR, not software
            if (fault==1) d.reg(0x24800)=0x40101;
            if (fault==2) d.reg(0x2160)|=err;
            if (fault==3) d.reg(0x2058)=1;
            if (fault==4) d.reg(0x24810)=128;
            if (fault==5) c.injected=21;
            if (fault==6) d.reg(0x26800)=0x101;
        }
        assert(canStart(index,evidence,windows));
        Flow flow(&c,d,evidence[index],&c.available,index ? evidence[0].cursor.stable : 0);
        assert(flow.begin() && !canStart(index,evidence,windows));
        Test t(&d,7,d,d,flow.bus,&flow);
        t.run(true);
        flow.finish();
        windows[index]=static_cast<Wave &>(flow);
        auto &e=evidence[index];
        assert(e.pass==index+1);
        if (!e.ok() && !(index && fault && fault!=15)) fprintf(stderr,"pass %u stage %u fault %u off %x value %x control %u %x\n",index,unsigned(flow.bus.failedAt),unsigned(flow.bus.fault),flow.bus.errorAt,flow.bus.errorValue,unsigned(e.control.error),e.control.errorAt);
        if (index && fault && fault!=15) {
            assert(!e.ok() && !canStart(1,evidence,windows));
            if (fault<=11) assert(!d.grants && !d.startedOnce);
            else assert(d.grants==2 && d.stoppedOnce && !d.cmd && d.completed==3);
        } else assert(e.ok() && d.grants==2 && d.stoppedOnce && !d.cmd && d.completed==3);
        if (!index) {
            auto &r=e.control;
            r.finalState=5;
            assert(!canStart(1,evidence,windows)); r.finalState=1;
            windows[0].bus.flags|=retained;
            assert(!canStart(1,evidence,windows)); windows[0].bus.flags^=retained;
            windows[0].payload[0]^=1;
            assert(!canStart(1,evidence,windows)); windows[0].payload[0]^=1;
        }
    }
    assert(evidence[0].ok() && windows[0].ok() && !canStart(0,evidence,windows) && !canStart(1,evidence,windows));
}

int main() {
    for (unsigned i=0;i<=15;++i) rearm(i);
    const auto counts=exercise();
    for (unsigned i=1;i<=25;++i) exercise(i);
    for (unsigned i=1;i<=24;++i) exercise(0,i);
    for (auto i:{3,4,5,12,13,14,15,16,17,19,21,26}) exercise(0,0,0,0,i);
    for (unsigned i=1;i<=(counts&65535);++i) exercise(0,0,i);
    for (unsigned i=1;i<=(counts>>16);++i) exercise(0,0,0,i);
    printf("Active-slot readout: %u trials, command isolation, contiguous progress, guards and cleanup passed\n",trials);
}
