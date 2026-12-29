#include "adc_bus.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicRelock.hpp"
namespace ck=topaz::clockInput;

// Switch the PCI model at the independently checked decode boundary.
// The waveform pattern, ADC pulse train and four serial trim banks use
// the original startup models. Neither model accepts bus mastering.
struct RecoveryBus {
    ADCBus adc;
    Chip bank;
    unsigned opens=0;
    void ConfigurationRead16(unsigned a,uint16_t *value) {
        if (opens<2) adc.ConfigurationRead16(a,value);
        else bank.ConfigurationRead16(a,value);
    }
    void ConfigurationWrite16(unsigned a,uint16_t value) {
        assert(!value || value==2);
        if (value) ++opens;
        assert(opens<=2);
        if (opens<2) adc.ConfigurationWrite16(a,value);
        else bank.ConfigurationWrite16(a,value);
    }
    void MemoryRead32(unsigned bar,unsigned address,uint32_t *out) {
        assert(bar==7);
        if (opens==2) return bank.MemoryRead32(bar,address,out);
        adc.MemoryRead32(2,address,out);
        if (address==0x20e00) *out=bank.reg(address);
        if (address==0x20e14) *out&=~1u;
    }
    void MemoryWrite32(unsigned bar,unsigned address,uint32_t v) {
        assert(bar==7);
        if (opens==2) return bank.MemoryWrite32(bar,address,v);
        adc.MemoryWrite32(2,address,v);
    }
    uint64_t nowUS() {return adc.time+bank.time;}
    void delayUS(unsigned us) {
        if (opens==2) bank.delayUS(us);
        else adc.delayUS(us);
    }
    void pause() {if (opens==2) bank.pause();else adc.pause();}
};

int main() {
    auto table=fixture();
    auto chip=std::make_unique<Chip>();
    const auto proof=exercise(*chip,table,true);
    for (auto source:{ck::baseline,ck::externalSample,ck::externalRef})
    for (unsigned i=0;i<=8;++i) {
        auto bus=std::make_unique<RecoveryBus>();
        auto &d=*bus;
        d.adc.mem=0xd3;d.adc.adcFlags=0xe0;
        d.bank.reg(0x20e00)=source;
        if (i==1) d.adc.adc=0x8e0;
        if (i==2) d.adc.loseLock=2;
        if (i==3) d.adc.fifoNoEdge=true;
        if (i==4) d.adc.stuck=79;
        if (i==5) d.bank.corruptAfter=true;
        if (i==6) d.bank.lostAt=17;
        if (i==7) d.bank.reg(0x2058)=1;
        if (i==8) d.bank.reg(0x20e00)=0x1234;
        ck::ClockTimer<RecoveryBus> timer{d,source};
        ck::Alignment a{};
        a.initial=d.adc.adc;
        const auto start=d.nowUS();
        const bool ok=ck::Relock{&table,&proof}.run(&d,7,timer,&d.bank.available,a);
        a.elapsed=d.nowUS()-start;
        if (ok!=(i<2)) fprintf(stderr,"case %u stage %u error %u: %x=%x mask %u W=%u/%u/%u\n",
                                  i,a.stage,a.error,a.at,a.value,a.verified,a.writes,a.pattern,a.trim);
        assert(ok==(i<2) && a.ok()==ok && !d.bank.cmd && !d.adc.cmd && !d.bank.startedOnce);
        if (ok) {
            assert(d.adc.cycles==101 && d.adc.fifoCount==96 && d.adc.shutdown &&
                   a.summary() && a.verified==15 && a.trim==254 && !d.bank.selected);
        } else assert(!a.summary());
    }
    puts("CLK IN recovery: three clocks, ADC pattern, trim readbacks, stale PLL and 21 failures passed");
}
