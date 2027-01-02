#include "adc_bus.hpp"
#include "trim_bus.hpp"
#include "../Driver/Tomic/TomicRelock.hpp"
#include "../Driver/Tomic/TomicOneChannel.hpp"
#include <algorithm>
#include <cstdio>
#include <cstring>
namespace one=topaz::oneChannel;
namespace ck=topaz::clockInput;

// Factory rows for both one-channel modes beside the resident row, with
// the reference core of each at its fixed value. Values are synthetic.
static AnalogCal factory(unsigned skip=0) {
    auto cal=fixture();
    oneChannelRows(cal,skip);
    return cal;
}

// Three decoded phases per alignment: the read-only DMA survey, the SYNC
// and pattern sequence, then the trim banks. The converter state survives
// from one alignment to the next, as it does on the card.
struct ScopeBus {
    std::unique_ptr<ADCBus> adc=std::make_unique<ADCBus>();
    std::unique_ptr<Chip> bank=std::make_unique<Chip>();
    std::vector<Word> serial;
    // Tells the phases apart. A refused phase shortens the sequence.
    const one::Report *report=nullptr;
    unsigned opens=0,turn=0,phase=0,status=0x8e0,faultAt=0,fault=0,busyAt=0,stickAt=0;
    uint64_t spent=0;
    uint32_t available=1;
    unsigned round() const {return turn;}
    unsigned part() const {return phase;}
    unsigned command() {
        uint16_t v=0;
        ConfigurationRead16(4,&v);
        return v;
    }
    void next() {
        ++opens;
        const auto stage=!turn ? 0u:turn==1 ? report->enter.stage:report->leave.stage;
        if (turn && phase==1 && stage==1) phase=2;
        else if (turn && phase==2 && stage==3) phase=3;
        else {
            assert(turn<2);
            ++turn;
            phase=1;
        }
        const unsigned mode=round()==1 ? wanted:4u;
        if (part()==1) {
            spent+=bank->time;
            auto fresh=std::make_unique<Chip>();
            std::copy(std::begin(bank->chip),std::end(bank->chip),std::begin(fresh->chip));
            fresh->control=0x180|mode;
            bank=std::move(fresh);
            if (busyAt==round()) bank->reg(0x2058)=1;
        } else if (part()==2) {
            spent+=adc->time;
            serial.insert(serial.end(),adc->log.begin(),adc->log.end());
            adc=std::make_unique<ADCBus>();
            adc->mem=0xd3;adc->adcFlags=0xe0;adc->adc=status;adc->mode=mode;adc->sameGroup=!skewed;
            if (faultAt==round()) {
                if (fault==1) adc->loseLock=2;
                if (fault==2) adc->fifoNoEdge=true;
                if (fault==3) adc->stuck=79;
                if (fault==4) adc->bad=300;
            }
        } else if (faultAt==round()) {
            if (fault==5) bank->corruptAfter=true;
            if (fault==6) bank->lostAt=bank->access+17;
            // The converter kept the mode it had before the switch.
            if (fault==7) bank->control=0x180|(round()==1 ? 4u:wanted);
        }
    }
    unsigned wanted=8;
    bool skewed=false;
    void ConfigurationRead16(unsigned a,uint16_t *v) {
        if (opens && part()==2) adc->ConfigurationRead16(a,v);
        else bank->ConfigurationRead16(a,v);
    }
    void ConfigurationWrite16(unsigned a,uint16_t v) {
        assert(!v || v==2);
        if (v) {next();if (stickAt==opens || stickAt==99) return;}
        if (part()==2) adc->ConfigurationWrite16(a,v);
        else bank->ConfigurationWrite16(a,v);
    }
    void MemoryRead32(unsigned bar,unsigned at,uint32_t *out) {
        assert(bar==7 && opens);
        if (part()==2) {
            adc->MemoryRead32(2,at,out);
            if (at==0x20e14) *out&=~1u;
            return;
        }
        if (part()==1 && at==0x20100) {*out=status;return;}
        bank->MemoryRead32(bar,at,out);
    }
    void MemoryWrite32(unsigned bar,unsigned at,uint32_t v) {
        // The survey before SYNC is read-only.
        assert(bar==7 && part()!=1);
        if (part()==2) adc->MemoryWrite32(2,at,v);
        else bank->MemoryWrite32(bar,at,v);
    }
    uint64_t nowUS() {return spent+adc->time+bank->time;}
    void delayUS(unsigned us) {if (part()==2) adc->delayUS(us);else bank->delayUS(us);}
    void pause() {if (part()==2) adc->pause();else bank->pause();}
};

