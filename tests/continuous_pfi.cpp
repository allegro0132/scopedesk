#include <cassert>
#include <cstdio>
#include <cstdint>
#include "../Driver/Tomic/TomicContinuous.hpp"

using namespace topaz::stream;
struct Fake {
    PXIeRingControl control{};
    Fake *pci=this;
    Fake &timer=*this;
    uint64_t us=0,cleanupStart=0;
    unsigned pin=0,writes=0,fault=0,load=0,stopAt=5000000;
    bool cleaning=false,running=false,renew=true,conflict=false,shadow=false;
    bool available() const {return true;}
    void ConfigurationRead16(unsigned address,uint16_t *v) {assert(address==4);*v=2;}
    uint64_t nowUS() const {return us;}
    void delayUS(uint32_t t) {
        assert(running && pin==ProbePulse::drive && PXIePFI1Active(&control));
        us+=t;
        if (renew && us%100000==0) PXIePFI1Heartbeat(&control);
        if (us>=stopAt) PXIeRingStop(&control);
    }
    bool get(uint32_t reg,uint32_t &v) {
        switch (reg) {
        case 0:v=0xc0107ad0;break;
        case 0x448:v=32;break;
        case 0x20000:v=0x4f68696f;break;
        case 0x20010:v=0x728;break;
        case 0x201f8:v=topaz::record::inputStatus(load);break;
        case 0x20a10:v=0;break;
        case 0x20a30:v=conflict && us>=100000;break;
        case ProbePulse::pin:v=shadow?0:pin;break;
        default:assert(false);
        }
        return true;
    }
    bool put(uint32_t reg,uint32_t v) {
        if (reg==ProbePulse::pin) pin=v;
        else {assert(reg==ProbePulse::counter);running=v==2;}
        return ++writes!=fault;
    }
    bool run() {
        PXIePFI1Heartbeat(&control);
        bool ok=ContinuousPFI::run(*this,&control);
        assert(!running && !pin && !PXIePFI1Active(&control));
        return ok;
    }
};
int main() {
    Fake normal;assert(normal.run() && normal.us==normal.stopAt && normal.writes==5);
    Fake shadow;shadow.shadow=true;assert(shadow.run());
    Fake timeout;timeout.renew=false;assert(timeout.run() && timeout.us==1000000);
    Fake busy;busy.conflict=true;assert(!busy.run() && busy.us==100000);
    Fake stop;PXIeRingStop(&stop.control);assert(stop.run() && !stop.writes);
    Fake missing;assert(!ContinuousPFI::run(missing,&missing.control) && !missing.writes);
    for (unsigned n=1;n<=3;++n) {Fake d;d.load=n;assert(!d.run() && !d.writes);}
    for (unsigned n=1;n<=5;++n) {Fake d;d.fault=n;assert(!d.run());}
    puts("Continuous PFI: stop, shadow route, heartbeat timeout, conflict, input loads and five write faults passed");
}
