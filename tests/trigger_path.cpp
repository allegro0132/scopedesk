#include "record_bus.hpp"
#include "../Driver/Trigger/TriggerPath.hpp"
namespace trig=topaz::trigger;
struct Receiver: RecordBus {
    unsigned fault=0, writesMux=0, pulsesIn=0;
    uint64_t epoch=0;
    Receiver() {
        liveMode=blockMode=true;
        waits={3,5}; reg(0x2024c)=2;
        reg(0x2160)=1; reg(0x2260)=2;
        reg(trig::rx)=0x4000; reg(trig::mux)=15;
        reg(0x201f8)=0xc03;
    }
    void delayUS(unsigned n) {
        if (n==500) { RecordBus::delayUS(n); return; }
        assert(cmd==2 && n==2000 && arm);
        time+=fault==8 ? 32000 : n;
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(v==0 || v==2);
        RecordBus::ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned b,unsigned a,uint32_t *v) {
        RecordBus::MemoryRead32(b,a,v);
        if (*v==UINT32_MAX) return;
        if (a==trig::tx && fault==1) *v=0x100;
        if (a==trig::rx && fault==2) *v=0x108;
        if (a==trig::mux && fault==3) *v=0xff;
        if (a==trig::rx && fault==4 && writesMux==2) *v=0x20108;
        if (a==trig::mux && fault==5 && writesMux==2) *v=0x600ff;
        if (a==trig::tx && fault==6 && writesMux==2) *v=1;
        if (a==0x201a0 && arm && fault==7) *v=3;
        if (a==0x201a0 && arm && fault==9 && latches>=3) *v=10;
        if (a==0x201f8 && arm && fault==10) *v|=0x100;
        if (a==trig::mux && writesMux==3 && fault==11) *v=0x6000f;
        if ((a==trig::rx || a==trig::mux) && fault==20) *v=0;
        if (fault>=26 && fault<=32) {
            if (a==trig::mux) *v=(fault==31 && writesMux==2) ? 0x6000f : 0;
            if (a==trig::rx) {
                *v=(fault==30 ? 0 : 2);
                if (writesMux==2) *v=fault==28 ? 0x3c075 : (fault==27 ? 0x3c076 : 0x3c077);
                if (writesMux==3) *v=fault==29 ? 0x3c07e : (fault==27 ? 0x3c077 : 0x3c076);
            }
            if (a==trig::tx && writesMux==3 && fault==32) *v=1;
        }
        if (fault>=21 && fault<=25) {
            if (a==trig::mux && fault!=22) *v=0;
            if (a==trig::rx) {
                if (fault==21) *v=2;
                if (fault==22 && !writesMux) *v=2;
                if (fault==23) *v=writesMux==2 ? 2 : 0;
                if (fault==24) *v=writesMux==2 ? 0 : 2;
                if (fault==25) *v=3;
            }
        }
    }
    void MemoryWrite32(unsigned b,unsigned a,uint32_t v) {
        assert(b==7 && cmd==2 && available && a!=trig::tx && a!=0x24800 && a!=0x26800);
        if (a==trig::rx && v==0x10000) {
            assert(!armed && select==3);
            ++select; ++writes; reg(a)=v; return;
        }
        if (a==trig::rx && v==trig::selected) {
            assert(!armed && select==4 && writesMux==1);
            ++pulsesIn; ++writes; reg(a)=v; return;
        }
        if (a==trig::mux) {
            assert((!arm || fault!=0) && (v==15 || (v==trig::activeMux && writesMux==1) ||
                   (fault>=20 && v==0)));
            ++writesMux; ++writes; reg(a)=v; return;
        }
        RecordBus::MemoryWrite32(b,a,v);
        if (a==0x20184 && v==1) epoch=time;
        if (a==0x21098 && v==1 && armed) {
            reg(0x210a4)=fault==12 && arm ? 1 : 0;
            if (arm) reg(0x2109c)=fault==13 ? 128 : 64+((time-epoch)*8&~63ull);
            else reg(0x2109c)=fault==14 ? 512 : (fault==15 ? 100000+latches : 100000);
        }
    }
};
unsigned trials=0;
unsigned one(unsigned fault=0,unsigned loss=0,unsigned config=0) {
    ++trials;
    Receiver c;
    c.fault=fault;c.gone=loss;c.badCfg=config;
    trig::Evidence e;
    trig::Listen path(&c,7,c,e,&c.available);
    path.run(true);
    auto &r=e.control;
    const auto n=c.cfg+c.writes+c.io;
    path.run(true);
    assert(n==c.cfg+c.writes+c.io && c.armed<=1 && c.pulsesIn<=1 && !c.pulses);
    const bool ok=!loss && !config && (!fault || (fault>=20 && fault<=22) || fault==26 || fault==27);
    if (ok!=e.ready) fprintf(stderr,"fault=%u loss=%u cfg=%u ok=%d err=%u stage=%u flags=%x writes=%u count=%u\n",
        fault,loss,config,int(e.ready),unsigned(r.error),e.stage,r.flags,r.writes,e.taken);
    assert(e.ready==ok && r.finished && e.attempted && c.cmd==(config==2 ? 2 : 0));
    if (ok) {
        uint64_t v[16]{};
        e.report(v);
        if (trials==1) {
            uint64_t ctrl[16]{},trace[16]{};
            r.meta(ctrl);
            ctrl[1]=topaz::dma::pair(r.flags,e.ready);
            r.trace(trace);
            trace[6]=topaz::dma::pair(PXIeRecordPoints,PXIeStreamStride);
            trace[7]=topaz::dma::pair(PXIeStreamDivisor,0);
            for (auto list:{v,ctrl,trace}) {
                for (unsigned i=0;i<16;++i) printf("%llu%s",(unsigned long long)list[i],i==15?"\n":" ");
            }
        }
        assert(v[0]==topaz::dma::pair(7,1) && e.taken==4 && e.valid() && c.armed==1 &&
               !c.testMode && !c.arm && c.writesMux==3 && c.reg(trig::tx)==0);
        e.active.output=1;
        assert(!e.valid());e.active.output=0;
        e.position[3]=e.position[2];
        assert(!e.valid());
    }
    if ((fault>=1 && fault<=3) || fault==25) assert(!c.writes && !c.armed);
    if ((fault>=4 && fault<=6) || fault==23 || fault==24 || fault==28 || fault==30 || fault==31) assert(!c.armed && c.writesMux==3);
    return c.io;
}
int main(){
    const auto reads=one();
    for (unsigned fault=1;fault<=15;++fault) one(fault);
    for (unsigned fault=20;fault<=32;++fault) one(fault);
    for (unsigned i=1;i<=reads;++i) one(0,i);
    one(0,0,1);
    one(0,0,2);
    printf("Trigger receiver: %u cases, no output, no bus master, no rearm\n",trials);
}