struct Row {
    uint32_t v[4]{};
    bool operator==(const Row &o) const {return std::equal(v,v+4,o.v);}
};
static Row loaded(const Chip &c) {
    Row r;
    for (unsigned i=0;i<4;++i) r.v[i]=c.chip[i].offset|(c.chip[i].gain<<10)|(c.chip[i].phase<<20);
    return r;
}
static Row factoryRow(const AnalogCal &cal,unsigned mode) {
    Row r;
    for (unsigned i=0;i<4;++i) {
        PXIeTomicTrim t{};
        assert(pxieTomicTrimFor(cal.image,sizeof cal.image,mode,i,&t));
        r.v[i]=TrimProof::pack(t);
    }
    return r;
}

struct Outcome {one::Report r;unsigned armed=0;Row active,home;std::vector<Word> serial;unsigned cmd=0;};
template<class Setup> Outcome drive(const AnalogCal &cal,const TrimProof &trim,unsigned input,Setup setup,
                                    bool accept=true,uint64_t captureUS=4000,bool ring=false) {
    ScopeBus d;
    Outcome out;
    out.r.key=pxieLiveOneKey(input,300);
    d.wanted=pxieLiveOneMode(out.r.key);
    d.report=&out.r;
    setup(d,out.r);
    one::Scope<ScopeBus,ScopeBus,ck::Relock> gate{&d,7,d,&d.available,out.r,{&cal,&trim}};
    const bool good=gate.acquire([&](uint32_t mode) {
        ++out.armed;
        assert(mode==d.wanted && d.command()==0);
        out.active=loaded(*d.bank);
        d.spent+=captureUS;
        return accept;
    },ring);
    assert(good==out.r.captured());
    // The same report can never drive a second acquisition.
    const auto opens=d.opens;
    assert(!gate.acquire([&](uint32_t){assert(false);return true;}) && d.opens==opens);
    out.home=loaded(*d.bank);
    d.serial.insert(d.serial.end(),d.adc->log.begin(),d.adc->log.end());
    out.serial=d.serial;
    out.cmd=d.stickAt || !d.available ? 0:d.command();
    return out;
}
static std::vector<uint32_t> modeWords(const std::vector<Word> &log) {
    std::vector<uint32_t> v;
    for (auto [at,value]:log)
        if (at==0x20e5c && value>>16==0x81 && (value&0x100)) v.push_back(value&0xffff);
    return v;
}

// Optional offline input is one redacted numeric block, already checked
// by tools.verify_calibration.validate. No values or identities are logged.
static int numeric() {
    uint8_t image[0x7000];
    if (std::fread(image,1,sizeof image,stdin)!=sizeof image || std::getchar()!=EOF || std::ferror(stdin))
        return 2;
    for (unsigned input:{0u,1u}) {
        if (!pxieTomicOneCalibrated(image,sizeof image,input ? 10:8)) return 3;
        for (unsigned filter:{20u,175u,0u}) {
            PXIeTomicKeys k{};
            if (pxieTomicKeys(input,1000000,0,filter,1000,0,&k)!=PXIeTomicOK) return 4;
            const auto mid=pxieTomicU32(image,k.mid);
            double span=0,zero=0;
            if (!pxieTomicOneScale(image,sizeof image,input,filter,1000,mid,&span,&zero) ||
                !(span>0.8 && span<1.2 && zero>=-0.1 && zero<=0.1)) return 5;
        }
    }
    std::puts("Numeric image passed both quad rows and all six 1 MOhm scale checks");
    return 0;
}

int main(int argc,char **argv) {
    if (argc==2 && !std::strcmp(argv[1],"--check-rows")) return numeric();
    if (argc!=1 && (argc!=2 || std::strcmp(argv[1],"--one"))) return 2;
    const auto cal=factory();
    for (unsigned input:{0u,1u}) for (unsigned filter:{20u,175u,0u}) {
        auto sample=cal;
        PXIeTomicKeys k{};
        assert(pxieTomicKeys(input,50,0,filter,1000,0,&k)==PXIeTomicOK);
        auto put=[&](unsigned at,auto value){std::memcpy(sample.image+at,&value,4);};
        put(k.slope,20000.f);
        for (unsigned delta:{0u,768u}) {
            put(k.mid-delta,32768u);
            put(k.range-delta,delta ? 1.01f:1.f);
            put(k.zero-delta,0.f);
        }
        double span=0,zero=0;
        assert(pxieTomicOneScaleForLoad(sample.image,sizeof sample.image,input,filter,1000,32768,50,&span,&zero));
        assert(span>1.009 && span<1.011 && zero==0);
        put(k.range-768,0.f);
        assert(!pxieTomicOneScaleForLoad(sample.image,sizeof sample.image,input,filter,1000,32768,50,&span,&zero));
    }
    assert(cal.ok());
    auto chip=std::make_unique<Chip>();
    const auto trim=exercise(*chip,cal,true);
    const auto resident=factoryRow(cal,4);
    const auto none=[](ScopeBus&,one::Report&){};
    unsigned faults=0;

    for (unsigned input=0;input<2;++input) for (unsigned status:{0x8e0u,0x10805u}) {
        const unsigned mode=input ? 10:8;
        const auto o=drive(cal,trim,input,[&](ScopeBus &d,one::Report&){d.status=status;});
        if (!o.r.captured()) fprintf(stderr,"input %u fault %u at %x=%x stages %u/%u\n",input,unsigned(o.r.fault),
                                     o.r.at,o.r.last,o.r.enter.stage,o.r.leave.stage);
        assert(o.r.captured() && o.r.clean() && o.armed==1 && !o.cmd);
        // The record was taken with this mode's factory row, not mode 4's.
        if (!(o.active==factoryRow(cal,mode)) || !(o.home==resident))
            for (unsigned i=0;i<4;++i) fprintf(stderr,"core %u active %08x want %08x, home %08x want %08x\n",i,
                o.active.v[i],factoryRow(cal,mode).v[i],o.home.v[i],resident.v[i]);
        assert(o.active==factoryRow(cal,mode) && !(o.active==resident) && o.home==resident);
        assert(o.r.enter.lanes==0x01010101u && o.r.leave.lanes==0x01010101u);
        // Exactly one selection, two pattern words and one normal word
        // per mode, in that order. The last word is the two-input mode.
        const auto words=modeWords(o.serial);
        std::vector<uint32_t> expected;
        for (unsigned m:{mode,4u}) for (unsigned w:{0x100u|m,0x1180u|m,0x1180u|m,0x180u|m}) expected.push_back(w);
        if (words!=expected) for (auto w:words) fprintf(stderr,"%04x\n",w);
        assert(words==expected);
        uint64_t v[16]{};
        o.r.encode(v,99);
        assert(v[0]==PXIeStampAPI && v[1]==99 && v[2]==topaz::dma::pair(pxieLiveOneKey(input,300),mode) &&
               v[14]==topaz::dma::pair(1u,1u) && v[15]==PXIeLiveOneTag);
    }

    // Lanes in different groups are passed on as evidence, never hidden.
    {
        const auto o=drive(cal,trim,0,[&](ScopeBus &d,one::Report&){d.skewed=true;});
        assert(o.r.captured() && o.r.enter.lanes==0x02050800u);
    }

    // A long MR session incurs one pair of alignments, independent of the
    // number of records. The diagnostic path can report skew, MR cannot arm.
    for (unsigned input=0;input<2;++input) {
        auto ok=drive(cal,trim,input,none,true,60000000,true);
        assert(ok.r.streaming && ok.r.captured() && ok.armed==1 && ok.r.captureUS==60000000);
        auto skew=drive(cal,trim,input,[](ScopeBus &d,one::Report&){d.skewed=true;},true,1,true);
        assert(skew.r.clean() && !skew.armed && !skew.r.captured() && !skew.r.sameGroup());
        auto empty=drive(cal,trim,input,none,true,0,true);
        assert(empty.r.clean() && !empty.r.captured() && empty.r.fault==one::Fault::capture);
        auto fail=drive(cal,trim,input,none,false,70000000,true);
        assert(fail.r.clean() && fail.armed==1 && !fail.r.captured());
    }

    // A refused alignment must not arm, and must still return home.
    for (unsigned input=0;input<2;++input) for (unsigned f:{1u,2u,3u,5u,7u}) {
        const auto o=drive(cal,trim,input,[&](ScopeBus &d,one::Report&){d.faultAt=1;d.fault=f;});
        if (!o.r.clean()) fprintf(stderr,"refused %u/%u: fault %u at %x=%x, home stage %u error %u\n",input,f,
                                  unsigned(o.r.fault),o.r.at,o.r.last,o.r.leave.stage,o.r.leave.error);
        assert(!o.armed && !o.r.entered && o.r.clean() && o.r.fault==one::Fault::adc &&
               !o.r.captured() && o.home==resident && !o.cmd);
        ++faults;
    }
    // A failed return is never reported as clean, whatever came before.
    for (unsigned input=0;input<2;++input) for (unsigned f=1;f<=7;++f) {
        const auto o=drive(cal,trim,input,[&](ScopeBus &d,one::Report&){d.faultAt=2;d.fault=f;});
        assert(o.armed==1 && !o.r.clean() && !o.r.captured() && !o.r.restored && o.r.fault!=one::Fault::none);
        ++faults;
    }
    // A lost card ends the sequence. Nothing is written to it afterwards.
    for (unsigned f:{4u,6u}) {
        const auto o=drive(cal,trim,0,[&](ScopeBus &d,one::Report&){d.faultAt=1;d.fault=f;});
        assert(!o.armed && !o.r.clean() && !o.r.leave.stage);
        ++faults;
    }
    // A refused, slow or endless capture still ends in the two-input mode.
    for (unsigned k=0;k<2;++k) {
        const auto o=drive(cal,trim,k,none,k!=0,k ? one::captureLimitUS:4000);
        assert(o.armed==1 && o.r.clean() && !o.r.captured() && !o.r.completed &&
               o.r.fault==one::Fault::capture && o.home==resident && !o.cmd);
        ++faults;
    }
    // A running DMA engine blocks SYNC before the first converter write.
    {
        const auto o=drive(cal,trim,0,[&](ScopeBus &d,one::Report&){d.busyAt=1;});
        assert(!o.armed && o.r.fault==one::Fault::busy && !o.r.enter.stage && !o.r.captured());
        ++faults;
    }
    // Unknown converter state, or a command register that does not latch.
    for (unsigned k=0;k<2;++k) {
        const auto o=drive(cal,trim,0,[&](ScopeBus &d,one::Report&){if (k) d.stickAt=99;else d.status=0x123;});
        assert(!o.armed && !o.r.captured() && !o.r.clean() && modeWords(o.serial).empty());
        ++faults;
    }
    // One missed command write refuses the record. The card is still
    // usable, because the complete two-input alignment was verified.
    {
        const auto o=drive(cal,trim,0,[&](ScopeBus &d,one::Report&){d.stickAt=1;});
        assert(!o.armed && !o.r.captured() && o.r.clean() && o.r.fault==one::Fault::pci && o.home==resident);
        ++faults;
    }
    // No key, a wrong key and a missing card are refused without access.
    for (unsigned k=0;k<3;++k) {
        const auto o=drive(cal,trim,0,[&](ScopeBus &d,one::Report &r) {
            if (k==0) r.key=0;
            if (k==1) r.key=0xd0050002;
            if (k==2) d.available=0;
        });
        assert(!o.armed && !o.r.captured() && !o.r.clean() && o.serial.empty());
        ++faults;
    }
    // Without factory values for this mode the row is refused. The other
    // input is unaffected, and blank rows 9 and 11 are never selectable.
    for (unsigned input=0;input<2;++input) {
        const auto blank=factory(input+1);
        auto other=std::make_unique<Chip>();
        const auto base=exercise(*other,blank,true);
        assert(!pxieTomicOneCalibrated(blank.image,sizeof blank.image,input ? 10:8) &&
               pxieTomicOneCalibrated(blank.image,sizeof blank.image,input ? 8:10));
        const auto o=drive(blank,base,input,none);
        assert(!o.armed && o.r.clean() && !o.r.enter.stage && o.home==resident);
        assert(drive(blank,base,1-input,none).r.captured());
        ++faults;
    }
    for (unsigned mode=0;mode<16;++mode)
        assert(bool(pxieTomicOneCalibrated(cal.image,sizeof cal.image,mode))==(mode==8 || mode==10));
    // The route names an input. It never aliases a clock or panel code.
    unsigned valid=0;
    const auto check=[&](uint32_t key) {
        const unsigned input=pxieLiveOneInput(key);
        assert(bool(pxieLiveOneMode(key))==bool(input) && (pxieLiveOneFront(key)!=UINT32_MAX)==bool(input));
        if (!input) return;
        ++valid;
        assert(!pxieLiveClockSource(key) && !pxieLiveBusRole(key) && !pxieLiveStepPilot(key) &&
               pxieLiveOneKey(input-1,pxieLiveIOBand(key))==key &&
               pxieLiveIOPreset(pxieLiveOneFront(key))==pxieLiveIOPreset(key));
    };
    for (uint32_t low=0;low<65536;++low)
        for (uint32_t high:{0xd005u,0xd004u,0xd00au,0x5160u,0x53acu,0x53cau,0x53adu,0x53b5u,0x8000u,0u,0xffffu}) check(high<<16|low);
    assert(valid==6 && pxieLiveOneKey(2,300)==UINT32_MAX && pxieLiveOneKey(0,500)==UINT32_MAX);
    printf("One-channel ADC: both inputs, factory rows, mode order and %u failures returned to two inputs or closed the card\n",faults);
}
